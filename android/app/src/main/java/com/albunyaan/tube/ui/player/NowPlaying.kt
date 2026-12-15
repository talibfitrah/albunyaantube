package com.albunyaan.tube.ui.player

import android.os.Bundle
import android.view.View
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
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

    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()

    private val _miniClearancePx = MutableStateFlow(0)
    /** Height of the mini window while MINIMIZED, else 0. */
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
        _miniClearancePx.value = if (_state.value.mode == Mode.MINIMIZED) storedClearancePx else 0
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
