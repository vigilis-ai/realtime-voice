package ai.vigilis.realtimevoice

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper

/**
 * Android counterpart of the Swift kit's audio session (playAndRecord + voiceChat, default to
 * speaker, allow Bluetooth HFP/A2DP), including what iOS does for free:
 *  - Puts the phone in communication mode and routes voice by [AudioRoutePolicy]: a Bluetooth or
 *    wired headset when one is connected, else the loudspeaker.
 *  - Follows the headset mid-session: one that connects takes over, and when the one in use goes
 *    away voice falls back to the next best (debounced, devices arrive in bursts).
 *  - Holds audio focus for voice communication. A phone call (focus loss, or the call mode on
 *    API 31+) interrupts: [Events.onInterrupted]. When it is over, communication mode and the
 *    route are put back and [Events.onResumed] fires, as iOS resumes after an interruption.
 *
 * Main thread only.
 */
internal class AudioRouting(context: Context) {
    interface Events {
        fun onInterrupted()
        fun onResumed()
    }

    private val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val main = Handler(Looper.getMainLooper())
    private var previousMode = AudioManager.MODE_NORMAL
    private var events: Events? = null
    private var active = false
    private val tracker = InterruptionTracker()
    private var focusRequest: AudioFocusRequest? = null
    private var deviceCallback: AudioDeviceCallback? = null
    private var modeListener: AudioManager.OnModeChangedListener? = null
    private val reroute = Runnable { if (active && !tracker.interrupted) applyRoute() }
    /** Device type in use (API 31+), or SCO on older phones when we started it. */
    private var currentType: Int? = null
    private var scoStarted = false

    fun start(events: Events? = null) {
        this.events = events
        active = true
        tracker.reset()
        previousMode = am.mode
        am.mode = AudioManager.MODE_IN_COMMUNICATION
        applyRoute()
        requestFocus()
        listenForDevices()
        listenForCalls()
    }

    fun stop() {
        active = false
        main.removeCallbacks(reroute)
        deviceCallback?.let { am.unregisterAudioDeviceCallback(it) }
        deviceCallback = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) modeListener?.let { am.removeOnModeChangedListener(it) }
        modeListener = null
        focusRequest?.let { am.abandonAudioFocusRequest(it) }
        focusRequest = null
        clearRoute()
        am.mode = previousMode
        tracker.reset()
        events = null
    }

    val isInterrupted: Boolean get() = tracker.interrupted

    // Routing

    private fun applyRoute() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = am.availableCommunicationDevices
            val type = AudioRoutePolicy.choose(devices.map { it.type }) ?: return
            val device = devices.first { it.type == type }
            if (am.communicationDevice?.type != type) am.setCommunicationDevice(device)
            currentType = type
        } else {
            @Suppress("DEPRECATION")
            run {
                val outputs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).map { it.type }
                val type = AudioRoutePolicy.choose(outputs)
                val bluetooth = type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                if (bluetooth && !scoStarted) { am.startBluetoothSco(); am.isBluetoothScoOn = true; scoStarted = true }
                if (!bluetooth && scoStarted) { am.isBluetoothScoOn = false; am.stopBluetoothSco(); scoStarted = false }
                am.isSpeakerphoneOn = type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                currentType = type
            }
        }
    }

    private fun clearRoute() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) am.clearCommunicationDevice()
        else @Suppress("DEPRECATION") {
            if (scoStarted) { am.isBluetoothScoOn = false; am.stopBluetoothSco(); scoStarted = false }
            am.isSpeakerphoneOn = false
        }
        currentType = null
    }

    private fun listenForDevices() {
        deviceCallback = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) = scheduleReroute()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) = scheduleReroute()
        }.also { am.registerAudioDeviceCallback(it, main) }
    }

    private fun scheduleReroute() {
        main.removeCallbacks(reroute)
        main.postDelayed(reroute, REROUTE_DEBOUNCE_MS)
    }

    // Interruptions

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        main.post { act(tracker.onFocusChange(change)) }
    }

    private fun requestFocus(): Boolean {
        val request = focusRequest ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAcceptsDelayedFocusGain(true)
            .setOnAudioFocusChangeListener(focusListener, main)
            .build()
            .also { focusRequest = it }
        return am.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun listenForCalls() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return // older phones: focus loss covers a call
        modeListener = AudioManager.OnModeChangedListener { mode ->
            main.post { act(tracker.onModeChanged(mode)) }
        }.also { am.addOnModeChangedListener({ main.post(it) }, it) }
    }

    private fun act(action: InterruptionTracker.Action) {
        if (!active) return
        when (action) {
            InterruptionTracker.Action.PAUSE -> {
                main.removeCallbacks(reroute)
                events?.onInterrupted()
            }
            InterruptionTracker.Action.RESUME -> resume()
            InterruptionTracker.Action.NONE -> {
                // The call ended but focus was lost for good (no GAIN comes after a permanent loss):
                // ask again, and resume if the phone gives it back.
                if (tracker.interrupted && !InterruptionTracker.isCallMode(am.mode) && requestFocus()) {
                    act(tracker.onFocusChange(AudioManager.AUDIOFOCUS_GAIN))
                }
            }
        }
    }

    /** The call took communication mode and the route; put both back, then resume. */
    private fun resume() {
        am.mode = AudioManager.MODE_IN_COMMUNICATION
        applyRoute()
        events?.onResumed()
    }

    companion object {
        const val REROUTE_DEBOUNCE_MS = 300L
    }
}
