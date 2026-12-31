import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/persistence/trusted_nearby_peer.dart';
import 'package:localsend_app/provider/network/nearby_trust_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/widget/nearby/nearby_trusted_devices_card.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistence extends Fake implements PersistenceService {
  List<TrustedNearbyPeer> peers;

  _FakePersistence(this.peers);

  @override
  List<TrustedNearbyPeer> getTrustedNearbyPeers() => List<TrustedNearbyPeer>.of(peers);

  @override
  Future<void> setTrustedNearbyPeers(List<TrustedNearbyPeer> value) async {
    peers = List<TrustedNearbyPeer>.of(value);
  }
}

class _SyncState extends Fake implements SyncState {}

String _formatTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

void main() {
  final laptop = TrustedNearbyPeer(
    fingerprint: 'AABBCCDDEEFF0011',
    displayName: 'Laptop',
    confirmedAt: DateTime.utc(2026, 1, 2, 3, 4),
  );
  final unnamed = TrustedNearbyPeer(
    fingerprint: '1122334455667788',
    confirmedAt: DateTime.utc(2026, 2, 3, 4, 5),
  );

  testWidgets('renders remembered peers with prefix, time and single-device revoke confirmation', (tester) async {
    final revoked = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: NearbyTrustedDevicesCard(
              peers: [laptop, unnamed],
              onRevoke: (peer) async => revoked.add(peer.fingerprint),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(t.nearby.trusted.title), findsOneWidget);
    expect(find.text('Laptop'), findsOneWidget);
    expect(find.text(t.nearby.trusted.unnamed), findsOneWidget);
    expect(find.text(t.nearby.trusted.fingerprintPrefix(prefix: 'AABBCCDD')), findsOneWidget);
    expect(find.text(t.nearby.trusted.fingerprintPrefix(prefix: '11223344')), findsOneWidget);
    expect(find.text(t.nearby.trusted.confirmedAt(time: _formatTime(laptop.confirmedAt))), findsOneWidget);
    expect(find.text(t.nearby.trusted.confirmedAt(time: _formatTime(unnamed.confirmedAt))), findsOneWidget);
    // Full fingerprints are not rendered.
    expect(find.textContaining(laptop.fingerprint), findsNothing);
    expect(find.textContaining(unnamed.fingerprint), findsNothing);

    // Cancel keeps the record.
    await tester.tap(find.byKey(ValueKey('nearby-trusted-revoke-${laptop.fingerprint}')));
    await tester.pumpAndSettle();
    expect(find.text(t.nearby.trusted.revokeTitle), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-trusted-cancel-revoke')));
    await tester.pumpAndSettle();
    expect(revoked, isEmpty);

    // Confirm revokes only that device.
    await tester.tap(find.byKey(ValueKey('nearby-trusted-revoke-${laptop.fingerprint}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nearby-trusted-confirm-revoke')));
    await tester.pumpAndSettle();
    expect(revoked, [laptop.fingerprint]);
  });

  testWidgets('empty list renders nothing', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NearbyTrustedDevicesCard(
            peers: const [],
            onRevoke: (_) async {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('nearby-trusted-devices')), findsNothing);
  });

  testWidgets('section revokes through nearbyTrustProvider and updates the list', (tester) async {
    final persistence = _FakePersistence([laptop, unnamed]);
    final container = RefenaContainer(
      overrides: [
        persistenceProvider.overrideWithValue(persistence),
        parentIsolateProvider.overrideWithReducer(
          notifier: (_) => IsolateController(initialState: ParentIsolateState.initial(_SyncState())),
          reducer: {
            IsolateNearbyTrustUpdateAction: null,
            IsolateNearbyTrustRevokedAction: null,
          },
        ),
      ],
    );
    addTearDown(container.disposeContainer);

    await tester.pumpWidget(
      RefenaScope.withContainer(
        container: container,
        ownsContainer: false,
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: NearbyTrustedDevicesSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('nearby-trusted-${laptop.fingerprint}')), findsOneWidget);
    expect(find.byKey(ValueKey('nearby-trusted-${unnamed.fingerprint}')), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('nearby-trusted-revoke-${laptop.fingerprint}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nearby-trusted-confirm-revoke')));
    await tester.pumpAndSettle();

    expect(persistence.peers.map((peer) => peer.fingerprint), [unnamed.fingerprint]);
    expect(container.read(nearbyTrustProvider).map((peer) => peer.fingerprint), [unnamed.fingerprint]);
    expect(find.byKey(ValueKey('nearby-trusted-${laptop.fingerprint}')), findsNothing);
    expect(find.byKey(ValueKey('nearby-trusted-${unnamed.fingerprint}')), findsOneWidget);
  });
}
