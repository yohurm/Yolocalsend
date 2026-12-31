import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

/// Owns the single [NearbyCoordinator] inside the discovery isolate.
///
/// The host is deliberately synchronous: every mutation returns one ordered
/// [NearbyHostUpdate] and also publishes it on [updates]. A timer evaluates
/// coordinator deadlines; tests and callers that need deterministic time can
/// disable it and call [tick] with an injected clock.
class NearbyCoordinatorHost {
  NearbyCoordinatorHost({
    int localRoles = kRoleSend | kRoleReceive,
    int localCapabilities = 0,
    Set<NearbyPath> availablePaths = const <NearbyPath>{NearbyPath.lan},
    bool allowBackgroundAdvertising = false,
    Set<String> rememberedFingerprints = const <String>{},
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
    int Function()? clockMs,
    math.Random? random,
    bool autoTimer = true,
  }) : _localRoles = _validRoles(localRoles),
       _localCapabilities = localCapabilities & kNearbyCapabilityMask,
       _availablePaths = Set<NearbyPath>.of(availablePaths),
       _allowBackgroundAdvertising = allowBackgroundAdvertising,
       _rememberedFingerprints = Set<String>.of(rememberedFingerprints),
       _rememberedFingerprintByCandidate = Map<String, String>.of(rememberedFingerprintByCandidate),
       _clockMs = clockMs ?? _stopwatchClock,
       _random = random,
       _autoTimer = autoTimer {
    _coordinator = _newCoordinator();
    _startTimer();
  }

  static final Stopwatch _stopwatch = Stopwatch()..start();

  static int _stopwatchClock() => _stopwatch.elapsedMilliseconds;

  final int Function() _clockMs;
  final math.Random? _random;
  final bool _autoTimer;

  int _localRoles;
  int _localCapabilities;
  final Set<NearbyPath> _availablePaths;
  final bool _allowBackgroundAdvertising;
  bool _deferRouteEvaluation = false;
  final Set<String> _rememberedFingerprints;
  final Map<String, String> _rememberedFingerprintByCandidate;

  late NearbyCoordinator _coordinator;
  final StreamController<NearbyHostUpdate> _updates = StreamController<NearbyHostUpdate>.broadcast(sync: true);

  int _sequence = 0;
  String? _lastBroadcastKey;
  Timer? _timer;
  bool _disposed = false;

  int get sequence => _sequence;

  NearbySnapshot get snapshot => _coordinator.snapshot;

  Stream<NearbyHostUpdate> get updates => _updates.stream;

  /// Whether the coordinator still has an active (non-terminal) attempt.
  bool get hasActiveAttempt => _coordinator.hasActiveAttempt;

  /// Whether a polling timer is currently scheduled for deadlines/TTLs.
  bool get hasScheduledTimer => _timer?.isActive ?? false;

  static int _validRoles(int roles) {
    final masked = roles & (kRoleSend | kRoleReceive);
    return masked == 0 ? (kRoleSend | kRoleReceive) : masked;
  }

  NearbyCoordinator _newCoordinator() {
    return NearbyCoordinator(
      localRoles: _localRoles,
      localCapabilities: _localCapabilities,
      availablePaths: _availablePaths,
      random: _random,
      allowBackgroundAdvertising: _allowBackgroundAdvertising,
      deferRouteEvaluation: _deferRouteEvaluation,
      isRememberedFingerprint: (fingerprint) => _rememberedFingerprints.contains(fingerprint),
      rememberedFingerprintFor: (candidateId) => _rememberedFingerprintByCandidate[candidateId],
    );
  }

  NearbyHostUpdate _currentUpdate({List<NearbyEffect> effects = const <NearbyEffect>[], int? sequence}) {
    return NearbyHostUpdate(
      sequence: sequence ?? _sequence,
      snapshot: _coordinator.snapshot,
      effects: List<NearbyEffect>.unmodifiable(effects),
    );
  }

  String _snapshotKey(NearbySnapshot snapshot) {
    final json = snapshot.toJson();
    json['nowMs'] = 0;
    return jsonEncode(json);
  }

  /// Applies one coordinator event, publishes the resulting update and returns
  /// it. Effects are returned in execution order.
  NearbyHostUpdate apply(NearbyEvent event) {
    if (_disposed) {
      return _currentUpdate();
    }
    final effects = _coordinator.apply(event, _clockMs());
    _syncRemembered(effects);
    _sequence += 1;
    final update = _currentUpdate(effects: effects);
    _broadcast(update);
    _scheduleTimer();
    return update;
  }

  /// Evaluates deadlines only. Used by the timer and deterministic tests.
  NearbyHostUpdate tick() {
    if (_disposed) {
      return _currentUpdate();
    }
    final effects = _coordinator.tick(_clockMs());
    _syncRemembered(effects);
    _sequence += 1;
    final update = _currentUpdate(effects: effects);
    final key = _snapshotKey(update.snapshot);
    if (effects.isNotEmpty || key != _lastBroadcastKey) {
      _broadcast(update);
    }
    _scheduleTimer();
    return update;
  }

  /// Reconfigures local roles/capabilities/paths and optionally the trust
  /// snapshot without recreating the coordinator (candidate/attempt state is
  /// preserved unless a permission revocation ends the active attempt).
  NearbyHostUpdate configure(NearbyHostConfig config) {
    if (_disposed) {
      return _currentUpdate();
    }
    _localRoles = _validRoles(config.localRoles);
    _localCapabilities = config.localCapabilities & kNearbyCapabilityMask;
    _availablePaths
      ..clear()
      ..addAll(config.availablePaths);
    _deferRouteEvaluation = config.deferRouteEvaluation;
    _coordinator.deferRouteEvaluation = _deferRouteEvaluation;
    final remembered = config.rememberedFingerprints;
    if (remembered != null) {
      _rememberedFingerprints
        ..clear()
        ..addAll(remembered);
    }
    final expected = config.rememberedFingerprintByCandidate;
    if (expected != null) {
      _rememberedFingerprintByCandidate
        ..clear()
        ..addAll(expected);
    }
    final effects = _coordinator.apply(
      LocalCapabilitiesChangedEvent(
        localRoles: _localRoles,
        localCapabilities: _localCapabilities,
        availablePaths: Set<NearbyPath>.of(_availablePaths),
      ),
      _clockMs(),
    );
    _syncRemembered(effects);
    _sequence += 1;
    final update = _currentUpdate(effects: effects);
    _broadcast(update);
    _scheduleTimer();
    return update;
  }

  /// Replaces the remembered fingerprint set. Existing coordinator attempts
  /// keep their own captured verification state; the next handshake observes
  /// the new set.
  NearbyHostUpdate updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) {
    _rememberedFingerprints
      ..clear()
      ..addAll(rememberedFingerprints);
    _rememberedFingerprintByCandidate
      ..clear()
      ..addAll(rememberedFingerprintByCandidate);
    return _currentUpdate();
  }

  /// Drops the current attempt/candidates and creates a fresh coordinator,
  /// preserving capabilities and the trust snapshot. Used on security context
  /// or server lifecycle resets.
  NearbyHostUpdate reset() {
    if (_disposed) {
      return _currentUpdate();
    }
    _coordinator = _newCoordinator();
    _sequence += 1;
    final update = _currentUpdate();
    _broadcast(update);
    _scheduleTimer();
    return update;
  }

  void _syncRemembered(List<NearbyEffect> effects) {
    for (final effect in effects) {
      switch (effect) {
        case RememberPeerEffect(:final peerFingerprint):
          _rememberedFingerprints.add(peerFingerprint);
        case ForgetRememberedPeerEffect(:final peerFingerprint):
          _rememberedFingerprints.remove(peerFingerprint);
        default:
          break;
      }
    }
  }

  void _broadcast(NearbyHostUpdate update) {
    _lastBroadcastKey = _snapshotKey(update.snapshot);
    if (!_updates.isClosed) {
      _updates.add(update);
    }
  }

  void _startTimer() {
    if (_autoTimer) {
      _scheduleTimer();
    }
  }

  void _scheduleTimer() {
    _timer?.cancel();
    _timer = null;
    if (_disposed || !_autoTimer) return;
    final snap = _coordinator.snapshot;
    final now = _clockMs();
    int? delayMs;
    void consider(int? deadline) {
      if (deadline == null) return;
      final remaining = math.max(0, deadline - now);
      delayMs = delayMs == null ? remaining : math.min(delayMs!, remaining);
    }

    consider(snap.scanDeadlineMs);
    consider(snap.advertiseDeadlineMs);

    // Attempt internals (control/confirm/path/bind deadlines) and observation
    // TTLs are not exposed in the snapshot, so poll at 100 ms while anything
    // can still expire. A terminal `_lastTerminalAttempt` in the snapshot does
    // not keep the timer alive. Idle hosts keep no timer.
    final active =
        snap.scanDeadlineMs != null ||
        snap.advertiseDeadlineMs != null ||
        snap.advertising ||
        _coordinator.hasActiveAttempt ||
        _coordinator.hasActiveDeadlines ||
        snap.candidates.isNotEmpty ||
        snap.releasePending ||
        snap.releaseUnconfirmed ||
        snap.pendingReleaseHandles.isNotEmpty;
    if (active) {
      const fallback = 100;
      delayMs = delayMs == null ? fallback : math.min(delayMs!, fallback);
    }
    if (delayMs == null) return;
    _timer = Timer(Duration(milliseconds: math.max(1, delayMs!)), _onTimer);
  }

  void _onTimer() {
    _timer = null;
    if (_disposed) return;
    tick();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_updates.close());
  }
}
