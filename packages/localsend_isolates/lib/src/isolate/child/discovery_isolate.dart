import 'dart:async';

import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/discovery_event.dart';
import 'package:localsend_isolates/src/isolate/child/main.dart';
import 'package:localsend_isolates/src/isolate/dto/send_to_isolate_data.dart';
import 'package:localsend_isolates/src/nearby/nearby_coordinator_host.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';
import 'package:localsend_isolates/src/task/discovery/discovery.dart';
import 'package:typed_isolates/typed_isolates.dart';

sealed class DiscoveryTask {}

/// A result sent from the discovery isolate to the main isolate,
/// routed to the task that requested it.
sealed class DiscoveryResult {}

/// An event of the running discovery, emitted on the [DiscoveryListenTask]
/// stream.
class DiscoveryEventResult implements DiscoveryResult {
  final DiscoveryEvent event;

  DiscoveryEventResult({
    required this.event,
  });
}

/// The retained observations of one stored device, answering a
/// [DiscoveryDeviceLogsTask].
class DiscoveryDeviceLogsResult implements DiscoveryResult {
  final List<DeviceLog> logs;

  DiscoveryDeviceLogsResult({
    required this.logs,
  });
}

/// One ordered coordinator update, emitted on the [NearbyListenTask] stream.
///
/// The parent runtime consumes the effects; the app consumes the snapshot.
class NearbyDiscoveryUpdateResult implements DiscoveryResult {
  final NearbyHostUpdate update;

  NearbyDiscoveryUpdateResult({required this.update});
}

/// Starts the discovery and streams its events: every confirmed device whose
/// state changed, and every device that was only heard announcing itself.
/// The stream never completes; it survives [DiscoveryRestartTask]s.
class DiscoveryListenTask implements DiscoveryTask {}

/// Sends an announcement to all devices on all network interfaces.
/// They will respond by registering with this device's HTTP server.
class DiscoveryAnnouncementTask implements DiscoveryTask {}

/// Restarts the discovery, e.g. after the port or the network settings changed.
class DiscoveryRestartTask implements DiscoveryTask {}

/// Scans the subnet of one network interface over HTTP.
/// Completes (without events) when the scan is finished; the found devices
/// arrive on the [DiscoveryListenTask] stream.
class DiscoverySubnetScanTask implements DiscoveryTask {
  final String networkInterface;
  final int port;
  final bool https;

  DiscoverySubnetScanTask({
    required this.networkInterface,
    required this.port,
    required this.https,
  });
}

/// Discovers devices in stages, cheapest first: announcement and favorite
/// probes right away, a subnet scan only when nothing was confirmed within
/// the grace period.
/// Completes (without events) when every stage has finished; the found
/// devices arrive on the [DiscoveryListenTask] stream.
class DiscoveryStagedScanTask implements DiscoveryTask {
  final List<(String, int)> favorites;
  final List<String> networkInterfaces;
  final int port;
  final bool https;
  final Duration grace;

  DiscoveryStagedScanTask({
    required this.favorites,
    required this.networkInterfaces,
    required this.port,
    required this.https,
    required this.grace,
  });
}

/// Feeds a device that reached this device's HTTP server into the store, e.g.
/// one that registered. Only the inbound direction of its address is
/// confirmed. The device comes back on the [DiscoveryListenTask] stream.
class DiscoveryObserveInboundTask implements DiscoveryTask {
  final Device device;

  DiscoveryObserveInboundTask({
    required this.device,
  });
}

/// Records the outcome of a request the application itself sent to a stored
/// device over [channel]: without an [error] the device was reached, with one
/// it could not be reached at all. The device comes back on the
/// [DiscoveryListenTask] stream.
class DiscoveryReportOutboundTask implements DiscoveryTask {
  final String fingerprint;
  final HttpChannel channel;
  final String? error;

  DiscoveryReportOutboundTask({
    required this.fingerprint,
    required this.channel,
    required this.error,
  });
}

/// Fetches the retained observations of a stored device, oldest first.
/// Answered with one [DiscoveryDeviceLogsResult]; the logs are empty when
/// the fingerprint is unknown.
class DiscoveryDeviceLogsTask implements DiscoveryTask {
  final String fingerprint;

  DiscoveryDeviceLogsTask({
    required this.fingerprint,
  });
}

/// Starts the nearby coordinator host and streams every coordinator update
/// (initial snapshot, applied events and timer ticks) until the isolate ends.
///
/// This stream is independent of [DiscoveryListenTask]: failures or
/// cancellation of LAN discovery never terminate nearby updates and vice versa.
class NearbyListenTask implements DiscoveryTask {}

/// Applies one coordinator event. The resulting update is delivered over the
/// [NearbyListenTask] stream before this task completes.
class NearbyApplyEventTask implements DiscoveryTask {
  final NearbyEvent event;

  NearbyApplyEventTask({required this.event});
}

/// Updates local roles/capabilities/paths and/or the trust snapshot.
class NearbyHostConfigureTask implements DiscoveryTask {
  final NearbyHostConfig config;

  NearbyHostConfigureTask({required this.config});
}

/// Replaces the remembered fingerprint set without changing the coordinator
/// instance.
class NearbyTrustUpdateTask implements DiscoveryTask {
  final Set<String> rememberedFingerprints;
  final Map<String, String> rememberedFingerprintByCandidate;

  NearbyTrustUpdateTask({
    required this.rememberedFingerprints,
    this.rememberedFingerprintByCandidate = const <String, String>{},
  });
}

/// Evaluates coordinator deadlines immediately. Normally the host timer does
/// this itself; exposed for deterministic tests and lifecycle hooks.
class NearbyTickTask implements DiscoveryTask {}

/// Recreates the coordinator after an identity/server reset.
class NearbyHostResetTask implements DiscoveryTask {}

Future<void> setupDiscoveryIsolate(
  Stream<SendToIsolateData<IsolateTask<DiscoveryTask>>> receiveFromMain,
  void Function(IsolateTaskStreamResult<DiscoveryResult>) sendToMain,
  InitialData initialData,
) async {
  final nearbyHost = NearbyCoordinatorHost();

  await setupChildIsolateHelper(
    debugLabel: 'DiscoveryIsolate',
    receiveFromMain: receiveFromMain,
    sendToMain: sendToMain,
    initialData: initialData,
    handler: (ref, task) async {
      switch (task.data) {
        case DiscoveryListenTask():
          await for (final event in ref.read(discoveryProvider).startListener()) {
            sendToMain(
              IsolateTaskStreamResult.event(
                id: task.id,
                data: DiscoveryEventResult(event: event),
              ),
            );
          }
          return;
        case DiscoveryAnnouncementTask():
          await ref.read(discoveryProvider).sendAnnouncement();
          break;
        case DiscoveryRestartTask():
          ref.read(discoveryProvider).restartListener();
          break;
        case DiscoverySubnetScanTask data:
          await ref
              .read(discoveryProvider)
              .scanSubnet(
                networkInterface: data.networkInterface,
                port: data.port,
                https: data.https,
              );
          break;
        case DiscoveryStagedScanTask data:
          await ref
              .read(discoveryProvider)
              .discoverStaged(
                favorites: data.favorites,
                networkInterfaces: data.networkInterfaces,
                port: data.port,
                https: data.https,
                grace: data.grace,
              );
          break;
        case DiscoveryObserveInboundTask data:
          await ref.read(discoveryProvider).observeInbound(data.device);
          break;
        case DiscoveryReportOutboundTask data:
          await ref.read(discoveryProvider).reportOutbound(data.fingerprint, data.channel, error: data.error);
          break;
        case DiscoveryDeviceLogsTask data:
          final logs = await ref.read(discoveryProvider).deviceLogs(data.fingerprint);
          sendToMain(
            IsolateTaskStreamResult.event(
              id: task.id,
              data: DiscoveryDeviceLogsResult(logs: logs),
            ),
          );
          break;
        case NearbyListenTask():
          sendToMain(
            IsolateTaskStreamResult.event(
              id: task.id,
              data: NearbyDiscoveryUpdateResult(
                update: NearbyHostUpdate(
                  sequence: nearbyHost.sequence,
                  snapshot: nearbyHost.snapshot,
                  effects: const [],
                ),
              ),
            ),
          );
          final subscription = nearbyHost.updates.listen((update) {
            sendToMain(
              IsolateTaskStreamResult.event(
                id: task.id,
                data: NearbyDiscoveryUpdateResult(update: update),
              ),
            );
          });
          await subscription.asFuture<void>();
          return;
        case NearbyApplyEventTask data:
          nearbyHost.apply(data.event);
          break;
        case NearbyHostConfigureTask data:
          nearbyHost.configure(data.config);
          break;
        case NearbyTrustUpdateTask data:
          nearbyHost.updateTrust(
            rememberedFingerprints: data.rememberedFingerprints,
            rememberedFingerprintByCandidate: data.rememberedFingerprintByCandidate,
          );
          break;
        case NearbyTickTask():
          nearbyHost.tick();
          break;
        case NearbyHostResetTask():
          nearbyHost.reset();
          break;
      }
      sendToMain(
        IsolateTaskStreamResult.done(
          id: task.id,
        ),
      );
    },
  );
}
