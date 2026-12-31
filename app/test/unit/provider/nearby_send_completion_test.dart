import 'dart:async';
import 'dart:convert';

import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/provider/device_info_provider.dart';
import 'package:localsend_app/provider/http_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:localsend_isolates/rust/api/cancel.dart';
import 'package:localsend_isolates/rust/api/http.dart';
import 'package:localsend_isolates/rust/api/nearby.dart';
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/util/notification_strings.dart';
import 'package:localsend_isolates/util/transfer_notification.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

class _FakeSyncState extends Fake implements SyncState {}

class _TestSettingsState extends Fake implements SettingsState {
  @override
  bool get createChecksums => false;

  @override
  SendMode get sendMode => SendMode.multiple;
}

class _TestSettingsService extends SettingsService {
  _TestSettingsService(super.persistence);

  @override
  SettingsState init() => _TestSettingsState();
}

class _Token extends Fake implements RsCancellationToken {
  bool cancelled = false;

  @override
  void cancel() {
    cancelled = true;
  }
}

class _FakeRustLibApi extends Fake implements RustLibApi {
  Future<NearbyDirectPrepareResult> Function({
    required String leaseId,
    required String payloadJson,
    String? pin,
    required RsCancellationToken cancelToken,
  })?
  prepareHandler;

  void reset([
    Future<NearbyDirectPrepareResult> Function({
      required String leaseId,
      required String payloadJson,
      String? pin,
      required RsCancellationToken cancelToken,
    })?
    handler,
  ]) {
    prepareHandler = handler;
  }

  @override
  RsCancellationToken crateApiCancelCreateCancellationToken() => _Token();

  @override
  Future<NearbyDirectPrepareResult> crateApiNearbyNearbyDirectPrepare({
    required String leaseId,
    required String payloadJson,
    String? pin,
    required RsCancellationToken cancelToken,
  }) {
    final handler = prepareHandler;
    if (handler == null) {
      return Future.value(const NearbyDirectPrepareResult(statusCode: 500));
    }
    return handler(leaseId: leaseId, payloadJson: payloadJson, pin: pin, cancelToken: cancelToken);
  }
}

class _FailingHttpCollection extends Fake implements HttpClientCollection {
  @override
  RsHttpClient pinnedTo(String fingerprint) {
    throw StateError('LAN HTTP client must not be used for a nearby session');
  }
}

class _FakeNearbyRuntime extends Fake implements NearbyRuntime {
  final List<String?> completed = <String?>[];
  final List<String?> prepareStarted = <String?>[];
  final List<String?> cancelAttempts = <String?>[];
  final List<({String leaseId, String sessionId})> directCancels = <({String leaseId, String sessionId})>[];

  @override
  Future<void> start() async {}

  @override
  Stream<NearbyRuntimeEvent> get events => const Stream<NearbyRuntimeEvent>.empty();

  @override
  NearbySnapshot get latestSnapshot => const NearbySnapshot.empty();

  @override
  Future<void> applyPrepareStarted(String? attemptId) async {
    prepareStarted.add(attemptId);
  }

  @override
  Future<void> applySessionCompleted(String? attemptId) async {
    completed.add(attemptId);
  }

  @override
  Future<void> cancelAttempt(String? attemptId) async {
    cancelAttempts.add(attemptId);
  }

  @override
  Future<void> cancelDirectSession({required String leaseId, required String sessionId}) async {
    directCancels.add((leaseId: leaseId, sessionId: sessionId));
  }
}

class _TestIsolateController extends IsolateController {
  _TestIsolateController(this.runtime) : super(initialState: ParentIsolateState.initial(_FakeSyncState()));

  final _FakeNearbyRuntime runtime;

  @override
  NearbyRuntime get nearbyRuntime => runtime;
}

Device _selfDevice() {
  return const Device(
    signalingId: null,
    ip: '192.168.1.10',
    version: '2.2',
    port: 53317,
    https: true,
    fingerprint: 'SELF_FP',
    alias: 'Self',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: [],
  );
}

NearbySessionTarget _nearbyTarget() {
  return const NearbySessionTarget(
    attemptId: 'attempt-1',
    rid: 'AAECAwQFBgcICQoLDA0SNA',
    peerFingerprint: 'PEER_FP',
    path: NearbyPath.direct,
    localRole: kRoleSend,
    leaseId: 'lease-1',
    remoteHost: '192.0.2.1',
    remotePort: 53317,
    reversePort: 53317,
    managedStreamId: null,
    pathEpoch: 0,
  );
}

const _file = CrossFile(
  name: 'a.txt',
  fileType: FileType.text,
  size: 1,
  thumbnail: null,
  asset: null,
  path: null,
  bytes: [97],
  lastModified: null,
  lastAccessed: null,
);

String _remainingMinutes({required Object m, required Object ss}) => '$m:$ss';

String _remainingLong({required num h, required num m}) => '${h}h ${m}m';

void main() {
  late _FakeRustLibApi api;

  setUpAll(() {
    api = _FakeRustLibApi();
    RustLib.initMock(api: api);
    TransferNotification.init(
      const NotificationStrings(
        titleReceiving: 'Receiving',
        titleSending: 'Sending',
        remainingTimeMinutes: _remainingMinutes,
        remainingTimeLong: _remainingLong,
      ),
    );
  });

  late _FakeNearbyRuntime runtime;
  late StreamController<HttpUploadEvent> uploadEvents;
  late int uploadDispatches;

  RefenaContainer createContainer({StreamController<HttpUploadEvent>? uploadController}) {
    runtime = _FakeNearbyRuntime();
    uploadEvents = uploadController ?? StreamController<HttpUploadEvent>();
    uploadDispatches = 0;
    return RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _FailingHttpCollection()),
        deviceFullInfoProvider.overrideWithBuilder((_) => _selfDevice()),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => _TestIsolateController(runtime),
          reducer: {
            IsolateHttpUploadFilesAction: (state) => (
              state,
              IsolateHttpUploadActionResult(taskId: ++uploadDispatches, events: uploadEvents.stream),
            ),
            IsolateHttpUploadCancelAction: null,
          },
        ),
      ],
    );
  }

  test('nearby completion is dispatched once after an empty selection finishes', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      return const NearbyDirectPrepareResult(statusCode: 204);
    });
    final container = createContainer();
    addTearDown(container.disposeContainer);

    await container
        .notifier(sendProvider)
        .startNearbySession(
          target: _nearbyTarget(),
          files: [_file],
          background: true,
          alias: 'Peer',
        );
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(runtime.prepareStarted, ['attempt-1']);
    expect(runtime.completed, ['attempt-1']);
    expect(container.read(sendProvider), isEmpty);
  });

  test('canceling an active nearby send cancels inside the original lease and completes once', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
      final files = payload['files'] as Map<String, dynamic>;
      return NearbyDirectPrepareResult(
        statusCode: 200,
        responseJson: jsonEncode({
          'sessionId': 'remote-1',
          'files': {for (final id in files.keys) id: 'token-$id'},
        }),
      );
    });
    final listening = Completer<void>();
    final controller = StreamController<HttpUploadEvent>(
      onListen: () {
        if (!listening.isCompleted) {
          listening.complete();
        }
      },
    );
    final container = createContainer(uploadController: controller);
    addTearDown(container.disposeContainer);
    final future = container
        .notifier(sendProvider)
        .startNearbySession(
          target: _nearbyTarget(),
          files: [_file],
          background: true,
          alias: 'Peer',
        );
    await listening.future;
    for (var i = 0; i < 50 && container.read(sendProvider).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(container.read(sendProvider), isNotEmpty);
    final sessionId = container.read(sendProvider).keys.single;
    final session = container.read(sendProvider)[sessionId]!;
    expect(session.remoteSessionId, 'remote-1');

    container.notifier(sendProvider).cancelSession(sessionId);
    await controller.close();
    await future;
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(runtime.directCancels, hasLength(1));
    expect(runtime.directCancels.single.leaseId, 'lease-1');
    expect(runtime.directCancels.single.sessionId, 'remote-1');
    expect(runtime.completed, ['attempt-1']);
    expect(container.read(sendProvider), isEmpty);
  });

  test('prepare failure after the target is ready aborts the attempt instead of completing it', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      return const NearbyDirectPrepareResult(statusCode: 500);
    });
    final container = createContainer();
    addTearDown(container.disposeContainer);

    await container
        .notifier(sendProvider)
        .startNearbySession(
          target: _nearbyTarget(),
          files: [_file],
          background: true,
          alias: 'Peer',
        );
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(runtime.prepareStarted, ['attempt-1']);
    expect(runtime.cancelAttempts, ['attempt-1']);
    expect(runtime.completed, isEmpty);
  });

  test('reverse cancel for a pending nearby session is cached and applied when the session id arrives', () async {
    final prepareCompleter = Completer<NearbyDirectPrepareResult>();
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) => prepareCompleter.future);
    final container = createContainer();
    addTearDown(container.disposeContainer);

    final future = container
        .notifier(sendProvider)
        .startNearbySession(
          target: _nearbyTarget(),
          files: [_file],
          background: true,
          alias: 'Peer',
        );
    for (var i = 0; i < 50 && container.read(sendProvider).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    final sessionId = container.read(sendProvider).keys.single;
    expect(container.read(sendProvider)[sessionId]!.remoteSessionId, isNull);

    container.notifier(sendProvider).cacheNearbyReverseCancel(sessionId, 'remote-1');
    prepareCompleter.complete(
      const NearbyDirectPrepareResult(
        statusCode: 200,
        responseJson: '{"sessionId":"remote-1","files":{"f1":"token-1"}}',
      ),
    );
    await future;
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    expect(uploadDispatches, 0);
    expect(runtime.directCancels, hasLength(1));
    expect(runtime.directCancels.single.leaseId, 'lease-1');
    expect(runtime.directCancels.single.sessionId, 'remote-1');
    expect(runtime.completed, ['attempt-1']);
    expect(container.read(sendProvider)[sessionId]!.status, SessionStatus.canceledByReceiver);
  });

  test('file-level retry on a released nearby route is blocked with a reselect hint', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
      final files = payload['files'] as Map<String, dynamic>;
      return NearbyDirectPrepareResult(
        statusCode: 200,
        responseJson: jsonEncode({
          'sessionId': 'remote-1',
          'files': {for (final id in files.keys) id: 'token-$id'},
        }),
      );
    });
    final listening = Completer<void>();
    final controller = StreamController<HttpUploadEvent>(
      onListen: () {
        if (!listening.isCompleted) {
          listening.complete();
        }
      },
    );
    final container = createContainer(uploadController: controller);
    addTearDown(container.disposeContainer);
    final future = container
        .notifier(sendProvider)
        .startNearbySession(
          target: _nearbyTarget(),
          files: [_file],
          background: true,
          alias: 'Peer',
        );
    await listening.future;
    for (var i = 0; i < 50 && container.read(sendProvider).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    final sessionId = container.read(sendProvider).keys.single;
    final session = container.read(sendProvider)[sessionId]!;
    final fileId = session.files.keys.single;

    controller.add(HttpUploadFileFailedEvent(fileId: fileId, error: 'io error'));
    await controller.close();
    await future;
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(uploadDispatches, 1);
    expect(container.read(sendProvider)[sessionId]!.status, SessionStatus.finishedWithErrors);

    await container
        .notifier(sendProvider)
        .sendFile(
          sessionId: sessionId,
          file: container.read(sendProvider)[sessionId]!.files[fileId]!,
          isRetry: true,
        );
    final after = container.read(sendProvider)[sessionId]!;
    expect(uploadDispatches, 1);
    expect(after.files[fileId]!.errorMessage, contains('Select the device again'));
    expect(runtime.completed, ['attempt-1']);
  });
}
