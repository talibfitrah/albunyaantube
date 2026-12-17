package com.albunyaan.tube.ui

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.content.IntentSender
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import androidx.annotation.VisibleForTesting
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.appcompat.app.AppCompatDelegate
import androidx.core.os.BundleCompat
import androidx.core.os.bundleOf
import androidx.core.view.WindowCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.navigation.NavController
import androidx.navigation.fragment.NavHostFragment
import androidx.navigation.navOptions
import com.albunyaan.tube.BuildConfig
import com.albunyaan.tube.R
import com.albunyaan.tube.auth.AccountRepository
import com.albunyaan.tube.auth.AccountStatusEvent
import com.albunyaan.tube.auth.AuthState
import com.albunyaan.tube.auth.AuthRepository
import com.albunyaan.tube.data.sync.SyncManager
import com.albunyaan.tube.databinding.ActivityMainBinding
import com.albunyaan.tube.download.DownloadNotificationPermission
import com.albunyaan.tube.locale.LocaleManager
import com.albunyaan.tube.player.PlaybackService
import com.albunyaan.tube.preferences.SettingsPreferences
import com.albunyaan.tube.ui.player.NowPlaying
import com.albunyaan.tube.ui.player.PlayerFragment
import com.albunyaan.tube.update.MinVersionGate
import com.albunyaan.tube.util.DeviceConfig
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.firebase.auth.FirebaseAuth
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import javax.inject.Inject
import javax.inject.Named

/**
 * P3-T2: Main activity with Hilt DI support
 *
 * Handles deep links via albunyaantube:// scheme:
 * - albunyaantube://video/{videoId} → the player (NowPlaying), or the Shorts player for a Short
 * - albunyaantube://channel/{channelId} → ChannelDetailFragment
 * - albunyaantube://playlist/{playlistId} → PlaylistDetailFragment
 */
@AndroidEntryPoint
class MainActivity : AppCompatActivity() {

    private lateinit var binding: ActivityMainBinding

    private val navController: NavController by lazy {
        val host = supportFragmentManager.findFragmentById(R.id.nav_host_fragment) as NavHostFragment
        host.navController
    }

    // Track pending navigation listener to prevent memory leaks
    private var pendingNavigationListener: NavController.OnDestinationChangedListener? = null
    /** A link taken by [handleDeepLink] and not opened yet: kept across a recreation (theme, locale) before the shell. */
    private var pendingDeepLink: Intent? = null

    /**
     * ANDROID-PLAY-02: single POST_NOTIFICATIONS launcher for every download
     * entry point. Registered as a field initializer because the ActivityResult
     * API requires registration before the activity reaches STARTED; the three
     * fragments that start downloads (player, shorts, playlist) all live in this
     * one activity, so they route through [requestNotificationPermissionForDownload]
     * instead of each registering their own launcher.
     *
     * The result is intentionally ignored: a denied notification permission must
     * not stop the download, it only means the progress notification is lost.
     */
    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { /* download proceeds either way */ }

    /**
     * Ask for notification permission at the moment a download starts. No-op on
     * API < 33 and when already granted; the OS itself no-ops after the user has
     * permanently denied, so no extra "already asked" bookkeeping is needed.
     */
    fun requestNotificationPermissionForDownload() {
        if (DownloadNotificationPermission.shouldRequest(this)) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    /** This instance was not the task's root and went at once: its finish is not the app's. */
    private var handedOff = false

    // Track initial theme/locale applied at startup for correction check
    private var startupTheme: String? = null
    private var startupLocale: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        intent?.dropNavigationExtras()
        // An instance that hands off (below) changes no app-wide setting on its way out: with the root's delegate alive,
        // its locale apply is the one that commits after a fresh install, and that relaunches every screen in the task.
        val root = isTaskRoot
        if (root) {
            // Apply stored locale and theme before super.onCreate to ensure proper settings
            // These use timeouts to avoid blocking cold start - values may be defaults if DataStore was slow
            startupLocale = LocaleManager.applyStoredLocaleWithResult(this)
            startupTheme = applyStoredThemeWithResult()
        }

        super.onCreate(savedInstanceState)
        // One MainActivity, the root of the app's task: a second one would render the one player twice, and its finish
        // would close it. Not the root, go before any shell exists:
        // - a link tapped in another app (a messenger) lands in that app's task: hand it to the app's own task (its
        //   root gets it in onNewIntent, or a fresh one starts);
        // - the launcher icon (or a plain open) over a task that a link started, with a screen above the root (a
        //   sign-in): the system has already brought that task forward, so just go.
        // Not singleTask: that clears the screens above the root on every return to the app.
        // Only our flags go with it (a caller's MULTIPLE_TASK would make a second root), and only once: if no root takes
        // it, the instance it makes is not the root either and must not pass it on again.
        if (!root) {
            handedOff = true
            if (intent?.action == Intent.ACTION_VIEW && !intent.getBooleanExtra(EXTRA_HANDED_OFF, false)) {
                startActivity(
                    Intent(intent)
                        .setFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                        .putExtra(EXTRA_HANDED_OFF, true)
                )
            }
            finish()
            return
        }
        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)
        configureSystemBars()
        navController // trigger lazy init if toolbar needed later

        // Any recreation (process death, locale, uiMode or font change) restores the back stack
        // without the splash, so re-check the cached floor here. The NavHostFragment restored its
        // back stack in super.onCreate, so its graph is set.
        if (navController.currentDestination?.id != R.id.updateRequiredFragment &&
            SplashRouter.restoreBlockedByMinVersion(savedInstanceState != null) {
                minVersionGate.decideFromCache(BuildConfig.VERSION_NAME)
            }
        ) {
            navController.navigate(
                R.id.updateRequiredFragment,
                null,
                navOptions {
                    popUpTo(R.id.app_nav_graph) { inclusive = true }
                    launchSingleTop = true
                },
            )
        }

        // Handle intent only on fresh launch (not recreation); a recreation re-takes only a link not opened yet.
        if (savedInstanceState == null) {
            intent?.let { pendingIntent ->
                binding.root.post {
                    handleIntent(pendingIntent)
                }
            }
        } else {
            BundleCompat.getParcelable(savedInstanceState, KEY_PENDING_DEEP_LINK, Intent::class.java)
                ?.let { link -> binding.root.post { handleDeepLink(link) } }
        }

        observeAccountStatusEvents()
        observeSignedOut()
        // A local: the callback outlives this Activity in appScope (sync bind), so it must not hold `this`.
        val auth = firebaseAuth
        SplashRouter.restoreAccount(
            savedInstanceState != null, accountRepository, appScope,
            { auth.currentUser?.uid }, syncManager::bind,
        )

        // Handle back press for nested navigation
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                val currentFragment = supportFragmentManager.findFragmentById(R.id.nav_host_fragment)
                    ?.childFragmentManager?.primaryNavigationFragment

                // If we're in MainShellFragment, the player takes Back first, then the nested navigation
                if (currentFragment is MainShellFragment) {
                    if (currentFragment.handleBack()) return
                    val mainShellNavHost = currentFragment.childFragmentManager
                        .findFragmentById(R.id.main_shell_nav_host) as? NavHostFragment
                    val nestedNavController = mainShellNavHost?.navController

                    if (nestedNavController != null) {
                        // Try to pop the nested back stack first
                        if (nestedNavController.popBackStack()) {
                            return
                        }
                        // If we're on a root tab and can't pop, finish the activity
                        // (user can use bottom nav to switch tabs)
                    }
                }

                // Default behavior: try to navigate up in main nav controller, or finish activity
                if (!navController.navigateUp()) {
                    finish()
                }
            }
        })
    }

    /**
     * Plan B (ANDROID-AUTH-01) T6: observe Plan A 403 events from
     * [com.albunyaan.tube.auth.AccountStatusInterceptor]. Shows a terminal
     * dialog and routes the user back to sign-in. The interceptor already
     * called [com.google.firebase.auth.FirebaseAuth.signOut] BEFORE emitting,
     * so by the time this collector fires, [AuthRepository.authState] is
     * already SignedOut.
     */
    private fun observeAccountStatusEvents() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                authRepository.accountStatusEvents.collect { event ->
                    // Cubic R-final5 P1 — SignedOut is user-initiated; no
                    // terminal dialog. Reserved for sync subsystem unbind
                    // (wired in SyncModule). All other events still surface
                    // the dialog explaining why the user was bounced out.
                    if (event !is AccountStatusEvent.SignedOut) {
                        showAccountStatusDialog(event)
                    }
                }
            }
        }
    }

    /**
     * Whatever signs the user out mid-session (revalidation 401, Firebase
     * force sign-out, 403 envelope, Settings/Me), stop all playback and Cast,
     * then route off content to sign-in with the back
     * stack cleared — the same navigation Settings' sign-out uses. Collecting
     * on STARTED also catches a sign-out that happened while backgrounded.
     */
    private fun observeSignedOut() {
        // Stop playback at once on a sign-out, even while backgrounded: audio
        // must not outlive the account. Navigation below waits for STARTED;
        // this doesn't. Transition only — the player lives in this activity's
        // PlayerFragment, so a sign-out while no activity existed left nothing
        // local playing.
        lifecycleScope.launch {
            var previous: AuthState? = null
            authRepository.authState.collect { state ->
                if (SplashRouter.isSignOut(previous, state)) {
                    PlaybackService.stopForSignOut(this@MainActivity)
                    nowPlaying.close()
                }
                previous = state
            }
        }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                authRepository.authState.collect { state ->
                    if (SplashRouter.leaveForSignIn(
                            signedIn = state is AuthState.SignedIn,
                            currentDestination = navController.currentDestination?.id,
                        )
                    ) navigateToSignIn()
                }
            }
        }
    }

    private fun showAccountStatusDialog(event: AccountStatusEvent) {
        val (titleRes, bodyRes) = when (event) {
            AccountStatusEvent.Blocked ->
                R.string.account_blocked_title to R.string.account_blocked_body
            AccountStatusEvent.Deleted ->
                R.string.account_deleted_title to R.string.account_deleted_body
            // Filtered out before reaching this dialog (see observeAccountStatusEvents).
            // Branch present to keep the `when` exhaustive at compile time.
            AccountStatusEvent.SignedOut ->
                R.string.account_blocked_title to R.string.account_blocked_body
        }
        MaterialAlertDialogBuilder(this)
            .setTitle(titleRes)
            .setMessage(bodyRes)
            .setPositiveButton(R.string.ok) { _, _ -> navigateToSignIn() }
            .setCancelable(false)
            .show()
    }

    private fun navigateToSignIn() {
        try {
            val nav = navController
            if (SplashRouter.mayRouteToSignIn(nav.currentDestination?.id)) {
                nav.navigate(
                    R.id.signInFragment,
                    null,
                    navOptions {
                        popUpTo(R.id.app_nav_graph) { inclusive = true }
                    },
                )
            }
        } catch (e: Exception) {
            if (BuildConfig.DEBUG) {
                android.util.Log.e("MainActivity", "Failed to navigate to sign-in after 403", e)
            }
        }
    }

    /** Home, Recents or another app over a playing video: it floats on (`PlayerFragment.enterPictureInPictureOnLeave`). */
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (openingOwnScreen) {
            openingOwnScreen = false
            return
        }
        val shell = supportFragmentManager.findFragmentById(R.id.nav_host_fragment)
            ?.childFragmentManager?.primaryNavigationFragment as? MainShellFragment
        (shell?.childFragmentManager?.findFragmentById(R.id.playerOverlay) as? PlayerFragment)?.enterPictureInPictureOnLeave()
    }

    /**
     * Before Android 12 the leave hint also comes for a screen the app opens itself (a share sheet, Google's consent, whose
     * PendingIntent takes no flags): that is not the user leaving, so the video does not float. Android 12+ floats only on
     * the system's Home, not for a screen the app opens, opaque or not (checked on Android 14 and 16).
     */
    @VisibleForTesting
    internal var openingOwnScreen = false
        private set

    private inline fun openOwnScreen(start: () -> Unit) {
        openingOwnScreen = true
        try {
            start()
        } catch (e: Exception) { // a start that failed (IntentSender.SendIntentException) left nothing open
            openingOwnScreen = false
            throw e
        }
    }

    @Deprecated("Fragments and result launchers still start through it")
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) =
        openOwnScreen { super.startActivityForResult(intent, requestCode, options) }

    @Deprecated("IntentSender result launchers still start through it")
    override fun startIntentSenderForResult(
        intent: IntentSender, requestCode: Int, fillInIntent: Intent?, flagsMask: Int, flagsValues: Int, extraFlags: Int, options: Bundle?,
    ) = openOwnScreen { super.startIntentSenderForResult(intent, requestCode, fillInIntent, flagsMask, flagsValues, extraFlags, options) }

    public override fun onNewIntent(intent: Intent) {
        intent.dropNavigationExtras()
        super.onNewIntent(intent)
        setIntent(intent) // Update intent for future reference
        handleIntent(intent)
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null) return

        when (intent.action) {
            PlaybackService.ACTION_OPEN_PLAYER -> handleOpenPlayerIntent()
            Intent.ACTION_VIEW -> handleDeepLink(intent)
        }
    }

    /**
     * Handle ACTION_OPEN_PLAYER from PlaybackService notification.
     *
     * Uses PlaybackService.activeVideoId (the actual playing video) to determine behavior.
     *
     * **Behavior:**
     * - If the player is open (expanded or minimized) → expand it (its ViewModel has state)
     * - Else if activeVideoId is available → open the player with videoId arg
     * - If activeVideoId is null (process death, race condition) → don't open, just bring to foreground
     *
     * **Process death handling:**
     * After process death, activeVideoId will be null since it's in-memory state.
     * In this case, we don't navigate to an empty player. The user will see the last
     * visible screen (likely home) and can start fresh playback. This is intentional:
     * media playback state doesn't survive process death in this architecture.
     */
    private fun handleOpenPlayerIntent() {
        // The open player is the one playing: it comes back expanded. The shell shows it whenever it is up.
        if (nowPlaying.state.value.mode != NowPlaying.Mode.NONE) return nowPlaying.expand()

        // Get the actual currently playing video from service state
        val activeVideoId = PlaybackService.activeVideoId
        if (BuildConfig.DEBUG) {
            android.util.Log.d("MainActivity", "handleOpenPlayerIntent: hasActiveVideo=${!activeVideoId.isNullOrBlank()}")
        }

        // If no active video, don't open - just bring app to foreground
        // This handles process death gracefully (user sees last screen, not empty player)
        if (activeVideoId.isNullOrBlank()) {
            if (BuildConfig.DEBUG) {
                android.util.Log.d("MainActivity", "No active video, just bringing app to foreground")
            }
            return
        }
        nowPlaying.open(bundleOf("videoId" to activeVideoId))
    }

    /**
     * Handle ACTION_VIEW deep links (albunyaantube:// scheme).
     * A video opens in the player (NowPlaying); the other links are defined in main_tabs_nav.xml, hosted in MainShellFragment.
     */
    private fun handleDeepLink(activityIntent: Intent) {
        val uri = activityIntent.data ?: return
        // This handler is the link's one owner. The tabs graph's NavController also opens the activity's link by itself
        // when it is first set, which opened a cold-start video link twice (and a Short in both players): it gets none.
        val intent = Intent(activityIntent)
        activityIntent.data = null
        pendingDeepLink = intent
        if (BuildConfig.DEBUG) {
            // Log scheme and host only, not the path which may contain user-specific IDs
            android.util.Log.d("MainActivity", "Handling deep link: ${uri.scheme}://${uri.host}/...")
        }
        // A video link (albunyaantube://video/{id}, .../watch/{id}) to a Short opens the Shorts player, as every tap does.
        val segments = uri.pathSegments
        val videoId = when {
            // Exactly one segment: albunyaantube://video/{id}/extra matched no link before, and opens nothing.
            uri.scheme == "albunyaantube" && uri.host == "video" -> segments.singleOrNull()
            segments.size >= 2 && segments[segments.size - 2] == "watch" -> segments.last()
            else -> null
        }
        // In place, over the screen shown, so Back returns to it: handleDeepLink restarts the task for a NEW_TASK intent
        // (every link from another app), which finished this activity and the player with it.
        if (videoId.isNullOrBlank()) return openDeepLink(uri) { nav ->
            // The same link again is not another copy of the screen it opened (Back would walk through each); it still
            // gets the stage, as the navigate would give it.
            val shown = nav.currentBackStackEntry?.arguments
                ?.let { BundleCompat.getParcelable(it, NavController.KEY_DEEP_LINK_INTENT, Intent::class.java) }?.data
            if (shown == uri) nowPlaying.stepAside(DeviceConfig.isTV(this)) else if (nav.graph.hasDeepLink(uri)) nav.navigate(uri)
        }
        lifecycleScope.launch {
            val isShort = shortsDetector.isShort(videoId) == true
            openDeepLink(uri) { nav ->
                if (isShort) {
                    nav.navigate(R.id.action_global_shortsPlayerFragment, com.albunyaan.tube.ui.shorts.VideoOpener.shortsArgs(videoId))
                } else {
                    nowPlaying.open(bundleOf("videoId" to videoId))
                }
            }
        }
    }

    private fun openDeepLink(uri: android.net.Uri, openLink: (NavController) -> Unit) {
        val open = { nav: NavController -> pendingDeepLink = null; openLink(nav) }
        try {
            val currentDest = navController.currentDestination?.id
            if (currentDest == R.id.mainShellFragment) {
                // We're already in the app, route to nested nav controller
                val nestedNav = getNestedNavController()
                if (nestedNav != null) {
                    open(nestedNav)
                } else {
                    // Nested nav not ready yet, wait for it
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("MainActivity", "Nested nav not ready for deep link, waiting")
                    }
                    waitForNestedNavControllerThenExecute(
                        action = { controller -> open(controller) }
                    )
                }
            } else {
                // Splash, onboarding, sign-in or a transition: wait for the shell, however long (a sign-in included).
                waitForMainShellThenNavigate { nestedNavController ->
                    open(nestedNavController)
                }
            }
        } catch (e: Exception) {
            if (BuildConfig.DEBUG) {
                // Only log URI scheme/host in debug, not full path with IDs
                android.util.Log.e("MainActivity", "Failed to handle deep link: ${uri.scheme}://${uri.host}/...", e)
            }
        }
    }

    /**
     * Get the nested NavController from MainShellFragment.
     */
    private fun getNestedNavController(): NavController? {
        val mainShellFragment = supportFragmentManager.findFragmentById(R.id.nav_host_fragment)
            ?.childFragmentManager?.primaryNavigationFragment as? MainShellFragment

        val mainShellNavHost = mainShellFragment?.childFragmentManager
            ?.findFragmentById(R.id.main_shell_nav_host) as? NavHostFragment

        return mainShellNavHost?.navController
    }

    /**
     * Wait for MainShellFragment to be the current destination, then execute the navigation action.
     * Uses event-driven approach: posts to decorView to wait for fragment view creation,
     * then polls briefly for nested nav controller availability.
     *
     * Note: If multiple navigation requests arrive quickly, only the latest one is honored.
     * This is intentional - when rapid intents arrive (e.g., from notifications), the user
     * typically wants the most recent action, not a queue of old ones. Executing stale
     * navigation actions could lead to confusing UX.
     */
    private fun waitForMainShellThenNavigate(action: (NavController) -> Unit) {
        // Remove any existing pending listener to avoid leaks and prevent stale actions
        pendingNavigationListener?.let { navController.removeOnDestinationChangedListener(it) }

        val listener = object : NavController.OnDestinationChangedListener {
            override fun onDestinationChanged(controller: NavController, destination: androidx.navigation.NavDestination, arguments: Bundle?) {
                if (destination.id == R.id.mainShellFragment) {
                    // Remove listener to prevent repeated calls
                    controller.removeOnDestinationChangedListener(this)
                    pendingNavigationListener = null
                    // Wait for fragment view creation via decorView.post(), then check for nested nav
                    waitForNestedNavControllerThenExecute(action)
                }
            }
        }
        pendingNavigationListener = listener
        navController.addOnDestinationChangedListener(listener)
    }

    /**
     * Wait for nested nav controller to become available, then execute the action.
     * Uses decorView.post() to wait for fragment view creation, with retry logic
     * for cases where the nested NavHost isn't immediately available.
     */
    private fun waitForNestedNavControllerThenExecute(
        action: (NavController) -> Unit,
        retryCount: Int = 0
    ) {
        val maxRetries = 5

        // Guard against activity being destroyed during async wait
        if (isFinishing || isDestroyed) {
            if (BuildConfig.DEBUG) {
                android.util.Log.d("MainActivity", "Activity finishing/destroyed, skipping nested nav wait")
            }
            return
        }

        // Post to decorView to wait for current frame's layout/view creation
        window.decorView.post {
            // Re-check lifecycle state inside posted runnable
            if (isFinishing || isDestroyed) {
                if (BuildConfig.DEBUG) {
                    android.util.Log.d("MainActivity", "Activity finishing/destroyed during wait, aborting")
                }
                return@post
            }

            try {
                val nestedNavController = getNestedNavController()
                if (nestedNavController != null) {
                    action(nestedNavController)
                } else if (retryCount < maxRetries) {
                    // Nested nav not ready yet, retry after next frame
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("MainActivity", "Nested nav not ready, retry ${retryCount + 1}/$maxRetries")
                    }
                    waitForNestedNavControllerThenExecute(action, retryCount + 1)
                } else {
                    if (BuildConfig.DEBUG) {
                        android.util.Log.e("MainActivity", "Nested nav controller not available after $maxRetries retries")
                    }
                }
            } catch (e: Exception) {
                if (BuildConfig.DEBUG) {
                    android.util.Log.e("MainActivity", "Navigation failed after waiting for mainShell", e)
                }
            }
        }
    }

    /** Plan B (ANDROID-AUTH-01) T6: source of the 403 BLOCKED/DELETED stream from interceptors. */
    @Inject
    lateinit var authRepository: AuthRepository

    // A process-death restore skips the splash: SplashRouter.restoreAccount.
    @Inject lateinit var accountRepository: AccountRepository
    @Inject lateinit var firebaseAuth: FirebaseAuth
    @Inject lateinit var syncManager: SyncManager
    @Inject @Named("applicationScope") lateinit var appScope: CoroutineScope
    @Inject lateinit var minVersionGate: MinVersionGate
    @Inject lateinit var shortsDetector: com.albunyaan.tube.data.shorts.ShortsDetector
    @Inject lateinit var nowPlaying: NowPlaying

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        pendingDeepLink?.let { outState.putParcelable(KEY_PENDING_DEEP_LINK, it) }
    }

    override fun onDestroy() {
        // Clean up any pending navigation listener to prevent leaks
        pendingNavigationListener?.let { navController.removeOnDestinationChangedListener(it) }
        pendingNavigationListener = null
        // NowPlaying outlives the activity: backing out of the app must not bring the player back at the next launch.
        // A recreate (not finishing) keeps it.
        if (isFinishing && !handedOff) nowPlaying.close()
        super.onDestroy()
    }

    override fun onResume() {
        super.onResume()
        openingOwnScreen = false
        // Verify that startup theme/locale are correct (in case timeout caused fallback)
        // This happens after the initial fast startup, so we can take more time to read DataStore
        verifyAndCorrectStartupSettings()
    }

    override fun onSupportNavigateUp(): Boolean {
        return navController.navigateUp() || super.onSupportNavigateUp()
    }

    /**
     * Verify startup settings and correct if the cache gave wrong values.
     * This runs in onResume() which is after the Activity is visible, so any correction
     * will cause a brief flash but ensures the user's preferred settings are applied.
     *
     * Uses lifecycleScope to avoid blocking the main thread while visible.
     * We only do this check once per Activity instance (startupTheme/startupLocale are nulled after check).
     *
     * Safety considerations:
     * - Lifecycle checks before each operation to prevent crashes if activity is finishing
     * - Cache is updated after reading from DataStore to prevent recreation loops
     * - Recreation only happens if stored value differs from what was applied at startup
     */
    private fun verifyAndCorrectStartupSettings() {
        val appliedTheme = startupTheme
        val appliedLocale = startupLocale

        // Only check once per Activity instance (prevents concurrent coroutines on rapid pause/resume)
        if (appliedTheme == null && appliedLocale == null) return

        // Clear the startup values immediately to prevent race conditions
        startupTheme = null
        startupLocale = null

        val preferences = SettingsPreferences(this)

        // Read actual stored values asynchronously to avoid blocking UI
        lifecycleScope.launch {
            try {
                // Check activity is still valid before reading DataStore
                if (isFinishing || isDestroyed) return@launch

                // Check theme
                if (appliedTheme != null) {
                    val storedTheme = preferences.theme.first()

                    // Update cache to prevent future mismatches (even if values match)
                    SettingsPreferences.updateThemeCache(this@MainActivity, storedTheme)

                    if (storedTheme != appliedTheme) {
                        // Recheck lifecycle before applying (applyTheme may trigger recreation)
                        if (isFinishing || isDestroyed) return@launch

                        if (BuildConfig.DEBUG) {
                            android.util.Log.d("MainActivity", "Correcting theme: applied=$appliedTheme, stored=$storedTheme")
                        }
                        applyTheme(storedTheme)
                        // Activity may be recreated here - don't continue
                        return@launch
                    }
                }

                // Check locale (only if theme didn't trigger recreation)
                if (appliedLocale != null) {
                    // Recheck lifecycle in case theme correction was skipped but activity state changed
                    if (isFinishing || isDestroyed) return@launch

                    val selection = preferences.localeSelection.first()
                    val storedLocale = SettingsPreferences.resolveEffectiveLocale(this@MainActivity, selection)

                    // Update cache to prevent future mismatches (even if values match)
                    SettingsPreferences.updateLocaleCache(this@MainActivity, selection)

                    if (storedLocale != appliedLocale) {
                        // Recheck lifecycle before applying (applyLocale may trigger recreation)
                        if (isFinishing || isDestroyed) return@launch

                        if (BuildConfig.DEBUG) {
                            android.util.Log.d("MainActivity", "Correcting locale: applied=$appliedLocale, stored=$storedLocale")
                        }
                        LocaleManager.applyLocale(storedLocale)
                        // Activity may be recreated here
                    }
                }
            } catch (e: Exception) {
                // DataStore read failed - not critical, user's settings will apply on next launch
                if (BuildConfig.DEBUG) {
                    android.util.Log.e("MainActivity", "Failed to verify startup settings", e)
                }
            }
        }
    }

    /**
     * Apply the stored theme preference synchronously from SharedPreferences cache.
     * Called early in onCreate() before super to ensure theme is set before views inflate.
     *
     * Reads from a synchronous SharedPreferences cache (not DataStore) to avoid blocking
     * the main thread. The cache is updated whenever theme is changed via DataStore.
     * On first launch (cache miss), defaults to THEME_SYSTEM (follow device setting).
     * The async verification in onResume() will correct any stale cache values.
     *
     * @return The theme value that was applied (for later verification)
     *
     * Theme modes:
     * - THEME_SYSTEM: Uses MODE_NIGHT_FOLLOW_SYSTEM to automatically follow device theme
     * - THEME_LIGHT: Forces light mode with MODE_NIGHT_NO
     * - THEME_DARK: Forces dark mode with MODE_NIGHT_YES
     */
    private fun applyStoredThemeWithResult(): String {
        // Read from synchronous cache (fast, no blocking)
        val themeSelection = SettingsPreferences.getCachedTheme(this)
            ?: SettingsPreferences.THEME_SYSTEM  // Default to system on cache miss

        applyTheme(themeSelection)
        return themeSelection
    }

    /**
     * Apply a theme selection.
     */
    private fun applyTheme(themeSelection: String) {
        AppCompatDelegate.setDefaultNightMode(SettingsPreferences.nightMode(themeSelection))
    }

    /**
     * Edge-to-edge system bars ("transparent draw-behind"). The shell root
     * ([MainShellFragment]) paints background_gray, so the strips behind BOTH
     * (Android-15 transparent) system bars — the bottom nav strip (the dead-band
     * fix) and the top status strip — read as the nav bar's colour instead of the
     * window background. The status strip recolour is intentional and benign: at
     * #F5F5F5 it sits within ~3/255 of the home content (#F5F6F8), closer than the
     * prior off-white window background. Here we just stop the framework drawing a
     * contrast scrim over the bottom strip and match the nav-bar icon colour to the
     * current theme so the gesture pill / buttons stay legible.
     *
     * Scoped to Android 15+ (VANILLA_ICE_CREAM), where edge-to-edge and a
     * transparent navigation bar are mandatory — that is the only place the
     * white dead band appeared. On older APIs the nav bar stays opaque and its
     * default colour/icon handling is left untouched. Status-bar transparency +
     * light-status-bar are set in the theme (themes.xml). Re-runs on every
     * recreate (theme toggle), so light/dark icon colour stays correct.
     */
    private fun configureSystemBars() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            window.isNavigationBarContrastEnforced = false
            val isLight = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) !=
                Configuration.UI_MODE_NIGHT_YES
            WindowCompat.getInsetsController(window, window.decorView)
                .isAppearanceLightNavigationBars = isLight
        }
    }
}

private const val KEY_PENDING_DEEP_LINK = "pendingDeepLink"
private const val EXTRA_HANDED_OFF = "com.albunyaan.tube.HANDED_OFF"

/**
 * This activity is exported, and a NavController opens the destinations an intent's own navigation extras name when its
 * graph is set: any app could start past the splash's sign-in, age and update gates. The app never sends them (no
 * NavDeepLinkBuilder), so they go before any graph reads the intent; links still route by their URI.
 */
@SuppressLint("RestrictedApi") // compile-time constants: the keys NavController reads, so these drop exactly those
internal fun Intent.dropNavigationExtras() {
    try {
        removeExtra(NavController.KEY_DEEP_LINK_IDS)
        removeExtra(NavController.KEY_DEEP_LINK_ARGS)
        removeExtra(NavController.KEY_DEEP_LINK_EXTRAS)
    } catch (e: RuntimeException) {
        // Before Android 13 a removal unpacks every extra: a class this app lacks throws. None of them are ours.
        replaceExtras(null as Bundle?)
    }
}
