import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/widget/custom_icon_button.dart';
import 'package:localsend_app/widget/nearby/nearby_candidate_card.dart';
import 'package:localsend_app/widget/nearby/nearby_capability_failure_list.dart';
import 'package:localsend_app/widget/nearby/nearby_countdown_banner.dart';
import 'package:localsend_app/widget/nearby/nearby_labels.dart';

/// Nearby candidates, scan countdown and the state of the current attempt.
///
/// Purely presentational with explicit callbacks so it can be widget-tested
/// without the isolate/coordinator runtime. LAN devices stay in [SendTab] and
/// are never mixed into this list.
class NearbySendSection extends StatelessWidget {
  final NearbyUiState state;
  final VoidCallback onRefresh;
  final VoidCallback onStopScan;
  final ValueChanged<NearbyUiCandidate> onSelectCandidate;
  final VoidCallback? onCancelAttempt;
  final VoidCallback? onOpenVerification;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onRequestPermissions;
  final VoidCallback? onRetryAttempt;

  const NearbySendSection({
    super.key,
    required this.state,
    required this.onRefresh,
    required this.onStopScan,
    required this.onSelectCandidate,
    this.onCancelAttempt,
    this.onOpenVerification,
    this.onOpenSettings,
    this.onRequestPermissions,
    this.onRetryAttempt,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final attempt = state.attempt;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 15, right: 8, top: 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  t.nearby.send.nearbyCandidates,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              Tooltip(
                message: t.nearby.send.refresh,
                child: CustomIconButton(
                  key: const ValueKey('nearby-refresh-button'),
                  onPressed: onRefresh,
                  child: const Icon(Icons.refresh),
                ),
              ),
              if (state.scanActive)
                Tooltip(
                  message: t.nearby.send.stop,
                  child: CustomIconButton(
                    key: const ValueKey('nearby-stop-button'),
                    onPressed: onStopScan,
                    child: const Icon(Icons.stop_circle_outlined),
                  ),
                ),
            ],
          ),
        ),
        if (state.unavailable)
          Padding(
            padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
            child: _UnavailableCard(
              failure: state.platformFailure ?? NearbyUiFailure.unsupported,
              capabilityFailures: state.capabilityFailures,
              onRequestPermissions: onRequestPermissions,
              onOpenSettings: state.canOpenSettings ? onOpenSettings : null,
            ),
          )
        else ...[
          if (state.scanActive)
            Padding(
              padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
              child: NearbyCountdownBanner(
                label: t.nearby.send.scanning,
                remainingMs: state.scanRemainingMs,
                totalMs: kNearbyScanDurationMs,
                actionLabel: t.nearby.send.stop,
                onAction: onStopScan,
                actionKey: const ValueKey('nearby-stop-scan'),
              ),
            )
          else if (state.snapshot.candidates.isEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
              child: Text(
                t.nearby.send.scanFinished,
                key: const ValueKey('nearby-scan-finished'),
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
          for (final candidate in state.snapshot.candidates)
            Padding(
              padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
              child: NearbyCandidateCard(
                candidate: candidate,
                localRoles: state.localRoles,
                localCapabilities: state.localCapabilities,
                enabled: attempt == null || state.attemptTerminal,
                onTap: () => onSelectCandidate(candidate),
              ),
            ),
        ],
        if (attempt != null)
          Padding(
            padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
            child: _AttemptStatus(
              state: state,
              onCancelAttempt: onCancelAttempt,
              onOpenVerification: onOpenVerification,
              onRefresh: onRefresh,
              onRetryAttempt: onRetryAttempt,
            ),
          )
        else if (state.snapshot.lastFailure != null)
          Padding(
            padding: const EdgeInsets.only(left: 15, right: 15, bottom: 10),
            child: _FailureCard(
              failure: state.snapshot.lastFailure!,
              title: t.nearby.send.scanStartFailed,
              onRetry: onRefresh,
            ),
          ),
      ],
    );
  }
}

class _AttemptStatus extends StatelessWidget {
  final NearbyUiState state;
  final VoidCallback? onCancelAttempt;
  final VoidCallback? onOpenVerification;
  final VoidCallback onRefresh;
  final VoidCallback? onRetryAttempt;

  const _AttemptStatus({
    required this.state,
    required this.onCancelAttempt,
    required this.onOpenVerification,
    required this.onRefresh,
    this.onRetryAttempt,
  });

  @override
  Widget build(BuildContext context) {
    final attempt = state.attempt!;
    final candidate = state.attemptCandidate;
    final displayName = candidate?.displayName?.trim();
    final name = displayName == null || displayName.isEmpty ? t.nearby.send.temporaryName(marker: attempt.marker) : displayName;
    final colors = Theme.of(context).colorScheme;

    if (attempt.phase == NearbyUiPhase.failed) {
      return _FailureCard(
        failure: state.activeFailure ?? NearbyUiFailure.linkFailed,
        onRetry: onRetryAttempt ?? onRefresh,
        onCancel: onCancelAttempt,
      );
    }

    if (attempt.phase == NearbyUiPhase.verifying) {
      final peerFingerprint = attempt.peerFingerprint;
      final waitingForPeer = state.waitingForPeerConfirmation;
      final canVerify = !waitingForPeer && peerFingerprint != null && peerFingerprint.isNotEmpty && onOpenVerification != null;
      return Card(
        key: const ValueKey('nearby-verifying-status'),
        color: colors.secondaryContainerIfDark,
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.verified_user_outlined, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      t.nearby.send.verifyingTitle,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(t.nearby.send.verifyingBody),
              const SizedBox(height: 4),
              if (waitingForPeer)
                Text(
                  t.nearby.send.localConfirmedWaiting,
                  key: const ValueKey('nearby-verify-waiting-peer'),
                  style: TextStyle(color: colors.primary, fontWeight: FontWeight.w600),
                )
              else
                Text(
                  canVerify ? t.nearby.verify.ignored : t.nearby.verify.waiting,
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (canVerify)
                    ElevatedButton.icon(
                      key: const ValueKey('nearby-open-verify'),
                      onPressed: onOpenVerification,
                      icon: const Icon(Icons.compare_arrows),
                      label: Text(t.nearby.send.verifyNow),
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
          ),
        ),
      );
    }

    if (attempt.phase == NearbyUiPhase.ready) {
      final path = attempt.path;
      return Card(
        key: const ValueKey('nearby-ready-status'),
        color: colors.secondaryContainerIfDark,
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.check_circle_outline, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      t.nearby.send.readyTitle(name: name),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(t.nearby.send.readyBody),
              if (path != null) ...[
                const SizedBox(height: 4),
                Text(nearbyPathLabel(path), style: TextStyle(color: colors.primary)),
              ],
              if (onCancelAttempt != null) ...[
                const SizedBox(height: 8),
                TextButton(
                  key: const ValueKey('nearby-cancel-attempt'),
                  onPressed: onCancelAttempt,
                  child: Text(t.nearby.send.cancelAttempt),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final path = attempt.path;
    final phaseLine = path == null ? nearbyPhaseLabel(attempt.phase) : '${nearbyPhaseLabel(attempt.phase)} · ${nearbyPathLabel(path)}';
    final joiningHotspot = attempt.joiningHotspot;
    return Card(
      key: const ValueKey('nearby-connecting-status'),
      color: colors.secondaryContainerIfDark,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.nearby.send.connectingTitle(name: name),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 4),
                      Text(phaseLine, style: TextStyle(color: colors.onSurfaceVariant)),
                    ],
                  ),
                ),
                if (onCancelAttempt != null)
                  TextButton(
                    key: const ValueKey('nearby-cancel-attempt'),
                    onPressed: onCancelAttempt,
                    child: Text(t.nearby.send.cancelAttempt),
                  ),
              ],
            ),
            if (joiningHotspot) ...[
              const SizedBox(height: 10),
              Text(
                t.nearby.send.hotspotJoinPrompt,
                key: const ValueKey('nearby-hotspot-join-prompt'),
                style: TextStyle(color: colors.onSecondaryContainer, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(
                t.nearby.send.hotspotJoinHint,
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
              if (onRetryAttempt != null) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const ValueKey('nearby-retry-attempt'),
                    onPressed: onRetryAttempt,
                    icon: const Icon(Icons.refresh),
                    label: Text(t.nearby.send.retry),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _FailureCard extends StatelessWidget {
  final NearbyUiFailure failure;
  final VoidCallback? onRetry;
  final VoidCallback? onCancel;
  final String? title;

  const _FailureCard({
    required this.failure,
    this.onRetry,
    this.onCancel,
    this.title,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('nearby-failure-status'),
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.error_outline, color: colors.onErrorContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title ?? t.nearby.send.failureTitle,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(color: colors.onErrorContainer),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              nearbyFailureLabel(failure),
              key: const ValueKey('nearby-failure-reason'),
              style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              t.nearby.send.recoveryTitle,
              style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              nearbyRecoveryLabel(failure),
              key: const ValueKey('nearby-failure-recovery'),
              style: TextStyle(color: colors.onErrorContainer),
            ),
            if (onRetry != null || onCancel != null) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (onRetry != null)
                    OutlinedButton.icon(
                      key: const ValueKey('nearby-retry'),
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh),
                      label: Text(t.nearby.send.retry),
                    ),
                  if (onCancel != null)
                    TextButton(
                      key: const ValueKey('nearby-cancel-attempt'),
                      onPressed: onCancel,
                      child: Text(t.nearby.send.cancelAttempt),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UnavailableCard extends StatelessWidget {
  final NearbyUiFailure failure;
  final Map<String, NearbyUiFailure> capabilityFailures;
  final VoidCallback? onRequestPermissions;
  final VoidCallback? onOpenSettings;

  const _UnavailableCard({
    required this.failure,
    this.capabilityFailures = const {},
    this.onRequestPermissions,
    this.onOpenSettings,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final needsPermission = failure == NearbyUiFailure.permissionDenied || capabilityFailures.values.contains(NearbyUiFailure.permissionDenied);
    return Card(
      key: const ValueKey('nearby-send-unavailable'),
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              nearbyFailureLabel(failure),
              style: TextStyle(color: colors.onErrorContainer, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              nearbyRecoveryLabel(failure),
              style: TextStyle(color: colors.onErrorContainer),
            ),
            if (capabilityFailures.isNotEmpty) ...[
              const SizedBox(height: 6),
              NearbyCapabilityFailureList(
                failures: capabilityFailures,
                color: colors.onErrorContainer,
              ),
            ],
            if ((needsPermission && onRequestPermissions != null) || onOpenSettings != null) ...[
              const SizedBox(height: 10),
              NearbyUnavailableActions(
                onRequestPermissions: needsPermission ? onRequestPermissions : null,
                onOpenSettings: onOpenSettings,
                requestKey: const ValueKey('nearby-request-permission'),
                settingsKey: const ValueKey('nearby-open-settings'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
