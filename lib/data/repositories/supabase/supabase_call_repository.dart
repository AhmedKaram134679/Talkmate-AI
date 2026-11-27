import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_call_repository.dart';

class SupabaseCallRepository implements ICallRepository {
  SupabaseCallRepository();

  final _client = Supabase.instance.client;

  /// Helper to strictly validate a required UUID parameter before calling PostgREST.
  void _assertValidUUID(String id, String fieldName) {
    if (!CallDiagLogger.isUUID(id)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_REJECTED: field=$fieldName, value="$id"');
      throw ArgumentError('Invalid UUID format for $fieldName: "$id"');
    }
  }

  // [Stage R22.5]: Resilience Helper
  Future<T> _retry<T>(Future<T> Function() action,
      {int maxAttempts = 3}) async {
    int attempts = 0;
    while (true) {
      try {
        attempts++;
        return await action();
      } catch (e) {
        if (e is ArgumentError) rethrow; // Do not retry validation failures
        if (attempts >= maxAttempts) rethrow;
        final bool isConnError = e.toString().contains('Connection closed') ||
            e.toString().contains('Connection terminated') ||
            e.toString().contains('Connection reset');
        if (!isConnError) rethrow;

        debugPrint(
            '⚠️ SupabaseRepo: Retrying request (Attempt $attempts/$maxAttempts) due to: $e');
        await Future.delayed(Duration(milliseconds: 500 * attempts));
      }
    }
  }

  @override
  Future<CallSession> createCall({
    required String senderId,
    required String receiverId,
    bool isVideo = false,
    DateTime? createdAt,
    Map<String, dynamic>? metadata,
  }) async {
    final cleanSender = senderId.trim();
    final cleanReceiver = receiverId.trim();
    _assertValidUUID(cleanSender, 'senderId');
    _assertValidUUID(cleanReceiver, 'receiverId');

    return _retry(() async {
      final now = createdAt ?? DateTime.now();
      final response = await _client
          .from('calls')
          .insert({
            'caller_id': cleanSender,
            'receiver_id': cleanReceiver,
            'type': isVideo ? 'video' : 'audio',
            'status': CallStatus.ringing.name,
            'created_at': now.toIso8601String(),
          })
          .select('id, caller_id, receiver_id, type, status, created_at')
          .single();

      return CallSession.fromJson(response, response['id'].toString());
    });
  }

  @override
  Stream<CallSession?> watchById(String callId) {
    final cleanCallId = callId.trim();
    if (!CallDiagLogger.isUUID(cleanCallId)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_WATCH_REJECTED: callId="$callId"');
      return Stream.value(null);
    }
    return _client
        .from('calls')
        .stream(primaryKey: ['id'])
        .eq('id', cleanCallId)
        .map((list) => list.isNotEmpty
            ? CallSession.fromJson(list.first, list.first['id'].toString())
            : null);
  }

  @override
  Future<CallSession?> getById(String callId) async {
    final cleanCallId = callId.trim();
    if (!CallDiagLogger.isUUID(cleanCallId)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_GET_REJECTED: callId="$callId"');
      return null;
    }
    final response =
        await _client.from('calls').select().eq('id', cleanCallId).maybeSingle();
    if (response == null) return null;
    return CallSession.fromJson(response, response['id'].toString());
  }

  @override
  Future<void> updateStatus(String callId, CallStatus status) async {
    final cleanCallId = callId.trim();
    _assertValidUUID(cleanCallId, 'callId');

    await _retry(() async {
      // 1. Concurrency-safe & idempotent check:
      // If the call is already in a terminal state, don't revert or double-update.
      final current = await getById(cleanCallId);
      if (current != null && current.status.isTerminal) {
        debugPrint(
            'SupabaseCallRepository: Call $cleanCallId is already in terminal state (${current.status.name}), skipping update to ${status.name}.');
        return;
      }

      final Map<String, dynamic> data = {
        'status': status.name,
      };

      if (status == CallStatus.ongoing) {
        data['started_at'] = DateTime.now().toIso8601String();
      } else if (status.isTerminal) {
        data['ended_at'] = DateTime.now().toIso8601String();
      }

      await _client.from('calls').update(data).eq('id', cleanCallId);
    });
  }

  @override
  Future<void> updateMetadata(
      String callId, Map<String, dynamic> metadata) async {
    final cleanCallId = callId.trim();
    _assertValidUUID(cleanCallId, 'callId');

    await _retry(() async {
      await _client.from('calls').update(metadata).eq('id', cleanCallId);
    });
  }

  @override
  Stream<List<CallSession>> watchUserCalls(String userId, {int limit = 50}) {
    final cleanUserId = userId.trim();
    if (!CallDiagLogger.isUUID(cleanUserId)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_WATCH_USER_REJECTED: userId="$userId"');
      return Stream.value(<CallSession>[]);
    }
    // Native Supabase stream is more robust for error propagation
    return _client
        .from('calls')
        .stream(primaryKey: ['id'])
        .order('created_at', ascending: false)
        .limit(limit * 2) // Over-fetch to allow for local filtering
        .map((list) {
          final filtered = list
              .where((item) =>
                  (item['sender_id'] ?? item['caller_id']) == cleanUserId ||
                  (item['receiver_id'] ?? item['callee_id']) == cleanUserId)
              .map((json) => CallSession.fromJson(json, json['id'].toString()))
              .take(limit)
              .toList();
          return filtered;
        });
  }

  @override
  Future<void> setOffer(String callId, String sdp,
      {Map<String, dynamic>? extra}) async {
    final cleanCallId = callId.trim();
    _assertValidUUID(cleanCallId, 'callId');

    await _retry(() async {
      final Map<String, dynamic> offerData = {'type': 'offer', 'sdp': sdp};
      if (extra != null) {
        offerData.addAll(extra);
      }

      await _client.from('calls').update({
        'offer': offerData,
      }).eq('id', cleanCallId);
    });
  }

  @override
  Future<void> setAnswer(String callId, String sdp,
      {Map<String, dynamic>? extra}) async {
    final cleanCallId = callId.trim();
    _assertValidUUID(cleanCallId, 'callId');

    await _retry(() async {
      final Map<String, dynamic> answerData = {'type': 'answer', 'sdp': sdp};
      if (extra != null) {
        answerData.addAll(extra);
      }
      await _client.from('calls').update({
        'answer': answerData,
      }).eq('id', cleanCallId);
    });
  }

  @override
  Future<void> addCandidate(
      String callId, Map<String, dynamic> candidateData) async {
    final cleanCallId = callId.trim();
    if (!CallDiagLogger.isUUID(cleanCallId)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_ADD_CANDIDATE_SKIPPED: callId="$callId"');
      return;
    }
    // Candidates are high volume. We use a shorter retry and non-blocking failure
    try {
      await _retry(() async {
        await _client.rpc('fn_add_call_candidate', params: {
          'p_call_id': cleanCallId,
          'p_candidate': candidateData,
        });
      }, maxAttempts: 2);
    } catch (e) {
      debugPrint('⚠️ SupabaseRepo: Candidate sync failed after retries: $e');
    }
  }

  @override
  Future<void> clearGhostCalls(String userId) async {
    final cleanUserId = userId.trim();
    if (!CallDiagLogger.isUUID(cleanUserId)) {
      CallDiagLogger.log('[CALL_DIAG] INVALID_UUID_CLEAR_GHOST_SKIPPED: userId="$userId"');
      return;
    }
    await _retry(() async {
      final now = DateTime.now().toIso8601String();
      // End calls where user is caller
      await _client
          .from('calls')
          .update({'status': CallStatus.ended.name, 'ended_at': now})
          .eq('caller_id', cleanUserId)
          .inFilter(
              'status', [CallStatus.ringing.name, CallStatus.ongoing.name]);

      // End calls where user is receiver
      await _client
          .from('calls')
          .update({'status': CallStatus.missed.name, 'ended_at': now})
          .eq('receiver_id', cleanUserId)
          .inFilter(
              'status', [CallStatus.ringing.name, CallStatus.ongoing.name]);
    });
  }
}
