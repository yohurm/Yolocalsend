import 'dart:async';

import 'package:localsend_isolates/src/isolate/child/discovery_isolate.dart';
import 'package:localsend_isolates/src/isolate/dto/send_to_isolate_data.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/nearby_host_messages.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';
import 'package:typed_isolates/id.dart';
import 'package:typed_isolates/typed_isolates.dart';

/// Real [NearbyDiscoveryPort] over the existing discovery isolate connector.
class IsolateNearbyDiscoveryPort implements NearbyDiscoveryPort {
  final IsolateConnector<IsolateTaskStreamResult<DiscoveryResult>, SendToIsolateData<IsolateTask<DiscoveryTask>>> _connector;
  final StreamController<NearbyHostUpdate> _updates = StreamController<NearbyHostUpdate>.broadcast(sync: true);
  StreamSubscription<DiscoveryResult>? _listenSubscription;
  bool _started = false;
  bool _disposed = false;

  IsolateNearbyDiscoveryPort(this._connector);

  @override
  Stream<NearbyHostUpdate> get updates => _updates.stream;

  @override
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    final listenId = IdProvider.instance.getNextId();
    _listenSubscription = _connector.convertResponseToStream(taskId: listenId).listen(
      (result) {
        if (result is NearbyDiscoveryUpdateResult && !_updates.isClosed) {
          _updates.add(result.update);
        }
      },
      onError: (Object _, StackTrace _) {},
    );
    _connector.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask<DiscoveryTask>(id: listenId, data: NearbyListenTask()),
      ),
    );
  }

  Future<void> _send(DiscoveryTask task) async {
    final taskId = IdProvider.instance.getNextId();
    final done = _connector.convertResponseToStream(taskId: taskId).drain<void>();
    _connector.sendToIsolate(
      SendToIsolateData(
        syncState: null,
        data: IsolateTask<DiscoveryTask>(id: taskId, data: task),
      ),
    );
    await done;
  }

  @override
  Future<void> configure(NearbyHostConfig config) => _send(NearbyHostConfigureTask(config: config));

  @override
  Future<void> apply(NearbyEvent event) => _send(NearbyApplyEventTask(event: event));

  @override
  Future<void> updateTrust({
    required Set<String> rememberedFingerprints,
    Map<String, String> rememberedFingerprintByCandidate = const <String, String>{},
  }) {
    return _send(
      NearbyTrustUpdateTask(
        rememberedFingerprints: rememberedFingerprints,
        rememberedFingerprintByCandidate: rememberedFingerprintByCandidate,
      ),
    );
  }

  @override
  Future<void> tick() => _send(NearbyTickTask());

  @override
  Future<void> reset() => _send(NearbyHostResetTask());

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _listenSubscription?.cancel();
    _listenSubscription = null;
    if (!_updates.isClosed) {
      await _updates.close();
    }
  }
}
