//! Process-wide runtime for nearby discovery/control/direct transfers.
//!
//! The Flutter main isolate talks to this runtime through `api::nearby`. The
//! runtime keeps the device identity, the shared [`NearbyServerState`] handed
//! to the core HTTP server, generation tracking, byte-fed control sessions and
//! direct upload tasks. No secret material is ever logged or returned in
//! error strings.

pub(crate) mod addr;
pub(crate) mod control;
pub(crate) mod direct;
pub(crate) mod managed;

use crate::api::nearby::{NearbyEndpointSpec, NearbyEngineEvent, NearbyLeaseSpec};
use crate::frb_generated::StreamSink;
use base64::Engine as _;
use localsend::crypto::cert::fingerprint_from_cert_der;
use localsend::nearby::admission::LanBinding;
use localsend::nearby::bind::{BindExpectation, BoundLink};
use localsend::nearby::grant::{GrantKey, Ticket, GRANT_IDEMPOTENCY_TTL_MS};
use localsend::nearby::lease::LeaseState;
use localsend::nearby::lease::{LeaseError, LeaseId, LeaseSpec, RouteEndpoint, RouteLease};
use localsend::nearby::server_state::{NearbyServerState, now_ms};
use localsend::nearby::wire::{AttemptId, ControlRole, PathKind};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, Weak};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// Fixed-size identity shared with the HTTP server and nearby TLS sessions.
#[derive(Clone)]
pub(crate) struct Identity {
    pub(crate) private_key: String,
    pub(crate) cert: String,
}

/// Per-subscriber capacity for normal (non-terminal) control/event messages.
/// A slow consumer causes control sessions to be closed with backpressure
/// instead of growing memory without bound.
const SUBSCRIBER_NORMAL_CAPACITY: usize = 256;
/// Reserved slots that guarantee terminal events (closed/finished/failed) are
/// delivered even when the normal queue is full.
const SUBSCRIBER_TERMINAL_RESERVE: usize = 64;
const SUBSCRIBER_HARD_CAPACITY: usize = SUBSCRIBER_NORMAL_CAPACITY + SUBSCRIBER_TERMINAL_RESERVE;
const MAX_PENDING_PROGRESS: usize = 128;
/// Lifetime of attempt ids tracked for reset cleanup. Covers the ticket TTL
/// plus the grant/bind idempotency window after the last expectation/grant was
/// issued; live leases keep their attempt tracked regardless.
const TRACKED_ATTEMPT_TTL_MS: u64 = GRANT_IDEMPOTENCY_TTL_MS;

struct SubscriberState {
    queue: VecDeque<NearbyEngineEvent>,
    pending_progress: BTreeMap<i64, f64>,
    terminal_count: usize,
}

struct EventSubscriber {
    state: Mutex<SubscriberState>,
    notify: Notify,
}

pub(crate) struct EventSubscription {
    subscriber: Arc<EventSubscriber>,
}

fn is_terminal_event(event: &NearbyEngineEvent) -> bool {
    matches!(
        event,
        NearbyEngineEvent::Bound { .. }
            | NearbyEngineEvent::ControlClosed { .. }
            | NearbyEngineEvent::ControlOutboundWritten { .. }
            | NearbyEngineEvent::DirectUploadFinished { .. }
            | NearbyEngineEvent::DirectUploadFailed { .. }
    )
}

fn control_id_of_event(event: &NearbyEngineEvent) -> Option<&str> {
    match event {
        NearbyEngineEvent::ControlOutbound { control_id, .. }
        | NearbyEngineEvent::ControlHandshake { control_id, .. }
        | NearbyEngineEvent::ControlMessage { control_id, .. } => Some(control_id),
        _ => None,
    }
}

fn normal_len(state: &SubscriberState) -> usize {
    state.queue.len().saturating_sub(state.terminal_count)
}

/// Inserts or updates one progress event. Existing queued entries for the same
/// task are merged in place; when the normal queue is full the latest value is
/// kept in the bounded pending map until the consumer drains capacity.
fn push_progress(state: &mut SubscriberState, task_id: i64, fraction: f64) -> bool {
    if let Some(pending) = state.pending_progress.get_mut(&task_id) {
        *pending = fraction;
        return false;
    }
    for event in state.queue.iter_mut() {
        if let NearbyEngineEvent::DirectUploadProgress {
            task_id: queued_task,
            fraction: queued_fraction,
        } = event
            && *queued_task == task_id
        {
            *queued_fraction = fraction;
            return true;
        }
    }
    if normal_len(state) < SUBSCRIBER_NORMAL_CAPACITY {
        state
            .queue
            .push_back(NearbyEngineEvent::DirectUploadProgress { task_id, fraction });
        return true;
    }
    if state.pending_progress.len() >= MAX_PENDING_PROGRESS
        && !state.pending_progress.contains_key(&task_id)
    {
        state.pending_progress.pop_first();
    }
    state.pending_progress.insert(task_id, fraction);
    false
}

fn flush_pending_progress(state: &mut SubscriberState, limit: usize) {
    let mut moved = 0;
    while moved < limit && normal_len(state) < SUBSCRIBER_NORMAL_CAPACITY {
        let Some((task_id, fraction)) = state.pending_progress.pop_first() else {
            break;
        };
        state
            .queue
            .push_back(NearbyEngineEvent::DirectUploadProgress { task_id, fraction });
        moved += 1;
    }
}

fn make_room_for_terminal(state: &mut SubscriberState, close_ids: &mut Vec<String>) {
    while state.queue.len() >= SUBSCRIBER_HARD_CAPACITY {
        let Some(evicted) = state.queue.pop_front() else {
            break;
        };
        if is_terminal_event(&evicted) {
            state.terminal_count = state.terminal_count.saturating_sub(1);
        } else if let Some(control_id) = control_id_of_event(&evicted) {
            let control_id = control_id.to_string();
            state.queue.retain(|queued| {
                control_id_of_event(queued).is_none_or(|queued_id| queued_id != control_id)
            });
            // Removing additional events for the same control can also drop
            // terminal events; recompute the terminal count conservatively.
            state.terminal_count = state
                .queue
                .iter()
                .filter(|queued| is_terminal_event(queued))
                .count();
            close_ids.push(control_id);
        }
    }
}

impl EventSubscription {
    pub(crate) async fn recv(&mut self) -> Option<NearbyEngineEvent> {
        loop {
            {
                let mut state = lock(&self.subscriber.state);
                if state.queue.is_empty() && !state.pending_progress.is_empty() {
                    flush_pending_progress(&mut state, MAX_PENDING_PROGRESS);
                }
                if let Some(event) = state.queue.pop_front() {
                    if is_terminal_event(&event) {
                        state.terminal_count = state.terminal_count.saturating_sub(1);
                    }
                    flush_pending_progress(&mut state, 8);
                    return Some(event);
                }
            }
            self.subscriber.notify.notified().await;
        }
    }
}

/// Bounded fan-out bus for runtime events. Events are discarded while no
/// listener is attached. Control events that cannot be queued identify their
/// control session so the engine can close it with `backpressure`; terminal
/// events use a reserved capacity and are never silently dropped.
pub(crate) struct EventBus {
    subscribers: Mutex<Vec<Weak<EventSubscriber>>>,
}

impl EventBus {
    fn new() -> Self {
        Self {
            subscribers: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn subscribe(&self) -> EventSubscription {
        let subscriber = Arc::new(EventSubscriber {
            state: Mutex::new(SubscriberState {
                queue: VecDeque::new(),
                pending_progress: BTreeMap::new(),
                terminal_count: 0,
            }),
            notify: Notify::new(),
        });
        lock(&self.subscribers).push(Arc::downgrade(&subscriber));
        EventSubscription { subscriber }
    }

    /// Returns control session ids that must be closed due to backpressure.
    pub(crate) fn emit(&self, event: NearbyEngineEvent) -> Vec<String> {
        let mut close_ids = Vec::new();
        let mut subscribers = lock(&self.subscribers);
        subscribers.retain(|weak| {
            let Some(subscriber) = weak.upgrade() else {
                return false;
            };
            let mut state = lock(&subscriber.state);
            let notify = match &event {
                NearbyEngineEvent::ControlOutbound { control_id, .. }
                | NearbyEngineEvent::ControlHandshake { control_id, .. }
                | NearbyEngineEvent::ControlMessage { control_id, .. } => {
                    if normal_len(&state) >= SUBSCRIBER_NORMAL_CAPACITY {
                        close_ids.push(control_id.clone());
                        false
                    } else {
                        state.queue.push_back(event.clone());
                        true
                    }
                }
                NearbyEngineEvent::DirectUploadProgress { task_id, fraction } => {
                    push_progress(&mut state, *task_id, *fraction)
                }
                _ if is_terminal_event(&event) => {
                    let task_id = match &event {
                        NearbyEngineEvent::DirectUploadFinished { task_id }
                        | NearbyEngineEvent::DirectUploadFailed { task_id, .. } => Some(*task_id),
                        _ => None,
                    };
                    if let Some(task_id) = task_id
                        && let Some(fraction) = state.pending_progress.remove(&task_id)
                        && normal_len(&state) < SUBSCRIBER_NORMAL_CAPACITY
                    {
                        state
                            .queue
                            .push_back(NearbyEngineEvent::DirectUploadProgress {
                                task_id,
                                fraction,
                            });
                    }
                    make_room_for_terminal(&mut state, &mut close_ids);
                    state.queue.push_back(event.clone());
                    state.terminal_count += 1;
                    true
                }
                _ => {
                    if normal_len(&state) >= SUBSCRIBER_NORMAL_CAPACITY {
                        false
                    } else {
                        state.queue.push_back(event.clone());
                        true
                    }
                }
            };
            drop(state);
            if notify {
                subscriber.notify.notify_one();
            }
            true
        });
        close_ids
    }
}

/// Extra lease metadata kept outside the protocol crate's `LeaseSpec`.
#[derive(Clone)]
pub(crate) struct LeaseMeta {
    pub(crate) engine_generation: u64,
    pub(crate) attempt_id: AttemptId,
    pub(crate) kind: PathKind,
    pub(crate) remote: RouteEndpoint,
    pub(crate) local_addresses: Vec<String>,
    pub(crate) interface_name: Option<String>,
    pub(crate) managed_stream_id: Option<u64>,
    /// Effective lease expiry (mirrors the core lease, including the default
    /// maximum TTL clamp). Used to prune metadata even without a release call.
    pub(crate) expires_at_ms: Option<u64>,
}

#[derive(Default)]
struct AuxState {
    lease_meta: HashMap<u64, LeaseMeta>,
    /// Attempt id -> cleanup retention deadline (Unix ms).
    tracked_attempts: HashMap<AttemptId, u64>,
    /// Issued ticket + retention deadline for reset-time revocation.
    issued_tickets: Vec<(Ticket, u64)>,
    entrance_generation: Option<u64>,
    entrance_excluded_ips: HashSet<IpAddr>,
}

#[derive(Clone)]
pub(crate) struct DirectTask {
    pub(crate) lease_id: u64,
    pub(crate) cancel: CancellationToken,
}

pub(crate) struct NearbyEngine {
    identity: Mutex<Option<Identity>>,
    pub(crate) state: Arc<Mutex<NearbyServerState>>,
    generation: AtomicU64,
    lifecycle: Mutex<()>,
    pub(crate) events: EventBus,
    pub(crate) controls: Mutex<HashMap<String, control::ControlHandle>>,
    pub(crate) direct_tasks: Mutex<HashMap<i64, DirectTask>>,
    /// Control seqs confirmed as written to their native carrier by Dart.
    /// Kept after control close so a late idempotent confirmation succeeds.
    written_receipts: Mutex<HashMap<String, BTreeSet<u32>>>,
    aux: Mutex<AuxState>,
    listening: AtomicBool,
    owns_managed_streams: AtomicBool,
}

static ENGINE: OnceLock<Arc<NearbyEngine>> = OnceLock::new();

pub(crate) fn global() -> &'static Arc<NearbyEngine> {
    ENGINE.get_or_init(|| {
        let engine = Arc::new(NearbyEngine::new());
        engine.owns_managed_streams.store(true, Ordering::SeqCst);
        attach_bound_observer(&engine);
        engine
    })
}

/// Routes fresh [`BoundLink`] notifications from the core bind handler into
/// the runtime's unified ordered [`EventBus`]. Subscribers therefore receive
/// `Bound` in the same per-subscriber queue and order as every other runtime
/// event, with the terminal reserve preventing drops on slow consumers.
pub(crate) fn attach_bound_observer(engine: &Arc<NearbyEngine>) {
    let weak = Arc::downgrade(engine);
    lock(&engine.state).set_bound_observer(Arc::new(move |link: &BoundLink| {
        if let Some(engine) = weak.upgrade() {
            engine.emit_bound(link.clone());
        }
    }));
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl NearbyEngine {
    pub(crate) fn new() -> Self {
        Self {
            identity: Mutex::new(None),
            state: Arc::new(Mutex::new(NearbyServerState::new())),
            generation: AtomicU64::new(0),
            lifecycle: Mutex::new(()),
            events: EventBus::new(),
            controls: Mutex::new(HashMap::new()),
            direct_tasks: Mutex::new(HashMap::new()),
            written_receipts: Mutex::new(HashMap::new()),
            aux: Mutex::new(AuxState::default()),
            listening: AtomicBool::new(false),
            owns_managed_streams: AtomicBool::new(false),
        }
    }

    pub(crate) fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }

    pub(crate) fn identity(&self) -> Result<Identity, String> {
        lock(&self.identity)
            .clone()
            .ok_or_else(|| "not_configured".to_string())
    }

    pub(crate) fn lifecycle_guard(&self) -> MutexGuard<'_, ()> {
        lock(&self.lifecycle)
    }

    /// Reclaims expired core state (leases, grants, bind history and the bound
    /// link whose lease is no longer usable) and then drops plugin metadata
    /// that no longer belongs to a live lease or whose retention TTL elapsed.
    /// This keeps `lease_meta`, `tracked_attempts` and `issued_tickets` bounded
    /// and ensures stale lease IPs/interfaces cannot pollute a later frozen LAN
    /// entrance set.
    pub(crate) fn prune_aux(&self, now_ms: u64) {
        let live_leases: HashSet<LeaseId> = {
            let mut state = lock(&self.state);
            state.purge(now_ms);
            state.leases.live_ids().into_iter().collect()
        };
        let mut aux = lock(&self.aux);
        aux.lease_meta.retain(|lease_id, meta| {
            live_leases.contains(&LeaseId(*lease_id))
                && meta.expires_at_ms.is_none_or(|expires| now_ms < expires)
        });
        let live_attempts: HashSet<AttemptId> =
            aux.lease_meta.values().map(|meta| meta.attempt_id).collect();
        aux.tracked_attempts
            .retain(|attempt, expires| now_ms < *expires || live_attempts.contains(attempt));
        aux.issued_tickets.retain(|(_, expires)| now_ms < *expires);
    }

    pub(crate) fn configure(
        &self,
        private_key: String,
        cert: String,
        certificate_hash: String,
    ) -> Result<(), String> {
        let prepared = (|| -> Result<(String, String, String), String> {
            let fingerprint = normalize_fingerprint(&certificate_hash)?;
            if private_key.trim().is_empty() || !private_key.contains("PRIVATE KEY-----") {
                return Err("invalid_private_key".to_string());
            }
            let der = certificate_der_from_pem(&cert)?;
            let actual = fingerprint_from_cert_der(&der);
            if actual != fingerprint {
                return Err("certificate_fingerprint_mismatch".to_string());
            }
            if localsend::crypto::cert::verify_cert_from_pem(cert.clone(), None).is_err() {
                return Err("invalid_certificate".to_string());
            }
            Ok((fingerprint, private_key, cert))
        })();
        let (fingerprint, private_key, cert) = match prepared {
            Ok(prepared) => prepared,
            Err(error) => {
                // A failed configuration must not leave the HTTP server
                // believing nearby entrances are still configured.
                let _lifecycle = self.lifecycle_guard();
                self.clear_configured_fingerprint();
                return Err(error);
            }
        };

        let _lifecycle = self.lifecycle_guard();
        self.reset_runtime_state_locked(true);
        *lock(&self.identity) = Some(Identity { private_key, cert });
        lock(&self.state).set_configured_fingerprint(fingerprint);
        Ok(())
    }

    fn clear_configured_fingerprint(&self) {
        lock(&self.state).clear_configured_fingerprint();
    }

    pub(crate) fn reset(&self) -> Result<(), String> {
        let _lifecycle = self.lifecycle_guard();
        self.reset_runtime_state_locked(true);
        Ok(())
    }

    pub(crate) fn on_server_stopped(&self) {
        let _lifecycle = self.lifecycle_guard();
        self.reset_runtime_state_locked(false);
    }

    /// Invalidates all leases, control sessions, direct tasks and grants while
    /// preserving the configured identity. Returns the new engine generation.
    fn reset_runtime_state_locked(&self, clear_identity: bool) -> u64 {
        let new_generation = self
            .generation
            .fetch_add(1, Ordering::SeqCst)
            .wrapping_add(1);

        let controls: Vec<control::ControlHandle> = {
            let mut controls = lock(&self.controls);
            controls.drain().map(|(_, handle)| handle).collect()
        };
        for handle in controls {
            handle.cancel.cancel();
            handle.feed.close();
        }

        let tasks: Vec<DirectTask> = {
            let mut tasks = lock(&self.direct_tasks);
            tasks.drain().map(|(_, task)| task).collect()
        };
        for task in tasks {
            task.cancel.cancel();
        }

        let (metas, attempts, tickets) = {
            let mut aux = lock(&self.aux);
            (
                std::mem::take(&mut aux.lease_meta),
                std::mem::take(&mut aux.tracked_attempts)
                    .into_keys()
                    .collect::<Vec<_>>(),
                std::mem::take(&mut aux.issued_tickets),
            )
        };
        {
            let mut aux = lock(&self.aux);
            aux.entrance_generation = None;
            aux.entrance_excluded_ips.clear();
        }

        {
            let mut state = lock(&self.state);
            let live_leases: Vec<LeaseId> = state
                .leases
                .live_ids()
                .into_iter()
                .filter(|id| {
                    state
                        .leases
                        .get(*id)
                        .is_some_and(|lease| lease.state != LeaseState::Released)
                })
                .collect();
            state.leases.invalidate_all();
            state.clear_configured_fingerprint();
            for attempt in attempts {
                state.bind.release_attempt(attempt);
            }
            for meta in metas.values() {
                state.bind.release_attempt(meta.attempt_id);
            }
            for (ticket, _) in tickets {
                state.grants.revoke(&ticket);
            }
            // A full runtime reset also revokes grants, so replay history and
            // expectations must not survive either.
            state.bind.clear();
            if state.entrance.is_restricted() {
                let generation = state.entrance.generation();
                state.entrance.end(generation);
            }
            let now = now_ms();
            state.purge(now);
            if let Some(observer) = state.lease_cancel_observer() {
                for lease_id in live_leases {
                    observer(lease_id);
                }
            }
        }
        lock(&self.written_receipts).clear();
        if self.owns_managed_streams.load(Ordering::SeqCst) {
            managed::clear_managed_streams();
        }

        if clear_identity {
            *lock(&self.identity) = None;
        }
        new_generation
    }

    pub(crate) fn entrance_begin(&self, excluded_ips: Option<Vec<String>>) -> Result<u64, String> {
        // Drop expired leases/metadata first so stale temporary interfaces or
        // addresses are never excluded from (or frozen into) the LAN set.
        self.prune_aux(now_ms());
        {
            let state = lock(&self.state);
            if state.entrance.is_restricted() {
                return Ok(state.entrance.generation());
            }
        }
        let mut excluded: HashSet<IpAddr> = HashSet::new();
        if let Some(list) = excluded_ips {
            for raw in list {
                let parsed = addr::parse_address(&raw, None)
                    .map_err(|_| "invalid_excluded_ip".to_string())?;
                excluded.insert(parsed.ip);
            }
        }
        let interfaces =
            if_addrs::get_if_addrs().map_err(|_| "interface_enumeration_failed".to_string())?;
        if !interfaces.iter().any(|interface| !interface.is_loopback()) {
            return Err("no_lan_interfaces".to_string());
        }
        // Temporary/P2P interfaces and active or closing non-LAN lease
        // addresses must never be frozen into the LAN set.
        let mut lease_interfaces: HashSet<String> = HashSet::new();
        let mut lease_ips: HashSet<IpAddr> = HashSet::new();
        {
            let aux = lock(&self.aux);
            for meta in aux.lease_meta.values() {
                if meta.kind == PathKind::Lan {
                    continue;
                }
                if let Some(name) = &meta.interface_name {
                    lease_interfaces.insert(name.to_ascii_lowercase());
                }
                for raw in &meta.local_addresses {
                    if let Ok(parsed) = addr::parse_address(raw, None) {
                        lease_ips.insert(parsed.ip);
                    }
                }
            }
        }
        {
            let state = lock(&self.state);
            if state.entrance.is_restricted() {
                return Ok(state.entrance.generation());
            }
            for lease in state.leases.all_active() {
                if lease.spec.kind == PathKind::Lan {
                    continue;
                }
                if let Some(name) = &lease.spec.interface_name {
                    lease_interfaces.insert(name.to_ascii_lowercase());
                }
                lease_ips.extend(lease.spec.local_addresses.iter().copied());
            }
        }

        let mut excluded_all = excluded;
        excluded_all.extend(lease_ips.iter().copied());
        // Freeze each original LAN address together with its interface
        // ownership facts. Interfaces without a known index/prefix (or
        // point-to-point VPN/tunnel interfaces) are never frozen: admission is
        // fail-closed for them while restricted.
        let mut frozen: Vec<LanBinding> = Vec::new();
        for interface in &interfaces {
            if interface.is_loopback() || interface.is_p2p() {
                continue;
            }
            let ip = interface.ip();
            if excluded_all.contains(&ip) {
                continue;
            }
            if lease_interfaces.contains(&interface.name.to_ascii_lowercase()) {
                continue;
            }
            let prefix_len = match &interface.addr {
                if_addrs::IfAddr::V4(addr) => Some(addr.prefixlen),
                if_addrs::IfAddr::V6(addr) => Some(addr.prefixlen),
            };
            let (Some(ifindex), Some(prefix_len)) = (interface.index, prefix_len) else {
                continue;
            };
            let binding = LanBinding::from_address(ip, Some(ifindex), Some(prefix_len));
            if !frozen.contains(&binding) {
                frozen.push(binding);
            }
        }

        let mut state = lock(&self.state);
        if state.entrance.is_restricted() {
            return Ok(state.entrance.generation());
        }
        let generation = state.begin_entrance_restriction_owned(frozen);
        drop(state);
        let mut aux = lock(&self.aux);
        aux.entrance_generation = Some(generation);
        aux.entrance_excluded_ips = excluded_all;
        Ok(generation)
    }

    pub(crate) fn entrance_end(&self, generation: u64) -> bool {
        // Purge expired leases/bind records before checking whether the
        // entrance is still occupied, so a timeout releases the restriction
        // without waiting for another temporary request.
        self.prune_aux(now_ms());
        let lease_ids: Vec<u64> = lock(&self.aux).lease_meta.keys().copied().collect();
        let mut state = lock(&self.state);
        if !state.entrance.is_restricted() || state.entrance.generation() != generation {
            return false;
        }
        if state.bind.current().is_some() {
            return false;
        }
        if state
            .leases
            .all_active()
            .iter()
            .any(|lease| lease.spec.kind != PathKind::Lan)
        {
            return false;
        }
        let closing_non_lan = lease_ids.iter().any(|lease_id| {
            state.leases.get(LeaseId(*lease_id)).is_some_and(|lease| {
                lease.spec.kind != PathKind::Lan
                    && matches!(lease.state, LeaseState::Active | LeaseState::Closing)
            })
        });
        if closing_non_lan {
            return false;
        }
        let ended = state.end_entrance_restriction(generation);
        drop(state);
        if ended {
            let mut aux = lock(&self.aux);
            aux.entrance_generation = None;
            aux.entrance_excluded_ips.clear();
        }
        ended
    }

    pub(crate) fn activate_lease(&self, spec: NearbyLeaseSpec) -> Result<String, String> {
        let kind = parse_path_kind(&spec.kind)?;
        let attempt_id =
            AttemptId::from_base64url(&spec.attempt_id).map_err(|_| "invalid_attempt_id")?;
        let local_role = parse_control_role(&spec.local_role)?;
        let expected_fingerprint = normalize_fingerprint(&spec.expected_fingerprint)?;
        let remote = convert_endpoint(&spec.remote, true)?;
        let local = spec
            .local
            .as_ref()
            .map(|endpoint| convert_endpoint(endpoint, false))
            .transpose()?;
        let expires_at_ms = match spec.expires_at_ms {
            Some(value) if value < 0 => return Err("invalid_expiry".to_string()),
            Some(value) => Some(value as u64),
            None => None,
        };
        let network_ref = spec
            .network_ref
            .as_deref()
            .map(parse_u64_decimal)
            .transpose()?;
        let managed_stream_id = match &remote {
            RouteEndpoint::Managed { stream_id } => Some(*stream_id),
            RouteEndpoint::Tcp { .. } => None,
        };
        let raw_local_addresses = spec
            .local_addresses
            .unwrap_or_default()
            .into_iter()
            .map(|address| address.trim().to_string())
            .filter(|address| !address.is_empty())
            .collect::<Vec<_>>();
        let mut core_local_addresses = Vec::new();
        let mut seen_local = HashSet::new();
        for raw in &raw_local_addresses {
            let parsed =
                addr::parse_address(raw, None).map_err(|_| "invalid_local_address".to_string())?;
            if seen_local.insert(parsed.ip) {
                core_local_addresses.push(parsed.ip);
            }
        }
        let interface_name = spec
            .interface_name
            .map(|name| name.trim().to_string())
            .filter(|name| !name.is_empty());

        let _lifecycle = self.lifecycle_guard();
        let engine_generation = self.generation();
        let now = now_ms();
        let (lease_id, effective_expires_at_ms) = {
            let mut state = lock(&self.state);
            if kind != PathKind::Lan && !state.entrance.is_restricted() {
                return Err("entrance_not_restricted".to_string());
            }
            state.purge(now);
            let lease_spec = LeaseSpec {
                kind,
                attempt_id,
                path_epoch: spec.path_epoch,
                local_role,
                expected_fingerprint,
                remote: remote.clone(),
                local,
                expires_at_ms,
                network_ref,
                local_addresses: core_local_addresses,
                interface_name: interface_name.clone(),
            };
            let lease_id = state
                .leases
                .register(lease_spec, now)
                .map_err(lease_error_code)?;
            let effective_expires_at_ms = state
                .leases
                .get(lease_id)
                .and_then(|lease| lease.spec.expires_at_ms);
            (lease_id, effective_expires_at_ms)
        };

        let mut aux = lock(&self.aux);
        aux.lease_meta.insert(
            lease_id.0,
            LeaseMeta {
                engine_generation,
                attempt_id,
                kind,
                remote,
                local_addresses: raw_local_addresses,
                interface_name,
                managed_stream_id,
                expires_at_ms: effective_expires_at_ms,
            },
        );
        aux.tracked_attempts
            .insert(attempt_id, now.saturating_add(TRACKED_ATTEMPT_TTL_MS));
        Ok(lease_id.0.to_string())
    }

    /// Renews a lease, sliding its expiry to `now + max_lease_ttl` when a
    /// maximum TTL is configured, and mirrors the new expiry into `LeaseMeta`.
    pub(crate) fn renew_lease(&self, lease_id: u64) -> Result<Option<u64>, String> {
        let _lifecycle = self.lifecycle_guard();
        let now = now_ms();
        let new_expiry = {
            let mut state = lock(&self.state);
            state.purge(now);
            state
                .leases
                .renew(LeaseId(lease_id), now)
                .map_err(lease_error_code)?
        };
        if let Some(meta) = lock(&self.aux).lease_meta.get_mut(&lease_id) {
            meta.expires_at_ms = new_expiry;
        }
        Ok(new_expiry)
    }

    /// Configures the core maximum lease TTL clamp (`None` disables it).
    pub(crate) fn set_max_lease_ttl_ms(&self, max_ttl_ms: Option<u64>) {
        lock(&self.state)
            .leases
            .set_max_ttl_ms(max_ttl_ms);
    }

    pub(crate) fn mark_bound(&self, lease_id: u64) -> Result<(), String> {
        let mut state = lock(&self.state);
        state
            .leases
            .mark_bound(LeaseId(lease_id), now_ms())
            .map_err(lease_error_code)
    }

    pub(crate) fn begin_closing_lease(&self, lease_id: u64) -> Result<(), String> {
        let observer = {
            let mut state = lock(&self.state);
            state
                .leases
                .begin_closing(LeaseId(lease_id), now_ms())
                .map_err(lease_error_code)?;
            state.lease_cancel_observer()
        };
        // Closing ends the data session bound to this lease: cancel the
        // corresponding v2 session so the sender stops and SessionEnd fires.
        if let Some(observer) = observer {
            observer(LeaseId(lease_id));
        }
        Ok(())
    }

    pub(crate) fn release_lease(&self, lease_id: u64) -> Result<(), String> {
        let _lifecycle = self.lifecycle_guard();
        {
            let mut aux = lock(&self.aux);
            let meta = aux.lease_meta.remove(&lease_id);
            if let Some(meta) = &meta {
                let still_referenced = aux
                    .lease_meta
                    .values()
                    .any(|other| other.attempt_id == meta.attempt_id);
                if !still_referenced {
                    aux.tracked_attempts.remove(&meta.attempt_id);
                }
            }
        }

        let observer = {
            let mut state = lock(&self.state);
            let result = state
                .leases
                .release(LeaseId(lease_id))
                .map_err(lease_error_code);
            if result.is_err() {
                return result.map(|_| ());
            }
            // Release is scoped to this lease only. Clearing by attempt here
            // could drop the binding of a newer path epoch of the same attempt
            // when a late release for the previous path arrives.
            state.bind.release(LeaseId(lease_id));
            state.lease_cancel_observer()
        };
        if let Some(observer) = observer {
            observer(LeaseId(lease_id));
        }

        let tokens: Vec<CancellationToken> = {
            let tasks = lock(&self.direct_tasks);
            tasks
                .values()
                .filter(|task| task.lease_id == lease_id)
                .map(|task| task.cancel.clone())
                .collect()
        };
        for token in tokens {
            token.cancel();
        }
        Ok(())
    }

    pub(crate) fn invalidate_all(&self) -> Result<String, String> {
        let _lifecycle = self.lifecycle_guard();
        Ok(self.reset_runtime_state_locked(false).to_string())
    }

    pub(crate) fn bind_expect(
        &self,
        attempt_id: AttemptId,
        path_epoch: u32,
        peer_fp: String,
        sender_port: Option<u16>,
        local_addr: Option<String>,
    ) -> Result<(), String> {
        let peer_fp = normalize_fingerprint(&peer_fp)?;
        let local_addr = local_addr
            .map(|raw| addr::parse_bind_local_ip(&raw))
            .transpose()?;
        let _lifecycle = self.lifecycle_guard();
        let now = now_ms();
        {
            let mut state = lock(&self.state);
            state.bind.expect(
                BindExpectation {
                    attempt_id,
                    path_epoch,
                    peer_fp,
                    sender_port,
                    local_addr,
                },
                now,
            );
        }
        lock(&self.aux)
            .tracked_attempts
            .insert(attempt_id, now.saturating_add(TRACKED_ATTEMPT_TTL_MS));
        Ok(())
    }

    pub(crate) fn issue_grant(
        &self,
        attempt_id: AttemptId,
        path_epoch: u32,
        receiver_fp: &str,
        sender_fp: &str,
    ) -> Result<String, String> {
        let receiver_fp = normalize_fingerprint(receiver_fp)?;
        let sender_fp = normalize_fingerprint(sender_fp)?;
        let _lifecycle = self.lifecycle_guard();
        let now = now_ms();
        let issued = {
            let mut state = lock(&self.state);
            state.grants.issue(
                GrantKey {
                    attempt_id,
                    path_epoch,
                    receiver_fp,
                    sender_fp,
                },
                now,
            )
        };
        lock(&self.aux).issued_tickets.push((
            issued.ticket.clone(),
            now.saturating_add(GRANT_IDEMPOTENCY_TTL_MS),
        ));
        Ok(issued.ticket.to_base64url())
    }

    pub(crate) fn lease_meta(&self, lease_id: u64) -> Option<LeaseMeta> {
        lock(&self.aux).lease_meta.get(&lease_id).cloned()
    }

    pub(crate) fn lease_meta_or_err(&self, lease_id: u64) -> Result<LeaseMeta, String> {
        self.lease_meta(lease_id)
            .ok_or_else(|| "unknown_lease".to_string())
    }

    pub(crate) fn attach_managed_stream(
        &self,
        lease_id: u64,
        stream_id: u64,
    ) -> Result<(), String> {
        if !managed::managed_stream_exists(stream_id) {
            return Err("unknown_managed_stream".to_string());
        }
        let state = lock(&self.state);
        let lease = state
            .leases
            .get(LeaseId(lease_id))
            .ok_or_else(|| "unknown_lease".to_string())?;
        if lease.generation != state.leases.generation() {
            return Err("stale_generation".to_string());
        }
        if lease.state != LeaseState::Active {
            return Err("lease_not_active".to_string());
        }
        drop(state);
        let mut aux = lock(&self.aux);
        let meta = aux
            .lease_meta
            .get_mut(&lease_id)
            .ok_or_else(|| "unknown_lease".to_string())?;
        if !matches!(meta.remote, RouteEndpoint::Managed { .. }) {
            return Err("lease_not_managed".to_string());
        }
        meta.managed_stream_id = Some(stream_id);
        Ok(())
    }

    pub(crate) fn register_direct_task(
        &self,
        task_id: i64,
        lease_id: u64,
        cancel: CancellationToken,
    ) -> Result<(), String> {
        let mut tasks = lock(&self.direct_tasks);
        if tasks.contains_key(&task_id) {
            return Err("duplicate_task_id".to_string());
        }
        tasks.insert(task_id, DirectTask { lease_id, cancel });
        Ok(())
    }

    pub(crate) fn remove_direct_task(&self, task_id: i64) {
        lock(&self.direct_tasks).remove(&task_id);
    }

    pub(crate) fn cancel_direct_task(&self, task_id: i64) -> Result<(), String> {
        if let Some(task) = lock(&self.direct_tasks).get(&task_id) {
            task.cancel.cancel();
        }
        Ok(())
    }

    pub(crate) fn emit(&self, event: NearbyEngineEvent) {
        let close_ids = self.events.emit(event);
        for control_id in close_ids {
            self.request_control_backpressure(&control_id);
        }
    }

    /// Emits a fresh bind link through the unified ordered event bus.
    pub(crate) fn emit_bound(&self, link: BoundLink) {
        self.emit(bound_to_event(link));
    }

    /// Returns the currently bound link as a `Bound` event for consumers that
    /// attach after the bind happened. The core state remains the source of
    /// truth; a FRB wrapper can expose this as a pull query.
    pub(crate) fn bound_snapshot(&self) -> Option<NearbyEngineEvent> {
        let link = lock(&self.state).bind.current().cloned()?;
        Some(bound_to_event(link))
    }

    /// Records that Dart's native carrier finished writing the final fragment
    /// of control message `seq` and emits `ControlOutboundWritten`. Idempotent
    /// for a seq that was already confirmed; a seq whose `last` fragment was
    /// never emitted is rejected. Late confirmations after control close still
    /// succeed while the receipt is retained.
    pub(crate) fn confirm_outbound_written(
        &self,
        control_id: &str,
        seq: u32,
    ) -> Result<(), String> {
        if lock(&self.written_receipts)
            .get(control_id)
            .is_some_and(|seqs| seqs.contains(&seq))
        {
            return Ok(());
        }
        let emitted = {
            let controls = lock(&self.controls);
            controls
                .get(control_id)
                .is_some_and(|handle| handle.feed.has_emitted_last(seq))
        };
        if !emitted {
            return Err("unknown_control_seq".to_string());
        }
        lock(&self.written_receipts)
            .entry(control_id.to_string())
            .or_default()
            .insert(seq);
        self.emit(NearbyEngineEvent::ControlOutboundWritten {
            control_id: control_id.to_string(),
            seq,
        });
        Ok(())
    }

    fn request_control_backpressure(&self, control_id: &str) {
        let handle = {
            let controls = lock(&self.controls);
            controls
                .get(control_id)
                .map(|handle| (handle.cancel.clone(), handle.feed.clone()))
        };
        if let Some((cancel, feed)) = handle {
            feed.set_forced_close("backpressure");
            cancel.cancel();
        }
    }

    pub(crate) fn direct_lease_state(
        &self,
        lease_id: u64,
        allow_closing: bool,
        require_sender: bool,
    ) -> Result<(RouteLease, LeaseMeta), String> {
        let meta = self.lease_meta_or_err(lease_id)?;
        if meta.engine_generation != self.generation() {
            return Err("stale_generation".to_string());
        }
        let state = lock(&self.state);
        let lease = state
            .leases
            .get(LeaseId(lease_id))
            .ok_or_else(|| "unknown_lease".to_string())?
            .clone();
        if lease.generation != state.leases.generation() {
            return Err("stale_generation".to_string());
        }
        if require_sender && lease.spec.local_role != ControlRole::Sender {
            return Err("lease_role_mismatch".to_string());
        }
        match lease.state {
            LeaseState::Active => {
                state
                    .leases
                    .check_outbound(
                        LeaseId(lease_id),
                        &meta.remote,
                        &lease.spec.expected_fingerprint,
                        now_ms(),
                    )
                    .map_err(lease_error_code)?;
            }
            LeaseState::Closing if allow_closing => {}
            LeaseState::Closing => return Err("lease_not_active".to_string()),
            LeaseState::Released => return Err("lease_not_active".to_string()),
        }
        if lease.spec.remote != meta.remote {
            return Err("endpoint_mismatch".to_string());
        }
        Ok((lease, meta))
    }

    pub(crate) async fn listen_events(self: &Arc<Self>, sink: StreamSink<NearbyEngineEvent>) {
        if self.listening.swap(true, Ordering::SeqCst) {
            let _ = sink.add_error(anyhow::anyhow!("Nearby engine events already listened to"));
            return;
        }
        struct ListenGuard<'a>(&'a AtomicBool);
        impl Drop for ListenGuard<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _guard = ListenGuard(&self.listening);

        let mut events = self.events.subscribe();
        // Replay the current binding first so a listener that attaches after
        // the bind (or reconnects) still learns it; subsequent fresh binds
        // arrive through the same ordered EventBus as all other events.
        if let Some(snapshot) = self.bound_snapshot()
            && sink.add(snapshot).is_err()
        {
            return;
        }

        loop {
            match events.recv().await {
                Some(event) => {
                    if sink.add(event).is_err() {
                        break;
                    }
                }
                None => break,
            }
        }
    }
}

fn bound_to_event(link: BoundLink) -> NearbyEngineEvent {
    NearbyEngineEvent::Bound {
        attempt_id: link.attempt_id.to_base64url(),
        path_epoch: link.path_epoch,
        peer_fingerprint: link.remote_fp,
        remote_addr: link.remote_addr.map(|addr| addr.to_string()),
        sender_port: link.sender_port,
        reverse_stream_id: link.reverse_stream_id,
        lease_id: link.lease_id.0.to_string(),
    }
}

pub(crate) fn normalize_fingerprint(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.len() != 64 || !trimmed.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("invalid_fingerprint".to_string());
    }
    Ok(trimmed.to_ascii_uppercase())
}

fn certificate_der_from_pem(cert: &str) -> Result<Vec<u8>, String> {
    let begin = "-----BEGIN CERTIFICATE-----";
    let end = "-----END CERTIFICATE-----";
    let start = cert
        .find(begin)
        .map(|index| index + begin.len())
        .ok_or_else(|| "invalid_certificate".to_string())?;
    let stop = cert[start..]
        .find(end)
        .map(|index| start + index)
        .ok_or_else(|| "invalid_certificate".to_string())?;
    let body: String = cert[start..stop]
        .chars()
        .filter(|ch| !ch.is_whitespace())
        .collect();
    base64::engine::general_purpose::STANDARD
        .decode(body)
        .map_err(|_| "invalid_certificate".to_string())
}

pub(crate) fn parse_path_kind(raw: &str) -> Result<PathKind, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "lan" => Ok(PathKind::Lan),
        "aware" => Ok(PathKind::Aware),
        "direct" => Ok(PathKind::Direct),
        "applep2p" | "apple_p2p" => Ok(PathKind::AppleP2p),
        "hotspot" => Ok(PathKind::Hotspot),
        _ => Err("invalid_path_kind".to_string()),
    }
}

pub(crate) fn parse_control_role(raw: &str) -> Result<ControlRole, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "sender" | "send" => Ok(ControlRole::Sender),
        "receiver" | "receive" => Ok(ControlRole::Receiver),
        _ => Err("invalid_role".to_string()),
    }
}

fn convert_endpoint(
    endpoint: &NearbyEndpointSpec,
    is_remote: bool,
) -> Result<RouteEndpoint, String> {
    match endpoint {
        NearbyEndpointSpec::Tcp { host, port } => {
            let host = host.trim();
            if host.is_empty() {
                return Err("invalid_endpoint".to_string());
            }
            let parsed =
                addr::parse_address(host, None).map_err(|_| "invalid_endpoint".to_string())?;
            if parsed.port.is_some() || (is_remote && *port == 0) {
                return Err("invalid_endpoint".to_string());
            }
            Ok(RouteEndpoint::Tcp {
                host: host.to_string(),
                port: *port,
            })
        }
        NearbyEndpointSpec::Managed { stream_id } => {
            let stream_id = parse_u64_decimal(stream_id)?;
            if stream_id == 0 {
                return Err("invalid_endpoint".to_string());
            }
            Ok(RouteEndpoint::Managed { stream_id })
        }
    }
}

pub(crate) fn parse_u64_decimal(raw: &str) -> Result<u64, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err("invalid_number".to_string());
    }
    trimmed
        .parse::<u64>()
        .map_err(|_| "invalid_number".to_string())
}

pub(crate) fn parse_lease_id(raw: &str) -> Result<u64, String> {
    let value = parse_u64_decimal(raw).map_err(|_| "invalid_lease_id".to_string())?;
    if value == 0 {
        return Err("invalid_lease_id".to_string());
    }
    Ok(value)
}

pub(crate) fn lease_error_code(error: LeaseError) -> String {
    match error {
        LeaseError::Unknown => "unknown_lease",
        LeaseError::NotActive => "lease_not_active",
        LeaseError::Expired => "lease_expired",
        LeaseError::EndpointMismatch => "endpoint_mismatch",
        LeaseError::FingerprintMismatch => "fingerprint_mismatch",
        LeaseError::Busy => "busy",
        LeaseError::GenerationMismatch => "stale_generation",
    }
    .to_string()
}

/// Shared nearby server state. The HTTP server always receives it so
/// `nearbyConfigure` can enable temporary entrances after the server started;
/// the core state itself rejects temporary entrances until configured.
pub(crate) fn shared_server_state() -> Arc<Mutex<NearbyServerState>> {
    global().state.clone()
}

/// Clears nearby leases/grants/entrances/control sessions when the HTTP server
/// stops, and advances the engine generation so no old task can resurrect.
pub(crate) fn notify_server_stopped() {
    global().on_server_stopped();
}

/// Access to the process-global engine for the FRB API layer.
pub(crate) fn global_engine() -> &'static Arc<NearbyEngine> {
    global()
}

#[cfg(test)]
mod tests;
