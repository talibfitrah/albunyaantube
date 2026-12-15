package com.albunyaan.tube.ui.player

import kotlin.math.abs

/** Release decisions for dragging the player between full size and the mini window. */
object MiniDrag {
    enum class Outcome { MINIMIZE, EXPAND, CLOSE, STAY }

    fun expandedRelease(dy: Float, travel: Float, velocityY: Float, fling: Float): Outcome =
        if (dy > travel / 3f || velocityY > fling) Outcome.MINIMIZE else Outcome.STAY

    fun miniRelease(
        dx: Float, dy: Float, width: Float, height: Float,
        velocityX: Float, velocityY: Float, fling: Float,
    ): Outcome = when {
        abs(dx) > abs(dy) && (abs(dx) > width / 2f || abs(velocityX) > fling) -> Outcome.CLOSE
        -dy > height / 2f || velocityY < -fling -> Outcome.EXPAND
        else -> Outcome.STAY
    }
}
