//! Direct HTTPS v2 calls over a leased temporary network path.
//!
//! Every call rebuilds the core `DirectHttpClient` with a connector that
//! re-validates the lease immediately before opening a fresh, locally bound
//! TCP socket (or attaching a managed stream). The client pins the peer
//! certificate from the lease and uses no proxy, redirect or connection pool.

use crate::api::nearby::{NearbyDirectBindResult, NearbyDirectPrepareResult, NearbyEngineEvent};
use crate::nearby_runtime::{LeaseMeta, NearbyEngine, addr, managed, parse_lease_id};
use localsend::http::dto_v2::{PrepareUploadRequestDtoV2, PrepareUploadResultV2};
use localsend::nearby::bind::BindRequest;
use localsend::nearby::direct::{
    BindHttpResult, DirectConnector, DirectHttpClient, DirectHttpError, DirectProgress,
    DirectStream, DirectUpload, boxed_stream,
};
use localsend::nearby::lease::{RouteEndpoint, RouteLease};
use localsend::nearby::wire::{AttemptId, PathKind};
use std::net::{IpAddr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::net::TcpSocket;
use tokio_util::sync::CancellationToken;

const PROGRESS_INTERVAL: Duration = Duration::from_millis(20);
const CANCEL_TIMEOUT: Duration = Duration::from_secs(2);

#[cfg(target_os = "android")]
#[link(name = "android")]
unsafe extern "C" {
    /// NDK multinetwork API: binds `fd` to the network identified by the
    /// opaque handle from `android.net.Network#getNetworkHandle`.
    fn android_setsocknetwork(network: u64, fd: std::ffi::c_int) -> std::ffi::c_int;
}

/// Sends `POST /api/localsend/v2/prepare-upload` over a validated lease.
/// HTTP status errors (401/403/409/429/...) are returned as `status_code`
/// rather than as transport errors.
pub(crate) async fn prepare_direct(
    engine: &Arc<NearbyEngine>,
    lease_id: &str,
    payload_json: &str,
    pin: Option<String>,
    cancel: CancellationToken,
) -> Result<NearbyDirectPrepareResult, String> {
    let lease_id = parse_lease_id(lease_id)?;
    let payload: PrepareUploadRequestDtoV2 =
        serde_json::from_str(payload_json).map_err(|_| "invalid_payload".to_string())?;
    let (client, _) = build_client(engine, lease_id, false, true)?;
    match client
        .prepare_upload(&payload, pin.as_deref(), cancel)
        .await
    {
        Ok(PrepareUploadResultV2 {
            status_code,
            response,
        }) => {
            let response_json = match response {
                Some(response) => Some(
                    serde_json::to_string(&response)
                        .map_err(|_| "response_encode_error".to_string())?,
                ),
                None => None,
            };
            Ok(NearbyDirectPrepareResult {
                status_code,
                response_json,
            })
        }
        Err(DirectHttpError::Status { status, .. }) => Ok(NearbyDirectPrepareResult {
            status_code: status,
            response_json: None,
        }),
        Err(error) => Err(direct_error_code(&error)),
    }
}

/// Streams one file over a validated lease, emitting progress and exactly one
/// terminal event (`DirectUploadFinished` or `DirectUploadFailed`).
#[allow(clippy::too_many_arguments)]
pub(crate) async fn upload_direct(
    engine: &Arc<NearbyEngine>,
    task_id: i64,
    lease_id: &str,
    session_id: String,
    file_id: String,
    token: String,
    path: Option<String>,
    file_descriptor: Option<i32>,
    data: Option<Vec<u8>>,
    content_length: u64,
    cancel: CancellationToken,
) {
    let lease_id = match parse_lease_id(lease_id) {
        Ok(value) => value,
        Err(error) => {
            engine.emit(NearbyEngineEvent::DirectUploadFailed { task_id, error });
            return;
        }
    };
    let task_cancel = cancel.child_token();
    if let Err(error) = engine.register_direct_task(task_id, lease_id, task_cancel.clone()) {
        engine.emit(NearbyEngineEvent::DirectUploadFailed { task_id, error });
        return;
    }

    let result = run_upload(
        engine,
        task_id,
        lease_id,
        session_id,
        file_id,
        token,
        path,
        file_descriptor,
        data,
        content_length,
        task_cancel,
    )
    .await;
    engine.remove_direct_task(task_id);
    match result {
        Ok(()) => engine.emit(NearbyEngineEvent::DirectUploadFinished { task_id }),
        Err(error) => engine.emit(NearbyEngineEvent::DirectUploadFailed { task_id, error }),
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_upload(
    engine: &Arc<NearbyEngine>,
    task_id: i64,
    lease_id: u64,
    session_id: String,
    file_id: String,
    token: String,
    path: Option<String>,
    file_descriptor: Option<i32>,
    data: Option<Vec<u8>>,
    content_length: u64,
    cancel: CancellationToken,
) -> Result<(), String> {
    let (client, _) = build_client(engine, lease_id, false, true)?;
    let content = build_upload_source(data, path, file_descriptor, content_length)?;

    let final_sent = Arc::new(AtomicBool::new(false));
    let final_sent_progress = final_sent.clone();
    let progress_engine = engine.clone();
    let mut last_emit: Option<Instant> = None;
    let progress: DirectProgress = Box::new(move |sent| {
        let is_final = sent >= content_length;
        let now = Instant::now();
        if !is_final && last_emit.is_some_and(|last| now.duration_since(last) < PROGRESS_INTERVAL) {
            return;
        }
        last_emit = Some(now);
        let fraction = if content_length == 0 {
            1.0
        } else {
            (sent as f64 / content_length as f64).min(1.0)
        };
        if is_final {
            final_sent_progress.store(true, Ordering::SeqCst);
        }
        progress_engine.emit(NearbyEngineEvent::DirectUploadProgress { task_id, fraction });
    });

    match client
        .upload(
            &session_id,
            &file_id,
            &token,
            content,
            Some(progress),
            cancel,
        )
        .await
    {
        Ok(200) => {
            if !final_sent.load(Ordering::SeqCst) {
                engine.emit(NearbyEngineEvent::DirectUploadProgress {
                    task_id,
                    fraction: 1.0,
                });
            }
            Ok(())
        }
        Ok(status) => Err(format!("status_{status}")),
        Err(error) => Err(direct_error_code(&error)),
    }
}

fn build_upload_source(
    data: Option<Vec<u8>>,
    path: Option<String>,
    file_descriptor: Option<i32>,
    content_length: u64,
) -> Result<DirectUpload, String> {
    match (data, path, file_descriptor) {
        (Some(data), None, None) => {
            if data.len() as u64 != content_length {
                return Err("content_length_mismatch".to_string());
            }
            Ok(DirectUpload::from_bytes(data))
        }
        (None, Some(path), None) => {
            let upload =
                DirectUpload::from_path(path).map_err(|error| direct_error_code(&error))?;
            if upload.len() != content_length {
                return Err("content_length_mismatch".to_string());
            }
            Ok(upload)
        }
        (None, None, Some(file_descriptor)) => {
            #[cfg(unix)]
            {
                DirectUpload::from_fd(file_descriptor, content_length)
                    .map_err(|error| direct_error_code(&error))
            }
            #[cfg(not(unix))]
            {
                let _ = (file_descriptor, content_length);
                Err("file_descriptor_unsupported".to_string())
            }
        }
        _ => Err("invalid_upload_source".to_string()),
    }
}

/// Sender-initiated `POST /api/localsend/v2/cancel?sessionId=...` against the
/// receiver's bound HTTP server, allowed while the lease is Closing so cleanup
/// can notify the peer before resources are revoked.
pub(crate) async fn cancel_session_direct(
    engine: &Arc<NearbyEngine>,
    lease_id: &str,
    session_id: String,
) -> Result<(), String> {
    let lease_id = parse_lease_id(lease_id)?;
    let (client, _) = build_client(engine, lease_id, true, false)?;
    let cancel = CancellationToken::new();
    let result =
        tokio::time::timeout(CANCEL_TIMEOUT, client.cancel(&session_id, cancel.clone())).await;
    match result {
        Ok(Ok(status)) if (200..300).contains(&status) => Ok(()),
        Ok(Ok(status)) => Err(format!("status_{status}")),
        Ok(Err(error)) => Err(direct_error_code(&error)),
        Err(_) => {
            cancel.cancel();
            Err("timeout".to_string())
        }
    }
}

/// Sends `POST /yolocalsend/nearby/v1/bind` through the core direct HTTP
/// client over a validated sender lease. HTTP statuses (200/400/403/404/409/
/// 413) are returned in `status_code`; transport and TLS failures use stable
/// category strings.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn bind_direct(
    engine: &Arc<NearbyEngine>,
    lease_id: &str,
    attempt_id: &str,
    path_epoch: u32,
    ticket: &str,
    sender_port: Option<u16>,
    reverse_stream_id: Option<u64>,
    cancel: CancellationToken,
) -> Result<NearbyDirectBindResult, String> {
    let lease_id = parse_lease_id(lease_id)?;
    let attempt_id =
        AttemptId::from_base64url(attempt_id).map_err(|_| "invalid_attempt_id".to_string())?;
    let request = BindRequest {
        v: 1,
        attempt_id: attempt_id.to_base64url(),
        path_epoch,
        ticket: ticket.to_string(),
        sender_port,
        reverse_stream_id,
    };
    let (client, _) = build_client(engine, lease_id, false, true)?;
    match client.bind(&request, cancel).await {
        Ok(BindHttpResult { status, body }) => Ok(NearbyDirectBindResult {
            status_code: status,
            response_json: if body.is_empty() { None } else { Some(body) },
        }),
        Err(error) => Err(direct_error_code(&error)),
    }
}

fn build_client(
    engine: &Arc<NearbyEngine>,
    lease_id: u64,
    allow_closing: bool,
    require_sender: bool,
) -> Result<(DirectHttpClient, RouteEndpoint), String> {
    let identity = engine.identity()?;
    let (lease, meta) = engine.direct_lease_state(lease_id, allow_closing, require_sender)?;
    let endpoint = meta.remote.clone();
    let connector = build_connector(engine.clone(), lease_id, allow_closing, require_sender);
    let authority = authority_for(&endpoint);
    let client = DirectHttpClient::new(
        &identity.private_key,
        &identity.cert,
        Some(lease.spec.expected_fingerprint.clone()),
        authority,
        connector,
    )
    .map_err(|error| direct_error_code(&error))?;
    Ok((client, endpoint))
}

fn build_connector(
    engine: Arc<NearbyEngine>,
    lease_id: u64,
    allow_closing: bool,
    require_sender: bool,
) -> DirectConnector {
    Arc::new(move || {
        let engine = engine.clone();
        Box::pin(async move { open_stream(&engine, lease_id, allow_closing, require_sender).await })
    })
}

async fn open_stream(
    engine: &Arc<NearbyEngine>,
    lease_id: u64,
    allow_closing: bool,
    require_sender: bool,
) -> Result<DirectStream, DirectHttpError> {
    let (lease, meta) = engine
        .direct_lease_state(lease_id, allow_closing, require_sender)
        .map_err(DirectHttpError::Config)?;
    match &meta.remote {
        RouteEndpoint::Managed { .. } => {
            let stream_id = meta.managed_stream_id.ok_or_else(|| {
                DirectHttpError::Config("managed_stream_not_attached".to_string())
            })?;
            let io = managed::take_managed_stream_io(stream_id)
                .ok_or_else(|| DirectHttpError::Config("managed_stream_unavailable".to_string()))?;
            Ok(boxed_stream(io))
        }
        RouteEndpoint::Tcp { host, port } => {
            let stream = dial_tcp(&lease, &meta, host, *port).await?;
            Ok(boxed_stream(stream))
        }
    }
}

pub(crate) async fn dial_tcp(
    lease: &RouteLease,
    meta: &LeaseMeta,
    host: &str,
    port: u16,
) -> Result<tokio::net::TcpStream, DirectHttpError> {
    let default_scope = addr::interface_scope(meta.interface_name.as_deref());
    let remote_target = addr::parse_address(host, default_scope)
        .map_err(|_| DirectHttpError::Config("unsupported_host".to_string()))?;
    let remote = addr::socket_addr(remote_target, port);
    let local = local_bind_address(lease, meta, remote)?;
    let needs_binding = !remote.ip().is_loopback() && lease.spec.kind != PathKind::Lan;
    let has_network_binding = android_network_binding_available(lease.spec.network_ref);
    if needs_binding && local.is_none() && !has_network_binding {
        return Err(DirectHttpError::Config(
            "network_binding_required".to_string(),
        ));
    }

    let socket = if remote.is_ipv4() {
        TcpSocket::new_v4()
    } else {
        TcpSocket::new_v6()
    }
    .map_err(DirectHttpError::Io)?;
    // On Android the socket must be associated with the target network before
    // any bind/connect call, otherwise the kernel may pick the default
    // network for the local address or route.
    #[cfg(target_os = "android")]
    if let Some(network_handle) = lease.spec.network_ref {
        bind_socket_to_network(&socket, network_handle)?;
    }
    if let Some(local) = local {
        // Source ports are always assigned by the kernel; a lease's fixed
        // local port is never reused (it may be the local service port).
        socket.bind(local).map_err(DirectHttpError::Io)?;
    }
    let stream = socket.connect(remote).await.map_err(DirectHttpError::Io)?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

fn android_network_binding_available(network_ref: Option<u64>) -> bool {
    #[cfg(target_os = "android")]
    {
        network_ref.is_some()
    }
    #[cfg(not(target_os = "android"))]
    {
        let _ = network_ref;
        false
    }
}

#[cfg(target_os = "android")]
fn bind_socket_to_network(socket: &TcpSocket, network_handle: u64) -> Result<(), DirectHttpError> {
    use std::os::fd::AsRawFd;

    let fd = socket.as_raw_fd();
    // SAFETY: `socket` owns a valid descriptor for the duration of the call;
    // the NDK function only associates it with the supplied network handle.
    let result = unsafe { android_setsocknetwork(network_handle, fd) };
    if result == 0 {
        Ok(())
    } else {
        Err(DirectHttpError::Io(std::io::Error::from_raw_os_error(
            -result,
        )))
    }
}

pub(crate) fn local_bind_address(
    lease: &RouteLease,
    meta: &LeaseMeta,
    remote: SocketAddr,
) -> Result<Option<SocketAddr>, DirectHttpError> {
    let remote_is_v4 = remote.is_ipv4();
    let remote_is_v6_link_local =
        matches!(remote, SocketAddr::V6(v6) if v6.ip().is_unicast_link_local());
    let default_scope = addr::interface_scope(meta.interface_name.as_deref());
    if let Some(RouteEndpoint::Tcp { host, .. }) = &lease.spec.local {
        let parsed = addr::parse_address(host, default_scope)
            .map_err(|_| DirectHttpError::Config("invalid_endpoint".to_string()))?;
        if parsed.port.is_some() {
            return Err(DirectHttpError::Config("invalid_endpoint".to_string()));
        }
        let local = addr::socket_addr(parsed, 0);
        if local.is_ipv4() != remote_is_v4 {
            return Err(DirectHttpError::Config(
                "local_endpoint_family_mismatch".to_string(),
            ));
        }
        return Ok(Some(local));
    }

    for raw in &meta.local_addresses {
        let parsed = addr::parse_address(raw, default_scope)
            .map_err(|_| DirectHttpError::Config("invalid_local_address".to_string()))?;
        if parsed.ip.is_ipv4() == remote_is_v4 {
            return Ok(Some(addr::socket_addr(parsed, 0)));
        }
    }

    if let Some(interface_name) = &meta.interface_name
        && let Some(local) =
            local_address_for_interface(interface_name, remote_is_v4, remote_is_v6_link_local)
    {
        return Ok(Some(local));
    }
    Ok(None)
}

fn local_address_for_interface(
    interface_name: &str,
    remote_is_v4: bool,
    remote_is_v6_link_local: bool,
) -> Option<SocketAddr> {
    let interfaces = if_addrs::get_if_addrs().ok()?;
    let candidates: Vec<_> = interfaces
        .into_iter()
        .filter(|interface| interface.name.eq_ignore_ascii_case(interface_name))
        .collect();
    if remote_is_v4 {
        return candidates
            .into_iter()
            .find_map(|interface| match interface.ip() {
                IpAddr::V4(address) => Some(SocketAddr::V4(SocketAddrV4::new(address, 0))),
                IpAddr::V6(_) => None,
            });
    }
    let mut global = None;
    let mut link_local = None;
    for interface in candidates {
        if let IpAddr::V6(address) = interface.ip() {
            let scope = if address.is_unicast_link_local() {
                interface.index.unwrap_or(0)
            } else {
                0
            };
            let socket = SocketAddr::V6(SocketAddrV6::new(address, 0, 0, scope));
            if address.is_unicast_link_local() {
                if remote_is_v6_link_local {
                    return Some(socket);
                }
                if link_local.is_none() {
                    link_local = Some(socket);
                }
            } else if !remote_is_v6_link_local {
                return Some(socket);
            } else if global.is_none() {
                global = Some(socket);
            }
        }
    }
    global.or(link_local)
}

fn authority_for(endpoint: &RouteEndpoint) -> String {
    match endpoint {
        RouteEndpoint::Tcp { host, port } => {
            let host = host.trim();
            let host = host
                .strip_prefix('[')
                .and_then(|value| value.strip_suffix(']'))
                .unwrap_or(host);
            let host = host.split('%').next().unwrap_or(host);
            if host.parse::<Ipv6Addr>().is_ok() || host.contains(':') {
                format!("[{host}]:{port}")
            } else {
                format!("{host}:{port}")
            }
        }
        RouteEndpoint::Managed { .. } => "managed".to_string(),
    }
}

fn direct_error_code(error: &DirectHttpError) -> String {
    match error {
        DirectHttpError::Cancelled => "cancelled".to_string(),
        DirectHttpError::ConnectTimeout => "connect_timeout".to_string(),
        DirectHttpError::Tls(_) | DirectHttpError::Rustls(_) => "tls_error".to_string(),
        DirectHttpError::Config(message) => safe_config_code(message),
        DirectHttpError::Io(error) => match error.kind() {
            std::io::ErrorKind::TimedOut => "connect_timeout".to_string(),
            std::io::ErrorKind::ConnectionRefused => "connection_refused".to_string(),
            std::io::ErrorKind::ConnectionReset => "connection_reset".to_string(),
            std::io::ErrorKind::ConnectionAborted => "connection_aborted".to_string(),
            _ => "io_error".to_string(),
        },
        DirectHttpError::Hyper(_) => "http_error".to_string(),
        DirectHttpError::Json(_) => "json_error".to_string(),
        DirectHttpError::Status { status, .. } => format!("status_{status}"),
        DirectHttpError::InvalidUpload(_) => "invalid_upload".to_string(),
        DirectHttpError::ResponseBody(_) => "response_error".to_string(),
        DirectHttpError::Bind(_) => "invalid_bind_request".to_string(),
        DirectHttpError::BindBodyTooLarge => "bind_body_too_large".to_string(),
    }
}

fn safe_config_code(message: &str) -> String {
    const KNOWN: &[&str] = &[
        "network_binding_required",
        "managed_stream_not_attached",
        "managed_stream_unavailable",
        "unsupported_host",
        "invalid_endpoint",
        "local_endpoint_family_mismatch",
        "invalid_local_address",
        "unknown_lease",
        "stale_generation",
        "lease_role_mismatch",
        "lease_not_active",
        "lease_expired",
        "endpoint_mismatch",
        "fingerprint_mismatch",
    ];
    if KNOWN.contains(&message) {
        message.to_string()
    } else {
        "config_error".to_string()
    }
}
