import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';
import 'package:localsend_isolates/src/nearby/nearby_runtime_events.dart';

import 'nearby_test_support.dart';

void main() {
  group('search windows and generations', () {
    test('search increments generation, uses 15 s deadline and refresh cancels old window', () {
      final coordinator = makeCoordinator(random: Random(3));

      var effects = coordinator.apply(SearchRequestedEvent(), 0);
      var start = singleEffect<StartScanEffect>(effects);
      expect(start.generation, 1);
      expect(start.deadlineMs, 15000);
      expect(start.durationMs, 15000);
      expect(start.ble, isTrue);
      expect(start.aware, isTrue);
      expect(start.direct, isTrue);
      expect(start.appleP2p, isTrue);
      expect(coordinator.snapshot.generation, 1);
      expect(coordinator.snapshot.scanDeadlineMs, 15000);
      expect(coordinator.snapshot.nowMs, 0);

      observeCandidate(coordinator, generation: 1, nowMs: 100);
      expect(coordinator.snapshot.candidates, hasLength(1));

      effects = coordinator.apply(SearchRequestedEvent(), 2000);
      expect(effects, hasLength(2));
      final stop = effects[0] as StopScanEffect;
      start = effects[1] as StartScanEffect;
      expect(stop.generation, 1);
      expect(stop.reason, 'refresh');
      expect(start.generation, 2);
      expect(start.deadlineMs, 17000);
      expect(start.durationMs, 15000);
      expect(coordinator.snapshot.generation, 2);
      expect(coordinator.snapshot.scanDeadlineMs, 17000);

      // Old-generation observations cannot create or refresh candidates.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.aware,
          sourceHandle: 'old-handle',
          descriptor: descriptorWith(seed: 8),
          displayName: 'Old',
        ),
        2100,
      );
      expect(coordinator.snapshot.candidates, hasLength(1));

      coordinator.apply(
        ObservationReceivedEvent(
          generation: 2,
          source: NearbySource.aware,
          sourceHandle: 'new-handle',
          descriptor: descriptorWith(seed: 9),
          displayName: 'New',
        ),
        2200,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));

      expect(coordinator.tick(16999), isEmpty);
      effects = coordinator.tick(17000);
      final expired = singleEffect<StopScanEffect>(effects);
      expect(expired.generation, 2);
      expect(expired.reason, 'expired');
      expect(coordinator.snapshot.scanDeadlineMs, isNull);

      // Late observation for the expired window is ignored.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 2,
          source: NearbySource.direct,
          sourceHandle: 'late-handle',
          descriptor: descriptorWith(seed: 10),
          displayName: 'Late',
        ),
        17001,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));

      // A fresh search increments the generation again and keeps completed candidates.
      effects = coordinator.apply(SearchRequestedEvent(), 20000);
      start = singleEffect<StartScanEffect>(effects);
      expect(start.generation, 3);
      expect(start.deadlineMs, 35000);
      expect(coordinator.snapshot.generation, 3);
      expect(coordinator.snapshot.candidates, hasLength(2));
    });

    test('custom scan duration and stop', () {
      final coordinator = makeCoordinator(random: Random(4));
      final effects = coordinator.apply(SearchRequestedEvent(durationMs: 4000), 100);
      final start = singleEffect<StartScanEffect>(effects);
      expect(start.deadlineMs, 4100);
      expect(coordinator.snapshot.scanDeadlineMs, 4100);
      final stopEffects = coordinator.apply(SearchStoppedEvent(), 500);
      expect(singleEffect<StopScanEffect>(stopEffects).reason, 'stopped');
      expect(coordinator.snapshot.scanDeadlineMs, isNull);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'h',
          descriptor: descriptorWith(),
        ),
        600,
      );
      expect(coordinator.snapshot.candidates, isEmpty);
    });

    test('scan sources follow the local capability bits', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapGattControl | kCapDirect,
        availablePaths: const <NearbyPath>{NearbyPath.direct},
        random: Random(5),
      );
      final start = singleEffect<StartScanEffect>(coordinator.apply(SearchRequestedEvent(), 0));
      expect(start.ble, isTrue);
      expect(start.aware, isFalse);
      expect(start.direct, isTrue);
      expect(start.appleP2p, isFalse);
    });
  });

  group('advertising windows', () {
    test('defaults to 120 s, rotates rid and revokes publication on expiry', () {
      final coordinator = makeCoordinator(random: Random(6));

      var effects = coordinator.apply(AdvertisingRequestedEvent(), 0);
      var start = singleEffect<StartAdvertisingEffect>(effects);
      expect(start.durationMs, 120000);
      expect(start.deadlineMs, 120000);
      expect(start.roles, allRoles);
      expect(start.capabilities, allCaps);
      expect(start.rid, hasLength(22));
      expect(start.descriptor.encode(), hasLength(20));
      expect(NearbyDescriptor.decode(start.descriptor.encode()), start.descriptor);
      final firstRid = start.rid;
      expect(coordinator.snapshot.advertising, isTrue);
      expect(coordinator.snapshot.advertisingRid, firstRid);
      expect(coordinator.snapshot.advertiseDeadlineMs, 120000);

      effects = coordinator.apply(AdvertisingStoppedEvent(), 1000);
      final stop = singleEffect<StopAdvertisingEffect>(effects);
      expect(stop.reason, 'stopped');
      expect(stop.rotateRid, isTrue);
      expect(stop.rid, firstRid);
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.advertisingRid, isNull);
      expect(coordinator.snapshot.advertiseDeadlineMs, isNull);

      effects = coordinator.apply(AdvertisingRequestedEvent(), 2000);
      start = singleEffect<StartAdvertisingEffect>(effects);
      expect(start.rid, isNot(firstRid));
      expect(start.deadlineMs, 122000);
      final secondRid = start.rid;
      expect(coordinator.snapshot.advertisingRid, secondRid);

      // Refreshing while active stops the old window and rotates the rid.
      effects = coordinator.apply(AdvertisingRequestedEvent(), 3000);
      expect(effects, hasLength(2));
      final refreshStop = effects[0] as StopAdvertisingEffect;
      final refreshed = effects[1] as StartAdvertisingEffect;
      expect(refreshStop.reason, 'refresh');
      expect(refreshStop.rotateRid, isTrue);
      expect(refreshStop.rid, secondRid);
      expect(refreshed.rid, isNot(secondRid));
      expect(refreshed.deadlineMs, 123000);
      final thirdRid = refreshed.rid;

      expect(coordinator.tick(122999), isEmpty);
      effects = coordinator.tick(123000);
      final expiry = singleEffect<StopAdvertisingEffect>(effects);
      expect(expiry.reason, 'expired');
      expect(expiry.rotateRid, isTrue);
      expect(expiry.rid, thirdRid);
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.advertisingRid, isNull);
      expect(coordinator.snapshot.advertiseDeadlineMs, isNull);

      effects = coordinator.apply(AdvertisingRequestedEvent(), 123001);
      final fourth = singleEffect<StartAdvertisingEffect>(effects).rid;
      expect(fourth, isNot(thirdRid));
    });

    test('active attempt survives advertising expiry', () {
      final coordinator = makeCoordinator(random: Random(7));
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 100);
      coordinator.apply(SelectCandidateEvent(candidateId: candidate.candidateId), 1000);
      coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 1100);
      coordinator.apply(AdvertisingRequestedEvent(durationMs: 5000), 1200);
      final attemptId = coordinator.snapshot.attempt!.attemptId;
      expect(coordinator.snapshot.attempt!.phase, NearbyPhase.verifying);

      final expiryEffects = coordinator.tick(6200);
      expect(expiryEffects.whereType<StopAdvertisingEffect>(), hasLength(1));
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.attempt?.attemptId, attemptId);
      expect(coordinator.snapshot.attempt?.phase, NearbyPhase.verifying);
    });
  });

  group('observation merge, split, expiry and loss', () {
    test('refreshes by source handle, merges compatible sources and splits conflicts', () {
      final coordinator = makeCoordinator(random: Random(11));
      startSearch(coordinator, 0);
      final descriptor = descriptorWith(seed: 1);

      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-1',
          descriptor: descriptor,
          displayName: 'Phone',
          rssi: -60,
        ),
        100,
      );
      var candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(1));
      final phoneId = candidates.single.candidateId;
      expect(candidates.single.marker, descriptor.marker);
      expect(candidates.single.primarySource, NearbySource.ble);
      expect(candidates.single.observations.single.lastSeenMs, 100);

      // Same source handle refreshes in place.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-1',
          descriptor: descriptor,
          displayName: 'Phone',
          rssi: -40,
        ),
        500,
      );
      candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(1));
      expect(candidates.single.candidateId, phoneId);
      expect(candidates.single.observations.single.rssi, -40);
      expect(candidates.single.observations.single.lastSeenMs, 500);

      // Another handle from the same source stays a separate observation of the same candidate.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'ble-2',
          descriptor: descriptor,
          displayName: 'Phone',
          rssi: -55,
        ),
        550,
      );
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.snapshot.candidates.single.observations, hasLength(2));

      // A second source with identical version+rid+roles+caps+displayName merges.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.aware,
          sourceHandle: 'aware-1',
          descriptor: descriptor,
          displayName: 'Phone',
          rssi: -30,
        ),
        600,
      );
      candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(1));
      expect(candidates.single.candidateId, phoneId);
      expect(candidates.single.observations, hasLength(3));
      expect(candidates.single.primarySource, NearbySource.ble);

      // Same rid, roles and caps but a different display name must split.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.direct,
          sourceHandle: 'direct-other-name',
          descriptor: descriptor,
          displayName: 'Other',
        ),
        610,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));

      // Same rid and display name but different capabilities must split.
      final differentCaps = descriptorWith(seed: 1, capabilities: allCaps & ~kCapAwareData);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.direct,
          sourceHandle: 'direct-diff-caps',
          descriptor: differentCaps,
          displayName: 'Phone',
        ),
        620,
      );
      expect(coordinator.snapshot.candidates, hasLength(3));

      // Another compatible source merges into the original candidate.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.direct,
          sourceHandle: 'direct-same',
          descriptor: descriptor,
          displayName: 'Phone',
        ),
        630,
      );
      candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(3));
      final phone = candidates.firstWhere((candidate) => candidate.candidateId == phoneId);
      expect(phone.observations, hasLength(4));

      // Losing one source removes only that observation; the candidate survives.
      coordinator.apply(
        const ObservationLostEvent(generation: 1, source: NearbySource.ble, sourceHandle: 'ble-1'),
        700,
      );
      expect(coordinator.snapshot.candidates, hasLength(3));
      expect(coordinator.snapshot.candidates.firstWhere((c) => c.candidateId == phoneId).observations, hasLength(3));

      coordinator.apply(
        const ObservationLostEvent(generation: 1, source: NearbySource.ble, sourceHandle: 'ble-2'),
        710,
      );
      coordinator.apply(
        const ObservationLostEvent(generation: 1, source: NearbySource.aware, sourceHandle: 'aware-1'),
        720,
      );
      expect(coordinator.snapshot.candidates.firstWhere((c) => c.candidateId == phoneId).observations, hasLength(1));

      // Losing the last observation removes the candidate entirely.
      coordinator.apply(
        const ObservationLostEvent(generation: 1, source: NearbySource.direct, sourceHandle: 'direct-same'),
        730,
      );
      candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(2));
      expect(candidates.any((candidate) => candidate.candidateId == phoneId), isFalse);

      // Old generation loss is ignored.
      coordinator.apply(
        const ObservationLostEvent(generation: 0, source: NearbySource.direct, sourceHandle: 'direct-other-name'),
        740,
      );
      expect(coordinator.snapshot.candidates, hasLength(2));

      // Observations expire exactly 30 s after their last refresh.
      final stopEffects = coordinator.tick(30609);
      expect(stopEffects.whereType<StopScanEffect>(), hasLength(1));
      expect(stopEffects, hasLength(1));
      expect(coordinator.snapshot.candidates, hasLength(2));
      expect(coordinator.tick(30610), isEmpty);
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.tick(30620), isEmpty);
      expect(coordinator.snapshot.candidates, isEmpty);
    });

    test('corrupted descriptor bytes are dropped without side effects', () {
      final coordinator = makeCoordinator(random: Random(12));
      startSearch(coordinator, 0);
      final effects = coordinator.apply(
        const RawObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'bad-1',
          descriptorBytes: <int>[1, 3, 0, 0],
        ),
        100,
      );
      expect(effects, isEmpty);
      expect(coordinator.snapshot.candidates, isEmpty);

      final badVersion = <int>[2, 3, 0, 0, ...List<int>.filled(16, 5)];
      coordinator.apply(
        RawObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'bad-2',
          descriptorBytes: badVersion,
        ),
        110,
      );
      expect(coordinator.snapshot.candidates, isEmpty);

      final valid = descriptorWith(seed: 3, roles: kRoleReceive, capabilities: kCapDirect).encode();
      coordinator.apply(
        RawObservationReceivedEvent(
          generation: 1,
          source: NearbySource.ble,
          sourceHandle: 'good',
          descriptorBytes: valid,
          displayName: 'Good',
        ),
        120,
      );
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.snapshot.candidates.single.roles, kRoleReceive);
      expect(coordinator.snapshot.candidates.single.capabilities, kCapDirect);
    });

    test('lan reachability is a candidate flag and does not alter other candidates', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.direct},
        random: Random(13),
      );
      startSearch(coordinator, 0);
      final candidate = observeCandidate(coordinator, generation: 1, nowMs: 100);
      expect(candidate.lanReachable, isFalse);
      final effects = coordinator.apply(LanReachabilityEvent(candidateId: candidate.candidateId, reachable: true), 200);
      expect(effects, isEmpty);
      expect(coordinator.snapshot.candidates.single.lanReachable, isTrue);
      coordinator.apply(LanReachabilityEvent(candidateId: 'missing', reachable: true), 210);
      coordinator.apply(LanReachabilityEvent(candidateId: candidate.candidateId, reachable: false), 220);
      expect(coordinator.snapshot.candidates.single.lanReachable, isFalse);
    });
  });

  group('foreground policy', () {
    test('pauses scan and advertising, preserves active attempt and resumes within windows', () {
      final coordinator = makeCoordinator(random: Random(14));
      coordinator.apply(SearchRequestedEvent(), 0);
      coordinator.apply(AdvertisingRequestedEvent(), 0);
      final observed = observeCandidate(coordinator, generation: 1, nowMs: 100);
      final selectEffects = coordinator.apply(SelectCandidateEvent(candidateId: observed.candidateId), 200);
      final attemptId = singleEffect<ConnectControlEffect>(selectEffects).attemptId;
      final rid = coordinator.snapshot.advertisingRid!;

      final backgroundEffects = coordinator.apply(const ForegroundChangedEvent(foreground: false), 500);
      expect(backgroundEffects, hasLength(2));
      expect((backgroundEffects[0] as StopScanEffect).reason, 'background');
      final stopAd = backgroundEffects[1] as StopAdvertisingEffect;
      expect(stopAd.reason, 'background');
      expect(stopAd.rotateRid, isFalse);
      expect(stopAd.rid, rid);
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.snapshot.advertisingRid, isNull);
      expect(coordinator.snapshot.scanDeadlineMs, 15000);
      expect(coordinator.snapshot.attempt?.attemptId, attemptId);

      // Observations while paused are ignored.
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 1,
          source: NearbySource.aware,
          sourceHandle: 'paused-obs',
          descriptor: descriptorWith(seed: 20),
          displayName: 'Paused',
        ),
        600,
      );
      expect(coordinator.snapshot.candidates, hasLength(1));

      // Verification can still proceed during background.
      final verifyEffects = coordinator.apply(ControlConnectedEvent(peerFingerprint: fpPeer), 700);
      expect(singleEffect<RequestUserVerificationEffect>(verifyEffects).peerFingerprint, fpPeer);
      expect(coordinator.snapshot.attempt?.attemptId, attemptId);
      expect(coordinator.snapshot.attempt?.phase, NearbyPhase.verifying);

      final resumeEffects = coordinator.apply(const ForegroundChangedEvent(foreground: true), 1000);
      expect(resumeEffects, hasLength(2));
      final restartScan = resumeEffects[0] as StartScanEffect;
      expect(restartScan.generation, 1);
      expect(restartScan.durationMs, 14000);
      expect(restartScan.deadlineMs, 15000);
      final restartAd = resumeEffects[1] as StartAdvertisingEffect;
      expect(restartAd.rid, rid);
      expect(restartAd.durationMs, 119000);
      expect(restartAd.deadlineMs, 120000);
      expect(coordinator.snapshot.advertising, isTrue);
      expect(coordinator.snapshot.advertisingRid, rid);

      coordinator.apply(const ForegroundChangedEvent(foreground: false), 2000);
      // Scan window expires while in background; nothing is restarted on resume.
      final tickEffects = coordinator.tick(15000);
      expect(tickEffects, isEmpty);
      expect(coordinator.snapshot.scanDeadlineMs, isNull);

      final resumeAgain = coordinator.apply(const ForegroundChangedEvent(foreground: true), 16000);
      final adAgain = singleEffect<StartAdvertisingEffect>(resumeAgain);
      expect(adAgain.rid, rid);
      expect(adAgain.durationMs, 104000);
      expect(coordinator.snapshot.scanDeadlineMs, isNull);
      expect(coordinator.snapshot.attempt?.attemptId, attemptId);
      expect(coordinator.snapshot.attempt?.phase, NearbyPhase.verifying);
    });

    test('allowBackgroundAdvertising keeps advertising on while scan pauses', () {
      final coordinator = makeCoordinator(random: Random(15), allowBackgroundAdvertising: true);
      coordinator.apply(AdvertisingRequestedEvent(), 0);
      coordinator.apply(SearchRequestedEvent(), 0);
      final effects = coordinator.apply(const ForegroundChangedEvent(foreground: false), 100);
      final stop = singleEffect<StopScanEffect>(effects);
      expect(stop.reason, 'background');
      expect(coordinator.snapshot.advertising, isTrue);
      expect(coordinator.snapshot.advertisingRid, isNotNull);
      final resume = coordinator.apply(const ForegroundChangedEvent(foreground: true), 200);
      expect(singleEffect<StartScanEffect>(resume).durationMs, 14800);
      expect(resume.whereType<StartAdvertisingEffect>(), isEmpty);
    });

    test('advertising expiry while backgrounded does not resume later', () {
      final coordinator = makeCoordinator(random: Random(16));
      coordinator.apply(AdvertisingRequestedEvent(durationMs: 5000), 0);
      coordinator.apply(const ForegroundChangedEvent(foreground: false), 100);
      expect(coordinator.snapshot.advertising, isFalse);
      expect(coordinator.tick(5000), isEmpty);
      expect(coordinator.snapshot.advertiseDeadlineMs, isNull);
      expect(coordinator.apply(const ForegroundChangedEvent(foreground: true), 6000), isEmpty);
      expect(coordinator.snapshot.advertising, isFalse);
    });
  });

  group('permission revocation', () {
    test('clears capabilities, stops scan when no source remains and reports update', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapGattControl,
        availablePaths: const <NearbyPath>{},
        random: Random(17),
      );
      startSearch(coordinator, 0);
      final effects = coordinator.apply(
        const PermissionRevokedEvent(capabilityNames: <String>['gattClient', 'bleScan']),
        100,
      );
      final updated = singleEffect<CapabilitiesUpdatedEffect>(effects);
      expect(updated.localCapabilities, 0);
      expect(updated.availablePaths, isEmpty);
      expect(singleEffect<StopScanEffect>(effects).reason, 'permissionRevoked');
      expect(coordinator.snapshot.scanDeadlineMs, isNull);
      expect(coordinator.snapshot.candidates, isEmpty);
    });

    test('revocation with no matching capability is a no-op', () {
      final coordinator = makeCoordinator(random: Random(18));
      startSearch(coordinator, 0);
      final effects = coordinator.apply(
        const PermissionRevokedEvent(capabilityNames: <String>['madeUp']),
        100,
      );
      expect(effects, isEmpty);
      expect(coordinator.snapshot.scanDeadlineMs, 15000);
    });
  });

  group('D1 LAN coexistence and D6 interleaved windows', () {
    test('D1 LAN-reachable candidate survives a new search while a BLE-only candidate is added', () {
      final coordinator = makeCoordinator(
        availablePaths: const <NearbyPath>{NearbyPath.lan, NearbyPath.aware, NearbyPath.direct},
        random: Random(19),
      );
      startSearch(coordinator, 0);
      final known = observeCandidate(coordinator, generation: 1, nowMs: 10, sourceHandle: 'known-ble', displayName: 'Known');
      coordinator.apply(LanReachabilityEvent(candidateId: known.candidateId, reachable: true), 20);

      // Opening/refreshing nearby search does not remove the existing LAN-capable device.
      final refresh = coordinator.apply(SearchRequestedEvent(), 100);
      expect(refresh.whereType<StopScanEffect>().single.reason, 'refresh');
      expect(refresh.whereType<StartScanEffect>().single.generation, 2);
      coordinator.apply(
        ObservationReceivedEvent(
          generation: 2,
          source: NearbySource.ble,
          sourceHandle: 'near-only',
          descriptor: descriptorWith(seed: 2, roles: kRoleReceive, capabilities: kCapGattControl),
          displayName: 'Near only',
        ),
        110,
      );
      final candidates = coordinator.snapshot.candidates;
      expect(candidates, hasLength(2));
      final knownAfterRefresh = candidates.firstWhere((candidate) => candidate.candidateId == known.candidateId);
      expect(knownAfterRefresh.lanReachable, isTrue);
      final nearOnly = candidates.firstWhere((candidate) => candidate.displayName == 'Near only');
      expect(nearOnly.lanReachable, isFalse);
      expect(nearOnly.primarySource, NearbySource.ble);

      // The BLE-only hit never suppresses the existing LAN path.
      final select = coordinator.apply(SelectCandidateEvent(candidateId: known.candidateId), 200);
      expect(singleEffect<ConnectControlEffect>(select).transports, contains(NearbyControlTransport.bleGatt));
      expect(coordinator.snapshot.attempt!.pathOrder, <NearbyPath>[NearbyPath.lan, NearbyPath.aware, NearbyPath.direct]);
      final effects = verifySender(coordinator, nowMs: 210);
      final commit = singleEffect<CommitTargetEffect>(effects);
      expect(commit.target.path, NearbyPath.lan);
      expect(coordinator.snapshot.target, commit.target);
      expect(coordinator.snapshot.candidates, hasLength(2));
    });

    test('D6 repeated refreshes cancel old windows and ignore stale source callbacks', () {
      final coordinator = makeCoordinator(
        localCapabilities: kCapAwareControl | kCapAwareData | kCapDirect,
        availablePaths: const <NearbyPath>{NearbyPath.aware, NearbyPath.direct},
        random: Random(20),
      );
      final firstStart = singleEffect<StartScanEffect>(coordinator.apply(SearchRequestedEvent(), 0));
      expect(firstStart.aware, isTrue);
      expect(firstStart.direct, isTrue);
      expect(firstStart.ble, isFalse);
      expect(firstStart.appleP2p, isFalse);

      for (var index = 0; index < 4; index++) {
        final now = 100 + index * 100;
        final effects = coordinator.apply(SearchRequestedEvent(), now);
        expect(effects, hasLength(2));
        final stop = effects[0] as StopScanEffect;
        final start = effects[1] as StartScanEffect;
        expect(stop.reason, 'refresh');
        expect(stop.generation, index + 1);
        expect(start.generation, index + 2);
        expect(start.deadlineMs, now + 15000);
        expect(start.aware, isTrue);
        expect(start.direct, isTrue);
      }
      expect(coordinator.snapshot.generation, 5);

      // Stale callbacks from any earlier generation are ignored.
      for (var generation = 1; generation <= 4; generation++) {
        coordinator.apply(
          ObservationReceivedEvent(
            generation: generation,
            source: NearbySource.aware,
            sourceHandle: 'stale-$generation',
            descriptor: descriptorWith(seed: 30 + generation),
            displayName: 'Stale $generation',
          ),
          600,
        );
      }
      expect(coordinator.snapshot.candidates, isEmpty);

      // Repeated callbacks for the same current-generation handle refresh one observation only.
      for (var index = 0; index < 3; index++) {
        coordinator.apply(
          ObservationReceivedEvent(
            generation: 5,
            source: NearbySource.aware,
            sourceHandle: 'current-aware',
            descriptor: descriptorWith(seed: 40, roles: kRoleReceive, capabilities: kCapAwareControl | kCapAwareData),
            displayName: 'Current',
          ),
          700 + index,
        );
      }
      expect(coordinator.snapshot.candidates, hasLength(1));
      expect(coordinator.snapshot.candidates.single.observations, hasLength(1));
      expect(coordinator.snapshot.candidates.single.observations.single.lastSeenMs, 702);
    });
  });
}
