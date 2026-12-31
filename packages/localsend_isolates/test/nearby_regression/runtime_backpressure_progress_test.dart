import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';

import 'regression_support.dart';

/// Dart runtime backpressure / progress coalescing / terminal delivery tests
/// (F20). The Rust plugin side has its own bounded event-bus tests; these
/// exercise the main-isolate runtime with a slow upload consumer and inspect
/// per-transport early control buffering.
void main() {
  final harnesses = <RegressionHarness>[];

  setUp(() {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    for (final harness in List<RegressionHarness>.of(harnesses)) {
      await disposeRegressionHarness(harness);
    }
    harnesses.clear();
  });

  Future<RegressionHarness> harness({
    Future<void> Function(NearbyUploadEngineEvent event)? forwardUploadEvent,
  }) async {
    final created = await createRegressionHarness(forwardUploadEvent: forwardUploadEvent);
    harnesses.add(created);
    return created;
  }

  test('slow upload consumer: burst progress is coalesced per task while every terminal event is delivered once and in order', () async {
    final received = <NearbyUploadEngineEvent>[];
    final slow = harness(
      forwardUploadEvent: (event) async {
        // Simulate a slow consumer of the upload engine stream.
        await Future<void>.delayed(const Duration(milliseconds: 2));
        received.add(event);
      },
    );
    final h = await slow;

    for (var i = 1; i <= 120; i++) {
      h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 5, fraction: i / 120));
    }
    for (var i = 1; i <= 60; i++) {
      h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 6, fraction: i / 120));
    }
    h.bridge.emit(NearbyRustDirectUploadFinishedEvent(taskId: 5));
    h.bridge.emit(NearbyRustDirectUploadFailedEvent(taskId: 6, error: 'status_422'));
    // Another task arrives while the slow consumer is still draining.
    h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 7, fraction: 0.25));
    h.bridge.emit(NearbyRustDirectUploadFinishedEvent(taskId: 7));
    await h.runtime.flushAll();
    // Allow the 50 ms coalescing timer and the slow consumer to drain.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await h.runtime.flushAll();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final finished5 = received.whereType<NearbyUploadFinishedEvent>().where((e) => e.taskId == 5).toList();
    final failed6 = received.whereType<NearbyUploadFailedEvent>().where((e) => e.taskId == 6).toList();
    final finished7 = received.whereType<NearbyUploadFinishedEvent>().where((e) => e.taskId == 7).toList();
    expect(finished5, hasLength(1), reason: 'terminal finished must be delivered exactly once');
    expect(failed6, hasLength(1), reason: 'terminal failed must be delivered exactly once');
    expect(failed6.single.error, 'status_422');
    expect(finished7, hasLength(1));
    expect(received.whereType<NearbyUploadFinishedEvent>().length, 2);

    final progress5 = received.whereType<NearbyUploadProgressEvent>().where((e) => e.taskId == 5).toList();
    final progress6 = received.whereType<NearbyUploadProgressEvent>().where((e) => e.taskId == 6).toList();
    expect(progress5, isNotEmpty);
    expect(progress5.length, lessThan(60), reason: '120 progress events must be coalesced');
    expect(progress5.last.fraction, 1.0);
    expect(progress6.last.fraction, 0.5, reason: 'per-task progress must not be merged across tasks');
    // Latest progress for a task is flushed before its terminal event.
    final lastProgress5Index = received.lastIndexWhere((e) => e is NearbyUploadProgressEvent && e.taskId == 5);
    final finished5Index = received.indexWhere((e) => e is NearbyUploadFinishedEvent && e.taskId == 5);
    expect(lastProgress5Index, greaterThanOrEqualTo(0));
    expect(lastProgress5Index, lessThan(finished5Index));

    final progress7 = received.whereType<NearbyUploadProgressEvent>().where((e) => e.taskId == 7).toList();
    expect(progress7.map((e) => e.fraction), contains(0.25));
    expect(received.whereType<NearbyUploadFailedEvent>(), hasLength(1), reason: 'no spurious failed events');
  });

  test('repeated terminal event queued behind a slow progress flush is neither merged nor dropped', () async {
    final received = <NearbyUploadEngineEvent>[];
    final gates = <Completer<void>>[];
    var gatedOnce = false;
    final h = await harness(
      forwardUploadEvent: (event) async {
        if (!gatedOnce && event is NearbyUploadProgressEvent && event.taskId == 1 && event.fraction > 0.5) {
          gatedOnce = true;
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
        }
        received.add(event);
      },
    );

    h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 1, fraction: 0.6));
    await h.runtime.flushAll();
    // Let the coalescing timer fire and block inside the slow forwarder.
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(gates, hasLength(1), reason: 'slow consumer is blocking the progress flush');

    h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 1, fraction: 0.7));
    h.bridge.emit(NearbyRustDirectUploadFinishedEvent(taskId: 1));
    h.bridge.emit(NearbyRustDirectUploadProgressEvent(taskId: 2, fraction: 0.3));
    h.bridge.emit(NearbyRustDirectUploadFailedEvent(taskId: 2, error: 'io_error'));
    await h.runtime.flushAll();
    // Nothing terminal was lost while the consumer was blocked; release the gate.
    gates.single.complete();
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await h.runtime.flushAll();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(received.whereType<NearbyUploadFinishedEvent>().where((e) => e.taskId == 1), hasLength(1));
    expect(received.whereType<NearbyUploadFailedEvent>().where((e) => e.taskId == 2), hasLength(1));
    expect(received.whereType<NearbyUploadFailedEvent>().single.error, 'io_error');
    final progress1 = received.whereType<NearbyUploadProgressEvent>().where((e) => e.taskId == 1).toList();
    expect(progress1, isNotEmpty);
    expect(progress1.last.fraction, anyOf(0.6, 0.7, 1.0));
  });

  test('per-transport early control buffers are bounded independently: overflow on one transport does not affect another', () async {
    final h = await harness();
    await h.runtime.startSearch();
    await h.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(51));
    h.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor, displayName: 'Peer');
    await h.runtime.flushAll();
    await h.runtime.selectCandidate(h.runtime.latestSnapshot.candidates.single.candidateId);
    await h.runtime.flushAll();

    // Transport A buffers a small chunk; transport B overflows the 8 KiB bound.
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'transport-small', data: Uint8List.fromList(<int>[9, 9])));
    final huge = Uint8List(5000);
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'transport-big', data: huge));
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'transport-big', data: huge));
    await h.runtime.flushAll();
    expect(h.events.whereType<NearbyRuntimeErrorEvent>().where((event) => event.code == 'controlBufferOverflow'), hasLength(1));
    expect(
      h.adapter.calls.where((call) => call.method == NearbyMethodNames.closeControl).map((call) => call.args['transportId']),
      contains('transport-big'),
    );
    expect(
      h.adapter.calls.where((call) => call.method == NearbyMethodNames.closeControl).map((call) => call.args['transportId']),
      isNot(contains('transport-small')),
      reason: 'overflow must be scoped to its own transport',
    );

    // Opening the small transport still succeeds and flushes its preserved chunk.
    h.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-small', tlsClient: true));
    await h.runtime.flushAll();
    expect(h.bridge.controlCreates, hasLength(1));
    final controlId = h.bridge.lastControlId!;
    final feeds = h.bridge.controlFeeds.where((entry) => entry.$1 == controlId).map((entry) => entry.$2).toList();
    expect(feeds, <List<int>>[
      <int>[9, 9],
    ]);

    // The overflowed transport cannot be opened later.
    h.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-big', tlsClient: true));
    await h.runtime.flushAll();
    expect(h.bridge.controlCreates, hasLength(1));
  });
}
