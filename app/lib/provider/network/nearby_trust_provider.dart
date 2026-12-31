import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localsend_app/model/persistence/trusted_nearby_peer.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

final _logger = Logger('NearbyTrust');

/// Builds the `candidateId -> fingerprint` map pushed to the coordinator.
///
/// Inbound attempts do not have a candidate id (they were not selected from
/// the local candidate list). An empty key would match every such attempt and
/// make unrelated peers fail with `identityMismatch`, so empty ids and empty
/// fingerprints are never inserted.
Map<String, String> nearbyRememberedFingerprintByCandidate({
  required String? candidateId,
  required String? peerFingerprint,
  required bool Function(String fingerprint) isRemembered,
}) {
  final candidate = candidateId?.trim();
  final fingerprint = peerFingerprint?.trim();
  if (candidate == null ||
      candidate.isEmpty ||
      fingerprint == null ||
      fingerprint.isEmpty ||
      !isRemembered(fingerprint)) {
    return const <String, String>{};
  }
  return <String, String>{candidate: fingerprint};
}

/// Persisted trust decisions for nearby peers, keyed by the verified
/// certificate fingerprint. The trusted set is also fed back into the
/// coordinator so remembered identities can skip the repeated verification.
final nearbyTrustProvider = NotifierProvider<NearbyTrustController, List<TrustedNearbyPeer>>(
  (ref) => NearbyTrustController(ref.read(persistenceProvider)),
  debugLabel: 'nearbyTrustProvider',
);

class NearbyTrustController extends Notifier<List<TrustedNearbyPeer>> {
  NearbyTrustController(this._persistence);

  final PersistenceService _persistence;
  final ValueNotifier<String?> _persistenceError = ValueNotifier<String?>(null);

  /// Last persistence/load failure, cleared after the next successful write.
  /// The in-memory trust list is only updated after persistence succeeds.
  ValueListenable<String?> get persistenceError => _persistenceError;

  @override
  List<TrustedNearbyPeer> init() {
    try {
      return List.unmodifiable(_persistence.getTrustedNearbyPeers());
    } catch (e) {
      _logger.warning('Could not load trusted nearby peers', e);
      _persistenceError.value = 'Could not load trusted nearby peers';
      return const [];
    }
  }
  bool isRemembered(String fingerprint) {
    final normalized = fingerprint.trim().toUpperCase();
    if (normalized.isEmpty) {
      return false;
    }
    return state.any((peer) => peer.fingerprint.toUpperCase() == normalized);
  }

  TrustedNearbyPeer? peerFor(String fingerprint) {
    final normalized = fingerprint.trim().toUpperCase();
    for (final peer in state) {
      if (peer.fingerprint.toUpperCase() == normalized) {
        return peer;
      }
    }
    return null;
  }

  /// Remembers [fingerprint] after the user explicitly confirmed it.
  ///
  /// Idempotent and never replaces another fingerprint: a changed certificate
  /// is a new identity that has to pass verification on its own, while the old
  /// record stays until the user revokes it or resets the security context.
  Future<void> remember({
    required String fingerprint,
    String? displayName,
  }) async {
    final normalized = fingerprint.trim().toUpperCase();
    if (normalized.isEmpty) {
      return;
    }
    final name = displayName?.trim();
    final existingIndex = state.indexWhere((peer) => peer.fingerprint.toUpperCase() == normalized);
    if (existingIndex >= 0) {
      final existing = state[existingIndex];
      if (name == null || name.isEmpty || name == existing.displayName) {
        _pushTrust();
        return;
      }
      final updated = List<TrustedNearbyPeer>.unmodifiable(
        <TrustedNearbyPeer>[...state]..[existingIndex] = existing.copyWith(displayName: name),
      );
      if (!await _persist(updated)) {
        return;
      }
      state = updated;
      _pushTrust();
      return;
    }

    final peer = TrustedNearbyPeer(
      fingerprint: normalized,
      displayName: name == null || name.isEmpty ? null : name,
      confirmedAt: DateTime.now().toUtc(),
    );
    final updated = List<TrustedNearbyPeer>.unmodifiable(<TrustedNearbyPeer>[...state, peer]);
    if (!await _persist(updated)) {
      return;
    }
    state = updated;
    _pushTrust();
  }

  /// Revokes trust for [fingerprint] and removes its persisted record.
  ///
  /// When [notifyCoordinator] is true the coordinator is told to forget the
  /// fingerprint, which terminates a matching active attempt. Event handlers
  /// pass false because the coordinator already initiated the forget.
  Future<void> revoke(String fingerprint, {bool notifyCoordinator = true}) async {
    final normalized = fingerprint.trim().toUpperCase();
    final updated = state.where((peer) => peer.fingerprint.toUpperCase() != normalized).toList(growable: false);
    if (updated.length == state.length) {
      return;
    }
    final immutable = List<TrustedNearbyPeer>.unmodifiable(updated);
    if (!await _persist(immutable)) {
      return;
    }
    state = immutable;
    _pushTrust();
    if (notifyCoordinator) {
      _dispatch(IsolateNearbyTrustRevokedAction(fingerprint: normalized));
    }
  }

  /// Clears all remembered peers.
  Future<void> clear() => _clear(notifyCoordinator: true);

  /// Called when the local security context (device certificate) is reset:
  /// every old fingerprint is stale, so the trust store is cleared and the
  /// coordinator is told to forget all previously remembered identities.
  Future<void> clearOnSecurityReset({Iterable<String>? previousFingerprints}) async {
    final fingerprints = <String>{
      for (final peer in state) peer.fingerprint.toUpperCase(),
      ...?previousFingerprints?.map((fingerprint) => fingerprint.trim().toUpperCase()),
    }..remove('');
    final previous = state;
    if (previous.isNotEmpty) {
      if (!await _persist(const [])) {
        return;
      }
      state = const [];
    }
    _pushTrust();
    for (final fingerprint in fingerprints) {
      _dispatch(IsolateNearbyTrustRevokedAction(fingerprint: fingerprint));
    }
  }

  Future<void> _clear({required bool notifyCoordinator}) async {
    final previous = state;
    if (previous.isNotEmpty) {
      if (!await _persist(const [])) {
        return;
      }
      state = const [];
    }
    _pushTrust();
    if (notifyCoordinator) {
      for (final peer in previous) {
        _dispatch(IsolateNearbyTrustRevokedAction(fingerprint: peer.fingerprint));
      }
    }
  }

  Future<bool> _persist(List<TrustedNearbyPeer> peers) async {
    try {
      await _persistence.setTrustedNearbyPeers(peers);
      _persistenceError.value = null;
      return true;
    } catch (e) {
      _logger.warning('Could not persist trusted nearby peers', e);
      _persistenceError.value = 'Could not persist trusted nearby peers';
      return false;
    }
  }

  void _pushTrust() {
    var byCandidate = const <String, String>{};
    try {
      final attempt = ref.read(nearbyProvider).attempt;
      if (attempt != null) {
        byCandidate = nearbyRememberedFingerprintByCandidate(
          candidateId: attempt.candidateId,
          peerFingerprint: attempt.peerFingerprint,
          isRemembered: isRemembered,
        );
      }
    } catch (_) {
      // The UI provider may be unavailable in headless tests.
    }
    _dispatch(
      IsolateNearbyTrustUpdateAction(
        rememberedFingerprints: <String>{for (final peer in state) peer.fingerprint},
        rememberedFingerprintByCandidate: byCandidate,
      ),
    );
  }

  void _dispatch(AsyncReduxAction<IsolateController, ParentIsolateState> action) {
    try {
      unawaited(
        ref
            .redux(parentIsolateProvider)
            .dispatchAsync(action)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                _logger.fine('Nearby trust action failed: $error');
              },
            ),
      );
    } catch (e) {
      _logger.fine('Nearby trust action could not be dispatched: $e');
    }
  }

  @override
  void dispose() {
    _persistenceError.dispose();
    super.dispose();
  }
}
