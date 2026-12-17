package com.albunyaan.tube.ui

import android.os.Bundle
import android.transition.ChangeBounds
import android.transition.TransitionManager
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import androidx.core.view.ViewCompat
import androidx.fragment.app.Fragment
import androidx.fragment.app.FragmentManager
import androidx.fragment.app.commitNow
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.navigation.NavController
import androidx.navigation.fragment.NavHostFragment
import androidx.navigation.fragment.findNavController
import androidx.navigation.ui.setupWithNavController
import com.albunyaan.tube.R
import com.albunyaan.tube.ui.player.MiniDrag
import com.albunyaan.tube.ui.player.NowPlaying
import com.albunyaan.tube.ui.player.PlayerFragment
import com.albunyaan.tube.ui.player.PlayerOverlayLayout
import com.albunyaan.tube.ui.player.padListEndsAboveMiniPlayer
import com.albunyaan.tube.util.DeviceConfig
import com.albunyaan.tube.util.NetworkMonitor
import com.google.android.material.bottomnavigation.BottomNavigationView
import com.google.android.material.navigation.NavigationBarView
import androidx.coordinatorlayout.widget.CoordinatorLayout
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.launch
import javax.inject.Inject

@AndroidEntryPoint
class MainShellFragment : Fragment(R.layout.fragment_main_shell) {

    @Inject
    lateinit var networkMonitor: NetworkMonitor

    @Inject
    lateinit var nowPlaying: NowPlaying

    private var navigationView: NavigationBarView? = null
    private var navHostFragment: View? = null
    private var offlineBanner: View? = null
    private var playerOverlay: PlayerOverlayLayout? = null
    /** The remote's focus in the tabs when the player covered them. */
    private var focusUnderPlayer: View? = null
    private var listEnds: FragmentManager.FragmentLifecycleCallbacks? = null

    /**
     * A Short plays in its own player, never beside this one; any other screen the tabs open (a link, a channel tap)
     * gets the stage, so the player steps aside. Not on the first call (the destination already shown), nor for the
     * shell's own move off a Short.
     */
    private var shownDestinationSeen = false
    private var leavingShorts = false
    private val makeWayForTabs = NavController.OnDestinationChangedListener { _, destination, _ ->
        if (!shownDestinationSeen) return@OnDestinationChangedListener
        if (destination.id == R.id.shortsPlayerFragment) nowPlaying.close()
        else if (!leavingShorts) nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))
    }

    /** The tabs' controller: screens under the shell navigate with this, not the one the player sits beside. */
    val tabNavController: NavController
        get() = (childFragmentManager.findFragmentById(R.id.main_shell_nav_host) as NavHostFragment).navController

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // After process death the player comes back with the saved fragments while NowPlaying starts at NONE: drop it
        // now, before it builds a view (which loads the stream and binds the service). A rotation keeps both.
        val stale = childFragmentManager.findFragmentById(R.id.playerOverlay)
        if (stale != null && nowPlaying.state.value.mode == NowPlaying.Mode.NONE) childFragmentManager.commitNow { remove(stale) }
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)

        // Find navigation view by ID (works for both BottomNavigationView and NavigationRailView)
        navigationView = view.findViewById(R.id.mainBottomNav)
        navHostFragment = view.findViewById(R.id.main_shell_nav_host)
        offlineBanner = view.findViewById(R.id.offlineBanner)
        playerOverlay = view.findViewById<PlayerOverlayLayout>(R.id.playerOverlay).apply {
            // Level with the phone's bottom nav, which is later in order and so stays above the player (its tabs stay
            // tappable). Material's style sets the nav's elevation (3dp), not the layout's android:elevation. A rail
            // sits beside the player, never over it.
            (navigationView as? BottomNavigationView)?.let { elevation = it.elevation }
            onRelease = { if (it == MiniDrag.Outcome.MINIMIZE) nowPlaying.minimize() }
            onMiniRelease = { corner ->
                if (corner == null) nowPlaying.close()
                else {
                    nowPlaying.miniCorner = corner
                    layOutPlayer(NowPlaying.Mode.MINIMIZED)
                }
            }
        }
        // The mini window's phone width follows the shell's short edge (first layout, rotation without recreate, resize).
        view.addOnLayoutChangeListener { v, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
            if (right - left != oldRight - oldLeft || bottom - top != oldBottom - oldTop) {
                v.post { layOutPlayer(nowPlaying.state.value.mode) }
            }
        }
        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                nowPlaying.state.collect(::render)
            }
        }

        // Defensive inset listener on the banner itself: the parent CoordinatorLayout's
        // `fitsSystemWindows=true` should dispatch insets here, but if a sibling
        // NavigationBarView's inset listener ever consumes them (Material3 upstream
        // behavior has churned), we would draw the banner under the status bar on
        // Android 15 edge-to-edge. Explicit top-inset padding on the banner itself
        // survives any future dispatch change. Flagged by code-reviewer (I5).
        offlineBanner?.let { banner ->
            ViewCompat.setOnApplyWindowInsetsListener(banner) { v, insets ->
                val sysBars = insets.getInsets(androidx.core.view.WindowInsetsCompat.Type.systemBars())
                v.setPadding(v.paddingLeft, sysBars.top, v.paddingRight, v.paddingBottom)
                insets
            }
        }

        // Observe connectivity and toggle the offline banner. Non-blocking — the banner
        // overlays the top edge so the user can still interact with any content below.
        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                networkMonitor.isOnline.collect { online ->
                    offlineBanner?.visibility = if (online) View.GONE else View.VISIBLE
                    // A mini window in a top corner sits below the banner.
                    if (nowPlaying.state.value.mode == NowPlaying.Mode.MINIMIZED) offlineBanner?.post { layOutPlayer(nowPlaying.state.value.mode) }
                }
            }
        }

        // Prevent Material3's internal WindowInsets listener from adding bottom
        // padding. The parent CoordinatorLayout's fitsSystemWindows="true" already
        // positions the nav view above the system navigation bar; the white strip
        // it leaves behind the (Android-15 transparent) system nav is filled by the
        // shell root's background_gray, not by extending the bar. Without this
        // swallow, Material3 adds ADDITIONAL bottom padding, compressing icons/labels.
        navigationView?.let { nav ->
            ViewCompat.setOnApplyWindowInsetsListener(nav) { _, insets -> insets }
        }

        val navHost = childFragmentManager.findFragmentById(R.id.main_shell_nav_host) as? NavHostFragment
        val navController = navHost?.navController ?: return
        listEnds = navHost.childFragmentManager.padListEndsAboveMiniPlayer(nowPlaying)

        shownDestinationSeen = false
        navController.addOnDestinationChangedListener(makeWayForTabs)
        shownDestinationSeen = true

        // Use setupWithNavController for automatic navigation
        navigationView?.setupWithNavController(navController)

        // Override to handle back stack properly
        navigationView?.setOnItemSelectedListener { item ->
            nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))
            android.util.Log.d("MainShellFragment", "Tab selected: ${item.itemId}, current: ${navController.currentDestination?.id}")

            when {
                // If clicking the same tab, do nothing (let reselected handle it)
                navController.currentDestination?.id == item.itemId -> {
                    android.util.Log.d("MainShellFragment", "Same tab clicked")
                    true
                }
                // Try to pop back stack to the destination
                else -> {
                    val popped = navController.popBackStack(item.itemId, false)
                    android.util.Log.d("MainShellFragment", "Pop to ${item.itemId}: $popped")
                    if (!popped) {
                        // If not in back stack, navigate normally
                        try {
                            android.util.Log.d("MainShellFragment", "Navigating to ${item.itemId}")
                            navController.navigate(item.itemId)
                        } catch (e: Exception) {
                            android.util.Log.e("MainShellFragment", "Navigation failed", e)
                        }
                    }
                    true
                }
            }
        }

        // Re-click same tab to scroll to top OR navigate back if on a sub-screen
        navigationView?.setOnItemReselectedListener { item ->
            nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))
            android.util.Log.d("MainShellFragment", "⚠️ Tab reselected: ${item.itemId}, current dest: ${navController.currentDestination?.id}")

            // If current destination is different from the tab, navigate back to the tab
            if (navController.currentDestination?.id != item.itemId) {
                android.util.Log.d("MainShellFragment", "Navigating back to tab from sub-screen")
                navController.popBackStack(item.itemId, false)
            } else {
                // Same screen, scroll to top
                android.util.Log.e("MainShellFragment", "🔝 SCROLLING TO TOP - Tab reselected while on same screen")
                val currentFragment = navHost.childFragmentManager.primaryNavigationFragment
                val recyclerView = currentFragment?.view?.findViewById<androidx.recyclerview.widget.RecyclerView>(R.id.recyclerView)
                if (recyclerView != null) {
                    android.util.Log.e("MainShellFragment", "Found RecyclerView, scrolling to position 0")
                    recyclerView.smoothScrollToPosition(0)
                } else {
                    android.util.Log.e("MainShellFragment", "RecyclerView not found!")
                }
            }
        }
    }

    override fun onDestroyView() {
        (childFragmentManager.findFragmentById(R.id.main_shell_nav_host) as? NavHostFragment)?.let { host ->
            host.navController.removeOnDestinationChangedListener(makeWayForTabs)
            listEnds?.let { host.childFragmentManager.unregisterFragmentLifecycleCallbacks(it) }
        }
        listEnds = null
        navigationView = null
        navHostFragment = null
        offlineBanner = null
        playerOverlay = null
        focusUnderPlayer = null
        super.onDestroyView()
    }

    /** Back while the player is up: leave fullscreen, else shrink it (close it on TV). False when there is nothing to do. */
    fun handleBack(): Boolean =
        (childFragmentManager.findFragmentById(R.id.playerOverlay) as? PlayerFragment)?.exitFullscreenIfActive() == true ||
            nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))

    private fun render(s: NowPlaying.State) {
        val overlay = playerOverlay ?: return
        // Before the player goes: focus the user moved out of it (to the rail) is theirs, not to be taken back.
        val focusLeftInPlayer = overlay.hasFocus() || overlay.rootView.findFocus() == null
        val current = childFragmentManager.findFragmentById(R.id.playerOverlay)
        if (s.mode == NowPlaying.Mode.NONE) {
            if (current != null) childFragmentManager.commitNow { remove(current) }
            overlay.visibility = View.GONE
        } else {
            if (current == null || current.arguments?.getLong(NowPlaying.KEY_OPEN_ID) != s.openId) {
                // Now, not queued: a pending replace is invisible to findFragmentById, so a close in the same frame
                // would miss it and the player would land in a hidden overlay.
                val args = Bundle(s.args).apply { putLong(NowPlaying.KEY_OPEN_ID, s.openId) }
                childFragmentManager.commitNow { replace(R.id.playerOverlay, PlayerFragment().apply { arguments = args }) }
            }
            overlay.visibility = View.VISIBLE
            // A Short never plays under it (two audio tracks): leave the Shorts player, as opening a Short closes this.
            if (tabNavController.currentDestination?.id == R.id.shortsPlayerFragment) {
                leavingShorts = true
                tabNavController.popBackStack(R.id.shortsPlayerFragment, true)
                leavingShorts = false
            }
        }
        overlay.mode = s.mode
        syncDrag()
        TransitionManager.beginDelayedTransition(requireView() as ViewGroup, ChangeBounds().excludeTarget(R.id.main_shell_nav_host, true))
        layOutPlayer(s.mode)
        coverTabs(s.mode == NowPlaying.Mode.EXPANDED, focusLeftInPlayer)
    }

    /**
     * Expanded, the player hides the tabs, which stay resumed under it: keep remote focus and TalkBack out of them.
     * The tab screen is not rebuilt, so its own return-focus never runs: the remote's focus goes back where it was, if
     * it was still in the player ([restoreFocus]).
     */
    private fun coverTabs(covered: Boolean, restoreFocus: Boolean) {
        val host = navHostFragment as? ViewGroup ?: return
        host.descendantFocusability = if (covered) ViewGroup.FOCUS_BLOCK_DESCENDANTS else ViewGroup.FOCUS_BEFORE_DESCENDANTS
        host.importantForAccessibility =
            if (covered) View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS else View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        if (covered) {
            // Into the player: a plain clear lets Android refocus the first view in order, the rail on tablets.
            if (!host.isInTouchMode) host.findFocus()?.let { focusUnderPlayer = it; if (playerOverlay?.requestFocus() != true) it.clearFocus() }
        } else {
            focusUnderPlayer?.takeIf { restoreFocus && it.isAttachedToWindow && !it.isInTouchMode }?.requestFocus()
            focusUnderPlayer = null
        }
    }

    /** No drag on TV, nor in fullscreen (the only time the nav is hidden): a swipe there is not a minimize. */
    private fun syncDrag() {
        playerOverlay?.dragEnabled = !DeviceConfig.isTV(requireContext()) && navigationView?.visibility == View.VISIBLE
    }

    /** Full size beside the nav, or the mini window in its corner ([NowPlaying.miniCorner]): above the bottom nav, beside the rail. */
    private fun layOutPlayer(mode: NowPlaying.Mode) {
        val overlay = playerOverlay ?: return
        val params = overlay.layoutParams as CoordinatorLayout.LayoutParams
        val rail = (navHostFragment?.layoutParams as? ViewGroup.MarginLayoutParams)?.marginStart ?: 0
        if (mode == NowPlaying.Mode.MINIMIZED) {
            val gap = resources.getDimensionPixelSize(R.dimen.spacing_md)
            params.width = overlay.miniWidth
            params.height = params.width * 9 / 16
            val corner = nowPlaying.miniCorner
            params.gravity = (if (corner.top) Gravity.TOP else Gravity.BOTTOM) or (if (corner.end) Gravity.END else Gravity.START)
            params.marginStart = if (corner.end) 0 else rail + gap
            params.marginEnd = if (corner.end) gap else 0
            params.topMargin = if (corner.top) gap + (offlineBanner?.takeIf { it.visibility == View.VISIBLE }?.height ?: 0) else 0
            params.bottomMargin = if (corner.top) 0 else resources.getDimensionPixelSize(R.dimen.bottom_nav_height) + gap
            nowPlaying.setMiniClearance(params.height + gap)
        } else {
            params.width = ViewGroup.LayoutParams.MATCH_PARENT
            params.height = ViewGroup.LayoutParams.MATCH_PARENT
            params.gravity = Gravity.NO_GRAVITY
            // Beside the rail like the tabs, or over it in fullscreen (setBottomNavVisibility moves the tabs).
            params.marginStart = rail
            params.marginEnd = 0
            params.topMargin = 0
            params.bottomMargin = 0
        }
        overlay.layoutParams = params
    }

    /**
     * Show or hide the navigation bar (called from the player for fullscreen mode).
     * Works for both BottomNavigationView and NavigationRailView.
     * On tablets, also adjusts the content margin to fill the space.
     */
    fun setBottomNavVisibility(visible: Boolean) {
        val nav = navigationView ?: return
        nav.visibility = if (visible) View.VISIBLE else View.GONE
        syncDrag()

        // On tablets (NavigationRail), adjust content margin when hiding/showing
        val isTablet = resources.getBoolean(R.bool.is_tablet)
        val zeroDimen = resources.getDimensionPixelSize(R.dimen.spacing_none)
        if (isTablet) {
            navHostFragment?.let { host ->
                val params = host.layoutParams as? CoordinatorLayout.LayoutParams
                params?.marginStart = if (visible) {
                    resources.getDimensionPixelSize(R.dimen.navigation_rail_width)
                } else {
                    zeroDimen
                }
                host.layoutParams = params
            }
            if (nowPlaying.state.value.mode == NowPlaying.Mode.EXPANDED) layOutPlayer(NowPlaying.Mode.EXPANDED)
        }

        // When showing navigation after fullscreen exit, reset any padding that
        // may have accumulated and force a clean layout pass.
        if (visible) {
            nav.post {
                if (!isAdded || view == null) return@post
                nav.setPaddingRelative(zeroDimen, zeroDimen, zeroDimen, zeroDimen)
                nav.requestLayout()
                view?.requestLayout()
            }
        }
    }
}

/** The tabs' controller from anywhere under the shell (the player sits beside the tabs, not in them). */
fun Fragment.tabNavController(): NavController =
    generateSequence(parentFragment) { it.parentFragment }.filterIsInstance<MainShellFragment>().firstOrNull()
        ?.tabNavController ?: findNavController()
