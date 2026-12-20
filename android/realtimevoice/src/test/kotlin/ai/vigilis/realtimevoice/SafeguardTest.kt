package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The engine's three safeguards (CONTRACT §6): a tool that never
 * answers is answered with an error after `toolTimeoutMs`; an output over `maxToolOutputChars` is
 * replaced by a discard notice; the session config is checked against the `session.updated` echoes.
 * Plus the transcription vocabulary. Same tests as Swift `SafeguardTests` and web `safeguards.test.ts`.
 */
class SafeguardTest {
    private val sent = mutableListOf<JSONObject>()
    private val notices = mutableListOf<RealtimeVoiceNotice>()
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private lateinit var engine: VoiceEngine

    private fun make(config: VoiceConfig = VoiceConfig("agent", JSONArray().put(JSONObject().put("name", "lookup")))) {
        sent.clear(); notices.clear(); timers.clear()
        engine = VoiceEngine(config, send = { sent += it }, postDelayed = { ms, block -> timers += ms to block })
        engine.listener = object : RealtimeVoiceListener {
            override fun onNotice(notice: RealtimeVoiceNotice) { notices += notice }
        }
        engine.channelReady()
    }

    private fun event(type: String, extra: JSONObject = JSONObject()) = engine.handleMessage(extra.put("type", type))

    private fun toolCall(callId: String, name: String = "lookup") {
        event("response.created", JSONObject().put("response", JSONObject().put("id", "r1")))
        event("response.function_call_arguments.done", JSONObject().put("call_id", callId).put("name", name).put("arguments", "{}"))
        event("response.done", JSONObject().put("response", JSONObject().put("id", "r1").put("status", "completed")
            .put("output", JSONArray().put(JSONObject().put("type", "function_call").put("call_id", callId)))))
    }

    private fun fire(ms: Long) {
        val due = timers.filter { it.first == ms }
        timers.removeAll { it.first == ms }
        due.forEach { it.second() }
    }

    private val outputs: List<String> get() = sent.mapNotNull { e ->
        val item = e.optJSONObject("item")
        if (e.optString("type") == "conversation.item.create" && item?.optString("type") == "function_call_output") item.optString("output") else null
    }

    // tool timeout

    @Test fun aToolThatNeverAnswersIsAnsweredWithAnError() {
        make()
        toolCall("c1")
        fire(30_000)
        assertEquals(listOf(RealtimeProtocol.TOOL_TIMEOUT_OUTPUT), outputs)
        assertEquals(listOf(RealtimeVoiceNotice.ToolTimedOut("lookup", "c1", 30_000)), notices)
        assertTrue("the assistant goes on to say so", sent.any { it.optString("type") == "response.create" })
        assertFalse("the late result is dropped", engine.sendToolResult("c1", "{}"))
        assertEquals(1, outputs.size)
    }

    @Test fun aToolThatAnswersInTimeIsLeftAlone() {
        make()
        toolCall("c1")
        engine.sendToolResult("c1", """{"ok":true}""")
        fire(30_000)
        assertEquals(listOf("""{"ok":true}"""), outputs)
        assertEquals(emptyList<RealtimeVoiceNotice>(), notices)
    }

    @Test fun theTimeoutIsConfigurable() {
        make(VoiceConfig("agent", toolTimeoutMs = 5_000))
        toolCall("c1")
        fire(5_000)
        assertEquals(listOf(RealtimeVoiceNotice.ToolTimedOut("lookup", "c1", 5_000)), notices)
    }

    @Test fun theTimeoutOutputIsConfigurable() {
        make(VoiceConfig("agent", toolTimeoutOutput = """{"error":"No answer yet"}"""))
        toolCall("c1")
        fire(30_000)
        assertEquals(listOf("""{"error":"No answer yet"}"""), outputs)
    }

    // oversized output

    @Test fun anOutputOverTheLimitIsReplacedByADiscardNotice() {
        make(VoiceConfig("agent", maxToolOutputChars = 10))
        toolCall("c1", name = "site_report")
        engine.sendToolResult("c1", "x".repeat(11))
        val notice = JSONObject(outputs.single())
        assertEquals("site_report", notice.getString("toolName"))
        assertEquals(11, notice.getInt("originalSizeBytes"))
        assertEquals("Tool result exceeded the realtime channel size limit and was discarded.", notice.getString("error"))
        assertEquals(listOf(RealtimeVoiceNotice.ToolOutputDiscarded("site_report", "c1", 11, 10)), notices)
    }

    @Test fun anOutputAtTheLimitGoesAsIs() {
        make(VoiceConfig("agent", maxToolOutputChars = 10))
        toolCall("c1")
        engine.sendToolResult("c1", "x".repeat(10))
        assertEquals(listOf("x".repeat(10)), outputs)
        assertEquals(emptyList<RealtimeVoiceNotice>(), notices)
    }

    // config echo check

    private fun sendConfig() { sent += engine.sessionConfig() }

    @Test fun aConfirmedConfigRaisesNothing() {
        make()
        sendConfig()
        event("session.updated", JSONObject().put("session", JSONObject().put("instructions", "agent")
            .put("tools", JSONArray().put(JSONObject().put("name", "lookup")))))
        fire(10_000); fire(45_000)
        assertEquals(emptyList<RealtimeVoiceNotice>(), notices)
    }

    @Test fun aMissingEchoWarnsThenErrs() {
        make()
        sendConfig()
        fire(10_000)
        assertEquals(listOf(RealtimeVoiceNotice.ConfigEchoLate("instructions"), RealtimeVoiceNotice.ConfigEchoLate("tools")), notices)
        fire(45_000)
        assertEquals(listOf(
            RealtimeVoiceNotice.ConfigNotConfirmed("instructions", 0, 1),
            RealtimeVoiceNotice.ConfigNotConfirmed("tools", 0, 1),
        ), notices.drop(2))
    }

    @Test fun aLateEchoIsReportedAndClearsTheError() {
        make()
        sendConfig()
        event("session.updated", JSONObject().put("session", JSONObject().put("instructions", "agent")))
        fire(10_000)
        assertEquals(listOf(RealtimeVoiceNotice.ConfigEchoLate("tools")), notices)
        event("session.updated", JSONObject().put("session", JSONObject().put("tools", JSONArray().put(JSONObject().put("name", "lookup")))))
        fire(45_000)
        assertEquals(listOf(RealtimeVoiceNotice.ConfigEchoLate("tools"), RealtimeVoiceNotice.ConfigEchoArrivedLate("tools")), notices)
    }

    @Test fun noToolsMeansNoToolsCheck() {
        make(VoiceConfig("agent"))
        sendConfig()
        event("session.updated", JSONObject().put("session", JSONObject().put("instructions", "agent")))
        fire(10_000); fire(45_000)
        assertEquals(emptyList<RealtimeVoiceNotice>(), notices)
    }

    // transcription vocabulary

    private fun transcription(e: JSONObject) =
        e.optJSONObject("session")?.optJSONObject("audio")?.optJSONObject("input")?.optJSONObject("transcription")

    @Test fun theConfigCarriesTheTranscriptionPrompt() {
        make(VoiceConfig("agent", transcriptionPrompt = "North Gate, Dock 4"))
        sendConfig()
        assertEquals("North Gate, Dock 4", transcription(sent[0])?.optString("prompt"))
    }

    @Test fun noPromptMeansNoPromptField() {
        make()
        sendConfig()
        assertNotNull(transcription(sent[0]))
        assertFalse(transcription(sent[0])!!.has("prompt"))
    }

    @Test fun updatingTheVocabularyResendsTheWholeAudioInput() {
        make(VoiceConfig("agent", transcriptionModel = "gpt-live-transcribe"))
        engine.updateTranscription("Dock 4", listOf("Dock 4", "Kaleb"))
        assertEquals(1, sent.size)
        val input = sent[0].getJSONObject("session").getJSONObject("audio").getJSONObject("input")
        assertTrue("a partial audio.input would drop turn detection", input.has("turn_detection"))
        assertEquals("Dock 4", transcription(sent[0])?.optString("prompt"))
        assertEquals("""["Dock 4","Kaleb"]""", transcription(sent[0])?.optJSONArray("keywords").toString())
        assertFalse(sent[0].getJSONObject("session").has("instructions"))
    }

    @Test fun keywordsGoOnlyToAModelThatTakesThem() {
        make(VoiceConfig("agent", transcriptionModel = "gpt-4o-mini-transcribe", transcriptionKeywords = listOf("Kaleb")))
        sendConfig()
        assertNull(transcription(sent[0])?.optJSONArray("keywords"))
        assertTrue(VoiceConfig.transcriptionModelTakesKeywords("gpt-live-transcribe"))
        assertTrue(VoiceConfig.transcriptionModelTakesKeywords("gpt-transcribe"))
        assertFalse(VoiceConfig.transcriptionModelTakesKeywords("whisper-1"))
    }

    @Test fun noLanguageMeansNoLanguageField() {
        make(VoiceConfig("agent", transcriptionLanguage = null))
        sendConfig()
        assertFalse(transcription(sent[0])!!.has("language"))
    }

    @Test fun theMintsTranscriptionModelReplacesTheConfigs() {
        make(VoiceConfig("agent", transcriptionModel = "whisper-1", transcriptionKeywords = listOf("Kaleb")))
        engine.mintedTranscriptionModel = "gpt-live-transcribe"
        sendConfig()
        assertEquals("gpt-live-transcribe", transcription(sent[0])!!.getString("model"))
        assertEquals("Kaleb", transcription(sent[0])!!.getJSONArray("keywords").getString(0))
    }
}
