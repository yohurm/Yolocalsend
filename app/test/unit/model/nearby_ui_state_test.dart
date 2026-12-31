import 'dart:convert';

import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:test/test.dart';

String _ridWithTail(int secondLast, int last) {
  final bytes = List<int>.generate(16, (index) => index);
  bytes[14] = secondLast;
  bytes[15] = last;
  return base64Url.encode(bytes).replaceAll('=', '');
}

void main() {
  group('nearby marker', () {
    test('uses the uppercase hex of the last two rid bytes', () {
      final rid = _ridWithTail(0x0a, 0xff);
      expect(nearbyMarkerFromRid(rid), '0AFF');
    });

    test('returns empty for missing or invalid rid', () {
      expect(nearbyMarkerFromRid(null), '');
      expect(nearbyMarkerFromRid(''), '');
      expect(nearbyMarkerFromRid('not base64 !!!'), '');
    });
  });

  group('nearby path support', () {
    const receiveCandidate = NearbyUiCandidate(
      candidateId: 'c1',
      rid: 'rid',
      roles: kNearbyUiRoleReceive,
      capabilities: kNearbyUiCapDirect | kNearbyUiCapAwareData,
      marker: 'ABCD',
    );

    test('lists advertised usable paths', () {
      final support = nearbyPathSupportFor(receiveCandidate);
      expect(support.canSend, isTrue);
      expect(support.paths, [NearbyUiPath.aware, NearbyUiPath.direct]);
      expect(support.reason, isNull);
    });

    test('intersects with local capabilities when known', () {
      final support = nearbyPathSupportFor(receiveCandidate, localCapabilities: kNearbyUiCapDirect);
      expect(support.paths, [NearbyUiPath.direct]);
    });

    test('uses lanReachable as a LAN path', () {
      const candidate = NearbyUiCandidate(
        candidateId: 'c1',
        rid: 'rid',
        roles: kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapDirect,
        marker: 'ABCD',
        lanReachable: true,
      );
      expect(nearbyPathSupportFor(candidate).paths, [NearbyUiPath.lan, NearbyUiPath.direct]);
    });

    test('requires at least one shared control carrier', () {
      const hotspotOnly = NearbyUiCandidate(
        candidateId: 'hotspot-only',
        rid: 'rid',
        roles: kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapHostHotspot,
        marker: 'ABCD',
      );
      final noControl = nearbyPathSupportFor(
        hotspotOnly,
        localCapabilities: kNearbyUiCapJoinHotspot | kNearbyUiCapGattControl,
      );
      expect(noControl.canSend, isFalse);
      expect(noControl.paths, isEmpty);
      expect(noControl.reason, NearbyUiUnavailableReason.noDataPath);

      const hotspotWithDirect = NearbyUiCandidate(
        candidateId: 'hotspot-direct',
        rid: 'rid',
        roles: kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapHostHotspot | kNearbyUiCapDirect,
        marker: 'ABCD',
      );
      final withDirect = nearbyPathSupportFor(
        hotspotWithDirect,
        localCapabilities: kNearbyUiCapJoinHotspot | kNearbyUiCapDirect,
      );
      expect(withDirect.canSend, isTrue);
      expect(withDirect.paths, [NearbyUiPath.direct, NearbyUiPath.hotspot]);

      final localMissingControl = nearbyPathSupportFor(
        hotspotWithDirect,
        localCapabilities: kNearbyUiCapJoinHotspot | kNearbyUiCapGattControl,
      );
      expect(localMissingControl.canSend, isFalse);
      expect(localMissingControl.reason, NearbyUiUnavailableReason.localMissingPath);
    });

    test('explains receiver role, missing data path and local mismatches', () {
      const sendOnly = NearbyUiCandidate(
        candidateId: 'c1',
        rid: 'rid',
        roles: kNearbyUiRoleSend,
        capabilities: kNearbyUiCapDirect,
        marker: 'ABCD',
      );
      expect(nearbyPathSupportFor(sendOnly).reason, NearbyUiUnavailableReason.notReceiving);

      const bleOnly = NearbyUiCandidate(
        candidateId: 'c2',
        rid: 'rid',
        roles: kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapGattControl,
        marker: 'ABCD',
      );
      expect(nearbyPathSupportFor(bleOnly).reason, NearbyUiUnavailableReason.noDataPath);

      final localMissing = nearbyPathSupportFor(receiveCandidate, localCapabilities: kNearbyUiCapAppleP2p);
      expect(localMissing.reason, NearbyUiUnavailableReason.localMissingPath);

      final localCannotSend = nearbyPathSupportFor(receiveCandidate, localRoles: kNearbyUiRoleReceive);
      expect(localCannotSend.reason, NearbyUiUnavailableReason.localCannotSend);
    });
  });

  group('nearby UI snapshot JSON', () {
    test('round-trips the frozen contract shape', () {
      final rid = _ridWithTail(0x12, 0x34);
      final json = <String, dynamic>{
        'generation': 4,
        'scanDeadlineMs': 15100000,
        'advertiseDeadlineMs': 16000000,
        'nowMs': 15000000,
        'advertising': true,
        'restrictedEntrance': true,
        'advertisingRid': rid,
        'candidates': [
          {
            'candidateId': 'cand-1',
            'rid': rid,
            'displayName': 'Desk Phone',
            'roles': 3,
            'capabilities': kNearbyUiCapDirect | kNearbyUiCapAwareData | kNearbyUiCapGattControl,
            'marker': '1234',
            'observations': [
              {
                'source': 'ble',
                'sourceHandle': 'handle-1',
                'descriptor': {
                  'version': 1,
                  'roles': 3,
                  'capabilities': kNearbyUiCapDirect,
                  'rid': rid,
                },
                'displayName': 'Desk Phone',
                'rssi': -50,
                'lastSeenMs': 14999000,
              },
              {
                'source': 'direct',
                'sourceHandle': 'handle-2',
                'descriptor': {
                  'version': 1,
                  'roles': 3,
                  'capabilities': kNearbyUiCapDirect,
                  'rid': rid,
                },
                'displayName': null,
                'rssi': null,
                'lastSeenMs': 14999500,
              },
            ],
            'primarySource': 'ble',
            'phase': 'discovered',
            'failure': null,
            'lanReachable': false,
          },
        ],
        'attempt': {
          'attemptId': 'attempt-1',
          'candidateId': 'cand-1',
          'rid': rid,
          'localRoles': 1,
          'remoteRoles': 2,
          'localCapabilities': kNearbyUiCapDirect,
          'remoteCapabilities': kNearbyUiCapDirect,
          'peerFingerprint': 'PEERFP',
          'peerVerified': false,
          'rememberedPeer': false,
          'phase': 'verifying',
          'path': 'direct',
          'pathEpoch': 2,
          'pathHandle': 'path-1',
          'leaseId': '42',
          'remoteHost': null,
          'remotePort': null,
          'reversePort': null,
          'managedStreamId': null,
          'failure': 'timeout',
        },
        'target': {
          'attemptId': 'attempt-1',
          'rid': rid,
          'peerFingerprint': 'PEERFP',
          'path': 'direct',
          'localRole': 1,
          'leaseId': '42',
          'remoteHost': 'fe80::1',
          'remotePort': 53317,
          'reversePort': null,
          'managedStreamId': null,
          'pathEpoch': 2,
          'expiresAtMs': 16000000,
        },
        'lastFailure': 'permissionDenied',
      };

      final snapshot = NearbyUiSnapshot.fromJson(json);
      expect(snapshot.generation, 4);
      expect(nearbyMarkerFromRid(snapshot.advertisingRid), '1234');
      expect(snapshot.candidates, hasLength(1));
      final candidate = snapshot.candidates.single;
      expect(candidate.displayName, 'Desk Phone');
      expect(candidate.sources, [NearbyUiSource.ble, NearbyUiSource.direct]);
      expect(candidate.phase, NearbyUiPhase.discovered);
      expect(snapshot.attempt?.phase, NearbyUiPhase.verifying);
      expect(snapshot.attempt?.failure, NearbyUiFailure.timeout);
      expect(snapshot.target?.path, NearbyUiPath.direct);
      expect(snapshot.lastFailure, NearbyUiFailure.permissionDenied);

      final encoded = snapshot.toJson();
      expect(encoded['generation'], 4);
      expect((encoded['candidates'] as List).single['marker'], '1234');
      expect(encoded['lastFailure'], 'permissionDenied');
      expect((encoded['attempt'] as Map)['failure'], 'timeout');

      final reparsed = NearbyUiSnapshot.fromJson(encoded);
      expect(reparsed.candidates.single.marker, '1234');
      expect(reparsed.lastFailure, NearbyUiFailure.permissionDenied);
      expect(reparsed.advertisingRid, rid);
    });

    test('tolerates unknown enum values and malformed nullable fields', () {
      final snapshot = NearbyUiSnapshot.fromJson({
        'generation': 1,
        'nowMs': 0,
        'candidates': [
          {
            'candidateId': 'c1',
            'rid': 'rid',
            'roles': 2,
            'capabilities': 0,
            'marker': '',
            'primarySource': 'unknown',
            'phase': 'futurePhase',
            'failure': 'futureFailure',
          },
        ],
        'lastFailure': 'futureFailure',
      });
      expect(snapshot.candidates.single.phase, NearbyUiPhase.discovered);
      expect(snapshot.candidates.single.failure, isNull);
      expect(snapshot.candidates.single.primarySource, isNull);
      expect(snapshot.lastFailure, isNull);
    });
  });

  group('nearby UI state countdown and failure', () {
    test('derives scan and visibility remaining time from nowMs', () {
      final state = NearbyUiState(
        nowMs: 10000,
        snapshot: const NearbyUiSnapshot(
          scanDeadlineMs: 25000,
          advertiseDeadlineMs: 130000,
          advertising: true,
        ),
      );
      expect(state.scanRemainingMs, 15000);
      expect(state.scanActive, isTrue);
      expect(state.scanProgress, 1.0);
      expect(state.advertiseRemainingMs, 120000);
      expect(state.advertisingActive, isTrue);
      expect(state.advertisingExpired, isFalse);

      final expired = state.copyWith(nowMs: 300000);
      expect(expired.scanRemainingMs, 0);
      expect(expired.scanActive, isFalse);
      expect(expired.advertiseRemainingMs, 0);
      expect(expired.advertisingActive, isFalse);
      expect(expired.advertisingExpired, isTrue);
    });

    test('reports attempt failure before lastFailure and ignores stale failures during active attempts', () {
      const attempt = NearbyUiAttempt(
        attemptId: 'a1',
        candidateId: 'c1',
        rid: 'rid',
        phase: NearbyUiPhase.failed,
        failure: NearbyUiFailure.identityMismatch,
      );
      const failed = NearbyUiState(
        snapshot: NearbyUiSnapshot(
          attempt: attempt,
          lastFailure: NearbyUiFailure.timeout,
        ),
      );
      expect(failed.activeFailure, NearbyUiFailure.identityMismatch);

      const linking = NearbyUiState(
        snapshot: NearbyUiSnapshot(
          attempt: NearbyUiAttempt(
            attemptId: 'a2',
            candidateId: 'c1',
            rid: 'rid',
            phase: NearbyUiPhase.linking,
          ),
          lastFailure: NearbyUiFailure.timeout,
        ),
      );
      expect(linking.activeFailure, isNull);
      expect(linking.connecting, isTrue);
    });
  });

  group('nearby F05/F07/F12 UI state', () {
    test('LAN-reachable candidates still need a shared control carrier', () {
      const lanOnly = NearbyUiCandidate(
        candidateId: 'c-lan',
        rid: 'rid',
        roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapGattControl,
        marker: 'ABCD',
        lanReachable: true,
      );
      final support = nearbyPathSupportFor(
        lanOnly,
        localCapabilities: kNearbyUiCapGattControl,
      );
      expect(support.canSend, isTrue);
      expect(support.reason, isNull);
      expect(support.paths, [NearbyUiPath.lan]);

      final missingLocalControl = nearbyPathSupportFor(
        lanOnly,
        localCapabilities: kNearbyUiCapAppleP2p,
      );
      expect(missingLocalControl.canSend, isFalse);
      expect(missingLocalControl.reason, NearbyUiUnavailableReason.localMissingPath);

      const hotspotLanReachable = NearbyUiCandidate(
        candidateId: 'c-lan-2',
        rid: 'rid',
        roles: kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapJoinHotspot,
        marker: 'ABCD',
        lanReachable: true,
      );
      expect(nearbyPathSupportFor(hotspotLanReachable).canSend, isFalse);
      expect(nearbyPathSupportFor(hotspotLanReachable).paths, isEmpty);
    });

    test('reads and round-trips additive D1 attempt and candidate fields', () {
      final snapshot = NearbyUiSnapshot.fromJson({
        'generation': 2,
        'nowMs': 1000,
        'candidates': [
          {
            'candidateId': 'c1',
            'rid': 'rid',
            'roles': 3,
            'capabilities': 0,
            'marker': 'ABCD',
            'lanReachable': true,
            'futureField': 'ignored',
          },
        ],
        'attempt': {
          'attemptId': 'a1',
          'candidateId': 'c1',
          'rid': 'rid',
          'localRoles': 3,
          'remoteRoles': 3,
          'localCapabilities': 8,
          'remoteCapabilities': 8,
          'peerFingerprint': 'PEERFP',
          'peerVerified': false,
          'rememberedPeer': false,
          'phase': 'verifying',
          'path': 'lan',
          'pathEpoch': 3,
          'pathHandle': 'p1',
          'leaseId': null,
          'remoteHost': null,
          'remotePort': null,
          'reversePort': null,
          'managedStreamId': null,
          'failure': null,
          'localRole': kNearbyUiRoleReceive,
          'pathOrder': ['lan', 'direct'],
          'triedPaths': ['direct'],
          'pathFailures': {'direct': 'linkFailed', 'lan': 'futureFailure'},
          'bindingLocked': true,
          'targetCommitted': true,
          'controlTransportId': 'ble-1',
          'lanHost': 'fe80::1%3',
          'lanPort': 53317,
          'unknownAttemptField': {'nested': true},
        },
        'unknownSnapshotField': 1,
      });

      expect(snapshot.candidates.single.lanReachable, isTrue);
      final attempt = snapshot.attempt!;
      expect(attempt.localRole, kNearbyUiRoleReceive);
      expect(attempt.isReceiver, isTrue);
      expect(attempt.pathOrder, [NearbyUiPath.lan, NearbyUiPath.direct]);
      expect(attempt.triedPaths, [NearbyUiPath.direct]);
      expect(attempt.pathFailures, {NearbyUiPath.direct: NearbyUiFailure.linkFailed});
      expect(attempt.bindingLocked, isTrue);
      expect(attempt.targetCommitted, isTrue);
      expect(attempt.controlTransportId, 'ble-1');
      expect(attempt.lanHost, 'fe80::1%3');
      expect(attempt.lanPort, 53317);

      final encoded = snapshot.toJson();
      final encodedAttempt = encoded['attempt'] as Map<String, dynamic>;
      expect(encodedAttempt['localRole'], kNearbyUiRoleReceive);
      expect(encodedAttempt['pathOrder'], ['lan', 'direct']);
      expect(encodedAttempt['pathFailures'], {'direct': 'linkFailed'});
      final reparsed = NearbyUiSnapshot.fromJson(encoded);
      expect(reparsed.attempt!.localRole, kNearbyUiRoleReceive);
      expect(reparsed.attempt!.pathFailures[NearbyUiPath.direct], NearbyUiFailure.linkFailed);
    });

    test('platform failures hide scanning and visibility and drive receive verification', () {
      const attemptSend = NearbyUiAttempt(
        attemptId: 'a1',
        candidateId: 'c1',
        rid: 'rid',
        peerFingerprint: 'PEERFP',
        phase: NearbyUiPhase.verifying,
      );
      const attemptReceive = NearbyUiAttempt(
        attemptId: 'a1',
        candidateId: 'c1',
        rid: 'rid',
        peerFingerprint: 'PEERFP',
        phase: NearbyUiPhase.verifying,
        localRole: kNearbyUiRoleReceive,
      );
      const unavailable = NearbyUiState(
        nowMs: 1000,
        platformStatusKnown: true,
        platformAvailable: false,
        platformFailure: NearbyUiFailure.permissionDenied,
        capabilityFailures: {'bleScan': NearbyUiFailure.permissionDenied, 'direct': NearbyUiFailure.unsupported},
        snapshot: NearbyUiSnapshot(
          scanDeadlineMs: 16000,
          advertising: true,
          advertiseDeadlineMs: 121000,
          attempt: attemptSend,
        ),
      );
      expect(unavailable.scanActive, isFalse);
      expect(unavailable.advertisingActive, isFalse);
      expect(unavailable.capabilityFailures, hasLength(2));
      expect(unavailable.receiveVerificationPending, isFalse);

      const receiveState = NearbyUiState(
        snapshot: NearbyUiSnapshot(attempt: attemptReceive),
      );
      expect(receiveState.receiveVerificationPending, isTrue);

      const linkingReceive = NearbyUiState(
        snapshot: NearbyUiSnapshot(
          attempt: NearbyUiAttempt(
            attemptId: 'a1',
            candidateId: 'c1',
            rid: 'rid',
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.linking,
            localRole: kNearbyUiRoleReceive,
          ),
        ),
      );
      expect(linkingReceive.receiveVerificationPending, isFalse);
    });

    test('parses the disabled failure distinctly from permissionDenied', () {
      expect(NearbyUiFailure.tryParse('disabled'), NearbyUiFailure.disabled);
      expect(NearbyUiFailure.tryParse('permissionDenied'), NearbyUiFailure.permissionDenied);
    });

    test('parses and round-trips additive confirmation, LAN failure, handoff and budget fields', () {
      final attempt = NearbyUiAttempt.fromJson({
        'attemptId': 'a1',
        'candidateId': 'c1',
        'rid': 'rid',
        'localRoles': 1,
        'remoteRoles': 2,
        'localCapabilities': 0,
        'remoteCapabilities': 0,
        'peerFingerprint': 'PEERFP',
        'peerVerified': true,
        'rememberedPeer': false,
        'phase': 'linking',
        'path': 'hotspot',
        'pathEpoch': 1,
        'pathHandle': null,
        'leaseId': null,
        'remoteHost': null,
        'remotePort': null,
        'reversePort': null,
        'managedStreamId': null,
        'localRole': 1,
        'hotspotHostRole': 2,
        'bothConfirmed': true,
        'localConfirmed': true,
        'remoteConfirmed': true,
        'awaitingRouteEvaluation': true,
        'lanFailure': 'identityMismatch',
        'lanHttpStatus': 503,
        'handoffCompleted': false,
        'terminal': false,
        'linkDeadlineMs': 150000,
      });
      expect(attempt.bothConfirmed, isTrue);
      expect(attempt.localConfirmed, isTrue);
      expect(attempt.remoteConfirmed, isTrue);
      expect(attempt.awaitingRouteEvaluation, isTrue);
      expect(attempt.lanFailure, NearbyUiFailure.identityMismatch);
      expect(attempt.lanHttpStatus, 503);
      expect(attempt.linkDeadlineMs, 150000);
      expect(attempt.joiningHotspot, isTrue);

      final encoded = attempt.toJson();
      final reparsed = NearbyUiAttempt.fromJson(encoded);
      expect(reparsed.localConfirmed, isTrue);
      expect(reparsed.remoteConfirmed, isTrue);
      expect(reparsed.bothConfirmed, isTrue);
      expect(reparsed.lanFailure, NearbyUiFailure.identityMismatch);
      expect(reparsed.lanHttpStatus, 503);
      expect(reparsed.linkDeadlineMs, 150000);
      expect(reparsed.hotspotHostRole, kNearbyUiRoleReceive);
      expect(reparsed.joiningHotspot, isTrue);
    });

    test('maps new failure names and legacy synonyms without breaking old values', () {
      expect(NearbyUiFailure.tryParse('rejected'), NearbyUiFailure.rejected);
      expect(NearbyUiFailure.tryParse('declined'), NearbyUiFailure.rejected);
      expect(NearbyUiFailure.tryParse('userRejected'), NearbyUiFailure.rejected);
      expect(NearbyUiFailure.tryParse('systemNetworkUnavailable'), NearbyUiFailure.systemNetworkUnavailable);
      expect(NearbyUiFailure.tryParse('noUsableNetwork'), NearbyUiFailure.systemNetworkUnavailable);
      expect(NearbyUiFailure.tryParse('userCancelled'), NearbyUiFailure.cancelled);
      expect(NearbyUiFailure.tryParse('permissionDenied'), NearbyUiFailure.permissionDenied);
      expect(NearbyUiFailure.tryParse('networkUnavailable'), NearbyUiFailure.networkUnavailable);
      expect(NearbyUiFailure.tryParse('unknownFutureValue'), isNull);
    });
  });
}
