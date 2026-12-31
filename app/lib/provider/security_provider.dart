import 'dart:async';

import 'package:localsend_app/provider/network/nearby_trust_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/util/security_helper.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// This provider manages the [StoredSecurityContext].
/// It contains all the security related data for HTTPS communication.
final securityProvider = ReduxProvider<SecurityService, StoredSecurityContext>(
  (ref) {
    return SecurityService(
      ref.read(persistenceProvider),
      onReset: (previousFingerprints) async {
        try {
          await ref.notifier(nearbyTrustProvider).clearOnSecurityReset(previousFingerprints: previousFingerprints);
        } catch (_) {
          // Trust-store failures must never block resetting the certificate.
        }
      },
      onCertificateChanged: (previousHash, nextHash) async {
        try {
          await ref
              .notifier(serverProvider)
              .onSecurityContextChanged(
                previousCertificateHash: previousHash,
                certificateHash: nextHash,
              );
        } catch (_) {
          // Nearby health invalidation must never break certificate updates.
        }
      },
    );
  },
  onChanged: (prev, next, ref) {
    ref.redux(parentIsolateProvider).dispatch(IsolateSyncSecurityContextAction(securityContext: next));
  },
);

class SecurityService extends ReduxNotifier<StoredSecurityContext> {
  final PersistenceService _persistence;
  final Future<void> Function(List<String> previousFingerprints)? _onReset;
  final Future<void> Function(String previousHash, String nextHash)? _onCertificateChanged;

  SecurityService(
    this._persistence, {
    Future<void> Function(List<String> previousFingerprints)? onReset,
    Future<void> Function(String previousHash, String nextHash)? onCertificateChanged,
  }) : _onReset = onReset,
       _onCertificateChanged = onCertificateChanged;

  @override
  StoredSecurityContext init() {
    return _persistence.getSecurityContext();
  }
}

/// Generates a new [StoredSecurityContext] and persists it.
class ResetSecurityContextAction extends AsyncReduxAction<SecurityService, StoredSecurityContext> {
  String? _previousHash;
  String? _nextHash;

  @override
  Future<StoredSecurityContext> reduce() async {
    // A reset replaces the device certificate. Nearby identities remembered
    // against the old certificate must not survive into the new security
    // context.
    final previousFingerprints = <String>[];
    try {
      previousFingerprints.addAll(notifier._persistence.getTrustedNearbyPeers().map((peer) => peer.fingerprint));
    } catch (_) {
      // A corrupted trust store is cleared below as well.
    }
    final previousHash = notifier.state.certificateHash;
    _previousHash = previousHash;
    final securityContext = await generateSecurityContext();
    _nextHash = securityContext.certificateHash;
    await notifier._persistence.setSecurityContext(securityContext);
    await notifier._persistence.setTrustedNearbyPeers(const []);
    try {
      await notifier._onReset?.call(previousFingerprints);
    } catch (_) {
      // Trust-store notifications must never block resetting the certificate.
    }
    return securityContext;
  }

  @override
  void after() {
    final previousHash = _previousHash;
    final nextHash = _nextHash;
    if (previousHash == null || nextHash == null) {
      return;
    }
    if (previousHash.trim().toUpperCase() == nextHash.trim().toUpperCase()) {
      return;
    }
    // Runs after the provider state was updated with the new context, so the
    // server restarts with and reports the new certificate hash (F16).
    unawaited(
      () async {
        try {
          await notifier._onCertificateChanged?.call(previousHash, nextHash);
        } catch (_) {
          // Nearby health invalidation must never break certificate updates.
        }
      }(),
    );
  }
}
