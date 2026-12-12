//
//  AudioSessionManager.swift
//  RealtimeVoiceKit
//
//  Configures AVAudioSession for two-way spoken audio with Bluetooth routing, and
//  surfaces route-change / interruption events.
//
//  Bluetooth headsets (smart glasses included) present as standard Bluetooth audio, so
//  `.allowBluetoothA2DP` / `.allowBluetoothHFP` route the voice to and from them with no
//  vendor SDK.
//
//  NOTE: WebRTC owns the audio session at runtime
//  (RTCAudioSession.useManualAudio + RTCAudioSessionConfiguration.setWebRTC). This
//  manager provides the baseline config + route/interruption observation; WebRTC
//  re-applies its own config on top (with .defaultToSpeaker).
//

import AVFoundation

public final class AudioSessionManager {
    public static let shared = AudioSessionManager()

    private let audioSession = AVAudioSession.sharedInstance()

    public private(set) var isConfigured: Bool = false

    public init() {}

    // MARK: - Configuration

    public func configureForVoiceChat() throws {
        do {
            // Two-way spoken audio with Bluetooth support. .spokenAudio (not .voiceChat)
            // for better output volume. WebRTC overrides these at runtime; this is the baseline.
            try audioSession.setCategory(
                .playAndRecord,
                mode: .spokenAudio,
                options: [
                    .defaultToSpeaker,
                    .allowBluetoothHFP,
                    .allowBluetoothA2DP,
                    .duckOthers,
                    .interruptSpokenAudioAndMixWithOthers
                ]
            )

            try audioSession.setPreferredSampleRate(48000)
            try audioSession.setPreferredIOBufferDuration(0.02) // 20ms buffer

            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            isConfigured = true
            print("[AudioSession] Configured for voice chat (spokenAudio, route: \(currentRoute))")

            setupInterruptionHandling()
            setupRouteChangeHandling()
        } catch {
            print("[AudioSession] Configuration error: \(error.localizedDescription)")
            throw error
        }
    }

    public func deactivate() {
        do {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            isConfigured = false
            print("[AudioSession] Deactivated")
        } catch {
            print("[AudioSession] Deactivation error: \(error.localizedDescription)")
        }
    }

    // MARK: - Audio Route

    public var currentRoute: String {
        audioSession.currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
    }

    public var isUsingBluetooth: Bool {
        audioSession.currentRoute.outputs.contains { output in
            output.portType == .bluetoothA2DP ||
            output.portType == .bluetoothHFP ||
            output.portType == .bluetoothLE
        }
    }

    /// True when audio is routed to Bluetooth, headphones, or any external output
    /// (i.e. not the built-in receiver/speaker) — e.g. a Bluetooth headset.
    public var isUsingExternalOutput: Bool {
        audioSession.currentRoute.outputs.contains { output in
            output.portType == .bluetoothA2DP ||
            output.portType == .bluetoothHFP ||
            output.portType == .bluetoothLE ||
            output.portType == .headphones ||
            output.portType == .carAudio
        }
    }

    // MARK: - Interruption Handling

    private func setupInterruptionHandling() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: audioSession
        )
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            print("[AudioSession] Interruption began")
            NotificationCenter.default.post(name: .realtimeAudioSessionInterrupted, object: nil)
        case .ended:
            print("[AudioSession] Interruption ended")
            if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                if options.contains(.shouldResume) {
                    try? audioSession.setActive(true)
                    NotificationCenter.default.post(name: .realtimeAudioSessionResumed, object: nil)
                }
            }
        @unknown default:
            break
        }
    }

    // MARK: - Route Change Handling

    private func setupRouteChangeHandling() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: audioSession
        )
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            print("[AudioSession] Route changed (\(reason.rawValue)) → \(currentRoute)")
        }

        NotificationCenter.default.post(
            name: .realtimeAudioRouteChanged,
            object: nil,
            userInfo: ["route": currentRoute, "isBluetooth": isUsingBluetooth]
        )
    }
}

// MARK: - Notification Names

public extension Notification.Name {
    static let realtimeAudioSessionInterrupted = Notification.Name("realtimeAudioSessionInterrupted")
    static let realtimeAudioSessionResumed = Notification.Name("realtimeAudioSessionResumed")
    static let realtimeAudioRouteChanged = Notification.Name("realtimeAudioRouteChanged")
}
