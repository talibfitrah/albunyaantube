package com.albunyaan.tube.ui

import android.annotation.SuppressLint
import android.content.Intent
import android.os.Bundle
import androidx.navigation.NavController
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** Another app's launch intent loses the extras NavController would open screens from, and nothing else. */
@RunWith(RobolectricTestRunner::class)
@SuppressLint("RestrictedApi")
class DropNavigationExtrasTest {
    @Test
    fun dropsOnlyNavigationsExtras() {
        val intent = Intent(Intent.ACTION_MAIN)
            .putExtra(NavController.KEY_DEEP_LINK_IDS, intArrayOf(1, 2))
            .putExtra(NavController.KEY_DEEP_LINK_ARGS, Bundle())
            .putExtra(NavController.KEY_DEEP_LINK_EXTRAS, Bundle())
            .putExtra("other", 1)
        intent.dropNavigationExtras()
        assertFalse(intent.hasExtra(NavController.KEY_DEEP_LINK_IDS))
        assertFalse(intent.hasExtra(NavController.KEY_DEEP_LINK_ARGS))
        assertFalse(intent.hasExtra(NavController.KEY_DEEP_LINK_EXTRAS))
        assertTrue(intent.hasExtra("other"))
    }
}
