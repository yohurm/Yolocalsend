import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/isolate/nearby_runtime.dart';
import 'package:localsend_isolates/src/nearby/nearby_native_adapter.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'regression_support.dart';

/// Platform callback record/replay tests.
///
/// A fake native adapter plays back adversarial callback orders recorded from
/// the platform contract: chunked/whole control messages, duplicate
/// controlOpened, early pathClosed before lease activation, late linkFailed,
/// late/native errors and stale-generation observation/lost events. The real
/// [NearbyRuntime] and [NearbyCoordinatorHost] process the replay; assertions
/// cover resource counts (path records, leases, control sessions) and final
/// state.
void main() {
  final harnesses = <RegressionHarness>[];

  setUp(() {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
  });

  tearDown(() async {
    NearbyRuntimeHooks.lanEndpointResolver = null;
    NearbyRuntimeHooks.lanProbe = null;
    for (final harness in List<RegressionHarness>.of(harnesses)) {
      await disposeRegressionHarness(harness);
    }
    harnesses.clear();
  });

  Future<RegressionHarness> harness({List<NearbyUploadEngineEvent>? uploadEvents}) async {
    final created = await createRegressionHarness(uploadEvents: uploadEvents);
    harnesses.add(created);
    return created;
  }

  test('replay: late linkFailed/pathClosed and duplicate controlClosed after cancel release exactly once', () async {
    final h = await harness();
    final route = await driveRuntimeSenderToDirectTarget(h);
    expect(h.runtime.latestSnapshot.target, isNotNull);
    expect(h.runtime.debugPathRecordCount, 1);
    expect(h.bridge.leases, hasLength(1));
    expect(h.bridge.entranceBegins, hasLength(1));
    expect(h.bridge.releasedLeases, isEmpty);
    expect(h.applied.whereType<PathReleasedEvent>(), isEmpty);

    // Cancel: the path must stay recorded and the lease unreleased until the
    // native side confirms pathClosed (F13).
    await h.runtime.cancelAttempt(route.attemptId);
    await h.runtime.flushAll();
    expect(h.runtime.latestSnapshot.target, isNull);
    expect(h.adapter.closePathAttempts, greaterThanOrEqualTo(1));
    expect(h.bridge.releasedLeases, isEmpty, reason: 'lease release waits for native pathClosed');
    expect(h.applied.whereType<PathReleasedEvent>(), isEmpty);
    expect(h.runtime.debugPathRecordCount, 1);

    // Late controlClosed after bind/cancel only tears down the control session.
    h.adapter.emitControlClosed(transportId: 'transport-1', reason: 'late');
    await h.runtime.flushAll();
    expect(h.runtime.debugPathRecordCount, 1);
    expect(h.bridge.releasedLeases, isEmpty);

    // Late linkFailed during release: reported at most once, never completes
    // the release on its own.
    h.adapter.emitLinkFailed(pathHandle: route.pathHandle, kind: NearbyPath.direct, reason: 'timeout');
    h.adapter.emitLinkFailed(pathHandle: route.pathHandle, kind: NearbyPath.direct, reason: 'timeout');
    await h.runtime.flushAll();
    expect(
      h.applied.whereType<LinkFailedEvent>().where((event) => event.pathHandle == route.pathHandle),
      hasLength(1),
      reason: 'duplicate linkFailed must be deduplicated',
    );
    expect(h.bridge.releasedLeases, isEmpty);
    expect(h.runtime.debugPathRecordCount, 1);
    expect(h.applied.whereType<PathReleasedEvent>(), isEmpty);

    // A late native error is surfaced as an error event but does not resurrect
    // or double-release the path.
    h.adapter.emitError(code: 'networkLost', message: 'interface disappeared');
    await h.runtime.flushAll();
    expect(h.events.whereType<NearbyRuntimeErrorEvent>().any((event) => event.code == 'native:networkLost'), isTrue);
    expect(h.runtime.debugPathRecordCount, 1);

    // Now the native path closes: lease releases once, PathReleased fires once,
    // the record is removed and the entrance restriction can end.
    h.adapter.emitPathClosed(route.pathHandle);
    await h.runtime.flushAll();
    expect(h.bridge.releasedLeases, <String>['1']);
    expect(h.runtime.debugPathRecordCount, 0);
    expect(h.applied.whereType<PathReleasedEvent>().where((event) => event.pathHandle == route.pathHandle), hasLength(1));
    expect(h.bridge.entranceEnds, isNotEmpty);
    expect(h.runtime.latestSnapshot.restrictedEntrance, isFalse);

    // Replaying every late callback after the release is inert.
    final releasedCountBefore = h.applied.whereType<PathReleasedEvent>().length;
    final leaseReleaseCountBefore = h.bridge.releasedLeases.length;
    h.adapter.emitPathClosed(route.pathHandle);
    h.adapter.emitPathClosed(route.pathHandle);
    h.adapter.emitLinkFailed(pathHandle: route.pathHandle, kind: NearbyPath.direct, reason: 'timeout');
    h.adapter.emitControlClosed(transportId: 'transport-1', reason: 'duplicate');
    h.adapter.emitError(code: 'networkLost', message: 'late duplicate');
    await h.runtime.flushAll();
    expect(h.applied.whereType<PathReleasedEvent>().length, releasedCountBefore);
    expect(h.bridge.releasedLeases.length, leaseReleaseCountBefore);
    expect(h.runtime.debugPathRecordCount, 0);
    expect(h.runtime.latestSnapshot.target, isNull);
    expect(h.runtime.latestSnapshot.attempt?.phase, NearbyPhase.failed);
  });

  test('replay: pathClosed before linkReady releases without creating a lease, late linkReady only closes native path', () async {
    final h = await harness();
    await h.runtime.applyTrustUpdate(rememberedFingerprints: <String>{regressionPeerFp});
    await h.runtime.flushAll();
    await h.runtime.startSearch();
    await h.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(31));
    h.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor, displayName: 'Peer');
    await h.runtime.flushAll();
    await h.runtime.selectCandidate(h.runtime.latestSnapshot.candidates.single.candidateId);
    await h.runtime.flushAll();
    h.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true));
    await h.runtime.flushAll();
    final controlId = h.bridge.lastControlId!;
    final attemptId = h.runtime.latestSnapshot.attempt!.attemptId;
    h.bridge.emit(NearbyRustControlHandshakeEvent(controlId: controlId, peerFingerprint: regressionPeerFp));
    await h.runtime.flushAll();
    h.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Confirm","attemptId":"$attemptId","pathEpoch":0,"seq":1}',
      ),
    );
    await h.runtime.flushAll();
    h.bridge.emit(
      NearbyRustControlMessageEvent(
        controlId: controlId,
        envelopeJson: '{"v":1,"type":"Accept","attemptId":"$attemptId","pathEpoch":0,"seq":2,"path":"direct"}',
      ),
    );
    await h.runtime.flushAll();
    final pathHandle = h.runtime.latestSnapshot.attempt!.pathHandle!;
    expect(h.runtime.debugPathRecordCount, 1);

    // pathClosed arrives before any linkReady/lease activation.
    h.adapter.emitPathClosed(pathHandle);
    await h.runtime.flushAll();
    final lateCloseAttempts = h.adapter.closePathAttempts;
    expect(h.bridge.leases, isEmpty, reason: 'native closed before linkReady must never activate a lease');
    expect(h.bridge.releasedLeases, isEmpty);
    expect(h.runtime.debugPathRecordCount, 0);
    expect(h.applied.whereType<PathReleasedEvent>().where((event) => event.pathHandle == pathHandle), hasLength(1));
    expect(
      h.applied.whereType<LinkFailedEvent>().where((event) => event.pathHandle == pathHandle),
      hasLength(1),
    );

    // A late linkReady for the already-closed handle must only ask native to
    // close again; no lease, record or target reappears.
    h.adapter.emitLinkReady(
      pathHandle: pathHandle,
      kind: NearbyPath.direct,
      host: '10.79.1.1',
      port: kNearbyDirectControlPort,
      localAddress: '10.79.1.2',
      interfaceName: 'p2p0',
      networkRef: '12345',
    );
    await h.runtime.flushAll();
    expect(h.adapter.closePathAttempts, greaterThan(lateCloseAttempts));
    expect(h.bridge.leases, isEmpty);
    expect(h.runtime.debugPathRecordCount, 0);
    expect(h.runtime.latestSnapshot.target, isNull);
  });

  test('replay: duplicate controlOpened and chunked/whole controlBytes preserve message boundaries', () async {
    final h = await harness();
    await h.runtime.startSearch();
    await h.runtime.flushAll();
    final descriptor = NearbyDescriptor.random(roles: kRoleReceive, capabilities: kCapGattControl | kCapDirect, random: Random(41));
    h.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'ble-peer', descriptor: descriptor, displayName: 'Peer');
    await h.runtime.flushAll();
    await h.runtime.selectCandidate(h.runtime.latestSnapshot.candidates.single.candidateId);
    await h.runtime.flushAll();

    // Early native messages arrive before controlOpened, one message per event.
    for (final chunk in <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
      <int>[6],
    ]) {
      h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'transport-1', data: Uint8List.fromList(chunk)));
    }
    await h.runtime.flushAll();
    expect(h.bridge.controlCreates, isEmpty, reason: 'early bytes are buffered until controlOpened');

    // Duplicate controlOpened must create exactly one Rust control session.
    h.adapter.emit(
      const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: true, maxMessageSize: 2048),
    );
    h.adapter.emit(
      const NearbyNativeControlOpenedEvent(transportId: 'transport-1', tlsClient: false, maxMessageSize: 64),
    );
    await h.runtime.flushAll();
    expect(h.bridge.controlCreates, hasLength(1));
    expect(h.bridge.controlCreates.single.$2, 'gatt');
    expect(h.bridge.controlCreates.single.$5, 2048);
    final controlId = h.bridge.lastControlId!;
    final feeds = h.bridge.controlFeeds.where((entry) => entry.$1 == controlId).map((entry) => entry.$2).toList();
    expect(feeds, <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
      <int>[6],
    ], reason: 'early chunks keep their original per-message boundaries and order');

    // Whole message after open is delivered as its own feed call.
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'transport-1', data: Uint8List.fromList(<int>[7, 8])));
    await h.runtime.flushAll();
    final feedsAfter = h.bridge.controlFeeds.where((entry) => entry.$1 == controlId).map((entry) => entry.$2).toList();
    expect(feedsAfter, <List<int>>[
      <int>[1, 2, 3],
      <int>[4, 5],
      <int>[6],
      <int>[7, 8],
    ]);
    expect(h.bridge.controlCreates, hasLength(1), reason: 'duplicate controlOpened is ignored');
  });

  test('replay: stale-generation observation/lost events are ignored and early control overflow is bounded', () async {
    final h = await harness();
    await h.runtime.startSearch();
    await h.runtime.flushAll();
    final currentGeneration = h.runtime.latestSnapshot.generation;
    expect(currentGeneration, greaterThan(0));

    final staleDesc = regressionDescriptor(seed: 91);
    h.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'stale-handle', descriptor: staleDesc, generation: currentGeneration - 1);
    await h.runtime.flushAll();
    expect(h.runtime.latestSnapshot.candidates, isEmpty, reason: 'old-generation observation must be dropped');

    final liveDesc = regressionDescriptor(seed: 92);
    h.adapter.emitObservation(source: NearbySource.ble, sourceHandle: 'live-handle', descriptor: liveDesc, generation: currentGeneration);
    await h.runtime.flushAll();
    final candidate = h.runtime.latestSnapshot.candidates.single;
    expect(candidate.rid, liveDesc.rid);

    h.adapter.emitObservationLost(source: NearbySource.ble, sourceHandle: 'live-handle', generation: currentGeneration - 1);
    await h.runtime.flushAll();
    expect(h.runtime.latestSnapshot.candidates, hasLength(1), reason: 'old-generation lost must not remove a live candidate');

    h.adapter.emitObservationLost(source: NearbySource.ble, sourceHandle: 'live-handle', generation: currentGeneration);
    await h.runtime.flushAll();
    expect(h.runtime.latestSnapshot.candidates, isEmpty);

    // Early bytes for an unopened transport are bounded; overflowing the
    // 8 KiB buffer closes the transport and ignores the later controlOpened.
    final huge = Uint8List(5000);
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'early-overflow', data: huge));
    h.adapter.emit(NearbyNativeControlBytesEvent(transportId: 'early-overflow', data: huge));
    await h.runtime.flushAll();
    expect(
      h.events.whereType<NearbyRuntimeErrorEvent>().any((event) => event.code == 'controlBufferOverflow'),
      isTrue,
    );
    expect(
      h.adapter.calls.where((call) => call.method == NearbyMethodNames.closeControl && call.args['transportId'] == 'early-overflow'),
      isNotEmpty,
    );
    final createsBefore = h.bridge.controlCreates.length;
    h.adapter.emit(const NearbyNativeControlOpenedEvent(transportId: 'early-overflow', tlsClient: true, maxMessageSize: 64));
    await h.runtime.flushAll();
    expect(h.bridge.controlCreates.length, createsBefore, reason: 'overflowed transport must not reopen');
  });
}
