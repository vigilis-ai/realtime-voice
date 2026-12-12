import XCTest
@testable import RealtimeVoiceKit

final class RealtimeVoiceKitTests: XCTestCase {

    func testVoiceConfigDefaults() {
        let config = VoiceConfig(instructions: "hello")
        XCTAssertEqual(config.instructions, "hello")
        XCTAssertNil(config.tools)
        XCTAssertFalse(config.readOnlyMode)
        XCTAssertEqual(config.vadThreshold, 0.75, accuracy: 0.0001)
        XCTAssertEqual(config.transcriptionModel, "whisper-1")
    }

    // MARK: - Negotiated data channel message limit
    //
    // The whole prompt travels as one session.update, so a consumer sizes its
    // instructions to this number. Wrong high, the message is refused; wrong low,
    // the instructions are clamped for nothing.

    func testMaxMessageSizeIsTheSmallerSide() {
        let local = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=max-message-size:262144\r\n"
        let remote = "v=0\r\na=sctp-port:5000\r\na=max-message-size:1073741823\r\n"
        XCTAssertEqual(VoiceController.negotiatedMaxMessageSize(localSDP: local, remoteSDP: remote), 262_144)
    }

    func testMaxMessageSizeDefaultsTo64KWhenASideOmitsIt() {
        let local = "v=0\r\na=max-message-size:262144\r\n"
        let remote = "v=0\r\na=sctp-port:5000\r\n"
        XCTAssertEqual(VoiceController.negotiatedMaxMessageSize(localSDP: local, remoteSDP: remote), 65_536)
    }

    func testMaxMessageSizeZeroMeansUnlimited() {
        let unlimited = "v=0\r\na=max-message-size:0\r\n"
        XCTAssertNil(VoiceController.negotiatedMaxMessageSize(localSDP: unlimited, remoteSDP: unlimited))
        XCTAssertEqual(
            VoiceController.negotiatedMaxMessageSize(localSDP: unlimited, remoteSDP: "a=max-message-size:100000"),
            100_000
        )
    }

    // MARK: - Offline tool-call → sendToolResult loop
    //
    // Exercises the kit's core seam with no network, no WebRTC peer connection, and
    // no real OpenAI session. We inject a `response.function_call_arguments.done`
    // event as if it arrived on the data channel, assert the delegate surfaces it,
    // then call `sendToolResult` and assert the kit emits the correct outgoing
    // `function_call_output` + `response.create` pair. Relies on the DEBUG-only test
    // seams on VoiceController.

    func testToolCallSurfacesToDelegateAndSendToolResultEmitsOutput() {
        let tokenProvider = MockTokenProvider()
        let controller = VoiceController(
            config: VoiceConfig(instructions: "you are a test agent"),
            tokenProvider: tokenProvider
        )

        let delegate = RecordingDelegate()
        controller.delegate = delegate

        // Capture outgoing events instead of pushing them to a data channel.
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }

        // The session is "ready" once config has been sent over a live channel; for
        // the offline test we force that gate.
        controller.markConnectionReadyForTesting()

        // Delegate callbacks fire on the main queue, so we wait for one.
        let toolCallReceived = expectation(description: "didReceiveToolCall")
        delegate.onToolCall = { _, _, _ in toolCallReceived.fulfill() }

        // Inject a tool call exactly as OpenAI delivers it (arguments is a JSON string).
        controller.injectIncomingEventForTesting([
            "type": "response.function_call_arguments.done",
            "call_id": "call_abc123",
            "name": "log_incident",
            "arguments": "{\"severity\":\"high\",\"note\":\"fence breach\"}"
        ])

        wait(for: [toolCallReceived], timeout: 1.0)

        XCTAssertEqual(delegate.lastToolName, "log_incident")
        XCTAssertEqual(delegate.lastCallId, "call_abc123")
        XCTAssertEqual(delegate.lastArguments?["severity"] as? String, "high")
        XCTAssertEqual(delegate.lastArguments?["note"] as? String, "fence breach")

        // Reply to the tool call — the consumer's job in the real flow.
        controller.sendToolResult(callId: "call_abc123", output: "{\"ok\":true}")

        // Expect two outgoing events: the function_call_output item, then response.create.
        XCTAssertEqual(sentEvents.count, 2)

        let item = sentEvents.first
        XCTAssertEqual(item?["type"] as? String, "conversation.item.create")
        let itemPayload = item?["item"] as? [String: Any]
        XCTAssertEqual(itemPayload?["type"] as? String, "function_call_output")
        XCTAssertEqual(itemPayload?["call_id"] as? String, "call_abc123")
        XCTAssertEqual(itemPayload?["output"] as? String, "{\"ok\":true}")

        XCTAssertEqual(sentEvents.last?["type"] as? String, "response.create")
    }

    func testSpeakUsesConfiguredDirectivePrefix() {
        let controller = VoiceController(
            config: VoiceConfig(
                instructions: "agent",
                systemSpeakDirectivePrefix: "PREFIX>> "
            ),
            tokenProvider: MockTokenProvider()
        )

        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.speak("turn left ahead")

        // First event is the conversation item carrying the prefixed directive.
        let item = sentEvents.first?["item"] as? [String: Any]
        let content = item?["content"] as? [[String: Any]]
        XCTAssertEqual(content?.first?["text"] as? String, "PREFIX>> turn left ahead")
        XCTAssertEqual(sentEvents.last?["type"] as? String, "response.create")
    }

    func testInstructSendsResponseInstructionsWithoutAConversationItem() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.instruct("Tell the user about the alert.")

        XCTAssertEqual(sentEvents.count, 1)
        XCTAssertEqual(sentEvents[0]["type"] as? String, "response.create")
        let response = sentEvents[0]["response"] as? [String: Any]
        XCTAssertEqual(response?["instructions"] as? String, "Tell the user about the alert.")
        XCTAssertNil(response?["metadata"])
    }

    /// The app tags an announcement so it can tell, from the echoed events, whether it played.
    func testInstructCarriesMetadataOnTheResponse() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.instruct("Tell the user.", metadata: ["alertId": "m2"])

        let response = sentEvents.first?["response"] as? [String: Any]
        XCTAssertEqual((response?["metadata"] as? [String: String])?["alertId"], "m2")
    }

    func testInstructWaitsForTheActiveResponseAndKeepsOrderWithSpeak() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.speak("first")              // goes now; a response is active
        controller.instruct("second")          // queued
        controller.speak("third")              // queued behind it
        XCTAssertEqual(sentEvents.count, 2)    // item + response.create for "first"

        controller.injectIncomingEventForTesting(["type": "response.done"])
        XCTAssertEqual(sentEvents.count, 3)
        XCTAssertEqual((sentEvents[2]["response"] as? [String: Any])?["instructions"] as? String, "second")

        controller.injectIncomingEventForTesting(["type": "response.done"])
        let item = sentEvents[3]["item"] as? [String: Any]
        let content = item?["content"] as? [[String: Any]]
        XCTAssertTrue((content?.first?["text"] as? String)?.hasSuffix("third") ?? false)
    }

    /// The user spoke, so the server started an answer on its own: an announcement waits for
    /// it instead of colliding (`conversation_already_has_active_response`) and being lost.
    func testInstructWaitsForAResponseTheServerStarted() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.injectIncomingEventForTesting(["type": "response.created"])
        controller.instruct("alert")
        XCTAssertTrue(sentEvents.isEmpty)

        controller.injectIncomingEventForTesting(["type": "response.done"])
        XCTAssertEqual((sentEvents.first?["response"] as? [String: Any])?["instructions"] as? String, "alert")
    }

    /// Sent just before the server's response.created arrived and refused: sent again after it.
    func testARefusedAnnouncementIsSentAgainWhenTheResponseEnds() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }
        controller.markConnectionReadyForTesting()

        controller.instruct("alert")
        controller.injectIncomingEventForTesting(["type": "error", "error": [
            "code": "conversation_already_has_active_response", "message": "Conversation already has an active response"]])
        XCTAssertEqual(sentEvents.count, 1)
        controller.injectIncomingEventForTesting(["type": "response.done"])
        XCTAssertEqual(sentEvents.count, 2)
        XCTAssertEqual((sentEvents[1]["response"] as? [String: Any])?["instructions"] as? String, "alert")
    }

    // MARK: Observation hooks

    func testObserverSeesEveryServerEventAfterTheSpecificCallback() {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: MockTokenProvider())
        let delegate = RecordingDelegate()
        controller.delegate = delegate
        var order: [String] = []
        delegate.onStartSpeaking = { order.append("didStartSpeaking") }
        delegate.onServerEvent = { order.append("event:\($0.type)") }

        let done = expectation(description: "events delivered on main")
        controller.injectIncomingEventForTesting(["type": "input_audio_buffer.speech_stopped", "audio_end_ms": 1200])
        controller.injectIncomingEventForTesting(["type": "output_audio_buffer.started"])
        controller.injectIncomingEventForTesting(["type": "some.future_event"])
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 1)

        XCTAssertEqual(order, [
            "event:input_audio_buffer.speech_stopped",
            "didStartSpeaking",
            "event:output_audio_buffer.started",
            "event:some.future_event",
        ])
        XCTAssertEqual(delegate.serverEvents.first?.payload["audio_end_ms"] as? Int, 1200)
    }

    func testStatsReportPicksTheAudioEntriesAndTheSucceededPair() {
        let entries: [(type: String, values: [String: NSObject])] = [
            (type: "inbound-rtp", values: ["kind": "video" as NSString, "packetsLost": NSNumber(value: 99)]),
            (type: "inbound-rtp", values: ["kind": "audio" as NSString, "packetsLost": NSNumber(value: 3),
                                           "jitter": NSNumber(value: 0.012)]),
            (type: "outbound-rtp", values: ["kind": "audio" as NSString, "packetsSent": NSNumber(value: 500)]),
            (type: "media-source", values: ["kind": "audio" as NSString, "audioLevel": NSNumber(value: 0.2)]),
            (type: "candidate-pair", values: ["nominated": NSNumber(value: false), "state": "succeeded" as NSString,
                                              "currentRoundTripTime": NSNumber(value: 9.0)]),
            (type: "candidate-pair", values: ["nominated": NSNumber(value: true), "state": "succeeded" as NSString,
                                              "currentRoundTripTime": NSNumber(value: 0.08)]),
        ]
        let report = VoiceController.statsReport(from: entries)
        XCTAssertEqual(report.inboundAudio["packetsLost"], 3)
        XCTAssertEqual(report.inboundAudio["jitter"], 0.012)
        XCTAssertNil(report.inboundAudio["kind"])
        XCTAssertEqual(report.outboundAudio["packetsSent"], 500)
        XCTAssertEqual(report.micSource["audioLevel"], 0.2)
        XCTAssertEqual(report.candidatePair["currentRoundTripTime"], 0.08)
        XCTAssertNil(report.candidatePair["nominated"], "booleans are not stats values")
    }

    func testSendToolResultDroppedWhenNotReady() {
        let controller = VoiceController(
            config: VoiceConfig(instructions: "agent"),
            tokenProvider: MockTokenProvider()
        )

        var sentEvents: [[String: Any]] = []
        controller.outgoingEventSinkForTesting = { sentEvents.append($0) }

        // Not ready (markConnectionReadyForTesting not called) → result is dropped.
        controller.sendToolResult(callId: "call_x", output: "{}")
        XCTAssertTrue(sentEvents.isEmpty)
    }
}

// MARK: - Test doubles

private final class MockTokenProvider: EphemeralTokenProvider {
    var token: String = "ek_test_token"
    func ephemeralToken() async throws -> String { token }
}

private final class RecordingDelegate: RealtimeVoiceDelegate {
    var lastToolName: String?
    var lastCallId: String?
    var lastArguments: [String: Any]?
    var onToolCall: ((String, String, [String: Any]) -> Void)?

    func realtimeVoice(_ controller: VoiceController, didReceiveToolCall name: String, callId: String, arguments: [String: Any]) {
        lastToolName = name
        lastCallId = callId
        lastArguments = arguments
        onToolCall?(name, callId, arguments)
    }

    func realtimeVoice(_ controller: VoiceController, didReceiveTranscript text: String, isResponse: Bool) {}
    var onStartSpeaking: (() -> Void)?
    var serverEvents: [RealtimeServerEvent] = []
    var onServerEvent: ((RealtimeServerEvent) -> Void)?

    func realtimeVoiceDidStartSpeaking(_ controller: VoiceController) { onStartSpeaking?() }
    func realtimeVoiceDidStopSpeaking(_ controller: VoiceController) {}
    func realtimeVoiceDidConnect(_ controller: VoiceController) {}
    func realtimeVoice(_ controller: VoiceController, didFailWithError error: Error) {}
    func realtimeVoiceDidDisconnect(_ controller: VoiceController) {}
    func realtimeVoice(_ controller: VoiceController, didReceiveServerEvent event: RealtimeServerEvent) {
        serverEvents.append(event)
        onServerEvent?(event)
    }
}
