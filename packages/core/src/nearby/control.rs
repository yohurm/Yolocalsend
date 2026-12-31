//! Mutual TLS 1.3 control channel for the nearby protocol.
//!
//! The channel only provides transport security, peer authentication and the
//! framed `ControlEnvelope` wire format with sequence tracking. Business rules
//! (when `Hello`, `Confirm`, `Propose`, ... may be sent) belong to the Dart
//! coordinator and are deliberately not enforced here.

use crate::crypto::cert::fingerprint_from_cert_der;
use crate::http::client::server_cert_verifier::PinnedServerCertVerifier;
use crate::http::server::common::client_cert_verifier::CustomClientCertVerifier;
use crate::nearby::wire::{
    read_frame, write_frame, ControlBody, ControlEnvelope, SeqCheck, SeqTracker, WireError,
    CONTROL_VERSION,
};
use crate::nearby::CONTROL_ALPN;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName};
use rustls::{ClientConfig, ProtocolVersion, ServerConfig};
use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio_rustls::{TlsAcceptor, TlsConnector, TlsStream};

/// Server name used only for the TLS handshake. Certificates are authenticated
/// by their SHA-256 fingerprint, never by name.
const HANDSHAKE_SERVER_NAME: &str = "yolocal-nearby.invalid";

#[derive(Debug, Error)]
pub enum ControlError {
    #[error("invalid control TLS configuration: {0}")]
    Config(String),

    #[error("TLS error: {0}")]
    Tls(#[from] rustls::Error),

    #[error("TLS handshake failed: {0}")]
    Handshake(String),

    #[error("TLS handshake timed out")]
    HandshakeTimeout,

    #[error("peer certificate fingerprint mismatch: expected {expected}, got {actual}")]
    FingerprintMismatch { expected: String, actual: String },

    #[error("peer did not present a certificate")]
    MissingPeerCertificate,

    #[error("peer did not negotiate TLS 1.3")]
    UnsupportedProtocol,

    #[error("peer did not negotiate the nearby control ALPN")]
    AlpnMismatch,

    #[error("control sequence conflict at seq {seq}")]
    SequenceConflict { seq: u32 },

    #[error(transparent)]
    Wire(#[from] WireError),

    #[error(transparent)]
    Io(#[from] io::Error),

    #[error("control channel is closed")]
    Closed,
}

fn parse_identity(
    cert_pem: &str,
    private_key_pem: &str,
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>, String), ControlError> {
    let certs = vec![CertificateDer::from_pem_slice(cert_pem.as_bytes())
        .map_err(|e| ControlError::Config(format!("invalid certificate PEM: {e}")))?];
    let local_fingerprint = fingerprint_from_cert_der(certs[0].as_ref());
    let key = PrivateKeyDer::from_pem_slice(private_key_pem.as_bytes())
        .map_err(|e| ControlError::Config(format!("invalid private key PEM: {e}")))?;
    Ok((certs, key, local_fingerprint))
}

fn client_config(
    cert_pem: &str,
    private_key_pem: &str,
    expected_fingerprint: Option<String>,
) -> Result<(ClientConfig, String), ControlError> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let (certs, key, local_fingerprint) = parse_identity(cert_pem, private_key_pem)?;

    let verifier = PinnedServerCertVerifier::try_new(cert_pem, expected_fingerprint)
        .map_err(|e| ControlError::Config(format!("server verifier: {e:#}")))?;

    let mut config = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_client_auth_cert(certs, key)?;
    config.alpn_protocols = vec![CONTROL_ALPN.to_vec()];
    // The control protocol has no early-data messages and must never accept
    // 0-RTT application data.
    config.enable_early_data = false;
    Ok((config, local_fingerprint))
}

fn server_config(
    cert_pem: &str,
    private_key_pem: &str,
) -> Result<(ServerConfig, String), ControlError> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let (certs, key, local_fingerprint) = parse_identity(cert_pem, private_key_pem)?;

    let verifier = CustomClientCertVerifier::try_new(cert_pem, true)
        .map_err(|e| ControlError::Config(format!("client verifier: {e:#}")))?;

    let mut config = ServerConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_client_cert_verifier(Arc::new(verifier))
        .with_single_cert(certs, key)?;
    config.alpn_protocols = vec![CONTROL_ALPN.to_vec()];
    // No early data (0-RTT) is accepted on the server side.
    config.max_early_data_size = 0;
    Ok((config, local_fingerprint))
}

fn finish_handshake<S>(
    io: TlsStream<S>,
    local_fingerprint: String,
    expected_fingerprint: Option<&str>,
) -> Result<ControlChannel<S>, ControlError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (_, connection) = io.get_ref();
    if connection.protocol_version() != Some(ProtocolVersion::TLSv1_3) {
        return Err(ControlError::UnsupportedProtocol);
    }
    if connection.alpn_protocol() != Some(CONTROL_ALPN) {
        return Err(ControlError::AlpnMismatch);
    }

    let peer_cert = connection
        .peer_certificates()
        .and_then(|certs| certs.first())
        .ok_or(ControlError::MissingPeerCertificate)?;
    let peer_fingerprint = fingerprint_from_cert_der(peer_cert.as_ref());
    if let Some(expected) = expected_fingerprint {
        if !peer_fingerprint.eq_ignore_ascii_case(expected) {
            return Err(ControlError::FingerprintMismatch {
                expected: expected.to_ascii_uppercase(),
                actual: peer_fingerprint,
            });
        }
    }

    Ok(ControlChannel {
        io,
        seq: SeqTracker::new(),
        local_fingerprint,
        peer_fingerprint,
        poisoned: false,
    })
}

/// TLS client side of a nearby control channel.
///
/// `expected_fingerprint` is checked during the TLS handshake, before any
/// application byte is sent. `None` is trust-on-first-use for the initial
/// contact only; [`ControlChannel::peer_fingerprint`] still returns the actual
/// certificate fingerprint derived from the handshake.
///
/// `timeout` bounds only connection setup and the TLS handshake, not later
/// messages (which the caller coordinates with its own state machine timers).
pub async fn connect_control<S>(
    stream: S,
    cert_pem: &str,
    private_key_pem: &str,
    expected_fingerprint: Option<String>,
    timeout: Duration,
) -> Result<ControlChannel<S>, ControlError>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (config, local_fingerprint) =
        client_config(cert_pem, private_key_pem, expected_fingerprint.clone())?;
    let connector = TlsConnector::from(Arc::new(config));
    let server_name = ServerName::try_from(HANDSHAKE_SERVER_NAME)
        .map_err(|e| ControlError::Config(format!("server name: {e}")))?;

    let io = tokio::time::timeout(timeout, connector.connect(server_name, stream))
        .await
        .map_err(|_| ControlError::HandshakeTimeout)?
        .map_err(|e| ControlError::Handshake(e.to_string()))?;

    finish_handshake(
        TlsStream::Client(io),
        local_fingerprint,
        expected_fingerprint.as_deref(),
    )
}

/// TLS server side of a nearby control channel.
///
/// A client certificate is mandatory. Any certificate that passes the existing
/// LocalSend signature and validity checks is accepted at the TLS layer; the
/// caller compares [`ControlChannel::peer_fingerprint`] against a remembered
/// identity and/or presents it for user verification.
pub async fn accept_control<S>(
    stream: S,
    cert_pem: &str,
    private_key_pem: &str,
    timeout: Duration,
) -> Result<ControlChannel<S>, ControlError>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (config, local_fingerprint) = server_config(cert_pem, private_key_pem)?;
    let acceptor = TlsAcceptor::from(Arc::new(config));

    let io = tokio::time::timeout(timeout, acceptor.accept(stream))
        .await
        .map_err(|_| ControlError::HandshakeTimeout)?
        .map_err(|e| ControlError::Handshake(e.to_string()))?;

    finish_handshake(TlsStream::Server(io), local_fingerprint, None)
}

/// An authenticated nearby control stream.
///
/// Use [`ControlChannel::send`] and [`ControlChannel::recv`] for framed
/// `ControlEnvelope` exchange with sequence tracking. Raw `AsyncRead` /
/// `AsyncWrite` are also available for transports and negative tests, but
/// bypass sequence tracking and should not be mixed with `send`/`recv` in
/// normal operation.
pub struct ControlChannel<S> {
    io: TlsStream<S>,
    seq: SeqTracker,
    local_fingerprint: String,
    peer_fingerprint: String,
    poisoned: bool,
}

impl<S> ControlChannel<S> {
    /// Upper-case hex SHA-256 fingerprint of the peer certificate extracted
    /// from the completed TLS handshake.
    pub fn peer_fingerprint(&self) -> String {
        self.peer_fingerprint.clone()
    }

    /// Upper-case hex SHA-256 fingerprint of this endpoint's certificate.
    pub fn local_fingerprint(&self) -> String {
        self.local_fingerprint.clone()
    }

    pub fn is_poisoned(&self) -> bool {
        self.poisoned
    }

    /// Negotiated TLS protocol version (always TLS 1.3 for this channel).
    pub fn protocol_version(&self) -> Option<ProtocolVersion> {
        self.io.get_ref().1.protocol_version()
    }

    /// Negotiated ALPN protocol (always `CONTROL_ALPN` for this channel).
    pub fn alpn_protocol(&self) -> Option<Vec<u8>> {
        self.io.get_ref().1.alpn_protocol().map(|p| p.to_vec())
    }

    /// Sequence number the next [`ControlChannel::send`] will assign. Lets a
    /// transport tag outbound TLS bytes with the control message seq before
    /// the frame is written.
    pub fn next_send_seq(&self) -> u32 {
        self.seq.peek_next_outgoing()
    }
}

impl<S> ControlChannel<S>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    /// Frames and sends one control body. The sequence number is allocated
    /// automatically starting at zero; `v` is fixed to the protocol version.
    pub async fn send(
        &mut self,
        body: ControlBody,
        attempt_id: impl Into<String>,
        path_epoch: u32,
    ) -> Result<ControlEnvelope, ControlError> {
        if self.poisoned {
            return Err(ControlError::Closed);
        }

        let seq = self.seq.next_outgoing();
        let envelope = ControlEnvelope {
            v: CONTROL_VERSION,
            body,
            attempt_id: attempt_id.into(),
            path_epoch,
            seq,
        };

        match write_frame(&mut self.io, &envelope).await {
            Ok(()) => Ok(envelope),
            Err(err) => {
                if matches!(err, WireError::Io(_)) {
                    self.poisoned = true;
                }
                Err(err.into())
            }
        }
    }

    /// Reads the next new control message.
    ///
    /// * Clean EOF before a frame prefix returns `Ok(None)`.
    /// * A duplicate sequence number (same content) is skipped and the next
    ///   new message is awaited.
    /// * A conflicting sequence number, an invalid frame or an I/O error
    ///   poisons the channel; subsequent calls return [`ControlError::Closed`].
    pub async fn recv(&mut self) -> Result<Option<ControlEnvelope>, ControlError> {
        if self.poisoned {
            return Err(ControlError::Closed);
        }

        loop {
            let envelope = match read_frame(&mut self.io).await {
                Ok(Some(envelope)) => envelope,
                Ok(None) => return Ok(None),
                Err(err) => {
                    self.poisoned = true;
                    return Err(err.into());
                }
            };

            // Re-encode deterministically so the tracker compares the semantic
            // message content rather than irrelevant JSON whitespace.
            let encoded = match crate::nearby::wire::encode_frame(&envelope) {
                Ok(encoded) => encoded,
                Err(err) => {
                    self.poisoned = true;
                    return Err(err.into());
                }
            };

            match self.seq.check_incoming(envelope.seq, &encoded) {
                SeqCheck::New => return Ok(Some(envelope)),
                SeqCheck::Duplicate => continue,
                SeqCheck::Conflict => {
                    self.poisoned = true;
                    return Err(ControlError::SequenceConflict { seq: envelope.seq });
                }
            }
        }
    }
}

impl<S> AsyncRead for ControlChannel<S>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl<S> AsyncWrite for ControlChannel<S>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.io).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}
