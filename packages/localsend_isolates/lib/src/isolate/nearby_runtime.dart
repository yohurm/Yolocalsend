import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';
import 'package:localsend_isolates/util/nearby_rust_bridge.dart';
import 'package:logging/logging.dart';

final _logger = Logger('NearbyRuntime');

/// Cooperative FIFO used by runtime state mutations.
///
/// Every `await` continuation of a coroutine launched in [zone] is rescheduled
/// through [_tail], so state stays single-threaded while a suspended coroutine
/// (for example one waiting for a platform call) yields the lane to control
/// events, coordinator updates and close notifications.
class _SerialLane {
  _SerialLane(this.name, this._hostZone) {
    zone = _hostZone.fork(
      specification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, callback) {
          final scheduled = enqueue<void>(() {
            zone.run(callback);
          });
          unawaited(
            scheduled.catchError((Object error, StackTrace stackTrace) {
              _logger.fine('$name continuation failed: $error', error, stackTrace);
            }),
          );
        },
      ),
    );
  }

  final String name;
  final Zone _hostZone;
  late final Zone zone;
  Future<void> _tail = Future<void>.value();
  final Set<Future<void>> _inFlight = <Future<void>>{};

  Future<void> get tail => _tail;

  bool get hasInFlight => _inFlight.isNotEmpty;

  Future<T> enqueue<T>(FutureOr<T> Function() action) {
    final completer = Completer<T>();
    final step = _hostZone.run(
      () => _tail.then((_) {
        if (completer.isCompleted) return;
        try {
          final result = zone.run(action);
          if (result is Future<T>) {
            _hostZone.run(() {
              unawaited(
                result.then(
                  (value) {
                    if (!completer.isCompleted) completer.complete(value);
                  },
                  onError: (Object error, StackTrace stackTrace) {
                    if (!completer.isCompleted) completer.completeError(error, stackTrace);
                  },
                ),
              );
            });
          } else {
            completer.complete(result);
          }
        } catch (error, stackTrace) {
          if (!completer.isCompleted) completer.completeError(error, stackTrace);
        }
      }),
    );
    _tail = _hostZone.run(
      () => step.catchError((Object error, StackTrace stackTrace) {
        _logger.fine('$name lane failed: $error', error, stackTrace);
      }),
    );
    final tracked = _hostZone.run(
      () => completer.future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {},
      ),
    );
    _inFlight.add(tracked);
    _hostZone.run(() {
      unawaited(
        tracked.whenComplete(() {
          _inFlight.remove(tracked);
        }),
      );
    });
    return completer.future;
  }

  Future<void> flush({DateTime? deadline}) async {
    while (true) {
      final tailSnapshot = _tail;
      if (deadline == null) {
        await _hostZone.run(() => tailSnapshot);
      } else {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) return;
        await _hostZone.run(
          () => Future.any<void>(<Future<void>>[tailSnapshot, Future<void>.delayed(remaining)]),
        );
      }
      final pending = List<Future<void>>.of(_inFlight);
      if (pending.isNotEmpty) {
        if (deadline == null) {
          await _hostZone.run(() => Future.wait<void>(pending));
        } else {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) return;
          await _hostZone.run(
            () => Future.any<void>(<Future<void>>[
              Future.wait<void>(pending),
              Future<void>.delayed(remaining),
            ]),
          );
        }
      }
      await _hostZone.run(() => Future<void>.delayed(Duration.zero));
      if (identical(tailSnapshot, _tail) && _inFlight.isEmpty) return;
      if (deadline != null && !DateTime.now().isBefore(deadline)) return;
    }
  }
}

/// Strict FIFO for one control transport. Unlike [_SerialLane], an operation
/// keeps ownership of the transport until its awaited platform call finishes,
/// so feeds and outbound writes of one session can never overlap or reorder.
class _ControlIoExecutor {
  _ControlIoExecutor(this.name, this._hostZone);

  final String name;
  final Zone _hostZone;
  Future<void> _tail = Future<void>.value();
  final Set<Future<void>> _inFlight = <Future<void>>{};

  Future<void> get tail => _tail;

  bool get hasInFlight => _inFlight.isNotEmpty;

  Future<T> run<T>(FutureOr<T> Function() action) {
    final completer = Completer<T>();
    _tail = _hostZone.run(
      () => _tail.then((_) async {
        try {
          final result = await action();
          if (!completer.isCompleted) completer.complete(result);
        } catch (error, stackTrace) {
          if (!completer.isCompleted) completer.completeError(error, stackTrace);
        }
      }),
    );
    final tracked = _hostZone.run(
      () => completer.future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {},
      ),
    );
    _inFlight.add(tracked);
    _hostZone.run(() {
      unawaited(
        tracked.whenComplete(() {
          _inFlight.remove(tracked);
        }),
      );
    });
    return completer.future;
  }

  Future<void> flush({DateTime? deadline}) async {
    while (true) {
      final tailSnapshot = _tail;
      if (deadline == null) {
        await _hostZone.run(() => tailSnapshot);
      } else {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) return;
        await _hostZone.run(
          () => Future.any<void>(<Future<void>>[tailSnapshot, Future<void>.delayed(remaining)]),
        );
      }
      final pending = List<Future<void>>.of(_inFlight);
      if (pending.isNotEmpty) {
        if (deadline == null) {
          await _hostZone.run(() => Future.wait<void>(pending));
        } else {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) return;
          await _hostZone.run(
            () => Future.any<void>(<Future<void>>[
              Future.wait<void>(pending),
              Future<void>.delayed(remaining),
            ]),
          );
        }
      }
      await _hostZone.run(() => Future<void>.delayed(Duration.zero));
      if (identical(tailSnapshot, _tail) && _inFlight.isEmpty) return;
      if (deadline != null && !DateTime.now().isBefore(deadline)) return;
    }
  }
}

class _PlatformTaskCancelled implements Exception {
  final String label;

  const _PlatformTaskCancelled(this.label);

  @override
  String toString() => 'platform task cancelled: $label';
}

/// Logical cancellation handle for one potentially long platform call.
///
/// Cancellation releases the awaiting coroutine immediately; the underlying
/// platform Future keeps running and is tracked by [NearbyRuntime._asyncTasks]
/// so late results are still observed and cleaned up.
class _CancellablePlatformTask<T> {
  _CancellablePlatformTask(this.label, this.rawFuture) {
    unawaited(
      rawFuture.then(
        (value) {
          if (!_cancelled && !_result.isCompleted) _result.complete(value);
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!_cancelled && !_result.isCompleted) _result.completeError(error, stackTrace);
        },
      ),
    );
    // Avoid an unhandled error if the owner drops the handle after cancelling.
    unawaited(_result.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
  }

  final String label;
  final Future<T> rawFuture;
  final Completer<T> _result = Completer<T>();
  bool _cancelled = false;

  Future<T> get future => _result.future;

  bool get cancelled => _cancelled;

  bool get isCompleted => _result.isCompleted;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    if (!_result.isCompleted) {
      _result.completeError(_PlatformTaskCancelled(label), StackTrace.current);
    }
  }
}

/// Parent-side port to the coordinator host running in the discovery isolate.
abstract class NearbyDiscoveryPort {
  Stream<NearbyHostUpdate> get updates;

  Future<void> start();

  Future<void> configure(NearbyHostConfig config);

  Future<void> apply(NearbyEvent event);

  Future<void> updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  });

  Future<void> tick();

  Future<void> reset();

  Future<void> dispose();
}

typedef NearbyLanEndpointResolver = List<NearbyLanEndpoint> Function(String fingerprint);
typedef NearbyLanEndpointSnapshotResolver = NearbyLanEndpointSnapshot Function(String fingerprint);

/// Fixed-fingerprint HTTPS `/api/localsend/v2/info` probe. Inject the real
/// pinned probe from T1 (or feed results with `IsolateNearbyLanReachabilityAction`).
abstract class NearbyLanProbe {
  Future<bool> probe({required String fingerprint, required String host, required int port});
}

/// Optional detailed probe interface; implementers keep [NearbyLanProbe] too.
abstract class NearbyDetailedLanProbe {
  Future<NearbyLanProbeResult> probeDetailed({required String fingerprint, required String host, required int port});
}

/// Optional native refresh hook used before proposing Direct when no current
/// DNS-SD service handle is known. Implementations must return within [timeout]
/// (the runtime also enforces the bound).
abstract class NearbyDirectServiceRefresher {
  Future<void> refreshDirectServices({required Duration timeout});
}

/// Optional native write-drain barrier. `writeControl` returning true only
/// means "accepted"; this hook resolves once the carrier actually wrote/handled
/// the queued bytes (or returns false at the deadline).
abstract class NearbyControlWriteReceiptSource {
  Future<bool> awaitControlDrained({required String transportId, required Duration timeout});
}

/// Process-wide hooks used by the default controller wiring. T1 may set these
/// before starting nearby discovery to supply the LAN endpoint resolver and the
/// pinned HTTPS probe implementation.
abstract final class NearbyRuntimeHooks {
  static NearbyLanEndpointResolver? lanEndpointResolver;
  static NearbyLanEndpointSnapshotResolver? lanEndpointSnapshotResolver;
  static NearbyLanProbe? lanProbe;
}

const int _maxEarlyControlBytes = 8192;
const int _maxPendingControlMessages = 64;
const int _maxPendingControlBytes = 65536;
// Bounded retries for entranceEnd when a session just finished and the Rust
// side still reports an active non-LAN lease/bind for a few milliseconds.
const int _maxEntranceEndAttempts = 20;

class _ControlSession {
  final String controlId;
  final String? transportId;
  String? attemptId;
  final String kind;
  final bool tlsClient;
  final int? maxMessageSize;
  String? peerFingerprint;
  bool handshakeDone = false;
  bool helloSent = false;

  /// ControlConnected has been applied for this session (outbound handshake
  /// completed including LAN probe, or inbound Hello accepted).
  bool ready = false;
  bool awaitingProbe = false;
  int probeToken = 0;
  bool closed = false;

  /// Entered closing: new work for this attempt is rejected, but the session
  /// stays alive until its terminal frame was handed to the carrier.
  bool closing = false;
  bool terminalWritten = false;
  final List<String> cleanupErrors = <String>[];
  final List<String> pendingMessages = <String>[];
  int pendingBytes = 0;

  _ControlSession({
    required this.controlId,
    required this.transportId,
    required this.attemptId,
    required this.kind,
    required this.tlsClient,
    this.maxMessageSize,
  });
}

class _PendingControlConnection {
  final String transportId;
  final String attemptId;
  final int localRole;
  final String kind;

  const _PendingControlConnection({
    required this.transportId,
    required this.attemptId,
    required this.localRole,
    required this.kind,
  });
}

class _LinkParams {
  final String? awarePassphrase;
  final String? ssid;
  final String? passphrase;
  final String? joinKey;
  final String? securityType;

  const _LinkParams({this.awarePassphrase, this.ssid, this.passphrase, this.joinKey, this.securityType});
}

/// Unified resource record for one opened data path (F13).
class _PathRecord {
  final String pathHandle;
  final String attemptId;
  final int pathEpoch;
  final NearbyPath path;
  final int localRole;
  final int deadlineMs;

  bool hotspotHost = false;
  bool waitingForParams = false;
  bool linkReadyReceived = false;
  bool linkReadyReported = false;
  bool failureReported = false;
  bool nativeClosed = false;
  bool closeRequested = false;
  bool closeInFlight = false;
  bool closedPathSent = false;
  bool neverOpened = false;
  String? releaseReason;
  String? lastCloseError;
  DateTime? lastCloseAttemptAt;
  String? bindExpectFailedReason;

  String? leaseId;
  bool leaseClosing = false;
  bool leaseReleased = false;
  String? leaseError;
  DateTime? lastLeaseAttemptAt;
  bool releasedReported = false;
  _CancellablePlatformTask<dynamic>? openTask;
  _CancellablePlatformTask<dynamic>? closeTask;

  String? remoteHost;
  int? remotePort;
  String? remoteStreamId;
  String? localAddress;
  String? interfaceName;
  String? networkRef;
  String? awarePassphrase;
  String? ssid;
  String? passphrase;
  String? securityType;
  NearbyHotspotInfo? hotspotInfo;

  _PathRecord({
    required this.pathHandle,
    required this.attemptId,
    required this.pathEpoch,
    required this.path,
    required this.localRole,
    required this.deadlineMs,
  });

  bool get leaseConfirmed => leaseId == null || leaseId!.isEmpty || leaseReleased;

  bool get fullyReleased => nativeClosed && leaseConfirmed;

  bool get releaseRequested => closeRequested;
}

class _PendingBind {
  final String attemptId;
  final int pathEpoch;
  final String leaseId;
  final String ticket;
  final int? senderPort;
  final int? reverseStreamId;

  const _PendingBind({
    required this.attemptId,
    required this.pathEpoch,
    required this.leaseId,
    required this.ticket,
    required this.senderPort,
    required this.reverseStreamId,
  });
}

class _LanProbeOutcome {
  final bool reachable;
  final String? host;
  final int? port;
  final int generation;
  final NearbyFailure? failure;
  final int? httpStatus;

  const _LanProbeOutcome({
    required this.reachable,
    required this.host,
    required this.port,
    required this.generation,
    this.failure,
    this.httpStatus,
  });
}

/// Main-isolate nearby orchestration.
///
/// Owns the real native adapter, subscribes to the single Rust engine event
/// stream, sends coordinator events to the discovery isolate and executes the
/// returned [NearbyEffect]s in order.
class NearbyRuntime {
  NearbyRuntime({
    required NearbyNativeAdapter adapter,
    required NearbyRustBridge bridge,
    required NearbyDiscoveryPort discovery,
    required int Function() localPort,
    StoredSecurityContext? Function()? securityContext,
    Future<void> Function(NearbyUploadEngineEvent event)? forwardUploadEvent,
    NearbyLanEndpointResolver? lanEndpointResolver,
    NearbyLanEndpointSnapshotResolver? lanEndpointSnapshotResolver,
    NearbyLanProbe? lanProbe,
    Duration lanProbeTimeout = const Duration(seconds: 3),
    Duration lanProbePerEndpointTimeout = const Duration(milliseconds: 1500),
    int lanProbeConcurrency = 2,
    Duration directServiceRefreshTimeout = const Duration(seconds: 2),
    Duration terminalWriteTimeout = const Duration(milliseconds: 2000),
    int Function(NearbyCapabilities capabilities)? localRolesResolver,
    bool serverHealthy = false,
    bool serverTls = false,
    int? serverPort,
    String? serverCertificateHash,
    bool serverV2Enabled = true,
  }) : _adapter = adapter,
       _bridge = bridge,
       _discovery = discovery,
       _localPort = localPort,
       _securityContext = securityContext,
       _forwardUploadEvent = forwardUploadEvent,
       _lanEndpointResolver = lanEndpointResolver,
       _lanEndpointSnapshotResolver = lanEndpointSnapshotResolver,
       _lanProbe = lanProbe,
       _lanProbeTimeout = lanProbeTimeout,
       _lanProbePerEndpointTimeout = lanProbePerEndpointTimeout,
       _lanProbeConcurrency = lanProbeConcurrency < 1 ? 1 : lanProbeConcurrency,
       _directServiceRefreshTimeout = directServiceRefreshTimeout,
       _terminalWriteTimeout = terminalWriteTimeout,
       _localRolesResolver = localRolesResolver,
       _serverHealthy = serverHealthy,
       _serverTls = serverTls,
       _serverPort = serverPort,
       _serverCertificateHash = serverCertificateHash,
       _serverV2Enabled = serverV2Enabled {
    _hostZone = Zone.current;
    _stateLane = _SerialLane('state', _hostZone);
  }

  final NearbyNativeAdapter _adapter;
  final NearbyRustBridge _bridge;
  final NearbyDiscoveryPort _discovery;
  final int Function() _localPort;
  final StoredSecurityContext? Function()? _securityContext;
  final Future<void> Function(NearbyUploadEngineEvent event)? _forwardUploadEvent;
  final NearbyLanEndpointResolver? _lanEndpointResolver;
  final NearbyLanEndpointSnapshotResolver? _lanEndpointSnapshotResolver;
  final NearbyLanProbe? _lanProbe;
  final Duration _lanProbeTimeout;
  final Duration _lanProbePerEndpointTimeout;
  final int _lanProbeConcurrency;
  final Duration _directServiceRefreshTimeout;
  final Duration _terminalWriteTimeout;
  final int Function(NearbyCapabilities capabilities)? _localRolesResolver;

  final StreamController<NearbyRuntimeEvent> _events = StreamController<NearbyRuntimeEvent>.broadcast();

  late final Zone _hostZone;
  late final _SerialLane _stateLane;
  Future<void> _orderedHostWorkTail = Future<void>.value();
  Future<void> _criticalEffectsTail = Future<void>.value();
  Future<void>? _startFuture;
  bool _started = false;
  bool _disposed = false;

  StreamSubscription<NearbyHostUpdate>? _hostSubscription;
  StreamSubscription<NearbyNativeEvent>? _nativeSubscription;
  StreamSubscription<NearbyRustEvent>? _rustSubscription;

  NearbySnapshot _latestSnapshot = const NearbySnapshot.empty();
  NearbySessionTarget? _latestTarget;

  NearbyCapabilities _capabilities = const NearbyCapabilities();
  int _localRoles = kRoleSend | kRoleReceive;
  int _localCapabilities = 0;
  Set<NearbyPath> _availablePaths = <NearbyPath>{NearbyPath.lan};
  String? _configuredHash;
  bool _configureFailed = false;

  // Server health (F16).
  bool _serverHealthy;
  bool _serverTls;
  int? _serverPort;
  String? _serverCertificateHash;
  bool _serverV2Enabled;

  // Entrance restriction state (F01).
  BigInt? _entranceGen;
  bool _entranceActive = false;
  bool _entranceEndRequested = false;
  NearbyFailure? _entranceLastFailure;
  DateTime? _lastEntranceFallbackAttempt;
  bool _entranceFailureAbort = false;
  int _entranceEndAttempts = 0;

  // LAN reachability epoch (F12).
  int _networkEpoch = 0;
  final Map<String, _LanProbeOutcome> _lanProbeCache = <String, _LanProbeOutcome>{};
  final Map<String, Future<_LanProbeOutcome>> _lanProbeInFlight = <String, Future<_LanProbeOutcome>>{};
  final Map<String, String> _lanEndpointSignatureByAttempt = <String, String>{};
  final Map<String, String> _lanReprobeCheckKeyByAttempt = <String, String>{};
  final Set<String> _finalLanEvaluatedAttempts = <String>{};

  // R1 closing state: one terminal frame per attempt, written before cleanup.
  final Set<String> _closingAttemptIds = <String>{};
  final LinkedHashSet<String> _completedAttemptIds = LinkedHashSet<String>();
  final Map<String, Future<void>> _terminalDeliveries = <String, Future<void>>{};
  final Map<String, List<String>> _cleanupErrorsByAttempt = <String, List<String>>{};

  // R2 Direct service-handle refresh waiters keyed by attempt.
  final Map<String, Completer<String?>> _directHandleWaiters = <String, Completer<String?>>{};

  final Map<String, _ControlSession> _controlsById = <String, _ControlSession>{};
  final Map<String, _ControlSession> _controlsByTransport = <String, _ControlSession>{};
  final Map<String, _ControlSession> _controlsByAttempt = <String, _ControlSession>{};
  final Map<String, _PendingControlConnection> _pendingControls = <String, _PendingControlConnection>{};
  final Set<String> _overflowControlTransports = <String>{};
  final LinkedHashSet<String> _closedControlTransports = LinkedHashSet<String>();

  // Per-transport control I/O lanes and their attachment/early-buffer state.
  final Map<String, _ControlIoExecutor> _controlIoExecutors = <String, _ControlIoExecutor>{};
  final Map<String, _ControlSession> _ioControlByTransport = <String, _ControlSession>{};
  final Map<String, List<List<int>>> _ioEarlyControlChunks = <String, List<List<int>>>{};
  final Set<String> _ioOverflowedTransports = <String>{};

  final Map<String, _CancellablePlatformTask<dynamic>> _platformTasksByKey = <String, _CancellablePlatformTask<dynamic>>{};

  final Map<String, Map<NearbySource, List<String>>> _sourceHandlesByAttempt = <String, Map<NearbySource, List<String>>>{};
  final Map<String, _PathRecord> _pathRecords = <String, _PathRecord>{};
  final Map<String, String> _interfaceIps = <String, String>{};
  final LinkedHashSet<String> _releasedPathHandles = LinkedHashSet<String>();
  final LinkedHashSet<String> _reportedLinkFailures = LinkedHashSet<String>();
  final LinkedHashSet<String> _cleanedAttemptIds = LinkedHashSet<String>();
  final Map<String, _LinkParams> _linkParams = <String, _LinkParams>{};
  final Map<String, _PendingBind> _pendingBinds = <String, _PendingBind>{};
  final Set<String> _bindExpectRegistered = <String>{};
  String? _lastAttemptId;

  // Progress coalescing (F20).
  final Map<int, double> _pendingProgressById = <int, double>{};
  Timer? _progressTimer;
  bool _progressFlushInFlight = false;
  Timer? _pathRetryTimer;

  final Set<Future<void>> _asyncTasks = <Future<void>>{};

  Stream<NearbyRuntimeEvent> get events => _events.stream;

  NearbySnapshot get latestSnapshot => _latestSnapshot;

  NearbySessionTarget? get latestTarget => _latestTarget;

  int get localRoles => _localRoles;

  int get localCapabilities => _localCapabilities;

  int get localPort => _requireServerPort() ?? 0;

  bool get isStarted => _started;

  /// Diagnostics for regression tests: pending per-attempt secrets/caches must
  /// be emptied as soon as an attempt binds or ends (F19).
  int get debugLinkParamsCount => _linkParams.length;
  int get debugPendingBindsCount => _pendingBinds.length;
  int get debugBindExpectCount => _bindExpectRegistered.length;
  int get debugPathRecordCount => _pathRecords.length;

  bool get _directAvailable {
    if (!_serverHealthy || !_serverTls || !_serverV2Enabled) return false;
    final port = _serverPort;
    if (port == null || port <= 0) return false;
    final contextHash = _securityContext?.call()?.certificateHash;
    if (contextHash == null || _serverCertificateHash != contextHash) return false;
    if (_configureFailed) return false;
    if (_configuredHash == null || _configuredHash != contextHash) return false;
    return true;
  }

  int? _requireServerPort() {
    if (!_directAvailable) return null;
    final port = _serverPort ?? _localPort();
    if (port <= 0) return null;
    return port;
  }

  /// LAN paths use the real local server port without the nearby-direct mTLS
  /// preconditions, so LAN behavior stays independent of nearby gating (F16).
  int? _lanReadyPort() {
    if (!_serverHealthy) return null;
    final port = _serverPort ?? _localPort();
    if (port <= 0) return null;
    return port;
  }

  Future<T> _enqueue<T>(FutureOr<T> Function() action) {
    return _stateLane.enqueue(action);
  }

  /// Waits until every currently queued runtime action and host update has
  /// been processed. Does not wait for out-of-queue LAN probes; use
  /// [flushAll] when a test needs probe completion too. Primarily useful to
  /// make tests deterministic.
  Future<void> flush() async {
    while (true) {
      await _stateLane.flush();
      for (final executor in List<_ControlIoExecutor>.of(_controlIoExecutors.values)) {
        await executor.flush();
      }
      await Future<void>.delayed(Duration.zero);
      if (!_stateLane.hasInFlight && _controlIoExecutors.values.every((executor) => !executor.hasInFlight)) {
        return;
      }
    }
  }

  /// Waits for queued work as well as out-of-queue probe/upload tasks.
  Future<void> flushAll({Duration timeout = const Duration(seconds: 6)}) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      await _stateLane.flush(deadline: deadline);
      for (final executor in List<_ControlIoExecutor>.of(_controlIoExecutors.values)) {
        await executor.flush(deadline: deadline);
      }
      final tasks = List<Future<void>>.of(_asyncTasks);
      if (tasks.isNotEmpty) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining > Duration.zero) {
          await Future.any<void>(<Future<void>>[
            Future.wait<void>(tasks.map((task) => task.catchError((Object _) {}))),
            Future<void>.delayed(remaining),
          ]);
        }
      }
      await Future<void>.delayed(Duration.zero);
      if (_asyncTasks.isEmpty && !_stateLane.hasInFlight && _controlIoExecutors.values.every((executor) => !executor.hasInFlight)) {
        final again = List<Future<void>>.of(_asyncTasks);
        if (again.isEmpty) {
          final tail = _stateLane.tail;
          await tail;
          if (identical(tail, _stateLane.tail) && _asyncTasks.isEmpty && !_stateLane.hasInFlight) return;
        }
      }
      if (DateTime.now().isAfter(deadline)) return;
    }
  }

  void _trackAsync(Future<void> task) {
    late Future<void> guarded;
    guarded = task
        .catchError((Object error, StackTrace stackTrace) {
          _logger.fine('Nearby async task failed: $error', error, stackTrace);
        })
        .whenComplete(() {
          _asyncTasks.remove(guarded);
        });
    _asyncTasks.add(guarded);
  }

  _CancellablePlatformTask<T> _startPlatformTask<T>(String key, Future<T> Function() action) {
    final previous = _platformTasksByKey.remove(key);
    previous?.cancel();
    final raw = Future<T>.sync(action);
    final handle = _CancellablePlatformTask<T>(key, raw);
    _platformTasksByKey[key] = handle;
    _trackAsync(
      raw.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {},
      ),
    );
    return handle;
  }

  void _cancelPlatformTask(String key) {
    final handle = _platformTasksByKey.remove(key);
    handle?.cancel();
  }

  void _cancelPlatformTasksWithPrefix(String prefix) {
    final keys = _platformTasksByKey.keys.where((key) => key.startsWith(prefix)).toList();
    for (final key in keys) {
      _cancelPlatformTask(key);
    }
  }

  void _cancelAllPlatformTasks() {
    final handles = _platformTasksByKey.values.toList();
    _platformTasksByKey.clear();
    for (final handle in handles) {
      handle.cancel();
    }
  }

  void _cancelPlatformTasksForAttempt(String attemptId) {
    _cancelPlatformTasksWithPrefix('connect:$attemptId');
    _cancelPlatformTasksWithPrefix('bind:$attemptId');
    _cancelPlatformTasksWithPrefix('open:$attemptId:');
    for (final record in _pathRecords.values) {
      if (record.attemptId != attemptId) continue;
      record.openTask?.cancel();
      record.openTask = null;
    }
  }

  Future<void> start() => _startFuture ??= _enqueue(_startInternal);

  Future<void> _startInternal() async {
    if (_started || _disposed) return;
    _hostSubscription = _discovery.updates.listen((update) {
      unawaited(_enqueue(() => _onHostUpdate(update)));
    });
    await _discovery.start();
    _nativeSubscription = _adapter.events.listen((event) {
      if (event is NearbyNativeControlBytesEvent) {
        _routeNativeControlBytes(event.transportId, event.data);
        return;
      }
      unawaited(_enqueue(() => _onNativeEvent(event)));
    });
    _rustSubscription = _bridge.listen().listen(
      (event) {
        if (event is NearbyRustControlOutboundEvent) {
          _routeRustControlOutbound(event.controlId, event.data);
          return;
        }
        unawaited(_enqueue(() => _onRustEvent(event)));
      },
      onError: (Object error, StackTrace stackTrace) {
        _emitError('rustEventStream', error.toString());
      },
    );
    try {
      await _configureFromNative(requestPermissions: false);
    } catch (error) {
      _emitError('capabilities', error.toString());
      await _configureHost();
    }
    final securityContext = _securityContext?.call();
    if (securityContext != null) {
      try {
        await _ensureConfiguredSerial(securityContext);
      } catch (_) {
        // _ensureConfiguredSerial already marked nearby unavailable and
        // emitted the failure; runtime start still completes so later actions
        // report a clean unavailable state instead of throwing.
      }
    }
    _started = true;
  }

  Future<void> ensureRustConfigured(StoredSecurityContext? context) async {
    await start();
    await _enqueue(() async {
      // Server start must always re-assert the identity: invalidate/reset on
      // the plugin side clears the configured fingerprint (F16).
      _configuredHash = null;
      await _ensureConfiguredSerial(context ?? _securityContext?.call());
    });
  }

  Future<void> _ensureConfiguredSerial(StoredSecurityContext? context) async {
    if (context == null || _disposed) return;
    if (_configuredHash == context.certificateHash && !_configureFailed) return;
    try {
      await _bridge.configure(
        privateKey: context.privateKey,
        cert: context.certificate,
        certificateHash: context.certificateHash,
      );
      _configuredHash = context.certificateHash;
      _configureFailed = false;
    } catch (error) {
      _configuredHash = null;
      _configureFailed = true;
      _emitError('configure', error.toString());
      await _emitCapabilitiesEvent(failure: _failureFromError(error));
      rethrow;
    }
  }

  /// Called by the parent action when the local certificate/key changes.
  Future<void> onSecurityContextChanged(StoredSecurityContext context) async {
    await start();
    await _enqueue(() async {
      await _resetRuntimeSerial(clearIdentity: true);
      try {
        await _bridge.configure(
          privateKey: context.privateKey,
          cert: context.certificate,
          certificateHash: context.certificateHash,
        );
        _configuredHash = context.certificateHash;
        _configureFailed = false;
      } catch (error) {
        _configuredHash = null;
        _configureFailed = true;
        _emitError('configure', error.toString());
        await _emitCapabilitiesEvent(failure: _failureFromError(error));
      }
    });
  }

  /// Called by the parent action when the HTTP server health changes (F16).
  Future<void> updateServerHealth({
    required bool healthy,
    required bool tls,
    int? port,
    String? certificateHash,
    bool v2Enabled = true,
  }) async {
    await start();
    await _enqueue(() async {
      final wasAvailable = _directAvailable;
      final oldPort = _serverPort;
      final oldCert = _serverCertificateHash;
      _serverHealthy = healthy;
      _serverTls = tls;
      _serverPort = port;
      _serverCertificateHash = certificateHash;
      _serverV2Enabled = v2Enabled;
      final nowAvailable = _directAvailable;
      final configurationChanged = oldPort != port || oldCert != certificateHash;
      if (wasAvailable && (!nowAvailable || configurationChanged)) {
        await _resetRuntimeSerial(clearIdentity: false);
      } else if (!healthy && _latestSnapshot.attempt != null) {
        await _resetRuntimeSerial(clearIdentity: false);
      }
    });
  }

  /// Called after the HTTP server stopped: all nearby leases/control sessions
  /// are invalidated while the configured identity is preserved.
  Future<void> onServerStopped() async {
    if (_startFuture == null) return;
    await start();
    await _enqueue(() async {
      _serverHealthy = false;
      await _resetRuntimeSerial(clearIdentity: false);
    });
  }

  /// Called when server port/protocol changes: existing leases cannot survive.
  Future<void> onServerConfigurationChanged() async {
    if (_startFuture == null) return;
    await start();
    await _enqueue(() async {
      _serverHealthy = false;
      await _resetRuntimeSerial(clearIdentity: false);
    });
  }

  Future<void> _resetRuntimeSerial({required bool clearIdentity}) async {
    _cancelProgressTimer();
    _pathRetryTimer?.cancel();
    _pathRetryTimer = null;
    _cancelAllPlatformTasks();
    _pendingProgressById.clear();
    for (final session in List<_ControlSession>.of(_controlsById.values)) {
      await _closeSessionResources(session, clearSecrets: false);
    }
    _controlsById.clear();
    _controlsByTransport.clear();
    _controlsByAttempt.clear();
    _pendingControls.clear();
    _ioEarlyControlChunks.clear();
    _ioControlByTransport.clear();
    _overflowControlTransports.clear();
    _ioOverflowedTransports.clear();

    for (final record in List<_PathRecord>.of(_pathRecords.values)) {
      await _closeRecordBestEffort(record);
    }
    await _flushControlIo(deadline: DateTime.now().add(_terminalWriteTimeout));
    _closedControlTransports.clear();
    _pathRecords.clear();
    _releasedPathHandles.clear();
    _reportedLinkFailures.clear();
    _interfaceIps.clear();
    _cleanedAttemptIds.clear();
    _sourceHandlesByAttempt.clear();
    _linkParams.clear();
    _pendingBinds.clear();
    _bindExpectRegistered.clear();
    _lanProbeCache.clear();
    _lanProbeInFlight.clear();
    _lanEndpointSignatureByAttempt.clear();
    _lanReprobeCheckKeyByAttempt.clear();
    _finalLanEvaluatedAttempts.clear();
    for (final waiter in _directHandleWaiters.values) {
      if (!waiter.isCompleted) waiter.complete(null);
    }
    _directHandleWaiters.clear();
    _terminalDeliveries.clear();
    _closingAttemptIds.clear();
    _cleanupErrorsByAttempt.clear();
    _completedAttemptIds.clear();
    _lastAttemptId = null;
    _networkEpoch += 1;

    try {
      if (clearIdentity) {
        await _bridge.reset();
        _configuredHash = null;
        _configureFailed = false;
      } else {
        await _bridge.invalidateAll();
        // The plugin clears its configured fingerprint on invalidate-all, so
        // nearbyConfigure has to run again or temporary entrances stay 403.
        _configuredHash = null;
        final context = _securityContext?.call();
        if (context != null) {
          try {
            await _bridge.configure(
              privateKey: context.privateKey,
              cert: context.certificate,
              certificateHash: context.certificateHash,
            );
            _configuredHash = context.certificateHash;
            _configureFailed = false;
          } catch (error) {
            _configureFailed = true;
            _emitError('configure', error.toString());
            await _emitCapabilitiesEvent(failure: _failureFromError(error));
          }
        }
      }
    } catch (error) {
      _emitError('reset', error.toString());
    }
    _entranceGen = null;
    _entranceActive = false;
    _entranceEndRequested = false;
    _entranceLastFailure = null;
    _entranceFailureAbort = false;

    try {
      await _discovery.apply(const CancelAttemptEvent());
      await _discovery.reset();
    } catch (error) {
      _emitError('resetHost', error.toString());
    }
    _latestTarget = null;
  }

  Future<void> _closeRecordBestEffort(_PathRecord record) async {
    try {
      if (record.hotspotHost) {
        await _adapter.stopHotspot(pathHandle: record.pathHandle);
      } else if (record.path == NearbyPath.hotspot) {
        await _adapter.leaveHotspot(pathHandle: record.pathHandle);
      }
    } catch (_) {}
    try {
      await _adapter.closePath(pathHandle: record.pathHandle);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Public intents
  // ---------------------------------------------------------------------------

  Future<void> startSearch({int? durationMs}) async {
    await start();
    await _enqueue(() => _applyEventInternal(SearchRequestedEvent(durationMs: durationMs)));
  }

  Future<void> stopSearch() async {
    await start();
    await _enqueue(() => _applyEventInternal(const SearchStoppedEvent()));
  }

  Future<void> setAdvertising({required bool enabled, int? durationMs}) async {
    await start();
    await _enqueue(
      () => _applyEventInternal(enabled ? AdvertisingRequestedEvent(durationMs: durationMs) : const AdvertisingStoppedEvent()),
    );
  }

  Future<void> setForeground({required bool foreground}) async {
    await start();
    await _enqueue(() => _applyEventInternal(ForegroundChangedEvent(foreground: foreground)));
  }

  Future<void> selectCandidate(String candidateId) async {
    await start();
    await _enqueue(() => _applyEventInternal(SelectCandidateEvent(candidateId: candidateId)));
  }

  Future<void> cancelAttempt(String? attemptId) async {
    await start();
    await _enqueue(() => _applyEventInternal(CancelAttemptEvent(attemptId: attemptId)));
  }

  Future<void> verificationResult({
    required String attemptId,
    required bool accepted,
    bool remember = false,
  }) async {
    await start();
    await _enqueue(
      () => _applyEventInternal(
        UserVerificationResultEvent(attemptId: attemptId, accepted: accepted, remember: remember),
      ),
    );
  }

  Future<void> applyIncomingAttempt({
    required String attemptId,
    required String rid,
    required int remoteRoles,
    required int remoteCapabilities,
    String? controlTransportId,
  }) async {
    await start();
    await _enqueue(
      () => _applyEventInternal(
        IncomingAttemptEvent(
          attemptId: attemptId,
          rid: rid,
          remoteRoles: remoteRoles,
          remoteCapabilities: remoteCapabilities,
          controlTransportId: controlTransportId,
        ),
      ),
    );
  }

  Future<void> applyTrustUpdate({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) async {
    await start();
    await _enqueue(
      () => _discovery.updateTrust(
        rememberedFingerprints: rememberedFingerprints,
        rememberedFingerprintByCandidate: rememberedFingerprintByCandidate,
      ),
    );
  }

  Future<void> applyTrustRevoked(String fingerprint) async {
    await start();
    await _enqueue(() => _applyEventInternal(TrustRevokedEvent(fingerprint: fingerprint)));
  }

  Future<void> applyPrepareStarted(String? attemptId) async {
    await start();
    await _enqueue(() => _applyEventInternal(PrepareStartedEvent(attemptId: attemptId)));
  }

  Future<void> applySessionCompleted(String? attemptId) async {
    await start();
    await _enqueue(() => _applyEventInternal(SessionCompletedEvent(attemptId: attemptId)));
  }

  Future<void> applyLanReachability({required String candidateId, required bool reachable}) async {
    await start();
    await _enqueue(() async {
      final attempt = _latestSnapshot.attempt;
      final matching = attempt != null && attempt.candidateId == candidateId ? attempt : null;
      await _emitLanReachability(
        candidateId: candidateId,
        attemptId: matching?.attemptId,
        peerFingerprint: matching?.peerFingerprint ?? '',
        reachable: reachable,
        host: null,
        port: null,
        networkGeneration: _networkEpoch,
      );
    });
  }

  Future<void> applyTick() async {
    await start();
    await _enqueue(() => _discovery.tick());
  }

  Future<void> injectNativeEvent(NearbyNativeEvent event) async {
    await start();
    await _enqueue(() => _onNativeEvent(event));
  }

  Future<void> injectRustEvent(NearbyRustEvent event) async {
    await start();
    await _enqueue(() => _onRustEvent(event));
  }

  Future<void> cancelDirectSession({required String leaseId, required String sessionId}) async {
    try {
      await _bridge.directCancelSession(leaseId: leaseId, sessionId: sessionId);
    } catch (error) {
      _emitError('directCancelSession', error.toString());
      rethrow;
    }
  }

  /// Refreshes capabilities from the native adapter and, when requested, asks
  /// for the listed permissions first.
  Future<NearbyPlatformCapabilitiesEvent> refreshPlatformCapabilities({
    List<String>? requestCapabilities,
  }) async {
    await start();
    return _enqueue(() async {
      NearbyCapabilities capabilities;
      NearbyFailure? failure;
      if (requestCapabilities != null && requestCapabilities.isNotEmpty) {
        try {
          capabilities = await _adapter.requestPermissions(capabilities: requestCapabilities);
          try {
            capabilities = await _adapter.getCapabilities();
          } catch (_) {
            // Keep the permissions result when re-reading capabilities fails.
          }
        } catch (error) {
          capabilities = _capabilities;
          failure = _failureFromError(error);
        }
      } else {
        try {
          capabilities = await _adapter.getCapabilities();
        } catch (error) {
          capabilities = _capabilities;
          failure = _failureFromError(error);
        }
      }
      final event = await _applyCapabilities(capabilities, failure: failure);
      _emit(event);
      return event;
    });
  }

  Future<void> _configureFromNative({required bool requestPermissions, List<String>? capabilities}) async {
    final result = requestPermissions && capabilities != null && capabilities.isNotEmpty
        ? await _adapter.requestPermissions(capabilities: capabilities)
        : await _adapter.getCapabilities();
    final event = await _applyCapabilities(result);
    _emit(event);
  }

  Future<NearbyPlatformCapabilitiesEvent> _applyCapabilities(NearbyCapabilities capabilities, {NearbyFailure? failure}) async {
    final previousCapabilities = _capabilities;
    final previousValues = Map<String, bool>.of(previousCapabilities.values);
    final permissionLost = <String>[];
    final transientLost = <String>[];
    for (final name in NearbyCapabilityNames.all) {
      final oldValue = previousValues[name] ?? false;
      final newValue = capabilities.values[name] ?? false;
      if (!oldValue || newValue) continue;
      final reason = (capabilities.reasonFor(name) ?? '').toLowerCase();
      if (reason.contains('permission') || reason == 'denied') {
        permissionLost.add(name);
      } else {
        transientLost.add(name);
      }
    }
    // Starting/joining a temporary Wi-Fi network can move the radio between
    // STA and AP mode. Platforms without full concurrency then briefly report
    // Wi-Fi capabilities (Direct/Aware/Hotspot) as disabled/busy even though
    // the operation we just started is progressing. Those transient losses
    // are not permission revocations and must not cancel our own in-flight
    // path; keep the previous Wi-Fi capability bits until the transition
    // settles. Real permission denials still revoke immediately.
    final activeAttempt = _latestSnapshot.attempt;
    final pathInTransition =
        activeAttempt != null &&
        !activeAttempt.targetCommitted &&
        (activeAttempt.phase == NearbyPhase.linking || activeAttempt.phase == NearbyPhase.binding) &&
        activeAttempt.path != null &&
        activeAttempt.path != NearbyPath.lan;
    var effective = capabilities;
    if (pathInTransition && transientLost.isNotEmpty) {
      final values = Map<String, bool>.of(capabilities.values);
      for (final name in transientLost) {
        values[name] = true;
      }
      effective = NearbyCapabilities(values: Map<String, bool>.unmodifiable(values), reasons: capabilities.reasons);
    }
    _capabilities = effective;
    _localCapabilities = effective.descriptorCapabilities;
    _localRoles = _localRolesResolver?.call(effective) ?? _deriveLocalRoles(effective);
    _availablePaths = _pathsForCapabilities(effective);

    await _configureHost();
    final lostMask = _lostCapabilityMask(permissionLost);
    if (lostMask != 0) {
      await _applyEventInternal(
        PermissionRevokedEvent(lostCapabilities: lostMask, capabilityNames: permissionLost, failure: NearbyFailure.permissionDenied),
      );
    } else if (!pathInTransition && transientLost.isNotEmpty) {
      // Availability (not permission) changed outside a path transition:
      // update the coordinator's capability view without failing an attempt.
      await _applyEventInternal(
        LocalCapabilitiesChangedEvent(
          localRoles: _localRoles,
          localCapabilities: _localCapabilities,
          availablePaths: _availablePaths,
        ),
      );
    }
    return _buildCapabilitiesEvent(effective, failure: failure);
  }

  NearbyPlatformCapabilitiesEvent _buildCapabilitiesEvent(NearbyCapabilities capabilities, {NearbyFailure? failure}) {
    final failures = <String, NearbyFailure>{};
    for (final name in NearbyCapabilityNames.all) {
      final value = capabilities.values[name] ?? false;
      if (value) continue;
      final reason = capabilities.reasonFor(name);
      if (reason == null || reason.isEmpty) continue;
      failures[name] = _failureFromCapabilityReason(reason);
    }
    final anyAvailable = NearbyCapabilityNames.all.any((name) => capabilities.values[name] == true);
    final merged = failure ?? (anyAvailable ? null : _mergeCapabilityFailures(failures));
    return NearbyPlatformCapabilitiesEvent(
      available: failure == null && anyAvailable,
      localRoles: _localRoles,
      localCapabilities: _localCapabilities,
      availablePaths: List<NearbyPath>.unmodifiable(_availablePaths.toList()..sort((a, b) => a.index.compareTo(b.index))),
      failure: merged,
      capabilityFailures: Map<String, NearbyFailure>.unmodifiable(failures),
    );
  }

  Future<NearbyPlatformCapabilitiesEvent> _emitCapabilitiesEvent({NearbyFailure? failure}) async {
    final event = _buildCapabilitiesEvent(_capabilities, failure: failure);
    _emit(event);
    return event;
  }

  static NearbyFailure _failureFromCapabilityReason(String reason) {
    final parsed = NearbyFailure.tryParse(reason);
    if (parsed != null) return parsed;
    final lower = reason.toLowerCase();
    if (lower.contains('permission') || lower == 'denied') return NearbyFailure.permissionDenied;
    if (lower.contains('busy')) return NearbyFailure.busy;
    if (lower.contains('disabled') || lower.contains('unsupported')) return NearbyFailure.unsupported;
    return NearbyFailure.unsupported;
  }

  static NearbyFailure _mergeCapabilityFailures(Map<String, NearbyFailure> failures) {
    if (failures.isEmpty) return NearbyFailure.unsupported;
    final values = failures.values.toSet();
    if (values.contains(NearbyFailure.permissionDenied)) return NearbyFailure.permissionDenied;
    if (values.contains(NearbyFailure.unsupported)) return NearbyFailure.unsupported;
    if (values.contains(NearbyFailure.busy)) return NearbyFailure.busy;
    return values.first;
  }

  Future<void> _configureHost() {
    return _discovery.configure(
      NearbyHostConfig(
        localRoles: _localRoles,
        localCapabilities: _localCapabilities,
        availablePaths: Set<NearbyPath>.of(_availablePaths),
        deferRouteEvaluation: true,
      ),
    );
  }

  static int _deriveLocalRoles(NearbyCapabilities caps) {
    final canSend = caps.gattClient || caps.awareControl || caps.direct || caps.appleP2p || caps.managedStream;
    final canReceive =
        caps.gattServer ||
        caps.bleAdvertise ||
        caps.awareControl ||
        caps.direct ||
        caps.appleP2p ||
        caps.hostHotspot ||
        caps.joinHotspot ||
        caps.managedStream;
    final roles = (canSend ? kRoleSend : 0) | (canReceive ? kRoleReceive : 0);
    return roles == 0 ? (kRoleSend | kRoleReceive) : roles;
  }

  static Set<NearbyPath> _pathsForCapabilities(NearbyCapabilities caps) {
    final paths = <NearbyPath>{NearbyPath.lan};
    if (caps.awareControl && caps.awareData) paths.add(NearbyPath.aware);
    if (caps.direct) paths.add(NearbyPath.direct);
    if (caps.appleP2p) paths.add(NearbyPath.appleP2p);
    if (caps.hostHotspot || caps.joinHotspot) paths.add(NearbyPath.hotspot);
    return paths;
  }

  static int _lostCapabilityMask(List<String> names) {
    var mask = 0;
    for (final name in names) {
      mask |= switch (name) {
        NearbyCapabilityNames.gattClient ||
        NearbyCapabilityNames.gattServer ||
        NearbyCapabilityNames.bleScan ||
        NearbyCapabilityNames.bleAdvertise => kCapGattControl,
        NearbyCapabilityNames.awareControl => kCapAwareControl,
        NearbyCapabilityNames.awareData => kCapAwareData,
        NearbyCapabilityNames.direct => kCapDirect,
        NearbyCapabilityNames.appleP2p => kCapAppleP2p,
        NearbyCapabilityNames.hostHotspot => kCapHostHotspot,
        NearbyCapabilityNames.joinHotspot => kCapJoinHotspot,
        NearbyCapabilityNames.managedStream => kCapManagedStream,
        _ => 0,
      };
    }
    return mask;
  }

  // ---------------------------------------------------------------------------
  // Coordinator updates and effects
  // ---------------------------------------------------------------------------

  Future<void> _applyEventInternal(NearbyEvent event) async {
    await _discovery.apply(event);
  }

  Future<void> _onHostUpdate(NearbyHostUpdate update) async {
    if (_disposed) return;
    final previousTarget = _latestSnapshot.target;
    _latestSnapshot = update.snapshot;
    _emit(NearbySnapshotEvent(update.snapshot));
    if (previousTarget != null && update.snapshot.target == null) {
      _latestTarget = null;
      _emit(NearbySessionTargetClearedEvent(attemptId: previousTarget.attemptId));
    }
    if (update.snapshot.target != null) {
      _latestTarget = update.snapshot.target;
    }
    final snapshotAttempt = update.snapshot.attempt;
    if (snapshotAttempt != null && (snapshotAttempt.failure != null || snapshotAttempt.waitingForRelease)) {
      // Cancellation/failure releases the ordered effect lane by cancelling the
      // logical wait, even if the underlying platform call never returns.
      _cancelPlatformTasksForAttempt(snapshotAttempt.attemptId);
    }
    if (snapshotAttempt != null && (snapshotAttempt.phase == NearbyPhase.failed || snapshotAttempt.terminal)) {
      _closingAttemptIds.add(snapshotAttempt.attemptId);
    }
    _scheduleLanWorkIfNeeded(update.snapshot);
    for (final effect in update.effects) {
      if (effect is ReleasePathEffect) {
        _cancelPathOpenForRelease(effect);
      }
    }
    await _reconcileAttemptLifecycle(update.snapshot, effects: update.effects);
    final criticalEffects = <NearbyEffect>[];
    final normalEffects = <NearbyEffect>[];
    for (final effect in update.effects) {
      if (_isControlCriticalEffect(effect)) {
        criticalEffects.add(effect);
      } else {
        normalEffects.add(effect);
      }
    }
    final criticalDone = _scheduleCriticalEffects(criticalEffects, update.snapshot);
    await _runOrderedHostWork(() async {
      _entranceFailureAbort = false;
      await criticalDone;
      await _executeEffects(normalEffects, update.snapshot);
      await _syncEntranceWithSnapshot(update.snapshot.restrictedEntrance);
      await _retryPendingPathWork();
    });
  }

  bool _isControlCriticalEffect(NearbyEffect effect) {
    return switch (effect) {
      BeginEntranceRestrictionEffect() ||
      EndEntranceRestrictionEffect() ||
      StartScanEffect() ||
      StopScanEffect() ||
      StartAdvertisingEffect() ||
      StopAdvertisingEffect() ||
      ConnectControlEffect() ||
      OpenPathEffect() ||
      ReleasePathEffect() ||
      BeginBindEffect() ||
      QueryBindResultEffect() => false,
      _ => true,
    };
  }

  void _cancelPathOpenForRelease(ReleasePathEffect effect) {
    final handle = effect.pathHandle;
    if (handle != null && handle.isNotEmpty) {
      final record = _pathRecords[handle];
      if (record != null) {
        record.openTask?.cancel();
        record.openTask = null;
        _cancelPlatformTasksWithPrefix('open:${record.attemptId}:${record.pathHandle}:');
      }
      return;
    }
    if (effect.attemptId != null) {
      _cancelPlatformTasksWithPrefix('open:${effect.attemptId}:');
    }
  }

  /// Control/cleanup effects must not wait behind a suspended discovery or
  /// path-open platform call. They keep their own FIFO and normal effects await
  /// the critical batch scheduled by the same host update before starting.
  Future<void> _scheduleCriticalEffects(List<NearbyEffect> effects, NearbySnapshot snapshot) {
    final previous = _criticalEffectsTail;
    final done = Completer<void>();
    _criticalEffectsTail = done.future;
    unawaited(() async {
      try {
        await previous;
        if (_disposed) return;
        try {
          await _ensurePathLeases(snapshot);
        } catch (error, stackTrace) {
          _logger.fine('Nearby lease work failed: $error', error, stackTrace);
          _emitError('ensurePathLeases', error.toString());
        }
        for (final effect in effects) {
          if (_disposed) return;
          try {
            await _executeEffect(effect, snapshot);
          } catch (error, stackTrace) {
            _logger.fine('Nearby critical effect ${effect.runtimeType} failed: $error', error, stackTrace);
            _emitError('effect:${effect.runtimeType}', error.toString());
          }
        }
      } finally {
        if (!done.isCompleted) done.complete();
      }
    }());
    return done.future;
  }

  /// Serializes effects/lease work in coordinator order without blocking the
  /// state lane. A suspended platform call yields here; coordinator updates,
  /// ticks, control messages and close notifications keep running.
  Future<void> _runOrderedHostWork(Future<void> Function() body) async {
    final previous = _orderedHostWorkTail;
    final done = Completer<void>();
    _orderedHostWorkTail = done.future;
    try {
      await previous;
      if (!_disposed) await body();
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  bool _hasPendingTerminalEffects(List<NearbyEffect> effects, String attemptId) {
    for (final effect in effects) {
      switch (effect) {
        case SendControlEffect e
            when e.attemptId == attemptId &&
                (e.type == NearbyControlType.reject || e.type == NearbyControlType.abort || e.type == NearbyControlType.ready):
          return true;
        case CloseControlEffect e when e.attemptId == attemptId:
          return true;
        case AttemptFailedEffect e when e.attemptId == attemptId:
          return true;
        case AttemptHandedOffEffect e when e.attemptId == attemptId:
          return true;
        case AttemptCompletedEffect e when e.attemptId == attemptId:
          return true;
        default:
          break;
      }
    }
    return false;
  }

  Future<void> _reconcileAttemptLifecycle(NearbySnapshot snapshot, {List<NearbyEffect> effects = const <NearbyEffect>[]}) async {
    final currentId = snapshot.attempt?.attemptId;
    if (_lastAttemptId != null && _lastAttemptId != currentId) {
      final endedId = _lastAttemptId!;
      if (_hasPendingTerminalEffects(effects, endedId)) {
        _closingAttemptIds.add(endedId);
      } else {
        await _onAttemptEnded(endedId);
      }
    }
    _lastAttemptId = currentId;
    final attempt = snapshot.attempt;
    if (attempt != null && attempt.phase == NearbyPhase.failed) {
      if (_hasPendingTerminalEffects(effects, attempt.attemptId)) {
        _closingAttemptIds.add(attempt.attemptId);
      } else {
        await _onAttemptEnded(attempt.attemptId);
      }
    }
  }

  Future<void> _onAttemptEnded(String attemptId) async {
    if (!_cleanedAttemptIds.add(attemptId)) return;
    try {
      _cancelPlatformTasksForAttempt(attemptId);
      _pruneSet(_cleanedAttemptIds, 256);
      _clearAttemptSecrets(attemptId);
      _sourceHandlesByAttempt.remove(attemptId);
      _lanProbeCache.removeWhere((key, _) => key.startsWith('$attemptId:'));
      _lanEndpointSignatureByAttempt.remove(attemptId);
      _lanReprobeCheckKeyByAttempt.remove(attemptId);
      _finalLanEvaluatedAttempts.remove(attemptId);
      final waiter = _directHandleWaiters.remove(attemptId);
      if (waiter != null && !waiter.isCompleted) waiter.complete(null);
      final sessions = _controlsById.values.where((session) => session.attemptId == attemptId && !session.closed).toList();
      for (final session in sessions) {
        await _closeSessionResources(session, clearSecrets: false);
      }
      await _discardPendingControlsForAttempt(attemptId);
    } catch (error) {
      _recordCleanupError(attemptId, 'attemptCleanup: $error');
    } finally {
      final removed = _terminalDeliveries.remove(attemptId);
      if (removed != null) unawaited(removed.catchError((Object _) {}));
    }
  }

  void _clearAttemptSecrets(String attemptId) {
    final prefix = '$attemptId:';
    _linkParams.removeWhere((key, _) => key.startsWith(prefix));
    _pendingBinds.remove(attemptId);
    _bindExpectRegistered.removeWhere((key) => key.startsWith(prefix));
  }

  // --- Entrance restriction (F01) ---

  List<String> _collectExcludedIps() {
    final ips = <String>{};
    void add(String? raw) {
      final ip = _ipFromHost(raw);
      if (ip != null) ips.add(ip);
    }

    for (final record in _pathRecords.values) {
      add(record.localAddress);
      add(record.hotspotInfo?.localAddress);
      final iface = record.interfaceName;
      if (iface != null && iface.isNotEmpty) add(_interfaceIps[iface]);
    }
    return ips.toList(growable: false);
  }

  Future<bool> _ensureEntranceRestricted(String reason) async {
    if (_entranceFailureAbort) return false;
    if (_entranceActive && _entranceGen != null) {
      _entranceEndRequested = false;
      _entranceLastFailure = null;
      _entranceEndAttempts = 0;
      return true;
    }
    final excluded = _collectExcludedIps();
    try {
      final generation = await _bridge.entranceBegin(excludedIps: excluded.isEmpty ? null : excluded);
      _entranceGen = generation;
      _entranceActive = true;
      _entranceEndRequested = false;
      _entranceLastFailure = null;
      _entranceEndAttempts = 0;
      return true;
    } catch (error) {
      final failure = _failureFromError(error);
      _entranceLastFailure = failure;
      _entranceFailureAbort = true;
      _emitError('entranceBegin', error.toString());
      await _emitEntranceRestrictionFailed(failure);
      return false;
    }
  }

  bool _hasUnreleasedPathResources() {
    for (final record in _pathRecords.values) {
      if (!record.releasedReported && !record.fullyReleased) return true;
    }
    return false;
  }

  Future<void> _syncEntranceWithSnapshot(bool restricted) async {
    if (!_entranceActive) {
      if (restricted) {
        final now = DateTime.now();
        final last = _lastEntranceFallbackAttempt;
        if (last == null || now.difference(last) >= const Duration(seconds: 1)) {
          _lastEntranceFallbackAttempt = now;
          final ok = await _ensureEntranceRestricted('snapshot');
          if (!ok) return;
        } else {
          return;
        }
      } else {
        return;
      }
    }
    if (!restricted && _entranceActive && !_entranceEndRequested) {
      _entranceEndRequested = true;
    }
    if (_entranceEndRequested) {
      await _maybeEndEntrance();
    }
  }

  Future<void> _maybeEndEntrance() async {
    if (!_entranceActive || _entranceGen == null || !_entranceEndRequested) return;
    if (_hasUnreleasedPathResources()) return;
    final generation = _entranceGen!;
    try {
      final ended = await _bridge.entranceEnd(generation);
      if (ended) {
        _entranceActive = false;
        _entranceGen = null;
        _entranceEndRequested = false;
        _entranceLastFailure = null;
        _entranceEndAttempts = 0;
      } else {
        // The Rust side refuses while a lease/bind owned by a just-closed
        // path is still being released. Retry within the existing 300ms
        // path-retry tick instead of leaving the entrance restricted forever.
        _entranceEndAttempts += 1;
        if (_entranceEndAttempts >= _maxEntranceEndAttempts) {
          _emitError('entranceEndRejected', null);
        } else {
          _schedulePathRetry();
        }
      }
    } catch (error) {
      _entranceEndAttempts += 1;
      _emitError('entranceEnd', error.toString());
      if (_entranceEndAttempts < _maxEntranceEndAttempts) {
        _schedulePathRetry();
      }
    }
  }

  Future<void> _executeEffects(List<NearbyEffect> effects, NearbySnapshot snapshot) async {
    for (final effect in effects) {
      if (_disposed) return;
      try {
        await _executeEffect(effect, snapshot);
      } catch (error, stackTrace) {
        _logger.fine('Nearby effect ${effect.runtimeType} failed: $error', error, stackTrace);
        _emitError('effect:${effect.runtimeType}', error.toString());
      }
    }
  }

  Future<void> _executeEffect(NearbyEffect effect, NearbySnapshot snapshot) async {
    switch (effect) {
      case BeginEntranceRestrictionEffect(:final reason):
        await _ensureEntranceRestricted(reason);
      case EndEntranceRestrictionEffect():
        _entranceEndRequested = true;
        await _maybeEndEntrance();
      case StartScanEffect():
        await _executeStartScan(effect);
      case StopScanEffect():
        try {
          await _startPlatformTask<void>('scan-stop', () => _adapter.stopScan()).future;
        } on _PlatformTaskCancelled {
          // A newer scan request or shutdown owns the platform call.
        }
      case StartAdvertisingEffect():
        await _executeStartAdvertising(effect);
      case StopAdvertisingEffect():
        // Rotation/stop only affects the advertiser; active control/data
        // sessions are owned by their own path records and stay untouched.
        try {
          await _startPlatformTask<void>('advertising-stop', () => _adapter.stopAdvertising()).future;
        } on _PlatformTaskCancelled {
          // A newer advertising request or shutdown owns the platform call.
        }
      case ConnectControlEffect():
        await _executeConnectControl(effect);
      case SendControlEffect():
        await _executeSendControl(effect, snapshot);
      case OpenPathEffect():
        await _executeOpenPath(effect);
      case ReleasePathEffect():
        await _executeReleasePath(effect);
      case BeginBindEffect():
        await _executeBeginBind(effect);
      case QueryBindResultEffect():
        await _executeQueryBindResult(effect);
      case CommitTargetEffect(:final target):
        _latestTarget = target;
        _clearAttemptSecrets(target.attemptId);
        _emit(NearbySessionTargetReadyEvent(target));
      case AttemptHandedOffEffect(:final attemptId, :final path, :final target):
        await _finishHandedOffAttempt(attemptId, path, target);
      case AttemptCompletedEffect(:final attemptId, :final path, :final localRole, :final reason, :final target):
        await _finishCompletedAttempt(attemptId, path, localRole, reason, target);
      case BeginCancelEffect(:final attemptId, :final reason):
        _emit(NearbyAttemptCancellingEvent(attemptId: attemptId, reason: reason));
      case CancelTransferEffect(:final attemptId, :final target, :final leaseId, :final reason):
        _emit(NearbyCancelTransferEvent(attemptId: attemptId, target: target, leaseId: leaseId, reason: reason));
      case CloseControlEffect():
        await _executeCloseControl(effect);
      case RequestUserVerificationEffect(:final attemptId, :final peerFingerprint):
        _emit(NearbyVerificationRequestedEvent(attemptId: attemptId, peerFingerprint: peerFingerprint));
      case RememberPeerEffect(:final peerFingerprint):
        _emit(NearbyRememberPeerEvent(peerFingerprint));
      case ForgetRememberedPeerEffect(:final peerFingerprint):
        _emit(NearbyForgetRememberedPeerEvent(peerFingerprint));
      case AttemptFailedEffect(:final attemptId, :final failure):
        await _finishFailedAttempt(attemptId, failure);
      case YieldToPeerEffect():
        await _executeYieldToPeer(effect);
      case RejectIncomingAttemptEffect():
        await _executeRejectIncomingAttempt(effect);
      case CapabilitiesUpdatedEffect(:final localRoles, :final localCapabilities, :final availablePaths):
        _localRoles = localRoles;
        _localCapabilities = localCapabilities;
        _availablePaths = Set<NearbyPath>.of(availablePaths);
        _emit(
          NearbyPlatformCapabilitiesEvent(
            available: NearbyCapabilityNames.all.any((name) => _capabilities.values[name] == true),
            localRoles: localRoles,
            localCapabilities: localCapabilities,
            availablePaths: availablePaths,
            capabilityFailures: _buildCapabilitiesEvent(_capabilities).capabilityFailures,
          ),
        );
    }
  }

  Future<void> _executeYieldToPeer(YieldToPeerEffect effect) async {
    // The winning peer attempt keeps its control session; only the losing
    // local attempt's session bindings are dropped here. The coordinator emits
    // the actual release effects for the resources it owns.
    final losingAttemptId = effect.attemptId;
    final winningAttemptId = effect.winningAttemptId;
    _clearAttemptSecrets(losingAttemptId);
    _sourceHandlesByAttempt.remove(losingAttemptId);
    final losingSession = _controlsByAttempt[losingAttemptId];
    if (losingSession != null && !losingSession.closed && losingAttemptId != winningAttemptId && losingSession.attemptId == losingAttemptId) {
      await _closeSessionResources(losingSession, clearSecrets: false);
    }
    await _discardPendingControlsForAttempt(losingAttemptId);
    final winning = _controlsByAttempt[winningAttemptId];
    if (winning == null && effect.controlTransportId != null) {
      final byTransport = _controlsByTransport[effect.controlTransportId!];
      if (byTransport != null && !byTransport.closed && (byTransport.attemptId == null || byTransport.attemptId == winningAttemptId)) {
        byTransport.attemptId = winningAttemptId;
        _controlsByAttempt[winningAttemptId] = byTransport;
      }
    }
    // The winning inbound session already exchanged Hello and stays bound; its
    // buffered messages are drained normally. No cancel/failure is emitted.
  }

  // ---------------------------------------------------------------------------
  // R1: closing -> terminalWritten -> resourcesReleased
  // ---------------------------------------------------------------------------

  void _recordCleanupError(String attemptId, String error) {
    if (attemptId.isNotEmpty) {
      _cleanupErrorsByAttempt.putIfAbsent(attemptId, () => <String>[]).add(error);
      _pruneMapOfLists(_cleanupErrorsByAttempt);
    }
    _emitError('cleanup:$attemptId', error);
  }

  void _pruneMapOfLists(Map<String, List<String>> map) {
    if (map.length <= 128) return;
    final oldest = map.keys.first;
    map.remove(oldest);
  }

  Future<bool> _awaitControlWriteDrain(_ControlSession session) async {
    final deadline = DateTime.now().add(_terminalWriteTimeout);
    try {
      // Let a synchronously emitted Rust outbound event reach the transport
      // FIFO before taking the drain barrier.
      await Future<void>.delayed(Duration.zero);
      final transportId = session.transportId;
      if (transportId == null) return true;
      for (var round = 0; round < 3; round++) {
        if (!DateTime.now().isBefore(deadline)) {
          _recordCleanupError(session.attemptId ?? '', 'controlWriteTimeout');
          return false;
        }
        await _controlIoFor(transportId).flush(deadline: deadline);
        final adapter = _adapter;
        if (adapter is NearbyControlWriteReceiptSource) {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            _recordCleanupError(session.attemptId ?? '', 'controlWriteTimeout');
            return false;
          }
          final drained = await (adapter as NearbyControlWriteReceiptSource).awaitControlDrained(
            transportId: transportId,
            timeout: remaining,
          );
          if (!drained) {
            _recordCleanupError(session.attemptId ?? '', 'controlWriteTimeout');
            return false;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (!_controlIoFor(transportId).hasInFlight) return true;
      }
      _recordCleanupError(session.attemptId ?? '', 'controlWriteTimeout');
      return false;
    } catch (error) {
      _recordCleanupError(session.attemptId ?? '', 'controlWrite: $error');
      return false;
    }
  }

  Future<void> _recordTerminalDelivery(_ControlSession session, String attemptId) {
    session.closing = true;
    _closingAttemptIds.add(attemptId);
    final previous = _terminalDeliveries[attemptId];
    final future = () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      final drained = await _awaitControlWriteDrain(session);
      // Only a drain that finished before its deadline counts as written; a
      // timed-out carrier write must not make cleanup wait behind it.
      session.terminalWritten = drained;
    }();
    _terminalDeliveries[attemptId] = future;
    return future;
  }

  Future<void> _waitTerminalDelivery(String attemptId) async {
    final pending = _terminalDeliveries[attemptId];
    if (pending == null) return;
    try {
      await pending;
    } catch (error) {
      _recordCleanupError(attemptId, 'terminalDelivery: $error');
    }
  }

  Future<void> _finishFailedAttempt(String attemptId, NearbyFailure failure) async {
    _closingAttemptIds.add(attemptId);
    await _waitTerminalDelivery(attemptId);
    try {
      await _onAttemptEnded(attemptId);
      await _discardPendingControlsForAttempt(attemptId);
    } catch (error) {
      _recordCleanupError(attemptId, 'failedCleanup: $error');
    }
    _closingAttemptIds.remove(attemptId);
    _emit(
      NearbyAttemptFailedEvent(
        attemptId: attemptId,
        failure: failure,
        cleanupErrors: List<String>.unmodifiable(_cleanupErrorsByAttempt[attemptId] ?? const <String>[]),
      ),
    );
  }

  Future<void> _finishHandedOffAttempt(String attemptId, NearbyPath path, NearbySessionTarget target) async {
    _closingAttemptIds.add(attemptId);
    await _waitTerminalDelivery(attemptId);
    try {
      await _onAttemptEnded(attemptId);
    } catch (error) {
      _recordCleanupError(attemptId, 'handoffCleanup: $error');
    }
    final hadTarget = _latestTarget != null;
    _latestTarget = null;
    if (hadTarget) {
      _emit(NearbySessionTargetClearedEvent(attemptId: attemptId));
    }
    _closingAttemptIds.remove(attemptId);
    _emit(NearbyLanHandoffCompletedEvent(attemptId: attemptId, path: path, target: target, handoff: true));
    _emitCompletionOnce(
      attemptId: attemptId,
      path: path,
      localRole: target.localRole,
      reason: 'lanHandoff',
      handoff: true,
      target: target,
    );
  }

  Future<void> _finishCompletedAttempt(
    String attemptId,
    NearbyPath? path,
    int localRole,
    String reason,
    NearbySessionTarget? target,
  ) async {
    _closingAttemptIds.add(attemptId);
    try {
      await _onAttemptEnded(attemptId);
    } catch (error) {
      _recordCleanupError(attemptId, 'completedCleanup: $error');
    }
    final hadTarget = _latestTarget != null;
    _latestTarget = null;
    if (hadTarget) {
      _emit(NearbySessionTargetClearedEvent(attemptId: attemptId));
    }
    _closingAttemptIds.remove(attemptId);
    _emitCompletionOnce(attemptId: attemptId, path: path, localRole: localRole, reason: reason, handoff: false, target: target);
  }

  void _emitCompletionOnce({
    required String attemptId,
    required NearbyPath? path,
    required int localRole,
    required String reason,
    required bool handoff,
    required NearbySessionTarget? target,
  }) {
    if (!_completedAttemptIds.add(attemptId)) return;
    _pruneSet(_completedAttemptIds, 256);
    _emit(
      NearbyTransferCompletedEvent(
        attemptId: attemptId,
        path: path,
        localRole: localRole,
        reason: reason,
        handoff: handoff,
        target: target,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Scan / advertising execution (F05, F16, F17)
  // ---------------------------------------------------------------------------

  Future<NearbyCapabilities> _ensureCapabilitiesFor(List<String> needed) async {
    var caps = _capabilities;
    try {
      caps = await _adapter.getCapabilities();
    } catch (error) {
      _emitError('getCapabilities', error.toString());
    }
    _emit(await _applyCapabilities(caps));
    final missing = <String>[];
    for (final name in needed) {
      if (caps.values[name] == true) continue;
      final reason = caps.reasonFor(name);
      if (reason == NearbyCapabilityReasons.unsupported) continue;
      missing.add(name);
    }
    if (missing.isNotEmpty) {
      NearbyFailure? requestFailure;
      try {
        await _adapter.requestPermissions(capabilities: missing);
      } catch (error) {
        requestFailure = _failureFromError(error);
        _emitError('requestPermissions', error.toString());
      }
      try {
        caps = await _adapter.getCapabilities();
      } catch (error) {
        _emitError('getCapabilities', error.toString());
      }
      _emit(await _applyCapabilities(caps, failure: requestFailure));
    }
    return caps;
  }

  NearbyFailure _failureForRequestedSources(NearbyCapabilities caps, List<String> needed) {
    if (needed.isEmpty) return NearbyFailure.unsupported;
    var anySupported = false;
    final failures = <NearbyFailure>[];
    for (final name in needed) {
      final reason = caps.reasonFor(name);
      final failure = reason == null || reason.isEmpty ? null : _failureFromCapabilityReason(reason);
      if (failure == NearbyFailure.permissionDenied) return NearbyFailure.permissionDenied;
      if (failure != null && failure != NearbyFailure.unsupported) failures.add(failure);
      if (failure != NearbyFailure.unsupported) anySupported = true;
    }
    if (anySupported && failures.isNotEmpty) return failures.first;
    return NearbyFailure.unsupported;
  }

  Future<void> _executeStartScan(StartScanEffect effect) async {
    if (!_directAvailable) {
      await _emitScanStartFailed(effect.generation, NearbyFailure.unsupported);
      return;
    }
    var desiredBle = effect.ble;
    var desiredAware = effect.aware;
    var desiredDirect = effect.direct || effect.appleP2p;
    List<String> needed;
    if (!desiredBle && !desiredAware && !desiredDirect) {
      // The coordinator derives the scan flags from the native capability map.
      // When no capability has been granted yet the flags are all false even
      // though the user explicitly asked to search, so request the standard
      // discovery set on the user's behalf (F05).
      desiredBle = true;
      desiredAware = true;
      desiredDirect = true;
      needed = <String>[
        NearbyCapabilityNames.bleScan,
        NearbyCapabilityNames.awareControl,
        NearbyCapabilityNames.awareData,
        NearbyCapabilityNames.direct,
      ];
    } else {
      needed = <String>[
        if (desiredBle) NearbyCapabilityNames.bleScan,
        if (desiredAware) ...<String>[NearbyCapabilityNames.awareControl, NearbyCapabilityNames.awareData],
        if (desiredDirect) NearbyCapabilityNames.direct,
      ];
    }
    final caps = needed.isEmpty ? _capabilities : await _ensureCapabilitiesFor(needed);
    final ble = desiredBle && caps.bleScan;
    final aware = desiredAware && caps.awareControl;
    final direct = desiredDirect && caps.direct;
    if (!ble && !aware && !direct) {
      await _emitScanStartFailed(effect.generation, _failureForRequestedSources(caps, needed));
      return;
    }
    NearbyFailure? failure;
    var started = false;
    try {
      started = await _startPlatformTask<bool>(
        'scan-start',
        () => _adapter.startScan(
          generation: effect.generation,
          durationMs: effect.durationMs,
          ble: ble,
          aware: aware,
          direct: direct,
        ),
      ).future;
    } on _PlatformTaskCancelled {
      return;
    } catch (error) {
      failure = _failureFromError(error);
      _emitError('startScan', error.toString());
    }
    if (!started) {
      try {
        await _startPlatformTask<void>('scan-stop', () => _adapter.stopScan()).future;
      } catch (_) {}
      try {
        final refreshed = await _adapter.getCapabilities();
        _emit(await _applyCapabilities(refreshed, failure: failure));
      } catch (_) {}
      await _emitScanStartFailed(effect.generation, failure ?? _failureForRequestedSources(caps, needed));
    }
  }

  static int _advertisingCapabilityMask(NearbyCapabilities caps) {
    var mask = 0;
    if (caps.bleAdvertise && caps.gattServer) mask |= kCapGattControl;
    if (caps.awareControl && caps.awareData) {
      mask |= kCapAwareControl | kCapAwareData;
    }
    if (caps.direct) mask |= kCapDirect;
    if (caps.directGroup) mask |= kCapDirectGroup;
    if (caps.appleP2p) mask |= kCapAppleP2p;
    if (caps.hostHotspot) mask |= kCapHostHotspot;
    if (caps.joinHotspot) mask |= kCapJoinHotspot;
    if (caps.managedStream) mask |= kCapManagedStream;
    return mask;
  }

  Future<void> _executeStartAdvertising(StartAdvertisingEffect effect) async {
    if (!_directAvailable) {
      await _emitAdvertisingStartFailed(NearbyFailure.unsupported);
      return;
    }
    final bits = effect.capabilities != 0 ? effect.capabilities : effect.descriptor.capabilities;
    // Request the full advertising permission set (advertise/GATT/Aware/
    // Direct/hotspot) so a partial first grant can still enable every source
    // the local role supports (F05). Capabilities the platform reports as
    // unsupported are skipped inside _ensureCapabilitiesFor.
    final needed = <String>[
      NearbyCapabilityNames.bleAdvertise,
      NearbyCapabilityNames.gattServer,
      NearbyCapabilityNames.awareControl,
      NearbyCapabilityNames.awareData,
      NearbyCapabilityNames.direct,
      NearbyCapabilityNames.hostHotspot,
      NearbyCapabilityNames.joinHotspot,
      if ((bits & kCapAppleP2p) != 0) NearbyCapabilityNames.appleP2p,
      if ((bits & kCapManagedStream) != 0) NearbyCapabilityNames.managedStream,
    ];
    if ((bits & (kCapDirect | kCapHostHotspot | kCapJoinHotspot)) != 0) {
      final restricted = await _ensureEntranceRestricted('startAdvertising');
      if (!restricted) {
        await _emitAdvertisingStartFailed(_entranceLastFailure ?? NearbyFailure.unsupported);
        return;
      }
    }
    final caps = await _ensureCapabilitiesFor(needed);
    final advMask = _advertisingCapabilityMask(caps);
    final trimmedCaps = bits & advMask;
    final trimmedCapsFinal = bits == 0 ? advMask : trimmedCaps;
    if (trimmedCapsFinal == 0) {
      await _emitAdvertisingStartFailed(_failureForRequestedSources(caps, needed));
      return;
    }
    final derivedRoles = _localRolesResolver?.call(caps) ?? _deriveLocalRoles(caps);
    final roles = derivedRoles & (kRoleSend | kRoleReceive);
    final descriptor = NearbyDescriptor(
      roles: roles == 0 ? effect.roles : roles,
      capabilities: trimmedCapsFinal,
      rid: effect.descriptor.rid,
    );
    NearbyFailure? failure;
    var started = false;
    try {
      started = await _startPlatformTask<bool>(
        'advertising-start',
        () => _adapter.startAdvertising(
          rid: descriptor.rid,
          descriptor: descriptor.encode(),
          roles: descriptor.roles,
          capabilities: trimmedCapsFinal,
          durationMs: effect.durationMs,
        ),
      ).future;
    } on _PlatformTaskCancelled {
      return;
    } catch (error) {
      failure = _failureFromError(error);
      _emitError('startAdvertising', error.toString());
    }
    if (!started) {
      try {
        await _startPlatformTask<void>('advertising-stop', () => _adapter.stopAdvertising()).future;
      } catch (_) {}
      await _emitAdvertisingStartFailed(failure ?? _failureForRequestedSources(caps, needed));
    }
  }

  Future<void> _emitScanStartFailed(int generation, NearbyFailure failure) async {
    _emitError('scanStartFailed', failure.wireName);
    await _applyEventInternal(ScanStartFailedEvent(generation: generation, failure: failure));
  }

  Future<void> _emitAdvertisingStartFailed(NearbyFailure failure) async {
    _emitError('advertisingStartFailed', failure.wireName);
    await _applyEventInternal(AdvertisingStartFailedEvent(failure: failure));
  }

  Future<void> _emitEntranceRestrictionFailed(NearbyFailure failure) async {
    _emitError('entranceRestrictionFailed', failure.wireName);
    await _applyEventInternal(EntranceRestrictionFailedEvent(failure: failure));
  }

  Future<void> _emitLanReachability({
    String? candidateId,
    String? attemptId,
    required String peerFingerprint,
    required bool reachable,
    String? host,
    int? port,
    int? networkGeneration,
    NearbyFailure? failure,
    int? httpStatus,
  }) async {
    await _applyEventInternal(
      LanReachabilityEvent(
        candidateId: candidateId,
        attemptId: attemptId,
        peerFingerprint: peerFingerprint,
        reachable: reachable,
        host: host,
        port: port,
        networkGeneration: networkGeneration,
        failure: failure,
        httpStatus: httpStatus,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Native / Rust event ingestion
  // ---------------------------------------------------------------------------

  Future<void> _onNativeEvent(NearbyNativeEvent event) async {
    switch (event) {
      case NearbyNativeObservationEvent():
        if (_disposed) return;
        final observedDescriptor = event.decodeDescriptor();
        await _applyEventInternal(
          RawObservationReceivedEvent(
            generation: event.generation ?? _latestSnapshot.generation,
            source: event.source,
            sourceHandle: event.sourceHandle,
            descriptorBytes: List<int>.from(event.descriptorBytes),
            displayName: event.displayName,
            rssi: event.rssi,
          ),
        );
        if (event.source == NearbySource.direct && _directHandleWaiters.isNotEmpty) {
          for (final entry in List<MapEntry<String, Completer<String?>>>.of(_directHandleWaiters.entries)) {
            final attempt = _attemptById(entry.key);
            if (attempt == null) continue;
            if (observedDescriptor != null && observedDescriptor.rid != attempt.rid) continue;
            if (!entry.value.isCompleted) entry.value.complete(event.sourceHandle);
          }
        }
      case NearbyNativeObservationLostEvent():
        await _applyEventInternal(
          ObservationLostEvent(
            generation: event.generation ?? _latestSnapshot.generation,
            source: event.source,
            sourceHandle: event.sourceHandle,
          ),
        );
      case NearbyNativeCapabilitiesChangedEvent(:final capabilities):
        _networkEpoch += 1;
        _lanProbeCache.clear();
        final platformEvent = await _applyCapabilities(capabilities);
        _emit(platformEvent);
        await _scheduleLanReprobeForActiveAttempt();
      case NearbyNativeControlOpenedEvent(:final transportId, :final tlsClient):
        await _onNativeControlOpened(transportId, tlsClient, event.maxMessageSize);
      case NearbyNativeControlBytesEvent(:final transportId, :final data):
        await _onNativeControlBytes(transportId, data);
      case NearbyNativeControlClosedEvent(:final transportId, :final reason):
        await _onNativeControlClosed(transportId, reason);
      case NearbyNativeLinkReadyEvent():
        await _onNativeLinkReady(event);
      case NearbyNativeJoinRequestedEvent(:final pathHandle):
        final record = _pathRecords[pathHandle];
        if (record != null && !record.releaseRequested && !record.releasedReported) {
          await _applyEventInternal(
            SystemAuthorizationShownEvent(attemptId: record.attemptId, pathEpoch: record.pathEpoch),
          );
        }
      case NearbyNativeJoinNetworkChangedEvent(:final pathHandle, :final networkRef):
        final record = _pathRecords[pathHandle];
        if (record != null) {
          // Old evidence (local address, network ref) belonged to the previous
          // network; wait for a fresh linkReady for the new one.
          record.linkReadyReceived = false;
          record.networkRef = networkRef;
        }
      case NearbyNativeJoinUnavailableEvent(:final pathHandle, :final reason):
        final record = _pathRecords[pathHandle];
        if (record != null) {
          await _failPath(
            record,
            NearbyFailure.parse(reason, fallback: NearbyFailure.systemNetworkUnavailable),
          );
        }
      case NearbyNativeHotspotStateEvent(
        :final pathHandle,
        :final phase,
        :final ssid,
        :final securityType,
        :final interfaceName,
        :final localAddress,
        :final networkRef,
      ):
        final record = _pathRecords[pathHandle];
        if (record != null && !record.releaseRequested && !record.releasedReported) {
          if (ssid != null && ssid.isNotEmpty) record.ssid = ssid;
          if (securityType != null && securityType.isNotEmpty) record.securityType = securityType;
          if (interfaceName != null && interfaceName.isNotEmpty) record.interfaceName = interfaceName;
          if (localAddress != null && localAddress.isNotEmpty) record.localAddress = localAddress;
          if (networkRef != null && networkRef.isNotEmpty) record.networkRef = networkRef;
          if (phase == 'ready' && record.hotspotInfo != null) {
            final info = record.hotspotInfo!;
            record.hotspotInfo = NearbyHotspotInfo(
              ssid: info.ssid.isNotEmpty ? info.ssid : (ssid ?? record.ssid ?? ''),
              passphrase: info.passphrase,
              localAddress: localAddress ?? info.localAddress,
              interfaceName: interfaceName ?? info.interfaceName,
              securityType: securityType ?? info.securityType,
              securityTypeCode: info.securityTypeCode,
              localIp: localAddress ?? info.localIp,
              networkRef: networkRef ?? info.networkRef,
              operationId: info.operationId,
            );
          }
        }
      case NearbyNativeLinkFailedEvent():
        final record = _pathRecords[event.pathHandle];
        final failure = event.failure == NearbyFailure.protocolError ? NearbyFailure.linkFailed : event.failure;
        if (record != null) {
          await _failPath(record, failure);
        } else {
          await _emitLinkFailure(
            attemptId: null,
            pathEpoch: null,
            pathHandle: event.pathHandle,
            path: event.kind,
            failure: failure,
          );
        }
      case NearbyNativePathClosedEvent(:final pathHandle):
        await _onNativePathClosed(pathHandle);
      case NearbyNativeManagedStreamBytesEvent(:final pathHandle, :final data):
        final record = _pathRecords[pathHandle];
        final streamId = record?.remoteStreamId ?? record?.networkRef;
        if (streamId != null && streamId.isNotEmpty) {
          try {
            await _bridge.writeManagedStream(streamId: streamId, data: data);
          } catch (error) {
            _emitError('managedStreamWrite', error.toString());
          }
        }
      case NearbyNativeManagedStreamClosedEvent(:final pathHandle):
        final record = _pathRecords[pathHandle];
        if (record != null && !record.releasedReported && !record.releaseRequested) {
          await _failPath(record, NearbyFailure.networkUnavailable);
        }
      case NearbyNativeAdvertisingStartFailedEvent(:final failure, :final source, :final message):
        _emitError('native:advertisingStartFailed:${source ?? ''}', message ?? failure.wireName);
        await _applyEventInternal(AdvertisingStartFailedEvent(failure: failure));
      case NearbyNativeScanStartFailedEvent(:final generation, :final failure, :final source, :final message):
        _emitError('native:scanStartFailed:${source ?? ''}', message ?? failure.wireName);
        await _applyEventInternal(ScanStartFailedEvent(generation: generation, failure: failure));
      case NearbyNativeErrorEvent(:final code, :final message):
        _emitError('native:$code', message);
        if (code.toLowerCase().contains('network')) {
          _networkEpoch += 1;
          _lanProbeCache.clear();
        }
      case NearbyNativeUnknownEvent(:final type):
        _emitError('nativeUnknownEvent', type);
    }
  }

  Future<void> _scheduleLanReprobeForActiveAttempt() async {
    final attempt = _latestSnapshot.attempt;
    final session = attempt == null ? null : _controlForAttempt(attempt.attemptId);
    if (attempt == null || session == null || !session.ready || attempt.peerFingerprint == null) return;
    _trackAsync(
      _evaluateLanEndpoints(
        attempt.attemptId,
        attempt.peerFingerprint!,
        attempt.candidateId,
        force: true,
        finalEvaluation: attempt.awaitingRouteEvaluation && attempt.localRole == kRoleSend,
      ),
    );
  }

  Future<void> _onRustEvent(NearbyRustEvent event) async {
    switch (event) {
      case NearbyRustDirectUploadProgressEvent(:final taskId, :final fraction):
        _queueUploadProgress(taskId, fraction);
      case NearbyRustDirectUploadFinishedEvent(:final taskId):
        await _flushTerminalUpload(taskId, NearbyUploadFinishedEvent(taskId: taskId));
      case NearbyRustDirectUploadFailedEvent(:final taskId, :final error):
        await _flushTerminalUpload(taskId, NearbyUploadFailedEvent(taskId: taskId, error: error));
      case NearbyRustBoundEvent():
        await _onRustBound(event);
      case NearbyRustControlOutboundEvent(:final controlId, :final data):
        _routeRustControlOutbound(controlId, data);
      case NearbyRustControlOutboundWrittenEvent(:final controlId, :final seq):
        // Rust-side confirmation that the carrier wrote the last chunk of
        // [seq]; the runtime drain barrier already observes carrier completion
        // through its control I/O lane, so this is informational here.
        assert(controlId.isNotEmpty || seq >= 0);
      case NearbyRustControlHandshakeEvent(:final controlId, :final peerFingerprint):
        await _onRustControlHandshake(controlId, peerFingerprint);
      case NearbyRustControlMessageEvent(:final controlId, :final envelopeJson):
        await _onRustControlMessage(controlId, envelopeJson);
      case NearbyRustControlClosedEvent(:final controlId, :final reason):
        await _onRustControlClosed(controlId, reason);
    }
  }

  // --- Upload progress coalescing (F20) ---

  void _queueUploadProgress(int taskId, double fraction) {
    if (_forwardUploadEvent == null) return;
    _pendingProgressById[taskId] = fraction.clamp(0.0, 1.0).toDouble();
    _progressTimer ??= Timer(const Duration(milliseconds: 50), () {
      _progressTimer = null;
      unawaited(_flushCoalescedProgress());
    });
  }

  Future<void> _flushCoalescedProgress() async {
    if (_progressFlushInFlight || _disposed) return;
    _progressFlushInFlight = true;
    try {
      while (_pendingProgressById.isNotEmpty) {
        final batch = Map<int, double>.of(_pendingProgressById);
        _pendingProgressById.clear();
        for (final entry in batch.entries) {
          try {
            await _forwardUploadEvent?.call(NearbyUploadProgressEvent(taskId: entry.key, fraction: entry.value));
          } catch (error) {
            _emitError('forwardUploadProgress', error.toString());
          }
        }
      }
    } finally {
      _progressFlushInFlight = false;
    }
  }

  Future<void> _flushTerminalUpload(int taskId, NearbyUploadEngineEvent terminal) async {
    final pending = _pendingProgressById.remove(taskId);
    try {
      if (pending != null) {
        await _forwardUploadEvent?.call(NearbyUploadProgressEvent(taskId: taskId, fraction: pending));
      }
      await _forwardUploadEvent?.call(terminal);
    } catch (error) {
      _emitError('forwardUploadTerminal', error.toString());
    }
  }

  void _cancelProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  Future<void> _onRustBound(NearbyRustBoundEvent event) async {
    final attempt = _latestSnapshot.attempt;
    if (attempt == null || attempt.attemptId != event.attemptId || attempt.pathEpoch != event.pathEpoch) {
      _emitError('staleBound', 'ignored bind event for inactive attempt');
      return;
    }
    if (attempt.localRole != kRoleReceive) {
      _emitError('unexpectedBound', 'bound event on sender attempt');
      return;
    }
    await _applyEventInternal(BindStartedEvent(attemptId: event.attemptId, pathEpoch: event.pathEpoch));
    final parsed = _parseHostPort(event.remoteAddr);
    await _applyEventInternal(
      BindSucceededEvent(
        attemptId: event.attemptId,
        pathEpoch: event.pathEpoch,
        leaseId: event.leaseId,
        remoteHost: parsed.$1,
        remotePort: event.senderPort ?? parsed.$2,
        reversePort: event.senderPort,
        managedStreamId: event.reverseStreamId,
        expiresAtMs: null,
      ),
    );
    _clearAttemptSecrets(event.attemptId);
  }

  static (String?, int?) _parseHostPort(String? value) {
    if (value == null || value.isEmpty) return (null, null);
    if (value.startsWith('[')) {
      final close = value.indexOf(']');
      if (close > 0) {
        final host = value.substring(1, close);
        final rest = value.substring(close + 1);
        final port = rest.startsWith(':') ? int.tryParse(rest.substring(1)) : null;
        return (host, port);
      }
    }
    final colon = value.lastIndexOf(':');
    if (colon > 0) {
      final port = int.tryParse(value.substring(colon + 1));
      if (port != null) return (value.substring(0, colon), port);
    }
    return (value, null);
  }

  // ---------------------------------------------------------------------------
  // Control sessions
  // ---------------------------------------------------------------------------

  Future<void> _executeConnectControl(ConnectControlEffect effect) async {
    if (_closingAttemptIds.contains(effect.attemptId)) return;
    NearbyFailure? lastFailure;
    final transportIds = effect.transports;
    if (_controlsByAttempt.containsKey(effect.attemptId) || _pendingControls.values.any((pending) => pending.attemptId == effect.attemptId)) {
      return;
    }
    if (!_directAvailable) {
      await _applyEventInternal(ControlDisconnectedEvent(attemptId: effect.attemptId, failure: NearbyFailure.unsupported));
      return;
    }
    if (transportIds.contains(NearbyControlTransport.directTcp)) {
      final restricted = await _ensureEntranceRestricted('connectControl');
      if (!restricted) {
        await _applyEventInternal(
          ControlDisconnectedEvent(attemptId: effect.attemptId, failure: _entranceLastFailure ?? NearbyFailure.unsupported),
        );
        return;
      }
    }
    _sourceHandlesByAttempt[effect.attemptId] = <NearbySource, List<String>>{
      for (final entry in effect.sourceHandles.entries) entry.key: List<String>.of(entry.value),
    };
    for (final transport in transportIds) {
      final sourceHandle = _pickSourceHandle(transport, effect.sourceHandles);
      if (sourceHandle == null) continue;
      try {
        final connectTask = _startPlatformTask<NearbyControlConnection>(
          'connect:${effect.attemptId}',
          () => _adapter.connectControl(transport: transport, sourceHandle: sourceHandle),
        );
        NearbyControlConnection connection;
        try {
          connection = await connectTask.future;
        } on _PlatformTaskCancelled {
          _trackLateConnectedControl(connectTask);
          return;
        }
        if (connectTask.cancelled || _disposed || _cleanedAttemptIds.contains(effect.attemptId)) {
          _trackLateConnectedControl(connectTask);
          return;
        }
        final localRole = _attemptById(effect.attemptId)?.localRole ?? kRoleSend;
        final kind = _kindForTransport(transport);
        // Do not create the Rust TLS session yet. The native side reports the
        // actual TLS role with `controlOpened` because a locally initiated
        // Direct control socket can still be accepted as the TLS server (for
        // example when the file sender is the P2P group owner).
        final existing = _controlsByTransport[connection.transportId];
        if (existing != null && !existing.closed) {
          // `controlOpened` arrived before `connectControl` returned. Keep the
          // role chosen from that event and only attach the attempt now.
          _pendingControls.remove(connection.transportId);
          if (existing.attemptId == null) {
            existing.attemptId = effect.attemptId;
            _controlsByAttempt[effect.attemptId] = existing;
            if (existing.handshakeDone && !existing.ready && !existing.awaitingProbe) {
              await _startOutboundHandshake(existing);
            }
          }
          return;
        }
        if (_overflowControlTransports.contains(connection.transportId) || _closedControlTransports.contains(connection.transportId)) {
          _overflowControlTransports.remove(connection.transportId);
          lastFailure = NearbyFailure.protocolError;
          continue;
        }
        _pendingControls[connection.transportId] = _PendingControlConnection(
          transportId: connection.transportId,
          attemptId: effect.attemptId,
          localRole: localRole,
          kind: kind,
        );
        return;
      } on _PlatformTaskCancelled {
        return;
      } catch (error) {
        lastFailure = _failureFromError(error);
      }
    }
    await _applyEventInternal(
      ControlDisconnectedEvent(attemptId: effect.attemptId, failure: lastFailure ?? NearbyFailure.unsupported),
    );
  }

  void _trackLateConnectedControl(_CancellablePlatformTask<NearbyControlConnection> task) {
    _trackAsync(
      task.rawFuture.then<void>(
        (connection) {
          unawaited(
            _enqueue(() async {
              if (_disposed) return;
              final transportId = connection.transportId;
              if (_controlsByTransport[transportId] != null || _pendingControls.containsKey(transportId)) return;
              try {
                await _adapter.closeControl(transportId: transportId);
              } catch (_) {}
            }),
          );
        },
        onError: (Object error, StackTrace stackTrace) {},
      ),
    );
  }

  String? _pickSourceHandle(NearbyControlTransport transport, Map<NearbySource, List<String>> handles) {
    String? first(NearbySource source) {
      final values = handles[source];
      if (values == null || values.isEmpty) return null;
      final value = values.first;
      return value.isEmpty ? null : value;
    }

    return switch (transport) {
      NearbyControlTransport.bleGatt => first(NearbySource.ble),
      NearbyControlTransport.awareMessage => first(NearbySource.aware),
      NearbyControlTransport.directTcp => first(NearbySource.direct),
      NearbyControlTransport.managedStream =>
        first(NearbySource.appleP2p) ?? first(NearbySource.aware) ?? first(NearbySource.direct) ?? first(NearbySource.ble),
    };
  }

  static String _kindForTransport(NearbyControlTransport transport) {
    return switch (transport) {
      NearbyControlTransport.bleGatt => 'gatt',
      NearbyControlTransport.awareMessage => 'aware',
      NearbyControlTransport.directTcp => 'directControl',
      NearbyControlTransport.directTcp || NearbyControlTransport.managedStream => 'managed',
    };
  }

  static String _inferControlKind(String transportId) {
    final lower = transportId.toLowerCase();
    if (lower.contains('hotspot')) return 'hotspot';
    if (lower.contains('managed')) return 'managed';
    if (lower.contains('aware')) return 'aware';
    if (lower.contains('direct')) return 'directControl';
    return 'gatt';
  }

  void _registerControl(_ControlSession session) {
    _controlsById[session.controlId] = session;
    if (session.transportId != null) {
      _controlsByTransport[session.transportId!] = session;
    }
    if (session.attemptId != null) {
      _controlsByAttempt[session.attemptId!] = session;
    }
  }

  _ControlSession? _controlForAttempt(String attemptId) {
    final session = _controlsByAttempt[attemptId];
    if (session != null && !session.closed) return session;
    return null;
  }

  void _rememberClosedControlTransport(String transportId) {
    _closedControlTransports.add(transportId);
    _ioControlByTransport.remove(transportId);
    _ioEarlyControlChunks.remove(transportId);
    if (_closedControlTransports.length > 1024) {
      final oldest = _closedControlTransports.first;
      _closedControlTransports.remove(oldest);
      _controlIoExecutors.remove(oldest);
      _ioOverflowedTransports.remove(oldest);
    }
  }

  _ControlIoExecutor _controlIoFor(String transportId) {
    return _controlIoExecutors.putIfAbsent(
      transportId,
      () => _ControlIoExecutor('control-io:$transportId', _hostZone),
    );
  }

  Future<void> _enqueueControlIo(String transportId, FutureOr<void> Function() action) {
    return _controlIoFor(transportId).run(action);
  }

  void _routeNativeControlBytes(String transportId, List<int> data) {
    if (_disposed) return;
    final session = _controlsByTransport[transportId];
    if (session != null && !session.closed) {
      // Each native controlBytes event is delivered as one complete unit to the
      // Rust engine. For aware sessions that is exactly one Aware message;
      // chunks are never concatenated. The per-transport executor keeps feeds
      // and outbound writes strictly ordered without touching the state lane.
      unawaited(_enqueueControlIo(transportId, () => _feedControl(session, data)));
      return;
    }
    if (_closedControlTransports.contains(transportId) ||
        _overflowControlTransports.contains(transportId) ||
        _ioOverflowedTransports.contains(transportId)) {
      return;
    }
    unawaited(_enqueueControlIo(transportId, () => _bufferEarlyControlIo(transportId, data)));
  }

  void _routeRustControlOutbound(String controlId, List<int> data) {
    if (_disposed) return;
    final session = _controlsById[controlId];
    if (session == null || session.closed) return;
    final transportId = session.transportId;
    if (transportId == null) return;
    unawaited(_enqueueControlIo(transportId, () => _writeControlIo(session, data)));
  }

  Future<void> _bufferEarlyControlIo(String transportId, List<int> data) async {
    if (_disposed ||
        _closedControlTransports.contains(transportId) ||
        _overflowControlTransports.contains(transportId) ||
        _ioOverflowedTransports.contains(transportId)) {
      return;
    }
    final attached = _ioControlByTransport[transportId];
    if (attached != null) {
      if (!attached.closed) await _feedControl(attached, data);
      return;
    }
    if (data.isEmpty) return;
    final chunks = _ioEarlyControlChunks.putIfAbsent(transportId, () => <List<int>>[]);
    var buffered = 0;
    for (final chunk in chunks) {
      buffered += chunk.length;
    }
    if (buffered + data.length > _maxEarlyControlBytes) {
      // ClientHello and other early TLS records must survive until
      // controlOpened, but an unopened transport may not grow unbounded.
      _ioEarlyControlChunks.remove(transportId);
      _ioOverflowedTransports.add(transportId);
      unawaited(_enqueue(() => _onEarlyControlOverflowFromIo(transportId)));
      return;
    }
    chunks.add(List<int>.of(data));
  }

  Future<void> _onEarlyControlOverflowFromIo(String transportId) async {
    if (_disposed || _closedControlTransports.contains(transportId)) return;
    _emitError('controlBufferOverflow', null);
    _ioEarlyControlChunks.remove(transportId);
    _overflowControlTransports.add(transportId);
    final pending = _pendingControls.remove(transportId);
    try {
      await _adapter.closeControl(transportId: transportId);
    } catch (_) {}
    if (pending != null) {
      _rememberClosedControlTransport(transportId);
      await _applyEventInternal(
        ControlDisconnectedEvent(
          attemptId: pending.attemptId,
          transportId: transportId,
          failure: NearbyFailure.protocolError,
        ),
      );
    }
  }

  Future<void> _attachControlIoSession(_ControlSession session) async {
    final transportId = session.transportId;
    if (transportId == null) return;
    if (_disposed || session.closed || _closedControlTransports.contains(transportId)) {
      _ioControlByTransport.remove(transportId);
      _ioEarlyControlChunks.remove(transportId);
      return;
    }
    _ioControlByTransport[transportId] = session;
    final chunks = _ioEarlyControlChunks.remove(transportId);
    if (chunks == null) return;
    for (final chunk in chunks) {
      if (session.closed) break;
      await _feedControl(session, chunk);
    }
  }

  Future<void> _writeControlIo(_ControlSession session, List<int> data) async {
    if (_disposed || session.closed) return;
    final transportId = session.transportId;
    if (transportId == null) return;
    try {
      final ok = await _adapter.writeControl(transportId: transportId, data: data);
      if (!ok && !_disposed) {
        unawaited(_enqueue(() => _disconnectControlIfOpen(session, NearbyFailure.linkFailed)));
      }
    } catch (error) {
      if (!_disposed) {
        unawaited(_enqueue(() => _disconnectControlIfOpen(session, _failureFromError(error))));
      }
    }
  }

  Future<void> _disconnectControlIfOpen(_ControlSession session, NearbyFailure failure) async {
    if (_disposed || session.closed) return;
    await _disconnectControl(session, failure);
  }

  Future<void> _onNativeControlOpened(String transportId, bool? eventTlsClient, int? maxMessageSize) async {
    if (_disposed || _closedControlTransports.contains(transportId)) return;
    // Wait for early byte operations already queued for this transport to be
    // buffered/overflowed before deciding whether a Rust session may open.
    await _enqueueControlIo(transportId, () async {});
    if (_disposed || _closedControlTransports.contains(transportId)) return;
    final existing = _controlsByTransport[transportId];
    if (existing != null && !existing.closed) {
      final pending = _pendingControls.remove(transportId);
      if (pending != null && existing.attemptId == null) {
        existing.attemptId = pending.attemptId;
        _controlsByAttempt[pending.attemptId] = existing;
        if (existing.handshakeDone && !existing.ready && !existing.awaitingProbe) {
          await _startOutboundHandshake(existing);
        }
      }
      return;
    }
    if (_overflowControlTransports.remove(transportId)) {
      _ioEarlyControlChunks.remove(transportId);
      final pending = _pendingControls.remove(transportId);
      _rememberClosedControlTransport(transportId);
      try {
        await _adapter.closeControl(transportId: transportId);
      } catch (_) {}
      if (pending != null) {
        await _applyEventInternal(
          ControlDisconnectedEvent(
            attemptId: pending.attemptId,
            transportId: transportId,
            failure: NearbyFailure.protocolError,
          ),
        );
      }
      return;
    }
    final pending = _pendingControls.remove(transportId);
    final initiatedByUs = pending != null;
    // The event's explicit role wins. Older platforms omit it; a transport we
    // initiated is then a TLS client, while an unsolicited inbound transport
    // is a TLS server (or, for auto-connected Direct clients, sends its own
    // event with tlsClient=true).
    final client = eventTlsClient ?? initiatedByUs;
    final role = pending != null ? _roleName(pending.localRole) : 'receiver';
    final kind = pending?.kind ?? _inferControlKind(transportId);
    try {
      final controlId = await _bridge.controlCreate(
        role: role,
        kind: kind,
        expectedFingerprint: null,
        tlsClient: client,
        maxMessageSize: kind == 'aware' ? maxMessageSize : maxMessageSize,
      );
      if (_disposed) {
        try {
          await _bridge.controlClose(controlId);
        } catch (_) {}
        try {
          await _adapter.closeControl(transportId: transportId);
        } catch (_) {}
        return;
      }
      final session = _ControlSession(
        controlId: controlId,
        transportId: transportId,
        attemptId: pending?.attemptId,
        kind: kind,
        tlsClient: client,
        maxMessageSize: maxMessageSize,
      );
      _registerControl(session);
      final attach = _enqueueControlIo(transportId, () => _attachControlIoSession(session));
      unawaited(attach.catchError((Object _, StackTrace _) {}));
    } catch (error) {
      _emitError('controlCreate', error.toString());
      _ioEarlyControlChunks.remove(transportId);
      _ioControlByTransport.remove(transportId);
      _rememberClosedControlTransport(transportId);
      try {
        await _adapter.closeControl(transportId: transportId);
      } catch (_) {}
      if (pending != null) {
        await _applyEventInternal(
          ControlDisconnectedEvent(
            attemptId: pending.attemptId,
            transportId: transportId,
            failure: _failureFromError(error),
          ),
        );
      }
    }
  }

  Future<void> _onNativeControlBytes(String transportId, List<int> data) async {
    _routeNativeControlBytes(transportId, data);
  }

  Future<void> _feedControl(_ControlSession session, List<int> data) async {
    if (session.closed) return;
    try {
      await _bridge.controlFeed(controlId: session.controlId, data: data);
    } catch (error) {
      final code = error is NearbyRustBridgeException ? error.code : error.toString();
      if (code.contains('unknown_control') || code.contains('control_closed')) return;
      _emitError('controlFeed', code);
    }
  }

  Future<void> _onNativeControlClosed(String transportId, String? reason) async {
    final session = _controlsByTransport[transportId];
    if (session != null && !session.closed) {
      await _disconnectControl(session, _failureFromReason(reason));
      return;
    }
    if (_closedControlTransports.contains(transportId)) return;
    _rememberClosedControlTransport(transportId);
    _ioEarlyControlChunks.remove(transportId);
    _ioOverflowedTransports.remove(transportId);
    _ioControlByTransport.remove(transportId);
    _overflowControlTransports.remove(transportId);
    final pending = _pendingControls.remove(transportId);
    if (pending != null) {
      await _applyEventInternal(
        ControlDisconnectedEvent(
          attemptId: pending.attemptId,
          transportId: transportId,
          failure: _failureFromReason(reason),
        ),
      );
    }
  }

  Future<void> _discardPendingControlsForAttempt(String attemptId) async {
    final matches = _pendingControls.values.where((pending) => pending.attemptId == attemptId).toList();
    for (final pending in matches) {
      _pendingControls.remove(pending.transportId);
      _ioEarlyControlChunks.remove(pending.transportId);
      _ioControlByTransport.remove(pending.transportId);
      _overflowControlTransports.remove(pending.transportId);
      _rememberClosedControlTransport(pending.transportId);
      try {
        await _adapter.closeControl(transportId: pending.transportId);
      } catch (_) {}
    }
  }

  Future<void> _disconnectControl(_ControlSession session, NearbyFailure failure) async {
    if (session.closed) return;
    final attemptId = session.attemptId;
    await _closeSessionResources(session, clearSecrets: attemptId != null);
    if (attemptId != null) {
      await _applyEventInternal(
        ControlDisconnectedEvent(attemptId: attemptId, transportId: session.transportId, failure: failure),
      );
    }
  }

  Future<void> _closeSessionResources(
    _ControlSession session, {
    bool closeNative = true,
    bool closeRust = true,
    bool clearSecrets = true,
    bool bypassIoQueue = false,
  }) async {
    if (session.closed) return;
    session.closed = true;
    session.probeToken += 1;
    session.pendingMessages.clear();
    session.pendingBytes = 0;
    _controlsById.remove(session.controlId);
    if (session.transportId != null) {
      final transportId = session.transportId!;
      _controlsByTransport.remove(transportId);
      _pendingControls.remove(transportId);
      _ioEarlyControlChunks.remove(transportId);
      _ioControlByTransport.remove(transportId);
      _overflowControlTransports.remove(transportId);
      _rememberClosedControlTransport(transportId);
    }
    if (session.attemptId != null) {
      if (_controlsByAttempt[session.attemptId!]?.controlId == session.controlId) {
        _controlsByAttempt.remove(session.attemptId!);
      }
      if (clearSecrets) _clearAttemptSecrets(session.attemptId!);
    }
    Future<void> closePlatform() async {
      if (closeNative && session.transportId != null) {
        try {
          await _adapter.closeControl(transportId: session.transportId!);
        } catch (error) {
          _recordCleanupError(session.attemptId ?? '', 'closeControl: $error');
        }
      }
      if (closeRust) {
        try {
          await _bridge.controlClose(session.controlId);
        } catch (error) {
          _recordCleanupError(session.attemptId ?? '', 'controlClose: $error');
        }
      }
    }

    final transportId = session.transportId;
    final task = transportId == null || bypassIoQueue ? closePlatform() : _enqueueControlIo(transportId, closePlatform);
    _trackAsync(task);
  }

  Future<void> _flushControlIo({DateTime? deadline}) async {
    for (final executor in List<_ControlIoExecutor>.of(_controlIoExecutors.values)) {
      await executor.flush(deadline: deadline);
    }
  }

  Future<void> _executeCloseControl(CloseControlEffect effect) async {
    final session = effect.transportId != null ? _controlsByTransport[effect.transportId!] : _controlsByAttempt[effect.attemptId];
    if (session == null) return;
    _closingAttemptIds.add(effect.attemptId);
    session.closing = true;
    await _waitTerminalDelivery(effect.attemptId);
    if (session.transportId != null) {
      final transportId = session.transportId!;
      await _controlIoFor(transportId).flush(deadline: DateTime.now().add(_terminalWriteTimeout));
    }
    await _closeSessionResources(
      session,
      clearSecrets: false,
      // A carrier write that exceeded the terminal timeout must not hold the
      // transport FIFO forever; cleanup closes the session at the deadline.
      bypassIoQueue: session.closing && !session.terminalWritten,
    );
  }

  // ---------------------------------------------------------------------------
  // Control handshake / LAN probe flow (F12, F20)
  // ---------------------------------------------------------------------------

  Future<void> _onRustControlHandshake(String controlId, String peerFingerprint) async {
    final session = _controlsById[controlId];
    if (session == null || session.closed) return;
    session.handshakeDone = true;
    session.peerFingerprint = peerFingerprint;
    if (session.attemptId == null) {
      // Inbound control: wait for Hello to identify the attempt.
      return;
    }
    await _startOutboundHandshake(session);
  }

  Future<void> _startOutboundHandshake(_ControlSession session) async {
    if (session.closed || !session.handshakeDone || session.ready || session.awaitingProbe) return;
    final attemptId = session.attemptId;
    final fingerprint = session.peerFingerprint;
    if (attemptId == null || fingerprint == null) return;
    session.awaitingProbe = true;
    final token = ++session.probeToken;
    try {
      await _maybeSendHello(session);
    } catch (error) {
      _emitError('hello', error.toString());
    }
    _trackAsync(_completeOutboundHandshake(session, attemptId, fingerprint, token));
  }

  Future<void> _completeOutboundHandshake(_ControlSession session, String attemptId, String fingerprint, int token) async {
    while (!_disposed) {
      if (session.closed || session.probeToken != token) return;
      final attempt = _attemptById(attemptId);
      final candidateId = attempt?.candidateId ?? '';
      final outcome = await _getOrRunLanProbe(attemptId, fingerprint);
      var stop = false;
      await _enqueue(() async {
        if (_disposed || session.closed || session.probeToken != token) {
          stop = true;
          return;
        }
        if (outcome.generation != _networkEpoch) {
          // Network changed while probing: discard the stale result and probe
          // again outside the queue before applying ControlConnected.
          return;
        }
        stop = true;
        await _emitLanReachability(
          candidateId: candidateId,
          attemptId: attemptId,
          peerFingerprint: fingerprint,
          reachable: outcome.reachable,
          host: outcome.host,
          port: outcome.port,
          networkGeneration: outcome.generation,
          failure: outcome.failure,
          httpStatus: outcome.httpStatus,
        );
        if (session.closed || session.probeToken != token) return;
        await _applyEventInternal(
          ControlConnectedEvent(attemptId: attemptId, peerFingerprint: fingerprint, transportId: session.transportId),
        );
        session.ready = true;
        session.awaitingProbe = false;
        await _drainSessionMessages(session);
      });
      if (stop) return;
    }
  }

  Future<NearbyLanEndpointSnapshot> _resolveLanEndpointSnapshot(String fingerprint) async {
    final snapshotResolver = _lanEndpointSnapshotResolver ?? NearbyRuntimeHooks.lanEndpointSnapshotResolver;
    if (snapshotResolver != null) {
      try {
        return snapshotResolver(fingerprint);
      } catch (_) {
        return const NearbyLanEndpointSnapshot(endpoints: <NearbyLanEndpoint>[], version: -1);
      }
    }
    final legacy = _lanEndpointResolver ?? NearbyRuntimeHooks.lanEndpointResolver;
    if (legacy != null) {
      try {
        return NearbyLanEndpointSnapshot(endpoints: List<NearbyLanEndpoint>.of(legacy(fingerprint)), version: 0);
      } catch (_) {
        return const NearbyLanEndpointSnapshot(endpoints: <NearbyLanEndpoint>[], version: -1);
      }
    }
    return const NearbyLanEndpointSnapshot(endpoints: <NearbyLanEndpoint>[], version: 0);
  }

  Future<_LanProbeOutcome> _getOrRunLanProbe(String attemptId, String fingerprint, {bool force = false}) async {
    final generation = _networkEpoch;
    // Re-resolving on every call is intentional: device-table or endpoint
    // changes produce a new signature/version and invalidate negative cache.
    final snapshot = await _resolveLanEndpointSnapshot(fingerprint);
    final signature = snapshot.signature;
    _lanEndpointSignatureByAttempt[attemptId] = signature;
    final key = '$attemptId:$generation:$signature';
    if (!force) {
      final cached = _lanProbeCache[key];
      if (cached != null) return cached;
    } else {
      final cached = _lanProbeCache[key];
      if (cached != null && cached.reachable && cached.generation == generation) return cached;
    }
    final existing = _lanProbeInFlight[key];
    if (existing != null) return existing;
    final future = () async {
      final probed = await _runLanProbeWithSnapshot(fingerprint, generation, snapshot);
      if (_networkEpoch == generation) _lanProbeCache[key] = probed;
      return probed;
    }();
    _lanProbeInFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_lanProbeInFlight[key], future)) _lanProbeInFlight.remove(key)?.ignore();
    }
  }

  Future<_LanProbeOutcome> _runLanProbeWithSnapshot(
    String fingerprint,
    int generation,
    NearbyLanEndpointSnapshot snapshot,
  ) async {
    final probe = _lanProbe ?? NearbyRuntimeHooks.lanProbe;
    final endpoints = snapshot.endpoints;
    if (probe == null || endpoints.isEmpty) {
      return _LanProbeOutcome(reachable: false, host: null, port: null, generation: generation);
    }
    final deadline = DateTime.now().add(_lanProbeTimeout);
    final completer = Completer<_LanProbeOutcome>();
    NearbyFailure? firstFailure;
    int? firstHttpStatus;
    var nextIndex = 0;
    var stopped = false;
    final timer = Timer(_lanProbeTimeout, () {
      if (completer.isCompleted) return;
      stopped = true;
      completer.complete(
        _LanProbeOutcome(
          reachable: false,
          host: null,
          port: null,
          generation: generation,
          failure: firstFailure ?? NearbyFailure.timeout,
          httpStatus: firstHttpStatus,
        ),
      );
    });
    void succeed(NearbyLanEndpoint endpoint) {
      if (completer.isCompleted) return;
      stopped = true;
      completer.complete(_LanProbeOutcome(reachable: true, host: endpoint.host, port: endpoint.port, generation: generation));
    }

    void failAll() {
      if (completer.isCompleted) return;
      stopped = true;
      completer.complete(
        _LanProbeOutcome(
          reachable: false,
          host: null,
          port: null,
          generation: generation,
          failure: firstFailure ?? NearbyFailure.networkUnavailable,
          httpStatus: firstHttpStatus,
        ),
      );
    }

    Future<void> worker() async {
      while (!stopped) {
        final index = nextIndex;
        if (index >= endpoints.length) return;
        nextIndex += 1;
        final endpoint = endpoints[index];
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          firstFailure ??= NearbyFailure.timeout;
          return;
        }
        final perEndpoint = _lanProbePerEndpointTimeout < remaining ? _lanProbePerEndpointTimeout : remaining;
        NearbyLanProbeResult result;
        try {
          final Future<NearbyLanProbeResult> resultFuture;
          if (probe is NearbyDetailedLanProbe) {
            resultFuture = (probe as NearbyDetailedLanProbe).probeDetailed(
              fingerprint: fingerprint,
              host: endpoint.host,
              port: endpoint.port,
            );
          } else {
            resultFuture = probe
                .probe(fingerprint: fingerprint, host: endpoint.host, port: endpoint.port)
                .then(
                  (reachable) => NearbyLanProbeResult(
                    reachable: reachable,
                    failure: reachable ? null : NearbyFailure.networkUnavailable,
                  ),
                );
          }
          result = await resultFuture.timeout(
            perEndpoint,
            onTimeout: () => const NearbyLanProbeResult(reachable: false, failure: NearbyFailure.timeout),
          );
        } catch (error) {
          result = NearbyLanProbeResult(
            reachable: false,
            failure: error is NearbyNativeException ? error.failure : _failureFromError(error),
          );
        }
        if (stopped) return;
        if (result.reachable) {
          succeed(endpoint);
          return;
        }
        firstFailure ??= result.failure ?? NearbyFailure.networkUnavailable;
        firstHttpStatus ??= result.httpStatus;
      }
    }

    final workerCount = _lanProbeConcurrency < endpoints.length ? _lanProbeConcurrency : endpoints.length;
    final workers = List<Future<void>>.generate(workerCount, (_) => worker());
    unawaited(
      Future.wait<void>(workers).whenComplete(() {
        if (!stopped) failAll();
      }),
    );
    final outcome = await completer.future;
    timer.cancel();
    return outcome;
  }

  void _scheduleLanWorkIfNeeded(NearbySnapshot snapshot) {
    final attempt = snapshot.attempt;
    if (attempt == null || attempt.terminal || attempt.handoffCompleted || attempt.targetCommitted) return;
    final fingerprint = attempt.peerFingerprint;
    if (fingerprint == null || fingerprint.isEmpty) return;
    if (attempt.bothConfirmed && !_finalLanEvaluatedAttempts.contains(attempt.attemptId)) {
      _finalLanEvaluatedAttempts.add(attempt.attemptId);
      _trackAsync(
        _evaluateLanEndpoints(
          attempt.attemptId,
          fingerprint,
          attempt.candidateId,
          force: true,
          finalEvaluation: true,
        ),
      );
      return;
    }
    if (attempt.phase == NearbyPhase.verifying || (attempt.phase == NearbyPhase.linking && !attempt.bothConfirmed)) {
      final key = '${attempt.attemptId}:${attempt.phase.wireName}:${attempt.localConfirmed}:${attempt.remoteConfirmed}:${attempt.pathEpoch}';
      if (_lanReprobeCheckKeyByAttempt[attempt.attemptId] == key) return;
      _lanReprobeCheckKeyByAttempt[attempt.attemptId] = key;
      _trackAsync(
        _evaluateLanEndpoints(
          attempt.attemptId,
          fingerprint,
          attempt.candidateId,
          force: false,
          finalEvaluation: false,
        ),
      );
    }
  }

  Future<void> _evaluateLanEndpoints(
    String attemptId,
    String fingerprint,
    String candidateId, {
    required bool force,
    required bool finalEvaluation,
  }) async {
    final outcome = await _getOrRunLanProbe(attemptId, fingerprint, force: force);
    await _enqueue(() async {
      if (_disposed) return;
      if (outcome.generation != _networkEpoch) return;
      final current = _attemptById(attemptId);
      if (current == null || current.peerFingerprint != fingerprint) return;
      await _emitLanReachability(
        candidateId: candidateId,
        attemptId: attemptId,
        peerFingerprint: fingerprint,
        reachable: outcome.reachable,
        host: outcome.host,
        port: outcome.port,
        networkGeneration: outcome.generation,
        failure: outcome.failure,
        httpStatus: outcome.httpStatus,
      );
      if (finalEvaluation && current.localRole == kRoleSend && current.awaitingRouteEvaluation) {
        await _applyEventInternal(RouteEvaluationReadyEvent(attemptId: attemptId, networkGeneration: outcome.generation));
      }
    });
  }

  Future<bool> _recheckLanBeforeReselect({
    required String attemptId,
    required int pathEpoch,
    required String? fingerprint,
    required String candidateId,
  }) async {
    if (fingerprint == null || fingerprint.isEmpty) return false;
    final outcome = await _getOrRunLanProbe(attemptId, fingerprint, force: true);
    if (outcome.generation != _networkEpoch) return false;
    var reachable = false;
    await _enqueue(() async {
      if (_disposed) return;
      final current = _attemptById(attemptId);
      if (current == null || current.peerFingerprint != fingerprint) return;
      await _emitLanReachability(
        candidateId: candidateId,
        attemptId: attemptId,
        peerFingerprint: fingerprint,
        reachable: outcome.reachable,
        host: outcome.host,
        port: outcome.port,
        networkGeneration: outcome.generation,
        failure: outcome.failure,
        httpStatus: outcome.httpStatus,
      );
      reachable = outcome.reachable;
    });
    return reachable;
  }

  /// App device-table change hook: invalidates this attempt's negative LAN
  /// cache and re-resolves/probes immediately for the active attempt.
  Future<void> notifyLanEndpointsChanged(String fingerprint) async {
    await start();
    final normalized = fingerprint.trim().toUpperCase();
    final attempt = _latestSnapshot.attempt;
    if (attempt == null || attempt.peerFingerprint == null || attempt.peerFingerprint!.toUpperCase() != normalized) return;
    final attemptId = attempt.attemptId;
    await _enqueue(() async {
      _lanProbeCache.removeWhere((key, _) => key.startsWith('$attemptId:'));
      _lanReprobeCheckKeyByAttempt.remove(attemptId);
    });
    if (_disposed) return;
    final current = _attemptById(attemptId);
    if (current == null || current.peerFingerprint != attempt.peerFingerprint) return;
    final finalEvaluation = current.bothConfirmed && current.localRole == kRoleSend && current.awaitingRouteEvaluation;
    await _evaluateLanEndpoints(
      attemptId,
      current.peerFingerprint!,
      current.candidateId,
      force: true,
      finalEvaluation: finalEvaluation,
    );
  }

  Future<String?> _ensureDirectServiceHandle(String attemptId) async {
    final existing = _sourceHandleFor(attemptId, NearbySource.direct);
    if (existing != null && existing.isNotEmpty) return existing;
    final inFlight = _directHandleWaiters[attemptId];
    if (inFlight != null) return inFlight.future;
    final waiter = Completer<String?>();
    _directHandleWaiters[attemptId] = waiter;
    final timeout = _directServiceRefreshTimeout;
    final adapter = _adapter;
    if (adapter is NearbyDirectServiceRefresher) {
      unawaited(
        Future<void>.sync(() => (adapter as NearbyDirectServiceRefresher).refreshDirectServices(timeout: timeout)).catchError((
          Object error,
          StackTrace _,
        ) {
          _emitError('refreshDirectServices', error.toString());
        }),
      );
    }
    try {
      final handle = await waiter.future.timeout(timeout, onTimeout: () => null);
      if (handle != null && handle.isNotEmpty) return handle;
      final refreshed = _sourceHandleFor(attemptId, NearbySource.direct);
      return refreshed;
    } finally {
      if (identical(_directHandleWaiters[attemptId], waiter)) _directHandleWaiters.remove(attemptId);
    }
  }

  Future<void> _drainSessionMessages(_ControlSession session) async {
    if (session.pendingMessages.isEmpty) return;
    final messages = List<String>.of(session.pendingMessages);
    session.pendingMessages.clear();
    session.pendingBytes = 0;
    for (final message in messages) {
      if (session.closed) return;
      await _handleRustControlMessage(session, message);
    }
  }

  Future<void> _onRustControlMessage(String controlId, String envelopeJson) async {
    final session = _controlsById[controlId];
    if (session == null || session.closed) return;
    // Inbound sessions await Hello before they are bound to an attempt, so
    // those messages must be processed even though `ready` is still false.
    final mustBuffer = !session.handshakeDone || (!session.ready && session.attemptId != null);
    if (mustBuffer) {
      final bytes = utf8.encode(envelopeJson).length;
      if (session.pendingMessages.length >= _maxPendingControlMessages || session.pendingBytes + bytes > _maxPendingControlBytes) {
        await _protocolError(session, 'controlBufferOverflow');
        return;
      }
      session.pendingMessages.add(envelopeJson);
      session.pendingBytes += bytes;
      return;
    }
    await _handleRustControlMessage(session, envelopeJson);
  }

  Future<void> _handleRustControlMessage(_ControlSession session, String envelopeJson) async {
    if (session.closed) return;
    Map<String, dynamic> map;
    try {
      final raw = jsonDecode(envelopeJson);
      if (raw is! Map) throw const FormatException('not an object');
      map = Map<String, dynamic>.from(raw);
    } catch (error) {
      await _protocolError(session, 'invalidControlJson');
      return;
    }
    final type = map['type'];
    if (type is! String) {
      await _protocolError(session, 'missingControlType');
      return;
    }
    if (type == 'Hello') {
      await _handleHello(session, map);
      return;
    }
    // Every non-Hello message must come from the control session bound to the
    // attempt it names. Messages referencing another/old attempt are a
    // protocol violation and close this session only.
    final boundAttemptId = session.attemptId;
    final envelopeAttemptId = map['attemptId'];
    if (boundAttemptId == null || envelopeAttemptId is! String || envelopeAttemptId.isEmpty || envelopeAttemptId != boundAttemptId) {
      await _protocolError(session, 'attemptMismatch');
      return;
    }
    final pathEpoch = _intValue(map['pathEpoch']) ?? 0;
    switch (type) {
      case 'Confirm':
        await _applyEventInternal(PeerConfirmedEvent(attemptId: boundAttemptId));
      case 'Reject':
        await _applyEventInternal(PeerRejectedEvent(attemptId: boundAttemptId, reason: map['reason']?.toString()));
      case 'Propose':
      case 'Accept':
      case 'Unavailable':
      case 'LinkParameters':
      case 'Ready':
      case 'Grant':
      case 'Abort':
      case 'Released':
        await _handleNegotiationMessage(session, map, type, boundAttemptId, pathEpoch);
      default:
        await _protocolError(session, 'unknownControlType');
    }
  }

  Future<void> _handleNegotiationMessage(
    _ControlSession session,
    Map<String, dynamic> map,
    String type,
    String attemptId,
    int pathEpoch,
  ) async {
    switch (type) {
      case 'Propose':
        final path = NearbyPath.tryParse(map['path']);
        if (path == null) return _protocolError(session, 'invalidPath');
        final host = map['host'];
        final hostRole = host == 'sender' ? kRoleSend : (host == 'receiver' ? kRoleReceive : null);
        await _applyEventInternal(
          PathProposedEvent(attemptId: attemptId, pathEpoch: pathEpoch, path: path, hotspotHostRole: hostRole),
        );
      case 'Accept':
        final path = NearbyPath.tryParse(map['path']);
        if (path == null) return _protocolError(session, 'invalidPath');
        await _applyEventInternal(PathAcceptedEvent(attemptId: attemptId, pathEpoch: pathEpoch, path: path));
      case 'Unavailable':
        final path = NearbyPath.tryParse(map['path']);
        if (path == null) return _protocolError(session, 'invalidPath');
        await _applyEventInternal(
          PathUnavailableEvent(
            attemptId: attemptId,
            pathEpoch: pathEpoch,
            path: path,
            failure: NearbyFailure.parse(map['reason'], fallback: NearbyFailure.unsupported),
          ),
        );
      case 'LinkParameters':
        final path = NearbyPath.tryParse(map['path']);
        if (path == null) return _protocolError(session, 'invalidPath');
        final params = _LinkParams(
          awarePassphrase: map['awarePassphrase'] as String?,
          ssid: map['ssid'] as String?,
          passphrase: map['passphrase'] as String?,
          joinKey: map['joinKey'] as String?,
          securityType: map['securityType'] as String?,
        );
        if (path == NearbyPath.direct) {
          final owner = _attemptById(attemptId);
          if (owner == null ||
              owner.pathEpoch != pathEpoch ||
              owner.path != path ||
              owner.localRole != kRoleSend ||
              !_canBootstrapDirect(owner) ||
              !owner.bothConfirmed) {
            return;
          }
        }
        _linkParams[_linkParamsKey(attemptId, pathEpoch)] = params;
        await _applyEventInternal(
          LinkParametersReceivedEvent(attemptId: attemptId, pathEpoch: pathEpoch, path: path),
        );
        await _openWaitingPathWithParams(attemptId, pathEpoch, path, params);
      case 'Ready':
        final path = NearbyPath.tryParse(map['path']);
        if (path == null) return _protocolError(session, 'invalidPath');
        await _applyEventInternal(
          PathReadyEvent(
            attemptId: attemptId,
            pathEpoch: pathEpoch,
            path: path,
            port: _intValue(map['port']),
            reversePort: _intValue(map['reversePort']),
            address: map['address'] as String?,
            streamId: _intValue(map['streamId']),
          ),
        );
      case 'Grant':
        await _applyEventInternal(
          PathGrantedEvent(
            attemptId: attemptId,
            pathEpoch: pathEpoch,
            ticket: map['ticket'] as String?,
            expiresInMs: _intValue(map['expiresInMs']),
          ),
        );
      case 'Abort':
        final attempt = _attemptById(attemptId);
        final failure = NearbyFailure.parse(map['reason'], fallback: NearbyFailure.linkFailed);
        await _applyEventInternal(
          PathAbortedEvent(
            attemptId: attemptId,
            pathEpoch: _intValue(map['failedPathEpoch']) ?? pathEpoch,
            path: attempt?.path,
            failure: failure,
          ),
        );
      case 'Released':
        await _applyEventInternal(
          ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: pathEpoch, reason: map['reason']?.toString()),
        );
    }
  }

  Future<void> _handleHello(_ControlSession session, Map<String, dynamic> map) async {
    final helloAttemptId = map['attemptId'];
    final rid = map['rid'];
    final capabilities = _intValue(map['capabilities']);
    final role = map['role'];
    if (helloAttemptId is! String ||
        tryDecodeNearbyBase64Url(helloAttemptId)?.length != 16 ||
        rid is! String ||
        tryDecodeNearbyBase64Url(rid)?.length != 16 ||
        capabilities == null ||
        (role != 'sender' && role != 'receiver')) {
      await _protocolError(session, 'invalidHello');
      return;
    }
    final remoteRoles = role == 'sender' ? kRoleSend : kRoleReceive;
    if (session.attemptId == null) {
      final peerFingerprint = session.peerFingerprint;
      if (peerFingerprint == null) {
        await _protocolError(session, 'helloBeforeHandshake');
        return;
      }
      // F10: only accept new inbound attempts during the local receive
      // visibility window, for the currently advertised rid and receive role.
      final snapshot = _latestSnapshot;
      final deadline = snapshot.advertiseDeadlineMs;
      final advertisingNow = snapshot.advertising && deadline != null && snapshot.nowMs < deadline;
      final acceptsReceive = (_localRoles & kRoleReceive) != 0;
      final ridMatches = snapshot.advertisingRid != null && snapshot.advertisingRid == rid;
      if (!advertisingNow || !acceptsReceive || !ridMatches) {
        await _sendControlJson(session, <String, dynamic>{
          'v': 1,
          'type': 'Reject',
          'attemptId': helloAttemptId,
          'pathEpoch': 0,
          'reason': 'rejected',
        });
        session.closing = true;
        await _awaitControlWriteDrain(session);
        await _closeSessionResources(session);
        return;
      }
      session.attemptId = helloAttemptId;
      _controlsByAttempt[helloAttemptId] = session;
      await _applyEventInternal(
        IncomingAttemptEvent(
          attemptId: helloAttemptId,
          rid: rid,
          remoteRoles: remoteRoles,
          remoteCapabilities: capabilities,
          controlTransportId: session.transportId,
          peerFingerprint: peerFingerprint,
        ),
      );
      await _sendHelloRaw(
        session,
        attemptId: helloAttemptId,
        localRole: kRoleReceive,
        targetRid: rid,
      );
      await _applyEventInternal(
        ControlConnectedEvent(
          attemptId: helloAttemptId,
          peerFingerprint: peerFingerprint,
          transportId: session.transportId,
        ),
      );
      await _applyEventInternal(
        PeerCapabilitiesUpdatedEvent(
          attemptId: helloAttemptId,
          remoteRoles: remoteRoles,
          remoteCapabilities: capabilities,
        ),
      );
      await _applyEventInternal(
        PeerAttemptObservedEvent(
          peerAttemptId: helloAttemptId,
          peerFingerprint: peerFingerprint,
          initiatedByPeer: true,
        ),
      );
      session.ready = true;
      await _drainSessionMessages(session);
      _trackAsync(_probeInboundLan(helloAttemptId, peerFingerprint));
      return;
    }

    final currentAttemptId = session.attemptId!;
    if (helloAttemptId == currentAttemptId) {
      await _applyEventInternal(
        PeerCapabilitiesUpdatedEvent(
          attemptId: currentAttemptId,
          remoteRoles: remoteRoles,
          remoteCapabilities: capabilities,
        ),
      );
      return;
    }
    // A different peer attempt on a bound control session is an explicit
    // arbitration signal only; it must not change this session's attempt.
    final peerFingerprint = session.peerFingerprint;
    if (peerFingerprint != null) {
      await _applyEventInternal(
        PeerAttemptObservedEvent(
          peerAttemptId: helloAttemptId,
          peerFingerprint: peerFingerprint,
          initiatedByPeer: true,
        ),
      );
    }
  }

  Future<void> _probeInboundLan(String attemptId, String fingerprint) async {
    while (!_disposed) {
      final outcome = await _getOrRunLanProbe(attemptId, fingerprint);
      var stop = false;
      await _enqueue(() async {
        if (_disposed) {
          stop = true;
          return;
        }
        if (outcome.generation != _networkEpoch) {
          return;
        }
        stop = true;
        final attempt = _attemptById(attemptId);
        if (attempt == null || attempt.peerFingerprint != fingerprint) return;
        await _emitLanReachability(
          candidateId: attempt.candidateId,
          attemptId: attemptId,
          peerFingerprint: fingerprint,
          reachable: outcome.reachable,
          host: outcome.host,
          port: outcome.port,
          networkGeneration: outcome.generation,
          failure: outcome.failure,
          httpStatus: outcome.httpStatus,
        );
      });
      if (stop) return;
    }
  }

  Future<void> _protocolError(_ControlSession session, String code) async {
    _emitError('control:$code', null);
    await _disconnectControl(session, NearbyFailure.protocolError);
  }

  Future<void> _maybeSendHello(_ControlSession session) async {
    if (session.helloSent || session.closed) return;
    final attemptId = session.attemptId;
    if (attemptId == null) return;
    final attempt = _attemptById(attemptId);
    if (attempt == null) return;
    await _sendHelloRaw(session, attemptId: attemptId, localRole: attempt.localRole, targetRid: attempt.rid);
  }

  Future<void> _sendHelloRaw(
    _ControlSession session, {
    required String attemptId,
    required int localRole,
    required String targetRid,
  }) async {
    if (session.helloSent) return;
    final pairing = switch (session.kind) {
      'aware' => 'aware',
      'hotspot' => 'hotspot',
      'directControl' || 'managed' => 'system',
      _ => 'none',
    };
    final message = <String, dynamic>{
      'v': 1,
      'type': 'Hello',
      'attemptId': attemptId,
      'pathEpoch': 0,
      'role': _roleName(localRole),
      'rid': targetRid,
      'capabilities': _localCapabilities,
      'pairing': pairing,
      'stream': session.kind,
    };
    await _sendControlJson(session, message);
    session.helloSent = true;
  }

  Future<bool> _sendControlJson(_ControlSession session, Map<String, dynamic> message) async {
    if (session.closed) return false;
    try {
      await _bridge.controlSend(controlId: session.controlId, messageJson: jsonEncode(message));
      return true;
    } catch (error) {
      final code = error is NearbyRustBridgeException ? error.code : error.toString();
      if (code.contains('unknown_control') || code.contains('control_closed') || code.contains('handshake_incomplete')) {
        return false;
      }
      _emitError('controlSend', code);
      return false;
    }
  }

  Future<void> _onRustControlClosed(String controlId, String reason) async {
    final session = _controlsById[controlId];
    if (session == null || session.closed) return;
    final attemptId = session.attemptId;
    await _closeSessionResources(session, closeNative: true, closeRust: false);
    if (attemptId != null) {
      await _applyEventInternal(
        ControlDisconnectedEvent(
          attemptId: attemptId,
          transportId: session.transportId,
          failure: _failureFromReason(reason),
        ),
      );
    }
  }

  Future<void> _executeSendControl(SendControlEffect effect, NearbySnapshot snapshot) async {
    final session = _controlForAttempt(effect.attemptId);
    if (session == null) {
      _emitError('controlUnavailable', null);
      return;
    }
    final attempt = snapshot.attempt?.attemptId == effect.attemptId ? snapshot.attempt : _attemptById(effect.attemptId);
    // An Abort can be a path-level failure that the attempt survives (release
    // handshake, then retry or alternate hotspot host). Only an Abort/Reject
    // issued as the attempt ends is a terminal frame; treating a retryable
    // Abort as terminal would drop this attempt's follow-up Released receipt.
    final attemptEnding = attempt == null || attempt.terminal || attempt.phase == NearbyPhase.failed;
    final terminalFrame =
        effect.type == NearbyControlType.reject ||
        (effect.type == NearbyControlType.abort && attemptEnding) ||
        (effect.type == NearbyControlType.ready && effect.path == NearbyPath.lan && effect.reason == 'lanHandoff');
    if (_closingAttemptIds.contains(effect.attemptId) && !terminalFrame) return;
    if (effect.type == NearbyControlType.propose && effect.path != null && effect.path != NearbyPath.lan) {
      if (attempt != null && attempt.localRole == kRoleSend) {
        // Any reselection first re-resolves LAN endpoints (R3). If LAN became
        // reachable, skip this unsent proposal and let the coordinator advance
        // to the LAN path without touching the peer.
        if (effect.pathEpoch > 0) {
          final lanReachable = await _recheckLanBeforeReselect(
            attemptId: effect.attemptId,
            pathEpoch: effect.pathEpoch,
            fingerprint: attempt.peerFingerprint,
            candidateId: attempt.candidateId,
          );
          if (_disposed || _closingAttemptIds.contains(effect.attemptId)) return;
          if (lanReachable) {
            await _applyEventInternal(
              PathSkippedEvent(
                attemptId: effect.attemptId,
                pathEpoch: effect.pathEpoch,
                path: effect.path!,
                reason: 'lanReachable',
              ),
            );
            return;
          }
        }
        if (effect.path == NearbyPath.direct && !_canBootstrapDirect(attempt)) {
          final handle = await _ensureDirectServiceHandle(effect.attemptId);
          if (_disposed || _closingAttemptIds.contains(effect.attemptId)) return;
          if (handle == null || handle.isEmpty) {
            // R2: never send Propose Direct without a current service handle.
            await _applyEventInternal(
              PathSkippedEvent(
                attemptId: effect.attemptId,
                pathEpoch: effect.pathEpoch,
                path: NearbyPath.direct,
                reason: 'noServiceHandle',
              ),
            );
            return;
          }
          _sourceHandlesByAttempt.putIfAbsent(effect.attemptId, () => <NearbySource, List<String>>{})[NearbySource.direct] = <String>[handle];
        }
      }
    }
    final message = <String, dynamic>{
      'v': 1,
      'attemptId': effect.attemptId,
      'pathEpoch': effect.pathEpoch,
    };
    switch (effect.type) {
      case NearbyControlType.hello:
        if (attempt != null) {
          await _sendHelloRaw(session, attemptId: attempt.attemptId, localRole: attempt.localRole, targetRid: attempt.rid);
        }
        return;
      case NearbyControlType.confirm:
        message['type'] = 'Confirm';
      case NearbyControlType.reject:
        message['type'] = 'Reject';
        message['reason'] = effect.reason ?? effect.failure?.wireName ?? 'rejected';
      case NearbyControlType.propose:
        final path = effect.path ?? attempt?.path;
        if (path == null) return _emitError('controlPathMissing', null);
        message['type'] = 'Propose';
        message['path'] = path.wireName;
        if (path == NearbyPath.hotspot) {
          final hostRole = effect.hotspotHostRole ?? attempt?.hotspotHostRole ?? 0;
          if (hostRole == kRoleSend) {
            message['host'] = 'sender';
          } else if (hostRole == kRoleReceive) {
            message['host'] = 'receiver';
          }
        }
      case NearbyControlType.accept:
        final path = effect.path ?? attempt?.path;
        if (path == null) return _emitError('controlPathMissing', null);
        message['type'] = 'Accept';
        message['path'] = path.wireName;
      case NearbyControlType.unavailable:
        final path = effect.path ?? attempt?.path ?? NearbyPath.aware;
        message['type'] = 'Unavailable';
        message['path'] = path.wireName;
        message['reason'] = effect.reason ?? effect.failure?.wireName ?? NearbyFailure.unsupported.wireName;
      case NearbyControlType.linkParameters:
        final params = _linkParams[_linkParamsKey(effect.attemptId, effect.pathEpoch)];
        final path = effect.path ?? attempt?.path ?? NearbyPath.aware;
        message['type'] = 'LinkParameters';
        message['path'] = path.wireName;
        if (params?.awarePassphrase != null) message['awarePassphrase'] = params!.awarePassphrase;
        if (params?.ssid != null) message['ssid'] = params!.ssid;
        if (params?.passphrase != null) message['passphrase'] = params!.passphrase;
        if (params?.joinKey != null) message['joinKey'] = params!.joinKey;
        if (params?.securityType != null) message['securityType'] = params!.securityType;
      case NearbyControlType.ready:
        final path = effect.path ?? attempt?.path;
        if (path == null) return _emitError('controlPathMissing', null);
        final handoffAck = path == NearbyPath.lan && effect.reason == 'lanHandoff';
        final port = path == NearbyPath.lan ? (_lanReadyPort() ?? _serverPort ?? _localPort()) : _requireServerPort();
        if (port == null) {
          if (handoffAck) return;
          await _failPreparedPath(effect.attemptId, effect.pathEpoch, path, NearbyFailure.unsupported);
          return;
        }
        final record = _findRecordFor(effect.attemptId, effect.pathEpoch);
        final address = record?.localAddress ?? record?.hotspotInfo?.localAddress;
        message['type'] = 'Ready';
        message['path'] = path.wireName;
        message['port'] = port;
        message['reversePort'] = port;
        if (address != null && address.isNotEmpty) message['address'] = address;
        final streamId = path == NearbyPath.appleP2p ? int.tryParse(record?.remoteStreamId ?? '') : null;
        if (streamId != null && streamId > 0) message['streamId'] = streamId;
      case NearbyControlType.grant:
        final localFp = _securityContext?.call()?.certificateHash;
        final peerFp = attempt?.peerFingerprint;
        final record = _findRecordFor(effect.attemptId, effect.pathEpoch);
        if (record != null && (record.bindExpectFailedReason != null || record.releaseRequested || record.nativeClosed)) {
          _emitError('grantPathUnavailable', record.bindExpectFailedReason ?? 'released');
          await _failGrant(effect.attemptId, effect.pathEpoch, NearbyFailure.bindFailed);
          return;
        }
        if (localFp == null || peerFp == null) {
          _emitError('issueGrant', 'identity_unavailable');
          await _failGrant(effect.attemptId, effect.pathEpoch, NearbyFailure.identityMismatch);
          return;
        }
        String ticket;
        try {
          final receiverFp = attempt?.localRole == kRoleReceive ? localFp : peerFp;
          final senderFp = attempt?.localRole == kRoleReceive ? peerFp : localFp;
          ticket = await _bridge.issueGrant(
            attemptId: effect.attemptId,
            pathEpoch: effect.pathEpoch,
            receiverFingerprint: receiverFp,
            senderFingerprint: senderFp,
          );
        } catch (error) {
          _emitError('issueGrant', error.toString());
          await _failGrant(effect.attemptId, effect.pathEpoch, NearbyFailure.bindFailed);
          return;
        }
        if (ticket.isEmpty) {
          _emitError('issueGrant', 'empty_ticket');
          await _failGrant(effect.attemptId, effect.pathEpoch, NearbyFailure.bindFailed);
          return;
        }
        message['type'] = 'Grant';
        message['ticket'] = ticket;
        message['expiresInMs'] = effect.expiresInMs ?? kNearbyTicketTtlMs;
      case NearbyControlType.abort:
        message['type'] = 'Abort';
        message['reason'] = effect.reason ?? effect.failure?.wireName ?? 'aborted';
        if (effect.path != null || effect.failure != null) {
          message['failedPathEpoch'] = effect.pathEpoch;
        }
      case NearbyControlType.released:
        message['type'] = 'Released';
        message['reason'] = effect.reason ?? 'released';
    }
    await _sendControlJson(session, message);
    if (terminalFrame) {
      await _recordTerminalDelivery(session, effect.attemptId);
    }
  }

  Future<void> _failGrant(String attemptId, int pathEpoch, NearbyFailure failure) async {
    await _applyEventInternal(BindFailedEvent(attemptId: attemptId, pathEpoch: pathEpoch, failure: failure));
  }

  Future<void> _failPreparedPath(String attemptId, int pathEpoch, NearbyPath path, NearbyFailure failure) async {
    await _applyEventInternal(
      LinkFailedEvent(
        attemptId: attemptId,
        pathHandle: _findRecordFor(attemptId, pathEpoch)?.pathHandle,
        path: path,
        pathEpoch: pathEpoch,
        failure: failure,
      ),
    );
  }

  Future<void> _executeRejectIncomingAttempt(RejectIncomingAttemptEffect effect) async {
    final session = _controlsByAttempt[effect.remoteAttemptId];
    if (session == null) return;
    await _sendControlJson(session, <String, dynamic>{
      'v': 1,
      'type': 'Reject',
      'attemptId': effect.remoteAttemptId,
      'pathEpoch': 0,
      'reason': effect.reason.wireName,
    });
    session.closing = true;
    await _awaitControlWriteDrain(session);
    await _closeSessionResources(session);
  }

  // ---------------------------------------------------------------------------
  // Path opening, leases, and binding
  // ---------------------------------------------------------------------------

  Future<void> _executeOpenPath(OpenPathEffect effect) async {
    if (_closingAttemptIds.contains(effect.attemptId)) return;
    final pathHandle = effect.pathHandle;
    if (effect.path == NearbyPath.lan) return;
    final existing = _pathRecords[pathHandle];
    if (existing != null) return;
    if (_releasedPathHandles.contains(pathHandle)) return;
    final record = _PathRecord(
      pathHandle: pathHandle,
      attemptId: effect.attemptId,
      pathEpoch: effect.pathEpoch,
      path: effect.path,
      localRole: effect.localRole,
      deadlineMs: effect.deadlineMs,
    );
    _pathRecords[pathHandle] = record;
    if (!_directAvailable) {
      record.neverOpened = true;
      record.nativeClosed = true;
      await _failPath(record, NearbyFailure.unsupported);
      return;
    }
    final restricted = await _ensureEntranceRestricted('openPath:${effect.path.wireName}');
    if (!restricted) {
      record.neverOpened = true;
      record.nativeClosed = true;
      await _failPath(record, _entranceLastFailure ?? NearbyFailure.unsupported);
      return;
    }
    try {
      switch (effect.path) {
        case NearbyPath.aware:
          final attempt = _attemptById(effect.attemptId);
          final rid = attempt?.rid;
          final serverPort = _requireServerPort();
          if (attempt == null || rid == null || rid.isEmpty || serverPort == null) {
            await _failPath(record, NearbyFailure.unsupported);
            return;
          }
          final awareHandle = _sourceHandleFor(effect.attemptId, NearbySource.aware) ?? '';
          final initiator = effect.localRole == kRoleSend;
          if (!initiator) {
            final passphrase = newNearbyTicket();
            record.awarePassphrase = passphrase;
            final params = _LinkParams(awarePassphrase: passphrase);
            _linkParams[_linkParamsKey(effect.attemptId, effect.pathEpoch)] = params;
            await _sendLinkParameters(effect.attemptId, effect.pathEpoch, NearbyPath.aware, params);
            await _adapterOpenAwarePath(
              record: record,
              pathHandle: pathHandle,
              awareHandle: awareHandle,
              passphrase: passphrase,
              localPort: serverPort,
              rid: rid,
              initiator: false,
            );
          } else {
            final params = _linkParams[_linkParamsKey(effect.attemptId, effect.pathEpoch)];
            final passphrase = params?.awarePassphrase;
            if (passphrase == null || passphrase.isEmpty) {
              record.waitingForParams = true;
            } else {
              record.awarePassphrase = passphrase;
              await _adapterOpenAwarePath(
                record: record,
                pathHandle: pathHandle,
                awareHandle: awareHandle,
                passphrase: passphrase,
                localPort: serverPort,
                rid: rid,
                initiator: true,
              );
            }
          }
        case NearbyPath.direct:
          final directAttempt = _attemptById(effect.attemptId);
          if (directAttempt != null && _canBootstrapDirect(directAttempt)) {
            final key = _linkParamsKey(effect.attemptId, effect.pathEpoch);
            if (effect.localRole == kRoleReceive) {
              // Group credentials are single-use and travel only over the verified control link.
              final params = _LinkParams(ssid: 'DIRECT-YL-${newNearbyId().substring(0, 12)}', passphrase: newNearbyTicket());
              _linkParams[key] = params;
              await _openConfiguredDirect(record, params);
            } else {
              final params = _linkParams[key];
              if (params == null) {
                record.waitingForParams = true;
              } else {
                await _openConfiguredDirect(record, params);
              }
            }
            return;
          }
          final serviceHandle = _sourceHandleFor(effect.attemptId, NearbySource.direct) ?? '';
          // The sender is the P2P initiator: it must have observed the receiver's
          // Direct DNS-SD service (device address + instance). Without that handle
          // the native layer can only wait for an inbound group that never forms;
          // fail promptly so the coordinator can fall back to the temporary hotspot
          // before the 20 s path deadline expires.
          if (effect.localRole == kRoleSend && serviceHandle.isEmpty) {
            await _failPath(record, NearbyFailure.linkFailed);
            return;
          }
          await _runPathPlatform(
            record,
            'openDirectGroup',
            () => _adapter.openDirectGroup(pathHandle: pathHandle, serviceHandle: serviceHandle),
          );
        case NearbyPath.appleP2p:
          final endpointRef = effect.localRole == kRoleSend ? (_sourceHandleFor(effect.attemptId, NearbySource.appleP2p) ?? '') : '';
          await _runPathPlatform(
            record,
            'openManagedStream',
            () => _adapter.openManagedStream(pathHandle: pathHandle, endpointRef: endpointRef),
          );
        case NearbyPath.hotspot:
          final attempt = _attemptById(effect.attemptId);
          if (attempt == null) {
            await _failPath(record, NearbyFailure.unsupported);
            return;
          }
          final host = _isHotspotHost(attempt);
          record.hotspotHost = host;
          if (host) {
            final startKey = 'open:${effect.attemptId}:$pathHandle:startHotspot';
            final startTask = _startPlatformTask<NearbyHotspotInfo>(
              startKey,
              () => _adapter.startHotspot(pathHandle: pathHandle, operationId: _hotspotOperationId(record)),
            );
            record.openTask = startTask;
            NearbyHotspotInfo info;
            try {
              info = await startTask.future;
            } on _PlatformTaskCancelled {
              _trackLateHotspotStart(startTask, pathHandle);
              return;
            } finally {
              if (identical(record.openTask, startTask)) record.openTask = null;
            }
            if (startTask.cancelled || _recordAbandoned(record)) {
              _trackLateHotspotStart(startTask, pathHandle);
              return;
            }
            record.hotspotInfo = info;
            record.localAddress = info.localIp ?? info.localAddress;
            record.interfaceName = info.interfaceName;
            record.securityType = info.securityType;
            record.networkRef = info.networkRef ?? record.networkRef;
            if (info.interfaceName.isNotEmpty && record.localAddress != null && record.localAddress!.isNotEmpty) {
              _interfaceIps[info.interfaceName] = record.localAddress!;
            }
            final params = _LinkParams(
              ssid: info.ssid,
              passphrase: info.passphrase,
              securityType: info.securityType,
            );
            _linkParams[_linkParamsKey(effect.attemptId, effect.pathEpoch)] = params;
            if (_recordAbandoned(record)) return;
            await _sendLinkParameters(effect.attemptId, effect.pathEpoch, NearbyPath.hotspot, params);
          } else {
            final params = _linkParams[_linkParamsKey(effect.attemptId, effect.pathEpoch)];
            final ssid = params?.ssid;
            if (ssid == null || ssid.isEmpty) {
              record.waitingForParams = true;
            } else {
              record.ssid = ssid;
              record.passphrase = params?.passphrase;
              record.securityType = params?.securityType;
              await _runPathPlatform(
                record,
                'joinHotspot',
                () => _adapter.joinHotspot(
                  pathHandle: pathHandle,
                  ssid: ssid,
                  passphrase: params?.passphrase ?? '',
                  operationId: _hotspotOperationId(record),
                  securityType: params?.securityType,
                  remoteAddress: attempt.remoteHost,
                ),
              );
              if (_recordAbandoned(record)) return;
              // The native layer emits `joinRequested` once the OS network
              // request is actually submitted; that event (not this return)
              // drives SystemAuthorizationShownEvent so a request that never
              // reached the system cannot extend the link deadline.
            }
          }
        case NearbyPath.lan:
          break;
      }
    } on _PlatformTaskCancelled {
      // Release/close owns cleanup after a platform task was cancelled.
    } catch (error) {
      await _failPath(record, _failureFromError(error));
    }
  }

  Future<void> _adapterOpenAwarePath({
    _PathRecord? record,
    required String pathHandle,
    required String awareHandle,
    required String passphrase,
    required int localPort,
    required String rid,
    required bool initiator,
  }) async {
    final adapter = _adapter;
    Future<void> open() => adapter.openAwarePath(
      pathHandle: pathHandle,
      awareHandle: awareHandle,
      passphrase: passphrase,
      localPort: localPort,
      rid: rid,
      initiator: initiator,
    );
    if (record != null) {
      await _runPathPlatform(record, 'openAwarePath', open);
    } else {
      await open();
    }
  }

  bool _recordAbandoned(_PathRecord record) {
    return _disposed || record.releaseRequested || record.nativeClosed || record.releasedReported;
  }

  Future<T> _runPathPlatform<T>(_PathRecord record, String operation, Future<T> Function() action) async {
    final task = _startPlatformTask<T>(
      'open:${record.attemptId}:${record.pathHandle}:$operation',
      action,
    );
    record.openTask = task;
    try {
      final result = await task.future;
      if (task.cancelled || _recordAbandoned(record)) {
        throw _PlatformTaskCancelled(task.label);
      }
      return result;
    } finally {
      if (identical(record.openTask, task)) record.openTask = null;
    }
  }

  void _trackLateHotspotStart(_CancellablePlatformTask<NearbyHotspotInfo> task, String pathHandle) {
    _trackAsync(
      task.rawFuture.then<void>(
        (info) {
          unawaited(
            _enqueue(() async {
              if (_disposed) return;
              final record = _pathRecords[pathHandle];
              if (record != null && !_recordAbandoned(record)) return;
              try {
                await _adapter.stopHotspot(pathHandle: pathHandle);
              } catch (_) {}
              try {
                await _adapter.closePath(pathHandle: pathHandle);
              } catch (_) {}
            }),
          );
        },
        onError: (Object error, StackTrace stackTrace) {},
      ),
    );
  }

  bool _isHotspotHost(NearbyAttempt attempt) {
    if (attempt.hotspotHostRole != 0) {
      return attempt.hotspotHostRole == attempt.localRole;
    }
    final local = attempt.localCapabilities;
    final remote = attempt.remoteCapabilities;
    final receiverCaps = attempt.localRole == kRoleReceive ? local : remote;
    final senderCaps = attempt.localRole == kRoleReceive ? remote : local;
    if ((receiverCaps & kCapHostHotspot) != 0 && (senderCaps & kCapJoinHotspot) != 0) {
      return attempt.localRole == kRoleReceive;
    }
    if ((senderCaps & kCapHostHotspot) != 0 && (receiverCaps & kCapJoinHotspot) != 0) {
      return attempt.localRole == kRoleSend;
    }
    return false;
  }

  Future<void> _sendLinkParameters(
    String attemptId,
    int pathEpoch,
    NearbyPath path,
    _LinkParams params,
  ) async {
    final session = _controlForAttempt(attemptId);
    if (session == null) return;
    final message = <String, dynamic>{
      'v': 1,
      'type': 'LinkParameters',
      'attemptId': attemptId,
      'pathEpoch': pathEpoch,
      'path': path.wireName,
      if (params.awarePassphrase != null) 'awarePassphrase': params.awarePassphrase,
      if (params.ssid != null) 'ssid': params.ssid,
      if (params.passphrase != null) 'passphrase': params.passphrase,
      if (params.joinKey != null) 'joinKey': params.joinKey,
      if (params.securityType != null) 'securityType': params.securityType,
    };
    await _sendControlJson(session, message);
  }

  bool _canBootstrapDirect(NearbyAttempt attempt) =>
      (attempt.localCapabilities & attempt.remoteCapabilities & kCapDirectGroup) != 0 && _controlForAttempt(attempt.attemptId)?.kind == 'gatt';

  Future<void> _openConfiguredDirect(_PathRecord record, _LinkParams params) async {
    final attempt = _attemptById(record.attemptId);
    if (attempt == null ||
        attempt.pathEpoch != record.pathEpoch ||
        !_canBootstrapDirect(attempt) ||
        !RegExp(r'^DIRECT-YL-[a-zA-Z0-9_-]{12}$').hasMatch(params.ssid ?? '') ||
        !RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(params.passphrase ?? '')) {
      await _failPath(record, NearbyFailure.protocolError);
      return;
    }
    await _runPathPlatform(
      record,
      'openDirectGroup',
      () => _adapter.openDirectGroup(
        pathHandle: record.pathHandle,
        serviceHandle: '',
        groupName: params.ssid,
        passphrase: params.passphrase,
        groupOwner: record.localRole == kRoleReceive,
      ),
    );
  }

  Future<void> _openWaitingPathWithParams(
    String attemptId,
    int pathEpoch,
    NearbyPath path,
    _LinkParams params,
  ) async {
    for (final record in List<_PathRecord>.of(_pathRecords.values)) {
      if (!record.waitingForParams ||
          record.releaseRequested ||
          record.nativeClosed ||
          record.attemptId != attemptId ||
          record.pathEpoch != pathEpoch ||
          record.path != path) {
        continue;
      }
      record.waitingForParams = false;
      try {
        if (path == NearbyPath.direct) {
          await _openConfiguredDirect(record, params);
        } else if (path == NearbyPath.aware) {
          final passphrase = params.awarePassphrase;
          if (passphrase == null || passphrase.isEmpty) continue;
          record.awarePassphrase = passphrase;
          final handle = _sourceHandleFor(attemptId, NearbySource.aware) ?? '';
          final attempt = _attemptById(attemptId);
          final rid = attempt?.rid;
          final serverPort = _requireServerPort();
          if (rid == null || rid.isEmpty || serverPort == null) {
            await _failPath(record, NearbyFailure.unsupported);
            continue;
          }
          await _adapterOpenAwarePath(
            record: record,
            pathHandle: record.pathHandle,
            awareHandle: handle,
            passphrase: passphrase,
            localPort: serverPort,
            rid: rid,
            initiator: true,
          );
        } else if (path == NearbyPath.hotspot) {
          final ssid = params.ssid;
          if (ssid == null || ssid.isEmpty) continue;
          record.ssid = ssid;
          record.passphrase = params.passphrase;
          record.securityType = params.securityType;
          final joinAttempt = _attemptById(attemptId);
          await _runPathPlatform(
            record,
            'joinHotspot',
            () => _adapter.joinHotspot(
              pathHandle: record.pathHandle,
              ssid: ssid,
              passphrase: params.passphrase ?? '',
              operationId: _hotspotOperationId(record),
              securityType: params.securityType,
              remoteAddress: joinAttempt?.remoteHost,
            ),
          );
          if (_recordAbandoned(record)) continue;
        }
      } on _PlatformTaskCancelled {
        // Release/close owns cleanup after a platform task was cancelled.
      } catch (error) {
        await _failPath(record, _failureFromError(error));
      }
    }
  }

  String? _sourceHandleFor(String attemptId, NearbySource source) {
    final stored = _sourceHandlesByAttempt[attemptId];
    final handles = stored?[source];
    if (handles != null && handles.isNotEmpty) return handles.first;
    final attempt = _attemptById(attemptId);
    if (attempt == null) return null;
    for (final candidate in _latestSnapshot.candidates) {
      if (candidate.candidateId != attempt.candidateId) continue;
      for (final observation in candidate.observations) {
        if (observation.source == source && observation.sourceHandle.isNotEmpty) {
          return observation.sourceHandle;
        }
      }
    }
    return null;
  }

  _PathRecord? _findRecordFor(String attemptId, int pathEpoch, {String? pathHandle}) {
    if (pathHandle != null) {
      final direct = _pathRecords[pathHandle];
      if (direct != null) return direct;
    }
    for (final record in _pathRecords.values) {
      if (record.attemptId == attemptId && record.pathEpoch == pathEpoch && !record.releasedReported) return record;
    }
    return null;
  }

  List<String> _localAddressesFor(_PathRecord record) {
    final addresses = <String>{};
    void add(String? value) {
      final trimmed = value?.trim();
      if (trimmed == null || trimmed.isEmpty) return;
      addresses.add(trimmed);
    }

    add(record.localAddress);
    add(record.hotspotInfo?.localAddress);
    final iface = record.interfaceName;
    if (iface != null && iface.isNotEmpty) add(_interfaceIps[iface]);
    return addresses.toList(growable: false);
  }

  String? _primaryLocalAddressFor(_PathRecord record) {
    final addresses = _localAddressesFor(record);
    if (addresses.isEmpty) return null;
    return addresses.first;
  }

  Future<void> _onNativeLinkReady(NearbyNativeLinkReadyEvent event) async {
    final record = _pathRecords[event.pathHandle];
    if (record == null) {
      try {
        await _adapter.closePath(pathHandle: event.pathHandle);
      } catch (_) {}
      return;
    }
    if (record.releaseRequested || record.releasedReported) return;
    if (!record.linkReadyReceived) {
      record.linkReadyReceived = true;
      if (record.path == NearbyPath.direct && record.localRole == kRoleReceive) {
        final params = _linkParams.remove(_linkParamsKey(record.attemptId, record.pathEpoch));
        if (params != null) {
          await _sendLinkParameters(record.attemptId, record.pathEpoch, record.path, params);
          if (_recordAbandoned(record)) return;
        }
      }
      final local = (event.localAddress != null && event.localAddress!.isNotEmpty) ? event.localAddress : null;
      record.localAddress = local ?? record.localAddress;
      record.interfaceName = (event.interfaceName != null && event.interfaceName!.isNotEmpty) ? event.interfaceName : record.interfaceName;
      record.networkRef = event.networkRef ?? record.networkRef;
      if (event.localIp != null && event.localIp!.isNotEmpty) {
        record.localAddress = event.localIp;
      }
      if (event.securityType != null && event.securityType!.isNotEmpty) {
        record.securityType = event.securityType;
      }
      final streamId = record.path == NearbyPath.appleP2p ? _positiveIntString(event.networkRef) : null;
      if (streamId != null) {
        record.remoteStreamId = streamId;
      } else if ((record.path == NearbyPath.aware || record.path == NearbyPath.appleP2p) &&
          event.host != null &&
          event.host!.isNotEmpty &&
          event.port != null &&
          event.port! > 0) {
        record.remoteHost = event.host;
        record.remotePort = event.port;
      } else if (record.path == NearbyPath.direct) {
        // Direct linkReady carries the control socket's address/port (53318).
        // The v2 server port and peer address are learned from the peer Ready
        // message before bind; defer lease activation until then.
        if (event.host != null && event.host!.isNotEmpty) record.remoteHost = event.host;
      } else if (record.path == NearbyPath.hotspot) {
        // The native hotspot callback reports the local interface address; the
        // peer endpoint is learned from the peer's Ready control message.
        record.localAddress ??= event.host;
      } else if (event.host != null && event.host!.isNotEmpty && event.port != null && event.port! > 0) {
        record.remoteHost = event.host;
        record.remotePort = event.port;
      }
      final iface = record.interfaceName;
      final addr = record.localAddress;
      if (iface != null && iface.isNotEmpty && addr != null && addr.isNotEmpty) {
        _interfaceIps[iface] = addr;
      }
    }
    final attempt = _attemptById(record.attemptId);
    if (attempt == null || attempt.peerFingerprint == null) {
      await _failPath(record, NearbyFailure.linkFailed);
      return;
    }
    if (record.leaseId == null && (record.remoteStreamId != null || (record.remoteHost != null && (record.remotePort ?? 0) > 0))) {
      try {
        await _activateLeaseForRecord(record, attempt);
      } catch (error) {
        record.leaseError = error.toString();
        _emitError('activateLease', error.toString());
        await _failPath(record, _failureFromError(error));
        return;
      }
    }
    if (!record.linkReadyReported) {
      record.linkReadyReported = true;
      await _applyEventInternal(
        LinkReadyEvent(
          pathHandle: record.pathHandle,
          path: record.path,
          pathEpoch: record.pathEpoch,
          attemptId: record.attemptId,
          leaseId: record.leaseId,
          remoteHost: record.path == NearbyPath.hotspot ? null : record.remoteHost,
          remotePort: record.path == NearbyPath.hotspot ? null : record.remotePort,
          managedStreamId: record.remoteStreamId == null ? null : int.tryParse(record.remoteStreamId!),
          expiresAtMs: null,
        ),
      );
    }
  }

  Future<void> _activateLeaseForRecord(_PathRecord record, NearbyAttempt attempt) async {
    final remoteStreamId = record.remoteStreamId;
    final remoteHost = record.remoteHost;
    final remotePort = record.remotePort;
    final localAddress = _primaryLocalAddressFor(record);
    final localAddresses = _localAddressesFor(record);
    final leaseId = await _bridge.activateLease(
      NearbyLeaseRequest(
        kind: record.path.wireName,
        attemptId: record.attemptId,
        pathEpoch: record.pathEpoch,
        localRole: _roleName(record.localRole),
        expectedFingerprint: attempt.peerFingerprint!,
        remoteHost: remoteStreamId == null ? remoteHost : null,
        remotePort: remoteStreamId == null ? remotePort : null,
        remoteStreamId: remoteStreamId,
        // F02: outbound TCP source port is always kernel-assigned (0); the
        // local v2 HTTPS server port is never placed here.
        localHost: remoteStreamId == null ? localAddress : null,
        localPort: remoteStreamId == null && localAddress != null ? 0 : null,
        localAddresses: localAddresses.isEmpty ? null : localAddresses,
        interfaceName: record.interfaceName,
        networkRef: remoteStreamId == null ? _positiveIntString(record.networkRef) : null,
      ),
    );
    if (_disposed || !identical(_pathRecords[record.pathHandle], record)) {
      await _releaseOrphanLease(leaseId);
      return;
    }
    record.leaseId = leaseId;
    if (remoteStreamId != null) {
      await _bridge.attachManagedStream(leaseId: leaseId, streamId: remoteStreamId);
      if (_disposed || !identical(_pathRecords[record.pathHandle], record)) {
        await _releaseOrphanLease(leaseId);
        record.leaseReleased = true;
        return;
      }
    }
    if (record.nativeClosed || record.closeRequested) {
      // Early close/closed-before-lease: release idempotently right away.
      final released = await _releaseLeaseForRecord(record);
      if (released && record.releaseRequested && record.nativeClosed) {
        await _finalizePathRelease(record);
      }
    }
  }

  Future<void> _releaseOrphanLease(String leaseId) async {
    try {
      await _bridge.beginClosingLease(leaseId);
    } catch (_) {}
    try {
      await _bridge.releaseLease(leaseId);
    } catch (_) {}
  }

  /// After a coordinator update, register leases that could not be built at
  /// native `linkReady` time (hotspot peers learn the endpoint from `Ready`),
  /// and register the receiver bind expectation once the sender endpoint is
  /// known.
  Future<void> _ensurePathLeases(NearbySnapshot snapshot) async {
    final attempt = snapshot.attempt;
    if (attempt == null) return;
    if (attempt.phase == NearbyPhase.failed || _cleanedAttemptIds.contains(attempt.attemptId)) return;
    for (final record in List<_PathRecord>.of(_pathRecords.values)) {
      if (record.releaseRequested || record.releasedReported || record.attemptId != attempt.attemptId || record.pathEpoch != attempt.pathEpoch) {
        continue;
      }
      if (!identical(_pathRecords[record.pathHandle], record)) continue;
      if (record.nativeClosed) {
        if (record.leaseId != null && !record.leaseReleased) {
          await _releaseLeaseForRecord(record);
        }
        continue;
      }
      if (record.failureReported) continue;
      if (!record.linkReadyReceived) continue;
      if (record.path != NearbyPath.appleP2p && record.remoteStreamId == null) {
        if (attempt.remoteHost != null && attempt.remoteHost!.isNotEmpty) {
          record.remoteHost = attempt.remoteHost;
        }
        if ((attempt.remotePort ?? 0) > 0) {
          record.remotePort = attempt.remotePort;
        }
      }
      if (record.path == NearbyPath.hotspot) {
        if (record.remoteStreamId == null && attempt.managedStreamId != null) {
          record.remoteStreamId = attempt.managedStreamId!.toString();
        }
      }
      if (record.leaseId == null &&
          attempt.peerFingerprint != null &&
          (record.remoteStreamId != null || (record.remoteHost != null && (record.remotePort ?? 0) > 0))) {
        try {
          await _activateLeaseForRecord(record, attempt);
        } catch (error) {
          record.leaseError = error.toString();
          _emitError('activateLease', error.toString());
          await _failPath(record, _failureFromError(error));
        }
      }
      if (!identical(_pathRecords[record.pathHandle], record)) continue;
      if (attempt.localRole == kRoleReceive &&
          record.bindExpectFailedReason == null &&
          record.leaseId != null &&
          !record.leaseReleased &&
          attempt.peerFingerprint != null &&
          (attempt.remotePort != null || attempt.managedStreamId != null || record.remoteStreamId != null)) {
        final key = '${attempt.attemptId}:${attempt.pathEpoch}';
        if (_bindExpectRegistered.add(key)) {
          final managed = record.remoteStreamId != null || attempt.managedStreamId != null;
          final expectedSenderPort = managed ? null : attempt.remotePort;
          final localAddr = _primaryLocalAddressFor(record);
          if (localAddr == null || localAddr.isEmpty) {
            record.bindExpectFailedReason = 'local_address_missing';
            await _onBindExpectFailure(record, NearbyFailure.bindFailed);
            continue;
          }
          try {
            await _bridge.bindExpect(
              attemptId: attempt.attemptId,
              pathEpoch: attempt.pathEpoch,
              peerFingerprint: attempt.peerFingerprint!,
              senderPort: expectedSenderPort,
              localAddr: localAddr,
            );
          } catch (error) {
            _bindExpectRegistered.remove(key);
            record.bindExpectFailedReason = error.toString();
            _emitError('bindExpect', error.toString());
            await _onBindExpectFailure(record, _failureFromError(error));
          }
        }
      }
    }
  }

  Future<void> _onBindExpectFailure(_PathRecord record, NearbyFailure failure) async {
    record.failureReported = true;
    await _applyEventInternal(
      BindFailedEvent(attemptId: record.attemptId, pathEpoch: record.pathEpoch, failure: NearbyFailure.bindFailed),
    );
  }

  Future<void> _executeBeginBind(BeginBindEffect effect) async {
    if (_closingAttemptIds.contains(effect.attemptId)) return;
    var leaseId = effect.leaseId;
    var record = _findRecordFor(effect.attemptId, effect.pathEpoch, pathHandle: effect.pathHandle);
    leaseId ??= record?.leaseId;
    if (leaseId == null) {
      await _ensurePathLeases(_latestSnapshot);
      record = _findRecordFor(effect.attemptId, effect.pathEpoch, pathHandle: effect.pathHandle);
      leaseId = record?.leaseId;
    }
    if (record != null && (record.bindExpectFailedReason != null || record.releaseRequested || record.nativeClosed)) {
      await _applyEventInternal(
        BindFailedEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch, failure: NearbyFailure.bindFailed),
      );
      return;
    }
    final ticket = effect.ticket;
    if (leaseId == null || leaseId.isEmpty || ticket == null || ticket.isEmpty) {
      await _applyEventInternal(
        BindFailedEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch, failure: NearbyFailure.bindFailed),
      );
      return;
    }
    final managed = record?.remoteStreamId != null || _latestSnapshot.attempt?.managedStreamId != null;
    final port = _requireServerPort();
    final senderPort = managed ? null : port;
    final reverseStreamId = managed ? int.tryParse(record?.remoteStreamId ?? _latestSnapshot.attempt?.managedStreamId?.toString() ?? '') : null;
    if (!managed && senderPort == null) {
      await _applyEventInternal(
        BindFailedEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch, failure: NearbyFailure.unsupported),
      );
      return;
    }
    final bind = _PendingBind(
      attemptId: effect.attemptId,
      pathEpoch: effect.pathEpoch,
      leaseId: leaseId,
      ticket: ticket,
      senderPort: senderPort,
      reverseStreamId: reverseStreamId,
    );
    _pendingBinds[effect.attemptId] = bind;
    try {
      final bindTask = _startPlatformTask<NearbyBindResult>(
        'bind:${effect.attemptId}',
        () => _bridge.directBind(
          leaseId: bind.leaseId,
          attemptId: effect.attemptId,
          pathEpoch: effect.pathEpoch,
          ticket: ticket,
          senderPort: senderPort,
          reverseStreamId: reverseStreamId,
        ),
      );
      final result = await bindTask.future;
      if (bindTask.cancelled || _cleanedAttemptIds.contains(effect.attemptId)) return;
      await _handleBindResult(bind, result, isQuery: false);
    } on _PlatformTaskCancelled {
      return;
    } catch (error) {
      final code = error is NearbyRustBridgeException ? error.code : error.toString();
      if (_looksLikeLostResponse(code)) {
        await _applyEventInternal(BindResultLostEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch));
      } else {
        await _applyEventInternal(
          BindFailedEvent(
            attemptId: effect.attemptId,
            pathEpoch: effect.pathEpoch,
            failure: NearbyFailure.bindFailed,
          ),
        );
      }
    }
  }

  Future<void> _executeQueryBindResult(QueryBindResultEffect effect) async {
    if (_closingAttemptIds.contains(effect.attemptId)) return;
    final bind = _pendingBinds[effect.attemptId];
    if (bind == null) {
      await _applyEventInternal(
        BindQueryFailedEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch, failure: NearbyFailure.bindFailed),
      );
      return;
    }
    try {
      final bindTask = _startPlatformTask<NearbyBindResult>(
        'bind:${effect.attemptId}',
        () => _bridge.directBind(
          leaseId: bind.leaseId,
          attemptId: bind.attemptId,
          pathEpoch: bind.pathEpoch,
          ticket: bind.ticket,
          senderPort: bind.senderPort,
          reverseStreamId: bind.reverseStreamId,
        ),
      );
      final result = await bindTask.future;
      if (bindTask.cancelled || _cleanedAttemptIds.contains(effect.attemptId)) return;
      await _handleBindResult(bind, result, isQuery: true);
    } on _PlatformTaskCancelled {
      return;
    } catch (error) {
      await _applyEventInternal(
        BindQueryFailedEvent(attemptId: effect.attemptId, pathEpoch: effect.pathEpoch, failure: NearbyFailure.bindFailed),
      );
    }
  }

  Future<void> _handleBindResult(_PendingBind bind, NearbyBindResult result, {required bool isQuery}) async {
    if (result.statusCode == 200) {
      try {
        await _bridge.markBound(bind.leaseId);
      } catch (error) {
        _emitError('markBound', error.toString());
        await _applyBindFailure(bind, NearbyFailure.bindFailed, isQuery: isQuery);
        return;
      }
      _clearAttemptSecrets(bind.attemptId);
      final attempt = _latestSnapshot.attempt;
      final remoteHost = attempt?.attemptId == bind.attemptId ? attempt?.remoteHost : null;
      final remotePort = attempt?.attemptId == bind.attemptId ? attempt?.remotePort : null;
      final reversePort = attempt?.attemptId == bind.attemptId ? attempt?.reversePort : null;
      final managedStreamId = attempt?.attemptId == bind.attemptId ? attempt?.managedStreamId : null;
      await _applyEventInternal(
        BindSucceededEvent(
          attemptId: bind.attemptId,
          pathEpoch: bind.pathEpoch,
          leaseId: bind.leaseId,
          remoteHost: remoteHost,
          remotePort: remotePort,
          reversePort: reversePort,
          managedStreamId: managedStreamId,
          expiresAtMs: null,
        ),
      );
      return;
    }
    final failure = (result.statusCode == 400 || result.statusCode == 413) ? NearbyFailure.protocolError : NearbyFailure.bindFailed;
    await _applyBindFailure(bind, failure, isQuery: isQuery);
  }

  Future<void> _applyBindFailure(_PendingBind bind, NearbyFailure failure, {required bool isQuery}) async {
    if (isQuery) {
      await _applyEventInternal(
        BindQueryFailedEvent(attemptId: bind.attemptId, pathEpoch: bind.pathEpoch, failure: failure),
      );
    } else {
      await _applyEventInternal(
        BindFailedEvent(attemptId: bind.attemptId, pathEpoch: bind.pathEpoch, failure: failure),
      );
    }
  }

  static bool _looksLikeLostResponse(String code) {
    final lower = code.toLowerCase();
    return lower.contains('timeout') ||
        lower.contains('connection') ||
        lower.contains('closed') ||
        lower.contains('eof') ||
        lower.contains('reset') ||
        lower.contains('unavailable') ||
        lower.contains('io_error');
  }

  // ---------------------------------------------------------------------------
  // Path release and cleanup (F13)
  // ---------------------------------------------------------------------------

  Future<void> _executeReleasePath(ReleasePathEffect effect) async {
    final handle = effect.pathHandle ?? '';
    _PathRecord? record;
    if (handle.isNotEmpty) {
      record = _pathRecords[handle];
    }
    if (record == null) {
      if (effect.leaseId != null && effect.leaseId!.isNotEmpty) {
        record = _pathRecords.values.cast<_PathRecord?>().firstWhere(
          (item) => item != null && item.leaseId == effect.leaseId && !item.releasedReported,
          orElse: () => null,
        );
      }
    }
    if (record == null) {
      for (final item in _pathRecords.values) {
        if (item.releasedReported) continue;
        if (effect.attemptId != null && item.attemptId != effect.attemptId) continue;
        if (effect.pathEpoch != null && item.pathEpoch != effect.pathEpoch) continue;
        record = item;
        break;
      }
    }
    if (record == null) {
      if (_releasedPathHandles.contains(handle)) {
        await _emitPathReleased(
          pathHandle: handle,
          attemptId: effect.attemptId,
          pathEpoch: effect.pathEpoch,
          leaseId: effect.leaseId,
        );
        return;
      }
      if ((effect.leaseId == null || effect.leaseId!.isEmpty)) {
        if (handle.isEmpty || effect.attemptId == null) {
          await _emitPathReleased(
            pathHandle: handle,
            attemptId: effect.attemptId,
            pathEpoch: effect.pathEpoch,
            leaseId: effect.leaseId,
          );
          return;
        }
        // Nothing tracked under this handle: no native path or lease exists to
        // confirm, so the release is already complete.
        await _emitPathReleased(
          pathHandle: handle,
          attemptId: effect.attemptId,
          pathEpoch: effect.pathEpoch,
          leaseId: effect.leaseId,
        );
        return;
      }
      // Lease-only release with no tracked record (e.g. after a reset race):
      // create a synthetic closed record so release errors are retried and the
      // coordinator only hears PathReleased after the native lease release.
      record =
          _PathRecord(
              pathHandle: handle.isEmpty ? 'lease:${effect.leaseId}' : handle,
              attemptId: effect.attemptId ?? '',
              pathEpoch: effect.pathEpoch ?? 0,
              path: NearbyPath.direct,
              localRole: kRoleSend,
              deadlineMs: 0,
            )
            ..leaseId = effect.leaseId
            ..nativeClosed = true
            ..neverOpened = true;
      _pathRecords[record.pathHandle] = record;
    }
    record.openTask?.cancel();
    record.openTask = null;
    _cancelPlatformTasksWithPrefix('open:${record.attemptId}:${record.pathHandle}:');
    if (record.releasedReported) {
      await _emitPathReleased(
        pathHandle: record.pathHandle,
        attemptId: record.attemptId,
        pathEpoch: record.pathEpoch,
        leaseId: record.leaseId,
        path: record.path,
      );
      return;
    }
    record.closeRequested = true;
    record.releaseReason ??= effect.reason;
    if (effect.leaseId != null && effect.leaseId!.isNotEmpty && record.leaseId == null) {
      record.leaseId = effect.leaseId;
    }
    if (record.leaseId != null && record.leaseId!.isNotEmpty) {
      if (!record.leaseClosing) {
        try {
          await _bridge.beginClosingLease(record.leaseId!);
          record.leaseClosing = true;
        } catch (error) {
          record.leaseError = error.toString();
          _emitError('beginClosingLease', error.toString());
        }
      }
    }
    if (record.nativeClosed) {
      final released = await _releaseLeaseForRecord(record);
      if (released) {
        await _finalizePathRelease(record);
      } else {
        await _maybeEndEntrance();
      }
      return;
    }
    await _attemptCloseNative(record);
    if (record.nativeClosed) {
      final released = await _releaseLeaseForRecord(record);
      if (released) {
        await _finalizePathRelease(record);
      } else {
        await _maybeEndEntrance();
      }
    }
    // Otherwise wait for native `pathClosed`; never report released early.
  }

  Future<void> _attemptCloseNative(_PathRecord record) async {
    if (record.closeInFlight || record.nativeClosed) return;
    record.closeInFlight = true;
    record.lastCloseAttemptAt = DateTime.now();
    final closeTask = _startPlatformTask<void>(
      'close:${record.attemptId}:${record.pathHandle}',
      () async {
        if (record.hotspotHost) {
          try {
            await _adapter.stopHotspot(pathHandle: record.pathHandle);
          } catch (error) {
            record.lastCloseError = error.toString();
            _emitError('stopHotspot', error.toString());
          }
        } else if (record.path == NearbyPath.hotspot) {
          try {
            await _adapter.leaveHotspot(pathHandle: record.pathHandle);
          } catch (error) {
            record.lastCloseError = error.toString();
            _emitError('leaveHotspot', error.toString());
          }
        }
        await _adapter.closePath(pathHandle: record.pathHandle);
      },
    );
    record.closeTask = closeTask;
    try {
      await closeTask.future;
      record.closedPathSent = true;
      record.lastCloseError = null;
    } on _PlatformTaskCancelled {
      record.lastCloseError = 'cancelled';
    } catch (error) {
      record.lastCloseError = error.toString();
      _emitError('closePath', error.toString());
      _schedulePathRetry();
    } finally {
      record.closeInFlight = false;
      if (identical(record.closeTask, closeTask)) record.closeTask = null;
    }
  }

  void _schedulePathRetry() {
    if (_disposed || _pathRetryTimer != null) return;
    _pathRetryTimer = Timer(const Duration(milliseconds: 300), () {
      _pathRetryTimer = null;
      unawaited(
        _enqueue(() async {
          if (_disposed) return;
          await _retryPendingPathWork();
          if (_hasRetryablePathWork()) _schedulePathRetry();
        }),
      );
    });
  }

  bool _hasRetryablePathWork() {
    for (final record in _pathRecords.values) {
      if (record.releasedReported) continue;
      if (record.releaseRequested && !record.nativeClosed && record.lastCloseError != null) return true;
      if (record.nativeClosed && record.leaseId != null && !record.leaseReleased && record.leaseError != null) return true;
    }
    if (_entranceEndRequested && _entranceEndAttempts < _maxEntranceEndAttempts) return true;
    return false;
  }

  Future<bool> _releaseLeaseForRecord(_PathRecord record) async {
    final leaseId = record.leaseId;
    if (leaseId == null || leaseId.isEmpty) {
      record.leaseReleased = true;
      return true;
    }
    if (record.leaseReleased) return true;
    record.lastLeaseAttemptAt = DateTime.now();
    try {
      if (!record.leaseClosing) {
        try {
          await _bridge.beginClosingLease(leaseId);
          record.leaseClosing = true;
        } catch (error) {
          record.leaseError = error.toString();
          _emitError('beginClosingLease', error.toString());
        }
      }
      await _bridge.releaseLease(leaseId);
      record.leaseReleased = true;
      record.leaseError = null;
      return true;
    } catch (error) {
      record.leaseError = error.toString();
      _emitError('releaseLease', error.toString());
      _schedulePathRetry();
      return false;
    }
  }

  Future<void> _onNativePathClosed(String pathHandle) async {
    final record = _pathRecords[pathHandle];
    if (record == null) {
      if (_releasedPathHandles.contains(pathHandle)) return;
      // Unknown handle closed by native: nothing tracked, ignore.
      return;
    }
    record.nativeClosed = true;
    if (record.leaseId != null && !record.leaseReleased) {
      await _releaseLeaseForRecord(record);
    }
    if (record.closeRequested) {
      if (record.leaseConfirmed) {
        await _finalizePathRelease(record);
      }
      return;
    }
    if (!record.failureReported && !record.releasedReported) {
      await _failPath(record, NearbyFailure.networkUnavailable);
    }
  }

  Future<void> _finalizePathRelease(_PathRecord record) async {
    if (record.releasedReported) return;
    if (!record.nativeClosed) return;
    if (!record.leaseConfirmed) return;
    record.releasedReported = true;
    final streamId = record.remoteStreamId;
    if (streamId != null && streamId.isNotEmpty) {
      try {
        await _bridge.closeManagedStream(streamId);
      } catch (_) {}
    }
    _pathRecords.remove(record.pathHandle);
    _releasedPathHandles.add(record.pathHandle);
    _pruneSet(_releasedPathHandles, 1024);
    await _emitPathReleased(
      pathHandle: record.pathHandle,
      attemptId: record.attemptId,
      pathEpoch: record.pathEpoch,
      leaseId: record.leaseId,
      path: record.path,
    );
    await _maybeEndEntrance();
  }

  Future<void> _emitPathReleased({
    required String pathHandle,
    String? attemptId,
    int? pathEpoch,
    String? leaseId,
    NearbyPath? path,
  }) async {
    await _applyEventInternal(
      PathReleasedEvent(pathHandle: pathHandle, attemptId: attemptId, pathEpoch: pathEpoch, leaseId: leaseId, path: path),
    );
  }

  Future<void> _retryPendingPathWork() async {
    for (final record in List<_PathRecord>.of(_pathRecords.values)) {
      if (record.releasedReported) continue;
      if (record.releaseRequested && !record.nativeClosed && !record.closeInFlight && record.lastCloseError != null) {
        final last = record.lastCloseAttemptAt;
        if (last == null || DateTime.now().difference(last) >= const Duration(milliseconds: 250)) {
          await _attemptCloseNative(record);
        }
      }
      if (record.nativeClosed) {
        if (record.leaseId != null && !record.leaseReleased) {
          final last = record.lastLeaseAttemptAt;
          if (record.leaseError == null || last == null || DateTime.now().difference(last) >= const Duration(milliseconds: 250)) {
            await _releaseLeaseForRecord(record);
          }
        }
        if (record.releaseRequested && record.leaseConfirmed) {
          await _finalizePathRelease(record);
        }
      }
    }
    if (_entranceEndRequested) await _maybeEndEntrance();
  }

  Future<void> _failPath(_PathRecord record, NearbyFailure failure) async {
    if (record.failureReported || record.releasedReported) return;
    record.failureReported = true;
    await _emitLinkFailure(
      attemptId: record.attemptId,
      pathEpoch: record.pathEpoch,
      pathHandle: record.pathHandle,
      path: record.path,
      failure: failure,
    );
  }

  Future<void> _emitLinkFailure({
    required String? attemptId,
    required int? pathEpoch,
    required String? pathHandle,
    required NearbyPath? path,
    required NearbyFailure failure,
  }) async {
    final key = '${attemptId ?? ''}:${pathEpoch ?? -1}:${pathHandle ?? ''}';
    if (!_reportedLinkFailures.add(key)) return;
    _pruneSet(_reportedLinkFailures, 1024);
    await _applyEventInternal(
      LinkFailedEvent(
        attemptId: attemptId,
        pathHandle: pathHandle,
        path: path,
        pathEpoch: pathEpoch,
        failure: failure,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static void _pruneSet(LinkedHashSet<String> set, int max) {
    while (set.length > max) {
      set.remove(set.first);
    }
  }

  static String? _ipFromHost(String? raw) {
    var value = raw?.trim();
    if (value == null || value.isEmpty) return null;
    if (value.startsWith('[')) {
      final close = value.indexOf(']');
      if (close > 0) value = value.substring(1, close);
    } else {
      final firstColon = value.indexOf(':');
      final lastColon = value.lastIndexOf(':');
      if (firstColon == lastColon && lastColon > 0 && int.tryParse(value.substring(lastColon + 1)) != null) {
        value = value.substring(0, lastColon);
      }
    }
    final percent = value.indexOf('%');
    if (percent >= 0) value = value.substring(0, percent);
    value = value.trim();
    return value.isEmpty ? null : value;
  }

  NearbyAttempt? _attemptById(String attemptId) {
    final attempt = _latestSnapshot.attempt;
    if (attempt != null && attempt.attemptId == attemptId) return attempt;
    return null;
  }

  static String _roleName(int localRole) => localRole == kRoleReceive ? 'receiver' : 'sender';

  static String _linkParamsKey(String attemptId, int pathEpoch) => '$attemptId:$pathEpoch';

  /// Stable per-attempt operation id echoed by native hotspot events. It is
  /// unique for each path handle so retries and the alternate host role never
  /// share native ownership state.
  static String _hotspotOperationId(_PathRecord record) =>
      'hs-${record.attemptId}-${record.pathEpoch}-${record.pathHandle.hashCode.toRadixString(16)}';

  static int? _intValue(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  static String? _positiveIntString(String? value) {
    if (value == null) return null;
    final parsed = int.tryParse(value.trim());
    if (parsed == null || parsed <= 0) return null;
    return value.trim();
  }

  NearbyFailure _failureFromError(Object error) {
    if (error is NearbyNativeException) return error.failure;
    if (error is NearbyRustBridgeException) {
      final parsed = NearbyFailure.tryParse(error.code);
      if (parsed != null) return parsed;
      return _failureFromReason(error.code);
    }
    return NearbyFailure.linkFailed;
  }

  static NearbyFailure _failureFromReason(String? reason) {
    final parsed = NearbyFailure.tryParse(reason);
    if (parsed != null) return parsed;
    final lower = (reason ?? '').toLowerCase();
    if (lower.contains('fingerprint')) return NearbyFailure.identityMismatch;
    if (lower.contains('timeout')) return NearbyFailure.timeout;
    if (lower.contains('backpressure') || lower.contains('overflow')) return NearbyFailure.linkFailed;
    if (lower.contains('protocol') || lower.contains('conflict') || lower.contains('invalid')) return NearbyFailure.protocolError;
    if (lower.contains('permission')) return NearbyFailure.permissionDenied;
    if (lower.contains('busy')) return NearbyFailure.busy;
    if (lower.contains('cancel')) return NearbyFailure.cancelled;
    if (lower.contains('unsupported')) return NearbyFailure.unsupported;
    if (lower.contains('aware_closed')) return NearbyFailure.linkFailed;
    return NearbyFailure.networkUnavailable;
  }

  void _emit(NearbyRuntimeEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _emitError(String code, String? message) {
    _logger.fine('Nearby runtime error [$code]');
    _emit(NearbyRuntimeErrorEvent(code: code, message: message));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelProgressTimer();
    _pathRetryTimer?.cancel();
    _pathRetryTimer = null;
    _cancelAllPlatformTasks();
    await _hostSubscription?.cancel();
    await _nativeSubscription?.cancel();
    await _rustSubscription?.cancel();
    _hostSubscription = null;
    _nativeSubscription = null;
    _rustSubscription = null;
    for (final session in List<_ControlSession>.of(_controlsById.values)) {
      await _closeSessionResources(session, clearSecrets: false);
    }
    _controlsById.clear();
    _controlsByTransport.clear();
    _controlsByAttempt.clear();
    _pendingControls.clear();
    _ioEarlyControlChunks.clear();
    _ioControlByTransport.clear();
    for (final record in List<_PathRecord>.of(_pathRecords.values)) {
      await _closeRecordBestEffort(record);
    }
    await _flushControlIo(deadline: DateTime.now().add(_terminalWriteTimeout));
    _pathRecords.clear();
    _pendingBinds.clear();
    _linkParams.clear();
    try {
      await _adapter.dispose();
    } catch (_) {}
    try {
      await _discovery.dispose();
    } catch (_) {}
    await _events.close();
  }
}
