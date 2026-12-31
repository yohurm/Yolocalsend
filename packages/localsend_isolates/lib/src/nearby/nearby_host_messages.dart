import 'package:localsend_isolates/model/nearby/nearby_types.dart';
import 'package:localsend_isolates/src/nearby/nearby_effects.dart';

/// One ordered output of [NearbyCoordinatorHost].
///
/// `sequence` increases for every coordinator mutation. Updates are delivered
/// over one ordered channel so the parent runtime executes effects strictly in
/// the order the coordinator produced them.
class NearbyHostUpdate {
  final int sequence;
  final NearbySnapshot snapshot;
  final List<NearbyEffect> effects;

  const NearbyHostUpdate({
    required this.sequence,
    required this.snapshot,
    required this.effects,
  });
}

/// Runtime-controlled configuration of the coordinator host.
class NearbyHostConfig {
  final int localRoles;
  final int localCapabilities;
  final Set<NearbyPath> availablePaths;
  final bool allowBackgroundAdvertising;
  /// When true the coordinator waits for [RouteEvaluationReadyEvent] after
  /// both confirmations so the runtime can run its final LAN resolve/probe.
  final bool deferRouteEvaluation;
  final Set<String>? rememberedFingerprints;
  final Map<String, String>? rememberedFingerprintByCandidate;

  const NearbyHostConfig({
    required this.localRoles,
    required this.localCapabilities,
    required this.availablePaths,
    this.allowBackgroundAdvertising = false,
    this.deferRouteEvaluation = false,
    this.rememberedFingerprints,
    this.rememberedFingerprintByCandidate,
  });
}
