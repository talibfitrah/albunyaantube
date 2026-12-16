package com.albunyaan.tube.ui.player

/** Release decisions for dragging the player between full size and the mini window. */
object MiniDrag {
    enum class Outcome { MINIMIZE, STAY }

    /** How far ahead a release throws the mini window: its speed for this long. */
    private const val THROW_SECONDS = 0.15f

    fun expandedRelease(dy: Float, travel: Float, velocityY: Float, fling: Float): Outcome =
        if (dy > travel / 3f || velocityY > fling) Outcome.MINIMIZE else Outcome.STAY

    /**
     * Owner 2026-12-16 (as YouTube's floating player): the mini window goes where it is thrown, to the nearest corner of
     * [areaWidth] x [areaHeight]; thrown past the side edge it is let go beside, it closes (null). Centre and speed in the area's own
     * left-to-right coordinates.
     */
    fun miniRelease(
        centerX: Float, centerY: Float, areaWidth: Float, areaHeight: Float,
        velocityX: Float, velocityY: Float, rtl: Boolean,
    ): NowPlaying.MiniCorner? {
        val x = centerX + velocityX * THROW_SECONDS
        val y = centerY + velocityY * THROW_SECONDS
        // Off the side it was let go on: thrown across from the other half, it only crosses to that side's corner.
        if (x < 0f && centerX < areaWidth / 2f || x > areaWidth && centerX > areaWidth / 2f) return null
        return NowPlaying.MiniCorner(top = y < areaHeight / 2f, end = (x > areaWidth / 2f) != rtl)
    }
}
