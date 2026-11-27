import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/communication/pending_accept_offer_coordinator.dart';
import 'package:talkmate_ai/core/communication/realtime_subscription_coordinator.dart';

class _FakeChannelHandle implements ManagedRealtimeChannelHandle {
  @override
  final String channelIdentity;

  void Function(RealtimeSubscribeStatus status, Object? error)? _callback;
  int subscribeCalls = 0;
  final List<String> deliveredMessages = <String>[];

  _FakeChannelHandle(this.channelIdentity);

  @override
  void subscribe(
    void Function(RealtimeSubscribeStatus status, Object? error) callback,
  ) {
    subscribeCalls++;
    _callback = callback;
  }

  void emitStatus(RealtimeSubscribeStatus status, [Object? error]) {
    _callback?.call(status, error);
  }

  void emitMessageUpdate(String msgId) {
    deliveredMessages.add(msgId);
  }
}

void main() {
  const offerSdp1 =
      'v=0\r\no=- 111 2 IN IP4 127.0.0.1\r\na=ice-ufrag:U1\r\n';
  const restartOfferSdp =
      'v=0\r\no=- 222 3 IN IP4 127.0.0.1\r\na=ice-ufrag:U2\r\n';

  group('Phase 03.26A.3 — P0: Incoming Callee Offer & Acceptance Lifecycle', () {
    test('1. Offer arrives before acceptance: no PC while ringing, buffered, then accept creates 1 PC & 1 Answer', () async {
      final logs = <String>[];
      final coordinator = PendingAcceptOfferCoordinator(diagLog: logs.add);
      var pcCreations = 0;
      var answerPublishes = 0;

      // Offer arrives while ringing (hasUserAccepted = false).
      final ringingOutcome = await coordinator.processIncomingOffer(
        callId: 'call-g2',
        activeCallId: 'call-g2',
        remoteId: 'android-caller',
        offerSdp: offerSdp1,
        offerNegotiationId: 'neg-g2',
        isTerminated: false,
        hasUserAccepted: false,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          pcCreations++;
          return true;
        },
      );

      expect(ringingOutcome, PendingOfferProcessOutcome.bufferedAwaitingAccept);
      expect(pcCreations, 0);
      expect(answerPublishes, 0);

      final buffered = coordinator.getBufferedOffer('call-g2');
      expect(buffered, isNotNull);
      expect(buffered!.offerSdp, offerSdp1);
      expect(buffered.offerNegotiationId, 'neg-g2');
      expect(
        coordinator.offerStateOf(buffered.signalKey),
        PendingOfferState.buffered,
      );
      expect(coordinator.isOfferProcessed(buffered.signalKey), isFalse);

      // User accepts later -> acceptCall() executes through same coordinator.
      final acceptOutcome = await coordinator.processIncomingOffer(
        callId: 'call-g2',
        activeCallId: 'call-g2',
        remoteId: buffered.remoteId,
        offerSdp: buffered.offerSdp,
        offerNegotiationId: buffered.offerNegotiationId,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          expect(shouldSendAnswer, isTrue);
          pcCreations++;
          answerPublishes++;
          return true;
        },
      );

      expect(acceptOutcome, PendingOfferProcessOutcome.processed);
      expect(pcCreations, 1);
      expect(answerPublishes, 1);
      expect(
        coordinator.offerStateOf(buffered.signalKey),
        PendingOfferState.applied,
      );
      expect(coordinator.getBufferedOffer('call-g2'), isNull);
    });

    test('2. Acceptance arrives before Offer: pending accept preserved, Offer arrival triggers 1 PC & 1 Answer', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      var pcCreations = 0;
      var answerPublishes = 0;

      coordinator.recordPendingAccept('call-g1');
      expect(coordinator.isPendingAcceptFor('call-g1'), isTrue);

      final outcome = await coordinator.processIncomingOffer(
        callId: 'call-g1',
        activeCallId: 'call-g1',
        remoteId: 'android-caller',
        offerSdp: offerSdp1,
        offerNegotiationId: 'neg-g1',
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: false,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          expect(isPendingAccept, isTrue);
          expect(shouldSendAnswer, isTrue);
          pcCreations++;
          answerPublishes++;
          return true;
        },
      );

      expect(outcome, PendingOfferProcessOutcome.processed);
      expect(pcCreations, 1);
      expect(answerPublishes, 1);
      expect(coordinator.pendingAcceptCallId, isNull);
    });

    test('3. Offer followed by DB update without Offer preserves previously buffered Offer', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});

      await coordinator.processIncomingOffer(
        callId: 'call-preserve',
        activeCallId: 'call-preserve',
        remoteId: 'caller-1',
        offerSdp: offerSdp1,
        offerNegotiationId: 'neg-preserve',
        isTerminated: false,
        hasUserAccepted: false,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async =>
            true,
      );

      // Subsequent DB update arrives with empty/missing offerSdp.
      final emptyOutcome = await coordinator.processIncomingOffer(
        callId: 'call-preserve',
        activeCallId: 'call-preserve',
        remoteId: 'caller-1',
        offerSdp: '',
        isTerminated: false,
        hasUserAccepted: false,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async =>
            true,
      );

      expect(emptyOutcome, PendingOfferProcessOutcome.ignoredEmptyOffer);
      final preserved = coordinator.getBufferedOffer('call-preserve');
      expect(preserved, isNotNull);
      expect(preserved!.offerSdp, offerSdp1);
      expect(preserved.offerNegotiationId, 'neg-preserve');
    });

    test('4. Concurrent acceptCall() and _handleCallUpdate() cannot create duplicate PCs or duplicate Answers', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      final gate = Completer<void>();
      var initPeerCalls = 0;
      var answerPublishes = 0;

      final acceptFuture = coordinator.processIncomingOffer(
        callId: 'call-race',
        activeCallId: 'call-race',
        remoteId: 'caller-1',
        offerSdp: offerSdp1,
        offerNegotiationId: 'neg-race',
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          initPeerCalls++;
          await gate.future;
          answerPublishes++;
          return true;
        },
      );

      // Simultaneously, _handleCallUpdate() receives the same Offer (or even a
      // slightly different SDP string) for the same callId while in-flight.
      final dbUpdateFuture = coordinator.processIncomingOffer(
        callId: 'call-race',
        activeCallId: 'call-race',
        remoteId: 'caller-1',
        offerSdp: offerSdp1,
        offerNegotiationId: 'neg-race',
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          initPeerCalls++;
          answerPublishes++;
          return true;
        },
      );

      expect(
        await dbUpdateFuture,
        PendingOfferProcessOutcome.ignoredDuplicateInFlight,
      );
      gate.complete();
      expect(await acceptFuture, PendingOfferProcessOutcome.processed);
      expect(initPeerCalls, 1);
      expect(answerPublishes, 1);
    });

    test('5. PrepareFlushPolicy protects active-call PeerConnection while flushing stale/zombie peers', () {
      // Active call being accepted with its own peer -> DO NOT flush!
      expect(
        PrepareFlushPolicy.shouldForceFlushWebRTC(
          hasExistingPeers: true,
          isAudioSessionReady: false,
          activeCallId: 'call-active',
          isCallTerminated: false,
          hasPeerForActiveCall: true,
        ),
        isFalse,
      );

      // Stale/zombie peer from an older call (not belonging to active call) -> MUST flush!
      expect(
        PrepareFlushPolicy.shouldForceFlushWebRTC(
          hasExistingPeers: true,
          isAudioSessionReady: false,
          activeCallId: 'call-new',
          isCallTerminated: false,
          hasPeerForActiveCall: false,
        ),
        isTrue,
      );

      // Terminated call with leftover peers -> MUST flush!
      expect(
        PrepareFlushPolicy.shouldForceFlushWebRTC(
          hasExistingPeers: true,
          isAudioSessionReady: true,
          activeCallId: 'call-ended',
          isCallTerminated: true,
          hasPeerForActiveCall: true,
        ),
        isTrue,
      );

      // Clean idle state -> no flush needed.
      expect(
        PrepareFlushPolicy.shouldForceFlushWebRTC(
          hasExistingPeers: false,
          isAudioSessionReady: false,
          activeCallId: 'call-new',
          isCallTerminated: false,
          hasPeerForActiveCall: false,
        ),
        isFalse,
      );
    });

    test('6. Failed initialization transitions to failed (not applied) and allows clean retry', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      final key = PendingAcceptOfferCoordinator.buildOfferSignalKey(
        'call-fail',
        offerSdp1,
      );
      coordinator.recordPendingAccept('call-fail');

      final first = await coordinator.processIncomingOffer(
        callId: 'call-fail',
        activeCallId: 'call-fail',
        remoteId: 'caller-1',
        offerSdp: offerSdp1,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          throw StateError('setRemoteDescription transient error');
        },
      );

      expect(first, PendingOfferProcessOutcome.failed);
      expect(coordinator.offerStateOf(key), PendingOfferState.failed);
      expect(coordinator.isOfferProcessed(key), isFalse);
      expect(coordinator.isPendingAcceptFor('call-fail'), isTrue);
      expect(coordinator.getBufferedOffer('call-fail'), isNotNull);

      // Retry succeeds cleanly.
      final second = await coordinator.processIncomingOffer(
        callId: 'call-fail',
        activeCallId: 'call-fail',
        remoteId: 'caller-1',
        offerSdp: offerSdp1,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async =>
            true,
      );

      expect(second, PendingOfferProcessOutcome.processed);
      expect(coordinator.offerStateOf(key), PendingOfferState.applied);
      expect(coordinator.isOfferProcessed(key), isTrue);
      expect(coordinator.pendingAcceptCallId, isNull);
    });

    test('7. Duplicate Offers and stale callId callbacks are safely rejected', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      var runs = 0;

      expect(
        await coordinator.processIncomingOffer(
          callId: 'call-1',
          activeCallId: 'call-1',
          remoteId: 'caller-1',
          offerSdp: offerSdp1,
          isTerminated: false,
          hasUserAccepted: true,
          isLifecycleEligible: true,
          isIceRestart: false,
          executeOffer: ({
            required String signalKey,
            required bool isPendingAccept,
            required bool shouldSendAnswer,
          }) async {
            runs++;
            return true;
          },
        ),
        PendingOfferProcessOutcome.processed,
      );

      // Duplicate Offer after applied -> ignored.
      expect(
        await coordinator.processIncomingOffer(
          callId: 'call-1',
          activeCallId: 'call-1',
          remoteId: 'caller-1',
          offerSdp: offerSdp1,
          isTerminated: false,
          hasUserAccepted: true,
          isLifecycleEligible: true,
          isIceRestart: false,
          executeOffer: ({
            required String signalKey,
            required bool isPendingAccept,
            required bool shouldSendAnswer,
          }) async {
            runs++;
            return true;
          },
        ),
        PendingOfferProcessOutcome.ignoredAlreadyProcessed,
      );

      // Call changed to call-2 -> stale call-1 callback rejected.
      expect(
        await coordinator.processIncomingOffer(
          callId: 'call-1',
          activeCallId: 'call-2',
          remoteId: 'caller-1',
          offerSdp: restartOfferSdp,
          isTerminated: false,
          hasUserAccepted: true,
          isLifecycleEligible: true,
          isIceRestart: false,
          executeOffer: ({
            required String signalKey,
            required bool isPendingAccept,
            required bool shouldSendAnswer,
          }) async {
            runs++;
            return true;
          },
        ),
        PendingOfferProcessOutcome.ignoredStaleCall,
      );

      expect(runs, 1);
    });

    test('8. Existing ICE restart Offer path remains unblocked and independent of ringing buffer', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      var restartExecutions = 0;

      final outcome = await coordinator.processIncomingOffer(
        callId: 'call-active',
        activeCallId: 'call-active',
        remoteId: 'caller-1',
        offerSdp: restartOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: false,
        isIceRestart: true,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          restartExecutions++;
          return true;
        },
      );

      expect(outcome, PendingOfferProcessOutcome.processed);
      expect(restartExecutions, 1);
    });
  });

  group('Phase 03.26A.3 — P1: chat_message_state Realtime Subscription Stability', () {
    test('9 & 10. Short-lived subscribe->close flaps do NOT reset backoff and stop cleanly at maxRetries', () async {
      final logs = <String>[];
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'chat_message_state',
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 30),
        maxBackoff: const Duration(milliseconds: 120),
        stableSubscriptionWindow: const Duration(milliseconds: 300),
        random: math.Random(42),
        diagLog: logs.add,
      );

      final f1 = coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-1',
        createChannel: () {
          final h = _FakeChannelHandle('ui-state:dev-1#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );

      // Initial subscribe succeeds, then closes shortly after (< stableSubscriptionWindow).
      handles[0].emitStatus(RealtimeSubscribeStatus.subscribed);
      expect(await f1, RealtimeSubscriptionOutcome.subscribed);

      // Flap 1 -> attempt 1/3
      handles[0].emitStatus(RealtimeSubscribeStatus.closed);
      expect(coordinator.recoveryAttempts, 1);
      expect(coordinator.hasPendingRetry, isTrue);

      // Routine external re-call while backoff timer is active MUST NOT bypass backoff.
      final bypassOutcome = await coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-1',
        createChannel: () => throw StateError('must not bypass active backoff'),
        removeChannel: (_) async {},
      );
      expect(bypassOutcome, RealtimeSubscriptionOutcome.failed);
      expect(handles.length, 1);

      // Wait for retry #1 -> subscribes briefly -> closes immediately (< 300ms window).
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(handles.length, 2);
      handles[1].emitStatus(RealtimeSubscribeStatus.subscribed);
      // Still within stability window -> recoveryAttempts MUST remain 1!
      expect(coordinator.recoveryAttempts, 1);

      // Flap 2 -> attempt 2/3
      handles[1].emitStatus(RealtimeSubscribeStatus.closed);
      expect(coordinator.recoveryAttempts, 2);

      // Wait for retry #2 -> subscribes briefly -> closes immediately.
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(handles.length, 3);
      handles[2].emitStatus(RealtimeSubscribeStatus.subscribed);
      expect(coordinator.recoveryAttempts, 2);

      // Flap 3 -> attempt 3/3
      handles[2].emitStatus(RealtimeSubscribeStatus.closed);
      expect(coordinator.recoveryAttempts, 3);

      // Wait for retry #3 -> subscribes briefly -> closes -> EXHAUSTED! No 4th retry!
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(handles.length, 4);
      handles[3].emitStatus(RealtimeSubscribeStatus.subscribed);
      handles[3].emitStatus(RealtimeSubscribeStatus.closed);

      expect(coordinator.hasPendingRetry, isFalse);
      expect(
        logs.any((l) => l.contains('REALTIME_SUBSCRIPTION_RETRY_EXHAUSTED')),
        isTrue,
      );

      // Confirm no runaway recreation occurs afterwards.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(handles.length, 4);

      await coordinator.dispose();
    });

    test('11 & 13. Genuine recoverable failure reconnects, resets backoff after stable window, and delivers message updates', () async {
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'chat_message_state',
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 25),
        maxBackoff: const Duration(milliseconds: 100),
        stableSubscriptionWindow: const Duration(milliseconds: 60),
        random: math.Random(7),
        diagLog: (_) {},
      );

      final f1 = coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-2',
        createChannel: () {
          final h = _FakeChannelHandle('ui-state:dev-2#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );

      // Genuine failure on initial join.
      handles[0].emitStatus(RealtimeSubscribeStatus.channelError, 'socket reset');
      expect(await f1, RealtimeSubscriptionOutcome.failed);
      expect(coordinator.recoveryAttempts, 1);

      // Retry reconnects cleanly.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(handles.length, 2);
      handles[1].emitStatus(RealtimeSubscribeStatus.subscribed);
      expect(coordinator.isSubscribed, isTrue);

      // Normal message-state updates work on recovered channel.
      handles[1].emitMessageUpdate('msg-101');
      expect(handles[1].deliveredMessages, ['msg-101']);

      // After stableSubscriptionWindow elapses, recoveryAttempts resets to 0.
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(coordinator.recoveryAttempts, 0);

      await coordinator.dispose();
    });

    test('12. Reset (logout) and dispose cancel pending retries and prevent channel recreation', () async {
      final handles = <_FakeChannelHandle>[];
      final removed = <String>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'chat_message_state',
        maxRetries: 4,
        baseBackoff: const Duration(milliseconds: 40),
        maxBackoff: const Duration(milliseconds: 120),
        stableSubscriptionWindow: const Duration(milliseconds: 200),
        random: math.Random(3),
        diagLog: (_) {},
      );

      final f = coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-3',
        createChannel: () {
          final h = _FakeChannelHandle('ui-state:dev-3#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (h) async => removed.add(h.channelIdentity),
      );
      handles[0].emitStatus(RealtimeSubscribeStatus.closed);
      await f;
      expect(coordinator.hasPendingRetry, isTrue);

      // Logout calls reset() -> cancels retry and removes channel.
      await coordinator.reset();
      expect(coordinator.hasPendingRetry, isFalse);
      expect(removed, ['ui-state:dev-3#1']);

      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(handles.length, 1);

      // Dispose prevents any future subscriptions.
      await coordinator.dispose();
      final afterDispose = await coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-3',
        createChannel: () => _FakeChannelHandle('unexpected'),
        removeChannel: (_) async {},
      );
      expect(afterDispose, RealtimeSubscriptionOutcome.disposed);
      expect(handles.length, 1);
    });
  });
}
