package ai.vigilis.realtimevoice

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.suspendCoroutine

/**
 * Each network step of connect has a deadline (`connectTimeoutMs`, CONTRACT §6). A token mint or a
 * voice-service call that never answers fails at the deadline, names its step, and is cancelled.
 * Same tests as Swift `ConnectTimeoutTests` and the connect timeout tests in web `controller.test.ts`.
 *
 * The deadline runs on a [ConnectClock] the test fires itself; the SDP exchange runs on an OkHttp
 * client whose interceptor never answers (no network).
 */
class ConnectTimeoutTest {
    /** Blocks handed to the connect clock, fired by the test. */
    private class Clock {
        private val timers = mutableListOf<Pair<Long, () -> Unit>>()
        val clock: ConnectClock = { ms, block ->
            val timer = ms to block
            synchronized(timers) { timers += timer }
            ({ synchronized(timers) { timers.remove(timer) } })
        }
        val delays: List<Long> get() = synchronized(timers) { timers.map { it.first } }
        fun fire(ms: Long) {
            val due = synchronized(timers) { timers.filter { it.first == ms }.also { timers.removeAll(it) } }
            due.forEach { it.second() }
        }
    }

    /** Lets the step start and arm its deadline. */
    private suspend fun armed(clock: Clock, ms: Long) {
        repeat(2_000) { if (ms in clock.delays) return; delay(1) }
        throw AssertionError("the $ms ms deadline was never armed")
    }

    private fun CoroutineScope.failure(block: suspend () -> Any?) = async { runCatching { block() }.exceptionOrNull() }

    @Test fun theDefaultIsTwentySeconds() {
        assertEquals(20_000, VoiceConfig("agent").connectTimeoutMs)
    }

    @Test fun aTokenMintThatNeverAnswersFailsAtTheDeadline() = runBlocking {
        val clock = Clock()
        var cancelled = false
        val tokens = object : EphemeralTokenProvider {
            override suspend fun ephemeralToken(): String =
                suspendCancellableCoroutine { cont -> cont.invokeOnCancellation { cancelled = true } }
        }
        val outcome = failure {
            withConnectDeadline(RealtimeVoiceConnectStep.SESSION, 20_000, clock.clock) { tokens.ephemeralToken() }
        }
        armed(clock, 20_000)
        clock.fire(20_000)
        val error = outcome.await() as RealtimeVoiceConnectTimeout
        assertEquals(RealtimeVoiceConnectStep.SESSION, error.step)
        assertEquals(20_000, error.afterMs)
        assertEquals("Voice connect step \"session\" got no answer within 20000 ms", error.message)
        repeat(2_000) { if (!cancelled) delay(1) }
        assertTrue("the mint was cancelled", cancelled)
    }

    @Test fun aStepThatIgnoresCancellationStillFailsAtTheDeadline() = runBlocking {
        val clock = Clock()
        val outcome = failure {
            withConnectDeadline(RealtimeVoiceConnectStep.SESSION, 20_000, clock.clock) { suspendCoroutine<String> { } }
        }
        armed(clock, 20_000)
        clock.fire(20_000)
        assertEquals(RealtimeVoiceConnectStep.SESSION, (outcome.await() as RealtimeVoiceConnectTimeout).step)
    }

    @Test fun aVoiceServiceCallThatNeverAnswersFailsAtTheDeadline() = runBlocking {
        val clock = Clock()
        val call = AtomicReference<Call?>()
        val http = OkHttpClient.Builder().addInterceptor { chain ->
            call.set(chain.call())
            while (!chain.call().isCanceled()) Thread.sleep(1)
            throw IOException("Canceled")
        }.build()
        val outcome = failure {
            exchangeOffer(http, "https://example.test/calls", "v=0 offer", "ek_test", 5_000, clock.clock)
        }
        armed(clock, 5_000)
        repeat(10_000) { if (call.get() == null) delay(1) }   // the request is running
        clock.fire(5_000)
        val error = outcome.await() as RealtimeVoiceConnectTimeout
        assertEquals(RealtimeVoiceConnectStep.ANSWER, error.step)
        assertEquals(5_000, error.afterMs)
        repeat(2_000) { if (call.get()?.isCanceled() != true) delay(1) }
        assertTrue("the request was cancelled", call.get()?.isCanceled() == true)
        assertEquals("POST", call.get()?.request()?.method)
    }

    @Test fun aStepThatAnswersInTimeIsLeftAlone() = runBlocking {
        val clock = Clock()
        val http = OkHttpClient.Builder().addInterceptor { chain ->
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(201).message("Created")
                .body("v=0 answer".toResponseBody()).build()
        }.build()
        val answer = exchangeOffer(http, "https://example.test/calls", "v=0 offer", "ek_test", 20_000, clock.clock)
        assertEquals("v=0 answer", answer)
        assertEquals("the deadline is disarmed", emptyList<Long>(), clock.delays)
    }

    @Test fun zeroTurnsTheDeadlineOff() = runBlocking {
        val clock = Clock()
        val token = withConnectDeadline(RealtimeVoiceConnectStep.SESSION, 0, clock.clock) { "ek_test" }
        assertEquals("ek_test", token)
        assertEquals(emptyList<Long>(), clock.delays)
    }
}
