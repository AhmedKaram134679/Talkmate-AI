package com.talkmate.ai

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.util.Log
import org.webrtc.AudioTrack

class MainActivity : FlutterActivity() {
    companion object {
        @Volatile
        private var activeCallIntentChannel: MethodChannel? = null

        @Volatile
        private var activeActivity: MainActivity? = null

        fun notifyPendingCallAction(): Boolean {
            val activity = activeActivity ?: return false
            val channel = activeCallIntentChannel ?: return false
            activity.runOnUiThread {
                channel.invokeMethod("onPendingCallAction", null)
            }
            return true
        }
    }

    private val CHANNEL = "com.example.talkmate_ai/call_intent"
    private val MAX_PENDING_CALL_EVENTS = 8
    private var audioRouter: NativeAudioRouter? = null
    private var callIntentChannel: MethodChannel? = null
    private val intentLock = Any()
    private val pendingCallQueue = ArrayDeque<MutableMap<String, Any?>>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        audioRouter = NativeAudioRouter(this)

        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    private fun extractCallData(intent: Intent?): MutableMap<String, Any?>? {
        if (intent == null || !intent.hasExtra("callId")) return null
        val callId = intent.getStringExtra("callId")?.trim()
        if (callId.isNullOrEmpty()) return null

        val action = intent.getStringExtra("action")?.trim()?.takeIf { it.isNotEmpty() } ?: "open"
        val data = mutableMapOf<String, Any?>()
        data["callId"] = callId
        data["otherId"] = intent.getStringExtra("otherId")?.trim()
        data["callerName"] = intent.getStringExtra("callerName")
        data["isIncoming"] = intent.getBooleanExtra("isIncoming", false)
        data["isVideo"] = intent.getBooleanExtra("isVideo", false)
        data["route"] = intent.getStringExtra("route")?.takeIf { it.isNotBlank() } ?: "/call_ringing"
        data["action"] = action
        data["eventId"] = "$callId:$action"
        return data
    }

    private fun clearIntentExtras(targetIntent: Intent?) {
        targetIntent?.removeExtra("callId")
        targetIntent?.removeExtra("otherId")
        targetIntent?.removeExtra("callerName")
        targetIntent?.removeExtra("isIncoming")
        targetIntent?.removeExtra("isVideo")
        targetIntent?.removeExtra("route")
        targetIntent?.removeExtra("action")
    }

    private fun handleIntent(intent: Intent?) {
        val data = extractCallData(intent) ?: return

        // Restrict keyguard dismiss and screen-wake strictly to incoming call intents (A4, A9)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
            val keyguardManager = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            keyguardManager.requestDismissKeyguard(this, null)
        }

        val channelToNotify: MethodChannel?
        synchronized(intentLock) {
            val eventId = data["eventId"] as? String
            if (eventId != null) {
                pendingCallQueue.removeAll { (it["eventId"] as? String) == eventId }
            }
            if (pendingCallQueue.size >= MAX_PENDING_CALL_EVENTS) {
                pendingCallQueue.removeFirst()
            }
            pendingCallQueue.addLast(data)
            channelToNotify = callIntentChannel
        }

        // Notify Flutter (if initialized) to pull pendingCallQueue via getCallIntent.
        // Events stay retained until Flutter explicitly acknowledges the exact eventId.
        channelToNotify?.let { channel ->
            runOnUiThread {
                channel.invokeMethod("onCallIntent", null)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        synchronized(intentLock) {
            callIntentChannel = channel
            activeCallIntentChannel = channel
            activeActivity = this
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getCallIntent" -> {
                    val data = synchronized(intentLock) {
                        if (pendingCallQueue.isEmpty()) {
                            extractCallData(intent)?.let { extracted ->
                                pendingCallQueue.addLast(extracted)
                            }
                        }
                        pendingCallQueue.firstOrNull()?.let { HashMap(it) }
                    }
                    result.success(data)
                }
                "clearCallIntent" -> {
                    val ackEventId = call.argument<String>("eventId")?.trim()
                    synchronized(intentLock) {
                        if (!ackEventId.isNullOrEmpty()) {
                            pendingCallQueue.removeAll { (it["eventId"] as? String) == ackEventId }
                            val currentIntentEventId = extractCallData(intent)?.get("eventId") as? String
                            if (currentIntentEventId == ackEventId) {
                                clearIntentExtras(intent)
                            }
                        } else {
                            if (pendingCallQueue.isNotEmpty()) {
                                pendingCallQueue.removeFirst()
                            }
                            clearIntentExtras(intent)
                        }
                    }
                    result.success(true)
                }
                "getPendingCallAction" -> {
                    val action = CallForegroundService.pendingCallAction
                    result.success(action)
                }
                "reportConnectedDeclineResult" -> {
                    val args = call.arguments as? Map<*, *>
                    val callId = args?.get("callId")?.toString() ?: ""
                    val operationId = args?.get("operationId")?.toString() ?: ""
                    val acknowledge = args?.get("acknowledge") == true
                    val outcome = args?.get("outcome")?.toString() ?: "unknown"
                    val accepted = CallForegroundService.reportConnectedDeclineResult(
                        callId = callId,
                        operationId = operationId,
                        acknowledge = acknowledge,
                        outcome = outcome
                    )
                    result.success(accepted)
                }
                "stopRingtone" -> {
                    // Legacy support
                    RingtoneController.stop()
                    val stopIntent = Intent(this, CallForegroundService::class.java)
                    stopIntent.action = CallForegroundService.ACTION_STOP_SERVICE
                    startService(stopIntent)
                    result.success(true)
                }
                "stopIncomingScreen" -> {
                    RingtoneController.stop()
                    val stopIntent = Intent(this, CallForegroundService::class.java)
                    stopIntent.action = CallForegroundService.ACTION_STOP_SERVICE
                    startService(stopIntent)
                    result.success(true)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }

        // [NATIVE_AUDIO_HARDENING]: Professional PCM Sink Channel (Simplified)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.example.talkmate_ai/native_audio").setMethodCallHandler { call, result ->
            when (call.method) {
                "prepareAudioIsolation" -> {
                    val router = audioRouter
                    if (router != null) {
                        router.startCommunication()
                        result.success(true)
                    } else {
                        Log.e("MainActivity", "NativeAudioRouter not ready during prepareAudioIsolation")
                        result.success(false)
                    }
                }
                "setSpeakerOn" -> {
                    val on = call.argument<Boolean>("on") ?: true
                    val router = audioRouter
                    if (router != null) {
                        router.setSpeakerOn(on)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                "setVolume" -> {
                    val volume = call.argument<Double>("volume") ?: 0.5
                    val router = audioRouter
                    if (router != null) {
                        router.setVolume(volume)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
