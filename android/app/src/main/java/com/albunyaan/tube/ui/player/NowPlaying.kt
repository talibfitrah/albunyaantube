package com.albunyaan.tube.ui.player

import android.os.Bundle
import android.view.View
import android.view.ViewGroup
import android.widget.ScrollView
import androidx.core.view.children
import androidx.core.widget.NestedScrollView
import androidx.fragment.app.DialogFragment
import androidx.fragment.app.Fragment
import androidx.fragment.app.FragmentManager
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.R
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import javax.inject.Inject
import javax.inject.Singleton

/** What the player is doing right now, shared by the shell that hosts it and the screens under it. */
@Singleton
class NowPlaying @Inject constructor() {
    enum class Mode { NONE, EXPANDED, MINIMIZED }

    data class State(val mode: Mode = Mode.NONE, val args: Bundle? = null, val openId: Long = 0L)

    /** A corner of the screen, start and end as the language reads. */
    data class MiniCorner(val top: Boolean = false, val end: Boolean = true)

    /** Where the mini window rests: bottom end at first, then wherever the user last dragged it ([MiniDrag]). */
    var miniCorner = MiniCorner()
        set(value) {
            field = value
            publishClearance()
        }

    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()

    private val _miniClearancePx = MutableStateFlow(0)
    /** Height of the mini window while MINIMIZED in a bottom corner, else 0. */
    val miniClearancePx: StateFlow<Int> = _miniClearancePx.asStateFlow()
    private var storedClearancePx = 0

    /** The video the open player is on: the one it opened with, until it reports another (Up next, auto-advance). */
    private var playingVideoId: String? = null

    fun open(args: Bundle) {
        val cur = _state.value
        val videoId = args.getString("videoId")
        val downloadId = args.getString(PlayerFragment.ARG_DOWNLOAD_ID)
        // A download is the same only as itself, a video only as the one playing now (not a download of it) in the
        // same live context (a live open sets up its heartbeat, recovery and report bucket). A playlist play names
        // neither and always opens anew.
        val same = cur.mode != Mode.NONE && when {
            downloadId != null -> downloadId == cur.args?.getString(PlayerFragment.ARG_DOWNLOAD_ID)
            videoId != null -> videoId == playingVideoId && cur.args?.getString(PlayerFragment.ARG_DOWNLOAD_ID) == null &&
                args.liveContext() == cur.args.liveContext()
            else -> false
        }
        if (same) {
            _state.value = cur.copy(mode = Mode.EXPANDED)
        } else {
            // First: the new state can build the player at once, and its report must not be overwritten.
            playingVideoId = videoId
            _state.value = State(Mode.EXPANDED, args, cur.openId + 1)
        }
        publishClearance()
    }

    /** The player of open [openId] moved on to [videoId]. A replaced player's late report changes nothing. */
    fun playing(openId: Long, videoId: String) {
        if (openId == _state.value.openId && _state.value.mode != Mode.NONE) playingVideoId = videoId
    }

    fun minimize() = move(Mode.EXPANDED, Mode.MINIMIZED)

    fun expand() = move(Mode.MINIMIZED, Mode.EXPANDED)

    fun close() {
        _state.value = State(openId = _state.value.openId)
        publishClearance()
    }

    /** Another screen needs the stage: shrink the player, or drop it on TV. True if the state changed. */
    fun stepAside(isTv: Boolean): Boolean {
        if (_state.value.mode != Mode.EXPANDED) return false
        if (isTv) close() else minimize()
        return true
    }

    fun setMiniClearance(px: Int) {
        storedClearancePx = px
        publishClearance()
    }

    private fun Bundle?.liveContext() = Triple(
        this?.getString(PlayerFragment.ARG_LIVE_CHANNEL_ID),
        this?.getBoolean(PlayerFragment.ARG_LIVE_LINK) == true,
        this?.getString(PlayerFragment.ARG_CONTENT_SUBTYPE),
    )

    private fun move(from: Mode, to: Mode) {
        if (_state.value.mode != from) return
        _state.value = _state.value.copy(mode = to)
        publishClearance()
    }

    private fun publishClearance() {
        _miniClearancePx.value = if (_state.value.mode == Mode.MINIMIZED && !miniCorner.top) storedClearancePx else 0
    }

    companion object {
        const val KEY_OPEN_ID = "nowPlayingOpenId"
    }
}

/** Keeps this view above the mini window while one is showing. */
fun View.liftAboveMiniPlayer(owner: LifecycleOwner, nowPlaying: NowPlaying) {
    owner.lifecycleScope.launch {
        owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
            nowPlaying.miniClearancePx.collect { animate().translationY(-it.toFloat()) }
        }
    }
}

/**
 * While the mini window shows, every vertical list on the screens under this manager (and their pages) gets the room it
 * takes as extra bottom padding, so its last item scrolls clear of it, as in the YouTube app. Dialogs have their own window.
 *
 * ponytail: walks each screen's views once it starts and on each clearance change; a list attached later (a
 * LayoutManager set after onViewCreated) waits for the next change. Every tab screen sets it in onViewCreated.
 */
fun FragmentManager.padListEndsAboveMiniPlayer(nowPlaying: NowPlaying): FragmentManager.FragmentLifecycleCallbacks =
    object : FragmentManager.FragmentLifecycleCallbacks() {
        override fun onFragmentViewCreated(fm: FragmentManager, f: Fragment, v: View, savedInstanceState: Bundle?) {
            if (f is DialogFragment) return
            val owner = f.viewLifecycleOwner
            val gap = v.resources.getDimensionPixelSize(R.dimen.spacing_md)
            val nav = v.resources.getDimensionPixelSize(R.dimen.bottom_nav_height)
            owner.lifecycleScope.launch {
                owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                    nowPlaying.miniClearancePx.collect { v.padListEnds(it, gap, nav) }
                }
            }
        }
    }.also { registerFragmentLifecycleCallbacks(it, true) }

/** A padded list's own bottom padding and clipToPadding, given back when the mini window goes. */
private class OwnEnd(val bottom: Int, val clip: Boolean)

/**
 * Adds [clearance] (the mini window's reach above the [nav]) to the bottom padding of the outermost vertical scrollers in
 * this tree, plus what their own padding lacks of a [gap] above the nav; 0 gives back their own. So every last item
 * stops a gap above the window, whether its list ends flush with the nav or already a gap above it.
 */
private fun View.padListEnds(clearance: Int, gap: Int, nav: Int) {
    val vertical = this is ScrollView || this is NestedScrollView ||
        (this is RecyclerView && layoutManager?.canScrollVertically() == true)
    if (!vertical) {
        (this as? ViewGroup)?.children?.forEach { it.padListEnds(clearance, gap, nav) }
        return
    }
    this as ViewGroup
    val own = getTag(R.id.list_end_own_padding) as OwnEnd? ?: if (clearance == 0) return else OwnEnd(paddingBottom, clipToPadding)
    setTag(R.id.list_end_own_padding, if (clearance == 0) null else own)
    val room = if (clearance == 0) 0 else clearance + gap - (own.bottom - nav).coerceIn(0, gap)
    setPaddingRelative(paddingStart, paddingTop, paddingEnd, own.bottom + room)
    clipToPadding = own.clip && clearance == 0
}

/**
 * Whether this list can scroll down to items not yet in view: what autofill asks before loading the next page. Unlike
 * canScrollVertically(1) it does not count the mini window's room, which holds no items; otherwise a page that fits would
 * not load the next while the window shows, nor after it closes (nothing re-asks then).
 */
fun RecyclerView.canScrollToMoreItems(): Boolean {
    val own = getTag(R.id.list_end_own_padding) as OwnEnd? ?: return canScrollVertically(1)
    val lm = layoutManager ?: return false
    if (lm.itemCount == 0) return false
    val last = lm.findViewByPosition(lm.itemCount - 1) ?: return true
    return lm.getDecoratedBottom(last) + (last.layoutParams as RecyclerView.LayoutParams).bottomMargin > height - own.bottom
}
