package com.albunyaan.tube.ui.detail

import android.content.Context
import android.view.ContextThemeWrapper
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.ScrollView
import androidx.core.view.children
import androidx.test.core.app.ApplicationProvider
import com.albunyaan.tube.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Field bug: on these tab screens the list runs under the phone's bottom nav, but its last item ended only a few dp up,
 * behind the nav (and so also under the mini window). Each ends at the project's nav clearance, list_padding_bottom_above_nav.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ChannelTabsEndAboveNavTest {

    private fun inflate(layout: Int): View =
        LayoutInflater.from(ContextThemeWrapper(ApplicationProvider.getApplicationContext<Context>(), R.style.Theme_Albunyaan))
            .inflate(layout, null, false)

    private fun firstScrollView(v: View): ScrollView? =
        v as? ScrollView ?: (v as? ViewGroup)?.children?.firstNotNullOfOrNull(::firstScrollView)

    private fun scrollers(): Map<String, ViewGroup> = mapOf(
        "channel list tab" to inflate(R.layout.fragment_channel_list_tab).findViewById(R.id.tabRecycler),
        "channel shorts tab" to inflate(R.layout.fragment_channel_shorts_tab).findViewById(R.id.shortsRecycler),
        "channel about tab" to inflate(R.layout.fragment_channel_about_tab).findViewById(R.id.aboutScrollView),
        "about" to firstScrollView(inflate(R.layout.fragment_about))!!,
    )

    private fun assertEndAboveNav(scrollers: Map<String, ViewGroup>) {
        for ((name, s) in scrollers) {
            assertEquals(name, s.resources.getDimensionPixelSize(R.dimen.list_padding_bottom_above_nav), s.paddingBottom)
            assertFalse(name, s.clipToPadding)
        }
    }

    @Test fun `on a phone these tab lists end above the bottom nav`() = assertEndAboveNav(
        scrollers() + ("suggest" to inflate(R.layout.fragment_suggest_content).findViewById(R.id.results)),
    )

    /** No bottom nav (rail): the token's small tablet spacing. Suggest keeps its own tablet layouts. */
    @Test @Config(qualifiers = "sw600dp")
    fun `on a tablet they keep the small end spacing`() = assertEndAboveNav(scrollers())
}
