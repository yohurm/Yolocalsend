import 'dart:async';

import 'package:localsend_app/provider/network/nearby_bridge_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

void main() {
  late RefenaContainer container;

  setUp(() {
    container = RefenaContainer();
  });

  tearDown(() {
    container.disposeContainer();
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  test('stream done reconnects with backoff and exposes the interrupted state', () async {
    final controllers = <StreamController<NearbyRuntimeEvent>>[];
    var listenCalls = 0;
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      listenFactory: () {
        listenCalls++;
        final controller = StreamController<NearbyRuntimeEvent>();
        controllers.add(controller);
        return controller.stream;
      },
      retryBaseDelay: const Duration(milliseconds: 5),
      retryMaxDelay: const Duration(milliseconds: 20),
    );
    addTearDown(bridge.dispose);

    bridge.start();
    await Future<void>.delayed(Duration.zero);
    expect(listenCalls, 1);
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.connecting);

    controllers[0].add(const NearbyRuntimeErrorEvent(code: 'capability'));
    await Future<void>.delayed(Duration.zero);
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.connected);
    expect(bridge.retryCount, 0);
    expect(bridge.isInterrupted, isFalse);

    await controllers[0].close();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.reconnecting);
    expect(bridge.isInterrupted, isTrue);
    expect(bridge.retryCount, 1);

    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(listenCalls, 2);
    controllers[1].add(const NearbyRuntimeErrorEvent(code: 'capability'));
    await Future<void>.delayed(Duration.zero);
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.connected);
    expect(bridge.retryCount, 0);
    expect(bridge.isInterrupted, isFalse);
  });

  test('stream errors keep retrying beyond five attempts instead of silently stopping', () async {
    var listenCalls = 0;
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      listenFactory: () {
        listenCalls++;
        final controller = StreamController<NearbyRuntimeEvent>();
        unawaited(
          Future<void>.microtask(() {
            if (!controller.isClosed) {
              controller.addError(StateError('transport down'));
            }
          }),
        );
        return controller.stream;
      },
      retryBaseDelay: const Duration(milliseconds: 1),
      retryMaxDelay: const Duration(milliseconds: 2),
    );
    addTearDown(bridge.dispose);

    expect(bridge.retryDelayFor(1), const Duration(milliseconds: 1));
    expect(bridge.retryDelayFor(2), const Duration(milliseconds: 2));
    expect(bridge.retryDelayFor(10), const Duration(milliseconds: 2));

    bridge.start();
    for (var i = 0; i < 40 && listenCalls <= 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(listenCalls, greaterThan(5));
    expect(bridge.retryCount, greaterThan(5));
    expect(bridge.lastStreamError, isA<StateError>());
    expect(bridge.currentConnectionState, isNot(NearbyBridgeConnectionState.disposed));
  });

  test('dispose stops retries and marks the bridge disposed', () async {
    var listenCalls = 0;
    final controllers = <StreamController<NearbyRuntimeEvent>>[];
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      listenFactory: () {
        listenCalls++;
        final controller = StreamController<NearbyRuntimeEvent>();
        controllers.add(controller);
        return controller.stream;
      },
      retryBaseDelay: const Duration(milliseconds: 20),
      retryMaxDelay: const Duration(milliseconds: 20),
    );

    bridge.start();
    await Future<void>.delayed(Duration.zero);
    await controllers[0].close();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.reconnecting);

    bridge.dispose();
    expect(bridge.currentConnectionState, NearbyBridgeConnectionState.disposed);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(listenCalls, 1);
  });
}
