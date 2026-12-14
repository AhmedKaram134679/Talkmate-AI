import 'dart:async';
import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/services/call/call_intent_gate.dart';

void main() {
  group('CallIntentPayload.tryParse', () {
    test('returns null for null or missing/empty callId or otherId', () {
      expect(CallIntentPayload.tryParse(null), isNull);
      expect(CallIntentPayload.tryParse({'otherId': 'u2'}), isNull);
      expect(
        CallIntentPayload.tryParse({'callId': '  ', 'otherId': 'u2'}),
        isNull,
      );
      expect(CallIntentPayload.tryParse({'callId': 'c1'}), isNull);
      expect(
        CallIntentPayload.tryParse({'callId': 'c1', 'otherId': ''}),
        isNull,
      );
    });

    test('normalizes defaults for action, route, and eventId', () {
      final payload = CallIntentPayload.tryParse({
        'callId': 'c1',
        'otherId': 'u2',
        'isIncoming': true,
      });

      expect(payload, isNotNull);
      expect(payload!.callId, 'c1');
      expect(payload.otherId, 'u2');
      expect(payload.action, 'open');
      expect(payload.route, '/call_ringing');
      expect(payload.eventId, 'c1:open');
      expect(payload.isIncoming, isTrue);
      expect(payload.isVideo, isFalse);
    });
  });

  group('CallIntentGate', () {
    late CallIntentGate gate;
    late List<String> navigatedRoutes;
    late List<Map<String, dynamic>> navigatedArgs;
    late List<String> acceptedCalls;
    late List<String> declinedCalls;
    late List<String> endedCalls;
    late List<String?> acknowledgedEventIds;

    setUp(() {
      gate = CallIntentGate();
      navigatedRoutes = [];
      navigatedArgs = [];
      acceptedCalls = [];
      declinedCalls = [];
      endedCalls = [];
      acknowledgedEventIds = [];
    });

    Future<CallIntentProcessResult> runProcess({
      Map<dynamic, dynamic>? pendingAction,
      Map<dynamic, dynamic>? callIntent,
      Queue<Map<dynamic, dynamic>>? intentQueue,
      CallStatus? remoteStatus = CallStatus.ringing,
      bool throwOnFetchStatus = false,
      Completer<CallStatus?>? statusCompleter,
      String? activeCallId,
      CallStatus? activeCallStatus = CallStatus.ended,
      String currentRoute = '/home',
    }) {
      return gate.process(
        fetchPendingAction: () async => pendingAction,
        fetchCallIntent: () async =>
            intentQueue != null ? (intentQueue.isEmpty ? null : intentQueue.first) : callIntent,
        clearCallIntent: (eventId) async {
          acknowledgedEventIds.add(eventId);
          if (intentQueue != null && eventId != null) {
            intentQueue.removeWhere(
              (item) =>
                  (item['eventId'] ?? '${item['callId']}:${item['action'] ?? 'open'}') ==
                  eventId,
            );
          }
        },
        fetchCallStatus: (callId) async {
          if (statusCompleter != null) {
            return statusCompleter.future;
          }
          if (throwOnFetchStatus) {
            throw Exception('network error');
          }
          return remoteStatus;
        },
        getActiveCallId: () => activeCallId,
        getActiveCallStatus: () => activeCallStatus,
        getCurrentRoute: () => currentRoute,
        onNavigate: (route, args) async {
          navigatedRoutes.add(route);
          navigatedArgs.add(args);
        },
        onAcceptCall: (callId) async {
          acceptedCalls.add(callId);
        },
        onDeclineCall: (callId) async {
          declinedCalls.add(callId);
        },
        onEndCall: (callId) async {
          endedCalls.add(callId);
        },
      );
    }

    test('navigates to /call_ringing and acknowledges exact eventId when ringing',
        () async {
      final result = await runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'isVideo': false,
          'action': 'open',
        },
        remoteStatus: CallStatus.ringing,
      );

      expect(result.outcome, CallIntentOutcome.navigated);
      expect(acknowledgedEventIds, ['call-1:open']);
      expect(navigatedRoutes, ['/call_ringing']);
      expect(navigatedArgs.single['callId'], 'call-1');
      expect(acceptedCalls, isEmpty);
    });

    test('rejects non-ringing remote statuses and acknowledges them', () async {
      for (final status in [
        CallStatus.accepted,
        CallStatus.ongoing,
        CallStatus.ended,
        CallStatus.rejected,
        CallStatus.missed,
        CallStatus.failed,
        null,
      ]) {
        final localGate = CallIntentGate();
        final navigated = <String>[];
        final acked = <String?>[];
        final callId = 'call-${status?.name ?? "null"}';
        final result = await localGate.process(
          fetchPendingAction: () async => null,
          fetchCallIntent: () async => {
            'callId': callId,
            'otherId': 'user-2',
            'isIncoming': true,
          },
          clearCallIntent: (eventId) async => acked.add(eventId),
          fetchCallStatus: (_) async => status,
          getActiveCallId: () => null,
          getActiveCallStatus: () => CallStatus.ended,
          getCurrentRoute: () => '/home',
          onNavigate: (route, _) async => navigated.add(route),
          onAcceptCall: (_) async {},
          onDeclineCall: (_) async {},
          onEndCall: (_) async {},
        );

        expect(result.outcome, CallIntentOutcome.ignoredNonRinging);
        expect(navigated, isEmpty);
        expect(acked, ['$callId:open']);
      }
    });

    test('terminal active statuses (ended, missed, rejected, failed) do not block new incoming call',
        () async {
      for (final terminalStatus in [
        CallStatus.ended,
        CallStatus.missed,
        CallStatus.rejected,
        CallStatus.failed,
      ]) {
        final localGate = CallIntentGate();
        final navigated = <String>[];
        final result = await localGate.process(
          fetchPendingAction: () async => null,
          fetchCallIntent: () async => {
            'callId': 'new-call-${terminalStatus.name}',
            'otherId': 'user-3',
            'isIncoming': true,
            'action': 'open',
          },
          clearCallIntent: (_) async {},
          fetchCallStatus: (_) async => CallStatus.ringing,
          getActiveCallId: () => 'old-call-id',
          getActiveCallStatus: () => terminalStatus,
          getCurrentRoute: () => '/home',
          onNavigate: (route, _) async => navigated.add(route),
          onAcceptCall: (_) async {},
          onDeclineCall: (_) async {},
          onEndCall: (_) async {},
        );

        expect(
          result.outcome,
          CallIntentOutcome.navigated,
          reason: 'Terminal status ${terminalStatus.name} must not block new call',
        );
        expect(navigated, ['/call_ringing']);
      }
    });

    test('non-terminal active statuses (ringing, accepted, ongoing) block unrelated incoming calls',
        () async {
      for (final activeStatus in [
        CallStatus.ringing,
        CallStatus.accepted,
        CallStatus.ongoing,
      ]) {
        final localGate = CallIntentGate();
        final navigated = <String>[];
        final result = await localGate.process(
          fetchPendingAction: () async => null,
          fetchCallIntent: () async => {
            'callId': 'unrelated-call-${activeStatus.name}',
            'otherId': 'user-3',
            'isIncoming': true,
            'action': 'open',
          },
          clearCallIntent: (_) async {},
          fetchCallStatus: (_) async => CallStatus.ringing,
          getActiveCallId: () => 'active-call-id',
          getActiveCallStatus: () => activeStatus,
          getCurrentRoute: () => '/home',
          onNavigate: (route, _) async => navigated.add(route),
          onAcceptCall: (_) async {},
          onDeclineCall: (_) async {},
          onEndCall: (_) async {},
        );

        expect(
          result.outcome,
          CallIntentOutcome.blockedByActiveSession,
          reason: 'Active status ${activeStatus.name} must block unrelated call',
        );
        expect(navigated, isEmpty);
      }
    });

    test('executes acceptCall automatically once and deduplicates duplicate delivery',
        () async {
      final first = await runProcess(
        callIntent: {
          'callId': 'call-accept-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'accept',
        },
        remoteStatus: CallStatus.ringing,
      );
      expect(first.outcome, CallIntentOutcome.accepted);
      expect(acceptedCalls, ['call-accept-1']);
      expect(acknowledgedEventIds, ['call-accept-1:accept']);
      expect(navigatedRoutes, isEmpty);

      final duplicate = await runProcess(
        callIntent: {
          'callId': 'call-accept-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'accept',
        },
        remoteStatus: CallStatus.ringing,
      );
      expect(duplicate.outcome, CallIntentOutcome.duplicateEvent);
      expect(acceptedCalls, ['call-accept-1']);
    });

    test('open and accept for the same call remain distinct events', () async {
      final firstOpen = await runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'open',
        },
      );
      expect(firstOpen.outcome, CallIntentOutcome.navigated);

      final secondOpen = await runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'open',
        },
      );
      expect(secondOpen.outcome, CallIntentOutcome.duplicateEvent);

      final accept = await runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'accept',
        },
        activeCallId: 'call-1',
        activeCallStatus: CallStatus.ringing,
      );
      expect(accept.outcome, CallIntentOutcome.accepted);
      expect(acceptedCalls, ['call-1']);
      expect(acknowledgedEventIds, [
        'call-1:open',
        'call-1:open',
        'call-1:accept',
      ]);
    });

    test('transient fetchCallStatus failure retains pending event and allows retry',
        () async {
      final queue = Queue<Map<dynamic, dynamic>>.from([
        {
          'callId': 'call-retry-1',
          'otherId': 'user-2',
          'isIncoming': true,
          'action': 'open',
          'eventId': 'call-retry-1:open',
        },
      ]);

      final failed = await runProcess(
        intentQueue: queue,
        throwOnFetchStatus: true,
      );
      expect(failed.outcome, CallIntentOutcome.validationFailed);
      expect(gate.isChecking, isFalse);
      expect(acknowledgedEventIds, isEmpty);
      expect(queue.length, 1);
      expect(navigatedRoutes, isEmpty);

      final retried = await runProcess(
        intentQueue: queue,
        remoteStatus: CallStatus.ringing,
      );
      expect(retried.outcome, CallIntentOutcome.navigated);
      expect(acknowledgedEventIds, ['call-retry-1:open']);
      expect(queue, isEmpty);
      expect(navigatedRoutes, ['/call_ringing']);
    });

    test('two queued calls before init are both processed without A ack clearing B',
        () async {
      final queue = Queue<Map<dynamic, dynamic>>.from([
        {
          'callId': 'call-A',
          'otherId': 'user-A',
          'isIncoming': true,
          'action': 'open',
          'eventId': 'call-A:open',
        },
        {
          'callId': 'call-B',
          'otherId': 'user-B',
          'isIncoming': true,
          'action': 'open',
          'eventId': 'call-B:open',
        },
      ]);

      final firstResult = await runProcess(
        intentQueue: queue,
        remoteStatus: CallStatus.ringing,
        activeCallId: null,
        activeCallStatus: CallStatus.ended,
      );
      expect(firstResult.outcome, CallIntentOutcome.navigated);
      expect(firstResult.callId, 'call-A');
      expect(acknowledgedEventIds, ['call-A:open']);
      expect(queue.length, 1);
      expect(queue.first['callId'], 'call-B');

      // Now call-A is active/ringing; call-B is still retained and blocked cleanly.
      final secondResult = await runProcess(
        intentQueue: queue,
        remoteStatus: CallStatus.ringing,
        activeCallId: 'call-A',
        activeCallStatus: CallStatus.ringing,
      );
      expect(secondResult.outcome, CallIntentOutcome.blockedByActiveSession);
      expect(secondResult.callId, 'call-B');
      expect(acknowledgedEventIds, ['call-A:open', 'call-B:open']);
      expect(queue, isEmpty);
    });

    test('prevents concurrent reentrancy while validation is in flight',
        () async {
      final completer = Completer<CallStatus?>();
      final firstFuture = runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
        },
        statusCompleter: completer,
      );

      final concurrentResult = await runProcess(
        callIntent: {
          'callId': 'call-1',
          'otherId': 'user-2',
          'isIncoming': true,
        },
      );
      expect(concurrentResult.outcome, CallIntentOutcome.skippedInFlight);

      completer.complete(CallStatus.ringing);
      final firstResult = await firstFuture;
      expect(firstResult.outcome, CallIntentOutcome.navigated);
      expect(gate.isChecking, isFalse);
    });

    test('preserves exact callId for decline/end and ignores stale mismatches',
        () async {
      final staleDecline = await runProcess(
        pendingAction: {'action': 'decline', 'callId': 'call-old'},
        activeCallId: 'call-active',
        activeCallStatus: CallStatus.ongoing,
      );
      expect(staleDecline.pendingActionHandled, isNull);
      expect(declinedCalls, isEmpty);

      final validDecline = await runProcess(
        pendingAction: {'action': 'decline', 'callId': 'call-ringing'},
        activeCallId: null,
        activeCallStatus: CallStatus.ended,
      );
      expect(validDecline.pendingActionHandled, 'decline:call-ringing');
      expect(declinedCalls, ['call-ringing']);

      final validEnd = await runProcess(
        pendingAction: {'action': 'end', 'callId': 'call-active'},
        activeCallId: 'call-active',
        activeCallStatus: CallStatus.ongoing,
      );
      expect(validEnd.pendingActionHandled, 'end:call-active');
      expect(endedCalls, ['call-active']);
    });
  });
}
