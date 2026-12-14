import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:get/get.dart';
import 'package:talkmate_ai/core/communication/ice_diagnostics_collector.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// [Stage R30]: Strict WebRTC Lifecycle States
/// [PHASE 03.26A] Result of evaluating whether TURN relay-only ICE recovery is safe.
class IceTransportPolicyDecision {
  final String policy; // 'relay' or 'all'
  final bool hasValidTurn;
  final int validTurnUrlCount;
  final String reason;

  const IceTransportPolicyDecision({
    required this.policy,
    required this.hasValidTurn,
    required this.validTurnUrlCount,
    required this.reason,
  });
}

/// [PHASE 03.26A] Evaluates ICE server configurations to prevent forcing
/// `iceTransportPolicy='relay'` when no valid TURN server is available.
class IceTransportPolicySelector {
  IceTransportPolicySelector._();

  static bool isValidTurnUrl(Object? raw) {
    if (raw == null) return false;
    final trimmed = raw.toString().trim();
    if (trimmed.isEmpty || trimmed.contains(' ')) return false;
    final lower = trimmed.toLowerCase();
    String rest;
    if (lower.startsWith('turns:')) {
      rest = trimmed.substring(6);
    } else if (lower.startsWith('turn:')) {
      rest = trimmed.substring(5);
    } else {
      return false;
    }
    if (rest.startsWith('//')) {
      rest = rest.substring(2);
    }
    final queryIdx = rest.indexOf('?');
    final hostPort = (queryIdx >= 0 ? rest.substring(0, queryIdx) : rest).trim();
    if (hostPort.isEmpty) return false;
    if (hostPort.startsWith('[')) {
      final closeIdx = hostPort.indexOf(']');
      return closeIdx > 1;
    }
    final colonIdx = hostPort.indexOf(':');
    final host = (colonIdx >= 0 ? hostPort.substring(0, colonIdx) : hostPort).trim();
    return host.isNotEmpty;
  }

  static int countValidTurnUrls(List<Map<String, dynamic>>? iceServers) {
    if (iceServers == null || iceServers.isEmpty) return 0;
    var count = 0;
    for (final server in iceServers) {
      final urls = server['urls'];
      if (urls is String) {
        if (isValidTurnUrl(urls)) count++;
      } else if (urls is Iterable) {
        for (final entry in urls) {
          if (isValidTurnUrl(entry)) count++;
        }
      }
      final singleUrl = server['url'];
      if (singleUrl is String && isValidTurnUrl(singleUrl)) {
        count++;
      }
    }
    return count;
  }

  static IceTransportPolicyDecision selectRecoveryPolicy(
    List<Map<String, dynamic>>? iceServers, {
    bool fetchFailed = false,
  }) {
    if (fetchFailed) {
      return const IceTransportPolicyDecision(
        policy: 'all',
        hasValidTurn: false,
        validTurnUrlCount: 0,
        reason: 'turn_fetch_failed',
      );
    }
    if (iceServers == null || iceServers.isEmpty) {
      return const IceTransportPolicyDecision(
        policy: 'all',
        hasValidTurn: false,
        validTurnUrlCount: 0,
        reason: 'empty_ice_servers',
      );
    }
    final validTurnCount = countValidTurnUrls(iceServers);
    if (validTurnCount > 0) {
      return IceTransportPolicyDecision(
        policy: 'relay',
        hasValidTurn: true,
        validTurnUrlCount: validTurnCount,
        reason: 'valid_turn_available',
      );
    }
    return const IceTransportPolicyDecision(
      policy: 'all',
      hasValidTurn: false,
      validTurnUrlCount: 0,
      reason: 'no_valid_turn_servers',
    );
  }
}

/// [PHASE 03.26A / 03.26A.4] Generation-, call-, and negotiation-scoped ICE
/// connectivity watchdog entry.
class _IceWatchdogEntry {
  final String callId;
  final int peerGeneration;
  final String? negotiationId;
  final Timer timer;

  const _IceWatchdogEntry({
    required this.callId,
    required this.peerGeneration,
    this.negotiationId,
    required this.timer,
  });
}

enum CallState {
  idle,
  initializing,
  negotiating,
  connected,
  mediaFlowing,
  answering,
  disposing,
  closed
}

/// [PHASE 03.29]: Truthful outcome of attempting to deliver a remote ICE
/// candidate to a [SovereignPeer]'s native `RTCPeerConnection`.
enum IceCandidateDeliveryStatus {
  /// Native `pc.addCandidate()` completed successfully.
  applied,

  /// Candidate was accepted into an internal queue and has NOT yet reached
  /// the native `RTCPeerConnection`.
  queued,

  /// Candidate was rejected by lifecycle or validation guards (disposed,
  /// closed, stale generation, or empty candidate).
  rejected,

  /// Native `pc.addCandidate()` was attempted and threw an error.
  failed,
}

class _QueuedPeerCandidate {
  final webrtc.RTCIceCandidate candidate;
  final String? callId;
  final String transport;
  final String fingerprint;

  const _QueuedPeerCandidate({
    required this.candidate,
    required this.callId,
    required this.transport,
    required this.fingerprint,
  });
}

/// [Stage R30]: Persistent Peer Container for State Hardening
class SovereignPeer {
  final webrtc.RTCPeerConnection pc;
  final String userId;
  final int peerGeneration;
  bool hasLocalSdp = false;
  bool hasRemoteSdp = false;
  bool negotiationLock = false;
  bool isInitializing = false;
  final List<_QueuedPeerCandidate> _queuedCandidates = [];
  bool _isDrainingIceQueue = false;
  Future<void> _nativeAddTail = Future<void>.value();
  final Set<String> processedTrackIds = {};
  CallState state = CallState.idle;
  bool isDisposed = false;
  DateTime? iceConnectedAt; // [Area 2]: DTLS Watchdog start time
  bool signalingFrozen = false; // [Deterministic] Hard lock after Answer
  bool hasAnswered = false; // [Idempotency] Zero duplicate writes
  bool isIceEmissionStopped = false; // [Governance] Controlled emission

  /// [PHASE 03.29]: Optional guard verifying this peer is still the active
  /// generation in [WebRTCConnectionManager]. Prevents stale callbacks from
  /// unlocking or draining candidates into a replaced PeerConnection.
  bool Function()? isCurrentGenerationGuard;

  /// [PHASE 03.29]: Invoked when a queued candidate finishes its actual native
  /// `pc.addCandidate()` attempt (either [IceCandidateDeliveryStatus.applied]
  /// or [IceCandidateDeliveryStatus.failed]).
  void Function(
    SovereignPeer peer,
    webrtc.RTCIceCandidate candidate,
    IceCandidateDeliveryStatus status, {
    String? callId,
    String transport,
    Object? error,
  })? onCandidateNativeOutcome;

  /// [PHASE 03.29]: Optional diagnostic log sink (defaults to [CallDiagLogger.log]).
  void Function(String line)? diagLog;

  /// Read-only view of candidates currently queued inside this peer awaiting
  /// SDP readiness / negotiation unlock before native `addCandidate()`.
  List<webrtc.RTCIceCandidate> get iceQueue =>
      List<webrtc.RTCIceCandidate>.unmodifiable(
        _queuedCandidates.map((e) => e.candidate),
      );

  // [R34] Perfect Negotiation State
  bool makingOffer = false;
  bool isSettingRemoteAnswerPending = false;
  // Note: isPolite is managed by CommunicationController but used here for logic

  static int _globalPeerCounter = 0;
  SovereignPeer(this.pc, this.userId, [int? generation])
      : peerGeneration = generation ?? ++_globalPeerCounter;

  void _emitDiag(String line) {
    (diagLog ?? CallDiagLogger.log)(line);
  }

  bool _isCurrentGeneration() {
    if (isDisposed) return false;
    final guard = isCurrentGenerationGuard;
    if (guard != null && !guard()) return false;
    return true;
  }

  void transition(CallState newState) {
    debugPrint(
        '🧭 [R30] State Transition ($userId): ${state.name} → ${newState.name}');
    state = newState;
  }

  /// [Area 1]: Explicitly reset flags for new negotiation cycles
  void resetSdpFlags() {
    debugPrint('🚩 [Area 1] SDP Flags Reset ($userId)');
    hasLocalSdp = false;
    hasRemoteSdp = false;
  }

  /// [R30] Native Call Protection Guard
  bool _pcGuard(String callName) {
    if (isDisposed) {
      debugPrint(
          '🚫 [R30] Event Ignored - Disposed State ($userId: $callName)');
      return false;
    }
    if (isCurrentGenerationGuard != null && !isCurrentGenerationGuard!()) {
      debugPrint(
          '🚫 [PHASE 03.29] Event Ignored - Stale Peer Generation ($userId gen=$peerGeneration: $callName)');
      return false;
    }
    // Unified check for disposed or closed state
    if (pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateClosed) {
      debugPrint(
          '⚠️ [R30] Native Call Blocked - Invalid PC State (Closed Signaling) ($userId: $callName)');
      return false;
    }

    return true;
  }

  /// [R30] Atomic Negotiation Lock
  Future<webrtc.RTCSessionDescription> createOffer(
      [Map<String, dynamic>? constraints]) async {
    if (!_pcGuard('createOffer')) throw Exception('Invalid PC State');

    debugPrint('🔄 [R30] Negotiation Locked ($userId)');
    resetSdpFlags(); // [Area 1]: Reset version-scoped flags on new offer
    negotiationLock = true;
    transition(CallState.negotiating);

    try {
      CallDiagLogger.log(
          '[CALL_DIAG] CREATE_OFFER_START: peer=$userId, pcId=${pc.hashCode.toRadixString(16)}, iceRestart=${constraints?['iceRestart'] == true}');
      final offer = await pc.createOffer(constraints ?? {});
      final sdp = offer.sdp;
      if (sdp == null || sdp.trim().isEmpty) {
        throw Exception('createOffer produced null or empty SDP');
      }
      CallDiagLogger.log(
          '[CALL_DIAG] CREATE_OFFER_DONE: peer=$userId, pcId=${pc.hashCode.toRadixString(16)}, type=${offer.type}');
      return offer;
    } catch (e) {
      negotiationLock = false;
      rethrow;
    }
  }

  Future<void> setLocalDescription(
      webrtc.RTCSessionDescription description) async {
    if (!_pcGuard('setLocalDescription')) return;
    final sdp = description.sdp;
    final type = description.type;
    if (type == null || type.trim().isEmpty) {
      debugPrint(
          '❌ [SDP_GUARD] setLocalDescription rejected: type is null/empty');
      return;
    }
    // Note: 'rollback' in WebRTC specification may have null SDP in standard W3C,
    // but in flutter_webrtc on Android native JNI, passing null SDP causes a fatal
    // NullPointerException in org.webrtc.JniHelper.getStringBytes.
    if (sdp == null || sdp.trim().isEmpty) {
      debugPrint(
          '❌ [SDP_GUARD] setLocalDescription rejected: description.sdp is null/empty (type=$type)');
      return;
    }

    final pcId = pc.hashCode.toRadixString(16);
    final beforeState = pc.signalingState?.name ?? 'unknown';
    final sw = Stopwatch()..start();
    CallDiagLogger.log(
        '[CALL_DIAG] SET_LOCAL_DESCRIPTION_START: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState');
    try {
      await pc.setLocalDescription(description);
      hasLocalSdp = true;
      CallDiagLogger.log(
          '[CALL_DIAG] SET_LOCAL_DESCRIPTION_DONE: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState, stateAfter=${pc.signalingState?.name ?? 'unknown'}, elapsedMs=${sw.elapsedMilliseconds}');
    } catch (e) {
      CallDiagLogger.log(
          '[CALL_DIAG] SET_LOCAL_DESCRIPTION_FAILED: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState, elapsedMs=${sw.elapsedMilliseconds}, error=${e.runtimeType}');
      rethrow;
    }

    // [R30] Immediate optimization when signalingState updates synchronously
    // (e.g., Android). On Windows where signalingState transitions to Stable
    // asynchronously, notifySignalingStateChanged() performs the unlock.
    if (pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateStable &&
        hasRemoteSdp) {
      _unlockNegotiation(trigger: 'setLocalDescription');
    }
  }

  Future<void> setRemoteDescription(
      webrtc.RTCSessionDescription description) async {
    if (!_pcGuard('setRemoteDescription')) return;
    if (signalingFrozen) {
      debugPrint('🛡️ [R30] Signaling FROZEN - Remote SDP Ignored ($userId)');
      return;
    }
    final sdp = description.sdp;
    final type = description.type;
    if (type == null ||
        type.trim().isEmpty ||
        sdp == null ||
        sdp.trim().isEmpty) {
      debugPrint(
          '❌ [SDP_GUARD] setRemoteDescription rejected: type or sdp is null/empty');
      return;
    }
    final pcId = pc.hashCode.toRadixString(16);
    final beforeState = pc.signalingState?.name ?? 'unknown';
    final sw = Stopwatch()..start();
    CallDiagLogger.log(
        '[CALL_DIAG] SET_REMOTE_DESCRIPTION_START: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState');
    try {
      await pc.setRemoteDescription(description);
      hasRemoteSdp = true;
      CallDiagLogger.log(
          '[CALL_DIAG] SET_REMOTE_DESCRIPTION_DONE: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState, stateAfter=${pc.signalingState?.name ?? 'unknown'}, elapsedMs=${sw.elapsedMilliseconds}');
    } catch (e) {
      CallDiagLogger.log(
          '[CALL_DIAG] SET_REMOTE_DESCRIPTION_FAILED: peer=$userId, pcId=$pcId, type=$type, stateBefore=$beforeState, elapsedMs=${sw.elapsedMilliseconds}, error=${e.runtimeType}');
      rethrow;
    }

    // Immediate optimization when signalingState updates synchronously;
    // asynchronous Stable transitions are handled by notifySignalingStateChanged().
    if (pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateStable &&
        hasLocalSdp) {
      _unlockNegotiation(trigger: 'setRemoteDescription');
    }
  }

  bool get isStable =>
      pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateStable;

  /// [PHASE 03.29]: Signaling-state-driven unlock hook invoked from native
  /// `pc.onSignalingState`. Handles platforms (such as Windows `flutter_webrtc`)
  /// where `pc.signalingState` transitions to `Stable` asynchronously after
  /// `setLocalDescription()` / `setRemoteDescription()` resolves.
  void notifySignalingStateChanged(webrtc.RTCSignalingState newState) {
    if (isDisposed ||
        newState == webrtc.RTCSignalingState.RTCSignalingStateClosed) {
      return;
    }
    if (!_isCurrentGeneration()) {
      return;
    }
    if (newState == webrtc.RTCSignalingState.RTCSignalingStateStable) {
      onSignalingStateStable();
    }
  }

  /// [PHASE 03.29]: Idempotently unlocks negotiation and drains queued ICE
  /// candidates once this peer reaches `RTCSignalingStateStable` with both SDPs.
  void onSignalingStateStable() {
    if (!_isCurrentGeneration()) return;
    if (pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateClosed) {
      return;
    }
    if (!hasLocalSdp || !hasRemoteSdp) return;

    if (negotiationLock) {
      _unlockNegotiation(
        trigger: 'onSignalingStateStable',
        confirmedStable: true,
      );
    } else if (_queuedCandidates.isNotEmpty) {
      unawaited(_drainIceQueue(confirmedStable: true));
    }
  }

  /// [R30] Native Guarded createAnswer
  Future<webrtc.RTCSessionDescription> createAnswer(
      [Map<String, dynamic>? constraints]) async {
    if (!_pcGuard('createAnswer')) throw Exception('PeerConnection is NULL');

    debugPrint('🔄 [R30] Negotiation Locked (Answer) ($userId)');
    negotiationLock = true;
    transition(CallState.answering);

    try {
      final answer = await pc.createAnswer(constraints ?? {});
      final sdp = answer.sdp;
      if (sdp == null || sdp.trim().isEmpty) {
        throw Exception('createAnswer produced null or empty SDP');
      }
      return answer;
    } catch (e) {
      negotiationLock = false;
      rethrow;
    }
  }

  void _unlockNegotiation({
    String trigger = 'unknown',
    bool confirmedStable = false,
  }) {
    if (!_isCurrentGeneration()) return;
    if (!negotiationLock) return;
    if (!confirmedStable &&
        pc.signalingState != webrtc.RTCSignalingState.RTCSignalingStateStable) {
      debugPrint('⚠️ [R30] Unlock Deferred - PC Not Stable ($userId)');
      return;
    }
    if (!hasLocalSdp || !hasRemoteSdp) {
      debugPrint(
          '⚠️ [R30] Unlock Deferred - Incomplete SDPs ($userId: Local=$hasLocalSdp, Remote=$hasRemoteSdp)');
      return;
    }

    debugPrint('🔓 [R30] Negotiation Unlocked ($userId, trigger=$trigger)');
    negotiationLock = false;
    transition(CallState.connected);
    _emitDiag(
        '[CALL_DIAG] PEER_NEGOTIATION_UNLOCKED: peer=$userId, gen=$peerGeneration, trigger=$trigger, queuedCandidates=${_queuedCandidates.length}');
    unawaited(_drainIceQueue(confirmedStable: confirmedStable));
  }

  /// Serializes native `pc.addCandidate()` calls on this PeerConnection so
  /// direct and drained candidates preserve strict ordering without races.
  Future<T> _runSerializedNativeAdd<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _nativeAddTail = _nativeAddTail.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// [R30 / PHASE 03.29] Truthful ICE Candidate Delivery & Staging Queue.
  ///
  /// Returns:
  /// - [IceCandidateDeliveryStatus.applied] ONLY after native `pc.addCandidate()`
  ///   completes successfully.
  /// - [IceCandidateDeliveryStatus.queued] when accepted into `iceQueue` to
  ///   await SDP readiness, negotiation unlock, or active queue drain.
  /// - [IceCandidateDeliveryStatus.rejected] when blocked by lifecycle/validation
  ///   guards (disposed, closed, stale generation, empty candidate).
  /// - [IceCandidateDeliveryStatus.failed] when native `pc.addCandidate()` throws.
  Future<IceCandidateDeliveryStatus> addCandidate(
    webrtc.RTCIceCandidate candidate, {
    String? callId,
    String transport = 'unknown',
  }) async {
    if (!_pcGuard('addCandidate')) return IceCandidateDeliveryStatus.rejected;
    final raw = candidate.candidate ?? '';
    if (raw.trim().isEmpty) return IceCandidateDeliveryStatus.rejected;

    final fp = '${candidate.sdpMid}_${candidate.sdpMLineIndex}_${raw.hashCode}';
    final isReadyForNative = hasRemoteSdp &&
        hasLocalSdp &&
        !negotiationLock &&
        pc.signalingState == webrtc.RTCSignalingState.RTCSignalingStateStable;

    // [Area 1 / PHASE 03.29]: Strict Gating — Require BOTH remote and local
    // descriptions, unlocked negotiation, and Stable signaling state.
    // Also enqueue if a queue drain is already in progress to preserve FIFO order.
    if (!isReadyForNative ||
        _isDrainingIceQueue ||
        _queuedCandidates.isNotEmpty) {
      final alreadyQueued = _queuedCandidates.any((e) => e.fingerprint == fp);
      if (!alreadyQueued) {
        _queuedCandidates.add(_QueuedPeerCandidate(
          candidate: candidate,
          callId: callId,
          transport: transport,
          fingerprint: fp,
        ));
      }
      debugPrint(
          '📦 [R30] ICE Candidate Queued ($userId) (Local: $hasLocalSdp, Remote: $hasRemoteSdp, Locked: $negotiationLock, State: ${pc.signalingState}, QueueLen: ${_queuedCandidates.length})');
      if (isReadyForNative && !_isDrainingIceQueue) {
        unawaited(_drainIceQueue());
      }
      return IceCandidateDeliveryStatus.queued;
    }

    try {
      final outcome = await _runSerializedNativeAdd<IceCandidateDeliveryStatus>(
        () async {
          if (!_pcGuard('addCandidate_native')) {
            return IceCandidateDeliveryStatus.rejected;
          }
          await pc.addCandidate(candidate);
          if (!_isCurrentGeneration()) {
            return IceCandidateDeliveryStatus.rejected;
          }
          return IceCandidateDeliveryStatus.applied;
        },
      );
      return outcome;
    } catch (e) {
      debugPrint('⚠️ [R30] ICE Native Add Failed: $e');
      return IceCandidateDeliveryStatus.failed;
    }
  }

  /// [PHASE 03.29]: Drains queued candidates into the native PeerConnection in
  /// FIFO order once SDP readiness and negotiation unlock conditions are met.
  Future<void> drainIceQueue({bool confirmedStable = false}) =>
      _drainIceQueue(confirmedStable: confirmedStable);

  Future<void> _drainIceQueue({bool confirmedStable = false}) async {
    if (_isDrainingIceQueue) return;
    if (!_isCurrentGeneration() || _queuedCandidates.isEmpty) return;

    // Safety double-check for drain
    if (!hasLocalSdp || !hasRemoteSdp || negotiationLock) return;
    if (!confirmedStable &&
        pc.signalingState != webrtc.RTCSignalingState.RTCSignalingStateStable) {
      return;
    }

    _isDrainingIceQueue = true;
    try {
      debugPrint(
          '🚰 [R30] ICE Queue Drain Started ($userId: ${_queuedCandidates.length} items)');
      while (_queuedCandidates.isNotEmpty) {
        if (!_isCurrentGeneration() ||
            pc.signalingState ==
                webrtc.RTCSignalingState.RTCSignalingStateClosed) {
          _queuedCandidates.clear();
          break;
        }
        if (negotiationLock || !hasLocalSdp || !hasRemoteSdp) {
          // A new negotiation (e.g., ICE restart) locked the peer mid-drain;
          // keep remaining candidates queued until the next Stable transition.
          break;
        }

        final item = _queuedCandidates.removeAt(0);
        try {
          final delivered = await _runSerializedNativeAdd<bool>(() async {
            if (!_isCurrentGeneration() ||
                pc.signalingState ==
                    webrtc.RTCSignalingState.RTCSignalingStateClosed) {
              return false;
            }
            await pc.addCandidate(item.candidate);
            return _isCurrentGeneration();
          });

          if (!delivered) {
            _queuedCandidates.clear();
            break;
          }

          onCandidateNativeOutcome?.call(
            this,
            item.candidate,
            IceCandidateDeliveryStatus.applied,
            callId: item.callId,
            transport: item.transport,
          );
        } catch (e) {
          debugPrint('⚠️ [R30] ICE Drain Native Error (Continuing): $e');
          onCandidateNativeOutcome?.call(
            this,
            item.candidate,
            IceCandidateDeliveryStatus.failed,
            callId: item.callId,
            transport: item.transport,
            error: e,
          );
        }
      }
    } finally {
      _isDrainingIceQueue = false;
    }
  }

  // Dispose Fence
  Future<void> dispose() async {
    if (isDisposed) return;
    debugPrint('🛑 [R30] Dispose Fence Activated ($userId)');
    isDisposed = true;
    state = CallState.disposing;

    _queuedCandidates.clear();
    try {
      await pc.close();
      await pc.dispose();
    } catch (e) {
      debugPrint('⚠️ [R30] Dispose error: $e');
    }
    state = CallState.closed;
  }

  // Expose necessary getters for legacy compatibility
  webrtc.RTCIceConnectionState? get iceConnectionState => pc.iceConnectionState;
  Future<List<webrtc.RTCRtpSender>> getSenders() => pc.getSenders();
  Future<List<webrtc.RTCRtpReceiver>> getReceivers() => pc.getReceivers();
  Future<List<webrtc.StatsReport>> getStats() => pc.getStats();
  Future<webrtc.RTCSessionDescription?> getRemoteDescription() =>
      pc.getRemoteDescription();

  Future<void> setConfiguration(Map<String, dynamic> configuration) async {
    if (!_pcGuard('setConfiguration')) return;
    await pc.setConfiguration(configuration);
  }

  Future<webrtc.RTCSessionDescription> restartIce() async {
    if (!_pcGuard('restartIce')) throw Exception('Invalid PC State');
    return await createOffer({'iceRestart': true});
  }

  Future<void> addTrack(webrtc.MediaStreamTrack track,
      [webrtc.MediaStream? stream]) async {
    if (!_pcGuard('addTrack')) return;
    if (stream != null) {
      await pc.addTrack(track, stream);
    } else {
      await pc.addTrack(track);
    }
    if (track.kind == 'video') {
      CallDiagLogger.log(
          '[CALL_DIAG] VIDEO_SENDER_ATTACHED: peer=$userId, pcId=${pc.hashCode.toRadixString(16)}, trackId=${track.id}, enabled=${track.enabled}, streamId=${stream?.id ?? 'none'}');
    }
  }

  Future<void> removeTrack(webrtc.RTCRtpSender sender) async {
    if (!_pcGuard('removeTrack')) return;
    await pc.removeTrack(sender);
  }

  /// [Carrier-Grade] Area 6: Dynamic Bitrate Control
  Future<void> setBitrate(int kbps) async {
    if (!_pcGuard('setBitrate')) return;
    final senders = await pc.getSenders();
    for (var sender in senders) {
      if (sender.track?.kind == 'audio') {
        final parameters = sender.parameters;
        if (parameters.encodings != null && parameters.encodings!.isNotEmpty) {
          for (var encoding in parameters.encodings!) {
            encoding.maxBitrate = kbps * 1000;
          }
          await sender.setParameters(parameters);
          debugPrint(
              '📉 [Carrier-Grade] Area 6: Bitrate limited to ${kbps}kbps ($userId)');
        }
      }
    }
  }

  Future<webrtc.RTCRtpTransceiver> addTransceiver({
    webrtc.RTCRtpMediaType? kind,
    webrtc.MediaStreamTrack? track,
    webrtc.RTCRtpTransceiverInit? init,
  }) async {
    if (!_pcGuard('addTransceiver')) throw Exception('Invalid PC State');
    if (kind != null) {
      return await pc.addTransceiver(
          kind: kind, init: init ?? webrtc.RTCRtpTransceiverInit());
    } else if (track != null) {
      return await pc.addTransceiver(
          track: track, init: init ?? webrtc.RTCRtpTransceiverInit());
    } else {
      throw Exception(
          'Either kind or track must be provided to addTransceiver');
    }
  }

  Future<List<webrtc.RTCRtpTransceiver>> getTransceivers() async {
    if (!_pcGuard('getTransceivers')) return [];
    return await pc.getTransceivers();
  }

  set onIceCandidate(Function(webrtc.RTCIceCandidate?)? callback) =>
      pc.onIceCandidate = callback;
  set onTrack(Function(webrtc.RTCTrackEvent)? callback) =>
      pc.onTrack = callback;
  set onConnectionState(Function(webrtc.RTCPeerConnectionState)? callback) =>
      pc.onConnectionState = callback;
  set onIceConnectionState(Function(webrtc.RTCIceConnectionState)? callback) =>
      pc.onIceConnectionState = callback;
  set onSignalingState(Function(webrtc.RTCSignalingState)? callback) =>
      pc.onSignalingState = callback;

  Future<void> dumpForensicDetails() async {
    debugPrint('[R31][WINDOWS_AUDIO_FLOW] --- START FOR $userId ---');
    try {
      final senders = await pc.getSenders();
      final receivers = await pc.getReceivers();
      final transceivers = await pc.getTransceivers();

      for (var s in senders) {
        final t = s.track;
        if (t != null) {
          debugPrint(
              '  [SENDER] kind=${t.kind}, id=${t.id}, enabled=${t.enabled}');
        }
      }
      for (var r in receivers) {
        final t = r.track;
        if (t != null) {
          debugPrint(
              '  [RECEIVER] kind=${t.kind}, id=${t.id}, enabled=${t.enabled}');
        }
      }
      for (var tr in transceivers) {
        debugPrint('  [TRANSCEIVER] mid=${tr.mid}');
      }

      final local = await pc.getLocalDescription();
      final remote = await pc.getRemoteDescription();
      debugPrint('  [SDP] Local: ${local?.type}, Remote: ${remote?.type}');
      if (local != null) {
        final lines = local.sdp?.split('\n') ?? [];
        final mLines = lines.where((l) => l.startsWith('m=')).toList();
        debugPrint('  [SDP] Local m-lines: ${mLines.length} -> $mLines');
        debugPrint('  [SDP] Local Audio/Video Count: '
            'A=${lines.where((l) => l.contains('m=audio')).length}, '
            'V=${lines.where((l) => l.contains('m=video')).length}');
      }
      // [NEW] Android Diagnostic Phase (R32 Preparation)
      if (GetPlatform.isAndroid) {
        debugPrint('[R31][ANDROID_DIAGNOSTIC] Starting sender trace...');
        for (var s in senders) {
          debugPrint('ANDROID SENDER TRACK: ${s.track?.kind} '
              'enabled=${s.track?.enabled}');
        }

        // [R32] PART 1 — SELECTED PAIR FORENSIC EXTRACTION
        try {
          final stats = await pc.getStats();
          Map<dynamic, dynamic>? selectedPair;
          Map<dynamic, dynamic>? localCandidate;
          Map<dynamic, dynamic>? remoteCandidate;

          for (var report in stats) {
            if (report.type == 'candidate-pair' &&
                report.values['selected'] == true) {
              selectedPair = report.values;
            }
          }

          if (selectedPair != null) {
            final localId = selectedPair['localCandidateId'];
            final remoteId = selectedPair['remoteCandidateId'];

            for (var report in stats) {
              if (report.id == localId) localCandidate = report.values;
              if (report.id == remoteId) remoteCandidate = report.values;
            }

            final localType = localCandidate?['candidateType'] ?? 'unknown';
            final remoteType = remoteCandidate?['candidateType'] ?? 'unknown';

            debugPrint('[R32][ICE_SELECTED_PAIR]');
            debugPrint('localCandidateType=$localType');
            debugPrint('remoteCandidateType=$remoteType');
            debugPrint('candidatePairState=${selectedPair['state']}');
            debugPrint('priority=${selectedPair['priority']}');
          } else {
            debugPrint('[R32][ICE_SELECTED_PAIR] NONE_FOUND');
          }

          for (var report in stats) {
            if (report.type == 'outbound-rtp' &&
                report.values['kind'] == 'audio') {
              final bytesSent = report.values['bytesSent'];
              debugPrint(
                  '  [R32][STATS] bytesSent (audio outbound): $bytesSent');
            }
            if (report.type == 'media-source' &&
                report.values['kind'] == 'audio') {
              final audioLevel = report.values['audioLevel'];
              debugPrint('  [R32][STATS] audioLevel: $audioLevel');
            }
          }
        } catch (e) {
          debugPrint('  [R32][STATS_ERROR] Failed to get stats: $e');
        }
      }

      // [AEC_DIAGNOSTIC]: Windows Acoustic Echo Cancellation Stats
      if (GetPlatform.isWindows) {
        debugPrint('[R32][WINDOWS_AEC_DIAGNOSTIC] Starting stats trace...');
        final aecStats = await checkAECStats();
        debugPrint(
            '  [AEC] ERL (Echo Return Loss): ${aecStats['echoReturnLoss']}');
        debugPrint(
            '  [AEC] ERLE (Enhancement): ${aecStats['echoReturnLossEnhancement']}');

        if ((aecStats['echoReturnLoss'] ?? 0) < -0.5) {
          debugPrint(
              '  ⚠️ [AEC] ERL is negative/invalid! AEC might not be active.');
        }
      }
    } catch (e) {
      debugPrint('  [R32][FORENSIC_ERROR] Failed to dump details: $e');
    }
    debugPrint('[R32][DIAGNOSTIC] --- END ---');
  }

  /// [ADVISORY_SYSTEM]: Monitor AEC Effectiveness (ERL/ERLE)
  Future<Map<String, double>> checkAECStats() async {
    final Map<String, double> aecStats = {
      'echoReturnLoss': -1.0,
      'echoReturnLossEnhancement': -1.0,
    };

    try {
      final reports = await pc.getStats();
      for (var report in reports) {
        if (report.type == 'media-source' && report.values['kind'] == 'audio') {
          final erl = report.values['echoReturnLoss'];
          final erle = report.values['echoReturnLossEnhancement'];

          if (erl != null) {
            aecStats['echoReturnLoss'] =
                double.tryParse(erl.toString()) ?? -1.0;
          }
          if (erle != null) {
            aecStats['echoReturnLossEnhancement'] =
                double.tryParse(erle.toString()) ?? -1.0;
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ [AEC_DIAG] Failed to get AEC stats: $e');
    }

    return aecStats;
  }

  Future<void> close() => pc.close();
}

/// [Stage R3]: Sovereign WebRTC Connection Manager
/// Responsible for lifecycle of RTCPeerConnections and MediaStreams.
class WebRTCConnectionManager {
  static final WebRTCConnectionManager instance =
      WebRTCConnectionManager._internal();

  // Peer mapping: userId -> SovereignPeer
  final Map<String, SovereignPeer> _peers = {};

  Iterable<String> get allPeerIds => _peers.keys;

  // [Stage R7]: ICE Candidate Buffering (Legacy - moving to SovereignPeer)
  final Map<String, List<webrtc.RTCIceCandidate>> _pendingCandidates = {};

  // Local Stream
  webrtc.MediaStream? localStream;

  bool _isDisposing = false; // Guard for atomic disposal

  // [Stage R23]: ICE Watchdog Management
  final Map<String, _IceWatchdogEntry> _iceWatchdogs = {};
  static const Duration _iceWatchdogTimeout = Duration(seconds: 8);

  /// [Area 3]: ICE Failure Watchdog
  Function(String userId, String reason)? onIceFailure;

  /// [Area 7]: Hardware Device Change Watchdog
  Function()? onDeviceChange;

  void addLog(String message) {
    debugPrint(message);
  }

  WebRTCConnectionManager._internal() {
    webrtc.navigator.mediaDevices.ondevicechange = (event) {
      debugPrint('🔌 [Area 7] Native Device Change detected.');
      onDeviceChange?.call();
    };
  }

  // ICE Configuration
  // ICE Configuration
  final Map<String, dynamic> _iceConfig = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun1.l.google.com:19302'},
      {'urls': 'stun:stun2.l.google.com:19302'},
      {'urls': 'stun:stun3.l.google.com:19302'},
      {'urls': 'stun:stun4.l.google.com:19302'},
    ],
    // [ICE_REFINEMENT]: Configurable policy (Default: all, Test: relay)
    'iceTransportPolicy': 'all',
  };

  Map<String, dynamic> get iceConfig => _iceConfig;

  // [REPAIR P2]: Legacy OfferToReceiveAudio/OfferToReceiveVideo removed.
  // Under Unified Plan, media directions are controlled exclusively by the
  // explicit SendRecv transceivers created in initPeerConnection(). Keeping the
  // legacy receive flags here caused libwebrtc to synthesize extra recvonly
  // m-lines on top of the transceivers (duplicate/contradictory audio sections).
  final Map<String, dynamic> _constraints = {
    'mandatory': {},
    'optional': [],
    'sdpSemantics': 'unified-plan', // Ensure modern WebRTC behavior
  };

  /// [PHASE 03.26A] Sets ICE transport policy and applies it to active peers.
  void setIceTransportPolicy(String policy) {
    final normalized = (policy == 'relay') ? 'relay' : 'all';
    _iceConfig['iceTransportPolicy'] = normalized;
    addLog('🧊 ICE: Policy shifted to $normalized');
    for (final peer in _peers.values) {
      if (!peer.isDisposed) {
        unawaited(peer.pc.setConfiguration(_iceConfig).catchError((_) {}));
      }
    }
  }

  /// [PHASE 03.26A] Atomically updates ICE servers and transport policy on config & active peers.
  Future<void> applyIceConfiguration({
    required List<Map<String, dynamic>> servers,
    required String policy,
  }) async {
    final normalized = (policy == 'relay') ? 'relay' : 'all';
    _iceConfig['iceServers'] = servers;
    _iceConfig['iceTransportPolicy'] = normalized;
    addLog(
        '🧊 [Area 1] ICE Config updated (servers=${servers.length}, policy=$normalized)');

    for (final peer in _peers.values) {
      if (!peer.isDisposed) {
        try {
          await peer.pc.setConfiguration(_iceConfig);
          addLog(
              '✅ [Area 1] Applied ICE config (policy=$normalized) to peer: ${peer.userId}');
        } catch (e) {
          addLog(
              '⚠️ [Area 1] Failed to apply ICE config to peer ${peer.userId}: $e');
        }
      }
    }
  }

  String get currentIceTransportPolicy =>
      (_iceConfig['iceTransportPolicy']?.toString() ?? 'all');

  /// [Carrier-Grade] Area 1: Dynamic Update for ICE Servers (TURN Refresh)
  Future<void> setIceServers(List<Map<String, dynamic>> servers) async {
    _iceConfig['iceServers'] = servers;
    addLog(
        '🧊 [Area 1] ICE Servers updated in config (Count: ${servers.length})');

    // Proactively apply to all active peers
    for (var peer in _peers.values) {
      if (!peer.isDisposed) {
        try {
          await peer.pc.setConfiguration(_iceConfig);
          addLog(
              '✅ [Area 1] Applied fresh TURN config to peer: ${peer.userId}');
        } catch (e) {
          addLog(
              '⚠️ [Area 1] Failed to apply fresh config to ${peer.userId}: $e');
        }
      }
    }
  }

  Future<SovereignPeer> initPeerConnection(
    String remoteUserId, {
    required Function(webrtc.MediaStream stream) onStreamAdded,
    required Function(webrtc.RTCIceCandidate candidate) onIceCandidate,
    Function(webrtc.RTCIceConnectionState state)? onIceStateChanged,
    Function(webrtc.RTCSignalingState state)? onSignalingStateChanged,
    bool isVideo = false,
    bool isInitiator = true,
  }) async {
    // [R30] Re-entrancy Protection
    if (_peers[remoteUserId]?.isInitializing == true) {
      debugPrint('⚠️ [R30] Re-entrant Init Blocked ($remoteUserId)');
      return _peers[remoteUserId]!;
    }

    // [REPAIR P2]: No longer inject OfferToReceiveVideo. Receive direction is
    // guaranteed by the SendRecv transceivers added below.
    final customConstraints = Map<String, dynamic>.from(_constraints);

    final pc = await webrtc.createPeerConnection(_iceConfig, customConstraints);
    final peer = SovereignPeer(pc, remoteUserId);
    peer.isInitializing = true;
    peer.transition(CallState.initializing);
    _peers[remoteUserId] = peer;

    // [PHASE 03.20]: Only pre-add local transceivers on the Initiator (Caller).
    // On the Callee (isInitiator == false), pre-adding a transceiver before
    // setRemoteDescription(offer) creates a duplicate audio sender (audioSenders=2);
    // the callee binds its local audio track onto the negotiated remote transceiver
    // via ensureLocalAudioBoundForAnswer() instead.
    if (isInitiator && GetPlatform.isWindows && localStream != null) {
      addLog(
          '🔒 [R30] Media Authority Locked ($remoteUserId) (isVideo: $isVideo)');

      // [R30/R33] Unified Media Authority (Single m-line Enforcement)
      for (var track in localStream!.getTracks()) {
        if (track.kind == 'audio') {
          track.enabled = !_isAudioMuted;
        }
        try {
          await peer.pc.addTransceiver(
            track: track,
            init: webrtc.RTCRtpTransceiverInit(
              direction: webrtc.TransceiverDirection.SendRecv,
              streams: [localStream!],
            ),
          );
          addLog(
              '🔒 [R33] Track Bound & Transceiver Created: ${track.id} (${track.kind})');
        } catch (e) {
          addLog('⚠️ [R33] Track Bind Error: $e');
        }
      }
    } else if (isInitiator && !GetPlatform.isWindows && localStream != null) {
      // [REPAIR P1]: Android/non-Windows path now uses SendRecv (was SendOnly).
      for (var track in localStream!.getTracks()) {
        if (track.kind == 'audio') {
          track.enabled = !_isAudioMuted;
        }
        await peer.addTransceiver(
          track: track,
          init: webrtc.RTCRtpTransceiverInit(
            direction: webrtc.TransceiverDirection.SendRecv,
            streams: [localStream!],
          ),
        );
      }
    }

    peer.onTrack = (event) async {
      final track = event.track;
      final eventStreamIds = event.streams.map((s) => s.id).join(',');
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_TRACK_RECEIVED: peer=$remoteUserId, kind=${track.kind}, trackId=${track.id}, enabled=${track.enabled}, streams=${event.streams.length}');
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_TRACK_EVENT_RECEIVED: peerId=$remoteUserId, trackId=${track.id}, trackKind=${track.kind}, eventStreamCount=${event.streams.length}, eventStreamIds=$eventStreamIds');

      // [AUDIO_DEDUPLICATION]: Prevent double binding/playback if onTrack fires twice
      if (peer.processedTrackIds.contains(track.id)) {
        debugPrint(
            '🛡️ [R32] onTrack ignored (Duplicate Track ID: ${track.id})');
        return;
      }
      peer.processedTrackIds.add(track.id!);

      // [AUDIO_FIX]: Explicitly enable remote track
      track.enabled = true;
      try {
        event.receiver?.track?.enabled = true;
      } catch (_) {}

      if (track.kind == 'audio' && !track.enabled) {
        track.enabled = true;
        debugPrint('🎧 SHIELD: Audio track force-enabled (OEM/EdgeCase)');
      }

      debugPrint('[ANDROID] onTrack fired: ${track.kind}');
      // [Step 3 Diagnostic]: Verify remote track reception
      debugPrint('📥 onTrack fired: kind=${track.kind}');
      // [MANDATORY_DIAGNOSTIC]: Per User Request
      debugPrint('🎧 Audio track id=${track.id}, enabled=${track.enabled}');

      if (track.kind == 'audio') {
        debugPrint('🔊 Remote audio track received & enabled=${track.enabled}');
        if (GetPlatform.isWindows) {
          debugPrint('🪟 Windows: [AUDIO_ISOLATION] Remote track verified.');
        }
      }

      // [Stage R25]: Robust Stream Handling
      // If streams is empty, we MUST create a fallback stream to ensure the renderer gets the track.
      webrtc.MediaStream stream;
      if (event.streams.isNotEmpty) {
        stream = event.streams[0];
      } else {
        debugPrint(
            '⚠️ onTrack: Empty streams for ${track.kind}. Creating fallback.');
        try {
          stream = await webrtc
              .createLocalMediaStream('remote_fallback_${track.id}');
          final videoBefore = stream.getVideoTracks().length;
          final audioBefore = stream.getAudioTracks().length;
          CallDiagLogger.log(
              '[CALL_DIAG] REMOTE_STREAM_TRACK_ADD_START: peerId=$remoteUserId, streamId=${stream.id}, streamObjectIdentity=${identityHashCode(stream)}, trackId=${track.id}, trackKind=${track.kind}, videoTrackCountBefore=$videoBefore, audioTrackCountBefore=$audioBefore');
          // [SAFETY]: Verify track is still valid and wrap in try-catch to prevent native crash
          if (track.kind != null) {
            await stream.addTrack(track);
          }
          CallDiagLogger.log(
              '[CALL_DIAG] REMOTE_STREAM_TRACK_ADD_DONE: peerId=$remoteUserId, streamId=${stream.id}, streamObjectIdentity=${identityHashCode(stream)}, trackId=${track.id}, trackKind=${track.kind}, videoTrackCountAfter=${stream.getVideoTracks().length}, audioTrackCountAfter=${stream.getAudioTracks().length}');
        } catch (e) {
          CallDiagLogger.log(
              '[CALL_DIAG] REMOTE_STREAM_TRACK_ADD_FAILED: peerId=$remoteUserId, trackId=${track.id}, trackKind=${track.kind}, errorType=${e.runtimeType}');
          debugPrint('⚠️ onTrack: Fallback addTrack failed: $e');
          return; // Abort this track processing
        }
      }

      // [ANDROID_ROUTING]: Ensure all tracks in stream are enabled
      stream.getAudioTracks().forEach((t) {
        t.enabled = true;
        debugPrint('🎧 Stream Track Force-Enabled: ${t.id}');
      });

      debugPrint('🎧 onTrack: ${track.kind} (Explicitly ENABLED)');

      // [NATIVE_AUDIO_HARDENING]: Professional PCM Sink Handover - DISABLED
      // Default WebRTC Audio Output used instead.
      final selectedVideoIds = stream.getVideoTracks().map((t) => t.id).join(',');
      final selectedAudioIds = stream.getAudioTracks().map((t) => t.id).join(',');
      CallDiagLogger.log(
          '[CALL_DIAG] REMOTE_STREAM_OBJECT_SELECTED: peerId=$remoteUserId, streamId=${stream.id}, streamObjectIdentity=${identityHashCode(stream)}, videoTrackCount=${stream.getVideoTracks().length}, audioTrackCount=${stream.getAudioTracks().length}, videoTrackIds=$selectedVideoIds, audioTrackIds=$selectedAudioIds');
      onStreamAdded(stream);
    };

    pc.onConnectionState = (state) {
      debugPrint('⚡ WebRTC: Peer $remoteUserId state: $state');
      if (state ==
          webrtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // Transitional disconnected state
      } else if (state ==
          webrtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // [STABILITY_FIX]: Do NOT remove peer immediately.
        // Let CommunicationController handle recovery or cleanup.
        debugPrint(
            '⚠️ WebRTC: Peer $remoteUserId FAILED. Waiting for recovery logic...');
      }
    };

    _attachPeerLifecycleHooks(
      remoteUserId,
      peer,
      onSignalingStateChanged: onSignalingStateChanged,
    );

    pc.onIceConnectionState = (state) {
      debugPrint('🧊 WebRTC: Peer $remoteUserId ICE state: $state');
      _handleIceStateChange(remoteUserId, state);
      onIceStateChanged?.call(state);
    };

    peer.onIceCandidate = (candidate) {
      // [PHASE 03.26A]: Do NOT start the 8s ICE connectivity watchdog on local candidate
      // generation (which fires during outgoing ringing before Answer is applied).
      // Watchdog is armed explicitly after SDP negotiation milestones are applied.

      // [R31][ICE_FORENSICS] Candidate Type Detection
      if (candidate != null) {
        final cStr = candidate.candidate ?? '';
        String type = 'unknown';
        if (cStr.contains(' typ host ')) {
          type = 'host';
        } else if (cStr.contains(' typ srflx ')) {
          type = 'srflx';
        } else if (cStr.contains(' typ relay ')) {
          type = 'relay';
        }

        debugPrint(
            '🧊 [ICE_FORENSICS] Local Candidate ($remoteUserId): type=$type, mid=${candidate.sdpMid}, index=${candidate.sdpMLineIndex}');
        onIceCandidate(candidate);
      }
    };

    _peers[remoteUserId] = peer;
    peer.isInitializing = false;
    return peer;
  }

  /// [Stage R25]: Create Restart Offer (ICE Restart)
  /// Forces a new ICE gathering process for the peer.
  Future<webrtc.RTCSessionDescription> createRestartOffer(String userId) async {
    final peer = _peers[userId];
    if (peer == null) throw Exception('Peer $userId not found');

    final Map<String, dynamic> constraints = Map.from(_constraints);
    constraints['optional'] ??= [];
    constraints['mandatory'] ??= {};
    constraints['mandatory']['IceRestart'] = true;

    final offer = await peer.createOffer(constraints);
    await peer.setLocalDescription(offer);
    return offer;
  }

  SovereignPeer? getSovereign(String userId) => _peers[userId];

  webrtc.RTCPeerConnection? getPeer(String userId) => _peers[userId]?.pc;

  /// [Carrier-Grade]: Access to the persistent container for watchdogs and drift monitoring
  SovereignPeer? getSovereignPeer(String userId) => _peers[userId];

  /// [PHASE 03.26A / 03.26A.4]: Generation-, call-, and negotiation-scoped ICE
  /// connectivity watchdog (8s).
  /// Armed only after SDP negotiation milestones (Answer applied / Answer published).
  void startIceConnectivityWatchdog(
    String userId, {
    required String callId,
    required int peerGeneration,
    required String reason,
    String? negotiationId,
    String? Function()? getCurrentNegotiationId,
  }) {
    if (callId.isEmpty || peerGeneration <= 0) return;
    final peer = _peers[userId];
    if (peer == null || peer.isDisposed || peer.peerGeneration != peerGeneration) {
      return;
    }
    if (negotiationId != null &&
        negotiationId.isNotEmpty &&
        getCurrentNegotiationId != null &&
        getCurrentNegotiationId() != negotiationId) {
      CallDiagLogger.log(
          '[CALL_DIAG] ICE_WATCHDOG_ARM_IGNORED_STALE_NEGOTIATION: callId=$callId, peer=$userId, gen=$peerGeneration, expectedCid=$negotiationId, currentCid=${getCurrentNegotiationId() ?? 'none'}');
      return;
    }
    final state = peer.iceConnectionState;
    if (state == webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
        state == webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted) {
      return;
    }

    final existing = _iceWatchdogs[userId];
    if (existing != null) {
      if (existing.callId == callId &&
          existing.peerGeneration == peerGeneration &&
          existing.negotiationId == negotiationId &&
          existing.timer.isActive) {
        return; // Avoid duplicate timer for identical lifecycle & negotiation
      }
      existing.timer.cancel();
      _iceWatchdogs.remove(userId);
    }

    final cidLabel =
        (negotiationId != null && negotiationId.isNotEmpty) ? negotiationId : 'none';
    debugPrint(
        '🛡️ [ICE_WATCHDOG] Started for $userId (callId=$callId, gen=$peerGeneration, cid=$cidLabel, Reason: $reason)');
    CallDiagLogger.log(
        '[CALL_DIAG] ICE_WATCHDOG_ARMED: callId=$callId, peer=$userId, gen=$peerGeneration, cid=$cidLabel, reason=$reason, timeout=${_iceWatchdogTimeout.inSeconds}s');

    final timer = Timer(_iceWatchdogTimeout, () {
      final entry = _iceWatchdogs[userId];
      if (entry == null ||
          entry.callId != callId ||
          entry.peerGeneration != peerGeneration ||
          entry.negotiationId != negotiationId) {
        return;
      }
      _iceWatchdogs.remove(userId);

      final livePeer = _peers[userId];
      if (livePeer == null ||
          livePeer.isDisposed ||
          livePeer.peerGeneration != peerGeneration) {
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_WATCHDOG_IGNORED_STALE: callId=$callId, peer=$userId, expectedGen=$peerGeneration, currentGen=${livePeer?.peerGeneration ?? -1}');
        return;
      }
      if (negotiationId != null &&
          negotiationId.isNotEmpty &&
          getCurrentNegotiationId != null &&
          getCurrentNegotiationId() != negotiationId) {
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_WATCHDOG_IGNORED_STALE_NEGOTIATION: callId=$callId, peer=$userId, gen=$peerGeneration, expectedCid=$negotiationId, currentCid=${getCurrentNegotiationId() ?? 'none'}');
        return;
      }

      final rawState = livePeer.iceConnectionState;
      final String stateStr =
          rawState != null ? rawState.toString().split('.').last : 'null';

      if (rawState !=
              webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected &&
          rawState !=
              webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        debugPrint(
            '🚨 [ICE_WATCHDOG] EXPIRED for $userId! State: $stateStr. Triggering failure callback.');
        CallDiagLogger.log(
            '[CALL_DIAG] ICE_WATCHDOG_EXPIRED: callId=$callId, peer=$userId, gen=$peerGeneration, cid=$cidLabel, state=$stateStr');
        onIceFailure?.call(userId, stateStr);
      }
    });

    _iceWatchdogs[userId] = _IceWatchdogEntry(
      callId: callId,
      peerGeneration: peerGeneration,
      negotiationId: negotiationId,
      timer: timer,
    );
  }

  void stopIceWatchdog(String userId) => _stopIceWatchdog(userId);

  void _stopIceWatchdog(String userId) {
    final entry = _iceWatchdogs.remove(userId);
    if (entry != null) {
      debugPrint('🛡️ [ICE_WATCHDOG] Stopped for $userId (Connection Healthy)');
      entry.timer.cancel();
    }
  }

  void cancelAllIceWatchdogs() {
    for (final entry in _iceWatchdogs.values) {
      entry.timer.cancel();
    }
    _iceWatchdogs.clear();
  }

  void _handleIceStateChange(
      String userId, webrtc.RTCIceConnectionState state) {
    final peer = _peers[userId];
    debugPrint('🧊 Sovereign Stability: Peer $userId ICE state -> $state');
    if (state == webrtc.RTCIceConnectionState.RTCIceConnectionStateConnected ||
        state == webrtc.RTCIceConnectionState.RTCIceConnectionStateCompleted) {
      if (peer != null) {
        peer.iceConnectedAt ??= DateTime.now();
        debugPrint(
            '🧊 Sovereign Stability: Peer $userId ICE Connected at ${peer.iceConnectedAt}');
      }
      _stopIceWatchdog(userId);
    } else if (state ==
        webrtc.RTCIceConnectionState.RTCIceConnectionStateFailed) {
      _stopIceWatchdog(userId);
      onIceFailure?.call(userId, 'failed');
    }
  }

  /// [Stage R9]: Stats helper for audio levels (VU Meter)
  Future<double> getAudioLevel(String userId) async {
    final peer = _peers[userId];
    if (peer == null) return 0.0;

    try {
      final reports = await peer.getStats();
      for (var report in reports) {
        // Look for inbound-rtp or receiver stats that contain audioLevel
        if (report.type == 'inbound-rtp' || report.type == 'media-source') {
          final level = report.values['audioLevel'];
          if (level != null) {
            return (double.tryParse(level.toString()) ?? 0.0);
          }
        }
      }
    } catch (e) {
      debugPrint('Error getting stats for $userId: $e');
    }
    return 0.0;
  }

  /// [Stage R28.2]: Get detailed RTP stats for diagnostics
  Future<List<webrtc.StatsReport>> getDetailedStats(String userId) async {
    final peer = _peers[userId];
    if (peer == null) return [];
    try {
      return await peer.getStats();
    } catch (e) {
      debugPrint('Error getting detailed stats for $userId: $e');
      return [];
    }
  }

  /// [Stage R28]: Get total bytes received for a peer
  Future<int> getBytesReceived(String userId) async {
    final peer = _peers[userId];
    if (peer == null) return 0;

    try {
      final reports = await peer.getStats();
      int totalBytes = 0;
      for (var report in reports) {
        if (report.type == 'inbound-rtp') {
          final bytes =
              int.tryParse(report.values['bytesReceived']?.toString() ?? '0') ??
                  0;
          totalBytes += bytes;
        }
      }
      return totalBytes;
    } catch (e) {
      debugPrint('Error getting bytesReceived for $userId: $e');
      return 0;
    }
  }

  /// [ADVISORY_SYSTEM]: Get current level of local audio track via OutboundRtp statistics
  Future<double> getLocalAudioLevel() async {
    if (localStream == null) return 0.0;
    final audioTrack = localStream!.getAudioTracks().firstOrNull;
    if (audioTrack == null) return 0.0;

    // [PRODUCTION_HARDENING]: Switch to RTCOutboundRtpStreamStats for accuracy.
    for (var pc in _peers.values.toList()) {
      try {
        final reports = await pc.getStats();
        for (var report in reports) {
          if (report.type == 'outbound-rtp' &&
              report.values['kind'] == 'audio') {
            final level = report.values['audioLevel'];
            if (level != null) {
              return (double.tryParse(level.toString()) ?? 0.0);
            }
          }
        }
      } catch (_) {}
    }
    return 0.0;
  }

  /// [Area 2]: AEC Diagnostic statistics for Windows
  /// Returns a map with 'ERL' (Echo Return Loss) and 'ERLE' (Echo Return Loss Enhancement) if available.
  Future<Map<String, double>> getAECStats() async {
    final Map<String, double> aecStats = {'ERL': 0.0, 'ERLE': 0.0};

    for (var peer in _peers.values) {
      if (peer.isDisposed) continue;
      try {
        final reports = await peer.pc.getStats();
        for (var report in reports) {
          // stats property names vary by libwebrtc version
          // media-source stats usually contain the most accurate AEC info
          if (report.type == 'media-source' &&
              report.values['kind'] == 'audio') {
            final erl = report.values['echoReturnLoss'];
            final erle = report.values['echoReturnLossEnhancement'];
            if (erl != null) {
              aecStats['ERL'] = double.tryParse(erl.toString()) ?? 0.0;
            }
            if (erle != null) {
              aecStats['ERLE'] = double.tryParse(erle.toString()) ?? 0.0;
            }
            if (aecStats['ERL']! > 0) return aecStats;
          }
        }
      } catch (e) {
        debugPrint('⚠️ [AEC_DIAG] Peer stats failed: $e');
      }
    }
    return aecStats;
  }

  /// [Area 3]: Audit ICE statistics for Relay Enforcement
  Future<Map<String, dynamic>> getIceStats(String userId) async {
    final peer = _peers[userId];
    if (peer == null) return {'available': false};

    try {
      final reports = await peer.pc.getStats();
      for (var report in reports) {
        if (report.type == 'candidate-pair' &&
            (report.values['selected'] == true ||
                report.values['state'] == 'succeeded')) {
          final localId = report.values['localCandidateId'];
          final remoteId = report.values['remoteCandidateId'];
          final double rtt =
              (report.values['currentRoundTripTime'] ?? 0.0) as double;

          String localType = 'unknown';
          String remoteType = 'unknown';

          for (var r in reports) {
            if (r.id == localId) {
              localType = r.values['candidateType'] ?? 'unknown';
            }
            if (r.id == remoteId) {
              remoteType = r.values['candidateType'] ?? 'unknown';
            }
          }

          // [Area 2]: DTLS State Search
          String dtlsState = 'unknown';
          for (var r in reports) {
            if (r.type == 'transport') {
              dtlsState = r.values['dtlsState'] ?? 'unknown';
              break;
            }
          }

          // [Area 4]: Packet Loss Search (Inbound RTP)
          int packetsLost = 0;
          int packetsReceived = 0;
          for (var r in reports) {
            if (r.type == 'inbound-rtp' && r.values['kind'] == 'audio') {
              packetsLost = (r.values['packetsLost'] ?? 0) as int;
              packetsReceived = (r.values['packetsReceived'] ?? 0) as int;
              break;
            }
          }

          return {
            'localType': localType,
            'remoteType': remoteType,
            'isRelay': localType == 'relay' || remoteType == 'relay',
            'isHostToHost': localType == 'host' && remoteType == 'host',
            'dtlsState': dtlsState,
            'rtt': rtt,
            'packetsLost': packetsLost,
            'packetsReceived': packetsReceived,
            'available': true,
          };
        }
      }
    } catch (e) {
      debugPrint('⚠️ [ICE_AUDIT] Failed for $userId: $e');
    }
    return {'available': false};
  }

  /// [ADVISORY_SYSTEM]: Enumerate all audio input devices
  Future<List<webrtc.MediaDeviceInfo>> getAudioDevices() async {
    try {
      final devices = await webrtc.navigator.mediaDevices.enumerateDevices();
      return devices.where((d) => d.kind == 'audioinput').toList();
    } catch (e) {
      debugPrint('⚠️ WebRTC: Failed to enumerate devices: $e');
      return [];
    }
  }

  Future<void> removePeer(String userId) async {
    final pc = _peers[userId];
    if (pc != null) {
      _stopIceWatchdog(userId);
      await pc.dispose();
      _peers.remove(userId);
    }
    _pendingCandidates.remove(userId);
    _iceWatchdogs.remove(userId);
    debugPrint('🗑️ WebRTC: Peer $userId removed');
  }

  /// [Stage R2]: Initialize Local Media (Camera/Mic)
  Future<webrtc.MediaStream> initLocalMedia(
      {bool isAudio = true, bool isVideo = false}) async {
    // [HARDENING]: Explicitly stop existing tracks of the same kind before requesting new ones.
    // This is critical on Windows to prevent "Device in use" circular locks.
    if (localStream != null) {
      if (isAudio) {
        for (var t in localStream!.getAudioTracks()) {
          debugPrint('🛑 Stopping existing local audio track: ${t.id}');
          await t.stop();
        }
      }
      if (isVideo) {
        for (var t in localStream!.getVideoTracks()) {
          debugPrint('🛑 Stopping existing local video track: ${t.id}');
          await t.stop();
        }
      }
    }

    // [ARCHITECTURAL_DECISION]: Windows Audio Hardening
    // On Windows, some ADM implementations create a loopback if AGC or specific
    // processing is enabled, as it tries to monitor the output for cancellation reference.
    // We strictly disable these on Windows to force a "clean" capture path.
    final Map<String, dynamic> audioConstraints = GetPlatform.isWindows
        ? {
            'mandatory': {
              // [WINDOWS_AEC_HARDENING]: Enforcing AEC3 and pure capture
              'echoCancellation': true,
              'googEchoCancellation': true,
              'googEchoCancellation2': true,
              'googDAEchoCancellation': true,
              'googNoiseSuppression': true,
              'googNoiseSuppression2': true,
              'googHighpassFilter': true,
              'googTypingNoiseDetection': true,
              'googAutoGainControl':
                  false, // [CRITICAL]: AGC often interferes with AEC3 reference
              'sampleRate': 48000,
              'channelCount': 1,
              'voiceActivityDetection': false,
            },
            'optional': [],
          }
        : {
            // Android/iOS Defaults
            'mandatory': {
              'googEchoCancellation': true,
              'googEchoCancellation2': true,
              'googNoiseSuppression': true, // Keep enabled for now on Android
              'googNoiseSuppression2': true,
              'googAutoGainControl': true,
              'googHighpassFilter': true,
              'googTypingNoiseDetection': true,
              // [Stage R28.2]: Forensic Mode - Disable Silence Suppression
              'voiceActivityDetection': false,
            },
            'optional': [
              {'echoCancellation': true},
              {'googNoiseSuppression': true},
            ],
          };

    final Map<String, dynamic> mediaConstraints = {
      'audio': isAudio ? audioConstraints : false,
      'video': isVideo
          ? {
              'mandatory': {
                'minWidth': '640',
                'minHeight': '480',
                'minFrameRate': '30',
              },
              'facingMode': 'user',
              'optional': [],
            }
          : false,
    };

    try {
      debugPrint(
          '🎙️ WebRTC: Requesting UserMedia with constraints: $mediaConstraints');
      final stream =
          await webrtc.navigator.mediaDevices.getUserMedia(mediaConstraints);
      debugPrint('✅ WebRTC: UserMedia Granted (Stream ID: ${stream.id})');

      // [Stage R25]: Intelligent Stream Merging
      // If we already have a stream and we only requested one type, merge the tracks.
      if (localStream != null) {
        if (isAudio && !isVideo) {
          // Replace audio tracks
          final oldTracks = localStream!.getAudioTracks().toList();
          for (var t in oldTracks) {
            try {
              await localStream!.removeTrack(t);
            } catch (e) {
              debugPrint('⚠️ WebRTC: Failed to remove audio track: $e');
            }
          }
          for (var t in stream.getAudioTracks()) {
            await localStream!.addTrack(t);
          }
        } else if (isVideo && !isAudio) {
          // Replace video tracks
          final oldTracks = localStream!.getVideoTracks().toList();
          for (var t in oldTracks) {
            try {
              await localStream!.removeTrack(t);
            } catch (e) {
              debugPrint('⚠️ WebRTC: Failed to remove video track: $e');
            }
          }
          for (var t in stream.getVideoTracks()) {
            await localStream!.addTrack(t);
          }
        } else {
          // Full replacement
          localStream = stream;
        }
      } else {
        localStream = stream;
      }

      // [Step 2 Diagnostic]: Confirm Tracks are enabled
      localStream!.getAudioTracks().forEach((track) {
        track.enabled = true;
        debugPrint(
            '[AUDIO] Local track active: ${track.id} (Ready: ${track.enabled})');
      });

      localStream!.getVideoTracks().forEach((track) {
        track.enabled = true;
        debugPrint(
            '[VIDEO] Local track active: ${track.id} (Ready: ${track.enabled})');
      });

      return localStream!;
    } catch (e) {
      debugPrint('❌ Media Error (getUserMedia): $e');
      debugPrint('❌ Constraints that failed: $mediaConstraints');
      rethrow;
    }
  }

  /// [Stage R10]: Add local tracks to all existing peers (Transceiver Upgrade)
  Future<void> addLocalTracksToPeers() async {
    if (localStream == null) return;
    // [Stage R25]: Snapshot iteration for async track attachment
    for (var entry in _peers.entries.toList()) {
      final pc = entry.value;
      final transceivers = await pc.getTransceivers();
      final tracks = localStream!.getTracks();

      for (var track in tracks) {
        // [Stage R10.1]: Improved track reuse check
        // Check if track is already being sent by any transceiver
        final alreadySent = transceivers.any((t) =>
            t.sender.track?.id == track.id ||
            t.sender.track?.label == track.label);

        if (!alreadySent) {
          debugPrint(
              '🚀 WebRTC: Upgrading peer ${entry.key} with ${track.kind} transceiver');
          await pc.addTransceiver(
            track: track,
            init: webrtc.RTCRtpTransceiverInit(
              direction: webrtc.TransceiverDirection.SendRecv,
              streams: [localStream!],
            ),
          );
          // [WINDOWS_ROBUSTNESS]: Explicitly add track as well to trigger older driver hooks
          // Only apply on Windows to avoid IllegalStateException on Android/Web where transeivers are sufficient.
          if (GetPlatform.isWindows) {
            try {
              await pc.addTrack(track, localStream!);
            } catch (e) {
              // Might already be added via transceiver init, ignoring
              debugPrint('ℹ️ addTrack fallback info: $e');
            }
          }
          debugPrint(
              '[${track.kind?.toUpperCase()}] Track added to sender (Transceiver: sendrecv)');
        } else {
          debugPrint(
              'ℹ️ WebRTC: Track ${track.id} (${track.kind}) already present in peer ${entry.key}, skipping.');
        }
      }
    }
  }

  /// [REPAIR P5 / CAPTURE_03 / R9]: Attach the current local video track to every peer.
  ///
  /// Inspects both `pc.getTransceivers()` (identifying video transceivers via
  /// `sender.track?.kind == 'video'` or `receiver.track?.kind == 'video'`) and
  /// `pc.getSenders()` so an existing video transceiver with `sender.track == null`
  /// is reused via `replaceTrack()` instead of creating a duplicate transceiver.
  /// Returns the set of peer user IDs whose media structure or direction changed
  /// and therefore require SDP renegotiation.
  Future<Set<String>> upgradeVideoForPeers() async {
    final activePeers = <String, webrtc.RTCPeerConnection>{};
    for (var entry in _peers.entries.toList()) {
      final peer = entry.value;
      if (!peer.isDisposed) {
        activePeers[entry.key] = peer.pc;
      }
    }
    return upgradeVideoForPeerConnections(activePeers, localStream);
  }

  /// Testable per-peer video attachment helper used by [upgradeVideoForPeers].
  Future<Set<String>> upgradeVideoForPeerConnections(
    Map<String, webrtc.RTCPeerConnection> peerConnections,
    webrtc.MediaStream? stream,
  ) async {
    final peersNeedingRenegotiation = <String>{};
    final videoTrack = stream?.getVideoTracks().firstOrNull;
    if (videoTrack == null || stream == null) {
      debugPrint('⚠️ [P5] upgradeVideoForPeers: no local video track.');
      return peersNeedingRenegotiation;
    }
    for (final entry in peerConnections.entries) {
      final peerId = entry.key;
      final pc = entry.value;
      try {
        final transceivers = await pc.getTransceivers();
        final videoTransceivers = transceivers.where((t) {
          return t.sender.track?.kind == 'video' ||
              t.receiver.track?.kind == 'video';
        }).toList();

        if (videoTransceivers.length > 1) {
          CallDiagLogger.log(
              '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=duplicate_transceivers_detected, count=${videoTransceivers.length}');
        }

        if (videoTransceivers.isNotEmpty) {
          var selected = videoTransceivers.first;
          for (final t in videoTransceivers) {
            if (t.sender.track?.id == videoTrack.id) {
              selected = t;
              break;
            }
            if (t.sender.track != null && selected.sender.track == null) {
              selected = t;
            }
          }
          final sender = selected.sender;
          final hadNullTrack = sender.track == null;
          if (sender.track?.id == videoTrack.id) {
            CallDiagLogger.log(
                '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=reused');
          } else {
            await sender.replaceTrack(videoTrack);
            CallDiagLogger.log(
                '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=${hadNullTrack ? 'reused_null_sender_track' : 'replaced'}');
          }
          final currentDir = await selected.getCurrentDirection();
          if (currentDir == webrtc.TransceiverDirection.RecvOnly ||
              currentDir == webrtc.TransceiverDirection.Inactive) {
            await selected.setDirection(webrtc.TransceiverDirection.SendRecv);
            peersNeedingRenegotiation.add(peerId);
            CallDiagLogger.log(
                '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=direction_updated_to_sendrecv');
          }
          continue;
        }

        final senders = await pc.getSenders();
        webrtc.RTCRtpSender? videoSender;
        for (final s in senders) {
          if (s.track?.kind == 'video') {
            videoSender = s;
            break;
          }
        }
        if (videoSender != null) {
          if (videoSender.track?.id == videoTrack.id) {
            CallDiagLogger.log(
                '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=reused');
          } else {
            await videoSender.replaceTrack(videoTrack);
            CallDiagLogger.log(
                '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=replaced');
          }
        } else {
          await pc.addTransceiver(
            track: videoTrack,
            init: webrtc.RTCRtpTransceiverInit(
              direction: webrtc.TransceiverDirection.SendRecv,
              streams: [stream],
            ),
          );
          peersNeedingRenegotiation.add(peerId);
          CallDiagLogger.log(
              '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=added_transceiver');
        }
      } catch (e) {
        CallDiagLogger.log(
            '[CALL_DIAG] VIDEO_SENDER_ATTACHMENT: peer=$peerId, trackId=${videoTrack.id}, action=error, error=$e');
        debugPrint('⚠️ [P5] upgradeVideoForPeers error ($peerId): $e');
      }
    }
    return peersNeedingRenegotiation;
  }

  bool _isAudioMuted =
      false; // [PHASE 03.19B]: Authoritative local mic mute state
  bool get isAudioMuted => _isAudioMuted;

  void toggleAudio(bool isMuted, {String? callId}) {
    _isAudioMuted = isMuted;
    final cid = callId ?? 'unknown';
    CallDiagLogger.log(
        '[CALL_DIAG] MIC_MUTE_REQUESTED: callId=$cid, muted=$isMuted');
    debugPrint('🎙️ WebRTC: Toggling Audio -> Muted: $isMuted');

    var localTrackCount = 0;
    localStream?.getAudioTracks().forEach((track) {
      track.enabled = !isMuted;
      localTrackCount++;
    });

    // [PHASE 03.19B]: Synchronize all active audio RTCRtpSenders across peers
    // (critical on Windows desktop where sender track may diverge from localStream).
    // Never modifies remote tracks or video senders.
    unawaited(_syncAudioSendersMuteState(isMuted, cid, localTrackCount));
  }

  Future<void> _syncAudioSendersMuteState(
      bool isMuted, String callId, int localTrackCount) async {
    var audioSenderCount = 0;
    final senderTrackIds = <String>[];
    final senderTrackEnabledStates = <bool>[];
    var peerGen = 0;
    final localTrackEnabledStates = localStream
            ?.getAudioTracks()
            .map((t) => t.enabled)
            .toList() ??
        const <bool>[];
    try {
      for (final peer in _peers.values) {
        if (peer.isDisposed) continue;
        if (peerGen == 0) peerGen = peer.peerGeneration;
        final senders = await peer.pc.getSenders();
        for (final sender in senders) {
          final track = sender.track;
          if (track != null && track.kind == 'audio') {
            track.enabled = !isMuted;
            audioSenderCount++;
            senderTrackIds.add(track.id ?? 'unknown');
            senderTrackEnabledStates.add(track.enabled);
          }
        }
      }
      final eventName = isMuted ? 'MIC_MUTE_APPLIED' : 'MIC_UNMUTE_APPLIED';
      CallDiagLogger.log(
          '[CALL_DIAG] $eventName: callId=$callId, gen=$peerGen, muted=$isMuted, localTracks=$localTrackCount, localTrackEnabled=${localTrackEnabledStates.join(",")}, audioSenders=$audioSenderCount, senderTrackIds=${senderTrackIds.join(",")}, senderTrackEnabled=${senderTrackEnabledStates.join(",")}, ts=${DateTime.now().toIso8601String()}');
    } catch (e) {
      CallDiagLogger.log(
          '[CALL_DIAG] MIC_MUTE_APPLY_FAILED: callId=$callId, gen=$peerGen, muted=$isMuted, error=${e.runtimeType}');
    }
  }

  void toggleVideo(bool isVideoOn) {
    debugPrint('📹 WebRTC: Toggling Video -> On: $isVideoOn');
    localStream?.getVideoTracks().forEach((track) {
      track.enabled = isVideoOn;
    });
    CallDiagLogger.log(
        '[CALL_DIAG] VIDEO_TOGGLE: enabled=$isVideoOn, tracks=${localStream?.getVideoTracks().map((t) => '${t.id}:${t.enabled}').join(',') ?? 'none'}');
  }

  /// Formats a single video RTP report safely without fabricating missing fields.
  static String? formatVideoRtpReport({
    required String callId,
    required String peerId,
    required String pcId,
    required String type,
    required Map<dynamic, dynamic> values,
  }) {
    if (values['kind'] != 'video') return null;
    if (type != 'outbound-rtp' && type != 'inbound-rtp') return null;
    return '[CALL_DIAG] VIDEO_RTP_SNAPSHOT: callId=$callId, peer=$peerId, pcId=$pcId, type=$type, '
        'bytesSent=${values['bytesSent'] ?? 'na'}, bytesReceived=${values['bytesReceived'] ?? 'na'}, '
        'framesSent=${values['framesSent'] ?? 'na'}, framesReceived=${values['framesReceived'] ?? 'na'}, '
        'framesDecoded=${values['framesDecoded'] ?? 'na'}, framesDropped=${values['framesDropped'] ?? 'na'}, '
        'width=${values['frameWidth'] ?? 'na'}, height=${values['frameHeight'] ?? 'na'}';
  }

  /// Observational bounded video RTP snapshot for [peerId].
  Future<void> logVideoRtpSnapshot(String callId, String peerId) async {
    final peer = _peers[peerId];
    if (peer == null || peer.isDisposed) return;
    try {
      final stats = await peer.pc.getStats();
      final pcId = peer.pc.hashCode.toRadixString(16);
      for (final report in stats) {
        final line = formatVideoRtpReport(
          callId: callId,
          peerId: peerId,
          pcId: pcId,
          type: report.type,
          values: report.values,
        );
        if (line != null) {
          CallDiagLogger.log(line);
        }
      }
    } catch (_) {}
  }

  /// [ANDROID_ROUTING]: Explicitly toggle speakerphone and audio mode.
  Future<void> setSpeakerphoneOn(bool enabled) async {
    if (kIsWeb || !GetPlatform.isAndroid && !GetPlatform.isIOS) return;
    try {
      await webrtc.Helper.setSpeakerphoneOn(enabled);
      debugPrint('🔊 WebRTC: Speakerphone set to $enabled');
    } catch (e) {
      debugPrint('⚠️ WebRTC Speaker Error: $e');
    }
  }

  /// [ANDROID_ROUTING]: Force communication mode to avoid earpiece-only output.
  Future<void> setToCommunicationMode() async {
    if (kIsWeb || !GetPlatform.isAndroid) return;
    try {
      // [STEP 1 & 2]: Hardened Native Isolation
      // This blacklists internal WebRTC audio output and sets MODE_IN_COMMUNICATION
      await const MethodChannel('com.example.talkmate_ai/native_audio')
          .invokeMethod('prepareAudioIsolation');

      // [PRACTICAL_FIX]: Use user-suggested routing sequence for Android
      await webrtc.Helper.setSpeakerphoneOn(true);

      // [AUDIO_HARDENING]: Definitive Android Audio Configuration
      await webrtc.Helper.setAndroidAudioConfiguration(
        webrtc.AndroidAudioConfiguration(
          androidAudioMode: webrtc.AndroidAudioMode.inCommunication,
          androidAudioFocusMode: webrtc.AndroidAudioFocusMode.gain,
          manageAudioFocus: true,
        ),
      );

      // Default to speaker for TalkMate AI's room-based/messenger experience
      await webrtc.Helper.selectAudioOutput('speaker');

      debugPrint(
          '🔊 [ANDROID_HARDENING]: Audio routed to SPEAKER with Communication Mode');
    } catch (e) {
      debugPrint('⚠️ WebRTC Mode Error: $e');
    }
  }

  Future<void> switchCamera() async {
    if (localStream != null) {
      final videoTrack = localStream!.getVideoTracks().firstOrNull;
      if (videoTrack != null) {
        await webrtc.Helper.switchCamera(videoTrack);
      }
    }
  }

  /// [Stage R5.5]: Real Volume Control
  Future<void> applyVolumeToReceiver(String trackId, double volume) async {
    // [Stage R25]: Snapshot iteration for async volume application
    for (var pc in _peers.values.toList()) {
      try {
        final receivers = await pc.getReceivers();
        for (var receiver in receivers) {
          if (receiver.track?.id == trackId) {
            // Placeholder: Most flutter_webrtc platforms don't have setVolume on receiver yet.
            // On desktop/mobile, this usually requires native audio session control.
            debugPrint('🔊 [WebRTC] Set Volume for $trackId to $volume');
            return;
          }
        }
      } catch (e) {
        debugPrint('Volume setup error: $e');
      }
    }
  }

  /// [PHASE 03.18]: Handle incoming ICE candidate securely.
  /// Buffers when PC is null or RemoteDescription is not yet set, deduplicates
  /// only after confirmed native application, and emits CALL_DIAG lifecycle events.
  /// [PHASE 03.28]: Per-peer generation-scoped candidate counters for
  /// structured ICE diagnostics.
  final Map<String, ({int gen, int localGen, int remoteRecv, int remoteApplied, int remoteDeferred, int remoteFailed})>
      _peerCandidateCounters = {};

  void recordLocalCandidateGenerated(String remoteUserId) {
    final peer = _peers[remoteUserId];
    final gen = peer?.peerGeneration ?? 0;
    final prev = _peerCandidateCounters[remoteUserId];
    if (prev == null || prev.gen != gen) {
      _peerCandidateCounters[remoteUserId] = (
        gen: gen,
        localGen: 1,
        remoteRecv: 0,
        remoteApplied: 0,
        remoteDeferred: 0,
        remoteFailed: 0,
      );
    } else {
      _peerCandidateCounters[remoteUserId] = (
        gen: gen,
        localGen: prev.localGen + 1,
        remoteRecv: prev.remoteRecv,
        remoteApplied: prev.remoteApplied,
        remoteDeferred: prev.remoteDeferred,
        remoteFailed: prev.remoteFailed,
      );
    }
  }

  void _recordRemoteCandidateMetric(
    String remoteUserId,
    int gen, {
    bool received = false,
    bool applied = false,
    bool deferred = false,
    bool failed = false,
  }) {
    final prev = _peerCandidateCounters[remoteUserId];
    final base = (prev == null || (gen > 0 && prev.gen != gen && prev.gen != 0))
        ? (
            gen: gen,
            localGen: 0,
            remoteRecv: 0,
            remoteApplied: 0,
            remoteDeferred: 0,
            remoteFailed: 0,
          )
        : prev;
    _peerCandidateCounters[remoteUserId] = (
      gen: gen > 0 ? gen : base.gen,
      localGen: base.localGen,
      remoteRecv: base.remoteRecv + (received ? 1 : 0),
      remoteApplied: base.remoteApplied + (applied ? 1 : 0),
      remoteDeferred: base.remoteDeferred + (deferred ? 1 : 0),
      remoteFailed: base.remoteFailed + (failed ? 1 : 0),
    );
  }

  /// [PHASE 03.29]: Optional diagnostic log sink override for deterministic
  /// unit tests (defaults to [CallDiagLogger.log]).
  @visibleForTesting
  void Function(String line)? diagLogOverride;

  void _emitDiag(String line) {
    (diagLogOverride ?? CallDiagLogger.log)(line);
  }

  /// [PHASE 03.29]: Wires generation-safe signaling-state unlock and truthful
  /// native candidate-drain reporting onto a [SovereignPeer].
  void _attachPeerLifecycleHooks(
    String remoteUserId,
    SovereignPeer peer, {
    Function(webrtc.RTCSignalingState)? onSignalingStateChanged,
  }) {
    peer.diagLog = _emitDiag;
    peer.isCurrentGenerationGuard = () =>
        identical(_peers[remoteUserId], peer) && !peer.isDisposed;
    peer.onCandidateNativeOutcome = _handleQueuedPeerCandidateOutcome;

    peer.pc.onSignalingState = (state) {
      debugPrint('🚦 WebRTC: Peer $remoteUserId Signaling state: $state');
      CallDiagLogger.log(
          '[CALL_DIAG] SIGNALING_STATE_CHANGED: peer=$remoteUserId, pcId=${peer.pc.hashCode.toRadixString(16)}, state=${state.name}');
      if (!identical(_peers[remoteUserId], peer) || peer.isDisposed) {
        return;
      }
      peer.notifySignalingStateChanged(state);
      onSignalingStateChanged?.call(state);
      if (state == webrtc.RTCSignalingState.RTCSignalingStateStable) {
        unawaited(drainCandidates(remoteUserId));
      }
    };
  }

  /// [PHASE 03.29]: Test-only hook to register a [SovereignPeer] backed by a
  /// fake `RTCPeerConnection` with full production lifecycle wiring.
  @visibleForTesting
  void registerPeerForTesting(
    String remoteUserId,
    SovereignPeer peer, {
    Function(webrtc.RTCSignalingState)? onSignalingStateChanged,
  }) {
    _peers[remoteUserId] = peer;
    _attachPeerLifecycleHooks(
      remoteUserId,
      peer,
      onSignalingStateChanged: onSignalingStateChanged,
    );
  }

  /// [PHASE 03.29]: Test-only cleanup of peer maps and candidate state.
  @visibleForTesting
  void resetPeerStateForTesting(String remoteUserId) {
    _peers.remove(remoteUserId);
    _pendingCandidates.remove(remoteUserId);
    _seenCandidateKeys.remove(remoteUserId);
    _peerCandidateCounters.remove(remoteUserId);
  }

  void _handleQueuedPeerCandidateOutcome(
    SovereignPeer peer,
    webrtc.RTCIceCandidate candidate,
    IceCandidateDeliveryStatus status, {
    String? callId,
    String transport = 'unknown',
    Object? error,
  }) {
    if (!identical(_peers[peer.userId], peer) || peer.isDisposed) {
      return;
    }
    final raw = candidate.candidate ?? '';
    final fp = '${candidate.sdpMid}_${candidate.sdpMLineIndex}_${raw.hashCode}';
    final meta = _safeCandidateMeta(candidate);
    final candKey = '${peer.peerGeneration}_$fp';
    final appliedSet = _seenCandidateKeys.putIfAbsent(peer.userId, () => {});

    if (status == IceCandidateDeliveryStatus.applied) {
      appliedSet.add(candKey);
      _recordRemoteCandidateMetric(peer.userId, peer.peerGeneration,
          applied: true);
      _emitDiag(
          '[CALL_DIAG] ICE_CANDIDATE_APPLIED: callId=${callId ?? 'unknown'}, peer=${peer.userId}, gen=${peer.peerGeneration}, fp=$fp, $meta, transport=$transport, source=peer_queue_drain');
    } else if (status == IceCandidateDeliveryStatus.failed) {
      _recordRemoteCandidateMetric(peer.userId, peer.peerGeneration,
          failed: true);
      _emitDiag(
          '[CALL_DIAG] ICE_CANDIDATE_APPLY_FAILED: callId=${callId ?? 'unknown'}, peer=${peer.userId}, gen=${peer.peerGeneration}, fp=$fp, $meta, transport=$transport, source=peer_queue_drain, reason=native_application_failed, error=${error.runtimeType}');
    }
  }

  PeerIceCandidateCounters getPeerIceCandidateCounters(String remoteUserId) {
    final peer = _peers[remoteUserId];
    final currentGen = peer?.peerGeneration ?? 0;
    final peerQueued = (peer != null && !peer.isDisposed) ? peer.iceQueue.length : 0;
    final pendingCount =
        (_pendingCandidates[remoteUserId]?.length ?? 0) + peerQueued;
    final entry = _peerCandidateCounters[remoteUserId];
    if (entry == null ||
        (currentGen > 0 && entry.gen != 0 && entry.gen != currentGen)) {
      return PeerIceCandidateCounters(
        remoteDeferred: pendingCount,
      );
    }
    return PeerIceCandidateCounters(
      localGenerated: entry.localGen,
      remoteReceived: entry.remoteRecv,
      remoteApplied: entry.remoteApplied,
      remoteDeferred: pendingCount,
      remoteFailed: entry.remoteFailed,
    );
  }

  /// [PHASE 03.28]: Identifies expected platform exceptions thrown by
  /// `RTCPeerConnection.getRemoteDescription()` (notably Windows `flutter_webrtc`)
  /// when no remote description has been set yet.
  static bool isRemoteDescriptionNotReadyError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('not remote description') ||
        msg.contains('no remote description') ||
        msg.contains('remote description is null') ||
        msg.contains('remotedescription is null') ||
        msg.contains('null object reference');
  }

  /// [PHASE 03.28]: Safely queries `getRemoteDescription()`, distinguishing
  /// expected not-ready platform exceptions from unexpected WebRTC errors.
  static Future<
      ({
        webrtc.RTCSessionDescription? description,
        bool isNotReadyException,
        Object? unexpectedError,
      })> safeGetRemoteDescription(
    Future<webrtc.RTCSessionDescription?> Function() getter,
  ) async {
    try {
      final desc = await getter();
      final hasSdp = desc != null && (desc.sdp?.isNotEmpty ?? false);
      return (
        description: hasSdp ? desc : null,
        isNotReadyException: false,
        unexpectedError: null,
      );
    } catch (e) {
      if (isRemoteDescriptionNotReadyError(e)) {
        return (
          description: null,
          isNotReadyException: true,
          unexpectedError: null,
        );
      }
      return (
        description: null,
        isNotReadyException: false,
        unexpectedError: e,
      );
    }
  }

  /// [PHASE 03.29]: Truthful candidate delivery API returning the exact
  /// [IceCandidateDeliveryStatus] (`applied`, `queued`, `rejected`, `failed`).
  Future<IceCandidateDeliveryStatus> addIncomingCandidateWithStatus(
    String remoteUserId,
    webrtc.RTCIceCandidate candidate, {
    String? callId,
    String transport = 'unknown',
  }) async {
    final raw = candidate.candidate ?? '';
    if (raw.isEmpty) return IceCandidateDeliveryStatus.rejected;

    final fp = '${candidate.sdpMid}_${candidate.sdpMLineIndex}_${raw.hashCode}';
    final meta = _safeCandidateMeta(candidate);
    final pc = _peers[remoteUserId];

    if (pc == null || pc.isDisposed) {
      _recordRemoteCandidateMetric(remoteUserId, 0, received: true);
      final buffered = _pendingCandidates.putIfAbsent(remoteUserId, () => []);
      final alreadyBuffered = buffered.any((c) =>
          '${c.sdpMid}_${c.sdpMLineIndex}_${(c.candidate ?? '').hashCode}' ==
          fp);
      if (!alreadyBuffered) {
        buffered.add(candidate);
        _recordRemoteCandidateMetric(remoteUserId, 0, deferred: true);
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_BUFFERED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=0, fp=$fp, $meta, transport=$transport, reason=peer_connection_unavailable');
      } else {
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_DEDUPLICATED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=0, fp=$fp, transport=$transport, reason=duplicate_candidate');
      }
      return IceCandidateDeliveryStatus.queued;
    }

    final capturedGen = pc.peerGeneration;
    _recordRemoteCandidateMetric(remoteUserId, capturedGen, received: true);
    final candKey = '${capturedGen}_$fp';
    final appliedSet = _seenCandidateKeys.putIfAbsent(remoteUserId, () => {});
    if (appliedSet.contains(candKey)) {
      _emitDiag(
          '[CALL_DIAG] ICE_CANDIDATE_DEDUPLICATED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, transport=$transport, reason=duplicate_candidate');
      return IceCandidateDeliveryStatus.rejected;
    }

    final remoteDescResult =
        await safeGetRemoteDescription(() => pc.pc.getRemoteDescription());
    if (remoteDescResult.unexpectedError != null) {
      _emitDiag(
          '[CALL_DIAG] REMOTE_DESCRIPTION_READ_ERROR: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, error=${remoteDescResult.unexpectedError.runtimeType}');
    }
    final remoteDesc = remoteDescResult.description;
    final signalingState = pc.pc.signalingState;
    final bool isSafe = remoteDesc != null &&
        signalingState == webrtc.RTCSignalingState.RTCSignalingStateStable;

    if (!isSafe) {
      final buffered = _pendingCandidates.putIfAbsent(remoteUserId, () => []);
      final alreadyBuffered = buffered.any((c) =>
          '${c.sdpMid}_${c.sdpMLineIndex}_${(c.candidate ?? '').hashCode}' ==
          fp);
      if (!alreadyBuffered) {
        buffered.add(candidate);
        _recordRemoteCandidateMetric(remoteUserId, capturedGen, deferred: true);
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_BUFFERED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport, reason=remote_description_not_ready, notReadyException=${remoteDescResult.isNotReadyException}');
      }
      return IceCandidateDeliveryStatus.queued;
    }

    try {
      _emitDiag(
          '[CALL_DIAG] ICE_CANDIDATE_APPLY_STARTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport');
      final status = await pc.addCandidate(
        candidate,
        callId: callId,
        transport: transport,
      );
      if (_peers[remoteUserId]?.peerGeneration != capturedGen) {
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, reason=stale_peer_generation');
        return IceCandidateDeliveryStatus.rejected;
      }

      switch (status) {
        case IceCandidateDeliveryStatus.applied:
          appliedSet.add(candKey);
          _recordRemoteCandidateMetric(remoteUserId, capturedGen,
              applied: true);
          _emitDiag(
              '[CALL_DIAG] ICE_CANDIDATE_APPLIED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport');
          return IceCandidateDeliveryStatus.applied;
        case IceCandidateDeliveryStatus.queued:
          _recordRemoteCandidateMetric(remoteUserId, capturedGen,
              deferred: true);
          _emitDiag(
              '[CALL_DIAG] ICE_CANDIDATE_QUEUED_FOR_UNLOCK: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport, reason=peer_negotiation_locked_or_not_stable');
          return IceCandidateDeliveryStatus.queued;
        case IceCandidateDeliveryStatus.rejected:
          _emitDiag(
              '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, reason=peer_guard_rejected');
          return IceCandidateDeliveryStatus.rejected;
        case IceCandidateDeliveryStatus.failed:
          _recordRemoteCandidateMetric(remoteUserId, capturedGen, failed: true);
          _emitDiag(
              '[CALL_DIAG] ICE_CANDIDATE_APPLY_FAILED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport, reason=native_application_failed');
          return IceCandidateDeliveryStatus.failed;
      }
    } catch (e) {
      _recordRemoteCandidateMetric(remoteUserId, capturedGen, failed: true);
      _emitDiag(
          '[CALL_DIAG] ICE_CANDIDATE_APPLY_FAILED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=$transport, reason=native_application_failed, error=${e.runtimeType}');
      return IceCandidateDeliveryStatus.failed;
    }
  }

  /// Backward-compatible wrapper returning `true` ONLY when the candidate was
  /// genuinely applied to the native `RTCPeerConnection`.
  Future<bool> addIncomingCandidate(
    String remoteUserId,
    webrtc.RTCIceCandidate candidate, {
    String? callId,
    String transport = 'unknown',
  }) async {
    final status = await addIncomingCandidateWithStatus(
      remoteUserId,
      candidate,
      callId: callId,
      transport: transport,
    );
    return status == IceCandidateDeliveryStatus.applied;
  }

  // [PHASE 03.10]: Safe candidate type & protocol extractor (never logs IPs/ports/credentials)
  static String _safeCandidateMeta(webrtc.RTCIceCandidate candidate) {
    final raw = candidate.candidate ?? '';
    final typeMatch =
        RegExp(r'\btyp\s+(host|srflx|prflx|relay)\b').firstMatch(raw);
    final protoMatch =
        RegExp(r'\b(udp|tcp)\b', caseSensitive: false).firstMatch(raw);
    final type = typeMatch?.group(1) ?? 'unknown';
    final proto = protoMatch?.group(1)?.toLowerCase() ?? 'unknown';
    return 'type=$type, proto=$proto';
  }

  final Map<String, Set<String>> _seenCandidateKeys = {};
  Future<void>? _pendingAudioInit;

  /// [PHASE 03.38-BD-F]: Guarantees a valid local audio track exists and is
  /// bound to the negotiated audio transceiver (`SendRecv`) before `createAnswer()`.
  /// Reuses any existing audio track, preserves existing video tracks, and
  /// deduplicates concurrent initialization requests.
  Future<bool> ensureCalleeAudioReadyForAnswer(
    String remoteUserId, {
    String? callId,
  }) async {
    final peer = _peers[remoteUserId];
    if (peer == null || peer.isDisposed) return false;

    final hadTrackBefore = localStream?.getAudioTracks().isNotEmpty ?? false;
    final bool initRequired = !hadTrackBefore;
    bool initSucceeded = hadTrackBefore;

    if (!hadTrackBefore) {
      try {
        final inFlight = _pendingAudioInit;
        if (inFlight != null) {
          await inFlight;
        } else {
          final future = initLocalMedia(isAudio: true, isVideo: false);
          _pendingAudioInit = future;
          try {
            await future;
          } finally {
            if (identical(_pendingAudioInit, future)) {
              _pendingAudioInit = null;
            }
          }
        }
        initSucceeded = localStream?.getAudioTracks().isNotEmpty ?? false;
      } catch (e) {
        _emitDiag(
            '[CALL_DIAG] CALLEE_AUDIO_INIT_FAILED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=${peer.peerGeneration}, error=${e.runtimeType}');
        return false;
      }
    }

    final hasTrackAfter = localStream?.getAudioTracks().isNotEmpty ?? false;
    if (!hasTrackAfter) {
      _emitDiag(
          '[CALL_DIAG] CALLEE_AUDIO_TRACK_MISSING: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=${peer.peerGeneration}, initRequired=$initRequired, initSucceeded=$initSucceeded');
      return false;
    }

    final bound = await ensureLocalAudioBoundForAnswer(remoteUserId);
    _emitDiag(
        '[CALL_DIAG] CALLEE_AUDIO_READY_FOR_ANSWER: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=${peer.peerGeneration}, hadTrackBefore=$hadTrackBefore, initRequired=$initRequired, bound=$bound');
    return bound;
  }

  /// [PHASE 03.16]: Ensure callee's local audio track is bound to the negotiated
  /// remote audio transceiver (Unified Plan) with SendRecv direction before createAnswer().
  /// Prevents duplicate transceivers and fixes Android callee outbound RTP sent=0.
  Future<bool> ensureLocalAudioBoundForAnswer(String remoteUserId) async {
    final peer = _peers[remoteUserId];
    if (peer == null || peer.isDisposed) return false;
    final audioTrack = localStream?.getAudioTracks().firstOrNull;
    if (audioTrack == null) {
      debugPrint(
          '⚠️ [PHASE 03.16] ensureLocalAudioBoundForAnswer: No local audio track for $remoteUserId');
      return false;
    }

    try {
      final transceivers = await peer.pc.getTransceivers();
      webrtc.RTCRtpTransceiver? matchedAudio;
      for (final t in transceivers) {
        final isAudio = t.receiver.track?.kind == 'audio' ||
            t.sender.track?.kind == 'audio';
        if (isAudio && t.mid.isNotEmpty) {
          matchedAudio = t;
          break;
        }
      }
      // Fallback to first audio transceiver if mid not yet populated
      matchedAudio ??= transceivers.where((t) {
        return t.receiver.track?.kind == 'audio' ||
            t.sender.track?.kind == 'audio';
      }).firstOrNull;

      if (matchedAudio != null) {
        audioTrack.enabled = !_isAudioMuted;
        if (matchedAudio.sender.track?.id != audioTrack.id) {
          await matchedAudio.sender.replaceTrack(audioTrack);
        }
        await matchedAudio.setDirection(webrtc.TransceiverDirection.SendRecv);
        debugPrint(
            '✅ [PHASE 03.16] CALLEE_AUDIO_SENDER_BOUND: peer=$remoteUserId, gen=${peer.peerGeneration}, trackEnabled=${audioTrack.enabled}, direction=SendRecv');
        return true;
      }

      // No audio transceiver found -> attach once via addTrack
      audioTrack.enabled = !_isAudioMuted;
      await peer.addTrack(audioTrack, localStream!);
      debugPrint(
          '✅ [PHASE 03.16] CALLEE_AUDIO_TRACK_ADDED: peer=$remoteUserId, gen=${peer.peerGeneration}, trackEnabled=${audioTrack.enabled}');
      return true;
    } catch (e) {
      debugPrint(
          '⚠️ [PHASE 03.16] ensureLocalAudioBoundForAnswer failed for $remoteUserId: $e');
      return false;
    }
  }

  /// [PHASE 03.18 / 03.28 / 03.29]: Drain buffered candidates after SetRemoteDescription
  Future<void> drainCandidates(String remoteUserId, {String? callId}) async {
    final pc = _peers[remoteUserId];
    if (pc == null || pc.isDisposed) return;

    final remoteDescResult =
        await safeGetRemoteDescription(() => pc.pc.getRemoteDescription());
    if (remoteDescResult.unexpectedError != null) {
      _emitDiag(
          '[CALL_DIAG] REMOTE_DESCRIPTION_READ_ERROR: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=${pc.peerGeneration}, stage=drain, error=${remoteDescResult.unexpectedError.runtimeType}');
    }
    if (remoteDescResult.description == null) return;

    final pending = _pendingCandidates.remove(remoteUserId);
    if (pending == null || pending.isEmpty) return;

    final capturedGen = pc.peerGeneration;
    final appliedSet = _seenCandidateKeys.putIfAbsent(remoteUserId, () => {});
    var appliedCount = 0;
    var queuedCount = 0;
    var failedCount = 0;

    _emitDiag(
        '[CALL_DIAG] ICE_CANDIDATE_BUFFER_DRAIN_STARTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, count=${pending.length}');
    for (final c in pending) {
      if (!identical(_peers[remoteUserId], pc) ||
          _peers[remoteUserId]?.peerGeneration != capturedGen) {
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, reason=stale_peer_generation');
        break;
      }
      final raw = c.candidate ?? '';
      final fp = '${c.sdpMid}_${c.sdpMLineIndex}_${raw.hashCode}';
      final candKey = '${capturedGen}_$fp';
      if (appliedSet.contains(candKey)) continue;
      final meta = _safeCandidateMeta(c);
      try {
        final status = await pc.addCandidate(
          c,
          callId: callId,
          transport: 'buffered',
        );
        if (!identical(_peers[remoteUserId], pc) ||
            _peers[remoteUserId]?.peerGeneration != capturedGen) {
          _emitDiag(
              '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, reason=stale_peer_generation');
          break;
        }
        switch (status) {
          case IceCandidateDeliveryStatus.applied:
            appliedSet.add(candKey);
            appliedCount++;
            _recordRemoteCandidateMetric(remoteUserId, capturedGen,
                applied: true);
            _emitDiag(
                '[CALL_DIAG] ICE_CANDIDATE_APPLIED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=buffered');
            break;
          case IceCandidateDeliveryStatus.queued:
            queuedCount++;
            _recordRemoteCandidateMetric(remoteUserId, capturedGen,
                deferred: true);
            _emitDiag(
                '[CALL_DIAG] ICE_CANDIDATE_QUEUED_FOR_UNLOCK: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=buffered, reason=peer_negotiation_locked_or_not_stable');
            break;
          case IceCandidateDeliveryStatus.rejected:
            _emitDiag(
                '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, reason=peer_guard_rejected');
            break;
          case IceCandidateDeliveryStatus.failed:
            failedCount++;
            _recordRemoteCandidateMetric(remoteUserId, capturedGen,
                failed: true);
            _emitDiag(
                '[CALL_DIAG] ICE_CANDIDATE_APPLY_FAILED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=buffered, reason=native_application_failed');
            break;
        }
      } catch (e) {
        failedCount++;
        _recordRemoteCandidateMetric(remoteUserId, capturedGen, failed: true);
        _emitDiag(
            '[CALL_DIAG] ICE_CANDIDATE_APPLY_FAILED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, fp=$fp, $meta, transport=buffered, reason=native_application_failed, error=${e.runtimeType}');
      }
    }
    _emitDiag(
        '[CALL_DIAG] ICE_CANDIDATE_BUFFER_DRAIN_COMPLETED: callId=${callId ?? 'unknown'}, peer=$remoteUserId, gen=$capturedGen, applied=$appliedCount, queued=$queuedCount, failed=$failedCount');
  }

  /// [Stage R25]: Clear all buffered candidates (used during ICE Restart)
  void clearCandidates(String remoteUserId) {
    _pendingCandidates.remove(remoteUserId);
    _seenCandidateKeys.remove(remoteUserId);
    debugPrint('🧊 ICE: Clearing old candidates for $remoteUserId');
  }

  /// Clean disposal of all media (Async to prevent main thread lock)
  Future<void> dispose() async {
    if (_isDisposing) {
      debugPrint('⚠️ WebRTC: Disposal already in progress, skipping.');
      return;
    }
    _isDisposing = true;

    debugPrint('🧹 WebRTC: Starting Sovereign Disposal...');

    // 1. Stop local tracks immediately to kill hardware indicator
    if (localStream != null) {
      final tracks = localStream!.getTracks();
      for (var track in tracks) {
        try {
          debugPrint('🛑 Stopping track: ${track.kind} (${track.id})');
          track.enabled = false;
          await track.stop();
        } catch (e) {
          debugPrint('⚠️ Track stop error: $e');
        }
      }
      debugPrint('[CLEANUP] All local tracks stopped');
      await localStream!.dispose();
      localStream = null;
    }

    // 2. Yield to UI thread to allow camera indicator to update on system
    await Future.delayed(const Duration(milliseconds: 100));

    // 3. Close peers sequentially with snapshot to prevent modification errors
    final peerIds = _peers.keys.toList();
    for (var userId in peerIds) {
      final pc = _peers[userId];
      if (pc != null) {
        try {
          // Remove all transceivers/senders to kill hardware binding
          final senders = await pc.getSenders();
          for (var sender in senders) {
            try {
              if (sender.track != null) {
                // 1. Stop track
                sender.track!.enabled = false;
                await sender.track!.stop();
                // 2. Remove Track (if supported by platform/pc)
                try {
                  await pc.removeTrack(sender);
                } catch (_) {}
              }
            } catch (_) {}
          }

          pc.onIceCandidate = null;
          pc.onTrack = null;
          pc.onConnectionState = null;
          pc.onIceConnectionState = null;
          pc.onSignalingState = null;

          await pc.close();
          await pc.dispose();
          debugPrint('[CLEANUP] PeerConnection closed & disposed');
        } catch (e) {
          debugPrint('⚠️ WebRTC: Error closing peer $userId: $e');
        }
      }
      // Allow main thread to breathe
      await Future.delayed(Duration.zero);
    }

    _peers.clear();
    _pendingCandidates.clear();
    cancelAllIceWatchdogs();
    // [PHASE 03.26A]: Reset ICE transport policy to 'all' so a previous call's
    // recovery policy cannot leak into a subsequent call.
    _iceConfig['iceTransportPolicy'] = 'all';
    _isDisposing = false;
    debugPrint('✅ WebRTC: All hardware resources disposed (Sovereign).');
  }
}
