package com.albunyaan.tube.ui

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicReference

/** A share sheet the app opens is not the user leaving it: no leave hint, so a playing video never floats for it. */
@HiltAndroidTest
@RunWith(AndroidJUnit4::class)
class OwnScreensNotLeavingTest {
    @get:Rule
    val hiltRule = HiltAndroidRule(this)

    @Test
    fun aScreenTheAppOpensIsNotTheUserLeaving() {
        hiltRule.inject()
        val started = AtomicReference<Intent>()
        val monitor = object : Instrumentation.ActivityMonitor() { // sees every start, blocks none
            override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
                if (intent.action == Intent.ACTION_CHOOSER) started.set(intent)
                return if (intent.action == Intent.ACTION_CHOOSER) Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null) else null
            }
        }
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.addMonitor(monitor)
        try {
            ActivityScenario.launch(MainActivity::class.java).use { scenario ->
                scenario.onActivity { it.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain"), null)) }
            }
        } finally {
            instrumentation.removeMonitor(monitor)
        }
        val intent = started.get()
        assertNotNull("the chooser never started", intent)
        assertTrue("no FLAG_ACTIVITY_NO_USER_ACTION", intent.flags and Intent.FLAG_ACTIVITY_NO_USER_ACTION != 0)
    }
}
