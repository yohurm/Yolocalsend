//! Nearby discovery and offline direct transfer.
//!
//! This module implements the platform independent parts of the architecture
//! described in `docs/nearby/README.md` and `docs/nearby/implementation.md`:
//! the 20 byte rendezvous descriptor, the control wire format, the Aware
//! datagram stream, route leases, one-time bind grants, the bind request and
//! ingress admission.
//!
//! The API of the individual modules is frozen in
//! `docs/nearby/engineering-contract.md`; other modules of this crate and the
//! Flutter plugin build against it.

pub mod admission;
pub mod bind;
pub mod control;
pub mod datagram;
pub mod descriptor;
pub mod direct;
pub mod grant;
pub mod lease;
pub mod server_state;
pub mod wire;

/// Version of the rendezvous descriptor and the control wire format.
pub const NEARBY_PROTOCOL_VERSION: u8 = 1;

/// BLE service UUID used for scanning and advertising.
pub const BLE_SERVICE_UUID: &str = "f59fb957-702a-4a90-9a7f-058fede2aa9a";
/// GATT characteristic that returns the 20 byte descriptor.
pub const GATT_DESCRIPTOR_UUID: &str = "762e4203-41f1-4b69-8497-cebeb7c5a6d3";
/// GATT characteristic written by the scanner (with response).
pub const GATT_CONTROL_UP_UUID: &str = "8404c362-2099-40f3-901c-2cbaffadae49";
/// GATT characteristic indicated by the advertiser.
pub const GATT_CONTROL_DOWN_UUID: &str = "dfdee688-2214-4a57-a5a9-14aa4ff5dba9";

/// Wi-Fi Aware service name.
pub const AWARE_SERVICE_NAME: &str = "yolocal-nearby";
/// Bonjour / DNS-SD service type.
pub const BONJOUR_SERVICE_TYPE: &str = "_yolocal._tcp";

/// TCP port of the restricted Direct/hotspot control listener.
pub const DIRECT_CONTROL_PORT: u16 = 53318;

/// Length of the rendezvous descriptor in bytes.
pub const DESCRIPTOR_LEN: usize = 20;

/// Maximum length of one control JSON message (without the 4 byte prefix).
pub const MAX_CONTROL_MESSAGE_BYTES: usize = 8192;

/// Maximum length of the bind request body.
pub const MAX_BIND_BODY_BYTES: usize = 1024;

/// Path of the one-time bind request on a temporary entrance.
pub const BIND_PATH: &str = "/yolocalsend/nearby/v1/bind";

/// ALPN protocol identifier of the nearby control TLS session.
pub const CONTROL_ALPN: &[u8] = b"yolocal-nearby/1";
