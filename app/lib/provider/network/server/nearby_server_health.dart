import 'package:meta/meta.dart';

/// Health of the running HTTP server as needed by nearby direct transfers
/// (F16). The nearby runtime only allows direct paths when the server is
/// healthy, TLS is enabled, the port is valid and the certificate hash matches
/// the current local security context.
class NearbyServerHealth {
  final bool healthy;
  final bool tls;
  final int? port;
  final String? certificateHash;
  final bool v2Enabled;

  const NearbyServerHealth({
    required this.healthy,
    required this.tls,
    this.port,
    this.certificateHash,
    this.v2Enabled = true,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is NearbyServerHealth &&
            other.healthy == healthy &&
            other.tls == tls &&
            other.port == port &&
            other.certificateHash == certificateHash &&
            other.v2Enabled == v2Enabled;
  }

  @override
  int get hashCode => Object.hash(healthy, tls, port, certificateHash, v2Enabled);

  @override
  String toString() {
    return 'NearbyServerHealth(healthy: $healthy, tls: $tls, port: $port, certificateHash: <hash>, v2Enabled: $v2Enabled)';
  }
}

typedef NearbyServerHealthSink = void Function(NearbyServerHealth health);

/// Tracks the health of the HTTP server and emits the [NearbyServerHealth]
/// snapshot that T1 forwards to the nearby runtime.
///
/// The tracker is deliberately independent from Refena/isolates so its
/// transitions (start / stop / failure / plaintext / certificate change) can be
/// unit tested with a fake sink.
class NearbyServerHealthManager {
  NearbyServerHealthManager({required this.sink});

  final NearbyServerHealthSink sink;

  NearbyServerHealth? _current;
  bool _running = false;
  bool _tls = true;
  int? _port;
  String? _certificateHash;
  String? _activeCertificateHash;

  NearbyServerHealth? get current => _current;

  bool get isRunning => _running;

  bool get tls => _tls;

  int? get port => _port;

  /// Certificate hash the currently running server was started with. `null`
  /// while no server is running.
  String? get activeCertificateHash => _activeCertificateHash;

  /// The server started successfully and its state is ready.
  void onStarted({
    required bool tls,
    required int port,
    required String certificateHash,
  }) {
    final normalizedHash = _normalizeHash(certificateHash);
    final validPort = port > 0 ? port : null;
    _running = true;
    _tls = tls;
    _port = validPort;
    _certificateHash = normalizedHash;
    _activeCertificateHash = normalizedHash;
    _publish(
      NearbyServerHealth(
        healthy: true,
        tls: tls,
        port: validPort,
        certificateHash: normalizedHash,
        v2Enabled: true,
      ),
    );
  }

  /// The server failed to start (or its listener died permanently).
  void onStartFailed({
    required bool tls,
    String? certificateHash,
  }) {
    _running = false;
    _tls = tls;
    _port = null;
    _activeCertificateHash = null;
    if (certificateHash != null) {
      _certificateHash = _normalizeHash(certificateHash);
    }
    _publish(
      NearbyServerHealth(
        healthy: false,
        tls: tls,
        port: null,
        certificateHash: _certificateHash,
        v2Enabled: true,
      ),
    );
  }

  /// The server stopped.
  void onStopped({String? certificateHash}) {
    _running = false;
    _port = null;
    _activeCertificateHash = null;
    if (certificateHash != null) {
      _certificateHash = _normalizeHash(certificateHash);
    }
    _publish(
      NearbyServerHealth(
        healthy: false,
        tls: _tls,
        port: null,
        certificateHash: _certificateHash,
        v2Enabled: true,
      ),
    );
  }

  /// The local security context changed.
  ///
  /// A running server still serves the previous certificate/key until it is
  /// restarted, so nearby direct transfers are invalidated immediately. Returns
  /// `true` when a running server has to be restarted to pick up the new
  /// identity.
  bool onCertificateChanged({required String certificateHash}) {
    final normalizedHash = _normalizeHash(certificateHash);
    final hadRunningServer = _running;
    final stale = _running && _activeCertificateHash != normalizedHash;
    _certificateHash = normalizedHash;
    if (stale) {
      _publish(
        NearbyServerHealth(
          healthy: false,
          tls: _tls,
          port: _port,
          certificateHash: normalizedHash,
          v2Enabled: true,
        ),
      );
    }
    return hadRunningServer && stale;
  }

  @visibleForTesting
  void reset() {
    _current = null;
    _running = false;
    _tls = true;
    _port = null;
    _certificateHash = null;
    _activeCertificateHash = null;
  }

  void _publish(NearbyServerHealth health) {
    _current = health;
    sink(health);
  }

  static String? _normalizeHash(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed.toUpperCase();
  }
}
