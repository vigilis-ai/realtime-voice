// SafeguardTests — the kit's three safeguards (CONTRACT §6):
// a tool that never answers is answered with an error after `toolTimeoutMs`; an output over
// `maxToolOutputChars` is replaced by a discard notice; the session config is checked against the
// `session.updated` echoes. Plus the transcription prompt. Same tests as Kotlin `SafeguardTest`
// and web `safeguards.test.ts`.
//
// Driven through VoiceController's DEBUG seams (no WebRTC); timers through `afterDelay`.

import XCTest
@testable import RealtimeVoiceKit

final class SafeguardTests: XCTestCase {

    private var controller: VoiceController!
    private var sent: [[String: Any]] = []
    private var notices: [RealtimeVoiceNotice] = []
    private var timers: [(delay: TimeInterval, run: () -> Void)] = []
    private var delegate: Recorder!

    private func make(_ config: VoiceConfig = VoiceConfig(instructions: "agent", tools: [["name": "lookup"]])) {
        sent = []; notices = []; timers = []
        controller = VoiceController(config: config, tokenProvider: Tokens())
        controller.outgoingEventSinkForTesting = { [unowned self] in self.sent.append($0) }
        controller.afterDelay = { [unowned self] delay, block in self.timers.append((delay, block)) }
        delegate = Recorder { [unowned self] in self.notices.append($0) }
        controller.delegate = delegate
        controller.markConnectionReadyForTesting()
    }

    private func event(_ type: String, _ extra: [String: Any] = [:]) {
        var json = extra
        json["type"] = type
        controller.injectIncomingEventForTesting(json)
    }

    private func toolCall(_ callId: String, name: String = "lookup") {
        event("response.created", ["response": ["id": "r1"]])
        event("response.function_call_arguments.done", ["call_id": callId, "name": name, "arguments": "{}"])
        event("response.done", ["response": ["id": "r1", "status": "completed",
                                             "output": [["type": "function_call", "call_id": callId]]]])
    }

    private func fire(_ delay: TimeInterval) {
        let due = timers.filter { $0.delay == delay }
        timers.removeAll { $0.delay == delay }
        due.forEach { $0.run() }
    }

    private var outputs: [(callId: String, output: String)] {
        sent.compactMap { e in
            guard e["type"] as? String == "conversation.item.create", let item = e["item"] as? [String: Any],
                  item["type"] as? String == "function_call_output" else { return nil }
            return (item["call_id"] as? String ?? "", item["output"] as? String ?? "")
        }
    }

    // MARK: tool timeout

    func testAToolThatNeverAnswersIsAnsweredWithAnError() {
        make()
        toolCall("c1")
        fire(30)
        XCTAssertEqual(outputs.map(\.output), [VoiceConfig.defaultToolTimeoutOutput])
        XCTAssertEqual(notices, [.toolTimedOut(name: "lookup", callId: "c1", afterMs: 30_000)])
        XCTAssertTrue(sent.contains { $0["type"] as? String == "response.create" }, "the assistant goes on to say so")
        // The real result, late, is dropped: the call was answered.
        controller.sendToolResult(callId: "c1", output: "{}")
        XCTAssertEqual(outputs.count, 1)
    }

    func testAToolThatAnswersInTimeIsLeftAlone() {
        make()
        toolCall("c1")
        controller.sendToolResult(callId: "c1", output: #"{"ok":true}"#)
        fire(30)
        XCTAssertEqual(outputs.map(\.output), [#"{"ok":true}"#])
        XCTAssertEqual(notices, [])
    }

    func testTheTimeoutIsConfigurable() {
        make(VoiceConfig(instructions: "agent", toolTimeoutMs: 5_000))
        toolCall("c1")
        fire(5)
        XCTAssertEqual(notices, [.toolTimedOut(name: "lookup", callId: "c1", afterMs: 5_000)])
    }

    func testTheTimeoutOutputIsConfigurable() {
        make(VoiceConfig(instructions: "agent", toolTimeoutOutput: #"{"error":"No answer yet"}"#))
        toolCall("c1")
        fire(30)
        XCTAssertEqual(outputs.map(\.output), [#"{"error":"No answer yet"}"#])
    }

    // MARK: oversized output

    func testAnOutputOverTheLimitIsReplacedByADiscardNotice() throws {
        make(VoiceConfig(instructions: "agent", maxToolOutputChars: 10))
        toolCall("c1", name: "site_report")
        controller.sendToolResult(callId: "c1", output: String(repeating: "x", count: 11))
        let output = try XCTUnwrap(outputs.first?.output)
        let notice = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(notice["toolName"] as? String, "site_report")
        XCTAssertEqual(notice["originalSizeBytes"] as? Int, 11)
        XCTAssertEqual(notice["error"] as? String, "Tool result exceeded the realtime channel size limit and was discarded.")
        XCTAssertEqual(notices, [.toolOutputDiscarded(name: "site_report", callId: "c1", chars: 11, limit: 10)])
    }

    func testAnOutputAtTheLimitGoesAsIs() {
        make(VoiceConfig(instructions: "agent", maxToolOutputChars: 10))
        toolCall("c1")
        controller.sendToolResult(callId: "c1", output: String(repeating: "x", count: 10))
        XCTAssertEqual(outputs.map(\.output), [String(repeating: "x", count: 10)])
        XCTAssertEqual(notices, [])
    }

    // MARK: config echo check

    private func sendConfig() { controller.sendSessionConfigForTesting() }

    func testAConfirmedConfigRaisesNothing() {
        make()
        sendConfig()
        event("session.updated", ["session": ["instructions": "agent", "tools": [["name": "lookup"]]]])
        fire(10); fire(45)
        XCTAssertEqual(notices, [])
    }

    func testAMissingEchoWarnsThenErrs() {
        make()
        sendConfig()
        fire(10)
        XCTAssertEqual(notices, [.configEchoLate(field: "instructions"), .configEchoLate(field: "tools")])
        fire(45)
        XCTAssertEqual(Array(notices.dropFirst(2)), [
            .configNotConfirmed(field: "instructions", echoes: 0, updatesSent: 1),
            .configNotConfirmed(field: "tools", echoes: 0, updatesSent: 1),
        ])
    }

    func testALateEchoIsReportedAndClearsTheError() {
        make()
        sendConfig()
        event("session.updated", ["session": ["instructions": "agent"]])   // tools missing for now
        fire(10)
        XCTAssertEqual(notices, [.configEchoLate(field: "tools")])
        event("session.updated", ["session": ["tools": [["name": "lookup"]]]])
        fire(45)
        XCTAssertEqual(notices, [.configEchoLate(field: "tools"), .configEchoArrivedLate(field: "tools")])
    }

    func testNoToolsMeansNoToolsCheck() {
        make(VoiceConfig(instructions: "agent"))
        sendConfig()
        event("session.updated", ["session": ["instructions": "agent"]])
        fire(10); fire(45)
        XCTAssertEqual(notices, [])
    }

    // MARK: transcription prompt

    private func transcription(_ e: [String: Any]) -> [String: Any]? {
        ((((e["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"]) as? [String: Any]
    }

    func testTheConfigCarriesTheTranscriptionPrompt() {
        make(VoiceConfig(instructions: "agent", transcriptionPrompt: "North Gate, Dock 4"))
        sendConfig()
        XCTAssertEqual(transcription(sent[0])?["prompt"] as? String, "North Gate, Dock 4")
    }

    func testNoPromptMeansNoPromptField() {
        make()
        sendConfig()
        XCTAssertNotNil(transcription(sent[0]))
        XCTAssertNil(transcription(sent[0])?["prompt"])
    }

    func testUpdatingTheVocabularyResendsTheWholeAudioInput() {
        make(VoiceConfig(instructions: "agent", transcriptionModel: "gpt-live-transcribe"))
        controller.updateTranscription(prompt: "Dock 4", keywords: ["Dock 4", "Kaleb"])
        XCTAssertEqual(sent.count, 1)
        let input = ((sent[0]["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any]
        XCTAssertNotNil(input?["turn_detection"], "a partial audio.input would drop turn detection")
        XCTAssertEqual(transcription(sent[0])?["prompt"] as? String, "Dock 4")
        XCTAssertEqual(transcription(sent[0])?["keywords"] as? [String], ["Dock 4", "Kaleb"])
        XCTAssertNil((sent[0]["session"] as? [String: Any])?["instructions"])
    }

    func testKeywordsGoOnlyToAModelThatTakesThem() {
        make(VoiceConfig(instructions: "agent", transcriptionModel: "gpt-4o-mini-transcribe", transcriptionKeywords: ["Kaleb"]))
        sendConfig()
        XCTAssertNil(transcription(sent[0])?["keywords"])
        XCTAssertTrue(VoiceConfig.transcriptionModelTakesKeywords("gpt-live-transcribe"))
        XCTAssertTrue(VoiceConfig.transcriptionModelTakesKeywords("gpt-transcribe"))
        XCTAssertFalse(VoiceConfig.transcriptionModelTakesKeywords("whisper-1"))
    }

    func testNoLanguageMeansNoLanguageField() {
        make(VoiceConfig(instructions: "agent", transcriptionLanguage: nil))
        sendConfig()
        XCTAssertNil(transcription(sent[0])?["language"])
    }

    func testTheMintsTranscriptionModelReplacesTheConfigs() {
        make(VoiceConfig(instructions: "agent", transcriptionModel: "whisper-1", transcriptionKeywords: ["Kaleb"]))
        controller.setMintedTranscriptionModelForTesting("gpt-live-transcribe")
        sendConfig()
        XCTAssertEqual(transcription(sent[0])?["model"] as? String, "gpt-live-transcribe")
        XCTAssertEqual(transcription(sent[0])?["keywords"] as? [String], ["Kaleb"])
    }
}

private final class Recorder: RealtimeVoiceDelegate {
    let onNotice: (RealtimeVoiceNotice) -> Void
    init(_ onNotice: @escaping (RealtimeVoiceNotice) -> Void) { self.onNotice = onNotice }
    func realtimeVoice(_ controller: VoiceController, didNotice notice: RealtimeVoiceNotice) { onNotice(notice) }
    func realtimeVoice(_ controller: VoiceController, didReceiveTranscript text: String, isResponse: Bool) {}
    func realtimeVoiceDidStartSpeaking(_ controller: VoiceController) {}
    func realtimeVoiceDidStopSpeaking(_ controller: VoiceController) {}
    func realtimeVoiceDidConnect(_ controller: VoiceController) {}
    func realtimeVoice(_ controller: VoiceController, didFailWithError error: Error) {}
    func realtimeVoiceDidDisconnect(_ controller: VoiceController) {}
    func realtimeVoice(_ controller: VoiceController, didReceiveToolCall name: String, callId: String, arguments: [String: Any]) {}
}

private final class Tokens: EphemeralTokenProvider {
    func ephemeralToken() async throws -> String { "ek_test" }
}
