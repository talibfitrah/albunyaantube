package com.albunyaan.tube.ui.utils

import android.content.Context
import android.os.Bundle
import android.view.View
import android.view.ViewTreeObserver
import androidx.core.view.doOnLayout
import androidx.core.view.doOnNextLayout
import androidx.core.view.isVisible
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.R
import com.google.android.material.appbar.AppBarLayout
import com.google.android.material.chip.Chip

/**
 * Extension functions for views and responsive layout calculations.
 * Supports adaptive UI for phones, tablets, and TV boxes.
 */

/**
 * Calculate optimal grid span count based on screen width.
 *
 * This function dynamically determines how many columns should be shown in a grid
 * based on the available screen width and a minimum item width. This ensures
 * content displays optimally across different device sizes:
 * - Phone (360dp width): 2 columns
 * - 7" Tablet (600dp+ width): 3-4 columns
 * - 10" Tablet/TV (720dp+ width): 4-6 columns
 *
 * @param itemMinWidthDp Minimum width for each grid item in dp (default 160dp)
 * @return Span count (minimum 2, maximum determined by screen width)
 *
 * Example usage:
 * ```kotlin
 * val spanCount = requireContext().calculateGridSpanCount(itemMinWidthDp = 180)
 * layoutManager = GridLayoutManager(requireContext(), spanCount)
 * ```
 */
fun Context.calculateGridSpanCount(itemMinWidthDp: Int = 160): Int {
    val displayMetrics = resources.displayMetrics
    val screenWidthDp = displayMetrics.widthPixels / displayMetrics.density
    val calculatedSpan = (screenWidthDp / itemMinWidthDp).toInt()

    // Ensure minimum of 2 columns, maximum of 8 columns
    return calculatedSpan.coerceIn(2, 8)
}

/**
 * Check if the device is a tablet (screen width >= 600dp).
 *
 * @return true if device is a tablet, false if phone
 */
fun Context.isTablet(): Boolean {
    return resources.getBoolean(com.albunyaan.tube.R.bool.is_tablet)
}

/**
 * Check if the device is a large screen (screen width >= 720dp).
 * Includes large tablets and TV boxes.
 *
 * @return true if device is a large screen, false otherwise
 */
fun Context.isLargeScreen(): Boolean {
    return resources.getBoolean(com.albunyaan.tube.R.bool.is_large_screen)
}

/**
 * Check if two-pane layouts should be used.
 * Two-pane layouts show master-detail views side by side on tablets.
 *
 * @return true if two-pane layout should be used, false otherwise
 */
fun Context.useTwoPaneLayout(): Boolean {
    return resources.getBoolean(com.albunyaan.tube.R.bool.use_two_pane_layout)
}

/**
 * Update a filter Chip to show the active category filter, or hide it when no filter is active.
 * Used by ChannelsFragmentNew, PlaylistsFragmentNew, and VideosFragmentNew.
 */
fun Chip?.updateCategoryFilter(
    categoryId: String?,
    categoryName: String?,
    onClear: () -> Unit
) {
    this ?: return
    if (categoryId.isNullOrEmpty()) {
        visibility = View.GONE
    } else {
        visibility = View.VISIBLE
        text = context.getString(R.string.filtering_by_category, categoryName ?: categoryId)
        setOnCloseIconClickListener { onClear() }
    }
}

/**
 * D-pad focus moves never nested-scroll, so a `scroll|exitUntilCollapsed` header stays expanded on a TV
 * remote and the list under it is off screen. Collapse when focus crosses into [content]; expand when it
 * crosses back into [header]. Touch mode is left alone (a drag already collapses it).
 */
fun AppBarLayout.followDpadFocus(header: View, content: View) = onGlobalFocusChange { old, new ->
    if (new == null || isInTouchMode) return@onGlobalFocusChange
    when {
        header.contains(new) && !header.contains(old) -> setExpanded(true, true)
        content.contains(new) && !content.contains(old) -> setExpanded(false, true)
    }
}

/**
 * A focused control that hides (e.g. auto-hiding player controls) drops remote focus onto the nav rail; keep it on
 * [target]. Android clears focus before refocusing the rail, so that callback's `old` is null: remember the last one.
 * Posted: [target] may hand focus to its own children, which are still mid-hide during this callback.
 */
fun View.keepDpadFocusOn(target: View) {
    var last: View? = null
    onGlobalFocusChange { old, new ->
        val lost = old ?: last
        last = new
        if (!isInTouchMode && lost != null && !lost.isShown && contains(lost) && (new == null || !contains(new))) {
            post { if (isAttachedToWindow && !isInTouchMode && findFocus() == null) target.requestFocus() }
        }
    }
}

/**
 * Opening a screen with a remote leaves focus on the nav rail; move it here unless the user is already in [screen].
 * Once per screen view: replays while it lives (onStart, a second header load) must not pull focus back from where
 * the user went. A rebuilt view (Back from the player) takes it again, landing on the header, not the rail.
 */
fun View.takeDpadFocusFrom(screen: View) {
    if (isInTouchMode || screen.getTag(R.id.dpad_entry_focus_taken) != null) return
    if (screen.findFocus() != null || requestFocus()) screen.setTag(R.id.dpad_entry_focus_taken, true)
}

/** Window-wide focus listener, registered only while this view is attached. */
private fun View.onGlobalFocusChange(listener: ViewTreeObserver.OnGlobalFocusChangeListener) {
    addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
        override fun onViewAttachedToWindow(v: View) = v.viewTreeObserver.addOnGlobalFocusChangeListener(listener)
        override fun onViewDetachedFromWindow(v: View) = v.viewTreeObserver.removeOnGlobalFocusChangeListener(listener)
    })
    if (isAttachedToWindow) viewTreeObserver.addOnGlobalFocusChangeListener(listener)
}

private fun View.contains(view: View?): Boolean = generateSequence<Any>(view) { (it as? View)?.parent }.any { it === this }

/**
 * Remote: the list row that had focus when the screen stopped (a video opened) gets focus again when the screen's view
 * is rebuilt by Back. Keep one per fragment: the fragment outlives its view on the back stack. Rows are remembered by
 * item id ([idAt]: null for a row with no item, e.g. the footer), so a list that changed meanwhile still finds it.
 */
class DpadReturnFocus(private val idAt: (position: Int) -> String?) {
    /** The picked item and which occurrence of it: a playlist may hold a video twice. */
    private var left: Pair<String, Int>? = null
    private var pending: Pair<String, Int>? = null
    /** Rows the list had when the target was last looked for and not found. */
    private var rowsSeen = 0

    /** From onStop. */
    fun remember(list: RecyclerView?) {
        val row = list?.focusedChild?.let { list.getChildAdapterPosition(it) } ?: return run { left = null }
        left = idAt(row)?.let { id -> id to (0 until row).count { idAt(it) == id } }
    }

    /** From onSaveInstanceState: Android may kill the app in the background, and the fragment comes back new. */
    fun save(state: Bundle) {
        state.putString(KEY, left?.first)
        state.putInt(KEY_NTH, left?.second ?: 0)
    }

    /** From onViewCreated. Only a rebuilt view restores; after Home and back the view kept its own focus. */
    fun viewCreated(savedState: Bundle?) {
        pending = left ?: savedState?.getString(KEY)?.let { it to savedState.getInt(KEY_NTH) }
        left = null
        rowsSeen = 0
    }

    /** The user scrolling the list ends the wait: focus is theirs by then. */
    private val dropOnScroll = object : RecyclerView.OnScrollListener() {
        override fun onScrollStateChanged(recyclerView: RecyclerView, newState: Int) {
            if (newState != RecyclerView.SCROLL_STATE_IDLE) pending = null
        }
    }

    /**
     * Once [list] holds its rows again. After process death they come back page by page: while the list is hidden,
     * empty or still growing it waits for its next layout; once it stops growing without the item, it gives up.
     * ponytail: only pages that load on their own count (a cache, autofill); a target deeper than the user has to
     * scroll to focuses nothing. Driving pagination to reach it is the upgrade if that matters.
     */
    fun restore(list: RecyclerView) {
        val target = pending ?: return
        list.removeOnScrollListener(dropOnScroll)
        list.addOnScrollListener(dropOnScroll)
        fun focusRow(position: Int) = list.findViewHolderForAdapterPosition(position)?.itemView?.requestFocus() != null
        list.doOnLayout {
            if (pending !== target) return@doOnLayout
            if (list.isInTouchMode || !list.isAttachedToWindow) return@doOnLayout run { pending = null }
            val (id, nth) = target
            val rows = list.adapter?.itemCount ?: 0
            // ponytail: linear scan of the loaded rows; fine for paged lists of hundreds.
            val position = (0 until rows).filter { idAt(it) == id }.getOrNull(nth)
            if (position == null) {
                if (list.isVisible && idAt(0) != null) { // rows are showing: give up unless more came since last look
                    if (rows <= rowsSeen) return@doOnLayout run { pending = null }
                    rowsSeen = rows
                }
                // Posted: inside a layout callback the list still reads as layout-requested.
                return@doOnLayout list.doOnNextLayout { list.post { restore(list) } }
            }
            pending = null
            if (!focusRow(position)) {
                list.scrollToPosition(position)
                list.doOnNextLayout { if (!list.isInTouchMode) focusRow(position) }
            }
        }
    }

    private companion object {
        const val KEY = "dpad_return_item"
        const val KEY_NTH = "dpad_return_nth"
    }
}
