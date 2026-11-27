import '../utils/call_diag_logger.dart';

/// Lifecycle-owned ICE restart tracking entry bound to a specific call and
/// PeerConnection generation so restart state can never leak across calls.
class IceRestartPeerState {
  final String callId;
  final int peerGeneration;
  final int restartCount;
  final DateTime? lastRestartTime;

  const IceRestartPeerState({
    required this.callId,
    required this.peerGeneration,
    required this.restartCount,
    this.lastRestartTime,
  });
}

/// [PHASE 03.26A.4] Owns per-peer ICE restart counters and cooldown timestamps
/// with strict `(callId, peerGeneration)` ownership isolation.
///
/// Guarantees:
/// - A new call NEVER inherits a previous call's restart count or cooldown.
/// - Teardown/flush callbacks scoped to an old `callId` (or `peerGeneration`)
///   CANNOT clear restart state belonging to a newer active call.
/// - Active-call restart cooldown (e.g. 5s) and max-retry rate limits remain
///   fully enforced within the same call lifecycle.
class IceRestartStateCoordinator {
  final Map<String, IceRestartPeerState> _states = {};

  /// Returns the active restart count for `peerId` only when owned by `callId`
  /// (and optional `peerGeneration`). Returns `0` for any fresh/mismatched call.
  int getRestartCount(
    String peerId, {
    required String callId,
    int? peerGeneration,
  }) {
    if (callId.isEmpty) return 0;
    final state = _states[peerId];
    if (state == null || state.callId != callId) return 0;
    if (peerGeneration != null &&
        peerGeneration > 0 &&
        state.peerGeneration > 0 &&
        state.peerGeneration != peerGeneration) {
      return 0;
    }
    return state.restartCount;
  }

  /// Returns the last restart timestamp for `peerId` only when owned by `callId`.
  DateTime? getLastRestartTime(
    String peerId, {
    required String callId,
    int? peerGeneration,
  }) {
    if (callId.isEmpty) return null;
    final state = _states[peerId];
    if (state == null || state.callId != callId) return null;
    if (peerGeneration != null &&
        peerGeneration > 0 &&
        state.peerGeneration > 0 &&
        state.peerGeneration != peerGeneration) {
      return null;
    }
    return state.lastRestartTime;
  }

  /// Checks whether `peerId` is currently within the restart cooldown window
  /// for the specified active call lifecycle.
  Duration? remainingCooldown(
    String peerId, {
    required String callId,
    required Duration cooldown,
    int? peerGeneration,
    DateTime? now,
  }) {
    final last = getLastRestartTime(
      peerId,
      callId: callId,
      peerGeneration: peerGeneration,
    );
    if (last == null) return null;
    final elapsed = (now ?? DateTime.now()).difference(last);
    if (elapsed < cooldown) {
      return cooldown - elapsed;
    }
    return null;
  }

  /// Records a new ICE restart attempt for `(callId, peerId, peerGeneration)`
  /// and returns the incremented restart count.
  int recordRestartAttempt(
    String peerId, {
    required String callId,
    required int peerGeneration,
    DateTime? now,
  }) {
    if (callId.isEmpty) return 0;
    final currentCount = getRestartCount(
      peerId,
      callId: callId,
      peerGeneration: peerGeneration,
    );
    final nextCount = currentCount + 1;
    _states[peerId] = IceRestartPeerState(
      callId: callId,
      peerGeneration: peerGeneration,
      restartCount: nextCount,
      lastRestartTime: now ?? DateTime.now(),
    );
    return nextCount;
  }

  /// Resets restart count to 0 when ICE connects for `(callId, peerId)`.
  /// Ignores stale callbacks whose `callId` (or `peerGeneration`) does not
  /// match the currently stored owner.
  bool resetOnConnected(
    String peerId, {
    required String callId,
    int? peerGeneration,
  }) {
    final state = _states[peerId];
    if (state == null || state.callId != callId) return false;
    if (peerGeneration != null &&
        peerGeneration > 0 &&
        state.peerGeneration > 0 &&
        state.peerGeneration != peerGeneration) {
      return false;
    }
    _states[peerId] = IceRestartPeerState(
      callId: state.callId,
      peerGeneration: state.peerGeneration,
      restartCount: 0,
      lastRestartTime: state.lastRestartTime,
    );
    return true;
  }

  /// Clears restart state strictly for entries owned by `callId` (and optional
  /// `peerId` / `peerGeneration`). Never affects a newer call's state.
  int clearForCall(
    String callId, {
    String? peerId,
    int? peerGeneration,
    String reason = 'call_teardown',
    void Function(String line)? diagLog,
  }) {
    if (callId.isEmpty) return 0;
    final toRemove = <String>[];
    _states.forEach((pid, state) {
      if (state.callId != callId) return;
      if (peerId != null && pid != peerId) return;
      if (peerGeneration != null &&
          peerGeneration > 0 &&
          state.peerGeneration > 0 &&
          state.peerGeneration != peerGeneration) {
        return;
      }
      toRemove.add(pid);
    });

    for (final pid in toRemove) {
      _states.remove(pid);
    }

    if (toRemove.isNotEmpty) {
      (diagLog ?? CallDiagLogger.log)(
        '[CALL_DIAG] ICE_RESTART_STATE_CLEARED: callId=$callId, peers=${toRemove.join(",")}, reason=$reason',
      );
    }
    return toRemove.length;
  }

  /// Clears all entries only on full controller disposal (`onClose`).
  void resetAll() {
    _states.clear();
  }
}

/// Validation result for an incoming ICE restart Offer.
enum IceRestartOfferValidationStatus {
  accepted,
  ignoredSelfEcho,
  ignoredNonCalleeRole,
  ignoredCallMismatch,
  ignoredEmptySdp,
}

/// [PHASE 03.26A.4] Enforces single-initiator ICE restart Offer ownership and
/// caller DB self-echo protection.
///
/// Rules:
/// - The caller owns ICE restart execution and NEVER processes its own DB echo
///   or any incoming restart Offer as a callee.
/// - Only the callee (`!isCaller`) may process a genuinely remote restart Offer
///   matching the active `callId`.
class IceRestartOfferValidator {
  IceRestartOfferValidator._();

  static IceRestartOfferValidationStatus validateIncomingRestartOffer({
    required bool isCaller,
    required String activeCallId,
    required String offerCallId,
    required String currentUserId,
    String? senderId,
    required String sdp,
    String? negotiationId,
    String source = 'db',
    void Function(String line)? diagLog,
  }) {
    final log = diagLog ?? CallDiagLogger.log;
    final cidLabel =
        (negotiationId != null && negotiationId.isNotEmpty) ? negotiationId : 'none';

    if (sdp.trim().isEmpty) {
      return IceRestartOfferValidationStatus.ignoredEmptySdp;
    }

    if (activeCallId.isEmpty || offerCallId != activeCallId) {
      log(
        '[CALL_DIAG] ICE_RESTART_OFFER_IGNORED_STALE_CALL: callId=$offerCallId, activeCallId=$activeCallId, cid=$cidLabel, source=$source',
      );
      return IceRestartOfferValidationStatus.ignoredCallMismatch;
    }

    if (senderId != null &&
        senderId.isNotEmpty &&
        currentUserId.isNotEmpty &&
        senderId == currentUserId) {
      log(
        '[CALL_DIAG] ICE_RESTART_OFFER_IGNORED_SELF_ECHO: callId=$offerCallId, role=${isCaller ? "caller" : "callee"}, cid=$cidLabel, source=$source',
      );
      return IceRestartOfferValidationStatus.ignoredSelfEcho;
    }

    if (isCaller) {
      log(
        '[CALL_DIAG] ICE_RESTART_OFFER_IGNORED_SELF_ECHO: callId=$offerCallId, role=caller, cid=$cidLabel, source=$source',
      );
      return IceRestartOfferValidationStatus.ignoredNonCalleeRole;
    }

    return IceRestartOfferValidationStatus.accepted;
  }
}
