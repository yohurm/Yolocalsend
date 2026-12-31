import 'package:localsend_app/provider/network/server/controller/nearby_completion_scheduler.dart';
import 'package:test/test.dart';

void main() {
  late List<String> completed;
  late NearbyCompletionScheduler scheduler;

  setUp(() {
    completed = [];
    scheduler = NearbyCompletionScheduler(
      onComplete: (attemptId) async {
        completed.add(attemptId);
      },
      graceDuration: const Duration(milliseconds: 80),
    );
  });

  tearDown(() {
    scheduler.dispose();
  });

  test('delays completion until the grace period elapsed, then dispatches once', () async {
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');

    expect(scheduler.hasPending, isTrue);
    expect(scheduler.pendingCount, 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(completed, isEmpty);
    expect(scheduler.isCompleted('attempt-1'), isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 90));
    expect(completed, ['attempt-1']);
    expect(scheduler.hasPending, isFalse);
    expect(scheduler.isCompleted('attempt-1'), isTrue);

    // A late duplicate completion request is ignored.
    scheduler.completeNow(sessionId: 'session-1');
    await Future<void>.delayed(Duration.zero);
    expect(completed, ['attempt-1']);
  });

  test('repeated schedule calls are idempotent and do not restart the timer', () async {
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    expect(scheduler.pendingCount, 1);

    // The original 80ms timer fires; repeating did not extend it.
    await Future<void>.delayed(const Duration(milliseconds: 55));
    expect(completed, ['attempt-1']);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(completed, ['attempt-1']);
  });

  test('completeNow (explicit cancel/close) cancels the timer and dispatches once immediately', () async {
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    scheduler.completeNow(sessionId: 'session-1');

    expect(completed, ['attempt-1']);
    expect(scheduler.hasPending, isFalse);

    // The cancelled timer must not dispatch again.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(completed, ['attempt-1']);

    scheduler.completeNow(sessionId: 'session-1', attemptId: 'attempt-1');
    await Future<void>.delayed(Duration.zero);
    expect(completed, ['attempt-1']);
  });

  test('explicit cancel with the attempt id completes an uncancelled ingress immediately', () async {
    scheduler.completeNow(sessionId: 'session-1', attemptId: 'attempt-1');
    expect(completed, ['attempt-1']);

    scheduler.completeNow(sessionId: 'session-2', attemptId: 'attempt-2');
    expect(completed, ['attempt-1', 'attempt-2']);
  });

  test('flushAll (server stop) immediately completes every pending attempt once', () async {
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    scheduler.schedule(sessionId: 'session-2', attemptId: 'attempt-2');

    scheduler.flushAll();
    expect(completed, unorderedEquals(['attempt-1', 'attempt-2']));
    expect(scheduler.hasPending, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(completed, hasLength(2));

    scheduler.flushAll();
    expect(completed, hasLength(2));
  });

  test('dispose cancels pending timers without dispatching', () async {
    scheduler.schedule(sessionId: 'session-1', attemptId: 'attempt-1');
    scheduler.dispose();

    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(completed, isEmpty);
  });
}
