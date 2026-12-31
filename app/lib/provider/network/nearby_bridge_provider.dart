import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/persistence/trusted_nearby_peer.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_actions.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/provider/network/nearby_trust_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/nearby/nearby_lan_endpoint_source.dart';
import 'package:localsend_app/util/nearby/nearby_lan_probe.dart';
import 'package:localsend_app/util/nearby/nearby_transfer_helpers.dart';
import 'package:localsend_app/util/nearby/nearby_verification_presenter.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';
import 'package:system_settings_2/system_settings_2.dart';

export 'package:localsend_app/util/nearby/nearby_verification_presenter.dart' show NearbyVerificationPresenter;

final _logger = Logger('NearbyBridge');

/// Owns the single subscription to the parent-side nearby runtime stream and
/// connects it to the UI state, the send service and the persisted trust store.
final nearbyBridgeProvider = NotifierProvider<NearbyBridgeNotifier, NearbyBridge>(
  (ref) => NearbyBridgeNotifier(),
  debugLabel: 'nearbyBridgeProvider',
);

/// Lifecycle owner of [NearbyBridge] so the stream subscription and retry timer
/// are released when the provider is disposed by the container.
class NearbyBridgeNotifier extends Notifier<NearbyBridge> {
  late NearbyBridge _bridge;

  @override
  NearbyBridge init() {
    _bridge = NearbyBridge(ref);
    _bridge.start();
    return _bridge;
  }

  @override
  void dispose() {
    _bridge.dispose();
    super.dispose();
  }
}

typedef NearbyBridgeActionDispatch = Future<void> Function(AsyncReduxAction<IsolateController, ParentIsolateState> action);

/// Connection state of the nearby runtime event stream. Interrupted states
/// stay observable so the UI can surface that nearby events are not arriving.
enum NearbyBridgeConnectionState { idle, connecting, connected, reconnecting, disposed }

/// Fixed-fingerprint HTTPS probe exposed to the parent nearby runtime hook.
class NearbyBridgeLanProbe implements NearbyLanProbe, NearbyDetailedLanProbe {
  NearbyBridgeLanProbe(this._ref);

  final Ref _ref;
  static const _probe = PinnedHttpsInfoProbe();

  StoredSecurityContext? _localContext() {
    try {
      return _ref.read(securityProvider);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> probe({required String fingerprint, required String host, required int port}) async {
    final securityContext = _localContext();
    if (securityContext == null) {
      return false;
    }
    return _probe.probe(
      fingerprint: fingerprint,
      host: host,
      port: port,
      localContext: securityContext,
    );
  }

  @override
  Future<NearbyLanProbeResult> probeDetailed({
    required String fingerprint,
    required String host,
    required int port,
  }) async {
    final securityContext = _localContext();
    if (securityContext == null) {
      return const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.linkFailed);
    }
    return _probe.probeDetailed(
      fingerprint: fingerprint,
      host: host,
      port: port,
      localContext: securityContext,
    );
  }
}

/// Maps a runtime capability event to the UI platform status.
NearbyUiPlatformStatus mapNearbyCapabilitiesToUiStatus(NearbyPlatformCapabilitiesEvent event) {
  final failure = event.failure;
  final capabilityFailures = <String, NearbyUiFailure>{};
  for (final entry in event.capabilityFailures.entries) {
    final mapped = NearbyUiFailure.tryParse(entry.value.wireName);
    if (mapped != null) {
      capabilityFailures[entry.key] = mapped;
    }
  }
  final hasPermissionFailure =
      failure == NearbyFailure.permissionDenied || event.capabilityFailures.values.any((value) => value == NearbyFailure.permissionDenied);
  return NearbyUiPlatformStatus(
    available: event.available,
    failure: failure == null ? null : NearbyUiFailure.tryParse(failure.wireName),
    canOpenSettings: hasPermissionFailure,
    localRoles: event.localRoles,
    localCapabilities: event.localCapabilities,
    capabilityFailures: Map<String, NearbyUiFailure>.unmodifiable(capabilityFailures),
  );
}

/// Builds the parent action used by explicit refresh/permission requests.
@visibleForTesting
IsolateNearbyRefreshCapabilitiesAction nearbyRefreshCapabilitiesActionFor(List<String>? requestCapabilities) {
  final capabilities = (requestCapabilities == null || requestCapabilities.isEmpty) ? null : List<String>.unmodifiable(requestCapabilities);
  return IsolateNearbyRefreshCapabilitiesAction(requestCapabilities: capabilities);
}

class NearbyBridge {
  NearbyBridge(
    this.ref, {
    NearbyBridgeActionDispatch? actionDispatch,
    NearbyVerificationPresenter? verificationPresenter,
    BuildContext? Function()? navigatorContextProvider,
    Stream<NearbyRuntimeEvent> Function()? listenFactory,
    Duration retryBaseDelay = const Duration(milliseconds: 250),
    Duration retryMaxDelay = const Duration(seconds: 8),
    Duration prepareWaitTimeout = const Duration(seconds: 30),
    Future<void> Function(String fingerprint)? onLanEndpointsChanged,
  }) : _actionDispatch = actionDispatch,
       _verificationPresenter = verificationPresenter,
       _navigatorContextProvider = navigatorContextProvider,
       _listenFactory = listenFactory,
       _retryBaseDelay = retryBaseDelay,
       _retryMaxDelay = retryMaxDelay,
       _prepareWaitTimeout = prepareWaitTimeout,
       _onLanEndpointsChanged = onLanEndpointsChanged;

  final Ref ref;
  final NearbyBridgeActionDispatch? _actionDispatch;
  final NearbyVerificationPresenter? _verificationPresenter;
  final BuildContext? Function()? _navigatorContextProvider;
  final Stream<NearbyRuntimeEvent> Function()? _listenFactory;
  final Duration _retryBaseDelay;
  final Duration _retryMaxDelay;
  final Duration _prepareWaitTimeout;
  final Future<void> Function(String fingerprint)? _onLanEndpointsChanged;

  late final NearbyBridgeActions actions = NearbyBridgeActions(this);

  StreamSubscription<NearbyRuntimeEvent>? _subscription;
  StreamSubscription<dynamic>? _devicesSubscription;
  Timer? _retryTimer;
  bool _started = false;
  bool _disposed = false;
  int _retryCount = 0;
  NearbyBridgeConnectionState _connectionState = NearbyBridgeConnectionState.idle;
  final ValueNotifier<NearbyBridgeConnectionState> _connectionStateNotifier = ValueNotifier<NearbyBridgeConnectionState>(
    NearbyBridgeConnectionState.idle,
  );
  Object? _lastStreamError;

  /// Observable connection state of the runtime event stream.
  ValueListenable<NearbyBridgeConnectionState> get connectionState => _connectionStateNotifier;

  @visibleForTesting
  NearbyBridgeConnectionState get currentConnectionState => _connectionState;

  /// Whether events from the nearby runtime are currently interrupted.
  bool get isInterrupted => _connectionState == NearbyBridgeConnectionState.reconnecting;

  @visibleForTesting
  Object? get lastStreamError => _lastStreamError;

  @visibleForTesting
  int get retryCount => _retryCount;

  @visibleForTesting
  Duration retryDelayFor(int attempt) {
    final maxMs = _retryMaxDelay.inMilliseconds < 1 ? 1 : _retryMaxDelay.inMilliseconds;
    var ms = _retryBaseDelay.inMilliseconds < 1 ? 1 : _retryBaseDelay.inMilliseconds;
    for (var i = 1; i < attempt && ms < maxMs; i++) {
      ms *= 2;
    }
    return Duration(milliseconds: ms > maxMs ? maxMs : ms);
  }

  NearbySnapshot _latestSnapshot = const NearbySnapshot.empty();
  NearbySessionTarget? _activeTarget;
  final Set<String> _startedAttempts = <String>{};
  final Set<String> _completedTargets = <String>{};
  final Map<String, String?> _candidateDisplayNames = <String, String?>{};
  final Map<String, String> _attemptRids = <String, String>{};
  final Set<String> _handledVerificationKeys = <String>{};
  final Map<String, Timer> _prepareWaitTimers = <String, Timer>{};
  final NearbyLanEndpointSource _lanEndpoints = NearbyLanEndpointSource();
  _PendingNearbyVerification? _pendingVerification;
  bool _verificationScheduled = false;
  bool _presentingVerification = false;
  bool _postFrameVerificationRetryScheduled = false;

  void start() {
    if (_started || _disposed) {
      return;
    }
    _started = true;
    _installRuntimeHooks();
    _installLanEndpointSubscription();
    _setConnectionState(NearbyBridgeConnectionState.connecting);
    _subscribe();
    _dispatch(IsolateNearbyForegroundAction(foreground: true));
    unawaited(_pushInitialTrust());
  }

  /// Installs the real LAN endpoint resolver / fixed-fingerprint HTTPS probe
  /// before the nearby runtime starts, so the runtime can await the probe
  /// before applying `ControlConnectedEvent`.
  void _installRuntimeHooks() {
    _seedLanEndpoints();
    NearbyRuntimeHooks.lanEndpointResolver = (fingerprint) => _resolveLanEndpoints(fingerprint);
    NearbyRuntimeHooks.lanEndpointSnapshotResolver = (fingerprint) => _resolveLanSnapshot(fingerprint);
    NearbyRuntimeHooks.lanProbe = NearbyBridgeLanProbe(ref);
  }

  @visibleForTesting
  void installRuntimeHooks() => _installRuntimeHooks();

  void _seedLanEndpoints() {
    try {
      _lanEndpoints.updateFromDevices(ref.read(nearbyDevicesProvider).devices);
    } catch (e) {
      _logger.fine('Seeding nearby LAN endpoints failed: $e');
    }
  }

  void _installLanEndpointSubscription() {
    if (_devicesSubscription != null || _disposed) {
      return;
    }
    try {
      _seedLanEndpoints();
      _devicesSubscription = ref.stream(nearbyDevicesProvider).listen(
        (event) {
          if (_disposed) {
            return;
          }
          _onDeviceTableChanged(event.next.devices);
        },
        onError: (Object error) {
          _logger.fine('Nearby LAN endpoint stream error: $error');
        },
      );
    } catch (e) {
      _logger.fine('Subscribing to nearby LAN endpoints failed: $e');
    }
  }

  /// Recomputes LAN endpoints after a device-table change and notifies the
  /// runtime for every fingerprint whose endpoint set actually changed.
  @visibleForTesting
  void onDeviceTableChanged(Map<String, Device> devices) => _onDeviceTableChanged(devices);

  @visibleForTesting
  NearbyLanEndpointSource get lanEndpointSource => _lanEndpoints;

  void _onDeviceTableChanged(Map<String, Device> devices) {
    final changed = _lanEndpoints.updateFromDevices(devices);
    if (changed.isEmpty) {
      return;
    }
    if (kDebugMode) {
      debugPrint('NearbyTrace lanEpChanged count=${changed.length}');
    }
    for (final fingerprint in changed) {
      unawaited(_notifyLanEndpointsChanged(fingerprint));
    }
  }

  Future<void> _notifyLanEndpointsChanged(String fingerprint) async {
    try {
      final override = _onLanEndpointsChanged;
      if (override != null) {
        await override(fingerprint);
        return;
      }
      final runtime = ref.notifier(parentIsolateProvider).maybeNearbyRuntime;
      if (runtime != null) {
        await runtime.notifyLanEndpointsChanged(fingerprint);
      }
    } catch (e) {
      _logger.fine('Notifying LAN endpoint change failed: $e');
    }
  }

  /// Feeds restricted peer LAN address hints learned after both sides
  /// confirmed over the encrypted control channel. Hints are probe candidates
  /// only and never enter the LAN device table.
  void updatePeerLanHints(String fingerprint, List<NearbyLanEndpoint> hints) {
    if (_lanEndpoints.setPeerHints(fingerprint, hints)) {
      unawaited(_notifyLanEndpointsChanged(fingerprint));
    }
  }

  @visibleForTesting
  void handleRuntimeEvent(NearbyRuntimeEvent event) => _onEvent(event);

  @visibleForTesting
  bool get hasPendingVerification => _pendingVerification != null;

  @visibleForTesting
  String? get pendingVerificationAttemptId => _pendingVerification?.attemptId;

  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    for (final timer in _prepareWaitTimers.values) {
      timer.cancel();
    }
    _prepareWaitTimers.clear();
    unawaited(_devicesSubscription?.cancel());
    _devicesSubscription = null;
    _pendingVerification = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    _connectionState = NearbyBridgeConnectionState.disposed;
    _connectionStateNotifier.value = NearbyBridgeConnectionState.disposed;
    _connectionStateNotifier.dispose();
  }

  void _subscribe() {
    if (_disposed) {
      return;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    try {
      final Stream<NearbyRuntimeEvent> stream =
          _listenFactory?.call() ?? ref.redux(parentIsolateProvider).dispatchTakeResult(IsolateNearbyListenAction());
      _subscription = stream.listen(
        _onEvent,
        onError: (Object error, StackTrace stackTrace) {
          _onStreamInterrupted(error);
        },
        onDone: () {
          _onStreamInterrupted(null);
        },
      );
    } catch (e) {
      _onStreamInterrupted(e);
    }
  }

  void _setConnectionState(NearbyBridgeConnectionState next) {
    if (_disposed && next != NearbyBridgeConnectionState.disposed) {
      return;
    }
    if (_connectionState == next) {
      return;
    }
    _connectionState = next;
    if (!_disposed) {
      _connectionStateNotifier.value = next;
    }
  }

  /// Handles both `onDone` and `onError`. The subscription is always replaced
  /// by a fresh one with capped exponential backoff. Retries never silently
  /// stop; the interrupted state stays observable until an event arrives.
  void _onStreamInterrupted(Object? error) {
    if (_disposed || _retryTimer != null) {
      return;
    }
    _lastStreamError = error;
    if (error == null) {
      _logger.fine('Nearby event stream closed; reconnecting');
    } else {
      _logger.warning('Nearby event stream error: $error');
    }
    _retryCount++;
    _setConnectionState(NearbyBridgeConnectionState.reconnecting);
    final delay = retryDelayFor(_retryCount);
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (_disposed) {
        return;
      }
      _setConnectionState(NearbyBridgeConnectionState.connecting);
      _subscribe();
    });
    final subscription = _subscription;
    _subscription = null;
    unawaited(subscription?.cancel());
  }

  Future<void> _pushInitialTrust() async {
    try {
      final trusted = ref.read(nearbyTrustProvider);
      if (trusted.isEmpty) {
        return;
      }
      await ref
          .redux(parentIsolateProvider)
          .dispatchAsync(
            IsolateNearbyTrustUpdateAction(
              rememberedFingerprints: <String>{for (final peer in trusted) peer.fingerprint},
              rememberedFingerprintByCandidate: _trustedCandidateMap(trusted),
            ),
          );
    } catch (e) {
      _logger.fine('Initial nearby trust push failed: $e');
    }
  }

  Map<String, String> _trustedCandidateMap(List<TrustedNearbyPeer> trusted) {
    final fingerprints = <String>{
      for (final peer in trusted) peer.fingerprint.toUpperCase(),
    };
    final attempt = _latestSnapshot.attempt;
    if (attempt == null) {
      return const <String, String>{};
    }
    return nearbyRememberedFingerprintByCandidate(
      candidateId: attempt.candidateId,
      peerFingerprint: attempt.peerFingerprint,
      isRemembered: (fingerprint) => fingerprints.contains(fingerprint.toUpperCase()),
    );
  }

  void _onEvent(NearbyRuntimeEvent event) {
    _retryCount = 0;
    _lastStreamError = null;
    _setConnectionState(NearbyBridgeConnectionState.connected);
    switch (event) {
      case NearbySnapshotEvent(:final snapshot):
        _latestSnapshot = snapshot;
        final attempt = snapshot.attempt;
        if (kDebugMode) {
          if (attempt == null) {
            debugPrint('NearbyTrace snap none candidates=${snapshot.candidates.length}');
          } else {
            final fails = attempt.pathFailures.entries.map((e) => '${e.key.name}:${e.value.name}').join(',');
            debugPrint(
              'NearbyTrace snap trace=${_shortTraceId(attempt.attemptId)} phase=${attempt.phase.name} path=${attempt.path?.name} epoch=${attempt.pathEpoch} '
              'host=${attempt.hotspotHostRole} local=${attempt.localRole} tried=${attempt.triedPaths.map((p) => p.name).join('+')} '
              'fails=[$fails] waiting=${attempt.waitingForRelease} committed=${attempt.targetCommitted} '
              'fail=${attempt.failure?.name} order=${attempt.pathOrder.map((p) => p.name).join('+')} '
              'lc=${attempt.localCapabilities.toRadixString(16)} rc=${attempt.remoteCapabilities.toRadixString(16)} '
              'hs=${attempt.peerVerified ? 1 : 0} confirm=${attempt.localConfirmed ? 1 : 0}/${attempt.remoteConfirmed ? 1 : 0}/${attempt.bothConfirmed ? 1 : 0} '
              'budget=${_remainingBudget(attempt.confirmDeadlineMs, snapshot.nowMs)}/${_remainingBudget(attempt.pathDeadlineMs, snapshot.nowMs)}/'
              '${_remainingBudget(attempt.linkDeadlineMs, snapshot.nowMs)}/${_remainingBudget(attempt.releaseDeadlineMs, snapshot.nowMs)} '
              'lan=${attempt.lanReachable ? 1 : 0}:${attempt.lanFailure?.name ?? '-'}'
              '${attempt.lanHttpStatus != null ? ':${attempt.lanHttpStatus}' : ''} '
              'handoff=${attempt.handoffCompleted ? 1 : 0} terminal=${attempt.terminal ? 1 : 0}',
            );
          }
        }
        if (attempt != null) {
          _attemptRids[attempt.attemptId] = attempt.rid;
          _cancelStalePrepareTimers(keepAttemptId: attempt.attemptId);
        } else {
          _cancelStalePrepareTimers(keepAttemptId: null);
        }
        if (snapshot.target != null) {
          _activeTarget = snapshot.target;
        }
        _reconcilePendingVerificationWithSnapshot(snapshot);
        _applySnapshot(snapshot);
        _schedulePendingVerification();
      case NearbyPlatformCapabilitiesEvent():
        _applyPlatformStatus(mapNearbyCapabilitiesToUiStatus(event));
      case NearbySessionTargetReadyEvent(:final target):
        _onTargetReady(target);
      case NearbySessionTargetClearedEvent(:final attemptId):
        if (attemptId == null || _activeTarget?.attemptId == attemptId) {
          _activeTarget = null;
        }
        final resolvedAttemptId = attemptId ?? _latestSnapshot.attempt?.attemptId;
        if (resolvedAttemptId != null) {
          _clearAttemptLocalState(resolvedAttemptId);
        } else {
          _clearPendingVerification(clearHandled: true);
        }
      case NearbyVerificationRequestedEvent(:final attemptId, :final peerFingerprint):
        _onVerificationRequested(attemptId: attemptId, peerFingerprint: peerFingerprint);
      case NearbyRememberPeerEvent(:final peerFingerprint):
        unawaited(
          _rememberPeer(
            peerFingerprint,
            displayName: _displayNameForAttempt(_latestSnapshot.attempt?.attemptId),
          ),
        );
      case NearbyForgetRememberedPeerEvent(:final peerFingerprint):
        unawaited(_forgetPeer(peerFingerprint));
      case NearbyAttemptCancellingEvent(:final attemptId):
        _cancelPrepareWait(attemptId);
        _clearPendingVerification(attemptId: attemptId, clearHandled: false);
        _onRuntimeCancel(attemptId);
      case NearbyCancelTransferEvent(:final attemptId, :final leaseId):
        _cancelPrepareWait(attemptId);
        _clearPendingVerification(attemptId: attemptId, clearHandled: false);
        _onRuntimeCancel(attemptId, leaseId: leaseId);
      case NearbyAttemptFailedEvent(:final attemptId):
        _clearAttemptLocalState(attemptId);
        _onRuntimeCancel(attemptId);
      case NearbyLanHandoffCompletedEvent(:final attemptId, :final path, :final target, :final handoff):
        if (kDebugMode) {
          debugPrint(
            'NearbyTrace handoff trace=${_shortTraceId(attemptId)} path=${path.name} handoff=${handoff ? 1 : 0}',
          );
        }
        _finishAttemptCleanly(attemptId: attemptId, target: target, dispatchIfMissing: true);
      case NearbyTransferCompletedEvent(:final attemptId, :final path, :final localRole, :final reason, :final handoff, :final target):
        if (kDebugMode) {
          debugPrint(
            'NearbyTrace done trace=${_shortTraceId(attemptId)} path=${path?.name} role=$localRole reason=$reason handoff=${handoff ? 1 : 0}',
          );
        }
        _finishAttemptCleanly(attemptId: attemptId, target: target, dispatchIfMissing: false);
      case NearbyRuntimeErrorEvent(:final code):
        if (kDebugMode) {
          debugPrint('NearbyTrace err code=$code');
        }
        _logger.fine('Nearby runtime error [$code]');
    }
  }

  void _applySnapshot(NearbySnapshot snapshot) {
    for (final candidate in snapshot.candidates) {
      _candidateDisplayNames[candidate.candidateId] = candidate.displayName;
    }
    try {
      ref.notifier(nearbyProvider).applySnapshot(NearbyUiSnapshot.fromJson(snapshot.toJson()));
    } catch (e) {
      _logger.warning('Applying nearby snapshot failed: $e');
    }
  }

  void _applyPlatformStatus(NearbyUiPlatformStatus status) {
    try {
      ref.notifier(nearbyProvider).applyPlatformStatus(status);
    } catch (e) {
      _logger.fine('Applying nearby platform status failed: $e');
    }
  }

  void _onTargetReady(NearbySessionTarget target) {
    _activeTarget = target;
    _clearPendingVerification(attemptId: target.attemptId, clearHandled: true);
    _traceTarget('target', target);
    if (target.localRole != kRoleSend) {
      if (target.path == NearbyPath.lan) {
        // Receiver completed the LAN control handoff: the ordinary v2 server
        // session owns the receive flow from here. Finish the Nearby attempt
        // and release its slot immediately (idempotent on new runtimes that
        // already ended the attempt and emitted the handoff events).
        _completeTarget(target);
        _cancelPrepareWait(target.attemptId);
        NearbyReceivePrepareTracker.clear(target.attemptId);
        if (_activeTarget?.attemptId == target.attemptId) {
          _activeTarget = null;
        }
        return;
      }
      // Non-LAN receiver: the sender will send the first prepare-upload through
      // the committed lease. If it never arrives, cancel and release the slot.
      _schedulePrepareWait(target);
      return;
    }
    if (!_startedAttempts.add(target.attemptId)) {
      return;
    }

    List<CrossFile> files;
    try {
      files = ref.read(selectedSendingFilesProvider);
    } catch (_) {
      files = const [];
    }
    if (files.isEmpty) {
      _cancelTarget(target);
      return;
    }

    if (target.path == NearbyPath.lan) {
      // D1 commits a LAN target directly with an empty lease id. The verified
      // endpoint of this attempt (remoteHost/remotePort, including any IPv6
      // scope) is the only address we may dial; the stored device only
      // contributes display metadata.
      final lanDevice = _resolveLanTargetDevice(target);
      if (lanDevice == null) {
        _cancelTarget(target);
        return;
      }
      unawaited(_runLanTargetSend(target: target, device: lanDevice, files: files));
      return;
    }

    if (target.leaseId.isEmpty) {
      // Never call nearbyDirectPrepare with an empty lease.
      _cancelTarget(target);
      return;
    }

    try {
      final sendNotifier = ref.notifier(sendProvider);
      if (sendNotifier.hasNearbySessionForAttempt(target.attemptId)) {
        return;
      }
      final alias = _displayNameForTarget(target);
      unawaited(
        sendNotifier
            .startNearbySession(
              target: target,
              files: files,
              background: false,
              alias: alias,
            )
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                _logger.warning('Starting nearby send session failed: $error');
              },
            ),
      );
    } catch (e) {
      _logger.warning('Starting nearby send session failed: $e');
    }
  }

  Device? _resolveLanTargetDevice(NearbySessionTarget target) {
    final host = target.remoteHost?.trim();
    final port = target.remotePort;
    final fingerprint = target.peerFingerprint.trim();
    if (host == null || host.isEmpty || port == null || port <= 0 || port > 65535 || fingerprint.isEmpty) {
      return null;
    }
    Device? stored;
    try {
      final devices = ref.read(nearbyDevicesProvider).devices;
      stored = NearbyLanEndpointSource.deviceForFingerprint(devices, fingerprint) ?? NearbyLanEndpointSource.deviceForFingerprint(devices, target.peerFingerprint);
    } catch (_) {
      stored = null;
    }
    var alias = stored?.alias.trim() ?? '';
    if (alias.isEmpty) {
      try {
        alias = _displayNameForTarget(target);
      } catch (_) {
        alias = '';
      }
    }
    return Device(
      signalingId: stored?.signalingId,
      ip: host,
      version: stored?.version ?? '',
      port: port,
      https: true,
      fingerprint: fingerprint,
      alias: alias,
      deviceModel: stored?.deviceModel,
      deviceType: stored?.deviceType ?? DeviceType.desktop,
      download: stored?.download ?? false,
      channels: stored?.channels ?? const [],
    );
  }

  Future<void> _runLanTargetSend({
    required NearbySessionTarget target,
    required Device device,
    required List<CrossFile> files,
  }) async {
    try {
      await ref
          .notifier(sendProvider)
          .startSession(
            target: device,
            files: files,
            background: false,
          );
    } catch (e) {
      _logger.warning('LAN send for nearby target failed: $e');
    } finally {
      if (_activeTarget?.attemptId == target.attemptId) {
        _activeTarget = null;
      }
      _completeTarget(target);
    }
  }

  void _completeTarget(NearbySessionTarget target) {
    if (!_rememberCompletedTarget(target.attemptId)) {
      return;
    }
    _dispatch(IsolateNearbySessionCompletedAction(attemptId: target.attemptId));
  }

  bool _rememberCompletedTarget(String attemptId) {
    if (!_completedTargets.add(attemptId)) {
      return false;
    }
    if (_completedTargets.length > 128) {
      _completedTargets.remove(_completedTargets.first);
    }
    return true;
  }

  void _cancelTarget(NearbySessionTarget target) {
    if (_activeTarget?.attemptId == target.attemptId) {
      _activeTarget = null;
    }
    _clearAttemptLocalState(target.attemptId);
    _dispatch(IsolateNearbyCancelAttemptAction(attemptId: target.attemptId));
  }

  void _clearAttemptLocalState(String attemptId) {
    if (_activeTarget?.attemptId == attemptId) {
      _activeTarget = null;
    }
    _cancelPrepareWait(attemptId);
    NearbyReceivePrepareTracker.clear(attemptId);
    _startedAttempts.remove(attemptId);
    _attemptRids.remove(attemptId);
    _clearPendingVerification(attemptId: attemptId, clearHandled: true);
  }

  /// Handles a terminal completion event (LAN handoff or v2 session finish)
  /// without ever dispatching a second SessionCompleted for the same attempt.
  void _finishAttemptCleanly({
    required String attemptId,
    required NearbySessionTarget? target,
    required bool dispatchIfMissing,
  }) {
    _cancelPrepareWait(attemptId);
    NearbyReceivePrepareTracker.clear(attemptId);
    if (dispatchIfMissing && target != null && !_completedTargets.contains(attemptId)) {
      _completeTarget(target);
    }
    if (_activeTarget?.attemptId == attemptId) {
      _activeTarget = null;
    }
    _startedAttempts.remove(attemptId);
    _attemptRids.remove(attemptId);
    _clearPendingVerification(attemptId: attemptId, clearHandled: true);
  }

  void _schedulePrepareWait(NearbySessionTarget target) {
    final attemptId = target.attemptId;
    if (_prepareWaitTimers.containsKey(attemptId) || NearbyReceivePrepareTracker.isPrepared(attemptId)) {
      return;
    }
    final timeout = _prepareWaitTimeout;
    if (timeout <= Duration.zero || _disposed) {
      return;
    }
    if (kDebugMode) {
      debugPrint(
        'NearbyTrace prepareWait trace=${_shortTraceId(attemptId)} ms=${timeout.inMilliseconds} path=${target.path.name}',
      );
    }
    _prepareWaitTimers[attemptId] = Timer(timeout, () {
      _prepareWaitTimers.remove(attemptId);
      if (_disposed) {
        return;
      }
      if (NearbyReceivePrepareTracker.isPrepared(attemptId)) {
        return;
      }
      final snapshotAttemptId = _latestSnapshot.attempt?.attemptId;
      final activeTargetId = _activeTarget?.attemptId;
      final stillCurrent = activeTargetId == attemptId || (activeTargetId == null && snapshotAttemptId == attemptId);
      if (!stillCurrent) {
        return;
      }
      if (kDebugMode) {
        debugPrint('NearbyTrace prepareTimeout trace=${_shortTraceId(attemptId)}');
      }
      _clearAttemptLocalState(attemptId);
      _dispatch(IsolateNearbyCancelAttemptAction(attemptId: attemptId));
    });
  }

  void _cancelPrepareWait(String attemptId) {
    _prepareWaitTimers.remove(attemptId)?.cancel();
  }

  void _cancelStalePrepareTimers({required String? keepAttemptId}) {
    if (_prepareWaitTimers.isEmpty) {
      return;
    }
    final stale = _prepareWaitTimers.keys.where((id) => id != keepAttemptId).toList(growable: false);
    for (final attemptId in stale) {
      _cancelPrepareWait(attemptId);
      NearbyReceivePrepareTracker.clear(attemptId);
    }
  }

  void _traceTarget(String kind, NearbySessionTarget target) {
    if (!kDebugMode) {
      return;
    }
    debugPrint(
      'NearbyTrace $kind trace=${_shortTraceId(target.attemptId)} path=${target.path.name} epoch=${target.pathEpoch ?? 0} '
      'role=${target.localRole} host=${target.remoteHost == null ? '-' : 'set'} port=${target.remotePort ?? '-'} '
      'lease=${target.leaseId.isEmpty ? 'empty' : 'set'}',
    );
  }

  static String _shortTraceId(String? value) {
    final input = value ?? '';
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  static String _remainingBudget(int? deadlineMs, int nowMs) {
    if (deadlineMs == null) {
      return '-';
    }
    return '${deadlineMs - nowMs}';
  }

  String? _markerForAttempt(String attemptId) {
    final attempt = _latestSnapshot.attempt;
    if (attempt != null && attempt.attemptId == attemptId) {
      final marker = nearbyMarkerFromRid(attempt.rid);
      if (marker.isNotEmpty) {
        return marker;
      }
      for (final candidate in _latestSnapshot.candidates) {
        if (candidate.candidateId == attempt.candidateId && candidate.marker.isNotEmpty) {
          return candidate.marker;
        }
      }
    }
    final rid = _attemptRids[attemptId];
    if (rid != null) {
      final marker = nearbyMarkerFromRid(rid);
      if (marker.isNotEmpty) {
        return marker;
      }
    }
    return null;
  }

  void _onVerificationRequested({
    required String attemptId,
    required String peerFingerprint,
  }) {
    final normalizedAttemptId = attemptId.trim();
    final normalizedFingerprint = peerFingerprint.trim();
    if (normalizedAttemptId.isEmpty || normalizedFingerprint.isEmpty) {
      return;
    }
    final key = '$normalizedAttemptId|${normalizedFingerprint.toUpperCase()}';
    if (!_handledVerificationKeys.add(key)) {
      return;
    }
    _pendingVerification = _PendingNearbyVerification(
      attemptId: normalizedAttemptId,
      peerFingerprint: normalizedFingerprint,
      marker: _markerForAttempt(normalizedAttemptId),
      key: key,
    );
    _schedulePendingVerification();
  }

  void _reconcilePendingVerificationWithSnapshot(NearbySnapshot snapshot) {
    final pending = _pendingVerification;
    if (pending == null) {
      return;
    }
    final attempt = snapshot.attempt;
    if (attempt == null || attempt.attemptId != pending.attemptId || attempt.phase != NearbyPhase.verifying) {
      // Keep the handled key for this attempt so a duplicate request event
      // cannot re-open the dialog; the key is removed when the attempt ends.
      _clearPendingVerification(attemptId: pending.attemptId, clearHandled: false);
    }
  }

  void _clearPendingVerification({String? attemptId, bool clearHandled = false}) {
    final pending = _pendingVerification;
    if (attemptId == null) {
      _pendingVerification = null;
      if (clearHandled) {
        _handledVerificationKeys.clear();
      }
      return;
    }
    if (pending != null && pending.attemptId == attemptId) {
      _pendingVerification = null;
    }
    if (clearHandled) {
      _handledVerificationKeys.removeWhere((key) => key.startsWith('$attemptId|'));
    }
  }

  BuildContext? _resolveNavigatorContext() {
    final provider = _navigatorContextProvider;
    if (provider != null) {
      try {
        return provider();
      } catch (_) {
        return null;
      }
    }
    try {
      return Routerino.navigatorKey.currentContext;
    } catch (_) {
      return null;
    }
  }

  void _schedulePendingVerification() {
    if (_disposed || _pendingVerification == null || _presentingVerification || _verificationScheduled) {
      return;
    }
    _verificationScheduled = true;
    unawaited(
      Future<void>.microtask(() {
        _verificationScheduled = false;
        _presentPendingVerification();
      }),
    );
  }

  void _schedulePostFrameVerificationRetry() {
    if (_disposed || _pendingVerification == null || _postFrameVerificationRetryScheduled) {
      return;
    }
    _postFrameVerificationRetryScheduled = true;
    try {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _postFrameVerificationRetryScheduled = false;
        if (!_disposed) {
          _presentPendingVerification();
        }
      });
    } catch (_) {
      _postFrameVerificationRetryScheduled = false;
    }
  }

  void _presentPendingVerification() {
    final pending = _pendingVerification;
    if (pending == null || _presentingVerification || _disposed) {
      return;
    }
    final context = _resolveNavigatorContext();
    if (context == null || !context.mounted) {
      // The navigator is not mounted yet (or no foreground UI exists in
      // tests). Keep the request pending and retry on the next snapshot/frame.
      _schedulePostFrameVerificationRetry();
      return;
    }
    _presentingVerification = true;
    final presenter = _verificationPresenter ?? presentNearbyVerificationDialogForAttempt;
    Future<void> future;
    try {
      future = presenter(
        context: context,
        attemptId: pending.attemptId,
        peerFingerprint: pending.peerFingerprint,
        marker: pending.marker,
      );
    } catch (e) {
      _presentingVerification = false;
      _logger.fine('Showing nearby verification dialog failed: $e');
      return;
    }
    unawaited(
      future.then<void>(
        (_) {
          _presentingVerification = false;
          if (_pendingVerification?.key == pending.key) {
            _pendingVerification = null;
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          _presentingVerification = false;
          _logger.fine('Showing nearby verification dialog failed: $error');
        },
      ),
    );
  }

  String _displayNameForAttempt(String? attemptId) {
    final attempt = _latestSnapshot.attempt;
    if (attempt == null || (attemptId != null && attempt.attemptId != attemptId)) {
      return '';
    }
    for (final candidate in _latestSnapshot.candidates) {
      if (candidate.candidateId == attempt.candidateId) {
        final name = candidate.displayName?.trim();
        if (name != null && name.isNotEmpty) {
          return name;
        }
      }
    }
    return _candidateDisplayNames[attempt.candidateId]?.trim() ?? '';
  }

  String _displayNameForTarget(NearbySessionTarget target) {
    final attempt = _latestSnapshot.attempt;
    if (attempt != null && attempt.attemptId == target.attemptId) {
      final name = _displayNameForAttempt(attempt.attemptId);
      if (name.isNotEmpty) {
        return name;
      }
    }
    return t.nearby.send.temporaryName(marker: nearbyMarkerFromRid(target.rid));
  }

  Future<void> _rememberPeer(String fingerprint, {String? displayName}) async {
    try {
      await ref.notifier(nearbyTrustProvider).remember(fingerprint: fingerprint, displayName: displayName);
    } catch (e) {
      _logger.warning('Remembering nearby peer failed: $e');
    }
  }

  Future<void> _forgetPeer(String fingerprint) async {
    try {
      await ref.notifier(nearbyTrustProvider).revoke(fingerprint, notifyCoordinator: false);
    } catch (e) {
      _logger.warning('Forgetting nearby peer failed: $e');
    }
  }

  void _onRuntimeCancel(String attemptId, {String? leaseId}) {
    try {
      ref.notifier(sendProvider).onNearbyRuntimeCancel(attemptId, leaseId: leaseId);
    } catch (e) {
      _logger.fine('Handling nearby runtime cancel failed: $e');
    }
  }

  NearbyLanEndpointSnapshot _resolveLanSnapshot(String fingerprint) {
    try {
      _lanEndpoints.updateFromDevices(ref.read(nearbyDevicesProvider).devices);
    } catch (e) {
      _logger.fine('Refreshing nearby LAN endpoints failed: $e');
    }
    return _lanEndpoints.snapshotFor(fingerprint);
  }

  List<NearbyLanEndpoint> _resolveLanEndpoints(String fingerprint) {
    return _resolveLanSnapshot(fingerprint).endpoints;
  }

  void _dispatch(AsyncReduxAction<IsolateController, ParentIsolateState> action) {
    try {
      unawaited(
        _dispatchAsync(action).then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            _logger.fine('Nearby bridge action failed: $error');
          },
        ),
      );
    } catch (e) {
      _logger.fine('Nearby bridge action could not be dispatched: $e');
    }
  }

  Future<void> _dispatchAsync(AsyncReduxAction<IsolateController, ParentIsolateState> action) {
    final override = _actionDispatch;
    if (override != null) {
      return override(action);
    }
    return ref.redux(parentIsolateProvider).dispatchAsync(action);
  }
}

/// Real [NearbyActions] implementation bound in the app container.
class NearbyBridgeActions implements NearbyActions {
  NearbyBridgeActions(this._bridge);

  final NearbyBridge _bridge;

  Ref get _ref => _bridge.ref;

  Future<void> _dispatch(AsyncReduxAction<IsolateController, ParentIsolateState> action) {
    return _bridge._dispatchAsync(action);
  }

  @override
  Future<void> startScan({required int durationMs}) {
    return _dispatch(IsolateNearbyStartSearchAction(durationMs: durationMs));
  }

  @override
  Future<void> stopScan() {
    return _dispatch(IsolateNearbyStopSearchAction());
  }

  @override
  Future<void> setAdvertising(bool enabled) {
    return _dispatch(
      IsolateNearbySetAdvertisingAction(
        enabled: enabled,
        durationMs: enabled ? kNearbyVisibilityDurationMs : null,
      ),
    );
  }

  @override
  Future<void> selectCandidate(NearbyUiCandidate candidate) {
    _bridge._candidateDisplayNames[candidate.candidateId] = candidate.displayName;
    return _dispatch(IsolateNearbySelectCandidateAction(candidateId: candidate.candidateId));
  }

  @override
  Future<void> cancelAttempt(String attemptId) {
    return _dispatch(IsolateNearbyCancelAttemptAction(attemptId: attemptId));
  }

  @override
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    required bool rememberDevice,
  }) {
    return _dispatch(
      IsolateNearbyVerificationAction(
        attemptId: attemptId,
        accepted: true,
        remember: rememberDevice,
      ),
    );
  }

  @override
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  }) {
    return _dispatch(
      IsolateNearbyVerificationAction(
        attemptId: attemptId,
        accepted: false,
        remember: false,
      ),
    );
  }

  @override
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    final displayName = _bridge._displayNameForAttempt(attemptId);
    await _ref
        .notifier(nearbyTrustProvider)
        .remember(
          fingerprint: peerFingerprint,
          displayName: displayName.isEmpty ? null : displayName,
        );
  }

  @override
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities}) async {
    try {
      final event = await _ref.redux(parentIsolateProvider).dispatchAsyncTakeResult(nearbyRefreshCapabilitiesActionFor(requestCapabilities));
      return mapNearbyCapabilitiesToUiStatus(event);
    } catch (e) {
      _logger.fine('Refreshing nearby capabilities failed: $e');
      return null;
    }
  }

  @override
  Future<void> setForeground(bool foreground) {
    return _dispatch(IsolateNearbyForegroundAction(foreground: foreground));
  }

  @override
  Future<void> openSettings() async {
    try {
      await SystemSettings.app();
    } catch (e) {
      _logger.warning('Opening system settings failed: $e');
    }
  }
}

class _PendingNearbyVerification {
  final String attemptId;
  final String peerFingerprint;
  final String? marker;
  final String key;

  const _PendingNearbyVerification({
    required this.attemptId,
    required this.peerFingerprint,
    required this.marker,
    required this.key,
  });
}
