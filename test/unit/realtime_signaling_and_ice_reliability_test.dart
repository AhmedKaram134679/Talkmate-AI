import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/communication/ice_candidate_delivery_coordinator.dart';
import 'package:talkmate_ai/core/communication/realtime_subscription_coordinator.dart';

class _FakeChannelHandle implements ManagedRealtimeChannelHandle {
  @override
  final String channelIdentity;

  void Function(RealtimeSubscribeStatus status, Object? error)? _callback;
  int subscribeCalls = 0;

  _FakeChannelHandle(this.channelIdentity);

  @override
  void subscribe(
    void Function(RealtimeSubscribeStatus status, Object? error) callback,
  ) {
    subscribeCalls++;
    _callback = callback;
  }

  void emit(RealtimeSubscribeStatus status, [Object? error]) {
    _callback?.call(status, error);
  }
}

void main() {
  group('Phase 03.26A.1 — RealtimeSubscriptionCoordinator Lifecycle', () {
    test('Successful subscription transitions idle -> subscribing -> subscribed and emits diagnostics', () async {
      final logs = <String>[];
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'call_signaling',
        random: math.Random(42),
        diagLog: logs.add,
      );

      final future = coordinator.ensureSubscribed(
        channelKey: 'call_111',
        createChannel: () {
          final h = _FakeChannelHandle('call_111#1');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
        contextProvider: () => const RealtimeChannelContext(
          callId: '111',
          peerId: 'peer-A',
          peerGeneration: 1,
          negotiationCid: 'neg-1',
        ),
      );

      expect(coordinator.state, RealtimeChannelLifecycleState.subscribing);
      handles.single.emit(RealtimeSubscribeStatus.subscribed);

      final outcome = await future;
      expect(outcome, RealtimeSubscriptionOutcome.subscribed);
      expect(coordinator.isSubscribed, isTrue);
      expect(handles.single.subscribeCalls, 1);
      expect(logs.any((l) => l.contains('REALTIME_SUBSCRIPTION_ATTEMPT')), isTrue);
      expect(logs.any((l) => l.contains('REALTIME_SUBSCRIPTION_SUCCESS')), isTrue);
      expect(logs.any((l) => l.contains('callId=111') && l.contains('peer=peer-A') && l.contains('cid=neg-1')), isTrue);

      // Healthy reuse does not issue a second subscribe.
      final reuseOutcome = await coordinator.ensureSubscribed(
        channelKey: 'call_111',
        createChannel: () => throw StateError('must not recreate healthy channel'),
        removeChannel: (_) async {},
      );
      expect(reuseOutcome, RealtimeSubscriptionOutcome.reusedHealthy);
      expect(handles.length, 1);

      await coordinator.dispose();
    });

    test('Duplicate concurrent join requests are deduplicated into one channel join', () async {
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'chat_message_state',
        random: math.Random(7),
        diagLog: (_) {},
      );

      final f1 = coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-1',
        createChannel: () {
          final h = _FakeChannelHandle('ui-state:dev-1#1');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );

      final f2 = coordinator.ensureSubscribed(
        channelKey: 'ui-state:dev-1',
        createChannel: () {
          final h = _FakeChannelHandle('ui-state:dev-1#unexpected');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );

      expect(handles.length, 1);
      expect(handles.single.subscribeCalls, 1);

      handles.single.emit(RealtimeSubscribeStatus.subscribed);
      final results = await Future.wait([f1, f2]);
      expect(results[0], RealtimeSubscriptionOutcome.subscribed);
      expect(results[1], RealtimeSubscriptionOutcome.joinedExistingInFlight);

      await coordinator.dispose();
    });

    test('SocketJoinRateLimitReached triggers bounded rate-limit backoff and recovers cleanly', () async {
      final logs = <String>[];
      final handles = <_FakeChannelHandle>[];
      final removed = <String>[];
      var recoveryCompletedCallbacks = 0;

      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'call_signaling',
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 50),
        maxBackoff: const Duration(milliseconds: 400),
        rateLimitMinBackoff: const Duration(milliseconds: 80),
        random: math.Random(1),
        diagLog: logs.add,
      );

      final first = coordinator.ensureSubscribed(
        channelKey: 'call_c1',
        createChannel: () {
          final h = _FakeChannelHandle('call_c1#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (h) async => removed.add(h.channelIdentity),
        onSubscribed: (_, wasRecovery) async {
          if (wasRecovery) recoveryCompletedCallbacks++;
        },
      );

      handles.first.emit(
        RealtimeSubscribeStatus.channelError,
        Exception('SocketJoinRateLimitReached: Too many joins on this socket'),
      );

      expect(await first, RealtimeSubscriptionOutcome.failed);
      expect(coordinator.state, RealtimeChannelLifecycleState.failed);
      expect(coordinator.hasPendingRetry, isTrue);
      expect(
        logs.any((l) =>
            l.contains('REALTIME_SUBSCRIPTION_FAILED') &&
            l.contains('SocketJoinRateLimitReached') &&
            l.contains('rateLimited=true')),
        isTrue,
      );
      expect(
        logs.any((l) => l.contains('REALTIME_SUBSCRIPTION_RETRY_SCHEDULED')),
        isTrue,
      );

      // Wait for bounded backoff retry to recreate the channel.
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(handles.length, 2);
      expect(removed, ['call_c1#1']);
      expect(logs.any((l) => l.contains('REALTIME_CHANNEL_RECREATED')), isTrue);

      handles[1].emit(RealtimeSubscribeStatus.subscribed);
      await Future<void>.delayed(Duration.zero);

      expect(coordinator.isSubscribed, isTrue);
      expect(recoveryCompletedCallbacks, 1);
      expect(
        logs.any((l) => l.contains('REALTIME_CHANNEL_RECOVERY_COMPLETED')),
        isTrue,
      );

      await coordinator.dispose();
    });

    test('Rejects reuse of subscribed=false (failed/closed) channel and recreates cleanly', () async {
      final logs = <String>[];
      final handles = <_FakeChannelHandle>[];
      final removed = <String>[];

      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'call_signaling',
        maxRetries: 0, // Disable auto-retry so we test explicit reuse rejection.
        random: math.Random(3),
        diagLog: logs.add,
      );

      final f1 = coordinator.ensureSubscribed(
        channelKey: 'call_c2',
        createChannel: () {
          final h = _FakeChannelHandle('call_c2#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (h) async => removed.add(h.channelIdentity),
      );
      handles[0].emit(RealtimeSubscribeStatus.closed, 'socket closed');
      expect(await f1, RealtimeSubscriptionOutcome.failed);
      expect(coordinator.state, RealtimeChannelLifecycleState.closed);
      expect(coordinator.isSubscribed, isFalse);

      // Next ensureSubscribed for the same callId MUST reject reuse and recreate.
      final f2 = coordinator.ensureSubscribed(
        channelKey: 'call_c2',
        createChannel: () {
          final h = _FakeChannelHandle('call_c2#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (h) async => removed.add(h.channelIdentity),
      );

      // Give microtask for async removeChannel.
      await Future<void>.delayed(Duration.zero);
      expect(handles.length, 2);
      expect(removed, ['call_c2#1']);
      expect(
        logs.any((l) =>
            l.contains('REALTIME_CHANNEL_REUSE_REJECTED') &&
            l.contains('subscribed=false')),
        isTrue,
      );
      expect(logs.any((l) => l.contains('REALTIME_CHANNEL_RECREATED')), isTrue);

      handles[1].emit(RealtimeSubscribeStatus.subscribed);
      expect(await f2, RealtimeSubscriptionOutcome.subscribed);
      expect(coordinator.isSubscribed, isTrue);

      await coordinator.dispose();
    });

    test('Retry timer is cancelled on disposal and does not create new channels', () async {
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'rooms',
        maxRetries: 3,
        baseBackoff: const Duration(milliseconds: 60),
        maxBackoff: const Duration(milliseconds: 200),
        random: math.Random(9),
        diagLog: (_) {},
      );

      final f = coordinator.ensureSubscribed(
        channelKey: 'public:rooms',
        createChannel: () {
          final h = _FakeChannelHandle('public:rooms#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );
      handles.single.emit(RealtimeSubscribeStatus.channelError, 'network error');
      await f;
      expect(coordinator.hasPendingRetry, isTrue);

      await coordinator.dispose();
      expect(coordinator.hasPendingRetry, isFalse);
      expect(coordinator.state, RealtimeChannelLifecycleState.disposed);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(handles.length, 1);
    });

    test('Stale subscription callback from older channel cannot overwrite newer channel state', () async {
      final handles = <_FakeChannelHandle>[];
      final coordinator = RealtimeSubscriptionCoordinator(
        ownerName: 'call_signaling',
        maxRetries: 0,
        random: math.Random(11),
        diagLog: (_) {},
      );

      final f1 = coordinator.ensureSubscribed(
        channelKey: 'call_stale',
        createChannel: () {
          final h = _FakeChannelHandle('call_stale#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
      );

      // Force recreate channel #2 while channel #1 is still pending.
      final f2 = coordinator.ensureSubscribed(
        channelKey: 'call_stale',
        createChannel: () {
          final h = _FakeChannelHandle('call_stale#${handles.length + 1}');
          handles.add(h);
          return h;
        },
        removeChannel: (_) async {},
        forceRecreate: true,
      );

      await f1; // Superseded.
      await Future<void>.delayed(Duration.zero);
      expect(handles.length, 2);

      // Channel #2 subscribes cleanly.
      handles[1].emit(RealtimeSubscribeStatus.subscribed);
      expect(await f2, RealtimeSubscriptionOutcome.subscribed);
      expect(coordinator.isSubscribed, isTrue);

      // Late error/closed from channel #1 MUST be ignored.
      handles[0].emit(RealtimeSubscribeStatus.channelError, 'late error');
      handles[0].emit(RealtimeSubscribeStatus.closed, 'late close');
      expect(coordinator.isSubscribed, isTrue);
      expect(coordinator.state, RealtimeChannelLifecycleState.subscribed);

      await coordinator.dispose();
    });

    test('Independent channel owners maintain isolated lifecycles', () async {
      final roomsCoord = RealtimeSubscriptionCoordinator(
        ownerName: 'rooms',
        maxRetries: 0,
        diagLog: (_) {},
      );
      final chatCoord = RealtimeSubscriptionCoordinator(
        ownerName: 'chat_message_state',
        maxRetries: 0,
        diagLog: (_) {},
      );
      final callCoord = RealtimeSubscriptionCoordinator(
        ownerName: 'call_signaling',
        maxRetries: 0,
        diagLog: (_) {},
      );

      final hRooms = _FakeChannelHandle('public:rooms');
      final hChat = _FakeChannelHandle('ui-state:d1');
      final hCall = _FakeChannelHandle('call_999');

      final fRooms = roomsCoord.ensureSubscribed(
        channelKey: 'public:rooms',
        createChannel: () => hRooms,
        removeChannel: (_) async {},
      );
      final fChat = chatCoord.ensureSubscribed(
        channelKey: 'ui-state:d1',
        createChannel: () => hChat,
        removeChannel: (_) async {},
      );
      final fCall = callCoord.ensureSubscribed(
        channelKey: 'call_999',
        createChannel: () => hCall,
        removeChannel: (_) async {},
      );

      hRooms.emit(RealtimeSubscribeStatus.channelError, 'rate limit');
      hChat.emit(RealtimeSubscribeStatus.subscribed);
      hCall.emit(RealtimeSubscribeStatus.subscribed);

      expect(await fRooms, RealtimeSubscriptionOutcome.failed);
      expect(await fChat, RealtimeSubscriptionOutcome.subscribed);
      expect(await fCall, RealtimeSubscriptionOutcome.subscribed);

      expect(roomsCoord.isSubscribed, isFalse);
      expect(chatCoord.isSubscribed, isTrue);
      expect(callCoord.isSubscribed, isTrue);

      await roomsCoord.dispose();
      await chatCoord.dispose();
      await callCoord.dispose();
    });
  });

  group('Phase 03.26A.1 — IceCandidateDeliveryCoordinator Reliability', () {
    const sampleHostUdp =
        'candidate:1 1 udp 2122260223 192.168.1.10 54321 typ host generation 0 ufrag UFRAG_A';
    const sampleSrflxUdp =
        'candidate:2 1 udp 1686052607 203.0.113.5 60001 typ srflx raddr 192.168.1.10 rport 54321 generation 0 ufrag UFRAG_A';
    const sampleRestartHost =
        'candidate:3 1 udp 2122260223 192.168.1.10 55555 typ host generation 0 ufrag UFRAG_B';

    test('Normal Broadcast delivery applies candidate and deduplicates DB fallback copy', () async {
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      final applied = <webrtc.RTCIceCandidate>[];
      final ctx = const ActiveCandidateContext(
        activeCallId: 'call-1',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 1,
        activeNegotiationCid: 'neg-1',
        activeRemoteIceUfrag: 'UFRAG_A',
      );

      final r1 = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-1',
          peerId: 'peer-1',
          candidate: sampleHostUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          peerGeneration: 1,
          negotiationCid: 'neg-1',
        ),
        context: ctx,
        applyOrBuffer: (c, _) async {
          applied.add(c);
          return true;
        },
      );
      expect(r1, IceCandidateIngressOutcome.applied);
      expect(applied.length, 1);

      // Same candidate arrives later via DB fallback -> MUST deduplicate.
      final r2 = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-1',
          peerId: 'peer-1',
          candidate: sampleHostUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.databaseFallback,
        ),
        context: ctx,
        applyOrBuffer: (c, _) async {
          applied.add(c);
          return true;
        },
      );
      expect(r2, IceCandidateIngressOutcome.deduplicated);
      expect(applied.length, 1);
    });

    test('Candidate retrieval after temporary subscription failure + local echo filtering', () async {
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      final applied = <String>[];

      // Local device persists its own candidate; DB payload conforms to SEC-01 schema.
      final shouldPersist1 = coordinator.registerLocalCandidateForPersistence(
        callId: 'call-2',
        candidate: sampleHostUdp,
        sdpMid: '0',
        sdpMLineIndex: 0,
      );
      final shouldPersistDup = coordinator.registerLocalCandidateForPersistence(
        callId: 'call-2',
        candidate: sampleHostUdp,
        sdpMid: '0',
        sdpMLineIndex: 0,
      );
      expect(shouldPersist1, isTrue);
      expect(shouldPersistDup, isFalse);

      final dbPayload = IceCandidateDeliveryCoordinator.buildDbCandidatePayload(
        candidate: sampleHostUdp,
        sdpMid: '0',
        sdpMLineIndex: 0,
      );
      expect(
        dbPayload.keys.every(
          (k) => const {'candidate', 'sdpMid', 'sdpMLineIndex', 'usernameFragment'}.contains(k),
        ),
        isTrue,
      );

      final ctx = const ActiveCandidateContext(
        activeCallId: 'call-2',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 1,
        activeRemoteIceUfrag: 'UFRAG_A',
      );

      // DB fallback returns BOTH our local echo AND the remote peer's srflx candidate.
      final localEchoOutcome = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-2',
          peerId: 'peer-2',
          candidate: sampleHostUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.databaseFallback,
        ),
        context: ctx,
        applyOrBuffer: (c, _) async {
          applied.add(c.candidate!);
          return true;
        },
      );
      expect(localEchoOutcome, IceCandidateIngressOutcome.rejectedLocalEcho);
      expect(applied, isEmpty);

      final remoteOutcome = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-2',
          peerId: 'peer-2',
          candidate: sampleSrflxUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.databaseFallback,
        ),
        context: ctx,
        applyOrBuffer: (c, _) async {
          applied.add(c.candidate!);
          return true;
        },
      );
      expect(remoteOutcome, IceCandidateIngressOutcome.applied);
      expect(applied, [sampleSrflxUdp]);
    });

    test('Out-of-order, pre-PC buffering, and late-arriving candidate after negotiation', () async {
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      final received = <String>[];

      // 1. Pre-PeerConnection candidate arrives first -> buffered.
      final prePcCtx = const ActiveCandidateContext(
        activeCallId: 'call-3',
        isTerminated: false,
        hasPeerConnection: false,
        activePeerGeneration: 0,
      );
      final rPre = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-3',
          peerId: 'peer-3',
          candidate: sampleSrflxUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          sequence: 2,
        ),
        context: prePcCtx,
        applyOrBuffer: (c, _) async {
          received.add(c.candidate!);
          return true;
        },
      );
      expect(rPre, IceCandidateIngressOutcome.buffered);

      // 2. Earlier sequence candidate arrives out of order after PC is created -> applied.
      final postPcCtx = const ActiveCandidateContext(
        activeCallId: 'call-3',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 1,
        activeRemoteIceUfrag: 'UFRAG_A',
      );
      final rLate = await coordinator.processIncomingCandidate(
        envelope: const IncomingIceCandidateEnvelope(
          callId: 'call-3',
          peerId: 'peer-3',
          candidate: sampleHostUdp,
          sdpMid: '0',
          sdpMLineIndex: 0,
          transport: IceCandidateTransport.realtime,
          sequence: 1,
        ),
        context: postPcCtx,
        applyOrBuffer: (c, _) async {
          received.add(c.candidate!);
          return true;
        },
      );
      expect(rLate, IceCandidateIngressOutcome.applied);
      expect(received, [sampleSrflxUdp, sampleHostUdp]);
    });

    test('Rejects stale callId, stale peerGeneration, stale CID, stale ICE restart gen, stale ufrag, and terminated call', () async {
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      var applyCount = 0;
      Future<bool> apply(webrtc.RTCIceCandidate _, String __) async {
        applyCount++;
        return true;
      }

      const activeCtx = ActiveCandidateContext(
        activeCallId: 'call-active',
        isTerminated: false,
        hasPeerConnection: true,
        activePeerGeneration: 2,
        activeNegotiationCid: 'rst-2',
        activeIceRestartGeneration: 1,
        activeRemoteIceUfrag: 'UFRAG_B',
      );

      // Stale callId
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-old',
            peerId: 'p1',
            candidate: sampleRestartHost,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedStaleCallId,
      );

      // Stale negotiation CID
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate: sampleRestartHost,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
            negotiationCid: 'neg-1',
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedStaleNegotiationCid,
      );

      // Stale ICE restart generation
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate: sampleRestartHost,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
            negotiationCid: 'rst-2',
            iceRestartGeneration: 0,
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedStaleIceRestartGeneration,
      );

      // Stale ufrag from pre-restart ICE generation (DB fallback isolation)
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate: sampleHostUdp, // ufrag UFRAG_A != active UFRAG_B
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.databaseFallback,
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedStaleIceUfrag,
      );

      // Valid current ICE restart candidate with sender peerGeneration=2 succeeds.
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate: sampleRestartHost, // ufrag UFRAG_B
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 2,
            negotiationCid: 'rst-2',
            iceRestartGeneration: 1,
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.applied,
      );

      // True stale sender peerGeneration (senderGen=1 after senderGen=2 from same peer p1) is rejected.
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate:
                'candidate:99 1 udp 2122260223 192.168.1.10 55556 typ host generation 0 ufrag UFRAG_B',
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
            peerGeneration: 1,
            negotiationCid: 'rst-2',
            iceRestartGeneration: 1,
          ),
          context: activeCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedStalePeerGeneration,
      );

      // Terminated call rejects all candidates.
      const terminatedCtx = ActiveCandidateContext(
        activeCallId: 'call-active',
        isTerminated: true,
        hasPeerConnection: false,
        activePeerGeneration: 2,
      );
      expect(
        await coordinator.processIncomingCandidate(
          envelope: const IncomingIceCandidateEnvelope(
            callId: 'call-active',
            peerId: 'p1',
            candidate: sampleSrflxUdp,
            sdpMid: '0',
            sdpMLineIndex: 0,
            transport: IceCandidateTransport.realtime,
          ),
          context: terminatedCtx,
          applyOrBuffer: apply,
        ),
        IceCandidateIngressOutcome.rejectedTerminated,
      );

      expect(applyCount, 1);
    });

    test('Bounded DB fallback retrieval stops immediately when ICE connects or call ends', () async {
      final coordinator = IceCandidateDeliveryCoordinator(diagLog: (_) {});
      var fetches = 0;
      var connected = false;

      coordinator.scheduleBoundedFallbackRetrieval(
        callId: 'call-poll',
        scheduleDelays: const [
          Duration(milliseconds: 30),
          Duration(milliseconds: 30),
          Duration(milliseconds: 30),
        ],
        retrieveCandidates: () async {
          fetches++;
          if (fetches == 1) {
            connected = true;
            coordinator.stopFallbackPolling();
          }
        },
        shouldContinue: () => !connected,
      );

      expect(coordinator.isFallbackPollingActive, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(fetches, 1);
      expect(coordinator.isFallbackPollingActive, isFalse);

      coordinator.reset();
    });
  });
}
