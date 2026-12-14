import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// Durable processing state for a mid-call signaling transaction.
enum MidCallSignalState {
  pending,
  processing,
  processed,
  failed,
  expired,
}

/// Supported mid-call signaling message types.
enum MidCallSignalType {
  offer,
  answer,
  camera,
}

/// Immutable mid-call signaling transaction record.
class MidCallSignalRecord {
  const MidCallSignalRecord({
    required this.id,
    required this.callId,
    required this.negotiationId,
    required this.senderId,
    required this.receiverId,
    required this.type,
    required this.payload,
    required this.state,
    required this.version,
    required this.createdAt,
    required this.expiresAt,
  });

  final String id;
  final String callId;
  final String negotiationId;
  final String senderId;
  final String receiverId;
  final MidCallSignalType type;
  final Map<String, dynamic> payload;
  final MidCallSignalState state;
  final int version;
  final DateTime createdAt;
  final DateTime expiresAt;

  String get dedupeKey => '$callId|$negotiationId|${type.name}|$version';

  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);

  MidCallSignalRecord copyWith({MidCallSignalState? state}) =>
      MidCallSignalRecord(
        id: id,
        callId: callId,
        negotiationId: negotiationId,
        senderId: senderId,
        receiverId: receiverId,
        type: type,
        payload: payload,
        state: state ?? this.state,
        version: version,
        createdAt: createdAt,
        expiresAt: expiresAt,
      );

  factory MidCallSignalRecord.fromJson(Map<String, dynamic> json) {
    return MidCallSignalRecord(
      id: (json['id'] ?? '').toString(),
      callId: (json['call_id'] ?? '').toString(),
      negotiationId: (json['negotiation_id'] ?? '').toString(),
      senderId: (json['sender_id'] ?? '').toString(),
      receiverId: (json['receiver_id'] ?? '').toString(),
      type: MidCallSignalType.values.firstWhere(
        (t) => t.name == json['message_type'],
        orElse: () => MidCallSignalType.offer,
      ),
      payload: Map<String, dynamic>.from(
        (json['payload'] as Map?) ?? const <String, dynamic>{},
      ),
      state: MidCallSignalState.values.firstWhere(
        (s) => s.name == json['state'],
        orElse: () => MidCallSignalState.pending,
      ),
      version: (json['version'] as num?)?.toInt() ?? 1,
      createdAt: DateTime.tryParse((json['created_at'] ?? '').toString())
              ?.toUtc() ??
          DateTime.now().toUtc(),
      expiresAt: DateTime.tryParse((json['expires_at'] ?? '').toString())
              ?.toUtc() ??
          DateTime.now().toUtc().add(const Duration(seconds: 90)),
    );
  }
}

/// Result of attempting to apply an incoming signaling transaction.
enum SignalProcessOutcome {
  applied,
  duplicateIgnored,
  expiredIgnored,
  unauthorizedIgnored,
  staleIgnored,
  glareDeferred,
  glareIgnored,
  unmatchedAnswerIgnored,
  callEndedIgnored,
  applyFailed,
}

/// Abstract durable persistence contract for mid-call signaling & camera state.
abstract class MidCallSignalStore {
  Future<MidCallSignalRecord> persistSignal({
    required String callId,
    required String negotiationId,
    required String senderId,
    required String receiverId,
    required MidCallSignalType type,
    required Map<String, dynamic> payload,
    required int version,
    Duration ttl = const Duration(seconds: 90),
  });

  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  });

  Future<void> updateSignalState({
    required String signalId,
    required MidCallSignalState state,
  });
}

/// Classification of persistence failures in `MidCallSignalingCoordinator`.
enum MidCallPersistErrorKind {
  conflictingDuplicate,
  transientTransport,
  permanentDatabaseOrAuth,
  unknownConservative,
}

/// Explicit conservative allowlist of PostgreSQL SQLSTATE codes representing
/// genuinely transient connection/availability failures suitable for Broadcast fallback.
///
/// Explicitly excluded: `57014` (query_canceled), `53*` (resource exhaustion),
/// `42501` (RLS), `23503`/`23514`/`23502` (integrity), `42P01`, and unknown codes.
const Set<String> kRetryableMidCallSqlStates = <String>{
  '08000', // connection_exception
  '08003', // connection_does_not_exist
  '08006', // connection_failure
  '57P03', // cannot_connect_now (temporary server availability)
};

/// Classifies a persistence exception conservatively so only genuinely transient
/// transport/connection errors trigger Broadcast-only degraded fallback.
MidCallPersistErrorKind classifyMidCallPersistError(Object error) {
  if (error is MidCallSignalConflictException) {
    return MidCallPersistErrorKind.conflictingDuplicate;
  }
  if (error is SocketException || error is TimeoutException) {
    return MidCallPersistErrorKind.transientTransport;
  }
  if (error is PostgrestException) {
    final code = error.code;
    if (code != null && kRetryableMidCallSqlStates.contains(code)) {
      return MidCallPersistErrorKind.transientTransport;
    }
    return MidCallPersistErrorKind.permanentDatabaseOrAuth;
  }
  return MidCallPersistErrorKind.unknownConservative;
}

/// Thrown when a `23505` unique-key conflict occurs on `call_signaling_events`
/// and the existing row is either unreadable/missing or differs in any
/// immutable field (payload, sender, receiver, version, expires_at, etc.).
class MidCallSignalConflictException implements Exception {
  MidCallSignalConflictException(this.message);
  final String message;

  @override
  String toString() => 'MidCallSignalConflictException: $message';
}

/// Deep structural JSON equality independent of map key ordering.
bool _jsonValuesEqual(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      if (!_jsonValuesEqual(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_jsonValuesEqual(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Verifies that an existing row matches all immutable fields of an attempted signal.
bool _isIdenticalImmutableSignal({
  required MidCallSignalRecord existing,
  required String callId,
  required String negotiationId,
  required String senderId,
  required String receiverId,
  required MidCallSignalType type,
  required Map<String, dynamic> payload,
  required int version,
  required DateTime expiresAtUtc,
}) {
  return existing.callId == callId &&
      existing.negotiationId == negotiationId &&
      existing.senderId == senderId &&
      existing.receiverId == receiverId &&
      existing.type == type &&
      existing.version == version &&
      existing.expiresAt.toUtc().isAtSameMomentAs(expiresAtUtc) &&
      _jsonValuesEqual(existing.payload, payload);
}

/// Supabase-backed durable store using `public.call_signaling_events`.
class SupabaseMidCallSignalStore implements MidCallSignalStore {
  SupabaseMidCallSignalStore(
    this._client, {
    DateTime Function()? clock,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> row)? insertFn,
    Future<Map<String, dynamic>?> Function({
      required String callId,
      required String negotiationId,
      required String messageType,
      required int version,
    })? fetchByConflictKeyFn,
  })  : _clock = clock ?? (() => DateTime.now().toUtc()),
        _insertFn = insertFn,
        _fetchByConflictKeyFn = fetchByConflictKeyFn;

  final SupabaseClient? _client;
  final DateTime Function() _clock;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> row)?
      _insertFn;
  final Future<Map<String, dynamic>?> Function({
    required String callId,
    required String negotiationId,
    required String messageType,
    required int version,
  })? _fetchByConflictKeyFn;
  static const String tableName = 'call_signaling_events';

  @override
  Future<MidCallSignalRecord> persistSignal({
    required String callId,
    required String negotiationId,
    required String senderId,
    required String receiverId,
    required MidCallSignalType type,
    required Map<String, dynamic> payload,
    required int version,
    Duration ttl = const Duration(seconds: 90),
  }) async {
    final now = _clock().toUtc();
    final expiresAt = now.add(ttl);
    final insertPayload = <String, dynamic>{
      'call_id': callId,
      'negotiation_id': negotiationId,
      'sender_id': senderId,
      'receiver_id': receiverId,
      'message_type': type.name,
      'payload': payload,
      'state': MidCallSignalState.pending.name,
      'version': version,
      'expires_at': expiresAt.toIso8601String(),
    };

    try {
      final Map<String, dynamic> row;
      if (_insertFn != null) {
        row = await _insertFn(insertPayload);
      } else {
        row = await _client!
            .from(tableName)
            .insert(insertPayload)
            .select()
            .single();
      }
      return MidCallSignalRecord.fromJson(row);
    } on PostgrestException catch (e) {
      if (e.code != '23505') rethrow;

      final Map<String, dynamic>? existingRow;
      if (_fetchByConflictKeyFn != null) {
        existingRow = await _fetchByConflictKeyFn(
          callId: callId,
          negotiationId: negotiationId,
          messageType: type.name,
          version: version,
        );
      } else {
        existingRow = await _client!
            .from(tableName)
            .select()
            .eq('call_id', callId)
            .eq('negotiation_id', negotiationId)
            .eq('message_type', type.name)
            .eq('version', version)
            .maybeSingle();
      }

      if (existingRow == null) {
        throw MidCallSignalConflictException(
          '23505 conflict on ($callId, $negotiationId, ${type.name}, v$version) '
          'but existing row was not visible or missing',
        );
      }

      final existing = MidCallSignalRecord.fromJson(existingRow);
      final isIdentical = _isIdenticalImmutableSignal(
        existing: existing,
        callId: callId,
        negotiationId: negotiationId,
        senderId: senderId,
        receiverId: receiverId,
        type: type,
        payload: payload,
        version: version,
        expiresAtUtc: expiresAt,
      );

      if (!isIdentical) {
        throw MidCallSignalConflictException(
          '23505 conflict on ($callId, $negotiationId, ${type.name}, v$version) '
          'with non-identical immutable fields',
        );
      }
      return existing;
    }
  }

  @override
  Future<List<MidCallSignalRecord>> fetchPendingSignals({
    required String callId,
    required String receiverId,
  }) async {
    final rows = await _client!
        .from(tableName)
        .select()
        .eq('call_id', callId)
        .eq('receiver_id', receiverId)
        .inFilter('state', <String>[
          MidCallSignalState.pending.name,
          MidCallSignalState.failed.name,
        ])
        .order('created_at', ascending: true);
    return (rows as List<dynamic>)
        .map((r) => MidCallSignalRecord.fromJson(Map<String, dynamic>.from(r as Map)))
        .toList();
  }

  @override
  Future<void> updateSignalState({
    required String signalId,
    required MidCallSignalState state,
  }) async {
    final update = <String, dynamic>{'state': state.name};
    if (state == MidCallSignalState.processed) {
      update['processed_at'] = _clock().toUtc().toIso8601String();
    }
    await _client!.from(tableName).update(update).eq('id', signalId);
  }
}

/// J-B-R32 Per-Call Hybrid Signaling Coordinator (Realtime Fast Path + Durable DB Recovery).
///
/// Guarantees:
/// - Realtime remains the low-latency fast path.
/// - Every mid-call offer, answer, and camera state is persisted durably.
/// - Per-peer serialized negotiation prevents overlapping SDP state mutations.
/// - Deterministic glare resolution (lexicographic polite/impolite peer role).
/// - Bounded exponential backoff recovery with single-flight guard & full cleanup.
/// - Explicit `processed` acknowledgment ONLY after `setRemoteDescription()` succeeds.
class MidCallSignalingCoordinator {
  MidCallSignalingCoordinator({
    required this.callId,
    required this.localUserId,
    required this.authorizedPeerIds,
    required this.store,
    required this.sendBroadcast,
    required this.getSignalingState,
    required this.applyRemoteOffer,
    required this.applyRemoteAnswer,
    required this.onRemoteCameraStateChanged,
    DateTime Function()? clock,
    this.maxRecoveryAttempts = 6,
    this.baseBackoff = const Duration(seconds: 1),
    this.activeReconciliationInterval = const Duration(seconds: 15),
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final String callId;
  final String localUserId;
  final Set<String> authorizedPeerIds;
  final MidCallSignalStore store;
  final Future<void> Function(MidCallSignalRecord record) sendBroadcast;
  final webrtc.RTCSignalingState Function(String peerId) getSignalingState;
  final Future<String?> Function(String peerId, String sdp, String negotiationId)
      applyRemoteOffer;
  final Future<void> Function(String peerId, String sdp, String negotiationId)
      applyRemoteAnswer;
  final void Function(String peerId, bool isVideoOn, int version)
      onRemoteCameraStateChanged;
  final DateTime Function() _clock;
  final int maxRecoveryAttempts;
  final Duration baseBackoff;
  final Duration activeReconciliationInterval;

  bool _disposed = false;
  bool _isRecovering = false;
  int _recoveryAttempt = 0;
  Timer? _recoveryTimer;
  Timer? _activeReconciliationTimer;

  bool get isActiveReconciliationRunning =>
      _activeReconciliationTimer?.isActive ?? false;

  int _localOfferVersion = 0;
  int _localCameraVersion = 0;
  bool? _lastPublishedCameraState;

  final Set<String> _processedKeys = <String>{};
  final Map<String, String> _outstandingLocalOfferCidByPeer = <String, String>{};
  final Map<String, int> _latestAppliedOfferVersionByPeer = <String, int>{};
  final Map<String, int> _latestCameraVersionByPeer = <String, int>{};
  final Map<String, Future<void>> _peerSerialQueue = <String, Future<void>>{};

  bool get isDisposed => _disposed;
  bool get isRecovering => _isRecovering;
  int get recoveryAttemptCount => _recoveryAttempt;
  String? outstandingOfferForPeer(String peerId) =>
      _outstandingLocalOfferCidByPeer[peerId];

  /// Persists durably and dispatches via Realtime Broadcast with strict error classification.
  ///
  /// - `conflictingDuplicate` / `permanentDatabaseOrAuth` / `unknownConservative`:
  ///   logs permanent failure and rethrows immediately (NO Broadcast fallback).
  /// - `transientTransport`: logs `MID_CALL_PERSIST_DEGRADED` and attempts Broadcast;
  ///   if Broadcast also fails, logs `MID_CALL_SIGNAL_TOTAL_FAILURE` and rethrows.
  Future<MidCallSignalRecord> _persistAndBroadcast({
    required String receiverId,
    required String negotiationId,
    required MidCallSignalType type,
    required Map<String, dynamic> payload,
    required int version,
  }) async {
    final now = _clock().toUtc();
    MidCallSignalRecord? persisted;
    Object? persistError;
    StackTrace? persistStack;

    try {
      persisted = await store.persistSignal(
        callId: callId,
        negotiationId: negotiationId,
        senderId: localUserId,
        receiverId: receiverId,
        type: type,
        payload: payload,
        version: version,
      );
    } catch (e, st) {
      final kind = classifyMidCallPersistError(e);
      if (kind != MidCallPersistErrorKind.transientTransport) {
        final sqlState = e is PostgrestException ? (e.code ?? 'none') : 'none';
        CallDiagLogger.log(
          '[CALL_DIAG] MID_CALL_PERSIST_PERMANENT_FAILURE: callId=$callId, cid=$negotiationId, type=${type.name}, v=$version, kind=${kind.name}, sqlstate=$sqlState, error=${e.runtimeType}',
        );
        rethrow;
      }
      persistError = e;
      persistStack = st;
      final sqlState = e is PostgrestException ? (e.code ?? 'none') : 'none';
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_PERSIST_DEGRADED: callId=$callId, cid=$negotiationId, type=${type.name}, v=$version, kind=${kind.name}, sqlstate=$sqlState, error=${e.runtimeType}',
      );
    }

    final recordToSend = persisted ??
        MidCallSignalRecord(
          id: 'ephemeral-$negotiationId-${type.name}-v$version',
          callId: callId,
          negotiationId: negotiationId,
          senderId: localUserId,
          receiverId: receiverId,
          type: type,
          payload: payload,
          state: MidCallSignalState.pending,
          version: version,
          createdAt: now,
          expiresAt: now.add(const Duration(seconds: 90)),
        );

    try {
      await sendBroadcast(recordToSend);
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_BROADCAST_SUCCESS: callId=$callId, cid=$negotiationId, type=${type.name}, v=$version, degraded=${persistError != null}',
      );
    } catch (bErr) {
      if (persistError != null) {
        CallDiagLogger.log(
          '[CALL_DIAG] MID_CALL_SIGNAL_TOTAL_FAILURE: callId=$callId, cid=$negotiationId, type=${type.name}, v=$version, persistError=${persistError.runtimeType}, broadcastError=${bErr.runtimeType}',
        );
        Error.throwWithStackTrace(persistError, persistStack!);
      }
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_BROADCAST_FAILURE: callId=$callId, cid=$negotiationId, type=${type.name}, v=$version, error=${bErr.runtimeType}',
      );
      // Durable record is already persisted; Realtime failure is non-fatal.
    }

    return recordToSend;
  }

  /// Persists and broadcasts a mid-call renegotiation offer.
  Future<MidCallSignalRecord?> dispatchOffer({
    required String receiverId,
    required String negotiationId,
    required String sdp,
  }) async {
    if (_disposed || !authorizedPeerIds.contains(receiverId)) return null;
    final version = ++_localOfferVersion;
    _outstandingLocalOfferCidByPeer[receiverId] = negotiationId;

    final record = await _persistAndBroadcast(
      receiverId: receiverId,
      negotiationId: negotiationId,
      type: MidCallSignalType.offer,
      payload: <String, dynamic>{'sdp': sdp},
      version: version,
    );

    if (!record.id.startsWith('ephemeral-')) {
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_OFFER_PERSISTED: callId=$callId, cid=$negotiationId, receiver=$receiverId, v=$version',
      );
    }
    return record;
  }

  /// Persists and broadcasts a mid-call renegotiation answer.
  Future<MidCallSignalRecord?> dispatchAnswer({
    required String receiverId,
    required String negotiationId,
    required String sdp,
    required int version,
  }) async {
    if (_disposed || !authorizedPeerIds.contains(receiverId)) return null;
    return _persistAndBroadcast(
      receiverId: receiverId,
      negotiationId: negotiationId,
      type: MidCallSignalType.answer,
      payload: <String, dynamic>{'sdp': sdp},
      version: version,
    );
  }

  /// Persists and broadcasts local camera state independently of SDP.
  /// Skips redundant DB writes when state has not changed.
  Future<MidCallSignalRecord?> publishCameraState({
    required String receiverId,
    required bool isVideoOn,
  }) async {
    if (_disposed || !authorizedPeerIds.contains(receiverId)) return null;
    if (_lastPublishedCameraState == isVideoOn) return null;

    _lastPublishedCameraState = isVideoOn;
    final version = ++_localCameraVersion;

    return _persistAndBroadcast(
      receiverId: receiverId,
      negotiationId: 'cam-$localUserId-$version',
      type: MidCallSignalType.camera,
      payload: <String, dynamic>{'is_video_on': isVideoOn},
      version: version,
    );
  }

  /// Serialized entry point for any incoming signal (from Realtime or DB recovery).
  Future<SignalProcessOutcome> handleIncomingSignal(
    MidCallSignalRecord record,
  ) {
    final completer = Completer<SignalProcessOutcome>();
    final prev = _peerSerialQueue[record.senderId] ?? Future<void>.value();
    final next = prev.then((_) async {
      final outcome = await _processSignalSerialized(record);
      if (!completer.isCompleted) completer.complete(outcome);
    });
    _peerSerialQueue[record.senderId] = next.catchError((_) {});
    return completer.future;
  }

  Future<SignalProcessOutcome> _processSignalSerialized(
    MidCallSignalRecord record,
  ) async {
    if (_disposed) return SignalProcessOutcome.callEndedIgnored;
    if (record.callId != callId ||
        record.receiverId != localUserId ||
        !authorizedPeerIds.contains(record.senderId)) {
      return SignalProcessOutcome.unauthorizedIgnored;
    }

    if (record.isExpiredAt(_clock())) {
      await _safeUpdateState(
        record.id,
        MidCallSignalState.expired,
        previousState: record.state,
      );
      return SignalProcessOutcome.expiredIgnored;
    }

    if (record.state == MidCallSignalState.processed ||
        _processedKeys.contains(record.dedupeKey)) {
      return SignalProcessOutcome.duplicateIgnored;
    }

    switch (record.type) {
      case MidCallSignalType.camera:
        return _handleCameraSignal(record);
      case MidCallSignalType.offer:
        return _handleOfferSignal(record);
      case MidCallSignalType.answer:
        return _handleAnswerSignal(record);
    }
  }

  Future<SignalProcessOutcome> _handleCameraSignal(
    MidCallSignalRecord record,
  ) async {
    final prevVersion = _latestCameraVersionByPeer[record.senderId] ?? 0;
    if (record.version <= prevVersion) {
      _processedKeys.add(record.dedupeKey);
      await _safeUpdateState(
        record.id,
        MidCallSignalState.processed,
        previousState: record.state,
      );
      return SignalProcessOutcome.staleIgnored;
    }

    final isVideoOn = record.payload['is_video_on'] == true;
    _latestCameraVersionByPeer[record.senderId] = record.version;
    _processedKeys.add(record.dedupeKey);
    onRemoteCameraStateChanged(record.senderId, isVideoOn, record.version);
    await _safeUpdateState(
      record.id,
      MidCallSignalState.processed,
      previousState: record.state,
    );
    return SignalProcessOutcome.applied;
  }

  Future<SignalProcessOutcome> _handleOfferSignal(
    MidCallSignalRecord record,
  ) async {
    final prevVersion = _latestAppliedOfferVersionByPeer[record.senderId] ?? 0;
    if (record.version < prevVersion) {
      _processedKeys.add(record.dedupeKey);
      await _safeUpdateState(
        record.id,
        MidCallSignalState.processed,
        previousState: record.state,
      );
      return SignalProcessOutcome.staleIgnored;
    }

    final state = getSignalingState(record.senderId);
    if (state == webrtc.RTCSignalingState.RTCSignalingStateHaveRemoteOffer) {
      return SignalProcessOutcome.duplicateIgnored;
    }

    if (state == webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      // Deterministic glare tie-breaker: lexicographically smaller userId is polite.
      final isPolite = localUserId.compareTo(record.senderId) < 0;
      if (!isPolite) {
        return SignalProcessOutcome.glareIgnored;
      }
      return SignalProcessOutcome.glareDeferred;
    }

    final sdp = (record.payload['sdp'] ?? '').toString();
    if (sdp.isEmpty) {
      await _safeUpdateState(record.id, MidCallSignalState.failed);
      return SignalProcessOutcome.applyFailed;
    }

    await _safeUpdateState(record.id, MidCallSignalState.processing);
    try {
      final answerSdp = await applyRemoteOffer(
        record.senderId,
        sdp,
        record.negotiationId,
      );
      _latestAppliedOfferVersionByPeer[record.senderId] = record.version;
      _processedKeys.add(record.dedupeKey);
      await _safeUpdateState(record.id, MidCallSignalState.processed);

      if (answerSdp != null && answerSdp.isNotEmpty) {
        await dispatchAnswer(
          receiverId: record.senderId,
          negotiationId: record.negotiationId,
          sdp: answerSdp,
          version: record.version,
        );
      }
      return SignalProcessOutcome.applied;
    } catch (_) {
      await _safeUpdateState(record.id, MidCallSignalState.failed);
      return SignalProcessOutcome.applyFailed;
    }
  }

  Future<SignalProcessOutcome> _handleAnswerSignal(
    MidCallSignalRecord record,
  ) async {
    final expectedCid = _outstandingLocalOfferCidByPeer[record.senderId];
    final state = getSignalingState(record.senderId);

    if (expectedCid == null ||
        expectedCid != record.negotiationId ||
        state != webrtc.RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
      return SignalProcessOutcome.unmatchedAnswerIgnored;
    }

    final sdp = (record.payload['sdp'] ?? '').toString();
    if (sdp.isEmpty) {
      await _safeUpdateState(record.id, MidCallSignalState.failed);
      return SignalProcessOutcome.applyFailed;
    }

    await _safeUpdateState(record.id, MidCallSignalState.processing);
    try {
      await applyRemoteAnswer(record.senderId, sdp, record.negotiationId);
      _outstandingLocalOfferCidByPeer.remove(record.senderId);
      _processedKeys.add(record.dedupeKey);
      await _safeUpdateState(record.id, MidCallSignalState.processed);
      return SignalProcessOutcome.applied;
    } catch (_) {
      await _safeUpdateState(record.id, MidCallSignalState.failed);
      return SignalProcessOutcome.applyFailed;
    }
  }

  /// Single-flight durable recovery triggered on Realtime failure or reconnect.
  Future<int> triggerRecovery({String reason = 'manual'}) async {
    if (_disposed || _isRecovering) return 0;
    _isRecovering = true;
    int appliedCount = 0;
    try {
      final pending = await store.fetchPendingSignals(
        callId: callId,
        receiverId: localUserId,
      );
      for (final record in pending) {
        if (_disposed) break;
        final outcome = await handleIncomingSignal(record);
        if (outcome == SignalProcessOutcome.applied) {
          appliedCount++;
        }
      }
      if (appliedCount > 0) {
        _recoveryAttempt = 0;
      }
    } catch (e) {
      // Stop active reconciliation on permanent DB/RLS errors so we never
      // issue unlimited retries against a deterministic authorization/schema failure.
      if (classifyMidCallPersistError(e) !=
          MidCallPersistErrorKind.transientTransport) {
        stopActiveReconciliation();
      }
    } finally {
      _isRecovering = false;
    }
    return appliedCount;
  }

  /// Starts low-frequency bounded active-call reconciliation so persisted
  /// signals missed by Realtime Broadcast are still recovered while Realtime
  /// remains continuously connected. Idempotent; cancelled on dispose or
  /// permanent DB/RLS error.
  void startActiveReconciliation() {
    if (_disposed) return;
    if (_activeReconciliationTimer?.isActive ?? false) return;
    _activeReconciliationTimer = Timer.periodic(
      activeReconciliationInterval,
      (_) {
        if (_disposed) {
          stopActiveReconciliation();
          return;
        }
        unawaited(triggerRecovery(reason: 'active_reconciliation'));
      },
    );
  }

  void stopActiveReconciliation() {
    _activeReconciliationTimer?.cancel();
    _activeReconciliationTimer = null;
  }

  /// Schedules bounded exponential backoff recovery when Realtime is unavailable.
  void scheduleBoundedRecovery({String reason = 'realtime_unavailable'}) {
    if (_disposed || _recoveryAttempt >= maxRecoveryAttempts) return;
    if (_recoveryTimer?.isActive ?? false) return;

    final multiplier = 1 << _recoveryAttempt;
    final delayMs =
        (baseBackoff.inMilliseconds * multiplier).clamp(500, 30000);
    _recoveryAttempt++;

    _recoveryTimer = Timer(Duration(milliseconds: delayMs), () async {
      if (_disposed) return;
      await triggerRecovery(reason: reason);
    });
  }

  void cancelRecoveryTimer() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
  }

  Future<void> _safeUpdateState(
    String signalId,
    MidCallSignalState state, {
    MidCallSignalState? previousState,
  }) async {
    if (signalId.isEmpty) return;
    try {
      await store.updateSignalState(signalId: signalId, state: state);
    } catch (e) {
      final kind = classifyMidCallPersistError(e);
      final sqlstate = e is PostgrestException ? (e.code ?? 'none') : 'none';
      CallDiagLogger.log(
        '[CALL_DIAG] MID_CALL_STATE_UPDATE_FAILED: '
        'callId=$callId, signalId=$signalId, '
        'prevState=${previousState?.name ?? 'unknown'}, '
        'targetState=${state.name}, kind=${kind.name}, '
        'sqlstate=$sqlstate, error=${e.runtimeType}',
      );
    }
  }

  /// Terminates coordinator, cancels all pending timers, and blocks further work.
  void dispose() {
    _disposed = true;
    cancelRecoveryTimer();
    stopActiveReconciliation();
    _outstandingLocalOfferCidByPeer.clear();
  }
}
