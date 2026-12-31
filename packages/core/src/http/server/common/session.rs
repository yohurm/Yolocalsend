use crate::http::server::PeerIp;
use crate::model::transfer::FileDto;
use crate::nearby::lease::LeaseId;
use crate::nearby::wire::AttemptId;
use std::collections::HashMap;
use std::net::SocketAddr;
use tokio_util::sync::CancellationToken;

/// State of the single v2 upload session slot.
pub(crate) enum SessionStateV2 {
    /// A prepare-upload request is waiting for the application's decision.
    Pending(PendingSessionV2),

    /// An accepted upload session.
    Active(UploadSessionV2),
}

/// A prepare-upload request that is waiting for the application's decision.
///
/// Senders on protocol 2.0/2.1/2.2 do not know the session ID before the
/// prepare-upload response, so they cancel the pending request with a
/// session-less `POST /cancel` from the same address; `cancel` interrupts
/// the waiting request handler.
pub(crate) struct PendingSessionV2 {
    pub(crate) session_id: String,

    /// The origin of the sender. Only this same origin may cancel the request.
    pub(crate) sender_origin: SessionOrigin,

    pub(crate) cancel: CancellationToken,
}

pub(crate) struct UploadSessionV2 {
    pub(crate) session_id: String,

    /// The origin of the sender. Uploads are only accepted from this origin.
    pub(crate) sender_origin: SessionOrigin,

    /// The accepted files, mapped by file ID.
    pub(crate) files: HashMap<String, SessionFileV2>,

    /// Cancelled when the session is terminated locally (nearby lease released,
    /// closing or invalidated) so an in-flight upload stops writing.
    pub(crate) cancel: CancellationToken,
}

impl UploadSessionV2 {
    /// Whether all files reached a final state.
    pub(crate) fn is_complete(&self) -> bool {
        self.files
            .values()
            .all(|file| matches!(file.status, FileStatusV2::Finished | FileStatusV2::Failed))
    }
}

pub(crate) struct SessionFileV2 {
    pub(crate) dto: FileDto,

    /// The file-specific token required for the upload request.
    pub(crate) token: String,

    pub(crate) status: FileStatusV2,

    /// Number of upload requests started for this file.
    /// Limits how often a checksum mismatch resets the file to
    /// [FileStatusV2::Pending] for a retry.
    pub(crate) attempts: u8,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum FileStatusV2 {
    Pending,
    InProgress,
    Finished,
    Failed,
}

/// Where a v2 upload session came from.
///
/// LAN and nearby origins never match each other, even when the peer IP is the
/// same. LAN comparison keeps the historical peer-IP (plus IPv6 scope) rule.
/// A nearby origin is scoped by attempt, path epoch, verified certificate
/// fingerprint and lease; TCP data connections from the same peer arrive with
/// fresh ephemeral ports, so the remote address is compared by peer IP/scope
/// rather than by source port.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum SessionOrigin {
    Lan {
        ip: PeerIp,
    },
    Nearby {
        attempt_id: AttemptId,
        path_epoch: u32,
        peer_fingerprint: String,
        lease_id: LeaseId,
        remote_addr: Option<SocketAddr>,
        /// Concrete local destination address the request arrived on. Two
        /// requests from the same peer IP but different local entrances never
        /// belong to the same nearby session.
        local_addr: Option<SocketAddr>,
    },
}

impl SessionOrigin {
    pub(crate) fn matches(&self, other: &Self) -> bool {
        match (self, other) {
            (SessionOrigin::Lan { ip: a }, SessionOrigin::Lan { ip: b }) => a == b,
            (
                SessionOrigin::Nearby {
                    attempt_id: a_attempt,
                    path_epoch: a_epoch,
                    peer_fingerprint: a_fp,
                    lease_id: a_lease,
                    remote_addr: a_addr,
                    local_addr: a_local,
                },
                SessionOrigin::Nearby {
                    attempt_id: b_attempt,
                    path_epoch: b_epoch,
                    peer_fingerprint: b_fp,
                    lease_id: b_lease,
                    remote_addr: b_addr,
                    local_addr: b_local,
                },
            ) => {
                a_attempt == b_attempt
                    && a_epoch == b_epoch
                    && a_fp == b_fp
                    && a_lease == b_lease
                    && same_remote_endpoint(a_addr, b_addr)
                    && same_remote_endpoint(a_local, b_local)
            }
            _ => false,
        }
    }
}

fn same_remote_endpoint(a: &Option<SocketAddr>, b: &Option<SocketAddr>) -> bool {
    fn scope(addr: &SocketAddr) -> u32 {
        match addr {
            SocketAddr::V4(_) => 0,
            SocketAddr::V6(addr) => addr.scope_id(),
        }
    }

    match (a, b) {
        (Some(a), Some(b)) => a.ip() == b.ip() && scope(a) == scope(b),
        (None, None) => true,
        _ => false,
    }
}
