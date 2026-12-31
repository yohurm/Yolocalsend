import 'package:localsend_isolates/model/nearby/nearby_types.dart';

/// Input events accepted by `NearbyCoordinator.apply(event, nowMs)`.
///
/// All events are plain immutable data. Timers are driven by the caller's
/// monotonic clock through [TickEvent] (or implicitly at the start of every
/// `apply` call); the coordinator never reads wall-clock time.
///
/// Complete list:
///
/// Discovery windows:
/// - [SearchRequestedEvent] — increment generation, open a 15 s scan window.
/// - [SearchStoppedEvent] — stop the current scan window without rotating generation.
/// - [AdvertisingRequestedEvent] — open a 120 s visibility window with a fresh `rid`.
/// - [AdvertisingStoppedEvent] — stop publishing and rotate `rid`.
/// - [ForegroundChangedEvent] — pause/resume scan and advertising, keep active sessions.
/// - [TickEvent] — evaluate all deadlines and observation expiry at `nowMs`.
///
/// Observations and permissions:
/// - [ObservationReceivedEvent] — decoded observation for a scan generation.
/// - [RawObservationReceivedEvent] — raw descriptor bytes; corrupted bytes are dropped.
/// - [ObservationLostEvent] — one source handle disappeared.
/// - [LanReachabilityEvent] — runtime reports verified LAN reachability and exact
///   endpoint (`host`/`port`/`networkGeneration`) for an attempt, candidate or
///   peer fingerprint (inbound attempts have an empty candidate id).
///   Failure classification (`failure`/`httpStatus`) is preserved on negative results.
/// - [ScanStartFailedEvent] — native scan start failed for a generation.
/// - [AdvertisingStartFailedEvent] — native advertising start failed.
/// - [EntranceRestrictionFailedEvent] — native entrance restriction could not
///   be established; active attempt/advertising requiring it are revoked.
/// - [LocalCapabilitiesChangedEvent] — runtime reports a new local capability set.
/// - [PermissionRevokedEvent] — one or more local capabilities were revoked.
///
/// Selection and control verification:
/// - [SelectCandidateEvent] — user selects a candidate; creates the unique attempt.
/// - [IncomingAttemptEvent] — peer-initiated attempt (this device is receiver).
/// - [ControlConnectedEvent] — control TLS handshake completed with peer certificate fingerprint.
/// - [PeerCapabilitiesUpdatedEvent] — peer's actual capabilities from `Hello`.
/// - [UserVerificationResultEvent] — local user accepted/rejected certificate comparison.
/// - [PeerConfirmedEvent] / [PeerRejectedEvent] — remote verification result.
/// - [TrustRevokedEvent] — local trust store forgot a fingerprint.
/// - [PeerAttemptObservedEvent] — concurrent/third-party attempt for tie-breaking.
///
/// Path negotiation (control messages):
/// - [PathProposedEvent] — sender proposed a path epoch.
/// - [PathAcceptedEvent] / [PathUnavailableEvent] — receiver answered a proposal.
/// - [LinkParametersReceivedEvent] — aware/hotspot link parameters arrived over control.
/// - [PathReadyEvent] — peer reports its local endpoint ready.
/// - [PathGrantedEvent] — receiver granted the one-time bind ticket.
/// - [PathAbortedEvent] — peer aborted the current path (pre-bind failover allowed).
/// - [ReleasedReceivedEvent] — peer reported path release.
/// - [PathSkippedEvent] — sender skipped a path before sending its Propose
///   (e.g. Direct `noServiceHandle`); the peer never saw a proposal.
/// - [RouteEvaluationReadyEvent] — runtime completed the final LAN resolution
///   and probe after both confirmations; the sender may now choose a path.
///
/// Local link, binding and lifecycle:
/// - [LinkReadyEvent] / [LinkFailedEvent] — native link callback for a path handle.
/// - [PathReleasedEvent] — native release receipt for a path handle.
/// - [SystemAuthorizationShownEvent] — system dialog shown; extends one path by 60 s.
/// - [BindStartedEvent] — bind request sent/received; locks the path permanently.
/// - [BindSucceededEvent] — bind accepted; commits the unique session target.
/// - [BindFailedEvent] / [BindResultLostEvent] / [BindQueryFailedEvent] — bind failure/retry-once.
/// - [PrepareStartedEvent] — `prepare-upload` sent; locks the path like binding.
/// - [SessionCompletedEvent] — committed session finished; releases local resources.
/// - [ControlDisconnectedEvent] — control connection dropped; local cleanup only.
/// - [CancelAttemptEvent] — user/app cancellation in any phase.
sealed class NearbyEvent {
  const NearbyEvent();
}

// ---------------------------------------------------------------------------
// Discovery windows
// ---------------------------------------------------------------------------

class SearchRequestedEvent extends NearbyEvent {
  /// Scan window length; defaults to `kNearbyScanWindowMs` (15 s).
  final int? durationMs;

  const SearchRequestedEvent({this.durationMs});
}

class SearchStoppedEvent extends NearbyEvent {
  const SearchStoppedEvent();
}

class AdvertisingRequestedEvent extends NearbyEvent {
  /// Visibility window length; defaults to `kNearbyAdvertiseWindowMs` (120 s).
  final int? durationMs;

  const AdvertisingRequestedEvent({this.durationMs});
}

class AdvertisingStoppedEvent extends NearbyEvent {
  const AdvertisingStoppedEvent();
}

class ForegroundChangedEvent extends NearbyEvent {
  final bool foreground;

  const ForegroundChangedEvent({required this.foreground});
}

class TickEvent extends NearbyEvent {
  const TickEvent();
}

// ---------------------------------------------------------------------------
// Observations, LAN flag and permissions
// ---------------------------------------------------------------------------

class ObservationReceivedEvent extends NearbyEvent {
  final int generation;
  final NearbySource source;
  final String sourceHandle;
  final NearbyDescriptor descriptor;
  final String? displayName;
  final int? rssi;

  const ObservationReceivedEvent({
    required this.generation,
    required this.source,
    required this.sourceHandle,
    required this.descriptor,
    this.displayName,
    this.rssi,
  });
}

class RawObservationReceivedEvent extends NearbyEvent {
  final int generation;
  final NearbySource source;
  final String sourceHandle;
  final List<int> descriptorBytes;
  final String? displayName;
  final int? rssi;

  const RawObservationReceivedEvent({
    required this.generation,
    required this.source,
    required this.sourceHandle,
    required this.descriptorBytes,
    this.displayName,
    this.rssi,
  });
}

class ObservationLostEvent extends NearbyEvent {
  final int generation;
  final NearbySource source;
  final String sourceHandle;

  const ObservationLostEvent({
    required this.generation,
    required this.source,
    required this.sourceHandle,
  });
}

class LanReachabilityEvent extends NearbyEvent {
  final String? candidateId;
  final String? attemptId;
  final String? peerFingerprint;
  final bool reachable;
  final String? host;
  final int? port;
  final int? networkGeneration;
  final NearbyFailure? failure;
  final int? httpStatus;

  const LanReachabilityEvent({
    this.candidateId,
    this.attemptId,
    this.peerFingerprint,
    required this.reachable,
    this.host,
    this.port,
    this.networkGeneration,
    this.failure,
    this.httpStatus,
  });
}

class PathSkippedEvent extends NearbyEvent {
  final String attemptId;
  final int pathEpoch;
  final NearbyPath path;
  final String reason;

  const PathSkippedEvent({
    required this.attemptId,
    required this.pathEpoch,
    required this.path,
    required this.reason,
  });
}

class RouteEvaluationReadyEvent extends NearbyEvent {
  final String attemptId;
  final int? networkGeneration;

  const RouteEvaluationReadyEvent({required this.attemptId, this.networkGeneration});
}

class ScanStartFailedEvent extends NearbyEvent {
  final int generation;
  final NearbyFailure failure;

  const ScanStartFailedEvent({required this.generation, required this.failure});
}

class AdvertisingStartFailedEvent extends NearbyEvent {
  final NearbyFailure failure;

  const AdvertisingStartFailedEvent({required this.failure});
}

class EntranceRestrictionFailedEvent extends NearbyEvent {
  final NearbyFailure failure;

  const EntranceRestrictionFailedEvent({required this.failure});
}

class LocalCapabilitiesChangedEvent extends NearbyEvent {
  final int localRoles;
  final int localCapabilities;
  final Set<NearbyPath>? availablePaths;

  const LocalCapabilitiesChangedEvent({
    required this.localRoles,
    required this.localCapabilities,
    this.availablePaths,
  });
}

class PermissionRevokedEvent extends NearbyEvent {
  /// Bitmask of lost descriptor capabilities.
  final int lostCapabilities;

  /// Native capability keys (`gattClient`, `awareData`, ...) mapped to bits.
  final List<String> capabilityNames;
  final NearbyFailure failure;

  const PermissionRevokedEvent({
    this.lostCapabilities = 0,
    this.capabilityNames = const <String>[],
    this.failure = NearbyFailure.permissionDenied,
  });
}

// ---------------------------------------------------------------------------
// Selection and control verification
// ---------------------------------------------------------------------------

class SelectCandidateEvent extends NearbyEvent {
  final String candidateId;

  const SelectCandidateEvent({required this.candidateId});
}

class IncomingAttemptEvent extends NearbyEvent {
  final String attemptId;
  final String rid;
  final int remoteRoles;
  final int remoteCapabilities;
  final String? controlTransportId;

  /// Optional authenticated TLS fingerprint of the inbound control session
  /// (additive; resolves simultaneous-selection arbitration without waiting
  /// for a separate [PeerAttemptObservedEvent]).
  final String? peerFingerprint;

  const IncomingAttemptEvent({
    required this.attemptId,
    required this.rid,
    required this.remoteRoles,
    required this.remoteCapabilities,
    this.controlTransportId,
    this.peerFingerprint,
  });
}

class ControlConnectedEvent extends NearbyEvent {
  final String? attemptId;
  final String peerFingerprint;
  final String? transportId;

  const ControlConnectedEvent({
    this.attemptId,
    required this.peerFingerprint,
    this.transportId,
  });
}

class PeerCapabilitiesUpdatedEvent extends NearbyEvent {
  final String? attemptId;
  final int? remoteRoles;
  final int remoteCapabilities;

  const PeerCapabilitiesUpdatedEvent({
    this.attemptId,
    this.remoteRoles,
    required this.remoteCapabilities,
  });
}

class UserVerificationResultEvent extends NearbyEvent {
  final String attemptId;
  final bool accepted;
  final bool remember;

  const UserVerificationResultEvent({
    required this.attemptId,
    required this.accepted,
    this.remember = false,
  });
}

class PeerConfirmedEvent extends NearbyEvent {
  final String? attemptId;

  const PeerConfirmedEvent({this.attemptId});
}

class PeerRejectedEvent extends NearbyEvent {
  final String? attemptId;
  final String? reason;

  const PeerRejectedEvent({this.attemptId, this.reason});
}

class TrustRevokedEvent extends NearbyEvent {
  final String fingerprint;

  const TrustRevokedEvent({required this.fingerprint});
}

class PeerAttemptObservedEvent extends NearbyEvent {
  final String peerAttemptId;
  final String peerFingerprint;

  /// True when the peer selected this device; false for a reported competing outgoing attempt.
  final bool initiatedByPeer;

  const PeerAttemptObservedEvent({
    required this.peerAttemptId,
    required this.peerFingerprint,
    this.initiatedByPeer = false,
  });
}

// ---------------------------------------------------------------------------
// Path negotiation (control messages from the peer)
// ---------------------------------------------------------------------------

class PathProposedEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final NearbyPath path;
  final int? hotspotHostRole;

  const PathProposedEvent({this.attemptId, required this.pathEpoch, required this.path, this.hotspotHostRole});
}

class PathAcceptedEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final NearbyPath path;

  const PathAcceptedEvent({this.attemptId, required this.pathEpoch, required this.path});
}

class PathUnavailableEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final NearbyPath path;
  final NearbyFailure failure;

  const PathUnavailableEvent({
    this.attemptId,
    required this.pathEpoch,
    required this.path,
    this.failure = NearbyFailure.unsupported,
  });
}

class LinkParametersReceivedEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final NearbyPath path;

  const LinkParametersReceivedEvent({this.attemptId, required this.pathEpoch, required this.path});
}

class PathReadyEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final NearbyPath path;
  final int? port;
  final int? reversePort;
  final String? address;
  final int? streamId;

  const PathReadyEvent({
    this.attemptId,
    required this.pathEpoch,
    required this.path,
    this.port,
    this.reversePort,
    this.address,
    this.streamId,
  });
}

class PathGrantedEvent extends NearbyEvent {
  final String? attemptId;
  final int pathEpoch;
  final String? ticket;
  final int? expiresInMs;

  const PathGrantedEvent({
    this.attemptId,
    required this.pathEpoch,
    this.ticket,
    this.expiresInMs,
  });
}

class PathAbortedEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;
  final NearbyPath? path;
  final NearbyFailure failure;

  const PathAbortedEvent({
    this.attemptId,
    this.pathEpoch,
    this.path,
    this.failure = NearbyFailure.linkFailed,
  });
}

class ReleasedReceivedEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;
  final String? reason;

  const ReleasedReceivedEvent({this.attemptId, this.pathEpoch, this.reason});
}

// ---------------------------------------------------------------------------
// Local link, binding and lifecycle
// ---------------------------------------------------------------------------

class LinkReadyEvent extends NearbyEvent {
  final String pathHandle;
  final NearbyPath? path;
  final int? pathEpoch;
  final String? attemptId;
  final String? leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;
  final int? expiresAtMs;

  const LinkReadyEvent({
    required this.pathHandle,
    this.path,
    this.pathEpoch,
    this.attemptId,
    this.leaseId,
    this.remoteHost,
    this.remotePort,
    this.reversePort,
    this.managedStreamId,
    this.expiresAtMs,
  });
}

class LinkFailedEvent extends NearbyEvent {
  final String? attemptId;
  final String? pathHandle;
  final NearbyPath? path;
  final int? pathEpoch;
  final NearbyFailure failure;

  const LinkFailedEvent({
    this.attemptId,
    this.pathHandle,
    this.path,
    this.pathEpoch,
    this.failure = NearbyFailure.linkFailed,
  });
}

class PathReleasedEvent extends NearbyEvent {
  final String pathHandle;
  final String? attemptId;
  final int? pathEpoch;
  final String? leaseId;
  final NearbyPath? path;

  const PathReleasedEvent({
    required this.pathHandle,
    this.attemptId,
    this.pathEpoch,
    this.leaseId,
    this.path,
  });
}

class SystemAuthorizationShownEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;

  const SystemAuthorizationShownEvent({this.attemptId, this.pathEpoch});
}

class BindStartedEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;

  const BindStartedEvent({this.attemptId, this.pathEpoch});
}

class BindSucceededEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;
  final String? leaseId;
  final String? remoteHost;
  final int? remotePort;
  final int? reversePort;
  final int? managedStreamId;
  final int? expiresAtMs;

  const BindSucceededEvent({
    this.attemptId,
    this.pathEpoch,
    this.leaseId,
    this.remoteHost,
    this.remotePort,
    this.reversePort,
    this.managedStreamId,
    this.expiresAtMs,
  });
}

class BindFailedEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;
  final NearbyFailure failure;
  final bool responseLost;

  const BindFailedEvent({
    this.attemptId,
    this.pathEpoch,
    this.failure = NearbyFailure.bindFailed,
    this.responseLost = false,
  });
}

class BindResultLostEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;

  const BindResultLostEvent({this.attemptId, this.pathEpoch});
}

class BindQueryFailedEvent extends NearbyEvent {
  final String? attemptId;
  final int? pathEpoch;
  final NearbyFailure failure;

  const BindQueryFailedEvent({
    this.attemptId,
    this.pathEpoch,
    this.failure = NearbyFailure.bindFailed,
  });
}

class PrepareStartedEvent extends NearbyEvent {
  final String? attemptId;

  const PrepareStartedEvent({this.attemptId});
}

class SessionCompletedEvent extends NearbyEvent {
  final String? attemptId;

  const SessionCompletedEvent({this.attemptId});
}

class ControlDisconnectedEvent extends NearbyEvent {
  final String? attemptId;
  final String? transportId;
  final NearbyFailure failure;

  const ControlDisconnectedEvent({
    this.attemptId,
    this.transportId,
    this.failure = NearbyFailure.networkUnavailable,
  });
}

class CancelAttemptEvent extends NearbyEvent {
  final String? attemptId;

  const CancelAttemptEvent({this.attemptId});
}
