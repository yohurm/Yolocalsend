import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('High-2 release handshake per path epoch', () {
    test('dual coordinators converge after Accept is delayed beyond the 20 s path deadline', () {
      final sender = makeCoordinator(random: Random(401));
      final receiver = makeCoordinator(random: Random(402));

      receiver.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0);
      final receiverRid = receiver.snapshot.advertisingRid!;
      final receiverDescriptor = NearbyDescriptor(
        version: kNearbyProtocolVersion,
        roles: allRoles,
        capabilities: allCaps,
        rid: receiverRid,
      );
      startSearch(sender, 0);
      observeCandidate(
        sender,
        generation: 1,
        nowMs: 10,
        descriptor: receiverDescriptor,
        displayName: 'Receiver',
      );
      final select = sender.apply(
        SelectCandidateEvent(candidateId: sender.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      final senderVerify = verifySender(sender, nowMs: 110);
      final firstPropose = controlEffects(senderVerify, NearbyControlType.propose).single;
      expect(firstPropose.path, NearbyPath.aware);
      expect(firstPropose.pathEpoch, 0);

      startIncomingAttempt(
        receiver,
        nowMs: 120,
        attemptId: attemptId,
        descriptor: descriptorWith(seed: 9, roles: kRoleSend, capabilities: allCaps),
        peerFingerprint: fpPeer,
      );
      verifyReceiver(receiver, nowMs: 125, attemptId: attemptId, fingerprint: fpPeer);
      final receiverProposed = receiver.apply(
        const PathProposedEvent(attemptId: null, pathEpoch: 0, path: NearbyPath.aware),
        140,
      );
      expect(receiverProposed.whereType<SendControlEffect>().single.type, NearbyControlType.accept);
      final receiverOpen = singleEffect<OpenPathEffect>(receiverProposed);
      final receiverHandle = receiverOpen.pathHandle;

      // The Accept never reaches the sender before its 20 s Propose deadline.
      final senderTimeout = sender.tick(112 + kNearbyLinkTimeoutMs);
      expect(controlEffects(senderTimeout, NearbyControlType.abort).single.pathEpoch, 0);
      final retryPropose = controlEffects(senderTimeout, NearbyControlType.propose).single;
      expect(retryPropose.path, NearbyPath.direct);
      expect(retryPropose.pathEpoch, 1);
      expect(sender.snapshot.attempt!.pathEpoch, 1);
      expect(sender.snapshot.releasePending, isFalse);

      // The receiver opened epoch 0 and times out on its own path deadline.
      final receiverTimeout = receiver.tick(140 + kNearbyLinkTimeoutMs);
      expect(controlEffects(receiverTimeout, NearbyControlType.abort).single.pathEpoch, 0);
      expect(singleEffect<ReleasePathEffect>(receiverTimeout).pathHandle, receiverHandle);
      expect(receiver.snapshot.attempt!.waitingForRelease, isTrue);
      final receiverReleased = receiver.apply(
        PathReleasedEvent(pathHandle: receiverHandle, attemptId: attemptId, pathEpoch: 0),
        140 + kNearbyLinkTimeoutMs + 10,
      );
      expect(controlEffects(receiverReleased, NearbyControlType.released).single.pathEpoch, 0);

      // A stale Released for epoch 0 is ignored by the sender already on epoch 1.
      final senderGetsReceiverReleased = sender.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        140 + kNearbyLinkTimeoutMs + 11,
      );
      expect(senderGetsReceiverReleased, isEmpty);
      expect(sender.snapshot.attempt!.pathEpoch, 1);

      // The sender receives the receiver's Abort for stale epoch 0 and still
      // acknowledges the release so the receiver can finish its release wait.
      final senderStaleAbort = sender.apply(
        PathAbortedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware, failure: NearbyFailure.timeout),
        140 + kNearbyLinkTimeoutMs + 12,
      );
      final staleReleased = controlEffects(senderStaleAbort, NearbyControlType.released).single;
      expect(staleReleased.pathEpoch, 0);
      expect(senderStaleAbort.whereType<AttemptFailedEffect>(), isEmpty);

      final receiverGetsReleased = receiver.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        140 + kNearbyLinkTimeoutMs + 15,
      );
      expect(receiverGetsReleased, isEmpty);
      expect(receiver.snapshot.attempt!.waitingForRelease, isFalse);
      expect(receiver.snapshot.releasePending, isFalse);
      expect(receiver.snapshot.releaseUnconfirmed, isFalse);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.linking);

      // The queued epoch-1 Propose is accepted and the sender commits Direct.
      final receiverRetry = receiver.apply(
        const PathProposedEvent(attemptId: null, pathEpoch: 1, path: NearbyPath.direct),
        140 + kNearbyLinkTimeoutMs + 20,
      );
      expect(controlEffects(receiverRetry, NearbyControlType.accept).single.pathEpoch, 1);
      final receiverRetryOpen = singleEffect<OpenPathEffect>(receiverRetry);
      expect(receiverRetryOpen.path, NearbyPath.direct);
      expect(receiver.snapshot.attempt!.pathEpoch, 1);

      final senderAccepted = sender.apply(
        const PathAcceptedEvent(pathEpoch: 1, path: NearbyPath.direct),
        140 + kNearbyLinkTimeoutMs + 30,
      );
      final senderHandle = singleEffect<OpenPathEffect>(senderAccepted).pathHandle;
      sender.apply(
        LinkReadyEvent(
          pathHandle: senderHandle,
          path: NearbyPath.direct,
          pathEpoch: 1,
          leaseId: '9001',
          remoteHost: '10.0.0.2',
          remotePort: 53317,
          reversePort: 53318,
        ),
        140 + kNearbyLinkTimeoutMs + 40,
      );
      sender.apply(
        const PathReadyEvent(pathEpoch: 1, path: NearbyPath.direct, port: 53317, address: '10.0.0.2'),
        140 + kNearbyLinkTimeoutMs + 50,
      );
      sender.apply(
        PathGrantedEvent(pathEpoch: 1, ticket: testTicket(31), expiresInMs: 60000),
        140 + kNearbyLinkTimeoutMs + 60,
      );
      final commit = sender.apply(
        const BindSucceededEvent(pathEpoch: 1, leaseId: '9001', remoteHost: '10.0.0.2', remotePort: 53317),
        140 + kNearbyLinkTimeoutMs + 70,
      );
      final target = singleEffect<CommitTargetEffect>(commit).target;
      expect(target.path, NearbyPath.direct);
      expect(target.pathEpoch, 1);
      expect(sender.snapshot.releasePending, isFalse);
      expect(receiver.snapshot.releasePending, isFalse);
      expect(receiver.snapshot.restrictedEntrance, isTrue);
    });

    test('Abort before Accept completes the release handshake and advances once', () {
      final coordinator = makeCoordinator(random: Random(412));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      final verify = verifySender(coordinator, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);
      expect(coordinator.snapshot.attempt!.pathHandle, isNull);

      final aborted = coordinator.apply(
        PathAbortedEvent(
          attemptId: attemptId,
          pathEpoch: 0,
          path: NearbyPath.aware,
          failure: NearbyFailure.linkFailed,
        ),
        150,
      );
      expect(aborted.whereType<ReleasePathEffect>(), isEmpty);
      final released = controlEffects(aborted, NearbyControlType.released).single;
      expect(released.pathEpoch, 0);
      expect(released.path, NearbyPath.aware);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);
      expect(controlEffects(aborted, NearbyControlType.propose), isEmpty);

      final peerReleased = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'linkFailed'),
        160,
      );
      final retry = controlEffects(peerReleased, NearbyControlType.propose).single;
      expect(retry.path, NearbyPath.direct);
      expect(retry.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isFalse);
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
    });

    test('out-of-order Released received before local failure is remembered', () {
      final coordinator = makeCoordinator(random: Random(411));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110);
      final accepted = coordinator.apply(
        const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware),
        130,
      );
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;

      final earlyPeerReleased = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        135,
      );
      expect(earlyPeerReleased, isEmpty);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isFalse);

      final failed = coordinator.apply(
        LinkFailedEvent(
          pathHandle: handle,
          path: NearbyPath.aware,
          pathEpoch: 0,
          failure: NearbyFailure.timeout,
        ),
        140,
      );
      expect(controlEffects(failed, NearbyControlType.abort), hasLength(1));
      expect(singleEffect<ReleasePathEffect>(failed).pathHandle, handle);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);

      final localReleased = coordinator.apply(
        PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0),
        150,
      );
      expect(controlEffects(localReleased, NearbyControlType.released), hasLength(1));
      final retry = controlEffects(localReleased, NearbyControlType.propose).single;
      expect(retry.path, NearbyPath.direct);
      expect(retry.pathEpoch, 1);
      expect(coordinator.snapshot.releasePending, isFalse);
    });

    test('late Released cleans only the matching old attempt epoch record', () {
      final coordinator = makeCoordinator(
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(470),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final selectA = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptA = singleEffect<ConnectControlEffect>(selectA).attemptId;
      verifySender(coordinator, nowMs: 110);
      final acceptedA = coordinator.apply(
        const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware),
        130,
      );
      final handleA = singleEffect<OpenPathEffect>(acceptedA).pathHandle;
      coordinator.apply(
        LinkFailedEvent(
          pathHandle: handleA,
          path: NearbyPath.aware,
          pathEpoch: 0,
          failure: NearbyFailure.timeout,
        ),
        140,
      );
      coordinator.apply(PathReleasedEvent(pathHandle: handleA, attemptId: attemptA, pathEpoch: 0), 150);
      final expired = coordinator.tick(150 + kNearbyReleaseTimeoutMs);
      expect(singleEffect<AttemptFailedEffect>(expired).failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.attempt!.attemptId, attemptA);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      // A LAN attempt is still allowed while the old non-LAN release is unconfirmed.
      coordinator.apply(const SearchRequestedEvent(), 60000);
      final lanCandidate = observeCandidate(
        coordinator,
        generation: 2,
        nowMs: 60010,
        sourceHandle: 'ble-lan',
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
        60020,
      );
      final selectB = coordinator.apply(
        SelectCandidateEvent(candidateId: lanCandidate.candidateId),
        60100,
      );
      final attemptB = singleEffect<ConnectControlEffect>(selectB).attemptId;
      expect(attemptB, isNot(attemptA));
      final verifyB = verifySender(coordinator, nowMs: 60110);
      final commitB = singleEffect<CommitTargetEffect>(verifyB);
      expect(commitB.target.path, NearbyPath.lan);
      expect(commitB.target.attemptId, attemptB);
      expect(coordinator.snapshot.releasePending, isTrue);

      final lateOld = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptA, pathEpoch: 0, reason: 'timeout'),
        60200,
      );
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.releaseUnconfirmed, isFalse);
      expect(coordinator.snapshot.pendingReleaseHandles, isEmpty);
      expect(coordinator.snapshot.target, commitB.target);
      expect(coordinator.snapshot.attempt!.attemptId, attemptB);
      expect(coordinator.snapshot.attempt!.targetCommitted, isTrue);
      expect(lateOld.whereType<AttemptFailedEffect>(), isEmpty);

      final completed = coordinator.apply(SessionCompletedEvent(attemptId: attemptB), 60300);
      expect(singleEffect<EndEntranceRestrictionEffect>(completed).reason, 'sessionCompleted');
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });
  });

  group('High-3 bounded receiver wait and attempt budget', () {
    test('receiver times out when no Propose arrives after both sides confirmed', () {
      final coordinator = makeCoordinator(random: Random(420));
      final attemptId = newNearbyId(Random(421));
      startIncomingAttempt(coordinator, nowMs: 0, attemptId: attemptId);
      verifyReceiver(coordinator, nowMs: 10, attemptId: attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(coordinator.snapshot.attempt!.path, isNull);
      expect(coordinator.snapshot.attempt!.confirmDeadlineMs, isNull);

      expect(coordinator.tick(12 + kNearbyLinkTimeoutMs - 1).whereType<AttemptFailedEffect>(), isEmpty);
      final effects = coordinator.tick(12 + kNearbyLinkTimeoutMs);
      expect(controlEffects(effects, NearbyControlType.abort).single.failure, NearbyFailure.timeout);
      expect(singleEffect<AttemptFailedEffect>(effects).failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.target, isNull);
    });

    test('Propose after confirmation is answered and never silently ignored', () {
      final coordinator = makeCoordinator(random: Random(422));
      final attemptId = newNearbyId(Random(423));
      startIncomingAttempt(coordinator, nowMs: 0, attemptId: attemptId);
      verifyReceiver(coordinator, nowMs: 10, attemptId: attemptId);

      final first = coordinator.apply(
        const PathProposedEvent(pathEpoch: 0, path: NearbyPath.aware),
        100,
      );
      expect(controlEffects(first, NearbyControlType.accept), hasLength(1));
      expect(first.whereType<OpenPathEffect>(), hasLength(1));
      final handle = first.whereType<OpenPathEffect>().single.pathHandle;
      final duplicate = coordinator.apply(
        const PathProposedEvent(pathEpoch: 0, path: NearbyPath.aware),
        110,
      );
      expect(controlEffects(duplicate, NearbyControlType.accept), hasLength(1));
      expect(duplicate.whereType<OpenPathEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.pathHandle, handle);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);

      final staleCoordinator = makeCoordinator(random: Random(424));
      final staleAttemptId = newNearbyId(Random(425));
      startIncomingAttempt(staleCoordinator, nowMs: 0, attemptId: staleAttemptId);
      verifyReceiver(staleCoordinator, nowMs: 10, attemptId: staleAttemptId);
      final higher = staleCoordinator.apply(
        const PathProposedEvent(pathEpoch: 1, path: NearbyPath.aware),
        100,
      );
      expect(controlEffects(higher, NearbyControlType.accept).single.pathEpoch, 1);
      final stale = staleCoordinator.apply(
        const PathProposedEvent(pathEpoch: 0, path: NearbyPath.direct),
        110,
      );
      final unavailable = controlEffects(stale, NearbyControlType.unavailable).single;
      expect(unavailable.pathEpoch, 0);
      expect(unavailable.reason, 'staleEpoch');
      expect(staleCoordinator.snapshot.attempt!.pathEpoch, 1);
      expect(staleCoordinator.snapshot.attempt!.phase, NearbyPhase.linking);
    });

    test('Abort with no path after confirmation terminates instead of being ignored', () {
      final coordinator = makeCoordinator(random: Random(426));
      final attemptId = newNearbyId(Random(427));
      startIncomingAttempt(coordinator, nowMs: 0, attemptId: attemptId);
      verifyReceiver(coordinator, nowMs: 10, attemptId: attemptId);
      final effects = coordinator.apply(
        PathAbortedEvent(attemptId: attemptId, pathEpoch: 0, path: null, failure: NearbyFailure.linkFailed),
        100,
      );
      expect(singleEffect<AttemptFailedEffect>(effects).failure, NearbyFailure.linkFailed);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.linkFailed);
    });

    test('attempt budget is monotonic and uses the unified release/entrance path', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(430),
        attemptTimeoutMs: 5000,
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110);
      final accepted = coordinator.apply(
        const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware),
        130,
      );
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;
      expect(coordinator.apply(const SystemAuthorizationShownEvent(pathEpoch: 0), 140), isEmpty);

      // The 5 s budget starts when both confirmations completed at t=112.
      expect(coordinator.tick(5111).whereType<AttemptFailedEffect>(), isEmpty);
      final expired = coordinator.tick(5112);
      expect(controlEffects(expired, NearbyControlType.abort).single.failure, NearbyFailure.timeout);
      expect(singleEffect<ReleasePathEffect>(expired).pathHandle, handle);
      expect(singleEffect<AttemptFailedEffect>(expired).failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.releasePending, isTrue);
      expect(coordinator.snapshot.releaseUnconfirmed, isFalse);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      final unconfirmed = coordinator.tick(5112 + kNearbyReleaseTimeoutMs);
      expect(unconfirmed, isEmpty);
      expect(coordinator.snapshot.releaseUnconfirmed, isTrue);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);

      final late = coordinator.apply(
        PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0),
        5112 + kNearbyReleaseTimeoutMs + 100,
      );
      expect(singleEffect<EndEntranceRestrictionEffect>(late).reason, 'pathReleased');
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });

    test('committed session is not terminated by the attempt budget', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(431),
        attemptTimeoutMs: 5000,
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      final target = coordinator.snapshot.target!;
      expect(target.path, result.path);
      final after = coordinator.tick(600000);
      expect(after.whereType<AttemptFailedEffect>(), isEmpty);
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);

      final changed = coordinator.apply(
        LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: allCaps & ~(kCapAwareControl | kCapAwareData | kCapDirect),
          availablePaths: const <NearbyPath>{NearbyPath.direct},
        ),
        600100,
      );
      expect(changed.whereType<AttemptFailedEffect>(), isEmpty);
      expect(coordinator.snapshot.target, target);
    });
  });

  group('Medium-5 capability and path refresh', () {
    test('advertising refreshes only when descriptor content changes and resumes with new descriptor', () {
      final coordinator = makeCoordinator(random: Random(440));
      final started = coordinator.apply(const AdvertisingRequestedEvent(durationMs: 100000), 0);
      final firstAd = singleEffect<StartAdvertisingEffect>(started);
      final firstRid = firstAd.descriptor.rid;
      expect(firstAd.deadlineMs, 100000);
      expect(firstAd.descriptor.capabilities, allCaps);
      expect(coordinator.snapshot.advertisingRid, firstRid);

      const reducedCaps = kCapGattControl | kCapDirect;
      final changed = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: reducedCaps,
          availablePaths: <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        ),
        1000,
      );
      expect(changed, hasLength(2));
      final stop = changed[0] as StopAdvertisingEffect;
      expect(stop.rid, firstRid);
      expect(stop.reason, 'localCapabilitiesChanged');
      expect(stop.rotateRid, isTrue);
      final restarted = changed[1] as StartAdvertisingEffect;
      expect(restarted.descriptor.rid, isNot(firstRid));
      expect(restarted.descriptor.roles, allRoles);
      expect(restarted.descriptor.capabilities, reducedCaps);
      expect(restarted.durationMs, 99000);
      expect(restarted.deadlineMs, 100000);
      final secondRid = restarted.descriptor.rid;
      expect(coordinator.snapshot.advertisingRid, secondRid);

      final sameAgain = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: reducedCaps,
          availablePaths: <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        ),
        2000,
      );
      expect(sameAgain, isEmpty);
      final pathsOnly = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: reducedCaps,
          availablePaths: <NearbyPath>{NearbyPath.aware},
        ),
        3000,
      );
      expect(pathsOnly, isEmpty);
      expect(coordinator.snapshot.advertisingRid, secondRid);

      // Background pause stops the advertisement; capability changes while
      // paused replace the stored descriptor for the foreground resume.
      final background = coordinator.apply(const ForegroundChangedEvent(foreground: false), 4000);
      expect(singleEffect<StopAdvertisingEffect>(background).reason, 'background');
      expect(coordinator.snapshot.advertising, isFalse);
      final pausedChange = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: kRoleReceive,
          localCapabilities: kCapGattControl,
          availablePaths: <NearbyPath>{NearbyPath.aware},
        ),
        5000,
      );
      expect(pausedChange, isEmpty);
      expect(coordinator.snapshot.advertising, isFalse);

      final resumed = coordinator.apply(const ForegroundChangedEvent(foreground: true), 6000);
      final resumedAd = singleEffect<StartAdvertisingEffect>(resumed);
      expect(resumedAd.descriptor.roles, kRoleReceive);
      expect(resumedAd.descriptor.capabilities, kCapGattControl);
      expect(resumedAd.descriptor.rid, isNot(secondRid));
      expect(resumedAd.durationMs, 94000);
      expect(resumedAd.deadlineMs, 100000);
      expect(coordinator.snapshot.advertisingRid, resumedAd.descriptor.rid);
    });

    test('capability change during negotiation recomputes pathOrder and fails over the current path', () {
      final coordinator = makeCoordinator(random: Random(450));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      coordinator.apply(SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId), 100);
      final verify = verifySender(coordinator, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);

      final changed = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: allCaps & ~(kCapAwareControl | kCapAwareData),
          availablePaths: <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        ),
        150,
      );
      expect(controlEffects(changed, NearbyControlType.abort).single.path, NearbyPath.aware);
      final retry = controlEffects(changed, NearbyControlType.propose).single;
      expect(retry.path, NearbyPath.direct);
      expect(retry.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.direct]);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.pathFailures[NearbyPath.aware], NearbyFailure.unsupported);
    });

    test('availablePaths change releases an already opened path before advancing', () {
      final coordinator = makeCoordinator(random: Random(451));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = coordinator.apply(
        SelectCandidateEvent(candidateId: coordinator.snapshot.candidates.single.candidateId),
        100,
      );
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      verifySender(coordinator, nowMs: 110);
      final accepted = coordinator.apply(
        const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware),
        130,
      );
      final handle = singleEffect<OpenPathEffect>(accepted).pathHandle;

      final changed = coordinator.apply(
        const LocalCapabilitiesChangedEvent(
          localRoles: allRoles,
          localCapabilities: allCaps,
          availablePaths: <NearbyPath>{NearbyPath.direct},
        ),
        150,
      );
      expect(controlEffects(changed, NearbyControlType.abort).single.path, NearbyPath.aware);
      expect(singleEffect<ReleasePathEffect>(changed).pathHandle, handle);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      expect(coordinator.snapshot.releasePending, isTrue);
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.direct]);

      final localReleased = coordinator.apply(
        PathReleasedEvent(pathHandle: handle, attemptId: attemptId, pathEpoch: 0),
        160,
      );
      expect(controlEffects(localReleased, NearbyControlType.released), hasLength(1));
      final peerReleased = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'unsupported'),
        170,
      );
      final retry = controlEffects(peerReleased, NearbyControlType.propose).single;
      expect(retry.path, NearbyPath.direct);
      expect(retry.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isFalse);
      expect(coordinator.snapshot.releasePending, isFalse);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
    });
  });

  group('Medium-7 active candidate retention', () {
    test('selected candidate and its observations do not expire during a long verifying phase', () {
      final coordinator = makeCoordinator(random: Random(460));
      startSearch(coordinator, 0, durationMs: 120000);
      final selected = observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 100,
        sourceHandle: 'ble-1',
        descriptor: descriptorWith(seed: 1),
        displayName: 'Selected',
      );
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-2',
          descriptor: descriptorWith(seed: 2),
          displayName: 'Other',
          rssi: -50,
        ),
        150,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));

      final select = coordinator.apply(SelectCandidateEvent(candidateId: selected.candidateId), 200);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 1000);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);

      // Beyond the 30 s observation TTL: the other candidate expires, the
      // selected candidate and its observation stay.
      final afterTtl = coordinator.tick(40000);
      expect(afterTtl.whereType<AttemptFailedEffect>(), isEmpty);
      final candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(1));
      expect(candidates.single.candidateId, selected.candidateId);
      expect(candidates.single.phase, NearbyPhase.verifying);
      expect(candidates.single.observations, hasLength(1));
      expect(candidates.single.observations.single.sourceHandle, 'ble-1');
      expect(candidates.single.observations.single.lastSeenMs, 100);

      // An observation loss for the selected candidate is also deferred while
      // the attempt is active.
      coordinator.apply(
        const ObservationLostEvent(generation: 1, source: NearbySource.ble, sourceHandle: 'ble-1'),
        40050,
      );
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.snapshot.candidates.single.candidateId, selected.candidateId);

      coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 40060);
      final confirmed = coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 40061);
      expect(controlEffects(confirmed, NearbyControlType.propose).single.path, NearbyPath.aware);
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);

      coordinator.apply(CancelAttemptEvent(attemptId: attemptId), 40070);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      final afterTerminal = coordinator.tick(70100);
      expect(afterTerminal, isEmpty);
      expect(coordinator.snapshot.candidates, isEmpty);
    });
  });

  group('Medium-8 host timer idles after a terminal attempt', () {
    test('last terminal attempt alone does not schedule the 100 ms polling timer', () {
      var now = 0;
      final host = NearbyCoordinatorHost(
        localRoles: allRoles,
        localCapabilities: allCaps,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        clockMs: () => now,
        random: Random(501),
      );
      addTearDown(host.dispose);
      expect(host.hasScheduledTimer, isFalse);
      expect(host.hasActiveAttempt, isFalse);

      now = 10;
      host.apply(const SearchRequestedEvent(durationMs: 60000));
      expect(host.hasScheduledTimer, isTrue);
      now = 20;
      host.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-1',
          descriptor: descriptorWith(),
          displayName: 'Peer',
          rssi: -40,
        ),
      );
      final candidateId = host.snapshot.candidates.single.candidateId;
      now = 30;
      host.apply(SelectCandidateEvent(candidateId: candidateId));
      expect(host.hasActiveAttempt, isTrue);
      expect(host.hasScheduledTimer, isTrue);

      now = 40;
      host.apply(const CancelAttemptEvent());
      expect(host.hasActiveAttempt, isFalse);
      expect(host.snapshot.attempt, isNotNull);
      expect(host.snapshot.attempt!.phase, NearbyPhase.failed);

      now = 50;
      host.apply(const SearchStoppedEvent());
      // Candidate observation TTL still needs polling.
      expect(host.hasScheduledTimer, isTrue);

      now = 60;
      host.apply(const ObservationLostEvent(generation: 1, source: NearbySource.ble, sourceHandle: 'ble-1'));
      expect(host.snapshot.candidates, isEmpty);
      expect(host.snapshot.attempt, isNotNull);
      expect(host.hasActiveAttempt, isFalse);
      expect(host.hasScheduledTimer, isFalse);

      // A fresh tick does not spin the timer back up either.
      now = 70;
      final update = host.tick();
      expect(update.effects, isEmpty);
      expect(host.hasScheduledTimer, isFalse);
    });
  });
}
