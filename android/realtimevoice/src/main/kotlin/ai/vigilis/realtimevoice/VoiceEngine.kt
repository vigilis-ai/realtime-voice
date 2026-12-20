package ai.vigilis.realtimevoice

import org.json.JSONObject

/**
 * Everything VoiceController decides, without WebRTC or Android: what goes on the data channel and
 * when (through [ResponseGate]), and which listener callback each server event becomes. The
 * controller owns the connection, audio and timing and hands this its channel and events; the
 * shared scenarios (docs/scenarios) drive this directly. Mirrors the Swift kit's VoiceController.
 * Not thread-safe: the controller calls it on the main thread.
 */
class VoiceEngine(
    private val config: VoiceConfig,
    /** Puts one event on the data channel. */
    private val send: (JSONObject) -> Unit,
    /** Runs [block] after [delayMs] on the same thread. */
    private val postDelayed: (delayMs: Long, block: () -> Unit) -> Unit,
) {
    var listener: RealtimeVoiceListener? = null
    private val gate = ResponseGate()
    private var pendingInstructionsUpdate: String? = null
    /** [addContext] items (text and images) waiting for the session to be ready, in call order. */
    private val pendingContext = ArrayDeque<Pair<String, List<String>>>()

    // Safeguards (RealtimeVoiceNotice, CONTRACT §6).
    /** Tool calls waiting on output, by call id: their names, for the notices. */
    private val toolNames = HashMap<String, String>()
    /** The transcription vocabulary in force (the config's, until [updateTranscription]). */
    private var transcriptionPrompt: String? = config.transcriptionPrompt
    /** The transcription model the token mint chose, if it chose one (set by the controller). */
    var mintedTranscriptionModel: String? = null
    /** The config as it goes on the wire: the mint's transcription model over the config's. */
    private val wire: VoiceConfig
        get() = mintedTranscriptionModel?.takeIf { it.isNotEmpty() }?.let { config.copy(transcriptionModel = it) } ?: config
    private var transcriptionKeywords: List<String>? = config.transcriptionKeywords
    /** What the `session.updated` echoes have confirmed since the config went out. */
    private var echoEpoch = 0
    private var echoUpdatesSent = 0
    private var echoes = 0
    private var echoedInstructions = false
    private var echoedTools = false
    private val echoLate = HashSet<String>()

    /** The base session config has gone out: requests may be sent. */
    var connectionReady = false
        private set(value) { field = value; gate.ready = value }

    /** The session was ready: the gate and tool calls hold its conversation until [reset]. */
    private var conversing = false

    val hasActiveResponse: Boolean get() = gate.isActive

    // MARK: App requests

    fun speak(text: String) = submit(ResponseGate.Item.Speech(text))

    fun instruct(instructions: String, metadata: Map<String, String>? = null) =
        submit(ResponseGate.Item.Instructions(instructions, metadata))

    fun withdrawInstructions(metadata: Map<String, String>) {
        gate.withdraw(metadata)?.let { cancelResponse(it) }
    }

    fun readText(text: String, verbatimPrefix: String? = null) = submit(ResponseGate.Item.Read(text, verbatimPrefix))

    /** Adds [text] as context, no reply asked for: at once when ready, else once it is (see VoiceController.addContext). */
    fun addContext(text: String, images: List<String> = emptyList()) {
        pendingContext.addLast(text to images)
        sendPendingContext()
    }

    /** Sends every [addContext] still waiting, in order, if the session is ready. */
    private fun sendPendingContext() {
        if (!connectionReady) return
        while (pendingContext.isNotEmpty()) {
            val (text, images) = pendingContext.removeFirst()
            send(RealtimeProtocol.contextItem(text, images))
        }
    }

    /** Cancels the running response and drops what was waiting. False when nothing was running. */
    fun stopSpeaking(): Boolean {
        if (!gate.isActive) return false
        send(RealtimeProtocol.responseCancel())
        gate.cancelled()
        return true
    }

    /**
     * False when the channel isn't ready or no call is waiting for this result: nothing is sent.
     * An output longer than [VoiceConfig.maxToolOutputChars] is replaced by a discard notice
     * ([RealtimeVoiceNotice.ToolOutputDiscarded]); a call already answered for timing out drops it.
     */
    fun sendToolResult(callId: String, output: String): Boolean {
        val name = toolNames[callId].orEmpty()
        val chars = output.length
        val limit = config.maxToolOutputChars
        val tooLong = chars > limit
        val sent = deliverToolResult(callId, if (tooLong) RealtimeProtocol.discardNotice(name, chars) else output)
        if (sent && tooLong) listener?.onNotice(RealtimeVoiceNotice.ToolOutputDiscarded(name, callId, chars, limit))
        return sent
    }

    private fun deliverToolResult(callId: String, output: String): Boolean {
        if (!connectionReady) return false
        toolNames.remove(callId)
        val action = gate.toolResult(callId)
        if (action !is ResponseGate.ToolResultAction.Send) return false
        send(RealtimeProtocol.toolResult(callId, output))
        if (action.continueNow) send(ResponseGate.Item.Continuation)
        return true
    }

    /** A tool call's time is up: if it still has no output, answer it with an error. */
    private fun toolCallTimedOut(callId: String) {
        if (callId !in gate.pendingCalls) return
        val name = toolNames[callId] ?: return
        if (deliverToolResult(callId, config.toolTimeoutOutput)) {
            listener?.onNotice(RealtimeVoiceNotice.ToolTimedOut(name, callId, config.toolTimeoutMs))
        }
    }

    /**
     * Replaces what the transcriber expects (people and place names) for the rest of the
     * session and any reconnect. Sent now when ready, else with the session config.
     */
    fun updateTranscription(prompt: String?, keywords: List<String>?) {
        transcriptionPrompt = prompt; transcriptionKeywords = keywords
        if (!connectionReady || config.readOnlyMode) return
        send(RealtimeProtocol.transcriptionUpdate(wire, prompt, keywords))
    }

    /**
     * The base session config, to send when the channel opens. Starts the echo check: a warning at
     * the first deadline, an error at the second (a two-stage check). Observation only.
     */
    fun sessionConfig(): JSONObject {
        echoEpoch++; echoUpdatesSent = 1; echoes = 0
        echoedInstructions = false; echoedTools = false; echoLate.clear()
        val fields = buildList {
            if (config.instructions.isNotEmpty()) add("instructions")
            if (!config.readOnlyMode && (config.tools?.length() ?: 0) > 0) add("tools")
        }
        if (fields.isNotEmpty()) {
            val epoch = echoEpoch
            postDelayed(CONFIG_ECHO_FIRST_DEADLINE_MS) {
                for (f in unconfirmed(fields, epoch)) { echoLate += f; listener?.onNotice(RealtimeVoiceNotice.ConfigEchoLate(f)) }
            }
            postDelayed(CONFIG_ECHO_ERROR_DEADLINE_MS) {
                for (f in unconfirmed(fields, epoch)) {
                    listener?.onNotice(RealtimeVoiceNotice.ConfigNotConfirmed(f, echoes, echoUpdatesSent))
                }
            }
        }
        return RealtimeProtocol.sessionUpdate(wire, transcriptionPrompt, transcriptionKeywords)
    }

    private fun unconfirmed(fields: List<String>, epoch: Int): List<String> {
        if (!connectionReady || epoch != echoEpoch) return emptyList()
        return fields.filter { if (it == "instructions") !echoedInstructions else !echoedTools }
    }

    /** One `session.updated`: what it confirms. An echo that omits a field doesn't clear one already confirmed. */
    private fun recordConfigEcho(json: JSONObject) {
        echoes++
        val session = json.optJSONObject("session")
        if (session?.optString("instructions").orEmpty().isNotEmpty()) {
            echoedInstructions = true
            if (echoLate.remove("instructions")) listener?.onNotice(RealtimeVoiceNotice.ConfigEchoArrivedLate("instructions"))
        }
        if ((session?.optJSONArray("tools")?.length() ?: 0) > 0) {
            echoedTools = true
            if (echoLate.remove("tools")) listener?.onNotice(RealtimeVoiceNotice.ConfigEchoArrivedLate("tools"))
        }
    }

    fun updateInstructions(instructions: String) {
        if (!connectionReady) { pendingInstructionsUpdate = instructions; return }
        send(JSONObject().put("type", "session.update")
            .put("session", JSONObject().put("type", "realtime").put("instructions", instructions)))
    }

    // MARK: Connection

    /**
     * The base session config went out. Sends the context that was waiting for it, and returns an
     * instructions update that was waiting for it.
     */
    fun channelReady(): String? {
        connectionReady = true
        conversing = true
        sendPendingContext()
        return pendingInstructionsUpdate.also { pendingInstructionsUpdate = null }
    }

    /** Sends what waited for the channel. */
    fun processPendingSpeech() {
        gate.next()?.let { send(it) }
    }

    /** The data channel closed, or the connection was lost: nothing more can be sent. */
    fun channelClosed() {
        connectionReady = false
    }

    /**
     * A connect is about to replace the connection. The old session's conversation goes, as on a
     * reconnect; what waits for a first connection stays.
     */
    fun replaceConnection() {
        if (conversing) reset(keepAnnouncements = true) else connectionReady = false
    }

    /**
     * The connection was shut down. [keepAnnouncements] (a reconnect): instructions, reads and
     * context that were waiting are kept and go once the new connection is ready. Tool calls and turns belong to
     * the old conversation and are dropped.
     */
    fun reset(keepAnnouncements: Boolean = false) {
        connectionReady = false
        conversing = false
        gate.reset(keepAnnouncements)
        toolNames.clear()
        echoEpoch++   // a pending echo check is for the old session
        if (!keepAnnouncements) { pendingInstructionsUpdate = null; pendingContext.clear() }
    }

    // MARK: Server events

    fun handleMessage(json: JSONObject) {
        val type = json.optString("type")
        when (type) {
            "output_audio_buffer.started" -> listener?.onStartSpeaking()
            "output_audio_buffer.stopped" -> listener?.onStopSpeaking()
            "input.audio_transcript.done", "conversation.item.input_audio_transcription.completed" ->
                json.optString("transcript").takeIf { it.isNotEmpty() }?.let { listener?.onTranscript(it, false) }
            "response.output_audio_transcript.done" ->
                json.optString("transcript").takeIf { it.isNotEmpty() }?.let { listener?.onTranscript(it, true) }
            "response.function_call_arguments.done" -> {
                val callId = json.optString("call_id"); val name = json.optString("name")
                val args = runCatching { JSONObject(json.optString("arguments")) }.getOrNull()
                if (callId.isNotEmpty() && name.isNotEmpty() && args != null) {
                    gate.toolCall(callId)   // the answer now waits on this call's output, for so long
                    toolNames[callId] = name
                    if (config.toolTimeoutMs > 0) postDelayed(config.toolTimeoutMs.toLong()) { toolCallTimedOut(callId) }
                    listener?.onToolCall(name, callId, args)
                }
            }
            "input_audio_buffer.speech_started" -> gate.handle(type, json)
            "input_audio_buffer.speech_stopped" -> {
                // The server starts the person's reply now. If it never does, don't hold the queue.
                val stamp = gate.speechStopped()
                postDelayed(PERSON_TURN_GRACE_MS) { gate.personTurnOver(stamp)?.let { send(it) } }
            }
            "response.created" -> {
                gate.handle(type, json)
                gate.takeCancellation()?.let { cancelResponse(it) }
            }
            "response.done", "response.cancelled", "error" -> gate.handle(type, json)?.let { send(it) }
            "session.updated" -> recordConfigEcho(json)
        }
        // After the engine's own handling, so the observer sees each event after any callback it triggered.
        listener?.onServerEvent(RealtimeServerEvent(type, json))
    }

    // MARK: Internals

    private fun submit(item: ResponseGate.Item) {
        gate.submit(item)?.let { send(it) }
    }

    /** Puts a gated item on the wire. The gate is already held for its response. */
    private fun send(item: ResponseGate.Item) {
        when (item) {
            is ResponseGate.Item.Speech -> {
                send(RealtimeProtocol.speakItem(config.systemSpeakDirectivePrefix, item.text))
                send(RealtimeProtocol.responseCreate())
            }
            is ResponseGate.Item.Instructions -> send(RealtimeProtocol.responseCreate(item.text, item.metadata))
            is ResponseGate.Item.Read -> send(RealtimeProtocol.responseCreate((item.prefix ?: DEFAULT_VERBATIM_PREFIX) + item.text))
            ResponseGate.Item.Continuation -> send(RealtimeProtocol.responseCreate())
        }
    }

    private fun cancelResponse(responseId: String) = send(RealtimeProtocol.responseCancel(responseId))

    companion object {
        /** How long after the person stops talking their reply may take to start before the queue goes. */
        const val PERSON_TURN_GRACE_MS = 2_000L
        /** The echo check warns at the first deadline and reports an error at the second. */
        const val CONFIG_ECHO_FIRST_DEADLINE_MS = 10_000L
        const val CONFIG_ECHO_ERROR_DEADLINE_MS = 45_000L
        const val DEFAULT_VERBATIM_PREFIX = "Read the following text exactly as written, word for word. " +
            "Do not summarize, interpret, or add commentary. Just read it aloud:\n\n"
    }
}
