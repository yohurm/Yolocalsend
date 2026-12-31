import 'package:localsend_isolates/model/nearby/nearby_types.dart';

/// Side effects emitted by [NearbyCoordinator.apply].
///
/// The coordinator never performs I/O. It returns an ordered list of these
/// effects and the isolate runtime / native adapter executes them in order.
/// When more than one effect is returned in one call, the list order is the
/// required execution order (for example cancellation always starts with
/// [BeginCancelEffect], and path failover always releases the old path before
/// [OpenPathEffect] is emitted for the next one).
///
/// Complete list:
///
/// Discovery:
/// - [StartScanEffect] — start a scan window for a generation.
/// - [StopScanEffect] — stop the current (or old) scan window.
/// - [StartAdvertisingEffect] — publish the 20 byte descriptor for a window.
/// - [StopAdvertisingEffect] — revoke publication; rotate `rid` when requested.
///
/// Control / verification:
/// - [BeginEntranceRestrictionEffect] — freeze current LAN IPs and enable the
///   restricted entrance before any native action that can create/accept a
///   temporary network (direct control, advertising with temporary-network
///   capabilities, non-LAN path open).
/// - [EndEntranceRestrictionEffect] — lift the restriction once no attempt,
///   release wait or advertising requires it.
/// - [ConnectControlEffect] — open a control transport for a selected candidate.
/// - [SendControlEffect] — send one control message (`Confirm`, `Reject`,
///   `Propose`, `Accept`, `Unavailable`, `Ready`, `Grant`, `Abort`, `Released`).
/// - [RequestUserVerificationEffect] — show the certificate comparison UI.
/// - [RememberPeerEffect] / [ForgetRememberedPeerEffect] — update the trust store.
/// - [CloseControlEffect] — close the control connection of an attempt.
///
/// Paths / binding / session:
/// - [OpenPathEffect] — ask the native adapter to prepare/acquire a data path.
/// - [ReleasePathEffect] — release one local path handle / route lease.
/// - [BeginBindEffect] — send the one-time bind request on the locked path.
/// - [QueryBindResultEffect] — re-query the lost bind response once on the same path and lease.
/// - [CommitTargetEffect] — commit the single [NearbySessionTarget] of an attempt.
/// - [CancelTransferEffect] — cancel an already committed session inside its original lease.
/// - [AttemptHandedOffEffect] — receiver completed the LAN control handoff;
///   finish the nearby attempt and release its slot while retaining the v2
///   receive flow in the HTTP server.
/// - [AttemptCompletedEffect] — a committed session finished through the
///   ordinary v2 result (`SessionCompletedEvent`).
///
/// Lifecycle / arbitration:
/// - [BeginCancelEffect] — disable new tasks for an attempt before cleanup.
/// - [AttemptFailedEffect] — the attempt reached a terminal failure.
/// - [YieldToPeerEffect] — this attempt lost the simultaneous-selection tie-break;
///   carries the winning attempt id and the adopted receiver state so the
///   runtime takes over the winning connection (never just skip).
/// - [RejectIncomingAttemptEffect] — reject an incoming attempt because this device is busy.
/// - [CapabilitiesUpdatedEffect] — local capability set changed after permission revocation.
///
/// `NearbyEvent` and `NearbyEffect` are sealed; the runtime switches over them
/// exhaustively. See `lib/src/nearby/README.md` for the event/effect mapping
/// used by I1 (isolate runtime), T1 (transfer) and U1 (UI).
sealed class NearbyEffect {
  const NearbyEffect();
}

class BeginEntranceRestrictionEffect extends NearbyEffect {
  final String reason;

  const BeginEntranceRestrictionEffect({required this.reason});
}

class EndEntranceRestrictionEffect extends NearbyEffect {
  final String reason;

  const EndEntranceRestrictionEffect({required this.reason});
}

class StartScanEffect extends NearbyEffect {
  final int generation;
  final int deadlineMs;
  final int durationMs;
  final bool ble;
  final bool aware;
  final bool direct;
  final bool appleP2p;

  const StartScanEffect({
    required this.generation,
    required this.deadlineMs,
    required this.durationMs,
    required this.ble,
    required this.aware,
    required this.direct,
    required this.appleP2p,
  });
}

class StopScanEffect extends NearbyEffect {
  final int generation;
  final String reason;

  const StopScanEffect({required this.generation, required this.reason});
}

class StartAdvertisingEffect extends NearbyEffect {
  final NearbyDescriptor descriptor;
  final int roles;
  final int capabilities;
  final int durationMs;
  final int deadlineMs;

  const StartAdvertisingEffect({
    required this.descriptor,
    required this.roles,
    required this.capabilities,
    required this.durationMs,
    required this.deadlineMs,
  });

  String get rid => descriptor.rid;
}

class StopAdvertisingEffect extends NearbyEffect {
  final String? rid;
  final String reason;
  final bool rotateRid;

  const StopAdvertisingEffect({required this.rid, required this.reason, required this.rotateRid});
}

class ConnectControlEffect extends NearbyEffect {
  final String attemptId;
  final String candidateId;
  final List<NearbyControlTransport> transports;
  final Map<NearbySource, List<String>> sourceHandles;
  final int deadlineMs;

  const ConnectControlEffect({
    required this.attemptId,
    required this.candidateId,
    required this.transports,
    required this.sourceHandles,
    required this.deadlineMs,
  });
}

class SendControlEffect extends NearbyEffect {
  final String attemptId;
  final NearbyControlType type;
  final int pathEpoch;
  final NearbyPath? path;
  final NearbyFailure? failure;
  final String? ticket;
  final int? expiresInMs;
  final String? reason;
  /// Hotspot host role (kRoleSend / kRoleReceive) carried by Propose.
  final int? hotspotHostRole;

  const SendControlEffect({
    required this.attemptId,
    required this.type,
    this.pathEpoch = 0,
    this.path,
    this.failure,
    this.ticket,
    this.expiresInMs,
    this.reason,
    this.hotspotHostRole,
  });
}

class OpenPathEffect extends NearbyEffect {
  final String attemptId;
  final NearbyPath path;
  final int pathEpoch;
  final String pathHandle;
  final int localRole;
  final int deadlineMs;

  const OpenPathEffect({
    required this.attemptId,
    required this.path,
    required this.pathEpoch,
    required this.pathHandle,
    required this.localRole,
    required this.deadlineMs,
  });
}

class ReleasePathEffect extends NearbyEffect {
  final String? attemptId;
  final int? pathEpoch;
  final String? pathHandle;
  final String? leaseId;
  final String reason;

  const ReleasePathEffect({
    this.attemptId,
    this.pathEpoch,
    this.pathHandle,
    this.leaseId,
    required this.reason,
  });
}

class BeginBindEffect extends NearbyEffect {
  final String attemptId;
  final NearbyPath path;
  final int pathEpoch;
  final String pathHandle;
  final String? leaseId;
  final String? ticket;
  final int? expiresInMs;

  const BeginBindEffect({
    required this.attemptId,
    required this.path,
    required this.pathEpoch,
    required this.pathHandle,
    required this.leaseId,
    required this.ticket,
    required this.expiresInMs,
  });
}

class QueryBindResultEffect extends NearbyEffect {
  final String attemptId;
  final NearbyPath path;
  final int pathEpoch;
  final String? pathHandle;
  final String? leaseId;

  const QueryBindResultEffect({
    required this.attemptId,
    required this.path,
    required this.pathEpoch,
    required this.pathHandle,
    required this.leaseId,
  });
}

class CommitTargetEffect extends NearbyEffect {
  final NearbySessionTarget target;

  const CommitTargetEffect(this.target);
}

class BeginCancelEffect extends NearbyEffect {
  final String attemptId;
  final String reason;

  const BeginCancelEffect({required this.attemptId, required this.reason});
}

class CancelTransferEffect extends NearbyEffect {
  final String attemptId;
  final NearbySessionTarget? target;
  final String? leaseId;
  final String reason;

  const CancelTransferEffect({
    required this.attemptId,
    required this.target,
    required this.leaseId,
    required this.reason,
  });
}

class AttemptHandedOffEffect extends NearbyEffect {
  final String attemptId;
  final NearbyPath path;
  final NearbySessionTarget target;

  const AttemptHandedOffEffect({required this.attemptId, required this.path, required this.target});
}

class AttemptCompletedEffect extends NearbyEffect {
  final String attemptId;
  final NearbyPath? path;
  final int localRole;
  final String reason;
  final NearbySessionTarget? target;

  const AttemptCompletedEffect({
    required this.attemptId,
    required this.path,
    required this.localRole,
    required this.reason,
    required this.target,
  });
}

class CloseControlEffect extends NearbyEffect {
  final String attemptId;
  final String? transportId;

  const CloseControlEffect({required this.attemptId, this.transportId});
}

class RequestUserVerificationEffect extends NearbyEffect {
  final String attemptId;
  final String peerFingerprint;

  const RequestUserVerificationEffect({required this.attemptId, required this.peerFingerprint});
}

class RememberPeerEffect extends NearbyEffect {
  final String peerFingerprint;

  const RememberPeerEffect(this.peerFingerprint);
}

class ForgetRememberedPeerEffect extends NearbyEffect {
  final String peerFingerprint;

  const ForgetRememberedPeerEffect(this.peerFingerprint);
}

class AttemptFailedEffect extends NearbyEffect {
  final String attemptId;
  final NearbyFailure failure;

  const AttemptFailedEffect({required this.attemptId, required this.failure});
}

class YieldToPeerEffect extends NearbyEffect {
  final String attemptId;
  final String winningAttemptId;

  /// Adoption details for the winning incoming attempt (additive).
  final String? candidateId;
  final String? rid;
  final int? remoteRoles;
  final int? remoteCapabilities;
  final String? controlTransportId;
  final String? peerFingerprint;

  const YieldToPeerEffect({
    required this.attemptId,
    required this.winningAttemptId,
    this.candidateId,
    this.rid,
    this.remoteRoles,
    this.remoteCapabilities,
    this.controlTransportId,
    this.peerFingerprint,
  });
}

class RejectIncomingAttemptEffect extends NearbyEffect {
  final String remoteAttemptId;
  final NearbyFailure reason;

  const RejectIncomingAttemptEffect({required this.remoteAttemptId, required this.reason});
}

class CapabilitiesUpdatedEffect extends NearbyEffect {
  final int localRoles;
  final int localCapabilities;
  final List<NearbyPath> availablePaths;

  const CapabilitiesUpdatedEffect({
    required this.localRoles,
    required this.localCapabilities,
    required this.availablePaths,
  });
}
