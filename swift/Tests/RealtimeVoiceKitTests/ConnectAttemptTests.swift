// ConnectAttemptTests: the newest connect() owns the connection (CONTRACT §6). One that a newer
// connect, a reconnect or a shutdown took over closes and reports nothing. Same tests as Kotlin
// `ConnectAttemptsTest`; web's are in `controller.test.ts`.
//
// Real peer connections, offline: the token mint and the SDP exchange are held open by the test.

import WebRTC
import XCTest
@testable import RealtimeVoiceKit

final class ConnectAttemptTests: XCTestCase {
    private struct Boom: Error {}

    /// Calls that wait until the test settles them, in order.
    private final class Held<T> {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<T, Error>] = []
        private var count: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }
        private func add(_ c: CheckedContinuation<T, Error>) { lock.lock(); waiting.append(c); lock.unlock() }
        private func take(_ i: Int) -> CheckedContinuation<T, Error> { lock.lock(); defer { lock.unlock() }; return waiting[i] }

        func wait() async throws -> T { try await withCheckedThrowingContinuation { add($0) } }
        func settle(_ i: Int, _ result: Result<T, Error>) { take(i).resume(with: result) }
        /// Waits until `n` calls have been made.
        func reached(_ n: Int) async throws {
            for _ in 0..<5_000 where count < n { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertEqual(count, n)
        }
    }

    private final class Tokens: EphemeralTokenProvider {
        let mints = Held<String>()
        func ephemeralToken() async throws -> String { try await mints.wait() }
        var realtimeCallsUrl: String? { "https://example.test/calls" }
    }

    private let tokens = Tokens()
    private let exchanges = Held<(Data, URLResponse)>()
    private lazy var controller: VoiceController = {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent", connectTimeoutMs: 0), tokenProvider: tokens)
        controller.httpTransport = { [exchanges] _ in try await exchanges.wait() }
        return controller
    }()

    private func assertTakenOver(_ connect: Task<Void, Error>, line: UInt = #line) async {
        do {
            try await connect.value
            XCTFail("the connect should have thrown", line: line)
        } catch { XCTAssertTrue(error is CancellationError, "\(error)", line: line) }
    }

    /// The connection in use is `peer`, still open.
    private func assertInUse(_ peer: RTCPeerConnection?, line: UInt = #line) {
        XCTAssertNotNil(peer, line: line)
        XCTAssertTrue(controller.peerConnectionForTesting === peer, line: line)
        XCTAssertNotEqual(peer?.signalingState, .closed, line: line)
        XCTAssertNil(controller.connectFailure, line: line)
    }

    func testAnOlderConnectFailingAfterAReconnectLeavesTheNewConnectionAlone() async throws {
        let controller = self.controller
        let first = Task { try await controller.connect() }
        try await tokens.mints.reached(1)
        let second = Task { try await controller.reconnect() }
        try await tokens.mints.reached(2)
        tokens.mints.settle(1, .success("ek_test"))
        try await exchanges.reached(1)
        let peer = controller.peerConnectionForTesting
        tokens.mints.settle(0, .failure(Boom()))
        await assertTakenOver(first)
        assertInUse(peer)
        // The connect in charge reports for itself, at its own step, and cleans up.
        exchanges.settle(0, .failure(Boom()))
        do { try await second.value; XCTFail("the reconnect should have thrown") } catch {}
        XCTAssertEqual(controller.connectFailure?.step, .answer)
        XCTAssertNil(controller.peerConnectionForTesting)
        XCTAssertEqual(peer?.signalingState, .closed)
    }

    func testAnOlderConnectStillRunningAfterAShutdownLeavesTheNextConnectionAlone() async throws {
        let controller = self.controller
        let first = Task { try await controller.connect() }
        try await tokens.mints.reached(1)
        tokens.mints.settle(0, .success("ek_test"))
        try await exchanges.reached(1)
        let old = controller.peerConnectionForTesting
        controller.shutdown()
        XCTAssertEqual(old?.signalingState, .closed)
        let second = Task { try await controller.connect() }
        try await tokens.mints.reached(2)
        tokens.mints.settle(1, .success("ek_test"))
        try await exchanges.reached(2)
        let peer = controller.peerConnectionForTesting
        let answer = HTTPURLResponse(url: URL(string: "https://example.test/calls")!, statusCode: 201, httpVersion: nil, headerFields: nil)!
        exchanges.settle(0, .success((Data("v=0 answer".utf8), answer)))
        await assertTakenOver(first)
        assertInUse(peer)
        controller.shutdown()
        exchanges.settle(1, .failure(Boom()))
        await assertTakenOver(second)
    }

    func testAShutdownDuringTheMintOpensNothingAfterwards() async throws {
        let controller = self.controller
        let connecting = Task { try await controller.connect() }
        try await tokens.mints.reached(1)
        controller.shutdown()
        tokens.mints.settle(0, .success("ek_test"))
        await assertTakenOver(connecting)
        XCTAssertNil(controller.peerConnectionForTesting)
        XCTAssertNil(controller.connectFailure)
    }

    /// A connect that fails at the mint, which is far enough to replace what was there.
    private func replaceConnection(mint: Int) async throws {
        let controller = self.controller
        let connecting = Task { try await controller.connect() }
        try await tokens.mints.reached(mint + 1)
        tokens.mints.settle(mint, .failure(Boom()))
        _ = await connecting.result
    }

    func testConnectOnAnOpenSessionDropsItsConversationAndKeepsAnnouncements() async throws {
        var sent: [String] = []
        var timers: [() -> Void] = []
        controller.outgoingEventSinkForTesting = { sent.append($0["type"] as? String ?? "") }
        controller.afterDelay = { _, run in timers.append(run) }
        controller.markConnectionReadyForTesting()
        controller.injectIncomingEventForTesting(["type": "response.created", "response": ["id": "r1"]])
        controller.injectIncomingEventForTesting(["type": "response.function_call_arguments.done", "name": "lookup", "call_id": "c1", "arguments": "{}"])
        controller.instruct("ALERT")
        try await replaceConnection(mint: 0)
        controller.markConnectionReadyForTesting()
        controller.processPendingSpeech()
        timers.forEach { $0() }   // the old call's timeout
        XCTAssertEqual(sent, ["response.create"])
    }

    func testWhatAnUnreadySessionStartedDoesNotHoldTheNextOneAndWhatWaitedStays() async throws {
        var sent: [String] = []
        controller.outgoingEventSinkForTesting = { sent.append($0["type"] as? String ?? "") }
        controller.speak("hello")
        controller.injectIncomingEventForTesting(["type": "response.created", "response": ["id": "r1"]])
        controller.injectIncomingEventForTesting(["type": "response.function_call_arguments.done", "name": "lookup", "call_id": "c1", "arguments": "{}"])
        try await replaceConnection(mint: 0)
        controller.markConnectionReadyForTesting()
        controller.processPendingSpeech()
        XCTAssertEqual(sent, ["conversation.item.create", "response.create"])
    }

    private final class Errors: RealtimeVoiceDelegate {
        var count = 0
        func realtimeVoice(_ controller: VoiceController, didReceiveTranscript text: String, isResponse: Bool) {}
        func realtimeVoiceDidStartSpeaking(_ controller: VoiceController) {}
        func realtimeVoiceDidStopSpeaking(_ controller: VoiceController) {}
        func realtimeVoiceDidConnect(_ controller: VoiceController) {}
        func realtimeVoice(_ controller: VoiceController, didFailWithError error: Error) { count += 1 }
        func realtimeVoiceDidDisconnect(_ controller: VoiceController) {}
        func realtimeVoice(_ controller: VoiceController, didReceiveToolCall name: String, callId: String, arguments: [String: Any]) {}
    }

    func testAnErrorOfAClosedChannelIsNotReported() async throws {
        let controller = self.controller
        let errors = Errors()
        controller.delegate = errors
        let connecting = Task { try await controller.connect() }
        try await tokens.mints.reached(1)
        tokens.mints.settle(0, .success("ek_test"))
        try await exchanges.reached(1)
        let channel = try XCTUnwrap(controller.dataChannelForTesting)
        await MainActor.run { controller.report(Boom(), from: channel) }
        XCTAssertEqual(errors.count, 1)
        await MainActor.run {
            // Reported from another thread, so delivery waits for main, which shuts down first.
            let reported = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                controller.report(Boom(), from: channel)
                reported.signal()
            }
            XCTAssertEqual(reported.wait(timeout: .now() + 2), .success)
            controller.shutdown()
        }
        await MainActor.run {}
        XCTAssertEqual(errors.count, 1)
        exchanges.settle(0, .failure(Boom()))
        await assertTakenOver(connecting)
    }

    func testAnOldSessionsGraceTimerLeavesTheNewPersonsTurnAlone() {
        var gate = ResponseGate()
        gate.ready = true
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        let old = gate.speechStopped()
        gate.reset(keepAnnouncements: true)
        gate.ready = true
        _ = gate.handle(serverEvent: "input_audio_buffer.speech_started", payload: [:])
        XCTAssertNil(gate.submit(.instructions("ALERT")))
        XCTAssertNil(gate.personTurnOver(stamp: old))
    }

    func testATurnAskedForBeforeTheFirstConnectionSurvivesAFailedConnect() async throws {
        var sent: [String] = []
        controller.outgoingEventSinkForTesting = { sent.append($0["type"] as? String ?? "") }
        controller.speak("hello")
        try await replaceConnection(mint: 0)
        try await replaceConnection(mint: 1)
        controller.markConnectionReadyForTesting()
        controller.processPendingSpeech()
        XCTAssertEqual(sent, ["conversation.item.create", "response.create"])
    }

    func testConnectOnAnOpenConnectionClosesItFirst() async throws {
        let controller = self.controller
        let first = Task { try await controller.connect() }
        try await tokens.mints.reached(1)
        tokens.mints.settle(0, .success("ek_test"))
        try await exchanges.reached(1)
        let old = controller.peerConnectionForTesting
        let second = Task { try await controller.connect() }
        try await tokens.mints.reached(2)
        XCTAssertEqual(old?.signalingState, .closed)
        XCTAssertNil(controller.peerConnectionForTesting)
        tokens.mints.settle(1, .failure(Boom()))
        do { try await second.value; XCTFail("the connect should have thrown") } catch { XCTAssertTrue(error is Boom) }
        XCTAssertEqual(controller.connectFailure?.step, .session)
        exchanges.settle(0, .failure(Boom()))
        await assertTakenOver(first)
        XCTAssertEqual(controller.connectFailure?.step, .session)
    }
}
