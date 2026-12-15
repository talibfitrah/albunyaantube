package com.albunyaan.tube.ui.player

import android.os.Bundle
import android.os.Looper
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.core.os.bundleOf
import androidx.core.widget.NestedScrollView
import androidx.fragment.app.DialogFragment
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

/** [count] rows of 80 px in a 400 px list (5 rows fit), with [bottom] own end padding. */
private fun FrameLayout.list(bottom: Int, count: Int = 0, vertical: Boolean = true) = RecyclerView(context).also {
    it.layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 400)
    it.setPadding(0, 0, 0, bottom)
    it.layoutManager = LinearLayoutManager(context, if (vertical) RecyclerView.VERTICAL else RecyclerView.HORIZONTAL, false)
    it.adapter = Rows(count)
    addView(it)
}

private class Rows(private val count: Int) : RecyclerView.Adapter<RecyclerView.ViewHolder>() {
    override fun getItemCount() = count
    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int) =
        object : RecyclerView.ViewHolder(View(parent.context).apply { layoutParams = RecyclerView.LayoutParams(-1, 80) }) {}
    override fun onBindViewHolder(holder: RecyclerView.ViewHolder, position: Int) = Unit
}

/** Screens under the tabs, through the real fragment callbacks: their vertical lists clear the mini window, nothing else. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ListEndsAboveMiniTest {

    class Screen : Fragment() {
        lateinit var list: RecyclerView
        lateinit var flush: RecyclerView
        lateinit var row: RecyclerView
        lateinit var fits: RecyclerView
        lateinit var overflows: RecyclerView
        lateinit var scroll: NestedScrollView
        lateinit var inScroll: RecyclerView
        val child = Page()
        private val pageId = View.generateViewId()
        override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?) =
            FrameLayout(requireContext()).apply {
                val nav = resources.getDimensionPixelSize(R.dimen.bottom_nav_height)
                val gap = resources.getDimensionPixelSize(R.dimen.spacing_md)
                list = list(10)
                flush = list(nav + gap)
                row = list(7, vertical = false)
                fits = list(0, count = 4)
                overflows = list(0, count = 8)
                inScroll = RecyclerView(context).apply { layoutManager = LinearLayoutManager(context); setPadding(0, 0, 0, 5) }
                scroll = NestedScrollView(context).apply { addView(inScroll) }
                addView(scroll)
                addView(FrameLayout(context).apply { id = pageId })
            }
        override fun onViewCreated(view: View, state: Bundle?) {
            childFragmentManager.beginTransaction().add(pageId, child).commitNow()
        }
    }

    /** A page inside a screen, as a channel tab sits in its ViewPager2. */
    class Page : Fragment() {
        lateinit var list: RecyclerView
        override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?) =
            RecyclerView(requireContext()).apply { layoutManager = LinearLayoutManager(context) }.also { list = it }
    }

    class Sheet : DialogFragment() {
        lateinit var list: RecyclerView
        override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?) =
            RecyclerView(requireContext()).apply { layoutManager = LinearLayoutManager(context) }.also { list = it }
    }

    private val nowPlaying = NowPlaying()
    private val activity = Robolectric.buildActivity(FragmentActivity::class.java).setup().get()
    private val screen = Screen()
    private val sheet = Sheet()
    private val gap get() = activity.resources.getDimensionPixelSize(R.dimen.spacing_md)

    private fun minimize() {
        activity.supportFragmentManager.padListEndsAboveMiniPlayer(nowPlaying)
        activity.supportFragmentManager.beginTransaction().add(android.R.id.content, screen).commitNow()
        sheet.showNow(activity.supportFragmentManager, "sheet")
        nowPlaying.open(bundleOf("videoId" to "a"))
        nowPlaying.setMiniClearance(300)
        nowPlaying.minimize()
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test fun `a vertical list gains the clearance while the mini shows and gets its own padding back after`() {
        minimize()
        assertEquals(10 + 300 + gap, screen.list.paddingBottom)
        assertFalse(screen.list.clipToPadding)

        nowPlaying.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(10, screen.list.paddingBottom)
        assertTrue(screen.list.clipToPadding)
    }

    /** One rule: the last item stops a gap above the mini, however much of that gap the list already keeps above the nav. */
    @Test fun `a list that already keeps a gap above the nav gets no second one`() {
        minimize()
        val nav = activity.resources.getDimensionPixelSize(R.dimen.bottom_nav_height)
        assertEquals(nav + gap + 300, screen.flush.paddingBottom)
    }

    @Test fun `horizontal rows, lists inside a padded scroller and dialogs are untouched, pages are padded`() {
        minimize()
        assertEquals(7, screen.row.paddingBottom)
        assertTrue(screen.row.clipToPadding)
        assertEquals(300 + gap, screen.scroll.paddingBottom)
        assertEquals(5, screen.inScroll.paddingBottom)
        assertEquals(300 + gap, screen.child.list.paddingBottom)
        assertEquals(0, sheet.list.paddingBottom)
    }

    /** Autofill asks this: the mini's room makes a page that fits scrollable, but there is nothing more to scroll to. */
    @Test fun `the mini's room is not more items`() {
        minimize()
        assertTrue(screen.fits.canScrollVertically(1))
        assertFalse(screen.fits.canScrollToMoreItems())
        assertTrue(screen.overflows.canScrollToMoreItems())

        nowPlaying.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(screen.fits.canScrollToMoreItems())
        assertTrue(screen.overflows.canScrollToMoreItems())
    }
}
