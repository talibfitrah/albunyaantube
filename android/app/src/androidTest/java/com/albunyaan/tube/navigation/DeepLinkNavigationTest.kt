package com.albunyaan.tube.navigation

import android.app.LocaleManager
import android.content.Intent
import android.net.Uri
import android.os.LocaleList
import android.view.KeyEvent
import android.view.View
import androidx.lifecycle.Lifecycle
import androidx.navigation.NavController
import androidx.navigation.fragment.NavHostFragment
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.LargeTest
import com.albunyaan.tube.HiltTestActivity
import com.albunyaan.tube.R
import com.albunyaan.tube.data.shorts.ShortsDetector
import com.albunyaan.tube.player.PlaybackService
import com.albunyaan.tube.preferences.SettingsPreferences
import com.albunyaan.tube.ui.MainActivity
import com.albunyaan.tube.ui.MainShellFragment
import com.albunyaan.tube.ui.player.NowPlaying
import com.albunyaan.tube.util.eventually
import dagger.hilt.android.testing.HiltAndroidRule
import dagger.hilt.android.testing.HiltAndroidTest
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.inject.Inject
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import com.albunyaan.tube.util.playSilence

/**
 * Deep-link navigation instrumentation tests (6 tests total).
 *
 * These tests verify that deep-links (albunyaantube:// scheme) are handled correctly
 * in both cold start and warm start scenarios.
 *
 * Cold start: App not running, deep-link launches the app
 * Warm start: App already running, deep-link arrives via onNewIntent
 *
 * The app uses a nested navigation architecture:
 * MainActivity (nav_graph.xml) → MainShellFragment → Nested NavController (main_tabs_nav.xml)
 *
 * Deep-links are defined in main_tabs_nav.xml and handled by the nested NavController.
 * MainActivity routes deep-links to the nested controller, waiting for MainShellFragment
 * if necessary (during splash/onboarding).
 *
 * Design per AGENTS.md zero-tolerance flakiness policy:
 * - Uses CountDownLatch with NavController.OnDestinationChangedListener for deterministic waits
 * - Listener tracking list is cleared in @After (listeners auto-cleaned when activity destroys)
 * - All main thread operations happen via scenario.onActivity which internally uses runOnMainSync
 * - Marks onboarding as completed before each test to skip onboarding flow
 * - Explicitly stops PlaybackService before closing scenario to prevent foreground service
 *   from blocking activity destruction
 */
@HiltAndroidTest
@RunWith(AndroidJUnit4::class)
@LargeTest
class DeepLinkNavigationTest {

    companion object {
        /** Maximum time to wait for navigation to complete (seconds) */
        private const val NAVIGATION_TIMEOUT_SECONDS = 15L
        /** Maximum time to wait for ActivityScenario.close() before giving up */
        private const val CLOSE_TIMEOUT_SECONDS = 5L
    }

    @get:Rule
    var hiltRule = HiltAndroidRule(this)

    @Inject
    lateinit var nowPlaying: NowPlaying

    @Inject
    lateinit var shortsDetector: ShortsDetector

    private var scenario: ActivityScenario<MainActivity>? = null

    /** Track registered destination listeners for cleanup */
    private val registeredListeners = mutableListOf<Pair<NavController, NavController.OnDestinationChangedListener>>()

    /** Flag to signal that tearDown is in progress - prevents new listener registrations */
    private val isTearingDown = AtomicBoolean(false)

    @Before
    fun setUp() {
        hiltRule.inject()
        isTearingDown.set(false)

        // Mark onboarding as completed to skip onboarding flow and go directly to main
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val settingsPreferences = SettingsPreferences(context)
        runBlocking {
            settingsPreferences.setOnboardingCompleted(true)
        }
    }

    @After
    fun tearDown() {
        // Signal that tearDown is in progress
        isTearingDown.set(true)

        // Clear tracked listeners list - we don't need to remove them since we're
        // finishing the activity anyway and it will destroy everything.
        registeredListeners.clear()

        val context = ApplicationProvider.getApplicationContext<android.content.Context>()

        // For tests that opened the player, close it first to trigger
        // proper fragment cleanup (onDestroyView -> unbind service).
        try {
            scenario?.onActivity { nowPlaying.close() }
        } catch (_: Exception) {
            // Scenario may already be closed or activity gone
        }

        // Wait for navigation and fragment lifecycle
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()

        // Stop the PlaybackService explicitly.
        // This removes the foreground notification which can block activity destruction.
        try {
            val serviceIntent = Intent(context, PlaybackService::class.java)
            context.stopService(serviceIntent)
        } catch (_: Exception) {
            // Service may not be running, that's fine
        }

        // Wait for service stop to be processed
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()

        // Finish the activity - this triggers cleanup in fragments
        try {
            scenario?.onActivity { activity ->
                activity.finish()
            }
        } catch (_: Exception) {
            // Scenario may already be closed or activity gone
        }

        // Wait for the main thread to process pending messages
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()

        // Attempt to close the scenario without risking a hang (MediaSessionService can block).
        closeScenarioSafely()
        scenario = null
    }

    private fun closeScenarioSafely() {
        val scenarioToClose = scenario ?: return
        val closeLatch = CountDownLatch(1)
        val closeThread = Thread {
            try {
                scenarioToClose.close()
            } catch (_: Throwable) {
                // Ignore close failures; cleanup best-effort
            } finally {
                closeLatch.countDown()
            }
        }
        closeThread.isDaemon = true
        closeThread.start()
        closeLatch.await(CLOSE_TIMEOUT_SECONDS, TimeUnit.SECONDS)
    }

    // region Cold Start Tests

    /**
     * Test cold start with video deep-link.
     *
     * Launches MainActivity with albunyaantube://video/{id} intent.
     * Verifies the player opens expanded with the link's video.
     */
    @Test
    fun coldStart_videoDeepLink_navigatesToPlayer() {
        val videoId = "test_video_123"
        val intent = createDeepLinkIntent("albunyaantube://video/$videoId")

        scenario = ActivityScenario.launch(intent)

        waitForPlayer(videoId)
    }

    @Test
    fun coldStart_httpsWatchDeepLink_navigatesToPlayer() {
        val videoId = "test_video_https"
        val intent = createDeepLinkIntent("https://app.fitrahtube.com/watch/$videoId")

        scenario = ActivityScenario.launch(intent)

        waitForPlayer(videoId)
    }

    @Test
    fun coldStart_httpsApiWatchDeepLink_navigatesToPlayer() {
        val videoId = "test_video_api_https"
        val intent = createDeepLinkIntent("https://app.fitrahtube.com/api/watch/$videoId")

        scenario = ActivityScenario.launch(intent)

        waitForPlayer(videoId)
    }

    /**
     * Test cold start with channel deep-link.
     */
    @Test
    fun coldStart_channelDeepLink_navigatesToChannelDetail() {
        val channelId = "test_channel_456"
        val intent = createDeepLinkIntent("albunyaantube://channel/$channelId")

        scenario = ActivityScenario.launch(intent)

        waitForDestination(R.id.channelDetailFragment, "channelDetailFragment")
    }

    /**
     * Test cold start with playlist deep-link.
     */
    @Test
    fun coldStart_playlistDeepLink_navigatesToPlaylistDetail() {
        val playlistId = "test_playlist_789"
        val intent = createDeepLinkIntent("albunyaantube://playlist/$playlistId")

        scenario = ActivityScenario.launch(intent)

        waitForDestination(R.id.playlistDetailFragment, "playlistDetailFragment")
    }

    /**
     * MainActivity is exported: the destination ids another app puts in a launch intent's navigation extras must not
     * open, or it could start past the splash's sign-in, age and update gates. Followed, this one parks on Update
     * required and the shell never shows.
     */
    @Test
    fun coldStart_navigationExtrasFromAnotherAppOpenNothing() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val intent = Intent(context, MainActivity::class.java)
            .setAction(Intent.ACTION_MAIN)
            .putExtra(NavController.KEY_DEEP_LINK_IDS, intArrayOf(R.id.app_nav_graph, R.id.updateRequiredFragment))

        scenario = ActivityScenario.launch(intent)

        waitForMainShellReady()
        scenario!!.onActivity { activity ->
            val nav = (activity.supportFragmentManager.findFragmentById(R.id.nav_host_fragment) as NavHostFragment).navController
            assertEquals(R.id.mainShellFragment, nav.currentDestination?.id)
            assertFalse(activity.intent.hasExtra(NavController.KEY_DEEP_LINK_IDS))
        }
    }

    // endregion

    // region Warm Start Tests

    /**
     * Test warm start with video deep-link simulating onNewIntent.
     *
     * First launches the app normally, then simulates a deep-link via onNewIntent
     * (which is what happens when SINGLE_TOP activity receives a new intent).
     * Verifies the player opens expanded with the link's video.
     */
    @Test
    fun warmStart_videoDeepLink_navigatesToPlayer() {
        // First, launch app normally
        scenario = ActivityScenario.launch(MainActivity::class.java)
        waitForMainShellReady()

        // Navigate to a different tab to ensure we're not already on player
        scenario?.onActivity { activity ->
            val nestedNavController = getNestedNavController(activity)
            nestedNavController?.navigate(R.id.channelsFragment)
        }
        // scenario.onActivity uses runOnMainSync internally, so navigation is already dispatched

        // Verify we're on channels first
        waitForDestination(R.id.channelsFragment, "channelsFragment")

        // Simulate receiving a deep-link via onNewIntent (warm start scenario)
        // This is what happens when a SINGLE_TOP activity receives a new intent
        val videoId = "test_video_warm_start"
        val deepLinkIntent = createDeepLinkIntent("albunyaantube://video/$videoId")

        scenario?.onActivity { activity ->
            // Directly call onNewIntent to simulate warm start behavior
            activity.onNewIntent(deepLinkIntent)
        }
        // scenario.onActivity uses runOnMainSync internally, intent handling is dispatched

        // Wait for the player
        waitForPlayer(videoId)
    }

    /**
     * Test warm start deep-link while the player is open.
     *
     * The same video again only expands the open player (minimized here, so the wait means something; no new
     * player); another video replaces it.
     */
    @Test
    fun warmStart_videoDeepLink_whileOnPlayer_handlesCorrectly() {
        // Launch with first video deep-link
        val firstVideoId = "first_vid"
        scenario = ActivityScenario.launch(createDeepLinkIntent("albunyaantube://video/$firstVideoId"))
        waitForPlayer(firstVideoId)
        val openId = nowPlaying.state.value.openId

        scenario?.onActivity { nowPlaying.minimize() }
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://video/$firstVideoId")) }
        waitForPlayer(firstVideoId)
        assertEquals(openId, nowPlaying.state.value.openId)

        val secondVideoId = "second_vid"
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://video/$secondVideoId")) }
        waitForPlayer(secondVideoId)
        assertNotEquals(openId, nowPlaying.state.value.openId)
    }

    /** A Short never sits on another Short: a video link after two Short links leaves the one Short and stays open. */
    @Test
    fun warmStart_videoLinkAfterTwoShortLinks_keepsTheVideo() {
        listOf("short_fixture_a", "short_fixture_b").forEach(shortsDetector::remember)
        scenario = ActivityScenario.launch(MainActivity::class.java)
        waitForMainShellReady()
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://video/short_fixture_a")) }
        waitForDestination(R.id.shortsPlayerFragment, "shortsPlayerFragment")
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://video/short_fixture_b")) }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()

        val videoId = "test_video_after_shorts"
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://video/$videoId")) }
        waitForPlayer(videoId)
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
        scenario?.onActivity { assertNotEquals(R.id.shortsPlayerFragment, getNestedNavController(it)?.currentDestination?.id) }
    }

    /** A channel link opens in sight: the expanded player steps aside for it (on a phone, it shrinks). */
    @Test
    fun warmStart_channelLinkUnderExpandedPlayer_minimizesIt() {
        scenario = ActivityScenario.launch(createDeepLinkIntent("albunyaantube://video/test_video_under_channel"))
        waitForPlayer("test_video_under_channel")
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent("albunyaantube://channel/test_channel_456")) }
        waitForDestination(R.id.channelDetailFragment, "channelDetailFragment")
        eventually { assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode) }
    }

    /**
     * A link from another app arrives with NEW_TASK. It opens in place: no task restart, so the mini keeps playing (same
     * open) and the channel shows, with the screen it came from under it for Back.
     */
    @Test
    fun warmStart_outsideChannelLink_keepsTheMiniPlaying() {
        val activity = launchWithPlayer("test_video_mini_outside")
        scenario?.onActivity { nowPlaying.minimize() }
        val openId = nowPlaying.state.value.openId
        scenario?.onActivity { it.onNewIntent(outsideLink("albunyaantube://channel/test_channel_456")) }
        assertOpenedInPlace(activity)
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
        assertEquals(openId, nowPlaying.state.value.openId)
    }

    /** The same outside link under the expanded player: the player steps aside (shrinks), the channel shows. */
    @Test
    fun warmStart_outsideChannelLink_underExpandedPlayer_minimizesIt() {
        val activity = launchWithPlayer("test_video_expanded_outside")
        val openId = nowPlaying.state.value.openId
        scenario?.onActivity { it.onNewIntent(outsideLink("albunyaantube://channel/test_channel_456")) }
        assertOpenedInPlace(activity)
        eventually { assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode) }
        assertEquals(openId, nowPlaying.state.value.openId)
    }

    /** Back with the remote (no touch mode) goes through the activity's one Back handler: out of fullscreen, then shrink. */
    @Test
    fun remoteBackLeavesFullscreenThenMinimizes() {
        launchWithPlayer("test_video_fullscreen_back")
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        fun navShown(): Boolean {
            var shown = false
            scenario?.onActivity { shown = it.findViewById<View>(R.id.mainBottomNav).visibility == View.VISIBLE }
            return shown
        }
        scenario?.onActivity { it.findViewById<View>(R.id.fullscreenButton).performClick() }
        eventually(timeoutMs = 10_000) { assertFalse(navShown()) }
        instrumentation.setInTouchMode(false)
        try {
            instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
            eventually(timeoutMs = 10_000) { assertTrue(navShown()) }
            assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
            instrumentation.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
            eventually { assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode) }
        } finally {
            instrumentation.setInTouchMode(true)
        }
    }

    /** The same link again is not another copy of its screen (Back would walk through each), but it still gets the stage. */
    @Test
    fun theSameLinkAgainOpensNoSecondCopy() {
        launchWithPlayer("test_video_same_link")
        val link = "albunyaantube://channel/test_channel_456"
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent(link)) }
        waitForDestination(R.id.channelDetailFragment, "channelDetailFragment")
        scenario?.onActivity { nowPlaying.expand() }
        scenario?.onActivity { it.onNewIntent(createDeepLinkIntent(link)) }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        scenario?.onActivity { activity ->
            val nav = getNestedNavController(activity)!!
            assertEquals(1, nav.currentBackStack.value.count { it.destination.id == R.id.channelDetailFragment })
        }
        assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
    }

    /**
     * The player keeps the screen on only while it plays. A link delivered to the running activity resumes it, and the
     * platform then re-sends the window's live attributes (keep-on included) as the app's own: closing the player after
     * that must still let the screen sleep.
     */
    @Test
    fun aLinkWhilePlayingThenCloseLetsTheScreenSleep() {
        val activity = launchWithPlayer("test_video_keep_on")
        // Real playback (the fixture never plays): the screen is kept on only while a video plays.
        scenario?.onActivity {
            val shell = (it.supportFragmentManager.findFragmentById(R.id.nav_host_fragment) as NavHostFragment)
                .childFragmentManager.primaryNavigationFragment as MainShellFragment
            val player = shell.childFragmentManager.findFragmentById(R.id.playerOverlay)!!.requireView()
                .findViewById<PlayerView>(R.id.playerView).player as ExoPlayer
            player.playSilence(activity)
        }
        eventually(timeoutMs = 10_000) { assertTrue(keepsScreenOn()) }
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.targetContext.startActivity(outsideLink("albunyaantube://channel/test_channel_456"))
        waitForDestination(R.id.channelDetailFragment, "channelDetailFragment")
        instrumentation.waitForIdleSync()
        scenario?.onActivity { nowPlaying.close() }
        eventually { assertFalse(keepsScreenOn()) }
    }

    /** As the window manager has it: the app's own copy of its window flags is not what the screen obeys. */
    private fun keepsScreenOn(): Boolean {
        val dump = InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand("dumpsys window windows")
            .let { android.os.ParcelFileDescriptor.AutoCloseInputStream(it).bufferedReader().readText() }
        val window = dump.split("Window #").single { MainActivity::class.java.name in it.lineSequence().first() }
        return "KEEP_SCREEN_ON" in window
    }

    /**
     * An app link tapped in another app (a messenger) starts us inside that app's task, without NEW_TASK. It reaches the
     * one MainActivity: a second one would render the same player twice, and either one's finish would close it.
     */
    @Test
    fun linkFromAnotherTask_reachesTheOneMainActivity() = linkFromAnotherTask(callerFlags = 0)

    /** The caller's own flags stay behind: its MULTIPLE_TASK, once NEW_TASK is added, would make a second root. */
    @Test
    fun linkFromAnotherTaskWithMultipleTask_reachesTheOneMainActivity() =
        linkFromAnotherTask(callerFlags = Intent.FLAG_ACTIVITY_MULTIPLE_TASK)

    private fun linkFromAnotherTask(callerFlags: Int) {
        val activity = launchWithPlayer("test_video_other_task")
        val openId = nowPlaying.state.value.openId
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val other = instrumentation.startActivitySync(
            Intent(instrumentation.targetContext, HiltTestActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
        )
        try {
            instrumentation.runOnMainSync {
                other.startActivity(createDeepLinkIntent("albunyaantube://channel/test_channel_456").addFlags(callerFlags))
            }
            instrumentation.waitForIdleSync()
            assertOpenedInPlace(activity)
            // The instance started in the other task hands the link on and finishes.
            eventually {
                var mains = emptySet<MainActivity>()
                instrumentation.runOnMainSync {
                    mains = (Stage.values().toSet() - Stage.DESTROYED)
                        .flatMap { ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(it) }
                        .filterIsInstance<MainActivity>().toSet()
                }
                assertEquals(setOf(activity), mains)
            }
            // Its finish is not the app's: the player stays (stepped aside for the channel).
            assertEquals(NowPlaying.Mode.MINIMIZED, nowPlaying.state.value.mode)
            assertEquals(openId, nowPlaying.state.value.openId)
        } finally {
            instrumentation.runOnMainSync { other.finish() }
        }
    }

    /**
     * The launcher icon over a task that a link started, with another screen above MainActivity (a sign-in): the task
     * comes forward as it was. No second MainActivity on top, and the screen above is kept: from a fresh install too,
     * with no app locale yet, where a hand-off instance's locale apply would be the first to change the configuration
     * and relaunch every screen in the task.
     */
    @Test
    fun launcherIconOverAScreenAbove_keepsItAndTheOneMainActivity() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val locales = instrumentation.targetContext.getSystemService(LocaleManager::class.java)
        locales.applicationLocales = LocaleList.getEmptyLocaleList()
        val activity = launchWithPlayer("test_video_launcher")
        val openId = nowPlaying.state.value.openId
        val monitor = instrumentation.addMonitor(HiltTestActivity::class.java.name, null, false)
        instrumentation.runOnMainSync { activity.startActivity(Intent(activity, HiltTestActivity::class.java)) }
        val above = instrumentation.waitForMonitorWithTimeout(monitor, 5_000)
        assertNotNull(above)
        val second = instrumentation.addMonitor(MainActivity::class.java.name, null, false)
        try {
            instrumentation.targetContext.startActivity(
                Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                    .setClassName(instrumentation.targetContext, MainActivity::class.java.name)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
            )
            // Over a task a link started the system makes a new instance: wait for it, so the check below is not early.
            assertNotNull(instrumentation.waitForMonitorWithTimeout(second, 5_000))
            instrumentation.waitForIdleSync()
            eventually {
                var mains = emptySet<MainActivity>()
                var aboveStage: Stage? = null
                instrumentation.runOnMainSync {
                    val registry = ActivityLifecycleMonitorRegistry.getInstance()
                    mains = (Stage.values().toSet() - Stage.DESTROYED)
                        .flatMap { registry.getActivitiesInStage(it) }
                        .filterIsInstance<MainActivity>().toSet()
                    aboveStage = registry.getLifecycleStageOf(above)
                }
                assertEquals(setOf(activity), mains)
                assertEquals(Stage.RESUMED, aboveStage)
            }
            assertEquals(NowPlaying.Mode.EXPANDED, nowPlaying.state.value.mode)
            assertEquals(openId, nowPlaying.state.value.openId)
        } finally {
            instrumentation.removeMonitor(monitor)
            instrumentation.removeMonitor(second)
            instrumentation.runOnMainSync { above?.finish() }
            locales.applicationLocales = LocaleList.getEmptyLocaleList()
        }
    }

    private fun launchWithPlayer(videoId: String): MainActivity {
        scenario = ActivityScenario.launch(createDeepLinkIntent("albunyaantube://video/$videoId"))
        waitForPlayer(videoId)
        var activity: MainActivity? = null
        scenario?.onActivity { activity = it }
        return activity!!
    }

    private fun outsideLink(uri: String) = createDeepLinkIntent(uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /** The channel in the same activity, not a restarted one, with a screen under it for Back. */
    private fun assertOpenedInPlace(activity: MainActivity) {
        // On this activity itself: the scenario may track an instance that only passed the link on.
        eventually(timeoutMs = 10_000) {
            var finishing = true
            var destination: Int? = null
            var under: Any? = null
            InstrumentationRegistry.getInstrumentation().runOnMainSync {
                finishing = activity.isFinishing
                val nav = getNestedNavController(activity)
                destination = nav?.currentDestination?.id
                under = nav?.previousBackStackEntry
            }
            assertFalse(finishing)
            assertEquals(R.id.channelDetailFragment, destination)
            assertNotNull(under)
        }
    }

    // endregion

    // region Edge Cases

    /**
     * Test that unrecognized deep-link path doesn't crash the app and doesn't navigate.
     *
     * Sends a deep-link with a valid host (video) but invalid path structure that
     * doesn't match the nav graph's expected pattern (albunyaantube://video/{videoId}).
     *
     * The manifest intent-filter only accepts hosts: video, channel, playlist.
     * Using an invalid host like "unknown" would throw ActivityNotFoundException.
     * Instead, we use a valid host with an extra/invalid path segment that won't
     * match the navigation graph's deepLink pattern.
     *
     * The app should remain stable (not crash) and the destination should remain unchanged.
     */
    @Test
    fun unrecognizedDeepLinkPath_doesNotCrash() {
        // Launch app normally first
        scenario = ActivityScenario.launch(MainActivity::class.java)
        waitForMainShellReady()

        // Store initial destination to verify it remains unchanged after invalid deep-link
        val initialDestRef = AtomicReference<Int?>()
        scenario?.onActivity { activity ->
            initialDestRef.set(getNestedNavController(activity)?.currentDestination?.id)
        }

        val initialDestination = initialDestRef.get()
        assertNotNull("Initial destination should be set", initialDestination)

        // Send deep-link with valid host but invalid path structure via onNewIntent.
        // Navigation graph expects: albunyaantube://video/{videoId}
        // We send: albunyaantube://video/some_id/extra/invalid/segments
        // This matches the manifest intent-filter (host=video) but won't match
        // the nav graph's deepLink pattern, so handleDeepLink() should gracefully
        // fail without crashing or navigating.
        val invalidPathIntent = Intent(
            Intent.ACTION_VIEW,
            Uri.parse("albunyaantube://video/some_id/extra/invalid/segments")
        )
        invalidPathIntent.setPackage(
            ApplicationProvider.getApplicationContext<android.content.Context>().packageName
        )
        invalidPathIntent.addCategory(Intent.CATEGORY_DEFAULT)
        invalidPathIntent.addCategory(Intent.CATEGORY_BROWSABLE)

        scenario?.onActivity { activity ->
            // Simulate receiving the invalid deep-link via onNewIntent
            activity.onNewIntent(invalidPathIntent)
        }
        // scenario.onActivity uses runOnMainSync internally, intent handling is dispatched

        // App should be running normally without crash - verify activity is still in valid state
        assertTrue(
            "Activity should be in RESUMED or STARTED state after invalid deep-link",
            scenario?.state == Lifecycle.State.RESUMED || scenario?.state == Lifecycle.State.STARTED
        )

        // Verify nested nav controller still exists and destination is unchanged
        // (invalid deep-link should not navigate anywhere)
        val verifyResult = AtomicBoolean(false)
        scenario?.onActivity { activity ->
            val nestedNavController = getNestedNavController(activity)
            if (nestedNavController != null) {
                val currentDestination = nestedNavController.currentDestination?.id
                verifyResult.set(currentDestination == initialDestination)
            }
        }

        assertTrue(
            "Destination should remain unchanged after invalid deep-link (no navigation should occur)",
            verifyResult.get()
        )
        // Nor does it open the player.
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        assertEquals(NowPlaying.Mode.NONE, nowPlaying.state.value.mode)
    }

    // endregion

    // region Helper Methods

    /**
     * Create an ACTION_VIEW intent with the given deep-link URI.
     */
    private fun createDeepLinkIntent(uriString: String): Intent {
        return Intent(Intent.ACTION_VIEW, Uri.parse(uriString)).apply {
            setPackage(ApplicationProvider.getApplicationContext<android.content.Context>().packageName)
            addCategory(Intent.CATEGORY_DEFAULT)
            addCategory(Intent.CATEGORY_BROWSABLE)
        }
    }

    /**
     * Wait for MainShellFragment to be displayed and its nested nav controller to be ready.
     * Uses CountDownLatch with NavController.OnDestinationChangedListener for deterministic,
     * timeout-bounded waits without polling loops.
     *
     * Strategy:
     * 1. First check if nested nav controller is already available (MainShell already displayed)
     * 2. If not, register a destination listener on the main NavController waiting for mainShellFragment
     * 3. Once mainShellFragment is reached, wait briefly for nested NavHost to initialize
     */
    private fun waitForMainShellReady() {
        if (isTearingDown.get()) {
            return
        }

        scenario?.moveToState(Lifecycle.State.RESUMED)

        val mainShellLatch = CountDownLatch(1)
        val nestedNavReady = AtomicBoolean(false)

        scenario?.onActivity { activity ->
            if (isTearingDown.get()) {
                mainShellLatch.countDown()
                return@onActivity
            }

            // Check if nested nav controller is already available
            if (getNestedNavController(activity) != null) {
                nestedNavReady.set(true)
                mainShellLatch.countDown()
                return@onActivity
            }

            // Get the main nav controller and wait for mainShellFragment destination
            val mainNavHost = activity.supportFragmentManager
                .findFragmentById(R.id.nav_host_fragment) as? NavHostFragment

            if (mainNavHost == null) {
                mainShellLatch.countDown()
                return@onActivity
            }

            val mainNavController = mainNavHost.navController

            // Check if we're already at mainShellFragment
            if (mainNavController.currentDestination?.id == R.id.mainShellFragment) {
                // MainShellFragment is current destination, but nested nav might not be ready yet
                // Register a listener for any destination change in nested nav (once available)
                nestedNavReady.set(true)
                mainShellLatch.countDown()
                return@onActivity
            }

            // Register listener to wait for mainShellFragment
            val listener = NavController.OnDestinationChangedListener { _, destination, _ ->
                if (destination.id == R.id.mainShellFragment) {
                    nestedNavReady.set(true)
                    mainShellLatch.countDown()
                }
            }
            mainNavController.addOnDestinationChangedListener(listener)
            registeredListeners.add(mainNavController to listener)

            // Re-check in case navigation happened between check and listener registration
            if (mainNavController.currentDestination?.id == R.id.mainShellFragment) {
                nestedNavReady.set(true)
                mainShellLatch.countDown()
            }
        }

        // Wait for mainShellFragment with timeout
        val reachedMainShell = mainShellLatch.await(NAVIGATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)

        if (!reachedMainShell) {
            throw AssertionError("MainShellFragment should be reached within timeout")
        }

        if (!nestedNavReady.get()) {
            throw AssertionError("MainShellFragment navigation failed")
        }

        // Now wait for nested nav controller to be available (fragment view creation)
        val nestedNavLatch = CountDownLatch(1)
        val nestedNavFound = AtomicBoolean(false)

        scenario?.onActivity { activity ->
            if (getNestedNavController(activity) != null) {
                nestedNavFound.set(true)
                nestedNavLatch.countDown()
            } else {
                // Post a check after the current frame to allow fragment view creation
                activity.window.decorView.post {
                    if (getNestedNavController(activity) != null) {
                        nestedNavFound.set(true)
                    }
                    nestedNavLatch.countDown()
                }
            }
        }

        nestedNavLatch.await(NAVIGATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)

        // Final verification - check once more via scenario.onActivity
        if (!nestedNavFound.get()) {
            scenario?.onActivity { activity ->
                nestedNavFound.set(getNestedNavController(activity) != null)
            }
        }

        assertTrue("Nested NavController should be available after MainShellFragment is displayed", nestedNavFound.get())
    }

    /**
     * Wait for the nested NavController to reach the expected destination.
     * Uses CountDownLatch with NavController.OnDestinationChangedListener for deterministic waits.
     *
     * First waits for the MainShellFragment to be ready (polling), then registers a listener
     * for navigation changes.
     *
     * @param expectedDestinationId The R.id of the expected destination
     * @param destinationName Human-readable name for error messages
     */
    private fun waitForDestination(expectedDestinationId: Int, destinationName: String) {
        if (isTearingDown.get()) {
            return // Exit early if tearDown is in progress
        }

        scenario?.moveToState(Lifecycle.State.RESUMED)

        // First, wait for MainShellFragment to be ready (nav controller available)
        waitForMainShellReady()

        val navigationLatch = CountDownLatch(1)
        val lastSeenDestination = AtomicInteger(-1)
        val setupSuccessful = AtomicBoolean(false)

        // Register listener via scenario.onActivity which handles main thread synchronization
        scenario?.onActivity { activity ->
            if (isTearingDown.get()) {
                return@onActivity
            }

            try {
                val navController = getNestedNavController(activity)
                if (navController == null) {
                    return@onActivity
                }

                // Check current destination first
                val currentDest = navController.currentDestination?.id ?: -1
                lastSeenDestination.set(currentDest)
                if (currentDest == expectedDestinationId) {
                    navigationLatch.countDown()
                    setupSuccessful.set(true)
                    return@onActivity
                }

                // Register listener for future changes
                val listener = NavController.OnDestinationChangedListener { _, destination, _ ->
                    lastSeenDestination.set(destination.id)
                    if (destination.id == expectedDestinationId) {
                        navigationLatch.countDown()
                    }
                }
                navController.addOnDestinationChangedListener(listener)
                registeredListeners.add(navController to listener)
                setupSuccessful.set(true)

                // Re-check in case navigation happened between our check and listener registration
                val recheckDest = navController.currentDestination?.id ?: -1
                lastSeenDestination.set(recheckDest)
                if (recheckDest == expectedDestinationId) {
                    navigationLatch.countDown()
                }
            } catch (e: Exception) {
                // Log but don't crash setup - await() will timeout if navigation doesn't happen
                android.util.Log.w("DeepLinkNavigationTest", "Failed to set up destination listener", e)
            }
        }

        // Wait for navigation to complete
        val reachedDestination = navigationLatch.await(NAVIGATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)

        assertTrue(
            "Expected destination $destinationName (id=$expectedDestinationId) but was ${lastSeenDestination.get()}. Setup successful: ${setupSuccessful.get()}",
            reachedDestination
        )
    }

    /** Wait for the shell, then for the player expanded with [videoId]. */
    private fun waitForPlayer(videoId: String) {
        waitForMainShellReady()
        eventually(timeoutMs = NAVIGATION_TIMEOUT_SECONDS * 1_000) {
            val state = nowPlaying.state.value
            assertEquals(NowPlaying.Mode.EXPANDED, state.mode)
            assertEquals(videoId, state.args?.getString("videoId"))
        }
    }

    /**
     * Get the nested NavController from MainActivity.
     *
     * The app uses a two-level navigation:
     * 1. Main NavController (nav_graph.xml): splash → onboarding → mainShellFragment
     * 2. Nested NavController (main_tabs_nav.xml): tabs and detail screens
     *
     * Deep-links target the nested controller since destinations are defined in main_tabs_nav.xml.
     */
    private fun getNestedNavController(activity: MainActivity): NavController? {
        val mainNavHost = activity.supportFragmentManager
            .findFragmentById(R.id.nav_host_fragment) as? NavHostFragment
            ?: return null

        val mainShellFragment = mainNavHost.childFragmentManager
            .primaryNavigationFragment as? MainShellFragment
            ?: return null

        val nestedNavHost = mainShellFragment.childFragmentManager
            .findFragmentById(R.id.main_shell_nav_host) as? NavHostFragment
            ?: return null

        return nestedNavHost.navController
    }

    // endregion
}
