import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';

String nearbyFailureLabel(NearbyUiFailure failure) {
  return switch (failure) {
    NearbyUiFailure.unsupported => t.nearby.failures.unsupported,
    NearbyUiFailure.busy => t.nearby.failures.busy,
    NearbyUiFailure.timeout => t.nearby.failures.timeout,
    NearbyUiFailure.permissionDenied => t.nearby.failures.permissionDenied,
    NearbyUiFailure.disabled => t.nearby.failures.disabled,
    NearbyUiFailure.identityMismatch => t.nearby.failures.identityMismatch,
    NearbyUiFailure.noSharedPath => t.nearby.failures.noSharedPath,
    NearbyUiFailure.linkFailed => t.nearby.failures.linkFailed,
    NearbyUiFailure.bindFailed => t.nearby.failures.bindFailed,
    NearbyUiFailure.cancelled => t.nearby.failures.cancelled,
    NearbyUiFailure.protocolError => t.nearby.failures.protocolError,
    NearbyUiFailure.networkUnavailable => t.nearby.failures.networkUnavailable,
    NearbyUiFailure.rejected => t.nearby.failures.rejected,
    NearbyUiFailure.systemNetworkUnavailable => t.nearby.failures.systemNetworkUnavailable,
  };
}

String nearbyRecoveryLabel(NearbyUiFailure failure) {
  return switch (failure) {
    NearbyUiFailure.unsupported => t.nearby.send.recovery.unsupported,
    NearbyUiFailure.busy => t.nearby.send.recovery.busy,
    NearbyUiFailure.timeout => t.nearby.send.recovery.timeout,
    NearbyUiFailure.permissionDenied => t.nearby.send.recovery.permissionDenied,
    NearbyUiFailure.disabled => t.nearby.send.recovery.disabled,
    NearbyUiFailure.identityMismatch => t.nearby.send.recovery.identityMismatch,
    NearbyUiFailure.noSharedPath => t.nearby.send.recovery.noSharedPath,
    NearbyUiFailure.linkFailed => t.nearby.send.recovery.linkFailed,
    NearbyUiFailure.bindFailed => t.nearby.send.recovery.bindFailed,
    NearbyUiFailure.cancelled => t.nearby.send.recovery.cancelled,
    NearbyUiFailure.protocolError => t.nearby.send.recovery.protocolError,
    NearbyUiFailure.networkUnavailable => t.nearby.send.recovery.networkUnavailable,
    NearbyUiFailure.rejected => t.nearby.send.recovery.rejected,
    NearbyUiFailure.systemNetworkUnavailable => t.nearby.send.recovery.systemNetworkUnavailable,
  };
}

String nearbySourceLabel(NearbyUiSource source) {
  return switch (source) {
    NearbyUiSource.ble => t.nearby.send.sources.ble,
    NearbyUiSource.aware => t.nearby.send.sources.aware,
    NearbyUiSource.direct => t.nearby.send.sources.direct,
    NearbyUiSource.appleP2p => t.nearby.send.sources.appleP2p,
  };
}

String nearbyPathLabel(NearbyUiPath path) {
  return switch (path) {
    NearbyUiPath.lan => t.nearby.send.paths.lan,
    NearbyUiPath.aware => t.nearby.send.paths.aware,
    NearbyUiPath.direct => t.nearby.send.paths.direct,
    NearbyUiPath.appleP2p => t.nearby.send.paths.appleP2p,
    NearbyUiPath.hotspot => t.nearby.send.paths.hotspot,
  };
}

String nearbyPhaseLabel(NearbyUiPhase phase) {
  return switch (phase) {
    NearbyUiPhase.discovered => t.nearby.send.phases.discovered,
    NearbyUiPhase.controlConnecting => t.nearby.send.phases.controlConnecting,
    NearbyUiPhase.verifying => t.nearby.send.phases.verifying,
    NearbyUiPhase.linking => t.nearby.send.phases.linking,
    NearbyUiPhase.binding => t.nearby.send.phases.binding,
    NearbyUiPhase.ready => t.nearby.send.phases.ready,
    NearbyUiPhase.failed => t.nearby.send.phases.failed,
  };
}

String nearbyUnavailableReasonLabel(NearbyUiUnavailableReason reason) {
  return switch (reason) {
    NearbyUiUnavailableReason.localCannotSend => t.nearby.send.unavailableReasons.localCannotSend,
    NearbyUiUnavailableReason.notReceiving => t.nearby.send.unavailableReasons.notReceiving,
    NearbyUiUnavailableReason.noDataPath => t.nearby.send.unavailableReasons.noDataPath,
    NearbyUiUnavailableReason.localMissingPath => t.nearby.send.unavailableReasons.localMissingPath,
  };
}

/// Localized label for a native capability name (as used in
/// `capabilityFailures`). Unknown future names fall back to the raw key.
String nearbyCapabilityLabel(String capability) {
  return switch (capability) {
    'bleAdvertise' => t.nearby.capabilities.bleAdvertise,
    'bleScan' => t.nearby.capabilities.bleScan,
    'gattServer' => t.nearby.capabilities.gattServer,
    'gattClient' => t.nearby.capabilities.gattClient,
    'awareControl' => t.nearby.capabilities.awareControl,
    'awareData' => t.nearby.capabilities.awareData,
    'direct' => t.nearby.capabilities.direct,
    'appleP2p' => t.nearby.capabilities.appleP2p,
    'hostHotspot' => t.nearby.capabilities.hostHotspot,
    'joinHotspot' => t.nearby.capabilities.joinHotspot,
    'managedStream' => t.nearby.capabilities.managedStream,
    _ => capability,
  };
}
