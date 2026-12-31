import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/widget/list_tile/custom_list_tile.dart';
import 'package:localsend_app/widget/nearby/nearby_labels.dart';

/// Card for one nearby (non-LAN) candidate.
///
/// Only the public marker derived from `rid` is shown; the raw `rid`, `attemptId`
/// and any secret never appear.
class NearbyCandidateCard extends StatelessWidget {
  final NearbyUiCandidate candidate;
  final int localRoles;
  final int localCapabilities;
  final bool enabled;
  final VoidCallback? onTap;

  const NearbyCandidateCard({
    super.key,
    required this.candidate,
    required this.localRoles,
    required this.localCapabilities,
    this.enabled = true,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final marker = candidate.marker.isEmpty ? nearbyMarkerFromRid(candidate.rid) : candidate.marker;
    final displayName = candidate.displayName?.trim();
    final name = displayName == null || displayName.isEmpty ? t.nearby.send.temporaryName(marker: marker) : displayName;
    final support = nearbyPathSupportFor(
      candidate,
      localRoles: localRoles,
      localCapabilities: localCapabilities,
    );
    final selectable = enabled && support.canSend;
    final sources = candidate.sources;
    final errorColor = colors.error;

    return KeyedSubtree(
      key: ValueKey('nearby-candidate-${candidate.candidateId}'),
      child: Opacity(
        opacity: enabled ? 1 : 0.65,
        child: CustomListTile(
          icon: Icon(_iconForCandidate(sources), size: 40, color: colors.primary),
          onTap: selectable ? onTap : null,
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                name,
                style: const TextStyle(fontSize: 18),
              ),
            ],
          ),
          trailing: Semantics(
            label: t.nearby.send.marker(marker: marker),
            child: Container(
              key: ValueKey('nearby-candidate-marker-${candidate.candidateId}'),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                marker,
                style: TextStyle(
                  color: colors.onPrimaryContainer,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.2,
                ),
              ),
            ),
          ),
          subTitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final source in sources) _InfoChip(label: nearbySourceLabel(source)),
                  if (candidate.canSend) _InfoChip(label: t.nearby.send.roles.send),
                  if (candidate.canReceive) _InfoChip(label: t.nearby.send.roles.receive),
                ],
              ),
              const SizedBox(height: 6),
              if (support.canSend)
                Text(
                  t.nearby.send.availablePaths(paths: support.paths.map(nearbyPathLabel).join(' / ')),
                  key: ValueKey('nearby-candidate-paths-${candidate.candidateId}'),
                  style: TextStyle(color: colors.primary),
                )
              else
                Text(
                  nearbyUnavailableReasonLabel(support.reason ?? NearbyUiUnavailableReason.noDataPath),
                  key: ValueKey('nearby-candidate-unavailable-${candidate.candidateId}'),
                  style: TextStyle(color: errorColor),
                ),
              if (candidate.phase != NearbyUiPhase.discovered) ...[
                const SizedBox(height: 4),
                Text(
                  nearbyPhaseLabel(candidate.phase),
                  key: ValueKey('nearby-candidate-phase-${candidate.candidateId}'),
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ],
              if (candidate.failure != null) ...[
                const SizedBox(height: 4),
                Text(
                  nearbyFailureLabel(candidate.failure!),
                  key: ValueKey('nearby-candidate-failure-${candidate.candidateId}'),
                  style: TextStyle(color: errorColor),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  IconData _iconForCandidate(List<NearbyUiSource> sources) {
    if (sources.length > 1) {
      return Icons.sensors;
    }
    final source = sources.isEmpty ? null : sources.first;
    return switch (source) {
      NearbyUiSource.ble => Icons.bluetooth,
      NearbyUiSource.aware => Icons.wifi,
      NearbyUiSource.direct => Icons.wifi_tethering,
      NearbyUiSource.appleP2p => Icons.devices,
      null => Icons.sensors,
    };
  }
}

class _InfoChip extends StatelessWidget {
  final String label;

  const _InfoChip({required this.label});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: Color.lerp(colors.secondaryContainer, Colors.white, 0.25),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 12, color: colors.onSecondaryContainer),
      ),
    );
  }
}
