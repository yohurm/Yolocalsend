//! FRB entry points for the nearby runtime.
//!
//! All identifiers that can exceed JavaScript's safe integer range and leave
//! the Rust side (`lease_id`, managed `stream_id`, `network_ref`) are decimal
//! strings. Engine and entrance generations remain `u64` and are mapped by
//! flutter_rust_bridge according to its platform integer mapping.

use crate::api::cancel::RsCancellationToken;
use crate::frb_generated::StreamSink;
use crate::nearby_runtime::{self, managed};
use flutter_rust_bridge::frb;
use localsend::nearby::wire::AttemptId;

/// Events emitted by [`nearby_listen`].
#[derive(Clone)]
pub enum NearbyEngineEvent {
    /// The core HTTP server accepted a fresh `/yolocalsend/nearby/v1/bind`.
    Bound {
        attempt_id: String,
        path_epoch: u32,
        peer_fingerprint: String,
        remote_addr: Option<String>,
        sender_port: Option<u16>,
        reverse_stream_id: Option<u64>,
        lease_id: String,
    },

    /// TLS bytes produced by a byte-fed control session. Dart/native must write
    /// these bytes to the control carrier in order.
    ///
    /// For stream carriers (`gatt`, `directControl`, `managed`, `hotspot`) the
    /// bytes are tied to the control message that produced them:
    /// - `seq`: protocol envelope sequence number of that control message
    ///   (`None` for handshake/ticket/close bytes not owned by a message).
    /// - `last`: true on the chunk that completes `seq` (it may contain the
    ///   final bytes or be a zero-byte boundary if the final byte was already
    ///   emitted in an earlier chunk). After the carrier reports write
    ///   completion for that chunk, call [`nearby_control_outbound_written`]
    ///   and only then advance closing -> terminalWritten.
    ///
    /// Aware frames are fragmented/retransmitted in `DatagramStream` and carry
    /// `seq = None, last = false`; their completion relies on the Aware send
    /// callback of the native carrier.
    ControlOutbound {
        control_id: String,
        data: Vec<u8>,
        seq: Option<u32>,
        last: bool,
    },

    /// Carrier write confirmation: Dart called
    /// [`nearby_control_outbound_written`] after its native carrier reported
    /// completion for the `last` chunk of `seq`. Emitted at most once per seq.
    ControlOutboundWritten { control_id: String, seq: u32 },

    /// Mutual TLS control handshake completed; `peer_fingerprint` is the
    /// uppercase SHA-256 of the peer certificate from the TLS handshake.
    ControlHandshake {
        control_id: String,
        peer_fingerprint: String,
    },

    /// A decoded control message, serialized as a `ControlEnvelope` JSON
    /// object. LinkParameters/Grant contents are only delivered here, never
    /// logged.
    ControlMessage {
        control_id: String,
        envelope_json: String,
    },

    /// A control session ended. `reason` is a stable, non-sensitive code.
    ControlClosed { control_id: String, reason: String },

    /// Upload progress fraction in `0.0..=1.0` (throttled to ~50 Hz).
    DirectUploadProgress { task_id: i64, fraction: f64 },

    /// Terminal success event for [`nearby_direct_upload`].
    DirectUploadFinished { task_id: i64 },

    /// Terminal failure event for [`nearby_direct_upload`]. `error` is a
    /// stable category; HTTP status errors use `status_<code>` (for example
    /// `status_422` for the bounded checksum retry path).
    DirectUploadFailed { task_id: i64, error: String },
}

/// Endpoint of a nearby route lease.
pub enum NearbyEndpointSpec {
    Tcp {
        host: String,
        port: u16,
    },
    /// `stream_id` is the decimal opaque id returned by the managed-stream C
    /// ABI.
    Managed {
        stream_id: String,
    },
}

/// Input for [`nearby_activate_lease`].
pub struct NearbyLeaseSpec {
    /// `lan | aware | direct | appleP2p | hotspot`.
    pub kind: String,
    /// 16 random bytes as unpadded Base64URL (22 characters).
    pub attempt_id: String,
    pub path_epoch: u32,
    /// `sender | receiver` (transfer direction of this device).
    pub local_role: String,
    /// Uppercase hex SHA-256 of the expected peer certificate.
    pub expected_fingerprint: String,
    pub remote: NearbyEndpointSpec,
    pub local: Option<NearbyEndpointSpec>,
    /// Unix epoch milliseconds; maps to Dart `int` via FRB's `PlatformInt64`.
    pub expires_at_ms: Option<i64>,
    /// Android opaque network handle (`Network.getNetworkHandle`), decimal.
    pub network_ref: Option<String>,
    /// Candidate local source addresses (IP or IP:port), decimal scope id
    /// allowed for IPv6 link-local addresses.
    pub local_addresses: Option<Vec<String>>,
    /// Local interface name used to choose a source address if no explicit
    /// local endpoint/address matched.
    pub interface_name: Option<String>,
}

/// Result of [`nearby_direct_prepare`].
pub struct NearbyDirectPrepareResult {
    pub status_code: u16,
    /// Serialized `PrepareUploadResponseDtoV2` for 200, `None` for 204 and
    /// non-2xx statuses.
    pub response_json: Option<String>,
}

/// Result of [`nearby_direct_bind`].
pub struct NearbyDirectBindResult {
    pub status_code: u16,
    /// Response body returned by the receiver (JSON for 200; may be empty).
    pub response_json: Option<String>,
}

/// Stores this device's identity for nearby control TLS and direct mTLS.
/// `certificate_hash` is the uppercase hex SHA-256 of the certificate DER and
/// must match `cert`.
pub async fn nearby_configure(
    private_key: String,
    cert: String,
    certificate_hash: String,
) -> Result<(), String> {
    nearby_runtime::global_engine().configure(private_key, cert, certificate_hash)
}

/// Current engine generation. Increments on configure, reset,
/// invalidate-all and server stop.
#[frb(sync)]
pub fn nearby_generation() -> u64 {
    nearby_runtime::global_engine().generation()
}

/// Clears the configured identity, cancels all control/direct tasks and
/// invalidates all leases/grants/expectations/entrance restriction.
pub async fn nearby_reset() -> Result<(), String> {
    nearby_runtime::global_engine().reset()
}

/// Enumerates non-loopback interface IPs, excludes temporary interfaces/leases
/// (and `excluded_ips`), freezes the remaining LAN entrances and enables nearby
/// entrance restriction. Returns the entrance generation.
pub async fn nearby_entrance_begin(excluded_ips: Option<Vec<String>>) -> Result<u64, String> {
    nearby_runtime::global_engine().entrance_begin(excluded_ips)
}

/// Ends the entrance restriction only when `generation` is still current.
pub async fn nearby_entrance_end(generation: u64) -> Result<bool, String> {
    Ok(nearby_runtime::global_engine().entrance_end(generation))
}

/// Registers a route lease. Returns the decimal lease id.
pub async fn nearby_activate_lease(spec: NearbyLeaseSpec) -> Result<String, String> {
    nearby_runtime::global_engine().activate_lease(spec)
}

pub async fn nearby_mark_bound(lease_id: String) -> Result<(), String> {
    let lease_id = nearby_runtime::parse_lease_id(&lease_id)?;
    nearby_runtime::global_engine().mark_bound(lease_id)
}

pub async fn nearby_begin_closing_lease(lease_id: String) -> Result<(), String> {
    let lease_id = nearby_runtime::parse_lease_id(&lease_id)?;
    nearby_runtime::global_engine().begin_closing_lease(lease_id)
}

/// Releases a lease, its bind table entry/expectation and cancels direct tasks
/// bound to it. Safe to call repeatedly; a late release never affects a newer
/// lease id.
pub async fn nearby_release_lease(lease_id: String) -> Result<(), String> {
    let lease_id = nearby_runtime::parse_lease_id(&lease_id)?;
    nearby_runtime::global_engine().release_lease(lease_id)
}

/// Renews an Active route lease, sliding its expiry to `now + max_lease_ttl`
/// (15 minutes by default). Returns the new expiry as Unix milliseconds.
/// Fails with `lease_expired`, `lease_not_active`, `unknown_lease` or
/// `stale_generation`; an expired/closed lease also triggers cancellation of
/// the v2 HTTP session bound to it (SessionEnd) through the server hook.
pub async fn nearby_renew_lease(lease_id: String) -> Result<Option<i64>, String> {
    let lease_id = nearby_runtime::parse_lease_id(&lease_id)?;
    let expiry = nearby_runtime::global_engine().renew_lease(lease_id)?;
    Ok(expiry.map(|ms| ms.min(i64::MAX as u64) as i64))
}

/// Returns the currently bound temporary link as a `Bound` event for
/// consumers that (re)attach after the bind notification, or `None` when no
/// link is currently bound. Core bind state remains the source of truth.
pub async fn nearby_bound_snapshot() -> Result<Option<NearbyEngineEvent>, String> {
    Ok(nearby_runtime::global_engine().bound_snapshot())
}

/// Invalidates every lease/control/direct session and returns the new engine
/// generation as a decimal string. The configured identity is preserved.
pub async fn nearby_invalidate_all() -> Result<String, String> {
    nearby_runtime::global_engine().invalidate_all()
}

/// Registers the expected peer identity/endpoint for a bind attempt.
pub async fn nearby_bind_expect(
    attempt_id: String,
    path_epoch: u32,
    peer_fp: String,
    sender_port: Option<u16>,
    local_addr: Option<String>,
) -> Result<(), String> {
    let attempt_id =
        AttemptId::from_base64url(&attempt_id).map_err(|_| "invalid_attempt_id".to_string())?;
    nearby_runtime::global_engine().bind_expect(
        attempt_id,
        path_epoch,
        peer_fp,
        sender_port,
        local_addr,
    )
}

/// Issues a 32-byte random single-use bind ticket (60 s TTL) bound to the
/// attempt, path epoch and both verified certificates. Returns unpadded
/// Base64URL (43 characters).
pub async fn nearby_issue_grant(
    attempt_id: String,
    path_epoch: u32,
    receiver_fp: String,
    sender_fp: String,
) -> Result<String, String> {
    let attempt_id =
        AttemptId::from_base64url(&attempt_id).map_err(|_| "invalid_attempt_id".to_string())?;
    nearby_runtime::global_engine().issue_grant(attempt_id, path_epoch, &receiver_fp, &sender_fp)
}

/// Creates a byte-fed mutual TLS control session.
///
/// `role` is `sender` or `receiver`; `kind` is `gatt | aware | directControl |
/// managed | hotspot`. `tls_client` must be true for the side that opened the
/// underlying byte stream (it runs the TLS client handshake), independent of
/// whether that side sends files. `expected_fingerprint` pins the peer when
/// provided; otherwise the peer fingerprint is delivered for verification.
pub async fn nearby_control_create(
    role: String,
    kind: String,
    expected_fingerprint: Option<String>,
    tls_client: bool,
    max_message_size: Option<u16>,
) -> Result<String, String> {
    nearby_runtime::control::create_control(
        nearby_runtime::global_engine(),
        &role,
        &kind,
        expected_fingerprint,
        tls_client,
        max_message_size,
    )
}

/// Feeds inbound carrier bytes to the control TLS engine (bounded to 128 KiB;
/// overflow closes the session).
pub async fn nearby_control_feed(control_id: String, data: Vec<u8>) -> Result<(), String> {
    nearby_runtime::control::feed_control(nearby_runtime::global_engine(), &control_id, &data)
}

/// Sends one control body. `message_json` is a JSON object containing the
/// `ControlBody` fields plus `attemptId` and `pathEpoch`; `v`/`seq` may be
/// omitted and are assigned by Rust. Outbound TLS bytes are emitted via
/// `NearbyEngineEvent::ControlOutbound` (with `seq`/`last` tagging on stream
/// carriers). Prefer [`nearby_control_send_seq`] when the assigned seq is
/// needed.
pub async fn nearby_control_send(control_id: String, message_json: String) -> Result<(), String> {
    nearby_runtime::control::send_control(
        nearby_runtime::global_engine(),
        &control_id,
        message_json,
    )
    .await
    .map(|_| ())
}

/// Same as [`nearby_control_send`] but returns the protocol sequence number
/// assigned to the message (the same `seq` carried by the tagged
/// `ControlOutbound` chunks and by the peer-visible envelope).
pub async fn nearby_control_send_seq(
    control_id: String,
    message_json: String,
) -> Result<u32, String> {
    nearby_runtime::control::send_control(
        nearby_runtime::global_engine(),
        &control_id,
        message_json,
    )
    .await
}

/// Confirms that the native carrier finished writing the `last` chunk of
/// control message `seq` (for example after `onCharacteristicWrite` /
/// `onNotificationSent`, or the stream/direct write completion callback).
/// Records the receipt and emits `NearbyEngineEvent::ControlOutboundWritten`.
/// Idempotent; returns `Err("unknown_control_seq")` if no `last` chunk for
/// that seq was emitted.
pub async fn nearby_control_outbound_written(
    control_id: String,
    seq: u32,
) -> Result<(), String> {
    nearby_runtime::control::confirm_outbound_written(
        nearby_runtime::global_engine(),
        &control_id,
        seq,
    )
}

/// Closes a control session idempotently and releases its resources.
pub async fn nearby_control_close(control_id: String) -> Result<(), String> {
    nearby_runtime::control::close_control(nearby_runtime::global_engine(), &control_id)
}

/// Subscribes to all nearby runtime events. Can only be listened to once at a
/// time; the stream ends when the Dart sink closes.
pub async fn nearby_listen(sink: StreamSink<NearbyEngineEvent>) {
    let engine = nearby_runtime::global_engine().clone();
    engine.listen_events(sink).await;
}

/// Sends `prepare-upload` over a validated lease using pinned mTLS.
/// HTTP non-2xx statuses are returned in `status_code`; transport/TLS errors
/// are returned as stable category strings.
pub async fn nearby_direct_prepare(
    lease_id: String,
    payload_json: String,
    pin: Option<String>,
    cancel_token: &RsCancellationToken,
) -> Result<NearbyDirectPrepareResult, String> {
    nearby_runtime::direct::prepare_direct(
        nearby_runtime::global_engine(),
        &lease_id,
        &payload_json,
        pin,
        cancel_token.inner.clone(),
    )
    .await
}

/// Sends `POST /yolocalsend/nearby/v1/bind` over a validated sender lease via
/// the core direct HTTP client (same pinned mTLS, connector and cancellation
/// semantics). HTTP statuses 200/400/403/404/409/413 are returned in
/// `status_code`; transport and TLS failures use stable category strings.
pub async fn nearby_direct_bind(
    lease_id: String,
    attempt_id: String,
    path_epoch: u32,
    ticket: String,
    sender_port: Option<u16>,
    reverse_stream_id: Option<u64>,
    cancel_token: &RsCancellationToken,
) -> Result<NearbyDirectBindResult, String> {
    nearby_runtime::direct::bind_direct(
        nearby_runtime::global_engine(),
        &lease_id,
        &attempt_id,
        path_epoch,
        &ticket,
        sender_port,
        reverse_stream_id,
        cancel_token.inner.clone(),
    )
    .await
}

/// Streams one file over a validated lease. Progress and exactly one terminal
/// event are delivered through [`nearby_listen`]. On terminal failure the
/// error uses the same stable category strings as direct prepare; HTTP status
/// errors are `status_<code>` (422 is retryable by the caller).
#[allow(clippy::too_many_arguments)]
pub async fn nearby_direct_upload(
    task_id: i64,
    lease_id: String,
    session_id: String,
    file_id: String,
    token: String,
    path: Option<String>,
    file_descriptor: Option<i32>,
    data: Option<Vec<u8>>,
    content_length: u64,
    cancel_token: &RsCancellationToken,
) {
    nearby_runtime::direct::upload_direct(
        nearby_runtime::global_engine(),
        task_id,
        &lease_id,
        session_id,
        file_id,
        token,
        path,
        file_descriptor,
        data,
        content_length,
        cancel_token.inner.clone(),
    )
    .await;
}

/// Cancels a dependent direct task by task id. Idempotent.
pub async fn nearby_direct_cancel(task_id: i64) -> Result<(), String> {
    nearby_runtime::global_engine().cancel_direct_task(task_id)
}

/// Actively sends `POST /api/localsend/v2/cancel?sessionId=...` to the receiver
/// over the lease (allowed while the lease is Closing, bounded by 2 s).
pub async fn nearby_direct_cancel_session(
    lease_id: String,
    session_id: String,
) -> Result<(), String> {
    nearby_runtime::direct::cancel_session_direct(
        nearby_runtime::global_engine(),
        &lease_id,
        session_id,
    )
    .await
}

/// Attaches a managed C ABI stream to the lease that the direct client will
/// consume for its next HTTP connection.
pub async fn nearby_managed_stream_attach(
    lease_id: String,
    stream_id: String,
) -> Result<(), String> {
    let lease_id = nearby_runtime::parse_lease_id(&lease_id)?;
    let stream_id = nearby_runtime::parse_u64_decimal(&stream_id)?;
    nearby_runtime::global_engine().attach_managed_stream(lease_id, stream_id)
}

/// Alias of [`nearby_managed_stream_attach`] for native/Dart callers that name
/// the action "register".
pub async fn nearby_register_managed_stream(
    lease_id: String,
    stream_id: String,
) -> Result<(), String> {
    nearby_managed_stream_attach(lease_id, stream_id).await
}

/// Pushes bytes into the Rust read side of a managed stream (Dart fallback for
/// platforms not using the C ABI). Returns the number of bytes accepted; a
/// short count means the 64 KiB inbound buffer is full.
pub async fn nearby_write_managed_stream(stream_id: String, data: Vec<u8>) -> Result<u32, String> {
    let id = nearby_runtime::parse_u64_decimal(&stream_id)?;
    if !managed::managed_stream_exists(id) {
        return Err("unknown_managed_stream".to_string());
    }
    let accepted = managed::push_managed_stream(id, &data);
    u32::try_from(accepted).map_err(|_| "managed_stream_overflow".to_string())
}

/// Pops bytes written by Rust into the managed stream (Dart fallback/testing).
pub async fn nearby_read_managed_stream(
    stream_id: String,
    max_bytes: u32,
) -> Result<Vec<u8>, String> {
    let id = nearby_runtime::parse_u64_decimal(&stream_id)?;
    if !managed::managed_stream_exists(id) {
        return Err("unknown_managed_stream".to_string());
    }
    Ok(managed::pop_managed_stream(id, max_bytes as usize))
}

/// Frees a managed stream and its queues. Unknown ids are ignored.
pub async fn nearby_close_managed_stream(stream_id: String) -> Result<(), String> {
    let id = nearby_runtime::parse_u64_decimal(&stream_id)?;
    managed::free_managed_stream(id);
    Ok(())
}
