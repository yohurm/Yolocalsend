#![cfg(feature = "http")]

use localsend::crypto::cert::generate_self_signed;
use localsend::nearby::control::{accept_control, connect_control, ControlChannel, ControlError};
use localsend::nearby::descriptor::Rid;
use localsend::nearby::wire::{
    encode_frame, AttemptId, ControlBody, ControlEnvelope, PairingMode, PathKind, StreamKind,
    CONTROL_VERSION,
};
use localsend::nearby::CONTROL_ALPN;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncWriteExt, DuplexStream};
use tokio_rustls::TlsConnector;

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

fn attempt_id() -> AttemptId {
    AttemptId([7u8; 16])
}

fn envelope(seq: u32, body: ControlBody) -> ControlEnvelope {
    ControlEnvelope {
        v: CONTROL_VERSION,
        body,
        attempt_id: attempt_id().to_base64url(),
        path_epoch: 4,
        seq,
    }
}

async fn pair(
    server: &Identity,
    client: &Identity,
    expected: Option<String>,
) -> Result<(ControlChannel<DuplexStream>, ControlChannel<DuplexStream>), ControlError> {
    let (a, b) = tokio::io::duplex(512 * 1024);
    let connect = connect_control(
        a,
        &client.cert,
        &client.key,
        expected,
        Duration::from_secs(2),
    );
    let accept = accept_control(b, &server.cert, &server.key, Duration::from_secs(2));
    let result = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::try_join!(connect, accept)
    })
    .await
    .expect("handshake timed out");
    result
}

async fn write_frame(channel: &mut ControlChannel<DuplexStream>, frame: &ControlEnvelope) {
    let bytes = encode_frame(frame).unwrap();
    channel.write_all(&bytes).await.unwrap();
    channel.flush().await.unwrap();
}

#[derive(Debug)]
struct AcceptServerCert {
    inner: Arc<dyn ServerCertVerifier>,
}

impl ServerCertVerifier for AcceptServerCert {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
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

#[tokio::test]
async fn mutual_tls_roundtrip_uses_tls13_and_exports_fingerprints() {
    let server = identity();
    let client = identity();

    let (client_ch, server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    assert_eq!(client_ch.peer_fingerprint(), server.fingerprint);
    assert_eq!(server_ch.peer_fingerprint(), client.fingerprint);
    assert_eq!(client_ch.local_fingerprint(), client.fingerprint);
    assert_eq!(server_ch.local_fingerprint(), server.fingerprint);
    assert_eq!(
        client_ch.protocol_version(),
        Some(rustls::ProtocolVersion::TLSv1_3)
    );
    assert_eq!(
        server_ch.protocol_version(),
        Some(rustls::ProtocolVersion::TLSv1_3)
    );
    assert_eq!(client_ch.alpn_protocol().as_deref(), Some(CONTROL_ALPN));
    assert_eq!(server_ch.alpn_protocol().as_deref(), Some(CONTROL_ALPN));
}

#[tokio::test]
async fn unknown_client_certificate_is_accepted_on_first_contact() {
    let server = identity();
    let stranger = identity();

    let (client_ch, server_ch) = pair(&server, &stranger, None).await.unwrap();

    assert_eq!(client_ch.peer_fingerprint(), server.fingerprint);
    assert_eq!(server_ch.peer_fingerprint(), stranger.fingerprint);
    assert!(server_ch.peer_fingerprint() != server.fingerprint);
}

#[tokio::test]
async fn wrong_expected_fingerprint_fails_during_handshake() {
    let server = identity();
    let client = identity();
    let wrong = "0".repeat(64);
    let (a, b) = tokio::io::duplex(256 * 1024);

    let connect = connect_control(
        a,
        &client.cert,
        &client.key,
        Some(wrong),
        Duration::from_secs(2),
    );
    let accept = accept_control(b, &server.cert, &server.key, Duration::from_secs(2));
    let (client_result, server_result) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(connect, accept)
    })
    .await
    .unwrap();

    let err = client_result.err().expect("wrong fingerprint must fail");
    assert!(
        matches!(err, ControlError::Handshake(_)),
        "unexpected: {err:?}"
    );
    assert!(
        err.to_string().to_ascii_lowercase().contains("fingerprint"),
        "error should identify the pin mismatch: {err}"
    );
    // The client aborts before sending its Finished/application data, so the
    // server never obtains an established channel either.
    assert!(server_result.is_err());
}

#[tokio::test]
async fn client_without_certificate_is_rejected() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let server = identity();
    let server_der = CertificateDer::from_pem_slice(server.cert.as_bytes()).unwrap();
    let mut roots = RootCertStore::empty();
    roots.add(server_der).unwrap();
    let inner = WebPkiServerVerifier::builder(Arc::new(roots))
        .build()
        .unwrap();

    let mut config = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AcceptServerCert { inner }))
        .with_no_client_auth();
    config.alpn_protocols = vec![CONTROL_ALPN.to_vec()];
    let connector = TlsConnector::from(Arc::new(config));
    let server_name = ServerName::try_from("yolocal-nearby.invalid").unwrap();

    let (a, b) = tokio::io::duplex(256 * 1024);
    let connect = async move { connector.connect(server_name, a).await };
    let accept = accept_control(b, &server.cert, &server.key, Duration::from_secs(2));
    let (client_result, server_result) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(connect, accept)
    })
    .await
    .unwrap();

    assert!(
        server_result.is_err(),
        "server must require a client certificate"
    );
    // In TLS 1.3 the client can finish its side before processing the server's
    // post-handshake alert, so only the server verdict is definitive here.
    if let Ok(mut stream) = client_result {
        let _ = stream.write_all(b"no application data").await;
    }
}

#[tokio::test]
async fn handshake_timeout_is_enforced() {
    let server = identity();
    let client = identity();
    let (a, b) = tokio::io::duplex(4096);
    let _silent_peer = b;

    let started = Instant::now();
    let result = connect_control(
        a,
        &client.cert,
        &client.key,
        Some(server.fingerprint.clone()),
        Duration::from_millis(120),
    )
    .await;
    assert!(matches!(result, Err(ControlError::HandshakeTimeout)));
    assert!(started.elapsed() < Duration::from_secs(2));
}

#[tokio::test]
async fn frames_roundtrip_with_incrementing_sequence() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let hello = ControlBody::Hello {
        role: localsend::nearby::wire::ControlRole::Sender,
        rid: Rid([9u8; 16]).to_base64url(),
        capabilities: 0x00ff,
        pairing: PairingMode::None,
        stream: StreamKind::Gatt,
    };
    let first = client_ch
        .send(hello.clone(), attempt_id().to_base64url(), 2)
        .await
        .unwrap();
    assert_eq!(first.seq, 0);
    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 0);
    assert_eq!(received.v, CONTROL_VERSION);
    assert_eq!(received.attempt_id, attempt_id().to_base64url());
    assert_eq!(received.path_epoch, 2);
    assert_eq!(received.body, hello);

    let confirm = server_ch
        .send(ControlBody::Confirm {}, attempt_id().to_base64url(), 2)
        .await
        .unwrap();
    assert_eq!(confirm.seq, 0);
    let reply = client_ch.recv().await.unwrap().unwrap();
    assert_eq!(reply.seq, 0);
    assert_eq!(reply.body, ControlBody::Confirm {});

    let second = client_ch
        .send(
            ControlBody::Propose {
                path: PathKind::Direct,
                host: None,
            },
            attempt_id().to_base64url(),
            3,
        )
        .await
        .unwrap();
    assert_eq!(second.seq, 1);
    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 1);
    assert_eq!(
        received.body,
        ControlBody::Propose {
            path: PathKind::Direct,
            host: None,
        }
    );
}

#[tokio::test]
async fn oversized_outgoing_message_is_rejected() {
    let server = identity();
    let client = identity();
    let (mut client_ch, _server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let result = client_ch
        .send(
            ControlBody::Reject {
                reason: "x".repeat(9000),
            },
            attempt_id().to_base64url(),
            0,
        )
        .await;
    assert!(result.is_err());
}

#[tokio::test]
async fn oversized_incoming_frame_poisons_channel() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let too_large = (8193u32).to_be_bytes();
    client_ch.write_all(&too_large).await.unwrap();
    client_ch.flush().await.unwrap();

    let err = server_ch.recv().await.unwrap_err();
    assert!(matches!(err, ControlError::Wire(_)), "unexpected: {err:?}");
    assert!(server_ch.is_poisoned());
    assert!(matches!(server_ch.recv().await, Err(ControlError::Closed)));
}

#[tokio::test]
async fn malformed_frame_poisons_channel() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    client_ch.write_all(&1u32.to_be_bytes()).await.unwrap();
    client_ch.write_all(b"{").await.unwrap();
    client_ch.flush().await.unwrap();

    let err = server_ch.recv().await.unwrap_err();
    assert!(matches!(err, ControlError::Wire(_)), "unexpected: {err:?}");
    assert!(matches!(server_ch.recv().await, Err(ControlError::Closed)));
}

#[tokio::test]
async fn duplicate_sequence_is_skipped() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let first = envelope(0, ControlBody::Confirm {});
    let second = envelope(
        1,
        ControlBody::Propose {
            path: PathKind::Aware,
            host: None,
        },
    );
    write_frame(&mut client_ch, &first).await;
    write_frame(&mut client_ch, &first).await;
    write_frame(&mut client_ch, &second).await;

    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 0);
    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 1);
    assert_eq!(
        received.body,
        ControlBody::Propose {
            path: PathKind::Aware,
            host: None,
        }
    );
}

#[tokio::test]
async fn duplicate_then_clean_eof_returns_none() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let only = envelope(0, ControlBody::Confirm {});
    write_frame(&mut client_ch, &only).await;
    write_frame(&mut client_ch, &only).await;
    client_ch.shutdown().await.unwrap();

    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 0);
    assert!(server_ch.recv().await.unwrap().is_none());
}

#[tokio::test]
async fn sequence_conflict_terminates_channel() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    let first = envelope(0, ControlBody::Confirm {});
    let conflicting = envelope(
        0,
        ControlBody::Reject {
            reason: "tampered".into(),
        },
    );
    write_frame(&mut client_ch, &first).await;
    write_frame(&mut client_ch, &conflicting).await;

    let received = server_ch.recv().await.unwrap().unwrap();
    assert_eq!(received.seq, 0);
    let err = server_ch.recv().await.unwrap_err();
    assert!(matches!(err, ControlError::SequenceConflict { seq: 0 }));
    assert!(server_ch.is_poisoned());
    assert!(matches!(server_ch.recv().await, Err(ControlError::Closed)));
}

#[tokio::test]
async fn clean_eof_returns_none() {
    let server = identity();
    let client = identity();
    let (mut client_ch, mut server_ch) = pair(&server, &client, Some(server.fingerprint.clone()))
        .await
        .unwrap();

    client_ch.shutdown().await.unwrap();
    assert!(server_ch.recv().await.unwrap().is_none());

    // Truncated frame prefix is not a clean EOF.
    let server2 = identity();
    let client2 = identity();
    let (mut client_ch2, mut server_ch2) =
        pair(&server2, &client2, Some(server2.fingerprint.clone()))
            .await
            .unwrap();
    client_ch2.write_all(&[0, 0]).await.unwrap();
    client_ch2.shutdown().await.unwrap();
    assert!(matches!(
        server_ch2.recv().await,
        Err(ControlError::Wire(_))
    ));
}
