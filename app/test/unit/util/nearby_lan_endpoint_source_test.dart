import 'package:localsend_app/util/nearby/nearby_lan_endpoint_source.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:test/test.dart';

Device _device({
  String fingerprint = 'PEER_FP',
  String ip = '192.168.1.20',
  int port = 53317,
  bool https = true,
  List<DeviceChannel>? channels,
}) {
  return Device(
    signalingId: null,
    ip: ip,
    version: '2.2',
    port: port,
    https: https,
    fingerprint: fingerprint,
    alias: 'Peer',
    deviceModel: 'Pixel',
    deviceType: DeviceType.mobile,
    download: false,
    channels: channels ?? const [],
  );
}

List<String> _signatures(List<NearbyLanEndpoint> endpoints) => endpoints.map((e) => '${e.host}:${e.port}').toList();

void main() {
  test('late HTTPS endpoint for the same fingerprint bumps the version and invalidates the empty snapshot', () {
    final source = NearbyLanEndpointSource();
    expect(source.updateFromDevices(const {}), isEmpty);
    final before = source.snapshotFor('PEER_FP');
    expect(before.endpoints, isEmpty);
    expect(before.version, 0);

    final changed = source.updateFromDevices({
      'PEER_FP': _device(
        ip: '192.168.1.20',
        channels: const [HttpChannel(host: '192.168.1.21', port: 53318, https: true)],
      ),
    });
    expect(changed, ['PEER_FP']);
    final after = source.snapshotFor('peer_fp');
    expect(_signatures(after.endpoints), ['192.168.1.21:53318', '192.168.1.20:53317']);
    expect(after.version, greaterThan(before.version));
    expect(after.signature, contains('${after.version}:'));
    expect(after.signature, isNot(before.signature));

    // Re-applying the same table does not bump the version again.
    expect(source.updateFromDevices({'PEER_FP': _device(ip: '192.168.1.20', channels: const [HttpChannel(host: '192.168.1.21', port: 53318, https: true)])}), isEmpty);
    expect(source.snapshotFor('PEER_FP').version, after.version);
  });

  test('address change bumps the version; unrelated fingerprint changes do not', () {
    final source = NearbyLanEndpointSource();
    source.updateFromDevices({'PEER_FP': _device(ip: '192.168.1.20')});
    final version = source.snapshotFor('PEER_FP').version;

    final unrelated = source.updateFromDevices({
      'PEER_FP': _device(ip: '192.168.1.20'),
      'OTHER_FP': _device(fingerprint: 'OTHER_FP', ip: '192.168.1.99'),
    });
    expect(unrelated, ['OTHER_FP']);
    expect(source.snapshotFor('PEER_FP').version, version);

    final moved = source.updateFromDevices({
      'PEER_FP': _device(ip: '192.168.1.30', port: 53319),
      'OTHER_FP': _device(fingerprint: 'OTHER_FP', ip: '192.168.1.99'),
    });
    expect(moved, ['PEER_FP']);
    final snapshot = source.snapshotFor('PEER_FP');
    expect(snapshot.version, greaterThan(version));
    expect(_signatures(snapshot.endpoints), ['192.168.1.30:53319']);
  });

  test('filters non-HTTPS channels, invalid ports and duplicates', () {
    final source = NearbyLanEndpointSource();
    source.updateFromDevices({
      'PEER_FP': _device(
        https: false,
        ip: '192.168.1.20',
        port: 53317,
        channels: const [
          HttpChannel(host: '192.168.1.20', port: 53317, https: false),
          HttpChannel(host: '192.168.1.21', port: 53318, https: true),
          HttpChannel(host: '192.168.1.21', port: 53318, https: true),
          HttpChannel(host: ' ', port: 53318, https: true),
          HttpChannel(host: '192.168.1.22', port: 0, https: true),
        ],
      ),
    });
    expect(_signatures(source.snapshotFor('PEER_FP').endpoints), ['192.168.1.21:53318']);
  });

  test('restricted peer address hints are validated, versioned and never enter the device table', () {
    final source = NearbyLanEndpointSource();
    source.updateFromDevices({'PEER_FP': _device(ip: '192.168.1.20')});
    final before = source.snapshotFor('PEER_FP');

    final changed = source.setPeerHints('PEER_FP', const [
      NearbyLanEndpoint(host: '192.168.1.21', port: 53318),
      NearbyLanEndpoint(host: 'fe80::1', port: 53318),
      NearbyLanEndpoint(host: '127.0.0.1', port: 53317),
      NearbyLanEndpoint(host: '::1', port: 53317),
      NearbyLanEndpoint(host: '224.0.0.1', port: 53317),
      NearbyLanEndpoint(host: '255.255.255.255', port: 53317),
      NearbyLanEndpoint(host: 'example.com', port: 53317),
      NearbyLanEndpoint(host: 'https://192.168.1.22', port: 53317),
      NearbyLanEndpoint(host: 'fe80::1%3', port: 53317),
      NearbyLanEndpoint(host: '192.168.1.23', port: 0),
    ]);
    expect(changed, isTrue);
    final after = source.snapshotFor('PEER_FP');
    expect(after.version, greaterThan(before.version));
    expect(_signatures(after.endpoints), ['192.168.1.20:53317', '192.168.1.21:53318', 'fe80::1:53318']);

    // Re-adding the same hints is a no-op; clearing bumps the version.
    expect(
      source.setPeerHints('PEER_FP', const [
        NearbyLanEndpoint(host: '192.168.1.21', port: 53318),
        NearbyLanEndpoint(host: 'fe80::1', port: 53318),
      ]),
      isFalse,
    );
    source.clearPeerHints('PEER_FP');
    final cleared = source.snapshotFor('PEER_FP');
    expect(cleared.version, greaterThan(after.version));
    expect(_signatures(cleared.endpoints), ['192.168.1.20:53317']);
  });

  test('finds devices by fingerprint ignoring hex casing', () {
    final devices = {'aabbcc': _device(fingerprint: 'aabbcc')};
    expect(NearbyLanEndpointSource.deviceForFingerprint(devices, 'AABBCC')?.fingerprint, 'aabbcc');
    expect(NearbyLanEndpointSource.deviceForFingerprint(devices, 'missing'), isNull);
  });
}
