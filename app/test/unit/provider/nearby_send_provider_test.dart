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
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

class _SyncState extends Fake implements SyncState {}

class _Settings extends Fake implements SettingsState {
  @override
  bool get createChecksums => false;

  @override
  SendMode get sendMode => SendMode.multiple;
}

class _TestSettingsService extends SettingsService {
  _TestSettingsService(super.persistence);

  @override
  SettingsState init() => _Settings();
}

class _Token extends Fake implements RsCancellationToken {
  bool cancelled = false;

  @override
  void cancel() {
    cancelled = true;
  }
}

typedef _PrepareHandler =
    Future<NearbyDirectPrepareResult> Function({
      required String leaseId,
      required String payloadJson,
      String? pin,
      required RsCancellationToken cancelToken,
    });

class _FakeRustLibApi extends Fake implements RustLibApi {
  _PrepareHandler? prepareHandler;
  int prepareCalls = 0;
  String? leaseId;
  String? payloadJson;
  String? pin;
  RsCancellationToken? cancelToken;

  void reset([_PrepareHandler? handler]) {
    prepareHandler = handler;
    prepareCalls = 0;
    leaseId = null;
    payloadJson = null;
    pin = null;
    cancelToken = null;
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
    prepareCalls++;
    this.leaseId = leaseId;
    this.payloadJson = payloadJson;
    this.pin = pin;
    this.cancelToken = cancelToken;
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

final _file = const CrossFile(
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

void main() {
  late _FakeRustLibApi api;

  setUpAll(() {
    api = _FakeRustLibApi();
    RustLib.initMock(api: api);
  });

  RefenaContainer createContainer() {
    return RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(MockPersistenceService()),
        settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
        httpProvider.overrideWithBuilder((_) => _FailingHttpCollection()),
        deviceFullInfoProvider.overrideWithBuilder((_) => _selfDevice()),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {
            IsolateNearbyPrepareStartedAction: null,
            IsolateNearbySessionCompletedAction: null,
            IsolateNearbyDirectViaCancelAction: null,
            IsolateNearbyCancelAttemptAction: null,
            IsolateDiscoveryReportOutboundAction: null,
          },
        ),
      ],
    );
  }

  test('nearby send calls nearbyDirectPrepare with HTTPS payload and never the LAN client', () async {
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

    expect(api.prepareCalls, 1);
    expect(api.leaseId, 'lease-1');
    expect(api.pin, isNull);
    final payload = jsonDecode(api.payloadJson!) as Map<String, dynamic>;
    final info = payload['info'] as Map<String, dynamic>;
    expect(info['protocol'], 'https');
    expect(info['fingerprint'], 'SELF_FP');
    expect(info['alias'], 'Self');
    expect(info['port'], 53317);
    final files = payload['files'] as Map<String, dynamic>;
    expect(files, hasLength(1));
    final file = files.values.single as Map<String, dynamic>;
    expect(file['fileName'], 'a.txt');
    expect(file['fileType'], 'text/plain');
    expect(file['size'], 1);

    // 204 means the receiver selected nothing: the session finishes and closes.
    expect(container.read(sendProvider), isEmpty);
  });

  test('200 response JSON is parsed before finishing an empty selection', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      return const NearbyDirectPrepareResult(statusCode: 200, responseJson: '{"sessionId":"remote-1","files":{}}');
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
    expect(container.read(sendProvider), isEmpty);
  });

  for (final (statusCode, expected) in [
    (403, SessionStatus.declined),
    (409, SessionStatus.recipientBusy),
    (429, SessionStatus.tooManyAttempts),
    (500, SessionStatus.finishedWithErrors),
  ]) {
    test('status $statusCode maps to $expected without LAN reporting', () async {
      api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
        return NearbyDirectPrepareResult(statusCode: statusCode);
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
      final session = container.read(sendProvider).values.single;
      expect(session.status, expected);
      expect(session.target.ip, isNull);
      expect(session.target.https, isTrue);
      if (statusCode == 500) {
        expect(session.errorMessage, contains('500'));
      }
    });
  }

  test('transport error finishes with errors and does not use the LAN client', () async {
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) async {
      throw StateError('tls_error');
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
    final session = container.read(sendProvider).values.single;
    expect(session.status, SessionStatus.finishedWithErrors);
    expect(session.errorMessage, contains('tls_error'));
  });

  test('canceling before the prepare response cancels the prepare token and closes the session', () async {
    final completer = Completer<NearbyDirectPrepareResult>();
    api.reset(({required leaseId, required payloadJson, pin, required cancelToken}) => completer.future);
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
    for (var i = 0; i < 50 && api.prepareCalls == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(api.prepareCalls, 1);
    final sessionId = container.read(sendProvider).keys.single;

    container.notifier(sendProvider).cancelSession(sessionId);
    expect(container.read(sendProvider), isEmpty);
    final token = api.cancelToken;
    expect(token, isNotNull);
    expect((token! as _Token).cancelled, isTrue);

    completer.completeError(StateError('cancelled'));
    await future;
  });
}
