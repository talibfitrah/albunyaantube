package com.albunyaan.tube.ui.player

import android.content.pm.PackageManager
import android.app.PictureInPictureParams
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.ServiceConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.text.method.LinkMovementMethod
import android.view.KeyEvent
import android.view.GestureDetector
import android.view.Menu
import android.view.MenuInflater
import android.view.MenuItem
import android.view.MotionEvent
import android.view.View
import android.view.ViewTreeObserver
import android.view.ViewGroup
import android.view.WindowManager
import androidx.core.view.MenuProvider
import androidx.lifecycle.Lifecycle
import android.widget.Toast
import androidx.annotation.OptIn
import androidx.core.view.WindowCompat
import androidx.fragment.app.Fragment
import androidx.fragment.app.viewModels
import androidx.lifecycle.lifecycleScope
import androidx.core.view.children
import androidx.core.view.isVisible
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import com.albunyaan.tube.data.extractor.QualityConstraintMode
import com.albunyaan.tube.preferences.SettingsPreferences
import com.albunyaan.tube.player.AspectPolicy
import com.albunyaan.tube.player.OrientationPolicy
import com.albunyaan.tube.player.QualityTrackSelector
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import kotlin.math.abs
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import androidx.recyclerview.widget.ConcatAdapter
import androidx.recyclerview.widget.DividerItemDecoration
import androidx.recyclerview.widget.GridLayoutManager
import androidx.recyclerview.widget.LinearLayoutManager
import com.albunyaan.tube.ui.utils.followDpadFocus
import com.albunyaan.tube.ui.utils.isTablet
import com.albunyaan.tube.ui.utils.keepDpadFocusOn
import com.albunyaan.tube.ui.utils.takeDpadFocusFrom
import com.albunyaan.tube.BuildConfig
import com.albunyaan.tube.R
import com.albunyaan.tube.databinding.FragmentPlayerBinding
import com.albunyaan.tube.share.ShareLinks
import com.albunyaan.tube.share.ShareMetadataPublisher
import com.google.android.material.snackbar.Snackbar
import dagger.hilt.android.AndroidEntryPoint
import com.albunyaan.tube.data.extractor.PlaybackSelection
import com.albunyaan.tube.data.extractor.QualitySelectionOrigin
import com.albunyaan.tube.data.extractor.ResolvedStreams
import com.albunyaan.tube.data.extractor.availableAudioLanguages
import com.albunyaan.tube.data.extractor.SubtitleTrack
import com.albunyaan.tube.data.extractor.VideoTrack
import com.albunyaan.tube.download.DownloadEntry
import com.albunyaan.tube.download.DownloadStatus
import com.albunyaan.tube.analytics.PlaybackMetricsCollector
import com.albunyaan.tube.player.AdaptiveBufferPolicy
import com.albunyaan.tube.player.MediaSessionMetadataManager
import com.albunyaan.tube.player.CacheHitDecider
import com.albunyaan.tube.player.MediaSourceResult
import com.albunyaan.tube.player.SourceDecision
import com.albunyaan.tube.player.PlaybackService
import com.albunyaan.tube.player.StreamRequestTelemetry
import com.albunyaan.tube.player.Forbidden403Step
import com.albunyaan.tube.player.next403Step
import com.albunyaan.tube.player.counts403
import com.albunyaan.tube.player.hasMuxedFallback
import com.albunyaan.tube.player.afterBackoff
import com.albunyaan.tube.player.next403Count
import com.albunyaan.tube.player.applyCaptionStyle
import com.albunyaan.tube.player.normalizeSubtitleCue
import com.albunyaan.tube.data.report.ReportTargetType
import com.albunyaan.tube.ui.MainActivity
import com.albunyaan.tube.ui.detail.adapters.ListFooterAdapter
import com.albunyaan.tube.ui.report.ContentReportBottomSheet
import javax.inject.Inject
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import androidx.lifecycle.repeatOnLifecycle
import com.albunyaan.tube.ui.tabNavController
import com.albunyaan.tube.util.DeviceConfig
import kotlinx.coroutines.launch

/**
 * P3-T4: PlayerFragment with Hilt DI
 *
 * Phase 8 scaffold for the playback screen. Hooks Media3 ExoPlayer with audio-only toggle state managed
 * by [PlayerViewModel]; real media sources will be supplied once backend wiring is available.
 */
@AndroidEntryPoint
@OptIn(UnstableApi::class)
class PlayerFragment : Fragment(R.layout.fragment_player) {

    @Inject lateinit var metadataManager: MediaSessionMetadataManager
    @Inject lateinit var streamTelemetry: StreamRequestTelemetry
    @Inject lateinit var hlsPoisonRegistry: com.albunyaan.tube.player.HlsPoisonRegistry
    @Inject lateinit var coldStartQualityChooser: com.albunyaan.tube.player.ColdStartQualityChooser
    @Inject lateinit var featureFlags: com.albunyaan.tube.player.PlaybackFeatureFlags
    @Inject lateinit var mpdRegistry: com.albunyaan.tube.player.SyntheticDashMpdRegistry
    @Inject lateinit var bufferPolicy: AdaptiveBufferPolicy
    @Inject lateinit var dataSourceFactoryProvider: com.albunyaan.tube.player.SegmentDataSourceFactoryProvider
    @Inject lateinit var neverFreezeTrackSelectionFactory: com.albunyaan.tube.player.NeverFreezeTrackSelectionFactory
    @Inject lateinit var dashSourceBuilder: com.albunyaan.tube.player.DashSourceBuilder

    private var binding: FragmentPlayerBinding? = null
    private var player: ExoPlayer? = null
    private var playbackListener: Player.Listener? = null
    private var trackSelector: QualityTrackSelector? = null
    private val viewModel: PlayerViewModel by viewModels()
    @Inject lateinit var videoOpener: com.albunyaan.tube.ui.shorts.VideoOpener
    @Inject lateinit var nowPlaying: NowPlaying
    private val upNextAdapter = UpNextAdapter { item ->
        // A Short opens in the Shorts player; anything else plays here (auto-advance stays here too).
        val shortArgs = com.albunyaan.tube.ui.shorts.VideoOpener.shortsArgs(
            item.streamId,
            androidx.core.os.bundleOf(
                "title" to item.title,
                "thumbnailUrl" to item.thumbnailUrl,
                "durationSeconds" to item.durationSeconds,
                "channelName" to item.channelName,
                "channelId" to item.sourceChannelId,
            ),
        )
        videoOpener.open(this@PlayerFragment, item.streamId, shortArgs) {
            viewModel.playItem(item)
            // Remote: the picked video plays in the collapsed header; focusing it expands the header (followDpadFocus).
            binding?.playerView?.let { if (!it.isInTouchMode) it.requestFocus() }
        }
    }
    /** Up next's last row while a page failed: Retry, then the loading row while the retry is in flight. */
    private val upNextFooter = ListFooterAdapter(
        onLoadMoreClick = {}, // never shown here: Up next pages itself
        onRetryClick = { viewModel.retryUpNextPage() },
    )
    /** Up next shows the queue's first rows only: its wrap_content list in the scroll view binds every row it holds. */
    private var upNextShown = UP_NEXT_WINDOW
    private var upNextAll: List<UpNextItem> = emptyList()
    private var preparedStreamKey: Pair<String, Boolean>? = null
    private var ttlWatcher: com.albunyaan.tube.player.MpdTtlWatcher? = null
    /**
     * Tracks the currently prepared *source identity*:
     * - Adaptive: manifest URL (HLS/DASH)
     * - Progressive: selected video URL
     * - Audio-only: selected audio URL
     *
     * This prevents unnecessary re-prepares (and rebuffering) when the user changes only the
     * adaptive quality cap (track-selector constraint), which should not require rebuilding
     * the MediaSource.
     */
    private var preparedStreamUrl: String? = null
    private var pendingResumeStreamId: String? = null
    private var pendingResumePositionMs: Long? = null
    private var pendingResumePlayWhenReady: Boolean? = null
    private lateinit var gestureDetector: GestureDetector
    private var isFullscreen = false
    /** Showing as the shell's mini window (see [setMiniMode]). */
    private var isMini = false
    /** Current resize mode in fullscreen. Computed per-video by AspectPolicy. */
    private var fullscreenResizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
    /** Whether user manually toggled resize mode (double-tap center). Resets per stream. */
    private var userToggledResizeMode = false
    /** Cached video dimensions from onVideoSizeChanged for AspectPolicy computation. */
    private var lastVideoWidth = 0
    private var lastVideoHeight = 0
    private var lastPixelRatio = 1f
    /**
     * True when the displayed video is portrait (height > width after applying
     * any encoded rotation). Computed in onVideoSizeChanged so callers don't
     * have to think about VideoSize.unappliedRotationDegrees — many 9:16
     * sources are encoded landscape with a 90° rotation tag.
     */
    private var lastVideoIsPortrait = false
    /** Crop budget for AspectPolicy — resolved from PlaybackFeatureFlags for feature-flaggable control. */
    private val cropBudget: Float by lazy {
        if (featureFlags.isGenerousCropBudgetEnabled)
            AspectPolicy.GENEROUS_CROP_BUDGET
        else
            AspectPolicy.DEFAULT_CROP_BUDGET
    }
    /** When true, user explicitly exited fullscreen via button while in landscape.
     *  Prevents auto-re-entering fullscreen on landscape orientation change until cleared. */
    private var userDismissedFullscreen = false
    /** When true, fullscreen exit was requested but deferred until rotation to portrait completes.
     *  This prevents running exit restoration mid-landscape where layout measurements are wrong. */
    private var pendingFullscreenExit = false
    /** Safety timeout Runnable for deferred exit — stored for explicit cancellation in onDestroyView. */
    private var pendingExitSafetyRunnable: Runnable? = null
    /** Tracks whether we programmatically locked orientation (to avoid unlocking locks set by other code) */
    private var weLockedOrientation = false
    /** The target orientation we requested when locking (LANDSCAPE or PORTRAIT) */
    private var targetOrientationIsLandscape: Boolean? = null
    /** Handler for orientation unlock timeout (uses main looper for null-safe view operations) */
    private val orientationHandler = android.os.Handler(android.os.Looper.getMainLooper())
    /** Pending runnable for orientation unlock (fallback if config change doesn't fire) */
    private var orientationUnlockRunnable: Runnable? = null
    /** Pending runnable for fullscreen retry (delayed hide of system bars on OEM skins) */
    private var fullscreenRetryRunnable: Runnable? = null
    @Suppress("DEPRECATION")
    private val legacyFullscreenUiFlags = (
        View.SYSTEM_UI_FLAG_FULLSCREEN
        or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
        or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
    )
    @Suppress("DEPRECATION")
    private val legacySystemUiVisibilityChangeListener = View.OnSystemUiVisibilityChangeListener { visibility ->
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R || !isFullscreen) {
            return@OnSystemUiVisibilityChangeListener
        }
        if (visibility and View.SYSTEM_UI_FLAG_HIDE_NAVIGATION == 0) {
            binding?.root?.postDelayed({
                val activity = activity ?: return@postDelayed
                if (isFullscreen) {
                    applyLegacyFullscreenSystemUi(activity.window)
                }
            }, 75)
        }
    }
    private var castContext: com.google.android.gms.cast.framework.CastContext? = null
    private var exoNextButton: View? = null
    private var exoPrevButton: View? = null
    /**
     * A/V sync: when non-null, audio is muted until onRenderedFirstFrame() fires
     * so the user doesn't hear audio before the first video frame is visible.
     * Audio codecs initialize faster than video, especially with DASH/synthetic DASH
     * where audio and video are separate streams.
     * Stores the stream key (Pair<streamId, audioOnly>) it was set for, so a stale
     * mute from a previous stream doesn't accidentally unmute on the wrong stream's first frame.
     */
    private var mutedForStreamKey: Pair<String, Boolean>? = null
    private val firstFrameHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var firstFrameTimeoutRunnable: Runnable? = null
    /** Video render watchdog: detects audio-playing-but-no-video-frame within 5s and
     *  re-resolves via [requestStreamRefreshAndResume]. */
    private var videoFrameRendered = false
    private var videoRenderWatchdogJob: Job? = null
    /** Tracks whether current media source is adaptive (HLS/DASH) vs progressive */
    private var preparedIsAdaptive: Boolean = false
    /** Tracks the type of adaptive source prepared (SYNTHETIC_DASH needs special handling) */
    private var preparedAdaptiveType: MediaSourceResult.AdaptiveType =
        MediaSourceResult.AdaptiveType.NONE
    /**
     * Treats a 403/error that lands right after a user seek on a multi-quality
     * adaptive stream as a transient refresh (rebuild the same adaptive manifest)
     * instead of consuming the degrade-to-muxed budget. Without this, seeking on a
     * 4K video drove the player permanently down to a single muxed 360p track.
     * See [com.albunyaan.tube.player.SeekTransientErrorGate].
     */
    private val seekTransientErrorGate = com.albunyaan.tube.player.SeekTransientErrorGate()
    /**
     * Phase 1B: Tracks when the current stream was prepared (elapsedRealtime).
     * Used to detect "early 403" errors that should trigger HLS poisoning.
     * Set at prepare() time (not onIsPlayingChanged) to catch pre-playback 403s during buffering.
     * Reset to 0L when switching to a new stream; set again at next prepare().
     */
    private var streamPlaybackStartTimeMs: Long = 0L
    /** Last applied user cap for adaptive streams; used to update track selector without rebuilding. */
    private var preparedQualityCapHeight: Int? = null
    /**
     * The actual video track selected by the factory. For progressive/SYNTHETIC_DASH, this may differ
     * from selection.video when cold-start quality selection is applied in AUTO mode.
     * Used for accurate proactive downshift decisions (current quality = factory's choice, not ViewModel's).
     * Null for adaptive HLS/DASH (ABR handles quality) or audio-only mode.
     */
    private var factorySelectedVideoTrack: VideoTrack? = null
    /**
     * Sticky fallback flag: If adaptive creation failed for the current resolved streams,
     * don't keep re-attempting adaptive on every PlayerState emission. Reset on new stream
     * or manual refresh.
     */
    private var adaptiveFailedForCurrentStream: String? = null

    /**
     * Counted HTTP 403s ([counts403]) on [forbidden403StreamId]. Unlike the listener's
     * streamRefreshCount it survives a resume, so a stream that plays ~40 s and 403s again on
     * fresh URLs is seen as a repeat ([next403Step] plays muxed). Resets when a different
     * stream is prepared, on the three manual retry buttons and in onDestroyView, and starts over
     * when a 403 comes long after the last one ([next403Count]; [forbidden403AtMs] is its time).
     */
    private var forbidden403StreamId: String? = null
    private var forbidden403Count = 0
    private var forbidden403AtMs = 0L

    /**
     * Stream pinned to its muxed track by [playMuxedFromCurrentStreams]. Kept apart from
     * [adaptiveFailedForCurrentStream] (cleared on every refresh so adaptive is retried) because
     * this pin must survive the next refresh. Cleared on a different stream, the three manual
     * retry buttons and onDestroyView.
     */
    private var muxedPinnedStreamId: String? = null

    /**
     * Minimal buffering-stall watchdog (replaces the old multi-step recovery
     * stall ladder). When the player sits in STATE_BUFFERING past a threshold and the
     * current stream is unchanged, route through the battle-tested re-resolve path
     * ([requestStreamRefreshAndResume]). One runnable, one threshold, no escalation —
     * the [PlayerViewModel.forceRefreshForAutoRecovery] rate-limiter caps repeats.
     * Mirrors [com.albunyaan.tube.ui.shorts.ShortsPlayerFragment]'s stall recovery.
     */
    private val stallWatchdogHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var stallWatchdogRunnable: Runnable? = null
    /** Stream id captured when the buffering stall began (so we don't refresh a stream the user already left). */
    private var stallWatchdogStreamId: String? = null
    /**
     * Deadline (SystemClock.elapsedRealtime) until which the stall watchdog must NOT re-resolve. A
     * web-dub merge re-prepares the player; its legitimate multi-second re-buffer reads as a "stuck"
     * buffer, so the watchdog refreshes, which re-resolves VR-only and drops the dub — the VM then
     * re-attaches it, rebuilding again → stall → refresh … (the German↔English flapping the user saw).
     * Set on each dub swap so the merge can settle without the watchdog fighting it.
     */
    private var dubSwapSuppressUntilMs = 0L
    /** Stream id that has reached STATE_READY at least once — gates the stall watchdog so it only
     *  arms for mid-playback stalls, not slow cold-start buffering. */
    private var playbackStartedStreamId: String? = null
    /** Whether the current stream is live (longer stall tolerance — live buffers more). */
    private var currentStreamIsLive: Boolean = false

    /** PlaybackService for MediaSession and background playback */
    private var playbackService: PlaybackService? = null
    /** Tracks whether we called bindService (must unbind even if onServiceConnected hasn't fired) */
    private var bindingRequested = false
    /** Tracks user's intended play state - used to preserve pause across lifecycle */
    private var userWantsToPlay = true
    /** Tracks the last item synced to MediaSession metadata to avoid redundant updates */
    private var lastMetadataSyncedItemId: String? = null
    private var lastMetadataSyncedArtist: String? = null

    private fun sourceIdentityForLog(url: String?): String {
        if (url.isNullOrBlank()) return "null"
        val hash = Integer.toHexString(url.hashCode())
        val host = runCatching { Uri.parse(url).host }.getOrNull()
        return if (!host.isNullOrBlank()) "$host#$hash" else "hash#$hash"
    }

    /**
     * Workaround for a known Media3 crash in PlayerControlView's settings RecyclerView.
     * The AudioTrackSelectionAdapter can trigger an IndexOutOfBoundsException in
     * RecyclerView.GapWorker when the track list changes while the settings menu
     * is open or being scrolled. We replace the internal LinearLayoutManager with
     * one that catches the exception to prevent a full app crash.
     */
    private fun patchExoSettingsRecyclerView(playerView: androidx.media3.ui.PlayerView) {
        try {
            val settingsRv = playerView.findViewById<androidx.recyclerview.widget.RecyclerView>(
                androidx.media3.ui.R.id.exo_settings_listview
            ) ?: return
            settingsRv.layoutManager = object : androidx.recyclerview.widget.LinearLayoutManager(requireContext()) {
                // Disable predictive animations to prevent GapWorker from prefetching
                // at stale positions when the AudioTrackSelectionAdapter changes size.
                // This is the actual crash path: GapWorker.prefetchPositionWithDeadline →
                // Recycler.tryGetViewHolderForPositionByDeadline → IndexOutOfBoundsException.
                override fun supportsPredictiveItemAnimations(): Boolean = false

                override fun onLayoutChildren(
                    recycler: androidx.recyclerview.widget.RecyclerView.Recycler,
                    state: androidx.recyclerview.widget.RecyclerView.State
                ) {
                    try {
                        super.onLayoutChildren(recycler, state)
                    } catch (e: IndexOutOfBoundsException) {
                        android.util.Log.w("PlayerFragment", "Caught Media3 settings RecyclerView inconsistency", e)
                    }
                }
            }
        } catch (e: Exception) {
            android.util.Log.w("PlayerFragment", "Could not patch exo_settings_listview", e)
        }
    }

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            playbackService = (binder as PlaybackService.LocalBinder).getService()
            // Initialize MediaSession with our player once service is bound
            player?.let { playbackService?.initializeSession(it) }
            // Mark UI as visible now that we have the service reference.
            // This handles the case where service connects after onStart() has already run.
            if (lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) {
                playbackService?.setPlayerUiVisible(true)
            }
            // Wire artwork callback: when MetadataManager loads artwork, pass to PlaybackService
            val service = playbackService
            metadataManager.artworkCallback = { bitmap ->
                service?.setArtwork(bitmap)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            // Called when service crashes or is killed - not during normal unbind
            playbackService = null
            bindingRequested = false
            // Clear artwork callback since service is gone
            metadataManager.artworkCallback = null

            // Attempt immediate rebind only if fragment is visible (started state)
            // This handles service death while user is actively watching video
            // Using lifecycle check to avoid rebinding when app is in background
            if (view != null && isAdded && lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) {
                android.util.Log.w("PlayerFragment", "Service disconnected unexpectedly - attempting rebind")
                bindingRequested = PlaybackService.bind(requireContext(), this)
            }
        }
    }

    // Overlay controls are now always visible for better UX
    // Users need constant access to quality, cast, and minimize buttons
    /** Holds the video this app last loaded to the receiver ([CastRemovalWatch.loaded]): it outlives this fragment. */
    @Inject lateinit var castWatch: CastRemovalWatch

    private val castSessionListener = object : com.google.android.gms.cast.framework.SessionManagerListener<com.google.android.gms.cast.framework.CastSession> {
        override fun onSessionStarted(session: com.google.android.gms.cast.framework.CastSession, sessionId: String) {
            loadMediaToCast()
            showMiniPlayPause()
        }

        override fun onSessionEnded(session: com.google.android.gms.cast.framework.CastSession, error: Int) {
            castWatch.loaded = null
            // Resume local playback
            player?.playWhenReady = true
            showMiniPlayPause()
        }

        override fun onSessionResumed(session: com.google.android.gms.cast.framework.CastSession, wasSuspended: Boolean) {
            loadMediaToCast()
            showMiniPlayPause()
        }

        override fun onSessionStarting(session: com.google.android.gms.cast.framework.CastSession) {}
        override fun onSessionStartFailed(session: com.google.android.gms.cast.framework.CastSession, error: Int) {}
        override fun onSessionEnding(session: com.google.android.gms.cast.framework.CastSession) {}
        override fun onSessionResuming(session: com.google.android.gms.cast.framework.CastSession, sessionId: String) {}
        override fun onSessionResumeFailed(session: com.google.android.gms.cast.framework.CastSession, error: Int) {}
        override fun onSessionSuspended(session: com.google.android.gms.cast.framework.CastSession, reason: Int) {}
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        viewModel.resumeAfterRebuild?.let { (stream, position, play, wasFloating) ->
            // The floating window ended in the rebuild, which brings no picture-in-picture callback: expanded or
            // closed, told apart only by the window focus ([playOnFocus]).
            val windowEnded = wasFloating && !requireActivity().isInPictureInPictureMode
            playOnFocus = play && windowEnded
            pendingResumeStreamId = stream
            pendingResumePositionMs = position.takeIf { it > 0L }
            pendingResumePlayWhenReady = play && !windowEnded
            userWantsToPlay = play && !windowEnded // onStart re-applies it: a paused video stays paused
            viewModel.resumeAfterRebuild = null
        }
        // Use MenuProvider API instead of deprecated setHasOptionsMenu(true)
        requireActivity().addMenuProvider(menuProvider, viewLifecycleOwner, Lifecycle.State.RESUMED)
        val binding = FragmentPlayerBinding.bind(view).also { binding = it }
        binding.appBarLayout.followDpadFocus(header = binding.collapsingToolbar, content = binding.playerScrollView)
        view.post { binding.playerView.takeDpadFocusFrom(view) }
        view.keepDpadFocusOn(binding.playerView)
        // Remote: Up from the progress bar goes to Play and Up from the centre controls (previous, rewind, play,
        // forward, next) to Fullscreen in the top bar, not to the nav rail; Down comes back. The top bar sits outside
        // PlayerView, so moving in it must also restart the controls' auto-hide timer or they vanish mid-way.
        binding.playerView.findViewById<View>(androidx.media3.ui.R.id.exo_progress)
            ?.nextFocusUpId = androidx.media3.ui.R.id.exo_play_pause
        binding.playerView.findViewById<ViewGroup>(androidx.media3.ui.R.id.exo_center_controls)
            ?.children?.forEach { it.nextFocusUpId = R.id.fullscreenButton }
        // The error/recovery panel's buttons too (by position Up picked the nav rail), and the video itself, which holds
        // focus while a panel blocks its controls: the top bar sits inside its bounds, so search by position misses it.
        listOf(binding.playerRetryButton, binding.playerRefreshStreamButton, binding.playerRecoveryRetryButton, binding.playerView)
            .forEach { it.nextFocusUpId = R.id.fullscreenButton }
        listOf(
            binding.minimizeButton, binding.audioLanguageButton, binding.subtitleButton,
            binding.qualityButton, binding.fullscreenButton, binding.castButton,
        ).forEach { button ->
            button.setOnFocusChangeListener { _, hasFocus -> if (hasFocus) binding.playerView.showController() }
            // Over the error or recovery panel, Down goes to its Retry instead of the Play behind it.
            button.setOnKeyListener { _, keyCode, event ->
                keyCode == KeyEvent.KEYCODE_DPAD_DOWN && event.action == KeyEvent.ACTION_DOWN &&
                    (if (binding.panelUp()) binding.panelAction() ?: binding.playerView
                    else binding.playerView.findViewById(androidx.media3.ui.R.id.exo_play_pause))?.requestFocus() == true
            }
        }

        // FIT is the safe default until AspectPolicy computes from actual video dimensions.
        fullscreenResizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT

        // Initialize Cast context
        try {
            castContext = com.google.android.gms.cast.framework.CastContext.getSharedInstance(requireContext())
        } catch (e: Exception) {
            // Cast not available
        }

        // Get playback arguments - check for playlist first, then single video
        val playlistId = arguments?.getString("playlistId")
        val videoId = arguments?.getString("videoId")
        val startIndex = arguments?.getInt("startIndex", 0) ?: 0
        val shuffled = arguments?.getBoolean("shuffled", false) ?: false
        // PR6.6: targetVideoId is the authoritative video to start at; startIndex is an optimization hint
        val targetVideoId = arguments?.getString("targetVideoId")

        // Extract metadata from nav args for fast-path playback (no backend fetch needed)
        val videoTitle = arguments?.getString("title") ?: getString(R.string.player_default_title)
        val channelName = arguments?.getString("channelName") ?: ""
        val thumbnailUrl = arguments?.getString("thumbnailUrl")
        val description = arguments?.getString("description")
        val durationSeconds = arguments?.getInt("durationSeconds", 0) ?: 0
        val viewCount = arguments?.getLong("viewCount", -1L)?.takeIf { it >= 0 }
        val sourceChannelId = arguments?.getString("channelId")?.takeIf { it.isNotBlank() }
        val liveChannelId = arguments?.getString(ARG_LIVE_CHANNEL_ID)?.takeIf { it.isNotBlank() }
        val liveLink = arguments?.getBoolean(ARG_LIVE_LINK, false) ?: false
        // Set by the channel Videos tab only (the Live tab passes channelId too): Up next is that channel's videos.
        val channelQueue = arguments?.getBoolean("channelQueue", false) ?: false

        val downloadId = arguments?.getString(ARG_DOWNLOAD_ID)

        when {
            // Offline downloads (1.0.3): Downloads "Open" and the player's Download button
            // play the completed file in this player, never the network.
            !downloadId.isNullOrEmpty() -> viewModel.loadDownload(downloadId)
            !playlistId.isNullOrEmpty() -> {
                // Playlist playback mode - load playlist and start from specified video
                // PR6.6: Pass targetVideoId as authoritative, startIndex as hint for fast path
                viewModel.loadPlaylist(playlistId, targetVideoId, startIndex, shuffled)
            }
            !videoId.isNullOrEmpty() -> {
                // Single video playback mode - fast path with metadata from nav args
                viewModel.loadVideo(
                    videoId = videoId,
                    title = videoTitle,
                    channelName = channelName,
                    thumbnailUrl = thumbnailUrl,
                    description = description,
                    durationSeconds = durationSeconds,
                    viewCount = viewCount,
                    sourceChannelId = sourceChannelId,
                    liveChannelId = liveChannelId,
                    liveLink = liveLink,
                    channelQueue = channelQueue,
                )
            }
        }

        // Workaround for Media3 PlayerControlView RecyclerView crash:
        // AudioTrackSelectionAdapter can trigger IndexOutOfBoundsException in GapWorker
        // when the track list changes while the settings menu is open. Replace the internal
        // settings RecyclerView's LinearLayoutManager with one that catches the exception.
        patchExoSettingsRecyclerView(binding.playerView)

        // Access Media3's internal navigation buttons
        // Note: These IDs are part of Media3's default player controls layout
        exoNextButton = binding.playerView.findViewById(androidx.media3.ui.R.id.exo_next)
        exoPrevButton = binding.playerView.findViewById(androidx.media3.ui.R.id.exo_prev)

        if (exoNextButton == null || exoPrevButton == null) {
            android.util.Log.w("PlayerFragment", "Media3 navigation buttons not found - check Media3 version compatibility")
        }

        // Ensure prev/next buttons are always visible (ExoPlayer may hide them if no playlist attached)
        exoNextButton?.visibility = View.VISIBLE
        exoPrevButton?.visibility = View.VISIBLE

        binding.audioOnlyToggle.setOnCheckedChangeListener { _, isChecked ->
            viewModel.setAudioOnly(isChecked)
        }

        // Setup description dropdown
        binding.descriptionHeader.setOnClickListener {
            val isExpanded = binding.videoDescription.isVisible
            binding.videoDescription.isVisible = !isExpanded
            binding.descriptionArrow.rotation = if (isExpanded) 0f else 180f
        }
        // Description text is YouTube HTML — enable link spans so anchors are tappable.
        binding.videoDescription.movementMethod = LinkMovementMethod.getInstance()

        // Setup action buttons
        binding.reportButton.setOnClickListener {
            val videoId = viewModel.state.value.currentItem?.streamId
            if (!videoId.isNullOrBlank()) {
                ContentReportBottomSheet.newInstance(ReportTargetType.VIDEO, videoId)
                    .show(childFragmentManager, ContentReportBottomSheet.TAG)
            }
        }

        binding.authorName.setOnClickListener {
            val item = viewModel.state.value.currentItem ?: return@setOnClickListener
            val channelId = item.approvedChannelId ?: return@setOnClickListener
            // The channel opens in the tabs under the player, which steps aside for it (the shell's destination
            // listener; on TV that closes the player, which detaches this fragment mid-navigate).
            tabNavController().navigate(
                R.id.action_global_channelDetailFragment,
                Bundle().apply {
                    putString(com.albunyaan.tube.ui.detail.ChannelDetailFragment.ARG_CHANNEL_ID, channelId)
                    putString(com.albunyaan.tube.ui.detail.ChannelDetailFragment.ARG_CHANNEL_NAME, item.channelName)
                }
            )
        }
        binding.authorName.isClickable = false // until the first render: only an approved channel's name links

        binding.favoriteButton.setOnClickListener {
            val wasFavorite = viewModel.state.value.isFavorite
            viewModel.toggleFavorite()
            // Show toast feedback - state will be inverted after toggle
            val messageRes = if (wasFavorite) {
                R.string.player_removed_from_favorites
            } else {
                R.string.player_added_to_favorites
            }
            Toast.makeText(requireContext(), messageRes, Toast.LENGTH_SHORT).show()
        }

        binding.shareButton.setOnClickListener {
            shareCurrentVideo()
        }

        binding.audioButton.setOnClickListener {
            binding.audioOnlyToggle.isChecked = !binding.audioOnlyToggle.isChecked
        }

        // Download button - shows quality picker, downloads are always allowed (no EULA gating)
        binding.downloadButton.setOnClickListener {
            showDownloadQualityPicker()
        }

        // Audio-language picker: button is hidden until the currently-playing
        // video exposes ≥2 audio-language tracks (NewPipe-surfaced dub locales).
        binding.audioLanguageButton.setOnClickListener {
            showAudioLanguagePicker()
        }

        binding.subtitleButton.setOnClickListener {
            showSubtitlePicker()
        }

        // Audio-language dialog result — apply the user's pick via the ViewModel,
        // which emits AudioTrackSwapReady that the main event handler catches
        // and rebuilds the MediaSource around.
        childFragmentManager.setFragmentResultListener(
            com.albunyaan.tube.ui.shorts.AudioLanguageDialog.REQUEST_KEY,
            viewLifecycleOwner
        ) { _, result ->
            val code = result.getString(
                com.albunyaan.tube.ui.shorts.AudioLanguageDialog.RESULT_SELECTED_LANGUAGE
            ) ?: return@setFragmentResultListener
            val streamState = viewModel.state.value.streamState
            if (streamState !is StreamState.Ready) return@setFragmentResultListener
            val options = streamState.selection.resolved.availableAudioLanguages()
            val chosen = options.firstOrNull { it.language == code } ?: return@setFragmentResultListener
            viewModel.selectAudioTrack(chosen.representative)
        }

        childFragmentManager.setFragmentResultListener(
            com.albunyaan.tube.ui.shared.SubtitlePickerDialog.REQUEST_KEY,
            viewLifecycleOwner
        ) { _, result ->
            val code = result.getString(com.albunyaan.tube.ui.shared.SubtitlePickerDialog.RESULT_SELECTED_CODE)
            player?.let { p ->
                p.trackSelectionParameters = if (code == null) {
                    p.trackSelectionParameters.buildUpon()
                        .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                        .build()
                } else {
                    p.trackSelectionParameters.buildUpon()
                        .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
                        .setPreferredTextLanguage(code)
                        .build()
                }
            }
            val track = if (code != null) {
                viewModel.getAvailableSubtitles().firstOrNull { it.languageCode == code }
            } else null
            viewModel.selectSubtitle(track)
        }

        // Register Fragment Result listener for download quality selection (survives process death)
        childFragmentManager.setFragmentResultListener(
            DownloadQualityDialog.REQUEST_KEY,
            viewLifecycleOwner
        ) { _, result ->
            val targetHeight = result.getInt(DownloadQualityDialog.RESULT_TARGET_HEIGHT)
                .takeIf { it != DownloadQualityDialog.NO_HEIGHT }
            val isAudioOnly = result.getBoolean(DownloadQualityDialog.RESULT_IS_AUDIO_ONLY)
            // ANDROID-PLAY-02: ask for POST_NOTIFICATIONS here, at the first real
            // download, not at app launch. Denial does not block the download.
            (activity as? MainActivity)?.requestNotificationPermissionForDownload()
            val started = viewModel.downloadCurrent(targetHeight, isAudioOnly)
            if (started) {
                Toast.makeText(requireContext(), R.string.download_started, Toast.LENGTH_SHORT).show()
            }
        }

        // Phones and tablets shrink the player to the mini window; a TV closes it (the arrow stays).
        val isTv = DeviceConfig.isTV(requireContext())
        if (!isTv) {
            binding.minimizeButton.setImageResource(R.drawable.ic_expand_more)
            binding.minimizeButton.contentDescription = getString(R.string.player_action_minimize)
        }
        // In fullscreen it acts as Back: fullscreen first (a mini window can't hold the fullscreen layout).
        binding.minimizeButton.setOnClickListener { if (!exitFullscreenIfActive()) nowPlaying.stepAside(isTv) }
        binding.miniControls.setOnClickListener { nowPlaying.expand() }
        viewLifecycleOwner.lifecycleScope.launch {
            SettingsPreferences(requireContext()).backgroundPlay.collect {
                backgroundPlay = it
                syncAutoPictureInPicture()
            }
        }
        binding.miniClose.setOnClickListener { nowPlaying.close() }
        binding.miniPlayPause.setOnClickListener { player?.let { androidx.media3.common.util.Util.handlePlayPauseButtonAction(it) } }
        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                nowPlaying.state.map { it.mode == NowPlaying.Mode.MINIMIZED }.distinctUntilChanged().collect(::setMiniMode)
            }
        }

        binding.fullscreenButton.setOnClickListener {
            toggleFullscreen()
        }

        binding.qualityButton.setOnClickListener {
            showQualitySelector()
        }

        // Overlay controls are always visible now - no click listener needed

        // Setup error retry buttons
        binding.playerRetryButton.setOnClickListener {
            muxedPinnedStreamId = null
            forbidden403Count = 0
            viewModel.retryCurrentStream()
        }
        binding.playerRefreshStreamButton.setOnClickListener {
            // Reset adaptive fallback flag - manual refresh should retry adaptive
            adaptiveFailedForCurrentStream = null
            muxedPinnedStreamId = null
            forbidden403Count = 0
            // Manual refresh: ALWAYS invalidate MPD first, regardless of rate limit.
            // This is intentional - user-initiated refresh should clear stale URLs even if
            // rate-limited, so the next allowed refresh uses fresh URLs.
            viewModel.state.value.currentItem?.streamId?.let { videoId ->
                mpdRegistry.unregisterBoth(videoId)
            }
            // PR5: Show feedback if rate-limited
            if (!viewModel.forceRefreshCurrentStream()) {
                Toast.makeText(requireContext(), R.string.player_refresh_rate_limited, Toast.LENGTH_SHORT).show()
            }
        }

        // Setup recovery retry button (shown when auto-recovery exhausted)
        binding.playerRecoveryRetryButton.setOnClickListener {
            // User manual retry - resets recovery state and forces stream refresh
            cancelStallWatchdog()
            viewModel.clearRecoveringState()
            // Reset adaptive fallback flag - manual retry should retry adaptive
            adaptiveFailedForCurrentStream = null
            muxedPinnedStreamId = null
            forbidden403Count = 0
            // Manual retry: ALWAYS invalidate MPD first, regardless of rate limit.
            // Same reasoning as refresh button - user action clears stale URLs.
            viewModel.state.value.currentItem?.streamId?.let { videoId ->
                mpdRegistry.unregisterBoth(videoId)
            }
            // PR5: Show feedback if rate-limited
            if (!viewModel.forceRefreshCurrentStream()) {
                Toast.makeText(requireContext(), R.string.player_refresh_rate_limited, Toast.LENGTH_SHORT).show()
            }
        }

        // Configure Cast button
        castContext?.let {
            com.google.android.gms.cast.framework.CastButtonFactory.setUpMediaRouteButton(
                requireContext().applicationContext,
                binding.castButton
            )
        }

        setupUpNextList(binding)
        setupPlayer(binding)
        collectViewState(binding)
        collectUiEvents()

        if (requireActivity().isInPictureInPictureMode) fitPictureInPicture(true) else fullscreenIfLandscape()
    }

    /**
     * Opening the player while the device is already in landscape delivers no
     * configuration change, so the auto-fullscreen in onConfigurationChanged() never
     * runs and the bottom nav stays visible over the video. Derive the state
     * from the current orientation instead; expanding the mini window is the same case. Phones only — tablets rest
     * in landscape, so this would fullscreen every open and hide the sw600dp layout's description and
     * up-next list. Skipped in multi-window/PiP, where a wide pane reports LANDSCAPE
     * without a landscape viewing posture; when the user already dismissed fullscreen by
     * button (this runs again on back-navigation to a retained fragment); and for known
     * portrait (9:16) sources, which the rotation path keeps out of landscape fullscreen. Nor in the mini window.
     */
    private fun fullscreenIfLandscape() {
        if (!requireContext().isTablet() &&
            nowPlaying.state.value.mode != NowPlaying.Mode.MINIMIZED &&
            resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE &&
            !requireActivity().isInMultiWindowMode &&
            !userDismissedFullscreen &&
            !lastVideoIsPortrait
        ) {
            isFullscreen = true
            updateFullscreenUi()
        }
    }

    override fun onStart() {
        super.onStart()
        // Bind to PlaybackService for MediaSession and background playback
        // Using bind() instead of start() avoids Android O+ foreground service timing issues
        // Guard: only bind once per view lifecycle to prevent stacking binds on repeated start/stop
        if (!bindingRequested) {
            bindingRequested = PlaybackService.bind(requireContext(), serviceConnection)
            // Start as foreground service for background playback capability.
            // Note: The service manages its own notification visibility based on UI state.
            startPlaybackServiceForForeground()
        }

        // Mark player UI as visible - this hides the notification to prevent banner intrusion
        playbackService?.setPlayerUiVisible(true)

        // Restore user's intended play state - don't force resume if user had paused
        player?.playWhenReady = userWantsToPlay
        castContext?.sessionManager?.addSessionManagerListener(castSessionListener, com.google.android.gms.cast.framework.CastSession::class.java)
    }

    /**
     * A floating window ended by a rebuild ([onViewCreated]): playing on is for the expand, which gives this screen the
     * window focus. Closed, the screen is still reported resumed (Android 16 tablet) but the launcher keeps the focus.
     */
    private var playOnFocus = false
    private val playOnFocusListener = ViewTreeObserver.OnWindowFocusChangeListener { focused -> if (focused) playAfterExpand() }

    private fun playAfterExpand() {
        binding?.root?.viewTreeObserver?.removeOnWindowFocusChangeListener(playOnFocusListener)
        if (!playOnFocus) return
        playOnFocus = false
        userWantsToPlay = true
        if (pendingResumePlayWhenReady != null) pendingResumePlayWhenReady = true // not prepared yet
        player?.play()
    }

    override fun onResume() {
        super.onResume()
        val root = binding?.root ?: return
        if (playOnFocus) if (root.hasWindowFocus()) playAfterExpand() else root.viewTreeObserver.addOnWindowFocusChangeListener(playOnFocusListener)
    }

    override fun onStop() {
        playOnFocus = false // the window was closed: it stays paused
        binding?.root?.viewTreeObserver?.removeOnWindowFocusChangeListener(playOnFocusListener)
        // Mark player UI as not visible - PlaybackService uses this combined with its own
        // ProcessLifecycleOwner observer to determine notification policy:
        // - Notification hidden only when: app foreground AND player UI visible
        // - Notification shown when: app background OR player UI not visible
        playbackService?.setPlayerUiVisible(false)

        // Don't pause playback - allow background audio
        castContext?.sessionManager?.removeSessionManagerListener(castSessionListener, com.google.android.gms.cast.framework.CastSession::class.java)
        super.onStop()
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        val isLandscape = newConfig.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        val orientationChanged = isLandscape != isFullscreen
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: isLandscape=$isLandscape, isFullscreen=$isFullscreen, orientationChanged=$orientationChanged, userDismissedFullscreen=$userDismissedFullscreen")

        // Clear the dismiss flag when user rotates back to portrait — next landscape rotation
        // should auto-enter fullscreen again. Skip the portrait arrival that our own exit
        // forced (weLockedOrientation still set): clearing it there let the unlock 500ms
        // later rotate straight back on a device physically resting in landscape, and
        // re-enter fullscreen — the exact loop this flag exists to prevent.
        if (!isLandscape && !weLockedOrientation) {
            userDismissedFullscreen = false
        }

        val isPortraitVideo = lastVideoIsPortrait

        if (pendingFullscreenExit && !isLandscape) {
            // Deferred fullscreen exit: toggleFullscreen() deferred exit restoration because
            // it was still in landscape. Now portrait has arrived — run exit UI after
            // orientation unlock is processed (below), then return.
        } else if (orientationChanged && nowPlaying.state.value.mode != NowPlaying.Mode.MINIMIZED) { // mini: no fullscreen
            // Portrait videos fullscreen in portrait, so auto-toggling on orientation
            // would either yank the user out of fullscreen on entry (landscape→portrait
            // rotation we requested ourselves) or auto-enter landscape fullscreen for a
            // 9:16 source. Skip the auto-toggle and let the explicit button drive it.
            if (isPortraitVideo) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: portrait video, skipping auto-toggle")
            } else if (requireActivity().isInPictureInPictureMode) {
                // The floating window's fullscreen is [fitPictureInPicture]'s, whatever its shape (a square video's
                // window reports portrait).
            } else if (requireContext().isTablet()) {
                // A tablet's turn neither enters nor leaves fullscreen ([fullscreenIfLandscape]): its button does. A
                // fullscreen fits the video to the new shape (a landscape zoom would crop it in portrait).
                if (isFullscreen) updateFullscreenUi()
            } else if (isLandscape && userDismissedFullscreen) {
                // Don't auto-enter fullscreen if user explicitly exited via button while in landscape.
                // This prevents the "exit → orientation unlock → re-enter" loop.
                // Consume the dismissal here rather than on the portrait arrival: the exit forces
                // portrait itself, so clearing it there re-armed the loop, and on a device resting
                // in portrait no further config change would ever arrive to clear it. Suppressing
                // exactly one landscape auto-enter keeps the flag from persisting indefinitely.
                // ponytail: costs one swallowed rotate-to-landscape after a button-exit on a
                // portrait-resting phone. Root fix is for toggleFullscreen()'s exit to release the
                // orientation lock instead of forcing SCREEN_ORIENTATION_PORTRAIT, which removes
                // the bounce and this flag entirely — needs the full device matrix first.
                userDismissedFullscreen = false
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: skipping auto-fullscreen (user dismissed, flag consumed)")
            } else {
                isFullscreen = isLandscape
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: calling updateFullscreenUi (orientation changed)")
                updateFullscreenUi()
            }
        } else if (isFullscreen) {
            // Even if orientation didn't change (e.g., 180° rotation while in landscape),
            // reapply fullscreen UI to ensure system bars and layout remain correct.
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: calling updateFullscreenUi (already fullscreen)")
            updateFullscreenUi()
        }

        // Only release orientation lock when EXITING fullscreen and we've reached portrait.
        // When ENTERING fullscreen, we keep the lock active (SENSOR_LANDSCAPE) to prevent
        // the phone from rotating back to portrait while user is watching fullscreen.
        if (weLockedOrientation && targetOrientationIsLandscape != null) {
            val reachedTarget = (targetOrientationIsLandscape == true && isLandscape) ||
                               (targetOrientationIsLandscape == false && !isLandscape)
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: weLockedOrientation=true, target=${if (targetOrientationIsLandscape == true) "LANDSCAPE" else "PORTRAIT"}, reachedTarget=$reachedTarget")
            if (reachedTarget) {
                // Decide enter-vs-exit by isFullscreen, not by target orientation —
                // portrait fullscreen for 9:16 videos has target=PORTRAIT but is an
                // ENTRY, and must keep the lock active just like landscape entry.
                if (isFullscreen) {
                    // Reached fullscreen target — clear flags but keep orientation locked
                    if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: reached fullscreen target, keeping lock active")
                    weLockedOrientation = false
                    targetOrientationIsLandscape = null
                } else {
                    // Exiting fullscreen — schedule unlock so device can rotate freely again.
                    // Cancel fallback timeout since config change fired successfully;
                    // reschedule with shorter delay to allow orientation to stabilize.
                    scheduleOrientationUnlock(ORIENTATION_UNLOCK_DELAY_MS)
                }
            }
        }

        // Execute deferred fullscreen exit AFTER orientation unlock is processed
        if (pendingFullscreenExit && !isLandscape) {
            pendingFullscreenExit = false
            pendingExitSafetyRunnable?.let { binding?.root?.removeCallbacks(it) }
            pendingExitSafetyRunnable = null
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onConfigurationChanged: executing deferred fullscreen exit (portrait arrived)")
            updateFullscreenUi()
        }
    }

    /**
     * Only while the video plays or rebuffers ([keepsScreenOn]): a paused or ended player, mini included, lets the screen
     * sleep. The window's own flag, not the PlayerView's keepScreenOn: a link resuming the activity makes the platform
     * re-send the window's live attributes (a view's keep-on included) as the app's own, and that copy outlives the view.
     */
    private fun keepScreenOn(on: Boolean) {
        val window = activity?.window ?: return
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun onDestroyView() {
        // Rebuilt, not closed: the new view resumes the live position (the player is released below).
        if (activity?.isChangingConfigurations == true) {
            viewModel.resumeAfterRebuild = player?.let { p ->
                preparedStreamKey?.first?.let {
                    PlayerViewModel.RebuildResume(it, p.currentPosition, p.playWhenReady, floating)
                }
            }
        }
        syncAutoPictureInPicture(allowed = false) // the activity keeps its params: a closed player floats nothing
        keepScreenOn(false) // The player's listener goes before its last state change (releasePlayerAsync).
        val leavingFullscreen = isFullscreen || pendingFullscreenExit // a deferred exit hasn't restored the UI yet
        pendingFullscreenExit = false
        pendingExitSafetyRunnable?.let { binding?.root?.removeCallbacks(it) }
        pendingExitSafetyRunnable = null

        // Cancel video render watchdog to prevent stale recovery triggers
        videoRenderWatchdogJob?.cancel()
        videoRenderWatchdogJob = null

        // Cancel any pending first-frame timeout and restore volume to prevent leaks.
        // Must restore volume BEFORE clearing the flag — if the player instance survives
        // this view (e.g. reused via PlaybackService), it would stay muted otherwise.
        firstFrameTimeoutRunnable?.let { firstFrameHandler.removeCallbacks(it) }
        firstFrameTimeoutRunnable = null
        if (mutedForStreamKey != null) {
            player?.volume = 1f
            mutedForStreamKey = null
        }

        // Remove legacy system UI visibility listener to prevent leaks
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            @Suppress("DEPRECATION")
            activity?.window?.decorView?.setOnSystemUiVisibilityChangeListener(null)
        }

        // Cancel any pending fullscreen retry runnables
        fullscreenRetryRunnable?.let { activity?.window?.decorView?.removeCallbacks(it) }
        fullscreenRetryRunnable = null

        // Cancel any pending orientation unlock
        cancelOrientationUnlock()

        // Reset orientation state to allow normal rotation when leaving player
        activity?.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        weLockedOrientation = false
        targetOrientationIsLandscape = null

        // CRITICAL: If leaving while in fullscreen, restore system bars and bottom nav
        // This prevents the fullscreen state from "leaking" to other screens
        if (leavingFullscreen) {
            restoreSystemUiOnExit()
        }
        // Unconditionally restore shell root — guards against edge case where
        // fitsSystemWindows was set to false but isFullscreen hasn't been set yet
        restoreShellRootView()

        // Cancel the buffering-stall watchdog to prevent stale refresh triggers
        cancelStallWatchdog()
        viewModel.onPlayerViewDestroyed()   // §9.1 step 4: no live reconnect polling once the screen is gone (Cubic r4)

        // Release MediaSession BEFORE releasing player (service doesn't own player lifecycle)
        playbackService?.releaseSession()

        // Unbind from PlaybackService - must unbind if we requested binding,
        // even if onServiceConnected hasn't fired yet (prevents ServiceConnection leak)
        if (bindingRequested) {
            requireContext().unbindService(serviceConnection)
            bindingRequested = false
        }
        playbackService = null

        // Phase 0 metrics: end session for current video
        viewModel.state.value.currentItem?.streamId?.let { streamId ->
            viewModel.metrics.onSessionEnded(streamId)
        }

        // Telemetry: flush the active PlaybackSession log line
        streamTelemetry.endSession()

        // Clean up player resources - ExoPlayer handles its own callback cleanup during release
        binding?.playerView?.player = null
        cancelTtlWatcher()
        preparedStreamKey = null
        preparedStreamUrl = null
        preparedIsAdaptive = false
        preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
        preparedQualityCapHeight = null
        factorySelectedVideoTrack = null
        adaptiveFailedForCurrentStream = null
        muxedPinnedStreamId = null
        forbidden403StreamId = null
        forbidden403Count = 0
        lastMetadataSyncedItemId = null

        // Cancel any pending artwork loading and clear callback
        metadataManager.cancelArtworkLoading()
        metadataManager.artworkCallback = null

        // Release player asynchronously to avoid ExoTimeoutException during fragment destruction.
        // The player's internal threads may be blocked (e.g., waiting for audio hardware),
        // and synchronous release would block the main thread until timeout.
        //
        // We post release() to the player's application looper (the looper it was created on).
        // This ensures thread safety while deferring execution. The key insight: onDestroyView()
        // returns immediately, allowing fragment destruction to complete; release() runs on the
        // next main loop iteration. This mitigates but doesn't fully eliminate UI jank if the
        // underlying audio hardware is truly blocked - but at least the blocking happens after
        // navigation completes rather than during it.
        //
        // If release() throws (extremely rare), it's caught and logged rather than crashing.
        player?.let { playerToRelease ->
            player = null
            releasePlayerAsync(playerToRelease, "onDestroyView")
        }

        binding = null
        super.onDestroyView()
    }

    private fun setupUpNextList(binding: FragmentPlayerBinding) {
        binding.upNextList.apply {
            // Use grid layout on tablets for better use of screen real estate
            // Phone: 1 column (list), Tablet: 2 columns
            val isTablet = requireContext().isTablet()
            layoutManager = if (isTablet) {
                GridLayoutManager(requireContext(), 2).apply {
                    // The footer spans the row, as in the channel Shorts grid.
                    spanSizeLookup = object : GridLayoutManager.SpanSizeLookup() {
                        override fun getSpanSize(position: Int) = if (position >= upNextAdapter.itemCount) spanCount else 1
                    }
                }
            } else {
                LinearLayoutManager(requireContext())
            }
            adapter = ConcatAdapter(upNextAdapter, upNextFooter)
            // Only add dividers for linear layout (list mode)
            if (!isTablet) {
                addItemDecoration(DividerItemDecoration(requireContext(), LinearLayoutManager.VERTICAL))
            }
        }
        // The list is wrap_content inside playerScrollView, so it never scrolls itself: page from the outer scroll.
        binding.playerScrollView.setOnScrollChangeListener(
            androidx.core.widget.NestedScrollView.OnScrollChangeListener { _, _, _, _, _ -> maybeLoadMoreUpNext(userScroll = true) }
        )
    }

    /**
     * Pages Up next when the scroll view is within a screen of its end, which also covers rows that fit on screen
     * with no scroll at all (CLAUDE.md large-screen rule: a scroll listener alone never fires there). Only a
     * [userScroll] may retry a failed page.
     */
    private fun maybeLoadMoreUpNext(userScroll: Boolean = false) {
        val scroll = binding?.playerScrollView?.takeIf { it.isShown } ?: return
        val content = scroll.getChildAt(0) ?: return
        if (content.bottom - (scroll.scrollY + scroll.height) > scroll.height) return
        val grown = grownUpNextWindow(upNextShown, upNextAdapter.itemCount, upNextAll.size)
        when {
            grown == null -> viewModel.loadMoreUpNext(userScroll) // every queued row shows: page the queue
            grown > upNextShown -> {
                upNextShown = grown
                upNextAdapter.submitList(upNextAll.take(upNextShown)) { scroll.post { maybeLoadMoreUpNext() } }
            }
        }
    }

    // Replaces MultiQualityMediaSourceFactory.createMediaSourceWithType. Maps the lean
    // DashSourceBuilder decision back onto MediaSourceResult so all downstream cache-hit,
    // TTL-watcher, recovery and metrics code keeps working unchanged.
    //
    // Accepted limitation: on a forceProgressive sticky-fallback retry where the user set a
    // manual quality cap, the Progressive branch picks best-quality muxed and does NOT honor
    // the cap (track-selector constraints don't apply to a single progressive track). This
    // matches the lean model; the old findBestTrackUnderCap path is intentionally dropped.
    // Only triggers in the rare (adaptive-failed + manual-cap) intersection.
    private fun buildMediaSourceResultViaDash(
        resolved: ResolvedStreams,
        audioOnly: Boolean,
        forceProgressive: Boolean
    ): MediaSourceResult {
        if (audioOnly) {
            val audio = resolved.audioTracks.maxByOrNull { it.bitrate ?: 0 } ?: resolved.audioTracks.firstOrNull()
            val source = dashSourceBuilder.buildAudioOnly(resolved)
                ?: throw IllegalStateException("No audio track for audio-only playback")
            return MediaSourceResult(source, isAdaptive = false, actualSourceUrl = audio?.url,
                adaptiveType = MediaSourceResult.AdaptiveType.NONE)
        }
        val built = dashSourceBuilder.build(resolved, forceProgressive)
            ?: throw IllegalStateException("DashSourceBuilder produced no playable source")
        return when (val d = built.decision) {
            is SourceDecision.LocalDash -> MediaSourceResult(built.source, true, d.dataUri,
                MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE, null)
            is SourceDecision.ServerDash -> MediaSourceResult(built.source, true, d.url,
                MediaSourceResult.AdaptiveType.DASH, null)
            is SourceDecision.Hls -> MediaSourceResult(built.source, true, d.url,
                MediaSourceResult.AdaptiveType.HLS, null)
            is SourceDecision.Progressive -> MediaSourceResult(built.source, false, d.videoUrl,
                MediaSourceResult.AdaptiveType.NONE,
                resolved.videoTracks.firstOrNull { it.url == d.videoUrl })
            is SourceDecision.None -> throw IllegalStateException("unreachable: build returned non-null")
        }
    }

    private fun setupPlayer(binding: FragmentPlayerBinding) {
        // Configure load control with adaptive buffering based on device memory class
        // Uses AdaptiveBufferPolicy to prevent OOM on low-end devices while maximizing
        // buffer capacity on high-memory devices for minimal rebuffering
        val loadControl = bufferPolicy.buildLoadControl()

        // Configure track selector for adaptive streaming quality constraints
        // Phase 3: Use QualityTrackSelector for CAP/LOCK mode support
        val trackSelector = if (featureFlags.isNeverFreezeAbrEnabled) {
            QualityTrackSelector(requireContext(), neverFreezeTrackSelectionFactory.create())
        } else {
            QualityTrackSelector.createForDiscreteQualities(requireContext())
        }.also { this.trackSelector = it }

        // Bound ABR up front on cellular. Without this, adaptive (HLS/DASH) playback starts
        // unconstrained from Int.MAX and the first segments grab a bitrate the 4G link can't
        // sustain — the "plays 2-3s then stalls" loop. No-op (unbounded) on WiFi.
        applyNetworkCeilingFromCurrentNetwork()

        // LegacySubtitleRenderersFactory re-enables legacy TTML/VTT decoding
        // on the TextRenderer; required because Media3 1.10 disables it by
        // default and our side-loaded subtitle pipeline needs it (see the
        // factory's KDoc).
        val renderersFactory = com.albunyaan.tube.player.LegacySubtitleRenderersFactory(requireContext())
            .setEnableDecoderFallback(true)

        val player = ExoPlayer.Builder(requireContext(), renderersFactory)
            .setLoadControl(loadControl)
            .setTrackSelector(trackSelector)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .setSeekBackIncrementMs(10000)
            .setSeekForwardIncrementMs(10000)
            .experimentalSetDynamicSchedulingEnabled(true)
            .build().also { this.player = it }

        player.playWhenReady = false

        binding.playerView.player = player
        // Side-loaded captions: pin a readable fixed text size + clean style so the
        // oversized fractional default doesn't make SubtitlePainter skip cues.
        binding.playerView.subtitleView?.applyCaptionStyle()
        player.addListener(viewModel.playerListener)

        // Re-pin every cue via normalizeSubtitleCue. YouTube auto-gen tracks
        // arrive top-anchored (`tts:displayAlign="before"` / `position:0%`),
        // and SubtitleView has no public flag to ignore embedded positioning
        // (it's `final`, so we can't subclass). normalizeSubtitleCue forces
        // bottom + full-width placement — see SubtitleStyle.kt for the geometry
        // and why DIMEN_UNSET can't be used (SubtitleView drops such cues).
        //
        // Registration order is load-bearing: PlayerView's own onCues listener
        // was added by `binding.playerView.player = player` above, and listeners
        // fire in registration order — so adding ours afterwards makes our
        // setCues the last write each tick. Synchronous (no View.post) keeps the
        // rewrite in the same frame, so the unmodified top placement never shows.
        player.addListener(object : Player.Listener {
            override fun onCues(cueGroup: androidx.media3.common.text.CueGroup) {
                val subView = binding?.playerView?.subtitleView ?: return
                // 16:9 player: default fraction keeps captions off the bottom edge
                // (incl. landscape fullscreen). No nav/title band to clear here.
                subView.setCues(cueGroup.cues.map { normalizeSubtitleCue(it) })
            }
        })

        player.addAnalyticsListener(object : AnalyticsListener {
            override fun onVideoDecoderInitialized(
                eventTime: AnalyticsListener.EventTime,
                decoderName: String,
                initializedTimestampMs: Long,
                initializationDurationMs: Long
            ) {
                val streamId = viewModel.state.value.currentItem?.streamId ?: return
                val isSoftwareFallback = decoderName.startsWith("c2.android.") ||
                    decoderName.startsWith("OMX.google.")
                viewModel.metrics.onDecoderSelected(streamId, decoderName, isSoftwareFallback)
                viewModel.metrics.onDecoderInitTime(streamId, initializationDurationMs)
                viewModel.metrics.onSurfaceType(streamId, "surface_view")
            }

            override fun onDroppedVideoFrames(
                eventTime: AnalyticsListener.EventTime,
                droppedFrames: Int,
                elapsedMs: Long
            ) {
                val streamId = viewModel.state.value.currentItem?.streamId ?: return
                viewModel.metrics.onDroppedFrames(streamId, droppedFrames)
            }
        })

        // Initialize MediaSession if service is already bound (e.g., after player rebuild during recovery)
        playbackService?.initializeSession(player)

        // Add listener to auto-hide controls when playback starts and handle errors
        playbackListener = createPlaybackListener(player)
        playbackListener?.let { player.addListener(it) }

        // Configure auto-hide controls
        binding.playerView.apply {
            setControllerAutoShow(true)
            setControllerHideOnTouch(true)
            controllerShowTimeoutMs = CONTROLS_TIMEOUT_MS
            setShowFastForwardButton(true)
            setShowNextButton(true)
            setShowPreviousButton(true)

            // Sync custom overlay controls with Media3 controller visibility
            setControllerVisibilityListener(
                PlayerView.ControllerVisibilityListener { visibility ->
                    if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Controller visibility changed: $visibility, " +
                        "playerView.resizeMode=$resizeMode, playerView.width=$width, playerView.height=$height")
                    binding.playerOverlayControls.visibility = visibility
                    keepPinned(visibility)

                    // Re-apply our custom prev/next button states when controller becomes visible
                    // This prevents Media3 from overriding our button configuration
                    if (visibility == View.VISIBLE) {
                        val state = viewModel.state.value
                        updatePlaylistNavigationButtons(state.hasPrevious, state.hasNext)
                    }

                    // DEBUG: Log after layout pass
                    post {
                        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "After controller visibility change layout: " +
                            "resizeMode=$resizeMode, width=$width, height=$height")
                    }
                }
            )
        }

        // Keep overlay controls visible initially (user needs to see quality button)
        binding.playerOverlayControls.visibility = View.VISIBLE

        // Setup gesture detector for seek gestures + resize mode toggle
        // Brightness/volume gestures removed to reduce complexity
        val playerGesture = PlayerGestureDetector(
            context = requireContext(),
            player = player,
            onCenterDoubleTap = { tryToggleFullscreenResizeMode() },
            // Use actual player view width for gesture zones (correct in split-screen, multi-window)
            viewWidthProvider = { binding.playerView.width }
        )
        gestureDetector = GestureDetector(requireContext(), playerGesture)

        // Attach gestures to player view
        binding.playerView.setOnTouchListener { _, event ->
            gestureDetector.onTouchEvent(event)
            false // Allow ExoPlayer to handle other touches
        }
    }

    private fun createPlaybackListener(player: ExoPlayer): Player.Listener {
        return object : Player.Listener {
            private var hasAutoHidden = false
            private var retryCount = 0
            private val maxRetries = 3
            private var streamRefreshCount = 0
            private val maxStreamRefreshes = 2
            // Lifetime bound (per video, reset only on a new stream — NOT on isPlaying)
            // for the unexpected-error recovery paths (else-branch refresh and
            // BEHIND_LIVE_WINDOW re-prepare). streamRefreshCount resets on every
            // isPlaying=true, which is correct for URL-expiry refreshes but would let a
            // partial-playback error (play-a-few-seconds → re-fail) loop forever. These
            // paths use this lifetime counter instead so they always terminate.
            private var unhandledErrorRecoveries = 0
            private val maxUnhandledErrorRecoveries = 3
            private var lastStreamIdForRetries: String? = null

            override fun onPositionDiscontinuity(
                oldPosition: Player.PositionInfo,
                newPosition: Player.PositionInfo,
                reason: Int
            ) {
                // A seek (user scrub or fast-forward) can land on an expired/range-rejected
                // segment URL and 403. Record it so a follow-up error on an adaptive stream is
                // treated as a transient refresh, not a slide toward the muxed 360p fallback.
                if (reason == Player.DISCONTINUITY_REASON_SEEK) {
                    seekTransientErrorGate.onSeek()
                }
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onIsPlayingChanged: isPlaying=$isPlaying, hasAutoHidden=$hasAutoHidden")
                binding?.miniPlayPause?.apply {
                    setImageResource(if (isPlaying) R.drawable.ic_pause else R.drawable.ic_play)
                    contentDescription = getString(if (isPlaying) R.string.player_action_pause else R.string.player_action_play)
                }
                val currentStreamId = viewModel.state.value.currentItem?.streamId
                if (isPlaying) {
                    // Phase 1B: Fallback - set start time if not already set at prepare().
                    // Normally set at prepare() for pre-playback 403 detection; this is a safety net.
                    if (streamPlaybackStartTimeMs == 0L) {
                        streamPlaybackStartTimeMs = android.os.SystemClock.elapsedRealtime()
                    }

                    // Phase 0 metrics: mark playback started
                    currentStreamId?.let { viewModel.metrics.onPlaybackStarted(it) }

                    // Note: PlaybackService is started as foreground in onStart() to satisfy
                    // Android's 5-second rule. MediaSessionService shows notification automatically
                    // once the MediaSession has a playing player attached.

                    // Playback is healthy again — cancel any pending stall watchdog.
                    cancelStallWatchdog()

                    // PR5: Reset rate limiter backoff for successful playback
                    currentStreamId?.let { streamId ->
                        viewModel.onPlaybackSuccess(streamId)
                    }

                    // Playback resumed: the seek-induced failure episode (if any) is over,
                    // so a future seek gets a fresh allowance of transient refreshes.
                    seekTransientErrorGate.onPlaybackResumed()

                    // streamRefreshCount gates the 403/refresh path and previously reset only
                    // on a stream CHANGE — so two successful seek-recoveries on one long video
                    // exhausted it, and the next seek-403 hit "stream unavailable" instead of
                    // recovering. Reset on every successful resume so the budget is per-failure-
                    // episode, not per-video-lifetime. Genuinely broken streams never reach
                    // isPlaying=true, so their cap (and the degradation budget) still holds.
                    streamRefreshCount = 0

                    if (!hasAutoHidden) {
                        // Auto-hide controls after playback starts
                        hasAutoHidden = true
                        retryCount = 0 // Reset retry count on successful playback

                        // Prefetch next items in queue when current video starts playing
                        viewModel.prefetchNextItems()

                        binding?.playerView?.postDelayed({
                            val currentBinding = binding ?: return@postDelayed
                            val pv = currentBinding.playerView
                            // A remote user moving through the controls keeps them; Media3's own timeout hides them.
                            val remoteInControls = !pv.isInTouchMode &&
                                (currentBinding.playerOverlayControls.hasFocus() || (pv.hasFocus() && !pv.isFocused))
                            if (player.isPlaying && !remoteInControls) {
                                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Auto-hiding controls: BEFORE - resizeMode=${pv.resizeMode}, " +
                                    "width=${pv.width}, height=${pv.height}")
                                currentBinding.playerView.hideController()
                                // Also explicitly hide overlay controls
                                currentBinding.playerOverlayControls.visibility = View.GONE
                                pv.post {
                                    if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Auto-hiding controls: AFTER - resizeMode=${pv.resizeMode}, " +
                                        "width=${pv.width}, height=${pv.height}")
                                }
                            }
                        }, 3000) // 3 seconds delay to give user time to see controls
                    }
                } else {
                    // Phase 0 metrics: mark playback paused
                    currentStreamId?.let { viewModel.metrics.onPlaybackPaused(it) }
                }
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onPlaybackStateChanged: state=$playbackState")

                // Phase 0 metrics: track rebuffering
                if (playbackState == Player.STATE_BUFFERING) {
                    viewModel.state.value.currentItem?.streamId?.let { streamId ->
                        viewModel.metrics.onRebufferingStarted(streamId)
                    }
                    // Telemetry: only count mid-play rebuffers (not initial buffering before first frame)
                    if (videoFrameRendered) {
                        streamTelemetry.recordRebuffer()
                    }
                }

                // Minimal stall watchdog (replaces the old multi-step stall ladder):
                // a silent buffering stall past the threshold re-resolves fresh URLs and
                // resumes at position. Cancel on any non-buffering state.
                if (playbackState == Player.STATE_BUFFERING) {
                    scheduleStallWatchdog()
                } else {
                    cancelStallWatchdog()
                }

                // Mark playback as started for this stream on first READY so the stall watchdog
                // only arms for mid-playback stalls, not slow cold-start buffering (which would
                // otherwise re-resolve a slow-but-working initial load into a false failure).
                if (playbackState == Player.STATE_READY) {
                    viewModel.state.value.currentItem?.streamId?.let { playbackStartedStreamId = it }
                }

                // Cancel video render watchdog on terminal states
                if (playbackState == Player.STATE_IDLE || playbackState == Player.STATE_ENDED) {
                    videoRenderWatchdogJob?.cancel()
                }

                // When a new video loads, reset the auto-hide flag
                if (playbackState == Player.STATE_IDLE) {
                    val currentStreamId = viewModel.state.value.currentItem?.streamId
                    if (currentStreamId != lastStreamIdForRetries) {
                        lastStreamIdForRetries = currentStreamId
                        retryCount = 0
                        streamRefreshCount = 0
                        unhandledErrorRecoveries = 0
                        // Genuinely new video (not a same-stream refresh): clear seek-transient
                        // state so a stale seek from the previous video can't leak across.
                        seekTransientErrorGate.onNewStream()
                    }
                    hasAutoHidden = false
                }

                // Handle playback ended
                if (playbackState == Player.STATE_ENDED) {
                    val advanced = viewModel.markCurrentComplete()
                    if (advanced) {
                        player.playWhenReady = true
                    }
                }
            }

            override fun onEvents(player: Player, events: Player.Events) {
                if (events.containsAny(Player.EVENT_PLAY_WHEN_READY_CHANGED, Player.EVENT_PLAYBACK_STATE_CHANGED)) {
                    keepScreenOn(keepsScreenOn(player.playWhenReady, player.playbackState))
                    syncAutoPictureInPicture() // playing, buffering included: Home floats it
                }
            }

            override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                // Track user intent for lifecycle restoration
                // Only update when change is due to user interaction (not system events like audio focus)
                if (reason == Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST) {
                    userWantsToPlay = playWhenReady
                }
            }

            override fun onRenderedFirstFrame() {
                videoFrameRendered = true
                videoRenderWatchdogJob?.cancel()

                // A/V sync: first video frame is now visible — unmute audio so
                // the user hears audio exactly when they see the first frame.
                // Only unmute if this callback belongs to the stream we muted for,
                // preventing a stale mute from a previous stream triggering here.
                if (mutedForStreamKey != null && mutedForStreamKey == preparedStreamKey) {
                    firstFrameTimeoutRunnable?.let { firstFrameHandler.removeCallbacks(it) }
                    firstFrameTimeoutRunnable = null
                    mutedForStreamKey = null
                    if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "First frame rendered, unmuting audio")
                    player?.volume = 1f
                }

                // Phase 0 metrics: track first frame rendered (for TTFF)
                viewModel.state.value.currentItem?.streamId?.let { streamId ->
                    viewModel.metrics.onFirstFrameRendered(streamId)
                }

                // Telemetry: record time-to-first-frame in the active session
                streamTelemetry.recordFirstFrame()
            }

            override fun onVideoSizeChanged(videoSize: androidx.media3.common.VideoSize) {
                syncAutoPictureInPicture() // the floating window takes the new video's shape (Up next)
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "onVideoSizeChanged: width=${videoSize.width}, height=${videoSize.height}, " +
                    "pixelWidthHeightRatio=${videoSize.pixelWidthHeightRatio}, " +
                    "playerViewResizeMode=${binding?.playerView?.resizeMode}")

                if (videoSize.width > 0 && videoSize.height > 0) {
                    val rotated = videoSize.unappliedRotationDegrees == 90 || videoSize.unappliedRotationDegrees == 270
                    // Cache post-rotation (displayed) dimensions so AspectPolicy and the
                    // portrait-fullscreen detector both see what the user will actually
                    // see on screen — many 9:16 sources are encoded landscape with a 90°
                    // rotation tag and would otherwise be mis-computed as landscape.
                    // Pixel aspect ratio inverts with the swap: PAR is defined relative
                    // to the encoded width/height, so swapping demands 1/PAR. Square
                    // pixels (PAR=1) are unaffected; anamorphic sources need this.
                    lastVideoWidth = if (rotated) videoSize.height else videoSize.width
                    lastVideoHeight = if (rotated) videoSize.width else videoSize.height
                    val rawPar = videoSize.pixelWidthHeightRatio
                    val safePar = if (rawPar.isFinite() && rawPar > 0f) rawPar else 1f
                    lastPixelRatio = if (rotated) 1f / safePar else safePar
                    lastVideoIsPortrait = lastVideoHeight > lastVideoWidth

                    // Telemetry uses the cached (rotation-aware) values so the
                    // mismatch metric reflects what the user actually sees on
                    // screen, not the encoded frame.
                    val videoAspect = (lastVideoWidth.toFloat() * lastPixelRatio) / lastVideoHeight.toFloat()
                    val dm = resources.displayMetrics
                    val screenAspect = maxOf(dm.widthPixels, dm.heightPixels).toFloat() / minOf(dm.widthPixels, dm.heightPixels).toFloat()
                    viewModel.state.value.currentItem?.streamId?.let { streamId ->
                        viewModel.metrics.onAspectMismatch(streamId, abs(screenAspect - videoAspect))
                    }

                    if (isFullscreen && !userToggledResizeMode) {
                        val pv = binding?.playerView ?: return
                        val screenW = pv.width.takeIf { it > 0 } ?: resources.displayMetrics.widthPixels
                        val screenH = pv.height.takeIf { it > 0 } ?: resources.displayMetrics.heightPixels
                        // Use the cached (rotation-aware) PAR alongside the cached
                        // displayed dims — passing the raw videoSize.pixelWidthHeightRatio
                        // here would mismatch when the cached dims were swapped above.
                        fullscreenResizeMode = AspectPolicy.computeResizeMode(
                            screenW, screenH, lastVideoWidth, lastVideoHeight,
                            lastPixelRatio, cropBudget
                        )
                        pv.resizeMode = fullscreenResizeMode
                    }
                }

                val targetResizeMode = if (isFullscreen) fullscreenResizeMode else AspectRatioFrameLayout.RESIZE_MODE_FIT
                binding?.playerView?.let { pv ->
                    if (pv.resizeMode != targetResizeMode) {
                        pv.resizeMode = targetResizeMode
                    }
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                videoRenderWatchdogJob?.cancel()

                val httpResponseCode = findHttpResponseCode(error.cause)
                android.util.Log.e(
                    "PlayerFragment",
                    "Player error: ${error.errorCodeName}, retryCount=$retryCount, streamRefreshCount=$streamRefreshCount, http=$httpResponseCode",
                    error
                )

                val lifecycleOwner = viewLifecycleOwnerLiveData.value
                if (lifecycleOwner == null) {
                    android.util.Log.w("PlayerFragment", "Skipping error recovery: view lifecycle not available")
                    return
                }

                // Handle different error types
                when (error.errorCode) {
                    PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED,
                    PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT,
                    PlaybackException.ERROR_CODE_IO_UNSPECIFIED -> {
                        // Network errors - retry with backoff
                        if (retryCount < maxRetries) {
                            retryCount++
                            val delayMs = retryCount * 1500L
                            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Retrying playback in ${delayMs}ms (attempt $retryCount)")
                            // Use lifecycle-aware coroutine to prevent crashes if fragment is destroyed
                            lifecycleOwner.lifecycleScope.launch {
                                delay(delayMs)
                                player.prepare()
                                player.playWhenReady = true
                            }
                        } else {
                            // If prepare retries are exhausted, try re-resolving stream URLs as a last resort.
                            if (streamRefreshCount < maxStreamRefreshes) {
                                streamRefreshCount++
                                requestStreamRefreshAndResume(
                                    "network retries exhausted (${error.errorCodeName})"
                                )
                            } else {
                                // Use safe context access to prevent crash if fragment is detached
                                surfaceRecoveryExhausted()
                                context?.let { ctx ->
                                    Toast.makeText(ctx, R.string.player_stream_error, Toast.LENGTH_SHORT).show()
                                }
                            }
                        }
                    }
                    PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS -> {
                        // HTTP error - check for 403 specifically for telemetry and geo-restriction handling
                        handle403OrHttpError(
                            player = player,
                            error = error,
                            httpResponseCode = httpResponseCode,
                            lifecycleOwner = lifecycleOwner,
                            currentStreamRefreshCount = streamRefreshCount,
                            maxStreamRefreshes = maxStreamRefreshes,
                            onStreamRefresh = { streamRefreshCount++ }
                        )
                    }
                    PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND,
                    PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE,
                    PlaybackException.ERROR_CODE_PARSING_CONTAINER_MALFORMED,
                    PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED -> {
                        // Stream URL expired/invalid - re-resolve URLs and resume.
                        if (streamRefreshCount < maxStreamRefreshes) {
                            streamRefreshCount++
                            requestStreamRefreshAndResume(
                                "source invalid/expired (${error.errorCodeName}, http=${httpResponseCode ?: "n/a"})"
                            )
                        } else {
                            surfaceStreamUnavailable()
                        }
                    }
                    // Decoder errors - 4K/VP9/AV1 may not be supported on all devices
                    // Auto step-down to lower quality that the device can decode
                    PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
                    PlaybackException.ERROR_CODE_DECODER_QUERY_FAILED,
                    PlaybackException.ERROR_CODE_DECODING_FAILED,
                    PlaybackException.ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES,
                    PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED -> {
                        android.util.Log.w("PlayerFragment", "Decoder error: ${error.errorCodeName} - attempting quality step-down")
                        handleDecoderError(player, error)
                    }
                    PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW -> {
                        // The live edge moved past our buffered position. The correct
                        // recovery is to jump back into the live window and re-prepare,
                        // NOT a stream re-resolve. Bounded by the lifetime counter so a
                        // device that can't keep pace with a live stream can't oscillate
                        // seek→prepare→fall-behind→error forever; after the cap we surface
                        // an error instead of an endless re-prepare cycle.
                        if (unhandledErrorRecoveries < maxUnhandledErrorRecoveries) {
                            unhandledErrorRecoveries++
                            android.util.Log.w("PlayerFragment", "Behind live window — seeking to live edge and re-preparing ($unhandledErrorRecoveries/$maxUnhandledErrorRecoveries)")
                            player.seekToDefaultPosition()
                            player.prepare()
                        } else {
                            surfaceRecoveryExhausted()
                            context?.let { ctx ->
                                Toast.makeText(ctx, getString(R.string.player_stream_error) + ": ${error.errorCodeName}", Toast.LENGTH_LONG).show()
                            }
                        }
                    }
                    else -> {
                        // Previously toast-only: every unhandled code (TIMEOUT,
                        // IO_NO_PERMISSION, CLEARTEXT_NOT_PERMITTED,
                        // INVALID_HTTP_CONTENT_TYPE, AUDIO_TRACK_INIT/WRITE_FAILED, DRM,
                        // UNSPECIFIED) left the player in STATE_IDLE with a frozen
                        // surface and no recovery. Attempt a generic stream re-resolve +
                        // resume first; only fall back to a toast once recovery is
                        // exhausted, instead of freezing. Bounded by the LIFETIME counter
                        // (not streamRefreshCount, which resets on isPlaying) so an error
                        // that allows brief playback before re-failing can't loop forever.
                        if (unhandledErrorRecoveries < maxUnhandledErrorRecoveries) {
                            unhandledErrorRecoveries++
                            requestStreamRefreshAndResume(
                                "unhandled player error (${error.errorCodeName}, http=${httpResponseCode ?: "n/a"})"
                            )
                        } else {
                            surfaceRecoveryExhausted()
                            context?.let { ctx ->
                                Toast.makeText(ctx, getString(R.string.player_stream_error) + ": ${error.errorCodeName}", Toast.LENGTH_LONG).show()
                            }
                        }
                    }
                }
            }
        }
    }

    private fun collectViewState(binding: FragmentPlayerBinding) {
        viewLifecycleOwner.lifecycleScope.launch {
            viewModel.state.collectLatest { state ->
                binding.audioOnlyToggle.isChecked = state.audioOnly
                syncAutoPictureInPicture()
                updatePlayerStatus(binding, state)
                val currentItem = state.currentItem
                // A later open of this video expands this player rather than restarting it: as soon as it is shown,
                // before (or without) a resolved stream.
                currentItem?.let { nowPlaying.playing(arguments?.getLong(NowPlaying.KEY_OPEN_ID) ?: 0L, it.streamId) }

                // Update new UI elements with real metadata
                if (currentItem != null) {
                    binding.videoTitle.text = currentItem.title
                    binding.authorName.text = currentItem.channelName

                    // Format view count and time
                    val viewText = currentItem.viewCount?.let { count ->
                        when {
                            count >= 1_000_000 -> getString(R.string.views_count_millions, count / 1_000_000.0)
                            count >= 1_000 -> getString(R.string.views_count_thousands, count / 1_000.0)
                            else -> getString(R.string.views_count, count.toInt())
                        }
                    } ?: getString(R.string.player_no_views)

                    binding.videoStats.text = viewText
                    binding.videoDescription.text =
                        PlayerDescriptions.render(currentItem.description)
                            ?: getString(R.string.player_no_description)

                    // Note: MediaSession metadata sync moved to maybePrepareStream()
                    // to ensure player has a valid media source before updating metadata.
                } else {
                    binding.videoTitle.text = getString(R.string.player_no_current_item)
                    binding.authorName.text = ""
                    binding.videoStats.text = ""
                    binding.videoDescription.text = getString(R.string.player_no_description)
                }
                // An empty name still takes a line: collapse it (empty on downloads that predate it).
                binding.authorName.isVisible = binding.authorName.text.isNotEmpty()
                // Only an approved channel is a link: clickable (focus, ripple, TalkBack action) exactly then.
                binding.authorName.isClickable = currentItem?.approvedChannelId != null
                // The approval lands after prepare synced the MediaSession without a name: give the lock screen it too.
                if (currentItem != null && lastMetadataSyncedItemId == currentItem.id &&
                    lastMetadataSyncedArtist != currentItem.channelName
                ) {
                    syncMediaSessionMetadata(currentItem, force = true)
                }

                // Update favorite button UI based on state
                binding.favoriteIcon.setImageResource(
                    if (state.isFavorite) R.drawable.ic_favorite else R.drawable.ic_favorite_border
                )
                binding.favoriteLabel.text = getString(
                    if (state.isFavorite) R.string.player_action_favorited else R.string.player_action_favorite
                )

            updateDownloadControls(binding, state)
            // Show audio-language button only when the current video exposes
            // multiple language tracks (NewPipe-surfaced dub locales). For
            // single-track videos we hide the control entirely.
            val ready = state.streamState as? StreamState.Ready
            val langCount = ready?.selection?.resolved?.availableAudioLanguages()?.size ?: 0
            binding.audioLanguageButton.isVisible = langCount >= 2
            val hasSubtitles = ready?.selection?.resolved?.subtitleTracks?.isNotEmpty() == true
            binding.subtitleButton.isVisible = hasSubtitles
            if (BuildConfig.DEBUG) {
                android.util.Log.d(
                    "PlayerAudioLangBtn",
                    "streamId=${ready?.streamId} langCount=$langCount visible=${binding.audioLanguageButton.isVisible}"
                )
            }
            // A local file has one quality, no known view count, is not castable, and has no queue.
            binding.videoStats.isVisible = !state.playingDownload
            binding.qualityButton.isVisible = !state.playingDownload
            binding.castButton.isVisible = !state.playingDownload
            binding.upNextHeader.isVisible = !state.playingDownload
            // The server rejects a favourite with no channel, and older downloads have none.
            binding.favoriteButton.isVisible = state.canFavorite
            // Audio does nothing on a local file with no video track, or with no file at all.
            binding.audioButton.isVisible = !state.playingDownload || ready?.selection?.video != null
            upNextShown = upNextWindowFor(upNextShown, upNextAll, state.upNext)
            upNextAll = state.upNext
            upNextAdapter.submitList(state.upNext.take(upNextShown)) { binding.playerScrollView.post { maybeLoadMoreUpNext() } }
            upNextFooter.setState(
                when {
                    state.upNextPageFailed -> ListFooterAdapter.FooterState.Error()
                    state.upNextRetrying -> ListFooterAdapter.FooterState.Loading
                    else -> ListFooterAdapter.FooterState.Hidden
                }
            )
            binding.upNextList.isVisible = state.upNext.isNotEmpty() || upNextFooter.itemCount > 0
            // Update ExoPlayer prev/next buttons based on playlist position
            // Always keep buttons visible but visually indicate disabled state
            updatePlaylistNavigationButtons(state.hasPrevious, state.hasNext)
            maybePrepareStream(state)
            }
        }
    }

    /**
     * Collect UI events from ViewModel (errors, live stream refresh, etc).
     * Handles one-shot events that shouldn't be part of persistent state.
     */
    private fun collectUiEvents() {
        viewLifecycleOwner.lifecycleScope.launch {
            viewModel.uiEvents.collect { event ->
                when (event) {
                    is PlayerUiEvent.FavoriteToggleFailed -> {
                        Toast.makeText(
                            requireContext(),
                            getString(event.messageRes),
                            Toast.LENGTH_SHORT
                        ).show()
                    }
                    is PlayerUiEvent.LiveStreamRefreshReady -> {
                        handleLiveStreamRefresh(event)
                    }
                    is PlayerUiEvent.AudioTrackSwapReady -> {
                        // All adaptive types (HLS, DASH, SYNTH_ADAPTIVE) take
                        // the rebuild path: filter the resolved selection
                        // down to the chosen audio track, invalidate any
                        // cached MPD, and re-resolve the stream.
                        //
                        // Earlier we steered HLS natively via
                        // `setPreferredAudioLanguage`. That triggered a
                        // Media3 1.10.0 regression (androidx/media#3161):
                        // narrowing the active selection to length=1 against
                        // a multi-rendition HLS group caused
                        // `HlsChunkSource.createFallbackOptions` to OOB on
                        // the next chunk load error, killing the playback
                        // thread. Fix is committed upstream but unreleased,
                        // so we route HLS through the rebuild path too.
                        if (BuildConfig.DEBUG) android.util.Log.d(
                            "PlayerFragment",
                            "AudioTrackSwapReady: streamId=${event.streamId} lang=${event.newSelection.audio.language} adaptiveType=$preparedAdaptiveType"
                        )
                        // HLS manifests carry every audio rendition, so the
                        // filtered audioTracks list below is ignored when the
                        // factory picks HLS. Poison HLS for this video so the
                        // rebuild falls through to DASH/SYNTH, which respects
                        // the single-track filter and actually swaps audio.
                        mpdRegistry.unregisterBoth(event.streamId)
                        if (event.newSelection.audio.source ==
                            com.albunyaan.tube.data.extractor.AudioTrackSource.WEB_DUB
                        ) {
                            // Grace window so the merge's re-buffer isn't read as a stall and refreshed
                            // away (the flap). Re-armed on every swap, so re-attaches extend it.
                            dubSwapSuppressUntilMs = android.os.SystemClock.elapsedRealtime() +
                                DUB_SWAP_STALL_GRACE_MS
                            // Web dub: mergedResolved already carries VR-native audio + the resolved
                            // dub — do NOT filter to one track; DashSourceBuilder merges VR video + dub
                            // audio. Select the dub by language once the merged source is prepared.
                            handleLiveStreamRefresh(
                                PlayerUiEvent.LiveStreamRefreshReady(event.streamId, event.newSelection)
                            )
                            event.newSelection.audio.language?.let { lang ->
                                player?.let { p ->
                                    p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                                        .setPreferredAudioLanguage(lang)
                                        .build()
                                }
                            }
                        } else if (
                            // AdaptiveType has BOTH SYNTHETIC_DASH and SYNTH_ADAPTIVE and the
                            // synthetic-DASH pipeline reports the latter, so accept either rather
                            // than depend on which one a given call site happened to set.
                            (preparedAdaptiveType == MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE ||
                                preparedAdaptiveType == MediaSourceResult.AdaptiveType.SYNTHETIC_DASH) &&
                            event.newSelection.audio.language != null
                        ) {
                            // Synthetic DASH carries every language as its own AdaptationSet (see
                            // resolvedForFactory in maybePrepareStream), so steer the track selector
                            // instead of rebuilding: the swap is seamless, with no re-resolve, no new
                            // MediaSource and no re-buffer — the same in-place mechanism a quality
                            // change uses. The blanket rebuild existed for androidx/media#3161, an
                            // ArrayIndexOutOfBoundsException during HLS stream fallback; that is an
                            // HLS-extension bug (fixed in Media3 1.10.1, and this app is on 1.11.0),
                            // so it never applied to DASH. HLS keeps the rebuild path below.
                            val lang = event.newSelection.audio.language
                            player?.let { p ->
                                p.trackSelectionParameters = p.trackSelectionParameters.buildUpon()
                                    .setPreferredAudioLanguage(lang)
                                    .build()
                            }
                            if (BuildConfig.DEBUG) android.util.Log.d(
                                "PlayerFragment",
                                "Audio swap steered in place (no rebuild): lang=$lang"
                            )
                        } else {
                            if (preparedAdaptiveType == MediaSourceResult.AdaptiveType.HLS) {
                                hlsPoisonRegistry.poisonHls(
                                    event.streamId,
                                    reason = "Audio language swap — HLS ignores per-rendition filter"
                                )
                            }
                            val filteredResolved = event.newSelection.resolved.copy(
                                audioTracks = listOf(event.newSelection.audio)
                            )
                            val filteredSelection = event.newSelection.copy(resolved = filteredResolved)
                            handleLiveStreamRefresh(
                                PlayerUiEvent.LiveStreamRefreshReady(event.streamId, filteredSelection)
                            )
                        }
                    }
                    is PlayerUiEvent.DubAudioResolveFailed -> {
                        Toast.makeText(requireContext(), R.string.player_stream_error, Toast.LENGTH_SHORT).show()
                    }
                }
            }
        }
    }

    /**
     * Cancel any in-flight MPD TTL watcher. Safe to call repeatedly.
     */
    private fun cancelTtlWatcher() {
        ttlWatcher?.cancel()
        ttlWatcher = null
    }

    /**
     * Arm the proactive MPD TTL watcher for the current synthetic-DASH stream.
     *
     * The synthetic-DASH MPD generator produces manifests whose embedded CDN URLs
     * expire — `SyntheticDashMpdRegistry.MPD_TTL_MS` is a conservative 15-minute
     * lower bound. Without a proactive refresh, ExoPlayer hits a 403 on the next
     * chunk fetch when URLs go stale and the user sees a visible stall while the
     * reactive recovery path (`onPlayerError → handle403OrHttpError`) re-resolves.
     *
     * The watcher fires at 90% TTL and triggers `forceRefreshForProactiveTtl()`,
     * which goes through the standard StreamState.Ready prepare path — same
     * MediaSource swap that quality switches use. Position is preserved by
     * `maybePrepareStream` via the `isQualitySwitch` branch.
     *
     * Only relevant for SYNTH_ADAPTIVE / SYNTHETIC_DASH; real HLS/DASH manifests
     * carry their own segment-template TTLs and don't need this.
     *
     * Mirrors the Shorts wiring in `PlayerBinder.prepareAndPlay`.
     */
    private fun armTtlWatcher(streamId: String, adaptiveType: MediaSourceResult.AdaptiveType) {
        cancelTtlWatcher()
        if (!featureFlags.isTtlWatcherEnabled) return
        if (adaptiveType != MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE &&
            adaptiveType != MediaSourceResult.AdaptiveType.SYNTHETIC_DASH) return
        ttlWatcher = com.albunyaan.tube.player.MpdTtlWatcher(
            videoId = streamId,
            registry = mpdRegistry,
            // Fires regardless of playWhenReady. A skip-when-paused variant was
            // considered to avoid a rare 1-frame play-state stomp race in
            // forceRefreshCurrentStreamInternal — but because MpdTtlWatcher is
            // single-shot, skipping leaves no later opportunity to refresh, so a
            // user pausing through 90% TTL and resuming hours later would get a
            // visible reactive 403 stall on the first segment. Refreshing during
            // pause is the lesser evil for this app's perf-focused UX.
            onRefreshNeeded = {
                // Guard: only refresh if this stream is still current. The watcher is single-shot
                // and cancelled on every new prepare, but capture-and-check prevents refreshing a
                // stream the user already navigated away from (mirrors the Shorts watcher).
                if (viewModel.state.value.currentItem?.streamId == streamId) {
                    viewModel.forceRefreshForProactiveTtl()
                }
            }
        ).also { it.start(viewLifecycleOwner.lifecycleScope) }
    }


    /**
     * Handle seamless live stream URL refresh without stopping playback.
     * Saves current position, swaps media source, and resumes at same position.
     */
    private fun handleLiveStreamRefresh(event: PlayerUiEvent.LiveStreamRefreshReady) {
        val currentPlayer = player ?: return
        val currentStreamState = viewModel.state.value.streamState

        // Verify we're still playing the same stream
        if (currentStreamState !is StreamState.Ready || currentStreamState.streamId != event.streamId) {
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Live refresh: stream changed, ignoring")
            return
        }

        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Live refresh: seamlessly swapping to fresh URLs for ${event.streamId}")

        // Save current playback state
        val currentPosition = currentPlayer.currentPosition
        val wasPlaying = currentPlayer.playWhenReady
        val audioOnly = viewModel.state.value.audioOnly

        // Create new media source with fresh URLs
        val resolved = event.newSelection.resolved
        val mediaSourceResult = try {
            buildMediaSourceResultViaDash(resolved, audioOnly, forceProgressive = false)
        } catch (e: Exception) {
            android.util.Log.e("PlayerFragment", "Live refresh: failed to create media source", e)
            return
        }

        // Seamless swap: set new source, prepare, seek to position, continue playing
        try {
            currentPlayer.setMediaSource(mediaSourceResult.source)
            currentPlayer.prepare()

            // Phase 1B: Set playback start time for HLS early 403 detection
            streamPlaybackStartTimeMs = android.os.SystemClock.elapsedRealtime()

            // For live streams, don't seek to old position if it's stale
            // Live streams may have moved forward; seekTo(currentPosition) could fail
            // Let the player start at the live edge instead
            if (!resolved.isLive && currentPosition > 0) {
                currentPlayer.seekTo(currentPosition)
            }

            currentPlayer.playWhenReady = wasPlaying

            // Update prepared state
            preparedStreamUrl = mediaSourceResult.actualSourceUrl
            preparedIsAdaptive = mediaSourceResult.isAdaptive
            preparedAdaptiveType = mediaSourceResult.adaptiveType

            // Re-arm the TTL watcher around the new MPD entry. The previous
            // watcher (if any) is cancelled inside armTtlWatcher.
            armTtlWatcher(event.streamId, mediaSourceResult.adaptiveType)

            // Force sync MediaSession metadata after source swap (setMediaSource may reset it)
            viewModel.state.value.currentItem?.let { item ->
                syncMediaSessionMetadata(item, force = true)
            }

            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Live refresh: seamless swap completed")
        } catch (e: Exception) {
            android.util.Log.e("PlayerFragment", "Live refresh: swap failed", e)
        }
    }

    /**
     * MenuProvider implementation for options menu handling.
     * Replaces deprecated setHasOptionsMenu(true) / onCreateOptionsMenu / onOptionsItemSelected pattern.
     */
    private val menuProvider = object : MenuProvider {
        override fun onCreateMenu(menu: Menu, menuInflater: MenuInflater) {
            menuInflater.inflate(R.menu.player_menu, menu)
        }

        // Minimized, the screen is the tabs': PiP would show them, not the video.
        override fun onPrepareMenu(menu: Menu) {
            listOf(R.id.action_captions, R.id.action_enter_pip, R.id.action_report).forEach { menu.findItem(it)?.isVisible = !isMini }
        }

        override fun onMenuItemSelected(menuItem: MenuItem): Boolean {
            return when (menuItem.itemId) {
                R.id.action_captions -> {
                    showSubtitlePicker()
                    true
                }
                R.id.action_enter_pip -> {
                    enterPictureInPicture()
                    true
                }
                R.id.action_report -> {
                    showReportSheet()
                    true
                }
                else -> false
            }
        }
    }

    /**
     * Open the content report bottom sheet for the currently playing video.
     * Parent context (channelId / playlistId / contentSubType) flows in via
     * the navigation arguments — the originating list (channel videos tab,
     * playlist detail, etc.) puts them on the Bundle so the resolved report
     * targets the correct exclusion bucket without the user having had to
     * long-press in the list.
     */
    private fun showReportSheet() {
        val videoId = viewModel.state.value.currentItem?.streamId
            ?: arguments?.getString("videoId")
        if (videoId.isNullOrBlank()) {
            Toast.makeText(requireContext(), R.string.player_video_not_ready, Toast.LENGTH_SHORT).show()
            return
        }
        val playlistId = arguments?.getString("playlistId")?.takeIf { it.isNotBlank() }
        val channelId = arguments?.getString("channelId")?.takeIf { it.isNotBlank() }
        val parentType = when {
            playlistId != null -> com.albunyaan.tube.data.report.ReportTargetType.PLAYLIST
            channelId != null -> com.albunyaan.tube.data.report.ReportTargetType.CHANNEL
            else -> null
        }
        val parentId = playlistId ?: channelId
        val contentSubType = arguments?.getString(ARG_CONTENT_SUBTYPE)?.let {
            runCatching { com.albunyaan.tube.data.report.ReportContentSubType.valueOf(it) }.getOrNull()
        }
        com.albunyaan.tube.ui.report.ContentReportBottomSheet
            .newInstance(
                targetType = com.albunyaan.tube.data.report.ReportTargetType.VIDEO,
                targetId = videoId,
                parentType = parentType,
                parentId = parentId,
                contentSubType = contentSubType,
            )
            .show(parentFragmentManager, com.albunyaan.tube.ui.report.ContentReportBottomSheet.TAG)
    }

    /**
     * Start PlaybackService as a foreground service to enable media notification.
     *
     * MediaSessionService requires startForegroundService() (not just bindService) to properly
     * transition to foreground mode and show notifications. This is called when playback starts.
     *
     * **Lifecycle safety:** Only starts the service if the fragment is in STARTED state or later.
     * This prevents race conditions where the fragment navigates away before the service can
     * satisfy its foreground requirement.
     */
    private fun startPlaybackServiceForForeground() {
        val context = context ?: return

        // Safety check: Only start foreground service if fragment is in proper lifecycle state
        // This prevents starting the service during rapid navigation that could race with onStop
        if (!lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) {
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Skipping startForegroundService - fragment not started")
            return
        }

        try {
            val intent = Intent(context, PlaybackService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Started PlaybackService for foreground notification")
        } catch (e: Exception) {
            android.util.Log.w("PlayerFragment", "Failed to start PlaybackService for foreground", e)
        }
    }

    private fun showQualitySelector() {
        val streamState = viewModel.state.value.streamState
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "showQualitySelector: streamState = $streamState")

        // Source the list from the ViewModel, which reads ready-OR-recovering. This lets the
        // user drop resolution DURING a stall — the exact moment they most want to.
        val allQualities = viewModel.getAvailableQualities(adaptiveActive = preparedIsAdaptive)
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "getAvailableQualities returned: ${allQualities.size} qualities")

        if (allQualities.isEmpty()) {
            // Distinguish "settled but no tracks" from "genuinely not ready yet".
            val msg = if (streamState is StreamState.Ready) {
                R.string.player_quality_unavailable
            } else {
                R.string.player_video_not_ready
            }
            Toast.makeText(requireContext(), msg, Toast.LENGTH_LONG).show()
            return
        }

        // Show ALL available qualities, sorted from HIGHEST to LOWEST (users prefer better quality first)
        val sortedQualities = allQualities.sortedByDescending { it.track.height ?: 0 }

        // Create enhanced labels with resolution info (e.g., "1080p (1920x1080)")
        val labels = sortedQualities.map { quality ->
            val track = quality.track
            when {
                track.width != null && track.height != null -> "${quality.label} (${track.width}x${track.height})"
                else -> quality.label
            }
        }.toTypedArray()

        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Quality labels: ${labels.joinToString()}")

        val currentQuality = viewModel.currentVideoQualityLabel()
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Current quality: $currentQuality")

        val currentIndex = sortedQualities.indexOfFirst { it.label == currentQuality }

        MaterialAlertDialogBuilder(requireContext())
            .setTitle(R.string.player_quality_dialog_title)
            .setSingleChoiceItems(labels, currentIndex) { dialog, which ->
                val selectedQuality = sortedQualities[which]
                viewModel.selectQuality(selectedQuality.track)
                Toast.makeText(requireContext(), getString(R.string.player_quality_switching, selectedQuality.label), Toast.LENGTH_SHORT).show()
                dialog.dismiss()
            }
            .setNegativeButton(android.R.string.cancel, null)
            .show()
    }

    /**
     * Shows a quality picker dialog for downloading the current video.
     *
     * Displays available video qualities from the resolved streams.
     * When a quality is selected, starts the download with the chosen targetHeight.
     *
     * Uses Fragment Result API for process-death safety. The listener is registered
     * in onViewCreated() so it survives configuration changes and process death.
     */
    /**
     * Show the audio-language picker. No-op if the current stream has fewer
     * than two selectable languages — the rail button is already hidden in
     * that case, but we guard against rare races where state changed between
     * the tap and the menu open.
     */
    private fun showAudioLanguagePicker() {
        val streamState = viewModel.state.value.streamState
        if (streamState !is StreamState.Ready) return
        val options = streamState.selection.resolved.availableAudioLanguages()
        if (options.size < 2) return
        val triples = options.map { opt ->
            val label = if (opt.isOriginal) {
                getString(R.string.shorts_audio_track_original_prefix, opt.displayName)
            } else opt.displayName
            Triple(opt.language, label, opt.isOriginal)
        }
        com.albunyaan.tube.ui.shorts.AudioLanguageDialog
            .newInstance(triples, streamState.selection.audio.language)
            .show(childFragmentManager, com.albunyaan.tube.ui.shorts.AudioLanguageDialog.TAG)
    }

    private fun showDownloadQualityPicker() {
        val streamState = viewModel.state.value.streamState

        if (streamState !is StreamState.Ready) {
            Toast.makeText(requireContext(), R.string.player_stream_error, Toast.LENGTH_SHORT).show()
            return
        }

        DownloadQualityDialog.newInstance(
            resolvedStreams = streamState.selection.resolved
        ).show(childFragmentManager, DownloadQualityDialog.TAG)
    }

    private fun showSubtitlePicker() {
        val subtitles = viewModel.getAvailableSubtitles()
        if (subtitles.isEmpty()) return
        val tracks = subtitles.map { Triple(it.languageCode, it.languageName, it.isAutoGenerated) }
        val currentCode = player?.trackSelectionParameters?.let { params ->
            if (params.disabledTrackTypes.contains(C.TRACK_TYPE_TEXT)) null
            else params.preferredTextLanguages.firstOrNull()
        }
        com.albunyaan.tube.ui.shared.SubtitlePickerDialog.newInstance(tracks, currentCode)
            .show(childFragmentManager, com.albunyaan.tube.ui.shared.SubtitlePickerDialog.TAG)
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean) {
        binding?.audioOnlyToggle?.isEnabled = !isInPictureInPictureMode
        fitPictureInPicture(isInPictureInPictureMode)
        // The floating window closed (not opened back into the app, which resumes it): the video stops, as on YouTube.
        if (!isInPictureInPictureMode && lifecycle.currentState == Lifecycle.State.CREATED) player?.pause()
        super.onPictureInPictureModeChanged(isInPictureInPictureMode)
    }

    /**
     * The floating window shows the player, never the tabs: a mini window floats as the full video. A fullscreen put on
     * for the window comes off with it (a tablet's landscape never turned it on). Also from a view built inside the
     * window, should the activity be recreated there (MainActivity's configChanges leave out smallestScreenSize).
     */
    private fun fitPictureInPicture(isInPictureInPictureMode: Boolean) {
        floating = isInPictureInPictureMode
        binding?.let {
            val controls = !isInPictureInPictureMode && !isMini // the floating window takes no tap
            it.playerView.useController = controls
            if (controls) it.playerView.showController() else it.playerOverlayControls.isVisible = false
        }
        if (isInPictureInPictureMode) {
            nowPlaying.expand()
            if (!isFullscreen) {
                fullscreenForPip = true
                isFullscreen = true
                updateFullscreenUi()
            }
        } else if (fullscreenForPip) {
            fullscreenForPip = false
            if (isFullscreen) {
                isFullscreen = false
                updateFullscreenUi()
            }
        }
    }

    /** This view shows the floating window. Its own record: before Android 11 the activity asks the system live, and a
     *  screen being rebuilt is no longer reported floating ([onDestroyView]). */
    private var floating = false

    /** [onPictureInPictureModeChanged] turned fullscreen on for the floating window. */
    private var fullscreenForPip = false

    /** The Background play setting, for [floatsOnLeave]. */
    private var backgroundPlay = SettingsPreferences.DEFAULT_BACKGROUND_PLAY

    /**
     * Owner 2026-12-16 (as YouTube and Netflix): leaving the app over a playing video floats it in the system's window,
     * from the mini window too. Not audio-only, whose sound plays on in the background anyway; not on TV; not with
     * Background play off (iOS ruling 34 too).
     */
    private fun floatsOnLeave(): Boolean = isAdded && player?.let { keepsScreenOn(it.playWhenReady, it.playbackState) } == true &&
        !viewModel.state.value.audioOnly && backgroundPlay && !DeviceConfig.isTV(requireContext()) &&
        requireContext().packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) // Android 8 throws without

    /** Android 12+: the system floats the video on its own Home gesture. Never called without the feature: the system throws. */
    private fun syncAutoPictureInPicture(allowed: Boolean = floatsOnLeave()) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            activity?.packageManager?.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) == true
        ) {
            activity?.setPictureInPictureParams(pictureInPictureParams().setAutoEnterEnabled(allowed).build())
        }
    }

    /** Before Android 12, from [MainActivity.onUserLeaveHint]: the user leaving, never a screen the app opens itself. */
    fun enterPictureInPictureOnLeave() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S && floatsOnLeave()) enterPictureInPicture()
    }

    private fun pictureInPictureParams(): PictureInPictureParams.Builder {
        val format = player?.videoFormat
        return PictureInPictureParams.Builder().setAspectRatio(pictureInPictureRatio(format?.width ?: 0, format?.height ?: 0))
    }

    private fun enterPictureInPicture() {
        if (player != null) requireActivity().enterPictureInPictureMode(pictureInPictureParams().build())
    }

    private fun updatePlayerStatus(binding: FragmentPlayerBinding, state: PlayerState) {
        // §9.1 step 4: a live channel's reconnect (up to ~12 min over an ended or stopped player, where ExoPlayer shows
        // no spinner) shows the recovery overlay as laid out: spinner, "Resolving stream…", no Retry. A first load keeps
        // today's look. The overlay's spinner is the only one meanwhile; otherwise the layouts' show_buffering="always".
        val reconnecting = state.liveReconnecting
        binding.playerView.setShowBuffering(
            if (reconnecting) PlayerView.SHOW_BUFFERING_NEVER else PlayerView.SHOW_BUFFERING_ALWAYS
        )
        when (val streamState = state.streamState) {
            StreamState.Idle -> {
                binding.playerErrorOverlay.visibility = View.GONE
                binding.playerRecoveryOverlay.visibility = View.GONE
            }
            StreamState.Loading -> {
                binding.playerErrorOverlay.visibility = View.GONE
                binding.playerRecoveryOverlay.isVisible = reconnecting
                if (reconnecting) {
                    binding.playerRecoveryProgress.isVisible = true
                    binding.playerRecoveryMessage.text = getString(R.string.player_status_resolving)
                    binding.playerRecoveryRetryButton.isVisible = false
                }
            }
            is StreamState.Error -> {
                // Show error overlay with retry options; ensure buttons are visible
                // (they may have been hidden by a prior ContentUnavailable state)
                binding.playerErrorOverlay.visibility = View.VISIBLE
                binding.playerErrorTitle.text = getString(R.string.player_error_title)
                binding.playerErrorMessage.text = getString(streamState.messageRes)
                // A download's Error is a missing or unplayable file: neither action can fix it.
                binding.playerRetryButton.isVisible = !state.playingDownload
                binding.playerRefreshStreamButton.isVisible = !state.playingDownload
                binding.playerRecoveryOverlay.visibility = View.GONE
            }
            StreamState.ContentUnavailable -> {
                // Video has been archived — show unavailable overlay, hide retry/refresh buttons
                // since re-resolving won't help. Provide only a back/dismiss action.
                binding.playerErrorOverlay.visibility = View.VISIBLE
                binding.playerErrorTitle.text = getString(R.string.content_unavailable_title)
                binding.playerErrorMessage.text = getString(R.string.content_unavailable_message)
                binding.playerRetryButton.visibility = View.GONE
                binding.playerRefreshStreamButton.visibility = View.GONE
                binding.playerRecoveryOverlay.visibility = View.GONE
            }
            is StreamState.Ready -> {
                binding.playerErrorOverlay.visibility = View.GONE
                binding.playerRecoveryOverlay.visibility = View.GONE
            }
            is StreamState.RecoveryExhausted -> {
                // Show recovery overlay with retry button (exhausted state)
                binding.playerRecoveryOverlay.visibility = View.VISIBLE
                binding.playerRecoveryProgress.visibility = View.GONE
                binding.playerRecoveryMessage.text = getString(R.string.player_recovery_exhausted_message)
                // A local file has nothing to re-resolve: Retry would only hide this overlay.
                binding.playerRecoveryRetryButton.isVisible = !state.playingDownload
                binding.playerErrorOverlay.visibility = View.GONE
            }
        }
        // The mini window has room only for its own buttons; expanding shows the panel again (setMiniMode re-runs this).
        if (isMini) {
            binding.playerErrorOverlay.isVisible = false
            binding.playerRecoveryOverlay.isVisible = false
        }
        showMiniPlayPause()
        // Remote: a panel over the video hides the controls behind it, so they can't take focus. Focus the panel
        // covered (on the video or its controls) moves to the panel's first action (Retry), or to the video itself.
        val panelUp = binding.panelUp()
        binding.playerView.descendantFocusability =
            if (panelUp) ViewGroup.FOCUS_BLOCK_DESCENDANTS else ViewGroup.FOCUS_AFTER_DESCENDANTS // Media3's default
        binding.playerView.pinControls(panelUp && !binding.root.isInTouchMode)
        if (panelUp && !binding.root.isInTouchMode && binding.playerView.hasFocus()) {
            (binding.panelAction() ?: binding.playerView).requestFocus()
        }
    }

    private fun FragmentPlayerBinding.panelUp() = playerErrorOverlay.isVisible || playerRecoveryOverlay.isVisible

    /** The first action shown on the error or recovery panel, if any. */
    private fun FragmentPlayerBinding.panelAction(): View? =
        listOf(playerRetryButton, playerRefreshStreamButton, playerRecoveryRetryButton).firstOrNull { it.isShown }

    private fun updateDownloadControls(binding: FragmentPlayerBinding, state: PlayerState) {
        val button = binding.downloadButton
        val currentItem = state.currentItem
        val downloadEntry = state.currentDownload

        // Playing a download's file there is nothing to download or open, so no button at all.
        button.isVisible = !state.playingDownload
        if (currentItem == null || state.playingDownload) {
            button.isEnabled = false
            button.setOnClickListener(null)
            return
        }

        when (downloadEntry?.status) {
            DownloadStatus.COMPLETED -> {
                button.isEnabled = true
                button.setOnClickListener { openDownload(downloadEntry) }
            }
            // In progress: a second tap would enqueue a duplicate.
            DownloadStatus.RUNNING, DownloadStatus.QUEUED, DownloadStatus.PAUSED -> {
                button.isEnabled = false
                button.setOnClickListener(null)
            }
            else -> {
                // No active download - show quality picker for new downloads
                button.isEnabled = true
                button.setOnClickListener {
                    showDownloadQualityPicker()
                }
            }
        }
    }

    /**
     * Surface the manual-retry escape hatch. Flips [streamState] to
     * [StreamState.RecoveryExhausted] (only from Ready; no-op otherwise),
     * which makes the player retry button visible at terminal "we give up" points so a
     * permanently-failing stream never sits on a spinner with toasts alone. Purely a UI
     * state flip — it does not touch the player, playback, or the refresh path, and the
     * normal Ready transition clears it if the stream self-recovers.
     */
    private fun surfaceRecoveryExhausted() {
        viewModel.setRecoveryExhaustedState()
    }

    /**
     * Single re-resolve recovery path: re-extract fresh stream URLs and resume at the
     * saved position. Used by every error/stall recovery branch. The MPD invalidation
     * + [PlayerViewModel.forceRefreshForAutoRecovery] rate-limiter below are the
     * battle-tested core that prevents 403 loops — do not alter their ordering.
     *
     * @param reason Human-readable reason for logging
     */
    private fun requestStreamRefreshAndResume(reason: String) {
        val currentItem = viewModel.state.value.currentItem ?: return
        val currentPlayer = player ?: return
        if (viewModel.state.value.playingDownload) {
            // A local file has no URL to refresh: its re-read is the same Ready, which lands
            // (Main.immediate) before the stop below and never re-prepares, leaving a dead,
            // silent player. Say the file cannot play, as for a missing one; no rate limiter.
            android.util.Log.w("PlayerFragment", "Local file failed: $reason")
            currentPlayer.stop()
            viewModel.setErrorState(R.string.player_stream_unavailable)
            return
        }

        val resumePosition = currentPlayer.currentPosition.coerceAtLeast(0L)
        val wasPlayWhenReady = currentPlayer.playWhenReady

        android.util.Log.w(
            "PlayerFragment",
            "Refreshing stream for ${currentItem.streamId} at ${resumePosition}ms: $reason"
        )

        // A 403/error right after a user seek on a multi-quality adaptive stream is a transient
        // failure (expired / range-rejected segment URL), not a failing stream. Refresh and
        // rebuild the SAME adaptive manifest WITHOUT spending the degrade-to-muxed budget —
        // otherwise repeated seeks march the player down to a permanent single muxed 360p track.
        val seekTransient = seekTransientErrorGate.tryClaimSeekTransientRefresh(preparedAdaptiveType)
        if (seekTransient) {
            android.util.Log.i(
                "PlayerFragment",
                "Seek-induced transient on $preparedAdaptiveType — rebuilding adaptive manifest"
            )
        }

        // PR5: Check if refresh is allowed BEFORE stopping player to avoid leaving playback stuck.
        // AUTO_RECOVERY has reserved budget that won't be blocked by manual limits.
        val refreshAllowed = viewModel.forceRefreshForAutoRecovery()

        if (!refreshAllowed) {
            // Rate-limited: don't stop player, show toast and let current playback continue.
            // This prevents the player from being stuck in stopped state when refresh is blocked.
            android.util.Log.w("PlayerFragment", "Stream refresh blocked by rate limiter, continuing playback")
            // Only surface the full-screen manual-retry overlay if playback is NOT actually
            // progressing — otherwise it would cover working video (the "let playback continue"
            // case cubic flagged). A toast is enough when playback continues.
            if (player?.isPlaying != true) {
                // No extraction allowed, but an adaptive VOD source still has its muxed track
                // in hand: play that (no extraction, no limiter) before giving up.
                if (preparedIsAdaptive && currentHasMuxedFallback()) {
                    playMuxedFromCurrentStreams("refresh rate-limited: $reason")
                    return
                }
                surfaceRecoveryExhausted()
            }
            context?.let { ctx ->
                Toast.makeText(ctx, R.string.player_refresh_rate_limited, Toast.LENGTH_SHORT).show()
            }
            return
        }

        // Refresh is proceeding - now safe to stop player and clear state
        // CRITICAL: Invalidate cached MPD before refresh to prevent reusing stale signed URLs.
        // Without this, a refresh within the MPD TTL can hit the cache and reuse the same
        // failing URLs, causing 403 loops. This ensures the next media source build regenerates
        // the MPD with fresh URLs from the new extraction.
        mpdRegistry.unregisterBoth(currentItem.streamId)
        if (BuildConfig.DEBUG) {
            android.util.Log.d("PlayerFragment", "Invalidated cached MPD for ${currentItem.streamId} before refresh")
        }

        captureResumeAndResetPrepared(currentItem.streamId, resumePosition, wasPlayWhenReady)
        currentPlayer.stop()

        context?.let { ctx ->
            Toast.makeText(ctx, R.string.player_status_resolving, Toast.LENGTH_SHORT).show()
        }
    }

    /**
     * Rebuild the current stream as its muxed progressive track from the streams already in
     * hand (sticky [muxedPinnedStreamId]) and resume at the same position. No
     * extraction, so it never calls [PlayerViewModel.forceRefreshForAutoRecovery] or spends
     * the rate limiter. See [next403Step].
     */
    private fun playMuxedFromCurrentStreams(reason: String) {
        val streamId = viewModel.state.value.currentItem?.streamId ?: return
        val currentPlayer = player ?: return
        android.util.Log.w(
            "PlayerFragment",
            "Playing muxed track for $streamId at ${currentPlayer.currentPosition}ms: $reason"
        )
        muxedPinnedStreamId = streamId
        captureResumeAndResetPrepared(
            streamId,
            currentPlayer.currentPosition.coerceAtLeast(0L),
            currentPlayer.playWhenReady
        )
        currentPlayer.stop()
        maybePrepareStream(viewModel.state.value)
    }

    private fun currentHasMuxedFallback(): Boolean =
        hasMuxedFallback((viewModel.state.value.streamState as? StreamState.Ready)?.selection?.resolved)

    /** Save where to resume and drop the prepared-source state so the next prepare rebuilds. */
    private fun captureResumeAndResetPrepared(streamId: String, resumePosition: Long, playWhenReady: Boolean) {
        pendingResumeStreamId = streamId
        pendingResumePositionMs = resumePosition.takeIf { it > 0L }
        pendingResumePlayWhenReady = playWhenReady
        preparedStreamKey = null
        preparedStreamUrl = null
        preparedIsAdaptive = false
        preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
        preparedQualityCapHeight = null
        factorySelectedVideoTrack = null
    }

    /** Recovery is out of steps: show the retry overlay and say the stream is unavailable. */
    private fun surfaceStreamUnavailable() {
        surfaceRecoveryExhausted()
        context?.let { ctx ->
            Toast.makeText(ctx, R.string.player_stream_unavailable, Toast.LENGTH_SHORT).show()
        }
    }

    /**
     * Arm the minimal buffering-stall watchdog. Posts a single delayed runnable; when it
     * fires, if the player is STILL buffering AND the stream hasn't changed, it routes to
     * [requestStreamRefreshAndResume] (re-resolve fresh URLs + resume at position). No
     * escalation ladder, no attempt counter — [PlayerViewModel.forceRefreshForAutoRecovery]
     * rate-limits repeats. VOD waits 6s; live waits 45s (live buffers more by nature).
     */
    private fun scheduleStallWatchdog() {
        val streamId = viewModel.state.value.currentItem?.streamId ?: return
        // Only arm for mid-playback stalls: a stream that hasn't reached READY yet is still in its
        // (possibly slow) initial cold-start buffer. playbackStartedStreamId is set on the first READY.
        if (playbackStartedStreamId != streamId) return
        val activePlayer = player ?: return
        // Re-arm fresh on each BUFFERING transition for the current stream.
        stallWatchdogRunnable?.let { stallWatchdogHandler.removeCallbacks(it) }
        stallWatchdogStreamId = streamId
        val bufferedAtArm = activePlayer.bufferedPosition
        val thresholdMs = if (currentStreamIsLive) STALL_WATCHDOG_LIVE_MS else STALL_WATCHDOG_VOD_MS
        val runnable = Runnable {
            val p = player ?: return@Runnable
            // Only act if still buffering and on the same stream we armed for.
            if (p.playbackState != Player.STATE_BUFFERING) return@Runnable
            if (viewModel.state.value.currentItem?.streamId != stallWatchdogStreamId) return@Runnable
            // Distinguish a STUCK buffer (no progress -> likely expired URLs / dead segment, where a
            // re-resolve helps) from a SLOW-but-working one (buffer advancing on a poor network, where
            // re-resolving would only discard the partial buffer and re-fetch over the same slow link
            // -- a re-resolve loop that turns a playable video into a hard failure). Only re-resolve
            // when genuinely stuck; otherwise re-arm and keep buffering through.
            if (p.bufferedPosition > bufferedAtArm) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Stall watchdog: buffer advancing (slow network), re-arming instead of re-resolving")
                scheduleStallWatchdog()
                return@Runnable
            }
            // A web-dub merge just re-prepared the player; let its re-buffer finish rather than
            // refresh-and-drop the dub (which would flap German↔English). Re-arm and re-check later.
            if (android.os.SystemClock.elapsedRealtime() < dubSwapSuppressUntilMs) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Stall watchdog suppressed: web-dub merge re-buffering")
                scheduleStallWatchdog()
                return@Runnable
            }
            android.util.Log.w(
                "PlayerFragment",
                "Buffering stall watchdog fired after ${thresholdMs}ms (buffer stuck) — re-resolving"
            )
            requestStreamRefreshAndResume("buffering stall")
        }
        stallWatchdogRunnable = runnable
        stallWatchdogHandler.postDelayed(runnable, thresholdMs)
    }

    /** Cancel the buffering-stall watchdog (non-buffering state, stream change, or destroy). */
    private fun cancelStallWatchdog() {
        stallWatchdogRunnable?.let { stallWatchdogHandler.removeCallbacks(it) }
        stallWatchdogRunnable = null
        stallWatchdogStreamId = null
    }

    private fun findHttpResponseCode(throwable: Throwable?): Int? {
        var current = throwable
        while (current != null) {
            val invalid = current as? HttpDataSource.InvalidResponseCodeException
            if (invalid != null) return invalid.responseCode
            current = current.cause
        }
        return null
    }

    /**
     * Extract InvalidResponseCodeException from cause chain for telemetry.
     */
    private fun findInvalidResponseCodeException(throwable: Throwable?): HttpDataSource.InvalidResponseCodeException? {
        var current = throwable
        while (current != null) {
            if (current is HttpDataSource.InvalidResponseCodeException) return current
            current = current.cause
        }
        return null
    }

    /**
     * Handle HTTP 403 and other HTTP errors with enhanced telemetry and recovery.
     *
     * For 403 errors specifically:
     * - Records detailed telemetry (URL, headers, response)
     * - Classifies failure type (expired, geo-restricted, rate-limited)
     * - Applies targeted recovery:
     *   - URL_EXPIRED: Force refresh with exponential backoff
     *   - GEO_RESTRICTED: Show user-facing error, no recovery possible
     *   - RATE_LIMITED: Back off and retry after delay
     *   - UNKNOWN_403: Attempt forced refresh as last resort
     */
    private fun handle403OrHttpError(
        player: ExoPlayer,
        error: PlaybackException,
        httpResponseCode: Int?,
        lifecycleOwner: androidx.lifecycle.LifecycleOwner,
        currentStreamRefreshCount: Int,
        maxStreamRefreshes: Int,
        onStreamRefresh: () -> Unit
    ) {
        val currentItem = viewModel.state.value.currentItem
        val videoId = currentItem?.streamId

        // Extract full exception details for telemetry
        val invalidResponseException = findInvalidResponseCodeException(error.cause)

        if (httpResponseCode == 403 && invalidResponseException != null) {
            // Record telemetry for 403 errors
            val requestHeaders = mutableMapOf<String, String>()

            val responseHeaders = invalidResponseException.headerFields
            val responseBody = invalidResponseException.responseBody.decodeToString()

            val failureType = streamTelemetry.recordFailure(
                videoId = videoId,
                streamType = determineCurrentStreamType(),
                requestUrl = invalidResponseException.dataSpec.uri.toString(),
                requestHeaders = requestHeaders,
                responseCode = 403,
                responseHeaders = responseHeaders,
                responseBody = responseBody,
                playbackPositionMs = player.currentPosition
            )

            // Telemetry: count this 403 in the active session
            streamTelemetry.record403()

            if (forbidden403StreamId != videoId) {
                forbidden403StreamId = videoId
                forbidden403Count = 0
            }
            // Asked of the source that 403'd, before requestStreamRefreshAndResume claims the gate.
            val inSeekWindow = seekTransientErrorGate.isInSeekTransientWindow(preparedAdaptiveType)
            if (counts403(failureType, inSeekWindow)) {
                val now = android.os.SystemClock.elapsedRealtime()
                forbidden403Count = next403Count(forbidden403Count, forbidden403AtMs, now)
                forbidden403AtMs = now
            }
            // An uncounted 403 reads as a first one: it refreshes while the episode budget lasts.
            val forbidden403s = maxOf(forbidden403Count, 1)

            android.util.Log.w(
                "PlayerFragment",
                "HTTP 403 detected: type=$failureType, videoId=$videoId, " +
                    "streamRefreshCount=$currentStreamRefreshCount, 403sThisStream=$forbidden403Count, " +
                    "inSeekWindow=$inSeekWindow"
            )

            // Phase 0 metrics: track 403 error with classification
            videoId?.let { id ->
                val classification = when (failureType) {
                    StreamRequestTelemetry.FailureType.URL_EXPIRED -> PlaybackMetricsCollector.ERROR_403_EXPIRED
                    StreamRequestTelemetry.FailureType.GEO_RESTRICTED -> PlaybackMetricsCollector.ERROR_403_GEO
                    StreamRequestTelemetry.FailureType.RATE_LIMITED -> PlaybackMetricsCollector.ERROR_403_RATE_LIMIT
                    else -> PlaybackMetricsCollector.ERROR_403_UNKNOWN
                }
                viewModel.metrics.on403Error(id, classification)
            }

            // Phase 1B: Reactive HLS poison - if 403 happened early and we're using HLS, poison it
            if (preparedAdaptiveType == MediaSourceResult.AdaptiveType.HLS && videoId != null) {
                val isEarly = hlsPoisonRegistry.isEarly403(streamPlaybackStartTimeMs)
                if (isEarly) {
                    hlsPoisonRegistry.poisonHls(
                        videoId = videoId,
                        reason = "Early 403: $failureType"
                    )
                    android.util.Log.w("PlayerFragment", "HLS poisoned for $videoId (early 403)")
                }
            }

            // The source that 403'd, read before any arm resets prepared state or a backoff delay
            // lets it change.
            val playingMuxed = !preparedIsAdaptive
            val hasMuxed = currentHasMuxedFallback()
            val currentVideoId = { viewModel.state.value.currentItem?.streamId }
            fun recover403(reason: String, count403s: Int = forbidden403s) =
                when (next403Step(count403s, currentStreamRefreshCount, maxStreamRefreshes, playingMuxed, hasMuxed)) {
                    Forbidden403Step.REFRESH -> {
                        onStreamRefresh()
                        requestStreamRefreshAndResume(reason)
                    }
                    Forbidden403Step.PLAY_MUXED -> playMuxedFromCurrentStreams("repeat 403: $reason")
                    Forbidden403Step.EXHAUSTED -> surfaceStreamUnavailable()
                }

            // Handle based on failure classification
            when (failureType) {
                StreamRequestTelemetry.FailureType.GEO_RESTRICTED -> {
                    // Geo-restriction - no recovery possible, show error
                    android.util.Log.e("PlayerFragment", "Video geo-restricted: $videoId")
                    player.stop()
                    cancelTtlWatcher()
                    // Clear prepared stream state to prevent stale cache hits in maybePrepareStream
                    preparedStreamKey = null
                    preparedStreamUrl = null
                    preparedIsAdaptive = false
                    preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
                    preparedQualityCapHeight = null
                    factorySelectedVideoTrack = null
                    context?.let { ctx ->
                        Toast.makeText(ctx, R.string.player_geo_restricted, Toast.LENGTH_LONG).show()
                    }
                    viewModel.setErrorState(R.string.player_geo_restricted)
                    return
                }

                StreamRequestTelemetry.FailureType.RATE_LIMITED -> {
                    // Rate limited - back off and retry
                    val retryAfterHeader = responseHeaders["retry-after"]?.firstOrNull()
                    val safeRefreshCount = currentStreamRefreshCount.coerceAtLeast(0)
                    val backoffMs = retryAfterHeader?.toLongOrNull()?.times(1000)
                        ?: (2000L * (1 shl safeRefreshCount.coerceAtMost(4))) // Exponential: 2s, 4s, 8s, 16s, 32s

                    android.util.Log.w("PlayerFragment", "Rate limited, backing off ${backoffMs}ms")
                    context?.let { ctx ->
                        Toast.makeText(ctx, R.string.player_rate_limited, Toast.LENGTH_SHORT).show()
                    }

                    lifecycleOwner.lifecycleScope.launch {
                        afterBackoff(backoffMs, videoId, currentVideoId) {
                            if (currentStreamRefreshCount < maxStreamRefreshes) {
                                onStreamRefresh()
                                requestStreamRefreshAndResume("rate limited, retrying after ${backoffMs}ms")
                            } else {
                                surfaceStreamUnavailable()
                            }
                        }
                    }
                    return
                }

                StreamRequestTelemetry.FailureType.URL_EXPIRED -> {
                    // URL expired - force refresh immediately
                    android.util.Log.w("PlayerFragment", "Stream URL expired, forcing refresh")
                    context?.let { ctx ->
                        Toast.makeText(ctx, R.string.player_stream_expired, Toast.LENGTH_SHORT).show()
                    }

                    // A refresh is the cure for a real expiry, so never read it as a repeat.
                    recover403("URL expired (403)", count403s = 1)
                    return
                }

                StreamRequestTelemetry.FailureType.UNKNOWN_403,
                StreamRequestTelemetry.FailureType.HTTP_ERROR,
                StreamRequestTelemetry.FailureType.NETWORK_ERROR -> {
                    // Unknown 403 or other HTTP error - attempt refresh with linear backoff
                    val safeCount = currentStreamRefreshCount.coerceAtLeast(0)
                    val backoffMs = 1500L * (safeCount + 1)

                    android.util.Log.w("PlayerFragment", "Unknown 403/HTTP error, attempting refresh after ${backoffMs}ms")

                    lifecycleOwner.lifecycleScope.launch {
                        afterBackoff(backoffMs, videoId, currentVideoId) {
                            recover403("HTTP $httpResponseCode (${failureType.name})")
                        }
                    }
                    return
                }
            }
        }

        // Non-403 HTTP error or missing exception details - use standard handling
        if (currentStreamRefreshCount < maxStreamRefreshes) {
            onStreamRefresh()
            requestStreamRefreshAndResume(
                "HTTP error (${error.errorCodeName}, http=${httpResponseCode ?: "n/a"})"
            )
        } else {
            surfaceStreamUnavailable()
        }
    }

    /**
     * Determine the current stream type for telemetry.
     */
    private fun determineCurrentStreamType(): String {
        return when {
            preparedAdaptiveType == MediaSourceResult.AdaptiveType.HLS -> "HLS"
            preparedAdaptiveType == MediaSourceResult.AdaptiveType.DASH -> "DASH"
            preparedAdaptiveType == MediaSourceResult.AdaptiveType.SYNTHETIC_DASH -> "SYNTHETIC_DASH"
            preparedIsAdaptive -> "ADAPTIVE"
            viewModel.state.value.audioOnly -> "AUDIO_ONLY"
            else -> "PROGRESSIVE"
        }
    }

    /**
     * Extract the Format from a PlaybackException's cause chain.
     * This is more authoritative than currentTracks during decoder-init failures
     * when tracks may not yet be populated.
     *
     * Searches for ExoPlaybackException which contains the rendererFormat that failed to decode.
     */
    private fun extractFormatFromException(error: PlaybackException): androidx.media3.common.Format? {
        var current: Throwable? = error
        while (current != null) {
            // ExoPlaybackException contains rendererFormat for renderer (decoder) errors
            val exoException = current as? androidx.media3.exoplayer.ExoPlaybackException
            if (exoException != null && exoException.rendererFormat != null) {
                return exoException.rendererFormat
            }
            current = current.cause
        }
        return null
    }

    /**
     * Handle unrecoverable decoder error by stopping playback and transitioning to error state.
     * Used when no compatible quality is available for the device to decode.
     *
     * @param player The ExoPlayer instance to stop
     * @param logMessage Message to log for debugging
     */
    private fun handleUnrecoverableDecoderError(player: ExoPlayer, logMessage: String) {
        android.util.Log.w("PlayerFragment", logMessage)
        player.stop()
        context?.let { ctx ->
            Toast.makeText(ctx, R.string.player_decoder_no_compatible_quality, Toast.LENGTH_LONG).show()
        }
        viewModel.setErrorState(R.string.player_decoder_no_compatible_quality)
    }

    /**
     * Handle decoder errors (4K/VP9/AV1 not supported) by stepping down to a lower quality.
     *
     * When a video fails to decode (e.g., device doesn't support VP9 4K or AV1),
     * automatically tries the next lower quality that's more likely to be decodable
     * (e.g., 1080p H.264 instead of 4K VP9).
     *
     * @param player The ExoPlayer instance
     * @param error The PlaybackException that triggered this handler - used to extract
     *              the failing Format when currentTracks is empty/lagging
     */
    private fun handleDecoderError(player: ExoPlayer, error: PlaybackException) {
        val streamState = viewModel.state.value.streamState
        if (streamState !is StreamState.Ready) {
            android.util.Log.w("PlayerFragment", "handleDecoderError: no stream ready")
            context?.let { ctx ->
                Toast.makeText(ctx, R.string.player_stream_error, Toast.LENGTH_SHORT).show()
            }
            return
        }

        val currentSelection = streamState.selection
        val currentVideo = factorySelectedVideoTrack ?: currentSelection.video
        val availableTracks = currentSelection.resolved.videoTracks

        if (currentVideo == null || availableTracks.isEmpty()) {
            handleUnrecoverableDecoderError(player, "handleDecoderError: no video track to step down from - stopping playback")
            return
        }

        // Find an alternative track to try, preferring H.264/AVC (most compatible codec)
        // Strategy: First try same-resolution with more compatible codec, then fall back to lower resolution
        //
        // NOTE: For adaptive DASH playback, codec swaps may be limited since
        // the track selector applies constraints via DefaultTrackSelector height cap
        // rather than direct track selection. A same-height "swap" may be a no-op if the manifest
        // doesn't offer the desired codec at that resolution. This recovery is most effective for
        // progressive (URL-selected) playback.
        //
        // Height resolution priority (updated for adaptive correctness):
        // 1. Format from PlaybackException.cause - actual failing format (most authoritative)
        // 2. player.currentTracks selected video Format - current playback format
        // 3. selection.video.height - our track metadata (may be default selection, not ABR variant)
        // 4. player.videoSize.height - last resort (can be stale from previous item)
        //
        // IMPORTANT: For adaptive HLS/DASH, currentVideo.height may be the default selection (e.g., 720p)
        // while ABR is actually playing a higher variant (e.g., 2160p). The errorFormat from the exception
        // is the most authoritative source for what actually failed to decode, so prefer it first.

        // Extract Format from PlaybackException.cause chain - most authoritative for decoder errors
        // This is the actual Format that failed to decode, not our default selection
        val errorFormat = extractFormatFromException(error)

        // Verify errorFormat is a video format before doing video-quality step-down
        // Decoder errors can also be audio-renderer errors; don't "fix" audio errors with video step-down
        if (errorFormat != null) {
            val sampleMime = errorFormat.sampleMimeType?.lowercase(java.util.Locale.ROOT) ?: ""
            if (!sampleMime.startsWith("video/")) {
                android.util.Log.w("PlayerFragment", "handleDecoderError: errorFormat is not video (mime=$sampleMime), skipping video step-down")
                context?.let { ctx ->
                    // Use dedicated audio error message if it's an audio format, otherwise generic error
                    val messageRes = if (sampleMime.startsWith("audio/")) {
                        R.string.player_decoder_audio_error
                    } else {
                        R.string.player_stream_error
                    }
                    Toast.makeText(ctx, messageRes, Toast.LENGTH_SHORT).show()
                }
                return
            }
        }

        // Get selected format from currentTracks (optimized: early-exit loop, no intermediate lists)
        val selectedVideoFormat: androidx.media3.common.Format? = run {
            for (group in player.currentTracks.groups) {
                if (group.type != androidx.media3.common.C.TRACK_TYPE_VIDEO) continue
                for (i in 0 until group.length) {
                    if (group.isTrackSelected(i)) {
                        return@run group.getTrackFormat(i)
                    }
                }
            }
            null
        }

        // Priority: errorFormat (actual failing format) > selectedVideoFormat (current playback) >
        // currentVideo (our selection metadata) > videoSize (fallback, may be stale)
        val currentHeight = errorFormat?.height?.takeIf { it > 0 }
            ?: selectedVideoFormat?.height?.takeIf { it > 0 }
            ?: currentVideo.height?.takeIf { it > 0 }
            ?: player.videoSize.height.takeIf { it > 0 }
        if (currentHeight == null || currentHeight <= 0) {
            handleUnrecoverableDecoderError(player, "handleDecoderError: no valid height from exception, currentTracks, selection, or videoSize - stopping playback")
            return
        }

        // Extract failing codec from errorFormat for adaptive correctness
        // For adaptive HLS/DASH, currentVideo.codec may be from the default selection, not the actual failing variant
        // Prefer codecs, but fall back to sampleMimeType which can be informative (e.g., video/avc, x-vnd.on2.vp9)
        val failingCodec: String? = errorFormat?.codecs?.takeIf { it.isNotBlank() }
            ?: errorFormat?.sampleMimeType?.takeIf { it.isNotBlank() }
            ?: selectedVideoFormat?.codecs?.takeIf { it.isNotBlank() }
            ?: selectedVideoFormat?.sampleMimeType?.takeIf { it.isNotBlank() }
            ?: currentVideo.codec

        // Helper to check if string contains actual codec hints (not just container type)
        // Accepts already-lowercased input for internal use to avoid double normalization
        fun hasCodecHintsLower(lower: String): Boolean {
            return lower.contains("avc") || lower.contains("h264") ||
                lower.contains("hvc") || lower.contains("hev") || lower.contains("hevc") || lower.contains("h265") ||
                lower.contains("vp9") || lower.contains("vp09") ||
                lower.contains("av1") || lower.contains("av01")
        }

        // Public version - case-insensitive to avoid footgun if caller forgets to lowercase
        fun hasCodecHints(str: String): Boolean = hasCodecHintsLower(str.lowercase(java.util.Locale.ROOT))

        // Helper to get codec compatibility score from raw codec string (lower = more compatible)
        // Common codec identifiers:
        // - H.264/AVC: "avc1", "avc", "h264"
        // - HEVC/H.265: "hvc1", "hev1", "hevc", "h265"
        // - VP9: "vp9", "vp09"
        // - AV1: "av1", "av01"
        fun getCodecScoreFromString(codecStr: String?): Int {
            val codec = codecStr?.lowercase(java.util.Locale.ROOT) ?: ""
            return when {
                // Check audio/* first - audio mime types should never reach here, but be safe
                // (prevents hypothetical "audio/vp9" from being mis-scored as VP9 video)
                codec.startsWith("audio/") -> 2
                codec.contains("avc") || codec.contains("h264") -> 0  // Most compatible
                codec.contains("hvc") || codec.contains("hev") || codec.contains("hevc") || codec.contains("h265") -> 1
                codec.contains("vp9") || codec.contains("vp09") -> 2
                codec.contains("av1") || codec.contains("av01") -> 3  // Least compatible (newest)
                codec.isBlank() -> 2 // Unknown codec - treat conservatively (VP9-level, try to swap away)
                // Container-only mime types (video/* without codec hints) lack codec info - treat as unknown
                // Use hasCodecHintsLower since codec is already lowercased above
                codec.startsWith("video/") && !hasCodecHintsLower(codec) -> 2
                else -> 1 // Non-blank codec string with actual codec info, treat as mid-level compatibility
            }
        }

        // Helper to extract codec string from VideoTrack with mimeType fallback
        fun extractCodecString(track: VideoTrack): String {
            // Prefer track.codec (always populated) over syntheticDashMetadata.codec (only for video-only progressive)
            val codecStr = track.codec ?: track.syntheticDashMetadata?.codec ?: ""
            if (codecStr.isNotBlank()) return codecStr

            // Only fall back to mimeType if it contains actual codec hints (not just container type)
            // hasCodecHints() lowercases internally, so we pass the original mimeType
            val mime = track.mimeType ?: ""
            return if (hasCodecHints(mime)) mime else ""
        }

        fun getCodecScore(track: VideoTrack): Int = getCodecScoreFromString(extractCodecString(track))

        // Log unknown codecs once before sorting to avoid spam during sorting loops
        // Only log in debug builds for development monitoring
        if (BuildConfig.DEBUG) {
            availableTracks.filter { it.codec.isNullOrBlank() && extractCodecString(it).isBlank() }
                .distinctBy { it.url } // Deduplicate by URL to log each track once
                .forEach { track ->
                    android.util.Log.d("PlayerFragment", "Unknown codec for track: height=${track.height}, mime=${track.mimeType}, label=${track.qualityLabel}")
                }
        }

        // Compute currentCodecScore from the actual failing codec (errorFormat/selectedVideoFormat)
        // not currentVideo which may be the default selection for adaptive streams
        val currentCodecScore = getCodecScoreFromString(failingCodec)

        // First: Try same resolution with a MORE COMPATIBLE codec (lower score = more compatible)
        // Prefer muxed streams and higher bitrate for quality
        val sameResolutionAlternative = availableTracks
            .filter { track ->
                val trackHeight = track.height ?: 0
                val trackCodecScore = getCodecScore(track)
                // Same resolution, but different and more compatible codec
                trackHeight == currentHeight &&
                    trackHeight > 0 &&
                    trackCodecScore < currentCodecScore
            }
            .sortedWith(
                compareBy<VideoTrack> { getCodecScore(it) }  // Most compatible codec first
                    .thenBy { it.isVideoOnly }  // Prefer muxed (false < true)
                    .thenByDescending { it.bitrate ?: 0 }  // Higher bitrate preferred
            )
            .firstOrNull()

        // Second: Fall back to lower resolution if no same-resolution alternative
        val lowerResolutionTrack = availableTracks
            .filter { track ->
                val trackHeight = track.height ?: 0
                // Must be lower resolution than current
                trackHeight < currentHeight && trackHeight > 0
            }
            .sortedWith(
                compareByDescending<VideoTrack> { it.height ?: 0 } // Prefer highest resolution under current
                    .thenBy { getCodecScore(it) } // Prefer more compatible codec
                    .thenBy { it.isVideoOnly } // Prefer muxed streams
                    .thenByDescending { it.bitrate ?: 0 } // Higher bitrate preferred
            )
            .firstOrNull()

        // Prefer same-resolution codec swap, fall back to lower resolution
        val lowerQualityTrack = sameResolutionAlternative ?: lowerResolutionTrack

        if (lowerQualityTrack == null) {
            handleUnrecoverableDecoderError(player, "handleDecoderError: no lower quality available - stopping playback")
            return
        }

        val isCodecSwap = sameResolutionAlternative != null
        val actionDesc = if (isCodecSwap) "codec swap" else "resolution step-down"
        // Log the actual failing format details for adaptive streams, not just currentVideo.qualityLabel
        // which may be the default selection rather than the failing variant
        val fromDesc = if (errorFormat != null) {
            val heightStr = errorFormat.height.takeIf { it > 0 }?.let { "${it}p" } ?: "?p"
            val codecStr = errorFormat.codecs?.takeIf { it.isNotBlank() }
                ?: errorFormat.sampleMimeType?.takeIf { it.isNotBlank() }
                ?: "unknown"
            "$heightStr/$codecStr"
        } else {
            currentVideo.qualityLabel ?: "${currentHeight}p"
        }
        android.util.Log.i(
            "PlayerFragment",
            "handleDecoderError: $actionDesc from $fromDesc to ${lowerQualityTrack.qualityLabel}"
        )

        // Show toast to inform user
        context?.let { ctx ->
            Toast.makeText(
                ctx,
                getString(R.string.player_decoder_stepping_down, lowerQualityTrack.qualityLabel ?: "lower quality"),
                Toast.LENGTH_SHORT
            ).show()
        }

        // Apply the decoder error step-down via ViewModel
        // This clamps the user's quality cap to prevent track selector from re-selecting
        // the undecodable quality (unlike network step-down which preserves the cap)
        viewModel.applyDecoderErrorStepDown(lowerQualityTrack)
    }

    private fun maybePrepareStream(state: PlayerState) {
        val streamState = state.streamState
        if (streamState !is StreamState.Ready) {
            // ContentUnavailable can land mid-playback (a live removed by the admin): stop it as an error does.
            if (streamState is StreamState.Error || streamState == StreamState.ContentUnavailable) {
                player?.stop()
                // Owner ruling: an admin removal stops the cast receiver too, only while it plays this app's load of
                // that video (Cubic R4-2: a blocked video opened on the phone never stops another one on the TV).
                if (streamState == StreamState.ContentUnavailable) state.currentItem?.streamId?.let(castWatch::stop)
                cancelTtlWatcher()
                preparedStreamKey = null
                preparedStreamUrl = null
                preparedIsAdaptive = false
                preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
                preparedQualityCapHeight = null
                factorySelectedVideoTrack = null
            }
            return
        }

        // Ensure player is initialized - if not, set it up first
        // Note: setupPlayer creates a new player each time, so no duplicate listener issue.
        // This is a defensive fallback - normal flow sets up player in onViewCreated.
        val currentPlayer = player ?: run {
            android.util.Log.w("PlayerFragment", "Player is null during stream preparation - initializing")
            val b = binding ?: return
            setupPlayer(b)
            player ?: run {
                android.util.Log.e("PlayerFragment", "Failed to initialize player")
                return
            }
        }

        if (state.playingDownload) {
            prepareDownload(currentPlayer, streamState, state)
            return
        }

        // Re-evaluate the network ceiling per stream so a WiFi↔cellular change between
        // videos is honored. Cheap, and a no-op when the network is unchanged.
        applyNetworkCeilingFromCurrentNetwork()

        val key = streamState.streamId to state.audioOnly
        val selection = streamState.selection
        val resolved = selection.resolved

        // Compute expected source identity based on what we EXPECT to be prepared:
        // - audio-only: audio URL (always progressive)
        // - adaptive (if available): manifest URL
        // - progressive: selected video URL
        // Note: This is used for cache-hit detection. The actual prepared URL is set AFTER
        // the media source is built, based on whether adaptive succeeded.
        val expectedSourceUrl = when {
            state.audioOnly -> selection.audio.url
            // If we're already prepared as adaptive, use manifest URL for comparison
            // If not yet prepared, assume adaptive will be used if manifests exist
            preparedIsAdaptive || (resolved.hlsUrl != null || resolved.dashUrl != null) ->
                resolved.hlsUrl ?: resolved.dashUrl
            else -> selection.video?.url
        }

        // Check if we need to rebuild: same stream but different quality or audio mode
        val isSameStream = preparedStreamKey?.first == key.first
        val isQualityChange = isSameStream && preparedStreamUrl != expectedSourceUrl
        val isAudioModeChange = isSameStream && preparedStreamKey?.second != key.second
        val isQualitySwitch = isQualityChange || isAudioModeChange

        // Check if adaptive failed for this stream previously (sticky fallback)
        val forceProgressive = adaptiveFailedForCurrentStream == streamState.streamId ||
            muxedPinnedStreamId == streamState.streamId

        // Check if the currently prepared source matches what we would create
        when (val cacheHit = checkCacheHit(key, state, selection, resolved, forceProgressive)) {
            is CacheHitResult.Hit -> {
                // Apply quality constraint if needed (for adaptive streams).
                // Use LOCK for MANUAL selection, CAP for AUTO/AUTO_RECOVERY.
                cacheHit.qualityCapToApply?.let { cap ->
                    applyQualityConstraintByOrigin(cap, selection.selectionOrigin)
                    preparedQualityCapHeight = cap
                } ?: run {
                    // Check if we need to clear constraints (cap removed)
                    if (preparedIsAdaptive && selection.userQualityCapHeight == null && preparedQualityCapHeight != null) {
                        clearTrackSelectorConstraints()
                        preparedQualityCapHeight = null
                    }
                }
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Stream already prepared with same source, skipping")
                return
            }
            is CacheHitResult.Miss -> {
                // Continue to prepare new MediaSource
            }
        }

        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Preparing stream: id=${key.first}, audioOnly=${key.second}, expectedUrl=${sourceIdentityForLog(expectedSourceUrl)}, isQualitySwitch=$isQualitySwitch")

        // Reset state when switching to a different stream (not quality switch)
        if (!isSameStream) {
            // Telemetry: end the previous session (if any) and start a fresh one
            streamTelemetry.endSession()
            streamTelemetry.startSession(streamState.streamId)

            // Phase 1B: Reset playback start time for HLS early 403 detection
            streamPlaybackStartTimeMs = 0L

            // Reset sticky fallback flag for adaptive streams
            if (adaptiveFailedForCurrentStream != null) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Clearing adaptive fallback flag (new stream)")
                adaptiveFailedForCurrentStream = null
            }
            // A refresh nulls preparedStreamKey too, so the 403 state is cleared only when the
            // prepared stream really changes (A, B, then A again starts fresh).
            if (muxedPinnedStreamId != streamState.streamId) muxedPinnedStreamId = null
            if (forbidden403StreamId != streamState.streamId) {
                forbidden403StreamId = streamState.streamId
                forbidden403Count = 0
            }
            // Reset resize mode for new stream — AspectPolicy recomputes in onVideoSizeChanged().
            userToggledResizeMode = false
            if (fullscreenResizeMode != AspectRatioFrameLayout.RESIZE_MODE_FIT) {
                fullscreenResizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                if (isFullscreen) {
                    binding?.playerView?.resizeMode = fullscreenResizeMode
                }
            }
            // Drop the cached video dimensions/orientation. onVideoSizeChanged for
            // the next stream will repopulate. Without this, a quick fullscreen tap
            // between stream prepare and the first onVideoSizeChanged callback would
            // read the previous video's orientation — e.g. a portrait short followed
            // by a landscape video would briefly route the next tap to portrait.
            lastVideoWidth = 0
            lastVideoHeight = 0
            lastPixelRatio = 1f
            lastVideoIsPortrait = false
        }

        val hasPendingResume = pendingResumeStreamId == streamState.streamId && pendingResumePositionMs != null
        if (pendingResumeStreamId != null && pendingResumeStreamId != streamState.streamId) {
            pendingResumeStreamId = null
            pendingResumePositionMs = null
            pendingResumePlayWhenReady = null
        }

        // Save position for seamless quality switching and stream refresh recovery.
        val savedPosition = when {
            hasPendingResume -> pendingResumePositionMs ?: 0L
            isQualitySwitch -> currentPlayer.currentPosition
            else -> 0L
        }

        val wasPlaying = currentPlayer.playWhenReady
        // For quality switches / refresh recovery: preserve user's play/pause state.
        // For new videos: auto-play (standard video player UX - user selected a video to watch).
        val shouldPlay = when {
            hasPendingResume -> pendingResumePlayWhenReady ?: wasPlaying
            isQualitySwitch -> wasPlaying
            else -> true
        }

        // Create multi-quality MediaSource from resolved streams
        // Apply user quality cap via track selector for adaptive streams, or select specific track for progressive
        //
        // Audio handed to the factory:
        //  - Adaptive: ALL languages. MultiRepresentationMpdGenerator emits one AdaptationSet per
        //    (language, role, container) with a lang= attribute, so a multi-language manifest lets
        //    the track selector switch dubs in place (setPreferredAudioLanguage) instead of
        //    rebuilding the source. Narrowing to one track here is what used to force the rebuild.
        //  - Progressive: still pinned to the selected track. That path plays a single audio URL
        //    chosen by bitrate, so leaving every language in could serve the wrong one.
        // Skipped when audio isn't in the list (defensive — stale state after a re-resolve).
        val resolvedForFactory = if (forceProgressive && selection.resolved.audioTracks.contains(selection.audio)) {
            selection.resolved.copy(audioTracks = listOf(selection.audio))
        } else {
            selection.resolved
        }
        // TODO(perf-pipeline): quality switch + MPD older than ~50% TTL can build
        // a new representation from URLs that were embedded into the cached MPD at
        // bind time. With MPD TTL = 15 min and CDN signed-URL lifetime ~6 h, this is
        // a non-issue in most regions. In regions where YouTube shortens signed-URL
        // TTL (occasional CDN events), a quality switch ~12 min in can 403 on the
        // first chunk fetch with the new representation. Reactive
        // `handle403OrHttpError` recovers automatically (one stall, then fresh URLs).
        // The clean fix is a re-resolve via forceRefreshCurrentStreamInternal before
        // the factory call when `mpdRegistry.getEntry(streamId).registeredAtMs` is
        // older than `MPD_TTL_MS / 2` — but it requires threading the resume position
        // through the resolve, so deferred until we observe the regional 403s in
        // telemetry.
        val mediaSourceResult = try {
            val result = buildMediaSourceResultViaDash(resolvedForFactory, state.audioOnly, forceProgressive)
            preparedIsAdaptive = result.isAdaptive
            preparedAdaptiveType = result.adaptiveType

            // Phase 0 metrics: track media source creation and rebuilds
            viewModel.metrics.onMediaSourceCreated(streamState.streamId, result.adaptiveType, state.audioOnly)
            if (isQualitySwitch) {
                viewModel.metrics.onMediaSourceRebuilt(streamState.streamId, "quality_switch")
            }

            if (BuildConfig.DEBUG) android.util.Log.d(
                "PlayerFragment",
                "Created media source: isAdaptive=$preparedIsAdaptive, type=${result.adaptiveType}, qualityCap=${selection.userQualityCapHeight}p, actualSource=${sourceIdentityForLog(result.actualSourceUrl)}"
            )

            // Apply quality constraint to track selector for adaptive streams.
            // Use LOCK mode for MANUAL selection (user wants exact quality),
            // CAP mode for AUTO/AUTO_RECOVERY (ABR can go lower if needed).
            if (preparedIsAdaptive && selection.hasUserQualityCap) {
                applyQualityConstraintByOrigin(selection.userQualityCapHeight!!, selection.selectionOrigin)
                preparedQualityCapHeight = selection.userQualityCapHeight
                factorySelectedVideoTrack = null // ABR handles quality selection
            } else if (result.adaptiveType == MediaSourceResult.AdaptiveType.SYNTHETIC_DASH) {
                // SYNTHETIC_DASH: Track the quality cap and selected track.
                // checkCacheHit() uses height+bitrate comparison via factorySelectedVideoTrack.
                // No track selector constraints needed (single-track synthetic manifest).
                clearTrackSelectorConstraints()
                preparedQualityCapHeight = selection.userQualityCapHeight
                factorySelectedVideoTrack = result.selectedVideoTrack // Factory's actual choice
            } else {
                // Progressive or no cap - clear any lingering constraints.
                // For progressive, constraints don't affect playback (direct URL), but clearing
                // ensures clean state for future adaptive videos.
                clearTrackSelectorConstraints()
                preparedQualityCapHeight = null
                factorySelectedVideoTrack = result.selectedVideoTrack // Factory's actual choice

                // Clean adaptive/MPD failure: the build returned progressive even though we
                // attempted adaptive (not forced, not audio-only). Make the fallback sticky so we
                // (a) stop re-running MPD generation on every state tick, and (b) let checkCacheHit
                // compare against the actually-served muxed track instead of the unreachable
                // requested high-res track — without this, a MANUAL high-res pick that can't be
                // honored (e.g. a video whose MPD generation fails and is served progressively)
                // re-prepares forever, thrashing the audio/codec pipeline.
                if (!result.isAdaptive && !forceProgressive && !state.audioOnly) {
                    adaptiveFailedForCurrentStream = streamState.streamId
                    if (BuildConfig.DEBUG) android.util.Log.d(
                        "PlayerFragment",
                        "MPD/adaptive unavailable for ${streamState.streamId} (served=${sourceIdentityForLog(result.actualSourceUrl)}); sticky progressive to prevent re-prepare loop"
                    )
                }
            }

            result
        } catch (e: Exception) {
            android.util.Log.w("PlayerFragment", "MediaSource creation failed, using fallback: ${e.message}")
            // Mark adaptive as failed for this stream to prevent rebuild loops. The lean primary
            // adaptive path is synthetic LocalDash (hlsUrl/dashUrl both null), so gate on the
            // attempt itself: any non-forced, non-audio build that threw was an adaptive attempt.
            if (!forceProgressive && !state.audioOnly) {
                adaptiveFailedForCurrentStream = streamState.streamId
                android.util.Log.w("PlayerFragment", "Adaptive failed for ${streamState.streamId} - will use progressive for this stream")
            }
            // Progressive fallback - ensure preparedIsAdaptive is correctly set
            preparedIsAdaptive = false
            preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
            preparedQualityCapHeight = null
            factorySelectedVideoTrack = null
            clearTrackSelectorConstraints() // Clear any lingering constraints from previous adaptive video

            // Prefer the canonical progressive builder: forceProgressive skips the adaptive MPD
            // that just failed, and it MERGES video-only + audio. The raw single-track path below
            // would drop audio -> silent video for video-only sources, which is the common case.
            // Distinguish "builder threw" (Media3 runtime error — a raw source may still work) from
            // "builder returned null" (decide() found NO playable source at all): the latter must
            // NOT be papered over with a doomed single track.
            var fallbackBuilderThrew = false
            val progressiveBuilt = if (!state.audioOnly) {
                try {
                    // resolvedForFactory pins the user's chosen audio language (selection.audio);
                    // the raw resolved would let decide() re-pick audio by max bitrate, reverting a
                    // user-selected dub on this fallback path.
                    dashSourceBuilder.build(resolvedForFactory, forceProgressive = true)
                } catch (fallbackError: Exception) {
                    fallbackBuilderThrew = true
                    android.util.Log.w("PlayerFragment", "Progressive fallback build failed: ${fallbackError.message}")
                    null
                }
            } else null

            when {
                progressiveBuilt != null -> {
                    // build(forceProgressive=true) returns Progressive for VOD, but for LIVE decide()
                    // ignores forceProgressive and returns ServerDash/Hls — so map by decision type
                    // rather than assuming Progressive (else a live source is mislabeled with a null
                    // URL). Reconcile the prepared-* fields with what was actually built; the catch
                    // preamble had assumed progressive.
                    val mapped = when (val d = progressiveBuilt.decision) {
                        is SourceDecision.ServerDash -> MediaSourceResult(progressiveBuilt.source, true, d.url, MediaSourceResult.AdaptiveType.DASH)
                        is SourceDecision.Hls -> MediaSourceResult(progressiveBuilt.source, true, d.url, MediaSourceResult.AdaptiveType.HLS)
                        is SourceDecision.LocalDash -> MediaSourceResult(progressiveBuilt.source, true, d.dataUri, MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE)
                        is SourceDecision.Progressive -> {
                            val progTrack = streamState.selection.resolved.videoTracks.firstOrNull { it.url == d.videoUrl }
                            MediaSourceResult(progressiveBuilt.source, false, d.videoUrl, MediaSourceResult.AdaptiveType.NONE, progTrack)
                        }
                        is SourceDecision.None -> MediaSourceResult(progressiveBuilt.source, false, null, MediaSourceResult.AdaptiveType.NONE)
                    }
                    preparedIsAdaptive = mapped.isAdaptive
                    preparedAdaptiveType = mapped.adaptiveType
                    factorySelectedVideoTrack = mapped.selectedVideoTrack
                    mapped
                }

                !state.audioOnly && !fallbackBuilderThrew -> {
                    // build() returned null without throwing => decide() found NO playable source
                    // (e.g. NO_VIDEO_TRACK). A raw video-only last resort would just fail silently,
                    // so failPrepare() surfaces the Error state (not a transient Toast) and stops
                    // the re-prepare/error-spam loop.
                    android.util.Log.e("PlayerFragment", "No sustainable source for ${streamState.streamId}")
                    failPrepare(R.string.player_stream_error)
                    return
                }

                else -> {
                    // Last resort: audio-only mode, or the builder threw a Media3 error (a raw
                    // ProgressiveMediaSource from the selected URL may still work).
                    val trackPair = selectTrack(streamState.selection, state.audioOnly)
                    if (trackPair == null) {
                        android.util.Log.e("PlayerFragment", "No video track available and audio-only not requested")
                        failPrepare(R.string.player_stream_error)
                        return
                    }
                    val (url, mimeType) = trackPair
                    val mediaItem = MediaItem.Builder()
                        .setUri(url)
                        .setMimeType(mimeType)
                        .build()
                    val source = ProgressiveMediaSource.Factory(
                        dataSourceFactoryProvider.forStreams(streamState.selection.resolved)
                    ).createMediaSource(mediaItem)
                    val lastResortTrack = streamState.selection.resolved.videoTracks.firstOrNull { it.url == url }
                    factorySelectedVideoTrack = lastResortTrack
                    MediaSourceResult(
                        source = source,
                        isAdaptive = false,
                        actualSourceUrl = url,
                        adaptiveType = MediaSourceResult.AdaptiveType.NONE,
                        selectedVideoTrack = lastResortTrack
                    )
                }
            }
        }

        try {
            currentPlayer.setMediaSource(mediaSourceResult.source)
            currentPlayer.prepare()

            // Phase 1B: Set playback start time NOW (at prepare), not when onIsPlayingChanged fires.
            // This ensures early 403 detection works for errors during initial buffering/fetch,
            // before the player reports isPlaying=true.
            streamPlaybackStartTimeMs = android.os.SystemClock.elapsedRealtime()

            // Restore position for quality switching / stream refresh recovery.
            if ((isQualitySwitch || hasPendingResume) && savedPosition > 0) {
                currentPlayer.seekTo(savedPosition)
            }

            // A/V sync: mute audio until the first video frame renders.
            // Audio codecs initialize faster than video, so without this the user
            // hears audio while the video surface is still black (especially with
            // DASH/synthetic DASH where audio and video are separate streams).
            // Skip for audio-only, quality switches (already visible), and resume.
            // Scoped to this stream's key so onRenderedFirstFrame from a stale stream is ignored.
            if (!state.audioOnly && !isQualitySwitch && !hasPendingResume) {
                mutedForStreamKey = key
                currentPlayer.volume = 0f
                // Safety timeout: unmute after 3s if first frame never renders
                // (e.g. audio-only content misdetected as video)
                firstFrameTimeoutRunnable?.let { firstFrameHandler.removeCallbacks(it) }
                val timeoutRunnable = Runnable {
                    if (mutedForStreamKey == key) {
                        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "First-frame safety timeout, unmuting audio")
                        mutedForStreamKey = null
                        player?.volume = 1f
                    }
                }
                firstFrameTimeoutRunnable = timeoutRunnable
                firstFrameHandler.postDelayed(timeoutRunnable, 3000)

                videoFrameRendered = false
                videoRenderWatchdogJob?.cancel()
                videoRenderWatchdogJob = viewLifecycleOwner.lifecycleScope.launch {
                    delay(5000)
                    if (!videoFrameRendered && player?.isPlaying == true && !viewModel.state.value.audioOnly) {
                        android.util.Log.w("PlayerFragment", "Video render watchdog: audio playing but no video frame after 5s")
                        viewModel.state.value.currentItem?.streamId?.let { streamId ->
                            viewModel.metrics.onVideoRenderStall(streamId)
                        }
                        requestStreamRefreshAndResume("video render stall")
                    }
                }
            }

            currentPlayer.playWhenReady = shouldPlay
            preparedStreamKey = key
            // Use the actual URL from the MediaSourceResult - this is the true source identity
            preparedStreamUrl = mediaSourceResult.actualSourceUrl

            // Arm the proactive MPD TTL watcher (SYNTH_ADAPTIVE / SYNTHETIC_DASH
            // only). Without this the synthetic-DASH URLs can go stale before the
            // proactive refresh window and the user sees a visible stall while reactive 403 recovery
            // path re-resolves. See armTtlWatcher KDoc.
            armTtlWatcher(streamState.streamId, mediaSourceResult.adaptiveType)

            if (BuildConfig.DEBUG) android.util.Log.d(
                "PlayerFragment",
                "Stream prepared successfully: ${streamState.streamId}, isAdaptive=$preparedIsAdaptive, type=${mediaSourceResult.adaptiveType}, mutedForStream=${mutedForStreamKey != null}, actualSource=${sourceIdentityForLog(preparedStreamUrl)}"
            )

            // New stream: capture live flag for the stall watchdog threshold and clear any
            // stale watchdog armed for the previous stream. Live streams buffer more, so the
            // watchdog tolerates a longer stall before re-resolving.
            currentStreamIsLive = resolved.isLive
            cancelStallWatchdog()

            // Sync MediaSession metadata now that player has a valid media source.
            // This must happen after setMediaSource/prepare to ensure currentMediaItem exists.
            // Force sync because setMediaSource may have reset MediaSession metadata.
            state.currentItem?.let { item ->
                syncMediaSessionMetadata(item, force = true)
            }

            if (hasPendingResume) {
                pendingResumeStreamId = null
                pendingResumePositionMs = null
                pendingResumePlayWhenReady = null
            }
        } catch (e: Exception) {
            android.util.Log.e("PlayerFragment", "Failed to prepare stream: ${e.message}", e)
            preparedStreamKey = null
            preparedStreamUrl = null
            preparedIsAdaptive = false
            preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
            preparedQualityCapHeight = null
            factorySelectedVideoTrack = null
        }
    }

    /**
     * Offline downloads (1.0.3): play the download's local file through this same player.
     * A plain progressive file source, none of the adaptive/MPD path. Audio-only mode turns
     * the video renderer off instead of swapping sources (there is one file). Re-resolves
     * (retry, refresh, recovery) come back through here at the saved position.
     */
    private fun prepareDownload(player: ExoPlayer, ready: StreamState.Ready, state: PlayerState) {
        player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_VIDEO, state.audioOnly)
            .build()
        val url = ready.selection.audio.url
        val key = ready.streamId to state.audioOnly
        if (preparedStreamKey?.first == ready.streamId && preparedStreamUrl == url) {
            preparedStreamKey = key
            return
        }
        val resume = pendingResumeStreamId == ready.streamId
        val position = if (resume) pendingResumePositionMs ?: 0L else 0L
        val playWhenReady = if (resume) pendingResumePlayWhenReady ?: true else true
        pendingResumeStreamId = null
        pendingResumePositionMs = null
        pendingResumePlayWhenReady = null

        player.setMediaSource(
            ProgressiveMediaSource.Factory(DefaultDataSource.Factory(requireContext()))
                .createMediaSource(MediaItem.fromUri(url))
        )
        player.prepare()
        if (position > 0L) player.seekTo(position)
        player.playWhenReady = playWhenReady
        preparedStreamKey = key
        preparedStreamUrl = url
        cancelStallWatchdog()
        state.currentItem?.let { syncMediaSessionMetadata(it, force = true) }
    }

    /**
     * Abort the current prepare cleanly: clear first-frame mute, reset prepared-source state, and
     * transition to the Error state. Using Error (not just a Toast) is load-bearing — maybePrepareStream
     * early-returns on non-Ready, so this stops the state observer from re-invoking prepare on every
     * subsequent tick (which would rebuild a doomed source and spam the error).
     */
    private fun failPrepare(messageRes: Int) {
        firstFrameTimeoutRunnable?.let { firstFrameHandler.removeCallbacks(it) }
        firstFrameTimeoutRunnable = null
        mutedForStreamKey = null
        player?.volume = 1f
        preparedStreamKey = null
        preparedStreamUrl = null
        preparedIsAdaptive = false
        preparedAdaptiveType = MediaSourceResult.AdaptiveType.NONE
        preparedQualityCapHeight = null
        factorySelectedVideoTrack = null
        viewModel.setErrorState(messageRes)
    }

    private fun selectTrack(selection: PlaybackSelection, audioOnly: Boolean): Pair<String, String>? {
        return if (audioOnly) {
            val audio = selection.audio
            audio.url to (audio.mimeType ?: DEFAULT_AUDIO_MIME)
        } else {
            val video = selection.video
            video?.url?.let { url -> url to (video.mimeType ?: DEFAULT_VIDEO_MIME) }
        }
    }

    private fun releasePlayerAsync(playerToRelease: ExoPlayer, reason: String) {
        // Remove listeners immediately to avoid duplicate callbacks while release is deferred.
        playerToRelease.removeListener(viewModel.playerListener)
        playbackListener?.let { playerToRelease.removeListener(it) }
        playbackListener = null
        // Stop playback immediately to avoid overlap while release() is deferred.
        try {
            playerToRelease.playWhenReady = false
            playerToRelease.stop()
        } catch (e: Exception) {
            android.util.Log.w("PlayerFragment", "Player stop failed ($reason): ${e.message}", e)
        }
        // Use the player's application looper to ensure we're on the correct thread
        val looper = playerToRelease.applicationLooper
        android.os.Handler(looper).post {
            try {
                playerToRelease.release()
            } catch (e: Exception) {
                android.util.Log.e("PlayerFragment", "Player release failed ($reason): ${e.message}", e)
            }
        }
    }

    /** Replaces this streaming player with one playing the download's local file. */
    private fun openDownload(entry: DownloadEntry) {
        nowPlaying.open(Bundle().apply { putString(ARG_DOWNLOAD_ID, entry.request.id) })
    }

    /** Back while fullscreen leaves fullscreen first. True if it did. */
    fun exitFullscreenIfActive(): Boolean {
        if (!isFullscreen) return false
        toggleFullscreen()
        return true
    }

    /**
     * Minimized, the shell shows this player as its mini window: only the video, with tap to expand, play/pause and
     * close. Resizes the views [updateFullscreenUi] does; fullscreen keeps its own layout.
     */
    private fun setMiniMode(mini: Boolean) {
        val binding = binding ?: return
        // Minimizing leaves fullscreen first, as YouTube does. Expanding never needs it: a mini is never fullscreen.
        if (mini) exitFullscreenIfActive()
        if (mini == isMini) return
        isMini = mini
        requireActivity().invalidateMenu() // onPrepareMenu hides the mini's items; a panel prepared before is stale
        binding.playerScrollView.isVisible = !mini
        val controls = !mini && !requireActivity().isInPictureInPictureMode // nothing in the floating window takes a tap
        binding.playerView.useController = controls
        binding.playerOverlayControls.isVisible = controls
        if (controls) binding.playerView.showController()
        binding.miniControls.isVisible = mini
        updatePlayerStatus(binding, viewModel.state.value) // panels and mini play/pause
        binding.appBarLayout.setExpanded(true, false)
        // player_min_height and the collapse would hold or scroll the header past the mini window's 16:9.
        binding.collapsingToolbar.minimumHeight = if (mini) 0 else resources.getDimensionPixelSize(R.dimen.player_min_height)
        binding.collapsingToolbar.layoutParams = (binding.collapsingToolbar.layoutParams as com.google.android.material.appbar.AppBarLayout.LayoutParams).apply {
            scrollFlags = if (mini) 0 else COLLAPSE_SCROLL_FLAGS
        }
        if (!mini) fullscreenIfLandscape()
    }

    /**
     * Only over a ready stream, and never during a cast (the receiver plays): a tap must not start local audio, nor
     * replay a source the player stopped on an error or a removal. Close and expand stay.
     */
    private fun showMiniPlayPause() {
        binding?.miniPlayPause?.isVisible = viewModel.state.value.streamState is StreamState.Ready &&
            castContext?.sessionManager?.currentCastSession?.isConnected != true
    }

    private fun shareCurrentVideo() {
        val currentItem = viewModel.state.value.currentItem ?: return

        // Truncate title to 2 lines max (approximately 80 chars per line)
        val maxTitleChars = 160
        val title = if (currentItem.title.length > maxTitleChars) {
            currentItem.title.take(maxTitleChars - 3) + "..."
        } else {
            currentItem.title
        }

        // ANDROID-MULTI-01 Issue 4: prefer the canonical https watch URL for link
        // unfurlers (WhatsApp / Telegram / Slack / Skype) — they cannot preview a
        // custom scheme like albunyaantube://. The backend's WatchPageController
        // serves an OpenGraph-tagged HTML page at /api/watch/{id}; this keeps the
        // default production reverse proxy on the backend path instead of falling
        // through to the SPA index.html. If no SHARE_BASE_URL is configured (dev
        // builds or not-yet-deployed backend), we fall back to the raw deep link.
        val videoDeepLink = ShareLinks.video(
            videoId = currentItem.streamId,
            title = title,
            imageUrl = currentItem.thumbnailUrl,
            description = currentItem.description
        )
        viewLifecycleOwner.lifecycleScope.launch {
            ShareMetadataPublisher.publish(
                type = "watch",
                id = currentItem.streamId,
                title = title,
                imageUrl = currentItem.thumbnailUrl,
                description = currentItem.description
            )
            if (!isAdded) return@launch

            // Simple, clean share message - title, link, and app promo
            // Skip description as it often contains HTML tags (<br>, etc.)
            val shareMessage = buildString {
                append(title)
                append("\n\n")
                append(getString(R.string.share_watch_in_app))
                append("\n")
                append(videoDeepLink)
                append("\n\n")
                append(getString(R.string.share_app_promo))
            }

            val shareIntent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_SUBJECT, title)
                putExtra(Intent.EXTRA_TITLE, title)
                putExtra(Intent.EXTRA_TEXT, shareMessage)
            }

            startActivity(Intent.createChooser(shareIntent, getString(R.string.share_video_chooser)))
        }
    }

    /**
     * Toggle fullscreen mode - called when user taps fullscreen button.
     * Requests orientation change which will trigger onConfigurationChanged -> updateFullscreenUi.
     *
     * **Orientation Lock Strategy:**
     * - Entering fullscreen: Lock to SENSOR_LANDSCAPE (allows 180° flip but not portrait).
     *   The lock remains until user explicitly exits fullscreen. This prevents the phone
     *   from rotating back to portrait due to sensor while user is watching fullscreen.
     * - Exiting fullscreen: Lock to PORTRAIT briefly, then unlock to UNSPECIFIED after
     *   stabilization. This allows natural rotation after exit.
     */
    private fun toggleFullscreen() {
        isFullscreen = !isFullscreen

        // Cancel any pending unlock from previous toggle
        cancelOrientationUnlock()

        val currentConfig = resources.configuration
        val isCurrentlyLandscape = currentConfig.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        // Android 16 (targetSdk 36) ignores setRequestedOrientation on sw>=600dp windows,
        // so on a tablet the requests below are no-ops and NO onConfigurationChanged will
        // arrive. Both branches park state waiting for that callback, so they have to
        // settle inline instead. See OrientationPolicy.
        // A landscape-only screen (a TV) can't turn: a request would only letterbox the app, so none is made or awaited.
        val canTurnPortrait = OrientationPolicy.canTurnPortrait(requireContext().packageManager)
        val orientationRequestHonored = canTurnPortrait && OrientationPolicy.honorsRequestedOrientation(currentConfig)

        if (isFullscreen) {
            // Entering fullscreen via button — clear dismiss flag so auto-fullscreen works
            userDismissedFullscreen = false
            // Source-aware orientation: portrait-shot videos (e.g. 9:16 vertical
            // recordings that aren't routed to the Shorts player) should fullscreen
            // in portrait; standard 16:9 stays landscape.
            val isPortraitVideo = lastVideoIsPortrait
            // Request orientation - will trigger onConfigurationChanged when rotation needed.
            // Keep the device locked to the chosen orientation until the user exits fullscreen.
            weLockedOrientation = true
            targetOrientationIsLandscape = !isPortraitVideo
            val targetIsLandscape = !isPortraitVideo
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "toggleFullscreen: lock set, target=${if (isPortraitVideo) "PORTRAIT" else "LANDSCAPE"}, current=${if (isCurrentlyLandscape) "LANDSCAPE" else "PORTRAIT"} (no unlock scheduled)")
            if (canTurnPortrait) requireActivity().requestedOrientation = if (isPortraitVideo)
                ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            else
                ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            // If the current orientation already matches the target (no rotation
            // needed, e.g. portrait video on a portrait phone), onConfigurationChanged
            // will never fire to clear the lock-pending flags. Clear them now so a
            // later non-orientation config change (font scale, locale, theme) can't
            // accidentally take the reached-target branch with stale state.
            // Same reasoning when the platform ignores the request outright (Android 16,
            // sw>=600dp): no rotation is coming, so the flags would otherwise stay set
            // for the whole fullscreen session.
            if (targetIsLandscape == isCurrentlyLandscape || !orientationRequestHonored) {
                weLockedOrientation = false
                targetOrientationIsLandscape = null
            }
            // NO scheduleOrientationUnlock() - lock stays until user exits fullscreen
        } else {
            // Exiting fullscreen via button — if currently landscape, mark that user
            // deliberately dismissed so onConfigurationChanged won't re-enter fullscreen
            // when orientation unlock restores UNSPECIFIED and device is still landscape.
            if (isCurrentlyLandscape) {
                userDismissedFullscreen = true
            }
            // Request portrait orientation - will trigger onConfigurationChanged
            weLockedOrientation = true
            targetOrientationIsLandscape = false
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "toggleFullscreen: lock set, target=PORTRAIT, current=${if (isCurrentlyLandscape) "LANDSCAPE" else "PORTRAIT"}, userDismissed=$userDismissedFullscreen")
            if (canTurnPortrait) requireActivity().requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_PORTRAIT

            // Check if already in target orientation - onConfigurationChanged may not fire
            val alreadyInTarget = !isCurrentlyLandscape
            if (alreadyInTarget) {
                // Already in target orientation, use shorter delay since no rotation needed
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "toggleFullscreen: already in target, scheduling quick unlock")
                scheduleOrientationUnlock(ORIENTATION_UNLOCK_DELAY_MS)
            } else {
                // Schedule fallback unlock in case onConfigurationChanged doesn't fire
                // (e.g., sensor/display issue, or config change suppressed)
                scheduleOrientationUnlock(ORIENTATION_UNLOCK_FALLBACK_MS)
            }
        }

        if (isFullscreen) {
            // Entering fullscreen — apply immediately (landscape will arrive and re-apply)
            updateFullscreenUi()
            showFullscreenZoomHintOnce()
        } else if (!isCurrentlyLandscape || !orientationRequestHonored) {
            // Already in portrait — apply exit immediately (no rotation coming).
            // Also the Android 16 / sw>=600dp case: the SCREEN_ORIENTATION_PORTRAIT
            // request above was ignored, so the window stays landscape and no
            // onConfigurationChanged will arrive to run the deferred exit. Deferring
            // here left the user in fullscreen chrome (system bars + bottom nav hidden)
            // until the safety runnable fired ORIENTATION_UNLOCK_FALLBACK_MS + 500 =
            // 3.5s later. Landscape measurements are correct in this case precisely
            // because the window is not going to rotate.
            updateFullscreenUi()
        } else {
            // Exiting fullscreen while in landscape — rotation to portrait is pending.
            // Do NOT run exit restoration now: layout measurements are for landscape,
            // backgrounds would be saved/restored against wrong dimensions.
            // Defer to onConfigurationChanged() when portrait arrives.
            pendingFullscreenExit = true
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "toggleFullscreen: deferring exit UI to onConfigurationChanged (rotation pending)")
            // Safety: if onConfigurationChanged never fires (sensor issue, config suppressed),
            // run exit UI after the orientation unlock fallback settles.
            pendingExitSafetyRunnable?.let { binding?.root?.removeCallbacks(it) }
            val safetyRunnable = Runnable {
                if (pendingFullscreenExit && isAdded && this.binding != null) {
                    pendingFullscreenExit = false
                    if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "toggleFullscreen: safety timeout — running deferred exit")
                    updateFullscreenUi()
                }
            }
            pendingExitSafetyRunnable = safetyRunnable
            binding?.root?.postDelayed(safetyRunnable, ORIENTATION_UNLOCK_FALLBACK_MS + 500)
        }
    }

    private fun showFullscreenZoomHintOnce() {
        val prefs = requireContext().getSharedPreferences("player_prefs", android.content.Context.MODE_PRIVATE)
        if (prefs.getBoolean("fullscreen_zoom_hint_shown", false)) return
        prefs.edit().putBoolean("fullscreen_zoom_hint_shown", true).apply()

        val view = binding?.root ?: return
        Snackbar.make(
            view,
            R.string.player_fullscreen_zoom_hint,
            Snackbar.LENGTH_LONG
        ).show()
    }

    /**
     * Schedule orientation unlock after a delay.
     * Uses main looper handler so it survives view detachment (unlike view.postDelayed).
     * Used both as fallback (longer delay) and after reaching target (shorter delay).
     */
    private fun scheduleOrientationUnlock(delayMs: Long) {
        cancelOrientationUnlock()
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "scheduleOrientationUnlock: scheduling in ${delayMs}ms")
        orientationUnlockRunnable = Runnable {
            // Use activity reference safely - may be null if fragment is detached
            val act = activity
            if (weLockedOrientation && act != null && !act.isFinishing) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "orientationUnlock: executing")
                act.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                weLockedOrientation = false
                targetOrientationIsLandscape = null
            } else if (weLockedOrientation) {
                if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "orientationUnlock: skipped (activity null or finishing), weLockedOrientation reset")
                // Still reset our flags even if we can't unlock activity
                weLockedOrientation = false
                targetOrientationIsLandscape = null
            }
        }
        orientationHandler.postDelayed(orientationUnlockRunnable!!, delayMs)
    }

    /**
     * Cancel any pending orientation unlock.
     */
    private fun cancelOrientationUnlock() {
        orientationUnlockRunnable?.let { orientationHandler.removeCallbacks(it) }
        orientationUnlockRunnable = null
    }

    /**
     * Toggle resize mode between ZOOM and FIT when in fullscreen.
     * Called on double-tap in center area of player.
     * @return true if the gesture was handled (in fullscreen), false otherwise
     */
    private fun tryToggleFullscreenResizeMode(): Boolean {
        if (!isFullscreen) return false

        val binding = this.binding ?: return false

        userToggledResizeMode = true
        fullscreenResizeMode = if (fullscreenResizeMode == AspectRatioFrameLayout.RESIZE_MODE_ZOOM) {
            AspectRatioFrameLayout.RESIZE_MODE_FIT
        } else {
            AspectRatioFrameLayout.RESIZE_MODE_ZOOM
        }

        binding.playerView.resizeMode = fullscreenResizeMode

        // Show a brief toast to indicate the mode change
        val modeName = if (fullscreenResizeMode == AspectRatioFrameLayout.RESIZE_MODE_ZOOM) {
            getString(R.string.player_resize_mode_zoom)
        } else {
            getString(R.string.player_resize_mode_fit)
        }
        Toast.makeText(requireContext(), modeName, Toast.LENGTH_SHORT).show()
        return true
    }

    @Suppress("DEPRECATION")
    private fun applyLegacyFullscreenSystemUi(window: android.view.Window) {
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_FULLSCREEN)
        window.decorView.systemUiVisibility = legacyFullscreenUiFlags
    }

    /**
     * Update fullscreen UI state without changing orientation.
     * Called from both toggleFullscreen() and onConfigurationChanged().
     */
    private fun updateFullscreenUi() {
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "updateFullscreenUi: isFullscreen=$isFullscreen, fullscreenResizeMode=$fullscreenResizeMode", Exception("Stack trace"))
        val binding = this.binding ?: return
        val activity = requireActivity()
        val window = activity.window

        if (isFullscreen) {
            // Hide bottom navigation FIRST (this sets it to View.GONE)
            (parentFragment as? com.albunyaan.tube.ui.MainShellFragment)?.setBottomNavVisibility(false)

            // Disable fitsSystemWindows on the parent shell fragment's root view.
            // Without this, the MainShellFragment's CoordinatorLayout (fitsSystemWindows=true)
            // adds status bar padding, creating a visible gap at the top in fullscreen.
            findShellRootView()?.let { shellRoot ->
                shellRoot.fitsSystemWindows = false
                shellRoot.setPadding(0, 0, 0, 0)
                shellRoot.setBackgroundColor(android.graphics.Color.BLACK)
            }

            // Handle display cutout (notch) BEFORE hiding system bars to avoid layout flicker
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                window.attributes = window.attributes.apply {
                    layoutInDisplayCutoutMode =
                        android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
            }

            // Enter fullscreen - Use WindowInsetsController on API 30+, fall back to legacy flags
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowCompat.setDecorFitsSystemWindows(window, false)
                window.insetsController?.let { controller ->
                    // Set behavior BEFORE hide for reliable OEM compat
                    controller.systemBarsBehavior =
                        android.view.WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                    // Hide each bar type explicitly — some OEM skins need separate calls
                    controller.hide(android.view.WindowInsets.Type.statusBars())
                    controller.hide(android.view.WindowInsets.Type.navigationBars())
                }
                // Delayed retry: some OEM skins (Huawei/Samsung) need a second attempt
                fullscreenRetryRunnable?.let { window.decorView.removeCallbacks(it) }
                val retryRunnable = Runnable {
                    if (isFullscreen) {
                        window.insetsController?.let { controller ->
                            controller.hide(android.view.WindowInsets.Type.statusBars())
                            controller.hide(android.view.WindowInsets.Type.navigationBars())
                        }
                    }
                }
                fullscreenRetryRunnable = retryRunnable
                window.decorView.postDelayed(retryRunnable, 150)
            } else {
                // Legacy path (API < 30): Use both window flag and decorView flags
                // for more reliable fullscreen on OEM skins (Huawei EMUI, etc.)
                @Suppress("DEPRECATION")
                window.decorView.setOnSystemUiVisibilityChangeListener(legacySystemUiVisibilityChangeListener)
                applyLegacyFullscreenSystemUi(window)
                // Delayed retry: EMUI may reset flags on first touch/layout pass
                fullscreenRetryRunnable?.let { window.decorView.removeCallbacks(it) }
                val legacyRetryRunnable = Runnable {
                    if (isFullscreen) {
                        applyLegacyFullscreenSystemUi(window)
                    }
                }
                fullscreenRetryRunnable = legacyRetryRunnable
                window.decorView.postDelayed(legacyRetryRunnable, 200)
            }

            // Do NOT change the fragment root background during fullscreen.
            // The AppBarLayout (always black) expands to MATCH_PARENT and covers it entirely,
            // and the scrollview is GONE. Changing root to black caused persistent state leakage
            // on exit (root staying black after restore) that mimicked a dark-mode switch.

            // Hide scrollable content
            binding.playerScrollView.visibility = View.GONE

            // Expand AppBar to fill screen (do this before player container manipulation)
            binding.appBarLayout.layoutParams?.let { params ->
                if (params is androidx.coordinatorlayout.widget.CoordinatorLayout.LayoutParams) {
                    params.height = ViewGroup.LayoutParams.MATCH_PARENT
                }
                binding.appBarLayout.layoutParams = params
            }

            // Expand CollapsingToolbarLayout to fill AppBarLayout
            binding.collapsingToolbar.layoutParams?.let { params ->
                if (params is com.google.android.material.appbar.AppBarLayout.LayoutParams) {
                    params.height = ViewGroup.LayoutParams.MATCH_PARENT
                    // Disable scroll-to-collapse in fullscreen so a swipe-up gesture cannot
                    // collapse the player to toolbar height — that would leave the audio
                    // playing over a black screen (Issue ANDROID-MULTI-01).
                    params.scrollFlags = 0
                }
                binding.collapsingToolbar.layoutParams = params
            }

            // Expand the player container (ConstraintLayout) within CollapsingToolbarLayout
            binding.playerContainer.layoutParams?.let { containerParams ->
                containerParams.height = ViewGroup.LayoutParams.MATCH_PARENT
                containerParams.width = ViewGroup.LayoutParams.MATCH_PARENT
                binding.playerContainer.layoutParams = containerParams
            }

            // Set player to fill the screen in fullscreen mode
            // PlayerView is inside ConstraintLayout, so use ConstraintLayout.LayoutParams
            // Use 0dp (match_constraint) with full constraints - NOT MATCH_PARENT
            binding.playerView.layoutParams?.let { playerParams ->
                if (playerParams is androidx.constraintlayout.widget.ConstraintLayout.LayoutParams) {
                    // Use 0dp (match_constraint) for proper ConstraintLayout behavior
                    playerParams.height = 0
                    playerParams.width = 0
                    // Constrain to all edges of parent to fill the screen
                    playerParams.topToTop = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    playerParams.bottomToBottom = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    playerParams.startToStart = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    playerParams.endToEnd = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    // Remove dimension ratio constraint in fullscreen (constraints fill the space)
                    playerParams.dimensionRatio = null
                }
                binding.playerView.layoutParams = playerParams
            }

            // Compute resize mode via AspectPolicy using known video dimensions.
            // Use the screen's actual portrait/landscape orientation rather than
            // assuming landscape — for a 9:16 video on a tall portrait panel
            // (e.g. S25 Ultra ~19.5:9) feeding swapped dims tricks the policy
            // into FIT and leaves top/bottom letterbox instead of filling.
            if (!userToggledResizeMode && lastVideoWidth > 0 && lastVideoHeight > 0) {
                val dm = resources.displayMetrics
                val screenIsPortrait = resources.configuration.orientation ==
                    android.content.res.Configuration.ORIENTATION_PORTRAIT
                val screenW = if (screenIsPortrait) minOf(dm.widthPixels, dm.heightPixels) else maxOf(dm.widthPixels, dm.heightPixels)
                val screenH = if (screenIsPortrait) maxOf(dm.widthPixels, dm.heightPixels) else minOf(dm.widthPixels, dm.heightPixels)
                fullscreenResizeMode = AspectPolicy.computeResizeMode(
                    screenW, screenH, lastVideoWidth, lastVideoHeight, lastPixelRatio, cropBudget
                )
            }
            if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "updateFullscreenUi: applying resizeMode=$fullscreenResizeMode (FIT=${AspectRatioFrameLayout.RESIZE_MODE_FIT}, ZOOM=${AspectRatioFrameLayout.RESIZE_MODE_ZOOM})")
            binding.playerView.resizeMode = fullscreenResizeMode

            // Update button icon
            binding.fullscreenButton.setImageResource(R.drawable.ic_fullscreen_exit)
        } else {
            // Exit fullscreen - Restore system UI using WindowInsetsController on API 30+
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowCompat.setDecorFitsSystemWindows(window, true)
                window.insetsController?.let { controller ->
                    controller.show(android.view.WindowInsets.Type.statusBars())
                    controller.show(android.view.WindowInsets.Type.navigationBars())
                }
            } else {
                // On pre-API 30, restore system UI visibility flags.
                // Derive icon mode from the current root background (not saved state).
                val isDarkSurface = when (val bg = binding.root.background) {
                    is android.graphics.drawable.ColorDrawable ->
                        androidx.core.graphics.ColorUtils.calculateLuminance(bg.color) < 0.5
                    else -> {
                        // Check night mode config as fallback
                        (resources.configuration.uiMode and
                            android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                            android.content.res.Configuration.UI_MODE_NIGHT_YES
                    }
                }

                @Suppress("DEPRECATION")
                window.decorView.setOnSystemUiVisibilityChangeListener(null)
                @Suppress("DEPRECATION")
                val baseFlags = View.SYSTEM_UI_FLAG_VISIBLE or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                @Suppress("DEPRECATION")
                window.decorView.systemUiVisibility = if (isDarkSurface) {
                    baseFlags  // Dark surface: light status bar icons
                } else {
                    baseFlags or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR  // Light surface: dark icons
                }
                @Suppress("DEPRECATION")
                window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_FULLSCREEN)
            }

            // Restore default cutout mode
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                window.attributes = window.attributes.apply {
                    layoutInDisplayCutoutMode =
                        android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT
                }
            }

            // Show bottom navigation - do this AFTER restoring system UI to avoid layout issues
            (parentFragment as? com.albunyaan.tube.ui.MainShellFragment)?.setBottomNavVisibility(true)

            // Restore fitsSystemWindows on the parent shell fragment's root view
            restoreShellRootView()

            // Show scrollable content (not in the mini window: an exit deferred to the portrait turn lands after it)
            binding.playerScrollView.visibility = if (isMini) View.GONE else View.VISIBLE

            // Restore AppBar to normal size and force expand to ensure it measures correctly
            binding.appBarLayout.layoutParams?.let { params ->
                if (params is androidx.coordinatorlayout.widget.CoordinatorLayout.LayoutParams) {
                    params.height = ViewGroup.LayoutParams.WRAP_CONTENT
                }
                binding.appBarLayout.layoutParams = params
            }
            binding.appBarLayout.setExpanded(true, false)

            // Restore CollapsingToolbarLayout to normal size
            binding.collapsingToolbar.layoutParams?.let { params ->
                if (params is com.google.android.material.appbar.AppBarLayout.LayoutParams) {
                    params.height = ViewGroup.LayoutParams.WRAP_CONTENT
                    // Restore YouTube-style mini-player collapse behavior in portrait (none in the mini window).
                    params.scrollFlags = if (isMini) 0 else COLLAPSE_SCROLL_FLAGS
                }
                binding.collapsingToolbar.layoutParams = params
            }

            // Restore player container (ConstraintLayout) to normal wrap_content size
            // The 16:9 aspect ratio is enforced by the child PlayerView's dimension ratio
            binding.playerContainer.layoutParams?.let { containerParams ->
                containerParams.height = ViewGroup.LayoutParams.WRAP_CONTENT
                containerParams.width = ViewGroup.LayoutParams.MATCH_PARENT
                binding.playerContainer.layoutParams = containerParams
            }

            // Restore player to constraint-based size with 16:9 aspect ratio
            // Use 0dp (match_constraint) with full constraints - NOT MATCH_PARENT
            binding.playerView.layoutParams?.let { playerParams ->
                if (playerParams is androidx.constraintlayout.widget.ConstraintLayout.LayoutParams) {
                    // Restore constraint dimensions (0dp = match_constraint)
                    playerParams.height = 0
                    playerParams.width = 0
                    // Restore all constraints to parent edges (required for 0dp to work)
                    playerParams.topToTop = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    playerParams.startToStart = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    playerParams.endToEnd = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.PARENT_ID
                    // bottomToBottom is NOT set - 16:9 ratio determines height
                    playerParams.bottomToBottom = androidx.constraintlayout.widget.ConstraintLayout.LayoutParams.UNSET
                    // Restore 16:9 aspect ratio
                    playerParams.dimensionRatio = "16:9"
                }
                binding.playerView.layoutParams = playerParams
            }

            // Restore resize mode
            binding.playerView.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT

            // Update button icon
            binding.fullscreenButton.setImageResource(R.drawable.ic_fullscreen)

            // Force insets to be reapplied after restoring system UI
            // This ensures the bottom nav gets correct insets after setDecorFitsSystemWindows(true)
            // Note: requestApplyInsets() is available since API 20, no version gate needed
            window.decorView.post {
                window.decorView.requestApplyInsets()
            }

            // Force layout refresh to ensure bottom nav and content are properly measured
            binding.root.requestLayout()
        }
    }

    /**
     * Restore system UI state when leaving PlayerFragment while in fullscreen.
     * This is called from onDestroyView() to prevent fullscreen state from leaking.
     * Unlike updateFullscreenUi(), this doesn't require binding and handles the case
     * where we're cleaning up during fragment destruction.
     */
    private fun restoreSystemUiOnExit() {
        val activity = activity ?: return
        val window = activity.window

        // Cancel any pending fullscreen retry runnables
        fullscreenRetryRunnable?.let { window.decorView.removeCallbacks(it) }
        fullscreenRetryRunnable = null

        // Restore system bars using modern API or legacy flags
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            WindowCompat.setDecorFitsSystemWindows(window, true)
            window.insetsController?.show(android.view.WindowInsets.Type.systemBars())
        } else {
            // On pre-API 30, we need to properly restore system UI flags.
            // LIGHT_STATUS_BAR should only be set in light theme (dark icons on light background).
            // In dark theme, we want light icons on dark background (no LIGHT_STATUS_BAR flag).
            val isNightMode = (resources.configuration.uiMode and
                android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                android.content.res.Configuration.UI_MODE_NIGHT_YES

            @Suppress("DEPRECATION")
            window.decorView.setOnSystemUiVisibilityChangeListener(null)
            @Suppress("DEPRECATION")
            val baseFlags = View.SYSTEM_UI_FLAG_VISIBLE or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = if (isNightMode) {
                baseFlags  // Dark theme: light icons (no LIGHT_STATUS_BAR)
            } else {
                baseFlags or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR  // Light theme: dark icons
            }
            @Suppress("DEPRECATION")
            window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_FULLSCREEN)
        }

        // Restore default cutout mode (prevents leak to other screens)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_DEFAULT
            }
        }

        // Show bottom navigation
        (parentFragment as? com.albunyaan.tube.ui.MainShellFragment)?.setBottomNavVisibility(true)

        // Restore fitsSystemWindows on the parent shell fragment's root view
        restoreShellRootView()

        // Force insets to be reapplied after restoring system UI
        // Note: requestApplyInsets() is available since API 20, no version gate needed
        window.decorView.post {
            window.decorView.requestApplyInsets()
        }
    }

    /**
     * Find the MainShellFragment's root view: the player sits in the shell's overlay.
     * PlayerFragment → MainShellFragment
     */
    private fun findShellRootView(): View? {
        val shellRoot = parentFragment?.view
        if (shellRoot == null && BuildConfig.DEBUG) {
            android.util.Log.w("PlayerFragment", "findShellRootView: could not traverse to MainShellFragment root (hierarchy changed?)")
        }
        return shellRoot
    }

    /**
     * Restore the MainShellFragment's root view after exiting fullscreen.
     */
    private fun restoreShellRootView() {
        findShellRootView()?.let { shellRoot ->
            shellRoot.fitsSystemWindows = true
            // The shell's own XML background (all three fragment_main_shell layouts), never a saved copy: fullscreen's
            // setBackgroundColor recolours that very ColorDrawable in place, so a saved reference came back black and
            // every later screen without its own background (Channels, Playlists, Videos) showed black. Never null:
            // that revives the white dead-band behind the transparent system nav.
            shellRoot.setBackgroundResource(R.color.background_gray)
            shellRoot.requestApplyInsets()
        }
    }

    private fun loadMediaToCast() {
        if (viewModel.state.value.playingDownload) return
        val currentItem = viewModel.state.value.currentItem ?: return
            val streamState = viewModel.state.value.streamState
            if (streamState !is StreamState.Ready) return

            val castSession = castContext?.sessionManager?.currentCastSession ?: return
            val remoteMediaClient = castSession.remoteMediaClient ?: return

        try {
            // Get the video URL from stream state
            val trackPair = selectTrack(streamState.selection, viewModel.state.value.audioOnly)
            if (trackPair == null) {
                android.util.Log.e("PlayerFragment", "Cannot cast: no video track available")
                context?.let { ctx ->
                    Toast.makeText(ctx, R.string.player_stream_error, Toast.LENGTH_SHORT).show()
                }
                return
            }
            val (videoUrl, _) = trackPair

            // Build Cast media metadata
            val metadata = com.google.android.gms.cast.MediaMetadata(com.google.android.gms.cast.MediaMetadata.MEDIA_TYPE_MOVIE)
            metadata.putString(com.google.android.gms.cast.MediaMetadata.KEY_TITLE, currentItem.title)
            metadata.putString(com.google.android.gms.cast.MediaMetadata.KEY_SUBTITLE, currentItem.channelName)

            // Add thumbnail if available
            currentItem.thumbnailUrl?.let { thumbUrl ->
                metadata.addImage(com.google.android.gms.common.images.WebImage(Uri.parse(thumbUrl)))
            }

            // Build media info
            val mediaInfo = com.google.android.gms.cast.MediaInfo.Builder(videoUrl)
                .setStreamType(com.google.android.gms.cast.MediaInfo.STREAM_TYPE_BUFFERED)
                .setContentType(if (viewModel.state.value.audioOnly) "audio/mp4" else "video/mp4")
                .setMetadata(metadata)
                .build()

            // Load media to Cast device
            val request = com.google.android.gms.cast.MediaLoadRequestData.Builder()
                .setMediaInfo(mediaInfo)
                .setAutoplay(true)
                .setCurrentTime(player?.currentPosition ?: 0)
                .build()

            castWatch.loaded = null                      // a load that throws leaves no claim on whatever the receiver plays
            remoteMediaClient.load(request)
            castWatch.loaded = currentItem.streamId to videoUrl

            // Pause local playback
            player?.playWhenReady = false

            val deviceName = castSession.castDevice?.friendlyName
                ?: getString(R.string.player_cast_device_default)
            Toast.makeText(
                requireContext(),
                getString(R.string.player_cast_started, deviceName),
                Toast.LENGTH_SHORT
            ).show()
        } catch (e: Exception) {
            Toast.makeText(
                requireContext(),
                getString(R.string.player_cast_failed, e.message ?: ""),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    /**
     * Updates the ExoPlayer's previous/next buttons based on playlist navigation state.
     *
     * Playlist Navigation Logic:
     * - First item: Previous disabled, Next enabled (if more items exist)
     * - Middle items: Both Previous and Next enabled
     * - Last item: Previous enabled, Next disabled
     * - Single item: Both disabled
     *
     * Buttons are always kept visible but visually indicate disabled state via alpha.
     */
    private fun updatePlaylistNavigationButtons(hasPrevious: Boolean, hasNext: Boolean) {
        // Always ensure buttons are visible (ExoPlayer may try to hide them)
        exoPrevButton?.visibility = View.VISIBLE
        exoNextButton?.visibility = View.VISIBLE

        // Previous button state
        exoPrevButton?.apply {
            isEnabled = hasPrevious
            alpha = if (hasPrevious) 1f else 0.3f
            setOnClickListener {
                if (hasPrevious) {
                    val moved = viewModel.skipToPrevious()
                    if (moved) {
                        player?.playWhenReady = true
                    }
                }
            }
        }

        // Next button state
        exoNextButton?.apply {
            isEnabled = hasNext
            alpha = if (hasNext) 1f else 0.3f
            setOnClickListener {
                if (hasNext) {
                    val advanced = viewModel.skipToNext()
                    if (advanced) {
                        player?.playWhenReady = true
                    }
                } else {
                    Toast.makeText(requireContext(), getString(R.string.player_up_next_empty), Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    /**
     * Resolve and apply the current network's quality ceiling to the track selector.
     * Cellular → hard height+bitrate cap so ABR can't climb into a stall; WiFi → unbounded.
     * Cheap to re-run, so it is called on player setup and on every stream prepare to
     * track WiFi↔cellular transitions between videos.
     */
    private fun applyNetworkCeilingFromCurrentNetwork() {
        val selector = trackSelector ?: return
        val ceiling = runCatching { coldStartQualityChooser.chooseCeiling(requireContext()) }.getOrNull()
        selector.applyNetworkCeiling(ceiling?.maxHeight, ceiling?.maxBitrateBps)
        if (BuildConfig.DEBUG) {
            android.util.Log.d("PlayerFragment", "Applied network ceiling: ${ceiling ?: "none (WiFi/unbounded)"}")
        }
    }

    /**
     * Apply quality constraints based on selection origin.
     *
     * - MANUAL: User explicitly selected a resolution, use LOCK mode (fixed quality)
     * - AUTO_RECOVERY/AUTO: System selected, use CAP mode (ABR can go lower)
     *
     * @param height The desired video height
     * @param origin How the quality was selected
     */
    private fun applyQualityConstraintByOrigin(height: Int, origin: QualitySelectionOrigin) {
        val selector = trackSelector ?: return
        val mode = when (origin) {
            QualitySelectionOrigin.MANUAL -> QualityConstraintMode.LOCK
            QualitySelectionOrigin.AUTO, QualitySelectionOrigin.AUTO_RECOVERY -> QualityConstraintMode.CAP
        }
        selector.applyQualityConstraint(height, mode)
        if (BuildConfig.DEBUG) {
            android.util.Log.d("PlayerFragment", "Track selector: applied quality ${mode.name} ${height}p (origin: ${origin.name})")
        }
    }

    /**
     * Clear any quality constraints from the track selector, allowing ABR to choose freely.
     *
     * Phase 3: Delegates to QualityTrackSelector.selectAutoQuality().
     */
    private fun clearTrackSelectorConstraints() {
        val selector = trackSelector ?: return
        selector.selectAutoQuality()
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Track selector: cleared constraints (ABR free)")
    }

    /**
     * Result of cache-hit detection for stream preparation.
     * Helps determine whether to skip rebuilding the MediaSource.
     */
    private sealed class CacheHitResult {
        /** Same source is already prepared, skip preparation */
        data class Hit(val qualityCapToApply: Int?) : CacheHitResult()
        /** Different source or configuration, must prepare new MediaSource */
        object Miss : CacheHitResult()
    }

    /**
     * Determines if the currently prepared stream matches what we would create.
     * Extracted for testability and reduced complexity in maybePrepareStream.
     *
     * @param key The stream key (streamId, audioOnly) we want to prepare
     * @param state Current player state
     * @param selection Current playback selection
     * @param resolved Resolved streams with URLs
     * @param forceProgressive Whether adaptive streaming failed and we're forcing progressive
     * @return CacheHitResult indicating whether to skip preparation
     */
    private fun checkCacheHit(
        key: Pair<String, Boolean>,
        state: PlayerState,
        selection: PlaybackSelection,
        resolved: ResolvedStreams,
        forceProgressive: Boolean
    ): CacheHitResult {
        // Not the same key - must prepare
        if (preparedStreamKey != key || preparedStreamUrl == null) {
            return CacheHitResult.Miss
        }

        // Check if the prepared source matches what we'd create now
        // Include forceProgressive to prevent unnecessary rebuilds after adaptive fallback
        val wouldUseAdaptive = !state.audioOnly && !forceProgressive && (resolved.hlsUrl != null || resolved.dashUrl != null)

        // SYNTHETIC_DASH and SYNTH_ADAPTIVE special cases:
        // Delegate to production CacheHitDecider for testability and consistency.
        // See CacheHitDecider for invariants and rationale.
        if (preparedAdaptiveType == MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE ||
            preparedAdaptiveType == MediaSourceResult.AdaptiveType.SYNTHETIC_DASH
        ) {
            if (!state.audioOnly && !forceProgressive) {
                val preparedState = CacheHitDecider.PreparedState(
                    streamKey = preparedStreamKey,
                    streamUrl = preparedStreamUrl,
                    adaptiveType = preparedAdaptiveType,
                    qualityCapHeight = preparedQualityCapHeight,
                    factorySelectedVideoTrack = factorySelectedVideoTrack
                )
                val requestedState = CacheHitDecider.RequestedState(
                    streamKey = key,
                    audioOnly = state.audioOnly,
                    forceProgressive = forceProgressive,
                    qualityCapHeight = selection.userQualityCapHeight,
                    selectionOrigin = selection.selectionOrigin,
                    requestedVideoTrack = selection.video,
                    wouldUseAdaptive = wouldUseAdaptive,
                    adaptiveUrl = null // Not used for synthetic types
                )
                return when (val result = CacheHitDecider.evaluate(preparedState, requestedState)) {
                    is CacheHitDecider.Result.Hit -> CacheHitResult.Hit(result.qualityCapToApply)
                    is CacheHitDecider.Result.Miss -> CacheHitResult.Miss
                }
            }
        }

        val urlMatches = when {
            preparedIsAdaptive && wouldUseAdaptive -> {
                // Both are adaptive - compare against the actual URL we prepared with.
                // Use preparedAdaptiveType to match the correct manifest URL.
                // This prevents rebuild loops when HLS fails and we fall back to DASH:
                // preparedStreamUrl=DASH, but (resolved.hlsUrl ?: resolved.dashUrl)=HLS would mismatch.
                //
                // Note: SYNTHETIC_DASH and SYNTH_ADAPTIVE are handled in the isSyntheticSource block above.
                // They should not reach here, but for safety we handle them explicitly.
                val expectedAdaptiveUrl = when (preparedAdaptiveType) {
                    MediaSourceResult.AdaptiveType.HLS -> resolved.hlsUrl
                    MediaSourceResult.AdaptiveType.DASH -> resolved.dashUrl
                    MediaSourceResult.AdaptiveType.SYNTH_ADAPTIVE,
                    MediaSourceResult.AdaptiveType.SYNTHETIC_DASH -> {
                        // Defensive fallback: normally handled in isSyntheticSource block above.
                        // If we reach here, use preparedStreamUrl for identity comparison.
                        preparedStreamUrl
                    }
                    MediaSourceResult.AdaptiveType.NONE -> resolved.hlsUrl ?: resolved.dashUrl
                }
                preparedStreamUrl == expectedAdaptiveUrl
            }
            !preparedIsAdaptive && !wouldUseAdaptive -> {
                // Both are progressive - compare against correct URL (video or audio)
                if (state.audioOnly) {
                    preparedStreamUrl == selection.audio.url
                } else {
                    // For video progressive: Compare URLs carefully based on selection origin.
                    //
                    // - AUTO: Factory may apply cold-start quality selection and select a different
                    //   track than selection.video. Use factorySelectedVideoTrack for idempotent detection
                    //   (prevents rebuild loops when ViewModel emits same selection repeatedly).
                    //
                    // - MANUAL: User explicitly changed quality. MUST compare against selection.video
                    //   to detect the change and trigger rebuild. Using factorySelectedVideoTrack here
                    //   would incorrectly return "Hit" and block manual quality switches.
                    //
                    // - AUTO_RECOVERY: automatic recovery requested downshift. Same as MANUAL - must
                    //   compare against the new selection.video to detect and apply the change.
                    //
                    // EXCEPTION (forceProgressive): adaptive/MPD generation has failed for this
                    //   stream (sticky), so the requested high-res track can NEVER be served — the
                    //   builder deterministically returns the muxed fallback. Comparing the served
                    //   URL to the unreachable requested track would never match, re-preparing
                    //   forever. Under sticky fallback, compare against the actually-served track
                    //   (factorySelectedVideoTrack) for MANUAL/AUTO_RECOVERY too, exactly like AUTO.
                    //   A real quality change still can't be honored anyway (only muxed exists), so
                    //   treating it as a hit is correct and stops the loop.
                    val effectiveVideoUrl = when (selection.selectionOrigin) {
                        QualitySelectionOrigin.AUTO -> factorySelectedVideoTrack?.url ?: selection.video?.url
                        QualitySelectionOrigin.MANUAL, QualitySelectionOrigin.AUTO_RECOVERY ->
                            if (forceProgressive) factorySelectedVideoTrack?.url ?: selection.video?.url
                            else selection.video?.url
                    }
                    preparedStreamUrl == effectiveVideoUrl
                }
            }
            else -> {
                // Mismatch: one is adaptive, other is progressive - must rebuild
                false
            }
        }

        if (!urlMatches) {
            return CacheHitResult.Miss
        }

        // URL matches - check if quality cap needs updating for adaptive streams
        val qualityCapToApply = if (preparedIsAdaptive) {
            val desiredCap = selection.userQualityCapHeight
            if (desiredCap != preparedQualityCapHeight) desiredCap else null
        } else {
            null
        }

        return CacheHitResult.Hit(qualityCapToApply)
    }

    /**
     * Syncs the current item's metadata to MediaSession for notification and lockscreen display.
     *
     * This only updates when the item changes (tracked by lastMetadataSyncedItemId) to avoid
     * redundant updates from repeated state emissions.
     *
     * @param item The current playing item
     * @param force Force metadata sync even if we already synced this item. Use this after
     *              stream rebuilds (e.g., setMediaSource/prepare) where MediaSession metadata
     *              may have been lost.
     */
    private fun syncMediaSessionMetadata(item: UpNextItem, force: Boolean = false) {
        // Skip if we already synced this item (unless forced)
        if (!force && lastMetadataSyncedItemId == item.id) return

        val currentPlayer = player ?: return

        // Update MediaSession metadata (handles artwork loading asynchronously)
        metadataManager.updateMetadata(
            player = currentPlayer,
            title = item.title,
            artist = item.channelName,
            thumbnailUrl = item.thumbnailUrl
        )

        // Update PlaybackService with current video ID for notification tap intent
        playbackService?.setCurrentVideoId(item.streamId)

        lastMetadataSyncedItemId = item.id
        lastMetadataSyncedArtist = item.channelName
        if (BuildConfig.DEBUG) android.util.Log.d("PlayerFragment", "Synced MediaSession metadata for: ${item.title}${if (force) " (forced)" else ""}")
    }

    companion object {
        /** Up next rows shown at first, and added each time the scroll nears their end. */
        internal const val UP_NEXT_WINDOW = 30

        /**
         * The Up next rows to show once the scroll nears the end of [bound] shown rows: null when all [total] queued
         * rows show (page the queue instead), [shown] while the last growth is still binding.
         */
        /**
         * The window for [next] after [previous] showed [shown] rows: kept when the queue only shifted (an advance,
         * Previous, a row tap, a page appended), so the scroll stays put; the first window for a new queue.
         */
        internal fun upNextWindowFor(shown: Int, previous: List<UpNextItem>, next: List<UpNextItem>): Int {
            val first = next.firstOrNull()?.id
            val shifted = previous.any { it.id == first } || previous.firstOrNull()?.id.let { p -> next.any { it.id == p } }
            return if (shifted) shown else UP_NEXT_WINDOW
        }

        internal fun grownUpNextWindow(shown: Int, bound: Int, total: Int): Int? = when {
            shown >= total -> null
            bound < shown -> shown
            else -> shown + UP_NEXT_WINDOW
        }

        /** Nav arg: id of a completed download to play from its local file (see [PlayerViewModel.loadDownload]). */
        const val ARG_DOWNLOAD_ID = "downloadId"

        /** Nav args of a live play: the live heartbeat and recovery ([ARG_LIVE_CHANNEL_ID], [ARG_LIVE_LINK]) and the
         * report bucket ([ARG_CONTENT_SUBTYPE], LIVESTREAM from a channel's Live tab). */
        const val ARG_LIVE_CHANNEL_ID = "liveChannelId"
        const val ARG_LIVE_LINK = "liveLink"
        const val ARG_CONTENT_SUBTYPE = "contentSubType"

        /**
         * Nav args that open a list's [video] in the player: Home, Search, Featured and the Videos tab.
         * The channel is the video's own (1.0.4: these four passed the category, so the player showed "General").
         */
        fun argsFor(video: com.albunyaan.tube.data.model.ContentItem.Video): Bundle = androidx.core.os.bundleOf(
            "videoId" to video.id,
            "title" to video.title,
            "channelName" to video.channelName,
            "thumbnailUrl" to video.thumbnailUrl,
            "description" to video.description,
            "durationSeconds" to video.durationSeconds,
            "viewCount" to (video.viewCount ?: -1L),
            "channelId" to video.liveChannelId,
            ARG_LIVE_CHANNEL_ID to video.liveChannelId,
            ARG_LIVE_LINK to video.liveLink,
        )

        private const val DEFAULT_AUDIO_MIME = "audio/mp4"
        private const val DEFAULT_VIDEO_MIME = "video/mp4"

        /** Buffering-stall watchdog threshold for VOD before a re-resolve. */
        private const val STALL_WATCHDOG_VOD_MS = 6_000L
        /** After a web-dub swap, suppress stall-watchdog re-resolves for this long so the merge's
         * legitimate re-buffer can settle instead of being refreshed away (German↔English flapping). */
        private const val DUB_SWAP_STALL_GRACE_MS = 20_000L
        /** Buffering-stall watchdog threshold for live (buffers more by nature). */
        private const val STALL_WATCHDOG_LIVE_MS = 45_000L

        /** Delay before unlocking orientation after reaching target (allows stabilization) */
        private const val ORIENTATION_UNLOCK_DELAY_MS = 500L
        /** Fallback timeout to unlock orientation if config change doesn't fire.
         *  Set to 3s to accommodate slow devices/TVs where rotation animation takes longer. */
        private const val ORIENTATION_UNLOCK_FALLBACK_MS = 3000L
    }
}

private const val CONTROLS_TIMEOUT_MS = 5000

/** The expanded player's collapse on scroll (none in the mini window); the layout XML sets the same. */
private const val COLLAPSE_SCROLL_FLAGS =
    com.google.android.material.appbar.AppBarLayout.LayoutParams.SCROLL_FLAG_SCROLL or
        com.google.android.material.appbar.AppBarLayout.LayoutParams.SCROLL_FLAG_EXIT_UNTIL_COLLAPSED or
        com.google.android.material.appbar.AppBarLayout.LayoutParams.SCROLL_FLAG_SNAP

/**
 * Remote: a D-pad press that reaches PlayerView while its controls aren't fully shown is spent on showing them. Over a
 * panel with no button the video itself holds focus, so the first Up never reached Fullscreen. [pinned] keeps the
 * controls (and the top bar that follows them) shown meanwhile, so the press goes on to focus search.
 */
internal fun PlayerView.pinControls(pinned: Boolean) {
    val timeout = if (pinned) 0 else CONTROLS_TIMEOUT_MS
    // Only on a change: Media3 re-shows visible controls on every set, which would restart their hide timer each update.
    if (controllerShowTimeoutMs != timeout) controllerShowTimeoutMs = timeout
    // Media3 eats D-pad presses until the controls are fully shown: no slide-in, so an immediate Up is not lost.
    setControllerAnimationEnabled(!pinned)
    if (pinned) showController()
}

/**
 * From the controller visibility listener. Pinning can't stop a slide-out already running (Media3 has no public cancel,
 * and its end hides the controls), so pinned controls that hide are shown again at once.
 */
internal fun PlayerView.keepPinned(visibility: Int) {
    if (visibility != View.VISIBLE && controllerShowTimeoutMs == 0) showController()  // a timeout of 0 is only ever pinned
}

/** The screen stays on while a video plays or stalls to play on (a rebuffer), not when paused, ended or failed. */
internal fun keepsScreenOn(playWhenReady: Boolean, playbackState: Int) =
    playWhenReady && (playbackState == Player.STATE_BUFFERING || playbackState == Player.STATE_READY)

/**
 * The video's shape for the floating window, 16:9 when unknown. Clamped to what the system takes (2.39:1 either way): it
 * throws for a wider film or a taller video, and the params are set as soon as one plays.
 */
internal fun pictureInPictureRatio(width: Int, height: Int): android.util.Rational {
    if (width <= 0 || height <= 0) return android.util.Rational(16, 9)
    val ratio = width.toFloat() / height
    return when {
        ratio > 2.39f -> android.util.Rational(239, 100)
        ratio < 1 / 2.39f -> android.util.Rational(100, 239)
        else -> android.util.Rational(width, height)
    }
}
