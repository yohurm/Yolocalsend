import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/state/nearby/nearby_ui_state.dart';
import 'package:localsend_app/pages/verify_page.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:localsend_app/util/fingerprint_alphabet.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Immutable binding of one verification UI to one attempt and its two
/// certificate fingerprints. Changing attempt or fingerprint requires a new
/// request instance.
class NearbyVerificationRequest {
  final String attemptId;
  final String peerFingerprint;
  final String marker;
  final String? displayName;

  const NearbyVerificationRequest({
    required this.attemptId,
    required this.peerFingerprint,
    required this.marker,
    this.displayName,
  });

  factory NearbyVerificationRequest.fromAttempt(NearbyUiAttempt attempt, {String? displayName}) {
    return NearbyVerificationRequest(
      attemptId: attempt.attemptId,
      peerFingerprint: attempt.peerFingerprint ?? '',
      marker: attempt.marker,
      displayName: displayName,
    );
  }

  bool get hasPeerFingerprint => peerFingerprint.isNotEmpty;
}

/// Verification dialog for a nearby attempt.
///
/// Reuses [CombinedFingerprint], [VerifyMode] and [VerifyWidget] from the
/// existing [VerifyPage]: the same icon sequence / fingerprint text is shown,
/// with no camera permission. The dialog is bound to [request] (attemptId and
/// both fingerprints) for its whole lifetime.
class NearbyVerifyDialog extends StatefulWidget {
  final NearbyVerificationRequest request;
  final String localFingerprint;
  final FutureOr<void> Function(bool rememberDevice) onConfirm;
  final FutureOr<void> Function() onReject;

  const NearbyVerifyDialog({
    super.key,
    required this.request,
    required this.localFingerprint,
    required this.onConfirm,
    required this.onReject,
  });

  @override
  State<NearbyVerifyDialog> createState() => _NearbyVerifyDialogState();
}

class _NearbyVerifyDialogState extends State<NearbyVerifyDialog> {
  VerifyMode _mode = VerifyMode.icons;
  bool _remember = false;
  bool _busy = false;
  late final CombinedFingerprint _fingerprint;

  @override
  void initState() {
    super.initState();
    final fingerprints = [widget.localFingerprint, widget.request.peerFingerprint]..sort();
    final combined = fingerprints.join();
    _fingerprint = CombinedFingerprint(
      combined: combined,
      icons: fingerprintToIcons(combined),
    );
  }

  Future<void> _confirm() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    final remember = _remember;
    try {
      await widget.onConfirm(remember);
      _close(true);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _reject() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.onReject();
      _close(false);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  void _close(bool result) {
    if (!mounted) {
      return;
    }
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final request = widget.request;
    final displayName = request.displayName?.trim();
    final name = displayName == null || displayName.isEmpty ? t.nearby.send.temporaryName(marker: request.marker) : displayName;

    return Dialog(
      key: ValueKey('nearby-verify-dialog-${request.attemptId}'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.verified_user_outlined, color: colors.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        t.nearby.verify.title,
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  t.nearby.verify.subtitle,
                  style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(name, style: theme.textTheme.titleMedium),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: colors.primaryContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        t.nearby.verify.attempt(marker: request.marker),
                        style: TextStyle(
                          color: colors.onPrimaryContainer,
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                if (!request.hasPeerFingerprint) ...[
                  const SizedBox(height: 8),
                  Text(
                    t.nearby.verify.waiting,
                    key: const ValueKey('nearby-verify-waiting'),
                    style: TextStyle(color: colors.error),
                  ),
                ],
                const SizedBox(height: 14),
                Center(
                  child: SegmentedButton<VerifyMode>(
                    segments: [
                      ButtonSegment(
                        value: VerifyMode.icons,
                        icon: const Icon(Icons.apps),
                        label: Text(t.nearby.verify.icons),
                      ),
                      ButtonSegment(
                        value: VerifyMode.text,
                        icon: const Icon(Icons.text_fields),
                        label: Text(t.nearby.verify.text),
                      ),
                    ],
                    selected: {_mode},
                    onSelectionChanged: (selection) => setState(() => _mode = selection.first),
                  ),
                ),
                const SizedBox(height: 14),
                VerifyWidget(mode: _mode, fingerprint: _fingerprint),
                const SizedBox(height: 14),
                Text(
                  t.nearby.verify.question,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 10),
                CheckboxListTile(
                  key: const ValueKey('nearby-verify-remember'),
                  value: _remember,
                  onChanged: _busy ? null : (value) => setState(() => _remember = value ?? false),
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(t.nearby.verify.remember),
                  subtitle: Text(t.nearby.verify.rememberHint),
                ),
                const SizedBox(height: 4),
                Text(
                  t.nearby.verify.securityNote,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.error, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const ValueKey('nearby-verify-reject'),
                        onPressed: _busy ? null : _reject,
                        child: Text(t.nearby.verify.reject),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: ElevatedButton(
                        key: const ValueKey('nearby-verify-confirm'),
                        onPressed: _busy || !request.hasPeerFingerprint ? null : _confirm,
                        child: Text(t.nearby.verify.confirm),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows [NearbyVerifyDialog] bound to the given attempt.
Future<bool?> showNearbyVerifyDialog({
  required BuildContext context,
  required NearbyUiAttempt attempt,
  required String localFingerprint,
  String? displayName,
  required FutureOr<void> Function(bool rememberDevice) onConfirm,
  required FutureOr<void> Function() onReject,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => NearbyVerifyDialog(
      request: NearbyVerificationRequest.fromAttempt(attempt, displayName: displayName),
      localFingerprint: localFingerprint,
      onConfirm: onConfirm,
      onReject: onReject,
    ),
  );
}

final Map<String, Future<void>> _activeNearbyVerificationDialogs = <String, Future<void>>{};

/// Removes every active dialog marker. Only for tests that exercise
/// cancellation paths leaving a route pending.
void debugResetNearbyVerificationDialogs() {
  _activeNearbyVerificationDialogs.clear();
}

bool _matchesVerificationAttempt(NearbyUiAttempt? attempt, String attemptId, String peerFingerprint) {
  if (attempt == null || attempt.attemptId != attemptId || attempt.phase != NearbyUiPhase.verifying) {
    return false;
  }
  final peer = attempt.peerFingerprint?.trim();
  if (peer == null || peer.isEmpty || peerFingerprint.trim().isEmpty) {
    return false;
  }
  return peer.toUpperCase() == peerFingerprint.trim().toUpperCase();
}

/// Unified verification entry point shared by the send page, receive page and
/// foreground pages (the bridge invokes it with the root navigator context).
///
/// Bound to `attemptId + peerFingerprint`: while a dialog for the same pair is
/// already open, repeated calls return that future instead of stacking another
/// dialog. The marker is cleared once the dialog closes, is dismissed or the
/// attempt ends. Dismissing never confirms; only an explicit "matches" press
/// while the attempt is still `verifying` and matches both values forwards to
/// `NearbyActions.confirmVerification`.
Future<void> showNearbyVerificationDialogForAttempt(
  BuildContext context, {
  required String attemptId,
  required String peerFingerprint,
  String? marker,
}) {
  final normalizedPeer = peerFingerprint.trim();
  if (attemptId.isEmpty || normalizedPeer.isEmpty || !context.mounted) {
    return Future<void>.value();
  }
  final key = '$attemptId|${normalizedPeer.toUpperCase()}';
  final existing = _activeNearbyVerificationDialogs[key];
  if (existing != null) {
    return existing;
  }
  late final Future<void> tracked;
  tracked =
      _showVerificationForAttempt(
        context,
        attemptId: attemptId,
        peerFingerprint: normalizedPeer,
        marker: marker,
      ).whenComplete(() {
        if (identical(_activeNearbyVerificationDialogs[key], tracked)) {
          // ignore: discarded_futures
          _activeNearbyVerificationDialogs.remove(key);
        }
      });
  _activeNearbyVerificationDialogs[key] = tracked;
  return tracked;
}

Future<void> _showVerificationForAttempt(
  BuildContext context, {
  required String attemptId,
  required String peerFingerprint,
  String? marker,
}) async {
  final ref = context.ref;
  final current = ref.read(nearbyProvider);
  final attempt = current.attempt;
  if (!_matchesVerificationAttempt(attempt, attemptId, peerFingerprint)) {
    return;
  }
  final localFingerprint = ref.read(securityProvider).certificateHash;
  final trimmedMarker = marker?.trim();
  final request = NearbyVerificationRequest(
    attemptId: attemptId,
    peerFingerprint: peerFingerprint,
    marker: trimmedMarker == null || trimmedMarker.isEmpty ? attempt!.marker : trimmedMarker,
    displayName: current.attemptCandidate?.displayName,
  );
  await showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: false,
    builder: (_) => _NearbyVerificationHost(
      ref: ref,
      request: request,
      localFingerprint: localFingerprint,
    ),
  );
}

class _NearbyVerificationHost extends StatefulWidget {
  final Ref ref;
  final NearbyVerificationRequest request;
  final String localFingerprint;

  const _NearbyVerificationHost({
    required this.ref,
    required this.request,
    required this.localFingerprint,
  });

  @override
  State<_NearbyVerificationHost> createState() => _NearbyVerificationHostState();
}

class _NearbyVerificationHostState extends State<_NearbyVerificationHost> {
  bool _closing = false;
  bool _submitting = false;

  void _checkStillValid(NearbyUiState state) {
    if (_submitting) {
      return;
    }
    if (!_matchesVerificationAttempt(state.attempt, widget.request.attemptId, widget.request.peerFingerprint)) {
      _dismiss();
    }
  }

  void _dismiss() {
    if (_closing || !mounted) {
      return;
    }
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) {
        return;
      }
      final navigator = Navigator.of(context, rootNavigator: true);
      if (navigator.canPop()) {
        navigator.pop();
      }
    });
  }

  bool _stillMatches() {
    final state = widget.ref.read(nearbyProvider);
    return _matchesVerificationAttempt(state.attempt, widget.request.attemptId, widget.request.peerFingerprint);
  }

  Future<void> _confirm(bool rememberDevice) async {
    if (_closing || _submitting) {
      return;
    }
    if (!_stillMatches()) {
      _dismiss();
      return;
    }
    _submitting = true;
    try {
      await widget.ref
          .notifier(nearbyProvider)
          .confirmVerification(
            attemptId: widget.request.attemptId,
            peerFingerprint: widget.request.peerFingerprint,
            rememberDevice: rememberDevice,
          );
    } finally {
      _submitting = false;
    }
  }

  Future<void> _reject() async {
    if (_closing || _submitting) {
      return;
    }
    if (!_stillMatches()) {
      _dismiss();
      return;
    }
    _submitting = true;
    try {
      await widget.ref
          .notifier(nearbyProvider)
          .rejectVerification(
            attemptId: widget.request.attemptId,
            peerFingerprint: widget.request.peerFingerprint,
          );
    } finally {
      _submitting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer(
      builder: (context, ref) {
        final state = ref.watch(nearbyProvider);
        _checkStillValid(state);
        return NearbyVerifyDialog(
          request: widget.request,
          localFingerprint: widget.localFingerprint,
          onConfirm: _confirm,
          onReject: _reject,
        );
      },
    );
  }
}
