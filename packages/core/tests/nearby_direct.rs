#![cfg(feature = "http")]

use bytes::Bytes;
use localsend::crypto::cert::generate_self_signed;
use localsend::crypto::hash::sha256_hex;
use localsend::http::dto_v2::{PrepareUploadRequestDtoV2, RegisterDtoV2};
use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::v2::{PrepareUploadDecisionV2, ServerEventV2, SessionEndReasonV2};
use localsend::http::server::web::WebConfig;
use localsend::http::server::{start_with_port, ServerConfigV2, TlsConfig};
use localsend::http::state::ClientInfo;
use localsend::model::discovery::ProtocolType;
use localsend::model::transfer::FileDto;
use localsend::nearby::admission::ServerIngress;
use localsend::nearby::bind::BindRequest;
use localsend::nearby::direct::{
    boxed_stream, tcp_connector, BindHttpResult, DirectConnector, DirectHttpClient,
    DirectHttpError, DirectProgress, DirectUpload,
};
use localsend::nearby::grant::Ticket;
use localsend::nearby::wire::AttemptId;
use localsend::nearby::BIND_PATH;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use std::collections::HashMap;
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::{TcpListener, TcpSocket, TcpStream};
use tokio::sync::{mpsc, oneshot, Barrier};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

struct Identity {
    cert: String,
    key: String,
    fingerprint: String,
}

fn identity() -> Identity {
    let generated = generate_self_signed().unwrap();
    Identity {
        cert: generated.certificate_pem,
        key: generated.private_key_pem,
        fingerprint: generated.fingerprint,
    }
}

fn sender_dto(fingerprint: &str) -> RegisterDtoV2 {
    RegisterDtoV2 {
        alias: "Direct Sender".to_string(),
        version: "2.2".to_string(),
        device_model: None,
        device_type: None,
        fingerprint: fingerprint.to_string(),
        port: 53317,
        protocol: ProtocolType::Https,
        download: false,
    }
}

fn file_dto(id: &str, bytes: &[u8], sha256: Option<String>) -> FileDto {
    FileDto {
        id: id.to_string(),
        file_name: format!("{id}.bin"),
        size: bytes.len() as u64,
        file_type: "application/octet-stream".to_string(),
        sha256,
        preview: None,
        metadata: None,
    }
}

fn prepare_payload(fingerprint: &str, files: Vec<FileDto>) -> PrepareUploadRequestDtoV2 {
    PrepareUploadRequestDtoV2 {
        info: sender_dto(fingerprint),
        files: files
            .into_iter()
            .map(|file| (file.id.clone(), file))
            .collect(),
    }
}

fn direct_client(
    client: &Identity,
    server: &Identity,
    addr: SocketAddr,
    timeout: Duration,
) -> DirectHttpClient {
    DirectHttpClient::new(
        &client.key,
        &client.cert,
        Some(server.fingerprint.clone()),
        addr.to_string(),
        tcp_connector(addr),
    )
    .unwrap()
    .with_connect_timeout(timeout)
}

#[derive(Clone, Debug)]
struct CapturedRequest {
    method: String,
    target: String,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

enum ServerMode {
    Respond {
        status: u16,
        body: String,
        headers: Vec<(String, String)>,
    },
    Delay {
        delay: Duration,
        status: u16,
        body: String,
    },
    /// Read the request head, record the request, then never read the body or
    /// answer. Used to test cancellation while waiting for the receiver.
    Stall,
}

struct TestServer {
    addr: SocketAddr,
    captured: Arc<Mutex<Vec<CapturedRequest>>>,
    cancel: CancellationToken,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for TestServer {
    fn drop(&mut self) {
        self.cancel.cancel();
        self.task.abort();
    }
}

impl TestServer {
    fn captured(&self) -> Vec<CapturedRequest> {
        self.captured.lock().unwrap().clone()
    }

    async fn wait_captured(&self, count: usize) -> Vec<CapturedRequest> {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let requests = self.captured();
            if requests.len() >= count {
                return requests;
            }
            assert!(
                Instant::now() < deadline,
                "timed out waiting for {count} captured requests"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}

fn tls_acceptor(identity: &Identity) -> TlsAcceptor {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let certs = vec![CertificateDer::from_pem_slice(identity.cert.as_bytes()).unwrap()];
    let key = PrivateKeyDer::from_pem_slice(identity.key.as_bytes()).unwrap();
    let mut config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .unwrap();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    TlsAcceptor::from(Arc::new(config))
}

async fn start_http_tls_server(identity: &Identity, mode: ServerMode) -> TestServer {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let acceptor = tls_acceptor(identity);
    let captured = Arc::new(Mutex::new(Vec::new()));
    let cancel = CancellationToken::new();

    let task = tokio::spawn({
        let captured = captured.clone();
        let cancel = cancel.clone();
        async move {
            loop {
                let accepted = tokio::select! {
                    _ = cancel.cancelled() => break,
                    res = listener.accept() => res,
                };
                let Ok((tcp, _)) = accepted else { break };
                let acceptor = acceptor.clone();
                let captured = captured.clone();
                let cancel = cancel.clone();
                let mode = match &mode {
                    ServerMode::Respond {
                        status,
                        body,
                        headers,
                    } => ServerMode::Respond {
                        status: *status,
                        body: body.clone(),
                        headers: headers.clone(),
                    },
                    ServerMode::Delay {
                        delay,
                        status,
                        body,
                    } => ServerMode::Delay {
                        delay: *delay,
                        status: *status,
                        body: body.clone(),
                    },
                    ServerMode::Stall => ServerMode::Stall,
                };
                tokio::spawn(async move {
                    let connection = serve_connection(tcp, acceptor, mode, captured);
                    tokio::select! {
                        _ = connection => {}
                        _ = cancel.cancelled() => {}
                    }
                });
            }
        }
    });

    TestServer {
        addr,
        captured,
        cancel,
        task,
    }
}

async fn serve_connection(
    tcp: TcpStream,
    acceptor: TlsAcceptor,
    mode: ServerMode,
    captured: Arc<Mutex<Vec<CapturedRequest>>>,
) {
    let Ok(mut tls) = acceptor.accept(tcp).await else {
        return;
    };

    let read_body = !matches!(mode, ServerMode::Stall);
    let Ok(request) = read_request(&mut tls, read_body).await else {
        return;
    };
    captured.lock().unwrap().push(request);

    match mode {
        ServerMode::Stall => {
            std::future::pending::<()>().await;
        }
        ServerMode::Respond {
            status,
            body,
            headers,
        } => {
            let _ = write_response(&mut tls, status, &headers, &body).await;
        }
        ServerMode::Delay {
            delay,
            status,
            body,
        } => {
            tokio::time::sleep(delay).await;
            let _ = write_response(&mut tls, status, &[], &body).await;
        }
    }
}

async fn read_request<R: AsyncRead + Unpin>(
    stream: &mut R,
    read_body: bool,
) -> io::Result<CapturedRequest> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    let head_end = loop {
        let read = stream.read(&mut chunk).await?;
        if read == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof in head"));
        }
        buf.extend_from_slice(&chunk[..read]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
        if buf.len() > 64 * 1024 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "head too large"));
        }
    };

    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
    let mut lines = head.split("\r\n");
    let mut request_line = lines.next().unwrap_or_default().split_whitespace();
    let method = request_line.next().unwrap_or_default().to_string();
    let target = request_line.next().unwrap_or_default().to_string();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }

    let content_length = headers
        .get("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    let mut body = buf[head_end + 4..].to_vec();
    if read_body {
        while body.len() < content_length {
            let read = stream.read(&mut chunk).await?;
            if read == 0 {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof in body"));
            }
            body.extend_from_slice(&chunk[..read]);
        }
        body.truncate(content_length);
    } else {
        body.clear();
    }

    Ok(CapturedRequest {
        method,
        target,
        headers,
        body,
    })
}

async fn write_response<R: AsyncWrite + Unpin>(
    stream: &mut R,
    status: u16,
    headers: &[(String, String)],
    body: &str,
) -> io::Result<()> {
    let reason = match status {
        200 => "OK",
        204 => "No Content",
        302 => "Found",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        _ => "Status",
    };
    let mut response = format!(
        "HTTP/1.1 {status} {reason}\r\nConnection: close\r\nContent-Length: {}\r\n",
        body.len()
    );
    for (name, value) in headers {
        response.push_str(name);
        response.push_str(": ");
        response.push_str(value);
        response.push_str("\r\n");
    }
    response.push_str("\r\n");
    response.push_str(body);
    stream.write_all(response.as_bytes()).await?;
    stream.flush().await
}

fn decode_query(target: &str) -> HashMap<String, String> {
    let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
    form_urlencoded::parse(query.as_bytes())
        .into_owned()
        .collect()
}

#[tokio::test]
async fn prepare_upload_sends_pin_query_and_parses_200() {
    let server_id = identity();
    let client_id = identity();
    let response = r#"{"sessionId":"session-1","files":{"file1":"token-1"}}"#;
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: response.to_string(),
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );
    let result = client
        .prepare_upload(&payload, Some("a+b&c"), CancellationToken::new())
        .await
        .unwrap();

    assert_eq!(result.status_code, 200);
    let body = result.response.unwrap();
    assert_eq!(body.session_id, "session-1");
    assert_eq!(body.files.get("file1").map(String::as_str), Some("token-1"));

    let requests = server.wait_captured(1).await;
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(request.method, "POST");
    assert!(request
        .target
        .starts_with("/api/localsend/v2/prepare-upload?"));
    let query = decode_query(&request.target);
    assert_eq!(query.get("pin").map(String::as_str), Some("a+b&c"));
    assert!(request
        .headers
        .get("content-type")
        .is_some_and(|v| v.starts_with("application/json")));
    assert!(!request.body.is_empty());
}

#[tokio::test]
async fn prepare_upload_204_has_no_response_body() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 204,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );

    let result = client
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.status_code, 204);
    assert!(result.response.is_none());
}

#[tokio::test]
async fn prepare_upload_maps_error_statuses_and_messages() {
    let server_id = identity();
    let client_id = identity();
    for status in [401u16, 403, 409, 429, 422] {
        let server = start_http_tls_server(
            &server_id,
            ServerMode::Respond {
                status,
                body: r#"{"message":"mapped"}"#.to_string(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            },
        )
        .await;
        let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));
        let payload = prepare_payload(
            &client_id.fingerprint,
            vec![file_dto("file1", b"hello", None)],
        );
        let error = client
            .prepare_upload(&payload, None, CancellationToken::new())
            .await
            .unwrap_err();
        assert_eq!(error.status_code(), Some(status));
        match error {
            DirectHttpError::Status {
                status: actual,
                message,
            } => {
                assert_eq!(actual, status);
                assert!(
                    message.as_deref().is_some_and(|m| m.contains("mapped")),
                    "message: {message:?}"
                );
            }
            other => panic!("unexpected error: {other:?}"),
        }
    }
}

#[tokio::test]
async fn upload_streams_exact_bytes_headers_and_progress() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let data: Vec<u8> = (0..(1024 * 1024 + 37)).map(|i| (i % 251) as u8).collect();
    let (progress_tx, mut progress_rx) = mpsc::unbounded_channel();
    let progress: DirectProgress = Box::new(move |bytes| {
        let _ = progress_tx.send(bytes);
    });
    let status = client
        .upload(
            "session id",
            "file/1",
            "tok+en",
            DirectUpload::from_bytes(Bytes::from(data.clone())),
            Some(progress),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(status, 200);

    let mut seen = Vec::new();
    while let Ok(value) = progress_rx.try_recv() {
        seen.push(value);
    }
    assert!(!seen.is_empty());
    assert!(seen.windows(2).all(|w| w[0] < w[1]), "progress: {seen:?}");
    assert_eq!(seen.last().copied(), Some(data.len() as u64));

    let requests = server.wait_captured(1).await;
    let request = &requests[0];
    assert_eq!(request.method, "POST");
    assert!(request.target.starts_with("/api/localsend/v2/upload?"));
    let query = decode_query(&request.target);
    assert_eq!(
        query.get("sessionId").map(String::as_str),
        Some("session id")
    );
    assert_eq!(query.get("fileId").map(String::as_str), Some("file/1"));
    assert_eq!(query.get("token").map(String::as_str), Some("tok+en"));
    assert_eq!(
        request.headers.get("content-type").map(String::as_str),
        Some("application/octet-stream")
    );
    assert_eq!(
        request.headers.get("content-length").map(String::as_str),
        Some(data.len().to_string().as_str())
    );
    assert_eq!(request.body, data);
}

#[tokio::test]
async fn upload_supports_path_and_reader_sources() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let path =
        std::env::temp_dir().join(format!("localsend-direct-upload-{}", uuid::Uuid::new_v4()));
    let path_data = vec![b'p'; 300 * 1024 + 11];
    std::fs::write(&path, &path_data).unwrap();
    let status = client
        .upload(
            "s1",
            "f1",
            "t1",
            DirectUpload::from_path(&path).unwrap(),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(status, 200);
    let _ = std::fs::remove_file(&path);

    let reader_data = vec![b'r'; 200 * 1024 + 5];
    let reader = std::io::Cursor::new(reader_data.clone());
    let status = client
        .upload(
            "s1",
            "f2",
            "t2",
            DirectUpload::from_reader(reader, reader_data.len() as u64),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(status, 200);

    let requests = server.wait_captured(2).await;
    assert_eq!(requests[0].body, path_data);
    assert_eq!(requests[1].body, reader_data);
}

#[tokio::test]
async fn upload_length_mismatch_fails_instead_of_truncating() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let short = std::io::Cursor::new(vec![1u8; 100]);
    let result = tokio::time::timeout(
        Duration::from_secs(3),
        client.upload(
            "s",
            "short",
            "t",
            DirectUpload::from_reader(short, 200),
            None,
            CancellationToken::new(),
        ),
    )
    .await
    .expect("upload must not hang on a short source");
    assert!(result.is_err(), "short source must fail");

    let long = std::io::Cursor::new(vec![2u8; 300]);
    let result = tokio::time::timeout(
        Duration::from_secs(3),
        client.upload(
            "s",
            "long",
            "t",
            DirectUpload::from_reader(long, 200),
            None,
            CancellationToken::new(),
        ),
    )
    .await
    .expect("upload must not hang on a long source");
    assert!(result.is_err(), "long source must fail");
}

#[tokio::test]
async fn cancel_posts_session_id_query() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let status = client
        .cancel("session id&x", CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(status, 200);
    let requests = server.wait_captured(1).await;
    let request = &requests[0];
    assert_eq!(request.method, "POST");
    assert!(request.target.starts_with("/api/localsend/v2/cancel?"));
    let query = decode_query(&request.target);
    assert_eq!(
        query.get("sessionId").map(String::as_str),
        Some("session id&x")
    );
}

#[tokio::test]
async fn pinned_fingerprint_mismatch_fails_handshake_without_request() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: "{}".to_string(),
            headers: vec![],
        },
    )
    .await;

    let client = DirectHttpClient::new(
        &client_id.key,
        &client_id.cert,
        Some("0".repeat(64)),
        server.addr.to_string(),
        tcp_connector(server.addr),
    )
    .unwrap()
    .with_connect_timeout(Duration::from_secs(2));
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );
    let error = client
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .unwrap_err();
    let text = error.to_string().to_ascii_lowercase();
    assert!(matches!(error, DirectHttpError::Tls(_)), "{error:?}");
    assert!(text.contains("fingerprint"), "{error}");
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(
        server.captured().is_empty(),
        "mismatching server must not receive a request"
    );
}

#[tokio::test]
async fn redirect_302_is_not_followed() {
    let server_id = identity();
    let client_id = identity();
    let target = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: "{}".to_string(),
            headers: vec![],
        },
    )
    .await;
    let redirect = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 302,
            body: String::new(),
            headers: vec![(
                "Location".to_string(),
                format!("https://{}/api/localsend/v2/prepare-upload", target.addr),
            )],
        },
    )
    .await;
    let client = direct_client(
        &client_id,
        &server_id,
        redirect.addr,
        Duration::from_secs(2),
    );
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );

    let error = client
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(error.status_code(), Some(302));
    assert_eq!(redirect.captured().len(), 1);
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert!(
        target.captured().is_empty(),
        "redirect target must not be contacted"
    );
}

#[tokio::test]
async fn handshake_timeout_is_enforced() {
    let server_id = identity();
    let client_id = identity();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let held = tokio::spawn(async move {
        let (_stream, _) = listener.accept().await.unwrap();
        std::future::pending::<()>().await;
    });
    let client = direct_client(&client_id, &server_id, addr, Duration::from_millis(150));
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );

    let started = Instant::now();
    let error = tokio::time::timeout(
        Duration::from_secs(2),
        client.prepare_upload(&payload, None, CancellationToken::new()),
    )
    .await
    .expect("connect timeout must bound the handshake")
    .unwrap_err();
    assert!(
        matches!(error, DirectHttpError::ConnectTimeout),
        "unexpected error: {error:?}"
    );
    assert!(started.elapsed() >= Duration::from_millis(140));
    held.abort();
}

#[tokio::test]
async fn connect_timeout_does_not_limit_response_wait() {
    let server_id = identity();
    let client_id = identity();
    let delay = Duration::from_millis(700);
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Delay {
            delay,
            status: 204,
            body: String::new(),
        },
    )
    .await;
    let client = direct_client(
        &client_id,
        &server_id,
        server.addr,
        Duration::from_millis(150),
    );
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );

    let started = Instant::now();
    let result = tokio::time::timeout(
        Duration::from_secs(3),
        client.prepare_upload(&payload, None, CancellationToken::new()),
    )
    .await
    .expect("response wait must not hit the connect timeout")
    .unwrap();
    assert_eq!(result.status_code, 204);
    assert!(started.elapsed() >= delay - Duration::from_millis(50));
}

#[tokio::test]
async fn cancel_interrupts_waiting_prepare_upload() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(&server_id, ServerMode::Stall).await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );
    let cancel = CancellationToken::new();
    let task = tokio::spawn({
        let client = Arc::new(client);
        let payload = payload.clone();
        let cancel = cancel.clone();
        async move { client.prepare_upload(&payload, None, cancel).await }
    });
    server.wait_captured(1).await;

    let started = Instant::now();
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(1), task)
        .await
        .expect("cancellation must be prompt")
        .unwrap();
    assert!(matches!(result, Err(DirectHttpError::Cancelled)));
    assert!(started.elapsed() < Duration::from_secs(1));
}

/// Emits one 64 KiB chunk and then never produces more data.
struct StallAfterChunk {
    chunk: Vec<u8>,
    emitted: bool,
}

impl AsyncRead for StallAfterChunk {
    fn poll_read(
        mut self: Pin<&mut Self>,
        _cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.emitted {
            let take = buf.remaining().min(self.chunk.len());
            buf.put_slice(&self.chunk[..take]);
            self.emitted = true;
            Poll::Ready(Ok(()))
        } else {
            Poll::Pending
        }
    }
}

#[tokio::test]
async fn cancel_interrupts_streaming_upload() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: String::new(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));

    let (progress_tx, mut progress_rx) = mpsc::unbounded_channel();
    let progress: DirectProgress = Box::new(move |bytes| {
        let _ = progress_tx.send(bytes);
    });
    let cancel = CancellationToken::new();
    let task = tokio::spawn({
        let client = Arc::new(client);
        let cancel = cancel.clone();
        async move {
            client
                .upload(
                    "session",
                    "file",
                    "token",
                    DirectUpload::from_reader(
                        StallAfterChunk {
                            chunk: vec![b'x'; 64 * 1024],
                            emitted: false,
                        },
                        1024 * 1024,
                    ),
                    Some(progress),
                    cancel,
                )
                .await
        }
    });

    let first_progress = tokio::time::timeout(Duration::from_secs(2), progress_rx.recv())
        .await
        .expect("first chunk should be read")
        .unwrap();
    assert!(first_progress > 0);

    let started = Instant::now();
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(1), task)
        .await
        .expect("upload cancellation must be prompt")
        .unwrap();
    assert!(matches!(result, Err(DirectHttpError::Cancelled)));
    assert!(started.elapsed() < Duration::from_secs(1));
}

fn sample_bind_request(attempt: AttemptId, ticket: &Ticket, port: u16) -> BindRequest {
    BindRequest {
        v: 1,
        attempt_id: attempt.to_base64url(),
        path_epoch: 7,
        ticket: ticket.to_base64url(),
        sender_port: Some(port),
        reverse_stream_id: None,
    }
}

#[tokio::test]
async fn bind_posts_camel_case_json_and_passes_http_statuses_through() {
    let server_id = identity();
    let client_id = identity();
    for status in [200u16, 403, 409] {
        let response_body =
            format!(r#"{{"v":1,"attemptId":"attempt","pathEpoch":7,"status":{status}}}"#);
        let server = start_http_tls_server(
            &server_id,
            ServerMode::Respond {
                status,
                body: response_body.clone(),
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            },
        )
        .await;
        let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));
        let ticket = Ticket::random();
        let attempt = AttemptId([0x61; 16]);
        let request = sample_bind_request(attempt, &ticket, 61000);

        let result = client
            .bind(&request, CancellationToken::new())
            .await
            .expect("HTTP statuses must be returned as BindHttpResult");
        assert!(matches!(result, BindHttpResult { .. }));
        assert_eq!(result.status, status);
        assert_eq!(result.body, response_body);

        let requests = server.wait_captured(1).await;
        let captured = &requests[0];
        assert_eq!(captured.method, "POST");
        assert_eq!(captured.target, BIND_PATH);
        assert_eq!(
            captured.headers.get("content-type").map(String::as_str),
            Some("application/json")
        );
        assert_eq!(
            captured.headers.get("content-length").map(String::as_str),
            Some(
                serde_json::to_vec(&request)
                    .unwrap()
                    .len()
                    .to_string()
                    .as_str()
            )
        );
        let json: serde_json::Value = serde_json::from_slice(&captured.body).unwrap();
        assert_eq!(json["v"], 1);
        assert_eq!(json["attemptId"], attempt.to_base64url());
        assert_eq!(json["pathEpoch"], 7);
        assert_eq!(json["ticket"], ticket.to_base64url());
        assert_eq!(json["senderPort"], 61000);
        assert!(json.get("reverseStreamId").is_none());
        assert!(json.get("attempt_id").is_none());
        assert!(json.get("sender_port").is_none());
    }
}

#[tokio::test]
async fn bind_rejects_invalid_and_oversized_requests_without_network() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: "{}".to_string(),
            headers: vec![],
        },
    )
    .await;
    let client = direct_client(&client_id, &server_id, server.addr, Duration::from_secs(2));
    let ticket = Ticket::random();
    let attempt = AttemptId([0x62; 16]);

    let both_targets = BindRequest {
        sender_port: Some(61000),
        reverse_stream_id: Some(9),
        ..sample_bind_request(attempt, &ticket, 61000)
    };
    let error = client
        .bind(&both_targets, CancellationToken::new())
        .await
        .unwrap_err();
    assert!(matches!(error, DirectHttpError::Bind(_)), "{error:?}");

    let oversized = BindRequest {
        ticket: "A".repeat(5000),
        ..sample_bind_request(attempt, &ticket, 61000)
    };
    let error = client
        .bind(&oversized, CancellationToken::new())
        .await
        .unwrap_err();
    assert!(
        matches!(error, DirectHttpError::BindBodyTooLarge),
        "{error:?}"
    );

    tokio::time::sleep(Duration::from_millis(120)).await;
    assert!(
        server.captured().is_empty(),
        "invalid/oversized bind requests must not reach the network"
    );
}

#[tokio::test]
async fn bind_fingerprint_mismatch_fails_handshake_without_request() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(
        &server_id,
        ServerMode::Respond {
            status: 200,
            body: "{}".to_string(),
            headers: vec![],
        },
    )
    .await;
    let client = DirectHttpClient::new(
        &client_id.key,
        &client_id.cert,
        Some("0".repeat(64)),
        server.addr.to_string(),
        tcp_connector(server.addr),
    )
    .unwrap()
    .with_connect_timeout(Duration::from_secs(2));
    let ticket = Ticket::random();
    let request = sample_bind_request(AttemptId([0x63; 16]), &ticket, 61000);

    let error = client
        .bind(&request, CancellationToken::new())
        .await
        .unwrap_err();
    assert!(matches!(error, DirectHttpError::Tls(_)), "{error:?}");
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(
        server.captured().is_empty(),
        "mismatching server must not receive the bind request"
    );
}

#[tokio::test]
async fn bind_cancel_interrupts_waiting_response() {
    let server_id = identity();
    let client_id = identity();
    let server = start_http_tls_server(&server_id, ServerMode::Stall).await;
    let client = Arc::new(direct_client(
        &client_id,
        &server_id,
        server.addr,
        Duration::from_secs(2),
    ));
    let request = sample_bind_request(AttemptId([0x64; 16]), &Ticket::random(), 61000);
    let cancel = CancellationToken::new();
    let task = tokio::spawn({
        let client = client.clone();
        let cancel = cancel.clone();
        async move { client.bind(&request, cancel).await }
    });
    server.wait_captured(1).await;

    let started = Instant::now();
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(1), task)
        .await
        .expect("bind cancellation must be prompt")
        .unwrap();
    assert!(matches!(result, Err(DirectHttpError::Cancelled)));
    assert!(started.elapsed() < Duration::from_secs(1));
}

// ---------------------------------------------------------------------------
// End-to-end against the real core TLS v2 server.
// ---------------------------------------------------------------------------

struct CoreTestServer {
    port: u16,
    prepared: Arc<Mutex<PreparedEvents>>,
    received: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    session_ends: Arc<Mutex<Vec<(String, SessionEndReasonV2)>>>,
    _stop: Option<oneshot::Sender<()>>,
    _handle: localsend::http::server::ServerHandle,
}

type PreparedEvents = Vec<(Option<String>, ServerIngress)>;

impl Drop for CoreTestServer {
    fn drop(&mut self) {
        if let Some(tx) = self._stop.take() {
            let _ = tx.send(());
        }
    }
}

async fn start_core_server(identity: &Identity, pin: Option<String>) -> CoreTestServer {
    let prepared = Arc::new(Mutex::new(Vec::new()));
    let received: Arc<Mutex<HashMap<String, Vec<u8>>>> = Arc::new(Mutex::new(HashMap::new()));
    let session_ends: Arc<Mutex<Vec<(String, SessionEndReasonV2)>>> =
        Arc::new(Mutex::new(Vec::new()));
    let (event_tx, mut event_rx) = mpsc::channel::<ServerEventV2>(32);

    tokio::spawn({
        let prepared = prepared.clone();
        let received = received.clone();
        let session_ends = session_ends.clone();
        async move {
            while let Some(event) = event_rx.recv().await {
                match event {
                    ServerEventV2::PrepareUpload {
                        sender_fingerprint,
                        ingress,
                        files,
                        decision_tx,
                        ..
                    } => {
                        prepared.lock().unwrap().push((sender_fingerprint, ingress));
                        let _ = decision_tx.send(PrepareUploadDecisionV2::Accept(
                            files.keys().cloned().collect(),
                        ));
                    }
                    ServerEventV2::FileUpload {
                        file_id, target_tx, ..
                    } => {
                        let received = received.clone();
                        let (binary_tx, mut binary_rx) = mpsc::channel(16);
                        let (result_tx, result_rx) = oneshot::channel();
                        let _ = target_tx.send(FileUploadTarget::Stream {
                            binary_tx,
                            result_rx,
                        });
                        tokio::spawn(async move {
                            let mut bytes = Vec::new();
                            while let Some(chunk) = binary_rx.recv().await {
                                bytes.extend_from_slice(&chunk);
                            }
                            received.lock().unwrap().insert(file_id, bytes);
                            let _ = result_tx.send(Ok(()));
                        });
                    }
                    ServerEventV2::SessionEnd { session_id, reason } => {
                        session_ends.lock().unwrap().push((session_id, reason));
                    }
                    _ => {}
                }
            }
        }
    });

    let (stop_tx, stop_rx) = oneshot::channel();
    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: identity.cert.clone(),
            private_key: identity.key.clone(),
        }),
        ClientInfo {
            alias: "Direct Test Receiver".to_string(),
            version: "2.2".to_string(),
            device_model: Some("Rust".to_string()),
            device_type: None,
            token: identity.fingerprint.clone(),
        },
        None,
        Some(ServerConfigV2 {
            pin,
            verify_checksums: true,
            event_tx,
            nearby: None,
        }),
        WebConfig::default(),
        stop_rx,
    )
    .await
    .unwrap();

    CoreTestServer {
        port: handle.port(),
        prepared,
        received,
        session_ends,
        _stop: Some(stop_tx),
        _handle: handle,
    }
}

async fn wait_until(mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        if condition() {
            return;
        }
        assert!(Instant::now() < deadline, "condition timed out");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[tokio::test]
async fn core_server_end_to_end_pin_upload_checksum_and_cancel() {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let server_id = identity();
    let client_id = identity();
    let server = start_core_server(&server_id, Some("4242".to_string())).await;
    let addr: SocketAddr = format!("127.0.0.1:{}", server.port).parse().unwrap();
    let client = direct_client(&client_id, &server_id, addr, Duration::from_secs(2));

    let good = b"hello direct upload".to_vec();
    let bad = b"checksum mismatch body".to_vec();
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![
            file_dto("file1", &good, Some(sha256_hex(&good))),
            file_dto("file2", &bad, Some(sha256_hex(b"something else"))),
        ],
    );

    let wrong_pin = client
        .prepare_upload(&payload, Some("0000"), CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(wrong_pin.status_code(), Some(401));

    let prepared = client
        .prepare_upload(&payload, Some("4242"), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(prepared.status_code, 200);
    let prepared = prepared.response.unwrap();
    let token1 = prepared.files.get("file1").unwrap().clone();
    let token2 = prepared.files.get("file2").unwrap().clone();

    assert_eq!(
        client
            .upload(
                &prepared.session_id,
                "file1",
                &token1,
                DirectUpload::from_bytes(Bytes::from(good.clone())),
                None,
                CancellationToken::new(),
            )
            .await
            .unwrap(),
        200
    );
    wait_until(|| server.received.lock().unwrap().contains_key("file1")).await;
    assert_eq!(server.received.lock().unwrap().get("file1").unwrap(), &good);

    let checksum_error = client
        .upload(
            &prepared.session_id,
            "file2",
            &token2,
            DirectUpload::from_bytes(Bytes::from(bad.clone())),
            None,
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert_eq!(checksum_error.status_code(), Some(422));

    let cancel_status = client
        .cancel(&prepared.session_id, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(cancel_status, 200);
    wait_until(|| {
        server
            .session_ends
            .lock()
            .unwrap()
            .iter()
            .any(|(id, reason)| {
                id == &prepared.session_id && *reason == SessionEndReasonV2::Cancelled
            })
    })
    .await;

    let prepared_events = server.prepared.lock().unwrap().clone();
    assert!(!prepared_events.is_empty());
    let (sender_fp, ingress) = &prepared_events[0];
    assert_eq!(sender_fp.as_deref(), Some(client_id.fingerprint.as_str()));
    assert_eq!(ingress, &ServerIngress::Lan);
}

async fn negotiate_direct_tls(
    server_id: &Identity,
    client_id: &Identity,
    versions: &[&'static rustls::SupportedProtocolVersion],
) -> rustls::ProtocolVersion {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let acceptor = {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let certs = vec![CertificateDer::from_pem_slice(server_id.cert.as_bytes()).unwrap()];
        let key = PrivateKeyDer::from_pem_slice(server_id.key.as_bytes()).unwrap();
        let mut config = ServerConfig::builder_with_protocol_versions(versions)
            .with_no_client_auth()
            .with_single_cert(certs, key)
            .unwrap();
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        TlsAcceptor::from(Arc::new(config))
    };
    let (version_tx, version_rx) = oneshot::channel();
    let server_task = tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut tls = acceptor.accept(tcp).await.unwrap();
        let version = tls.get_ref().1.protocol_version().unwrap();
        let _request = read_request(&mut tls, true).await.unwrap();
        let _ = version_tx.send(version);
        write_response(&mut tls, 204, &[], "").await.unwrap();
    });

    let client = direct_client(client_id, server_id, addr, Duration::from_secs(2));
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );
    let result = client
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(result.status_code, 204);
    let version = version_rx.await.unwrap();
    server_task.await.unwrap();
    version
}

/// Direct data TLS follows the LAN client policy and accepts both TLS 1.3
/// and TLS 1.2, negotiated with the peer server.
#[tokio::test]
async fn direct_data_tls_negotiates_tls13_and_tls12() {
    let server_id = identity();
    let client_id = identity();
    assert_eq!(
        negotiate_direct_tls(&server_id, &client_id, &[&rustls::version::TLS13]).await,
        rustls::ProtocolVersion::TLSv1_3
    );
    assert_eq!(
        negotiate_direct_tls(&server_id, &client_id, &[&rustls::version::TLS12]).await,
        rustls::ProtocolVersion::TLSv1_2
    );
}

/// Every request opens a fresh connection with an OS-assigned source port;
/// concurrent requests to the same endpoint run in parallel and never reuse
/// the listening port as a fixed source port.
#[tokio::test]
async fn each_request_uses_a_fresh_connection_with_ephemeral_source_port() {
    let server_id = identity();
    let client_id = identity();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let acceptor = tls_acceptor(&server_id);
    let barrier = Arc::new(Barrier::new(2));
    let (accepted_tx, mut accepted_rx) = mpsc::unbounded_channel::<()>();
    let server_task = tokio::spawn({
        let barrier = barrier.clone();
        async move {
            for _ in 0..2 {
                let (tcp, _) = listener.accept().await.unwrap();
                let acceptor = acceptor.clone();
                let barrier = barrier.clone();
                let accepted_tx = accepted_tx.clone();
                tokio::spawn(async move {
                    let mut tls = acceptor.accept(tcp).await.unwrap();
                    let _request = read_request(&mut tls, true).await.unwrap();
                    let _ = accepted_tx.send(());
                    barrier.wait().await;
                    write_response(&mut tls, 204, &[], "").await.unwrap();
                });
            }
        }
    });

    let source_ports = Arc::new(Mutex::new(Vec::new()));
    let connector: DirectConnector = Arc::new({
        let source_ports = source_ports.clone();
        move || {
            let source_ports = source_ports.clone();
            Box::pin(async move {
                let socket = TcpSocket::new_v4()?;
                socket.bind("127.0.0.1:0".parse().unwrap())?;
                let stream = socket.connect(addr).await?;
                let _ = stream.set_nodelay(true);
                let port = stream.local_addr()?.port();
                source_ports.lock().unwrap().push(port);
                Ok(boxed_stream(stream))
            })
        }
    });
    let client = Arc::new(
        DirectHttpClient::new(
            &client_id.key,
            &client_id.cert,
            Some(server_id.fingerprint.clone()),
            addr.to_string(),
            connector,
        )
        .unwrap()
        .with_connect_timeout(Duration::from_secs(2)),
    );
    let payload = prepare_payload(
        &client_id.fingerprint,
        vec![file_dto("file1", b"hello", None)],
    );

    let first = tokio::spawn({
        let client = client.clone();
        let payload = payload.clone();
        async move {
            client
                .prepare_upload(&payload, None, CancellationToken::new())
                .await
        }
    });
    tokio::time::timeout(Duration::from_secs(2), accepted_rx.recv())
        .await
        .expect("first request was not accepted")
        .expect("server task ended");
    let second = tokio::spawn({
        let client = client.clone();
        let payload = payload.clone();
        async move {
            client
                .prepare_upload(&payload, None, CancellationToken::new())
                .await
        }
    });
    tokio::time::timeout(Duration::from_secs(2), accepted_rx.recv())
        .await
        .expect("second concurrent request must open a separate connection")
        .expect("server task ended");

    assert_eq!(first.await.unwrap().unwrap().status_code, 204);
    assert_eq!(second.await.unwrap().unwrap().status_code, 204);
    server_task.await.unwrap();

    let ports = source_ports.lock().unwrap().clone();
    assert_eq!(ports.len(), 2);
    assert_ne!(ports[0], ports[1]);
    assert_ne!(ports[0], addr.port());
    assert_ne!(ports[1], addr.port());
}
