package ai.vigilis.realtimevoice

import android.media.AudioDeviceInfo.TYPE_BLE_HEADSET
import android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO
import android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
import android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
import android.media.AudioDeviceInfo.TYPE_USB_HEADSET
import android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET
import android.media.AudioManager
import ai.vigilis.realtimevoice.InterruptionTracker.Action
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AudioPolicyTest {
    // Routing

    @Test fun `a Bluetooth headset wins over everything`() {
        assertEquals(TYPE_BLUETOOTH_SCO, AudioRoutePolicy.choose(listOf(TYPE_BUILTIN_SPEAKER, TYPE_WIRED_HEADSET, TYPE_BLUETOOTH_SCO)))
        assertEquals(TYPE_BLE_HEADSET, AudioRoutePolicy.choose(listOf(TYPE_BLUETOOTH_SCO, TYPE_BLE_HEADSET)))
    }

    @Test fun `wired then USB then the loudspeaker`() {
        assertEquals(TYPE_WIRED_HEADSET, AudioRoutePolicy.choose(listOf(TYPE_BUILTIN_SPEAKER, TYPE_USB_HEADSET, TYPE_WIRED_HEADSET)))
        assertEquals(TYPE_USB_HEADSET, AudioRoutePolicy.choose(listOf(TYPE_BUILTIN_SPEAKER, TYPE_USB_HEADSET)))
        assertEquals(TYPE_BUILTIN_SPEAKER, AudioRoutePolicy.choose(listOf(TYPE_BUILTIN_EARPIECE, TYPE_BUILTIN_SPEAKER)))
    }

    @Test fun `the earpiece alone is never chosen`() {
        assertNull(AudioRoutePolicy.choose(listOf(TYPE_BUILTIN_EARPIECE)))
        assertNull(AudioRoutePolicy.choose(emptyList()))
    }

    @Test fun `a headset connecting mid-session takes over`() {
        assertTrue(AudioRoutePolicy.shouldReroute(TYPE_BUILTIN_SPEAKER, listOf(TYPE_BUILTIN_SPEAKER, TYPE_BLUETOOTH_SCO)))
    }

    @Test fun `the headset going away falls back to the next best`() {
        val after = listOf(TYPE_BUILTIN_SPEAKER, TYPE_WIRED_HEADSET)
        assertTrue(AudioRoutePolicy.shouldReroute(TYPE_BLUETOOTH_SCO, after))
        assertEquals(TYPE_WIRED_HEADSET, AudioRoutePolicy.choose(after))
    }

    @Test fun `an unrelated device change keeps the route`() {
        assertFalse(AudioRoutePolicy.shouldReroute(TYPE_BLUETOOTH_SCO, listOf(TYPE_BUILTIN_SPEAKER, TYPE_BLUETOOTH_SCO, TYPE_USB_HEADSET)))
        assertFalse(AudioRoutePolicy.shouldReroute(TYPE_BUILTIN_SPEAKER, listOf(TYPE_BUILTIN_EARPIECE)))
    }

    // Interruptions

    @Test fun `a phone call pauses and its end resumes`() {
        val t = InterruptionTracker()
        assertEquals(Action.PAUSE, t.onModeChanged(AudioManager.MODE_RINGTONE))
        assertEquals(Action.NONE, t.onModeChanged(AudioManager.MODE_IN_CALL))
        assertTrue(t.interrupted)
        assertEquals(Action.RESUME, t.onModeChanged(AudioManager.MODE_NORMAL))
        assertFalse(t.interrupted)
    }

    @Test fun `a call that also takes focus resumes only when both are back`() {
        val t = InterruptionTracker()
        assertEquals(Action.PAUSE, t.onFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT))
        assertEquals(Action.NONE, t.onModeChanged(AudioManager.MODE_IN_CALL))
        assertEquals(Action.NONE, t.onModeChanged(AudioManager.MODE_NORMAL))
        assertEquals(Action.RESUME, t.onFocusChange(AudioManager.AUDIOFOCUS_GAIN))
    }

    @Test fun `a VoIP call shows as focus loss`() {
        val t = InterruptionTracker()
        assertEquals(Action.PAUSE, t.onFocusChange(AudioManager.AUDIOFOCUS_LOSS))
        assertEquals(Action.RESUME, t.onFocusChange(AudioManager.AUDIOFOCUS_GAIN))
    }

    @Test fun `ducking is not an interruption`() {
        val t = InterruptionTracker()
        assertEquals(Action.NONE, t.onFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK))
        assertFalse(t.interrupted)
    }

    @Test fun `our own communication mode is not a call`() {
        val t = InterruptionTracker()
        assertEquals(Action.NONE, t.onModeChanged(AudioManager.MODE_IN_COMMUNICATION))
        assertFalse(t.interrupted)
    }

    @Test fun `reset forgets an interruption`() {
        val t = InterruptionTracker()
        t.onModeChanged(AudioManager.MODE_IN_CALL)
        t.reset()
        assertFalse(t.interrupted)
        assertEquals(Action.PAUSE, t.onModeChanged(AudioManager.MODE_IN_CALL))
    }
}
