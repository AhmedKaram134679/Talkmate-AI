import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:rxdart/rxdart.dart' hide Rx;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/config/app_config.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/core/app_brain/assimilation/clients/call_feature_client.dart';
import 'package:talkmate_ai/core/app_brain/assimilation/engine/sovereign_communication_engine.dart';
import 'package:talkmate_ai/core/communication/call_notification_manager.dart';
import 'package:talkmate_ai/core/communication/communication_controller.dart';
import 'package:talkmate_ai/core/communication/communication_session.dart';
import 'package:talkmate_ai/core/communication/outgoing_call_acceptance_coordinator.dart';
import 'package:talkmate_ai/core/utils/app_logger.dart';
import 'package:talkmate_ai/core/utils/call_diag_logger.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_call_repository.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_user_repository.dart';
import 'package:talkmate_ai/data/services/media_services.dart';
import 'package:talkmate_ai/services/audio/app_audio_service.dart';
import 'package:talkmate_ai/services/call/background_decline_handler.dart';
import 'package:talkmate_ai/services/call/call_intent_gate.dart';
import 'package:talkmate_ai/services/call/foreground_service.dart';
import 'package:window_manager/window_manager.dart';

/// [STAGE CALLS]: Central Call Manager for TalkMate AI.
/// Responsible for:
/// 1. Global Call State (idle | incoming | outgoing | active).
/// 2. Ensuring only ONE call session exists at a time.
/// 3. Navigation management for calls.
/// 4. Global signaling orchestration.
class CallManager extends GetxService
    with WidgetsBindingObserver, WindowListener {
  CallManager._();
  static final CallManager instance = CallManager._();

  final _auth = Get.find<AuthController>();
  final _repo = Get.find<ICallRepository>();
  final _engine = SovereignCommunicationEngine.instance;

  // Reactive State
  final Rx<CallSession?> currentSession = Rx<CallSession?>(null);
  final Rx<CallStatus> callStatus = CallStatus.ended.obs;
  final Set<String> _shownCalls = {}; // Track shown calls in this session
  final Set<String> _endedCallIds =
      {}; // Track terminated call IDs to prevent resurrection
  DateTime? _callStartTime;
  bool isIncoming = false; // [MANDATORY_FIX]: Explicit pathway separation
  bool _isAppReady =
      false; // [SAFETY_GUARD]: Flag to prevent early navigation crashes

  Timer? _timeoutTimer;
  bool _isTerminating = false; // [HARDENING]: Prevent global termination loops

  // Tag for the active controller
  String get activeTag =>
      currentSession.value != null ? 'webrtc_${currentSession.value!.id}' : '';

  // Listeners
  StreamSubscription? _signalingSub;
  int _signalingGeneration = 0;
  bool _signalingHadError = false;

  static const MethodChannel _callIntentChannel =
      MethodChannel('com.example.talkmate_ai/call_intent');
  final CallIntentGate _intentGate = CallIntentGate();

  late final OutgoingCallAcceptanceCoordinator _acceptanceCoordinator =
      Get.isRegistered<OutgoingCallAcceptanceCoordinator>()
          ? Get.find<OutgoingCallAcceptanceCoordinator>()
          : Get.put<OutgoingCallAcceptanceCoordinator>(
              OutgoingCallAcceptanceCoordinator(),
              permanent: true,
            );

  Future<void> init() async {
    _acceptanceCoordinator.bindHandler((session, {required String source}) async {
      if (session is CallSession) {
        await _executeOutgoingAccepted(session, source: source);
      }
    });
    WidgetsBinding.instance.addObserver(this);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      windowManager.addListener(this);
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _callIntentChannel.setMethodCallHandler((call) async {
        if (call.method == 'onCallIntent' ||
            call.method == 'onPendingCallAction') {
          unawaited(_checkCallIntent());
        }
      });
    }
    _setupAuthListener();
    unawaited(_checkCallIntent());
    _ensureNavigatorReady();
    return;
  }

  void _ensureNavigatorReady() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (Get.key.currentState != null) {
        debugPrint('📞 CallManager: App Navigator is ready.');
        _isAppReady = true;
      } else {
        // Retry until navigator is actually bound to GetMaterialApp
        _ensureNavigatorReady();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkCallIntent();
    } else if (state == AppLifecycleState.detached ||
        state == AppLifecycleState.paused) {
      // Small safety check - ensure sounds stop if app is being murdered by OS
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
        // On Windows, sounds usually stop when process dies, but we can be proactive
        debugPrint('📞 CallManager: Window state changed to $state');
      }
    }
  }

  @override
  Future<void> onWindowClose() async {
    debugPrint('📞 CallManager: Window close event intercepted.');

    // [W6]: Window close confirmation during active calls
    final bool hasActiveCall = currentSession.value != null &&
        (callStatus.value == CallStatus.ongoing ||
            callStatus.value == CallStatus.ringing ||
            callStatus.value == CallStatus.accepted);

    bool hasActiveComm = false;
    if (Get.isRegistered<CommunicationController>()) {
      final comm = Get.find<CommunicationController>();
      hasActiveComm = comm.sessionId.value.isNotEmpty &&
          comm.currentStatus != CommSessionStatus.ended &&
          comm.currentStatus != CommSessionStatus.idle;
    }

    if (hasActiveCall || hasActiveComm) {
      final context = Get.context;
      if (context != null) {
        final bool shouldClose = await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => AlertDialog(
                backgroundColor: const Color(0xFF1E1E2E),
                title: const Row(
                  children: [
                    Icon(Icons.warning_amber_rounded,
                        color: Colors.orangeAccent),
                    SizedBox(width: 8),
                    Text(
                      'End Active Call?',
                      style: TextStyle(color: Colors.white, fontSize: 18),
                    ),
                  ],
                ),
                content: const Text(
                  'A call is currently in progress. Closing the application will terminate the call for all participants. Are you sure you want to exit?',
                  style: TextStyle(color: Colors.white70, fontSize: 14),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Cancel',
                        style: TextStyle(color: Colors.white70)),
                  ),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.redAccent,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: () => Navigator.of(ctx).pop(true),
                    child: const Text('End Call & Exit'),
                  ),
                ],
              ),
            ) ??
            false;

        if (!shouldClose) {
          debugPrint(
              '📞 CallManager: User cancelled window close during active call.');
          return;
        }
      }
    }

    debugPrint('📞 CallManager: Proceeding with window close cleanup...');

    // Stop and dispose the voice queue player
    if (Get.isRegistered<VoicePlaybackController>()) {
      try {
        await Get.find<VoicePlaybackController>().stopPlayback();
        Get.find<VoicePlaybackController>().onClose();
      } catch (e) {
        debugPrint('Error stopping voice playback on exit: $e');
      }
    }

    // Stop and dispose general audio players
    try {
      await AppAudioService.instance.stopAll();
      await AppAudioService.instance.resetAll();
    } catch (e) {
      debugPrint('Error resetting AppAudioService on exit: $e');
    }

    await terminateCall(securityContext: currentSession.value?.id);

    // Destroy window cleanly
    await windowManager.destroy();
  }

  Future<void> _checkCallIntent() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      // Drain up to 8 queued native intents per pass, stopping immediately on
      // noIntent, skippedInFlight, or transient validationFailed.
      for (int i = 0; i < 8; i++) {
        final result = await _intentGate.process(
          fetchPendingAction: () async =>
              await _callIntentChannel.invokeMethod<Map<dynamic, dynamic>>(
            'getPendingCallAction',
          ),
          fetchCallIntent: () async =>
              await _callIntentChannel.invokeMethod<Map<dynamic, dynamic>>(
            'getCallIntent',
          ),
          clearCallIntent: (eventId) async {
            await _callIntentChannel.invokeMethod('clearCallIntent', {
              if (eventId != null) 'eventId': eventId,
            });
          },
          fetchCallStatus: (callId) async {
            debugPrint('🛡️ CallManager: Verifying intent for $callId...');
            final call = await _repo.getById(callId);
            return call?.status;
          },
          getActiveCallId: () => currentSession.value?.id,
          getActiveCallStatus: () => callStatus.value,
          getCurrentRoute: () => Get.currentRoute,
          onNavigate: (route, arguments) async {
            await _safeNavigate(route, arguments: arguments);
          },
          onAcceptCall: (callId) async {
            debugPrint(
                '📞 CallManager: Executing native notification Accept for $callId');
            await acceptCall(callId: callId);
          },
          onDeclineCall: (callId) async {
            debugPrint(
                '📞 CallManager: Executing native notification Decline for $callId');
            final outcome = await executeTargetedNotificationDecline(callId);
            try {
              await _callIntentChannel.invokeMethod('reportConnectedDeclineResult', {
                'callId': callId,
                'operationId': '$callId:decline',
                'acknowledge': shouldAcknowledgeBackgroundDecline(outcome),
                'outcome': outcome.name,
              });
            } catch (_) {}
          },
          onEndCall: (callId) async {
            debugPrint(
                '📞 CallManager: Executing native notification End for $callId');
            unawaited(terminateCall(
              status: CallStatus.ended,
              securityContext: callId,
              reason: 'native_notification_end',
            ));
          },
        );

        if (result.outcome != CallIntentOutcome.noIntent &&
            result.outcome != CallIntentOutcome.skippedInFlight) {
          debugPrint(
              '📞 CallManager: Intent gate outcome=${result.outcome.name} callId=${result.callId}');
        }

        if (result.outcome == CallIntentOutcome.noIntent ||
            result.outcome == CallIntentOutcome.skippedInFlight ||
            result.outcome == CallIntentOutcome.validationFailed) {
          break;
        }
      }
    } catch (e) {
      debugPrint('CallManager: Error checking call intent: $e');
    }
  }

  void _setupAuthListener() {
    ever(_auth.isLoggedInRx, (loggedIn) {
      if (loggedIn) {
        _startSignaling();
      } else {
        _stopSignaling();
      }
    });

    if (_auth.isLoggedIn) {
      _startSignaling();
    }

    // Handle token refreshes to ensure signaling uses the new JWT
    // [Stage R]: Debounced Signaling Restart to avoid storming
    Timer? refreshDebounce;
    Supabase.instance.client.auth.onAuthStateChange.listen((data) {
      if (data.event == AuthChangeEvent.tokenRefreshed) {
        if (_auth.isLoggedIn) {
          refreshDebounce?.cancel();
          refreshDebounce = Timer(const Duration(seconds: 1), () {
            debugPrint(
                'CallManager: Token refreshed, re-starting signaling (Debounced).');
            _startSignaling();

            // [Sovereign Recovery]: Poke CommunicationController to refresh its active stream
            if (Get.isRegistered<CommunicationController>()) {
              Get.find<CommunicationController>().refreshSignaling();
            }
          });
        }
      }
    }, onError: (e) {
      debugPrint('CallManager: Auth state change error: $e');
    });
  }

  void _startSignaling() {
    _signalingSub?.cancel();
    _signalingSub = null;
    _shownCalls.clear();
    _signalingHadError = false;

    final userId = _auth.userId;
    if (userId.isEmpty) return;

    final generation = ++_signalingGeneration;

    _signalingSub = RetryWhenStream(
      () => _repo.watchUserCalls(userId),
      (error, stackTrace) {
        if (generation != _signalingGeneration) {
          return const Stream<void>.empty();
        }
        _signalingHadError = true;
        debugPrint('CallManager: Signaling retry due to error: $error');
        if (AppConfig.isStaleSessionError(error)) {
          AppLogger.warning(
              'CallManager: Signaling channel error, triggering recovery.',
              context: {'error': error.toString()});
          unawaited(_auth.recoverSession());
        }
        // [PHASE 03.27]: Immediately reconcile active call state from the
        // authoritative DB instead of leaving outgoing acceptance or remote
        // termination stranded during the retry backoff window.
        unawaited(_reconcileActiveCallFromDb(
          generation,
          reason: 'signaling_stream_error',
        ));
        return Stream.value(null).delay(const Duration(seconds: 5));
      },
    ).listen((calls) {
      if (generation != _signalingGeneration) return;
      if (!AppConfig.globalCallsEnabled) return;

      if (_signalingHadError) {
        _signalingHadError = false;
        CallDiagLogger.log(
          '[CALL_DIAG] CALL_MANAGER_STREAM_RECOVERED: gen=$generation, callCount=${calls.length}',
        );
        unawaited(_reconcileActiveCallFromDb(
          generation,
          reason: 'signaling_stream_recovered',
        ));
      }

      for (final call in calls) {
        // [GLOBAL_END_LISTENER]: Mandatory immediate cleanup for terminal statuses
        if (call.status.isTerminal) {
          _endedCallIds.add(call.id);
          _acceptanceCoordinator.markTerminal(call.id);
          if (currentSession.value?.id == call.id &&
              callStatus.value != CallStatus.ended) {
            CallDiagLogger.log(
                'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] DB_STREAM_TERMINAL | callId: ${call.id} | status: ${call.status.name}');
            debugPrint(
                '📞 CallManager: TERMINAL STATE detected via DB for ${call.id}. Closing all.');
            unawaited(terminateCall(status: call.status, fromRemote: true));
          }
          continue;
        }

        // [RESURRECTION_GUARD]: If this call has already been terminated locally or remotely, ignore late events
        if (_endedCallIds.contains(call.id)) {
          CallDiagLogger.log(
              'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] RESURRECTION_GUARD_HIT | callId: ${call.id} | status: ${call.status.name}');
          continue;
        }

        // [STALENESS_GUARD]: Ignore active calls older than 5 minutes if we aren't already in them.
        // This prevents "Ghost Calls" (old calls stuck in active status in DB) from triggering UI on app start.
        // [FIX]: We only guard against PAST calls (age > 0). Future calls (age < 0) are likely clock drift and should be processed.
        final age = DateTime.now().difference(call.createdAt);
        if (age.inSeconds > 300 && currentSession.value?.id != call.id) {
          // Silent skip for stale records to keep console clean
          continue;
        }

        // 1. Handle OUTGOING calls that are ACCEPTED (We are the Caller)
        if (call.senderId == userId &&
            (call.status == CallStatus.accepted ||
                call.status == CallStatus.ongoing)) {
          // If we are already connected, skip
          if (currentSession.value?.id == call.id &&
              (callStatus.value == CallStatus.ongoing)) {
            continue;
          }

          debugPrint('📞 CallManager: Outgoing call ${call.id} ACCEPTED.');
          unawaited(
            handleOutgoingAccepted(call, source: 'realtime_user_calls'),
          );
          continue;
        }

        // 2. Handle INCOMING calls (Strict DB Listener Only)
        if (call.receiverId == userId && call.status == CallStatus.ringing) {
          // Prevent double processing or overlapping calls
          if (_shownCalls.contains(call.id)) continue;
          if (currentSession.value != null &&
              callStatus.value != CallStatus.ended) {
            continue; // Busy
          }

          handleIncomingCall(call);
        }
      }
    }, onError: (e) {
      if (generation != _signalingGeneration) return;
      debugPrint('CallManager: Signaling subscription fatal error: $e');
    });
  }

  /// [PHASE 03.27]: Reconciles missed `accepted` or terminal states for the
  /// currently active call against the authoritative database record after a
  /// Realtime stream error or recovery.
  Future<void> _reconcileActiveCallFromDb(
    int expectedGeneration, {
    required String reason,
  }) async {
    if (expectedGeneration != _signalingGeneration) return;
    final active = currentSession.value;
    if (active == null || callStatus.value == CallStatus.ended) return;

    final activeCallId = active.id;
    try {
      final latest = await _repo.getById(activeCallId);
      if (expectedGeneration != _signalingGeneration) return;
      if (latest == null || currentSession.value?.id != activeCallId) return;

      if (latest.status.isTerminal) {
        _endedCallIds.add(latest.id);
        _acceptanceCoordinator.markTerminal(latest.id);
        if (callStatus.value != CallStatus.ended) {
          CallDiagLogger.log(
            '[CALL_DIAG] CALL_MANAGER_DB_RECONCILED: callId=${latest.id}, status=${latest.status.name}, reason=$reason',
          );
          await terminateCall(status: latest.status, fromRemote: true);
        }
        return;
      }

      final userId = _auth.userId;
      if (!isIncoming &&
          latest.senderId == userId &&
          (latest.status == CallStatus.accepted ||
              latest.status == CallStatus.ongoing) &&
          callStatus.value != CallStatus.ongoing) {
        CallDiagLogger.log(
          '[CALL_DIAG] CALL_MANAGER_DB_RECONCILED: callId=${latest.id}, status=${latest.status.name}, reason=$reason',
        );
        await handleOutgoingAccepted(latest, source: 'db_reconcile_$reason');
      }
    } catch (e) {
      debugPrint('CallManager: Active call DB reconciliation failed ($reason): $e');
    }
  }

  void _stopSignaling() {
    _signalingGeneration++;
    _signalingSub?.cancel();
    _signalingSub = null;
    _signalingHadError = false;
    _shownCalls.clear();
  }

  @override
  void onClose() {
    debugPrint('📞 CallManager: Service onClose (Permanent Cleanup)');
    _acceptanceCoordinator.unbindHandler();
    WidgetsBinding.instance.removeObserver(this);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      windowManager.removeListener(this);
    }
    unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
    unawaited(AppAudioService.instance.stop('call_incomming.mp3'));
    unawaited(stopNativeRingtone());
    _stopSignaling();
    stopTimeoutTimer();
    super.onClose();
  }

  Future<void> handleIncomingCall(CallSession session) async {
    // [GOVERNANCE]: Check with FeatureAssimilationLayer
    final callClient = Get.find<CallFeatureClient>();
    final canAccept = await callClient.startCall(session.id, [session.senderId],
        activateMedia: false);

    if (!canAccept) {
      debugPrint('🛑 CallManager: Incoming call REJECTED by Governance.');
      await updateCallStatus(session.id, CallStatus.rejected);
      return;
    }

    _shownCalls.add(session.id);
    currentSession.value = session;
    callStatus.value = CallStatus.ringing;
    isIncoming = true; // [MANDATORY_FIX]: Explicit pathway separation

    // Fetch caller profile for UI via hardened get_safe_profiles RPC (OP-12)
    Map<String, dynamic>? profile;
    if (session.senderId.trim().isNotEmpty) {
      try {
        final safeRows = await SupabaseUserRepository()
            .getSafeProfiles([session.senderId.trim()]);
        if (safeRows.isNotEmpty) {
          profile = safeRows.first;
        }
      } catch (e) {
        debugPrint('⚠️ CallManager: Safe caller profile RPC failed: $e');
      }
    }
    final callerName =
        profile?['full_name'] ?? profile?['username'] ?? 'مستخدم TalkMate';

    // [SOVEREIGN]: Request Lock & Ringing
    final metadata = CommSessionMetadata(
      sessionId: session.id,
      type: CommunicationSessionType.call,
      callerName: callerName,
      participantId: session.senderId,
      isVideo: session.isVideo,
    );
    final locked = await _engine.requestSessionLock(
        session.id, CommunicationSessionType.call,
        metadata: metadata);
    if (!locked) return;

    // [SIGNALING_FIX]: Ensure CommunicationController is subscribed IMMEDIATELY
    // This allows receiving "Cancel" signals and sending "Reject" signals via Realtime.
    CommunicationController ctrl;
    if (Get.isRegistered<CommunicationController>()) {
      ctrl = CommunicationController.instance;
    } else {
      ctrl = Get.put(CommunicationController(), permanent: true);
    }
    ctrl.sessionId.value = session.id;
    ctrl.sessionType.value = CommunicationSessionType.call;
    ctrl.manualSubscribe(session.id);

    await _engine.startRinging(session.id, CommunicationSessionType.call, true,
        metadata: metadata);

    // Show native CallKit UI
    await CallNotificationManager.instance.showIncomingCall(
      sessionId: session.id,
      senderId: session.senderId,
      senderName: callerName,
      avatar: profile?['avatar_url'],
      isVideo: session.isVideo,
    );

    // Native RingtoneController (CallForegroundService) owns incoming-call
    // ringtone playback on Android; only play Dart ringtone on non-Android
    // platforms when needed.
    if (CallNotificationManager.shouldPlayDartIncomingRingtone()) {
      await AppAudioService.instance.stopAll();
      unawaited(AppAudioService.instance.play('call_ringtone.mp3', loop: true));
    }

    // Signal UI to show Incoming Screen
    _engine.statusRx.value = CommSessionStatus.ringingIncoming;

    unawaited(_safeNavigate('/call_ringing', arguments: {
      'callId': session.id,
      'otherId': session.senderId,
      'isIncoming': true,
      'isVideo': session.isVideo,
    }));

    // [WINDOWS HARDENING]: Force show/focus for incoming call
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      await windowManager.setSkipTaskbar(false);
      await windowManager.setAlwaysOnTop(true);
      await windowManager.show();
      await windowManager.focus();
    }

    _startTimeoutTimer(session.id, isIncoming: true);
  }

  Future<void> handleOutgoingAccepted(
    CallSession session, {
    String source = 'realtime_user_calls',
  }) async {
    await _acceptanceCoordinator.notifyAccepted(
      callId: session.id,
      source: source,
      session: session,
    );
  }

  Future<void> _executeOutgoingAccepted(
    CallSession session, {
    required String source,
  }) async {
    // Guard against stale call or already-terminal state even if invoked late.
    if (_endedCallIds.contains(session.id) ||
        currentSession.value?.id != session.id ||
        isIncoming ||
        callStatus.value == CallStatus.ended ||
        callStatus.value == CallStatus.ongoing) {
      return;
    }

    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] OUTGOING_ACCEPTED | callId: ${session.id} | status: ${session.status.name} | source: $source');
    _timeoutTimer?.cancel();

    // Update local state
    callStatus.value = CallStatus.ongoing;
    currentSession.value = session;

    // Transition Engine
    _engine.statusRx.value = CommSessionStatus.connecting;

    // [PHASE 03.12]: Stop both outgoing ringtone and ringback immediately on acceptance
    await AppAudioService.instance.stop('call_ringtone.mp3');
    await AppAudioService.instance.stop('call_incomming.mp3');
    CallDiagLogger.log(
        '[CALL_DIAG] RINGTONE_STOPPED_ON_ACCEPT | callId: ${session.id} | source: $source');

    // [STABILIZATION]: Sync with CommunicationController immediately
    if (Get.isRegistered<CommunicationController>()) {
      final ctrl = Get.find<CommunicationController>();
      ctrl.sessionId.value = session.id;
      ctrl.sessionType.value = CommunicationSessionType.call;
      ctrl.isCameraOn.value = session.isVideo;
      ctrl.sessionName.value = session.isVideo
          ? 'Video Call'
          : 'Audio Call'; // Ensure sessionName is set
      ctrl.manualSubscribe(session.id);
    }
    if (Get.currentRoute != '/communication_live') {
      unawaited(_safeNavigate('/communication_live',
          arguments: {
            'sessionId': session.id,
            'type': CommunicationSessionType.call,
            'isInitiator': true,
            'isVideo': session.isVideo,
          },
          isOff:
              true)); // [FIX] Replace Ringing Screen to prevent auto-pop issues
    }
  }

  Future<void> stopNativeRingtone() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        const channel = MethodChannel('com.example.talkmate_ai/call_intent');
        await channel.invokeMethod('stopRingtone');
      } catch (e) {
        debugPrint('CallManager: Failed to stop native ringtone: $e');
      }
    }
  }

  void _startTimeoutTimer(String sessionId, {required bool isIncoming}) {
    _timeoutTimer?.cancel();
    CallDiagLogger.log('[CALL_DIAG] [${defaultTargetPlatform.name.toUpperCase()}] RINGING_WATCHDOG_ARMED | callId: $sessionId | isIncoming: $isIncoming | duration: 60s');
    _timeoutTimer = Timer(const Duration(seconds: 60), () async {
      if (currentSession.value?.id == sessionId) {
        final status = callStatus.value;
        final engineStatus = _engine.status;

        // Prevent timeout if we are already accepted, ongoing, or connecting (ICE phase)
        if (status == CallStatus.ringing &&
            engineStatus != CommSessionStatus.connecting &&
            engineStatus != CommSessionStatus.activeAudio &&
            engineStatus != CommSessionStatus.activeVideo) {
          debugPrint('CallManager: Call $sessionId timed out (Still Ringing after 60s).');
          CallDiagLogger.log('[CALL_DIAG] [${defaultTargetPlatform.name.toUpperCase()}] RINGING_WATCHDOG_EXPIRED | callId: $sessionId');

          // [SIGNALING_FIX]: Broadcast explicit rejection signal via Realtime
          // This ensures Android receives the call_end event even if DB stream is slow.
          if (Get.isRegistered<CommunicationController>()) {
            Get.find<CommunicationController>()
                .sendTerminationSignal(sessionId, reason: 'ringing_timeout_60s');
          }

          await updateCallStatus(
              sessionId, isIncoming ? CallStatus.missed : CallStatus.rejected);
          await terminateCall(reason: 'ringing_timeout_60s');
        } else {
          debugPrint(
              'CallManager: Ringing timeout bypassed (Status: ${status.name}, Engine: ${engineStatus.name})');
        }
      }
    });
  }

  void stopTimeoutTimer() {
    if (_timeoutTimer != null) {
      CallDiagLogger.log('[CALL_DIAG] [${defaultTargetPlatform.name.toUpperCase()}] RINGING_WATCHDOG_CANCELLED');
      _timeoutTimer?.cancel();
      _timeoutTimer = null;
    }
  }

  void resumeTimeout(String sessionId) {
    if (currentSession.value?.id == sessionId &&
        callStatus.value != CallStatus.ongoing &&
        callStatus.value != CallStatus.ended) {
      debugPrint('CallManager: Resuming timeout due to connectivity issues.');
      final isIncoming = currentSession.value?.senderId !=
          Supabase.instance.client.auth.currentUser?.id;
      _startTimeoutTimer(sessionId, isIncoming: isIncoming);
    }
  }

  /// Start an outgoing call (Pathway 1)
  Future<void> startOutgoingCall(
      {required String calleeId, required bool isVideo}) async {
    // [SOVEREIGN_RECOVERY]: If local session is null but engine is busy, force a cleanup
    // [FIX]: Check BEFORE startCall to avoid cleanup killing the new call's lock
    if (_engine.isBusy && currentSession.value == null) {
      debugPrint(
          '⚠️ CallManager: Engine busy but no local session. Forcing cleanup...');
      await terminateCall(status: CallStatus.ended);
    }

    // [GOVERNANCE]: Check with FeatureAssimilationLayer
    final callClient = Get.find<CallFeatureClient>();
    final canCall = await callClient.startCall(
        'outgoing_${DateTime.now().millisecondsSinceEpoch}', [calleeId],
        activateMedia: true);

    if (!canCall) {
      Get.snackbar(
          'التزام دستوري', 'تم تعليق المكالمة بناءً على قرارات الحوكمة',
          snackPosition: SnackPosition.BOTTOM);
      return;
    }

    if (currentSession.value != null && callStatus.value != CallStatus.ended) {
      Get.snackbar('خطأ', 'هناك مكالمة نشطة بالفعل');
      return;
    }

    try {
      // 1. Create Call Record
      isIncoming = false; // [MANDATORY_FIX]: Mark as outgoing session
      final userId = _auth.userId;
      final call = await _repo.createCall(
        senderId: userId,
        receiverId: calleeId,
        isVideo: isVideo,
      );

      final sessionId = call.id;

      // Update Manager State
      currentSession.value = call;
      callStatus.value = CallStatus.ringing;
      _acceptanceCoordinator.registerOutgoingCall(sessionId);

      // [SOVEREIGN]: Lock resources and start ringing state
      final metadata = CommSessionMetadata(
        sessionId: sessionId,
        type: CommunicationSessionType.call,
        participantId: calleeId,
        isVideo: isVideo,
      );
      final locked = await _engine.requestSessionLock(
          sessionId, CommunicationSessionType.call,
          metadata: metadata);
      if (!locked) return;

      // Prepare CommunicationController (Initiator/Caller side)
      if (Get.isRegistered<CommunicationController>()) {
        final ctrl = Get.find<CommunicationController>();
        unawaited(ctrl.startInitiatorSequence(sessionId, calleeId, isVideo));
      }

      await _engine.startRinging(
          sessionId, CommunicationSessionType.call, false,
          metadata: metadata);

      unawaited(_safeNavigate('/call_ringing', arguments: {
        'callId': sessionId,
        'otherId': calleeId,
        'isIncoming': false,
        'isVideo': isVideo,
      }));

      // [Initiating Signaling Phase]: Only for outgoing calls
      if (!isIncoming) {
        debugPrint(
            '🚀 CallManager: [Initiating Signaling Phase] for outgoing call.');
        _startTimeoutTimer(sessionId, isIncoming: false);
      }
    } catch (e) {
      debugPrint('CallManager: startOutgoingCall failed: $e');
      rethrow;
    }
  }

  /// [CONSTITUTIONAL AUTHORITY]: Centralized method for database status updates.
  /// Only this class should modify the call status to ensure a single reason for state changes.
  Future<void> updateCallStatus(String sessionId, CallStatus status) async {
    debugPrint('🏛️ State Authority: Updating DB -> ${status.name}');
    await _repo.updateStatus(sessionId, status);
  }

  /// Global end call (Unified entry point)
  /// Executes a targeted notification Decline for [callId].
  ///
  /// When the local session matches [callId], delegates to [terminateCall].
  /// When there is no active local session (or a different call is active),
  /// performs a targeted conditional rejection in Supabase without disturbing
  /// any unrelated active call.
  Future<BackgroundDeclineOutcome> executeTargetedNotificationDecline(
    String callId, {
    BackgroundDeclineExecutor? executor,
  }) async {
    final activeId = currentSession.value?.id;
    if (activeId != null && activeId == callId) {
      await terminateCall(
        status: CallStatus.rejected,
        securityContext: callId,
        reason: 'native_notification_decline',
      );
      return BackgroundDeclineOutcome.confirmedRejected;
    }

    final resolvedExecutor = executor ??
        BackgroundDeclineExecutor(
      getAuthenticatedUserId: () =>
          Supabase.instance.client.auth.currentUser?.id,
      conditionalRejectCall: (targetCallId, userId) async {
        final rows = await Supabase.instance.client
            .from('calls')
            .update({
              'status': 'rejected',
              'ended_at': DateTime.now().toUtc().toIso8601String(),
            })
            .eq('id', targetCallId)
            .eq('receiver_id', userId)
            .eq('status', 'ringing')
            .select('id, status');
        return List<Map<String, dynamic>>.from(rows);
      },
      fetchCallStatus: (targetCallId) async {
        final row = await Supabase.instance.client
            .from('calls')
            .select('status')
            .eq('id', targetCallId)
            .maybeSingle();
        return row?['status'] as String?;
      },
    );
    return resolvedExecutor.execute(callId);
  }

  /// Cleans up local ringing/notification resources for a stale incoming [callId]
  /// without disturbing any unrelated active call session.
  Future<void> cleanupStaleIncomingCall(String callId) async {
    final activeId = currentSession.value?.id;
    if (activeId != null && activeId != callId) {
      return;
    }
    unawaited(stopNativeRingtone());
    unawaited(CallNotificationManager.instance.endAllCalls());
    unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
    stopTimeoutTimer();
  }

  Future<void> terminateCall({
    CallStatus status = CallStatus.ended,
    bool fromRemote = false,
    String? securityContext,
    String reason = 'manual',
  }) async {
    final session = currentSession.value;
    final sessionId = session?.id ?? securityContext ?? 'unknown';

    // [SessionGuard]
    if (securityContext != null &&
        securityContext.isNotEmpty &&
        session != null &&
        securityContext != session.id) {
      debugPrint(
          '🛡️ CallManager Guard: Ignoring terminate for mismatch context ($securityContext vs ${session.id})');
      return;
    }

    if (sessionId != 'unknown') {
      _endedCallIds.add(sessionId);
      _acceptanceCoordinator.markTerminal(sessionId);
    }

    // [STATE_GUARD]: Prevent late timeouts from killing active calls
    if (reason == 'timeout' &&
        (callStatus.value == CallStatus.ongoing ||
            callStatus.value == CallStatus.accepted)) {
      debugPrint(
          '🛡️ CallManager Guard: Ignoring TIMEOUT termination because status is ${callStatus.value.name}');
      return;
    }

    // If already terminated and session is null, ensure idempotency
    if (currentSession.value == null && callStatus.value == CallStatus.ended) {
      if (reason == 'manual') {
        await cleanupStaleIncomingCall(sessionId);
      }
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] TERMINATE_IGNORED_ALREADY_ENDED | callId: $sessionId | reason: $reason');
      debugPrint(
          '🛡️ CallManager: terminateCall called on already ended session ($sessionId), idempotent no-op.');
      return;
    }

    if (_isTerminating) {
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] TERMINATE_IGNORED_IN_PROGRESS | callId: $sessionId | reason: $reason');
      return;
    }
    _isTerminating = true;

    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] TERMINATE_ENTERED | callId: $sessionId | status: ${status.name} | remote: $fromRemote | reason: $reason | context: $securityContext');
    debugPrint(
        '📞 CallManager: Global Terminate triggered (Session: $sessionId, Status: $status, Remote: $fromRemote, Reason: $reason)');

    // 1. Stop Ringtones & Notifications IMMEDIATELY
    unawaited(stopNativeRingtone());
    unawaited(CallNotificationManager.instance.endAllCalls());
    unawaited(AppAudioService.instance.stop('call_ringtone.mp3'));
    unawaited(AppAudioService.instance.stop('call_incomming.mp3'));
    stopTimeoutTimer();

    // 2. Clear UI Overlays (Sheets, Dialogs)
    if (_isAppReady && (Get.isOverlaysOpen || Get.isBottomSheetOpen == true)) {
      Get.back();
    }

    // 3. Delegate to CommunicationController for WebRTC & Hardware cleanup
    try {
      if (Get.isRegistered<CommunicationController>()) {
        final SessionLifecycle ctrl = Get.find<CommunicationController>();
        // [SYMMETRY_FIX]: Broadcast termination signal to peer if we are the initiator of end
        if (!fromRemote && sessionId != 'unknown') {
          Get.find<CommunicationController>()
              .sendTerminationSignal(sessionId, reason: reason);
        }
        await ctrl.leaveSession(
          reason: fromRemote ? 'remote_terminate' : reason,
          securityContext: sessionId,
        ); // Blocking cleanup

        // [FIX]: Ensure audio is stopped even if ctrl.leaveSession threw or took time
        unawaited(AppAudioService.instance.stopAll());
      }
    } catch (e) {
      debugPrint('CallManager: Error during controller leaveSession: $e');
    } finally {
      _isTerminating = false; // Reset lock after all cascades are done
    }

    // 4. Update DB status if it's not already terminal and we didn't get this from remote
    // [CRITICAL FIX]: Await DB update with error logging so network failures are not masked
    if (sessionId != 'unknown' &&
        !fromRemote &&
        callStatus.value != CallStatus.ended) {
      try {
        CallDiagLogger.log(
            'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] DB_UPDATE_STATUS_ATTEMPT | callId: $sessionId | status: ${status.name}');
        await updateCallStatus(sessionId, status);
        CallDiagLogger.log(
            'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] DB_UPDATE_STATUS_SUCCESS | callId: $sessionId | status: ${status.name}');
      } catch (e) {
        CallDiagLogger.log(
            'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] DB_UPDATE_STATUS_ERROR | callId: $sessionId | error: $e');
        debugPrint(
            '🚨 CallManager: Failed to update call status to ${status.name} in remote DB: $e');
      }
    }

    // 5. Release Platform Resources
    unawaited(_engine.endSession(_auth.userId));
    unawaited(CallForegroundService.stop());

    // 6. Visual Transition - Leave call screens
    if (_isAppReady) {
      Get.until((route) {
        final name = route.settings.name;
        // Stop if we hit any base screen
        if (name == '/main' ||
            name == '/chats' ||
            name == '/login' ||
            name == '/onboarding' ||
            name == '/settings' ||
            name == '/calls' ||
            name == '/profile') {
          return true;
        }

        // Stop if it's NOT a call screen
        final routeName = name ?? '';
        final isCallScreen = routeName.contains('call') ||
            routeName.contains('communication') ||
            routeName.contains('IncomingCallScreen') ||
            routeName.contains('CommunicationLiveScreen') ||
            routeName.contains('CallRingingScreen');

        // [HARDENING]: Specifically allow base screens even if they accidentally contain 'call'
        if (routeName == '/main' || routeName == '/chats') return true;

        return !isCallScreen;
      });

      // [FALLBACK]: If we are stuck on a blank screen (last route) or somehow still on a call screen
      // after the flush, forcefully return to the main application wrapper.
      final current = Get.currentRoute;
      final stillOnCall = current.isEmpty ||
          current == '/' ||
          current.contains('call') ||
          current.contains('communication');

      if (stillOnCall) {
        debugPrint(
            '📞 CallManager: Navigation stack exhausted or still on call screen ($current). Force returning to /main.');
        Get.offAllNamed(_auth.isLoggedIn ? '/main' : '/login')?.ignore();
      }
    }

    // [WINDOWS HARDENING]: Ensure we are not stuck on top
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      unawaited(windowManager.setAlwaysOnTop(false));
      unawaited(windowManager.setSkipTaskbar(false));
    }

    // 7. Reset local state last
    _logMetrics(sessionId, status);
    currentSession.value = null;
    callStatus.value = CallStatus.ended; // Always terminal local state
  }

  /// Accepts the current ringing call (Hardened for background/indirect calls)
  Future<void> acceptCall({String? callId}) async {
    CallSession? session = currentSession.value;

    if (session != null && callId != null && session.id != callId) {
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_IGNORED_SESSION_CONFLICT | requested: $callId | active: ${session.id}');
      return;
    }

    // [STABILIZATION]: If session is missing (Android background/foreground accept), try to restore it
    if (session == null && callId != null) {
      debugPrint(
          '📞 CallManager: [RESTORE] Fetching call $callId for acceptance...');
      final restored = await _repo.getById(callId);
      if (restored != null && !restored.status.isTerminal) {
        session = restored;
        currentSession.value = session;
        callStatus.value = CallStatus.ringing;
      } else if (restored != null && restored.status.isTerminal) {
        CallDiagLogger.log(
            'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_IGNORED_TERMINAL | callId: $callId | status: ${restored.status.name}');
        return;
      }
    }

    if (session == null) {
      CallDiagLogger.log(
          'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_FAILED_NO_SESSION | callId: $callId');
      debugPrint(
          '🚨 CallManager: acceptCall failed - No active session found.');
      return;
    }

    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_START | callId: ${session.id}');
    debugPrint('📞 CallManager: Starting 3-Stage Acceptance Handshake...');

    // Stage 1: Stop bells & whistles
    unawaited(stopNativeRingtone());
    unawaited(CallNotificationManager.instance.endAllCalls());
    stopTimeoutTimer();

    // Stage 2: DB Transition to ACCEPTED
    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_DB_UPDATE_ATTEMPT | callId: ${session.id}');
    await updateCallStatus(session.id, CallStatus.accepted);
    CallDiagLogger.log(
        'CALL_DIAG: [${defaultTargetPlatform.name.toUpperCase()}] ACCEPT_CALL_DB_UPDATE_SUCCESS | callId: ${session.id}');

    // Stage 3: Sovereign Media Preparation
    CommunicationController ctrl;
    if (Get.isRegistered<CommunicationController>()) {
      ctrl = CommunicationController.instance;
      ctrl.sessionId.value = session.id; // Ensure sessionId is set
      ctrl.sessionType.value =
          CommunicationSessionType.call; // [FIX]: Ensure sessionType is set
      ctrl.sessionName.value = session.isVideo
          ? 'Video Call'
          : 'Audio Call'; // Ensure sessionName is set
      ctrl.statusRx.value =
          CommSessionStatus.ringingIncoming; // Ensure status is set
    } else {
      ctrl = Get.put(CommunicationController(), permanent: true);
      ctrl.sessionId.value = session.id;
      ctrl.sessionType.value =
          CommunicationSessionType.call; // [FIX]: Ensure sessionType is set
      ctrl.sessionName.value = session.isVideo ? 'Video Call' : 'Audio Call';
      ctrl.statusRx.value = CommSessionStatus.ringingIncoming;
    }

    // Handover to Sovereign Controller for Prepare & Bind
    await ctrl.acceptCall();
  }

  void onCallConnected() {
    _callStartTime = DateTime.now();
  }

  void onCallEndedManually(String sessionId) {
    if (currentSession.value?.id == sessionId) {
      _logMetrics(sessionId, CallStatus.ended);
      currentSession.value = null;
      callStatus.value = CallStatus.ended;
    }
  }

  void _logMetrics(String sessionId, CallStatus status) {
    final now = DateTime.now();
    final duration =
        _callStartTime != null ? now.difference(_callStartTime!).inSeconds : 0;

    debugPrint(
        'CALL_METRICS: { id: $sessionId, duration: $duration, status: ${status.name} }');
    _callStartTime = null;
  }

  /// [SAFETY_GUARD]: Helper to ensure navigation only happens when the navigator is ready.
  Future<void> _safeNavigate(String route,
      {dynamic arguments, bool isOff = false}) async {
    final bool isGetXReady = Get.key.currentState != null;

    if (_isAppReady && isGetXReady) {
      // [SAFETY_GUARD]: Prevent duplicate navigation pushes
      if (Get.currentRoute == route) return;

      if (isOff) {
        Get.offNamed(route, arguments: arguments)?.ignore();
      } else {
        Get.toNamed(route, arguments: arguments)?.ignore();
      }
    } else {
      debugPrint(
          '📞 CallManager: Deferring navigation to $route (Ready: $_isAppReady, Context: $isGetXReady).');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _safeNavigate(route, arguments: arguments, isOff: isOff);
      });
    }
  }
}
