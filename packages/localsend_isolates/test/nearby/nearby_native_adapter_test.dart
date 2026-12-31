import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/fake_nearby_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';

void main() {
  group('channel constants', () {
    test('names match the engineering contract', () {
      expect(NearbyChannelNames.methods, 'org.localsend.localsend_app/nearby');
      expect(NearbyChannelNames.events, 'org.localsend.localsend_app/nearby_events');
      expect(
        <String>[
          NearbyMethodNames.getCapabilities,
          NearbyMethodNames.requestPermissions,
          NearbyMethodNames.startAdvertising,
          NearbyMethodNames.stopAdvertising,
          NearbyMethodNames.startScan,
          NearbyMethodNames.stopScan,
          NearbyMethodNames.connectControl,
          NearbyMethodNames.writeControl,
          NearbyMethodNames.closeControl,
          NearbyMethodNames.openAwarePath,
          NearbyMethodNames.openDirectGroup,
          NearbyMethodNames.closePath,
          NearbyMethodNames.startHotspot,
          NearbyMethodNames.stopHotspot,
          NearbyMethodNames.joinHotspot,
          NearbyMethodNames.leaveHotspot,
          NearbyMethodNames.openManagedStream,
          NearbyMethodNames.writeManagedStream,
          NearbyMethodNames.closeManagedStream,
        ],
        <String>[
          'getCapabilities',
          'requestPermissions',
          'startAdvertising',
          'stopAdvertising',
          'startScan',
          'stopScan',
          'connectControl',
          'writeControl',
          'closeControl',
          'openAwarePath',
          'openDirectGroup',
          'closePath',
          'startHotspot',
          'stopHotspot',
          'joinHotspot',
          'leaveHotspot',
          'openManagedStream',
          'writeManagedStream',
          'closeManagedStream',
        ],
      );
      expect(
        <String>[
          NearbyEventNames.observation,
          NearbyEventNames.observationLost,
          NearbyEventNames.capabilitiesChanged,
          NearbyEventNames.controlOpened,
          NearbyEventNames.controlBytes,
          NearbyEventNames.controlClosed,
          NearbyEventNames.linkReady,
          NearbyEventNames.linkFailed,
          NearbyEventNames.pathClosed,
          NearbyEventNames.managedStreamBytes,
          NearbyEventNames.managedStreamClosed,
          NearbyEventNames.error,
        ],
        <String>[
          'observation',
          'observationLost',
          'capabilitiesChanged',
          'controlOpened',
          'controlBytes',
          'controlClosed',
          'linkReady',
          'linkFailed',
          'pathClosed',
          'managedStreamBytes',
          'managedStreamClosed',
          'error',
        ],
      );
      expect(NearbyTransportNames.bleGatt, 'bleGatt');
      expect(NearbyTransportNames.awareMessage, 'awareMessage');
      expect(NearbyTransportNames.directTcp, 'directTcp');
      expect(NearbyTransportNames.managedStream, 'managedStream');
      expect(NearbyKindNames.aware, 'aware');
      expect(NearbyKindNames.direct, 'direct');
      expect(NearbyKindNames.appleP2p, 'appleP2p');
      expect(NearbyKindNames.hotspot, 'hotspot');
      expect(NearbyCapabilityReasons.unsupported, 'unsupported');
      expect(NearbyCapabilityReasons.permissionDenied, 'permissionDenied');
      expect(NearbyCapabilityReasons.disabled, 'disabled');
      expect(NearbyCapabilityReasons.busy, 'busy');
    });
  });

  group('NearbyCapabilities', () {
    test('maps capability keys to descriptor bits', () {
      final capabilities = NearbyCapabilities.fromMap(<Object?, Object?>{
        'capabilities': <Object?, Object?>{
          NearbyCapabilityNames.bleAdvertise: true,
          NearbyCapabilityNames.bleScan: true,
          NearbyCapabilityNames.gattServer: true,
          NearbyCapabilityNames.gattClient: false,
          NearbyCapabilityNames.awareControl: true,
          NearbyCapabilityNames.awareData: true,
          NearbyCapabilityNames.direct: false,
          NearbyCapabilityNames.appleP2p: true,
          NearbyCapabilityNames.hostHotspot: true,
          NearbyCapabilityNames.joinHotspot: false,
          NearbyCapabilityNames.managedStream: true,
          'unknown': true,
        },
        'reasons': <Object?, Object?>{
          NearbyCapabilityNames.direct: NearbyCapabilityReasons.disabled,
        },
      });
      expect(capabilities.bleAdvertise, isTrue);
      expect(capabilities.gattClient, isFalse);
      expect(capabilities.reasonFor(NearbyCapabilityNames.direct), 'disabled');
      expect(
        capabilities.descriptorCapabilities,
        kCapGattControl | kCapAwareControl | kCapAwareData | kCapAppleP2p | kCapHostHotspot | kCapManagedStream,
      );
      expect(capabilities.descriptorCapabilities & kCapDirect, 0);
      expect(capabilities.descriptorCapabilities & kCapJoinHotspot, 0);
    });

    test('also decodes flat capability maps without wrapper', () {
      final capabilities = NearbyCapabilities.fromMap(<Object?, Object?>{
        NearbyCapabilityNames.bleScan: true,
        NearbyCapabilityNames.direct: true,
        NearbyCapabilityNames.hostHotspot: true,
      });
      expect(capabilities.bleScan, isTrue);
      expect(capabilities.direct, isTrue);
      expect(capabilities.hostHotspot, isTrue);
      expect(capabilities.managedStream, isFalse);
      expect(capabilities.descriptorCapabilities, kCapDirect | kCapHostHotspot);
    });
  });

  group('native event decoding', () {
    test('decodes observation and observationLost', () {
      final descriptor = NearbyDescriptor.random(roles: kRoleSend | kRoleReceive, capabilities: kCapGattControl, random: Random(1));
      final event = NearbyNativeEvent.fromMap(<Object?, Object?>{
        'type': 'observation',
        'source': 'ble',
        'sourceHandle': 'ble-1',
        'descriptor': Uint8List.fromList(descriptor.encode()),
        'displayName': 'Phone',
        'rssi': -42,
      });
      expect(event, isA<NearbyNativeObservationEvent>());
      final observation = event as NearbyNativeObservationEvent;
      expect(observation.source, NearbySource.ble);
      expect(observation.sourceHandle, 'ble-1');
      expect(observation.decodeDescriptor(), descriptor);
      expect(observation.displayName, 'Phone');
      expect(observation.rssi, -42);

      final corrupted =
          NearbyNativeEvent.fromMap(<Object?, Object?>{
                'type': 'observation',
                'source': 'aware',
                'sourceHandle': 'aware-1',
                'descriptor': <int>[1, 2, 3],
              })
              as NearbyNativeObservationEvent;
      expect(corrupted.decodeDescriptor(), isNull);

      final lost = NearbyNativeEvent.fromMap(<Object?, Object?>{
        'type': 'observationLost',
        'source': 'direct',
        'sourceHandle': 'svc-1',
      });
      expect(lost, isA<NearbyNativeObservationLostEvent>());
      expect((lost as NearbyNativeObservationLostEvent).source, NearbySource.direct);
      expect(lost.sourceHandle, 'svc-1');
    });

    test('decodes capabilitiesChanged, control and link events', () {
      final capabilitiesEvent = NearbyNativeEvent.fromMap(<Object?, Object?>{
        'type': 'capabilitiesChanged',
        'capabilities': <String, bool>{NearbyCapabilityNames.direct: true},
        'reasons': <String, String>{NearbyCapabilityNames.direct: 'unsupported'},
      });
      expect(capabilitiesEvent, isA<NearbyNativeCapabilitiesChangedEvent>());
      expect((capabilitiesEvent as NearbyNativeCapabilitiesChangedEvent).capabilities.direct, isTrue);
      expect(capabilitiesEvent.capabilities.reasonFor(NearbyCapabilityNames.direct), 'unsupported');

      final opened = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'controlOpened', 'transportId': 't1'});
      expect((opened as NearbyNativeControlOpenedEvent).transportId, 't1');

      final bytes =
          NearbyNativeEvent.fromMap(<Object?, Object?>{
                'type': 'controlBytes',
                'transportId': 't1',
                'data': <int>[1, 2, 255],
              })
              as NearbyNativeControlBytesEvent;
      expect(bytes.transportId, 't1');
      expect(bytes.data, <int>[1, 2, 255]);

      final closed = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'controlClosed', 'transportId': 't1', 'reason': 'eof'});
      expect((closed as NearbyNativeControlClosedEvent).reason, 'eof');

      final ready =
          NearbyNativeEvent.fromMap(<Object?, Object?>{
                'type': 'linkReady',
                'pathHandle': 'ph-1',
                'kind': 'aware',
                'host': 'fe80::1',
                'port': 53317,
                'localAddress': 'fe80::2',
                'interfaceName': 'aware0',
                'networkRef': 99,
              })
              as NearbyNativeLinkReadyEvent;
      expect(ready.pathHandle, 'ph-1');
      expect(ready.kind, NearbyPath.aware);
      expect(ready.host, 'fe80::1');
      expect(ready.port, 53317);
      expect(ready.localAddress, 'fe80::2');
      expect(ready.interfaceName, 'aware0');
      expect(ready.networkRef, '99');

      final failed =
          NearbyNativeEvent.fromMap(<Object?, Object?>{
                'type': 'linkFailed',
                'pathHandle': 'ph-1',
                'kind': 'direct',
                'reason': 'timeout',
              })
              as NearbyNativeLinkFailedEvent;
      expect(failed.kind, NearbyPath.direct);
      expect(failed.failure, NearbyFailure.timeout);
      expect(failed.rawReason, 'timeout');

      final pathClosed = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'pathClosed', 'pathHandle': 'ph-1'});
      expect((pathClosed as NearbyNativePathClosedEvent).pathHandle, 'ph-1');

      final streamBytes =
          NearbyNativeEvent.fromMap(<Object?, Object?>{
                'type': 'managedStreamBytes',
                'pathHandle': 'ph-2',
                'data': Uint8List.fromList(<int>[7, 8]),
              })
              as NearbyNativeManagedStreamBytesEvent;
      expect(streamBytes.data, <int>[7, 8]);

      final streamClosed = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'managedStreamClosed', 'pathHandle': 'ph-2'});
      expect((streamClosed as NearbyNativeManagedStreamClosedEvent).pathHandle, 'ph-2');

      final error = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'error', 'code': 'E_NATIVE', 'message': 'oops'});
      expect((error as NearbyNativeErrorEvent).code, 'E_NATIVE');
      expect(error.message, 'oops');
    });

    test('preserves unknown events and rejects malformed known events', () {
      final unknown = NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'futureEvent', 'value': 3});
      expect(unknown, isA<NearbyNativeUnknownEvent>());
      expect((unknown as NearbyNativeUnknownEvent).type, 'futureEvent');
      expect(unknown.payload['value'], 3);

      expect(() => NearbyNativeEvent.fromMap(<Object?, Object?>{}), throwsFormatException);
      expect(() => NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 12}), throwsFormatException);
      expect(() => NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'observation', 'source': 'nope'}), throwsFormatException);
      expect(() => NearbyNativeEvent.fromMap(<Object?, Object?>{'type': 'linkReady', 'pathHandle': 'p', 'kind': 'lan'}), throwsFormatException);
      expect(
        () => NearbyNativeEvent.fromMap(<Object?, Object?>{
          'type': 'controlBytes',
          'transportId': 't',
          'data': <int>[999],
        }),
        throwsFormatException,
      );
    });
  });

  group('FakeNearbyAdapter', () {
    test('records calls and returns configured values', () async {
      final adapter = FakeNearbyAdapter();
      final capabilities = await adapter.getCapabilities();
      expect(capabilities.direct, isTrue);
      await adapter.requestPermissions(capabilities: <String>[NearbyCapabilityNames.bleScan, NearbyCapabilityNames.bleAdvertise]);
      final advertisingStarted = await adapter.startAdvertising(
        rid: 'rid',
        descriptor: List<int>.filled(20, 0),
        roles: 3,
        capabilities: kCapDirect,
        durationMs: 120000,
      );
      expect(advertisingStarted, isTrue);
      await adapter.stopAdvertising();
      final scanStarted = await adapter.startScan(generation: 7, durationMs: 15000, ble: true, aware: true, direct: false);
      expect(scanStarted, isTrue);
      await adapter.stopScan();
      final connection = await adapter.connectControl(
        transport: NearbyControlTransport.bleGatt,
        sourceHandle: 'ble-1',
        host: '10.0.0.2',
        port: 53318,
      );
      expect(connection.transportId, 'transport-1');
      expect(await adapter.writeControl(transportId: connection.transportId, data: <int>[1, 2, 3]), isTrue);
      await adapter.closeControl(transportId: connection.transportId);
      await adapter.openAwarePath(
        pathHandle: 'ph',
        awareHandle: 'ah',
        passphrase: 'secret',
        localPort: 53317,
        rid: 'rid-22',
        initiator: true,
      );
      await adapter.openDirectGroup(pathHandle: 'ph', serviceHandle: 'sh');
      await adapter.closePath(pathHandle: 'ph');
      final hotspot = await adapter.startHotspot(pathHandle: 'ph');
      expect(hotspot.ssid, 'yolocal-test');
      await adapter.stopHotspot(pathHandle: 'ph');
      await adapter.joinHotspot(pathHandle: 'ph', ssid: 's', passphrase: 'p');
      await adapter.leaveHotspot(pathHandle: 'ph');
      await adapter.openManagedStream(pathHandle: 'ph', endpointRef: 'ep');
      await adapter.writeManagedStream(pathHandle: 'ph', data: <int>[9]);
      await adapter.closeManagedStream(pathHandle: 'ph');

      expect(adapter.calledMethods, <String>[
        NearbyMethodNames.getCapabilities,
        NearbyMethodNames.requestPermissions,
        NearbyMethodNames.startAdvertising,
        NearbyMethodNames.stopAdvertising,
        NearbyMethodNames.startScan,
        NearbyMethodNames.stopScan,
        NearbyMethodNames.connectControl,
        NearbyMethodNames.writeControl,
        NearbyMethodNames.closeControl,
        NearbyMethodNames.openAwarePath,
        NearbyMethodNames.openDirectGroup,
        NearbyMethodNames.closePath,
        NearbyMethodNames.startHotspot,
        NearbyMethodNames.stopHotspot,
        NearbyMethodNames.joinHotspot,
        NearbyMethodNames.leaveHotspot,
        NearbyMethodNames.openManagedStream,
        NearbyMethodNames.writeManagedStream,
        NearbyMethodNames.closeManagedStream,
      ]);
      expect(
        adapter.calls.firstWhere((call) => call.method == NearbyMethodNames.startScan).args,
        <String, Object?>{'generation': 7, 'durationMs': 15000, 'ble': true, 'aware': true, 'direct': false},
      );
      expect(
        adapter.calls.firstWhere((call) => call.method == NearbyMethodNames.openAwarePath).args['rid'],
        'rid-22',
      );
      expect(
        adapter.calls.firstWhere((call) => call.method == NearbyMethodNames.openAwarePath).args['initiator'],
        isTrue,
      );
      expect(
        adapter.calls.firstWhere((call) => call.method == NearbyMethodNames.connectControl).args['transport'],
        'bleGatt',
      );
      await adapter.dispose();
      expect(adapter.emit(const NearbyNativeErrorEvent(code: 'late')), isFalse);
      expect(adapter.calledMethods.last, 'dispose');
    });

    test('emits helper events on the broadcast stream', () async {
      final adapter = FakeNearbyAdapter();
      final received = <NearbyNativeEvent>[];
      final subscription = adapter.events.listen(received.add);
      final descriptor = NearbyDescriptor.random(roles: kRoleSend, capabilities: kCapDirect, random: Random(2));
      adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'h', descriptor: descriptor, displayName: 'D', rssi: -30);
      adapter.emitObservationLost(source: NearbySource.ble, sourceHandle: 'h');
      adapter.emitLinkReady(pathHandle: 'ph', kind: NearbyPath.direct, host: '10.0.0.2', port: 53317);
      adapter.emitLinkFailed(pathHandle: 'ph', kind: NearbyPath.direct, reason: 'timeout');
      adapter.emitPathClosed('ph');
      adapter.emitControlClosed(transportId: 't');
      adapter.emitError(code: 'E');
      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(7));
      expect(received[0], isA<NearbyNativeObservationEvent>());
      expect((received[0] as NearbyNativeObservationEvent).decodeDescriptor(), descriptor);
      expect(received[1], isA<NearbyNativeObservationLostEvent>());
      expect((received[2] as NearbyNativeLinkReadyEvent).kind, NearbyPath.direct);
      expect((received[3] as NearbyNativeLinkFailedEvent).failure, NearbyFailure.timeout);
      expect(received[4], isA<NearbyNativePathClosedEvent>());
      expect(received[5], isA<NearbyNativeControlClosedEvent>());
      expect(received[6], isA<NearbyNativeErrorEvent>());
      await subscription.cancel();
      await adapter.dispose();
    });
  });
}
