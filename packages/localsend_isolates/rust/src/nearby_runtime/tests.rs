use super::*;
use crate::api::nearby::NearbyEngineEvent;
use crate::nearby_runtime::control;
use crate::nearby_runtime::direct;
use crate::nearby_runtime::managed;
use localsend::crypto::cert::generate_self_signed;
use localsend::nearby::admission::EntranceKind;
use localsend::nearby::bind::{BindContext, BindOutcome, BindRequest};
use localsend::nearby::direct::DirectHttpError;
use localsend::nearby::grant::{GrantKey, GrantStatus, Ticket};
use localsend::nearby::lease::{LeaseId, LeaseSpec, LeaseState, RouteEndpoint, RouteLease};
use localsend::nearby::wire::{AttemptId, ControlRole, PathKind};
use serde_json::Value;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::time::Instant;

fn test_identity() -> (Identity, String) {
    let generated = generate_self_signed().expect("generate identity");
    (
        Identity {
            private_key: generated.private_key_pem,
            cert: generated.certificate_pem,
        },
        generated.fingerprint,
    )
}

fn configure_with_generated(engine: &Arc<NearbyEngine>) -> String {
    let generated = generate_self_signed().expect("generate identity");
    engine
        .configure(
            generated.private_key_pem,
            generated.certificate_pem,
            generated.fingerprint.clone(),
        )
        .expect("configure engine");
    generated.fingerprint
}

fn lease_spec(kind: &str, role: &str, expected: String) -> NearbyLeaseSpec {
    NearbyLeaseSpec {
        kind: kind.to_string(),
        attempt_id: AttemptId::random().to_base64url(),
        path_epoch: 0,
        local_role: role.to_string(),
        expected_fingerprint: expected,
        remote: NearbyEndpointSpec::Tcp {
            host: "127.0.0.1".to_string(),
            port: 1,
        },
        local: None,
        expires_at_ms: None,
        network_ref: None,
        local_addresses: Some(vec!["127.0.0.1".to_string()]),
        interface_name: None,
    }
}

#[tokio::test]
async fn control_byte_feed_tls_handshake_messages_and_close() {
    let (identity_a, fingerprint_a) = test_identity();
    let (identity_b, fingerprint_b) = test_identity();

    let engine_a = Arc::new(NearbyEngine::new());
    *lock(&engine_a.identity) = Some(identity_a);
    let engine_b = Arc::new(NearbyEngine::new());
    *lock(&engine_b.identity) = Some(identity_b);

    let mut rx_a = engine_a.events.subscribe();
    let mut rx_b = engine_b.events.subscribe();

    let control_a = control::create_control(
        &engine_a,
        "sender",
        "gatt",
        Some(fingerprint_b.clone()),
        true,
        None,
    )
    .expect("create client control");
    let control_b = control::create_control(
        &engine_b,
        "receiver",
        "gatt",
        Some(fingerprint_a.clone()),
        false,
        None,
    )
    .expect("create server control");

    let attempt_id = AttemptId::random().to_base64url();
    let rid = AttemptId::random().to_base64url();
    let hello = serde_json::json!({
        "type": "Hello",
        "role": "sender",
        "rid": rid,
        "capabilities": 1,
        "pairing": "none",
        "stream": "gatt",
        "attemptId": attempt_id,
        "pathEpoch": 0,
    })
    .to_string();
    let confirm = serde_json::json!({
        "type": "Confirm",
        "attemptId": attempt_id,
        "pathEpoch": 0,
    })
    .to_string();

    let mut a_handshake = false;
    let mut b_handshake = false;
    let mut b_saw_hello = false;
    let mut a_saw_confirm = false;
    let mut hello_sent = false;
    let mut confirm_sent = false;
    let deadline = Instant::now() + Duration::from_secs(10);

    while !(a_handshake && b_handshake && b_saw_hello && a_saw_confirm) {
        tokio::select! {
            event = rx_a.recv() => match event {
                Some(NearbyEngineEvent::ControlOutbound { control_id, data, .. }) if control_id == control_a => {
                    control::feed_control(&engine_b, &control_b, &data).expect("feed b");
                }
                Some(NearbyEngineEvent::ControlHandshake { control_id, peer_fingerprint }) if control_id == control_a => {
                    assert_eq!(peer_fingerprint, fingerprint_b);
                    a_handshake = true;
                }
                Some(NearbyEngineEvent::ControlMessage { control_id, envelope_json }) if control_id == control_a => {
                    let value: Value = serde_json::from_str(&envelope_json).expect("envelope json");
                    assert_eq!(value["type"], "Confirm");
                    assert_eq!(value["v"], 1);
                    assert_eq!(value["seq"], 0);
                    assert_eq!(value["attemptId"], attempt_id);
                    a_saw_confirm = true;
                }
                Some(NearbyEngineEvent::ControlClosed { control_id, reason }) if control_id == control_a => {
                    panic!("client control closed early: {reason}");
                }
                _ => {}
            },
            event = rx_b.recv() => match event {
                Some(NearbyEngineEvent::ControlOutbound { control_id, data, .. }) if control_id == control_b => {
                    control::feed_control(&engine_a, &control_a, &data).expect("feed a");
                }
                Some(NearbyEngineEvent::ControlHandshake { control_id, peer_fingerprint }) if control_id == control_b => {
                    assert_eq!(peer_fingerprint, fingerprint_a);
                    b_handshake = true;
                }
                Some(NearbyEngineEvent::ControlMessage { control_id, envelope_json }) if control_id == control_b => {
                    let value: Value = serde_json::from_str(&envelope_json).expect("envelope json");
                    assert_eq!(value["type"], "Hello");
                    assert_eq!(value["v"], 1);
                    assert_eq!(value["seq"], 0);
                    assert_eq!(value["attemptId"], attempt_id);
                    assert_eq!(value["pathEpoch"], 0);
                    b_saw_hello = true;
                }
                Some(NearbyEngineEvent::ControlClosed { control_id, reason }) if control_id == control_b => {
                    panic!("server control closed early: {reason}");
                }
                _ => {}
            },
            _ = tokio::time::sleep(Duration::from_millis(10)) => {}
        }

        assert!(
            Instant::now() < deadline,
            "control handshake/message timeout (a_hs={a_handshake}, b_hs={b_handshake}, b_hello={b_saw_hello}, a_confirm={a_saw_confirm})"
        );

        if a_handshake && b_handshake && !hello_sent {
            control::send_control(&engine_a, &control_a, hello.clone())
                .await
                .expect("send Hello");
            hello_sent = true;
        }
        if b_saw_hello && !confirm_sent {
            control::send_control(&engine_b, &control_b, confirm.clone())
                .await
                .expect("send Confirm");
            confirm_sent = true;
        }
    }

    control::close_control(&engine_a, &control_a).expect("close a");
    control::close_control(&engine_b, &control_b).expect("close b");

    let mut closed_a = false;
    let mut closed_b = false;
    let close_deadline = Instant::now() + Duration::from_secs(5);
    while !(closed_a && closed_b) {
        tokio::select! {
            event = rx_a.recv() => if let Some(NearbyEngineEvent::ControlClosed { control_id, .. }) = event
                && control_id == control_a { closed_a = true; },
            event = rx_b.recv() => if let Some(NearbyEngineEvent::ControlClosed { control_id, .. }) = event
                && control_id == control_b { closed_b = true; },
            _ = tokio::time::sleep(Duration::from_millis(10)) => {}
        }
        assert!(Instant::now() < close_deadline, "control close timeout");
    }
}

#[tokio::test]
async fn lease_bind_grant_entrance_and_generation_flow() {
    let engine = Arc::new(NearbyEngine::new());
    let receiver_fp = "A".repeat(64);
    let sender_fp = "B".repeat(64);

    let entrance_generation = engine.entrance_begin(None).expect("begin entrance");
    assert!(entrance_generation > 0);
    assert!(lock(&engine.state).entrance.is_restricted());

    let lease_id_text = engine
        .activate_lease(lease_spec("direct", "sender", sender_fp.clone()))
        .expect("activate lease");
    let lease_id = parse_lease_id(&lease_id_text).expect("parse lease id");
    assert_eq!(
        engine
            .activate_lease(lease_spec("direct", "sender", sender_fp.clone()))
            .expect_err("second non-LAN lease must be busy"),
        "busy"
    );
    assert!(
        !engine.entrance_end(entrance_generation),
        "active lease must keep the entrance restricted"
    );

    let attempt_id = AttemptId::random();
    engine
        .bind_expect(
            attempt_id,
            0,
            sender_fp.clone(),
            Some(60_000),
            Some("127.0.0.1".to_string()),
        )
        .expect("bind expectation");
    let ticket = engine
        .issue_grant(attempt_id, 0, &receiver_fp, &sender_fp)
        .expect("issue grant");
    assert_eq!(ticket.len(), 43);

    let outcome = {
        let mut state = lock(&engine.state);
        let request = BindRequest {
            v: 1,
            attempt_id: attempt_id.to_base64url(),
            path_epoch: 0,
            ticket: ticket.clone(),
            sender_port: Some(60_000),
            reverse_stream_id: None,
        };
        let context = BindContext {
            local_fp: receiver_fp.clone(),
            remote_fp: sender_fp.clone(),
            remote_addr: Some("127.0.0.1:40000".parse().unwrap()),
            local_addr: Some("127.0.0.1:50000".parse().unwrap()),
            lease_id: LeaseId(lease_id),
            lease_bindable: true,
            now_ms: now_ms(),
        };
        let NearbyServerState { bind, grants, .. } = &mut *state;
        bind.bind(&request, &context, grants)
    };
    match outcome {
        BindOutcome::Bound {
            link,
            response,
            replay,
        } => {
            assert!(!replay);
            assert_eq!(response.v, 1);
            assert_eq!(response.attempt_id, attempt_id.to_base64url());
            assert_eq!(response.path_epoch, 0);
            match bound_to_event(link) {
                NearbyEngineEvent::Bound {
                    attempt_id: event_attempt,
                    path_epoch,
                    peer_fingerprint,
                    sender_port,
                    lease_id: event_lease,
                    ..
                } => {
                    assert_eq!(event_attempt, attempt_id.to_base64url());
                    assert_eq!(path_epoch, 0);
                    assert_eq!(peer_fingerprint, sender_fp);
                    assert_eq!(sender_port, Some(60_000));
                    assert_eq!(event_lease, lease_id.to_string());
                }
                other => panic!("unexpected bound event: {other:?}"),
            }
        }
        other => panic!("expected bound outcome, got {other:?}"),
    }

    engine.mark_bound(lease_id).expect("mark bound");
    engine.begin_closing_lease(lease_id).expect("begin closing");
    assert!(
        !engine.entrance_end(entrance_generation),
        "closing lease must keep the entrance restricted"
    );
    engine.release_lease(lease_id).expect("release");
    assert_eq!(engine.mark_bound(lease_id).unwrap_err(), "lease_not_active");
    assert!(engine.entrance_end(entrance_generation));
    assert!(!engine.entrance_end(entrance_generation));
    assert_eq!(
        engine
            .activate_lease(lease_spec("direct", "sender", sender_fp.clone()))
            .unwrap_err(),
        "entrance_not_restricted"
    );
    engine.reset().expect("reset");

    engine.entrance_begin(None).expect("begin entrance again");
    let lease_id_text = engine
        .activate_lease(lease_spec("direct", "sender", sender_fp.clone()))
        .expect("activate second lease");
    let lease_id = parse_lease_id(&lease_id_text).unwrap();
    let generation_before = engine.generation();
    let invalidated = engine.invalidate_all().expect("invalidate all");
    assert_eq!(invalidated.parse::<u64>().unwrap(), engine.generation());
    assert!(engine.generation() > generation_before);
    assert_eq!(engine.mark_bound(lease_id).unwrap_err(), "stale_generation");
}

#[tokio::test]
async fn configure_validates_certificate_and_reset_clears_identity() {
    let engine = Arc::new(NearbyEngine::new());
    let generated = generate_self_signed().expect("identity");
    engine
        .configure(
            generated.private_key_pem.clone(),
            generated.certificate_pem.clone(),
            generated.fingerprint.clone(),
        )
        .expect("configure");
    assert!(engine.identity().is_ok());
    assert_eq!(
        lock(&engine.state).configured_fingerprint(),
        Some(generated.fingerprint.as_str())
    );

    let wrong = "0".repeat(64);
    assert_eq!(
        engine
            .configure(
                generated.private_key_pem.clone(),
                generated.certificate_pem.clone(),
                wrong,
            )
            .unwrap_err(),
        "certificate_fingerprint_mismatch"
    );
    assert!(engine.identity().is_ok());
    assert!(
        !lock(&engine.state).is_configured(),
        "failed configure must clear server-side configured state"
    );

    engine
        .configure(
            generated.private_key_pem.clone(),
            generated.certificate_pem.clone(),
            generated.fingerprint.clone(),
        )
        .expect("reconfigure");
    engine.on_server_stopped();
    assert!(engine.identity().is_ok());
    assert!(
        !lock(&engine.state).is_configured(),
        "server stop clears configured state"
    );
    engine
        .configure(
            generated.private_key_pem.clone(),
            generated.certificate_pem.clone(),
            generated.fingerprint.clone(),
        )
        .expect("configure again");

    let generation_before = engine.generation();
    engine.reset().expect("reset");
    assert_eq!(engine.identity().err(), Some("not_configured".to_string()));
    assert!(!lock(&engine.state).is_configured());
    assert_eq!(lock(&engine.state).configured_fingerprint(), None);
    assert!(engine.generation() > generation_before);
}

#[tokio::test]
async fn direct_upload_rejects_source_and_lease_errors_via_events() {
    let engine = Arc::new(NearbyEngine::new());
    let peer_fp = "C".repeat(64);
    configure_with_generated(&engine);
    assert!(lock(&engine.state).is_configured());
    engine.entrance_begin(None).expect("begin entrance");

    let mut events = engine.events.subscribe();
    let lease_id = engine
        .activate_lease(lease_spec("direct", "sender", peer_fp))
        .expect("activate lease");

    direct::upload_direct(
        &engine,
        7,
        &lease_id,
        "session".to_string(),
        "file".to_string(),
        "token".to_string(),
        None,
        None,
        Some(vec![1, 2, 3]),
        2,
        CancellationToken::new(),
    )
    .await;
    match events.recv().await.expect("event") {
        NearbyEngineEvent::DirectUploadFailed { task_id, error } => {
            assert_eq!(task_id, 7);
            assert_eq!(error, "content_length_mismatch");
        }
        other => panic!("unexpected event: {other:?}"),
    }

    let prepare =
        direct::prepare_direct(&engine, "not-a-lease", "{}", None, CancellationToken::new()).await;
    assert_eq!(prepare.err(), Some("invalid_lease_id".to_string()));

    let bind = direct::bind_direct(
        &engine,
        &lease_id,
        &AttemptId::random().to_base64url(),
        0,
        &"A".repeat(43),
        Some(1234),
        Some(5678),
        CancellationToken::new(),
    )
    .await;
    assert_eq!(bind.err(), Some("invalid_bind_request".to_string()));
    assert!(
        lock(&engine.direct_tasks).is_empty(),
        "finished upload tasks must be removed"
    );
}

#[tokio::test]
async fn managed_stream_c_abi_and_async_adapter() {
    let id = managed::create_managed_stream();
    assert_ne!(id, 0);

    let payload = b"native-to-rust";
    let pushed = managed::push_managed_stream(id, payload);
    assert_eq!(pushed, payload.len());

    let mut io = managed::take_managed_stream_io(id).expect("take managed io");
    let mut read_buf = vec![0u8; payload.len()];
    tokio::io::AsyncReadExt::read_exact(&mut io, &mut read_buf)
        .await
        .expect("read inbound");
    assert_eq!(read_buf, payload);
    tokio::io::AsyncWriteExt::write_all(&mut io, b"rust-to-native")
        .await
        .expect("write outbound");
    assert_eq!(
        managed::pop_managed_stream(id, 64),
        b"rust-to-native".to_vec()
    );
    assert!(
        managed::take_managed_stream_io(id).is_none(),
        "one managed stream serves exactly one connection"
    );
    drop(io);
    managed::free_managed_stream(id);
    assert_eq!(managed::push_managed_stream(id, payload), 0);

    // C ABI queue + 64 KiB bound check.
    let id = managed::create_managed_stream();
    let big = vec![9u8; managed::MAX_MANAGED_BUFFER_BYTES + 1024];
    let first = managed::push_managed_stream(id, &big);
    assert_eq!(first, managed::MAX_MANAGED_BUFFER_BYTES);
    assert_eq!(managed::push_managed_stream(id, &big[first..]), 0);

    let mut io = managed::take_managed_stream_io(id).expect("managed io for bound check");
    let mut head = [0u8; 128];
    tokio::io::AsyncReadExt::read_exact(&mut io, &mut head)
        .await
        .expect("drain inbound");
    assert!(head.iter().all(|byte| *byte == 9));
    let second = managed::push_managed_stream(id, &big[first..]);
    assert_eq!(second, 128);

    tokio::io::AsyncWriteExt::write_all(&mut io, b"c-abi-out")
        .await
        .expect("write outbound");
    let mut small = [0u8; 16];
    let popped =
        unsafe { managed::yolocalsend_nearby_stream_pop(id, small.as_mut_ptr(), small.len()) };
    assert_eq!(popped, 9);
    assert_eq!(&small[..9], b"c-abi-out");
    managed::yolocalsend_nearby_stream_free(id);
    assert_eq!(
        unsafe { managed::yolocalsend_nearby_stream_pop(id, small.as_mut_ptr(), small.len()) },
        0
    );

    // Reset cleanup: every live managed stream is freed and unknown afterwards.
    let id = managed::create_managed_stream();
    assert!(managed::managed_stream_exists(id));
    assert_eq!(managed::push_managed_stream(id, payload), payload.len());
    assert_eq!(managed::clear_managed_streams(), 1);
    assert!(!managed::managed_stream_exists(id));
    assert_eq!(managed::push_managed_stream(id, payload), 0);
    assert!(managed::pop_managed_stream(id, 64).is_empty());
}

#[test]
fn entrance_begin_excludes_lease_interfaces_and_ips_and_does_not_refreeze() {
    let interfaces = if_addrs::get_if_addrs().expect("interfaces");
    let Some(iface) = interfaces.iter().find(|interface| !interface.is_loopback()) else {
        return;
    };
    let iface_name = iface.name.clone();
    let iface_ip = iface.ip();

    let engine = Arc::new(NearbyEngine::new());
    assert!(
        engine
            .entrance_begin(Some(vec!["not-an-ip".to_string()]))
            .is_err()
    );
    assert!(!lock(&engine.state).entrance.is_restricted());

    // Register a lease directly (bypassing activate's restriction check) to
    // verify that existing lease interfaces are never frozen into the LAN set.
    let lease_spec = LeaseSpec {
        kind: PathKind::Direct,
        attempt_id: AttemptId::random(),
        path_epoch: 0,
        local_role: ControlRole::Sender,
        expected_fingerprint: "A".repeat(64),
        remote: RouteEndpoint::Tcp {
            host: "192.0.2.1".to_string(),
            port: 53318,
        },
        local: None,
        expires_at_ms: None,
        network_ref: None,
        local_addresses: vec![],
        interface_name: Some(iface_name.clone()),
    };
    {
        let mut state = lock(&engine.state);
        state
            .leases
            .register(lease_spec, now_ms())
            .expect("register lease");
    }
    let generation = engine.entrance_begin(Some(vec![])).expect("begin entrance");
    {
        let state = lock(&engine.state);
        assert_eq!(
            state.entrance.classify(iface_ip),
            EntranceKind::NearbyUnbound,
            "lease interface must be excluded from frozen LAN IPs"
        );
    }
    // Already restricted: repeat begin returns the same generation without
    // freezing a new excluded set.
    let generation_again = engine
        .entrance_begin(Some(vec![iface_ip.to_string()]))
        .expect("second begin");
    assert_eq!(generation_again, generation);
    {
        let mut state = lock(&engine.state);
        let lease_id = state.leases.all_active()[0].id;
        state.leases.release(lease_id).unwrap();
    }
    assert!(engine.entrance_end(generation));
    assert!(!engine.entrance_end(generation));

    // Explicit excluded_ips and local_addresses entries are also excluded.
    let other_iface = interfaces
        .iter()
        .find(|interface| !interface.is_loopback() && interface.ip() != iface_ip);
    let target_ip = other_iface
        .map(|interface| interface.ip())
        .unwrap_or(iface_ip);
    let engine2 = Arc::new(NearbyEngine::new());
    let lease_spec = LeaseSpec {
        kind: PathKind::Hotspot,
        attempt_id: AttemptId::random(),
        path_epoch: 0,
        local_role: ControlRole::Receiver,
        expected_fingerprint: "B".repeat(64),
        remote: RouteEndpoint::Tcp {
            host: "192.0.2.2".to_string(),
            port: 53318,
        },
        local: None,
        expires_at_ms: None,
        network_ref: None,
        local_addresses: vec![target_ip],
        interface_name: None,
    };
    {
        let mut state = lock(&engine2.state);
        state
            .leases
            .register(lease_spec, now_ms())
            .expect("register hotspot lease");
    }
    let generation2 = engine2
        .entrance_begin(Some(vec![iface_ip.to_string()]))
        .expect("begin with exclusions");
    {
        let state = lock(&engine2.state);
        assert_eq!(
            state.entrance.classify(target_ip),
            EntranceKind::NearbyUnbound
        );
        assert_eq!(
            state.entrance.classify(iface_ip),
            EntranceKind::NearbyUnbound
        );
    }
    {
        let mut state = lock(&engine2.state);
        let lease_id = state.leases.all_active()[0].id;
        state.leases.release(lease_id).unwrap();
    }
    assert!(engine2.entrance_end(generation2));
}

fn direct_lease(
    remote_port: u16,
    local: Option<RouteEndpoint>,
    local_addresses: Vec<String>,
) -> (RouteLease, LeaseMeta) {
    let attempt_id = AttemptId::random();
    let remote = RouteEndpoint::Tcp {
        host: "127.0.0.1".to_string(),
        port: remote_port,
    };
    let spec = LeaseSpec {
        kind: PathKind::Direct,
        attempt_id,
        path_epoch: 0,
        local_role: ControlRole::Sender,
        expected_fingerprint: "A".repeat(64),
        remote: remote.clone(),
        local,
        expires_at_ms: None,
        network_ref: None,
        local_addresses: vec![],
        interface_name: None,
    };
    let lease = RouteLease {
        id: LeaseId(7),
        generation: 0,
        spec,
        state: LeaseState::Active,
        created_at_ms: 0,
        bound: false,
    };
    let meta = LeaseMeta {
        engine_generation: 0,
        attempt_id,
        kind: PathKind::Direct,
        remote,
        local_addresses,
        interface_name: None,
        managed_stream_id: None,
        expires_at_ms: Some(1_000),
    };
    (lease, meta)
}

#[tokio::test]
async fn direct_loopback_parallel_connections_ignore_fixed_local_port() {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind listener");
    let dest_port = listener.local_addr().unwrap().port();
    let (lease, meta) = direct_lease(
        dest_port,
        Some(RouteEndpoint::Tcp {
            host: "127.0.0.1".to_string(),
            port: dest_port,
        }),
        vec![format!("127.0.0.1:{dest_port}")],
    );

    let first = direct::dial_tcp(&lease, &meta, "127.0.0.1", dest_port)
        .await
        .expect("first dial");
    let _accepted_first = listener.accept().await.expect("accept first");
    let (result_a, result_b) = tokio::join!(
        direct::dial_tcp(&lease, &meta, "127.0.0.1", dest_port),
        direct::dial_tcp(&lease, &meta, "127.0.0.1", dest_port),
    );
    let second = result_a.expect("parallel dial a");
    let third = result_b.expect("parallel dial b");
    let _accepted_second = listener.accept().await.expect("accept second");
    let _accepted_third = listener.accept().await.expect("accept third");

    for stream in [first, second, third] {
        assert_eq!(
            stream.peer_addr().unwrap().port(),
            dest_port,
            "destination port must stay unchanged"
        );
        assert_ne!(
            stream.local_addr().unwrap().port(),
            dest_port,
            "fixed local port must be ignored in favor of kernel allocation"
        );
    }
}

#[tokio::test]
async fn direct_non_loopback_without_binding_is_rejected() {
    let (mut lease, mut meta) = direct_lease(443, None, vec![]);
    lease.spec.remote = RouteEndpoint::Tcp {
        host: "192.0.2.1".to_string(),
        port: 443,
    };
    meta.remote = lease.spec.remote.clone();
    let error = direct::dial_tcp(&lease, &meta, "192.0.2.1", 443)
        .await
        .expect_err("binding is required");
    assert!(
        matches!(error, DirectHttpError::Config(ref code) if code == "network_binding_required"),
        "unexpected error: {error:?}"
    );
}

#[test]
fn local_bind_address_parses_scoped_addresses_with_port_zero() {
    let remote_v6: SocketAddr = "[fe80::2%5]:53318".parse().unwrap();
    let (mut lease, mut meta) = direct_lease(0, None, vec!["[fe80::1%7]:9999".to_string()]);
    lease.spec.remote = RouteEndpoint::Tcp {
        host: "fe80::2%5".to_string(),
        port: 53318,
    };
    meta.remote = lease.spec.remote.clone();
    let bind = direct::local_bind_address(&lease, &meta, remote_v6)
        .unwrap()
        .expect("local bind address");
    assert_eq!(bind.port(), 0);
    match bind {
        SocketAddr::V6(v6) => {
            assert_eq!(v6.ip(), &"fe80::1".parse::<Ipv6Addr>().unwrap());
            assert_eq!(v6.scope_id(), 7);
        }
        SocketAddr::V4(_) => panic!("expected IPv6 bind address"),
    }

    let remote_v4: SocketAddr = "127.0.0.1:1234".parse().unwrap();
    let (lease4, meta4) = direct_lease(
        1234,
        Some(RouteEndpoint::Tcp {
            host: "127.0.0.1".to_string(),
            port: 9876,
        }),
        vec![],
    );
    let bind4 = direct::local_bind_address(&lease4, &meta4, remote_v4)
        .unwrap()
        .expect("v4 bind address");
    assert_eq!(bind4.port(), 0);
    assert_eq!(bind4.ip(), "127.0.0.1".parse::<IpAddr>().unwrap());
}

#[tokio::test]
async fn lease_activation_validates_endpoint_and_maps_addresses() {
    let engine = Arc::new(NearbyEngine::new());
    engine.entrance_begin(None).expect("begin entrance");
    let sender_fp = "B".repeat(64);

    let mut bad = lease_spec("direct", "sender", sender_fp.clone());
    bad.remote = NearbyEndpointSpec::Tcp {
        host: "not-an-ip".to_string(),
        port: 53318,
    };
    assert_eq!(engine.activate_lease(bad).unwrap_err(), "invalid_endpoint");

    let mut zero_port = lease_spec("direct", "sender", sender_fp.clone());
    zero_port.remote = NearbyEndpointSpec::Tcp {
        host: "127.0.0.1".to_string(),
        port: 0,
    };
    assert_eq!(
        engine.activate_lease(zero_port).unwrap_err(),
        "invalid_endpoint"
    );

    let mut bad_local = lease_spec("direct", "sender", sender_fp.clone());
    bad_local.local_addresses = Some(vec!["not-an-address".to_string()]);
    assert_eq!(
        engine.activate_lease(bad_local).unwrap_err(),
        "invalid_local_address"
    );

    let mut good = lease_spec("direct", "sender", sender_fp.clone());
    good.local_addresses = Some(vec![
        "127.0.0.1:53318".to_string(),
        "127.0.0.1".to_string(),
        "[::1%1]:9".to_string(),
    ]);
    good.interface_name = Some("lo".to_string());
    let lease_id = parse_lease_id(&engine.activate_lease(good).expect("activate")).unwrap();
    {
        let state = lock(&engine.state);
        let lease = state.leases.get(LeaseId(lease_id)).expect("lease");
        assert_eq!(
            lease.spec.local_addresses,
            vec![
                "127.0.0.1".parse::<IpAddr>().unwrap(),
                "::1".parse::<IpAddr>().unwrap()
            ]
        );
        assert_eq!(lease.spec.interface_name.as_deref(), Some("lo"));
    }

    // bind_expect local_addr parsing and verification.
    assert_eq!(
        engine
            .bind_expect(
                AttemptId::random(),
                0,
                sender_fp.clone(),
                Some(1),
                Some("garbage".to_string())
            )
            .unwrap_err(),
        "invalid_address"
    );
    let attempt_id = AttemptId::random();
    engine
        .bind_expect(
            attempt_id,
            0,
            sender_fp.clone(),
            Some(60_000),
            Some("127.0.0.1".to_string()),
        )
        .expect("bind expectation");
    let receiver_fp = "A".repeat(64);
    let ticket = engine
        .issue_grant(attempt_id, 0, &receiver_fp, &sender_fp)
        .expect("grant");
    let request = BindRequest {
        v: 1,
        attempt_id: attempt_id.to_base64url(),
        path_epoch: 0,
        ticket,
        sender_port: Some(60_000),
        reverse_stream_id: None,
    };
    let make_ctx = |local_addr: &str| BindContext {
        local_fp: receiver_fp.clone(),
        remote_fp: sender_fp.clone(),
        remote_addr: Some("127.0.0.1:40000".parse().unwrap()),
        local_addr: Some(local_addr.parse().unwrap()),
        lease_id: LeaseId(lease_id),
        lease_bindable: true,
        now_ms: now_ms(),
    };
    {
        let mut state = lock(&engine.state);
        let NearbyServerState { bind, grants, .. } = &mut *state;
        let rejected = bind.bind(&request, &make_ctx("192.168.1.9:40000"), grants);
        assert!(matches!(rejected, BindOutcome::Rejected { status: 403 }));
    }
    {
        let mut state = lock(&engine.state);
        let NearbyServerState { bind, grants, .. } = &mut *state;
        let accepted = bind.bind(&request, &make_ctx("127.0.0.1:40001"), grants);
        assert!(matches!(accepted, BindOutcome::Bound { .. }));
    }
}

#[tokio::test]
async fn grant_and_bind_expect_failures_are_explicit_and_reset_revokes() {
    let engine = Arc::new(NearbyEngine::new());
    let attempt_id = AttemptId::random();
    let receiver_fp = "A".repeat(64);
    let sender_fp = "B".repeat(64);

    assert_eq!(
        engine
            .bind_expect(
                attempt_id,
                0,
                sender_fp.clone(),
                None,
                Some("bad-address".to_string())
            )
            .unwrap_err(),
        "invalid_address"
    );
    assert_eq!(
        engine
            .issue_grant(attempt_id, 0, "bad", &sender_fp)
            .unwrap_err(),
        "invalid_fingerprint"
    );
    assert_eq!(lock(&engine.state).grants.len(), 0);

    let ticket_text = engine
        .issue_grant(attempt_id, 0, &receiver_fp, &sender_fp)
        .expect("issue grant");
    let ticket = Ticket::from_base64url(&ticket_text).expect("ticket");
    let key = GrantKey {
        attempt_id,
        path_epoch: 0,
        receiver_fp,
        sender_fp,
    };
    assert_eq!(
        lock(&engine.state)
            .grants
            .check(&ticket, &key, now_ms())
            .expect("fresh grant"),
        GrantStatus::Fresh
    );
    engine.entrance_begin(None).expect("begin entrance");
    engine.reset().expect("reset");
    assert_eq!(lock(&engine.state).grants.len(), 0);
    assert!(
        lock(&engine.state)
            .grants
            .check(&ticket, &key, now_ms())
            .is_err()
    );
}

#[test]
fn shared_server_state_is_always_available() {
    assert!(Arc::ptr_eq(&shared_server_state(), &global().state));
}

#[tokio::test]
async fn event_bus_bounds_slow_consumer_and_keeps_terminals() {
    let engine = Arc::new(NearbyEngine::new());
    let mut rx = engine.events.subscribe();
    for _ in 0..400 {
        engine.emit(NearbyEngineEvent::ControlMessage {
            control_id: "c-fake".to_string(),
            envelope_json: "{}".to_string(),
        });
    }
    engine.emit(NearbyEngineEvent::DirectUploadFinished { task_id: 99 });

    let mut messages = 0usize;
    let mut finished = 0usize;
    while let Some(event) = rx.recv().await {
        match event {
            NearbyEngineEvent::ControlMessage { control_id, .. } if control_id == "c-fake" => {
                messages += 1;
            }
            NearbyEngineEvent::DirectUploadFinished { task_id: 99 } => finished += 1,
            _ => {}
        }
        if messages >= 256 && finished == 1 {
            break;
        }
    }
    assert_eq!(messages, 256, "normal queue must stay bounded at 256");
    assert_eq!(finished, 1, "terminal event must not be lost");
}

#[tokio::test]
async fn event_bus_coalesces_progress_and_delivers_terminal_once() {
    let engine = Arc::new(NearbyEngine::new());
    let mut rx = engine.events.subscribe();
    for step in 1..=100 {
        engine.emit(NearbyEngineEvent::DirectUploadProgress {
            task_id: 7,
            fraction: step as f64 / 100.0,
        });
    }
    engine.emit(NearbyEngineEvent::DirectUploadFinished { task_id: 7 });

    let first = rx.recv().await.expect("progress event");
    match first {
        NearbyEngineEvent::DirectUploadProgress { task_id, fraction } => {
            assert_eq!(task_id, 7);
            assert!((fraction - 1.0).abs() < 1e-9, "latest fraction wins");
        }
        other => panic!("unexpected event: {other:?}"),
    }
    let second = rx.recv().await.expect("terminal event");
    assert!(matches!(
        second,
        NearbyEngineEvent::DirectUploadFinished { task_id: 7 }
    ));
}

#[tokio::test]
async fn event_bus_control_overflow_closes_session_with_backpressure() {
    let engine = Arc::new(NearbyEngine::new());
    configure_with_generated(&engine);
    let mut rx = engine.events.subscribe();
    let control_id = control::create_control(&engine, "sender", "gatt", None, true, None)
        .expect("create control");
    for index in 0..=256 {
        engine.emit(NearbyEngineEvent::ControlMessage {
            control_id: control_id.clone(),
            envelope_json: format!("{index}"),
        });
    }

    let deadline = Instant::now() + Duration::from_secs(5);
    let closed_reason = loop {
        let event = tokio::time::timeout_at(deadline, rx.recv())
            .await
            .expect("timeout waiting for control closed")
            .expect("event");
        if let NearbyEngineEvent::ControlClosed {
            control_id: id,
            reason,
        } = event
            && id == control_id
        {
            break reason;
        }
    };
    assert_eq!(closed_reason, "backpressure");
    let cleanup_deadline = Instant::now() + Duration::from_secs(2);
    while lock(&engine.controls).contains_key(&control_id) {
        assert!(Instant::now() < cleanup_deadline, "control handle leaked");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

struct LossyLink {
    transmitted: usize,
    held: Option<Vec<u8>>,
}

impl LossyLink {
    fn new() -> Self {
        Self {
            transmitted: 0,
            held: None,
        }
    }

    fn deliver(&mut self, frame: Vec<u8>) -> Vec<Vec<u8>> {
        let index = self.transmitted;
        self.transmitted += 1;
        // Drop the first transmission of two frames to force retransmission.
        if index == 2 || index == 13 {
            return Vec::new();
        }
        // Duplicate some frames.
        if index % 5 == 2 {
            return vec![frame.clone(), frame];
        }
        // Reorder adjacent transmissions.
        if index % 4 == 1 {
            if let Some(held) = self.held.take() {
                return vec![frame, held];
            }
            self.held = Some(frame);
            return Vec::new();
        }
        if let Some(held) = self.held.take() {
            vec![frame, held]
        } else {
            vec![frame]
        }
    }
}

#[tokio::test]
async fn aware_control_reliable_framing_survives_loss_reorder_and_duplicates() {
    let (identity_a, fingerprint_a) = test_identity();
    let (identity_b, fingerprint_b) = test_identity();
    let engine_a = Arc::new(NearbyEngine::new());
    *lock(&engine_a.identity) = Some(identity_a);
    let engine_b = Arc::new(NearbyEngine::new());
    *lock(&engine_b.identity) = Some(identity_b);
    let mut rx_a = engine_a.events.subscribe();
    let mut rx_b = engine_b.events.subscribe();

    // 48 byte total frames => 34 byte payload, not dividing TLS records evenly.
    let control_a = control::create_control(
        &engine_a,
        "sender",
        "aware",
        Some(fingerprint_b.clone()),
        true,
        Some(48),
    )
    .expect("create aware client");
    let control_b = control::create_control(
        &engine_b,
        "receiver",
        "aware",
        Some(fingerprint_a.clone()),
        false,
        Some(48),
    )
    .expect("create aware server");
    // Invalid frame limits are rejected explicitly.
    assert_eq!(
        control::create_control(&engine_a, "sender", "aware", None, true, Some(14)).unwrap_err(),
        "invalid_max_message_size"
    );

    let attempt_id = AttemptId::random().to_base64url();
    let rid = AttemptId::random().to_base64url();
    let hello = serde_json::json!({
        "type": "Hello",
        "role": "sender",
        "rid": rid,
        "capabilities": 1,
        "pairing": "none",
        "stream": "aware",
        "attemptId": attempt_id,
        "pathEpoch": 0,
    })
    .to_string();
    let confirm = serde_json::json!({
        "type": "Confirm",
        "attemptId": attempt_id,
        "pathEpoch": 0,
    })
    .to_string();

    let mut link_a = LossyLink::new();
    let mut link_b = LossyLink::new();
    let mut a_handshake = false;
    let mut b_handshake = false;
    let mut b_saw_hello = false;
    let mut a_saw_confirm = false;
    let mut hello_task: Option<tokio::task::JoinHandle<Result<u32, String>>> = None;
    let mut confirm_task: Option<tokio::task::JoinHandle<Result<u32, String>>> = None;
    let deadline = Instant::now() + Duration::from_secs(15);

    loop {
        tokio::select! {
            event = rx_a.recv() => match event {
                Some(NearbyEngineEvent::ControlOutbound { control_id, data, .. }) if control_id == control_a => {
                    for frame in link_a.deliver(data) {
                        control::feed_control(&engine_b, &control_b, &frame).expect("feed aware b");
                    }
                }
                Some(NearbyEngineEvent::ControlHandshake { control_id, peer_fingerprint }) if control_id == control_a => {
                    assert_eq!(peer_fingerprint, fingerprint_b);
                    a_handshake = true;
                }
                Some(NearbyEngineEvent::ControlMessage { control_id, envelope_json }) if control_id == control_a => {
                    let value: Value = serde_json::from_str(&envelope_json).expect("envelope json");
                    assert_eq!(value["type"], "Confirm");
                    assert_eq!(value["attemptId"], attempt_id);
                    assert_eq!(value["pathEpoch"], 0);
                    a_saw_confirm = true;
                }
                Some(NearbyEngineEvent::ControlClosed { control_id, reason }) if control_id == control_a => {
                    panic!("aware client closed early: {reason}");
                }
                _ => {}
            },
            event = rx_b.recv() => match event {
                Some(NearbyEngineEvent::ControlOutbound { control_id, data, .. }) if control_id == control_b => {
                    for frame in link_b.deliver(data) {
                        control::feed_control(&engine_a, &control_a, &frame).expect("feed aware a");
                    }
                }
                Some(NearbyEngineEvent::ControlHandshake { control_id, peer_fingerprint }) if control_id == control_b => {
                    assert_eq!(peer_fingerprint, fingerprint_a);
                    b_handshake = true;
                }
                Some(NearbyEngineEvent::ControlMessage { control_id, envelope_json }) if control_id == control_b => {
                    let value: Value = serde_json::from_str(&envelope_json).expect("envelope json");
                    assert_eq!(value["type"], "Hello");
                    assert_eq!(value["attemptId"], attempt_id);
                    assert_eq!(value["pathEpoch"], 0);
                    b_saw_hello = true;
                }
                Some(NearbyEngineEvent::ControlClosed { control_id, reason }) if control_id == control_b => {
                    panic!("aware server closed early: {reason}");
                }
                _ => {}
            },
            _ = tokio::time::sleep(Duration::from_millis(10)) => {}
        }

        assert!(
            Instant::now() < deadline,
            "aware handshake timeout (a_hs={a_handshake}, b_hs={b_handshake}, b_hello={b_saw_hello}, a_confirm={a_saw_confirm}, hello_started={}, hello_done={:?}, confirm_done={:?})",
            hello_task.is_some(),
            hello_task.as_ref().map(|task| task.is_finished()),
            confirm_task.as_ref().map(|task| task.is_finished()),
        );
        if a_handshake && b_handshake && hello_task.is_none() {
            let engine = engine_a.clone();
            let control_id = control_a.clone();
            let message = hello.clone();
            hello_task = Some(tokio::spawn(async move {
                control::send_control(&engine, &control_id, message).await
            }));
        }
        if b_saw_hello && confirm_task.is_none() {
            let engine = engine_b.clone();
            let control_id = control_b.clone();
            let message = confirm.clone();
            confirm_task = Some(tokio::spawn(async move {
                control::send_control(&engine, &control_id, message).await
            }));
        }
        if a_handshake && b_handshake && b_saw_hello && a_saw_confirm {
            break;
        }
    }

    hello_task
        .expect("hello task")
        .await
        .expect("join hello")
        .expect("send hello over aware");
    confirm_task
        .expect("confirm task")
        .await
        .expect("join confirm")
        .expect("send confirm over aware");

    control::close_control(&engine_a, &control_a).expect("close a");
    control::close_control(&engine_b, &control_b).expect("close b");
    let cleanup_deadline = Instant::now() + Duration::from_secs(5);
    while lock(&engine_a.controls).contains_key(&control_a)
        || lock(&engine_b.controls).contains_key(&control_b)
    {
        assert!(
            Instant::now() < cleanup_deadline,
            "aware control cleanup timeout"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

impl std::fmt::Debug for NearbyEngineEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Bound {
                attempt_id,
                lease_id,
                ..
            } => f
                .debug_struct("Bound")
                .field("attempt_id", attempt_id)
                .field("lease_id", lease_id)
                .finish(),
            Self::ControlOutbound { control_id, .. } => f
                .debug_struct("ControlOutbound")
                .field("control_id", control_id)
                .finish(),
            Self::ControlOutboundWritten { control_id, seq } => f
                .debug_struct("ControlOutboundWritten")
                .field("control_id", control_id)
                .field("seq", seq)
                .finish(),
            Self::ControlHandshake { control_id, .. } => f
                .debug_struct("ControlHandshake")
                .field("control_id", control_id)
                .finish(),
            Self::ControlMessage { control_id, .. } => f
                .debug_struct("ControlMessage")
                .field("control_id", control_id)
                .finish(),
            Self::ControlClosed { control_id, reason } => f
                .debug_struct("ControlClosed")
                .field("control_id", control_id)
                .field("reason", reason)
                .finish(),
            Self::DirectUploadProgress { task_id, fraction } => f
                .debug_struct("DirectUploadProgress")
                .field("task_id", task_id)
                .field("fraction", fraction)
                .finish(),
            Self::DirectUploadFinished { task_id } => f
                .debug_struct("DirectUploadFinished")
                .field("task_id", task_id)
                .finish(),
            Self::DirectUploadFailed { task_id, error } => f
                .debug_struct("DirectUploadFailed")
                .field("task_id", task_id)
                .field("error", error)
                .finish(),
        }
    }
}

#[tokio::test]
async fn lease_max_ttl_renewal_and_entrance_end_purges_expired_leases() {
    let engine = Arc::new(NearbyEngine::new());
    engine.set_max_lease_ttl_ms(Some(1_000));
    let generation = engine.entrance_begin(None).expect("begin entrance");
    let sender_fp = "B".repeat(64);
    let lease_id_text = engine
        .activate_lease(lease_spec("direct", "sender", sender_fp))
        .expect("activate lease");
    let lease_id = parse_lease_id(&lease_id_text).unwrap();
    let now = now_ms();
    let effective = {
        let state = lock(&engine.state);
        state
            .leases
            .get(LeaseId(lease_id))
            .expect("lease")
            .spec
            .expires_at_ms
    };
    let effective = effective.expect("missing expiry must be clamped to max TTL");
    assert!(effective > now);
    assert!(effective <= now + 1_000 + 50);
    assert_eq!(
        engine.lease_meta(lease_id).unwrap().expires_at_ms,
        Some(effective)
    );
    assert!(
        !engine.entrance_end(generation),
        "active lease keeps entrance restricted"
    );

    let renewed = engine
        .renew_lease(lease_id)
        .expect("renew")
        .expect("renewed expiry");
    assert!(renewed >= effective);
    assert_eq!(
        engine.lease_meta(lease_id).unwrap().expires_at_ms,
        Some(renewed)
    );

    // Simulated timeout: prune reclaims the lease, its metadata and the bound
    // link, so the entrance can end without waiting for another request.
    engine.prune_aux(renewed + 1);
    {
        let state = lock(&engine.state);
        assert_eq!(
            state.leases.get(LeaseId(lease_id)).unwrap().state,
            LeaseState::Released
        );
        assert_eq!(state.leases.active_count(), 0);
    }
    assert!(engine.lease_meta(lease_id).is_none());
    assert!(lock(&engine.aux).lease_meta.is_empty());
    assert!(engine.entrance_end(generation));

    // Retention of attempt/ticket metadata is bounded by its own TTL.
    engine.prune_aux(now + TRACKED_ATTEMPT_TTL_MS + 10_000);
    let aux = lock(&engine.aux);
    assert!(aux.tracked_attempts.is_empty());
    assert!(aux.issued_tickets.is_empty());
    drop(aux);

    // entrance_end itself purges an expired lease even without an explicit
    // prune call or timeout traffic.
    let engine2 = Arc::new(NearbyEngine::new());
    engine2.set_max_lease_ttl_ms(Some(20));
    let generation2 = engine2.entrance_begin(None).expect("begin entrance 2");
    let lease_id2 = parse_lease_id(
        &engine2
            .activate_lease(lease_spec("direct", "sender", "C".repeat(64)))
            .expect("activate lease 2"),
    )
    .unwrap();
    tokio::time::sleep(Duration::from_millis(40)).await;
    assert!(engine2.entrance_end(generation2));
    assert_eq!(
        lock(&engine2.state)
            .leases
            .get(LeaseId(lease_id2))
            .unwrap()
            .state,
        LeaseState::Released
    );
}

#[tokio::test]
async fn aux_tables_prune_by_ttl_and_released_leases() {
    let engine = Arc::new(NearbyEngine::new());
    engine.set_max_lease_ttl_ms(Some(1_000));
    let generation = engine.entrance_begin(None).expect("begin entrance");
    let receiver_fp = "A".repeat(64);
    let sender_fp = "B".repeat(64);
    let attempt_a = AttemptId::random();
    let attempt_b = AttemptId::random();

    engine
        .bind_expect(
            attempt_b,
            0,
            sender_fp.clone(),
            Some(60_000),
            Some("127.0.0.1".to_string()),
        )
        .expect("bind expect");
    engine
        .issue_grant(attempt_b, 0, &receiver_fp, &sender_fp)
        .expect("issue grant");
    let mut spec = lease_spec("direct", "sender", sender_fp);
    spec.attempt_id = attempt_a.to_base64url();
    let lease_id = parse_lease_id(&engine.activate_lease(spec).expect("activate")).unwrap();
    {
        let aux = lock(&engine.aux);
        assert_eq!(aux.lease_meta.len(), 1);
        assert!(aux.tracked_attempts.contains_key(&attempt_a));
        assert!(aux.tracked_attempts.contains_key(&attempt_b));
        assert_eq!(aux.issued_tickets.len(), 1);
        assert!(aux.lease_meta[&lease_id].expires_at_ms.is_some());
    }
    assert_eq!(lock(&engine.state).bind.expectation_len(), 1);

    let future = now_ms() + TRACKED_ATTEMPT_TTL_MS + 10_000;
    engine.prune_aux(future);
    {
        let state = lock(&engine.state);
        assert_eq!(state.grants.len(), 0);
        assert_eq!(state.leases.active_count(), 0);
        assert_eq!(state.bind.expectation_len(), 0);
        assert!(state.bind.current().is_none());
    }
    {
        let aux = lock(&engine.aux);
        assert!(aux.lease_meta.is_empty());
        assert!(aux.tracked_attempts.is_empty());
        assert!(aux.issued_tickets.is_empty());
    }
    assert!(engine.entrance_end(generation));
}

#[tokio::test]
async fn bound_events_flow_through_unified_event_bus_and_snapshot_replays() {
    let engine = Arc::new(NearbyEngine::new());
    attach_bound_observer(&engine);
    engine.set_max_lease_ttl_ms(Some(60_000));
    let _generation = engine.entrance_begin(None).expect("begin entrance");
    let receiver_fp = "A".repeat(64);
    let sender_fp = "B".repeat(64);
    let lease_id_text = engine
        .activate_lease(lease_spec("direct", "receiver", sender_fp.clone()))
        .expect("activate lease");
    let lease_id = parse_lease_id(&lease_id_text).unwrap();
    let attempt_id = AttemptId::random();
    engine
        .bind_expect(
            attempt_id,
            0,
            sender_fp.clone(),
            Some(60_000),
            Some("127.0.0.1".to_string()),
        )
        .expect("bind expect");
    let ticket = engine
        .issue_grant(attempt_id, 0, &receiver_fp, &sender_fp)
        .expect("issue grant");
    let mut sub = engine.events.subscribe();
    assert!(engine.bound_snapshot().is_none());

    let link = {
        let mut state = lock(&engine.state);
        let request = BindRequest {
            v: 1,
            attempt_id: attempt_id.to_base64url(),
            path_epoch: 0,
            ticket: ticket.clone(),
            sender_port: Some(60_000),
            reverse_stream_id: None,
        };
        let ctx = BindContext {
            local_fp: receiver_fp.clone(),
            remote_fp: sender_fp.clone(),
            remote_addr: Some("127.0.0.1:40000".parse().unwrap()),
            local_addr: Some("127.0.0.1:50000".parse().unwrap()),
            lease_id: LeaseId(lease_id),
            lease_bindable: true,
            now_ms: now_ms(),
        };
        let NearbyServerState { bind, grants, .. } = &mut *state;
        match bind.bind(&request, &ctx, grants) {
            BindOutcome::Bound { link, replay, .. } => {
                assert!(!replay);
                link
            }
            other => panic!("expected bound, got {other:?}"),
        }
    };

    // A regular event emitted before the bind publish must be delivered first
    // to every subscriber: Bound now shares the unified ordered queue.
    engine.emit(NearbyEngineEvent::DirectUploadFailed {
        task_id: 7,
        error: "status_500".to_string(),
    });
    lock(&engine.state).publish_bound(link);

    match sub.recv().await {
        Some(NearbyEngineEvent::DirectUploadFailed { task_id, error }) => {
            assert_eq!(task_id, 7);
            assert_eq!(error, "status_500");
        }
        other => panic!("expected DirectUploadFailed first, got {other:?}"),
    }
    match sub.recv().await {
        Some(NearbyEngineEvent::Bound {
            attempt_id: event_attempt,
            path_epoch,
            peer_fingerprint,
            lease_id: event_lease,
            sender_port,
            ..
        }) => {
            assert_eq!(event_attempt, attempt_id.to_base64url());
            assert_eq!(path_epoch, 0);
            assert_eq!(peer_fingerprint, sender_fp);
            assert_eq!(event_lease, lease_id_text);
            assert_eq!(sender_port, Some(60_000));
        }
        other => panic!("expected Bound second, got {other:?}"),
    }
    assert!(
        tokio::time::timeout(Duration::from_millis(10), sub.recv())
            .await
            .is_err(),
        "Bound must be delivered exactly once"
    );

    match engine.bound_snapshot() {
        Some(NearbyEngineEvent::Bound {
            attempt_id: snap_attempt,
            lease_id: snap_lease,
            ..
        }) => {
            assert_eq!(snap_attempt, attempt_id.to_base64url());
            assert_eq!(snap_lease, lease_id_text);
        }
        other => panic!("expected bound snapshot, got {other:?}"),
    }

    engine.reset().expect("reset");
    assert!(engine.bound_snapshot().is_none());
    assert!(lock(&engine.state).bind.current().is_none());
}

#[tokio::test]
async fn control_outbound_carries_seq_and_last_and_records_carrier_write_confirmation() {
    let (identity_a, fingerprint_a) = test_identity();
    let (identity_b, fingerprint_b) = test_identity();
    let engine_a = Arc::new(NearbyEngine::new());
    *lock(&engine_a.identity) = Some(identity_a);
    let engine_b = Arc::new(NearbyEngine::new());
    *lock(&engine_b.identity) = Some(identity_b);
    let mut rx_a = engine_a.events.subscribe();
    let mut rx_b = engine_b.events.subscribe();

    let control_a = control::create_control(
        &engine_a,
        "sender",
        "gatt",
        Some(fingerprint_b.clone()),
        true,
        None,
    )
    .expect("create client control");
    let control_b = control::create_control(
        &engine_b,
        "receiver",
        "gatt",
        Some(fingerprint_a.clone()),
        false,
        None,
    )
    .expect("create server control");

    // 1. Complete the TLS handshake by relaying outbound TLS bytes as carrier
    //    bytes. Handshake chunks are not owned by a control message.
    let mut a_handshake = false;
    let mut b_handshake = false;
    let deadline = Instant::now() + Duration::from_secs(10);
    while !(a_handshake && b_handshake) {
        tokio::select! {
            event = rx_a.recv() => if let Some(NearbyEngineEvent::ControlOutbound { control_id, data, seq, last }) = event {
                assert_eq!(control_id, control_a);
                assert_eq!(seq, None, "handshake bytes carry no message seq");
                assert!(!last);
                control::feed_control(&engine_b, &control_b, &data).expect("feed b");
            } else if let Some(NearbyEngineEvent::ControlHandshake { control_id, .. }) = event {
                assert_eq!(control_id, control_a);
                a_handshake = true;
            },
            event = rx_b.recv() => if let Some(NearbyEngineEvent::ControlOutbound { control_id, data, seq, last }) = event {
                assert_eq!(control_id, control_b);
                assert_eq!(seq, None, "handshake bytes carry no message seq");
                assert!(!last);
                control::feed_control(&engine_a, &control_a, &data).expect("feed a");
            } else if let Some(NearbyEngineEvent::ControlHandshake { control_id, .. }) = event {
                assert_eq!(control_id, control_b);
                b_handshake = true;
            },
            _ = tokio::time::sleep(Duration::from_millis(10)) => {}
        }
        assert!(Instant::now() < deadline, "handshake timeout");
    }

    // 2. Send one control body; the returned seq must match the tagged chunks.
    let attempt_id = AttemptId::random().to_base64url();
    let hello = serde_json::json!({
        "type": "Hello",
        "role": "sender",
        "rid": AttemptId::random().to_base64url(),
        "capabilities": 1,
        "pairing": "none",
        "stream": "gatt",
        "attemptId": attempt_id,
        "pathEpoch": 0,
    })
    .to_string();
    let seq = control::send_control(&engine_a, &control_a, hello.clone())
        .await
        .expect("send Hello");
    assert_eq!(seq, 0, "first control message must use seq 0");

    let mut saw_last = false;
    let mut saw_message_at_peer = false;
    let send_deadline = Instant::now() + Duration::from_secs(10);
    while !(saw_last && saw_message_at_peer) {
        tokio::select! {
            event = rx_a.recv() => if let Some(NearbyEngineEvent::ControlOutbound { control_id, data, seq: chunk_seq, last }) = event {
                assert_eq!(control_id, control_a);
                match chunk_seq {
                    Some(tagged) => {
                        assert_eq!(tagged, seq, "tagged chunk must carry the sent message seq");
                        assert!(!saw_last, "no tagged chunk may follow the last chunk");
                        if last {
                            saw_last = true;
                        }
                    }
                    None => {
                        assert!(data.is_empty() || !saw_last, "untagged bytes cannot follow the final fragment");
                        // Untagged handshake/ticket bytes are still carrier
                        // bytes and must be delivered in order.
                    }
                }
                if !data.is_empty() {
                    control::feed_control(&engine_b, &control_b, &data).expect("feed b");
                }
            },
            event = rx_b.recv() => if let Some(NearbyEngineEvent::ControlMessage { control_id, envelope_json }) = event {
                assert_eq!(control_id, control_b);
                let value: Value = serde_json::from_str(&envelope_json).expect("envelope json");
                assert_eq!(value["type"], "Hello");
                assert_eq!(value["seq"], seq);
                saw_message_at_peer = true;
            },
            _ = tokio::time::sleep(Duration::from_millis(10)) => {}
        }
        assert!(
            Instant::now() < send_deadline,
            "seq/last tagging timeout (saw_last={saw_last}, peer={saw_message_at_peer})"
        );
    }

    // 3. Carrier write confirmation is recorded and emitted once per seq.
    control::confirm_outbound_written(&engine_a, &control_a, seq).expect("confirm write");
    let mut saw_receipt = false;
    let receipt_deadline = Instant::now() + Duration::from_secs(5);
    while !saw_receipt {
        match tokio::time::timeout(Duration::from_millis(200), rx_a.recv()).await {
            Ok(Some(NearbyEngineEvent::ControlOutboundWritten { control_id, seq: written })) => {
                assert_eq!(control_id, control_a);
                assert_eq!(written, seq);
                saw_receipt = true;
            }
            Ok(Some(_)) => {}
            _ => {}
        }
        assert!(Instant::now() < receipt_deadline, "receipt event timeout");
    }
    // Idempotent: repeating the confirmation succeeds without a new event.
    control::confirm_outbound_written(&engine_a, &control_a, seq).expect("repeat confirm");
    let mut duplicate = false;
    while let Ok(Some(event)) = tokio::time::timeout(Duration::from_millis(60), rx_a.recv()).await {
        if matches!(event, NearbyEngineEvent::ControlOutboundWritten { .. }) {
            duplicate = true;
        }
    }
    assert!(!duplicate, "duplicate confirmation must not emit again");
    assert_eq!(
        control::confirm_outbound_written(&engine_a, &control_a, 77).unwrap_err(),
        "unknown_control_seq"
    );

    control::close_control(&engine_a, &control_a).expect("close a");
    control::close_control(&engine_b, &control_b).expect("close b");
}
