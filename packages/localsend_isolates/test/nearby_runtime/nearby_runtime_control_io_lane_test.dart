import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'support.dart';

const String _localHash = 'F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3F0E1D2C3';
final StoredSecurityContext _identity = StoredSecurityContext(
  privateKey: 'private-key',
  publicKey: 'public-key',
  certificate: 'certificate',
  certificateHash: _localHash,
);

class _ScriptedDiscoveryPort implements NearbyDiscoveryPort {
  final StreamController<NearbyHostUpdate> _updates = StreamController<NearbyHostUpdate>.broadcast(sync: true);
  NearbySnapshot snapshot = const NearbySnapshot.empty();
  int _sequence = 0;
  int ticks = 0;

  @override
  Stream<NearbyHostUpdate> get updates => _updates.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> configure(NearbyHostConfig config) async {}

  @override
  Future<void> apply(NearbyEvent event) async {}

  @override
  Future<void> updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) async {}

  @override
  Future<void> tick() async {
    ticks += 1;
  }

  @override
  Future<void> reset() async {}

  @override
  Future<void> dispose() async {
    if (!_updates.isClosed) await _updates.close();
  }

  NearbyHostUpdate push(List<NearbyEffect> effects) {
    snapshot = snapshot.copyWith(nowMs: snapshot.nowMs + 1);
    final update = NearbyHostUpdate(
      sequence: ++_sequence,
      snapshot: snapshot,
      effects: List<NearbyEffect>.unmodifiable(effects),
    );
    _updates.add(update);
    return update;
  }
}

class _BlockingOpenAdapter extends FakeNearbyAdapter {
  final Completer<void> openStarted = Completer<void>();
  final Completer<void> releaseOpen = Completer<void>();
  bool openPending = false;

  @override
  Future<void> openDirectGroup({required String pathHandle, required String serviceHandle, String? groupName, String? passphrase, bool groupOwner = false}) async {
    openPending = true;
    calls.add(
      FakeNearbyCall(
        NearbyMethodNames.openDirectGroup,
        <String, Object?>{'pathHandle': pathHandle, 'serviceHandle': serviceHandle},
      ),
    );
    openStarted.complete();
    await releaseOpen.future;
    openPending = false;
  }
}

class _OrderingBridge extends FakeNearbyRustBridge {
  _OrderingBridge(this.order);

  final List<String> order;
  final Completer<void> firstFeedStarted = Completer<void>();
  final Completer<void> releaseFirstFeed = Completer<void>();
  final List<String> createdControlIds = <String>[];
  bool _blocked = false;

  @override
  Future<String> controlCreate({
    required String role,
    required String kind,
    String? expectedFingerprint,
    required bool tlsClient,
    int? maxMessageSize,
  }) async {
    final id = await super.controlCreate(
      role: role,
      kind: kind,
      expectedFingerprint: expectedFingerprint,
      tlsClient: tlsClient,
      maxMessageSize: maxMessageSize,
    );
    createdControlIds.add(id);
    return id;
  }

  @override
  Future<void> controlFeed({required String controlId, required List<int> data}) async {
    final key = '$controlId:${data.join(',')}';
    order.add('feed-start:$key');
    if (!_blocked) {
      _blocked = true;
      firstFeedStarted.complete();
      await releaseFirstFeed.future;
    }
    await super.controlFeed(controlId: controlId, data: data);
    order.add('feed-end:$key');
  }
}

class _OrderingAdapter extends FakeNearbyAdapter {
  _OrderingAdapter(this.order);

  final List<String> order;

  @override
  Future<bool> writeControl({required String transportId, required List<int> data}) async {
    order.add('write:$transportId:${data.join(',')}');
    return super.writeControl(transportId: transportId, data: data);
  }
}

Future<void> _spinUntil(bool Function() predicate, {String? reason}) async {
  for (var turn = 0; turn < 500; turn += 1) {
    if (predicate()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail(reason ?? 'condition not reached while runtime was making progress');
}

void main() {
  setUp(() {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  tearDown(() {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  test('slow platform OpenPath does not block control I/O, coordinator tick/update or control close', () async {
    final adapter = _BlockingOpenAdapter();
    final bridge = FakeNearbyRustBridge();
    final port = _ScriptedDiscoveryPort();
    final runtimeEvents = <NearbyRuntimeEvent>[];
    final runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: port,
      localPort: () => 53317,
      securityContext: () => _identity,
      lanProbeTimeout: const Duration(milliseconds: 50),
    );
    final subscription = runtime.events.listen(runtimeEvents.add);
    addTearDown(() async {
      if (!adapter.releaseOpen.isCompleted) adapter.releaseOpen.complete();
      await subscription.cancel();
      await runtime.dispose();
      await port.dispose();
    });

    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: _localHash,
      v2Enabled: true,
    );
    await runtime.flushAll();

    // An established control session whose transport is independent of the
    // data path that will block below.
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'ctrl-open', tlsClient: true));
    await runtime.flushAll();
    expect(bridge.controlCreates, hasLength(1));
    final controlId = bridge.lastControlId!;

    // Start a platform call that never completes until releaseOpen fires.
    final openUpdate = port.push(<NearbyEffect>[
      const OpenPathEffect(
        attemptId: 'attempt-slow',
        path: NearbyPath.direct,
        pathEpoch: 0,
        pathHandle: 'slow-path',
        localRole: kRoleReceive,
        deadlineMs: 0,
      ),
    ]);
    await adapter.openStarted.future.timeout(const Duration(seconds: 1));
    expect(adapter.openPending, isTrue);

    // Inbound control bytes are fed to Rust while openDirectGroup is pending.
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'ctrl-open', data: Uint8List.fromList(<int>[1, 2, 3])),
    );
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'ctrl-open', data: Uint8List.fromList(<int>[4, 5])),
    );
    await _spinUntil(() => bridge.controlFeeds.length >= 2, reason: 'inbound control bytes were not fed during blocked OpenPath');
    expect(bridge.controlFeeds.map((entry) => entry.$2).toList(), <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
    ]);
    expect(adapter.openPending, isTrue, reason: 'platform call must still be blocked');

    // Rust outbound bytes are flushed to the native session during the block.
    bridge.emit(NearbyRustControlOutboundEvent(controlId: controlId, data: <int>[9, 8, 7]));
    await _spinUntil(
      () => adapter.calls.any((call) => call.method == NearbyMethodNames.writeControl),
      reason: 'outbound control bytes were not written during blocked OpenPath',
    );
    final write = adapter.calls.where((call) => call.method == NearbyMethodNames.writeControl).single;
    expect(write.args, <String, Object?>{
      'transportId': 'ctrl-open',
      'data': <int>[9, 8, 7],
    });
    expect(adapter.openPending, isTrue);

    // A new coordinator update and an explicit tick must still make progress.
    final tickUpdate = port.push(const <NearbyEffect>[]);
    await _spinUntil(
      () => runtime.latestSnapshot.nowMs == tickUpdate.snapshot.nowMs,
      reason: 'coordinator update was delayed behind blocked OpenPath',
    );
    expect(
      runtimeEvents.whereType<NearbySnapshotEvent>().any((event) => event.snapshot.nowMs == tickUpdate.snapshot.nowMs),
      isTrue,
    );
    expect(runtimeEvents.whereType<NearbySnapshotEvent>().any((event) => event.snapshot.nowMs == openUpdate.snapshot.nowMs), isTrue);
    final ticksBefore = port.ticks;
    await runtime.applyTick();
    expect(port.ticks, ticksBefore + 1, reason: 'coordinator tick was delayed behind blocked OpenPath');
    expect(adapter.openPending, isTrue);

    // A coordinator CloseControlEffect is a critical control effect: it must
    // bypass the blocked path effect lane.
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'ctrl-close', tlsClient: true));
    await _spinUntil(
      () => bridge.controlCreates.length == 2,
      reason: 'second control session was not opened during blocked OpenPath',
    );
    final closeControlId = bridge.lastControlId!;
    port.push(const <NearbyEffect>[
      CloseControlEffect(attemptId: 'attempt-slow', transportId: 'ctrl-close'),
    ]);
    await _spinUntil(
      () => bridge.controlCloses.contains(closeControlId),
      reason: 'coordinator CloseControlEffect was delayed behind blocked OpenPath',
    );
    expect(adapter.openPending, isTrue);

    // Native close notification is also handled promptly; the close platform
    // task is ordered on the control transport lane, not on the blocked path.
    adapter.emit(const NearbyNativeControlClosedEvent(transportId: 'ctrl-open', reason: 'peerClosed'));
    await _spinUntil(
      () => bridge.controlCloses.contains(controlId),
      reason: 'control close was delayed behind blocked OpenPath',
    );
    expect(adapter.openPending, isTrue);

    adapter.releaseOpen.complete();
    await runtime.flushAll();
    expect(adapter.openPending, isFalse);
  });

  test('control I/O is strictly ordered per session while another session still progresses', () async {
    final order = <String>[];
    final adapter = _OrderingAdapter(order);
    final bridge = _OrderingBridge(order);
    final port = _ScriptedDiscoveryPort();
    final runtime = NearbyRuntime(
      adapter: adapter,
      bridge: bridge,
      discovery: port,
      localPort: () => 53317,
      securityContext: () => _identity,
      lanProbeTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(() async {
      if (!bridge.releaseFirstFeed.isCompleted) bridge.releaseFirstFeed.complete();
      await runtime.dispose();
      await port.dispose();
    });

    await runtime.start();
    await runtime.updateServerHealth(
      healthy: true,
      tls: true,
      port: 53317,
      certificateHash: _localHash,
      v2Enabled: true,
    );
    await runtime.flushAll();

    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-a', tlsClient: true));
    adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-b', tlsClient: true));
    await runtime.flushAll();
    expect(bridge.createdControlIds, hasLength(2));
    final controlA = bridge.createdControlIds[0];
    final controlB = bridge.createdControlIds[1];

    // Block A's first inbound feed. A's outbound write must wait behind it.
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'transport-a', data: Uint8List.fromList(<int>[1])),
    );
    await bridge.firstFeedStarted.future.timeout(const Duration(seconds: 1));
    bridge.emit(NearbyRustControlOutboundEvent(controlId: controlA, data: <int>[2]));
    await Future<void>.delayed(Duration.zero);
    expect(order.where((entry) => entry.startsWith('write:transport-a')), isEmpty);

    // B is an independent session and must not be head-of-line blocked by A.
    adapter.emit(
      NearbyNativeControlBytesEvent(transportId: 'transport-b', data: Uint8List.fromList(<int>[3])),
    );
    await _spinUntil(
      () => bridge.controlFeeds.any((entry) => entry.$1 == controlB && entry.$2.join(',') == '3'),
      reason: 'independent control session B was blocked by session A feed',
    );
    expect(bridge.controlFeeds.any((entry) => entry.$1 == controlA), isFalse);

    // Release A: feed finishes before A's queued outbound write starts.
    bridge.releaseFirstFeed.complete();
    await _spinUntil(
      () => order.any((entry) => entry.startsWith('write:transport-a')),
      reason: 'queued outbound write did not run after feed completed',
    );
    await runtime.flushAll();
    expect(bridge.controlFeeds.map((entry) => (entry.$1, entry.$2.join(','))).toList(), <(String, String)>[
      (controlB, '3'),
      (controlA, '1'),
    ]);
    final feedAEnd = order.indexOf('feed-end:$controlA:1');
    final writeA = order.indexOf('write:transport-a:2');
    expect(feedAEnd, greaterThanOrEqualTo(0));
    expect(writeA, greaterThan(feedAEnd), reason: 'outbound write must not overtake an older feed on the same session');
    final write = adapter.calls.where((call) => call.method == NearbyMethodNames.writeControl).single;
    expect(write.args['transportId'], 'transport-a');
    expect(write.args['data'], <int>[2]);
  });
}
