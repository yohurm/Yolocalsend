//! One-time bind grants. A grant is a 32 byte random ticket bound to the
//! verified attempt, path epoch and both certificate fingerprints. Tickets are
//! single-use; a successful submission with the same key is idempotent for a
//! bounded retention window.

use std::collections::HashMap;
use std::fmt;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::Rng;

use crate::nearby::wire::AttemptId;

pub const TICKET_TTL_MS: u64 = 60_000;
pub const GRANT_IDEMPOTENCY_TTL_MS: u64 = 120_000;

const TICKET_LEN: usize = 32;
const BASE64_TICKET_LEN: usize = 43;

/// 32 byte random one-time ticket. Its `Debug` output is always redacted.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct Ticket([u8; 32]);

impl fmt::Debug for Ticket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Ticket([REDACTED])")
    }
}

impl Ticket {
    pub fn random() -> Self {
        let mut bytes = [0u8; TICKET_LEN];
        rand::rng().fill_bytes(&mut bytes);
        Self(bytes)
    }

    pub fn to_base64url(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.0)
    }

    pub fn from_base64url(s: &str) -> Result<Self, GrantError> {
        if s.len() != BASE64_TICKET_LEN {
            return Err(GrantError::Invalid);
        }
        let decoded = URL_SAFE_NO_PAD.decode(s).map_err(|_| GrantError::Invalid)?;
        let bytes: [u8; TICKET_LEN] = decoded
            .as_slice()
            .try_into()
            .map_err(|_| GrantError::Invalid)?;
        Ok(Self(bytes))
    }
}

/// Identity binding of a grant.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GrantKey {
    pub attempt_id: AttemptId,
    pub path_epoch: u32,
    pub receiver_fp: String,
    pub sender_fp: String,
}

#[derive(Clone, Debug)]
pub struct IssuedGrant {
    pub ticket: Ticket,
    pub expires_at_ms: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GrantStatus {
    /// Not yet used and within its ticket TTL.
    Fresh,
    /// Already committed with the same key, still within the idempotency window.
    Replay,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum GrantError {
    #[error("invalid ticket")]
    Invalid,
    #[error("ticket expired")]
    Expired,
    #[error("ticket does not match this identity")]
    WrongKey,
    #[error("ticket has already been used")]
    Used,
}

struct GrantRecord {
    key: GrantKey,
    expires_at_ms: u64,
    committed_at_ms: Option<u64>,
}

/// In-memory grant table. `Default` creates an empty table.
#[derive(Default)]
pub struct GrantStore {
    grants: HashMap<Ticket, GrantRecord>,
}

impl GrantStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn issue(&mut self, key: GrantKey, now_ms: u64) -> IssuedGrant {
        let ticket = loop {
            let candidate = Ticket::random();
            if !self.grants.contains_key(&candidate) {
                break candidate;
            }
        };
        let expires_at_ms = now_ms.saturating_add(TICKET_TTL_MS);
        self.grants.insert(
            ticket.clone(),
            GrantRecord {
                key,
                expires_at_ms,
                committed_at_ms: None,
            },
        );
        IssuedGrant {
            ticket,
            expires_at_ms,
        }
    }

    pub fn check(
        &self,
        ticket: &Ticket,
        key: &GrantKey,
        now_ms: u64,
    ) -> Result<GrantStatus, GrantError> {
        let record = self.grants.get(ticket).ok_or(GrantError::Invalid)?;
        Self::evaluate(record, key, now_ms)
    }

    pub fn commit(
        &mut self,
        ticket: &Ticket,
        key: &GrantKey,
        now_ms: u64,
    ) -> Result<GrantStatus, GrantError> {
        let record = self.grants.get_mut(ticket).ok_or(GrantError::Invalid)?;
        if &record.key != key {
            return Err(GrantError::WrongKey);
        }
        if let Some(committed_at) = record.committed_at_ms {
            if now_ms < committed_at.saturating_add(GRANT_IDEMPOTENCY_TTL_MS) {
                return Ok(GrantStatus::Replay);
            }
            return Err(GrantError::Used);
        }
        if now_ms >= record.expires_at_ms {
            return Err(GrantError::Expired);
        }
        record.committed_at_ms = Some(now_ms);
        Ok(GrantStatus::Fresh)
    }

    pub fn revoke(&mut self, ticket: &Ticket) {
        self.grants.remove(ticket);
    }

    pub fn purge(&mut self, now_ms: u64) {
        self.grants
            .retain(|_, record| match record.committed_at_ms {
                Some(committed_at) => {
                    now_ms < committed_at.saturating_add(GRANT_IDEMPOTENCY_TTL_MS)
                }
                None => now_ms < record.expires_at_ms,
            });
    }

    pub fn len(&self) -> usize {
        self.grants.len()
    }

    pub fn is_empty(&self) -> bool {
        self.grants.is_empty()
    }

    fn evaluate(
        record: &GrantRecord,
        key: &GrantKey,
        now_ms: u64,
    ) -> Result<GrantStatus, GrantError> {
        if &record.key != key {
            return Err(GrantError::WrongKey);
        }
        if let Some(committed_at) = record.committed_at_ms {
            if now_ms < committed_at.saturating_add(GRANT_IDEMPOTENCY_TTL_MS) {
                return Ok(GrantStatus::Replay);
            }
            return Err(GrantError::Used);
        }
        if now_ms >= record.expires_at_ms {
            return Err(GrantError::Expired);
        }
        Ok(GrantStatus::Fresh)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn attempt(byte: u8) -> AttemptId {
        AttemptId([byte; 16])
    }

    fn key() -> GrantKey {
        GrantKey {
            attempt_id: attempt(1),
            path_epoch: 3,
            receiver_fp: "AA".repeat(32),
            sender_fp: "BB".repeat(32),
        }
    }

    #[test]
    fn ticket_is_43_char_unpadded_base64url_and_round_trips() {
        let ticket = Ticket::random();
        let encoded = ticket.to_base64url();
        assert_eq!(encoded.len(), 43);
        assert!(!encoded.contains('='));
        assert!(!encoded.contains('+'));
        assert!(!encoded.contains('/'));
        assert_eq!(Ticket::from_base64url(&encoded).unwrap(), ticket);

        assert_eq!(Ticket::from_base64url("").unwrap_err(), GrantError::Invalid);
        assert_eq!(
            Ticket::from_base64url("abc").unwrap_err(),
            GrantError::Invalid
        );
        assert!(Ticket::from_base64url(&format!("{encoded}A")).is_err());
        assert!(Ticket::from_base64url(&encoded[..42]).is_err());
        assert!(Ticket::from_base64url(&format!("{}=", &encoded[..42])).is_err());
        assert!(Ticket::from_base64url(&"!".repeat(43)).is_err());
    }

    #[test]
    fn ticket_debug_is_redacted() {
        let ticket = Ticket::random();
        let secret = ticket.to_base64url();
        let debug = format!("{ticket:?}");
        assert!(debug.contains("[REDACTED]"));
        assert!(!debug.contains(&secret));
    }

    #[test]
    fn issued_grant_is_fresh_within_60_seconds_and_expires_at_deadline() {
        let mut store = GrantStore::new();
        assert!(store.is_empty());
        let issued = store.issue(key(), 1_000);
        assert_eq!(issued.expires_at_ms, 61_000);
        assert_eq!(store.len(), 1);
        assert!(!store.is_empty());

        assert_eq!(
            store.check(&issued.ticket, &key(), 1_000),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(
            store.check(&issued.ticket, &key(), 60_999),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(
            store.check(&issued.ticket, &key(), 61_000),
            Err(GrantError::Expired)
        );
    }

    #[test]
    fn unknown_ticket_and_wrong_keys_are_rejected() {
        let mut store = GrantStore::new();
        let issued = store.issue(key(), 0);
        let unknown = Ticket::random();
        assert_eq!(store.check(&unknown, &key(), 0), Err(GrantError::Invalid));
        assert_eq!(store.commit(&unknown, &key(), 0), Err(GrantError::Invalid));

        let mut wrong_attempt = key();
        wrong_attempt.attempt_id = attempt(2);
        let mut wrong_epoch = key();
        wrong_epoch.path_epoch += 1;
        let mut wrong_receiver = key();
        wrong_receiver.receiver_fp = "CC".repeat(32);
        let mut wrong_sender = key();
        wrong_sender.sender_fp = "DD".repeat(32);

        for bad_key in [wrong_attempt, wrong_epoch, wrong_receiver, wrong_sender] {
            assert_eq!(
                store.check(&issued.ticket, &bad_key, 0),
                Err(GrantError::WrongKey)
            );
            assert_eq!(
                store.commit(&issued.ticket, &bad_key, 0),
                Err(GrantError::WrongKey)
            );
        }
        // Failed attempts must not consume the ticket.
        assert_eq!(
            store.check(&issued.ticket, &key(), 0),
            Ok(GrantStatus::Fresh)
        );
    }

    #[test]
    fn commit_is_one_time_but_idempotent_for_same_key() {
        let mut store = GrantStore::new();
        let issued = store.issue(key(), 100);

        assert_eq!(
            store.commit(&issued.ticket, &key(), 100),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(
            store.check(&issued.ticket, &key(), 101),
            Ok(GrantStatus::Replay)
        );
        assert_eq!(
            store.commit(&issued.ticket, &key(), 200),
            Ok(GrantStatus::Replay)
        );
        assert_eq!(
            store.commit(&issued.ticket, &key(), 100 + GRANT_IDEMPOTENCY_TTL_MS - 1),
            Ok(GrantStatus::Replay)
        );
        // The idempotency window is bounded; afterwards the ticket stays used.
        assert_eq!(
            store.commit(&issued.ticket, &key(), 100 + GRANT_IDEMPOTENCY_TTL_MS),
            Err(GrantError::Used)
        );
        assert_eq!(
            store.check(&issued.ticket, &key(), 100 + GRANT_IDEMPOTENCY_TTL_MS),
            Err(GrantError::Used)
        );
        // A different identity can never replay it either.
        let mut other = key();
        other.attempt_id = attempt(9);
        assert_eq!(
            store.commit(&issued.ticket, &other, 150),
            Err(GrantError::WrongKey)
        );
    }

    #[test]
    fn expired_ticket_cannot_be_committed() {
        let mut store = GrantStore::new();
        let issued = store.issue(key(), 0);
        assert_eq!(
            store.commit(&issued.ticket, &key(), TICKET_TTL_MS),
            Err(GrantError::Expired)
        );
        assert_eq!(
            store.check(&issued.ticket, &key(), TICKET_TTL_MS),
            Err(GrantError::Expired)
        );
    }

    #[test]
    fn revoke_destroys_the_grant() {
        let mut store = GrantStore::new();
        let issued = store.issue(key(), 0);
        store.revoke(&issued.ticket);
        assert_eq!(store.len(), 0);
        assert_eq!(
            store.check(&issued.ticket, &key(), 1),
            Err(GrantError::Invalid)
        );
        assert_eq!(
            store.commit(&issued.ticket, &key(), 1),
            Err(GrantError::Invalid)
        );
        // Revoking an unknown ticket is a no-op.
        store.revoke(&Ticket::random());
        assert_eq!(store.len(), 0);
    }

    #[test]
    fn purge_drops_expired_uncommitted_and_old_committed_records_only() {
        let mut store = GrantStore::new();
        let expired_unused = store.issue(key(), 0);
        let fresh_unused = store.issue(key(), 50_000);
        let committed = store.issue(key(), 0);
        assert_eq!(
            store.commit(&committed.ticket, &key(), 10),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(store.len(), 3);

        store.purge(60_000);
        assert_eq!(store.len(), 2);
        assert_eq!(
            store.check(&expired_unused.ticket, &key(), 60_000),
            Err(GrantError::Invalid)
        );
        assert_eq!(
            store.check(&fresh_unused.ticket, &key(), 60_000),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(
            store.check(&committed.ticket, &key(), 60_000),
            Ok(GrantStatus::Replay)
        );

        store.purge(110_000);
        assert_eq!(store.len(), 1);
        assert_eq!(
            store.check(&committed.ticket, &key(), 110_000),
            Ok(GrantStatus::Replay)
        );

        store.purge(10 + GRANT_IDEMPOTENCY_TTL_MS);
        assert_eq!(store.len(), 0);
        assert_eq!(
            store.check(&committed.ticket, &key(), 10 + GRANT_IDEMPOTENCY_TTL_MS),
            Err(GrantError::Invalid)
        );
    }

    #[test]
    fn issuing_multiple_tickets_keeps_them_independent() {
        let mut store = GrantStore::default();
        let first = store.issue(key(), 0);
        let mut other_key = key();
        other_key.attempt_id = attempt(4);
        let second = store.issue(other_key.clone(), 0);
        assert_ne!(first.ticket, second.ticket);
        assert_eq!(store.len(), 2);

        assert_eq!(
            store.commit(&first.ticket, &key(), 5),
            Ok(GrantStatus::Fresh)
        );
        assert_eq!(
            store.check(&first.ticket, &other_key, 5),
            Err(GrantError::WrongKey)
        );
        assert_eq!(
            store.check(&second.ticket, &other_key, 5),
            Ok(GrantStatus::Fresh)
        );
    }
}
