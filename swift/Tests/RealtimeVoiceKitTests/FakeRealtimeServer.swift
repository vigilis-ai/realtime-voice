// FakeRealtimeServer — the Realtime API as far as scheduling goes, reacting to what an engine sends.
// Same rules as the Kotlin and web `FakeRealtimeServer` (docs/scenarios/README.md): change all three together.

import Foundation

final class FakeRealtimeServer {
    static let activeResponse = "conversation_already_has_active_response"
    static let verbatimPrefix = "Read the following text exactly as written"
    /// The runners give `speak` this prefix, so an app turn that asks for a reply (`→ item`) is told
    /// apart from context added without one (`→ context:TEXT`).
    static let speakPrefix = "[speak] "

    private(set) var log: [String] = []
    private var active: String?
    private var count = 0
    private var outstanding: [String] = []
    private var currentCalls: [String] = []
    private var queue: [[String: Any]] = []
    /// The person cut in and is still talking: their reply starts once the queue drains.
    private var personTurnPending = false
    private var down = false
    private let deliver: ([String: Any]) -> Void
    /// Runs the engine's timers that are due before anything else happens; true if it ran any.
    private let tick: () -> Bool

    init(deliver: @escaping ([String: Any]) -> Void, tick: @escaping () -> Bool = { false }) {
        self.deliver = deliver
        self.tick = tick
    }

    /// Something the engine put on the data channel.
    func received(_ event: [String: Any]) {
        let type = event["type"] as? String ?? "?"
        if down { log.append("→ \(type) (lost: no connection)"); return }
        switch type {
        case "response.create":
            let response = event["response"] as? [String: Any]
            let label = Self.label(instructions: response?["instructions"] as? String)
            if active != nil {
                log.append("→ \(label) refused")
                queue.append(["type": "error", "error": [
                    "type": "invalid_request_error", "code": Self.activeResponse,
                    "message": "Conversation already has an active response",
                ]])
            } else {
                let id = start()
                let metadata = response?["metadata"] as? [String: String] ?? [:]
                let tag = metadata.isEmpty ? "" : " [\(metadata.keys.sorted().map { metadata[$0]! }.joined(separator: ","))]"
                log.append("→ \(label) \(id)\(tag)")
                var created: [String: Any] = ["id": id]
                if let metadata = response?["metadata"] { created["metadata"] = metadata }
                queue.append(["type": "response.created", "response": created])
            }
        case "conversation.item.create":
            let item = event["item"] as? [String: Any] ?? [:]
            if item["type"] as? String == "function_call_output" {
                let call = item["call_id"] as? String ?? "?"
                outstanding.removeAll { $0 == call }
                log.append("→ output \(call)")
            } else {
                let content = item["content"] as? [[String: Any]]
                let text = content?.first?["text"] as? String ?? ""
                log.append(text.hasPrefix(Self.speakPrefix) ? "→ item" : "→ context:\(text)")
            }
        case "response.cancel":
            let wanted = event["response_id"] as? String
            guard let id = active, wanted == nil || wanted == id else {
                log.append(wanted.map { "→ cancel \($0) (not running)" } ?? "→ cancel (nothing running)")
                return
            }
            log.append("→ cancel \(id)")
            queue.append(done(id, status: "cancelled"))
            active = nil
        case "session.update":
            log.append("→ session.update")
        default:
            log.append("→ \(type)")
        }
    }

    /// One scripted step from the person, the model or the network (app steps are the runner's).
    func step(_ step: [String: Any]) {
        if step["user"] as? String == "speaks" {
            if let id = active {
                // Server VAD with interrupt_response (the default): the person's speech cuts the
                // running response off; their reply starts when they stop talking.
                log.append("person cuts in on \(id)")
                queue.append(["type": "input_audio_buffer.speech_started"])
                queue.append(done(id, status: "cancelled"))
                active = nil
                personTurnPending = true
                return
            }
            queue.append(["type": "input_audio_buffer.speech_started"])
            startPersonTurn()
        } else if step["model"] as? String == "calls", let call = step["call"] as? String {
            guard active != nil else { log.append("(nothing running to call \(call))"); return }
            outstanding.append(call)
            currentCalls.append(call)
            log.append("call \(call)")
            queue.append(["type": "response.function_call_arguments.done",
                          "call_id": call, "name": "lookup", "arguments": "{}"])
        } else if step["model"] as? String == "finishes" {
            guard let id = active else { log.append("(nothing to finish)"); return }
            log.append("done \(id)")
            queue.append(done(id, status: "completed"))
            active = nil
        } else if step["connection"] as? String == "drops" {
            log.append("connection drops" + (active.map { " (\($0) lost)" } ?? ""))
            active = nil
            outstanding = []
            currentCalls = []
            queue = []
            personTurnPending = false
            down = true
        } else if step["connection"] as? String == "returns" {
            log.append("new session")
            down = false
        } else {
            fatalError("unknown step \(step)")
        }
    }

    /// Hands queued events to the engine, one at a time, until nothing is left. A person who cut
    /// in gets their reply once the engine has reacted to the cut-off.
    func flush() {
        while true {
            while !queue.isEmpty { deliver(queue.removeFirst()) }
            if tick() { continue }
            guard personTurnPending else { return }
            personTurnPending = false
            if let id = active {
                log.append("(no reply to the person: \(id) running)")
                return
            }
            startPersonTurn()
        }
    }

    private func startPersonTurn() {
        let id = start()
        log.append("vad \(id)")
        queue.append(["type": "input_audio_buffer.speech_stopped"])
        queue.append(["type": "response.created", "response": ["id": id]])
    }

    private static func label(instructions: String?) -> String {
        guard let instructions, !instructions.isEmpty else { return "create" }
        if instructions.hasPrefix(verbatimPrefix), let range = instructions.range(of: "\n\n") {
            return "create:read:\(instructions[range.upperBound...])"
        }
        return "create:\(instructions)"
    }

    private func start() -> String {
        count += 1
        let id = "r\(count)"
        active = id
        currentCalls = []
        return id
    }

    private func done(_ id: String, status: String) -> [String: Any] {
        ["type": "response.done", "response": [
            "id": id, "status": status,
            "output": currentCalls.map { ["type": "function_call", "call_id": $0] },
        ]]
    }
}
