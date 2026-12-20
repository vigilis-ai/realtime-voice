// PeerWatchTests: a connection that stays disconnected past `disconnectGraceMs` is lost, one that
// recovers is not, and a failed one is lost at once (CONTRACT §6). Plus what a failed connect says
// about its step. Same tests as Kotlin `PeerWatchTest` and web `controller.test.ts`.

import XCTest
@testable import RealtimeVoiceKit

final class PeerWatchTests: XCTestCase {
    private var timers: [(delay: TimeInterval, run: () -> Void)] = []
    private var losses: [RealtimeVoiceConnectionLoss] = []

    private func watch(graceMs: Int = 15_000) -> PeerWatch {
        timers = []; losses = []
        let peer = connectingWatch(graceMs: graceMs)
        XCTAssertTrue(peer.connected())
        return peer
    }

    /// As while `connect()` runs.
    private func connectingWatch(graceMs: Int = 15_000) -> PeerWatch {
        PeerWatch(graceMs: graceMs, afterDelay: { self.timers.append(($0, $1)) }, onLost: { self.losses.append($0) })
    }

    private func fire() {
        let due = timers
        timers = []
        due.forEach { $0.run() }
    }

    private let disconnected = RealtimeVoiceConnectionLoss(reason: .peerDisconnected, iceState: "disconnected")
    private let failed = RealtimeVoiceConnectionLoss(reason: .peerFailed, iceState: "failed")

    func testTheDefaultIsFifteenSeconds() {
        XCTAssertEqual(VoiceConfig(instructions: "agent").disconnectGraceMs, 15_000)
    }

    func testADropThatLastsIsLostOnce() {
        let peer = watch()
        peer.iceChanged("connected")
        peer.iceChanged("disconnected")
        XCTAssertEqual(timers.map(\.delay), [15])
        XCTAssertEqual(losses, [])
        fire()
        XCTAssertEqual(losses, [disconnected])
        peer.iceChanged("failed")
        XCTAssertEqual(losses.count, 1)
    }

    func testADropThatRecoversIsNotLostAndALaterOneGetsItsOwnGrace() {
        let peer = watch()
        peer.iceChanged("disconnected")
        peer.iceChanged("connected")
        peer.iceChanged("disconnected")
        XCTAssertEqual(timers.count, 2)
        timers.removeFirst().run()   // the first drop's timer: over
        XCTAssertEqual(losses, [])
        fire()
        XCTAssertEqual(losses, [disconnected])
    }

    func testAFailedConnectionIsLostAtOnce() {
        let peer = watch()
        peer.iceChanged("disconnected")
        peer.iceChanged("failed")
        XCTAssertEqual(losses, [failed])
        fire()
        XCTAssertEqual(losses.count, 1)
    }

    func testZeroTurnsTheGraceOff() {
        let peer = watch(graceMs: 0)
        peer.iceChanged("disconnected")
        XCTAssertTrue(timers.isEmpty)
        peer.iceChanged("failed")
        XCTAssertEqual(losses, [failed])
    }

    func testAStoppedWatchReportsNothing() {
        let peer = watch()
        peer.iceChanged("disconnected")
        peer.stop()
        fire()
        peer.iceChanged("failed")
        XCTAssertEqual(losses, [])
    }

    func testAFailureWhileConnectingFailsTheConnectAndIsNotReported() {
        let peer = connectingWatch()
        peer.iceChanged("failed")
        XCTAssertEqual(losses, [])
        XCTAssertFalse(peer.connected())
        XCTAssertEqual(losses, [])
    }

    func testADropWhileConnectingGetsItsWholeGraceOnceConnected() {
        let peer = connectingWatch()
        peer.iceChanged("disconnected")
        XCTAssertTrue(timers.isEmpty)
        XCTAssertTrue(peer.connected())
        XCTAssertEqual(timers.map(\.delay), [15])
        fire()
        XCTAssertEqual(losses, [disconnected])
    }

    func testADropThatRecoversWhileConnectingLeavesALaterOneReported() {
        let peer = connectingWatch()
        peer.iceChanged("disconnected")
        peer.iceChanged("connected")
        XCTAssertTrue(peer.connected())
        XCTAssertTrue(timers.isEmpty)
        peer.iceChanged("failed")
        XCTAssertEqual(losses, [failed])
    }

    // MARK: through the controller

    private final class Tokens: EphemeralTokenProvider {
        func ephemeralToken() async throws -> String { "ek_test" }
        var realtimeCallsUrl: String? { "https://example.test/calls" }
    }

    private final class Recorder: RealtimeVoiceDelegate {
        var seen: [String] = []
        func realtimeVoice(_ controller: VoiceController, didReceiveTranscript text: String, isResponse: Bool) {}
        func realtimeVoiceDidStartSpeaking(_ controller: VoiceController) {}
        func realtimeVoiceDidStopSpeaking(_ controller: VoiceController) {}
        func realtimeVoiceDidConnect(_ controller: VoiceController) {}
        func realtimeVoice(_ controller: VoiceController, didFailWithError error: Error) { seen.append("\(error)") }
        func realtimeVoiceDidDisconnect(_ controller: VoiceController) {}
        func realtimeVoice(_ controller: VoiceController, didReceiveToolCall name: String, callId: String, arguments: [String: Any]) {}
        func realtimeVoice(_ controller: VoiceController, didLoseConnection loss: RealtimeVoiceConnectionLoss) { seen.append(loss.reason.rawValue) }
    }

    private func controller() -> (VoiceController, Recorder) {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: Tokens())
        controller.afterDelay = { self.timers.append(($0, $1)) }
        let recorder = Recorder()
        controller.delegate = recorder
        return (controller, recorder)
    }

    private func settleMain() {
        let done = expectation(description: "main")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 1)
    }

    func testTheAppHearsALossThenConnectionLostAndWhatWaitsIsKeptForAReconnect() {
        let (controller, recorder) = controller()
        var sent: [String] = []
        controller.outgoingEventSinkForTesting = { sent.append($0["type"] as? String ?? "") }
        let ice = controller.watchPeerForTesting()
        controller.markConnectionReadyForTesting()
        ice("disconnected")
        settleMain()
        XCTAssertEqual(recorder.seen, [])
        fire()
        settleMain()
        XCTAssertEqual(recorder.seen, ["peer_disconnected", "connectionLost"])
        controller.instruct("ALERT")
        XCTAssertEqual(sent, [])
        controller.reconnectForTesting()
        XCTAssertEqual(sent, ["response.create"])
    }

    func testShutdownReconnectAndANewerConnectionEndTheGrace() {
        for replace in [{ $0.shutdown() }, { $0.reconnectForTesting() }, { _ = $0.watchPeerForTesting() }] as [(VoiceController) -> Void] {
            let (controller, recorder) = controller()
            timers = []
            let ice = controller.watchPeerForTesting()
            ice("disconnected")
            replace(controller)
            fire()
            settleMain()
            XCTAssertEqual(recorder.seen, [])
        }
    }

    func testAnErrorFromAnotherThreadIsDeliveredOnMainWithoutHoldingItsCaller() {
        let (controller, recorder) = controller()
        // Main is blocked until the report returns, so it must not wait for main.
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            controller.report(RealtimeVoiceError.invalidSDP, from: nil)
            returned.signal()
        }
        XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(recorder.seen, [])
        settleMain()
        XCTAssertEqual(recorder.seen, ["invalidSDP"])
    }

    // MARK: connect failure

    func testARefusedOfferGivesItsStepStatusAndHost() {
        let error = RealtimeVoiceError.openAIConnectionFailedWithDetails(status: 503, message: "busy")
        let failure = RealtimeVoiceConnectFailure(step: .answer, error: error, callsUrl: "https://example.test/calls")
        XCTAssertEqual(failure.step, .answer)
        XCTAssertEqual(failure.httpStatus, 503)
        XCTAssertEqual(failure.host, "example.test")
        XCTAssertFalse(failure.timedOut)
    }

    func testOtherStepsGiveNoEndpointAndATimeoutSaysSo() {
        let mic = RealtimeVoiceConnectFailure(step: .mic, error: RealtimeVoiceError.peerConnectionFailed, callsUrl: "https://example.test/calls")
        XCTAssertNil(mic.host)
        XCTAssertNil(mic.httpStatus)
        let late = RealtimeVoiceConnectFailure(step: .answer, error: RealtimeVoiceConnectTimeout(step: .answer, afterMs: 20_000),
                                               callsUrl: "https://example.test:8443/calls")
        XCTAssertTrue(late.timedOut)
        XCTAssertEqual(late.host, "example.test:8443")
        XCTAssertNil(late.httpStatus)
    }

    func testConnectRecordsTheStepOfATokenThatIsRefused() async {
        final class NoToken: EphemeralTokenProvider { func ephemeralToken() async throws -> String { "" } }
        let controller = VoiceController(config: VoiceConfig(instructions: "agent"), tokenProvider: NoToken())
        do { try await controller.connect(); XCTFail("connect() should have thrown") } catch {}
        XCTAssertEqual(controller.connectFailure?.step, .session)
    }
}
