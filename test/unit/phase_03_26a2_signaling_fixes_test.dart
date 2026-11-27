import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/call_db_stream_retry_coordinator.dart';
import 'package:talkmate_ai/core/communication/communication_controller.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/pending_accept_offer_coordinator.dart';

void main() {
  group('Phase 03.26A.2 — P0: PendingAcceptOfferCoordinator', () {
    const sampleOfferSdp = 'v=0\r\no=- 12345 2 IN IP4 127.0.0.1\r\na=ice-ufrag:U1\r\n';

    test('Pending accept BEFORE Offer arrival initializes peer once, sends Answer once, and clears pending accept', () async {
      final logs = <String>[];
      final coordinator = PendingAcceptOfferCoordinator(diagLog: logs.add);

      // Step 1: Callee accepts before Offer is present in DB (Test F Attempt 1 repro).
      coordinator.recordPendingAccept('call-attempt-1');
      expect(coordinator.isPendingAcceptFor('call-attempt-1'), isTrue);
      expect(logs.any((l) => l.contains('PENDING_ACCEPT_RECORDED')), isTrue);

      var initPeerCalls = 0;
      var sentAnswerCalls = 0;

      // Step 2: Offer arrives later while no PeerConnection exists yet.
      final outcome = await coordinator.processIncomingOffer(
        callId: 'call-attempt-1',
        activeCallId: 'call-attempt-1',
        offerSdp: sampleOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: false, // Even if lifecycle already moved past idle
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          expect(isPendingAccept, isTrue);
          expect(shouldSendAnswer, isTrue);
          initPeerCalls++;
          if (shouldSendAnswer) sentAnswerCalls++;
          return true;
        },
      );

      expect(outcome, PendingOfferProcessOutcome.processed);
      expect(initPeerCalls, 1);
      expect(sentAnswerCalls, 1);
      expect(coordinator.pendingAcceptCallId, isNull);
      expect(
        coordinator.isOfferProcessed(
          PendingAcceptOfferCoordinator.buildOfferSignalKey(
            'call-attempt-1',
            sampleOfferSdp,
          ),
        ),
        isTrue,
      );
      expect(
        logs.any((l) => l.contains('OFFER_RECEIVED_AFTER_PENDING_ACCEPT')),
        isTrue,
      );
      expect(
        logs.any((l) => l.contains('PENDING_ACCEPT_OFFER_COMPLETED')),
        isTrue,
      );

      // Step 3: Duplicate Offer delivery after completion is suppressed.
      final dupOutcome = await coordinator.processIncomingOffer(
        callId: 'call-attempt-1',
        activeCallId: 'call-attempt-1',
        offerSdp: sampleOfferSdp,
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
          return true;
        },
      );
      expect(dupOutcome, PendingOfferProcessOutcome.ignoredAlreadyProcessed);
      expect(initPeerCalls, 1);
      expect(sentAnswerCalls, 1);
    });

    test('Offer arrival BEFORE user accepts buffers Offer without creating initial callee PeerConnection', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      var initCalls = 0;
      var answerCalls = 0;

      final outcome = await coordinator.processIncomingOffer(
        callId: 'call-offer-first',
        activeCallId: 'call-offer-first',
        remoteId: 'caller-1',
        offerSdp: sampleOfferSdp,
        offerNegotiationId: 'neg-1',
        isTerminated: false,
        hasUserAccepted: false,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          initCalls++;
          if (shouldSendAnswer) answerCalls++;
          return true;
        },
      );

      expect(outcome, PendingOfferProcessOutcome.bufferedAwaitingAccept);
      expect(initCalls, 0);
      expect(answerCalls, 0);
      expect(coordinator.getBufferedOffer('call-offer-first')?.offerSdp, sampleOfferSdp);
    });

    test('Concurrent duplicate Offer deliveries while in-flight are suppressed without duplicate PC/Answer', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      coordinator.recordPendingAccept('call-concurrent');
      final gate = Completer<void>();
      var executions = 0;

      final f1 = coordinator.processIncomingOffer(
        callId: 'call-concurrent',
        activeCallId: 'call-concurrent',
        offerSdp: sampleOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          executions++;
          await gate.future;
          return true;
        },
      );

      final f2 = coordinator.processIncomingOffer(
        callId: 'call-concurrent',
        activeCallId: 'call-concurrent',
        offerSdp: sampleOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          executions++;
          return true;
        },
      );

      expect(await f2, PendingOfferProcessOutcome.ignoredDuplicateInFlight);
      gate.complete();
      expect(await f1, PendingOfferProcessOutcome.processed);
      expect(executions, 1);
    });

    test('Transient failure does NOT mark Offer processed or clear pendingAccept, allowing clean retry', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      coordinator.recordPendingAccept('call-retry');
      var attempts = 0;

      final failedOutcome = await coordinator.processIncomingOffer(
        callId: 'call-retry',
        activeCallId: 'call-retry',
        offerSdp: sampleOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          attempts++;
          throw StateError('transient media init failure');
        },
      );

      expect(failedOutcome, PendingOfferProcessOutcome.failed);
      expect(coordinator.isPendingAcceptFor('call-retry'), isTrue);
      expect(
        coordinator.isOfferProcessed(
          PendingAcceptOfferCoordinator.buildOfferSignalKey(
            'call-retry',
            sampleOfferSdp,
          ),
        ),
        isFalse,
      );

      // Retry succeeds cleanly.
      final retryOutcome = await coordinator.processIncomingOffer(
        callId: 'call-retry',
        activeCallId: 'call-retry',
        offerSdp: sampleOfferSdp,
        isTerminated: false,
        hasUserAccepted: true,
        isLifecycleEligible: true,
        isIceRestart: false,
        executeOffer: ({
          required String signalKey,
          required bool isPendingAccept,
          required bool shouldSendAnswer,
        }) async {
          attempts++;
          expect(isPendingAccept, isTrue);
          expect(shouldSendAnswer, isTrue);
          return true;
        },
      );

      expect(retryOutcome, PendingOfferProcessOutcome.processed);
      expect(attempts, 2);
      expect(coordinator.pendingAcceptCallId, isNull);
    });

    test('Terminated call and stale callId Offers are ignored safely', () async {
      final coordinator = PendingAcceptOfferCoordinator(diagLog: (_) {});
      coordinator.recordPendingAccept('call-new');

      expect(
        await coordinator.processIncomingOffer(
          callId: 'call-old',
          activeCallId: 'call-new',
          offerSdp: sampleOfferSdp,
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
        ),
        PendingOfferProcessOutcome.ignoredStaleCall,
      );

      expect(
        await coordinator.processIncomingOffer(
          callId: 'call-new',
          activeCallId: 'call-new',
          offerSdp: sampleOfferSdp,
          isTerminated: true,
          hasUserAccepted: true,
          isLifecycleEligible: true,
          isIceRestart: false,
          executeOffer: ({
            required String signalKey,
            required bool isPendingAccept,
            required bool shouldSendAnswer,
          }) async =>
              true,
        ),
        PendingOfferProcessOutcome.ignoredTerminated,
      );
    });
  });

  group('Phase 03.26A.2 — P1: Consecutive Call Negotiation CID & Cross-Device Generation', () {
    const candWin1 =
        'candidate:10 1 udp 2122260223 192.168.1.50 51000 typ host generation 0 ufrag UWIN1';
    const candWin2 =
        'candidate:11 1 udp 1686052607 203.0.113.50 52000 typ srflx raddr 192.168.1.50 rport 51000 generation 0 ufrag UWIN1';
    const candAnd1 =
        'candidate:20 1 udp 2122260223 192.168.1.60 61000 typ host generation 0 ufrag UAND1';

    test('Consecutive calls generate distinct CIDs after reset and reject delayed Call 1 events', () async {
      // Call 1 creates CID1.
      final call1Cid = NegotiationIdentityHelper.resolveForInitPeer(
        isInitiator: true,
        peerId: 'win-peer',
        nowMs: 1000,
      );
      expect(call1Cid, 'neg-win-peer-1000');

      // leaveSession clears currentNegotiationId -> null before Call 2.
      final call2Cid = NegotiationIdentityHelper.resolveForInitPeer(
        isInitiator: true,
        peerId: 'win-peer',
        nowMs: 2000,
      );
      expect(call2Cid, 'neg-win-peer-2000');
      expect(call2Cid, isNot(call1Cid));

      // IceCandidateDeliveryCoordinator rejects delayed Call 1 CID during Call 2.
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      var applied = 0;
      const call2Ctx = ActiveCandidateContext(
        activeCallId: 'call-2',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 2,
        activeNegotiationCid: 'neg-win-peer-2000',
        activeRemoteIceUfrag: 'UWIN1',
      );

      final staleCidResult = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-2',
          peerId: 'win-peer',
          candidate: candWin1,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1,
          negotiationCid: 'neg-win-peer-1000', // Stale Call 1 CID
        ),
        context: call2Ctx,
        applyOrBuffer: (_, __) async {
          applied++;
          return true;
        },
      );
      expect(staleCidResult, IceCandidateIngressOutcome.rejectedStaleNegotiationCid);
      expect(applied, 0);

      // Valid Call 2 CID succeeds.
      final validResult = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-2',
          peerId: 'win-peer',
          candidate: candWin1,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1,
          negotiationCid: 'neg-win-peer-2000',
        ),
        context: call2Ctx,
        applyOrBuffer: (_, __) async {
          applied++;
          return true;
        },
      );
      expect(validResult, IceCandidateIngressOutcome.applied);
      expect(applied, 1);
    });

    test('Cross-device peerGeneration: Android (localGen=2) accepts Windows (senderGen=1) and vice versa', () async {
      final androidCoordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      final windowsCoordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      final androidApplied = <webrtc.RTCIceCandidate>[];
      final windowsApplied = <webrtc.RTCIceCandidate>[];

      // Test F Attempt 2 exact scenario:
      // Android has local activePeerGeneration=2; Windows sends peerGeneration=1.
      const androidCtx = ActiveCandidateContext(
        activeCallId: 'call-attempt-2',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 2,
        activeNegotiationCid: 'neg_2000',
        activeRemoteIceUfrag: 'UWIN1',
      );
      final rWinToAnd = await androidCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-attempt-2',
          peerId: 'windows-peer',
          candidate: candWin1,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1, // Sender's local generation (Windows = 1)
          negotiationCid: 'neg_2000',
        ),
        context: androidCtx,
        applyOrBuffer: (c, _) async {
          androidApplied.add(c);
          return true;
        },
      );
      expect(rWinToAnd, IceCandidateIngressOutcome.applied);
      expect(androidApplied.length, 1);

      // Reverse direction: Windows has local activePeerGeneration=1; Android sends peerGeneration=2.
      const windowsCtx = ActiveCandidateContext(
        activeCallId: 'call-attempt-2',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 1,
        activeNegotiationCid: 'neg_2000',
        activeRemoteIceUfrag: 'UAND1',
      );
      final rAndToWin = await windowsCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-attempt-2',
          peerId: 'android-peer',
          candidate: candAnd1,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 2, // Sender's local generation (Android = 2)
          negotiationCid: 'neg_2000',
        ),
        context: windowsCtx,
        applyOrBuffer: (c, _) async {
          windowsApplied.add(c);
          return true;
        },
      );
      expect(rAndToWin, IceCandidateIngressOutcome.applied);
      expect(windowsApplied.length, 1);

      // Same sender (windows-peer) advances to senderGen=2, then late senderGen=1 arrives -> REJECTED!
      final rWinGen2 = await androidCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-attempt-2',
          peerId: 'windows-peer',
          candidate: candWin2,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 2,
          negotiationCid: 'neg_2000',
        ),
        context: androidCtx,
        applyOrBuffer: (c, _) async {
          androidApplied.add(c);
          return true;
        },
      );
      expect(rWinGen2, IceCandidateIngressOutcome.applied);

      final rWinStaleGen1 = await androidCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-attempt-2',
          peerId: 'windows-peer',
          candidate:
              'candidate:12 1 udp 2122260223 192.168.1.50 53000 typ host generation 0 ufrag UWIN1',
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1, // Older than windows-peer's already-accepted gen=2!
          negotiationCid: 'neg_2000',
        ),
        context: androidCtx,
        applyOrBuffer: (c, _) async {
          androidApplied.add(c);
          return true;
        },
      );
      expect(rWinStaleGen1, IceCandidateIngressOutcome.rejectedStalePeerGeneration);
      expect(androidApplied.length, 2);

      // New callId resets sender generation tracking cleanly.
      const nextCallCtx = ActiveCandidateContext(
        activeCallId: 'call-attempt-3',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 3,
        activeNegotiationCid: 'neg_3000',
        activeRemoteIceUfrag: 'UWIN1',
      );
      final rNewCall = await androidCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-attempt-3',
          peerId: 'windows-peer',
          candidate: candWin1,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1,
          negotiationCid: 'neg_3000',
        ),
        context: nextCallCtx,
        applyOrBuffer: (c, _) async {
          androidApplied.add(c);
          return true;
        },
      );
      expect(rNewCall, IceCandidateIngressOutcome.applied);
      expect(androidApplied.length, 3);
    });
  });

  group('Phase 03.26A.2 — P2: CallDbStreamRetryCoordinator', () {
    test('Rate-limit error triggers bounded backoff retry, runs catch-up, and recovers cleanly', () async {
      final logs = <String>[];
      final controllers = <StreamController<String>>[];
      final received = <String>[];
      var catchUpCalls = 0;

      final coordinator = CallDbStreamRetryCoordinator<String>(
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 50),
        maxBackoff: const Duration(milliseconds: 300),
        rateLimitMinBackoff: const Duration(milliseconds: 70),
        random: math.Random(1),
        diagLog: logs.add,
      );

      await coordinator.start(
        callId: 'call-db-1',
        createStream: (_) {
          final c = StreamController<String>();
          controllers.add(c);
          return c.stream;
        },
        onData: received.add,
        isStillValid: () => true,
        onRetryBeforeSubscribe: () async {
          catchUpCalls++;
        },
      );

      expect(controllers.length, 1);
      controllers[0].addError(
        Exception('SocketJoinRateLimitReached: Too many joins on this socket'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(coordinator.hasPendingRetry, isTrue);
      expect(coordinator.retryAttempts, 1);
      expect(
        logs.any((l) =>
            l.contains('CALL_DB_STREAM_ERROR') && l.contains('rateLimited=true')),
        isTrue,
      );
      expect(
        logs.any((l) => l.contains('CALL_DB_STREAM_RETRY_SCHEDULED')),
        isTrue,
      );

      // Wait for bounded retry to fire.
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(catchUpCalls, 1);
      expect(controllers.length, 2);

      // Emit a valid snapshot on the new stream -> recovers and resets attempts.
      controllers[1].add('call-snapshot-ok');
      await Future<void>.delayed(Duration.zero);

      expect(received, ['call-snapshot-ok']);
      expect(coordinator.retryAttempts, 0);
      expect(
        logs.any((l) => l.contains('CALL_DB_STREAM_RECOVERED')),
        isTrue,
      );

      await coordinator.dispose();
      for (final c in controllers) {
        await c.close();
      }
    });

    test('Retry exhaustion stops cleanly and does not loop infinitely', () async {
      final logs = <String>[];
      final controllers = <StreamController<String>>[];

      final coordinator = CallDbStreamRetryCoordinator<String>(
        maxRetries: 2,
        baseBackoff: const Duration(milliseconds: 50),
        maxBackoff: const Duration(milliseconds: 100),
        rateLimitMinBackoff: const Duration(milliseconds: 50),
        random: math.Random(2),
        diagLog: logs.add,
      );

      await coordinator.start(
        callId: 'call-exhaust',
        createStream: (_) {
          final c = StreamController<String>();
          controllers.add(c);
          return c.stream;
        },
        onData: (_) {},
        isStillValid: () => true,
      );

      // Trigger 3 consecutive errors (2 retries allowed, 3rd exhausts).
      controllers[0].addError(Exception('err1'));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(controllers.length, 2);

      controllers[1].addError(Exception('err2'));
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(controllers.length, 3);

      controllers[2].addError(Exception('err3'));
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(controllers.length, 3); // No 4th subscription!
      expect(coordinator.hasPendingRetry, isFalse);
      expect(
        logs.any((l) => l.contains('CALL_DB_STREAM_RETRY_EXHAUSTED')),
        isTrue,
      );

      await coordinator.dispose();
      for (final c in controllers) {
        await c.close();
      }
    });

    test('Cancel and supersede stop pending retries and suppress stale callbacks', () async {
      final controllers = <StreamController<String>>[];
      final received = <String>[];

      final coordinator = CallDbStreamRetryCoordinator<String>(
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 60),
        maxBackoff: const Duration(milliseconds: 200),
        random: math.Random(3),
        diagLog: (_) {},
      );

      await coordinator.start(
        callId: 'call-cancel',
        createStream: (_) {
          final c = StreamController<String>();
          controllers.add(c);
          return c.stream;
        },
        onData: received.add,
        isStillValid: () => true,
      );

      controllers[0].addError(Exception('transient'));
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.hasPendingRetry, isTrue);

      // Cancel on call end -> retry timer cancelled immediately.
      await coordinator.cancel();
      expect(coordinator.hasPendingRetry, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(controllers.length, 1); // No retry occurred.
      expect(received, isEmpty);

      await coordinator.dispose();
      for (final c in controllers) {
        await c.close();
      }
    });
  });
}
