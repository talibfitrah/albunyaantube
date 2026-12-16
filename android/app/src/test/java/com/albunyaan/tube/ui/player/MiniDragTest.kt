package com.albunyaan.tube.ui.player

import com.albunyaan.tube.ui.player.MiniDrag.Outcome.*
import com.albunyaan.tube.ui.player.NowPlaying.MiniCorner
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MiniDragTest {
    private fun exp(dy: Float, v: Float) = MiniDrag.expandedRelease(dy, 900f, v, 1000f)

    // A 1000 x 2000 area; the release speed counts for 0.15 s.
    private fun mini(x: Float, y: Float, vx: Float = 0f, vy: Float = 0f, rtl: Boolean = false) =
        MiniDrag.miniRelease(x, y, 1000f, 2000f, vx, vy, rtl)

    @Test fun expandedDragPastThirdMinimizes() = assertEquals(MINIMIZE, exp(301f, 0f))
    @Test fun expandedShortDragStays() = assertEquals(STAY, exp(299f, 0f))
    @Test fun downwardFlingMinimizes() = assertEquals(MINIMIZE, exp(50f, 1001f))
    @Test fun upwardFlingNeverMinimizes() = assertEquals(STAY, exp(50f, -2000f))

    @Test fun miniSettlesInTheNearestCorner() {
        assertEquals(MiniCorner(top = true, end = false), mini(200f, 300f))
        assertEquals(MiniCorner(top = true, end = true), mini(800f, 300f))
        assertEquals(MiniCorner(top = false, end = false), mini(200f, 1700f))
        assertEquals(MiniCorner(top = false, end = true), mini(800f, 1700f))
    }

    @Test fun miniGoesWhereItIsThrown() =
        assertEquals(MiniCorner(top = true, end = false), mini(800f, 1700f, vx = -4000f, vy = -8000f))

    /** A hard throw across the screen from the other half crosses to that corner; only the near side's edge closes. */
    @Test fun miniThrownHardAcrossReachesTheFarCorner() =
        assertEquals(MiniCorner(top = false, end = false), mini(800f, 1700f, vx = -8000f)) // 800 - 1200, let go right

    @Test fun miniCornersReadTheLanguagesWay() = assertEquals(MiniCorner(top = false, end = false), mini(800f, 1700f, rtl = true))

    @Test fun miniOffTheSideCloses() {
        assertNull(mini(-1f, 1700f))
        assertNull(mini(1001f, 300f))
        assertNull(mini(800f, 1700f, vx = 1400f)) // flung out: 800 + 210
    }
}
