import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'support.dart';

class _FakeLanProbe implements NearbyLanProbe {
  final bool? result;
  final Future<bool>? pending;
  final List<String> calls = <String>[];

  _FakeLanProbe({this.result, this.pending});

  @override
  Future<bool> probe({required String fingerprint, required String host, required int port}) {
    calls.add('$fingerprint@$host:$port');
    return pending ?? Future<bool>.value(result ?? false);
  }
}

void main() {
  final peerFp = 'A1B2C3D4' * 8;
  final localHash = 'F0E1D2C3' * 8;
  final identity = StoredSecurityContext(
    privateKey: 'private-key',
    publicKey: 'public-key',
    certificate: 'certificate',
    certificateHash: localHash,
  );

  late FakeNearbyAdapter adapter;
  late FakeNearbyRustBridge bridge;
  late FakeNearbyDiscoveryPort port;
  late NearbyRuntime runtime;
  late List<NearbyRuntimeEvent> runtimeEvents;

  setUp(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    adapter = FakeNearbyAdapter();
    bridge = FakeNearbyRustBridge();
    port = FakeNearbyDiscoveryPort();
    runtimeEvents = <NearbyRuntimeEvent>[];
    runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: port,
      localPort: () => 53317,
      securityContext: () => identity,
      lanProbeTimeout: const Duration(milliseconds: 120),
    );
    runtime.events.listen(runtimeEvents.add);
    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: localHash,
      v2Enabled: true,
    );
    await runtime.flushAll();
  });

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    await runtime.dispose();
  });

  test('StartAdvertising sends the 20 byte descriptor from the coordinator', () async {
    await runtime.setAdvertising(enabled: true, durationMs: 120000);
    await runtime.flushAll();
    final call = adapter.calls.lastWhere((entry) => entry.method == NearbyMethodNames.startAdvertising);
    final descriptorBytes = call.args['descriptor'] as List<int>;
    expect(descriptorBytes, hasLength(kNearbyDescriptorLength));
    final snapshot = runtime.latestSnapshot;
    expect(snapshot.advertising, isTrue);
    final rid = snapshot.advertisingRid!;
    expect(rid, isNotEmpty);
    expect(call.args['rid'], rid);
    expect(
      descriptorBytes,
      NearbyDescriptor(
        roles: kRoleSend | kRoleReceive,
        capabilities: runtime.localCapabilities,
        rid: rid,
      ).encode(),
    );
  });

  test('control handshake, hello, verification, path open, lease activation and unique commit', () async {
    await runtime.startSearch();
    await runtime.flushAll();
    expect(runtime.latestSnapshot.generation, 1);

    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(21),
    );
    adapter.emitObservation(
      source: NearbySource.ble,
      sourceHandle: 'ble-peer',
      descriptor: descriptor,
      displayName: 'Peer',
    );
    adapter.emitObservation(
      source: NearbySource.direct,
      sourceHandle: 'direct-peer',
      descriptor: descriptor,
      displayName: 'Peer',
    );
    await runtime.flushAll();
    final candidate = runtime.latestSnapshot.candidates.single;

    await runtime.selectCandidate(candidate.candidateId);
    await runtime.flushAll();
    expect(
      adapter.calls.where((call) => call.method == NearbyMethodNames.connectControl).single.args,
      <String, Object?>{
        'transport': 'bleGatt',
        'sourceHandle': 'ble-peer',
        'host': null,
        'port': null,
      },
    );
    expect(bridge.controlCreates, isEmpty);
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await runtime.flushAll();
    final controlCreate = bridge.controlCreates.single;
    expect(controlCreate.$1, 'sender');
    expect(controlCreate.$2, 'gatt');
    expect(controlCreate.$4, isTrue);
    final controlId = bridge.lastControlId!;
    final attemptId = runtime.latestSnapshot.attempt!.attemptId;

    // Inbound control bytes are fed to the Rust TLS engine; outbound TLS bytes
    // are written back to the native control transport.
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'transport-1', data: Uint8List.fromList(<int>[1, 2, 3])),
    );
    await runtime.flushAll();
    expect(bridge.controlFeeds.single.$1, controlId);
    expect(bridge.controlFeeds.single.$2, <int>[1, 2, 3]);
    bridge.emit(NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[4, 5]));
    await runtime.flushAll();
    expect(
      adapter.calls.where((call) => call.method == NearbyMethodNames.writeControl).single.args,
      <String, Object?>{
        'transportId': 'transport-1',
        'data': <int>[4, 5],
      },
    );

    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFp));
    await runtime.flushAll();
    final lanProbeIndex = port.appliedEvents.indexWhere(
      (event) => event is LanReachabilityEvent && !event.reachable,
    );
    final controlConnectedIndex = port.appliedEvents.indexWhere((event) => event is ControlConnectedEvent);
    expect(lanProbeIndex, greaterThanOrEqualTo(0));
    expect(lanProbeIndex, lessThan(controlConnectedIndex));
    final hello = bridge.sentControl.first.$2;
    expect(hello['type'], 'Hello');
    expect(hello['role'], 'sender');
    expect(hello['rid'], descriptor.rid);
    expect(hello['capabilities'], runtime.localCapabilities);
    expect(hello['stream'], 'gatt');
    expect(hello['pairing'], 'none');
    expect(runtime.latestSnapshot.attempt!.phase, NearbyPhase.verifying);
    expect(runtimeEvents.whereType<NearbyVerificationRequestedEvent>().single.peerFingerprint, peerFp);

    await runtime.verificationResult(attemptId: attemptId, accepted: true);
    await runtime.flushAll();
    final confirm = bridge.sentControl.last.$2;
    expect(confirm['type'], 'Confirm');
    expect(confirm['attemptId'], attemptId);
    expect(confirm['pathEpoch'], 0);

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await runtime.flushAll();
    final propose = bridge.sentControl.last.$2;
    expect(propose['type'], 'Propose');
    expect(propose['path'], 'direct');

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Accept","attemptId":"$attemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await runtime.flushAll();
    final openCall = adapter.calls.lastWhere((call) => call.method == NearbyMethodNames.openDirectGroup);
    expect(openCall.args['serviceHandle'], 'direct-peer');
    final pathHandle = runtime.latestSnapshot.attempt!.pathHandle!;
    expect(openCall.args['pathHandle'], pathHandle);

    // Native direct linkReady carries the control port (53318); the lease is
    // deferred until the peer Ready message provides the v2 server endpoint.
    adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.79.1.1',
      port: kNearbyDirectControlPort,
      localAddress: '10.79.1.2',
      interfaceName: 'p2p0',
      networkRef: '12345',
    );
    await runtime.flushAll();
    final ready = bridge.sentControl.last.$2;
    expect(ready['type'], 'Ready');
    expect(ready['path'], 'direct');
    expect(ready['port'], 53317);
    expect(ready['reversePort'], 53317);
    expect(ready['address'], '10.79.1.2');
    expect(bridge.leases, isEmpty);

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$attemptId","pathEpoch":0,"seq":3,"path":"direct","port":41000,"reversePort":41000,"address":"10.79.1.1"}',
      ),
    );
    await runtime.flushAll();
    final lease = bridge.leases.single;
    expect(lease.kind, 'direct');
    expect(lease.attemptId, attemptId);
    expect(lease.pathEpoch, 0);
    expect(lease.localRole, 'sender');
    expect(lease.expectedFingerprint, peerFp);
    expect(lease.remoteHost, '10.79.1.1');
    expect(lease.remotePort, 41000);
    expect(lease.remoteStreamId, isNull);
    expect(lease.localHost, '10.79.1.2');
    expect(lease.localPort, 0);
    expect(lease.localAddresses, <String>['10.79.1.2']);
    expect(lease.interfaceName, 'p2p0');
    expect(lease.networkRef, '12345');

    final ticket = newNearbyTicket(Random(8));
    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Grant","attemptId":"$attemptId","pathEpoch":0,"seq":4,"ticket":"$ticket","expiresInMs":60000}',
      ),
    );
    await runtime.flushAll();
    final bind = bridge.directBinds.single;
    expect(bind['leaseId'], '1');
    expect(bind['attemptId'], attemptId);
    expect(bind['pathEpoch'], 0);
    expect(bind['ticket'], ticket);
    expect(bind['senderPort'], 53317);
    expect(bind['reverseStreamId'], isNull);
    expect(bridge.markedBound, <String>['1']);

    final target = runtime.latestSnapshot.target;
    expect(target, isNotNull);
    expect(target!.attemptId, attemptId);
    expect(target.path, NearbyPath.direct);
    expect(target.leaseId, '1');
    expect(target.localRole, kRoleSend);
    expect(target.remoteHost, '10.79.1.1');
    expect(target.remotePort, 41000);
    final readyEvents = runtimeEvents.whereType<NearbySessionTargetReadyEvent>().toList();
    expect(readyEvents, hasLength(1));
    expect(readyEvents.single.target.attemptId, attemptId);

    // Cancel releases the path once, waits for native pathClosed, and releases
    // the Rust lease idempotently even if late callbacks repeat.
    await runtime.cancelAttempt(attemptId);
    await runtime.flushAll();
    final cancelEvent = runtimeEvents.whereType<NearbyCancelTransferEvent>().single;
    expect(cancelEvent.attemptId, attemptId);
    expect(cancelEvent.target?.leaseId, '1');
    expect(bridge.closingLeases, contains('1'));
    final closeCallsBefore = adapter.calls.where((call) => call.method == NearbyMethodNames.closePath).length;
    expect(closeCallsBefore, 1);

    adapter.emitPathClosed(pathHandle);
    adapter.emitPathClosed(pathHandle);
    await runtime.flushAll();
    expect(bridge.releasedLeases, <String>['1']);

    await runtime.cancelAttempt(attemptId);
    await runtime.flushAll();
    expect(adapter.calls.where((call) => call.method == NearbyMethodNames.closePath).length, 1);
    expect(bridge.releasedLeases, <String>['1']);
  });

  test('inbound receiver issues a Rust grant, registers bind expectation and commits on bound event', () async {
    final peerFingerprint = 'B2C3D4E5' * 8;
    final peerAttemptId = newNearbyId(Random(31));
    await runtime.setAdvertising(enabled: true, durationMs: 120000);
    await runtime.flushAll();
    final advertisedRid = runtime.latestSnapshot.advertisingRid!;

    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-9'));
    await runtime.flushAll();
    expect(bridge.controlCreates.single.$4, isFalse);
    expect(bridge.controlCreates.single.$2, 'gatt');
    final controlId = bridge.lastControlId!;

    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFingerprint));
    await runtime.flushAll();
    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await runtime.flushAll();
    expect(runtime.latestSnapshot.attempt!.attemptId, peerAttemptId);
    expect(runtime.latestSnapshot.attempt!.localRole, kRoleReceive);
    expect(runtime.latestSnapshot.attempt!.phase, NearbyPhase.verifying);
    final inboundLanEvents = port.appliedEvents.whereType<LanReachabilityEvent>().toList();
    expect(inboundLanEvents.any((event) => (event.candidateId ?? '').isEmpty && !event.reachable), isTrue);
    final hello = bridge.sentControl.first.$2;
    expect(hello['type'], 'Hello');
    expect(hello['role'], 'receiver');
    expect(hello['rid'], advertisedRid);
    expect(hello['attemptId'], peerAttemptId);

    await runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
    await runtime.flushAll();
    expect(bridge.sentControl.last.$2['type'], 'Confirm');

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$peerAttemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await runtime.flushAll();
    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Propose","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await runtime.flushAll();
    expect(bridge.sentControl.last.$2['type'], 'Accept');
    final pathHandle = runtime.latestSnapshot.attempt!.pathHandle!;
    expect(
      adapter.calls.where((call) => call.method == NearbyMethodNames.openDirectGroup).single.args['pathHandle'],
      pathHandle,
    );

    adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.1.1.2',
      port: kNearbyDirectControlPort,
      localAddress: '10.1.1.1',
      interfaceName: 'p2p1',
      networkRef: '777',
    );
    await runtime.flushAll();
    expect(bridge.leases, isEmpty);
    expect(bridge.sentControl.last.$2['type'], 'Ready');

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":3,"path":"direct","port":45000,"reversePort":45000,"address":"10.1.1.2"}',
      ),
    );
    await runtime.flushAll();
    final lease = bridge.leases.single;
    expect(lease.localRole, 'receiver');
    expect(lease.remoteHost, '10.1.1.2');
    expect(lease.remotePort, 45000);
    expect(lease.localHost, '10.1.1.1');
    expect(lease.localPort, 0);
    expect(lease.interfaceName, 'p2p1');
    expect(lease.networkRef, '777');
    final expectation = bridge.bindExpectations.single;
    expect(expectation.$1, peerAttemptId);
    expect(expectation.$2, 0);
    expect(expectation.$3, peerFingerprint);
    expect(expectation.$4, 45000);
    expect(expectation.$5, '10.1.1.1');

    final grant = bridge.grants.single;
    expect(grant['attemptId'], peerAttemptId);
    expect(grant['pathEpoch'], 0);
    expect(grant['receiverFingerprint'], localHash);
    expect(grant['senderFingerprint'], peerFingerprint);
    final grantMessage = bridge.sentControl.last.$2;
    expect(grantMessage['type'], 'Grant');
    expect(grantMessage['ticket'], bridge.grantTicket);
    expect(grantMessage['expiresInMs'], kNearbyTicketTtlMs);

    bridge.emit(
      NearbyRustBoundEvent(
        attemptId: peerAttemptId,
        pathEpoch: 0,
        peerFingerprint: peerFingerprint,
        remoteAddr: '10.1.1.2:45000',
        senderPort: 45000,
        reverseStreamId: null,
        leaseId: '1',
      ),
    );
    await runtime.flushAll();
    final target = runtime.latestSnapshot.target;
    expect(target, isNotNull);
    expect(target!.localRole, kRoleReceive);
    expect(target.leaseId, '1');
    expect(target.path, NearbyPath.direct);
    expect(target.remoteHost, '10.1.1.2');
    expect(target.remotePort, 45000);
    expect(runtimeEvents.whereType<NearbySessionTargetReadyEvent>().single.target.attemptId, peerAttemptId);
  });

  test('T9 regression A: sender-initiated connectControl waits for controlOpened tlsClient=false and replays early bytes', () async {
    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(51),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await runtime.flushAll();
    await runtime.selectCandidate(runtime.latestSnapshot.candidates.single.candidateId);
    await runtime.flushAll();
    expect(bridge.controlCreates, isEmpty);

    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'transport-1', data: Uint8List.fromList(<int>[1, 2, 3])),
    );
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'transport-1', data: Uint8List.fromList(<int>[4, 5])),
    );
    await runtime.flushAll();
    expect(bridge.controlCreates, isEmpty);
    expect(bridge.controlFeeds, isEmpty);

    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: false));
    await runtime.flushAll();
    final create = bridge.controlCreates.single;
    expect(create.$1, 'sender');
    expect(create.$2, 'gatt');
    expect(create.$4, isFalse);
    final controlId = bridge.lastControlId!;
    expect(bridge.controlFeeds.map((entry) => entry.$1), everyElement(controlId));
    expect(bridge.controlFeeds.map((entry) => entry.$2).toList(), <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
    ]);

    // Duplicate controlOpened is idempotent and never creates a second session.
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1'));
    await runtime.flushAll();
    expect(bridge.controlCreates, hasLength(1));
    expect(bridge.controlFeeds, hasLength(2));
  });

  test('T9 regression B: unsolicited controlOpened tlsClient=true creates TLS client and maps Hello to incoming attempt', () async {
    await runtime.setAdvertising(enabled: true, durationMs: 120000);
    await runtime.flushAll();
    final advertisedRid = runtime.latestSnapshot.advertisingRid!;

    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'auto-in-1', tlsClient: true));
    await runtime.flushAll();
    final create = bridge.controlCreates.single;
    expect(create.$1, 'receiver');
    expect(create.$2, 'gatt');
    expect(create.$4, isTrue);
    final controlId = bridge.lastControlId!;

    // Rust emits the TLS ClientHello as controlOutbound; runtime must write it
    // to the native transport even though no attempt exists yet.
    bridge.emit(
      NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[0x16, 0x03, 0x01]),
    );
    await runtime.flushAll();
    expect(
      adapter.calls.where((call) => call.method == NearbyMethodNames.writeControl).single.args,
      <String, Object?>{
        'transportId': 'auto-in-1',
        'data': <int>[0x16, 0x03, 0x01],
      },
    );

    final peerFingerprint = 'C3D4E5F6' * 8;
    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFingerprint));
    await runtime.flushAll();
    final helloAttemptId = newNearbyId(Random(52));
    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson:
            '{"v":1,"type":"Hello","attemptId":"$helloAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
      ),
    );
    await runtime.flushAll();
    final attempt = runtime.latestSnapshot.attempt;
    expect(attempt, isNotNull);
    expect(attempt!.attemptId, helloAttemptId);
    expect(attempt.localRole, kRoleReceive);
    expect(attempt.phase, NearbyPhase.verifying);
    final hello = bridge.sentControl.where((entry) => entry.$2['type'] == 'Hello').single.$2;
    expect(hello['role'], 'receiver');
    expect(hello['attemptId'], helloAttemptId);
    expect(bridge.controlCreates, hasLength(1));
  });

  test('legacy controlOpened without tlsClient treats pending as client and unprompted as server', () async {
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'legacy-in-1'));
    await runtime.flushAll();
    expect(bridge.controlCreates.single.$4, isFalse);

    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(53),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await runtime.flushAll();
    await runtime.selectCandidate(runtime.latestSnapshot.candidates.single.candidateId);
    await runtime.flushAll();
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1'));
    await runtime.flushAll();
    expect(bridge.controlCreates, hasLength(2));
    expect(bridge.controlCreates.last.$4, isTrue);
    expect(bridge.controlCreates.last.$1, 'sender');
  });

  test('early control bytes exceeding the bounded buffer close the transport without creating a session', () async {
    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(54),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await runtime.flushAll();
    await runtime.selectCandidate(runtime.latestSnapshot.candidates.single.candidateId);
    await runtime.flushAll();

    adapter.emit(
      NearbyNativeControlBytesEvent(
        transportId: 'transport-1',
        data: Uint8List.fromList(List<int>.filled(8193, 0x41)),
      ),
    );
    await runtime.flushAll();
    expect(
      adapter.calls.where((call) => call.method == NearbyMethodNames.closeControl).single.args['transportId'],
      'transport-1',
    );
    expect(bridge.controlCreates, isEmpty);
    expect(bridge.controlFeeds, isEmpty);
    expect(runtime.latestSnapshot.attempt?.failure, NearbyFailure.protocolError);

    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: false));
    await runtime.flushAll();
    expect(bridge.controlCreates, isEmpty);
  });

  test('LAN probe completes before ControlConnected and commits LAN target when reachable', () async {
    final probe = _FakeLanProbe(result: true);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.20', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    await runtime.applyTrustUpdate(rememberedFingerprints: <String>{peerFp});
    await runtime.flushAll();
    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(61),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    await runtime.flushAll();
    final candidate = runtime.latestSnapshot.candidates.single;
    await runtime.selectCandidate(candidate.candidateId);
    await runtime.flushAll();
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await runtime.flushAll();
    final controlId = bridge.lastControlId!;
    final attemptId = runtime.latestSnapshot.attempt!.attemptId;

    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFp));
    await runtime.flushAll();

    final lanEventIndex = port.appliedEvents.indexWhere(
      (event) => event is LanReachabilityEvent && event.reachable && event.candidateId == candidate.candidateId,
    );
    final connectedIndex = port.appliedEvents.indexWhere((event) => event is ControlConnectedEvent);
    expect(lanEventIndex, greaterThanOrEqualTo(0));
    expect(lanEventIndex, lessThan(connectedIndex));
    expect(probe.calls, <String>['$peerFp@192.168.1.20:53317']);
    expect(runtime.latestSnapshot.attempt!.pathOrder.first, NearbyPath.lan);
    expect(runtime.latestSnapshot.attempt!.phase, NearbyPhase.linking);

    // Remembered peer confirms locally; remote confirm completes negotiation
    // and LAN is selected directly without opening any wireless path.
    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await runtime.flushAll();
    final target = runtime.latestSnapshot.target;
    expect(target, isNotNull);
    expect(target!.path, NearbyPath.lan);
    expect(target.leaseId, isEmpty);
    expect(
      adapter.calls.where(
        (call) =>
            call.method == NearbyMethodNames.openAwarePath ||
            call.method == NearbyMethodNames.openDirectGroup ||
            call.method == NearbyMethodNames.openManagedStream,
      ),
      isEmpty,
    );
    final readyEvent = runtimeEvents.whereType<NearbySessionTargetReadyEvent>().single;
    expect(readyEvent.target.path, NearbyPath.lan);
  });

  test('LAN probe false falls back to wireless path and preserves probe-before-connected order', () async {
    final probe = _FakeLanProbe(result: false);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.21', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    await runtime.applyTrustUpdate(rememberedFingerprints: <String>{peerFp});
    await runtime.flushAll();
    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(62),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await runtime.flushAll();
    final candidate = runtime.latestSnapshot.candidates.single;
    await runtime.selectCandidate(candidate.candidateId);
    await runtime.flushAll();
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await runtime.flushAll();
    final controlId = bridge.lastControlId!;
    final attemptId = runtime.latestSnapshot.attempt!.attemptId;
    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFp));
    await runtime.flushAll();

    final lanEventIndex = port.appliedEvents.indexWhere(
      (event) => event is LanReachabilityEvent && !event.reachable && event.candidateId == candidate.candidateId,
    );
    final connectedIndex = port.appliedEvents.indexWhere((event) => event is ControlConnectedEvent);
    expect(lanEventIndex, greaterThanOrEqualTo(0));
    expect(lanEventIndex, lessThan(connectedIndex));
    expect(probe.calls, hasLength(1));
    expect(runtime.latestSnapshot.attempt!.pathOrder.first, NearbyPath.direct);

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await runtime.flushAll();
    final propose = bridge.sentControl.last.$2;
    expect(propose['type'], 'Propose');
    expect(propose['path'], 'direct');
    expect(runtime.latestSnapshot.target, isNull);
  });

  test('LAN probe hard timeout applies reachable false and falls back without deadlock', () async {
    final pending = Completer<bool>();
    final probe = _FakeLanProbe(pending: pending.future);
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => const <NearbyLanEndpoint>[
      NearbyLanEndpoint(host: '192.168.1.22', port: 53317),
    ];
    NearbyRuntimeHooks.lanProbe = probe;
    await runtime.applyTrustUpdate(rememberedFingerprints: <String>{peerFp});
    await runtime.flushAll();
    await runtime.startSearch();
    await runtime.flushAll();
    final descriptor = NearbyDescriptor.random(
      roles: kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      random: Random(63),
    );
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor);
    adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor);
    await runtime.flushAll();
    final candidate = runtime.latestSnapshot.candidates.single;
    await runtime.selectCandidate(candidate.candidateId);
    await runtime.flushAll();
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await runtime.flushAll();
    final controlId = bridge.lastControlId!;
    final attemptId = runtime.latestSnapshot.attempt!.attemptId;
    final stopwatch = Stopwatch()..start();
    bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFp));
    await runtime.flushAll(timeout: const Duration(seconds: 2));
    stopwatch.stop();
    expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(100));
    expect(probe.calls, hasLength(1));
    final lanEventIndex = port.appliedEvents.indexWhere(
      (event) => event is LanReachabilityEvent && !event.reachable && event.candidateId == candidate.candidateId,
    );
    final connectedIndex = port.appliedEvents.indexWhere((event) => event is ControlConnectedEvent);
    expect(lanEventIndex, greaterThanOrEqualTo(0));
    expect(lanEventIndex, lessThan(connectedIndex));
    expect(runtime.latestSnapshot.attempt!.pathOrder.first, NearbyPath.direct);

    bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await runtime.flushAll();
    final propose = bridge.sentControl.last.$2;
    expect(propose['type'], 'Propose');
    expect(propose['path'], 'direct');
  });
}
