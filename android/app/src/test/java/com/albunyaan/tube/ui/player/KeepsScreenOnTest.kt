package com.albunyaan.tube.ui.player

import androidx.media3.common.Player
import org.junit.Assert.assertEquals
import org.junit.Test

/** The screen stays on while a video plays or stalls to play on (a rebuffer), not when paused, ended or failed. */
class KeepsScreenOnTest {

    @Test fun `on while playing and through a rebuffer, off otherwise`() {
        val states = listOf(Player.STATE_IDLE, Player.STATE_BUFFERING, Player.STATE_READY, Player.STATE_ENDED)
        val on = states.flatMap { s -> listOf(true, false).map { p -> (p to s) to keepsScreenOn(p, s) } }
            .filter { it.second }.map { it.first }
        assertEquals(listOf(true to Player.STATE_BUFFERING, true to Player.STATE_READY), on)
    }
}
