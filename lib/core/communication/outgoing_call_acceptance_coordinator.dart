import 'dart:async';

import '../utils/call_diag_logger.dart';

/// Outcome of attempting to trigger the outgoing call acceptance lifecycle.
enum OutgoingAcceptanceOutcome {
  /// Acceptance was executed for the active outgoing call.
  accepted,

  /// Acceptance was already executed or is currently in-flight for this call.
  alreadyAccepted,

  /// Rejected because `callId` was empty or did not match the active outgoing call.
  rejectedStaleCallId,

  /// Rejected because this call is already in a terminal state.
  rejectedTerminal,

  /// Rejected because no handler is currently bound.
  rejectedNoHandler,
}

/// Result returned by [OutgoingCallAcceptanceCoordinator.notifyAccepted].
class OutgoingAcceptanceResult {
  final OutgoingAcceptanceOutcome outcome;
  final String callId;
  final String source;

  const OutgoingAcceptanceResult({
    required this.outcome,
    required this.callId,
    required this.source,
  });

  bool get didExecute => outcome == OutgoingAcceptanceOutcome.accepted;
}

/// Callback signature invoked once per accepted outgoing call.
typedef OutgoingAcceptanceHandler = Future<void> Function(
  Object session, {
  required String source,
});

/// [PHASE 03.27] Shared, authoritative, idempotent coordinator for outgoing
/// call acceptance across all discovery paths:
/// - Realtime `watchUserCalls` / `watchCall`
/// - Database fallback polling (`AnswerFallbackPollingCoordinator`)
/// - Successful remote Answer application when call state confirms acceptance
///
/// Design invariants:
/// - Enforces single-execution idempotency per `callId` (even under simultaneous
///   Realtime and DB fallback arrivals).
/// - Strictly validates `callId` against the currently active outgoing call so
///   stale acceptance events can never stop another call's ringtone or mutate
///   a newer call's state.
/// - Prevents late acceptance events from overwriting a terminal call state.
/// - Decouples `CommunicationController` from `CallManager` without introducing
///   direct singleton calls between them.
class OutgoingCallAcceptanceCoordinator {
  final void Function(String line) _log;

  String? _activeOutgoingCallId;
  final Set<String> _acceptedCallIds = <String>{};
  final Set<String> _inFlightCallIds = <String>{};
  final Set<String> _terminalCallIds = <String>{};
  OutgoingAcceptanceHandler? _handler;

  OutgoingCallAcceptanceCoordinator({
    void Function(String line)? diagLog,
  }) : _log = diagLog ?? CallDiagLogger.log;

  String? get activeOutgoingCallId => _activeOutgoingCallId;
  bool get hasBoundHandler => _handler != null;

  bool isAccepted(String callId) => _acceptedCallIds.contains(callId);
  bool isTerminal(String callId) => _terminalCallIds.contains(callId);

  /// Binds the authoritative lifecycle handler (owned by `CallManager`).
  void bindHandler(OutgoingAcceptanceHandler handler) {
    _handler = handler;
  }

  /// Unbinds the lifecycle handler during teardown.
  void unbindHandler() {
    _handler = null;
  }

  /// Registers a newly initiated outgoing call as the sole active outgoing
  /// target eligible for acceptance.
  void registerOutgoingCall(String callId) {
    if (callId.isEmpty) return;
    _activeOutgoingCallId = callId;
    _acceptedCallIds.remove(callId);
    _inFlightCallIds.remove(callId);
    _terminalCallIds.remove(callId);
  }

  /// Marks [callId] as terminal so late acceptance events cannot resurrect or
  /// overwrite it, and clears active outgoing ownership if it matches.
  void markTerminal(String callId) {
    if (callId.isEmpty) return;
    _terminalCallIds.add(callId);
    _inFlightCallIds.remove(callId);
    if (_activeOutgoingCallId == callId) {
      _activeOutgoingCallId = null;
    }
  }

  /// Coordinates an outgoing acceptance event discovered from [source].
  ///
  /// Guarantees that the bound handler executes at most once for the active
  /// outgoing [callId].
  Future<OutgoingAcceptanceResult> notifyAccepted({
    required String callId,
    required String source,
    required Object session,
  }) async {
    if (callId.isEmpty) {
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=empty, source=$source, outcome=rejected_stale_call_id',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.rejectedStaleCallId,
        callId: callId,
        source: source,
      );
    }

    if (_terminalCallIds.contains(callId)) {
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=$callId, source=$source, outcome=rejected_terminal',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.rejectedTerminal,
        callId: callId,
        source: source,
      );
    }

    if (_activeOutgoingCallId == null || _activeOutgoingCallId != callId) {
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=$callId, activeCallId=${_activeOutgoingCallId ?? 'none'}, source=$source, outcome=rejected_stale_call_id',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.rejectedStaleCallId,
        callId: callId,
        source: source,
      );
    }

    if (_acceptedCallIds.contains(callId) ||
        _inFlightCallIds.contains(callId)) {
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=$callId, source=$source, outcome=already_accepted',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.alreadyAccepted,
        callId: callId,
        source: source,
      );
    }

    final handler = _handler;
    if (handler == null) {
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=$callId, source=$source, outcome=rejected_no_handler',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.rejectedNoHandler,
        callId: callId,
        source: source,
      );
    }

    _inFlightCallIds.add(callId);
    try {
      await handler(session, source: source);
      if (!_terminalCallIds.contains(callId)) {
        _acceptedCallIds.add(callId);
      }
      _log(
        '[CALL_DIAG] OUTGOING_ACCEPTANCE_COORDINATED: callId=$callId, source=$source, outcome=accepted',
      );
      return OutgoingAcceptanceResult(
        outcome: OutgoingAcceptanceOutcome.accepted,
        callId: callId,
        source: source,
      );
    } finally {
      _inFlightCallIds.remove(callId);
    }
  }

  /// Clears active state (used in tests or full logout reset).
  void reset() {
    _activeOutgoingCallId = null;
    _acceptedCallIds.clear();
    _inFlightCallIds.clear();
    _terminalCallIds.clear();
  }
}
