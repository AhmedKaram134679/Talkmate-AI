package com.talkmate.ai

enum class DeclinePhase {
    CONNECTED_PENDING,
    FALLBACK_PENDING
}

data class DeclineEntry(
    val callId: String,
    val operationId: String,
    var phase: DeclinePhase
)

/**
 * Pure per-call decline coordinator ensuring:
 * - At most one active decline operation per callId.
 * - Independent state per callId (call A never overwrites or cancels call B).
 * - Mutual exclusion between connected primary and background fallback.
 * - Late connected responses are ignored once fallback owns the operation.
 */
class DeclineCoordinator(
    private val notifyConnected: (callId: String) -> Boolean,
    private val scheduleHandoffTimeout: (callId: String, operationId: String, onTimeout: () -> Unit) -> Unit,
    private val cancelHandoffTimeout: (callId: String) -> Unit,
    private val launchFallback: (callId: String, operationId: String) -> Unit,
    private val clearPendingActionIfMatching: (callId: String) -> Unit = {}
) {
    private val lock = Any()
    private val active = mutableMapOf<String, DeclineEntry>()

    fun startDecline(callId: String): Boolean {
        if (callId.isBlank() || callId == "unknown") return false
        val operationId = "$callId:decline"
        var runFallbackNow = false

        synchronized(lock) {
            if (active.containsKey(callId)) {
                return false
            }
            if (notifyConnected(callId)) {
                active[callId] = DeclineEntry(callId, operationId, DeclinePhase.CONNECTED_PENDING)
                scheduleHandoffTimeout(callId, operationId) {
                    onHandoffTimeout(callId, operationId)
                }
            } else {
                active[callId] = DeclineEntry(callId, operationId, DeclinePhase.FALLBACK_PENDING)
                runFallbackNow = true
            }
        }

        if (runFallbackNow) {
            launchFallback(callId, operationId)
        }
        return true
    }

    fun onConnectedResult(
        callId: String,
        operationId: String,
        acknowledge: Boolean,
        outcome: String
    ): Boolean {
        synchronized(lock) {
            val entry = active[callId] ?: return false
            if (entry.phase != DeclinePhase.CONNECTED_PENDING || entry.operationId != operationId) {
                return false
            }
            active.remove(callId)
            cancelHandoffTimeout(callId)
            if (acknowledge) {
                clearPendingActionIfMatching(callId)
            }
            return true
        }
    }

    fun onHandoffTimeout(callId: String, operationId: String): Boolean {
        var shouldLaunchFallback = false
        synchronized(lock) {
            val entry = active[callId] ?: return false
            if (entry.phase != DeclinePhase.CONNECTED_PENDING || entry.operationId != operationId) {
                return false
            }
            entry.phase = DeclinePhase.FALLBACK_PENDING
            shouldLaunchFallback = true
        }
        if (shouldLaunchFallback) {
            launchFallback(callId, operationId)
        }
        return shouldLaunchFallback
    }

    fun onFallbackComplete(
        callId: String,
        operationId: String,
        acknowledge: Boolean
    ): Boolean {
        synchronized(lock) {
            val entry = active[callId] ?: return false
            if (entry.phase != DeclinePhase.FALLBACK_PENDING || entry.operationId != operationId) {
                return false
            }
            active.remove(callId)
            if (acknowledge) {
                clearPendingActionIfMatching(callId)
            }
            return true
        }
    }

    fun isActive(callId: String): Boolean = synchronized(lock) { active.containsKey(callId) }
}
