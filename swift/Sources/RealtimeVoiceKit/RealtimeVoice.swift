//
//  RealtimeVoice.swift
//  RealtimeVoiceKit
//
//  Public API surface for the shared realtime voice engine. The transport
//  implementation (WebRTC + OpenAI Realtime) lives in VoiceController.swift.
//
//  Design seams that make this reusable across apps:
//    - EphemeralTokenProvider — abstracts the backend + auth used to mint the
//      OpenAI ephemeral token. Each app implements it with whatever auth it uses. The kit never hard-codes an endpoint or key.
//    - RealtimeVoiceDelegate.didReceiveToolCall — the kit surfaces tool calls;
//      the CONSUMER executes them and calls back `sendToolResult`. Tool schemas
//      live server-side (fetched as raw JSON and passed in via VoiceConfig.tools).
//    - VoiceConfig — instructions, tools, VAD, and phrasing knobs, no app coupling.
//

import Foundation

// MARK: - Delegate

public protocol RealtimeVoiceDelegate: AnyObject {
    func realtimeVoice(_ controller: VoiceController, didReceiveTranscript text: String, isResponse: Bool)
    func realtimeVoiceDidStartSpeaking(_ controller: VoiceController)
    func realtimeVoiceDidStopSpeaking(_ controller: VoiceController)
    func realtimeVoiceDidConnect(_ controller: VoiceController)
    func realtimeVoice(_ controller: VoiceController, didFailWithError error: Error)
    func realtimeVoiceDidDisconnect(_ controller: VoiceController)
    /// Fired when the model requests a tool call. The consumer executes it and
    /// replies via `controller.sendToolResult(callId:output:)`.
    func realtimeVoice(_ controller: VoiceController, didReceiveToolCall name: String, callId: String, arguments: [String: Any])

    /// Live microphone input level in 0...1 (from WebRTC audio stats), delivered on the main
    /// thread ~10×/sec while connected, for a mic level meter. Optional — default no-op below.
    func realtimeVoice(_ controller: VoiceController, didUpdateInputLevel level: Float)

    /// Every event the Realtime API sent over the data channel, as received, on the main
    /// thread, after the kit has handled it (so after any specific callback above that the
    /// same event triggered). Observation only: nothing the consumer does here changes the
    /// kit's behaviour. For app-side metrics (reply latency, tool waits, barge-ins).
    /// Optional — default no-op below.
    func realtimeVoice(_ controller: VoiceController, didReceiveServerEvent event: RealtimeServerEvent)
    /// Something the kit did by itself to keep the assistant talking, or a problem it saw, for the app to log
    /// or count (`RealtimeVoiceNotice`, CONTRACT §6). Main thread. Optional — default no-op below.
    func realtimeVoice(_ controller: VoiceController, didNotice notice: RealtimeVoiceNotice)
    /// The connection is gone and the session with it: ICE failed, or stayed disconnected past
    /// `VoiceConfig.disconnectGraceMs` (CONTRACT §6). Says which, and the ICE state. Once per
    /// connection, on the main thread, just before `didFailWithError` gets `.connectionLost` for the
    /// same loss. The app decides whether to `reconnect()`. Optional — default no-op below.
    func realtimeVoice(_ controller: VoiceController, didLoseConnection loss: RealtimeVoiceConnectionLoss)
}

public extension RealtimeVoiceDelegate {
    // Optional: consumers that don't render a level meter need not implement it.
    func realtimeVoice(_ controller: VoiceController, didUpdateInputLevel level: Float) {}
    // Optional: consumers that don't measure their sessions need not implement it.
    func realtimeVoice(_ controller: VoiceController, didReceiveServerEvent event: RealtimeServerEvent) {}
    // Optional: the kit already acted; the notice is for the app's logs and metrics.
    func realtimeVoice(_ controller: VoiceController, didNotice notice: RealtimeVoiceNotice) {}
    // Optional: `didFailWithError(.connectionLost)` follows with the same news.
    func realtimeVoice(_ controller: VoiceController, didLoseConnection loss: RealtimeVoiceConnectionLoss) {}
}

// MARK: - Connection loss

/// How a connection was lost (CONTRACT §6).
public struct RealtimeVoiceConnectionLoss: Equatable {
    /// Raw values as on the web engine's `closed` event.
    public enum Reason: String {
        /// ICE gave up on the connection.
        case peerFailed = "peer_failed"
        /// ICE stayed disconnected past `VoiceConfig.disconnectGraceMs`.
        case peerDisconnected = "peer_disconnected"
    }
    public let reason: Reason
    /// The ICE connection state at that moment, by its W3C name.
    public let iceState: String

    public init(reason: Reason, iceState: String) {
        self.reason = reason
        self.iceState = iceState
    }
}

// MARK: - Notices

/// Something the kit did by itself to keep the assistant talking, or a problem it saw. The kit has already
/// acted; the app logs or counts it. Same cases on every engine (CONTRACT §6).
public enum RealtimeVoiceNotice: Equatable {
    /// A tool call got no output within `VoiceConfig.toolTimeoutMs`. The kit answered it with an
    /// error, so the assistant says it couldn't get the answer instead of going silent; a later result for
    /// the call is dropped.
    case toolTimedOut(name: String, callId: String, afterMs: Int)
    /// A tool's output was longer than `VoiceConfig.maxToolOutputChars` (UTF-16 units). The kit sent a discard notice instead, so the assistant asks the person to narrow
    /// the request rather than waiting forever on an output the channel would drop. This loses an
    /// answer: log it as an error.
    case toolOutputDiscarded(name: String, callId: String, chars: Int, limit: Int)
    /// `field` ("instructions" or "tools") hasn't appeared in any `session.updated` 10 s after the
    /// session config went out. A warning: on cellular echoes are often late.
    case configEchoLate(field: String)
    /// A late `field` echo arrived after the warning and before the error deadline.
    case configEchoArrivedLate(field: String)
    /// `field` still unconfirmed 45 s after the config went out: the assistant may be running without its
    /// role or its tools. `echoes` of `updatesSent` session updates were acknowledged. An error.
    ///
    case configNotConfirmed(field: String, echoes: Int, updatesSent: Int)
}

// MARK: - Observation

/// One server event from the data channel, undecoded beyond JSON.
public struct RealtimeServerEvent {
    /// The event's `type`, e.g. `input_audio_buffer.speech_stopped`.
    public let type: String
    /// The whole event, as decoded JSON.
    public let payload: [String: Any]
    /// When the kit received it.
    public let receivedAt: Date

    public init(type: String, payload: [String: Any], receivedAt: Date = Date()) {
        self.type = type
        self.payload = payload
        self.receivedAt = receivedAt
    }
}

/// The audio-relevant entries of one WebRTC stats report, numeric values only, keyed by
/// the standard W3C stats field names (`packetsLost`, `jitter`, `currentRoundTripTime`, …).
/// Counters are cumulative since the connection started, as WebRTC reports them; an
/// empty dictionary means the report had no such entry.
public struct RealtimeStatsReport {
    /// `inbound-rtp`, kind audio: the model's voice arriving.
    public let inboundAudio: [String: Double]
    /// `outbound-rtp`, kind audio: the mic going out.
    public let outboundAudio: [String: Double]
    /// `media-source`, kind audio: the local mic track (level, echo return loss).
    public let micSource: [String: Double]
    /// The selected (or nominated) ICE candidate pair that succeeded: round-trip time, bitrate.
    public let candidatePair: [String: Double]
    /// When the report was taken.
    public let takenAt: Date

    public init(inboundAudio: [String: Double] = [:], outboundAudio: [String: Double] = [:],
                micSource: [String: Double] = [:], candidatePair: [String: Double] = [:],
                takenAt: Date = Date()) {
        self.inboundAudio = inboundAudio
        self.outboundAudio = outboundAudio
        self.micSource = micSource
        self.candidatePair = candidatePair
        self.takenAt = takenAt
    }
}

// MARK: - Token provider

/// Supplies a short-lived OpenAI Realtime ephemeral token (must start with "ek_").
/// Implement against your own backend + auth — the kit stays auth-agnostic.
public protocol EphemeralTokenProvider: AnyObject {
    func ephemeralToken() async throws -> String
    /// Optional: the Realtime "calls" URL the session mint returned, so the SDP offer
    /// posts to the correct endpoint (OpenAI, or an Azure failover that is a drop-in for
    /// the same paths). Read AFTER `ephemeralToken()`. Defaults to OpenAI when nil.
    var realtimeCallsUrl: String? { get }
    /// Optional realtime model id from the mint (informational).
    var model: String? { get }
    /// Optional input-transcription model the mint chose. Read AFTER `ephemeralToken()`;
    /// when set it replaces `VoiceConfig.transcriptionModel` for that session.
    var transcriptionModel: String? { get }
}

public extension EphemeralTokenProvider {
    var realtimeCallsUrl: String? { nil }
    var model: String? { nil }
    var transcriptionModel: String? { nil }
}

// MARK: - Configuration

public struct VoiceConfig {
    /// System instructions for the session (the "prompt"). Often fetched from the
    /// backend alongside `tools` so the agent's behavior can change without a release.
    public var instructions: String
    /// Tool JSON schemas, passed straight into `session.update`. Kept as untyped
    /// dictionaries because they originate as server JSON. nil = no tools.
    public var tools: [[String: Any]]?
    /// Read-only mode disables mic input, turn detection, and tools (e.g. TTS-only).
    public var readOnlyMode: Bool

    // Voice activity detection (server VAD)
    public var vadThreshold: Double
    public var vadSilenceDurationMs: Int
    public var vadPrefixPaddingMs: Int

    // Transcription
    public var transcriptionModel: String
    /// nil or empty: not sent (the model detects the language).
    public var transcriptionLanguage: String?
    /// What the transcriber should expect (people and place names), sent as the
    /// transcription `prompt` (OpenAI's limit is 1,024 characters; over it the whole
    /// session.update is refused). nil or empty: none. See `updateTranscription(prompt:keywords:)`.
    public var transcriptionPrompt: String?
    /// Names to spell exactly, sent as the transcription `keywords`, only to a model that takes
    /// them (`transcriptionModelTakesKeywords`; the gpt-4o and whisper models refuse the field).
    public var transcriptionKeywords: [String]?

    /// How long a tool call may go without output before the kit answers it with an error
    /// (`RealtimeVoiceNotice.toolTimedOut`). Default 30 s. 0 or less: no timeout.
    public var toolTimeoutMs: Int
    /// What the assistant is handed when a tool times out (JSON text).
    public var toolTimeoutOutput: String
    /// The longest tool output sent as is, in UTF-16 units; longer is replaced by a discard
    /// notice (`RealtimeVoiceNotice.toolOutputDiscarded`). Default 50,000.
    public var maxToolOutputChars: Int
    /// How long each network step of `connect()` may take: the token mint, then the SDP exchange
    /// with the calls URL, answer body included. Past it the step is cancelled and `connect()`
    /// throws `RealtimeVoiceConnectTimeout`. 0 or less: no limit. Default 20,000 (CONTRACT §6).
    public var connectTimeoutMs: Int
    /// How long ICE may stay disconnected before the session ends
    /// (`RealtimeVoiceConnectionLoss.Reason.peerDisconnected`). A brief drop (a network handoff)
    /// recovers by itself and ends nothing. 0 or less: only a failed connection ends it.
    /// Default 15,000 (CONTRACT §6).
    public var disconnectGraceMs: Int

    /// Prefix wrapped around `speak(_:)` text so session-level instructions stay
    /// active (vs. overriding them via response.instructions). App-neutral default.
    public var systemSpeakDirectivePrefix: String

    public init(
        instructions: String,
        tools: [[String: Any]]? = nil,
        readOnlyMode: Bool = false,
        vadThreshold: Double = 0.75,
        vadSilenceDurationMs: Int = 2000,
        vadPrefixPaddingMs: Int = 300,
        transcriptionModel: String = "whisper-1",
        transcriptionLanguage: String? = "en",
        transcriptionPrompt: String? = nil,
        transcriptionKeywords: [String]? = nil,
        toolTimeoutMs: Int = 30_000,
        maxToolOutputChars: Int = 50_000,
        connectTimeoutMs: Int = 20_000,
        disconnectGraceMs: Int = 15_000,
        toolTimeoutOutput: String = VoiceConfig.defaultToolTimeoutOutput,
        systemSpeakDirectivePrefix: String = "[System directive — not from the user] Say this to the user naturally: "
    ) {
        self.instructions = instructions
        self.tools = tools
        self.readOnlyMode = readOnlyMode
        self.vadThreshold = vadThreshold
        self.vadSilenceDurationMs = vadSilenceDurationMs
        self.vadPrefixPaddingMs = vadPrefixPaddingMs
        self.transcriptionModel = transcriptionModel
        self.transcriptionLanguage = transcriptionLanguage
        self.transcriptionPrompt = transcriptionPrompt
        self.transcriptionKeywords = transcriptionKeywords
        self.toolTimeoutMs = toolTimeoutMs
        self.maxToolOutputChars = maxToolOutputChars
        self.connectTimeoutMs = connectTimeoutMs
        self.disconnectGraceMs = disconnectGraceMs
        self.toolTimeoutOutput = toolTimeoutOutput
        self.systemSpeakDirectivePrefix = systemSpeakDirectivePrefix
    }
}

public extension VoiceConfig {
    /// Default for `toolTimeoutOutput`.
    static let defaultToolTimeoutOutput = #"{"error":"Tool execution failed"}"#
    /// Whether a transcription model takes `keywords`.
    static func transcriptionModelTakesKeywords(_ model: String) -> Bool {
        model.hasPrefix("gpt-live-transcribe") || model.hasPrefix("gpt-transcribe")
    }
}

// MARK: - Errors

/// An event larger than the data channel's negotiated message limit. The
/// channel cannot carry it, so it is refused rather than handed to WebRTC to
/// drop silently — a dropped `session.update` leaves the model running with no
/// instructions at all. A struct, not a `RealtimeVoiceError` case, so adding it
/// does not break a consumer's exhaustive switch.
public struct RealtimeVoiceMessageTooLarge: Error, LocalizedError {
    public let eventType: String
    public let bytes: Int
    public let limit: Int

    public var errorDescription: String? {
        "Voice setup was too large to send (\(bytes) bytes; the connection carries \(limit))"
    }
}

/// A step of `connect()`, named as on the web engine. `session` (the token mint,
/// `EphemeralTokenProvider.ephemeralToken()`) and `answer` (the SDP exchange with the calls URL)
/// are the network steps, the only ones that can time out.
public enum RealtimeVoiceConnectStep: String {
    /// Creating the peer connection.
    case peer
    /// Opening the mic track.
    case mic
    /// Creating the SDP offer.
    case offer
    case session
    case answer
    /// Applying the SDP answer.
    case remoteDescription = "remote_description"
}

/// Why the last `connect()` failed (`VoiceController.connectFailure`, CONTRACT §6).
public struct RealtimeVoiceConnectFailure {
    public let step: RealtimeVoiceConnectStep
    /// What `connect()` threw.
    public let error: Error
    /// The calls endpoint's host, when the `answer` step failed.
    public let host: String?
    /// The calls endpoint's HTTP status, when it answered outside 2xx.
    public let httpStatus: Int?
    /// The step ran past `VoiceConfig.connectTimeoutMs`.
    public var timedOut: Bool { error is RealtimeVoiceConnectTimeout }

    init(step: RealtimeVoiceConnectStep, error: Error, callsUrl: String) {
        self.step = step
        self.error = error
        guard step == .answer else { host = nil; httpStatus = nil; return }
        let url = URLComponents(string: callsUrl)
        host = url?.host.map { name in url?.port.map { "\(name):\($0)" } ?? name } ?? callsUrl
        if case .openAIConnectionFailedWithDetails(let status, _)? = error as? RealtimeVoiceError {
            httpStatus = status
        } else {
            httpStatus = nil
        }
    }
}

/// A connect step got no answer within `VoiceConfig.connectTimeoutMs`; `connect()` throws it after
/// cancelling the step and closing the peer connection. A struct, not a `RealtimeVoiceError` case,
/// so adding it does not break a consumer's exhaustive switch.
public struct RealtimeVoiceConnectTimeout: Error, LocalizedError, Equatable {
    public let step: RealtimeVoiceConnectStep
    public let afterMs: Int

    public var errorDescription: String? {
        "Voice connect step \"\(step.rawValue)\" got no answer within \(afterMs) ms"
    }
}

public enum RealtimeVoiceError: Error, LocalizedError {
    case noSessionToken
    case peerConnectionFailed
    case openAIConnectionFailed
    case openAIConnectionFailedWithDetails(status: Int, message: String)
    case invalidSDP
    case connectionLost

    public var errorDescription: String? {
        switch self {
        case .noSessionToken:
            return "Failed to get session token"
        case .peerConnectionFailed:
            return "Failed to create peer connection"
        case .openAIConnectionFailed:
            return "Failed to connect to voice service"
        case .openAIConnectionFailedWithDetails(let status, let message):
            return "Voice service error (HTTP \(status)): \(message)"
        case .invalidSDP:
            return "Invalid session description"
        case .connectionLost:
            return "Voice connection lost"
        }
    }
}
