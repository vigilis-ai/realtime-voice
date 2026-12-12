// ResponseGateTests — one response at a time, including the ones the server starts.
//
// The bug: with server VAD, the user's own speech makes the server start a response
// (`response.created`) the kit never asked for. The kit didn't count it as active, so an
// announcement (`instruct`) sent mid-answer hit `conversation_already_has_active_response`
// and was lost. Swift Testing and Foundation only, so it runs with `swift test` on a Mac
// without Xcode (the WebRTC binary has no usable macOS headers).

import Foundation
import Testing
@testable import RealtimeVoiceKit

struct ResponseGateTests {

    private func ready() -> ResponseGate {
        var gate = ResponseGate()
        gate.ready = true
        return gate
    }

    @Test func aServerStartedResponseHoldsAnAnnouncementUntilItIsDone() {
        var gate = ready()
        #expect(gate.handle(serverEvent: "response.created", payload: [:]) == nil)
        #expect(gate.isActive)

        // The assistant is answering the user: the announcement waits.
        #expect(gate.submit(.instructions("alert")) == nil)
        #expect(gate.queue == [.instructions("alert")])

        // Answer finished: the announcement goes now, and the gate is held for it.
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .instructions("alert"))
        #expect(gate.isActive)
        #expect(gate.queue.isEmpty)
    }

    @Test func anAnnouncementRefusedForAnActiveResponseIsQueuedAgainNotDropped() {
        var gate = ready()
        // Sent while the gate looked idle (the response.created hadn't arrived yet).
        #expect(gate.submit(.instructions("alert")) == .instructions("alert"))
        let refused: [String: Any] = ["error": [
            "type": "invalid_request_error",
            "code": "conversation_already_has_active_response",
            "message": "Conversation already has an active response in progress: resp_1",
        ]]
        #expect(gate.handle(serverEvent: "error", payload: refused) == nil)
        #expect(gate.isActive, "the server's response is still running")
        #expect(gate.queue == [.instructions("alert")])

        // The server's response ends: the announcement is sent once more, once.
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .instructions("alert"))
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == nil)
    }

    @Test func anUnrelatedErrorDoesNotResendAnything() {
        var gate = ready()
        _ = gate.submit(.speech("hello"))
        let other: [String: Any] = ["error": ["code": "invalid_value", "message": "bad"]]
        #expect(gate.handle(serverEvent: "error", payload: other) == nil)
        #expect(gate.queue.isEmpty)
    }

    @Test func queuedItemsGoInOrderOnePerResponse() {
        var gate = ready()
        #expect(gate.submit(.speech("one")) == .speech("one"))
        #expect(gate.submit(.instructions("two")) == nil)
        #expect(gate.submit(.speech("three")) == nil)
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .instructions("two"))
        #expect(gate.handle(serverEvent: "response.cancelled", payload: [:]) == .speech("three"))
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == nil)
        #expect(!gate.isActive)
    }

    @Test func aVerbatimReadGoesFirstAndANewerOneReplacesIt() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: [:])
        #expect(gate.submit(.speech("queued")) == nil)
        #expect(gate.submit(.read("old report", prefix: nil)) == nil)
        #expect(gate.submit(.read("new report", prefix: "Read:")) == nil)
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .read("new report", prefix: "Read:"))
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .speech("queued"))
    }

    @Test func nothingIsSentBeforeTheChannelIsReady() {
        var gate = ResponseGate()
        #expect(gate.submit(.speech("early")) == nil)
        gate.ready = true
        #expect(gate.next() == .speech("early"))
        #expect(gate.isActive)
    }

    @Test func aRefusedTaggedAnnouncementKeepsItsTagWhenResent() {
        var gate = ready()
        let tagged = ResponseGate.Item.instructions("alert", metadata: ["alertId": "m2"])
        _ = gate.submit(tagged)
        _ = gate.handle(serverEvent: "error", payload: ["error": ["code": ResponseGate.activeResponseErrorCode]])
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == tagged)
    }

    @Test func resetForgetsEverything() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: [:])
        _ = gate.submit(.speech("x"))
        gate.reset()
        #expect(!gate.isActive)
        #expect(!gate.ready)
        #expect(gate.queue.isEmpty)
    }
    // Withdrawal: once the app has shown an announcement's banner instead (it never played in
    // time), the announcement must not be spoken late. Banner then stale speech is the duplicate
    // A3 exists to prevent.

    private let tag = ["alertId": "m2"]
    private func created(_ id: String, _ metadata: [String: String]? = nil) -> [String: Any] {
        var response: [String: Any] = ["id": id]
        if let metadata { response["metadata"] = metadata }
        return ["response": response]
    }

    @Test func aWithdrawnAnnouncementStillWaitingIsNeverSent() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: created("resp_answer"))
        _ = gate.submit(.instructions("alert", metadata: tag))
        _ = gate.submit(.instructions("other", metadata: ["alertId": "m9"]))
        #expect(gate.withdraw(tag: tag) == nil, "nothing is running for it: nothing to cancel")
        #expect(gate.handle(serverEvent: "response.done", payload: created("resp_answer")) == .instructions("other", metadata: ["alertId": "m9"]))
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == nil)
    }

    @Test func aWithdrawnAnnouncementWhoseResponseIsRunningIsCancelled() {
        var gate = ready()
        _ = gate.submit(.instructions("alert", metadata: tag))
        _ = gate.handle(serverEvent: "response.created", payload: created("resp_a", tag))
        #expect(gate.withdraw(tag: tag) == "resp_a")
        #expect(gate.takeCancellation() == nil)
    }

    @Test func aWithdrawnAnnouncementSentButNotYetCreatedIsCancelledWhenCreated() {
        var gate = ready()
        _ = gate.submit(.instructions("alert", metadata: tag))
        #expect(gate.withdraw(tag: tag) == nil)
        _ = gate.handle(serverEvent: "response.created", payload: created("resp_answer"))
        #expect(gate.takeCancellation() == nil, "a response without the tag is left alone")
        _ = gate.handle(serverEvent: "response.done", payload: created("resp_answer"))
        _ = gate.handle(serverEvent: "response.created", payload: created("resp_a", tag))
        #expect(gate.takeCancellation() == "resp_a")
        #expect(gate.takeCancellation() == nil)
    }

    @Test func aWithdrawnAnnouncementThatIsThenRefusedIsNotSentAgain() {
        var gate = ready()
        _ = gate.submit(.instructions("alert", metadata: tag))
        _ = gate.withdraw(tag: tag)
        _ = gate.handle(serverEvent: "error", payload: ["error": ["code": ResponseGate.activeResponseErrorCode]])
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == nil)
        #expect(gate.queue.isEmpty)
    }

    // Disconnect: the answer and anything owed are forgotten; a late result from the old
    // connection sends nothing on the new one.
    @Test func aResetForgetsCallsStillOutAndTheirLateResultsAreStale() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: [:])
        gate.toolCall("call_1")
        _ = gate.submit(.instructions("alert", metadata: tag))
        _ = gate.handle(serverEvent: "response.done", payload: [:])
        #expect(gate.answerInProgress)
        gate.reset()
        gate.ready = true
        #expect(!gate.answerInProgress)
        #expect(gate.toolResult("call_1") == .stale)
        #expect(gate.next() == nil, "nothing queued survives the reset")
    }

    @Test func aCallAbandonedByCancelAddsItsOutputOnceWithoutAnAnswer() {
        var gate = ready()
        gate.toolCall("call_1")
        gate.cancelled()
        #expect(gate.toolResult("call_1") == .send(continueNow: false))
        #expect(gate.toolResult("call_1") == .stale)
        #expect(!gate.isActive)
    }
}
