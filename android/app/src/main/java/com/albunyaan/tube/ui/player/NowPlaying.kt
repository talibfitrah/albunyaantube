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

    fun open(args: Bundle) {
        val cur = _state.value
        // Only a named video or download can be the same one: a playlist play names neither and always opens anew.
        val named = args.getString("videoId") != null || args.getString("downloadId") != null
        val same = named && cur.mode != Mode.NONE && cur.args?.let {
            it.getString("videoId") == args.getString("videoId") &&
                it.getString("downloadId") == args.getString("downloadId")
        } == true
        _state.value = if (same) cur.copy(mode = Mode.EXPANDED)
        else State(Mode.EXPANDED, args, cur.openId + 1)
        publishClearance()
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
