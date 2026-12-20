package ai.vigilis.realtimevoice

import org.json.JSONObject

/**
 * One response at a time, counting the ones the server starts itself. Port of the Swift kit's
 * `ResponseGate` (swift/Sources/RealtimeVoiceKit/ResponseGate.swift): same rules, same names;
 * change both together.
 *
 * The Realtime API runs one response per conversation. With server VAD the person's own speech
 * starts one (`response.created`) that the kit never asked for, so "is a response running?" has to
 * follow the server's events, not only the kit's own `response.create`s.
 *
 * Rules:
 *  - `response.created` (any origin) → active. `response.done` / `response.cancelled` → idle, and
 *    the next queued item goes.
 *  - `speech` / `instructions` submitted while not ready or active wait in order.
 *  - A verbatim read goes ahead of the queue; a newer read replaces one still waiting.
 *  - An item the server refuses because a response is already active goes back to the front of
 *    the queue and is sent when that response ends, once.
 *  - `withdraw(tag)` takes back tagged instructions the app no longer wants spoken: dropped if still
 *    waiting, cancelled if their response is running or once it is created. Never resent.
 *  - A response that ends with function calls is not the end of the answer. While a call the model
 *    made has no output yet, or the answer's continuation is owed, nothing queued goes: an
 *    announcement follows the whole answer.
 *  - Tool results go through the gate: each output is added as it comes, and the answer's
 *    continuation (`response.create`) goes once, when every call has its output and nothing else is
 *    running. Refused, it is owed again. A result for a call the gate doesn't know sends nothing;
 *    one for a call abandoned by `cancelled()` adds the output only.
 *  - While the person is talking (`input_audio_buffer.speech_started` until their reply's
 *    `response.created`), nothing queued goes: their turn comes first. `personTurnOver()` releases
 *    it if the server never starts that reply.
 *
 * Pure (org.json only) so it is tested on the JVM; VoiceEngine owns one.
 */
class ResponseGate {
    sealed class Item {
        data class Speech(val text: String) : Item()
        /** [metadata] tags the response; the server echoes it on `response.created` / `.done`. */
        data class Instructions(val text: String, val metadata: Map<String, String>? = null) : Item()
        /** A verbatim read: ahead of everything queued; a newer one replaces it. */
        data class Read(val text: String, val prefix: String?) : Item()
        /** The answer going on after its tool outputs: a bare `response.create`. Never queued. */
        data object Continuation : Item()
    }

    /** What to do with a tool result. */
    sealed class ToolResultAction {
        /** Not a call the gate is waiting on: send nothing. */
        data object Stale : ToolResultAction()
        /** Add the output. [continueNow]: then send the continuation (the gate is held for it). */
        data class Send(val continueNow: Boolean) : ToolResultAction()
    }

    /** The data channel is open and the session configured. */
    var ready = false
        set(value) { field = value; if (value) wasReady = true }
    /** This session was ready at some point: what waits may belong to its conversation. */
    private var wasReady = false
    var isActive = false
        private set
    val queue = ArrayDeque<Item>()
    private var inFlight: Item? = null
    private var currentId: String? = null
    private var currentMetadata: Map<String, String> = emptyMap()
    private val withdrawn = mutableListOf<Map<String, String>>()
    private var cancellation: String? = null
    val pendingCalls = linkedSetOf<String>()
    private val abandonedCalls = mutableSetOf<String>()
    var continuationOwed = false
        private set
    /** The person is talking or their reply hasn't started: queued items wait for it. */
    var personTurn = false
        private set

    /** The answer isn't finished: a call is out or its continuation hasn't gone. */
    val answerInProgress: Boolean get() = pendingCalls.isNotEmpty() || continuationOwed

    /** Asks to send [item]. Returns it when it should go now (the gate is then held), or null when queued. */
    fun submit(item: Item): Item? {
        if (item is Item.Read) {
            queue.removeAll { it is Item.Read }
            queue.addFirst(item)
        } else {
            queue.addLast(item)
        }
        return next()
    }

    /** The next queued item, if one may go now; the gate is then held for its response. */
    fun next(): Item? {
        if (!ready || isActive || personTurn) return null
        if (continuationOwed) {
            if (pendingCalls.isNotEmpty()) return null
            continuationOwed = false
            isActive = true
            inFlight = Item.Continuation
            return Item.Continuation
        }
        if (pendingCalls.isNotEmpty() || queue.isEmpty()) return null
        val item = queue.removeFirst()
        isActive = true
        inFlight = item
        return item
    }

    /** The model asked for a tool (`response.function_call_arguments.done`). */
    fun toolCall(callId: String) {
        pendingCalls += callId
    }

    /** The app has the output for [callId]. */
    fun toolResult(callId: String): ToolResultAction {
        if (abandonedCalls.remove(callId)) return ToolResultAction.Send(continueNow = false)
        if (!pendingCalls.remove(callId)) return ToolResultAction.Stale
        continuationOwed = true
        if (!(ready && !isActive && !personTurn && pendingCalls.isEmpty())) return ToolResultAction.Send(continueNow = false)
        next()
        return ToolResultAction.Send(continueNow = true)
    }

    /** The kit cancelled the running response (the person stopped it) and dropped what was waiting. */
    fun cancelled() {
        isActive = false
        inFlight = null
        queue.clear()
        abandonedCalls += pendingCalls
        pendingCalls.clear()
        continuationOwed = false
    }

    /** A server event. Returns an item to send now, if this event freed the gate for one. */
    fun handle(type: String, payload: JSONObject): Item? {
        when (type) {
            "input_audio_buffer.speech_started" -> personTurn = true
            "response.created" -> {
                isActive = true
                personTurn = false
                val response = payload.optJSONObject("response")
                val id = response?.optString("id").orEmpty()
                val metadata = response?.optJSONObject("metadata")?.let { m ->
                    m.keys().asSequence().associateWith { m.optString(it) }
                } ?: emptyMap()
                currentId = id
                currentMetadata = metadata
                if (id.isNotEmpty()) {
                    val i = withdrawn.indexOfFirst { matches(metadata, it) }
                    if (i >= 0) { withdrawn.removeAt(i); cancellation = id }
                }
            }
            "response.done", "response.cancelled" -> {
                isActive = false
                inFlight = null
                currentId = null
                currentMetadata = emptyMap()
                return next()
            }
            "error" -> {
                if (!isActiveResponseError(payload)) return null
                // Refused: another response is running. Ours goes back first in line.
                isActive = true
                when (val item = inFlight) {
                    is Item.Continuation -> { continuationOwed = true; inFlight = null }
                    null -> {}
                    else -> { queue.addFirst(item); inFlight = null }
                }
                withdrawn.clear()
            }
        }
        return null
    }

    /** Counts `speech_stopped`s, so a grace timer from an earlier one does nothing. */
    private var speechStops = 0

    /** The person stopped talking (`speech_stopped`). Returns the stamp to hand [personTurnOver]. */
    fun speechStopped(): Int = ++speechStops

    /**
     * The person's reply never started (no `response.created` after they stopped): let the queue go.
     * [stamp] from [speechStopped]; a later stop makes it stale.
     */
    fun personTurnOver(stamp: Int): Item? {
        if (!personTurn || stamp != speechStops) return null
        personTurn = false
        return next()
    }

    /**
     * Takes back instructions tagged [tag]: drops them if still waiting, and returns the id of their
     * running response to cancel now. If sent but not yet created, it is cancelled when it is.
     */
    fun withdraw(tag: Map<String, String>): String? {
        queue.removeAll { carries(it, tag) }
        val running = currentId?.takeIf { it.isNotEmpty() && matches(currentMetadata, tag) }
        val item = inFlight
        if (item != null && carries(item, tag)) {
            inFlight = null
            if (running == null) withdrawn += tag
        }
        return running
    }

    /** After `response.created`: the id of that response if it carries a withdrawn tag (cancel it). */
    fun takeCancellation(): String? = cancellation.also { cancellation = null }

    /** The connection was shut down, or a new one replaces it. [keepAnnouncements]: queued instructions survive. */
    fun reset(keepAnnouncements: Boolean = false) {
        val kept = if (keepAnnouncements) queue.filter { it is Item.Instructions || it is Item.Read } else emptyList()
        ready = false; isActive = false; queue.clear(); inFlight = null
        currentId = null; currentMetadata = emptyMap(); withdrawn.clear(); cancellation = null
        pendingCalls.clear(); abandonedCalls.clear(); continuationOwed = false; personTurn = false
        wasReady = false
        speechStops++   // an old session's grace timer does nothing
        queue.addAll(kept)
    }

    /**
     * A new connection replaces this one (connect). As on a reconnect if the session had been ready;
     * else everything waiting was asked for before any session, and stays.
     */
    fun replaceConnection() {
        val waiting = if (wasReady) null else queue.toList()
        reset(keepAnnouncements = true)
        if (waiting != null) { queue.clear(); queue.addAll(waiting) }
    }

    private fun carries(item: Item, tag: Map<String, String>) =
        item is Item.Instructions && item.metadata != null && matches(item.metadata, tag)

    private fun matches(metadata: Map<String, String>, tag: Map<String, String>) =
        tag.isNotEmpty() && tag.all { (k, v) -> metadata[k] == v }

    companion object {
        const val ACTIVE_RESPONSE_ERROR = "conversation_already_has_active_response"

        fun isActiveResponseError(payload: JSONObject): Boolean {
            val error = payload.optJSONObject("error") ?: return false
            if (error.optString("code") == ACTIVE_RESPONSE_ERROR) return true
            return error.optString("message").contains("already has an active response", ignoreCase = true)
        }
    }
}
