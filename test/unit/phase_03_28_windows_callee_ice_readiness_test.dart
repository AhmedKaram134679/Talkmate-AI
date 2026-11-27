import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/communication/answer_fallback_polling_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/ice_diagnostics_collector.dart';
import 'package:talkmate_ai/core/communication/outgoing_call_acceptance_coordinator.dart';
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';

void main() {
  group('Phase 03.28 — A: Remote Description Readiness & Candidate Buffering',
      () {
    test('1) getRemoteDescription() returns null: candidate remains buffered',
        () async {
      final result = await WebRTCConnectionManager.safeGetRemoteDescription(
        () async => null,
      );
      expect(result.description, isNull);
      expect(result.isNotReadyException, isFalse);
      expect(result.unexpectedError, isNull);

      final buffered = <String>[];
      final applied = <String>[];
      final remoteReady = result.description != null;
      const cand =
          'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1';
      if (!remoteReady) {
        buffered.add(cand);
      } else {
        applied.add(cand);
      }
      expect(buffered, [cand]);
      expect(applied, isEmpty);
    });

    test(
      '2) getRemoteDescription() throws expected Windows not-ready exception: treated as not-ready without crashing',
      () async {
        final result = await WebRTCConnectionManager.safeGetRemoteDescription(
          () async => throw Exception(
            'Unable to RTCPeerConnection::getRemoteDescription: not remote description',
          ),
        );

        expect(result.description, isNull);
        expect(result.isNotReadyException, isTrue);
        expect(result.unexpectedError, isNull);
        expect(
          WebRTCConnectionManager.isRemoteDescriptionNotReadyError(
            Exception('not remote description'),
          ),
          isTrue,
        );

        // Unrelated errors must NOT be misclassified as expected not-ready.
        final unexpected =
            await WebRTCConnectionManager.safeGetRemoteDescription(
          () async => throw StateError('native channel disconnected'),
        );
        expect(unexpected.description, isNull);
        expect(unexpected.isNotReadyException, isFalse);
        expect(unexpected.unexpectedError, isA<StateError>());
      },
    );

    test(
      '3 & 4) remote description becomes available: multiple buffered candidates drain cleanly without duplication',
      () async {
        var remoteDescAvailable = false;
        final buffered = <webrtc.RTCIceCandidate>[];
        final applied = <String>[];
        final seen = <String>{};

        Future<void> ingestOrBuffer(webrtc.RTCIceCandidate c) async {
          final rd = await WebRTCConnectionManager.safeGetRemoteDescription(
            () async => remoteDescAvailable
                ? webrtc.RTCSessionDescription('v=0\r\na=ice-ufrag:u1\r\n', 'answer')
                : throw Exception(
                    'Unable to RTCPeerConnection::getRemoteDescription: not remote description',
                  ),
          );
          final fp = '${c.sdpMid}_${c.sdpMLineIndex}_${(c.candidate ?? '').hashCode}';
          if (rd.description == null) {
            if (!buffered.any((b) =>
                '${b.sdpMid}_${b.sdpMLineIndex}_${(b.candidate ?? '').hashCode}' ==
                fp)) {
              buffered.add(c);
            }
            return;
          }
          if (seen.add(fp)) {
            applied.add(c.candidate!);
          }
        }

        final c1 = webrtc.RTCIceCandidate(
          'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1',
          '0',
          0,
        );
        final c2 = webrtc.RTCIceCandidate(
          'candidate:2 1 udp 1686052607 1.2.3.4 50001 typ srflx ufrag u1',
          '0',
          0,
        );

        // Arrive before remote description (including duplicate c1).
        await ingestOrBuffer(c1);
        await ingestOrBuffer(c1);
        await ingestOrBuffer(c2);
        expect(buffered.length, 2);
        expect(applied, isEmpty);

        // Remote description becomes ready -> drain buffered candidates once.
        remoteDescAvailable = true;
        final toDrain = List<webrtc.RTCIceCandidate>.from(buffered);
        buffered.clear();
        for (final c in toDrain) {
          await ingestOrBuffer(c);
        }
        // Re-delivery of c1 after drain must be deduplicated.
        await ingestOrBuffer(c1);

        expect(buffered, isEmpty);
        expect(applied.length, 2);
        expect(applied, [c1.candidate, c2.candidate]);
      },
    );

    test(
      '5 & 6) invalid/empty candidate and stale-generation candidate are rejected by coordinator policy',
      () async {
        final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
        var applyCalls = 0;

        // Invalid/empty candidate string
        final emptyOutcome = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-1',
            peerId: 'peer-1',
            candidate: '   ',
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.databaseFallback,
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-1',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 4,
          ),
          applyOrBuffer: (_, __) async {
            applyCalls++;
            return true;
          },
        );
        expect(emptyOutcome, IceCandidateIngressOutcome.rejectedEmpty);

        // Seed higher sender peerGeneration = 3
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-1',
            peerId: 'peer-1',
            candidate:
                'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1',
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 3,
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-1',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 4,
          ),
          applyOrBuffer: (_, __) async {
            applyCalls++;
            return true;
          },
        );

        // Stale peerGeneration = 2 must be rejected
        final staleGen = await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-1',
            peerId: 'peer-1',
            candidate:
                'candidate:2 1 udp 2122260223 192.168.1.11 50001 typ host ufrag u1',
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
          ),
          context: const ActiveCandidateContext(
            activeCallId: 'call-1',
            isTerminated: false,
            hasPeerConnection: true,
            activePeerGeneration: 4,
          ),
          applyOrBuffer: (_, __) async {
            applyCalls++;
            return true;
          },
        );
        expect(staleGen, IceCandidateIngressOutcome.rejectedStalePeerGeneration);
        expect(applyCalls, 1);
      },
    );
  });

  group('Phase 03.28 — B: Answer Fallback Candidate-Ingestion Ordering', () {
    test(
      '7, 8 & 9) accepted status reconciles before Answer exists; candidates are NOT applied before Answer and ARE ingested after Answer',
      () async {
        final events = <String>[];
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(milliseconds: 20),
          maxAttempts: 4,
          diagLog: (_) {},
        );
        final acceptance = OutgoingCallAcceptanceCoordinator(diagLog: (_) {});
        acceptance.bindHandler((session, {required source}) async {
          events.add('accepted:$source');
        });
        acceptance.registerOutgoingCall('call-ord');

        var fetchCount = 0;
        var remoteDescApplied = false;
        final done = Completer<void>();

        poller.start(
          isCaller: true,
          callId: 'call-ord',
          peerId: 'peer-win',
          peerGeneration: 3,
          negotiationId: 'neg-1',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => !remoteDescApplied,
          getCurrentCallId: () => 'call-ord',
          getCurrentPeerGeneration: () => 3,
          getCurrentNegotiationId: () => 'neg-1',
          fetchCall: (_) async {
            fetchCount++;
            if (fetchCount == 1) {
              // Tick 1: status=accepted, Answer not yet written, 1 candidate in DB.
              return const AnswerFallbackSnapshot(
                callId: 'call-ord',
                isTerminal: false,
                callStatus: 'accepted',
                isAccepted: true,
                answerSdp: null,
                rawCandidates: [
                  {'candidate': 'cand-1', 'sdpMid': '0', 'sdpMLineIndex': 0},
                ],
              );
            }
            // Tick 2: Answer is ready + 2 candidates in DB.
            return const AnswerFallbackSnapshot(
              callId: 'call-ord',
              isTerminal: false,
              callStatus: 'accepted',
              isAccepted: true,
              answerSdp: 'v=0\r\na=ice-ufrag:u1\r\n',
              answerNegotiationId: 'neg-1',
              rawCandidates: [
                {'candidate': 'cand-1', 'sdpMid': '0', 'sdpMLineIndex': 0},
                {'candidate': 'cand-2', 'sdpMid': '0', 'sdpMLineIndex': 0},
              ],
            );
          },
          onSnapshotObserved: (snapshot) async {
            // Phase 03.28 contract: reconcile accepted/terminal ONLY; do NOT
            // ingest DB candidates here before Answer application.
            if (snapshot.isAccepted) {
              await acceptance.notifyAccepted(
                callId: snapshot.callId,
                source: 'answer_fallback_poll',
                session: snapshot,
              );
            }
          },
          applyAnswer: (snapshot) async {
            events.add('apply_answer:${snapshot.answerNegotiationId}');
            remoteDescApplied = true;
            // Ingest DB candidates ONLY after Answer is applied.
            for (final c in snapshot.rawCandidates) {
              events.add('ingest_cand:${c['candidate']}');
            }
            if (!done.isCompleted) done.complete();
            return AnswerFallbackApplyOutcome.applied;
          },
        );

        await done.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(events, [
          'accepted:answer_fallback_poll',
          'apply_answer:neg-1',
          'ingest_cand:cand-1',
          'ingest_cand:cand-2',
        ]);
      },
    );

    test(
      '10) candidate catch-up does not lose candidates arriving during transition',
      () async {
        final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
        final applied = <String>[];
        var tick = 0;

        coordinator.scheduleBoundedFallbackRetrieval(
          callId: 'call-tr',
          scheduleDelays: const [
            Duration(milliseconds: 15),
            Duration(milliseconds: 15),
          ],
          shouldContinue: () => true,
          retrieveCandidates: () async {
            tick++;
            final batch = tick == 1
                ? [
                    'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1'
                  ]
                : [
                    'candidate:1 1 udp 2122260223 192.168.1.10 50000 typ host ufrag u1',
                    'candidate:2 1 udp 1686052607 1.2.3.4 50001 typ srflx ufrag u1',
                  ];
            for (final c in batch) {
              await coordinator.processIncomingCandidate(
                envelope: IncomingIceCandidateEnvelope(
                  callId: 'call-tr',
                  peerId: 'peer-1',
                  candidate: c,
                  sdpMid: '0',
                  sdpMLineIndex: 0,
                  transport: IceCandidateTransport.databaseFallback,
                ),
                context: const ActiveCandidateContext(
                  activeCallId: 'call-tr',
                  isTerminated: false,
                  hasPeerConnection: true,
                  activePeerGeneration: 3,
                  activeRemoteIceUfrag: 'u1',
                ),
                applyOrBuffer: (cand, _) async {
                  applied.add(cand.candidate!);
                  return true;
                },
              );
            }
          },
        );

        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(applied.length, 2);
        expect(coordinator.isFallbackPollingActive, isFalse);
      },
    );

    test(
      '11 & 12) stale Answer cannot cancel newer restart poller, and terminal status still cancels cleanly',
      () async {
        final poller = AnswerFallbackPollingCoordinator(
          pollInterval: const Duration(milliseconds: 25),
          maxAttempts: 4,
          diagLog: (_) {},
        );
        var terminalObserved = false;
        var returnTerminal = false;

        poller.start(
          isCaller: true,
          callId: 'call-rst',
          peerId: 'peer-1',
          peerGeneration: 4,
          negotiationId: 'rst-2',
          isCallActive: () => true,
          isSignalingHaveLocalOffer: () => true,
          getCurrentCallId: () => 'call-rst',
          getCurrentPeerGeneration: () => 4,
          getCurrentNegotiationId: () => 'rst-2',
          fetchCall: (_) async => AnswerFallbackSnapshot(
            callId: 'call-rst',
            isTerminal: returnTerminal,
            callStatus: returnTerminal ? 'ended' : 'accepted',
            isAccepted: !returnTerminal,
            answerSdp: returnTerminal ? null : 'v=0\r\nold-answer\r\n',
            answerNegotiationId: returnTerminal ? null : 'neg-1',
          ),
          onSnapshotObserved: (s) async {
            if (s.isTerminal) terminalObserved = true;
          },
          applyAnswer: (_) async => AnswerFallbackApplyOutcome.retryable,
        );

        // Stale neg-1 cancel attempt must be ignored.
        expect(
          poller.cancelForNegotiation(
            callId: 'call-rst',
            peerGeneration: 4,
            negotiationId: 'neg-1',
            reason: 'answer_already_applied_db',
          ),
          isFalse,
        );
        expect(poller.isActive, isTrue);

        // Transition DB to terminal -> poller reconciles terminal and stops.
        returnTerminal = true;
        await Future<void>.delayed(const Duration(milliseconds: 70));
        expect(terminalObserved, isTrue);
        expect(poller.isActive, isFalse);
      },
    );
  });

  group('Phase 03.28 — C: Windows Callee ICE Diagnostics', () {
    test(
      '13) diagnostic snapshot contains callId, generation, negotiation CID, role, pcIdentity, and parsed candidate-pair stats',
      () async {
        final logs = <String>[];
        final collector = IceDiagnosticsCollector(diagLog: logs.add);

        final snapshot = await collector.captureSnapshot(
          callId: 'call-diag-1',
          peerId: 'peer-and',
          role: 'callee',
          peerGeneration: 5,
          negotiationCid: 'neg-1795732407960',
          pcIdentity: '3ebb32f3',
          pcActive: true,
          trigger: 'after_candidate_drain',
          iceConnectionState: 'RTCIceConnectionStateChecking',
          iceGatheringState: 'RTCIceGatheringStateComplete',
          signalingState: 'RTCSignalingStateStable',
          counters: const PeerIceCandidateCounters(
            localGenerated: 3,
            remoteReceived: 6,
            remoteApplied: 6,
            remoteDeferred: 0,
            remoteFailed: 0,
          ),
          isStillCurrentPeer: () => true,
          fetchStats: () async => const [
            IceStatsReportEntry(
              id: 'lc-1',
              type: 'local-candidate',
              values: {'candidateType': 'host', 'protocol': 'udp'},
            ),
            IceStatsReportEntry(
              id: 'rc-1',
              type: 'remote-candidate',
              values: {'candidateType': 'srflx', 'protocol': 'udp'},
            ),
            IceStatsReportEntry(
              id: 'cp-1',
              type: 'candidate-pair',
              values: {
                'state': 'in-progress',
                'nominated': false,
                'selected': true,
                'localCandidateId': 'lc-1',
                'remoteCandidateId': 'rc-1',
                'requestsSent': 4,
                'responsesReceived': 0,
                'bytesSent': 416,
                'bytesReceived': 0,
              },
            ),
            IceStatsReportEntry(
              id: 'out-1',
              type: 'outbound-rtp',
              values: {'kind': 'audio', 'bytesSent': 1024},
            ),
            IceStatsReportEntry(
              id: 'in-1',
              type: 'inbound-rtp',
              values: {'kind': 'audio', 'bytesReceived': 2048},
            ),
          ],
        );

        expect(snapshot, isNotNull);
        expect(logs.length, 1);
        final line = logs.first;
        expect(line, contains('WINDOWS_CALLEE_ICE_SNAPSHOT'));
        expect(line, contains('callId=call-diag-1'));
        expect(line, contains('role=callee'));
        expect(line, contains('gen=5'));
        expect(line, contains('cid=neg-1795732407960'));
        expect(line, contains('pcId=3ebb32f3'));
        expect(line, contains('trigger=after_candidate_drain'));
        expect(line, contains('localGen=3'));
        expect(line, contains('remoteApplied=6'));
        expect(line, contains('pairs=1'));
        expect(line, contains('pairState=in-progress'));
        expect(line, contains('localCandType=host'));
        expect(line, contains('remoteCandType=srflx'));
        expect(line, contains('reqSent=4'));
        expect(line, contains('respRecv=0'));
        expect(line, contains('outRtpBytes=1024'));
        expect(line, contains('inRtpBytes=2048'));
      },
    );

    test(
      '14) unsupported statistics and getStats() errors do not crash and report unavailable (never fabricated zero)',
      () async {
        final logs = <String>[];
        final collector = IceDiagnosticsCollector(diagLog: logs.add);

        // Partial stats with missing fields
        final partial = await collector.captureSnapshot(
          callId: 'call-diag-2',
          peerId: 'peer-and',
          role: 'callee',
          peerGeneration: 5,
          negotiationCid: 'neg-2',
          pcIdentity: 'pc-2',
          pcActive: true,
          trigger: 'after_local_desc',
          iceConnectionState: null,
          iceGatheringState: null,
          signalingState: 'RTCSignalingStateStable',
          counters: const PeerIceCandidateCounters(),
          isStillCurrentPeer: () => true,
          fetchStats: () async => const [
            IceStatsReportEntry(
              id: 'cp-partial',
              type: 'candidate-pair',
              values: {'state': 'waiting'},
            ),
          ],
        );

        expect(partial, isNotNull);
        final partialLine = logs.last;
        expect(partialLine, contains('ice=unavailable'));
        expect(partialLine, contains('gathering=unavailable'));
        expect(partialLine, contains('reqSent=unavailable'));
        expect(partialLine, contains('respRecv=unavailable'));
        expect(partialLine, contains('outRtpBytes=unavailable'));
        expect(partialLine, contains('inRtpBytes=unavailable'));

        // Throwing getStats() must NOT throw out of captureSnapshot
        final errored = await collector.captureSnapshot(
          callId: 'call-diag-2',
          peerId: 'peer-and',
          role: 'callee',
          peerGeneration: 5,
          negotiationCid: 'neg-2',
          pcIdentity: 'pc-2',
          pcActive: true,
          trigger: 'after_candidate_drain',
          iceConnectionState: null,
          iceGatheringState: null,
          signalingState: 'RTCSignalingStateStable',
          counters: const PeerIceCandidateCounters(),
          isStillCurrentPeer: () => true,
          fetchStats: () async => throw StateError('stats unsupported'),
        );

        expect(errored, isNotNull);
        expect(logs.last, contains('statsError=StateError'));
      },
    );

    test(
      '15) stale PeerConnection cannot publish statistics as belonging to current call',
      () async {
        final logs = <String>[];
        final collector = IceDiagnosticsCollector(diagLog: logs.add);
        var current = true;

        final staleSnapshot = await collector.captureSnapshot(
          callId: 'call-old',
          peerId: 'peer-and',
          role: 'callee',
          peerGeneration: 4,
          negotiationCid: 'neg-old',
          pcIdentity: 'pc-old',
          pcActive: true,
          trigger: 'after_candidate_drain',
          iceConnectionState: null,
          iceGatheringState: null,
          signalingState: 'RTCSignalingStateStable',
          counters: const PeerIceCandidateCounters(),
          isStillCurrentPeer: () => current,
          fetchStats: () async {
            // PeerConnection becomes stale while getStats() is in-flight.
            current = false;
            return const [];
          },
        );

        expect(staleSnapshot, isNull);
        expect(logs, isEmpty);
      },
    );
  });
}
