// PersonTurnAndReconnectTests: the two rules the scenarios can't reach on their own.
// Same tests as Kotlin `PersonTurnAndReconnectTest`.

import Foundation
import Testing
@testable import RealtimeVoiceKit

struct PersonTurnAndReconnectTests {

    private func ready() -> ResponseGate {
        var gate = ResponseGate()
        gate.ready = true
        return gate
    }

    @Test func anAnnouncementWaitsWhileThePersonTalks() {
        var gate = ready()
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        #expect(gate.submit(.instructions("ALERT")) == nil)
        _ = gate.handle(serverEvent: "response.created", payload: ["response": ["id": "r1"]])
        #expect(gate.handle(serverEvent: "response.done", payload: [:]) == .instructions("ALERT"))
    }

    @Test func theQueueGoesIfThePersonsReplyNeverStarts() {
        var gate = ready()
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        #expect(gate.submit(.instructions("ALERT")) == nil)
        let stamp = gate.speechStopped()
        #expect(gate.personTurnOver(stamp: stamp) == .instructions("ALERT"))
    }

    @Test func aGraceTimerFromAnEarlierStopDoesNothing() {
        var gate = ready()
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        #expect(gate.submit(.instructions("ALERT")) == nil)
        let first = gate.speechStopped()
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        let second = gate.speechStopped()
        #expect(gate.personTurnOver(stamp: first) == nil)
        #expect(gate.personTurnOver(stamp: second) == .instructions("ALERT"))
    }

    @Test func aReconnectKeepsAnnouncementsAndDropsTheRest() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: ["response": ["id": "r1"]])
        gate.toolCall("c1")
        _ = gate.submit(.speech("turn"))
        _ = gate.submit(.instructions("ALERT"))
        _ = gate.submit(.read("REPORT", prefix: nil))
        gate.reset(keepAnnouncements: true)
        #expect(gate.queue == [.read("REPORT", prefix: nil), .instructions("ALERT")])
        #expect(gate.pendingCalls.isEmpty)
        #expect(!gate.isActive)
        gate.ready = true
        #expect(gate.next() == .read("REPORT", prefix: nil))
    }

    @Test func aShutdownDropsEverything() {
        var gate = ready()
        _ = gate.handle(serverEvent: "response.created", payload: ["response": ["id": "r1"]])
        _ = gate.submit(.instructions("ALERT"))
        gate.reset()
        #expect(gate.queue.isEmpty)
    }
}
