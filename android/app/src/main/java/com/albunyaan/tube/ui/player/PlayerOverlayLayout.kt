package com.albunyaan.tube.ui.player

import android.annotation.SuppressLint
import android.content.Context
import android.util.AttributeSet
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.widget.FrameLayout
import androidx.core.view.doOnNextLayout
import com.albunyaan.tube.R
import com.albunyaan.tube.ui.utils.isTablet
import kotlin.math.abs
import kotlin.math.hypot

/**
 * Hosts the player above the tabs. Expanded, a downward drag on the video shrinks it toward the end corner; on release
 * [onRelease] gets [MiniDrag]'s decision and the view springs back into place. The mini window follows the finger
 * anywhere; on release [onMiniRelease] gets the corner it was thrown to (null: off the side, closed) and it glides there.
 */
class PlayerOverlayLayout @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) :
    FrameLayout(context, attrs) {

    var mode = NowPlaying.Mode.NONE
        set(value) {
            // New bounds are coming: drop any drag offset so the layout change starts from rest.
            if (field != value) {
                animate().cancel()
                translationX = 0f
                translationY = 0f
                scaleX = 1f
                scaleY = 1f
                dragging = false
            }
            field = value
        }
    var dragEnabled = true
    var onRelease: (MiniDrag.Outcome) -> Unit = {}
    /** Lays the mini window out in the given corner, or closes it (null). */
    var onMiniRelease: (NowPlaying.MiniCorner?) -> Unit = {}

    /** Width of the mini window: fixed on tablets, 45% of the shell's short edge on phones (the same size turned). */
    val miniWidth: Int
        get() = if (context.isTablet()) resources.getDimensionPixelSize(R.dimen.mini_player_width_tablet)
        else (parent as? View)?.let { minOf(it.width, it.height) * 45 / 100 } ?: 0

    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private val fling = 1000 * resources.displayMetrics.density
    private var downX = 0f
    private var downY = 0f
    private var downOnVideo = false
    private var dragging = false
    /** The mini window's offset when the finger came down: mid-glide, not 0. */
    private var grabX = 0f
    private var grabY = 0f
    private var velocity: VelocityTracker? = null

    override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> start(ev)
            MotionEvent.ACTION_MOVE -> {
                track(ev)
                dragging = beginsDrag(ev)
            }
            // A tap (a child's) that caught the mini window mid-glide: it glides on to its corner.
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (translationX != 0f || translationY != 0f) springBack()
        }
        return dragging
    }

    // A drag is not a click; taps reach the children. Consuming everything keeps touches off the tabs underneath.
    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(ev: MotionEvent): Boolean {
        val dx = ev.rawX - downX
        val dy = ev.rawY - downY
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> start(ev)
            MotionEvent.ACTION_MOVE -> {
                track(ev)
                if (!dragging) dragging = beginsDrag(ev)
                if (dragging) follow(dx, dy)
            }
            MotionEvent.ACTION_UP -> {
                track(ev)
                if (dragging) release(dy) else if (translationX != 0f || translationY != 0f) springBack() // a tap mid-glide
            }
            MotionEvent.ACTION_CANCEL -> if (dragging || translationX != 0f || translationY != 0f) springBack()
        }
        return true
    }

    private fun start(ev: MotionEvent) {
        // Caught mid-glide, the mini window stays under the finger: a drag carries on from where it is (a tap glides on).
        if (mode == NowPlaying.Mode.MINIMIZED) animate().cancel()
        grabX = translationX
        grabY = translationY
        downX = ev.rawX
        downY = ev.rawY
        downOnVideo = findViewById<View>(R.id.playerContainer)?.let { video ->
            val at = IntArray(2).also(video::getLocationOnScreen)
            ev.rawX >= at[0] && ev.rawX < at[0] + video.width && ev.rawY >= at[1] && ev.rawY < at[1] + video.height
        } == true
        dragging = false
        velocity?.recycle()
        velocity = VelocityTracker.obtain()
        track(ev)
    }

    // Screen coordinates: the view itself moves under the finger.
    private fun track(ev: MotionEvent) {
        val screen = MotionEvent.obtain(ev).apply { setLocation(ev.rawX, ev.rawY) }
        velocity?.addMovement(screen)
        screen.recycle()
    }

    private fun beginsDrag(ev: MotionEvent): Boolean {
        if (!dragEnabled) return false
        val dx = ev.rawX - downX
        val dy = ev.rawY - downY
        return when (mode) {
            NowPlaying.Mode.EXPANDED -> downOnVideo && dy > slop && abs(dy) > abs(dx)
            NowPlaying.Mode.MINIMIZED -> hypot(dx, dy) > slop
            NowPlaying.Mode.NONE -> false
        }
    }

    private fun travel() = height - miniWidth * 9f / 16f

    private fun follow(dx: Float, dy: Float) {
        if (mode == NowPlaying.Mode.MINIMIZED) {
            translationX = grabX + dx
            translationY = grabY + dy
            return
        }
        // Shrink linearly toward the mini width as the finger travels; the top end corner stays under the finger.
        val down = dy.coerceAtLeast(0f)
        val scale = 1f - (1f - miniWidth.toFloat() / width) * (down / travel()).coerceIn(0f, 1f)
        pivotX = if (layoutDirection == LAYOUT_DIRECTION_RTL) 0f else width.toFloat()
        pivotY = 0f
        translationY = down
        scaleX = scale
        scaleY = scale
    }

    private fun release(dy: Float) {
        val tracker = velocity ?: return springBack()
        tracker.computeCurrentVelocity(1000)
        val area = parent as? View
        if (mode != NowPlaying.Mode.MINIMIZED || area == null) {
            onRelease(MiniDrag.expandedRelease(dy, travel(), tracker.yVelocity, fling))
            return springBack()
        }
        val corner = MiniDrag.miniRelease(
            left + translationX + width / 2f, top + translationY + height / 2f, area.width.toFloat(), area.height.toFloat(),
            tracker.xVelocity, tracker.yVelocity, layoutDirection == LAYOUT_DIRECTION_RTL,
        ) ?: return onMiniRelease(null).also { springBack() }
        // Glide from where the finger left it: the new layout moves the view, the offset carries it back, then eases out.
        val fromX = left + translationX
        val fromY = top + translationY
        onMiniRelease(corner)
        doOnNextLayout {
            translationX = fromX - left
            translationY = fromY - top
            springBack()
        }
    }

    private fun springBack() {
        dragging = false
        animate().translationX(0f).translationY(0f).scaleX(1f).scaleY(1f)
    }

    override fun onDetachedFromWindow() {
        velocity?.recycle()
        velocity = null
        super.onDetachedFromWindow()
    }
}
