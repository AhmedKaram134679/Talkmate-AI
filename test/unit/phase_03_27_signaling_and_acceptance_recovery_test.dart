import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/communication/answer_fallback_polling_coordinator.dart';
import 'package:talkmate_ai/core/communication/call_db_stream_retry_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_restart_state_coordinator.dart';
import 'package:talkmate_ai/core/communication/outgoing_call_acceptance_coordinator.dart';

void main() {
  group('Phase 03.27 — P1: Negotiation-Scoped Answer Polling Ownership', () {
    test(
      '1) initial negotiation Answer (neg-...) does not cancel active ICE restart Answer poller (rst-...)',
      () {
        final logs = <String>[];
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(seconds: 5),
          maxAttempts: 4,
          diagLog: logs.add,
        );

        final started = poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 3,
          negotiationId: 'rst-peer-1-1002',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 3,
          getCurrentNegotiationId: () => 'rst-peer-1-1002',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
        );
        expect(started, isTrue);
        expect(poller.isActive, isTrue);

        // Stale initial Answer arrives from DB stream while ICE restart poll is active.
        final cancelled = poller.cancelForNegotiation(
          callId: 'call-1',
          peerGeneration: 3,
          negotiationId: 'neg-peer-1-1001',
          reason: 'answer_already_applied_db',
        );

        expect(cancelled, isFalse);
        expect(poller.isActive, isTrue);
        expect(poller.activeNegotiationId, 'rst-peer-1-1002');
        expect(
          logs.any((l) =>
              l.contains('ANSWER_FALLBACK_POLL_CANCEL_IGNORED') &&
              l.contains('reason=mismatched_negotiation_id')),
          isTrue,
        );

        poller.cancel(reason: 'test_cleanup');
      },
    );

    test(
      '2) Answer matching active negotiation completes/cancels its corresponding poller',
      () {
        final logs = <String>[];
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(seconds: 5),
          maxAttempts: 4,
          diagLog: logs.add,
        );

        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 3,
          negotiationId: 'rst-peer-1-1002',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 3,
          getCurrentNegotiationId: () => 'rst-peer-1-1002',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
        );

        final cancelled = poller.cancelForNegotiation(
          callId: 'call-1',
          peerGeneration: 3,
          negotiationId: 'rst-peer-1-1002',
          reason: 'answer_applied_broadcast',
        );

        expect(cancelled, isTrue);
        expect(poller.isActive, isFalse);
        expect(
          logs.any((l) =>
              l.contains('ANSWER_FALLBACK_POLL_CANCELLED') &&
              l.contains('reason=answer_applied_broadcast')),
          isTrue,
        );
      },
    );

    test('3) stale call ID cannot cancel active poller', () {
      final logs = <String>[];
      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(seconds: 5),
        maxAttempts: 4,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-new',
        peerId: 'peer-1',
        peerGeneration: 3,
        negotiationId: 'neg-peer-1-2001',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-new',
        getCurrentPeerGeneration: () => 3,
        getCurrentNegotiationId: () => 'neg-peer-1-2001',
        fetchCall: (_) async => null,
        applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
      );

      final cancelled = poller.cancelForNegotiation(
        callId: 'call-old',
        peerGeneration: 3,
        negotiationId: 'neg-peer-1-2001',
        reason: 'answer_applied_db',
      );

      expect(cancelled, isFalse);
      expect(poller.isActive, isTrue);
      expect(
        logs.any((l) =>
            l.contains('ANSWER_FALLBACK_POLL_CANCEL_IGNORED') &&
            l.contains('reason=stale_call_id')),
        isTrue,
      );

      poller.cancel(reason: 'test_cleanup');
    });

    test('4) stale peer generation cannot cancel active poller', () {
      final logs = <String>[];
      final poller = AnswerFallbackPollingCoordinator(
        pollInterval: const Duration(seconds: 5),
        maxAttempts: 4,
        diagLog: logs.add,
      );

      poller.start(
        isCaller: true,
        callId: 'call-1',
        peerId: 'peer-1',
        peerGeneration: 4,
        negotiationId: 'neg-peer-1-2001',
        isCallActive: () => true,
        isSignalingHaveLocalOffer: () => true,
        getCurrentCallId: () => 'call-1',
        getCurrentPeerGeneration: () => 4,
        getCurrentNegotiationId: () => 'neg-peer-1-2001',
        fetchCall: (_) async => null,
        applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
      );

      final cancelled = poller.cancelForNegotiation(
        callId: 'call-1',
        peerGeneration: 3,
        negotiationId: 'neg-peer-1-2001',
        reason: 'answer_applied_db',
      );

      expect(cancelled, isFalse);
      expect(poller.isActive, isTrue);
      expect(
        logs.any((l) =>
            l.contains('ANSWER_FALLBACK_POLL_CANCEL_IGNORED') &&
            l.contains('reason=stale_peer_generation')),
        isTrue,
      );

      poller.cancel(reason: 'test_cleanup');
    });

    test(
      '5) duplicate Answer from older negotiation cannot affect active poller state',
      () {
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(seconds: 5),
          maxAttempts: 4,
          diagLog: (_) {},
        );

        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-1',
          peerGeneration: 3,
          negotiationId: 'rst-peer-1-3002',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 3,
          getCurrentNegotiationId: () => 'rst-peer-1-3002',
          fetchCall: (_) async => null,
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
        );

        expect(
          poller.matchesActiveNegotiation(
            callId: 'call-1',
            peerGeneration: 3,
            negotiationId: 'neg-peer-1-3001',
          ),
          isFalse,
        );
        expect(
          poller.cancelForNegotiation(
            callId: 'call-1',
            peerGeneration: 3,
            negotiationId: null,
            reason: 'answer_already_applied_db',
          ),
          isFalse,
        );
        expect(poller.isActive, isTrue);
        expect(poller.activeNegotiationId, 'rst-peer-1-3002');
        expect(poller.activePeerGeneration, 3);

        poller.cancel(reason: 'test_cleanup');
      },
    );
  });

  group('Phase 03.27 — P0-A: Answer Fallback & ICE Candidate Recovery', () {
    test(
      'recovers Answer, accepted state, and DB ICE candidates from the same DB response',
      () async {
        final logs = <String>[];
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(milliseconds: 20),
          maxAttempts: 3,
          diagLog: logs.add,
        );
        final iceCoordinator = IceCandidateDeliveryCoordinator(
          diagLog: logs.add,
        );
        final acceptanceCoordinator = OutgoingCallAcceptanceCoordinator(
          diagLog: logs.add,
        );

        var acceptedCount = 0;
        acceptanceCoordinator.bindHandler((session, {required source}) async {
          acceptedCount++;
        });
        acceptanceCoordinator.registerOutgoingCall('call-1');

        final appliedCandidates = <String>[];
        var remoteDescReady = false;
        final bufferedBeforeRemoteDesc = <String>[];

        final completer = Completer<void>();

        poller.start(
          isCaller: true,
          callId: 'call-1',
          peerId: 'peer-win',
          peerGeneration: 3,
          negotiationId: 'neg-win-1',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => !remoteDescReady,
          getCurrentCallId: () => 'call-1',
          getCurrentPeerGeneration: () => 3,
          getCurrentNegotiationId: () => 'neg-win-1',
          fetchCall: (_) async => const AnswerFallbackSnapshot(
            callId: 'call-1',
            isTerminal: false,
            callStatus: 'accepted',
            isAccepted: true,
            answerSdp: 'v=0\r\na=ice-ufrag:ufrag1\r\n',
            answerNegotiationId: 'neg-win-1',
            answerVersion: 0,
            rawCandidates: [
              {
                'candidate':
                    'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag ufrag1',
                'sdpMid': '0',
                'sdpMLineIndex': 0,
              },
              {
                'candidate':
                    'candidate:2 1 udp 1686052607 1.2.3.4 50001 typ srflx ufrag ufrag1',
                'sdpMid': '0',
                'sdpMLineIndex': 0,
              },
            ],
          ),
          onSnapshotObserved: (snapshot) async {
            if (snapshot.isAccepted) {
              await acceptanceCoordinator.notifyAccepted(
                callId: snapshot.callId,
                source: 'answer_fallback_poll',
                session: snapshot,
              );
            }
            for (final raw in snapshot.rawCandidates) {
              await iceCoordinator.processIncomingCandidate(
                envelope: IncomingIceCandidateEnvelope(
                  callId: snapshot.callId,
                  peerId: 'peer-win',
                  candidate: raw['candidate'] as String,
                  sdpMid: raw['sdpMid'] as String?,
                  sdpMLineIndex: raw['sdpMLineIndex'] as int?,
                  transport: IceCandidateTransport.databaseFallback,
                ),
                context: ActiveCandidateContext(
                  activeCallId: 'call-1',
                  isTerminated: false,
                  hasPeerConnection: remoteDescReady,
                  activePeerGeneration: 3,
                  activeNegotiationCid: 'neg-win-1',
                  activeRemoteIceUfrag: 'ufrag1',
                ),
                applyOrBuffer: (cand, _) async {
                  if (remoteDescReady) {
                    appliedCandidates.add(cand.candidate ?? '');
                  } else {
                    bufferedBeforeRemoteDesc.add(cand.candidate ?? '');
                  }
                  return true;
                },
              );
            }
          },
          applyAnswer: (snapshot) async {
            remoteDescReady = true;
            appliedCandidates.addAll(bufferedBeforeRemoteDesc);
            bufferedBeforeRemoteDesc.clear();
            if (!completer.isCompleted) completer.complete();
            return AnswerFallbackApplyOutcome.applied;
          },
        );

        await completer.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(acceptedCount, 1);
        expect(appliedCandidates.length, 2);
        expect(bufferedBeforeRemoteDesc, isEmpty);
        expect(poller.isActive, isFalse);
        expect(
          logs.any((l) =>
              l.contains('ANSWER_FALLBACK_POLL_RESULT') &&
              l.contains('status=accepted') &&
              l.contains('dbCandidates=2')),
          isTrue,
        );
      },
    );

    test(
      'candidates persisted after first Answer poll are recovered by bounded catch-up and deduplicated against Realtime',
      () async {
        final logs = <String>[];
        final coordinator = IceCandidateDeliveryCoordinator(diagLog: logs.add);
        final applied = <String>[];
        var dbFetchCount = 0;

        // First Realtime candidate arrives directly.
        const cand1 =
            'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1';
        const cand2 =
            'candidate:2 1 udp 1686052607 1.2.3.4 50001 typ srflx ufrag u1';

        final rtOutcome = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-1',
            peerId: 'peer-win',
            candidate: cand1,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-1',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 3,
            activeNegotiationCid: 'neg-1',
            activeRemoteIceUfrag: 'u1',
          ),
          applyOrBuffer: (c, _) async {
            applied.add(c.candidate ?? '');
            return true;
          },
        );
        expect(rtOutcome, IceCandidateIngressOutcome.applied);
        expect(applied.length, 1);

        // Bounded catch-up ticks 2 times: tick 1 sees only cand1 (dedup),
        // tick 2 sees cand1 + late-persisted cand2.
        coordinator.scheduleBoundedFallbackRetrieval(
          callId: 'call-1',
          scheduleDelays: const [
            Duration(milliseconds: 20),
            Duration(milliseconds: 20),
          ],
          shouldContinue: () => true,
          retrieveCandidates: () async {
            dbFetchCount++;
            final dbCands = dbFetchCount == 1 ? [cand1] : [cand1, cand2];
            for (final c in dbCands) {
              await coordinator.processIncomingCandidate(
                envelope: IncomingIceCandidateEnvelope(
                  callId: 'call-1',
                  peerId: 'peer-win',
                  candidate: c,
                  sdpMid: '0',
                  sdpMLineIndex: 0,
                  transport: IceCandidateTransport.databaseFallback,
                ),
                context: const ActiveCandidateContext(
                  activeCallId: 'call-1',
                  isTerminated: false,
                  hasPeerConnection: true,
                  activePeerGeneration: 3,
                  activeNegotiationCid: 'neg-1',
                  activeRemoteIceUfrag: 'u1',
                ),
                applyOrBuffer: (cand, _) async {
                  applied.add(cand.candidate ?? '');
                  return true;
                },
              );
            }
          },
        );

        await Future<void>.delayed(const Duration(milliseconds: 120));

        expect(dbFetchCount, 2);
        expect(applied, [cand1, cand2]);
        expect(coordinator.isFallbackPollingActive, isFalse);
        expect(
          logs.any((l) => l.contains('ICE_CANDIDATE_CATCHUP_ATTEMPT')),
          isTrue,
        );
        expect(
          logs.any((l) =>
              l.contains('ICE_CANDIDATE_CATCHUP_STOPPED') &&
              l.contains('bounded_limit_reached')),
          isTrue,
        );
      },
    );

    test(
      'rejects candidates from stale callId, stale peerGeneration, or stale negotiationCid and cancels catch-up on teardown',
      () async {
        final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
        var applied = 0;

        const baseCand =
            'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1';

        // Seed active sender generation 2 for peer-1.
        final seedOutcome = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'peer-1',
            candidate:
                'candidate:0 1 udp 2122260223 192.168.1.9 50000 typ host ufrag u1',
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
            negotiationCid: 'rst-2',
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-active',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 3,
            activeNegotiationCid: 'rst-2',
            activeRemoteIceUfrag: 'u1',
          ),
          applyOrBuffer: (_, __) async {
            applied++;
            return true;
          },
        );
        expect(seedOutcome, IceCandidateIngressOutcome.applied);

        // Stale callId
        final staleCall = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-old',
            peerId: 'peer-1',
            candidate: baseCand,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.databaseFallback,
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-active',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 3,
            activeNegotiationCid: 'rst-2',
          ),
          applyOrBuffer: (_, __) async {
            applied++;
            return true;
          },
        );
        expect(staleCall, IceCandidateIngressOutcome.rejectedStaleCallId);

        // Stale sender peerGeneration
        final staleGen = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'peer-1',
            candidate: baseCand,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 1,
            negotiationCid: 'rst-2',
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-active',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 3,
            activeNegotiationCid: 'rst-2',
          ),
          applyOrBuffer: (_, __) async {
            applied++;
            return true;
          },
        );
        expect(staleGen, IceCandidateIngressOutcome.rejectedStalePeerGeneration);

        // Stale negotiationCid
        final staleCid = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'peer-1',
            candidate: baseCand,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
            negotiationCid: 'neg-1',
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-active',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 3,
            activeNegotiationCid: 'rst-2',
          ),
          applyOrBuffer: (_, __) async {
            applied++;
            return true;
          },
        );
        expect(staleCid, IceCandidateIngressOutcome.rejectedStaleNegotiationCid);
        expect(applied, 1);

        // Teardown cancels pending catch-up timer immediately.
        var catchUpInvoked = 0;
        coordinator.scheduleBoundedFallbackRetrieval(
          callId: 'call-active',
          scheduleDelays: const [Duration(milliseconds: 50)],
          shouldContinue: () => true,
          retrieveCandidates: () async {
            catchUpInvoked++;
          },
        );
        expect(coordinator.isFallbackPollingActive, isTrue);
        coordinator.reset();
        expect(coordinator.isFallbackPollingActive, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(catchUpInvoked, 0);
      },
    );
  });

  group('Phase 03.27 — P0-B: Unified Outgoing Call Acceptance', () {
    test(
      'triggers identical lifecycle from Realtime, DB fallback, or Answer fallback and deduplicates simultaneous arrivals',
      () async {
        final logs = <String>[];
        final coordinator = OutgoingCallAcceptanceCoordinator(diagLog: logs.add);
        final executedSources = <String>[];

        coordinator.bindHandler((session, {required source}) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          executedSources.add(source);
        });

        // 1) Realtime path
        coordinator.registerOutgoingCall('call-rt');
        final r1 = await coordinator.notifyAccepted(
          callId: 'call-rt',
          source: 'realtime_user_calls',
          session: 'session-rt',
        );
        expect(r1.outcome, OutgoingAcceptanceOutcome.accepted);
        expect(executedSources, ['realtime_user_calls']);

        // 2) DB fallback path
        coordinator.registerOutgoingCall('call-db');
        final r2 = await coordinator.notifyAccepted(
          callId: 'call-db',
          source: 'db_call_update',
          session: 'session-db',
        );
        expect(r2.outcome, OutgoingAcceptanceOutcome.accepted);
        expect(executedSources, ['realtime_user_calls', 'db_call_update']);

        // 3) Answer fallback + simultaneous Realtime race
        coordinator.registerOutgoingCall('call-race');
        final results = await Future.wait([
          coordinator.notifyAccepted(
            callId: 'call-race',
            source: 'answer_fallback_poll',
            session: 'session-race',
          ),
          coordinator.notifyAccepted(
            callId: 'call-race',
            source: 'realtime_user_calls',
            session: 'session-race',
          ),
          coordinator.notifyAccepted(
            callId: 'call-race',
            source: 'answer_applied_db_poll',
            session: 'session-race',
          ),
        ]);

        final executed = results
            .where((r) => r.outcome == OutgoingAcceptanceOutcome.accepted)
            .length;
        final deduped = results
            .where(
                (r) => r.outcome == OutgoingAcceptanceOutcome.alreadyAccepted)
            .length;
        expect(executed, 1);
        expect(deduped, 2);
        expect(executedSources.length, 3);
      },
    );

    test(
      'stale call acceptance does not stop another call ringtone, and terminal call cannot be overwritten',
      () async {
        final coordinator = OutgoingCallAcceptanceCoordinator(diagLog: (_) {});
        final stoppedRingtones = <String>[];

        coordinator.bindHandler((session, {required source}) async {
          stoppedRingtones.add(session as String);
        });

        // Call 1 terminates, Call 2 starts ringing.
        coordinator.registerOutgoingCall('call-1');
        coordinator.markTerminal('call-1');
        coordinator.registerOutgoingCall('call-2');

        // Late acceptance for terminated call-1 is rejected.
        final lateCall1 = await coordinator.notifyAccepted(
          callId: 'call-1',
          source: 'realtime_user_calls',
          session: 'call-1',
        );
        expect(lateCall1.outcome, OutgoingAcceptanceOutcome.rejectedTerminal);

        // Stale unknown call-0 is rejected without touching call-2's ringtone.
        final staleCall0 = await coordinator.notifyAccepted(
          callId: 'call-0',
          source: 'db_call_update',
          session: 'call-0',
        );
        expect(
          staleCall0.outcome,
          OutgoingAcceptanceOutcome.rejectedStaleCallId,
        );
        expect(stoppedRingtones, isEmpty);

        // Genuine acceptance for call-2 executes once.
        final validCall2 = await coordinator.notifyAccepted(
          callId: 'call-2',
          source: 'answer_fallback_poll',
          session: 'call-2',
        );
        expect(validCall2.outcome, OutgoingAcceptanceOutcome.accepted);
        expect(stoppedRingtones, ['call-2']);
      },
    );
  });

  group('Phase 03.27 — Realtime Recovery & Reconciliation', () {
    test(
      'reconciles missed accepted and ended states on stream recovery without duplicate listeners or stale-generation mutations',
      () async {
        final logs = <String>[];
        final retryCoordinator = CallDbStreamRetryCoordinator<String>(
          maxRetries: 3,
          baseBackoff: const Duration(milliseconds: 20),
          maxBackoff: const Duration(milliseconds: 60),
          rateLimitMinBackoff: const Duration(milliseconds: 30),
          random: math.Random(7),
          diagLog: logs.add,
        );
        final acceptanceCoordinator = OutgoingCallAcceptanceCoordinator(
          diagLog: logs.add,
        );

        var acceptedCalls = 0;
        var terminatedCalls = 0;
        acceptanceCoordinator.bindHandler((session, {required source}) async {
          acceptedCalls++;
        });
        acceptanceCoordinator.registerOutgoingCall('call-rec');

        final controllers = <StreamController<String>>[];
        var activeCallId = 'call-rec';
        const dbStatus = 'accepted';

        await retryCoordinator.start(
          callId: 'call-rec',
          createStream: (_) {
            final c = StreamController<String>();
            controllers.add(c);
            return c.stream;
          },
          isStillValid: () => activeCallId == 'call-rec',
          onRetryBeforeSubscribe: () async {
            if (dbStatus == 'accepted') {
              await acceptanceCoordinator.notifyAccepted(
                callId: 'call-rec',
                source: 'db_reconcile_stream_recovery',
                session: 'call-rec',
              );
            } else if (dbStatus == 'ended') {
              acceptanceCoordinator.markTerminal('call-rec');
              terminatedCalls++;
            }
          },
          onData: (status) {
            if (status == 'ended') {
              acceptanceCoordinator.markTerminal('call-rec');
              terminatedCalls++;
            }
          },
        );

        // Simulate Realtime error while DB became `accepted`.
        controllers[0].addError(Exception('channelError'));
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(controllers.length, 2);
        expect(acceptedCalls, 1);

        // Stale event emitted on broken first stream must be ignored.
        controllers[0].add('ended');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(terminatedCalls, 0);

        // Recovered stream delivers missed `ended` update cleanly.
        controllers[1].add('ended');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(terminatedCalls, 1);
        expect(acceptanceCoordinator.isTerminal('call-rec'), isTrue);

        // Switching to a newer call invalidates prior stream generation.
        activeCallId = 'call-next';
        await retryCoordinator.dispose();
        for (final c in controllers) {
          await c.close();
        }
      },
    );
  });

  group('Phase 03.27 — ICE Restart Diagnostics & Validation', () {
    test(
      'distinguishes initial Offers from ICE restart Offers and validates accepted vs rejected restart paths without leaking SDP',
      () {
        final logs = <String>[];

        // Caller self-echo of restart Offer is rejected.
        final callerEcho = IceRestartOfferValidator.validateIncomingRestartOffer(
          isCaller: true,
          activeCallId: 'call-1',
          offerCallId: 'call-1',
          currentUserId: 'uid-caller',
          senderId: 'uid-caller',
          sdp: 'v=0\r\nsecret-sdp-payload\r\n',
          negotiationId: 'rst-1',
          source: 'db',
          diagLog: logs.add,
        );
        expect(callerEcho, IceRestartOfferValidationStatus.ignoredSelfEcho);

        // Callee valid restart Offer is accepted.
        final calleeValid =
            IceRestartOfferValidator.validateIncomingRestartOffer(
          isCaller: false,
          activeCallId: 'call-1',
          offerCallId: 'call-1',
          currentUserId: 'uid-callee',
          senderId: 'uid-caller',
          sdp: 'v=0\r\nsecret-sdp-payload\r\n',
          negotiationId: 'rst-1',
          source: 'db',
          diagLog: logs.add,
        );
        expect(calleeValid, IceRestartOfferValidationStatus.accepted);

        // Stale callId restart Offer is rejected.
        final staleCall = IceRestartOfferValidator.validateIncomingRestartOffer(
          isCaller: false,
          activeCallId: 'call-2',
          offerCallId: 'call-1',
          currentUserId: 'uid-callee',
          senderId: 'uid-caller',
          sdp: 'v=0\r\nsecret-sdp-payload\r\n',
          negotiationId: 'rst-1',
          source: 'db',
          diagLog: logs.add,
        );
        expect(staleCall, IceRestartOfferValidationStatus.ignoredCallMismatch);

        // Ensure no sensitive SDP contents leaked into diagnostics.
        expect(logs.any((l) => l.contains('secret-sdp-payload')), isFalse);
      },
    );
  });
}
