import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

String _peerIdLargerThan(String localId, {int seedStart = 700}) {
  for (var seed = seedStart; seed < seedStart + 10000; seed++) {
    final candidate = newNearbyId(Random(seed));
    if (candidate != localId && compareNearbyAttemptIds(localId, candidate) < 0) return candidate;
  }
  throw StateError('no larger id found');
}

String _peerIdSmallerThan(String localId, {int seedStart = 800}) {
  for (var seed = seedStart; seed < seedStart + 10000; seed++) {
    final candidate = newNearbyId(Random(seed));
    if (candidate != localId && compareNearbyAttemptIds(localId, candidate) > 0) return candidate;
  }
  throw StateError('no smaller id found');
}

void main() {
  group('F01 entrance restriction', () {
    test('R3 direct-only selection emits Begin before ConnectControl and snapshot is restricted', () {
      final coordinator = makeCoordinator(
        localRoles: allRoles,
        localCapabilities: kCapDirect,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(201),
      );
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 1, roles: allRoles, capabilities: kCapDirect),
        displayName: 'Direct Peer',
      );
      final effects = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      expect(effects, hasLength(2));
      expect(effects[0], isA<BeginEntranceRestrictionEffect>());
      expect((effects[0] as BeginEntranceRestrictionEffect).reason, 'selectDirectControl');
      final connect = effects[1] as ConnectControlEffect;
      expect(connect.transports, <NearbyControlTransport>[NearbyControlTransport.directTcp]);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.controlConnecting);
    });

    test('advertising with temporary-network capability begins and stops restriction', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapDirect,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(202),
      );
      final started = coordinator.apply(const AdvertisingRequestedEvent(durationMs: 1000), 0);
      expect(started, hasLength(2));
      expect((started[0] as BeginEntranceRestrictionEffect).reason, 'advertising');
      expect(started[1], isA<StartAdvertisingEffect>());
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      final stopped = coordinator.apply(const AdvertisingStoppedEvent(), 10);
      expect(stopped, hasLength(2));
      expect(stopped[0], isA<StopAdvertisingEffect>());
      expect((stopped[1] as EndEntranceRestrictionEffect).reason, 'advertisingStopped');
      expect(coordinator.snapshot.restrictedEntrance, isFalse);

      // A fresh advertising request raises the restriction again before StartAdvertising.
      final restarted = coordinator.apply(const AdvertisingRequestedEvent(durationMs: 1000), 20);
      expect(restarted.first, isA<BeginEntranceRestrictionEffect>());
      expect(restarted.last, isA<StartAdvertisingEffect>());
    });

    test('non-LAN OpenPath without directTcp control begins restriction before OpenPath', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapHostHotspot,
        availablePaths: const <NearbyPath>{NearbyPath.hotspot},
        random: Random(203),
      );
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(
          seed: 2,
          roles: allRoles,
          capabilities: kCapGattControl | kCapJoinHotspot,
        ),
        displayName: 'Joiner',
      );
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final connect = singleEffect<ConnectControlEffect>(select);
      expect(connect.transports, <NearbyControlTransport>[NearbyControlTransport.bleGatt]);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
      final verify = verifySender(coordinator, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.hotspot);

      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.hotspot), 130);
      final beginIndex = accepted.indexWhere((effect) => effect is BeginEntranceRestrictionEffect);
      final openIndex = accepted.indexWhere((effect) => effect is OpenPathEffect);
      expect(beginIndex, greaterThanOrEqualTo(0));
      expect(openIndex, greaterThan(beginIndex));
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });

    test('EntranceRestrictionFailed terminates the active attempt and revokes advertising; retry can Begin again', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(204),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 5000), 0);
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final oldAttemptId = coordinator.snapshot.attempt!.attemptId;
      final failed = coordinator.apply(const EntranceRestrictionFailedEvent(failure: NearbyFailure.permissionDenied), 150);
      expect(singleEffect<AttemptFailedEffect>(failed).failure, NearbyFailure.permissionDenied);
      expect(singleEffect<StopAdvertisingEffect>(failed).reason, 'entranceRestrictionFailed');
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.attempt!.attemptId, oldAttemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);

      // A new attempt may retry and emits Begin again.
      observeCandidate(coordinator, generation: 1, nowMs: 160, displayName: 'Peer');
      final retry = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 200);
      expect(retry.first, isA<BeginEntranceRestrictionEffect>());
      expect(retry.whereType<ConnectControlEffect>(), hasLength(1));
      expect(coordinator.snapshot.attempt!.attemptId, isNot(oldAttemptId));
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });
  });

  group('F08 absolute timeouts', () {
    test('R1 local confirmation does not clear the confirm deadline; peer silence times out and releases', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(206),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 1000);
      final confirm = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 1010);
      expect(controlEffects(confirm, NearbyControlType.confirm), hasLength(1));
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.tick(90999).whereType<AttemptFailedEffect>(), isEmpty);
      final effects = coordinator.apply(const TickEvent(), 91000);
      expect(controlEffects(effects, NearbyControlType.reject).single.failure, NearbyFailure.timeout);
      expect(singleEffect<AttemptFailedEffect>(effects).failure, NearbyFailure.timeout);
      expect(singleEffect<EndEntranceRestrictionEffect>(effects), isNotNull);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.timeout);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });

    test('R2 Propose timeout fails over to the next path, or fails terminally when no path remains', () {
      final twoPaths = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(207),
      );
      startSearch(twoPaths, 0);
      observeCandidate(twoPaths, generation: 1, nowMs: 10, displayName: 'Peer');
      twoPaths.apply(SelectCandidateEvent(candidateId: twoPaths.snapshot.candidates.single.candidateId), 100);
      final verify = verifySender(twoPaths, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);
      final afterTimeout = twoPaths.tick(112 + kNearbyLinkTimeoutMs);
      expect(controlEffects(afterTimeout, NearbyControlType.abort).single.failure, NearbyFailure.timeout);
      expect(controlEffects(afterTimeout, NearbyControlType.propose).single.path, NearbyPath.direct);
      expect(twoPaths.snapshot.attempt!.failure, isNull);
      expect(twoPaths.snapshot.attempt!.path, NearbyPath.direct);
      expect(twoPaths.snapshot.attempt!.pathEpoch, 1);
      final finalTimeout = twoPaths.tick(112 + kNearbyLinkTimeoutMs + kNearbyLinkTimeoutMs);
      expect(singleEffect<AttemptFailedEffect>(finalTimeout).failure, NearbyFailure.timeout);
      expect(twoPaths.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(twoPaths.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(twoPaths.snapshot.target, isNull);
      expect(twoPaths.snapshot.lastFailure, NearbyFailure.timeout);

      final onePath = makeCoordinator(availablePaths: const <NearbyPath>{NearbyPath.aware}, random: Random(208));
      startSearch(onePath, 0);
      observeCandidate(onePath, generation: 1, nowMs: 10, displayName: 'Peer');
      onePath.apply(SelectCandidateEvent(candidateId: onePath.snapshot.candidates.single.candidateId), 100);
      verifySender(onePath, nowMs: 110);
      final effects = onePath.tick(600000);
      expect(singleEffect<AttemptFailedEffect>(effects).failure, NearbyFailure.timeout);
      expect(onePath.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(onePath.snapshot.target, isNull);
      expect(onePath.snapshot.restrictedEntrance, isFalse);
    });

    test('R7 missing local release receipt times out the attempt, keeps restriction and blocks new non-LAN attempts', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(209),
      );
      final attemptId = newNearbyId(Random(210));
      startIncomingAttempt(coordinator, nowMs: 0, attemptId: attemptId);
      verifyReceiver(coordinator, nowMs: 10, attemptId: attemptId);
      final proposed = coordinator.apply(PathProposedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware), 30);
      expect(proposed.whereType<SendControlEffect>().single.type, NearbyControlType.accept);
      final handle = singleEffect<OpenPathEffect>(proposed).pathHandle;
      final failed = coordinator.apply(
        LinkFailedEvent(attemptId: attemptId, pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        40,
      );
      expect(controlEffects(failed, NearbyControlType.abort).single.failure, NearbyFailure.timeout);
      expect(singleEffect<ReleasePathEffect>(failed).pathHandle, handle);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);

      final expired = coordinator.tick(600000);
      expect(singleEffect<AttemptFailedEffect>(expired).failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.timeout);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
      expect(coordinator.snapshot.pendingReleaseHandles, contains(handle));

      // Fresh observation in a new search generation; non-LAN attempt is blocked.
      final refresh = coordinator.apply(SearchRequestedEvent(), 600050);
      expect(refresh.whereType<StartScanEffect>(), hasLength(1));
      observeCandidate(coordinator, generation: 1, nowMs: 600060, displayName: 'Peer');
      final blocked = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 600100);
      expect(singleEffect<AttemptFailedEffect>(blocked).failure, NearbyFailure.busy);
      expect(blocked.whereType<ConnectControlEffect>(), isEmpty);
      expect(blocked.whereType<OpenPathEffect>(), isEmpty);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.target, isNull);

      // Late native confirmation clears the unconfirmed record and allows End.
      final released = coordinator.apply(PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0), 600200);
      expect(singleEffect<EndEntranceRestrictionEffect>(released).reason, 'pathReleased');
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.releaseUnconfirmed, isFalse);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);

      observeCandidate(coordinator, generation: 1, nowMs: 600210, displayName: 'Peer');
      final retried = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 600300);
      expect(retried.whereType<ConnectControlEffect>(), hasLength(1));
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });

    test('peer release confirmation missing also times out and keeps restriction until late Released clears it', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(211),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      final verify = verifySender(coordinator, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);
      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      coordinator.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      final released = coordinator.apply(PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0), 150);
      expect(controlEffects(released, NearbyControlType.released), hasLength(1));
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);
      final timedOut = coordinator.tick(150 + kNearbyReleaseTimeoutMs);
      expect(singleEffect<AttemptFailedEffect>(timedOut).failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
      final late = coordinator.apply(ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'), 6000);
      expect(singleEffect<EndEntranceRestrictionEffect>(late).reason, 'peerReleased');
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });

    test('LAN remains usable while an unconfirmed release blocks non-LAN attempts', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(238),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      coordinator.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      coordinator.tick(600000);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      coordinator.apply(const SearchRequestedEvent(), 600050);
      final lanCandidate = observeCandidate(
        coordinator,
        generation: 2,
        nowMs: 600060,
        descriptor: descriptorWith(seed: 3, roles: allRoles, capabilities: kCapGattControl | kCapDirect),
        displayName: 'Lan Peer',
      );
      coordinator.apply(
        LanReachabilityEvent(
          candidateId: lanCandidate.candidateId,
          reachable: true,
          host: '192.168.1.77',
          port: 53317,
          networkGeneration: 1,
        ),
        600070,
      );
      final select = coordinator.apply(SelectCandidateEvent(candidateId: lanCandidate.candidateId), 600100);
      final connect = singleEffect<ConnectControlEffect>(select);
      expect(connect.transports, <NearbyControlTransport>[NearbyControlTransport.bleGatt]);
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.lan]);
      final verify = verifySender(coordinator, nowMs: 600110);
      final commit = singleEffect<CommitTargetEffect>(verify);
      expect(commit.target.path, NearbyPath.lan);
      expect(commit.target.remoteHost, '192.168.1.77');
      expect(commit.target.remotePort, 53317);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
    });
  });

  group('F10 visible window gating', () {
    test('R4 queued Hello after visibility expiry is rejected and never enters controlConnecting', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(212),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 100), 0);
      final rid = coordinator.snapshot.advertisingRid!;
      coordinator.tick(101);
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.advertisingRid, isNull);
      final effects = coordinator.apply(
        IncomingAttemptEvent(
          attemptId: newNearbyId(Random(213)),
          rid: rid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'late-in',
        ),
        102,
      );
      expect(coordinator.snapshot.attempt, isNull);
      expect(singleEffect<RejectIncomingAttemptEffect>(effects).reason, NearbyFailure.busy);
    });

    test('wrong rid and send-only roles are rejected without registering an attempt', () {
      final wrongRid = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(214),
      );
      wrongRid.apply(const AdvertisingRequestedEvent(durationMs: 1000), 0);
      final rid = wrongRid.snapshot.advertisingRid!;
      wrongRid.apply(
        IncomingAttemptEvent(
          attemptId: newNearbyId(Random(215)),
          rid: descriptorWith(seed: 9).rid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
        ),
        10,
      );
      expect(wrongRid.snapshot.attempt, isNull);
      expect(wrongRid.snapshot.advertisingRid, rid);

      final sendOnly = makeCoordinator(
        localRoles: kRoleSend,
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(216),
      );
      sendOnly.apply(const AdvertisingRequestedEvent(durationMs: 1000), 0);
      final sendRid = sendOnly.snapshot.advertisingRid!;
      final effects = sendOnly.apply(
        IncomingAttemptEvent(
          attemptId: newNearbyId(Random(217)),
          rid: sendRid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
        ),
        10,
      );
      expect(sendOnly.snapshot.attempt, isNull);
      expect(singleEffect<RejectIncomingAttemptEffect>(effects).reason, NearbyFailure.unsupported);
    });

    test('advertising expiry and foreground pause preserve a committed target', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(218),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 5000), 0);
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      expect(coordinator.snapshot.target, isNotNull);
      final expiry = coordinator.tick(5000);
      expect(expiry.whereType<StopAdvertisingEffect>(), hasLength(1));
      expect(coordinator.snapshot.target!.attemptId, result.attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);

      final background = coordinator.apply(const ForegroundChangedEvent(foreground: false), 6000);
      expect(background.whereType<AttemptFailedEffect>(), isEmpty);
      expect(background.whereType<ReleasePathEffect>(), isEmpty);
      expect(coordinator.snapshot.target!.attemptId, result.attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);

      // Rotation while an active target exists also does not disturb it.
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 10000), 7000);
      expect(coordinator.snapshot.target!.attemptId, result.attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
    });
  });

  group('F11 committed control independence', () {
    test('R6 control disconnect after bind success preserves target and ready phase', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(219),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      final target = coordinator.snapshot.target!;
      final disconnected = coordinator.apply(
        ControlDisconnectedEvent(attemptId: result.attemptId, transportId: 'ctrl-1', failure: NearbyFailure.networkUnavailable),
        300,
      );
      expect(disconnected, isEmpty);
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(coordinator.snapshot.attempt!.targetCommitted, isTrue);
      expect(coordinator.snapshot.attempt!.pathHandle, result.openedHandles.single);
      expect(coordinator.snapshot.lastFailure, isNull);
    });

    test('pre-bind control disconnect still fails and releases the path', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(220),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110, transportId: 'own-ctrl');
      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      final failed = coordinator.apply(
        ControlDisconnectedEvent(attemptId: attemptId, transportId: 'own-ctrl', failure: NearbyFailure.networkUnavailable),
        140,
      );
      expect(singleEffect<AttemptFailedEffect>(failed).failure, NearbyFailure.networkUnavailable);
      expect(singleEffect<ReleasePathEffect>(failed).pathHandle, handle);
      expect(coordinator.snapshot.target, isNull);
    });
  });

  group('F12 LAN endpoint and notification', () {
    test('R5 GATT control + LAN data succeeds on both sides with empty inbound candidate id', () {
      final sender = makeCoordinator(
        localRoles: allRoles,
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.lan},
        random: Random(221),
      );
      startSearch(sender, 0);
      final senderCandidate = observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 1, roles: allRoles, capabilities: kCapGattControl),
        displayName: 'Receiver',
      );
      final senderSelect = sender.apply(SelectCandidateEvent(candidateId: senderCandidate.candidateId), 100);
      final senderAttemptId = singleEffect<ConnectControlEffect>(senderSelect).attemptId;
      sender.apply(
        LanReachabilityEvent(
          attemptId: senderAttemptId,
          candidateId: senderCandidate.candidateId,
          peerFingerprint: fpPeer,
          reachable: true,
          host: '192.168.1.20',
          port: 53317,
          networkGeneration: 1,
        ),
        110,
      );
      expect(sender.snapshot.attempt!.lanReachable, isTrue);
      expect(sender.snapshot.attempt!.lanHost, '192.168.1.20');
      expect(sender.snapshot.attempt!.lanPort, 53317);
      final senderVerify = verifySender(sender, nowMs: 120);
      expect(senderVerify.whereType<OpenPathEffect>(), isEmpty);
      expect(senderVerify.whereType<BeginBindEffect>(), isEmpty);
      expect(controlEffects(senderVerify, NearbyControlType.propose), isEmpty);
      final senderCommit = singleEffect<CommitTargetEffect>(senderVerify);
      expect(senderCommit.target.path, NearbyPath.lan);
      expect(senderCommit.target.localRole, kRoleSend);
      expect(senderCommit.target.leaseId, '');
      expect(senderCommit.target.remoteHost, '192.168.1.20');
      expect(senderCommit.target.remotePort, 53317);
      final senderReady = controlEffects(senderVerify, NearbyControlType.ready).single;
      expect(senderReady.path, NearbyPath.lan);
      expect(senderReady.pathEpoch, 0);

      final receiver = makeCoordinator(
        localRoles: allRoles,
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.lan},
        random: Random(222),
      );
      final inboundId = newNearbyId(Random(223));
      startIncomingAttempt(
        receiver,
        nowMs: 0,
        attemptId: inboundId,
        descriptor: descriptorWith(seed: 2, roles: allRoles, capabilities: kCapGattControl),
      );
      final receiverVerify = verifyReceiver(receiver, nowMs: 10, attemptId: inboundId);
      expect(receiverVerify.whereType<AttemptFailedEffect>(), isEmpty);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.linking);
      // Inbound candidateId is empty; matching falls back to peer fingerprint.
      receiver.apply(
        const LanReachabilityEvent(
          candidateId: '',
          peerFingerprint: fpPeer,
          reachable: true,
          host: '192.168.1.20',
          port: 53317,
          networkGeneration: 1,
        ),
        20,
      );
      expect(receiver.snapshot.attempt!.lanReachable, isTrue);
      expect(receiver.snapshot.attempt!.lanHost, '192.168.1.20');
      final ready = receiver.apply(
        PathReadyEvent(
          attemptId: inboundId,
          pathEpoch: 0,
          path: NearbyPath.lan,
          port: 53317,
          reversePort: 53317,
          address: '192.168.1.20',
        ),
        30,
      );
      final receiverCommit = singleEffect<CommitTargetEffect>(ready);
      expect(receiverCommit.target.attemptId, inboundId);
      expect(receiverCommit.target.path, NearbyPath.lan);
      expect(receiverCommit.target.localRole, kRoleReceive);
      expect(receiverCommit.target.leaseId, '');
      expect(receiverCommit.target.remoteHost, isNull);
      expect(receiverCommit.target.remotePort, isNull);
      expect(receiverCommit.target.pathEpoch, 0);
      final handoffAck = controlEffects(ready, NearbyControlType.ready).single;
      expect(handoffAck.path, NearbyPath.lan);
      expect(handoffAck.reason, 'lanHandoff');
      expect(singleEffect<CloseControlEffect>(ready).attemptId, inboundId);
      final handedOff = singleEffect<AttemptHandedOffEffect>(ready);
      expect(handedOff.attemptId, inboundId);
      expect(handedOff.target, receiverCommit.target);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(receiver.snapshot.attempt!.failure, isNull);
      expect(receiver.snapshot.lastFailure, isNull);
      expect(receiver.snapshot.attempt!.handoffCompleted, isTrue);
      expect(receiver.snapshot.attempt!.terminal, isTrue);
      expect(receiver.snapshot.attempt!.targetCommitted, isFalse);
      expect(receiver.snapshot.target, isNull);
      expect(receiver.hasActiveAttempt, isFalse);
      // A late control disconnect after handoff is ignored (not a failure).
      expect(receiver.apply(ControlDisconnectedEvent(attemptId: inboundId), 32), isEmpty);
      expect(receiver.snapshot.attempt!.failure, isNull);
      expect(receiver.snapshot.attempt!.handoffCompleted, isTrue);
      // Duplicate PathReady never emits a second CommitTarget.
      expect(
        receiver.apply(
          PathReadyEvent(attemptId: inboundId, pathEpoch: 0, path: NearbyPath.lan, port: 53317),
          31,
        ),
        isEmpty,
      );
    });

    test('network generation change invalidates old LAN result and recomputes path order', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(224),
      );
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      coordinator.apply(
        LanReachabilityEvent(
          attemptId: attemptId,
          peerFingerprint: fpPeer,
          reachable: true,
          host: '10.0.0.2',
          port: 53317,
          networkGeneration: 1,
        ),
        110,
      );
      expect(coordinator.snapshot.attempt!.pathOrder.first, NearbyPath.lan);
      expect(coordinator.snapshot.attempt!.lanHost, '10.0.0.2');
      coordinator.apply(
        LanReachabilityEvent(
          attemptId: attemptId,
          peerFingerprint: fpPeer,
          reachable: true,
          host: '10.0.0.3',
          port: 53319,
          networkGeneration: 2,
        ),
        120,
      );
      expect(coordinator.snapshot.attempt!.pathOrder.first, NearbyPath.lan);
      expect(coordinator.snapshot.attempt!.lanHost, '10.0.0.3');
      expect(coordinator.snapshot.attempt!.lanNetworkGeneration, 2);
      final verify = verifySender(coordinator, nowMs: 130);
      final commit = singleEffect<CommitTargetEffect>(verify);
      expect(commit.target.path, NearbyPath.lan);
      expect(commit.target.remoteHost, '10.0.0.3');
      expect(commit.target.remotePort, 53319);

      final invalidated = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(225),
      );
      startSearch(invalidated, 0);
      final candidate2 = observeCandidate(invalidated, generation: 1, nowMs: 10, displayName: 'Peer');
      final select2 = invalidated.apply(SelectCandidateEvent(candidateId: candidate2.candidateId), 100);
      final attemptId2 = singleEffect<ConnectControlEffect>(select2).attemptId;
      invalidated.apply(
        LanReachabilityEvent(
          attemptId: attemptId2,
          reachable: true,
          host: '10.0.0.2',
          port: 53317,
          networkGeneration: 1,
        ),
        110,
      );
      expect(invalidated.snapshot.attempt!.lanReachable, isTrue);
      invalidated.apply(
        LanReachabilityEvent(
          attemptId: attemptId2,
          reachable: false,
          networkGeneration: 2,
        ),
        120,
      );
      expect(invalidated.snapshot.attempt!.lanReachable, isFalse);
      expect(invalidated.snapshot.attempt!.lanHost, isNull);
      expect(invalidated.snapshot.attempt!.lanPort, isNull);
      expect(invalidated.snapshot.attempt!.pathOrder, isNot(contains(NearbyPath.lan)));
      final verify2 = verifySender(invalidated, nowMs: 130);
      expect(controlEffects(verify2, NearbyControlType.propose).single.path, NearbyPath.aware);
      expect(verify2.whereType<CommitTargetEffect>(), isEmpty);
    });

    test('a new attempt does not reuse the previous attempt reachable flag or endpoint', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(226),
      );
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      coordinator.apply(
        LanReachabilityEvent(
          candidateId: candidate.candidateId,
          reachable: true,
          host: '10.0.0.9',
          port: 53317,
          networkGeneration: 1,
        ),
        20,
      );
      expect(coordinator.snapshot.candidates.single.lanReachable, isTrue);
      final firstSelect = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final firstAttemptId = singleEffect<ConnectControlEffect>(firstSelect).attemptId;
      expect(coordinator.snapshot.attempt!.lanReachable, isTrue);
      expect(coordinator.snapshot.attempt!.lanHost, '10.0.0.9');
      coordinator.apply(CancelAttemptEvent(attemptId: firstAttemptId), 110);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.candidates.single.lanReachable, isFalse);

      final secondSelect = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 200);
      singleEffect<ConnectControlEffect>(secondSelect);
      expect(coordinator.snapshot.attempt!.lanReachable, isFalse);
      expect(coordinator.snapshot.attempt!.lanHost, isNull);
      expect(coordinator.snapshot.attempt!.pathOrder, isNot(contains(NearbyPath.lan)));
      final verify = verifySender(coordinator, nowMs: 210);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);
    });
  });

  group('F14 release synchronization', () {
    test('peer Released delayed by 3 s still advances to Direct exactly once with one lease', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(227),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      final verify = verifySender(coordinator, nowMs: 110);
      final proposeAware = controlEffects(verify, NearbyControlType.propose).single;
      expect(proposeAware.path, NearbyPath.aware);
      final accepted = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      final allEffects = <NearbyEffect>[...verify, ...accepted];
      allEffects.addAll(
        coordinator.apply(
          LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
          140,
        ),
      );
      final localReleased = coordinator.apply(PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0), 150);
      allEffects.addAll(localReleased);
      expect(localReleased, hasLength(1));
      expect(controlEffects(localReleased, NearbyControlType.released), hasLength(1));
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);
      expect(controlEffects(allEffects, NearbyControlType.propose), hasLength(1));

      final peerReleased = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        3150,
      );
      allEffects.addAll(peerReleased);
      expect(peerReleased, hasLength(1));
      final proposeDirect = peerReleased.single as SendControlEffect;
      expect(proposeDirect.type, NearbyControlType.propose);
      expect(proposeDirect.path, NearbyPath.direct);
      expect(proposeDirect.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isFalse);
      expect(coordinator.snapshot.releasePending, isFalse);

      final directAccept = coordinator.apply(const PathAcceptedEvent(pathEpoch: 1, path: NearbyPath.direct), 3160);
      allEffects.addAll(directAccept);
      final directHandle = singleEffect<OpenPathEffect>(directAccept).pathHandle;
      allEffects.addAll(
        coordinator.apply(
          LinkReadyEvent(
            pathHandle: directHandle,
            path: NearbyPath.direct,
            pathEpoch: 1,
            leaseId: 'L-direct',
            remoteHost: '10.0.0.3',
            remotePort: 53317,
            reversePort: 53318,
          ),
          3170,
        ),
      );
      allEffects.addAll(
        coordinator.apply(
          PathReadyEvent(pathEpoch: 1, path: NearbyPath.direct, port: 53317, reversePort: 53318, address: '10.0.0.3'),
          3171,
        ),
      );
      allEffects.addAll(
        coordinator.apply(PathGrantedEvent(pathEpoch: 1, ticket: testTicket(31), expiresInMs: 60000), 3180),
      );
      final commit = coordinator.apply(
        BindSucceededEvent(
          attemptId: attemptId,
          pathEpoch: 1,
          leaseId: 'L-direct',
          remoteHost: '10.0.0.3',
          remotePort: 53317,
        ),
        3190,
      );
      allEffects.addAll(commit);
      expect(commit.whereType<CommitTargetEffect>(), hasLength(1));
      expect(coordinator.snapshot.target!.path, NearbyPath.direct);
      expect(coordinator.snapshot.target!.leaseId, 'L-direct');
      expect(coordinator.snapshot.target!.pathEpoch, 1);
      expect(
        allEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose).map((effect) => effect.path).toList(),
        <NearbyPath>[NearbyPath.aware, NearbyPath.direct],
      );
      expect(allEffects.whereType<CommitTargetEffect>(), hasLength(1));
    });

    test('peer Released arriving before local release is recorded and advances once after PathReleased', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(228),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110);
      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      coordinator.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      final earlyPeer = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        150,
      );
      expect(earlyPeer, isEmpty);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);
      expect(controlEffects(earlyPeer, NearbyControlType.propose), isEmpty);

      final localReleased = coordinator.apply(PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0), 151);
      expect(localReleased, hasLength(2));
      expect((localReleased[0] as SendControlEffect).type, NearbyControlType.released);
      final propose = localReleased[1] as SendControlEffect;
      expect(propose.type, NearbyControlType.propose);
      expect(propose.path, NearbyPath.direct);
      expect(propose.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isFalse);
      expect(coordinator.snapshot.releasePending, isFalse);
    });
  });

  group('F09 simultaneous selection arbitration', () {
    test('third-party incoming attempt is rejected busy without disturbing the active attempt', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(229),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0);
      final rid = coordinator.snapshot.advertisingRid!;
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final ownId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110, transportId: 'own-ctrl');
      final incomingId = newNearbyId(Random(230));
      final effects = coordinator.apply(
        IncomingAttemptEvent(
          attemptId: incomingId,
          rid: rid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'third-ctrl',
          peerFingerprint: fpThird,
        ),
        200,
      );
      final reject = singleEffect<RejectIncomingAttemptEffect>(effects);
      expect(reject.remoteAttemptId, incomingId);
      expect(reject.reason, NearbyFailure.busy);
      expect(coordinator.snapshot.attempt!.attemptId, ownId);
      expect(coordinator.snapshot.attempt!.localRole, kRoleSend);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(coordinator.snapshot.target, isNull);
    });

    test('same pair local smaller keeps local attempt and emits no RejectIncoming or close', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(231),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0);
      final rid = coordinator.snapshot.advertisingRid!;
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final ownId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110, transportId: 'own-ctrl');
      final peerId = _peerIdLargerThan(ownId);
      final incoming = coordinator.apply(
        IncomingAttemptEvent(
          attemptId: peerId,
          rid: rid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'peer-in',
          peerFingerprint: fpPeer,
        ),
        200,
      );
      expect(incoming, isEmpty);
      expect(coordinator.snapshot.attempt!.attemptId, ownId);
      expect(coordinator.snapshot.attempt!.localRole, kRoleSend);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      final observed = coordinator.apply(
        PeerAttemptObservedEvent(peerAttemptId: peerId, peerFingerprint: fpPeer, initiatedByPeer: true),
        210,
      );
      expect(observed.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(observed.whereType<CloseControlEffect>(), isEmpty);
      expect(observed.whereType<YieldToPeerEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.attemptId, ownId);
    });

    test('same pair peer smaller yields, releases only loser resources and adopts the winning attempt as receiver', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(232),
      );
      coordinator.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0);
      final advertisingRid = coordinator.snapshot.advertisingRid!;
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final ownId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110, transportId: 'own-ctrl');
      final accepted = coordinator.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final oldHandle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      final peerId = _peerIdSmallerThan(ownId);
      final effects = coordinator.apply(
        IncomingAttemptEvent(
          attemptId: peerId,
          rid: advertisingRid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'winning-in',
          peerFingerprint: fpPeer,
        ),
        200,
      );
      expect(effects.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(effects.whereType<AttemptFailedEffect>(), isEmpty);
      expect(controlEffects(effects, NearbyControlType.abort).single.failure, NearbyFailure.busy);
      final release = singleEffect<ReleasePathEffect>(effects);
      expect(release.pathHandle, oldHandle);
      expect(release.reason, 'yielded');
      final close = singleEffect<CloseControlEffect>(effects);
      expect(close.attemptId, ownId);
      expect(close.transportId, 'own-ctrl');
      expect(close.transportId, isNot('winning-in'));
      final yield = singleEffect<YieldToPeerEffect>(effects);
      expect(yield.attemptId, ownId);
      expect(yield.winningAttemptId, peerId);
      expect(yield.controlTransportId, 'winning-in');
      expect(yield.peerFingerprint, fpPeer);
      expect(yield.candidateId, candidate.candidateId);
      expect(yield.rid, advertisingRid);
      expect(yield.remoteRoles, allRoles);
      expect(yield.remoteCapabilities, allCaps);

      final adopted = coordinator.snapshot.attempt!;
      expect(adopted.attemptId, peerId);
      expect(adopted.candidateId, candidate.candidateId);
      expect(adopted.localRole, kRoleReceive);
      expect(adopted.localRoles, allRoles);
      expect(adopted.remoteRoles, allRoles);
      expect(adopted.peerFingerprint, fpPeer);
      expect(adopted.phase, NearbyPhase.linking);
      expect(adopted.failure, isNull);
      expect(adopted.targetCommitted, isFalse);
      expect(adopted.pathHandle, isNull);
      expect(adopted.controlTransportId, 'winning-in');
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.lastFailure, isNull);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);

      // Duplicate observation/arrival for the resolved peer attempt is ignored.
      expect(
        coordinator.apply(
          PeerAttemptObservedEvent(peerAttemptId: peerId, peerFingerprint: fpPeer, initiatedByPeer: true),
          210,
        ),
        isEmpty,
      );
    });

    test('R8 dual coordinators interleaved simultaneous selection converges on one attempt id, one send and one receive', () {
      const fpA = fpPeer;
      const fpB = fpPeerB;
      final a = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        rememberedFingerprints: const <String>{fpB},
        random: Random(233),
      );
      final b = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        rememberedFingerprints: const <String>{fpA},
        random: Random(234),
      );
      final aEffects = <NearbyEffect>[];
      final bEffects = <NearbyEffect>[];
      aEffects.addAll(a.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0));
      bEffects.addAll(b.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0));
      a.apply(const SearchRequestedEvent(), 0);
      b.apply(const SearchRequestedEvent(), 0);
      observeCandidate(a, generation: 1, nowMs: 10, sourceHandle: 'ble-a', descriptor: descriptorWith(seed: 8), displayName: 'B');
      observeCandidate(b, generation: 1, nowMs: 10, sourceHandle: 'ble-b', descriptor: descriptorWith(seed: 7), displayName: 'A');
      final selectA = a.apply(SelectCandidateEvent(candidateId: a.snapshot.candidates.single.candidateId), 100);
      final selectB = b.apply(SelectCandidateEvent(candidateId: b.snapshot.candidates.single.candidateId), 100);
      aEffects.addAll(selectA);
      bEffects.addAll(selectB);
      final idA = singleEffect<ConnectControlEffect>(selectA).attemptId;
      final idB = singleEffect<ConnectControlEffect>(selectB).attemptId;
      expect(idA, isNot(idB));

      aEffects.addAll(a.apply(const ControlConnectedEvent(peerFingerprint: fpB, transportId: 'ctrl-out-a'), 110));
      bEffects.addAll(b.apply(const ControlConnectedEvent(peerFingerprint: fpA, transportId: 'ctrl-out-b'), 110));
      expect(a.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(b.snapshot.attempt!.phase, NearbyPhase.linking);

      final ridA = a.snapshot.advertisingRid!;
      final ridB = b.snapshot.advertisingRid!;
      final incomingOnA = a.apply(
        IncomingAttemptEvent(
          attemptId: idB,
          rid: ridA,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'in-on-a',
        ),
        120,
      );
      final incomingOnB = b.apply(
        IncomingAttemptEvent(
          attemptId: idA,
          rid: ridB,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'in-on-b',
        ),
        120,
      );
      aEffects.addAll(incomingOnA);
      bEffects.addAll(incomingOnB);
      expect(incomingOnA.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(incomingOnB.whereType<RejectIncomingAttemptEffect>(), isEmpty);

      final observedOnA = a.apply(
        PeerAttemptObservedEvent(peerAttemptId: idB, peerFingerprint: fpB, initiatedByPeer: true),
        121,
      );
      final observedOnB = b.apply(
        PeerAttemptObservedEvent(peerAttemptId: idA, peerFingerprint: fpA, initiatedByPeer: true),
        121,
      );
      aEffects.addAll(observedOnA);
      bEffects.addAll(observedOnB);
      expect(observedOnA.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(observedOnB.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(aEffects.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(bEffects.whereType<RejectIncomingAttemptEffect>(), isEmpty);

      final aWins = compareNearbyAttemptIds(idA, idB) < 0;
      final winningId = aWins ? idA : idB;
      final winner = aWins ? a : b;
      final loser = aWins ? b : a;
      final winnerEffects = aWins ? aEffects : bEffects;
      final loserEffects = aWins ? bEffects : aEffects;
      expect(a.snapshot.attempt!.attemptId, winningId);
      expect(b.snapshot.attempt!.attemptId, winningId);
      expect(winner.snapshot.attempt!.localRole, kRoleSend);
      expect(loser.snapshot.attempt!.localRole, kRoleReceive);
      final yield = singleEffect<YieldToPeerEffect>(loserEffects);
      expect(yield.winningAttemptId, winningId);
      expect(yield.controlTransportId, aWins ? 'in-on-b' : 'in-on-a');
      // The winning connection is never closed: only the loser's outgoing transport is closed.
      final closes = loserEffects.whereType<CloseControlEffect>().toList();
      expect(closes, hasLength(1));
      expect(closes.single.attemptId, aWins ? idB : idA);
      expect(closes.single.transportId, aWins ? 'ctrl-out-b' : 'ctrl-out-a');
      expect(closes.single.transportId, isNot(yield.controlTransportId));
      // Loser carried its local candidate/file selection into the adopted receiver attempt.
      expect(loser.snapshot.attempt!.candidateId, isNotEmpty);

      // Complete the handshake on the converged attempt.
      winnerEffects.addAll(winner.apply(PeerConfirmedEvent(attemptId: winningId), 130));
      loserEffects.addAll(loser.apply(PeerConfirmedEvent(attemptId: winningId), 130));
      final propose = singleEffect<SendControlEffect>(
        winnerEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose).toList(),
      );
      expect(propose.attemptId, winningId);
      expect(propose.path, NearbyPath.aware);
      expect(propose.pathEpoch, 0);
      expect(loserEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);

      final proposedOnLoser = loser.apply(
        PathProposedEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware),
        140,
      );
      loserEffects.addAll(proposedOnLoser);
      expect(proposedOnLoser.whereType<SendControlEffect>().first.type, NearbyControlType.accept);
      final openLoser = singleEffect<OpenPathEffect>(proposedOnLoser);
      final acceptedOnWinner = winner.apply(
        PathAcceptedEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware),
        141,
      );
      winnerEffects.addAll(acceptedOnWinner);
      final openWinner = singleEffect<OpenPathEffect>(acceptedOnWinner);
      expect(openWinner.pathHandle, openLoser.pathHandle);
      final handle = openWinner.pathHandle;

      winnerEffects.addAll(
        winner.apply(
          LinkReadyEvent(
            pathHandle: handle,
            path: NearbyPath.aware,
            pathEpoch: 0,
            leaseId: 'W-lease',
            remoteHost: '10.0.0.2',
            remotePort: 53317,
            reversePort: 53317,
          ),
          150,
        ),
      );
      loserEffects.addAll(
        loser.apply(
          LinkReadyEvent(
            pathHandle: handle,
            path: NearbyPath.aware,
            pathEpoch: 0,
            leaseId: 'L-lease',
            remoteHost: '10.0.0.1',
            remotePort: 53317,
            reversePort: 53317,
          ),
          151,
        ),
      );
      winnerEffects.addAll(
        winner.apply(
          PathReadyEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware, port: 53317, reversePort: 53317, address: '10.0.0.1'),
          152,
        ),
      );
      final loserReady = loser.apply(
        PathReadyEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware, port: 53317, reversePort: 53317, address: '10.0.0.2'),
        153,
      );
      loserEffects.addAll(loserReady);
      final grant = singleEffect<SendControlEffect>(
        loserEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.grant).toList(),
      );
      expect(grant.attemptId, winningId);
      expect(grant.path, NearbyPath.aware);
      final winnerGrant = winner.apply(
        PathGrantedEvent(attemptId: winningId, pathEpoch: 0, ticket: grant.ticket, expiresInMs: 60000),
        160,
      );
      winnerEffects.addAll(winnerGrant);
      expect(singleEffect<BeginBindEffect>(winnerGrant).attemptId, winningId);
      final winnerCommit = winner.apply(
        BindSucceededEvent(
          attemptId: winningId,
          pathEpoch: 0,
          leaseId: 'W-lease',
          remoteHost: '10.0.0.2',
          remotePort: 53317,
        ),
        170,
      );
      winnerEffects.addAll(winnerCommit);
      final loserCommit = loser.apply(
        BindSucceededEvent(
          attemptId: winningId,
          pathEpoch: 0,
          leaseId: 'L-lease',
          remoteHost: '10.0.0.1',
          remotePort: 53317,
        ),
        170,
      );
      loserEffects.addAll(loserCommit);
      expect(winnerCommit.whereType<CommitTargetEffect>(), hasLength(1));
      expect(loserCommit.whereType<CommitTargetEffect>(), hasLength(1));
      expect(winner.snapshot.target!.attemptId, winningId);
      expect(loser.snapshot.target!.attemptId, winningId);
      expect(winner.snapshot.target!.localRole, kRoleSend);
      expect(loser.snapshot.target!.localRole, kRoleReceive);
      expect(winner.snapshot.attempt!.attemptId, winningId);
      expect(loser.snapshot.attempt!.attemptId, winningId);
      expect(
        aEffects.whereType<CommitTargetEffect>().where((effect) => effect.target.attemptId == winningId),
        hasLength(aWins ? 1 : 1),
      );
      expect(
        bEffects.whereType<CommitTargetEffect>().where((effect) => effect.target.attemptId == winningId),
        hasLength(1),
      );
      expect(
        aEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose),
        hasLength(aWins ? 1 : 0),
      );
      expect(
        bEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose),
        hasLength(aWins ? 0 : 1),
      );
    });
  });

  group('F03/F17 link failure classification and start failures', () {
    test('environment LinkFailed before bind is retryable and advances; protocolError terminates', () {
      final retry = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(235),
      );
      startSearch(retry, 0);
      observeCandidate(retry, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = retry.apply(SelectCandidateEvent(candidateId: retry.snapshot.candidates.single.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(retry, nowMs: 110);
      final accepted = retry.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      final failed = retry.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.permissionDenied),
        140,
      );
      expect(failed.whereType<AttemptFailedEffect>(), isEmpty);
      expect(controlEffects(failed, NearbyControlType.abort).single.failure, NearbyFailure.permissionDenied);
      expect(singleEffect<ReleasePathEffect>(failed).pathHandle, handle);
      expect(retry.snapshot.attempt!.failure, isNull);
      expect(retry.snapshot.attempt!.waitingForRelease, isTrue);
      retry.apply(PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0), 150);
      final advanced = retry.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'permissionDenied'),
        151,
      );
      expect(controlEffects(advanced, NearbyControlType.propose).single.path, NearbyPath.direct);
      expect(controlEffects(advanced, NearbyControlType.propose).single.pathEpoch, 1);
      expect(retry.snapshot.attempt!.failure, isNull);
      expect(retry.snapshot.attempt!.path, NearbyPath.direct);

      final terminal = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(236),
      );
      startSearch(terminal, 0);
      observeCandidate(terminal, generation: 1, nowMs: 10, displayName: 'Peer');
      terminal.apply(SelectCandidateEvent(candidateId: terminal.snapshot.candidates.single.candidateId), 100);
      verifySender(terminal, nowMs: 110);
      final accepted2 = terminal.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle2 = singleEffect<OpenPathEffect>(accepted2).pathHandle;
      final failed2 = terminal.apply(
        LinkFailedEvent(pathHandle: handle2, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.protocolError),
        140,
      );
      expect(singleEffect<AttemptFailedEffect>(failed2).failure, NearbyFailure.protocolError);
      expect(failed2.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
      expect(terminal.snapshot.attempt!.failure, NearbyFailure.protocolError);
      expect(terminal.snapshot.target, isNull);
    });

    test('scan and advertising start failures update state and failure reason', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(237),
      );
      coordinator.apply(const SearchRequestedEvent(), 0);
      expect(coordinator.snapshot.scanDeadlineMs, 15000);
      final scanFailed = coordinator.apply(
        const ScanStartFailedEvent(generation: 1, failure: NearbyFailure.permissionDenied),
        10,
      );
      expect(scanFailed, isEmpty);
      expect(coordinator.snapshot.scanDeadlineMs, isNull);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.permissionDenied);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ignored-after-scan-failure',
          descriptor: descriptorWith(seed: 1),
          displayName: 'Ignored',
        ),
        20,
      );
      expect(coordinator.snapshot.candidates, isEmpty);

      coordinator.apply(const SearchRequestedEvent(), 100);
      expect(coordinator.snapshot.scanDeadlineMs, 15100);
      coordinator.apply(const ScanStartFailedEvent(generation: 1, failure: NearbyFailure.timeout), 110);
      expect(coordinator.snapshot.scanDeadlineMs, 15100);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.permissionDenied);

      final ad = coordinator.apply(const AdvertisingRequestedEvent(durationMs: 5000), 200);
      expect(ad.first, isA<BeginEntranceRestrictionEffect>());
      expect(coordinator.snapshot.advertising, isTrue);
      final adFailed = coordinator.apply(const AdvertisingStartFailedEvent(failure: NearbyFailure.permissionDenied), 210);
      expect(singleEffect<EndEntranceRestrictionEffect>(adFailed).reason, 'advertisingStartFailed');
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.advertisingRid, isNull);
      expect(coordinator.snapshot.advertiseDeadlineMs, isNull);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });
  });
}
