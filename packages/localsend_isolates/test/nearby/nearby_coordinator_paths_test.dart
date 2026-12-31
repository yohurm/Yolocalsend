import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('happy path and single commit', () {
    test('sender reaches one committed target and duplicate callbacks are ignored', () {
      final coordinator = makeCoordinator(random: Random(61));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0, expectedFirstPath: NearbyPath.aware);

      final commits = result.effects.whereType<CommitTargetEffect>().toList();
      expect(commits, hasLength(1));
      final target = commits.single.target;
      expect(target.attemptId, result.attemptId);
      expect(target.path, NearbyPath.aware);
      expect(target.peerFingerprint, fpPeer);
      expect(target.localRole, kRoleSend);
      expect(target.leaseId, '9001');
      expect(target.remoteHost, '10.0.0.2');
      expect(target.remotePort, 53317);
      expect(target.reversePort, 53318);
      expect(target.pathEpoch, 0);
      expect(target.expiresAtMs, 120000);

      final controls = result.effects.whereType<SendControlEffect>().toList();
      expect(controls.where((effect) => effect.type == NearbyControlType.propose), hasLength(1));
      expect(controls.where((effect) => effect.type == NearbyControlType.ready), hasLength(1));
      expect(result.effects.whereType<OpenPathEffect>(), hasLength(1));
      expect(result.effects.whereType<BeginBindEffect>(), hasLength(1));
      expect(result.effects.whereType<QueryBindResultEffect>(), isEmpty);
      expect(result.effects.whereType<ReleasePathEffect>(), isEmpty);

      final attempt = coordinator.snapshot.attempt!;
      expect(attempt.phase, NearbyPhase.ready);
      expect(attempt.path, NearbyPath.aware);
      expect(attempt.pathEpoch, 0);
      expect(attempt.targetCommitted, isTrue);
      expect(attempt.bindingLocked, isTrue);
      expect(attempt.peerVerified, isTrue);
      expect(attempt.triedPaths, <NearbyPath>[NearbyPath.aware]);
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      expect(coordinator.snapshot.lastFailure, isNull);

      final handle = result.openedHandles.single;
      // Duplicate LinkReady, PathReady, Grant and BindSucceeded never create a second target.
      expect(
        coordinator.apply(
          LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '9001'),
          80,
        ),
        isEmpty,
      );
      expect(coordinator.apply(PathReadyEvent(pathEpoch: 0, path: NearbyPath.aware, port: 53317), 81), isEmpty);
      expect(coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket()), 82), isEmpty);
      expect(coordinator.apply(BindSucceededEvent(attemptId: result.attemptId, pathEpoch: 0, leaseId: '9001'), 83), isEmpty);
      expect(coordinator.apply(BindSucceededEvent(pathEpoch: 0, leaseId: 'other-lease'), 84), isEmpty);
      expect(coordinator.snapshot.target, target);
      expect(coordinator.snapshot.attempt!.leaseId, '9001');
    });

    test('duplicate grant does not emit a second begin-bind or ready', () {
      final coordinator = makeCoordinator(random: Random(62));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final effects = <NearbyEffect>[];
      final candidate = coordinator.snapshot.candidates.single;
      effects.addAll(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      effects.addAll(verifySender(coordinator, nowMs: 110));
      final propose = controlEffects(effects, NearbyControlType.propose).single;
      final afterAccept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: propose.path!), 130);
      effects.addAll(afterAccept);
      final handle = afterAccept.whereType<OpenPathEffect>().single.pathHandle;
      final link1 = coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: propose.path, pathEpoch: 0, leaseId: '42', remoteHost: '10.0.0.4', remotePort: 53317),
        140,
      );
      effects.addAll(link1);
      expect(controlEffects(link1, NearbyControlType.ready), hasLength(1));
      expect(coordinator.apply(LinkReadyEvent(pathHandle: handle, path: propose.path, pathEpoch: 0), 141), isEmpty);

      final ticket = testTicket(12);
      final grantEffects = coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: ticket, expiresInMs: 60000), 150);
      effects.addAll(grantEffects);
      expect(grantEffects, hasLength(1));
      expect(grantEffects.single, isA<BeginBindEffect>());
      final beginBind = grantEffects.single as BeginBindEffect;
      expect(beginBind.ticket, ticket);
      expect(beginBind.leaseId, '42');
      expect(beginBind.pathHandle, handle);

      expect(coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: ticket, expiresInMs: 60000), 151), isEmpty);
      final commitEffects = coordinator.apply(
        BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '42', remoteHost: '10.0.0.4', remotePort: 53317),
        160,
      );
      effects.addAll(commitEffects);
      expect(commitEffects.whereType<CommitTargetEffect>(), hasLength(1));
      expect(coordinator.apply(BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '42'), 161), isEmpty);
      expect(effects.whereType<BeginBindEffect>(), hasLength(1));
      expect(effects.whereType<CommitTargetEffect>(), hasLength(1));
    });

    test('session completion releases local path and clears target', () {
      final coordinator = makeCoordinator(random: Random(63));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final result = driveSenderHappyPath(coordinator, nowMs: 0);
      final handle = result.openedHandles.single;
      final effects = coordinator.apply(SessionCompletedEvent(attemptId: result.attemptId), 200);
      expect(effects, hasLength(3));
      final release = effects[0] as ReleasePathEffect;
      expect(release.pathHandle, handle);
      expect(release.leaseId, '9001');
      expect(release.reason, 'completed');
      expect(effects[1], isA<CloseControlEffect>());
      final completed = effects[2] as AttemptCompletedEffect;
      expect(completed.attemptId, result.attemptId);
      expect(completed.reason, 'sessionCompleted');
      expect(completed.target?.path, result.path);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(coordinator.snapshot.attempt!.terminal, isTrue);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
      final releaseDone = coordinator.apply(PathReleasedEvent(pathHandle: handle), 210);
      expect(singleEffect<EndEntranceRestrictionEffect>(releaseDone).reason, 'pathReleased');
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });
  });

  group('path failover and ordering invariants', () {
    test('Aware timeout releases old path before proposing Direct and commits exactly once', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(64),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final allEffects = <NearbyEffect>[];
      final candidate = coordinator.snapshot.candidates.single;
      allEffects.addAll(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      final verifyEffects = verifySender(coordinator, nowMs: 110);
      allEffects.addAll(verifyEffects);
      final proposeAware = controlEffects(verifyEffects, NearbyControlType.propose).single;
      expect(proposeAware.path, NearbyPath.aware);
      expect(proposeAware.pathEpoch, 0);

      final acceptEffects = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      allEffects.addAll(acceptEffects);
      final handleAware = singleEffect<OpenPathEffect>(acceptEffects).pathHandle;
      expect(handleAware, '$attemptId:aware:0');

      final failEffects = coordinator.apply(
        LinkFailedEvent(attemptId: attemptId, pathHandle: handleAware, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      allEffects.addAll(failEffects);
      expect(failEffects.whereType<OpenPathEffect>(), isEmpty);
      expect(failEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
      final abort = singleEffect<SendControlEffect>(
        failEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.abort).toList(),
      );
      expect(abort.failure, NearbyFailure.timeout);
      expect(abort.pathEpoch, 0);
      final release = singleEffect<ReleasePathEffect>(failEffects);
      expect(release.pathHandle, handleAware);
      expect(release.reason, 'timeout');
      expect(coordinator.snapshot.attempt!.pathEpoch, 0);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);

      // A release receipt for another handle must not advance the path.
      expect(coordinator.apply(PathReleasedEvent(pathHandle: 'unrelated'), 141), isEmpty);
      expect(coordinator.snapshot.attempt!.pathEpoch, 0);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);

      final releasedEffects = coordinator.apply(PathReleasedEvent(pathHandle: handleAware), 150);
      allEffects.addAll(releasedEffects);
      expect(releasedEffects, hasLength(1));
      final released = releasedEffects[0] as SendControlEffect;
      expect(released.type, NearbyControlType.released);
      expect(released.pathEpoch, 0);
      expect(released.path, NearbyPath.aware);
      // F14: peer release confirmation is still required before advancing.
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);
      expect(coordinator.snapshot.attempt!.waitingForRelease, isTrue);
      final peerReleased = coordinator.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        151,
      );
      allEffects.addAll(peerReleased);
      expect(peerReleased, hasLength(1));
      final proposeDirect = peerReleased[0] as SendControlEffect;
      expect(proposeDirect.type, NearbyControlType.propose);
      expect(proposeDirect.path, NearbyPath.direct);
      expect(proposeDirect.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathHandle, isNull);

      final acceptDirect = coordinator.apply(PathAcceptedEvent(pathEpoch: 1, path: NearbyPath.direct), 160);
      allEffects.addAll(acceptDirect);
      final handleDirect = singleEffect<OpenPathEffect>(acceptDirect).pathHandle;
      expect(handleDirect, '$attemptId:direct:1');
      expect(handleDirect, isNot(handleAware));

      final linkEffects = coordinator.apply(
        LinkReadyEvent(
          pathHandle: handleDirect,
          path: NearbyPath.direct,
          pathEpoch: 1,
          leaseId: '77',
          remoteHost: '10.0.0.3',
          remotePort: 53317,
          reversePort: 53318,
        ),
        170,
      );
      allEffects.addAll(linkEffects);
      expect(controlEffects(linkEffects, NearbyControlType.ready), hasLength(1));
      expect(coordinator.apply(PathReadyEvent(pathEpoch: 1, path: NearbyPath.direct, port: 53317, address: '10.0.0.3'), 171), isEmpty);

      final bindEffects = coordinator.apply(PathGrantedEvent(pathEpoch: 1, ticket: testTicket(13), expiresInMs: 60000), 180);
      allEffects.addAll(bindEffects);
      expect(bindEffects, hasLength(1));
      expect((bindEffects.single as BeginBindEffect).path, NearbyPath.direct);
      expect((bindEffects.single as BeginBindEffect).pathEpoch, 1);

      final commitEffects = coordinator.apply(
        BindSucceededEvent(attemptId: attemptId, pathEpoch: 1, leaseId: '77', remoteHost: '10.0.0.3', remotePort: 53317, reversePort: 53318),
        190,
      );
      allEffects.addAll(commitEffects);
      final commit = singleEffect<CommitTargetEffect>(commitEffects);
      expect(commit.target.path, NearbyPath.direct);
      expect(commit.target.pathEpoch, 1);
      expect(commit.target.leaseId, '77');
      expect(commit.target.remoteHost, '10.0.0.3');

      // Late callbacks of the old path only release their own resource.
      final lateLink = coordinator.apply(
        LinkReadyEvent(pathHandle: handleAware, path: NearbyPath.aware, pathEpoch: 0, leaseId: 'stale-lease'),
        200,
      );
      expect(lateLink, hasLength(1));
      final lateRelease = lateLink.single as ReleasePathEffect;
      expect(lateRelease.pathHandle, handleAware);
      expect(lateRelease.reason, 'stale');
      expect(lateRelease.leaseId, 'stale-lease');
      expect(coordinator.snapshot.target, commit.target);
      expect(coordinator.snapshot.attempt!.pathHandle, handleDirect);
      expect(coordinator.snapshot.attempt!.leaseId, '77');
      expect(coordinator.apply(BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: 'old-lease'), 201), isEmpty);
      expect(coordinator.apply(LinkFailedEvent(pathHandle: handleAware, failure: NearbyFailure.timeout), 202), isEmpty);
      expect(coordinator.apply(PathReleasedEvent(pathHandle: handleAware), 203), isEmpty);
      expect(coordinator.snapshot.target, commit.target);

      expect(allEffects.whereType<CommitTargetEffect>(), hasLength(1));
      expect(allEffects.whereType<OpenPathEffect>().map((effect) => effect.path), <NearbyPath>[NearbyPath.aware, NearbyPath.direct]);
      expect(
        allEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose).map((effect) => effect.path).toList(),
        <NearbyPath>[NearbyPath.aware, NearbyPath.direct],
      );
      expect(coordinator.snapshot.attempt!.triedPaths, <NearbyPath>[NearbyPath.aware, NearbyPath.direct]);
      expect(coordinator.snapshot.attempt!.pathFailures[NearbyPath.aware], NearbyFailure.timeout);
    });

    test('PathUnavailable advances immediately and all failures report the specific failure', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(65),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final verifyEffects = verifySender(coordinator, nowMs: 110);
      expect(controlEffects(verifyEffects, NearbyControlType.propose).single.path, NearbyPath.aware);

      final effects = coordinator.apply(
        PathUnavailableEvent(pathEpoch: 0, path: NearbyPath.aware, failure: NearbyFailure.unsupported),
        130,
      );
      expect(effects, hasLength(1));
      final proposeDirect = effects.single as SendControlEffect;
      expect(proposeDirect.type, NearbyControlType.propose);
      expect(proposeDirect.path, NearbyPath.direct);
      expect(proposeDirect.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathFailures[NearbyPath.aware], NearbyFailure.unsupported);

      final finalEffects = coordinator.apply(
        PathUnavailableEvent(pathEpoch: 1, path: NearbyPath.direct, failure: NearbyFailure.busy),
        140,
      );
      expect(finalEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
      expect(controlEffects(finalEffects, NearbyControlType.abort).single.failure, NearbyFailure.busy);
      expect(finalEffects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.busy);
      expect(finalEffects.whereType<ReleasePathEffect>(), isEmpty);
      expect(finalEffects.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.busy);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.busy);
      expect(coordinator.snapshot.target, isNull);
    });

    test('all paths failing with timeout keeps the concrete timeout failure', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware},
        random: Random(66),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      final failed = coordinator.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      expect(failed.whereType<ReleasePathEffect>(), hasLength(1));
      final released = coordinator.apply(PathReleasedEvent(pathHandle: handle), 150);
      expect(released.whereType<AttemptFailedEffect>(), isEmpty);
      expect(controlEffects(released, NearbyControlType.released), hasLength(1));
      final finished = coordinator.apply(ReleasedReceivedEvent(pathEpoch: 0, reason: 'timeout'), 151);
      expect(finished.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.timeout);
      expect(controlEffects(finished, NearbyControlType.abort).last.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.timeout);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
    });

    test('system authorization dialog extends the path timeout once by 60 s', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware},
        random: Random(67),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      // Propose was sent at 112, so the base path deadline is 20112.
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      expect(coordinator.apply(SystemAuthorizationShownEvent(pathEpoch: 0), 140), isEmpty);
      // A second dialog does not extend twice.
      expect(coordinator.apply(SystemAuthorizationShownEvent(pathEpoch: 0), 150), isEmpty);
      final afterBase = coordinator.tick(20112);
      expect(afterBase.whereType<AttemptFailedEffect>(), isEmpty);
      expect(afterBase.whereType<ReleasePathEffect>(), isEmpty);
      final afterExtended = coordinator.tick(80112);
      final abort = controlEffects(afterExtended, NearbyControlType.abort).single;
      expect(abort.failure, NearbyFailure.timeout);
      final release = singleEffect<ReleasePathEffect>(afterExtended);
      expect(release.pathHandle, handle);
      final done = coordinator.apply(PathReleasedEvent(pathHandle: handle), 80113);
      expect(done.whereType<AttemptFailedEffect>(), isEmpty);
      expect(controlEffects(done, NearbyControlType.released), hasLength(1));
      final finished = coordinator.apply(ReleasedReceivedEvent(pathEpoch: 0, reason: 'timeout'), 80114);
      expect(finished.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.timeout);
    });
  });

  group('binding lock and response loss', () {
    test('bind failure after BeginBind locks the path and never fails over', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(68),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final effects = <NearbyEffect>[];
      final candidate = coordinator.snapshot.candidates.single;
      effects.addAll(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      effects.addAll(verifySender(coordinator, nowMs: 110));
      final afterAccept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      effects.addAll(afterAccept);
      final handle = singleEffect<OpenPathEffect>(afterAccept).pathHandle;
      effects.addAll(
        coordinator.apply(
          LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '99', remoteHost: '10.0.0.6', remotePort: 53317),
          140,
        ),
      );
      final grantEffects = coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(14), expiresInMs: 60000), 150);
      effects.addAll(grantEffects);
      expect(grantEffects.single, isA<BeginBindEffect>());
      expect(coordinator.snapshot.attempt!.bindingLocked, isTrue);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.binding);

      final failed = coordinator.apply(
        LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        160,
      );
      expect(failed.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
      expect(controlEffects(failed, NearbyControlType.abort).single.failure, NearbyFailure.bindFailed);
      expect(singleEffect<ReleasePathEffect>(failed).pathHandle, handle);
      expect(failed.whereType<CloseControlEffect>(), hasLength(1));
      expect(failed.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.bindFailed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.bindFailed);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.bindFailed);
      expect(coordinator.snapshot.target, isNull);
      expect(effects.whereType<BeginBindEffect>(), hasLength(1));
    });

    test('BindStarted and PrepareStarted lock the path before binding completes', () {
      for (final usePrepare in <bool>[false, true]) {
        final coordinator = makeCoordinator(
          availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
          random: Random(usePrepare ? 69 : 70),
        );
        startSearch(coordinator, 0);
        observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
        final candidate = coordinator.snapshot.candidates.single;
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
        final attemptId = coordinator.snapshot.attempt!.attemptId;
        verifySender(coordinator, nowMs: 110);
        final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
        final handle = singleEffect<OpenPathEffect>(accept).pathHandle;

        if (usePrepare) {
          expect(coordinator.apply(PrepareStartedEvent(attemptId: attemptId), 140), isEmpty);
        } else {
          expect(coordinator.apply(BindStartedEvent(attemptId: attemptId, pathEpoch: 0), 140), isEmpty);
        }
        expect(coordinator.snapshot.attempt!.bindingLocked, isTrue);

        final failed = coordinator.apply(
          LinkFailedEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.linkFailed),
          150,
        );
        expect(failed.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
        expect(failed.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.bindFailed);
        expect(coordinator.snapshot.target, isNull);
      }
    });

    test('lost bind response queries exactly once on the same path and lease', () {
      NearbyCoordinator prepareBinding() {
        final coordinator = makeCoordinator(
          availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
          random: Random(71),
        );
        startSearch(coordinator, 0);
        observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
        final candidate = coordinator.snapshot.candidates.single;
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
        verifySender(coordinator, nowMs: 110);
        final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
        final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
        coordinator.apply(
          LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '9001', remoteHost: '10.0.0.2', remotePort: 53317),
          140,
        );
        final grant = coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(15), expiresInMs: 60000), 150);
        expect(grant.single, isA<BeginBindEffect>());
        return coordinator;
      }

      final coordinator = prepareBinding();
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      final handle = coordinator.snapshot.attempt!.pathHandle!;
      final queryEffects = coordinator.apply(BindResultLostEvent(attemptId: attemptId, pathEpoch: 0), 160);
      final query = singleEffect<QueryBindResultEffect>(queryEffects);
      expect(query.attemptId, attemptId);
      expect(query.path, NearbyPath.aware);
      expect(query.pathEpoch, 0);
      expect(query.pathHandle, handle);
      expect(query.leaseId, '9001');
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.binding);
      expect(coordinator.snapshot.target, isNull);

      final secondLoss = coordinator.apply(BindFailedEvent(attemptId: attemptId, pathEpoch: 0, responseLost: true), 170);
      expect(secondLoss.whereType<QueryBindResultEffect>(), isEmpty);
      expect(secondLoss.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
      expect(singleEffect<ReleasePathEffect>(secondLoss).pathHandle, handle);
      expect(secondLoss.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.bindFailed);
      expect(coordinator.snapshot.target, isNull);

      // A successful re-query result commits the single target.
      final coordinator2 = prepareBinding();
      final attemptId2 = coordinator2.snapshot.attempt!.attemptId;
      coordinator2.apply(BindResultLostEvent(attemptId: attemptId2, pathEpoch: 0), 160);
      final commit = coordinator2.apply(
        BindSucceededEvent(attemptId: attemptId2, pathEpoch: 0, leaseId: '9001', remoteHost: '10.0.0.2', remotePort: 53317),
        170,
      );
      expect(commit.whereType<CommitTargetEffect>(), hasLength(1));
      expect(coordinator2.snapshot.target!.path, NearbyPath.aware);
      expect(coordinator2.apply(BindSucceededEvent(attemptId: attemptId2, pathEpoch: 0, leaseId: '9001'), 171), isEmpty);
    });

    test('explicit bind failure does not query or fail over', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(72),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '901', remoteHost: '10.0.0.2', remotePort: 53317),
        140,
      );
      coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(16), expiresInMs: 60000), 150);
      final effects = coordinator.apply(BindFailedEvent(pathEpoch: 0, failure: NearbyFailure.identityMismatch), 160);
      expect(effects.whereType<QueryBindResultEffect>(), isEmpty);
      expect(effects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.identityMismatch);
      expect(coordinator.snapshot.target, isNull);
    });

    test('bind timeout at 60 s terminates without failover', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(73),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final accept = coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final handle = singleEffect<OpenPathEffect>(accept).pathHandle;
      coordinator.apply(
        LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '902', remoteHost: '10.0.0.2', remotePort: 53317),
        140,
      );
      coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket(17), expiresInMs: 60000), 150);
      // Bind deadline = 150 + 60000 = 60150.
      expect(coordinator.tick(60149).whereType<AttemptFailedEffect>(), isEmpty);
      final effects = coordinator.tick(60150);
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.timeout);
      expect(effects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
      expect(coordinator.snapshot.target, isNull);
    });
  });

  group('direction validation and receiver negotiation', () {
    test('receiver completes the happy path and emits one Grant and one target', () {
      final receiver = makeCoordinator(random: Random(74));
      final attemptId = newNearbyId(Random(75));
      final descriptor = descriptorWith(seed: 1, roles: allRoles, capabilities: allCaps);
      startIncomingAttempt(receiver, nowMs: 0, attemptId: attemptId, descriptor: descriptor);
      expect(receiver.snapshot.attempt!.localRole, kRoleReceive);
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.controlConnecting);

      final verifyEffects = verifyReceiver(receiver, nowMs: 10, attemptId: attemptId);
      expect(verifyEffects.whereType<RequestUserVerificationEffect>(), hasLength(1));
      expect(controlEffects(verifyEffects, NearbyControlType.confirm), hasLength(1));
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(receiver.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.aware, NearbyPath.direct]);

      final proposeEffects = receiver.apply(
        PathProposedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware),
        30,
      );
      expect(proposeEffects, hasLength(2));
      final accept = proposeEffects[0] as SendControlEffect;
      expect(accept.type, NearbyControlType.accept);
      expect(accept.path, NearbyPath.aware);
      expect(accept.pathEpoch, 0);
      final open = proposeEffects[1] as OpenPathEffect;
      expect(open.pathHandle, '$attemptId:aware:0');
      expect(open.localRole, kRoleReceive);
      expect(open.deadlineMs, 20030);
      expect(receiver.snapshot.attempt!.triedPaths, <NearbyPath>[NearbyPath.aware]);
      final handle = open.pathHandle;

      expect(
        receiver.apply(
          PathReadyEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware, port: 53317, address: '10.0.0.9'),
          40,
        ),
        isEmpty,
      );
      final linkEffects = receiver.apply(
        LinkReadyEvent(
          pathHandle: handle,
          path: NearbyPath.aware,
          pathEpoch: 0,
          leaseId: '555',
          remoteHost: '10.0.0.9',
          remotePort: 53317,
        ),
        50,
      );
      expect(linkEffects, hasLength(2));
      expect((linkEffects[0] as SendControlEffect).type, NearbyControlType.ready);
      final grant = linkEffects[1] as SendControlEffect;
      expect(grant.type, NearbyControlType.grant);
      expect(grant.path, NearbyPath.aware);
      expect(grant.pathEpoch, 0);
      expect(grant.expiresInMs, 60000);
      final ticket = grant.ticket!;
      expect(ticket, hasLength(43));
      expect(tryDecodeNearbyBase64Url(ticket), hasLength(32));
      expect(receiver.snapshot.attempt!.phase, NearbyPhase.binding);
      expect(receiver.snapshot.target, isNull);

      expect(
        receiver.apply(LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '555'), 51),
        isEmpty,
      );

      expect(receiver.apply(BindStartedEvent(attemptId: attemptId, pathEpoch: 0), 60), isEmpty);
      expect(receiver.snapshot.attempt!.bindingLocked, isTrue);
      final commitEffects = receiver.apply(
        BindSucceededEvent(
          attemptId: attemptId,
          pathEpoch: 0,
          leaseId: '555',
          remoteHost: '10.0.0.9',
          remotePort: 53317,
          reversePort: 53318,
        ),
        70,
      );
      final target = singleEffect<CommitTargetEffect>(commitEffects).target;
      expect(target.attemptId, attemptId);
      expect(target.path, NearbyPath.aware);
      expect(target.localRole, kRoleReceive);
      expect(target.leaseId, '555');
      expect(target.peerFingerprint, fpPeer);
      expect(target.remoteHost, '10.0.0.9');
      expect(target.remotePort, 53317);
      expect(target.reversePort, 53318);
      expect(receiver.snapshot.target, target);
      expect(
        receiver.apply(BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '555'), 71),
        isEmpty,
      );
    });

    test('sender rejects Propose as protocol error without path failover', () {
      final coordinator = makeCoordinator(random: Random(76));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final effects = coordinator.apply(PathProposedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      expect(effects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.accept), isEmpty);
      expect(controlEffects(effects, NearbyControlType.abort).single.failure, NearbyFailure.protocolError);
      expect(effects.whereType<CloseControlEffect>(), hasLength(1));
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(effects.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.protocolError);
    });

    test('receiver rejects Accept, Grant and LinkParameters directions as protocol errors', () {
      // Accept from peer is invalid on the receiver.
      final acceptReceiver = makeCoordinator(random: Random(79));
      final acceptId = newNearbyId(Random(80));
      startIncomingAttempt(acceptReceiver, nowMs: 0, attemptId: acceptId);
      verifyReceiver(acceptReceiver, nowMs: 10, attemptId: acceptId);
      final acceptEffects = acceptReceiver.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 30);
      expect(acceptEffects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(acceptEffects.whereType<CommitTargetEffect>(), isEmpty);

      // Grant received by the receiver is invalid.
      final grantReceiver = makeCoordinator(random: Random(81));
      final grantId = newNearbyId(Random(82));
      startIncomingAttempt(grantReceiver, nowMs: 0, attemptId: grantId);
      verifyReceiver(grantReceiver, nowMs: 10, attemptId: grantId);
      final grantEffects = grantReceiver.apply(PathGrantedEvent(pathEpoch: 0, ticket: testTicket()), 30);
      expect(grantEffects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);

      // LinkParameters for Aware must come from the receiver; receiving it on the receiver is invalid.
      final paramsReceiver = makeCoordinator(random: Random(83));
      final paramsId = newNearbyId(Random(84));
      startIncomingAttempt(paramsReceiver, nowMs: 0, attemptId: paramsId);
      verifyReceiver(paramsReceiver, nowMs: 10, attemptId: paramsId);
      final proposeEffects = paramsReceiver.apply(PathProposedEvent(attemptId: paramsId, pathEpoch: 0, path: NearbyPath.aware), 30);
      expect(proposeEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.grant), isEmpty);
      final paramEffects = paramsReceiver.apply(LinkParametersReceivedEvent(pathEpoch: 0, path: NearbyPath.aware), 40);
      expect(paramEffects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(paramEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.grant), isEmpty);
    });

    test('sender accepts Aware LinkParameters only from the receiver and rejects Direct parameters', () {
      final coordinator = makeCoordinator(random: Random(85));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      coordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final valid = coordinator.apply(LinkParametersReceivedEvent(pathEpoch: 0, path: NearbyPath.aware), 140);
      expect(valid, isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(coordinator.snapshot.attempt!.failure, isNull);

      // Direct path LinkParameters are never valid.
      final direct = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(86),
      );
      startSearch(direct, 0);
      observeCandidate(direct, generation: 1, nowMs: 10, displayName: 'Peer');
      final directCandidate = direct.snapshot.candidates.single;
      direct.apply(SelectCandidateEvent(candidateId: directCandidate.candidateId), 100);
      verifySender(direct, nowMs: 110);
      direct.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.direct), 130);
      final bad = direct.apply(LinkParametersReceivedEvent(pathEpoch: 0, path: NearbyPath.direct), 140);
      expect(bad.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(direct.snapshot.attempt!.failure, NearbyFailure.protocolError);
      expect(direct.snapshot.target, isNull);
    });

    test('Hotspot LinkParameters must come from the host side', () {
      // Receiver can host and sender can join: receiver is the expected host sender.
      final validCoordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapJoinHotspot,
        availablePaths: const <NearbyPath>{NearbyPath.hotspot},
        random: Random(87),
      );
      startSearch(validCoordinator, 0);
      observeCandidate(
        validCoordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(
          seed: 7,
          roles: kRoleReceive,
          capabilities: kCapGattControl | kCapHostHotspot,
        ),
        displayName: 'Peer',
      );
      final validCandidate = validCoordinator.snapshot.candidates.single;
      validCoordinator.apply(SelectCandidateEvent(candidateId: validCandidate.candidateId), 100);
      final validVerify = verifySender(validCoordinator, nowMs: 110);
      final propose = controlEffects(validVerify, NearbyControlType.propose).single;
      expect(propose.path, NearbyPath.hotspot);
      validCoordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.hotspot), 130);
      final validParams = validCoordinator.apply(LinkParametersReceivedEvent(pathEpoch: 0, path: NearbyPath.hotspot), 140);
      expect(validParams, isEmpty);
      expect(validCoordinator.snapshot.attempt!.failure, isNull);

      // Sender can host and receiver can only join: sender must send parameters, not receive them.
      final invalidCoordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapHostHotspot,
        availablePaths: const <NearbyPath>{NearbyPath.hotspot},
        random: Random(88),
      );
      startSearch(invalidCoordinator, 0);
      observeCandidate(
        invalidCoordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(
          seed: 8,
          roles: kRoleReceive,
          capabilities: kCapGattControl | kCapJoinHotspot,
        ),
        displayName: 'Peer',
      );
      final invalidCandidate = invalidCoordinator.snapshot.candidates.single;
      invalidCoordinator.apply(SelectCandidateEvent(candidateId: invalidCandidate.candidateId), 100);
      final invalidVerify = verifySender(invalidCoordinator, nowMs: 110);
      expect(controlEffects(invalidVerify, NearbyControlType.propose).single.path, NearbyPath.hotspot);
      invalidCoordinator.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.hotspot), 130);
      final invalidParams = invalidCoordinator.apply(LinkParametersReceivedEvent(pathEpoch: 0, path: NearbyPath.hotspot), 140);
      expect(invalidParams.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
    });

    test('sender rejects invalid Grant ticket and wrong path epoch answers', () {
      final coordinator = makeCoordinator(random: Random(89));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final badTicket = coordinator.apply(PathGrantedEvent(pathEpoch: 0, ticket: 'bad-ticket'), 130);
      expect(badTicket.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(coordinator.snapshot.target, isNull);

      final coordinator2 = makeCoordinator(random: Random(90));
      startSearch(coordinator2, 0);
      observeCandidate(coordinator2, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate2 = coordinator2.snapshot.candidates.single;
      coordinator2.apply(SelectCandidateEvent(candidateId: candidate2.candidateId), 100);
      verifySender(coordinator2, nowMs: 110);
      final wrongPath = coordinator2.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.direct), 130);
      expect(wrongPath.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.protocolError);
      expect(coordinator2.snapshot.target, isNull);
    });
  });

  group('T2 LAN priority and isolation fallback', () {
    test('LAN reachable candidate commits LAN target without wireless path or binding', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(91),
      );
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      coordinator.apply(
        LanReachabilityEvent(
          candidateId: candidate.candidateId,
          reachable: true,
          host: '192.168.1.50',
          port: 53317,
          networkGeneration: 1,
        ),
        20,
      );
      final selectEffects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(selectEffects).attemptId;
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.lan, NearbyPath.aware, NearbyPath.direct]);

      final effects = verifySender(coordinator, nowMs: 110);
      expect(effects.whereType<OpenPathEffect>(), isEmpty);
      expect(effects.whereType<BeginBindEffect>(), isEmpty);
      expect(controlEffects(effects, NearbyControlType.propose), isEmpty);
      expect(controlEffects(effects, NearbyControlType.grant), isEmpty);
      final commit = singleEffect<CommitTargetEffect>(effects);
      expect(commit.target.attemptId, attemptId);
      expect(commit.target.path, NearbyPath.lan);
      expect(commit.target.leaseId, '');
      expect(commit.target.peerFingerprint, fpPeer);
      expect(commit.target.localRole, kRoleSend);
      expect(commit.target.remoteHost, '192.168.1.50');
      expect(commit.target.remotePort, 53317);
      expect(commit.target.pathEpoch, 0);
      final lanReady = controlEffects(effects, NearbyControlType.ready).single;
      expect(lanReady.path, NearbyPath.lan);
      expect(lanReady.pathEpoch, 0);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
      expect(coordinator.snapshot.attempt!.targetCommitted, isTrue);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });

    test('LAN isolation falls back Aware timeout to Direct and restored LAN wins again', () {
      // First run: LAN probe failed, Aware accepted then timed out, Direct succeeds before binding.
      final isolated = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(92),
      );
      startSearch(isolated, 0);
      final candidate = observeCandidate(isolated, generation: 1, nowMs: 10, displayName: 'Peer');
      final select = isolated.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(select).attemptId;
      expect(isolated.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.aware, NearbyPath.direct]);
      final verify = verifySender(isolated, nowMs: 110);
      expect(controlEffects(verify, NearbyControlType.propose).single.path, NearbyPath.aware);
      final accept = isolated.apply(PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final awareHandle = singleEffect<OpenPathEffect>(accept).pathHandle;
      final failed = isolated.apply(
        LinkFailedEvent(pathHandle: awareHandle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      expect(failed.whereType<BeginBindEffect>(), isEmpty);
      final released = isolated.apply(PathReleasedEvent(pathHandle: awareHandle), 150);
      expect(controlEffects(released, NearbyControlType.propose), isEmpty);
      expect(controlEffects(released, NearbyControlType.released), hasLength(1));
      final peerReleased = isolated.apply(
        ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
        151,
      );
      expect(controlEffects(peerReleased, NearbyControlType.propose).single.path, NearbyPath.direct);
      final directAccept = isolated.apply(PathAcceptedEvent(pathEpoch: 1, path: NearbyPath.direct), 160);
      final directHandle = singleEffect<OpenPathEffect>(directAccept).pathHandle;
      isolated.apply(
        LinkReadyEvent(pathHandle: directHandle, path: NearbyPath.direct, pathEpoch: 1, leaseId: '321', remoteHost: '10.0.0.7', remotePort: 53317),
        170,
      );
      isolated.apply(PathReadyEvent(pathEpoch: 1, path: NearbyPath.direct, port: 53317, address: '10.0.0.7'), 171);
      final beginBind = isolated.apply(PathGrantedEvent(pathEpoch: 1, ticket: testTicket(18), expiresInMs: 60000), 180);
      expect(beginBind.whereType<BeginBindEffect>(), hasLength(1));
      final commit = isolated.apply(
        BindSucceededEvent(attemptId: attemptId, pathEpoch: 1, leaseId: '321', remoteHost: '10.0.0.7', remotePort: 53317),
        190,
      );
      final target = singleEffect<CommitTargetEffect>(commit).target;
      expect(target.path, NearbyPath.direct);
      expect(target.pathEpoch, 1);
      expect(target.leaseId, '321');
      expect(isolated.snapshot.lastFailure, isNull);

      // Second run: LAN recovers before selection and is preferred again.
      final restored = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(93),
      );
      startSearch(restored, 0);
      final restoredCandidate = observeCandidate(restored, generation: 1, nowMs: 10, displayName: 'Peer');
      restored.apply(
        LanReachabilityEvent(
          candidateId: restoredCandidate.candidateId,
          reachable: true,
          host: '192.168.1.51',
          port: 53318,
          networkGeneration: 2,
        ),
        20,
      );
      restored.apply(SelectCandidateEvent(candidateId: restoredCandidate.candidateId), 100);
      final restoredEffects = verifySender(restored, nowMs: 110);
      final restoredCommit = singleEffect<CommitTargetEffect>(restoredEffects);
      expect(restoredCommit.target.path, NearbyPath.lan);
      expect(restoredCommit.target.remoteHost, '192.168.1.51');
      expect(restoredCommit.target.remotePort, 53318);
      expect(restored.snapshot.attempt!.triedPaths, <NearbyPath>[NearbyPath.lan]);
      expect(restoredEffects.whereType<OpenPathEffect>(), isEmpty);
      expect(restoredEffects.whereType<BeginBindEffect>(), isEmpty);
    });
  });

  group('T4 identity, busy and stale isolation', () {
    test('second incoming attempt while active is rejected as busy without touching the active attempt', () {
      final coordinator = makeCoordinator(random: Random(94));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      verifySender(coordinator, nowMs: 110);
      final thirdAttemptId = newNearbyId(Random(95));

      final effects = coordinator.apply(
        IncomingAttemptEvent(
          attemptId: thirdAttemptId,
          rid: descriptorWith(seed: 9).rid,
          remoteRoles: allRoles,
          remoteCapabilities: allCaps,
          controlTransportId: 'third-ctrl',
        ),
        200,
      );
      final reject = singleEffect<RejectIncomingAttemptEffect>(effects);
      expect(reject.remoteAttemptId, thirdAttemptId);
      expect(reject.reason, NearbyFailure.busy);
      expect(coordinator.snapshot.attempt!.attemptId, attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      expect(coordinator.snapshot.attempt!.peerFingerprint, fpPeer);
      expect(coordinator.snapshot.target, isNull);

      final peerEffects = coordinator.apply(
        PeerAttemptObservedEvent(
          peerAttemptId: newNearbyId(Random(96)),
          peerFingerprint: fpThird,
          initiatedByPeer: true,
        ),
        210,
      );
      expect(singleEffect<RejectIncomingAttemptEffect>(peerEffects).reason, NearbyFailure.busy);
      expect(coordinator.snapshot.attempt!.attemptId, attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
    });

    test('changed certificate on the same control attempt terminates with identityMismatch', () {
      final coordinator = makeCoordinator(random: Random(97));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      verifySender(coordinator, nowMs: 110);
      final effects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeerB), 200);
      expect(effects, hasLength(4));
      expect((effects[0] as SendControlEffect).type, NearbyControlType.reject);
      expect((effects[0] as SendControlEffect).failure, NearbyFailure.identityMismatch);
      expect(effects[1], isA<CloseControlEffect>());
      expect((effects[2] as AttemptFailedEffect).failure, NearbyFailure.identityMismatch);
      expect(effects[3], isA<EndEntranceRestrictionEffect>());
      expect(effects.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.target, isNull);
    });
  });
}
