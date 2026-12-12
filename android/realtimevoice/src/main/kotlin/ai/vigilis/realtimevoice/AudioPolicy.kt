package ai.vigilis.realtimevoice

import android.media.AudioDeviceInfo
import android.media.AudioManager

/*
 * The decisions behind the audio routing and interruption handling, as pure functions so they are
 * unit-tested without a phone. AudioRouting applies them to the AudioManager.
 *
 * On iOS the OS does both jobs for the voice session: AVAudioSession (playAndRecord with Bluetooth
 * HFP/A2DP allowed) moves audio to a headset that connects mid-call, and a phone call interrupts the
 * session and resumes it when it ends. Android leaves both to the app.
 */

/** Which device voice should use, by type, from what is connected. */
internal object AudioRoutePolicy {
    /**
     * A headset first (Bluetooth, then wired or USB), else the loudspeaker: a user holds the phone
     * at chest height, not to the ear. Same order on every start and every change.
     */
    val PREFERENCE: List<Int> = listOf(
        AudioDeviceInfo.TYPE_BLE_HEADSET,
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_USB_HEADSET,
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
    )

    /** The preferred device type among [available], or null when none of them is usable. */
    fun choose(available: Collection<Int>): Int? = PREFERENCE.firstOrNull { it in available }

    /**
     * True when the route should change: the best device now differs from the one in use (a
     * headset arrived, or the one in use went away).
     */
    fun shouldReroute(current: Int?, available: Collection<Int>): Boolean {
        val best = choose(available) ?: return false
        return current != best
    }
}

/**
 * Whether another app has the audio: a phone call (the phone's mode) or a loss of audio focus.
 * Feed it every focus change and mode change; it answers what to do. The assistant pauses on the first
 * reason and resumes only when every reason has cleared.
 */
internal class InterruptionTracker {
    enum class Action { PAUSE, RESUME, NONE }

    private var focusLost = false
    private var callActive = false

    val interrupted: Boolean get() = focusLost || callActive

    /** An AudioManager.OnAudioFocusChangeListener value. */
    fun onFocusChange(change: Int): Action = transition {
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> focusLost = true
            AudioManager.AUDIOFOCUS_GAIN, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
            -> focusLost = false
            // Ducking (a navigation prompt, a notification sound) is not worth pausing a user for.
            else -> Unit
        }
    }

    /** The phone's audio mode changed (API 31+ mode listener). */
    fun onModeChanged(mode: Int): Action = transition {
        callActive = isCallMode(mode)
    }

    /** The session ended: forget everything. */
    fun reset() { focusLost = false; callActive = false }

    private inline fun transition(change: () -> Unit): Action {
        val before = interrupted
        change()
        val after = interrupted
        return when {
            !before && after -> Action.PAUSE
            before && !after -> Action.RESUME
            else -> Action.NONE
        }
    }

    companion object {
        /** A cellular call ringing, being screened or in progress. VoIP calls show as focus loss. */
        fun isCallMode(mode: Int): Boolean = mode == AudioManager.MODE_RINGTONE ||
            mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_CALL_SCREENING
    }
}
