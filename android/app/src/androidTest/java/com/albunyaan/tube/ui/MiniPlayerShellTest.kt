package com.albunyaan.tube.ui

import android.app.LocaleManager
import android.os.LocaleList
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import androidx.core.os.bundleOf
import androidx.media3.datasource.cache.SimpleCache
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.LargeTest
import androidx.test.platform.app.InstrumentationRegistry
import com.albunyaan.tube.HiltTestActivity
import com.albunyaan.tube.R
import com.albunyaan.tube.launchFragmentInHiltContainer
import com.albunyaan.tube.ui.player.NowPlaying
import com.albunyaan.tube.ui.player.PlayerFragment
import com.albunyaan.tube.util.eventually
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import javax.inject.Inject

/** The shell hosts one player above the tabs: full size, or a mini window in the end corner above the nav. */
@HiltAndroidTest
@RunWith(AndroidJUnit4::class)
@LargeTest
class MiniPlayerShellTest {

    @get:Rule
    val hiltRule = HiltAndroidRule(this)

    @Inject
    lateinit var nowPlaying: NowPlaying

    // Each test builds its own Hilt component, and SimpleCache allows one instance per folder per process.
    @Inject
    lateinit var simpleCache: SimpleCache

    private var scenario: ActivityScenario<HiltTestActivity>? = null

    @Before
    fun setUp() {
        hiltRule.inject()
    }

    @After
    fun tearDown() {
        scenario?.close()
        simpleCache.release()
    }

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
    fun minimizingShrinksToTheEndCornerInArabic() {
        val locales = InstrumentationRegistry.getInstrumentation().targetContext.getSystemService(LocaleManager::class.java)
        try {
            locales.applicationLocales = LocaleList.forLanguageTags("ar")
            launchAndOpen()
            onShell { nowPlaying.minimize() }
            assertMiniInEndCorner(rtl = true)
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

    private fun launchAndOpen() {
        scenario = launchFragmentInHiltContainer<MainShellFragment>(themeResId = R.style.Theme_Albunyaan)
        onShell { nowPlaying.open(bundleOf("videoId" to FIXTURE)) }
    }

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
