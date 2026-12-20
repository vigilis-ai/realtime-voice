// ResponseGate — one response at a time, counting the ones the server starts itself.
//
// The Realtime API runs one response per conversation. With server VAD the user's own
// speech starts one (`response.created`) that the kit never asked for, so "is a response
// running?" has to follow the server's events, not only the kit's own `response.create`s.
// Before this, a server-started answer left the kit thinking it was idle: an announcement
// sent mid-answer was refused with `conversation_already_has_active_response` and lost.
//
// Rules:
//   - `response.created` (any origin) → active. `response.done` / `response.cancelled` → idle,
//     and the next queued item goes.
//   - `speech` / `instructions` submitted while not ready or active wait in order.
//   - A verbatim read goes ahead of the queue; a newer read replaces one still waiting.
//   - An item the server refuses because a response is already active goes back to the front
//     of the queue and is sent when that response ends, once.
//   - `withdraw(tag:)` takes back tagged instructions the app no longer wants spoken: dropped if
//     still waiting, cancelled if their response is running or once it is created. Never resent.
//   - A response that ends with function calls is not the end of the answer. While a
//     call the model made has no output yet, or the answer's continuation is owed, nothing queued
//     goes: an announcement follows the whole answer. (An earlier version sent it on the function-call
//     response's `response.done`, into a conversation ending in an unanswered call; on an iPhone
//     that reply produced no audio and the alert fell back to a banner. The live check of
//     2026-11-09 found the real API does speak such a reply, so the wait is about order: the
//     guard hears the answer they asked for before the announcement, not over it.)
//   - Tool results go through the gate: each output is added as it comes, and the answer's
//     continuation (`response.create`) goes once, when every call has its output and nothing else
//     is running. Refused, it is owed again. A result for a call the gate doesn't know (never
//     made, already answered, or from before a reset) sends nothing; one for a call abandoned by
//     `cancelled()` adds the output only, so the conversation stays valid without an answer.
//   - While the person is talking (`input_audio_buffer.speech_started` until their reply's
//     `response.created`), nothing queued goes: their turn comes first. Before, cutting in
//     on an answer ended it, a waiting announcement went in the gap, and what the person said got
//     no reply. `personTurnOver()` releases the queue if the server never starts that reply.
//   - `reset(keepAnnouncements: true)` (a reconnect) keeps instructions and reads still waiting;
//     tool calls and turns belong to the old conversation and go.
//
// Pure (Foundation only) so it is tested without WebRTC; VoiceController owns one.

import Foundation

struct ResponseGate {
    enum Item: Equatable {
        case speech(String)
        /// `metadata` tags the response; the server echoes it on `response.created` / `.done`.
        case instructions(String, metadata: [String: String]? = nil)
        /// A verbatim read (`readText`): ahead of everything queued; a newer one replaces it.
        case read(String, prefix: String?)
        /// The answer going on after its tool outputs: a bare `response.create`. Never queued;
        /// owed (`continuationOwed`) until it may go.
        case continuation
    }

    /// What to do with a tool result (`toolResult(_:)`).
    enum ToolResultAction: Equatable {
        /// Not a call the gate is waiting on: send nothing.
        case stale
        /// Add the output. `continueNow`: then send the continuation (the gate is held for it).
        case send(continueNow: Bool)
    }

    /// The data channel is open and the session configured.
    var ready = false { didSet { if ready { wasReady = true } } }
    /// This session was ready at some point: what waits may belong to its conversation.
    private var wasReady = false
    private(set) var isActive = false
    private(set) var queue: [Item] = []
    /// The last item sent, until its response is accounted for: what to resend if refused.
    private var inFlight: Item?
    /// The response the server is running, as `response.created` reported it.
    private var current: (id: String, metadata: [String: String])?
    /// Tags withdrawn after their item was sent but before its response was created.
    private var withdrawn: [[String: String]] = []
    /// A response to cancel now: created with a withdrawn tag (`takeCancellation`).
    private var cancellation: String?
    /// Calls the model made whose output hasn't come yet.
    private(set) var pendingCalls: Set<String> = []
    /// Calls dropped by `cancelled()`: their outputs are still added, without an answer.
    private var abandonedCalls: Set<String> = []
    /// Outputs are in and the answer hasn't been continued yet.
    private(set) var continuationOwed = false
    /// The person is talking or their reply hasn't started: queued items wait for it.
    private(set) var personTurn = false

    /// The assistant's answer isn't finished: a call is out or its continuation hasn't gone.
    var answerInProgress: Bool { !pendingCalls.isEmpty || continuationOwed }

    static let activeResponseErrorCode = "conversation_already_has_active_response"

    /// Asks to send `item`. Returns it when it should go now (the gate is then held for its
    /// response), or nil when it was queued.
    mutating func submit(_ item: Item) -> Item? {
        if case .read = item {
            queue.removeAll { if case .read = $0 { return true } else { return false } }
            queue.insert(item, at: 0)
        } else {
            queue.append(item)
        }
        return next()
    }

    /// The next queued item, if one may go now; the gate is then held for its response.
    /// The answer's continuation comes before anything queued.
    mutating func next() -> Item? {
        guard ready, !isActive, !personTurn else { return nil }
        if continuationOwed {
            guard pendingCalls.isEmpty else { return nil }
            continuationOwed = false
            isActive = true
            inFlight = .continuation
            return .continuation
        }
        guard pendingCalls.isEmpty, !queue.isEmpty else { return nil }
        let item = queue.removeFirst()
        isActive = true
        inFlight = item
        return item
    }

    /// The model asked for a tool (`response.function_call_arguments.done`).
    mutating func toolCall(_ callId: String) {
        pendingCalls.insert(callId)
    }

    /// The app has the output for `callId`.
    mutating func toolResult(_ callId: String) -> ToolResultAction {
        if abandonedCalls.remove(callId) != nil { return .send(continueNow: false) }
        guard pendingCalls.remove(callId) != nil else { return .stale }
        continuationOwed = true
        guard case .continuation? = peekContinuation() else { return .send(continueNow: false) }
        _ = next()
        return .send(continueNow: true)
    }

    private func peekContinuation() -> Item? {
        ready && !isActive && !personTurn && continuationOwed && pendingCalls.isEmpty ? .continuation : nil
    }

    /// The kit cancelled the running response (the user stopped the assistant) and dropped what was
    /// waiting, including the rest of the answer.
    mutating func cancelled() {
        isActive = false
        inFlight = nil
        queue.removeAll()
        abandonedCalls.formUnion(pendingCalls)
        pendingCalls.removeAll()
        continuationOwed = false
    }

    /// A server event. Returns an item to send now, if this event freed the gate for one.
    mutating func handle(serverEvent type: String, payload: [String: Any]) -> Item? {
        switch type {
        case "input_audio_buffer.speech_started":
            personTurn = true
            return nil
        case "response.created":
            isActive = true
            personTurn = false
            let response = payload["response"] as? [String: Any]
            let id = response?["id"] as? String ?? ""
            let metadata = response?["metadata"] as? [String: String] ?? [:]
            current = (id, metadata)
            if !id.isEmpty, let i = withdrawn.firstIndex(where: { Self.matches(metadata, $0) }) {
                withdrawn.remove(at: i)
                cancellation = id
            }
            return nil
        case "response.done", "response.cancelled":
            isActive = false
            inFlight = nil
            current = nil
            return next()
        case "error":
            guard Self.isActiveResponseError(payload) else { return nil }
            // Refused: another response is running. Ours goes back first in line and is sent
            // when that one ends.
            isActive = true
            if case .continuation? = inFlight {
                continuationOwed = true
                inFlight = nil
            } else if let item = inFlight {
                queue.insert(item, at: 0)
                inFlight = nil
            }
            withdrawn.removeAll()   // a refused response is never created
            return nil
        default:
            return nil
        }
    }

    /// Takes back instructions tagged `tag` (all of its keys and values): drops them if still
    /// waiting, and returns the id of their running response to cancel now. If they were sent
    /// but the response isn't created yet, it is cancelled when it is (`takeCancellation`).
    mutating func withdraw(tag: [String: String]) -> String? {
        queue.removeAll { Self.carries($0, tag) }
        let running = current.flatMap { !$0.id.isEmpty && Self.matches($0.metadata, tag) ? $0.id : nil }
        if let item = inFlight, Self.carries(item, tag) {
            inFlight = nil   // never resent, even if refused
            if running == nil { withdrawn.append(tag) }
        }
        return running
    }

    /// After `response.created`: the id of that response if it carries a withdrawn tag (cancel it).
    mutating func takeCancellation() -> String? {
        defer { cancellation = nil }
        return cancellation
    }

    private static func carries(_ item: Item, _ tag: [String: String]) -> Bool {
        if case .instructions(_, let metadata?) = item { return matches(metadata, tag) }
        return false
    }

    private static func matches(_ metadata: [String: String], _ tag: [String: String]) -> Bool {
        !tag.isEmpty && tag.allSatisfy { metadata[$0.key] == $0.value }
    }

    /// Counts `speech_stopped`s, so a grace timer from an earlier one does nothing.
    private var speechStops = 0

    /// The person stopped talking (`speech_stopped`). Returns the stamp to hand `personTurnOver`.
    mutating func speechStopped() -> Int {
        speechStops += 1
        return speechStops
    }

    /// The person's reply never started (no `response.created` after they stopped): let the queue
    /// go. `stamp` from `speechStopped()`; a later stop makes it stale.
    mutating func personTurnOver(stamp: Int) -> Item? {
        guard personTurn, stamp == speechStops else { return nil }
        personTurn = false
        return next()
    }

    /// The connection was shut down, or a new one replaces it. `keepAnnouncements`: instructions
    /// and reads still waiting survive (a reconnect).
    mutating func reset(keepAnnouncements: Bool = false) {
        let kept = keepAnnouncements ? queue.filter {
            switch $0 {
            case .instructions, .read: return true
            default: return false
            }
        } : []
        let stops = speechStops
        self = ResponseGate()
        queue = kept
        speechStops = stops + 1   // an old session's grace timer does nothing
    }

    /// A new connection replaces this one (`connect()`). As on a reconnect if the session had been
    /// ready; else everything waiting was asked for before any session, and stays.
    mutating func replaceConnection() {
        let waiting = wasReady ? nil : queue
        reset(keepAnnouncements: true)
        if let waiting { queue = waiting }
    }

    static func isActiveResponseError(_ payload: [String: Any]) -> Bool {
        let error = payload["error"] as? [String: Any]
        if (error?["code"] as? String) == activeResponseErrorCode { return true }
        return (error?["message"] as? String)?.localizedCaseInsensitiveContains("already has an active response") == true
    }
}
