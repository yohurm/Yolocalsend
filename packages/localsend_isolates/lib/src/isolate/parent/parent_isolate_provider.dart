import 'dart:async';

import 'package:dart_mappable/dart_mappable.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/src/isolate/child/discovery_isolate.dart';
import 'package:localsend_isolates/src/isolate/child/main.dart';
import 'package:localsend_isolates/src/isolate/child/server_isolate.dart';
import 'package:localsend_isolates/src/isolate/child/sync_provider.dart';
import 'package:localsend_isolates/src/isolate/child/upload_isolate.dart';
import 'package:localsend_isolates/src/isolate/dto/send_to_isolate_data.dart';
import 'package:localsend_isolates/src/isolate/nearby_discovery_port.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/util/nearby_native_channel_adapter.dart';
import 'package:localsend_isolates/util/nearby_rust_bridge.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:typed_isolates/id.dart';
import 'package:typed_isolates/typed_isolates.dart';

part 'parent_isolate_provider.mapper.dart';

/// Holds the state of the parent isolate that is visible in the main Flutter isolate.
/// The [ParentIsolateState.syncState] is synchronized with all child isolates.
/// Additionally, holds the objects to communicate with the child isolates.
@MappableClass()
class ParentIsolateState with ParentIsolateStateMappable {
  final SyncState syncState;
  final IsolateConnector<IsolateTaskStreamResult<DiscoveryResult>, SendToIsolateData<IsolateTask<DiscoveryTask>>>? discovery;
  final IsolateConnector<IsolateTaskStreamResult<HttpUploadEvent>, SendToIsolateData<IsolateTask<BaseHttpUploadTask>>>? httpUpload;
  final IsolateConnector<IsolateTaskStreamResult<HttpServerEvent>, SendToIsolateData<IsolateTask<BaseHttpServerTask>>>? httpServer;

  ParentIsolateState({
    required this.syncState,
    required this.discovery,
    required this.httpUpload,
    required this.httpServer,
  });

  static ParentIsolateState initial(SyncState syncState) => ParentIsolateState(
    syncState: syncState,
    discovery: null,
    httpUpload: null,
    httpServer: null,
  );

  @override
  String toString() {
    return 'ParentIsolateState(syncState: $syncState)';
  }
}

final parentIsolateProvider = ReduxProvider<IsolateController, ParentIsolateState>((ref) {
  throw 'Not initialized';
});

class IsolateController extends ReduxNotifier<ParentIsolateState> {
  final ParentIsolateState initialState;
  NearbyRuntime? _nearbyRuntime;
  bool _nearbyServerHealthy = false;
  bool _nearbyServerTls = false;
  int? _nearbyServerPort;
  String? _nearbyServerCertificateHash;
  bool _nearbyServerV2Enabled = true;

  IsolateController({
    required this.initialState,
  });

  @override
  ParentIsolateState init() => initialState;

  /// Lazily creates the main-isolate nearby runtime. Requires the discovery
  /// isolate connector to be initialized by [IsolateSetupAction].
  NearbyRuntime get nearbyRuntime {
    final existing = _nearbyRuntime;
    if (existing != null) return existing;
    final discovery = state.discovery;
    if (discovery == null) {
      throw StateError('discovery is not initialized');
    }
    final runtime = NearbyRuntime(
      adapter: MethodChannelNearbyAdapter(),
      bridge: const RustNearbyBridge(),
      discovery: IsolateNearbyDiscoveryPort(discovery),
      localPort: () => state.syncState.port,
      securityContext: () => state.syncState.securityContext,
      forwardUploadEvent: _forwardUploadEngineEvent,
      serverHealthy: _nearbyServerHealthy,
      serverTls: _nearbyServerTls,
      serverPort: _nearbyServerPort,
      serverCertificateHash: _nearbyServerCertificateHash,
      serverV2Enabled: _nearbyServerV2Enabled,
    );
    _nearbyRuntime = runtime;
    return runtime;
  }

  NearbyRuntime? get maybeNearbyRuntime => _nearbyRuntime;

  Future<void> _forwardUploadEngineEvent(NearbyUploadEngineEvent event) async {
    final upload = state.httpUpload;
    if (upload == null) return;
    upload.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask<BaseHttpUploadTask>(
          id: IdProvider.instance.getNextId(),
          data: HttpUploadNearbyEngineEventTask(event: event),
        ),
      ),
    );
  }

  /// Must complete before the HTTP server start task is sent so the Rust
  /// nearby engine always has the certificate/key configured first.
  Future<void> ensureNearbyConfiguredBeforeServerStart(StoredSecurityContext context) async {
    final runtime = nearbyRuntime;
    await runtime.ensureRustConfigured(context);
  }

  void onNearbySecurityContextChanged(StoredSecurityContext context) {
    final runtime = _nearbyRuntime;
    if (runtime == null) return;
    unawaited(runtime.onSecurityContextChanged(context));
  }

  Future<void> onNearbyServerStopped() async {
    _nearbyServerHealthy = false;
    final runtime = _nearbyRuntime;
    if (runtime == null) return;
    await runtime.onServerStopped();
  }

  void onNearbyServerConfigurationChanged() {
    _nearbyServerHealthy = false;
    final runtime = _nearbyRuntime;
    if (runtime == null) return;
    unawaited(runtime.onServerConfigurationChanged());
  }

  /// F16: T1 reports real HTTP server health (started/stopped/restarted or
  /// certificate changed). Nearby direct paths are only usable while the
  /// mTLS v2 server is healthy on the reported port with the matching cert.
  Future<void> updateNearbyServerHealth({
    required bool healthy,
    required bool tls,
    int? port,
    String? certificateHash,
    bool v2Enabled = true,
  }) async {
    _nearbyServerHealthy = healthy;
    _nearbyServerTls = tls;
    _nearbyServerPort = port;
    _nearbyServerCertificateHash = certificateHash;
    _nearbyServerV2Enabled = v2Enabled;
    final runtime = _nearbyRuntime;
    if (runtime == null) return;
    await runtime.updateServerHealth(
      healthy: healthy,
      tls: tls,
      port: port,
      certificateHash: certificateHash,
      v2Enabled: v2Enabled,
    );
  }

  Future<void> disposeNearbyRuntime() async {
    final runtime = _nearbyRuntime;
    _nearbyRuntime = null;
    await runtime?.dispose();
  }
}

/// Starts the required isolates.
/// Should be called by the main isolate.
class IsolateSetupAction extends AsyncReduxAction<IsolateController, ParentIsolateState> {
  @override
  Future<ParentIsolateState> reduce() async {
    final discovery =
        await TypedIsolates.startIsolate<IsolateTaskStreamResult<DiscoveryResult>, SendToIsolateData<IsolateTask<DiscoveryTask>>, InitialData>(
          task: setupDiscoveryIsolate,
          param: InitialData(
            syncState: state.syncState,
            logLevel: Logger.root.level,
          ),
        );

    final httpUpload =
        await TypedIsolates.startIsolate<IsolateTaskStreamResult<HttpUploadEvent>, SendToIsolateData<IsolateTask<BaseHttpUploadTask>>, InitialData>(
          task: setupHttpUploadIsolate,
          param: InitialData(
            syncState: state.syncState,
            logLevel: Logger.root.level,
          ),
        );

    final httpServer =
        await TypedIsolates.startIsolate<IsolateTaskStreamResult<HttpServerEvent>, SendToIsolateData<IsolateTask<BaseHttpServerTask>>, InitialData>(
          task: setupHttpServerIsolate,
          param: InitialData(
            syncState: state.syncState,
            logLevel: Logger.root.level,
          ),
        );

    return state.copyWith(
      discovery: discovery,
      httpUpload: httpUpload,
      httpServer: httpServer,
    );
  }
}

class IsolateDisposeAction extends ReduxAction<IsolateController, ParentIsolateState> {
  @override
  ParentIsolateState reduce() {
    unawaited(notifier.disposeNearbyRuntime());
    state.discovery?.isolate.kill();
    state.httpUpload?.isolate.kill();
    state.httpServer?.isolate.kill();
    return state;
  }
}
