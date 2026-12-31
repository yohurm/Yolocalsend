import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('cancellation lifecycle', () {
    test('cancel while verifying disables new tasks first and cleans control without target', () {
      final coordinator = makeCoordinator(random: Random(111));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final effects = coordinator.apply(CancelAttemptEvent(attemptId: attemptId), 120);
      expect(effects, hasLength(5));
      expect((effects[0] as BeginCancelEffect).attemptId, attemptId);
      final abort = effects[1] as SendControlEffect;
      expect(abort.type, NearbyControlType.abort);
      expect(abort.failure, NearbyFailure.cancelled);
      expect(effects[2], isA<CloseControlEffect>());
      expect((effects[3] as AttemptFailedEffect).failure, NearbyFailure.cancelled);
      expect(effects[4], isA<EndEntranceRestrictionEffect>());
      expect(effects.whereType<CancelTransferEffect>(), isEmpty);
      expect(effects.whereType<ReleasePathEffect>(), isEmpty);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.cancelled);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.cancelled);

      // Late events cannot revive the cancelled attempt.
      expect(coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 130), isEmpty);
      expect(coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 131), isEmpty);
      expect(coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 132), isEmpty);
      expect(coordinator.apply(BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '1'), 133), isEmpty);
      expect(coordinator.snapshot.target, isNull);
    });

    test('cancel in controlConnecting emits no control effects', () {
      final coordinator = makeCoordinator(random: Random(112));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      final effects = coordinator.apply(CancelAttemptEvent(attemptId: attemptId), 110);
      expect(effects, hasLength(3));
      expect(effects[0], isA<BeginCancelEffect>());
      expect((effects[1] as AttemptFailedEffect).failure, NearbyFailure.cancelled);
      expect(effects[2], isA<EndEntranceRestrictionEffect>());
      expect(effects.whereType<CloseControlEffect>(), isEmpty);
      expect(effects.whereType<SendControlEffect>(), isEmpty);
    });

    test('cancel after commit cancels inside the lease, releases the path and stays isolated until receipt', () {
      final coordinator = makeCoordinator(random: Random(113));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      final handle = result.openedHandles.single;
      final target = coordinator.snapshot.target!;

      final effects = coordinator.apply(CancelAttemptEvent(attemptId: result.attemptId), 200);
      expect(effects, hasLength(6));
      expect((effects[0] as BeginCancelEffect).attemptId, result.attemptId);
      final cancelTransfer = effects[1] as CancelTransferEffect;
      expect(cancelTransfer.target, target);
      expect(cancelTransfer.leaseId, '9001');
      expect(cancelTransfer.reason, 'cancelled');
      expect((effects[2] as SendControlEffect).type, NearbyControlType.abort);
      final release = effects[3] as ReleasePathEffect;
      expect(release.pathHandle, handle);
      expect(release.leaseId, '9001');
      expect(effects[4], isA<CloseControlEffect>());
      expect((effects[5] as AttemptFailedEffect).failure, NearbyFailure.cancelled);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.cancelled);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      // A stale release receipt for a different handle does not clear isolation.
      expect(coordinator.apply(PathReleasedEvent(pathHandle: 'other'), 210), isEmpty);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      final released = coordinator.apply(PathReleasedEvent(pathHandle: handle), 220);
      expect(singleEffect<EndEntranceRestrictionEffect>(released).reason, 'pathReleased');
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
      // Late bind/link callbacks are ignored after cancellation.
      expect(coordinator.apply(BindSucceededEvent(attemptId: result.attemptId, pathEpoch: 0, leaseId: 'late'), 221), isEmpty);
      final lateLink = coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: 'late'),
        222,
      );
      expect(lateLink.whereType<CommitTargetEffect>(), isEmpty);
      expect((lateLink.single as ReleasePathEffect).reason, 'stale');
      expect((lateLink.single as ReleasePathEffect).pathHandle, handle);
      expect(coordinator.snapshot.target, isNull);
    });

    test('cancel after BeginBind releases the path without failover', () {
      final coordinator = makeCoordinator(random: Random(114));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final verify = verifySender(coordinator, nowMs: 110);
      final propose = controlEffects(verify, NearbyControlType.propose).single;
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: propose.path!), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: propose.path, pathEpoch: 0, leaseId: '700', remoteHost: '10.0.0.2', remotePort: 53317),
        140,
      );
      coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(21), expiresInMs: 60000), 150);
      expect(coordinator.snapshot.attempt!.bindingLocked, isTrue);
      final effects = coordinator.apply(CancelAttemptEvent(), 160);
      expect(effects.whereType<CancelTransferEffect>(), isEmpty);
      expect(effects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
      final release = singleEffect<ReleasePathEffect>(effects);
      expect(release.pathHandle, handle);
      expect(release.leaseId, '700');
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.cancelled);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });

    test('late cancel from an old attempt cannot affect a new attempt and the new round works', () {
      final coordinator = makeCoordinator(random: Random(115));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final firstId = singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100)).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      coordinator.apply(CancelAttemptEvent(attemptId: firstId), 150);

      final secondEffects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 200);
      final secondId = singleEffect<ConnectControlEffect>(secondEffects).attemptId;
      expect(secondId, isNot(firstId));

      // Old attempt cancellation and old callbacks are ignored.
      expect(coordinator.apply(CancelAttemptEvent(attemptId: firstId), 210), isEmpty);
      expect(coordinator.apply(ControlDisconnectedEvent(attemptId: firstId), 211), isEmpty);
      expect(coordinator.apply(BindSucceededEvent(attemptId: firstId, pathEpoch: 0, leaseId: 'old'), 212), isEmpty);
      expect(coordinator.snapshot.attempt!.attemptId, secondId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.controlConnecting);
      expect(coordinator.snapshot.target, isNull);

      // The new round completes normally.
      final verify = verifySender(coordinator, nowMs: 220);
      final propose = controlEffects(verify, NearbyControlType.propose).single;
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: propose.path!), 240);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: propose.path, pathEpoch: 0, leaseId: 'new', remoteHost: '10.0.0.8', remotePort: 53317),
        250,
      );
      coordinator.apply(PathReadyEvent(pathEpoch: 0, path: propose.path!, port: 53317, address: '10.0.0.8'), 251);
      coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(22), expiresInMs: 60000), 252);
      final commit = coordinator.apply(
        BindSucceededEvent(attemptId: secondId, pathEpoch: 0, leaseId: 'new', remoteHost: '10.0.0.8', remotePort: 53317),
        260,
      );
      final target = singleEffect<CommitTargetEffect>(commit).target;
      expect(target.attemptId, secondId);
      expect(target.leaseId, 'new');
      expect(coordinator.snapshot.target, target);

      // Late success/release/failure callbacks from the old attempt never change the new target.
      expect(coordinator.apply(BindSucceededEvent(attemptId: firstId, pathEpoch: 0, leaseId: 'old'), 270), isEmpty);
      expect(coordinator.apply(BindFailedEvent(attemptId: firstId, pathEpoch: 0, responseLost: true), 271), isEmpty);
      expect(coordinator.apply(ControlDisconnectedEvent(attemptId: firstId), 272), isEmpty);
      final lateLink = coordinator.apply(LinkReadyEvent(pathHandle: 'old-handle', leaseId: 'old-lease'), 273);
      expect(lateLink.whereType<ReleasePathEffect>().single.pathHandle, 'old-handle');
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.attempt!.attemptId, secondId);
    });
  });

  group('disconnect and permission revocation', () {
    test('post-commit control disconnect keeps the committed target (F11)', () {
      final coordinator = makeCoordinator(random: Random(116));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      final handle = result.openedHandles.single;
      final target = coordinator.snapshot.target!;
      final effects = coordinator.apply(ControlDisconnectedEvent(attemptId: result.attemptId), 200);
      expect(effects, isEmpty);
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(coordinator.snapshot.attempt!.targetCommitted, isTrue);
      expect(coordinator.snapshot.attempt!.pathHandle, handle);
      expect(coordinator.snapshot.attempt!.leaseId, '9001');
      expect(coordinator.snapshot.attempt!.failure, isNull);
      expect(coordinator.snapshot.lastFailure, isNull);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      final late = coordinator.apply(LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0), 210);
      expect(late.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.target, target);
    });

    test('stale transport disconnect from an old control session is ignored', () {
      final receiver = makeCoordinator(random: Random(117));
      final attemptId = newNearbyId(Random(118));
      startIncomingAttempt(receiver, nowMs: 0, attemptId: attemptId, controlTransportId: 'ctrl-old');
      verifyReceiver(receiver, nowMs: 10, attemptId: attemptId);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.linking);
      final stale = receiver.apply(const ControlDisconnectedEvent(transportId: 'ctrl-new'), 30);
      expect(stale, isEmpty);
      expect(receiver.snapshot.attempt!.failure, isNull);
      final real = receiver.apply(ControlDisconnectedEvent(attemptId: attemptId, transportId: 'ctrl-in-1'), 40);
      expect(real.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.networkUnavailable);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.failed);
    });

    test('permission revocation during an active wireless path fails without failover', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(119),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;

      final effects = coordinator.apply(const PermissionRevokedEvent(capabilityNames: <String>['awareData']), 140);
      final updated = singleEffect<CapabilitiesUpdatedEffect>(effects);
      expect(updated.localCapabilities & kCapAwareData, 0);
      expect(effects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
      expect(controlEffects(effects, NearbyControlType.abort).single.failure, NearbyFailure.permissionDenied);
      expect(singleEffect<ReleasePathEffect>(effects).pathHandle, handle);
      expect(effects.whereType<CloseControlEffect>(), hasLength(1));
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.permissionDenied);
    });

    test('permission revocation while verifying with no remaining control path fails', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapDirect,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(120),
      );
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 1, roles: allRoles, capabilities: kCapGattControl | kCapDirect),
        displayName: 'Peer',
      );
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      final effects = coordinator.apply(
        const PermissionRevokedEvent(lostCapabilities: kCapGattControl | kCapDirect),
        120,
      );
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.permissionDenied);
      expect(coordinator.snapshot.target, isNull);
    });
  });

  group('D11 simultaneous selection', () {
    test('smaller attemptId wins, loser yields without releasing winner resources, third party is busy', () {
      final coordinatorA = makeCoordinator(random: Random(121));
      final coordinatorB = makeCoordinator(random: Random(122));
      startSearch(coordinatorA, 0);
      startSearch(coordinatorB, 0);
      observeCandidate(coordinatorA, generation: 1, nowMs: 10, descriptor: descriptorWith(seed: 1), displayName: 'B');
      observeCandidate(coordinatorB, generation: 1, nowMs: 10, descriptor: descriptorWith(seed: 2), displayName: 'A');

      final selectA = coordinatorA.apply(SelectCandidateEvent(candidateId: coordinatorA.snapshot.candidates.single.candidateId), 100);
      final idA = singleEffect<ConnectControlEffect>(selectA).attemptId;
      final verifyA = verifySender(coordinatorA, nowMs: 110, fingerprint: fpPeer, transportId: 'ctrl-A');
      final proposeA = controlEffects(verifyA, NearbyControlType.propose).single;
      final acceptA = coordinatorA.apply(PathAcceptedEvent(pathEpoch: 0, path: proposeA.path!), 140);
      final handleA = singleEffect<OpenPathEffect>(acceptA).pathHandle;

      final selectB = coordinatorB.apply(SelectCandidateEvent(candidateId: coordinatorB.snapshot.candidates.single.candidateId), 100);
      final idB = singleEffect<ConnectControlEffect>(selectB).attemptId;
      final verifyB = verifySender(coordinatorB, nowMs: 110, fingerprint: fpPeerB, transportId: 'ctrl-B');
      final proposeB = controlEffects(verifyB, NearbyControlType.propose).single;
      final acceptB = coordinatorB.apply(PathAcceptedEvent(pathEpoch: 0, path: proposeB.path!), 140);
      final handleB = singleEffect<OpenPathEffect>(acceptB).pathHandle;
      expect(idA, isNot(idB));
      expect(handleA, isNot(handleB));

      final aWins = compareNearbyAttemptIds(idA, idB) < 0;
      final winner = aWins ? coordinatorA : coordinatorB;
      final loser = aWins ? coordinatorB : coordinatorA;
      final winnerId = aWins ? idA : idB;
      final loserId = aWins ? idB : idA;
      final winnerHandle = aWins ? handleA : handleB;
      final loserHandle = aWins ? handleB : handleA;
      final winnerFp = aWins ? fpPeer : fpPeerB; // fingerprint of the other peer on winner's side
      final loserFp = aWins ? fpPeerB : fpPeer;

      final winnerEffects = winner.apply(
        PeerAttemptObservedEvent(peerAttemptId: loserId, peerFingerprint: winnerFp, initiatedByPeer: false),
        200,
      );
      expect(winnerEffects, isEmpty);
      expect(winner.snapshot.attempt!.attemptId, winnerId);
      expect(winner.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(winner.snapshot.attempt!.pathHandle, winnerHandle);
      expect(winner.snapshot.attempt!.failure, isNull);

      final loserEffects = loser.apply(
        PeerAttemptObservedEvent(peerAttemptId: winnerId, peerFingerprint: loserFp, initiatedByPeer: true),
        200,
      );
      expect(loserEffects, hasLength(4));
      final abort = loserEffects[0] as SendControlEffect;
      expect(abort.type, NearbyControlType.abort);
      expect(abort.failure, NearbyFailure.busy);
      final release = loserEffects[1] as ReleasePathEffect;
      expect(release.pathHandle, loserHandle);
      expect(release.pathHandle, isNot(winnerHandle));
      final close = loserEffects[2] as CloseControlEffect;
      expect(close.attemptId, loserId);
      expect(close.transportId, aWins ? 'ctrl-B' : 'ctrl-A');
      final yield = loserEffects[3] as YieldToPeerEffect;
      expect(yield.attemptId, loserId);
      expect(yield.winningAttemptId, winnerId);
      expect(loserEffects.whereType<RejectIncomingAttemptEffect>(), isEmpty);
      expect(loserEffects.whereType<AttemptFailedEffect>(), isEmpty);
      expect(loser.snapshot.attempt!.attemptId, winnerId);
      expect(loser.snapshot.attempt!.localRole, kRoleReceive);
      expect(loser.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(loser.snapshot.attempt!.failure, isNull);
      expect(loser.snapshot.target, isNull);
      expect(loser.snapshot.lastFailure, isNull);

      // The winner's resource was never released and its attempt can still commit.
      expect(winner.snapshot.attempt!.pathHandle, winnerHandle);
      expect(winner.snapshot.attempt!.leaseId, isNull);
      final thirdParty = newNearbyId(Random(123));
      final busy = winner.apply(
        PeerAttemptObservedEvent(peerAttemptId: thirdParty, peerFingerprint: fpThird, initiatedByPeer: true),
        210,
      );
      expect(singleEffect<RejectIncomingAttemptEffect>(busy).reason, NearbyFailure.busy);
      expect(winner.snapshot.attempt!.attemptId, winnerId);
      expect(winner.snapshot.attempt!.pathHandle, winnerHandle);
    });

    test('pending simultaneous selection is resolved after verification', () {
      final coordinator = makeCoordinator(random: Random(124));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final peerId = newNearbyId(Random(125));
      final pendingEffects = coordinator.apply(
        PeerAttemptObservedEvent(peerAttemptId: peerId, peerFingerprint: fpThird, initiatedByPeer: true),
        120,
      );
      expect(pendingEffects, isEmpty);
      final acceptEffects = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 130);
      expect(acceptEffects.whereType<RejectIncomingAttemptEffect>().single.remoteAttemptId, peerId);
      expect(acceptEffects.whereType<RejectIncomingAttemptEffect>().single.reason, NearbyFailure.busy);
      expect(controlEffects(acceptEffects, NearbyControlType.confirm), hasLength(1));
      expect(coordinator.snapshot.attempt!.failure, isNull);
    });
  });
}
