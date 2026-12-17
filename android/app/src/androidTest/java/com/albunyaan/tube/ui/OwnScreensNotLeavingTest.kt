package com.albunyaan.tube.ui

import android.app.PendingIntent
import android.content.Intent
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import com.albunyaan.tube.HiltTestActivity
import com.albunyaan.tube.util.eventually
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Before Android 12 a screen the app opens itself (a share sheet, Google's consent through a PendingIntent) also brings
 * the leave hint: MainActivity marks it as its own, so a playing video does not float for it.
 */
@HiltAndroidTest
@RunWith(AndroidJUnit4::class)
class OwnScreensNotLeavingTest {
    @get:Rule
    val hiltRule = HiltAndroidRule(this)

    // A screen of the app's own, closed again by the test, so no other window is left behind.
    private fun MainActivity.own() = Intent(this, HiltTestActivity::class.java)

    @Test
    fun aScreenTheAppOpensIsItsOwn() = opens { it.startActivity(it.own()) }

    @Test
    fun aPendingIntentTheAppOpensIsItsOwn() = opens { activity ->
        val pending = PendingIntent.getActivity(activity, 0, activity.own(), PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION") activity.startIntentSenderForResult(pending.intentSender, 1, null, 0, 0, 0, null)
    }

    @Test
    fun aStartThatFailsLeavesNothingOpen() {
        hiltRule.inject()
        ActivityScenario.launch(MainActivity::class.java).use { scenario ->
            scenario.onActivity { activity ->
                val pending = PendingIntent.getActivity(activity, 0, activity.own(), PendingIntent.FLAG_IMMUTABLE).apply { cancel() }
                runCatching { @Suppress("DEPRECATION") activity.startIntentSenderForResult(pending.intentSender, 1, null, 0, 0, 0, null) }
                assertFalse(activity.openingOwnScreen)
            }
        }
    }

    private fun opens(start: (MainActivity) -> Unit) {
        hiltRule.inject()
        ActivityScenario.launch(MainActivity::class.java).use { scenario ->
            // Read before the main thread gets to the pause and its hint.
            scenario.onActivity { start(it); assertTrue("not marked as the app's own", it.openingOwnScreen) }
            eventually(timeoutMs = 10_000) {
                InstrumentationRegistry.getInstrumentation().runOnMainSync {
                    val top = ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED).single()
                    assertTrue(top is HiltTestActivity)
                    top.finish()
                }
            }
            eventually(timeoutMs = 10_000) {
                assertEquals(Lifecycle.State.RESUMED, scenario.state)
                scenario.onActivity { assertFalse("still marked after coming back", it.openingOwnScreen) }
            }
        }
    }
}
