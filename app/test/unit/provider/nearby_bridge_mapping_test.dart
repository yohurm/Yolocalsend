import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_bridge_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:test/test.dart';

void main() {
  test('maps runtime platform capabilities to the UI platform status', () {
    final status = mapNearbyCapabilitiesToUiStatus(
      const NearbyPlatformCapabilitiesEvent(
        available: false,
        localRoles: kRoleSend,
        localCapabilities: kCapDirect,
        availablePaths: [NearbyPath.direct],
        failure: NearbyFailure.permissionDenied,
      ),
    );
    expect(status.available, isFalse);
    expect(status.failure, NearbyUiFailure.permissionDenied);
    expect(status.canOpenSettings, isTrue);
    expect(status.localRoles, kRoleSend);
    expect(status.localCapabilities, kCapDirect);
  });

  test('available capabilities do not offer the settings entry', () {
    final status = mapNearbyCapabilitiesToUiStatus(
      const NearbyPlatformCapabilitiesEvent(
        available: true,
        localRoles: kRoleSend | kRoleReceive,
        localCapabilities: kCapGattControl,
        availablePaths: [NearbyPath.lan],
      ),
    );
    expect(status.available, isTrue);
    expect(status.failure, isNull);
    expect(status.canOpenSettings, isFalse);
    expect(status.localRoles, kRoleSend | kRoleReceive);
    expect(status.localCapabilities, kCapGattControl);
  });
}
