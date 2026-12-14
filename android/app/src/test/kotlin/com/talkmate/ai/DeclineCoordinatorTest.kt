package com.talkmate.ai

import org.junit.Assert.*
import org.junit.Test

class DeclineCoordinatorTest {

    @Test
    fun `1 connected engine returns confirmedRejected`() {
        var cleared = false
        var fallbackLaunched = false
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> fallbackLaunched = true },
            clearPendingActionIfMatching = { cleared = true }
        )

        assertTrue(coordinator.startDecline("call-1"))
        assertTrue(coordinator.onConnectedResult("call-1", "call-1:decline", true, "confirmedRejected"))
        assertTrue(cleared)
        assertFalse(fallbackLaunched)
        assertFalse(coordinator.isActive("call-1"))
    }

    @Test
    fun `2 connected engine returns alreadyTerminal`() {
        var cleared = false
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> },
            clearPendingActionIfMatching = { cleared = true }
        )

        assertTrue(coordinator.startDecline("call-2"))
        assertTrue(coordinator.onConnectedResult("call-2", "call-2:decline", true, "alreadyTerminal"))
        assertTrue(cleared)
        assertFalse(coordinator.isActive("call-2"))
    }

    @Test
    fun `3 connected engine unavailable launches fallback immediately`() {
        var fallbackCall = ""
        val coordinator = DeclineCoordinator(
            notifyConnected = { false },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { callId, _ -> fallbackCall = callId }
        )

        assertTrue(coordinator.startDecline("call-3"))
        assertEquals("call-3", fallbackCall)
        assertTrue(coordinator.isActive("call-3"))
    }

    @Test
    fun `4 and 5 connected timeout transfers ownership to fallback`() {
        var fallbackCall = ""
        lateinit var timeoutCallback: () -> Unit
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, cb -> timeoutCallback = cb },
            cancelHandoffTimeout = {},
            launchFallback = { callId, _ -> fallbackCall = callId }
        )

        assertTrue(coordinator.startDecline("call-4"))
        timeoutCallback()
        assertEquals("call-4", fallbackCall)
        assertTrue(coordinator.isActive("call-4"))
    }

    @Test
    fun `6 late connected response after fallback ownership is ignored`() {
        lateinit var timeoutCallback: () -> Unit
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, cb -> timeoutCallback = cb },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> }
        )

        assertTrue(coordinator.startDecline("call-6"))
        timeoutCallback()
        assertFalse(coordinator.onConnectedResult("call-6", "call-6:decline", true, "confirmedRejected"))
        assertTrue(coordinator.isActive("call-6"))
    }

    @Test
    fun `7 duplicate decline for same callId is ignored`() {
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> }
        )

        assertTrue(coordinator.startDecline("call-7"))
        assertFalse(coordinator.startDecline("call-7"))
    }

    @Test
    fun `8 and 9 second distinct callId is isolated from first callId timeout`() {
        val fallbacks = mutableListOf<String>()
        val timeouts = mutableMapOf<String, () -> Unit>()
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { callId, _, cb -> timeouts[callId] = cb },
            cancelHandoffTimeout = {},
            launchFallback = { callId, _ -> fallbacks.add(callId) }
        )

        assertTrue(coordinator.startDecline("call-A"))
        assertTrue(coordinator.startDecline("call-B"))
        timeouts["call-A"]?.invoke()

        assertEquals(listOf("call-A"), fallbacks)
        assertTrue(coordinator.onConnectedResult("call-B", "call-B:decline", true, "confirmedRejected"))
        assertFalse(coordinator.isActive("call-B"))
        assertTrue(coordinator.isActive("call-A"))
    }

    @Test
    fun `10 and 11 background timeout or transient failure preserves pending state`() {
        var cleared = false
        val coordinator = DeclineCoordinator(
            notifyConnected = { false },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> },
            clearPendingActionIfMatching = { cleared = true }
        )

        assertTrue(coordinator.startDecline("call-10"))
        assertTrue(coordinator.onFallbackComplete("call-10", "call-10:decline", false))
        assertFalse(cleared)
        assertFalse(coordinator.isActive("call-10"))
    }

    @Test
    fun `12 definitive result cleans up only matching operation`() {
        val coordinator = DeclineCoordinator(
            notifyConnected = { true },
            scheduleHandoffTimeout = { _, _, _ -> },
            cancelHandoffTimeout = {},
            launchFallback = { _, _ -> }
        )

        assertTrue(coordinator.startDecline("call-X"))
        assertTrue(coordinator.startDecline("call-Y"))
        assertTrue(coordinator.onConnectedResult("call-X", "call-X:decline", true, "confirmedRejected"))
        assertFalse(coordinator.isActive("call-X"))
        assertTrue(coordinator.isActive("call-Y"))
    }
}
