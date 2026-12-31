import 'dart:convert';

import 'package:localsend_app/model/persistence/trusted_nearby_peer.dart';
import 'package:localsend_app/provider/network/nearby_trust_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as rust_crypto;
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

class _SyncState extends Fake implements SyncState {}

class _FakeRustLibApi extends Fake implements RustLibApi {
  @override
  Future<rust_crypto.SecurityContext> crateApiCryptoGenerateSecurityContext() async {
    return const rust_crypto.SecurityContext(
      privateKey: 'new-private',
      publicKey: 'new-public',
      certificate: 'new-cert',
      certificateHash: 'NEWHASH',
    );
  }
}

const _initialSecurity = StoredSecurityContext(
  privateKey: 'old-private',
  publicKey: 'old-public',
  certificate: 'old-cert',
  certificateHash: 'OLDHASH',
);

void main() {
  setUpAll(() {
    RustLib.initMock(api: _FakeRustLibApi());
  });

  late MockPersistenceService persistence;
  late List<TrustedNearbyPeer> storedPeers;
  late StoredSecurityContext storedSecurity;

  setUp(() {
    storedPeers = [];
    storedSecurity = _initialSecurity;
    persistence = MockPersistenceService();
    when(persistence.getTrustedNearbyPeers()).thenAnswer((_) => List<TrustedNearbyPeer>.of(storedPeers));
    when(persistence.setTrustedNearbyPeers(any)).thenAnswer((invocation) async {
      storedPeers = List<TrustedNearbyPeer>.of(invocation.positionalArguments.single as List<TrustedNearbyPeer>);
    });
    when(persistence.getSecurityContext()).thenAnswer((_) => storedSecurity);
    when(persistence.setSecurityContext(any)).thenAnswer((invocation) async {
      storedSecurity = invocation.positionalArguments.single as StoredSecurityContext;
    });
  });

  RefenaContainer createContainer() {
    return RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {
            IsolateNearbyTrustUpdateAction: null,
            IsolateNearbyTrustRevokedAction: null,
            IsolateSyncSecurityContextAction: null,
          },
        ),
      ],
    );
  }

  group('TrustedNearbyPeer JSON', () {
    test('toJson/fromJson round-trip preserves fingerprint, name and UTC time', () {
      final peer = TrustedNearbyPeer(
        fingerprint: 'AABBCC',
        displayName: 'Phone',
        confirmedAt: DateTime.utc(2026, 12, 30, 11, 30, 8),
      );
      final decoded = TrustedNearbyPeer.fromJson(jsonDecode(jsonEncode(peer.toJson())) as Map<String, dynamic>);
      expect(decoded, peer);
      expect(decoded.fingerprint, 'AABBCC');
      expect(decoded.displayName, 'Phone');
      expect(decoded.confirmedAt.isUtc, isTrue);
      expect(decoded.confirmedAt, DateTime.utc(2026, 12, 30, 11, 30, 8));
    });

    test('fromJson normalizes fingerprints and rejects malformed records', () {
      final peer = TrustedNearbyPeer.fromJson({
        'fingerprint': ' aabbcc ',
        'displayName': '  ',
        'confirmedAt': 0,
      });
      expect(peer.fingerprint, 'AABBCC');
      expect(peer.displayName, isNull);
      expect(peer.confirmedAt, DateTime.fromMillisecondsSinceEpoch(0, isUtc: true));

      expect(() => TrustedNearbyPeer.fromJson({'confirmedAt': '2026-01-01T00:00:00Z'}), throwsFormatException);
      expect(() => TrustedNearbyPeer.fromJson({'fingerprint': 'AA'}), throwsFormatException);
    });
  });

  group('NearbyTrustController', () {
    test('never maps an empty candidate id to a remembered fingerprint', () {
      bool remembered(String fingerprint) => fingerprint.toUpperCase() == 'AABBCC';
      expect(
        nearbyRememberedFingerprintByCandidate(
          candidateId: '',
          peerFingerprint: 'aabbcc',
          isRemembered: remembered,
        ),
        isEmpty,
      );
      expect(
        nearbyRememberedFingerprintByCandidate(
          candidateId: '   ',
          peerFingerprint: 'AABBCC',
          isRemembered: remembered,
        ),
        isEmpty,
      );
      expect(
        nearbyRememberedFingerprintByCandidate(
          candidateId: 'cand-1',
          peerFingerprint: '',
          isRemembered: remembered,
        ),
        isEmpty,
      );
      expect(
        nearbyRememberedFingerprintByCandidate(
          candidateId: 'cand-1',
          peerFingerprint: 'DDEEFF',
          isRemembered: remembered,
        ),
        isEmpty,
      );
      expect(
        nearbyRememberedFingerprintByCandidate(
          candidateId: 'cand-1',
          peerFingerprint: 'aabbcc',
          isRemembered: remembered,
        ),
        {'cand-1': 'aabbcc'},
      );
    });

    test('loads persisted peers on init', () {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABB', displayName: 'Laptop', confirmedAt: DateTime.utc(2026)),
      ];
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final state = container.read(nearbyTrustProvider);
      expect(state, hasLength(1));
      expect(state.single.fingerprint, 'AABB');
      expect(container.notifier(nearbyTrustProvider).isRemembered('aabb'), isTrue);
      expect(container.notifier(nearbyTrustProvider).peerFor('AABB')?.displayName, 'Laptop');
    });

    test('remembers, persists and is idempotent', () async {
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);

      await trust.remember(fingerprint: 'aabbcc', displayName: 'Phone');
      expect(trust.isRemembered('AABBCC'), isTrue);
      expect(storedPeers, hasLength(1));
      expect(storedPeers.single.fingerprint, 'AABBCC');
      expect(storedPeers.single.displayName, 'Phone');
      final confirmedAt = storedPeers.single.confirmedAt;

      // Remembering the same identity again must not overwrite the confirmation
      // time or add a duplicate record.
      await trust.remember(fingerprint: 'AABBCC', displayName: 'Phone');
      expect(storedPeers, hasLength(1));
      expect(storedPeers.single.confirmedAt, confirmedAt);

      // A changed certificate has a new fingerprint: it is a new identity and
      // must not overwrite or remove the old trusted record.
      await trust.remember(fingerprint: 'DDEEFF', displayName: 'SameName');
      expect(trust.isRemembered('AABBCC'), isTrue);
      expect(trust.isRemembered('DDEEFF'), isTrue);
      expect(storedPeers, hasLength(2));
      expect(storedPeers.map((peer) => peer.fingerprint), containsAll(['AABBCC', 'DDEEFF']));
    });

    test('revoke removes only that fingerprint and persists', () async {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABBCC', confirmedAt: DateTime.utc(2026)),
        TrustedNearbyPeer(fingerprint: 'DDEEFF', confirmedAt: DateTime.utc(2026)),
      ];
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);

      await trust.revoke('aabbcc');
      expect(trust.isRemembered('AABBCC'), isFalse);
      expect(trust.isRemembered('DDEEFF'), isTrue);
      expect(storedPeers.map((peer) => peer.fingerprint), ['DDEEFF']);

      // Unknown fingerprints are a safe no-op.
      await trust.revoke('112233');
      expect(storedPeers, hasLength(1));
    });

    test('clear removes all remembered peers', () async {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABBCC', confirmedAt: DateTime.utc(2026)),
        TrustedNearbyPeer(fingerprint: 'DDEEFF', confirmedAt: DateTime.utc(2026)),
      ];
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);

      await trust.clear();
      expect(container.read(nearbyTrustProvider), isEmpty);
      expect(storedPeers, isEmpty);
    });

    test('clearOnSecurityReset clears persisted records', () async {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABBCC', confirmedAt: DateTime.utc(2026)),
      ];
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);
      expect(container.read(nearbyTrustProvider), hasLength(1));

      await trust.clearOnSecurityReset();
      expect(container.read(nearbyTrustProvider), isEmpty);
      expect(storedPeers, isEmpty);
    });

    test('security context reset clears nearby trust records', () async {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABBCC', confirmedAt: DateTime.utc(2026)),
      ];
      final container = createContainer();
      addTearDown(container.disposeContainer);
      expect(container.read(nearbyTrustProvider), hasLength(1));

      await container.redux(securityProvider).dispatchAsync(ResetSecurityContextAction());

      // The trust clearing runs asynchronously from securityProvider.onChanged.
      for (var attempt = 0; attempt < 50 && storedPeers.isNotEmpty; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(storedSecurity.certificateHash, 'NEWHASH');
      expect(storedPeers, isEmpty);
      expect(container.read(nearbyTrustProvider), isEmpty);
    });

    test('does not update memory or trust state when persistence fails', () async {
      storedPeers = [
        TrustedNearbyPeer(fingerprint: 'AABBCC', confirmedAt: DateTime.utc(2026)),
      ];
      when(persistence.setTrustedNearbyPeers(any)).thenAnswer((_) async {
        throw StateError('disk full');
      });
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);
      final before = container.read(nearbyTrustProvider);

      await trust.remember(fingerprint: 'DDEEFF', displayName: 'Phone');
      expect(container.read(nearbyTrustProvider), same(before));
      expect(trust.isRemembered('DDEEFF'), isFalse);
      expect(storedPeers.map((peer) => peer.fingerprint), ['AABBCC']);
      expect(trust.persistenceError.value, isNotNull);

      await trust.revoke('aabbcc');
      expect(trust.isRemembered('AABBCC'), isTrue);
      expect(storedPeers.map((peer) => peer.fingerprint), ['AABBCC']);

      await trust.clear();
      expect(container.read(nearbyTrustProvider), hasLength(1));
      expect(storedPeers, hasLength(1));

      // A later successful write clears the error and updates memory.
      when(persistence.setTrustedNearbyPeers(any)).thenAnswer((invocation) async {
        storedPeers = List<TrustedNearbyPeer>.of(invocation.positionalArguments.single as List<TrustedNearbyPeer>);
      });
      await trust.remember(fingerprint: 'DDEEFF', displayName: 'Phone');
      expect(trust.isRemembered('DDEEFF'), isTrue);
      expect(trust.persistenceError.value, isNull);
    });

    test('load failure returns an empty list and exposes the persistence error', () {
      when(persistence.getTrustedNearbyPeers()).thenThrow(StateError('corrupt store'));
      final container = createContainer();
      addTearDown(container.disposeContainer);
      final trust = container.notifier(nearbyTrustProvider);
      expect(container.read(nearbyTrustProvider), isEmpty);
      expect(trust.persistenceError.value, isNotNull);
    });
  });
}
