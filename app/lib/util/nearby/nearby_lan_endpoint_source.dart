import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';

/// Versioned LAN HTTPS endpoint source for the nearby runtime.
///
/// The source is derived from the LAN device table (`nearbyDevicesProvider`).
/// Every change that alters the usable endpoint set of a fingerprint — a device
/// with that fingerprint appearing late, disappearing, or changing address /
/// port / channels — bumps that fingerprint's [version]. The runtime includes
/// both the version and the endpoint collection in its negative-probe cache key
/// so a late endpoint invalidates an earlier empty lookup.
///
/// Fingerprints are compared case-insensitively because the LAN store and the
/// certificate fingerprint reported by the control TLS handshake may differ in
/// hex casing. The full fingerprint is never logged.
class NearbyLanEndpointSource {
  final Map<String, List<NearbyLanEndpoint>> _endpointsByFingerprint = <String, List<NearbyLanEndpoint>>{};
  final Map<String, int> _versionsByFingerprint = <String, int>{};
  final Map<String, List<NearbyLanEndpoint>> _peerHintsByFingerprint = <String, List<NearbyLanEndpoint>>{};
  int _versionCounter = 0;
  int _tableVersion = 0;

  int get tableVersion => _tableVersion;

  int versionFor(String fingerprint) => _versionsByFingerprint[_normalize(fingerprint)] ?? 0;

  /// Recomputes endpoint sets from [devices] and returns the fingerprints whose
  /// endpoint set changed. Only changed fingerprints get a new version.
  List<String> updateFromDevices(Map<String, Device> devices) {
    _tableVersion++;
    final desired = <String, List<NearbyLanEndpoint>>{};
    final fingerprints = <String>{..._endpointsByFingerprint.keys};
    for (final device in devices.values) {
      final fingerprint = _normalize(device.fingerprint);
      if (fingerprint.isEmpty) {
        continue;
      }
      fingerprints.add(fingerprint);
      final endpoints = desired.putIfAbsent(fingerprint, () => <NearbyLanEndpoint>[]);
      _appendDeviceEndpoints(endpoints, device);
    }
    final changed = <String>[];
    for (final fingerprint in fingerprints) {
      final next = _dedupe(desired[fingerprint] ?? const <NearbyLanEndpoint>[]);
      final previous = _endpointsByFingerprint[fingerprint] ?? const <NearbyLanEndpoint>[];
      if (_sameEndpoints(previous, next)) {
        continue;
      }
      if (next.isEmpty) {
        _endpointsByFingerprint.remove(fingerprint);
      } else {
        _endpointsByFingerprint[fingerprint] = List<NearbyLanEndpoint>.unmodifiable(next);
      }
      _versionsByFingerprint[fingerprint] = ++_versionCounter;
      changed.add(fingerprint);
    }
    return changed;
  }

  /// Sets or clears the restricted peer address hints for [fingerprint].
  ///
  /// Hints come from the encrypted control exchange after both sides confirmed
  /// (plain IP literals on the current link only). They are probe candidates
  /// only: the pinned HTTPS fingerprint check still decides reachability and
  /// the hints are never written into the LAN device table.
  bool setPeerHints(String fingerprint, List<NearbyLanEndpoint> hints) {
    final normalized = _normalize(fingerprint);
    if (normalized.isEmpty) {
      return false;
    }
    final sanitized = _dedupe(hints.where(_isAllowedHint).toList(growable: false));
    final previous = _peerHintsByFingerprint[normalized] ?? const <NearbyLanEndpoint>[];
    if (_sameEndpoints(previous, sanitized)) {
      return false;
    }
    if (sanitized.isEmpty) {
      _peerHintsByFingerprint.remove(normalized);
    } else {
      _peerHintsByFingerprint[normalized] = List<NearbyLanEndpoint>.unmodifiable(sanitized);
    }
    _versionsByFingerprint[normalized] = ++_versionCounter;
    return true;
  }

  void clearPeerHints(String fingerprint) {
    final normalized = _normalize(fingerprint);
    if (_peerHintsByFingerprint.remove(normalized) != null) {
      _versionsByFingerprint[normalized] = ++_versionCounter;
    }
  }

  List<NearbyLanEndpoint> endpointsFor(String fingerprint) {
    final normalized = _normalize(fingerprint);
    final result = <NearbyLanEndpoint>[
      ...?_endpointsByFingerprint[normalized],
      ...?_peerHintsByFingerprint[normalized],
    ];
    return List<NearbyLanEndpoint>.unmodifiable(_dedupe(result));
  }

  NearbyLanEndpointSnapshot snapshotFor(String fingerprint) {
    final normalized = _normalize(fingerprint);
    return NearbyLanEndpointSnapshot(
      endpoints: endpointsFor(normalized),
      version: _versionsByFingerprint[normalized] ?? 0,
    );
  }

  static void _appendDeviceEndpoints(List<NearbyLanEndpoint> out, Device device) {
    for (final channel in device.channels) {
      if (channel is HttpChannel && channel.https) {
        out.add(NearbyLanEndpoint(host: channel.host.trim(), port: channel.port));
      }
    }
    final ip = device.ip?.trim();
    if (device.https && ip != null && ip.isNotEmpty) {
      out.add(NearbyLanEndpoint(host: ip, port: device.port));
    }
  }

  static bool _isAllowedHint(NearbyLanEndpoint endpoint) {
    final host = endpoint.host.trim();
    if (host.isEmpty || endpoint.port <= 0 || endpoint.port > 65535) {
      return false;
    }
    if (host.startsWith('[') || host.contains(':') && host.contains('%')) {
      // Keep IPv6 literals in their plain form (scope is added by the local
      // interface when dialing); schemes, paths and hostnames are rejected.
      return false;
    }
    if (host == 'localhost' || host.contains('/') || host.contains(' ') || host.contains('@')) {
      return false;
    }
    return _looksLikeIpLiteral(host);
  }

  static bool _looksLikeIpLiteral(String host) {
    if (host.contains(':')) {
      // IPv6 literal; reject zone ids and non-hex characters.
      final lower = host.toLowerCase();
      if (!RegExp(r'^[0-9a-fA-F:.]+$').hasMatch(host)) {
        return false;
      }
      if (lower == '::1' || lower == '::' || lower.startsWith('ff')) {
        return false;
      }
      return true;
    }
    final parts = host.split('.');
    if (parts.length != 4) {
      return false;
    }
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255) {
        return false;
      }
    }
    // Exclude loopback, unspecified, multicast and broadcast ranges.
    final first = int.parse(parts[0]);
    final last = int.parse(parts[3]);
    if (first == 0 || first == 127 || first >= 224) {
      return false;
    }
    if (host == '255.255.255.255' || last == 255 && first == 255 && parts[1] == '255' && parts[2] == '255') {
      return false;
    }
    return true;
  }

  static List<NearbyLanEndpoint> _dedupe(List<NearbyLanEndpoint> endpoints) {
    final result = <NearbyLanEndpoint>[];
    final seen = <String>{};
    for (final endpoint in endpoints) {
      final host = endpoint.host.trim();
      final port = endpoint.port;
      if (host.isEmpty || port <= 0 || port > 65535) {
        continue;
      }
      if (seen.add('$host:$port')) {
        result.add(NearbyLanEndpoint(host: host, port: port));
      }
    }
    return result;
  }

  static bool _sameEndpoints(List<NearbyLanEndpoint> left, List<NearbyLanEndpoint> right) {
    if (left.length != right.length) {
      return false;
    }
    for (var i = 0; i < left.length; i++) {
      if (left[i].host != right[i].host || left[i].port != right[i].port) {
        return false;
      }
    }
    return true;
  }

  static String _normalize(String fingerprint) => fingerprint.trim().toUpperCase();

  /// Finds a device in [devices] by fingerprint ignoring hex casing.
  static Device? deviceForFingerprint(Map<String, Device> devices, String fingerprint) {
    final direct = devices[fingerprint];
    if (direct != null) {
      return direct;
    }
    final normalized = _normalize(fingerprint);
    if (normalized.isEmpty) {
      return null;
    }
    for (final device in devices.values) {
      if (_normalize(device.fingerprint) == normalized) {
        return device;
      }
    }
    return null;
  }
}
