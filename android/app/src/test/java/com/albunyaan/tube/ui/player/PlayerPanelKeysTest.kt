package com.albunyaan.tube.ui.player

import android.app.Activity
import android.os.Looper
import android.view.KeyEvent
import android.view.ViewGroup
import androidx.media3.ui.PlayerView
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.time.Duration

/** Remote over the player's error / reconnect panel, where the PlayerView itself holds focus. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class PlayerPanelKeysTest {

    private fun idle(seconds: Long) = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(seconds))

    @Test
    fun theFirstPressOverAPanelIsNotSpentOnShowingControls() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val playerView = PlayerView(activity)
        activity.setContentView(playerView)
        // As PlayerFragment does while a panel is up: the controls behind it can't take focus, so the video holds it.
        playerView.descendantFocusability = ViewGroup.FOCUS_BLOCK_DESCENDANTS
        playerView.isFocusable = true
        playerView.requestFocus()
        idle(1)

        playerView.pinControls(true)
        val up = KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_UP)
        // Pressed at once, while the controls would still be animating in.
        assertFalse("Up must go on to focus search (Fullscreen), not be eaten", playerView.dispatchKeyEvent(up))
        assertTrue(playerView.isControllerFullyVisible)
        idle(10)
        assertFalse("and still after the controls' normal timeout", playerView.dispatchKeyEvent(up))

        playerView.pinControls(false) // the panel went away: the controls hide on their own again
        assertEquals(5000, playerView.controllerShowTimeoutMs)
    }

    @Test
    fun aHideStillAnimatingWhenThePanelComesUpDoesNotTakeTheControlsAway() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val playerView = PlayerView(activity)
        activity.setContentView(playerView)
        playerView.setControllerVisibilityListener(PlayerView.ControllerVisibilityListener { playerView.keepPinned(it) }) // as PlayerFragment
        playerView.showController()
        idle(1)

        playerView.hideController() // the auto-hide after playback starts: it slides out
        playerView.descendantFocusability = ViewGroup.FOCUS_BLOCK_DESCENDANTS // a panel comes up meanwhile
        playerView.isFocusable = true
        playerView.requestFocus()
        playerView.pinControls(true)
        idle(1) // the slide-out ends

        val up = KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_UP)
        assertTrue(playerView.isControllerFullyVisible)
        assertFalse("Up must go on to focus search (Fullscreen), not be eaten", playerView.dispatchKeyEvent(up))
    }
}
