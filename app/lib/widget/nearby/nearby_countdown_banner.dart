import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';

/// Compact countdown with a progress bar and an action button.
class NearbyCountdownBanner extends StatelessWidget {
  final String label;
  final int remainingMs;
  final int totalMs;
  final String actionLabel;
  final VoidCallback? onAction;
  final Key? actionKey;
  final IconData icon;

  const NearbyCountdownBanner({
    super.key,
    required this.label,
    required this.remainingMs,
    required this.totalMs,
    required this.actionLabel,
    required this.onAction,
    this.actionKey,
    this.icon = Icons.timer_outlined,
  });

  @override
  Widget build(BuildContext context) {
    final seconds = (remainingMs.clamp(0, totalMs) / 1000).ceil();
    final progress = totalMs <= 0 ? 0.0 : (remainingMs / totalMs).clamp(0.0, 1.0);
    final colors = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('nearby-countdown'),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 10),
      decoration: BoxDecoration(
        color: colors.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: colors.onSecondaryContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(color: colors.onSecondaryContainer),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                t.nearby.remainingSeconds(seconds: seconds),
                key: const ValueKey('nearby-countdown-remaining'),
                style: TextStyle(color: colors.onSecondaryContainer, fontWeight: FontWeight.bold),
              ),
              TextButton(
                key: actionKey,
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: colors.onSecondaryContainer,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(actionLabel),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              borderRadius: BorderRadius.circular(2),
              backgroundColor: colors.onSecondaryContainer.withValues(alpha: 0.15),
              color: colors.onSecondaryContainer,
            ),
          ),
        ],
      ),
    );
  }
}
