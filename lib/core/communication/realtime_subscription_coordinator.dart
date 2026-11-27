import 'dart:async';
import 'dart:math' as math;

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';

/// Lifecycle states for a managed Supabase Realtime channel.
enum RealtimeChannelLifecycleState {
  idle,
  subscribing,
  subscribed,
  failed,
  closed,
  disposed,
}

/// Result of a [RealtimeSubscriptionCoordinator.ensureSubscribed] call.
enum RealtimeSubscriptionOutcome {
  reusedHealthy,
  joinedExistingInFlight,
  subscribed,
  timedOutWaiting,
  failed,
  disposed,
}

/// Structured context attached to diagnostics emitted by
/// [RealtimeSubscriptionCoordinator].
class RealtimeChannelContext {
  final String? callId;
  final String? peerId;
  final int? peerGeneration;
  final String? negotiationCid;

  const RealtimeChannelContext({
    this.callId,
    this.peerId,
    this.peerGeneration,
    this.negotiationCid,
  });
}

/// Abstract adapter around a concrete Supabase [RealtimeChannel] so the
/// subscription coordinator can be unit-tested deterministically without a live
/// network socket while using the exact installed `supabase_flutter` APIs in
/// production.
abstract class ManagedRealtimeChannelHandle {
  String get channelIdentity;

  void subscribe(
    void Function(RealtimeSubscribeStatus status, Object? error) callback,
  );
}

/// Production [ManagedRealtimeChannelHandle] backed by a real Supabase
/// [RealtimeChannel].
class SupabaseRealtimeChannelHandle implements ManagedRealtimeChannelHandle {
  final RealtimeChannel channel;

  @override
  final String channelIdentity;

  SupabaseRealtimeChannelHandle({
    required this.channel,
    required this.channelIdentity,
  });

  @override
  void subscribe(
    void Function(RealtimeSubscribeStatus status, Object? error) callback,
  ) {
    channel.subscribe((status, [error]) {
      callback(status, error);
    });
  }
}

/// Production-grade, feature-owned Realtime subscription lifecycle coordinator.
///
/// Guarantees:
/// - Reuses ONLY channels in [RealtimeChannelLifecycleState.subscribed] for the
///   exact same `channelKey`.
/// - Explicitly rejects reuse of `subscribed=false` (failed/closed/idle)
///   channels and recreates them cleanly.
/// - Deduplicates concurrent join attempts for the same `channelKey` so callers
///   await one in-flight subscription instead of hammering the shared socket
///   with duplicate joins (`SocketJoinRateLimitReached`).
/// - Isolates stale callbacks using a monotonic [_channelSeq].
/// - Applies bounded exponential backoff with jitter on recoverable failures
///   and cancels all pending retries immediately on disposal or scope change.
class RealtimeSubscriptionCoordinator {
  final String ownerName;
  final int maxRetries;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration rateLimitMinBackoff;
  final Duration stableSubscriptionWindow;
  final math.Random _random;
  final void Function(String line) _diagLog;
  final DateTime Function() _now;

  RealtimeChannelLifecycleState _state = RealtimeChannelLifecycleState.idle;
  String? _activeChannelKey;
  ManagedRealtimeChannelHandle? _activeHandle;
  int _channelSeq = 0;
  int _attemptCount = 0;
  int _recoveryAttempts = 0;
  bool _inRecovery = false;
  Timer? _retryTimer;
  Timer? _stabilityTimer;
  Completer<RealtimeSubscriptionOutcome>? _inFlightCompleter;
  Future<void> Function()? _activeRemoveChannel;
  ManagedRealtimeChannelHandle Function()? _activeCreateChannel;
  RealtimeChannelContext Function()? _activeContextProvider;
  Future<void> Function(ManagedRealtimeChannelHandle handle, bool wasRecovery)?
      _activeOnSubscribed;
  void Function(RealtimeSubscribeStatus status, Object? error)? _activeOnFailed;
  bool Function()? _activeShouldRetry;

  RealtimeSubscriptionCoordinator({
    required this.ownerName,
    this.maxRetries = 4,
    this.baseBackoff = const Duration(seconds: 2),
    this.maxBackoff = const Duration(seconds: 20),
    this.rateLimitMinBackoff = const Duration(seconds: 4),
    this.stableSubscriptionWindow = const Duration(seconds: 20),
    math.Random? random,
    void Function(String line)? diagLog,
    DateTime Function()? now,
  })  : _random = random ?? math.Random(),
        _diagLog = diagLog ?? CallDiagLogger.log,
        _now = now ?? DateTime.now;

  RealtimeChannelLifecycleState get state => _state;
  String? get activeChannelKey => _activeChannelKey;
  ManagedRealtimeChannelHandle? get activeHandle => _activeHandle;
  bool get isSubscribed => _state == RealtimeChannelLifecycleState.subscribed;
  bool get isSubscribing => _state == RealtimeChannelLifecycleState.subscribing;
  int get channelSeq => _channelSeq;
  int get recoveryAttempts => _recoveryAttempts;
  bool get hasPendingRetry => _retryTimer?.isActive ?? false;

  static bool isRateLimitError(Object? error) {
    if (error == null) return false;
    final text = error.toString().toLowerCase();
    return text.contains('socketjoinratelimitreached') ||
        text.contains('too many joins') ||
        text.contains('rate limit');
  }

  /// Ensures [channelKey] has a healthy, subscribed channel.
  ///
  /// - If already [RealtimeChannelLifecycleState.subscribed] for [channelKey],
  ///   returns [RealtimeSubscriptionOutcome.reusedHealthy] without issuing a
  ///   new socket join.
  /// - If already [RealtimeChannelLifecycleState.subscribing] for [channelKey],
  ///   deduplicates by awaiting the existing in-flight subscription (bounded by
  ///   [waitTimeout] if provided).
  /// - If an existing channel for [channelKey] is in `failed`, `closed`, or
  ///   `idle`, logs `REALTIME_CHANNEL_REUSE_REJECTED`, removes the old channel,
  ///   and recreates a fresh channel (`REALTIME_CHANNEL_RECREATED`).
  Future<RealtimeSubscriptionOutcome> ensureSubscribed({
    required String channelKey,
    required ManagedRealtimeChannelHandle Function() createChannel,
    required Future<void> Function(ManagedRealtimeChannelHandle handle)
        removeChannel,
    RealtimeChannelContext Function()? contextProvider,
    Future<void> Function(
      ManagedRealtimeChannelHandle handle,
      bool wasRecovery,
    )? onSubscribed,
    void Function(RealtimeSubscribeStatus status, Object? error)? onFailed,
    bool Function()? shouldRetry,
    Duration? waitTimeout,
    bool forceRecreate = false,
  }) async {
    if (_state == RealtimeChannelLifecycleState.disposed) {
      return RealtimeSubscriptionOutcome.disposed;
    }

    final ctx = contextProvider?.call() ?? const RealtimeChannelContext();

    // 1. Healthy channel reuse (ONLY when genuinely subscribed and not forced).
    if (!forceRecreate &&
        _activeHandle != null &&
        _activeChannelKey == channelKey &&
        _state == RealtimeChannelLifecycleState.subscribed) {
      return RealtimeSubscriptionOutcome.reusedHealthy;
    }

    // 2. Concurrent join deduplication for the same channelKey.
    if (!forceRecreate &&
        _activeHandle != null &&
        _activeChannelKey == channelKey &&
        _state == RealtimeChannelLifecycleState.subscribing &&
        _inFlightCompleter != null) {
      return _awaitInFlight(
        _inFlightCompleter!.future,
        waitTimeout: waitTimeout,
        defaultWhenJoined: RealtimeSubscriptionOutcome.joinedExistingInFlight,
      );
    }

    // 2b. [PHASE 03.26A.3]: If a bounded retry backoff timer is already active
    // for this channelKey, do not let routine external callers bypass backoff
    // and hammer the shared Realtime socket.
    if (!forceRecreate &&
        _activeChannelKey == channelKey &&
        (_retryTimer?.isActive ?? false)) {
      return RealtimeSubscriptionOutcome.failed;
    }

    // 3. Reject reuse of any unhealthy channel for the same channelKey.
    final bool wasExistingForSameKey =
        _activeHandle != null && _activeChannelKey == channelKey;
    if (wasExistingForSameKey &&
        (_state != RealtimeChannelLifecycleState.subscribed || forceRecreate)) {
      _logEvent(
        'REALTIME_CHANNEL_REUSE_REJECTED',
        channel: _activeHandle!.channelIdentity,
        context: ctx,
        attempt: _attemptCount,
        extra: {
          'state': _state.name,
          'subscribed': 'false',
          'forceRecreate': '$forceRecreate',
        },
        outcome: 'recreating',
      );
    }

    // 4. Cancel any pending retry/stability timer and remove previous channel cleanly.
    _retryTimer?.cancel();
    _retryTimer = null;
    _stabilityTimer?.cancel();
    _stabilityTimer = null;

    final previousHandle = _activeHandle;
    final previousRemove = _activeRemoveChannel;
    final bool isRecreation = previousHandle != null;

    // Advance sequence BEFORE async removal so stale callbacks from the old
    // channel cannot race and mutate our new state.
    final seq = ++_channelSeq;
    _activeHandle = null;
    _activeRemoveChannel = null;
    _activeChannelKey = channelKey;
    if (!wasExistingForSameKey) {
      _recoveryAttempts = 0;
      _inRecovery = false;
      _attemptCount = 0;
    }

    // Complete any superseded in-flight completer safely.
    if (_inFlightCompleter != null && !_inFlightCompleter!.isCompleted) {
      _inFlightCompleter!.complete(RealtimeSubscriptionOutcome.failed);
    }

    if (previousHandle != null && previousRemove != null) {
      try {
        await previousRemove();
      } catch (e) {
        _diagLog(
          '[CALL_DIAG] REALTIME_CHANNEL_REMOVE_WARN: owner=$ownerName, channel=${previousHandle.channelIdentity}, error=${_sanitizeError(e)}',
        );
      }
      // Re-check disposal or newer call during async removeChannel.
      if (_state == RealtimeChannelLifecycleState.disposed ||
          seq != _channelSeq) {
        return _state == RealtimeChannelLifecycleState.disposed
            ? RealtimeSubscriptionOutcome.disposed
            : RealtimeSubscriptionOutcome.failed;
      }
    }

    // 5. Create fresh channel handle and store recovery hooks.
    final handle = createChannel();
    _activeHandle = handle;
    _activeRemoveChannel = () => removeChannel(handle);
    _activeCreateChannel = createChannel;
    _activeContextProvider = contextProvider;
    _activeOnSubscribed = onSubscribed;
    _activeOnFailed = onFailed;
    _activeShouldRetry = shouldRetry;
    _state = RealtimeChannelLifecycleState.subscribing;
    _attemptCount++;

    final completer = Completer<RealtimeSubscriptionOutcome>();
    _inFlightCompleter = completer;

    if (isRecreation) {
      _logEvent(
        'REALTIME_CHANNEL_RECREATED',
        channel: handle.channelIdentity,
        context: ctx,
        attempt: _attemptCount,
        extra: {'seq': '$seq'},
        outcome: 'subscribing',
      );
    }

    _logEvent(
      'REALTIME_SUBSCRIPTION_ATTEMPT',
      channel: handle.channelIdentity,
      context: ctx,
      attempt: _attemptCount,
      extra: {'seq': '$seq'},
      outcome: 'pending',
    );

    handle.subscribe((status, error) {
      _handleStatusCallback(
        seq: seq,
        channelKey: channelKey,
        handle: handle,
        status: status,
        error: error,
        completer: completer,
      );
    });

    return _awaitInFlight(
      completer.future,
      waitTimeout: waitTimeout,
      defaultWhenJoined: RealtimeSubscriptionOutcome.subscribed,
    );
  }

  Future<RealtimeSubscriptionOutcome> _awaitInFlight(
    Future<RealtimeSubscriptionOutcome> future, {
    Duration? waitTimeout,
    required RealtimeSubscriptionOutcome defaultWhenJoined,
  }) async {
    if (waitTimeout == null) {
      final result = await future;
      return result == RealtimeSubscriptionOutcome.subscribed
          ? defaultWhenJoined
          : result;
    }
    try {
      final result = await future.timeout(waitTimeout);
      return result == RealtimeSubscriptionOutcome.subscribed
          ? defaultWhenJoined
          : result;
    } on TimeoutException {
      return RealtimeSubscriptionOutcome.timedOutWaiting;
    }
  }

  void _handleStatusCallback({
    required int seq,
    required String channelKey,
    required ManagedRealtimeChannelHandle handle,
    required RealtimeSubscribeStatus status,
    required Object? error,
    required Completer<RealtimeSubscriptionOutcome> completer,
  }) {
    // Strict stale-callback isolation: ignore callbacks from older channels or
    // after disposal.
    if (seq != _channelSeq || _state == RealtimeChannelLifecycleState.disposed) {
      return;
    }

    final ctx =
        _activeContextProvider?.call() ?? const RealtimeChannelContext();

    if (status == RealtimeSubscribeStatus.subscribed) {
      final wasRecovery = _inRecovery || _recoveryAttempts > 0;
      _state = RealtimeChannelLifecycleState.subscribed;
      _retryTimer?.cancel();
      _retryTimer = null;
      _stabilityTimer?.cancel();
      _stabilityTimer = null;

      // [PHASE 03.26A.3]: Only reset retry backoff after a demonstrably stable
      // subscription interval so short-lived (<stableSubscriptionWindow)
      // subscribe->close flaps cannot loop indefinitely.
      if (_recoveryAttempts > 0 && stableSubscriptionWindow > Duration.zero) {
        _stabilityTimer = Timer(stableSubscriptionWindow, () {
          _stabilityTimer = null;
          if (seq == _channelSeq &&
              _state == RealtimeChannelLifecycleState.subscribed) {
            _recoveryAttempts = 0;
            _inRecovery = false;
          }
        });
      } else {
        _recoveryAttempts = 0;
        _inRecovery = false;
      }

      _logEvent(
        'REALTIME_SUBSCRIPTION_SUCCESS',
        channel: handle.channelIdentity,
        context: ctx,
        attempt: _attemptCount,
        extra: {'seq': '$seq'},
        outcome: 'subscribed',
      );

      if (wasRecovery) {
        _logEvent(
          'REALTIME_CHANNEL_RECOVERY_COMPLETED',
          channel: handle.channelIdentity,
          context: ctx,
          attempt: _attemptCount,
          extra: {'seq': '$seq'},
          outcome: 'recovered',
        );
      }

      if (!completer.isCompleted) {
        completer.complete(RealtimeSubscriptionOutcome.subscribed);
      }

      final onSubscribed = _activeOnSubscribed;
      if (onSubscribed != null) {
        unawaited(onSubscribed(handle, wasRecovery));
      }
      return;
    }

    if (status == RealtimeSubscribeStatus.channelError ||
        status == RealtimeSubscribeStatus.timedOut ||
        status == RealtimeSubscribeStatus.closed) {
      _stabilityTimer?.cancel();
      _stabilityTimer = null;
      _state = status == RealtimeSubscribeStatus.closed
          ? RealtimeChannelLifecycleState.closed
          : RealtimeChannelLifecycleState.failed;
      _inRecovery = true;

      final sanitizedError = _sanitizeError(
        error ?? 'status=${status.name}',
      );
      _logEvent(
        'REALTIME_SUBSCRIPTION_FAILED',
        channel: handle.channelIdentity,
        context: ctx,
        attempt: _attemptCount,
        extra: {
          'seq': '$seq',
          'status': status.name,
          'rateLimited': '${isRateLimitError(error)}',
        },
        error: sanitizedError,
        outcome: _state.name,
      );

      if (!completer.isCompleted) {
        completer.complete(RealtimeSubscriptionOutcome.failed);
      }

      _activeOnFailed?.call(status, error);
      _scheduleRetryIfEligible(
        seq: seq,
        channelKey: channelKey,
        channelIdentity: handle.channelIdentity,
        error: error,
        ctx: ctx,
      );
    }
  }

  void _scheduleRetryIfEligible({
    required int seq,
    required String channelKey,
    required String channelIdentity,
    required Object? error,
    required RealtimeChannelContext ctx,
  }) {
    if (seq != _channelSeq || _state == RealtimeChannelLifecycleState.disposed) {
      return;
    }
    if (_retryTimer != null) {
      // Deduplicate concurrent recovery timers for the same channel.
      return;
    }
    if (_recoveryAttempts >= maxRetries) {
      _logEvent(
        'REALTIME_SUBSCRIPTION_RETRY_EXHAUSTED',
        channel: channelIdentity,
        context: ctx,
        attempt: _recoveryAttempts,
        extra: {'maxRetries': '$maxRetries'},
        outcome: 'exhausted',
      );
      return;
    }
    final shouldRetry = _activeShouldRetry?.call() ?? true;
    if (!shouldRetry) {
      return;
    }

    _recoveryAttempts++;
    final delay = computeBackoffDelay(
      attempt: _recoveryAttempts,
      isRateLimit: isRateLimitError(error),
    );

    _logEvent(
      'REALTIME_SUBSCRIPTION_RETRY_SCHEDULED',
      channel: channelIdentity,
      context: ctx,
      attempt: _recoveryAttempts,
      extra: {
        'maxRetries': '$maxRetries',
        'delayMs': '${delay.inMilliseconds}',
        'rateLimited': '${isRateLimitError(error)}',
      },
      outcome: 'retry_scheduled',
    );

    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (seq != _channelSeq ||
          _state == RealtimeChannelLifecycleState.disposed ||
          _activeChannelKey != channelKey ||
          _state == RealtimeChannelLifecycleState.subscribed) {
        return;
      }
      final stillShouldRetry = _activeShouldRetry?.call() ?? true;
      if (!stillShouldRetry) return;

      final create = _activeCreateChannel;
      final remove = _activeRemoveChannel;
      if (create == null) return;

      unawaited(
        ensureSubscribed(
          channelKey: channelKey,
          createChannel: create,
          removeChannel: (_) async {
            if (remove != null) await remove();
          },
          contextProvider: _activeContextProvider,
          onSubscribed: _activeOnSubscribed,
          onFailed: _activeOnFailed,
          shouldRetry: _activeShouldRetry,
          forceRecreate: true,
        ),
      );
    });
  }

  /// Computes bounded exponential backoff with jitter (`±20%`).
  /// When [isRateLimit] is true, enforces at least [rateLimitMinBackoff] to
  /// relieve pressure on the shared Supabase Realtime socket.
  Duration computeBackoffDelay({
    required int attempt,
    required bool isRateLimit,
  }) {
    final shift = math.max(0, math.min(attempt - 1, 6));
    var rawMs = baseBackoff.inMilliseconds * (1 << shift);
    if (isRateLimit && rawMs < rateLimitMinBackoff.inMilliseconds) {
      rawMs = rateLimitMinBackoff.inMilliseconds;
    }
    rawMs = math.min(rawMs, maxBackoff.inMilliseconds);
    // Apply bounded jitter in [0.85, 1.15] so concurrent channels desynchronize.
    final jitterFactor = 0.85 + (_random.nextDouble() * 0.30);
    final minFloorMs = math.min(baseBackoff.inMilliseconds, 250);
    final jitteredMs = (rawMs * jitterFactor).round().clamp(
          minFloorMs,
          maxBackoff.inMilliseconds,
        );
    return Duration(milliseconds: jitteredMs);
  }

  /// Resets the coordinator for a new scope (e.g. ending a call) without
  /// permanently disposing the coordinator instance.
  Future<void> reset() async {
    _retryTimer?.cancel();
    _retryTimer = null;
    _stabilityTimer?.cancel();
    _stabilityTimer = null;
    _channelSeq++;
    final remove = _activeRemoveChannel;
    _activeHandle = null;
    _activeRemoveChannel = null;
    _activeChannelKey = null;
    _recoveryAttempts = 0;
    _attemptCount = 0;
    _inRecovery = false;
    if (_state != RealtimeChannelLifecycleState.disposed) {
      _state = RealtimeChannelLifecycleState.idle;
    }
    if (_inFlightCompleter != null && !_inFlightCompleter!.isCompleted) {
      _inFlightCompleter!.complete(RealtimeSubscriptionOutcome.failed);
    }
    _inFlightCompleter = null;
    if (remove != null) {
      try {
        await remove();
      } catch (_) {}
    }
  }

  /// Permanently disposes this coordinator, cancelling all pending retries and
  /// removing any active channel.
  Future<void> dispose() async {
    _state = RealtimeChannelLifecycleState.disposed;
    _retryTimer?.cancel();
    _retryTimer = null;
    _stabilityTimer?.cancel();
    _stabilityTimer = null;
    _channelSeq++;
    final remove = _activeRemoveChannel;
    _activeHandle = null;
    _activeRemoveChannel = null;
    _activeChannelKey = null;
    if (_inFlightCompleter != null && !_inFlightCompleter!.isCompleted) {
      _inFlightCompleter!.complete(RealtimeSubscriptionOutcome.disposed);
    }
    _inFlightCompleter = null;
    if (remove != null) {
      try {
        await remove();
      } catch (_) {}
    }
  }

  void _logEvent(
    String event, {
    required String channel,
    required RealtimeChannelContext context,
    required int attempt,
    required String outcome,
    String? error,
    Map<String, String>? extra,
  }) {
    final fields = <String>[
      'owner=$ownerName',
      if (context.callId != null && context.callId!.isNotEmpty)
        'callId=${context.callId}',
      if (context.peerId != null && context.peerId!.isNotEmpty)
        'peer=${context.peerId}',
      'channel=$channel',
      'attempt=$attempt',
      if (context.peerGeneration != null) 'gen=${context.peerGeneration}',
      if (context.negotiationCid != null && context.negotiationCid!.isNotEmpty)
        'cid=${context.negotiationCid}',
      if (extra != null)
        ...extra.entries.map((e) => '${e.key}=${e.value}'),
      if (error != null && error.isNotEmpty) 'error=$error',
      'outcome=$outcome',
      'ts=${_now().toIso8601String()}',
    ];
    _diagLog('[CALL_DIAG] $event: ${fields.join(', ')}');
  }

  static String _sanitizeError(Object error) {
    var msg = error.toString().replaceAll('\n', ' ').replaceAll('\r', ' ');
    // Never log bearer tokens or JWTs if embedded in an exception string.
    msg = msg.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9\-_\.=]+', caseSensitive: false),
      'Bearer [REDACTED]',
    );
    msg = msg.replaceAll(
      RegExp(r'eyJ[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+'),
      '[JWT_REDACTED]',
    );
    if (msg.length > 240) {
      msg = '${msg.substring(0, 240)}...';
    }
    return msg;
  }
}
