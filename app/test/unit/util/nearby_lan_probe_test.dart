import 'dart:async';
import 'dart:io';

import 'package:localsend_app/util/nearby/nearby_lan_probe.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:test/test.dart';

const _security = StoredSecurityContext(
  privateKey: 'not-a-key',
  publicKey: 'not-a-key',
  certificate: 'not-a-cert',
  certificateHash: 'AABBCC',
);

void main() {
  test('classifies certificate mismatch, timeout, HTTP status and transport errors separately', () {
    final mismatch = classifyNearbyLanProbeFailure(error: const HandshakeException('bad cert'), certificateMismatch: true);
    expect(mismatch.reachable, isFalse);
    expect(mismatch.failure, NearbyFailure.identityMismatch);

    final tls = classifyNearbyLanProbeFailure(error: const HandshakeException('tls failed'));
    expect(tls.failure, NearbyFailure.identityMismatch);

    final timeout = classifyNearbyLanProbeFailure(error: TimeoutException('slow'));
    expect(timeout.failure, NearbyFailure.timeout);

    final http = classifyNearbyLanProbeFailure(error: StateError('unused'), httpStatus: 503);
    expect(http.failure, NearbyFailure.linkFailed);
    expect(http.httpStatus, 503);

    final transport = classifyNearbyLanProbeFailure(error: const SocketException('refused'));
    expect(transport.failure, NearbyFailure.linkFailed);
    expect(transport.httpStatus, isNull);
  });

  test('invalid probe input returns a classified failure instead of throwing', () async {
    const probe = PinnedHttpsInfoProbe();
    final result = await probe.probeDetailed(
      fingerprint: 'AABBCC',
      host: '',
      port: 53317,
      localContext: _security,
    );
    expect(result.reachable, isFalse);
    expect(result.failure, NearbyFailure.linkFailed);
    expect(await probe.probe(fingerprint: 'AABBCC', host: '', port: 53317, localContext: _security), isFalse);
  });

  test('unloadable client identity and refused connections never report reachable', () async {
    const probe = PinnedHttpsInfoProbe();
    final noCert = await probe.probeDetailed(
      fingerprint: 'AABBCC',
      host: '127.0.0.1',
      port: 1,
      localContext: _security,
    );
    expect(noCert.reachable, isFalse);
    expect(noCert.failure, isNotNull);
  });
}
