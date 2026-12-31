//! `POST /yolocalsend/nearby/v1/bind`: the one request that turns an
//! authenticated temporary data connection into a bound link. The request body
//! is strictly limited to 1 KiB and carries a single-use ticket from the
//! verified control channel.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::net::{IpAddr, SocketAddr};

use serde::{Deserialize, Serialize};

use crate::nearby::grant::{
    GrantKey, GrantStatus, GrantStore, Ticket, GRANT_IDEMPOTENCY_TTL_MS, TICKET_TTL_MS,
};
use crate::nearby::lease::LeaseId;
use crate::nearby::wire::{AttemptId, CONTROL_VERSION};
use crate::nearby::MAX_BIND_BODY_BYTES;

const MAX_HISTORY: usize = 64;
/// Registered bind expectations expire with the ticket TTL: no fresh grant can
/// be committed after its ticket expired, so a stale expectation can never
/// authorize a bind and is reclaimed by [`BindTable::purge`] or lazily when the
/// same attempt is bound again.
pub const EXPECTATION_TTL_MS: u64 = TICKET_TTL_MS;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BindRequest {
    pub v: u8,
    pub attempt_id: String,
    pub path_epoch: u32,
    pub ticket: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reverse_stream_id: Option<u64>,
}

impl fmt::Debug for BindRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("BindRequest")
            .field("v", &self.v)
            .field("attempt_id", &self.attempt_id)
            .field("path_epoch", &self.path_epoch)
            .field("ticket", &"[REDACTED]")
            .field("sender_port", &self.sender_port)
            .field("reverse_stream_id", &self.reverse_stream_id)
            .finish()
    }
}

impl BindRequest {
    /// Parses the JSON body. Bodies over 1 KiB are rejected with 413 before
    /// parsing; any structural error is a 400.
    pub fn parse(body: &[u8]) -> Result<Self, BindError> {
        if body.len() > MAX_BIND_BODY_BYTES {
            return Err(BindError::PayloadTooLarge);
        }
        serde_json::from_slice(body).map_err(|_| BindError::BadRequest)
    }

    /// Validates field semantics: version 1, a 16 byte attempt id, a 32 byte
    /// ticket, and exactly one non-zero peer target.
    pub fn validate(&self) -> Result<BindRequestValid, BindError> {
        if self.v != CONTROL_VERSION {
            return Err(BindError::BadRequest);
        }
        let attempt_id =
            AttemptId::from_base64url(&self.attempt_id).map_err(|_| BindError::BadRequest)?;
        let ticket = Ticket::from_base64url(&self.ticket).map_err(|_| BindError::BadRequest)?;
        let peer_target = match (self.sender_port, self.reverse_stream_id) {
            (Some(port), None) => {
                if port == 0 {
                    return Err(BindError::BadRequest);
                }
                PeerTarget::SenderPort(port)
            }
            (None, Some(stream_id)) => PeerTarget::ReverseStream(stream_id),
            _ => return Err(BindError::BadRequest),
        };
        Ok(BindRequestValid {
            v: self.v,
            attempt_id,
            path_epoch: self.path_epoch,
            ticket,
            peer_target,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BindRequestValid {
    pub v: u8,
    pub attempt_id: AttemptId,
    pub path_epoch: u32,
    pub ticket: Ticket,
    pub peer_target: PeerTarget,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PeerTarget {
    SenderPort(u16),
    ReverseStream(u64),
}

#[derive(Clone, Debug)]
pub struct BindExpectation {
    pub attempt_id: AttemptId,
    pub path_epoch: u32,
    pub peer_fp: String,
    pub sender_port: Option<u16>,
    /// Optional expected local destination IP of the bind connection. When
    /// set, the bind is rejected with 403 unless the connection arrived on
    /// that local IP.
    pub local_addr: Option<IpAddr>,
}

#[derive(Clone, Debug)]
pub struct BindContext {
    pub local_fp: String,
    pub remote_fp: String,
    pub remote_addr: Option<SocketAddr>,
    pub local_addr: Option<SocketAddr>,
    pub lease_id: LeaseId,
    /// True only when `lease_id` is the currently bindable (Active, current
    /// generation and unexpired) lease for this attempt/path epoch/peer. An
    /// idempotent replay is only valid while the recorded link still belongs
    /// to that lease; a stale historical link must be re-bound under the new
    /// lease so the lease's `bound` flag and published event stay consistent.
    pub lease_bindable: bool,
    pub now_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BoundLink {
    pub attempt_id: AttemptId,
    pub path_epoch: u32,
    pub local_fp: String,
    pub remote_fp: String,
    pub remote_addr: Option<SocketAddr>,
    pub local_addr: Option<SocketAddr>,
    pub sender_port: Option<u16>,
    pub reverse_stream_id: Option<u64>,
    pub lease_id: LeaseId,
    pub bound_at_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BindResponse {
    pub v: u8,
    pub attempt_id: String,
    pub path_epoch: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BindOutcome {
    Bound {
        response: BindResponse,
        link: BoundLink,
        replay: bool,
    },
    Rejected {
        status: u16,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum BindError {
    #[error("bind request body exceeds 1 KiB")]
    PayloadTooLarge,
    #[error("invalid bind request")]
    BadRequest,
}

#[derive(Clone, Debug)]
struct StoredBinding {
    link: BoundLink,
    ticket: Ticket,
}

#[derive(Clone, Debug)]
struct StoredExpectation {
    expectation: BindExpectation,
    expires_at_ms: u64,
}

fn same_peer_ip(expected: &SocketAddr, actual: &SocketAddr) -> bool {
    match (expected, actual) {
        (SocketAddr::V4(expected), SocketAddr::V4(actual)) => expected.ip() == actual.ip(),
        (SocketAddr::V6(expected), SocketAddr::V6(actual)) => {
            expected.ip() == actual.ip() && expected.scope_id() == actual.scope_id()
        }
        _ => false,
    }
}

/// Compares two optional local endpoints by IP and IPv6 scope, ignoring the
/// ephemeral port (each request arrives on a fresh connection).
fn same_local_addr(expected: Option<SocketAddr>, actual: Option<SocketAddr>) -> bool {
    match (expected, actual) {
        (Some(expected), Some(actual)) => {
            expected.ip() == actual.ip()
                && match (expected, actual) {
                    (SocketAddr::V4(_), SocketAddr::V4(_)) => true,
                    (SocketAddr::V6(expected), SocketAddr::V6(actual)) => {
                        expected.scope_id() == actual.scope_id()
                    }
                    _ => false,
                }
        }
        (None, None) => true,
        _ => false,
    }
}

/// Owns the single bound temporary link, registered expectations and a bounded
/// idempotency window of previous bind results.
#[derive(Default)]
pub struct BindTable {
    expectations: HashMap<AttemptId, StoredExpectation>,
    current: Option<StoredBinding>,
    history: VecDeque<StoredBinding>,
}

impl BindTable {
    pub fn new() -> Self {
        Self::default()
    }

    /// Registers (or replaces) the expected identity for an attempt. The
    /// expectation expires after [`EXPECTATION_TTL_MS`].
    pub fn expect(&mut self, expectation: BindExpectation, now_ms: u64) {
        let attempt_id = expectation.attempt_id;
        self.expectations.insert(
            attempt_id,
            StoredExpectation {
                expectation,
                expires_at_ms: now_ms.saturating_add(EXPECTATION_TTL_MS),
            },
        );
    }

    /// Handles one bind request.
    ///
    /// Order of checks: request validation (400), single-link occupancy with
    /// idempotent replay (200/403/409), registered expectation (403), grant
    /// check/commit (403), then link creation (200).
    pub fn bind(
        &mut self,
        request: &BindRequest,
        ctx: &BindContext,
        grants: &mut GrantStore,
    ) -> BindOutcome {
        let valid = match request.validate() {
            Ok(valid) => valid,
            Err(_) => return BindOutcome::Rejected { status: 400 },
        };

        let live_replay = |stored: &StoredBinding| {
            ctx.lease_bindable && stored.link.lease_id == ctx.lease_id
        };

        if let Some(active) = &self.current {
            if Self::core_matches(active, &valid, ctx) && live_replay(active) {
                return Self::replay_outcome(active, &valid, ctx);
            }
            return BindOutcome::Rejected { status: 409 };
        }

        // Replay is only idempotent while the recorded link belongs to the
        // currently bindable lease. A record from an earlier lease is stale:
        // fall through to a fresh bind under `ctx.lease_id` so the caller can
        // mark that lease bound and publish the new link.
        if let Some(record) = self
            .history
            .iter()
            .find(|stored| Self::core_matches(stored, &valid, ctx) && live_replay(stored))
        {
            return Self::replay_outcome(record, &valid, ctx);
        }
        let rebind_from_history = self
            .history
            .iter()
            .any(|stored| Self::core_matches(stored, &valid, ctx));

        if !ctx.lease_bindable {
            return BindOutcome::Rejected { status: 403 };
        }

        if self
            .expectations
            .get(&valid.attempt_id)
            .is_some_and(|stored| ctx.now_ms >= stored.expires_at_ms)
        {
            self.expectations.remove(&valid.attempt_id);
        }
        if let Some(stored) = self.expectations.get(&valid.attempt_id) {
            let expectation = &stored.expectation;
            let request_sender_port = match valid.peer_target {
                PeerTarget::SenderPort(port) => Some(port),
                PeerTarget::ReverseStream(_) => None,
            };
            if expectation.path_epoch != valid.path_epoch
                || expectation.peer_fp != ctx.remote_fp
                || expectation.sender_port != request_sender_port
            {
                return BindOutcome::Rejected { status: 403 };
            }
            if let Some(expected_local) = expectation.local_addr {
                let matches_local = ctx
                    .local_addr
                    .is_some_and(|local_addr| local_addr.ip() == expected_local);
                if !matches_local {
                    return BindOutcome::Rejected { status: 403 };
                }
            }
        }

        let key = GrantKey {
            attempt_id: valid.attempt_id,
            path_epoch: valid.path_epoch,
            receiver_fp: ctx.local_fp.clone(),
            sender_fp: ctx.remote_fp.clone(),
        };
        match grants.check(&valid.ticket, &key, ctx.now_ms) {
            Ok(GrantStatus::Fresh) => {}
            // The ticket was committed by an earlier bind of this same table
            // for the same attempt/epoch/identity, but that binding belonged
            // to a previous lease. Rebinding under the current lease is the
            // only case where a committed ticket may be committed again.
            Ok(GrantStatus::Replay) if rebind_from_history => {}
            _ => return BindOutcome::Rejected { status: 403 },
        }
        match grants.commit(&valid.ticket, &key, ctx.now_ms) {
            Ok(GrantStatus::Fresh) => {}
            Ok(GrantStatus::Replay) if rebind_from_history => {}
            _ => return BindOutcome::Rejected { status: 403 },
        }

        let (sender_port, reverse_stream_id) = match valid.peer_target {
            PeerTarget::SenderPort(port) => (Some(port), None),
            PeerTarget::ReverseStream(stream_id) => (None, Some(stream_id)),
        };
        let link = BoundLink {
            attempt_id: valid.attempt_id,
            path_epoch: valid.path_epoch,
            local_fp: ctx.local_fp.clone(),
            remote_fp: ctx.remote_fp.clone(),
            remote_addr: ctx.remote_addr,
            local_addr: ctx.local_addr,
            sender_port,
            reverse_stream_id,
            lease_id: ctx.lease_id,
            bound_at_ms: ctx.now_ms,
        };
        let stored = StoredBinding {
            link: link.clone(),
            ticket: valid.ticket.clone(),
        };
        self.expectations.remove(&valid.attempt_id);
        self.current = Some(stored.clone());
        self.history.push_back(stored);
        while self.history.len() > MAX_HISTORY {
            self.history.pop_front();
        }

        BindOutcome::Bound {
            response: Self::response_for(&link),
            link,
            replay: false,
        }
    }

    pub fn current(&self) -> Option<&BoundLink> {
        self.current.as_ref().map(|stored| &stored.link)
    }

    pub fn expectation_len(&self) -> usize {
        self.expectations.len()
    }

    /// Returns the active bound link when the presented certificate
    /// fingerprint and (for TCP links) the peer IP match. Source ports are
    /// ephemeral and differ on every new TCP connection, so only the IP (and
    /// IPv6 scope) is compared. Managed-stream links have no address and only
    /// match `None`.
    pub fn matching(
        &self,
        remote_fp: &str,
        remote_addr: Option<&SocketAddr>,
    ) -> Option<&BoundLink> {
        let link = &self.current.as_ref()?.link;
        if link.remote_fp != remote_fp {
            return None;
        }
        match (link.remote_addr.as_ref(), remote_addr) {
            (Some(expected), Some(actual)) if same_peer_ip(expected, actual) => Some(link),
            (None, None) => Some(link),
            _ => None,
        }
    }

    /// Releases the active link if it belongs to `lease_id`. A late callback
    /// for another lease never clears the current link; the bounded replay
    /// record is retained for idempotent retries.
    pub fn release(&mut self, lease_id: LeaseId) {
        let matches = self
            .current
            .as_ref()
            .is_some_and(|active| active.link.lease_id == lease_id);
        if matches {
            if let Some(active) = self.current.take() {
                self.expectations.remove(&active.link.attempt_id);
            }
        }
    }

    /// Releases the active link and expectation of one attempt.
    pub fn release_attempt(&mut self, attempt_id: AttemptId) {
        let matches = self
            .current
            .as_ref()
            .is_some_and(|active| active.link.attempt_id == attempt_id);
        if matches {
            self.current = None;
        }
        self.expectations.remove(&attempt_id);
    }

    /// Drops idempotency records whose retention window has elapsed.
    pub fn purge(&mut self, now_ms: u64) {
        self.expectations
            .retain(|_, stored| now_ms < stored.expires_at_ms);
        self.history.retain(|stored| {
            now_ms
                < stored
                    .link
                    .bound_at_ms
                    .saturating_add(GRANT_IDEMPOTENCY_TTL_MS)
        });
    }

    /// Clears every binding table entry. Used by a full runtime reset where
    /// grants are revoked as well, so neither occupancy nor replay history may
    /// survive.
    pub fn clear(&mut self) {
        self.expectations.clear();
        self.current = None;
        self.history.clear();
    }

    fn core_matches(stored: &StoredBinding, valid: &BindRequestValid, ctx: &BindContext) -> bool {
        stored.link.attempt_id == valid.attempt_id
            && stored.link.path_epoch == valid.path_epoch
            && stored.link.remote_fp == ctx.remote_fp
            && stored.ticket == valid.ticket
    }

    fn peer_target_of(link: &BoundLink) -> Option<PeerTarget> {
        match (link.sender_port, link.reverse_stream_id) {
            (Some(port), None) => Some(PeerTarget::SenderPort(port)),
            (None, Some(stream_id)) => Some(PeerTarget::ReverseStream(stream_id)),
            _ => None,
        }
    }

    fn response_for(link: &BoundLink) -> BindResponse {
        BindResponse {
            v: CONTROL_VERSION,
            attempt_id: link.attempt_id.to_base64url(),
            path_epoch: link.path_epoch,
        }
    }

    fn replay_outcome(
        stored: &StoredBinding,
        valid: &BindRequestValid,
        ctx: &BindContext,
    ) -> BindOutcome {
        if stored.link.local_fp != ctx.local_fp
            || Self::peer_target_of(&stored.link) != Some(valid.peer_target)
            || !same_local_addr(stored.link.local_addr, ctx.local_addr)
        {
            return BindOutcome::Rejected { status: 403 };
        }
        if ctx.now_ms
            < stored
                .link
                .bound_at_ms
                .saturating_add(GRANT_IDEMPOTENCY_TTL_MS)
        {
            BindOutcome::Bound {
                response: Self::response_for(&stored.link),
                link: stored.link.clone(),
                replay: true,
            }
        } else {
            BindOutcome::Rejected { status: 403 }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn attempt(byte: u8) -> AttemptId {
        AttemptId([byte; 16])
    }

    fn local_fp() -> String {
        "AA".repeat(32)
    }

    fn remote_fp() -> String {
        "BB".repeat(32)
    }

    fn key(attempt_id: AttemptId, path_epoch: u32) -> GrantKey {
        GrantKey {
            attempt_id,
            path_epoch,
            receiver_fp: local_fp(),
            sender_fp: remote_fp(),
        }
    }

    fn context(now_ms: u64) -> BindContext {
        BindContext {
            local_fp: local_fp(),
            remote_fp: remote_fp(),
            remote_addr: Some("192.168.49.2:4444".parse().unwrap()),
            local_addr: Some("192.168.49.1:53317".parse().unwrap()),
            lease_id: LeaseId(42),
            lease_bindable: true,
            now_ms,
        }
    }

    fn make_request(attempt_id: AttemptId, path_epoch: u32, ticket: &Ticket) -> BindRequest {
        BindRequest {
            v: 1,
            attempt_id: attempt_id.to_base64url(),
            path_epoch,
            ticket: ticket.to_base64url(),
            sender_port: Some(6000),
            reverse_stream_id: None,
        }
    }

    struct Fixture {
        grants: GrantStore,
        table: BindTable,
        ticket: Ticket,
        request: BindRequest,
        ctx: BindContext,
    }

    fn fixture() -> Fixture {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: None,
            },
            0,
        );
        Fixture {
            grants,
            table,
            request: make_request(attempt(1), 4, &ticket),
            ticket,
            ctx: context(0),
        }
    }

    fn bound_parts(outcome: BindOutcome) -> (BindResponse, BoundLink, bool) {
        match outcome {
            BindOutcome::Bound {
                response,
                link,
                replay,
            } => (response, link, replay),
            BindOutcome::Rejected { status } => panic!("expected bound, got rejected {status}"),
        }
    }

    #[test]
    fn parse_accepts_each_peer_target_and_serializes_camel_case() {
        let ticket = Ticket::random().to_base64url();
        let attempt_id = attempt(1).to_base64url();

        let sender_json = format!(
            r#"{{"v":1,"attemptId":"{attempt_id}","pathEpoch":2,"ticket":"{ticket}","senderPort":5000}}"#
        );
        let parsed = BindRequest::parse(sender_json.as_bytes()).unwrap();
        let valid = parsed.validate().unwrap();
        assert_eq!(valid.v, 1);
        assert_eq!(valid.attempt_id, attempt(1));
        assert_eq!(valid.path_epoch, 2);
        assert_eq!(valid.peer_target, PeerTarget::SenderPort(5000));

        let reverse_json = format!(
            r#"{{"v":1,"attemptId":"{attempt_id}","pathEpoch":3,"ticket":"{ticket}","reverseStreamId":77}}"#
        );
        let parsed = BindRequest::parse(reverse_json.as_bytes()).unwrap();
        let valid = parsed.validate().unwrap();
        assert_eq!(valid.peer_target, PeerTarget::ReverseStream(77));
        assert_eq!(parsed.sender_port, None);

        let serialized = serde_json::to_string(&parsed).unwrap();
        assert!(serialized.contains("\"attemptId\""));
        assert!(serialized.contains("\"pathEpoch\""));
        assert!(serialized.contains("\"reverseStreamId\":77"));
        assert!(!serialized.contains("reverse_stream_id"));
        assert!(!serialized.contains("senderPort"));

        let reserialized =
            serde_json::to_string(&make_request(attempt(2), 9, &Ticket::random())).unwrap();
        assert!(reserialized.contains("\"senderPort\":6000"));
        assert!(!reserialized.contains("reverseStreamId"));
    }

    #[test]
    fn parse_rejects_oversized_body_and_bad_json() {
        let too_large = vec![b' '; MAX_BIND_BODY_BYTES + 1];
        assert_eq!(
            BindRequest::parse(&too_large),
            Err(BindError::PayloadTooLarge)
        );

        // Exactly 1 KiB is allowed through the size check; invalid JSON is 400.
        let max_invalid = vec![b' '; MAX_BIND_BODY_BYTES];
        assert_eq!(BindRequest::parse(&max_invalid), Err(BindError::BadRequest));
        assert_eq!(BindRequest::parse(b""), Err(BindError::BadRequest));
        assert_eq!(BindRequest::parse(b"{"), Err(BindError::BadRequest));
        assert_eq!(
            BindRequest::parse(br#"{"v":1}"#),
            Err(BindError::BadRequest)
        );
        assert_eq!(
            BindRequest::parse(br#"{"v":300,"attemptId":"x","pathEpoch":0,"ticket":"y"}"#),
            Err(BindError::BadRequest)
        );

        // Valid JSON padded with whitespace to exactly 1024 bytes parses.
        let ticket = Ticket::random().to_base64url();
        let attempt_id = attempt(1).to_base64url();
        let base = format!(
            r#"{{"v":1,"attemptId":"{attempt_id}","pathEpoch":0,"ticket":"{ticket}","senderPort":5000}}"#
        );
        let mut padded = base.into_bytes();
        assert!(padded.len() < MAX_BIND_BODY_BYTES);
        padded.resize(MAX_BIND_BODY_BYTES, b' ');
        assert!(BindRequest::parse(&padded).is_ok());
    }

    #[test]
    fn validate_requires_version_fields_and_exactly_one_target() {
        let ticket = Ticket::random().to_base64url();
        let attempt_id = attempt(1).to_base64url();
        let base = BindRequest {
            v: 1,
            attempt_id: attempt_id.clone(),
            path_epoch: 0,
            ticket: ticket.clone(),
            sender_port: Some(5000),
            reverse_stream_id: None,
        };
        assert!(base.validate().is_ok());

        let mut both = base.clone();
        both.reverse_stream_id = Some(1);
        assert_eq!(both.validate(), Err(BindError::BadRequest));

        let mut neither = base.clone();
        neither.sender_port = None;
        assert_eq!(neither.validate(), Err(BindError::BadRequest));

        let mut zero_port = base.clone();
        zero_port.sender_port = Some(0);
        assert_eq!(zero_port.validate(), Err(BindError::BadRequest));

        let mut bad_version = base.clone();
        bad_version.v = 2;
        assert_eq!(bad_version.validate(), Err(BindError::BadRequest));

        let mut bad_attempt = base.clone();
        bad_attempt.attempt_id = "short".into();
        assert_eq!(bad_attempt.validate(), Err(BindError::BadRequest));

        let mut bad_ticket = base.clone();
        bad_ticket.ticket = "short".into();
        assert_eq!(bad_ticket.validate(), Err(BindError::BadRequest));
    }

    #[test]
    fn debug_redacts_the_ticket() {
        let ticket = Ticket::random();
        let request = make_request(attempt(1), 0, &ticket);
        let secret = ticket.to_base64url();
        let debug = format!("{request:?}");
        assert!(debug.contains("[REDACTED]"));
        assert!(!debug.contains(&secret));
        let valid = request.validate().unwrap();
        let valid_debug = format!("{valid:?}");
        assert!(valid_debug.contains("[REDACTED]"));
        assert!(!valid_debug.contains(&secret));
    }

    #[test]
    fn successful_bind_records_link_and_returns_200_shape() {
        let mut f = fixture();
        let (response, link, replay) = bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        assert!(!replay);
        assert_eq!(response.v, 1);
        assert_eq!(response.attempt_id, attempt(1).to_base64url());
        assert_eq!(response.path_epoch, 4);
        assert_eq!(link.attempt_id, attempt(1));
        assert_eq!(link.path_epoch, 4);
        assert_eq!(link.local_fp, local_fp());
        assert_eq!(link.remote_fp, remote_fp());
        assert_eq!(link.remote_addr, f.ctx.remote_addr);
        assert_eq!(link.local_addr, f.ctx.local_addr);
        assert_eq!(link.sender_port, Some(6000));
        assert_eq!(link.reverse_stream_id, None);
        assert_eq!(link.lease_id, LeaseId(42));
        assert_eq!(link.bound_at_ms, 0);

        assert_eq!(f.table.current(), Some(&link));
        assert_eq!(
            f.table.matching(&remote_fp(), f.ctx.remote_addr.as_ref()),
            Some(&link)
        );
        assert!(f
            .table
            .matching(&local_fp(), f.ctx.remote_addr.as_ref())
            .is_none());
        let other_addr: SocketAddr = "192.168.49.3:4444".parse().unwrap();
        assert!(f.table.matching(&remote_fp(), Some(&other_addr)).is_none());
        // A new TCP connection uses a different ephemeral source port.
        let new_connection: SocketAddr = "192.168.49.2:5555".parse().unwrap();
        assert_eq!(
            f.table.matching(&remote_fp(), Some(&new_connection)),
            Some(&link)
        );
        assert!(f.table.matching(&remote_fp(), None).is_none());

        // The ticket is consumed.
        let key = key(attempt(1), 4);
        assert_eq!(f.grants.check(&f.ticket, &key, 1), Ok(GrantStatus::Replay));
    }

    #[test]
    fn managed_stream_bind_has_no_port_and_matches_none_address() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(5), 1), 0).ticket;
        let request = BindRequest {
            v: 1,
            attempt_id: attempt(5).to_base64url(),
            path_epoch: 1,
            ticket: ticket.to_base64url(),
            sender_port: None,
            reverse_stream_id: Some(77),
        };
        let mut ctx = context(0);
        ctx.remote_addr = None;
        ctx.local_addr = None;
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(5),
                path_epoch: 1,
                peer_fp: remote_fp(),
                sender_port: None,
                local_addr: None,
            },
            0,
        );
        let (_, link, replay) = bound_parts(table.bind(&request, &ctx, &mut grants));
        assert!(!replay);
        assert_eq!(link.sender_port, None);
        assert_eq!(link.reverse_stream_id, Some(77));
        assert_eq!(link.remote_addr, None);
        assert_eq!(link.local_addr, None);
        assert_eq!(table.matching(&remote_fp(), None), Some(&link));
        assert!(table.matching(&remote_fp(), Some(&ctx_addr())).is_none());
    }

    fn ctx_addr() -> SocketAddr {
        "192.168.49.2:4444".parse().unwrap()
    }

    #[test]
    fn identical_retry_is_idempotent_within_ttl_and_403_after() {
        let mut f = fixture();
        let (response, link, replay) = bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        assert!(!replay);

        let mut later = f.ctx.clone();
        later.now_ms = GRANT_IDEMPOTENCY_TTL_MS - 1;
        let (response2, link2, replay2) =
            bound_parts(f.table.bind(&f.request, &later, &mut f.grants));
        assert!(replay2);
        assert_eq!(response2, response);
        assert_eq!(link2, link);
        assert_eq!(f.table.current(), Some(&link));

        let mut expired = f.ctx.clone();
        expired.now_ms = GRANT_IDEMPOTENCY_TTL_MS;
        assert_eq!(
            f.table.bind(&f.request, &expired, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert_eq!(f.table.current(), Some(&link));
    }

    #[test]
    fn occupied_link_rejects_other_attempt_with_409_without_consuming_grant() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));

        let other_ticket = f.grants.issue(key(attempt(2), 0), 0).ticket;
        let other_request = make_request(attempt(2), 0, &other_ticket);
        let outcome = f.table.bind(&other_request, &f.ctx, &mut f.grants);
        assert_eq!(outcome, BindOutcome::Rejected { status: 409 });
        assert_eq!(
            f.grants.check(&other_ticket, &key(attempt(2), 0), 1),
            Ok(GrantStatus::Fresh)
        );
        // The original link is untouched.
        assert_eq!(f.table.current().unwrap().attempt_id, attempt(1));
    }

    #[test]
    fn replay_identity_mismatch_is_403() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));

        let mut other_local = f.ctx.clone();
        other_local.local_fp = "CC".repeat(32);
        assert_eq!(
            f.table.bind(&f.request, &other_local, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );

        let mut other_target = f.request.clone();
        other_target.sender_port = Some(6001);
        assert_eq!(
            f.table.bind(&other_target, &f.ctx, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );

        let mut other_attempt = f.request.clone();
        other_attempt.attempt_id = attempt(9).to_base64url();
        assert_eq!(
            f.table.bind(&other_attempt, &f.ctx, &mut f.grants),
            BindOutcome::Rejected { status: 409 }
        );
    }

    #[test]
    fn expectation_mismatches_are_403_and_do_not_consume_the_ticket() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let request = make_request(attempt(1), 4, &ticket);
        let ctx = context(0);

        let check_fresh = |grants: &GrantStore| {
            assert_eq!(
                grants.check(&ticket, &key(attempt(1), 4), 0),
                Ok(GrantStatus::Fresh)
            );
        };

        // Wrong peer fingerprint.
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: local_fp(),
                sender_port: Some(6000),
                local_addr: None,
            },
            0,
        );
        assert_eq!(
            table.bind(&request, &ctx, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        check_fresh(&grants);

        // Wrong path epoch.
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 5,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: None,
            },
            0,
        );
        assert_eq!(
            table.bind(&request, &ctx, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        check_fresh(&grants);

        // Wrong sender port / target kind.
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6001),
                local_addr: None,
            },
            0,
        );
        assert_eq!(
            table.bind(&request, &ctx, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        check_fresh(&grants);

        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: None,
            },
            0,
        );
        let mut reverse_request = request.clone();
        reverse_request.sender_port = None;
        reverse_request.reverse_stream_id = Some(9);
        assert_eq!(
            table.bind(&reverse_request, &ctx, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        check_fresh(&grants);

        // Registering the correct expectation then succeeds.
        let (_, _, replay) = bound_parts(table.bind(&request, &ctx, &mut grants));
        assert!(!replay);
    }

    #[test]
    fn bind_without_expectation_is_allowed() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let request = make_request(attempt(1), 4, &ticket);
        let mut table = BindTable::new();
        let (_, _, replay) = bound_parts(table.bind(&request, &context(0), &mut grants));
        assert!(!replay);
    }

    #[test]
    fn grant_identity_expiry_unknown_and_reuse_failures_are_403() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let request = make_request(attempt(1), 4, &ticket);

        // Remote certificate fingerprint differs from the grant binding.
        let mut wrong_remote = context(0);
        wrong_remote.remote_fp = "CC".repeat(32);
        let mut table = BindTable::new();
        assert_eq!(
            table.bind(&request, &wrong_remote, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        // Local fingerprint differs as well.
        let mut wrong_local = context(0);
        wrong_local.local_fp = "DD".repeat(32);
        assert_eq!(
            table.bind(&request, &wrong_local, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert_eq!(
            grants.check(&ticket, &key(attempt(1), 4), 0),
            Ok(GrantStatus::Fresh)
        );

        // Expired ticket.
        let mut expired = context(60_000);
        expired.remote_addr = context(0).remote_addr;
        assert_eq!(
            table.bind(&request, &expired, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );

        // Unknown ticket.
        let unknown = make_request(attempt(1), 4, &Ticket::random());
        assert_eq!(
            table.bind(&unknown, &context(0), &mut grants),
            BindOutcome::Rejected { status: 403 }
        );

        // Ticket already committed elsewhere without a local replay record.
        let ticket2 = grants.issue(key(attempt(2), 0), 0).ticket;
        assert_eq!(
            grants.commit(&ticket2, &key(attempt(2), 0), 0),
            Ok(GrantStatus::Fresh)
        );
        let used = make_request(attempt(2), 0, &ticket2);
        assert_eq!(
            table.bind(&used, &context(0), &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
    }

    #[test]
    fn invalid_bind_request_is_400() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let mut table = BindTable::new();

        let mut both = make_request(attempt(1), 4, &ticket);
        both.reverse_stream_id = Some(5);
        assert_eq!(
            table.bind(&both, &context(0), &mut grants),
            BindOutcome::Rejected { status: 400 }
        );

        let mut neither = make_request(attempt(1), 4, &ticket);
        neither.sender_port = None;
        assert_eq!(
            table.bind(&neither, &context(0), &mut grants),
            BindOutcome::Rejected { status: 400 }
        );

        let mut bad_attempt = make_request(attempt(1), 4, &ticket);
        bad_attempt.attempt_id = "not-base64url".into();
        assert_eq!(
            table.bind(&bad_attempt, &context(0), &mut grants),
            BindOutcome::Rejected { status: 400 }
        );

        // Invalid requests never consume the grant.
        assert_eq!(
            grants.check(&ticket, &key(attempt(1), 4), 0),
            Ok(GrantStatus::Fresh)
        );
    }

    #[test]
    fn release_only_clears_the_matching_lease_and_keeps_replay_history() {
        let mut f = fixture();
        let (response, link, _) = bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));

        // A late callback for another lease cannot clear the link.
        f.table.release(LeaseId(999));
        assert_eq!(f.table.current(), Some(&link));

        f.table.release(LeaseId(42));
        assert_eq!(f.table.current(), None);
        assert!(f
            .table
            .matching(&remote_fp(), f.ctx.remote_addr.as_ref())
            .is_none());

        // The bounded replay record still answers an identical retry without
        // resurrecting occupancy.
        let mut later = f.ctx.clone();
        later.now_ms = 500;
        let (response2, link2, replay) =
            bound_parts(f.table.bind(&f.request, &later, &mut f.grants));
        assert!(replay);
        assert_eq!(response2, response);
        assert_eq!(link2, link);
        assert!(f.table.current().is_none());
    }

    #[test]
    fn replay_after_release_yields_409_when_another_attempt_occupies_link() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        f.table.release(LeaseId(42));

        let ticket2 = f.grants.issue(key(attempt(2), 0), 0).ticket;
        let request2 = make_request(attempt(2), 0, &ticket2);
        let mut ctx2 = f.ctx.clone();
        ctx2.lease_id = LeaseId(43);
        ctx2.now_ms = 10;
        bound_parts(f.table.bind(&request2, &ctx2, &mut f.grants));

        // Old attempt replay while a different attempt is bound is 409.
        let mut later = f.ctx.clone();
        later.now_ms = 20;
        assert_eq!(
            f.table.bind(&f.request, &later, &mut f.grants),
            BindOutcome::Rejected { status: 409 }
        );
    }

    #[test]
    fn release_attempt_and_purge_expire_replay_records() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));

        f.table.release_attempt(attempt(9));
        assert!(f.table.current().is_some());
        f.table.release_attempt(attempt(1));
        assert!(f.table.current().is_none());

        // Within retention, retry still replays.
        let mut later = f.ctx.clone();
        later.now_ms = 100;
        let (_, _, replay) = bound_parts(f.table.bind(&f.request, &later, &mut f.grants));
        assert!(replay);

        // Past retention, purge drops the record and the used ticket is 403.
        f.table.purge(GRANT_IDEMPOTENCY_TTL_MS);
        f.grants.purge(GRANT_IDEMPOTENCY_TTL_MS);
        let mut expired = f.ctx.clone();
        expired.now_ms = GRANT_IDEMPOTENCY_TTL_MS;
        assert_eq!(
            f.table.bind(&f.request, &expired, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );
    }

    #[test]
    fn expectation_local_ip_must_match_and_is_recorded_on_the_link() {
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(1), 4), 0).ticket;
        let request = make_request(attempt(1), 4, &ticket);
        let ctx = context(0);
        let mut table = BindTable::new();

        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: Some("192.168.49.9".parse().unwrap()),
            },
            0,
        );
        assert_eq!(
            table.bind(&request, &ctx, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert_eq!(
            grants.check(&ticket, &key(attempt(1), 4), 0),
            Ok(GrantStatus::Fresh)
        );

        // Missing connection local address cannot satisfy an expectation.
        let mut no_local = ctx.clone();
        no_local.local_addr = None;
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: Some("192.168.49.1".parse().unwrap()),
            },
            0,
        );
        assert_eq!(
            table.bind(&request, &no_local, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert_eq!(
            grants.check(&ticket, &key(attempt(1), 4), 0),
            Ok(GrantStatus::Fresh)
        );

        // The matching local IP succeeds and is retained on the bound link.
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: Some("192.168.49.1".parse().unwrap()),
            },
            0,
        );
        let (_, link, replay) = bound_parts(table.bind(&request, &ctx, &mut grants));
        assert!(!replay);
        assert_eq!(link.local_addr, ctx.local_addr);
    }

    #[test]
    fn replay_requires_same_local_ip_and_ignores_its_port() {
        let mut f = fixture();
        let (_, link, _) = bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));

        let mut other_local_ip = f.ctx.clone();
        other_local_ip.local_addr = Some("192.168.49.9:53317".parse().unwrap());
        assert_eq!(
            f.table.bind(&f.request, &other_local_ip, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );

        let mut missing_local = f.ctx.clone();
        missing_local.local_addr = None;
        assert_eq!(
            f.table.bind(&f.request, &missing_local, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );

        // A fresh connection on the same local IP with a different port is
        // still an idempotent replay of the original link.
        let mut other_local_port = f.ctx.clone();
        other_local_port.local_addr = Some("192.168.49.1:60001".parse().unwrap());
        let (_, replay_link, replay) =
            bound_parts(f.table.bind(&f.request, &other_local_port, &mut f.grants));
        assert!(replay);
        assert_eq!(replay_link, link);
        assert_eq!(replay_link.local_addr, f.ctx.local_addr);
    }

    #[test]
    fn history_replay_requires_the_current_bindable_lease_and_rebinds_otherwise() {
        let mut f = fixture();
        let (first_response, first_link, first_replay) =
            bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        assert!(!first_replay);
        assert_eq!(first_link.lease_id, LeaseId(42));
        assert_eq!(first_link.bound_at_ms, 0);

        // Lease 42 ends (late release callback); its history record remains.
        f.table.release(LeaseId(42));
        assert!(f.table.current().is_none());

        // Same lease id is no longer bindable: the historical record cannot be
        // an idempotent replay, and a fresh bind without a bindable lease is
        // rejected.
        let mut stale = f.ctx.clone();
        stale.now_ms = 100;
        stale.lease_bindable = false;
        assert_eq!(
            f.table.bind(&f.request, &stale, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert!(f.table.current().is_none());

        // A new bindable lease for the same attempt/epoch arrives. The stale
        // history record must not short-circuit the bind: the request is
        // re-bound under lease 43 (fresh outcome, same response, new lease id)
        // even though the ticket was already committed by this table.
        let mut rebound = f.ctx.clone();
        rebound.now_ms = 100;
        rebound.lease_id = LeaseId(43);
        let (response2, link2, replay2) =
            bound_parts(f.table.bind(&f.request, &rebound, &mut f.grants));
        assert!(!replay2, "stale history lease must produce a fresh bind");
        assert_eq!(response2, first_response);
        assert_eq!(link2.lease_id, LeaseId(43));
        assert_eq!(link2.bound_at_ms, 100);
        assert_eq!(f.table.current(), Some(&link2));

        // While the new lease is current, retries are idempotent replays of it.
        let mut retry = rebound.clone();
        retry.now_ms = 200;
        let (response3, link3, replay3) =
            bound_parts(f.table.bind(&f.request, &retry, &mut f.grants));
        assert!(replay3);
        assert_eq!(response3, response2);
        assert_eq!(link3, link2);
    }

    #[test]
    fn history_replay_after_release_does_not_reuse_a_non_bindable_lease_id() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        f.table.release(LeaseId(42));

        // A caller that somehow still presents the old lease id after release
        // must not receive a 200 replay; it is neither a replay nor bindable.
        let mut released = f.ctx.clone();
        released.now_ms = 50;
        released.lease_bindable = false;
        assert_eq!(
            f.table.bind(&f.request, &released, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert!(f.table.current().is_none());
    }

    #[test]
    fn expectations_expire_after_ttl_and_purge_reclaims_them() {
        let mut grants = GrantStore::new();
        // Ticket issued slightly after the expectation so a window exists
        // where the expectation expired but the ticket is still fresh.
        let ticket = grants.issue(key(attempt(1), 4), 10).ticket;
        let request = make_request(attempt(1), 4, &ticket);
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: Some("192.168.49.9".parse().unwrap()),
            },
            0,
        );

        // Within TTL the mismatching expectation rejects without consuming the
        // ticket.
        let inside = context(EXPECTATION_TTL_MS - 1);
        assert_eq!(
            table.bind(&request, &inside, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        assert_eq!(
            grants.check(&ticket, &key(attempt(1), 4), EXPECTATION_TTL_MS - 1),
            Ok(GrantStatus::Fresh)
        );

        // At TTL the expectation is treated as absent (like after purge), so
        // the still-fresh ticket binds successfully.
        let at_ttl = context(EXPECTATION_TTL_MS);
        let (_, link, replay) = bound_parts(table.bind(&request, &at_ttl, &mut grants));
        assert!(!replay);
        assert_eq!(link.lease_id, LeaseId(42));

        // purge drops expectations independently of bind history.
        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: remote_fp(),
                sender_port: Some(6000),
                local_addr: Some("192.168.49.9".parse().unwrap()),
            },
            5,
        );
        table.purge(5 + EXPECTATION_TTL_MS - 1);
        let second_ticket = grants.issue(key(attempt(1), 4), 20).ticket;
        let mut request2 = request.clone();
        request2.ticket = second_ticket.to_base64url();
        let mut live = context(5 + EXPECTATION_TTL_MS - 1);
        live.lease_id = LeaseId(43);
        assert_eq!(
            table.bind(&request2, &live, &mut grants),
            BindOutcome::Rejected { status: 403 }
        );
        table.purge(5 + EXPECTATION_TTL_MS);
        let mut expired = context(5 + EXPECTATION_TTL_MS);
        expired.lease_id = LeaseId(43);
        let (_, _, replay) = bound_parts(table.bind(&request2, &expired, &mut grants));
        assert!(!replay);
    }

    #[test]
    fn clear_drops_occupancy_expectations_and_replay_history() {
        let mut f = fixture();
        bound_parts(f.table.bind(&f.request, &f.ctx, &mut f.grants));
        f.table.clear();
        assert!(f.table.current().is_none());
        // Previously bound request is no longer replayed and its consumed
        // ticket is rejected.
        let mut later = f.ctx.clone();
        later.now_ms = 10;
        assert_eq!(
            f.table.bind(&f.request, &later, &mut f.grants),
            BindOutcome::Rejected { status: 403 }
        );

        let mut table = BindTable::new();
        table.expect(
            BindExpectation {
                attempt_id: attempt(1),
                path_epoch: 4,
                peer_fp: local_fp(),
                sender_port: Some(6000),
                local_addr: None,
            },
            0,
        );
        table.clear();
        let mut grants = GrantStore::new();
        let ticket = grants.issue(key(attempt(3), 0), 0).ticket;
        let request = make_request(attempt(3), 0, &ticket);
        let (_, _, replay) = bound_parts(table.bind(&request, &context(0), &mut grants));
        assert!(!replay);
    }
}
