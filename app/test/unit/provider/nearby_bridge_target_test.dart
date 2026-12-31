import 'dart:async';

import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/nearby_bridge_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_app/util/nearby/nearby_transfer_helpers.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakeIsolateController extends Fake implements IsolateController {}

class _FakeFavoritesService extends Fake implements FavoritesService {}

class _FakeDiscoveryLogger extends Fake implements DiscoveryLogger {}

class _NearbyDevicesService extends NearbyDevicesService {
  final NearbyDevicesState _initial;

  _NearbyDevicesService(this._initial)
    : super(
        isolateController: _FakeIsolateController(),
        favoriteService: _FakeFavoritesService(),
        discoveryLogs: _FakeDiscoveryLogger(),
      );

  @override
  NearbyDevicesState init() => _initial;
}

class _SelectedFilesNotifier extends SelectedSendingFilesNotifier {
  final List<CrossFile> _files;

  _SelectedFilesNotifier(this._files);

  @override
  List<CrossFile> init() => _files;
}

class _RecordingSendNotifier extends SendNotifier {
  Device? lanTarget;
  List<CrossFile>? lanFiles;
  bool? lanBackground;
  bool nearbyCalled = false;
  NearbySessionTarget? nearbyTarget;
  List<CrossFile>? nearbyFiles;
  bool? nearbyBackground;
  String? nearbyAlias;

  Completer<void>? lanGate;
  final lanStarted = Completer<void>();
  final nearbyStarted = Completer<void>();

  @override
  Map<String, SendSessionState> init() => {};

  @override
  Future<void> startSession({
    required Device target,
    required List<CrossFile> files,
    required bool background,
  }) async {
    lanTarget = target;
    lanFiles = files;
    lanBackground = background;
    if (!lanStarted.isCompleted) {
      lanStarted.complete();
    }
    final gate = lanGate;
    if (gate != null) {
      await gate.future;
    }
  }

  @override
  Future<void> startNearbySession({
    required NearbySessionTarget target,
    required List<CrossFile> files,
    required bool background,
    String? alias,
  }) async {
    nearbyCalled = true;
    nearbyTarget = target;
    nearbyFiles = files;
    nearbyBackground = background;
    nearbyAlias = alias;
    if (!nearbyStarted.isCompleted) {
      nearbyStarted.complete();
    }
  }

  @override
  bool hasNearbySessionForAttempt(String attemptId) => false;

  @override
  NearbySessionTarget? nearbyTargetFor(String sessionId) => null;

  @override
  void onNearbyRuntimeCancel(String attemptId, {String? leaseId}) {}
}

class _DispatchRecorder {
  final actions = <AsyncReduxAction<IsolateController, ParentIsolateState>>[];
  final completed = Completer<void>();

  Future<void> call(AsyncReduxAction<IsolateController, ParentIsolateState> action) async {
    actions.add(action);
    if (action is IsolateNearbySessionCompletedAction && !completed.isCompleted) {
      completed.complete();
    }
  }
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

Device _lanDevice({
  String fingerprint = 'PEER_FP',
  bool https = true,
  List<DeviceChannel>? channels,
}) {
  return Device(
    signalingId: null,
    ip: '192.168.1.20',
    version: '2.2',
    port: 53317,
    https: https,
    fingerprint: fingerprint,
    alias: 'LAN Peer',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: channels ?? const [HttpChannel(host: '192.168.1.20', port: 53317, https: true)],
  );
}

NearbyDevicesState _devicesState({Map<String, Device>? devices}) {
  return NearbyDevicesState(
    runningFavoriteScan: false,
    runningIps: const {},
    devices: devices ?? const {},
    signalingDevices: const {},
  );
}

NearbySessionTarget _target({
  NearbyPath path = NearbyPath.lan,
  String leaseId = '',
  int localRole = kRoleSend,
  String attemptId = 'attempt-1',
  String peerFingerprint = 'PEER_FP',
  String? remoteHost = '192.168.1.20',
  int? remotePort = 53317,
}) {
  return NearbySessionTarget(
    attemptId: attemptId,
    rid: 'AAECAwQFBgcICQoLDA0SNA',
    peerFingerprint: peerFingerprint,
    path: path,
    localRole: localRole,
    leaseId: leaseId,
    remoteHost: remoteHost,
    remotePort: remotePort,
    reversePort: 53317,
    managedStreamId: null,
    pathEpoch: 0,
  );
}

void main() {
  late _RecordingSendNotifier send;
  late _DispatchRecorder dispatcher;

  setUp(() {
    send = _RecordingSendNotifier();
    dispatcher = _DispatchRecorder();
    NearbyReceivePrepareTracker.reset();
  });

  tearDown(() {
    NearbyReceivePrepareTracker.reset();
  });

  RefenaContainer createContainer({required NearbyDevicesState devicesState}) {
    return RefenaContainer(
      overrides: [
        nearbyDevicesProvider.overrideWithNotifier((_) => _NearbyDevicesService(devicesState)),
        selectedSendingFilesProvider.overrideWithNotifier((_) => _SelectedFilesNotifier(const [_file])),
        sendProvider.overrideWithNotifier((_) => send),
      ],
    );
  }

  test('LAN target sends through the existing LAN startSession and completes the D1 attempt once', () async {
    send.lanGate = Completer<void>();
    final container = createContainer(
      devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);
    final target = _target(path: NearbyPath.lan, leaseId: '');

    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(target));
    await send.lanStarted.future;

    expect(send.lanTarget, isNotNull);
    expect(send.lanTarget!.fingerprint, 'PEER_FP');
    expect(send.lanTarget!.ip, '192.168.1.20');
    expect(send.lanTarget!.port, 53317);
    expect(send.lanTarget!.https, isTrue);
    expect(send.lanFiles, [_file]);
    expect(send.lanBackground, isFalse);
    expect(send.nearbyCalled, isFalse);
    expect(dispatcher.actions, isEmpty);

    // Duplicate target-ready event for the same attempt must not start twice.
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(target));
    expect(send.nearbyCalled, isFalse);

    send.lanGate!.complete();
    await dispatcher.completed.future;
    await Future<void>.delayed(Duration.zero);

    expect(dispatcher.actions, hasLength(1));
    final completed = dispatcher.actions.single;
    expect(completed, isA<IsolateNearbySessionCompletedAction>());
    expect((completed as IsolateNearbySessionCompletedAction).attemptId, 'attempt-1');
    expect(send.nearbyCalled, isFalse);
  });

  test('LAN target uses target.remoteHost/remotePort instead of the stored first address', () async {
    final container = createContainer(
      devicesState: _devicesState(
        devices: {
          'PEER_FP': _lanDevice(
            channels: const [
              HttpChannel(host: '192.168.1.99', port: 53317, https: true),
              HttpChannel(host: '192.168.1.21', port: 53318, https: true),
            ],
          ),
        },
      ),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

    // The first stored address failed the runtime probe, the second one was
    // verified and committed into the target.
    bridge.handleRuntimeEvent(
      NearbySessionTargetReadyEvent(
        _target(path: NearbyPath.lan, remoteHost: '192.168.1.21', remotePort: 53318),
      ),
    );
    await send.lanStarted.future;

    expect(send.lanTarget, isNotNull);
    expect(send.lanTarget!.ip, '192.168.1.21');
    expect(send.lanTarget!.port, 53318);
    expect(send.lanTarget!.https, isTrue);
    expect(send.lanTarget!.fingerprint, 'PEER_FP');
    // Stored device metadata is preserved for display only.
    expect(send.lanTarget!.alias, 'LAN Peer');
    expect(send.lanTarget!.deviceModel, 'Pixel');
    expect(send.lanTarget!.deviceType, DeviceType.mobile);
    expect(send.nearbyCalled, isFalse);
  });

  test('LAN target keeps the IPv6 scope from the verified remoteHost', () async {
    final container = createContainer(
      devicesState: _devicesState(
        devices: {
          'PEER_FP': _lanDevice(),
        },
      ),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

    bridge.handleRuntimeEvent(
      NearbySessionTargetReadyEvent(
        _target(path: NearbyPath.lan, remoteHost: 'fe80::1%3', remotePort: 53319),
      ),
    );
    await send.lanStarted.future;

    expect(send.lanTarget!.ip, 'fe80::1%3');
    expect(send.lanTarget!.port, 53319);
    expect(send.lanTarget!.https, isTrue);
    expect(send.nearbyCalled, isFalse);
  });

  test('LAN target sends from target endpoint even when the stored device is missing', () async {
    final container = createContainer(
      devicesState: _devicesState(),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);
    bridge.handleRuntimeEvent(
      NearbySnapshotEvent(
        NearbySnapshot(
          generation: 1,
          nowMs: 1,
          attempt: NearbyAttempt(
            attemptId: 'attempt-1',
            candidateId: 'cand-1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            localRoles: kRoleSend,
            remoteRoles: kRoleReceive,
            localCapabilities: 0,
            remoteCapabilities: 0,
            peerFingerprint: 'PEER_FP',
            peerVerified: true,
            rememberedPeer: false,
            phase: NearbyPhase.linking,
            path: NearbyPath.lan,
            pathEpoch: 0,
            pathHandle: null,
            leaseId: '',
            remoteHost: '192.168.1.30',
            remotePort: 53320,
            reversePort: 53317,
            managedStreamId: null,
          ),
          candidates: const [
            NearbyCandidate(
              candidateId: 'cand-1',
              rid: 'AAECAwQFBgcICQoLDA0SNA',
              displayName: 'Verified Peer',
              roles: kRoleSend | kRoleReceive,
              capabilities: kCapGattControl,
              marker: '00',
              observations: [],
              primarySource: NearbySource.ble,
            ),
          ],
        ),
      ),
    );
    bridge.handleRuntimeEvent(
      NearbySessionTargetReadyEvent(
        _target(path: NearbyPath.lan, remoteHost: '192.168.1.30', remotePort: 53320),
      ),
    );
    await send.lanStarted.future;

    expect(send.lanTarget!.ip, '192.168.1.30');
    expect(send.lanTarget!.port, 53320);
    expect(send.lanTarget!.https, isTrue);
    expect(send.lanTarget!.fingerprint, 'PEER_FP');
    expect(send.lanTarget!.alias, 'Verified Peer');
    expect(send.nearbyCalled, isFalse);
  });

  test('LAN target cancels when the verified endpoint is missing or invalid', () async {
    for (final (String? host, int? port) in <(String?, int?)>[
      (null, 53317),
      ('', 53317),
      ('192.168.1.20', null),
      ('192.168.1.20', 0),
      ('192.168.1.20', -1),
    ]) {
      dispatcher = _DispatchRecorder();
      send = _RecordingSendNotifier();
      final container = createContainer(
        devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
      );
      addTearDown(container.disposeContainer);
      final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

      bridge.handleRuntimeEvent(
        NearbySessionTargetReadyEvent(_target(path: NearbyPath.lan, remoteHost: host, remotePort: port)),
      );
      await Future<void>.delayed(Duration.zero);

      expect(send.lanTarget, isNull);
      expect(send.nearbyCalled, isFalse);
      expect(dispatcher.actions, hasLength(1));
      expect(dispatcher.actions.single, isA<IsolateNearbyCancelAttemptAction>());
    }
  });

  test('LAN target cancels when the target has no verified peer fingerprint', () async {
    final container = createContainer(
      devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

    bridge.handleRuntimeEvent(
      NearbySessionTargetReadyEvent(
        _target(path: NearbyPath.lan, peerFingerprint: ''),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(send.lanTarget, isNull);
    expect(send.nearbyCalled, isFalse);
    expect(dispatcher.actions.single, isA<IsolateNearbyCancelAttemptAction>());
  });

  test('non-LAN target with a lease uses the nearby send path', () async {
    final container = createContainer(devicesState: _devicesState());
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);
    final target = _target(path: NearbyPath.aware, leaseId: 'lease-1');

    // Preload a snapshot so the display name does not need i18n initialization.
    bridge.handleRuntimeEvent(
      NearbySnapshotEvent(
        NearbySnapshot(
          generation: 1,
          nowMs: 1,
          attempt: NearbyAttempt(
            attemptId: 'attempt-1',
            candidateId: 'cand-1',
            rid: target.rid,
            localRoles: kRoleSend,
            remoteRoles: kRoleReceive,
            localCapabilities: 0,
            remoteCapabilities: 0,
            peerFingerprint: 'PEER_FP',
            peerVerified: true,
            rememberedPeer: false,
            phase: NearbyPhase.linking,
            path: NearbyPath.aware,
            pathEpoch: 0,
            pathHandle: null,
            leaseId: 'lease-1',
            remoteHost: '192.0.2.1',
            remotePort: 53317,
            reversePort: 53317,
            managedStreamId: null,
          ),
          candidates: const [
            NearbyCandidate(
              candidateId: 'cand-1',
              rid: 'AAECAwQFBgcICQoLDA0SNA',
              displayName: 'Nearby Peer',
              roles: kRoleSend | kRoleReceive,
              capabilities: kCapAwareData,
              marker: '00',
              observations: [],
              primarySource: NearbySource.ble,
            ),
          ],
        ),
      ),
    );
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(target));
    await send.nearbyStarted.future;

    expect(send.nearbyCalled, isTrue);
    expect(send.nearbyTarget, target);
    expect(send.nearbyFiles, [_file]);
    expect(send.nearbyBackground, isFalse);
    expect(send.nearbyAlias, 'Nearby Peer');
    expect(send.lanTarget, isNull);
  });

  test('non-LAN target with an empty lease cancels instead of calling nearbyDirectPrepare', () async {
    final container = createContainer(devicesState: _devicesState());
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(_target(path: NearbyPath.aware, leaseId: '')));
    await Future<void>.delayed(Duration.zero);

    expect(send.nearbyCalled, isFalse);
    expect(send.lanTarget, isNull);
    expect(dispatcher.actions.single, isA<IsolateNearbyCancelAttemptAction>());
  });

  test('receiver-role LAN target completes the handoff once and never starts a send session', () async {
    final container = createContainer(
      devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);
    final target = _target(path: NearbyPath.lan, localRole: kRoleReceive);

    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(target));
    await Future<void>.delayed(Duration.zero);

    expect(send.lanTarget, isNull);
    expect(send.nearbyCalled, isFalse);
    expect(dispatcher.actions, hasLength(1));
    expect(dispatcher.actions.single, isA<IsolateNearbySessionCompletedAction>());
    expect((dispatcher.actions.single as IsolateNearbySessionCompletedAction).attemptId, 'attempt-1');

    // Duplicate ready and the runtime handoff/completion events stay idempotent.
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(target));
    bridge.handleRuntimeEvent(
      NearbyLanHandoffCompletedEvent(attemptId: 'attempt-1', path: NearbyPath.lan, target: target, handoff: true),
    );
    bridge.handleRuntimeEvent(
      NearbyTransferCompletedEvent(
        attemptId: 'attempt-1',
        path: NearbyPath.lan,
        localRole: kRoleReceive,
        reason: 'lanHandoff',
        handoff: true,
        target: target,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(dispatcher.actions, hasLength(1));
  });

  test('consecutive send and receive LAN handoffs each complete once and free the slot for a new attempt', () async {
    final container = createContainer(
      devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);

    final sendFirst = _target(path: NearbyPath.lan, leaseId: '', localRole: kRoleSend, attemptId: 'att-send-1');
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(sendFirst));
    await send.lanStarted.future;
    await Future<void>.delayed(Duration.zero);

    // Runtime terminal events after the ordinary send result must not notify twice.
    bridge.handleRuntimeEvent(
      NearbyTransferCompletedEvent(
        attemptId: 'att-send-1',
        path: NearbyPath.lan,
        localRole: kRoleSend,
        reason: 'sessionCompleted',
        handoff: false,
        target: sendFirst,
      ),
    );
    bridge.handleRuntimeEvent(const NearbySessionTargetClearedEvent(attemptId: 'att-send-1'));
    await Future<void>.delayed(Duration.zero);

    final receive = _target(path: NearbyPath.lan, leaseId: '', localRole: kRoleReceive, attemptId: 'att-recv-2');
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(receive));
    await Future<void>.delayed(Duration.zero);

    bridge.handleRuntimeEvent(
      NearbyLanHandoffCompletedEvent(attemptId: 'att-recv-2', path: NearbyPath.lan, target: receive, handoff: true),
    );
    bridge.handleRuntimeEvent(
      NearbyTransferCompletedEvent(
        attemptId: 'att-recv-2',
        path: NearbyPath.lan,
        localRole: kRoleReceive,
        reason: 'lanHandoff',
        handoff: true,
        target: receive,
      ),
    );
    await Future<void>.delayed(Duration.zero);

    final sendThird = _target(path: NearbyPath.lan, leaseId: '', localRole: kRoleSend, attemptId: 'att-send-3');
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(sendThird));
    await Future<void>.delayed(const Duration(milliseconds: 5));

    final completed = dispatcher.actions.whereType<IsolateNearbySessionCompletedAction>().map((a) => a.attemptId).toList();
    expect(completed, ['att-send-1', 'att-recv-2', 'att-send-3']);
    expect(send.lanTarget!.ip, '192.168.1.20');
    expect(send.nearbyCalled, isFalse);
  });

  test('non-LAN receiver waits for prepare and cancels only its own attempt on timeout', () async {
    final container = createContainer(devicesState: _devicesState());
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: dispatcher.call,
      prepareWaitTimeout: const Duration(milliseconds: 30),
    );

    final waitTarget = _target(path: NearbyPath.direct, leaseId: 'lease-1', localRole: kRoleReceive, attemptId: 'rx-wait');
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(waitTarget));
    // A prepare for another attempt or a failure for another attempt must not
    // settle this timer early.
    NearbyReceivePrepareTracker.markPrepared('rx-other');
    bridge.handleRuntimeEvent(const NearbyAttemptFailedEvent(attemptId: 'rx-other', failure: NearbyFailure.timeout));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(dispatcher.actions.whereType<IsolateNearbyCancelAttemptAction>(), isEmpty);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    final cancels = dispatcher.actions.whereType<IsolateNearbyCancelAttemptAction>().map((a) => a.attemptId).toList();
    expect(cancels, ['rx-wait']);

    // Prepared in time: no cancel action for this attempt.
    NearbyReceivePrepareTracker.markPrepared('rx-prepared');
    final preparedTarget = _target(path: NearbyPath.direct, leaseId: 'lease-2', localRole: kRoleReceive, attemptId: 'rx-prepared');
    bridge.handleRuntimeEvent(NearbySessionTargetReadyEvent(preparedTarget));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(dispatcher.actions.whereType<IsolateNearbyCancelAttemptAction>().map((a) => a.attemptId).toList(), ['rx-wait']);
  });

  test('LAN receiver handoff does not start a prepare timeout', () async {
    final container = createContainer(
      devicesState: _devicesState(devices: {'PEER_FP': _lanDevice()}),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: dispatcher.call,
      prepareWaitTimeout: const Duration(milliseconds: 20),
    );
    bridge.handleRuntimeEvent(
      NearbySessionTargetReadyEvent(_target(path: NearbyPath.lan, leaseId: '', localRole: kRoleReceive, attemptId: 'rx-lan')),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(dispatcher.actions.whereType<IsolateNearbyCancelAttemptAction>(), isEmpty);
    expect(dispatcher.actions.whereType<IsolateNearbySessionCompletedAction>().map((a) => a.attemptId).toList(), ['rx-lan']);
  });

  test('installed runtime hooks resolve only HTTPS endpoints of the matching fingerprint', () {
    addTearDown(() {
      NearbyRuntimeHooks.lanEndpointResolver = null;
      NearbyRuntimeHooks.lanEndpointSnapshotResolver = null;
      NearbyRuntimeHooks.lanProbe = null;
    });
    final container = createContainer(
      devicesState: _devicesState(
        devices: {
          'PEER_FP': _lanDevice(
            https: false,
            channels: const [
              HttpChannel(host: '192.168.1.20', port: 53317, https: false),
              HttpChannel(host: '192.168.1.21', port: 53318, https: true),
              HttpChannel(host: '192.168.1.21', port: 53318, https: true),
            ],
          ),
        },
      ),
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: dispatcher.call);
    bridge.installRuntimeHooks();

    final resolver = NearbyRuntimeHooks.lanEndpointResolver;
    expect(resolver, isNotNull);
    final endpoints = resolver!('PEER_FP');
    expect(endpoints.map((endpoint) => '${endpoint.host}:${endpoint.port}').toList(), ['192.168.1.21:53318']);
    expect(resolver('UNKNOWN_FP'), isEmpty);
    expect(NearbyRuntimeHooks.lanProbe, isA<NearbyLanProbe>());
    expect(NearbyRuntimeHooks.lanProbe, isA<NearbyDetailedLanProbe>());
    final snapshotResolver = NearbyRuntimeHooks.lanEndpointSnapshotResolver;
    expect(snapshotResolver, isNotNull);
    final snapshot = snapshotResolver!('PEER_FP');
    expect(snapshot.endpoints.map((endpoint) => '${endpoint.host}:${endpoint.port}').toList(), ['192.168.1.21:53318']);
  });

  test('late endpoint and peer hints bump the snapshot version and notify the runtime callback', () async {
    addTearDown(() {
      NearbyRuntimeHooks.lanEndpointResolver = null;
      NearbyRuntimeHooks.lanEndpointSnapshotResolver = null;
      NearbyRuntimeHooks.lanProbe = null;
    });
    final notified = <String>[];
    final container = createContainer(devicesState: _devicesState());
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: dispatcher.call,
      onLanEndpointsChanged: (fingerprint) async {
        notified.add(fingerprint);
      },
    );
    bridge.installRuntimeHooks();
    final resolver = NearbyRuntimeHooks.lanEndpointSnapshotResolver!;
    final empty = resolver('PEER_FP');
    expect(empty.endpoints, isEmpty);

    // Device table change: fingerprint appears late with an HTTPS endpoint.
    bridge.onDeviceTableChanged({'PEER_FP': _lanDevice(fingerprint: 'PEER_FP')});
    await Future<void>.delayed(Duration.zero);
    expect(notified, ['PEER_FP']);
    final late = bridge.lanEndpointSource.snapshotFor('peer_fp');
    expect(late.endpoints.map((endpoint) => '${endpoint.host}:${endpoint.port}').toList(), ['192.168.1.20:53317']);
    expect(late.version, greaterThan(empty.version));

    // Re-applying the same table is not a change and does not notify again.
    bridge.onDeviceTableChanged({'PEER_FP': _lanDevice(fingerprint: 'PEER_FP')});
    await Future<void>.delayed(Duration.zero);
    expect(notified, ['PEER_FP']);

    // Address change invalidates the version again.
    bridge.onDeviceTableChanged({
      'PEER_FP': _lanDevice(fingerprint: 'PEER_FP', channels: const [HttpChannel(host: '192.168.1.44', port: 53344, https: true)]),
    });
    await Future<void>.delayed(Duration.zero);
    expect(notified, ['PEER_FP', 'PEER_FP']);
    final moved = bridge.lanEndpointSource.snapshotFor('PEER_FP');
    expect(moved.version, greaterThan(late.version));
    expect(moved.endpoints.map((endpoint) => '${endpoint.host}:${endpoint.port}').toList(), ['192.168.1.44:53344', '192.168.1.20:53317']);

    // Restricted peer hints are added to the probe set with a new version.
    bridge.updatePeerLanHints('PEER_FP', const [NearbyLanEndpoint(host: '192.168.1.21', port: 53318)]);
    await Future<void>.delayed(Duration.zero);
    final hinted = bridge.lanEndpointSource.snapshotFor('PEER_FP');
    expect(hinted.version, greaterThan(moved.version));
    expect(hinted.endpoints.map((endpoint) => '${endpoint.host}:${endpoint.port}').toList(), contains('192.168.1.21:53318'));
    expect(notified, ['PEER_FP', 'PEER_FP', 'PEER_FP']);
  });
}
