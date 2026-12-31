import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/rust/api/model.dart' show ProtocolType;
import 'package:localsend_isolates/rust/api/server.dart';
import 'package:localsend_isolates/src/isolate/child/server_isolate.dart';

void main() {
  const info = RegisterDtoV2(
    alias: 'Nearby peer',
    version: '2.2',
    fingerprint: 'CLAIMED',
    port: 53317,
    protocol: ProtocolType.https,
    download: false,
  );

  test('prepareUpload preserves trusted Nearby ingress and LAN ip', () {
    final attemptId = newNearbyId();
    const ingress = RsServerIngress.nearby(
      attemptId: 'attempt-placeholder',
      pathEpoch: 2,
      peerFingerprint: 'PEER-FP',
      leaseId: '9007199254740993',
    );
    final event = RsServerEvent.prepareUpload(
      sessionId: 'session-1',
      ip: '192.168.49.2',
      ingress: const RsServerIngress.nearby(
        attemptId: 'attempt-placeholder',
        pathEpoch: 2,
        peerFingerprint: 'PEER-FP',
        leaseId: '9007199254740993',
      ),
      info: info,
      senderFingerprint: 'CERT-FP',
      files: const {},
    );
    final mapped = mapHttpServerPrepareUploadEvent(event);
    expect(mapped.sessionId, 'session-1');
    expect(mapped.ip, '192.168.49.2');
    expect(mapped.senderFingerprint, 'CERT-FP');
    expect(mapped.info.alias, 'Nearby peer');
    expect(mapped.ingress, isA<RsServerIngress_Nearby>());
    final nearby = mapped.ingress as RsServerIngress_Nearby;
    expect(nearby.attemptId, 'attempt-placeholder');
    expect(nearby.pathEpoch, 2);
    expect(nearby.peerFingerprint, 'PEER-FP');
    expect(nearby.leaseId, '9007199254740993');
    expect(attemptId, isNotEmpty);
    expect(ingress, isA<RsServerIngress_Nearby>());
  });

  test('cancelReceived preserves Nearby ingress and defaults to LAN', () {
    final nearbyEvent = RsServerEvent.cancelReceived(
      ip: '10.0.0.9',
      ingress: const RsServerIngress.nearby(
        attemptId: 'attempt-2',
        pathEpoch: 1,
        peerFingerprint: 'PEER-FP',
        leaseId: '42',
      ),
      sessionId: 'session-2',
    );
    final mappedNearby = mapHttpServerCancelReceivedEvent(nearbyEvent);
    expect(mappedNearby.ip, '10.0.0.9');
    expect(mappedNearby.sessionId, 'session-2');
    expect((mappedNearby.ingress as RsServerIngress_Nearby).leaseId, '42');
    expect((mappedNearby.ingress as RsServerIngress_Nearby).attemptId, 'attempt-2');

    final lanEvent = RsServerEvent.cancelReceived(
      ip: '10.0.0.10',
      ingress: const RsServerIngress.lan(),
      sessionId: 'session-3',
    );
    final mappedLan = mapHttpServerCancelReceivedEvent(lanEvent);
    expect(mappedLan.ingress, isA<RsServerIngress_Lan>());

    // Public event constructors keep backward-compatible LAN defaults.
    final prepare = HttpServerPrepareUploadEvent(
      sessionId: 's',
      ip: '1.2.3.4',
      info: info,
      senderFingerprint: null,
      files: const {},
    );
    expect(prepare.ingress, isA<RsServerIngress_Lan>());
    final cancel = HttpServerCancelReceivedEvent(ip: '1.2.3.4', sessionId: 's');
    expect(cancel.ingress, isA<RsServerIngress_Lan>());
  });
}
