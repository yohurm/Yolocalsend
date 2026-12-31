import 'dart:convert';

import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/model/state/nearby_devices_state.dart';
import 'package:localsend_app/pages/tabs/send_tab_vm.dart';
import 'package:localsend_app/provider/favorites_provider.dart';
import 'package:localsend_app/provider/logging/discovery_logs_provider.dart';
import 'package:localsend_app/provider/network/nearby_actions.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/provider/selection/selected_sending_files_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakeActions implements NearbyActions {
  final calls = <String>[];
  NearbyUiPlatformStatus? status;

  @override
  Future<void> startScan({required int durationMs}) async {
    calls.add('startScan:$durationMs');
  }

  @override
  Future<void> stopScan() async {
    calls.add('stopScan');
  }

  @override
  Future<void> setAdvertising(bool enabled) async {
    calls.add('setAdvertising:$enabled');
  }

  @override
  Future<void> selectCandidate(NearbyUiCandidate candidate) async {
    calls.add('selectCandidate:${candidate.candidateId}');
  }

  @override
  Future<void> cancelAttempt(String attemptId) async {
    calls.add('cancelAttempt:$attemptId');
  }

  @override
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    required bool rememberDevice,
  }) async {
    calls.add('confirmVerification:$attemptId:$peerFingerprint:$rememberDevice');
  }

  @override
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    calls.add('rejectVerification:$attemptId:$peerFingerprint');
  }

  @override
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    calls.add('rememberDevice:$attemptId:$peerFingerprint');
  }

  @override
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities}) async {
    calls.add(requestCapabilities == null ? 'refreshPlatformStatus' : 'refreshPlatformStatus:${requestCapabilities.join(",")}');
    return status;
  }

  @override
  Future<void> openSettings() async {
    calls.add('openSettings');
  }

  @override
  Future<void> setForeground(bool foreground) async {
    calls.add('setForeground:$foreground');
  }
}

class _FakeIsolateController extends Fake implements IsolateController {}

class _ThrowingStopActions extends _FakeActions {
  @override
  Future<void> stopScan() async {
    calls.add('stopScan');
    throw StateError('bridge unavailable');
  }

  @override
  Future<void> setAdvertising(bool enabled) async {
    calls.add('setAdvertising:$enabled');
    throw StateError('bridge unavailable');
  }
}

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

const _sendableCandidate = NearbyUiCandidate(
  candidateId: 'cand-1',
  rid: 'AAECAwQFBgcICQoLDA0SNA',
  displayName: 'Desk Phone',
  roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
  capabilities: kNearbyUiCapDirect,
  marker: 'A1B2',
);

const _sendOnlyCandidate = NearbyUiCandidate(
  candidateId: 'cand-2',
  rid: 'AAECAwQFBgcICQoLDA0SNA',
  roles: kNearbyUiRoleSend,
  capabilities: kNearbyUiCapDirect,
  marker: 'C3D4',
);

Device _lanDevice() {
  return const Device(
    signalingId: null,
    ip: '192.168.1.20',
    version: '2.2',
    port: 53317,
    https: true,
    fingerprint: 'lan-fp',
    alias: 'LAN Phone',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: [],
  );
}

void main() {
  late _FakeActions actions;
  late int now;
  late RefenaContainer container;

  RefenaContainer createContainer({NearbyDevicesState? lanState}) {
    return RefenaContainer(
      overrides: [
        nearbyActionsProvider.overrideWithValue(actions),
        nearbyProvider.overrideWithNotifier((ref) => NearbyUiController(clock: () => now, tickInterval: null)),
        nearbyDevicesProvider.overrideWithNotifier(
          (_) => _NearbyDevicesService(
            lanState ??
                const NearbyDevicesState(
                  runningFavoriteScan: false,
                  runningIps: {},
                  devices: {},
                  signalingDevices: {},
                ),
          ),
        ),
      ],
    );
  }

  setUp(() {
    actions = _FakeActions();
    now = 1000000;
    container = createContainer();
  });

  test('startScan opens a 15 second window and invokes the action', () async {
    final controller = container.notifier(nearbyProvider);
    expect(container.read(nearbyProvider).actionsBound, isTrue);

    await controller.startScan();

    // The UI forwards the intent and never fabricates a scan window before the
    // coordinator snapshot confirms it.
    var state = container.read(nearbyProvider);
    expect(state.scanActive, isFalse);
    expect(state.snapshot.scanDeadlineMs, isNull);
    expect(actions.calls, ['startScan:15000']);

    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    state = container.read(nearbyProvider);
    expect(state.scanActive, isTrue);
    expect(state.scanRemainingMs, kNearbyScanDurationMs);
    expect(state.snapshot.scanDeadlineMs, now + kNearbyScanDurationMs);
  });

  test('refreshScan stops the old window before starting a new generation', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.startScan();
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    final oldDeadline = container.read(nearbyProvider).snapshot.scanDeadlineMs;

    now += 2000;
    await controller.refreshScan();

    controller.applySnapshot(
      NearbyUiSnapshot(
        generation: 1,
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    final state = container.read(nearbyProvider);
    expect(state.snapshot.generation, 1);
    expect(state.snapshot.scanDeadlineMs, greaterThan(oldDeadline!));
    expect(state.scanRemainingMs, kNearbyScanDurationMs);
    expect(actions.calls, ['startScan:15000', 'stopScan', 'startScan:15000']);
  });

  test('stopScan keeps the authoritative snapshot until the coordinator confirms', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.startScan();
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    await controller.stopScan();

    var state = container.read(nearbyProvider);
    // No optimistic local clear: a failed stop is not hidden and the
    // countdown still derives from the last coordinator snapshot.
    expect(state.scanActive, isTrue);
    expect(state.scanRemainingMs, kNearbyScanDurationMs);
    expect(state.snapshot.scanDeadlineMs, now + kNearbyScanDurationMs);
    expect(actions.calls, ['startScan:15000', 'stopScan']);

    controller.applySnapshot(NearbyUiSnapshot(nowMs: now, scanDeadlineMs: null));
    state = container.read(nearbyProvider);
    expect(state.scanActive, isFalse);
    expect(state.scanRemainingMs, 0);
    expect(state.snapshot.scanDeadlineMs, isNull);
  });

  test('failed stopScan and setAdvertising intents never clear authoritative state', () async {
    final failing = _ThrowingStopActions();
    final failingContainer = RefenaContainer(
      overrides: [
        nearbyActionsProvider.overrideWithValue(failing),
        nearbyProvider.overrideWithNotifier((ref) => NearbyUiController(clock: () => now, tickInterval: null)),
      ],
    );
    addTearDown(failingContainer.disposeContainer);
    final controller = failingContainer.notifier(nearbyProvider);
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
        advertising: true,
        advertiseDeadlineMs: now + kNearbyVisibilityDurationMs,
      ),
    );
    await controller.stopScan();
    await controller.setAdvertising(false);
    final state = failingContainer.read(nearbyProvider);
    expect(state.scanActive, isTrue);
    expect(state.snapshot.scanDeadlineMs, now + kNearbyScanDurationMs);
    expect(state.advertisingActive, isTrue);
    expect(state.snapshot.advertiseDeadlineMs, now + kNearbyVisibilityDurationMs);
    expect(failing.calls, ['stopScan', 'setAdvertising:false']);
  });

  test('tick expires scan and visibility windows and notifies actions once', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.startScan();
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    await controller.setAdvertising(true);
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
        advertising: true,
        advertiseDeadlineMs: now + kNearbyVisibilityDurationMs,
      ),
    );

    var state = container.read(nearbyProvider);
    expect(state.advertisingActive, isTrue);
    expect(state.advertiseRemainingMs, kNearbyVisibilityDurationMs);

    now += kNearbyScanDurationMs + 1;
    controller.tick();
    state = container.read(nearbyProvider);
    expect(state.scanActive, isFalse);
    expect(state.scanRemainingMs, 0);
    expect(actions.calls.where((call) => call == 'stopScan'), hasLength(1));

    controller.tick();
    expect(actions.calls.where((call) => call == 'stopScan'), hasLength(1));

    // A visibility window started at the same time has not expired yet.
    expect(state.advertisingActive, isTrue);
    now += kNearbyVisibilityDurationMs + 1;
    controller.tick();
    state = container.read(nearbyProvider);
    expect(state.advertisingActive, isFalse);
    expect(state.advertisingExpired, isTrue);
    expect(actions.calls.where((call) => call == 'setAdvertising:false'), hasLength(1));

    controller.tick();
    expect(actions.calls.where((call) => call == 'setAdvertising:false'), hasLength(1));
  });

  test('setAdvertising off waits for the coordinator snapshot before clearing the marker', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.setAdvertising(true);
    expect(container.read(nearbyProvider).advertisingActive, isFalse);
    controller.applySnapshot(
      NearbyUiSnapshot(
        advertising: true,
        advertiseDeadlineMs: now + 50000,
        advertisingRid: 'AAECAwQFBgcICQoLDA0SNA',
        nowMs: now,
      ),
    );
    expect(container.read(nearbyProvider).advertisingMarker, isNotEmpty);

    await controller.setAdvertising(false);
    var state = container.read(nearbyProvider);
    // Still authoritative until the coordinator publishes the stop.
    expect(state.advertisingActive, isTrue);
    expect(state.advertisingMarker, isNotEmpty);
    expect(state.snapshot.advertiseDeadlineMs, now + 50000);
    expect(actions.calls, ['setAdvertising:true', 'setAdvertising:false']);

    controller.applySnapshot(
      NearbyUiSnapshot(
        advertising: false,
        advertiseDeadlineMs: null,
        advertisingRid: null,
        nowMs: now,
      ),
    );
    state = container.read(nearbyProvider);
    expect(state.advertisingActive, isFalse);
    expect(state.snapshot.advertiseDeadlineMs, isNull);
    expect(state.snapshot.advertisingRid, isNull);
    expect(state.snapshot.advertising, isFalse);
  });

  test('selectCandidate forwards sendable candidates and guards the rest', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.selectCandidate(_sendableCandidate);
    await controller.selectCandidate(_sendOnlyCandidate);
    expect(actions.calls, ['selectCandidate:cand-1']);

    controller.applySnapshot(
      const NearbyUiSnapshot(
        attempt: NearbyUiAttempt(
          attemptId: 'attempt-1',
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          phase: NearbyUiPhase.controlConnecting,
        ),
      ),
    );
    await controller.selectCandidate(_sendableCandidate);
    expect(actions.calls, ['selectCandidate:cand-1']);
  });

  test('verification actions bind attempt, peer fingerprint and remember intent', () async {
    final controller = container.notifier(nearbyProvider);
    controller.applySnapshot(
      const NearbyUiSnapshot(
        attempt: NearbyUiAttempt(
          attemptId: 'attempt-1',
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.verifying,
        ),
      ),
    );

    await controller.confirmCurrentVerification(rememberDevice: true);
    expect(actions.calls, [
      'confirmVerification:attempt-1:PEERFP:true',
      'rememberDevice:attempt-1:PEERFP',
    ]);

    actions.calls.clear();
    await controller.confirmCurrentVerification();
    expect(actions.calls, ['confirmVerification:attempt-1:PEERFP:false']);

    actions.calls.clear();
    await controller.rejectCurrentVerification();
    expect(actions.calls, ['rejectVerification:attempt-1:PEERFP']);

    actions.calls.clear();
    await controller.rememberCurrentDevice();
    expect(actions.calls, ['rememberDevice:attempt-1:PEERFP']);

    actions.calls.clear();
    await controller.cancelAttempt();
    expect(actions.calls, ['cancelAttempt:attempt-1']);
  });

  test('refreshPlatformStatus applies availability and blocks scans when unavailable', () async {
    actions.status = const NearbyUiPlatformStatus(
      available: false,
      failure: NearbyUiFailure.permissionDenied,
      canOpenSettings: true,
      localCapabilities: kNearbyUiCapDirect,
    );
    final controller = container.notifier(nearbyProvider);
    final result = await controller.refreshPlatformStatus();

    expect(result, isNotNull);
    var state = container.read(nearbyProvider);
    expect(state.unavailable, isTrue);
    expect(state.platformFailure, NearbyUiFailure.permissionDenied);
    expect(state.canOpenSettings, isTrue);
    expect(state.localCapabilities, kNearbyUiCapDirect);
    expect(actions.calls, ['refreshPlatformStatus']);

    // Even if a stale snapshot still contains a deadline, an unavailable
    // platform must never render "searching" or "visible".
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
        advertising: true,
        advertiseDeadlineMs: now + kNearbyVisibilityDurationMs,
      ),
    );
    expect(container.read(nearbyProvider).scanActive, isFalse);
    expect(container.read(nearbyProvider).advertisingActive, isFalse);

    // User intents are still forwarded; the runtime asks for permissions and
    // emits a fresh capabilities event.
    await controller.startScan();
    await controller.refreshScan();
    expect(actions.calls, ['refreshPlatformStatus', 'startScan:15000', 'stopScan', 'startScan:15000']);
    expect(container.read(nearbyProvider).scanActive, isFalse);

    actions.status = const NearbyUiPlatformStatus(available: true, localCapabilities: kNearbyUiCapDirect);
    await controller.refreshPlatformStatus();
    state = container.read(nearbyProvider);
    expect(state.unavailable, isFalse);
    controller.applySnapshot(NearbyUiSnapshot(nowMs: now));
    await controller.startScan();
    expect(actions.calls.last, 'startScan:15000');
    expect(container.read(nearbyProvider).scanActive, isFalse);
  });

  test('platform status exposes per-capability failures and permission requests', () async {
    actions.status = const NearbyUiPlatformStatus(
      available: false,
      failure: NearbyUiFailure.permissionDenied,
      canOpenSettings: true,
      localCapabilities: 0,
      capabilityFailures: {
        'bleScan': NearbyUiFailure.permissionDenied,
        'direct': NearbyUiFailure.unsupported,
      },
    );
    final controller = container.notifier(nearbyProvider);
    await controller.refreshPlatformStatus();
    var state = container.read(nearbyProvider);
    expect(state.capabilityFailures, {
      'bleScan': NearbyUiFailure.permissionDenied,
      'direct': NearbyUiFailure.unsupported,
    });

    actions.calls.clear();
    actions.status = const NearbyUiPlatformStatus(available: true, localCapabilities: kNearbyUiCapDirect);
    final status = await controller.requestPermissions();
    expect(status?.available, isTrue);
    expect(actions.calls, ['refreshPlatformStatus:bleScan,gattClient,awareControl,awareData,direct']);
    state = container.read(nearbyProvider);
    expect(state.unavailable, isFalse);
    expect(state.capabilityFailures, isEmpty);

    actions.calls.clear();
    await controller.requestPermissions(capabilities: kNearbyReceiveRequestCapabilities);
    expect(actions.calls, ['refreshPlatformStatus:bleAdvertise,gattServer,awareControl,awareData,direct,hostHotspot,joinHotspot']);
  });

  test('selectCandidate accepts a LAN-reachable candidate without wireless data paths', () async {
    const lanOnly = NearbyUiCandidate(
      candidateId: 'lan-1',
      rid: 'AAECAwQFBgcICQoLDA0SNA',
      displayName: 'LAN Phone',
      roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
      capabilities: kNearbyUiCapGattControl,
      marker: 'A1B2',
      lanReachable: true,
    );
    final controller = container.notifier(nearbyProvider);
    await controller.selectCandidate(lanOnly);
    expect(actions.calls, ['selectCandidate:lan-1']);
  });

  test('lifecycle transitions deduplicate foreground actions and keep a valid scan window', () async {
    final controller = container.notifier(nearbyProvider);
    await controller.setForeground(false);
    await controller.setForeground(false);
    expect(actions.calls, ['setForeground:false']);

    await controller.setForeground(true);
    await controller.setForeground(true);
    expect(actions.calls, ['setForeground:false', 'setForeground:true']);

    actions.calls.clear();
    await controller.setForeground(false);
    await controller.onForegroundResumed();
    // Resumed forwards foreground=true and starts a fresh scan when none is
    // active (there is no valid snapshot window here).
    expect(actions.calls, ['setForeground:false', 'setForeground:true', 'startScan:15000']);

    actions.calls.clear();
    controller.applySnapshot(
      NearbyUiSnapshot(
        nowMs: now,
        scanDeadlineMs: now + kNearbyScanDurationMs,
      ),
    );
    await controller.setForeground(false);
    await controller.onForegroundResumed();
    // A still-valid scan window is not restarted blindly.
    expect(actions.calls, ['setForeground:false', 'setForeground:true']);
  });

  test('openSettings forwards to the bound actions', () async {
    await container.notifier(nearbyProvider).openSettings();
    expect(actions.calls, ['openSettings']);
  });

  test('SendTabInitAction starts nearby search even when LAN devices exist', () async {
    final lanState = NearbyDevicesState(
      runningFavoriteScan: false,
      runningIps: const {},
      devices: {'lan-fp': _lanDevice()},
      signalingDevices: const {},
    );
    final lanContainer = createContainer(lanState: lanState);

    await lanContainer.global.dispatchAsync(SendTabInitAction(null));

    final nearby = lanContainer.read(nearbyProvider);
    expect(nearby.scanActive, isFalse);
    expect(actions.calls, contains('startScan:15000'));
    // Existing LAN device state is untouched.
    expect(lanContainer.read(nearbyDevicesProvider).devices.keys, ['lan-fp']);
  });

  test('nearby scan, refresh and snapshot updates keep selected files intact', () async {
    final controller = container.notifier(nearbyProvider);
    container.redux(selectedSendingFilesProvider).dispatch(AddMessageAction(message: 'keep-me'));
    final before = List.of(container.read(selectedSendingFilesProvider));
    expect(before, hasLength(1));

    await controller.startScan();
    now += 1000;
    await controller.refreshScan();
    controller.applySnapshot(
      const NearbyUiSnapshot(
        candidates: [_sendableCandidate],
        nowMs: 1001000,
      ),
    );
    await controller.selectCandidate(_sendableCandidate);
    await controller.stopScan();

    final after = container.read(selectedSendingFilesProvider);
    expect(after, hasLength(1));
    expect(after.single.name, before.single.name);
    expect(utf8.decode(after.single.bytes!), 'keep-me');
    // Candidates never leak into the LAN device store.
    expect(container.read(nearbyDevicesProvider).devices, isEmpty);
    expect(container.read(nearbyDevicesProvider).allDevices, isEmpty);
  });

  test('applySnapshot switches to the coordinator time base', () {
    final controller = container.notifier(nearbyProvider);
    controller.applySnapshot(
      const NearbyUiSnapshot(
        nowMs: 5000,
        scanDeadlineMs: 20000,
        candidates: [_sendableCandidate],
      ),
    );

    var state = container.read(nearbyProvider);
    expect(state.nowMs, 5000);
    expect(state.scanRemainingMs, 15000);
    expect(state.scanActive, isTrue);

    now += 16000; // wall clock advances 16s, coordinator time follows the offset
    controller.tick();
    state = container.read(nearbyProvider);
    expect(state.nowMs, 21000);
    expect(state.scanRemainingMs, 0);
    expect(state.scanActive, isFalse);
  });

  test('cancelAttempt without an attempt is a safe no-op', () async {
    await container.notifier(nearbyProvider).cancelAttempt();
    await container.notifier(nearbyProvider).confirmCurrentVerification();
    await container.notifier(nearbyProvider).rejectCurrentVerification();
    await container.notifier(nearbyProvider).rememberCurrentDevice();
    expect(actions.calls, isEmpty);
  });

  test('default no-op actions keep the controller safe without a bridge', () async {
    final plain = RefenaContainer(
      overrides: [
        nearbyProvider.overrideWithNotifier((ref) => NearbyUiController(clock: () => now, tickInterval: null)),
      ],
    );
    final controller = plain.notifier(nearbyProvider);
    expect(plain.read(nearbyProvider).actionsBound, isFalse);
    await controller.startScan();
    await controller.refreshScan();
    await controller.setAdvertising(true);
    await controller.selectCandidate(_sendableCandidate);
    await controller.confirmCurrentVerification(rememberDevice: true);
    await controller.rejectCurrentVerification();
    await controller.rememberCurrentDevice();
    await controller.openSettings();
    await controller.refreshPlatformStatus();
    expect(plain.read(nearbyProvider).scanActive, isFalse);
  });

  test('local confirmation shows waiting for peer and survives background/foreground and snapshot replay', () async {
    final controller = container.notifier(nearbyProvider);
    const verifying = NearbyUiSnapshot(
      nowMs: 1000000,
      candidates: [_sendableCandidate],
      attempt: NearbyUiAttempt(
        attemptId: 'att-confirm',
        candidateId: 'cand-1',
        rid: 'AAECAwQFBgcICQoLDA0SNA',
        peerFingerprint: 'PEERFP',
        phase: NearbyUiPhase.verifying,
        localRole: kNearbyUiRoleSend,
      ),
    );
    controller.applySnapshot(verifying);
    expect(container.read(nearbyProvider).waitingForPeerConfirmation, isFalse);

    await controller.confirmCurrentVerification();
    expect(actions.calls, contains('confirmVerification:att-confirm:PEERFP:false'));
    var state = container.read(nearbyProvider);
    expect(state.waitingForPeerConfirmation, isTrue);

    // Background and resume keep the pending peer confirmation visible.
    await controller.setForeground(false);
    await controller.onForegroundResumed();
    state = container.read(nearbyProvider);
    expect(state.waitingForPeerConfirmation, isTrue);

    // Snapshot replays without confirmation flags still use the local hint.
    controller.applySnapshot(verifying);
    expect(container.read(nearbyProvider).waitingForPeerConfirmation, isTrue);

    // Once the coordinator reports both sides confirmed, waiting ends.
    controller.applySnapshot(
      const NearbyUiSnapshot(
        nowMs: 1000000,
        attempt: NearbyUiAttempt(
          attemptId: 'att-confirm',
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.verifying,
          localConfirmed: true,
          remoteConfirmed: true,
          bothConfirmed: true,
        ),
      ),
    );
    expect(container.read(nearbyProvider).waitingForPeerConfirmation, isFalse);
  });

  test('user rejection maps to rejected while a real permission failure stays permissionDenied', () async {
    final controller = container.notifier(nearbyProvider);
    const attemptId = 'att-reject';
    controller.applySnapshot(
      const NearbyUiSnapshot(
        candidates: [_sendableCandidate],
        attempt: NearbyUiAttempt(
          attemptId: attemptId,
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.verifying,
        ),
      ),
    );
    await controller.rejectCurrentVerification();
    expect(actions.calls, contains('rejectVerification:$attemptId:PEERFP'));

    // Legacy coordinator reports a user rejection as permissionDenied.
    controller.applySnapshot(
      const NearbyUiSnapshot(
        attempt: NearbyUiAttempt(
          attemptId: attemptId,
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.failed,
          failure: NearbyUiFailure.permissionDenied,
        ),
      ),
    );
    expect(container.read(nearbyProvider).activeFailure, NearbyUiFailure.rejected);

    controller.applySnapshot(
      const NearbyUiSnapshot(
        attempt: NearbyUiAttempt(
          attemptId: 'att-permission',
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.failed,
          failure: NearbyUiFailure.permissionDenied,
        ),
      ),
    );
    expect(container.read(nearbyProvider).activeFailure, NearbyUiFailure.permissionDenied);
  });

  test('retrying the current attempt selects the same candidate directly and clears its local hints', () async {
    final controller = container.notifier(nearbyProvider);
    controller.applySnapshot(
      const NearbyUiSnapshot(
        candidates: [_sendableCandidate],
        attempt: NearbyUiAttempt(
          attemptId: 'att-retry',
          candidateId: 'cand-1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: 'PEERFP',
          phase: NearbyUiPhase.linking,
          path: NearbyUiPath.hotspot,
          hotspotHostRole: kNearbyUiRoleReceive,
        ),
      ),
    );
    await controller.retryCurrentAttempt();
    expect(actions.calls, ['selectCandidate:cand-1']);
  });
}
