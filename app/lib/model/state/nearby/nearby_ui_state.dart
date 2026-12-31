import 'dart:convert';
import 'dart:math' as math;

/// UI-side, immutable view of the nearby (wireless) discovery coordinator.
///
/// The field names and JSON values mirror the frozen contract in
/// `docs/nearby/engineering-contract.md` section 4, so the integration layer
/// can feed a coordinator snapshot with:
///
/// ```dart
/// NearbyUiSnapshot.fromJson(coordinatorSnapshot.toJson());
/// ```
///
/// Nothing in here is a LAN [Device]: nearby candidates never carry an IP and
/// are never written into `nearbyDevicesProvider`.

const int kNearbyUiProtocolVersion = 1;
const int kNearbyUiRoleSend = 1;
const int kNearbyUiRoleReceive = 2;
const int kNearbyUiCapGattControl = 1 << 0;
const int kNearbyUiCapAwareControl = 1 << 1;
const int kNearbyUiCapAwareData = 1 << 2;
const int kNearbyUiCapDirect = 1 << 3;
const int kNearbyUiCapAppleP2p = 1 << 4;
const int kNearbyUiCapHostHotspot = 1 << 5;
const int kNearbyUiCapJoinHotspot = 1 << 6;
const int kNearbyUiCapManagedStream = 1 << 7;

/// Control carriers the coordinator can use to drive an attempt. Selection is
/// only allowed when local and remote capabilities share at least one of them,
/// even when a data path (for example a temporary hotspot) is available.
const int kNearbyUiControlCapabilities =
    kNearbyUiCapGattControl | kNearbyUiCapAwareControl | kNearbyUiCapDirect | kNearbyUiCapManagedStream;

/// Foreground scan window (contract: 15 seconds).
const int kNearbyScanDurationMs = 15000;

/// Receive visibility window (contract: default 120 seconds).
const int kNearbyVisibilityDurationMs = 120000;

enum NearbyUiSource {
  ble('ble'),
  aware('aware'),
  direct('direct'),
  appleP2p('appleP2p')
  ;

  final String wire;
  const NearbyUiSource(this.wire);

  static NearbyUiSource? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final source in NearbyUiSource.values) {
      if (source.wire == value) {
        return source;
      }
    }
    return null;
  }
}

enum NearbyUiPath {
  lan('lan'),
  aware('aware'),
  direct('direct'),
  appleP2p('appleP2p'),
  hotspot('hotspot')
  ;

  final String wire;
  const NearbyUiPath(this.wire);

  static NearbyUiPath? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    for (final path in NearbyUiPath.values) {
      if (path.wire == value) {
        return path;
      }
    }
    return null;
  }
}

enum NearbyUiPhase {
  discovered('discovered'),
  controlConnecting('controlConnecting'),
  verifying('verifying'),
  linking('linking'),
  binding('binding'),
  ready('ready'),
  failed('failed')
  ;

  final String wire;
  const NearbyUiPhase(this.wire);

  static NearbyUiPhase tryParse(Object? value) {
    if (value is String) {
      for (final phase in NearbyUiPhase.values) {
        if (phase.wire == value) {
          return phase;
        }
      }
    }
    return NearbyUiPhase.discovered;
  }
}

enum NearbyUiFailure {
  unsupported('unsupported'),
  busy('busy'),
  timeout('timeout'),
  permissionDenied('permissionDenied'),
  disabled('disabled'),
  identityMismatch('identityMismatch'),
  noSharedPath('noSharedPath'),
  linkFailed('linkFailed'),
  bindFailed('bindFailed'),
  cancelled('cancelled'),
  protocolError('protocolError'),
  networkUnavailable('networkUnavailable'),
  rejected('rejected'),
  systemNetworkUnavailable('systemNetworkUnavailable')
  ;

  final String wire;
  const NearbyUiFailure(this.wire);

  static NearbyUiFailure? tryParse(Object? value) {
    if (value is! String) {
      return null;
    }
    switch (value) {
      case 'declined':
      case 'userRejected':
        return NearbyUiFailure.rejected;
      case 'userCancelled':
        return NearbyUiFailure.cancelled;
      case 'networkNotProvided':
      case 'noUsableNetwork':
      case 'systemNetworkNotProvided':
        return NearbyUiFailure.systemNetworkUnavailable;
    }
    for (final failure in NearbyUiFailure.values) {
      if (failure.wire == value) {
        return failure;
      }
    }
    return null;
  }
}

/// Capability names requested when the user explicitly starts a search.
const List<String> kNearbySendRequestCapabilities = <String>[
  'bleScan',
  'gattClient',
  'awareControl',
  'awareData',
  'direct',
];

/// Capability names requested when the user explicitly makes this device
/// visible to nearby devices.
const List<String> kNearbyReceiveRequestCapabilities = <String>[
  'bleAdvertise',
  'gattServer',
  'awareControl',
  'awareData',
  'direct',
  'hostHotspot',
  'joinHotspot',
];

/// Public marker of a `rid`: uppercase hex of its last two bytes.
///
/// Returns an empty string when [rid] is missing or not valid Base64URL.
String nearbyMarkerFromRid(String? rid) {
  final value = rid?.trim();
  if (value == null || value.isEmpty) {
    return '';
  }
  try {
    final bytes = base64Url.decode(base64Url.normalize(value));
    if (bytes.length < 2) {
      return '';
    }
    return bytes.sublist(bytes.length - 2).map((byte) => (byte & 0xff).toRadixString(16).padLeft(2, '0')).join().toUpperCase();
  } on FormatException {
    return '';
  }
}

class NearbyUiDescriptor {
  final int version;
  final int roles;
  final int capabilities;
  final String rid;

  const NearbyUiDescriptor({
    this.version = kNearbyUiProtocolVersion,
    required this.roles,
    required this.capabilities,
    required this.rid,
  });

  String get marker => nearbyMarkerFromRid(rid);

  Map<String, dynamic> toJson() => {
    'version': version,
    'roles': roles,
    'capabilities': capabilities,
    'rid': rid,
  };

  factory NearbyUiDescriptor.fromJson(Map<String, dynamic> json) {
    return NearbyUiDescriptor(
      version: _asInt(json['version'], fallback: kNearbyUiProtocolVersion),
      roles: _asInt(json['roles']),
      capabilities: _asInt(json['capabilities']),
      rid: json['rid'] as String? ?? '',
    );
  }
}

class NearbyUiObservation {
  final NearbyUiSource source;
  final String sourceHandle;
  final NearbyUiDescriptor descriptor;
  final String? displayName;
  final int? rssi;
  final int lastSeenMs;

  const NearbyUiObservation({
    required this.source,
    required this.sourceHandle,
    required this.descriptor,
    this.displayName,
    this.rssi,
    this.lastSeenMs = 0,
  });

  Map<String, dynamic> toJson() => {
    'source': source.wire,
    'sourceHandle': sourceHandle,
    'descriptor': descriptor.toJson(),
    'displayName': displayName,
    'rssi': rssi,
    'lastSeenMs': lastSeenMs,
  };

  factory NearbyUiObservation.fromJson(Map<String, dynamic> json) {
    final rawDescriptor = json['descriptor'];
    final descriptor = rawDescriptor is Map
        ? NearbyUiDescriptor.fromJson(Map<String, dynamic>.from(rawDescriptor))
        : NearbyUiDescriptor(
            roles: _asInt(json['roles']),
            capabilities: _asInt(json['capabilities']),
            rid: json['rid'] as String? ?? '',
          );
    return NearbyUiObservation(
      source: NearbyUiSource.tryParse(json['source']) ?? NearbyUiSource.ble,
      sourceHandle: json['sourceHandle'] as String? ?? '',
      descriptor: descriptor,
      displayName: json['displayName'] as String?,
      rssi: _asNullableInt(json['rssi']),
      lastSeenMs: _asInt(json['lastSeenMs']),
    );
  }
}

class NearbyUiCandidate {
  final String candidateId;
  final String rid;
  final String? displayName;
  final int roles;
  final int capabilities;
  final String marker;
  final List<NearbyUiObservation> observations;
  final NearbyUiSource? primarySource;
  final NearbyUiPhase phase;
  final NearbyUiFailure? failure;
  final bool lanReachable;

  const NearbyUiCandidate({
    required this.candidateId,
    required this.rid,
    this.displayName,
    required this.roles,
    required this.capabilities,
    required this.marker,
    this.observations = const [],
    this.primarySource,
    this.phase = NearbyUiPhase.discovered,
    this.failure,
    this.lanReachable = false,
  });

  /// Distinct discovery sources of this candidate, preserving order.
  List<NearbyUiSource> get sources {
    final result = <NearbyUiSource>[];
    for (final observation in observations) {
      if (!result.contains(observation.source)) {
        result.add(observation.source);
      }
    }
    final primary = primarySource;
    if (primary != null && !result.contains(primary)) {
      result.add(primary);
    }
    return result;
  }

  bool get canReceive => roles & kNearbyUiRoleReceive != 0;
  bool get canSend => roles & kNearbyUiRoleSend != 0;

  Map<String, dynamic> toJson() => {
    'candidateId': candidateId,
    'rid': rid,
    'displayName': displayName,
    'roles': roles,
    'capabilities': capabilities,
    'marker': marker,
    'observations': observations.map((e) => e.toJson()).toList(growable: false),
    'primarySource': primarySource?.wire,
    'phase': phase.wire,
    'failure': failure?.wire,
    'lanReachable': lanReachable,
  };

  factory NearbyUiCandidate.fromJson(Map<String, dynamic> json) {
    final rid = json['rid'] as String? ?? '';
    final rawObservations = json['observations'] as List? ?? const [];
    final observations = rawObservations
        .whereType<Map>()
        .map((entry) => NearbyUiObservation.fromJson(Map<String, dynamic>.from(entry)))
        .toList(growable: false);
    final marker = (json['marker'] as String?)?.trim();
    return NearbyUiCandidate(
      candidateId: json['candidateId'] as String? ?? '',
      rid: rid,
      displayName: json['displayName'] as String?,
      roles: _asInt(json['roles']),
      capabilities: _asInt(json['capabilities']),
      marker: marker == null || marker.isEmpty ? nearbyMarkerFromRid(rid) : marker,
      observations: observations,
      primarySource: NearbyUiSource.tryParse(json['primarySource']),
      phase: NearbyUiPhase.tryParse(json['phase']),
      failure: NearbyUiFailure.tryParse(json['failure']),
      lanReachable: json['lanReachable'] == true,
    );
  }
}

class NearbyUiAttempt {
  final String attemptId;
  final String candidateId;
  final String rid;
  final int localRoles;
  final int remoteRoles;
  final int localCapabilities;
  final int remoteCapabilities;
  final String? peerFingerprint;
  final bool peerVerified;
  final bool rememberedPeer;
  final NearbyUiPhase phase;
  final NearbyUiPath? path;
  final int pathEpoch;
  final String? pathHandle;
  final String? leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;
  final NearbyUiFailure? failure;
  final int localRole;
  final List<NearbyUiPath> pathOrder;
  final List<NearbyUiPath> triedPaths;
  final Map<NearbyUiPath, NearbyUiFailure> pathFailures;
  final bool bindingLocked;
  final bool targetCommitted;
  final String? controlTransportId;
  final String? lanHost;
  final int? lanPort;
  final bool bothConfirmed;
  final bool localConfirmed;
  final bool remoteConfirmed;
  final bool awaitingRouteEvaluation;
  final NearbyUiFailure? lanFailure;
  final int? lanHttpStatus;
  final bool handoffCompleted;
  final bool terminal;
  final int? linkDeadlineMs;
  final int hotspotHostRole;

  const NearbyUiAttempt({
    required this.attemptId,
    required this.candidateId,
    required this.rid,
    this.localRoles = kNearbyUiRoleSend,
    this.remoteRoles = kNearbyUiRoleReceive,
    this.localCapabilities = 0,
    this.remoteCapabilities = 0,
    this.peerFingerprint,
    this.peerVerified = false,
    this.rememberedPeer = false,
    this.phase = NearbyUiPhase.discovered,
    this.path,
    this.pathEpoch = 0,
    this.pathHandle,
    this.leaseId,
    this.remoteHost,
    this.remotePort,
    this.reversePort,
    this.managedStreamId,
    this.failure,
    this.localRole = kNearbyUiRoleSend,
    this.pathOrder = const [],
    this.triedPaths = const [],
    this.pathFailures = const {},
    this.bindingLocked = false,
    this.targetCommitted = false,
    this.controlTransportId,
    this.lanHost,
    this.lanPort,
    this.bothConfirmed = false,
    this.localConfirmed = false,
    this.remoteConfirmed = false,
    this.awaitingRouteEvaluation = false,
    this.lanFailure,
    this.lanHttpStatus,
    this.handoffCompleted = false,
    this.terminal = false,
    this.linkDeadlineMs,
    this.hotspotHostRole = 0,
  });

  String get marker => nearbyMarkerFromRid(rid);

  /// Whether this device is the receiving side of the attempt.
  bool get isReceiver => localRole == kNearbyUiRoleReceive;

  /// This device is joining a temporary hotspot hosted by the peer and has not
  /// reached a terminal phase yet. The system may show its own connection
  /// prompt; the UI must explain that the temporary network may have no
  /// internet access and offer cancel/retry.
  bool get joiningHotspot =>
      path == NearbyUiPath.hotspot &&
      hotspotHostRole != 0 &&
      hotspotHostRole != localRole &&
      phase != NearbyUiPhase.ready &&
      phase != NearbyUiPhase.failed;

  Map<String, dynamic> toJson() => {
    'attemptId': attemptId,
    'candidateId': candidateId,
    'rid': rid,
    'localRoles': localRoles,
    'remoteRoles': remoteRoles,
    'localCapabilities': localCapabilities,
    'remoteCapabilities': remoteCapabilities,
    'peerFingerprint': peerFingerprint,
    'peerVerified': peerVerified,
    'rememberedPeer': rememberedPeer,
    'phase': phase.wire,
    'path': path?.wire,
    'pathEpoch': pathEpoch,
    'pathHandle': pathHandle,
    'leaseId': leaseId,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'reversePort': reversePort,
    'managedStreamId': managedStreamId,
    'failure': failure?.wire,
    'localRole': localRole,
    'pathOrder': pathOrder.map((path) => path.wire).toList(growable: false),
    'triedPaths': triedPaths.map((path) => path.wire).toList(growable: false),
    'pathFailures': <String, String>{
      for (final entry in pathFailures.entries) entry.key.wire: entry.value.wire,
    },
    'bindingLocked': bindingLocked,
    'targetCommitted': targetCommitted,
    'controlTransportId': controlTransportId,
    'lanHost': lanHost,
    'lanPort': lanPort,
    'bothConfirmed': bothConfirmed,
    'localConfirmed': localConfirmed,
    'remoteConfirmed': remoteConfirmed,
    'awaitingRouteEvaluation': awaitingRouteEvaluation,
    'lanFailure': lanFailure?.wire,
    'lanHttpStatus': lanHttpStatus,
    'handoffCompleted': handoffCompleted,
    'terminal': terminal,
    'linkDeadlineMs': linkDeadlineMs,
    'hotspotHostRole': hotspotHostRole,
  };

  factory NearbyUiAttempt.fromJson(Map<String, dynamic> json) {
    final pathFailures = <NearbyUiPath, NearbyUiFailure>{};
    final rawPathFailures = json['pathFailures'];
    if (rawPathFailures is Map) {
      for (final entry in rawPathFailures.entries) {
        final path = NearbyUiPath.tryParse(entry.key);
        final failure = NearbyUiFailure.tryParse(entry.value);
        if (path != null && failure != null) {
          pathFailures[path] = failure;
        }
      }
    }
    List<NearbyUiPath> parsePaths(Object? raw) {
      if (raw is! List) {
        return const [];
      }
      final result = <NearbyUiPath>[];
      for (final entry in raw) {
        final path = NearbyUiPath.tryParse(entry);
        if (path != null) {
          result.add(path);
        }
      }
      return List.unmodifiable(result);
    }

    return NearbyUiAttempt(
      attemptId: json['attemptId'] as String? ?? '',
      candidateId: json['candidateId'] as String? ?? '',
      rid: json['rid'] as String? ?? '',
      localRoles: _asInt(json['localRoles']),
      remoteRoles: _asInt(json['remoteRoles']),
      localCapabilities: _asInt(json['localCapabilities']),
      remoteCapabilities: _asInt(json['remoteCapabilities']),
      peerFingerprint: json['peerFingerprint'] as String?,
      peerVerified: json['peerVerified'] == true,
      rememberedPeer: json['rememberedPeer'] == true,
      phase: NearbyUiPhase.tryParse(json['phase']),
      path: NearbyUiPath.tryParse(json['path']),
      pathEpoch: _asInt(json['pathEpoch']),
      pathHandle: json['pathHandle'] as String?,
      leaseId: json['leaseId'] as String?,
      remoteHost: json['remoteHost'] as String?,
      remotePort: _asNullableInt(json['remotePort']),
      reversePort: _asNullableInt(json['reversePort']),
      managedStreamId: _asNullableInt(json['managedStreamId']),
      failure: NearbyUiFailure.tryParse(json['failure']),
      localRole: _asInt(json['localRole'], fallback: kNearbyUiRoleSend),
      pathOrder: parsePaths(json['pathOrder']),
      triedPaths: parsePaths(json['triedPaths']),
      pathFailures: Map.unmodifiable(pathFailures),
      bindingLocked: json['bindingLocked'] == true,
      targetCommitted: json['targetCommitted'] == true,
      controlTransportId: json['controlTransportId'] as String?,
      lanHost: json['lanHost'] as String?,
      lanPort: _asNullableInt(json['lanPort']),
      bothConfirmed: json['bothConfirmed'] == true,
      localConfirmed: json['localConfirmed'] == true,
      remoteConfirmed: json['remoteConfirmed'] == true,
      awaitingRouteEvaluation: json['awaitingRouteEvaluation'] == true,
      lanFailure: NearbyUiFailure.tryParse(json['lanFailure']),
      lanHttpStatus: _asNullableInt(json['lanHttpStatus']),
      handoffCompleted: json['handoffCompleted'] == true,
      terminal: json['terminal'] == true,
      linkDeadlineMs: _asNullableInt(json['linkDeadlineMs']),
      hotspotHostRole: _asInt(json['hotspotHostRole']),
    );
  }
}

class NearbyUiSessionTarget {
  final String attemptId;
  final String rid;
  final String peerFingerprint;
  final NearbyUiPath path;
  final int localRole;
  final String leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;
  final int? pathEpoch;
  final int? expiresAtMs;

  const NearbyUiSessionTarget({
    required this.attemptId,
    required this.rid,
    required this.peerFingerprint,
    required this.path,
    required this.localRole,
    required this.leaseId,
    this.remoteHost,
    this.remotePort,
    this.reversePort,
    this.managedStreamId,
    this.pathEpoch,
    this.expiresAtMs,
  });

  Map<String, dynamic> toJson() => {
    'attemptId': attemptId,
    'rid': rid,
    'peerFingerprint': peerFingerprint,
    'path': path.wire,
    'localRole': localRole,
    'leaseId': leaseId,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'reversePort': reversePort,
    'managedStreamId': managedStreamId,
    'pathEpoch': pathEpoch,
    'expiresAtMs': expiresAtMs,
  };

  factory NearbyUiSessionTarget.fromJson(Map<String, dynamic> json) {
    return NearbyUiSessionTarget(
      attemptId: json['attemptId'] as String? ?? '',
      rid: json['rid'] as String? ?? '',
      peerFingerprint: json['peerFingerprint'] as String? ?? '',
      path: NearbyUiPath.tryParse(json['path']) ?? NearbyUiPath.lan,
      localRole: _asInt(json['localRole']),
      leaseId: json['leaseId'] as String? ?? '',
      remoteHost: json['remoteHost'] as String?,
      remotePort: _asNullableInt(json['remotePort']),
      reversePort: _asNullableInt(json['reversePort']),
      managedStreamId: _asNullableInt(json['managedStreamId']),
      pathEpoch: _asNullableInt(json['pathEpoch']),
      expiresAtMs: _asNullableInt(json['expiresAtMs']),
    );
  }
}

const Object _unset = Object();

class NearbyUiSnapshot {
  final int generation;
  final int? scanDeadlineMs;
  final int? advertiseDeadlineMs;
  final int nowMs;
  final bool advertising;
  final bool restrictedEntrance;
  final String? advertisingRid;
  final List<NearbyUiCandidate> candidates;
  final NearbyUiAttempt? attempt;
  final NearbyUiSessionTarget? target;
  final NearbyUiFailure? lastFailure;

  const NearbyUiSnapshot({
    this.generation = 0,
    this.scanDeadlineMs,
    this.advertiseDeadlineMs,
    this.nowMs = 0,
    this.advertising = false,
    this.restrictedEntrance = false,
    this.advertisingRid,
    this.candidates = const [],
    this.attempt,
    this.target,
    this.lastFailure,
  });

  const NearbyUiSnapshot.empty() : this();

  NearbyUiSnapshot copyWith({
    int? generation,
    Object? scanDeadlineMs = _unset,
    Object? advertiseDeadlineMs = _unset,
    int? nowMs,
    bool? advertising,
    bool? restrictedEntrance,
    Object? advertisingRid = _unset,
    List<NearbyUiCandidate>? candidates,
    Object? attempt = _unset,
    Object? target = _unset,
    Object? lastFailure = _unset,
  }) {
    return NearbyUiSnapshot(
      generation: generation ?? this.generation,
      scanDeadlineMs: identical(scanDeadlineMs, _unset) ? this.scanDeadlineMs : scanDeadlineMs as int?,
      advertiseDeadlineMs: identical(advertiseDeadlineMs, _unset) ? this.advertiseDeadlineMs : advertiseDeadlineMs as int?,
      nowMs: nowMs ?? this.nowMs,
      advertising: advertising ?? this.advertising,
      restrictedEntrance: restrictedEntrance ?? this.restrictedEntrance,
      advertisingRid: identical(advertisingRid, _unset) ? this.advertisingRid : advertisingRid as String?,
      candidates: candidates ?? this.candidates,
      attempt: identical(attempt, _unset) ? this.attempt : attempt as NearbyUiAttempt?,
      target: identical(target, _unset) ? this.target : target as NearbyUiSessionTarget?,
      lastFailure: identical(lastFailure, _unset) ? this.lastFailure : lastFailure as NearbyUiFailure?,
    );
  }

  Map<String, dynamic> toJson() => {
    'generation': generation,
    'scanDeadlineMs': scanDeadlineMs,
    'advertiseDeadlineMs': advertiseDeadlineMs,
    'nowMs': nowMs,
    'advertising': advertising,
    'restrictedEntrance': restrictedEntrance,
    'advertisingRid': advertisingRid,
    'candidates': candidates.map((e) => e.toJson()).toList(growable: false),
    'attempt': attempt?.toJson(),
    'target': target?.toJson(),
    'lastFailure': lastFailure?.wire,
  };

  factory NearbyUiSnapshot.fromJson(Map<String, dynamic> json) {
    final rawCandidates = json['candidates'] as List? ?? const [];
    final rawAttempt = json['attempt'];
    final rawTarget = json['target'];
    return NearbyUiSnapshot(
      generation: _asInt(json['generation']),
      scanDeadlineMs: _asNullableInt(json['scanDeadlineMs']),
      advertiseDeadlineMs: _asNullableInt(json['advertiseDeadlineMs']),
      nowMs: _asInt(json['nowMs']),
      advertising: json['advertising'] == true,
      restrictedEntrance: json['restrictedEntrance'] == true,
      advertisingRid: json['advertisingRid'] as String?,
      candidates: rawCandidates.whereType<Map>().map((entry) => NearbyUiCandidate.fromJson(Map<String, dynamic>.from(entry))).toList(growable: false),
      attempt: rawAttempt is Map ? NearbyUiAttempt.fromJson(Map<String, dynamic>.from(rawAttempt)) : null,
      target: rawTarget is Map ? NearbyUiSessionTarget.fromJson(Map<String, dynamic>.from(rawTarget)) : null,
      lastFailure: NearbyUiFailure.tryParse(json['lastFailure']),
    );
  }
}

/// Platform capability and permission summary reported by the native adapter.
class NearbyUiPlatformStatus {
  final bool available;
  final NearbyUiFailure? failure;
  final bool canOpenSettings;
  final int localRoles;
  final int localCapabilities;
  final Map<String, NearbyUiFailure> capabilityFailures;

  const NearbyUiPlatformStatus({
    required this.available,
    this.failure,
    this.canOpenSettings = false,
    this.localRoles = kNearbyUiRoleSend | kNearbyUiRoleReceive,
    this.localCapabilities = 0,
    this.capabilityFailures = const {},
  });
}

enum NearbyUiUnavailableReason {
  localCannotSend,
  notReceiving,
  noDataPath,
  localMissingPath,
}

class NearbyUiPathSupport {
  final List<NearbyUiPath> paths;
  final NearbyUiUnavailableReason? reason;

  const NearbyUiPathSupport({
    required this.paths,
    this.reason,
  });

  bool get canSend => paths.isNotEmpty && reason == null;
}

/// Derives displayable transfer paths and an actionable reason from the
/// candidate's advertised roles/capabilities. When [localCapabilities] is
/// non-zero, common paths are intersected with the local capabilities.
NearbyUiPathSupport nearbyPathSupportFor(
  NearbyUiCandidate candidate, {
  int localRoles = 0,
  int localCapabilities = 0,
}) {
  if (localRoles != 0 && localRoles & kNearbyUiRoleSend == 0) {
    return const NearbyUiPathSupport(paths: [], reason: NearbyUiUnavailableReason.localCannotSend);
  }
  if (!candidate.canReceive) {
    return const NearbyUiPathSupport(paths: [], reason: NearbyUiUnavailableReason.notReceiving);
  }

  final caps = candidate.capabilities;
  final checkLocal = localCapabilities != 0;
  bool localHas(int bit) => localCapabilities & bit != 0;
  bool candidateHas(int bit) => caps & bit != 0;

  // Mirror the coordinator's `_controlTransports`: without a shared control
  // carrier the attempt is rejected before any data path is opened, so the
  // candidate must not look selectable in the UI.
  final candidateControl = caps & kNearbyUiControlCapabilities;
  final sharedControl = checkLocal ? candidateControl & localCapabilities : candidateControl;
  if (sharedControl == 0) {
    return NearbyUiPathSupport(
      paths: const [],
      reason: checkLocal && candidateControl != 0
          ? NearbyUiUnavailableReason.localMissingPath
          : NearbyUiUnavailableReason.noDataPath,
    );
  }

  final paths = <NearbyUiPath>[];
  if (candidate.lanReachable) {
    paths.add(NearbyUiPath.lan);
  }
  if (candidateHas(kNearbyUiCapAwareData) && (!checkLocal || localHas(kNearbyUiCapAwareData))) {
    paths.add(NearbyUiPath.aware);
  }
  if (candidateHas(kNearbyUiCapDirect) && (!checkLocal || localHas(kNearbyUiCapDirect))) {
    paths.add(NearbyUiPath.direct);
  }
  if (candidateHas(kNearbyUiCapAppleP2p) && (!checkLocal || localHas(kNearbyUiCapAppleP2p))) {
    paths.add(NearbyUiPath.appleP2p);
  }
  final candidateHost = candidateHas(kNearbyUiCapHostHotspot);
  final candidateJoin = candidateHas(kNearbyUiCapJoinHotspot);
  if (candidateHost || candidateJoin) {
    if (!checkLocal) {
      paths.add(NearbyUiPath.hotspot);
    } else if ((candidateHost && localHas(kNearbyUiCapJoinHotspot)) || (candidateJoin && localHas(kNearbyUiCapHostHotspot))) {
      paths.add(NearbyUiPath.hotspot);
    }
  }

  if (paths.isEmpty) {
    final hasAnyDataCapability =
        candidateHas(kNearbyUiCapAwareData) ||
        candidateHas(kNearbyUiCapDirect) ||
        candidateHas(kNearbyUiCapAppleP2p) ||
        candidateHas(kNearbyUiCapHostHotspot) ||
        candidateHas(kNearbyUiCapJoinHotspot);
    return NearbyUiPathSupport(
      paths: const [],
      reason: checkLocal && hasAnyDataCapability ? NearbyUiUnavailableReason.localMissingPath : NearbyUiUnavailableReason.noDataPath,
    );
  }
  return NearbyUiPathSupport(paths: List.unmodifiable(paths), reason: null);
}

class NearbyUiState {
  final NearbyUiSnapshot snapshot;
  final int nowMs;
  final int localRoles;
  final int localCapabilities;
  final bool platformStatusKnown;
  final bool platformAvailable;
  final NearbyUiFailure? platformFailure;
  final bool canOpenSettings;
  final bool actionsBound;
  final Map<String, NearbyUiFailure> capabilityFailures;

  /// Attempt ids for which the local user explicitly confirmed in this UI
  /// session. Used together with the snapshot's own confirmation flags so the
  /// "confirmed here, waiting for peer" state survives dialog dismissal and
  /// foreground/background transitions.
  final Set<String> localConfirmedAttempts;

  /// Attempt ids rejected by the local user. Legacy coordinators report a user
  /// rejection as `permissionDenied`; this set restores the user-rejection
  /// classification without hiding real permission failures.
  final Set<String> localRejectedAttempts;

  const NearbyUiState({
    this.snapshot = const NearbyUiSnapshot.empty(),
    this.nowMs = 0,
    this.localRoles = kNearbyUiRoleSend | kNearbyUiRoleReceive,
    this.localCapabilities = 0,
    this.platformStatusKnown = false,
    this.platformAvailable = true,
    this.platformFailure,
    this.canOpenSettings = false,
    this.actionsBound = false,
    this.capabilityFailures = const {},
    this.localConfirmedAttempts = const {},
    this.localRejectedAttempts = const {},
  });

  factory NearbyUiState.initial({required int nowMs}) => NearbyUiState(nowMs: nowMs);

  NearbyUiCandidate? get attemptCandidate {
    final current = snapshot.attempt;
    if (current == null) {
      return null;
    }
    for (final candidate in snapshot.candidates) {
      if (candidate.candidateId == current.candidateId) {
        return candidate;
      }
    }
    return null;
  }

  int get scanRemainingMs {
    final deadline = snapshot.scanDeadlineMs;
    if (deadline == null) {
      return 0;
    }
    return math.max(0, deadline - nowMs);
  }

  /// A search window is only displayed while the platform is usable. When the
  /// platform became unavailable (or the coordinator cleared the deadline
  /// after a failed start) the UI must never claim to be searching.
  bool get scanActive => !unavailable && snapshot.scanDeadlineMs != null && scanRemainingMs > 0;

  double get scanProgress => (scanRemainingMs / kNearbyScanDurationMs).clamp(0.0, 1.0);

  int get advertiseRemainingMs {
    final deadline = snapshot.advertiseDeadlineMs;
    if (deadline == null) {
      return 0;
    }
    return math.max(0, deadline - nowMs);
  }

  bool get advertisingActive => !unavailable && snapshot.advertising && (snapshot.advertiseDeadlineMs == null || advertiseRemainingMs > 0);

  bool get advertisingExpired => snapshot.advertiseDeadlineMs != null && advertiseRemainingMs <= 0;

  String get advertisingMarker => nearbyMarkerFromRid(snapshot.advertisingRid);

  NearbyUiAttempt? get attempt => snapshot.attempt;

  bool get connecting {
    final phase = snapshot.attempt?.phase;
    return phase == NearbyUiPhase.discovered ||
        phase == NearbyUiPhase.controlConnecting ||
        phase == NearbyUiPhase.linking ||
        phase == NearbyUiPhase.binding;
  }

  bool get verifying => snapshot.attempt?.phase == NearbyUiPhase.verifying;

  bool get ready => snapshot.attempt?.phase == NearbyUiPhase.ready;

  /// Terminal attempts stay visible for status/error display, but must not
  /// block choosing a new target or retrying.
  bool get attemptTerminal {
    final phase = snapshot.attempt?.phase;
    return phase == NearbyUiPhase.failed || phase == NearbyUiPhase.ready;
  }

  /// The receiver is waiting for the local user to compare certificates.
  bool get receiveVerificationPending {
    final current = snapshot.attempt;
    if (current == null || current.phase != NearbyUiPhase.verifying || !current.isReceiver) {
      return false;
    }
    final peer = current.peerFingerprint;
    return peer != null && peer.isNotEmpty;
  }

  /// Local user already confirmed and the peer confirmation is still pending.
  bool get waitingForPeerConfirmation {
    final current = snapshot.attempt;
    if (current == null || current.phase != NearbyUiPhase.verifying) {
      return false;
    }
    final peer = current.peerFingerprint;
    if (peer == null || peer.isEmpty) {
      return false;
    }
    final local = current.localConfirmed || localConfirmedAttempts.contains(current.attemptId);
    final remote = current.remoteConfirmed || current.bothConfirmed;
    return local && !remote;
  }

  /// Failure that should be shown with recovery guidance right now.
  NearbyUiFailure? get activeFailure {
    final current = snapshot.attempt;
    if (current != null) {
      if (current.phase == NearbyUiPhase.failed) {
        final failure = current.failure ?? snapshot.lastFailure ?? NearbyUiFailure.linkFailed;
        if (failure == NearbyUiFailure.permissionDenied && localRejectedAttempts.contains(current.attemptId)) {
          return NearbyUiFailure.rejected;
        }
        return failure;
      }
      return null;
    }
    return snapshot.lastFailure;
  }

  bool get unavailable => platformStatusKnown && !platformAvailable;

  NearbyUiState copyWith({
    NearbyUiSnapshot? snapshot,
    int? nowMs,
    int? localRoles,
    int? localCapabilities,
    bool? platformStatusKnown,
    bool? platformAvailable,
    Object? platformFailure = _unset,
    bool? canOpenSettings,
    bool? actionsBound,
    Map<String, NearbyUiFailure>? capabilityFailures,
    Set<String>? localConfirmedAttempts,
    Set<String>? localRejectedAttempts,
  }) {
    return NearbyUiState(
      snapshot: snapshot ?? this.snapshot,
      nowMs: nowMs ?? this.nowMs,
      localRoles: localRoles ?? this.localRoles,
      localCapabilities: localCapabilities ?? this.localCapabilities,
      platformStatusKnown: platformStatusKnown ?? this.platformStatusKnown,
      platformAvailable: platformAvailable ?? this.platformAvailable,
      platformFailure: identical(platformFailure, _unset) ? this.platformFailure : platformFailure as NearbyUiFailure?,
      canOpenSettings: canOpenSettings ?? this.canOpenSettings,
      actionsBound: actionsBound ?? this.actionsBound,
      capabilityFailures: capabilityFailures ?? this.capabilityFailures,
      localConfirmedAttempts: localConfirmedAttempts ?? this.localConfirmedAttempts,
      localRejectedAttempts: localRejectedAttempts ?? this.localRejectedAttempts,
    );
  }
}

int _asInt(Object? value, {int fallback = 0}) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value) ?? fallback;
  }
  return fallback;
}

int? _asNullableInt(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value);
  }
  return null;
}
