//! Ingress admission. While a temporary network is being prepared the existing
//! wildcard listener freezes the original LAN entrances: local destination
//! address, interface index, prefix length and IPv6 scope. A connection is
//! admitted as ordinary LAN only when both its local destination and its
//! actual ingress interface belong to that frozen set and the peer source is
//! provably on-link. Everything else is a restricted nearby entrance until it
//! binds.
//!
//! Interface ownership is established from two sources:
//! - the OS interface table (`if-addrs`) reverse lookup of the local
//!   destination address. This is only a *candidate*: the same address can be
//!   assigned to several interfaces and one interface's subnet can overlap
//!   another interface (VPN/overlay/secondary Wi-Fi).
//! - a kernel attestation for the accepted socket when the platform provides
//!   one (Linux `IP_PKTINFO` / `IPV6_PKTINFO`). Whenever the table is
//!   ambiguous or overlapping, or the platform cannot provide a kernel ingress
//!   index, the connection is fail-closed as a temporary entrance.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use crate::nearby::wire::ControlRole;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EntranceKind {
    Lan,
    NearbyUnbound,
    NearbyBound,
}

/// One frozen original-LAN entrance: the local destination address together
/// with the interface ownership facts captured when the restriction began.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LanBinding {
    pub ip: IpAddr,
    /// OS interface index of the interface that owns `ip`.
    pub ifindex: Option<u32>,
    /// CIDR prefix length of `ip` on that interface.
    pub prefix_len: Option<u8>,
    /// IPv6 scope id for link-local addresses (the owning interface index).
    pub scope_id: Option<u32>,
}

impl LanBinding {
    /// Builds a binding from raw interface table facts. IPv6 link-local
    /// addresses carry their interface index as scope id.
    pub fn from_address(ip: IpAddr, ifindex: Option<u32>, prefix_len: Option<u8>) -> Self {
        let scope_id = match ip {
            IpAddr::V6(v6) if v6.is_unicast_link_local() => ifindex,
            _ => None,
        };
        Self {
            ip,
            ifindex,
            prefix_len,
            scope_id,
        }
    }

    /// A binding with only an address (no interface ownership) can never prove
    /// LAN membership while restricted; it is kept only for legacy callers and
    /// the diagnostic [`EntrancePolicy::classify`] view.
    pub fn is_provable(&self) -> bool {
        let Some(ifindex) = self.ifindex else {
            return false;
        };
        if self.prefix_len.is_none() {
            return false;
        }
        match self.ip {
            IpAddr::V6(v6) if v6.is_unicast_link_local() => self.scope_id == Some(ifindex),
            _ => true,
        }
    }
}

/// Interface/route evidence captured once for an accepted connection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IngressEvidence {
    /// Concrete local destination address the connection was accepted on.
    pub local_ip: IpAddr,
    /// Peer source address (IPv6 scope carried separately below).
    pub remote_ip: IpAddr,
    /// Interface index that actually received the connection, when the OS can
    /// attest it for an accepted socket (Linux `IP_PKTINFO`/`IPV6_PKTINFO`).
    pub kernel_ifindex: Option<u32>,
    /// Interface-table candidate owning `local_ip` (reverse lookup only).
    pub local_ifindex: Option<u32>,
    /// Interface-table candidate prefix length for `local_ip`.
    pub local_prefix_len: Option<u8>,
    /// IPv6 scope id from the accepted socket's local address, when non-zero.
    pub local_scope_id: Option<u32>,
    /// IPv6 scope id from the peer socket address, when non-zero.
    pub remote_scope_id: Option<u32>,
    /// The local address is assigned to more than one interface (or with
    /// conflicting prefixes) in the interface table.
    pub local_ambiguous: bool,
    /// Another interface has an address whose subnet overlaps the candidate's
    /// subnet (same family; IPv6 link-local excluded because scope separates
    /// it). Address/prefix alone cannot prove which interface was entered.
    pub overlap: bool,
}

impl IngressEvidence {
    /// Evidence with unknown ownership (all optional facts unset). Useful for
    /// tests and as the fail-closed baseline.
    pub fn unknown(local_ip: IpAddr, remote_ip: IpAddr) -> Self {
        Self {
            local_ip,
            remote_ip,
            kernel_ifindex: None,
            local_ifindex: None,
            local_prefix_len: None,
            local_scope_id: None,
            remote_scope_id: None,
            local_ambiguous: false,
            overlap: false,
        }
    }

    pub fn with_interface(mut self, ifindex: u32, prefix_len: u8) -> Self {
        self.local_ifindex = Some(ifindex);
        self.local_prefix_len = Some(prefix_len);
        self
    }

    pub fn with_kernel_ifindex(mut self, ifindex: u32) -> Self {
        self.kernel_ifindex = Some(ifindex);
        self
    }

    pub fn with_overlap(mut self, overlap: bool) -> Self {
        self.overlap = overlap;
        self
    }

    pub fn with_local_scope(mut self, scope_id: u32) -> Self {
        self.local_scope_id = Some(scope_id);
        self
    }

    pub fn with_remote_scope(mut self, scope_id: u32) -> Self {
        self.remote_scope_id = Some(scope_id);
        self
    }

    pub fn ambiguous(mut self) -> Self {
        self.local_ambiguous = true;
        self
    }
}

/// Tracks whether the wildcard listener is currently restricted and which
/// original LAN entrances (address + interface ownership) were frozen when the
/// restriction began.
#[derive(Clone, Debug, Default)]
pub struct EntrancePolicy {
    restricted: bool,
    generation: u64,
    frozen: Vec<LanBinding>,
}

impl EntrancePolicy {
    /// Creates an unrestricted policy: everything is classified as LAN.
    pub fn new() -> Self {
        Self::default()
    }

    /// Enables restriction, freezes the given LAN IPs without interface
    /// ownership and increments the generation. Returns the new generation.
    ///
    /// Legacy entry point: address-only bindings are never admitted as LAN by
    /// [`Self::classify_evidence`] while restricted (fail-closed). Callers
    /// that want original LAN entrances to keep working must use
    /// [`Self::begin_owned`] with interface facts.
    pub fn begin(&mut self, frozen_lan_ips: impl IntoIterator<Item = IpAddr>) -> u64 {
        self.begin_owned(
            frozen_lan_ips
                .into_iter()
                .map(|ip| LanBinding::from_address(ip, None, None)),
        )
    }

    /// Enables restriction, freezes the given LAN entrances with their
    /// interface ownership and increments the generation. Returns the new
    /// generation.
    pub fn begin_owned(&mut self, frozen: impl IntoIterator<Item = LanBinding>) -> u64 {
        self.restricted = true;
        self.generation = self.generation.wrapping_add(1);
        self.frozen = frozen.into_iter().collect();
        self.generation
    }

    /// Lifts restriction only when the caller presents the current
    /// generation. Returns whether restriction was lifted.
    pub fn end(&mut self, generation: u64) -> bool {
        if self.restricted && generation == self.generation {
            self.restricted = false;
            self.frozen.clear();
            true
        } else {
            false
        }
    }

    pub fn is_restricted(&self) -> bool {
        self.restricted
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Diagnostic, address-only view of the frozen set (legacy behaviour).
    /// This is NOT an admission decision: see [`Self::classify_evidence`].
    pub fn classify(&self, local_ip: IpAddr) -> EntranceKind {
        if !self.restricted || self.frozen.iter().any(|binding| binding.ip == local_ip) {
            EntranceKind::Lan
        } else {
            EntranceKind::NearbyUnbound
        }
    }

    /// Admission decision for an accepted connection. Ordinary LAN is granted
    /// only when:
    /// 1. the policy is unrestricted, or
    /// 2. the local destination address matches exactly one frozen LAN
    ///    binding with proven interface ownership,
    /// 3. the reverse-lookup candidate agrees with that frozen ownership
    ///    (same ifindex, same prefix length, not ambiguous),
    /// 4. the kernel-attested ingress interface (when available) agrees,
    /// 5. overlapping interfaces are disambiguated by a kernel ingress index,
    /// 6. the peer source is provably on-link: same IPv4/IPv6 prefix for the
    ///    bound interface, or for IPv6 link-local the same scope id.
    ///
    /// Every other case — unknown ownership, new network, same address on a
    /// different interface, overlapping interfaces without kernel proof,
    /// off-link/routed sources, missing evidence — yields `NearbyUnbound`.
    pub fn classify_evidence(&self, evidence: Option<&IngressEvidence>) -> EntranceKind {
        if !self.restricted {
            return EntranceKind::Lan;
        }
        let Some(ev) = evidence else {
            return EntranceKind::NearbyUnbound;
        };
        let mut matches = self.frozen.iter().filter(|binding| binding.ip == ev.local_ip);
        let Some(binding) = matches.next().copied() else {
            return EntranceKind::NearbyUnbound;
        };
        if matches.next().is_some() || !binding.is_provable() {
            return EntranceKind::NearbyUnbound;
        }
        let (Some(binding_ifindex), Some(binding_prefix)) = (binding.ifindex, binding.prefix_len)
        else {
            return EntranceKind::NearbyUnbound;
        };

        // Address reverse lookup is only a candidate; it must agree with the
        // frozen ownership and must not be ambiguous.
        if ev.local_ambiguous
            || ev.local_ifindex != Some(binding_ifindex)
            || ev.local_prefix_len != Some(binding_prefix)
        {
            return EntranceKind::NearbyUnbound;
        }

        // IPv6 link-local destinations carry their interface as scope id.
        if let IpAddr::V6(local_v6) = ev.local_ip {
            if local_v6.is_unicast_link_local() {
                if binding.scope_id != Some(binding_ifindex) {
                    return EntranceKind::NearbyUnbound;
                }
                if ev
                    .local_scope_id
                    .is_some_and(|scope| scope != binding_ifindex)
                {
                    return EntranceKind::NearbyUnbound;
                }
            }
        }

        // Self-connections to this host's own LAN address (tests, local
        // diagnostics) may be routed through the loopback path by the kernel,
        // so the kernel ingress index is not comparable there. They still have
        // to match the frozen local ownership above.
        let self_connection = ev.remote_ip == ev.local_ip;
        if !self_connection {
            if let Some(kernel_ifindex) = ev.kernel_ifindex {
                if kernel_ifindex != binding_ifindex {
                    return EntranceKind::NearbyUnbound;
                }
            }
            // Overlapping subnets cannot be separated by address/prefix alone:
            // require kernel attestation of the exact ingress interface.
            if ev.overlap && ev.kernel_ifindex != Some(binding_ifindex) {
                return EntranceKind::NearbyUnbound;
            }
            if !usable_peer_address(ev.remote_ip)
                || ev.remote_ip.is_ipv4() != ev.local_ip.is_ipv4()
            {
                return EntranceKind::NearbyUnbound;
            }
            let on_link = match (ev.local_ip, ev.remote_ip) {
                (IpAddr::V4(local), IpAddr::V4(remote)) => {
                    ipv4_in_prefix(local, remote, binding_prefix)
                }
                (IpAddr::V6(local), IpAddr::V6(remote)) => {
                    let local_link_local = local.is_unicast_link_local();
                    let remote_link_local = remote.is_unicast_link_local();
                    if local_link_local || remote_link_local {
                        local_link_local
                            && remote_link_local
                            && ev.remote_scope_id == Some(binding_ifindex)
                    } else {
                        // Global/ULA peers must not carry an interface scope and
                        // must fall into the frozen prefix.
                        ev.remote_scope_id.is_none()
                            && ipv6_in_prefix(local, remote, binding_prefix)
                    }
                }
                _ => false,
            };
            if !on_link {
                return EntranceKind::NearbyUnbound;
            }
        } else {
            // A self-connection still has to be a usable address of the right
            // family; IPv6 link-local scope must be consistent when present.
            if let IpAddr::V6(local_v6) = ev.local_ip {
                if local_v6.is_unicast_link_local()
                    && ev
                        .remote_scope_id
                        .is_some_and(|scope| scope != binding_ifindex)
                {
                    return EntranceKind::NearbyUnbound;
                }
            }
        }

        EntranceKind::Lan
    }
}

fn usable_peer_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            !(v4.is_loopback() || v4.is_unspecified() || v4.is_multicast() || v4.is_broadcast())
        }
        IpAddr::V6(v6) => !(v6.is_loopback() || v6.is_unspecified() || v6.is_multicast()),
    }
}

fn ipv4_in_prefix(local: Ipv4Addr, remote: Ipv4Addr, prefix_len: u8) -> bool {
    if !(1..=31).contains(&prefix_len) {
        return false;
    }
    let mask = u32::MAX << (32 - prefix_len);
    (u32::from(local) & mask) == (u32::from(remote) & mask)
}

fn ipv6_in_prefix(local: Ipv6Addr, remote: Ipv6Addr, prefix_len: u8) -> bool {
    if !(1..=127).contains(&prefix_len) {
        return false;
    }
    let mask = u128::MAX << (128 - prefix_len);
    (u128::from(local) & mask) == (u128::from(remote) & mask)
}

fn prefix_len_of(interface: &if_addrs::Interface) -> Option<u8> {
    match &interface.addr {
        if_addrs::IfAddr::V4(addr) => Some(addr.prefixlen),
        if_addrs::IfAddr::V6(addr) => Some(addr.prefixlen),
    }
}

fn scope_of(addr: &SocketAddr) -> Option<u32> {
    match addr {
        SocketAddr::V4(_) => None,
        SocketAddr::V6(addr) => {
            let scope = addr.scope_id();
            (scope != 0).then_some(scope)
        }
    }
}

/// Resolves the interface-table candidate owner of `local_ip`.
///
/// Returns `(ifindex, prefix_len, ambiguous)`. Missing or conflicting entries
/// yield no usable candidate.
fn local_owner(entries: &[(IpAddr, Option<u32>, Option<u8>)], local_ip: IpAddr) -> (Option<u32>, Option<u8>, bool) {
    let mut found = false;
    let mut chosen: Option<(u32, u8)> = None;
    let mut ambiguous = false;
    for &(entry_ip, index, prefix) in entries {
        if entry_ip != local_ip {
            continue;
        }
        found = true;
        match (index, prefix) {
            (Some(index), Some(prefix)) => match chosen {
                None => chosen = Some((index, prefix)),
                Some((chosen_index, chosen_prefix))
                    if chosen_index == index && chosen_prefix == prefix => {}
                _ => ambiguous = true,
            },
            _ => ambiguous = true,
        }
    }
    if !found {
        return (None, None, false);
    }
    if ambiguous {
        return (None, None, true);
    }
    match chosen {
        Some((index, prefix)) => (Some(index), Some(prefix), false),
        None => (None, None, true),
    }
}

/// Whether any address on a different interface shares the candidate's subnet.
/// IPv6 link-local addresses are excluded because their scope id already
/// identifies the interface.
fn overlaps_other_interface(
    entries: &[(IpAddr, Option<u32>, Option<u8>)],
    local_ip: IpAddr,
    candidate_ifindex: u32,
    candidate_prefix: u8,
) -> bool {
    for &(other_ip, other_ifindex, other_prefix) in entries {
        if other_ip == local_ip {
            continue;
        }
        if other_ifindex == Some(candidate_ifindex) {
            continue;
        }
        match (local_ip, other_ip) {
            (IpAddr::V4(local), IpAddr::V4(other)) => {
                let Some(other_prefix) = other_prefix else {
                    return true;
                };
                let min = candidate_prefix.min(other_prefix);
                if min == 0 {
                    return true;
                }
                let mask = u32::MAX << (32 - min);
                if (u32::from(local) & mask) == (u32::from(other) & mask) {
                    return true;
                }
            }
            (IpAddr::V6(local), IpAddr::V6(other)) => {
                if local.is_unicast_link_local() || other.is_unicast_link_local() {
                    continue;
                }
                let Some(other_prefix) = other_prefix else {
                    return true;
                };
                let min = candidate_prefix.min(other_prefix);
                if min == 0 {
                    return true;
                }
                let mask = u128::MAX << (128 - min);
                if (u128::from(local) & mask) == (u128::from(other) & mask) {
                    return true;
                }
            }
            _ => {}
        }
    }
    false
}

fn evidence_from_table(
    interfaces: &[if_addrs::Interface],
    local: SocketAddr,
    remote: SocketAddr,
    kernel_ifindex: Option<u32>,
) -> IngressEvidence {
    let local_ip = local.ip();
    let entries: Vec<(IpAddr, Option<u32>, Option<u8>)> = interfaces
        .iter()
        .map(|interface| (interface.ip(), interface.index, prefix_len_of(interface)))
        .collect();
    let (local_ifindex, local_prefix_len, local_ambiguous) = local_owner(&entries, local_ip);
    let overlap = match (local_ifindex, local_prefix_len, local_ambiguous) {
        (Some(ifindex), Some(prefix_len), false) => {
            overlaps_other_interface(&entries, local_ip, ifindex, prefix_len)
        }
        _ => false,
    };
    IngressEvidence {
        local_ip,
        remote_ip: remote.ip(),
        kernel_ifindex,
        local_ifindex,
        local_prefix_len,
        local_scope_id: scope_of(&local),
        remote_scope_id: scope_of(&remote),
        local_ambiguous,
        overlap,
    }
}

/// Captures the interface ownership evidence for an accepted connection.
/// Returns `None` when either socket address is missing or the interface
/// table cannot be enumerated; callers must treat that as fail-closed.
pub fn probe_ingress_evidence(
    local_addr: Option<SocketAddr>,
    remote_addr: Option<SocketAddr>,
    kernel_ifindex: Option<u32>,
) -> Option<IngressEvidence> {
    let local = local_addr?;
    let remote = remote_addr?;
    let interfaces = if_addrs::get_if_addrs().ok()?;
    Some(evidence_from_table(&interfaces, local, remote, kernel_ifindex))
}

/// Resolves a provable LAN binding for `ip` from the live interface table
/// (candidate lookup + uniqueness check). Returns `None` when the address is
/// absent or assigned ambiguously. Helper for tests and platform glue; the
/// returned binding is not admission evidence until a connection matches it.
pub fn lan_binding_for_ip(ip: IpAddr) -> Option<LanBinding> {
    let interfaces = if_addrs::get_if_addrs().ok()?;
    let entries: Vec<(IpAddr, Option<u32>, Option<u8>)> = interfaces
        .iter()
        .map(|interface| (interface.ip(), interface.index, prefix_len_of(interface)))
        .collect();
    let (ifindex, prefix_len, ambiguous) = local_owner(&entries, ip);
    if ambiguous {
        return None;
    }
    Some(LanBinding::from_address(ip, ifindex, prefix_len))
}

/// Kernel-attested ingress interface index for an accepted TCP socket.
///
/// Linux exposes the interface a received segment arrived on through
/// `getsockopt(IP_PKTINFO)` / `getsockopt(IPV6_PKTINFO)`. Other platforms
/// currently return `None`; the admission policy then requires an unambiguous
/// address lookup and a non-overlapping subnet (fail-closed otherwise).
#[cfg(target_os = "linux")]
pub fn kernel_ingress_ifindex(stream: &tokio::net::TcpStream) -> Option<u32> {
    use std::os::fd::AsRawFd;

    let fd = stream.as_raw_fd();
    unsafe {
        let mut info: libc::in_pktinfo = std::mem::zeroed();
        let mut len = std::mem::size_of::<libc::in_pktinfo>() as libc::socklen_t;
        if libc::getsockopt(
            fd,
            libc::SOL_IP,
            libc::IP_PKTINFO,
            &mut info as *mut _ as *mut libc::c_void,
            &mut len,
        ) == 0
            && len as usize == std::mem::size_of::<libc::in_pktinfo>()
            && info.ipi_ifindex > 0
        {
            return Some(info.ipi_ifindex as u32);
        }
        let mut info6: libc::in6_pktinfo = std::mem::zeroed();
        let mut len6 = std::mem::size_of::<libc::in6_pktinfo>() as libc::socklen_t;
        if libc::getsockopt(
            fd,
            libc::SOL_IPV6,
            libc::IPV6_PKTINFO,
            &mut info6 as *mut _ as *mut libc::c_void,
            &mut len6,
        ) == 0
            && len6 as usize == std::mem::size_of::<libc::in6_pktinfo>()
            && info6.ipi6_ifindex > 0
        {
            return Some(info6.ipi6_ifindex);
        }
        None
    }
}

#[cfg(not(target_os = "linux"))]
pub fn kernel_ingress_ifindex(_stream: &tokio::net::TcpStream) -> Option<u32> {
    None
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ServerIngress {
    Lan,
    Nearby {
        attempt_id: String,
        path_epoch: u32,
        peer_fingerprint: String,
        lease_id: u64,
    },
}

/// Per-identity request whitelist for entries that arrived over a temporary
/// nearby path. A nearby receiver only accepts the three v2 upload endpoints
/// from the verified sender; a nearby sender only accepts the reverse cancel.
/// Web, internal, register, info, v3 and bind paths are never allowed here.
pub fn is_path_allowed(
    ingress: &ServerIngress,
    role: ControlRole,
    method: &str,
    path: &str,
) -> bool {
    match ingress {
        ServerIngress::Lan => true,
        ServerIngress::Nearby { .. } => {
            if method != "POST" {
                return false;
            }
            match role {
                ControlRole::Receiver => matches!(
                    path,
                    "/api/localsend/v2/prepare-upload"
                        | "/api/localsend/v2/upload"
                        | "/api/localsend/v2/cancel"
                ),
                ControlRole::Sender => path == "/api/localsend/v2/cancel",
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{Ipv4Addr, Ipv6Addr};

    fn nearby() -> ServerIngress {
        ServerIngress::Nearby {
            attempt_id: "attempt".into(),
            path_epoch: 1,
            peer_fingerprint: "AA".repeat(32),
            lease_id: 7,
        }
    }

    fn v4(a: u8, b: u8, c: u8, d: u8) -> IpAddr {
        IpAddr::V4(Ipv4Addr::new(a, b, c, d))
    }

    fn v6(text: &str) -> IpAddr {
        IpAddr::V6(text.parse::<Ipv6Addr>().unwrap())
    }

    fn wifi_binding() -> LanBinding {
        LanBinding::from_address(v4(192, 168, 1, 10), Some(7), Some(24))
    }

    fn wifi_evidence(remote: IpAddr) -> IngressEvidence {
        IngressEvidence::unknown(v4(192, 168, 1, 10), remote).with_interface(7, 24)
    }

    #[test]
    fn unrestricted_policy_classifies_everything_as_lan() {
        let mut policy = EntrancePolicy::new();
        assert!(!policy.is_restricted());
        assert_eq!(policy.generation(), 0);
        assert_eq!(policy.classify(v4(192, 168, 1, 10)), EntranceKind::Lan);
        assert_eq!(policy.classify(v6("fe80::1")), EntranceKind::Lan);
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(192, 168, 1, 23)))),
            EntranceKind::Lan
        );
        assert_eq!(policy.classify_evidence(None), EntranceKind::Lan);
        assert!(!policy.end(0));
        assert!(!policy.end(1));
        let default_policy = EntrancePolicy::default();
        assert!(!default_policy.is_restricted());
    }

    #[test]
    fn begin_owned_freezes_lan_bindings_and_unknown_is_nearby_unbound() {
        let mut policy = EntrancePolicy::new();
        let wifi = wifi_binding();
        let link_local = LanBinding::from_address(v6("fe80::1"), Some(7), Some(64));
        assert_eq!(policy.begin_owned([wifi, link_local]), 1);
        assert!(policy.is_restricted());
        assert_eq!(policy.generation(), 1);
        assert_eq!(policy.classify(v4(192, 168, 1, 10)), EntranceKind::Lan);
        assert_eq!(
            policy.classify(v4(192, 168, 49, 1)),
            EntranceKind::NearbyUnbound
        );
        assert_eq!(policy.classify(v4(127, 0, 0, 1)), EntranceKind::NearbyUnbound);

        // Address-only (legacy) freeze: diagnostic `classify` keeps the legacy
        // view, but admission is fail-closed because ownership is unknown.
        let mut legacy = EntrancePolicy::new();
        legacy.begin([v4(192, 168, 1, 10)]);
        assert_eq!(legacy.classify(v4(192, 168, 1, 10)), EntranceKind::Lan);
        assert_eq!(
            legacy.classify_evidence(Some(&wifi_evidence(v4(192, 168, 1, 23)))),
            EntranceKind::NearbyUnbound
        );
    }

    #[test]
    fn original_lan_passes_with_matching_interface_and_on_link_source() {
        let mut policy = EntrancePolicy::new();
        let binding = wifi_binding();
        policy.begin_owned([binding]);
        let ev = wifi_evidence(v4(192, 168, 1, 23));
        assert_eq!(policy.classify_evidence(Some(&ev)), EntranceKind::Lan);
        // Kernel attestation of the same interface keeps it LAN.
        assert_eq!(
            policy.classify_evidence(Some(&ev.with_kernel_ifindex(7))),
            EntranceKind::Lan
        );
        // Self-connection to the same address (local tests/diagnostics).
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(192, 168, 1, 10)))),
            EntranceKind::Lan
        );
    }

    #[test]
    fn same_address_on_different_interface_and_unknown_ownership_do_not_get_lan() {
        let mut policy = EntrancePolicy::new();
        policy.begin_owned([wifi_binding()]);
        let remote = v4(192, 168, 1, 23);
        // Reverse lookup says the address belongs to another interface.
        let other_interface = IngressEvidence::unknown(v4(192, 168, 1, 10), remote).with_interface(9, 24);
        assert_eq!(
            policy.classify_evidence(Some(&other_interface)),
            EntranceKind::NearbyUnbound
        );
        // Kernel says the connection actually arrived on another interface.
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(remote).with_kernel_ifindex(9))),
            EntranceKind::NearbyUnbound
        );
        // Same IP assigned to two interfaces in the table: ambiguous.
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(remote).ambiguous())),
            EntranceKind::NearbyUnbound
        );
        // Address belongs to no interface / unknown ownership.
        assert_eq!(
            policy.classify_evidence(Some(&IngressEvidence::unknown(
                v4(192, 168, 1, 10),
                remote
            ))),
            EntranceKind::NearbyUnbound
        );
        // No evidence at all.
        assert_eq!(policy.classify_evidence(None), EntranceKind::NearbyUnbound);
    }

    #[test]
    fn new_network_and_off_link_sources_are_not_lan() {
        let mut policy = EntrancePolicy::new();
        policy.begin_owned([wifi_binding()]);
        // New interface address (e.g. hotspot/AP) is not in the frozen set.
        let new_net = IngressEvidence::unknown(v4(192, 168, 49, 1), v4(192, 168, 49, 2))
            .with_interface(11, 24);
        assert_eq!(
            policy.classify_evidence(Some(&new_net)),
            EntranceKind::NearbyUnbound
        );
        // Same local address but a routed/off-link source.
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(10, 8, 0, 5)))),
            EntranceKind::NearbyUnbound
        );
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(192, 168, 2, 5)))),
            EntranceKind::NearbyUnbound
        );
        // Unusable source addresses.
        for bad in [
            v4(127, 0, 0, 1),
            v4(0, 0, 0, 0),
            v4(224, 0, 0, 1),
            v4(255, 255, 255, 255),
        ] {
            assert_eq!(
                policy.classify_evidence(Some(&wifi_evidence(bad))),
                EntranceKind::NearbyUnbound,
                "source {bad} must not be admitted as LAN"
            );
        }
    }

    #[test]
    fn overlay_and_overlapping_interfaces_fail_closed_without_kernel_proof() {
        let mut policy = EntrancePolicy::new();
        policy.begin_owned([wifi_binding()]);
        let remote = v4(192, 168, 1, 23);
        // A VPN/overlay interface shares the Wi-Fi subnet. Without a
        // kernel-attested ingress index the source cannot be attributed.
        let overlapping = wifi_evidence(remote).with_overlap(true);
        assert_eq!(
            policy.classify_evidence(Some(&overlapping)),
            EntranceKind::NearbyUnbound
        );
        // With kernel proof pointing at the frozen interface it is LAN ...
        assert_eq!(
            policy.classify_evidence(Some(&overlapping.with_kernel_ifindex(7))),
            EntranceKind::Lan
        );
        // ... and if the packet actually arrived over the overlay (ifindex 12)
        // it is a temporary entrance.
        assert_eq!(
            policy.classify_evidence(Some(&overlapping.with_kernel_ifindex(12))),
            EntranceKind::NearbyUnbound
        );
        // Pure overlay peer (remote address of the VPN subnet) is off-link.
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(10, 8, 0, 5)).with_overlap(true))),
            EntranceKind::NearbyUnbound
        );
    }

    #[test]
    fn ipv6_link_local_compares_scope_and_global_compares_prefix() {
        let mut policy = EntrancePolicy::new();
        let link_local = IpAddr::V6("fe80::1".parse::<Ipv6Addr>().unwrap());
        let global = v6("2001:db8:1::10");
        policy.begin_owned([
            LanBinding::from_address(link_local, Some(7), Some(64)),
            LanBinding::from_address(global, Some(7), Some(64)),
        ]);

        let ok_link_local = IngressEvidence::unknown(link_local, v6("fe80::2"))
            .with_interface(7, 64)
            .with_remote_scope(7);
        assert_eq!(
            policy.classify_evidence(Some(&ok_link_local)),
            EntranceKind::Lan
        );
        // Missing or different scope id cannot prove the same link.
        let no_scope = IngressEvidence::unknown(link_local, v6("fe80::2")).with_interface(7, 64);
        assert_eq!(
            policy.classify_evidence(Some(&no_scope)),
            EntranceKind::NearbyUnbound
        );
        let wrong_scope = IngressEvidence::unknown(link_local, v6("fe80::2"))
            .with_interface(7, 64)
            .with_remote_scope(9);
        assert_eq!(
            policy.classify_evidence(Some(&wrong_scope)),
            EntranceKind::NearbyUnbound
        );

        let ok_global = IngressEvidence::unknown(global, v6("2001:db8:1::20"))
            .with_interface(7, 64);
        assert_eq!(
            policy.classify_evidence(Some(&ok_global)),
            EntranceKind::Lan
        );
        let off_link_global = IngressEvidence::unknown(global, v6("2001:db8:2::20"))
            .with_interface(7, 64);
        assert_eq!(
            policy.classify_evidence(Some(&off_link_global)),
            EntranceKind::NearbyUnbound
        );
        // Scoped (non-link-local) global peer is rejected.
        let scoped_global = ok_global.with_remote_scope(7);
        assert_eq!(
            policy.classify_evidence(Some(&scoped_global)),
            EntranceKind::NearbyUnbound
        );
    }

    #[test]
    fn interface_table_candidate_lookup_flags_same_ip_ambiguity_and_overlap() {
        let wifi = v4(192, 168, 1, 10);
        let entries = vec![
            (wifi, Some(7), Some(24)),
            (v4(10, 8, 0, 5), Some(12), Some(24)),
            (v4(192, 168, 49, 1), Some(11), Some(24)),
        ];
        assert_eq!(local_owner(&entries, wifi), (Some(7), Some(24), false));
        assert!(!overlaps_other_interface(&entries, wifi, 7, 24));

        // Same address on two interfaces: ambiguous, no candidate.
        let duplicate = vec![(wifi, Some(7), Some(24)), (wifi, Some(12), Some(24))];
        assert_eq!(local_owner(&duplicate, wifi), (None, None, true));
        // Missing index is unknown ownership (fail-closed).
        assert_eq!(
            local_owner(&[(wifi, None, Some(24))], wifi),
            (None, None, true)
        );
        assert_eq!(
            local_owner(&[(v4(192, 168, 1, 11), Some(7), Some(24))], wifi),
            (None, None, false)
        );

        // Overlay/VPN interface in the same subnet: overlap is detected.
        let overlap_entries = vec![
            (wifi, Some(7), Some(24)),
            (v4(192, 168, 1, 20), Some(12), Some(24)),
        ];
        assert!(overlaps_other_interface(
            &overlap_entries, wifi, 7, 24
        ));
        // A VPN in another subnet (10.8.0.0/24) is not an overlap.
        let vpn_other = vec![
            (wifi, Some(7), Some(24)),
            (v4(10, 8, 0, 5), Some(12), Some(24)),
        ];
        assert!(!overlaps_other_interface(&vpn_other, wifi, 7, 24));
        // IPv6 link-local addresses on every interface never count as overlap.
        let link_a = v6("fe80::1");
        let ll_entries = vec![
            (link_a, Some(7), Some(64)),
            (v6("fe80::2"), Some(12), Some(64)),
        ];
        assert!(!overlaps_other_interface(&ll_entries, link_a, 7, 64));
    }

    #[test]
    fn generation_guards_end_and_replacement_freeze() {
        let mut policy = EntrancePolicy::new();
        let first: IpAddr = Ipv4Addr::new(10, 0, 0, 5).into();
        let second: IpAddr = Ipv4Addr::new(10, 0, 0, 6).into();
        assert_eq!(policy.begin([first]), 1);

        // A new begin increments the generation and replaces the frozen set.
        assert_eq!(policy.begin([second]), 2);
        assert!(policy.is_restricted());
        assert_eq!(policy.classify(second), EntranceKind::Lan);
        assert_eq!(policy.classify(first), EntranceKind::NearbyUnbound);

        // Stale generations cannot lift the restriction.
        assert!(!policy.end(1));
        assert!(!policy.end(0));
        assert!(policy.is_restricted());
        assert!(policy.end(2));
        assert!(!policy.is_restricted());
        assert_eq!(policy.generation(), 2);
        // Repeating the matching end is a no-op.
        assert!(!policy.end(2));

        // After end, every address is LAN again, including evidence-backed
        // admission.
        assert_eq!(policy.classify(first), EntranceKind::Lan);
        assert_eq!(policy.classify(second), EntranceKind::Lan);
        assert_eq!(policy.classify(v6("2001:db8::1")), EntranceKind::Lan);
        assert_eq!(
            policy.classify_evidence(Some(&IngressEvidence::unknown(
                v4(203, 0, 113, 5),
                v4(203, 0, 113, 9)
            ))),
            EntranceKind::Lan
        );
    }

    #[test]
    fn begin_with_empty_freeze_set_blocks_all_entries() {
        let mut policy = EntrancePolicy::new();
        assert_eq!(policy.begin(Vec::new()), 1);
        assert_eq!(
            policy.classify(v4(192, 168, 1, 1)),
            EntranceKind::NearbyUnbound
        );
        assert_eq!(
            policy.classify_evidence(Some(&wifi_evidence(v4(192, 168, 1, 23)))),
            EntranceKind::NearbyUnbound
        );
        assert!(policy.end(1));
        assert_eq!(policy.classify(v4(192, 168, 1, 1)), EntranceKind::Lan);
    }

    #[test]
    fn lan_ingress_allows_everything_including_web_and_register() {
        let ingress = ServerIngress::Lan;
        for role in [ControlRole::Receiver, ControlRole::Sender] {
            for method in ["GET", "POST", "PUT", "DELETE"] {
                for path in [
                    "/",
                    "/i18n.json",
                    "/api/localsend/v2/register",
                    "/api/localsend/v2/info",
                    "/api/localsend/v2/prepare-upload",
                    "/api/localsend/v2/prepare-download",
                    "/api/localsend/v2/download",
                    "/api/localsend/v2/upload",
                    "/api/localsend/v2/cancel",
                    "/api/localsend/v3/info",
                    "/yolocalsend/nearby/v1/bind",
                    "/api/localsend/v1/register",
                    "/api/localsend/v2/show",
                    "/anything",
                ] {
                    assert!(is_path_allowed(&ingress, role, method, path));
                }
            }
        }
    }

    #[test]
    fn nearby_receiver_only_allows_three_v2_post_endpoints() {
        let ingress = nearby();
        for path in [
            "/api/localsend/v2/prepare-upload",
            "/api/localsend/v2/upload",
            "/api/localsend/v2/cancel",
        ] {
            assert!(is_path_allowed(
                &ingress,
                ControlRole::Receiver,
                "POST",
                path
            ));
            assert!(!is_path_allowed(
                &ingress,
                ControlRole::Receiver,
                "GET",
                path
            ));
            assert!(!is_path_allowed(
                &ingress,
                ControlRole::Receiver,
                "post",
                path
            ));
            assert!(!is_path_allowed(
                &ingress,
                ControlRole::Receiver,
                "PUT",
                path
            ));
        }

        for path in [
            "/",
            "/i18n.json",
            "/api/localsend/v2/register",
            "/api/localsend/v2/info",
            "/api/localsend/v2/prepare-download",
            "/api/localsend/v2/download",
            "/api/localsend/v2/show",
            "/api/localsend/v3/info",
            "/api/localsend/v3/register",
            "/yolocalsend/nearby/v1/bind",
            "/api/localsend/v1/register",
            "/api/localsend/v2/prepare-upload/",
            "/api/localsend/v2/upload?fileId=1",
            "/api/localsend/v2/upload/extra",
            "/api/localsend/v2/uploadx",
            "/API/localsend/v2/upload",
            "/api/localsend/v2/unknown",
            "/internal/show",
        ] {
            assert!(
                !is_path_allowed(&ingress, ControlRole::Receiver, "POST", path),
                "unexpectedly allowed nearby receiver path {path}"
            );
        }
    }

    #[test]
    fn nearby_sender_only_allows_reverse_cancel() {
        let ingress = nearby();
        assert!(is_path_allowed(
            &ingress,
            ControlRole::Sender,
            "POST",
            "/api/localsend/v2/cancel"
        ));
        for path in [
            "/api/localsend/v2/prepare-upload",
            "/api/localsend/v2/upload",
            "/api/localsend/v2/register",
            "/api/localsend/v2/info",
            "/api/localsend/v2/download",
            "/api/localsend/v2/prepare-download",
            "/api/localsend/v3/cancel",
            "/api/localsend/v1/cancel",
            "/yolocalsend/nearby/v1/bind",
            "/",
            "/i18n.json",
            "/api/localsend/v2/cancel/",
            "/api/localsend/v2/cancel?sessionId=x",
        ] {
            assert!(
                !is_path_allowed(&ingress, ControlRole::Sender, "POST", path),
                "unexpectedly allowed nearby sender path {path}"
            );
        }
        assert!(!is_path_allowed(
            &ingress,
            ControlRole::Sender,
            "GET",
            "/api/localsend/v2/cancel"
        ));
    }

    #[test]
    fn entrance_kind_and_ingress_derives_behave() {
        assert_eq!(EntranceKind::Lan, EntranceKind::Lan);
        assert_ne!(EntranceKind::Lan, EntranceKind::NearbyBound);
        assert_ne!(EntranceKind::NearbyUnbound, EntranceKind::NearbyBound);
        let first = nearby();
        let second = ServerIngress::Nearby {
            attempt_id: "attempt".into(),
            path_epoch: 2,
            peer_fingerprint: "AA".repeat(32),
            lease_id: 7,
        };
        assert_ne!(first, second);
        assert!(format!("{first:?}").contains("Nearby"));
        let policy = EntrancePolicy::new();
        let cloned = policy.clone();
        assert_eq!(cloned.is_restricted(), policy.is_restricted());
    }
}
