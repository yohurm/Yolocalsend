import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

const int allCaps =
    kCapGattControl | kCapAwareControl | kCapAwareData | kCapDirect | kCapAppleP2p | kCapHostHotspot | kCapJoinHotspot | kCapManagedStream;

const int allRoles = kRoleSend | kRoleReceive;
const int sendOnlyRoles = kRoleSend;
const int receiveOnlyRoles = kRoleReceive;

const String fpPeer = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const String fpPeerB = 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
const String fpThird = 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC';

NearbyDescriptor descriptorWith({
  int seed = 1,
  int roles = allRoles,
  int capabilities = allCaps,
}) {
  final rid = encodeNearbyBase64Url(List<int>.generate(16, (index) => (seed + index) & 0xFF));
  return NearbyDescriptor(version: kNearbyProtocolVersion, roles: roles, capabilities: capabilities, rid: rid);
}

NearbyCoordinator makeCoordinator({
  int localRoles = allRoles,
  int localCapabilities = allCaps,
  Set<NearbyPath> availablePaths = const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
  Random? random,
  bool Function(String fingerprint)? isRememberedFingerprint,
  String? Function(String candidateId)? rememberedFingerprintFor,
  Set<String> rememberedFingerprints = const <String>{},
  bool allowBackgroundAdvertising = false,
  int releaseTimeoutMs = kNearbyReleaseTimeoutMs,
  int attemptTimeoutMs = kNearbyAttemptTimeoutMs,
}) {
  return NearbyCoordinator(
    localRoles: localRoles,
    localCapabilities: localCapabilities,
    availablePaths: availablePaths,
    random: random ?? Random(1),
    isRememberedFingerprint: isRememberedFingerprint,
    rememberedFingerprintFor: rememberedFingerprintFor,
    rememberedFingerprints: rememberedFingerprints,
    allowBackgroundAdvertising: allowBackgroundAdvertising,
    releaseTimeoutMs: releaseTimeoutMs,
    attemptTimeoutMs: attemptTimeoutMs,
  );
}

T singleEffect<T extends NearbyEffect>(List<NearbyEffect> effects) {
  final matches = effects.whereType<T>().toList();
  expect(matches, hasLength(1), reason: 'expected exactly one $T in $effects');
  return matches.single;
}

List<SendControlEffect> controlEffects(List<NearbyEffect> effects, NearbyControlType type) {
  return effects.whereType<SendControlEffect>().where((effect) => effect.type == type).toList();
}

List<NearbyEffect> startSearch(NearbyCoordinator coordinator, int nowMs, {int? durationMs}) {
  return coordinator.apply(SearchRequestedEvent(durationMs: durationMs), nowMs);
}

NearbyCandidate observeCandidate(
  NearbyCoordinator coordinator, {
  required int generation,
  required int nowMs,
  NearbySource source = NearbySource.ble,
  String sourceHandle = 'ble-1',
  NearbyDescriptor? descriptor,
  String? displayName = 'Peer Phone',
  int? rssi = -45,
}) {
  final desc = descriptor ?? descriptorWith();
  coordinator.apply(
    ObservationReceivedEvent(
      generation: generation,
      source: source,
      sourceHandle: sourceHandle,
      descriptor: desc,
      displayName: displayName,
      rssi: rssi,
    ),
    nowMs,
  );
  return coordinator.snapshot.candidates.single;
}

/// Selects the first candidate and returns `(attemptId, effects)`.
(String, List<NearbyEffect>) selectFirstCandidate(NearbyCoordinator coordinator, int nowMs) {
  final candidate = coordinator.snapshot.candidates.first;
  final effects = coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), nowMs);
  final attempt = coordinator.snapshot.attempt;
  expect(attempt, isNotNull);
  return (attempt!.attemptId, effects);
}

/// Drives a sender from `controlConnecting` to a local verified state, waiting
/// for the peer Confirm. Returns all effects emitted in order.
List<NearbyEffect> verifySender(
  NearbyCoordinator coordinator, {
  required int nowMs,
  String fingerprint = fpPeer,
  bool remember = false,
  bool peerConfirmed = true,
  String? transportId,
}) {
  final effects = <NearbyEffect>[];
  effects.addAll(coordinator.apply(ControlConnectedEvent(peerFingerprint: fingerprint, transportId: transportId), nowMs));
  final attemptId = coordinator.snapshot.attempt!.attemptId;
  effects.addAll(coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: true, remember: remember), nowMs + 1));
  if (peerConfirmed) {
    effects.addAll(coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), nowMs + 2));
  }
  return effects;
}

/// Full sender happy path up to and including [CommitTargetEffect].
class HappyPathResult {
  final String attemptId;
  final NearbyPath path;
  final List<NearbyEffect> effects;
  final Set<String> openedHandles;

  const HappyPathResult({
    required this.attemptId,
    required this.path,
    required this.effects,
    required this.openedHandles,
  });
}

HappyPathResult driveSenderHappyPath(
  NearbyCoordinator coordinator, {
  required int nowMs,
  NearbyPath? expectedFirstPath,
}) {
  final effects = <NearbyEffect>[];
  final candidate = coordinator.snapshot.candidates.first;
  effects.addAll(coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), nowMs));
  final attemptId = coordinator.snapshot.attempt!.attemptId;
  effects.addAll(verifySender(coordinator, nowMs: nowMs + 10));

  final propose = singleEffect<SendControlEffect>(
    effects.where((effect) => effect is SendControlEffect && effect.type == NearbyControlType.propose).toList(),
  );
  final path = propose.path!;
  if (expectedFirstPath != null) expect(path, expectedFirstPath);
  final epoch = propose.pathEpoch;

  final afterAccept = coordinator.apply(PathAcceptedEvent(pathEpoch: epoch, path: path), nowMs + 30);
  effects.addAll(afterAccept);
  final open = singleEffect<OpenPathEffect>(afterAccept);
  final handle = open.pathHandle;

  final afterLinkReady = coordinator.apply(
    LinkReadyEvent(
      pathHandle: handle,
      path: path,
      pathEpoch: epoch,
      leaseId: '9001',
      remoteHost: '10.0.0.2',
      remotePort: 53317,
      reversePort: 53318,
      expiresAtMs: nowMs + 120000,
    ),
    nowMs + 40,
  );
  effects.addAll(afterLinkReady);

  final afterPeerReady = coordinator.apply(
    PathReadyEvent(
      pathEpoch: epoch,
      path: path,
      port: 53317,
      reversePort: 53318,
      address: '10.0.0.2',
    ),
    nowMs + 50,
  );
  effects.addAll(afterPeerReady);

  final ticket = newNearbyTicket(Random(9));
  final afterGrant = coordinator.apply(
    PathGrantedEvent(pathEpoch: epoch, ticket: ticket, expiresInMs: 60000),
    nowMs + 60,
  );
  effects.addAll(afterGrant);

  final afterBind = coordinator.apply(
    BindSucceededEvent(
      pathEpoch: epoch,
      leaseId: '9001',
      remoteHost: '10.0.0.2',
      remotePort: 53317,
      reversePort: 53318,
      expiresAtMs: nowMs + 120000,
    ),
    nowMs + 70,
  );
  effects.addAll(afterBind);

  return HappyPathResult(attemptId: attemptId, path: path, effects: effects, openedHandles: <String>{handle});
}

/// Creates a receiver-side attempt and returns its attempt id.
String startIncomingAttempt(
  NearbyCoordinator coordinator, {
  required int nowMs,
  required String attemptId,
  NearbyDescriptor? descriptor,
  String? controlTransportId = 'ctrl-in-1',
  String? peerFingerprint,
}) {
  var desc = descriptor ?? descriptorWith(seed: 1, roles: allRoles, capabilities: allCaps);
  if (!coordinator.snapshot.advertising) {
    coordinator.apply(const AdvertisingRequestedEvent(durationMs: 120000), nowMs);
  }
  final advertisingRid = coordinator.snapshot.advertisingRid;
  if (advertisingRid != null && desc.rid != advertisingRid) {
    desc = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: desc.roles,
      capabilities: desc.capabilities,
      rid: advertisingRid,
    );
  }
  coordinator.apply(
    IncomingAttemptEvent(
      attemptId: attemptId,
      rid: desc.rid,
      remoteRoles: desc.roles,
      remoteCapabilities: desc.capabilities,
      controlTransportId: controlTransportId,
      peerFingerprint: peerFingerprint,
    ),
    nowMs,
  );
  return attemptId;
}

/// Drives a receiver through verification (local + remote confirm) and returns effects.
List<NearbyEffect> verifyReceiver(
  NearbyCoordinator coordinator, {
  required int nowMs,
  required String attemptId,
  String fingerprint = fpPeer,
  bool accept = true,
}) {
  final effects = <NearbyEffect>[];
  effects.addAll(coordinator.apply(ControlConnectedEvent(attemptId: attemptId, peerFingerprint: fingerprint, transportId: 'ctrl-in-1'), nowMs));
  effects.addAll(coordinator.apply(UserVerificationResultEvent(attemptId: attemptId, accepted: accept), nowMs + 1));
  if (accept) {
    effects.addAll(coordinator.apply(PeerConfirmedEvent(attemptId: attemptId), nowMs + 2));
  }
  return effects;
}

/// Helper to create a fresh valid ticket for tests.
String testTicket([int seed = 5]) => newNearbyTicket(Random(seed));
