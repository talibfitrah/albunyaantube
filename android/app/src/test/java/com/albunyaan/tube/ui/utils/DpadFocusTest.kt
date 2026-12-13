package com.albunyaan.tube.ui.utils

import android.app.Activity
import android.os.Looper
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.test.platform.app.InstrumentationRegistry
import com.google.android.material.appbar.AppBarLayout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** TV remote focus on the collapsing detail/player headers (followDpadFocus, takeDpadFocusFrom, keepDpadFocusOn). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class DpadFocusTest {

    class RecordingAppBar(context: android.content.Context) : AppBarLayout(context) {
        val calls = mutableListOf<Boolean>()
        override fun setExpanded(expanded: Boolean, animate: Boolean) { calls += expanded }
    }

    private class Screen(
        val root: LinearLayout, val appBar: RecordingAppBar, val headerButton: Button,
        val content: FrameLayout, val contentButton: Button, val contentButton2: Button, val outside: Button,
    )

    private fun screen(touchMode: Boolean): Screen {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(touchMode)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        activity.setTheme(com.google.android.material.R.style.Theme_MaterialComponents)
        val outside = Button(activity) // stands in for the nav rail
        val header = FrameLayout(activity)
        val headerButton = Button(activity).also { header.addView(it) }
        // AppBarLayout blocks focus on touchscreen devices; the TV has none (leanback only).
        val appBar = RecordingAppBar(activity).also { it.addView(header); it.touchscreenBlocksFocus = false }
        val content = FrameLayout(activity)
        val contentButton = Button(activity).also { content.addView(it) }
        val contentButton2 = Button(activity).also { content.addView(it) }
        val root = LinearLayout(activity).apply { addView(appBar); addView(content) }
        activity.setContentView(LinearLayout(activity).apply { addView(outside); addView(root) })
        appBar.followDpadFocus(header = header, content = content)
        return Screen(root, appBar, headerButton, content, contentButton, contentButton2, outside)
    }

    @Test
    fun remoteFocusCollapsesForContentAndExpandsForHeader() {
        val s = screen(touchMode = false)
        s.contentButton.requestFocus()
        s.contentButton2.requestFocus() // moving within the list doesn't re-trigger
        s.headerButton.requestFocus()
        s.outside.requestFocus() // leaving the screen changes nothing
        assertEquals(listOf(false, true), s.appBar.calls)
    }

    @Test
    fun touchModeLeavesHeaderAlone() {
        val s = screen(touchMode = true)
        s.contentButton.isFocusableInTouchMode = true
        s.contentButton.requestFocus()
        assertEquals(emptyList<Boolean>(), s.appBar.calls)
    }

    @Test
    fun takeDpadFocusOnlyWhenFocusIsOutsideTheScreen() {
        val s = screen(touchMode = false)
        s.outside.requestFocus()
        s.headerButton.takeDpadFocusFrom(s.root)
        assertTrue(s.headerButton.isFocused)

        s.contentButton.requestFocus()
        s.headerButton.takeDpadFocusFrom(s.root)
        assertTrue(s.contentButton.isFocused)

        s.outside.requestFocus() // user went to the rail; a replayed call must not pull focus back
        s.headerButton.takeDpadFocusFrom(s.root)
        assertTrue(s.outside.isFocused)
    }

    @Test
    fun takeDpadFocusDoesNothingInTouchMode() {
        val s = screen(touchMode = true)
        s.headerButton.takeDpadFocusFrom(s.root)
        assertTrue(!s.headerButton.isFocused)
    }

    @Test
    fun hiddenFocusedControlHandsFocusToTargetButDeliberateMovesStay() {
        val s = screen(touchMode = false)
        s.root.keepDpadFocusOn(s.headerButton)

        s.contentButton.requestFocus()
        s.outside.requestFocus() // user walks to the rail on purpose
        assertTrue(s.outside.isFocused)

        s.contentButton.requestFocus()
        s.content.visibility = android.view.View.GONE // e.g. player controls auto-hide
        shadowOf(Looper.getMainLooper()).idle() // the hand-off is posted, after the hide finishes
        assertTrue(s.headerButton.isFocused)
    }

    /** A list of [rows] rows; ids by position come from the test's `current` (a row past it is a footer). */
    private fun list(activity: Activity, rows: Int) = androidx.recyclerview.widget.RecyclerView(activity).apply {
        layoutManager = androidx.recyclerview.widget.LinearLayoutManager(activity)
        adapter = object : androidx.recyclerview.widget.RecyclerView.Adapter<androidx.recyclerview.widget.RecyclerView.ViewHolder>() {
            override fun getItemCount() = rows
            override fun onCreateViewHolder(parent: android.view.ViewGroup, viewType: Int) =
                object : androidx.recyclerview.widget.RecyclerView.ViewHolder(Button(parent.context)) {}
            override fun onBindViewHolder(holder: androidx.recyclerview.widget.RecyclerView.ViewHolder, position: Int) = Unit
        }
    }

    private var current = listOf("a", "b", "c", "d", "e")
    private val returnFocus = DpadReturnFocus { current.getOrNull(it) }

    /** Row [picked] of [before] opens a video; Back rebuilds the view with [after]'s rows. */
    private fun pickThenBack(before: List<String>, picked: Int, after: List<String>, rows: Int = after.size): androidx.recyclerview.widget.RecyclerView {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        current = before
        val first = list(activity, rows = maxOf(before.size, picked + 1))
        activity.setContentView(first)
        shadowOf(Looper.getMainLooper()).idle()
        first.findViewHolderForAdapterPosition(picked)!!.itemView.requestFocus()
        returnFocus.remember(first) // onStop

        current = after
        val rebuilt = list(activity, rows)
        returnFocus.viewCreated(null)
        activity.setContentView(rebuilt)
        returnFocus.restore(rebuilt)
        shadowOf(Looper.getMainLooper()).idle()
        return rebuilt
    }

    private fun androidx.recyclerview.widget.RecyclerView.focusedRow() = focusedChild?.let(::getChildAdapterPosition)

    @Test
    fun backToARebuiltListFocusesTheRowThatWasPicked() {
        val after = pickThenBack(before = current, picked = 2, after = current)
        assertEquals(2, after.focusedRow())

        after.findViewHolderForAdapterPosition(0)!!.itemView.requestFocus()
        returnFocus.restore(after) // used once: a later list update doesn't pull focus back
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, after.focusedRow())
    }

    @Test
    fun aChangedListFocusesThePickedItemWhereverItMoved() {
        val after = pickThenBack(before = listOf("a", "b", "c", "d"), picked = 2, after = listOf("new", "a", "b", "c", "d"))
        assertEquals(3, after.focusedRow())
    }

    @Test
    fun anItemGoneFromTheListFocusesNoOtherRow() {
        val after = pickThenBack(before = listOf("a", "b", "c", "d"), picked = 2, after = listOf("a", "b", "d"))
        assertEquals(null, after.focusedRow())
    }

    @Test
    fun aPickedFooterRowRestoresNothing() {
        // Rows a, b and the footer (Load more) at 2, which has no item.
        val after = pickThenBack(before = listOf("a", "b"), picked = 2, after = listOf("a", "b"), rows = 3)
        assertEquals(null, after.focusedRow())
    }

    @Test
    fun processDeathKeepsThePickedRowUntilTheRowsAreBack() {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val first = list(activity, rows = 5)
        activity.setContentView(first)
        shadowOf(Looper.getMainLooper()).idle()
        first.findViewHolderForAdapterPosition(2)!!.itemView.requestFocus()
        returnFocus.remember(first) // onStop
        val saved = android.os.Bundle().also(returnFocus::save) // onSaveInstanceState; then the process dies

        val reborn = DpadReturnFocus { current.getOrNull(it) } // a new fragment in a new process
        current = emptyList() // its rows are still loading: the list is hidden behind the skeleton
        val rebuilt = list(activity, rows = 5).apply { visibility = android.view.View.GONE }
        reborn.viewCreated(saved)
        activity.setContentView(rebuilt)
        reborn.restore(rebuilt) // onResume, before the rows
        shadowOf(Looper.getMainLooper()).idle()

        current = listOf("a", "b", "c", "d", "e") // loaded
        rebuilt.visibility = android.view.View.VISIBLE
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, rebuilt.focusedRow())
    }

    @Test
    fun aRepeatedItemFocusesTheOccurrenceThatWasPicked() {
        // A playlist may hold the same video twice.
        val after = pickThenBack(before = listOf("a", "b", "a", "c"), picked = 2, after = listOf("a", "b", "a", "c"))
        assertEquals(2, after.focusedRow())
    }

    /** After process death: the picked row "d" (3) is saved, and a new list loads page one ("a", "b") first. */
    private fun rebornOnPageOne(): Pair<DpadReturnFocus, androidx.recyclerview.widget.RecyclerView> {
        InstrumentationRegistry.getInstrumentation().setInTouchMode(false)
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        current = (0 until 40).map { "v$it" }.toMutableList().also { it[3] = "d" }
        val first = growingList(activity)
        activity.setContentView(first)
        shadowOf(Looper.getMainLooper()).idle()
        first.findViewHolderForAdapterPosition(3)!!.itemView.requestFocus()
        returnFocus.remember(first)
        val saved = android.os.Bundle().also(returnFocus::save)

        val reborn = DpadReturnFocus { current.getOrNull(it) }
        current = (0 until 3).map { "v$it" } // page one, without "d"
        val rebuilt = growingList(activity)
        reborn.viewCreated(saved)
        activity.setContentView(rebuilt)
        reborn.restore(rebuilt)
        shadowOf(Looper.getMainLooper()).idle()
        return reborn to rebuilt
    }

    private fun pageTwo(list: androidx.recyclerview.widget.RecyclerView) {
        current = (0 until 40).map { "v$it" }.toMutableList().also { it[3] = "d" }
        list.adapter!!.notifyDataSetChanged()
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test
    fun processDeathFindsThePickedRowOnALaterPage() {
        val (_, rebuilt) = rebornOnPageOne()
        assertEquals(null, rebuilt.focusedRow())
        pageTwo(rebuilt)
        assertEquals(3, rebuilt.focusedRow())
    }

    @Test
    fun aListTheUserScrollsMeanwhileKeepsItsOwnFocus() {
        val (_, rebuilt) = rebornOnPageOne()
        current = (0 until 40).map { "v$it" } // a long page, still without "d"
        rebuilt.adapter!!.notifyDataSetChanged()
        shadowOf(Looper.getMainLooper()).idle()
        rebuilt.smoothScrollBy(0, 200) // the user moves on
        pageTwo(rebuilt)
        assertEquals(null, rebuilt.focusedRow())
    }

    /** A list whose rows follow `current`. */
    private fun growingList(activity: Activity) = androidx.recyclerview.widget.RecyclerView(activity).apply {
        layoutManager = androidx.recyclerview.widget.LinearLayoutManager(activity)
        adapter = object : androidx.recyclerview.widget.RecyclerView.Adapter<androidx.recyclerview.widget.RecyclerView.ViewHolder>() {
            override fun getItemCount() = current.size
            override fun onCreateViewHolder(parent: android.view.ViewGroup, viewType: Int) =
                object : androidx.recyclerview.widget.RecyclerView.ViewHolder(Button(parent.context)) {}
            override fun onBindViewHolder(holder: androidx.recyclerview.widget.RecyclerView.ViewHolder, position: Int) = Unit
        }
    }

    @Test
    fun aRepeatedItemFocusesTheSameOccurrenceAfterTheListShifts() {
        val after = pickThenBack(before = listOf("a", "b", "a"), picked = 2, after = listOf("x", "a", "b", "a"))
        assertEquals(3, after.focusedRow())
    }

    @Test
    fun aTargetNotInAListThatStoppedGrowingIsDropped() {
        val (_, rebuilt) = rebornOnPageOne() // "d" is not on page one
        rebuilt.requestLayout() // a layout without new rows: the list is done growing
        shadowOf(Looper.getMainLooper()).idle()
        pageTwo(rebuilt) // much later, e.g. the user scrolls to load more
        assertEquals(null, rebuilt.focusedRow())
    }
}
