import 'dart:async';

import 'package:flutter/services.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:logging/logging.dart';

final _logger = Logger('NearbyNativeChannel');

/// Real [NearbyNativeAdapter] over the method/event channels defined by the
/// nearby engineering contract.
///
/// A [PlatformException] becomes a [NearbyNativeException] and an explicit
/// `error` event (and, for path-opening methods with a path handle, a
/// `linkFailed` event). The runtime deduplicates those failures by path handle
/// so an emitted `linkFailed` and a thrown method error drive the coordinator
/// only once.
class MethodChannelNearbyAdapter implements NearbyNativeAdapter {
  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;
  final StreamController<NearbyNativeEvent> _events = StreamController<NearbyNativeEvent>.broadcast();
  StreamSubscription<dynamic>? _eventSubscription;
  bool _disposed = false;

  MethodChannelNearbyAdapter({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel = methodChannel ?? const MethodChannel(NearbyChannelNames.methods),
       _eventChannel = eventChannel ?? const EventChannel(NearbyChannelNames.events) {
    _eventSubscription = _eventChannel.receiveBroadcastStream().listen(
      _handlePlatformEvent,
      onError: (Object error, StackTrace stackTrace) {
        _addEvent(
          NearbyNativeErrorEvent(
            code: 'eventChannelError',
            message: error is PlatformException ? error.code : error.toString(),
          ),
        );
      },
    );
  }

  @override
  Stream<NearbyNativeEvent> get events => _events.stream;

  void _addEvent(NearbyNativeEvent event) {
    if (!_disposed && !_events.isClosed) {
      _events.add(event);
    }
  }

  void _handlePlatformEvent(Object? raw) {
    try {
      if (raw is! Map) {
        throw const FormatException('Nearby native event is not a map');
      }
      _addEvent(NearbyNativeEvent.fromMap(raw));
    } catch (error, stackTrace) {
      _logger.warning('Dropping malformed nearby native event: $error', error, stackTrace);
      _addEvent(NearbyNativeErrorEvent(code: 'invalidEvent', message: error.toString()));
    }
  }

  NearbyCapabilities _decodeCapabilities(Object? raw) {
    if (raw is Map) {
      final map = Map<Object?, Object?>.from(raw);
      final details = map['details'];
      final hasTopLevel =
          map['capabilities'] is Map || map['values'] is Map || map['reasons'] is Map || NearbyCapabilityNames.all.any(map.containsKey);
      if (hasTopLevel) {
        return NearbyCapabilities.fromMap(map);
      }
      if (details is Map) {
        return NearbyCapabilities.fromMap(details);
      }
    }
    return const NearbyCapabilities();
  }

  NearbyFailure _failureFromCode(String? code, {required bool linkMethod}) {
    final normalized = (code ?? '').trim();
    final parsed = NearbyFailure.tryParse(normalized);
    if (parsed != null) return parsed;
    final lower = normalized.toLowerCase();
    if (lower.contains('permission') || lower.contains('denied') || lower == 'disabled') {
      return NearbyFailure.permissionDenied;
    }
    if (lower.contains('timeout')) return NearbyFailure.timeout;
    if (lower.contains('busy')) return NearbyFailure.busy;
    if (lower.contains('cancel')) return NearbyFailure.cancelled;
    if (lower.contains('unsupported') || lower.contains('missingplugin') || lower.contains('notimplemented')) {
      return NearbyFailure.unsupported;
    }
    if (lower.contains('protocol') || lower.contains('invalid')) return NearbyFailure.protocolError;
    return linkMethod ? NearbyFailure.linkFailed : NearbyFailure.unsupported;
  }

  NearbyPath? _pathForMethod(String method) {
    return switch (method) {
      NearbyMethodNames.openAwarePath => NearbyPath.aware,
      NearbyMethodNames.openDirectGroup => NearbyPath.direct,
      NearbyMethodNames.openManagedStream => NearbyPath.appleP2p,
      NearbyMethodNames.startHotspot || NearbyMethodNames.joinHotspot => NearbyPath.hotspot,
      _ => null,
    };
  }

  Future<T> _invoke<T>(String method, [Map<String, Object?>? arguments]) async {
    if (_disposed) {
      throw NearbyNativeException(method: method, code: 'disposed', failure: NearbyFailure.cancelled);
    }
    try {
      final result = await _methodChannel.invokeMethod<T>(method, arguments);
      return result as T;
    } on MissingPluginException catch (error) {
      final exception = NearbyNativeException(
        method: method,
        code: 'unsupported',
        message: error.message,
        failure: NearbyFailure.unsupported,
      );
      _emitMethodFailure(method, arguments, exception);
      throw exception;
    } on PlatformException catch (error, stackTrace) {
      final linkMethod = _pathForMethod(method) != null;
      final failure = _failureFromCode(error.code, linkMethod: linkMethod);
      final exception = NearbyNativeException(
        method: method,
        code: error.code.isEmpty ? method : error.code,
        message: error.message,
        failure: failure,
        emittedLinkFailed: linkMethod,
      );
      _logger.fine('Nearby native method $method failed: ${error.code}');
      _emitMethodFailure(method, arguments, exception, stackTrace: stackTrace);
      throw exception;
    }
  }

  void _emitMethodFailure(
    String method,
    Map<String, Object?>? arguments,
    NearbyNativeException exception, {
    StackTrace? stackTrace,
  }) {
    _addEvent(
      NearbyNativeErrorEvent(
        code: exception.code,
        message: exception.message ?? method,
      ),
    );
    final path = _pathForMethod(method);
    final pathHandle = arguments?['pathHandle'];
    if (path != null && pathHandle is String && pathHandle.isNotEmpty) {
      _addEvent(
        NearbyNativeLinkFailedEvent(
          pathHandle: pathHandle,
          kind: path,
          failure: exception.failure,
          rawReason: exception.failure.wireName,
        ),
      );
    }
  }

  Future<Object?> _invokeVoid(String method, [Map<String, Object?>? arguments]) {
    return _invoke<Object?>(method, arguments);
  }

  @override
  Future<NearbyCapabilities> getCapabilities() async {
    final raw = await _invoke<Object?>(NearbyMethodNames.getCapabilities);
    return _decodeCapabilities(raw);
  }

  @override
  Future<NearbyCapabilities> requestPermissions({required List<String> capabilities}) async {
    final raw = await _invoke<Object?>(NearbyMethodNames.requestPermissions, <String, Object?>{
      'capabilities': List<String>.of(capabilities),
    });
    if (raw == null) {
      return getCapabilities();
    }
    return _decodeCapabilities(raw);
  }

  @override
  Future<bool> startAdvertising({
    required String rid,
    required List<int> descriptor,
    required int roles,
    required int capabilities,
    required int durationMs,
  }) async {
    final raw = await _invoke<Object?>(NearbyMethodNames.startAdvertising, <String, Object?>{
      'rid': rid,
      'descriptor': Uint8List.fromList(descriptor),
      'roles': roles,
      'capabilities': capabilities,
      'durationMs': durationMs,
    });
    // Native returns false when no wireless source actually started; older
    // platforms that returned null are treated as accepted.
    return raw is bool ? raw : true;
  }

  @override
  Future<void> stopAdvertising() async {
    await _invokeVoid(NearbyMethodNames.stopAdvertising);
  }

  @override
  Future<bool> startScan({
    required int generation,
    required int durationMs,
    bool ble = true,
    bool aware = true,
    bool direct = true,
  }) async {
    final raw = await _invoke<Object?>(NearbyMethodNames.startScan, <String, Object?>{
      'generation': generation,
      'durationMs': durationMs,
      'ble': ble,
      'aware': aware,
      'direct': direct,
    });
    return raw is bool ? raw : true;
  }

  @override
  Future<void> stopScan() async {
    await _invokeVoid(NearbyMethodNames.stopScan);
  }

  @override
  Future<NearbyControlConnection> connectControl({
    required NearbyControlTransport transport,
    required String sourceHandle,
    String? host,
    int? port,
  }) async {
    final args = <String, Object?>{
      'transport': transport.wireName,
      'sourceHandle': sourceHandle,
      'host': ?host,
      'port': ?port,
    };
    final raw = await _invoke<Object?>(NearbyMethodNames.connectControl, args);
    final transportId = switch (raw) {
      Map() => raw['transportId']?.toString(),
      String() => raw,
      _ => null,
    };
    if (transportId == null || transportId.isEmpty) {
      final exception = NearbyNativeException(
        method: NearbyMethodNames.connectControl,
        code: 'protocolError',
        failure: NearbyFailure.protocolError,
        message: 'connectControl returned no transportId',
      );
      _addEvent(const NearbyNativeErrorEvent(code: 'protocolError', message: 'connectControl returned no transportId'));
      throw exception;
    }
    return NearbyControlConnection(transportId: transportId);
  }

  @override
  Future<bool> writeControl({required String transportId, required List<int> data}) async {
    final raw = await _invoke<Object?>(NearbyMethodNames.writeControl, <String, Object?>{
      'transportId': transportId,
      'data': Uint8List.fromList(data),
    });
    if (raw == false) {
      final exception = NearbyNativeException(
        method: NearbyMethodNames.writeControl,
        code: 'writeRejected',
        failure: NearbyFailure.linkFailed,
        message: 'native writeControl rejected the control payload',
      );
      _addEvent(const NearbyNativeErrorEvent(code: 'writeRejected', message: 'native writeControl rejected the control payload'));
      throw exception;
    }
    return true;
  }

  @override
  Future<void> closeControl({required String transportId}) async {
    await _invokeVoid(NearbyMethodNames.closeControl, <String, Object?>{'transportId': transportId});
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
    await _invokeVoid(NearbyMethodNames.openAwarePath, <String, Object?>{
      'pathHandle': pathHandle,
      'awareHandle': awareHandle,
      'passphrase': passphrase,
      'localPort': localPort,
      'rid': rid,
      'initiator': initiator,
    });
  }

  @override
  Future<void> openDirectGroup({
    required String pathHandle,
    required String serviceHandle,
    String? groupName,
    String? passphrase,
    bool groupOwner = false,
  }) async {
    await _invokeVoid(NearbyMethodNames.openDirectGroup, <String, Object?>{
      'pathHandle': pathHandle,
      'serviceHandle': serviceHandle,
      'groupName': ?groupName,
      'passphrase': ?passphrase,
      if (groupOwner) 'groupOwner': true,
    });
  }

  @override
  Future<void> closePath({required String pathHandle}) async {
    await _invokeVoid(NearbyMethodNames.closePath, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<NearbyHotspotInfo> startHotspot({required String pathHandle, String? operationId}) async {
    final raw = await _invoke<Object?>(NearbyMethodNames.startHotspot, <String, Object?>{
      'pathHandle': pathHandle,
      if (operationId != null && operationId.isNotEmpty) 'operationId': operationId,
    });
    if (raw is! Map) {
      final exception = NearbyNativeException(
        method: NearbyMethodNames.startHotspot,
        code: 'protocolError',
        failure: NearbyFailure.protocolError,
        message: 'startHotspot returned no parameters',
      );
      _addEvent(const NearbyNativeErrorEvent(code: 'protocolError', message: 'startHotspot returned no parameters'));
      _addEvent(
        NearbyNativeLinkFailedEvent(
          pathHandle: pathHandle,
          kind: NearbyPath.hotspot,
          failure: NearbyFailure.protocolError,
          rawReason: NearbyFailure.protocolError.wireName,
        ),
      );
      throw exception;
    }
    return NearbyHotspotInfo(
      ssid: raw['ssid']?.toString() ?? '',
      passphrase: raw['passphrase']?.toString() ?? '',
      localAddress: raw['localAddress']?.toString() ?? '',
      interfaceName: raw['interfaceName']?.toString() ?? '',
      securityType: raw['securityType']?.toString(),
      securityTypeCode: raw['securityTypeCode'] is num ? (raw['securityTypeCode'] as num).toInt() : int.tryParse('${raw['securityTypeCode']}'),
      localIp: raw['localIp']?.toString(),
      networkRef: raw['networkRef']?.toString(),
      operationId: raw['operationId']?.toString(),
    );
  }

  @override
  Future<void> stopHotspot({required String pathHandle}) async {
    await _invokeVoid(NearbyMethodNames.stopHotspot, <String, Object?>{'pathHandle': pathHandle});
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
    await _invokeVoid(NearbyMethodNames.joinHotspot, <String, Object?>{
      'pathHandle': pathHandle,
      'ssid': ssid,
      'passphrase': passphrase,
      if (operationId != null && operationId.isNotEmpty) 'operationId': operationId,
      if (securityType != null && securityType.isNotEmpty) 'securityType': securityType,
      if (remoteAddress != null && remoteAddress.isNotEmpty) 'remoteAddress': remoteAddress,
    });
  }

  @override
  Future<void> leaveHotspot({required String pathHandle}) async {
    await _invokeVoid(NearbyMethodNames.leaveHotspot, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<void> openManagedStream({required String pathHandle, required String endpointRef}) async {
    await _invokeVoid(NearbyMethodNames.openManagedStream, <String, Object?>{
      'pathHandle': pathHandle,
      'endpointRef': endpointRef,
    });
  }

  @override
  Future<void> writeManagedStream({required String pathHandle, required List<int> data}) async {
    await _invokeVoid(NearbyMethodNames.writeManagedStream, <String, Object?>{
      'pathHandle': pathHandle,
      'data': Uint8List.fromList(data),
    });
  }

  @override
  Future<void> closeManagedStream({required String pathHandle}) async {
    await _invokeVoid(NearbyMethodNames.closeManagedStream, <String, Object?>{'pathHandle': pathHandle});
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _eventSubscription?.cancel();
    _eventSubscription = null;
    await _events.close();
  }
}
