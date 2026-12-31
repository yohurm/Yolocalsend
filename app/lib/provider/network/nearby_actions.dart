import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Injectable bridge between the nearby UI controller and the real nearby
/// coordinator / parent isolate actions.
///
/// Work package I1 overrides [nearbyActionsProvider] with an adapter that
/// dispatches the corresponding parent actions. Until then [NoopNearbyActions]
/// keeps every action safe and side-effect free.
abstract class NearbyActions {
  /// Opens a new foreground scan window of [durationMs].
  Future<void> startScan({required int durationMs});

  /// Stops/aborts the current scan window.
  Future<void> stopScan();

  /// Enables or disables receive visibility (advertising) for this device.
  Future<void> setAdvertising(bool enabled);

  /// User selected a nearby candidate for a send attempt.
  Future<void> selectCandidate(NearbyUiCandidate candidate);

  /// Cancels the attempt identified by [attemptId] (and releases its paths).
  Future<void> cancelAttempt(String attemptId);

  /// User confirmed that both certificate fingerprints match for this attempt.
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    required bool rememberDevice,
  });

  /// User reported that the fingerprints do not match.
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  });

  /// UI intent to remember [peerFingerprint] for [attemptId].
  ///
  /// Persisting the trusted identity is owned by the app transfer layer (T1).
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  });

  /// Re-reads platform capability/permission status. Returns `null` when the
  /// bridge is not bound.
  ///
  /// When [requestCapabilities] is non-empty the native adapter is asked for
  /// those permissions first (foreground user intent such as tapping
  /// "request permission" or refreshing).
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities});

  /// Opens the system/app settings entry for missing nearby permissions.
  Future<void> openSettings();

  /// Informs the nearby runtime about the app foreground state.
  ///
  /// Only real background transitions (`paused`/`hidden`/`detached`) pass
  /// `false` and `resumed` passes `true`; `inactive` (permission dialog or a
  /// transient focus loss) must not be treated as leaving.
  Future<void> setForeground(bool foreground);
}

/// Default no-op bridge used when I1 has not bound real parent actions yet.
class NoopNearbyActions implements NearbyActions {
  const NoopNearbyActions();

  @override
  Future<void> startScan({required int durationMs}) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> setAdvertising(bool enabled) async {}

  @override
  Future<void> selectCandidate(NearbyUiCandidate candidate) async {}

  @override
  Future<void> cancelAttempt(String attemptId) async {}

  @override
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    required bool rememberDevice,
  }) async {}

  @override
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  }) async {}

  @override
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  }) async {}

  @override
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities}) async => null;

  @override
  Future<void> openSettings() async {}

  @override
  Future<void> setForeground(bool foreground) async {}
}

final nearbyActionsProvider = Provider<NearbyActions>(
  (ref) => const NoopNearbyActions(),
  debugLabel: 'nearbyActionsProvider',
);
