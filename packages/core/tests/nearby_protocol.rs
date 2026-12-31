#![cfg(feature = "http")]

//! System-level checks across the nearby protocol modules: descriptor 鈫?//! control frames/sequence tracking 鈫?Aware datagram stream 鈫?grant 鈫?lease 鈫?//! bind 鈫?admission whitelist.

use localsend::nearby::admission::{is_path_allowed, EntranceKind, EntrancePolicy, ServerIngress};
use localsend::nearby::bind::{BindContext, BindExpectation, BindOutcome, BindRequest, BindTable};
use localsend::nearby::datagram::{DatagramStream, StreamEvent};
use localsend::nearby::descriptor::{Capabilities, DescriptorError, NearbyDescriptor, Rid, Roles};
use localsend::nearby::grant::{GrantKey, GrantStatus, GrantStore, Ticket};
use localsend::nearby::lease::{
    LeaseError, LeaseSpec, LeaseState, RouteEndpoint, RouteLeaseRegistry,
};
use localsend::nearby::wire::{
    decode_frame, encode_frame, AttemptId, ControlBody, ControlEnvelope, ControlRole, PairingMode,
    PathKind, SeqCheck, SeqTracker, StreamKind, WireError,
};

fn fp(byte: &str) -> String {
    byte.repeat(32)
}

fn envelope(
    attempt_id: AttemptId,
    path_epoch: u32,
    seq: u32,
    body: ControlBody,
) -> ControlEnvelope {
    ControlEnvelope {
        v: 1,
        body,
        attempt_id: attempt_id.to_base64url(),
        path_epoch,
        seq,
    }
}

#[test]
fn end_to_end_control_grant_lease_bind_and_admission() {
    // 1. Discovery descriptor round-trip.
    let rid = Rid::random();
    let descriptor = NearbyDescriptor::new(
        Roles::RECEIVE,
        Capabilities::GATT_CONTROL | Capabilities::AWARE_CONTROL | Capabilities::AWARE_DATA,
        rid,
    );
    let decoded = NearbyDescriptor::decode(&descriptor.encode()).unwrap();
    assert_eq!(decoded, descriptor);
    assert_eq!(decoded.marker().len(), 4);

    // 2. Control exchange with independent sequence trackers per direction.
    let attempt_id = AttemptId::random();
    let mut sender_seq = SeqTracker::new();
    let mut receiver_seq = SeqTracker::new();

    let hello = envelope(
        attempt_id,
        0,
        sender_seq.next_outgoing(),
        ControlBody::Hello {
            role: ControlRole::Sender,
            rid: rid.to_base64url(),
            capabilities: descriptor.capabilities.bits(),
            pairing: PairingMode::Aware,
            stream: StreamKind::Gatt,
        },
    );
    let hello_frame = encode_frame(&hello).unwrap();
    let hello_received = decode_frame(&hello_frame).unwrap();
    assert_eq!(hello_received, hello);
    assert_eq!(
        receiver_seq.check_incoming(hello_received.seq, &hello_frame),
        SeqCheck::New
    );
    assert_eq!(
        receiver_seq.check_incoming(hello_received.seq, &hello_frame),
        SeqCheck::Duplicate
    );
    assert_eq!(
        receiver_seq.check_incoming(hello_received.seq, b"tampered"),
        SeqCheck::Conflict
    );

    let confirm = envelope(
        attempt_id,
        0,
        receiver_seq.next_outgoing(),
        ControlBody::Confirm {},
    );
    let confirm_frame = encode_frame(&confirm).unwrap();
    assert_eq!(
        sender_seq.check_incoming(confirm.seq, &confirm_frame),
        SeqCheck::New
    );
    assert_eq!(decode_frame(&confirm_frame).unwrap(), confirm);

    // 3. Aware datagram stream transfers bytes and acknowledges.
    let mut aware_sender = DatagramStream::new(0x1111, 0);
    let mut aware_receiver = DatagramStream::new(0x2222, 0);
    let payload: Vec<u8> = (0..120u8).collect();
    aware_sender.queue_data(&payload).unwrap();
    let mut delivered = Vec::new();
    while let Some(frame) = aware_sender.poll_outgoing(0) {
        for event in aware_receiver.handle_incoming(&frame, 0).unwrap() {
            if let StreamEvent::Data(bytes) = event {
                delivered.extend_from_slice(&bytes);
            }
        }
    }
    assert_eq!(delivered, payload);
    let ack = aware_receiver.poll_outgoing(0).unwrap();
    aware_sender.handle_incoming(&ack, 1).unwrap();
    assert_eq!(aware_sender.next_deadline_ms(), None);

    // 4. Grant, lease and bind.
    let local_fp = fp("AA");
    let remote_fp = fp("BB");
    let mut grants = GrantStore::new();
    let key = GrantKey {
        attempt_id,
        path_epoch: 1,
        receiver_fp: local_fp.clone(),
        sender_fp: remote_fp.clone(),
    };
    let issued = grants.issue(key.clone(), 1_000);
    assert_eq!(issued.expires_at_ms, 61_000);

    let mut leases = RouteLeaseRegistry::new();
    let remote_endpoint = RouteEndpoint::Tcp {
        host: "fe80::2".into(),
        port: 4444,
    };
    let lease_id = leases
        .register(
            LeaseSpec {
                kind: PathKind::Aware,
                attempt_id,
                path_epoch: 1,
                local_role: ControlRole::Receiver,
                expected_fingerprint: remote_fp.clone(),
                remote: remote_endpoint.clone(),
                local: None,
                expires_at_ms: Some(61_000),
                network_ref: Some(9),
                local_addresses: vec!["192.168.1.10".parse().unwrap()],
                interface_name: Some("p2p-test0".to_string()),
            },
            1_000,
        )
        .unwrap();
    leases
        .check_outbound(lease_id, &remote_endpoint, &remote_fp, 1_001)
        .unwrap();

    let mut table = BindTable::new();
    table.expect(
        BindExpectation {
            attempt_id,
            path_epoch: 1,
            peer_fp: remote_fp.clone(),
            sender_port: Some(4444),
            local_addr: Some("192.168.1.10".parse().unwrap()),
        },
        0,
    );
    let body = format!(
        r#"{{"v":1,"attemptId":"{}","pathEpoch":1,"ticket":"{}","senderPort":4444}}"#,
        attempt_id.to_base64url(),
        issued.ticket.to_base64url()
    );
    let request = BindRequest::parse(body.as_bytes()).unwrap();
    let ctx = BindContext {
        local_fp: local_fp.clone(),
        remote_fp: remote_fp.clone(),
        remote_addr: Some("[fe80::1]:4444".parse().unwrap()),
        local_addr: Some("192.168.1.10:53317".parse().unwrap()),
        lease_id,
        lease_bindable: true,
        now_ms: 1_002,
    };
    let outcome = table.bind(&request, &ctx, &mut grants);
    let link = match outcome {
        BindOutcome::Bound {
            response,
            link,
            replay,
        } => {
            assert!(!replay);
            assert_eq!(response.v, 1);
            assert_eq!(response.attempt_id, attempt_id.to_base64url());
            assert_eq!(response.path_epoch, 1);
            link
        }
        BindOutcome::Rejected { status } => panic!("bind rejected: {status}"),
    };
    assert_eq!(link.lease_id, lease_id);
    assert_eq!(link.sender_port, Some(4444));
    assert_eq!(link.remote_fp, remote_fp);
    leases.mark_bound(lease_id, 1_003).unwrap();
    assert!(leases.get(lease_id).unwrap().bound);

    // Exact retry is an idempotent 200 replay.
    let mut replay_ctx = ctx.clone();
    replay_ctx.now_ms = 2_000;
    match table.bind(&request, &replay_ctx, &mut grants) {
        BindOutcome::Bound {
            link: replay_link,
            replay,
            ..
        } => {
            assert!(replay);
            assert_eq!(replay_link, link);
        }
        other => panic!("expected replay, got {other:?}"),
    }
    assert_eq!(
        grants.check(&issued.ticket, &key, 2_000),
        Ok(GrantStatus::Replay)
    );

    // 5. Admission policy and whitelist.
    let mut policy = EntrancePolicy::new();
    let lan_ip = "192.168.1.10".parse().unwrap();
    let temp_ip = "192.168.49.1".parse().unwrap();
    assert_eq!(policy.begin([lan_ip]), 1);
    assert_eq!(policy.classify(lan_ip), EntranceKind::Lan);
    assert_eq!(policy.classify(temp_ip), EntranceKind::NearbyUnbound);

    let ingress = ServerIngress::Nearby {
        attempt_id: attempt_id.to_base64url(),
        path_epoch: 1,
        peer_fingerprint: remote_fp.clone(),
        lease_id: lease_id.0,
    };
    assert!(is_path_allowed(
        &ingress,
        ControlRole::Receiver,
        "POST",
        "/api/localsend/v2/prepare-upload"
    ));
    assert!(is_path_allowed(
        &ingress,
        ControlRole::Receiver,
        "POST",
        "/api/localsend/v2/upload"
    ));
    assert!(is_path_allowed(
        &ingress,
        ControlRole::Receiver,
        "POST",
        "/api/localsend/v2/cancel"
    ));
    assert!(!is_path_allowed(
        &ingress,
        ControlRole::Sender,
        "POST",
        "/api/localsend/v2/prepare-upload"
    ));
    assert!(is_path_allowed(
        &ingress,
        ControlRole::Sender,
        "POST",
        "/api/localsend/v2/cancel"
    ));
    for blocked in [
        ("GET", "/api/localsend/v2/upload"),
        ("POST", "/api/localsend/v2/register"),
        ("POST", "/api/localsend/v2/info"),
        ("POST", "/api/localsend/v2/download"),
        ("POST", "/api/localsend/v2/prepare-download"),
        ("POST", "/api/localsend/v3/info"),
        ("POST", "/yolocalsend/nearby/v1/bind"),
        ("POST", "/"),
    ] {
        assert!(!is_path_allowed(
            &ingress,
            ControlRole::Receiver,
            blocked.0,
            blocked.1
        ));
    }

    // 6. Release and admission teardown.
    table.release(lease_id);
    assert!(table.current().is_none());
    leases.begin_closing(lease_id, 1_004).unwrap();
    leases.release(lease_id).unwrap();
    assert_eq!(leases.get(lease_id).unwrap().state, LeaseState::Released);
    assert_eq!(
        leases.check_outbound(lease_id, &remote_endpoint, &remote_fp, 1_005),
        Err(LeaseError::NotActive)
    );
    let new_generation = leases.invalidate_all();
    assert_eq!(new_generation, 1);
    assert!(policy.end(1));
    assert_eq!(policy.classify(temp_ip), EntranceKind::Lan);
}

#[test]
fn protocol_rejects_bad_descriptors_frames_and_bind_bodies() {
    let valid = NearbyDescriptor::new(Roles::SEND, Capabilities::GATT_CONTROL, Rid::random());
    let mut bytes = valid.encode();
    bytes[0] = 2;
    assert_eq!(
        NearbyDescriptor::decode(&bytes),
        Err(DescriptorError::Version)
    );
    bytes = valid.encode();
    bytes[1] = 0;
    assert_eq!(
        NearbyDescriptor::decode(&bytes),
        Err(DescriptorError::Roles)
    );

    let attempt_id = AttemptId::random();
    let oversized = envelope(
        attempt_id,
        0,
        0,
        ControlBody::Reject {
            reason: "x".repeat(9000),
        },
    );
    assert_eq!(encode_frame(&oversized), Err(WireError::FrameTooLarge));
    let mut prefix = Vec::new();
    prefix.extend_from_slice(&((8192u32 + 1).to_be_bytes()));
    assert_eq!(decode_frame(&prefix), Err(WireError::FrameTooLarge));

    let bad_hello = format!(
        r#"{{"v":1,"type":"Hello","role":"sender","rid":"short","capabilities":0,"pairing":"none","stream":"gatt","attemptId":"{}","pathEpoch":0,"seq":0}}"#,
        attempt_id.to_base64url()
    );
    let mut frame = (bad_hello.len() as u32).to_be_bytes().to_vec();
    frame.extend_from_slice(bad_hello.as_bytes());
    assert_eq!(decode_frame(&frame), Err(WireError::InvalidRid));

    let too_large_bind = vec![b'x'; 1025];
    assert_eq!(
        BindRequest::parse(&too_large_bind),
        Err(localsend::nearby::bind::BindError::PayloadTooLarge)
    );
    // Validate that a malformed body is a 400.
    assert_eq!(
        BindRequest::parse(b"{broken"),
        Err(localsend::nearby::bind::BindError::BadRequest)
    );
}

#[test]
fn aware_stream_ack_slides_window_and_close_propagates() {
    let mut sender = DatagramStream::new(100, 0);
    let mut receiver = DatagramStream::new(200, 0);

    // Fill the four frame window with five-byte payloads.
    for i in 0..4u8 {
        sender.queue_data(&[i; 5]).unwrap();
    }
    assert!(sender.queue_data(b"overflow").is_err());
    let mut frames = Vec::new();
    for _ in 0..4 {
        frames.push(sender.poll_outgoing(0).unwrap());
    }
    assert!(sender.poll_outgoing(0).is_none());

    // Deliver the first three and ack up to sequence 3.
    let mut events = Vec::new();
    for frame in &frames[..3] {
        events.extend(receiver.handle_incoming(frame, 0).unwrap());
    }
    assert_eq!(events.len(), 3);
    let ack = receiver.poll_outgoing(0).unwrap();
    sender.handle_incoming(&ack, 10).unwrap();

    sender.queue_data(b"next").unwrap();
    let next_frame = sender.poll_outgoing(10).unwrap();
    assert!(receiver
        .handle_incoming(&next_frame, 10)
        .unwrap()
        .is_empty());
    let received = receiver.handle_incoming(&frames[3], 10).unwrap();
    assert_eq!(
        received,
        vec![
            StreamEvent::Data(frames[3][14..].to_vec()),
            StreamEvent::Data(b"next".to_vec()),
        ]
    );

    // Closing the receiver propagates a Closed event and blocks further input.
    let mut closing = DatagramStream::new(300, 0);
    closing.close();
    let close_frame = closing.poll_outgoing(0).unwrap();
    assert!(closing.is_closed());
    let mut remote = DatagramStream::new(400, 0);
    assert_eq!(
        remote.handle_incoming(&close_frame, 0).unwrap(),
        vec![StreamEvent::Closed]
    );
    assert!(remote.is_closed());
}

#[test]
fn debug_output_redacts_secrets_across_modules() {
    let attempt_id = AttemptId::random();
    let ticket = Ticket::random();
    let ticket_text = ticket.to_base64url();

    let link_params = envelope(
        attempt_id,
        0,
        0,
        ControlBody::LinkParameters {
            path: PathKind::Hotspot,
            aware_passphrase: Some("AWARE-SECRET".into()),
            ssid: Some("SSID-SECRET".into()),
            passphrase: Some("WIFI-SECRET".into()),
            join_key: Some("JOIN-SECRET".into()),
            security_type: Some("wpa2".into()),
        },
    );
    let grant = envelope(
        attempt_id,
        0,
        1,
        ControlBody::Grant {
            ticket: ticket_text.clone(),
            expires_in_ms: Some(60_000),
        },
    );
    let bind = BindRequest {
        v: 1,
        attempt_id: attempt_id.to_base64url(),
        path_epoch: 0,
        ticket: ticket_text.clone(),
        sender_port: Some(5000),
        reverse_stream_id: None,
    };
    let all = format!("{link_params:?} {grant:?} {ticket:?} {bind:?}");
    assert!(all.contains("[REDACTED]"));
    for secret in [
        "AWARE-SECRET",
        "SSID-SECRET",
        "WIFI-SECRET",
        "JOIN-SECRET",
        ticket_text.as_str(),
    ] {
        assert!(!all.contains(secret), "debug output leaked {secret}: {all}");
    }
}
