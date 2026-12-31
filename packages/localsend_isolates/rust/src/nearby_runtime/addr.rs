//! Parsing helpers for local bind addresses and peer endpoints.
//!
//! Nearby lease addresses may carry IPv6 scope identifiers (numeric interface
//! indexes or interface names) and ports in several textual forms:
//! `ip`, `ip%scope`, `ip:port`, `[v6%scope]:port`, `[v6]:port`. Outbound
//! connections never reuse a fixed source port; ports parsed here are only
//! informational and are ignored by the direct connector.

use std::net::{IpAddr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct ParsedAddress {
    pub(crate) ip: IpAddr,
    pub(crate) scope: u32,
    pub(crate) port: Option<u16>,
}

pub(crate) fn resolve_scope(raw: &str) -> Result<u32, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("invalid_scope".to_string());
    }
    if let Ok(id) = trimmed.parse::<u32>() {
        return Ok(id);
    }
    let interfaces =
        if_addrs::get_if_addrs().map_err(|_| "interface_enumeration_failed".to_string())?;
    interfaces
        .into_iter()
        .find(|interface| interface.name.eq_ignore_ascii_case(trimmed))
        .and_then(|interface| interface.index)
        .ok_or_else(|| "invalid_scope".to_string())
}

pub(crate) fn interface_scope(interface_name: Option<&str>) -> Option<u32> {
    let name = interface_name?;
    let interfaces = if_addrs::get_if_addrs().ok()?;
    interfaces
        .into_iter()
        .find(|interface| interface.name.eq_ignore_ascii_case(name))
        .and_then(|interface| interface.index)
}

/// Parses one local address string. Unqualified IPv6 link-local addresses use
/// `default_scope` (typically the lease's interface index) when provided.
pub(crate) fn parse_address(
    raw: &str,
    default_scope: Option<u32>,
) -> Result<ParsedAddress, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("invalid_address".to_string());
    }

    if let Some(rest) = trimmed.strip_prefix('[') {
        let (inner, after) = rest
            .split_once(']')
            .ok_or_else(|| "invalid_address".to_string())?;
        let (ip_part, scope_part) = match inner.rsplit_once('%') {
            Some((ip, scope)) => (ip, Some(scope)),
            None => (inner, None),
        };
        let ip: Ipv6Addr = ip_part.parse().map_err(|_| "invalid_address".to_string())?;
        let scope = match scope_part {
            Some(scope) if !scope.is_empty() => resolve_scope(scope)?,
            _ => default_scope.unwrap_or(0),
        };
        let port = if after.is_empty() {
            None
        } else {
            let port_part = after
                .strip_prefix(':')
                .ok_or_else(|| "invalid_address".to_string())?;
            Some(
                port_part
                    .parse::<u16>()
                    .map_err(|_| "invalid_address".to_string())?,
            )
        };
        return Ok(ParsedAddress {
            ip: IpAddr::V6(ip),
            scope,
            port,
        });
    }

    if let Ok(socket) = trimmed.parse::<SocketAddr>() {
        return Ok(match socket {
            SocketAddr::V4(socket) => ParsedAddress {
                ip: IpAddr::V4(*socket.ip()),
                scope: 0,
                port: Some(socket.port()),
            },
            SocketAddr::V6(socket) => ParsedAddress {
                ip: IpAddr::V6(*socket.ip()),
                scope: socket.scope_id(),
                port: Some(socket.port()),
            },
        });
    }

    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        let scope = match ip {
            IpAddr::V6(v6) if v6.is_unicast_link_local() => default_scope.unwrap_or(0),
            _ => 0,
        };
        return Ok(ParsedAddress {
            ip,
            scope,
            port: None,
        });
    }

    if let Some((ip_part, scope_part)) = trimmed.rsplit_once('%') {
        let ip: IpAddr = ip_part.parse().map_err(|_| "invalid_address".to_string())?;
        if let Some((scope_text, port_text)) = scope_part.rsplit_once(':')
            && let Ok(port) = port_text.parse::<u16>()
            && let Ok(scope) = resolve_scope(scope_text)
        {
            return Ok(ParsedAddress {
                ip,
                scope,
                port: Some(port),
            });
        }
        let scope = resolve_scope(scope_part)?;
        return Ok(ParsedAddress {
            ip,
            scope,
            port: None,
        });
    }

    Err("invalid_address".to_string())
}

pub(crate) fn socket_addr(target: ParsedAddress, port: u16) -> SocketAddr {
    match target.ip {
        IpAddr::V4(ip) => SocketAddr::V4(SocketAddrV4::new(ip, port)),
        IpAddr::V6(ip) => {
            let scope = if ip.is_unicast_link_local() {
                target.scope
            } else {
                0
            };
            SocketAddr::V6(SocketAddrV6::new(ip, port, 0, scope))
        }
    }
}

/// Parses a bind expectation's local address (port, if present, is ignored).
pub(crate) fn parse_bind_local_ip(raw: &str) -> Result<IpAddr, String> {
    parse_address(raw, None).map(|address| address.ip)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_all_supported_address_forms() {
        let plain = parse_address("192.168.1.5", None).unwrap();
        assert_eq!(plain.ip, "192.168.1.5".parse::<IpAddr>().unwrap());
        assert_eq!(plain.port, None);
        assert_eq!(plain.scope, 0);

        let with_port = parse_address("192.168.1.5:5555", None).unwrap();
        assert_eq!(with_port.port, Some(5555));
        assert_eq!(with_port.ip, "192.168.1.5".parse::<IpAddr>().unwrap());

        let v6 = parse_address("fe80::1%7", None).unwrap();
        assert_eq!(v6.ip, "fe80::1".parse::<IpAddr>().unwrap());
        assert_eq!(v6.scope, 7);
        assert_eq!(v6.port, None);

        let v6_port = parse_address("[fe80::1%7]:53318", None).unwrap();
        assert_eq!(v6_port.ip, "fe80::1".parse::<IpAddr>().unwrap());
        assert_eq!(v6_port.scope, 7);
        assert_eq!(v6_port.port, Some(53318));

        let v6_plain_bracket = parse_address("[2001:db8::5]:443", None).unwrap();
        assert_eq!(v6_plain_bracket.port, Some(443));
        assert_eq!(v6_plain_bracket.scope, 0);

        let defaulted = parse_address("fe80::2", Some(9)).unwrap();
        assert_eq!(defaulted.scope, 9);

        assert!(parse_address("", None).is_err());
        assert!(parse_address("not-an-address", None).is_err());
        assert!(parse_address("fe80::1%", None).is_err());
    }

    #[test]
    fn invalid_bind_local_addr_is_rejected() {
        assert_eq!(
            parse_bind_local_ip("127.0.0.1").unwrap(),
            "127.0.0.1".parse::<IpAddr>().unwrap()
        );
        assert!(parse_bind_local_ip("garbage").is_err());
    }

    #[test]
    fn socket_addr_forces_requested_port() {
        let target = parse_address("192.168.1.5:9999", None).unwrap();
        let bound = socket_addr(target, 0);
        assert_eq!(bound.port(), 0);
        assert_eq!(bound.ip(), "192.168.1.5".parse::<IpAddr>().unwrap());
        let v6 = parse_address("fe80::1%3:9999", None).unwrap();
        let bound6 = socket_addr(v6, 0);
        assert_eq!(bound6.port(), 0);
        match bound6 {
            SocketAddr::V6(v6) => assert_eq!(v6.scope_id(), 3),
            SocketAddr::V4(_) => panic!("expected v6"),
        }
    }
}
