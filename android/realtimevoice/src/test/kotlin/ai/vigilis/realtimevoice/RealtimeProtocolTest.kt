package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RealtimeProtocolTest {
    @Test fun maxMessageSize_takesSmallerSide() =
        assertEquals(1000, RealtimeProtocol.negotiatedMaxMessageSize("a=max-message-size:262144", "a=max-message-size:1000"))

    @Test fun maxMessageSize_absentMeansRfcDefault() =
        assertEquals(65_536, RealtimeProtocol.negotiatedMaxMessageSize("v=0", "a=max-message-size:262144"))

    @Test fun maxMessageSize_zeroBothSidesIsUnlimited() =
        assertNull(RealtimeProtocol.negotiatedMaxMessageSize("a=max-message-size:0", "a=max-message-size:0"))

    @Test fun maxMessageSize_zeroOneSideUsesOther() =
        assertEquals(5000, RealtimeProtocol.negotiatedMaxMessageSize("a=max-message-size:0", "a=max-message-size:5000"))

    @Test fun sessionUpdate_interactiveCarriesToolsAndServerVad() {
        val tools = JSONArray().put(JSONObject().put("type", "function").put("name", "log_incident"))
        val s = RealtimeProtocol.sessionUpdate(VoiceConfig("be brief", tools)).getJSONObject("session")
        assertEquals("realtime", s.getString("type"))
        assertEquals("auto", s.getString("tool_choice"))
        assertEquals("log_incident", s.getJSONArray("tools").getJSONObject(0).getString("name"))
        val td = s.getJSONObject("audio").getJSONObject("input").getJSONObject("turn_detection")
        assertEquals("server_vad", td.getString("type"))
        assertEquals(2000, td.getInt("silence_duration_ms"))
        assertTrue(td.getBoolean("create_response"))
    }

    @Test fun sessionUpdate_readOnlyHasNoInputOrTools() {
        val s = RealtimeProtocol.sessionUpdate(VoiceConfig("x", JSONArray(), readOnlyMode = true)).getJSONObject("session")
        assertFalse(s.has("audio")); assertFalse(s.has("tools"))
    }

    @Test fun toolResult_shape() {
        val item = RealtimeProtocol.toolResult("call_1", "{\"ok\":true}").getJSONObject("item")
        assertEquals("function_call_output", item.getString("type"))
        assertEquals("call_1", item.getString("call_id"))
    }

    @Test fun responseCreate_withInstructionsCarriesThemAtResponseLevel() {
        val e = RealtimeProtocol.responseCreate("Tell the user about the alert.")
        assertEquals("response.create", e.getString("type"))
        assertEquals("Tell the user about the alert.", e.getJSONObject("response").getString("instructions"))
        assertFalse(e.has("item"))
    }

    @Test fun responseCreate_bareHasNoResponseObject() {
        val e = RealtimeProtocol.responseCreate()
        assertEquals("""{"type":"response.create"}""", e.toString())
    }

    @Test fun speakItem_isAUserTurn() {
        val item = RealtimeProtocol.speakItem("[P] ", "hi").getJSONObject("item")
        assertEquals("user", item.getString("role"))
        assertEquals("[P] hi", item.getJSONArray("content").getJSONObject(0).getString("text"))
    }

    @Test fun errorMessage_prefersNestedMessageThenCode() {
        assertEquals("bad token", RealtimeProtocol.errorMessage("""{"error":{"message":"bad token"}}""", true))
        assertEquals("Error rate_limited", RealtimeProtocol.errorMessage("""{"error":{"code":"rate_limited"}}""", true))
        assertEquals("nope", RealtimeProtocol.errorMessage("""{"error":"nope"}""", true))
        assertEquals("plain", RealtimeProtocol.errorMessage("plain", false))
    }

    @Test fun statsReport_picksAudioEntriesAndTheSucceededPair() {
        val r = RealtimeProtocol.statsReport(listOf(
            "inbound-rtp" to mapOf("kind" to "video", "packetsLost" to 99L),
            "inbound-rtp" to mapOf("kind" to "audio", "packetsLost" to 3L, "jitter" to 0.012),
            "outbound-rtp" to mapOf("kind" to "audio", "packetsSent" to java.math.BigInteger.valueOf(500)),
            "media-source" to mapOf("kind" to "audio", "audioLevel" to 0.2),
            "candidate-pair" to mapOf("nominated" to false, "state" to "succeeded", "currentRoundTripTime" to 9.0),
            "candidate-pair" to mapOf("nominated" to true, "state" to "succeeded", "currentRoundTripTime" to 0.08),
        ))
        assertEquals(3.0, r.inboundAudio["packetsLost"])
        assertEquals(0.012, r.inboundAudio["jitter"])
        assertNull(r.inboundAudio["kind"])
        assertEquals(500.0, r.outboundAudio["packetsSent"])
        assertEquals(0.2, r.micSource["audioLevel"])
        assertEquals(0.08, r.candidatePair["currentRoundTripTime"])
        assertNull("booleans are not stats values", r.candidatePair["nominated"])
    }
}
