import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'support.dart';

class _LoggingOutboundBridge extends FakeNearbyRustBridge {
  final List<String> log;
  bool emitOutboundForTerminal = false;
  _LoggingOutboundBridge(this.log);
  @override
  Future<void> controlSend({required String controlId, required String messageJson}) async {
    await super.controlSend(controlId: controlId, messageJson: messageJson);
    final decoded = jsonDecode(messageJson) as Map;
    final type = decoded['type'] as String? ?? '';
    log.add('send:$type');
    if (emitOutboundForTerminal && (type == 'Reject' || type == 'Abort')) {
      emit(NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[1, 2, 3, 4]));
    }
  }
}

class _GatedAdapter extends FakeNearbyAdapter {
  final List<String> log;
  Completer<bool>? writeGate;
  int writeCalls = 0;
  int closeControlCalls = 0;
  _GatedAdapter(this.log);
  @override
  Future<bool> writeControl({required String transportId, required List<int> data}) async {
    writeCalls += 1;
    log.add('write:$transportId');
    final gate = writeGate;
    if (gate != null) return gate.future;
    return super.writeControl(transportId: transportId, data: data);
  }

  @override
  Future<void> closeControl({required String transportId}) async {
    closeControlCalls += 1;
    log.add('close:$transportId');
    await super.closeControl(transportId: transportId);
  }
}

class _RefreshingAdapter extends FakeNearbyAdapter implements NearbyDirectServiceRefresher {
  int refreshCalls = 0;
  final void Function()? onRefresh;
  _RefreshingAdapter({this.onRefresh});
  @override
  Future<void> refreshDirectServices({required Duration timeout}) async {
    refreshCalls += 1;
    onRefresh?.call();
  }
}

class _TrackingProbe implements NearbyLanProbe, NearbyDetailedLanProbe {
  final Future<NearbyLanProbeResult> Function(String host, int port) handler;
  final List<String> calls = <String>[];
  int active = 0;
  int maxActive = 0;
  _TrackingProbe(this.handler);
  @override
  Future<bool> probe({required String fingerprint, required String host, required int port}) async {
    return (await probeDetailed(fingerprint: fingerprint, host: host, port: port)).reachable;
  }

  @override
  Future<NearbyLanProbeResult> probeDetailed({
    required String fingerprint,
    required String host,
    required int port,
  }) async {
    calls.add('$host:$port');
    active += 1;
    if (active > maxActive) maxActive = active;
    try {
      return await handler(host, port);
    } finally {
      active -= 1;
    }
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
  late NearbyRuntime runtime;
  late FakeNearbyDiscoveryPort port;
  late List<NearbyRuntimeEvent> runtimeEvents;
  late List<String> log;
  Future<void> createRuntime({
    required FakeNearbyAdapter adapter,
    required FakeNearbyRustBridge bridge,
    NearbyLanEndpointSnapshotResolver? snapshotResolver,
    NearbyLanProbe? lanProbe,
    Duration lanProbeTimeout = const Duration(seconds: 3),
    Duration lanProbePerEndpointTimeout = const Duration(milliseconds: 1500),
    int lanProbeConcurrency = 2,
    Duration directServiceRefreshTimeout = const Duration(milliseconds: 60),
    Duration terminalWriteTimeout = const Duration(milliseconds: 400),
  }) async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanEndpointSnapshotResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    port = FakeNearbyDiscoveryPort();
    runtimeEvents = <NearbyRuntimeEvent>[];
    runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: port,
      localPort: () => 53317,
      securityContext: () => identity,
      lanEndpointSnapshotResolver: snapshotResolver,
      lanProbe: lanProbe,
      lanProbeTimeout: lanProbeTimeout,
      lanProbePerEndpointTimeout: lanProbePerEndpointTimeout,
      lanProbeConcurrency: lanProbeConcurrency,
      directServiceRefreshTimeout: directServiceRefreshTimeout,
      terminalWriteTimeout: terminalWriteTimeout,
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
  }

  Future<void> driveSenderToVerifying(
    FakeNearbyAdapter adapter,
    FakeNearbyRustBridge bridge, {
    required NearbyDescriptor descriptor,
    bool includeDirectObservation = true,
    String transportId = 'transport-1',
  }) async {
    await runtime.startSearch();
    await runtime.flushAll();
    adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor, displayName: 'Peer');
    if (includeDirectObservation) {
      adapter.emitObservation(source: NearbySource.direct, sourceHandle: 'direct-peer', descriptor: descriptor, displayName: 'Peer');
    }
    await runtime.flushAll();
    await runtime.selectCandidate(runtime.latestSnapshot.candidates.single.candidateId);
    await runtime.flushAll();
    adapter.emit(NearbyNativeControlOpenedEvent(transportId: transportId, tlsClient: true));
    await runtime.flushAll();
    bridge.emit(NearbyRustControlHandshakeEvent(controlId: bridge.lastControlId!, peerFingerprint: peerFp));
    await runtime.flushAll();
  }

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanEndpointSnapshotResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    await runtime.dispose();
  });
  group('R1 terminal frame before cleanup', () {
    test('Reject is sent exactly once and close waits for the carrier write to finish', () async {
      log = <String>[];
      final adapter = _GatedAdapter(log);
      final gate = Completer<bool>();
      adapter.writeGate = gate;
      final bridge = _LoggingOutboundBridge(log)..emitOutboundForTerminal = true;
      await createRuntime(adapter: adapter, bridge: bridge, terminalWriteTimeout: const Duration(milliseconds: 500));
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(701),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      final controlId = bridge.lastControlId!;
      await runtime.verificationResult(attemptId: attemptId, accepted: false); // Wait until the terminal frame reached the carrier write gate.
      for (var i = 0; i < 200 && adapter.writeCalls == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(adapter.writeCalls, 1);
      expect(bridge.sentControl.where((item) => item.$2['type'] == 'Reject'), hasLength(1));
      expect(adapter.closeControlCalls, 0, reason: 'close must wait while the terminal write is in flight');
      expect(log.where((entry) => entry == 'close:transport-1'), isEmpty);
      gate.complete(true);
      await runtime.flushAll();
      expect(bridge.sentControl.where((item) => item.$2['type'] == 'Reject'), hasLength(1));
      expect(adapter.closeControlCalls, 1);
      expect(bridge.controlCloses, contains(controlId));
      final sendIndex = log.indexOf('send:Reject');
      final writeIndex = log.indexOf('write:transport-1');
      final closeIndex = log.indexOf('close:transport-1');
      expect(sendIndex, greaterThanOrEqualTo(0));
      expect(sendIndex, lessThan(closeIndex));
      expect(writeIndex, lessThan(closeIndex));
      final failed = runtimeEvents.whereType<NearbyAttemptFailedEvent>().single;
      expect(failed.failure, NearbyFailure.rejected);
      expect(failed.cleanupErrors, isEmpty);
      expect(runtime.latestSnapshot.attempt!.failure, NearbyFailure.rejected);
    });
    test('a stuck terminal write times out, still closes, and cleanup never replaces the primary failure', () async {
      log = <String>[];
      final adapter = _GatedAdapter(log);
      adapter.writeGate = Completer<bool>(); // never completes
      final bridge = _LoggingOutboundBridge(log)..emitOutboundForTerminal = true;
      await createRuntime(adapter: adapter, bridge: bridge, terminalWriteTimeout: const Duration(milliseconds: 60));
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(702),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      await runtime.verificationResult(attemptId: attemptId, accepted: false);
      await runtime.flushAll(timeout: const Duration(seconds: 2));
      expect(bridge.sentControl.where((item) => item.$2['type'] == 'Reject'), hasLength(1));
      expect(adapter.closeControlCalls, 1);
      final failed = runtimeEvents.whereType<NearbyAttemptFailedEvent>().single;
      expect(failed.failure, NearbyFailure.rejected);
      expect(failed.cleanupErrors.any((error) => error.contains('controlWriteTimeout')), isTrue);
      expect(runtime.latestSnapshot.attempt!.failure, NearbyFailure.rejected);
      expect(runtime.latestSnapshot.attempt!.phase, NearbyPhase.failed);
    });
  });
  group('R2 Direct service-handle precheck', () {
    test('BLE-only 0x69 peer refreshes once, skips Direct/noServiceHandle and falls through to hotspot without Propose/Abort', () async {
      final adapter = _RefreshingAdapter();
      final bridge = FakeNearbyRustBridge();
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        directServiceRefreshTimeout: const Duration(milliseconds: 40),
      );
      const caps = kCapGattControl | kCapDirect | kCapHostHotspot | kCapJoinHotspot; // 0x69
      final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: caps, random: Random(711));
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor, includeDirectObservation: false);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      await runtime.verificationResult(attemptId: attemptId, accepted: true);
      await runtime.flushAll();
      bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: bridge.lastControlId!,
          envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
        ),
      );
      await runtime.flushAll();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await runtime.flushAll();
      expect(adapter.refreshCalls, 1);
      final sent = bridge.sentControl.map((item) => item.$2).toList();
      expect(sent.where((msg) => msg['type'] == 'Propose' && msg['path'] == 'direct'), isEmpty);
      expect(sent.where((msg) => msg['type'] == 'Abort'), isEmpty);
      expect(sent.where((msg) => msg['type'] == 'Propose' && msg['path'] == 'hotspot'), hasLength(1));
      expect(adapter.calledMethods.where((method) => method == NearbyMethodNames.openDirectGroup), isEmpty);
      expect(runtime.latestSnapshot.attempt!.path, NearbyPath.hotspot);
      expect(runtime.latestSnapshot.attempt!.pathEpoch, 1);
      expect(runtime.latestSnapshot.attempt!.pathSkipReasons[NearbyPath.direct], 'noServiceHandle');
      expect(runtime.latestSnapshot.attempt!.failure, isNull);
    });
    test('a late Direct service observation during the bounded refresh allows Propose Direct', () async {
      late _RefreshingAdapter adapter;
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect | kCapHostHotspot | kCapJoinHotspot,
        random: Random(712),
      );
      adapter = _RefreshingAdapter(
        onRefresh: () {
          adapter.emitObservation(
            source: NearbySource.direct,
            sourceHandle: 'direct-late',
            descriptor: descriptor,
            displayName: 'Peer',
          );
        },
      );
      final bridge = FakeNearbyRustBridge();
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        directServiceRefreshTimeout: const Duration(milliseconds: 120),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor, includeDirectObservation: false);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      await runtime.verificationResult(attemptId: attemptId, accepted: true);
      await runtime.flushAll();
      bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: bridge.lastControlId!,
          envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
        ),
      );
      await runtime.flushAll();
      expect(adapter.refreshCalls, 1);
      final sent = bridge.sentControl.map((item) => item.$2).toList();
      expect(sent.where((msg) => msg['type'] == 'Propose' && msg['path'] == 'direct'), hasLength(1));
      expect(sent.where((msg) => msg['type'] == 'Abort'), isEmpty);
      expect(runtime.latestSnapshot.attempt!.pathSkipReasons[NearbyPath.direct], isNull);
    });
  });
  group('R3 LAN late endpoints and probe budget', () {
    test('endpoints appearing during verification invalidate the negative cache and LAN wins before Propose', () async {
      final adapter = FakeNearbyAdapter();
      final bridge = FakeNearbyRustBridge();
      final endpoints = <NearbyLanEndpoint>[];
      var version = 0;
      var resolverCalls = 0;
      final probe = _TrackingProbe((host, port) async => const NearbyLanProbeResult(reachable: true, httpStatus: 200));
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        snapshotResolver: (fingerprint) {
          resolverCalls += 1;
          return NearbyLanEndpointSnapshot(endpoints: List<NearbyLanEndpoint>.of(endpoints), version: version);
        },
        lanProbe: probe,
      );
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(721),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      expect(probe.calls, isEmpty);
      expect(runtime.latestSnapshot.attempt!.lanReachable, isFalse);
      final callsBeforeLate = resolverCalls; // Device table receives a verified HTTPS endpoint while verifying.
      endpoints.add(const NearbyLanEndpoint(host: '192.168.1.44', port: 53317));
      version += 1;
      await runtime.verificationResult(attemptId: attemptId, accepted: true);
      await runtime.flushAll();
      expect(resolverCalls, greaterThan(callsBeforeLate));
      expect(probe.calls, <String>['192.168.1.44:53317']);
      expect(runtime.latestSnapshot.attempt!.lanReachable, isTrue);
      expect(runtime.latestSnapshot.attempt!.lanHost, '192.168.1.44');
      bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: bridge.lastControlId!,
          envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
        ),
      );
      await runtime.flushAll();
      final sent = bridge.sentControl.map((item) => item.$2).toList();
      expect(sent.where((msg) => msg['type'] == 'Propose'), isEmpty);
      final target = runtime.latestSnapshot.target;
      expect(target, isNotNull);
      expect(target!.path, NearbyPath.lan);
      expect(target.remoteHost, '192.168.1.44');
      expect(target.remotePort, 53317);
      expect(runtimeEvents.whereType<NearbySessionTargetReadyEvent>().single.target.path, NearbyPath.lan);
    });
    test('notifyLanEndpointsChanged re-resolves versioned endpoints and reprobes a negative cache', () async {
      final adapter = FakeNearbyAdapter();
      final bridge = FakeNearbyRustBridge();
      final endpoints = <NearbyLanEndpoint>[];
      var version = 0;
      final probe = _TrackingProbe((host, port) async => const NearbyLanProbeResult(reachable: true));
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        snapshotResolver: (fingerprint) => NearbyLanEndpointSnapshot(endpoints: List.of(endpoints), version: version),
        lanProbe: probe,
      );
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect | kCapHostHotspot | kCapJoinHotspot,
        random: Random(722),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      expect(probe.calls, isEmpty);
      endpoints.add(const NearbyLanEndpoint(host: '192.168.1.55', port: 53317));
      version += 1;
      await runtime.notifyLanEndpointsChanged(peerFp);
      await runtime.flushAll();
      expect(probe.calls, <String>['192.168.1.55:53317']);
      expect(runtime.latestSnapshot.attempt!.lanReachable, isTrue);
    });
    test('probe concurrency is capped at two and failures retain detailed failure/httpStatus', () async {
      final adapter = FakeNearbyAdapter();
      final bridge = FakeNearbyRustBridge();
      final probe = _TrackingProbe((host, port) async {
        if (host == '10.0.0.1') {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.timeout);
        }
        if (host == '10.0.0.2') {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.identityMismatch, httpStatus: 403);
        }
        return const NearbyLanProbeResult(reachable: true, httpStatus: 200);
      });
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        snapshotResolver: (fingerprint) => const NearbyLanEndpointSnapshot(
          endpoints: <NearbyLanEndpoint>[
            NearbyLanEndpoint(host: '10.0.0.1', port: 53317),
            NearbyLanEndpoint(host: '10.0.0.2', port: 53317),
            NearbyLanEndpoint(host: '10.0.0.3', port: 53317),
          ],
          version: 4,
        ),
        lanProbe: probe,
        lanProbeTimeout: const Duration(milliseconds: 300),
        lanProbePerEndpointTimeout: const Duration(milliseconds: 100),
        lanProbeConcurrency: 2,
      );
      final stopwatch = Stopwatch()..start();
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(723),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      stopwatch.stop();
      expect(stopwatch.elapsedMilliseconds, lessThan(500));
      expect(probe.maxActive, lessThanOrEqualTo(2));
      expect(probe.calls, hasLength(3));
      expect(runtime.latestSnapshot.attempt!.lanHost, '10.0.0.3');
      expect(runtime.latestSnapshot.attempt!.lanReachable, isTrue); // Detailed negative classification is retained on the attempt.
      await runtime.dispose();
      final adapter2 = FakeNearbyAdapter();
      final bridge2 = FakeNearbyRustBridge();
      final failedProbe = _TrackingProbe(
        (host, port) async => const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.identityMismatch, httpStatus: 403),
      );
      await createRuntime(
        adapter: adapter2,
        bridge: bridge2,
        snapshotResolver: (fingerprint) => const NearbyLanEndpointSnapshot(
          endpoints: <NearbyLanEndpoint>[NearbyLanEndpoint(host: '10.0.0.9', port: 53317)],
          version: 1,
        ),
        lanProbe: failedProbe,
      );
      final descriptor2 = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(724),
      );
      await driveSenderToVerifying(
        adapter2,
        bridge2,
        descriptor: descriptor2,
      );
      expect(failedProbe.calls, <String>['10.0.0.9:53317']);
      expect(runtime.latestSnapshot.attempt!.lanFailure, NearbyFailure.identityMismatch);
      expect(runtime.latestSnapshot.attempt!.lanHttpStatus, 403);
    });
  });
  group('R4 LAN handoff runtime cleanup', () {
    test('receiver LAN Ready emits ordered handoff/completion events, ignores late control close, and is idempotent', () async {
      final adapter = FakeNearbyAdapter();
      final bridge = FakeNearbyRustBridge();
      await createRuntime(adapter: adapter, bridge: bridge);
      await runtime.setAdvertising(enabled: true, durationMs: 120000);
      await runtime.flushAll();
      final advertisedRid = runtime.latestSnapshot.advertisingRid!;
      final peerAttemptId = newNearbyId(Random(731));
      adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'gatt-in-1', tlsClient: false));
      await runtime.flushAll();
      final controlId = bridge.lastControlId!;
      bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: peerFp));
      await runtime.flushAll();
      bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: controlId,
          envelopeJson:
              '{"v":1,"type":"Hello","attemptId":"$peerAttemptId","pathEpoch":0,"seq":0,"role":"sender","rid":"$advertisedRid","capabilities":${kCapGattControl | kCapDirect},"pairing":"none","stream":"gatt"}',
        ),
      );
      await runtime.flushAll();
      await runtime.verificationResult(attemptId: peerAttemptId, accepted: true);
      await runtime.flushAll();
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
          envelopeJson:
              '{"v":1,"type":"Ready","attemptId":"$peerAttemptId","pathEpoch":0,"seq":2,"path":"lan","port":53317,"reversePort":53317,"address":"192.168.1.20"}',
        ),
      );
      await runtime.flushAll();
      await Future<void>.delayed(Duration.zero);
      final readyIndex = runtimeEvents.indexWhere((event) => event is NearbySessionTargetReadyEvent);
      final handoffIndex = runtimeEvents.indexWhere((event) => event is NearbyLanHandoffCompletedEvent);
      final completedIndex = runtimeEvents.indexWhere((event) => event is NearbyTransferCompletedEvent);
      expect(readyIndex, greaterThanOrEqualTo(0));
      expect(handoffIndex, greaterThan(readyIndex));
      expect(completedIndex, greaterThan(handoffIndex));
      final ready = runtimeEvents[readyIndex] as NearbySessionTargetReadyEvent;
      expect(ready.target.path, NearbyPath.lan);
      expect(ready.target.localRole, kRoleReceive);
      expect(ready.target.leaseId, isEmpty);
      final handoff = runtimeEvents[handoffIndex] as NearbyLanHandoffCompletedEvent;
      expect(handoff.attemptId, peerAttemptId);
      expect(handoff.path, NearbyPath.lan);
      expect(handoff.handoff, isTrue);
      expect(handoff.target?.attemptId, peerAttemptId);
      final completed = runtimeEvents[completedIndex] as NearbyTransferCompletedEvent;
      expect(completed.reason, 'lanHandoff');
      expect(completed.handoff, isTrue);
      expect(completed.localRole, kRoleReceive);
      expect(runtime.latestSnapshot.target, isNull);
      expect(runtime.latestTarget, isNull);
      expect(runtime.latestSnapshot.attempt!.handoffCompleted, isTrue);
      expect(runtime.latestSnapshot.attempt!.terminal, isTrue);
      expect(bridge.controlCloses, contains(controlId)); // Late control loss and duplicate app completion are harmless/no duplicate.
      adapter.emitControlClosed(transportId: 'gatt-in-1', reason: 'linkFailed');
      await runtime.flushAll();
      expect(runtimeEvents.whereType<NearbyAttemptFailedEvent>(), isEmpty);
      await runtime.applySessionCompleted(peerAttemptId);
      await runtime.flushAll();
      expect(runtimeEvents.whereType<NearbyTransferCompletedEvent>().where((e) => e.attemptId == peerAttemptId), hasLength(1));
      expect(runtime.latestSnapshot.attempt!.failure, isNull);
    });
    test('sender LAN target waits for SessionCompletedAction and emits one local completion event', () async {
      final adapter = FakeNearbyAdapter();
      final bridge = FakeNearbyRustBridge();
      final probe = _TrackingProbe((host, port) async => const NearbyLanProbeResult(reachable: true, httpStatus: 200));
      await createRuntime(
        adapter: adapter,
        bridge: bridge,
        snapshotResolver: (fingerprint) => const NearbyLanEndpointSnapshot(
          endpoints: <NearbyLanEndpoint>[NearbyLanEndpoint(host: '192.168.1.60', port: 53317)],
          version: 2,
        ),
        lanProbe: probe,
      );
      await runtime.applyTrustUpdate(rememberedFingerprints: <String>{peerFp});
      await runtime.flushAll();
      final descriptor = NearbyDescriptor.random(
        roles: kRoleReceive,
        capabilities: kCapGattControl | kCapDirect,
        random: Random(732),
      );
      await driveSenderToVerifying(adapter, bridge, descriptor: descriptor);
      final attemptId = runtime.latestSnapshot.attempt!.attemptId;
      bridge.emit(
        NearbyRustControlMessageEvent(
          controlId: bridge.lastControlId!,
          envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
        ),
      );
      await runtime.flushAll();
      final target = runtime.latestSnapshot.target;
      expect(target, isNotNull);
      expect(target!.path, NearbyPath.lan);
      expect(target.localRole, kRoleSend);
      expect(target.leaseId, isEmpty);
      expect(runtime.latestSnapshot.attempt!.targetCommitted, isTrue);
      expect(runtimeEvents.whereType<NearbyTransferCompletedEvent>(), isEmpty);
      await runtime.applySessionCompleted(attemptId);
      await runtime.flushAll();
      await Future<void>.delayed(Duration.zero);
      final completed = runtimeEvents.whereType<NearbyTransferCompletedEvent>().single;
      expect(completed.attemptId, attemptId);
      expect(completed.path, NearbyPath.lan);
      expect(completed.localRole, kRoleSend);
      expect(completed.reason, 'sessionCompleted');
      expect(completed.handoff, isFalse);
      expect(completed.target?.attemptId, attemptId);
      expect(runtime.latestTarget, isNull);
      expect(runtime.latestSnapshot.target, isNull);
      expect(runtime.latestSnapshot.attempt!.terminal, isTrue);
      expect(runtime.latestSnapshot.attempt!.failure, isNull);
      expect(adapter.calledMethods.where((method) => method == NearbyMethodNames.closePath), isEmpty);
      expect(bridge.releasedLeases, isEmpty);
      await runtime.applySessionCompleted(attemptId);
      await runtime.flushAll();
      expect(runtimeEvents.whereType<NearbyTransferCompletedEvent>(), hasLength(1));
    });
  });
}
