import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';
import 'package:localsend_isolates/util/nearby_rust_bridge.dart';

class FakeNearbyDiscoveryPort implements NearbyDiscoveryPort {
  final NearbyCoordinatorHost host;
  final StreamController<NearbyHostUpdate> _updates = StreamController<NearbyHostUpdate>.broadcast(sync: true);
  StreamSubscription<NearbyHostUpdate>? _subscription;
  bool started = false;
  bool disposed = false;
  final List<NearbyEvent> appliedEvents = <NearbyEvent>[];

  FakeNearbyDiscoveryPort({NearbyCoordinatorHost? host})
    : host =
          host ??
          NearbyCoordinatorHost(
            localRoles: kRoleSend | kRoleReceive,
            localCapabilities: kNearbyCapabilityMask,
            availablePaths: const <NearbyPath>{
              NearbyPath.lan,
              NearbyPath.aware,
              NearbyPath.direct,
              NearbyPath.appleP2p,
              NearbyPath.hotspot,
            },
            autoTimer: false,
            random: Random(7),
          );

  @override
  Stream<NearbyHostUpdate> get updates => _updates.stream;

  @override
  Future<void> start() async {
    if (started) return;
    started = true;
    _subscription = host.updates.listen((update) {
      if (!_updates.isClosed) _updates.add(update);
    });
  }

  @override
  Future<void> configure(NearbyHostConfig config) async {
    host.configure(config);
  }

  @override
  Future<void> apply(NearbyEvent event) async {
    appliedEvents.add(event);
    host.apply(event);
  }

  @override
  Future<void> updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) async {
    host.updateTrust(
      rememberedFingerprints: rememberedFingerprints,
      rememberedFingerprintByCandidate: rememberedFingerprintByCandidate,
    );
  }

  @override
  Future<void> tick() async {
    host.tick();
  }

  @override
  Future<void> reset() async {
    host.reset();
  }

  @override
  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    await _subscription?.cancel();
    if (!_updates.isClosed) await _updates.close();
    host.dispose();
  }
}

class FakeNearbyRustBridge implements NearbyRustBridge {
  final StreamController<NearbyRustEvent> _events = StreamController<NearbyRustEvent>.broadcast(sync: true);
  final List<String> configuredHashes = <String>[];
  final List<NearbyLeaseRequest> leases = <NearbyLeaseRequest>[];
  final List<String> markedBound = <String>[];
  final List<String> closingLeases = <String>[];
  final List<String> releasedLeases = <String>[];
  final List<(String, int, String, int?, String?)> bindExpectations = <(String, int, String, int?, String?)>[];
  final List<Map<String, Object?>> grants = <Map<String, Object?>>[];
  final List<(String, String, String?, bool, int?)> controlCreates = <(String, String, String?, bool, int?)>[];
  final List<(String, List<int>)> controlFeeds = <(String, List<int>)>[];
  final List<(String, Map<String, dynamic>)> sentControl = <(String, Map<String, dynamic>)>[];
  final List<(String, int)> outboundWritten = <(String, int)>[];
  NearbyRustEvent? nextBoundSnapshot;
  int? nextRenewLeaseExpiry;
  final List<String> renewLeaseCalls = <String>[];
  int _nextControlSeq = 1;
  final List<String> controlCloses = <String>[];
  final List<Map<String, Object?>> directBinds = <Map<String, Object?>>[];
  final List<(String, String)> cancelSessions = <(String, String)>[];
  final List<(String, String)> attachedStreams = <(String, String)>[];
  final List<(String, List<int>)> managedWrites = <(String, List<int>)>[];
  final List<String> managedCloses = <String>[];
  final List<BigInt> entranceBegins = <BigInt>[];
  final List<BigInt> entranceEnds = <BigInt>[];
  final List<List<String>?> entranceExcludedIps = <List<String>?>[];
  int resetCount = 0;
  int invalidateCount = 0;
  int _nextControl = 1;
  int _nextLease = 1;
  String? lastControlId;
  String grantTicket = encodeNearbyBase64Url(List<int>.filled(32, 7));
  Object? nextIssueGrantError;
  String? nextGrantTicket;
  Object? nextEntranceBeginError;
  Object? nextEntranceEndError;
  bool entranceEndResult = true;
  Object? nextBindExpectError;
  Object? nextActivateLeaseError;
  final Set<String> failReleaseLeaseIds = <String>{};
  Object? lastReleaseLeaseError;
  final List<String> closeManagedStreamCalls = <String>[];
  NearbyBindResult nextBindResult = const NearbyBindResult(statusCode: 200, responseJson: '{"v":1}');
  Object? nextBindError;
  Object? nextConfigureError;

  @override
  Stream<NearbyRustEvent> listen() => _events.stream;

  bool emit(NearbyRustEvent event) {
    if (_events.isClosed) return false;
    _events.add(event);
    return true;
  }

  @override
  Future<void> configure({required String privateKey, required String cert, required String certificateHash}) async {
    final error = nextConfigureError;
    if (error != null) {
      nextConfigureError = null;
      throw error;
    }
    configuredHashes.add(certificateHash);
  }

  @override
  Future<void> reset() async {
    resetCount += 1;
  }

  @override
  Future<String> invalidateAll() async {
    invalidateCount += 1;
    return '${invalidateCount + 1}';
  }

  @override
  Future<BigInt> generation() async => BigInt.from(1);

  @override
  Future<BigInt> entranceBegin({List<String>? excludedIps}) async {
    entranceExcludedIps.add(excludedIps == null ? null : List<String>.of(excludedIps));
    final error = nextEntranceBeginError;
    if (error != null) {
      nextEntranceBeginError = null;
      throw error;
    }
    final generation = BigInt.from(entranceBegins.length + 1);
    entranceBegins.add(generation);
    return generation;
  }

  @override
  Future<bool> entranceEnd(BigInt generation) async {
    entranceEnds.add(generation);
    final error = nextEntranceEndError;
    if (error != null) {
      nextEntranceEndError = null;
      throw error;
    }
    return entranceEndResult;
  }

  @override
  Future<String> activateLease(NearbyLeaseRequest request) async {
    final error = nextActivateLeaseError;
    if (error != null) {
      nextActivateLeaseError = null;
      throw error;
    }
    leases.add(request);
    final id = '${_nextLease++}';
    return id;
  }

  @override
  Future<void> markBound(String leaseId) async {
    markedBound.add(leaseId);
  }

  @override
  Future<void> beginClosingLease(String leaseId) async {
    closingLeases.add(leaseId);
  }

  @override
  Future<void> releaseLease(String leaseId) async {
    if (failReleaseLeaseIds.contains(leaseId)) {
      lastReleaseLeaseError = StateError('releaseLease failed for $leaseId');
      throw lastReleaseLeaseError!;
    }
    releasedLeases.add(leaseId);
  }

  @override
  Future<void> bindExpect({
    required String attemptId,
    required int pathEpoch,
    required String peerFingerprint,
    int? senderPort,
    String? localAddr,
  }) async {
    final error = nextBindExpectError;
    if (error != null) {
      nextBindExpectError = null;
      throw error;
    }
    bindExpectations.add((attemptId, pathEpoch, peerFingerprint, senderPort, localAddr));
  }

  @override
  Future<String> issueGrant({
    required String attemptId,
    required int pathEpoch,
    required String receiverFingerprint,
    required String senderFingerprint,
  }) async {
    final error = nextIssueGrantError;
    if (error != null) {
      nextIssueGrantError = null;
      throw error;
    }
    grants.add(<String, Object?>{
      'attemptId': attemptId,
      'pathEpoch': pathEpoch,
      'receiverFingerprint': receiverFingerprint,
      'senderFingerprint': senderFingerprint,
    });
    return nextGrantTicket ?? grantTicket;
  }

  @override
  Future<String> controlCreate({
    required String role,
    required String kind,
    String? expectedFingerprint,
    required bool tlsClient,
    int? maxMessageSize,
  }) async {
    final controlId = 'c-${_nextControl++}';
    lastControlId = controlId;
    controlCreates.add((role, kind, expectedFingerprint, tlsClient, maxMessageSize));
    return controlId;
  }

  @override
  Future<void> controlFeed({required String controlId, required List<int> data}) async {
    controlFeeds.add((controlId, List<int>.of(data)));
  }

  @override
  Future<void> controlSend({required String controlId, required String messageJson}) async {
    final decoded = jsonDecode(messageJson);
    sentControl.add((controlId, Map<String, dynamic>.from(decoded as Map)));
  }

  @override
  Future<int> controlSendSeq({required String controlId, required String messageJson}) async {
    await controlSend(controlId: controlId, messageJson: messageJson);
    return _nextControlSeq++;
  }

  @override
  Future<void> controlOutboundWritten({required String controlId, required int seq}) async {
    outboundWritten.add((controlId, seq));
  }

  @override
  Future<NearbyRustEvent?> boundSnapshot() async => nextBoundSnapshot;

  @override
  Future<int?> renewLease(String leaseId) async {
    renewLeaseCalls.add(leaseId);
    return nextRenewLeaseExpiry;
  }

  @override
  Future<void> controlClose(String controlId) async {
    controlCloses.add(controlId);
  }

  @override
  Future<NearbyBindResult> directBind({
    required String leaseId,
    required String attemptId,
    required int pathEpoch,
    required String ticket,
    int? senderPort,
    int? reverseStreamId,
  }) async {
    directBinds.add(<String, Object?>{
      'leaseId': leaseId,
      'attemptId': attemptId,
      'pathEpoch': pathEpoch,
      'ticket': ticket,
      'senderPort': senderPort,
      'reverseStreamId': reverseStreamId,
    });
    if (nextBindError != null) {
      final error = nextBindError!;
      nextBindError = null;
      throw error;
    }
    return nextBindResult;
  }

  @override
  Future<void> directCancelSession({required String leaseId, required String sessionId}) async {
    cancelSessions.add((leaseId, sessionId));
  }

  @override
  Future<void> attachManagedStream({required String leaseId, required String streamId}) async {
    attachedStreams.add((leaseId, streamId));
  }

  @override
  Future<int> writeManagedStream({required String streamId, required List<int> data}) async {
    managedWrites.add((streamId, List<int>.of(data)));
    return data.length;
  }

  @override
  Future<void> closeManagedStream(String streamId) async {
    managedCloses.add(streamId);
    closeManagedStreamCalls.add(streamId);
  }
}
