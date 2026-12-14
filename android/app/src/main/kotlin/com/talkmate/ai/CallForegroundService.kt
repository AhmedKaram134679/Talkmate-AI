package com.talkmate.ai

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat

class CallForegroundService : Service() {

    companion object {
        const val ACTION_START_RINGING = "ACTION_START_RINGING"
        const val ACTION_START_ACTIVE_CALL = "ACTION_START_ACTIVE_CALL"
        const val ACTION_STOP_SERVICE = "ACTION_STOP_SERVICE"
        const val ACTION_DECLINE_CALL = "ACTION_DECLINE_CALL"

        // Thread-safe storage for pending action to propagate to Flutter
        @Volatile
        var pendingCallAction: MutableMap<String, String>? = null

        private val bgDeclineLock = Any()
        @Volatile
        private var activeBgDeclineCallId: String? = null
        private const val BG_DECLINE_TIMEOUT_MS = 15_000L
        private const val CONNECTED_DECLINE_HANDOFF_MS = 4_000L
        private val connectedHandoffHandler = android.os.Handler(android.os.Looper.getMainLooper())
        private val connectedHandoffRunnables = mutableMapOf<String, Runnable>()

        private val declineCoordinator = DeclineCoordinator(
            notifyConnected = { _ -> MainActivity.notifyPendingCallAction() },
            scheduleHandoffTimeout = { callId, _, onTimeout ->
                val runnable = Runnable {
                    synchronized(bgDeclineLock) {
                        connectedHandoffRunnables.remove(callId)
                    }
                    Log.w("CallService", "CONNECTED_DECLINE_HANDOFF_TIMEOUT callId=$callId -> fallback")
                    onTimeout()
                }
                synchronized(bgDeclineLock) {
                    connectedHandoffRunnables[callId] = runnable
                }
                connectedHandoffHandler.postDelayed(runnable, CONNECTED_DECLINE_HANDOFF_MS)
            },
            cancelHandoffTimeout = { callId ->
                val runnable = synchronized(bgDeclineLock) {
                    connectedHandoffRunnables.remove(callId)
                }
                if (runnable != null) {
                    connectedHandoffHandler.removeCallbacks(runnable)
                }
            },
            launchFallback = { callId, _ ->
                activeServiceInstance?.executeBackgroundDecline(callId)
            },
            clearPendingActionIfMatching = { callId ->
                synchronized(bgDeclineLock) {
                    if (pendingCallAction?.get("callId") == callId) {
                        pendingCallAction = null
                    }
                }
            }
        )

        @Volatile
        private var activeServiceInstance: CallForegroundService? = null

        fun reportConnectedDeclineResult(
            callId: String,
            operationId: String,
            acknowledge: Boolean,
            outcome: String
        ): Boolean {
            val accepted = declineCoordinator.onConnectedResult(callId, operationId, acknowledge, outcome)
            if (accepted) {
                Log.d("CallService", "CONNECTED_DECLINE_COMPLETED callId=$callId ack=$acknowledge outcome=$outcome")
            } else {
                Log.d("CallService", "CONNECTED_DECLINE_LATE_IGNORED callId=$callId outcome=$outcome")
            }
            return accepted
        }

        private const val CHANNEL_RINGING = "calls_ringing_v1"
        private const val CHANNEL_ACTIVE = "calls_active_v1"
        
        private const val NOTIFICATION_ID_RINGING = 2024
        private const val NOTIFICATION_ID_ACTIVE = 2025
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: return START_NOT_STICKY
        val callId = intent.getStringExtra("call_id") ?: "unknown"
        val senderId = intent.getStringExtra("sender_id") ?: "unknown"
        val callerName = intent.getStringExtra("caller_name") ?: "TalkMate User"
        val isVideo = intent.getBooleanExtra("is_video", false)

        Log.d("CallService", "Command received: $action for call $callId")

        when (action) {
            ACTION_START_RINGING -> handleStartRinging(callerName, isVideo, callId, senderId)
            ACTION_START_ACTIVE_CALL -> handleStartActive(callerName, isVideo, callId, senderId)
            ACTION_DECLINE_CALL -> handleDecline(callId)
            ACTION_STOP_SERVICE -> handleStop(callId)
        }

        return START_NOT_STICKY
    }

    private fun handleDecline(callId: String) {
        activeServiceInstance = this
        if (callId != "unknown") {
            synchronized(bgDeclineLock) {
                pendingCallAction = mutableMapOf(
                    "action" to "decline",
                    "callId" to callId,
                    "operationId" to "$callId:decline"
                )
            }
            val started = declineCoordinator.startDecline(callId)
            if (!started) {
                Log.d("CallService", "DECLINE_DUPLICATE_IGNORED for $callId")
            }
        }
        stopServiceAndRingtone()
    }

    private fun executeBackgroundDecline(callId: String) {
        synchronized(bgDeclineLock) {
            if (activeBgDeclineCallId == callId) {
                Log.d("CallService", "BG_DECLINE_DUPLICATE_IGNORED for $callId")
                return
            }
            activeBgDeclineCallId = callId
        }

        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        mainHandler.post {
            var engine: io.flutter.embedding.engine.FlutterEngine? = null
            val cleanedUp = java.util.concurrent.atomic.AtomicBoolean(false)

            val cleanup = { acknowledge: Boolean, reason: String ->
                if (cleanedUp.compareAndSet(false, true)) {
                    declineCoordinator.onFallbackComplete(callId, "$callId:decline", acknowledge)
                    synchronized(bgDeclineLock) {
                        if (acknowledge && pendingCallAction?.get("callId") == callId) {
                            pendingCallAction = null
                        }
                        if (activeBgDeclineCallId == callId) {
                            activeBgDeclineCallId = null
                        }
                    }
                    Log.d("CallService", "BG_DECLINE_ENGINE_DESTROYED callId=$callId ack=$acknowledge reason=$reason")
                    try {
                        engine?.destroy()
                    } catch (_: Exception) {}
                }
            }

            val timeoutRunnable = Runnable {
                Log.w("CallService", "BG_DECLINE_TIMEOUT callId=$callId")
                cleanup(false, "timeout")
            }

            try {
                Log.d("CallService", "BG_DECLINE_ENGINE_START callId=$callId")
                val loader = io.flutter.FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)

                engine = io.flutter.embedding.engine.FlutterEngine(applicationContext)
                val channel = io.flutter.plugin.common.MethodChannel(
                    engine.dartExecutor.binaryMessenger,
                    "com.example.talkmate_ai/background_decline"
                )

                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "getPendingDecline" -> {
                            val current = pendingCallAction
                            if (current != null && current["callId"] == callId) {
                                result.success(mapOf("callId" to callId, "operationId" to "$callId:decline"))
                            } else {
                                result.success(null)
                            }
                        }
                        "reportDeclineResult" -> {
                            mainHandler.removeCallbacks(timeoutRunnable)
                            val args = call.arguments as? Map<*, *>
                            val ack = args?.get("acknowledge") == true
                            val outcome = args?.get("outcome")?.toString() ?: "unknown"
                            result.success(true)
                            cleanup(ack, outcome)
                        }
                        else -> result.notImplemented()
                    }
                }

                mainHandler.postDelayed(timeoutRunnable, BG_DECLINE_TIMEOUT_MS)
                val entrypoint = io.flutter.embedding.engine.dart.DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    "package:talkmate_ai/services/call/background_decline_handler.dart",
                    "backgroundDeclineMain"
                )
                engine.dartExecutor.executeDartEntrypoint(entrypoint)
            } catch (e: Exception) {
                mainHandler.removeCallbacks(timeoutRunnable)
                Log.e("CallService", "Background decline bridge error: ${e.message}")
                cleanup(false, "exception")
            }
        }
    }

    private fun handleStop(callId: String) {
        if (callId != "unknown") {
            pendingCallAction = mutableMapOf(
                "action" to "end",
                "callId" to callId
            )
        }
        stopServiceAndRingtone()
    }

    private fun stopServiceAndRingtone() {
        RingtoneController.stop()
        stopForeground(true)
        stopSelf()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        Log.d("CallService", "onTaskRemoved: application task swiped from Recents.")
        // If the service is ringing (incoming call hasn't been answered yet),
        // stop the ringtone and service so it does not ring orphaned in the background.
        // For an ongoing active call, the foreground service stays alive with its ongoing notification.
        if (RingtoneController.isRinging) {
            Log.d("CallService", "Stopping orphaned ringing onTaskRemoved")
            stopServiceAndRingtone()
        }
    }

    private fun handleStartRinging(callerName: String, isVideo: Boolean, callId: String, senderId: String) {
        createRingingChannel()
        
        // Ensure Active Notification is hidden if present
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(NOTIFICATION_ID_ACTIVE)

        val notification = buildRingingNotification(callerName, isVideo, callId, senderId)
        
        startForegroundSafe(NOTIFICATION_ID_RINGING, notification)
        
        // Ringtone playback
        RingtoneController.start(this)
    }

    private fun handleStartActive(callerName: String, isVideo: Boolean, callId: String, senderId: String) {
        createActiveChannel()
        
        // Stop Ringtone explicitly
        RingtoneController.stop()

        // Cancel Ringing Notification
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(NOTIFICATION_ID_RINGING)

        val notification = buildActiveNotification(callerName, isVideo, callId, senderId)

        // An active call captures the microphone (and camera for video)
        var activeType = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL or
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        if (isVideo) {
            activeType = activeType or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        }

        startForegroundSafe(NOTIFICATION_ID_ACTIVE, notification, activeType)
    }

    private fun startForegroundSafe(
        id: Int,
        notification: Notification,
        serviceType: Int = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(id, notification, serviceType)
        } else {
            startForeground(id, notification)
        }
    }

    private fun createRingingChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_RINGING,
                "Incoming Calls",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Incoming call notifications"
                setSound(null, null) 
                enableLights(true)
                enableVibration(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(channel)
        }
    }

    private fun createActiveChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ACTIVE,
                "Active Calls",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                description = "Ongoing active call"
                setSound(null, null)
                enableLights(false)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(channel)
        }
    }

    private fun buildRingingNotification(callerName: String, isVideo: Boolean, callId: String, senderId: String): Notification {
        // Notification tap / full-screen Intent: opens ringing screen without auto-accepting
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            data = android.net.Uri.parse("talkmate://call/$callId/open")
            putExtra("route", "/call_ringing")
            putExtra("callId", callId)
            putExtra("otherId", senderId)
            putExtra("callerName", callerName)
            putExtra("isIncoming", true)
            putExtra("isVideo", isVideo)
            putExtra("action", "open")
        }
        val openPendingIntent = PendingIntent.getActivity(
            this,
            ("open:$callId").hashCode(),
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // Answer action Intent: opens MainActivity and executes Accept flow for this exact callId
        val acceptIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            data = android.net.Uri.parse("talkmate://call/$callId/accept")
            putExtra("route", "/call_ringing")
            putExtra("callId", callId)
            putExtra("otherId", senderId)
            putExtra("callerName", callerName)
            putExtra("isIncoming", true)
            putExtra("isVideo", isVideo)
            putExtra("action", "accept")
        }
        val acceptPendingIntent = PendingIntent.getActivity(
            this,
            ("accept:$callId").hashCode(),
            acceptIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        // Decline action Intent: sends stop command to CallForegroundService with exact call_id
        val declineIntent = Intent(this, CallForegroundService::class.java).apply {
            action = ACTION_DECLINE_CALL
            data = android.net.Uri.parse("talkmate://call/$callId/decline")
            putExtra("call_id", callId)
        }
        val declinePendingIntent = PendingIntent.getService(
            this,
            ("decline:$callId").hashCode(),
            declineIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_RINGING)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Incoming Call")
            .setContentText("$callerName is calling...")
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setFullScreenIntent(openPendingIntent, true)
            .setContentIntent(openPendingIntent)
            .addAction(android.R.drawable.ic_menu_call, "Answer", acceptPendingIntent)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Decline", declinePendingIntent)
            .setOngoing(true)
            .setAutoCancel(false)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .build()
    }

    private fun buildActiveNotification(callerName: String, isVideo: Boolean, callId: String, senderId: String): Notification {
        val activeIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val activePendingIntent = PendingIntent.getActivity(
            this, 1003, activeIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val endCallIntent = Intent(this, CallForegroundService::class.java).apply {
            action = ACTION_STOP_SERVICE
            putExtra("call_id", callId)
        }
        val endCallPendingIntent = PendingIntent.getService(
            this, 1004, endCallIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_ACTIVE)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Ongoing Call")
            .setContentText("Talking with $callerName")
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setContentIntent(activePendingIntent)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "End Call", endCallPendingIntent)
            .setOngoing(true)
            .setUsesChronometer(true)
            .build()
    }

    override fun onDestroy() {
        Log.d("CallService", "Service Destroyed - Stopping Ringtone")
        RingtoneController.stop()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
