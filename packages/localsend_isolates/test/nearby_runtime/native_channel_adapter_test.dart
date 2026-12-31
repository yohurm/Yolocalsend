import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/util/nearby_native_channel_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodsChannel = MethodChannel(NearbyChannelNames.methods);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> methodCalls;
  late List<MethodCall> eventCalls;
  late Object? Function(MethodCall call) responder;
  late MethodChannelNearbyAdapter adapter;

  setUp(() async {
    methodCalls = <MethodCall>[];
    eventCalls = <MethodCall>[];
    responder = (_) => null;
    messenger.setMockMethodCallHandler(methodsChannel, (call) async {
      methodCalls.add(call);
      final result = responder(call);
      if (result is Exception) throw result;
      if (result is PlatformException) throw result;
      return result;
    });
    messenger.setMockMethodCallHandler(const MethodChannel(NearbyChannelNames.events), (call) async {
      eventCalls.add(call);
      return null;
    });
    adapter = MethodChannelNearbyAdapter();
  });

  tearDown(() async {
    await adapter.dispose();
    messenger.setMockMethodCallHandler(methodsChannel, null);
    messenger.setMockMethodCallHandler(const MethodChannel(NearbyChannelNames.events), null);
  });

  Future<void> pushEvent(Map<Object?, Object?> event) async {
    await messenger.handlePlatformMessage(
      NearbyChannelNames.events,
      const StandardMethodCodec().encodeSuccessEnvelope(event),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  test('decodes nested and flat capabilities responses', () async {
    responder = (call) {
      if (call.method == NearbyMethodNames.getCapabilities) {
        return <String, Object?>{
          'capabilities': <String, Object?>{
            NearbyCapabilityNames.bleScan: true,
            NearbyCapabilityNames.awareData: true,
            NearbyCapabilityNames.managedStream: false,
          },
          'reasons': <String, Object?>{NearbyCapabilityNames.managedStream: 'unsupported'},
          NearbyCapabilityNames.direct: true,
          'details': <String, Object?>{'ignored': true},
        };
      }
      if (call.method == NearbyMethodNames.requestPermissions) {
        return <String, Object?>{
          NearbyCapabilityNames.bleScan: true,
          NearbyCapabilityNames.direct: false,
          'reasons': <String, Object?>{NearbyCapabilityNames.direct: 'permissionDenied'},
        };
      }
      return null;
    };

    final nested = await adapter.getCapabilities();
    expect(nested.bleScan, isTrue);
    expect(nested.awareData, isTrue);
    expect(nested.managedStream, isFalse);
    expect(nested.reasonFor(NearbyCapabilityNames.managedStream), 'unsupported');

    // Windows/Linux include flat and nested fields at the same time; the
    // nested values win when present, flat values fill a flat-only response.
    final requested = await adapter.requestPermissions(
      capabilities: <String>[NearbyCapabilityNames.bleScan, NearbyCapabilityNames.direct],
    );
    expect(requested.bleScan, isTrue);
    expect(requested.direct, isFalse);
    expect(requested.reasonFor(NearbyCapabilityNames.direct), 'permissionDenied');
    expect(methodCalls.last.arguments, <String, Object?>{
      'capabilities': <String>['bleScan', 'direct'],
    });
  });

  test('invokes native methods with contract arguments', () async {
    responder = (call) {
      switch (call.method) {
        case NearbyMethodNames.connectControl:
          return <String, Object?>{'transportId': 'ble-transport-1'};
        case NearbyMethodNames.startHotspot:
          return <String, Object?>{
            'ssid': 'yolocal-ssid',
            'passphrase': 'hotspot-pass-123',
            'localAddress': '192.168.49.1',
            'interfaceName': 'wlan2',
          };
        default:
          return null;
      }
    };
    final descriptor = NearbyDescriptor.random(
      roles: kRoleSend | kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
    ).encode();

    final scanStarted = await adapter.startScan(
      generation: 7,
      durationMs: 15000,
      ble: true,
      aware: false,
      direct: true,
    );
    expect(scanStarted, isTrue);
    expect(methodCalls.last.arguments, <String, Object?>{
      'generation': 7,
      'durationMs': 15000,
      'ble': true,
      'aware': false,
      'direct': true,
    });

    await adapter.startAdvertising(
      rid: 'rid',
      descriptor: descriptor,
      roles: kRoleSend | kRoleReceive,
      capabilities: kCapGattControl | kCapDirect,
      durationMs: 120000,
    );
    final advertising = methodCalls.last.arguments as Map;
    expect(advertising['rid'], 'rid');
    expect(advertising['descriptor'], isA<Uint8List>());
    expect((advertising['descriptor'] as Uint8List).toList(), descriptor);
    expect(advertising['durationMs'], 120000);

    final connection = await adapter.connectControl(
      transport: NearbyControlTransport.bleGatt,
      sourceHandle: 'ble-peer',
    );
    expect(connection.transportId, 'ble-transport-1');
    expect(methodCalls.last.arguments, <String, Object?>{
      'transport': 'bleGatt',
      'sourceHandle': 'ble-peer',
    });

    await adapter.writeControl(transportId: 'ble-transport-1', data: <int>[1, 2, 3]);
    final writeArgs = methodCalls.last.arguments as Map;
    expect(writeArgs['transportId'], 'ble-transport-1');
    expect(writeArgs['data'], isA<Uint8List>());
    expect((writeArgs['data'] as Uint8List).toList(), <int>[1, 2, 3]);

    await adapter.writeControl(transportId: 'ble-transport-1', data: <int>[1, 2, 3]);
    final writeArgs2 = methodCalls.last.arguments as Map;
    expect((writeArgs2['data'] as Uint8List).toList(), <int>[1, 2, 3]);

    await adapter.openAwarePath(
      pathHandle: 'p1',
      awareHandle: 'aware-1',
      passphrase: 'secret',
      localPort: 53317,
      rid: 'rid-1',
      initiator: false,
    );
    expect(methodCalls.last.arguments, <String, Object?>{
      'pathHandle': 'p1',
      'awareHandle': 'aware-1',
      'passphrase': 'secret',
      'localPort': 53317,
      'rid': 'rid-1',
      'initiator': false,
    });

    await adapter.openDirectGroup(pathHandle: 'p2', serviceHandle: 'direct-1');
    expect(methodCalls.last.arguments, <String, Object?>{'pathHandle': 'p2', 'serviceHandle': 'direct-1'});

    final hotspot = await adapter.startHotspot(pathHandle: 'p3');
    expect(hotspot.ssid, 'yolocal-ssid');
    expect(hotspot.passphrase, 'hotspot-pass-123');
    expect(hotspot.localAddress, '192.168.49.1');
    expect(hotspot.interfaceName, 'wlan2');

    await adapter.joinHotspot(pathHandle: 'p4', ssid: 'ssid', passphrase: 'pw');
    expect(methodCalls.last.arguments, <String, Object?>{'pathHandle': 'p4', 'ssid': 'ssid', 'passphrase': 'pw'});

    await adapter.openManagedStream(pathHandle: 'p5', endpointRef: '');
    expect(methodCalls.last.arguments, <String, Object?>{'pathHandle': 'p5', 'endpointRef': ''});

    await adapter.closePath(pathHandle: 'p1');
    expect(methodCalls.last.arguments, <String, Object?>{'pathHandle': 'p1'});
  });

  test('decodes event channel payloads including List<int> descriptors', () async {
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl);
    final events = <NearbyNativeEvent>[];
    final subscription = adapter.events.listen(events.add);

    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.observation,
      'source': 'ble',
      'sourceHandle': 'ble-1',
      'descriptor': List<int>.of(descriptor.encode()),
      'displayName': 'Pixel',
      'rssi': -42,
      'generation': 4,
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.controlOpened,
      'transportId': 't-1',
      'tlsClient': false,
      'maxMessageSize': 2048,
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.controlBytes,
      'transportId': 't-1',
      'data': Uint8List.fromList(<int>[9, 8, 7]),
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.linkReady,
      'pathHandle': 'p-1',
      'kind': 'aware',
      'host': 'fe80::1',
      'port': 53317,
      'localAddress': 'fe80::2',
      'interfaceName': 'aware0',
      'networkRef': '1234',
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.linkFailed,
      'pathHandle': 'p-2',
      'kind': 'direct',
      'reason': 'busy',
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.controlClosed,
      'transportId': 't-1',
      'reason': 'cancelled',
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.capabilitiesChanged,
      'bleScan': false,
      'reasons': <String, Object?>{'bleScan': 'permissionDenied'},
    });
    await pushEvent(<Object?, Object?>{
      'type': NearbyEventNames.error,
      'code': 'linkFailed',
      'message': 'native failure',
    });

    final observation = events.whereType<NearbyNativeObservationEvent>().single;
    expect(observation.source, NearbySource.ble);
    expect(observation.decodeDescriptor(), descriptor);
    expect(observation.displayName, 'Pixel');
    expect(observation.rssi, -42);
    expect(observation.generation, 4);

    final bytes = events.whereType<NearbyNativeControlBytesEvent>().single;
    expect(bytes.transportId, 't-1');
    expect(bytes.data.toList(), <int>[9, 8, 7]);

    final opened = events.whereType<NearbyNativeControlOpenedEvent>().single;
    expect(opened.transportId, 't-1');
    expect(opened.tlsClient, isFalse);
    expect(opened.maxMessageSize, 2048);

    final ready = events.whereType<NearbyNativeLinkReadyEvent>().single;
    expect(ready.kind, NearbyPath.aware);
    expect(ready.host, 'fe80::1');
    expect(ready.port, 53317);
    expect(ready.networkRef, '1234');

    final failed = events.whereType<NearbyNativeLinkFailedEvent>().single;
    expect(failed.kind, NearbyPath.direct);
    expect(failed.failure, NearbyFailure.busy);

    final closed = events.whereType<NearbyNativeControlClosedEvent>().single;
    expect(closed.transportId, 't-1');
    expect(closed.reason, 'cancelled');

    final changed = events.whereType<NearbyNativeCapabilitiesChangedEvent>().single;
    expect(changed.capabilities.bleScan, isFalse);
    expect(changed.capabilities.reasonFor(NearbyCapabilityNames.bleScan), 'permissionDenied');

    final error = events.whereType<NearbyNativeErrorEvent>().single;
    expect(error.code, 'linkFailed');
    await subscription.cancel();
  });

  test('PlatformException becomes NearbyNativeException plus explicit failure event', () async {
    responder = (call) {
      if (call.method == NearbyMethodNames.openAwarePath) {
        return PlatformException(code: 'permissionDenied', message: 'wifi aware denied');
      }
      return null;
    };
    final events = <NearbyNativeEvent>[];
    final subscription = adapter.events.listen(events.add);

    await expectLater(
      adapter.openAwarePath(
        pathHandle: 'p-deny',
        awareHandle: 'h',
        passphrase: 'pw',
        localPort: 53317,
        rid: 'rid-deny',
        initiator: true,
      ),
      throwsA(
        isA<NearbyNativeException>()
            .having((error) => error.failure, 'failure', NearbyFailure.permissionDenied)
            .having((error) => error.emittedLinkFailed, 'emittedLinkFailed', isTrue),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(events.whereType<NearbyNativeErrorEvent>().any((event) => event.code == 'permissionDenied'), isTrue);
    final failed = events.whereType<NearbyNativeLinkFailedEvent>().single;
    expect(failed.pathHandle, 'p-deny');
    expect(failed.kind, NearbyPath.aware);
    expect(failed.failure, NearbyFailure.permissionDenied);
    await subscription.cancel();
  });

  test('writeControl false is a write failure and not silently accepted (F06)', () async {
    responder = (call) {
      if (call.method == NearbyMethodNames.writeControl) return false;
      if (call.method == NearbyMethodNames.startScan) return false;
      if (call.method == NearbyMethodNames.startAdvertising) return true;
      return null;
    };
    final events = <NearbyNativeEvent>[];
    final subscription = adapter.events.listen(events.add);
    await expectLater(
      adapter.writeControl(transportId: 't-9', data: <int>[1, 2, 3]),
      throwsA(
        isA<NearbyNativeException>()
            .having((error) => error.method, 'method', NearbyMethodNames.writeControl)
            .having((error) => error.code, 'code', 'writeRejected'),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<NearbyNativeErrorEvent>().any((event) => event.code == 'writeRejected'), isTrue);

    expect(await adapter.startScan(generation: 3, durationMs: 15000, ble: true, aware: false, direct: false), isFalse);
    expect(methodCalls.last.arguments, containsPair('generation', 3));
    expect(
      await adapter.startAdvertising(
        rid: 'r',
        descriptor: NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl).encode(),
        roles: kRoleReceive,
        capabilities: kCapGattControl,
        durationMs: 1000,
      ),
      isTrue,
    );
    await subscription.cancel();
  });
}
