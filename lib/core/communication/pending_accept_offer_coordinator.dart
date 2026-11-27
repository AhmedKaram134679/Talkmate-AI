import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

enum PendingOfferProcessOutcome {
  processed,
  bufferedAwaitingAccept,
  ignoredEmptyOffer,
  ignoredStaleCall,
  ignoredTerminated,
  ignoredDuplicateInFlight,
  ignoredAlreadyProcessed,
  ignoredNotEligible,
  failed,
}

/// Explicit lifecycle state of an incoming Callee Offer key.
enum PendingOfferState {
  buffered,
  processing,
  applied,
  failed,
}

/// Preserved incoming Callee Offer while ringing (before user accepts) or
/// across transient DB updates that omit the `offer` column.
class BufferedIncomingOffer {
  final String callId;
  final String remoteId;
  final String offerSdp;
  final String? offerNegotiationId;
  final Map<String, dynamic>? offerPayload;
  final String signalKey;

  const BufferedIncomingOffer({
    required this.callId,
    required this.remoteId,
    required this.offerSdp,
    required this.signalKey,
    this.offerNegotiationId,
    this.offerPayload,
  });
}

/// Pure policy helper governing whether `prepare()` should invoke
/// `_forceFlushWebRTC()`.
///
/// Preserves legitimate cleanup of stale/zombie peers from previous or ended
/// calls while preventing `prepare()` from destroying a PeerConnection or
/// pending negotiation owned by the active call currently being accepted.
class PrepareFlushPolicy {
  static bool shouldForceFlushWebRTC({
    required bool hasExistingPeers,
    required bool isAudioSessionReady,
    required String activeCallId,
    required bool isCallTerminated,
    required bool hasPeerForActiveCall,
  }) {
    if (!hasExistingPeers && !isAudioSessionReady) {
      return false;
    }
    // Protect active call's PeerConnection when acceptance/preparation is
    // running for the same live call.
    if (activeCallId.isNotEmpty && !isCallTerminated && hasPeerForActiveCall) {
      return false;
    }
    return true;
  }
}

/// Coordinates Callee Offer ingestion across both ordering cases:
/// 1) Offer arrives BEFORE user accepts -> Offer is buffered without creating
///    an initial callee PeerConnection while ringing; acceptance later executes
///    the buffered Offer through this same serialized path.
/// 2) User accepts BEFORE Offer arrives (`pendingAcceptCallId == callId`) ->
///    Offer arrival triggers PeerConnection creation and Answer publication.
///
/// Guarantees:
/// - Single-owner serialization across `acceptCall()` and `_handleCallUpdate()`
///   for the same `callId` and `signalKey` (prevents concurrent `_initPeer()`).
/// - An Offer is NEVER marked as `applied` before PeerConnection initialization
///   and Offer handling actually succeed.
/// - `pendingAcceptCallId` is NEVER cleared before Offer handling succeeds.
/// - Buffered Offers are preserved across DB updates that omit `offer`.
/// - Transient failures transition state to `failed`, release in-flight locks,
///   and keep the Offer retryable without poisoning `_processedOfferKeys`.
class PendingAcceptOfferCoordinator {
  final void Function(String line) _diagLog;

  String? _pendingAcceptCallId;
  final Map<String, BufferedIncomingOffer> _bufferedOffers =
      <String, BufferedIncomingOffer>{};
  final Map<String, PendingOfferState> _offerStates =
      <String, PendingOfferState>{};
  final Set<String> _inFlightCallIds = <String>{};
  final Set<String> _inFlightOfferKeys = <String>{};
  final Set<String> _processedOfferKeys = <String>{};

  PendingAcceptOfferCoordinator({
    void Function(String line)? diagLog,
  }) : _diagLog = diagLog ?? CallDiagLogger.log;

  String? get pendingAcceptCallId => _pendingAcceptCallId;

  bool isPendingAcceptFor(String callId) =>
      _pendingAcceptCallId != null && _pendingAcceptCallId == callId;

  bool isOfferProcessed(String signalKey) =>
      _processedOfferKeys.contains(signalKey);

  bool isOfferInFlight(String signalKey) =>
      _inFlightOfferKeys.contains(signalKey);

  bool isCallInFlight(String callId) => _inFlightCallIds.contains(callId);

  PendingOfferState? offerStateOf(String signalKey) => _offerStates[signalKey];

  BufferedIncomingOffer? getBufferedOffer(String callId) =>
      _bufferedOffers[callId];

  void recordPendingAccept(String callId) {
    if (callId.isEmpty) return;
    _pendingAcceptCallId = callId;
    _diagLog('[CALL_DIAG] PENDING_ACCEPT_RECORDED: callId=$callId');
  }

  void clearPendingAccept() {
    _pendingAcceptCallId = null;
  }

  /// Buffers the latest valid non-empty Offer for [callId] without marking it
  /// as applied. Subsequent updates with empty SDP do not overwrite it.
  void bufferIncomingOffer({
    required String callId,
    required String remoteId,
    required String offerSdp,
    String? offerNegotiationId,
    Map<String, dynamic>? offerPayload,
  }) {
    if (callId.isEmpty || offerSdp.isEmpty) return;
    final signalKey = buildOfferSignalKey(callId, offerSdp);
    final existing = _bufferedOffers[callId];
    if (existing != null && existing.signalKey == signalKey) {
      return;
    }
    _bufferedOffers[callId] = BufferedIncomingOffer(
      callId: callId,
      remoteId: remoteId,
      offerSdp: offerSdp,
      offerNegotiationId: offerNegotiationId,
      offerPayload: offerPayload,
      signalKey: signalKey,
    );
    if (_offerStates[signalKey] != PendingOfferState.applied &&
        _offerStates[signalKey] != PendingOfferState.processing) {
      _offerStates[signalKey] = PendingOfferState.buffered;
    }
    _diagLog(
      '[CALL_DIAG] OFFER_BUFFERED_AWAITING_ACCEPT: callId=$callId, peer=$remoteId, cid=${offerNegotiationId ?? 'none'}',
    );
  }

  void markOfferProcessedExternally(String signalKey) {
    if (signalKey.isEmpty) return;
    _processedOfferKeys.add(signalKey);
    _offerStates[signalKey] = PendingOfferState.applied;
  }

  void reset() {
    _pendingAcceptCallId = null;
    _bufferedOffers.clear();
    _offerStates.clear();
    _inFlightCallIds.clear();
    _inFlightOfferKeys.clear();
    _processedOfferKeys.clear();
  }

  static String buildOfferSignalKey(String callId, String offerSdp) {
    return '${callId}_offer_${offerSdp.hashCode}';
  }

  /// Processes an incoming Callee Offer with strict single-owner serialization.
  ///
  /// For initial callee Offers (`!isIceRestart`):
  /// - If `hasUserAccepted == false`, buffers the Offer without initializing a
  ///   PeerConnection while ringing and returns
  ///   [PendingOfferProcessOutcome.bufferedAwaitingAccept].
  /// - If `hasUserAccepted == true`, serializes execution per `(callId, signalKey)`
  ///   and marks `applied` + clears `pendingAcceptCallId` ONLY after
  ///   [executeOffer] returns `true`.
  Future<PendingOfferProcessOutcome> processIncomingOffer({
    required String callId,
    required String activeCallId,
    required String offerSdp,
    required bool isTerminated,
    required bool hasUserAccepted,
    required bool isLifecycleEligible,
    required bool isIceRestart,
    String? remoteId,
    String? offerNegotiationId,
    Map<String, dynamic>? offerPayload,
    required Future<bool> Function({
      required String signalKey,
      required bool isPendingAccept,
      required bool shouldSendAnswer,
    }) executeOffer,
  }) async {
    if (offerSdp.isEmpty) {
      return PendingOfferProcessOutcome.ignoredEmptyOffer;
    }

    if (isTerminated) {
      _diagLog(
        '[CALL_DIAG] OFFER_IGNORED_TERMINATED: callId=$callId, activeCallId=$activeCallId',
      );
      return PendingOfferProcessOutcome.ignoredTerminated;
    }

    if (activeCallId.isEmpty || callId != activeCallId) {
      _diagLog(
        '[CALL_DIAG] OFFER_IGNORED_STALE_CALL: callId=$callId, activeCallId=$activeCallId',
      );
      return PendingOfferProcessOutcome.ignoredStaleCall;
    }

    final signalKey = buildOfferSignalKey(callId, offerSdp);

    // Always preserve the latest valid non-empty initial Offer for this callId
    // so subsequent DB updates without an Offer cannot erase it.
    if (!isIceRestart && remoteId != null && remoteId.isNotEmpty) {
      bufferIncomingOffer(
        callId: callId,
        remoteId: remoteId,
        offerSdp: offerSdp,
        offerNegotiationId: offerNegotiationId,
        offerPayload: offerPayload,
      );
    }

    if (_processedOfferKeys.contains(signalKey)) {
      return PendingOfferProcessOutcome.ignoredAlreadyProcessed;
    }

    // [PHASE 03.26A.3]: Never create the initial callee PeerConnection while
    // ringing (before user acceptance). Keep Offer buffered for acceptCall().
    if (!isIceRestart && !hasUserAccepted) {
      return PendingOfferProcessOutcome.bufferedAwaitingAccept;
    }

    if (_inFlightOfferKeys.contains(signalKey) ||
        (!isIceRestart && _inFlightCallIds.contains(callId))) {
      _diagLog(
        '[CALL_DIAG] OFFER_DUPLICATE_IN_FLIGHT_SUPPRESSED: callId=$callId',
      );
      return PendingOfferProcessOutcome.ignoredDuplicateInFlight;
    }

    final isPendingAccept = _pendingAcceptCallId == callId && hasUserAccepted;
    if (!isLifecycleEligible && !isIceRestart && !isPendingAccept) {
      return PendingOfferProcessOutcome.ignoredNotEligible;
    }

    final shouldSendAnswer = isPendingAccept || hasUserAccepted;
    _inFlightOfferKeys.add(signalKey);
    if (!isIceRestart) {
      _inFlightCallIds.add(callId);
    }
    _offerStates[signalKey] = PendingOfferState.processing;

    if (isPendingAccept) {
      _diagLog(
        '[CALL_DIAG] OFFER_RECEIVED_AFTER_PENDING_ACCEPT: callId=$callId',
      );
    }

    try {
      final applied = await executeOffer(
        signalKey: signalKey,
        isPendingAccept: isPendingAccept,
        shouldSendAnswer: shouldSendAnswer,
      );

      if (!applied) {
        _offerStates[signalKey] = PendingOfferState.failed;
        return PendingOfferProcessOutcome.ignoredNotEligible;
      }

      // Mark applied and clear pending-accept ONLY after Offer handling succeeded.
      _processedOfferKeys.add(signalKey);
      _offerStates[signalKey] = PendingOfferState.applied;
      if (!isIceRestart && _bufferedOffers[callId]?.signalKey == signalKey) {
        _bufferedOffers.remove(callId);
      }
      if (isPendingAccept && _pendingAcceptCallId == callId) {
        _pendingAcceptCallId = null;
      }

      if (isPendingAccept) {
        _diagLog(
          '[CALL_DIAG] PENDING_ACCEPT_OFFER_COMPLETED: callId=$callId',
        );
      }

      return PendingOfferProcessOutcome.processed;
    } catch (e) {
      _offerStates[signalKey] = PendingOfferState.failed;
      _diagLog(
        '[CALL_DIAG] OFFER_PROCESSING_FAILED: callId=$callId, pendingAccept=$isPendingAccept, error=${_sanitizeError(e)}',
      );
      return PendingOfferProcessOutcome.failed;
    } finally {
      _inFlightOfferKeys.remove(signalKey);
      if (!isIceRestart) {
        _inFlightCallIds.remove(callId);
      }
    }
  }

  static String _sanitizeError(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length <= 160) return text;
    return '${text.substring(0, 160)}...';
  }
}
