package com.albunyaan.tube.ui.shorts

import android.app.Activity
import android.os.Looper
import android.view.KeyEvent
import android.view.LayoutInflater
import android.view.View
import androidx.test.platform.app.InstrumentationRegistry
import com.albunyaan.tube.R
import com.albunyaan.tube.databinding.ItemShortsPageBinding
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers

/** TV remote on a Short (the home TV: sw720dp, RTL Arabic, the nav rail on the right). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], qualifiers = "ar-ldrtl-sw720dp-land")
class ShortsPageDpadTest {

    @Test
    fun theShortTakesFocusUpDownStepAndTheActionColumnIsReachable() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        activity.setTheme(R.style.Theme_Albunyaan)
        val holder = ShortsPageViewHolder(ItemShortsPageBinding.inflate(LayoutInflater.from(activity)))
        activity.setContentView(holder.itemView)
        val video = holder.itemView.findViewById<View>(R.id.shortTapTarget).apply { setOnClickListener {} } // as bind()
        val like = holder.itemView.findViewById<View>(R.id.shortLikeBtn)
        shadowOf(Looper.getMainLooper()).idle()

        val steps = mutableListOf<Int>()
        holder.takeDpadFocus { steps += it; true }
        assertTrue("the Short on screen holds focus, not the nav rail", video.isFocused)

        fun press(view: View, keyCode: Int) = view.dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, keyCode))
        assertTrue(press(video, KeyEvent.KEYCODE_DPAD_DOWN))
        assertTrue(press(video, KeyEvent.KEYCODE_DPAD_UP))
        assertEquals(listOf(1, -1), steps)

        press(video, KeyEvent.KEYCODE_DPAD_LEFT) // RTL: the action column is on the left, the rail on the right
        assertTrue(like.isFocused)
        assertSame("from the column, Right goes back to the Short", video, like.focusSearch(View.FOCUS_RIGHT))
    }

    @Test
    fun aShortBoundInTouchModeStillStepsOnceTheRemoteTakesOver() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(true)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        activity.setTheme(R.style.Theme_Albunyaan)
        val holder = ShortsPageViewHolder(ItemShortsPageBinding.inflate(LayoutInflater.from(activity)))
        activity.setContentView(holder.itemView)
        val video = holder.itemView.findViewById<View>(R.id.shortTapTarget).apply { setOnClickListener {} }
        shadowOf(Looper.getMainLooper()).idle()

        val steps = mutableListOf<Int>()
        holder.takeDpadFocus { steps += it; true }
        assertFalse("touch leaves focus alone", video.isFocused)

        // A remote or keyboard takes over: the window leaves touch mode as on a real key press.
        ReflectionHelpers.callInstanceMethod<Any>(video.rootView.parent, "ensureTouchModeLocally",
            ReflectionHelpers.ClassParameter.from(Boolean::class.javaPrimitiveType, false))
        assertFalse(video.isInTouchMode)
        assertTrue(video.requestFocus())
        // Through the window, as a real press: the activity hands it down the focused chain.
        assertTrue(activity.dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_DOWN)))
        assertEquals(listOf(1), steps)
    }

    @Test
    fun upAndDownWithNowhereToStepGoOnToFocusSearch() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        activity.setTheme(R.style.Theme_Albunyaan)
        val holder = ShortsPageViewHolder(ItemShortsPageBinding.inflate(LayoutInflater.from(activity)))
        activity.setContentView(holder.itemView)
        val video = holder.itemView.findViewById<View>(R.id.shortTapTarget).apply { setOnClickListener {} }
        shadowOf(Looper.getMainLooper()).idle()

        holder.takeDpadFocus { false } // a lone Short, or either end of the queue
        assertFalse(video.dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_DOWN)))
        assertFalse(video.dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DPAD_UP)))
    }
}
