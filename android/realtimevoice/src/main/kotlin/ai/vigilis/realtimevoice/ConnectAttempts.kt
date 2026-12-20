package ai.vigilis.realtimevoice

import kotlinx.coroutines.CancellationException

/**
 * Which connect owns the controller's peer connection, data channel and mic track. The newest does:
 * a reconnect, a shutdown or a newer connect calls [supersede] or [run] and closes what the last one
 * opened, so an older connect still running must open, close and report nothing more. No WebRTC or
 * Android here, so the JVM tests drive it. Not thread-safe: the controller calls it on the main thread.
 */
internal class ConnectAttempts {
    private var current: Attempt? = null

    inner class Attempt {
        /** The step this connect is on. */
        var step = RealtimeVoiceConnectStep.SESSION

        /** Call after every suspension, before touching the controller: throws if this connect was taken over. */
        fun check() { if (current !== this) throw takenOver() }
    }

    /** No connect owns the transport now. */
    fun supersede() { current = null }

    /**
     * Runs one connect as the owner. [closePrevious] closes what the last owner opened. [onFailure]
     * cleans up and records the failure, only if this connect is still the owner; one that was taken
     * over throws [CancellationException] instead.
     */
    suspend fun run(
        closePrevious: () -> Unit,
        onFailure: (RealtimeVoiceConnectStep, Throwable) -> Unit,
        connect: suspend (Attempt) -> Unit,
    ) {
        val attempt = Attempt()
        current = attempt
        closePrevious()
        try {
            connect(attempt)
        } catch (e: Throwable) {
            if (current !== attempt) throw takenOver()
            current = null
            onFailure(attempt.step, e)
            throw e
        }
    }

    private fun takenOver() = CancellationException("A newer connect, a reconnect or a shutdown took over")
}
