package ai.vigilis.realtimevoice

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The newest connect owns the connection (CONTRACT §6). One that a newer connect, a reconnect or a
 * shutdown took over closes and reports nothing. Same tests as Swift `ConnectAttemptTests`; web's are
 * in `controller.test.ts`. The controller below uses [ConnectAttempts] as VoiceController does, with
 * a name for its peer connection and each network step held open by the test.
 */
class ConnectAttemptsTest {
    private val attempts = ConnectAttempts()
    private var peer: String? = null
    private val closed = mutableListOf<String>()
    private var failure: RealtimeVoiceConnectStep? = null

    private inner class Connect(val name: String) {
        val mint = CompletableDeferred<Unit>()
        val exchange = CompletableDeferred<Unit>()

        suspend fun run() = attempts.run(
            closePrevious = { failure = null; close() },
            onFailure = { step, _ -> close(); failure = step },
        ) { attempt ->
            mint.await()
            attempt.check()
            attempt.step = RealtimeVoiceConnectStep.PEER
            peer = name
            attempt.step = RealtimeVoiceConnectStep.ANSWER
            exchange.await()
            attempt.check()
        }
    }

    private fun close() { peer?.let { closed += it }; peer = null }
    private fun shutdown() { attempts.supersede(); close() }

    /** Runs until the first step it waits on. */
    private fun CoroutineScope.start(connect: Connect) =
        async(start = CoroutineStart.UNDISPATCHED) { runCatching { connect.run() }.exceptionOrNull() }

    private val boom = IllegalStateException("boom")

    @Test fun anOlderConnectFailingAfterAReconnectLeavesTheNewConnectionAlone() = runBlocking {
        val a = Connect("a"); val b = Connect("b")
        val first = start(a)
        shutdown()   // a reconnect closes, then connects
        val second = start(b)
        b.mint.complete(Unit)
        kotlinx.coroutines.yield()
        a.mint.completeExceptionally(boom)
        assertTrue(first.await() is CancellationException)
        assertEquals("b", peer)
        assertEquals(emptyList<String>(), closed)
        assertNull(failure)
        // The connect in charge reports for itself, at its own step, and cleans up.
        b.exchange.completeExceptionally(boom)
        assertTrue(second.await() is IllegalStateException)
        assertEquals(RealtimeVoiceConnectStep.ANSWER, failure)
        assertEquals(listOf("b"), closed)
    }

    @Test fun anOlderConnectStillRunningAfterAShutdownLeavesTheNextConnectionAlone() = runBlocking {
        val a = Connect("a"); val b = Connect("b")
        a.mint.complete(Unit); b.mint.complete(Unit)
        val first = start(a)
        shutdown()
        val second = start(b)
        a.exchange.complete(Unit)
        assertTrue(first.await() is CancellationException)
        assertEquals("b", peer)
        assertEquals(listOf("a"), closed)
        b.exchange.complete(Unit)
        assertNull(second.await())
        assertEquals("b", peer)
        assertNull(failure)
    }

    @Test fun aShutdownDuringTheMintOpensNothingAfterwards() = runBlocking {
        val a = Connect("a")
        val connecting = start(a)
        shutdown()
        a.mint.complete(Unit)
        assertTrue(connecting.await() is CancellationException)
        assertNull(peer)
        assertNull(failure)
    }

    @Test fun connectOnAnOpenConnectionClosesItFirst() = runBlocking {
        val a = Connect("a"); val b = Connect("b")
        a.mint.complete(Unit); a.exchange.complete(Unit)
        assertNull(start(a).await())
        val second = start(b)
        assertEquals(listOf("a"), closed)
        b.mint.completeExceptionally(boom)
        assertTrue(second.await() is IllegalStateException)
        assertEquals(RealtimeVoiceConnectStep.SESSION, failure)
        assertNull(peer)
    }
}
