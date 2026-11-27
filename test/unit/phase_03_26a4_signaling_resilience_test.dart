import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/answer_fallback_polling_coordinator.dart';
import 'package:talkmate_ai/core/communication/communication_controller.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_restart_state_coordinator.dart';

void main() {
  group('Phase 03.26A.4 — AnswerFallbackPollingCoordinator', () {
    test('starts only for caller actively awaiting Answer in HaveLocalOffer',
        () {
      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 20),
        maxAttempts: 3,
        diagLog: (_) {},
      );

      // Callee cannot start
      expect(
        poller.start(
          isCaller: false,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 1,
          negotiationId: 'neg-1',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 1,
          getCurrentNegotiationId: () => 'neg-1',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
        ),
        isFalse,
      );
      expect(poller.isActive, isFalse);

      // Non-HaveLocalOffer cannot start
      expect(
        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 1,
          negotiationId: 'neg-1',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => false,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 1,
          getCurrentNegotiationId: () => 'neg-1',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
        ),
        isFalse,
      );

      // Inactive call cannot start
      expect(
        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 1,
          negotiationId: 'neg-1',
          isCallActive: () => false,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 1,
          getCurrentNegotiationId: () => 'neg-1',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
        ),
        isFalse,
      );

      // Valid caller in HaveLocalOffer starts
      expect(
        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 1,
          negotiationId: 'neg-1',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 1,
          getCurrentNegotiationId: () => 'neg-1',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
        ),
        isTrue,
      );
      expect(poller.isActive, isTrue);
      poller.cancel(reason: 'test_cleanup');
      expect(poller.isActive, isFalse);
    });

    test(
        'recovers Answer missed by Realtime via RemoteAnswerApplicationCoordinator, applies once, and stops',
        () async {
      final logs = <String>[];
      final answerCoordinator = RemoteAnswerApplicationCoordinator();
      final processedSignals = <String>{};
      final fakePc = Object();
      var signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      var applyCalls = 0;
      var fetchCalls = 0;

      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 15),
        maxAttempts: 5,
        diagLog: logs.add,
      );

      final appliedCompleter = Completer<void>();

      poller.start(
        isCaller: true,
        callId: 'call-b',
        peerId: 'win-peer',
        peerGeneration: 3,
        negotiationId: 'neg-win-1',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () =>
            signalingState ==
            webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer,
        getCurrentCallId: () => 'call-b',
        getCurrentPeerGeneration: () => 3,
        getCurrentNegotiationId: () => 'neg-win-1',
        fetchCall: (_) async {
          fetchCalls++;
          if (fetchCalls == 1) {
            return const AnswerFallbackSnapshot(
              callId: 'call-b',
              isTerminal: false,
              answerSdp: null,
            );
          }
          return const AnswerFallbackSnapshot(
            callId: 'call-b',
            isTerminal: false,
            answerSdp: 'v=0\r\na=ice-ufrag:win1\r\n',
            answerNegotiationId: 'neg-win-1',
            answerVersion: 0,
          );
        },
        applyAnswer: (snapshot) async {
          final res = await answerCoordinator.applyAnswer(
            context: RemoteAnswerContext(
              callId: snapshot.callId,
              activeCallId: 'call-b',
              peerId: 'win-peer',
              expectedPeerGeneration: 3,
              negotiationVersion: snapshot.answerVersion ?? 0,
              negotiationId: snapshot.answerNegotiationId,
              activeNegotiationId: 'neg-win-1',
              sdp: snapshot.answerSdp!,
              source: 'db_poll',
              capturedPeerConnection: fakePc,
            ),
            processedSignals: processedSignals,
            getCurrentCallId: () => 'call-b',
            getCurrentPeerConnection: () => fakePc,
            getCurrentPeerGeneration: () => 3,
            getSignalingState: () => signalingState,
            hasLocalOfferDescription: () async => true,
            applyRemoteDescription: (_) async {
              applyCalls++;
              signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
            },
            diagLog: logs.add,
          );
          if (res.status == RemoteAnswerApplyStatus.applied) {
            if (!appliedCompleter.isCompleted) appliedCompleter.complete();
            return AnswerFallbackApplyOutcome.applied;
          }
          return AnswerFallbackApplyOutcome.retryable;
        },
      );

      await appliedCompleter.future.timeout(const Duration(seconds: 2));
      await Future.delayed(const Duration(milliseconds: 50));

      expect(applyCalls, 1);
      expect(poller.isActive, isFalse);
      expect(logs.any((l) => l.contains('ANSWER_FALLBACK_POLL_RECOVERED')),
          isTrue);

      // Re-delivering same Answer via Realtime must be deduplicated (applied at most once)
      final dupRes = await answerCoordinator.applyAnswer(
        context: RemoteAnswerContext(
          callId: 'call-b',
          activeCallId: 'call-b',
          peerId: 'win-peer',
          expectedPeerGeneration: 3,
          negotiationVersion: 0,
          negotiationId: 'neg-win-1',
          activeNegotiationId: 'neg-win-1',
          sdp: 'v=0\r\na=ice-ufrag:win1\r\n',
          source: 'broadcast',
          capturedPeerConnection: fakePc,
        ),
        processedSignals: processedSignals,
        getCurrentCallId: () => 'call-b',
        getCurrentPeerConnection: () => fakePc,
        getCurrentPeerGeneration: () => 3,
        getSignalingState: () => signalingState,
        hasLocalOfferDescription: () async => true,
        applyRemoteDescription: (_) async => applyCalls++,
        diagLog: logs.add,
      );
      expect(dupRes.status, RemoteAnswerApplyStatus.skipped);
      expect(dupRes.skipReason, 'duplicate_or_already_applied');
      expect(applyCalls, 1);
    });

    test('rejects mismatched callId and stale negotiationId, then exhausts',
        () async {
      final logs = <String>[];
      var applyCalls = 0;
      var attempt = 0;

      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 12),
        maxAttempts: 2,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-active',
        peerId: 'peer-1',
        peerGeneration: 2,
        negotiationId: 'neg-current',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-active',
        getCurrentPeerGeneration: () => 2,
        getCurrentNegotiationId: () => 'neg-current',
        fetchCall: (_) async {
          attempt++;
          if (attempt == 1) {
            return const AnswerFallbackSnapshot(
              callId: 'call-other',
              isTerminal: false,
              answerSdp: 'v=0\r\n',
              answerNegotiationId: 'neg-current',
            );
          }
          return const AnswerFallbackSnapshot(
            callId: 'call-active',
            isTerminal: false,
            answerSdp: 'v=0\r\n',
            answerNegotiationId: 'neg-stale',
          );
        },
        applyAnswer: (_) async {
          applyCalls++;
          return AnswerFallbackApplyOutcome.applied;
        },
      );

      await Future.delayed(const Duration(milliseconds: 90));

      expect(applyCalls, 0);
      expect(poller.isActive, isFalse);
      expect(poller.attempts, 2);
      expect(
          logs.any((l) => l.contains('reason=mismatched_call_id')), isTrue);
      expect(
          logs.any((l) => l.contains('reason=stale_negotiation_id')), isTrue);
      expect(
          logs.any((l) => l.contains('ANSWER_FALLBACK_POLL_EXHAUSTED')), isTrue);
    });

    test('does not overlap DB requests while a fetch is in flight', () async {
      final logs = <String>[];
      var concurrent = 0;
      var maxConcurrent = 0;
      final firstFetchGate = Completer<void>();

      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 10),
        maxAttempts: 3,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-1',
        peerId: 'peer-1',
        peerGeneration: 1,
        negotiationId: 'neg-1',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-1',
        getCurrentPeerGeneration: () => 1,
        getCurrentNegotiationId: () => 'neg-1',
        fetchCall: (_) async {
          concurrent++;
          if (concurrent > maxConcurrent) maxConcurrent = concurrent;
          if (!firstFetchGate.isCompleted) {
            await firstFetchGate.future;
          }
          concurrent--;
          return const AnswerFallbackSnapshot(
            callId: 'call-1',
            isTerminal: false,
          );
        },
        applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
      );

      await Future.delayed(const Duration(milliseconds: 45));
      expect(maxConcurrent, 1);
      expect(
        logs.any((l) => l.contains('ANSWER_FALLBACK_POLL_SKIPPED_IN_FLIGHT')),
        isTrue,
      );

      firstFetchGate.complete();
      poller.cancel(reason: 'test_done');
    });

    test('ignores stale async DB response when PeerConnection generation changes',
        () async {
      final logs = <String>[];
      var livePeerGen = 1;
      var applyCalls = 0;
      final fetchGate = Completer<AnswerFallbackSnapshot?>();

      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 10),
        maxAttempts: 3,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-1',
        peerId: 'peer-1',
        peerGeneration: 1,
        negotiationId: 'neg-1',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-1',
        getCurrentPeerGeneration: () => livePeerGen,
        getCurrentNegotiationId: () => 'neg-1',
        fetchCall: (_) => fetchGate.future,
        applyAnswer: (_) async {
          applyCalls++;
          return AnswerFallbackApplyOutcome.applied;
        },
      );

      await Future.delayed(const Duration(milliseconds: 25));
      // Simulate PC replacement to generation 2 while old DB fetch is in flight
      livePeerGen = 2;
      fetchGate.complete(const AnswerFallbackSnapshot(
        callId: 'call-1',
        isTerminal: false,
        answerSdp: 'v=0\r\n',
        answerNegotiationId: 'neg-1',
      ));

      await Future.delayed(const Duration(milliseconds: 30));
      expect(applyCalls, 0);
      expect(poller.isActive, isFalse);
      expect(
        logs.any((l) => l.contains('reason=peer_generation_changed')),
        isTrue,
      );
    });

    test('stops immediately on call termination', () async {
      final logs = <String>[];
      var callActive = true;
      var fetches = 0;

      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(milliseconds: 15),
        maxAttempts: 10,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-1',
        peerId: 'peer-1',
        peerGeneration: 1,
        negotiationId: 'neg-1',
        isCallActive: () => callActive,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-1',
        getCurrentPeerGeneration: () => 1,
        getCurrentNegotiationId: () => 'neg-1',
        fetchCall: (_) async {
          fetches++;
          return const AnswerFallbackSnapshot(
              callId: 'call-1', isTerminal: false);
        },
        applyAnswer: (_) async => AnswerFallbackApplyOutcome.applied,
      );

      await Future.delayed(const Duration(milliseconds: 22));
      callActive = false;
      poller.cancel(reason: 'leaveSession_manual');
      final fetchesAfterCancel = fetches;
      await Future.delayed(const Duration(milliseconds: 50));

      expect(poller.isActive, isFalse);
      expect(fetches, fetchesAfterCancel);
    });
  });

  group('Phase 03.26A.4 — IceRestartStateCoordinator', () {
    test(
        'clears restart state on call termination and prevents leakage into next call',
        () async {
      final state = IceRestartStateCoordinator();
      final logs = <String>[];
      final candidateCoordinator =
          IceCandidateDeliveryCoordinator(diagLog: logs.add);

      // Call A triggers ICE restart (count becomes 1) and fails without reaching Connected
      final attempt1 = state.recordRestartAttempt(
        'windows-peer',
        callId: 'call-A',
        peerGeneration: 2,
        now: DateTime(2026, 11, 26, 20, 44, 33),
      );
      expect(attempt1, 1);
      expect(
        state.getRestartCount('windows-peer',
            callId: 'call-A', peerGeneration: 2),
        1,
      );

      // Even before teardown, Call B must NOT inherit Call A's restart count
      expect(
        state.getRestartCount('windows-peer',
            callId: 'call-B', peerGeneration: 3),
        0,
      );

      // Call A terminates and clears its own state
      final cleared = state.clearForCall('call-A', diagLog: logs.add);
      expect(cleared, 1);
      expect(
        state.getRestartCount('windows-peer',
            callId: 'call-A', peerGeneration: 2),
        0,
      );

      // Call B receives Realtime ICE candidate with candRestartGen=0 -> MUST be accepted
      var applied = 0;
      final outcome = await candidateCoordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-B',
          peerId: 'windows-peer',
          candidate: 'candidate:1 1 udp 2122260223 192.168.1.5 50000 typ host',
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          iceRestartGeneration: 0,
        ),
        context: ActiveCandidateContext(
          activeCallId: 'call-B',
          isTerminated: false,
          hasPeerConnection: true,
          activePeerGeneration: 3,
          activeIceRestartGeneration: state.getRestartCount(
            'windows-peer',
            callId: 'call-B',
            peerGeneration: 3,
          ),
        ),
        applyOrBuffer: (_, __) async {
          applied++;
          return true;
        },
      );

      expect(outcome, IceCandidateIngressOutcome.applied);
      expect(applied, 1);
      expect(
        logs.any((l) => l.contains('stale_ice_restart_generation')),
        isFalse,
      );
    });

    test('delayed old-call callback cannot clear newer call restart state', () {
      final state = IceRestartStateCoordinator();

      // Call 2 records a restart attempt
      state.recordRestartAttempt(
        'windows-peer',
        callId: 'call-2',
        peerGeneration: 4,
        now: DateTime(2026, 11, 26, 20, 50, 0),
      );
      expect(
        state.getRestartCount('windows-peer',
            callId: 'call-2', peerGeneration: 4),
        1,
      );

      // Delayed teardown & connected callbacks from Call 1 must NOT affect Call 2
      expect(state.clearForCall('call-1'), 0);
      expect(
        state.resetOnConnected('windows-peer',
            callId: 'call-1', peerGeneration: 2),
        isFalse,
      );
      expect(
        state.getRestartCount('windows-peer',
            callId: 'call-2', peerGeneration: 4),
        1,
      );
    });

    test('preserves active-call 5s cooldown and max retry count', () {
      final state = IceRestartStateCoordinator();
      final t0 = DateTime(2026, 11, 26, 20, 44, 33);

      expect(
        state.recordRestartAttempt(
          'peer-1',
          callId: 'call-1',
          peerGeneration: 1,
          now: t0,
        ),
        1,
      );

      // 2s later -> still within 5s cooldown
      final remaining = state.remainingCooldown(
        'peer-1',
        callId: 'call-1',
        peerGeneration: 1,
        cooldown: const Duration(seconds: 5),
        now: t0.add(const Duration(seconds: 2)),
      );
      expect(remaining, const Duration(seconds: 3));

      // 6s later -> cooldown expired, can record attempt 2 and 3
      expect(
        state.remainingCooldown(
          'peer-1',
          callId: 'call-1',
          peerGeneration: 1,
          cooldown: const Duration(seconds: 5),
          now: t0.add(const Duration(seconds: 6)),
        ),
        isNull,
      );
      expect(
        state.recordRestartAttempt(
          'peer-1',
          callId: 'call-1',
          peerGeneration: 1,
          now: t0.add(const Duration(seconds: 6)),
        ),
        2,
      );
      expect(
        state.recordRestartAttempt(
          'peer-1',
          callId: 'call-1',
          peerGeneration: 1,
          now: t0.add(const Duration(seconds: 12)),
        ),
        3,
      );
      expect(
        state.getRestartCount('peer-1', callId: 'call-1', peerGeneration: 1),
        3,
      );

      // On ICE connected for same call, count resets to 0
      expect(
        state.resetOnConnected('peer-1', callId: 'call-1', peerGeneration: 1),
        isTrue,
      );
      expect(
        state.getRestartCount('peer-1', callId: 'call-1', peerGeneration: 1),
        0,
      );
    });
  });

  group('Phase 03.26A.4 — ICE Restart Offer Ownership & Self-Echo Protection',
      () {
    test('caller ignores its own DB restart echo', () {
      final logs = <String>[];
      final status = IceRestartOfferValidator.validateIncomingRestartOffer(
        isCaller: true,
        activeCallId: 'call-a',
        offerCallId: 'call-a',
        currentUserId: 'android-uid',
        senderId: 'android-uid',
        sdp: 'v=0\r\na=ice-ufrag:rst1\r\n',
        negotiationId: 'rst-win-1',
        source: 'db',
        diagLog: logs.add,
      );

      expect(status, IceRestartOfferValidationStatus.ignoredSelfEcho);
      expect(
        logs.any((l) => l.contains('ICE_RESTART_OFFER_IGNORED_SELF_ECHO')),
        isTrue,
      );
    });

    test('caller also ignores non-callee restart Offer even if sender differs',
        () {
      final logs = <String>[];
      final status = IceRestartOfferValidator.validateIncomingRestartOffer(
        isCaller: true,
        activeCallId: 'call-a',
        offerCallId: 'call-a',
        currentUserId: 'android-uid',
        senderId: 'windows-uid',
        sdp: 'v=0\r\na=ice-ufrag:rst1\r\n',
        negotiationId: 'rst-win-1',
        source: 'broadcast',
        diagLog: logs.add,
      );

      expect(status, IceRestartOfferValidationStatus.ignoredNonCalleeRole);
    });

    test('callee accepts valid remote restart Offer and rejects stale callId',
        () {
      final logs = <String>[];
      final accepted = IceRestartOfferValidator.validateIncomingRestartOffer(
        isCaller: false,
        activeCallId: 'call-a',
        offerCallId: 'call-a',
        currentUserId: 'windows-uid',
        senderId: 'android-uid',
        sdp: 'v=0\r\na=ice-ufrag:rst1\r\n',
        negotiationId: 'rst-win-1',
        source: 'db',
        diagLog: logs.add,
      );
      expect(accepted, IceRestartOfferValidationStatus.accepted);

      final stale = IceRestartOfferValidator.validateIncomingRestartOffer(
        isCaller: false,
        activeCallId: 'call-b',
        offerCallId: 'call-a',
        currentUserId: 'windows-uid',
        senderId: 'android-uid',
        sdp: 'v=0\r\na=ice-ufrag:rst1\r\n',
        negotiationId: 'rst-win-1',
        source: 'db',
        diagLog: logs.add,
      );
      expect(stale, IceRestartOfferValidationStatus.ignoredCallMismatch);
    });

    test(
        'duplicate Broadcast + DB delivery of same restart Offer executes at most once',
        () {
      final guard = IceRestartExecutionGuard();
      final key = IceRestartExecutionGuard.buildKey(
        callId: 'call-a',
        peerId: 'android-uid',
        peerGeneration: 1,
        sdp: 'v=0\r\na=ice-ufrag:rst1\r\n',
        negotiationId: 'rst-win-1',
      );

      // First delivery (Broadcast) acquires lock
      expect(guard.tryAcquire(key), isTrue);
      // Concurrent DB delivery is blocked
      expect(guard.tryAcquire(key), isFalse);
      // Mark completed after Answer published
      guard.markCompleted(key);
      // Subsequent DB echo is still blocked
      expect(guard.tryAcquire(key), isFalse);
    });
  });

  group('Phase 03.26A.4 — Callee ICE Watchdog Milestone & Negotiation Guard', () {
    test(
        'callee watchdog arming gate requires NEGOTIATION_ANSWER_PUBLISHED and matching negotiationId',
        () {
      // Simulate the exact post-publish gate used in _finalizeAnswer / _handleIceRestart:
      // 1) Before NEGOTIATION_ANSWER_PUBLISHED -> not armed.
      // 2) After NEGOTIATION_ANSWER_PUBLISHED with matching (callId, gen, cid) -> armed.
      // 3) Stale negotiation (currentCid changed) -> rejected.
      var answerPublished = false;
      const activeCallId = 'call-b';
      const activeGen = 2;
      const activeCid = 'neg-win-2';
      var armedCount = 0;

      void tryArmCalleeWatchdog({
        required String callId,
        required int peerGeneration,
        required String negotiationId,
      }) {
        if (!answerPublished) return;
        if (activeCallId != callId ||
            activeGen != peerGeneration ||
            activeCid != negotiationId) {
          return;
        }
        armedCount++;
      }

      // Before Answer publish (e.g. candidate arrival or setLocalDescription) -> MUST NOT arm
      tryArmCalleeWatchdog(
        callId: 'call-b',
        peerGeneration: 2,
        negotiationId: 'neg-win-2',
      );
      expect(armedCount, 0);

      // Stale negotiation after publish -> MUST NOT arm
      answerPublished = true;
      tryArmCalleeWatchdog(
        callId: 'call-b',
        peerGeneration: 2,
        negotiationId: 'neg-old-1',
      );
      expect(armedCount, 0);

      // Matching negotiation after NEGOTIATION_ANSWER_PUBLISHED -> arms cleanly
      tryArmCalleeWatchdog(
        callId: 'call-b',
        peerGeneration: 2,
        negotiationId: 'neg-win-2',
      );
      expect(armedCount, 1);
    });
  });
}
