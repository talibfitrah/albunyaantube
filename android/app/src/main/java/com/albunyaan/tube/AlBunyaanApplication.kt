package com.albunyaan.tube

import android.app.Application
import android.content.Context
import android.net.ConnectivityManager
import com.albunyaan.tube.util.ReconnectCallback
import android.util.Log
import androidx.appcompat.app.AppCompatDelegate
import com.albunyaan.tube.preferences.SettingsPreferences
import androidx.hilt.work.HiltWorkerFactory
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.work.Configuration
import com.albunyaan.tube.app.AppLifecycleTracker
import com.albunyaan.tube.auth.AccountRepository
import com.albunyaan.tube.auth.AccountState
import com.albunyaan.tube.auth.currentUid
import com.albunyaan.tube.data.extractor.NewPipeExtractorClient
import com.albunyaan.tube.data.me.work.RefreshScheduler
import com.albunyaan.tube.data.sync.SyncManager
import com.albunyaan.tube.download.DownloadScheduler
import com.albunyaan.tube.BuildConfig
import com.google.firebase.FirebaseApp
import com.google.firebase.auth.FirebaseAuth
import dagger.hilt.android.HiltAndroidApp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import javax.inject.Inject

/**
 * P3-T1: Hilt Application
 *
 * Main application class annotated with @HiltAndroidApp to enable Hilt DI.
 * Implements Configuration.Provider for WorkManager with HiltWorkerFactory.
 */
@HiltAndroidApp
class AlBunyaanApplication : Application(), Configuration.Provider, DefaultLifecycleObserver {

    @Inject
    lateinit var workerFactory: HiltWorkerFactory

    @Inject
    lateinit var downloadScheduler: DownloadScheduler

    @Inject
    lateinit var extractorClient: NewPipeExtractorClient

    @Inject
    lateinit var lifecycleTracker: AppLifecycleTracker

    @Inject
    lateinit var refreshScheduler: RefreshScheduler

    @Inject
    lateinit var syncManager: SyncManager

    @Inject
    lateinit var accountRepository: AccountRepository

    @Inject
    lateinit var okHttpClient: okhttp3.OkHttpClient

    /**
     * Cubic R-final5 P1 — eager-wire the sign-out collector that calls
     * SyncManager.unbind() on AccountStatusEvent.SignedOut. Hilt provides
     * the collector lazily by default; injecting the marker here forces
     * provideSignOutCollector to run during application graph construction
     * so the SharedFlow subscription is live before the user can sign out.
     */
    @Inject
    @Suppress("unused")
    lateinit var signOutSyncCollector: com.albunyaan.tube.di.SignOutSyncCollector

    /** Application-scoped coroutine scope for lifecycle-triggered sync work. */
    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /**
     * Plan B (ANDROID-AUTH-01) T3: initialize FirebaseApp BEFORE Hilt's
     * eager-injection chain runs in onCreate(). On real devices, the
     * google-services plugin's manifest <provider> auto-initializes Firebase
     * before any Application code; in Robolectric / JVM unit tests the
     * provider does not run, so OkHttpClient → FirebaseAuthInterceptor →
     * FirebaseAuth.getInstance() throws "Default FirebaseApp not initialized".
     *
     * attachBaseContext runs before onCreate (and before Hilt_*.onCreate()
     * calls hiltInternalInject), so this is the earliest hook we have.
     */
    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
        if (FirebaseApp.getApps(this).isEmpty()) {
            FirebaseApp.initializeApp(this)
        }
    }

    /**
     * Plan B (ANDROID-AUTH-01) T7: dev-time hop to a locally-running Firebase
     * Auth Emulator instead of the live service. Gated on BOTH BuildConfig.DEBUG
     * (release builds must never hit an emulator) AND a non-empty
     * AUTH_EMULATOR_HOST (so dev builds default to live unless explicitly set
     * in local.properties).
     *
     * Called from onCreate, NOT attachBaseContext: firebase-auth 24.2.0 (Firebase BoM 34.17.0)
     * builds a SharedPreferences-backed store inside getInstance(), which NPEs when the
     * Application context is not yet attached. Doing it here still runs before Hilt injection
     * and any UI, so auth is pointed at the emulator before anything can use it. The catch is
     * deliberately broad for the same reason: a broken dev-only override must never take the
     * app down (the old catch only handled IllegalStateException and the NPE crashed startup).
     */
    private fun applyAuthEmulatorOverrideIfConfigured() {
        if (!BuildConfig.DEBUG) return
        val host = BuildConfig.AUTH_EMULATOR_HOST
        if (host.isNullOrBlank()) return
        try {
            FirebaseAuth.getInstance().useEmulator(host, BuildConfig.AUTH_EMULATOR_PORT)
            Log.i(TAG, "Firebase Auth pointed at emulator $host:${BuildConfig.AUTH_EMULATOR_PORT}")
        } catch (e: IllegalStateException) {
            // Already configured (hot reload / re-create). Safe to ignore.
            Log.d(TAG, "Auth emulator override no-op: ${e.message}")
        } catch (t: Throwable) {
            Log.w(TAG, "Auth emulator override failed; staying on live auth", t)
        }
    }

    override fun onCreate() {
        super<Application>.onCreate()
        // The saved theme, before any activity exists, so AppCompat builds every activity's configuration with it.
        // Set first in MainActivity.onCreate it only patched resources the system had built in the phone's mode, and
        // the first WebView (the nsig solver, for a video with dubbed audio) rebuilt them: the app turned dark on a
        // dark phone with Light chosen.
        AppCompatDelegate.setDefaultNightMode(
            SettingsPreferences.nightMode(SettingsPreferences.getCachedTheme(this) ?: SettingsPreferences.THEME_SYSTEM)
        )
        applyAuthEmulatorOverrideIfConfigured()
        Log.d(TAG, "Application initialized with Hilt DI")

        // Register process-level foreground tracker (ANDROID-PERSONAL-02 T8)
        lifecycleTracker.register()

        // Plan D T26: sync on app resume + connectivity restore
        ProcessLifecycleOwner.get().lifecycle.addObserver(this)
        registerConnectivityCallback()

        // ANDROID-PERSONAL-02 / T9: arm hourly Me-feed refresh worker.
        // KEEP semantics — safe to call on every cold start.
        refreshScheduler.enqueuePeriodic()
        Log.d(TAG, "Me-feed periodic refresh scheduled")

        // Schedule periodic download expiry cleanup (P4-T3)
        downloadScheduler.scheduleExpiryCleanup()
        Log.d(TAG, "Download expiry cleanup scheduled")

        // Route share-metadata POSTs through the Hilt-managed OkHttpClient so
        // X-Device-Id, Bearer auth, and account-status interceptors are
        // attached automatically. The publisher's default fallback uses a
        // bare client (test-only); without this hand-off, production POSTs
        // would 400 on the backend's X-Device-Id requirement (cubic round-3 P0).
        com.albunyaan.tube.share.ShareMetadataPublisher.httpClientProvider = { okHttpClient }
    }

    /**
     * Plan D T26: pull + push on every app foreground resume.
     *
     * Cubic R5 P1 #23 — wait for accountState to settle before syncing.
     *
     * The naive `currentUid()` synchronous read returned empty when `/me` was
     * still in-flight at cold-start onResume; the sync trigger then silently
     * skipped, leaving the user on stale local rows until the next foreground.
     * Now we suspend on the StateFlow until it is no longer `Loading` and
     * only fire sync if the resolved state is `Loaded`.
     */
    override fun onResume(owner: LifecycleOwner) {
        // Also re-check an offline-restored account on foreground: the reconnect
        // callback never fires for a restore that happened on a network that was
        // already up (captive portal, timeout, 5xx). No-op otherwise.
        appScope.launch { accountRepository.revalidateRestored() }
        appScope.launch {
            // Cubic R7 P1 — bound the suspend.
            //
            // Pre-fix a hung /me (Firestore latency spike, AccountRepository
            // stuck in Loading) accumulated one suspended waiter in appScope
            // per foreground transition. The waiters never freed; appScope
            // memory + structured-concurrency pressure grew unboundedly.
            // 10s is generous — any healthy /me settles in <1s — and on
            // timeout we simply skip sync for this foreground; the periodic
            // refresh worker still services the user on a coarser cadence.
            val resolved = kotlinx.coroutines.withTimeoutOrNull(10_000L) {
                accountRepository.accountState.first { it !is AccountState.Loading }
            } ?: return@launch
            val uid = (resolved as? AccountState.Loaded)?.uid ?: return@launch
            if (uid.isEmpty()) return@launch
            syncManager.pullAll(uid)
            syncManager.pushDirty(uid)
        }
    }

    /**
     * Plan D T26: push dirty rows whenever connectivity is restored.
     *
     * Cubic R7 P0 — defensive registration.
     *
     * Pre-fix the registration ran inside [onCreate] with no try/catch, so a
     * [SecurityException] on OEM-restricted profiles without
     * `ACCESS_NETWORK_STATE` crashed app startup outright. The callback
     * reference was also discarded, leaving no path to [unregisterNetworkCallback]
     * — under test-process restarts the callback survived past the test
     * lifetime, firing sync coroutines into the next test's state.
     *
     * Now: catch the SecurityException (sync still works on connectivity
     * change via the periodic refresh worker), retain the callback so
     * [onTerminate] (and tests via [unregisterConnectivityCallback]) can
     * detach it deterministically.
     */
    private var connectivityCallback: ConnectivityManager.NetworkCallback? = null

    private fun registerConnectivityCallback() {
        val cm = getSystemService(ConnectivityManager::class.java)
        val cb = ReconnectCallback {
            val uid = accountRepository.currentUid()
            if (uid.isNotEmpty()) syncManager.pushDirtyAsync(uid)
            // Offline launch routed on the last-known /me; confirm it now so
            // a server-side block or deletion takes effect. No-op otherwise.
            appScope.launch { accountRepository.revalidateRestored() }
        }
        try {
            cm.registerDefaultNetworkCallback(cb)
            connectivityCallback = cb
        } catch (e: SecurityException) {
            // OEM-restricted profile or work profile without
            // ACCESS_NETWORK_STATE. App startup must not crash here — the
            // periodic refresh worker still services sync on a coarser cadence.
            Log.w(TAG, "registerDefaultNetworkCallback denied (${e.message}); falling back to periodic sync")
        }
    }

    private fun unregisterConnectivityCallback() {
        val cb = connectivityCallback ?: return
        val cm = getSystemService(ConnectivityManager::class.java)
        try {
            cm.unregisterNetworkCallback(cb)
        } catch (e: IllegalArgumentException) {
            // Already unregistered (race with platform teardown). Swallow.
            Log.d(TAG, "unregisterNetworkCallback no-op: ${e.message}")
        }
        connectivityCallback = null
    }

    override fun onTerminate() {
        // onTerminate is a no-op in production (Android process kills bypass
        // it) but instrumentation tests DO invoke it; without unregister the
        // callback leaks into the next test's ConnectivityManager state and
        // sync coroutines fire past the test boundary.
        unregisterConnectivityCallback()
        super.onTerminate()
    }

    override val workManagerConfiguration: Configuration
        get() = Configuration.Builder()
            .setWorkerFactory(workerFactory)
            // Cubic R-final5 P0 — pin WorkManager to the main process.
            //
            // SyncManager.syncMutex is a singleton field on the Hilt-singleton
            // SyncManager. WorkManager jobs default to the main process, so the
            // mutex serializes correctly today. If anything ever adds
            // android:process to a service or initializer (or the OS spawns the
            // worker in :remote), a second SyncManager would exist in the other
            // process with its own Mutex — both racing on the SAME SQLite DB
            // for the read→pull→cursor-write cycle. SQLite serializes writes,
            // but the read+write cycle would no longer be atomic, leading to
            // duplicate page fetches and missed deletions.
            //
            // Setting the default process name explicitly is the supported way
            // to enforce "WorkManager runs in this process only" (per
            // androidx.work.Configuration.Builder.setDefaultProcessName javadoc).
            .setDefaultProcessName(packageName)
            .build()

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)

        // Media3 cache is no longer released on memory pressure: it was previously
        // tied to MultiQualityMediaSourceFactory's static SimpleCache singleton,
        // which has been removed. The DI-provided SimpleCache is the sole instance
        // and lives for the process lifetime — releasing it from onTrimMemory
        // would risk SQLite index-lock errors on extractor calls still in flight.
        // Process death handles cleanup.
        if (level >= 60) {
            Log.d(TAG, "Memory trim level $level — Media3 cache retained (DI-owned singleton)")
        }

        // Clear stream URL cache only when process kill is imminent (level 80+).
        // NOT at level 60: clearing during moderate background pressure breaks URL refresh
        // fallback if user returns to the app mid-playback.
        // 80 == ComponentCallbacks2.TRIM_MEMORY_COMPLETE
        if (level >= 80) {
            val cleared = extractorClient.clearStreamCache()
            Log.d(TAG, "Stream cache cleared ($cleared entries) due to critical memory pressure (level: $level)")
        }
    }

    companion object {
        private const val TAG = "AlBunyaanApp"
    }
}
