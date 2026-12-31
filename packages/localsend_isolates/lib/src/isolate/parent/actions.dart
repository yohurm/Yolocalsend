import 'dart:async';

import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/discovery_event.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/rust/api/server.dart' show WebParams;
import 'package:localsend_isolates/src/isolate/child/discovery_isolate.dart';
import 'package:localsend_isolates/src/isolate/child/server_isolate.dart';
import 'package:localsend_isolates/src/isolate/child/upload_isolate.dart';
import 'package:localsend_isolates/src/isolate/dto/send_to_isolate_data.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/isolate/parent/parent_isolate_provider.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:typed_isolates/id.dart';
import 'package:typed_isolates/typed_isolates.dart';

/// Starts the discovery and returns the stream of its events.
///
/// A [DiscoveryDeviceEvent] carries a confirmed device whose state changed:
/// answered announcements, scan results, devices fed in via
/// [IsolateDiscoveryObserveInboundAction] and outcomes reported via
/// [IsolateDiscoveryReportOutboundAction] all arrive on this one stream.
/// A [DiscoveryUnreachableEvent] carries a device that was only heard
/// announcing itself and did not answer: it is not a transfer target.
///
/// The stream never completes; it survives [IsolateDiscoveryRestartAction]s.
class IsolateDiscoveryListenAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, Stream<DiscoveryEvent>> {
  @override
  (ParentIsolateState, Stream<DiscoveryEvent>) reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    return (
      state,
      connection
          .sendWrappedTaskAndListenStream(
            task: DiscoveryListenTask(),
          )
          .toEventStream(),
    );
  }
}

/// Scans the subnet of one network interface over HTTP,
/// for networks that do not carry multicast.
/// The returned stream completes (without events) when the scan is finished;
/// the found devices arrive on the [IsolateDiscoveryListenAction] stream.
class IsolateDiscoverySubnetScanAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, Stream<void>> {
  final String networkInterface;
  final int port;
  final bool https;

  IsolateDiscoverySubnetScanAction({
    required this.networkInterface,
    required this.port,
    required this.https,
  });

  @override
  (ParentIsolateState, Stream<void>) reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    return (
      state,
      connection.sendWrappedTaskAndListenStream(
        task: DiscoverySubnetScanTask(
          networkInterface: networkInterface,
          port: port,
          https: https,
        ),
      ),
    );
  }
}

/// Discovers devices in stages, cheapest first: announcement and favorite
/// probes right away, a subnet scan only when nothing was confirmed within
/// the grace period.
/// The returned stream completes (without events) when every stage has
/// finished; the found devices arrive on the [IsolateDiscoveryListenAction]
/// stream.
class IsolateDiscoveryStagedScanAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, Stream<void>> {
  final List<(String, int)> favorites;
  final List<String> networkInterfaces;
  final int port;
  final bool https;
  final Duration grace;

  IsolateDiscoveryStagedScanAction({
    required this.favorites,
    required this.networkInterfaces,
    required this.port,
    required this.https,
    required this.grace,
  });

  @override
  (ParentIsolateState, Stream<void>) reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    return (
      state,
      connection.sendWrappedTaskAndListenStream(
        task: DiscoveryStagedScanTask(
          favorites: favorites,
          networkInterfaces: networkInterfaces,
          port: port,
          https: https,
          grace: grace,
        ),
      ),
    );
  }
}

/// Fetches the retained observations of a stored device, oldest first,
/// including a device that was only heard announcing itself.
/// The logs are empty when the fingerprint is unknown or the discovery is
/// not running.
class IsolateDiscoveryDeviceLogsAction extends AsyncReduxActionWithResult<IsolateController, ParentIsolateState, List<DeviceLog>> {
  final String fingerprint;

  IsolateDiscoveryDeviceLogsAction({
    required this.fingerprint,
  });

  @override
  Future<(ParentIsolateState, List<DeviceLog>)> reduce() async {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    final result = await connection
        .sendWrappedTaskAndListenStream(
          task: DiscoveryDeviceLogsTask(fingerprint: fingerprint),
        )
        .first;

    return (state, (result as DiscoveryDeviceLogsResult).logs);
  }
}

/// Sends an announcement which makes every other LocalSend device on the
/// network register with this device's HTTP server.
class IsolateDiscoveryAnnouncementAction extends ReduxAction<IsolateController, ParentIsolateState> {
  @override
  ParentIsolateState reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: DiscoveryAnnouncementTask(),
        ),
      ),
    );

    return state;
  }
}

/// Restarts the discovery, e.g. after the port or the network settings changed.
class IsolateDiscoveryRestartAction extends ReduxAction<IsolateController, ParentIsolateState> {
  @override
  ParentIsolateState reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: DiscoveryRestartTask(),
        ),
      ),
    );

    return state;
  }
}

/// Feeds a device that reached this device's HTTP server into the discovery
/// store, e.g. one that registered. Only the inbound direction of its address
/// is confirmed: whether the device can be dialed back there is then tested
/// by the discovery in the background.
/// The device comes back on the [IsolateDiscoveryListenAction] stream, and
/// again with the outcome of that test.
class IsolateDiscoveryObserveInboundAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final Device device;

  IsolateDiscoveryObserveInboundAction({
    required this.device,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: DiscoveryObserveInboundTask(
            device: device,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Records the outcome of a request the application itself sent to the
/// stored device with the given [fingerprint] over [channel], e.g. a
/// transfer: without an [error] the device was reached, with one (the
/// reason, for display) it could not be reached at all.
/// The device comes back on the [IsolateDiscoveryListenAction] stream;
/// nothing happens when no stored device has the fingerprint.
///
/// Only report failures to reach the device, not requests that the device
/// answered with an error.
class IsolateDiscoveryReportOutboundAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final String fingerprint;
  final HttpChannel channel;
  final String? error;

  IsolateDiscoveryReportOutboundAction({
    required this.fingerprint,
    required this.channel,
    this.error,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.discovery;
    if (connection == null) {
      throw StateError('discovery is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: DiscoveryReportOutboundTask(
            fingerprint: fingerprint,
            channel: channel,
            error: error,
          ),
        ),
      ),
    );

    return state;
  }
}

class IsolateHttpUploadActionResult {
  final int taskId;
  final Stream<HttpUploadEvent> events;

  IsolateHttpUploadActionResult({
    required this.taskId,
    required this.events,
  });
}

class IsolateHttpUploadFilesAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, IsolateHttpUploadActionResult> {
  final String? remoteSessionId;
  final List<HttpUploadFile> files;
  final Device device;
  final NearbyUploadTarget? nearbyTarget;

  IsolateHttpUploadFilesAction({
    required this.remoteSessionId,
    required this.files,
    required this.device,
    this.nearbyTarget,
  });

  @override
  (ParentIsolateState, IsolateHttpUploadActionResult) reduce() {
    final connection = state.httpUpload;
    if (connection == null) {
      throw StateError('httpUpload is not initialized');
    }
    final taskId = IdProvider.instance.getNextId();
    final events = connection.sendWrappedTaskAndListenStream(
      task: HttpUploadFilesTask(
        remoteSessionId: remoteSessionId,
        files: files,
        device: device,
        nearbyTarget: nearbyTarget,
      ),
      taskId: taskId,
    );

    return (
      state,
      IsolateHttpUploadActionResult(
        taskId: taskId,
        events: events,
      ),
    );
  }
}

class IsolateHttpUploadCancelAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final int taskId;

  IsolateHttpUploadCancelAction({
    required this.taskId,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpUpload;
    if (connection == null) {
      throw StateError('httpUpload is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpUploadCancelTask(
            taskId: taskId,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Starts the HTTP server and returns the stream of server events.
/// The stream ends when the server is stopped via [IsolateHttpServerStopAction].
class IsolateHttpServerStartAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, Stream<HttpServerEvent>> {
  final String? pin;

  /// Whether the SHA-256 checksums that senders provide for their files are
  /// verified after receiving.
  final bool verifyChecksums;

  /// Configures the pages served to browsers: the download page (web download),
  /// the upload page, or the 403 page when web share is disabled.
  final WebParams web;

  /// Enables the internal `show` endpoint, guarded by this token, that lets another
  /// application instance request this one to show itself. `null` disables it.
  final String? showToken;

  IsolateHttpServerStartAction({
    required this.pin,
    required this.verifyChecksums,
    required this.web,
    required this.showToken,
  });

  @override
  (ParentIsolateState, Stream<HttpServerEvent>) reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }
    final securityContext = state.syncState.securityContext;
    final taskId = IdProvider.instance.getNextId();
    final wrappedTask = IsolateTask<HttpServerStartTask>(
      id: taskId,
      data: HttpServerStartTask(
        pin: pin,
        verifyChecksums: verifyChecksums,
        web: web,
        showToken: showToken,
      ),
    );
    final stream = connection.convertResponseToStream(taskId: taskId);
    // nearbyConfigure must complete before the Rust server starts.
    unawaited(
      Future<void>.microtask(() async {
        try {
          await notifier.ensureNearbyConfiguredBeforeServerStart(securityContext);
        } catch (_) {
          // Nearby remains unavailable; the LAN server must still start.
        }
        connection.sendToIsolate(
          SendToIsolateData(
            syncState: null,
            data: wrappedTask,
          ),
        );
      }),
    );
    return (state, stream);
  }
}

/// Stops the HTTP server.
/// Completes once the server has released the port, so the port can be bound again.
class IsolateHttpServerStopAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  @override
  Future<ParentIsolateState> reduce() async {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    await connection
        .sendWrappedTaskAndListenStream(
          task: HttpServerStopTask(),
        )
        .drain<void>();
    await notifier.onNearbyServerStopped();

    return state;
  }
}

/// Answers a pending [HttpServerPrepareUploadEvent].
///
/// When accepted, the server isolate receives all files on its own and
/// reports [HttpServerFileUploadEvent], [HttpServerFileUploadProgressEvent]
/// and [HttpServerFileUploadResultEvent] on the server event stream.
class IsolateHttpServerPrepareUploadDecisionAction extends ReduxAction<IsolateController, ParentIsolateState> {
  /// The receive configuration including the accepted file IDs.
  /// `null` declines the request.
  final HttpServerReceiveConfig? config;

  IsolateHttpServerPrepareUploadDecisionAction({
    required this.config,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpServerPrepareUploadDecisionTask(
            config: config,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Cancels the active upload session of the HTTP server, e.g. because the
/// user aborted the transfer on the receiving side.
/// No [HttpServerSessionEndEvent] is emitted.
class IsolateHttpServerCancelSessionAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final String sessionId;

  IsolateHttpServerCancelSessionAction({
    required this.sessionId,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpServerCancelSessionTask(
            sessionId: sessionId,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Answers a pending [HttpServerWebPrepareDownloadEvent].
class IsolateHttpServerPrepareDownloadDecisionAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final String sessionId;

  /// `true` accepts the download request, `false` declines it.
  final bool accept;

  IsolateHttpServerPrepareDownloadDecisionAction({
    required this.sessionId,
    required this.accept,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpServerPrepareDownloadDecisionTask(
            sessionId: sessionId,
            accept: accept,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Answers a pending [HttpServerWebFileDownloadEvent] with the source the file
/// content should be read from (either a [path] or a readable [fileDescriptor]).
class IsolateHttpServerFileDownloadTargetAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final String sessionId;
  final String fileId;
  final String? path;
  final int? fileDescriptor;

  IsolateHttpServerFileDownloadTargetAction({
    required this.sessionId,
    required this.fileId,
    required this.path,
    required this.fileDescriptor,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpServerFileDownloadTargetTask(
            sessionId: sessionId,
            fileId: fileId,
            path: path,
            fileDescriptor: fileDescriptor,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Fails a pending [HttpServerWebFileDownloadEvent], e.g. because no source
/// for the file content could be resolved. The web client receives an error
/// response for this file.
/// Does nothing if the download was already answered with a
/// [IsolateHttpServerFileDownloadTargetAction].
class IsolateHttpServerFailFileDownloadAction extends ReduxAction<IsolateController, ParentIsolateState> {
  final String sessionId;
  final String fileId;

  IsolateHttpServerFailFileDownloadAction({
    required this.sessionId,
    required this.fileId,
  });

  @override
  ParentIsolateState reduce() {
    final connection = state.httpServer;
    if (connection == null) {
      throw StateError('httpServer is not initialized');
    }

    connection.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask(
          data: HttpServerFailFileDownloadTask(
            sessionId: sessionId,
            fileId: fileId,
          ),
        ),
      ),
    );

    return state;
  }
}

/// Starts the parent-side nearby runtime (if needed) and returns its event
/// stream: [NearbySnapshotEvent] for coordinator snapshots plus one-shot events
/// such as [NearbySessionTargetReadyEvent] and trust/cancellation requests.
class IsolateNearbyListenAction extends ReduxActionWithResult<IsolateController, ParentIsolateState, Stream<NearbyRuntimeEvent>> {
  @override
  (ParentIsolateState, Stream<NearbyRuntimeEvent>) reduce() {
    final runtime = notifier.nearbyRuntime;
    unawaited(
      runtime.start().catchError((Object _) {
        // Runtime errors are also surfaced through the event stream.
      }),
    );
    return (state, _nearbyRuntimeStream(runtime));
  }
}

/// Opens a fresh nearby foreground scan window (default 15 s).
class IsolateNearbyStartSearchAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final int? durationMs;

  IsolateNearbyStartSearchAction({this.durationMs});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.startSearch(durationMs: durationMs);
    return state;
  }
}

class IsolateNearbyStopSearchAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.stopSearch();
    return state;
  }
}

/// Enables/disables receive visibility. Passing `true` with [durationMs]
/// re-opens or extends the window (default 120 s).
class IsolateNearbySetAdvertisingAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final bool enabled;
  final int? durationMs;

  IsolateNearbySetAdvertisingAction({required this.enabled, this.durationMs});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.setAdvertising(enabled: enabled, durationMs: durationMs);
    return state;
  }
}

class IsolateNearbyForegroundAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final bool foreground;

  IsolateNearbyForegroundAction({required this.foreground});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.setForeground(foreground: foreground);
    return state;
  }
}

class IsolateNearbySelectCandidateAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String candidateId;

  IsolateNearbySelectCandidateAction({required this.candidateId});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.selectCandidate(candidateId);
    return state;
  }
}

class IsolateNearbyCancelAttemptAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String? attemptId;

  IsolateNearbyCancelAttemptAction({this.attemptId});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.cancelAttempt(attemptId);
    return state;
  }
}

/// Applies the user's certificate verification result (`accepted=true` for
/// Confirm, `false` for Reject). When accepted with [remember], the coordinator
/// also emits [NearbyRememberPeerEvent] for T1 to persist.
class IsolateNearbyVerificationAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String attemptId;
  final bool accepted;
  final bool remember;

  IsolateNearbyVerificationAction({
    required this.attemptId,
    required this.accepted,
    this.remember = false,
  });

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.verificationResult(
      attemptId: attemptId,
      accepted: accepted,
      remember: remember,
    );
    return state;
  }
}

class IsolateNearbyIncomingAttemptAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String attemptId;
  final String rid;
  final int remoteRoles;
  final int remoteCapabilities;
  final String? controlTransportId;

  IsolateNearbyIncomingAttemptAction({
    required this.attemptId,
    required this.rid,
    required this.remoteRoles,
    required this.remoteCapabilities,
    this.controlTransportId,
  });

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyIncomingAttempt(
      attemptId: attemptId,
      rid: rid,
      remoteRoles: remoteRoles,
      remoteCapabilities: remoteCapabilities,
      controlTransportId: controlTransportId,
    );
    return state;
  }
}

/// Lets the app forward a platform event explicitly (the runtime normally
/// consumes events directly from the native adapter's EventChannel).
class IsolateNearbyNativeEventAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final NearbyNativeEvent event;

  IsolateNearbyNativeEventAction({required this.event});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.injectNativeEvent(event);
    return state;
  }
}

/// Lets tests or an alternate Rust event source inject a typed engine event.
class IsolateNearbyRustEventAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final NearbyRustEvent event;

  IsolateNearbyRustEventAction({required this.event});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.injectRustEvent(event);
    return state;
  }
}

/// Updates the trust snapshot used by the coordinator for automatic
/// verification. T1 owns persistence and supplies remembered fingerprints here.
class IsolateNearbyTrustUpdateAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final Set<String> rememberedFingerprints;
  final Map<String, String> rememberedFingerprintByCandidate;

  IsolateNearbyTrustUpdateAction({
    required this.rememberedFingerprints,
    this.rememberedFingerprintByCandidate = const <String, String>{},
  });

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyTrustUpdate(
      rememberedFingerprints: rememberedFingerprints,
      rememberedFingerprintByCandidate: rememberedFingerprintByCandidate,
    );
    return state;
  }
}

class IsolateNearbyTrustRevokedAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String fingerprint;

  IsolateNearbyTrustRevokedAction({required this.fingerprint});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyTrustRevoked(fingerprint);
    return state;
  }
}

/// T1 calls this immediately before sending `prepare-upload`; it locks the
/// chosen path in the coordinator.
class IsolateNearbyPrepareStartedAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String? attemptId;

  IsolateNearbyPrepareStartedAction({this.attemptId});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyPrepareStarted(attemptId);
    return state;
  }
}

/// T1 calls this after a nearby transfer (or the receive session) is finished;
/// releases the path lease and closes the control connection.
class IsolateNearbySessionCompletedAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String? attemptId;

  IsolateNearbySessionCompletedAction({this.attemptId});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applySessionCompleted(attemptId);
    return state;
  }
}

/// Feeds a LAN reachability result for a candidate (for example after T1's
/// fixed-fingerprint HTTPS `/api/localsend/v2/info` probe).
class IsolateNearbyLanReachabilityAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String candidateId;
  final bool reachable;

  IsolateNearbyLanReachabilityAction({required this.candidateId, required this.reachable});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyLanReachability(candidateId: candidateId, reachable: reachable);
    return state;
  }
}

/// Evaluates coordinator deadlines immediately (normally host timer driven).
class IsolateNearbyTickAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.applyTick();
    return state;
  }
}

/// Refreshes native capabilities/permissions and returns the resulting status.
class IsolateNearbyRefreshCapabilitiesAction
    extends AsyncReduxActionWithResult<IsolateController, ParentIsolateState, NearbyPlatformCapabilitiesEvent> {
  final List<String>? requestPermissions;
  final List<String>? requestCapabilities;

  IsolateNearbyRefreshCapabilitiesAction({this.requestPermissions, this.requestCapabilities});

  @override
  Future<(ParentIsolateState, NearbyPlatformCapabilitiesEvent)> reduce() async {
    final result = await notifier.nearbyRuntime.refreshPlatformCapabilities(
      requestCapabilities: requestPermissions ?? requestCapabilities,
    );
    return (state, result);
  }
}

/// F16: reports the real HTTP server health for nearby direct transfers.
/// T1 dispatches this on server start success, stop, restart and certificate
/// change. Only `healthy && tls && v2Enabled && port > 0` with a certificate
/// hash matching the security context enables nearby direct paths.
class IsolateNearbyServerHealthAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final bool healthy;
  final bool tls;
  final int? port;
  final String? certificateHash;
  final bool v2Enabled;

  IsolateNearbyServerHealthAction({
    required this.healthy,
    required this.tls,
    this.port,
    this.certificateHash,
    this.v2Enabled = true,
  });

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.updateNearbyServerHealth(
      healthy: healthy,
      tls: tls,
      port: port,
      certificateHash: certificateHash,
      v2Enabled: v2Enabled,
    );
    return state;
  }
}

/// Sends a v2 cancel for a send session inside its original nearby lease
/// (`nearbyDirectCancelSession`). T1 invokes this on
/// [NearbyCancelTransferEvent] / reverse-cancel handling.
class IsolateNearbyDirectViaCancelAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  final String leaseId;
  final String sessionId;

  IsolateNearbyDirectViaCancelAction({required this.leaseId, required this.sessionId});

  @override
  Future<ParentIsolateState> reduce() async {
    await notifier.nearbyRuntime.cancelDirectSession(leaseId: leaseId, sessionId: sessionId);
    return state;
  }
}

extension _DiscoveryStreamExt on Stream<DiscoveryResult> {
  /// Unwraps the [DiscoveryEventResult]s of the listen stream.
  Stream<DiscoveryEvent> toEventStream() {
    return map((result) => (result as DiscoveryEventResult).event);
  }
}

/// Adds a current-snapshot replay to [runtime]'s broadcast stream so a
/// subscriber that attaches after the runtime already started still receives
/// the latest coordinator state.
Stream<NearbyRuntimeEvent> _nearbyRuntimeStream(NearbyRuntime runtime) {
  final controller = StreamController<NearbyRuntimeEvent>();
  StreamSubscription<NearbyRuntimeEvent>? subscription;
  var emittedInitial = false;
  void emitInitial() {
    if (emittedInitial || controller.isClosed) return;
    emittedInitial = true;
    controller.add(NearbySnapshotEvent(runtime.latestSnapshot));
  }

  subscription = runtime.events.listen(
    (event) {
      emitInitial();
      if (!controller.isClosed) controller.add(event);
    },
    onError: controller.addError,
    onDone: () {
      if (!controller.isClosed) unawaited(controller.close());
    },
  );
  controller.onCancel = () {
    return subscription?.cancel();
  };
  scheduleMicrotask(emitInitial);
  return controller.stream;
}

/// Adds the [SendToIsolateData] envelope on top of the generic
/// [IsolateTaskConnector.sendTaskAndListenStream] from `typed_isolates`.
extension _WrappedTaskConnector<R, T> on IsolateConnector<IsolateTaskStreamResult<R>, SendToIsolateData<IsolateTask<T>>> {
  /// Sends a [task] wrapped in a [SendToIsolateData] envelope and transforms
  /// the responded [IsolateTaskStreamResult]s into a plain [Stream].
  Stream<R> sendWrappedTaskAndListenStream({
    required T task,
    int? taskId,
  }) {
    final wrappedTask = IsolateTask(
      id: taskId,
      data: task,
    );

    // ignore: discarded_futures
    Future.microtask(() {
      sendToIsolate(
        SendToIsolateData(
          syncState: null,
          data: wrappedTask,
        ),
      );
    });

    return convertResponseToStream(taskId: wrappedTask.id);
  }
}
