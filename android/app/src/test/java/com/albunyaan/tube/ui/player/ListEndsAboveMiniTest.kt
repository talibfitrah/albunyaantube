package com.albunyaan.tube.ui.player

import android.os.Bundle
import android.os.Looper
import android.view.LayoutInflater
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.core.os.bundleOf
import androidx.fragment.app.Fragment
import androidx.fragment.app.FragmentActivity
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.R
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** A screen under the tabs, through the real fragment callbacks: its vertical list clears the mini window, its row does not. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ListEndsAboveMiniTest {

    class Screen : Fragment() {
        lateinit var list: RecyclerView
        lateinit var row: RecyclerView
        override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?) =
            FrameLayout(requireContext()).apply {
                list = RecyclerView(context).apply { setPadding(0, 0, 0, 10) }
                row = RecyclerView(context).apply { setPadding(0, 0, 0, 7) }
                addView(list)
                addView(row)
            }
        override fun onViewCreated(view: android.view.View, state: Bundle?) {
            list.layoutManager = LinearLayoutManager(requireContext())
            row.layoutManager = LinearLayoutManager(requireContext(), LinearLayoutManager.HORIZONTAL, false)
        }
    }

    @Test fun `a vertical list gains the clearance while the mini shows and gets its own padding back after`() {
        val nowPlaying = NowPlaying()
        val activity = Robolectric.buildActivity(FragmentActivity::class.java).setup().get()
        activity.supportFragmentManager.padListEndsAboveMiniPlayer(nowPlaying)
        val screen = Screen()
        activity.supportFragmentManager.beginTransaction().add(android.R.id.content, screen).commitNow()

        nowPlaying.open(bundleOf("videoId" to "a"))
        nowPlaying.setMiniClearance(300)
        nowPlaying.minimize()
        shadowOf(Looper.getMainLooper()).idle()
        val gap = activity.resources.getDimensionPixelSize(R.dimen.spacing_md)
        assertEquals(10 + 300 + gap, screen.list.paddingBottom)
        assertFalse(screen.list.clipToPadding)
        assertEquals(7, screen.row.paddingBottom)
        assertTrue(screen.row.clipToPadding)

        nowPlaying.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(10, screen.list.paddingBottom)
        assertTrue(screen.list.clipToPadding)
        assertEquals(7, screen.row.paddingBottom)
    }
}
