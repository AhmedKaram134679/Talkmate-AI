import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/services/call/call_intent_gate.dart';

void main() {
  group('Notification Decline propagation (Phase 03.38-BD-D1)', () {
    test('processes pending decline immediately for matching ringing call',
        () async {
      final gate = CallIntentGate();
      final declined = <String>[];

      final result = await gate.process(
        fetchPendingAction: () async => {
          'action': 'decline',
          'callId': 'call-decline-1',
        },
        fetchCallIntent: () async => null,
        clearCallIntent: (_) async {},
        fetchCallStatus: (_) async => CallStatus.ringing,
        getActiveCallId: () => 'call-decline-1',
        getActiveCallStatus: () => CallStatus.ringing,
        getCurrentRoute: () => '/main',
        onNavigate: (_, __) async {},
        onAcceptCall: (_) async {},
        onDeclineCall: (callId) async => declined.add(callId),
        onEndCall: (_) async {},
      );

      expect(result.pendingActionHandled, 'decline:call-decline-1');
      expect(declined, ['call-decline-1']);
    });

    test('ignores stale decline for a different active call', () async {
      final gate = CallIntentGate();
      final declined = <String>[];

      final result = await gate.process(
        fetchPendingAction: () async => {
          'action': 'decline',
          'callId': 'stale-call',
        },
        fetchCallIntent: () async => null,
        clearCallIntent: (_) async {},
        fetchCallStatus: (_) async => CallStatus.ongoing,
        getActiveCallId: () => 'active-call',
        getActiveCallStatus: () => CallStatus.ongoing,
        getCurrentRoute: () => '/communication_live',
        onNavigate: (_, __) async {},
        onAcceptCall: (_) async {},
        onDeclineCall: (callId) async => declined.add(callId),
        onEndCall: (_) async {},
      );

      expect(result.pendingActionHandled, isNull);
      expect(declined, isEmpty);
    });
  });
}
