import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_call_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CALL-01: Call Lifecycle & Atomic Transitions', () {
    late MockCallRepository repo;

    setUp(() {
      repo = MockCallRepository.instance;
    });

    test('1. Call status transitions from ringing to ongoing then ended atomically', () async {
      final call = await repo.createCall(
        senderId: 'caller_1',
        receiverId: 'callee_1',
        isVideo: false,
      );
      expect(call.status, equals(CallStatus.ringing));
      expect(call.status.isTerminal, isFalse);

      await repo.updateStatus(call.id, CallStatus.ongoing);
      final ongoingCall = await repo.getById(call.id);
      expect(ongoingCall?.status, equals(CallStatus.ongoing));
      expect(ongoingCall?.startedAt, isNotNull);
      expect(ongoingCall?.status.isTerminal, isFalse);

      await repo.updateStatus(call.id, CallStatus.ended);
      final endedCall = await repo.getById(call.id);
      expect(endedCall?.status, equals(CallStatus.ended));
      expect(endedCall?.endedAt, isNotNull);
      expect(endedCall?.status.isTerminal, isTrue);
    });

    test('2. Declining a call transitions remote state to rejected with endedAt timestamp', () async {
      final call = await repo.createCall(
        senderId: 'caller_2',
        receiverId: 'callee_2',
        isVideo: true,
      );
      expect(call.status, equals(CallStatus.ringing));

      // Callee declines call
      await repo.updateStatus(call.id, CallStatus.rejected);

      final declinedCall = await repo.getById(call.id);
      expect(declinedCall?.status, equals(CallStatus.rejected));
      expect(declinedCall?.endedAt, isNotNull);
      expect(declinedCall?.status.isTerminal, isTrue);
    });

    test('3. Repeated decline or end requests are idempotent', () async {
      final call = await repo.createCall(
        senderId: 'caller_3',
        receiverId: 'callee_3',
      );

      await repo.updateStatus(call.id, CallStatus.rejected);
      final firstDecline = await repo.getById(call.id);
      final endedTimestamp = firstDecline?.endedAt;
      expect(firstDecline?.status, equals(CallStatus.rejected));

      // Repeated decline
      await repo.updateStatus(call.id, CallStatus.rejected);
      final secondDecline = await repo.getById(call.id);
      expect(secondDecline?.status, equals(CallStatus.rejected));
      expect(secondDecline?.endedAt, equals(endedTimestamp));

      // Subsequent attempt to change terminal state
      await repo.updateStatus(call.id, CallStatus.ended);
      final afterEndAttempt = await repo.getById(call.id);
      expect(afterEndAttempt?.status, equals(CallStatus.rejected));
    });

    test('4. Late or duplicated signaling events cannot resurrect an ended call', () async {
      final call = await repo.createCall(
        senderId: 'caller_4',
        receiverId: 'callee_4',
      );

      // Call is ended
      await repo.updateStatus(call.id, CallStatus.ended);
      final endedCall = await repo.getById(call.id);
      expect(endedCall?.status, equals(CallStatus.ended));
      expect(endedCall?.status.isTerminal, isTrue);

      // Late event arrives trying to set status back to ringing or ongoing
      await repo.updateStatus(call.id, CallStatus.ringing);
      var check = await repo.getById(call.id);
      expect(check?.status, equals(CallStatus.ended),
          reason: 'A late ringing event must not revert a terminal ended call');

      await repo.updateStatus(call.id, CallStatus.ongoing);
      check = await repo.getById(call.id);
      expect(check?.status, equals(CallStatus.ended),
          reason: 'A late ongoing event must not revert a terminal ended call');
    });

    test('5. Concurrent termination requests converge on terminal state', () async {
      final call = await repo.createCall(
        senderId: 'caller_5',
        receiverId: 'callee_5',
      );

      // Both caller and callee terminate/decline at nearly identical timestamps
      final futures = [
        repo.updateStatus(call.id, CallStatus.rejected),
        repo.updateStatus(call.id, CallStatus.ended),
      ];

      await Future.wait(futures);

      final finalCall = await repo.getById(call.id);
      expect(finalCall?.status.isTerminal, isTrue);
      expect(finalCall?.endedAt, isNotNull);
    });

    test('6. Both participants stream streams update when call state updates', () async {
      final call = await repo.createCall(
        senderId: 'caller_6',
        receiverId: 'callee_6',
      );

      final callerStream = repo.watchUserCalls('caller_6');
      final calleeStream = repo.watchUserCalls('callee_6');

      final callerFuture = callerStream
          .firstWhere((list) => list.any((c) => c.id == call.id && c.status == CallStatus.rejected));
      final calleeFuture = calleeStream
          .firstWhere((list) => list.any((c) => c.id == call.id && c.status == CallStatus.rejected));

      await repo.updateStatus(call.id, CallStatus.rejected);

      final callerEvents = await callerFuture.timeout(const Duration(seconds: 3));
      final calleeEvents = await calleeFuture.timeout(const Duration(seconds: 3));

      expect(callerEvents.firstWhere((c) => c.id == call.id).status, equals(CallStatus.rejected));
      expect(calleeEvents.firstWhere((c) => c.id == call.id).status, equals(CallStatus.rejected));
    });
  });

  group('CALL-02: Foreground Service & Task Lifecycle Specifications', () {
    test('1. CallStatus enum correctly classifies terminal vs non-terminal states', () {
      expect(CallStatus.ringing.isTerminal, isFalse);
      expect(CallStatus.accepted.isTerminal, isFalse);
      expect(CallStatus.ongoing.isTerminal, isFalse);
      expect(CallStatus.ended.isTerminal, isTrue);
      expect(CallStatus.rejected.isTerminal, isTrue);
      expect(CallStatus.missed.isTerminal, isTrue);
      expect(CallStatus.failed.isTerminal, isTrue);
    });

    test('2. CallSession preserves timestamps and properties across copyWith', () {
      final now = DateTime.now();
      final call = CallSession(
        id: 'test_session_props',
        senderId: 'sender_a',
        receiverId: 'receiver_b',
        type: CallType.video,
        status: CallStatus.ringing,
        createdAt: now,
      );

      final ongoing = call.copyWith(
        status: CallStatus.ongoing,
        startedAt: now.add(const Duration(seconds: 2)),
      );

      expect(ongoing.id, equals('test_session_props'));
      expect(ongoing.isVideo, isTrue);
      expect(ongoing.isAudio, isFalse);
      expect(ongoing.status, equals(CallStatus.ongoing));
      expect(ongoing.startedAt, isNotNull);
      expect(ongoing.endedAt, isNull);

      final ended = ongoing.copyWith(
        status: CallStatus.ended,
        endedAt: now.add(const Duration(seconds: 15)),
      );
      expect(ended.status, equals(CallStatus.ended));
      expect(ended.status.isTerminal, isTrue);
      expect(ended.endedAt, isNotNull);
    });
  });

  group('CALL-03.1: Acceptance Guard & Transition Protection Tests', () {
    test('1. Incoming ringing -> accepted transition succeeds and updates status', () async {
      final repo = MockCallRepository.instance;
      final call = await repo.createCall(
        senderId: 'caller_acc',
        receiverId: 'callee_acc',
      );
      expect(call.status, equals(CallStatus.ringing));

      // Callee accepts
      await repo.updateStatus(call.id, CallStatus.accepted);
      final acceptedCall = await repo.getById(call.id);

      expect(acceptedCall?.status, equals(CallStatus.accepted));
      expect(acceptedCall?.status.isTerminal, isFalse);
    });

    test('2. Acceptance is idempotent and caller receives accepted status', () async {
      final repo = MockCallRepository.instance;
      final call = await repo.createCall(
        senderId: 'caller_idemp',
        receiverId: 'callee_idemp',
      );

      final callerStream = repo.watchUserCalls('caller_idemp');
      final callerFuture = callerStream.firstWhere(
        (list) => list.any((c) => c.id == call.id && c.status == CallStatus.accepted),
      );

      await repo.updateStatus(call.id, CallStatus.accepted);
      // Duplicate accept call
      await repo.updateStatus(call.id, CallStatus.accepted);

      final list = await callerFuture.timeout(const Duration(seconds: 3));
      final updated = list.firstWhere((c) => c.id == call.id);
      expect(updated.status, equals(CallStatus.accepted));
    });

    test('3. Normal decline marks status as rejected and isTerminal is true', () async {
      final repo = MockCallRepository.instance;
      final call = await repo.createCall(
        senderId: 'caller_dec',
        receiverId: 'callee_dec',
      );

      await repo.updateStatus(call.id, CallStatus.rejected);
      final rejected = await repo.getById(call.id);

      expect(rejected?.status, equals(CallStatus.rejected));
      expect(rejected?.status.isTerminal, isTrue);
      expect(rejected?.endedAt, isNotNull);
    });
  });
}
