import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/services/call/background_decline_handler.dart';

void main() {
  group('BackgroundDeclineExecutor (Phase 03.38-BD-D2-R1)', () {
    test('authenticated callee rejects ringing call and acknowledges',
        () async {
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'callee-1',
        conditionalRejectCall: (callId, userId) async => [
          {'id': callId}
        ],
        logger: (_) {},
      );

      final outcome = await executor.execute('call-123');
      expect(outcome, BackgroundDeclineOutcome.confirmedRejected);
      expect(shouldAcknowledgeBackgroundDecline(outcome), isTrue);
    });

    test('invalid or unknown callId returns invalidCall without acknowledgment',
        () async {
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'callee-1',
        conditionalRejectCall: (_, __) async => [],
        logger: (_) {},
      );

      final o1 = await executor.execute('');
      final o2 = await executor.execute('unknown');
      expect(o1, BackgroundDeclineOutcome.invalidCall);
      expect(o2, BackgroundDeclineOutcome.invalidCall);
      expect(shouldAcknowledgeBackgroundDecline(o1), isFalse);
    });

    test('missing authentication returns sessionUnavailable and retains pending',
        () async {
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => null,
        conditionalRejectCall: (_, __) async => [],
        logger: (_) {},
      );

      final outcome = await executor.execute('call-123');
      expect(outcome, BackgroundDeclineOutcome.sessionUnavailable);
      expect(shouldAcknowledgeBackgroundDecline(outcome), isFalse);
    });

    test('zero rows with terminal status returns alreadyTerminal', () async {
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'callee-1',
        conditionalRejectCall: (_, __) async => [],
        fetchCallStatus: (_) async => 'ended',
        logger: (_) {},
      );

      final outcome = await executor.execute('call-123');
      expect(outcome, BackgroundDeclineOutcome.alreadyTerminal);
      expect(shouldAcknowledgeBackgroundDecline(outcome), isTrue);
    });

    test('zero rows with ringing status returns unauthorized', () async {
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'wrong-user',
        conditionalRejectCall: (_, __) async => [],
        fetchCallStatus: (_) async => 'ringing',
        logger: (_) {},
      );

      final outcome = await executor.execute('call-123');
      expect(outcome, BackgroundDeclineOutcome.unauthorized);
      expect(shouldAcknowledgeBackgroundDecline(outcome), isTrue);
    });

    test('transient network failure returns networkFailure and retains pending for retry',
        () async {
      var attempt = 0;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'callee-1',
        conditionalRejectCall: (callId, _) async {
          attempt++;
          if (attempt == 1) throw Exception('network timeout');
          return [
            {'id': callId}
          ];
        },
        logger: (_) {},
      );

      final first = await executor.execute('call-retry');
      expect(first, BackgroundDeclineOutcome.networkFailure);
      expect(shouldAcknowledgeBackgroundDecline(first), isFalse);

      final second = await executor.execute('call-retry');
      expect(second, BackgroundDeclineOutcome.confirmedRejected);
      expect(shouldAcknowledgeBackgroundDecline(second), isTrue);
    });
  });
}
