//! Pinned HTTPS v2 client for temporary nearby networks.
//!
//! Unlike the regular LAN client (reqwest), every request here runs over a
//! caller-provided, already network-bound byte stream, wrapped in tokio-rustls
//! with the same [`PinnedServerCertVerifier`] certificate policy and a
//! mandatory client certificate. Requests are executed with a plain Hyper
//! HTTP/1.1 connection: no proxy, no connection pool across endpoints/certs,
//! and redirects are never followed.
//!
//! Connection setup (the caller's connector plus the TLS handshake) has a 5
//! second budget. Waiting for the receiver to accept a `prepare-upload` and
//! the duration of a file upload are intentionally *not* bounded by it; the
//! caller cancels those through the [`CancellationToken`].

use crate::http::client::server_cert_verifier::PinnedServerCertVerifier;
use crate::http::dto_v2::{
    PrepareUploadRequestDtoV2, PrepareUploadResponseDtoV2, PrepareUploadResultV2,
};
use crate::http::StatusCodeError;
use crate::nearby::bind::{BindError, BindRequest};
use crate::nearby::{BIND_PATH, MAX_BIND_BODY_BYTES};
use bytes::Bytes;
use http_body_util::combinators::UnsyncBoxBody;
use http_body_util::{BodyExt, Full, Limited, StreamBody};
use hyper::body::{Frame, Incoming};
use hyper::client::conn::http1::SendRequest;
use hyper::header::{self, HeaderValue};
use hyper::{Method, Request, StatusCode};
use hyper_util::rt::TokioIo;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName};
use rustls::ClientConfig;
use serde::Deserialize;
use std::future::Future;
use std::io;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::mpsc;
use tokio_rustls::TlsConnector;
use tokio_stream::wrappers::ReceiverStream;
use tokio_util::sync::CancellationToken;

/// Upper bound for JSON and error response bodies. A receiver is a remote
/// peer; an unbounded buffered response could exhaust memory.
const MAX_RESPONSE_BODY_BYTES: usize = 16 * 1024 * 1024;
const MAX_ERROR_BODY_BYTES: usize = 64 * 1024;

/// Upload chunk size read from a file/reader and queued to Hyper.
const UPLOAD_CHUNK_BYTES: usize = 128 * 1024;
/// Number of upload chunks queued ahead (bounds memory per upload).
const UPLOAD_CHANNEL_CAPACITY: usize = 4;

/// Default budget for establishing the caller-provided stream and completing
/// the TLS handshake.
pub const DIRECT_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

const HANDSHAKE_SERVER_NAME: &str = "yolocal-nearby.invalid";

type DirectBody = UnsyncBoxBody<Bytes, io::Error>;

/// Trait alias for the bidirectional stream accepted by [`DirectHttpClient`].
pub trait DirectIo: AsyncRead + AsyncWrite + Unpin + Send {}

impl<T> DirectIo for T where T: AsyncRead + AsyncWrite + Unpin + Send {}

/// A boxed bidirectional byte stream already bound to the lease's network
/// interface (or a managed platform stream).
pub type DirectStream = Pin<Box<dyn DirectIo + 'static>>;

/// Produces a fresh network-bound stream for one HTTP request. The client
/// never dials an address on its own and never pools connections.
pub type DirectConnector = Arc<
    dyn Fn() -> Pin<Box<dyn Future<Output = Result<DirectStream, DirectHttpError>> + Send>>
        + Send
        + Sync,
>;

/// Optional cumulative upload progress callback (`bytes_read` so far).
pub type DirectProgress = Box<dyn FnMut(u64) + Send + 'static>;

#[derive(Debug, Error)]
pub enum DirectHttpError {
    #[error("request cancelled")]
    Cancelled,

    #[error("connection or TLS handshake timed out")]
    ConnectTimeout,

    #[error("TLS error: {0}")]
    Tls(String),

    #[error("TLS configuration error: {0}")]
    Rustls(#[from] rustls::Error),

    #[error("invalid direct HTTP configuration: {0}")]
    Config(String),

    #[error("I/O error: {0}")]
    Io(#[from] io::Error),

    #[error("HTTP error: {0}")]
    Hyper(#[from] hyper::Error),

    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),

    #[error("HTTP {status}{}", message.as_ref().map(|m| format!(": {m}")).unwrap_or_default())]
    Status {
        status: u16,
        message: Option<String>,
    },

    #[error("invalid upload source: {0}")]
    InvalidUpload(String),

    #[error("response body error: {0}")]
    ResponseBody(String),

    #[error("invalid bind request: {0}")]
    Bind(#[from] BindError),

    #[error("bind request body exceeds 1 KiB")]
    BindBodyTooLarge,
}

impl DirectHttpError {
    /// Cancellation equivalent to `ClientError::Cancelled`.
    pub fn is_cancelled(&self) -> bool {
        matches!(self, DirectHttpError::Cancelled)
    }

    /// HTTP status code when the peer answered with a non-success status.
    pub fn status_code(&self) -> Option<u16> {
        match self {
            DirectHttpError::Status { status, .. } => Some(*status),
            _ => None,
        }
    }

    /// Convert a status error into the crate's shared [`StatusCodeError`].
    pub fn into_status_error(self) -> Option<StatusCodeError> {
        match self {
            DirectHttpError::Status { status, message } => {
                Some(StatusCodeError { status, message })
            }
            _ => None,
        }
    }
}

#[derive(Deserialize)]
struct ErrorResponse {
    message: String,
}

struct UploadSource {
    kind: UploadKind,
    length: u64,
}

enum UploadKind {
    Bytes(Bytes),
    Path(PathBuf),
    Reader(Pin<Box<dyn AsyncRead + Unpin + Send + 'static>>),
    #[cfg(unix)]
    Fd(std::fs::File),
}

/// A file upload source with an explicit, exact Content-Length.
///
/// The body reader enforces that exactly [`DirectUpload::len`] bytes are
/// available: ending early or having trailing bytes fails the request body,
/// which aborts the connection instead of silently sending a truncated file.
pub struct DirectUpload {
    source: UploadSource,
}

/// Result of `POST /yolocalsend/nearby/v1/bind`.
///
/// Every HTTP status (200/400/403/404/409/413, ...) is returned as a normal
/// result; only transport, TLS, cancellation and response-read failures are
/// [`DirectHttpError`]s.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BindHttpResult {
    pub status: u16,
    pub body: String,
}

impl DirectUpload {
    /// Upload an in-memory buffer. The length is derived from the buffer.
    pub fn from_bytes(bytes: impl Into<Bytes>) -> Self {
        let bytes = bytes.into();
        let length = bytes.len() as u64;
        Self {
            source: UploadSource {
                kind: UploadKind::Bytes(bytes),
                length,
            },
        }
    }

    /// Upload a regular file path. The current file length is captured now and
    /// enforced while streaming.
    pub fn from_path(path: impl Into<PathBuf>) -> Result<Self, DirectHttpError> {
        let path = path.into();
        let metadata = std::fs::metadata(&path)?;
        if !metadata.is_file() {
            return Err(DirectHttpError::InvalidUpload(
                "upload path is not a regular file".to_string(),
            ));
        }
        Ok(Self {
            source: UploadSource {
                kind: UploadKind::Path(path),
                length: metadata.len(),
            },
        })
    }

    /// Upload from an owned or borrowed async reader of exactly `length` bytes.
    ///
    /// The reader must reach EOF right after `length` bytes. A short read or
    /// extra trailing byte fails the request.
    pub fn from_reader<R>(reader: R, length: u64) -> Self
    where
        R: AsyncRead + Unpin + Send + 'static,
    {
        Self {
            source: UploadSource {
                kind: UploadKind::Reader(Box::pin(reader)),
                length,
            },
        }
    }

    /// Upload from a raw file descriptor on Unix. The descriptor is duplicated
    /// so the caller keeps ownership of the original; the duplicate is closed
    /// when the upload ends or is cancelled.
    #[cfg(unix)]
    pub fn from_fd(fd: std::os::fd::RawFd, length: u64) -> Result<Self, DirectHttpError> {
        use std::os::fd::FromRawFd;
        let duplicate = unsafe { libc::dup(fd) };
        if duplicate < 0 {
            return Err(DirectHttpError::Io(io::Error::last_os_error()));
        }
        // SAFETY: `duplicate` is a fresh descriptor owned by this object.
        let file = unsafe { std::fs::File::from_raw_fd(duplicate) };
        Ok(Self {
            source: UploadSource {
                kind: UploadKind::Fd(file),
                length,
            },
        })
    }

    pub fn len(&self) -> u64 {
        self.source.length
    }

    pub fn is_empty(&self) -> bool {
        self.source.length == 0
    }
}

/// Boxes any compatible stream into the type accepted by [`DirectHttpClient`].
pub fn boxed_stream<S>(stream: S) -> DirectStream
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    Box::pin(stream)
}

/// Convenience connector for tests and local TCP endpoints. Real nearby data
/// paths must supply a stream bound to the lease's interface/network.
pub fn tcp_connector(addr: std::net::SocketAddr) -> DirectConnector {
    Arc::new(move || {
        Box::pin(async move {
            let stream = tokio::net::TcpStream::connect(addr)
                .await
                .map_err(DirectHttpError::Io)?;
            let _ = stream.set_nodelay(true);
            Ok(boxed_stream(stream))
        })
    })
}

fn full_body(bytes: impl Into<Bytes>) -> DirectBody {
    Full::new(bytes.into())
        .map_err(io::Error::other)
        .boxed_unsync()
}

fn encode_query(params: &[(&str, &str)]) -> String {
    if params.is_empty() {
        return String::new();
    }
    format!(
        "?{}",
        form_urlencoded::Serializer::new(String::new())
            .extend_pairs(params.iter().copied())
            .finish()
    )
}

fn v2_target(path: &str, params: &[(&str, &str)]) -> String {
    format!("/api/localsend/v2/{path}{}", encode_query(params))
}

struct ConnectionTask(tokio::task::JoinHandle<()>);

impl Drop for ConnectionTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

struct ReaderTask(tokio::task::JoinHandle<()>);

impl Drop for ReaderTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn collect_error(status: StatusCode, body: Incoming) -> DirectHttpError {
    let bytes = match Limited::new(body, MAX_ERROR_BODY_BYTES).collect().await {
        Ok(collected) => collected.to_bytes(),
        Err(_) => Bytes::new(),
    };
    let text = String::from_utf8_lossy(&bytes);
    let message = match serde_json::from_str::<ErrorResponse>(&text) {
        Ok(error) => error.message,
        Err(_) => text.into_owned(),
    };
    DirectHttpError::Status {
        status: status.as_u16(),
        message: if message.is_empty() {
            None
        } else {
            Some(message)
        },
    }
}

/// Pinned HTTPS v2 client bound to one lease endpoint via a caller-supplied
/// connector. Every method opens a fresh stream + TLS session, sends one
/// request, and drops the connection.
pub struct DirectHttpClient {
    tls_config: Arc<ClientConfig>,
    server_name: ServerName<'static>,
    authority: String,
    connector: DirectConnector,
    connect_timeout: Duration,
}

impl DirectHttpClient {
    /// Builds a client. `private_key_pem`/`cert_pem` are this device's
    /// certificate (mandatory client authentication). `expected_fingerprint`
    /// pins the receiver certificate; `None` accepts any valid certificate and
    /// is only appropriate when the identity was established elsewhere before
    /// this request.
    pub fn new(
        private_key_pem: &str,
        cert_pem: &str,
        expected_fingerprint: Option<String>,
        authority: impl Into<String>,
        connector: DirectConnector,
    ) -> Result<Self, DirectHttpError> {
        let _ = rustls::crypto::ring::default_provider().install_default();

        let certs = vec![CertificateDer::from_pem_slice(cert_pem.as_bytes())
            .map_err(|e| DirectHttpError::Config(format!("invalid certificate PEM: {e}")))?];
        let key = PrivateKeyDer::from_pem_slice(private_key_pem.as_bytes())
            .map_err(|e| DirectHttpError::Config(format!("invalid private key PEM: {e}")))?;

        let verifier = PinnedServerCertVerifier::try_new(cert_pem, expected_fingerprint)
            .map_err(|e| DirectHttpError::Config(format!("server verifier: {e:#}")))?;

        // Direct data TLS follows the LAN client policy: TLS 1.2 and TLS 1.3
        // are both accepted (the peer's server chooses during negotiation).
        // The nearby control channel is separate and enforces TLS 1.3 only.
        let mut tls_config = ClientConfig::builder_with_protocol_versions(&[
            &rustls::version::TLS13,
            &rustls::version::TLS12,
        ])
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_client_auth_cert(certs, key)?;
        tls_config.alpn_protocols = vec![b"http/1.1".to_vec()];

        let server_name = ServerName::try_from(HANDSHAKE_SERVER_NAME.to_string())
            .map_err(|e| DirectHttpError::Config(format!("server name: {e}")))?;

        Ok(Self {
            tls_config: Arc::new(tls_config),
            server_name,
            authority: authority.into(),
            connector,
            connect_timeout: DIRECT_CONNECT_TIMEOUT,
        })
    }

    /// Overrides the default 5 second connect + TLS handshake budget.
    pub fn with_connect_timeout(mut self, timeout: Duration) -> Self {
        self.connect_timeout = timeout;
        self
    }

    async fn open(
        &self,
        cancel: &CancellationToken,
    ) -> Result<(SendRequest<DirectBody>, ConnectionTask), DirectHttpError> {
        let connect = async {
            let stream = (self.connector)().await?;
            let connector = TlsConnector::from(self.tls_config.clone());
            let tls = connector
                .connect(self.server_name.clone(), stream)
                .await
                .map_err(|e| DirectHttpError::Tls(e.to_string()))?;
            let (sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(tls))
                .await
                .map_err(DirectHttpError::Hyper)?;
            Ok::<_, DirectHttpError>((sender, connection))
        };

        let (sender, connection) = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(DirectHttpError::Cancelled),
            result = tokio::time::timeout(self.connect_timeout, connect) => {
                match result {
                    Err(_) => return Err(DirectHttpError::ConnectTimeout),
                    Ok(result) => result?,
                }
            }
        };

        let task = ConnectionTask(tokio::spawn(async move {
            let _ = connection.await;
        }));
        Ok((sender, task))
    }

    fn request_builder(
        &self,
        path: &str,
        params: &[(&str, &str)],
    ) -> hyper::http::request::Builder {
        Request::builder()
            .method(Method::POST)
            .uri(v2_target(path, params))
            .header(header::HOST, &self.authority)
            .header(header::CONNECTION, "close")
    }

    /// `POST /api/localsend/v2/prepare-upload` with the optional PIN in the
    /// query string. 200 returns the parsed body, 204 returns `response: None`,
    /// and every other status (including redirects) becomes
    /// [`DirectHttpError::Status`] exactly like the LAN client's status errors.
    pub async fn prepare_upload(
        &self,
        payload: &PrepareUploadRequestDtoV2,
        pin: Option<&str>,
        cancel: CancellationToken,
    ) -> Result<PrepareUploadResultV2, DirectHttpError> {
        let json = serde_json::to_vec(payload)?;
        let params: Vec<(&str, &str)> = pin.map(|pin| vec![("pin", pin)]).unwrap_or_default();
        let request = self
            .request_builder("prepare-upload", &params)
            .header(header::CONTENT_TYPE, "application/json")
            .body(full_body(Bytes::from(json)))
            .map_err(|e| DirectHttpError::Config(format!("request: {e}")))?;

        let operation = async {
            let (mut sender, guard) = self.open(&cancel).await?;
            let response = sender
                .send_request(request)
                .await
                .map_err(DirectHttpError::Hyper)?;
            let status = response.status();
            let body = response.into_body();

            let result = if status == StatusCode::OK {
                let collected = Limited::new(body, MAX_RESPONSE_BODY_BYTES)
                    .collect()
                    .await
                    .map_err(|e| DirectHttpError::ResponseBody(e.to_string()))?
                    .to_bytes();
                let parsed = serde_json::from_slice::<PrepareUploadResponseDtoV2>(&collected)?;
                Ok(PrepareUploadResultV2 {
                    status_code: status.as_u16(),
                    response: Some(parsed),
                })
            } else if status == StatusCode::NO_CONTENT {
                Ok(PrepareUploadResultV2 {
                    status_code: status.as_u16(),
                    response: None,
                })
            } else {
                Err(collect_error(status, body).await)
            };
            drop(guard);
            result
        };

        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectHttpError::Cancelled),
            result = operation => result,
        }
    }

    /// `POST /yolocalsend/nearby/v1/bind` on a temporary nearby entrance.
    ///
    /// The request is validated locally (version, exactly one peer target,
    /// attempt id and ticket shape), serialized as camelCase JSON and rejected
    /// before any network I/O when it exceeds the 1 KiB protocol body limit.
    /// HTTP statuses such as 400/403/404/409/413 are returned as
    /// [`BindHttpResult`] values; transport, TLS and cancellation failures are
    /// [`DirectHttpError`]s.
    pub async fn bind(
        &self,
        request: &BindRequest,
        cancel: CancellationToken,
    ) -> Result<BindHttpResult, DirectHttpError> {
        let json = serde_json::to_vec(request)?;
        if json.len() > MAX_BIND_BODY_BYTES {
            return Err(DirectHttpError::BindBodyTooLarge);
        }
        request.validate()?;

        let request = Request::builder()
            .method(Method::POST)
            .uri(BIND_PATH)
            .header(header::HOST, &self.authority)
            .header(header::CONNECTION, "close")
            .header(header::CONTENT_TYPE, "application/json")
            .body(full_body(Bytes::from(json)))
            .map_err(|e| DirectHttpError::Config(format!("request: {e}")))?;

        let operation = async {
            let (mut sender, guard) = self.open(&cancel).await?;
            let response = sender
                .send_request(request)
                .await
                .map_err(DirectHttpError::Hyper)?;
            let status = response.status().as_u16();
            let body = Limited::new(response.into_body(), MAX_RESPONSE_BODY_BYTES)
                .collect()
                .await
                .map_err(|e| DirectHttpError::ResponseBody(e.to_string()))?
                .to_bytes();
            drop(guard);
            Ok(BindHttpResult {
                status,
                body: String::from_utf8_lossy(&body).into_owned(),
            })
        };

        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectHttpError::Cancelled),
            result = operation => result,
        }
    }

    /// `POST /api/localsend/v2/upload?sessionId=...&fileId=...&token=...`.
    ///
    /// Streams exactly `content.len()` bytes with a matching Content-Length
    /// and `application/octet-stream`. Returns `Ok(200)` on success; any other
    /// status is exposed as [`DirectHttpError::Status`] (e.g. 403 invalid
    /// token, 422 checksum mismatch).
    pub async fn upload(
        &self,
        session_id: &str,
        file_id: &str,
        token: &str,
        content: DirectUpload,
        progress: Option<DirectProgress>,
        cancel: CancellationToken,
    ) -> Result<u16, DirectHttpError> {
        let length = content.source.length;
        let request = self
            .request_builder(
                "upload",
                &[
                    ("sessionId", session_id),
                    ("fileId", file_id),
                    ("token", token),
                ],
            )
            .header(header::CONTENT_TYPE, "application/octet-stream")
            .header(header::CONTENT_LENGTH, HeaderValue::from(length))
            .body(streaming_body(content.source, progress))
            .map_err(|e| DirectHttpError::Config(format!("request: {e}")))?;

        let operation = async {
            let (mut sender, guard) = self.open(&cancel).await?;
            let response = sender
                .send_request(request)
                .await
                .map_err(DirectHttpError::Hyper)?;
            let status = response.status();
            if status == StatusCode::OK {
                drop(guard);
                return Ok(status.as_u16());
            }
            let error = collect_error(status, response.into_body()).await;
            drop(guard);
            Err(error)
        };

        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectHttpError::Cancelled),
            result = operation => result,
        }
    }

    /// `POST /api/localsend/v2/cancel?sessionId=...`.
    ///
    /// Returns the HTTP status received. Like the LAN client, a non-2xx status
    /// from the cancel endpoint is still exposed as an HTTP result rather than
    /// a transport error; transport/TLS failures remain errors.
    pub async fn cancel(
        &self,
        session_id: &str,
        cancel: CancellationToken,
    ) -> Result<u16, DirectHttpError> {
        let request = self
            .request_builder("cancel", &[("sessionId", session_id)])
            .body(full_body(Bytes::new()))
            .map_err(|e| DirectHttpError::Config(format!("request: {e}")))?;

        let operation = async {
            let (mut sender, guard) = self.open(&cancel).await?;
            let response = sender
                .send_request(request)
                .await
                .map_err(DirectHttpError::Hyper)?;
            let status = response.status().as_u16();
            drop(guard);
            Ok(status)
        };

        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(DirectHttpError::Cancelled),
            result = operation => result,
        }
    }
}

fn streaming_body(source: UploadSource, mut progress: Option<DirectProgress>) -> DirectBody {
    let (tx, rx) = mpsc::channel::<Result<Frame<Bytes>, io::Error>>(UPLOAD_CHANNEL_CAPACITY);
    let length = source.length;
    let kind = source.kind;

    let task = tokio::spawn(async move {
        let result = match kind {
            UploadKind::Bytes(bytes) => stream_bytes(bytes, tx.clone(), &mut progress).await,
            UploadKind::Path(path) => match tokio::fs::File::open(&path).await {
                Ok(file) => stream_exact_reader(file, length, tx.clone(), &mut progress).await,
                Err(err) => Err(err),
            },
            UploadKind::Reader(reader) => {
                stream_exact_reader(reader, length, tx.clone(), &mut progress).await
            }
            #[cfg(unix)]
            UploadKind::Fd(file) => {
                let reader = tokio::fs::File::from_std(file);
                stream_exact_reader(reader, length, tx.clone(), &mut progress).await
            }
        };

        if let Err(err) = result {
            // A closed channel means the request/connection was cancelled or
            // failed; there is nobody left to report the error to.
            let _ = tx.send(Err(err)).await;
        }
    });
    let _reader_task = ReaderTask(task);

    // The stream body owns the receiver; keep the reader task alive for as
    // long as the body is polled by wrapping both in a guard body below.
    let stream = ReceiverStream::new(rx);
    let body = StreamBody::new(stream).boxed_unsync();
    guarded_body(body, _reader_task)
}

/// Keeps the background reader task owned by the request body, so aborting or
/// dropping the body (including on cancellation) aborts the reader as well.
fn guarded_body(body: DirectBody, task: ReaderTask) -> DirectBody {
    struct TaskBody {
        body: DirectBody,
        _task: ReaderTask,
    }

    impl hyper::body::Body for TaskBody {
        type Data = Bytes;
        type Error = io::Error;

        fn poll_frame(
            mut self: Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
            Pin::new(&mut self.body).poll_frame(cx)
        }

        fn is_end_stream(&self) -> bool {
            self.body.is_end_stream()
        }

        fn size_hint(&self) -> hyper::body::SizeHint {
            self.body.size_hint()
        }
    }

    TaskBody { body, _task: task }.boxed_unsync()
}

async fn stream_bytes(
    mut bytes: Bytes,
    tx: mpsc::Sender<Result<Frame<Bytes>, io::Error>>,
    progress: &mut Option<DirectProgress>,
) -> io::Result<()> {
    let mut sent = 0u64;
    while !bytes.is_empty() {
        let take = bytes.len().min(UPLOAD_CHUNK_BYTES);
        let chunk = bytes.split_to(take);
        sent += chunk.len() as u64;
        tx.send(Ok(Frame::data(chunk)))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "upload receiver closed"))?;
        if let Some(callback) = progress.as_mut() {
            callback(sent);
        }
    }
    Ok(())
}

async fn stream_exact_reader<R>(
    mut reader: R,
    length: u64,
    tx: mpsc::Sender<Result<Frame<Bytes>, io::Error>>,
    progress: &mut Option<DirectProgress>,
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
{
    let mut buffer = vec![0u8; UPLOAD_CHUNK_BYTES];
    let mut remaining = length;
    let mut sent = 0u64;

    while remaining > 0 {
        let want = remaining.min(buffer.len() as u64) as usize;
        let read = reader.read(&mut buffer[..want]).await?;
        if read == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "upload source ended before its declared length",
            ));
        }
        remaining -= read as u64;
        sent += read as u64;
        let chunk = Bytes::copy_from_slice(&buffer[..read]);

        // Check for trailing bytes *before* releasing the final chunk, so an
        // over-long source cannot be acknowledged as a complete upload before
        // the error reaches Hyper.
        if remaining == 0 {
            let mut extra = [0u8; 1];
            if reader.read(&mut extra).await? != 0 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "upload source is longer than its declared length",
                ));
            }
        }

        tx.send(Ok(Frame::data(chunk)))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "upload receiver closed"))?;
        if let Some(callback) = progress.as_mut() {
            callback(sent);
        }
    }
    Ok(())
}
