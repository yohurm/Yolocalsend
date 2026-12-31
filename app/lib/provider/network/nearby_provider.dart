import 'dart:async';

import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_actions.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Holds the nearby UI state and exposes all user intents to [NearbyActions].
///
/// It never touches `nearbyDevicesProvider` (LAN devices) and never fabricates
/// a LAN device/IP for a nearby candidate.
final nearbyProvider = NotifierProvider<NearbyUiController, NearbyUiState>(
  (ref) => NearbyUiController(),
  debugLabel: 'nearbyProvider',
);

class NearbyUiController extends Notifier<NearbyUiState> {
  NearbyUiController({
    int Function()? clock,
    Duration? tickInterval = const Duration(seconds: 1),
  }) : _clock = clock ?? _systemClock,
       _tickInterval = tickInterval;

  static int _systemClock() => DateTime.now().millisecondsSinceEpoch;

  final int Function() _clock;
  final Duration? _tickInterval;

  Timer? _ticker;
  StreamSubscription<NearbyUiSnapshot>? _snapshotSubscription;

  /// Offset between the coordinator's time base and the local clock. The
  /// coordinator may report monotonic milliseconds while tests inject an
  /// explicit clock; deadlines and `nowMs` always stay in one time base.
  int _timeOffset = 0;

  int _scanGeneration = 0;
  int _scanExpiredGeneration = -1;
  int? _advertiseExpiredDeadline;
  bool? _lastForeground;

  NearbyActions get _actions => ref.read(nearbyActionsProvider);

  int _now() => _clock() + _timeOffset;

  @override
  NearbyUiState init() {
    final now = _clock();
    final actions = ref.read(nearbyActionsProvider);
    return NearbyUiState.initial(nowMs: now).copyWith(actionsBound: actions is! NoopNearbyActions);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _ticker = null;
    unawaited(_snapshotSubscription?.cancel());
    _snapshotSubscription = null;
    super.dispose();
  }

  /// Feeds an immutable coordinator snapshot into the UI.
  ///
  /// The integration layer can convert a D1 snapshot with
  /// `NearbyUiSnapshot.fromJson(coordinatorSnapshot.toJson())`.
  void applySnapshot(NearbyUiSnapshot snapshot) {
    if (snapshot.nowMs > 0) {
      _timeOffset = snapshot.nowMs - _clock();
    }
    final now = snapshot.nowMs > 0 ? snapshot.nowMs : _now();
    var confirmed = state.localConfirmedAttempts;
    final attempt = snapshot.attempt;
    if (attempt != null && attempt.localConfirmed && !confirmed.contains(attempt.attemptId)) {
      confirmed = <String>{...confirmed, attempt.attemptId};
      if (confirmed.length > 24) {
        confirmed = confirmed.skip(confirmed.length - 24).toSet();
      }
    }
    state = state.copyWith(snapshot: snapshot, nowMs: now, localConfirmedAttempts: confirmed);
    _ensureTicker();
  }

  /// Subscribes to a coordinator snapshot stream. Replaces any prior stream.
  void attachSnapshotStream(Stream<NearbyUiSnapshot> stream) {
    unawaited(_snapshotSubscription?.cancel());
    _snapshotSubscription = stream.listen(applySnapshot);
  }

  /// Updates local capability/permission status.
  void applyPlatformStatus(NearbyUiPlatformStatus status) {
    state = state.copyWith(
      platformStatusKnown: true,
      platformAvailable: status.available,
      platformFailure: status.failure,
      canOpenSettings: status.canOpenSettings,
      localRoles: status.localRoles != 0 ? status.localRoles : state.localRoles,
      localCapabilities: status.localCapabilities,
      capabilityFailures: status.capabilityFailures,
    );
  }

  /// Reloads capability/permission status via [NearbyActions].
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities}) async {
    NearbyUiPlatformStatus? status;
    try {
      status = await _actions.refreshPlatformStatus(requestCapabilities: requestCapabilities);
    } catch (_) {
      // The bridge may be unbound or the platform channel unavailable: keep
      // the previous status and let the coordinator report failures instead.
    }
    if (status != null) {
      applyPlatformStatus(status);
    }
    return status;
  }

  /// Foreground user intent to grant the permissions needed for [capabilities]
  /// (for example "request permission" on the unavailable card).
  Future<NearbyUiPlatformStatus?> requestPermissions({
    List<String> capabilities = kNearbySendRequestCapabilities,
  }) {
    return refreshPlatformStatus(requestCapabilities: capabilities);
  }

  /// Starts an independent nearby scan window, regardless of LAN devices.
  ///
  /// The coordinator snapshot is authoritative: the UI forwards the intent and
  /// never fabricates a scan deadline before the platform actually started.
  Future<void> startScan() async {
    _scanGeneration++;
    await _safe(() => _actions.startScan(durationMs: kNearbyScanDurationMs));
  }

  /// Refreshes: cancels the old scan window first, then opens a new one.
  Future<void> refreshScan() async {
    final generation = ++_scanGeneration;
    await _safe(_actions.stopScan);
    if (generation != _scanGeneration) {
      return;
    }
    await _safe(() => _actions.startScan(durationMs: kNearbyScanDurationMs));
  }

  /// Manually stops scanning.
  ///
  /// Only forwards the intent: the coordinator snapshot remains the source of
  /// truth so a failed stop is still visible (and the countdown keeps deriving
  /// from the last authoritative deadline until a new snapshot arrives).
  Future<void> stopScan() async {
    _scanGeneration++;
    await _safe(_actions.stopScan);
  }

  /// Called when the app returns to the foreground.
  ///
  /// Duplicate observers (for example both tabs mounted in the page view) are
  /// deduplicated by the lifecycle state: only the transition into foreground
  /// forwards `true` and re-opens a scan window when none is still valid.
  Future<void> onForegroundResumed() async {
    final changed = await setForeground(true);
    if (!changed) {
      return;
    }
    if (state.scanActive || state.unavailable) {
      return;
    }
    await startScan();
  }

  /// Reports the app foreground state to the runtime.
  ///
  /// Returns whether the state changed (callers use it to deduplicate repeated
  /// lifecycle callbacks from multiple widgets).
  Future<bool> setForeground(bool foreground) async {
    if (_lastForeground == foreground) {
      return false;
    }
    _lastForeground = foreground;
    await _safe(() => _actions.setForeground(foreground));
    return true;
  }

  /// Enables or disables receive visibility (default window: 120 seconds).
  ///
  /// Forwarded to the runtime; visibility is displayed only once the
  /// coordinator snapshot (and platform status) actually report it active.
  Future<void> setAdvertising(bool enabled) async {
    await _safe(() => _actions.setAdvertising(enabled));
  }

  /// Re-opens or extends the visibility window.
  Future<void> extendAdvertising() => setAdvertising(true);

  /// Selects a nearby candidate, triggering a send attempt.
  Future<void> selectCandidate(NearbyUiCandidate candidate) async {
    if (state.attempt != null && !state.attemptTerminal) {
      return;
    }
    final support = nearbyPathSupportFor(
      candidate,
      localRoles: state.localRoles,
      localCapabilities: state.localCapabilities,
    );
    if (!support.canSend) {
      return;
    }
    await _safe(() => _actions.selectCandidate(candidate));
  }

  /// Cancels the current attempt (or a specific [attemptId]).
  Future<void> cancelAttempt({String? attemptId}) async {
    final target = attemptId ?? state.snapshot.attempt?.attemptId;
    if (target == null || target.isEmpty) {
      return;
    }
    await _safe(() => _actions.cancelAttempt(target));
  }

  /// Confirms that both fingerprints match for the given attempt.
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    bool rememberDevice = false,
  }) async {
    if (attemptId.isEmpty || peerFingerprint.isEmpty) {
      return;
    }
    _markLocalConfirmed(attemptId);
    await _safe(
      () => _actions.confirmVerification(
        attemptId: attemptId,
        peerFingerprint: peerFingerprint,
        rememberDevice: rememberDevice,
      ),
    );
    if (rememberDevice) {
      await _safe(
        () => _actions.rememberDevice(
          attemptId: attemptId,
          peerFingerprint: peerFingerprint,
        ),
      );
    }
  }

  /// Confirms verification of the current attempt.
  Future<void> confirmCurrentVerification({bool rememberDevice = false}) async {
    final attempt = state.snapshot.attempt;
    final peer = attempt?.peerFingerprint;
    if (attempt == null || peer == null) {
      return;
    }
    await confirmVerification(
      attemptId: attempt.attemptId,
      peerFingerprint: peer,
      rememberDevice: rememberDevice,
    );
  }

  /// Rejects verification for the given attempt.
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    if (attemptId.isEmpty || peerFingerprint.isEmpty) {
      return;
    }
    _markLocalRejected(attemptId);
    await _safe(
      () => _actions.rejectVerification(
        attemptId: attemptId,
        peerFingerprint: peerFingerprint,
      ),
    );
  }

  /// Retries the current attempt by selecting the same candidate again.
  ///
  /// Selection replaces an active attempt in the coordinator, so no separate
  /// cancel round-trip is required. When the candidate disappeared, a fresh
  /// scan is started instead.
  Future<void> retryCurrentAttempt() async {
    final attempt = state.snapshot.attempt;
    if (attempt == null) {
      return;
    }
    final candidate = state.attemptCandidate;
    if (candidate == null) {
      await refreshScan();
      return;
    }
    final confirmed = <String>{...state.localConfirmedAttempts}..remove(attempt.attemptId);
    final rejected = <String>{...state.localRejectedAttempts}..remove(attempt.attemptId);
    state = state.copyWith(localConfirmedAttempts: confirmed, localRejectedAttempts: rejected);
    await _safe(() => _actions.selectCandidate(candidate));
  }

  void _markLocalConfirmed(String attemptId) {
    final confirmed = <String>{...state.localConfirmedAttempts, attemptId};
    if (confirmed.length > 24) {
      confirmed.removeAll(confirmed.take(confirmed.length - 24));
    }
    final rejected = <String>{...state.localRejectedAttempts}..remove(attemptId);
    state = state.copyWith(localConfirmedAttempts: confirmed, localRejectedAttempts: rejected);
  }

  void _markLocalRejected(String attemptId) {
    final rejected = <String>{...state.localRejectedAttempts, attemptId};
    if (rejected.length > 24) {
      rejected.removeAll(rejected.take(rejected.length - 24));
    }
    final confirmed = <String>{...state.localConfirmedAttempts}..remove(attemptId);
    state = state.copyWith(localConfirmedAttempts: confirmed, localRejectedAttempts: rejected);
  }

  /// Rejects verification of the current attempt.
  Future<void> rejectCurrentVerification() async {
    final attempt = state.snapshot.attempt;
    final peer = attempt?.peerFingerprint;
    if (attempt == null || peer == null) {
      return;
    }
    await rejectVerification(
      attemptId: attempt.attemptId,
      peerFingerprint: peer,
    );
  }

  /// Records the UI intent to remember a verified device.
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    if (attemptId.isEmpty || peerFingerprint.isEmpty) {
      return;
    }
    await _safe(
      () => _actions.rememberDevice(
        attemptId: attemptId,
        peerFingerprint: peerFingerprint,
      ),
    );
  }

  /// Records the UI intent to remember the current attempt's device.
  Future<void> rememberCurrentDevice() async {
    final attempt = state.snapshot.attempt;
    final peer = attempt?.peerFingerprint;
    if (attempt == null || peer == null) {
      return;
    }
    await rememberDevice(
      attemptId: attempt.attemptId,
      peerFingerprint: peer,
    );
  }

  /// Opens the settings entry for missing nearby permissions.
  Future<void> openSettings() async {
    await _safe(_actions.openSettings);
  }

  /// Advances time-based UI (countdowns, expiry notifications).
  void tick() {
    final now = _now();
    state = state.copyWith(nowMs: now);

    final scanDeadline = state.snapshot.scanDeadlineMs;
    if (!state.unavailable && scanDeadline != null && now >= scanDeadline && _scanExpiredGeneration != _scanGeneration) {
      _scanExpiredGeneration = _scanGeneration;
      unawaited(_safe(_actions.stopScan));
    }

    final advertiseDeadline = state.snapshot.advertiseDeadlineMs;
    if (!state.unavailable &&
        advertiseDeadline != null &&
        now >= advertiseDeadline &&
        state.snapshot.advertising &&
        _advertiseExpiredDeadline != advertiseDeadline) {
      _advertiseExpiredDeadline = advertiseDeadline;
      unawaited(_safe(() => _actions.setAdvertising(false)));
    }

    _ensureTicker();
  }

  bool get _needsTicker {
    final current = state;
    final scanPending = current.snapshot.scanDeadlineMs != null && current.scanRemainingMs > 0;
    final advertisePending = current.snapshot.advertising && current.snapshot.advertiseDeadlineMs != null && current.advertiseRemainingMs > 0;
    return scanPending || advertisePending;
  }

  void _ensureTicker() {
    if (!_needsTicker) {
      _ticker?.cancel();
      _ticker = null;
      return;
    }
    final interval = _tickInterval;
    if (interval == null) {
      return;
    }
    _ticker ??= Timer.periodic(interval, (_) => tick());
  }

  Future<void> _safe(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      // Unbound/no-op bridges or transport failures must not break the UI;
      // authoritative failure reasons arrive through coordinator snapshots.
    }
  }
}
