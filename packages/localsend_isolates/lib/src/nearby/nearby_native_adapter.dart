import 'dart:async';
import 'dart:typed_data';

import 'package:localsend_isolates/model/nearby/nearby_types.dart';

/// Channel names used by I1's MethodChannel/EventChannel implementation and
/// implemented by N1/N2/N3.
abstract final class NearbyChannelNames {
  static const String methods = 'org.localsend.localsend_app/nearby';
  static const String events = 'org.localsend.localsend_app/nearby_events';
}

/// Method names of [NearbyChannelNames.methods].
abstract final class NearbyMethodNames {
  static const String getCapabilities = 'getCapabilities';
  static const String requestPermissions = 'requestPermissions';
  static const String startAdvertising = 'startAdvertising';
  static const String stopAdvertising = 'stopAdvertising';
  static const String startScan = 'startScan';
  static const String stopScan = 'stopScan';
  static const String connectControl = 'connectControl';
  static const String writeControl = 'writeControl';
  static const String closeControl = 'closeControl';
  static const String openAwarePath = 'openAwarePath';
  static const String openDirectGroup = 'openDirectGroup';
  static const String closePath = 'closePath';
  static const String startHotspot = 'startHotspot';
  static const String stopHotspot = 'stopHotspot';
  static const String joinHotspot = 'joinHotspot';
  static const String leaveHotspot = 'leaveHotspot';
  static const String openManagedStream = 'openManagedStream';
  static const String writeManagedStream = 'writeManagedStream';
  static const String closeManagedStream = 'closeManagedStream';
}

/// Event `type` values of [NearbyChannelNames.events].
abstract final class NearbyEventNames {
  static const String observation = 'observation';
  static const String observationLost = 'observationLost';
  static const String capabilitiesChanged = 'capabilitiesChanged';
  static const String controlOpened = 'controlOpened';
  static const String controlBytes = 'controlBytes';
  static const String controlClosed = 'controlClosed';
  static const String linkReady = 'linkReady';
  static const String linkFailed = 'linkFailed';
  static const String pathClosed = 'pathClosed';
  static const String managedStreamBytes = 'managedStreamBytes';
  static const String managedStreamClosed = 'managedStreamClosed';
  static const String advertisingStartFailed = 'advertisingStartFailed';
  static const String scanStartFailed = 'scanStartFailed';
  static const String joinRequested = 'joinRequested';
  static const String joinNetworkChanged = 'joinNetworkChanged';
  static const String joinUnavailable = 'joinUnavailable';
  static const String hotspotState = 'hotspotState';
  static const String error = 'error';
}

/// `transport` values of `connectControl`.
abstract final class NearbyTransportNames {
  static const String bleGatt = 'bleGatt';
  static const String awareMessage = 'awareMessage';
  static const String directTcp = 'directTcp';
  static const String managedStream = 'managedStream';
}

/// `kind` values used by `linkReady`, `linkFailed`, `pathClosed`.
abstract final class NearbyKindNames {
  static const String aware = 'aware';
  static const String direct = 'direct';
  static const String appleP2p = 'appleP2p';
  static const String hotspot = 'hotspot';
}

/// Capability map keys used by `getCapabilities`, `requestPermissions` and
/// `capabilitiesChanged`.
abstract final class NearbyCapabilityNames {
  static const String bleAdvertise = 'bleAdvertise';
  static const String bleScan = 'bleScan';
  static const String gattServer = 'gattServer';
  static const String gattClient = 'gattClient';
  static const String awareControl = 'awareControl';
  static const String awareData = 'awareData';
  static const String direct = 'direct';
  static const String directGroup = 'directGroup';
  static const String appleP2p = 'appleP2p';
  static const String hostHotspot = 'hostHotspot';
  static const String joinHotspot = 'joinHotspot';
  static const String managedStream = 'managedStream';

  static const List<String> all = <String>[
    bleAdvertise,
    bleScan,
    gattServer,
    gattClient,
    awareControl,
    awareData,
    direct,
    directGroup,
    appleP2p,
    hostHotspot,
    joinHotspot,
    managedStream,
  ];
}

/// Reason strings of the `reasons` map in capabilities events.
abstract final class NearbyCapabilityReasons {
  static const String unsupported = 'unsupported';
  static const String permissionDenied = 'permissionDenied';
  static const String disabled = 'disabled';
  static const String busy = 'busy';
}

/// Typed view of the native capability maps.
class NearbyCapabilities {
  final Map<String, bool> values;
  final Map<String, String> reasons;

  const NearbyCapabilities({
    this.values = const <String, bool>{},
    this.reasons = const <String, String>{},
  });

  factory NearbyCapabilities.fromMap(Map<Object?, Object?> map) {
    final values = <String, bool>{};
    final reasons = <String, String>{};
    final rawCapabilities = map['capabilities'];
    final rawValues = map['values'];
    final rawReasons = map['reasons'];
    final valueSource = rawCapabilities is Map
        ? rawCapabilities
        : rawValues is Map
        ? rawValues
        : map;
    final reasonSource = rawReasons is Map ? rawReasons : map['reason'];
    for (final entry in valueSource.entries) {
      final key = entry.key;
      if (key is String && NearbyCapabilityNames.all.contains(key)) {
        values[key] = entry.value == true;
      }
    }
    if (reasonSource is Map) {
      for (final entry in reasonSource.entries) {
        final key = entry.key;
        if (key is String && NearbyCapabilityNames.all.contains(key)) {
          reasons[key] = entry.value?.toString() ?? '';
        }
      }
    }
    return NearbyCapabilities(
      values: Map<String, bool>.unmodifiable(values),
      reasons: Map<String, String>.unmodifiable(reasons),
    );
  }

  bool get bleAdvertise => values[NearbyCapabilityNames.bleAdvertise] ?? false;
  bool get bleScan => values[NearbyCapabilityNames.bleScan] ?? false;
  bool get gattServer => values[NearbyCapabilityNames.gattServer] ?? false;
  bool get gattClient => values[NearbyCapabilityNames.gattClient] ?? false;
  bool get awareControl => values[NearbyCapabilityNames.awareControl] ?? false;
  bool get awareData => values[NearbyCapabilityNames.awareData] ?? false;
  bool get directGroup => direct && values[NearbyCapabilityNames.directGroup] == true;
  bool get direct => values[NearbyCapabilityNames.direct] ?? false;
  bool get appleP2p => values[NearbyCapabilityNames.appleP2p] ?? false;
  bool get hostHotspot => values[NearbyCapabilityNames.hostHotspot] ?? false;
  bool get joinHotspot => values[NearbyCapabilityNames.joinHotspot] ?? false;
  bool get managedStream => values[NearbyCapabilityNames.managedStream] ?? false;

  String? reasonFor(String capability) => reasons[capability];

  /// Descriptor capability bits derived from the native capability flags.
  int get descriptorCapabilities {
    var caps = 0;
    if (gattClient || gattServer) caps |= kCapGattControl;
    if (awareControl) caps |= kCapAwareControl;
    if (awareData) caps |= kCapAwareData;
    if (direct) caps |= kCapDirect;
    if (directGroup) caps |= kCapDirectGroup;
    if (appleP2p) caps |= kCapAppleP2p;
    if (hostHotspot) caps |= kCapHostHotspot;
    if (joinHotspot) caps |= kCapJoinHotspot;
    if (managedStream) caps |= kCapManagedStream;
    return caps;
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
    'capabilities': Map<String, bool>.of(values),
    'reasons': Map<String, String>.of(reasons),
  };
}

/// Result of `connectControl`.
class NearbyControlConnection {
  final String transportId;

  const NearbyControlConnection({required this.transportId});
}

/// Result of `startHotspot`.
class NearbyHotspotInfo {
  final String ssid;
  final String passphrase;
  final String localAddress;
  final String interfaceName;
  final String? securityType;
  final int? securityTypeCode;
  final String? localIp;
  final String? networkRef;
  final String? operationId;

  const NearbyHotspotInfo({
    required this.ssid,
    required this.passphrase,
    required this.localAddress,
    required this.interfaceName,
    this.securityType,
    this.securityTypeCode,
    this.localIp,
    this.networkRef,
    this.operationId,
  });
}

/// Typed native adapter interface for I1 to implement over platform channels
/// and for unit tests / desktop runtime to fake.
abstract class NearbyNativeAdapter {
  Stream<NearbyNativeEvent> get events;

  Future<NearbyCapabilities> getCapabilities();

  Future<NearbyCapabilities> requestPermissions({required List<String> capabilities});

  Future<bool> startAdvertising({
    required String rid,
    required List<int> descriptor,
    required int roles,
    required int capabilities,
    required int durationMs,
  });

  Future<void> stopAdvertising();

  Future<bool> startScan({
    required int generation,
    required int durationMs,
    bool ble = true,
    bool aware = true,
    bool direct = true,
  });

  Future<void> stopScan();

  Future<NearbyControlConnection> connectControl({
    required NearbyControlTransport transport,
    required String sourceHandle,
    String? host,
    int? port,
  });

  Future<bool> writeControl({required String transportId, required List<int> data});

  Future<void> closeControl({required String transportId});

  Future<void> openAwarePath({
    required String pathHandle,
    required String awareHandle,
    required String passphrase,
    required int localPort,
    required String rid,
    required bool initiator,
  });

  Future<void> openDirectGroup({
    required String pathHandle,
    required String serviceHandle,
    String? groupName,
    String? passphrase,
    bool groupOwner = false,
  });

  Future<void> closePath({required String pathHandle});

  Future<NearbyHotspotInfo> startHotspot({required String pathHandle, String? operationId});

  Future<void> stopHotspot({required String pathHandle});

  Future<void> joinHotspot({
    required String pathHandle,
    required String ssid,
    required String passphrase,
    String? operationId,
    String? securityType,
    String? remoteAddress,
  });

  Future<void> leaveHotspot({required String pathHandle});

  Future<void> openManagedStream({required String pathHandle, required String endpointRef});

  Future<void> writeManagedStream({required String pathHandle, required List<int> data});

  Future<void> closeManagedStream({required String pathHandle});

  Future<void> dispose();
}

/// Typed native channel events (EventChannel map payloads decoded).
sealed class NearbyNativeEvent {
  const NearbyNativeEvent();

  /// Decodes one `Map` delivered by the native event channel.
  ///
  /// Throws [FormatException] for malformed known events. Unknown `type`
  /// values are preserved as [NearbyNativeUnknownEvent].
  static NearbyNativeEvent fromMap(Map<Object?, Object?> raw) {
    final map = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is String) map[key] = entry.value;
    }
    final type = map['type'];
    if (type is! String || type.isEmpty) {
      throw const FormatException('Nearby native event is missing type');
    }
    switch (type) {
      case NearbyEventNames.observation:
        final source = NearbySource.tryParse(map['source']);
        if (source == null) throw FormatException('Invalid observation source: ${map['source']}');
        return NearbyNativeObservationEvent(
          source: source,
          sourceHandle: _requireString(map, 'sourceHandle'),
          descriptorBytes: _requireBytes(map, 'descriptor'),
          displayName: map['displayName'] as String?,
          rssi: _optionalInt(map['rssi']),
          generation: _optionalInt(map['generation']),
        );
      case NearbyEventNames.observationLost:
        final source = NearbySource.tryParse(map['source']);
        if (source == null) throw FormatException('Invalid observationLost source: ${map['source']}');
        return NearbyNativeObservationLostEvent(
          source: source,
          sourceHandle: _requireString(map, 'sourceHandle'),
          generation: _optionalInt(map['generation']),
        );
      case NearbyEventNames.capabilitiesChanged:
        return NearbyNativeCapabilitiesChangedEvent(capabilities: NearbyCapabilities.fromMap(map));
      case NearbyEventNames.controlOpened:
        final rawTlsClient = map['tlsClient'];
        return NearbyNativeControlOpenedEvent(
          transportId: _requireString(map, 'transportId'),
          tlsClient: rawTlsClient is bool ? rawTlsClient : null,
          maxMessageSize: _optionalInt(map['maxMessageSize']),
        );
      case NearbyEventNames.controlBytes:
        return NearbyNativeControlBytesEvent(
          transportId: _requireString(map, 'transportId'),
          data: _requireBytes(map, 'data'),
        );
      case NearbyEventNames.controlClosed:
        return NearbyNativeControlClosedEvent(
          transportId: _requireString(map, 'transportId'),
          reason: map['reason']?.toString(),
        );
      case NearbyEventNames.linkReady:
        final kind = NearbyPath.tryParse(map['kind']);
        if (kind == null || kind == NearbyPath.lan) {
          throw FormatException('Invalid linkReady kind: ${map['kind']}');
        }
        return NearbyNativeLinkReadyEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          kind: kind,
          host: map['host'] as String?,
          port: _optionalInt(map['port']),
          localAddress: map['localAddress'] as String?,
          interfaceName: map['interfaceName'] as String?,
          networkRef: map['networkRef']?.toString(),
          operationId: map['operationId']?.toString(),
          localIp: map['localIp']?.toString(),
          securityType: map['securityType']?.toString(),
          securityTypeCode: _optionalInt(map['securityTypeCode']),
          ssidVerified: map['ssidVerified'] is bool ? map['ssidVerified'] as bool : null,
          remoteRouteVerified: map['remoteRouteVerified'] is bool ? map['remoteRouteVerified'] as bool : null,
        );
      case NearbyEventNames.linkFailed:
        final kind = NearbyPath.tryParse(map['kind']);
        if (kind == null || kind == NearbyPath.lan) {
          throw FormatException('Invalid linkFailed kind: ${map['kind']}');
        }
        return NearbyNativeLinkFailedEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          kind: kind,
          failure: NearbyFailure.parse(map['reason']),
          rawReason: map['reason']?.toString(),
        );
      case NearbyEventNames.pathClosed:
        return NearbyNativePathClosedEvent(pathHandle: _requireString(map, 'pathHandle'));
      case NearbyEventNames.managedStreamBytes:
        return NearbyNativeManagedStreamBytesEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          data: _requireBytes(map, 'data'),
        );
      case NearbyEventNames.managedStreamClosed:
        return NearbyNativeManagedStreamClosedEvent(pathHandle: _requireString(map, 'pathHandle'));
      case NearbyEventNames.error:
        return NearbyNativeErrorEvent(
          code: _requireString(map, 'code'),
          message: map['message']?.toString(),
        );
      case NearbyEventNames.advertisingStartFailed:
        return NearbyNativeAdvertisingStartFailedEvent(
          failure: NearbyFailure.parse(map['failure']),
          source: map['source']?.toString(),
          message: map['message']?.toString(),
        );
      case NearbyEventNames.scanStartFailed:
        return NearbyNativeScanStartFailedEvent(
          generation: _optionalInt(map['generation']) ?? 0,
          failure: NearbyFailure.parse(map['failure']),
          source: map['source']?.toString(),
          message: map['message']?.toString(),
        );
      case NearbyEventNames.joinRequested:
        final kind = NearbyPath.tryParse(map['kind'] ?? NearbyKindNames.hotspot);
        if (kind != NearbyPath.hotspot) {
          throw FormatException('Invalid joinRequested kind: ${map['kind']}');
        }
        return NearbyNativeJoinRequestedEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          operationId: map['operationId']?.toString() ?? '',
          ssid: map['ssid']?.toString() ?? '',
          securityType: map['securityType']?.toString() ?? 'unknown',
        );
      case NearbyEventNames.joinNetworkChanged:
        return NearbyNativeJoinNetworkChangedEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          operationId: map['operationId']?.toString() ?? '',
          networkRef: map['networkRef']?.toString(),
          previousNetworkRef: map['previousNetworkRef']?.toString(),
        );
      case NearbyEventNames.joinUnavailable:
        return NearbyNativeJoinUnavailableEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          operationId: map['operationId']?.toString() ?? '',
          reason: map['reason']?.toString() ?? 'systemUnavailable',
          detail: map['detail']?.toString(),
        );
      case NearbyEventNames.hotspotState:
        final rawCandidates = map['candidates'];
        return NearbyNativeHotspotStateEvent(
          pathHandle: _requireString(map, 'pathHandle'),
          operationId: map['operationId']?.toString() ?? '',
          phase: _requireString(map, 'phase'),
          ssid: map['ssid']?.toString(),
          securityType: map['securityType']?.toString(),
          securityTypeCode: _optionalInt(map['securityTypeCode']),
          interfaceName: map['interfaceName']?.toString(),
          localAddress: map['localAddress']?.toString(),
          networkRef: map['networkRef']?.toString(),
          candidates: rawCandidates is List ? rawCandidates.map((value) => value.toString()).toList(growable: false) : null,
          ambiguous: map['ambiguous'] is bool ? map['ambiguous'] as bool : null,
          reason: map['reason']?.toString(),
          detail: map['detail']?.toString(),
        );
      default:
        return NearbyNativeUnknownEvent(type: type, payload: Map<String, Object?>.unmodifiable(map));
    }
  }
}

class NearbyNativeObservationEvent extends NearbyNativeEvent {
  final NearbySource source;
  final String sourceHandle;
  final Uint8List descriptorBytes;
  final String? displayName;
  final int? rssi;

  /// Scan generation echoed by the native side (null for legacy platforms).
  final int? generation;

  const NearbyNativeObservationEvent({
    required this.source,
    required this.sourceHandle,
    required this.descriptorBytes,
    this.displayName,
    this.rssi,
    this.generation,
  });

  /// Decodes the 20 byte descriptor; returns `null` for corrupted bytes.
  NearbyDescriptor? decodeDescriptor() => NearbyDescriptor.tryDecode(descriptorBytes);
}

class NearbyNativeObservationLostEvent extends NearbyNativeEvent {
  final NearbySource source;
  final String sourceHandle;

  /// Scan generation echoed by the native side (null for legacy platforms).
  final int? generation;

  const NearbyNativeObservationLostEvent({required this.source, required this.sourceHandle, this.generation});
}

class NearbyNativeCapabilitiesChangedEvent extends NearbyNativeEvent {
  final NearbyCapabilities capabilities;

  const NearbyNativeCapabilitiesChangedEvent({required this.capabilities});
}

class NearbyNativeControlOpenedEvent extends NearbyNativeEvent {
  final String transportId;

  /// `true` when this device opened the underlying byte stream and acts as
  /// TLS client; `false` when this device accepted the stream and acts as TLS
  /// server. `null` means the platform event predates this field and the
  /// runtime falls back to whether this transport was initiated by us.
  final bool? tlsClient;

  /// Maximum single Aware control message size advertised by native (F06).
  final int? maxMessageSize;

  const NearbyNativeControlOpenedEvent({required this.transportId, this.tlsClient, this.maxMessageSize});
}

class NearbyNativeControlBytesEvent extends NearbyNativeEvent {
  final String transportId;
  final Uint8List data;

  const NearbyNativeControlBytesEvent({required this.transportId, required this.data});
}

class NearbyNativeControlClosedEvent extends NearbyNativeEvent {
  final String transportId;
  final String? reason;

  const NearbyNativeControlClosedEvent({required this.transportId, this.reason});
}

class NearbyNativeLinkReadyEvent extends NearbyNativeEvent {
  final String pathHandle;
  final NearbyPath kind;
  final String? host;
  final int? port;
  final String? localAddress;
  final String? interfaceName;
  final String? networkRef;
  final String? operationId;
  final String? localIp;
  final String? securityType;
  final int? securityTypeCode;
  final bool? ssidVerified;
  final bool? remoteRouteVerified;

  const NearbyNativeLinkReadyEvent({
    required this.pathHandle,
    required this.kind,
    this.host,
    this.port,
    this.localAddress,
    this.interfaceName,
    this.networkRef,
    this.operationId,
    this.localIp,
    this.securityType,
    this.securityTypeCode,
    this.ssidVerified,
    this.remoteRouteVerified,
  });
}

class NearbyNativeJoinRequestedEvent extends NearbyNativeEvent {
  final String pathHandle;
  final String operationId;
  final String ssid;
  final String securityType;

  const NearbyNativeJoinRequestedEvent({
    required this.pathHandle,
    required this.operationId,
    required this.ssid,
    required this.securityType,
  });
}

class NearbyNativeJoinNetworkChangedEvent extends NearbyNativeEvent {
  final String pathHandle;
  final String operationId;
  final String? networkRef;
  final String? previousNetworkRef;

  const NearbyNativeJoinNetworkChangedEvent({
    required this.pathHandle,
    required this.operationId,
    this.networkRef,
    this.previousNetworkRef,
  });
}

class NearbyNativeJoinUnavailableEvent extends NearbyNativeEvent {
  final String pathHandle;
  final String operationId;
  final String reason;
  final String? detail;

  const NearbyNativeJoinUnavailableEvent({
    required this.pathHandle,
    required this.operationId,
    required this.reason,
    this.detail,
  });
}

class NearbyNativeHotspotStateEvent extends NearbyNativeEvent {
  final String pathHandle;
  final String operationId;
  final String phase;
  final String? ssid;
  final String? securityType;
  final int? securityTypeCode;
  final String? interfaceName;
  final String? localAddress;
  final String? networkRef;
  final List<String>? candidates;
  final bool? ambiguous;
  final String? reason;
  final String? detail;

  const NearbyNativeHotspotStateEvent({
    required this.pathHandle,
    required this.operationId,
    required this.phase,
    this.ssid,
    this.securityType,
    this.securityTypeCode,
    this.interfaceName,
    this.localAddress,
    this.networkRef,
    this.candidates,
    this.ambiguous,
    this.reason,
    this.detail,
  });
}

class NearbyNativeLinkFailedEvent extends NearbyNativeEvent {
  final String pathHandle;
  final NearbyPath kind;
  final NearbyFailure failure;
  final String? rawReason;

  const NearbyNativeLinkFailedEvent({
    required this.pathHandle,
    required this.kind,
    required this.failure,
    this.rawReason,
  });
}

class NearbyNativePathClosedEvent extends NearbyNativeEvent {
  final String pathHandle;

  const NearbyNativePathClosedEvent({required this.pathHandle});
}

class NearbyNativeManagedStreamBytesEvent extends NearbyNativeEvent {
  final String pathHandle;
  final Uint8List data;

  const NearbyNativeManagedStreamBytesEvent({required this.pathHandle, required this.data});
}

class NearbyNativeManagedStreamClosedEvent extends NearbyNativeEvent {
  final String pathHandle;

  const NearbyNativeManagedStreamClosedEvent({required this.pathHandle});
}

class NearbyNativeErrorEvent extends NearbyNativeEvent {
  final String code;
  final String? message;

  const NearbyNativeErrorEvent({required this.code, this.message});
}

/// Native accepted advertising but no source could actually run (or all
/// accepted sources stopped unexpectedly). Drives the coordinator's
/// [AdvertisingStartFailedEvent] so visibility never stays "on" silently.
class NearbyNativeAdvertisingStartFailedEvent extends NearbyNativeEvent {
  final NearbyFailure failure;
  final String? source;
  final String? message;

  const NearbyNativeAdvertisingStartFailedEvent({required this.failure, this.source, this.message});
}

/// Native accepted scanning but no source could actually run (or all accepted
/// sources stopped unexpectedly). [generation] echoes the Dart scan generation.
class NearbyNativeScanStartFailedEvent extends NearbyNativeEvent {
  final int generation;
  final NearbyFailure failure;
  final String? source;
  final String? message;

  const NearbyNativeScanStartFailedEvent({
    required this.generation,
    required this.failure,
    this.source,
    this.message,
  });
}

class NearbyNativeUnknownEvent extends NearbyNativeEvent {
  final String type;
  final Map<String, Object?> payload;

  const NearbyNativeUnknownEvent({required this.type, required this.payload});
}

String _requireString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is String && value.isNotEmpty) return value;
  throw FormatException('Nearby native event field "$key" must be a non-empty String');
}

int? _optionalInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

Uint8List _requireBytes(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is Uint8List) return value;
  if (value is List) {
    final bytes = Uint8List(value.length);
    for (var i = 0; i < value.length; i++) {
      final byte = value[i];
      if (byte is! int || byte < 0 || byte > 255) {
        throw FormatException('Nearby native event field "$key" contains a non-byte value');
      }
      bytes[i] = byte;
    }
    return bytes;
  }
  throw FormatException('Nearby native event field "$key" must contain bytes');
}
