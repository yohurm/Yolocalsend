//! The 20 byte binary rendezvous descriptor advertised over BLE, Wi-Fi Aware
//! and DNS-SD, plus the random rendezvous identifier (`rid`) it carries.

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::Rng;

use crate::nearby::{DESCRIPTOR_LEN, NEARBY_PROTOCOL_VERSION};

const RID_LEN: usize = 16;
const BASE64_RID_LEN: usize = 22;
const CAPABILITY_MASK: u16 = 0x01FF;

/// Random 16 byte rendezvous identifier, encoded as 22 characters of
/// unpadded Base64URL on the wire.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Rid(pub [u8; 16]);

impl Rid {
    pub fn random() -> Self {
        let mut bytes = [0u8; RID_LEN];
        rand::rng().fill_bytes(&mut bytes);
        Self(bytes)
    }

    pub fn to_base64url(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.0)
    }

    pub fn from_base64url(s: &str) -> Result<Self, DescriptorError> {
        if s.len() != BASE64_RID_LEN {
            return Err(DescriptorError::Rid);
        }
        let decoded = URL_SAFE_NO_PAD
            .decode(s)
            .map_err(|_| DescriptorError::Rid)?;
        let bytes: [u8; RID_LEN] = decoded
            .as_slice()
            .try_into()
            .map_err(|_| DescriptorError::Rid)?;
        Ok(Self(bytes))
    }

    /// Public marker shown to users: uppercase hex of the last two bytes.
    pub fn marker(&self) -> String {
        format!("{:02X}{:02X}", self.0[14], self.0[15])
    }
}

/// Role bits of the descriptor: bit 0 can send, bit 1 can receive.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Roles(pub u8);

impl Roles {
    pub const SEND: Self = Self(0b0000_0001);
    pub const RECEIVE: Self = Self(0b0000_0010);
    const KNOWN_BITS: u8 = Self::SEND.0 | Self::RECEIVE.0;

    /// Accepts only non-zero role bytes without reserved bits.
    pub fn from_bits(bits: u8) -> Result<Self, DescriptorError> {
        if bits == 0 || bits & !Self::KNOWN_BITS != 0 {
            return Err(DescriptorError::Roles);
        }
        Ok(Self(bits))
    }

    pub const fn bits(self) -> u8 {
        self.0
    }

    pub const fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }
}

impl std::ops::BitOr for Roles {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self::Output {
        Self(self.0 | rhs.0)
    }
}

/// Capability bits of the descriptor (bits 0..=7).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Capabilities(pub u16);

impl Capabilities {
    pub const GATT_CONTROL: Self = Self(1 << 0);
    pub const AWARE_CONTROL: Self = Self(1 << 1);
    pub const AWARE_DATA: Self = Self(1 << 2);
    pub const DIRECT: Self = Self(1 << 3);
    pub const APPLE_P2P: Self = Self(1 << 4);
    pub const HOST_HOTSPOT: Self = Self(1 << 5);
    pub const JOIN_HOTSPOT: Self = Self(1 << 6);
    pub const MANAGED_STREAM: Self = Self(1 << 7);
    pub const DIRECT_GROUP: Self = Self(1 << 8);

    /// Drops reserved high bits; reserved bits are ignored on read and written
    /// as zero.
    pub const fn from_bits(bits: u16) -> Self {
        Self(bits & CAPABILITY_MASK)
    }

    pub const fn bits(self) -> u16 {
        self.0
    }

    pub const fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }
}

impl std::ops::BitOr for Capabilities {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self::Output {
        Self((self.0 | rhs.0) & CAPABILITY_MASK)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NearbyDescriptor {
    pub version: u8,
    pub roles: Roles,
    pub capabilities: Capabilities,
    pub rid: Rid,
}

impl NearbyDescriptor {
    pub fn new(roles: Roles, capabilities: Capabilities, rid: Rid) -> Self {
        Self {
            version: NEARBY_PROTOCOL_VERSION,
            roles,
            capabilities,
            rid,
        }
    }

    pub fn encode(&self) -> [u8; DESCRIPTOR_LEN] {
        let mut out = [0u8; DESCRIPTOR_LEN];
        out[0] = self.version;
        out[1] = self.roles.bits();
        let caps = (self.capabilities.bits() & CAPABILITY_MASK).to_be_bytes();
        out[2..4].copy_from_slice(&caps);
        out[4..DESCRIPTOR_LEN].copy_from_slice(&self.rid.0);
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, DescriptorError> {
        if bytes.len() != DESCRIPTOR_LEN {
            return Err(DescriptorError::Length);
        }
        if bytes[0] != NEARBY_PROTOCOL_VERSION {
            return Err(DescriptorError::Version);
        }
        let roles = Roles::from_bits(bytes[1])?;
        let raw_caps = u16::from_be_bytes([bytes[2], bytes[3]]);
        let capabilities = Capabilities(raw_caps & CAPABILITY_MASK);
        let mut rid = [0u8; RID_LEN];
        rid.copy_from_slice(&bytes[4..DESCRIPTOR_LEN]);
        Ok(Self {
            version: NEARBY_PROTOCOL_VERSION,
            roles,
            capabilities,
            rid: Rid(rid),
        })
    }

    pub fn marker(&self) -> String {
        self.rid.marker()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum DescriptorError {
    #[error("descriptor length is not 20 bytes")]
    Length,
    #[error("unsupported descriptor version")]
    Version,
    #[error("invalid roles byte")]
    Roles,
    #[error("invalid rid")]
    Rid,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_rid() -> Rid {
        let mut bytes = [0u8; 16];
        for (i, b) in bytes.iter_mut().enumerate() {
            *b = (i as u8) + 1;
        }
        Rid(bytes)
    }

    #[test]
    fn descriptor_encodes_exact_layout_and_round_trips() {
        let rid = sample_rid();
        let descriptor = NearbyDescriptor::new(
            Roles::SEND | Roles::RECEIVE,
            Capabilities::GATT_CONTROL | Capabilities::DIRECT,
            rid,
        );
        let bytes = descriptor.encode();
        assert_eq!(bytes.len(), DESCRIPTOR_LEN);
        assert_eq!(bytes[0], 1);
        assert_eq!(bytes[1], 0b11);
        assert_eq!(u16::from_be_bytes([bytes[2], bytes[3]]), 0b0000_1001);
        assert_eq!(&bytes[4..20], &rid.0);

        let decoded = NearbyDescriptor::decode(&bytes).unwrap();
        assert_eq!(decoded, descriptor);
        assert_eq!(decoded.version, 1);
        assert_eq!(decoded.marker(), descriptor.marker());
    }

    #[test]
    fn capabilities_low_byte_is_big_endian_and_high_bits_are_ignored() {
        let rid = sample_rid();
        let descriptor = NearbyDescriptor::new(Roles::SEND, Capabilities(0xFFFF), rid);
        let bytes = descriptor.encode();
        assert_eq!(
            bytes[2], 0x01,
            "reserved high capability bits must be written as zero"
        );
        assert_eq!(bytes[3], 0xFF);

        let mut wire = bytes;
        wire[2] = 0xAB;
        wire[3] = 0x05;
        let decoded = NearbyDescriptor::decode(&wire).unwrap();
        assert_eq!(decoded.capabilities, Capabilities(0x0105));
    }

    #[test]
    fn capability_and_role_bit_helpers() {
        assert_eq!(Roles::SEND.bits(), 1);
        assert_eq!(Roles::RECEIVE.bits(), 2);
        assert!(Roles::from_bits(3).unwrap().contains(Roles::SEND));
        assert!(Roles::from_bits(3).unwrap().contains(Roles::RECEIVE));
        assert!(!Roles::SEND.contains(Roles::RECEIVE));
        assert_eq!((Roles::SEND | Roles::RECEIVE).bits(), 3);

        assert_eq!(Capabilities::GATT_CONTROL.bits(), 1);
        assert_eq!(Capabilities::MANAGED_STREAM.bits(), 1 << 7);
        assert_eq!(Capabilities::from_bits(0xFFFF).bits(), 0x01FF);
        let both = Capabilities::AWARE_CONTROL | Capabilities::AWARE_DATA;
        assert!(both.contains(Capabilities::AWARE_CONTROL));
        assert!(!both.contains(Capabilities::DIRECT));
    }

    #[test]
    fn rid_base64url_is_unpadded_and_validated() {
        let rid = sample_rid();
        let encoded = rid.to_base64url();
        assert_eq!(encoded.len(), 22);
        assert!(!encoded.contains('='));
        assert!(!encoded.contains('+'));
        assert!(!encoded.contains('/'));
        assert_eq!(Rid::from_base64url(&encoded).unwrap(), rid);

        assert_eq!(Rid::from_base64url(""), Err(DescriptorError::Rid));
        assert_eq!(
            Rid::from_base64url("AAAAAAAAAAAAAAAAAAAAAA"),
            Ok(Rid([0u8; 16]))
        );
        assert!(Rid::from_base64url("short").is_err());
        assert!(Rid::from_base64url(&format!("{encoded}A")).is_err());
        assert!(Rid::from_base64url(&format!("{}=", &encoded[..21])).is_err());
        assert!(Rid::from_base64url("!!!!!!!!!!!!!!!!!!!!!!").is_err());
    }

    #[test]
    fn marker_is_uppercase_hex_of_last_two_rid_bytes() {
        let rid = Rid([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 0xAB, 0xCD]);
        assert_eq!(rid.marker(), "ABCD");
        let descriptor = NearbyDescriptor::new(Roles::RECEIVE, Capabilities(0), rid);
        assert_eq!(descriptor.marker(), "ABCD");
    }

    #[test]
    fn decode_rejects_wrong_length_version_and_roles() {
        let valid =
            NearbyDescriptor::new(Roles::SEND, Capabilities::GATT_CONTROL, sample_rid()).encode();

        assert_eq!(NearbyDescriptor::decode(&[]), Err(DescriptorError::Length));
        assert_eq!(
            NearbyDescriptor::decode(&valid[..DESCRIPTOR_LEN - 1]),
            Err(DescriptorError::Length)
        );
        let mut too_long = valid.to_vec();
        too_long.push(0);
        assert_eq!(
            NearbyDescriptor::decode(&too_long),
            Err(DescriptorError::Length)
        );

        for bad_version in [0u8, 2, 0xFF] {
            let mut bytes = valid;
            bytes[0] = bad_version;
            assert_eq!(
                NearbyDescriptor::decode(&bytes),
                Err(DescriptorError::Version)
            );
        }

        for bad_roles in [0u8, 0b0000_0100, 0b0000_1000, 0b1000_0000, 0xFF] {
            let mut bytes = valid;
            bytes[1] = bad_roles;
            assert_eq!(
                NearbyDescriptor::decode(&bytes),
                Err(DescriptorError::Roles)
            );
        }
    }

    #[test]
    fn decode_accepts_each_single_role() {
        let mut bytes = NearbyDescriptor::new(Roles::SEND, Capabilities(0), sample_rid()).encode();
        bytes[1] = 1;
        assert_eq!(NearbyDescriptor::decode(&bytes).unwrap().roles, Roles::SEND);
        bytes[1] = 2;
        assert_eq!(
            NearbyDescriptor::decode(&bytes).unwrap().roles,
            Roles::RECEIVE
        );
    }
}
