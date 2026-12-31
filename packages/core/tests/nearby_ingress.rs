#![cfg(feature = "http")]

use localsend::crypto::cert::{fingerprint_from_cert_der, generate_self_signed};
use localsend::http::server::internal::{InternalConfig, InternalEvent};
use localsend::http::server::v2::{PrepareUploadDecisionV2, ServerEventV2, SessionEndReasonV2};
use localsend::http::server::web::{WebConfig, WebMode};
use localsend::http::server::{start_with_port, PeerIp, ServerConfigV2, ServerHandle, TlsConfig};
use localsend::http::state::ClientInfo;
use localsend::model::transfer::FileDto;
use localsend::nearby::admission::{
    lan_binding_for_ip, EntranceKind, IngressEvidence, ServerIngress,
};
use localsend::nearby::bind::{BindExpectation, BoundLink};
use localsend::nearby::grant::{GrantKey, Ticket};
use localsend::nearby::lease::{LeaseId, LeaseSpec, LeaseState, RouteEndpoint};
use localsend::nearby::server_state::{now_ms, NearbyServerState};
use localsend::nearby::wire::{AttemptId, ControlRole, PathKind};
use localsend::nearby::BIND_PATH;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use serde_json::Value;
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex as StdMutex, MutexGuard};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_rustls::TlsConnector;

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

struct IngressServer {
    port: u16,
    addr4: SocketAddr,
    state: Arc<StdMutex<NearbyServerState>>,
    events: mpsc::UnboundedReceiver<ServerEventV2>,
    _internal_rx: mpsc::Receiver<InternalEvent>,
    stop_tx: Option<oneshot::Sender<()>>,
    _handle: ServerHandle,
    restriction_generation: Option<u64>,
}

impl Drop for IngressServer {
    fn drop(&mut self) {
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
    }
}

impl IngressServer {
    fn restrict(&mut self, lan_ip: IpAddr) -> u64 {
        let binding = lan_binding_for_ip(lan_ip)
            .expect("the test host must expose a unique interface binding for the LAN address");
        let generation = {
            let mut guard = lock_state(&self.state);
            guard.begin_entrance_restriction_owned([binding])
        };
        self.restriction_generation = Some(generation);
        generation
    }

    fn end_restriction(&mut self, generation: u64) {
        let ended = {
            let mut guard = lock_state(&self.state);
            guard.end_entrance_restriction(generation)
        };
        assert!(ended, "expected restriction generation to be current");
        self.restriction_generation = None;
    }

    async fn next_event(&mut self) -> ServerEventV2 {
        tokio::time::timeout(Duration::from_secs(3), self.events.recv())
            .await
            .expect("timed out waiting for server event")
            .expect("server event channel closed")
    }

    async fn expect_no_event(&mut self) {
        assert!(
            tokio::time::timeout(Duration::from_millis(120), self.events.recv())
                .await
                .is_err(),
            "unexpected server event"
        );
    }
}

fn lock_state(state: &Arc<StdMutex<NearbyServerState>>) -> MutexGuard<'_, NearbyServerState> {
    state
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

async fn start_server(
    server_id: &Identity,
    nearby: Option<Arc<StdMutex<NearbyServerState>>>,
) -> (IngressServer, IpAddr) {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let state = nearby.unwrap_or_else(|| Arc::new(StdMutex::new(NearbyServerState::new())));
    {
        let mut guard = lock_state(&state);
        guard.set_configured_fingerprint(server_id.fingerprint.clone());
    }
    let (event_tx, mut event_rx) = mpsc::channel::<ServerEventV2>(64);
    let (events_tx, events_rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(event) = event_rx.recv().await {
            if events_tx.send(event).is_err() {
                break;
            }
        }
    });

    let (internal_tx, internal_rx) = mpsc::channel::<InternalEvent>(8);
    let (stop_tx, stop_rx) = oneshot::channel();
    let nearby_config = Some(state.clone());

    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: server_id.cert.clone(),
            private_key: server_id.key.clone(),
        }),
        ClientInfo {
            alias: "Ingress Test Server".to_string(),
            version: "2.2".to_string(),
            device_model: Some("Rust".to_string()),
            device_type: None,
            token: server_id.fingerprint.clone(),
        },
        Some(InternalConfig {
            show_token: "show-token".to_string(),
            event_tx: internal_tx,
        }),
        Some(ServerConfigV2 {
            pin: None,
            verify_checksums: false,
            event_tx,
            nearby: nearby_config,
        }),
        WebConfig {
            mode: WebMode::Upload,
            ..WebConfig::default()
        },
        stop_rx,
    )
    .await
    .expect("server start failed");

    let lan_ip = handle
        .local_addresses()
        .into_iter()
        .find(|addr| addr.is_ipv4())
        .or_else(|| {
            handle
                .local_addresses()
                .into_iter()
                .find(|addr| addr.is_ipv6())
        })
        .map(|addr| addr.ip())
        .expect("no non-loopback local address available for ingress tests");
    let port = handle.port();
    let addr4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);

    (
        IngressServer {
            port,
            addr4,
            state,
            events: events_rx,
            _internal_rx: internal_rx,
            stop_tx: Some(stop_tx),
            _handle: handle,
            restriction_generation: None,
        },
        lan_ip,
    )
}

async fn start_server_without_nearby(server_id: &Identity) -> IngressServer {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let (event_tx, mut event_rx) = mpsc::channel::<ServerEventV2>(16);
    let (events_tx, events_rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(event) = event_rx.recv().await {
            if events_tx.send(event).is_err() {
                break;
            }
        }
    });
    let (internal_tx, internal_rx) = mpsc::channel::<InternalEvent>(8);
    let (stop_tx, stop_rx) = oneshot::channel();
    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: server_id.cert.clone(),
            private_key: server_id.key.clone(),
        }),
        ClientInfo {
            alias: "Ingress Test Server".to_string(),
            version: "2.2".to_string(),
            device_model: Some("Rust".to_string()),
            device_type: None,
            token: server_id.fingerprint.clone(),
        },
        Some(InternalConfig {
            show_token: "show-token".to_string(),
            event_tx: internal_tx,
        }),
        Some(ServerConfigV2 {
            pin: None,
            verify_checksums: false,
            event_tx,
            nearby: None,
        }),
        WebConfig {
            mode: WebMode::Upload,
            ..WebConfig::default()
        },
        stop_rx,
    )
    .await
    .unwrap();
    let port = handle.port();
    IngressServer {
        port,
        addr4: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port),
        state: Arc::new(StdMutex::new(NearbyServerState::new())),
        events: events_rx,
        _internal_rx: internal_rx,
        stop_tx: Some(stop_tx),
        _handle: handle,
        restriction_generation: None,
    }
}

// ---------------------------------------------------------------------------
// TLS HTTP test client
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct PinnedFpVerifier {
    expected: String,
    inner: Arc<dyn ServerCertVerifier>,
}

impl PinnedFpVerifier {
    fn new(server: &Identity) -> Self {
        let server_der = CertificateDer::from_pem_slice(server.cert.as_bytes()).unwrap();
        let mut roots = RootCertStore::empty();
        roots.add(server_der).unwrap();
        let inner = WebPkiServerVerifier::builder(Arc::new(roots))
            .build()
            .unwrap();
        Self {
            expected: server.fingerprint.clone(),
            inner,
        }
    }
}

impl ServerCertVerifier for PinnedFpVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let actual = fingerprint_from_cert_der(end_entity.as_ref());
        if actual != self.expected {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::ApplicationVerificationFailure,
            ));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

fn connector_for(client: Option<&Identity>, server: &Identity) -> TlsConnector {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let builder = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedFpVerifier::new(server)));
    let mut config = match client {
        Some(client) => {
            let certs = vec![CertificateDer::from_pem_slice(client.cert.as_bytes()).unwrap()];
            let key = PrivateKeyDer::from_pem_slice(client.key.as_bytes()).unwrap();
            builder.with_client_auth_cert(certs, key).unwrap()
        }
        None => builder.with_no_client_auth(),
    };
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    TlsConnector::from(Arc::new(config))
}

fn parse_http_response(raw: &[u8]) -> (u16, HashMap<String, String>, String) {
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response missing header terminator");
    let head = String::from_utf8_lossy(&raw[..split]);
    let body = String::from_utf8_lossy(&raw[split + 4..]).to_string();
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap_or_default();
    let status = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .expect("invalid HTTP status line");
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }
    (status, headers, body)
}

async fn raw_https(
    connector: &TlsConnector,
    addr: SocketAddr,
    method: &str,
    target: &str,
    body: &[u8],
) -> (u16, HashMap<String, String>, String) {
    let tcp = tokio::time::timeout(Duration::from_secs(3), TcpStream::connect(addr))
        .await
        .expect("TCP connect timed out")
        .expect("TCP connect failed");
    let server_name = ServerName::try_from("yolocal-nearby.invalid").unwrap();
    let mut tls = tokio::time::timeout(Duration::from_secs(3), connector.connect(server_name, tcp))
        .await
        .expect("TLS connect timed out")
        .expect("TLS connect failed");

    let head = format!(
        "{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    tls.write_all(head.as_bytes()).await.unwrap();
    if !body.is_empty() {
        tls.write_all(body).await.unwrap();
    }
    tls.flush().await.unwrap();

    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(6), tls.read_to_end(&mut raw))
        .await
        .expect("HTTP response timed out")
        .expect("HTTP response read failed");
    parse_http_response(&raw)
}

fn encode_query(params: &[(&str, &str)]) -> String {
    form_urlencoded::Serializer::new(String::new())
        .extend_pairs(params.iter().copied())
        .finish()
}

// ---------------------------------------------------------------------------
// Protocol helpers
// ---------------------------------------------------------------------------

struct BindFixture {
    attempt: AttemptId,
    path_epoch: u32,
    sender_port: u16,
    ticket: String,
    lease_id: LeaseId,
}

fn setup_receiver_binding(
    state: &Arc<StdMutex<NearbyServerState>>,
    attempt: AttemptId,
    path_epoch: u32,
    sender_port: u16,
    sender_fp: &str,
    local_fp: &str,
) -> BindFixture {
    setup_receiver_binding_custom(
        state,
        attempt,
        path_epoch,
        sender_port,
        sender_fp,
        local_fp,
        vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST)),
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn setup_receiver_binding_custom(
    state: &Arc<StdMutex<NearbyServerState>>,
    attempt: AttemptId,
    path_epoch: u32,
    sender_port: u16,
    sender_fp: &str,
    local_fp: &str,
    local_addresses: Vec<IpAddr>,
    expected_local: Option<IpAddr>,
    expires_at_ms: Option<u64>,
) -> BindFixture {
    let now = now_ms();
    let mut guard = lock_state(state);
    let lease_id = guard
        .leases
        .register(
            LeaseSpec {
                kind: PathKind::Direct,
                attempt_id: attempt,
                path_epoch,
                local_role: ControlRole::Receiver,
                expected_fingerprint: sender_fp.to_string(),
                remote: RouteEndpoint::Tcp {
                    host: "127.0.0.1".to_string(),
                    port: sender_port,
                },
                local: None,
                expires_at_ms,
                network_ref: None,
                local_addresses,
                interface_name: None,
            },
            now,
        )
        .expect("lease registration failed");
    let grant = guard.grants.issue(
        GrantKey {
            attempt_id: attempt,
            path_epoch,
            receiver_fp: local_fp.to_string(),
            sender_fp: sender_fp.to_string(),
        },
        now,
    );
    guard.bind.expect(
        BindExpectation {
            attempt_id: attempt,
            path_epoch,
            peer_fp: sender_fp.to_string(),
            sender_port: Some(sender_port),
            local_addr: expected_local,
        },
        now,
    );
    BindFixture {
        attempt,
        path_epoch,
        sender_port,
        ticket: grant.ticket.to_base64url(),
        lease_id,
    }
}

fn bind_body(fixture: &BindFixture) -> String {
    serde_json::json!({
        "v": 1,
        "attemptId": fixture.attempt.to_base64url(),
        "pathEpoch": fixture.path_epoch,
        "ticket": fixture.ticket,
        "senderPort": fixture.sender_port,
    })
    .to_string()
}

fn bind_body_for(
    attempt: AttemptId,
    path_epoch: u32,
    ticket: impl Into<String>,
    sender_port: Option<u16>,
    reverse_stream_id: Option<u64>,
) -> String {
    let mut value = serde_json::json!({
        "v": 1,
        "attemptId": attempt.to_base64url(),
        "pathEpoch": path_epoch,
        "ticket": ticket.into(),
    });
    let obj = value.as_object_mut().unwrap();
    if let Some(port) = sender_port {
        obj.insert("senderPort".to_string(), serde_json::json!(port));
    }
    if let Some(stream_id) = reverse_stream_id {
        obj.insert("reverseStreamId".to_string(), serde_json::json!(stream_id));
    }
    value.to_string()
}

fn prepare_body(fingerprint: &str, files: &[(&str, &[u8])]) -> String {
    let mut map = serde_json::Map::new();
    for (id, bytes) in files {
        let dto = FileDto {
            id: (*id).to_string(),
            file_name: format!("{id}.bin"),
            size: bytes.len() as u64,
            file_type: "application/octet-stream".to_string(),
            sha256: None,
            preview: None,
            metadata: None,
        };
        map.insert((*id).to_string(), serde_json::to_value(dto).unwrap());
    }
    let payload = serde_json::json!({
        "info": {
            "alias": "Ingress Sender",
            "version": "2.2",
            "fingerprint": fingerprint,
            "port": 53317,
            "protocol": "https",
            "download": false,
        },
        "files": Value::Object(map),
    });
    payload.to_string()
}

fn upload_target(session_id: &str, file_id: &str, token: &str) -> String {
    format!(
        "/api/localsend/v2/upload?{}",
        encode_query(&[
            ("sessionId", session_id),
            ("fileId", file_id),
            ("token", token),
        ])
    )
}

fn cancel_target(session_id: &str) -> String {
    format!(
        "/api/localsend/v2/cancel?{}",
        encode_query(&[("sessionId", session_id)])
    )
}

async fn bind_with_fixture(
    connector: &TlsConnector,
    addr: SocketAddr,
    fixture: &BindFixture,
) -> (u16, String) {
    let (status, _, body) = raw_https(
        connector,
        addr,
        "POST",
        BIND_PATH,
        bind_body(fixture).as_bytes(),
    )
    .await;
    (status, body)
}

struct Prepared {
    session_id: String,
    tokens: HashMap<String, String>,
    ingress: ServerIngress,
    sender_fingerprint: Option<String>,
    ip: PeerIp,
}

async fn prepare_and_accept(
    server: &mut IngressServer,
    connector: &TlsConnector,
    addr: SocketAddr,
    sender_fp: &str,
    files: &[(&str, &[u8])],
) -> Prepared {
    let body = prepare_body(sender_fp, files);
    let request = tokio::spawn({
        let connector = connector.clone();
        async move {
            raw_https(
                &connector,
                addr,
                "POST",
                "/api/localsend/v2/prepare-upload",
                body.as_bytes(),
            )
            .await
        }
    });
    let event = server.next_event().await;
    let ServerEventV2::PrepareUpload {
        session_id: event_session,
        ip,
        ingress,
        sender_fingerprint,
        files: event_files,
        decision_tx,
        ..
    } = event
    else {
        panic!("expected PrepareUpload event");
    };
    let _ = decision_tx.send(PrepareUploadDecisionV2::Accept(
        event_files.keys().cloned().collect(),
    ));
    let (status, _, response_body) = request.await.unwrap();
    assert_eq!(status, 200, "prepare failed: {response_body}");
    let parsed: Value = serde_json::from_str(&response_body).unwrap();
    let session_id = parsed["sessionId"].as_str().unwrap().to_string();
    assert_eq!(session_id, event_session);
    let tokens = parsed["files"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
        .collect();
    Prepared {
        session_id,
        tokens,
        ingress,
        sender_fingerprint,
        ip,
    }
}

async fn upload_and_capture(
    server: &mut IngressServer,
    connector: &TlsConnector,
    addr: SocketAddr,
    session_id: &str,
    file_id: &str,
    token: &str,
    bytes: &[u8],
) -> (u16, String, Vec<u8>) {
    let target = upload_target(session_id, file_id, token);
    let body = bytes.to_vec();
    let request = tokio::spawn({
        let connector = connector.clone();
        let target = target.clone();
        async move { raw_https(&connector, addr, "POST", &target, &body).await }
    });
    let event = server.next_event().await;
    let ServerEventV2::FileUpload {
        file_id: event_file_id,
        target_tx,
        ..
    } = event
    else {
        panic!("expected FileUpload event");
    };
    assert_eq!(event_file_id, file_id);
    let (binary_tx, mut binary_rx) = mpsc::channel(16);
    let (result_tx, result_rx) = oneshot::channel();
    target_tx
        .send(
            localsend::http::server::common::save::FileUploadTarget::Stream {
                binary_tx,
                result_rx,
            },
        )
        .unwrap();
    let collector: JoinHandle<Vec<u8>> = tokio::spawn(async move {
        let mut received = Vec::new();
        while let Some(chunk) = binary_rx.recv().await {
            received.extend_from_slice(&chunk);
        }
        let _ = result_tx.send(Ok(()));
        received
    });
    let (status, _, response_body) = request.await.unwrap();
    let received = collector.await.unwrap();
    (status, response_body, received)
}

async fn open_tls_upload(
    server: &mut IngressServer,
    connector: &TlsConnector,
    addr: SocketAddr,
    session_id: &str,
    file_id: &str,
    token: &str,
    bytes: &[u8],
) -> (
    tokio_rustls::client::TlsStream<TcpStream>,
    JoinHandle<Vec<u8>>,
) {
    let tcp = tokio::time::timeout(Duration::from_secs(3), TcpStream::connect(addr))
        .await
        .expect("TCP connect timed out")
        .expect("TCP connect failed");
    let server_name = ServerName::try_from("yolocal-nearby.invalid").unwrap();
    let mut tls = tokio::time::timeout(Duration::from_secs(3), connector.connect(server_name, tcp))
        .await
        .expect("TLS connect timed out")
        .expect("TLS connect failed");

    let target = upload_target(session_id, file_id, token);
    let head = format!(
        "POST {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
        bytes.len()
    );
    tls.write_all(head.as_bytes()).await.unwrap();
    tls.write_all(bytes).await.unwrap();
    tls.flush().await.unwrap();

    let event = server.next_event().await;
    let ServerEventV2::FileUpload {
        file_id: event_file_id,
        target_tx,
        ..
    } = event
    else {
        panic!("expected FileUpload event");
    };
    assert_eq!(event_file_id, file_id);
    let (binary_tx, mut binary_rx) = mpsc::channel(16);
    let (result_tx, result_rx) = oneshot::channel();
    target_tx
        .send(
            localsend::http::server::common::save::FileUploadTarget::Stream {
                binary_tx,
                result_rx,
            },
        )
        .unwrap();
    let collector = tokio::spawn(async move {
        let mut received = Vec::new();
        while let Some(chunk) = binary_rx.recv().await {
            received.extend_from_slice(&chunk);
        }
        let _ = result_tx.send(Ok(()));
        received
    });
    (tls, collector)
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[tokio::test]
async fn restricted_entrance_blocks_routes_until_bound_then_only_v2() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);

    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let lan_addr = SocketAddr::new(lan_ip, server.port);

    let blocked: Vec<(&str, &str, &[u8])> = vec![
        ("GET", "/", b""),
        ("GET", "/i18n.json", b""),
        ("POST", "/api/localsend/v2/prepare-download", b"{}"),
        (
            "GET",
            "/api/localsend/v2/download?sessionId=x&fileId=y",
            b"",
        ),
        ("POST", "/api/localsend/v2/register", b"{}"),
        ("GET", "/api/localsend/v2/info", b""),
        ("GET", "/api/localsend/v1/info", b""),
        ("POST", "/api/localsend/v3/register", b"{}"),
        ("POST", "/api/localsend/v3/nonce", b"{}"),
        ("POST", "/api/localsend/v2/show?token=show-token", b"{}"),
        ("POST", "/api/localsend/v2/prepare-upload", b"{}"),
        (
            "POST",
            "/api/localsend/v2/upload?sessionId=x&fileId=y&token=z",
            b"data",
        ),
        ("POST", "/api/localsend/v2/cancel?sessionId=x", b""),
        ("GET", BIND_PATH, b""),
    ];
    for (method, target, body) in &blocked {
        let (status, _, _) = raw_https(&connector, nearby, method, target, body).await;
        assert_eq!(
            status, 403,
            "unbound temporary entrance must reject {method} {target}"
        );
    }
    server.expect_no_event().await;

    let fixture = setup_receiver_binding(
        &state,
        AttemptId([0x21; 16]),
        3,
        52001,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let (status, bind_response) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "bind failed: {bind_response}");
    let bind_json: Value = serde_json::from_str(&bind_response).unwrap();
    assert_eq!(bind_json["v"], 1);
    assert_eq!(
        bind_json["attemptId"].as_str(),
        Some(fixture.attempt.to_base64url().as_str())
    );
    assert_eq!(bind_json["pathEpoch"], fixture.path_epoch);

    // Web, internal, discovery, v3 and non-v2 routes stay closed even after binding.
    for (method, target, body) in &blocked[..10] {
        let (status, _, _) = raw_https(&connector, nearby, method, target, body).await;
        assert_eq!(
            status, 403,
            "bound receiver entrance must not allow {method} {target}"
        );
    }
    let (status, _, _) = raw_https(&connector, nearby, "POST", BIND_PATH, b"{}").await;
    assert_eq!(status, 400);

    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", b"first-file"), ("file2", b"second-file")],
    )
    .await;
    let expected_ingress = ServerIngress::Nearby {
        attempt_id: fixture.attempt.to_base64url(),
        path_epoch: fixture.path_epoch,
        peer_fingerprint: sender.fingerprint.clone(),
        lease_id: fixture.lease_id.0,
    };
    assert_eq!(prepared.ingress, expected_ingress);
    assert_eq!(
        prepared.sender_fingerprint.as_deref(),
        Some(sender.fingerprint.as_str())
    );
    assert_eq!(prepared.ip.ip, IpAddr::V4(Ipv4Addr::LOCALHOST));

    let token1 = prepared.tokens.get("file1").unwrap();
    let (upload_status, _, received) = upload_and_capture(
        &mut server,
        &connector,
        nearby,
        &prepared.session_id,
        "file1",
        token1,
        b"first-file",
    )
    .await;
    assert_eq!(upload_status, 200);
    assert_eq!(received, b"first-file");

    let (cancel_status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target(&prepared.session_id),
        b"",
    )
    .await;
    assert_eq!(cancel_status, 200);
    match server.next_event().await {
        ServerEventV2::SessionEnd { session_id, reason } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(reason, SessionEndReasonV2::Cancelled);
        }
        other => panic!("expected SessionEnd, got {other:?}"),
    }

    // The frozen LAN entrance keeps its web/register/info behavior on the same
    // port while the temporary entrance is restricted.
    let lan_connector = connector_for(Some(&sender), &server_id);
    let (status, _, _) = raw_https(&lan_connector, lan_addr, "GET", "/", b"").await;
    assert_eq!(status, 200);
    let (status, _, info_body) = raw_https(
        &lan_connector,
        lan_addr,
        "GET",
        "/api/localsend/v2/info",
        b"",
    )
    .await;
    assert_eq!(status, 200);
    let info: Value = serde_json::from_str(&info_body).unwrap();
    assert_eq!(
        info["fingerprint"].as_str(),
        Some(server_id.fingerprint.as_str())
    );
    let register_body = serde_json::json!({
        "alias": "LAN Sender",
        "version": "2.2",
        "fingerprint": sender.fingerprint,
        "port": 53317,
        "protocol": "https",
        "download": false,
    })
    .to_string();
    let (status, _, _) = raw_https(
        &lan_connector,
        lan_addr,
        "POST",
        "/api/localsend/v2/register",
        register_body.as_bytes(),
    )
    .await;
    assert_eq!(status, 200);
    match server.next_event().await {
        ServerEventV2::Register { info, .. } => {
            assert_eq!(info.fingerprint, sender.fingerprint)
        }
        other => panic!("expected Register, got {other:?}"),
    }
}

#[tokio::test]
async fn bind_status_matrix_replay_and_body_limit() {
    let server_id = identity();
    let sender = identity();
    let other = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let other_connector = connector_for(Some(&other), &server_id);
    let anonymous_connector = connector_for(None, &server_id);
    let nearby = server.addr4;
    let lan_addr = SocketAddr::new(lan_ip, server.port);

    let attempt = AttemptId([0x31; 16]);
    let port = 51000;

    // Malformed / structurally invalid bodies: 400.
    let invalid_bodies = vec![
        "{".to_string(),
        "[]".to_string(),
        serde_json::json!({
            "v": 2,
            "attemptId": attempt.to_base64url(),
            "pathEpoch": 1,
            "ticket": Ticket::random().to_base64url(),
            "senderPort": port,
        })
        .to_string(),
        bind_body_for(
            attempt,
            1,
            Ticket::random().to_base64url(),
            Some(port),
            Some(7),
        ),
        bind_body_for(attempt, 1, Ticket::random().to_base64url(), None, None),
        serde_json::json!({
            "v": 1,
            "attemptId": "abc",
            "pathEpoch": 1,
            "ticket": Ticket::random().to_base64url(),
            "senderPort": port,
        })
        .to_string(),
        serde_json::json!({
            "v": 1,
            "attemptId": attempt.to_base64url(),
            "pathEpoch": 1,
            "ticket": "abc",
            "senderPort": port,
        })
        .to_string(),
    ];
    for body in &invalid_bodies {
        let (status, _, _) =
            raw_https(&connector, nearby, "POST", BIND_PATH, body.as_bytes()).await;
        assert_eq!(status, 400, "body should be 400: {body}");
    }
    let unknown_field = serde_json::json!({
        "v": 1,
        "attemptId": attempt.to_base64url(),
        "pathEpoch": 1,
        "ticket": Ticket::random().to_base64url(),
        "senderPort": port,
        "extra": true,
    })
    .to_string();
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        unknown_field.as_bytes(),
    )
    .await;
    assert_eq!(status, 400);
    let duplicate_key = format!(
        r#"{{"v":1,"v":1,"attemptId":"{}","pathEpoch":1,"ticket":"{}","senderPort":{port}}}"#,
        attempt.to_base64url(),
        Ticket::random().to_base64url()
    );
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        duplicate_key.as_bytes(),
    )
    .await;
    assert_eq!(status, 400);

    // Oversized body: 413 (enforced while streaming, not after buffering).
    let oversized = vec![b' '; 1025];
    let (status, _, _) = raw_https(&connector, nearby, "POST", BIND_PATH, &oversized).await;
    assert_eq!(status, 413);

    // Validly shaped request without an active lease: 403.
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        bind_body_for(
            attempt,
            1,
            Ticket::random().to_base64url(),
            Some(port),
            None,
        )
        .as_bytes(),
    )
    .await;
    assert_eq!(status, 403);

    // Non-temporary entrances: 404.
    let fixture = setup_receiver_binding(
        &state,
        attempt,
        1,
        port,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let request_body = bind_body(&fixture);
    let (status, _, _) = raw_https(
        &connector,
        lan_addr,
        "POST",
        BIND_PATH,
        request_body.as_bytes(),
    )
    .await;
    assert_eq!(status, 404, "LAN entrance must not expose bind");

    // No client certificate on a temporary entrance: 403 (web mode keeps
    // client cert optional at TLS, so the handler itself rejects it).
    let (status, _, _) = raw_https(
        &anonymous_connector,
        nearby,
        "POST",
        BIND_PATH,
        request_body.as_bytes(),
    )
    .await;
    assert_eq!(status, 403);

    // Ticket, identity, epoch and port mismatches: 403.
    let wrong_ticket = bind_body_for(
        fixture.attempt,
        fixture.path_epoch,
        Ticket::random().to_base64url(),
        Some(fixture.sender_port),
        None,
    );
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        wrong_ticket.as_bytes(),
    )
    .await;
    assert_eq!(status, 403);

    let wrong_attempt = bind_body_for(
        AttemptId([0x32; 16]),
        fixture.path_epoch,
        fixture.ticket.clone(),
        Some(fixture.sender_port),
        None,
    );
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        wrong_attempt.as_bytes(),
    )
    .await;
    assert_eq!(status, 403);

    let wrong_epoch = bind_body_for(
        fixture.attempt,
        fixture.path_epoch + 1,
        fixture.ticket.clone(),
        Some(fixture.sender_port),
        None,
    );
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        wrong_epoch.as_bytes(),
    )
    .await;
    assert_eq!(status, 403);

    let wrong_port = bind_body_for(
        fixture.attempt,
        fixture.path_epoch,
        fixture.ticket.clone(),
        Some(fixture.sender_port + 1),
        None,
    );
    let (status, _, _) =
        raw_https(&connector, nearby, "POST", BIND_PATH, wrong_port.as_bytes()).await;
    assert_eq!(status, 403);

    let (status, _, _) = raw_https(
        &other_connector,
        nearby,
        "POST",
        BIND_PATH,
        request_body.as_bytes(),
    )
    .await;
    assert_eq!(status, 403, "different certificate must not use the grant");

    // Bind once and publish exactly one link.
    let mut bind_rx = {
        let guard = lock_state(&state);
        guard.subscribe_binds()
    };
    let (status, response_body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "valid bind failed: {response_body}");
    let first_response = response_body;
    let BoundLink {
        attempt_id,
        path_epoch,
        lease_id,
        remote_fp,
        ..
    } = bind_rx.try_recv().expect("fresh bind must publish a link");
    assert_eq!(attempt_id, fixture.attempt);
    assert_eq!(path_epoch, fixture.path_epoch);
    assert_eq!(lease_id, fixture.lease_id);
    assert_eq!(remote_fp, sender.fingerprint);
    {
        let guard = lock_state(&state);
        let current = guard.bind.current().expect("bound link missing");
        assert_eq!(current.attempt_id, fixture.attempt);
        assert!(guard.leases.get(fixture.lease_id).unwrap().bound);
    }

    // Exact replay is idempotent (200, same body, no second notification).
    let (status, replay_body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200);
    assert_eq!(replay_body, first_response);
    assert!(bind_rx.try_recv().is_err(), "replay must not re-notify");

    // Body size boundary: exactly 1024 bytes is accepted; 1025 is 413.
    let mut exact = request_body.clone();
    exact.push_str(&" ".repeat(1024 - exact.len()));
    assert_eq!(exact.len(), 1024);
    let (status, _) = {
        let (status, _, body) =
            raw_https(&connector, nearby, "POST", BIND_PATH, exact.as_bytes()).await;
        (status, body)
    };
    assert_eq!(status, 200, "1024 byte body should be accepted");
    let mut too_big = request_body.clone();
    too_big.push_str(&" ".repeat(1025 - too_big.len()));
    assert_eq!(too_big.len(), 1025);
    let (status, _, _) = raw_https(&connector, nearby, "POST", BIND_PATH, too_big.as_bytes()).await;
    assert_eq!(status, 413);

    // Another attempt while a link is occupied: 409.
    let occupied_body = bind_body_for(
        AttemptId([0x33; 16]),
        0,
        Ticket::random().to_base64url(),
        Some(fixture.sender_port),
        None,
    );
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        BIND_PATH,
        occupied_body.as_bytes(),
    )
    .await;
    assert_eq!(status, 409);
}

#[tokio::test]
async fn bind_is_404_when_nearby_disabled() {
    let server_id = identity();
    let sender = identity();
    let server = start_server_without_nearby(&server_id).await;
    let connector = connector_for(Some(&sender), &server_id);
    let attempt = AttemptId([0x44; 16]);
    let body = bind_body_for(
        attempt,
        0,
        Ticket::random().to_base64url(),
        Some(52000),
        None,
    );
    let (status, _, _) =
        raw_https(&connector, server.addr4, "POST", BIND_PATH, body.as_bytes()).await;
    assert_eq!(status, 404);
}

#[tokio::test]
async fn ipv6_wildcard_local_address_is_classified_per_destination() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, _lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let generation = {
        let mut guard = lock_state(&state);
        let binding = lan_binding_for_ip(IpAddr::V6(Ipv6Addr::LOCALHOST))
            .expect("IPv6 loopback must have a unique interface binding");
        guard.begin_entrance_restriction_owned([binding])
    };
    server.restriction_generation = Some(generation);

    let connector = connector_for(Some(&sender), &server_id);
    let addr_v6 = SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), server.port);
    let (status, _, _) = raw_https(&connector, addr_v6, "GET", "/", b"").await;
    assert_eq!(
        status, 200,
        "frozen IPv6 loopback must remain a LAN entrance on the IPv6 wildcard listener"
    );
    let (status, _, _) = raw_https(&connector, server.addr4, "GET", "/", b"").await;
    assert_eq!(
        status, 403,
        "unfrozen IPv4 loopback must be a restricted nearby entrance"
    );
}

#[tokio::test]
async fn session_origins_do_not_cross_and_pending_cancel_matches_origin() {
    let server_id = identity();
    let sender = identity();
    let other = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let other_connector = connector_for(Some(&other), &server_id);
    let nearby = server.addr4;

    let fixture = setup_receiver_binding(
        &state,
        AttemptId([0x51; 16]),
        2,
        53000,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let (status, _) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200);

    // Start an active Nearby session with two accepted files.
    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", b"nearby-one"), ("file2", b"nearby-two")],
    )
    .await;
    let token1 = prepared.tokens.get("file1").unwrap().clone();

    // Lift the restriction: the SAME peer IP (127.0.0.1) and port now classify
    // as LAN, but must not be able to upload to or cancel the Nearby session.
    server.end_restriction(generation);
    let lan_target = upload_target(&prepared.session_id, "file1", &token1);
    let (status, _, _) = raw_https(&connector, nearby, "POST", &lan_target, b"lan-attempt").await;
    assert_eq!(
        status, 403,
        "LAN request must not upload to a Nearby session"
    );

    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target(&prepared.session_id),
        b"",
    )
    .await;
    assert_eq!(status, 200);
    match server.next_event().await {
        ServerEventV2::CancelReceived {
            session_id,
            ingress,
            ip,
        } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(ingress, ServerIngress::Lan);
            assert_eq!(ip.ip, IpAddr::V4(Ipv4Addr::LOCALHOST));
        }
        other => panic!("expected LAN CancelReceived, got {other:?}"),
    }

    // The Nearby session must still be active: re-enable restriction and use
    // the bound sender to upload the first file successfully.
    let _generation2 = server.restrict(lan_ip);
    let (upload_status, upload_body, received) = upload_and_capture(
        &mut server,
        &connector,
        nearby,
        &prepared.session_id,
        "file1",
        &token1,
        b"nearby-one",
    )
    .await;
    assert_eq!(upload_status, 200, "{upload_body}");
    assert_eq!(received, b"nearby-one");

    // A different certificate cannot upload or cancel the Nearby session.
    let other_upload = upload_target(&prepared.session_id, "file2", &token1);
    let (status, _, _) =
        raw_https(&other_connector, nearby, "POST", &other_upload, b"intruder").await;
    assert_eq!(status, 403);
    let (status, _, _) = raw_https(
        &other_connector,
        nearby,
        "POST",
        &cancel_target(&prepared.session_id),
        b"",
    )
    .await;
    assert_eq!(status, 403);

    // Same bound sender cancels the active session.
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target(&prepared.session_id),
        b"",
    )
    .await;
    assert_eq!(status, 200);
    match server.next_event().await {
        ServerEventV2::SessionEnd { session_id, reason } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(reason, SessionEndReasonV2::Cancelled);
        }
        other => panic!("expected SessionEnd, got {other:?}"),
    }

    // Pending prepare-upload: a session-less cancel must match the origin.
    let pending_body = prepare_body(&sender.fingerprint, &[("pending-file", b"pending")]);
    let pending_connector = connector.clone();
    let pending_task = tokio::spawn(async move {
        raw_https(
            &pending_connector,
            nearby,
            "POST",
            "/api/localsend/v2/prepare-upload",
            pending_body.as_bytes(),
        )
        .await
    });
    let held_decision;
    let pending_session_id = match server.next_event().await {
        ServerEventV2::PrepareUpload {
            session_id,
            decision_tx,
            ingress,
            ..
        } => {
            assert!(matches!(ingress, ServerIngress::Nearby { .. }));
            // Keep the decision channel alive but unanswered while cancelling.
            held_decision = decision_tx;
            session_id
        }
        other => panic!("expected PrepareUpload, got {other:?}"),
    };

    // LAN cancel without a session ID from the same IP must not cancel it.
    let status = {
        let ended = {
            let mut guard = lock_state(&state);
            guard.end_entrance_restriction(server.restriction_generation.unwrap())
        };
        assert!(ended);
        let (status, _, _) =
            raw_https(&connector, nearby, "POST", "/api/localsend/v2/cancel", b"").await;
        status
    };
    assert_eq!(status, 200);
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert!(
        !pending_task.is_finished(),
        "LAN cancel must not cancel a Nearby pending prepare"
    );
    assert!(
        server.events.try_recv().is_err(),
        "no abort event expected from the LAN cancel"
    );

    // Nearby same-origin cancel without a session ID DOES cancel it, even
    // though this is a fresh TCP connection with a different source port.
    let _generation3 = server.restrict(lan_ip);
    let (status, _, _) =
        raw_https(&connector, nearby, "POST", "/api/localsend/v2/cancel", b"").await;
    assert_eq!(status, 200);
    let (prepare_status, _, prepare_body_text) =
        tokio::time::timeout(Duration::from_secs(3), pending_task)
            .await
            .expect("pending prepare did not terminate")
            .unwrap();
    assert_eq!(prepare_status, 403);
    assert!(prepare_body_text.contains("Cancelled by sender"));
    match server.next_event().await {
        ServerEventV2::PrepareUploadAborted { session_id } => {
            assert_eq!(session_id, pending_session_id);
        }
        other => panic!("expected PrepareUploadAborted, got {other:?}"),
    }
    drop(held_decision);

    // Local Sender role: only an Active lease allows reverse cancel, and only
    // the cancel path is exposed.
    let sender_attempt = AttemptId([0x52; 16]);
    let sender_lease_id = {
        let mut guard = lock_state(&state);
        guard.bind.release(fixture.lease_id);
        guard.leases.release(fixture.lease_id).unwrap();
        let now = now_ms();
        guard
            .leases
            .register(
                LeaseSpec {
                    kind: PathKind::Direct,
                    attempt_id: sender_attempt,
                    path_epoch: 9,
                    local_role: ControlRole::Sender,
                    expected_fingerprint: sender.fingerprint.clone(),
                    remote: RouteEndpoint::Tcp {
                        host: "127.0.0.1".to_string(),
                        port: 53000,
                    },
                    local: None,
                    expires_at_ms: None,
                    network_ref: None,
                    local_addresses: vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
                    interface_name: None,
                },
                now,
            )
            .unwrap()
    };

    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target("reverse-session"),
        b"",
    )
    .await;
    assert_eq!(status, 200);
    match server.next_event().await {
        ServerEventV2::CancelReceived {
            session_id,
            ingress,
            ..
        } => {
            assert_eq!(session_id, "reverse-session");
            assert_eq!(
                ingress,
                ServerIngress::Nearby {
                    attempt_id: sender_attempt.to_base64url(),
                    path_epoch: 9,
                    peer_fingerprint: sender.fingerprint.clone(),
                    lease_id: sender_lease_id.0,
                }
            );
        }
        other => panic!("expected CancelReceived, got {other:?}"),
    }

    for (method, target) in [
        ("GET", "/"),
        ("POST", "/api/localsend/v2/prepare-upload"),
        (
            "POST",
            "/api/localsend/v2/upload?sessionId=x&fileId=y&token=z",
        ),
    ] {
        let (status, _, _) = raw_https(&connector, nearby, method, target, b"").await;
        assert_eq!(status, 403, "sender lease must reject {method} {target}");
    }

    {
        let mut guard = lock_state(&state);
        guard
            .leases
            .begin_closing(sender_lease_id, now_ms())
            .unwrap();
    }
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target("reverse-session-2"),
        b"",
    )
    .await;
    assert_eq!(status, 403, "Closing sender lease must reject cancel");
}

fn register_lease(
    state: &Arc<StdMutex<NearbyServerState>>,
    attempt: AttemptId,
    path_epoch: u32,
    role: ControlRole,
    expected_fp: &str,
    local_addresses: Vec<IpAddr>,
    expires_at_ms: Option<u64>,
) -> LeaseId {
    let now = now_ms();
    let mut guard = lock_state(state);
    guard
        .leases
        .register(
            LeaseSpec {
                kind: PathKind::Direct,
                attempt_id: attempt,
                path_epoch,
                local_role: role,
                expected_fingerprint: expected_fp.to_string(),
                remote: RouteEndpoint::Tcp {
                    host: "127.0.0.1".to_string(),
                    port: 50000,
                },
                local: None,
                expires_at_ms,
                network_ref: None,
                local_addresses,
                interface_name: None,
            },
            now,
        )
        .unwrap()
}

#[tokio::test]
async fn unconfigured_nearby_rejects_temporary_entrances_while_lan_keeps_working() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    {
        let mut guard = lock_state(&state);
        guard.clear_configured_fingerprint();
    }
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let lan_addr = SocketAddr::new(lan_ip, server.port);

    let blocked: Vec<(&str, &str, &[u8])> = vec![
        ("GET", "/", b""),
        ("GET", "/api/localsend/v2/info", b""),
        ("POST", BIND_PATH, b"{}"),
        ("POST", "/api/localsend/v2/prepare-upload", b"{}"),
        (
            "POST",
            "/api/localsend/v2/upload?sessionId=x&fileId=y&token=z",
            b"data",
        ),
        ("POST", "/api/localsend/v2/cancel?sessionId=x", b""),
    ];
    for (method, target, body) in &blocked {
        let (status, _, _) = raw_https(&connector, nearby, method, target, body).await;
        assert_eq!(
            status, 403,
            "unconfigured temporary entrance must reject {method} {target}"
        );
    }

    // LAN entrance is unaffected while nearby is not configured.
    let (status, _, _) = raw_https(&connector, lan_addr, "GET", "/", b"").await;
    assert_eq!(status, 200);
    let (status, _, _) =
        raw_https(&connector, lan_addr, "GET", "/api/localsend/v2/info", b"").await;
    assert_eq!(status, 200);

    // Once configured, bind works on the temporary entrance.
    {
        let mut guard = lock_state(&state);
        guard.set_configured_fingerprint(server_id.fingerprint.clone());
    }
    let fixture = setup_receiver_binding(
        &state,
        AttemptId([0x71; 16]),
        1,
        50100,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "configured bind failed: {body}");

    // Clearing the configuration rejects the bound temporary entrance again
    // while the LAN entrance keeps working.
    {
        let mut guard = lock_state(&state);
        guard.clear_configured_fingerprint();
    }
    let (status, _, _) = raw_https(
        &connector,
        nearby,
        "POST",
        &cancel_target("some-session"),
        b"",
    )
    .await;
    assert_eq!(status, 403);
    let (status, _, _) = raw_https(&connector, lan_addr, "GET", "/", b"").await;
    assert_eq!(status, 200);
}

#[tokio::test]
async fn bind_and_upload_require_matching_local_entrance_and_lease_local_ip() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;

    // Lease local_addresses does not contain the request's local IP.
    let wrong_ip_fixture = setup_receiver_binding_custom(
        &state,
        AttemptId([0x72; 16]),
        1,
        50200,
        &sender.fingerprint,
        &server_id.fingerprint,
        vec!["192.168.49.1".parse().unwrap()],
        None,
        None,
    );
    let (status, _) = bind_with_fixture(&connector, nearby, &wrong_ip_fixture).await;
    assert_eq!(status, 403);
    {
        let mut guard = lock_state(&state);
        guard.leases.release(wrong_ip_fixture.lease_id).unwrap();
        guard.bind.release_attempt(wrong_ip_fixture.attempt);
    }

    // Empty local_addresses never accepts a bind.
    let empty_fixture = setup_receiver_binding_custom(
        &state,
        AttemptId([0x73; 16]),
        1,
        50300,
        &sender.fingerprint,
        &server_id.fingerprint,
        Vec::new(),
        None,
        None,
    );
    let (status, _) = bind_with_fixture(&connector, nearby, &empty_fixture).await;
    assert_eq!(status, 403);
    {
        let mut guard = lock_state(&state);
        guard.leases.release(empty_fixture.lease_id).unwrap();
        guard.bind.release_attempt(empty_fixture.attempt);
    }

    // Multi-address lease: expectation.local_addr must still match the local
    // IP the connection arrived on.
    let fixture = setup_receiver_binding_custom(
        &state,
        AttemptId([0x74; 16]),
        2,
        50400,
        &sender.fingerprint,
        &server_id.fingerprint,
        vec![
            "127.0.0.1".parse().unwrap(),
            "192.168.49.1".parse().unwrap(),
        ],
        Some("192.168.49.1".parse().unwrap()),
        None,
    );
    let (status, _) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 403, "expectation local IP mismatch must be 403");

    {
        let mut guard = lock_state(&state);
        let now = now_ms();
        guard.bind.expect(
            BindExpectation {
                attempt_id: fixture.attempt,
                path_epoch: fixture.path_epoch,
                peer_fp: sender.fingerprint.clone(),
                sender_port: Some(fixture.sender_port),
                local_addr: Some("127.0.0.1".parse().unwrap()),
            },
            now,
        );
    }
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "matching multi-address bind failed: {body}");
    {
        let guard = lock_state(&state);
        let link = guard.bind.current().expect("bound link missing");
        assert_eq!(
            link.local_addr.map(|addr| addr.ip()),
            Some("127.0.0.1".parse().unwrap())
        );
    }

    // Same remote IP (127.0.0.1) but a different local destination address
    // (127.0.0.2) must not replay the bind, upload, or cancel the link.
    let addr_alt: SocketAddr = SocketAddr::new("127.0.0.2".parse().unwrap(), server.port);
    let (status, _, _) = raw_https(
        &connector,
        addr_alt,
        "POST",
        BIND_PATH,
        bind_body(&fixture).as_bytes(),
    )
    .await;
    assert_eq!(status, 403, "bind replay from another local entrance");

    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", b"local-entrance")],
    )
    .await;
    let token = prepared.tokens.get("file1").unwrap().clone();

    let upload_path = upload_target(&prepared.session_id, "file1", &token);
    let (status, _, _) = raw_https(
        &connector,
        addr_alt,
        "POST",
        &upload_path,
        b"wrong-entrance",
    )
    .await;
    assert_eq!(status, 403, "upload from another local entrance");
    let (status, _, _) = raw_https(
        &connector,
        addr_alt,
        "POST",
        &cancel_target(&prepared.session_id),
        b"",
    )
    .await;
    assert_eq!(status, 403, "cancel from another local entrance");
    server.expect_no_event().await;

    let (upload_status, body, received) = upload_and_capture(
        &mut server,
        &connector,
        nearby,
        &prepared.session_id,
        "file1",
        &token,
        b"local-entrance",
    )
    .await;
    assert_eq!(upload_status, 200, "{body}");
    assert_eq!(received, b"local-entrance");
}

#[tokio::test]
async fn sender_reverse_cancel_only_matches_lease_local_ip_and_sender_role() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let addr_alt: SocketAddr = SocketAddr::new("127.0.0.2".parse().unwrap(), server.port);

    // Active sender lease only lists another local IP.
    let other_ip = register_lease(
        &state,
        AttemptId([0x75; 16]),
        1,
        ControlRole::Sender,
        &sender.fingerprint,
        vec!["127.0.0.2".parse().unwrap()],
        None,
    );
    let (status, _, _) =
        raw_https(&connector, nearby, "POST", &cancel_target("reverse-a"), b"").await;
    assert_eq!(status, 403);
    lock_state(&state).leases.release(other_ip).unwrap();

    // Empty local_addresses rejects reverse cancel.
    let empty = register_lease(
        &state,
        AttemptId([0x76; 16]),
        1,
        ControlRole::Sender,
        &sender.fingerprint,
        Vec::new(),
        None,
    );
    let (status, _, _) =
        raw_https(&connector, nearby, "POST", &cancel_target("reverse-b"), b"").await;
    assert_eq!(status, 403);
    lock_state(&state).leases.release(empty).unwrap();

    // A receiver-role lease never exposes the reverse cancel endpoint.
    let receiver = register_lease(
        &state,
        AttemptId([0x77; 16]),
        1,
        ControlRole::Receiver,
        &sender.fingerprint,
        vec!["127.0.0.1".parse().unwrap()],
        None,
    );
    let (status, _, _) =
        raw_https(&connector, nearby, "POST", &cancel_target("reverse-c"), b"").await;
    assert_eq!(status, 403);
    server.expect_no_event().await;
    lock_state(&state).leases.release(receiver).unwrap();

    // Matching sender lease on both local addresses allows cancel from each.
    let matching = register_lease(
        &state,
        AttemptId([0x78; 16]),
        2,
        ControlRole::Sender,
        &sender.fingerprint,
        vec!["127.0.0.1".parse().unwrap(), "127.0.0.2".parse().unwrap()],
        None,
    );
    for (addr, session) in [(nearby, "reverse-d"), (addr_alt, "reverse-e")] {
        let (status, _, _) =
            raw_https(&connector, addr, "POST", &cancel_target(session), b"").await;
        assert_eq!(status, 200);
        match server.next_event().await {
            ServerEventV2::CancelReceived {
                session_id,
                ingress,
                ..
            } => {
                assert_eq!(session_id, session);
                assert_eq!(
                    ingress,
                    ServerIngress::Nearby {
                        attempt_id: AttemptId([0x78; 16]).to_base64url(),
                        path_epoch: 2,
                        peer_fingerprint: sender.fingerprint.clone(),
                        lease_id: matching.0,
                    }
                );
            }
            other => panic!("expected CancelReceived, got {other:?}"),
        }
    }
}

#[tokio::test]
async fn purge_reclaims_expired_lease_and_clears_stale_bound_link() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let now = now_ms();
    let fixture = setup_receiver_binding_custom(
        &state,
        AttemptId([0x79; 16]),
        3,
        50500,
        &sender.fingerprint,
        &server_id.fingerprint,
        vec!["127.0.0.1".parse().unwrap()],
        Some("127.0.0.1".parse().unwrap()),
        Some(now + 100_000),
    );
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "{body}");

    {
        let mut guard = lock_state(&state);
        guard.purge(now + 1);
        assert!(guard.bind.current().is_some(), "unexpired link must remain");
        guard.purge(now + 200_000);
        assert!(
            guard.bind.current().is_none(),
            "expired bound link must be released"
        );
        assert_eq!(
            guard.leases.get(fixture.lease_id).unwrap().state,
            LeaseState::Released
        );
        assert_eq!(guard.leases.active_count(), 0);
    }

    // The temporary slot can be registered again after purge.
    let reused = register_lease(
        &state,
        AttemptId([0x7a; 16]),
        4,
        ControlRole::Receiver,
        &sender.fingerprint,
        vec!["127.0.0.1".parse().unwrap()],
        None,
    );
    assert!(lock_state(&state).leases.get(reused).is_some());
}

#[tokio::test]
async fn tls_last_upload_response_completion_emits_session_end_once() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;

    let fixture = setup_receiver_binding(
        &state,
        AttemptId([0x7b; 16]),
        5,
        50600,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "{body}");

    let bytes = b"tls-last-file".to_vec();
    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", bytes.as_slice())],
    )
    .await;
    let token = prepared.tokens.get("file1").unwrap().clone();

    let (mut tls, collector) = open_tls_upload(
        &mut server,
        &connector,
        nearby,
        &prepared.session_id,
        "file1",
        &token,
        &bytes,
    )
    .await;
    assert_eq!(collector.await.unwrap(), bytes);
    tokio::time::sleep(Duration::from_millis(100)).await;

    // The response has not been read by the client yet, but the file is
    // already final and cannot be replayed.
    let replay_target = upload_target(&prepared.session_id, "file1", &token);
    let (status, _, _) = raw_https(&connector, nearby, "POST", &replay_target, b"again").await;
    assert_eq!(status, 403);

    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(3), tls.read_to_end(&mut raw))
        .await
        .expect("HTTP response timed out")
        .expect("HTTP response read failed");
    let (status, _, _) = parse_http_response(&raw);
    assert_eq!(status, 200);

    match server.next_event().await {
        ServerEventV2::SessionEnd { session_id, reason } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(reason, SessionEndReasonV2::Finished);
        }
        other => panic!("expected SessionEnd, got {other:?}"),
    }
    server.expect_no_event().await;
}

#[tokio::test]
async fn stale_bind_history_rebinds_under_new_lease_and_republishes() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let mut fixture = setup_receiver_binding(
        &state,
        AttemptId([0x51; 16]),
        3,
        51100,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let mut bind_rx = {
        let guard = lock_state(&state);
        guard.subscribe_binds()
    };
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "first bind failed: {body}");
    let first = bind_rx.try_recv().expect("first bind must publish");
    assert_eq!(first.lease_id, fixture.lease_id);

    // The old lease ends and its bound link is released while the bounded bind
    // history record remains.
    let new_lease_id = {
        let mut guard = lock_state(&state);
        guard.leases.release(fixture.lease_id).unwrap();
        guard.bind.release(fixture.lease_id);
        assert!(guard.bind.current().is_none());
        let now = now_ms();
        guard
            .leases
            .register(
                LeaseSpec {
                    kind: PathKind::Direct,
                    attempt_id: fixture.attempt,
                    path_epoch: fixture.path_epoch,
                    local_role: ControlRole::Receiver,
                    expected_fingerprint: sender.fingerprint.clone(),
                    remote: RouteEndpoint::Tcp {
                        host: "127.0.0.1".to_string(),
                        port: fixture.sender_port,
                    },
                    local: None,
                    expires_at_ms: None,
                    network_ref: None,
                    local_addresses: vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
                    interface_name: None,
                },
                now,
            )
            .expect("register replacement lease")
    };
    fixture.lease_id = new_lease_id;

    // Same ticket and request: stale history must not return a 200 replay that
    // leaves the replacement lease unbound and unpublished.
    let (status, body) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "rebind failed: {body}");
    let published = bind_rx
        .try_recv()
        .expect("rebind under new lease must publish");
    assert_eq!(published.lease_id, new_lease_id);
    assert_eq!(published.attempt_id, fixture.attempt);
    {
        let guard = lock_state(&state);
        let link = guard.bind.current().expect("bound link missing");
        assert_eq!(link.lease_id, new_lease_id);
        assert!(
            guard.leases.get(new_lease_id).unwrap().bound,
            "new lease must be marked bound"
        );
    }
    // Now an identical retry is a true replay and must not re-notify.
    let (status, _) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200);
    assert!(bind_rx.try_recv().is_err(), "replay must not re-notify");
}

#[tokio::test]
async fn admission_requires_interface_ownership_and_on_link_evidence() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let connector = connector_for(Some(&sender), &server_id);
    let lan_addr = SocketAddr::new(lan_ip, server.port);

    // 1. Legacy address-only freeze: the LAN destination address alone no
    //    longer grants ordinary LAN access (fail-closed).
    let generation = {
        let mut guard = lock_state(&state);
        guard.begin_entrance_restriction([lan_ip])
    };
    server.restriction_generation = Some(generation);
    let (status, _, _) = raw_https(&connector, lan_addr, "GET", "/", b"").await;
    assert_eq!(
        status, 403,
        "address-only freeze must not grant ordinary LAN admission"
    );

    // 2. Frozen interface ownership: original LAN keeps working.
    let binding = lan_binding_for_ip(lan_ip).expect("LAN binding");
    let generation = {
        let mut guard = lock_state(&state);
        guard.begin_entrance_restriction_owned([binding])
    };
    server.restriction_generation = Some(generation);
    let (status, _, _) = raw_https(&connector, lan_addr, "GET", "/", b"").await;
    assert_eq!(status, 200, "original LAN with matching ownership must pass");

    // 3. Synthetic evidence: same destination IP on a different interface,
    //    ambiguous ownership, kernel-attested other interface, overlapping
    //    interfaces without kernel proof and off-link sources are all
    //    temporary entrances.
    let ifindex = binding.ifindex.expect("ifindex");
    let prefix = binding.prefix_len.expect("prefix");
    let remote = match lan_ip {
        IpAddr::V4(v4) => IpAddr::V4(Ipv4Addr::from(u32::from(v4) + 1)),
        IpAddr::V6(_) => lan_ip,
    };
    let guard = lock_state(&state);
    let base = IngressEvidence::unknown(lan_ip, remote).with_interface(ifindex, prefix);
    assert_eq!(guard.classify_evidence(Some(&base)), EntranceKind::Lan);
    let other_interface =
        IngressEvidence::unknown(lan_ip, remote).with_interface(ifindex + 1, prefix);
    assert_eq!(
        guard.classify_evidence(Some(&other_interface)),
        EntranceKind::NearbyUnbound
    );
    assert_eq!(
        guard.classify_evidence(Some(&base.ambiguous())),
        EntranceKind::NearbyUnbound
    );
    assert_eq!(
        guard.classify_evidence(Some(&base.with_kernel_ifindex(ifindex + 1))),
        EntranceKind::NearbyUnbound
    );
    assert_eq!(
        guard.classify_evidence(Some(&base.with_overlap(true))),
        EntranceKind::NearbyUnbound
    );
    assert_eq!(
        guard.classify_evidence(Some(&base.with_overlap(true).with_kernel_ifindex(ifindex))),
        EntranceKind::Lan
    );
    let far = match lan_ip {
        IpAddr::V4(v4) => IpAddr::V4(Ipv4Addr::from(u32::from(v4) ^ 0x0001_0000)),
        IpAddr::V6(_) => lan_ip,
    };
    let off_link = IngressEvidence::unknown(lan_ip, far).with_interface(ifindex, prefix);
    assert_eq!(
        guard.classify_evidence(Some(&off_link)),
        EntranceKind::NearbyUnbound
    );
    assert_eq!(guard.classify_evidence(None), EntranceKind::NearbyUnbound);
    drop(guard);
    server.end_restriction(generation);
}

#[tokio::test]
async fn nearby_lease_end_cancels_session_and_emits_session_end_once() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    assert!(
        lock_state(&state).lease_cancel_observer().is_some(),
        "server must install the lease-end session cancellation hook"
    );
    let fixture = setup_receiver_binding(
        &state,
        AttemptId([0x31; 16]),
        1,
        52001,
        &sender.fingerprint,
        &server_id.fingerprint,
    );
    let (status, bind_response) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "bind failed: {bind_response}");
    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", b"alpha"), ("file2", b"beta")],
    )
    .await;

    // Lease ends (release / closing / invalidate / expiry all reach the same
    // observer): the Active v2 session is removed and emits SessionEnd once.
    lock_state(&state).notify_lease_cancelled(fixture.lease_id);
    match server.next_event().await {
        ServerEventV2::SessionEnd { session_id, reason } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(reason, SessionEndReasonV2::Cancelled);
        }
        other => panic!("expected SessionEnd, got {other:?}"),
    }
    // Duplicate notification is a no-op (session slot already cleared).
    lock_state(&state).notify_lease_cancelled(fixture.lease_id);
    server.expect_no_event().await;
    // The old upload token is rejected because the session slot is gone.
    let token = prepared.tokens.get("file1").unwrap();
    let target = upload_target(&prepared.session_id, "file1", token);
    let (upload_status, _, _) = raw_https(&connector, nearby, "POST", &target, b"alpha").await;
    assert_eq!(upload_status, 403);
}

#[tokio::test]
async fn expired_nearby_lease_purge_cancels_active_session() {
    let server_id = identity();
    let sender = identity();
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    let (mut server, lan_ip) = start_server(&server_id, Some(state.clone())).await;
    let _generation = server.restrict(lan_ip);
    let connector = connector_for(Some(&sender), &server_id);
    let nearby = server.addr4;
    let expiry = now_ms() + 600;
    let fixture = setup_receiver_binding_custom(
        &state,
        AttemptId([0x32; 16]),
        1,
        52002,
        &sender.fingerprint,
        &server_id.fingerprint,
        vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST)),
        Some(expiry),
    );
    let (status, bind_response) = bind_with_fixture(&connector, nearby, &fixture).await;
    assert_eq!(status, 200, "bind failed: {bind_response}");
    let prepared = prepare_and_accept(
        &mut server,
        &connector,
        nearby,
        &sender.fingerprint,
        &[("file1", b"alpha")],
    )
    .await;
    tokio::time::sleep(Duration::from_millis(650)).await;
    {
        let mut guard = lock_state(&state);
        guard.purge(now_ms());
        assert_eq!(
            guard.leases.get(fixture.lease_id).unwrap().state,
            LeaseState::Released
        );
    }
    match server.next_event().await {
        ServerEventV2::SessionEnd { session_id, reason } => {
            assert_eq!(session_id, prepared.session_id);
            assert_eq!(reason, SessionEndReasonV2::Cancelled);
        }
        other => panic!("expected SessionEnd after lease expiry, got {other:?}"),
    }
    server.expect_no_event().await;
}
