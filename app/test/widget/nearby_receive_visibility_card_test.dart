import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/widget/nearby/nearby_receive_visibility_card.dart';

String _ridWithTail(int secondLast, int last) {
  final bytes = List<int>.generate(16, (index) => index);
  bytes[14] = secondLast;
  bytes[15] = last;
  return base64Url.encode(bytes).replaceAll('=', '');
}

NearbyUiState _state({
  NearbyUiSnapshot snapshot = const NearbyUiSnapshot.empty(),
  int nowMs = 100000,
  bool platformStatusKnown = false,
  bool platformAvailable = true,
  NearbyUiFailure? platformFailure,
  bool canOpenSettings = false,
}) {
  return NearbyUiState(
    snapshot: snapshot,
    nowMs: nowMs,
    platformStatusKnown: platformStatusKnown,
    platformAvailable: platformAvailable,
    platformFailure: platformFailure,
    canOpenSettings: canOpenSettings,
  );
}

void main() {
  Future<void> pumpCard(
    WidgetTester tester, {
    required NearbyUiState state,
    VoidCallback? onToggle,
    VoidCallback? onExtend,
    VoidCallback? onOpenSettings,
    VoidCallback? onRequestPermissions,
    VoidCallback? onOpenVerification,
    VoidCallback? onCancelAttempt,
    VoidCallback? onRetryAttempt,
    bool transferring = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: NearbyReceiveVisibilityCard(
              state: state,
              onToggleVisibility: onToggle ?? () {},
              onExtendVisibility: onExtend,
              onOpenSettings: onOpenSettings,
              onRequestPermissions: onRequestPermissions,
              onOpenVerification: onOpenVerification,
              onCancelAttempt: onCancelAttempt,
              onRetryAttempt: onRetryAttempt,
              transferring: transferring,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('off state offers turning visibility on', (tester) async {
    var toggles = 0;
    await pumpCard(tester, state: _state(), onToggle: () => toggles++);

    expect(find.text(t.nearby.receive.title), findsOneWidget);
    expect(find.text(t.nearby.receive.status.idle), findsOneWidget);
    expect(find.text(t.nearby.receive.turnOn), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-visibility-extend')), findsNothing);
    final toggle = tester.widget<Switch>(find.byKey(const ValueKey('nearby-visibility-switch')));
    expect(toggle.value, isFalse);

    await tester.tap(find.byKey(const ValueKey('nearby-visibility-turn-on')));
    await tester.pump();
    expect(toggles, 1);

    await tester.tap(find.byKey(const ValueKey('nearby-visibility-switch')));
    await tester.pump();
    expect(toggles, 2);
  });

  testWidgets('active window shows 120s countdown, public marker and controls', (tester) async {
    var toggles = 0;
    var extensions = 0;
    final rid = _ridWithTail(0xab, 0xcd);
    const now = 1000000;
    final state = _state(
      nowMs: now + 30000,
      snapshot: NearbyUiSnapshot(
        nowMs: now,
        advertising: true,
        advertisingRid: rid,
        advertiseDeadlineMs: now + kNearbyVisibilityDurationMs,
      ),
    );
    await pumpCard(
      tester,
      state: state,
      onToggle: () => toggles++,
      onExtend: () => extensions++,
    );

    final toggle = tester.widget<Switch>(find.byKey(const ValueKey('nearby-visibility-switch')));
    expect(toggle.value, isTrue);
    expect(find.text(t.nearby.remainingSeconds(seconds: 90)), findsOneWidget);
    expect(find.text(t.nearby.receive.marker(marker: 'ABCD')), findsOneWidget);
    expect(find.text(t.nearby.receive.status.advertising), findsOneWidget);
    expect(find.text(t.nearby.receive.extendHint(seconds: 120)), findsOneWidget);
    expect(find.textContaining(rid), findsNothing);

    await tester.tap(find.byKey(const ValueKey('nearby-visibility-extend')));
    await tester.pump();
    expect(extensions, 1);

    await tester.tap(find.byKey(const ValueKey('nearby-visibility-off')));
    await tester.pump();
    expect(toggles, 1);
  });

  testWidgets('active window without rid explains that the marker will appear shortly', (tester) async {
    final state = _state(
      nowMs: 10000,
      snapshot: const NearbyUiSnapshot(
        nowMs: 10000,
        advertising: true,
        advertiseDeadlineMs: 130000,
      ),
    );
    await pumpCard(tester, state: state);
    expect(find.text(t.nearby.receive.markerUnavailable), findsOneWidget);
  });

  testWidgets('expired window shows ended state and allows renewing', (tester) async {
    var toggles = 0;
    final state = _state(
      nowMs: 200000,
      snapshot: const NearbyUiSnapshot(
        nowMs: 200000,
        advertising: true,
        advertiseDeadlineMs: 150000,
      ),
    );
    await pumpCard(tester, state: state, onToggle: () => toggles++);

    expect(find.text(t.nearby.receive.visibleExpired), findsOneWidget);
    expect(find.text(t.nearby.receive.status.idle), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nearby-visibility-turn-on')));
    await tester.pump();
    expect(toggles, 1);
  });

  testWidgets('derives connection state without leaking fingerprints', (tester) async {
    const secret = 'SUPER_SECRET_FINGERPRINT_VALUE';
    final state = _state(
      snapshot: const NearbyUiSnapshot(
        advertising: true,
        advertiseDeadlineMs: 1120000,
        attempt: NearbyUiAttempt(
          attemptId: 'att-1',
          candidateId: 'c1',
          rid: 'AAECAwQFBgcICQoLDA0SNA',
          peerFingerprint: secret,
          phase: NearbyUiPhase.verifying,
        ),
      ),
      nowMs: 1000000,
    );
    await pumpCard(tester, state: state);
    expect(find.text(t.nearby.receive.status.verifying), findsOneWidget);
    expect(find.textContaining(secret), findsNothing);

    await pumpCard(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 1120000,
          target: NearbyUiSessionTarget(
            attemptId: 'att-1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            peerFingerprint: secret,
            path: NearbyUiPath.direct,
            localRole: kNearbyUiRoleReceive,
            leaseId: '42',
            remoteHost: 'fe80::1',
          ),
        ),
        nowMs: 1000000,
      ),
    );
    expect(find.text(t.nearby.receive.status.connected), findsOneWidget);
    expect(find.textContaining(secret), findsNothing);
    expect(find.textContaining('fe80::1'), findsNothing);

    await pumpCard(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 1120000,
        ),
        nowMs: 1000000,
      ),
      transferring: true,
    );
    expect(find.text(t.nearby.receive.status.transferring), findsOneWidget);
  });

  testWidgets('unavailable platform shows reason and settings entry', (tester) async {
    var settings = 0;
    await pumpCard(
      tester,
      state: _state(
        platformStatusKnown: true,
        platformAvailable: false,
        platformFailure: NearbyUiFailure.permissionDenied,
        canOpenSettings: true,
      ),
      onOpenSettings: () => settings++,
    );

    expect(find.byKey(const ValueKey('nearby-receive-unavailable')), findsOneWidget);
    expect(find.text(t.nearby.receive.unavailableTitle), findsOneWidget);
    expect(find.text(t.nearby.failures.permissionDenied), findsOneWidget);
    expect(find.text(t.nearby.receive.openSettings), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-visibility-switch')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nearby-receive-open-settings')));
    await tester.pump();
    expect(settings, 1);
  });

  testWidgets('unavailable platform hides settings button when not provided', (tester) async {
    await pumpCard(
      tester,
      state: _state(
        platformStatusKnown: true,
        platformAvailable: false,
        platformFailure: NearbyUiFailure.unsupported,
        canOpenSettings: false,
      ),
    );
    expect(find.byKey(const ValueKey('nearby-receive-open-settings')), findsNothing);
    expect(find.text(t.nearby.failures.unsupported), findsOneWidget);
  });

  testWidgets('unavailable platform shows per-capability reasons and hides visibility countdown', (tester) async {
    var requests = 0;
    var settings = 0;
    final state =
        _state(
          nowMs: 100000,
          platformStatusKnown: true,
          platformAvailable: false,
          platformFailure: NearbyUiFailure.permissionDenied,
          canOpenSettings: true,
          snapshot: const NearbyUiSnapshot(
            advertising: true,
            advertiseDeadlineMs: 250000,
            advertisingRid: 'AAECAwQFBgcICQoLDA0SNA',
          ),
        ).copyWith(
          capabilityFailures: const {
            'bleAdvertise': NearbyUiFailure.permissionDenied,
            'direct': NearbyUiFailure.disabled,
          },
        );
    await pumpCard(
      tester,
      state: state,
      onRequestPermissions: () => requests++,
      onOpenSettings: () => settings++,
    );

    expect(find.byKey(const ValueKey('nearby-receive-unavailable')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    expect(find.text(t.nearby.receive.status.advertising), findsNothing);
    expect(find.byKey(const ValueKey('nearby-visibility-switch')), findsNothing);
    expect(find.byKey(const ValueKey('nearby-capability-failure-bleAdvertise')), findsOneWidget);
    expect(
      find.text('${t.nearby.capabilities.bleAdvertise}: ${t.nearby.failures.permissionDenied}'),
      findsOneWidget,
    );
    expect(
      find.text('${t.nearby.capabilities.direct}: ${t.nearby.failures.disabled}'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('nearby-receive-request-permission')));
    await tester.pump();
    expect(requests, 1);
    await tester.tap(find.byKey(const ValueKey('nearby-receive-open-settings')));
    await tester.pump();
    expect(settings, 1);
  });

  testWidgets('receiver verification state offers the shared verification entry', (tester) async {
    var verify = 0;
    await pumpCard(
      tester,
      state: _state(
        nowMs: 100000,
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 220000,
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
            localRole: kNearbyUiRoleReceive,
          ),
        ),
      ),
      onOpenVerification: () => verify++,
    );

    expect(find.byKey(const ValueKey('nearby-receive-verification')), findsOneWidget);
    expect(find.text(t.nearby.receive.verifyPrompt), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-receive-open-verify')));
    await tester.pump();
    expect(verify, 1);

    // Sending side verifying attempts do not show the receive-page button.
    await pumpCard(
      tester,
      state: _state(
        nowMs: 100000,
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 220000,
          attempt: NearbyUiAttempt(
            attemptId: 'att-2',
            candidateId: 'c1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
          ),
        ),
      ),
      onOpenVerification: () => verify++,
    );
    expect(find.byKey(const ValueKey('nearby-receive-open-verify')), findsNothing);
  });

  testWidgets('shows last failure reason instead of stale visibility state', (tester) async {
    await pumpCard(
      tester,
      state: _state(
        nowMs: 100000,
        snapshot: const NearbyUiSnapshot(
          nowMs: 100000,
          advertising: false,
          lastFailure: NearbyUiFailure.permissionDenied,
        ),
      ),
    );
    expect(find.byKey(const ValueKey('nearby-receive-last-failure')), findsOneWidget);
    expect(find.text(t.nearby.receive.advertiseStartFailed), findsOneWidget);
    expect(find.text(t.nearby.failures.permissionDenied), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    expect(find.text(t.nearby.receive.status.advertising), findsNothing);
  });

  testWidgets('local confirmation replaces the receive verify prompt with waiting-for-peer', (tester) async {
    var verify = 0;
    await pumpCard(
      tester,
      state: _state(
        nowMs: 100000,
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 220000,
          attempt: NearbyUiAttempt(
            attemptId: 'att-recv-wait',
            candidateId: 'c1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
            localRole: kNearbyUiRoleReceive,
            localConfirmed: true,
          ),
        ),
      ),
      onOpenVerification: () => verify++,
    );
    expect(find.byKey(const ValueKey('nearby-receive-verification')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-receive-verification-waiting')), findsOneWidget);
    expect(find.text(t.nearby.send.localConfirmedWaiting), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-receive-open-verify')), findsNothing);
    expect(verify, 0);
  });

  testWidgets('joining a temporary hotspot on the receive page explains the system prompt with cancel/retry', (tester) async {
    var cancels = 0;
    var retries = 0;
    await pumpCard(
      tester,
      state: _state(
        nowMs: 100000,
        snapshot: const NearbyUiSnapshot(
          advertising: true,
          advertiseDeadlineMs: 220000,
          attempt: NearbyUiAttempt(
            attemptId: 'att-recv-join',
            candidateId: 'c1',
            rid: 'AAECAwQFBgcICQoLDA0SNA',
            phase: NearbyUiPhase.linking,
            path: NearbyUiPath.hotspot,
            localRole: kNearbyUiRoleReceive,
            hotspotHostRole: kNearbyUiRoleSend,
          ),
        ),
      ),
      onCancelAttempt: () => cancels++,
      onRetryAttempt: () => retries++,
    );
    expect(find.byKey(const ValueKey('nearby-receive-hotspot-join')), findsOneWidget);
    expect(find.text(t.nearby.send.hotspotJoinPrompt), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-retry-attempt')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('nearby-cancel-attempt')));
    await tester.pump();
    expect(retries, 1);
    expect(cancels, 1);
  });
}
