package ai.vigilis.realtimevoice

import ai.vigilis.realtimevoice.ResponseGate.Item
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The two rules the scenarios can't reach on their own. Same tests as Swift `PersonTurnAndReconnectTests`. */
class PersonTurnAndReconnectTest {
    private fun ready() = ResponseGate().apply { ready = true }
    private fun created(id: String) = JSONObject().put("response", JSONObject().put("id", id))

    @Test fun anAnnouncementWaitsWhileThePersonTalks() {
        val gate = ready()
        gate.handle("input_audio_buffer.speech_started", JSONObject())
        assertNull(gate.submit(Item.Instructions("ALERT")))
        gate.handle("response.created", created("r1"))
        assertEquals(Item.Instructions("ALERT"), gate.handle("response.done", JSONObject()))
    }

    @Test fun theQueueGoesIfThePersonsReplyNeverStarts() {
        val gate = ready()
        gate.handle("input_audio_buffer.speech_started", JSONObject())
        assertNull(gate.submit(Item.Instructions("ALERT")))
        val stamp = gate.speechStopped()
        assertEquals(Item.Instructions("ALERT"), gate.personTurnOver(stamp))
    }

    @Test fun aGraceTimerFromAnEarlierStopDoesNothing() {
        val gate = ready()
        gate.handle("input_audio_buffer.speech_started", JSONObject())
        assertNull(gate.submit(Item.Instructions("ALERT")))
        val first = gate.speechStopped()
        gate.handle("input_audio_buffer.speech_started", JSONObject())
        val second = gate.speechStopped()
        assertNull(gate.personTurnOver(first))
        assertEquals(Item.Instructions("ALERT"), gate.personTurnOver(second))
    }

    @Test fun aReconnectKeepsAnnouncementsAndDropsTheRest() {
        val gate = ready()
        gate.handle("response.created", created("r1"))
        gate.toolCall("c1")
        gate.submit(Item.Speech("turn"))
        gate.submit(Item.Instructions("ALERT"))
        gate.submit(Item.Read("REPORT", null))
        gate.reset(keepAnnouncements = true)
        assertEquals(listOf(Item.Read("REPORT", null), Item.Instructions("ALERT")), gate.queue.toList())
        assertTrue(gate.pendingCalls.isEmpty())
        assertFalse(gate.isActive)
        gate.ready = true
        assertEquals(Item.Read("REPORT", null), gate.next())
    }

    @Test fun aShutdownDropsEverything() {
        val gate = ready()
        gate.handle("response.created", created("r1"))
        gate.submit(Item.Instructions("ALERT"))
        gate.reset()
        assertTrue(gate.queue.isEmpty())
    }

    // connect on an open session (Swift: ConnectAttemptTests)

    private val replacedSent = mutableListOf<String>()
    private val replacedTimers = mutableListOf<() -> Unit>()
    private fun replacedEngine() = VoiceEngine(VoiceConfig("agent"), send = { replacedSent += it.optString("type") },
        postDelayed = { _, block -> replacedTimers += block })

    @Test fun connectOnAnOpenSessionDropsItsConversationAndKeepsAnnouncements() {
        val engine = replacedEngine()
        engine.channelReady()
        engine.handleMessage(org.json.JSONObject("""{"type":"response.created","response":{"id":"r1"}}"""))
        engine.handleMessage(org.json.JSONObject(
            """{"type":"response.function_call_arguments.done","name":"lookup","call_id":"c1","arguments":"{}"}"""))
        engine.instruct("ALERT")
        engine.replaceConnection()
        engine.channelReady()
        engine.processPendingSpeech()
        replacedTimers.toList().forEach { it() }   // the old call's timeout
        assertEquals(listOf("response.create"), replacedSent)
    }

    @Test fun whatAnUnreadySessionStartedDoesNotHoldTheNextOneAndWhatWaitedStays() {
        val engine = replacedEngine()
        engine.speak("hello")
        engine.handleMessage(org.json.JSONObject("""{"type":"response.created","response":{"id":"r1"}}"""))
        engine.handleMessage(org.json.JSONObject(
            """{"type":"response.function_call_arguments.done","name":"lookup","call_id":"c1","arguments":"{}"}"""))
        engine.replaceConnection()
        engine.channelReady()
        engine.processPendingSpeech()
        assertEquals(listOf("conversation.item.create", "response.create"), replacedSent)
    }

    @Test fun anOldSessionsGraceTimerLeavesTheNewPersonsTurnAlone() {
        val gate = ResponseGate()
        gate.ready = true
        gate.handle("input_audio_buffer.speech_started", org.json.JSONObject())
        val old = gate.speechStopped()
        gate.reset(keepAnnouncements = true)
        gate.ready = true
        gate.handle("input_audio_buffer.speech_started", org.json.JSONObject())
        assertEquals(null, gate.submit(ResponseGate.Item.Instructions("ALERT")))
        assertEquals(null, gate.personTurnOver(old))
    }

    @Test fun aTurnAskedForBeforeTheFirstConnectionSurvivesAFailedConnect() {
        val engine = replacedEngine()
        engine.speak("hello")
        engine.replaceConnection()
        engine.replaceConnection()
        engine.channelReady()
        engine.processPendingSpeech()
        assertEquals(listOf("conversation.item.create", "response.create"), replacedSent)
    }
}
