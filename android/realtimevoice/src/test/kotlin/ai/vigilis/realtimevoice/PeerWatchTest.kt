package ai.vigilis.realtimevoice

import ai.vigilis.realtimevoice.RealtimeVoiceConnectionLoss.Reason
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A connection that stays disconnected past `disconnectGraceMs` is lost, one that recovers is not,
 * and a failed one is lost at once (CONTRACT §6). Plus what a failed connect says about its step.
 * Same tests as Swift `PeerWatchTests` and web `controller.test.ts`.
 */
class PeerWatchTest {
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private val losses = mutableListOf<RealtimeVoiceConnectionLoss>()
    private val clock: ConnectClock = { ms, block ->
        val timer = ms to block
        timers += timer
        ({ timers.remove(timer) })
    }

    private fun watch(graceMs: Int = 15_000): PeerWatch {
        timers.clear(); losses.clear()
        return connectingWatch(graceMs).also { assertTrue(it.connected()) }
    }

    /** As while connect runs. */
    private fun connectingWatch(graceMs: Int = 15_000) = PeerWatch(graceMs, clock) { losses += it }

    private fun fire() {
        val due = timers.toList()
        timers.clear()
        due.forEach { it.second() }
    }

    private val disconnected = RealtimeVoiceConnectionLoss(Reason.PEER_DISCONNECTED, "disconnected")
    private val failed = RealtimeVoiceConnectionLoss(Reason.PEER_FAILED, "failed")

    @Test fun theDefaultIsFifteenSeconds() {
        assertEquals(15_000, VoiceConfig("agent").disconnectGraceMs)
    }

    @Test fun aDropThatLastsIsLostOnce() {
        val peer = watch()
        peer.iceChanged("connected")
        peer.iceChanged("disconnected")
        assertEquals(listOf(15_000L), timers.map { it.first })
        assertEquals(emptyList<Any>(), losses)
        fire()
        assertEquals(listOf(disconnected), losses)
        peer.iceChanged("failed")
        assertEquals(1, losses.size)
    }

    @Test fun aDropThatRecoversIsNotLostAndALaterOneGetsItsOwnGrace() {
        val peer = watch()
        peer.iceChanged("disconnected")
        peer.iceChanged("connected")
        assertTrue(timers.isEmpty())
        peer.iceChanged("disconnected")
        assertEquals(1, timers.size)
        fire()
        assertEquals(listOf(disconnected), losses)
    }

    @Test fun aFailedConnectionIsLostAtOnce() {
        val peer = watch()
        peer.iceChanged("disconnected")
        peer.iceChanged("failed")
        assertEquals(listOf(failed), losses)
        fire()
        assertEquals(1, losses.size)
    }

    @Test fun zeroTurnsTheGraceOff() {
        val peer = watch(graceMs = 0)
        peer.iceChanged("disconnected")
        assertTrue(timers.isEmpty())
        peer.iceChanged("failed")
        assertEquals(listOf(failed), losses)
    }

    @Test fun aStoppedWatchReportsNothing() {
        val peer = watch()
        peer.iceChanged("disconnected")
        peer.stop()
        fire()
        peer.iceChanged("failed")
        assertEquals(emptyList<Any>(), losses)
    }

    @Test fun aFailureWhileConnectingFailsTheConnectAndIsNotReported() {
        val peer = connectingWatch()
        peer.iceChanged("failed")
        assertFalse(peer.connected())
        assertEquals(emptyList<Any>(), losses)
    }

    @Test fun aDropWhileConnectingGetsItsWholeGraceOnceConnected() {
        val peer = connectingWatch()
        peer.iceChanged("disconnected")
        assertTrue(timers.isEmpty())
        assertTrue(peer.connected())
        assertEquals(listOf(15_000L), timers.map { it.first })
        fire()
        assertEquals(listOf(disconnected), losses)
    }

    @Test fun aDropThatRecoversWhileConnectingLeavesALaterOneReported() {
        val peer = connectingWatch()
        peer.iceChanged("disconnected")
        peer.iceChanged("connected")
        assertTrue(peer.connected())
        assertTrue(timers.isEmpty())
        peer.iceChanged("failed")
        assertEquals(listOf(failed), losses)
    }

    @Test fun aDropDuringAPhoneCallGetsTheWholeGraceAfterIt() {
        val peer = watch()
        peer.iceChanged("disconnected")
        peer.pause()
        assertTrue(timers.isEmpty())
        peer.resume()
        assertEquals(listOf(15_000L), timers.map { it.first })
        fire()
        assertEquals(listOf(disconnected), losses)
    }

    @Test fun aDropThatRecoversDuringAPhoneCallIsForgottenAndAFailureIsNot() {
        val recovered = watch()
        recovered.pause()
        recovered.iceChanged("disconnected")
        recovered.iceChanged("connected")
        recovered.resume()
        assertTrue(timers.isEmpty())
        val gone = watch()
        gone.pause()
        gone.iceChanged("failed")
        assertEquals(listOf(failed), losses)
    }

    // connect failure

    @Test fun aRefusedOfferGivesItsStepStatusAndHost() {
        val error = RealtimeVoiceError.OpenAIConnectionFailedWithDetails(503, "busy")
        val failure = RealtimeVoiceConnectFailure(RealtimeVoiceConnectStep.ANSWER, error, "https://example.test/calls")
        assertEquals(RealtimeVoiceConnectStep.ANSWER, failure.step)
        assertEquals(503, failure.httpStatus)
        assertEquals("example.test", failure.host)
        assertFalse(failure.timedOut)
    }

    @Test fun otherStepsGiveNoEndpointAndATimeoutSaysSo() {
        val mic = RealtimeVoiceConnectFailure(RealtimeVoiceConnectStep.MIC, RealtimeVoiceError.PeerConnectionFailed, "https://example.test/calls")
        assertNull(mic.host)
        assertNull(mic.httpStatus)
        val late = RealtimeVoiceConnectFailure(RealtimeVoiceConnectStep.ANSWER,
            RealtimeVoiceConnectTimeout(RealtimeVoiceConnectStep.ANSWER, 20_000), "https://example.test:8443/calls")
        assertTrue(late.timedOut)
        assertEquals("example.test:8443", late.host)
        assertNull(late.httpStatus)
    }
}
