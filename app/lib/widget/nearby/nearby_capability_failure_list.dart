import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/widget/nearby/nearby_labels.dart';

/// Per-capability failure reasons reported by the native adapter.
///
/// This makes a missing permission or a disabled radio explain which source is
/// affected instead of collapsing everything into one generic "unavailable".
class NearbyCapabilityFailureList extends StatelessWidget {
  final Map<String, NearbyUiFailure> failures;
  final Color? color;

  const NearbyCapabilityFailureList({
    super.key,
    required this.failures,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    if (failures.isEmpty) {
      return const SizedBox.shrink();
    }
    final textColor = color ?? Theme.of(context).colorScheme.onErrorContainer;
    final entries = failures.entries.toList(growable: false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final entry in entries)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              '${nearbyCapabilityLabel(entry.key)}: ${nearbyFailureLabel(entry.value)}',
              key: ValueKey('nearby-capability-failure-${entry.key}'),
              style: TextStyle(color: textColor, fontSize: 12),
            ),
          ),
      ],
    );
  }
}

/// Action row for an unavailable nearby platform: request permissions and/or
/// open the system settings.
class NearbyUnavailableActions extends StatelessWidget {
  final VoidCallback? onRequestPermissions;
  final VoidCallback? onOpenSettings;
  final Key requestKey;
  final Key settingsKey;

  const NearbyUnavailableActions({
    super.key,
    this.onRequestPermissions,
    this.onOpenSettings,
    this.requestKey = const ValueKey('nearby-request-permission'),
    this.settingsKey = const ValueKey('nearby-open-settings'),
  });

  @override
  Widget build(BuildContext context) {
    if (onRequestPermissions == null && onOpenSettings == null) {
      return const SizedBox.shrink();
    }
    return Wrap(
      spacing: 10,
      runSpacing: 8,
      children: [
        if (onRequestPermissions != null)
          ElevatedButton.icon(
            key: requestKey,
            onPressed: onRequestPermissions,
            icon: const Icon(Icons.lock_open),
            label: Text(t.nearby.requestPermissions),
          ),
        if (onOpenSettings != null)
          OutlinedButton.icon(
            key: settingsKey,
            onPressed: onOpenSettings,
            icon: const Icon(Icons.settings),
            label: Text(t.nearby.receive.openSettings),
          ),
      ],
    );
  }
}
