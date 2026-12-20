// ConnectTimeoutTests: each network step of connect() has a deadline (`connectTimeoutMs`,
// CONTRACT §6). A token mint or a voice-service call that never answers fails at the deadline,
// names its step, and is cancelled. Same tests as Kotlin `ConnectTimeoutTest` and the connect
// timeout tests in web `controller.test.ts`.
//
// The deadline runs on `afterDelay`, so the tests fire it themselves; the SDP exchange runs on the
// `httpTransport` seam (no network).

import Foundation
import Testing
@testable import RealtimeVoiceKit

struct ConnectTimeoutTests {

    /// Timers handed to `afterDelay`, fired by the test.
    private final class Clock {
        private let lock = NSLock()
        private var timers: [(delay: TimeInterval, run: () -> Void)] = []

        func add(_ delay: TimeInterval, _ run: @escaping () -> Void) {
            lock.lock(); timers.append((delay, run)); lock.unlock()
        }
        var delays: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return timers.map(\.delay) }

        func fire(_ delay: TimeInterval) {
            lock.lock()
            let due = timers.filter { $0.delay == delay }
            timers.removeAll { $0.delay == delay }
            lock.unlock()
            due.forEach { $0.run() }
        }

        /// Waits (briefly, in real time) until the step under test has armed its deadline.
        func waitForTimer(_ delay: TimeInterval) async throws {
            for _ in 0..<2_000 where !delays.contains(delay) { try await Task.sleep(nanoseconds: 1_000_000) }
            #expect(delays.contains(delay), "the deadline was armed")
        }
    }

    /// Suspends until cancelled, and records that it was.
    private final class NeverAnswers {
        private let lock = NSLock()
        private var _cancelled = false
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }

        func wait<T>() async throws -> T {
            try await withTaskCancellationHandler {
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
                throw CancellationError()
            } onCancel: { [self] in
                lock.lock(); _cancelled = true; lock.unlock()
            }
        }
    }

    private final class HangingTokens: EphemeralTokenProvider {
        let never = NeverAnswers()
        func ephemeralToken() async throws -> String { try await never.wait() }
    }

    private final class Tokens: EphemeralTokenProvider {
        func ephemeralToken() async throws -> String { "ek_test" }
    }

    private func controller(_ tokens: EphemeralTokenProvider, timeoutMs: Int = 20_000) -> (VoiceController, Clock) {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent", toolTimeoutMs: 0, connectTimeoutMs: timeoutMs),
                                         tokenProvider: tokens)
        let clock = Clock()
        controller.afterDelay = { clock.add($0, $1) }
        return (controller, clock)
    }

    @Test func theDefaultIsTwentySeconds() {
        #expect(VoiceConfig(instructions: "agent").connectTimeoutMs == 20_000)
    }

    @Test func aTokenMintThatNeverAnswersFailsAtTheDeadline() async throws {
        let tokens = HangingTokens()
        let (controller, clock) = controller(tokens)
        let connecting = Task { try await controller.connect() }
        try await clock.waitForTimer(20)
        clock.fire(20)
        do {
            try await connecting.value
            Issue.record("connect() should have thrown")
        } catch let error as RealtimeVoiceConnectTimeout {
            #expect(error == RealtimeVoiceConnectTimeout(step: .session, afterMs: 20_000))
            #expect(error.localizedDescription == #"Voice connect step "session" got no answer within 20000 ms"#)
        }
        #expect(controller.connectFailure?.step == .session)
        #expect(controller.connectFailure?.timedOut == true)
        for _ in 0..<2_000 where !tokens.never.cancelled { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(tokens.never.cancelled, "the mint was cancelled")
    }

    @Test func aVoiceServiceCallThatNeverAnswersFailsAtTheDeadline() async throws {
        let (controller, clock) = controller(Tokens(), timeoutMs: 5_000)
        let never = NeverAnswers()
        var request: URLRequest?
        controller.httpTransport = { request = $0; return try await never.wait() }
        let exchanging = Task { try await controller.exchangeOffer(sdp: "v=0 offer", token: "ek_test") }
        try await clock.waitForTimer(5)
        clock.fire(5)
        do {
            _ = try await exchanging.value
            Issue.record("the exchange should have thrown")
        } catch let error as RealtimeVoiceConnectTimeout {
            #expect(error == RealtimeVoiceConnectTimeout(step: .answer, afterMs: 5_000))
        }
        for _ in 0..<2_000 where !never.cancelled { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(never.cancelled, "the request was cancelled")
        #expect(request?.httpMethod == "POST")
    }

    @Test func aStepThatAnswersInTimeIsLeftAlone() async throws {
        let (controller, clock) = controller(Tokens())
        controller.httpTransport = { request in
            (Data("v=0 answer".utf8), HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        let answer = try await controller.exchangeOffer(sdp: "v=0 offer", token: "ek_test")
        #expect(answer == "v=0 answer")
        clock.fire(20)   // the deadline passing afterwards changes nothing
    }

    @Test func zeroTurnsTheDeadlineOff() async throws {
        let (controller, clock) = controller(Tokens(), timeoutMs: 0)
        let token = try await controller.withConnectDeadline(.session) { "ek_test" }
        #expect(token == "ek_test")
        #expect(clock.delays.isEmpty)
    }
}
