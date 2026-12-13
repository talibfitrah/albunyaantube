package com.albunyaan.tube.ui

import android.Manifest
import android.content.Intent
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.appcompat.app.AppCompatDelegate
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
import com.albunyaan.tube.update.MinVersionGate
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
 * - albunyaantube://video/{videoId} → PlayerFragment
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

    // Track initial theme/locale applied at startup for correction check
    private var startupTheme: String? = null
    private var startupLocale: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // Apply stored locale and theme before super.onCreate to ensure proper settings
        // These use timeouts to avoid blocking cold start - values may be defaults if DataStore was slow
        startupLocale = LocaleManager.applyStoredLocaleWithResult(this)
        startupTheme = applyStoredThemeWithResult()

        super.onCreate(savedInstanceState)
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
            androidx.core.os.BundleCompat.getParcelable(savedInstanceState, KEY_PENDING_DEEP_LINK, Intent::class.java)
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

                // If we're in MainShellFragment, check the nested navigation
                if (currentFragment is MainShellFragment) {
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
                if (SplashRouter.isSignOut(previous, state)) PlaybackService.stopForSignOut(this@MainActivity)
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

    public override fun onNewIntent(intent: Intent) {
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
     * - If PlayerFragment is already showing → just bring app to foreground (ViewModel has state)
     * - If activeVideoId is available → navigate to player with videoId arg
     * - If activeVideoId is null (process death, race condition) → don't navigate, just bring to foreground
     *
     * **Process death handling:**
     * After process death, activeVideoId will be null since it's in-memory state.
     * In this case, we don't navigate to an empty player. The user will see the last
     * visible screen (likely home) and can start fresh playback. This is intentional:
     * media playback state doesn't survive process death in this architecture.
     */
    private fun handleOpenPlayerIntent() {
        try {
            // Get the actual currently playing video from service state
            val activeVideoId = PlaybackService.activeVideoId
            if (BuildConfig.DEBUG) {
                android.util.Log.d("MainActivity", "handleOpenPlayerIntent: hasActiveVideo=${!activeVideoId.isNullOrBlank()}")
            }

            // If no active video, don't navigate - just bring app to foreground
            // This handles process death gracefully (user sees last screen, not empty player)
            if (activeVideoId.isNullOrBlank()) {
                if (BuildConfig.DEBUG) {
                    android.util.Log.d("MainActivity", "No active video, just bringing app to foreground")
                }
                return
            }

            // Create args bundle with the active video ID
            val args = bundleOf("videoId" to activeVideoId)

            val currentDest = navController.currentDestination?.id
            if (currentDest == R.id.mainShellFragment) {
                val nestedNav = getNestedNavController()
                if (nestedNav != null) {
                    // Check if already on PlayerFragment
                    if (nestedNav.currentDestination?.id == R.id.playerFragment) {
                        // Already on player - ViewModel maintains playback state.
                        // Just bring to foreground, no navigation needed.
                        if (BuildConfig.DEBUG) {
                            android.util.Log.d("MainActivity", "Already on player, bringing to foreground")
                        }
                        return
                    }
                    // Navigate to player with activeVideoId to resume session
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("MainActivity", "Navigating to player with video")
                    }
                    nestedNav.navigate(R.id.playerFragment, args)
                } else {
                    // Nested nav not ready yet, wait for it
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("MainActivity", "Nested nav not ready, waiting for controller")
                    }
                    waitForNestedNavControllerThenExecute(
                        action = { controller -> controller.navigate(R.id.playerFragment, args) }
                    )
                }
            } else {
                // Not on mainShell (splash/onboarding/transition), wait for mainShell then navigate
                waitForMainShellThenNavigate { nestedNavController ->
                    nestedNavController.navigate(R.id.playerFragment, args)
                }
            }
        } catch (e: Exception) {
            if (BuildConfig.DEBUG) {
                android.util.Log.e("MainActivity", "Failed to navigate to player", e)
            }
        }
    }

    /**
     * Handle ACTION_VIEW deep links (albunyaantube:// scheme).
     * Deep links are defined in main_tabs_nav.xml which is hosted in MainShellFragment.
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
            uri.scheme == "albunyaantube" && uri.host == "video" -> segments.firstOrNull()
            segments.size >= 2 && segments[segments.size - 2] == "watch" -> segments.last()
            else -> null
        }
        if (videoId.isNullOrBlank()) return openDeepLink(uri) { it.handleDeepLink(intent) }
        lifecycleScope.launch {
            val isShort = shortsDetector.isShort(videoId) == true
            openDeepLink(uri) { nav ->
                if (isShort) {
                    nav.navigate(
                        R.id.action_global_shortsPlayerFragment,
                        com.albunyaan.tube.ui.shorts.VideoOpener.shortsArgs(videoId),
                    )
                } else {
                    nav.handleDeepLink(intent)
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

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        pendingDeepLink?.let { outState.putParcelable(KEY_PENDING_DEEP_LINK, it) }
    }

    override fun onDestroy() {
        // Clean up any pending navigation listener to prevent leaks
        pendingNavigationListener?.let { navController.removeOnDestinationChangedListener(it) }
        pendingNavigationListener = null
        super.onDestroy()
    }

    override fun onResume() {
        super.onResume()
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

                    val storedLocale = preferences.effectiveLocale.first()

                    // Update cache to prevent future mismatches (even if values match)
                    SettingsPreferences.updateLocaleCache(this@MainActivity, storedLocale)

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

    /**
     * Hide or show the bottom navigation bar (for fullscreen video playback).
     * This finds the MainShellFragment and hides its bottom nav.
     */
    fun setBottomNavVisibility(visible: Boolean) {
        val mainShellFragment = supportFragmentManager.findFragmentById(R.id.nav_host_fragment)
            ?.childFragmentManager?.primaryNavigationFragment as? MainShellFragment

        mainShellFragment?.setBottomNavVisibility(visible)
    }
}

private const val KEY_PENDING_DEEP_LINK = "pendingDeepLink"
