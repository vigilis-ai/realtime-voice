package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Context added without asking for a reply, with images. Same tests as Swift `AddContextTests` and the
 * addContext tests in web `controller.test.ts`.
 */
class AddContextTest {
    private val sent = mutableListOf<JSONObject>()
    private val engine = VoiceEngine(VoiceConfig("agent", null, toolTimeoutMs = 0), send = { sent += it }, postDelayed = { _, _ -> })

    private val types get() = sent.map { it.getString("type") }
    private val contexts get() = sent.filter {
        it.getString("type") == "conversation.item.create" && it.getJSONObject("item").getString("type") == "message"
    }.map { it.getJSONObject("item").getJSONArray("content").getJSONObject(0).getString("text") }

    private fun event(type: String, extra: JSONObject = JSONObject()) = engine.handleMessage(extra.put("type", type))

    @Test fun itAddsOneUserMessageAndAsksForNoReply() {
        engine.channelReady()
        engine.addContext("Gate 4 is closed for repairs.")
        assertEquals(1, sent.size)
        val expected = JSONObject().put("type", "conversation.item.create").put("item", JSONObject()
            .put("type", "message").put("role", "user")
            .put("content", JSONArray().put(JSONObject().put("type", "input_text").put("text", "Gate 4 is closed for repairs."))))
        assertEquals(expected.toString(), sent[0].toString())
    }

    @Test fun itAttachesImagesAfterTheTextInOrder() {
        engine.channelReady()
        engine.addContext("Photo 2 is on screen.", listOf("data:image/jpeg;base64,AAA", "data:image/jpeg;base64,BBB"))
        assertEquals(listOf("conversation.item.create"), types)
        val content = sent[0].getJSONObject("item").getJSONArray("content")
        assertEquals(listOf("input_text", "input_image", "input_image"), (0 until content.length()).map { content.getJSONObject(it).getString("type") })
        assertEquals("Photo 2 is on screen.", content.getJSONObject(0).getString("text"))
        assertEquals("data:image/jpeg;base64,AAA", content.getJSONObject(1).getString("image_url"))
        assertEquals("data:image/jpeg;base64,BBB", content.getJSONObject(2).getString("image_url"))
    }

    @Test fun imagesWaitWithTheirTextBeforeReady() {
        engine.addContext("A", listOf("data:image/jpeg;base64,AAA"))
        assertTrue(sent.isEmpty())
        engine.channelReady()
        assertEquals(listOf("A"), contexts)
        val content = sent[0].getJSONObject("item").getJSONArray("content")
        assertEquals("data:image/jpeg;base64,AAA", content.getJSONObject(1).getString("image_url"))
    }

    @Test fun itGoesAtOnceWhileAResponseRuns() {
        engine.channelReady()
        event("response.created", JSONObject().put("response", JSONObject().put("id", "r1")))
        engine.addContext("NOTE")
        assertEquals(listOf("conversation.item.create"), types)
        assertEquals(listOf("NOTE"), contexts)
    }

    @Test fun itGoesAtOnceWhileAToolCallIsUnanswered() {
        engine.channelReady()
        event("response.created", JSONObject().put("response", JSONObject().put("id", "r1")))
        event("response.function_call_arguments.done", JSONObject().put("call_id", "c1").put("name", "lookup").put("arguments", "{}"))
        event("response.done", JSONObject().put("response", JSONObject().put("id", "r1")))
        engine.addContext("NOTE")
        assertEquals(listOf("conversation.item.create"), types)
        assertEquals(listOf("NOTE"), contexts)
    }

    @Test fun beforeReadyItWaitsThenGoesInOrderAheadOfAnnouncements() {
        engine.addContext("A")
        engine.instruct("ALERT")
        engine.addContext("B")
        assertTrue(sent.isEmpty())
        engine.channelReady()
        engine.processPendingSpeech()
        assertEquals(listOf("A", "B"), contexts)
        assertEquals(listOf("conversation.item.create", "conversation.item.create", "response.create"), types)
    }

    @Test fun aReconnectKeepsContextStillWaiting() {
        engine.channelReady()
        engine.channelClosed()
        engine.addContext("NOTE")
        assertTrue(sent.isEmpty())
        engine.reset(keepAnnouncements = true)
        engine.channelReady()
        engine.processPendingSpeech()
        assertEquals(listOf("NOTE"), contexts)
        assertTrue("response.create" !in types)
    }

    @Test fun aShutdownDropsContextStillWaiting() {
        engine.addContext("NOTE")
        engine.reset()
        engine.channelReady()
        assertTrue(sent.isEmpty())
    }
}
