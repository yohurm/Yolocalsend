import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('R2 Direct service-handle skip', () {
    test('skipping Direct before Propose records noServiceHandle and advances to hotspot without Abort', () {
      const caps = kCapGattControl | kCapDirect | kCapHostHotspot | kCapJoinHotspot;
      final coordinator = makeCoordinator(
        localCapabilities: caps,
        availablePaths: const <NearbyPath>{NearbyPath.direct, NearbyPath.hotspot},
        random: Random(501),
      );
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 2, roles: kRoleReceive, capabilities: caps),
        displayName: 'Peer',
      );
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100),
      ).attemptId;
      final verify = verifySender(coordinator, nowMs: 110);
      final direct = controlEffects(verify, NearbyControlType.propose).single;
      expect(direct.path, NearbyPath.direct);

      final skipped = coordinator.apply(
        PathSkippedEvent(
          attemptId: attemptId,
          pathEpoch: direct.pathEpoch,
          path: NearbyPath.direct,
          reason: 'noServiceHandle',
        ),
        120,
      );
      expect(controlEffects(skipped, NearbyControlType.abort), isEmpty);
      final next = controlEffects(skipped, NearbyControlType.propose).single;
      expect(next.path, NearbyPath.hotspot);
      expect(next.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathSkipReasons[NearbyPath.direct], 'noServiceHandle');
      expect(coordinator.snapshot.attempt!.pathFailures[NearbyPath.direct], isNull);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.hotspot);
    });

    test('skipping the only Direct path fails without a path Abort', () {
      const caps = kCapGattControl | kCapDirect;
      final coordinator = makeCoordinator(
        localCapabilities: caps,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(502),
      );
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 2, roles: kRoleReceive, capabilities: caps),
        displayName: 'Peer',
      );
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100),
      ).attemptId;
      verifySender(coordinator, nowMs: 110);
      final skipped = coordinator.apply(
        PathSkippedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.direct, reason: 'noServiceHandle'),
        120,
      );
      expect(controlEffects(skipped, NearbyControlType.abort), isEmpty);
      expect(singleEffect<AttemptFailedEffect>(skipped).failure, NearbyFailure.noSharedPath);
      expect(coordinator.snapshot.attempt!.pathSkipReasons[NearbyPath.direct], 'noServiceHandle');
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
    });
  });

  group('R4 LAN handoff cleanup', () {
    test('receiver LAN Ready emits ack, ends the attempt, ignores late control loss and frees the slot', () {
      final receiver = makeCoordinator(
        localRoles: allRoles,
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.lan},
        random: Random(511),
      );
      final inboundId = newNearbyId(Random(512));
      startIncomingAttempt(
        receiver,
        nowMs: 0,
        attemptId: inboundId,
        descriptor: descriptorWith(seed: 2, roles: allRoles, capabilities: kCapGattControl),
      );
      verifyReceiver(receiver, nowMs: 10, attemptId: inboundId);
      final ready = receiver.apply(
        PathReadyEvent(attemptId: inboundId, pathEpoch: 0, path: NearbyPath.lan, port: 53317, address: '192.168.1.20'),
        30,
      );
      expect(ready[0], isA<CommitTargetEffect>());
      expect(ready.whereType<SendControlEffect>().single.type, NearbyControlType.ready);
      expect(ready.whereType<SendControlEffect>().single.reason, 'lanHandoff');
      expect(ready.whereType<CloseControlEffect>(), hasLength(1));
      final handedOff = singleEffect<AttemptHandedOffEffect>(ready);
      expect(handedOff.target.path, NearbyPath.lan);
      expect(handedOff.target.leaseId, isEmpty);
      expect(receiver.snapshot.target, isNull);
      expect(receiver.hasActiveAttempt, isFalse);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(receiver.snapshot.attempt!.handoffCompleted, isTrue);
      expect(receiver.snapshot.attempt!.terminal, isTrue);
      expect(receiver.snapshot.attempt!.targetCommitted, isFalse);
      expect(receiver.snapshot.attempt!.failure, isNull);

      // Late control loss or duplicate completion never fails or resurrects it.
      expect(receiver.apply(ControlDisconnectedEvent(attemptId: inboundId), 31), isEmpty);
      expect(receiver.apply(SessionCompletedEvent(attemptId: inboundId), 32), isEmpty);
      expect(receiver.snapshot.attempt!.handoffCompleted, isTrue);
      expect(receiver.snapshot.lastFailure, isNull);

      // The slot is immediately selectable again for the next direction.
      startSearch(receiver, 40);
      final nextCandidate = observeCandidate(
        receiver,
        generation: 1,
        nowMs: 50,
        descriptor: descriptorWith(seed: 5, roles: kRoleReceive, capabilities: kCapGattControl),
        displayName: 'Next Peer',
      );
      final next = receiver.apply(SelectCandidateEvent(candidateId: nextCandidate.candidateId), 60);
      final connect = singleEffect<ConnectControlEffect>(next);
      expect(connect.attemptId, isNot(inboundId));
      expect(receiver.hasActiveAttempt, isTrue);
    });

    test('sender LAN session completion emits AttemptCompletedEffect and clears target for reselection', () {
      final sender = makeCoordinator(
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.lan},
        random: Random(513),
      );
      startSearch(sender, 0);
      final candidate = observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 3, roles: allRoles, capabilities: kCapGattControl),
        displayName: 'Receiver',
      );
      final attemptId = singleEffect<ConnectControlEffect>(
        sender.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      sender.apply(
        LanReachabilityEvent(
          attemptId: attemptId,
          candidateId: candidate.candidateId,
          peerFingerprint: fpPeer,
          reachable: true,
          host: '192.168.1.20',
          port: 53317,
          networkGeneration: 1,
        ),
        110,
      );
      final verify = verifySender(sender, nowMs: 120);
      final target = singleEffect<CommitTargetEffect>(verify).target;
      expect(target.path, NearbyPath.lan);
      expect(target.leaseId, isEmpty);
      final completed = sender.apply(SessionCompletedEvent(attemptId: attemptId), 200);
      expect(completed.whereType<ReleasePathEffect>(), isEmpty, reason: 'empty LAN lease needs no release');
      final done = singleEffect<AttemptCompletedEffect>(completed);
      expect(done.reason, 'sessionCompleted');
      expect(done.target, target);
      expect(sender.snapshot.target, isNull);
      expect(sender.hasActiveAttempt, isFalse);
      expect(sender.snapshot.attempt!.terminal, isTrue);

      sender.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-2',
          descriptor: descriptorWith(seed: 4, roles: allRoles, capabilities: kCapGattControl),
          displayName: 'Receiver 2',
          rssi: -45,
        ),
        300,
      );
      final second = sender.snapshot.candidates.firstWhere(
        (candidate) => candidate.displayName == 'Receiver 2',
      );
      final selectAgain = sender.apply(SelectCandidateEvent(candidateId: second.candidateId), 310);
      expect(singleEffect<ConnectControlEffect>(selectAgain).attemptId, isNot(attemptId));
    });
  });

  group('R5 segmented budgets', () {
    test('late confirmation still gets a fresh link budget and the full 80 s hotspot window', () {
      const caps = kCapGattControl | kCapHostHotspot | kCapJoinHotspot;
      final sender = makeCoordinator(
        localCapabilities: caps,
        availablePaths: const <NearbyPath>{NearbyPath.hotspot},
        random: Random(521),
      );
      startSearch(sender, 0);
      observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 7, roles: kRoleReceive, capabilities: caps),
        displayName: 'Receiver',
      );
      final attemptId = singleEffect<ConnectControlEffect>(
        sender.apply(SelectCandidateEvent(candidateId: sender.snapshot.candidates.single.candidateId), 100),
      ).attemptId;
      sender.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      expect(sender.snapshot.attempt!.confirmDeadlineMs, 110 + kNearbyUserConfirmTimeoutMs);
      sender.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 80000);
      final confirmed = sender.apply(PeerConfirmedEvent(attemptId: attemptId), 80001);
      final propose = controlEffects(confirmed, NearbyControlType.propose).single;
      expect(propose.path, NearbyPath.hotspot);
      expect(sender.snapshot.attempt!.linkDeadlineMs, 80001 + kNearbyLinkPhaseTimeoutMs);
      final accepted = sender.apply(
        PathAcceptedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.hotspot),
        80002,
      );
      final open = singleEffect<OpenPathEffect>(accepted);
      final expectedDeadline = 80001 + kNearbyHotspotReadyTimeoutMs;
      expect(open.deadlineMs, expectedDeadline);
      expect(sender.snapshot.attempt!.pathDeadlineMs, expectedDeadline);
      expect(open.deadlineMs, lessThanOrEqualTo(sender.snapshot.attempt!.linkDeadlineMs!));
      // The old fixed 150 s wall-clock cap from click must not cut the 80 s window.
      expect(sender.tick(150101).whereType<AttemptFailedEffect>(), isEmpty);
      expect(sender.tick(160000).whereType<AttemptFailedEffect>(), isEmpty);
      expect(sender.snapshot.attempt!.phase, NearbyPhase.linking);
    });

    test('stage and bind deadlines never exceed the remaining post-confirmation budget', () {
      const caps = kCapGattControl | kCapHostHotspot | kCapJoinHotspot;
      final sender = makeCoordinator(
        localCapabilities: caps,
        availablePaths: const <NearbyPath>{NearbyPath.hotspot},
        attemptTimeoutMs: 30000,
        random: Random(522),
      );
      startSearch(sender, 0);
      observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 7, roles: kRoleReceive, capabilities: caps),
        displayName: 'Receiver',
      );
      final attemptId = singleEffect<ConnectControlEffect>(
        sender.apply(SelectCandidateEvent(candidateId: sender.snapshot.candidates.single.candidateId), 100),
      ).attemptId;
      sender.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      sender.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 80000);
      sender.apply(PeerConfirmedEvent(attemptId: attemptId), 80001);
      final linkDeadline = 80001 + 30000;
      expect(sender.snapshot.attempt!.linkDeadlineMs, linkDeadline);
      final accepted = sender.apply(
        PathAcceptedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.hotspot),
        80002,
      );
      final open = singleEffect<OpenPathEffect>(accepted);
      expect(open.deadlineMs, linkDeadline);
      expect(sender.snapshot.attempt!.pathDeadlineMs, linkDeadline);
      expect(sender.tick(linkDeadline - 1).whereType<AttemptFailedEffect>(), isEmpty);
      final expired = sender.tick(linkDeadline);
      expect(singleEffect<AttemptFailedEffect>(expired).failure, NearbyFailure.timeout);
    });

    test('binding ticket expiry is capped by remaining link budget', () {
      const caps = kCapGattControl | kCapDirect;
      final sender = makeCoordinator(
        localCapabilities: caps,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        attemptTimeoutMs: 30000,
        random: Random(523),
      );
      startSearch(sender, 0);
      observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 8, roles: kRoleReceive, capabilities: caps),
        displayName: 'Receiver',
      );
      singleEffect<ConnectControlEffect>(
        sender.apply(SelectCandidateEvent(candidateId: sender.snapshot.candidates.single.candidateId), 100),
      );
      verifySender(sender, nowMs: 110); // both confirmed at t=112 => link deadline 30112
      final accepted = sender.apply(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.direct), 130);
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      expect(sender.apply(
        LinkReadyEvent(
          pathHandle: handle,
          path: NearbyPath.direct,
          pathEpoch: 0,
          leaseId: 'lease-1',
          remoteHost: '10.79.1.1',
          remotePort: 53317,
        ),
        140,
      ).whereType<SendControlEffect>().single.type, NearbyControlType.ready);
      sender.apply(
        const PathReadyEvent(pathEpoch: 0, path: NearbyPath.direct, port: 53317, address: '10.79.1.1'),
        150,
      );
      final granted = sender.apply(
        PathGrantedEvent(pathEpoch: 0, ticket: testTicket(81), expiresInMs: 60000),
        20000,
      );
      final bind = singleEffect<BeginBindEffect>(granted);
      expect(bind.expiresInMs, 30112 - 20000);
      expect(sender.snapshot.attempt!.linkDeadlineMs, 30112);
    });
  });
}
