import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/tv_provider.dart';
import 'package:localsend_app/widget/nearby/nearby_send_section.dart';
import 'package:refena_flutter/refena_flutter.dart';

const _rid = 'AAECAwQFBgcICQoLDA0SNA';

const _c1 = NearbyUiCandidate(
  candidateId: 'c1',
  rid: _rid,
  displayName: 'Desk Phone',
  roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
  capabilities: kNearbyUiCapDirect | kNearbyUiCapAwareData,
  marker: 'A1B2',
  observations: [
    NearbyUiObservation(
      source: NearbyUiSource.ble,
      sourceHandle: 'h1',
      descriptor: NearbyUiDescriptor(
        roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapDirect,
        rid: _rid,
      ),
      lastSeenMs: 1000,
    ),
    NearbyUiObservation(
      source: NearbyUiSource.direct,
      sourceHandle: 'h2',
      descriptor: NearbyUiDescriptor(
        roles: kNearbyUiRoleSend | kNearbyUiRoleReceive,
        capabilities: kNearbyUiCapDirect,
        rid: _rid,
      ),
      lastSeenMs: 1000,
    ),
  ],
  primarySource: NearbyUiSource.ble,
);

const _c2 = NearbyUiCandidate(
  candidateId: 'c2',
  rid: _rid,
  roles: kNearbyUiRoleReceive,
  capabilities: kNearbyUiCapDirect,
  marker: 'C3D4',
  phase: NearbyUiPhase.linking,
);

const _c3 = NearbyUiCandidate(
  candidateId: 'c3',
  rid: _rid,
  displayName: 'No Receive',
  roles: kNearbyUiRoleSend,
  capabilities: kNearbyUiCapDirect,
  marker: 'E5F6',
  phase: NearbyUiPhase.failed,
  failure: NearbyUiFailure.timeout,
);

const _c4 = NearbyUiCandidate(
  candidateId: 'c4',
  rid: _rid,
  displayName: 'BLE Only',
  roles: kNearbyUiRoleReceive,
  capabilities: kNearbyUiCapGattControl,
  marker: '0718',
);

NearbyUiState _state({
  NearbyUiSnapshot snapshot = const NearbyUiSnapshot.empty(),
  int nowMs = 10000,
  int localRoles = kNearbyUiRoleSend | kNearbyUiRoleReceive,
  int localCapabilities = 0,
  bool platformStatusKnown = false,
  bool platformAvailable = true,
  NearbyUiFailure? platformFailure,
  bool canOpenSettings = false,
}) {
  return NearbyUiState(
    snapshot: snapshot,
    nowMs: nowMs,
    localRoles: localRoles,
    localCapabilities: localCapabilities,
    platformStatusKnown: platformStatusKnown,
    platformAvailable: platformAvailable,
    platformFailure: platformFailure,
    canOpenSettings: canOpenSettings,
  );
}

void main() {
  Future<void> pumpSection(
    WidgetTester tester, {
    required NearbyUiState state,
    VoidCallback? onRefresh,
    VoidCallback? onStopScan,
    ValueChanged<NearbyUiCandidate>? onSelect,
    VoidCallback? onCancel,
    VoidCallback? onVerify,
    VoidCallback? onSettings,
    VoidCallback? onRequestPermissions,
    VoidCallback? onRetryAttempt,
  }) async {
    await tester.pumpWidget(
      RefenaScope(
        overrides: [tvProvider.overrideWithValue(false)],
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: NearbySendSection(
                state: state,
                onRefresh: onRefresh ?? () {},
                onStopScan: onStopScan ?? () {},
                onSelectCandidate: onSelect ?? (_) {},
                onCancelAttempt: onCancel,
                onOpenVerification: onVerify,
                onOpenSettings: onSettings,
                onRequestPermissions: onRequestPermissions,
                onRetryAttempt: onRetryAttempt,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('renders candidates with markers, names, sources, paths, phases and failures', (tester) async {
    await pumpSection(
      tester,
      state: _state(
        nowMs: 10000,
        snapshot: const NearbyUiSnapshot(
          nowMs: 10000,
          scanDeadlineMs: 20000,
          candidates: [_c1, _c2, _c3, _c4],
        ),
      ),
    );

    // Header + independent countdown.
    expect(find.text(t.nearby.send.nearbyCandidates), findsOneWidget);
    expect(find.text(t.nearby.send.scanning), findsOneWidget);
    expect(find.text(t.nearby.remainingSeconds(seconds: 10)), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-refresh-button')), findsOneWidget);

    // Named candidate with marker, source labels, roles and available paths.
    expect(find.text('Desk Phone'), findsOneWidget);
    expect(find.text('A1B2'), findsOneWidget);
    expect(find.text(t.nearby.send.sources.ble), findsOneWidget);
    expect(find.text(t.nearby.send.sources.direct), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-candidate-c1')),
        matching: find.text(t.nearby.send.roles.send),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-candidate-c1')),
        matching: find.text(t.nearby.send.roles.receive),
      ),
      findsOneWidget,
    );
    expect(
      find.text(t.nearby.send.availablePaths(paths: '${t.nearby.send.paths.aware} / ${t.nearby.send.paths.direct}')),
      findsOneWidget,
    );

    // Nameless candidate uses marker based temporary name and shows phase.
    expect(find.text(t.nearby.send.temporaryName(marker: 'C3D4')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-candidate-phase-c2')), findsOneWidget);
    expect(find.text(t.nearby.send.phases.linking), findsOneWidget);

    // Failed candidate with failure reason and unavailable role reason.
    expect(find.text('No Receive'), findsOneWidget);
    expect(find.text(t.nearby.send.unavailableReasons.notReceiving), findsOneWidget);
    expect(find.text(t.nearby.send.phases.failed), findsOneWidget);
    expect(find.text(t.nearby.failures.timeout), findsOneWidget);

    // BLE control only: no data path.
    expect(find.text('BLE Only'), findsOneWidget);
    expect(find.text(t.nearby.send.unavailableReasons.noDataPath), findsOneWidget);

    // The raw rid is never rendered, only its short marker.
    expect(find.textContaining(_rid), findsNothing);
  });

  testWidgets('tapping a sendable candidate selects it; unavailable or busy candidates are ignored', (tester) async {
    final selected = <NearbyUiCandidate>[];
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(candidates: [_c1, _c3]),
      ),
      onSelect: selected.add,
    );

    await tester.ensureVisible(find.byKey(const ValueKey('nearby-candidate-c1')));
    await tester.tap(find.byKey(const ValueKey('nearby-candidate-c1')));
    await tester.pump();
    expect(selected.map((candidate) => candidate.candidateId), ['c1']);

    await tester.ensureVisible(find.byKey(const ValueKey('nearby-candidate-c3')));
    await tester.tap(find.byKey(const ValueKey('nearby-candidate-c3')));
    await tester.pump();
    expect(selected.map((candidate) => candidate.candidateId), ['c1']);

    // While an attempt is active all candidate cards are disabled.
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.controlConnecting,
          ),
        ),
      ),
      onSelect: selected.add,
    );
    await tester.tap(find.byKey(const ValueKey('nearby-candidate-c1')));
    await tester.pump();
    expect(selected, hasLength(1));
  });

  testWidgets('refresh and stop controls drive the scan window; expiry shows a refresh hint', (tester) async {
    var refreshes = 0;
    var stops = 0;
    await pumpSection(
      tester,
      state: _state(
        nowMs: 10000,
        snapshot: const NearbyUiSnapshot(nowMs: 10000, scanDeadlineMs: 25000),
      ),
      onRefresh: () => refreshes++,
      onStopScan: () => stops++,
    );

    await tester.tap(find.byKey(const ValueKey('nearby-refresh-button')));
    await tester.pump();
    expect(refreshes, 1);

    await tester.tap(find.byKey(const ValueKey('nearby-stop-scan')));
    await tester.pump();
    expect(stops, 1);

    await pumpSection(
      tester,
      state: _state(
        nowMs: 25000,
        snapshot: const NearbyUiSnapshot(nowMs: 25000, scanDeadlineMs: 25000),
      ),
      onRefresh: () => refreshes++,
    );
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    expect(find.text(t.nearby.send.scanFinished), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-refresh-button')));
    await tester.pump();
    expect(refreshes, 2);
  });

  testWidgets('shows connecting state with cancel callback', (tester) async {
    var cancels = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.controlConnecting,
            path: NearbyUiPath.direct,
          ),
        ),
      ),
      onCancel: () => cancels++,
    );

    expect(find.byKey(const ValueKey('nearby-connecting-status')), findsOneWidget);
    expect(find.text(t.nearby.send.connectingTitle(name: 'Desk Phone')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-connecting-status')),
        matching: find.textContaining(t.nearby.send.phases.controlConnecting),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nearby-connecting-status')),
        matching: find.textContaining(t.nearby.send.paths.direct),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('nearby-cancel-attempt')));
    await tester.pump();
    expect(cancels, 1);
  });

  testWidgets('shows verifying state and opens verification only when a peer fingerprint exists', (tester) async {
    var verifies = 0;
    var cancels = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: _rid,
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
          ),
        ),
      ),
      onVerify: () => verifies++,
      onCancel: () => cancels++,
    );

    expect(find.byKey(const ValueKey('nearby-verifying-status')), findsOneWidget);
    expect(find.text(t.nearby.send.verifyingTitle), findsOneWidget);
    expect(find.text(t.nearby.send.verifyingBody), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-open-verify')));
    await tester.pump();
    expect(verifies, 1);
    await tester.tap(find.byKey(const ValueKey('nearby-cancel-attempt')));
    await tester.pump();
    expect(cancels, 1);

    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          attempt: NearbyUiAttempt(
            attemptId: 'att-2',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.verifying,
          ),
        ),
      ),
      onVerify: () => verifies++,
    );
    expect(find.text(t.nearby.verify.waiting), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-open-verify')), findsNothing);
  });

  testWidgets('shows ready state', (tester) async {
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.ready,
            path: NearbyUiPath.aware,
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('nearby-ready-status')), findsOneWidget);
    expect(find.text(t.nearby.send.readyTitle(name: 'Desk Phone')), findsOneWidget);
    expect(find.text(t.nearby.send.readyBody), findsOneWidget);
    expect(find.text(t.nearby.send.paths.aware), findsOneWidget);
  });

  testWidgets('shows failed attempt with reason, recovery and retry/cancel', (tester) async {
    var retries = 0;
    var cancels = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          attempt: NearbyUiAttempt(
            attemptId: 'att-1',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.failed,
            failure: NearbyUiFailure.identityMismatch,
          ),
        ),
      ),
      onRefresh: () => retries++,
      onCancel: () => cancels++,
    );

    expect(find.byKey(const ValueKey('nearby-failure-status')), findsOneWidget);
    expect(find.text(t.nearby.send.failureTitle), findsOneWidget);
    expect(find.text(t.nearby.failures.identityMismatch), findsOneWidget);
    expect(find.text(t.nearby.send.recoveryTitle), findsOneWidget);
    expect(find.text(t.nearby.send.recovery.identityMismatch), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('nearby-retry')));
    await tester.pump();
    expect(retries, 1);
    await tester.tap(find.byKey(const ValueKey('nearby-cancel-attempt')));
    await tester.pump();
    expect(cancels, 1);
  });

  testWidgets('shows lastFailure without attempt and platform unavailable with settings', (tester) async {
    var retries = 0;
    var settings = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(lastFailure: NearbyUiFailure.permissionDenied),
      ),
      onRefresh: () => retries++,
    );
    expect(find.byKey(const ValueKey('nearby-failure-status')), findsOneWidget);
    expect(find.text(t.nearby.failures.permissionDenied), findsOneWidget);
    expect(find.text(t.nearby.send.recovery.permissionDenied), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nearby-retry')));
    await tester.pump();
    expect(retries, 1);

    await pumpSection(
      tester,
      state: _state(
        platformStatusKnown: true,
        platformAvailable: false,
        platformFailure: NearbyUiFailure.permissionDenied,
        canOpenSettings: true,
        snapshot: const NearbyUiSnapshot(candidates: [_c1]),
      ),
      onSettings: () => settings++,
    );
    expect(find.byKey(const ValueKey('nearby-send-unavailable')), findsOneWidget);
    expect(find.text(t.nearby.failures.permissionDenied), findsOneWidget);
    expect(find.text(t.nearby.send.recovery.permissionDenied), findsOneWidget);
    expect(find.text('Desk Phone'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nearby-open-settings')));
    await tester.pump();
    expect(settings, 1);
  });

  testWidgets('unavailable platform lists per-capability failures and requests permissions', (tester) async {
    var requests = 0;
    await pumpSection(
      tester,
      state:
          _state(
            nowMs: 10000,
            platformStatusKnown: true,
            platformAvailable: false,
            platformFailure: NearbyUiFailure.permissionDenied,
            canOpenSettings: true,
            snapshot: const NearbyUiSnapshot(
              nowMs: 10000,
              scanDeadlineMs: 25000,
              candidates: [_c1],
              advertising: true,
              advertiseDeadlineMs: 130000,
            ),
          ).copyWith(
            capabilityFailures: const {
              'bleScan': NearbyUiFailure.permissionDenied,
              'direct': NearbyUiFailure.unsupported,
            },
          ),
      onRequestPermissions: () => requests++,
    );

    expect(find.byKey(const ValueKey('nearby-send-unavailable')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    expect(find.text(t.nearby.send.scanning), findsNothing);
    expect(find.text('Desk Phone'), findsNothing);
    expect(find.byKey(const ValueKey('nearby-capability-failure-bleScan')), findsOneWidget);
    expect(
      find.text('${t.nearby.capabilities.bleScan}: ${t.nearby.failures.permissionDenied}'),
      findsOneWidget,
    );
    expect(
      find.text('${t.nearby.capabilities.direct}: ${t.nearby.failures.unsupported}'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('nearby-request-permission')));
    await tester.pump();
    expect(requests, 1);
  });

  testWidgets('scan start failure without deadline shows failure reason, not searching', (tester) async {
    await pumpSection(
      tester,
      state: _state(
        nowMs: 10000,
        snapshot: const NearbyUiSnapshot(
          nowMs: 10000,
          scanDeadlineMs: null,
          lastFailure: NearbyUiFailure.permissionDenied,
        ),
      ),
    );
    expect(find.byKey(const ValueKey('nearby-countdown')), findsNothing);
    expect(find.text(t.nearby.send.scanning), findsNothing);
    expect(find.byKey(const ValueKey('nearby-failure-status')), findsOneWidget);
    expect(find.text(t.nearby.send.scanStartFailed), findsOneWidget);
    expect(find.text(t.nearby.failures.permissionDenied), findsOneWidget);
    expect(find.text(t.nearby.send.recovery.permissionDenied), findsOneWidget);
  });

  testWidgets('shows local-confirmed waiting-for-peer text instead of the verify action', (tester) async {
    var verifies = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-wait',
            candidateId: 'c1',
            rid: _rid,
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
            localConfirmed: true,
          ),
        ),
      ),
      onVerify: () => verifies++,
    );
    expect(find.byKey(const ValueKey('nearby-verifying-status')), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-verify-waiting-peer')), findsOneWidget);
    expect(find.text(t.nearby.send.localConfirmedWaiting), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-open-verify')), findsNothing);
    expect(find.text(t.nearby.verify.ignored), findsNothing);

    // The same state is derived from the controller's local confirmation hint.
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-wait-2',
            candidateId: 'c1',
            rid: _rid,
            peerFingerprint: 'PEERFP',
            phase: NearbyUiPhase.verifying,
          ),
        ),
      ).copyWith(localConfirmedAttempts: const {'att-wait-2'}),
      onVerify: () => verifies++,
    );
    expect(find.text(t.nearby.send.localConfirmedWaiting), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby-open-verify')), findsNothing);
  });

  testWidgets('joining a temporary hotspot explains the system prompt and offers cancel/retry', (tester) async {
    var cancels = 0;
    var retries = 0;
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          candidates: [_c1],
          attempt: NearbyUiAttempt(
            attemptId: 'att-hotspot',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.linking,
            path: NearbyUiPath.hotspot,
            localRole: kNearbyUiRoleSend,
            hotspotHostRole: kNearbyUiRoleReceive,
          ),
        ),
      ),
      onCancel: () => cancels++,
      onRetryAttempt: () => retries++,
    );
    expect(find.byKey(const ValueKey('nearby-hotspot-join-prompt')), findsOneWidget);
    expect(find.text(t.nearby.send.hotspotJoinPrompt), findsOneWidget);
    expect(find.text(t.nearby.send.hotspotJoinHint), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('nearby-retry-attempt')));
    await tester.pump();
    expect(retries, 1);
    await tester.tap(find.byKey(const ValueKey('nearby-cancel-attempt')));
    await tester.pump();
    expect(cancels, 1);

    // When this device hosts the hotspot, no system join prompt is shown.
    await pumpSection(
      tester,
      state: _state(
        snapshot: const NearbyUiSnapshot(
          attempt: NearbyUiAttempt(
            attemptId: 'att-host',
            candidateId: 'c1',
            rid: _rid,
            phase: NearbyUiPhase.linking,
            path: NearbyUiPath.hotspot,
            localRole: kNearbyUiRoleSend,
            hotspotHostRole: kNearbyUiRoleSend,
          ),
        ),
      ),
      onRetryAttempt: () => retries++,
    );
    expect(find.byKey(const ValueKey('nearby-hotspot-join-prompt')), findsNothing);
  });
}
