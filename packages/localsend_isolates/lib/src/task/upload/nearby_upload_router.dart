import 'dart:async';

import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';

/// One registered direct-upload call. Events are keyed by the unique Rust
/// task id (`callId`), never by the outer upload task id, so concurrent files
/// and retries cannot cross-talk.
class NearbyUploadCall {
  final int callId;
  final StreamController<NearbyUploadEngineEvent> _controller = StreamController<NearbyUploadEngineEvent>.broadcast();
  final Completer<NearbyUploadEngineEvent> _terminal = Completer<NearbyUploadEngineEvent>();
  bool _closed = false;

  NearbyUploadCall._(this.callId);

  Stream<NearbyUploadEngineEvent> get events => _controller.stream;

  Future<NearbyUploadEngineEvent> get terminal => _terminal.future;

  bool get isClosed => _closed;

  void _emit(NearbyUploadEngineEvent event) {
    if (_closed) return;
    if (!_controller.isClosed) _controller.add(event);
    if (event is! NearbyUploadProgressEvent) {
      if (!_terminal.isCompleted) _terminal.complete(event);
      _closed = true;
      unawaited(_controller.close());
    }
  }

  void _cancel(String error) {
    _emit(NearbyUploadFailedEvent(taskId: callId, error: error));
  }

  void _dispose() {
    if (_closed) return;
    _closed = true;
    if (!_controller.isClosed) unawaited(_controller.close());
  }
}

/// Routes Rust direct-upload events to the current upload calls and drops
/// late events after completion or cancellation.
class NearbyUploadEventRouter {
  final Map<int, NearbyUploadCall> _active = <int, NearbyUploadCall>{};
  final List<int> _recentlyFinished = <int>[];
  static int _callSequence = DateTime.now().microsecondsSinceEpoch;

  /// Allocates a process-unique positive Rust task id.
  int nextCallId() {
    _callSequence += 1;
    return _callSequence;
  }

  bool get hasActiveCalls => _active.isNotEmpty;

  Iterable<int> get activeCallIds => _active.keys;

  NearbyUploadCall register(int callId) {
    if (_active.containsKey(callId)) {
      throw StateError('nearby upload call $callId is already active');
    }
    final call = NearbyUploadCall._(callId);
    _active[callId] = call;
    return call;
  }

  void dispatch(NearbyUploadEngineEvent event) {
    final call = _active[event.taskId];
    if (call == null) {
      // A late event for a finished/cancelled/failed call must never pollute a
      // newer upload, even if an outer task id happens to match.
      return;
    }
    if (event is! NearbyUploadProgressEvent) {
      _active.remove(event.taskId);
      _rememberFinished(event.taskId);
    }
    call._emit(event);
  }

  void _rememberFinished(int callId) {
    _recentlyFinished.add(callId);
    if (_recentlyFinished.length > 512) {
      _recentlyFinished.removeRange(0, _recentlyFinished.length - 512);
    }
  }

  /// Returns whether a call id was already completed/cancelled. Diagnostic for
  /// tests; call ids are never reused regardless.
  bool wasFinished(int callId) => _recentlyFinished.contains(callId);

  /// Removes and closes a call without synthesizing a terminal event. Used in
  /// cleanup after the terminal event already arrived or the FFI call threw.
  void remove(int callId) {
    final call = _active.remove(callId);
    call?._dispose();
  }

  /// Cancels one active call: completes it with a synthetic `cancelled` failure
  /// and removes it so any later engine event is dropped.
  bool cancelCall(int callId, {String error = 'cancelled'}) {
    final call = _active.remove(callId);
    if (call == null) return false;
    _rememberFinished(callId);
    call._cancel(error);
    return true;
  }

  /// Cancels every active call belonging to one outer upload task.
  List<int> cancelCalls(Iterable<int> callIds, {String error = 'cancelled'}) {
    final cancelled = <int>[];
    for (final callId in callIds) {
      if (cancelCall(callId, error: error)) {
        cancelled.add(callId);
      }
    }
    return cancelled;
  }

  void clear() {
    for (final call in _active.values.toList()) {
      call._dispose();
    }
    _active.clear();
  }
}
