import 'dart:convert';
import 'dart:math';

import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

/// Pure Dart nearby discovery, verification and path coordinator.
///
/// The coordinator is a deterministic state machine. It holds candidates,
/// the single current attempt, the single committed session target and all
/// timing windows. It performs no I/O: every state transition returns an
/// ordered list of [NearbyEffect]s to execute. Time is supplied by the caller
/// in milliseconds (monotonic clock); random identifiers come from [random]
/// (defaults to [Random.secure]).
///
/// Invariants enforced on every input:
/// - `search generation` increments on [SearchRequestedEvent]; observations
///   and losses from older generations are ignored.
/// - At most one attempt is active. Each selection gets a random 16 byte
///   `attemptId`; path epochs start at zero and increase by one per path.
/// - At most one transient path is being opened/released per attempt: the next
///   path is not proposed until the previous path is released (or was never
///   opened).
/// - Each path is tried at most once per attempt.
/// - Once binding/prepare started, the path is locked; path failure terminates
///   the attempt and never fails over.
/// - Each attempt emits at most one [CommitTargetEffect] (at most one
///   `startSession`).
/// - Before both sides verified, path negotiation messages are ignored and no
///   path parameters, manifest, ticket or PIN are emitted.
/// - Simultaneous selection by the same verified peer pair keeps the smaller
///   unsigned attemptId bytes; the loser yields without releasing winner
///   resources. Unrelated third-party attempts are rejected as busy.
class NearbyCoordinator {
  NearbyCoordinator({
    required int localRoles,
    required int localCapabilities,
    required Set<NearbyPath> availablePaths,
    Random? random,
    bool Function(String fingerprint)? isRememberedFingerprint,
    String? Function(String candidateId)? rememberedFingerprintFor,
    Set<String> rememberedFingerprints = const <String>{},
    bool allowBackgroundAdvertising = false,
    int scanWindowMs = kNearbyScanWindowMs,
    int advertisingWindowMs = kNearbyAdvertiseWindowMs,
    int releaseTimeoutMs = kNearbyReleaseTimeoutMs,
    int attemptTimeoutMs = kNearbyAttemptTimeoutMs,
    this.deferRouteEvaluation = false,
  }) : _localRoles = localRoles,
       _localCapabilities = localCapabilities & kNearbyCapabilityMask,
       _availablePaths = Set<NearbyPath>.of(availablePaths),
       _random = random ?? Random.secure(),
       _isRememberedFingerprint = isRememberedFingerprint,
       _rememberedFingerprintFor = rememberedFingerprintFor,
       _rememberedFps = Set<String>.of(rememberedFingerprints),
       _allowBackgroundAdvertising = allowBackgroundAdvertising,
       _defaultScanWindowMs = scanWindowMs,
       _defaultAdvertisingWindowMs = advertisingWindowMs,
       _releaseTimeoutMs = releaseTimeoutMs > 0 ? releaseTimeoutMs : kNearbyReleaseTimeoutMs,
       _attemptTimeoutMs = attemptTimeoutMs > 0 ? attemptTimeoutMs : kNearbyAttemptTimeoutMs {
    if (localRoles == 0 || (localRoles & ~(kRoleSend | kRoleReceive)) != 0) {
      throw ArgumentError.value(localRoles, 'localRoles', 'must be a non-zero combination of kRoleSend/kRoleReceive');
    }
  }

  int _localRoles;
  int _localCapabilities;
  final Set<NearbyPath> _availablePaths;
  final Random _random;
  final bool Function(String fingerprint)? _isRememberedFingerprint;
  final String? Function(String candidateId)? _rememberedFingerprintFor;
  final Set<String> _rememberedFps;
  final bool _allowBackgroundAdvertising;
  final int _defaultScanWindowMs;
  final int _defaultAdvertisingWindowMs;
  final int _releaseTimeoutMs;
  final int _attemptTimeoutMs;

  /// Runtime mode: after both confirmations the sender waits for the runtime's
  /// final LAN resolution/probe ([RouteEvaluationReadyEvent]) before choosing
  /// a path. Pure coordinator tests keep the synchronous default.
  bool deferRouteEvaluation;

  int _nowMs = 0;
  int _generation = 0;
  bool _foreground = true;
  bool _scanning = false;
  bool _scanPaused = false;
  int? _scanDeadlineMs;

  bool _advertising = false;
  bool _advertisingPaused = false;
  int? _advertiseDeadlineMs;
  String? _advertisingRid;
  NearbyDescriptor? _advertisingDescriptor;

  final Map<String, _ObservationRecord> _observations = <String, _ObservationRecord>{};
  final Map<String, String> _candidateIdsByGroupKey = <String, String>{};
  final Map<String, _LanResult> _candidateLanResults = <String, _LanResult>{};
  final Set<String> _issuedCandidateIds = <String>{};
  bool _entranceRestricted = false;
  final Map<String, _PendingReleaseRecord> _pendingReleases = <String, _PendingReleaseRecord>{};
  final Map<String, bool> _peerReleasedReceipts = <String, bool>{};
  final Set<String> _staleReleaseAcks = <String>{};
  final List<_PendingIncomingAttempt> _pendingIncomingAttempts = <_PendingIncomingAttempt>[];

  _AttemptWork? _activeAttempt;
  _AttemptWork? _lastTerminalAttempt;
  NearbySessionTarget? _target;
  NearbyFailure? _lastFailure;

  final Set<String> _issuedAttemptIds = <String>{};
  final Set<String> _resolvedPeerAttempts = <String>{};
  final List<_PendingPeerAttempt> _pendingPeerAttempts = <_PendingPeerAttempt>[];

  /// Current immutable snapshot. The returned model is a fresh copy.
  NearbySnapshot get snapshot {
    return NearbySnapshot(
      generation: _generation,
      scanDeadlineMs: _scanDeadlineMs,
      advertiseDeadlineMs: _advertiseDeadlineMs,
      nowMs: _nowMs,
      advertising: _advertising,
      restrictedEntrance: _restrictedEntrance,
      advertisingRid: _advertising ? _advertisingRid : null,
      candidates: _buildCandidates(),
      attempt: (_activeAttempt ?? _lastTerminalAttempt)?.toModel(),
      target: _target,
      lastFailure: _lastFailure,
      releasePending: _pendingReleases.isNotEmpty,
      releaseUnconfirmed: _pendingReleases.values.any((record) => record.unconfirmed),
      pendingReleaseHandles: _pendingReleaseHandles,
    );
  }

  bool get _restrictedEntrance => _entranceRestricted || _pendingReleases.isNotEmpty;

  /// True while an attempt is still running (terminal [_lastTerminalAttempt]
  /// does not count).
  bool get hasActiveAttempt {
    final attempt = _activeAttempt;
    return attempt != null && !attempt.terminal && !attempt.cancelling;
  }

  /// True while any coordinator-owned timer/deadline still needs polling.
  bool get hasActiveDeadlines {
    if (_scanDeadlineMs != null || _advertiseDeadlineMs != null) return true;
    if (_observations.isNotEmpty) return true;
    if (_pendingReleases.isNotEmpty) return true;
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return false;
    return attempt.controlDeadlineMs != null ||
        attempt.confirmDeadlineMs != null ||
        attempt.grantDeadlineMs != null ||
        attempt.bindDeadlineMs != null ||
        attempt.pathDeadlineMs != null ||
        attempt.awaitProposeDeadlineMs != null ||
        attempt.attemptDeadlineMs != null ||
        attempt.awaitingRouteEvaluation ||
        attempt.releaseDeadlineMs != null ||
        attempt.waitingForRelease;
  }

  List<String> get _pendingReleaseHandles {
    final handles =
        _pendingReleases.values.map((record) => record.pathHandle).whereType<String>().where((handle) => handle.isNotEmpty).toSet().toList()..sort();
    return List<String>.unmodifiable(handles);
  }

  /// Applies [event] at monotonic [nowMs] and returns effects in execution order.
  ///
  /// Deadlines that are due at [nowMs] are processed before the event itself.
  List<NearbyEffect> apply(NearbyEvent event, int nowMs) {
    _nowMs = nowMs;
    final effects = <NearbyEffect>[];
    _processDeadlines(nowMs, effects);

    switch (event) {
      case SearchRequestedEvent():
        _onSearchRequested(event, effects, nowMs);
      case SearchStoppedEvent():
        _onSearchStopped(effects);
      case AdvertisingRequestedEvent():
        _onAdvertisingRequested(event, effects, nowMs);
      case AdvertisingStoppedEvent():
        _onAdvertisingStopped(effects);
      case ForegroundChangedEvent():
        _onForegroundChanged(event, effects, nowMs);
      case TickEvent():
        break;
      case ObservationReceivedEvent():
        _onObservation(effects, nowMs, event.generation, event.source, event.sourceHandle, event.descriptor, event.displayName, event.rssi);
      case RawObservationReceivedEvent():
        final descriptor = NearbyDescriptor.tryDecode(event.descriptorBytes);
        if (descriptor != null) {
          _onObservation(effects, nowMs, event.generation, event.source, event.sourceHandle, descriptor, event.displayName, event.rssi);
        }
      case ObservationLostEvent():
        _onObservationLost(event);
      case LanReachabilityEvent():
        _onLanReachability(event, effects, nowMs);
      case ScanStartFailedEvent():
        _onScanStartFailed(event);
      case AdvertisingStartFailedEvent():
        _onAdvertisingStartFailed(event, effects);
      case EntranceRestrictionFailedEvent():
        _onEntranceRestrictionFailed(event, effects, nowMs);
      case LocalCapabilitiesChangedEvent():
        _onLocalCapabilitiesChanged(event, effects, nowMs);
      case PermissionRevokedEvent():
        _onPermissionRevoked(event, effects, nowMs);
      case SelectCandidateEvent():
        _onSelectCandidate(event, effects, nowMs);
      case IncomingAttemptEvent():
        _onIncomingAttempt(event, effects, nowMs);
      case ControlConnectedEvent():
        _onControlConnected(event, effects, nowMs);
      case PeerCapabilitiesUpdatedEvent():
        _onPeerCapabilitiesUpdated(event, effects, nowMs);
      case UserVerificationResultEvent():
        _onUserVerificationResult(event, effects, nowMs);
      case PeerConfirmedEvent():
        _onPeerConfirmed(event, effects, nowMs);
      case PeerRejectedEvent():
        _onPeerRejected(event, effects, nowMs);
      case TrustRevokedEvent():
        _onTrustRevoked(event, effects, nowMs);
      case PeerAttemptObservedEvent():
        _onPeerAttemptObserved(event, effects, nowMs);
      case PathProposedEvent():
        _onPathProposed(event, effects, nowMs);
      case PathAcceptedEvent():
        _onPathAccepted(event, effects, nowMs);
      case PathUnavailableEvent():
        _onPathUnavailable(event, effects, nowMs);
      case LinkParametersReceivedEvent():
        _onLinkParametersReceived(event, effects, nowMs);
      case PathReadyEvent():
        _onPathReady(event, effects, nowMs);
      case PathGrantedEvent():
        _onPathGranted(event, effects, nowMs);
      case PathAbortedEvent():
        _onPathAborted(event, effects, nowMs);
      case PathSkippedEvent():
        _onPathSkipped(event, effects, nowMs);
      case RouteEvaluationReadyEvent():
        _onRouteEvaluationReady(event, effects, nowMs);
      case ReleasedReceivedEvent():
        _onReleasedReceived(event, effects, nowMs);
      case LinkReadyEvent():
        _onLinkReady(event, effects, nowMs);
      case LinkFailedEvent():
        _onLinkFailed(event, effects, nowMs);
      case PathReleasedEvent():
        _onPathReleased(event, effects, nowMs);
      case SystemAuthorizationShownEvent():
        _onSystemAuthorizationShown(event, nowMs);
      case BindStartedEvent():
        _onBindStarted(event, nowMs);
      case BindSucceededEvent():
        _onBindSucceeded(event, effects, nowMs);
      case BindFailedEvent():
        _onBindFailed(event, effects, nowMs);
      case BindResultLostEvent():
        _onBindResultLost(event, effects, nowMs);
      case BindQueryFailedEvent():
        _onBindQueryFailed(event, effects, nowMs);
      case PrepareStartedEvent():
        _onPrepareStarted(event);
      case SessionCompletedEvent():
        _onSessionCompleted(event, effects, nowMs);
      case ControlDisconnectedEvent():
        _onControlDisconnected(event, effects, nowMs);
      case CancelAttemptEvent():
        _onCancelAttempt(event, effects, nowMs);
    }
    return effects;
  }

  /// Evaluates deadlines without any input event.
  List<NearbyEffect> tick(int nowMs) {
    _nowMs = nowMs;
    final effects = <NearbyEffect>[];
    _processDeadlines(nowMs, effects);
    return effects;
  }

  // ---------------------------------------------------------------------------
  // Deadlines and clocks
  // ---------------------------------------------------------------------------

  void _processDeadlines(int nowMs, List<NearbyEffect> effects) {
    if (_scanDeadlineMs != null && nowMs >= _scanDeadlineMs!) {
      if (_scanning) {
        effects.add(StopScanEffect(generation: _generation, reason: 'expired'));
      }
      _scanning = false;
      _scanPaused = false;
      _scanDeadlineMs = null;
    }

    if (_advertiseDeadlineMs != null && nowMs >= _advertiseDeadlineMs!) {
      if (_advertising) {
        effects.add(StopAdvertisingEffect(rid: _advertisingRid, reason: 'expired', rotateRid: true));
      }
      _advertising = false;
      _advertisingPaused = false;
      _advertiseDeadlineMs = null;
      _advertisingRid = null;
      _advertisingDescriptor = null;
      _maybeEndEntranceRestriction(effects, 'advertisingExpired');
    }

    _pruneObservations(nowMs);

    // Absolute release deadlines apply even when no attempt is active anymore
    // (cancelled/completed attempts keep their unconfirmed release records).
    for (final record in List<_PendingReleaseRecord>.of(_pendingReleases.values)) {
      if (record.unconfirmed || record.deadlineMs == null || nowMs < record.deadlineMs!) continue;
      record.unconfirmed = true;
      final attempt = _activeAttempt;
      if (attempt != null && !attempt.terminal && !attempt.cancelling && attempt.waitingForRelease && attempt.releasingKey == record.key) {
        _terminateReleaseTimeout(attempt, effects, nowMs);
      }
    }

    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return;

    if (attempt.phase == NearbyPhase.controlConnecting && attempt.controlDeadlineMs != null && nowMs >= attempt.controlDeadlineMs!) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs, sendAbort: false, sendReject: false);
      return;
    }

    if (!attempt.bothConfirmed && attempt.peerFingerprint != null && attempt.confirmDeadlineMs != null && nowMs >= attempt.confirmDeadlineMs!) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.reject,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: NearbyFailure.timeout,
          reason: NearbyFailure.timeout.wireName,
        ),
      );
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs, sendAbort: false, sendReject: false);
      return;
    }

    if (attempt.grantDeadlineMs != null && nowMs >= attempt.grantDeadlineMs!) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }

    if (attempt.bindDeadlineMs != null && nowMs >= attempt.bindDeadlineMs!) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }

    // Receiver: both sides confirmed but the first Propose never arrived.
    if (attempt.awaitProposeDeadlineMs != null && attempt.path == null && nowMs >= attempt.awaitProposeDeadlineMs!) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }

    // The post-confirmation link budget is the outer bound; when it expires
    // there is no time left to start another release/failover cycle.
    if (!attempt.targetCommitted && attempt.attemptDeadlineMs != null && nowMs >= attempt.attemptDeadlineMs!) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }

    if (!attempt.bindingLocked &&
        !attempt.targetCommitted &&
        !attempt.waitingForRelease &&
        attempt.path != null &&
        attempt.path != NearbyPath.lan &&
        attempt.pathDeadlineMs != null &&
        nowMs >= attempt.pathDeadlineMs!) {
      _handlePathFailure(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }
  }

  void _terminateReleaseTimeout(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (attempt.terminal) return;
    _clearAttemptLanCache(attempt.attemptId);
    _clearPendingArbitration();
    _detachActiveRelease(attempt);
    _clearAttemptRuntimeState(attempt);
    final hasControl = attempt.peerFingerprint != null || attempt.controlTransportId != null;
    attempt.phase = NearbyPhase.failed;
    attempt.failure = NearbyFailure.timeout;
    attempt.terminal = true;
    attempt.cancelling = false;
    attempt.targetCommitted = false;
    attempt.waitingForRelease = false;
    attempt.releaseDeadlineMs = null;
    attempt.pathDeadlineMs = null;
    attempt.grantDeadlineMs = null;
    attempt.bindDeadlineMs = null;
    attempt.confirmDeadlineMs = null;
    attempt.awaitProposeDeadlineMs = null;
    attempt.attemptDeadlineMs = null;
    _target = null;
    _activeAttempt = null;
    _lastTerminalAttempt = attempt;
    _lastFailure = NearbyFailure.timeout;
    if (hasControl) {
      effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: attempt.controlTransportId));
    }
    effects.add(AttemptFailedEffect(attemptId: attempt.attemptId, failure: NearbyFailure.timeout));
    // Deliberately keep the unconfirmed release record and entrance restriction.
  }

  // ---------------------------------------------------------------------------
  // Discovery windows
  // ---------------------------------------------------------------------------

  void _onSearchRequested(SearchRequestedEvent event, List<NearbyEffect> effects, int nowMs) {
    if (_scanDeadlineMs != null || _scanning || _scanPaused) {
      effects.add(StopScanEffect(generation: _generation, reason: 'refresh'));
    }
    _generation += 1;
    final duration = _positiveDuration(event.durationMs, _defaultScanWindowMs);
    _scanDeadlineMs = nowMs + duration;
    _scanning = _foreground;
    _scanPaused = !_foreground;
    if (_foreground) {
      effects.add(_startScanEffect(_generation, _scanDeadlineMs!, duration));
    }
  }

  void _onSearchStopped(List<NearbyEffect> effects) {
    if (_scanning || _scanPaused || _scanDeadlineMs != null) {
      effects.add(StopScanEffect(generation: _generation, reason: 'stopped'));
    }
    _scanning = false;
    _scanPaused = false;
    _scanDeadlineMs = null;
  }

  void _onAdvertisingRequested(AdvertisingRequestedEvent event, List<NearbyEffect> effects, int nowMs) {
    final previousRid = _advertisingRid;
    if (_advertising || _advertisingPaused || _advertiseDeadlineMs != null) {
      effects.add(StopAdvertisingEffect(rid: previousRid, reason: 'refresh', rotateRid: true));
    }
    var rid = newNearbyId(_random);
    while (rid == previousRid) {
      rid = newNearbyId(_random);
    }
    final descriptor = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: _localRoles,
      capabilities: _localCapabilities,
      rid: rid,
    );
    final duration = _positiveDuration(event.durationMs, _defaultAdvertisingWindowMs);
    _advertisingRid = rid;
    _advertisingDescriptor = descriptor;
    _advertiseDeadlineMs = nowMs + duration;
    _advertising = _foreground;
    _advertisingPaused = !_foreground;
    if (_foreground) {
      _emitStartAdvertising(effects, descriptor, duration, _advertiseDeadlineMs!, 'advertising');
    }
  }

  void _onAdvertisingStopped(List<NearbyEffect> effects) {
    if (_advertising || _advertisingPaused || _advertiseDeadlineMs != null) {
      effects.add(StopAdvertisingEffect(rid: _advertisingRid, reason: 'stopped', rotateRid: true));
    }
    _advertising = false;
    _advertisingPaused = false;
    _advertiseDeadlineMs = null;
    _advertisingRid = null;
    _advertisingDescriptor = null;
    _maybeEndEntranceRestriction(effects, 'advertisingStopped');
  }

  void _onForegroundChanged(ForegroundChangedEvent event, List<NearbyEffect> effects, int nowMs) {
    if (event.foreground == _foreground) return;
    _foreground = event.foreground;

    if (!_foreground) {
      if (_scanning) {
        effects.add(StopScanEffect(generation: _generation, reason: 'background'));
        _scanning = false;
        _scanPaused = _scanDeadlineMs != null;
      }
      if (_advertising && !_allowBackgroundAdvertising) {
        effects.add(StopAdvertisingEffect(rid: _advertisingRid, reason: 'background', rotateRid: false));
        _advertising = false;
        _advertisingPaused = _advertiseDeadlineMs != null;
        _maybeEndEntranceRestriction(effects, 'background');
      }
      return;
    }

    if (_scanPaused) {
      _scanPaused = false;
      if (_scanDeadlineMs != null && nowMs < _scanDeadlineMs!) {
        _scanning = true;
        final remaining = _scanDeadlineMs! - nowMs;
        effects.add(_startScanEffect(_generation, _scanDeadlineMs!, remaining));
      } else {
        _scanDeadlineMs = null;
        _scanning = false;
      }
    }

    if (_advertisingPaused) {
      _advertisingPaused = false;
      final descriptor = _advertisingDescriptor;
      if (descriptor != null && _advertiseDeadlineMs != null && nowMs < _advertiseDeadlineMs!) {
        _advertising = true;
        final remaining = _advertiseDeadlineMs! - nowMs;
        _emitStartAdvertising(effects, descriptor, remaining, _advertiseDeadlineMs!, 'advertisingResume');
      } else {
        _advertiseDeadlineMs = null;
        _advertisingRid = null;
        _advertisingDescriptor = null;
        _advertising = false;
      }
    }
  }

  StartScanEffect _startScanEffect(int generation, int deadlineMs, int durationMs) {
    return StartScanEffect(
      generation: generation,
      deadlineMs: deadlineMs,
      durationMs: durationMs,
      ble: (_localCapabilities & kCapGattControl) != 0,
      aware: (_localCapabilities & (kCapAwareControl | kCapAwareData)) != 0,
      direct: (_localCapabilities & kCapDirect) != 0,
      appleP2p: (_localCapabilities & kCapAppleP2p) != 0,
    );
  }

  StartAdvertisingEffect _startAdvertisingEffect(NearbyDescriptor descriptor, int durationMs, int deadlineMs) {
    return StartAdvertisingEffect(
      descriptor: descriptor,
      roles: _localRoles,
      capabilities: _localCapabilities,
      durationMs: durationMs,
      deadlineMs: deadlineMs,
    );
  }

  void _emitStartAdvertising(List<NearbyEffect> effects, NearbyDescriptor descriptor, int durationMs, int deadlineMs, String reason) {
    if ((_localCapabilities & _entranceAdvertisingCapMask) != 0) {
      _ensureEntranceRestricted(effects, reason);
    }
    effects.add(_startAdvertisingEffect(descriptor, durationMs, deadlineMs));
  }

  static const int _entranceAdvertisingCapMask = kCapDirect | kCapHostHotspot | kCapJoinHotspot;

  bool get _advertisingRequiresEntranceRestriction => _advertising && (_localCapabilities & _entranceAdvertisingCapMask) != 0;

  void _ensureEntranceRestricted(List<NearbyEffect> effects, String reason) {
    if (_entranceRestricted) return;
    _entranceRestricted = true;
    effects.add(BeginEntranceRestrictionEffect(reason: reason));
  }

  void _maybeEndEntranceRestriction(List<NearbyEffect> effects, String reason) {
    if (!_entranceRestricted) return;
    if (_activeAttempt != null) return;
    if (_pendingReleases.isNotEmpty) return;
    if (_advertisingRequiresEntranceRestriction) return;
    _entranceRestricted = false;
    effects.add(EndEntranceRestrictionEffect(reason: reason));
  }

  void _onScanStartFailed(ScanStartFailedEvent event) {
    if (event.generation != _generation) return;
    if (_scanning || _scanPaused || _scanDeadlineMs != null) {
      _scanning = false;
      _scanPaused = false;
      _scanDeadlineMs = null;
    }
    _lastFailure = event.failure;
  }

  void _onAdvertisingStartFailed(AdvertisingStartFailedEvent event, List<NearbyEffect> effects) {
    if (_advertising || _advertisingPaused || _advertiseDeadlineMs != null) {
      _advertising = false;
      _advertisingPaused = false;
      _advertiseDeadlineMs = null;
      _advertisingRid = null;
      _advertisingDescriptor = null;
    }
    _lastFailure = event.failure;
    _maybeEndEntranceRestriction(effects, 'advertisingStartFailed');
  }

  void _onEntranceRestrictionFailed(EntranceRestrictionFailedEvent event, List<NearbyEffect> effects, int nowMs) {
    _entranceRestricted = false;
    final attempt = _activeAttempt;
    if (attempt != null && !attempt.terminal) {
      _failAttempt(attempt, event.failure, effects, nowMs, sendAbort: false, sendReject: false);
    }
    if (_advertising && (_localCapabilities & _entranceAdvertisingCapMask) != 0) {
      effects.add(StopAdvertisingEffect(rid: _advertisingRid, reason: 'entranceRestrictionFailed', rotateRid: true));
      _advertising = false;
      _advertisingPaused = false;
      _advertiseDeadlineMs = null;
      _advertisingRid = null;
      _advertisingDescriptor = null;
    }
    _lastFailure = event.failure;
  }

  int _positiveDuration(int? requested, int fallback) {
    final value = requested ?? fallback;
    return value > 0 ? value : fallback;
  }

  // ---------------------------------------------------------------------------
  // Observations and candidates
  // ---------------------------------------------------------------------------

  bool _acceptsScanEvents(int generation, int nowMs) {
    return generation == _generation && _scanning && _scanDeadlineMs != null && nowMs < _scanDeadlineMs!;
  }

  void _onObservation(
    List<NearbyEffect> effects,
    int nowMs,
    int generation,
    NearbySource source,
    String sourceHandle,
    NearbyDescriptor descriptor,
    String? displayName,
    int? rssi,
  ) {
    if (!_acceptsScanEvents(generation, nowMs)) return;
    if (descriptor.version != kNearbyProtocolVersion) return;
    if (sourceHandle.isEmpty) return;
    final key = _observationKey(source, sourceHandle);
    _observations[key] = _ObservationRecord(
      source: source,
      sourceHandle: sourceHandle,
      descriptor: descriptor,
      displayName: displayName,
      rssi: rssi,
      lastSeenMs: nowMs,
    );
    _syncCandidateIds();
  }

  void _onObservationLost(ObservationLostEvent event) {
    if (event.generation != _generation) return;
    final key = _observationKey(event.source, event.sourceHandle);
    final record = _observations[key];
    if (record == null) return;
    if (_isObservationProtectedForActiveAttempt(record)) return;
    _observations.remove(key);
    _syncCandidateIds();
  }

  bool _isObservationProtectedForActiveAttempt(_ObservationRecord record) {
    final active = _activeAttempt;
    if (active == null || active.terminal || active.cancelling) return false;
    if (active.candidateId.isEmpty) return false;
    final candidateId = _candidateIdsByGroupKey[_groupKeyOf(record.descriptor, record.displayName)];
    return candidateId == active.candidateId;
  }

  void _pruneObservations(int nowMs) {
    var changed = false;
    _observations.removeWhere((key, record) {
      // The selected candidate and its observations stay alive for the whole
      // active attempt (e.g. up to 90 s in the verifying phase).
      if (_isObservationProtectedForActiveAttempt(record)) return false;
      final expired = nowMs - record.lastSeenMs >= kNearbyObservationTtlMs;
      if (expired) changed = true;
      return expired;
    });
    if (changed) _syncCandidateIds();
  }

  String _observationKey(NearbySource source, String sourceHandle) => '${source.wireName}:$sourceHandle';

  String _groupKeyOf(NearbyDescriptor descriptor, String? displayName) {
    return jsonEncode(<Object?>[descriptor.version, descriptor.rid, descriptor.roles, descriptor.capabilities, displayName]);
  }

  void _syncCandidateIds() {
    final activeKeys = <String>{};
    for (final record in _observations.values) {
      activeKeys.add(_groupKeyOf(record.descriptor, record.displayName));
    }
    _candidateIdsByGroupKey.removeWhere((key, candidateId) {
      if (activeKeys.contains(key)) return false;
      _candidateLanResults.remove(candidateId);
      return true;
    });
    final missing = activeKeys.where((key) => !_candidateIdsByGroupKey.containsKey(key)).toList()..sort();
    for (final key in missing) {
      var id = newNearbyId(_random);
      while (_issuedCandidateIds.contains(id)) {
        id = newNearbyId(_random);
      }
      _issuedCandidateIds.add(id);
      _candidateIdsByGroupKey[key] = id;
    }
  }

  List<NearbyCandidate> _buildCandidates() {
    final grouped = <String, List<_ObservationRecord>>{};
    for (final record in _observations.values) {
      grouped.putIfAbsent(_groupKeyOf(record.descriptor, record.displayName), () => <_ObservationRecord>[]).add(record);
    }
    final activeAttempt = _activeAttempt;
    final candidates = <NearbyCandidate>[];
    for (final entry in grouped.entries) {
      final records = entry.value;
      final candidateId = _candidateIdsByGroupKey[entry.key];
      if (candidateId == null) continue;
      records.sort((a, b) {
        final bySource = a.source.index.compareTo(b.source.index);
        if (bySource != 0) return bySource;
        return a.sourceHandle.compareTo(b.sourceHandle);
      });
      final first = records.first;
      NearbySource? primarySource;
      for (final source in NearbySource.values) {
        if (records.any((record) => record.source == source)) {
          primarySource = source;
          break;
        }
      }
      final isSelected = activeAttempt != null && activeAttempt.candidateId == candidateId;
      final lanResult = _candidateLanResults[candidateId];
      candidates.add(
        NearbyCandidate(
          candidateId: candidateId,
          rid: first.descriptor.rid,
          displayName: first.displayName,
          roles: first.descriptor.roles,
          capabilities: first.descriptor.capabilities,
          marker: first.descriptor.marker,
          observations: List<NearbyObservation>.unmodifiable(
            records.map(
              (record) => NearbyObservation(
                source: record.source,
                sourceHandle: record.sourceHandle,
                descriptor: record.descriptor,
                displayName: record.displayName,
                rssi: record.rssi,
                lastSeenMs: record.lastSeenMs,
              ),
            ),
          ),
          primarySource: primarySource,
          phase: isSelected ? activeAttempt.phase : NearbyPhase.discovered,
          failure: isSelected ? activeAttempt.failure : null,
          lanReachable: lanResult?.reachable ?? false,
          lanHost: lanResult?.host,
          lanPort: lanResult?.port,
          lanNetworkGeneration: lanResult?.networkGeneration,
        ),
      );
    }
    candidates.sort((a, b) {
      var cmp = a.rid.compareTo(b.rid);
      if (cmp != 0) return cmp;
      cmp = (a.displayName ?? '').compareTo(b.displayName ?? '');
      if (cmp != 0) return cmp;
      cmp = a.roles.compareTo(b.roles);
      if (cmp != 0) return cmp;
      cmp = a.capabilities.compareTo(b.capabilities);
      if (cmp != 0) return cmp;
      return a.candidateId.compareTo(b.candidateId);
    });
    return List<NearbyCandidate>.unmodifiable(candidates);
  }

  String? _resolveCandidateId(String? candidateId, _AttemptWork? attempt) {
    if (candidateId != null && candidateId.isNotEmpty) return candidateId;
    if (attempt != null && attempt.candidateId.isNotEmpty) return attempt.candidateId;
    return null;
  }

  bool _candidateExists(String candidateId) {
    return _candidateIdsByGroupKey.values.any((id) => id == candidateId);
  }

  void _clearAttemptLanCache(String attemptId) {
    _candidateLanResults.removeWhere((_, result) => result.attemptId == attemptId);
  }

  void _clearPendingArbitration() {
    _pendingIncomingAttempts.clear();
    _pendingPeerAttempts.clear();
  }

  void _onLanReachability(LanReachabilityEvent event, List<NearbyEffect> effects, int nowMs) {
    final eventAttemptId = event.attemptId;
    final eventCandidateId = event.candidateId;
    final eventFingerprint = event.peerFingerprint;
    final active = _activeAttempt;

    // A result explicitly attached to a different (old/foreign) attempt must
    // never leak into the current attempt or candidate cache.
    if (eventAttemptId != null &&
        eventAttemptId.isNotEmpty &&
        (active == null || active.terminal || active.cancelling || active.attemptId != eventAttemptId)) {
      return;
    }

    _AttemptWork? matched;
    if (active != null && !active.terminal && !active.cancelling) {
      if (eventAttemptId != null && eventAttemptId.isNotEmpty) {
        if (active.attemptId == eventAttemptId) matched = active;
      } else {
        if (eventCandidateId != null && eventCandidateId.isNotEmpty && active.candidateId == eventCandidateId) {
          matched = active;
        }
        if (matched == null && eventFingerprint != null && eventFingerprint.isNotEmpty && active.peerFingerprint == eventFingerprint) {
          matched = active;
        }
      }
    }

    final resolvedCandidateId = _resolveCandidateId(eventCandidateId, matched);
    if (matched == null && resolvedCandidateId != null && _candidateExists(resolvedCandidateId)) {
      if (event.reachable) {
        _candidateLanResults[resolvedCandidateId] = _LanResult(
          reachable: true,
          host: event.host,
          port: event.port,
          networkGeneration: event.networkGeneration,
          peerFingerprint: eventFingerprint,
          httpStatus: event.httpStatus,
        );
      } else {
        _candidateLanResults[resolvedCandidateId] = _LanResult(
          reachable: false,
          networkGeneration: event.networkGeneration,
          peerFingerprint: eventFingerprint,
          failure: event.failure,
          httpStatus: event.httpStatus,
        );
      }
      return;
    }
    if (matched == null) return;

    final previous = matched.lanResult;
    final generationChanged =
        previous != null &&
        previous.networkGeneration != null &&
        event.networkGeneration != null &&
        previous.networkGeneration != event.networkGeneration;
    if (generationChanged) {
      matched.lanResult = null;
    }
    if (event.reachable) {
      matched.lanResult = _LanResult(
        reachable: true,
        host: event.host,
        port: event.port,
        networkGeneration: event.networkGeneration,
        peerFingerprint: eventFingerprint,
        attemptId: matched.attemptId,
        httpStatus: event.httpStatus,
      );
    } else {
      matched.lanResult = _LanResult(
        reachable: false,
        networkGeneration: event.networkGeneration,
        peerFingerprint: eventFingerprint,
        attemptId: matched.attemptId,
        failure: event.failure,
        httpStatus: event.httpStatus,
      );
    }
    if (resolvedCandidateId != null && _candidateExists(resolvedCandidateId)) {
      final result = matched.lanResult;
      if (result != null) {
        _candidateLanResults[resolvedCandidateId] = result;
      } else {
        _candidateLanResults.remove(resolvedCandidateId);
      }
    }
    if (matched.targetCommitted || matched.bindingLocked) return;
    if (!matched.negotiationStarted) {
      matched.pathOrder = _computePathOrder(
        matched.localCapabilities,
        matched.remoteCapabilities,
        lanReachable: matched.lanReachable,
      );
      return;
    }
    if (matched.isSender) {
      final withoutLan = matched.pathOrder.where((path) => path != NearbyPath.lan).toList();
      if (matched.lanReachable && _availablePaths.contains(NearbyPath.lan)) {
        matched.pathOrder = List<NearbyPath>.unmodifiable(<NearbyPath>[NearbyPath.lan, ...withoutLan]);
      } else {
        matched.pathOrder = List<NearbyPath>.unmodifiable(withoutLan);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Capabilities and permissions
  // ---------------------------------------------------------------------------

  List<NearbyPath> _sortedAvailablePaths() {
    final list = _availablePaths.where(NearbyPath.values.contains).toList()..sort((a, b) => a.index.compareTo(b.index));
    return List<NearbyPath>.unmodifiable(list);
  }

  void _onLocalCapabilitiesChanged(LocalCapabilitiesChangedEvent event, List<NearbyEffect> effects, int nowMs) {
    final previousRoles = _localRoles;
    final previousCapabilities = _localCapabilities;
    if (event.localRoles != 0 && (event.localRoles & ~(kRoleSend | kRoleReceive)) == 0) {
      _localRoles = event.localRoles;
    }
    _localCapabilities = event.localCapabilities & kNearbyCapabilityMask;
    final paths = event.availablePaths;
    if (paths != null) {
      _availablePaths
        ..clear()
        ..addAll(paths);
    }
    if (_localRoles != previousRoles || _localCapabilities != previousCapabilities) {
      _refreshAdvertisingDescriptor(effects, nowMs, reason: 'localCapabilitiesChanged');
    }
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    attempt.localCapabilities = _localCapabilities;
    if (!attempt.targetCommitted) {
      _recomputeAndValidatePathOrder(attempt, effects, nowMs);
    }
  }

  /// Stops and restarts advertising with a fresh rid when the descriptor
  /// content (roles/capabilities) changed. While paused in background only the
  /// stored descriptor is replaced so a later foreground resume uses it.
  void _refreshAdvertisingDescriptor(List<NearbyEffect> effects, int nowMs, {required String reason}) {
    final descriptor = _advertisingDescriptor;
    final deadline = _advertiseDeadlineMs;
    if (descriptor == null || deadline == null) return;
    if (descriptor.roles == _localRoles && descriptor.capabilities == _localCapabilities) return;
    if (nowMs >= deadline) return;
    final previousRid = _advertisingRid;
    var rid = newNearbyId(_random);
    while (rid == previousRid) {
      rid = newNearbyId(_random);
    }
    final updated = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: _localRoles,
      capabilities: _localCapabilities,
      rid: rid,
    );
    _advertisingRid = rid;
    _advertisingDescriptor = updated;
    if (!_advertising) return;
    effects.add(StopAdvertisingEffect(rid: previousRid, reason: reason, rotateRid: true));
    _emitStartAdvertising(effects, updated, deadline - nowMs, deadline, reason);
  }

  void _recomputeAndValidatePathOrder(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    attempt.pathOrder = _computePathOrder(
      attempt.localCapabilities,
      attempt.remoteCapabilities,
      lanReachable: attempt.lanReachable,
    );
    final current = attempt.path;
    if (current == null) return;
    if (attempt.pathOrder.contains(current)) return;
    if (attempt.bindingLocked) {
      _failAttempt(attempt, NearbyFailure.unsupported, effects, nowMs);
      return;
    }
    _handlePathFailure(attempt, NearbyFailure.unsupported, effects, nowMs);
  }

  void _onPermissionRevoked(PermissionRevokedEvent event, List<NearbyEffect> effects, int nowMs) {
    var lostMask = event.lostCapabilities & kNearbyCapabilityMask;
    for (final name in event.capabilityNames) {
      lostMask |= _capabilityBitForName(name);
    }
    if (lostMask == 0) return;

    _localCapabilities &= ~lostMask;
    _localCapabilities &= kNearbyCapabilityMask;
    effects.add(
      CapabilitiesUpdatedEffect(
        localRoles: _localRoles,
        localCapabilities: _localCapabilities,
        availablePaths: _sortedAvailablePaths(),
      ),
    );

    if (_scanning || _scanPaused) {
      final scanEffect = _startScanEffect(_generation, 0, 0);
      if (!scanEffect.ble && !scanEffect.aware && !scanEffect.direct && !scanEffect.appleP2p) {
        if (_scanning) effects.add(StopScanEffect(generation: _generation, reason: 'permissionRevoked'));
        _scanning = false;
        _scanPaused = false;
        _scanDeadlineMs = null;
      }
    }
    if (_advertising && _localCapabilities == 0) {
      effects.add(StopAdvertisingEffect(rid: _advertisingRid, reason: 'permissionRevoked', rotateRid: true));
      _advertising = false;
      _advertisingPaused = false;
      _advertiseDeadlineMs = null;
      _advertisingRid = null;
      _advertisingDescriptor = null;
    }
    _maybeEndEntranceRestriction(effects, 'permissionRevoked');

    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    attempt.localCapabilities = _localCapabilities;
    final lanReachable = attempt.lanReachable;
    if (attempt.path != null) {
      final supported = _isPathSupported(
        attempt.path!,
        _localCapabilities,
        attempt.remoteCapabilities,
        lanReachable: lanReachable,
      );
      if (!supported) {
        _failAttempt(attempt, event.failure, effects, nowMs);
        return;
      }
      attempt.pathOrder = _computePathOrder(_localCapabilities, attempt.remoteCapabilities, lanReachable: lanReachable);
    } else {
      final order = _computePathOrder(_localCapabilities, attempt.remoteCapabilities, lanReachable: lanReachable);
      if (order.isEmpty) {
        _failAttempt(attempt, event.failure, effects, nowMs);
        return;
      }
      attempt.pathOrder = order;
    }
    if (!attempt.peerVerified && attempt.controlTransportId == null) {
      if (_controlTransports(_localCapabilities, attempt.remoteCapabilities).isEmpty) {
        _failAttempt(attempt, event.failure, effects, nowMs, sendAbort: false, sendReject: false);
      }
    }
  }

  int _capabilityBitForName(String name) {
    return switch (name) {
      'gattClient' || 'gattServer' || 'bleScan' || 'bleAdvertise' => kCapGattControl,
      'awareControl' => kCapAwareControl,
      'awareData' => kCapAwareData,
      'direct' => kCapDirect,
      'appleP2p' => kCapAppleP2p,
      'hostHotspot' => kCapHostHotspot,
      'joinHotspot' => kCapJoinHotspot,
      'managedStream' => kCapManagedStream,
      _ => 0,
    };
  }

  // ---------------------------------------------------------------------------
  // Path ordering and control transports
  // ---------------------------------------------------------------------------

  static const int _awareCapMask = kCapAwareControl | kCapAwareData;

  List<NearbyPath> _computePathOrder(int localCaps, int remoteCaps, {required bool lanReachable}) {
    final order = <NearbyPath>[];
    if (lanReachable && _availablePaths.contains(NearbyPath.lan)) {
      order.add(NearbyPath.lan);
    }
    if (_availablePaths.contains(NearbyPath.aware) && (localCaps & _awareCapMask) == _awareCapMask && (remoteCaps & _awareCapMask) == _awareCapMask) {
      order.add(NearbyPath.aware);
    }
    if (_availablePaths.contains(NearbyPath.direct) && (localCaps & kCapDirect) != 0 && (remoteCaps & kCapDirect) != 0) {
      order.add(NearbyPath.direct);
    }
    if (_availablePaths.contains(NearbyPath.appleP2p) && (localCaps & kCapAppleP2p) != 0 && (remoteCaps & kCapAppleP2p) != 0) {
      order.add(NearbyPath.appleP2p);
    }
    if (_availablePaths.contains(NearbyPath.hotspot)) {
      final canHost = (localCaps & kCapHostHotspot) != 0 && (remoteCaps & kCapJoinHotspot) != 0;
      final canJoin = (localCaps & kCapJoinHotspot) != 0 && (remoteCaps & kCapHostHotspot) != 0;
      if (canHost || canJoin) order.add(NearbyPath.hotspot);
    }
    return List<NearbyPath>.unmodifiable(order);
  }

  bool _isPathSupported(NearbyPath path, int localCaps, int remoteCaps, {required bool lanReachable}) {
    return _computePathOrder(localCaps, remoteCaps, lanReachable: lanReachable).contains(path);
  }

  List<NearbyControlTransport> _controlTransports(int localCaps, int remoteCaps) {
    final shared = localCaps & remoteCaps;
    final transports = <NearbyControlTransport>[];
    if ((shared & kCapGattControl) != 0) transports.add(NearbyControlTransport.bleGatt);
    if ((shared & kCapAwareControl) != 0) transports.add(NearbyControlTransport.awareMessage);
    if ((shared & kCapDirect) != 0) transports.add(NearbyControlTransport.directTcp);
    if ((shared & kCapManagedStream) != 0) transports.add(NearbyControlTransport.managedStream);
    return List<NearbyControlTransport>.unmodifiable(transports);
  }

  // ---------------------------------------------------------------------------
  // Selection and control verification
  // ---------------------------------------------------------------------------

  String _newAttemptId() {
    var id = newNearbyId(_random);
    while (_issuedAttemptIds.contains(id)) {
      id = newNearbyId(_random);
    }
    _issuedAttemptIds.add(id);
    return id;
  }

  void _onSelectCandidate(SelectCandidateEvent event, List<NearbyEffect> effects, int nowMs) {
    if (_activeAttempt != null) {
      _cancelActive(effects, nowMs, reason: 'replaced', endEntrance: false);
    }
    NearbyCandidate? candidate;
    for (final item in _buildCandidates()) {
      if (item.candidateId == event.candidateId) {
        candidate = item;
        break;
      }
    }
    if (candidate == null) {
      _maybeEndEntranceRestriction(effects, 'selectionCleared');
      return;
    }

    final attemptId = _newAttemptId();
    final pendingReleaseBlock = _pendingReleases.isNotEmpty;
    final consumedLan = _candidateLanResults.remove(candidate.candidateId);
    final candidateLan = consumedLan?.attemptId == null ? consumedLan : null;
    final lanUsable = candidateLan?.reachable == true && _availablePaths.contains(NearbyPath.lan);
    if (pendingReleaseBlock && !lanUsable) {
      final failed = _AttemptWork(
        attemptId: attemptId,
        candidateId: candidate.candidateId,
        rid: candidate.rid,
        localRoles: _localRoles,
        remoteRoles: candidate.roles,
        localCapabilities: _localCapabilities,
        remoteCapabilities: candidate.capabilities,
        localRole: kRoleSend,
        pathOrder: const <NearbyPath>[],
        phase: NearbyPhase.failed,
      );
      failed.failure = NearbyFailure.busy;
      failed.terminal = true;
      _target = null;
      _lastFailure = NearbyFailure.busy;
      _lastTerminalAttempt = failed;
      effects.add(AttemptFailedEffect(attemptId: attemptId, failure: NearbyFailure.busy));
      _maybeEndEntranceRestriction(effects, 'busyReleasePending');
      return;
    }
    final pathOrder = pendingReleaseBlock
        ? const <NearbyPath>[NearbyPath.lan]
        : _computePathOrder(_localCapabilities, candidate.capabilities, lanReachable: candidateLan?.reachable == true);
    final attempt =
        _AttemptWork(
            attemptId: attemptId,
            candidateId: candidate.candidateId,
            rid: candidate.rid,
            localRoles: _localRoles,
            remoteRoles: candidate.roles,
            localCapabilities: _localCapabilities,
            remoteCapabilities: candidate.capabilities,
            localRole: kRoleSend,
            pathOrder: pathOrder,
            phase: NearbyPhase.controlConnecting,
          )
          ..controlDeadlineMs = nowMs + kNearbyControlTimeoutMs
          ..lanResult = candidateLan;
    _target = null;
    _lastFailure = null;
    _lastTerminalAttempt = null;

    var transports = _controlTransports(_localCapabilities, candidate.capabilities);
    if (pendingReleaseBlock) {
      transports = transports.where((transport) => transport == NearbyControlTransport.bleGatt).toList(growable: false);
    }
    if (transports.isEmpty) {
      final failure = pendingReleaseBlock ? NearbyFailure.busy : NearbyFailure.unsupported;
      attempt.phase = NearbyPhase.failed;
      attempt.failure = failure;
      attempt.terminal = true;
      _lastTerminalAttempt = attempt;
      _lastFailure = failure;
      effects.add(AttemptFailedEffect(attemptId: attemptId, failure: failure));
      _maybeEndEntranceRestriction(effects, 'noControlTransport');
      return;
    }

    _activeAttempt = attempt;
    final sourceHandles = <NearbySource, List<String>>{};
    for (final source in NearbySource.values) {
      final handles =
          candidate.observations.where((observation) => observation.source == source).map((observation) => observation.sourceHandle).toList()..sort();
      if (handles.isNotEmpty) sourceHandles[source] = List<String>.unmodifiable(handles);
    }
    if (transports.contains(NearbyControlTransport.directTcp)) {
      _ensureEntranceRestricted(effects, 'selectDirectControl');
    }
    effects.add(
      ConnectControlEffect(
        attemptId: attemptId,
        candidateId: candidate.candidateId,
        transports: transports,
        sourceHandles: Map<NearbySource, List<String>>.unmodifiable(sourceHandles),
        deadlineMs: attempt.controlDeadlineMs!,
      ),
    );
  }

  void _onIncomingAttempt(IncomingAttemptEvent event, List<NearbyEffect> effects, int nowMs) {
    if (event.attemptId.isEmpty) return;
    final admissible =
        _advertising &&
        _advertiseDeadlineMs != null &&
        nowMs < _advertiseDeadlineMs! &&
        (_localRoles & kRoleReceive) != 0 &&
        _advertisingRid != null &&
        event.rid == _advertisingRid;
    if (!admissible) {
      final reason = (_localRoles & kRoleReceive) == 0 ? NearbyFailure.unsupported : NearbyFailure.busy;
      effects.add(RejectIncomingAttemptEffect(remoteAttemptId: event.attemptId, reason: reason));
      return;
    }
    final active = _activeAttempt;
    if (active != null && !active.terminal && !active.cancelling) {
      if (active.attemptId == event.attemptId) {
        if (active.controlTransportId == null && event.controlTransportId != null) {
          active.controlTransportId = event.controlTransportId;
        }
        return;
      }
      if (active.targetCommitted) {
        effects.add(RejectIncomingAttemptEffect(remoteAttemptId: event.attemptId, reason: NearbyFailure.busy));
        return;
      }
      _pendingIncomingAttempts.removeWhere((pending) => pending.attemptId == event.attemptId);
      final pending = _PendingIncomingAttempt(
        attemptId: event.attemptId,
        rid: event.rid,
        remoteRoles: event.remoteRoles,
        remoteCapabilities: event.remoteCapabilities,
        controlTransportId: event.controlTransportId,
        peerFingerprint: event.peerFingerprint,
      );
      _pendingIncomingAttempts.add(pending);
      if (pending.peerFingerprint != null && active.peerFingerprint != null) {
        _resolveIncomingAgainstActive(active, pending, effects, nowMs);
      }
      return;
    }
    if (_issuedAttemptIds.contains(event.attemptId)) return;
    _issuedAttemptIds.add(event.attemptId);
    final pathOrder = _computePathOrder(
      _localCapabilities,
      event.remoteCapabilities,
      lanReachable: false,
    );
    final attempt =
        _AttemptWork(
            attemptId: event.attemptId,
            candidateId: '',
            rid: event.rid,
            localRoles: _localRoles,
            remoteRoles: event.remoteRoles,
            localCapabilities: _localCapabilities,
            remoteCapabilities: event.remoteCapabilities,
            localRole: kRoleReceive,
            pathOrder: pathOrder,
            phase: NearbyPhase.controlConnecting,
          )
          ..controlDeadlineMs = nowMs + kNearbyControlTimeoutMs
          ..controlTransportId = event.controlTransportId;
    _target = null;
    _lastFailure = null;
    _lastTerminalAttempt = null;
    _activeAttempt = attempt;
  }

  _PendingIncomingAttempt? _findPendingIncoming(String attemptId) {
    for (final pending in _pendingIncomingAttempts) {
      if (pending.attemptId == attemptId) return pending;
    }
    return null;
  }

  void _removePendingIncoming(String attemptId) {
    _pendingIncomingAttempts.removeWhere((pending) => pending.attemptId == attemptId);
  }

  void _resolvePendingIncomingForActive(_AttemptWork active, List<NearbyEffect> effects, int nowMs) {
    if (_pendingIncomingAttempts.isEmpty) return;
    final copy = List<_PendingIncomingAttempt>.of(_pendingIncomingAttempts);
    for (final pending in copy) {
      if (!identical(_activeAttempt, active) || active.terminal) return;
      if (pending.peerFingerprint != null && active.peerFingerprint != null) {
        _resolveIncomingAgainstActive(active, pending, effects, nowMs);
      }
    }
  }

  void _resolveIncomingAgainstActive(
    _AttemptWork active,
    _PendingIncomingAttempt incoming,
    List<NearbyEffect> effects,
    int nowMs,
  ) {
    final activeFingerprint = active.peerFingerprint;
    final incomingFingerprint = incoming.peerFingerprint;
    if (activeFingerprint == null || incomingFingerprint == null) return;
    _removePendingIncoming(incoming.attemptId);
    if (incomingFingerprint != activeFingerprint) {
      effects.add(RejectIncomingAttemptEffect(remoteAttemptId: incoming.attemptId, reason: NearbyFailure.busy));
      return;
    }
    _resolvedPeerAttempts.add(incoming.attemptId);
    if (active.targetCommitted) return;
    final comparison = compareNearbyAttemptIds(active.attemptId, incoming.attemptId);
    if (comparison <= 0) {
      // Local attempt is smaller: keep it and ignore the peer attempt without
      // emitting RejectIncoming or closing the shared connection.
      return;
    }
    _yieldAndAdopt(active, incoming, incoming.attemptId, incoming.peerFingerprint!, effects, nowMs);
  }

  _AttemptWork? _matchAttempt(String? attemptId) {
    final attempt = _activeAttempt;
    if (attempt == null) return null;
    if (attemptId != null && attemptId != attempt.attemptId) return null;
    return attempt;
  }

  void _onControlConnected(ControlConnectedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal) return;
    final fingerprint = event.peerFingerprint;
    if (fingerprint.isEmpty) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.peerFingerprint != null) {
      if (attempt.peerFingerprint == fingerprint) {
        if (event.transportId != null && attempt.controlTransportId == null) {
          attempt.controlTransportId = event.transportId;
        }
        return;
      }
      _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs, sendAbort: false, sendReject: true);
      return;
    }

    attempt.peerFingerprint = fingerprint;
    if (event.transportId != null) attempt.controlTransportId = event.transportId;
    attempt.controlDeadlineMs = null;

    final expected = _rememberedFingerprintFor?.call(attempt.candidateId);
    if (expected != null && expected != fingerprint) {
      _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs, sendAbort: false, sendReject: true);
      return;
    }

    final remembered = expected == fingerprint || _rememberedFps.contains(fingerprint) || (_isRememberedFingerprint?.call(fingerprint) ?? false);
    if (remembered) {
      attempt.peerVerified = true;
      attempt.rememberedPeer = true;
      attempt.localConfirmed = true;
      attempt.confirmDeadlineMs = nowMs + kNearbyUserConfirmTimeoutMs;
      attempt.phase = NearbyPhase.linking;
      _resolvePendingIncomingForActive(attempt, effects, nowMs);
      if (attempt.terminal) return;
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.confirm,
          pathEpoch: attempt.pathEpoch,
        ),
      );
      _resolvePendingPeerAttempts(attempt, effects, nowMs);
      if (identical(_activeAttempt, attempt)) {
        _maybeBeginNegotiation(attempt, effects, nowMs);
      }
      return;
    }

    attempt.phase = NearbyPhase.verifying;
    attempt.confirmDeadlineMs = nowMs + kNearbyUserConfirmTimeoutMs;
    _resolvePendingIncomingForActive(attempt, effects, nowMs);
    if (attempt.terminal) return;
    effects.add(RequestUserVerificationEffect(attemptId: attempt.attemptId, peerFingerprint: fingerprint));
  }

  void _onPeerCapabilitiesUpdated(PeerCapabilitiesUpdatedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal) return;
    attempt.remoteCapabilities = event.remoteCapabilities & kNearbyCapabilityMask;
    if (event.remoteRoles != null && event.remoteRoles != 0) {
      attempt.remoteRoles = event.remoteRoles!;
    }
    if (!attempt.targetCommitted) {
      _recomputeAndValidatePathOrder(attempt, effects, nowMs);
    }
  }

  void _onUserVerificationResult(UserVerificationResultEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _activeAttempt;
    if (attempt == null || (attempt.attemptId != event.attemptId && !attempt.aliasAttemptIds.contains(event.attemptId)) || attempt.terminal) {
      return;
    }
    if (attempt.phase != NearbyPhase.verifying || attempt.localConfirmed) return;
    final fingerprint = attempt.peerFingerprint;
    if (fingerprint == null) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs, sendAbort: false);
      return;
    }
    if (!event.accepted) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.reject,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: NearbyFailure.rejected,
          reason: NearbyFailure.rejected.wireName,
        ),
      );
      _failAttempt(attempt, NearbyFailure.rejected, effects, nowMs, sendAbort: false, sendReject: false);
      return;
    }

    attempt.peerVerified = true;
    attempt.localConfirmed = true;
    if (event.remember) {
      _rememberedFps.add(fingerprint);
      effects.add(RememberPeerEffect(fingerprint));
    }
    attempt.rememberedPeer =
        attempt.rememberedPeer || event.remember || _rememberedFps.contains(fingerprint) || (_isRememberedFingerprint?.call(fingerprint) ?? false);
    effects.add(
      SendControlEffect(
        attemptId: attempt.attemptId,
        type: NearbyControlType.confirm,
        pathEpoch: attempt.pathEpoch,
      ),
    );
    _resolvePendingPeerAttempts(attempt, effects, nowMs);
    if (identical(_activeAttempt, attempt)) {
      _maybeBeginNegotiation(attempt, effects, nowMs);
    }
  }

  void _onPeerConfirmed(PeerConfirmedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.targetCommitted) return;
    if (attempt.peerFingerprint == null) return;
    if (attempt.remoteConfirmed) return;
    attempt.remoteConfirmed = true;
    if (attempt.bothConfirmed) {
      attempt.confirmDeadlineMs = null;
    }
    _maybeBeginNegotiation(attempt, effects, nowMs);
  }

  void _onPeerRejected(PeerRejectedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.targetCommitted) return;
    if (attempt.peerFingerprint == null) return;
    _failAttempt(attempt, NearbyFailure.rejected, effects, nowMs, sendAbort: false, sendReject: false);
  }

  void _onTrustRevoked(TrustRevokedEvent event, List<NearbyEffect> effects, int nowMs) {
    _rememberedFps.remove(event.fingerprint);
    effects.add(ForgetRememberedPeerEffect(event.fingerprint));
    final attempt = _activeAttempt;
    if (attempt != null && !attempt.terminal && attempt.peerFingerprint == event.fingerprint) {
      _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs);
    }
  }

  void _maybeBeginNegotiation(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (attempt.terminal || attempt.cancelling || attempt.negotiationStarted) return;
    if (!attempt.bothConfirmed) return;
    attempt.negotiationStarted = true;
    attempt.confirmDeadlineMs = null;
    // The link/route/bind budget starts only after both peers confirmed, so a
    // slow verification can never consume the time needed to join a network.
    attempt.attemptDeadlineMs ??= nowMs + _attemptTimeoutMs;
    if (attempt.isReceiver) {
      // The sender picks the first path; bound the wait for its first Propose.
      attempt.phase = NearbyPhase.linking;
      final deadline = _cappedDeadline(attempt, nowMs, kNearbyLinkTimeoutMs);
      if (deadline <= nowMs) {
        _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
        return;
      }
      attempt.awaitProposeDeadlineMs = deadline;
      return;
    }
    if (deferRouteEvaluation) {
      attempt.awaitingRouteEvaluation = true;
      return;
    }
    if (attempt.pathOrder.isEmpty) {
      _failAttempt(attempt, NearbyFailure.noSharedPath, effects, nowMs);
      return;
    }
    _advancePath(attempt, effects, nowMs);
  }

  void _onRouteEvaluationReady(RouteEvaluationReadyEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (!attempt.isSender || !attempt.bothConfirmed || !attempt.negotiationStarted) return;
    if (!attempt.awaitingRouteEvaluation) return;
    attempt.awaitingRouteEvaluation = false;
    if (attempt.pathOrder.isEmpty) {
      _failAttempt(attempt, NearbyFailure.noSharedPath, effects, nowMs);
      return;
    }
    _advancePath(attempt, effects, nowMs);
  }

  void _onPathSkipped(PathSkippedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || !attempt.isSender) return;
    if (!attempt.bothConfirmed || attempt.targetCommitted || attempt.bindingLocked) return;
    if (attempt.waitingForRelease) return;
    if (event.pathEpoch != attempt.pathEpoch || attempt.path != event.path) return;
    _handlePathFailure(
      attempt,
      NearbyFailure.unsupported,
      effects,
      nowMs,
      notifyPeer: false,
      skipReason: event.reason,
    );
  }

  // ---------------------------------------------------------------------------
  // Simultaneous selection arbitration
  // ---------------------------------------------------------------------------

  void _onPeerAttemptObserved(PeerAttemptObservedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal) return;
    if (_resolvedPeerAttempts.contains(event.peerAttemptId)) return;
    if (event.peerAttemptId.isEmpty || event.peerFingerprint.isEmpty) return;
    final peerAttemptBytes = tryDecodeNearbyBase64Url(event.peerAttemptId);
    if (peerAttemptBytes == null || peerAttemptBytes.length != 16) return;
    final pendingIncoming = _findPendingIncoming(event.peerAttemptId);
    if (pendingIncoming != null) {
      pendingIncoming.peerFingerprint ??= event.peerFingerprint;
      if (attempt.peerFingerprint != null) {
        _resolveIncomingAgainstActive(attempt, pendingIncoming, effects, nowMs);
      }
      return;
    }
    if (attempt.peerVerified && attempt.peerFingerprint != null) {
      _evaluatePeerAttempt(attempt, event, effects, nowMs);
      return;
    }
    if (_pendingPeerAttempts.any((pending) => pending.peerAttemptId == event.peerAttemptId)) return;
    _pendingPeerAttempts.add(
      _PendingPeerAttempt(
        peerAttemptId: event.peerAttemptId,
        peerFingerprint: event.peerFingerprint,
        initiatedByPeer: event.initiatedByPeer,
      ),
    );
  }

  void _resolvePendingPeerAttempts(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (_pendingPeerAttempts.isEmpty) return;
    final pending = List<_PendingPeerAttempt>.of(_pendingPeerAttempts);
    _pendingPeerAttempts.clear();
    for (final item in pending) {
      if (!identical(_activeAttempt, attempt) || attempt.terminal) return;
      final event = PeerAttemptObservedEvent(
        peerAttemptId: item.peerAttemptId,
        peerFingerprint: item.peerFingerprint,
        initiatedByPeer: item.initiatedByPeer,
      );
      if (!_resolvedPeerAttempts.contains(event.peerAttemptId)) {
        _evaluatePeerAttempt(attempt, event, effects, nowMs);
      }
    }
  }

  void _evaluatePeerAttempt(_AttemptWork attempt, PeerAttemptObservedEvent event, List<NearbyEffect> effects, int nowMs) {
    if (event.peerAttemptId == attempt.attemptId) {
      _resolvedPeerAttempts.add(event.peerAttemptId);
      return;
    }
    if (event.peerFingerprint != attempt.peerFingerprint) {
      _resolvedPeerAttempts.add(event.peerAttemptId);
      if (event.initiatedByPeer) {
        effects.add(RejectIncomingAttemptEffect(remoteAttemptId: event.peerAttemptId, reason: NearbyFailure.busy));
      }
      return;
    }
    _resolvedPeerAttempts.add(event.peerAttemptId);
    if (attempt.targetCommitted) return;
    final comparison = compareNearbyAttemptIds(attempt.attemptId, event.peerAttemptId);
    if (comparison > 0) {
      _yieldAndAdopt(
        attempt,
        null,
        event.peerAttemptId,
        event.peerFingerprint,
        effects,
        nowMs,
      );
    }
  }

  void _yieldAndAdopt(
    _AttemptWork attempt,
    _PendingIncomingAttempt? incoming,
    String winningAttemptId,
    String peerFingerprint,
    List<NearbyEffect> effects,
    int nowMs,
  ) {
    if (attempt.terminal) return;
    if (attempt.targetCommitted) return;
    if (winningAttemptId == attempt.attemptId) return;
    _clearAttemptLanCache(attempt.attemptId);
    final winningFingerprint = incoming?.peerFingerprint ?? peerFingerprint;
    final oldTransport = attempt.controlTransportId;
    final winningTransport = incoming?.controlTransportId;
    final separateControl = oldTransport == null || winningTransport == null ? oldTransport != winningTransport : oldTransport != winningTransport;
    final adopted = _AttemptWork(
      attemptId: winningAttemptId,
      candidateId: attempt.candidateId,
      rid: incoming?.rid ?? attempt.rid,
      localRoles: attempt.localRoles,
      remoteRoles: incoming?.remoteRoles ?? attempt.remoteRoles,
      localCapabilities: _localCapabilities,
      remoteCapabilities: incoming?.remoteCapabilities ?? attempt.remoteCapabilities,
      localRole: kRoleReceive,
      pathOrder: _computePathOrder(
        _localCapabilities,
        incoming?.remoteCapabilities ?? attempt.remoteCapabilities,
        lanReachable: false,
      ),
      phase: attempt.bothConfirmed ? NearbyPhase.linking : attempt.phase,
    );
    adopted.peerFingerprint = winningFingerprint;
    adopted.peerVerified = attempt.peerVerified;
    adopted.rememberedPeer = attempt.rememberedPeer;
    adopted.localConfirmed = attempt.localConfirmed;
    adopted.remoteConfirmed = attempt.remoteConfirmed;
    adopted.confirmDeadlineMs = attempt.confirmDeadlineMs;
    adopted.attemptDeadlineMs = attempt.attemptDeadlineMs;
    adopted.controlTransportId = winningTransport;
    adopted.adoptedIncoming = true;
    adopted.aliasAttemptIds.add(attempt.attemptId);

    if (separateControl && (attempt.peerFingerprint != null || oldTransport != null)) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.abort,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: NearbyFailure.busy,
          reason: 'busy',
        ),
      );
    }
    if (_hasLocalPathResource(attempt)) {
      _emitRelease(
        effects,
        attemptId: attempt.attemptId,
        pathEpoch: attempt.pathEpoch,
        pathHandle: attempt.pathHandle,
        leaseId: attempt.leaseId,
        reason: 'yielded',
        nowMs: nowMs,
      );
    }
    if (separateControl && (attempt.peerFingerprint != null || oldTransport != null)) {
      effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: oldTransport));
    }
    effects.add(
      YieldToPeerEffect(
        attemptId: attempt.attemptId,
        winningAttemptId: winningAttemptId,
        candidateId: adopted.candidateId,
        rid: adopted.rid,
        remoteRoles: adopted.remoteRoles,
        remoteCapabilities: adopted.remoteCapabilities,
        controlTransportId: winningTransport,
        peerFingerprint: winningFingerprint,
      ),
    );
    attempt.phase = NearbyPhase.failed;
    attempt.failure = NearbyFailure.busy;
    attempt.terminal = true;
    attempt.cancelling = false;
    attempt.targetCommitted = false;
    _target = null;
    _lastFailure = null;
    _lastTerminalAttempt = null;
    _issuedAttemptIds.add(winningAttemptId);
    _resolvedPeerAttempts.add(winningAttemptId);
    _clearPendingArbitration();
    _activeAttempt = adopted;
    if (adopted.bothConfirmed) {
      _maybeBeginNegotiation(adopted, effects, nowMs);
    }
  }

  // ---------------------------------------------------------------------------
  // Path negotiation
  // ---------------------------------------------------------------------------

  String _handleFor(String attemptId, NearbyPath path, int epoch) => '$attemptId:${path.wireName}:$epoch';

  /// Path-level link budget before binding locks the attempt.
  ///
  /// A temporary hotspot gets at most 80 s from Propose until both sides are
  /// Ready (host start + OS join grant); other paths get 20 s. Every stage is
  /// additionally capped by the remaining post-confirmation link budget.
  int _linkBudgetMs(NearbyPath path) => path == NearbyPath.hotspot ? kNearbyHotspotReadyTimeoutMs : kNearbyLinkTimeoutMs;

  int _cappedDeadline(_AttemptWork attempt, int nowMs, int budgetMs) {
    final desired = nowMs + budgetMs;
    final linkDeadline = attempt.attemptDeadlineMs;
    if (linkDeadline == null) return desired;
    return desired <= linkDeadline ? desired : linkDeadline;
  }

  int? _remainingLinkMs(_AttemptWork attempt, int nowMs) {
    final linkDeadline = attempt.attemptDeadlineMs;
    if (linkDeadline == null) return null;
    final remaining = linkDeadline - nowMs;
    return remaining < 0 ? 0 : remaining;
  }

  bool _hasLocalPathResource(_AttemptWork attempt) {
    final handle = attempt.pathHandle;
    final lease = attempt.leaseId;
    return (handle != null && handle.isNotEmpty) || (lease != null && lease.isNotEmpty);
  }

  void _resetPathFields(_AttemptWork attempt) {
    attempt.path = null;
    attempt.pathHandle = null;
    attempt.leaseId = null;
    attempt.remoteHost = null;
    attempt.remotePort = null;
    attempt.reversePort = null;
    attempt.managedStreamId = null;
    attempt.expiresAtMs = null;
    attempt.localReady = false;
    attempt.remoteReady = false;
    attempt.acceptReceived = false;
    attempt.acceptSent = false;
    attempt.readySent = false;
    attempt.proposeSent = false;
    attempt.linkOpenRequested = false;
    attempt.grantSent = false;
    attempt.grantReceived = false;
    attempt.ticket = null;
    attempt.grantDeadlineMs = null;
    attempt.bindDeadlineMs = null;
    attempt.pathDeadlineMs = null;
    attempt.systemAuthExtended = false;
    attempt.bindingLocked = false;
    attempt.prepareStarted = false;
    attempt.bindQueryUsed = false;
    attempt.waitingForRelease = false;
    attempt.releasingHandle = null;
    attempt.releasingPathEpoch = null;
    attempt.releasingPath = null;
    attempt.releasingFailure = null;
    attempt.releasingKey = null;
    attempt.releasingLocalReleased = false;
    attempt.releasingPeerReleased = false;
    attempt.releasingPeerHadResource = false;
    attempt.releasingReleasedSent = false;
    attempt.releasingAdvanced = false;
    attempt.releaseDeadlineMs = null;
    attempt.awaitProposeDeadlineMs = null;
    attempt.pendingAdvance = false;
    attempt.linkParametersReceived = false;
  }

  void _advancePath(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs, {bool peerAbortSent = false}) {
    if (attempt.terminal || attempt.cancelling) return;
    if (!attempt.isSender) return;
    if (attempt.waitingForRelease) return;
    NearbyPath? next;
    for (final path in attempt.pathOrder) {
      if (!attempt.triedPaths.contains(path)) {
        next = path;
        break;
      }
    }
    int? hotspotHost;
    if (next == NearbyPath.hotspot) {
      hotspotHost = _initialHotspotHostRole(attempt);
    } else if (next == null && attempt.pathOrder.contains(NearbyPath.hotspot)) {
      // Both ends may be able to host. If the first host failed to bring up
      // the AP (for example OEM hotspot restrictions), retry the same path
      // once with the peer as host instead of failing the whole attempt.
      final alternate = _alternateHotspotHostRole(attempt);
      if (alternate != 0) {
        next = NearbyPath.hotspot;
        hotspotHost = alternate;
      }
    }
    if (next == null) {
      _failAttempt(attempt, _finalFailure(attempt), effects, nowMs, sendAbort: !peerAbortSent);
      return;
    }

    if (attempt.triedPaths.isNotEmpty) {
      attempt.pathEpoch += 1;
    }
    _clearPeerReleasedReceipts(attempt);
    _resetPathFields(attempt);
    attempt.path = next;
    if (!attempt.triedPaths.contains(next)) {
      attempt.triedPaths.add(next);
    }
    if (next == NearbyPath.hotspot) {
      final host = hotspotHost ?? _initialHotspotHostRole(attempt);
      attempt.hotspotHostRole = host;
      attempt.hotspotHostsTried.add(host);
    }
    attempt.phase = NearbyPhase.linking;

    if (next == NearbyPath.lan) {
      final fingerprint = attempt.peerFingerprint;
      if (fingerprint == null) {
        _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs, sendAbort: false);
        return;
      }
      final lan = attempt.lanResult;
      _commitTarget(
        attempt,
        NearbySessionTarget(
          attemptId: attempt.attemptId,
          rid: attempt.rid,
          peerFingerprint: fingerprint,
          path: NearbyPath.lan,
          localRole: attempt.localRole,
          leaseId: '',
          remoteHost: lan?.host,
          remotePort: lan?.port,
          reversePort: null,
          managedStreamId: null,
          pathEpoch: attempt.pathEpoch,
          expiresAtMs: null,
        ),
        effects,
      );
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.ready,
          pathEpoch: attempt.pathEpoch,
          path: NearbyPath.lan,
        ),
      );
      return;
    }

    final stageDeadline = _cappedDeadline(attempt, nowMs, _linkBudgetMs(next));
    if (stageDeadline <= nowMs) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }
    attempt.pathDeadlineMs = stageDeadline;
    attempt.proposeSent = true;
    effects.add(
      SendControlEffect(
        attemptId: attempt.attemptId,
        type: NearbyControlType.propose,
        pathEpoch: attempt.pathEpoch,
        path: next,
        hotspotHostRole: next == NearbyPath.hotspot ? attempt.hotspotHostRole : null,
      ),
    );
  }

  NearbyFailure _finalFailure(_AttemptWork attempt) {
    if (attempt.pathFailures.isNotEmpty) {
      return attempt.pathFailures.values.last;
    }
    return NearbyFailure.noSharedPath;
  }

  void _onPathProposed(PathProposedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (!attempt.bothConfirmed) return;
    if (!attempt.isReceiver) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (event.pathEpoch < attempt.pathEpoch) {
      // Never silently drop a stale proposal: tell the peer this epoch is gone.
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.unavailable,
          pathEpoch: event.pathEpoch,
          path: event.path,
          failure: NearbyFailure.busy,
          reason: 'staleEpoch',
        ),
      );
      return;
    }
    if (attempt.waitingForRelease) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.unavailable,
          pathEpoch: event.pathEpoch,
          path: event.path,
          failure: NearbyFailure.busy,
          reason: 'busy',
        ),
      );
      return;
    }
    if (_pendingReleases.isNotEmpty) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.unavailable,
          pathEpoch: event.pathEpoch,
          path: event.path,
          failure: NearbyFailure.busy,
          reason: 'busy',
        ),
      );
      return;
    }
    if (attempt.targetCommitted || attempt.bindingLocked) {
      if (event.pathEpoch == attempt.pathEpoch && attempt.path == event.path && attempt.acceptSent) {
        _resendAccept(attempt, event, effects);
        return;
      }
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.path != null && attempt.path == event.path && attempt.pathEpoch == event.pathEpoch && attempt.acceptSent) {
      _resendAccept(attempt, event, effects);
      return;
    }
    if (attempt.path != null) {
      // A new proposal while a path is still active violates release-before-advance.
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    int? proposedHost;
    if (event.path == NearbyPath.hotspot) {
      proposedHost = event.hotspotHostRole ?? _initialHotspotHostRole(attempt);
      if (!_hotspotHostEligible(attempt, proposedHost) || attempt.hotspotHostsTried.contains(proposedHost)) {
        attempt.pathEpoch = event.pathEpoch;
        effects.add(
          SendControlEffect(
            attemptId: attempt.attemptId,
            type: NearbyControlType.unavailable,
            pathEpoch: event.pathEpoch,
            path: event.path,
            failure: NearbyFailure.unsupported,
            reason: 'alreadyTried',
          ),
        );
        return;
      }
    } else if (attempt.triedPaths.contains(event.path)) {
      attempt.pathEpoch = event.pathEpoch;
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.unavailable,
          pathEpoch: event.pathEpoch,
          path: event.path,
          failure: NearbyFailure.unsupported,
          reason: 'alreadyTried',
        ),
      );
      return;
    }
    if (!attempt.pathOrder.contains(event.path)) {
      attempt.pathFailures[event.path] = NearbyFailure.unsupported;
      attempt.pathEpoch = event.pathEpoch;
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.unavailable,
          pathEpoch: event.pathEpoch,
          path: event.path,
          failure: NearbyFailure.unsupported,
          reason: NearbyFailure.unsupported.wireName,
        ),
      );
      return;
    }

    _resetPathFields(attempt);
    attempt.path = event.path;
    if (!attempt.triedPaths.contains(event.path)) {
      attempt.triedPaths.add(event.path);
    }
    if (event.path == NearbyPath.hotspot) {
      final host = proposedHost ?? _initialHotspotHostRole(attempt);
      attempt.hotspotHostRole = host;
      attempt.hotspotHostsTried.add(host);
    }
    attempt.pathEpoch = event.pathEpoch;
    attempt.awaitProposeDeadlineMs = null;
    attempt.phase = NearbyPhase.linking;
    attempt.acceptSent = true;
    final stageDeadline = _cappedDeadline(attempt, nowMs, _linkBudgetMs(event.path));
    if (stageDeadline <= nowMs) {
      _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
      return;
    }
    attempt.pathDeadlineMs = stageDeadline;
    final handle = _handleFor(attempt.attemptId, event.path, event.pathEpoch);
    attempt.pathHandle = handle;
    attempt.linkOpenRequested = true;
    effects.add(
      SendControlEffect(
        attemptId: attempt.attemptId,
        type: NearbyControlType.accept,
        pathEpoch: event.pathEpoch,
        path: event.path,
      ),
    );
    _ensureEntranceRestricted(effects, 'openPath');
    effects.add(
      OpenPathEffect(
        attemptId: attempt.attemptId,
        path: event.path,
        pathEpoch: event.pathEpoch,
        pathHandle: handle,
        localRole: attempt.localRole,
        deadlineMs: attempt.pathDeadlineMs!,
      ),
    );
  }

  void _resendAccept(_AttemptWork attempt, PathProposedEvent event, List<NearbyEffect> effects) {
    // A duplicate Propose means the peer did not receive our Accept; resend it
    // idempotently instead of silently ignoring the negotiation message.
    effects.add(
      SendControlEffect(
        attemptId: attempt.attemptId,
        type: NearbyControlType.accept,
        pathEpoch: event.pathEpoch,
        path: event.path,
      ),
    );
  }

  void _onPathAccepted(PathAcceptedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (!attempt.bothConfirmed) return;
    if (!attempt.isSender) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (event.pathEpoch < attempt.pathEpoch) return;
    if (attempt.targetCommitted || attempt.bindingLocked) return;
    if (attempt.path == null || event.pathEpoch != attempt.pathEpoch || event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.acceptReceived || attempt.acceptSent) return;
    attempt.acceptReceived = true;
    final handle = _handleFor(attempt.attemptId, event.path, event.pathEpoch);
    attempt.pathHandle = handle;
    attempt.linkOpenRequested = true;
    final deadline = attempt.pathDeadlineMs ?? (nowMs + _linkBudgetMs(event.path));
    attempt.pathDeadlineMs = deadline;
    _ensureEntranceRestricted(effects, 'openPath');
    effects.add(
      OpenPathEffect(
        attemptId: attempt.attemptId,
        path: event.path,
        pathEpoch: event.pathEpoch,
        pathHandle: handle,
        localRole: attempt.localRole,
        deadlineMs: deadline,
      ),
    );
  }

  void _onPathUnavailable(PathUnavailableEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (!attempt.bothConfirmed) return;
    if (!attempt.isSender) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (event.pathEpoch < attempt.pathEpoch) return;
    if (attempt.targetCommitted) return;
    if (attempt.path == null || event.pathEpoch != attempt.pathEpoch || event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.bindingLocked) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs);
      return;
    }
    _handlePathFailure(attempt, event.failure, effects, nowMs, notifyPeer: false);
  }

  int _initialHotspotHostRole(_AttemptWork attempt) {
    final receiverCaps = attempt.isSender ? attempt.remoteCapabilities : attempt.localCapabilities;
    final senderCaps = attempt.isSender ? attempt.localCapabilities : attempt.remoteCapabilities;
    if ((receiverCaps & kCapHostHotspot) != 0 && (senderCaps & kCapJoinHotspot) != 0) {
      return kRoleReceive;
    }
    if ((senderCaps & kCapHostHotspot) != 0 && (receiverCaps & kCapJoinHotspot) != 0) {
      return kRoleSend;
    }
    return kRoleReceive;
  }

  bool _hotspotHostEligible(_AttemptWork attempt, int hostRole) {
    final receiverCaps = attempt.isSender ? attempt.remoteCapabilities : attempt.localCapabilities;
    final senderCaps = attempt.isSender ? attempt.localCapabilities : attempt.remoteCapabilities;
    if (hostRole == kRoleReceive) {
      return (receiverCaps & kCapHostHotspot) != 0 && (senderCaps & kCapJoinHotspot) != 0;
    }
    if (hostRole == kRoleSend) {
      return (senderCaps & kCapHostHotspot) != 0 && (receiverCaps & kCapJoinHotspot) != 0;
    }
    return false;
  }

  int _alternateHotspotHostRole(_AttemptWork attempt) {
    final current = attempt.hotspotHostRole != 0 ? attempt.hotspotHostRole : _initialHotspotHostRole(attempt);
    final other = current == kRoleReceive ? kRoleSend : (current == kRoleSend ? kRoleReceive : 0);
    if (other == 0 || attempt.hotspotHostsTried.contains(other)) return 0;
    return _hotspotHostEligible(attempt, other) ? other : 0;
  }

  int _hotspotHostRole(_AttemptWork attempt) {
    if (attempt.hotspotHostRole != 0) return attempt.hotspotHostRole;
    return _initialHotspotHostRole(attempt);
  }

  void _onLinkParametersReceived(LinkParametersReceivedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (!attempt.bothConfirmed) return;
    if (event.pathEpoch < attempt.pathEpoch) return;
    if (attempt.path == null || event.pathEpoch != attempt.pathEpoch || event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    final int expectedSenderRole;
    switch (event.path) {
      case NearbyPath.aware:
        expectedSenderRole = kRoleReceive;
      case NearbyPath.hotspot:
        expectedSenderRole = _hotspotHostRole(attempt);
      case NearbyPath.direct:
        if ((attempt.remoteCapabilities & attempt.localCapabilities & kCapDirectGroup) == 0) {
          _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
          return;
        }
        expectedSenderRole = kRoleReceive;
      case NearbyPath.lan || NearbyPath.appleP2p:
        _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
        return;
    }
    final peerRole = attempt.isSender ? kRoleReceive : kRoleSend;
    if (peerRole != expectedSenderRole) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    attempt.linkParametersReceived = true;
  }

  void _onPathReady(PathReadyEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (!attempt.bothConfirmed) return;
    if (event.path == NearbyPath.lan) {
      if (!attempt.isReceiver || attempt.targetCommitted) return;
      if (attempt.path != null && attempt.path != NearbyPath.lan) {
        _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
        return;
      }
      if (event.pathEpoch < attempt.pathEpoch) return;
      final fingerprint = attempt.peerFingerprint;
      if (fingerprint == null) {
        _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs, sendAbort: false);
        return;
      }
      attempt.path = NearbyPath.lan;
      attempt.pathEpoch = event.pathEpoch;
      attempt.phase = NearbyPhase.linking;
      if (!attempt.triedPaths.contains(NearbyPath.lan)) {
        attempt.triedPaths.add(NearbyPath.lan);
      }
      if (event.port != null) attempt.remotePort = event.port;
      if (event.reversePort != null) attempt.reversePort = event.reversePort;
      if (event.address != null) attempt.remoteHost = event.address;
      final target = NearbySessionTarget(
        attemptId: attempt.attemptId,
        rid: attempt.rid,
        peerFingerprint: fingerprint,
        path: NearbyPath.lan,
        localRole: kRoleReceive,
        leaseId: '',
        remoteHost: null,
        remotePort: null,
        reversePort: null,
        managedStreamId: null,
        pathEpoch: event.pathEpoch,
        expiresAtMs: null,
      );
      _commitTarget(attempt, target, effects);
      // LAN handoff acknowledgement: the sender's verified endpoint is already
      // frozen in the committed target. The ordinary v2 receive session owns
      // everything after this, so the nearby attempt can end immediately.
      if (attempt.peerFingerprint != null || attempt.controlTransportId != null) {
        effects.add(
          SendControlEffect(
            attemptId: attempt.attemptId,
            type: NearbyControlType.ready,
            pathEpoch: event.pathEpoch,
            path: NearbyPath.lan,
            reason: 'lanHandoff',
          ),
        );
        effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: attempt.controlTransportId));
      }
      _clearAttemptLanCache(attempt.attemptId);
      _clearPendingArbitration();
      _detachActiveRelease(attempt);
      _clearAttemptRuntimeState(attempt);
      attempt.handoffCompleted = true;
      attempt.targetCommitted = false;
      attempt.terminal = true;
      attempt.phase = NearbyPhase.ready;
      attempt.failure = null;
      attempt.attemptDeadlineMs = null;
      attempt.pathDeadlineMs = null;
      attempt.awaitProposeDeadlineMs = null;
      _target = null;
      _activeAttempt = null;
      _lastTerminalAttempt = attempt;
      effects.add(AttemptHandedOffEffect(attemptId: attempt.attemptId, path: NearbyPath.lan, target: target));
      _maybeEndEntranceRestriction(effects, 'lanHandoff');
      return;
    }
    if (event.pathEpoch < attempt.pathEpoch) return;
    if (attempt.path == null || event.pathEpoch != attempt.pathEpoch || event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (event.port != null && event.port == 0) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    attempt.remoteReady = true;
    if (event.port != null) attempt.remotePort = event.port;
    if (event.reversePort != null) attempt.reversePort = event.reversePort;
    if (event.address != null) attempt.remoteHost = event.address;
    if (event.streamId != null) attempt.managedStreamId = event.streamId;
    _maybeGrantOrBind(attempt, effects, nowMs);
  }

  void _onPathGranted(PathGrantedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (!attempt.bothConfirmed) return;
    if (event.pathEpoch < attempt.pathEpoch) return;
    if (!attempt.isSender) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.targetCommitted) return;
    if (attempt.path == null || event.pathEpoch != attempt.pathEpoch) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.grantReceived) return;
    final ticket = event.ticket;
    final ticketBytes = tryDecodeNearbyBase64Url(ticket);
    if (ticketBytes == null || ticketBytes.length != 32) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    var expiresIn = event.expiresInMs ?? kNearbyTicketTtlMs;
    if (expiresIn <= 0) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (expiresIn > kNearbyTicketTtlMs) expiresIn = kNearbyTicketTtlMs;
    final remaining = _remainingLinkMs(attempt, nowMs);
    if (remaining != null) {
      if (remaining <= 0) {
        _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
        return;
      }
      if (expiresIn > remaining) expiresIn = remaining;
    }
    attempt.ticket = ticket;
    attempt.grantReceived = true;
    attempt.grantDeadlineMs = nowMs + expiresIn;
    _maybeGrantOrBind(attempt, effects, nowMs);
  }

  void _maybeGrantOrBind(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (attempt.path == null || attempt.path == NearbyPath.lan) return;

    if (attempt.isReceiver) {
      if (attempt.localReady && attempt.remoteReady && !attempt.grantSent && !attempt.bindingLocked) {
        final remaining = _remainingLinkMs(attempt, nowMs);
        if (remaining != null && remaining <= 0) {
          _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
          return;
        }
        var expiresIn = kNearbyTicketTtlMs;
        if (remaining != null && remaining < expiresIn) expiresIn = remaining;
        final ticket = newNearbyTicket(_random);
        attempt.ticket = ticket;
        attempt.grantSent = true;
        attempt.grantDeadlineMs = nowMs + expiresIn;
        attempt.phase = NearbyPhase.binding;
        attempt.pathDeadlineMs = null;
        effects.add(
          SendControlEffect(
            attemptId: attempt.attemptId,
            type: NearbyControlType.grant,
            pathEpoch: attempt.pathEpoch,
            path: attempt.path,
            ticket: ticket,
            expiresInMs: expiresIn,
          ),
        );
      }
      return;
    }

    if (attempt.localReady && attempt.grantReceived && !attempt.bindingLocked && attempt.ticket != null) {
      final grantDeadline = attempt.grantDeadlineMs;
      if (grantDeadline != null && nowMs >= grantDeadline) {
        _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
        return;
      }
      attempt.bindingLocked = true;
      attempt.phase = NearbyPhase.binding;
      attempt.pathDeadlineMs = null;
      attempt.bindDeadlineMs = _cappedDeadline(attempt, nowMs, kNearbyBindTimeoutMs);
      var expiresIn = grantDeadline == null ? kNearbyTicketTtlMs : grantDeadline - nowMs;
      if (expiresIn <= 0) {
        _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
        return;
      }
      if (expiresIn > kNearbyTicketTtlMs) expiresIn = kNearbyTicketTtlMs;
      final linkRemaining = _remainingLinkMs(attempt, nowMs);
      if (linkRemaining != null) {
        if (linkRemaining <= 0) {
          _failAttempt(attempt, NearbyFailure.timeout, effects, nowMs);
          return;
        }
        if (expiresIn > linkRemaining) expiresIn = linkRemaining;
      }
      attempt.grantDeadlineMs = null;
      effects.add(
        BeginBindEffect(
          attemptId: attempt.attemptId,
          path: attempt.path!,
          pathEpoch: attempt.pathEpoch,
          pathHandle: attempt.pathHandle ?? _handleFor(attempt.attemptId, attempt.path!, attempt.pathEpoch),
          leaseId: attempt.leaseId,
          ticket: attempt.ticket,
          expiresInMs: expiresIn,
        ),
      );
    }
  }

  void _onPathAborted(PathAbortedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (!attempt.bothConfirmed) return;
    if (event.pathEpoch != null && event.pathEpoch! < attempt.pathEpoch) {
      _acknowledgeStaleAbort(attempt, event, effects);
      return;
    }
    if (attempt.waitingForRelease) {
      // Duplicate/overlapping Abort for the epoch already being released:
      // make sure the peer still gets a Released receipt, never drop silently.
      final key = attempt.releasingKey;
      final record = key == null ? null : _pendingReleases[key];
      if (record != null &&
          record.localConfirmed &&
          !record.releasedSent &&
          (event.pathEpoch == null || event.pathEpoch == attempt.releasingPathEpoch)) {
        _sendReleasedForRecord(attempt, record, effects);
      }
      return;
    }
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs, sendAbort: false);
      return;
    }
    if (attempt.path == null) {
      // Both sides confirmed and the peer aborted before any path was chosen.
      _failAttempt(attempt, event.failure, effects, nowMs, sendAbort: false);
      return;
    }
    if (event.path != null && event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs, sendAbort: false);
      return;
    }
    if (event.failure.isTerminal) {
      _failAttempt(attempt, event.failure, effects, nowMs, sendAbort: false);
      return;
    }
    if (attempt.targetCommitted) {
      _failAttempt(attempt, NearbyFailure.networkUnavailable, effects, nowMs, sendAbort: false);
      return;
    }
    if (attempt.bindingLocked) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs, sendAbort: false);
      return;
    }
    _handlePathFailure(attempt, event.failure, effects, nowMs, notifyPeer: false, peerInitiated: true);
  }

  void _acknowledgeStaleAbort(_AttemptWork attempt, PathAbortedEvent event, List<NearbyEffect> effects) {
    final epoch = event.pathEpoch;
    if (epoch == null) return;
    final record = _findReleaseRecordForAttempt(attempt, epoch);
    if (record != null) {
      if (record.localConfirmed && !record.releasedSent) {
        record.releasedSent = true;
        effects.add(
          SendControlEffect(
            attemptId: attempt.attemptId,
            type: NearbyControlType.released,
            pathEpoch: epoch,
            path: event.path ?? record.path,
            failure: record.failure ?? event.failure,
            reason: (record.failure ?? event.failure).wireName,
          ),
        );
      }
      if (!record.active && record.localConfirmed) {
        _pendingReleases.remove(record.key);
        _maybeEndEntranceRestriction(effects, 'staleAbortReleased');
      }
      return;
    }
    // This side never opened the stale epoch, but the peer may still be
    // waiting for our Released receipt before it can advance.
    final key = _epochKey(attempt.attemptId, epoch);
    if (_staleReleaseAcks.add(key)) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.released,
          pathEpoch: epoch,
          path: event.path,
          failure: event.failure,
          reason: event.failure.wireName,
        ),
      );
    }
  }

  void _onReleasedReceived(ReleasedReceivedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) {
      _handleReleasedForInactiveAttempt(event, effects);
      return;
    }
    if (!attempt.bothConfirmed) return;
    if (attempt.waitingForRelease) {
      if (event.pathEpoch != null && attempt.releasingPathEpoch != null && event.pathEpoch != attempt.releasingPathEpoch) {
        // Out-of-order/old epoch release receipt: clean that epoch's record
        // without disturbing the epoch currently being released.
        _recordPeerReleasedReceipt(attempt, event, effects);
        return;
      }
      attempt.releasingPeerReleased = true;
      final key = attempt.releasingKey;
      if (key != null) {
        final record = _pendingReleases[key];
        if (record != null) record.peerReleased = true;
      }
      _maybeFinishReleaseWait(attempt, effects, nowMs);
      return;
    }
    final matchesCurrent = attempt.path != null && (event.pathEpoch == null || event.pathEpoch == attempt.pathEpoch);
    if (matchesCurrent) {
      if (attempt.targetCommitted) {
        _failAttempt(attempt, NearbyFailure.networkUnavailable, effects, nowMs, sendAbort: false);
        return;
      }
      if (attempt.bindingLocked) {
        _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs, sendAbort: false);
        return;
      }
    }
    // Remember early/out-of-order receipts per path epoch. A Released may
    // arrive before the local failure handler entered the release wait.
    _recordPeerReleasedReceipt(attempt, event, effects);
  }

  void _handleReleasedForInactiveAttempt(ReleasedReceivedEvent event, List<NearbyEffect> effects) {
    var record = _findReleaseRecord(attemptId: event.attemptId, pathEpoch: event.pathEpoch);
    if (record == null && event.attemptId == null && event.pathEpoch != null) {
      for (final item in _pendingReleases.values) {
        if (item.pathEpoch == event.pathEpoch) {
          record = item;
          break;
        }
      }
    }
    if (record == null) return;
    record.peerReleased = true;
    if (record.localConfirmed) {
      _pendingReleases.remove(record.key);
      _maybeEndEntranceRestriction(effects, 'peerReleased');
    }
  }

  void _recordPeerReleasedReceipt(_AttemptWork attempt, ReleasedReceivedEvent event, List<NearbyEffect> effects) {
    final epoch = event.pathEpoch;
    if (epoch == null) return;
    final record = _findReleaseRecordForAttempt(attempt, epoch);
    if (record != null) {
      record.peerReleased = true;
      if (!record.active && record.localConfirmed) {
        _pendingReleases.remove(record.key);
        _maybeEndEntranceRestriction(effects, 'peerReleased');
      }
      return;
    }
    if (epoch < attempt.pathEpoch) return;
    _peerReleasedReceipts[_epochKey(attempt.attemptId, epoch)] = true;
  }

  void _handlePathFailure(
    _AttemptWork attempt,
    NearbyFailure failure,
    List<NearbyEffect> effects,
    int nowMs, {
    bool notifyPeer = true,
    bool forceRetryable = false,
    bool peerInitiated = false,
    String? skipReason,
  }) {
    if (attempt.terminal || attempt.cancelling || attempt.waitingForRelease) return;
    final failedPath = attempt.path;
    final failedEpoch = attempt.pathEpoch;
    if (failedPath != null && failedPath != NearbyPath.lan) {
      if (skipReason == null) attempt.pathFailures[failedPath] = failure;
    }
    if (failedPath != null && skipReason != null) {
      attempt.pathSkipReasons[failedPath] = skipReason;
    }
    if (!forceRetryable && failure.isTerminal) {
      _failAttempt(attempt, failure, effects, nowMs, sendAbort: notifyPeer);
      return;
    }
    if (notifyPeer && (attempt.peerVerified || attempt.controlTransportId != null)) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.abort,
          pathEpoch: failedEpoch,
          path: failedPath,
          failure: failure,
          reason: failure.wireName,
        ),
      );
    }
    final handle = attempt.pathHandle;
    final leaseId = attempt.leaseId;
    final hasLocalResource = (handle != null && handle.isNotEmpty) || (leaseId != null && leaseId.isNotEmpty);
    final peerMayHoldResource = attempt.isSender
        ? (attempt.acceptReceived || attempt.linkOpenRequested)
        : (attempt.acceptSent || attempt.linkOpenRequested);
    // A peer Abort may target an epoch whose Accept we never received; the
    // peer can still hold a resource, so the release handshake must run even
    // without a local handle.
    if (hasLocalResource || peerInitiated || peerMayHoldResource) {
      _beginActiveRelease(
        attempt,
        effects,
        nowMs,
        failure: failure,
        peerInitiated: peerInitiated,
        peerMayHoldResource: peerMayHoldResource,
      );
      _maybeFinishReleaseWait(attempt, effects, nowMs);
      return;
    }
    if (attempt.isSender) {
      _advancePath(attempt, effects, nowMs, peerAbortSent: notifyPeer || skipReason != null);
    } else {
      _resetPathFields(attempt);
      attempt.phase = NearbyPhase.linking;
      attempt.awaitProposeDeadlineMs = nowMs + kNearbyLinkTimeoutMs;
    }
  }

  _PendingReleaseRecord _beginActiveRelease(
    _AttemptWork attempt,
    List<NearbyEffect> effects,
    int nowMs, {
    required NearbyFailure failure,
    required bool peerInitiated,
    required bool peerMayHoldResource,
  }) {
    final epoch = attempt.pathEpoch;
    final handle = attempt.pathHandle;
    final leaseId = attempt.leaseId;
    final peerHadResource = peerInitiated || peerMayHoldResource;
    final earlyPeerReleased = _consumePeerReleasedReceipt(attempt, epoch);
    final record = _emitRelease(
      effects,
      attemptId: attempt.attemptId,
      pathEpoch: epoch,
      pathHandle: handle,
      leaseId: leaseId,
      reason: failure.wireName,
      nowMs: nowMs,
      waitPeer: peerHadResource,
      peerHadResource: peerHadResource,
      path: attempt.path,
      failure: failure,
    );
    if (earlyPeerReleased) record.peerReleased = true;
    record.active = true;
    attempt.waitingForRelease = true;
    attempt.releasingHandle = handle;
    attempt.releasingPathEpoch = epoch;
    attempt.releasingPath = attempt.path;
    attempt.releasingFailure = failure;
    attempt.releasingKey = record.key;
    attempt.releasingLocalReleased = record.localConfirmed;
    attempt.releasingPeerReleased = record.peerReleased;
    attempt.releasingPeerHadResource = record.waitPeer;
    attempt.releasingReleasedSent = record.releasedSent;
    attempt.releasingAdvanced = false;
    attempt.releaseDeadlineMs = record.deadlineMs;
    attempt.localReady = false;
    attempt.remoteReady = false;
    attempt.pathDeadlineMs = null;
    attempt.grantDeadlineMs = null;
    attempt.bindDeadlineMs = null;
    attempt.awaitProposeDeadlineMs = null;
    if (record.localConfirmed && !record.releasedSent && record.waitPeer) {
      _sendReleasedForRecord(attempt, record, effects);
    }
    return record;
  }

  void _sendReleasedForRecord(_AttemptWork attempt, _PendingReleaseRecord record, List<NearbyEffect> effects) {
    if (record.releasedSent) return;
    record.releasedSent = true;
    if (attempt.waitingForRelease && attempt.releasingKey == record.key) {
      attempt.releasingReleasedSent = true;
    }
    effects.add(
      SendControlEffect(
        attemptId: attempt.attemptId,
        type: NearbyControlType.released,
        pathEpoch: record.pathEpoch ?? attempt.pathEpoch,
        path: record.path ?? attempt.releasingPath ?? attempt.path,
        failure: record.failure ?? attempt.releasingFailure,
        reason: (record.failure ?? attempt.releasingFailure)?.wireName,
      ),
    );
  }

  _PendingReleaseRecord _emitRelease(
    List<NearbyEffect> effects, {
    required String? attemptId,
    required int? pathEpoch,
    required String? pathHandle,
    required String? leaseId,
    required String reason,
    int? nowMs,
    bool waitPeer = false,
    bool peerHadResource = false,
    NearbyPath? path,
    NearbyFailure? failure,
  }) {
    final hasLocalResource = (pathHandle != null && pathHandle.isNotEmpty) || (leaseId != null && leaseId.isNotEmpty);
    final key = _releaseKey(attemptId, pathEpoch, pathHandle, leaseId);
    final existing = _pendingReleases[key];
    final _PendingReleaseRecord record;
    if (existing == null) {
      record = _PendingReleaseRecord(
        key: key,
        pathHandle: pathHandle,
        leaseId: leaseId,
        attemptId: attemptId,
        pathEpoch: pathEpoch,
        path: path,
        failure: failure,
        localConfirmed: !hasLocalResource,
        deadlineMs: nowMs == null ? null : nowMs + _releaseTimeoutMs,
        waitPeer: waitPeer || peerHadResource,
        peerHadResource: peerHadResource || waitPeer,
      );
      _pendingReleases[key] = record;
    } else {
      record = existing
        ..waitPeer = existing.waitPeer || waitPeer || peerHadResource
        ..peerHadResource = existing.peerHadResource || peerHadResource || waitPeer
        ..deadlineMs ??= (nowMs == null ? null : nowMs + _releaseTimeoutMs);
      record.pathHandle ??= pathHandle;
      record.leaseId ??= leaseId;
      record.path ??= path;
      record.failure ??= failure;
    }
    if (hasLocalResource && !record.releaseRequested) {
      record.releaseRequested = true;
      effects.add(
        ReleasePathEffect(
          attemptId: attemptId,
          pathEpoch: pathEpoch,
          pathHandle: pathHandle,
          leaseId: leaseId,
          reason: reason,
        ),
      );
    }
    return record;
  }

  String _releaseKey(String? attemptId, int? pathEpoch, String? pathHandle, String? leaseId) {
    if (attemptId != null && attemptId.isNotEmpty && pathEpoch != null) return 'epoch:$attemptId:$pathEpoch';
    if (pathHandle != null && pathHandle.isNotEmpty) return 'handle:$pathHandle';
    if (leaseId != null && leaseId.isNotEmpty) return 'lease:$leaseId';
    return 'attempt:${attemptId ?? ''}:${pathEpoch ?? -1}';
  }

  String _epochKey(String attemptId, int epoch) => '$attemptId:$epoch';

  _PendingReleaseRecord? _findReleaseRecord({String? attemptId, int? pathEpoch, String? pathHandle, String? leaseId}) {
    if (pathHandle != null && pathHandle.isNotEmpty) {
      for (final record in _pendingReleases.values) {
        if (record.pathHandle == pathHandle) return record;
      }
    }
    if (leaseId != null && leaseId.isNotEmpty) {
      for (final record in _pendingReleases.values) {
        if (record.leaseId == leaseId) return record;
      }
    }
    if (attemptId != null && attemptId.isNotEmpty) {
      for (final record in _pendingReleases.values) {
        if (record.attemptId != attemptId) continue;
        if (pathEpoch != null && record.pathEpoch != null && record.pathEpoch != pathEpoch) continue;
        return record;
      }
    }
    return null;
  }

  _PendingReleaseRecord? _findReleaseRecordForAttempt(_AttemptWork attempt, int? pathEpoch) {
    for (final record in _pendingReleases.values) {
      final idMatches = record.attemptId == attempt.attemptId || (record.attemptId != null && attempt.aliasAttemptIds.contains(record.attemptId));
      if (!idMatches) continue;
      if (pathEpoch != null && record.pathEpoch != null && record.pathEpoch != pathEpoch) continue;
      return record;
    }
    return null;
  }

  bool _consumePeerReleasedReceipt(_AttemptWork attempt, int epoch) {
    var found = _peerReleasedReceipts.remove(_epochKey(attempt.attemptId, epoch)) ?? false;
    for (final alias in attempt.aliasAttemptIds) {
      if (_peerReleasedReceipts.remove(_epochKey(alias, epoch)) ?? false) found = true;
    }
    return found;
  }

  void _clearPeerReleasedReceipts(_AttemptWork attempt) {
    _peerReleasedReceipts.removeWhere((key, _) {
      if (key.startsWith('${attempt.attemptId}:')) return true;
      for (final alias in attempt.aliasAttemptIds) {
        if (key.startsWith('$alias:')) return true;
      }
      return false;
    });
  }

  void _clearAttemptRuntimeState(_AttemptWork attempt) {
    _clearPeerReleasedReceipts(attempt);
    _staleReleaseAcks.removeWhere((key) {
      if (key.startsWith('${attempt.attemptId}:')) return true;
      for (final alias in attempt.aliasAttemptIds) {
        if (key.startsWith('$alias:')) return true;
      }
      return false;
    });
    attempt.awaitProposeDeadlineMs = null;
    attempt.attemptDeadlineMs = null;
  }

  void _detachActiveRelease(_AttemptWork attempt) {
    final key = attempt.releasingKey;
    if (key == null) return;
    final record = _pendingReleases[key];
    if (record != null) record.active = false;
  }

  // ---------------------------------------------------------------------------
  // Local link / bind callbacks
  // ---------------------------------------------------------------------------

  void _onLinkReady(LinkReadyEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _activeAttempt;
    final handle = event.pathHandle;
    if (handle.isEmpty) return;
    final matches =
        attempt != null &&
        !attempt.terminal &&
        !attempt.waitingForRelease &&
        attempt.pathHandle == handle &&
        (event.attemptId == null || event.attemptId == attempt.attemptId) &&
        (event.pathEpoch == null || event.pathEpoch == attempt.pathEpoch) &&
        (event.path == null || attempt.path == null || event.path == attempt.path);
    if (!matches) {
      effects.add(
        ReleasePathEffect(
          pathHandle: handle,
          leaseId: event.leaseId,
          pathEpoch: event.pathEpoch,
          reason: 'stale',
        ),
      );
      return;
    }
    if (attempt.localReady) return;
    if (event.path != null && attempt.path != null && event.path != attempt.path) {
      _failAttempt(attempt, NearbyFailure.protocolError, effects, nowMs);
      return;
    }
    if (attempt.path == null || !attempt.linkOpenRequested || attempt.path == NearbyPath.lan) {
      effects.add(ReleasePathEffect(pathHandle: handle, leaseId: event.leaseId, pathEpoch: event.pathEpoch, reason: 'stale'));
      return;
    }
    if (event.leaseId != null && event.leaseId!.isNotEmpty) attempt.leaseId = event.leaseId;
    if (event.remoteHost != null) attempt.remoteHost = event.remoteHost;
    if (event.remotePort != null) attempt.remotePort = event.remotePort;
    if (event.reversePort != null) attempt.reversePort = event.reversePort;
    if (event.managedStreamId != null) attempt.managedStreamId = event.managedStreamId;
    if (event.expiresAtMs != null) attempt.expiresAtMs = event.expiresAtMs;
    attempt.localReady = true;
    if (!attempt.readySent && attempt.path != null) {
      attempt.readySent = true;
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.ready,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
        ),
      );
    }
    _maybeGrantOrBind(attempt, effects, nowMs);
  }

  void _onLinkFailed(LinkFailedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (event.attemptId != null && event.attemptId != attempt.attemptId) return;
    if (attempt.path == null || attempt.path == NearbyPath.lan) return;
    if (event.pathHandle != null) {
      if (attempt.pathHandle == null || event.pathHandle != attempt.pathHandle) return;
    }
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    if (event.path != null && event.path != attempt.path) return;

    if (attempt.targetCommitted) {
      final failure = event.failure == NearbyFailure.linkFailed ? NearbyFailure.networkUnavailable : event.failure;
      _failAttempt(attempt, failure, effects, nowMs);
      return;
    }
    if (attempt.bindingLocked) {
      final failure = event.failure == NearbyFailure.protocolError || event.failure == NearbyFailure.identityMismatch
          ? event.failure
          : NearbyFailure.bindFailed;
      _failAttempt(attempt, failure, effects, nowMs);
      return;
    }
    if (event.failure == NearbyFailure.protocolError || event.failure == NearbyFailure.identityMismatch) {
      _handlePathFailure(attempt, event.failure, effects, nowMs);
      return;
    }
    _handlePathFailure(attempt, event.failure, effects, nowMs, forceRetryable: true);
  }

  void _onPathReleased(PathReleasedEvent event, List<NearbyEffect> effects, int nowMs) {
    var record = _findReleaseRecord(
      attemptId: event.attemptId,
      pathEpoch: event.pathEpoch,
      pathHandle: event.pathHandle,
      leaseId: event.leaseId,
    );
    if (record == null && event.attemptId == null && event.pathHandle.isEmpty && event.pathEpoch != null) {
      final active = _activeAttempt;
      if (active != null && active.waitingForRelease && active.releasingPathEpoch == event.pathEpoch) {
        final key = active.releasingKey;
        if (key != null) record = _pendingReleases[key];
      }
    }
    final attempt = _activeAttempt;
    final matchesActive =
        attempt != null &&
        !attempt.terminal &&
        !attempt.cancelling &&
        attempt.waitingForRelease &&
        ((record != null && record.active && record.key == attempt.releasingKey) ||
            (event.pathHandle.isNotEmpty && attempt.releasingHandle == event.pathHandle) ||
            (event.attemptId != null &&
                event.attemptId == attempt.attemptId &&
                (event.pathEpoch == null || event.pathEpoch == attempt.releasingPathEpoch)) ||
            (event.pathHandle.isEmpty && event.pathEpoch != null && event.pathEpoch == attempt.releasingPathEpoch));
    if (record != null) {
      record.localConfirmed = true;
      if (!matchesActive) {
        _pendingReleases.remove(record.key);
        record = null;
      }
    }
    if (matchesActive) {
      attempt.releasingLocalReleased = true;
      final activeRecord = attempt.releasingKey == null ? null : _pendingReleases[attempt.releasingKey];
      if (activeRecord != null && !activeRecord.releasedSent && attempt.releasingPath != null) {
        _sendReleasedForRecord(attempt, activeRecord, effects);
      } else if (activeRecord == null && !attempt.releasingReleasedSent && attempt.releasingPath != null) {
        attempt.releasingReleasedSent = true;
        effects.add(
          SendControlEffect(
            attemptId: attempt.attemptId,
            type: NearbyControlType.released,
            pathEpoch: attempt.releasingPathEpoch ?? attempt.pathEpoch,
            path: attempt.releasingPath,
            failure: attempt.releasingFailure,
            reason: attempt.releasingFailure?.wireName,
          ),
        );
      }
      _maybeFinishReleaseWait(attempt, effects, nowMs);
      return;
    }
    _maybeEndEntranceRestriction(effects, 'pathReleased');
  }

  void _maybeFinishReleaseWait(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (!attempt.waitingForRelease || attempt.releasingAdvanced) return;
    if (!attempt.releasingLocalReleased) return;
    if (attempt.releasingPeerHadResource && !attempt.releasingPeerReleased) return;
    attempt.releasingAdvanced = true;
    final key = attempt.releasingKey;
    if (key != null) {
      _pendingReleases.remove(key);
    }
    final releasedEpoch = attempt.releasingPathEpoch ?? attempt.pathEpoch;
    final wasSender = attempt.isSender;
    _clearPeerReleasedReceipts(attempt);
    _resetPathFields(attempt);
    attempt.pathEpoch = releasedEpoch;
    attempt.phase = NearbyPhase.linking;
    if (wasSender) {
      _advancePath(attempt, effects, nowMs);
    } else if (!attempt.terminal) {
      attempt.awaitProposeDeadlineMs = nowMs + kNearbyLinkTimeoutMs;
    }
    _maybeEndEntranceRestriction(effects, 'releaseComplete');
  }

  void _onSystemAuthorizationShown(SystemAuthorizationShownEvent event, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.path == null || attempt.path == NearbyPath.lan) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    if (attempt.systemAuthExtended) return;
    attempt.systemAuthExtended = true;
    if (attempt.path == NearbyPath.hotspot) {
      // Hotspot already budgeted the system approval dialog in _linkBudgetMs.
      return;
    }
    attempt.pathDeadlineMs = _cappedDeadline(attempt, attempt.pathDeadlineMs ?? nowMs, kNearbySystemGrantExtraMs);
  }

  void _onBindStarted(BindStartedEvent event, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (!attempt.bothConfirmed || attempt.path == null) return;
    if (attempt.waitingForRelease) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    attempt.bindingLocked = true;
    attempt.grantDeadlineMs = null;
    if (attempt.phase == NearbyPhase.linking) attempt.phase = NearbyPhase.binding;
    attempt.pathDeadlineMs = null;
    if (attempt.isReceiver && attempt.bindDeadlineMs == null) {
      attempt.bindDeadlineMs = _cappedDeadline(attempt, nowMs, kNearbyBindTimeoutMs);
    }
  }

  void _onPrepareStarted(PrepareStartedEvent event) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (!attempt.bothConfirmed || attempt.path == null) return;
    if (attempt.waitingForRelease) return;
    attempt.prepareStarted = true;
    attempt.bindingLocked = true;
    attempt.pathDeadlineMs = null;
  }

  void _onBindSucceeded(BindSucceededEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (attempt.waitingForRelease) return;
    if (attempt.targetCommitted) return;
    if (attempt.path == null) return;
    if (attempt.path == NearbyPath.lan) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    final fingerprint = attempt.peerFingerprint;
    if (fingerprint == null) {
      _failAttempt(attempt, NearbyFailure.identityMismatch, effects, nowMs, sendAbort: false);
      return;
    }
    final leaseId = event.leaseId ?? attempt.leaseId;
    if (leaseId == null || leaseId.isEmpty) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs);
      return;
    }
    attempt.leaseId = leaseId;
    if (event.remoteHost != null) attempt.remoteHost = event.remoteHost;
    if (event.remotePort != null) attempt.remotePort = event.remotePort;
    if (event.reversePort != null) attempt.reversePort = event.reversePort;
    if (event.managedStreamId != null) attempt.managedStreamId = event.managedStreamId;
    if (event.expiresAtMs != null) attempt.expiresAtMs = event.expiresAtMs;

    final target = NearbySessionTarget(
      attemptId: attempt.attemptId,
      rid: attempt.rid,
      peerFingerprint: fingerprint,
      path: attempt.path!,
      localRole: attempt.localRole,
      leaseId: leaseId,
      remoteHost: attempt.remoteHost,
      remotePort: attempt.remotePort,
      reversePort: attempt.reversePort,
      managedStreamId: attempt.managedStreamId,
      pathEpoch: attempt.pathEpoch,
      expiresAtMs: attempt.expiresAtMs,
    );
    _commitTarget(attempt, target, effects);
  }

  void _commitTarget(_AttemptWork attempt, NearbySessionTarget target, List<NearbyEffect> effects) {
    if (attempt.targetCommitted) return;
    attempt.targetCommitted = true;
    attempt.phase = NearbyPhase.ready;
    attempt.failure = null;
    attempt.controlDeadlineMs = null;
    attempt.confirmDeadlineMs = null;
    attempt.pathDeadlineMs = null;
    attempt.grantDeadlineMs = null;
    attempt.bindDeadlineMs = null;
    _target = target;
    effects.add(CommitTargetEffect(target));
  }

  void _onBindFailed(BindFailedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (!attempt.bothConfirmed || attempt.path == null) return;
    if (attempt.waitingForRelease) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    if (event.responseLost) {
      _handleBindResultLost(attempt, effects, nowMs);
      return;
    }
    _failAttempt(attempt, event.failure, effects, nowMs);
  }

  void _onBindResultLost(BindResultLostEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (!attempt.bothConfirmed || attempt.path == null) return;
    if (attempt.waitingForRelease) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    _handleBindResultLost(attempt, effects, nowMs);
  }

  void _handleBindResultLost(_AttemptWork attempt, List<NearbyEffect> effects, int nowMs) {
    if (attempt.isReceiver) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs);
      return;
    }
    if (attempt.bindQueryUsed) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs);
      return;
    }
    final path = attempt.path;
    if (path == null) {
      _failAttempt(attempt, NearbyFailure.bindFailed, effects, nowMs);
      return;
    }
    attempt.bindQueryUsed = true;
    attempt.bindingLocked = true;
    attempt.phase = NearbyPhase.binding;
    attempt.bindDeadlineMs ??= _cappedDeadline(attempt, nowMs, kNearbyBindTimeoutMs);
    effects.add(
      QueryBindResultEffect(
        attemptId: attempt.attemptId,
        path: path,
        pathEpoch: attempt.pathEpoch,
        pathHandle: attempt.pathHandle,
        leaseId: attempt.leaseId,
      ),
    );
  }

  void _onBindQueryFailed(BindQueryFailedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling || attempt.targetCommitted) return;
    if (!attempt.bothConfirmed || attempt.path == null) return;
    if (attempt.waitingForRelease) return;
    if (event.pathEpoch != null && event.pathEpoch != attempt.pathEpoch) return;
    _failAttempt(attempt, event.failure, effects, nowMs);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle: completion, disconnect, cancel, fail
  // ---------------------------------------------------------------------------

  void _onSessionCompleted(SessionCompletedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal) return;
    final completedTarget = _target;
    final completedPath = attempt.path;
    final completedRole = attempt.localRole;
    _clearAttemptLanCache(attempt.attemptId);
    _clearPendingArbitration();
    _detachActiveRelease(attempt);
    _clearAttemptRuntimeState(attempt);
    if (_hasLocalPathResource(attempt)) {
      _emitRelease(
        effects,
        attemptId: attempt.attemptId,
        pathEpoch: attempt.pathEpoch,
        pathHandle: attempt.pathHandle,
        leaseId: attempt.leaseId,
        reason: 'completed',
        nowMs: nowMs,
      );
    }
    if (attempt.peerFingerprint != null || attempt.controlTransportId != null) {
      effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: attempt.controlTransportId));
    }
    attempt.phase = NearbyPhase.ready;
    attempt.failure = null;
    attempt.targetCommitted = false;
    attempt.handoffCompleted = false;
    attempt.terminal = true;
    attempt.attemptDeadlineMs = null;
    _target = null;
    _activeAttempt = null;
    _lastTerminalAttempt = attempt;
    effects.add(
      AttemptCompletedEffect(
        attemptId: attempt.attemptId,
        path: completedPath,
        localRole: completedRole,
        reason: 'sessionCompleted',
        target: completedTarget,
      ),
    );
    _maybeEndEntranceRestriction(effects, 'sessionCompleted');
  }

  void _onControlDisconnected(ControlDisconnectedEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _matchAttempt(event.attemptId);
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    if (event.transportId != null && attempt.controlTransportId != null && event.transportId != attempt.controlTransportId) {
      return;
    }
    if (attempt.targetCommitted) {
      if (event.transportId == null || attempt.controlTransportId == null || attempt.controlTransportId == event.transportId) {
        attempt.controlTransportId = null;
      }
      return;
    }
    _failAttempt(attempt, event.failure, effects, nowMs, sendAbort: false, closeControl: false);
  }

  void _onCancelAttempt(CancelAttemptEvent event, List<NearbyEffect> effects, int nowMs) {
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal) return;
    if (event.attemptId != null && event.attemptId != attempt.attemptId && !attempt.aliasAttemptIds.contains(event.attemptId)) return;
    _cancelActive(effects, nowMs, reason: 'cancelled');
  }

  void _cancelActive(List<NearbyEffect> effects, int nowMs, {required String reason, bool endEntrance = true}) {
    final attempt = _activeAttempt;
    if (attempt == null || attempt.terminal || attempt.cancelling) return;
    _clearAttemptLanCache(attempt.attemptId);
    _clearPendingArbitration();
    _detachActiveRelease(attempt);
    _clearAttemptRuntimeState(attempt);
    attempt.cancelling = true;
    effects.add(BeginCancelEffect(attemptId: attempt.attemptId, reason: reason));
    if (attempt.targetCommitted || _target != null) {
      effects.add(
        CancelTransferEffect(
          attemptId: attempt.attemptId,
          target: _target,
          leaseId: attempt.leaseId,
          reason: reason,
        ),
      );
    }
    if (attempt.peerFingerprint != null || attempt.controlTransportId != null) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.abort,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: NearbyFailure.cancelled,
          reason: reason,
        ),
      );
    }
    if (attempt.pathHandle != null || attempt.leaseId != null) {
      _emitRelease(
        effects,
        attemptId: attempt.attemptId,
        pathEpoch: attempt.pathEpoch,
        pathHandle: attempt.pathHandle,
        leaseId: attempt.leaseId,
        reason: reason,
        nowMs: nowMs,
      );
    }
    if (attempt.peerFingerprint != null || attempt.controlTransportId != null) {
      effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: attempt.controlTransportId));
    }
    effects.add(AttemptFailedEffect(attemptId: attempt.attemptId, failure: NearbyFailure.cancelled));
    attempt.phase = NearbyPhase.failed;
    attempt.failure = NearbyFailure.cancelled;
    attempt.targetCommitted = false;
    attempt.terminal = true;
    attempt.awaitingRouteEvaluation = false;
    attempt.attemptDeadlineMs = null;
    _target = null;
    _activeAttempt = null;
    _lastTerminalAttempt = attempt;
    _lastFailure = NearbyFailure.cancelled;
    if (endEntrance) {
      _maybeEndEntranceRestriction(effects, reason);
    }
  }

  void _failAttempt(
    _AttemptWork attempt,
    NearbyFailure failure,
    List<NearbyEffect> effects,
    int nowMs, {
    bool sendAbort = true,
    bool sendReject = false,
    bool closeControl = true,
  }) {
    if (attempt.terminal) return;
    _clearAttemptLanCache(attempt.attemptId);
    _clearPendingArbitration();
    _detachActiveRelease(attempt);
    _clearAttemptRuntimeState(attempt);
    final hasControl = attempt.peerFingerprint != null || attempt.controlTransportId != null;
    attempt.phase = NearbyPhase.failed;
    attempt.failure = failure;
    attempt.terminal = true;
    attempt.awaitingRouteEvaluation = false;
    attempt.cancelling = false;
    attempt.waitingForRelease = false;
    attempt.releaseDeadlineMs = null;
    attempt.pathDeadlineMs = null;
    attempt.confirmDeadlineMs = null;
    attempt.awaitProposeDeadlineMs = null;
    attempt.attemptDeadlineMs = null;
    attempt.grantDeadlineMs = null;
    attempt.bindDeadlineMs = null;
    if (sendReject && hasControl) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.reject,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: failure,
          reason: failure.wireName,
        ),
      );
    } else if (sendAbort && hasControl) {
      effects.add(
        SendControlEffect(
          attemptId: attempt.attemptId,
          type: NearbyControlType.abort,
          pathEpoch: attempt.pathEpoch,
          path: attempt.path,
          failure: failure,
          reason: failure.wireName,
        ),
      );
    }
    if (_hasLocalPathResource(attempt)) {
      _emitRelease(
        effects,
        attemptId: attempt.attemptId,
        pathEpoch: attempt.pathEpoch,
        pathHandle: attempt.pathHandle,
        leaseId: attempt.leaseId,
        reason: failure.wireName,
        nowMs: nowMs,
      );
    }
    if (closeControl && hasControl) {
      effects.add(CloseControlEffect(attemptId: attempt.attemptId, transportId: attempt.controlTransportId));
    }
    effects.add(AttemptFailedEffect(attemptId: attempt.attemptId, failure: failure));
    attempt.targetCommitted = false;
    _target = null;
    _activeAttempt = null;
    _lastTerminalAttempt = attempt;
    _lastFailure = failure;
    _maybeEndEntranceRestriction(effects, failure.wireName);
  }
}

class _ObservationRecord {
  final NearbySource source;
  final String sourceHandle;
  final NearbyDescriptor descriptor;
  final String? displayName;
  final int? rssi;
  final int lastSeenMs;

  const _ObservationRecord({
    required this.source,
    required this.sourceHandle,
    required this.descriptor,
    required this.displayName,
    required this.rssi,
    required this.lastSeenMs,
  });
}

class _PendingPeerAttempt {
  final String peerAttemptId;
  final String peerFingerprint;
  final bool initiatedByPeer;

  const _PendingPeerAttempt({
    required this.peerAttemptId,
    required this.peerFingerprint,
    required this.initiatedByPeer,
  });
}

class _LanResult {
  final bool reachable;
  final String? host;
  final int? port;
  final int? networkGeneration;
  final String? peerFingerprint;
  final String? attemptId;
  final NearbyFailure? failure;
  final int? httpStatus;

  const _LanResult({
    required this.reachable,
    this.host,
    this.port,
    this.networkGeneration,
    this.peerFingerprint,
    this.attemptId,
    this.failure,
    this.httpStatus,
  });
}

class _PendingReleaseRecord {
  final String key;
  String? pathHandle;
  String? leaseId;
  final String? attemptId;
  final int? pathEpoch;
  NearbyPath? path;
  NearbyFailure? failure;
  bool localConfirmed = false;
  bool unconfirmed = false;
  bool waitPeer;
  bool peerHadResource;
  bool peerReleased = false;
  bool releaseRequested = false;
  bool releasedSent = false;
  bool active = false;
  int? deadlineMs;

  _PendingReleaseRecord({
    required this.key,
    this.pathHandle,
    this.leaseId,
    this.attemptId,
    this.pathEpoch,
    this.path,
    this.failure,
    this.localConfirmed = false,
    this.deadlineMs,
    this.waitPeer = false,
    this.peerHadResource = false,
  });
}

class _PendingIncomingAttempt {
  final String attemptId;
  final String rid;
  final int remoteRoles;
  final int remoteCapabilities;
  final String? controlTransportId;
  String? peerFingerprint;

  _PendingIncomingAttempt({
    required this.attemptId,
    required this.rid,
    required this.remoteRoles,
    required this.remoteCapabilities,
    this.controlTransportId,
    this.peerFingerprint,
  });
}

class _AttemptWork {
  _AttemptWork({
    required this.attemptId,
    required this.candidateId,
    required this.rid,
    required this.localRoles,
    required this.remoteRoles,
    required this.localCapabilities,
    required this.remoteCapabilities,
    required this.localRole,
    required this.pathOrder,
    required this.phase,
  });

  final String attemptId;
  final String candidateId;
  final String rid;
  final int localRoles;
  int remoteRoles;
  int localCapabilities;
  int remoteCapabilities;

  /// Transfer direction of this device: [kRoleSend] or [kRoleReceive].
  final int localRole;

  String? peerFingerprint;
  bool peerVerified = false;
  bool rememberedPeer = false;
  NearbyPhase phase;
  NearbyFailure? failure;
  NearbyPath? path;
  int pathEpoch = 0;
  String? pathHandle;
  String? leaseId;
  String? remoteHost;
  int? remotePort;
  int? reversePort;
  int? managedStreamId;
  int? expiresAtMs;
  List<NearbyPath> pathOrder;
  final List<NearbyPath> triedPaths = <NearbyPath>[];
  int hotspotHostRole = 0;
  final Set<int> hotspotHostsTried = <int>{};
  final Map<NearbyPath, NearbyFailure> pathFailures = <NearbyPath, NearbyFailure>{};
  final Map<NearbyPath, String> pathSkipReasons = <NearbyPath, String>{};

  bool localConfirmed = false;
  bool remoteConfirmed = false;
  bool negotiationStarted = false;
  bool localReady = false;
  bool remoteReady = false;
  bool acceptReceived = false;
  bool acceptSent = false;
  bool readySent = false;
  bool proposeSent = false;
  bool linkOpenRequested = false;
  bool grantSent = false;
  bool grantReceived = false;
  String? ticket;
  int? grantDeadlineMs;
  int? bindDeadlineMs;
  int? pathDeadlineMs;
  int? controlDeadlineMs;
  int? confirmDeadlineMs;
  int? attemptDeadlineMs;
  int? awaitProposeDeadlineMs;
  bool systemAuthExtended = false;
  bool bindingLocked = false;
  bool prepareStarted = false;
  bool bindQueryUsed = false;
  bool targetCommitted = false;
  bool waitingForRelease = false;
  String? releasingHandle;
  int? releasingPathEpoch;
  NearbyPath? releasingPath;
  NearbyFailure? releasingFailure;
  String? releasingKey;
  bool releasingLocalReleased = false;
  bool releasingPeerReleased = false;
  bool releasingPeerHadResource = false;
  bool releasingReleasedSent = false;
  bool releasingAdvanced = false;
  int? releaseDeadlineMs;
  bool adoptedIncoming = false;
  _LanResult? lanResult;
  final Set<String> aliasAttemptIds = <String>{};
  bool pendingAdvance = false;
  bool cancelling = false;
  bool terminal = false;
  String? controlTransportId;
  bool linkParametersReceived = false;
  bool awaitingRouteEvaluation = false;
  bool handoffCompleted = false;

  bool get isSender => localRole == kRoleSend;
  bool get isReceiver => localRole == kRoleReceive;
  bool get bothConfirmed => peerVerified && localConfirmed && remoteConfirmed;
  bool get lanReachable => lanResult?.reachable == true;

  NearbyAttempt toModel() {
    return NearbyAttempt(
      attemptId: attemptId,
      candidateId: candidateId,
      rid: rid,
      localRoles: localRoles,
      remoteRoles: remoteRoles,
      localCapabilities: localCapabilities,
      remoteCapabilities: remoteCapabilities,
      peerFingerprint: peerFingerprint,
      peerVerified: peerVerified,
      rememberedPeer: rememberedPeer,
      phase: phase,
      path: path,
      pathEpoch: pathEpoch,
      pathHandle: pathHandle,
      leaseId: leaseId,
      remoteHost: remoteHost,
      remotePort: remotePort,
      reversePort: reversePort,
      managedStreamId: managedStreamId,
      failure: failure,
      localRole: localRole,
      pathOrder: List<NearbyPath>.unmodifiable(pathOrder),
      triedPaths: List<NearbyPath>.unmodifiable(triedPaths),
      hotspotHostRole: hotspotHostRole,
      pathFailures: Map<NearbyPath, NearbyFailure>.unmodifiable(pathFailures),
      bindingLocked: bindingLocked,
      targetCommitted: targetCommitted,
      controlTransportId: controlTransportId,
      lanReachable: lanReachable,
      lanHost: lanResult?.host,
      lanPort: lanResult?.port,
      lanNetworkGeneration: lanResult?.networkGeneration,
      lanFailure: lanResult?.reachable == false ? lanResult?.failure : null,
      lanHttpStatus: lanResult?.reachable == false ? lanResult?.httpStatus : null,
      waitingForRelease: waitingForRelease,
      confirmDeadlineMs: confirmDeadlineMs,
      pathDeadlineMs: pathDeadlineMs,
      releaseDeadlineMs: releaseDeadlineMs,
      linkDeadlineMs: attemptDeadlineMs,
      bothConfirmed: bothConfirmed,
      localConfirmed: localConfirmed,
      remoteConfirmed: remoteConfirmed,
      awaitingRouteEvaluation: awaitingRouteEvaluation,
      pathSkipReasons: Map<NearbyPath, String>.unmodifiable(pathSkipReasons),
      handoffCompleted: handoffCompleted,
      terminal: terminal,
    );
  }
}
