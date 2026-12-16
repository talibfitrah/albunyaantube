package com.albunyaan.tube.ui.player

import android.os.Bundle
import androidx.core.os.bundleOf
import com.albunyaan.tube.ui.player.NowPlaying.Mode.*
import com.albunyaan.tube.ui.player.NowPlaying.State
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class NowPlayingTest {
    private val n = NowPlaying()
    private val s get() = n.state.value
    private fun v(id: String): Bundle = bundleOf("videoId" to id)

    @Test fun openExpandsWithFreshId() { n.open(v("a")); assertEquals(EXPANDED, s.mode); assertEquals(1L, s.openId) }
    @Test fun openingAnotherVideoReplaces() { n.open(v("a")); n.minimize(); n.open(v("b")); assertEquals(EXPANDED, s.mode); assertEquals(2L, s.openId); assertEquals("b", s.args!!.getString("videoId")) }
    @Test fun openingTheSameVideoOnlyExpands() { n.open(v("a")); n.minimize(); n.open(v("a")); assertEquals(EXPANDED, s.mode); assertEquals(1L, s.openId) }
    @Test fun sameVideoButDownloadReplaces() { n.open(v("a")); n.open(bundleOf("videoId" to "a", "downloadId" to "d")); assertEquals(2L, s.openId) }
    /** A playlist play names no video (playlistId, targetVideoId, startIndex): each one is a new open. */
    @Test fun aPlayWithNoVideoAlwaysReplaces() { n.open(bundleOf("playlistId" to "p")); n.minimize(); n.open(bundleOf("playlistId" to "q")); assertEquals(EXPANDED, s.mode); assertEquals(2L, s.openId) }
    /** Up next or auto-advance moved the player on: the video it opened with is now a new open, the one playing is not. */
    @Test fun openingTheOriginalAfterThePlayerMovedOnReplaces() { n.open(v("a")); n.playing(1L, "b"); n.minimize(); n.open(v("a")); assertEquals(2L, s.openId) }
    @Test fun openingTheVideoNowPlayingOnlyExpands() { n.open(v("a")); n.playing(1L, "b"); n.minimize(); n.open(v("b")); assertEquals(EXPANDED, s.mode); assertEquals(1L, s.openId) }
    @Test fun aReplacedPlayersReportIsIgnored() { n.open(v("a")); n.open(v("b")); n.playing(1L, "c"); n.open(v("b")); assertEquals(2L, s.openId) }
    @Test fun aDownloadStaysItselfAfterItsReport() { n.open(bundleOf("downloadId" to "d")); n.playing(1L, "x"); n.minimize(); n.open(bundleOf("downloadId" to "d")); assertEquals(1L, s.openId); n.open(v("x")); assertEquals(2L, s.openId) }
    /** The shell builds the player as the state changes, and the player can report at once: the report stands. */
    @Test fun aReportDuringTheOpenStands() {
        val player = CoroutineScope(Dispatchers.Unconfined).launch {
            n.state.distinctUntilChangedBy { it.openId }.collect { if (it.mode != NONE) n.playing(it.openId, "first") }
        }
        n.open(bundleOf("playlistId" to "p")); n.minimize(); n.open(v("first"))
        assertEquals(1L, s.openId)
        player.cancel()
    }
    /** The live context (heartbeat, recovery, report bucket) is part of "the same": opened live, the video opens anew. */
    @Test fun theLiveContextIsPartOfTheSameVideo() {
        fun live() = bundleOf("videoId" to "a", PlayerFragment.ARG_LIVE_CHANNEL_ID to "c", PlayerFragment.ARG_CONTENT_SUBTYPE to "LIVESTREAM")
        n.open(v("a")); n.minimize(); n.open(live())
        assertEquals(2L, s.openId); assertEquals("c", s.args!!.getString(PlayerFragment.ARG_LIVE_CHANNEL_ID))
        n.minimize(); n.open(live())
        assertEquals(EXPANDED, s.mode); assertEquals(2L, s.openId)
        n.open(bundleOf("videoId" to "a", PlayerFragment.ARG_LIVE_LINK to true))
        assertEquals(3L, s.openId)
    }
    @Test fun aTopCornerLeavesNoRoomAtTheListEnd() {
        n.setMiniClearance(300); n.open(v("a")); n.minimize(); assertEquals(300, n.miniClearancePx.value)
        n.miniCorner = NowPlaying.MiniCorner(top = true); assertEquals(0, n.miniClearancePx.value)
        n.miniCorner = NowPlaying.MiniCorner(top = false); assertEquals(300, n.miniClearancePx.value)
        n.expand(); assertEquals(0, n.miniClearancePx.value)
    }
    @Test fun minimizeAndExpandOnlyFromTheOtherMode() { n.minimize(); assertEquals(NONE, s.mode); n.open(v("a")); n.expand(); assertEquals(EXPANDED, s.mode) }
    @Test fun stepAsideMinimizesOnPhone() { n.open(v("a")); assertTrue(n.stepAside(isTv = false)); assertEquals(MINIMIZED, s.mode); assertFalse(n.stepAside(false)) }
    @Test fun stepAsideClosesOnTv() { n.open(v("a")); assertTrue(n.stepAside(isTv = true)); assertEquals(NONE, s.mode) }
    @Test fun closeClearsArgsAndClearance() { n.open(v("a")); n.setMiniClearance(300); n.close(); assertEquals(State(openId = 1L), s); assertEquals(0, n.miniClearancePx.value) }
    @Test fun clearanceIsZeroUnlessMinimized() { n.open(v("a")); n.setMiniClearance(300); assertEquals(0, n.miniClearancePx.value); n.minimize(); assertEquals(300, n.miniClearancePx.value) }
}
