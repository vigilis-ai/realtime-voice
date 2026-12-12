// AnswerBeforeAnnouncementTests — a queued announcement waits for the assistant's whole answer, and tool
// results take part in the one-response-at-a-time scheduling.
//
// Seen on a device: an alert queued while the assistant was answering went out on the
// `response.done` of the response that only *asked* for a tool. The conversation then ended in a function call with no output; the alert's
// response produced no audio and the app fell back to a banner. A response that ends with function
// calls is not the end of the answer: the answer goes on once their outputs are in.
//
// Second defect: `sendToolResult` sent `response.create` for every result, outside the gate. Two
// parallel results → two creates; the second was refused (`conversation_already_has_active_response`)
// and, as it wasn't the gate's item, never resent. One continuation per batch, through the gate.
//
// Driven through VoiceController's DEBUG seams (no WebRTC), so they exercise the real wiring.

import XCTest
@testable import RealtimeVoiceKit

final class AnswerBeforeAnnouncementTests: XCTestCase {

    private var controller: VoiceController!
    private var sent: [[String: Any]] = []

    override func setUp() {
        super.setUp()
        sent = []
        controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: Tokens())
        controller.outgoingEventSinkForTesting = { [unowned self] in self.sent.append($0) }
        controller.markConnectionReadyForTesting()
    }

    // MARK: helpers

    private func event(_ type: String, _ extra: [String: Any] = [:]) {
        var json = extra
        json["type"] = type
        controller.injectIncomingEventForTesting(json)
    }

    private func toolCall(_ callId: String, name: String = "lookup") {
        event("response.function_call_arguments.done", ["call_id": callId, "name": name, "arguments": "{}"])
    }

    private func responseDone(_ id: String, calls: [String] = [], metadata: [String: String]? = nil) {
        var response: [String: Any] = [
            "id": id, "status": "completed",
            "output": calls.map { ["type": "function_call", "call_id": $0] },
        ]
        if let metadata { response["metadata"] = metadata }
        event("response.done", ["response": response])
    }

    private func responseCreated(_ id: String, metadata: [String: String]? = nil) {
        var response: [String: Any] = ["id": id]
        if let metadata { response["metadata"] = metadata }
        event("response.created", ["response": response])
    }

    /// Outgoing events, summarised: "output:<call>", "create", "create:<instructions>".
    private var wire: [String] {
        sent.map { e in
            let type = e["type"] as? String ?? "?"
            if type == "conversation.item.create", let item = e["item"] as? [String: Any],
               item["type"] as? String == "function_call_output" {
                return "output:\(item["call_id"] as? String ?? "?")"
            }
            if type == "response.create" {
                if let r = e["response"] as? [String: Any], let i = r["instructions"] as? String { return "create:\(i)" }
                return "create"
            }
            return type
        }
    }

    private let alertTag = ["alertId": "a1"]

    // MARK: the answer comes first

    func testAQueuedAnnouncementWaitsForTheToolResultsAnswerNotTheToolCall() {
        responseCreated("resp_1")                       // the user asked; the assistant is answering
        controller.instruct("ALERT", metadata: alertTag) // alert arrives: waits
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        XCTAssertEqual(wire, [], "the answer isn't finished: the assistant asked for a tool")

        controller.sendToolResult(callId: "call_1", output: "{}")
        XCTAssertEqual(wire, ["output:call_1", "create"])

        responseCreated("resp_2")
        responseDone("resp_2")
        XCTAssertEqual(wire, ["output:call_1", "create", "create:ALERT"], "the alert follows the answer")
    }

    func testAMultiStepAnswerKeepsTheAnnouncementWaitingUntilTheLastStep() {
        responseCreated("resp_1")
        controller.instruct("ALERT", metadata: alertTag)
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        controller.sendToolResult(callId: "call_1", output: "{}")
        responseCreated("resp_2")
        toolCall("call_2")                              // second step
        responseDone("resp_2", calls: ["call_2"])
        XCTAssertEqual(wire, ["output:call_1", "create"])

        controller.sendToolResult(callId: "call_2", output: "{}")
        responseCreated("resp_3")
        responseDone("resp_3")
        XCTAssertEqual(wire, ["output:call_1", "create", "output:call_2", "create", "create:ALERT"])
    }

    func testAToolThatAnswersBeforeItsResponseEndsStillContinuesOnce() {
        responseCreated("resp_1")
        toolCall("call_1")
        controller.sendToolResult(callId: "call_1", output: "{}")   // fast local tool
        XCTAssertEqual(wire, ["output:call_1"], "its response is still running: no competing create")
        controller.instruct("ALERT", metadata: alertTag)
        responseDone("resp_1", calls: ["call_1"])
        XCTAssertEqual(wire, ["output:call_1", "create"], "the answer goes on before the alert")
        responseCreated("resp_2")
        responseDone("resp_2")
        XCTAssertEqual(wire.last, "create:ALERT")
    }

    // MARK: parallel results

    func testParallelResultsContinueTheAnswerOnceAfterTheLastOne() {
        responseCreated("resp_1")
        toolCall("call_a")
        toolCall("call_b")
        responseDone("resp_1", calls: ["call_a", "call_b"])
        controller.sendToolResult(callId: "call_a", output: "{}")
        XCTAssertEqual(wire, ["output:call_a"], "call_b is still out")
        controller.sendToolResult(callId: "call_b", output: "{}")
        XCTAssertEqual(wire, ["output:call_a", "output:call_b", "create"])
        XCTAssertEqual(wire.filter { $0 == "create" }.count, 1)
    }

    func testResultsArrivingWhileAnotherResponseRunsContinueWhenItEnds() {
        responseCreated("resp_1")
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        responseCreated("resp_vad")                     // the server started one (the user spoke)
        controller.sendToolResult(callId: "call_1", output: "{}")
        XCTAssertEqual(wire, ["output:call_1"], "no create while resp_vad runs (it would be refused)")
        responseDone("resp_vad")
        XCTAssertEqual(wire, ["output:call_1", "create"])
    }

    func testARefusedContinuationIsSentAgainOnceWhenTheResponseEnds() {
        responseCreated("resp_1")
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        controller.instruct("ALERT", metadata: alertTag)
        controller.sendToolResult(callId: "call_1", output: "{}")
        event("error", ["error": ["code": ResponseGate.activeResponseErrorCode,
                                  "message": "Conversation already has an active response in progress: resp_x"]])
        XCTAssertEqual(wire, ["output:call_1", "create"])
        responseDone("resp_x")
        XCTAssertEqual(wire, ["output:call_1", "create", "create"], "the answer, not the alert, goes first")
        responseCreated("resp_2")
        responseDone("resp_2")
        XCTAssertEqual(wire, ["output:call_1", "create", "create", "create:ALERT"])
    }

    // MARK: stale and duplicate events

    func testAResultForACallThatWasNeverMadeSendsNothing() {
        controller.sendToolResult(callId: "call_unknown", output: "{}")
        XCTAssertEqual(wire, [])
    }

    func testADuplicateResultIsNotSentTwice() {
        responseCreated("resp_1")
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        controller.sendToolResult(callId: "call_1", output: "{}")
        controller.sendToolResult(callId: "call_1", output: "{}")
        XCTAssertEqual(wire, ["output:call_1", "create"])
    }

    func testADuplicateResponseDoneDoesNotReleaseTheAnnouncementEarly() {
        responseCreated("resp_1")
        controller.instruct("ALERT", metadata: alertTag)
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        responseDone("resp_1", calls: ["call_1"])
        XCTAssertEqual(wire, [])
    }

    // MARK: fallback deadline, withdrawal, cancel, disconnect

    func testASlowLookupLeavesTheAnnouncementToTheAppsDeadlineAndItIsNeverSpokenLate() {
        responseCreated("resp_1")
        controller.instruct("ALERT", metadata: alertTag)
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        // The app's deadline passes with the lookup still out: it shows the banner and withdraws.
        controller.withdrawInstructions(metadata: alertTag)
        XCTAssertEqual(wire, [], "nothing running for it: nothing to cancel")
        // The lookup finally answers (or fails with an error output): the answer goes on, alone.
        controller.sendToolResult(callId: "call_1", output: "{\"error\":\"timeout\"}")
        responseCreated("resp_2")
        responseDone("resp_2")
        XCTAssertEqual(wire, ["output:call_1", "create"])
    }

    func testStoppingVALDropsTheContinuationButKeepsTheConversationValid() {
        responseCreated("resp_1")
        toolCall("call_1")
        responseDone("resp_1", calls: ["call_1"])
        responseCreated("resp_2")                       // something is playing; the user taps stop
        controller.stopSpeaking()
        sent.removeAll()
        controller.sendToolResult(callId: "call_1", output: "{}")
        XCTAssertEqual(wire, ["output:call_1"], "the output closes the call; no answer is started")
        controller.instruct("ALERT", metadata: alertTag)
        XCTAssertEqual(wire, ["output:call_1", "create:ALERT"], "nothing owed: the gate is free")
    }
}

private final class Tokens: EphemeralTokenProvider {
    func ephemeralToken() async throws -> String { "ek_test" }
}
