import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'support.dart';

const String _peerFp = 'A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4';
const String _localHash = 'F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3';
final StoredSecurityContext _securityContext = StoredSecurityContext(
  privateKey: 'private-key',
  publicKey: 'public-key',
  certificate: 'certificate',
  certificateHash: _localHash,
);

const Set<NearbyPath> _allPaths = <NearbyPath>{
  NearbyPath.lan,
  NearbyPath.aware,
  NearbyPath.direct,
  NearbyPath.appleP2p,
  NearbyPath.hotspot,
};

NearbyCapabilities _deniedCaps() {
  return NearbyCapabilities(
    values: <String, bool>{for (final name in NearbyCapabilityNames.all) name: false},
    reasons: <String, String>{for (final name in NearbyCapabilityNames.all) name: NearbyCapabilityReasons.permissionDenied},
  );
}

class _OrderedBridge extends FakeNearbyRustBridge {
  final List<String>? order;

  _OrderedBridge(this.order);

  @override
  Future<BigInt> entranceBegin({List<String>? excludedIps}) {
    order?.add('entranceBegin');
    return super.entranceBegin(excludedIps: excludedIps);
  }
}

class _TestAdapter extends FakeNearbyAdapter {
  _TestAdapter({super.capabilities, this.order});

  final List<String>? order;
  final List<List<String>> permissionRequests = <List<String>>[];
  bool grantAll = true;
  final Set<String> grantOnly = <String>{};
  bool scanResult = true;
  bool advertisingResult = true;
  bool rejectWrite = false;
  bool failNextClosePath = false;
  int closePathAttempts = 0;

  @override
  Future<NearbyCapabilities> requestPermissions({required List<String> capabilities}) async {
    permissionRequests.add(List<String>.of(capabilities));
    final values = Map<String, bool>.of(this.capabilities.values);
    final reasons = Map<String, String>.of(this.capabilities.reasons);
    for (final name in capabilities) {
      final allowed = grantAll || grantOnly.contains(name);
      values[name] = allowed;
      if (allowed) {
        reasons.remove(name);
      } else {
        reasons[name] = NearbyCapabilityReasons.permissionDenied;
      }
    }
    this.capabilities = NearbyCapabilities(
      values: Map<String, bool>.unmodifiable(values),
      reasons: Map<String, String>.unmodifiable(reasons),
    );
    return this.capabilities;
  }

  void grantOnlyCapabilities(Set<String> names) {
    grantAll = false;
    grantOnly
      ..clear()
      ..addAll(names);
  }

  @override
  Future<bool> startScan({
    required int generation,
    required int durationMs,
    bool ble = true,
    bool aware = true,
    bool direct = true,
  }) async {
    await super.startScan(generation: generation, durationMs: durationMs, ble: ble, aware: aware, direct: direct);
    return scanResult;
  }

  @override
  Future<bool> startAdvertising({
    required String rid,
    required List<int> descriptor,
    required int roles,
    required int capabilities,
    required int durationMs,
  }) async {
    order?.add('startAdvertising');
    await super.startAdvertising(
      rid: rid,
      descriptor: descriptor,
      roles: roles,
      capabilities: capabilities,
      durationMs: durationMs,
    );
    return advertisingResult;
  }

  @override
  Future<bool> writeControl({required String transportId, required List<int> data}) async {
    await super.writeControl(transportId: transportId, data: data);
    return !rejectWrite;
  }

  @override
  Future<void> closePath({required String pathHandle}) async {
    closePathAttempts += 1;
    if (failNextClosePath) {
      failNextClosePath = false;
      throw StateError('closePath failed');
    }
    await super.closePath(pathHandle: pathHandle);
  }
}

class _ScriptedDiscoveryPort implements NearbyDiscoveryPort {
  final StreamController<NearbyHostUpdate> _updates = StreamController<NearbyHostUpdate>.broadcast(sync: true);
  final List<NearbyEvent> appliedEvents = <NearbyEvent>[];
  NearbySnapshot snapshot = const NearbySnapshot.empty();
  int _sequence = 0;

  @override
  Stream<NearbyHostUpdate> get updates => _updates.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> configure(NearbyHostConfig config) async {}

  @override
  Future<void> apply(NearbyEvent event) async {
    appliedEvents.add(event);
  }

  @override
  Future<void> updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) async {}

  @override
  Future<void> tick() async {}

  @override
  Future<void> reset() async {}

  @override
  Future<void> dispose() async {
    if (!_updates.isClosed) await _updates.close();
  }

  void push(List<NearbyEffect> effects, {bool? restrictedEntrance}) {
    snapshot = snapshot.copyWith(
      nowMs: snapshot.nowMs + 1,
      restrictedEntrance: restrictedEntrance ?? snapshot.restrictedEntrance,
    );
    _updates.add(NearbyHostUpdate(sequence: ++_sequence, snapshot: snapshot, effects: List<NearbyEffect>.unmodifiable(effects)));
  }
}

class _LanProbe implements NearbyLanProbe {
  final List<String> calls = <String>[];
  final bool Function(String host, int port)? onProbe;
  final Completer<bool>? pending;

  _LanProbe({this.onProbe, this.pending});

  @override
  Future<bool> probe({required String fingerprint, required String host, required int port}) {
    calls.add('$fingerprint@$host:$port');
    if (pending != null) return pending!.future;
    return Future<bool>.value(onProbe?.call(host, port) ?? true);
  }
}

class _Harness {
  _Harness({
    required this.adapter,
    required this.bridge,
    required this.discovery,
    required this.runtime,
    required this.events,
  });

  final _TestAdapter adapter;
  final FakeNearbyRustBridge bridge;
  final NearbyDiscoveryPort discovery;
  final NearbyRuntime runtime;
  final List<NearbyRuntimeEvent> events;

  List<NearbyEvent> get applied {
    final port = discovery;
    if (port is FakeNearbyDiscoveryPort) return port.appliedEvents;
    if (port is _ScriptedDiscoveryPort) return port.appliedEvents;
    return const <NearbyEvent>[];
  }
}

void main() {
  final harnesses = <_Harness>[];

  setUp(() {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    for (final harness in List<_Harness>.of(harnesses)) {
      await harness.runtime.dispose();
    }
    harnesses.clear();
  });

  Future<_Harness> createHarness({
    _TestAdapter? adapter,
    FakeNearbyRustBridge? bridge,
    NearbyDiscoveryPort? discovery,
    bool serverHealthy = true,
    bool tls = true,
    int? serverPort = 53317,
    String? certificateHash,
    bool v2Enabled = true,
    int Function()? clock,
    List<NearbyUploadEngineEvent>? uploadEvents,
    List<String>? order,
    Duration lanProbeTimeout = const Duration(milliseconds: 120),
    bool ignoreStartError = false,
  }) async {
    final testAdapter = adapter ?? _TestAdapter(order: order);
    final testBridge = bridge ?? _OrderedBridge(order);
    final testDiscovery =
        discovery ??
        FakeNearbyDiscoveryPort(
          host: clock == null
              ? null
              : NearbyCoordinatorHost(
                  localRoles: kRoleSend | kRoleReceive,
                  localCapabilities: kNearbyCapabilityMask,
                  availablePaths: _allPaths,
                  clockMs: clock,
                  autoTimer: false,
                  random: Random(7),
                ),
        );
    final events = <NearbyRuntimeEvent>[];
    final runtime = NearbyRuntime(
      adapter: testAdapter,
      bridge: testBridge,
      discovery: testDiscovery,
      localPort: () => 53317,
      securityContext: () => _securityContext,
      forwardUploadEvent: uploadEvents == null ? null : (event) async => uploadEvents.add(event),
      lanProbeTimeout: lanProbeTimeout,
    );
    runtime.events.listen(events.add);
    final harness = _Harness(adapter: testAdapter, bridge: testBridge, discovery: testDiscovery, runtime: runtime, events: events);
    harnesses.add(harness);
    if (ignoreStartError) {
      try {
        await runtime.start();
      } catch (_) {}
    } else {
      await runtime.start();
    }
    if (serverHealthy) {
      await runtime.updateServerHealth(
        healthy: true,
        tls: tls,
        port: serverPort,
        certificateHash: certificateHash ?? _localHash,
        v2Enabled: v2Enabled,
      );
    }
    await runtime.flushAll();
    return harness;
  }

  Future<void> pushScripted(
    _Harness harness,
    List<NearbyEffect> effects, {
    bool? restrictedEntrance,
  }) async {
    final port = harness.discovery as _ScriptedDiscoveryPort;
    port.push(effects, restrictedEntrance: restrictedEntrance);
    await harness.runtime.flushAll();
  }

  test('F01: entrance restriction is established before advertising and repeated begins are idempotent', () async {
    final order = <String>[];
    final harness = await createHarness(order: order);
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();

    expect(harness.bridge.entranceBegins, hasLength(1));
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), hasLength(1));
    expect(order.indexOf('entranceBegin'), greaterThanOrEqualTo(0));
    expect(order.indexOf('entranceBegin'), lessThan(order.indexOf('startAdvertising')));
    expect(harness.runtime.latestSnapshot.advertising, isTrue);
    final firstDescriptors = harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising).toList();
    expect((firstDescriptors.single.args['capabilities'] as int) & kCapDirect, kCapDirect);

    // Re-requesting visibility rotates the rid and re-advertises, but reuses
    // the active entrance generation (no second nearbyEntranceBegin).
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    expect(harness.bridge.entranceBegins, hasLength(1));
    expect(harness.bridge.entranceEnds, isEmpty);
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), hasLength(2));
  });

  test('F01: entrance begin failure aborts startAdvertising and ConnectControl(directTcp) without native calls', () async {
    final harness = await createHarness();
    harness.bridge.nextEntranceBeginError = StateError('interface enumeration failed');
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();

    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), isEmpty);
    expect(
      harness.applied.whereType<EntranceRestrictionFailedEvent>(),
      isNotEmpty,
    );
    expect(harness.applied.whereType<AdvertisingStartFailedEvent>(), isNotEmpty);
    expect(harness.runtime.latestSnapshot.advertising, isFalse);
    expect(harness.runtime.latestSnapshot.lastFailure, isNotNull);
    // The abort guard prevents a second begin/native call in the same batch.
    expect(harness.bridge.entranceExcludedIps, hasLength(1));

    // Next update clears the abort guard; a later attempt can recover.
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    expect(harness.bridge.entranceBegins, hasLength(1));
    expect(harness.bridge.entranceExcludedIps, hasLength(2));
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), hasLength(1));

    // Now test the directTcp control path aborts when begin fails.
    await harness.runtime.setAdvertising(enabled: false);
    await harness.runtime.flushAll();
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapDirect,
      random: Random(91),
    );
    harness.adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    harness.bridge.nextEntranceBeginError = StateError('no interfaces');
    final candidate = harness.runtime.latestSnapshot.candidates.single;
    final connectBefore = harness.adapter.calls.where((call) => call.method == NearbyMethodNames.connectControl).length;
    await harness.runtime.selectCandidate(candidate.candidateId);
    await harness.runtime.flushAll();
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.connectControl).length, connectBefore);
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.openDirectGroup), isEmpty);
    expect(harness.applied.whereType<EntranceRestrictionFailedEvent>(), isNotEmpty);
    expect(harness.runtime.latestSnapshot.attempt, anyOf(isNull, predicate<NearbyAttempt>((attempt) => attempt.phase == NearbyPhase.failed)));
  });

  test('F01: entrance end waits for native pathClosed and lease release', () async {
    final port = _ScriptedDiscoveryPort();
    final harness = await createHarness(discovery: port);
    await pushScripted(harness, const <NearbyEffect>[BeginEntranceRestrictionEffect(reason: 'test')], restrictedEntrance: true);
    expect(harness.bridge.entranceBegins, hasLength(1));

    await pushScripted(
      harness,
      <NearbyEffect>[
        OpenPathEffect(
          attemptId: 'attempt-1',
          path: NearbyPath.direct,
          pathEpoch: 0,
          pathHandle: 'ph-1',
          // The responder waits for an inbound P2P group, so the direct path
          // is actually handed to native and can be closed on release.
          localRole: kRoleReceive,
          deadlineMs: 0,
        ),
      ],
      restrictedEntrance: true,
    );
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.openDirectGroup), hasLength(1));

    await pushScripted(
      harness,
      const <NearbyEffect>[
        ReleasePathEffect(attemptId: 'attempt-1', pathEpoch: 0, pathHandle: 'ph-1', reason: 'done'),
      ],
      restrictedEntrance: true,
    );
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.closePath), hasLength(1));
    expect(harness.applied.whereType<PathReleasedEvent>(), isEmpty);
    expect(harness.bridge.entranceEnds, isEmpty);

    // Coordinator asks to end the restriction while the path record is still
    // awaiting native confirmation: the runtime must keep it active.
    await pushScripted(harness, const <NearbyEffect>[EndEntranceRestrictionEffect(reason: 'done')], restrictedEntrance: false);
    expect(harness.bridge.entranceEnds, isEmpty);
    expect(harness.bridge.entranceBegins, hasLength(1));

    await harness.runtime.injectNativeEvent(const NearbyNativePathClosedEvent(pathHandle: 'ph-1'));
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<PathReleasedEvent>(), isNotEmpty);
    expect(harness.bridge.entranceEnds, hasLength(1));
    expect(harness.bridge.entranceBegins, hasLength(1));
  });

  test('F02/F15: direct lease uses local source port 0, preserves scopes and passes bind localAddr', () async {
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    final advertisedRid = harness.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(31));

    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-9'));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await harness.runtime.flushAll();
    await harness.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await harness.runtime.flushAll();
    final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;

    harness.adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: 'fe80::1%3',
      port: kNearbyDirectControlPort,
      localAddress: 'fe80::2%3',
      interfaceName: 'p2p7',
      networkRef: '777',
    );
    await harness.runtime.flushAll();
    final readyMessage = harness.bridge.sentControl.last.$2;
    expect(readyMessage['type'], 'Ready');
    expect(readyMessage['port'], 53317);
    expect(readyMessage['reversePort'], 53317);
    expect(readyMessage['address'], 'fe80::2%3');

    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":3,"path":"direct","port":45000,"reversePort":45000,"address":"fe80::1%3"}',
      ),
    );
    await harness.runtime.flushAll();

    final lease = harness.bridge.leases.single;
    expect(lease.localRole, 'receiver');
    expect(lease.localHost, 'fe80::2%3');
    expect(lease.localPort, 0);
    expect(lease.localAddresses, <String>['fe80::2%3']);
    expect(lease.interfaceName, 'p2p7');
    expect(lease.networkRef, '777');
    expect(lease.remoteHost, 'fe80::1%3');
    expect(lease.remotePort, 45000);

    final expectation = harness.bridge.bindExpectations.single;
    expect(expectation.$1, peerAttemptId);
    expect(expectation.$2, 0);
    expect(expectation.$3, _peerFp);
    expect(expectation.$4, 45000);
    expect(expectation.$5, 'fe80::2%3');
    expect(harness.bridge.sentControl.where((entry) => entry.$2['type'] == 'Grant'), isNotEmpty);
  });

  test('F03: aware receiver publishes with localPort and rid, sender subscribes with initiator=true', () async {
    // Receiver side: peer proposes aware, runtime generates passphrase, sends
    // LinkParameters and opens the publisher path with the advertised rid.
    final receiverHarness = await createHarness();
    await receiverHarness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await receiverHarness.runtime.flushAll();
    final advertisedRid = receiverHarness.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(41));
    receiverHarness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await receiverHarness.runtime.flushAll();
    final controlId = receiverHarness.bridge.lastControlId!;
    receiverHarness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await receiverHarness.runtime.flushAll();
    receiverHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapAwareControl | kCapAwareData},"pairing":"none","stream":"gatt"}',
      ),
    );
    await receiverHarness.runtime.flushAll();
    await receiverHarness.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await receiverHarness.runtime.flushAll();
    receiverHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await receiverHarness.runtime.flushAll();
    receiverHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"aware"}',
      ),
    );
    await receiverHarness.runtime.flushAll();
    expect(receiverHarness.bridge.sentControl.where((entry) => entry.$2['type'] == 'Accept'), isNotEmpty);
    final openAware = receiverHarness.adapter.calls.where((call) => call.method == NearbyMethodNames.openAwarePath).single;
    expect(openAware.args['rid'], advertisedRid);
    expect(openAware.args['initiator'], isFalse);
    expect(openAware.args['localPort'], 53317);
    expect((openAware.args['passphrase'] as String).isNotEmpty, isTrue);
    final linkParameters = receiverHarness.bridge.sentControl.where((entry) => entry.$2['type'] == 'LinkParameters').single.$2;
    expect(linkParameters['path'], 'aware');
    expect(linkParameters['awarePassphrase'], openAware.args['passphrase']);

    // Sender side: peer accepts aware and supplies LinkParameters; runtime
    // opens the subscriber path with initiator=true and the attempt rid.
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[];
    final senderHarness = await createHarness();
    await senderHarness.runtime.applyTrustUpdate(rememberedFingerprints: <String>{_peerFp});
    await senderHarness.runtime.flushAll();
    await senderHarness.runtime.startSearch();
    await senderHarness.runtime.flushAll();
    final senderDescriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapAwareControl | kCapAwareData,
      random: Random(42),
    );
    senderHarness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: senderDescriptor);
    senderHarness.adapter.emitObservation(source: NearbySource.aware, sourceHandle: 'aware-peer', descriptor: senderDescriptor);
    await senderHarness.runtime.flushAll();
    await senderHarness.runtime.selectCandidate(senderHarness.runtime.latestSnapshot.candidates.single.candidateId);
    await senderHarness.runtime.flushAll();
    senderHarness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await senderHarness.runtime.flushAll();
    final senderControlId = senderHarness.bridge.lastControlId!;
    final senderAttemptId = senderHarness.runtime.latestSnapshot.attempt!.attemptId;
    final senderRid = senderHarness.runtime.latestSnapshot.attempt!.rid;
    senderHarness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: senderControlId, peerFingerprint: _peerFp));
    await senderHarness.runtime.flushAll();
    senderHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: senderControlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$senderAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await senderHarness.runtime.flushAll();
    final propose = senderHarness.bridge.sentControl.where((entry) => entry.$2['type'] == 'Propose').last.$2;
    expect(propose['path'], 'aware');
    senderHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: senderControlId,
        envelopeJson: '{"v":1,"type":"Accept","attemptId":"$senderAttemptId","pathEpoch":0,"seq":2,"path":"aware"}',
      ),
    );
    await senderHarness.runtime.flushAll();
    senderHarness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: senderControlId,
        envelopeJson:
            '{"v":1,"type":"LinkParameters","attemptId":"$senderAttemptId","pathEpoch":0,"seq":3,"path":"aware","awarePassphrase":"peer-secret"}',
      ),
    );
    await senderHarness.runtime.flushAll();
    final senderOpen = senderHarness.adapter.calls.where((call) => call.method == NearbyMethodNames.openAwarePath).single;
    expect(senderOpen.args['rid'], senderRid);
    expect(senderOpen.args['initiator'], isTrue);
    expect(senderOpen.args['localPort'], 53317);
    expect(senderOpen.args['passphrase'], 'peer-secret');
  });

  test('F03: native linkFailed (including protocolError) maps to retryable LinkFailedEvent', () async {
    final harness = await createHarness();
    await harness.runtime.applyTrustUpdate(rememberedFingerprints: <String>{_peerFp});
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(43));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    harness.adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    await harness.runtime.selectCandidate(harness.runtime.latestSnapshot.candidates.single.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Accept","attemptId":"$attemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await harness.runtime.flushAll();
    final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;
    harness.adapter.emitLinkFailed(pathHandle: pathHandle, kind: NearbyPath.direct, reason: 'protocolError');
    await harness.runtime.flushAll();

    final failed = harness.applied.whereType<LinkFailedEvent>().last;
    expect(failed.failure, NearbyFailure.linkFailed);
    expect(harness.runtime.latestSnapshot.lastFailure, isNot(NearbyFailure.protocolError));
  });

  test('F05: scan requests permissions, trims sources to granted capabilities, and fails cleanly when all denied', () async {
    final deniedAdapter = _TestAdapter(capabilities: _deniedCaps());
    deniedAdapter.grantAll = false;
    final denied = await createHarness(adapter: deniedAdapter);
    final initialCaps = denied.events.whereType<NearbyPlatformCapabilitiesEvent>().last;
    expect(initialCaps.available, isFalse);
    expect(initialCaps.failure, NearbyFailure.permissionDenied);
    expect(initialCaps.capabilityFailures[NearbyCapabilityNames.bleScan], NearbyFailure.permissionDenied);
    expect(deniedAdapter.permissionRequests, isEmpty, reason: 'getCapabilities at start must not prompt');

    await denied.runtime.startSearch(durationMs: 15000);
    await denied.runtime.flushAll();
    expect(deniedAdapter.permissionRequests, hasLength(1));
    expect(
      deniedAdapter.permissionRequests.single,
      containsAll(<String>[
        NearbyCapabilityNames.bleScan,
        NearbyCapabilityNames.awareControl,
        NearbyCapabilityNames.awareData,
        NearbyCapabilityNames.direct,
      ]),
    );
    expect(deniedAdapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);
    expect(denied.runtime.latestSnapshot.scanDeadlineMs, isNull);
    expect(denied.runtime.latestSnapshot.lastFailure, NearbyFailure.permissionDenied);
    expect(
      denied.applied.whereType<ScanStartFailedEvent>().any((event) => event.generation == 1 && event.failure == NearbyFailure.permissionDenied),
      isTrue,
    );
    final capsEvent = denied.events.whereType<NearbyPlatformCapabilitiesEvent>().last;
    expect(capsEvent.available, isFalse);
    expect(capsEvent.failure, NearbyFailure.permissionDenied);
    expect(capsEvent.capabilityFailures.values, everyElement(NearbyFailure.permissionDenied));

    // Partial grant: only direct allowed -> startScan trims to direct only.
    final partialAdapter = _TestAdapter(capabilities: _deniedCaps());
    partialAdapter.grantOnlyCapabilities(<String>{NearbyCapabilityNames.direct});
    final partial = await createHarness(adapter: partialAdapter);
    await partial.runtime.startSearch(durationMs: 15000);
    await partial.runtime.flushAll();
    final scanCall = partialAdapter.calls.where((call) => call.method == NearbyMethodNames.startScan).single;
    expect(scanCall.args['ble'], isFalse);
    expect(scanCall.args['aware'], isFalse);
    expect(scanCall.args['direct'], isTrue);
    expect(scanCall.args['generation'], 1);
    expect(partial.runtime.latestSnapshot.scanDeadlineMs, isNotNull);
    final partialCaps = partial.events.whereType<NearbyPlatformCapabilitiesEvent>().last;
    expect(partialCaps.available, isTrue);
    expect(partialCaps.failure, isNull);
    expect(partialCaps.capabilityFailures[NearbyCapabilityNames.bleScan], NearbyFailure.permissionDenied);
  });

  test('F05: advertising requests permissions, trims descriptor capabilities, and fails when nothing is available', () async {
    final deniedAdapter = _TestAdapter(capabilities: _deniedCaps());
    deniedAdapter.grantAll = false;
    final denied = await createHarness(adapter: deniedAdapter);
    await denied.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await denied.runtime.flushAll();
    expect(deniedAdapter.permissionRequests, hasLength(1));
    expect(
      deniedAdapter.permissionRequests.single,
      containsAll(<String>[
        NearbyCapabilityNames.bleAdvertise,
        NearbyCapabilityNames.gattServer,
        NearbyCapabilityNames.awareControl,
        NearbyCapabilityNames.awareData,
        NearbyCapabilityNames.direct,
        NearbyCapabilityNames.hostHotspot,
        NearbyCapabilityNames.joinHotspot,
      ]),
    );
    expect(deniedAdapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), isEmpty);
    expect(denied.runtime.latestSnapshot.advertising, isFalse);
    expect(denied.runtime.latestSnapshot.lastFailure, NearbyFailure.permissionDenied);
    expect(denied.applied.whereType<AdvertisingStartFailedEvent>(), isNotEmpty);

    final partialAdapter = _TestAdapter(capabilities: _deniedCaps());
    partialAdapter.grantOnlyCapabilities(<String>{NearbyCapabilityNames.bleAdvertise, NearbyCapabilityNames.gattServer});
    final partial = await createHarness(adapter: partialAdapter);
    await partial.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await partial.runtime.flushAll();
    // A capability update may refresh the descriptor with StopAdvertising +
    // StartAdvertising; the final StartAdvertising call must carry the
    // trimmed capabilities.
    final advertiseCalls = partialAdapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising).toList();
    final advertiseCall = advertiseCalls.last;
    expect(advertiseCall.args['capabilities'], kCapGattControl);
    expect(advertiseCall.args['roles'], kRoleReceive);
    final encoded = (advertiseCall.args['descriptor'] as List<int>);
    final decoded = NearbyDescriptor.decode(encoded);
    expect(decoded.capabilities, kCapGattControl);
    expect(decoded.roles, kRoleReceive);
    expect(partial.runtime.latestSnapshot.advertising, isTrue);

    // startScan returning false must surface ScanStartFailed and stop scanning.
    final failing = await createHarness();
    failing.adapter.scanResult = false;
    await failing.runtime.startSearch(durationMs: 15000);
    await failing.runtime.flushAll();
    expect(failing.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), hasLength(1));
    expect(failing.applied.whereType<ScanStartFailedEvent>(), isNotEmpty);
    expect(failing.runtime.latestSnapshot.scanDeadlineMs, isNull);
  });

  test('F06: aware controlCreate passes maxMessageSize and early control chunks keep message boundaries', () async {
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();

    harness.adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'aware-in-2', data: Uint8List.fromList(<int>[1, 2, 3])),
    );
    harness.adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'aware-in-2', data: Uint8List.fromList(<int>[4, 5])),
    );
    await harness.runtime.flushAll();
    harness.adapter.emit(
      const NearbyNativeControlOpenedEvent(transportId: 'aware-in-2', tlsClient: true, maxMessageSize: 2048),
    );
    await harness.runtime.flushAll();
    final create = harness.bridge.controlCreates.single;
    expect(create.$2, 'aware');
    expect(create.$5, 2048);
    final controlId = harness.bridge.lastControlId!;
    final feeds = harness.bridge.controlFeeds.where((entry) => entry.$1 == controlId).map((entry) => entry.$2).toList();
    expect(feeds, <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
    ]);
  });

  test('F06: writeControl false disconnects the bound control session', () async {
    final harness = await createHarness();
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(51));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    await harness.runtime.selectCandidate(harness.runtime.latestSnapshot.candidates.single.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();

    harness.adapter.rejectWrite = true;
    harness.bridge.emit(NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[0x16, 0x03]));
    await harness.runtime.flushAll();
    expect(harness.bridge.controlCloses, contains(controlId));
    expect(
      harness.adapter.calls.where((call) => call.method == NearbyMethodNames.closeControl).any((call) => call.args['transportId'] == 'transport-1'),
      isTrue,
    );
    expect(
      harness.applied.whereType<ControlDisconnectedEvent>().any((event) => event.failure == NearbyFailure.linkFailed),
      isTrue,
    );
    expect(harness.runtime.latestSnapshot.attempt, anyOf(isNull, predicate<NearbyAttempt>((attempt) => attempt.phase == NearbyPhase.failed)));
  });

  test('F10: inbound Hello is rejected outside the advertised window/rid and wrong-attempt messages close the session', () async {
    // Wrong rid while advertising -> Reject, no attempt.
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    final wrongAttemptId = newNearbyId(Random(61));
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$wrongAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"${newNearbyId(Random(62))}","capabilities":$kCapGattControl,"pairing":"none","stream":"gatt"}',
      ),
    );
    await harness.runtime.flushAll();
    expect(harness.runtime.latestSnapshot.attempt, isNull);
    expect(harness.applied.whereType<IncomingAttemptEvent>(), isEmpty);
    expect(harness.applied.whereType<ControlConnectedEvent>(), isEmpty);
    expect(
      harness.bridge.sentControl.any((entry) => entry.$2['type'] == 'Reject' && entry.$2['attemptId'] == wrongAttemptId),
      isTrue,
    );
    expect(harness.bridge.controlCloses, contains(controlId));

    // Expired visibility window (clock-driven) -> Reject, no attempt.
    var now = 1000;
    final timed = await createHarness(clock: () => now);
    await timed.runtime.setAdvertising(enabled: true, durationMs: 100);
    await timed.runtime.flushAll();
    final expiredRid = timed.runtime.latestSnapshot.advertisingRid!;
    now = 1101;
    await timed.runtime.applyTick();
    await timed.runtime.flushAll();
    expect(timed.runtime.latestSnapshot.advertising, isFalse);
    final expiredAttemptId = newNearbyId(Random(63));
    timed.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-2'));
    await timed.runtime.flushAll();
    final expiredControlId = timed.bridge.lastControlId!;
    timed.bridge.emit(NearbyRustControlHandshakeEvent(controlId: expiredControlId, peerFingerprint: _peerFp));
    await timed.runtime.flushAll();
    timed.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: expiredControlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$expiredAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$expiredRid","capabilities":$kCapGattControl,"pairing":"none","stream":"gatt"}',
      ),
    );
    await timed.runtime.flushAll();
    expect(timed.runtime.latestSnapshot.attempt, isNull);
    expect(timed.applied.whereType<IncomingAttemptEvent>(), isEmpty);
    expect(
      timed.bridge.sentControl.any((entry) => entry.$2['type'] == 'Reject' && entry.$2['attemptId'] == expiredAttemptId),
      isTrue,
    );

    // Bound control session: a Confirm naming another attempt is a protocol
    // error and closes only this session.
    final bound = await createHarness();
    await bound.runtime.applyTrustUpdate(rememberedFingerprints: <String>{_peerFp});
    await bound.runtime.startSearch();
    await bound.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(64));
    bound.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await bound.runtime.flushAll();
    await bound.runtime.selectCandidate(bound.runtime.latestSnapshot.candidates.single.candidateId);
    await bound.runtime.flushAll();
    bound.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await bound.runtime.flushAll();
    final boundControlId = bound.bridge.lastControlId!;
    final attemptId = bound.runtime.latestSnapshot.attempt!.attemptId;
    bound.bridge.emit(NearbyRustControlHandshakeEvent(controlId: boundControlId, peerFingerprint: _peerFp));
    await bound.runtime.flushAll();
    final otherAttempt = newNearbyId(Random(65));
    bound.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: boundControlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$otherAttempt","pathEpoch":0,"seq":9}',
      ),
    );
    await bound.runtime.flushAll();
    expect(bound.applied.whereType<PeerConfirmedEvent>(), isEmpty);
    expect(bound.bridge.controlCloses, contains(boundControlId));
    expect(
      bound.applied.whereType<ControlDisconnectedEvent>().any(
        (event) => event.attemptId == attemptId && event.failure == NearbyFailure.protocolError,
      ),
      isTrue,
    );
  });

  test('F12: LAN probe reports the verified endpoint with scope and networkGeneration; epoch change re-probes', () async {
    var callCount = 0;
    final probe = _LanProbe(
      onProbe: (host, port) {
        callCount += 1;
        return host == 'fe80::20%9' && callCount >= 1;
      },
    );
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.30', port: 53317),
      NearbyLanEndpoint(host: 'fe80::20%9', port: 53318),
    ];
    NearbyRuntimeHooks.lanProbe = probe;

    final harness = await createHarness();
    await harness.runtime.applyTrustUpdate(rememberedFingerprints: <String>{_peerFp});
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(71));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    final candidate = harness.runtime.latestSnapshot.candidates.single;
    await harness.runtime.selectCandidate(candidate.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();

    expect(probe.calls, <String>['$_peerFp@192.168.1.30:53317', '$_peerFp@fe80::20%9:53318']);
    final lanEvent = harness.applied.whereType<LanReachabilityEvent>().lastWhere((event) => event.attemptId == attemptId);
    expect(lanEvent.reachable, isTrue);
    expect(lanEvent.host, 'fe80::20%9');
    expect(lanEvent.port, 53318);
    expect(lanEvent.candidateId, candidate.candidateId);
    expect(lanEvent.peerFingerprint, _peerFp);
    expect(lanEvent.networkGeneration, 0);

    // Remote confirmation selects LAN using the verified host/port.
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    final target = harness.runtime.latestSnapshot.target;
    expect(target, isNotNull);
    expect(target!.path, NearbyPath.lan);
    expect(target.remoteHost, 'fe80::20%9');
    expect(target.remotePort, 53318);

    // Capabilities change bumps networkGeneration and invalidates the cache.
    harness.adapter.emitCapabilitiesChanged(harness.adapter.capabilities);
    await harness.runtime.flushAll();
    expect(probe.calls, hasLength(4));
    final refreshed = harness.applied.whereType<LanReachabilityEvent>().lastWhere(
      (event) => event.attemptId == attemptId && event.networkGeneration == 1,
    );
    expect(refreshed.reachable, isTrue);
    expect(refreshed.host, 'fe80::20%9');
  });

  test('F13: closePath failure never reports release or lifts the restriction until native confirms closed', () async {
    final port = _ScriptedDiscoveryPort();
    final harness = await createHarness(discovery: port);
    await pushScripted(harness, const <NearbyEffect>[BeginEntranceRestrictionEffect(reason: 'test')], restrictedEntrance: true);
    await pushScripted(
      harness,
      <NearbyEffect>[
        OpenPathEffect(
          attemptId: 'attempt-1',
          path: NearbyPath.direct,
          pathEpoch: 0,
          pathHandle: 'ph-close',
          localRole: kRoleSend,
          deadlineMs: 0,
        ),
      ],
      restrictedEntrance: true,
    );
    harness.adapter.failNextClosePath = true;
    await pushScripted(
      harness,
      const <NearbyEffect>[
        ReleasePathEffect(attemptId: 'attempt-1', pathEpoch: 0, pathHandle: 'ph-close', reason: 'failed'),
      ],
      restrictedEntrance: true,
    );
    expect(harness.adapter.closePathAttempts, 1);
    expect(harness.applied.whereType<PathReleasedEvent>(), isEmpty);
    expect(harness.bridge.entranceEnds, isEmpty);
    expect(harness.runtime.debugPathRecordCount, 1);

    await pushScripted(harness, const <NearbyEffect>[EndEntranceRestrictionEffect(reason: 'failed')], restrictedEntrance: false);
    expect(harness.bridge.entranceEnds, isEmpty, reason: 'unconfirmed native close must keep the entrance restricted');

    await harness.runtime.injectNativeEvent(const NearbyNativePathClosedEvent(pathHandle: 'ph-close'));
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<PathReleasedEvent>(), isNotEmpty);
    expect(harness.bridge.entranceEnds, hasLength(1));
    expect(harness.runtime.debugPathRecordCount, 0);
  });

  test('F13: releaseLease failure withholds PathReleased/entranceEnd until a successful idempotent retry', () async {
    final harness = await createHarness();
    final route = await _driveSenderToDirectTarget(harness);
    harness.bridge.failReleaseLeaseIds.add('1');
    await harness.runtime.cancelAttempt(route.attemptId);
    await harness.runtime.flushAll();
    harness.adapter.emitPathClosed(route.pathHandle);
    await harness.runtime.flushAll();
    expect(harness.bridge.releasedLeases, isEmpty);
    expect(harness.applied.whereType<PathReleasedEvent>(), isEmpty);
    expect(harness.bridge.entranceEnds, isEmpty);
    expect(harness.runtime.debugPathRecordCount, 1);

    harness.bridge.failReleaseLeaseIds.clear();
    harness.adapter.emitPathClosed(route.pathHandle);
    await harness.runtime.flushAll();
    expect(harness.bridge.releasedLeases, <String>['1']);
    expect(harness.applied.whereType<PathReleasedEvent>(), isNotEmpty);
    expect(harness.bridge.entranceEnds, hasLength(1));
    expect(harness.runtime.debugPathRecordCount, 0);
  });

  test('F13: pathClosed before grant/bind releases the active lease once and reports release', () async {
    final harness = await createHarness();
    final route = await _driveSenderToDirectReady(harness);
    expect(harness.bridge.leases, hasLength(1));
    expect(harness.runtime.latestSnapshot.target, isNull);

    harness.adapter.emitPathClosed(route.pathHandle);
    await harness.runtime.flushAll();
    expect(harness.bridge.releasedLeases, <String>['1']);
    expect(harness.bridge.directBinds, isEmpty);
    expect(harness.applied.whereType<PathReleasedEvent>().any((event) => event.pathHandle == route.pathHandle), isTrue);
    expect(harness.runtime.debugPendingBindsCount, 0);
  });

  test('F15: hotspot/local addresses never use wildcard fallbacks and bindExpect uses the temporary local IP', () async {
    // The direct receiver case is covered in F02/F15 above; verify the local
    // address list omits any service port and never injects 0.0.0.0/::.
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    final advertisedRid = harness.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(81));
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await harness.runtime.flushAll();
    await harness.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await harness.runtime.flushAll();
    final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;
    harness.adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.1.1.2',
      port: kNearbyDirectControlPort,
      localAddress: '10.1.1.1',
      interfaceName: 'p2p1',
      networkRef: '777',
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":3,"path":"direct","port":45000,"reversePort":45000,"address":"10.1.1.2"}',
      ),
    );
    await harness.runtime.flushAll();
    final lease = harness.bridge.leases.single;
    expect(lease.localAddresses, isNotNull);
    expect(lease.localAddresses, isNot(contains('0.0.0.0')));
    expect(lease.localAddresses, isNot(contains('::')));
    expect(lease.localAddresses!.every((address) => !address.contains(':53317')), isTrue);
    expect(lease.localHost, isNot('0.0.0.0'));
    expect(lease.localPort, 0);
  });

  test('F16: server health gates scan/advertising/control/openPath and recovers only with matching certificate and real port', () async {
    // Unhealthy at creation -> scan/advertising blocked with failure events.
    final unhealthy = await createHarness(serverHealthy: false);
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);
    expect(unhealthy.applied.whereType<ScanStartFailedEvent>().single.failure, NearbyFailure.unsupported);
    expect(unhealthy.runtime.latestSnapshot.scanDeadlineMs, isNull);

    await unhealthy.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startAdvertising), isEmpty);
    expect(unhealthy.applied.whereType<AdvertisingStartFailedEvent>().single.failure, NearbyFailure.unsupported);
    expect(unhealthy.runtime.latestSnapshot.advertising, isFalse);

    // Wrong certificate hash, port 0, tls=false, v2Enabled=false all block.
    await unhealthy.runtime.updateServerHealth(healthy: true, tls: true, port: 53317, certificateHash: 'WRONG');
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);

    await unhealthy.runtime.updateServerHealth(healthy: true, tls: true, port: 0, certificateHash: _localHash);
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);

    await unhealthy.runtime.updateServerHealth(healthy: true, tls: false, port: 53317, certificateHash: _localHash);
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);

    await unhealthy.runtime.updateServerHealth(healthy: true, tls: true, port: 53317, certificateHash: _localHash, v2Enabled: false);
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);

    // Matching health recovers scan.
    await unhealthy.runtime.updateServerHealth(healthy: true, tls: true, port: 53317, certificateHash: _localHash, v2Enabled: true);
    await unhealthy.runtime.startSearch(durationMs: 15000);
    await unhealthy.runtime.flushAll();
    expect(unhealthy.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), hasLength(1));
    expect(unhealthy.runtime.latestSnapshot.scanDeadlineMs, isNotNull);

    // Scripted effect gates: ConnectControl and non-LAN OpenPath do not touch
    // native when the server is unhealthy.
    final scriptedPort = _ScriptedDiscoveryPort();
    final scripted = await createHarness(discovery: scriptedPort, serverHealthy: false);
    await pushScripted(scripted, <NearbyEffect>[
      ConnectControlEffect(
        attemptId: 'attempt-x',
        candidateId: 'cand-x',
        transports: const <NearbyControlTransport>[NearbyControlTransport.bleGatt],
        sourceHandles: const <NearbySource, List<String>>{
          NearbySource.ble: <String>['h'],
        },
        deadlineMs: 0,
      ),
    ]);
    expect(scripted.adapter.calls.where((call) => call.method == NearbyMethodNames.connectControl), isEmpty);
    expect(scripted.applied.whereType<ControlDisconnectedEvent>().single.failure, NearbyFailure.unsupported);

    await pushScripted(scripted, <NearbyEffect>[
      OpenPathEffect(
        attemptId: 'attempt-x',
        path: NearbyPath.direct,
        pathEpoch: 0,
        pathHandle: 'ph-unhealthy',
        localRole: kRoleSend,
        deadlineMs: 0,
      ),
    ]);
    expect(scripted.adapter.calls.where((call) => call.method == NearbyMethodNames.openDirectGroup), isEmpty);
    expect(scripted.applied.whereType<LinkFailedEvent>().single.failure, NearbyFailure.unsupported);
    await pushScripted(scripted, const <NearbyEffect>[
      ReleasePathEffect(attemptId: 'attempt-x', pathEpoch: 0, pathHandle: 'ph-unhealthy', reason: 'cleanup'),
    ]);
    expect(scripted.applied.whereType<PathReleasedEvent>(), isNotEmpty);
  });

  test('F16: nearbyConfigure failure keeps nearby unavailable even with matching server health', () async {
    final bridge = FakeNearbyRustBridge()..nextConfigureError = StateError('configure failed');
    final harness = await createHarness(bridge: bridge, ignoreStartError: true, serverHealthy: false);
    await harness.runtime.flushAll();
    await harness.runtime.updateServerHealth(healthy: true, tls: true, port: 53317, certificateHash: _localHash);
    await harness.runtime.flushAll();
    await harness.runtime.startSearch(durationMs: 15000);
    await harness.runtime.flushAll();
    expect(harness.adapter.calls.where((call) => call.method == NearbyMethodNames.startScan), isEmpty);
    expect(harness.applied.whereType<ScanStartFailedEvent>().single.failure, NearbyFailure.unsupported);
    expect(harness.runtime.latestSnapshot.scanDeadlineMs, isNull);
  });

  test('F16: server stop clears active nearby attempts and sessions', () async {
    final harness = await createHarness();
    final configuredBefore = harness.bridge.configuredHashes.length;
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    expect(harness.runtime.latestSnapshot.advertising, isTrue);
    await harness.runtime.onServerStopped();
    await harness.runtime.flushAll();
    expect(harness.bridge.invalidateCount, greaterThanOrEqualTo(1));
    // invalidateAll clears the plugin's configured fingerprint; runtime must
    // re-run nearbyConfigure so later temporary entrances are accepted.
    expect(harness.bridge.configuredHashes.length, greaterThan(configuredBefore));
    expect(harness.bridge.configuredHashes.last, _localHash);
    expect(harness.runtime.latestSnapshot.advertising, isFalse);
    expect(harness.runtime.latestSnapshot.attempt, isNull);

    // Server start path forces re-configure even when the hash is unchanged.
    final beforeEnsure = harness.bridge.configuredHashes.length;
    await harness.runtime.ensureRustConfigured(_securityContext);
    await harness.runtime.flushAll();
    expect(harness.bridge.configuredHashes.length, greaterThan(beforeEnsure));
  });

  test('F19: issueGrant failure never sends the coordinator ticket, closes control and clears pending secrets', () async {
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    final advertisedRid = harness.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(91));
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await harness.runtime.flushAll();
    await harness.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await harness.runtime.flushAll();
    final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;
    harness.adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.1.1.2',
      port: kNearbyDirectControlPort,
      localAddress: '10.1.1.1',
      interfaceName: 'p2p1',
      networkRef: '777',
    );
    await harness.runtime.flushAll();
    harness.bridge.nextIssueGrantError = StateError('grant store failed');
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":3,"path":"direct","port":45000,"reversePort":45000,"address":"10.1.1.2"}',
      ),
    );
    await harness.runtime.flushAll();

    expect(harness.bridge.sentControl.where((entry) => entry.$2['type'] == 'Grant'), isEmpty);
    expect(harness.bridge.controlCloses, contains(controlId));
    expect(harness.runtime.debugLinkParamsCount, 0);
    expect(harness.runtime.debugPendingBindsCount, 0);
    expect(harness.runtime.debugBindExpectCount, 0);
    expect(
      harness.runtime.latestSnapshot.attempt,
      anyOf(isNull, predicate<NearbyAttempt>((attempt) => attempt.phase == NearbyPhase.failed)),
    );
    // Coordinator emits ReleasePath for the failed bind; native confirms.
    harness.adapter.emitPathClosed(pathHandle);
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<PathReleasedEvent>(), isNotEmpty);
    expect(harness.bridge.releasedLeases, contains('1'));
  });

  test('F19: bindExpect failure aborts the path before Grant and clears pending maps', () async {
    final harness = await createHarness();
    await harness.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await harness.runtime.flushAll();
    final advertisedRid = harness.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(92));
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await harness.runtime.flushAll();
    await harness.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flushAll();
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await harness.runtime.flushAll();
    final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;
    harness.adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.1.1.2',
      port: kNearbyDirectControlPort,
      localAddress: '10.1.1.1',
      interfaceName: 'p2p1',
      networkRef: '777',
    );
    await harness.runtime.flushAll();
    harness.bridge.nextBindExpectError = StateError('bindExpect failed');
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":3,"path":"direct","port":45000,"reversePort":45000,"address":"10.1.1.2"}',
      ),
    );
    await harness.runtime.flushAll();

    expect(harness.bridge.bindExpectations, isEmpty);
    expect(harness.bridge.grants, isEmpty);
    expect(harness.bridge.sentControl.where((entry) => entry.$2['type'] == 'Grant'), isEmpty);
    expect(harness.bridge.controlCloses, contains(controlId));
    expect(harness.runtime.debugLinkParamsCount, 0);
    expect(harness.runtime.debugPendingBindsCount, 0);
    expect(harness.runtime.debugBindExpectCount, 0);
    harness.adapter.emitPathClosed(pathHandle);
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<PathReleasedEvent>(), isNotEmpty);
    expect(harness.bridge.releasedLeases, contains('1'));
    expect(
      harness.runtime.latestSnapshot.attempt,
      anyOf(isNull, predicate<NearbyAttempt>((attempt) => attempt.phase == NearbyPhase.failed)),
    );
  });

  test('F19: bind success and attempt cancellation clear link params, pending binds and expectations', () async {
    final sender = await createHarness();
    await _driveSenderToDirectTarget(sender);
    expect(sender.runtime.debugPendingBindsCount, 0);
    expect(sender.runtime.debugLinkParamsCount, 0);
    expect(sender.runtime.debugBindExpectCount, 0);

    // Receiver aware attempt stores link params, then cancels before binding.
    final receiver = await createHarness();
    await receiver.runtime.setAdvertising(enabled: true, durationMs: 120000);
    await receiver.runtime.flushAll();
    final advertisedRid = receiver.runtime.latestSnapshot.advertisingRid!;
    final peerAttemptId = newNearbyId(Random(93));
    receiver.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1'));
    await receiver.runtime.flushAll();
    final controlId = receiver.bridge.lastControlId!;
    receiver.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await receiver.runtime.flushAll();
    receiver.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapAwareControl | kCapAwareData},"pairing":"none","stream":"gatt"}',
      ),
    );
    await receiver.runtime.flushAll();
    await receiver.runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await receiver.runtime.flushAll();
    receiver.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await receiver.runtime.flushAll();
    receiver.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"aware"}',
      ),
    );
    await receiver.runtime.flushAll();
    expect(receiver.runtime.debugLinkParamsCount, 1);
    await receiver.runtime.cancelAttempt(peerAttemptId);
    await receiver.runtime.flushAll();
    expect(receiver.runtime.debugLinkParamsCount, 0);
    expect(receiver.runtime.debugPendingBindsCount, 0);
    expect(receiver.runtime.debugBindExpectCount, 0);
  });

  test('F11: control disconnect after bind keeps the committed target ready', () async {
    final harness = await createHarness();
    await _driveSenderToDirectTarget(harness);
    expect(harness.runtime.latestSnapshot.target, isNotNull);
    harness.adapter.emitControlClosed(transportId: 'transport-1', reason: 'closed');
    await harness.runtime.flushAll();
    expect(harness.runtime.latestSnapshot.target, isNotNull);
    expect(harness.runtime.latestSnapshot.target!.leaseId, '1');
    expect(harness.events.whereType<NearbyCancelTransferEvent>(), isEmpty);
    expect(harness.runtime.latestSnapshot.attempt?.phase, isNot(NearbyPhase.failed));
  });

  test('F20: LAN probe does not block the queue; messages buffer boundedly and are ordered after Connected', () async {
    final pending = Completer<bool>();
    final probe = _LanProbe(pending: pending);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.40', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    final harness = await createHarness();
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(101));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    final candidate = harness.runtime.latestSnapshot.candidates.single;
    await harness.runtime.selectCandidate(candidate.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));

    // Queue-only flush must return while the probe is still pending.
    await harness.runtime.flush();
    expect(probe.calls, hasLength(1));
    expect(harness.applied.whereType<ControlConnectedEvent>(), isEmpty);

    // Another event processed while the probe is pending (not blocked).
    final other = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapDirect, random: Random(102));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-other', descriptor: other);
    await harness.runtime.flush();
    expect(harness.runtime.latestSnapshot.candidates.any((item) => item.rid == other.rid), isTrue);
    expect(harness.applied.whereType<ControlConnectedEvent>(), isEmpty);

    // Control message for the probing session is buffered until Connected.
    harness.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await harness.runtime.flush();
    expect(harness.applied.whereType<PeerConfirmedEvent>(), isEmpty);

    pending.complete(true);
    await harness.runtime.flushAll();
    final lanIndex = harness.applied.indexWhere((event) => event is LanReachabilityEvent && event.attemptId == attemptId && event.reachable);
    final connectedIndex = harness.applied.indexWhere((event) => event is ControlConnectedEvent);
    final confirmedIndex = harness.applied.indexWhere((event) => event is PeerConfirmedEvent);
    expect(lanIndex, greaterThanOrEqualTo(0));
    expect(lanIndex, lessThan(connectedIndex));
    expect(connectedIndex, lessThan(confirmedIndex));
    expect(harness.bridge.controlCloses, isEmpty);
  });

  test('F20: bounded per-session buffer disconnects slow consumers and cancellation drops pending probe results', () async {
    final pending = Completer<bool>();
    final probe = _LanProbe(pending: pending);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.41', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    final harness = await createHarness();
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(103));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    await harness.runtime.selectCandidate(harness.runtime.latestSnapshot.candidates.single.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flush();
    for (var i = 0; i < 70; i++) {
      harness.bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: controlId,
          envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":$i}',
        ),
      );
    }
    await harness.runtime.flush();
    expect(harness.bridge.controlCloses, contains(controlId));
    expect(harness.events.whereType<NearbyRuntimeErrorEvent>().any((event) => event.code == 'control:controlBufferOverflow'), isTrue);
    // The cancelled/closed probe result must be dropped after completion.
    pending.complete(true);
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<ControlConnectedEvent>(), isEmpty);
    expect(harness.applied.whereType<PeerConfirmedEvent>(), isEmpty);
  });

  test('F20: cancellation during an in-flight probe discards the result', () async {
    final pending = Completer<bool>();
    final probe = _LanProbe(pending: pending);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.42', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    final harness = await createHarness();
    await harness.runtime.startSearch();
    await harness.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(104));
    harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await harness.runtime.flushAll();
    await harness.runtime.selectCandidate(harness.runtime.latestSnapshot.candidates.single.candidateId);
    await harness.runtime.flushAll();
    harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await harness.runtime.flushAll();
    final controlId = harness.bridge.lastControlId!;
    final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
    harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
    await harness.runtime.flush();
    await harness.runtime.cancelAttempt(attemptId);
    await harness.runtime.flush();
    pending.complete(true);
    await harness.runtime.flushAll();
    expect(harness.applied.whereType<ControlConnectedEvent>(), isEmpty);
    expect(harness.applied.whereType<LanReachabilityEvent>(), isEmpty);
  });

  test('F20: upload progress is coalesced per task while terminal events are never merged or dropped', () async {
    final uploadEvents = <NearbyUploadEngineEvent>[];
    final harness = await createHarness(uploadEvents: uploadEvents);
    for (var i = 1; i <= 5; i++) {
      harness.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 7, fraction: i / 5));
    }
    harness.bridge.emit(NearbyRustDirectUploadFinishedEvent(taskId: 7));
    harness.bridge.emit(NearbyRustDirectUploadFailedEvent(taskId: 8, error: 'status_422'));
    await harness.runtime.flushAll();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await harness.runtime.flushAll();

    expect(uploadEvents.whereType<NearbyUploadFinishedEvent>(), hasLength(1));
    expect(uploadEvents.whereType<NearbyUploadFailedEvent>().single.error, 'status_422');
    final progress = uploadEvents.whereType<NearbyUploadProgressEvent>().where((event) => event.taskId == 7).toList();
    expect(progress, isNotEmpty);
    expect(progress.length, lessThan(5), reason: 'burst progress should be coalesced');
    expect(progress.last.fraction, 1.0);
  });
}

class _RouteInfo {
  final String attemptId;
  final String controlId;
  final String pathHandle;

  const _RouteInfo({required this.attemptId, required this.controlId, required this.pathHandle});
}

Future<_RouteInfo> _driveSenderToDirectReady(_Harness harness) async {
  await harness.runtime.applyTrustUpdate(rememberedFingerprints: <String>{_peerFp});
  await harness.runtime.flushAll();
  await harness.runtime.startSearch();
  await harness.runtime.flushAll();
  final descriptor = NearbyDescriptor.random(
    roles: kRoleReceive,
    capabilities: kCapGattControl | kCapDirect,
    random: Random(21),
  );
  harness.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor, displayName: 'Peer');
  harness.adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor, displayName: 'Peer');
  await harness.runtime.flushAll();
  final candidate = harness.runtime.latestSnapshot.candidates.single;
  await harness.runtime.selectCandidate(candidate.candidateId);
  await harness.runtime.flushAll();
  harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
  await harness.runtime.flushAll();
  final controlId = harness.bridge.lastControlId!;
  final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
  harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: _peerFp));
  await harness.runtime.flushAll();
  harness.bridge.emit(
    NearbyRustControlMessageEvent(
      controlId: controlId,
      envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
    ),
  );
  await harness.runtime.flushAll();
  harness.bridge.emit(
    NearbyRustControlMessageEvent(
      controlId: controlId,
      envelopeJson: '{"v":1,"type":"Accept","attemptId":"$attemptId","pathEpoch":0,"seq":2,"path":"direct"}',
    ),
  );
  await harness.runtime.flushAll();
  final pathHandle = harness.runtime.latestSnapshot.attempt!.pathHandle!;
  harness.adapter.emitLinkReady(
    pathHandle: pathHandle,
    kind: NearbyPath.direct,
    host: '10.79.1.1',
    port: kNearbyDirectControlPort,
    localAddress: '10.79.1.2',
    interfaceName: 'p2p0',
    networkRef: '12345',
  );
  await harness.runtime.flushAll();
  harness.bridge.emit(
    NearbyRustControlMessageEvent(
      controlId: controlId,
      envelopeJson:
          '{"v":1,"type":"Ready","attemptId":"$attemptId","pathEpoch":0,"seq":3,"path":"direct","port":41000,"reversePort":41000,"address":"10.79.1.1"}',
    ),
  );
  await harness.runtime.flushAll();
  return _RouteInfo(attemptId: attemptId, controlId: controlId, pathHandle: pathHandle);
}

Future<_RouteInfo> _driveSenderToDirectTarget(_Harness harness) async {
  final route = await _driveSenderToDirectReady(harness);
  final ticket = newNearbyTicket(Random(8));
  harness.bridge.emit(
    NearbyRustControlMessageEvent(
      controlId: route.controlId,
      envelopeJson: '{"v":1,"type":"Grant","attemptId":"${route.attemptId}","pathEpoch":0,"seq":4,"ticket":"$ticket","expiresInMs":60000}',
    ),
  );
  await harness.runtime.flushAll();
  expect(harness.runtime.latestSnapshot.target, isNotNull);
  return route;
}
