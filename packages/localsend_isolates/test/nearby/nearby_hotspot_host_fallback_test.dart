import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  test('hotspot host failure retries the path once with the peer as host', () {
    const caps = kCapGattControl | kCapHostHotspot | kCapJoinHotspot;
    final sender = makeCoordinator(
      localCapabilities: caps,
      availablePaths: const <NearbyPath>{NearbyPath.hotspot},
      random: Random(301),
    );
    final receiver = makeCoordinator(
      localCapabilities: caps,
      availablePaths: const <NearbyPath>{NearbyPath.hotspot},
      random: Random(302),
    );

    // Receiver advertises visibility first; the sender discovers that rid.
    receiver.apply(const AdvertisingRequestedEvent(durationMs: 120000), 0);
    final ridString = receiver.snapshot.advertisingRid!;
    final receiverDescriptorForSender = NearbyDescriptor(
      version: kNearbyProtocolVersion,
      roles: kRoleReceive,
      capabilities: caps,
      rid: ridString,
    );
    startSearch(sender, 10);
    observeCandidate(
      sender,
      generation: 1,
      nowMs: 20,
      descriptor: receiverDescriptorForSender,
      displayName: 'Receiver',
    );
    final candidate = sender.snapshot.candidates.single;
    sender.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 100);
    final senderVerify = verifySender(sender, nowMs: 110);
    final firstPropose = controlEffects(senderVerify, NearbyControlType.propose).single;
    expect(firstPropose.path, NearbyPath.hotspot);
    expect(firstPropose.pathEpoch, 0);
    // Both ends can host: the receiver hosts first, the sender joins.
    expect(firstPropose.hotspotHostRole, kRoleReceive);
    final attemptId = sender.snapshot.attempt!.attemptId;

    // Receiver joins the same attempt (Hello) and accepts the proposal.
    startIncomingAttempt(
      receiver,
      nowMs: 120,
      attemptId: attemptId,
      descriptor: descriptorWith(seed: 9, roles: kRoleSend, capabilities: caps),
      peerFingerprint: fpPeer,
    );
    verifyReceiver(receiver, nowMs: 125, attemptId: attemptId, fingerprint: fpPeer);
    final receiverProposed = receiver.apply(
      PathProposedEvent(
        attemptId: attemptId,
        pathEpoch: 0,
        path: NearbyPath.hotspot,
        hotspotHostRole: firstPropose.hotspotHostRole,
      ),
      140,
    );
    expect(controlEffects(receiverProposed, NearbyControlType.accept), hasLength(1));
    final receiverOpen = receiverProposed.whereType<OpenPathEffect>().single;
    expect(receiverOpen.localRole, kRoleReceive);
    expect(receiver.snapshot.attempt!.hotspotHostRole, kRoleReceive);

    final senderAccepted = sender.apply(
      PathAcceptedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.hotspot),
      150,
    );
    final senderOpen = senderAccepted.whereType<OpenPathEffect>().single;
    expect(senderOpen.localRole, kRoleSend);
    expect(sender.snapshot.attempt!.hotspotHostRole, kRoleReceive);

    // Receiver's LocalOnlyHotspot fails to stay up: it aborts and releases.
    final hostFailed = receiver.apply(
      LinkFailedEvent(
        attemptId: attemptId,
        pathHandle: receiverOpen.pathHandle,
        path: NearbyPath.hotspot,
        pathEpoch: 0,
        failure: NearbyFailure.networkUnavailable,
      ),
      200,
    );
    expect(controlEffects(hostFailed, NearbyControlType.abort), hasLength(1));
    expect(receiver.snapshot.attempt!.failure, isNull);
    expect(receiver.snapshot.attempt!.waitingForRelease, isTrue);
    final receiverReleased = receiver.apply(
      PathReleasedEvent(pathHandle: receiverOpen.pathHandle, attemptId: attemptId, pathEpoch: 0),
      210,
    );
    expect(controlEffects(receiverReleased, NearbyControlType.released), hasLength(1));

    // Sender sees the abort, releases its joiner side and advances to epoch 1.
    final senderAborted = sender.apply(
      PathAbortedEvent(attemptId: attemptId, pathEpoch: 0, path: NearbyPath.hotspot, failure: NearbyFailure.networkUnavailable),
      220,
    );
    expect(senderAborted.whereType<ReleasePathEffect>(), hasLength(1));
    expect(sender.snapshot.attempt!.waitingForRelease, isTrue);
    final senderReleased = sender.apply(
      PathReleasedEvent(pathHandle: senderOpen.pathHandle, attemptId: attemptId, pathEpoch: 0),
      230,
    );
    expect(controlEffects(senderReleased, NearbyControlType.released), hasLength(1));

    // Exchange Released receipts; the sender then re-proposes hotspot with
    // the sender as host and a new path epoch.
    receiver.apply(ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0), 235);
    final afterPeerRelease = sender.apply(ReleasedReceivedEvent(attemptId: attemptId, pathEpoch: 0), 240);
    final retryPropose = controlEffects(afterPeerRelease, NearbyControlType.propose).single;
    expect(retryPropose.path, NearbyPath.hotspot);
    expect(retryPropose.pathEpoch, 1);
    expect(retryPropose.hotspotHostRole, kRoleSend);
    expect(sender.snapshot.attempt!.pathEpoch, 1);
    expect(sender.snapshot.attempt!.hotspotHostRole, kRoleSend);
    expect(sender.snapshot.attempt!.waitingForRelease, isFalse);

    // Receiver accepts the retry with the sender as host.
    final receiverRetry = receiver.apply(
      PathProposedEvent(
        attemptId: attemptId,
        pathEpoch: 1,
        path: NearbyPath.hotspot,
        hotspotHostRole: retryPropose.hotspotHostRole,
      ),
      250,
    );
    expect(controlEffects(receiverRetry, NearbyControlType.accept), hasLength(1));
    final receiverRetryOpen = receiverRetry.whereType<OpenPathEffect>().single;
    expect(receiverRetryOpen.localRole, kRoleReceive);
    expect(receiverRetryOpen.pathEpoch, 1);
    expect(receiver.snapshot.attempt!.hotspotHostRole, kRoleSend);

    final senderRetryAccepted = sender.apply(
      PathAcceptedEvent(attemptId: attemptId, pathEpoch: 1, path: NearbyPath.hotspot),
      260,
    );
    final senderRetryOpen = senderRetryAccepted.whereType<OpenPathEffect>().single;
    expect(senderRetryOpen.localRole, kRoleSend);
    expect(senderRetryOpen.pathEpoch, 1);

    // The old epoch can never be accepted again as a fresh hotspot attempt.
    final repeatedOldHost = receiver.apply(
      PathProposedEvent(attemptId: attemptId, pathEpoch: 1, path: NearbyPath.hotspot, hotspotHostRole: kRoleReceive),
      270,
    );
    expect(repeatedOldHost.whereType<OpenPathEffect>(), isEmpty);
  });
}
