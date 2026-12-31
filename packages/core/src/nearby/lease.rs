//! Local route leases. Every temporary network path registers a lease with a
//! generation, the expected peer certificate fingerprint, and fixed endpoints.
//! Before every new dial the caller re-checks the lease; ids never leave the
//! process.

use std::collections::HashMap;
use std::net::IpAddr;

use rand::Rng;
use serde::{Deserialize, Serialize};

use crate::nearby::wire::{AttemptId, ControlRole, PathKind};

/// Default maximum lifetime of a route lease when callers do not supply an
/// explicit expiry (production `expiresAtMs` is currently `null`) or supply a
/// longer one. Bounds the single temporary-link slot, stale lease metadata and
/// bound links even if the peer disappears without a release callback.
pub const DEFAULT_MAX_LEASE_TTL_MS: u64 = 15 * 60_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct LeaseId(pub u64);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum RouteEndpoint {
    Tcp {
        host: String,
        port: u16,
    },
    Managed {
        #[serde(rename = "streamId")]
        stream_id: u64,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeaseState {
    Active,
    Closing,
    Released,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LeaseSpec {
    pub kind: PathKind,
    pub attempt_id: AttemptId,
    pub path_epoch: u32,
    pub local_role: ControlRole,
    pub expected_fingerprint: String,
    pub remote: RouteEndpoint,
    pub local: Option<RouteEndpoint>,
    pub expires_at_ms: Option<u64>,
    pub network_ref: Option<u64>,
    /// Local interface addresses (IPs) this lease may be reached on. An empty
    /// list means the caller did not provide them; receiver binding and
    /// reverse cancellation require the attempted local IP to be listed.
    pub local_addresses: Vec<IpAddr>,
    /// Optional local interface name, used by the plugin to exclude active
    /// temporary interfaces from the frozen LAN entrance set.
    pub interface_name: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RouteLease {
    pub id: LeaseId,
    pub generation: u64,
    pub spec: LeaseSpec,
    pub state: LeaseState,
    pub created_at_ms: u64,
    pub bound: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum LeaseError {
    #[error("unknown lease")]
    Unknown,
    #[error("lease is not active")]
    NotActive,
    #[error("lease has expired")]
    Expired,
    #[error("endpoint does not match the lease")]
    EndpointMismatch,
    #[error("certificate fingerprint does not match the lease")]
    FingerprintMismatch,
    #[error("another temporary data link is already active")]
    Busy,
    #[error("lease belongs to a stale generation")]
    GenerationMismatch,
}

/// Bounded in-memory lease registry. At most one non-LAN lease may be Active
/// or Closing at any time; LAN leases do not consume that slot.
pub struct RouteLeaseRegistry {
    leases: HashMap<LeaseId, RouteLease>,
    generation: u64,
    /// Upper bound applied on registration and renewal. `None` disables the
    /// clamp (only intended for callers that manage expiry themselves).
    max_ttl_ms: Option<u64>,
}

impl Default for RouteLeaseRegistry {
    fn default() -> Self {
        Self {
            leases: HashMap::new(),
            generation: 0,
            max_ttl_ms: Some(DEFAULT_MAX_LEASE_TTL_MS),
        }
    }
}

impl RouteLeaseRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Configures the maximum lease lifetime applied by [`Self::register`] and
    /// [`Self::renew`]. `None` disables the clamp.
    pub fn set_max_ttl_ms(&mut self, max_ttl_ms: Option<u64>) {
        self.max_ttl_ms = max_ttl_ms;
    }

    pub fn max_ttl_ms(&self) -> Option<u64> {
        self.max_ttl_ms
    }

    /// Registers a new lease. Non-LAN leases are mutually exclusive across the
    /// Active and Closing states; an unexpired existing temporary link yields
    /// [`LeaseError::Busy`]. A missing expiry is clamped to
    /// `now_ms + max_ttl_ms`, and an explicit expiry longer than that is
    /// clamped as well, so every lease has a bounded lifetime by default.
    pub fn register(&mut self, spec: LeaseSpec, now_ms: u64) -> Result<LeaseId, LeaseError> {
        if spec.kind != PathKind::Lan
            && self.leases.values().any(|lease| {
                lease.spec.kind != PathKind::Lan
                    && matches!(lease.state, LeaseState::Active | LeaseState::Closing)
            })
        {
            return Err(LeaseError::Busy);
        }
        let spec = LeaseSpec {
            expires_at_ms: Self::effective_expiry(spec.expires_at_ms, now_ms, self.max_ttl_ms),
            ..spec
        };
        let id = self.generate_id();
        let lease = RouteLease {
            id,
            generation: self.generation,
            spec,
            state: LeaseState::Active,
            created_at_ms: now_ms,
            bound: false,
        };
        self.leases.insert(id, lease);
        Ok(id)
    }

    /// Renews an Active lease, extending its expiry to `now_ms + max_ttl_ms`
    /// when a maximum TTL is configured. Returns the resulting expiry.
    pub fn renew(&mut self, id: LeaseId, now_ms: u64) -> Result<Option<u64>, LeaseError> {
        let generation = self.generation;
        let max_ttl_ms = self.max_ttl_ms;
        let lease = self.leases.get_mut(&id).ok_or(LeaseError::Unknown)?;
        Self::ensure_usable(lease, generation, now_ms)?;
        if let Some(ttl) = max_ttl_ms {
            lease.spec.expires_at_ms = Some(now_ms.saturating_add(ttl));
        }
        Ok(lease.spec.expires_at_ms)
    }

    /// Verifies that a lease may be used for a new outbound connection to the
    /// given endpoint and certificate fingerprint.
    pub fn check_outbound(
        &self,
        id: LeaseId,
        endpoint: &RouteEndpoint,
        expected_fp: &str,
        now_ms: u64,
    ) -> Result<&RouteLease, LeaseError> {
        let lease = self.leases.get(&id).ok_or(LeaseError::Unknown)?;
        Self::ensure_usable(lease, self.generation, now_ms)?;
        if &lease.spec.remote != endpoint {
            return Err(LeaseError::EndpointMismatch);
        }
        if lease.spec.expected_fingerprint != expected_fp {
            return Err(LeaseError::FingerprintMismatch);
        }
        Ok(lease)
    }

    pub fn mark_bound(&mut self, id: LeaseId, now_ms: u64) -> Result<(), LeaseError> {
        let generation = self.generation;
        let lease = self.leases.get_mut(&id).ok_or(LeaseError::Unknown)?;
        Self::ensure_usable(lease, generation, now_ms)?;
        lease.bound = true;
        Ok(())
    }

    pub fn begin_closing(&mut self, id: LeaseId, now_ms: u64) -> Result<(), LeaseError> {
        let lease = self.leases.get_mut(&id).ok_or(LeaseError::Unknown)?;
        if lease.generation != self.generation {
            return Err(LeaseError::GenerationMismatch);
        }
        match lease.state {
            LeaseState::Released => return Err(LeaseError::NotActive),
            LeaseState::Closing => return Ok(()),
            LeaseState::Active => {}
        }
        if lease
            .spec
            .expires_at_ms
            .is_some_and(|expires_at| now_ms >= expires_at)
        {
            return Err(LeaseError::Expired);
        }
        lease.state = LeaseState::Closing;
        Ok(())
    }

    /// Releases a lease. Repeated releases are idempotent and a late callback
    /// can only affect its own id, never a newer lease.
    pub fn release(&mut self, id: LeaseId) -> Result<(), LeaseError> {
        let lease = self.leases.get_mut(&id).ok_or(LeaseError::Unknown)?;
        lease.state = LeaseState::Released;
        Ok(())
    }

    /// Reclaims leases whose expiry time has been reached by moving them to
    /// [LeaseState::Released], freeing the single non-LAN slot. `register`
    /// itself deliberately does not clear expired leases; callers (server
    /// state / ingress) invoke this through [`super::server_state::NearbyServerState::purge`].
    /// Returns the number of leases that were reclaimed.
    pub fn purge_expired(&mut self, now_ms: u64) -> usize {
        let mut reclaimed = 0;
        for lease in self.leases.values_mut() {
            if matches!(lease.state, LeaseState::Active | LeaseState::Closing)
                && lease
                    .spec
                    .expires_at_ms
                    .is_some_and(|expires_at| now_ms >= expires_at)
            {
                lease.state = LeaseState::Released;
                reclaimed += 1;
            }
        }
        reclaimed
    }

    /// Invalidates every lease, increments the generation and returns it.
    pub fn invalidate_all(&mut self) -> u64 {
        self.generation = self.generation.wrapping_add(1);
        for lease in self.leases.values_mut() {
            lease.state = LeaseState::Released;
        }
        self.generation
    }

    pub fn get(&self, id: LeaseId) -> Option<&RouteLease> {
        self.leases.get(&id)
    }

    /// Returns the single Active non-LAN lease bound to `fp`, if any.
    pub fn active_for_fingerprint(&self, fp: &str) -> Option<&RouteLease> {
        self.leases.values().find(|lease| {
            lease.state == LeaseState::Active
                && lease.spec.kind != PathKind::Lan
                && lease.spec.expected_fingerprint == fp
        })
    }

    /// Returns the active non-LAN lease for `fp` only when its recorded local
    /// address set is non-empty and contains `local_ip`.
    pub fn active_for_fingerprint_on(&self, fp: &str, local_ip: IpAddr) -> Option<&RouteLease> {
        self.leases.values().find(|lease| {
            lease.state == LeaseState::Active
                && lease.spec.kind != PathKind::Lan
                && lease.spec.expected_fingerprint == fp
                && !lease.spec.local_addresses.is_empty()
                && lease.spec.local_addresses.contains(&local_ip)
        })
    }

    /// Returns all Active leases. Used by the plugin to exclude active
    /// temporary interfaces when freezing the LAN entrance set.
    pub fn all_active(&self) -> Vec<&RouteLease> {
        self.leases
            .values()
            .filter(|lease| lease.state == LeaseState::Active)
            .collect()
    }

    pub fn active_count(&self) -> usize {
        self.leases
            .values()
            .filter(|lease| lease.state == LeaseState::Active)
            .count()
    }

    /// Leases that are not Released (Active or Closing), including LAN leases.
    pub fn live_ids(&self) -> Vec<LeaseId> {
        self.leases
            .values()
            .filter(|lease| lease.state != LeaseState::Released)
            .map(|lease| lease.id)
            .collect()
    }

    fn effective_expiry(
        requested: Option<u64>,
        now_ms: u64,
        max_ttl_ms: Option<u64>,
    ) -> Option<u64> {
        match max_ttl_ms {
            Some(ttl) => {
                let cap = now_ms.saturating_add(ttl);
                Some(requested.map_or(cap, |expiry| expiry.min(cap)))
            }
            None => requested,
        }
    }

    fn ensure_usable(lease: &RouteLease, generation: u64, now_ms: u64) -> Result<(), LeaseError> {
        if lease.generation != generation {
            return Err(LeaseError::GenerationMismatch);
        }
        if lease.state != LeaseState::Active {
            return Err(LeaseError::NotActive);
        }
        if lease
            .spec
            .expires_at_ms
            .is_some_and(|expires_at| now_ms >= expires_at)
        {
            return Err(LeaseError::Expired);
        }
        Ok(())
    }

    fn generate_id(&self) -> LeaseId {
        loop {
            let mut bytes = [0u8; 8];
            rand::rng().fill_bytes(&mut bytes);
            let raw = u64::from_be_bytes(bytes);
            if raw != 0 && !self.leases.contains_key(&LeaseId(raw)) {
                return LeaseId(raw);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn attempt() -> AttemptId {
        AttemptId([3u8; 16])
    }

    fn spec(kind: PathKind) -> LeaseSpec {
        LeaseSpec {
            kind,
            attempt_id: attempt(),
            path_epoch: 0,
            local_role: ControlRole::Sender,
            expected_fingerprint: "AA".repeat(32),
            remote: RouteEndpoint::Tcp {
                host: "192.168.49.1".into(),
                port: 53318,
            },
            local: None,
            expires_at_ms: Some(1_000),
            network_ref: None,
            local_addresses: Vec::new(),
            interface_name: None,
        }
    }

    #[test]
    fn route_endpoint_serializes_camel_case_with_kind_tag() {
        let tcp = RouteEndpoint::Tcp {
            host: "192.168.1.5".into(),
            port: 53318,
        };
        assert_eq!(
            serde_json::to_string(&tcp).unwrap(),
            r#"{"kind":"tcp","host":"192.168.1.5","port":53318}"#
        );
        let managed = RouteEndpoint::Managed { stream_id: 7 };
        assert_eq!(
            serde_json::to_string(&managed).unwrap(),
            r#"{"kind":"managed","streamId":7}"#
        );
        assert_eq!(
            serde_json::from_str::<RouteEndpoint>(r#"{"kind":"tcp","host":"h","port":1}"#).unwrap(),
            RouteEndpoint::Tcp {
                host: "h".into(),
                port: 1
            }
        );
        assert_eq!(
            serde_json::from_str::<RouteEndpoint>(r#"{"kind":"managed","streamId":9}"#).unwrap(),
            RouteEndpoint::Managed { stream_id: 9 }
        );
        assert!(serde_json::from_str::<RouteEndpoint>(r#"{"kind":"udp"}"#).is_err());
    }

    #[test]
    fn register_sets_fields_and_unique_random_ids() {
        let mut registry = RouteLeaseRegistry::new();
        assert_eq!(registry.generation(), 0);
        let id_a = registry.register(spec(PathKind::Aware), 50).unwrap();
        let lease = registry.get(id_a).unwrap();
        assert_eq!(lease.id, id_a);
        assert_eq!(lease.generation, 0);
        assert_eq!(lease.state, LeaseState::Active);
        assert_eq!(lease.created_at_ms, 50);
        assert!(!lease.bound);
        assert_eq!(lease.spec.path_epoch, 0);
        assert_eq!(lease.spec.attempt_id, attempt());
        assert_ne!(id_a, LeaseId(0));

        registry.release(id_a).unwrap();
        let id_b = registry.register(spec(PathKind::Aware), 60).unwrap();
        assert_ne!(id_a, id_b);
    }

    #[test]
    fn non_lan_leases_are_mutually_exclusive_but_lan_is_not() {
        let mut registry = RouteLeaseRegistry::new();
        let first = registry.register(spec(PathKind::Aware), 0).unwrap();
        assert_eq!(
            registry.register(spec(PathKind::Direct), 0).unwrap_err(),
            LeaseError::Busy
        );
        // LAN leases never consume the temporary link slot.
        let lan = registry.register(spec(PathKind::Lan), 0).unwrap();
        assert!(registry.get(lan).is_some());
        assert_eq!(registry.active_count(), 2);

        // A Closing temporary lease still occupies the slot.
        registry.begin_closing(first, 10).unwrap();
        assert_eq!(
            registry.register(spec(PathKind::Direct), 10).unwrap_err(),
            LeaseError::Busy
        );
        registry.release(first).unwrap();
        let direct = registry.register(spec(PathKind::Direct), 20).unwrap();
        assert!(registry.get(direct).is_some());
    }

    #[test]
    fn lan_registration_is_never_busy() {
        let mut registry = RouteLeaseRegistry::new();
        registry.register(spec(PathKind::Lan), 0).unwrap();
        registry.register(spec(PathKind::Lan), 0).unwrap();
        registry.register(spec(PathKind::Aware), 0).unwrap();
        assert_eq!(registry.active_count(), 3);
    }

    #[test]
    fn check_outbound_validates_identity_endpoint_state_and_expiry() {
        let mut registry = RouteLeaseRegistry::new();
        let id = registry.register(spec(PathKind::Aware), 10).unwrap();
        let remote = spec(PathKind::Aware).remote;
        let fp = "AA".repeat(32);

        let lease = registry.check_outbound(id, &remote, &fp, 10).unwrap();
        assert_eq!(lease.id, id);
        assert_eq!(
            registry.check_outbound(id, &remote, &fp, 999).unwrap().id,
            id
        );

        let wrong_endpoint = RouteEndpoint::Tcp {
            host: "192.168.49.2".into(),
            port: 53318,
        };
        assert_eq!(
            registry.check_outbound(id, &wrong_endpoint, &fp, 10),
            Err(LeaseError::EndpointMismatch)
        );
        let wrong_port = RouteEndpoint::Tcp {
            host: "192.168.49.1".into(),
            port: 53319,
        };
        assert_eq!(
            registry.check_outbound(id, &wrong_port, &fp, 10),
            Err(LeaseError::EndpointMismatch)
        );
        assert_eq!(
            registry.check_outbound(id, &remote, &"BB".repeat(32), 10),
            Err(LeaseError::FingerprintMismatch)
        );
        assert_eq!(
            registry.check_outbound(id, &remote, &fp, 1_000),
            Err(LeaseError::Expired)
        );
        assert_eq!(
            registry.check_outbound(LeaseId(12345), &remote, &fp, 10),
            Err(LeaseError::Unknown)
        );

        // Managed endpoints compare exactly too.
        let mut managed_spec = spec(PathKind::Direct);
        managed_spec.remote = RouteEndpoint::Managed { stream_id: 5 };
        registry.release(id).unwrap();
        let managed_id = registry.register(managed_spec, 0).unwrap();
        assert!(registry
            .check_outbound(managed_id, &RouteEndpoint::Managed { stream_id: 5 }, &fp, 0)
            .is_ok());
        assert_eq!(
            registry.check_outbound(managed_id, &RouteEndpoint::Managed { stream_id: 6 }, &fp, 0),
            Err(LeaseError::EndpointMismatch)
        );
    }

    #[test]
    fn mark_bound_checks_expiry_and_sets_flag() {
        let mut registry = RouteLeaseRegistry::new();
        let id = registry.register(spec(PathKind::Direct), 0).unwrap();
        registry.mark_bound(id, 100).unwrap();
        assert!(registry.get(id).unwrap().bound);
        assert_eq!(registry.mark_bound(id, 1_000), Err(LeaseError::Expired));
        assert_eq!(
            registry.mark_bound(LeaseId(99), 0),
            Err(LeaseError::Unknown)
        );

        let no_expiry = LeaseSpec {
            expires_at_ms: None,
            ..spec(PathKind::Direct)
        };
        registry.release(id).unwrap();
        let id = registry.register(no_expiry, 0).unwrap();
        assert_eq!(
            registry.get(id).unwrap().spec.expires_at_ms,
            Some(DEFAULT_MAX_LEASE_TTL_MS)
        );
        registry
            .mark_bound(id, DEFAULT_MAX_LEASE_TTL_MS - 1)
            .unwrap();
        assert_eq!(
            registry.mark_bound(id, DEFAULT_MAX_LEASE_TTL_MS),
            Err(LeaseError::Expired)
        );
    }

    #[test]
    fn begin_closing_transitions_and_blocks_new_outbound_checks() {
        let mut registry = RouteLeaseRegistry::new();
        let id = registry.register(spec(PathKind::Aware), 0).unwrap();
        let remote = spec(PathKind::Aware).remote;
        let fp = "AA".repeat(32);

        registry.begin_closing(id, 10).unwrap();
        assert_eq!(registry.get(id).unwrap().state, LeaseState::Closing);
        assert_eq!(
            registry.check_outbound(id, &remote, &fp, 10),
            Err(LeaseError::NotActive)
        );
        assert_eq!(registry.mark_bound(id, 10), Err(LeaseError::NotActive));
        // begin_closing is idempotent while Closing.
        registry.begin_closing(id, 20).unwrap();

        registry.release(id).unwrap();
        assert_eq!(registry.get(id).unwrap().state, LeaseState::Released);
        // Repeated release is idempotent.
        registry.release(id).unwrap();
        assert_eq!(registry.begin_closing(id, 30), Err(LeaseError::NotActive));
        assert_eq!(registry.mark_bound(id, 30), Err(LeaseError::NotActive));

        let expired = registry.register(spec(PathKind::Aware), 0).unwrap();
        assert_eq!(
            registry.begin_closing(expired, 1_000),
            Err(LeaseError::Expired)
        );
        assert_eq!(registry.get(expired).unwrap().state, LeaseState::Active);
    }

    #[test]
    fn invalidate_all_bumps_generation_and_rejects_stale_operations() {
        let mut registry = RouteLeaseRegistry::new();
        let id = registry.register(spec(PathKind::Aware), 0).unwrap();
        assert_eq!(registry.generation(), 0);

        let generation = registry.invalidate_all();
        assert_eq!(generation, 1);
        assert_eq!(registry.generation(), 1);
        assert_eq!(registry.get(id).unwrap().state, LeaseState::Released);
        assert_eq!(registry.active_count(), 0);
        assert!(registry.active_for_fingerprint(&"AA".repeat(32)).is_none());

        let remote = spec(PathKind::Aware).remote;
        let fp = "AA".repeat(32);
        assert_eq!(
            registry.check_outbound(id, &remote, &fp, 0),
            Err(LeaseError::GenerationMismatch)
        );
        assert_eq!(
            registry.mark_bound(id, 0),
            Err(LeaseError::GenerationMismatch)
        );
        assert_eq!(
            registry.begin_closing(id, 0),
            Err(LeaseError::GenerationMismatch)
        );
        // A late release callback is harmless and idempotent.
        registry.release(id).unwrap();

        let fresh = registry.register(spec(PathKind::Aware), 5).unwrap();
        assert_eq!(registry.get(fresh).unwrap().generation, 1);
        assert!(registry.check_outbound(fresh, &remote, &fp, 5).is_ok());

        assert_eq!(registry.invalidate_all(), 2);
        assert_eq!(registry.get(fresh).unwrap().state, LeaseState::Released);
    }

    #[test]
    fn active_queries_only_return_active_non_lan_matching_leases() {
        let mut registry = RouteLeaseRegistry::new();
        let lan = registry.register(spec(PathKind::Lan), 0).unwrap();
        assert!(registry.active_for_fingerprint(&"AA".repeat(32)).is_none());
        assert_eq!(registry.active_count(), 1);

        let temp = registry.register(spec(PathKind::Direct), 0).unwrap();
        let temp_lease = registry.active_for_fingerprint(&"AA".repeat(32)).unwrap();
        assert_eq!(temp_lease.id, temp);
        assert_eq!(registry.active_count(), 2);
        assert!(registry.get(lan).is_some());

        registry.begin_closing(temp, 1).unwrap();
        assert!(registry.active_for_fingerprint(&"AA".repeat(32)).is_none());
        assert_eq!(registry.active_count(), 1);

        registry.release(temp).unwrap();
        assert!(registry.active_for_fingerprint(&"AA".repeat(32)).is_none());
        assert_eq!(registry.active_count(), 1);
    }

    #[test]
    fn active_for_fingerprint_on_requires_non_empty_local_address_match() {
        let mut registry = RouteLeaseRegistry::new();
        let local_ip: IpAddr = "192.168.49.1".parse().unwrap();
        let other_ip: IpAddr = "192.168.49.2".parse().unwrap();
        let fp = "AA".repeat(32);

        // Empty local_addresses never matches.
        let empty = registry.register(spec(PathKind::Direct), 0).unwrap();
        assert!(registry.active_for_fingerprint_on(&fp, local_ip).is_none());
        assert_eq!(registry.all_active().len(), 1);
        registry.release(empty).unwrap();

        let mut multi = spec(PathKind::Direct);
        multi.local_addresses = vec![local_ip, other_ip];
        let id = registry.register(multi, 0).unwrap();
        assert_eq!(
            registry
                .active_for_fingerprint_on(&fp, local_ip)
                .unwrap()
                .id,
            id
        );
        assert_eq!(
            registry
                .active_for_fingerprint_on(&fp, other_ip)
                .unwrap()
                .id,
            id
        );
        assert!(registry
            .active_for_fingerprint_on(&"BB".repeat(32), local_ip)
            .is_none());
        assert!(registry
            .active_for_fingerprint_on(&fp, "10.0.0.1".parse().unwrap())
            .is_none());

        // LAN leases never answer active_for_fingerprint_on.
        registry.release(id).unwrap();
        let mut lan = spec(PathKind::Lan);
        lan.local_addresses = vec![local_ip];
        registry.register(lan, 0).unwrap();
        assert!(registry.active_for_fingerprint_on(&fp, local_ip).is_none());
        assert_eq!(registry.all_active().len(), 1);
    }

    #[test]
    fn purge_expired_reclaims_slot_without_changing_register_semantics() {
        let mut registry = RouteLeaseRegistry::new();
        let first = registry.register(spec(PathKind::Direct), 0).unwrap();
        // Expired lease still occupies the slot until purge (register never
        // clears it on its own).
        assert_eq!(
            registry.register(spec(PathKind::Aware), 1_000).unwrap_err(),
            LeaseError::Busy
        );
        assert_eq!(registry.purge_expired(999), 0);
        assert_eq!(registry.active_count(), 1);
        assert_eq!(registry.purge_expired(1_000), 1);
        assert_eq!(registry.get(first).unwrap().state, LeaseState::Released);
        assert_eq!(registry.active_count(), 0);
        let next = registry.register(spec(PathKind::Aware), 1_000).unwrap();
        assert!(registry.get(next).is_some());

        // A Closing lease with no requested expiry still receives the default
        // maximum TTL and is reclaimed once that deadline passes.
        let mut no_expiry = spec(PathKind::Direct);
        no_expiry.expires_at_ms = None;
        registry.release(next).unwrap();
        let id = registry.register(no_expiry, 0).unwrap();
        registry.begin_closing(id, 10).unwrap();
        assert_eq!(registry.purge_expired(DEFAULT_MAX_LEASE_TTL_MS - 1), 0);
        assert_eq!(registry.get(id).unwrap().state, LeaseState::Closing);
        assert_eq!(registry.purge_expired(DEFAULT_MAX_LEASE_TTL_MS), 1);
        assert_eq!(registry.get(id).unwrap().state, LeaseState::Released);
    }

    #[test]
    fn default_max_ttl_clamps_missing_and_long_expiry_and_is_configurable() {
        let mut registry = RouteLeaseRegistry::new();
        assert_eq!(registry.max_ttl_ms(), Some(DEFAULT_MAX_LEASE_TTL_MS));

        let mut missing_spec = spec(PathKind::Aware);
        missing_spec.expires_at_ms = None;
        let missing = registry.register(missing_spec, 1_000).unwrap();
        assert_eq!(
            registry.get(missing).unwrap().spec.expires_at_ms,
            Some(1_000 + DEFAULT_MAX_LEASE_TTL_MS)
        );
        registry.release(missing).unwrap();

        let mut long = spec(PathKind::Aware);
        long.expires_at_ms = Some(10 * DEFAULT_MAX_LEASE_TTL_MS);
        let clamped = registry.register(long, 2_000).unwrap();
        assert_eq!(
            registry.get(clamped).unwrap().spec.expires_at_ms,
            Some(2_000 + DEFAULT_MAX_LEASE_TTL_MS)
        );
        registry.release(clamped).unwrap();

        let mut short = spec(PathKind::Aware);
        short.expires_at_ms = Some(2_500);
        let kept = registry.register(short, 2_000).unwrap();
        assert_eq!(
            registry.get(kept).unwrap().spec.expires_at_ms,
            Some(2_500)
        );
        registry.release(kept).unwrap();

        // Configurable clamp.
        registry.set_max_ttl_ms(Some(5_000));
        let mut unbounded = spec(PathKind::Aware);
        unbounded.expires_at_ms = None;
        let configured = registry.register(unbounded, 1_000).unwrap();
        assert_eq!(
            registry.get(configured).unwrap().spec.expires_at_ms,
            Some(6_000)
        );
        registry.release(configured).unwrap();

        // Disabling the clamp preserves the legacy unbounded behaviour.
        registry.set_max_ttl_ms(None);
        let mut unbounded = spec(PathKind::Aware);
        unbounded.expires_at_ms = None;
        let legacy = registry.register(unbounded, 1_000).unwrap();
        assert_eq!(registry.get(legacy).unwrap().spec.expires_at_ms, None);
        registry.mark_bound(legacy, u64::MAX).unwrap();
    }

    #[test]
    fn renew_extends_an_active_lease_and_rejects_released_or_expired_leases() {
        let mut registry = RouteLeaseRegistry::new();
        registry.set_max_ttl_ms(Some(1_000));
        let mut lease_spec = spec(PathKind::Direct);
        lease_spec.expires_at_ms = None;
        let id = registry.register(lease_spec, 100).unwrap();
        assert_eq!(registry.get(id).unwrap().spec.expires_at_ms, Some(1_100));

        assert_eq!(registry.renew(id, 600).unwrap(), Some(1_600));
        assert_eq!(registry.get(id).unwrap().spec.expires_at_ms, Some(1_600));
        assert!(registry
            .check_outbound(id, &spec(PathKind::Direct).remote, &"AA".repeat(32), 1_599)
            .is_ok());

        // At the renewed deadline the lease is expired and cannot be renewed.
        assert_eq!(registry.renew(id, 1_600), Err(LeaseError::Expired));
        registry.release(id).unwrap();
        assert_eq!(registry.renew(id, 700), Err(LeaseError::NotActive));
        assert_eq!(registry.renew(LeaseId(999), 700), Err(LeaseError::Unknown));

        // Renewal without a configured maximum TTL keeps the existing expiry.
        registry.set_max_ttl_ms(None);
        let mut explicit = spec(PathKind::Direct);
        explicit.expires_at_ms = Some(5_000);
        let id = registry.register(explicit, 100).unwrap();
        assert_eq!(registry.renew(id, 200).unwrap(), Some(5_000));
    }
}
