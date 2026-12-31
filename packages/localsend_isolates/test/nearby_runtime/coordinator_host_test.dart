import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

void main() {
  NearbyCoordinatorHost newHost({
    int Function()? clock,
    Set<String> remembered = const <String>{},
    Set<NearbyPath> paths = const <NearbyPath>{NearbyPath.lan, NearbyPath.direct},
  }) {
    return NearbyCoordinatorHost(
      localRoles: kRoleSend | kRoleReceive,
      localCapabilities: kCapGattControl | kCapDirect,
      availablePaths: paths,
      rememberedFingerprints: remembered,
      clockMs: clock,
      autoTimer: false,
      random: Random(11),
    );
  }

  test('search opens a scan window, observations form candidates, stale generation ignored', () {
    var now = 1000;
    final host = newHost(clock: () => now);
    final search = host.apply(const SearchRequestedEvent(durationMs: 15000));
    final start = search.effects.whereType<StartScanEffect>().single;
    expect(start.generation, 1);
    expect(start.durationMs, 15000);
    expect(start.ble, isTrue);
    expect(host.snapshot.generation, 1);
    expect(host.snapshot.scanDeadlineMs, 16000);

    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapDirect);
    host.apply(
      RawObservationReceivedEvent(
        generation: 1,
        source: NearbySource.ble,
        sourceHandle: 'ble-peer',
        descriptorBytes: descriptor.encode(),
        displayName: 'Peer',
      ),
    );
    expect(host.snapshot.candidates, hasLength(1));
    final candidate = host.snapshot.candidates.single;
    expect(candidate.rid, descriptor.rid);
    expect(candidate.marker, descriptor.marker);
    expect(candidate.displayName, 'Peer');

    // Refreshing increments the generation; an observation tagged with the old
    // generation must not insert a new candidate.
    host.apply(const SearchRequestedEvent(durationMs: 15000));
    expect(host.snapshot.generation, 2);
    final other = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapDirect);
    host.apply(
      RawObservationReceivedEvent(
        generation: 1,
        source: NearbySource.aware,
        sourceHandle: 'aware-stale',
        descriptorBytes: other.encode(),
      ),
    );
    expect(host.snapshot.candidates, hasLength(1));
    host.dispose();
  });

  test('tick expires scan and observation windows', () {
    var now = 0;
    final host = newHost(clock: () => now);
    host.apply(const SearchRequestedEvent(durationMs: 60000));
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapDirect);
    host.apply(
      RawObservationReceivedEvent(
        generation: 1,
        source: NearbySource.ble,
        sourceHandle: 'ble-peer',
        descriptorBytes: descriptor.encode(),
      ),
    );
    expect(host.snapshot.candidates, hasLength(1));

    now = 30001;
    final observationExpired = host.tick();
    expect(host.snapshot.candidates, isEmpty);
    expect(observationExpired.effects, isEmpty);

    now = 60001;
    final scanExpired = host.tick();
    final stop = scanExpired.effects.whereType<StopScanEffect>().single;
    expect(stop.generation, 1);
    expect(stop.reason, 'expired');
    expect(host.snapshot.scanDeadlineMs, isNull);
    host.dispose();
  });

  test('selection, remembered verification, path negotiation and unique target commit', () {
    final peerFp = 'A' * 64;
    var now = 2000;
    final host = newHost(clock: () => now, remembered: <String>{peerFp});
    host.apply(const SearchRequestedEvent(durationMs: 15000));
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
    );
    host.apply(
      RawObservationReceivedEvent(
        generation: 1,
        source: NearbySource.ble,
        sourceHandle: 'ble-peer',
        descriptorBytes: descriptor.encode(),
        displayName: 'Peer',
      ),
    );
    final candidate = host.snapshot.candidates.single;

    final selected = host.apply(SelectCandidateEvent(candidateId: candidate.candidateId));
    final connect = selected.effects.whereType<ConnectControlEffect>().single;
    expect(connect.transports.first, NearbyControlTransport.bleGatt);
    expect(connect.transports, contains(NearbyControlTransport.directTcp));
    expect(connect.sourceHandles[NearbySource.ble], <String>['ble-peer']);
    final attemptId = host.snapshot.attempt!.attemptId;

    final connected = host.apply(
      ControlConnectedEvent(attemptId: attemptId, peerFingerprint: peerFp, transportId: 't-1'),
    );
    expect(connected.effects.whereType<SendControlEffect>().single.type, NearbyControlType.confirm);
    expect(host.snapshot.attempt!.phase, NearbyPhase.linking);
    expect(host.snapshot.attempt!.peerVerified, isTrue);

    final peerConfirmed = host.apply(PeerConfirmedEvent(attemptId: attemptId));
    final propose = peerConfirmed.effects.whereType<SendControlEffect>().single;
    expect(propose.type, NearbyControlType.propose);
    expect(propose.path, NearbyPath.direct);

    final accepted = host.apply(
      PathAcceptedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.direct),
    );
    final open = accepted.effects.whereType<OpenPathEffect>().single;
    expect(open.path, NearbyPath.direct);
    expect(open.pathHandle, isNotEmpty);

    host.apply(
      LinkReadyEvent(
        pathHandle: open.pathHandle,
        path: NearbyPath.direct,
        pathEpoch: 0,
        attemptId: attemptId,
        leaseId: '77',
        remoteHost: '10.0.0.2',
        remotePort: 53317,
      ),
    );
    final readyEffect = host.apply(
      PathReadyEvent(
        attemptId: attemptId,
        pathEpoch: 0,
        path: NearbyPath.direct,
        port: 53317,
        reversePort: 53317,
        address: '10.0.0.2',
      ),
    );
    expect(readyEffect.effects, isEmpty);

    final granted = host.apply(
      PathGrantedEvent(
        attemptId: attemptId,
        pathEpoch: 0,
        ticket: newNearbyTicket(Random(3)),
        expiresInMs: 60000,
      ),
    );
    final beginBind = granted.effects.whereType<BeginBindEffect>().single;
    expect(beginBind.leaseId, '77');
    expect(beginBind.path, NearbyPath.direct);

    final bound = host.apply(
      BindSucceededEvent(
        attemptId: attemptId,
        pathEpoch: 0,
        leaseId: '77',
        remoteHost: '10.0.0.2',
        remotePort: 53317,
      ),
    );
    final commit = bound.effects.whereType<CommitTargetEffect>().single;
    expect(commit.target.attemptId, attemptId);
    expect(commit.target.leaseId, '77');
    expect(commit.target.path, NearbyPath.direct);
    expect(host.snapshot.target, isNotNull);
    expect(host.snapshot.target!.leaseId, '77');

    // A duplicated successful bind callback must never produce a second target.
    final duplicate = host.apply(
      BindSucceededEvent(
        attemptId: attemptId,
        pathEpoch: 0,
        leaseId: '77',
      ),
    );
    expect(duplicate.effects.whereType<CommitTargetEffect>(), isEmpty);
    expect(host.snapshot.target!.attemptId, attemptId);
    host.dispose();
  });

  test('configure updates capabilities and trust without recreating the coordinator', () {
    var now = 0;
    final host = newHost(clock: () => now);
    final fingerprint = 'B' * 64;
    host.configure(
      NearbyHostConfig(
        localRoles: kRoleSend,
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{NearbyPath.lan},
        rememberedFingerprints: <String>{fingerprint},
      ),
    );
    expect(host.snapshot.candidates, isEmpty);
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect);
    host.apply(const SearchRequestedEvent());
    host.apply(
      RawObservationReceivedEvent(
        generation: 1,
        source: NearbySource.ble,
        sourceHandle: 'ble-peer',
        descriptorBytes: descriptor.encode(),
      ),
    );
    final candidate = host.snapshot.candidates.single;
    host.apply(SelectCandidateEvent(candidateId: candidate.candidateId));
    final attemptId = host.snapshot.attempt!.attemptId;
    final connected = host.apply(ControlConnectedEvent(attemptId: attemptId, peerFingerprint: fingerprint, transportId: 't'));
    expect(connected.effects.any((effect) => effect is RequestUserVerificationEffect), isFalse);
    expect(host.snapshot.attempt!.phase, NearbyPhase.linking);
    host.dispose();
  });
}
