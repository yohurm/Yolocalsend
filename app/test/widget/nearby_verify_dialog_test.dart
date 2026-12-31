import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/pages/nearby/nearby_verify_dialog.dart';
import 'package:localsend_app/pages/verify_page.dart';
import 'package:localsend_app/provider/network/nearby_actions.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_isolates/model/stored_security_context.dart';
import 'package:refena_flutter/refena_flutter.dart';

class _FakePersistence extends Fake implements PersistenceService {}

class _TestSecurityService extends SecurityService {
  _TestSecurityService(this._context) : super(_FakePersistence());

  final StoredSecurityContext _context;

  @override
  StoredSecurityContext init() => _context;
}

class _RecordingActions implements NearbyActions {
  final List<String> calls = [];

  @override
  Future<void> startScan({required int durationMs}) async {
    calls.add('startScan:$durationMs');
  }

  @override
  Future<void> stopScan() async {
    calls.add('stopScan');
  }

  @override
  Future<void> setAdvertising(bool enabled) async {
    calls.add('setAdvertising:$enabled');
  }

  @override
  Future<void> selectCandidate(NearbyUiCandidate candidate) async {
    calls.add('selectCandidate:${candidate.candidateId}');
  }

  @override
  Future<void> cancelAttempt(String attemptId) async {
    calls.add('cancelAttempt:$attemptId');
  }

  @override
  Future<void> confirmVerification({
    required String attemptId,
    required String peerFingerprint,
    required bool rememberDevice,
  }) async {
    calls.add('confirmVerification:$attemptId:$peerFingerprint:$rememberDevice');
  }

  @override
  Future<void> rejectVerification({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    calls.add('rejectVerification:$attemptId:$peerFingerprint');
  }

  @override
  Future<void> rememberDevice({
    required String attemptId,
    required String peerFingerprint,
  }) async {
    calls.add('rememberDevice:$attemptId:$peerFingerprint');
  }

  @override
  Future<NearbyUiPlatformStatus?> refreshPlatformStatus({List<String>? requestCapabilities}) async {
    calls.add('refreshPlatformStatus');
    return null;
  }

  @override
  Future<void> openSettings() async {
    calls.add('openSettings');
  }

  @override
  Future<void> setForeground(bool foreground) async {
    calls.add('setForeground:$foreground');
  }
}

const _testSecurity = StoredSecurityContext(
  privateKey: 'private',
  publicKey: 'public',
  certificate: 'cert',
  certificateHash: 'LOCAL_FP',
);

void main() {
  const localFingerprint = 'LOCAL_FINGERPRINT_A';
  const peerFingerprint = 'PEER_FINGERPRINT_B';
  const expectedCombined = 'LOCAL_FINGERPRINT_APEER_FINGERPRINT_B';

  Future<void> pumpDialog(
    WidgetTester tester, {
    String peer = peerFingerprint,
    FutureOr<void> Function(bool remember)? onConfirm,
    FutureOr<void> Function()? onReject,
  }) async {
    await tester.binding.setSurfaceSize(const Size(900, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: NearbyVerifyDialog(
              request: NearbyVerificationRequest(
                attemptId: 'attempt-1',
                peerFingerprint: peer,
                marker: 'AB12',
                displayName: 'Bob Phone',
              ),
              localFingerprint: localFingerprint,
              onConfirm: onConfirm ?? (_) {},
              onReject: onReject ?? () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('binds attempt marker/name and shows shared icon sequence and fingerprint text', (tester) async {
    await pumpDialog(tester);

    expect(find.text(t.nearby.verify.title), findsOneWidget);
    expect(find.text(t.nearby.verify.subtitle), findsOneWidget);
    expect(find.text('Bob Phone'), findsOneWidget);
    expect(find.text(t.nearby.verify.attempt(marker: 'AB12')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-verify-dialog-attempt-1')), findsOneWidget);

    final verifyWidget = tester.widget<VerifyWidget>(find.byType(VerifyWidget));
    expect(verifyWidget.mode, VerifyMode.icons);
    expect(verifyWidget.fingerprint.combined, expectedCombined);
    expect(verifyWidget.fingerprint.icons, hasLength(16));
    expect(
      find.descendant(of: find.byType(VerifyWidget), matching: find.byType(Icon)),
      findsNWidgets(16),
    );

    await tester.tap(find.text(t.nearby.verify.text));
    await tester.pumpAndSettle();
    final updated = tester.widget<VerifyWidget>(find.byType(VerifyWidget));
    expect(updated.mode, VerifyMode.text);
    final selectable = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(selectable.data, expectedCombined);
  });

  testWidgets('confirm and reject callbacks work; remember is passed through', (tester) async {
    final confirmed = <bool>[];
    var rejected = 0;
    await pumpDialog(
      tester,
      onConfirm: confirmed.add,
      onReject: () => rejected++,
    );

    // Initial confirm without remember.
    await tester.tap(find.byKey(const ValueKey('nearby-verify-confirm')));
    await tester.pumpAndSettle();
    expect(confirmed, [false]);
    expect(rejected, 0);

    await pumpDialog(
      tester,
      onConfirm: confirmed.add,
      onReject: () => rejected++,
    );
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-verify-remember')),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pump();
    final checkbox = tester.widget<Checkbox>(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-verify-remember')),
        matching: find.byType(Checkbox),
      ),
    );
    expect(checkbox.value, isTrue);
    await tester.tap(find.byKey(const ValueKey('nearby-verify-confirm')));
    await tester.pumpAndSettle();
    expect(confirmed, [false, true]);
    expect(rejected, 0);

    await pumpDialog(
      tester,
      onConfirm: confirmed.add,
      onReject: () => rejected++,
    );
    await tester.tap(find.byKey(const ValueKey('nearby-verify-reject')));
    await tester.pumpAndSettle();
    expect(rejected, 1);
    expect(confirmed, [false, true]);
  });

  testWidgets('waits for a peer certificate before allowing confirmation', (tester) async {
    final confirmed = <bool>[];
    await pumpDialog(
      tester,
      peer: '',
      onConfirm: confirmed.add,
    );

    expect(find.text(t.nearby.verify.waiting), findsOneWidget);
    final button = tester.widget<ElevatedButton>(find.byKey(const ValueKey('nearby-verify-confirm')));
    expect(button.onPressed, isNull);
    await tester.tap(find.byKey(const ValueKey('nearby-verify-confirm')));
    await tester.pump();
    expect(confirmed, isEmpty);
  });

  test('fromAttempt copies the attempt binding and marker', () {
    final bytes = List<int>.generate(16, (index) => index);
    bytes[14] = 0xa1;
    bytes[15] = 0xb2;
    final rid = base64Url.encode(bytes).replaceAll('=', '');
    final attempt = NearbyUiAttempt(
      attemptId: 'attempt-xyz',
      candidateId: 'c1',
      rid: rid,
      peerFingerprint: 'PEER',
      phase: NearbyUiPhase.verifying,
    );
    final request = NearbyVerificationRequest.fromAttempt(attempt, displayName: 'Desk');
    expect(request.attemptId, 'attempt-xyz');
    expect(request.peerFingerprint, 'PEER');
    expect(request.marker, 'A1B2');
    expect(request.displayName, 'Desk');
    expect(request.hasPeerFingerprint, isTrue);
  });

  group('shared showNearbyVerificationDialogForAttempt', () {
    setUp(debugResetNearbyVerificationDialogs);

    late _RecordingActions actions;
    late RefenaContainer container;

    void seedVerifying({String peerFingerprint = 'PEERFP'}) {
      container
          .notifier(nearbyProvider)
          .applySnapshot(
            NearbyUiSnapshot(
              nowMs: 1000,
              candidates: const [
                NearbyUiCandidate(
                  candidateId: 'c1',
                  rid: 'AAECAwQFBgcICQoLDA0SNA',
                  displayName: 'Bob Phone',
                  roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
                  capabilities: kNearbyUiCapDirect,
                  marker: 'A1B2',
                ),
              ],
              attempt: NearbyUiAttempt(
                attemptId: 'att-1',
                candidateId: 'c1',
                rid: 'AAECAwQFBgcICQoLDA0SNA',
                peerFingerprint: peerFingerprint,
                phase: NearbyUiPhase.verifying,
                localRole: kNearbyUiRoleSend,
              ),
            ),
          );
    }

    Future<void> pumpHost(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      actions = _RecordingActions();
      container = RefenaContainer(
        overrides: [
          nearbyActionsProvider.overrideWithValue(actions),
          nearbyProvider.overrideWithNotifier((ref) => NearbyUiController(clock: () => 1000, tickInterval: null)),
          securityProvider.overrideWithNotifier((ref) => _TestSecurityService(_testSecurity)),
        ],
      );
      addTearDown(container.disposeContainer);
      seedVerifying();
      await tester.pumpWidget(
        RefenaScope.withContainer(
          container: container,
          ownsContainer: false,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const ValueKey('open-verify'),
                  onPressed: () {
                    unawaited(
                      showNearbyVerificationDialogForAttempt(
                        context,
                        attemptId: 'att-1',
                        peerFingerprint: 'PEERFP',
                        marker: 'A1B2',
                      ),
                    );
                    unawaited(
                      showNearbyVerificationDialogForAttempt(
                        context,
                        attemptId: 'att-1',
                        peerFingerprint: 'peerfp',
                        marker: 'A1B2',
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('deduplicates by attemptId + peerFingerprint and confirms only on user confirmation', (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byKey(const ValueKey('open-verify')));
      await tester.pumpAndSettle();

      expect(find.byType(NearbyVerifyDialog), findsOneWidget);
      expect(find.text('Bob Phone'), findsOneWidget);
      expect(actions.calls, isEmpty);

      final verifyWidget = tester.widget<VerifyWidget>(find.byType(VerifyWidget));
      expect(verifyWidget.fingerprint.combined, 'LOCAL_FPPEERFP');

      await tester.tap(find.byKey(const ValueKey('nearby-verify-confirm')));
      await tester.pumpAndSettle();
      expect(actions.calls, ['confirmVerification:att-1:PEERFP:false']);
      expect(find.byType(NearbyVerifyDialog), findsNothing);

      // The marker is removed after closing, so the dialog can be opened again.
      await tester.tap(find.byKey(const ValueKey('open-verify')));
      await tester.pumpAndSettle();
      expect(find.byType(NearbyVerifyDialog), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('nearby-verify-reject')));
      await tester.pumpAndSettle();
      expect(actions.calls, [
        'confirmVerification:att-1:PEERFP:false',
        'rejectVerification:att-1:PEERFP',
      ]);
    });

    testWidgets('forwards remember choice and ignores mismatched attempts', (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byKey(const ValueKey('open-verify')));
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('nearby-verify-remember')),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('nearby-verify-confirm')));
      await tester.pumpAndSettle();
      expect(actions.calls, [
        'confirmVerification:att-1:PEERFP:true',
        'rememberDevice:att-1:PEERFP',
      ]);

      // A non-matching peer fingerprint never opens a dialog or acts.
      actions.calls.clear();
      final context = tester.element(find.byKey(const ValueKey('open-verify')));
      await showNearbyVerificationDialogForAttempt(
        context,
        attemptId: 'att-1',
        peerFingerprint: 'OTHER_FP',
      );
      await tester.pumpAndSettle();
      expect(find.byType(NearbyVerifyDialog), findsNothing);
      expect(actions.calls, isEmpty);
    });

    testWidgets('dismissing or invalidating the attempt never confirms', (tester) async {
      await pumpHost(tester);
      await tester.tap(find.byKey(const ValueKey('open-verify')));
      await tester.pumpAndSettle();

      // Dismiss the route (back / barrier equivalent) without choosing.
      Navigator.of(tester.element(find.byType(NearbyVerifyDialog))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(NearbyVerifyDialog), findsNothing);
      expect(actions.calls, isEmpty);

      // Reopen, then move the attempt to linking: dialog closes silently.
      await tester.tap(find.byKey(const ValueKey('open-verify')));
      await tester.pumpAndSettle();
      expect(find.byType(NearbyVerifyDialog), findsOneWidget);
      container
          .notifier(nearbyProvider)
          .applySnapshot(
            const NearbyUiSnapshot(
              nowMs: 1000,
              attempt: NearbyUiAttempt(
                attemptId: 'att-1',
                candidateId: 'c1',
                rid: 'AAECAwQFBgcICQoLDA0SNA',
                peerFingerprint: 'PEERFP',
                phase: NearbyUiPhase.linking,
              ),
            ),
          );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.byType(NearbyVerifyDialog), findsNothing);
      expect(actions.calls, isEmpty);
    });
  });
}
