import 'dart:convert';

import 'package:localsend_app/util/nearby/nearby_transfer_helpers.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/rust/api/model.dart' as rust_model;
import 'package:localsend_isolates/rust/api/server.dart' show RegisterDtoV2;
import 'package:test/test.dart';

NearbySessionTarget _target({
  String attemptId = 'attempt-1',
  int? pathEpoch = 2,
  String peerFingerprint = 'AABBCC',
  String leaseId = 'lease-1',
}) {
  return NearbySessionTarget(
    attemptId: attemptId,
    rid: 'AAECAwQFBgcICQoLDA0SNA',
    peerFingerprint: peerFingerprint,
    path: NearbyPath.aware,
    localRole: kRoleSend,
    leaseId: leaseId,
    remoteHost: '192.0.2.1',
    remotePort: 53317,
    reversePort: 53317,
    managedStreamId: null,
    pathEpoch: pathEpoch,
  );
}

void main() {
  group('prepare-upload JSON helper', () {
    rust_model.PrepareUploadRequestDto request({bool withDeviceModel = true}) {
      return rust_model.PrepareUploadRequestDto(
        info: rust_model.RegisterDto(
          alias: 'Sender',
          version: '2.2',
          deviceModel: withDeviceModel ? 'Pixel' : null,
          deviceType: rust_model.DeviceType.mobile,
          token: 'SENDER_FP',
          port: 53317,
          // Even if the local LAN setting is HTTP, the near direct payload
          // advertises HTTPS because the direct transport is mutual TLS.
          protocol: rust_model.ProtocolType.http,
          hasWebInterface: true,
        ),
        files: {
          'file-1': rust_model.FileDto(
            id: 'file-1',
            fileName: 'a.txt',
            size: BigInt.from(123),
            fileType: 'text/plain',
            sha256: 'abc123',
            preview: 'hello',
            metadata: rust_model.FileMetadata(modified: '2026-01-01T00:00:00Z', accessed: '2026-01-02T00:00:00Z'),
          ),
          'file-2': rust_model.FileDto(
            id: 'file-2',
            fileName: 'b.bin',
            size: BigInt.zero,
            fileType: 'application/octet-stream',
          ),
        },
      );
    }

    test('emits core camelCase fields and pins protocol to https', () {
      final json = prepareUploadRequestToJson(request());
      final info = json['info'] as Map<String, dynamic>;
      expect(info, {
        'alias': 'Sender',
        'version': '2.2',
        'deviceModel': 'Pixel',
        'deviceType': 'mobile',
        'fingerprint': 'SENDER_FP',
        'port': 53317,
        'protocol': 'https',
        'download': true,
      });

      final files = json['files'] as Map<String, dynamic>;
      expect(files.keys, ['file-1', 'file-2']);
      expect(files['file-1'], {
        'id': 'file-1',
        'fileName': 'a.txt',
        'size': 123,
        'fileType': 'text/plain',
        'sha256': 'abc123',
        'preview': 'hello',
        'metadata': {'modified': '2026-01-01T00:00:00Z', 'accessed': '2026-01-02T00:00:00Z'},
      });
      expect(files['file-2'], {
        'id': 'file-2',
        'fileName': 'b.bin',
        'size': 0,
        'fileType': 'application/octet-stream',
      });
      expect((files['file-2'] as Map).containsKey('sha256'), isFalse);
      expect((files['file-2'] as Map).containsKey('preview'), isFalse);
      expect((files['file-2'] as Map).containsKey('metadata'), isFalse);
    });

    test('omits null optional fields and round-trips through JSON', () {
      final withNulls = rust_model.PrepareUploadRequestDto(
        info: const rust_model.RegisterDto(
          alias: 'Sender',
          version: '2.2',
          token: 'SENDER_FP',
          port: 53317,
          protocol: rust_model.ProtocolType.https,
          hasWebInterface: false,
        ),
        files: {
          'file-1': rust_model.FileDto(
            id: 'file-1',
            fileName: 'a.txt',
            size: BigInt.zero,
            fileType: 'text/plain',
            metadata: rust_model.FileMetadata(modified: '2026-01-01T00:00:00Z'),
          ),
        },
      );
      final encoded = encodeNearbyPrepareUploadPayload(withNulls);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      final info = decoded['info'] as Map<String, dynamic>;
      expect(info.containsKey('deviceModel'), isFalse);
      expect(info.containsKey('deviceType'), isFalse);
      expect(info['download'], isFalse);
      expect(info['protocol'], 'https');
      final file = (decoded['files'] as Map<String, dynamic>)['file-1'] as Map<String, dynamic>;
      expect(file.containsKey('sha256'), isFalse);
      expect(file.containsKey('preview'), isFalse);
      expect(file['metadata'], {'modified': '2026-01-01T00:00:00Z'});
    });
  });

  group('prepare status mapping', () {
    test('maps 200/204 to success outcomes', () {
      expect(mapNearbyPrepareStatus(200), NearbyPrepareOutcome.ok);
      expect(mapNearbyPrepareStatus(204), NearbyPrepareOutcome.noContent);
    });

    test('maps 401/403/409/429 to the existing send session statuses', () {
      expect(mapNearbyPrepareStatus(401), NearbyPrepareOutcome.invalidPin);
      expect(mapNearbyPrepareStatus(403), NearbyPrepareOutcome.declined);
      expect(mapNearbyPrepareStatus(409), NearbyPrepareOutcome.recipientBusy);
      expect(mapNearbyPrepareStatus(429), NearbyPrepareOutcome.tooManyAttempts);
    });

    test('maps unexpected statuses and transport errors to failed', () {
      expect(mapNearbyPrepareStatus(500), NearbyPrepareOutcome.failed);
      expect(mapNearbyPrepareStatus(418), NearbyPrepareOutcome.failed);
      expect(mapNearbyDirectPrepareError(StateError('tls_error')), NearbyPrepareOutcome.failed);
      expect(mapNearbyDirectPrepareError(Exception('connection_reset')), NearbyPrepareOutcome.failed);
    });

    test('parses the 200 response JSON and rejects malformed payloads', () {
      final parsed = parseNearbyPrepareResponse('{"sessionId":"s1","files":{"f1":"t1","f2":"t2"}}');
      expect(parsed.sessionId, 's1');
      expect(parsed.files, {'f1': 't1', 'f2': 't2'});

      expect(() => parseNearbyPrepareResponse(null), throwsFormatException);
      expect(() => parseNearbyPrepareResponse(''), throwsFormatException);
      expect(() => parseNearbyPrepareResponse('[]'), throwsFormatException);
      expect(() => parseNearbyPrepareResponse('{"sessionId":"s1"}'), throwsFormatException);
      expect(() => parseNearbyPrepareResponse('{"sessionId":"s1","files":{"f1":2}}'), throwsFormatException);
    });
  });

  group('ingress and reverse cancel matching', () {
    test('parses nearby ingress and ignores LAN ingress', () {
      expect(parseNearbyIngress(const RsServerIngress.lan()), isNull);
      final nearby = parseNearbyIngress(
        const RsServerIngress.nearby(
          attemptId: 'attempt-1',
          pathEpoch: 2,
          peerFingerprint: 'AABBCC',
          leaseId: 'lease-1',
        ),
      );
      expect(nearby, isNotNull);
      expect(nearby!.attemptId, 'attempt-1');
      expect(nearby.pathEpoch, 2);
      expect(nearby.peerFingerprint, 'AABBCC');
      expect(nearby.leaseId, 'lease-1');
    });

    test('nearby reverse cancel requires every bound field to match', () {
      bool matches({
        NearbySessionTarget? target,
        String? remoteSessionId = 'remote-1',
        String eventSessionId = 'remote-1',
        String attemptId = 'attempt-1',
        int pathEpoch = 2,
        String peerFingerprint = 'AABBCC',
        String leaseId = 'lease-1',
      }) {
        return matchesNearbyReverseCancel(
          nearbyTarget: target ?? _target(),
          remoteSessionId: remoteSessionId,
          eventSessionId: eventSessionId,
          attemptId: attemptId,
          pathEpoch: pathEpoch,
          peerFingerprint: peerFingerprint,
          leaseId: leaseId,
        );
      }

      expect(matches(), isTrue);
      expect(matches(peerFingerprint: 'aabbcc'), isTrue);
      expect(
        matchesNearbyReverseCancel(
          nearbyTarget: null,
          remoteSessionId: 'remote-1',
          eventSessionId: 'remote-1',
          attemptId: 'attempt-1',
          pathEpoch: 2,
          peerFingerprint: 'AABBCC',
          leaseId: 'lease-1',
        ),
        isFalse,
      );
      // A pending session without remoteSessionId yet still matches on the
      // committed target binding so the cancel can be cached.
      expect(matches(remoteSessionId: null), isTrue);
      expect(matches(remoteSessionId: null, attemptId: 'other'), isFalse);
      expect(matches(remoteSessionId: null, pathEpoch: 3), isFalse);
      expect(matches(remoteSessionId: null, peerFingerprint: 'DDEEFF'), isFalse);
      expect(matches(remoteSessionId: null, leaseId: 'lease-2'), isFalse);
      expect(matches(remoteSessionId: null, eventSessionId: ''), isFalse);
      expect(
        matchesNearbyReverseCancel(
          nearbyTarget: null,
          remoteSessionId: null,
          eventSessionId: 'remote-1',
          attemptId: 'attempt-1',
          pathEpoch: 2,
          peerFingerprint: 'AABBCC',
          leaseId: 'lease-1',
        ),
        isFalse,
      );
      expect(matches(remoteSessionId: 'other'), isFalse);
      expect(matches(eventSessionId: 'other'), isFalse);
      expect(matches(attemptId: 'other'), isFalse);
      expect(matches(pathEpoch: 3), isFalse);
      expect(matches(peerFingerprint: 'DDEEFF'), isFalse);
      expect(matches(leaseId: 'lease-2'), isFalse);
      expect(matches(target: _target(pathEpoch: null), pathEpoch: 1), isFalse);
      expect(matches(target: _target(pathEpoch: null), pathEpoch: 0), isTrue);
    });

    test('LAN reverse cancel matches only LAN sessions with the same IP and session ID', () {
      expect(
        matchesLanReverseCancel(
          remoteSessionId: 'remote-1',
          targetIp: '192.168.1.5',
          isNearbySession: false,
          eventSessionId: 'remote-1',
          eventIp: '192.168.1.5',
        ),
        isTrue,
      );
      // Same IP and session ID must not cancel a nearby session through LAN ingress.
      expect(
        matchesLanReverseCancel(
          remoteSessionId: 'remote-1',
          targetIp: '192.168.1.5',
          isNearbySession: true,
          eventSessionId: 'remote-1',
          eventIp: '192.168.1.5',
        ),
        isFalse,
      );
      expect(
        matchesLanReverseCancel(
          remoteSessionId: 'remote-1',
          targetIp: '192.168.1.5',
          isNearbySession: false,
          eventSessionId: 'remote-1',
          eventIp: '192.168.1.6',
        ),
        isFalse,
      );
      expect(
        matchesLanReverseCancel(
          remoteSessionId: 'remote-1',
          targetIp: '192.168.1.5',
          isNearbySession: false,
          eventSessionId: 'remote-2',
          eventIp: '192.168.1.5',
        ),
        isFalse,
      );
      expect(
        matchesLanReverseCancel(
          remoteSessionId: null,
          targetIp: '192.168.1.5',
          isNearbySession: false,
          eventSessionId: 'remote-1',
          eventIp: '192.168.1.5',
        ),
        isFalse,
      );
      expect(
        matchesLanReverseCancel(
          remoteSessionId: 'remote-1',
          targetIp: null,
          isNearbySession: false,
          eventSessionId: 'remote-1',
          eventIp: '192.168.1.5',
        ),
        isFalse,
      );
    });
  });

  group('receive auto accept policy', () {
    test('nearby always requires manual confirmation', () {
      expect(
        resolveReceiveAutoAccept(
          isNearby: true,
          quickSaveEnabled: true,
          quickSaveFromFavoritesEnabled: true,
          senderIsFavorite: true,
          webUploadAutoAccept: true,
        ),
        isFalse,
      );
    });

    test('LAN keeps quick save, favorites and web upload auto accept', () {
      bool resolve({
        bool quickSave = false,
        bool favorites = false,
        bool isFavorite = false,
        bool webAuto = false,
      }) {
        return resolveReceiveAutoAccept(
          isNearby: false,
          quickSaveEnabled: quickSave,
          quickSaveFromFavoritesEnabled: favorites,
          senderIsFavorite: isFavorite,
          webUploadAutoAccept: webAuto,
        );
      }

      expect(resolve(), isFalse);
      expect(resolve(quickSave: true), isTrue);
      expect(resolve(favorites: true, isFavorite: true), isTrue);
      expect(resolve(favorites: true, isFavorite: false), isFalse);
      expect(resolve(webAuto: true), isTrue);
    });
  });

  group('nearby sender device', () {
    test('does not fabricate an IP and always uses HTTPS', () {
      final device = nearbySenderDevice(
        info: const RegisterDtoV2(
          alias: 'Phone',
          version: '2.2',
          deviceModel: 'Pixel',
          deviceType: rust_model.DeviceType.mobile,
          fingerprint: 'SELF_CLAIMED',
          port: 53317,
          protocol: rust_model.ProtocolType.http,
          download: true,
        ),
        senderFingerprint: 'CERT_FP',
        peerFingerprint: 'PEER_FP',
      );
      expect(device.ip, isNull);
      expect(device.port, 53317);
      expect(device.https, isTrue);
      expect(device.fingerprint, 'CERT_FP');
      expect(device.alias, 'Phone');
      expect(device.deviceModel, 'Pixel');
      expect(device.deviceType, DeviceType.mobile);
      expect(device.download, isTrue);
      expect(device.channels, isEmpty);

      final fallback = nearbySenderDevice(
        info: const RegisterDtoV2(
          alias: 'Phone',
          version: '2.2',
          fingerprint: 'SELF_CLAIMED',
          port: 1,
          protocol: rust_model.ProtocolType.http,
          download: false,
        ),
        senderFingerprint: null,
        peerFingerprint: 'PEER_FP',
      );
      expect(fallback.fingerprint, 'PEER_FP');
      expect(fallback.deviceType, DeviceType.desktop);
    });
  });
}
