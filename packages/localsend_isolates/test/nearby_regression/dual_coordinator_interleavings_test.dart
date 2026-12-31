import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

/// Independent two-coordinator replay: two real production [NearbyCoordinator]
/// instances are wired only through their public events/effects (no private
/// state, no D1 test helpers). The same physical scenario is replayed under
/// five distinct delivery orders of the arbitration inputs (ControlConnected,
/// IncomingAttempt, PeerAttemptObserved, duplicates) and must converge to the
/// same externally observable outcome every time:
///   * one shared attemptId (the smaller one),
///   * winner = sender, loser = receiver (file selection preserved),
///   * no RejectIncomingAttemptEffect for the same pair,
///   * exactly one Propose / BeginBind / CommitTarget per side,
///   * the winning control connection is never closed.
const int _allRoles = kRoleSend | kRoleReceive;
const int _caps = kCapGattControl | kCapAwareControl | kCapAwareData | kCapDirect;
const Set<NearbyPath> _paths = <NearbyPath>{NearbyPath.aware, NearbyPath.direct};
const String _fpA = '1111111111111111111111111111111111111111111111111111111111111111';
const String _fpB = '2222222222222222222222222222222222222222222222222222222222222222';

class _Endpoint {
  _Endpoint(this.name, this.peerFp, int seed)
    : coordinator = NearbyCoordinator(
        localRoles: _allRoles,
        localCapabilities: _caps,
        availablePaths: _paths,
        random: Random(seed),
        rememberedFingerprints: <String>{peerFp},
      );

  final String name;
  final String peerFp;
  final NearbyCoordinator coordinator;
  final List<NearbyEffect> effects = <NearbyEffect>[];

  List<NearbyEffect> apply(NearbyEvent event, int nowMs) {
    final emitted = coordinator.apply(event, nowMs);
    effects.addAll(emitted);
    return emitted;
  }
}

class _Pair {
  _Pair() : a = _Endpoint('A', _fpB, 411), b = _Endpoint('B', _fpA, 422);

  final _Endpoint a;
  final _Endpoint b;

  int clock = 0;
  late String idA;
  late String idB;
  late String ridA;
  late String ridB;

  int tick([int step = 10]) => clock += step;

  void openAndSelect() {
    a.apply(const AdvertisingRequestedEvent(durationMs: 120000), tick());
    b.apply(const AdvertisingRequestedEvent(durationMs: 120000), tick());
    ridA = a.coordinator.snapshot.advertisingRid!;
    ridB = b.coordinator.snapshot.advertisingRid!;
    a.apply(const SearchRequestedEvent(), tick());
    b.apply(const SearchRequestedEvent(), tick());
    final descB = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: _allRoles,
      capabilities: _caps,
      rid: ridB,
    );
    final descA = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: _allRoles,
      capabilities: _caps,
      rid: ridA,
    );
    a.apply(
      ObservationReceivedEvent(
        generation: a.coordinator.snapshot.generation,
        source: NearbySource.ble,
        sourceHandle: 'ble-b',
        descriptor: descB,
        displayName: 'B',
      ),
      tick(),
    );
    b.apply(
      ObservationReceivedEvent(
        generation: b.coordinator.snapshot.generation,
        source: NearbySource.ble,
        sourceHandle: 'ble-a',
        descriptor: descA,
        displayName: 'A',
      ),
      tick(),
    );
    final selectA = a.apply(
      SelectCandidateEvent(candidateId: a.coordinator.snapshot.candidates.single.candidateId),
      tick(),
    );
    final selectB = b.apply(
      SelectCandidateEvent(candidateId: b.coordinator.snapshot.candidates.single.candidateId),
      tick(),
    );
    idA = selectA.whereType<ConnectControlEffect>().single.attemptId;
    idB = selectB.whereType<ConnectControlEffect>().single.attemptId;
    expect(idA, isNot(idB));
    // Both coordinators must have begun the entrance restriction before the
    // Direct-capable control connection is opened (F01/R3 context). Advertising
    // with a Direct-capable descriptor already begins it.
    expect(a.effects.whereType<BeginEntranceRestrictionEffect>(), isNotEmpty);
    expect(b.effects.whereType<BeginEntranceRestrictionEffect>(), isNotEmpty);
    expect(a.coordinator.snapshot.restrictedEntrance, isTrue);
    expect(b.coordinator.snapshot.restrictedEntrance, isTrue);
  }

  IncomingAttemptEvent incomingOnA({required bool withFingerprint}) => IncomingAttemptEvent(
    attemptId: idB,
    rid: ridA,
    remoteRoles: _allRoles,
    remoteCapabilities: _caps,
    controlTransportId: 'in-on-a',
    peerFingerprint: withFingerprint ? _fpB : null,
  );

  IncomingAttemptEvent incomingOnB({required bool withFingerprint}) => IncomingAttemptEvent(
    attemptId: idA,
    rid: ridB,
    remoteRoles: _allRoles,
    remoteCapabilities: _caps,
    controlTransportId: 'in-on-b',
    peerFingerprint: withFingerprint ? _fpA : null,
  );

  ControlConnectedEvent connectedOnA() => ControlConnectedEvent(
    attemptId: idA,
    peerFingerprint: _fpB,
    transportId: 'ctrl-out-a',
  );

  ControlConnectedEvent connectedOnB() => ControlConnectedEvent(
    attemptId: idB,
    peerFingerprint: _fpA,
    transportId: 'ctrl-out-b',
  );

  PeerAttemptObservedEvent observedOnA() => PeerAttemptObservedEvent(
    peerAttemptId: idB,
    peerFingerprint: _fpB,
    initiatedByPeer: true,
  );

  PeerAttemptObservedEvent observedOnB() => PeerAttemptObservedEvent(
    peerAttemptId: idA,
    peerFingerprint: _fpA,
    initiatedByPeer: true,
  );

  /// Delivers a variant's arbitration events. No transport-specific effect is
  /// fed back automatically at this stage.
  void deliverVariant(int variant) {
    switch (variant) {
      case 0:
        // Symmetric: connected -> incoming (already authenticated with fp) -> observed.
        a.apply(connectedOnA(), tick());
        b.apply(connectedOnB(), tick());
        a.apply(incomingOnA(withFingerprint: true), tick());
        b.apply(incomingOnB(withFingerprint: true), tick());
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
      case 1:
        // Symmetric: incoming first without fingerprint -> connected -> observed.
        a.apply(incomingOnA(withFingerprint: false), tick());
        b.apply(incomingOnB(withFingerprint: false), tick());
        a.apply(connectedOnA(), tick());
        b.apply(connectedOnB(), tick());
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
      case 2:
        // Symmetric: observed queued first -> incoming -> connected resolves both.
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
        a.apply(incomingOnA(withFingerprint: false), tick());
        b.apply(incomingOnB(withFingerprint: false), tick());
        a.apply(connectedOnA(), tick());
        b.apply(connectedOnB(), tick());
      case 3:
        // Asymmetric order + duplicate deliveries.
        a.apply(incomingOnA(withFingerprint: true), tick());
        b.apply(connectedOnB(), tick());
        b.apply(incomingOnB(withFingerprint: true), tick());
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
        a.apply(connectedOnA(), tick());
        // Duplicates / late repeats must be inert.
        a.apply(incomingOnA(withFingerprint: true), tick());
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
        b.apply(connectedOnB(), tick());
      case 4:
        // Explicit arbitration stream only (no IncomingAttempt event).
        a.apply(connectedOnA(), tick());
        b.apply(connectedOnB(), tick());
        a.apply(observedOnA(), tick());
        b.apply(observedOnB(), tick());
      default:
        throw ArgumentError.value(variant, 'variant');
    }
  }
}

void _runScenario(int variant, String label) {
  final pair = _Pair();
  pair.openAndSelect();
  pair.deliverVariant(variant);

  final aWins = compareNearbyAttemptIds(pair.idA, pair.idB) < 0;
  final winningId = aWins ? pair.idA : pair.idB;
  final winner = aWins ? pair.a : pair.b;
  final loser = aWins ? pair.b : pair.a;

  // --- Convergence invariants -------------------------------------------
  expect(pair.a.coordinator.snapshot.attempt!.attemptId, winningId, reason: '$label: A attempt');
  expect(pair.b.coordinator.snapshot.attempt!.attemptId, winningId, reason: '$label: B attempt');
  expect(winner.coordinator.snapshot.attempt!.localRole, kRoleSend, reason: '$label: winner is sender');
  expect(loser.coordinator.snapshot.attempt!.localRole, kRoleReceive, reason: '$label: loser is receiver');
  expect(loser.coordinator.snapshot.attempt!.candidateId, isNotEmpty, reason: '$label: loser keeps its selection');
  expect(pair.a.effects.whereType<RejectIncomingAttemptEffect>(), isEmpty, reason: '$label: no reject on A');
  expect(pair.b.effects.whereType<RejectIncomingAttemptEffect>(), isEmpty, reason: '$label: no reject on B');

  final yields = loser.effects.whereType<YieldToPeerEffect>().toList();
  expect(yields, hasLength(1), reason: '$label: loser yields exactly once');
  expect(yields.single.winningAttemptId, winningId, reason: '$label: yield names winner');
  expect(winner.effects.whereType<YieldToPeerEffect>(), isEmpty, reason: '$label: winner never yields');

  final loserCloses = loser.effects.whereType<CloseControlEffect>().toList();
  expect(loserCloses, hasLength(1), reason: '$label: loser closes only its losing transport');
  expect(
    loserCloses.single.transportId,
    aWins ? 'ctrl-out-b' : 'ctrl-out-a',
    reason: '$label: only the loser outgoing transport is closed',
  );
  if (variant == 0 || variant == 1 || variant == 3) {
    final winningTransport = aWins ? 'in-on-b' : 'in-on-a';
    expect(
      yields.single.controlTransportId,
      winningTransport,
      reason: '$label: yield adopts the winning inbound control transport',
    );
    expect(loserCloses.single.transportId, isNot(winningTransport), reason: '$label: winning transport stays open');
  } else {
    // In variants where the observed event is resolved without a pending
    // IncomingAttempt record the runtime receives a null winning transport;
    // the coordinator still converges without closing the winner.
    expect(yields.single.controlTransportId, isNull, reason: '$label: no inbound transport attached');
  }

  // --- Complete the converged handshake through public events -----------
  final winnerConfirm = winner.apply(PeerConfirmedEvent(attemptId: winningId), pair.tick());
  final loserConfirm = loser.apply(PeerConfirmedEvent(attemptId: winningId), pair.tick());
  expect(loserConfirm.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose), isEmpty);
  final proposals = winnerConfirm.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose).toList();
  expect(proposals, hasLength(1), reason: '$label: winner proposes once');
  expect(proposals.single.attemptId, winningId);
  expect(proposals.single.path, NearbyPath.aware);
  expect(proposals.single.pathEpoch, 0);

  final proposed = loser.apply(
    PathProposedEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware),
    pair.tick(),
  );
  final accept = proposed.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.accept).toList();
  expect(accept, hasLength(1), reason: '$label: receiver accepts once');
  final openLoser = proposed.whereType<OpenPathEffect>().single;
  expect(openLoser.localRole, kRoleReceive);
  expect(openLoser.path, NearbyPath.aware);

  final accepted = winner.apply(
    PathAcceptedEvent(attemptId: winningId, pathEpoch: 0, path: NearbyPath.aware),
    pair.tick(),
  );
  final openWinner = accepted.whereType<OpenPathEffect>().single;
  expect(openWinner.localRole, kRoleSend);
  expect(openWinner.path, NearbyPath.aware);

  // Native link-ready on both ends, then the control Ready exchange.
  winner.apply(
    LinkReadyEvent(
      pathHandle: openWinner.pathHandle,
      path: NearbyPath.aware,
      pathEpoch: 0,
      attemptId: winningId,
      leaseId: 'winner-lease',
      remoteHost: '10.0.0.2',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  loser.apply(
    LinkReadyEvent(
      pathHandle: openLoser.pathHandle,
      path: NearbyPath.aware,
      pathEpoch: 0,
      attemptId: winningId,
      leaseId: 'loser-lease',
      remoteHost: '10.0.0.1',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  winner.apply(
    PathReadyEvent(
      attemptId: winningId,
      pathEpoch: 0,
      path: NearbyPath.aware,
      port: 41000,
      reversePort: 53317,
      address: '10.0.0.2',
    ),
    pair.tick(),
  );
  final loserReady = loser.apply(
    PathReadyEvent(
      attemptId: winningId,
      pathEpoch: 0,
      path: NearbyPath.aware,
      port: 41000,
      reversePort: 53317,
      address: '10.0.0.1',
    ),
    pair.tick(),
  );
  final grant = loserReady.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.grant).toList();
  expect(grant, hasLength(1), reason: '$label: receiver issues one grant');
  final ticket = grant.single.ticket!;

  final granted = winner.apply(
    PathGrantedEvent(attemptId: winningId, pathEpoch: 0, ticket: ticket, expiresInMs: 60000),
    pair.tick(),
  );
  final binds = granted.whereType<BeginBindEffect>().toList();
  expect(binds, hasLength(1), reason: '$label: winner begins bind once');
  expect(binds.single.attemptId, winningId);

  final winnerCommit = winner.apply(
    BindSucceededEvent(
      attemptId: winningId,
      pathEpoch: 0,
      leaseId: 'winner-lease',
      remoteHost: '10.0.0.2',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  final loserCommit = loser.apply(
    BindSucceededEvent(
      attemptId: winningId,
      pathEpoch: 0,
      leaseId: 'loser-lease',
      remoteHost: '10.0.0.1',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  expect(winnerCommit.whereType<CommitTargetEffect>(), hasLength(1), reason: '$label: winner commits once');
  expect(loserCommit.whereType<CommitTargetEffect>(), hasLength(1), reason: '$label: receiver commits once');

  // A duplicate bind result never produces a second CommitTarget.
  final duplicateWinner = winner.apply(
    BindSucceededEvent(
      attemptId: winningId,
      pathEpoch: 0,
      leaseId: 'winner-lease',
      remoteHost: '10.0.0.2',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  final duplicateLoser = loser.apply(
    BindSucceededEvent(
      attemptId: winningId,
      pathEpoch: 0,
      leaseId: 'loser-lease',
      remoteHost: '10.0.0.1',
      remotePort: 53317,
      reversePort: 41000,
    ),
    pair.tick(),
  );
  expect(duplicateWinner.whereType<CommitTargetEffect>(), isEmpty);
  expect(duplicateLoser.whereType<CommitTargetEffect>(), isEmpty);

  final allEffects = <NearbyEffect>[...pair.a.effects, ...pair.b.effects];
  expect(
    allEffects.whereType<SendControlEffect>().where((e) => e.type == NearbyControlType.propose && e.attemptId == winningId),
    hasLength(1),
    reason: '$label: exactly one proposal for the converged attempt',
  );
  expect(
    allEffects.whereType<BeginBindEffect>().where((e) => e.attemptId == winningId),
    hasLength(1),
    reason: '$label: exactly one bind for the converged attempt',
  );
  final commits = allEffects.whereType<CommitTargetEffect>().where((e) => e.target.attemptId == winningId).toList();
  expect(commits, hasLength(2), reason: '$label: one commit per endpoint');
  expect(
    pair.a.effects.whereType<CommitTargetEffect>().where((e) => e.target.attemptId == winningId),
    hasLength(1),
  );
  expect(
    pair.b.effects.whereType<CommitTargetEffect>().where((e) => e.target.attemptId == winningId),
    hasLength(1),
  );

  final winnerTarget = winner.coordinator.snapshot.target!;
  final loserTarget = loser.coordinator.snapshot.target!;
  expect(winnerTarget.attemptId, winningId);
  expect(loserTarget.attemptId, winningId);
  expect(winnerTarget.localRole, kRoleSend);
  expect(loserTarget.localRole, kRoleReceive);
  expect(winnerTarget.path, NearbyPath.aware);
  expect(loserTarget.path, NearbyPath.aware);
  expect(winnerTarget.leaseId, 'winner-lease');
  expect(loserTarget.leaseId, 'loser-lease');
  expect(winner.coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
  expect(loser.coordinator.snapshot.attempt!.phase, NearbyPhase.ready);
}

void main() {
  const labels = <String>[
    'connected -> incoming(fp) -> observed',
    'incoming(no fp) -> connected -> observed',
    'observed -> incoming(no fp) -> connected',
    'asymmetric + duplicate deliveries',
    'observed-only arbitration (no IncomingAttempt)',
  ];
  for (var variant = 0; variant < labels.length; variant++) {
    test('dual real coordinators converge: ${labels[variant]}', () {
      _runScenario(variant, labels[variant]);
    });
  }
}
