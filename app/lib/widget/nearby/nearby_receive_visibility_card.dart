import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/widget/nearby/nearby_capability_failure_list.dart';
import 'package:localsend_app/widget/nearby/nearby_countdown_banner.dart';
import 'package:localsend_app/widget/nearby/nearby_labels.dart';

/// Receive-tab card for nearby visibility (advertising), countdown, temporary
/// marker and current connection/receive status.
///
/// It never renders secrets, file names or full fingerprints; only the public
/// marker derived from the current advertising `rid` is shown.
class NearbyReceiveVisibilityCard extends StatelessWidget {
  final NearbyUiState state;
  final VoidCallback onToggleVisibility;
  final VoidCallback? onExtendVisibility;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onRequestPermissions;
  final VoidCallback? onOpenVerification;
  final VoidCallback? onCancelAttempt;
  final VoidCallback? onRetryAttempt;
  final bool transferring;

  const NearbyReceiveVisibilityCard({
    super.key,
    required this.state,
    required this.onToggleVisibility,
    this.onExtendVisibility,
    this.onOpenSettings,
    this.onRequestPermissions,
    this.onOpenVerification,
    this.onCancelAttempt,
    this.onRetryAttempt,
    this.transferring = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    if (state.unavailable) {
      final failure = state.platformFailure ?? NearbyUiFailure.unsupported;
      final needsPermission =
          failure == NearbyUiFailure.permissionDenied || state.capabilityFailures.values.contains(NearbyUiFailure.permissionDenied);
      return Card(
        key: const ValueKey('nearby-receive-unavailable'),
        color: colors.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.warning_amber_rounded, color: colors.onErrorContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      t.nearby.receive.unavailableTitle,
                      style: theme.textTheme.titleMedium?.copyWith(color: colors.onErrorContainer),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                nearbyFailureLabel(failure),
                key: const ValueKey('nearby-receive-unavailable-reason'),
                style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                nearbyRecoveryLabel(failure),
                style: TextStyle(color: colors.onErrorContainer),
              ),
              if (state.capabilityFailures.isNotEmpty) ...[
                const SizedBox(height: 6),
                NearbyCapabilityFailureList(
                  failures: state.capabilityFailures,
                  color: colors.onErrorContainer,
                ),
              ],
              if ((needsPermission && onRequestPermissions != null) || (state.canOpenSettings && onOpenSettings != null)) ...[
                const SizedBox(height: 10),
                NearbyUnavailableActions(
                  onRequestPermissions: needsPermission ? onRequestPermissions : null,
                  onOpenSettings: state.canOpenSettings ? onOpenSettings : null,
                  requestKey: const ValueKey('nearby-receive-request-permission'),
                  settingsKey: const ValueKey('nearby-receive-open-settings'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final active = state.advertisingActive;
    final expired = state.advertisingExpired;
    final marker = state.advertisingMarker;
    final deadline = state.snapshot.advertiseDeadlineMs;
    final statusText = _statusText(active);
    final joiningHotspot = state.attempt?.joiningHotspot == true;

    return Card(
      key: const ValueKey('nearby-receive-card'),
      color: colors.secondaryContainerIfDark,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.sensors, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(t.nearby.receive.title, style: theme.textTheme.titleMedium),
                ),
                Switch(
                  key: const ValueKey('nearby-visibility-switch'),
                  value: active,
                  onChanged: (_) => onToggleVisibility(),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (active) ...[
              if (deadline != null)
                NearbyCountdownBanner(
                  label: statusText,
                  remainingMs: state.advertiseRemainingMs,
                  totalMs: kNearbyVisibilityDurationMs,
                  actionLabel: t.nearby.receive.turnOff,
                  onAction: onToggleVisibility,
                  actionKey: const ValueKey('nearby-visibility-off'),
                  icon: Icons.visibility_outlined,
                )
              else
                Text(statusText, key: const ValueKey('nearby-receive-status')),
              const SizedBox(height: 8),
              Text(
                marker.isEmpty ? t.nearby.receive.markerUnavailable : t.nearby.receive.marker(marker: marker),
                key: const ValueKey('nearby-receive-marker'),
                style: TextStyle(
                  color: colors.primary,
                  fontFamily: marker.isEmpty ? null : 'monospace',
                  fontWeight: FontWeight.w600,
                  letterSpacing: marker.isEmpty ? null : 1.2,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                t.nearby.receive.extendHint(seconds: kNearbyVisibilityDurationMs ~/ 1000),
                style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const ValueKey('nearby-visibility-extend'),
                  onPressed: onExtendVisibility ?? onToggleVisibility,
                  icon: const Icon(Icons.more_time),
                  label: Text(t.nearby.receive.extend),
                ),
              ),
            ] else ...[
              if (expired)
                Text(
                  t.nearby.receive.visibleExpired,
                  key: const ValueKey('nearby-visibility-expired'),
                  style: TextStyle(color: colors.error, fontWeight: FontWeight.w600),
                ),
              const SizedBox(height: 2),
              Text(
                statusText,
                key: const ValueKey('nearby-receive-status'),
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const ValueKey('nearby-visibility-turn-on'),
                  onPressed: onToggleVisibility,
                  icon: const Icon(Icons.sensors),
                  label: Text(t.nearby.receive.turnOn),
                ),
              ),
            ],
            if (state.receiveVerificationPending && onOpenVerification != null) ...[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey('nearby-receive-verification'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (state.waitingForPeerConfirmation) ...[
                      Text(
                        t.nearby.send.localConfirmedWaiting,
                        key: const ValueKey('nearby-receive-verification-waiting'),
                        style: TextStyle(color: colors.onPrimaryContainer, fontWeight: FontWeight.w600),
                      ),
                    ] else ...[
                      Text(
                        t.nearby.receive.verifyPrompt,
                        style: TextStyle(color: colors.onPrimaryContainer),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ElevatedButton.icon(
                          key: const ValueKey('nearby-receive-open-verify'),
                          onPressed: onOpenVerification,
                          icon: const Icon(Icons.compare_arrows),
                          label: Text(t.nearby.send.verifyNow),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (joiningHotspot) ...[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey('nearby-receive-hotspot-join'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      t.nearby.send.hotspotJoinPrompt,
                      key: const ValueKey('nearby-hotspot-join-prompt'),
                      style: TextStyle(color: colors.onPrimaryContainer, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      t.nearby.send.hotspotJoinHint,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                    if (onCancelAttempt != null || onRetryAttempt != null) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        children: [
                          if (onRetryAttempt != null)
                            OutlinedButton.icon(
                              key: const ValueKey('nearby-retry-attempt'),
                              onPressed: onRetryAttempt,
                              icon: const Icon(Icons.refresh),
                              label: Text(t.nearby.send.retry),
                            ),
                          if (onCancelAttempt != null)
                            TextButton(
                              key: const ValueKey('nearby-cancel-attempt'),
                              onPressed: onCancelAttempt,
                              child: Text(t.nearby.send.cancelAttempt),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (!active && state.attempt == null && state.snapshot.lastFailure != null) ...[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey('nearby-receive-last-failure'),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.nearby.receive.advertiseStartFailed,
                      style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      nearbyFailureLabel(state.snapshot.lastFailure!),
                      key: const ValueKey('nearby-receive-last-failure-reason'),
                      style: TextStyle(color: colors.onErrorContainer),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      nearbyRecoveryLabel(state.snapshot.lastFailure!),
                      style: TextStyle(color: colors.onErrorContainer),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 8),
            Text(
              t.nearby.receive.privacyNote,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  String _statusText(bool active) {
    if (transferring) {
      return t.nearby.receive.status.transferring;
    }
    final attempt = state.attempt;
    if (attempt != null) {
      if (attempt.phase == NearbyUiPhase.verifying) {
        return t.nearby.receive.status.verifying;
      }
      if (attempt.phase == NearbyUiPhase.ready || state.snapshot.target != null) {
        return t.nearby.receive.status.connected;
      }
      return t.nearby.receive.status.connecting;
    }
    if (state.snapshot.target != null) {
      return t.nearby.receive.status.connected;
    }
    if (active) {
      return t.nearby.receive.status.advertising;
    }
    return t.nearby.receive.status.idle;
  }
}
