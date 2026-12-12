package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject

/**
 * The Realtime API as far as scheduling goes, reacting to what an engine sends. Same rules as the
 * Swift and web `FakeRealtimeServer` (docs/scenarios/README.md): change all three together.
 */
class FakeRealtimeServer(
    private val deliver: (JSONObject) -> Unit,
    /** Runs the engine's timers that are due before anything else happens; true if it ran any. */
    private val tick: () -> Boolean = { false },
) {
    val log = mutableListOf<String>()
    private var active: String? = null
    private var count = 0
    private val outstanding = linkedSetOf<String>()
    private val currentCalls = mutableListOf<String>()
    private val queue = ArrayDeque<JSONObject>()
    /** The person cut in and is still talking: their reply starts once the queue drains. */
    private var personTurnPending = false
    private var down = false

    /** Something the engine put on the data channel. */
    fun received(event: JSONObject) {
        val type = event.optString("type")
        if (down) { log += "→ $type (lost: no connection)"; return }
        when (type) {
            "response.create" -> {
                val response = event.optJSONObject("response")
                val label = label(response?.optString("instructions", ""))
                if (active != null) {
                    log += "→ $label refused"
                    queue += JSONObject().put("type", "error").put("error", JSONObject()
                        .put("type", "invalid_request_error").put("code", ACTIVE_RESPONSE)
                        .put("message", "Conversation already has an active response"))
                } else {
                    val id = start()
                    val metadata = response?.optJSONObject("metadata")
                    val tag = metadata?.takeIf { it.length() > 0 }
                        ?.let { m -> " [" + m.keys().asSequence().sorted().joinToString(",") { m.getString(it) } + "]" } ?: ""
                    log += "→ $label $id$tag"
                    val created = JSONObject().put("id", id)
                    metadata?.let { created.put("metadata", it) }
                    queue += JSONObject().put("type", "response.created").put("response", created)
                }
            }
            "conversation.item.create" -> {
                val item = event.getJSONObject("item")
                if (item.optString("type") == "function_call_output") {
                    val call = item.optString("call_id")
                    outstanding -= call
                    log += "→ output $call"
                } else {
                    val text = item.optJSONArray("content")?.optJSONObject(0)?.optString("text").orEmpty()
                    log += if (text.startsWith(SPEAK_PREFIX)) "→ item" else "→ context:$text"
                }
            }
            "response.cancel" -> {
                val wanted = event.optString("response_id").takeIf { it.isNotEmpty() }
                val id = active
                if (id == null || (wanted != null && wanted != id)) {
                    log += if (wanted != null) "→ cancel $wanted (not running)" else "→ cancel (nothing running)"
                    return
                }
                log += "→ cancel $id"
                queue += done(id, "cancelled")
                active = null
            }
            "session.update" -> log += "→ session.update"
            else -> log += "→ $type"
        }
    }

    /** One scripted step from the person, the model or the network (app steps are the runner's). */
    fun step(step: JSONObject) {
        when {
            step.optString("user") == "speaks" -> {
                val id = active
                if (id != null) {
                    // Server VAD with interrupt_response (the default): the person's speech cuts the
                    // running response off; their reply starts when they stop talking.
                    log += "person cuts in on $id"
                    queue += JSONObject().put("type", "input_audio_buffer.speech_started")
                    queue += done(id, "cancelled")
                    active = null
                    personTurnPending = true
                    return
                }
                queue += JSONObject().put("type", "input_audio_buffer.speech_started")
                startPersonTurn()
            }
            step.optString("model") == "calls" -> {
                val call = step.getString("call")
                if (active == null) { log += "(nothing running to call $call)"; return }
                outstanding += call; currentCalls += call
                log += "call $call"
                queue += JSONObject().put("type", "response.function_call_arguments.done")
                    .put("call_id", call).put("name", "lookup").put("arguments", "{}")
            }
            step.optString("model") == "finishes" -> {
                val id = active
                if (id == null) { log += "(nothing to finish)"; return }
                log += "done $id"
                queue += done(id, "completed")
                active = null
            }
            step.optString("connection") == "drops" -> {
                log += "connection drops" + (active?.let { " ($it lost)" } ?: "")
                active = null
                outstanding.clear(); currentCalls.clear(); queue.clear()
                personTurnPending = false
                down = true
            }
            step.optString("connection") == "returns" -> {
                log += "new session"
                down = false
            }
            else -> error("unknown step $step")
        }
    }

    /**
     * Hands queued events to the engine, one at a time, until nothing is left. A person who cut in
     * gets their reply once the engine has reacted to the cut-off.
     */
    fun flush() {
        while (true) {
            while (queue.isNotEmpty()) deliver(queue.removeFirst())
            if (tick()) continue
            if (!personTurnPending) return
            personTurnPending = false
            val id = active
            if (id != null) { log += "(no reply to the person: $id running)"; return }
            startPersonTurn()
        }
    }

    private fun startPersonTurn() {
        val id = start()
        log += "vad $id"
        queue += JSONObject().put("type", "input_audio_buffer.speech_stopped")
        queue += JSONObject().put("type", "response.created").put("response", JSONObject().put("id", id))
    }

    private fun label(instructions: String?): String {
        if (instructions.isNullOrEmpty()) return "create"
        val split = instructions.indexOf("\n\n")
        if (instructions.startsWith(VERBATIM_PREFIX) && split >= 0) return "create:read:" + instructions.substring(split + 2)
        return "create:$instructions"
    }

    private fun start(): String {
        val id = "r${++count}"
        active = id
        currentCalls.clear()
        return id
    }

    private fun done(id: String, status: String): JSONObject {
        val output = JSONArray()
        currentCalls.forEach { output.put(JSONObject().put("type", "function_call").put("call_id", it)) }
        return JSONObject().put("type", "response.done")
            .put("response", JSONObject().put("id", id).put("status", status).put("output", output))
    }

    companion object {
        const val ACTIVE_RESPONSE = "conversation_already_has_active_response"
        const val VERBATIM_PREFIX = "Read the following text exactly as written"
        /**
         * The runners give `speak` this prefix, so an app turn that asks for a reply (`→ item`) is
         * told apart from context added without one (`→ context:TEXT`).
         */
        const val SPEAK_PREFIX = "[speak] "
    }
}
