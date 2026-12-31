import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:logging/logging.dart';

final _logger = Logger('NearbyLanProbe');

/// Upper bound for a single endpoint probe. The runtime runs at most two probes
/// concurrently within a 3 second total budget, so one stale address can never
/// consume the whole budget.
const Duration kNearbyLanProbeTimeout = Duration(milliseconds: 1500);

/// Classifies a failed pinned HTTPS probe while keeping the original reason:
/// certificate mismatch, timeout, HTTP status or transport error.
NearbyLanProbeResult classifyNearbyLanProbeFailure({
  required Object error,
  bool certificateMismatch = false,
  int? httpStatus,
}) {
  if (httpStatus != null) {
    return NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed, httpStatus: httpStatus);
  }
  if (certificateMismatch) {
    return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.identityMismatch);
  }
  if (error is TimeoutException) {
    return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.timeout);
  }
  if (error is HandshakeException || error is TlsException) {
    return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.identityMismatch);
  }
  return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed);
}

/// Fixed-fingerprint HTTPS `GET /api/localsend/v2/info` probe used to verify
/// that an already known LAN address still belongs to the nearby peer
/// identified during the control TLS handshake.
///
/// The leaf certificate's SHA-256 fingerprint must equal the expected
/// fingerprint; a different certificate is rejected in the TLS handshake before
/// any request is sent. Only HTTPS is used and redirects/proxies are disabled.
class PinnedHttpsInfoProbe {
  const PinnedHttpsInfoProbe();

  /// Backwards-compatible boolean probe.
  Future<bool> probe({
    required String fingerprint,
    required String host,
    required int port,
    required StoredSecurityContext localContext,
  }) async {
    final result = await probeDetailed(
      fingerprint: fingerprint,
      host: host,
      port: port,
      localContext: localContext,
    );
    return result.reachable;
  }

  /// Detailed probe that preserves the failure category and HTTP status.
  Future<NearbyLanProbeResult> probeDetailed({
    required String fingerprint,
    required String host,
    required int port,
    required StoredSecurityContext localContext,
    Duration timeout = kNearbyLanProbeTimeout,
  }) async {
    final expected = fingerprint.trim().toUpperCase();
    final rawHost = host.trim();
    if (expected.isEmpty || rawHost.isEmpty || port <= 0 || port > 65535) {
      return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed);
    }

    final securityContext = SecurityContext(withTrustedRoots: false);
    try {
      securityContext.useCertificateChainBytes(utf8.encode(localContext.certificate));
      securityContext.usePrivateKeyBytes(utf8.encode(localContext.privateKey));
    } catch (_) {
      _logger.fine('LAN probe unavailable: client certificate could not be loaded');
      return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed);
    }

    var certificateMismatch = false;
    final client = HttpClient(context: securityContext)
      ..connectionTimeout = timeout
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (certificate, _, _) {
        final actual = sha256.convert(certificate.der).toString().toUpperCase();
        final matches = actual == expected;
        if (!matches) {
          certificateMismatch = true;
        }
        return matches;
      };

    final hostForUri = rawHost.contains(':') && !rawHost.startsWith('[') ? '[$rawHost]' : rawHost;
    final uri = Uri.tryParse('https://$hostForUri:$port/api/localsend/v2/info');
    if (uri == null) {
      client.close(force: true);
      return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed);
    }

    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request.followRedirects = false;
      request.persistentConnection = false;
      final response = await request.close().timeout(timeout);
      final statusCode = response.statusCode;
      await response.drain<void>().timeout(timeout);
      if (statusCode == 200) {
        return const NearbyLanProbeResult(reachable: true);
      }
      return NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed, httpStatus: statusCode);
    } catch (error) {
      final result = classifyNearbyLanProbeFailure(error: error, certificateMismatch: certificateMismatch);
      _logger.fine('LAN probe failed: ${result.failure?.name}');
      return result;
    } finally {
      client.close(force: true);
    }
  }
}
