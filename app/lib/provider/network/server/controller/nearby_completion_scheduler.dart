import 'dart:async';

/// Schedules the completion notification of a nearby receive session.
///
/// The Rust server sends `SessionEnd` after finishing the upload, but the final
/// HTTP response for the last file may still be in flight (F11). Releasing the
/// nearby route lease and control connection immediately could tear down the
/// data path before the sender receives that response. This scheduler delays
/// the completion notification by a bounded grace period while still allowing
/// explicit cancels/closes/server stops to clean up immediately.
class NearbyCompletionScheduler {
  NearbyCompletionScheduler({
    required this.onComplete,
    this.graceDuration = const Duration(milliseconds: 1200),
  });

  /// Called exactly once per completed attempt.
  final Future<void> Function(String attemptId) onComplete;

  /// Bounded delay after the transfer ended before the underlying nearby
  /// resources are released.
  final Duration graceDuration;

  final Map<String, _PendingCompletion> _pendingBySession = <String, _PendingCompletion>{};
  final Map<String, String> _pendingSessionByAttempt = <String, String>{};
  final Set<String> _completedAttempts = <String>{};

  /// Whether any completion is currently waiting for its grace period.
  bool get hasPending => _pendingBySession.isNotEmpty;

  /// Number of scheduled completions (visible for tests/diagnostics).
  int get pendingCount => _pendingBySession.length;

  /// Whether [attemptId] has already been completed.
  bool isCompleted(String attemptId) => _completedAttempts.contains(attemptId);

  /// Schedules [attemptId] to complete after [graceDuration].
  ///
  /// Repeated calls for the same session or attempt are idempotent: they never
  /// restart the timer and never lead to duplicate completion notifications.
  void schedule({required String sessionId, required String attemptId}) {
    if (attemptId.isEmpty || _completedAttempts.contains(attemptId)) {
      return;
    }
    if (_pendingBySession.containsKey(sessionId)) {
      return;
    }
    if (_pendingSessionByAttempt.containsKey(attemptId)) {
      return;
    }
    late final Timer timer;
    timer = Timer(graceDuration, () {
      _onTimer(sessionId: sessionId, attemptId: attemptId);
    });
    _pendingBySession[sessionId] = _PendingCompletion(attemptId: attemptId, timer: timer);
    _pendingSessionByAttempt[attemptId] = sessionId;
  }

  /// Completes the pending attempt for [sessionId] (or [attemptId] when
  /// provided) immediately and cancels its timer.
  ///
  /// Used for explicit user cancellation/closing, a new receive session
  /// replacing the current one, or server shutdown. Completion is still
  /// dispatched at most once.
  void completeNow({required String sessionId, String? attemptId}) {
    final pending = _pendingBySession.remove(sessionId);
    final pendingAttempt = pending?.attemptId;
    pending?.timer.cancel();
    if (pendingAttempt != null) {
      _pendingSessionByAttempt.remove(pendingAttempt);
    }
    if (attemptId != null && attemptId.isNotEmpty) {
      _pendingSessionByAttempt.remove(attemptId);
    }
    final targets = <String>{
      if (pendingAttempt != null && pendingAttempt.isNotEmpty) pendingAttempt,
      if (attemptId != null && attemptId.isNotEmpty) attemptId,
    };
    for (final target in targets) {
      _dispatchOnce(target);
    }
  }

  /// Immediately completes every pending attempt (server stopped).
  void flushAll() {
    if (_pendingBySession.isEmpty) {
      return;
    }
    final pending = _pendingBySession.values.toList(growable: false);
    _pendingBySession.clear();
    _pendingSessionByAttempt.clear();
    for (final entry in pending) {
      entry.timer.cancel();
      _dispatchOnce(entry.attemptId);
    }
  }

  /// Cancels every pending timer without dispatching completion notifications.
  ///
  /// Only used when the controller itself is disposed; normal server stops use
  /// [flushAll] so the runtime still learns about completed attempts.
  void dispose() {
    for (final entry in _pendingBySession.values) {
      entry.timer.cancel();
    }
    _pendingBySession.clear();
    _pendingSessionByAttempt.clear();
  }

  void _onTimer({required String sessionId, required String attemptId}) {
    final pending = _pendingBySession.remove(sessionId);
    if (pending == null || pending.attemptId != attemptId) {
      return;
    }
    _pendingSessionByAttempt.remove(attemptId);
    _dispatchOnce(attemptId);
  }

  void _dispatchOnce(String attemptId) {
    if (!_completedAttempts.add(attemptId)) {
      return;
    }
    unawaited(
      Future<void>.sync(() => onComplete(attemptId)).then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          // Cleanup notifications are best effort; they must never break the
          // receive pipeline or leak an unhandled async error.
        },
      ),
    );
  }
}

class _PendingCompletion {
  final String attemptId;
  final Timer timer;

  const _PendingCompletion({required this.attemptId, required this.timer});
}
