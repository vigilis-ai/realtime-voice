package ai.vigilis.realtimevoice

/**
 * Decides when a connection is gone from its ICE states (CONTRACT §6). One per peer connection.
 * `failed` is final. `disconnected` often recovers by itself (a network handoff), so it ends the
 * session only if it lasts [graceMs]. While connect runs it only keeps the state: [connected]
 * judges it. Reports one loss at most. No WebRTC or Android here, so the
 * JVM tests drive it with their own clock. Not thread-safe: the controller calls it on the main thread.
 */
internal class PeerWatch(
    private val graceMs: Int,
    private val clock: ConnectClock,
    private val onLost: (RealtimeVoiceConnectionLoss) -> Unit,
) {
    private var iceState = "new"
    private var connecting = true
    private var stopped = false
    private var paused = false
    private var cancelGrace: (() -> Unit)? = null

    /**
     * The handshake is done. False when ICE has already failed: the connect failed, and nothing is
     * reported here. A connection now disconnected gets its whole grace from here.
     */
    fun connected(): Boolean {
        connecting = false
        if (iceState == "failed") { stop(); return false }
        if (!stopped && iceState == "disconnected") startGrace()
        return true
    }

    /** The ICE connection state changed: its W3C name (`connected`, `disconnected`, `failed`, …). */
    fun iceChanged(state: String) {
        if (stopped) return
        iceState = state
        if (connecting) return
        when (state) {
            "failed" -> lost(RealtimeVoiceConnectionLoss.Reason.PEER_FAILED)
            "disconnected" -> startGrace()
            "connected", "completed", "closed" -> endGrace()
        }
    }

    /** Another app has the audio: a drop is not counted until [resume]. `failed` still is. */
    fun pause() { paused = true; endGrace() }

    /** The audio is back: a connection still disconnected gets the whole grace from now. */
    fun resume() {
        paused = false
        if (!stopped && !connecting && iceState == "disconnected") startGrace()
    }

    /** The connection was closed or replaced: report nothing more. */
    fun stop() { stopped = true; endGrace() }

    private fun startGrace() {
        if (graceMs <= 0 || paused || cancelGrace != null) return
        cancelGrace = clock(graceMs.toLong()) {
            cancelGrace = null
            if (!stopped && iceState == "disconnected") lost(RealtimeVoiceConnectionLoss.Reason.PEER_DISCONNECTED)
        }
    }

    private fun endGrace() { cancelGrace?.invoke(); cancelGrace = null }

    private fun lost(reason: RealtimeVoiceConnectionLoss.Reason) {
        stop()
        onLost(RealtimeVoiceConnectionLoss(reason, iceState))
    }
}
