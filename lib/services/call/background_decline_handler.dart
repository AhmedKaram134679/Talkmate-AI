import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/config/app_config.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

enum BackgroundDeclineOutcome {
  confirmedRejected,
  alreadyTerminal,
  unauthorized,
  sessionUnavailable,
  networkFailure,
  initializationFailure,
  executionTimeout,
  invalidCall,
  unexpectedFailure,
}

bool shouldAcknowledgeBackgroundDecline(BackgroundDeclineOutcome outcome) {
  return outcome == BackgroundDeclineOutcome.confirmedRejected ||
      outcome == BackgroundDeclineOutcome.alreadyTerminal ||
      outcome == BackgroundDeclineOutcome.unauthorized;
}

/// Executes an authenticated, atomic conditional rejection (`status = rejected`
/// where `id = callId AND receiver_id = userId AND status = ringing`).
class BackgroundDeclineExecutor {
  final String? Function() getAuthenticatedUserId;
  final Future<List<Map<String, dynamic>>> Function(
    String callId,
    String userId,
  ) conditionalRejectCall;
  final Future<String?> Function(String callId)? fetchCallStatus;
  final void Function(String message)? logger;

  BackgroundDeclineExecutor({
    required this.getAuthenticatedUserId,
    required this.conditionalRejectCall,
    this.fetchCallStatus,
    this.logger,
  });

  void _log(String message) {
    (logger ?? CallDiagLogger.log)(message);
  }

  Future<BackgroundDeclineOutcome> execute(String? rawCallId) async {
    final callId = rawCallId?.trim() ?? '';
    if (callId.isEmpty || callId == 'unknown') {
      return BackgroundDeclineOutcome.invalidCall;
    }

    _log('CALL_DIAG: [ANDROID] BG_DECLINE_EXECUTION_STARTED | callId: $callId');

    final userId = getAuthenticatedUserId()?.trim() ?? '';
    if (userId.isEmpty) {
      _log(
          'CALL_DIAG: [ANDROID] BG_DECLINE_RETRY_REQUIRED | callId: $callId | reason: session_unavailable');
      return BackgroundDeclineOutcome.sessionUnavailable;
    }

    _log('CALL_DIAG: [ANDROID] BG_DECLINE_SESSION_RESTORED | callId: $callId');

    try {
      final updatedRows = await conditionalRejectCall(callId, userId);
      if (updatedRows.isNotEmpty) {
        _log(
            'CALL_DIAG: [ANDROID] BG_DECLINE_EXECUTION_CONFIRMED | callId: $callId | outcome: rejected');
        return BackgroundDeclineOutcome.confirmedRejected;
      }

      if (fetchCallStatus != null) {
        final status = await fetchCallStatus!(callId);
        if (status != null && status != 'ringing') {
          _log(
              'CALL_DIAG: [ANDROID] BG_DECLINE_ALREADY_TERMINAL | callId: $callId | status: $status');
          return BackgroundDeclineOutcome.alreadyTerminal;
        }
      }

      _log(
          'CALL_DIAG: [ANDROID] BG_DECLINE_ALREADY_TERMINAL | callId: $callId | outcome: unauthorized_or_missing');
      return BackgroundDeclineOutcome.unauthorized;
    } catch (e) {
      _log(
          'CALL_DIAG: [ANDROID] BG_DECLINE_RETRY_REQUIRED | callId: $callId | error: ${e.runtimeType}');
      return BackgroundDeclineOutcome.networkFailure;
    }
  }
}

@pragma('vm:entry-point')
Future<void> backgroundDeclineMain() async {
  WidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.example.talkmate_ai/background_decline');
  String? callId;
  var outcome = BackgroundDeclineOutcome.unexpectedFailure;

  try {
    final action = await channel.invokeMapMethod<String, dynamic>(
      'getPendingDecline',
    );
    callId = (action?['callId'] as String?)?.trim();
    if (callId == null || callId.isEmpty) {
      outcome = BackgroundDeclineOutcome.invalidCall;
    } else {
      try {
        await Supabase.initialize(
          url: AppConfig.supabaseUrl,
          anonKey: AppConfig.supabaseAnonKey,
        );
      } catch (_) {
        // Already initialized in this isolate.
      }

      final client = Supabase.instance.client;
      final executor = BackgroundDeclineExecutor(
        getAuthenticatedUserId: () => client.auth.currentUser?.id,
        conditionalRejectCall: (id, userId) async {
          final res = await client
              .from('calls')
              .update({
                'status': 'rejected',
                'ended_at': DateTime.now().toUtc().toIso8601String(),
              })
              .eq('id', id)
              .eq('receiver_id', userId)
              .eq('status', 'ringing')
              .select('id');
          return List<Map<String, dynamic>>.from(res);
        },
        fetchCallStatus: (id) async {
          final row = await client
              .from('calls')
              .select('status')
              .eq('id', id)
              .maybeSingle();
          return row?['status'] as String?;
        },
      );

      outcome = await executor.execute(callId);
    }
  } catch (e) {
    CallDiagLogger.log(
        'CALL_DIAG: [ANDROID] BG_DECLINE_RETRY_REQUIRED | callId: ${callId ?? 'unknown'} | error: ${e.runtimeType}');
    outcome = BackgroundDeclineOutcome.initializationFailure;
  }

  try {
    await channel.invokeMethod('reportDeclineResult', {
      'callId': callId ?? '',
      'outcome': outcome.name,
      'acknowledge': shouldAcknowledgeBackgroundDecline(outcome),
    });
  } catch (_) {}
}
