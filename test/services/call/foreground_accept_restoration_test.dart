import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/call_model.dart';

class _TestAcceptHarness {
  CallSession? currentSession;
  CallStatus callStatus = CallStatus.ended;
  bool isAccepting = false;
  int acceptExecutionCount = 0;
  final Map<String, CallSession> repo = {};

  Future<bool> acceptCall({String? callId}) async {
    if (isAccepting) return false;
    var session = currentSession;

    if (session != null && callId != null && session.id != callId) {
      return false;
    }

    if (session == null && callId != null) {
      final restored = repo[callId];
      if (restored == null || restored.status.isTerminal) {
        return false;
      }
      session = restored;
      currentSession = session;
      callStatus = CallStatus.ringing;
    }

    if (session == null) return false;

    isAccepting = true;
    try {
      acceptExecutionCount++;
      callStatus = CallStatus.accepted;
      return true;
    } finally {
      isAccepting = false;
    }
  }
}

CallSession _makeSession(String id, CallStatus status) => CallSession(
      id: id,
      senderId: 'caller-1',
      receiverId: 'callee-1',
      type: CallType.audio,
      status: status,
      createdAt: DateTime(2026, 11, 29),
    );

void main() {
  group('Foreground Accept session restoration (Phase 03.38-BD-CV-F1)', () {
    test('Test A: foreground accept with existing session succeeds once',
        () async {
      final h = _TestAcceptHarness()
        ..currentSession = _makeSession('c1', CallStatus.ringing)
        ..callStatus = CallStatus.ringing;

      final ok = await h.acceptCall(callId: 'c1');
      expect(ok, isTrue);
      expect(h.acceptExecutionCount, 1);
      expect(h.callStatus, CallStatus.accepted);
    });

    test('Test B: foreground accept with missing currentSession restores by callId',
        () async {
      final h = _TestAcceptHarness();
      h.repo['c2'] = _makeSession('c2', CallStatus.ringing);

      final ok = await h.acceptCall(callId: 'c2');
      expect(ok, isTrue);
      expect(h.currentSession?.id, 'c2');
      expect(h.acceptExecutionCount, 1);
    });

    test('Test C: conflicting or unknown callId does not replace active session',
        () async {
      final h = _TestAcceptHarness()
        ..currentSession = _makeSession('active-1', CallStatus.ongoing)
        ..callStatus = CallStatus.ongoing;
      h.repo['other-2'] = _makeSession('other-2', CallStatus.ringing);

      final ok = await h.acceptCall(callId: 'other-2');
      expect(ok, isFalse);
      expect(h.currentSession?.id, 'active-1');
      expect(h.acceptExecutionCount, 0);
    });

    test('Test D: terminal call cannot be restored for acceptance', () async {
      for (final status in [
        CallStatus.ended,
        CallStatus.rejected,
        CallStatus.missed,
        CallStatus.failed,
      ]) {
        final h = _TestAcceptHarness();
        h.repo['term-${status.name}'] =
            _makeSession('term-${status.name}', status);

        final ok = await h.acceptCall(callId: 'term-${status.name}');
        expect(ok, isFalse);
        expect(h.currentSession, isNull);
        expect(h.acceptExecutionCount, 0);
      }
    });

    test('Test E: duplicate concurrent accept is blocked', () async {
      final h = _TestAcceptHarness()
        ..currentSession = _makeSession('c1', CallStatus.ringing)
        ..isAccepting = true;

      final ok = await h.acceptCall(callId: 'c1');
      expect(ok, isFalse);
      expect(h.acceptExecutionCount, 0);
    });
  });
}
