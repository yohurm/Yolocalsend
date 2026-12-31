//! Shared server-side state for nearby temporary entrances.
//!
//! The plugin/FFI layer owns an `Arc<std::sync::Mutex<NearbyServerState>>` and
//! passes it to `ServerConfigV2::nearby`. It prepares the entrance restriction,
//! registers route leases, issues grants and registers bind expectations under
//! that lock. The HTTP server consults the same lock for ingress admission and
//! processes `POST /yolocalsend/nearby/v1/bind` against the bind table/grant
//! store.

use crate::nearby::admission::{EntranceKind, EntrancePolicy, IngressEvidence, LanBinding};
use crate::nearby::bind::{BindTable, BoundLink};
use crate::nearby::grant::GrantStore;
use crate::nearby::lease::{LeaseId, LeaseState, RouteLeaseRegistry};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::broadcast;

/// Capacity of the bound-link broadcast channel. Notifications are only sent
/// when a *fresh* link is bound (idempotent replays do not notify again).
const BOUND_EVENT_CAPACITY: usize = 64;

/// Synchronous observer invoked for every freshly bound link, in the same
/// order the link becomes current. The plugin runtime installs one to route
/// `Bound` notifications into its unified ordered event bus instead of relying
/// on the lossy broadcast channel.
pub type BoundObserver = Arc<dyn Fn(&BoundLink) + Send + Sync>;

/// Synchronous observer invoked when a route lease ends (released, closing,
/// invalidated or expired) so an in-flight v2 HTTP session bound to that lease
/// can be cancelled and emit its single `SessionEnd`. Invoked without holding
/// the nearby state lock where callers can arrange it (except `purge`, whose
/// observer implementations must only schedule work).
pub type LeaseCancelObserver = Arc<dyn Fn(LeaseId) + Send + Sync>;

/// Current time in Unix epoch milliseconds. Every nearby table that takes a
/// `now_ms` argument (leases, grants, bind, purge) must use this same clock;
/// export it to the plugin layer so tickets and expectations expire correctly.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

pub struct NearbyServerState {
    /// Local route leases (one active non-LAN lease at most).
    pub leases: RouteLeaseRegistry,

    /// One-time bind tickets and their replay/idempotency window.
    pub grants: GrantStore,

    /// Registered expectations, the currently bound temporary link and bind
    /// replay history.
    pub bind: BindTable,

    /// Frozen LAN interface set and restriction generation.
    pub entrance: EntrancePolicy,

    /// Broadcast channel for freshly bound links.
    pub bound_tx: broadcast::Sender<BoundLink>,

    /// Optional ordered observer for freshly bound links (see
    /// [`BoundObserver`]). Invoked in addition to `bound_tx`.
    pub bound_observer: Option<BoundObserver>,

    /// Optional observer notified when a lease ends for any reason.
    pub lease_cancel_observer: Option<LeaseCancelObserver>,

    /// Fingerprint of the identity that configured nearby ingress. `None`
    /// means nearby is not configured: temporary entrances are rejected while
    /// LAN ingress keeps working normally.
    pub configured_fingerprint: Option<String>,
}

impl Default for NearbyServerState {
    fn default() -> Self {
        Self::new()
    }
}

/// Immutable view of the nearby state for diagnostics / plugin queries.
#[derive(Clone, Debug)]
pub struct NearbyStateSnapshot {
    pub entrance_generation: u64,
    pub entrance_restricted: bool,
    pub lease_generation: u64,
    pub active_leases: usize,
    pub grants: usize,
    pub current_bound: Option<BoundLink>,
}

impl NearbyServerState {
    pub fn new() -> Self {
        let (bound_tx, _) = broadcast::channel(BOUND_EVENT_CAPACITY);
        Self {
            leases: RouteLeaseRegistry::new(),
            grants: GrantStore::new(),
            bind: BindTable::new(),
            entrance: EntrancePolicy::new(),
            bound_tx,
            bound_observer: None,
            lease_cancel_observer: None,
            configured_fingerprint: None,
        }
    }

    /// Installs (or replaces) the synchronous observer for fresh bind links.
    pub fn set_bound_observer(&mut self, observer: BoundObserver) {
        self.bound_observer = Some(observer);
    }

    /// Installs (or replaces) the observer notified when a lease ends.
    pub fn set_lease_cancel_observer(&mut self, observer: LeaseCancelObserver) {
        self.lease_cancel_observer = Some(observer);
    }

    /// Returns the installed lease-end observer, if any.
    pub fn lease_cancel_observer(&self) -> Option<LeaseCancelObserver> {
        self.lease_cancel_observer.clone()
    }

    /// Notifies the lease-end observer for one specific lease.
    pub fn notify_lease_cancelled(&self, lease_id: LeaseId) {
        if let Some(observer) = &self.lease_cancel_observer {
            observer(lease_id);
        }
    }

    /// Records the configured nearby identity (uppercase hex SHA-256 of the
    /// local certificate). While unset, temporary entrances are rejected.
    pub fn set_configured_fingerprint(&mut self, fingerprint: impl Into<String>) {
        self.configured_fingerprint = Some(fingerprint.into());
    }

    /// Clears the configured nearby identity, so temporary entrances are
    /// rejected again until a new identity is configured.
    pub fn clear_configured_fingerprint(&mut self) {
        self.configured_fingerprint = None;
    }

    pub fn is_configured(&self) -> bool {
        self.configured_fingerprint.is_some()
    }

    pub fn configured_fingerprint(&self) -> Option<&str> {
        self.configured_fingerprint.as_deref()
    }

    /// Subscribe to fresh [`BoundLink`] notifications. Subscribers created
    /// after a bind only see later binds; they can read the current link with
    /// [`NearbyServerState::snapshot`] or `bind.current()`.
    pub fn subscribe_binds(&self) -> broadcast::Receiver<BoundLink> {
        self.bound_tx.subscribe()
    }

    pub fn snapshot(&self) -> NearbyStateSnapshot {
        NearbyStateSnapshot {
            entrance_generation: self.entrance.generation(),
            entrance_restricted: self.entrance.is_restricted(),
            lease_generation: self.leases.generation(),
            active_leases: self.leases.active_count(),
            grants: self.grants.len(),
            current_bound: self.bind.current().cloned(),
        }
    }

    /// Freezes the supplied LAN IPs, enables restricted entrances and returns
    /// the new generation. Every non-frozen local destination address is
    /// treated as a temporary nearby entrance until restriction ends.
    pub fn begin_entrance_restriction(
        &mut self,
        frozen_lan_ips: impl IntoIterator<Item = IpAddr>,
    ) -> u64 {
        self.entrance.begin(frozen_lan_ips)
    }

    /// Freezes LAN entrances with their interface ownership evidence (local
    /// address, interface index, prefix length and IPv6 scope).
    pub fn begin_entrance_restriction_owned(
        &mut self,
        frozen: impl IntoIterator<Item = LanBinding>,
    ) -> u64 {
        self.entrance.begin_owned(frozen)
    }

    /// Lifts the entrance restriction if `generation` is current. Returns
    /// whether the restriction was lifted.
    pub fn end_entrance_restriction(&mut self, generation: u64) -> bool {
        self.entrance.end(generation)
    }

    pub fn classify(&self, local_ip: IpAddr) -> EntranceKind {
        self.entrance.classify(local_ip)
    }

    /// Evidence-based admission decision (see
    /// [`EntrancePolicy::classify_evidence`]). This is the only classification
    /// used by the HTTP ingress.
    pub fn classify_evidence(&self, evidence: Option<&IngressEvidence>) -> EntranceKind {
        self.entrance.classify_evidence(evidence)
    }

    /// Publishes a freshly bound link to subscribers. A missing receiver is
    /// not an error (the plugin may start listening later).
    pub fn publish_bound(&self, link: BoundLink) {
        let _ = self.bound_tx.send(link.clone());
        if let Some(observer) = &self.bound_observer {
            observer(&link);
        }
    }

    /// Returns the current bound link for an authenticated peer.
    ///
    /// Note: `BindTable::matching` from the protocol crate compares the full
    /// stored `SocketAddr`, including the ephemeral source port of the bind
    /// connection. Subsequent upload/cancel requests arrive on new TCP
    /// connections and therefore have different source ports. Server ingress
    /// matches the same peer IP (and IPv6 scope) for TCP links, while managed
    /// links (`None`) match only `None`. Exact-address checks are kept for
    /// replay/authorization in `BindTable` itself.
    pub fn matching_bound_link(
        &self,
        remote_fp: &str,
        remote_addr: Option<&SocketAddr>,
        local_addr: Option<&SocketAddr>,
    ) -> Option<BoundLink> {
        let link = self.bind.current()?;
        if link.remote_fp != remote_fp {
            return None;
        }
        if !same_peer_address(link.remote_addr.as_ref(), remote_addr)
            || !same_peer_address(link.local_addr.as_ref(), local_addr)
        {
            return None;
        }
        Some(link.clone())
    }

    /// Whether `lease_id` accepts connections arriving on `local_ip`. A lease
    /// with no recorded local addresses never accepts a local IP.
    pub fn lease_accepts_local_ip(&self, lease_id: LeaseId, local_ip: IpAddr) -> bool {
        self.leases
            .get(lease_id)
            .is_some_and(|lease| lease.spec.local_addresses.contains(&local_ip))
    }

    /// Purges expired grant/bind replay records, reclaims expired leases and
    /// releases a bound link whose lease is no longer usable so it cannot
    /// block a new bind.
    pub fn purge(&mut self, now_ms: u64) {
        let live_before: Vec<LeaseId> = self
            .leases
            .live_ids()
            .into_iter()
            .filter(|id| {
                self.leases
                    .get(*id)
                    .is_some_and(|lease| lease.state != LeaseState::Released)
            })
            .collect();
        self.grants.purge(now_ms);
        self.bind.purge(now_ms);
        self.leases.purge_expired(now_ms);
        let mut expired: Vec<LeaseId> = Vec::new();
        for lease_id in live_before {
            if self
                .leases
                .get(lease_id)
                .is_some_and(|lease| lease.state == LeaseState::Released)
            {
                expired.push(lease_id);
            }
        }
        if let Some(link) = self.bind.current().cloned() {
            let lease_usable = self.leases.get(link.lease_id).is_some_and(|lease| {
                lease.state == LeaseState::Active
                    && lease.generation == self.leases.generation()
                    && lease
                        .spec
                        .expires_at_ms
                        .is_none_or(|expires_at| now_ms < expires_at)
            });
            if !lease_usable {
                self.bind.release(link.lease_id);
            }
        }
        if let Some(observer) = &self.lease_cancel_observer {
            for lease_id in expired {
                observer(lease_id);
            }
        }
    }
}

fn same_peer_address(bound: Option<&SocketAddr>, actual: Option<&SocketAddr>) -> bool {
    match (bound, actual) {
        (Some(bound), Some(actual)) => {
            bound.ip() == actual.ip() && scope_id(bound) == scope_id(actual)
        }
        (None, None) => true,
        _ => false,
    }
}

fn scope_id(addr: &SocketAddr) -> u32 {
    match addr {
        SocketAddr::V4(_) => 0,
        SocketAddr::V6(addr) => addr.scope_id(),
    }
}
