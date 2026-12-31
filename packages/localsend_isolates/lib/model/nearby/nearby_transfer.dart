import 'package:localsend_isolates/model/nearby/nearby_types.dart';

/// Failure surfaced by the platform channel with a stable nearby category.
class NearbyNativeException implements Exception {
  final String method;
  final String code;
  final String? message;
  final NearbyFailure failure;
  final bool emittedLinkFailed;

  const NearbyNativeException({
    required this.method,
    required this.code,
    required this.failure,
    this.message,
    this.emittedLinkFailed = false,
  });

  @override
  String toString() => 'NearbyNativeException($method, $code, $failure)';
}

/// Target information needed by the upload isolate to stream files through a
/// committed nearby route lease instead of the LAN HTTP client.
class NearbyUploadTarget {
  final String leaseId;
  final String attemptId;
  final int pathEpoch;
  final String expectedFingerprint;
  final NearbyPath path;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;

  const NearbyUploadTarget({
    required this.leaseId,
    required this.attemptId,
    required this.pathEpoch,
    required this.expectedFingerprint,
    required this.path,
    this.remoteHost,
    this.remotePort,
    this.reversePort,
    this.managedStreamId,
  });

  factory NearbyUploadTarget.fromSessionTarget(NearbySessionTarget target) {
    return NearbyUploadTarget(
      leaseId: target.leaseId,
      attemptId: target.attemptId,
      pathEpoch: target.pathEpoch ?? 0,
      expectedFingerprint: target.peerFingerprint,
      path: target.path,
      remoteHost: target.remoteHost,
      remotePort: target.remotePort,
      reversePort: target.reversePort,
      managedStreamId: target.managedStreamId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'leaseId': leaseId,
    'attemptId': attemptId,
    'pathEpoch': pathEpoch,
    'expectedFingerprint': expectedFingerprint,
    'path': path.wireName,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'reversePort': reversePort,
    'managedStreamId': managedStreamId,
  };

  factory NearbyUploadTarget.fromJson(Map<String, dynamic> json) {
    return NearbyUploadTarget(
      leaseId: json['leaseId'] as String,
      attemptId: json['attemptId'] as String,
      pathEpoch: json['pathEpoch'] as int? ?? 0,
      expectedFingerprint: json['expectedFingerprint'] as String,
      path: NearbyPath.parse(json['path']),
      remoteHost: json['remoteHost'] as String?,
      remotePort: json['remotePort'] as int?,
      reversePort: json['reversePort'] as int?,
      managedStreamId: json['managedStreamId'] as int?,
    );
  }
}

/// One candidate LAN endpoint that may be probed with the pinned HTTPS info
/// request after the nearby control handshake revealed the peer fingerprint.
class NearbyLanEndpoint {
  final String host;
  final int port;

  const NearbyLanEndpoint({required this.host, required this.port});

  String get signature => '$host:$port';
}

/// Versioned view of the app device table for one verified fingerprint.
///
/// [version] increases whenever the device table or its HTTPS endpoints
/// change; it is part of the runtime's negative-probe cache key together with
/// the endpoint collection itself.
class NearbyLanEndpointSnapshot {
  final List<NearbyLanEndpoint> endpoints;
  final int version;

  const NearbyLanEndpointSnapshot({required this.endpoints, required this.version});

  String get signature {
    final parts = endpoints.map((endpoint) => endpoint.signature).toList()..sort();
    return '$version:${parts.join(',')}';
  }
}

/// Result of the optional detailed LAN probe (keeps failure classification).
class NearbyLanProbeResult {
  final bool reachable;
  final NearbyFailure? failure;
  final int? httpStatus;

  const NearbyLanProbeResult({required this.reachable, this.failure, this.httpStatus});
}

/// Diagnostics/events emitted by the parent-side nearby runtime to the app.
sealed class NearbyRuntimeEvent {
  const NearbyRuntimeEvent();
}

/// The coordinator snapshot changed. Every runtime event stream receives this
/// before the effects of the same update are executed.
class NearbySnapshotEvent extends NearbyRuntimeEvent {
  final NearbySnapshot snapshot;

  const NearbySnapshotEvent(this.snapshot);
}

/// The unique committed session target of an attempt is ready for transfer.
class NearbySessionTargetReadyEvent extends NearbyRuntimeEvent {
  final NearbySessionTarget target;

  const NearbySessionTargetReadyEvent(this.target);
}

/// The previously committed target is gone (cancelled/completed/reset).
class NearbySessionTargetClearedEvent extends NearbyRuntimeEvent {
  final String? attemptId;

  const NearbySessionTargetClearedEvent({this.attemptId});
}

/// The coordinator is waiting for the local user to compare certificates.
class NearbyVerificationRequestedEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final String peerFingerprint;

  const NearbyVerificationRequestedEvent({required this.attemptId, required this.peerFingerprint});
}

/// The active attempt failed. The snapshot carries the same failure.
class NearbyAttemptFailedEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final NearbyFailure failure;
  /// Cleanup problems are attached to the primary failure, never replace it.
  final List<String> cleanupErrors;

  const NearbyAttemptFailedEvent({required this.attemptId, required this.failure, this.cleanupErrors = const <String>[]});
}

/// Cancellation began for an attempt; transfer code should stop new work.
class NearbyAttemptCancellingEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final String reason;

  const NearbyAttemptCancellingEvent({required this.attemptId, required this.reason});
}

/// A committed nearby transfer must be cancelled inside its original lease.
/// T1 stops the upload/server session and can call
/// `IsolateNearbyDirectViaCancelAction` (or let the runtime send the cancel
/// when it knows the remote session id).
class NearbyCancelTransferEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final NearbySessionTarget? target;
  final String? leaseId;
  final String reason;

  const NearbyCancelTransferEvent({
    required this.attemptId,
    required this.target,
    required this.leaseId,
    required this.reason,
  });
}

/// The user explicitly chose to remember this fingerprint in the coordinator.
/// T1 persists it and later feeds the trust set via
/// `IsolateNearbyTrustUpdateAction`.
class NearbyRememberPeerEvent extends NearbyRuntimeEvent {
  final String peerFingerprint;

  const NearbyRememberPeerEvent(this.peerFingerprint);
}

/// The user removed trust for this fingerprint.
class NearbyForgetRememberedPeerEvent extends NearbyRuntimeEvent {
  final String peerFingerprint;

  const NearbyForgetRememberedPeerEvent(this.peerFingerprint);
}

/// Native capability/permission state changed.
class NearbyPlatformCapabilitiesEvent extends NearbyRuntimeEvent {
  final bool available;
  final int localRoles;
  final int localCapabilities;
  final List<NearbyPath> availablePaths;
  final NearbyFailure? failure;

  /// Per-capability unavailability reasons derived from the native capability
  /// map (`reasons`). Only capabilities that are currently `false` with a
  /// known reason are present.
  final Map<String, NearbyFailure> capabilityFailures;

  const NearbyPlatformCapabilitiesEvent({
    required this.available,
    required this.localRoles,
    required this.localCapabilities,
    required this.availablePaths,
    this.failure,
    this.capabilityFailures = const <String, NearbyFailure>{},
  });
}

/// Non-fatal nearby diagnostic. Contains no payload bytes, tickets, passwords
/// or fingerprint values.
class NearbyRuntimeErrorEvent extends NearbyRuntimeEvent {
  final String code;
  final String? message;

  const NearbyRuntimeErrorEvent({required this.code, this.message});
}

/// Receiver finished the LAN control handoff. The ordinary v2 server session
/// owns the actual receive flow from here; the nearby attempt slot is free.
class NearbyLanHandoffCompletedEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final NearbyPath path;
  final NearbySessionTarget? target;
  final bool handoff;

  const NearbyLanHandoffCompletedEvent({
    required this.attemptId,
    this.path = NearbyPath.lan,
    this.target,
    this.handoff = true,
  });
}

/// One nearby attempt finished cleanly (LAN handoff or v2 session completion).
class NearbyTransferCompletedEvent extends NearbyRuntimeEvent {
  final String attemptId;
  final NearbyPath? path;
  final int localRole;
  final String reason;
  final bool handoff;
  final NearbySessionTarget? target;

  const NearbyTransferCompletedEvent({
    required this.attemptId,
    required this.path,
    required this.localRole,
    required this.reason,
    required this.handoff,
    required this.target,
  });
}

/// Strongly typed events produced by the Rust nearby engine (`nearbyListen`).
/// The real bridge converts generated FRB events into these plain models so
/// the runtime can be tested without the Rust library.
sealed class NearbyRustEvent {
  const NearbyRustEvent();
}

class NearbyRustBoundEvent extends NearbyRustEvent {
  final String attemptId;
  final int pathEpoch;
  final String peerFingerprint;
  final String? remoteAddr;
  final int? senderPort;
  final int? reverseStreamId;
  final String leaseId;

  const NearbyRustBoundEvent({
    required this.attemptId,
    required this.pathEpoch,
    required this.peerFingerprint,
    required this.remoteAddr,
    required this.senderPort,
    required this.reverseStreamId,
    required this.leaseId,
  });
}

class NearbyRustControlOutboundEvent extends NearbyRustEvent {
  final String controlId;
  final List<int> data;
  /// Control message sequence this chunk belongs to (null for handshake/ticket/close bytes).
  final int? seq;
  /// True on the chunk that completes [seq] on the carrier.
  final bool last;

  const NearbyRustControlOutboundEvent({required this.controlId, required this.data, this.seq, this.last = false});
}

/// Carrier write confirmation: the native carrier finished writing the `last`
/// chunk of control message [seq].
class NearbyRustControlOutboundWrittenEvent extends NearbyRustEvent {
  final String controlId;
  final int seq;

  const NearbyRustControlOutboundWrittenEvent({required this.controlId, required this.seq});
}

class NearbyRustControlHandshakeEvent extends NearbyRustEvent {
  final String controlId;
  final String peerFingerprint;

  const NearbyRustControlHandshakeEvent({required this.controlId, required this.peerFingerprint});
}

class NearbyRustControlMessageEvent extends NearbyRustEvent {
  final String controlId;
  final String envelopeJson;

  const NearbyRustControlMessageEvent({required this.controlId, required this.envelopeJson});
}

class NearbyRustControlClosedEvent extends NearbyRustEvent {
  final String controlId;
  final String reason;

  const NearbyRustControlClosedEvent({required this.controlId, required this.reason});
}

class NearbyRustDirectUploadProgressEvent extends NearbyRustEvent {
  final int taskId;
  final double fraction;

  const NearbyRustDirectUploadProgressEvent({required this.taskId, required this.fraction});
}

class NearbyRustDirectUploadFinishedEvent extends NearbyRustEvent {
  final int taskId;

  const NearbyRustDirectUploadFinishedEvent({required this.taskId});
}

class NearbyRustDirectUploadFailedEvent extends NearbyRustEvent {
  final int taskId;
  final String error;

  const NearbyRustDirectUploadFailedEvent({required this.taskId, required this.error});
}

/// Events forwarded from the parent runtime to the upload isolate. They are
/// correlated with one Rust direct-upload call through `taskId` (the call id,
/// unique per file attempt).
sealed class NearbyUploadEngineEvent {
  const NearbyUploadEngineEvent();

  int get taskId;
}

class NearbyUploadProgressEvent extends NearbyUploadEngineEvent {
  @override
  final int taskId;
  final double fraction;

  const NearbyUploadProgressEvent({required this.taskId, required this.fraction});
}

class NearbyUploadFinishedEvent extends NearbyUploadEngineEvent {
  @override
  final int taskId;

  const NearbyUploadFinishedEvent({required this.taskId});
}

class NearbyUploadFailedEvent extends NearbyUploadEngineEvent {
  @override
  final int taskId;
  final String error;

  const NearbyUploadFailedEvent({required this.taskId, required this.error});
}
