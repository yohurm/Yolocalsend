//! Nearby temporary-entrance admission and bind handler for the existing
//! wildcard HTTP listener. LAN requests keep the original router untouched;
//! restricted entrances are admitted per request before any route runs.

use crate::crypto::cert::fingerprint_from_cert_der;
use crate::http::server::common::collect_to_json::CollectToJson;
use crate::http::server::common::error::AppError;
use crate::http::server::common::response::{BoxedBody, JsonResponse};
use crate::http::server::common::session::SessionOrigin;
use crate::http::server::{AppState, RequestClientInfo};
use crate::nearby::admission::{is_path_allowed, EntranceKind, IngressEvidence, ServerIngress};
use crate::nearby::bind::{BindContext, BindError, BindOutcome, BindRequest};
use crate::nearby::lease::{LeaseState, RouteLease};
use crate::nearby::server_state::{now_ms, NearbyServerState};
use crate::nearby::wire::ControlRole;
use crate::nearby::{BIND_PATH, MAX_BIND_BODY_BYTES};
use hyper::body::Incoming;
use hyper::{Method, Request, Response, StatusCode};
use serde::de::{self, MapAccess, Visitor};
use serde::Deserialize;
use std::collections::HashSet;
use std::fmt;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex as StdMutex, MutexGuard};

const ALLOWED_BIND_FIELDS: [&str; 6] = [
    "v",
    "attemptId",
    "pathEpoch",
    "ticket",
    "senderPort",
    "reverseStreamId",
];

#[derive(Clone, Debug)]
pub(crate) struct RequestContext {
    pub(crate) ingress: ServerIngress,
    pub(crate) origin: SessionOrigin,
}

impl RequestContext {
    fn lan(ip: crate::http::server::PeerIp) -> Self {
        Self {
            ingress: ServerIngress::Lan,
            origin: SessionOrigin::Lan { ip },
        }
    }
}

pub(crate) enum Route {
    /// Preserve the original LAN router.
    Lan(RequestContext),
    /// Restricted entrance: only the bind handler may run.
    Bind,
    /// Restricted entrance admitted to the v2 prepare/upload/cancel routes.
    Nearby(RequestContext),
}

fn nearby_state(state: &AppState) -> Option<Arc<StdMutex<NearbyServerState>>> {
    state.v2.as_ref().and_then(|v2| v2.nearby.clone())
}

pub(crate) fn lock_nearby(
    nearby: &Arc<StdMutex<NearbyServerState>>,
) -> MutexGuard<'_, NearbyServerState> {
    nearby
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Evidence-based entrance classification. The address alone is never enough
/// while restricted: local destination, interface ownership, overlap/kernel
/// ingress index and on-link peer evidence must all agree (see
/// `EntrancePolicy::classify_evidence`). Missing evidence fails closed to
/// `NearbyUnbound`.
fn entrance_for(
    state: &NearbyServerState,
    evidence: Option<&IngressEvidence>,
) -> EntranceKind {
    state.entrance.classify_evidence(evidence)
}

/// Classification stored when a connection is accepted. Dispatch re-checks
/// the live policy per request, so keep-alive connections cannot bypass a
/// restriction that starts later.
pub(crate) fn initial_entrance(
    state: &AppState,
    evidence: Option<&IngressEvidence>,
) -> Option<EntranceKind> {
    let nearby = nearby_state(state)?;
    let guard = lock_nearby(&nearby);
    Some(entrance_for(&guard, evidence))
}

fn forbidden() -> AppError {
    AppError::Message(StatusCode::FORBIDDEN, "Forbidden".to_string())
}

fn client_peer_fingerprint(client_info: &RequestClientInfo) -> Option<String> {
    let cert = client_info.cert.as_ref()?;
    if !client_info.tls {
        return None;
    }
    Some(fingerprint_from_cert_der(cert))
}

fn lease_is_usable(state: &NearbyServerState, lease: &RouteLease, now: u64) -> bool {
    lease.state == LeaseState::Active
        && lease.generation == state.leases.generation()
        && lease
            .spec
            .expires_at_ms
            .is_none_or(|expires_at| now < expires_at)
}

fn ingress_for_bound(link: &crate::nearby::bind::BoundLink) -> ServerIngress {
    ServerIngress::Nearby {
        attempt_id: link.attempt_id.to_base64url(),
        path_epoch: link.path_epoch,
        peer_fingerprint: link.remote_fp.clone(),
        lease_id: link.lease_id.0,
    }
}

fn origin_for_bound(
    link: &crate::nearby::bind::BoundLink,
    remote_addr: Option<SocketAddr>,
    local_addr: Option<SocketAddr>,
) -> SessionOrigin {
    SessionOrigin::Nearby {
        attempt_id: link.attempt_id,
        path_epoch: link.path_epoch,
        peer_fingerprint: link.remote_fp.clone(),
        lease_id: link.lease_id,
        remote_addr,
        local_addr,
    }
}

/// Resolves the live ingress classification and, for a restricted entrance,
/// performs the pre-dispatch admission check. LAN (or nearby-disabled) traffic
/// always receives the ordinary LAN context.
pub(crate) fn resolve_route(
    state: &AppState,
    client_info: &RequestClientInfo,
    method: &Method,
    path: &str,
) -> Result<Route, AppError> {
    let Some(nearby) = nearby_state(state) else {
        return Ok(Route::Lan(RequestContext::lan(client_info.ip)));
    };
    // The connection was accepted while nearby state was configured.
    if client_info.entrance.is_none() {
        return Err(forbidden());
    }

    let mut guard = lock_nearby(&nearby);
    if entrance_for(&guard, client_info.interface_evidence.as_ref()) == EntranceKind::Lan {
        return Ok(Route::Lan(RequestContext::lan(client_info.ip)));
    }
    // Temporary entrances are only served while a nearby identity is
    // configured. LAN ingress above is never affected by this check.
    if !guard.is_configured() {
        return Err(forbidden());
    }
    // Reclaim expired leases/bind records on temporary traffic so an expired
    // lease never keeps the single non-LAN slot blocked.
    guard.purge(now_ms());

    // Temporary entrance. The bind endpoint (including idempotent replays) is
    // the only route reachable before a link is bound.
    if method == Method::POST && path == BIND_PATH {
        return Ok(Route::Bind);
    }

    // Every request on a temporary entrance must belong to a concrete local
    // destination address; without it no lease or bound link can be proven.
    let Some(local_ip) = client_info.local_addr.map(|addr| addr.ip()) else {
        return Err(forbidden());
    };
    let Some(peer_fp) = client_peer_fingerprint(client_info) else {
        return Err(forbidden());
    };
    let now = now_ms();

    // A bound receiver link: identity, peer IP/scope, local IP/scope, attempt,
    // path and lease must all match, and the v2 path must be on the receiver
    // whitelist.
    if let Some(bound) = guard.matching_bound_link(
        &peer_fp,
        client_info.remote_addr.as_ref(),
        client_info.local_addr.as_ref(),
    ) {
        if let Some(lease) = guard.leases.get(bound.lease_id) {
            if lease_is_usable(&guard, lease, now)
                && bound.attempt_id == lease.spec.attempt_id
                && bound.path_epoch == lease.spec.path_epoch
                && guard.lease_accepts_local_ip(lease.id, local_ip)
            {
                let ingress = ingress_for_bound(&bound);
                if is_path_allowed(&ingress, lease.spec.local_role, method.as_str(), path) {
                    return Ok(Route::Nearby(RequestContext {
                        ingress,
                        origin: origin_for_bound(
                            &bound,
                            client_info.remote_addr,
                            client_info.local_addr,
                        ),
                    }));
                }
                return Err(forbidden());
            }
        }
    }

    // Local sender: only an Active lease bound to this peer and local IP
    // allows the reverse cancel endpoint.
    if let Some(lease) = guard.leases.active_for_fingerprint_on(&peer_fp, local_ip) {
        if lease_is_usable(&guard, lease, now) && lease.spec.local_role == ControlRole::Sender {
            let ingress = ServerIngress::Nearby {
                attempt_id: lease.spec.attempt_id.to_base64url(),
                path_epoch: lease.spec.path_epoch,
                peer_fingerprint: peer_fp.clone(),
                lease_id: lease.id.0,
            };
            if is_path_allowed(&ingress, ControlRole::Sender, method.as_str(), path) {
                return Ok(Route::Nearby(RequestContext {
                    ingress,
                    origin: SessionOrigin::Nearby {
                        attempt_id: lease.spec.attempt_id,
                        path_epoch: lease.spec.path_epoch,
                        peer_fingerprint: peer_fp,
                        lease_id: lease.id,
                        remote_addr: client_info.remote_addr,
                        local_addr: client_info.local_addr,
                    },
                }));
            }
        }
    }

    Err(forbidden())
}

/// Validates the bind body strictly at the JSON-object level: unknown or
/// duplicate keys and non-object values are rejected before `BindRequest`
/// parsing. `BindRequest::parse` in the protocol crate ignores unknown fields,
/// so this closes that gap without modifying R1's frozen file.
struct StrictBindObject;

impl<'de> Deserialize<'de> for StrictBindObject {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct ObjectVisitor;

        impl<'de> Visitor<'de> for ObjectVisitor {
            type Value = StrictBindObject;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a bind request JSON object")
            }

            fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
            where
                A: MapAccess<'de>,
            {
                let mut seen = HashSet::new();
                while let Some(key) = map.next_key::<String>()? {
                    if !ALLOWED_BIND_FIELDS.contains(&key.as_str()) {
                        return Err(de::Error::custom("unknown bind field"));
                    }
                    if !seen.insert(key) {
                        return Err(de::Error::custom("duplicate bind field"));
                    }
                    let _: serde::de::IgnoredAny = map.next_value()?;
                }
                Ok(StrictBindObject)
            }
        }

        deserializer.deserialize_map(ObjectVisitor)
    }
}

fn validate_strict_bind_json(body: &[u8]) -> Result<(), AppError> {
    serde_json::from_slice::<StrictBindObject>(body)
        .map(|_| ())
        .map_err(|_| AppError::BadRequest("Invalid JSON body".to_string()))
}

fn bind_error_response(err: BindError) -> AppError {
    match err {
        BindError::PayloadTooLarge => AppError::Status(StatusCode::PAYLOAD_TOO_LARGE),
        BindError::BadRequest => AppError::BadRequest("Invalid bind request".to_string()),
    }
}

fn bind_status_error(status: u16) -> AppError {
    match status {
        400 => AppError::BadRequest("Invalid bind request".to_string()),
        403 => forbidden(),
        409 => AppError::Message(StatusCode::CONFLICT, "Conflict".to_string()),
        413 => AppError::Status(StatusCode::PAYLOAD_TOO_LARGE),
        other => AppError::Message(
            StatusCode::from_u16(other).unwrap_or(StatusCode::BAD_REQUEST),
            "Bind rejected".to_string(),
        ),
    }
}

/// `POST /yolocalsend/nearby/v1/bind`.
///
/// Only reachable on a restricted temporary entrance over TLS with a client
/// certificate. The body is buffered with a hard 1 KiB limit and validated
/// strictly. `BindTable` owns occupancy/replay/expectation/grant decisions;
/// this handler supplies the authenticated identity, resolved active lease and
/// local certificate fingerprint, marks the lease bound and publishes fresh
/// links exactly once.
pub(crate) async fn bind(
    req: Request<Incoming>,
    state: AppState,
    client_info: RequestClientInfo,
) -> Result<Response<BoxedBody>, AppError> {
    let Some(nearby) = nearby_state(&state) else {
        return Err(AppError::Status(StatusCode::NOT_FOUND));
    };

    {
        let guard = lock_nearby(&nearby);
        if entrance_for(&guard, client_info.interface_evidence.as_ref()) == EntranceKind::Lan {
            return Err(AppError::Status(StatusCode::NOT_FOUND));
        }
        if !guard.is_configured() {
            return Err(forbidden());
        }
    }

    let Some(cert) = client_info.cert.as_ref().filter(|_| client_info.tls) else {
        return Err(forbidden());
    };
    let remote_fp = fingerprint_from_cert_der(cert);

    let body = req.into_body().collect_limited(MAX_BIND_BODY_BYTES).await?;
    validate_strict_bind_json(&body)?;
    let request = BindRequest::parse(&body).map_err(bind_error_response)?;
    let valid = request.validate().map_err(bind_error_response)?;

    let local_fp = state.info.lock().await.token.clone();
    let now = now_ms();

    let response = {
        let mut guard = lock_nearby(&nearby);

        // Re-check under the binding lock in case the restriction ended while
        // the body was being read.
        if entrance_for(&guard, client_info.interface_evidence.as_ref()) == EntranceKind::Lan {
            return Err(AppError::Status(StatusCode::NOT_FOUND));
        }
        if !guard.is_configured() {
            return Err(forbidden());
        }
        // The configured identity must still be the one this server presents.
        let identity_current = guard
            .configured_fingerprint()
            .is_some_and(|fingerprint| fingerprint.eq_ignore_ascii_case(&local_fp));
        if !identity_current {
            return Err(forbidden());
        }
        // Reclaim expired leases so they cannot occupy the temporary slot or
        // block a fresh bind.
        guard.purge(now);

        let lease_id = if let Some(current) = guard.bind.current() {
            // Occupancy/replay checks in BindTable decide 200 replay, 403 or
            // 409 for a request against an already bound table.
            current.lease_id
        } else {
            let local_ip = client_info
                .local_addr
                .map(|addr| addr.ip())
                .ok_or_else(forbidden)?;
            let lease = guard
                .leases
                .active_for_fingerprint_on(&remote_fp, local_ip)
                .filter(|lease| {
                    lease_is_usable(&guard, lease, now)
                        && lease.spec.local_role == ControlRole::Receiver
                        && lease.spec.attempt_id == valid.attempt_id
                        && lease.spec.path_epoch == valid.path_epoch
                })
                .ok_or_else(forbidden)?;
            lease.id
        };
        // A replay is only idempotent while the recorded link belongs to the
        // lease that can actually bind now. Stale history (released/expired
        // lease) falls through to a fresh bind in BindTable.
        let lease_bindable = guard.leases.get(lease_id).is_some_and(|lease| {
            lease_is_usable(&guard, lease, now)
                && lease.spec.local_role == ControlRole::Receiver
        });

        let ctx = BindContext {
            local_fp,
            remote_fp,
            remote_addr: client_info.remote_addr,
            local_addr: client_info.local_addr,
            lease_id,
            lease_bindable,
            now_ms: now,
        };

        let state_ref: &mut NearbyServerState = &mut guard;
        let outcome = state_ref.bind.bind(&request, &ctx, &mut state_ref.grants);
        match outcome {
            BindOutcome::Bound {
                response,
                link,
                replay,
            } => {
                if !replay {
                    if let Err(err) = state_ref.leases.mark_bound(link.lease_id, now) {
                        tracing::warn!("Failed to mark nearby lease bound: {err}");
                        state_ref.bind.release(link.lease_id);
                        state_ref.grants.revoke(&valid.ticket);
                        return Err(forbidden());
                    }
                    state_ref.publish_bound(link);
                }
                response
            }
            BindOutcome::Rejected { status } => return Err(bind_status_error(status)),
        }
    };

    Ok(JsonResponse {
        status: StatusCode::OK,
        body: response,
    }
    .into_response())
}
