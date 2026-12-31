import 'dart:async';
import 'dart:math';

import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import '../nearby_runtime/support.dart';

const int regressionAllCaps =
    kCapGattControl | kCapAwareControl | kCapAwareData | kCapDirect | kCapAppleP2p | kCapHostHotspot | kCapJoinHotspot | kCapManagedStream;
const int regressionAllRoles = kRoleSend | kRoleReceive;

const String regressionPeerFp = 'A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4A1B2C3D4';
const String regressionLocalHash = 'F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3';

final StoredSecurityContext regressionSecurityContext = StoredSecurityContext(
  privateKey: 'private-key',
  publicKey: 'public-key',
  certificate: 'certificate',
  certificateHash: regressionLocalHash,
);

const Set<NearbyPath> regressionAllPaths = <NearbyPath>{
  NearbyPath.lan,
  NearbyPath.aware,
  NearbyPath.direct,
  NearbyPath.appleP2p,
  NearbyPath.hotspot,
};

NearbyCapabilities allGrantedCapabilities() {
  return NearbyCapabilities(
    values: <String, bool>{for (final name in NearbyCapabilityNames.all) name: true},
    reasons: const <String, String>{},
  );
}

NearbyCapabilities allDeniedCapabilities() {
  return NearbyCapabilities(
    values: <String, bool>{for (final name in NearbyCapabilityNames.all) name: false},
    reasons: <String, String>{for (final name in NearbyCapabilityNames.all) name: 'permissionDenied'},
  );
}

NearbyDescriptor regressionDescriptor({int seed = 1, int roles = regressionAllRoles, int capabilities = regressionAllCaps}) {
  final rid = encodeNearbyBase64Url(List<int>.generate(16, (index) => (seed + index) & 0xFF));
  return NearbyDescriptor(version: kNearbyProtocolVersion, roles: roles, capabilities: capabilities, rid: rid);
}

/// Runtime adapter used by the QA regression tests. It extends the in-memory
/// fake adapter and adds the failure modes needed by the platform contract
/// tests while keeping every native call recorded in [calls].
class RegressionAdapter extends FakeNearbyAdapter {
  RegressionAdapter({super.capabilities});

  final List<List<String>> permissionRequests = <List<String>>[];
  bool grantAll = true;
  final Set<String> grantOnly = <String>{};
  bool scanResult = true;
  bool advertisingResult = true;
  bool rejectWrite = false;
  bool failNextClosePath = false;
  int closePathAttempts = 0;
  int startScanCalls = 0;
  int startAdvertisingCalls = 0;
  int writeControlCalls = 0;

  void grantOnlyCapabilities(Set<String> names) {
    grantAll = false;
    grantOnly
      ..clear()
      ..addAll(names);
  }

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
        reasons[name] = 'permissionDenied';
      }
    }
    this.capabilities = NearbyCapabilities(
      values: Map<String, bool>.unmodifiable(values),
      reasons: Map<String, String>.unmodifiable(reasons),
    );
    return this.capabilities;
  }

  @override
  Future<bool> startScan({
    required int generation,
    required int durationMs,
    bool ble = true,
    bool aware = true,
    bool direct = true,
  }) async {
    startScanCalls += 1;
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
    startAdvertisingCalls += 1;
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
    writeControlCalls += 1;
    await super.writeControl(transportId: transportId, data: data);
    return !rejectWrite;
  }

  @override
  Future<void> closePath({required String pathHandle}) async {
    closePathAttempts += 1;
    if (failNextClosePath) {
      failNextClosePath = false;
      throw StateError('closePath failed (injected)');
    }
    await super.closePath(pathHandle: pathHandle);
  }
}

class RegressionHarness {
  RegressionHarness({
    required this.adapter,
    required this.bridge,
    required this.discovery,
    required this.runtime,
    required this.events,
  });

  final RegressionAdapter adapter;
  final FakeNearbyRustBridge bridge;
  final FakeNearbyDiscoveryPort discovery;
  final NearbyRuntime runtime;
  final List<NearbyRuntimeEvent> events;

  List<NearbyEvent> get applied => discovery.appliedEvents;
}

/// Creates and starts a real [NearbyRuntime] wired to the fake Rust bridge, a
/// real in-process [NearbyCoordinatorHost] (via [FakeNearbyDiscoveryPort]) and
/// the supplied adapter. Server health is reported healthy unless overridden.
Future<RegressionHarness> createRegressionHarness({
  RegressionAdapter? adapter,
  FakeNearbyRustBridge? bridge,
  FakeNearbyDiscoveryPort? discovery,
  int Function()? clock,
  bool serverHealthy = true,
  List<NearbyUploadEngineEvent>? uploadEvents,
  Future<void> Function(NearbyUploadEngineEvent event)? forwardUploadEvent,
  int Function()? localPort,
}) async {
  final testAdapter = adapter ?? RegressionAdapter(capabilities: allGrantedCapabilities());
  final testBridge = bridge ?? FakeNearbyRustBridge();
  final testDiscovery =
      discovery ??
      FakeNearbyDiscoveryPort(
        host: NearbyCoordinatorHost(
          localRoles: regressionAllRoles,
          localCapabilities: kNearbyCapabilityMask,
          availablePaths: regressionAllPaths,
          clockMs: clock ?? () => 1000,
          autoTimer: false,
          random: Random(7),
        ),
      );
  final events = <NearbyRuntimeEvent>[];
  final runtime = NearbyRuntime(
    adapter: testAdapter,
    bridge: testBridge,
    discovery: testDiscovery,
    localPort: localPort ?? () => 53317,
    securityContext: () => regressionSecurityContext,
    forwardUploadEvent: forwardUploadEvent ?? (uploadEvents == null ? null : (event) async => uploadEvents.add(event)),
    lanProbeTimeout: const Duration(milliseconds: 120),
  );
  runtime.events.listen(events.add);
  await runtime.start();
  if (serverHealthy) {
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: regressionLocalHash,
      v2Enabled: true,
    );
  }
  await runtime.flushAll();
  return RegressionHarness(
    adapter: testAdapter,
    bridge: testBridge,
    discovery: testDiscovery,
    runtime: runtime,
    events: events,
  );
}

/// Drives a sender attempt to a committed direct target through the real
/// runtime/coordinator/Rust-fake path (control opened, handshake, Confirm,
/// Accept, linkReady, Ready, Grant).
Future<({String attemptId, String controlId, String pathHandle})> driveRuntimeSenderToDirectTarget(RegressionHarness harness) async {
  await harness.runtime.applyTrustUpdate(rememberedFingerprints: <String>{regressionPeerFp});
  await harness.runtime.flushAll();
  await harness.runtime.startSearch();
  await harness.runtime.flushAll();
  final descriptor = NearbyDescriptor.random(
    roles: kRoleReceive,
    capabilities: kCapGattControl | kCapDirect,
    random: Random(21),
  );
  harness.adapter.emitObservation(
    source: NearbySource.ble,
    sourceHandle: 'ble-peer',
    descriptor: descriptor,
    displayName: 'Peer',
  );
  harness.adapter.emitObservation(
    source: NearbySource.direct,
    sourceHandle: 'direct-peer',
    descriptor: descriptor,
    displayName: 'Peer',
  );
  await harness.runtime.flushAll();
  final candidate = harness.runtime.latestSnapshot.candidates.single;
  await harness.runtime.selectCandidate(candidate.candidateId);
  await harness.runtime.flushAll();
  harness.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
  await harness.runtime.flushAll();
  final controlId = harness.bridge.lastControlId!;
  final attemptId = harness.runtime.latestSnapshot.attempt!.attemptId;
  harness.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: regressionPeerFp));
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
  final ticket = newNearbyTicket(Random(8));
  harness.bridge.emit(
    NearbyRustControlMessageEvent(
      controlId: controlId,
      envelopeJson: '{"v":1,"type":"Grant","attemptId":"$attemptId","pathEpoch":0,"seq":4,"ticket":"$ticket","expiresInMs":60000}',
    ),
  );
  await harness.runtime.flushAll();
  return (attemptId: attemptId, controlId: controlId, pathHandle: pathHandle);
}

Future<void> disposeRegressionHarness(RegressionHarness harness) async {
  await harness.runtime.dispose();
  await harness.discovery.dispose();
  await harness.adapter.dispose();
}
