import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_bridge_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:mockito/mockito.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:test/test.dart';

class _FakeSyncState extends Fake implements SyncState {}

class _FakeNearbyRuntime extends Fake implements NearbyRuntime {
  NearbyPlatformCapabilitiesEvent event = _capabilitiesEvent;
  List<String>? requestedCapabilities;

  @override
  Future<void> start() async {}

  @override
  Stream<NearbyRuntimeEvent> get events => const Stream<NearbyRuntimeEvent>.empty();

  @override
  NearbySnapshot get latestSnapshot => const NearbySnapshot.empty();

  @override
  Future<NearbyPlatformCapabilitiesEvent> refreshPlatformCapabilities({List<String>? requestCapabilities}) async {
    requestedCapabilities = requestCapabilities;
    return event;
  }
}

class _TestIsolateController extends IsolateController {
  _TestIsolateController(this.runtime) : super(initialState: ParentIsolateState.initial(_FakeSyncState()));

  final _FakeNearbyRuntime runtime;

  @override
  NearbyRuntime get nearbyRuntime => runtime;
}

const _capabilitiesEvent = NearbyPlatformCapabilitiesEvent(
  available: false,
  localRoles: kRoleSend,
  localCapabilities: 0,
  availablePaths: [NearbyPath.lan],
  failure: NearbyFailure.permissionDenied,
  capabilityFailures: {
    'bleScan': NearbyFailure.permissionDenied,
    'direct': NearbyFailure.unsupported,
  },
);

void main() {
  test('maps capabilityFailures and permission-derived settings entry', () {
    final status = mapNearbyCapabilitiesToUiStatus(_capabilitiesEvent);
    expect(status.available, isFalse);
    expect(status.failure, NearbyUiFailure.permissionDenied);
    expect(status.canOpenSettings, isTrue);
    expect(status.localRoles, kRoleSend);
    expect(status.localCapabilities, 0);
    expect(status.capabilityFailures, {
      'bleScan': NearbyUiFailure.permissionDenied,
      'direct': NearbyUiFailure.unsupported,
    });
  });

  test('per-capability permissionDenied also enables the settings entry', () {
    final status = mapNearbyCapabilitiesToUiStatus(
      const NearbyPlatformCapabilitiesEvent(
        available: false,
        localRoles: kRoleSend,
        localCapabilities: 0,
        availablePaths: [NearbyPath.lan],
        failure: NearbyFailure.networkUnavailable,
        capabilityFailures: {'bleScan': NearbyFailure.permissionDenied},
      ),
    );
    expect(status.failure, NearbyUiFailure.networkUnavailable);
    expect(status.canOpenSettings, isTrue);
    expect(status.capabilityFailures['bleScan'], NearbyUiFailure.permissionDenied);
  });

  test('maps unsupported-only unavailable capabilities without settings entry', () {
    final status = mapNearbyCapabilitiesToUiStatus(
      const NearbyPlatformCapabilitiesEvent(
        available: false,
        localRoles: kRoleSend,
        localCapabilities: 0,
        availablePaths: [NearbyPath.lan],
        failure: NearbyFailure.unsupported,
        capabilityFailures: {'appleP2p': NearbyFailure.unsupported},
      ),
    );
    expect(status.available, isFalse);
    expect(status.failure, NearbyUiFailure.unsupported);
    expect(status.canOpenSettings, isFalse);
    expect(status.capabilityFailures, {'appleP2p': NearbyUiFailure.unsupported});
  });

  test('refresh platform status action carries requested capabilities and clears empty lists', () {
    final action = nearbyRefreshCapabilitiesActionFor(['bleScan', 'bleAdvertise']);
    expect(action.requestCapabilities, ['bleScan', 'bleAdvertise']);

    expect(nearbyRefreshCapabilitiesActionFor(null).requestCapabilities, isNull);
    expect(nearbyRefreshCapabilitiesActionFor(const []).requestCapabilities, isNull);
  });

  test('refreshPlatformStatus returns the mapped status from the parent action', () async {
    final runtime = _FakeNearbyRuntime();
    final container = RefenaContainer(
      overrides: [
        parentIsolateProvider.overrideWithReducer(notifier: (_) => _TestIsolateController(runtime), reducer: {}),
      ],
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(container, actionDispatch: (_) async {}, navigatorContextProvider: () => null);
    addTearDown(bridge.dispose);

    final status = await bridge.actions.refreshPlatformStatus(requestCapabilities: ['bleScan']);
    expect(runtime.requestedCapabilities, ['bleScan']);
    expect(status, isNotNull);
    expect(status!.available, isFalse);
    expect(status.failure, NearbyUiFailure.permissionDenied);
    expect(status.capabilityFailures['bleScan'], NearbyUiFailure.permissionDenied);

    await bridge.actions.refreshPlatformStatus();
    expect(runtime.requestedCapabilities, isNull);
  });

  test('setForeground forwards the value to the parent foreground action', () async {
    final actions = <AsyncReduxAction<IsolateController, ParentIsolateState>>[];
    final container = RefenaContainer();
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: (action) async {
        actions.add(action);
      },
      navigatorContextProvider: () => null,
    );
    addTearDown(bridge.dispose);

    await bridge.actions.setForeground(false);
    await bridge.actions.setForeground(true);
    expect(actions, hasLength(2));
    expect(actions[0], isA<IsolateNearbyForegroundAction>());
    expect((actions[0] as IsolateNearbyForegroundAction).foreground, isFalse);
    expect((actions[1] as IsolateNearbyForegroundAction).foreground, isTrue);
  });

  test('start publishes foreground=true to the parent runtime', () async {
    addTearDown(() {
      NearbyRuntimeHooks.lanEndpointResolver = null;
      NearbyRuntimeHooks.lanProbe = null;
    });
    final actions = <AsyncReduxAction<IsolateController, ParentIsolateState>>[];
    final runtime = _FakeNearbyRuntime();
    final container = RefenaContainer(
      overrides: [
        parentIsolateProvider.overrideWithReducer(notifier: (_) => _TestIsolateController(runtime), reducer: {}),
      ],
    );
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: (action) async {
        actions.add(action);
      },
      navigatorContextProvider: () => null,
    );
    addTearDown(bridge.dispose);

    bridge.start();
    await Future<void>.delayed(Duration.zero);

    final foregroundActions = actions.whereType<IsolateNearbyForegroundAction>().toList();
    expect(foregroundActions, hasLength(1));
    expect(foregroundActions.single.foreground, isTrue);
  });
}
