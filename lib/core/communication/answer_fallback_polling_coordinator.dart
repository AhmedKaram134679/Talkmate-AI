import 'dart:async';
import '../utils/call_diag_logger.dart';

/// Outcome of applying a polled DB Answer through the caller's existing
/// RemoteAnswerApplicationCoordinator pathway.
enum AnswerFallbackApplyOutcome {
  /// Answer was applied successfully for this negotiation.
  applied,

  /// Answer was already applied (e.g., via Realtime or a prior DB stream event).
  alreadyApplied,

  /// Answer was skipped as stale/ineligible; caller is no longer awaiting it.
  noLongerAwaiting,

  /// Answer was not yet ready or transient failure occurred; polling may retry.
  retryable,
}

/// Snapshot of a DB call record relevant to caller Answer fallback polling.
class AnswerFallbackSnapshot {
  final String callId;
  final bool isTerminal;
  final String? callStatus;
  final bool isAccepted;
  final String? answerSdp;
  final String? answerNegotiationId;
  final int? answerVersion;
  final List<Map<String, dynamic>> rawCandidates;
  final Object? rawCallSession;

  const AnswerFallbackSnapshot({
    required this.callId,
    required this.isTerminal,
    this.callStatus,
    this.isAccepted = false,
    this.answerSdp,
    this.answerNegotiationId,
    this.answerVersion,
    this.rawCandidates = const <Map<String, dynamic>>[],
    this.rawCallSession,
  });

  bool get hasAnswer => answerSdp != null && answerSdp!.isNotEmpty;
}

/// [PHASE 03.26A.4] Bounded, lifecycle-safe database fallback poller for a
/// caller awaiting a remote SDP Answer during a silent Realtime interruption.
///
/// Design invariants:
/// - Activates ONLY for the caller while actively awaiting an Answer in
///   `RTCSignalingStateHaveLocalOffer` for a known `(callId, peerGeneration, negotiationId)`.
/// - Polls at a controlled interval (default 2.5s) up to a strict maximum
///   attempt count (default 8 attempts ≈ 20s).
/// - Prevents overlapping DB queries (`_inFlight` gate).
/// - Rejects stale async responses from older calls, PeerConnection
///   generations, or negotiations via a monotonic session token + live checks.
/// - Delegates Answer application to the existing `RemoteAnswerApplicationCoordinator`
///   pathway so Broadcast, DB stream, and DB fallback polling share one
///   deduplicated, concurrency-safe application path.
class AnswerFallbackPollingCoordinator {
  final Duration pollInterval;
  final int maxAttempts;
  final void Function(String line) _log;

  Timer? _timer;
  int _sessionToken = 0;
  int _attempts = 0;
  bool _inFlight = false;
  bool _active = false;

  String? _activeCallId;
  String? _activePeerId;
  int? _activePeerGeneration;
  String? _activeNegotiationId;

  AnswerFallbackPollingCoordinator({
    this.pollInterval = const Duration(milliseconds: 2500),
    this.maxAttempts = 8,
    void Function(String line)? diagLog,
  }) : _log = diagLog ?? CallDiagLogger.log;

  bool get isActive => _active;
  int get attempts => _attempts;
  bool get isInFlight => _inFlight;
  String? get activeCallId => _activeCallId;
  int? get activePeerGeneration => _activePeerGeneration;
  String? get activeNegotiationId => _activeNegotiationId;

  /// Starts bounded DB Answer fallback polling if all caller preconditions hold.
  ///
  /// Any previous polling session is cancelled first.
  bool start({
    required bool isCaller,
    required String callId,
    required String peerId,
    required int peerGeneration,
    required String negotiationId,
    required bool Function() isCallActive,
    required bool Function() isSignalingHaveLocalOffer,
    required String Function() getCurrentCallId,
    required int? Function() getCurrentPeerGeneration,
    required String? Function() getCurrentNegotiationId,
    required Future<AnswerFallbackSnapshot?> Function(String callId) fetchCall,
    required Future<AnswerFallbackApplyOutcome> Function(
      AnswerFallbackSnapshot snapshot,
    ) applyAnswer,
    Future<void> Function(AnswerFallbackSnapshot snapshot)? onSnapshotObserved,
  }) {
    cancel(reason: 'superseded');

    if (!isCaller ||
        callId.isEmpty ||
        peerId.isEmpty ||
        peerGeneration <= 0 ||
        negotiationId.isEmpty) {
      return false;
    }

    if (!isCallActive() ||
        !isSignalingHaveLocalOffer() ||
        getCurrentCallId() != callId ||
        getCurrentPeerGeneration() != peerGeneration ||
        getCurrentNegotiationId() != negotiationId) {
      return false;
    }

    final token = ++_sessionToken;
    _attempts = 0;
    _inFlight = false;
    _active = true;
    _activeCallId = callId;
    _activePeerId = peerId;
    _activePeerGeneration = peerGeneration;
    _activeNegotiationId = negotiationId;

    _log(
      '[CALL_DIAG] ANSWER_FALLBACK_POLL_STARTED: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, intervalMs=${pollInterval.inMilliseconds}, maxAttempts=$maxAttempts',
    );

    _timer = Timer.periodic(pollInterval, (_) {
      unawaited(_onTick(
        token: token,
        callId: callId,
        peerId: peerId,
        peerGeneration: peerGeneration,
        negotiationId: negotiationId,
        isCallActive: isCallActive,
        isSignalingHaveLocalOffer: isSignalingHaveLocalOffer,
        getCurrentCallId: getCurrentCallId,
        getCurrentPeerGeneration: getCurrentPeerGeneration,
        getCurrentNegotiationId: getCurrentNegotiationId,
        fetchCall: fetchCall,
        applyAnswer: applyAnswer,
        onSnapshotObserved: onSnapshotObserved,
      ));
    });

    return true;
  }

  /// Returns `true` only if this poller is currently active for the exact
  /// `(callId, peerGeneration, negotiationId)` scope.
  bool matchesActiveNegotiation({
    required String callId,
    int? peerGeneration,
    String? negotiationId,
  }) {
    if (!_active) return false;
    if (_activeCallId != callId) return false;
    if (peerGeneration != null &&
        _activePeerGeneration != null &&
        peerGeneration != _activePeerGeneration) {
      return false;
    }
    final activeCid = _activeNegotiationId;
    if (activeCid != null && activeCid.isNotEmpty) {
      final incomingCid = negotiationId?.trim();
      if (incomingCid == null ||
          incomingCid.isEmpty ||
          incomingCid != activeCid) {
        return false;
      }
    }
    return true;
  }

  /// [PHASE 03.27] Negotiation-scoped cancellation: cancels the active poller
  /// ONLY if `(callId, peerGeneration, negotiationId)` matches the active
  /// polling operation. Prevents an old duplicate `neg-...` Answer from
  /// cancelling an active ICE-restart `rst-...` Answer poller.
  bool cancelForNegotiation({
    required String callId,
    int? peerGeneration,
    String? negotiationId,
    required String reason,
  }) {
    if (!_active) return false;

    if (_activeCallId != callId) {
      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_CANCEL_IGNORED: callId=$callId, activeCallId=${_activeCallId ?? 'none'}, peer=${_activePeerId ?? 'none'}, gen=${peerGeneration ?? 0}, activeGen=${_activePeerGeneration ?? 0}, cid=${negotiationId ?? 'none'}, activeCid=${_activeNegotiationId ?? 'none'}, reason=stale_call_id, requestedReason=$reason',
      );
      return false;
    }

    if (peerGeneration != null &&
        _activePeerGeneration != null &&
        peerGeneration != _activePeerGeneration) {
      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_CANCEL_IGNORED: callId=$callId, peer=${_activePeerId ?? 'none'}, gen=$peerGeneration, activeGen=$_activePeerGeneration, cid=${negotiationId ?? 'none'}, activeCid=${_activeNegotiationId ?? 'none'}, reason=stale_peer_generation, requestedReason=$reason',
      );
      return false;
    }

    final activeCid = _activeNegotiationId;
    if (activeCid != null && activeCid.isNotEmpty) {
      final incomingCid = negotiationId?.trim();
      if (incomingCid == null ||
          incomingCid.isEmpty ||
          incomingCid != activeCid) {
        _log(
          '[CALL_DIAG] ANSWER_FALLBACK_POLL_CANCEL_IGNORED: callId=$callId, peer=${_activePeerId ?? 'none'}, gen=${peerGeneration ?? _activePeerGeneration ?? 0}, cid=${incomingCid ?? 'none'}, activeCid=$activeCid, reason=mismatched_negotiation_id, requestedReason=$reason',
        );
        return false;
      }
    }

    cancel(reason: reason);
    return true;
  }

  /// Cancels active polling immediately and invalidates any in-flight response.
  void cancel({String reason = 'cancelled'}) {
    final wasActive = _active || _timer != null;
    final prevCallId = _activeCallId ?? 'none';
    final prevPeerId = _activePeerId ?? 'none';
    final prevGen = _activePeerGeneration ?? 0;
    final prevCid = _activeNegotiationId ?? 'none';

    _timer?.cancel();
    _timer = null;
    _sessionToken++;
    _active = false;
    _inFlight = false;
    _activeCallId = null;
    _activePeerId = null;
    _activePeerGeneration = null;
    _activeNegotiationId = null;

    if (wasActive && reason != 'superseded') {
      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_CANCELLED: callId=$prevCallId, peer=$prevPeerId, gen=$prevGen, cid=$prevCid, attempts=$_attempts, reason=$reason',
      );
    }
  }

  Future<void> _onTick({
    required int token,
    required String callId,
    required String peerId,
    required int peerGeneration,
    required String negotiationId,
    required bool Function() isCallActive,
    required bool Function() isSignalingHaveLocalOffer,
    required String Function() getCurrentCallId,
    required int? Function() getCurrentPeerGeneration,
    required String? Function() getCurrentNegotiationId,
    required Future<AnswerFallbackSnapshot?> Function(String callId) fetchCall,
    required Future<AnswerFallbackApplyOutcome> Function(
      AnswerFallbackSnapshot snapshot,
    ) applyAnswer,
    Future<void> Function(AnswerFallbackSnapshot snapshot)? onSnapshotObserved,
  }) async {
    if (!_isTokenValid(token)) return;

    // Validate live lifecycle before issuing a DB request.
    final stopReason = _checkStopReason(
      callId: callId,
      peerGeneration: peerGeneration,
      negotiationId: negotiationId,
      isCallActive: isCallActive,
      isSignalingHaveLocalOffer: isSignalingHaveLocalOffer,
      getCurrentCallId: getCurrentCallId,
      getCurrentPeerGeneration: getCurrentPeerGeneration,
      getCurrentNegotiationId: getCurrentNegotiationId,
    );
    if (stopReason != null) {
      cancel(reason: stopReason);
      return;
    }

    // Prevent overlapping DB requests.
    if (_inFlight) {
      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_SKIPPED_IN_FLIGHT: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId',
      );
      return;
    }

    if (_attempts >= maxAttempts) {
      _exhaust(callId, peerId, peerGeneration, negotiationId);
      return;
    }

    _inFlight = true;
    _attempts++;
    final attemptNum = _attempts;

    _log(
      '[CALL_DIAG] ANSWER_FALLBACK_POLL_ATTEMPT: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempt=$attemptNum/$maxAttempts',
    );

    try {
      final snapshot = await fetchCall(callId);

      // Re-validate after async DB fetch so stale responses cannot affect a newer call/PC.
      if (!_isTokenValid(token)) {
        _log(
          '[CALL_DIAG] ANSWER_FALLBACK_POLL_STALE_IGNORED: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, reason=session_superseded',
        );
        return;
      }

      final postFetchStop = _checkStopReason(
        callId: callId,
        peerGeneration: peerGeneration,
        negotiationId: negotiationId,
        isCallActive: isCallActive,
        isSignalingHaveLocalOffer: isSignalingHaveLocalOffer,
        getCurrentCallId: getCurrentCallId,
        getCurrentPeerGeneration: getCurrentPeerGeneration,
        getCurrentNegotiationId: getCurrentNegotiationId,
      );
      if (postFetchStop != null) {
        cancel(reason: postFetchStop);
        return;
      }

      if (snapshot == null) {
        _log(
          '[CALL_DIAG] ANSWER_FALLBACK_POLL_RESULT: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempt=$attemptNum/$maxAttempts, status=null, hasAnswer=false, answerCid=none, dbCandidates=0',
        );
        _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
        return;
      }

      if (snapshot.callId != callId) {
        _log(
          '[CALL_DIAG] ANSWER_FALLBACK_POLL_STALE_IGNORED: callId=$callId, snapshotCallId=${snapshot.callId}, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, reason=mismatched_call_id',
        );
        _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
        return;
      }

      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_RESULT: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempt=$attemptNum/$maxAttempts, status=${snapshot.callStatus ?? (snapshot.isTerminal ? 'terminal' : (snapshot.isAccepted ? 'accepted' : 'unknown'))}, hasAnswer=${snapshot.hasAnswer}, answerCid=${snapshot.answerNegotiationId ?? 'none'}, dbCandidates=${snapshot.rawCandidates.length}',
      );

      // [PHASE 03.27]: Reconcile authoritative call state (accepted, terminal,
      // and DB ICE candidates) observed in the same DB response.
      if (onSnapshotObserved != null) {
        await onSnapshotObserved(snapshot);
        if (!_isTokenValid(token)) return;
      }

      if (snapshot.isTerminal) {
        cancel(reason: 'remote_terminal_status');
        return;
      }

      if (!snapshot.hasAnswer) {
        _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
        return;
      }

      final answerCid = snapshot.answerNegotiationId?.trim();
      if (answerCid != null &&
          answerCid.isNotEmpty &&
          answerCid != negotiationId) {
        _log(
          '[CALL_DIAG] ANSWER_FALLBACK_POLL_STALE_IGNORED: callId=$callId, peer=$peerId, gen=$peerGeneration, expectedCid=$negotiationId, answerCid=$answerCid, reason=stale_negotiation_id',
        );
        _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
        return;
      }

      final outcome = await applyAnswer(snapshot);
      if (!_isTokenValid(token)) return;

      switch (outcome) {
        case AnswerFallbackApplyOutcome.applied:
          _log(
            '[CALL_DIAG] ANSWER_FALLBACK_POLL_RECOVERED: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempt=$attemptNum/$maxAttempts',
          );
          cancel(reason: 'answer_applied');
          break;
        case AnswerFallbackApplyOutcome.alreadyApplied:
          cancel(reason: 'answer_already_applied');
          break;
        case AnswerFallbackApplyOutcome.noLongerAwaiting:
          cancel(reason: 'no_longer_awaiting_answer');
          break;
        case AnswerFallbackApplyOutcome.retryable:
          _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
          break;
      }
    } catch (e) {
      if (!_isTokenValid(token)) return;
      _log(
        '[CALL_DIAG] ANSWER_FALLBACK_POLL_FAILED: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempt=$attemptNum/$maxAttempts, error=$e',
      );
      _checkExhaustion(attemptNum, callId, peerId, peerGeneration, negotiationId);
    } finally {
      if (_isTokenValid(token)) {
        _inFlight = false;
      }
    }
  }

  bool _isTokenValid(int token) => _active && _sessionToken == token;

  String? _checkStopReason({
    required String callId,
    required int peerGeneration,
    required String negotiationId,
    required bool Function() isCallActive,
    required bool Function() isSignalingHaveLocalOffer,
    required String Function() getCurrentCallId,
    required int? Function() getCurrentPeerGeneration,
    required String? Function() getCurrentNegotiationId,
  }) {
    if (!isCallActive()) return 'call_inactive';
    if (getCurrentCallId() != callId) return 'call_id_changed';
    if (getCurrentPeerGeneration() != peerGeneration) {
      return 'peer_generation_changed';
    }
    if (getCurrentNegotiationId() != negotiationId) {
      return 'negotiation_id_changed';
    }
    if (!isSignalingHaveLocalOffer()) return 'signaling_state_changed';
    return null;
  }

  void _checkExhaustion(
    int attemptNum,
    String callId,
    String peerId,
    int peerGeneration,
    String negotiationId,
  ) {
    if (!_active) return;
    if (attemptNum >= maxAttempts) {
      _exhaust(callId, peerId, peerGeneration, negotiationId);
    }
  }

  void _exhaust(
    String callId,
    String peerId,
    int peerGeneration,
    String negotiationId,
  ) {
    _log(
      '[CALL_DIAG] ANSWER_FALLBACK_POLL_EXHAUSTED: callId=$callId, peer=$peerId, gen=$peerGeneration, cid=$negotiationId, attempts=$_attempts/$maxAttempts',
    );
    cancel(reason: 'exhausted');
  }
}
