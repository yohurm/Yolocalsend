//! Independent QA integration test: two real Rust endpoints wired over
//! loopback TLS.
//!
//! Receiver side: the production wildcard HTTP server with `ServerConfigV2.nearby`
//! configured (`NearbyServerState::set_configured_fingerprint`), an active
//! entrance restriction that freezes only a non-loopback LAN address (so
//! `127.0.0.1` classifies as a temporary nearby entrance), a registered
//! receiver lease whose `local_addresses` contains `127.0.0.1`, an issued grant
//! and a registered bind expectation.
//!
//! Sender side: the production `DirectHttpClient`, which opens a fresh TLS
//! connection for every request. The test exercises bind (200 + idempotent
//! replay + conflict), unbound/illegal route rejection (403), source isolation
//! (a different client certificate is refused), prepare-upload, two concurrent
//! uploads over parallel TLS connections, cancel and post-cancel rejection.

#![cfg(feature = "http")]

use bytes::Bytes;
use localsend::crypto::cert::{fingerprint_from_cert_der, generate_self_signed};
use localsend::http::dto_v2::{PrepareUploadRequestDtoV2, RegisterDtoV2};
use localsend::http::server::common::save::FileUploadTarget;
use localsend::http::server::v2::{PrepareUploadDecisionV2, ServerEventV2, SessionEndReasonV2};
use localsend::http::server::web::{WebConfig, WebMode};
use localsend::http::server::{start_with_port, ServerConfigV2, ServerHandle, TlsConfig};
use localsend::http::state::ClientInfo;
use localsend::model::discovery::ProtocolType;
use localsend::model::transfer::FileDto;
use localsend::nearby::admission::{lan_binding_for_ip, EntranceKind, ServerIngress};
use localsend::nearby::bind::{BindExpectation, BindRequest, BoundLink};
use localsend::nearby::direct::{tcp_connector, DirectHttpClient, DirectUpload};
use localsend::nearby::grant::{GrantKey, GrantStatus};
use localsend::nearby::lease::{LeaseId, LeaseSpec, RouteEndpoint};
use localsend::nearby::server_state::{now_ms, NearbyServerState};
use localsend::nearby::wire::{AttemptId, ControlRole, PathKind};
use localsend::nearby::BIND_PATH;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use serde_json::Value;
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex as StdMutex, MutexGuard};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio_rustls::TlsConnector;
use tokio_util::sync::CancellationToken;

struct Identity {
    cert: String,
    key: String,
    fingerprint: String,
}

fn identity() -> Identity {
    let generated = generate_self_signed().unwrap();
    Identity {
        cert: generated.certificate_pem,
        key: generated.private_key_pem,
        fingerprint: generated.fingerprint,
    }
}

fn lock_state(state: &Arc<StdMutex<NearbyServerState>>) -> MutexGuard<'_, NearbyServerState> {
    state
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

struct ReceiverServer {
    addr: SocketAddr,
    lan_ip: IpAddr,
    state: Arc<StdMutex<NearbyServerState>>,
    events: mpsc::UnboundedReceiver<ServerEventV2>,
    stop_tx: Option<oneshot::Sender<()>>,
    _handle: ServerHandle,
}

impl Drop for ReceiverServer {
    fn drop(&mut self) {
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
    }
}

impl ReceiverServer {
    async fn next_event(&mut self) -> ServerEventV2 {
        tokio::time::timeout(Duration::from_secs(5), self.events.recv())
            .await
            .expect("timed out waiting for server event")
            .expect("server event channel closed")
    }

    async fn expect_no_event(&mut self) {
        assert!(
            tokio::time::timeout(Duration::from_millis(150), self.events.recv())
                .await
                .is_err(),
            "unexpected server event"
        );
    }
}

async fn start_receiver(id: &Identity) -> ReceiverServer {
    let state = Arc::new(StdMutex::new(NearbyServerState::new()));
    {
        let mut guard = lock_state(&state);
        guard.set_configured_fingerprint(id.fingerprint.clone());
    }

    let (event_tx, mut event_rx) = mpsc::channel::<ServerEventV2>(64);
    let (events_tx, events_rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(event) = event_rx.recv().await {
            if events_tx.send(event).is_err() {
                break;
            }
        }
    });
    let (stop_tx, stop_rx) = oneshot::channel();
    let handle = start_with_port(
        0,
        Some(TlsConfig {
            cert: id.cert.clone(),
            private_key: id.key.clone(),
        }),
        ClientInfo {
            alias: "QA Dual End Receiver".to_string(),
            version: "2.2".to_string(),
            device_model: Some("Rust".to_string()),
            device_type: None,
            token: id.fingerprint.clone(),
        },
        None,
        Some(ServerConfigV2 {
            pin: None,
            verify_checksums: true,
            event_tx,
            nearby: Some(state.clone()),
        }),
        WebConfig {
            mode: WebMode::Upload,
            ..WebConfig::default()
        },
        stop_rx,
    )
    .await
    .expect("receiver server start failed");

    let port = handle.port();
    let lan_ip = handle
        .local_addresses()
        .into_iter()
        .find(|addr| addr.is_ipv4() && !addr.ip().is_loopback())
        .or_else(|| {
            handle
                .local_addresses()
                .into_iter()
                .find(|addr| !addr.ip().is_loopback())
        })
        .or_else(|| {
            handle
                .local_addresses()
                .into_iter()
                .find(|addr| addr.is_ipv4())
        })
        .map(|addr| addr.ip())
        .unwrap_or(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10)));
    // If the OS only exposes loopback addresses, freeze a TEST-NET address so
    // that 127.0.0.1 still classifies as a temporary (non-LAN) entrance.
    let lan_ip = if lan_ip.is_loopback() {
        IpAddr::V4(Ipv4Addr::new(192, 0, 2, 10))
    } else {
        lan_ip
    };

    ReceiverServer {
        addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port),
        lan_ip,
        state,
        events: events_rx,
        stop_tx: Some(stop_tx),
        _handle: handle,
    }
}

fn direct_client(client: &Identity, server: &Identity, addr: SocketAddr) -> DirectHttpClient {
    DirectHttpClient::new(
        &client.key,
        &client.cert,
        Some(server.fingerprint.clone()),
        addr.to_string(),
        tcp_connector(addr),
    )
    .unwrap()
    .with_connect_timeout(Duration::from_secs(3))
}

fn sender_dto(fingerprint: &str) -> RegisterDtoV2 {
    RegisterDtoV2 {
        alias: "QA Dual End Sender".to_string(),
        version: "2.2".to_string(),
        device_model: None,
        device_type: None,
        fingerprint: fingerprint.to_string(),
        port: 53317,
        protocol: ProtocolType::Https,
        download: false,
    }
}

fn file_dto(id: &str, bytes: &[u8]) -> FileDto {
    FileDto {
        id: id.to_string(),
        file_name: format!("{id}.bin"),
        size: bytes.len() as u64,
        file_type: "application/octet-stream".to_string(),
        sha256: Some(localsend::crypto::hash::sha256_hex(bytes)),
        preview: None,
        metadata: None,
    }
}

fn prepare_payload(fingerprint: &str, files: Vec<FileDto>) -> PrepareUploadRequestDtoV2 {
    PrepareUploadRequestDtoV2 {
        info: sender_dto(fingerprint),
        files: files
            .into_iter()
            .map(|file| (file.id.clone(), file))
            .collect(),
    }
}

// ---------------------------------------------------------------------------
// Minimal pinned HTTPS client for raw route checks (GET/other methods).
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct PinnedFpVerifier {
    expected: String,
    inner: Arc<dyn ServerCertVerifier>,
}

impl PinnedFpVerifier {
    fn new(server: &Identity) -> Self {
        let server_der = CertificateDer::from_pem_slice(server.cert.as_bytes()).unwrap();
        let mut roots = RootCertStore::empty();
        roots.add(server_der).unwrap();
        let inner = WebPkiServerVerifier::builder(Arc::new(roots))
            .build()
            .unwrap();
        Self {
            expected: server.fingerprint.clone(),
            inner,
        }
    }
}

impl ServerCertVerifier for PinnedFpVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let actual = fingerprint_from_cert_der(end_entity.as_ref());
        if actual != self.expected {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::ApplicationVerificationFailure,
            ));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

fn connector_for(client: &Identity, server: &Identity) -> TlsConnector {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let builder = ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedFpVerifier::new(server)));
    let certs = vec![CertificateDer::from_pem_slice(client.cert.as_bytes()).unwrap()];
    let key = PrivateKeyDer::from_pem_slice(client.key.as_bytes()).unwrap();
    let mut config = builder.with_client_auth_cert(certs, key).unwrap();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    TlsConnector::from(Arc::new(config))
}

async fn raw_https(
    connector: &TlsConnector,
    addr: SocketAddr,
    method: &str,
    target: &str,
    body: &[u8],
) -> u16 {
    let tcp = tokio::time::timeout(Duration::from_secs(3), TcpStream::connect(addr))
        .await
        .expect("TCP connect timed out")
        .expect("TCP connect failed");
    let server_name = ServerName::try_from("yolocal-nearby.invalid").unwrap();
    let mut tls = tokio::time::timeout(Duration::from_secs(3), connector.connect(server_name, tcp))
        .await
        .expect("TLS connect timed out")
        .expect("TLS connect failed");
    let head = format!(
        "{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    tls.write_all(head.as_bytes()).await.unwrap();
    if !body.is_empty() {
        tls.write_all(body).await.unwrap();
    }
    tls.flush().await.unwrap();
    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(5), tls.read_to_end(&mut raw))
        .await
        .expect("HTTP response timed out")
        .expect("HTTP response read failed");
    let head_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response missing header terminator");
    let status_line = String::from_utf8_lossy(&raw[..head_end]);
    status_line
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|status| status.parse::<u16>().ok())
        .expect("invalid HTTP status line")
}

struct Fixture {
    attempt: AttemptId,
    path_epoch: u32,
    sender_port: u16,
    ticket: String,
    ticket_obj: localsend::nearby::grant::Ticket,
    lease_id: LeaseId,
    key: GrantKey,
}

fn setup_receiver_lease(
    state: &Arc<StdMutex<NearbyServerState>>,
    receiver_fp: &str,
    sender_fp: &str,
    local_addresses: Vec<IpAddr>,
    expected_local: Option<IpAddr>,
) -> Fixture {
    let attempt = AttemptId([0x5A; 16]);
    let path_epoch = 2;
    let sender_port = 53317u16;
    let now = now_ms();
    let mut guard = lock_state(state);
    let lease_id = guard
        .leases
        .register(
            LeaseSpec {
                kind: PathKind::Direct,
                attempt_id: attempt,
                path_epoch,
                local_role: ControlRole::Receiver,
                expected_fingerprint: sender_fp.to_string(),
                remote: RouteEndpoint::Tcp {
                    host: "127.0.0.1".to_string(),
                    port: sender_port,
                },
                local: None,
                expires_at_ms: Some(now + 120_000),
                network_ref: None,
                local_addresses,
                interface_name: None,
            },
            now,
        )
        .expect("lease registration failed");
    let key = GrantKey {
        attempt_id: attempt,
        path_epoch,
        receiver_fp: receiver_fp.to_string(),
        sender_fp: sender_fp.to_string(),
    };
    let grant = guard.grants.issue(key.clone(), now);
    guard.bind.expect(
        BindExpectation {
            attempt_id: attempt,
            path_epoch,
            peer_fp: sender_fp.to_string(),
            sender_port: Some(sender_port),
            local_addr: expected_local,
        },
        now,
    );
    Fixture {
        attempt,
        path_epoch,
        sender_port,
        ticket: grant.ticket.to_base64url(),
        ticket_obj: grant.ticket,
        lease_id,
        key,
    }
}

fn bind_request(fixture: &Fixture) -> BindRequest {
    BindRequest {
        v: 1,
        attempt_id: fixture.attempt.to_base64url(),
        path_epoch: fixture.path_epoch,
        ticket: fixture.ticket.clone(),
        sender_port: Some(fixture.sender_port),
        reverse_stream_id: None,
    }
}

#[tokio::test]
async fn real_dual_end_bind_prepare_parallel_upload_cancel_and_source_isolation() {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let receiver = identity();
    let sender = identity();
    let stranger = identity();

    let mut server = start_receiver(&receiver).await;
    let addr = server.addr;
    let generation = {
        let mut guard = lock_state(&server.state);
        let binding = lan_binding_for_ip(server.lan_ip)
            .expect("test host must expose a unique interface binding for the LAN address");
        guard.begin_entrance_restriction_owned([binding])
    };
    {
        let guard = lock_state(&server.state);
        assert!(guard.is_configured());
        assert_eq!(
            guard.classify(IpAddr::V4(Ipv4Addr::LOCALHOST)),
            EntranceKind::NearbyUnbound,
            "loopback must classify as a temporary entrance while only the LAN IP is frozen"
        );
    }

    let fixture = setup_receiver_lease(
        &server.state,
        &receiver.fingerprint,
        &sender.fingerprint,
        vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST)),
    );
    let mut bind_rx = lock_state(&server.state).subscribe_binds();

    let files: Vec<(&str, &[u8])> = vec![
        ("file1", b"alpha-payload-0123456789".as_slice()),
        ("file2", b"beta-payload-fedcba9876".as_slice()),
        ("file3", b"gamma-payload-never-uploaded".as_slice()),
    ];
    let payload = prepare_payload(
        &sender.fingerprint,
        files
            .iter()
            .map(|(id, bytes)| file_dto(id, bytes))
            .collect(),
    );

    // 1. Before bind the temporary entrance accepts only the bind endpoint;
    //    prepare-upload is rejected with 403 (LAN/other routes stay closed).
    let pre_bind_err = direct_client(&sender, &receiver, addr)
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .expect_err("prepare-upload must be refused before bind");
    assert_eq!(
        pre_bind_err.status_code(),
        Some(403),
        "unexpected pre-bind error: {pre_bind_err:?}"
    );
    server.expect_no_event().await;

    // 2. Real TLS bind using the production DirectHttpClient.
    let request = bind_request(&fixture);
    let first = direct_client(&sender, &receiver, addr)
        .bind(&request, CancellationToken::new())
        .await
        .expect("bind request failed at transport level");
    assert_eq!(first.status, 200, "bind rejected: {}", first.body);
    let parsed: Value = serde_json::from_str(&first.body).expect("bind body JSON");
    assert_eq!(parsed["v"], 1);
    assert_eq!(
        parsed["attemptId"].as_str(),
        Some(fixture.attempt.to_base64url().as_str())
    );
    assert_eq!(parsed["pathEpoch"], fixture.path_epoch);

    let bound: BoundLink = bind_rx
        .try_recv()
        .expect("fresh bind must publish one link");
    assert_eq!(bound.attempt_id, fixture.attempt);
    assert_eq!(bound.path_epoch, fixture.path_epoch);
    assert_eq!(bound.lease_id, fixture.lease_id);
    assert_eq!(bound.local_fp, receiver.fingerprint);
    assert_eq!(bound.remote_fp, sender.fingerprint);
    assert_eq!(
        bound.local_addr.map(|local| local.ip()),
        Some(IpAddr::V4(Ipv4Addr::LOCALHOST))
    );
    assert_eq!(bound.sender_port, Some(fixture.sender_port));

    // 3. Duplicate bind is an idempotent 200 replay: same body, no second
    //    notification, no second bound link, one active lease.
    let replay = direct_client(&sender, &receiver, addr)
        .bind(&request, CancellationToken::new())
        .await
        .expect("replay bind transport");
    assert_eq!(replay.status, 200, "replay rejected: {}", replay.body);
    assert_eq!(replay.body, first.body);
    assert!(
        matches!(
            bind_rx.try_recv(),
            Err(broadcast::error::TryRecvError::Empty)
        ),
        "idempotent replay must not publish a second bound link"
    );
    {
        let guard = lock_state(&server.state);
        let snapshot = guard.snapshot();
        assert_eq!(snapshot.active_leases, 1);
        assert_eq!(
            snapshot.current_bound.as_ref().map(|link| link.bound_at_ms),
            Some(bound.bound_at_ms)
        );
        assert!(guard.leases.get(fixture.lease_id).unwrap().bound);
    }

    // 4. Different attempt/ticket identity against the occupied link conflicts;
    //    a different client certificate never displaces or uses the link.
    let mut other_attempt = request.clone();
    other_attempt.attempt_id = AttemptId([0x6B; 16]).to_base64url();
    let conflict = direct_client(&sender, &receiver, addr)
        .bind(&other_attempt, CancellationToken::new())
        .await
        .expect("conflict bind transport");
    assert_eq!(
        conflict.status, 409,
        "occupied link must conflict: {}",
        conflict.body
    );
    assert!(
        lock_state(&server.state)
            .bind
            .current()
            .is_some_and(
                |link| link.attempt_id == fixture.attempt && link.bound_at_ms == bound.bound_at_ms
            ),
        "conflicting bind must not replace the active link"
    );
    let stranger_bind = direct_client(&stranger, &receiver, addr)
        .bind(&request, CancellationToken::new())
        .await
        .expect("stranger bind transport");
    assert_ne!(stranger_bind.status, 200, "stranger must not bind");
    assert!(
        lock_state(&server.state)
            .bind
            .current()
            .is_some_and(|link| link.remote_fp == sender.fingerprint),
        "stranger bind must not alter the bound peer"
    );

    // Illegal LAN-only routes on the bound temporary entrance stay 403.
    let sender_tls = connector_for(&sender, &receiver);
    for (method, target, body) in [
        ("GET", "/api/localsend/v2/info", b"".as_slice()),
        ("POST", "/api/localsend/v2/register", b"{}".as_slice()),
        ("GET", "/", b"".as_slice()),
        (
            "GET",
            "/api/localsend/v2/download?sessionId=x&fileId=y",
            b"".as_slice(),
        ),
        ("GET", BIND_PATH, b"".as_slice()),
    ] {
        let status = raw_https(&sender_tls, addr, method, target, body).await;
        assert_eq!(
            status, 403,
            "bound temporary entrance must reject {method} {target}"
        );
    }
    server.expect_no_event().await;

    // 5. Source isolation: a valid certificate that is not the bound peer is
    //    refused for prepare-upload, upload and cancel.
    let stranger_prepare = direct_client(&stranger, &receiver, addr)
        .prepare_upload(&payload, None, CancellationToken::new())
        .await
        .expect_err("stranger prepare must be refused");
    assert_eq!(stranger_prepare.status_code(), Some(403));

    // 6. Bound sender prepares a real v2 session.
    let prepare_task = tokio::spawn({
        let sender = Identity {
            cert: sender.cert.clone(),
            key: sender.key.clone(),
            fingerprint: sender.fingerprint.clone(),
        };
        let receiver_fp = receiver.fingerprint.clone();
        let receiver_pem = receiver.cert.clone();
        let receiver_key = receiver.key.clone();
        let payload = payload.clone();
        async move {
            // Rebuild a matching receiver identity view without cloning private keys
            // across tasks: construct the client inside the task from owned strings.
            let server = Identity {
                cert: receiver_pem,
                key: receiver_key,
                fingerprint: receiver_fp,
            };
            let client = DirectHttpClient::new(
                &sender.key,
                &sender.cert,
                Some(server.fingerprint.clone()),
                addr.to_string(),
                tcp_connector(addr),
            )
            .unwrap()
            .with_connect_timeout(Duration::from_secs(3));
            client
                .prepare_upload(&payload, None, CancellationToken::new())
                .await
        }
    });
    let prepared_event = server.next_event().await;
    let ServerEventV2::PrepareUpload {
        session_id: event_session_id,
        ip,
        ingress,
        sender_fingerprint,
        files: event_files,
        decision_tx,
        ..
    } = prepared_event
    else {
        panic!("expected PrepareUpload, got {prepared_event:?}");
    };
    let expected_ingress = ServerIngress::Nearby {
        attempt_id: fixture.attempt.to_base64url(),
        path_epoch: fixture.path_epoch,
        peer_fingerprint: sender.fingerprint.clone(),
        lease_id: fixture.lease_id.0,
    };
    assert_eq!(ingress, expected_ingress);
    assert_eq!(
        sender_fingerprint.as_deref(),
        Some(sender.fingerprint.as_str())
    );
    assert_eq!(ip.ip, IpAddr::V4(Ipv4Addr::LOCALHOST));
    assert_eq!(event_files.len(), 3);
    let _ = decision_tx.send(PrepareUploadDecisionV2::Accept(
        event_files.keys().cloned().collect(),
    ));
    let prepared = prepare_task.await.unwrap().expect("prepare-upload failed");
    assert_eq!(prepared.status_code, 200);
    let prepared = prepared.response.expect("prepare response body");
    assert_eq!(prepared.session_id, event_session_id);
    assert_eq!(prepared.files.len(), 3);

    // 7. Two concurrent uploads on separate fresh TLS connections. Both
    //    FileUpload events must arrive before either target is completed;
    //    otherwise the connections would have been serialized.
    let file1_bytes = b"alpha-payload-0123456789".to_vec();
    let file2_bytes = b"beta-payload-fedcba9876".to_vec();
    let session_id = prepared.session_id.clone();
    let token1 = prepared.files.get("file1").unwrap().clone();
    let token2 = prepared.files.get("file2").unwrap().clone();
    let token3 = prepared.files.get("file3").unwrap().clone();
    let sender_key = sender.key.clone();
    let sender_cert = sender.cert.clone();
    let receiver_fp = receiver.fingerprint.clone();
    let up1 = tokio::spawn({
        let session_id = session_id.clone();
        let sender_key = sender_key.clone();
        let sender_cert = sender_cert.clone();
        let receiver_fp = receiver_fp.clone();
        let bytes = file1_bytes.clone();
        async move {
            let client = DirectHttpClient::new(
                &sender_key,
                &sender_cert,
                Some(receiver_fp),
                addr.to_string(),
                tcp_connector(addr),
            )
            .unwrap()
            .with_connect_timeout(Duration::from_secs(3));
            client
                .upload(
                    &session_id,
                    "file1",
                    &token1,
                    DirectUpload::from_bytes(Bytes::from(bytes)),
                    None,
                    CancellationToken::new(),
                )
                .await
        }
    });
    let up2 = tokio::spawn({
        let session_id = session_id.clone();
        let file2_bytes = file2_bytes.clone();
        async move {
            let client = DirectHttpClient::new(
                &sender_key,
                &sender_cert,
                Some(receiver_fp),
                addr.to_string(),
                tcp_connector(addr),
            )
            .unwrap()
            .with_connect_timeout(Duration::from_secs(3));
            client
                .upload(
                    &session_id,
                    "file2",
                    &token2,
                    DirectUpload::from_bytes(Bytes::from(file2_bytes)),
                    None,
                    CancellationToken::new(),
                )
                .await
        }
    });

    let mut collectors = Vec::new();
    for _ in 0..2 {
        let event = server.next_event().await;
        let ServerEventV2::FileUpload {
            session_id: event_session,
            file_id,
            target_tx,
            ..
        } = event
        else {
            panic!("expected FileUpload, got {event:?}");
        };
        assert_eq!(event_session, session_id);
        let (binary_tx, mut binary_rx) = mpsc::channel(16);
        let (result_tx, result_rx) = oneshot::channel();
        target_tx
            .send(FileUploadTarget::Stream {
                binary_tx,
                result_rx,
            })
            .expect("accept FileUpload target");
        collectors.push(tokio::spawn(async move {
            let mut received = Vec::new();
            while let Some(chunk) = binary_rx.recv().await {
                received.extend_from_slice(&chunk);
            }
            let _ = result_tx.send(Ok(()));
            (file_id, received)
        }));
    }
    let mut received: HashMap<String, Vec<u8>> = HashMap::new();
    for collector in collectors {
        let (file_id, bytes) = collector.await.unwrap();
        received.insert(file_id, bytes);
    }
    assert_eq!(up1.await.unwrap().expect("upload file1"), 200);
    assert_eq!(up2.await.unwrap().expect("upload file2"), 200);
    assert_eq!(
        received.get("file1").map(Vec::as_slice),
        Some(file1_bytes.as_slice())
    );
    assert_eq!(
        received.get("file2").map(Vec::as_slice),
        Some(file2_bytes.as_slice())
    );

    // 8. Stranger upload against the active session is refused even though the
    //    endpoint and token shape are known (source mismatch).
    let stranger_upload = direct_client(&stranger, &receiver, addr)
        .upload(
            &session_id,
            "file3",
            &token3,
            DirectUpload::from_bytes(Bytes::from_static(b"gamma-payload-never-uploaded")),
            None,
            CancellationToken::new(),
        )
        .await
        .expect_err("stranger upload must be refused");
    assert_eq!(stranger_upload.status_code(), Some(403));

    // 9. Bound sender cancels the still-active session (file3 is pending).
    let cancel_status = direct_client(&sender, &receiver, addr)
        .cancel(&session_id, CancellationToken::new())
        .await
        .expect("cancel transport");
    assert_eq!(cancel_status, 200);
    match server.next_event().await {
        ServerEventV2::SessionEnd {
            session_id: ended,
            reason,
        } => {
            assert_eq!(ended, session_id);
            assert_eq!(reason, SessionEndReasonV2::Cancelled);
        }
        other => panic!("expected SessionEnd(Cancelled), got {other:?}"),
    }

    // The cancelled session is gone: uploading the remaining file fails.
    let after_cancel = direct_client(&sender, &receiver, addr)
        .upload(
            &session_id,
            "file3",
            &token3,
            DirectUpload::from_bytes(Bytes::from_static(b"gamma-payload-never-uploaded")),
            None,
            CancellationToken::new(),
        )
        .await
        .expect_err("upload after cancel must fail");
    assert_eq!(after_cancel.status_code(), Some(403));

    // 10. The restriction is still in force and ends only with its generation.
    {
        let mut guard = lock_state(&server.state);
        assert!(guard.entrance.is_restricted());
        assert!(guard.end_entrance_restriction(generation));
        assert_eq!(
            guard.classify(IpAddr::V4(Ipv4Addr::LOCALHOST)),
            EntranceKind::Lan
        );
        assert_eq!(guard.leases.active_count(), 1);
    }
    server.expect_no_event().await;
}

#[tokio::test]
async fn bind_requires_lease_local_address_to_match_real_entrance() {
    let _ = tracing_subscriber::fmt().with_test_writer().try_init();
    let receiver = identity();
    let sender = identity();
    let mut server = start_receiver(&receiver).await;
    let addr = server.addr;
    let _generation = {
        let mut guard = lock_state(&server.state);
        let binding = lan_binding_for_ip(server.lan_ip)
            .expect("test host must expose a unique interface binding for the LAN address");
        guard.begin_entrance_restriction_owned([binding])
    };

    // The lease only lists a different local IP; the real bind arrives on
    // 127.0.0.1, so ingress admission must reject it before consuming the
    // ticket or publishing a bound link (F15).
    let fixture = setup_receiver_lease(
        &server.state,
        &receiver.fingerprint,
        &sender.fingerprint,
        vec![IpAddr::V4(Ipv4Addr::new(192, 0, 2, 44))],
        Some(IpAddr::V4(Ipv4Addr::new(192, 0, 2, 44))),
    );
    let mut bind_rx = lock_state(&server.state).subscribe_binds();
    let result = direct_client(&sender, &receiver, addr)
        .bind(&bind_request(&fixture), CancellationToken::new())
        .await
        .expect("bind transport");
    assert_eq!(
        result.status, 403,
        "mismatched local IP bind must be 403: {}",
        result.body
    );
    assert!(matches!(
        bind_rx.try_recv(),
        Err(broadcast::error::TryRecvError::Empty)
    ));
    {
        let guard = lock_state(&server.state);
        assert!(guard.bind.current().is_none());
        let lease = guard.leases.get(fixture.lease_id).expect("lease remains");
        assert!(!lease.bound);
        assert_eq!(
            guard
                .grants
                .check(&fixture.ticket_obj, &fixture.key, now_ms()),
            Ok(GrantStatus::Fresh),
            "rejected bind must not consume the one-time ticket"
        );
    }
    server.expect_no_event().await;
}
