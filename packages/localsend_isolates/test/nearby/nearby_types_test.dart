import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';

void main() {
  group('constants', () {
    test('match the frozen engineering contract', () {
      expect(kNearbyProtocolVersion, 1);
      expect(kNearbyDescriptorLength, 20);
      expect(kCapGattControl, 1 << 0);
      expect(kCapAwareControl, 1 << 1);
      expect(kCapAwareData, 1 << 2);
      expect(kCapDirect, 1 << 3);
      expect(kCapAppleP2p, 1 << 4);
      expect(kCapHostHotspot, 1 << 5);
      expect(kCapJoinHotspot, 1 << 6);
      expect(kCapManagedStream, 1 << 7);
      expect(kRoleSend, 1);
      expect(kRoleReceive, 2);
      expect(kNearbyServiceUuid, 'f59fb957-702a-4a90-9a7f-058fede2aa9a');
      expect(kNearbyGattDescriptorUuid, '762e4203-41f1-4b69-8497-cebeb7c5a6d3');
      expect(kNearbyGattControlUpUuid, '8404c362-2099-40f3-901c-2cbaffadae49');
      expect(kNearbyGattControlDownUuid, 'dfdee688-2214-4a57-a5a9-14aa4ff5dba9');
      expect(kNearbyAwareServiceName, 'yolocal-nearby');
      expect(kNearbyBonjourServiceType, '_yolocal._tcp');
      expect(kNearbyDirectControlPort, 53318);
      expect(kNearbyMaxControlMessageBytes, 8192);
      expect(kNearbyMaxBindBodyBytes, 1024);
      expect(kNearbyBindPath, '/yolocalsend/nearby/v1/bind');
      expect(kNearbyScanWindowMs, 15000);
      expect(kNearbyAdvertiseWindowMs, 120000);
      expect(kNearbyObservationTtlMs, 30000);
      expect(kNearbyControlTimeoutMs, 20000);
      expect(kNearbyUserConfirmTimeoutMs, 90000);
      expect(kNearbyLinkTimeoutMs, 20000);
      expect(kNearbySystemGrantExtraMs, 60000);
      expect(kNearbyTicketTtlMs, 60000);
    });

    test('wire names serialize as required', () {
      expect(NearbyPath.values.map((path) => path.wireName), <String>['lan', 'aware', 'direct', 'appleP2p', 'hotspot']);
      expect(NearbySource.values.map((source) => source.wireName), <String>['ble', 'aware', 'direct', 'appleP2p']);
      expect(NearbyControlType.values.map((type) => type.wireName), <String>[
        'Hello',
        'Confirm',
        'Reject',
        'Propose',
        'Accept',
        'Unavailable',
        'LinkParameters',
        'Ready',
        'Grant',
        'Abort',
        'Released',
      ]);
      for (final path in NearbyPath.values) {
        expect(NearbyPath.parse(path.wireName), path);
      }
      expect(NearbyFailure.parse('timeout'), NearbyFailure.timeout);
      expect(NearbyFailure.parse('disabled'), NearbyFailure.permissionDenied);
      expect(NearbyFailure.parse('nonsense'), NearbyFailure.linkFailed);
      expect(NearbyFailure.identityMismatch.isTerminal, isTrue);
      expect(NearbyFailure.permissionDenied.isTerminal, isTrue);
      expect(NearbyFailure.protocolError.isTerminal, isTrue);
      expect(NearbyFailure.timeout.isTerminal, isFalse);
    });

    test('base64url helpers produce full lengths and reject malformed input', () {
      final random = Random(3);
      final rid = newNearbyId(random);
      final ticket = newNearbyTicket(random);
      expect(rid, hasLength(22));
      expect(rid.contains('='), isFalse);
      expect(ticket, hasLength(43));
      expect(ticket.contains('='), isFalse);
      expect(tryDecodeNearbyBase64Url(rid), hasLength(16));
      expect(tryDecodeNearbyBase64Url(ticket), hasLength(32));
      expect(tryDecodeNearbyBase64Url('$rid='), isNull);
      expect(tryDecodeNearbyBase64Url('not valid!'), isNull);
      expect(tryDecodeNearbyBase64Url(''), isNull);
      expect(tryDecodeNearbyBase64Url(123), isNull);
    });

    test('attemptId tie-break uses unsigned bytes, not string order', () {
      final a = encodeNearbyBase64Url(<int>[0x00, ...List<int>.filled(15, 0)]);
      final b = encodeNearbyBase64Url(<int>[0xD0, ...List<int>.filled(15, 0)]);
      // Base64url string order starts with '0' (0x30) < 'A' (0x41), whereas
      // unsigned byte 0xD0 > 0x00.
      expect(b.compareTo(a) < 0, isTrue);
      expect(compareNearbyAttemptIds(a, b), -1);
      expect(compareNearbyAttemptIds(b, a), 1);
      expect(compareNearbyAttemptIds(a, a), 0);

      final c = encodeNearbyBase64Url(<int>[0x7F, ...List<int>.filled(15, 0)]);
      final d = encodeNearbyBase64Url(<int>[0x80, ...List<int>.filled(15, 0)]);
      expect(compareNearbyAttemptIds(c, d), -1);
      expect(compareNearbyAttemptIds(d, c), 1);
      expect(compareNearbyUnsignedBytes(<int>[1, 2, 3], <int>[1, 2, 4]), -1);
      expect(compareNearbyUnsignedBytes(<int>[1, 2], <int>[1, 2, 0]), -1);
      expect(() => compareNearbyAttemptIds('short', b), throwsFormatException);
    });
  });

  group('NearbyDescriptor', () {
    test('encodes network byte order and decodes roundtrip', () {
      final ridBytes = List<int>.generate(16, (index) => index * 7 + 3);
      final descriptor = NearbyDescriptor(
        roles: kRoleSend | kRoleReceive,
        capabilities: kCapGattControl | kCapAwareData | kCapDirect | kCapManagedStream,
        rid: encodeNearbyBase64Url(ridBytes),
      );
      final bytes = descriptor.encode();
      expect(bytes, hasLength(20));
      expect(bytes[0], 1);
      expect(bytes[1], 3);
      expect(bytes.sublist(4), ridBytes);
      final decoded = NearbyDescriptor.decode(bytes);
      expect(decoded, descriptor);
      expect(decoded.marker, '${ridBytes[14].toRadixString(16).padLeft(2, '0')}${ridBytes[15].toRadixString(16).padLeft(2, '0')}'.toUpperCase());
      expect(decoded.marker, hasLength(4));
    });

    test('masks reserved capability bits on read and writes them as zero', () {
      final rid = encodeNearbyBase64Url(List<int>.filled(16, 0x01));
      final raw = <int>[1, 3, 0xFF, 0xAB, ...List<int>.filled(16, 0x01)];
      final decoded = NearbyDescriptor.decode(raw);
      expect(decoded.capabilities, 0x1AB);
      final high = NearbyDescriptor(roles: kRoleSend, capabilities: 0xFFFF, rid: rid);
      final bytes = high.encode();
      expect(bytes[2], 1);
      expect(bytes[3], 0xFF);
    });

    test('rejects invalid length, version, roles and rid', () {
      List<int> valid() => NearbyDescriptor(
        roles: kRoleReceive,
        capabilities: kCapDirect,
        rid: encodeNearbyBase64Url(List<int>.filled(16, 2)),
      ).encode();

      expect(() => NearbyDescriptor.decode(valid().sublist(0, 19)), throwsFormatException);
      expect(() => NearbyDescriptor.decode(<int>[...valid(), 0]), throwsFormatException);
      final wrongVersion = valid()..[0] = 2;
      expect(() => NearbyDescriptor.decode(wrongVersion), throwsFormatException);
      final noRole = valid()..[1] = 0;
      expect(() => NearbyDescriptor.decode(noRole), throwsFormatException);
      final reservedRole = valid()..[1] = 0x04;
      expect(() => NearbyDescriptor.decode(reservedRole), throwsFormatException);
      final highRole = valid()..[1] = 0x83;
      expect(() => NearbyDescriptor.decode(highRole), throwsFormatException);
      expect(NearbyDescriptor.tryDecode(wrongVersion), isNull);
      expect(() => NearbyDescriptor(roles: 0, capabilities: 0, rid: encodeNearbyBase64Url(List<int>.filled(16, 1))).encode(), throwsFormatException);
      expect(() => NearbyDescriptor(roles: 4, capabilities: 0, rid: encodeNearbyBase64Url(List<int>.filled(16, 1))).encode(), throwsFormatException);
      expect(() => NearbyDescriptor(roles: 1, capabilities: 0, rid: 'short').encode(), throwsFormatException);
      expect(() => _markerViaJson('short'), throwsFormatException);
    });

    test('random creates fresh 22 character rid and json roundtrips', () {
      final random = Random(4);
      final first = NearbyDescriptor.random(roles: kRoleSend, capabilities: 0xFFFE, random: random);
      final second = NearbyDescriptor.random(roles: kRoleSend, capabilities: 0xFFFE, random: random);
      expect(first.rid, hasLength(22));
      expect(first.rid, isNot(second.rid));
      expect(first.capabilities, 0x1FE);
      final restored = NearbyDescriptor.fromJson(first.toJson());
      expect(restored, first);
      expect(
        () => NearbyDescriptor.fromJson(<String, dynamic>{'version': 1, 'roles': 0, 'capabilities': 0, 'rid': first.rid}),
        throwsFormatException,
      );
      expect(() => NearbyDescriptor.fromJson(<String, dynamic>{'version': 1, 'roles': 1, 'capabilities': 0, 'rid': 'x'}), throwsFormatException);
    });
  });

  group('model JSON and copyWith', () {
    test('observation, candidate, attempt, target and snapshot roundtrip', () {
      final descriptor = NearbyDescriptor.random(roles: kRoleSend | kRoleReceive, capabilities: allCapsForTest, random: Random(5));
      final observation = NearbyObservation(
        source: NearbySource.aware,
        sourceHandle: 'aware-handle-1',
        descriptor: descriptor,
        displayName: 'Desk',
        rssi: -51,
        lastSeenMs: 1234,
      );
      final observationRestored = NearbyObservation.fromJson(observation.toJson());
      expect(observationRestored.source, NearbySource.aware);
      expect(observationRestored.sourceHandle, 'aware-handle-1');
      expect(observationRestored.descriptor, descriptor);
      expect(observationRestored.displayName, 'Desk');
      expect(observationRestored.rssi, -51);
      expect(observationRestored.lastSeenMs, 1234);

      final candidate = NearbyCandidate(
        candidateId: newNearbyId(Random(6)),
        rid: descriptor.rid,
        displayName: 'Desk',
        roles: descriptor.roles,
        capabilities: descriptor.capabilities,
        marker: descriptor.marker,
        observations: <NearbyObservation>[observation],
        primarySource: NearbySource.aware,
        phase: NearbyPhase.linking,
        failure: NearbyFailure.timeout,
        lanReachable: true,
        lanHost: '192.168.1.9',
        lanPort: 53317,
        lanNetworkGeneration: 3,
      );
      final candidateRestored = NearbyCandidate.fromJson(candidate.toJson());
      expect(candidateRestored.candidateId, candidate.candidateId);
      expect(candidateRestored.rid, descriptor.rid);
      expect(candidateRestored.displayName, 'Desk');
      expect(candidateRestored.marker, descriptor.marker);
      expect(candidateRestored.observations, hasLength(1));
      expect(candidateRestored.primarySource, NearbySource.aware);
      expect(candidateRestored.phase, NearbyPhase.linking);
      expect(candidateRestored.failure, NearbyFailure.timeout);
      expect(candidateRestored.lanReachable, isTrue);
      expect(candidateRestored.lanHost, '192.168.1.9');
      expect(candidateRestored.lanPort, 53317);
      expect(candidateRestored.lanNetworkGeneration, 3);
      final cleared = candidate.copyWith(displayName: null, failure: null, primarySource: null);
      expect(cleared.displayName, isNull);
      expect(cleared.failure, isNull);
      expect(cleared.primarySource, isNull);
      expect(candidate.displayName, 'Desk');

      final attempt = NearbyAttempt(
        attemptId: newNearbyId(Random(7)),
        candidateId: candidate.candidateId,
        rid: descriptor.rid,
        localRoles: kRoleSend | kRoleReceive,
        remoteRoles: kRoleReceive,
        localCapabilities: allCapsForTest,
        remoteCapabilities: kCapDirect | kCapAwareControl | kCapAwareData,
        peerFingerprint: fp,
        peerVerified: true,
        rememberedPeer: true,
        phase: NearbyPhase.binding,
        path: NearbyPath.direct,
        pathEpoch: 2,
        pathHandle: 'handle-2',
        leaseId: '9001',
        remoteHost: '10.0.0.5',
        remotePort: 53317,
        reversePort: 53318,
        managedStreamId: 77,
        failure: NearbyFailure.bindFailed,
        localRole: kRoleSend,
        pathOrder: const <NearbyPath>[NearbyPath.aware, NearbyPath.direct],
        triedPaths: const <NearbyPath>[NearbyPath.aware, NearbyPath.direct],
        pathFailures: const <NearbyPath, NearbyFailure>{NearbyPath.aware: NearbyFailure.timeout},
        bindingLocked: true,
        targetCommitted: true,
        controlTransportId: 'ctrl-1',
        lanReachable: true,
        lanHost: '10.0.0.9',
        lanPort: 53318,
        lanNetworkGeneration: 4,
        waitingForRelease: true,
        confirmDeadlineMs: 91000,
        pathDeadlineMs: 30000,
        releaseDeadlineMs: 5000,
      );
      final attemptRestored = NearbyAttempt.fromJson(attempt.toJson());
      expect(attemptRestored.attemptId, attempt.attemptId);
      expect(attemptRestored.peerFingerprint, fp);
      expect(attemptRestored.phase, NearbyPhase.binding);
      expect(attemptRestored.path, NearbyPath.direct);
      expect(attemptRestored.pathEpoch, 2);
      expect(attemptRestored.leaseId, '9001');
      expect(attemptRestored.pathOrder, <NearbyPath>[NearbyPath.aware, NearbyPath.direct]);
      expect(attemptRestored.pathFailures[NearbyPath.aware], NearbyFailure.timeout);
      expect(attemptRestored.bindingLocked, isTrue);
      expect(attemptRestored.targetCommitted, isTrue);
      expect(attemptRestored.controlTransportId, 'ctrl-1');
      expect(attemptRestored.lanReachable, isTrue);
      expect(attemptRestored.lanHost, '10.0.0.9');
      expect(attemptRestored.lanPort, 53318);
      expect(attemptRestored.lanNetworkGeneration, 4);
      expect(attemptRestored.waitingForRelease, isTrue);
      expect(attemptRestored.confirmDeadlineMs, 91000);
      expect(attemptRestored.pathDeadlineMs, 30000);
      expect(attemptRestored.releaseDeadlineMs, 5000);

      final target = NearbySessionTarget(
        attemptId: attempt.attemptId,
        rid: descriptor.rid,
        peerFingerprint: fp,
        path: NearbyPath.hotspot,
        localRole: kRoleSend,
        leaseId: '4242',
        remoteHost: '192.168.49.1',
        remotePort: 53317,
        reversePort: 53318,
        managedStreamId: 9,
        pathEpoch: 3,
        expiresAtMs: 999999,
      );
      final targetRestored = NearbySessionTarget.fromJson(target.toJson());
      expect(targetRestored.attemptId, attempt.attemptId);
      expect(targetRestored.path, NearbyPath.hotspot);
      expect(targetRestored.leaseId, '4242');
      expect(targetRestored.managedStreamId, 9);
      expect(targetRestored.expiresAtMs, 999999);

      final snapshot = NearbySnapshot(
        generation: 4,
        scanDeadlineMs: 15000,
        advertiseDeadlineMs: 120000,
        nowMs: 500,
        advertising: true,
        restrictedEntrance: true,
        advertisingRid: descriptor.rid,
        candidates: <NearbyCandidate>[candidate],
        attempt: attempt,
        target: target,
        lastFailure: NearbyFailure.networkUnavailable,
        releasePending: true,
        releaseUnconfirmed: true,
        pendingReleaseHandles: const <String>['h-1'],
      );
      final snapshotRestored = NearbySnapshot.fromJson(snapshot.toJson());
      expect(snapshotRestored.generation, 4);
      expect(snapshotRestored.scanDeadlineMs, 15000);
      expect(snapshotRestored.advertiseDeadlineMs, 120000);
      expect(snapshotRestored.nowMs, 500);
      expect(snapshotRestored.advertising, isTrue);
      expect(snapshotRestored.restrictedEntrance, isTrue);
      expect(snapshotRestored.advertisingRid, descriptor.rid);
      expect(snapshotRestored.candidates, hasLength(1));
      expect(snapshotRestored.attempt?.attemptId, attempt.attemptId);
      expect(snapshotRestored.target?.leaseId, '4242');
      expect(snapshotRestored.lastFailure, NearbyFailure.networkUnavailable);
      expect(snapshotRestored.releasePending, isTrue);
      expect(snapshotRestored.releaseUnconfirmed, isTrue);
      expect(snapshotRestored.pendingReleaseHandles, <String>['h-1']);

      final clearedSnapshot = snapshot.copyWith(
        scanDeadlineMs: null,
        advertiseDeadlineMs: null,
        advertisingRid: null,
        attempt: null,
        target: null,
        lastFailure: null,
      );
      expect(clearedSnapshot.scanDeadlineMs, isNull);
      expect(clearedSnapshot.advertiseDeadlineMs, isNull);
      expect(clearedSnapshot.advertisingRid, isNull);
      expect(clearedSnapshot.attempt, isNull);
      expect(clearedSnapshot.target, isNull);
      expect(clearedSnapshot.lastFailure, isNull);
      expect(clearedSnapshot.candidates, hasLength(1));

      const empty = NearbySnapshot.empty();
      expect(empty.generation, 0);
      expect(empty.candidates, isEmpty);
      expect(empty.attempt, isNull);
      expect(empty.target, isNull);
      expect(NearbySnapshot.fromJson(empty.toJson()).generation, 0);
    });
  });
}

const int allCapsForTest =
    kCapGattControl | kCapAwareControl | kCapAwareData | kCapDirect | kCapAppleP2p | kCapHostHotspot | kCapJoinHotspot | kCapManagedStream;
const String fp = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

void _markerViaJson(String rid) {
  NearbyDescriptor.fromJson(<String, dynamic>{'version': 1, 'roles': 1, 'capabilities': 0, 'rid': rid});
}
