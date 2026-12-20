//
//  PeerWatch.swift
//  RealtimeVoiceKit
//
//  Decides when a connection is gone from its ICE states (CONTRACT §6). One per peer connection.
//  No WebRTC here, so the tests drive it with their own clock.
//

import Foundation

/// `failed` is final. `disconnected` often recovers by itself (a network handoff), so it ends the
/// session only if it lasts the grace. While `connect()` runs it only keeps the state: `connected()`
/// judges it. Reports one loss at most. Safe to call from any thread;
/// `onLost` runs on the caller's thread or the timer's.
final class PeerWatch {
    private let graceMs: Int
    private let afterDelay: (TimeInterval, @escaping () -> Void) -> Void
    private let onLost: (RealtimeVoiceConnectionLoss) -> Void

    private let lock = NSLock()
    private var iceState = "new"
    private var connecting = true
    private var stopped = false
    /// The grace running now, nil when none is. A timer from an earlier one does nothing.
    private var grace: Int?
    private var graces = 0

    init(graceMs: Int, afterDelay: @escaping (TimeInterval, @escaping () -> Void) -> Void,
         onLost: @escaping (RealtimeVoiceConnectionLoss) -> Void) {
        self.graceMs = graceMs
        self.afterDelay = afterDelay
        self.onLost = onLost
    }

    /// The handshake is done. False when ICE has already failed: the connect failed, and nothing is
    /// reported here. A connection now disconnected gets its whole grace from here.
    func connected() -> Bool {
        lock.lock()
        connecting = false
        let state = iceState
        if state == "failed" { stopped = true }
        lock.unlock()
        if state == "disconnected" { iceChanged(state) }
        return state != "failed"
    }

    /// The ICE connection state changed: its W3C name (`connected`, `disconnected`, `failed`, …).
    func iceChanged(_ state: String) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        iceState = state
        guard !connecting else { lock.unlock(); return }
        switch state {
        case "failed":
            stopped = true
            lock.unlock()
            onLost(RealtimeVoiceConnectionLoss(reason: .peerFailed, iceState: state))
        case "disconnected":
            guard graceMs > 0, grace == nil else { lock.unlock(); return }
            graces += 1
            let id = graces
            grace = id
            lock.unlock()
            afterDelay(TimeInterval(graceMs) / 1000) { [weak self] in self?.graceOver(id) }
        case "connected", "completed", "closed":
            grace = nil
            lock.unlock()
        default:
            lock.unlock()
        }
    }

    private func graceOver(_ id: Int) {
        lock.lock()
        guard !stopped, grace == id else { lock.unlock(); return }
        grace = nil
        guard iceState == "disconnected" else { lock.unlock(); return }
        stopped = true
        lock.unlock()
        onLost(RealtimeVoiceConnectionLoss(reason: .peerDisconnected, iceState: "disconnected"))
    }

    /// The connection was closed or replaced: report nothing more.
    func stop() {
        lock.lock()
        stopped = true
        grace = nil
        lock.unlock()
    }
}
