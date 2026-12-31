import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/model/nearby/nearby_transfer.dart';
import 'package:localsend_isolates/src/task/upload/nearby_upload_router.dart';

void main() {
  test('routes progress and terminal events by call id and drops late events', () async {
    final router = NearbyUploadEventRouter();
    final callId = router.nextCallId();
    final call = router.register(callId);
    final events = <NearbyUploadEngineEvent>[];
    final subscription = call.events.listen(events.add);

    router.dispatch(NearbyUploadProgressEvent(taskId: callId, fraction: 0.25));
    router.dispatch(NearbyUploadProgressEvent(taskId: callId, fraction: 0.75));
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<NearbyUploadProgressEvent>().map((event) => event.fraction), <double>[0.25, 0.75]);

    router.dispatch(NearbyUploadFinishedEvent(taskId: callId));
    final terminal = await call.terminal;
    await Future<void>.delayed(Duration.zero);
    expect(terminal, isA<NearbyUploadFinishedEvent>());
    expect(terminal.taskId, callId);
    expect(events.whereType<NearbyUploadFinishedEvent>(), hasLength(1));
    expect(router.wasFinished(callId), isTrue);
    expect(router.activeCallIds, isEmpty);

    // Late events for the completed call id must not reach the old call or a
    // new call with a different id.
    router.dispatch(NearbyUploadProgressEvent(taskId: callId, fraction: 0.9));
    router.dispatch(NearbyUploadFailedEvent(taskId: callId, error: 'late'));
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(3));
    final nextCallId = router.nextCallId();
    expect(nextCallId, isNot(callId));
    final next = router.register(nextCallId);
    router.dispatch(NearbyUploadFinishedEvent(taskId: callId));
    await Future<void>.delayed(Duration.zero);
    expect(next.isClosed, isFalse);
    router.remove(nextCallId);
    await subscription.cancel();
  });

  test('failed or cancelled calls map to a terminal failure and drop late progress', () async {
    final router = NearbyUploadEventRouter();
    final failedId = router.nextCallId();
    final failed = router.register(failedId);
    final failedEvents = <NearbyUploadEngineEvent>[];
    failed.events.listen(failedEvents.add);
    router.dispatch(NearbyUploadFailedEvent(taskId: failedId, error: 'status_422'));
    final failure = await failed.terminal;
    expect(failure, isA<NearbyUploadFailedEvent>());
    expect((failure as NearbyUploadFailedEvent).error, 'status_422');
    router.dispatch(NearbyUploadProgressEvent(taskId: failedId, fraction: 1));
    await Future<void>.delayed(Duration.zero);
    expect(failedEvents.whereType<NearbyUploadProgressEvent>(), isEmpty);

    final cancelledId = router.nextCallId();
    final cancelled = router.register(cancelledId);
    expect(router.cancelCall(cancelledId), isTrue);
    final cancelledTerminal = await cancelled.terminal;
    expect(cancelledTerminal, isA<NearbyUploadFailedEvent>());
    expect((cancelledTerminal as NearbyUploadFailedEvent).error, 'cancelled');
    router.dispatch(NearbyUploadFinishedEvent(taskId: cancelledId));
    await Future<void>.delayed(Duration.zero);
    expect(router.wasFinished(cancelledId), isTrue);
    expect(router.activeCallIds, isEmpty);
  });

  test('cancelCalls only cancels matching active outer-task calls', () async {
    final router = NearbyUploadEventRouter();
    final a = router.nextCallId();
    final b = router.nextCallId();
    final c = router.nextCallId();
    router.register(a);
    router.register(b);
    final untouched = router.register(c);
    final cancelled = router.cancelCalls(<int>[a, b, 999999]);
    expect(cancelled, <int>[a, b]);
    expect(router.wasFinished(a), isTrue);
    expect(router.wasFinished(b), isTrue);
    expect(router.wasFinished(c), isFalse);
    expect(untouched.isClosed, isFalse);
  });
}
