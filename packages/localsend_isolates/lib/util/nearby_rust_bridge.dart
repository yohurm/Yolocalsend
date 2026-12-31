import 'dart:typed_data';

import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/rust/api/cancel.dart' as rust_cancel;
import 'package:localsend_isolates/rust/api/nearby.dart' as rust_nearby;

/// Request for [NearbyRustBridge.activateLease].
class NearbyLeaseRequest {
  final String kind;
  final String attemptId;
  final int pathEpoch;
  final String localRole;
  final String expectedFingerprint;
  final String? remoteHost;
  final int? remotePort;
  final String? remoteStreamId;
  final String? localHost;
  final int? localPort;
  final int? expiresAtMs;
  final String? networkRef;
  final List<String>? localAddresses;
  final String? interfaceName;

  const NearbyLeaseRequest({
    required this.kind,
    required this.attemptId,
    required this.pathEpoch,
    required this.localRole,
    required this.expectedFingerprint,
    this.remoteHost,
    this.remotePort,
    this.remoteStreamId,
    this.localHost,
    this.localPort,
    this.expiresAtMs,
    this.networkRef,
    this.localAddresses,
    this.interfaceName,
  });
}

class NearbyBindResult {
  final int statusCode;
  final String? responseJson;

  const NearbyBindResult({required this.statusCode, this.responseJson});
}

class NearbyRustBridgeException implements Exception {
  final String code;

  const NearbyRustBridgeException(this.code);

  @override
  String toString() => 'NearbyRustBridgeException($code)';
}

/// Injectable boundary around the generated FRB nearby API.
abstract class NearbyRustBridge {
  Stream<NearbyRustEvent> listen();

  Future<void> configure({required String privateKey, required String cert, required String certificateHash});

  Future<void> reset();

  Future<String> invalidateAll();

  Future<BigInt> generation();

  Future<BigInt> entranceBegin({List<String>? excludedIps});

  Future<bool> entranceEnd(BigInt generation);

  Future<String> activateLease(NearbyLeaseRequest request);

  Future<void> markBound(String leaseId);

  Future<void> beginClosingLease(String leaseId);

  Future<void> releaseLease(String leaseId);

  Future<void> bindExpect({
    required String attemptId,
    required int pathEpoch,
    required String peerFingerprint,
    int? senderPort,
    String? localAddr,
  });

  Future<String> issueGrant({
    required String attemptId,
    required int pathEpoch,
    required String receiverFingerprint,
    required String senderFingerprint,
  });

  Future<String> controlCreate({
    required String role,
    required String kind,
    String? expectedFingerprint,
    required bool tlsClient,
    int? maxMessageSize,
  });

  Future<void> controlFeed({required String controlId, required List<int> data});

  Future<void> controlSend({required String controlId, required String messageJson});

  /// Sends one control message and returns the protocol sequence number bound
  /// to its outbound chunks.
  Future<int> controlSendSeq({required String controlId, required String messageJson});

  /// Confirms the native carrier finished writing the last chunk of `seq`.
  Future<void> controlOutboundWritten({required String controlId, required int seq});

  /// Returns the currently bound temporary link, or null.
  Future<NearbyRustEvent?> boundSnapshot();

  /// Renews the lease and returns its new expiry (Unix ms), or null when not active.
  Future<int?> renewLease(String leaseId);

  Future<void> controlClose(String controlId);

  Future<NearbyBindResult> directBind({
    required String leaseId,
    required String attemptId,
    required int pathEpoch,
    required String ticket,
    int? senderPort,
    int? reverseStreamId,
  });

  Future<void> directCancelSession({required String leaseId, required String sessionId});

  Future<void> attachManagedStream({required String leaseId, required String streamId});

  Future<int> writeManagedStream({required String streamId, required List<int> data});

  Future<void> closeManagedStream(String streamId);
}

/// Real bridge backed by the generated `rust/api/nearby.dart` functions.
class RustNearbyBridge implements NearbyRustBridge {
  const RustNearbyBridge();

  Never _throw(Object error) {
    if (error is NearbyRustBridgeException) throw error;
    throw NearbyRustBridgeException(error.toString());
  }

  Future<T> _guard<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (error) {
      _throw(error);
    }
  }

  NearbyRustEvent _mapEngineEvent(rust_nearby.NearbyEngineEvent event) {
    return switch (event) {
      rust_nearby.NearbyEngineEvent_Bound(
        :final attemptId,
        :final pathEpoch,
        :final peerFingerprint,
        :final remoteAddr,
        :final senderPort,
        :final reverseStreamId,
        :final leaseId,
      ) =>
        NearbyRustBoundEvent(
          attemptId: attemptId,
          pathEpoch: pathEpoch,
          peerFingerprint: peerFingerprint,
          remoteAddr: remoteAddr,
          senderPort: senderPort,
          reverseStreamId: reverseStreamId?.toInt(),
          leaseId: leaseId,
        ),
      rust_nearby.NearbyEngineEvent_ControlOutbound(:final controlId, :final data, :final seq, :final last) =>
        NearbyRustControlOutboundEvent(
        controlId: controlId,
        data: Uint8List.fromList(data),
        seq: seq,
        last: last,
      ),
      rust_nearby.NearbyEngineEvent_ControlOutboundWritten(:final controlId, :final seq) =>
        NearbyRustControlOutboundWrittenEvent(controlId: controlId, seq: seq),
      rust_nearby.NearbyEngineEvent_ControlHandshake(:final controlId, :final peerFingerprint) => NearbyRustControlHandshakeEvent(
        controlId: controlId,
        peerFingerprint: peerFingerprint,
      ),
      rust_nearby.NearbyEngineEvent_ControlMessage(:final controlId, :final envelopeJson) => NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: envelopeJson,
      ),
      rust_nearby.NearbyEngineEvent_ControlClosed(:final controlId, :final reason) => NearbyRustControlClosedEvent(
        controlId: controlId,
        reason: reason,
      ),
      rust_nearby.NearbyEngineEvent_DirectUploadProgress(:final taskId, :final fraction) => NearbyRustDirectUploadProgressEvent(
        taskId: taskId,
        fraction: fraction,
      ),
      rust_nearby.NearbyEngineEvent_DirectUploadFinished(:final taskId) => NearbyRustDirectUploadFinishedEvent(taskId: taskId),
      rust_nearby.NearbyEngineEvent_DirectUploadFailed(:final taskId, :final error) => NearbyRustDirectUploadFailedEvent(
        taskId: taskId,
        error: error,
      ),
    };
  }

  @override
  Stream<NearbyRustEvent> listen() => rust_nearby.nearbyListen().map(_mapEngineEvent);

  @override
  Future<void> configure({required String privateKey, required String cert, required String certificateHash}) {
    return _guard(() => rust_nearby.nearbyConfigure(privateKey: privateKey, cert: cert, certificateHash: certificateHash));
  }

  @override
  Future<void> reset() => _guard(rust_nearby.nearbyReset);

  @override
  Future<String> invalidateAll() => _guard(rust_nearby.nearbyInvalidateAll);

  @override
  Future<BigInt> generation() => _guard(() => Future<BigInt>.value(rust_nearby.nearbyGeneration()));

  @override
  Future<BigInt> entranceBegin({List<String>? excludedIps}) {
    return _guard(() => rust_nearby.nearbyEntranceBegin(excludedIps: excludedIps));
  }

  @override
  Future<bool> entranceEnd(BigInt generation) => _guard(() => rust_nearby.nearbyEntranceEnd(generation: generation));

  @override
  Future<String> activateLease(NearbyLeaseRequest request) async {
    final remote = request.remoteStreamId != null
        ? rust_nearby.NearbyEndpointSpec.managed(streamId: request.remoteStreamId!)
        : rust_nearby.NearbyEndpointSpec.tcp(host: request.remoteHost!, port: request.remotePort!);
    final localHost = request.localHost;
    final localPort = request.localPort;
    final local = localHost != null && localHost.isNotEmpty && localPort != null && localPort >= 0
        ? rust_nearby.NearbyEndpointSpec.tcp(host: localHost, port: localPort)
        : null;
    final spec = rust_nearby.NearbyLeaseSpec(
      kind: request.kind,
      attemptId: request.attemptId,
      pathEpoch: request.pathEpoch,
      localRole: request.localRole,
      expectedFingerprint: request.expectedFingerprint,
      remote: remote,
      local: local,
      expiresAtMs: request.expiresAtMs,
      networkRef: request.networkRef,
      localAddresses: request.localAddresses,
      interfaceName: request.interfaceName,
    );
    return _guard(() => rust_nearby.nearbyActivateLease(spec: spec));
  }

  @override
  Future<void> markBound(String leaseId) => _guard(() => rust_nearby.nearbyMarkBound(leaseId: leaseId));

  @override
  Future<void> beginClosingLease(String leaseId) => _guard(() => rust_nearby.nearbyBeginClosingLease(leaseId: leaseId));

  @override
  Future<void> releaseLease(String leaseId) => _guard(() => rust_nearby.nearbyReleaseLease(leaseId: leaseId));

  @override
  Future<void> bindExpect({
    required String attemptId,
    required int pathEpoch,
    required String peerFingerprint,
    int? senderPort,
    String? localAddr,
  }) {
    return _guard(
      () => rust_nearby.nearbyBindExpect(
        attemptId: attemptId,
        pathEpoch: pathEpoch,
        peerFp: peerFingerprint,
        senderPort: senderPort,
        localAddr: localAddr,
      ),
    );
  }

  @override
  Future<String> issueGrant({
    required String attemptId,
    required int pathEpoch,
    required String receiverFingerprint,
    required String senderFingerprint,
  }) {
    return _guard(
      () => rust_nearby.nearbyIssueGrant(
        attemptId: attemptId,
        pathEpoch: pathEpoch,
        receiverFp: receiverFingerprint,
        senderFp: senderFingerprint,
      ),
    );
  }

  @override
  Future<String> controlCreate({
    required String role,
    required String kind,
    String? expectedFingerprint,
    required bool tlsClient,
    int? maxMessageSize,
  }) {
    return _guard(
      () => rust_nearby.nearbyControlCreate(
        role: role,
        kind: kind,
        expectedFingerprint: expectedFingerprint,
        tlsClient: tlsClient,
        maxMessageSize: maxMessageSize,
      ),
    );
  }

  @override
  Future<void> controlFeed({required String controlId, required List<int> data}) {
    return _guard(() => rust_nearby.nearbyControlFeed(controlId: controlId, data: data));
  }

  @override
  Future<void> controlSend({required String controlId, required String messageJson}) {
    return _guard(() => rust_nearby.nearbyControlSend(controlId: controlId, messageJson: messageJson));
  }

  @override
  Future<int> controlSendSeq({required String controlId, required String messageJson}) {
    return _guard(() => rust_nearby.nearbyControlSendSeq(controlId: controlId, messageJson: messageJson));
  }

  @override
  Future<void> controlOutboundWritten({required String controlId, required int seq}) {
    return _guard(() => rust_nearby.nearbyControlOutboundWritten(controlId: controlId, seq: seq));
  }

  @override
  Future<NearbyRustEvent?> boundSnapshot() async {
    return _guard(() async {
      final event = await rust_nearby.nearbyBoundSnapshot();
      return event == null ? null : _mapEngineEvent(event);
    });
  }

  @override
  Future<int?> renewLease(String leaseId) async {
    return _guard(() async {
      final expiry = await rust_nearby.nearbyRenewLease(leaseId: leaseId);
      return expiry?.toInt();
    });
  }

  @override
  Future<void> controlClose(String controlId) => _guard(() => rust_nearby.nearbyControlClose(controlId: controlId));

  @override
  Future<NearbyBindResult> directBind({
    required String leaseId,
    required String attemptId,
    required int pathEpoch,
    required String ticket,
    int? senderPort,
    int? reverseStreamId,
  }) async {
    return _guard(() async {
      final result = await rust_nearby.nearbyDirectBind(
        leaseId: leaseId,
        attemptId: attemptId,
        pathEpoch: pathEpoch,
        ticket: ticket,
        senderPort: senderPort,
        reverseStreamId: reverseStreamId == null ? null : BigInt.from(reverseStreamId),
        cancelToken: rust_cancel.createCancellationToken(),
      );
      return NearbyBindResult(statusCode: result.statusCode, responseJson: result.responseJson);
    });
  }

  @override
  Future<void> directCancelSession({required String leaseId, required String sessionId}) {
    return _guard(() => rust_nearby.nearbyDirectCancelSession(leaseId: leaseId, sessionId: sessionId));
  }

  @override
  Future<void> attachManagedStream({required String leaseId, required String streamId}) {
    return _guard(() => rust_nearby.nearbyManagedStreamAttach(leaseId: leaseId, streamId: streamId));
  }

  @override
  Future<int> writeManagedStream({required String streamId, required List<int> data}) {
    return _guard(() => rust_nearby.nearbyWriteManagedStream(streamId: streamId, data: data));
  }

  @override
  Future<void> closeManagedStream(String streamId) {
    return _guard(() => rust_nearby.nearbyCloseManagedStream(streamId: streamId));
  }
}
