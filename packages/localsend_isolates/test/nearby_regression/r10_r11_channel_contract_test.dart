import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';
import 'package:localsend_isolates/util/nearby_native_channel_adapter.dart';

import '../nearby_runtime/support.dart';
import 'regression_support.dart';

/// Independent R10/R11 verification over the real production
/// [MethodChannelNearbyAdapter] and a mocked platform channel (no fake adapter
/// short-circuits the permission or write-result handling).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodsChannel = MethodChannel(NearbyChannelNames.methods);
  const eventsChannel = MethodChannel(NearbyChannelNames.events);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> methodCalls;
  late Object? Function(MethodCall call) responder;
  late MethodChannelNearbyAdapter adapter;

  FakeNearbyDiscoveryPort makeDiscovery() {
    return FakeNearbyDiscoveryPort(
      host: NearbyCoordinatorHost(
        localRoles: regressionAllRoles,
        localCapabilities: kNearbyCapabilityMask,
        availablePaths: regressionAllPaths,
        autoTimer: false,
        random: Random(7),
      ),
    );
  }

  Map<String, Object?> capabilityMap(Set<String> granted, {String deniedReason = 'permissionDenied'}) {
    final map = <String, Object?>{};
    final reasons = <String, Object?>{};
    for (final name in NearbyCapabilityNames.all) {
      final allowed = granted.contains(name);
      map[name] = allowed;
      if (!allowed) reasons[name] = deniedReason;
    }
    map['reasons'] = reasons;
    return map;
  }

  Future<void> pushEvent(Map<Object?, Object?> event) async {
    await messenger.handlePlatformMessage(
      NearbyChannelNames.events,
      const StandardMethodCodec().encodeSuccessEnvelope(event),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    methodCalls = <MethodCall>[];
    responder = (_) => null;
    messenger.setMockMethodCallHandler(methodsChannel, (call) async {
      methodCalls.add(call);
      final result = responder(call);
      if (result is PlatformException) throw result;
      if (result is Exception) throw result;
      return result;
    });
    messenger.setMockMethodCallHandler(eventsChannel, (call) async => null);
    adapter = MethodChannelNearbyAdapter();
  });

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    await adapter.dispose();
    messenger.setMockMethodCallHandler(methodsChannel, null);
    messenger.setMockMethodCallHandler(eventsChannel, null);
  });

  test('R10 production channel: all-denied search and advertising request permissions, never start, and report permissionDenied', () async {
    final granted = <String>{};
    responder = (call) {
      switch (call.method) {
        case NearbyMethodNames.getCapabilities:
          return capabilityMap(granted);
        case NearbyMethodNames.requestPermissions:
          // All permissions stay denied: the user rejected every prompt.
          return capabilityMap(granted);
        case NearbyMethodNames.startScan:
        case NearbyMethodNames.startAdvertising:
          return true;
        default:
          return null;
      }
    };

    // Build the runtime around the production channel adapter. It must not
    // expose a `latestSnapshot` until started; use a small local wrapper since
    // RegressionHarness expects RegressionAdapter. Instead drive a plain
    // NearbyRuntime and keep cleanup in this test.
    final bridge = FakeNearbyRustBridge();
    final discovery = makeDiscovery();
    final events = <NearbyRuntimeEvent>[];
    final runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: discovery,
      localPort: () => 53317,
      securityContext: () => regressionSecurityContext,
      lanProbeTimeout: const Duration(milliseconds: 120),
    );
    runtime.events.listen(events.add);
    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: regressionLocalHash,
      v2Enabled: true,
    );
    await runtime.flushAll();
    try {
      final initialCaps = events.whereType<NearbyPlatformCapabilitiesEvent>().last;
      expect(initialCaps.available, isFalse);
      expect(initialCaps.failure, NearbyFailure.permissionDenied);
      expect(initialCaps.capabilityFailures[NearbyCapabilityNames.bleScan], NearbyFailure.permissionDenied);
      expect(
        methodCalls.where((call) => call.method == NearbyMethodNames.requestPermissions),
        isEmpty,
        reason: 'startup getCapabilities must never trigger a permission prompt',
      );

      // User-triggered search: requestPermissions runs before any startScan.
      await runtime.startSearch(durationMs: 15000);
      await runtime.flushAll();
      final afterSearch = methodCalls.map((call) => call.method).toList();
      final requestIndex = afterSearch.indexOf(NearbyMethodNames.requestPermissions);
      expect(requestIndex, greaterThanOrEqualTo(0), reason: 'search must request permissions');
      expect(afterSearch.where((method) => method == NearbyMethodNames.startScan), isEmpty);
      final requestCall = methodCalls.firstWhere((call) => call.method == NearbyMethodNames.requestPermissions);
      final requested = ((requestCall.arguments as Map)['capabilities'] as List).cast<String>();
      expect(
        requested,
        containsAll(<String>[
          NearbyCapabilityNames.bleScan,
          NearbyCapabilityNames.awareControl,
          NearbyCapabilityNames.awareData,
          NearbyCapabilityNames.direct,
        ]),
      );
      expect(runtime.latestSnapshot.scanDeadlineMs, isNull, reason: 'denied search must not stay scanning');
      expect(runtime.latestSnapshot.lastFailure, NearbyFailure.permissionDenied);
      expect(discovery.appliedEvents.whereType<ScanStartFailedEvent>(), isNotEmpty);
      expect(discovery.appliedEvents.whereType<ScanStartFailedEvent>().last.failure, NearbyFailure.permissionDenied);
      final capsAfterSearch = events.whereType<NearbyPlatformCapabilitiesEvent>().last;
      expect(capsAfterSearch.available, isFalse);
      expect(capsAfterSearch.failure, NearbyFailure.permissionDenied);
      expect(capsAfterSearch.capabilityFailures.values, everyElement(NearbyFailure.permissionDenied));

      // User-triggered visibility: same gate for advertising.
      methodCalls.clear();
      await runtime.setAdvertising(enabled: true, durationMs: 120000);
      await runtime.flushAll();
      final afterAdvertise = methodCalls.map((call) => call.method).toList();
      expect(afterAdvertise, contains(NearbyMethodNames.requestPermissions));
      expect(afterAdvertise, isNot(contains(NearbyMethodNames.startAdvertising)));
      final advertiseRequest = methodCalls.firstWhere((call) => call.method == NearbyMethodNames.requestPermissions);
      final advertiseRequested = ((advertiseRequest.arguments as Map)['capabilities'] as List).cast<String>();
      expect(
        advertiseRequested,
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
      expect(runtime.latestSnapshot.advertising, isFalse);
      expect(discovery.appliedEvents.whereType<AdvertisingStartFailedEvent>(), isNotEmpty);
      expect(discovery.appliedEvents.whereType<AdvertisingStartFailedEvent>().last.failure, NearbyFailure.permissionDenied);
      expect(runtime.latestSnapshot.lastFailure, NearbyFailure.permissionDenied);

      // Recovery after the user grants one source in settings: only that
      // source is passed to startScan and scanning becomes active.
      granted.add(NearbyCapabilityNames.bleScan);
      await runtime.startSearch(durationMs: 15000);
      await runtime.flushAll();
      final scanCalls = methodCalls.where((call) => call.method == NearbyMethodNames.startScan).toList();
      expect(scanCalls, hasLength(1));
      final args = scanCalls.single.arguments as Map;
      expect(args['generation'], isA<int>());
      expect(args['ble'], isTrue);
      expect(args['aware'], isFalse);
      expect(args['direct'], isFalse);
      expect(runtime.latestSnapshot.scanDeadlineMs, isNotNull);
    } finally {
      await runtime.dispose();
      await discovery.dispose();
    }
  });

  test('R10 production channel: native startScan=false reports failure and does not stay scanning', () async {
    final allGranted = NearbyCapabilityNames.all.toSet();
    responder = (call) {
      switch (call.method) {
        case NearbyMethodNames.getCapabilities:
        case NearbyMethodNames.requestPermissions:
          return capabilityMap(allGranted);
        case NearbyMethodNames.startScan:
          return false;
        default:
          return null;
      }
    };
    final bridge = FakeNearbyRustBridge();
    final discovery = makeDiscovery();
    final events = <NearbyRuntimeEvent>[];
    final runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: discovery,
      localPort: () => 53317,
      securityContext: () => regressionSecurityContext,
      lanProbeTimeout: const Duration(milliseconds: 120),
    );
    runtime.events.listen(events.add);
    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: regressionLocalHash,
      v2Enabled: true,
    );
    await runtime.flushAll();
    try {
      await runtime.startSearch(durationMs: 15000);
      await runtime.flushAll();
      expect(methodCalls.where((call) => call.method == NearbyMethodNames.startScan), hasLength(1));
      expect(methodCalls.where((call) => call.method == NearbyMethodNames.stopScan), isNotEmpty);
      expect(discovery.appliedEvents.whereType<ScanStartFailedEvent>(), isNotEmpty);
      expect(runtime.latestSnapshot.scanDeadlineMs, isNull);
    } finally {
      await runtime.dispose();
      await discovery.dispose();
    }
  });

  test('R11 production channel: writeControl=false throws and emits an explicit failure, never silently succeeds', () async {
    responder = (call) {
      if (call.method == NearbyMethodNames.writeControl) return false;
      return null;
    };
    final events = <NearbyNativeEvent>[];
    final subscription = adapter.events.listen(events.add);
    await expectLater(
      adapter.writeControl(transportId: 'transport-x', data: <int>[1, 2, 3]),
      throwsA(
        isA<NearbyNativeException>()
            .having((error) => error.method, 'method', NearbyMethodNames.writeControl)
            .having((error) => error.code, 'code', 'writeRejected')
            .having((error) => error.failure, 'failure', NearbyFailure.linkFailed),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<NearbyNativeErrorEvent>().any((event) => event.code == 'writeRejected'), isTrue);
    expect(methodCalls.single.method, NearbyMethodNames.writeControl);
    expect((methodCalls.single.arguments as Map)['transportId'], 'transport-x');
    await subscription.cancel();
  });

  test('R11 runtime: a rejected control write disconnects the session instead of treating it as sent', () async {
    final granted = NearbyCapabilityNames.all.toSet();
    var rejectWrite = false;
    responder = (call) {
      switch (call.method) {
        case NearbyMethodNames.getCapabilities:
        case NearbyMethodNames.requestPermissions:
          return capabilityMap(granted);
        case NearbyMethodNames.connectControl:
          return <String, Object?>{'transportId': 'transport-1'};
        case NearbyMethodNames.writeControl:
          return !rejectWrite;
        case NearbyMethodNames.startScan:
        case NearbyMethodNames.startAdvertising:
          return true;
        default:
          return null;
      }
    };
    final bridge = FakeNearbyRustBridge();
    final discovery = makeDiscovery();
    final events = <NearbyRuntimeEvent>[];
    final runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: discovery,
      localPort: () => 53317,
      securityContext: () => regressionSecurityContext,
      lanProbeTimeout: const Duration(milliseconds: 120),
    );
    runtime.events.listen(events.add);
    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: regressionLocalHash,
      v2Enabled: true,
    );
    await runtime.flushAll();
    try {
      await runtime.startSearch();
      await runtime.flushAll();
      final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect);
      // Real event-channel decode path for the observation.
      await pushEvent(<Object?, Object?>{
        'type': NearbyEventNames.observation,
        'source': 'ble',
        'sourceHandle': 'ble-peer',
        'descriptor': Uint8List.fromList(descriptor.encode()),
        'displayName': 'Peer',
        'generation': runtime.latestSnapshot.generation,
      });
      await runtime.flushAll();
      final candidate = runtime.latestSnapshot.candidates.single;
      await runtime.selectCandidate(candidate.candidateId);
      await runtime.flushAll();
      expect(methodCalls.where((call) => call.method == NearbyMethodNames.connectControl), hasLength(1));

      // Real event-channel decode path for controlOpened.
      await pushEvent(<Object?, Object?>{
        'type': NearbyEventNames.controlOpened,
        'transportId': 'transport-1',
        'tlsClient': true,
      });
      await runtime.flushAll();
      final controlId = bridge.lastControlId!;
      bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: regressionPeerFp));
      await runtime.flushAll();

      rejectWrite = true;
      bridge.emit(NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[0x16, 0x03, 0x01]));
      await runtime.flushAll();

      expect(methodCalls.where((call) => call.method == NearbyMethodNames.writeControl), hasLength(1));
      final writeCall = methodCalls.firstWhere((call) => call.method == NearbyMethodNames.writeControl);
      expect((writeCall.arguments as Map)['transportId'], 'transport-1');
      expect(bridge.controlCloses, contains(controlId));
      expect(
        methodCalls
            .where((call) => call.method == NearbyMethodNames.closeControl)
            .any((call) => (call.arguments as Map)['transportId'] == 'transport-1'),
        isTrue,
      );
      expect(
        discovery.appliedEvents.whereType<ControlDisconnectedEvent>().any(
          (event) => event.attemptId != null && event.failure == NearbyFailure.linkFailed,
        ),
        isTrue,
      );
      expect(events.whereType<NearbyRuntimeErrorEvent>().any((event) => event.code == 'native:writeRejected'), isTrue);
      expect(
        runtime.latestSnapshot.attempt == null || runtime.latestSnapshot.attempt!.phase == NearbyPhase.failed,
        isTrue,
      );
    } finally {
      await runtime.dispose();
      await discovery.dispose();
    }
  });
}
