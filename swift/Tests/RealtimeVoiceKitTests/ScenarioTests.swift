// ScenarioTests — runs every scenario in docs/scenarios through the Swift engine (VoiceController,
// through its DEBUG seams, so the real wiring) against the fake server, and compares the log with
// the scenario's "swift" record. Same runner as Kotlin `ScenarioTest`.

import XCTest
@testable import RealtimeVoiceKit

final class ScenarioTests: XCTestCase {

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // RealtimeVoiceKitTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // swift
        .deletingLastPathComponent()   // repo root
        .appendingPathComponent("docs/scenarios")

    func testEveryScenarioMatchesItsSwiftRecord() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty, "no scenarios in \(Self.directory.path)")

        var failures: [String] = []
        for file in files {
            let scenario = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            let record = (scenario["engines"] as? [String: Any])?["swift"] as? [String: Any]
            if record?["unsupported"] != nil { continue }
            guard let expected = record?["log"] as? [String] else {
                failures.append("\(file.lastPathComponent): no \"swift\" record")
                continue
            }
            let actual = run(scenario["steps"] as? [[String: Any]] ?? [])
            if actual != expected {
                failures.append("\(file.lastPathComponent)\n  expected: \(expected)\n  actual:   \(json(actual))")
            }
        }
        if !failures.isEmpty {
            XCTFail("Swift scenarios that differ from their record:\n" + failures.joined(separator: "\n"))
        }
    }

    private func run(_ steps: [[String: Any]]) -> [String] {
        let controller = VoiceController(
            // Every scenario answers its tool calls; the timeout has its own tests (SafeguardTests).
            config: VoiceConfig(instructions: "agent", toolTimeoutMs: 0,
                                systemSpeakDirectivePrefix: FakeRealtimeServer.speakPrefix),
            tokenProvider: ScenarioTokens())
        // Timers the engine set, run in the order they fall due once the events in flight are handled.
        var timers: [(delay: TimeInterval, block: () -> Void)] = []
        controller.afterDelay = { delay, block in timers.append((delay, block)) }
        let server = FakeRealtimeServer(deliver: { controller.injectIncomingEventForTesting($0) }, tick: {
            guard !timers.isEmpty else { return false }
            let due = timers.enumerated().sorted { ($0.element.delay, $0.offset) < ($1.element.delay, $1.offset) }
            timers = []
            due.forEach { $0.element.block() }
            return true
        })
        controller.outgoingEventSinkForTesting = { server.received($0) }
        controller.markConnectionReadyForTesting()
        for step in steps {
            switch step["app"] as? String {
            case nil:
                server.step(step)
                switch step["connection"] as? String {
                case "drops": controller.markChannelClosedForTesting()
                case "returns":   // the app calls reconnect(): announcements kept, then a new channel
                    timers = []
                    controller.reconnectForTesting()
                default: break
                }
            case "instruct":
                let tag = (step["tag"] as? String).map { ["alert": $0] }
                controller.instruct(step["text"] as? String ?? "", metadata: tag)
            case "withdraw": controller.withdrawInstructions(metadata: ["alert": step["tag"] as? String ?? ""])
            case "readText": controller.readText(step["text"] as? String ?? "")
            case "speak": controller.speak(step["text"] as? String ?? "")
            case "addContext": controller.addContext(step["text"] as? String ?? "")
            case "toolResult": controller.sendToolResult(callId: step["call"] as? String ?? "", output: "{}")
            case "stop": controller.stopSpeaking()
            case "updateInstructions": controller.updateInstructions(step["text"] as? String ?? "")
            case let other: XCTFail("unknown app step \(other ?? "")")
            }
            server.flush()
        }
        return server.log
    }

    private func json(_ log: [String]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: log)
        return String(decoding: data, as: UTF8.self)
    }
}

private final class ScenarioTokens: EphemeralTokenProvider {
    func ephemeralToken() async throws -> String { "ek_test" }
}
