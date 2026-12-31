import 'dart:convert';
import 'dart:math';

/// Version of the nearby rendezvous descriptor and control wire format.
const int kNearbyProtocolVersion = 1;

/// Length of the binary rendezvous descriptor in bytes.
const int kNearbyDescriptorLength = 20;

/// Capability bits in the rendezvous descriptor (bits 0..7).
const int kCapGattControl = 1 << 0;
const int kCapAwareControl = 1 << 1;
const int kCapAwareData = 1 << 2;
const int kCapDirect = 1 << 3;
const int kCapAppleP2p = 1 << 4;
const int kCapHostHotspot = 1 << 5;
const int kCapJoinHotspot = 1 << 6;
const int kCapManagedStream = 1 << 7;
/// API 29+ devices can bootstrap a non-persistent Direct group over authenticated GATT.
const int kCapDirectGroup = 1 << 8;

/// Mask of all defined capability bits. Bits above this are reserved and ignored on read.
const int kNearbyCapabilityMask = 0x1FF;

/// Role bits in the rendezvous descriptor.
const int kRoleSend = 1;
const int kRoleReceive = 2;

/// Fixed protocol constants shared with `packages/core/src/nearby/mod.rs`.
const String kNearbyServiceUuid = 'f59fb957-702a-4a90-9a7f-058fede2aa9a';
const String kNearbyBleServiceUuid = kNearbyServiceUuid;
const String kNearbyGattDescriptorUuid = '762e4203-41f1-4b69-8497-cebeb7c5a6d3';
const String kNearbyGattControlUpUuid = '8404c362-2099-40f3-901c-2cbaffadae49';
const String kNearbyGattControlDownUuid = 'dfdee688-2214-4a57-a5a9-14aa4ff5dba9';
const String kNearbyAwareServiceName = 'yolocal-nearby';
const String kNearbyBonjourServiceType = '_yolocal._tcp';
const int kNearbyDirectControlPort = 53318;
const int kNearbyMaxControlMessageBytes = 8192;
const int kNearbyMaxBindBodyBytes = 1024;
const String kNearbyBindPath = '/yolocalsend/nearby/v1/bind';
const String kNearbyControlAlpn = 'yolocal-nearby/1';

/// Timeouts in monotonic milliseconds (engineering initial values).
const int kNearbyScanWindowMs = 15000;
const int kNearbyAdvertiseWindowMs = 120000;
const int kNearbyObservationTtlMs = 30000;
const int kNearbyControlTimeoutMs = 20000;
const int kNearbyUserConfirmTimeoutMs = 90000;
const int kNearbyLinkTimeoutMs = 20000;
/// Path-level budget for a temporary hotspot from Propose until both Ready.
const int kNearbyHotspotReadyTimeoutMs = 80000;
const int kNearbySystemGrantExtraMs = 60000;
const int kNearbyTicketTtlMs = 60000;
const int kNearbyBindTimeoutMs = 60000;
const int kNearbyTcpConnectTimeoutMs = 5000;
const int kNearbyCancelTimeoutMs = 2000;
const int kNearbyReleaseTimeoutMs = 5000;

/// Monotonic budget for route selection through binding, starting only after
/// both peers confirmed. Verification time never consumes this budget.
const int kNearbyLinkPhaseTimeoutMs = 150000;
/// Backwards-compatible name for [kNearbyLinkPhaseTimeoutMs].
const int kNearbyAttemptTimeoutMs = kNearbyLinkPhaseTimeoutMs;

/// BLE and local discovery sources that can produce a [NearbyObservation].
enum NearbySource {
  ble,
  aware,
  direct,
  appleP2p
  ;

  String get wireName => name;

  static NearbySource? tryParse(Object? value) {
    if (value is! String) return null;
    for (final source in NearbySource.values) {
      if (source.name == value) return source;
    }
    return null;
  }

  static NearbySource parse(Object? value) {
    final source = tryParse(value);
    if (source == null) throw FormatException('Unknown nearby source: $value');
    return source;
  }
}

/// Data paths in the fixed preference order used by the coordinator.
enum NearbyPath {
  lan,
  aware,
  direct,
  appleP2p,
  hotspot
  ;

  String get wireName => name;

  static NearbyPath? tryParse(Object? value) {
    if (value is! String) return null;
    for (final path in NearbyPath.values) {
      if (path.name == value) return path;
    }
    return null;
  }

  static NearbyPath parse(Object? value) {
    final path = tryParse(value);
    if (path == null) throw FormatException('Unknown nearby path: $value');
    return path;
  }
}

/// Coarse lifecycle phase of a candidate or attempt.
enum NearbyPhase {
  discovered,
  controlConnecting,
  verifying,
  linking,
  binding,
  ready,
  failed
  ;

  String get wireName => name;

  static NearbyPhase tryParse(Object? value, [NearbyPhase fallback = NearbyPhase.discovered]) {
    if (value is! String) return fallback;
    for (final phase in NearbyPhase.values) {
      if (phase.name == value) return phase;
    }
    return fallback;
  }
}

/// Failure categories. The first eight are also used as native reason strings.
enum NearbyFailure {
  unsupported,
  busy,
  timeout,
  permissionDenied,
  identityMismatch,
  noSharedPath,
  linkFailed,
  bindFailed,
  cancelled,
  protocolError,
  networkUnavailable,
  rejected,
  systemNetworkUnavailable
  ;

  String get wireName => name;

  bool get isTerminal => this == identityMismatch || this == permissionDenied || this == protocolError || this == rejected;

  static NearbyFailure? tryParse(Object? value) {
    if (value is! String) return null;
    for (final failure in NearbyFailure.values) {
      if (failure.name == value) return failure;
    }
    if (value == 'disabled') return NearbyFailure.permissionDenied;
    if (value == 'declined' || value == 'userRejected') return NearbyFailure.rejected;
    if (value == 'noUsableNetwork' || value == 'systemUnavailable' || value == 'userUnavailable') {
      return NearbyFailure.systemNetworkUnavailable;
    }
    return null;
  }

  static NearbyFailure parse(Object? value, {NearbyFailure fallback = NearbyFailure.linkFailed}) {
    return tryParse(value) ?? fallback;
  }
}

/// Control message types (names match the wire enum in the engineering contract).
enum NearbyControlType {
  hello('Hello'),
  confirm('Confirm'),
  reject('Reject'),
  propose('Propose'),
  accept('Accept'),
  unavailable('Unavailable'),
  linkParameters('LinkParameters'),
  ready('Ready'),
  grant('Grant'),
  abort('Abort'),
  released('Released')
  ;

  final String wireName;

  const NearbyControlType(this.wireName);

  static NearbyControlType? tryParse(Object? value) {
    if (value is! String) return null;
    for (final type in NearbyControlType.values) {
      if (type.wireName == value || type.name == value) return type;
    }
    return null;
  }
}

/// Control transports in preference order.
enum NearbyControlTransport {
  bleGatt('bleGatt'),
  awareMessage('awareMessage'),
  directTcp('directTcp'),
  managedStream('managedStream')
  ;

  final String wireName;

  const NearbyControlTransport(this.wireName);

  static NearbyControlTransport? tryParse(Object? value) {
    if (value is! String) return null;
    for (final transport in NearbyControlTransport.values) {
      if (transport.wireName == value) return transport;
    }
    return null;
  }
}

/// Encodes bytes as unpadded Base64URL.
String encodeNearbyBase64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

int _randomByte(Random random) => random.nextInt(256);

List<int> nearbyRandomBytes(int length, [Random? random]) {
  if (length <= 0) throw ArgumentError.value(length, 'length', 'must be positive');
  final rng = random ?? Random.secure();
  return List<int>.generate(length, (_) => _randomByte(rng));
}

/// Decodes an unpadded Base64URL string, returning `null` when it is malformed or non-canonical.
List<int>? tryDecodeNearbyBase64Url(Object? value) {
  if (value is! String || value.isEmpty || value.contains('=')) return null;
  for (final unit in value.codeUnits) {
    final ok = (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A) || (unit >= 0x30 && unit <= 0x39) || unit == 0x2D || unit == 0x5F;
    if (!ok) return null;
  }
  final padding = (4 - value.length % 4) % 4;
  try {
    final bytes = base64Url.decode(value + ('=' * padding));
    // Reject non-canonical encodings such as stray trailing bits.
    if (encodeNearbyBase64Url(bytes) != value) return null;
    return bytes;
  } on FormatException {
    return null;
  }
}

/// Generates a 16 byte random identifier (22 character unpadded Base64URL).
String newNearbyId([Random? random]) => encodeNearbyBase64Url(nearbyRandomBytes(16, random));

/// Generates a 32 byte random ticket (43 character unpadded Base64URL).
String newNearbyTicket([Random? random]) => encodeNearbyBase64Url(nearbyRandomBytes(32, random));

/// Compares two byte sequences as unsigned bytes, lexicographically.
int compareNearbyUnsignedBytes(List<int> a, List<int> b) {
  final length = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < length; i++) {
    final difference = (a[i] & 0xFF) - (b[i] & 0xFF);
    if (difference != 0) return difference < 0 ? -1 : 1;
  }
  if (a.length == b.length) return 0;
  return a.length < b.length ? -1 : 1;
}

/// Compares two 16 byte Base64URL attempt IDs using unsigned byte order.
///
/// This is the deterministic tie-breaker for two peers that select each other
/// at the same time: the attempt with the smaller unsigned byte sequence wins.
int compareNearbyAttemptIds(String a, String b) {
  final aBytes = tryDecodeNearbyBase64Url(a);
  final bBytes = tryDecodeNearbyBase64Url(b);
  if (aBytes == null || bBytes == null) {
    throw FormatException('Invalid nearby attempt ID');
  }
  final result = compareNearbyUnsignedBytes(aBytes, bBytes);
  if (result != 0) return result;
  return a.length == b.length ? 0 : (a.length < b.length ? -1 : 1);
}

int _readUint16BigEndian(List<int> bytes, int offset) => ((bytes[offset] & 0xFF) << 8) | (bytes[offset + 1] & 0xFF);

bool _isValidRoles(int roles) => roles != 0 && (roles & ~(kRoleSend | kRoleReceive)) == 0;

String _markerOfRid(String rid) {
  final bytes = tryDecodeNearbyBase64Url(rid);
  if (bytes == null || bytes.length != 16) {
    throw FormatException('Invalid nearby rid: $rid');
  }
  return '${bytes[14].toRadixString(16).padLeft(2, '0')}${bytes[15].toRadixString(16).padLeft(2, '0')}'.toUpperCase();
}

/// The fixed 20 byte rendezvous descriptor.
class NearbyDescriptor {
  final int version;
  final int roles;
  final int capabilities;

  /// 16 random bytes encoded as a 22 character unpadded Base64URL string.
  final String rid;

  const NearbyDescriptor({
    this.version = kNearbyProtocolVersion,
    required this.roles,
    required int capabilities,
    required this.rid,
  }) : capabilities = capabilities & kNearbyCapabilityMask;

  /// Creates a descriptor with a fresh random `rid`.
  factory NearbyDescriptor.random({
    required int roles,
    required int capabilities,
    Random? random,
  }) {
    return NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: roles,
      capabilities: capabilities,
      rid: newNearbyId(random),
    );
  }

  /// Decodes the 20 byte descriptor. Throws [FormatException] on any invalid input.
  factory NearbyDescriptor.decode(List<int> bytes) {
    if (bytes.length != kNearbyDescriptorLength) {
      throw const FormatException('Invalid nearby descriptor length');
    }
    final version = bytes[0] & 0xFF;
    if (version != kNearbyProtocolVersion) {
      throw FormatException('Unsupported nearby descriptor version: $version');
    }
    final rolesByte = bytes[1] & 0xFF;
    if (!_isValidRoles(rolesByte)) {
      throw FormatException('Invalid nearby descriptor roles: $rolesByte');
    }
    final capabilities = _readUint16BigEndian(bytes, 2) & kNearbyCapabilityMask;
    final rid = encodeNearbyBase64Url(bytes.sublist(4, 20));
    return NearbyDescriptor(
      version: version,
      roles: rolesByte,
      capabilities: capabilities,
      rid: rid,
    );
  }

  /// Attempts to decode a descriptor, returning `null` for corrupted input.
  static NearbyDescriptor? tryDecode(List<int> bytes) {
    try {
      return NearbyDescriptor.decode(bytes);
    } on FormatException {
      return null;
    }
  }

  /// Encodes the descriptor as 20 network byte order bytes.
  ///
  /// Reserved capability bits are written as zero.
  List<int> encode() {
    if (version != kNearbyProtocolVersion) {
      throw FormatException('Unsupported nearby descriptor version: $version');
    }
    if (!_isValidRoles(roles)) {
      throw FormatException('Invalid nearby descriptor roles: $roles');
    }
    final ridBytes = tryDecodeNearbyBase64Url(rid);
    if (ridBytes == null || ridBytes.length != 16) {
      throw FormatException('Invalid nearby rid: $rid');
    }
    final caps = capabilities & kNearbyCapabilityMask;
    return <int>[
      version,
      roles & 0xFF,
      (caps >> 8) & 0xFF,
      caps & 0xFF,
      ...ridBytes,
    ];
  }

  /// Last two bytes of `rid` as four uppercase hex characters.
  String get marker => _markerOfRid(rid);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': version,
    'roles': roles,
    'capabilities': capabilities,
    'rid': rid,
  };

  factory NearbyDescriptor.fromJson(Map<String, dynamic> json) {
    final version = json['version'];
    final roles = json['roles'];
    final capabilities = json['capabilities'];
    final rid = json['rid'];
    if (version is! int || roles is! int || capabilities is! int || rid is! String) {
      throw const FormatException('Invalid nearby descriptor JSON');
    }
    final ridBytes = tryDecodeNearbyBase64Url(rid);
    if (ridBytes == null || ridBytes.length != 16) {
      throw const FormatException('Invalid nearby descriptor rid');
    }
    if (version != kNearbyProtocolVersion || !_isValidRoles(roles)) {
      throw const FormatException('Invalid nearby descriptor fields');
    }
    return NearbyDescriptor(
      version: version,
      roles: roles,
      capabilities: capabilities & kNearbyCapabilityMask,
      rid: rid,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is NearbyDescriptor && other.version == version && other.roles == roles && other.capabilities == capabilities && other.rid == rid;
  }

  @override
  int get hashCode => Object.hash(version, roles, capabilities, rid);

  @override
  String toString() => 'NearbyDescriptor(version: $version, roles: $roles, capabilities: $capabilities, rid: $rid)';
}

/// One retained observation of one source handle.
class NearbyObservation {
  final NearbySource source;
  final String sourceHandle;
  final NearbyDescriptor descriptor;
  final String? displayName;
  final int? rssi;
  final int lastSeenMs;

  const NearbyObservation({
    required this.source,
    required this.sourceHandle,
    required this.descriptor,
    this.displayName,
    this.rssi,
    required this.lastSeenMs,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'source': source.wireName,
    'sourceHandle': sourceHandle,
    'descriptor': descriptor.toJson(),
    'displayName': displayName,
    'rssi': rssi,
    'lastSeenMs': lastSeenMs,
  };

  factory NearbyObservation.fromJson(Map<String, dynamic> json) {
    final descriptorJson = json['descriptor'];
    if (descriptorJson is! Map) {
      throw const FormatException('Invalid nearby observation descriptor');
    }
    return NearbyObservation(
      source: NearbySource.parse(json['source']),
      sourceHandle: json['sourceHandle'] as String,
      descriptor: NearbyDescriptor.fromJson(Map<String, dynamic>.from(descriptorJson)),
      displayName: json['displayName'] as String?,
      rssi: json['rssi'] as int?,
      lastSeenMs: json['lastSeenMs'] as int,
    );
  }
}

const Object _notProvided = Object();

/// A locally identified nearby candidate, merged from compatible observations.
class NearbyCandidate {
  final String candidateId;
  final String rid;
  final String? displayName;
  final int roles;
  final int capabilities;
  final String marker;
  final List<NearbyObservation> observations;
  final NearbySource? primarySource;

  /// Connection phase derived by the coordinator from the active attempt.
  final NearbyPhase phase;
  final NearbyFailure? failure;

  /// Set by the runtime when this candidate has a verified reachable LAN target.
  final bool lanReachable;

  /// Verified LAN endpoint of the latest reachable probe (additive, optional).
  final String? lanHost;
  final int? lanPort;
  final int? lanNetworkGeneration;

  const NearbyCandidate({
    required this.candidateId,
    required this.rid,
    required this.displayName,
    required this.roles,
    required this.capabilities,
    required this.marker,
    required this.observations,
    required this.primarySource,
    this.phase = NearbyPhase.discovered,
    this.failure,
    this.lanReachable = false,
    this.lanHost,
    this.lanPort,
    this.lanNetworkGeneration,
  });

  NearbyCandidate copyWith({
    String? candidateId,
    String? rid,
    Object? displayName = _notProvided,
    int? roles,
    int? capabilities,
    String? marker,
    List<NearbyObservation>? observations,
    Object? primarySource = _notProvided,
    NearbyPhase? phase,
    Object? failure = _notProvided,
    bool? lanReachable,
    Object? lanHost = _notProvided,
    Object? lanPort = _notProvided,
    Object? lanNetworkGeneration = _notProvided,
  }) {
    return NearbyCandidate(
      candidateId: candidateId ?? this.candidateId,
      rid: rid ?? this.rid,
      displayName: identical(displayName, _notProvided) ? this.displayName : displayName as String?,
      roles: roles ?? this.roles,
      capabilities: capabilities ?? this.capabilities,
      marker: marker ?? this.marker,
      observations: observations ?? this.observations,
      primarySource: identical(primarySource, _notProvided) ? this.primarySource : primarySource as NearbySource?,
      phase: phase ?? this.phase,
      failure: identical(failure, _notProvided) ? this.failure : failure as NearbyFailure?,
      lanReachable: lanReachable ?? this.lanReachable,
      lanHost: identical(lanHost, _notProvided) ? this.lanHost : lanHost as String?,
      lanPort: identical(lanPort, _notProvided) ? this.lanPort : lanPort as int?,
      lanNetworkGeneration: identical(lanNetworkGeneration, _notProvided) ? this.lanNetworkGeneration : lanNetworkGeneration as int?,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'candidateId': candidateId,
    'rid': rid,
    'displayName': displayName,
    'roles': roles,
    'capabilities': capabilities,
    'marker': marker,
    'observations': observations.map((observation) => observation.toJson()).toList(),
    'primarySource': primarySource?.wireName,
    'phase': phase.wireName,
    'failure': failure?.wireName,
    'lanReachable': lanReachable,
    'lanHost': lanHost,
    'lanPort': lanPort,
    'lanNetworkGeneration': lanNetworkGeneration,
  };

  factory NearbyCandidate.fromJson(Map<String, dynamic> json) {
    final observationsJson = json['observations'];
    return NearbyCandidate(
      candidateId: json['candidateId'] as String,
      rid: json['rid'] as String,
      displayName: json['displayName'] as String?,
      roles: json['roles'] as int,
      capabilities: json['capabilities'] as int,
      marker: json['marker'] as String,
      observations: observationsJson is List
          ? observationsJson.map((item) => NearbyObservation.fromJson(Map<String, dynamic>.from(item as Map))).toList(growable: false)
          : const <NearbyObservation>[],
      primarySource: NearbySource.tryParse(json['primarySource']),
      phase: NearbyPhase.tryParse(json['phase']),
      failure: NearbyFailure.tryParse(json['failure']),
      lanReachable: json['lanReachable'] as bool? ?? false,
      lanHost: json['lanHost'] as String?,
      lanPort: json['lanPort'] as int?,
      lanNetworkGeneration: json['lanNetworkGeneration'] as int?,
    );
  }
}

/// One local selection attempt. Immutable snapshot of coordinator state.
class NearbyAttempt {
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
  final NearbyPhase phase;
  final NearbyPath? path;
  final int pathEpoch;
  final String? pathHandle;

  /// Decimal string of the Rust u64 lease id.
  final String? leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;

  // Extensions beyond the frozen contract (additive only).
  final NearbyFailure? failure;

  /// Transfer direction of this device in the attempt: [kRoleSend] or [kRoleReceive].
  final int localRole;
  final List<NearbyPath> pathOrder;
  final List<NearbyPath> triedPaths;

  /// Role (kRoleSend / kRoleReceive) that hosts the temporary hotspot for the
  /// current [pathEpoch]. 0 means the legacy static derivation.
  final int hotspotHostRole;
  final Map<NearbyPath, NearbyFailure> pathFailures;
  /// Explainable skip reasons for paths rejected before any proposal was sent
  /// (for example `noServiceHandle` for Direct or `lanReachable` preemption).
  final Map<NearbyPath, String> pathSkipReasons;
  final bool bindingLocked;
  final bool targetCommitted;
  final String? controlTransportId;

  /// Verified LAN result bound to this attempt (never reused across attempts).
  final bool lanReachable;
  final String? lanHost;
  final int? lanPort;
  final int? lanNetworkGeneration;

  /// Release synchronization visibility for runtime/UI (additive).
  final bool waitingForRelease;
  final int? confirmDeadlineMs;
  final int? pathDeadlineMs;
  final int? releaseDeadlineMs;
  /// Deadline of the post-confirmation route/bind budget (150 s by default).
  final int? linkDeadlineMs;
  /// True once both sides confirmed; exposed for runtime route evaluation.
  final bool bothConfirmed;
  final bool localConfirmed;
  final bool remoteConfirmed;
  /// Sender is waiting for the runtime's final LAN probe before path choice.
  final bool awaitingRouteEvaluation;
  /// LAN failed with an explainable failure (kept instead of flattened).
  final NearbyFailure? lanFailure;
  final int? lanHttpStatus;
  /// Receiver completed the LAN control handoff and released its slot.
  final bool handoffCompleted;
  final bool terminal;

  const NearbyAttempt({
    required this.attemptId,
    required this.candidateId,
    required this.rid,
    required this.localRoles,
    required this.remoteRoles,
    required this.localCapabilities,
    required this.remoteCapabilities,
    required this.peerFingerprint,
    required this.peerVerified,
    required this.rememberedPeer,
    required this.phase,
    required this.path,
    required this.pathEpoch,
    required this.pathHandle,
    required this.leaseId,
    required this.remoteHost,
    required this.remotePort,
    required this.reversePort,
    required this.managedStreamId,
    this.failure,
    this.localRole = kRoleSend,
    this.pathOrder = const <NearbyPath>[],
    this.triedPaths = const <NearbyPath>[],
    this.hotspotHostRole = 0,
    this.pathFailures = const <NearbyPath, NearbyFailure>{},
    this.pathSkipReasons = const <NearbyPath, String>{},
    this.bindingLocked = false,
    this.targetCommitted = false,
    this.controlTransportId,
    this.lanReachable = false,
    this.lanHost,
    this.lanPort,
    this.lanNetworkGeneration,
    this.waitingForRelease = false,
    this.confirmDeadlineMs,
    this.pathDeadlineMs,
    this.releaseDeadlineMs,
    this.linkDeadlineMs,
    this.bothConfirmed = false,
    this.localConfirmed = false,
    this.remoteConfirmed = false,
    this.awaitingRouteEvaluation = false,
    this.lanFailure,
    this.lanHttpStatus,
    this.handoffCompleted = false,
    this.terminal = false,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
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
    'phase': phase.wireName,
    'path': path?.wireName,
    'pathEpoch': pathEpoch,
    'pathHandle': pathHandle,
    'leaseId': leaseId,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'reversePort': reversePort,
    'managedStreamId': managedStreamId,
    'failure': failure?.wireName,
    'localRole': localRole,
    'pathOrder': pathOrder.map((path) => path.wireName).toList(),
    'triedPaths': triedPaths.map((path) => path.wireName).toList(),
    'hotspotHostRole': hotspotHostRole,
    'pathFailures': <String, String>{
      for (final entry in pathFailures.entries) entry.key.wireName: entry.value.wireName,
    },
    'pathSkipReasons': <String, String>{
      for (final entry in pathSkipReasons.entries) entry.key.wireName: entry.value,
    },
    'bindingLocked': bindingLocked,
    'targetCommitted': targetCommitted,
    'controlTransportId': controlTransportId,
    'lanReachable': lanReachable,
    'lanHost': lanHost,
    'lanPort': lanPort,
    'lanNetworkGeneration': lanNetworkGeneration,
    'waitingForRelease': waitingForRelease,
    'confirmDeadlineMs': confirmDeadlineMs,
    'pathDeadlineMs': pathDeadlineMs,
    'releaseDeadlineMs': releaseDeadlineMs,
    'linkDeadlineMs': linkDeadlineMs,
    'bothConfirmed': bothConfirmed,
    'localConfirmed': localConfirmed,
    'remoteConfirmed': remoteConfirmed,
    'awaitingRouteEvaluation': awaitingRouteEvaluation,
    'lanFailure': lanFailure?.wireName,
    'lanHttpStatus': lanHttpStatus,
    'handoffCompleted': handoffCompleted,
    'terminal': terminal,
  };

  factory NearbyAttempt.fromJson(Map<String, dynamic> json) {
    final pathOrderJson = json['pathOrder'];
    final triedPathsJson = json['triedPaths'];
    final pathFailuresJson = json['pathFailures'];
    final pathSkipReasonsJson = json['pathSkipReasons'];
    final failures = <NearbyPath, NearbyFailure>{};
      if (pathFailuresJson is Map) {
      for (final entry in pathFailuresJson.entries) {
        final path = NearbyPath.tryParse(entry.key);
        final failure = NearbyFailure.tryParse(entry.value);
        if (path != null && failure != null) failures[path] = failure;
      }
    }
    final skipReasons = <NearbyPath, String>{};
    if (pathSkipReasonsJson is Map) {
      for (final entry in pathSkipReasonsJson.entries) {
        final path = NearbyPath.tryParse(entry.key);
        if (path != null && entry.value is String) skipReasons[path] = entry.value as String;
      }
    }
    return NearbyAttempt(
      attemptId: json['attemptId'] as String,
      candidateId: json['candidateId'] as String,
      rid: json['rid'] as String,
      localRoles: json['localRoles'] as int,
      remoteRoles: json['remoteRoles'] as int,
      localCapabilities: json['localCapabilities'] as int,
      remoteCapabilities: json['remoteCapabilities'] as int,
      peerFingerprint: json['peerFingerprint'] as String?,
      peerVerified: json['peerVerified'] as bool? ?? false,
      rememberedPeer: json['rememberedPeer'] as bool? ?? false,
      phase: NearbyPhase.tryParse(json['phase']),
      path: NearbyPath.tryParse(json['path']),
      pathEpoch: json['pathEpoch'] as int? ?? 0,
      pathHandle: json['pathHandle'] as String?,
      leaseId: json['leaseId'] as String?,
      remoteHost: json['remoteHost'] as String?,
      remotePort: json['remotePort'] as int?,
      reversePort: json['reversePort'] as int?,
      managedStreamId: json['managedStreamId'] as int?,
      failure: NearbyFailure.tryParse(json['failure']),
      localRole: json['localRole'] as int? ?? kRoleSend,
      pathOrder: pathOrderJson is List ? pathOrderJson.map(NearbyPath.parse).toList(growable: false) : const <NearbyPath>[],
      triedPaths: triedPathsJson is List ? triedPathsJson.map(NearbyPath.parse).toList(growable: false) : const <NearbyPath>[],
      hotspotHostRole: json['hotspotHostRole'] as int? ?? 0,
      pathFailures: failures,
      pathSkipReasons: skipReasons,
      bindingLocked: json['bindingLocked'] as bool? ?? false,
      targetCommitted: json['targetCommitted'] as bool? ?? false,
      controlTransportId: json['controlTransportId'] as String?,
      lanReachable: json['lanReachable'] as bool? ?? false,
      lanHost: json['lanHost'] as String?,
      lanPort: json['lanPort'] as int?,
      lanNetworkGeneration: json['lanNetworkGeneration'] as int?,
      waitingForRelease: json['waitingForRelease'] as bool? ?? false,
      confirmDeadlineMs: json['confirmDeadlineMs'] as int?,
      pathDeadlineMs: json['pathDeadlineMs'] as int?,
      releaseDeadlineMs: json['releaseDeadlineMs'] as int?,
      linkDeadlineMs: json['linkDeadlineMs'] as int?,
      bothConfirmed: json['bothConfirmed'] as bool? ?? false,
      localConfirmed: json['localConfirmed'] as bool? ?? false,
      remoteConfirmed: json['remoteConfirmed'] as bool? ?? false,
      awaitingRouteEvaluation: json['awaitingRouteEvaluation'] as bool? ?? false,
      lanFailure: NearbyFailure.tryParse(json['lanFailure']),
      lanHttpStatus: json['lanHttpStatus'] as int?,
      handoffCompleted: json['handoffCompleted'] as bool? ?? false,
      terminal: json['terminal'] as bool? ?? false,
    );
  }
}

/// The single committed session target of one attempt.
class NearbySessionTarget {
  final String attemptId;
  final String rid;
  final String peerFingerprint;
  final NearbyPath path;
  final int localRole;
  final String leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;
  final int? pathEpoch;
  final int? expiresAtMs;

  const NearbySessionTarget({
    required this.attemptId,
    required this.rid,
    required this.peerFingerprint,
    required this.path,
    required this.localRole,
    required this.leaseId,
    required this.remoteHost,
    required this.remotePort,
    required this.reversePort,
    required this.managedStreamId,
    this.pathEpoch,
    this.expiresAtMs,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'attemptId': attemptId,
    'rid': rid,
    'peerFingerprint': peerFingerprint,
    'path': path.wireName,
    'localRole': localRole,
    'leaseId': leaseId,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'reversePort': reversePort,
    'managedStreamId': managedStreamId,
    'pathEpoch': pathEpoch,
    'expiresAtMs': expiresAtMs,
  };

  factory NearbySessionTarget.fromJson(Map<String, dynamic> json) {
    return NearbySessionTarget(
      attemptId: json['attemptId'] as String,
      rid: json['rid'] as String,
      peerFingerprint: json['peerFingerprint'] as String,
      path: NearbyPath.parse(json['path']),
      localRole: json['localRole'] as int,
      leaseId: json['leaseId'] as String,
      remoteHost: json['remoteHost'] as String?,
      remotePort: json['remotePort'] as int?,
      reversePort: json['reversePort'] as int?,
      managedStreamId: json['managedStreamId'] as int?,
      pathEpoch: json['pathEpoch'] as int?,
      expiresAtMs: json['expiresAtMs'] as int?,
    );
  }
}

/// Immutable snapshot rendered by the UI and consumed by the runtime.
class NearbySnapshot {
  final int generation;
  final int? scanDeadlineMs;
  final int? advertiseDeadlineMs;
  final int nowMs;
  final bool advertising;
  final bool restrictedEntrance;
  final String? advertisingRid;
  final List<NearbyCandidate> candidates;
  final NearbyAttempt? attempt;
  final NearbySessionTarget? target;
  final NearbyFailure? lastFailure;

  /// Release state visibility: any pending local/peer release and whether the
  /// release deadline elapsed without native confirmation (F08/F13).
  final bool releasePending;
  final bool releaseUnconfirmed;
  final List<String> pendingReleaseHandles;

  const NearbySnapshot({
    this.generation = 0,
    this.scanDeadlineMs,
    this.advertiseDeadlineMs,
    this.nowMs = 0,
    this.advertising = false,
    this.restrictedEntrance = false,
    this.advertisingRid,
    this.candidates = const <NearbyCandidate>[],
    this.attempt,
    this.target,
    this.lastFailure,
    this.releasePending = false,
    this.releaseUnconfirmed = false,
    this.pendingReleaseHandles = const <String>[],
  });

  const NearbySnapshot.empty() : this();

  NearbySnapshot copyWith({
    int? generation,
    Object? scanDeadlineMs = _notProvided,
    Object? advertiseDeadlineMs = _notProvided,
    int? nowMs,
    bool? advertising,
    bool? restrictedEntrance,
    Object? advertisingRid = _notProvided,
    List<NearbyCandidate>? candidates,
    Object? attempt = _notProvided,
    Object? target = _notProvided,
    Object? lastFailure = _notProvided,
    bool? releasePending,
    bool? releaseUnconfirmed,
    List<String>? pendingReleaseHandles,
  }) {
    return NearbySnapshot(
      generation: generation ?? this.generation,
      scanDeadlineMs: identical(scanDeadlineMs, _notProvided) ? this.scanDeadlineMs : scanDeadlineMs as int?,
      advertiseDeadlineMs: identical(advertiseDeadlineMs, _notProvided) ? this.advertiseDeadlineMs : advertiseDeadlineMs as int?,
      nowMs: nowMs ?? this.nowMs,
      advertising: advertising ?? this.advertising,
      restrictedEntrance: restrictedEntrance ?? this.restrictedEntrance,
      advertisingRid: identical(advertisingRid, _notProvided) ? this.advertisingRid : advertisingRid as String?,
      candidates: candidates ?? this.candidates,
      attempt: identical(attempt, _notProvided) ? this.attempt : attempt as NearbyAttempt?,
      target: identical(target, _notProvided) ? this.target : target as NearbySessionTarget?,
      lastFailure: identical(lastFailure, _notProvided) ? this.lastFailure : lastFailure as NearbyFailure?,
      releasePending: releasePending ?? this.releasePending,
      releaseUnconfirmed: releaseUnconfirmed ?? this.releaseUnconfirmed,
      pendingReleaseHandles: pendingReleaseHandles ?? this.pendingReleaseHandles,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'generation': generation,
    'scanDeadlineMs': scanDeadlineMs,
    'advertiseDeadlineMs': advertiseDeadlineMs,
    'nowMs': nowMs,
    'advertising': advertising,
    'restrictedEntrance': restrictedEntrance,
    'advertisingRid': advertisingRid,
    'candidates': candidates.map((candidate) => candidate.toJson()).toList(),
    'attempt': attempt?.toJson(),
    'target': target?.toJson(),
    'lastFailure': lastFailure?.wireName,
    'releasePending': releasePending,
    'releaseUnconfirmed': releaseUnconfirmed,
    'pendingReleaseHandles': pendingReleaseHandles,
  };

  factory NearbySnapshot.fromJson(Map<String, dynamic> json) {
    final candidatesJson = json['candidates'];
    final attemptJson = json['attempt'];
    final targetJson = json['target'];
    return NearbySnapshot(
      generation: json['generation'] as int? ?? 0,
      scanDeadlineMs: json['scanDeadlineMs'] as int?,
      advertiseDeadlineMs: json['advertiseDeadlineMs'] as int?,
      nowMs: json['nowMs'] as int? ?? 0,
      advertising: json['advertising'] as bool? ?? false,
      restrictedEntrance: json['restrictedEntrance'] as bool? ?? false,
      advertisingRid: json['advertisingRid'] as String?,
      candidates: candidatesJson is List
          ? candidatesJson.map((item) => NearbyCandidate.fromJson(Map<String, dynamic>.from(item as Map))).toList(growable: false)
          : const <NearbyCandidate>[],
      attempt: attemptJson is Map ? NearbyAttempt.fromJson(Map<String, dynamic>.from(attemptJson)) : null,
      target: targetJson is Map ? NearbySessionTarget.fromJson(Map<String, dynamic>.from(targetJson)) : null,
      lastFailure: NearbyFailure.tryParse(json['lastFailure']),
      releasePending: json['releasePending'] as bool? ?? false,
      releaseUnconfirmed: json['releaseUnconfirmed'] as bool? ?? false,
      pendingReleaseHandles: (json['pendingReleaseHandles'] as List?)?.map((item) => item.toString()).toList(growable: false) ?? const <String>[],
    );
  }
}
