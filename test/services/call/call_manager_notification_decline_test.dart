import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/core/app_brain/assimilation/engine/sovereign_communication_engine.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_call_repository.dart';
import 'package:talkmate_ai/services/call/background_decline_handler.dart';
import 'package:talkmate_ai/services/call/call_manager.dart';

class _FakeCallRepository implements ICallRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSovereignEngine extends GetxService
    implements SovereignCommunicationEngine {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  setUpAll(() {
    Get.testMode = true;
    Get.put(AuthController());
    Get.put<ICallRepository>(_FakeCallRepository());
    Get.put<SovereignCommunicationEngine>(_FakeSovereignEngine());
  });

  group('CallManager.executeTargetedNotificationDecline', () {
    test('1. idle local state (currentSession==null, ended) rejects ringing call', () async {
      final manager = CallManager.instance;
      expect(manager.currentSession.value, isNull);
      expect(manager.callStatus.value, CallStatus.ended);

      var rejectedCallId = '';
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'user-callee',
        conditionalRejectCall: (callId, userId) async {
          rejectedCallId = callId;
          return [
            {'id': callId, 'status': 'rejected'}
          ];
        },
      );

      final outcome = await manager.executeTargetedNotificationDecline(
        'call-1',
        executor: executor,
      );

      expect(outcome, BackgroundDeclineOutcome.confirmedRejected);
      expect(rejectedCallId, 'call-1');
      expect(shouldAcknowledgeBackgroundDecline(outcome), isTrue);
    });

    test('2. different authenticated user returns unauthorized without update', () async {
      final manager = CallManager.instance;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'wrong-user',
        conditionalRejectCall: (_, __) async => [],
        fetchCallStatus: (_) async => 'ringing',
      );

      final outcome = await manager.executeTargetedNotificationDecline(
        'call-2',
        executor: executor,
      );

      expect(outcome, BackgroundDeclineOutcome.unauthorized);
    });

    test('3. already terminal backend call returns alreadyTerminal idempotently', () async {
      final manager = CallManager.instance;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'user-callee',
        conditionalRejectCall: (_, __) async => [],
        fetchCallStatus: (_) async => 'ended',
      );

      final outcome = await manager.executeTargetedNotificationDecline(
        'call-3',
        executor: executor,
      );

      expect(outcome, BackgroundDeclineOutcome.alreadyTerminal);
      expect(manager.callStatus.value, CallStatus.ended);
    });

    test('4. declining old call leaves unrelated local state untouched', () async {
      final manager = CallManager.instance;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'user-callee',
        conditionalRejectCall: (callId, _) async => [
          {'id': callId, 'status': 'rejected'}
        ],
      );

      final outcome = await manager.executeTargetedNotificationDecline(
        'old-call-4',
        executor: executor,
      );

      expect(outcome, BackgroundDeclineOutcome.confirmedRejected);
      expect(manager.currentSession.value, isNull);
    });

    test('5. duplicate decline for same callId is idempotent', () async {
      final manager = CallManager.instance;
      var callCount = 0;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'user-callee',
        conditionalRejectCall: (callId, _) async {
          callCount++;
          if (callCount == 1) {
            return [
              {'id': callId, 'status': 'rejected'}
            ];
          }
          return [];
        },
        fetchCallStatus: (_) async => 'rejected',
      );

      final first = await manager.executeTargetedNotificationDecline(
        'call-5',
        executor: executor,
      );
      final second = await manager.executeTargetedNotificationDecline(
        'call-5',
        executor: executor,
      );

      expect(first, BackgroundDeclineOutcome.confirmedRejected);
      expect(second, BackgroundDeclineOutcome.alreadyTerminal);
    });

    test('6. transient network failure returns networkFailure without ack', () async {
      final manager = CallManager.instance;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => 'user-callee',
        conditionalRejectCall: (_, __) async => throw Exception('network'),
      );

      final outcome = await manager.executeTargetedNotificationDecline(
        'call-6',
        executor: executor,
      );

      expect(outcome, BackgroundDeclineOutcome.networkFailure);
      expect(shouldAcknowledgeBackgroundDecline(outcome), isFalse);
    });
  });
}
