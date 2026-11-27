import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// Delivery transport for an incoming ICE candidate.
enum IceCandidateTransport {
  realtime,
  databaseFallback,
}

/// Decision outcome from [IceCandidateDeliveryCoordinator.processIncomingCandidate].
enum IceCandidateIngressOutcome {
  applied,
  buffered,
  deduplicated,
  rejectedTerminated,
  rejectedStaleCallId,
  rejectedLocalEcho,
  rejectedStalePeerGeneration,
  rejectedStaleNegotiationCid,
  rejectedStaleIceRestartGeneration,
  rejectedStaleIceUfrag,
  rejectedEmpty,
}

/// Incoming ICE candidate envelope converging Realtime Broadcast and DB
/// fallback onto a single deduplicating coordinator.
class IncomingIceCandidateEnvelope {
  final String callId;
  final String peerId;
  final String candidate;
  final String? sdpMid;
  final int? sdpMLineIndex;
  final IceCandidateTransport transport;
  final int? peerGeneration;
  final String? negotiationCid;
  final int? iceRestartGeneration;
  final int? sequence;

  const IncomingIceCandidateEnvelope({
    required this.callId,
    required this.peerId,
    required this.candidate,
    required this.sdpMid,
    required this.sdpMLineIndex,
    required this.transport,
    this.peerGeneration,
    this.negotiationCid,
    this.iceRestartGeneration,
    this.sequence,
  });

  String get fingerprint =>
      IceCandidateDeliveryCoordinator.computeFingerprint(
        candidate: candidate,
        sdpMid: sdpMid,
        sdpMLineIndex: sdpMLineIndex,
      );
}

/// Active call & negotiation context inspected before applying or buffering an
/// incoming ICE candidate.
class ActiveCandidateContext {
  final String activeCallId;
  final bool isTerminated;
  final bool hasPeerConnection;
  final int activePeerGeneration;
  final String? activeNegotiationCid;
  final int activeIceRestartGeneration;
  final String? activeRemoteIceUfrag;

  const ActiveCandidateContext({
    required this.activeCallId,
    required this.isTerminated,
    required this.hasPeerConnection,
    required this.activePeerGeneration,
    this.activeNegotiationCid,
    this.activeIceRestartGeneration = 0,
    this.activeRemoteIceUfrag,
  });
}

/// Unified, deduplicating, lifecycle-aware coordinator for ICE candidate
/// persistence (DB fallback via `fn_add_call_candidate`) and ingress
/// convergence (Realtime Broadcast + DB fallback).
class IceCandidateDeliveryCoordinator {
  final void Function(String line) _diagLog;

  /// Local candidate fingerprints emitted by THIS device for the active callId.
  /// Used to filter out self-echo when reading shared `calls.candidates` JSONB.
  final Set<String> _localEchoFingerprints = <String>{};

  /// Local candidate fingerprints already persisted to DB for the active callId.
  final Set<String> _persistedLocalFingerprints = <String>{};

  /// Remote candidate fingerprints already accepted (applied or buffered) across
  /// BOTH Realtime Broadcast and DB fallback for the active callId.
  final Set<String> _acceptedRemoteFingerprints = <String>{};

  /// Active callId scope; changing callId clears all per-call caches.
  String? _scopedCallId;

  /// Highest sender-reported peerGeneration accepted per remote peerId within
  /// the active call. Prevents comparing a remote sender's local peerGeneration
  /// against this device's independent local peerGeneration counter.
  final Map<String, int> _highestSenderPeerGenerationByPeer = <String, int>{};

  /// Bounded fallback retrieval timer.
  Timer? _fallbackTimer;
  int _fallbackAttempts = 0;

  IceCandidateDeliveryCoordinator({
    void Function(String line)? diagLog,
  }) : _diagLog = diagLog ?? CallDiagLogger.log;

  static String computeFingerprint({
    required String candidate,
    required String? sdpMid,
    required int? sdpMLineIndex,
  }) {
    return '${sdpMid}_${sdpMLineIndex}_${candidate.hashCode}';
  }

  /// Extracts `ufrag <token>` from an RFC 5245/8445 ICE candidate string.
  static String? extractCandidateUfrag(String candidate) {
    final match = RegExp(r'\bufrag\s+([^\s]+)').firstMatch(candidate);
    return match?.group(1);
  }

  /// Extracts `a=ice-ufrag:<token>` from an SDP string.
  static String? extractSdpIceUfrag(String? sdp) {
    if (sdp == null || sdp.isEmpty) return null;
    final match = RegExp(r'^a=ice-ufrag:([^\r\n]+)', multiLine: true)
        .firstMatch(sdp);
    return match?.group(1)?.trim();
  }

  /// Builds the strict SEC-01-compliant JSON payload accepted by
  /// `public.fn_add_call_candidate(p_call_id, p_candidate)`.
  ///
  /// The deployed production RPC strictly allows ONLY:
  /// `candidate`, `sdpMid`, `sdpMLineIndex`, `usernameFragment`.
  static Map<String, dynamic> buildDbCandidatePayload({
    required String candidate,
    required String? sdpMid,
    required int? sdpMLineIndex,
  }) {
    return <String, dynamic>{
      'candidate': candidate,
      if (sdpMid != null) 'sdpMid': sdpMid,
      if (sdpMLineIndex != null && sdpMLineIndex >= 0)
        'sdpMLineIndex': sdpMLineIndex,
    };
  }

  void _ensureScope(String callId) {
    if (_scopedCallId != callId) {
      _scopedCallId = callId;
      _localEchoFingerprints.clear();
      _persistedLocalFingerprints.clear();
      _acceptedRemoteFingerprints.clear();
      _highestSenderPeerGenerationByPeer.clear();
      stopFallbackPolling();
    }
  }

  /// Records a locally generated ICE candidate for echo filtering and returns
  /// `true` if this candidate should be persisted via DB fallback (deduplicated
  /// so each unique local candidate is persisted at most once per call).
  bool registerLocalCandidateForPersistence({
    required String callId,
    required String candidate,
    required String? sdpMid,
    required int? sdpMLineIndex,
  }) {
    if (callId.isEmpty || candidate.trim().isEmpty) return false;
    _ensureScope(callId);
    final fp = computeFingerprint(
      candidate: candidate,
      sdpMid: sdpMid,
      sdpMLineIndex: sdpMLineIndex,
    );
    _localEchoFingerprints.add(fp);
    return _persistedLocalFingerprints.add(fp);
  }

  /// Unified ingress for BOTH Realtime Broadcast and Database Fallback
  /// candidates.
  Future<IceCandidateIngressOutcome> processIncomingCandidate({
    required IncomingIceCandidateEnvelope envelope,
    required ActiveCandidateContext context,
    required Future<bool> Function(
      webrtc.RTCIceCandidate candidate,
      String transportLabel,
    ) applyOrBuffer,
  }) async {
    if (envelope.candidate.trim().isEmpty) {
      return IceCandidateIngressOutcome.rejectedEmpty;
    }

    if (context.isTerminated) {
      _diagLog(
        '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=${envelope.fingerprint}, transport=${envelope.transport.name}, reason=call_terminated',
      );
      return IceCandidateIngressOutcome.rejectedTerminated;
    }

    if (context.activeCallId.isEmpty ||
        envelope.callId != context.activeCallId) {
      _diagLog(
        '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, activeCallId=${context.activeCallId}, peer=${envelope.peerId}, fp=${envelope.fingerprint}, transport=${envelope.transport.name}, reason=stale_call_id',
      );
      return IceCandidateIngressOutcome.rejectedStaleCallId;
    }

    _ensureScope(context.activeCallId);
    final fp = envelope.fingerprint;

    // Filter out our own locally generated candidates returned via shared DB
    // `calls.candidates` JSONB array.
    if (_localEchoFingerprints.contains(fp)) {
      return IceCandidateIngressOutcome.rejectedLocalEcho;
    }

    // Sender-scoped peerGeneration check: compare the remote sender's reported
    // generation ONLY against the highest generation previously accepted from
    // that same remote peer within this call — NEVER against this receiver's
    // own local activePeerGeneration counter.
    final int? senderPeerGeneration = envelope.peerGeneration;
    if (senderPeerGeneration != null && senderPeerGeneration > 0) {
      final int? highestSeenSenderGen =
          _highestSenderPeerGenerationByPeer[envelope.peerId];
      if (highestSeenSenderGen != null &&
          senderPeerGeneration < highestSeenSenderGen) {
        _diagLog(
          '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=$fp, senderGen=$senderPeerGeneration, highestSenderGen=$highestSeenSenderGen, localActiveGen=${context.activePeerGeneration}, reason=stale_sender_peer_generation',
        );
        return IceCandidateIngressOutcome.rejectedStalePeerGeneration;
      }
    }

    // Stale negotiation CID check (when both CIDs are present and differ).
    if (envelope.negotiationCid != null &&
        envelope.negotiationCid!.isNotEmpty &&
        context.activeNegotiationCid != null &&
        context.activeNegotiationCid!.isNotEmpty &&
        envelope.negotiationCid != context.activeNegotiationCid) {
      _diagLog(
        '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=$fp, candCid=${envelope.negotiationCid}, activeCid=${context.activeNegotiationCid}, reason=stale_negotiation_cid',
      );
      return IceCandidateIngressOutcome.rejectedStaleNegotiationCid;
    }

    // Stale ICE restart generation check.
    if (envelope.iceRestartGeneration != null &&
        envelope.iceRestartGeneration! < context.activeIceRestartGeneration) {
      _diagLog(
        '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=$fp, candRestartGen=${envelope.iceRestartGeneration}, activeRestartGen=${context.activeIceRestartGeneration}, reason=stale_ice_restart_generation',
      );
      return IceCandidateIngressOutcome.rejectedStaleIceRestartGeneration;
    }

    // RFC-standard ufrag isolation: if we already have an active remote SDP
    // ufrag AND the candidate carries a different ufrag, it belongs to a stale
    // ICE restart generation.
    final remoteUfrag = context.activeRemoteIceUfrag;
    if (remoteUfrag != null && remoteUfrag.isNotEmpty) {
      final candUfrag = extractCandidateUfrag(envelope.candidate);
      if (candUfrag != null &&
          candUfrag.isNotEmpty &&
          candUfrag != remoteUfrag) {
        _diagLog(
          '[CALL_DIAG] ICE_CANDIDATE_REJECTED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=$fp, candUfrag=$candUfrag, activeRemoteUfrag=$remoteUfrag, reason=stale_ice_ufrag',
        );
        return IceCandidateIngressOutcome.rejectedStaleIceUfrag;
      }
    }

    // Unified cross-transport deduplication (Realtime Broadcast + DB fallback).
    if (_acceptedRemoteFingerprints.contains(fp)) {
      return IceCandidateIngressOutcome.deduplicated;
    }

    final transportLabel = envelope.transport == IceCandidateTransport.realtime
        ? 'realtime'
        : 'database';

    _diagLog(
      '[CALL_DIAG] ICE_CANDIDATE_RECEIVED: callId=${envelope.callId}, peer=${envelope.peerId}, fp=$fp, transport=$transportLabel',
    );

    final rtcCand = webrtc.RTCIceCandidate(
      envelope.candidate,
      envelope.sdpMid,
      envelope.sdpMLineIndex,
    );

    final accepted = await applyOrBuffer(rtcCand, transportLabel);
    if (accepted) {
      _acceptedRemoteFingerprints.add(fp);
      if (senderPeerGeneration != null && senderPeerGeneration > 0) {
        final currentHighest =
            _highestSenderPeerGenerationByPeer[envelope.peerId];
        if (currentHighest == null || senderPeerGeneration > currentHighest) {
          _highestSenderPeerGenerationByPeer[envelope.peerId] =
              senderPeerGeneration;
        }
      }
      return context.hasPeerConnection
          ? IceCandidateIngressOutcome.applied
          : IceCandidateIngressOutcome.buffered;
    }
    return IceCandidateIngressOutcome.deduplicated;
  }

  /// Starts a bounded, lifecycle-aware DB fallback retrieval schedule while
  /// Realtime is unsubscribed or ICE has not yet connected.
  ///
  /// Automatically stops after [scheduleDelays] completes, or immediately when
  /// [stopFallbackPolling] is called (e.g., on ICE Connected or call end).
  void scheduleBoundedFallbackRetrieval({
    required String callId,
    required Future<void> Function() retrieveCandidates,
    required bool Function() shouldContinue,
    List<Duration> scheduleDelays = const <Duration>[
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 6),
      Duration(seconds: 8),
    ],
  }) {
    if (callId.isEmpty) return;
    _ensureScope(callId);
    if (_fallbackTimer != null) return; // Already scheduled.
    if (_fallbackAttempts >= scheduleDelays.length) return;
    if (!shouldContinue()) return;

    final delay = scheduleDelays[_fallbackAttempts];
    final attemptNum = _fallbackAttempts + 1;
    _fallbackAttempts = attemptNum;
    _fallbackTimer = Timer(delay, () async {
      _fallbackTimer = null;
      if (_scopedCallId != callId || !shouldContinue()) {
        _diagLog(
          '[CALL_DIAG] ICE_CANDIDATE_CATCHUP_STOPPED: callId=$callId, attempt=$attemptNum/${scheduleDelays.length}, reason=precondition_cleared',
        );
        return;
      }
      _diagLog(
        '[CALL_DIAG] ICE_CANDIDATE_CATCHUP_ATTEMPT: callId=$callId, attempt=$attemptNum/${scheduleDelays.length}, delayMs=${delay.inMilliseconds}',
      );
      try {
        await retrieveCandidates();
      } catch (e) {
        _diagLog(
          '[CALL_DIAG] ICE_FALLBACK_RETRIEVAL_ERROR: callId=$callId, attempt=$attemptNum, error=$e',
        );
      }
      if (_scopedCallId == callId &&
          shouldContinue() &&
          _fallbackAttempts < scheduleDelays.length) {
        scheduleBoundedFallbackRetrieval(
          callId: callId,
          retrieveCandidates: retrieveCandidates,
          shouldContinue: shouldContinue,
          scheduleDelays: scheduleDelays,
        );
      } else if (_scopedCallId == callId) {
        _diagLog(
          '[CALL_DIAG] ICE_CANDIDATE_CATCHUP_STOPPED: callId=$callId, attempts=$attemptNum/${scheduleDelays.length}, reason=${shouldContinue() ? 'bounded_limit_reached' : 'completed_or_inactive'}',
        );
      }
    });
  }

  /// Stops any pending DB fallback retrieval timer (call on ICE Connected or
  /// call termination).
  void stopFallbackPolling() {
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
    _fallbackAttempts = 0;
  }

  /// Resets all per-call state on call end or new call transition.
  void reset() {
    stopFallbackPolling();
    _scopedCallId = null;
    _localEchoFingerprints.clear();
    _persistedLocalFingerprints.clear();
    _acceptedRemoteFingerprints.clear();
    _highestSenderPeerGenerationByPeer.clear();
  }

  bool get isFallbackPollingActive => _fallbackTimer?.isActive ?? false;
  int get fallbackAttempts => _fallbackAttempts;
}
