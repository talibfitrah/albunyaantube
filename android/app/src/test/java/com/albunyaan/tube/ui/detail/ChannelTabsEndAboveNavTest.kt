package com.albunyaan.tube.ui.detail

import android.content.Context
import android.view.ContextThemeWrapper
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import androidx.test.core.app.ApplicationProvider
import com.albunyaan.tube.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Field bug: a channel tab's last item ended behind the phone's bottom nav (the page runs under it), and so also under
 * the mini window. Each tab's scroller must end a nav height up on a phone; tablets (rail, no bottom nav) keep their own.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ChannelTabsEndAboveNavTest {

    private val tabs = listOf(
        R.layout.fragment_channel_list_tab to R.id.tabRecycler,
        R.layout.fragment_channel_shorts_tab to R.id.shortsRecycler,
        R.layout.fragment_channel_about_tab to R.id.aboutScrollView,
    )

    private fun scroller(layout: Int, id: Int): ViewGroup {
        val context = ContextThemeWrapper(ApplicationProvider.getApplicationContext<Context>(), R.style.Theme_Albunyaan)
        return LayoutInflater.from(context).inflate(layout, null, false).findViewById<View>(id) as ViewGroup
    }

    @Test fun `on a phone every channel tab ends above the bottom nav`() {
        for ((layout, id) in tabs) {
            val s = scroller(layout, id)
            val nav = s.resources.getDimensionPixelSize(R.dimen.bottom_nav_height)
            assertTrue("${s.resources.getResourceEntryName(layout)}: ${s.paddingBottom} < nav $nav", s.paddingBottom >= nav)
            assertFalse(s.clipToPadding)
        }
    }

    @Test @Config(qualifiers = "sw600dp")
    fun `on a tablet the channel tabs keep their own end padding`() {
        val sm = scroller(tabs[0].first, tabs[0].second).resources.getDimensionPixelSize(R.dimen.spacing_sm)
        assertEquals(sm, scroller(tabs[0].first, tabs[0].second).paddingBottom)
        assertEquals(sm, scroller(tabs[1].first, tabs[1].second).paddingBottom)
        assertEquals(0, scroller(tabs[2].first, tabs[2].second).paddingBottom)
    }
}
