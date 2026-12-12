package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject

/*
 * Public API of the realtime voice engine: OpenAI's Realtime speech-to-speech model over WebRTC,
 * with server-driven tool calling. Kotlin port of RealtimeVoiceKit/RealtimeVoice.swift; the two
 * share a contract (realtime-voice/docs/CONTRACT.md), not code. Same seams:
 *   - EphemeralTokenProvider: the app mints the OpenAI ephemeral token with its own backend/auth.
 *   - RealtimeVoiceListener.onToolCall: the app runs the tool and calls sendToolResult.
 *   - VoiceConfig: instructions, tools, VAD, transcription; no app coupling.
 */

/** Callbacks, always delivered on the main thread. */
interface RealtimeVoiceListener {
    fun onTranscript(text: String, isResponse: Boolean) {}
    fun onStartSpeaking() {}
    fun onStopSpeaking() {}
    fun onConnect() {}
    fun onError(error: Throwable) {}
    fun onDisconnect() {}
    /** The model asked for a tool. Run it and reply with [VoiceController.sendToolResult]. */
    fun onToolCall(name: String, callId: String, arguments: JSONObject) {}
    /** Mic input level 0..1, ~10×/s while connected, for a level meter. */
    fun onInputLevel(level: Float) {}
    /**
     * Every event the Realtime API sent over the data channel, after the engine has handled it (so
     * after any callback above that the same event triggered). Observation only: nothing done here
     * changes the engine's behaviour. For app-side metrics (reply latency, tool waits, barge-ins).
     */
    fun onServerEvent(event: RealtimeServerEvent) {}
    /**
     * A phone call (or another app) took the audio. The engine has paused: mic off, the assistant's voice off,
     * any reply cancelled. The session stays up. iOS gets this from AVAudioSession's interruption.
     */
    fun onAudioInterrupted() {}
    /**
     * The interruption is over: communication mode, the route and the mic are back as they were.
     * [connectionLost]: the link failed meanwhile, so the app should reconnect.
     */
    fun onAudioInterruptionEnded(connectionLost: Boolean) {}
    /**
     * Something the engine did by itself to keep the assistant talking, or a problem it saw, for the app to
     * log or count ([RealtimeVoiceNotice], CONTRACT §6). The engine has already acted.
     */
    fun onNotice(notice: RealtimeVoiceNotice) {}
}

/**
 * Something the engine did by itself to keep the assistant talking, or a problem it saw. Same cases on every
 * engine (CONTRACT §6).
 */
sealed class RealtimeVoiceNotice {
    /**
     * A tool call got no output within [VoiceConfig.toolTimeoutMs]. The engine answered it with an
     * error, so the assistant says it couldn't get the answer instead of going silent; a later result for the
     * call is dropped.
     */
    data class ToolTimedOut(val name: String, val callId: String, val afterMs: Int) : RealtimeVoiceNotice()
    /**
     * A tool's output was longer than [VoiceConfig.maxToolOutputChars] (UTF-16 units). The engine
     * sent a discard notice instead. This loses an answer: log it as an error.
     */
    data class ToolOutputDiscarded(val name: String, val callId: String, val chars: Int, val limit: Int) : RealtimeVoiceNotice()
    /** [field] ("instructions" or "tools") not in any `session.updated` 10 s after the config: a warning. */
    data class ConfigEchoLate(val field: String) : RealtimeVoiceNotice()
    /** A late [field] echo arrived after the warning and before the error deadline. */
    data class ConfigEchoArrivedLate(val field: String) : RealtimeVoiceNotice()
    /** [field] still unconfirmed 45 s after the config: the assistant may be running without it. An error. */
    data class ConfigNotConfirmed(val field: String, val echoes: Int, val updatesSent: Int) : RealtimeVoiceNotice()
}

/** One server event from the data channel, undecoded beyond JSON. */
class RealtimeServerEvent(
    /** The event's `type`, e.g. `input_audio_buffer.speech_stopped`. */
    val type: String,
    /** The whole event. */
    val payload: JSONObject,
    /** When the engine received it (epoch ms). */
    val receivedAtMs: Long = System.currentTimeMillis(),
)

/**
 * The audio-relevant entries of one WebRTC stats report, numeric values only, keyed by the standard
 * W3C stats field names (`packetsLost`, `jitter`, `currentRoundTripTime`, …). Counters are cumulative
 * since the connection started; an empty map means the report had no such entry.
 */
data class RealtimeStatsReport(
    /** `inbound-rtp`, kind audio: the model's voice arriving. */
    val inboundAudio: Map<String, Double> = emptyMap(),
    /** `outbound-rtp`, kind audio: the mic going out. */
    val outboundAudio: Map<String, Double> = emptyMap(),
    /** `media-source`, kind audio: the local mic track (level, echo return loss). */
    val micSource: Map<String, Double> = emptyMap(),
    /** The selected (or nominated) ICE candidate pair that succeeded: round-trip time, bitrate. */
    val candidatePair: Map<String, Double> = emptyMap(),
    /** When the report was taken (epoch ms). */
    val takenAtMs: Long = System.currentTimeMillis(),
)

/** Supplies a short-lived OpenAI Realtime ephemeral token (starts with "ek_"). */
interface EphemeralTokenProvider {
    suspend fun ephemeralToken(): String
    /** The Realtime "calls" URL the mint returned (OpenAI or an Azure failover). Read after [ephemeralToken]. */
    val realtimeCallsUrl: String? get() = null
    /** Realtime model id from the mint (informational). */
    val model: String? get() = null
    /** Input-transcription model the mint chose. Read after [ephemeralToken]; replaces [VoiceConfig.transcriptionModel]. */
    val transcriptionModel: String? get() = null
}

data class VoiceConfig(
    /** System instructions, usually fetched from the backend with [tools]. */
    val instructions: String,
    /** Tool JSON schemas, passed straight into session.update. null = no tools. */
    val tools: JSONArray? = null,
    /** Disables mic input, turn detection and tools (TTS-only). */
    val readOnlyMode: Boolean = false,
    val vadThreshold: Double = 0.75,
    val vadSilenceDurationMs: Int = 2000,
    val vadPrefixPaddingMs: Int = 300,
    val transcriptionModel: String = "whisper-1",
    /** null or empty: not sent (the model detects the language). */
    val transcriptionLanguage: String? = "en",
    /**
     * What the transcriber should expect (people and place names), sent as the transcription
     * `prompt` (OpenAI's limit is 1,024 characters). null or empty: none. See
     * [VoiceController.updateTranscription].
     */
    val transcriptionPrompt: String? = null,
    /** Names to spell exactly, sent as `keywords` only to a model that takes them ([transcriptionModelTakesKeywords]). */
    val transcriptionKeywords: List<String>? = null,
    /** How long a tool call may go without output before the engine answers it with an error. 0 or less: none. */
    val toolTimeoutMs: Int = 30_000,
    /** The longest tool output sent as is, in UTF-16 units; longer is replaced by a discard notice. */
    val maxToolOutputChars: Int = 50_000,
    val systemSpeakDirectivePrefix: String =
        "[System directive — not from the user] Say this to the user naturally: ",
) {
    companion object {
        /** Whether a transcription model takes `keywords`. */
        fun transcriptionModelTakesKeywords(model: String): Boolean =
            model.startsWith("gpt-live-transcribe") || model.startsWith("gpt-transcribe")
    }
}

/** An event bigger than the data channel's negotiated limit: refused rather than silently dropped. */
class RealtimeVoiceMessageTooLarge(val eventType: String, val bytes: Int, val limit: Int) :
    Exception("Voice setup was too large to send ($bytes bytes; the connection carries $limit)")

sealed class RealtimeVoiceError(message: String) : Exception(message) {
    object NoSessionToken : RealtimeVoiceError("Failed to get session token")
    object PeerConnectionFailed : RealtimeVoiceError("Failed to create peer connection")
    object OpenAIConnectionFailed : RealtimeVoiceError("Failed to connect to voice service")
    class OpenAIConnectionFailedWithDetails(val status: Int, detail: String) :
        RealtimeVoiceError("Voice service error (HTTP $status): $detail")
    object InvalidSdp : RealtimeVoiceError("Invalid session description")
    object ConnectionLost : RealtimeVoiceError("Voice connection lost")
}

/** Pure protocol helpers, unit-tested without WebRTC. */
object RealtimeProtocol {
    /** Picks the audio entries out of a stats report's (type, members) pairs. */
    fun statsReport(entries: List<Pair<String, Map<String, Any?>>>, takenAtMs: Long = System.currentTimeMillis()): RealtimeStatsReport {
        fun numbers(m: Map<String, Any?>): Map<String, Double> = buildMap {
            for ((k, v) in m) {
                // Booleans and strings are not stats values; WebRTC hands numbers as Long/Double/BigInteger.
                val d = (v as? Number)?.toDouble() ?: continue
                if (d.isFinite()) put(k, d)
            }
        }
        fun isAudio(m: Map<String, Any?>) = (m["kind"] ?: m["mediaType"]) == "audio"
        var inbound = emptyMap<String, Double>(); var outbound = emptyMap<String, Double>()
        var source = emptyMap<String, Double>(); var pair = emptyMap<String, Double>()
        for ((type, m) in entries) when {
            type == "inbound-rtp" && isAudio(m) -> inbound = numbers(m)
            type == "outbound-rtp" && isAudio(m) -> outbound = numbers(m)
            type == "media-source" && isAudio(m) -> source = numbers(m)
            type == "candidate-pair" && (m["nominated"] == true || m["selected"] == true) && m["state"] == "succeeded" ->
                pair = numbers(m)
        }
        return RealtimeStatsReport(inbound, outbound, source, pair, takenAtMs)
    }

    const val DEFAULT_CALLS_URL = "https://api.openai.com/v1/realtime/calls"
    const val DATA_CHANNEL_LABEL = "_oai_dc"

    /**
     * Effective data-channel message limit: the smaller `a=max-message-size` of offer and answer.
     * RFC 8841: an absent attribute means 65,536; 0 means unlimited (null when both sides say so).
     */
    fun negotiatedMaxMessageSize(localSdp: String, remoteSdp: String): Int? {
        fun limit(sdp: String): Int? {
            for (raw in sdp.lineSequence()) {
                val line = raw.trim()
                if (!line.startsWith("a=max-message-size:")) continue
                val v = line.removePrefix("a=max-message-size:").toIntOrNull() ?: return 65_536
                return if (v == 0) null else v
            }
            return 65_536
        }
        val l = limit(localSdp); val r = limit(remoteSdp)
        return when {
            l != null && r != null -> minOf(l, r)
            else -> l ?: r
        }
    }

    fun sessionUpdate(
        config: VoiceConfig,
        prompt: String? = config.transcriptionPrompt,
        keywords: List<String>? = config.transcriptionKeywords,
    ): JSONObject {
        val session = JSONObject().put("type", "realtime").put("instructions", config.instructions)
        if (!config.readOnlyMode) {
            config.tools?.let { session.put("tools", it).put("tool_choice", "auto") }
            session.put("audio", JSONObject().put("input", audioInput(config, prompt, keywords)))
        }
        return JSONObject().put("type", "session.update").put("session", session)
    }

    /**
     * A new transcription vocabulary. The whole `audio.input` goes again, turn detection included:
     * the server merges session.update at the top level only.
     */
    fun transcriptionUpdate(config: VoiceConfig, prompt: String?, keywords: List<String>?): JSONObject =
        JSONObject().put("type", "session.update").put("session", JSONObject().put("type", "realtime")
            .put("audio", JSONObject().put("input", audioInput(config, prompt, keywords))))

    /** `transcription` and `turn_detection`, always together. */
    fun audioInput(config: VoiceConfig, prompt: String?, keywords: List<String>?): JSONObject {
        val transcription = JSONObject().put("model", config.transcriptionModel)
        config.transcriptionLanguage?.takeIf { it.isNotEmpty() }?.let { transcription.put("language", it) }
        prompt?.trim()?.takeIf { it.isNotEmpty() }?.let { transcription.put("prompt", it) }
        if (!keywords.isNullOrEmpty() && VoiceConfig.transcriptionModelTakesKeywords(config.transcriptionModel)) {
            transcription.put("keywords", JSONArray(keywords))
        }
        return JSONObject()
            .put("transcription", transcription)
            .put("turn_detection", JSONObject()
                .put("type", "server_vad")
                .put("threshold", config.vadThreshold)
                .put("silence_duration_ms", config.vadSilenceDurationMs)
                .put("prefix_padding_ms", config.vadPrefixPaddingMs)
                .put("create_response", true))
    }

    /** The discard notice: the assistant asks the person to narrow the request. */
    fun discardNotice(tool: String, chars: Int): String = JSONObject()
        .put("error", "Tool result exceeded the realtime channel size limit and was discarded.")
        .put("hint", "Ask the user to narrow the request, or call a smaller-scoped tool.")
        .put("originalSizeBytes", chars)
        .put("toolName", tool)
        .toString()

    /** What the assistant is handed when a tool times out. */
    const val TOOL_TIMEOUT_OUTPUT = "{\"error\":\"Tool execution failed\"}"

    fun speakItem(prefix: String, text: String): JSONObject = JSONObject()
        .put("type", "conversation.item.create")
        .put("item", JSONObject().put("type", "message").put("role", "user")
            .put("content", JSONArray().put(JSONObject().put("type", "input_text").put("text", prefix + text))))

    /**
     * A user message added as context, with no reply asked for ([VoiceController.addContext]): the
     * text, then one `input_image` per image, in order.
     */
    fun contextItem(text: String, images: List<String> = emptyList()): JSONObject {
        val content = JSONArray().put(JSONObject().put("type", "input_text").put("text", text))
        for (image in images) content.put(JSONObject().put("type", "input_image").put("image_url", image))
        return JSONObject()
            .put("type", "conversation.item.create")
            .put("item", JSONObject().put("type", "message").put("role", "user").put("content", content))
    }

    fun toolResult(callId: String, output: String): JSONObject = JSONObject()
        .put("type", "conversation.item.create")
        .put("item", JSONObject().put("type", "function_call_output").put("call_id", callId).put("output", output))

    fun responseCreate(instructions: String? = null, metadata: Map<String, String>? = null): JSONObject =
        JSONObject().put("type", "response.create").apply {
            if (instructions != null) {
                val response = JSONObject().put("instructions", instructions)
                if (metadata != null) response.put("metadata", JSONObject(metadata))
                put("response", response)
            }
        }

    /** Cancels one response by id, not whatever is running. */
    fun responseCancel(responseId: String? = null): JSONObject = JSONObject().put("type", "response.cancel").apply {
        if (responseId != null) put("response_id", responseId)
    }

    /** Pulls the best human message out of an error body (OpenAI JSON shapes or plain text). */
    fun errorMessage(body: String, isJson: Boolean): String {
        if (!isJson) return body.take(200)
        return runCatching {
            val j = JSONObject(body)
            val e = j.opt("error")
            when {
                e is JSONObject && e.optString("message").isNotEmpty() -> e.getString("message")
                e is JSONObject && e.optString("code").isNotEmpty() -> "Error ${e.getString("code")}"
                e is String -> e
                j.optString("message").isNotEmpty() -> j.getString("message")
                else -> null
            }
        }.getOrNull() ?: "Failed to connect to voice service"
    }
}
