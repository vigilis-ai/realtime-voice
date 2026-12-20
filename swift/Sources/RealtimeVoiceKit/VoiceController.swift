//
//  VoiceController.swift
//  RealtimeVoiceKit
//
//  Realtime voice transport: WebRTC peer connection + OpenAI Realtime API with
//  server-driven tool calling.
//
//  Seams that keep it app-neutral:
//    1. init(config:tokenProvider:) — the ephemeral token comes from the injected
//       EphemeralTokenProvider instead of a hard-coded backend endpoint.
//    2. VAD / transcription knobs come from VoiceConfig, not app-level constants.
//    3. Delegate is RealtimeVoiceDelegate (defined in RealtimeVoice.swift).
//    4. The speak() directive phrasing comes from config.systemSpeakDirectivePrefix.
//

import Foundation
import WebRTC
import AVFoundation

/// Realtime voice transport. The kit surfaces tool calls via the delegate; the
/// consumer executes them and replies with `sendToolResult(callId:output:)`.
public final class VoiceController: NSObject {

    public weak var delegate: RealtimeVoiceDelegate?

    private var peerConnection: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    private var localAudioTrack: RTCAudioTrack?
    private var audioSource: RTCAudioSource?

    private let peerConnectionFactory: RTCPeerConnectionFactory
    private let config: VoiceConfig
    private let tokenProvider: EphemeralTokenProvider

    private var isConnected = false
    private var connectionReady = false { didSet { let ready = connectionReady; withGate { $0.ready = ready } } }
    /// One response at a time, counting the ones the server starts (see ResponseGate).
    /// Touched from the data channel's thread and the app's: only through `withGate`.
    private var gate = ResponseGate()
    private let gateLock = NSLock()
    private var hasActiveResponse: Bool { withGate { $0.isActive } }

    private func withGate<T>(_ body: (inout ResponseGate) -> T) -> T {
        gateLock.lock()
        defer { gateLock.unlock() }
        return body(&gate)
    }
    /// ~10Hz timer that polls WebRTC audio stats for the mic input level (level-meter UI).
    private var levelTimer: Timer?
    private var pendingInstructionsUpdate: String?
    /// `addContext` items (text and images) waiting for the session to be ready, in call order. Under `gateLock`.
    private var pendingContext: [(text: String, images: [String])] = []
    /// How long after the person stops talking their reply may take to start before the queue goes.
    static let personTurnGrace: TimeInterval = 2
    /// Runs `block` after a delay (the main queue; tests run it themselves).
    var afterDelay: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
    }
    /// Sends the SDP exchange's HTTP request (tests put a stand-in here). Cancelling the calling
    /// task cancels the request.
    var httpTransport: (URLRequest) async throws -> (Data, URLResponse) = { request in
        try await URLSession.shared.data(for: request)
    }

    // Safeguards (`RealtimeVoiceNotice`, CONTRACT §6).
    /// Tool calls waiting on output, by call id: their names, for the notices. Under `gateLock`.
    private var toolNames: [String: String] = [:]
    /// What the `session.updated` echoes have confirmed since the config went out. Under `gateLock`.
    private var echo = ConfigEcho()
    /// The transcription prompt now in force (the config's, until `updateTranscription(prompt:)`).
    private var transcriptionPrompt: String?
    private var transcriptionKeywords: [String]?
    /// The transcription model the token mint chose, if it chose one; else the config's.
    private var mintedTranscriptionModel: String?
    private var transcriptionModel: String { mintedTranscriptionModel ?? config.transcriptionModel }
    /// The echo check warns at the first deadline and reports an error at the second.
    static let configEchoFirstDeadline: TimeInterval = 10
    static let configEchoErrorDeadline: TimeInterval = 45
    /// Ends the session when its connection is gone (CONTRACT §6). One per peer connection.
    private var peerWatch: PeerWatch?
    /// One `connect()`. The newest owns the peer connection, data channel and mic track stored here;
    /// `reconnect()`, `shutdown()` and a newer `connect()` take them from it and close them.
    private final class ConnectAttempt {
        var step: RealtimeVoiceConnectStep = .session
    }
    /// The attempt that owns the transport, nil when none does. Under `transportLock`.
    private var owner: ConnectAttempt?
    /// Also held while a server event is handled, so an event lands wholly before or after a
    /// takeover. Never call into WebRTC with it from any other thread: an event may be waiting on it.
    private let transportLock = NSRecursiveLock()
    /// Why the last `connect()` failed: its step, and the calls endpoint's host and HTTP status.
    /// nil while connecting and after a connect that worked.
    public private(set) var connectFailure: RealtimeVoiceConnectFailure?
    static let defaultCallsUrl = "https://api.openai.com/v1/realtime/calls"

    struct ConfigEcho {
        var epoch = 0
        var updatesSent = 0
        var echoes = 0
        var instructionsLength = 0
        var toolCount = 0
        var late: Set<String> = []
    }

    /// The largest message the data channel can carry, in bytes, read from the
    /// SDP offer and answer once the connection is negotiated (nil before then).
    /// Every event — the initial `session.update` with its instructions above
    /// all — travels as one message, so a consumer sizing its instructions should
    /// size them to this. Persist it: the next session's instructions are built
    /// before that session connects.
    public private(set) var negotiatedMaxMessageSize: Int?

    // MARK: - Initialization

    public init(config: VoiceConfig, tokenProvider: EphemeralTokenProvider) {
        self.config = config
        self.transcriptionPrompt = config.transcriptionPrompt
        self.transcriptionKeywords = config.transcriptionKeywords
        self.tokenProvider = tokenProvider

        // Initialize WebRTC
        RTCInitializeSSL()

        // Configure WebRTC's audio session BEFORE creating the factory.
        // WebRTC manages AVAudioSession via RTCAudioSession and will override
        // any settings made directly on AVAudioSession.sharedInstance().
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.useManualAudio = true
        rtcAudioSession.isAudioEnabled = true

        let audioConfig = RTCAudioSessionConfiguration.webRTC()
        audioConfig.category = AVAudioSession.Category.playAndRecord.rawValue
        audioConfig.mode = AVAudioSession.Mode.spokenAudio.rawValue
        audioConfig.categoryOptions = [
            .defaultToSpeaker,
            .allowBluetoothA2DP,
            .allowBluetoothHFP,
            .duckOthers,
            .interruptSpokenAudioAndMixWithOthers
        ]
        RTCAudioSessionConfiguration.setWebRTC(audioConfig)

        let encoderFactory = RTCDefaultVideoEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()

        self.peerConnectionFactory = RTCPeerConnectionFactory(
            encoderFactory: encoderFactory,
            decoderFactory: decoderFactory
        )

        super.init()
    }

    deinit {
        // Teardown from deinit must not form weak references to — or fire delegate
        // callbacks passing — self: the instance is already deallocating, and forming a
        // weak reference to a deallocating NSObject traps ("cannot form weak reference to
        // instance in the process of deallocation" → SIGABRT).
        teardown(isDeinit: true)
    }

    // MARK: - Connection

    /// Opens a connection. One already open is closed first, as on every engine. Throws
    /// `CancellationError` when a newer `connect()`, a `reconnect()` or a `shutdown()` took over.
    public func connect() async throws {
        print("[VoiceRTC] Starting connection...")
        let attempt = ConnectAttempt()
        if levelTimer != nil { stopLevelMonitoring() }
        handOver(to: attempt) { $0.replaceConnection() }
        do {
            try await establishConnection(attempt)
        } catch {
            // A failed connect leaves no peer connection, data channel or open mic track behind. One
            // that was taken over owns nothing, and the newer one reports for itself.
            let failure = RealtimeVoiceConnectFailure(step: attempt.step, error: error,
                                                      callsUrl: tokenProvider.realtimeCallsUrl ?? Self.defaultCallsUrl)
            guard handOver(to: nil, from: attempt, failure: failure) else { throw CancellationError() }
            throw error
        }
    }

    private func establishConnection(_ attempt: ConnectAttempt) async throws {
        // Get ephemeral token from the injected provider (app + auth agnostic), within the
        // connect deadline.
        attempt.step = .session
        let tokenProvider = self.tokenProvider
        let ephemeralToken = try await withConnectDeadline(.session) { try await tokenProvider.ephemeralToken() }
        try whileOwner(attempt) {}
        mintedTranscriptionModel = tokenProvider.transcriptionModel.flatMap { $0.isEmpty ? nil : $0 }

        guard !ephemeralToken.isEmpty else {
            print("[VoiceRTC] No ephemeral token received from token provider")
            throw RealtimeVoiceError.noSessionToken
        }

        // Validate token format (should start with 'ek_' for ephemeral keys)
        guard ephemeralToken.hasPrefix("ek_") else {
            print("[VoiceRTC] Invalid token format. Token should start with 'ek_' but got: \(ephemeralToken.prefix(20))...")
            throw RealtimeVoiceError.noSessionToken
        }

        print("[VoiceRTC] Got ephemeral token (length: \(ephemeralToken.count))")

        // Create peer connection
        attempt.step = .peer
        let (peer, watch) = try setupPeerConnection(attempt)

        // Create and add audio track
        attempt.step = .mic
        try setupAudioTrack(peer, attempt)

        // Create data channel
        attempt.step = .offer
        try setupDataChannel(peer, attempt)

        // Create offer
        let offer = try await peer.offer(for: RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        ))

        try await peer.setLocalDescription(offer)
        try whileOwner(attempt) {}

        print("[VoiceRTC] Created offer, connecting to OpenAI...")

        // Send offer to OpenAI
        attempt.step = .answer
        let answer = try await sendOfferToOpenAI(offer: offer, token: ephemeralToken)
        try whileOwner(attempt) {}

        // Set remote description
        attempt.step = .remoteDescription
        try await peer.setRemoteDescription(answer)
        let messageLimit = Self.negotiatedMaxMessageSize(localSDP: offer.sdp, remoteSDP: answer.sdp)
        var open = false
        try whileOwner(attempt) {
            open = watch.connected()
            isConnected = open
            negotiatedMaxMessageSize = messageLimit
        }
        guard open else { throw RealtimeVoiceError.connectionLost }
        print("[VoiceRTC] Negotiated data channel max message size: \(negotiatedMaxMessageSize.map(String.init) ?? "unlimited") bytes")

        print("[VoiceRTC] Connection established")
    }

    public func shutdown() {
        teardown(isDeinit: false)
    }

    /// Replaces a lost connection with a new one. Announcements (`instruct`, `readText`) and
    /// context (`addContext`) still waiting are kept and sent once it is ready; tool calls and
    /// turns of the old conversation are dropped (a new session has none of it).
    public func reconnect() async throws {
        teardown(isDeinit: false, keepAnnouncements: true)
        try await connect()
    }

    /// Makes `next` the owner of the transport and closes what the last owner opened. With `from`,
    /// only if that attempt is still the owner; false when it isn't. A connect starting or failing
    /// also sets `connectFailure` here, so one that was taken over can't; a shutdown leaves it.
    /// `resetGate` forgets the old session's response and turns; its tool calls go with them.
    @discardableResult
    private func handOver(to next: ConnectAttempt?, from attempt: ConnectAttempt? = nil,
                          failure: RealtimeVoiceConnectFailure? = nil,
                          resetGate: ((inout ResponseGate) -> Void)? = nil) -> Bool {
        transportLock.lock()
        if let attempt, attempt !== owner {
            transportLock.unlock()
            return false
        }
        owner = next
        if next != nil || attempt != nil { connectFailure = failure }
        let (watch, track, channel, peer) = (peerWatch, localAudioTrack, dataChannel, peerConnection)
        (peerWatch, localAudioTrack, dataChannel, peerConnection) = (nil, nil, nil, nil)
        isConnected = false
        connectionReady = false
        if let resetGate {
            withGate {
                resetGate(&$0)
                toolNames.removeAll()
                echo = ConfigEcho(epoch: echo.epoch + 1)   // a pending echo check is for the old session
            }
        }
        transportLock.unlock()
        watch?.stop()
        track?.isEnabled = false
        channel?.close()
        peer?.close()
        return true
    }

    /// Runs `body` if `attempt` still owns the transport; throws `CancellationError` if it was taken over.
    private func whileOwner(_ attempt: ConnectAttempt, _ body: () -> Void) throws {
        transportLock.lock()
        defer { transportLock.unlock() }
        guard owner === attempt else { throw CancellationError() }
        body()
    }

    /// Runs `body` if `channel` is still the one in use; false when it was replaced.
    @discardableResult
    private func whileInUse(_ channel: RTCDataChannel, _ body: () -> Void) -> Bool {
        transportLock.lock()
        defer { transportLock.unlock() }
        guard channel === dataChannel else { return false }
        body()
        return true
    }

    /// Runs one network step of `connect()` against `config.connectTimeoutMs`. Past it the step's
    /// task is cancelled (which cancels a URLSession request) and this throws
    /// `RealtimeVoiceConnectTimeout`, whether or not `work` stops. The deadline runs on `afterDelay`.
    func withConnectDeadline<T>(_ step: RealtimeVoiceConnectStep,
                                _ work: @escaping () async throws -> T) async throws -> T {
        let timeoutMs = config.connectTimeoutMs
        guard timeoutMs > 0 else { return try await work() }
        let race = ConnectDeadlineRace<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                race.start(continuation, Task {
                    do { race.settle(.success(try await work())) } catch { race.settle(.failure(error)) }
                })
                afterDelay(TimeInterval(timeoutMs) / 1000) {
                    race.settle(.failure(RealtimeVoiceConnectTimeout(step: step, afterMs: timeoutMs)))
                }
            }
        } onCancel: {
            race.settle(.failure(CancellationError()))
        }
    }

    /// A watch on a new connection's ICE states; its loss is reported on the main thread.
    private func makePeerWatch() -> PeerWatch {
        weak var current: PeerWatch?
        let watch = PeerWatch(graceMs: config.disconnectGraceMs, afterDelay: { [weak self] in self?.afterDelay($0, $1) }) { [weak self] loss in
            DispatchQueue.main.async {
                // A connection closed or replaced meanwhile has nothing to report.
                guard let self, let current, self.peerWatch === current else { return }
                self.connectionLost(loss)
            }
        }
        current = watch
        return watch
    }

    /// The connection went away by itself: nothing more can be sent, and what waits is kept for a
    /// `reconnect()`, which is the app's decision.
    private func connectionLost(_ loss: RealtimeVoiceConnectionLoss) {
        print("[VoiceRTC] Connection lost: \(loss.reason.rawValue) (ICE \(loss.iceState))")
        connectionReady = false
        delegate?.realtimeVoice(self, didLoseConnection: loss)
        delegate?.realtimeVoice(self, didFailWithError: RealtimeVoiceError.connectionLost)
    }

    private func teardown(isDeinit: Bool, keepAnnouncements: Bool = false) {
        print("[VoiceRTC] Shutting down...")

        stopLevelMonitoring(notifyZero: !isDeinit)
        handOver(to: nil) { $0.reset(keepAnnouncements: keepAnnouncements) }
        if !keepAnnouncements {
            withGate { _ in pendingContext.removeAll() }
            pendingInstructionsUpdate = nil
        }

        // Skip the delegate callback when deallocating: self is mid-dealloc and the owner
        // has already released us. An explicit shutdown() still notifies so the UI resets;
        // a reconnect doesn't (the session carries on).
        if !isDeinit && !keepAnnouncements {
            delegate?.realtimeVoiceDidDisconnect(self)
        }
    }

    // MARK: - Speaking

    public func speak(_ text: String) {
        submit(.speech(text))
    }

    /// Queue `item` behind the running response (or the channel opening), or send it now.
    private func submit(_ item: ResponseGate.Item) {
        if let now = withGate({ $0.submit(item) }) {
            send(now)
        } else {
            print("[VoiceRTC] Not ready or response in progress, queuing \(item.logName)")
        }
    }

    /// Put a gated item on the wire. The gate is already held for its response.
    private func send(_ item: ResponseGate.Item) {
        switch item {
        case .speech(let text):
            print("[VoiceRTC] Sending speech: \(text.prefix(100))...")
            // Inject the speech prompt as a conversation item so session-level instructions
            // (including anti-hallucination rules) remain active for the response.
            // Using response.create with "instructions" would override session instructions entirely.
            sendEvent([
                "type": "conversation.item.create",
                "item": [
                    "type": "message",
                    "role": "user",
                    "content": [
                        ["type": "input_text", "text": config.systemSpeakDirectivePrefix + text]
                    ]
                ] as [String: Any]
            ])
            sendEvent(["type": "response.create"])
        case .instructions(let instructions, let metadata):
            print("[VoiceRTC] Sending response instructions: \(instructions.prefix(100))...")
            var response: [String: Any] = ["instructions": instructions]
            if let metadata { response["metadata"] = metadata }
            sendEvent(["type": "response.create", "response": response])
        case .continuation:
            print("[VoiceRTC] Continuing the answer after its tool output(s)")
            sendEvent(["type": "response.create"])
        case .read(let text, let verbatimPrefix):
            print("[VoiceRTC] Reading text directly: \(text.prefix(100))...")
            // Use instructions with a verbatim-reading prefix so OpenAI reads the text as-is
            let prefix = verbatimPrefix ?? "Read the following text exactly as written, word for word. Do not summarize, interpret, or add commentary. Just read it aloud:\n\n"
            sendEvent([
                "type": "response.create",
                "response": ["instructions": prefix + text],
            ])
        }
    }

    /// Asks for one reply governed by `instructions` alone: `response.create` with
    /// `response.instructions`, which REPLACE the session instructions for that response. No
    /// conversation item is added, so a session prompt that answers turns not addressed to the
    /// assistant with a stock line (an open-mic "Standby.") doesn't catch it, as it catches
    /// `speak`. Queued in order with `speak` while not ready or while a response is running.
    ///
    /// `metadata` is echoed on this response's `response.created` / `response.done`, so the app can
    /// tell its own response (an announcement) from the ones the server starts.
    public func instruct(_ instructions: String, metadata: [String: String]? = nil) {
        submit(.instructions(instructions, metadata: metadata))
    }

    /// Adds text the assistant should know, with no reply asked for. The assistant may use it in
    /// its next answer to the person; nothing is spoken because of it.
    ///
    /// One `conversation.item.create` (a user message), no `response.create`. It isn't a response,
    /// so it doesn't wait for one: when the session is ready it goes at once, even while a response
    /// is running or a tool call is unanswered. Before then (connecting, or a reconnect in progress)
    /// it waits and goes, in call order, as soon as the session is ready; `reconnect()` keeps it,
    /// `shutdown()` drops it.
    ///
    /// `images` are attached to the same message after the text, one `input_image` each,
    /// in order: a `data:image/…;base64,` URL (or any URL the Realtime API takes). The message travels
    /// whole on the data channel, so size the images to `negotiatedMaxMessageSize`: an event over it
    /// is refused (`RealtimeVoiceMessageTooLarge`) and nothing of it is sent.
    public func addContext(_ text: String, images: [String] = []) {
        withGate { _ in pendingContext.append((text, images)) }
        sendPendingContext()
    }

    /// Sends every `addContext` still waiting, in order, if the session is ready.
    private func sendPendingContext() {
        let items: [(text: String, images: [String])] = withGate { gate in
            guard gate.ready else { return [] }
            defer { pendingContext.removeAll() }
            return pendingContext
        }
        for (text, images) in items {
            print("[VoiceRTC] Adding context\(images.isEmpty ? "" : " with \(images.count) image(s)"): \(text.prefix(100))...")
            sendEvent(Self.contextEvent(text, images: images))
        }
    }

    /// The `conversation.item.create` for one `addContext`: the text, then each image.
    static func contextEvent(_ text: String, images: [String]) -> [String: Any] {
        var content: [[String: Any]] = [["type": "input_text", "text": text]]
        for image in images { content.append(["type": "input_image", "image_url": image]) }
        return [
            "type": "conversation.item.create",
            "item": ["type": "message", "role": "user", "content": content] as [String: Any],
        ]
    }

    /// Takes back `instruct` calls tagged with `metadata` that the app no longer wants spoken
    /// (it showed the alert another way): dropped if still waiting, cancelled if their response
    /// is running or as soon as it is created. Other responses are left alone.
    public func withdrawInstructions(metadata: [String: String]) {
        if let responseId = withGate({ $0.withdraw(tag: metadata) }) { cancelResponse(responseId) }
    }

    /// Cancels one response by id (`response.cancel` with `response_id`), not whatever is running.
    private func cancelResponse(_ responseId: String) {
        print("[VoiceRTC] Cancelling withdrawn response \(responseId)")
        sendEvent(["type": "response.cancel", "response_id": responseId])
    }

    /// Read text directly without interpretation (for reports, etc.)
    public func readText(_ text: String, verbatimPrefix: String? = nil) {
        // Ahead of anything queued; a newer read replaces one still waiting.
        submit(.read(text, prefix: verbatimPrefix))
    }

    public func stopSpeaking() {
        guard hasActiveResponse else {
            print("[VoiceRTC] No active response to stop")
            return
        }

        print("[VoiceRTC] Stopping current response")

        let event: [String: Any] = [
            "type": "response.cancel"
        ]

        sendEvent(event)
        withGate { $0.cancelled() }

        // Notify delegate that speaking stopped
        DispatchQueue.main.async {
            self.delegate?.realtimeVoiceDidStopSpeaking(self)
        }
    }

    /// Force stop speaking and mute microphone
    public func forceStop() {
        stopSpeaking()
        muteMic()
    }

    /// Sends a tool's output and, once every call of the answer has its output and nothing else
    /// is running, continues the answer (`response.create`, once per batch). Parallel results and
    /// results that land while another response runs never start a competing response; an
    /// announcement queued meanwhile waits for the answer (see ResponseGate). A result for a call
    /// the kit isn't waiting on (never made, already answered, from before a reset) is dropped.
    ///
    /// An output longer than `VoiceConfig.maxToolOutputChars` is replaced by a discard notice
    /// (`RealtimeVoiceNotice.toolOutputDiscarded`); a call already answered for timing out drops it.
    public func sendToolResult(callId: String, output: String) {
        let name = withGate { _ in toolNames[callId] } ?? ""
        let chars = output.utf16.count
        let limit = config.maxToolOutputChars
        let tooLong = chars > limit
        let sent = deliverToolResult(callId: callId, output: tooLong ? Self.discardNotice(tool: name, chars: chars) : output)
        if sent, tooLong {
            print("[VoiceRTC] Tool output for \(name) discarded: \(chars) chars exceeds the \(limit) limit")
            notify(.toolOutputDiscarded(name: name, callId: callId, chars: chars, limit: limit))
        }
    }

    /// The discard notice: the assistant asks the person to narrow the request.
    static func discardNotice(tool: String, chars: Int) -> String {
        let notice: [String: Any] = [
            "error": "Tool result exceeded the realtime channel size limit and was discarded.",
            "toolName": tool,
            "originalSizeBytes": chars,
            "hint": "Ask the user to narrow the request, or call a smaller-scoped tool.",
        ]
        let data = (try? JSONSerialization.data(withJSONObject: notice, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? #"{"error":"Tool result discarded"}"#
    }

    /// Hands the app an error of `channel` on the main thread, unless the channel was replaced or
    /// closed by then: the app would take it for the new session's. Never in place from another one: the caller may
    /// hold `transportLock`, which the app's own calls take.
    func report(_ error: Error, from channel: RTCDataChannel?) {
        let deliver: () -> Void = {
            guard channel === self.dataChannel else { return }
            self.delegate?.realtimeVoice(self, didFailWithError: error)
        }
        if Thread.isMainThread { deliver() } else { DispatchQueue.main.async { deliver() } }
    }

    private func notify(_ notice: RealtimeVoiceNotice) {
        let deliver: () -> Void = { self.delegate?.realtimeVoice(self, didNotice: notice) }
        if Thread.isMainThread { deliver() } else { DispatchQueue.main.async { deliver() } }
    }

    /// Sends one output through the gate. False when nothing was sent (not ready, or no call waits).
    @discardableResult
    private func deliverToolResult(callId: String, output: String) -> Bool {
        guard connectionReady else {
            print("[VoiceRTC] sendToolResult: not ready, dropping result for \(callId)")
            return false
        }

        let action: ResponseGate.ToolResultAction = withGate {
            toolNames[callId] = nil
            return $0.toolResult(callId)
        }
        guard case .send(let continueNow) = action else {
            print("[VoiceRTC] sendToolResult: no call \(callId) is waiting, dropping its result")
            return false
        }

        print("[VoiceRTC] Sending tool result for \(callId) (\(output.count) chars)")

        let itemEvent: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": output
            ] as [String: Any]
        ]
        sendEvent(itemEvent)

        if continueNow {
            send(.continuation)
        }
        return true
    }

    /// A tool call's time is up: if it still has no output, answer it with an error.
    private func toolCallTimedOut(callId: String) {
        let name: String? = withGate { $0.pendingCalls.contains(callId) ? toolNames[callId] : nil }
        guard let name else { return }
        print("[VoiceRTC] Tool \(name) (\(callId)) gave no output in \(config.toolTimeoutMs) ms: answering with an error")
        if deliverToolResult(callId: callId, output: config.toolTimeoutOutput) {
            notify(.toolTimedOut(name: name, callId: callId, afterMs: config.toolTimeoutMs))
        }
    }

    /// Replaces the words the transcriber expects (people and place names) for the rest of
    /// the session and any reconnect. Sent now when ready, else with the session config. The whole
    /// `audio.input` goes again, turn detection included: the server merges `session.update` at
    /// the top level only, so a partial `audio.input` would drop turn detection.
    public func updateTranscription(prompt: String?, keywords: [String]?) {
        transcriptionPrompt = prompt
        transcriptionKeywords = keywords
        guard connectionReady, !config.readOnlyMode else { return }
        sendEvent([
            "type": "session.update",
            "session": ["type": "realtime", "audio": ["input": audioInput()]] as [String: Any],
        ])
    }

    /// `transcription` and `turn_detection`, always together.
    private func audioInput() -> [String: Any] {
        var transcription: [String: Any] = ["model": transcriptionModel]
        if let language = config.transcriptionLanguage, !language.isEmpty { transcription["language"] = language }
        if let prompt = transcriptionPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            transcription["prompt"] = prompt
        }
        if let keywords = transcriptionKeywords, !keywords.isEmpty,
           VoiceConfig.transcriptionModelTakesKeywords(transcriptionModel) {
            transcription["keywords"] = keywords
        }
        return [
            "transcription": transcription,
            "turn_detection": [
                "type": "server_vad",
                // Use NSNumber to ensure clean decimal representation
                "threshold": NSNumber(value: config.vadThreshold),
                "silence_duration_ms": config.vadSilenceDurationMs,
                "prefix_padding_ms": config.vadPrefixPaddingMs,
                "create_response": true
            ] as [String: Any],
        ]
    }

    public func updateInstructions(_ newInstructions: String) {
        guard connectionReady else {
            print("[VoiceRTC] updateInstructions: not ready, queuing (\(newInstructions.count) chars)")
            pendingInstructionsUpdate = newInstructions
            return
        }

        print("[VoiceRTC] Sending session.update with instructions (\(newInstructions.count) chars)")

        let event: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "instructions": newInstructions
            ]
        ]

        sendEvent(event)
    }

    // MARK: - Microphone Control

    public func muteMic() {
        localAudioTrack?.isEnabled = false
    }

    public func unmuteMic() {
        localAudioTrack?.isEnabled = true
    }

    public var isMuted: Bool {
        !(localAudioTrack?.isEnabled ?? false)
    }

    // MARK: - Private Setup Methods

    private func setupPeerConnection(_ attempt: ConnectAttempt) throws -> (RTCPeerConnection, PeerWatch) {
        let rtcConfig = RTCConfiguration()
        rtcConfig.iceServers = [
            RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])
        ]
        rtcConfig.sdpSemantics = .unifiedPlan

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        // WebRTC versions differ on whether this is optional; the annotation takes either.
        let created: RTCPeerConnection? = peerConnectionFactory.peerConnection(
            with: rtcConfig,
            constraints: constraints,
            delegate: self
        )
        guard let pc = created else { throw RealtimeVoiceError.peerConnectionFailed }

        let watch = makePeerWatch()
        do {
            try whileOwner(attempt) {
                peerConnection = pc
                peerWatch = watch
            }
        } catch {
            pc.close()
            throw error
        }
        return (pc, watch)
    }

    private func setupAudioTrack(_ peer: RTCPeerConnection, _ attempt: ConnectAttempt) throws {
        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        let source = peerConnectionFactory.audioSource(with: audioConstraints)
        let track = peerConnectionFactory.audioTrack(with: source, trackId: "audio0")
        try whileOwner(attempt) {
            audioSource = source
            localAudioTrack = track
        }

        // Add track to peer connection
        peer.add(track, streamIds: ["stream0"])

        print("[VoiceRTC] Audio track added")
    }

    private func setupDataChannel(_ peer: RTCPeerConnection, _ attempt: ConnectAttempt) throws {
        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true

        guard let dc = peer.dataChannel(forLabel: "_oai_dc", configuration: dcConfig) else {
            print("[VoiceRTC] Failed to create data channel")
            return
        }

        try whileOwner(attempt) { dataChannel = dc }
        dc.delegate = self
    }

    private func sendOfferToOpenAI(offer: RTCSessionDescription, token: String) async throws -> RTCSessionDescription {
        RTCSessionDescription(type: .answer, sdp: try await exchangeOffer(sdp: offer.sdp, token: token))
    }

    /// Posts the SDP offer and returns the answer's SDP, within the connect deadline.
    func exchangeOffer(sdp offerSDP: String, token: String) async throws -> String {
        // Post the SDP to the calls URL the session mint returned (OpenAI, or an Azure
        // failover endpoint — a drop-in for the same paths). The ephemeral token is
        // issued by that provider, so it must go to the matching host. Fall back to
        // OpenAI when the provider doesn't supply a URL.
        let apiUrl = tokenProvider.realtimeCallsUrl ?? Self.defaultCallsUrl
        print("[VoiceRTC] Posting SDP offer to: \(apiUrl)")

        guard let url = URL(string: apiUrl) else {
            print("[VoiceRTC] Invalid URL: \(apiUrl)")
            throw RealtimeVoiceError.openAIConnectionFailed
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.addValue("application/sdp", forHTTPHeaderField: "Content-Type")

        // Send SDP offer as raw string (matching TypeScript: body: offer.sdp)
        guard let sdpData = offerSDP.data(using: .utf8) else {
            print("[VoiceRTC] Failed to encode SDP offer")
            throw RealtimeVoiceError.invalidSDP
        }
        request.httpBody = sdpData

        print("[VoiceRTC] Connecting to OpenAI Realtime API...")
        print("[VoiceRTC] URL: \(apiUrl)")
        print("[VoiceRTC] SDP length: \(sdpData.count) bytes")
        print("[VoiceRTC] Token prefix: \(token.prefix(10))...")

        let (data, response): (Data, URLResponse)
        do {
            // One deadline for the request and the whole answer body.
            let transport = httpTransport
            (data, response) = try await withConnectDeadline(.answer) { try await transport(request) }
        } catch let timeout as RealtimeVoiceConnectTimeout {
            print("[VoiceRTC] \(timeout.localizedDescription)")
            throw timeout
        } catch {
            print("[VoiceRTC] Network error: \(error.localizedDescription)")
            throw RealtimeVoiceError.openAIConnectionFailed
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            print("[VoiceRTC] Invalid response type: \(errorText)")
            throw RealtimeVoiceError.openAIConnectionFailed
        }

        print("[VoiceRTC] Response status: \(httpResponse.statusCode)")

        // Handle error responses (matching TypeScript error handling)
        guard (200...299).contains(httpResponse.statusCode) else {
            var errorMessage = "Failed to connect to voice service"

            // Try to parse error response
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            print("[VoiceRTC] Raw error response: \(errorText)")

            if let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type"),
               contentType.contains("application/json") {
                if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    print("[VoiceRTC] Parsed error JSON: \(errorJson)")

                    // Try different error formats
                    if let error = errorJson["error"] as? [String: Any] {
                        if let message = error["message"] as? String, !message.isEmpty {
                            errorMessage = message
                        } else if let code = error["code"] as? String {
                            errorMessage = "Error \(code)"
                        }
                    } else if let errorString = errorJson["error"] as? String {
                        errorMessage = errorString
                    } else if let message = errorJson["message"] as? String {
                        errorMessage = message
                    }
                }
            } else {
                print("[VoiceRTC] Non-JSON error response: \(errorText.prefix(500))")
                errorMessage = errorText.prefix(200).description
            }

            print("[VoiceRTC] Connection failed with status \(httpResponse.statusCode): \(errorMessage)")
            throw RealtimeVoiceError.openAIConnectionFailedWithDetails(status: httpResponse.statusCode, message: errorMessage)
        }

        // Parse SDP answer (matching TypeScript: sdp: await response.text())
        guard let sdpAnswer = String(data: data, encoding: .utf8) else {
            print("[VoiceRTC] Failed to decode SDP answer")
            throw RealtimeVoiceError.invalidSDP
        }

        print("[VoiceRTC] Successfully received SDP answer (\(sdpAnswer.count) chars)")

        return sdpAnswer
    }

    private func sendEvent(_ event: [String: Any]) {
        #if DEBUG
        // Test seam: when an offline sink is installed, route outgoing events to
        // it instead of the WebRTC data channel (see test hooks below).
        if let sink = outgoingEventSinkForTesting {
            sink(event)
            return
        }
        #endif

        guard let dataChannel = dataChannel,
              dataChannel.readyState == .open else {
            print("[VoiceRTC] Data channel not open")
            return
        }

        do {
            let data = try JSONSerialization.data(withJSONObject: event)
            let eventType = event["type"] as? String ?? "unknown"
            if let limit = negotiatedMaxMessageSize, data.count > limit {
                print("[VoiceRTC] Refusing \(eventType): \(data.count) bytes exceeds the \(limit)-byte channel limit")
                report(RealtimeVoiceMessageTooLarge(eventType: eventType, bytes: data.count, limit: limit), from: dataChannel)
                return
            }
            let buffer = RTCDataBuffer(data: data, isBinary: false)
            if !dataChannel.sendData(buffer) {
                print("[VoiceRTC] Data channel refused \(eventType) (\(data.count) bytes)")
            }
        } catch {
            print("[VoiceRTC] Failed to send event: \(error)")
        }
    }

    /// The data channel's effective message limit from an SDP offer and answer:
    /// the smaller of the two sides' `a=max-message-size`. Per RFC 8841 a side
    /// that omits the attribute accepts 65,536 bytes, and `0` means no limit
    /// (returned as nil when both sides say so).
    public static func negotiatedMaxMessageSize(localSDP: String, remoteSDP: String) -> Int? {
        func limit(_ sdp: String) -> Int? {
            for line in sdp.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("a=max-message-size:") else { continue }
                guard let value = Int(trimmed.dropFirst("a=max-message-size:".count)) else { return 65_536 }
                return value == 0 ? nil : value
            }
            return 65_536
        }
        switch (limit(localSDP), limit(remoteSDP)) {
        case let (local?, remote?): return min(local, remote)
        case let (local?, nil): return local
        case let (nil, remote?): return remote
        case (nil, nil): return nil
        }
    }

    private func sendSessionConfig() {
        print("[VoiceRTC] Sending initial session config (\(config.instructions.count) chars, readOnly: \(config.readOnlyMode))")

        // Build session configuration
        var session: [String: Any] = [
            "type": "realtime",
            "instructions": config.instructions
        ]

        // In read-only mode, disable turn detection, input, and tools
        if config.readOnlyMode {
            // Don't include audio input configuration for read-only mode
            // This prevents listening and turn detection
        } else {
            // Enable tools for interactive mode
            if let tools = config.tools {
                session["tools"] = tools
                session["tool_choice"] = "auto"
                let toolNames = tools.compactMap { $0["name"] as? String }
                print("[VoiceRTC] Registered tools: \(toolNames.joined(separator: ", "))")
            }
            // Normal mode with turn detection
            session["audio"] = ["input": audioInput()]
        }

        let sessionConfig: [String: Any] = [
            "type": "session.update",
            "session": session
        ]

        sendEvent(sessionConfig)
        checkConfigEchoes(instructions: !config.instructions.isEmpty,
                          tools: !config.readOnlyMode && !(config.tools ?? []).isEmpty)
    }

    /// Watches the `session.updated` echoes for the instructions and tools just sent: a warning at
    /// the first deadline, an error at the second (a two-stage check). Observation only.
    private func checkConfigEchoes(instructions: Bool, tools: Bool) {
        let epoch: Int = withGate { _ in
            echo = ConfigEcho(epoch: echo.epoch + 1, updatesSent: 1)
            return echo.epoch
        }
        var fields: [String] = []
        if instructions { fields.append("instructions") }
        if tools { fields.append("tools") }
        guard !fields.isEmpty else { return }
        afterDelay(Self.configEchoFirstDeadline) { [weak self] in
            guard let self else { return }
            for field in self.unconfirmed(fields, epoch: epoch, markLate: true) { self.notify(.configEchoLate(field: field)) }
        }
        afterDelay(Self.configEchoErrorDeadline) { [weak self] in
            guard let self else { return }
            let missing = self.unconfirmed(fields, epoch: epoch, markLate: false)
            let counts = self.withGate { _ in (self.echo.echoes, self.echo.updatesSent) }
            for field in missing {
                print("[VoiceRTC] \(field) not seen in any session.updated echo (\(counts.0) of \(counts.1))")
                self.notify(.configNotConfirmed(field: field, echoes: counts.0, updatesSent: counts.1))
            }
        }
    }

    private func unconfirmed(_ fields: [String], epoch: Int, markLate: Bool) -> [String] {
        guard connectionReady else { return [] }
        return withGate { _ in
            guard echo.epoch == epoch else { return [] }
            let missing = fields.filter { $0 == "instructions" ? echo.instructionsLength == 0 : echo.toolCount == 0 }
            if markLate { echo.late.formUnion(missing) }
            return missing
        }
    }

    /// One `session.updated`: what it confirms. Counts only rise; an echo that omits a field
    /// doesn't clear one already confirmed.
    private func recordConfigEcho(_ json: [String: Any]) {
        let session = json["session"] as? [String: Any]
        var arrivedLate: [String] = []
        withGate { _ in
            echo.echoes += 1
            if let text = session?["instructions"] as? String, !text.isEmpty {
                echo.instructionsLength = max(echo.instructionsLength, text.count)
                if echo.late.remove("instructions") != nil { arrivedLate.append("instructions") }
            }
            if let tools = session?["tools"] as? [Any], !tools.isEmpty {
                echo.toolCount = max(echo.toolCount, tools.count)
                if echo.late.remove("tools") != nil { arrivedLate.append("tools") }
            }
        }
        for field in arrivedLate { notify(.configEchoArrivedLate(field: field)) }
    }

    // MARK: - Mic level metering

    /// Poll WebRTC audio stats ~10×/sec for the local mic input level and forward it to the delegate
    /// on the main thread, for a level-meter UI. WebRTC owns the mic (no parallel AVAudioEngine tap
    /// is possible), so the `media-source` (kind=audio) `audioLevel` stat is the reliable source.
    private func startLevelMonitoring() {
        stopLevelMonitoring()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.pollInputLevel()
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelMonitoring(notifyZero: Bool = true) {
        levelTimer?.invalidate()
        levelTimer = nil
        // The [weak self] capture below forms a weak reference to self, which traps if we're
        // mid-deallocation. Skip the reset notification on the deinit path (notifyZero == false).
        guard notifyZero else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.realtimeVoice(self, didUpdateInputLevel: 0)
        }
    }

    private func pollInputLevel() {
        guard let pc = peerConnection else { return }
        pc.statistics { [weak self] report in
            guard let self else { return }
            var level: Float = 0
            for (_, stat) in report.statistics where stat.type == "media-source" {
                if (stat.values["kind"] as? String) == "audio",
                   let audioLevel = stat.values["audioLevel"] as? NSNumber {
                    level = max(level, audioLevel.floatValue)   // 0...1
                }
            }
            DispatchQueue.main.async {
                self.delegate?.realtimeVoice(self, didUpdateInputLevel: level)
            }
        }
    }

    // MARK: - Call quality (observation)

    /// The current WebRTC audio stats, for app-side call-quality metrics. Nil when there is
    /// no peer connection. Sample it as often as needed; each call asks WebRTC afresh.
    public func statsReport() async -> RealtimeStatsReport? {
        guard let pc = peerConnection else { return nil }
        return await withCheckedContinuation { continuation in
            pc.statistics { report in
                let entries = report.statistics.values.map { (type: $0.type, values: $0.values) }
                continuation.resume(returning: Self.statsReport(from: entries))
            }
        }
    }

    /// Picks the audio entries out of a stats report's (type, values) pairs. Separate from
    /// the WebRTC call so it can be tested without a peer connection.
    static func statsReport(from entries: [(type: String, values: [String: NSObject])],
                            takenAt: Date = Date()) -> RealtimeStatsReport {
        func numbers(_ values: [String: NSObject]) -> [String: Double] {
            var out: [String: Double] = [:]
            for (key, value) in values {
                // Booleans bridge to NSNumber too; only real numbers are stats values here.
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { continue }
                let d = n.doubleValue
                if d.isFinite { out[key] = d }
            }
            return out
        }
        func isAudio(_ values: [String: NSObject]) -> Bool {
            (values["kind"] as? String ?? values["mediaType"] as? String) == "audio"
        }
        var inbound: [String: Double] = [:], outbound: [String: Double] = [:]
        var source: [String: Double] = [:], pair: [String: Double] = [:]
        for entry in entries {
            switch entry.type {
            case "inbound-rtp" where isAudio(entry.values): inbound = numbers(entry.values)
            case "outbound-rtp" where isAudio(entry.values): outbound = numbers(entry.values)
            case "media-source" where isAudio(entry.values): source = numbers(entry.values)
            case "candidate-pair":
                let flag = { (k: String) in (entry.values[k] as? NSNumber)?.boolValue ?? false }
                if (flag("nominated") || flag("selected")),
                   (entry.values["state"] as? String) == "succeeded" {
                    pair = numbers(entry.values)
                }
            default: break
            }
        }
        return RealtimeStatsReport(inboundAudio: inbound, outboundAudio: outbound,
                                   micSource: source, candidatePair: pair, takenAt: takenAt)
    }

    func processPendingSpeech() {
        if let item = withGate({ $0.next() }) { send(item) }
    }

    // MARK: - Test Seams (DEBUG only)
    //
    // These let RealtimeVoiceKitTests exercise the event loop — in particular the
    // tool-call → sendToolResult round trip — entirely offline, with no WebRTC
    // peer connection, network, or real OpenAI session. They compile out of
    // release builds so they cannot affect shipping behavior.
    #if DEBUG
    /// When set, `sendEvent` delivers outgoing events here instead of the data channel.
    var outgoingEventSinkForTesting: (([String: Any]) -> Void)?

    /// Inject a decoded server event as if it had arrived on the data channel.
    func injectIncomingEventForTesting(_ json: [String: Any]) {
        guard let type = json["type"] as? String else { return }
        handleMessage(type: type, json: json)
    }

    /// Force the ready gate so `speak`/`sendToolResult`/etc. proceed offline.
    func markConnectionReadyForTesting() {
        connectionReady = true
        sendPendingContext()
    }

    /// The initial `session.update`, as sent when the data channel opens.
    func sendSessionConfigForTesting() {
        sendSessionConfig()
    }

    /// As if the token mint had chosen this transcription model (`connect()` reads it from the provider).
    func setMintedTranscriptionModelForTesting(_ model: String?) {
        mintedTranscriptionModel = model
    }

    /// The data channel in use.
    var dataChannelForTesting: RTCDataChannel? { dataChannel }

    /// The peer connection in use.
    var peerConnectionForTesting: RTCPeerConnection? { peerConnection }

    /// Watches a connection as `connect()` does, with no WebRTC; returns its ICE state input.
    func watchPeerForTesting() -> (String) -> Void {
        handOver(to: ConnectAttempt())
        let watch = makePeerWatch()
        peerWatch = watch
        _ = watch.connected()
        return { watch.iceChanged($0) }
    }

    /// As if the data channel closed (`dataChannelDidChangeState` → `.closed`).
    func markChannelClosedForTesting() {
        connectionReady = false
    }

    /// `reconnect()` without the network: announcements kept, then the new channel is ready.
    func reconnectForTesting() {
        teardown(isDeinit: false, keepAnnouncements: true)
        connectionReady = true
        sendPendingContext()
        processPendingSpeech()
    }
    #endif
}

/// One connect step racing its deadline: the first of the step's result, the deadline and the
/// caller's cancellation resumes the continuation; the others do nothing. Cancels the step's task
/// once settled.
private final class ConnectDeadlineRace<T> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var task: Task<Void, Never>?
    private var early: Result<T, Error>?
    private var settled = false

    func start(_ continuation: CheckedContinuation<T, Error>, _ task: Task<Void, Never>) {
        lock.lock()
        if let early {
            self.early = nil
            lock.unlock()
            task.cancel()
            continuation.resume(with: early)
            return
        }
        self.continuation = continuation
        self.task = task
        lock.unlock()
    }

    func settle(_ result: Result<T, Error>) {
        lock.lock()
        guard !settled else { lock.unlock(); return }
        settled = true
        guard let continuation else {
            early = result   // settled before start(): start() resumes with it
            lock.unlock()
            return
        }
        self.continuation = nil
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
        continuation.resume(with: result)
    }
}

private extension ResponseGate.Item {
    var logName: String {
        switch self {
        case .speech: return "speech"
        case .instructions: return "instructions"
        case .read: return "read text"
        case .continuation: return "answer continuation"
        }
    }
}

// MARK: - RTCPeerConnectionDelegate

extension VoiceController: RTCPeerConnectionDelegate {
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        print("[VoiceRTC] Signaling state: \(stateChanged.rawValue)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        print("[VoiceRTC] Stream added with \(stream.audioTracks.count) audio tracks")

        // Enable audio playback
        if let audioTrack = stream.audioTracks.first {
            audioTrack.isEnabled = true
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        print("[VoiceRTC] Stream removed")
    }

    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        print("[VoiceRTC] Negotiation needed")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        print("[VoiceRTC] ICE state: \(newState.rawValue)")

        guard peerConnection === self.peerConnection else { return }   // a replaced connection
        peerWatch?.iceChanged(Self.name(of: newState))
    }

    /// The state's W3C name.
    static func name(of state: RTCIceConnectionState) -> String {
        switch state {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        default: return "unknown"
        }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        print("[VoiceRTC] ICE gathering: \(newState.rawValue)")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        // ICE candidates are gathered automatically
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {
        // Handle removed candidates
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        print("[VoiceRTC] Remote data channel opened")
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        print("[VoiceRTC] Connection state: \(newState.rawValue)")

        if newState == .connected {
            DispatchQueue.main.async {
                guard peerConnection === self.peerConnection else { return }   // a replaced connection
                self.delegate?.realtimeVoiceDidConnect(self)
            }
        }
    }
}

// MARK: - RTCDataChannelDelegate

extension VoiceController: RTCDataChannelDelegate {
    public func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        print("[VoiceRTC] Data channel state: \(dataChannel.readyState.rawValue)")
        guard dataChannel === self.dataChannel else { return }   // a replaced connection

        if dataChannel.readyState == .open {
            // Don't set connectionReady yet - wait until after initial config is sent
            // This prevents context updates from being overwritten by the base config

            // Send session configuration first
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard dataChannel === self.dataChannel else { return }
                self.sendSessionConfig()

                // NOW mark as ready, after config is sent
                guard self.whileInUse(dataChannel, { self.connectionReady = true }) else { return }
                self.startLevelMonitoring()

                // Context that came before ready goes now, ahead of anything that asks for a reply.
                self.sendPendingContext()

                // Apply any pending instruction updates (context that arrived before ready)
                if let pending = self.pendingInstructionsUpdate {
                    self.pendingInstructionsUpdate = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        print("[VoiceRTC] Applying pending instructions update (\(pending.count) chars)")
                        self.updateInstructions(pending)
                    }
                }

                // Process pending speech
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.processPendingSpeech()
                }
            }
        } else if dataChannel.readyState == .closed {
            whileInUse(dataChannel) { connectionReady = false }
        }
    }

    public func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary else { return }

        guard let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        whileInUse(dataChannel) { handleMessage(type: type, json: json) }
    }

    private func handleMessage(type: String, json: [String: Any]) {
        handleKnownMessage(type: type, json: json)
        // After the kit's own handling, so the observer sees each event after any specific
        // callback it triggered (both are queued to main in order).
        let event = RealtimeServerEvent(type: type, payload: json)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.realtimeVoice(self, didReceiveServerEvent: event)
        }
    }

    private func handleKnownMessage(type: String, json: [String: Any]) {
        switch type {
        case "output_audio_buffer.started":
            DispatchQueue.main.async {
                self.delegate?.realtimeVoiceDidStartSpeaking(self)
            }

        case "output_audio_buffer.stopped":
            DispatchQueue.main.async {
                self.delegate?.realtimeVoiceDidStopSpeaking(self)
            }

        case "input.audio_transcript.done":
            if let transcript = json["transcript"] as? String, !transcript.isEmpty {
                DispatchQueue.main.async {
                    self.delegate?.realtimeVoice(self, didReceiveTranscript: transcript, isResponse: false)
                }
            }

        case "conversation.item.input_audio_transcription.completed":
            if let transcript = json["transcript"] as? String, !transcript.isEmpty {
                DispatchQueue.main.async {
                    self.delegate?.realtimeVoice(self, didReceiveTranscript: transcript, isResponse: false)
                }
            }

        case "response.output_audio_transcript.done":
            if let transcript = json["transcript"] as? String, !transcript.isEmpty {
                DispatchQueue.main.async {
                    self.delegate?.realtimeVoice(self, didReceiveTranscript: transcript, isResponse: true)
                }
            }

        case "response.function_call_arguments.done":
            if let callId = json["call_id"] as? String,
               let name = json["name"] as? String,
               let argumentsString = json["arguments"] as? String,
               let argumentsData = argumentsString.data(using: .utf8),
               let arguments = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] {
                print("[VoiceRTC] Tool call: \(name) (call_id: \(callId))")
                // The answer now waits on this call's output (see ResponseGate), for so long.
                withGate {
                    $0.toolCall(callId)
                    toolNames[callId] = name
                }
                if config.toolTimeoutMs > 0 {
                    afterDelay(Double(config.toolTimeoutMs) / 1000) { [weak self] in
                        self?.toolCallTimedOut(callId: callId)
                    }
                }
                DispatchQueue.main.async {
                    self.delegate?.realtimeVoice(self, didReceiveToolCall: name, callId: callId, arguments: arguments)
                }
            } else {
                print("[VoiceRTC] Failed to parse tool call from: \(json)")
            }

        case "input_audio_buffer.speech_started":
            // The person's turn comes before anything queued (see ResponseGate).
            _ = withGate { $0.handle(serverEvent: type, payload: json) }

        case "input_audio_buffer.speech_stopped":
            // The server starts the person's reply now. If it never does, don't hold the queue.
            let stamp = withGate { $0.speechStopped() }
            afterDelay(Self.personTurnGrace) { [weak self] in
                guard let self else { return }
                if let item = self.withGate({ $0.personTurnOver(stamp: stamp) }) { self.send(item) }
            }

        case "response.created":
            // Counts whoever started it: with server VAD the user's own speech starts one.
            let withdrawn: String? = withGate {
                _ = $0.handle(serverEvent: type, payload: json)
                return $0.takeCancellation()
            }
            if let withdrawn { cancelResponse(withdrawn) }

        case "response.done", "response.cancelled":
            if let item = withGate({ $0.handle(serverEvent: type, payload: json) }) { send(item) }

        case "session.updated":
            print("[VoiceRTC] Session config applied")
            recordConfigEcho(json)

        case "error":
            if let error = json["error"] as? [String: Any],
               let message = error["message"] as? String {
                print("[VoiceRTC] Error: \(message)")
            }
            // Refused for an active response: what we sent goes back first in line.
            _ = withGate { $0.handle(serverEvent: type, payload: json) }

        default:
            break
        }
    }
}
