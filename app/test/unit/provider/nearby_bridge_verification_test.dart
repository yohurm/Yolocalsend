import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/provider/network/nearby_bridge_provider.dart';
import 'package:localsend_isolates/isolate.dart';
import 'package:refena_flutter/refena_flutter.dart';

const _rid = 'AAECAwQFBgcICQoLDA0SNA';
const _peerFingerprint = 'AABBCCDDEEFF';

NearbySnapshot _verifyingSnapshot({String attemptId = 'attempt-1', NearbyPhase phase = NearbyPhase.verifying}) {
  return NearbySnapshot(
    generation: 1,
    nowMs: 1000,
    attempt: NearbyAttempt(
      attemptId: attemptId,
      candidateId: 'cand-1',
      rid: _rid,
      localRoles: kRoleSend,
      remoteRoles: kRoleReceive,
      localCapabilities: kCapGattControl,
      remoteCapabilities: kCapGattControl,
      peerFingerprint: _peerFingerprint,
      peerVerified: false,
      rememberedPeer: false,
      phase: phase,
      path: null,
      pathEpoch: 0,
      pathHandle: null,
      leaseId: null,
      remoteHost: null,
      remotePort: null,
      reversePort: null,
      managedStreamId: null,
    ),
    candidates: const [
      NearbyCandidate(
        candidateId: 'cand-1',
        rid: _rid,
        displayName: 'Nearby Peer',
        roles: kRoleSend | kRoleReceive,
        capabilities: kCapGattControl,
        marker: '00',
        observations: [],
        primarySource: NearbySource.ble,
      ),
    ],
  );
}

void main() {
  testWidgets('verification event presents the shared dialog helper once per attempt+fingerprint', (tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigatorKey, home: const SizedBox()));
    final context = navigatorKey.currentContext;
    expect(context, isNotNull);

    final container = RefenaContainer();
    addTearDown(container.disposeContainer);
    final calls = <({String attemptId, String peerFingerprint, String? marker})>[];
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      navigatorContextProvider: () => navigatorKey.currentContext,
      verificationPresenter: ({required context, required attemptId, required peerFingerprint, marker}) async {
        calls.add((attemptId: attemptId, peerFingerprint: peerFingerprint, marker: marker));
      },
    );
    addTearDown(bridge.dispose);

    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot()));
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-1', peerFingerprint: _peerFingerprint),
    );
    await tester.pump();
    await tester.pump();

    expect(calls, hasLength(1));
    expect(calls.single.attemptId, 'attempt-1');
    expect(calls.single.peerFingerprint, _peerFingerprint);
    expect(calls.single.marker, nearbyMarkerFromRid(_rid));

    // A duplicate request for the same attempt+fingerprint must not re-open.
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-1', peerFingerprint: _peerFingerprint),
    );
    expect(calls, hasLength(1));
  });

  testWidgets('verification event without a mounted navigator stays pending and does not crash', (tester) async {
    final container = RefenaContainer();
    addTearDown(container.disposeContainer);
    var loaded = false;
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      navigatorContextProvider: () => null,
      verificationPresenter: ({required context, required attemptId, required peerFingerprint, marker}) async {
        loaded = true;
      },
    );
    addTearDown(bridge.dispose);

    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot()));
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-1', peerFingerprint: _peerFingerprint),
    );
    await tester.pump();
    await tester.pump();

    expect(loaded, isFalse);
    expect(bridge.hasPendingVerification, isTrue);
    expect(bridge.pendingVerificationAttemptId, 'attempt-1');

    // A later snapshot must not crash and keeps the request pending.
    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot()));
    expect(loaded, isFalse);
    expect(bridge.hasPendingVerification, isTrue);

    // Attempt failure clears the pending verification and its dedup entry.
    bridge.handleRuntimeEvent(
      const NearbyAttemptFailedEvent(attemptId: 'attempt-1', failure: NearbyFailure.timeout),
    );
    expect(bridge.hasPendingVerification, isFalse);
  });

  testWidgets('target cleared and verification phase exit clear pending verification', (tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigatorKey, home: const SizedBox()));
    final container = RefenaContainer();
    addTearDown(container.disposeContainer);
    final calls = <String>[];
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      navigatorContextProvider: () => navigatorKey.currentContext,
      verificationPresenter: ({required context, required attemptId, required peerFingerprint, marker}) async {
        calls.add(attemptId);
      },
    );
    addTearDown(bridge.dispose);

    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot()));
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-1', peerFingerprint: _peerFingerprint),
    );
    await tester.pump();
    expect(calls, ['attempt-1']);

    bridge.handleRuntimeEvent(
      const NearbySessionTargetClearedEvent(attemptId: 'attempt-1'),
    );
    expect(bridge.hasPendingVerification, isFalse);

    // Attempt ending removes the handled key so a future attempt can verify.
    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot(attemptId: 'attempt-2')));
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-2', peerFingerprint: _peerFingerprint),
    );
    await tester.pump();
    expect(calls, ['attempt-1', 'attempt-2']);
  });

  testWidgets('leaving verifying clears the pending request on snapshot update', (tester) async {
    final container = RefenaContainer();
    addTearDown(container.disposeContainer);
    final bridge = NearbyBridge(
      container,
      actionDispatch: (_) async {},
      navigatorContextProvider: () => null,
      verificationPresenter: ({required context, required attemptId, required peerFingerprint, marker}) async {},
    );
    addTearDown(bridge.dispose);

    bridge.handleRuntimeEvent(NearbySnapshotEvent(_verifyingSnapshot()));
    bridge.handleRuntimeEvent(
      const NearbyVerificationRequestedEvent(attemptId: 'attempt-1', peerFingerprint: _peerFingerprint),
    );
    expect(bridge.hasPendingVerification, isTrue);

    bridge.handleRuntimeEvent(
      NearbySnapshotEvent(_verifyingSnapshot(phase: NearbyPhase.linking)),
    );
    expect(bridge.hasPendingVerification, isFalse);
  });
}
