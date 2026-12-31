import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

class _InvariantTracker {
  final Set<String> openHandles = <String>{};
  final Map<String, int> commitsByAttempt = <String, int>{};
  final Map<String, int> beginsByAttempt = <String, int>{};
  final Map<String, Set<NearbyPath>> proposedPathsByAttempt = <String, Set<NearbyPath>>{};
  final List<NearbyEffect> allEffects = <NearbyEffect>[];

  void absorb(List<NearbyEffect> effects) {
    allEffects.addAll(effects);
    for (final effect in effects) {
      switch (effect) {
        case OpenPathEffect():
          expect(openHandles, isEmpty, reason: 'at most one temporary path may be open/applying at a time');
          openHandles.add(effect.pathHandle);
        case ReleasePathEffect():
          final handle = effect.pathHandle;
          if (handle != null) openHandles.remove(handle);
        case CommitTargetEffect():
          final count = (commitsByAttempt[effect.target.attemptId] ?? 0) + 1;
          commitsByAttempt[effect.target.attemptId] = count;
          expect(count, 1, reason: 'each attempt may commit at most one session target');
        case BeginBindEffect():
          beginsByAttempt[effect.attemptId] = (beginsByAttempt[effect.attemptId] ?? 0) + 1;
          expect(beginsByAttempt[effect.attemptId], 1, reason: 'bind request is sent at most once per attempt');
        case SendControlEffect():
          if (effect.type == NearbyControlType.propose) {
            final paths = proposedPathsByAttempt.putIfAbsent(effect.attemptId, () => <NearbyPath>{});
            if (effect.path != null) {
              expect(paths.add(effect.path!), isTrue, reason: 'each path is proposed at most once per attempt');
            }
          }
        default:
          break;
      }
    }
  }
}

void _applyShuffled(
  List<NearbyEvent> events,
  Random random,
  int baseTime,
  void Function(NearbyEvent event, int nowMs) applyOne,
) {
  final shuffled = List<NearbyEvent>.of(events)..shuffle(random);
  for (var i = 0; i < shuffled.length; i++) {
    applyOne(shuffled[i], baseTime + i);
  }
}

void main() {
  test('deterministic out-of-order replay preserves one commit, one open path and generation isolation', () {
    for (var seed = 0; seed < 12; seed++) {
      final coordinator = makeCoordinator(random: Random(1000 + seed));
      final shuffle = Random(seed);
      final tracker = _InvariantTracker();

      void applyOne(NearbyEvent event, int nowMs) {
        final beforeGeneration = coordinator.snapshot.generation;
        final beforeAttemptId = coordinator.snapshot.attempt?.attemptId;
        final beforeTarget = coordinator.snapshot.target;
        final effects = coordinator.apply(event, nowMs);
        tracker.absorb(effects);
        if (event is ObservationReceivedEvent && event.generation != beforeGeneration) {
          expect(coordinator.snapshot.generation, beforeGeneration);
          expect(coordinator.snapshot.attempt?.attemptId, beforeAttemptId, reason: 'old generation cannot change the selected attempt');
          expect(coordinator.snapshot.target, beforeTarget, reason: 'old generation cannot change the committed target');
        }
      }

      // G1: independent discovery windows.
      _applyShuffled(
        <NearbyEvent>[const SearchRequestedEvent(), const AdvertisingRequestedEvent()],
        shuffle,
        0,
        applyOne,
      );

      // G2: compatible observations for Target plus a conflicting display name, shuffled.
      final targetDescriptor = descriptorWith(seed: 1, roles: allRoles, capabilities: allCaps);
      _applyShuffled(
        <NearbyEvent>[
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.ble,
            sourceHandle: 'ble-target',
            descriptor: targetDescriptor,
            displayName: 'Target',
            rssi: -40,
          ),
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.aware,
            sourceHandle: 'aware-target',
            descriptor: targetDescriptor,
            displayName: 'Target',
            rssi: -50,
          ),
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.direct,
            sourceHandle: 'direct-target',
            descriptor: targetDescriptor,
            displayName: 'Target',
            rssi: -55,
          ),
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.direct,
            sourceHandle: 'direct-other',
            descriptor: targetDescriptor,
            displayName: 'Other',
          ),
        ],
        shuffle,
        10,
        applyOne,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));
      final targetBeforeRefresh = coordinator.snapshot.candidates.firstWhere((candidate) => candidate.displayName == 'Target');
      expect(targetBeforeRefresh.observations, hasLength(3));

      // G3: refresh to generation 2 and observe a third candidate.
      applyOne(const SearchRequestedEvent(), 40);
      applyOne(
        ObservationReceivedEvent(
          generation: 2,
          source: NearbySource.ble,
          sourceHandle: 'gen2-peer',
          descriptor: descriptorWith(seed: 2, roles: kRoleReceive, capabilities: allCaps),
          displayName: 'Gen2',
        ),
        45,
      );
      expect(coordinator.snapshot.candidates, hasLength(3));
      expect(coordinator.snapshot.generation, 2);

      // G4: select Target (from the previous generation's still-valid observations).
      final target = coordinator.snapshot.candidates.firstWhere((candidate) => candidate.displayName == 'Target');
      applyOne(SelectCandidateEvent(candidateId: target.candidateId), 100);
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.controlConnecting);

      // G5: handshake, duplicate handshake, corrupted bytes, old-generation observation and busy third party.
      final thirdAttemptId = newNearbyId(Random(500 + seed));
      _applyShuffled(
        <NearbyEvent>[
          const ControlConnectedEvent(peerFingerprint: fpPeer),
          const ControlConnectedEvent(peerFingerprint: fpPeer),
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.direct,
            sourceHandle: 'late-gen1',
            descriptor: descriptorWith(seed: 3, roles: kRoleReceive, capabilities: allCaps),
            displayName: 'LateOld',
          ),
          const RawObservationReceivedEvent(
            generation: 2,
            source: NearbySource.ble,
            sourceHandle: 'corrupt',
            descriptorBytes: <int>[1, 3],
          ),
          IncomingAttemptEvent(
            attemptId: thirdAttemptId,
            rid: descriptorWith(seed: 4).rid,
            remoteRoles: allRoles,
            remoteCapabilities: allCaps,
            controlTransportId: 'third-ctrl',
          ),
        ],
        shuffle,
        110,
        applyOne,
      );
      expect(coordinator.snapshot.attempt!.attemptId, attemptId);
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);
      expect(coordinator.snapshot.candidates, hasLength(3));
      expect(
        coordinator.snapshot.candidates.any((candidate) => candidate.observations.any((observation) => observation.sourceHandle == 'late-gen1')),
        isFalse,
      );

      // G6: local accept and remote confirm may arrive in either order.
      _applyShuffled(
        <NearbyEvent>[
          UserVerificationResultEvent(attemptId: attemptId, accepted: true, remember: true),
          PeerConfirmedEvent(attemptId: attemptId),
        ],
        shuffle,
        130,
        applyOne,
      );
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.linking);
      final proposes = tracker.allEffects.whereType<SendControlEffect>().where((effect) => effect.type == NearbyControlType.propose).toList();
      expect(proposes, hasLength(1));
      expect(proposes.single.path, NearbyPath.aware);
      expect(proposes.single.pathEpoch, 0);

      // G7: receive Accept and open the first path.
      applyOne(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 150);
      final openedHandles = tracker.allEffects.whereType<OpenPathEffect>().toList();
      expect(openedHandles, hasLength(1));
      final handle = openedHandles.single.pathHandle;

      // G8: LinkReady, remote Ready, Grant and duplicate LinkReady in any order.
      final ticket = testTicket(seed + 1);
      _applyShuffled(
        <NearbyEvent>[
          LinkReadyEvent(
            pathHandle: handle,
            path: NearbyPath.aware,
            pathEpoch: 0,
            leaseId: '9001',
            remoteHost: '10.0.0.2',
            remotePort: 53317,
            reversePort: 53318,
            expiresAtMs: 120000,
          ),
          LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '9001'),
          const PathReadyEvent(pathEpoch: 0, path: NearbyPath.aware, port: 53317, address: '10.0.0.2'),
          PathGrantedEvent(pathEpoch: 0, ticket: ticket, expiresInMs: 60000),
        ],
        shuffle,
        160,
        applyOne,
      );
      expect(tracker.beginsByAttempt[attemptId], 1);
      expect(
        tracker.allEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.ready),
        hasLength(1),
      );

      // G9: commit, duplicates, stale callbacks and old-generation observation in any order.
      _applyShuffled(
        <NearbyEvent>[
          BindSucceededEvent(
            attemptId: attemptId,
            pathEpoch: 0,
            leaseId: '9001',
            remoteHost: '10.0.0.2',
            remotePort: 53317,
            reversePort: 53318,
            expiresAtMs: 120000,
          ),
          BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: '9001'),
          LinkReadyEvent(pathHandle: handle, path: NearbyPath.aware, pathEpoch: 0, leaseId: '9001'),
          const LinkReadyEvent(pathHandle: 'stale-handle', path: NearbyPath.aware, pathEpoch: 0, leaseId: 'stale'),
          ObservationReceivedEvent(
            generation: 1,
            source: NearbySource.ble,
            sourceHandle: 'late-again',
            descriptor: descriptorWith(seed: 5),
            displayName: 'LateAgain',
          ),
          PeerConfirmedEvent(attemptId: attemptId),
        ],
        shuffle,
        200,
        applyOne,
      );
      expect(tracker.commitsByAttempt[attemptId], 1);
      final committed = coordinator.snapshot.target!;
      expect(committed.attemptId, attemptId);
      expect(committed.path, NearbyPath.aware);
      expect(committed.leaseId, '9001');
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.ready);

      // G10: completion releases the path; late release receipt clears isolation.
      applyOne(SessionCompletedEvent(attemptId: attemptId), 300);
      expect(coordinator.snapshot.target, isNull);
      expect(tracker.openHandles, isEmpty);
      applyOne(const AdvertisingStoppedEvent(), 305);
      applyOne(PathReleasedEvent(pathHandle: handle), 310);
      expect(coordinator.snapshot.restrictedEntrance, isFalse);
      expect(tracker.commitsByAttempt[attemptId], 1);
      expect(
        tracker.allEffects.whereType<CommitTargetEffect>(),
        hasLength(1),
        reason: 'seed $seed must produce exactly one committed target',
      );
      expect(tracker.allEffects.whereType<ReleasePathEffect>().where((effect) => effect.pathHandle == handle), hasLength(1));
    }
  });

  test('deterministic failover replay tolerates stale and reordered callbacks', () {
    for (var seed = 0; seed < 8; seed++) {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(2000 + seed),
      );
      final shuffle = Random(100 + seed);
      final tracker = _InvariantTracker();

      void applyOne(NearbyEvent event, int nowMs) {
        tracker.absorb(coordinator.apply(event, nowMs));
      }

      applyOne(const SearchRequestedEvent(), 0);
      applyOne(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'peer',
          descriptor: descriptorWith(seed: 1),
          displayName: 'Peer',
        ),
        10,
      );
      final candidate = coordinator.snapshot.candidates.single;
      applyOne(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
      applyOne(const ControlConnectedEvent(peerFingerprint: fpPeer), 110);
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      applyOne(UserVerificationResultEvent(attemptId: attemptId, accepted: true), 120);
      applyOne(PeerConfirmedEvent(attemptId: attemptId), 121);
      expect(coordinator.snapshot.attempt!.path, NearbyPath.aware);
      expect(coordinator.snapshot.attempt!.pathEpoch, 0);

      applyOne(const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware), 130);
      final awareHandle = tracker.allEffects.whereType<OpenPathEffect>().single.pathHandle;
      applyOne(
        LinkFailedEvent(pathHandle: awareHandle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.timeout),
        140,
      );
      expect(tracker.openHandles, isEmpty);
      expect(coordinator.snapshot.attempt!.pathEpoch, 0);

      // Shuffle release receipt with stale old-epoch answers and late callbacks.
      _applyShuffled(
        <NearbyEvent>[
          PathReleasedEvent(pathHandle: awareHandle),
          ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0, reason: 'timeout'),
          const PathReleasedEvent(pathHandle: 'unknown-handle'),
          const PathAcceptedEvent(pathEpoch: 0, path: NearbyPath.aware),
          LinkReadyEvent(pathHandle: awareHandle, path: NearbyPath.aware, pathEpoch: 0, leaseId: 'stale'),
          LinkFailedEvent(pathHandle: awareHandle, path: NearbyPath.aware, pathEpoch: 0, failure: NearbyFailure.linkFailed),
        ],
        shuffle,
        150,
        applyOne,
      );
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathHandle, isNull);
      expect(
        tracker.allEffects.whereType<SendControlEffect>().where(
          (effect) => effect.type == NearbyControlType.propose && effect.path == NearbyPath.direct,
        ),
        hasLength(1),
      );
      expect(tracker.openHandles, isEmpty);

      applyOne(const PathAcceptedEvent(pathEpoch: 1, path: NearbyPath.direct), 200);
      final directHandle = coordinator.snapshot.attempt!.pathHandle!;
      expect(tracker.openHandles, <String>{directHandle});

      // Shuffle old-epoch bind/link callbacks while the Direct path is being prepared.
      _applyShuffled(
        <NearbyEvent>[
          BindSucceededEvent(attemptId: attemptId, pathEpoch: 0, leaseId: 'old-lease'),
          BindResultLostEvent(attemptId: attemptId, pathEpoch: 0),
          LinkReadyEvent(pathHandle: awareHandle, path: NearbyPath.aware, pathEpoch: 0, leaseId: 'stale'),
          const PathReadyEvent(pathEpoch: 0, path: NearbyPath.aware, port: 53317),
          const PathGrantedEvent(pathEpoch: 0, ticket: 'old-ticket'),
        ],
        shuffle,
        210,
        applyOne,
      );
      expect(coordinator.snapshot.attempt!.path, NearbyPath.direct);
      expect(coordinator.snapshot.attempt!.pathEpoch, 1);
      expect(coordinator.snapshot.attempt!.pathHandle, directHandle);
      expect(coordinator.snapshot.target, isNull);
      expect(tracker.commitsByAttempt[attemptId], isNull);

      applyOne(
        LinkReadyEvent(
          pathHandle: directHandle,
          path: NearbyPath.direct,
          pathEpoch: 1,
          leaseId: '77',
          remoteHost: '10.0.0.3',
          remotePort: 53317,
        ),
        230,
      );
      applyOne(const PathReadyEvent(pathEpoch: 1, path: NearbyPath.direct, port: 53317, address: '10.0.0.3'), 231);
      applyOne(PathGrantedEvent(pathEpoch: 1, ticket: testTicket(seed + 30), expiresInMs: 60000), 232);
      applyOne(
        BindSucceededEvent(
          attemptId: attemptId,
          pathEpoch: 1,
          leaseId: '77',
          remoteHost: '10.0.0.3',
          remotePort: 53317,
          reversePort: 53318,
        ),
        240,
      );
      expect(tracker.commitsByAttempt[attemptId], 1);
      final target = coordinator.snapshot.target!;
      expect(target.path, NearbyPath.direct);
      expect(target.pathEpoch, 1);
      expect(target.leaseId, '77');
      expect(tracker.allEffects.whereType<CommitTargetEffect>(), hasLength(1));
      expect(tracker.openHandles, <String>{directHandle});
      expect(
        tracker.allEffects
            .whereType<SendControlEffect>()
            .where((effect) => effect.type == NearbyControlType.propose)
            .map((effect) => effect.path)
            .toList(),
        <NearbyPath>[NearbyPath.aware, NearbyPath.direct],
      );
      expect(
        tracker.allEffects.whereType<OpenPathEffect>().map((effect) => effect.pathHandle).toList(),
        <String>[awareHandle, directHandle],
      );
    }
  });
}
