import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_actions.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/widget/nearby/nearby_lifecycle_listener.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _RecordingActions implements NearbyActions {
  final List<String> calls = [];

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
    calls.add('refreshPlatformStatus');
    return null;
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

void main() {
  testWidgets('paused/hidden/detached report background once; inactive is ignored; resumed reports foreground once', (tester) async {
    final actions = _RecordingActions();
    final container = RefenaContainer(
      overrides: [
        nearbyActionsProvider.overrideWithValue(actions),
        nearbyProvider.overrideWithNotifier((ref) => NearbyUiController(clock: () => 1000, tickInterval: null)),
      ],
    );
    addTearDown(container.disposeContainer);

    await tester.pumpWidget(
      RefenaScope.withContainer(
        container: container,
        ownsContainer: false,
        child: const Directionality(
          textDirection: TextDirection.ltr,
          child: NearbyLifecycleListener(),
        ),
      ),
    );
    await tester.pump();
    expect(actions.calls, isEmpty);

    // A permission dialog or notification shade pull is `inactive` only.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(actions.calls, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(actions.calls, ['setForeground:false']);

    // Hidden/detached following paused are duplicates.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    expect(actions.calls, ['setForeground:false']);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(actions.calls, ['setForeground:false', 'setForeground:true', 'startScan:15000']);

    // Repeated resumed callbacks do not restart anything.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(actions.calls, ['setForeground:false', 'setForeground:true', 'startScan:15000']);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(actions.calls.last, 'setForeground:false');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
  });
}
