package com.albunyaan.tube.ui.player

import com.albunyaan.tube.ui.player.MiniDrag.Outcome.*
import org.junit.Assert.assertEquals
import org.junit.Test

class MiniDragTest {
    private fun exp(dy: Float, v: Float) = MiniDrag.expandedRelease(dy, 900f, v, 1000f)
    private fun mini(dx: Float, dy: Float, vx: Float = 0f, vy: Float = 0f) =
        MiniDrag.miniRelease(dx, dy, 400f, 225f, vx, vy, 1000f)

    @Test fun expandedDragPastThirdMinimizes() = assertEquals(MINIMIZE, exp(301f, 0f))
    @Test fun expandedShortDragStays() = assertEquals(STAY, exp(299f, 0f))
    @Test fun downwardFlingMinimizes() = assertEquals(MINIMIZE, exp(50f, 1001f))
    @Test fun upwardFlingNeverMinimizes() = assertEquals(STAY, exp(50f, -2000f))
    @Test fun miniUpPastHalfHeightExpands() = assertEquals(EXPAND, mini(0f, -113f))
    @Test fun miniUpwardFlingExpands() = assertEquals(EXPAND, mini(0f, -50f, vy = -1001f))
    @Test fun miniSidewaysPastHalfWidthCloses() = assertEquals(CLOSE, mini(201f, 10f))
    @Test fun miniSidewaysFlingClosesEitherWay() = assertEquals(CLOSE, mini(-30f, 0f, vx = -1001f))
    @Test fun miniSmallMoveStays() = assertEquals(STAY, mini(40f, -40f))
}
