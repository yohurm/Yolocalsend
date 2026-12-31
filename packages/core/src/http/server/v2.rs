use crate::http::dto_v2::{
    InfoResponseDtoV2, PrepareUploadRequestDtoV2, PrepareUploadResponseDtoV2, RegisterDtoV2,
    RegisterResponseDtoV2,
};
use crate::http::server::common::collect_to_json::{
    CollectToJson, PREPARE_UPLOAD_BODY_LIMIT, SMALL_JSON_BODY_LIMIT,
};
use crate::http::server::common::error::AppError;
use crate::http::server::common::pin::check_pin;
use crate::http::server::common::query::parse_query;
use crate::http::server::common::response::{empty_body, BoxedBody, JsonResponse};
use crate::http::server::common::save::{FileTimestamps, FileUploadTarget, SaveResult};
use crate::http::server::common::session::{
    FileStatusV2, PendingSessionV2, SessionFileV2, SessionOrigin, SessionStateV2, UploadSessionV2,
};
use crate::http::server::nearby_ingress::RequestContext;
use crate::http::server::PeerIp;
use crate::http::server::{common, AppState, RequestClientInfo, V2State};
use crate::model::discovery::PROTOCOL_VERSION_V2;
use crate::model::transfer::FileDto;
use crate::nearby::admission::ServerIngress;
use crate::nearby::lease::LeaseId;
use crate::util::filename;
use bytes::Bytes;
use http_body_util::BodyExt;
use hyper::body::{Body, Frame, Incoming};
use hyper::{Request, Response, StatusCode};
use std::collections::{HashMap, HashSet};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Events emitted by the v2 HTTP server that must be handled by the application.
#[derive(Debug)]
pub enum ServerEventV2 {
    /// A device registered itself via `POST /api/localsend/v2/register`.
    ///
    /// On TLS, this event is only emitted when `info.fingerprint` matches the
    /// SHA-256 fingerprint of the client certificate verified during the mTLS
    /// handshake, so the fingerprint cannot be spoofed. Clients without a
    /// certificate are ignored.
    Register {
        /// The IP address of the remote device.
        ip: PeerIp,

        /// The device information sent by the remote device.
        info: RegisterDtoV2,
    },

    /// A sender requests to upload files via `POST /api/localsend/v2/prepare-upload`.
    ///
    /// The application must answer on `decision_tx`.
    /// Dropping `decision_tx` results in a 500 response.
    PrepareUpload {
        /// The session ID the upload session will have when the request is
        /// accepted. Pre-generated so the application can track the session
        /// consistently from the start.
        session_id: String,

        /// The IP address of the sender.
        ip: PeerIp,

        /// Trusted ingress classification. LAN sessions carry
        /// [`ServerIngress::Lan`]; nearby sessions carry attempt, path epoch,
        /// verified peer certificate fingerprint and local lease id.
        ingress: ServerIngress,

        /// The device information of the sender.
        ///
        /// On TLS with a client certificate, `info.fingerprint` matches
        /// `sender_fingerprint` (up to case): the request is rejected
        /// otherwise. Without one, `info` is self-reported.
        info: RegisterDtoV2,

        /// The fingerprint identifying the sender. Use this instead of
        /// `info.fingerprint`, which is self-reported.
        ///
        /// On TLS, the SHA-256 fingerprint (uppercase hex) of the sender's
        /// client certificate verified during the mTLS handshake, so it cannot
        /// be spoofed. Without TLS, the self-reported `info.fingerprint`.
        ///
        /// `None` when the sender presented no client certificate on TLS (e.g. a
        /// browser while the web pages are served): the sender is anonymous and
        /// must not be treated as a known device.
        sender_fingerprint: Option<String>,

        /// The offered files, mapped by file ID.
        files: HashMap<String, FileDto>,

        /// Channel to send the decision (accept all, a subset, or decline).
        decision_tx: oneshot::Sender<PrepareUploadDecisionV2>,
    },

    /// An accepted file is being uploaded via `POST /api/localsend/v2/upload`.
    ///
    /// The application must answer on `target_tx` with where the file content
    /// should go (a stream to consume itself, a path, or a file descriptor).
    /// Dropping `target_tx` results in a 500 response.
    FileUpload {
        /// The session ID of the upload session.
        session_id: String,

        /// The ID of the file being uploaded.
        file_id: String,

        /// The metadata of the file being uploaded.
        file: FileDto,

        /// Channel to send the target the file content should be written to.
        target_tx: oneshot::Sender<FileUploadTarget>,
    },

    /// An upload session ended.
    SessionEnd {
        /// The session ID of the ended session.
        session_id: String,

        /// Why the session ended.
        reason: SessionEndReasonV2,
    },

    /// A prepare-upload request was aborted before a session was created,
    /// e.g. the sender disconnected while the application was still deciding.
    /// The `decision_tx` of the [ServerEventV2::PrepareUpload] with the same
    /// session ID is dead; answering it has no effect.
    PrepareUploadAborted {
        /// The session ID of the aborted prepare-upload request.
        session_id: String,
    },

    /// `POST /api/localsend/v2/cancel` was received for a session this server
    /// does not manage. This happens when the remote device cancels a transfer
    /// that this application is currently *sending* to it: the session ID is
    /// the one issued by the remote device during prepare-upload.
    ///
    /// The application must verify that `ip` matches the target of the
    /// send session before cancelling it.
    CancelReceived {
        /// The IP address of the remote device requesting the cancellation.
        ip: PeerIp,

        /// Trusted ingress classification of the cancellation request.
        ingress: ServerIngress,

        /// The session ID as known by the remote device.
        session_id: String,
    },

    /// The listening socket failed permanently, e.g. because the OS
    /// invalidated it while the application was suspended (iOS reclaims the
    /// sockets of suspended apps). The server has stopped itself; the
    /// application must restart it to become reachable again.
    ListenerFailed {
        /// Description of the failure.
        error: String,
    },
}

/// The application's decision for a prepare-upload request.
#[derive(Debug)]
pub enum PrepareUploadDecisionV2 {
    /// Accept the given file IDs (a subset of the offered files).
    /// An empty set responds with 204 (no file transfer needed).
    Accept(HashSet<String>),

    /// Decline the request (403).
    Decline,
}

/// Why an upload session ended.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SessionEndReasonV2 {
    /// All accepted files reached a final state (finished or failed).
    Finished,

    /// The sender cancelled the session via `POST /api/localsend/v2/cancel`.
    Cancelled,
}

pub(crate) async fn register(
    body: Incoming,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<JsonResponse<RegisterResponseDtoV2>, AppError> {
    let payload = body
        .collect_to_json::<RegisterDtoV2>(SMALL_JSON_BODY_LIMIT)
        .await?;

    // On TLS, only trust registrations whose claimed fingerprint is proven
    // by the client certificate of the mTLS handshake.
    let fingerprint_valid = match client_info.sender_fingerprint(&payload.fingerprint) {
        Some(fingerprint) => payload.fingerprint.eq_ignore_ascii_case(&fingerprint),
        None => false,
    };

    if let Some(v2) = &state.v2 {
        if fingerprint_valid {
            // Not awaited: registrations arrive in bursts (every device on the
            // network answers an announcement, and a peer scanning its subnet
            // registers with everyone), so the channel fills up easily. Waiting
            // would block this request handler — and every later one — until
            // the application catches up, which is what makes the device stop
            // answering `register` altogether.
            //
            // The event carries no responder, and peers repeat their
            // announcement, so a dropped registration is recoverable.
            if let Err(err) = v2.event_tx.try_send(ServerEventV2::Register {
                ip: client_info.ip,
                info: payload,
            }) {
                tracing::debug!("Dropped a register event: {err}");
            }
        } else {
            tracing::warn!(
                "Ignoring register from {}: claimed fingerprint is not proven by a client certificate",
                client_info.ip
            );
        }
    }

    let info = state.info.lock().await.clone();
    let download = state.web.share.download().is_some();

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: RegisterResponseDtoV2 {
            alias: info.alias,
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: info.device_model,
            device_type: info.device_type,
            fingerprint: info.token,
            download,
        },
    })
}

pub(crate) async fn info(state: AppState) -> Result<JsonResponse<InfoResponseDtoV2>, AppError> {
    let info = state.info.lock().await.clone();
    let download = state.web.share.download().is_some();

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: InfoResponseDtoV2 {
            alias: info.alias,
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: info.device_model,
            device_type: info.device_type,
            fingerprint: info.token,
            download,
        },
    })
}

pub(crate) async fn prepare_upload(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
    ctx: RequestContext,
) -> Result<Response<BoxedBody>, AppError> {
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());
    let origin = ctx.origin.clone();
    let ingress = ctx.ingress;

    check_pin(
        v2.pin.as_deref(),
        &v2.pin_attempts,
        &query,
        client_info.ip.ip,
    )
    .await?;

    let mut payload = req
        .into_body()
        .collect_to_json::<PrepareUploadRequestDtoV2>(PREPARE_UPLOAD_BODY_LIMIT)
        .await?;

    if payload.files.is_empty() {
        return Err(AppError::BadRequest("No files provided".to_string()));
    }

    // Senders on macOS send NFD names (e.g. Korean as separate jamo). Normalize
    // once here so every consumer (UI, history, save path) sees NFC.
    for file in payload.files.values_mut() {
        file.file_name = filename::normalize(&file.file_name);
    }

    // Like `register`: a sender with a client certificate must claim the
    // fingerprint of that certificate, so that `info` cannot pass itself off
    // as another device. Plain HTTP and anonymous senders have nothing to
    // check the claim against.
    let sender_fingerprint = client_info.sender_fingerprint(&payload.info.fingerprint);
    if sender_fingerprint
        .as_deref()
        .is_some_and(|fingerprint| !payload.info.fingerprint.eq_ignore_ascii_case(fingerprint))
    {
        return Err(AppError::Message(
            StatusCode::FORBIDDEN,
            "Fingerprint does not match the client certificate".to_string(),
        ));
    }

    // A temporary nearby entrance must authenticate as the certificate
    // fingerprint recorded in the bound link. Anonymous TLS clients (allowed
    // for LAN web receive) are never accepted here.
    if let SessionOrigin::Nearby {
        peer_fingerprint, ..
    } = &origin
    {
        let matches_bound_identity = sender_fingerprint
            .as_deref()
            .is_some_and(|fingerprint| fingerprint.eq_ignore_ascii_case(peer_fingerprint));
        if !matches_bound_identity {
            return Err(AppError::Message(
                StatusCode::FORBIDDEN,
                "Fingerprint does not match the client certificate".to_string(),
            ));
        }
    }

    let session_id = Uuid::new_v4().to_string();
    let cancelled = CancellationToken::new();

    // Claim the single session slot.
    {
        let mut slot = v2.session.lock().await;
        if slot.is_some() {
            return Err(AppError::Message(
                StatusCode::CONFLICT,
                "Blocked by another session".to_string(),
            ));
        }
        *slot = Some(SessionStateV2::Pending(PendingSessionV2 {
            session_id: session_id.clone(),
            sender_origin: origin.clone(),
            cancel: cancelled.clone(),
        }));
    }

    // Frees the slot again if this request is aborted before a session is created.
    let mut pending_guard = PendingSessionGuard::new(v2.clone(), session_id.clone());

    let (decision_tx, decision_rx) = oneshot::channel();
    let event = ServerEventV2::PrepareUpload {
        session_id: session_id.clone(),
        ip: client_info.ip,
        ingress,
        info: payload.info,
        sender_fingerprint,
        files: payload.files.clone(),
        decision_tx,
    };
    if v2.event_tx.send(event).await.is_err() {
        return Err(AppError::Status(StatusCode::INTERNAL_SERVER_ERROR));
    }

    // The sender may cancel the request while the application is deciding.
    // Returning with the guard still armed frees the slot and emits
    // [ServerEventV2::PrepareUploadAborted], like a dropped connection.
    let decision = tokio::select! {
        decision = decision_rx => {
            decision.map_err(|_| AppError::Status(StatusCode::INTERNAL_SERVER_ERROR))?
        }
        _ = cancelled.cancelled() => {
            return Err(AppError::Message(
                StatusCode::FORBIDDEN,
                "Cancelled by sender".to_string(),
            ));
        }
    };

    let accepted_ids = match decision {
        PrepareUploadDecisionV2::Decline => {
            pending_guard.clear().await;
            return Err(AppError::Message(
                StatusCode::FORBIDDEN,
                "Rejected".to_string(),
            ));
        }
        PrepareUploadDecisionV2::Accept(ids) => ids,
    };

    let files: HashMap<String, SessionFileV2> = payload
        .files
        .into_iter()
        .filter(|(id, _)| accepted_ids.contains(id))
        .map(|(id, dto)| {
            let file = SessionFileV2 {
                dto,
                token: Uuid::new_v4().to_string(),
                status: FileStatusV2::Pending,
                attempts: 0,
            };
            (id, file)
        })
        .collect();

    if files.is_empty() {
        // Nothing to transfer.
        pending_guard.clear().await;
        let mut res = Response::new(empty_body());
        *res.status_mut() = StatusCode::NO_CONTENT;
        return Ok(res);
    }

    let tokens: HashMap<String, String> = files
        .iter()
        .map(|(id, file)| (id.clone(), file.token.clone()))
        .collect();

    {
        let mut slot = v2.session.lock().await;
        *slot = Some(SessionStateV2::Active(UploadSessionV2 {
            session_id: session_id.clone(),
            sender_origin: origin,
            files,
            cancel: cancelled.clone(),
        }));
    }
    pending_guard.disarm();

    tracing::info!("Upload session created: {session_id}");

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: PrepareUploadResponseDtoV2 {
            session_id,
            files: tokens,
        },
    }
    .into_response())
}

pub(crate) async fn upload(
    req: Request<Incoming>,
    state: AppState,
    _client_info: RequestClientInfo,
    ctx: RequestContext,
) -> Result<Response<BoxedBody>, AppError> {
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());

    let (Some(session_id), Some(file_id), Some(token)) = (
        query.get("sessionId"),
        query.get("fileId"),
        query.get("token"),
    ) else {
        return Err(AppError::Message(
            StatusCode::BAD_REQUEST,
            "Missing parameters".to_string(),
        ));
    };

    // Validate the request and mark the file as in progress.
    let (file_dto, upload_cancel) = {
        let mut slot = v2.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_mut() else {
            return Err(invalid_token_error());
        };
        if session.session_id != *session_id || !session.sender_origin.matches(&ctx.origin) {
            return Err(invalid_token_error());
        }
        let Some(file) = session.files.get_mut(file_id) else {
            return Err(invalid_token_error());
        };
        if file.token != *token || file.status != FileStatusV2::Pending {
            return Err(invalid_token_error());
        }
        file.status = FileStatusV2::InProgress;
        file.attempts = file.attempts.saturating_add(1);
        (file.dto.clone(), session.cancel.clone())
    };

    // Marks the file as failed if this request is aborted mid-transfer.
    let mut upload_guard = UploadGuard::new(v2.clone(), session_id.clone(), file_id.clone());

    let file_size = file_dto.size;
    let expected_sha256 = match v2.verify_checksums {
        true => file_dto.sha256.clone(),
        false => None,
    };
    let timestamps = match &file_dto.metadata {
        Some(metadata) => FileTimestamps {
            modified: metadata.modified_time(),
            accessed: metadata.accessed_time(),
        },
        None => FileTimestamps::default(),
    };
    let (target_tx, target_rx) = oneshot::channel::<FileUploadTarget>();

    let event = ServerEventV2::FileUpload {
        session_id: session_id.clone(),
        file_id: file_id.clone(),
        file: file_dto,
        target_tx,
    };
    if v2.event_tx.send(event).await.is_err() {
        return respond_after_finalize(
            &v2,
            session_id,
            file_id,
            &mut upload_guard,
            SaveResult::Failed,
            AppError::Status(StatusCode::INTERNAL_SERVER_ERROR).to_response(),
        )
        .await;
    }

    let Ok(target) = target_rx.await else {
        return respond_after_finalize(
            &v2,
            session_id,
            file_id,
            &mut upload_guard,
            SaveResult::Failed,
            AppError::Status(StatusCode::INTERNAL_SERVER_ERROR).to_response(),
        )
        .await;
    };

    let result = tokio::select! {
        biased;
        _ = upload_cancel.cancelled() => SaveResult::Failed,
        result = common::save::save_req_to_target(
            req,
            target,
            file_size,
            expected_sha256.as_deref(),
            timestamps,
        ) => result,
    };

    let response = match result {
        SaveResult::Success => Response::new(empty_body()),
        SaveResult::Failed => AppError::Status(StatusCode::INTERNAL_SERVER_ERROR).to_response(),
        SaveResult::HashMismatch => AppError::Message(
            StatusCode::UNPROCESSABLE_ENTITY,
            "Checksum mismatch".to_string(),
        )
        .to_response(),
    };
    respond_after_finalize(
        &v2,
        session_id,
        file_id,
        &mut upload_guard,
        result,
        response,
    )
    .await
}

pub(crate) async fn cancel(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
    ctx: RequestContext,
) -> Result<Response<BoxedBody>, AppError> {
    let v2 = require_v2(&state)?;
    let query = parse_query(req.uri().query());
    let session_id = query.get("sessionId");

    // A pending prepare-upload request: the sender does not know the session
    // ID yet (it is part of the response), so a cancel from the pending
    // sender's address is accepted without one.
    let pending_cancelled = {
        let slot = v2.session.lock().await;
        match slot.as_ref() {
            Some(SessionStateV2::Pending(pending))
                if pending.sender_origin.matches(&ctx.origin)
                    && session_id.is_none_or(|id| *id == pending.session_id) =>
            {
                tracing::info!(
                    "Pending upload session cancelled by sender: {}",
                    pending.session_id
                );
                // The waiting prepare-upload handler frees the slot and
                // notifies the application.
                pending.cancel.cancel();
                true
            }
            _ => false,
        }
    };

    if pending_cancelled {
        return Ok(Response::new(empty_body()));
    }

    if let Some(session_id) = session_id {
        let cancelled = {
            let mut slot = v2.session.lock().await;
            match slot.as_ref() {
                Some(SessionStateV2::Active(session))
                    if session.session_id == *session_id
                        && session.sender_origin.matches(&ctx.origin) =>
                {
                    *slot = None;
                    true
                }
                _ => false,
            }
        };

        if cancelled {
            tracing::info!("Upload session cancelled by sender: {session_id}");
            let _ = v2
                .event_tx
                .send(ServerEventV2::SessionEnd {
                    session_id: session_id.clone(),
                    reason: SessionEndReasonV2::Cancelled,
                })
                .await;
        } else {
            // Not one of our upload sessions: the remote device may be
            // cancelling a transfer this application is sending to it.
            let _ = v2
                .event_tx
                .send(ServerEventV2::CancelReceived {
                    ip: client_info.ip,
                    ingress: ctx.ingress.clone(),
                    session_id: session_id.clone(),
                })
                .await;
        }
    }

    Ok(Response::new(empty_body()))
}

/// Cancels the v2 upload session bound to a nearby `lease_id` when that lease
/// ends (released, set closing, invalidated or expired). A pending
/// prepare-upload is cancelled through its existing token and emits
/// `PrepareUploadAborted`; an active session is removed, its in-flight upload
/// is cancelled and exactly one `SessionEnd { Cancelled }` is emitted.
pub(crate) async fn cancel_sessions_for_lease(v2: &V2State, lease_id: LeaseId) {
    let ended_session = {
        let mut slot = v2.session.lock().await;
        match slot.as_ref() {
            Some(SessionStateV2::Pending(pending))
                if origin_matches_lease(&pending.sender_origin, lease_id) =>
            {
                tracing::info!(
                    "Pending nearby upload session cancelled by lease end: {}",
                    pending.session_id
                );
                pending.cancel.cancel();
                return;
            }
            Some(SessionStateV2::Active(session))
                if origin_matches_lease(&session.sender_origin, lease_id) =>
            {
                let session_id = session.session_id.clone();
                session.cancel.cancel();
                *slot = None;
                Some(session_id)
            }
            _ => None,
        }
    };
    if let Some(session_id) = ended_session {
        tracing::info!("Nearby upload session cancelled by lease end: {}", session_id);
        let _ = v2
            .event_tx
            .send(ServerEventV2::SessionEnd {
                session_id,
                reason: SessionEndReasonV2::Cancelled,
            })
            .await;
    }
}

fn origin_matches_lease(origin: &SessionOrigin, lease_id: LeaseId) -> bool {
    matches!(
        origin,
        SessionOrigin::Nearby {
            lease_id: origin_lease,
            ..
        } if *origin_lease == lease_id
    )
}

fn require_v2(state: &AppState) -> Result<Arc<V2State>, AppError> {
    state
        .v2
        .clone()
        .ok_or(AppError::Status(StatusCode::NOT_FOUND))
}

fn invalid_token_error() -> AppError {
    AppError::Message(
        StatusCode::FORBIDDEN,
        "Invalid token or IP address".to_string(),
    )
}

/// Frees a claimed `Pending` session slot unless a session was created.
///
/// The cleanup also runs on drop so the slot is not leaked
/// when the request future is cancelled (e.g. the sender disconnected
/// while the application was still deciding).
struct PendingSessionGuard {
    v2: Arc<V2State>,
    session_id: String,
    armed: bool,
}

impl PendingSessionGuard {
    fn new(v2: Arc<V2State>, session_id: String) -> Self {
        Self {
            v2,
            session_id,
            armed: true,
        }
    }

    /// Disarms the guard after the pending slot was replaced by an active session.
    fn disarm(&mut self) {
        self.armed = false;
    }

    /// Frees the pending slot immediately.
    async fn clear(&mut self) {
        self.armed = false;
        clear_pending_session(&self.v2).await;
    }
}

impl Drop for PendingSessionGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let v2 = self.v2.clone();
        let session_id = std::mem::take(&mut self.session_id);
        tokio::spawn(async move {
            clear_pending_session(&v2).await;
            // The application may still be waiting for a decision; tell it
            // that answering is pointless now.
            let _ = v2
                .event_tx
                .send(ServerEventV2::PrepareUploadAborted { session_id })
                .await;
        });
    }
}

async fn clear_pending_session(v2: &V2State) {
    let mut slot = v2.session.lock().await;
    if matches!(*slot, Some(SessionStateV2::Pending(_))) {
        *slot = None;
    }
}

/// Sets the final status of a file after an upload attempt.
///
/// The cleanup also runs on drop (as a failure) so the file is not stuck
/// in progress when the request future is cancelled mid-transfer.
struct UploadGuard {
    v2: Arc<V2State>,
    session_id: String,
    file_id: String,
    armed: bool,
}

impl UploadGuard {
    fn new(v2: Arc<V2State>, session_id: String, file_id: String) -> Self {
        Self {
            v2,
            session_id,
            file_id,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for UploadGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let v2 = self.v2.clone();
        let session_id = std::mem::take(&mut self.session_id);
        let file_id = std::mem::take(&mut self.file_id);
        tokio::spawn(async move {
            finalize_file(&v2, &session_id, &file_id, SaveResult::Failed).await;
        });
    }
}

/// How often an upload of the same file may be started, i.e. how often a
/// sender may retry a file after a checksum mismatch.
/// Senders must not retry more often than this (see the upload isolate).
const MAX_UPLOAD_ATTEMPTS: u8 = 3;

/// Sets the final status of a file without ending the session.
///
/// A checksum mismatch resets the file to [FileStatusV2::Pending] (as long as
/// [MAX_UPLOAD_ATTEMPTS] is not exhausted) so the sender can retry the upload
/// with the same token; the session stays active in that case. Returns whether
/// every file in the session is now in a final state.
async fn mark_file_status(
    v2: &V2State,
    session_id: &str,
    file_id: &str,
    result: SaveResult,
) -> bool {
    let mut slot = v2.session.lock().await;
    let Some(SessionStateV2::Active(session)) = slot.as_mut() else {
        return false;
    };
    if session.session_id != session_id {
        return false;
    }
    if let Some(file) = session.files.get_mut(file_id) {
        if file.status == FileStatusV2::InProgress {
            file.status = match result {
                SaveResult::Success => FileStatusV2::Finished,
                SaveResult::HashMismatch if file.attempts < MAX_UPLOAD_ATTEMPTS => {
                    FileStatusV2::Pending
                }
                SaveResult::Failed | SaveResult::HashMismatch => FileStatusV2::Failed,
            };
        }
    }
    session.is_complete()
}

/// Re-checks that the session is still active and complete, clears the slot
/// and emits the single finished `SessionEnd` event.
async fn finish_completed_session(v2: &V2State, session_id: &str) {
    let session_ended = {
        let mut slot = v2.session.lock().await;
        match slot.as_ref() {
            Some(SessionStateV2::Active(session))
                if session.session_id == session_id && session.is_complete() =>
            {
                *slot = None;
                true
            }
            _ => false,
        }
    };
    if session_ended {
        tracing::info!("Upload session finished: {session_id}");
        let _ = v2
            .event_tx
            .send(ServerEventV2::SessionEnd {
                session_id: session_id.to_string(),
                reason: SessionEndReasonV2::Finished,
            })
            .await;
    }
}

/// Sets the final status of a file and ends the session immediately. Only
/// used when no HTTP response can be written (the request future was dropped
/// or the connection was lost).
async fn finalize_file(v2: &Arc<V2State>, session_id: &str, file_id: &str, result: SaveResult) {
    let complete = mark_file_status(v2, session_id, file_id, result).await;
    if complete {
        finish_completed_session(v2, session_id).await;
    }
}

/// Triggered once when the HTTP response body carrying it is finished
/// (EOF/error) or dropped by hyper. Clearing the session slot and emitting
/// `SessionEnd` only after the response was handed off prevents the
/// application from tearing down a nearby link before the last upload
/// response reaches the sender.
struct SessionCompletion {
    v2: Arc<V2State>,
    session_id: String,
    fired: bool,
}

impl SessionCompletion {
    fn new(v2: Arc<V2State>, session_id: String) -> Self {
        Self {
            v2,
            session_id,
            fired: false,
        }
    }

    fn trigger(&mut self) {
        if self.fired {
            return;
        }
        self.fired = true;
        let v2 = self.v2.clone();
        let session_id = std::mem::take(&mut self.session_id);
        tokio::spawn(async move {
            finish_completed_session(&v2, &session_id).await;
        });
    }
}

struct CompletionBody {
    inner: BoxedBody,
    completion: Option<SessionCompletion>,
}

impl Body for CompletionBody {
    type Data = Bytes;
    type Error = std::io::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        let poll = Pin::new(&mut self.inner).poll_frame(cx);
        if matches!(poll, Poll::Ready(None) | Poll::Ready(Some(Err(_)))) {
            if let Some(mut completion) = self.completion.take() {
                completion.trigger();
            }
        }
        poll
    }

    fn is_end_stream(&self) -> bool {
        self.completion.is_none() && self.inner.is_end_stream()
    }

    fn size_hint(&self) -> hyper::body::SizeHint {
        self.inner.size_hint()
    }
}

impl Drop for CompletionBody {
    fn drop(&mut self) {
        if let Some(mut completion) = self.completion.take() {
            completion.trigger();
        }
    }
}

fn attach_session_completion(
    response: Response<BoxedBody>,
    completion: Option<SessionCompletion>,
) -> Response<BoxedBody> {
    let Some(completion) = completion else {
        return response;
    };
    let (parts, body) = response.into_parts();
    let wrapped = CompletionBody {
        inner: body,
        completion: Some(completion),
    }
    .boxed();
    Response::from_parts(parts, wrapped)
}

/// Records the final file state before the response is constructed (so the
/// file can no longer be replayed) and, when the last file just finished,
/// defers clearing the session slot and emitting `SessionEnd` until the
/// response body completes.
async fn respond_after_finalize(
    v2: &Arc<V2State>,
    session_id: &str,
    file_id: &str,
    upload_guard: &mut UploadGuard,
    result: SaveResult,
    response: Response<BoxedBody>,
) -> Result<Response<BoxedBody>, AppError> {
    let complete = mark_file_status(v2, session_id, file_id, result).await;
    upload_guard.disarm();
    let completion = complete.then(|| SessionCompletion::new(v2.clone(), session_id.to_string()));
    Ok(attach_session_completion(response, completion))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::nearby::lease::LeaseId;
    use crate::nearby::wire::AttemptId;
    use lru::LruCache;
    use std::num::NonZeroUsize;
    use std::time::Duration;
    use tokio::sync::{mpsc, Mutex};

    fn session_file(status: FileStatusV2) -> SessionFileV2 {
        SessionFileV2 {
            dto: FileDto {
                id: "file".to_string(),
                file_name: "file.bin".to_string(),
                size: 1,
                file_type: "application/octet-stream".to_string(),
                sha256: None,
                preview: None,
                metadata: None,
            },
            token: "token".to_string(),
            status,
            attempts: 1,
        }
    }

    fn test_state(
        files: Vec<(&str, FileStatusV2)>,
    ) -> (Arc<V2State>, mpsc::Receiver<ServerEventV2>) {
        let (event_tx, event_rx) = mpsc::channel(8);
        let session_files = files
            .into_iter()
            .map(|(id, status)| {
                let mut file = session_file(status);
                file.dto.id = id.to_string();
                (id.to_string(), file)
            })
            .collect();
        let state = Arc::new(V2State {
            pin: None,
            verify_checksums: true,
            event_tx,
            session: Mutex::new(Some(SessionStateV2::Active(UploadSessionV2 {
                session_id: "session".to_string(),
                sender_origin: SessionOrigin::Nearby {
                    attempt_id: AttemptId([1u8; 16]),
                    path_epoch: 1,
                    peer_fingerprint: "AA".repeat(32),
                    lease_id: LeaseId(7),
                    remote_addr: Some("127.0.0.1:40000".parse().unwrap()),
                    local_addr: Some("127.0.0.1:53317".parse().unwrap()),
                },
                files: session_files,
                cancel: CancellationToken::new(),
            }))),
            pin_attempts: Mutex::new(LruCache::new(NonZeroUsize::new(16).unwrap())),
            nearby: None,
        });
        (state, event_rx)
    }

    async fn active_status(state: &V2State, file_id: &str) -> Option<FileStatusV2> {
        let slot = state.session.lock().await;
        let Some(SessionStateV2::Active(session)) = slot.as_ref() else {
            return None;
        };
        Some(session.files.get(file_id).unwrap().status)
    }

    #[tokio::test]
    async fn last_file_keeps_session_active_until_response_body_finishes() {
        let (state, mut events) = test_state(vec![("file", FileStatusV2::InProgress)]);
        let complete = mark_file_status(&state, "session", "file", SaveResult::Success).await;
        assert!(complete);
        // The file is final before the response exists, but the session slot
        // and SessionEnd are still pending.
        assert_eq!(
            active_status(&state, "file").await,
            Some(FileStatusV2::Finished)
        );
        assert!(events.try_recv().is_err());

        let completion = SessionCompletion::new(state.clone(), "session".to_string());
        let response = attach_session_completion(Response::new(empty_body()), Some(completion));
        let mut body = response.into_body();
        let frame = std::future::poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await;
        assert!(frame.is_none());

        let event = tokio::time::timeout(Duration::from_secs(1), events.recv())
            .await
            .expect("SessionEnd was not emitted after the response body finished")
            .expect("event channel closed");
        match event {
            ServerEventV2::SessionEnd { session_id, reason } => {
                assert_eq!(session_id, "session");
                assert_eq!(reason, SessionEndReasonV2::Finished);
            }
            other => panic!("unexpected event: {other:?}"),
        }
        assert!(
            active_status(&state, "file").await.is_none(),
            "session slot must be cleared with SessionEnd"
        );
        assert!(
            events.try_recv().is_err(),
            "SessionEnd must be emitted once"
        );
    }

    #[tokio::test]
    async fn dropping_the_response_body_still_finishes_the_session_once() {
        let (state, mut events) = test_state(vec![("file", FileStatusV2::InProgress)]);
        assert!(mark_file_status(&state, "session", "file", SaveResult::Failed).await);
        assert!(events.try_recv().is_err());

        let completion = SessionCompletion::new(state.clone(), "session".to_string());
        let response = attach_session_completion(Response::new(empty_body()), Some(completion));
        drop(response);

        let event = tokio::time::timeout(Duration::from_secs(1), events.recv())
            .await
            .expect("SessionEnd was not emitted after the response body was dropped")
            .expect("event channel closed");
        match event {
            ServerEventV2::SessionEnd { session_id, reason } => {
                assert_eq!(session_id, "session");
                assert_eq!(reason, SessionEndReasonV2::Finished);
            }
            other => panic!("unexpected event: {other:?}"),
        }
        assert!(active_status(&state, "file").await.is_none());
        assert!(events.try_recv().is_err());
    }

    #[tokio::test]
    async fn non_final_files_do_not_attach_a_completion_until_the_last_one() {
        let (state, mut events) = test_state(vec![
            ("one", FileStatusV2::InProgress),
            ("two", FileStatusV2::Pending),
        ]);
        assert!(!mark_file_status(&state, "session", "one", SaveResult::Success).await);
        assert_eq!(
            active_status(&state, "one").await,
            Some(FileStatusV2::Finished)
        );
        assert!(events.try_recv().is_err());

        // A checksum mismatch with attempts left stays retryable.
        assert!(!mark_file_status(&state, "session", "two", SaveResult::HashMismatch).await);
        assert_eq!(
            active_status(&state, "two").await,
            Some(FileStatusV2::Pending)
        );
        assert!(events.try_recv().is_err());

        // Once the last file reaches a final state the completion is attached
        // but still waits for the response body.
        {
            let mut slot = state.session.lock().await;
            if let Some(SessionStateV2::Active(session)) = slot.as_mut() {
                session.files.get_mut("two").unwrap().status = FileStatusV2::InProgress;
            }
        }
        let complete = mark_file_status(&state, "session", "two", SaveResult::Success).await;
        assert!(complete);
        assert!(active_status(&state, "two").await.is_some());
        assert!(events.try_recv().is_err());

        let completion = SessionCompletion::new(state.clone(), "session".to_string());
        drop(attach_session_completion(
            Response::new(empty_body()),
            Some(completion),
        ));
        let event = tokio::time::timeout(Duration::from_secs(1), events.recv())
            .await
            .expect("SessionEnd missing")
            .unwrap();
        assert!(matches!(event, ServerEventV2::SessionEnd { .. }));
    }

    #[tokio::test]
    async fn cancelled_session_does_not_emit_finished_after_response_completion() {
        let (state, mut events) = test_state(vec![("file", FileStatusV2::InProgress)]);
        assert!(mark_file_status(&state, "session", "file", SaveResult::Success).await);
        *state.session.lock().await = None;
        let completion = SessionCompletion::new(state.clone(), "session".to_string());
        drop(attach_session_completion(
            Response::new(empty_body()),
            Some(completion),
        ));
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(events.try_recv().is_err());
    }
}
