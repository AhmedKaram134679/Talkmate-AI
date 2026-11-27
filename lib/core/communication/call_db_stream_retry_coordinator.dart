import 'dart:async';
import 'dart:math' as math;

import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// Manages the lifecycle and bounded exponential-backoff retry of the
/// `watchById` Supabase Realtime DB stream for an active call.
///
/// Prevents:
/// - Fixed-interval retry storms (e.g. `SocketJoinRateLimitReached`).
/// - Overlapping `watchById` subscriptions.
/// - Stale retry callbacks or late stream errors firing after a call ends,
///   changes `callId`, or the controller is disposed.
class CallDbStreamRetryCoordinator<T> {
  final int maxRetries;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration rateLimitMinBackoff;
  final math.Random _random;
  final void Function(String line) _diagLog;

  // Cancelled in cancel()/dispose() via _cancelInternal.
  // ignore: cancel_subscriptions
  StreamSubscription<T>? _subscription;
  Timer? _retryTimer;
  int _token = 0;
  int _retryAttempts = 0;
  String? _activeCallId;
  bool _disposed = false;

  CallDbStreamRetryCoordinator({
    this.maxRetries = 4,
    this.baseBackoff = const Duration(seconds: 2),
    this.maxBackoff = const Duration(seconds: 16),
    this.rateLimitMinBackoff = const Duration(seconds: 4),
    math.Random? random,
    void Function(String line)? diagLog,
  })  : _random = random ?? math.Random(),
        _diagLog = diagLog ?? CallDiagLogger.log;

  int get retryAttempts => _retryAttempts;
  bool get hasPendingRetry => _retryTimer?.isActive ?? false;
  bool get isSubscribed => _subscription != null;
  String? get activeCallId => _activeCallId;

  /// Starts (or replaces) the `watchById` subscription for [callId].
  /// Any previous subscription and retry timer are cancelled immediately.
  Future<void> start({
    required String callId,
    required Stream<T> Function(String callId) createStream,
    required void Function(T event) onData,
    required bool Function() isStillValid,
    Future<void> Function()? onRetryBeforeSubscribe,
  }) async {
    if (_disposed || callId.isEmpty) return;

    await _cancelInternal(incrementToken: true);
    _activeCallId = callId;
    _retryAttempts = 0;
    final myToken = _token;

    _attachStream(
      callId: callId,
      token: myToken,
      createStream: createStream,
      onData: onData,
      isStillValid: isStillValid,
      onRetryBeforeSubscribe: onRetryBeforeSubscribe,
    );
  }

  void _attachStream({
    required String callId,
    required int token,
    required Stream<T> Function(String callId) createStream,
    required void Function(T event) onData,
    required bool Function() isStillValid,
    Future<void> Function()? onRetryBeforeSubscribe,
  }) {
    if (_disposed || token != _token || !isStillValid()) return;

    _subscription = createStream(callId).listen(
      (event) {
        if (_disposed || token != _token || !isStillValid()) return;
        if (_retryAttempts > 0) {
          final recoveredAfter = _retryAttempts;
          _retryAttempts = 0;
          _diagLog(
            '[CALL_DIAG] CALL_DB_STREAM_RECOVERED: callId=$callId, afterAttempts=$recoveredAfter',
          );
        }
        onData(event);
      },
      onError: (Object error, StackTrace _) {
        if (_disposed || token != _token) return;
        _handleStreamError(
          callId: callId,
          token: token,
          error: error,
          createStream: createStream,
          onData: onData,
          isStillValid: isStillValid,
          onRetryBeforeSubscribe: onRetryBeforeSubscribe,
        );
      },
      cancelOnError: false,
    );
  }

  void _handleStreamError({
    required String callId,
    required int token,
    required Object error,
    required Stream<T> Function(String callId) createStream,
    required void Function(T event) onData,
    required bool Function() isStillValid,
    Future<void> Function()? onRetryBeforeSubscribe,
  }) {
    if (_disposed || token != _token) return;

    // Tear down broken subscription immediately so it cannot emit again.
    final brokenSub = _subscription;
    _subscription = null;
    if (brokenSub != null) {
      unawaited(brokenSub.cancel());
    }

    final rateLimited = _isRateLimitError(error);
    final sanitized = _sanitizeError(error);
    final nextAttempt = _retryAttempts + 1;

    _diagLog(
      '[CALL_DIAG] CALL_DB_STREAM_ERROR: callId=$callId, attempt=$nextAttempt/$maxRetries, rateLimited=$rateLimited, error=$sanitized',
    );

    if (!isStillValid()) {
      return;
    }

    if (_retryAttempts >= maxRetries) {
      _diagLog(
        '[CALL_DIAG] CALL_DB_STREAM_RETRY_EXHAUSTED: callId=$callId, attempts=$_retryAttempts, rateLimited=$rateLimited',
      );
      return;
    }

    _retryAttempts = nextAttempt;
    final delay = computeBackoffDelay(
      attempt: _retryAttempts,
      rateLimited: rateLimited,
    );

    _diagLog(
      '[CALL_DIAG] CALL_DB_STREAM_RETRY_SCHEDULED: callId=$callId, attempt=$_retryAttempts/$maxRetries, delayMs=${delay.inMilliseconds}, rateLimited=$rateLimited',
    );

    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () async {
      if (_disposed || token != _token || !isStillValid()) return;
      if (onRetryBeforeSubscribe != null) {
        try {
          await onRetryBeforeSubscribe();
        } catch (_) {
          // Best-effort catch-up before re-attaching stream.
        }
      }
      if (_disposed || token != _token || !isStillValid()) return;
      _attachStream(
        callId: callId,
        token: token,
        createStream: createStream,
        onData: onData,
        isStillValid: isStillValid,
        onRetryBeforeSubscribe: onRetryBeforeSubscribe,
      );
    });
  }

  Duration computeBackoffDelay({
    required int attempt,
    required bool rateLimited,
  }) {
    final expFactor = 1 << math.max(0, attempt - 1);
    var rawMs = baseBackoff.inMilliseconds * expFactor;
    if (rateLimited && rawMs < rateLimitMinBackoff.inMilliseconds) {
      rawMs = rateLimitMinBackoff.inMilliseconds;
    }
    rawMs = math.min(rawMs, maxBackoff.inMilliseconds);

    // Apply ±25% jitter while keeping within [base, maxBackoff].
    final jitterFactor = 0.75 + (_random.nextDouble() * 0.50);
    final jitteredMs = (rawMs * jitterFactor).round();
    final clampedMs = math.min(
      math.max(jitteredMs, 50),
      maxBackoff.inMilliseconds,
    );
    return Duration(milliseconds: clampedMs);
  }

  /// Cancels any active subscription and pending retry timer.
  Future<void> cancel() async {
    await _cancelInternal(incrementToken: true);
  }

  Future<void> dispose() async {
    _disposed = true;
    await _cancelInternal(incrementToken: true);
  }

  Future<void> _cancelInternal({required bool incrementToken}) async {
    if (incrementToken) {
      _token++;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _activeCallId = null;
    _retryAttempts = 0;

    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
  }

  static bool _isRateLimitError(Object error) {
    final s = error.toString().toLowerCase();
    return s.contains('socketjoinratelimitreached') ||
        s.contains('too many joins') ||
        s.contains('rate limit');
  }

  static String _sanitizeError(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length <= 160) return text;
    return '${text.substring(0, 160)}...';
  }
}
