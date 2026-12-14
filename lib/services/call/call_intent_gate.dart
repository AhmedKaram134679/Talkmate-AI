import 'dart:collection';
import 'package:talkmate_ai/data/models/call_model.dart';

/// Normalized native Android call intent payload.
class CallIntentPayload {
  final String callId;
  final String otherId;
  final String? callerName;
  final bool isIncoming;
  final bool isVideo;
  final String route;
  final String action;
  final String eventId;

  const CallIntentPayload({
    required this.callId,
    required this.otherId,
    this.callerName,
    required this.isIncoming,
    required this.isVideo,
    required this.route,
    required this.action,
    required this.eventId,
  });

  /// Parses and validates a raw MethodChannel payload.
  /// Returns null when required identity fields (`callId`, `otherId`) are missing.
  static CallIntentPayload? tryParse(Map<dynamic, dynamic>? raw) {
    if (raw == null) return null;

    final callId = (raw['callId'] as String?)?.trim() ?? '';
    final otherId = (raw['otherId'] as String?)?.trim() ?? '';
    if (callId.isEmpty || otherId.isEmpty) {
      return null;
    }

    final rawAction = (raw['action'] as String?)?.trim() ?? '';
    final action = rawAction.isNotEmpty ? rawAction : 'open';

    final rawRoute = (raw['route'] as String?)?.trim() ?? '';
    final route = rawRoute.isNotEmpty ? rawRoute : '/call_ringing';

    final rawEventId = (raw['eventId'] as String?)?.trim() ?? '';
    final eventId = rawEventId.isNotEmpty ? rawEventId : '$callId:$action';

    return CallIntentPayload(
      callId: callId,
      otherId: otherId,
      callerName: (raw['callerName'] as String?)?.trim(),
      isIncoming: raw['isIncoming'] == true,
      isVideo: raw['isVideo'] == true,
      route: route,
      action: action,
      eventId: eventId,
    );
  }
}

enum CallIntentOutcome {
  noIntent,
  skippedInFlight,
  invalidPayload,
  duplicateEvent,
  blockedByActiveSession,
  duplicateActiveCall,
  ignoredNonRinging,
  validationFailed,
  alreadyOnRoute,
  navigated,
  accepted,
}

class CallIntentProcessResult {
  final CallIntentOutcome outcome;
  final String? callId;
  final String? pendingActionHandled;

  const CallIntentProcessResult(
    this.outcome, {
    this.callId,
    this.pendingActionHandled,
  });
}

/// Validates, deduplicates, and protects active call sessions when processing
/// Android native call intents and notification actions.
class CallIntentGate {
  static const int _maxTrackedEvents = 64;

  bool _isChecking = false;
  final Queue<String> _eventOrder = Queue<String>();
  final Set<String> _consumedEventIds = <String>{};

  bool get isChecking => _isChecking;

  void _markConsumed(String eventId) {
    if (_consumedEventIds.add(eventId)) {
      _eventOrder.addLast(eventId);
      while (_eventOrder.length > _maxTrackedEvents) {
        final oldest = _eventOrder.removeFirst();
        _consumedEventIds.remove(oldest);
      }
    }
  }

  Future<void> _acknowledge(
    Future<void> Function(String? eventId) clearCallIntent,
    String? eventId,
  ) async {
    try {
      await clearCallIntent(eventId);
    } catch (_) {}
  }

  Future<CallIntentProcessResult> process({
    required Future<Map<dynamic, dynamic>?> Function() fetchPendingAction,
    required Future<Map<dynamic, dynamic>?> Function() fetchCallIntent,
    required Future<void> Function(String? eventId) clearCallIntent,
    required Future<CallStatus?> Function(String callId) fetchCallStatus,
    required String? Function() getActiveCallId,
    required CallStatus? Function() getActiveCallStatus,
    required String Function() getCurrentRoute,
    required Future<void> Function(String route, Map<String, dynamic> arguments)
        onNavigate,
    required Future<void> Function(String callId) onAcceptCall,
    required Future<void> Function(String callId) onDeclineCall,
    required Future<void> Function(String callId) onEndCall,
  }) async {
    if (_isChecking) {
      return const CallIntentProcessResult(CallIntentOutcome.skippedInFlight);
    }

    _isChecking = true;
    String? pendingActionHandled;

    try {
      // 1. Process pending native notification action (Decline / End) with exact callId identity.
      final pendingAction = await fetchPendingAction();
      if (pendingAction != null) {
        final action = (pendingAction['action'] as String?)?.trim() ?? '';
        final actionCallId = (pendingAction['callId'] as String?)?.trim() ?? '';
        if (actionCallId.isNotEmpty) {
          final activeId = getActiveCallId();
          final activeStatus = getActiveCallStatus();
          final hasActiveSession = activeId != null &&
              activeStatus != null &&
              !activeStatus.isTerminal;

          // Never let a stale or mismatched action terminate a different active call.
          if (!hasActiveSession || activeId == actionCallId) {
            if (action == 'decline') {
              await onDeclineCall(actionCallId);
              pendingActionHandled = 'decline:$actionCallId';
            } else if (action == 'end') {
              await onEndCall(actionCallId);
              pendingActionHandled = 'end:$actionCallId';
            }
          }
        }
      }

      // 2. Fetch native call intent without clearing it prematurely.
      // Acknowledge only after validation/classification reaches a definitive outcome.
      final rawIntent = await fetchCallIntent();
      if (rawIntent == null) {
        return CallIntentProcessResult(
          CallIntentOutcome.noIntent,
          pendingActionHandled: pendingActionHandled,
        );
      }

      final payload = CallIntentPayload.tryParse(rawIntent);
      if (payload == null) {
        await _acknowledge(
          clearCallIntent,
          (rawIntent['eventId'] as String?)?.trim(),
        );
        return CallIntentProcessResult(
          CallIntentOutcome.invalidPayload,
          pendingActionHandled: pendingActionHandled,
        );
      }

      if (_consumedEventIds.contains(payload.eventId)) {
        await _acknowledge(clearCallIntent, payload.eventId);
        return CallIntentProcessResult(
          CallIntentOutcome.duplicateEvent,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      // 3. Protect any existing non-terminal call session.
      final activeId = getActiveCallId();
      final activeStatus = getActiveCallStatus();
      final hasActiveSession = activeId != null &&
          activeStatus != null &&
          !activeStatus.isTerminal;

      if (hasActiveSession && activeId != payload.callId) {
        _markConsumed(payload.eventId);
        await _acknowledge(clearCallIntent, payload.eventId);
        return CallIntentProcessResult(
          CallIntentOutcome.blockedByActiveSession,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      if (hasActiveSession && activeId == payload.callId) {
        // Only allow an explicit notification Accept while the current session is still ringing.
        if (payload.action == 'accept' && activeStatus == CallStatus.ringing) {
          CallStatus? remoteStatus;
          try {
            remoteStatus = await fetchCallStatus(payload.callId);
          } catch (_) {
            // Retain native pending event so transient validation failures remain retryable.
            return CallIntentProcessResult(
              CallIntentOutcome.validationFailed,
              callId: payload.callId,
              pendingActionHandled: pendingActionHandled,
            );
          }

          if (remoteStatus != CallStatus.ringing) {
            _markConsumed(payload.eventId);
            await _acknowledge(clearCallIntent, payload.eventId);
            return CallIntentProcessResult(
              CallIntentOutcome.ignoredNonRinging,
              callId: payload.callId,
              pendingActionHandled: pendingActionHandled,
            );
          }

          _markConsumed(payload.eventId);
          await _acknowledge(clearCallIntent, payload.eventId);
          await onAcceptCall(payload.callId);
          return CallIntentProcessResult(
            CallIntentOutcome.accepted,
            callId: payload.callId,
            pendingActionHandled: pendingActionHandled,
          );
        }

        _markConsumed(payload.eventId);
        await _acknowledge(clearCallIntent, payload.eventId);
        return CallIntentProcessResult(
          CallIntentOutcome.duplicateActiveCall,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      // 4. Startup gate: strictly allow only CallStatus.ringing (never accepted/ongoing/terminal).
      CallStatus? remoteStatus;
      try {
        remoteStatus = await fetchCallStatus(payload.callId);
      } catch (_) {
        // Retain native pending event so transient validation failures remain retryable.
        return CallIntentProcessResult(
          CallIntentOutcome.validationFailed,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      if (remoteStatus != CallStatus.ringing) {
        _markConsumed(payload.eventId);
        await _acknowledge(clearCallIntent, payload.eventId);
        return CallIntentProcessResult(
          CallIntentOutcome.ignoredNonRinging,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      // 5. Dispatch validated ringing intent.
      if (payload.action == 'accept') {
        _markConsumed(payload.eventId);
        await _acknowledge(clearCallIntent, payload.eventId);
        await onAcceptCall(payload.callId);
        return CallIntentProcessResult(
          CallIntentOutcome.accepted,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      if (getCurrentRoute() == payload.route) {
        _markConsumed(payload.eventId);
        await _acknowledge(clearCallIntent, payload.eventId);
        return CallIntentProcessResult(
          CallIntentOutcome.alreadyOnRoute,
          callId: payload.callId,
          pendingActionHandled: pendingActionHandled,
        );
      }

      _markConsumed(payload.eventId);
      await _acknowledge(clearCallIntent, payload.eventId);
      await onNavigate(payload.route, {
        'callId': payload.callId,
        'otherId': payload.otherId,
        'isIncoming': payload.isIncoming,
        'isVideo': payload.isVideo,
      });

      return CallIntentProcessResult(
        CallIntentOutcome.navigated,
        callId: payload.callId,
        pendingActionHandled: pendingActionHandled,
      );
    } finally {
      _isChecking = false;
    }
  }
}
