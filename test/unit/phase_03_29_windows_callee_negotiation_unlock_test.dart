import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/media/webrtc_connection_manager.dart';

/// Deterministic fake `RTCPeerConnection` simulating Windows `flutter_webrtc`
/// asynchronous `signalingState` transitions after `setLocalDescription()` /
/// `setRemoteDescription()`.
class _FakeWindowsPeerConnection implements webrtc.RTCPeerConnection {
  webrtc.RTCSignalingState? _signalingState =
      webrtc.RTCSignalingState.RTCSignalingStateStable;
  webrtc.RTCSessionDescription? _localDescription;
  webrtc.RTCSessionDescription? _remoteDescription;
  bool closed = false;
  bool disposed = false;

  /// When true, `setLocalDescription(answer)` and `setRemoteDescription(answer)`
  /// return BEFORE `signalingState` transitions to `Stable` (matching Windows
  /// native `flutter_webrtc` behavior observed in Test U).
  bool asyncStableTransition;

  /// Candidate strings that should throw when native `addCandidate` is called.
  final Set<String> failOnCandidates = {};

  /// Records candidates that genuinely reached native `pc.addCandidate()`.
  final List<String> nativeAppliedCandidates = [];

  /// Records all native `addCandidate()` attempts (including failures).
  final List<String> nativeAttemptedCandidates = [];

  @override
  Function(webrtc.RTCSignalingState state)? onSignalingState;

  _FakeWindowsPeerConnection({this.asyncStableTransition = true});

  @override
  webrtc.RTCSignalingState? get signalingState => _signalingState;

  /// Simulates the asynchronous native signaling-state callback firing later.
  void emitSignalingState(webrtc.RTCSignalingState next) {
    _signalingState = next;
    onSignalingState?.call(next);
  }

  @override
  Future<webrtc.RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    return webrtc.RTCSessionDescription('v=0\r\nfake-offer-sdp', 'offer');
  }

  @override
  Future<webrtc.RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    return webrtc.RTCSessionDescription('v=0\r\nfake-answer-sdp', 'answer');
  }

  @override
  Future<void> setRemoteDescription(
      webrtc.RTCSessionDescription description) async {
    _remoteDescription = description;
    if (description.type == 'offer') {
      _signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveRemoteOffer;
    } else if (description.type == 'answer') {
      if (!asyncStableTransition) {
        _signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
      }
      // When asyncStableTransition == true, keep HaveLocalOffer until
      // emitSignalingState(Stable) is triggered explicitly.
    }
  }

  @override
  Future<void> setLocalDescription(
      webrtc.RTCSessionDescription description) async {
    _localDescription = description;
    if (description.type == 'offer') {
      _signalingState =
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer;
    } else if (description.type == 'answer') {
      if (!asyncStableTransition) {
        _signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
      }
      // When asyncStableTransition == true, keep HaveRemoteOffer until
      // emitSignalingState(Stable) is triggered explicitly.
    }
  }

  @override
  Future<webrtc.RTCSessionDescription?> getRemoteDescription() async {
    if (_remoteDescription == null) {
      throw Exception(
          'Unable to RTCPeerConnection::getRemoteDescription: not remote description');
    }
    return _remoteDescription;
  }

  @override
  Future<webrtc.RTCSessionDescription?> getLocalDescription() async =>
      _localDescription;

  @override
  Future<void> addCandidate(webrtc.RTCIceCandidate candidate) async {
    final raw = candidate.candidate ?? '';
    nativeAttemptedCandidates.add(raw);
    if (failOnCandidates.contains(raw)) {
      throw Exception('Native addCandidate failed for $raw');
    }
    nativeAppliedCandidates.add(raw);
  }

  @override
  Future<void> close() async {
    closed = true;
    _signalingState = webrtc.RTCSignalingState.RTCSignalingStateClosed;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    _signalingState = webrtc.RTCSignalingState.RTCSignalingStateClosed;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

webrtc.RTCIceCandidate _cand(String id, {String type = 'host'}) {
  return webrtc.RTCIceCandidate(
    'candidate:$id 1 udp 2122260223 192.168.1.10 50000 typ $type ufrag u1',
    '0',
    0,
  );
}

Future<void> _flushMicrotasks() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  const peerId = 'peer-remote-android';
  const callId = 'call-phase-03-29-test';
  late WebRTCConnectionManager manager;
  late List<String> diagLines;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    manager = WebRTCConnectionManager.instance;
    diagLines = <String>[];
    manager.diagLogOverride = diagLines.add;
    manager.resetPeerStateForTesting(peerId);
  });

  tearDown(() {
    manager.resetPeerStateForTesting(peerId);
    manager.diagLogOverride = null;
  });

  group('Phase 03.29 — Windows Callee Negotiation Unlock & Truthful ICE Delivery',
      () {
    test(
        'Test 1 — Asynchronous Windows Callee Stable transition unlocks and drains queued candidates natively',
        () async {
      final fakePc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final peer = SovereignPeer(fakePc, peerId, 101);
      manager.registerPeerForTesting(peerId, peer);

      // 1. Receive remote Offer.
      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nremote-offer', 'offer'),
      );
      expect(fakePc.signalingState,
          webrtc.RTCSignalingState.RTCSignalingStateHaveRemoteOffer);

      // 2. Create Answer (locks negotiation).
      final answer = await peer.createAnswer();
      expect(peer.negotiationLock, isTrue);

      // 3-4. setLocalDescription(answer) returns while still HaveRemoteOffer.
      await peer.setLocalDescription(answer);
      expect(peer.hasLocalSdp, isTrue);
      expect(peer.hasRemoteSdp, isTrue);
      expect(fakePc.signalingState,
          webrtc.RTCSignalingState.RTCSignalingStateHaveRemoteOffer);
      expect(peer.negotiationLock, isTrue);

      // 5. Queue remote ICE candidates while still locked / HaveRemoteOffer.
      final c1 = _cand('1', type: 'host');
      final c2 = _cand('2', type: 'srflx');
      final s1 = await peer.addCandidate(c1, callId: callId, transport: 'db');
      final s2 = await peer.addCandidate(c2, callId: callId, transport: 'db');
      expect(s1, IceCandidateDeliveryStatus.queued);
      expect(s2, IceCandidateDeliveryStatus.queued);
      expect(fakePc.nativeAppliedCandidates, isEmpty);
      expect(peer.iceQueue.length, 2);

      // 6. Trigger asynchronous Stable signaling-state callback.
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      // 7-8. Lock released and queued candidates forwarded natively in FIFO order.
      expect(peer.negotiationLock, isFalse);
      expect(peer.iceQueue, isEmpty);
      expect(fakePc.nativeAppliedCandidates, [c1.candidate, c2.candidate]);
    });

    test(
        'Test 2 — No false ICE_CANDIDATE_APPLIED while queued; emitted only after native addCandidate succeeds',
        () async {
      final fakePc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final peer = SovereignPeer(fakePc, peerId, 102);
      manager.registerPeerForTesting(peerId, peer);

      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nremote-offer', 'offer'),
      );
      final answer = await peer.createAnswer();
      await peer.setLocalDescription(answer);

      // Simulate Windows signalingState flipping to Stable on the PC getter
      // BEFORE onSignalingState unlocked negotiationLock (the exact Test U race).
      fakePc._signalingState = webrtc.RTCSignalingState.RTCSignalingStateStable;
      expect(peer.negotiationLock, isTrue);

      final c1 = _cand('10', type: 'host');
      final status = await manager.addIncomingCandidateWithStatus(
        peerId,
        c1,
        callId: callId,
        transport: 'database',
      );

      // Must be reported as queued, NOT applied!
      expect(status, IceCandidateDeliveryStatus.queued);
      expect(fakePc.nativeAppliedCandidates, isEmpty);
      expect(
        diagLines.where((l) => l.contains('ICE_CANDIDATE_APPLIED')),
        isEmpty,
      );
      expect(
        diagLines.where((l) => l.contains('ICE_CANDIDATE_QUEUED_FOR_UNLOCK')),
        hasLength(1),
      );

      final countersBefore = manager.getPeerIceCandidateCounters(peerId);
      expect(countersBefore.remoteApplied, 0);
      expect(countersBefore.remoteDeferred, 1);

      // Now trigger the async Stable callback to unlock and drain natively.
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      expect(peer.negotiationLock, isFalse);
      expect(fakePc.nativeAppliedCandidates, [c1.candidate]);
      expect(
        diagLines.where((l) => l.contains('ICE_CANDIDATE_APPLIED')),
        hasLength(1),
      );

      final countersAfter = manager.getPeerIceCandidateCounters(peerId);
      expect(countersAfter.remoteApplied, 1);
      expect(countersAfter.remoteDeferred, 0);
      expect(countersAfter.remoteFailed, 0);
    });

    test(
        'Test 3 — Caller Answer state transition unlocks cleanly on asynchronous Stable',
        () async {
      final fakePc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final peer = SovereignPeer(fakePc, peerId, 103);
      manager.registerPeerForTesting(peerId, peer);

      // Caller creates and sets local Offer.
      final offer = await peer.createOffer();
      expect(peer.negotiationLock, isTrue);
      await peer.setLocalDescription(offer);
      expect(fakePc.signalingState,
          webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer);

      // Caller applies remote Answer; Windows returns while still HaveLocalOffer.
      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nremote-answer', 'answer'),
      );
      expect(peer.hasLocalSdp, isTrue);
      expect(peer.hasRemoteSdp, isTrue);
      expect(peer.negotiationLock, isTrue);

      // Candidate arrives via manager before async Stable callback.
      final c1 = _cand('20', type: 'srflx');
      final beforeStatus = await manager.addIncomingCandidateWithStatus(
        peerId,
        c1,
        callId: callId,
        transport: 'database',
      );
      expect(beforeStatus, IceCandidateDeliveryStatus.queued);
      expect(fakePc.nativeAppliedCandidates, isEmpty);

      // Async Stable callback fires -> unlocks and drains both queues.
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      expect(peer.negotiationLock, isFalse);
      expect(fakePc.nativeAppliedCandidates, [c1.candidate]);
      expect(manager.getPeerIceCandidateCounters(peerId).remoteApplied, 1);
    });

    test(
        'Test 4 — ICE restart Answer path unlocks and drains restart candidates on async Stable',
        () async {
      final fakePc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final peer = SovereignPeer(fakePc, peerId, 104);
      manager.registerPeerForTesting(peerId, peer);

      // Initial negotiation completes.
      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\ninitial-offer', 'offer'),
      );
      final initialAnswer = await peer.createAnswer();
      await peer.setLocalDescription(initialAnswer);
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();
      expect(peer.negotiationLock, isFalse);

      // ICE restart Offer arrives on callee -> createAnswer -> setLocalDescription.
      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nrestart-offer', 'offer'),
      );
      final restartAnswer = await peer.createAnswer();
      expect(peer.negotiationLock, isTrue);
      await peer.setLocalDescription(restartAnswer);
      expect(peer.negotiationLock, isTrue);
      expect(fakePc.signalingState,
          webrtc.RTCSignalingState.RTCSignalingStateHaveRemoteOffer);

      // Restart candidates arrive while still HaveRemoteOffer / locked.
      final rc1 = _cand('30', type: 'host');
      final rc2 = _cand('31', type: 'srflx');
      expect(
        await peer.addCandidate(rc1, callId: callId, transport: 'database'),
        IceCandidateDeliveryStatus.queued,
      );
      expect(
        await peer.addCandidate(rc2, callId: callId, transport: 'database'),
        IceCandidateDeliveryStatus.queued,
      );
      expect(fakePc.nativeAppliedCandidates, isEmpty);

      // Async Stable fires -> unlocks and drains restart candidates natively.
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      expect(peer.negotiationLock, isFalse);
      expect(fakePc.nativeAppliedCandidates, [rc1.candidate, rc2.candidate]);
    });

    test(
        'Test 5 — Stale PeerConnection callback from generation N cannot unlock or drain into generation N+1',
        () async {
      final oldPc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final oldPeer = SovereignPeer(oldPc, peerId, 200);
      manager.registerPeerForTesting(peerId, oldPeer);

      // Generation N receives Offer, creates Answer, queues candidate.
      await oldPeer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nold-offer', 'offer'),
      );
      final oldAnswer = await oldPeer.createAnswer();
      await oldPeer.setLocalDescription(oldAnswer);
      final oldCand = _cand('40', type: 'host');
      expect(
        await oldPeer.addCandidate(oldCand, callId: callId, transport: 'db'),
        IceCandidateDeliveryStatus.queued,
      );

      // Generation N is replaced by Generation N+1 (which is currently locked).
      final newPc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final newPeer = SovereignPeer(newPc, peerId, 201);
      manager.registerPeerForTesting(peerId, newPeer);
      await newPeer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nnew-offer', 'offer'),
      );
      await newPeer.createAnswer();
      expect(newPeer.negotiationLock, isTrue);

      // Delayed Stable callback from obsolete generation N fires (even before dispose).
      oldPc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      // Must NOT unlock generation N+1, and must NOT drain old candidate anywhere.
      expect(newPeer.negotiationLock, isTrue);
      expect(oldPc.nativeAppliedCandidates, isEmpty);
      expect(newPc.nativeAppliedCandidates, isEmpty);

      // Disposing oldPeer clears its queue and remains inert.
      await oldPeer.dispose();
      oldPc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();
      expect(oldPc.nativeAppliedCandidates, isEmpty);
      expect(newPc.nativeAppliedCandidates, isEmpty);
    });

    test(
        'Test 6 — Native addCandidate failure is reported truthfully and does not block subsequent candidates',
        () async {
      final fakePc = _FakeWindowsPeerConnection(asyncStableTransition: true);
      final peer = SovereignPeer(fakePc, peerId, 106);
      manager.registerPeerForTesting(peerId, peer);

      await peer.setRemoteDescription(
        webrtc.RTCSessionDescription('v=0\r\nremote-offer', 'offer'),
      );
      final answer = await peer.createAnswer();
      await peer.setLocalDescription(answer);

      final failingCand = _cand('50', type: 'host');
      final goodCand = _cand('51', type: 'srflx');
      fakePc.failOnCandidates.add(failingCand.candidate!);

      // Queue both candidates while locked.
      expect(
        await peer.addCandidate(failingCand,
            callId: callId, transport: 'database'),
        IceCandidateDeliveryStatus.queued,
      );
      expect(
        await peer.addCandidate(goodCand,
            callId: callId, transport: 'database'),
        IceCandidateDeliveryStatus.queued,
      );

      // Unlock via async Stable callback.
      fakePc.emitSignalingState(
          webrtc.RTCSignalingState.RTCSignalingStateStable);
      await _flushMicrotasks();

      // Both were attempted; only goodCand succeeded natively.
      expect(fakePc.nativeAttemptedCandidates,
          [failingCand.candidate, goodCand.candidate]);
      expect(fakePc.nativeAppliedCandidates, [goodCand.candidate]);

      // Diagnostics and counters must truthfully record 1 failure and 1 applied.
      expect(
        diagLines.where((l) => l.contains('ICE_CANDIDATE_APPLY_FAILED')),
        hasLength(1),
      );
      expect(
        diagLines.where((l) => l.contains('ICE_CANDIDATE_APPLIED')),
        hasLength(1),
      );
      final counters = manager.getPeerIceCandidateCounters(peerId);
      expect(counters.remoteFailed, 1);
      expect(counters.remoteApplied, 1);
      expect(counters.remoteDeferred, 0);
    });
  });
}
