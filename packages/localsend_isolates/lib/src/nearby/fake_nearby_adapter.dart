import 'dart:async';
import 'dart:typed_data';

import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';

/// One recorded call on [FakeNearbyAdapter].
class FakeNearbyCall {
  final String method;
  final Map<String, Object?> args;

  const FakeNearbyCall(this.method, this.args);

  @override
  String toString() => 'FakeNearbyCall($method, $args)';
}

/// In-memory [NearbyNativeAdapter] for deterministic tests and the isolate
/// runtime's fallback/desktop harness.
///
/// Every method records a [FakeNearbyCall] in [calls]. Native callbacks are
/// injected via [emit] or the helper methods ([emitObservation],
/// [emitObservationLost], [emitLinkReady], [emitLinkFailed], [emitPathClosed],
/// [emitControlClosed], [emitCapabilitiesChanged]).
class FakeNearbyAdapter implements NearbyNativeAdapter {
  final List<FakeNearbyCall> calls = <FakeNearbyCall>[];
  final StreamController<NearbyNativeEvent> _events = StreamController<NearbyNativeEvent>.broadcast();
  NearbyCapabilities capabilities;
  NearbyHotspotInfo hotspotInfo;
  int _nextTransportId = 1;

  FakeNearbyAdapter({
    NearbyCapabilities? capabilities,
    this.hotspotInfo = const NearbyHotspotInfo(
      ssid: 'yolocal-test',
      passphrase: 'test-passphrase',
      localAddress: '192.168.49.1',
      interfaceName: 'wlan-test',
    ),
  }) : capabilities =
           capabilities ??
           const NearbyCapabilities(
             values: <String, bool>{
               NearbyCapabilityNames.bleAdvertise: true,
               NearbyCapabilityNames.bleScan: true,
               NearbyCapabilityNames.gattServer: true,
               NearbyCapabilityNames.gattClient: true,
               NearbyCapabilityNames.awareControl: true,
               NearbyCapabilityNames.awareData: true,
               NearbyCapabilityNames.direct: true,
               NearbyCapabilityNames.appleP2p: true,
               NearbyCapabilityNames.hostHotspot: true,
               NearbyCapabilityNames.joinHotspot: true,
               NearbyCapabilityNames.managedStream: true,
             },
           );

  @override
  Stream<NearbyNativeEvent> get events => _events.stream;

  void _record(String method, [Map<String, Object?> args = const <String, Object?>{}]) {
    calls.add(FakeNearbyCall(method, Map<String, Object?>.unmodifiable(args)));
  }

  List<String> get calledMethods => calls.map((call) => call.method).toList(growable: false);

  /// Emits one native event. Returns `false` after [dispose].
  bool emit(NearbyNativeEvent event) {
    if (_events.isClosed) return false;
    _events.add(event);
    return true;
  }

  void emitObservation({
    required NearbySource source,
    required String sourceHandle,
    required NearbyDescriptor descriptor,
    String? displayName,
    int? rssi,
    int? generation,
  }) {
    emit(
      NearbyNativeObservationEvent(
        source: source,
        sourceHandle: sourceHandle,
        descriptorBytes: Uint8List.fromList(descriptor.encode()),
        displayName: displayName,
        rssi: rssi,
        generation: generation,
      ),
    );
  }

  void emitObservationLost({required NearbySource source, required String sourceHandle, int? generation}) {
    emit(NearbyNativeObservationLostEvent(source: source, sourceHandle: sourceHandle, generation: generation));
  }

  void emitCapabilitiesChanged(NearbyCapabilities capabilities) {
    this.capabilities = capabilities;
    emit(NearbyNativeCapabilitiesChangedEvent(capabilities: capabilities));
  }

  void emitLinkReady({
    required String pathHandle,
    required NearbyPath kind,
    String? host,
    int? port,
    String? localAddress,
    String? interfaceName,
    String? networkRef,
  }) {
    emit(
      NearbyNativeLinkReadyEvent(
        pathHandle: pathHandle,
        kind: kind,
        host: host,
        port: port,
        localAddress: localAddress,
        interfaceName: interfaceName,
        networkRef: networkRef,
      ),
    );
  }

  void emitLinkFailed({
    required String pathHandle,
    required NearbyPath kind,
    String reason = 'linkFailed',
  }) {
    emit(
      NearbyNativeLinkFailedEvent(
        pathHandle: pathHandle,
        kind: kind,
        failure: NearbyFailure.parse(reason),
        rawReason: reason,
      ),
    );
  }

  void emitPathClosed(String pathHandle) {
    emit(NearbyNativePathClosedEvent(pathHandle: pathHandle));
  }

  void emitControlClosed({required String transportId, String? reason}) {
    emit(NearbyNativeControlClosedEvent(transportId: transportId, reason: reason));
  }

  void emitError({required String code, String? message}) {
    emit(NearbyNativeErrorEvent(code: code, message: message));
  }

  @override
  Future<NearbyCapabilities> getCapabilities() async {
    _record(NearbyMethodNames.getCapabilities);
    return capabilities;
  }

  @override
  Future<NearbyCapabilities> requestPermissions({required List<String> capabilities}) async {
    _record(NearbyMethodNames.requestPermissions, <String, Object?>{'capabilities': List<String>.of(capabilities)});
    return this.capabilities;
  }

  @override
  Future<bool> startAdvertising({
    required String rid,
    required List<int> descriptor,
    required int roles,
    required int capabilities,
    required int durationMs,
  }) async {
    _record(
      NearbyMethodNames.startAdvertising,
      <String, Object?>{
        'rid': rid,
        'descriptor': List<int>.of(descriptor),
        'roles': roles,
        'capabilities': capabilities,
        'durationMs': durationMs,
      },
    );
    return true;
  }

  @override
  Future<void> stopAdvertising() async {
    _record(NearbyMethodNames.stopAdvertising);
  }

  @override
  Future<bool> startScan({
    required int generation,
    required int durationMs,
    bool ble = true,
    bool aware = true,
    bool direct = true,
  }) async {
    _record(
      NearbyMethodNames.startScan,
      <String, Object?>{'generation': generation, 'durationMs': durationMs, 'ble': ble, 'aware': aware, 'direct': direct},
    );
    return true;
  }

  @override
  Future<void> stopScan() async {
    _record(NearbyMethodNames.stopScan);
  }

  @override
  Future<NearbyControlConnection> connectControl({
    required NearbyControlTransport transport,
    required String sourceHandle,
    String? host,
    int? port,
  }) async {
    final transportId = 'transport-${_nextTransportId++}';
    _record(
      NearbyMethodNames.connectControl,
      <String, Object?>{
        'transport': transport.wireName,
        'sourceHandle': sourceHandle,
        'host': host,
        'port': port,
      },
    );
    return NearbyControlConnection(transportId: transportId);
  }

  @override
  Future<bool> writeControl({required String transportId, required List<int> data}) async {
    _record(NearbyMethodNames.writeControl, <String, Object?>{'transportId': transportId, 'data': List<int>.of(data)});
    return true;
  }

  @override
  Future<void> closeControl({required String transportId}) async {
    _record(NearbyMethodNames.closeControl, <String, Object?>{'transportId': transportId});
  }

  @override
  Future<void> openAwarePath({
    required String pathHandle,
    required String awareHandle,
    required String passphrase,
    required int localPort,
    required String rid,
    required bool initiator,
  }) async {
    _record(
      NearbyMethodNames.openAwarePath,
      <String, Object?>{
        'pathHandle': pathHandle,
        'awareHandle': awareHandle,
        'passphrase': passphrase,
        'localPort': localPort,
        'rid': rid,
        'initiator': initiator,
      },
    );
  }

  @override
  Future<void> openDirectGroup({required String pathHandle, required String serviceHandle, String? groupName, String? passphrase, bool groupOwner = false}) async {
    _record(NearbyMethodNames.openDirectGroup, <String, Object?>{'pathHandle': pathHandle, 'serviceHandle': serviceHandle, if(groupName!=null) 'groupName':groupName, if(passphrase!=null) 'passphrase':passphrase, if(groupOwner) 'groupOwner':true});
  }

  @override
  Future<void> closePath({required String pathHandle}) async {
    _record(NearbyMethodNames.closePath, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<NearbyHotspotInfo> startHotspot({required String pathHandle, String? operationId}) async {
    _record(NearbyMethodNames.startHotspot, <String, Object?>{
      'pathHandle': pathHandle,
      if (operationId != null && operationId.isNotEmpty) 'operationId': operationId,
    });
    return hotspotInfo;
  }

  @override
  Future<void> stopHotspot({required String pathHandle}) async {
    _record(NearbyMethodNames.stopHotspot, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<void> joinHotspot({
    required String pathHandle,
    required String ssid,
    required String passphrase,
    String? operationId,
    String? securityType,
    String? remoteAddress,
  }) async {
    _record(
      NearbyMethodNames.joinHotspot,
      <String, Object?>{
        'pathHandle': pathHandle,
        'ssid': ssid,
        'passphrase': passphrase,
        if (operationId != null && operationId.isNotEmpty) 'operationId': operationId,
        if (securityType != null && securityType.isNotEmpty) 'securityType': securityType,
        if (remoteAddress != null && remoteAddress.isNotEmpty) 'remoteAddress': remoteAddress,
      },
    );
  }

  @override
  Future<void> leaveHotspot({required String pathHandle}) async {
    _record(NearbyMethodNames.leaveHotspot, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<void> openManagedStream({required String pathHandle, required String endpointRef}) async {
    _record(NearbyMethodNames.openManagedStream, <String, Object?>{'pathHandle': pathHandle, 'endpointRef': endpointRef});
  }

  @override
  Future<void> writeManagedStream({required String pathHandle, required List<int> data}) async {
    _record(NearbyMethodNames.writeManagedStream, <String, Object?>{'pathHandle': pathHandle, 'data': List<int>.of(data)});
  }

  @override
  Future<void> closeManagedStream({required String pathHandle}) async {
    _record(NearbyMethodNames.closeManagedStream, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<void> dispose() async {
    _record('dispose');
    if (!_events.isClosed) {
      await _events.close();
    }
  }
}
