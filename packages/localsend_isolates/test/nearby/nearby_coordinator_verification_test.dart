import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('selection and path order', () {
    test('selecting a candidate creates the unique attempt with ordered paths and control transports', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct, NearbyPath.appleP2p, NearbyPath.hotspot},
        random: Random(31),
      );
      startSearch(coordinator, 0);
      final descriptor = descriptorWith(seed: 1, roles: allRoles, capabilities: allCaps);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-h',
          descriptor: descriptor,
          displayName: 'Peer',
        ),
        10,
      );
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.aware,
          sourceHandle: 'aware-h',
          descriptor: descriptor,
          displayName: 'Peer',
        ),
        11,
      );
      final candidate = coordinator.snapshot.candidates.single;
      coordinator.apply(LanReachabilityEvent(candidateId: candidate.candidateId, reachable: true), 20);

      final effects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      expect(effects.first, isA<BeginEntranceRestrictionEffect>());
      expect((effects.first as BeginEntranceRestrictionEffect).reason, 'selectDirectControl');
      final connect = singleEffect<ConnectControlEffect>(effects);
      expect(connect.attemptId, hasLength(22));
      expect(connect.candidateId, candidate.candidateId);
      expect(connect.transports, <NearbyControlTransport>[
        NearbyControlTransport.bleGatt,
        NearbyControlTransport.awareMessage,
        NearbyControlTransport.directTcp,
        NearbyControlTransport.managedStream,
      ]);
      expect(connect.sourceHandles[NearbySource.ble], <String>['ble-h']);
      expect(connect.sourceHandles[NearbySource.aware], <String>['aware-h']);
      expect(connect.deadlineMs, 20100);

      final attempt = coordinator.snapshot.attempt!;
      expect(attempt.attemptId, connect.attemptId);
      expect(attempt.candidateId, candidate.candidateId);
      expect(attempt.rid, descriptor.rid);
      expect(attempt.localRoles, allRoles);
      expect(attempt.remoteRoles, allRoles);
      expect(attempt.localCapabilities, allCaps);
      expect(attempt.remoteCapabilities, allCaps);
      expect(attempt.peerFingerprint, isNull);
      expect(attempt.peerVerified, isFalse);
      expect(attempt.rememberedPeer, isFalse);
      expect(attempt.phase, NearbyPhase.controlConnecting);
      expect(attempt.path, isNull);
      expect(attempt.pathEpoch, 0);
      expect(attempt.pathHandle, isNull);
      expect(attempt.leaseId, isNull);
      expect(attempt.failure, isNull);
      expect(attempt.localRole, kRoleSend);
      expect(attempt.pathOrder, <NearbyPath>[
        NearbyPath.lan,
        NearbyPath.aware,
        NearbyPath.direct,
        NearbyPath.appleP2p,
        NearbyPath.hotspot,
      ]);
      expect(attempt.triedPaths, isEmpty);
      expect(attempt.bindingLocked, isFalse);
      expect(attempt.targetCommitted, isFalse);
      expect(coordinator.snapshot.target, isNull);
      expect(coordinator.snapshot.restrictedEntrance, isTrue);
    });

    test('path order is the capability intersection gated by availablePaths', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct, NearbyPath.appleP2p, NearbyPath.hotspot},
        random: Random(32),
      );
      startSearch(coordinator, 0);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'h',
          descriptor: descriptorWith(
            seed: 2,
            roles: kRoleReceive,
            capabilities: kCapGattControl | kCapAwareControl | kCapDirect | kCapHostHotspot,
          ),
          displayName: 'Peer',
        ),
        10,
      );
      final candidate = coordinator.snapshot.candidates.single;
      final effects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final connect = singleEffect<ConnectControlEffect>(effects);
      expect(connect.transports, <NearbyControlTransport>[
        NearbyControlTransport.bleGatt,
        NearbyControlTransport.awareMessage,
        NearbyControlTransport.directTcp,
      ]);
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.direct, NearbyPath.hotspot]);
    });

    test('selecting without a shared control transport fails immediately as unsupported', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapAwareData,
        availablePaths: const <NearbyPath>{NearbyPath.aware},
        random: Random(33),
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, descriptor: descriptorWith(seed: 3), displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final effects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final failed = singleEffect<AttemptFailedEffect>(effects);
      expect(failed.failure, NearbyFailure.unsupported);
      expect(effects.whereType<ConnectControlEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.unsupported);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.unsupported);
    });

    test('no shared data path fails with noSharedPath only after verification and confirmation', () {
      final coordinator = makeCoordinator(random: Random(34));
      startSearch(coordinator, 0);
      observeCandidate(
        coordinator,
        generation: 1,
        nowMs: 10,
        descriptor: descriptorWith(seed: 4, roles: kRoleReceive, capabilities: kCapGattControl | kCapHostHotspot),
        displayName: 'BLE only',
      );
      final candidate = coordinator.snapshot.candidates.single;
      final selectEffects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      final attemptId = singleEffect<ConnectControlEffect>(selectEffects).attemptId;
      expect(coordinator.snapshot.attempt!.pathOrder, isEmpty);

      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final verifyEffects = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 120);
      expect(controlEffects(verifyEffects, NearbyControlType.confirm), hasLength(1));
      expect(verifyEffects.whereType<AttemptFailedEffect>(), isEmpty);

      final confirmEffects = coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 130);
      expect(controlEffects(confirmEffects, NearbyControlType.propose), isEmpty);
      expect(controlEffects(confirmEffects, NearbyControlType.abort).single.failure, NearbyFailure.noSharedPath);
      expect(confirmEffects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.noSharedPath);
      expect(confirmEffects.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.failed);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.noSharedPath);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.noSharedPath);
      expect(coordinator.snapshot.target, isNull);
    });
  });

  group('control verification', () {
    test('unknown certificate waits for user verification and leaks no path negotiation early', () {
      final coordinator = makeCoordinator(random: Random(35));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;

      final connectedEffects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 200);
      final verification = singleEffect<RequestUserVerificationEffect>(connectedEffects);
      expect(verification.attemptId, attemptId);
      expect(verification.peerFingerprint, fpPeer);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.snapshot.attempt!.peerVerified, isFalse);
      expect(coordinator.snapshot.attempt!.peerFingerprint, fpPeer);

      // Path negotiation, parameters, grants and bind callbacks are ignored before verification.
      final preVerifyEvents = <NearbyEvent>[
        PathProposedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware),
        PathAcceptedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware),
        LinkParametersReceivedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware),
        PathReadyEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.aware, port: 53317),
        PathGrantedEvent(attemptId: attemptId, pathEpoch: 0, ticket: testTicket(), expiresInMs: 60000),
        BindStartedEvent(attemptId: attemptId, pathEpoch: 0),
        BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '1'),
        BindResultLostEvent(attemptId: attemptId, pathEpoch: 0),
        PrepareStartedEvent(attemptId: attemptId),
      ];
      for (final event in preVerifyEvents) {
        final effects = coordinator.apply(event, 210);
        expect(effects, isEmpty, reason: 'event $event must be ignored before verification');
      }
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.snapshot.attempt!.path, isNull);
      expect(coordinator.snapshot.attempt!.bindingLocked, isFalse);
      expect(coordinator.snapshot.target, isNull);

      final acceptEffects = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 300);
      expect(controlEffects(acceptEffects, NearbyControlType.confirm), hasLength(1));
      expect(controlEffects(acceptEffects, NearbyControlType.propose), isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.snapshot.attempt!.peerVerified, isTrue);
      expect(coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 301), isEmpty);

      final peerConfirmEffects = coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 310);
      final propose = controlEffects(peerConfirmEffects, NearbyControlType.propose).single;
      expect(propose.path, NearbyPath.aware);
      expect(propose.pathEpoch, 0);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
    });

    test('remote confirm arriving before local accept waits for local verification', () {
      final coordinator = makeCoordinator(random: Random(36));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final earlyConfirm = coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 120);
      expect(earlyConfirm, isEmpty);
      final acceptEffects = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 130);
      expect(controlEffects(acceptEffects, NearbyControlType.confirm), hasLength(1));
      expect(controlEffects(acceptEffects, NearbyControlType.propose).single.path, NearbyPath.aware);
    });

    test('local rejection sends Reject and terminates without trying paths', () {
      final coordinator = makeCoordinator(random: Random(37));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final effects = coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: false), 120);
      expect(effects, hasLength(4));
      final reject = effects[0] as SendControlEffect;
      expect(reject.type, NearbyControlType.reject);
      expect(reject.failure, NearbyFailure.rejected);
      expect(effects[1], isA<CloseControlEffect>());
      expect((effects[2] as AttemptFailedEffect).failure, NearbyFailure.rejected);
      expect(effects[3], isA<EndEntranceRestrictionEffect>());
      expect(effects.whereType<CommitTargetEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.rejected);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.rejected);
      // Late callbacks cannot revive the attempt.
      expect(coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), 130), isEmpty);
      expect(coordinator.apply(BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '1'), 140), isEmpty);
      expect(coordinator.snapshot.target, isNull);
    });

    test('remote rejection terminates with rejected', () {
      final coordinator = makeCoordinator(random: Random(38));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final attemptId = singleEffect<ConnectControlEffect>(
        coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100),
      ).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 120);
      final effects = coordinator.apply(PeerRejectedEvent(attemptId: attemptId, reason: 'no'), 130);
      expect(effects.whereType<SendControlEffect>(), isEmpty);
      expect(effects.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.rejected);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.rejected);
    });

    test('user confirmation times out at 90 s and sends Reject', () {
      final coordinator = makeCoordinator(random: Random(39));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 1000);
      final beforeTimeout = coordinator.tick(90999);
      expect(beforeTimeout.whereType<AttemptFailedEffect>(), isEmpty);
      expect(beforeTimeout.whereType<SendControlEffect>(), isEmpty);
      final effects = coordinator.tick(91000);
      expect(effects, hasLength(4));
      final reject = effects[0] as SendControlEffect;
      expect(reject.type, NearbyControlType.reject);
      expect(reject.failure, NearbyFailure.timeout);
      expect(effects[1], isA<CloseControlEffect>());
      expect((effects[2] as AttemptFailedEffect).failure, NearbyFailure.timeout);
      expect(effects[3], isA<EndEntranceRestrictionEffect>());
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.timeout);
    });

    test('control connection times out at 20 s', () {
      final coordinator = makeCoordinator(random: Random(40));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final beforeTimeout = coordinator.tick(20099);
      expect(beforeTimeout.whereType<AttemptFailedEffect>(), isEmpty);
      final effects = coordinator.tick(20100);
      final failed = singleEffect<AttemptFailedEffect>(effects);
      expect(failed.failure, NearbyFailure.timeout);
      expect(effects.whereType<CloseControlEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.timeout);
      expect(coordinator.snapshot.lastFailure, NearbyFailure.timeout);
      // A late handshake cannot revive the attempt.
      expect(coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 20101), isEmpty);
    });
  });

  group('remembered peers and trust changes', () {
    test('remembered fingerprint confirms directly without user verification', () {
      final coordinator = makeCoordinator(random: Random(41), rememberedFingerprints: <String>{fpPeer});
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final effects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      expect(effects, hasLength(1));
      expect((effects.single as SendControlEffect).type, NearbyControlType.confirm);
      expect(effects.whereType<RequestUserVerificationEffect>(), isEmpty);
      final attempt = coordinator.snapshot.attempt!;
      expect(attempt.rememberedPeer, isTrue);
      expect(attempt.peerVerified, isTrue);
      expect(attempt.phase, NearbyPhase.linking);
      final peerConfirm = coordinator.apply(PeerConfirmedEvent(), 120);
      expect(controlEffects(peerConfirm, NearbyControlType.propose).single.path, NearbyPath.aware);
    });

    test('remembered lookup callback is honored', () {
      final coordinator = makeCoordinator(
        random: Random(42),
        isRememberedFingerprint: (fingerprint) => fingerprint == fpPeer,
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final effects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      expect(controlEffects(effects, NearbyControlType.confirm), hasLength(1));
      expect(effects.whereType<RequestUserVerificationEffect>(), isEmpty);
    });

    test('remembered expected fingerprint mismatch stops with identityMismatch and no failover', () {
      final coordinator = makeCoordinator(
        random: Random(43),
        rememberedFingerprintFor: (_) => fpPeer,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
      );
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100));
      final effects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeerB), 110);
      expect(effects, hasLength(4));
      final reject = effects[0] as SendControlEffect;
      expect(reject.type, NearbyControlType.reject);
      expect(reject.failure, NearbyFailure.identityMismatch);
      expect(effects[1], isA<CloseControlEffect>());
      expect((effects[2] as AttemptFailedEffect).failure, NearbyFailure.identityMismatch);
      expect(effects[3], isA<EndEntranceRestrictionEffect>());
      expect(effects.whereType<RequestUserVerificationEffect>(), isEmpty);
      expect(effects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose), isEmpty);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.identityMismatch);
      expect(coordinator.snapshot.target, isNull);
    });

    test('a changed certificate after previous verification never auto-confirms', () {
      final coordinator = makeCoordinator(random: Random(44));
      startSearch(coordinator, 0);
      observeCandidate(coordinator, generation: 1, nowMs: 10, displayName: 'Peer');
      final candidate = coordinator.snapshot.candidates.single;
      final firstId = singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100)).attemptId;
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final verifyEffects = coordinator.apply(UserVerificationResultEvent(attemptId: firstId, accepted: true, remember: true), 120);
      expect(verifyEffects.whereType<RememberPeerEffect>().single.peerFingerprint, fpPeer);
      coordinator.apply(PeerConfirmedEvent(attemptId: firstId), 130);
      coordinator.apply(CancelAttemptEvent(attemptId: firstId), 140);

      // Same remembered peer confirms directly on the next selection.
      final secondEffects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 200);
      final secondConnect = singleEffect<ConnectControlEffect>(secondEffects);
      final secondId = secondConnect.attemptId;
      expect(secondId, isNot(firstId));
      final directConfirm = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 210);
      expect(controlEffects(directConfirm, NearbyControlType.confirm), hasLength(1));
      expect(directConfirm.whereType<RequestUserVerificationEffect>(), isEmpty);

      // Trust revocation forgets the fingerprint and terminates the active attempt.
      final revoked = coordinator.apply(TrustRevokedEvent(fingerprint: fpPeer), 220);
      expect(revoked.whereType<ForgetRememberedPeerEffect>().single.peerFingerprint, fpPeer);
      expect(controlEffects(revoked, NearbyControlType.abort).single.failure, NearbyFailure.identityMismatch);
      expect(revoked.whereType<AttemptFailedEffect>().single.failure, NearbyFailure.identityMismatch);
      expect(coordinator.snapshot.attempt!.failure, NearbyFailure.identityMismatch);

      // After revocation even the old certificate requires user verification again.
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 300));
      final third = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 310);
      expect(third.whereType<RequestUserVerificationEffect>(), hasLength(1));
      expect(third.whereType<SendControlEffect>(), isEmpty);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.snapshot.attempt!.rememberedPeer, isFalse);

      // A different certificate also stays in verification (no silent overwrite).
      coordinator.apply(CancelAttemptEvent(), 320);
      singleEffect<ConnectControlEffect>(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 330));
      final changed = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeerB), 340);
      expect(changed.whereType<RequestUserVerificationEffect>().single.peerFingerprint, fpPeerB);
      expect(changed.whereType<SendControlEffect>(), isEmpty);
    });

    test('trust revocation with no active attempt only forgets', () {
      final coordinator = makeCoordinator(random: Random(45), rememberedFingerprints: <String>{fpPeer});
      final effects = coordinator.apply(TrustRevokedEvent(fingerprint: fpPeer), 10);
      expect(effects, hasLength(1));
      expect(effects.single, isA<ForgetRememberedPeerEffect>());
    });
  });
}
