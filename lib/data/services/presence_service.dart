import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/core/diagnostics/presence_diagnostics.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/utils/device_identity.dart';

/// Abstraction over the deployed Staging Presence RPCs for deterministic unit testing.
abstract class PresenceRpcClient {
  Future<String?> startPresenceSession(String? deviceLabel);
  Future<bool> heartbeatPresenceSession(String sessionId, String status);
  Future<bool> endPresenceSession(String sessionId);
}

class SupabasePresenceRpcClient implements PresenceRpcClient {
  const SupabasePresenceRpcClient();

  @override
  Future<String?> startPresenceSession(String? deviceLabel) async {
    final res = await Supabase.instance.client.rpc(
      'start_presence_session',
      params: {'p_device_label': deviceLabel},
    );
    return res is String && res.isNotEmpty ? res : null;
  }

  @override
  Future<bool> heartbeatPresenceSession(String sessionId, String status) async {
    final res = await Supabase.instance.client.rpc(
      'heartbeat_presence_session',
      params: {'p_session_id': sessionId, 'p_status': status},
    );
    return res == true;
  }

  @override
  Future<bool> endPresenceSession(String sessionId) async {
    final res = await Supabase.instance.client.rpc(
      'end_presence_session',
      params: {'p_session_id': sessionId},
    );
    return res == true;
  }
}

/// PresenceService (OP-04.20 Cutover):
/// Manages database-backed Presence sessions using the deployed Transaction 1 RPCs:
/// - start_presence_session(p_device_label)
/// - heartbeat_presence_session(p_session_id, p_status) every 120s in foreground
/// - end_presence_session(p_session_id) before signOut()
class PresenceService with WidgetsBindingObserver {
  PresenceService._({PresenceRpcClient? rpcClient})
      : _rpc = rpcClient ?? const SupabasePresenceRpcClient();

  @visibleForTesting
  factory PresenceService.forTesting({
    required PresenceRpcClient rpcClient,
    Duration heartbeatInterval = const Duration(seconds: 120),
    List<Duration> retryDelays = const [
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 30),
    ],
    Duration logoutTimeout = const Duration(seconds: 3),
    Future<String> Function()? deviceIdProvider,
    String? Function()? authUserIdProvider,
  }) {
    final svc = PresenceService._(rpcClient: rpcClient);
    svc._heartbeatInterval = heartbeatInterval;
    svc._retryDelays = retryDelays;
    svc._logoutTimeout = logoutTimeout;
    svc._deviceIdProvider = deviceIdProvider ?? DeviceIdentity.getId;
    svc._authUserIdProvider = authUserIdProvider;
    return svc;
  }

  static final PresenceService instance = PresenceService._();

  final PresenceRpcClient _rpc;
  Duration _heartbeatInterval = const Duration(seconds: 120);
  List<Duration> _retryDelays = const [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];
  Duration _logoutTimeout = const Duration(seconds: 3);
  Future<String> Function() _deviceIdProvider = DeviceIdentity.getId;
  String? Function()? _authUserIdProvider;

  StreamSubscription<bool>? _authSub;
  Timer? _heartbeatTimer;
  Timer? _retryTimer;

  bool _initialized = false;
  bool _isForeground = true;
  int _transitionSeq = 0;
  int _consecutiveRetries = 0;

  String? _activeUserId;
  String? _activeSessionId;
  UserStatus _currentAppStatus = UserStatus.online;
  AppLifecycleState? _lastLifecycleState;
  Future<String?>? _startInFlight;
  String? _startInFlightUserId;
  bool _heartbeatInFlight = false;

  String? get activeSessionId => _activeSessionId;
  String? get activeUserId => _activeUserId;
  bool get isHeartbeatRunning => _heartbeatTimer?.isActive ?? false;

  /// Maps application-level [UserStatus] to the database-supported values ('online' | 'busy').
  static String mapStatusToRpc(UserStatus status) {
    switch (status) {
      case UserStatus.busy:
      case UserStatus.inCall:
      case UserStatus.inRoomVoice:
      case UserStatus.inRoomVideo:
        return 'busy';
      case UserStatus.online:
      case UserStatus.away:
      case UserStatus.offline:
        return 'online';
    }
  }

  void init() {
    if (_initialized) return;
    _initialized = true;
    _isForeground = true;
    WidgetsBinding.instance.addObserver(this);

    try {
      final auth = Get.find<AuthController>();
      _authSub?.cancel();
      _authSub = auth.isLoggedInRx.listen((loggedIn) async {
        if (!_initialized) return;
        if (loggedIn) {
          await startSessionForUser(auth.userId);
        } else {
          // Local cleanup if logout occurred outside AuthController.logout()
          _invalidateLocalState();
        }
      });

      if (auth.isLoggedIn && auth.userId.isNotEmpty) {
        unawaited(startSessionForUser(auth.userId));
      }
    } catch (_) {}
  }

  /// Updates the desired foreground status ('online' | 'busy') for future heartbeats.
  void setAppStatus(UserStatus status) {
    _currentAppStatus = status;
  }

  /// Single-flight session initialization for [userId].
  /// Prevents duplicate sessions on repeated or concurrent calls.
  Future<String?> startSessionForUser(String userId) async {
    final corr = PresenceDiagnostics.nextCorrelationId('start');
    if (userId.isEmpty) {
      PresenceDiagnostics.log(
        event: 'presence_start_skipped_empty_uid',
        operation: 'start_presence_session',
        level: 'WARNING',
        result: 'skipped',
        errorType: 'empty_user_id',
        correlationId: corr,
      );
      return null;
    }
    PresenceDiagnostics.log(
      event: 'presence_start_requested',
      operation: 'start_presence_session',
      level: 'DEBUG',
      correlationId: corr,
    );

    // Cross-account switch guard: invalidate previous account's local state immediately.
    if (_activeUserId != null && _activeUserId != userId) {
      _invalidateLocalState();
    }

    if (_activeUserId == userId && _activeSessionId != null) {
      PresenceDiagnostics.log(
        event: 'presence_start_duplicate_prevented',
        operation: 'start_presence_session',
        level: 'DEBUG',
        result: 'skipped',
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
      );
      if (_isForeground) _startHeartbeatTimer();
      return _activeSessionId;
    }

    if (_startInFlight != null && _startInFlightUserId == userId) {
      PresenceDiagnostics.log(
        event: 'presence_start_duplicate_prevented',
        operation: 'start_presence_session',
        level: 'DEBUG',
        result: 'skipped',
        correlationId: corr,
      );
      return _startInFlight!;
    }

    final seq = ++_transitionSeq;
    _activeUserId = userId;
    _consecutiveRetries = 0;

    final future = _executeStart(userId, seq, corr);
    _startInFlight = future;
    _startInFlightUserId = userId;
    try {
      return await future;
    } finally {
      if (identical(_startInFlight, future)) {
        _startInFlight = null;
        _startInFlightUserId = null;
      }
    }
  }

  Future<String?> _executeStart(String userId, int seq, String corr) async {
    final sw = Stopwatch()..start();
    try {
      final deviceId = await _deviceIdProvider();
      if (seq != _transitionSeq || _activeUserId != userId) {
        PresenceDiagnostics.log(
          event: 'presence_start_stale_result_rejected',
          operation: 'start_presence_session',
          level: 'WARNING',
          result: 'skipped',
          correlationId: corr,
        );
        return null;
      }

      PresenceDiagnostics.log(
        event: 'presence_start_rpc_started',
        operation: 'start_presence_session',
        level: 'DEBUG',
        correlationId: corr,
      );
      final sid = await _rpc.startPresenceSession(deviceId);
      sw.stop();
      if (seq != _transitionSeq || _activeUserId != userId) {
        PresenceDiagnostics.log(
          event: 'presence_start_stale_result_rejected',
          operation: 'start_presence_session',
          level: 'WARNING',
          result: 'skipped',
          durationMs: sw.elapsedMilliseconds,
          correlationId: corr,
          sessionRef: PresenceDiagnostics.redactRef(sid),
        );
        return null;
      }

      if (sid != null && sid.isNotEmpty) {
        _activeSessionId = sid;
        _consecutiveRetries = 0;
        PresenceDiagnostics.log(
          event: 'presence_start_rpc_succeeded',
          operation: 'start_presence_session',
          result: 'success',
          durationMs: sw.elapsedMilliseconds,
          correlationId: corr,
          sessionRef: PresenceDiagnostics.redactRef(sid),
        );
        if (_isForeground) _startHeartbeatTimer();
      } else {
        PresenceDiagnostics.log(
          event: 'presence_start_rpc_failed',
          operation: 'start_presence_session',
          level: 'ERROR',
          result: 'failure',
          durationMs: sw.elapsedMilliseconds,
          errorType: 'empty_session_id',
          correlationId: corr,
        );
      }
      return _activeSessionId;
    } catch (e) {
      sw.stop();
      PresenceDiagnostics.log(
        event: 'presence_start_rpc_failed',
        operation: 'start_presence_session',
        level: 'ERROR',
        result: 'failure',
        durationMs: sw.elapsedMilliseconds,
        errorType: PresenceDiagnostics.classifyError(e),
        correlationId: corr,
      );
      return null;
    }
  }

  void _startHeartbeatTimer() {
    if (_heartbeatTimer?.isActive ?? false) return;
    if (_activeSessionId == null || !_isForeground) return;
    PresenceDiagnostics.log(
      event: 'presence_heartbeat_scheduler_started',
      operation: 'heartbeat_scheduler',
      level: 'DEBUG',
      sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
    );
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      unawaited(sendHeartbeat());
    });
  }

  void _stopHeartbeatTimer() {
    final wasActive = _heartbeatTimer?.isActive ?? false;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    if (wasActive) {
      PresenceDiagnostics.log(
        event: 'presence_heartbeat_scheduler_stopped',
        operation: 'heartbeat_scheduler',
        level: 'DEBUG',
        sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
      );
    }
  }

  @visibleForTesting
  Future<bool> sendHeartbeat() async {
    final sid = _activeSessionId;
    final uid = _activeUserId;
    if (sid == null || uid == null || !_isForeground) {
      PresenceDiagnostics.log(
        event: 'presence_heartbeat_skipped',
        operation: 'heartbeat_presence_session',
        level: 'DEBUG',
        result: 'skipped',
        errorType: sid == null ? 'no_active_session' : 'not_foreground',
      );
      return false;
    }
    if (_heartbeatInFlight) {
      PresenceDiagnostics.log(
        event: 'presence_heartbeat_skipped',
        operation: 'heartbeat_presence_session',
        level: 'DEBUG',
        result: 'skipped',
        errorType: 'already_in_flight',
        sessionRef: PresenceDiagnostics.redactRef(sid),
      );
      return false;
    }

    final seq = _transitionSeq;
    final corr = PresenceDiagnostics.nextCorrelationId('heartbeat');
    final rpcStatus = mapStatusToRpc(_currentAppStatus);
    final sw = Stopwatch()..start();
    _heartbeatInFlight = true;
    PresenceDiagnostics.log(
      event: 'presence_heartbeat_started',
      operation: 'heartbeat_presence_session',
      level: 'DEBUG',
      attempt: _consecutiveRetries + 1,
      correlationId: corr,
      sessionRef: PresenceDiagnostics.redactRef(sid),
      presenceStatus: rpcStatus,
    );
    try {
      final ok = await _rpc.heartbeatPresenceSession(sid, rpcStatus);
      sw.stop();
      if (seq != _transitionSeq || _activeUserId != uid) return false;

      if (ok) {
        final wasRetry = _consecutiveRetries > 0;
        _consecutiveRetries = 0;
        PresenceDiagnostics.log(
          event: wasRetry
              ? 'presence_heartbeat_retry_succeeded'
              : 'presence_heartbeat_succeeded',
          operation: 'heartbeat_presence_session',
          result: 'success',
          durationMs: sw.elapsedMilliseconds,
          correlationId: corr,
          sessionRef: PresenceDiagnostics.redactRef(sid),
          presenceStatus: rpcStatus,
        );
        return true;
      }

      PresenceDiagnostics.log(
        event: 'presence_heartbeat_returned_false',
        operation: 'heartbeat_presence_session',
        level: 'WARNING',
        result: 'failure',
        durationMs: sw.elapsedMilliseconds,
        errorType: 'rpc_returned_false',
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(sid),
        presenceStatus: rpcStatus,
      );
      _activeSessionId = null;
      _stopHeartbeatTimer();
      await startSessionForUser(uid);
      return false;
    } catch (e) {
      sw.stop();
      PresenceDiagnostics.log(
        event: 'presence_heartbeat_failed',
        operation: 'heartbeat_presence_session',
        level: 'WARNING',
        result: 'failure',
        durationMs: sw.elapsedMilliseconds,
        attempt: _consecutiveRetries + 1,
        errorType: PresenceDiagnostics.classifyError(e),
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(sid),
        presenceStatus: rpcStatus,
      );
      if (seq == _transitionSeq && _activeUserId == uid && _isForeground) {
        _scheduleBoundedRetry(uid, seq, corr);
      }
      return false;
    } finally {
      _heartbeatInFlight = false;
    }
  }

  void _scheduleBoundedRetry(String uid, int seq, String corr) {
    if (_consecutiveRetries >= _retryDelays.length) {
      PresenceDiagnostics.log(
        event: 'presence_heartbeat_retries_exhausted',
        operation: 'heartbeat_presence_session',
        level: 'ERROR',
        result: 'failure',
        attempt: _consecutiveRetries,
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
      );
      return;
    }
    final delay = _retryDelays[_consecutiveRetries++];
    PresenceDiagnostics.log(
      event: 'presence_heartbeat_retry_scheduled',
      operation: 'heartbeat_presence_session',
      level: 'WARNING',
      result: 'retrying',
      attempt: _consecutiveRetries,
      delayMs: delay.inMilliseconds,
      correlationId: corr,
      sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
    );
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (seq != _transitionSeq || _activeUserId != uid || !_isForeground) {
        return;
      }
      unawaited(sendHeartbeat());
    });
  }

  Future<bool> endSessionForLogout() async {
    final sid = _activeSessionId;
    final corr = PresenceDiagnostics.nextCorrelationId('end');
    PresenceDiagnostics.log(
      event: 'presence_end_requested',
      operation: 'end_presence_session',
      level: 'INFO',
      correlationId: corr,
      sessionRef: PresenceDiagnostics.redactRef(sid),
    );
    _transitionSeq++;
    _stopHeartbeatTimer();
    _startInFlight = null;
    _activeSessionId = null;
    _activeUserId = null;
    _consecutiveRetries = 0;

    if (sid == null || sid.isEmpty) return true;

    final sw = Stopwatch()..start();
    PresenceDiagnostics.log(
      event: 'presence_end_rpc_started',
      operation: 'end_presence_session',
      level: 'DEBUG',
      correlationId: corr,
      sessionRef: PresenceDiagnostics.redactRef(sid),
    );
    try {
      final ok = await _rpc.endPresenceSession(sid).timeout(_logoutTimeout);
      sw.stop();
      PresenceDiagnostics.log(
        event: ok
            ? 'presence_end_rpc_succeeded'
            : 'presence_end_rpc_returned_false',
        operation: 'end_presence_session',
        level: ok ? 'INFO' : 'WARNING',
        result: ok ? 'success' : 'failure',
        durationMs: sw.elapsedMilliseconds,
        errorType: ok ? null : 'rpc_returned_false',
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(sid),
      );
      return ok;
    } catch (e) {
      sw.stop();
      PresenceDiagnostics.log(
        event: 'presence_end_rpc_failed',
        operation: 'end_presence_session',
        level: 'ERROR',
        result: 'failure',
        durationMs: sw.elapsedMilliseconds,
        errorType: PresenceDiagnostics.classifyError(e),
        correlationId: corr,
        sessionRef: PresenceDiagnostics.redactRef(sid),
      );
      return false;
    }
  }

  void _invalidateLocalState() {
    _transitionSeq++;
    _stopHeartbeatTimer();
    _startInFlight = null;
    _startInFlightUserId = null;
    _activeSessionId = null;
    _activeUserId = null;
    _consecutiveRetries = 0;
  }

  String? _resolveAuthenticatedUserId() {
    if (_authUserIdProvider != null) {
      final uid = _authUserIdProvider!();
      if (uid != null && uid.isNotEmpty) return uid;
      return null;
    }
    try {
      if (Get.isRegistered<AuthController>()) {
        final auth = Get.find<AuthController>();
        if (auth.isLoggedIn && auth.userId.isNotEmpty) {
          return auth.userId;
        }
        return null;
      }
    } catch (_) {}
    return _activeUserId;
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    final prev = _lastLifecycleState;
    _lastLifecycleState = state;
    PresenceDiagnostics.log(
      event: 'presence_lifecycle_transition',
      operation: 'app_lifecycle',
      level: 'DEBUG',
      previousLifecycleState: prev?.name,
      appLifecycleState: state.name,
      sessionRef: PresenceDiagnostics.redactRef(_activeSessionId),
    );
    switch (state) {
      case AppLifecycleState.resumed:
        _isForeground = true;
        final uid = _resolveAuthenticatedUserId();
        if (uid != null && uid.isNotEmpty) {
          if (_activeUserId == uid && _activeSessionId != null) {
            _startHeartbeatTimer();
            unawaited(sendHeartbeat());
          } else {
            PresenceDiagnostics.log(
              event: 'presence_lifecycle_recovery_started',
              operation: 'app_lifecycle',
              level: 'INFO',
              appLifecycleState: state.name,
            );
            unawaited(startSessionForUser(uid));
          }
        }
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _isForeground = false;
        _stopHeartbeatTimer();
        break;
    }
  }

  void dispose() {
    _initialized = false;
    _invalidateLocalState();
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
    _authSub?.cancel();
    _authSub = null;
  }
}
