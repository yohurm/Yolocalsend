import 'dart:convert';

import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/rust/api/server.dart' show RegisterDtoV2, RsServerIngress, RsServerIngress_Nearby;

/// Tracks nearby receive attempts for which the server actually received the
/// first `prepare-upload`.
///
/// The bridge starts a bounded wait-for-prepare timer when a non-LAN receiver
/// target is committed. A prepare that arrives in time marks the attempt here
/// so the timer becomes a no-op; otherwise the timer cancels the attempt and
/// releases the committed nearby slot. Entries are keyed by attempt id only and
/// cleared when that attempt ends.
class NearbyReceivePrepareTracker {
  NearbyReceivePrepareTracker._();

  static final Set<String> _prepared = <String>{};

  static void markPrepared(String attemptId) {
    final normalized = attemptId.trim();
    if (normalized.isEmpty) {
      return;
    }
    _prepared.add(normalized);
    if (_prepared.length > 128) {
      _prepared.remove(_prepared.first);
    }
  }

  static bool isPrepared(String attemptId) => _prepared.contains(attemptId.trim());

  static void clear(String attemptId) {
    _prepared.remove(attemptId.trim());
  }

  /// Test helper: forget every tracked attempt.
  static void reset() {
    _prepared.clear();
  }
}

/// Trusted nearby data carried by a server event (`RsServerIngress_Nearby`).
class NearbyIngressData {
  final String attemptId;
  final int pathEpoch;
  final String peerFingerprint;
  final String leaseId;

  const NearbyIngressData({
    required this.attemptId,
    required this.pathEpoch,
    required this.peerFingerprint,
    required this.leaseId,
  });
}

/// Returns the nearby ingress data or `null` for the regular LAN ingress.
NearbyIngressData? parseNearbyIngress(RsServerIngress ingress) {
  if (ingress is RsServerIngress_Nearby) {
    return NearbyIngressData(
      attemptId: ingress.attemptId,
      pathEpoch: ingress.pathEpoch,
      peerFingerprint: ingress.peerFingerprint,
      leaseId: ingress.leaseId,
    );
  }
  return null;
}

/// Outcome of a direct `prepare-upload` call over a nearby lease.
enum NearbyPrepareOutcome {
  ok,
  noContent,
  invalidPin,
  declined,
  recipientBusy,
  tooManyAttempts,
  failed,
}

/// Maps the HTTP status returned by `nearbyDirectPrepare` to the existing send
/// session semantics.
NearbyPrepareOutcome mapNearbyPrepareStatus(int statusCode) {
  return switch (statusCode) {
    200 => NearbyPrepareOutcome.ok,
    204 => NearbyPrepareOutcome.noContent,
    401 => NearbyPrepareOutcome.invalidPin,
    403 => NearbyPrepareOutcome.declined,
    409 => NearbyPrepareOutcome.recipientBusy,
    429 => NearbyPrepareOutcome.tooManyAttempts,
    _ => NearbyPrepareOutcome.failed,
  };
}

/// Any transport, TLS, cancellation or payload error of a direct prepare call.
NearbyPrepareOutcome mapNearbyDirectPrepareError(Object error) => NearbyPrepareOutcome.failed;

/// Parsed `PrepareUploadResponseDtoV2` from `nearbyDirectPrepare.responseJson`.
class NearbyPrepareResponse {
  final String sessionId;
  final Map<String, String> files;

  const NearbyPrepareResponse({
    required this.sessionId,
    required this.files,
  });
}

/// Strictly parses the camelCase `PrepareUploadResponseDtoV2` JSON.
NearbyPrepareResponse parseNearbyPrepareResponse(String? json) {
  if (json == null || json.isEmpty) {
    throw const FormatException('Missing nearby prepare response');
  }
  final decoded = jsonDecode(json);
  if (decoded is! Map) {
    throw const FormatException('Invalid nearby prepare response');
  }
  final sessionId = decoded['sessionId'];
  final rawFiles = decoded['files'];
  if (sessionId is! String || sessionId.isEmpty || rawFiles is! Map) {
    throw const FormatException('Invalid nearby prepare response fields');
  }
  final files = <String, String>{};
  for (final entry in rawFiles.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value is! String) {
      throw const FormatException('Invalid nearby prepare response file map');
    }
    files[key] = value;
  }
  return NearbyPrepareResponse(sessionId: sessionId, files: Map.unmodifiable(files));
}

/// Encodes the `PrepareUploadRequestDtoV2` payload sent through
/// `nearbyDirectPrepare`.
///
/// The nearby direct transport is always HTTPS (mutual TLS), so the advertised
/// `info.protocol` is pinned to `https` and never downgraded.
String encodeNearbyPrepareUploadPayload(rust_model.PrepareUploadRequestDto request) {
  return jsonEncode(prepareUploadRequestToJson(request));
}

/// Converts the request DTO into the exact camelCase JSON expected by core's
/// `PrepareUploadRequestDtoV2` / `RegisterDtoV2` / `FileDto` serde definitions.
Map<String, dynamic> prepareUploadRequestToJson(rust_model.PrepareUploadRequestDto request) {
  final info = request.info;
  return <String, dynamic>{
    'info': <String, dynamic>{
      'alias': info.alias,
      'version': info.version,
      if (info.deviceModel != null) 'deviceModel': info.deviceModel,
      if (info.deviceType != null) 'deviceType': _deviceTypeName(info.deviceType!),
      'fingerprint': info.token,
      'port': info.port,
      'protocol': 'https',
      'download': info.hasWebInterface,
    },
    'files': <String, dynamic>{
      for (final entry in request.files.entries) entry.key: _fileDtoToJson(entry.value),
    },
  };
}

String _deviceTypeName(rust_model.DeviceType type) {
  return switch (type) {
    rust_model.DeviceType.mobile => 'mobile',
    rust_model.DeviceType.desktop => 'desktop',
    rust_model.DeviceType.web => 'web',
    rust_model.DeviceType.headless => 'headless',
    rust_model.DeviceType.server => 'server',
  };
}

Map<String, dynamic> _fileDtoToJson(rust_model.FileDto file) {
  return <String, dynamic>{
    'id': file.id,
    'fileName': file.fileName,
    'size': file.size.toInt(),
    'fileType': file.fileType,
    if (file.sha256 != null) 'sha256': file.sha256,
    if (file.preview != null) 'preview': file.preview,
    if (file.metadata != null) 'metadata': _fileMetadataToJson(file.metadata!),
  };
}

Map<String, dynamic> _fileMetadataToJson(rust_model.FileMetadata metadata) {
  return <String, dynamic>{
    if (metadata.modified != null) 'modified': metadata.modified,
    if (metadata.accessed != null) 'accessed': metadata.accessed,
  };
}

/// Builds the receiver-side sender [Device] for a nearby prepare request
/// without inventing a LAN IP address.
Device nearbySenderDevice({
  required RegisterDtoV2 info,
  required String? senderFingerprint,
  required String peerFingerprint,
}) {
  final fingerprint = (senderFingerprint != null && senderFingerprint.isNotEmpty) ? senderFingerprint : peerFingerprint;
  return Device(
    signalingId: null,
    ip: null,
    version: info.version,
    port: info.port,
    https: true,
    fingerprint: fingerprint,
    alias: info.alias,
    deviceModel: info.deviceModel,
    deviceType: _dartDeviceType(info.deviceType),
    download: info.download,
    channels: const [],
  );
}

DeviceType _dartDeviceType(rust_model.DeviceType? type) {
  return switch (type) {
    rust_model.DeviceType.mobile => DeviceType.mobile,
    rust_model.DeviceType.desktop => DeviceType.desktop,
    rust_model.DeviceType.web => DeviceType.web,
    rust_model.DeviceType.headless => DeviceType.headless,
    rust_model.DeviceType.server => DeviceType.server,
    null => DeviceType.desktop,
  };
}

/// Matches a reverse cancel arriving through the nearby ingress against one of
/// our send sessions. Every field bound to the committed target must match.
///
/// A sender that has not received the prepare-upload response yet does not
/// know `remoteSessionId`; such a pending session is matched by the
/// attempt/path-epoch/fingerprint/lease binding instead and the event session
/// id is cached by the caller until the prepare response supplies it.
bool matchesNearbyReverseCancel({
  required NearbySessionTarget? nearbyTarget,
  required String? remoteSessionId,
  required String eventSessionId,
  required String attemptId,
  required int pathEpoch,
  required String peerFingerprint,
  required String leaseId,
}) {
  if (nearbyTarget == null || eventSessionId.trim().isEmpty) {
    return false;
  }
  if (remoteSessionId != null && remoteSessionId != eventSessionId) {
    return false;
  }
  if (nearbyTarget.attemptId != attemptId) {
    return false;
  }
  if ((nearbyTarget.pathEpoch ?? 0) != pathEpoch) {
    return false;
  }
  if (nearbyTarget.peerFingerprint.toUpperCase() != peerFingerprint.toUpperCase()) {
    return false;
  }
  return nearbyTarget.leaseId == leaseId;
}

/// Matches a reverse cancel arriving through the LAN ingress. Nearby sessions
/// and the nearby ingress never match, even when the IP address is the same.
bool matchesLanReverseCancel({
  required String? remoteSessionId,
  required String? targetIp,
  required bool isNearbySession,
  required String eventSessionId,
  required String eventIp,
}) {
  if (isNearbySession) {
    return false;
  }
  if (remoteSessionId == null || targetIp == null) {
    return false;
  }
  return remoteSessionId == eventSessionId && targetIp == eventIp;
}

/// Resolves whether an incoming receive request may be accepted automatically.
///
/// Nearby requests always require the manual receive confirmation flow, ignoring
/// quick save, quick save from favorites and the web upload auto accept setting.
bool resolveReceiveAutoAccept({
  required bool isNearby,
  required bool quickSaveEnabled,
  required bool quickSaveFromFavoritesEnabled,
  required bool senderIsFavorite,
  required bool webUploadAutoAccept,
}) {
  if (isNearby) {
    return false;
  }
  return quickSaveEnabled || (quickSaveFromFavoritesEnabled && senderIsFavorite) || webUploadAutoAccept;
}
