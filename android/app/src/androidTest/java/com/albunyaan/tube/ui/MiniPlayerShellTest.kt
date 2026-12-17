package com.albunyaan.tube.ui

import android.accessibilityservice.AccessibilityService
import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.LocaleManager
import android.app.UiAutomation
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Point
import android.graphics.drawable.ColorDrawable
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.LocaleList
import android.os.SystemClock
import android.view.Display
import android.view.InputDevice
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.view.WindowManager
import android.widget.PopupMenu
import android.widget.TextView
import androidx.core.os.bundleOf
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.isVisible
import androidx.fragment.app.Fragment
import androidx.fragment.app.FragmentActivity
import androidx.fragment.app.FragmentManager
import androidx.lifecycle.Lifecycle
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import androidx.test.core.app.ActivityScenario
import androidx.test.espresso.Espresso.onView
import androidx.test.espresso.action.GeneralClickAction
import androidx.test.espresso.action.Press
import androidx.test.espresso.action.Tap
import androidx.test.espresso.action.ViewActions.actionWithAssertions
import androidx.test.espresso.action.ViewActions.click
import androidx.test.espresso.matcher.ViewMatchers.withId
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.LargeTest
import androidx.test.platform.app.InstrumentationRegistry
import com.albunyaan.tube.HiltTestActivity
import com.albunyaan.tube.R
import com.albunyaan.tube.data.playlist.FakePlaylistDetailRepository
import com.albunyaan.tube.di.TestDownloadModule
import com.albunyaan.tube.download.DownloadEntry
import com.albunyaan.tube.download.DownloadRequest
import com.albunyaan.tube.download.DownloadStatus
import com.albunyaan.tube.launchFragmentInHiltContainer
import com.albunyaan.tube.player.PlaybackService
import com.albunyaan.tube.preferences.SettingsPreferences
import com.albunyaan.tube.ui.detail.ChannelDetailFragment
import com.albunyaan.tube.ui.player.NowPlaying
import com.albunyaan.tube.ui.player.PlayerFragment
import com.albunyaan.tube.ui.shorts.VideoOpener
import com.albunyaan.tube.ui.utils.isTablet
import com.albunyaan.tube.util.DeviceConfig
import com.albunyaan.tube.util.eventually
import com.albunyaan.tube.util.playSilence
import com.albunyaan.tube.util.silenceFile
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import java.io.File
import javax.inject.Inject
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The shell hosts one player above the tabs: full size, or a mini window in the end corner above the nav. */
@HiltAndroidTest
@RunWith(AndroidJUnit4::class)
@LargeTest
class MiniPlayerShellTest {

    @get:Rule
    val hiltRule = HiltAndroidRule(this)

    @Inject
    lateinit var nowPlaying: NowPlaying

    private var scenario: ActivityScenario<HiltTestActivity>? = null

    @Before
    fun setUp() {
        hiltRule.inject()
        removeTheAppsTasks()
    }

    @After
    fun tearDown() {
        scenario?.close()
        removeTheAppsTasks()
        TestDownloadModule.fakeRepository.clear()
    }

    // A task a test left floating or behind Home would take the next test's screen in, out of sight (Android 14).
    private fun removeTheAppsTasks() = InstrumentationRegistry.getInstrumentation().targetContext
        .getSystemService(ActivityManager::class.java).appTasks.forEach { runCatching { it.finishAndRemoveTask() } }

    @Test
    fun openingShowsThePlayerExpanded() {
        launchAndOpen()
        eventually {
            onShell { shell ->
                val root = shell.requireView()
                val overlay = root.findViewById<View>(R.id.playerOverlay)
                assertTrue(shell.childFragmentManager.findFragmentById(R.id.playerOverlay) is PlayerFragment)
                assertEquals(View.VISIBLE, overlay.visibility)
                assertTrue(overlay.height > 0)
                assertEquals(root.findViewById<View>(R.id.main_shell_nav_host).height, overlay.height)
            }
        }
    }

    @Test
    fun minimizingShrinksToTheEndCorner() {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
    }

    // The per-app language, as Settings sets it: LocaleTestRule does not reach an AppCompatActivity.
    @Test
    fun minimizingShrinksToTheEndCornerInArabic() = inArabic {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = true)
    }

    private fun inArabic(test: () -> Unit) {
        assumeTrue("the per-app language is Android 13+", Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
        val locales = InstrumentationRegistry.getInstrumentation().targetContext.getSystemService(LocaleManager::class.java)
        try {
            locales.applicationLocales = LocaleList.forLanguageTags("ar")
            test()
        } finally {
            locales.applicationLocales = LocaleList.getEmptyLocaleList()
        }
    }

    @Test
    fun closeRemovesThePlayer() {
        launchAndOpen()
        eventually { onShell { assertTrue(it.childFragmentManager.findFragmentById(R.id.playerOverlay) is PlayerFragment) } }
        onShell { nowPlaying.close() }
        eventually {
            onShell { shell ->
                assertNull(shell.childFragmentManager.findFragmentById(R.id.playerOverlay))
                assertEquals(View.GONE, shell.requireView().findViewById<View>(R.id.playerOverlay).visibility)
            }
        }
    }

    @Test
    fun openThenCloseInOneFrameLeavesNoPlayer() {
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell {
            nowPlaying.open(bundleOf("videoId" to FIXTURE))
            nowPlaying.close()
        }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        onShell { shell ->
            assertTrue(shell.childFragmentManager.fragments.none { it is PlayerFragment })
            assertEquals(View.GONE, shell.requireView().findViewById<View>(R.id.playerOverlay).visibility)
        }
    }

    @Test
    fun draggingTheVideoDownKeepsItsTopUnderTheFinger() {
        launchAndOpen()
        var x = 0f
        var y = 0f
        eventually {
            onShell { shell ->
                val video = shell.requireView().findViewById<View>(R.id.playerContainer)
                assertTrue(video.isShown && video.height > 0)
                val at = IntArray(2).also(video::getLocationOnScreen)
                x = at[0] + video.width / 2f
                y = at[1] + video.height / 2f
            }
        }
        fun overlayTop() = onShell { shell ->
            IntArray(2).also(shell.requireView().findViewById<View>(R.id.playerOverlay)::getLocationOnScreen)[1]
        }
        val startTop = overlayTop()
        val dy = 200f
        val down = SystemClock.uptimeMillis()
        fun send(action: Int, atY: Float, t: Long) {
            val ev = MotionEvent.obtain(down, down + t, action, x, atY, 0)
            InstrumentationRegistry.getInstrumentation().sendPointerSync(ev)
            ev.recycle()
        }
        send(MotionEvent.ACTION_DOWN, y, 0)
        send(MotionEvent.ACTION_MOVE, y + dy / 2, 200) // past slop: the overlay takes the drag
        send(MotionEvent.ACTION_MOVE, y + dy, 400)
        val draggedTop = overlayTop()
        send(MotionEvent.ACTION_UP, y + dy, 2_000) // slow and short: the player stays expanded
        assertEquals((startTop + dy).toDouble(), draggedTop.toDouble(), 3.0)
        assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
    }

    @Test
    fun recreateKeepsOnePlayerMinimized() {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        val openId = onShell { playerIn(it).requireArguments().getLong(NowPlaying.KEY_OPEN_ID) }

        scenario!!.recreate()

        eventually {
            onShell { shell ->
                val players = shell.childFragmentManager.fragments.filterIsInstance<PlayerFragment>()
                assertEquals(1, players.size)
                assertSame(players.single(), playerIn(shell))
                assertEquals(openId, players.single().requireArguments().getLong(NowPlaying.KEY_OPEN_ID))
            }
        }
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
        assertMiniInEndCorner(rtl = false)
    }

    @Test
    fun backMinimizesThenFallsThrough() {
        launchAndOpen()
        assertTrue(onShell { it.handleBack() })
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
        assertFalse(onShell { it.handleBack() })
    }

    @Test
    fun miniModeShowsOnlyVideoAndMiniControls() {
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        eventually { onPlayer { assertMiniUi(it, mini = true) } }
        onShell { nowPlaying.expand() }
        eventually { onPlayer { assertMiniUi(it, mini = false) } }
    }

    @Test
    fun miniCloseStops() {
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        eventually { onPlayer { assertEquals(View.VISIBLE, it.findViewById<View>(R.id.miniClose).visibility) } }
        onView(withId(R.id.miniClose)).perform(click())
        eventually {
            assertEquals(NowPlaying.Mode.NONE, nowPlaying.state.value.mode)
            onShell { assertNull(it.childFragmentManager.findFragmentById(R.id.playerOverlay)) }
        }
    }

    @Test
    fun tappingMiniExpands() {
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        eventually { onPlayer { assertEquals(View.VISIBLE, it.findViewById<View>(R.id.miniControls).visibility) } }
        // Off the centred play/pause button.
        onView(withId(R.id.miniControls)).perform(
            actionWithAssertions(GeneralClickAction(Tap.SINGLE, { v ->
                val at = IntArray(2).also(v::getLocationOnScreen)
                floatArrayOf(at[0] + v.width * 0.15f, at[1] + v.height * 0.85f)
            }, Press.FINGER, InputDevice.SOURCE_UNKNOWN, MotionEvent.BUTTON_PRIMARY))
        )
        eventually { assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode) }
    }

    /**
     * Narrower than a click on the channel name: the approved channel comes only from a live resolve plus the registry,
     * which androidTest cannot fake. This checks what the click does from the overlay: navigate the tabs' controller (the
     * player's own findNavController() is not the tabs' one here), whose new destination makes the shell step aside.
     */
    @Test
    fun channelLinkStepsAsideAndOpensChannel() {
        launchAndOpen()
        playerShown()
        var tv = false
        onShell { shell ->
            tv = DeviceConfig.isTV(shell.requireContext())
            val player = playerIn(shell)
            assertSame(shell.tabNavController, player.tabNavController())
            player.tabNavController().navigate(
                R.id.action_global_channelDetailFragment,
                bundleOf(ChannelDetailFragment.ARG_CHANNEL_ID to "UC_fixture", ChannelDetailFragment.ARG_CHANNEL_NAME to "Fixture"),
            )
        }
        // The shell's destination listener steps the player aside: it shrinks, and on TV (no mini) it closes.
        assertEquals(if (tv) NowPlaying.Mode.NONE else NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
        eventually { onShell { assertEquals(R.id.channelDetailFragment, it.tabNavController.currentDestination?.id) } }
    }

    @Test
    fun fullscreenCoversTheShellAndRestores() {
        launchAndOpen()
        playerShown()
        onView(withId(R.id.fullscreenButton)).perform(click())
        assertFullscreen()
        onView(withId(R.id.fullscreenButton)).perform(click())
        eventually(timeoutMs = 10_000) {
            onShell { shell ->
                val root = shell.requireView()
                val overlay = root.findViewById<View>(R.id.playerOverlay)
                assertEquals(View.VISIBLE, root.findViewById<View>(R.id.mainBottomNav).visibility)
                assertEquals(root.findViewById<View>(R.id.main_shell_nav_host).height, overlay.height)
                val bg = root.background as ColorDrawable
                assertEquals(shell.requireContext().getColor(R.color.background_gray), bg.color)
            }
        }
    }

    /** Minimizing leaves fullscreen first (a channel link steps aside the same way): never a tiny fullscreen layout. */
    @Test
    fun minimizingFromFullscreenLeavesFullscreen() {
        assumeFalse("a phone's rule: Android 16 ignores a large screen's orientation request", InstrumentationRegistry.getInstrumentation().targetContext.isTablet())
        launchAndOpen()
        playerShown()
        onView(withId(R.id.fullscreenButton)).perform(click())
        assertFullscreen()
        onShell { nowPlaying.minimize() }
        // After the exit's own turn back to portrait, which runs the deferred exit layout.
        eventually(timeoutMs = 10_000) {
            onShell { shell ->
                assertEquals(Configuration.ORIENTATION_PORTRAIT, shell.resources.configuration.orientation)
                assertEquals(View.VISIBLE, shell.requireView().findViewById<View>(R.id.mainBottomNav).visibility)
                onPlayer { player ->
                    assertTrue(player.findViewById<View>(R.id.miniControls).isShown)
                    assertFalse(player.findViewById<View>(R.id.playerScrollView).isShown)
                }
            }
        }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        onPlayer { assertFalse(it.findViewById<View>(R.id.playerScrollView).isShown) }
        assertMiniInEndCorner(rtl = false)
    }

    /** A swipe down in fullscreen is not a minimize: the drag is off until fullscreen ends. */
    @Test
    fun fullscreenIgnoresTheDragToMinimize() {
        launchAndOpen()
        playerShown()
        onView(withId(R.id.fullscreenButton)).perform(click())
        assertFullscreen()
        val (x, y) = onShell { shell ->
            val video = shell.requireView().findViewById<View>(R.id.playerContainer)
            val at = IntArray(2).also(video::getLocationOnScreen)
            at[0] + video.width / 2f to at[1] + video.height / 4f
        }
        val down = SystemClock.uptimeMillis()
        fun send(action: Int, atY: Float, t: Long) {
            val ev = MotionEvent.obtain(down, down + t, action, x, atY, 0)
            InstrumentationRegistry.getInstrumentation().sendPointerSync(ev)
            ev.recycle()
        }
        // Fast and long: expanded and not fullscreen, this minimizes.
        send(MotionEvent.ACTION_DOWN, y, 0)
        send(MotionEvent.ACTION_MOVE, y + 150, 30)
        send(MotionEvent.ACTION_MOVE, y + 400, 60)
        send(MotionEvent.ACTION_UP, y + 400, 90)
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
    }

    @Test
    fun minimizeButtonMinimizes() {
        launchAndOpen()
        playerShown()
        onPlayer {
            assertEquals(
                it.context.getString(R.string.player_action_minimize),
                it.findViewById<View>(R.id.minimizeButton).contentDescription,
            )
            assertEquals(
                it.context.getString(R.string.player_action_expand),
                it.findViewById<View>(R.id.miniControls).contentDescription,
            )
        }
        onView(withId(R.id.minimizeButton)).perform(click())
        eventually { assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode) }
    }

    /** A phone turned to landscape while minimized keeps the mini window: no fullscreen, the nav stays. */
    @Test
    fun rotatingWhileMinimizedStaysMinimized() {
        assumeFalse("a phone's rule: Android 16 ignores a large screen's orientation request", InstrumentationRegistry.getInstrumentation().targetContext.isTablet())
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        try {
            turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE, Configuration.ORIENTATION_LANDSCAPE)
            assertStillMini()
            // As wide as in portrait: 45% of the short edge, not of the landscape width.
            eventually {
                onShell { shell ->
                    val root = shell.requireView()
                    assertEquals(minOf(root.width, root.height) * 45 / 100, root.findViewById<View>(R.id.playerOverlay).width)
                }
            }
            scenario!!.recreate() // the restored player's own landscape check
            assertStillMini()
        } finally {
            turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT, Configuration.ORIENTATION_PORTRAIT)
        }
    }

    /** A phone in landscape expands the mini window to fullscreen, as opening the player there does. */
    @Test
    fun expandingInLandscapeGoesFullscreen() {
        assumeFalse("a phone's rule: Android 16 ignores a large screen's orientation request", InstrumentationRegistry.getInstrumentation().targetContext.isTablet())
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        try {
            turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE, Configuration.ORIENTATION_LANDSCAPE)
            assertStillMini()
            onShell { nowPlaying.expand() }
            assertFullscreen()
        } finally {
            turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT, Configuration.ORIENTATION_PORTRAIT)
        }
    }

    /** A tablet rests in landscape: turning it leaves the expanded player beside the nav, never fullscreen (a phone's). */
    @Test
    fun turningATabletNeverGoesFullscreen() = turningATablet(fullscreen = false)

    /** ...nor leaves the fullscreen its button put on. */
    @Test
    fun turningATabletKeepsTheButtonsFullscreen() = turningATablet(fullscreen = true)

    private fun turningATablet(fullscreen: Boolean) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        assumeTrue("a tablet's rule", instrumentation.targetContext.isTablet())
        launchAndOpen()
        playerShown()
        if (fullscreen) {
            onView(withId(R.id.fullscreenButton)).perform(click())
            assertFullscreen()
        }
        try {
            // Most tablets are landscape at rotation 0.
            val display = instrumentation.targetContext.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)
            val size = Point().also { @Suppress("DEPRECATION") display.getRealSize(it) }
            val landscapeAtZero = (size.x > size.y) == (display.rotation % 2 == 0)
            val atZero = if (landscapeAtZero) Configuration.ORIENTATION_LANDSCAPE else Configuration.ORIENTATION_PORTRAIT
            val at90 = if (landscapeAtZero) Configuration.ORIENTATION_PORTRAIT else Configuration.ORIENTATION_LANDSCAPE
            for ((rotation, orientation) in listOf(UiAutomation.ROTATION_FREEZE_90 to at90, UiAutomation.ROTATION_FREEZE_0 to atZero)) {
                instrumentation.uiAutomation.setRotation(rotation)
                eventually(timeoutMs = 10_000) { onShell { assertEquals(orientation, it.resources.configuration.orientation) } }
                instrumentation.waitForIdleSync()
                if (fullscreen) assertFullscreen() else onShell { shell ->
                    val root = shell.requireView()
                    assertEquals(View.VISIBLE, root.findViewById<View>(R.id.mainBottomNav).visibility)
                    assertEquals(root.findViewById<View>(R.id.main_shell_nav_host).height, root.findViewById<View>(R.id.playerOverlay).height)
                }
            }
        } finally {
            instrumentation.uiAutomation.setRotation(UiAutomation.ROTATION_UNFREEZE)
        }
    }

    /** Minimized, the screen is the tabs': the MENU key shows none of the player's items (PiP, Report). */
    @Test
    fun minimizedPlayerHidesItsMenu() {
        launchAndOpen()
        playerShown()
        fun pipShown() = onShell { shell ->
            val activity = shell.requireActivity()
            val menu = PopupMenu(activity, shell.requireView()).menu
            // As the MENU key does: the activity hands the panel to its menu providers.
            activity.onCreatePanelMenu(Window.FEATURE_OPTIONS_PANEL, menu)
            activity.onPreparePanel(Window.FEATURE_OPTIONS_PANEL, null, menu)
            menu.findItem(R.id.action_enter_pip)?.isVisible == true
        }
        eventually { assertTrue(pipShown()) }
        onShell { nowPlaying.minimize() }
        eventually { assertFalse(pipShown()) }
        onShell { nowPlaying.expand() }
        eventually { assertTrue(pipShown()) }
    }

    /** Owner 2026-12-16: a saved video played in the app minimizes like any other, and plays on in the mini window. */
    @Test
    fun aSavedVideoPlaysOnInTheMiniWindow() {
        val file = silenceFile(InstrumentationRegistry.getInstrumentation().targetContext)
        TestDownloadModule.fakeRepository.emit(
            listOf(
                DownloadEntry(
                    request = DownloadRequest("download-9", "Saved lecture", "lecture_9", audioOnly = true),
                    status = DownloadStatus.COMPLETED,
                    progress = 100,
                    filePath = file.absolutePath,
                )
            )
        )
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf(PlayerFragment.ARG_DOWNLOAD_ID to "download-9")) }
        playerShown()
        val player = onPlayer { it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer }
        eventually(timeoutMs = 10_000) { assertTrue(onShell { player.isPlaying }) }
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        val at = onShell { player.currentPosition }
        eventually(timeoutMs = 10_000) { assertTrue(onShell { player.isPlaying && player.currentPosition > at }) }
        onPlayer {
            assertSame(player, it.findViewById<PlayerView>(R.id.playerView).player)
            assertTrue(it.findViewById<View>(R.id.miniControls).isShown)
            assertTrue(it.findViewById<View>(R.id.miniPlayPause).isShown)
        }
    }

    /** Owner 2026-12-16 (as YouTube's floating player): the mini window goes to the corner it is dragged to, and stays. */
    @Test
    fun draggingTheMiniWindowMovesItToThatCorner() {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        dragMini(toX = 0.15f, toY = 0.15f, ms = 1_000)
        eventually {
            onShell { shell ->
                val overlay = shell.requireView().findViewById<View>(R.id.playerOverlay)
                val bars = ViewCompat.getRootWindowInsets(overlay)!!.getInsets(WindowInsetsCompat.Type.systemBars())
                val margin = shell.resources.getDimensionPixelSize(R.dimen.spacing_md)
                assertEquals(NowPlaying.MiniCorner(top = true, end = false), nowPlaying.miniCorner)
                // The shell's CoordinatorLayout (fitsSystemWindows) keeps it clear of the status bar.
                val rail = (shell.requireView().findViewById<View>(R.id.main_shell_nav_host).layoutParams as ViewGroup.MarginLayoutParams).marginStart
                assertEquals("left", bars.left + rail + margin, overlay.left) // beside a tablet's rail
                assertEquals("top", bars.top + margin, overlay.top)
                assertEquals(0f, overlay.translationX)
                assertEquals(0f, overlay.translationY)
                assertEquals(0, nowPlaying.miniClearancePx.value) // no list leaves room at its end for it
            }
        }
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
    }

    /** In Arabic the screen's left is the end: the corner keeps the language's sides, clear of the rail on the right. */
    @Test
    fun draggingTheMiniWindowMovesItToThatCornerInArabic() = inArabic {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = true)
        dragMini(toX = 0.85f, toY = 0.15f, ms = 1_000)
        eventually {
            onShell { shell ->
                val overlay = shell.requireView().findViewById<View>(R.id.playerOverlay)
                val bars = ViewCompat.getRootWindowInsets(overlay)!!.getInsets(WindowInsetsCompat.Type.systemBars())
                val margin = shell.resources.getDimensionPixelSize(R.dimen.spacing_md)
                val rail = (shell.requireView().findViewById<View>(R.id.main_shell_nav_host).layoutParams as ViewGroup.MarginLayoutParams).marginStart
                assertEquals(NowPlaying.MiniCorner(top = true, end = false), nowPlaying.miniCorner)
                assertEquals("right", (overlay.parent as View).width - bars.right - rail - margin, overlay.right)
                assertEquals("top", bars.top + margin, overlay.top)
            }
        }
    }

    /** Offline, the banner runs across the top: a mini window in a top corner sits below it, its ✕ uncovered. */
    @Test
    fun aTopCornerMiniSitsBelowTheOfflineBanner() {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        // The banner as the offline state shows it (the network itself is not this test's).
        onShell { it.requireView().findViewById<View>(R.id.offlineBanner).visibility = View.VISIBLE }
        eventually { onShell { assertTrue(it.requireView().findViewById<View>(R.id.offlineBanner).height > 0) } }
        dragMini(toX = 0.15f, toY = 0.15f, ms = 1_000)
        eventually {
            assertEquals(NowPlaying.MiniCorner(top = true, end = false), nowPlaying.miniCorner)
            onShell { s ->
                val banner = s.requireView().findViewById<View>(R.id.offlineBanner)
                val overlay = s.requireView().findViewById<View>(R.id.playerOverlay)
                assertTrue("mini at ${overlay.top} under the banner ending at ${banner.bottom}", overlay.top >= banner.bottom)
            }
        }
    }

    @Test
    fun throwingTheMiniWindowOffTheSideClosesIt() {
        launchAndOpen()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        dragMini(toX = 0.99f, toY = 0.8f, ms = 60)
        eventually { assertEquals(NowPlaying.Mode.NONE, nowPlaying.state.value.mode) }
    }

    /** Owner 2026-12-16 (as YouTube and Netflix): Home over a playing video floats it, from the mini window too. */
    @Test
    fun leavingTheAppFloatsThePlayingVideo() {
        val file = silenceFile(InstrumentationRegistry.getInstrumentation().targetContext)
        TestDownloadModule.fakeRepository.emit(
            listOf(DownloadEntry(DownloadRequest("download-7", "Saved", "lecture_7", audioOnly = false), DownloadStatus.COMPLETED, 100, filePath = file.absolutePath))
        )
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf(PlayerFragment.ARG_DOWNLOAD_ID to "download-7")) }
        playerShown()
        val player = onPlayer { it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer }
        eventually(timeoutMs = 30_000) { assertTrue(onShell { player.isPlaying && player.currentPosition > 3_000 }) }
        onShell { nowPlaying.minimize() }
        val before = onShell { player.currentPosition }
        leaveTheApp()
        try {
            eventually(timeoutMs = 10_000) {
                scenario!!.onActivity { assertTrue("never floated", it.isInPictureInPictureMode) }
                assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode) // the video, not the tabs
                onShell { shell -> assertEquals(View.GONE, shell.requireView().findViewById<View>(R.id.mainBottomNav).visibility) }
                onPlayer { // no controls in a window that takes no tap
                    assertFalse(it.findViewById<PlayerView>(R.id.playerView).isControllerFullyVisible)
                    assertFalse(it.findViewById<View>(R.id.playerOverlayControls).isShown)
                }
            }
            // Plays on from where it was, not from the start: a tablet's activity is rebuilt for the window. Whichever
            // player is current, for 4 s it never shows a position before the one it left at (a restart would).
            fun playingAt() = runCatching { // mid-rebuild there is no player view yet
                onPlayer { (it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer?)?.takeIf { p -> p.isPlaying }?.currentPosition }
            }.getOrNull()
            repeat(40) {
                val position = playingAt()
                if (position != null) assertTrue("restarted at $position, was at $before", position >= before)
                SystemClock.sleep(100)
            }
            eventually(timeoutMs = 10_000) { assertTrue((playingAt() ?: 0) > before) }
            // Expanding the window back into the app plays on from where it is (a tablet rebuilds again).
            val floating = playingAt() ?: before
            backToTheApp()
            eventually(timeoutMs = 10_000) { assertTrue("stopped on expand", (playingAt() ?: 0) > floating) }
        } finally {
            scenario!!.onActivity { it.moveTaskToBack(true) }
        }
    }

    /** Closing the floating window stops the video, as on YouTube: no sound plays on with nothing on screen. */
    @Test
    fun closingTheFloatingWindowStopsTheVideo() {
        assumeTrue("the dismiss target is found from the window metrics, Android 11+", Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
        val file = silenceFile(InstrumentationRegistry.getInstrumentation().targetContext)
        TestDownloadModule.fakeRepository.emit(
            listOf(DownloadEntry(DownloadRequest("download-10", "Saved", "lecture_10", audioOnly = false), DownloadStatus.COMPLETED, 100, filePath = file.absolutePath))
        )
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf(PlayerFragment.ARG_DOWNLOAD_ID to "download-10")) }
        playerShown()
        eventually(timeoutMs = 10_000) { assertTrue("never played", playingNow()) }
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        leaveTheApp()
        eventually(timeoutMs = 10_000) { scenario!!.onActivity { assertTrue("never floated", it.isInPictureInPictureMode) } }
        val screen = InstrumentationRegistry.getInstrumentation().targetContext.getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
        fun windowCentre(): List<Int> {
            val at = IntArray(2)
            var size = listOf(0, 0)
            scenario!!.onActivity { it.window.decorView.run { getLocationOnScreen(at); size = listOf(width, height) } }
            return listOf(at[0] + size[0] / 2, at[1] + size[1] / 2, size[0])
        }
        // The window has settled in its corner once it has shrunk and stops moving.
        var window = windowCentre()
        eventually(timeoutMs = 10_000) {
            val now = windowCentre()
            val settled = now == window && now[2] < screen.width()
            window = now
            assertTrue(settled)
        }
        // Drag the window onto the system's dismiss target, bottom centre, as a user closes it.
        automation.executeShellCommand("input swipe ${window[0]} ${window[1]} ${screen.centerX()} ${screen.bottom - screen.height() / 12} 1500").close()
        eventually(timeoutMs = 10_000) { assertFalse("still playing after the window closed", playingNow()) }
        // A tablet rebuilds the screen for the close: the rebuilt player must not start on its own either.
        repeat(30) {
            assertFalse("played on after the window closed", playingNow())
            SystemClock.sleep(100)
        }
        // Back in the app, a phone's closed video stays paused. A tablet's rebuilt screen cannot tell this return
        // from an expand of the window, which plays on (PlayerFragment.playOnFocus).
        if (!InstrumentationRegistry.getInstrumentation().targetContext.isTablet()) {
            backToTheApp()
            repeat(30) {
                assertFalse("played again on return", playingNow())
                SystemClock.sleep(100)
            }
        }
    }

    /** With Background play off, leaving the app never floats the video: the setting is the user's no. */
    @Test
    fun leavingWithBackgroundPlayOffDoesNotFloat() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = SettingsPreferences(context)
        runBlocking { prefs.setBackgroundPlay(false) }
        try {
            val file = silenceFile(context)
            TestDownloadModule.fakeRepository.emit(
                listOf(DownloadEntry(DownloadRequest("download-9", "Saved", "lecture_9", audioOnly = false), DownloadStatus.COMPLETED, 100, filePath = file.absolutePath))
            )
            scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
            onShell { nowPlaying.open(bundleOf(PlayerFragment.ARG_DOWNLOAD_ID to "download-9")) }
            playerShown()
            val player = onPlayer { it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer }
            eventually(timeoutMs = 10_000) { assertTrue(onShell { player.isPlaying }) }
            leaveTheApp()
            // A floated activity only pauses; one that did not float stops.
            eventually(timeoutMs = 10_000) { assertEquals(Lifecycle.State.CREATED, scenario!!.state) }
            scenario!!.onActivity { assertFalse("floated with Background play off", it.isInPictureInPictureMode) }
            backToTheApp() // with no window of its own showing, the next test's screen would open behind the launcher
        } finally {
            runBlocking { prefs.setBackgroundPlay(SettingsPreferences.DEFAULT_BACKGROUND_PLAY) }
        }
    }

    /** The error panel would cover the mini window's buttons: hidden while minimized, back on expand. */
    @Test
    fun miniHidesTheErrorPanelAndExpandShowsItAgain() {
        val missing = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, "absent.mp4")
        TestDownloadModule.fakeRepository.emit(
            listOf(
                DownloadEntry(
                    request = DownloadRequest("download-8", "Saved lecture", "lecture_8", audioOnly = false),
                    status = DownloadStatus.COMPLETED,
                    progress = 100,
                    filePath = missing.absolutePath,
                )
            )
        )
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf(PlayerFragment.ARG_DOWNLOAD_ID to "download-8")) }
        eventually { onPlayer { assertTrue(it.findViewById<View>(R.id.playerErrorOverlay).isVisible) } }
        onShell { nowPlaying.minimize() }
        eventually {
            onPlayer {
                assertTrue(it.findViewById<View>(R.id.miniControls).isShown)
                assertFalse(it.findViewById<View>(R.id.playerErrorOverlay).isVisible)
                assertFalse(it.findViewById<View>(R.id.playerRecoveryOverlay).isVisible)
                // The player stopped on the error: play here would replay the old source behind the error.
                assertFalse(it.findViewById<View>(R.id.miniPlayPause).isShown)
            }
        }
        onShell { nowPlaying.expand() }
        eventually { onPlayer { assertTrue(it.findViewById<View>(R.id.playerErrorOverlay).isVisible) } }
    }

    /** In fullscreen the minimize button acts as Back: it leaves fullscreen and the player stays expanded. */
    @Test
    fun minimizeInFullscreenLeavesFullscreen() {
        launchAndOpen()
        playerShown()
        onView(withId(R.id.fullscreenButton)).perform(click())
        assertFullscreen()
        onView(withId(R.id.minimizeButton)).perform(click())
        eventually(timeoutMs = 10_000) {
            assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
            onShell { shell ->
                val root = shell.requireView()
                assertEquals(View.VISIBLE, root.findViewById<View>(R.id.mainBottomNav).visibility)
                assertEquals(root.findViewById<View>(R.id.main_shell_nav_host).height, root.findViewById<View>(R.id.playerOverlay).height)
            }
        }
    }

    /** A Short plays in its own player: opening one from the tabs closes this one. */
    @Test
    fun openingAShortClosesThePlayer() {
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        onShell { it.tabNavController.navigate(R.id.action_global_shortsPlayerFragment, VideoOpener.shortsArgs(FIXTURE)) }
        eventually { assertEquals(NowPlaying.Mode.NONE, nowPlaying.state.value.mode) }
    }

    /** A regular video never plays over a Short (two audio tracks): opening one leaves the Shorts player. */
    @Test
    fun openingAVideoOverAShortLeavesTheShort() {
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { it.tabNavController.navigate(R.id.action_global_shortsPlayerFragment, VideoOpener.shortsArgs(FIXTURE)) }
        eventually { onShell { assertEquals(R.id.shortsPlayerFragment, it.tabNavController.currentDestination?.id) } }
        onShell { nowPlaying.open(bundleOf("videoId" to FIXTURE)) }
        eventually {
            onShell { assertNotEquals(R.id.shortsPlayerFragment, it.tabNavController.currentDestination?.id) }
            assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
        }
    }

    /** Expanded, the player hides the tabs: no remote focus or TalkBack in them. Shrunk, they are reachable again. */
    @Test
    fun expandedPlayerKeepsFocusAndTalkBackOffTheTabs() {
        launchAndOpen()
        playerShown()
        fun assertTabs(focus: Int, a11y: Int) = onShell { shell ->
            val host = shell.requireView().findViewById<ViewGroup>(R.id.main_shell_nav_host)
            assertEquals(focus, host.descendantFocusability)
            assertEquals(a11y, host.importantForAccessibility)
        }
        assertTabs(ViewGroup.FOCUS_BLOCK_DESCENDANTS, View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS)
        onShell { nowPlaying.minimize() }
        eventually { assertTabs(ViewGroup.FOCUS_BEFORE_DESCENDANTS, View.IMPORTANT_FOR_ACCESSIBILITY_AUTO) }
        onShell { nowPlaying.expand() }
        eventually { assertTabs(ViewGroup.FOCUS_BLOCK_DESCENDANTS, View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS) }
        onShell { nowPlaying.close() }
        eventually { assertTabs(ViewGroup.FOCUS_BEFORE_DESCENDANTS, View.IMPORTANT_FOR_ACCESSIBILITY_AUTO) }
    }

    /** Remote: the tab screen is not rebuilt under the player, so closing it gives focus back to the view that had it. */
    @Test
    fun closingThePlayerReturnsRemoteFocus() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.setInTouchMode(false)
        try {
            scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
            var picked: View? = null
            eventually {
                onShell { shell ->
                    val host = shell.requireView().findViewById<ViewGroup>(R.id.main_shell_nav_host)
                    val view = host.getFocusables(View.FOCUS_DOWN).first { it.isShown }
                    assertTrue(view.requestFocus())
                    picked = view
                }
            }
            onShell { nowPlaying.open(bundleOf("videoId" to FIXTURE)) }
            playerShown()
            // Into the player, not off to the nav.
            eventually { onShell { assertTrue(it.requireView().findViewById<View>(R.id.playerOverlay).hasFocus()) } }
            onShell { nowPlaying.close() }
            eventually { onShell { assertTrue(picked!!.isFocused) } }
        } finally {
            instrumentation.setInTouchMode(true)
        }
    }

    /**
     * Remote: focus the user moved out of the player (to the nav) stays there when the player closes. Only focus left
     * in the player goes back to the view it came from.
     */
    @Test
    fun closingThePlayerLeavesFocusTheUserMoved() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.setInTouchMode(false)
        try {
            scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
            eventually {
                onShell { shell ->
                    val host = shell.requireView().findViewById<ViewGroup>(R.id.main_shell_nav_host)
                    assertTrue(host.getFocusables(View.FOCUS_DOWN).first { it.isShown }.requestFocus())
                }
            }
            onShell { nowPlaying.open(bundleOf("videoId" to FIXTURE)) }
            playerShown()
            eventually { onShell { assertTrue(it.requireView().findViewById<View>(R.id.playerOverlay).hasFocus()) } }
            val tab = onShell { shell ->
                shell.requireView().findViewById<View>(R.id.channelsFragment).also { assertTrue(it.requestFocus()) }
            }
            onShell { nowPlaying.close() }
            instrumentation.waitForIdleSync()
            onShell { assertTrue(tab.isFocused) }
        } finally {
            instrumentation.setInTouchMode(true)
        }
    }

    /** The screen stays on only while the video plays: paused, expanded or mini, it may sleep; closed, too. */
    @Test
    fun theScreenStaysOnOnlyWhilePlaying() {
        fun keepsOn() = onShell { it.requireActivity().window.attributes.flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0 }
        launchAndOpen()
        playerShown()
        val player = onPlayer { it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer }
        onShell { player.playSilence(it.requireContext()) }
        eventually(timeoutMs = 10_000) { assertTrue(onShell { player.isPlaying }); assertTrue(keepsOn()) }
        onShell { player.pause() }
        eventually { assertFalse(keepsOn()) }
        onShell { nowPlaying.minimize(); player.play() }
        eventually { assertTrue(keepsOn()) }
        onShell { player.pause() }
        eventually { assertFalse(keepsOn()) }
        onShell { player.play() }
        eventually { assertTrue(keepsOn()) }
        onShell { nowPlaying.close() }
        assertFalse(keepsOn())
    }

    /** A playlist play names no video: the one it plays counts as soon as the player shows it, resolved or not. */
    @Test
    fun aPlaylistPlaysItsVideoBeforeItResolves() {
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf("playlistId" to "PL_fixture")) }
        val titles = FakePlaylistDetailRepository.createDefaultItems(5).associate { it.title to it.videoId }
        eventually { onPlayer { assertTrue(it.findViewById<TextView>(R.id.videoTitle).text.toString() in titles) } }
        val openId = nowPlaying.state.value.openId
        // In one main-thread turn: the fixtures never resolve, and the player skips on to the next one.
        onShell { shell ->
            val shown = titles.getValue(playerIn(shell).requireView().findViewById<TextView>(R.id.videoTitle).text.toString())
            nowPlaying.minimize()
            nowPlaying.open(bundleOf("videoId" to shown))
        }
        assertEquals(openId, nowPlaying.state.value.openId)
        assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
    }

    /** The mini window follows the shell's short edge even when only the height changes (a split-screen resize). */
    @Test
    fun aHeightOnlyResizeResizesTheMini() {
        assumeFalse("a phone's rule: a tablet's mini window has a fixed width", InstrumentationRegistry.getInstrumentation().targetContext.isTablet())
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        assertMiniInEndCorner(rtl = false)
        val height = onShell { shell ->
            val root = shell.requireView()
            (root.width * 3 / 4).also { h -> root.layoutParams = root.layoutParams.apply { this.height = h } }
        }
        eventually {
            onShell { assertEquals(height * 45 / 100, it.requireView().findViewById<View>(R.id.playerOverlay).width) }
        }
    }

    /** The Channels tab's floating button rises above the mini window, and settles back when the player closes. */
    @Test
    fun fabsRiseAboveTheMiniWindow() {
        launchAndOpen()
        playerShown()
        onShell { nowPlaying.minimize() }
        // Not a tap: the tab tap is selectingATabWhileExpandedMinimizes's job, and an injected tap is lost on a loaded emulator.
        onShell { it.tabNavController.navigate(R.id.channelsFragment) }
        fun onScreen(v: View) = IntArray(2).also(v::getLocationOnScreen)[1]
        eventually {
            onShell { shell ->
                val fab = shell.requireView().findViewById<View>(R.id.categoriesFab)
                val mini = shell.requireView().findViewById<View>(R.id.playerOverlay)
                assertTrue(fab.isShown)
                assertTrue("fab bottom ${onScreen(fab) + fab.height} over mini top ${onScreen(mini)}", onScreen(fab) + fab.height <= onScreen(mini))
            }
        }
        onShell { nowPlaying.close() }
        eventually {
            onShell { assertEquals(0f, it.requireView().findViewById<View>(R.id.categoriesFab).translationY, 0f) }
        }
    }

    @Test
    fun selectingATabWhileExpandedMinimizes() {
        launchAndOpen()
        playerShown()
        onView(withId(R.id.channelsFragment)).perform(click())
        eventually {
            assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
            onShell { assertEquals(R.id.channelsFragment, it.tabNavController.currentDestination?.id) }
        }
        // Reselecting the tab shown under the player shrinks it too.
        onShell { nowPlaying.expand() }
        onView(withId(R.id.channelsFragment)).perform(click())
        eventually { assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode) }
    }

    /**
     * The notification's tap brings back the open player, expanded, not a new one. The activity's own handler, called
     * as the system does on a singleTop activity; it needs no shell (a signed-out test device never reaches one).
     * PlaybackService.activeVideoId has a private setter: an open player is expanded whatever it holds.
     */
    @Test
    fun notificationTapExpands() = ActivityScenario.launch(MainActivity::class.java).use { activity ->
        activity.onActivity {
            nowPlaying.open(bundleOf("videoId" to FIXTURE))
            nowPlaying.minimize()
        }
        val openId = nowPlaying.state.value.openId
        activity.onActivity {
            val launch = it.intent
            it.onNewIntent(Intent(PlaybackService.ACTION_OPEN_PLAYER))
            it.intent = launch // onNewIntent sets it; ActivityScenario finds its activity (to close it) by intent.
        }
        assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
        assertEquals(openId, nowPlaying.state.value.openId)
    }

    /** Backing out of the app finishes the activity: the player goes with it, not back at the next launch. A recreate keeps it. */
    @Test
    fun finishingTheActivityClosesThePlayer() = ActivityScenario.launch(MainActivity::class.java).use { activity ->
        activity.onActivity {
            nowPlaying.open(bundleOf("videoId" to FIXTURE))
            nowPlaying.minimize()
        }
        activity.recreate()
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
        activity.onActivity { it.finish() }
        eventually { assertEquals(NowPlaying.Mode.NONE, nowPlaying.state.value.mode) }
    }

    /**
     * After process death the tabs' FragmentManager brings the player back while NowPlaying starts at NONE. That stale
     * player must go before it builds a view (which loads the stream and binds the service).
     */
    @Test
    fun aStalePlayerIsDroppedBeforeItsView() {
        launchAndOpen()
        playerShown()
        val app = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as Application
        var saved = false
        var staleViewBuilt = false
        val watch = object : Application.ActivityLifecycleCallbacks {
            // Saved with the player in it: now forget it, as a new process would (the old shell has stopped rendering).
            override fun onActivitySaveInstanceState(a: Activity, out: Bundle) {
                saved = true
                nowPlaying.close()
            }
            override fun onActivityPreCreated(a: Activity, state: Bundle?) {
                if (!saved) return
                (a as FragmentActivity).supportFragmentManager.registerFragmentLifecycleCallbacks(
                    object : FragmentManager.FragmentLifecycleCallbacks() {
                        override fun onFragmentViewCreated(fm: FragmentManager, f: Fragment, v: View, s: Bundle?) {
                            if (f is PlayerFragment) staleViewBuilt = true
                        }
                    },
                    true,
                )
            }
            override fun onActivityCreated(a: Activity, state: Bundle?) = Unit
            override fun onActivityStarted(a: Activity) = Unit
            override fun onActivityResumed(a: Activity) = Unit
            override fun onActivityPaused(a: Activity) = Unit
            override fun onActivityStopped(a: Activity) = Unit
            override fun onActivityDestroyed(a: Activity) = Unit
        }
        app.registerActivityLifecycleCallbacks(watch)
        try {
            scenario!!.recreate()
        } finally {
            app.unregisterActivityLifecycleCallbacks(watch)
        }
        assertTrue(saved)
        assertFalse(staleViewBuilt)
        onShell { assertNull(it.childFragmentManager.findFragmentById(R.id.playerOverlay)) }
    }

    /** Drags the mini window from its centre to the given share of the shell, over [ms], in screen pixels. */
    private fun dragMini(toX: Float, toY: Float, ms: Long) {
        val (from, to) = onShell { shell ->
            val root = shell.requireView()
            val overlay = root.findViewById<View>(R.id.playerOverlay)
            val o = IntArray(2).also(overlay::getLocationOnScreen)
            val r = IntArray(2).also(root::getLocationOnScreen)
            Pair(o[0] + overlay.width / 2f to o[1] + overlay.height / 2f, r[0] + root.width * toX to r[1] + root.height * toY)
        }
        val down = SystemClock.uptimeMillis()
        fun send(action: Int, f: Float, t: Long) {
            val x = from.first + (to.first - from.first) * f
            val y = from.second + (to.second - from.second) * f
            val ev = MotionEvent.obtain(down, down + t, action, x, y, 0)
            InstrumentationRegistry.getInstrumentation().sendPointerSync(ev)
            ev.recycle()
        }
        send(MotionEvent.ACTION_DOWN, 0f, 0)
        for (step in 1..10) send(MotionEvent.ACTION_MOVE, step / 10f, ms * step / 10)
        send(MotionEvent.ACTION_UP, 1f, ms)
    }

    private fun launchAndOpen() {
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf("videoId" to FIXTURE)) }
    }

    private fun turn(request: Int, expected: Int) {
        scenario!!.onActivity { it.requestedOrientation = request }
        eventually(timeoutMs = 10_000) { onShell { assertEquals(expected, it.resources.configuration.orientation) } }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
    }

    private fun assertStillMini() {
        assertMiniInEndCorner(rtl = false)
        onShell { shell ->
            assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
            assertEquals(View.VISIBLE, shell.requireView().findViewById<View>(R.id.mainBottomNav).visibility)
            assertTrue(playerIn(shell).requireView().findViewById<View>(R.id.miniControls).isShown)
        }
    }

    private fun playerShown() = eventually {
        onPlayer { assertTrue(it.findViewById<View>(R.id.playerContainer).isShown) }
    }

    private fun <T> onPlayer(block: (View) -> T): T = onShell { block(playerIn(it).requireView()) }

    private fun assertMiniUi(root: View, mini: Boolean) {
        val off = if (mini) View.GONE else View.VISIBLE
        listOf(R.id.miniControls, R.id.miniClose).forEach { assertEquals(mini, root.findViewById<View>(it).isShown) }
        // Play/pause only over a ready stream, which the fixture never reaches.
        assertFalse(root.findViewById<View>(R.id.miniPlayPause).isShown)
        assertEquals(off, root.findViewById<View>(R.id.playerScrollView).visibility)
        assertEquals(off, root.findViewById<View>(R.id.playerOverlayControls).visibility)
        assertEquals(!mini, root.findViewById<PlayerView>(R.id.playerView).useController)
    }

    /** The overlay covers the whole shell and the nav is gone (the rotation may recreate the test activity). */
    private fun assertFullscreen() = eventually(timeoutMs = 10_000) {
        onShell { shell ->
            val root = shell.requireView()
            val overlay = root.findViewById<View>(R.id.playerOverlay)
            assertEquals(View.GONE, root.findViewById<View>(R.id.mainBottomNav).visibility)
            assertEquals(root.width, overlay.width)
            assertEquals(root.height, overlay.height)
        }
    }

    /**
     * The user leaving the app: the system's Home. Before Android 12 the float comes from MainActivity's leave hint, which
     * this test's host activity lacks, so the player is asked as MainActivity would ask it.
     */
    private fun leaveTheApp() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) onShell { playerIn(it).enterPictureInPictureOnLeave() }
        InstrumentationRegistry.getInstrumentation().uiAutomation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
    }

    /** The app's task to the front again after Home (as a user picks it in Recents). */
    private fun backToTheApp() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        context.getSystemService(ActivityManager::class.java).appTasks.firstOrNull()?.moveToFront()
        eventually(timeoutMs = 10_000) { assertEquals(Lifecycle.State.RESUMED, scenario!!.state) }
    }

    /** Whether the current player plays: whichever one a tablet's rebuilt activity holds, none while it is rebuilt. */
    private fun playingNow() = runCatching {
        onPlayer { (it.findViewById<PlayerView>(R.id.playerView).player as ExoPlayer?)?.isPlaying == true }
    }.getOrDefault(false)

    private fun playerIn(shell: MainShellFragment) =
        shell.childFragmentManager.findFragmentById(R.id.playerOverlay) as PlayerFragment

    private fun <T> onShell(block: (MainShellFragment) -> T): T {
        var result: Result<T>? = null
        scenario!!.onActivity { activity ->
            result = runCatching { block(activity.supportFragmentManager.fragments.filterIsInstance<MainShellFragment>().single()) }
        }
        return result!!.getOrThrow()
    }

    private fun assertMiniInEndCorner(rtl: Boolean) = eventually {
        onShell { shell ->
            val root = shell.requireView()
            val overlay = root.findViewById<View>(R.id.playerOverlay)
            val margin = shell.resources.getDimensionPixelSize(R.dimen.spacing_md)
            val navHeight = shell.resources.getDimensionPixelSize(R.dimen.bottom_nav_height)
            assertEquals(rtl, root.layoutDirection == View.LAYOUT_DIRECTION_RTL)
            assertEquals(View.VISIBLE, overlay.visibility)
            assertTrue("width ${overlay.width} of ${root.width}", overlay.width > 0 && overlay.width < root.width / 2)
            assertTrue("bottom ${overlay.bottom} of ${root.height}", overlay.bottom <= root.height - navHeight)
            if (rtl) assertEquals(margin, overlay.left) else assertEquals(root.width - margin, overlay.right)
        }
    }

    private companion object {
        const val FIXTURE = "test_video_123"
    }
}
