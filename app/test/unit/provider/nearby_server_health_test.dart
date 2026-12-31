import 'dart:async';

import 'package:localsend_app/model/send_mode.dart';
import 'package:localsend_app/model/state/settings_state.dart';
import 'package:localsend_app/provider/network/server/nearby_server_health.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/dto/multicast_dto.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as rust_crypto;
import 'package:localsend_isolates/rust/frb_generated.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

import '../../mocks.mocks.dart';

class _FakeSyncState extends Fake implements SyncState {
  @override
  String get alias => 'Device';

  @override
  int get port => 53317;

  @override
  ProtocolType get protocol => ProtocolType.https;

  @override
  bool get serverRunning => false;

  @override
  bool get download => false;

  @override
  StoredSecurityContext get securityContext => _security;
}

class _FakeSettingsState extends Fake implements SettingsState {
  @override
  String get alias => 'Device';

  @override
  int get port => 53317;

  @override
  bool get https => true;

  @override
  String? get receivePin => null;

  @override
  bool get verifyChecksums => true;

  @override
  String get showToken => 'show-token';

  @override
  SendMode get sendMode => SendMode.single;

  @override
  bool get createChecksums => false;
}

class _TestSettingsService extends SettingsService {
  _TestSettingsService(super.persistence);

  @override
  SettingsState init() => _FakeSettingsState();
}

class _NoopObserver extends RefenaObserver {
  @override
  void handleEvent(RefenaEvent event) {}
}

class _RecordingIsolateController extends IsolateController {
  _RecordingIsolateController({required super.initialState});

  final List<NearbyServerHealth> health = <NearbyServerHealth>[];

  @override
  Future<void> updateNearbyServerHealth({
    required bool healthy,
    required bool tls,
    int? port,
    String? certificateHash,
    bool v2Enabled = true,
  }) async {
    health.add(
      NearbyServerHealth(
        healthy: healthy,
        tls: tls,
        port: port,
        certificateHash: certificateHash,
        v2Enabled: v2Enabled,
      ),
    );
  }
}

const _security = StoredSecurityContext(
  privateKey: 'private',
  publicKey: 'public',
  certificate: 'certificate',
  certificateHash: 'CERT_HASH',
);

class _FakeRustLibApi extends Fake implements RustLibApi {
  @override
  Future<rust_crypto.SecurityContext> crateApiCryptoGenerateSecurityContext() async {
    return const rust_crypto.SecurityContext(
      privateKey: 'new-private',
      publicKey: 'new-public',
      certificate: 'new-certificate',
      certificateHash: 'NEW_HASH',
    );
  }
}

void main() {
  setUpAll(() {
    RustLib.initMock(api: _FakeRustLibApi());
  });

  group('NearbyServerHealthManager', () {
    late List<NearbyServerHealth> emitted;
    late NearbyServerHealthManager manager;

    setUp(() {
      emitted = [];
      manager = NearbyServerHealthManager(sink: emitted.add);
    });

    test('start success publishes healthy TLS server with port and certificate hash', () {
      manager.onStarted(tls: true, port: 53317, certificateHash: 'aabbcc');
      expect(emitted, hasLength(1));
      final health = emitted.single;
      expect(health.healthy, isTrue);
      expect(health.tls, isTrue);
      expect(health.port, 53317);
      expect(health.certificateHash, 'AABBCC');
      expect(health.v2Enabled, isTrue);
      expect(manager.isRunning, isTrue);
    });

    test('plaintext server start is reported with tls=false so nearby stays disabled', () {
      manager.onStarted(tls: false, port: 53317, certificateHash: 'aabbcc');
      expect(emitted.single.healthy, isTrue);
      expect(emitted.single.tls, isFalse);
      expect(emitted.single.port, 53317);
    });

    test('port 0 is reported as null (invalid for nearby)', () {
      manager.onStarted(tls: true, port: 0, certificateHash: 'aabbcc');
      expect(emitted.single.port, isNull);
    });

    test('stop and start failure publish unhealthy with the current certificate', () {
      manager.onStarted(tls: true, port: 53317, certificateHash: 'aabbcc');
      manager.onStopped(certificateHash: 'aabbcc');
      expect(emitted.last.healthy, isFalse);
      expect(emitted.last.port, isNull);
      expect(emitted.last.certificateHash, 'AABBCC');

      manager.onStartFailed(tls: false, certificateHash: 'ddeeff');
      expect(emitted.last.healthy, isFalse);
      expect(emitted.last.tls, isFalse);
      expect(emitted.last.port, isNull);
      expect(emitted.last.certificateHash, 'DDEEFF');
    });

    test('certificate change invalidates a running server and reports the new hash', () {
      manager.onStarted(tls: true, port: 53317, certificateHash: 'AABBCC');
      final stale = manager.onCertificateChanged(certificateHash: 'DDEEFF');
      expect(stale, isTrue);
      expect(emitted.last.healthy, isFalse);
      expect(emitted.last.certificateHash, 'DDEEFF');
      expect(emitted.last.port, 53317);

      // Restarting with the new identity makes it healthy again.
      manager.onStarted(tls: true, port: 53317, certificateHash: 'DDEEFF');
      expect(emitted.last.healthy, isTrue);
      expect(emitted.last.certificateHash, 'DDEEFF');
      expect(manager.activeCertificateHash, 'DDEEFF');
    });

    test('certificate change with identical hash or without a running server does not invalidate', () {
      manager.onStarted(tls: true, port: 53317, certificateHash: 'AABBCC');
      final count = emitted.length;
      expect(manager.onCertificateChanged(certificateHash: 'aabbcc'), isFalse);
      expect(emitted, hasLength(count));

      manager.onStopped(certificateHash: 'AABBCC');
      final afterStop = emitted.length;
      expect(manager.onCertificateChanged(certificateHash: 'DDEEFF'), isFalse);
      expect(emitted, hasLength(afterStop));
    });
  });

  group('ServerService nearby health dispatch', () {
    late _RecordingIsolateController controller;
    late MockPersistenceService persistence;
    late RefenaContainer container;
    var failNextStart = false;

    RefenaContainer createContainer() {
      final syncState = _FakeSyncState();
      controller = _RecordingIsolateController(initialState: ParentIsolateState.initial(syncState));
      return RefenaContainer(
        observers: [_NoopObserver()],
        overrides: [
          persistenceProvider.overrideWithValue(persistence),
          settingsProvider.overrideWithNotifier((ref) => _TestSettingsService(MockPersistenceService())),
          parentIsolateProvider.overrideWithReducer(
            notifier: (_) => controller,
            reducer: {
              IsolateSyncServerStateAction: null,
              IsolateHttpServerStopAction: null,
              IsolateSyncSecurityContextAction: null,
              IsolateNearbyTrustUpdateAction: null,
              IsolateNearbyTrustRevokedAction: null,
              IsolateHttpServerStartAction: (state) {
                if (failNextStart) {
                  failNextStart = false;
                  return (state, Stream<HttpServerEvent>.error(StateError('bind failed')));
                }
                return (state, Stream<HttpServerEvent>.value(HttpServerStartedEvent()));
              },
            },
          ),
        ],
      );
    }

    setUp(() {
      failNextStart = false;
      persistence = MockPersistenceService();
      when(persistence.getSecurityContext()).thenReturn(_security);
      when(persistence.setSecurityContext(any)).thenAnswer((_) async {});
      when(persistence.getTrustedNearbyPeers()).thenReturn([]);
      when(persistence.setTrustedNearbyPeers(any)).thenAnswer((_) async {});
    });

    tearDown(() {
      container.disposeContainer();
    });

    Future<void> flushHealthActions() async {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('start dispatches healthy with tls, port and certificate hash', () async {
      container = createContainer();
      final service = container.notifier(serverProvider);
      final state = await service.startServer(alias: 'Device', port: 53317, https: true);
      await flushHealthActions();
      expect(state, isNotNull);
      expect(controller.health, isNotEmpty);
      final health = controller.health.last;
      expect(health.healthy, isTrue);
      expect(health.tls, isTrue);
      expect(health.port, 53317);
      expect(health.certificateHash, 'CERT_HASH');
      expect(health.v2Enabled, isTrue);
    });

    test('plaintext start dispatches tls=false', () async {
      container = createContainer();
      final service = container.notifier(serverProvider);
      await service.startServer(alias: 'Device', port: 53317, https: false);
      await flushHealthActions();
      final health = controller.health.last;
      expect(health.healthy, isTrue);
      expect(health.tls, isFalse);
      expect(health.port, 53317);
    });

    test('start failure dispatches healthy=false', () async {
      failNextStart = true;
      container = createContainer();
      final service = container.notifier(serverProvider);
      await expectLater(
        service.startServer(alias: 'Device', port: 53317, https: true),
        throwsA(isA<StateError>()),
      );
      await flushHealthActions();
      expect(controller.health, isNotEmpty);
      expect(controller.health.last.healthy, isFalse);
      expect(controller.health.last.port, isNull);
      expect(controller.health.last.certificateHash, 'CERT_HASH');
    });

    test('stop dispatches healthy=false', () async {
      container = createContainer();
      final service = container.notifier(serverProvider);
      await service.startServer(alias: 'Device', port: 53317, https: true);
      await flushHealthActions();
      await service.stopServer();
      await flushHealthActions();
      expect(controller.health.last.healthy, isFalse);
      expect(controller.health.last.port, isNull);
      expect(controller.health.last.certificateHash, 'CERT_HASH');
    });

    test('restart updates health to the new server configuration', () async {
      container = createContainer();
      final service = container.notifier(serverProvider);
      await service.startServer(alias: 'Device', port: 53317, https: true);
      await flushHealthActions();
      await service.restartServer(alias: 'Device', port: 53318, https: false);
      await flushHealthActions();
      // stop -> unhealthy, start -> healthy with new port and plaintext flag.
      expect(controller.health.last.healthy, isTrue);
      expect(controller.health.last.tls, isFalse);
      expect(controller.health.last.port, 53318);
    });

    test('certificate change invalidates health and restarts the server with the new hash', () async {
      container = createContainer();
      final service = container.notifier(serverProvider);
      await service.startServer(alias: 'Device', port: 53317, https: true);
      await flushHealthActions();
      expect(controller.health.last.certificateHash, 'CERT_HASH');

      // A certificate reset/change updates securityProvider first; its
      // onChanged callback invalidates nearby health and restarts the server.
      await container.redux(securityProvider).dispatchAsync(ResetSecurityContextAction());
      expect(container.read(securityProvider).certificateHash, 'NEW_HASH');
      for (var i = 0; i < 100; i++) {
        if (controller.health.isNotEmpty && controller.health.last.healthy && controller.health.last.certificateHash == 'NEW_HASH') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      final unhealthy = controller.health.where((entry) => !entry.healthy && entry.certificateHash == 'NEW_HASH');
      expect(unhealthy, isNotEmpty);
      final last = controller.health.last;
      expect(last.healthy, isTrue);
      expect(last.tls, isTrue);
      expect(last.port, 53317);
      expect(last.certificateHash, 'NEW_HASH');
    });
  });
}
