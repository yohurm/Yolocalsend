//! Control wire format: a 4 byte big-endian length prefix followed by a
//! UTF-8 JSON `ControlEnvelope` (maximum 8 KiB of body), plus the per-stream
//! sequence tracker used for replay/duplicate/conflict detection.

use std::collections::HashMap;
use std::fmt;
use std::io::ErrorKind;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::Rng;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::nearby::descriptor::Rid;
use crate::nearby::grant::Ticket;

pub const CONTROL_VERSION: u8 = crate::nearby::NEARBY_PROTOCOL_VERSION;
pub const MAX_CONTROL_MESSAGE_BYTES: usize = crate::nearby::MAX_CONTROL_MESSAGE_BYTES;

const ATTEMPT_ID_LEN: usize = 16;
const BASE64_ATTEMPT_ID_LEN: usize = 22;
/// Incoming sequence numbers older than this window are treated as duplicates.
const SEQ_WINDOW: u32 = 64;

/// Random 16 byte attempt identifier, encoded as 22 characters of unpadded
/// Base64URL on the wire.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct AttemptId(pub [u8; 16]);

impl AttemptId {
    pub fn random() -> Self {
        let mut bytes = [0u8; ATTEMPT_ID_LEN];
        rand::rng().fill_bytes(&mut bytes);
        Self(bytes)
    }

    pub fn to_base64url(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.0)
    }

    pub fn from_base64url(s: &str) -> Result<Self, WireError> {
        if s.len() != BASE64_ATTEMPT_ID_LEN {
            return Err(WireError::InvalidAttemptId);
        }
        let decoded = URL_SAFE_NO_PAD
            .decode(s)
            .map_err(|_| WireError::InvalidAttemptId)?;
        let bytes: [u8; ATTEMPT_ID_LEN] = decoded
            .as_slice()
            .try_into()
            .map_err(|_| WireError::InvalidAttemptId)?;
        Ok(Self(bytes))
    }

    pub fn as_bytes(&self) -> &[u8; 16] {
        &self.0
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PathKind {
    Lan,
    Aware,
    Direct,
    AppleP2p,
    Hotspot,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ControlRole {
    Sender,
    Receiver,
}

/// Which transfer role hosts the temporary hotspot for a `Propose` of the
/// hotspot path. Older peers omit this field and fall back to the static
/// capability-derived host rule.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HotspotHostRole {
    Sender,
    Receiver,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PairingMode {
    None,
    System,
    Aware,
    Hotspot,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StreamKind {
    Gatt,
    Aware,
    DirectControl,
    Managed,
    Hotspot,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ControlBody {
    Hello {
        role: ControlRole,
        rid: String,
        capabilities: u16,
        pairing: PairingMode,
        stream: StreamKind,
    },
    Confirm {},
    Reject {
        reason: String,
    },
    Propose {
        path: PathKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        host: Option<HotspotHostRole>,
    },
    Accept {
        path: PathKind,
    },
    Unavailable {
        path: PathKind,
        reason: String,
    },
    LinkParameters {
        path: PathKind,
        #[serde(
            rename = "awarePassphrase",
            default,
            skip_serializing_if = "Option::is_none"
        )]
        aware_passphrase: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        ssid: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        passphrase: Option<String>,
        #[serde(rename = "joinKey", default, skip_serializing_if = "Option::is_none")]
        join_key: Option<String>,
        #[serde(rename = "securityType", default, skip_serializing_if = "Option::is_none")]
        security_type: Option<String>,
    },
    Ready {
        path: PathKind,
        port: u16,
        #[serde(
            rename = "reversePort",
            default,
            skip_serializing_if = "Option::is_none"
        )]
        reverse_port: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        address: Option<String>,
        #[serde(rename = "streamId", default, skip_serializing_if = "Option::is_none")]
        stream_id: Option<u64>,
    },
    Grant {
        ticket: String,
        #[serde(
            rename = "expiresInMs",
            default,
            skip_serializing_if = "Option::is_none"
        )]
        expires_in_ms: Option<u32>,
    },
    Abort {
        reason: String,
        #[serde(
            rename = "failedPathEpoch",
            default,
            skip_serializing_if = "Option::is_none"
        )]
        failed_path_epoch: Option<u32>,
    },
    Released {
        reason: String,
    },
}

fn redacted_option(option: &Option<String>) -> Option<&'static str> {
    option.as_ref().map(|_| "[REDACTED]")
}

impl fmt::Debug for ControlBody {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ControlBody::Hello {
                role,
                rid,
                capabilities,
                pairing,
                stream,
            } => f
                .debug_struct("Hello")
                .field("role", role)
                .field("rid", rid)
                .field("capabilities", capabilities)
                .field("pairing", pairing)
                .field("stream", stream)
                .finish(),
            ControlBody::Confirm {} => f.write_str("Confirm"),
            ControlBody::Reject { reason } => {
                f.debug_struct("Reject").field("reason", reason).finish()
            }
            ControlBody::Propose { path, host } => f
                .debug_struct("Propose")
                .field("path", path)
                .field("host", host)
                .finish(),
            ControlBody::Accept { path } => f.debug_struct("Accept").field("path", path).finish(),
            ControlBody::Unavailable { path, reason } => f
                .debug_struct("Unavailable")
                .field("path", path)
                .field("reason", reason)
                .finish(),
            ControlBody::LinkParameters {
                path,
                aware_passphrase,
                ssid,
                passphrase,
                join_key,
                security_type,
            } => f
                .debug_struct("LinkParameters")
                .field("path", path)
                .field("aware_passphrase", &redacted_option(aware_passphrase))
                .field("ssid", &redacted_option(ssid))
                .field("passphrase", &redacted_option(passphrase))
                .field("join_key", &redacted_option(join_key))
                .field("security_type", &security_type)
                .finish(),
            ControlBody::Ready {
                path,
                port,
                reverse_port,
                address,
                stream_id,
            } => f
                .debug_struct("Ready")
                .field("path", path)
                .field("port", port)
                .field("reverse_port", reverse_port)
                .field("address", address)
                .field("stream_id", stream_id)
                .finish(),
            ControlBody::Grant {
                ticket: _,
                expires_in_ms,
            } => f
                .debug_struct("Grant")
                .field("ticket", &"[REDACTED]")
                .field("expires_in_ms", expires_in_ms)
                .finish(),
            ControlBody::Abort {
                reason,
                failed_path_epoch,
            } => f
                .debug_struct("Abort")
                .field("reason", reason)
                .field("failed_path_epoch", failed_path_epoch)
                .finish(),
            ControlBody::Released { reason } => {
                f.debug_struct("Released").field("reason", reason).finish()
            }
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ControlEnvelope {
    pub v: u8,
    #[serde(flatten)]
    pub body: ControlBody,
    pub attempt_id: String,
    pub path_epoch: u32,
    pub seq: u32,
}

impl fmt::Debug for ControlEnvelope {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ControlEnvelope")
            .field("v", &self.v)
            .field("body", &self.body)
            .field("attempt_id", &self.attempt_id)
            .field("path_epoch", &self.path_epoch)
            .field("seq", &self.seq)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum WireError {
    #[error("control message exceeds maximum size")]
    FrameTooLarge,
    #[error("truncated control frame")]
    Truncated,
    #[error("control frame length does not match its prefix")]
    LengthMismatch,
    #[error("invalid control JSON: {0}")]
    InvalidJson(String),
    #[error("unsupported control version: {0}")]
    UnsupportedVersion(u8),
    #[error("invalid attemptId")]
    InvalidAttemptId,
    #[error("invalid rid")]
    InvalidRid,
    #[error("invalid ticket")]
    InvalidTicket,
    #[error("invalid control body: {0}")]
    InvalidBody(&'static str),
    #[error("failed to encode control message: {0}")]
    Encode(String),
    #[error("i/o error: {0}")]
    Io(ErrorKind),
}

fn validate_envelope(envelope: &ControlEnvelope) -> Result<(), WireError> {
    if envelope.v != CONTROL_VERSION {
        return Err(WireError::UnsupportedVersion(envelope.v));
    }
    AttemptId::from_base64url(&envelope.attempt_id)?;
    match &envelope.body {
        ControlBody::Hello { rid, .. } => {
            Rid::from_base64url(rid).map_err(|_| WireError::InvalidRid)?;
        }
        ControlBody::Grant { ticket, .. } => {
            Ticket::from_base64url(ticket).map_err(|_| WireError::InvalidTicket)?;
        }
        ControlBody::Ready {
            port, reverse_port, ..
        } => {
            if *port == 0 {
                return Err(WireError::InvalidBody("ready port must be non-zero"));
            }
            if *reverse_port == Some(0) {
                return Err(WireError::InvalidBody("reverse port must be non-zero"));
            }
        }
        ControlBody::Confirm {}
        | ControlBody::Reject { .. }
        | ControlBody::Accept { .. }
        | ControlBody::Unavailable { .. }
        | ControlBody::LinkParameters { .. }
        | ControlBody::Abort { .. }
        | ControlBody::Released { .. } => {}
        ControlBody::Propose { path, host } => {
            if host.is_some() && *path != PathKind::Hotspot {
                return Err(WireError::InvalidBody(
                    "propose host is only valid for the hotspot path",
                ));
            }
        }
    }
    Ok(())
}

/// Encodes one control frame (4 byte big-endian body length + UTF-8 JSON).
pub fn encode_frame(envelope: &ControlEnvelope) -> Result<Vec<u8>, WireError> {
    validate_envelope(envelope)?;
    let body = serde_json::to_vec(envelope).map_err(|e| WireError::Encode(e.to_string()))?;
    if body.len() > MAX_CONTROL_MESSAGE_BYTES {
        return Err(WireError::FrameTooLarge);
    }
    let mut frame = Vec::with_capacity(4 + body.len());
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(&body);
    Ok(frame)
}

/// Decodes exactly one complete control frame, validating the length prefix,
/// size limit and envelope fields.
pub fn decode_frame(frame: &[u8]) -> Result<ControlEnvelope, WireError> {
    if frame.len() < 4 {
        return Err(WireError::Truncated);
    }
    let declared = u32::from_be_bytes([frame[0], frame[1], frame[2], frame[3]]) as usize;
    if declared > MAX_CONTROL_MESSAGE_BYTES {
        return Err(WireError::FrameTooLarge);
    }
    let expected_len = 4 + declared;
    if frame.len() < expected_len {
        return Err(WireError::Truncated);
    }
    if frame.len() > expected_len {
        return Err(WireError::LengthMismatch);
    }
    let envelope: ControlEnvelope =
        serde_json::from_slice(&frame[4..]).map_err(|e| WireError::InvalidJson(e.to_string()))?;
    validate_envelope(&envelope)?;
    Ok(envelope)
}

pub async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    envelope: &ControlEnvelope,
) -> Result<(), WireError> {
    let frame = encode_frame(envelope)?;
    writer
        .write_all(&frame)
        .await
        .map_err(|e| WireError::Io(e.kind()))
}

/// Reads one control frame. A clean EOF before the length prefix returns
/// `Ok(None)`; EOF in the middle of a frame is an error.
pub async fn read_frame<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<ControlEnvelope>, WireError> {
    let mut prefix = [0u8; 4];
    let mut filled = 0;
    while filled < prefix.len() {
        match reader.read(&mut prefix[filled..]).await {
            Ok(0) => {
                if filled == 0 {
                    return Ok(None);
                }
                return Err(WireError::Truncated);
            }
            Ok(n) => filled += n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(WireError::Io(e.kind())),
        }
    }
    let declared = u32::from_be_bytes(prefix) as usize;
    if declared > MAX_CONTROL_MESSAGE_BYTES {
        return Err(WireError::FrameTooLarge);
    }
    let mut frame = vec![0u8; 4 + declared];
    frame[..4].copy_from_slice(&prefix);
    reader
        .read_exact(&mut frame[4..])
        .await
        .map_err(|e| match e.kind() {
            ErrorKind::UnexpectedEof => WireError::Truncated,
            kind => WireError::Io(kind),
        })?;
    let envelope = decode_frame(&frame)?;
    Ok(Some(envelope))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SeqCheck {
    New,
    Duplicate,
    Conflict,
}

/// Tracks outgoing sequence numbers and an incoming bounded sliding window.
/// The same sequence with identical bytes is a duplicate; with different bytes
/// it is a conflict. Sequences older than the window are reported as
/// duplicates and never overwrite stored state.
pub struct SeqTracker {
    next_outgoing: u32,
    max_seen: Option<u32>,
    seen: HashMap<u32, Vec<u8>>,
}

impl SeqTracker {
    pub fn new() -> Self {
        Self {
            next_outgoing: 0,
            max_seen: None,
            seen: HashMap::new(),
        }
    }

    /// Returns the next outgoing sequence number, starting at zero.
    pub fn next_outgoing(&mut self) -> u32 {
        let current = self.next_outgoing;
        self.next_outgoing = self.next_outgoing.wrapping_add(1);
        current
    }

    /// Returns the sequence number the next outgoing message will use,
    /// without consuming it.
    pub fn peek_next_outgoing(&self) -> u32 {
        self.next_outgoing
    }

    pub fn check_incoming(&mut self, seq: u32, encoded_message: &[u8]) -> SeqCheck {
        if let Some(existing) = self.seen.get(&seq) {
            return if existing.as_slice() == encoded_message {
                SeqCheck::Duplicate
            } else {
                SeqCheck::Conflict
            };
        }
        match self.max_seen {
            Some(max) => {
                if seq < max && max - seq >= SEQ_WINDOW {
                    return SeqCheck::Duplicate;
                }
                if seq > max {
                    self.max_seen = Some(seq);
                    let cutoff = seq.saturating_sub(SEQ_WINDOW - 1);
                    self.seen.retain(|&seen_seq, _| seen_seq >= cutoff);
                }
            }
            None => {
                self.max_seen = Some(seq);
            }
        }
        self.seen.insert(seq, encoded_message.to_vec());
        SeqCheck::New
    }
}

impl Default for SeqTracker {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn attempt() -> AttemptId {
        AttemptId([7u8; 16])
    }

    fn envelope(body: ControlBody) -> ControlEnvelope {
        ControlEnvelope {
            v: CONTROL_VERSION,
            body,
            attempt_id: attempt().to_base64url(),
            path_epoch: 2,
            seq: 3,
        }
    }

    fn valid_ticket() -> String {
        Ticket::random().to_base64url()
    }

    fn valid_rid() -> String {
        Rid([9u8; 16]).to_base64url()
    }

    fn frame_with_json(value: serde_json::Value) -> Vec<u8> {
        let body = serde_json::to_vec(&value).unwrap();
        let mut frame = Vec::with_capacity(4 + body.len());
        frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
        frame.extend_from_slice(&body);
        frame
    }

    fn raw_frame(body: &[u8], declared: u32) -> Vec<u8> {
        let mut frame = declared.to_be_bytes().to_vec();
        frame.extend_from_slice(body);
        frame
    }

    #[test]
    fn attempt_id_base64url_is_22_chars_and_validated() {
        let id = AttemptId::random();
        let encoded = id.to_base64url();
        assert_eq!(encoded.len(), 22);
        assert!(!encoded.contains('='));
        assert_eq!(AttemptId::from_base64url(&encoded).unwrap(), id);
        assert_eq!(id.as_bytes().len(), 16);

        assert_eq!(
            AttemptId::from_base64url(""),
            Err(WireError::InvalidAttemptId)
        );
        assert_eq!(
            AttemptId::from_base64url("abc"),
            Err(WireError::InvalidAttemptId)
        );
        assert!(AttemptId::from_base64url(&format!("{encoded}A")).is_err());
        assert!(AttemptId::from_base64url("!!!!!!!!!!!!!!!!!!!!!!").is_err());
        let padded = format!("{}==", &encoded[..20]);
        assert!(AttemptId::from_base64url(&padded).is_err());
    }

    #[test]
    fn enum_variants_serialize_with_exact_wire_names() {
        assert_eq!(serde_json::to_string(&PathKind::Lan).unwrap(), "\"lan\"");
        assert_eq!(
            serde_json::to_string(&PathKind::Aware).unwrap(),
            "\"aware\""
        );
        assert_eq!(
            serde_json::to_string(&PathKind::Direct).unwrap(),
            "\"direct\""
        );
        assert_eq!(
            serde_json::to_string(&PathKind::AppleP2p).unwrap(),
            "\"appleP2p\""
        );
        assert_eq!(
            serde_json::to_string(&PathKind::Hotspot).unwrap(),
            "\"hotspot\""
        );

        assert_eq!(
            serde_json::to_string(&ControlRole::Sender).unwrap(),
            "\"sender\""
        );
        assert_eq!(
            serde_json::to_string(&ControlRole::Receiver).unwrap(),
            "\"receiver\""
        );
        assert_eq!(
            serde_json::to_string(&PairingMode::None).unwrap(),
            "\"none\""
        );
        assert_eq!(
            serde_json::to_string(&PairingMode::System).unwrap(),
            "\"system\""
        );
        assert_eq!(
            serde_json::to_string(&PairingMode::Aware).unwrap(),
            "\"aware\""
        );
        assert_eq!(
            serde_json::to_string(&PairingMode::Hotspot).unwrap(),
            "\"hotspot\""
        );
        assert_eq!(
            serde_json::to_string(&StreamKind::Gatt).unwrap(),
            "\"gatt\""
        );
        assert_eq!(
            serde_json::to_string(&StreamKind::Aware).unwrap(),
            "\"aware\""
        );
        assert_eq!(
            serde_json::to_string(&StreamKind::DirectControl).unwrap(),
            "\"directControl\""
        );
        assert_eq!(
            serde_json::to_string(&StreamKind::Managed).unwrap(),
            "\"managed\""
        );
        assert_eq!(
            serde_json::to_string(&StreamKind::Hotspot).unwrap(),
            "\"hotspot\""
        );
    }

    #[test]
    fn envelope_json_uses_camel_case_and_omits_none_options() {
        let env = envelope(ControlBody::LinkParameters {
            path: PathKind::Hotspot,
            aware_passphrase: Some("aware-secret".into()),
            ssid: Some("ssid".into()),
            passphrase: None,
            join_key: Some("join-secret".into()),
            security_type: Some("wpa2Wpa3".into()),
        });
        let json = serde_json::to_string(&env).unwrap();
        assert!(json.contains("\"v\":1"));
        assert!(json.contains("\"type\":\"LinkParameters\""));
        assert!(json.contains("\"path\":\"hotspot\""));
        assert!(json.contains("\"awarePassphrase\":\"aware-secret\""));
        assert!(json.contains("\"joinKey\":\"join-secret\""));
        assert!(json.contains("\"attemptId\""));
        assert!(json.contains("\"pathEpoch\":2"));
        assert!(json.contains("\"seq\":3"));
        assert!(!json.contains("aware_passphrase"));
        assert!(!json.contains("join_key"));
        assert!(!json.contains("passphrase\":null"));

        let ready = serde_json::to_string(&envelope(ControlBody::Ready {
            path: PathKind::Aware,
            port: 4242,
            reverse_port: Some(4243),
            address: Some("fe80::1".into()),
            stream_id: Some(99),
        }))
        .unwrap();
        assert!(ready.contains("\"reversePort\":4243"));
        assert!(ready.contains("\"streamId\":99"));

        let grant = serde_json::to_string(&envelope(ControlBody::Grant {
            ticket: valid_ticket(),
            expires_in_ms: Some(60_000),
        }))
        .unwrap();
        assert!(grant.contains("\"expiresInMs\":60000"));

        let abort = serde_json::to_string(&envelope(ControlBody::Abort {
            reason: "timeout".into(),
            failed_path_epoch: Some(4),
        }))
        .unwrap();
        assert!(abort.contains("\"failedPathEpoch\":4"));

        let confirm = serde_json::to_string(&envelope(ControlBody::Confirm {})).unwrap();
        assert!(confirm.contains("\"type\":\"Confirm\""));
    }

    #[test]
    fn deserialization_defaults_missing_option_fields_to_none() {
        let json = format!(
            r#"{{"v":1,"type":"LinkParameters","path":"aware","attemptId":"{}","pathEpoch":0,"seq":0}}"#,
            attempt().to_base64url()
        );
        let envelope: ControlEnvelope = serde_json::from_str(&json).unwrap();
        assert_eq!(
            envelope.body,
            ControlBody::LinkParameters {
                path: PathKind::Aware,
                aware_passphrase: None,
                ssid: None,
                passphrase: None,
                join_key: None,
                security_type: None,
            }
        );
    }

    #[test]
    fn hotspot_propose_host_role_round_trips_and_absent_host_is_omitted() {
        let with_host = envelope(ControlBody::Propose {
            path: PathKind::Hotspot,
            host: Some(HotspotHostRole::Sender),
        });
        let frame = encode_frame(&with_host).unwrap();
        assert_eq!(
            decode_frame(&frame).unwrap().body,
            ControlBody::Propose {
                path: PathKind::Hotspot,
                host: Some(HotspotHostRole::Sender),
            }
        );

        let without_host = envelope(ControlBody::Propose {
            path: PathKind::Hotspot,
            host: None,
        });
        let frame = encode_frame(&without_host).unwrap();
        assert!(!String::from_utf8_lossy(&frame[4..]).contains("\"host\""));
        assert_eq!(decode_frame(&frame).unwrap().body, without_host.body);
    }

    #[test]
    fn every_control_body_round_trips_through_a_frame() {
        let bodies = vec![
            ControlBody::Hello {
                role: ControlRole::Sender,
                rid: valid_rid(),
                capabilities: 0x0005,
                pairing: PairingMode::Aware,
                stream: StreamKind::Gatt,
            },
            ControlBody::Confirm {},
            ControlBody::Reject {
                reason: "user-rejected".into(),
            },
            ControlBody::Propose {
                path: PathKind::Direct,
                host: None,
            },
            ControlBody::Accept {
                path: PathKind::AppleP2p,
            },
            ControlBody::Unavailable {
                path: PathKind::Aware,
                reason: "busy".into(),
            },
            ControlBody::LinkParameters {
                path: PathKind::Aware,
                aware_passphrase: Some("pass".into()),
                ssid: None,
                passphrase: None,
                join_key: Some("key".into()),
                security_type: None,
            },
            ControlBody::Ready {
                path: PathKind::Hotspot,
                port: 53318,
                reverse_port: Some(53319),
                address: Some("192.168.49.1".into()),
                stream_id: Some(0xDEAD_BEEF),
            },
            ControlBody::Grant {
                ticket: valid_ticket(),
                expires_in_ms: Some(60_000),
            },
            ControlBody::Abort {
                reason: "failed".into(),
                failed_path_epoch: Some(1),
            },
            ControlBody::Released {
                reason: "done".into(),
            },
        ];
        for body in bodies {
            let env = envelope(body);
            let frame = encode_frame(&env).unwrap();
            let declared = u32::from_be_bytes(frame[..4].try_into().unwrap()) as usize;
            assert_eq!(declared, frame.len() - 4);
            let decoded = decode_frame(&frame).unwrap();
            assert_eq!(decoded, env);
        }
    }

    #[test]
    fn encode_frame_enforces_the_8kib_body_limit() {
        let env = envelope(ControlBody::Reject {
            reason: "x".repeat(MAX_CONTROL_MESSAGE_BYTES),
        });
        assert_eq!(encode_frame(&env), Err(WireError::FrameTooLarge));
    }

    #[test]
    fn decode_frame_rejects_bad_prefix_length_and_truncation() {
        assert_eq!(decode_frame(&[]), Err(WireError::Truncated));
        assert_eq!(decode_frame(&[0, 0, 0]), Err(WireError::Truncated));
        // Limit is checked from the prefix before the body is available.
        assert_eq!(
            decode_frame(&((MAX_CONTROL_MESSAGE_BYTES as u32 + 1).to_be_bytes())),
            Err(WireError::FrameTooLarge)
        );
        assert_eq!(
            decode_frame(&raw_frame(b"{}", 10)),
            Err(WireError::Truncated)
        );
        let mut extra = encode_frame(&envelope(ControlBody::Confirm {})).unwrap();
        extra.push(0);
        assert_eq!(decode_frame(&extra), Err(WireError::LengthMismatch));
        assert!(matches!(
            decode_frame(&raw_frame(b"", 0)),
            Err(WireError::InvalidJson(_))
        ));
    }

    #[test]
    fn decode_frame_rejects_invalid_json_and_invalid_control_bodies() {
        assert!(matches!(
            decode_frame(&raw_frame(b"{not json", 9)),
            Err(WireError::InvalidJson(_))
        ));
        let missing_path = format!(
            r#"{{"v":1,"type":"Propose","attemptId":"{}","pathEpoch":0,"seq":0}}"#,
            attempt().to_base64url()
        );
        assert!(matches!(
            decode_frame(&frame_with_json(
                serde_json::from_str(&missing_path).unwrap()
            )),
            Err(WireError::InvalidJson(_))
        ));
        let bad_path = format!(
            r#"{{"v":1,"type":"Propose","path":"telepathy","attemptId":"{}","pathEpoch":0,"seq":0}}"#,
            attempt().to_base64url()
        );
        assert!(matches!(
            decode_frame(&frame_with_json(serde_json::from_str(&bad_path).unwrap())),
            Err(WireError::InvalidJson(_))
        ));
        let bad_type = format!(
            r#"{{"v":1,"type":"Hack","attemptId":"{}","pathEpoch":0,"seq":0}}"#,
            attempt().to_base64url()
        );
        assert!(matches!(
            decode_frame(&frame_with_json(serde_json::from_str(&bad_type).unwrap())),
            Err(WireError::InvalidJson(_))
        ));
    }

    #[test]
    fn decode_frame_validates_envelope_fields() {
        let base = |body: serde_json::Value| {
            let mut obj = serde_json::Map::new();
            obj.insert("v".into(), serde_json::json!(1));
            obj.insert(
                "attemptId".into(),
                serde_json::json!(attempt().to_base64url()),
            );
            obj.insert("pathEpoch".into(), serde_json::json!(0));
            obj.insert("seq".into(), serde_json::json!(0));
            if let serde_json::Value::Object(body) = body {
                for (k, v) in body {
                    obj.insert(k, v);
                }
            }
            serde_json::Value::Object(obj)
        };

        // v != 1
        let mut bad_version = base(serde_json::json!({"type": "Confirm"}));
        bad_version["v"] = serde_json::json!(2);
        assert_eq!(
            decode_frame(&frame_with_json(bad_version)),
            Err(WireError::UnsupportedVersion(2))
        );

        // attemptId wrong length
        let mut bad_attempt = base(serde_json::json!({"type": "Confirm"}));
        bad_attempt["attemptId"] = serde_json::json!("short");
        assert_eq!(
            decode_frame(&frame_with_json(bad_attempt)),
            Err(WireError::InvalidAttemptId)
        );

        // Hello rid must be a 16 byte base64url value.
        let bad_rid = base(serde_json::json!({
            "type": "Hello",
            "role": "sender",
            "rid": "short",
            "capabilities": 0,
            "pairing": "none",
            "stream": "gatt"
        }));
        assert_eq!(
            decode_frame(&frame_with_json(bad_rid)),
            Err(WireError::InvalidRid)
        );

        // Grant ticket must be a 32 byte base64url value.
        let bad_ticket = base(serde_json::json!({"type": "Grant", "ticket": "short"}));
        assert_eq!(
            decode_frame(&frame_with_json(bad_ticket)),
            Err(WireError::InvalidTicket)
        );

        // Ready port must be non-zero.
        let zero_port = base(serde_json::json!({
            "type": "Ready",
            "path": "aware",
            "port": 0
        }));
        assert_eq!(
            decode_frame(&frame_with_json(zero_port)),
            Err(WireError::InvalidBody("ready port must be non-zero"))
        );
        let zero_reverse = base(serde_json::json!({
            "type": "Ready",
            "path": "aware",
            "port": 1234,
            "reversePort": 0
        }));
        assert_eq!(
            decode_frame(&frame_with_json(zero_reverse)),
            Err(WireError::InvalidBody("reverse port must be non-zero"))
        );

        // A well-formed Ready still decodes.
        let good_ready = base(serde_json::json!({
            "type": "Ready",
            "path": "direct",
            "port": 53318,
            "reversePort": 53319
        }));
        assert!(decode_frame(&frame_with_json(good_ready)).is_ok());
    }

    #[tokio::test]
    async fn async_read_and_write_frames_and_clean_eof() {
        let (mut writer, mut reader) = tokio::io::duplex(1024);
        let first = envelope(ControlBody::Propose {
            path: PathKind::Aware,
            host: None,
        });
        let second = envelope(ControlBody::Confirm {});
        write_frame(&mut writer, &first).await.unwrap();
        write_frame(&mut writer, &second).await.unwrap();
        assert_eq!(read_frame(&mut reader).await.unwrap(), Some(first));
        assert_eq!(read_frame(&mut reader).await.unwrap(), Some(second));
        drop(writer);
        assert_eq!(read_frame(&mut reader).await.unwrap(), None);
    }

    #[tokio::test]
    async fn async_read_frame_rejects_partial_prefix_and_oversized_prefix() {
        let (mut writer, mut reader) = tokio::io::duplex(64);
        writer.write_all(&[0, 0]).await.unwrap();
        drop(writer);
        assert_eq!(read_frame(&mut reader).await, Err(WireError::Truncated));

        let (mut writer, mut reader) = tokio::io::duplex(64);
        writer
            .write_all(&(MAX_CONTROL_MESSAGE_BYTES as u32 + 1).to_be_bytes())
            .await
            .unwrap();
        assert_eq!(read_frame(&mut reader).await, Err(WireError::FrameTooLarge));
        drop(writer);
    }

    #[tokio::test]
    async fn async_read_frame_rejects_truncated_body_without_waiting_for_more() {
        let frame = encode_frame(&envelope(ControlBody::Confirm {})).unwrap();
        let (mut writer, mut reader) = tokio::io::duplex(frame.len() + 16);
        writer.write_all(&frame[..frame.len() - 1]).await.unwrap();
        drop(writer);
        assert_eq!(read_frame(&mut reader).await, Err(WireError::Truncated));
    }

    #[test]
    fn debug_redacts_link_parameters_and_grant_secrets() {
        let params = envelope(ControlBody::LinkParameters {
            path: PathKind::Hotspot,
            aware_passphrase: Some("AWARE-SECRET".into()),
            ssid: Some("SSID-SECRET".into()),
            passphrase: Some("WIFI-SECRET".into()),
            join_key: Some("JOIN-SECRET".into()),
            security_type: Some("wpa2".into()),
        });
        let debug = format!("{params:?}");
        assert!(debug.contains("[REDACTED]"));
        for secret in ["AWARE-SECRET", "SSID-SECRET", "WIFI-SECRET", "JOIN-SECRET"] {
            assert!(!debug.contains(secret), "debug leaked {secret}: {debug}");
        }

        let ticket = valid_ticket();
        let grant = envelope(ControlBody::Grant {
            ticket: ticket.clone(),
            expires_in_ms: Some(60_000),
        });
        let debug = format!("{grant:?}");
        assert!(debug.contains("[REDACTED]"));
        assert!(!debug.contains(&ticket));
        assert!(format!("{:?}", grant.body).contains("Grant"));
    }

    #[test]
    fn sequence_tracker_outgoing_starts_at_zero() {
        let mut tracker = SeqTracker::new();
        assert_eq!(tracker.next_outgoing(), 0);
        assert_eq!(tracker.next_outgoing(), 1);
        assert_eq!(tracker.next_outgoing(), 2);
        let mut default_tracker = SeqTracker::default();
        assert_eq!(default_tracker.next_outgoing(), 0);
    }

    #[test]
    fn sequence_tracker_detects_new_duplicate_and_conflict() {
        let mut tracker = SeqTracker::new();
        assert_eq!(tracker.check_incoming(0, b"hello"), SeqCheck::New);
        assert_eq!(tracker.check_incoming(0, b"hello"), SeqCheck::Duplicate);
        assert_eq!(tracker.check_incoming(0, b"tampered"), SeqCheck::Conflict);
        // A conflict must not overwrite the originally accepted message.
        assert_eq!(tracker.check_incoming(0, b"hello"), SeqCheck::Duplicate);
        assert_eq!(tracker.check_incoming(1, b"next"), SeqCheck::New);
        assert_eq!(tracker.check_incoming(2, b"third"), SeqCheck::New);
    }

    #[test]
    fn sequence_tracker_accepts_within_window_reordering_and_evicts_old() {
        let mut tracker = SeqTracker::new();
        assert_eq!(tracker.check_incoming(5, b"five"), SeqCheck::New);
        // Late arrivals still inside the window are new.
        assert_eq!(tracker.check_incoming(0, b"zero"), SeqCheck::New);
        assert_eq!(tracker.check_incoming(0, b"zero"), SeqCheck::Duplicate);
        assert_eq!(tracker.check_incoming(0, b"different"), SeqCheck::Conflict);

        // Jump ahead; sequences older than the window become duplicates even
        // with different content and never modify stored state.
        let jump = 5 + SEQ_WINDOW;
        assert_eq!(tracker.check_incoming(jump, b"jump"), SeqCheck::New);
        assert_eq!(tracker.check_incoming(0, b"different"), SeqCheck::Duplicate);
        assert_eq!(tracker.check_incoming(5, b"different"), SeqCheck::Duplicate);
        assert!(tracker.seen.len() <= SEQ_WINDOW as usize);
        assert_eq!(tracker.check_incoming(jump, b"jump"), SeqCheck::Duplicate);
        assert_eq!(tracker.check_incoming(jump, b"tamper"), SeqCheck::Conflict);
    }

    #[test]
    fn sequence_tracker_window_is_bounded() {
        let mut tracker = SeqTracker::new();
        for seq in 0..(SEQ_WINDOW * 4) {
            let bytes = seq.to_be_bytes();
            assert_eq!(tracker.check_incoming(seq, &bytes), SeqCheck::New);
        }
        assert!(tracker.seen.len() <= SEQ_WINDOW as usize);
        // The most recent window entries remain tracked.
        let latest = SEQ_WINDOW * 4 - 1;
        assert_eq!(
            tracker.check_incoming(latest, &latest.to_be_bytes()),
            SeqCheck::Duplicate
        );
        assert_eq!(
            tracker.check_incoming(latest, b"different"),
            SeqCheck::Conflict
        );
    }
}
