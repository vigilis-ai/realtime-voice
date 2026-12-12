package ai.vigilis.realtimevoice

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Runs every scenario file in docs/scenarios through the Kotlin engine (VoiceEngine: everything
 * VoiceController decides, minus WebRTC) against the fake server, and compares the log with the
 * scenario's "kotlin" record. Same runner as Swift `ScenarioTests` and web `scenarios.test.ts`.
 */
class ScenarioTest {

    private val dir: File = generateSequence(File(System.getProperty("user.dir")).absoluteFile) { it.parentFile }
        .map { File(it, "docs/scenarios") }
        .first { it.isDirectory }

    @Test fun everyScenarioMatchesItsKotlinRecord() {
        val files = dir.listFiles { f -> f.name.endsWith(".json") }!!.sortedBy { it.name }
        assertTrue("no scenarios in $dir", files.isNotEmpty())
        val failures = files.mapNotNull { file ->
            val scenario = JSONObject(file.readText())
            val record = scenario.getJSONObject("engines").optJSONObject("kotlin")
                ?: return@mapNotNull "${file.name}: no \"kotlin\" record"
            if (record.has("unsupported")) return@mapNotNull null
            val expected = record.getJSONArray("log").let { a -> List(a.length()) { a.getString(it) } }
            val actual = run(scenario.getJSONArray("steps"))
            if (actual == expected) null
            else "${file.name}\n  expected: $expected\n  actual:   ${JSONArray(actual)}"
        }
        if (failures.isNotEmpty()) fail("Kotlin scenarios that differ from their record:\n" + failures.joinToString("\n"))
    }

    private fun run(steps: JSONArray): List<String> {
        // Timers the engine set, run in the order they fall due once the events in flight are handled.
        val timers = mutableListOf<Pair<Long, () -> Unit>>()
        lateinit var server: FakeRealtimeServer
        val engine = VoiceEngine(
            // Every scenario answers its tool calls; the timeout has its own tests (SafeguardTest).
            VoiceConfig("agent", null, toolTimeoutMs = 0, systemSpeakDirectivePrefix = FakeRealtimeServer.SPEAK_PREFIX), send = { server.received(it) },
            postDelayed = { ms, block -> timers += ms to block })
        server = FakeRealtimeServer({ engine.handleMessage(it) }) {
            if (timers.isEmpty()) false
            else { val due = timers.sortedBy { it.first }; timers.clear(); due.forEach { it.second() }; true }
        }
        engine.channelReady()
        for (i in 0 until steps.length()) {
            val step = steps.getJSONObject(i)
            when (step.optString("app")) {
                "" -> {
                    server.step(step)
                    when (step.optString("connection")) {
                        "drops" -> engine.channelClosed()
                        // VoiceController.reconnect(): announcements kept, then a new channel opens.
                        "returns" -> { timers.clear(); engine.reset(keepAnnouncements = true); engine.channelReady(); engine.processPendingSpeech() }
                    }
                }
                "instruct" -> engine.instruct(step.getString("text"), step.optString("tag").takeIf { it.isNotEmpty() }?.let { mapOf("alert" to it) })
                "withdraw" -> engine.withdrawInstructions(mapOf("alert" to step.getString("tag")))
                "readText" -> engine.readText(step.getString("text"))
                "speak" -> engine.speak(step.getString("text"))
                "addContext" -> engine.addContext(step.getString("text"))
                "toolResult" -> engine.sendToolResult(step.getString("call"), "{}")
                "stop" -> engine.stopSpeaking()
                "updateInstructions" -> engine.updateInstructions(step.getString("text"))
                else -> error("unknown app step $step")
            }
            server.flush()
        }
        return server.log
    }
}
