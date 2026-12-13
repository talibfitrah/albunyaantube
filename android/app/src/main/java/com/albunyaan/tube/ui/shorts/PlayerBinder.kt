package com.albunyaan.tube.ui.shorts

import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
// (Player import retained for REPEAT_MODE_ONE constant)
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.ui.PlayerView
import com.albunyaan.tube.R
import com.albunyaan.tube.data.extractor.AudioTrack
import com.albunyaan.tube.data.extractor.AudioTrackKind
import com.albunyaan.tube.data.extractor.AudioTrackSource
import com.albunyaan.tube.data.extractor.ResolvedStreams
import com.albunyaan.tube.data.extractor.VideoTrack
import com.albunyaan.tube.download.DownloadEntry
import com.albunyaan.tube.download.DownloadRequest
import com.albunyaan.tube.player.PlayerRepository
import com.albunyaan.tube.player.applyCaptionStyle
import com.albunyaan.tube.player.captionLineFractionForClearance
import com.albunyaan.tube.player.normalizeSubtitleCue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicInteger

/**
 * Encapsulates rebinding a shared [Player] instance to the currently visible
 * [PlayerView] and resolving + setting a fresh [MediaSource] for the selected
 * shorts video. The binder owns the "detach previous view, attach new view,
 * rebuild source, prepare, play" lifecycle — ShortsPlayerFragment only calls
 * [bind] on page change.
 *
 * Stream resolution uses [PlayerRepository.resolveStreams]. Shorts first try the
 * same lean [com.albunyaan.tube.player.DashSourceBuilder] as the regular player.
 * Progressive playback is only a fallback, and that fallback uses the configured
 * Cronet/cache transport instead of a plain uncached HTTP stack.
 *
 * Resolution failures are exposed via [failureEvents] so the fragment can call
 * `vm.onPlaybackError(index)` without the binder holding a reference to the VM.
 *
 * ### Rapid-swipe race protection
 *
 * [bind] is safe to call repeatedly in quick succession: each call cancels the
 * previous in-flight resolve + apply job and bumps a monotonically-increasing
 * [generation] counter. Stale resolutions that finish after a newer bind check
 * their captured generation against the current value and drop the result
 * before touching the player, so a slow resolve of video A can never play its
 * source on top of a subsequent bind to video B.
 */
class PlayerBinder private constructor(
    private val player: ExoPlayer?,
    private val playerRepository: PlayerRepository,
    /**
     * Lean single-path builder that turns [ResolvedStreams] into a
     * [MediaSource]. It picks exactly one source (local multi-rep DASH,
     * server DASH, HLS, or progressive) per build; shorts play highest-quality
     * by default via the local DASH/ABR path, and the binder's own progressive
     * fallback covers the cases where [build] returns null.
     * Null in the test-only constructor path.
     */
    private val dashSourceBuilder: com.albunyaan.tube.player.DashSourceBuilder?,
    /**
     * Thin seam over the player mutations we perform from the resolve
     * coroutine. Production binds directly to the real ExoPlayer; tests
     * substitute a fake so we can assert apply-ordering without constructing
     * a real Media3 instance (ExoPlayer's static init pulls in Android
     * framework state that's awkward in JVM unit tests).
     */
    private val playerOps: PlayerOps,
    /**
     * Attach strategy: production assigns the shared [ExoPlayer] to the
     * supplied [PlayerView]. Tests inject a no-op so PlayerView's Android
     * superclass chain doesn't need to be loaded.
     */
    private val attach: PlayerViewAttach,
    /**
     * UA-correct, cache-wrapped transport for the progressive fallback. The factory's
     * User-Agent is matched to the extraction client that minted the URLs
     * ([SegmentDataSourceFactoryProvider.forStreams]), avoiding client/UA-mismatch 403s on
     * iOS-minted streams. Non-null in production; tests pass a Mockito mock since the JVM
     * unit-test path does not exercise progressive fallback.
     */
    private val dataSourceFactoryProvider: com.albunyaan.tube.player.SegmentDataSourceFactoryProvider,
    private val mpdRegistry: com.albunyaan.tube.player.SyntheticDashMpdRegistry? = null,
    private val featureFlags: com.albunyaan.tube.player.PlaybackFeatureFlags? = null,
    private val isOnline: () -> Boolean = { true },
    /** A completed saved copy of a video id whose file is on disk, or null (DownloadRepository.savedCopyOf, once listed). */
    private val savedCopy: suspend (String) -> DownloadEntry? = { null },
    /** The stream gates a saved copy passes online ([com.albunyaan.tube.download.savedCopyHidden]). */
    private val savedCopyHidden: suspend (DownloadRequest) -> Boolean = { false },
) {

    /** Production constructor — wires the real ExoPlayer-backed ops. */
    constructor(
        player: ExoPlayer,
        playerRepository: PlayerRepository,
        dashSourceBuilder: com.albunyaan.tube.player.DashSourceBuilder,
        dataSourceFactoryProvider: com.albunyaan.tube.player.SegmentDataSourceFactoryProvider,
        mpdRegistry: com.albunyaan.tube.player.SyntheticDashMpdRegistry? = null,
        featureFlags: com.albunyaan.tube.player.PlaybackFeatureFlags? = null,
        isOnline: () -> Boolean = { true },
        savedCopy: suspend (String) -> DownloadEntry? = { null },
        savedCopyHidden: suspend (DownloadRequest) -> Boolean = { false },
    ) : this(
        player = player,
        playerRepository = playerRepository,
        dashSourceBuilder = dashSourceBuilder,
        playerOps = ExoPlayerOps(player),
        attach = PlayerViewAttach { view, attached ->
            if (attached) view.player = player else view.player = null
        },
        dataSourceFactoryProvider = dataSourceFactoryProvider,
        mpdRegistry = mpdRegistry,
        featureFlags = featureFlags,
        isOnline = isOnline,
        savedCopy = savedCopy,
        savedCopyHidden = savedCopyHidden,
    )

    /** Test-only constructor — fully decoupled from ExoPlayer / PlayerView. */
    internal constructor(
        playerRepository: PlayerRepository,
        ops: PlayerOps,
        attach: PlayerViewAttach,
        dataSourceFactoryProvider: com.albunyaan.tube.player.SegmentDataSourceFactoryProvider,
        isOnline: () -> Boolean = { true },
        savedCopy: suspend (String) -> DownloadEntry? = { null },
        savedCopyHidden: suspend (DownloadRequest) -> Boolean = { false },
    ) : this(
        null, playerRepository, null, ops, attach, dataSourceFactoryProvider,
        isOnline = isOnline, savedCopy = savedCopy, savedCopyHidden = savedCopyHidden,
    )

    /**
     * Minimal surface of player mutations needed for testing the rapid-swipe
     * race. Keeps PlayerBinder free of direct ExoPlayer calls in the apply
     * path so tests can verify ordering with a plain fake. Also exposes
     * [getPlayWhenReady] so togglePlayPause can flip state without reaching
     * through to the real player.
     */
    internal interface PlayerOps {
        fun stop()
        fun clearMediaItems()
        fun setMediaSource(source: MediaSource)
        fun setRepeatModeOne()
        fun prepare()
        fun setPlayWhenReady(value: Boolean)
        fun getPlayWhenReady(): Boolean
        /** Current playback position in ms (0 if unknown). Default 0 for test fakes. */
        fun getCurrentPosition(): Long = 0L
        /** Seek to the given position. Default no-op for test fakes that don't care. */
        fun seekTo(positionMs: Long) {}
    }

    /** Attach strategy — binds or unbinds the shared player from a PlayerView. */
    internal fun interface PlayerViewAttach {
        fun attach(view: PlayerView, attached: Boolean)
    }

    private class ExoPlayerOps(private val player: ExoPlayer) : PlayerOps {
        override fun stop() = player.stop()
        override fun clearMediaItems() = player.clearMediaItems()
        override fun setMediaSource(source: MediaSource) = player.setMediaSource(source)
        override fun setRepeatModeOne() { player.repeatMode = Player.REPEAT_MODE_ONE }
        override fun prepare() = player.prepare()
        override fun setPlayWhenReady(value: Boolean) { player.playWhenReady = value }
        override fun getPlayWhenReady(): Boolean = player.playWhenReady
        override fun getCurrentPosition(): Long = player.currentPosition
        override fun seekTo(positionMs: Long) { player.seekTo(positionMs) }
    }

    private var boundView: PlayerView? = null
    @Volatile private var ttlWatcher: com.albunyaan.tube.player.MpdTtlWatcher? = null

    /**
     * Force captions to land at the bottom of the frame regardless of the
     * cue's embedded `line` / `lineAnchor`. YouTube TTML — auto-gen tracks
     * especially — frequently uses `tts:displayAlign="before"` (top), and
     * `SubtitleView` is `final` so we can't subclass to ignore positioning.
     *
     * Listener-order is the load-bearing detail: PlayerView's internal
     * listener (added when `view.player = player` runs in `attach`) calls
     * `setCues` synchronously with the original positions. We need our
     * `setCues` to fire AFTER it so the bottom override wins. Listeners
     * fire in registration order, so we re-add this listener at the end of
     * each `bind` to push it to the back of the queue. Synchronous setCues
     * (no `View.post`) keeps the rewrite in the same frame as PlayerView's
     * call — without the round trip to the message loop, users never see
     * the unmodified top placement.
     */
    private val cueRewriteListener = object : Player.Listener {
        override fun onCues(cueGroup: androidx.media3.common.text.CueGroup) {
            val subView = boundView?.subtitleView ?: return
            // Shorts fills the whole frame, but the time-bar + channel/title
            // overlay are raised by bottom_nav_height. Reserve that nav+title band
            // below the caption (scaled to the measured view height) so it never
            // hides behind them — unlike the 16:9 player, which has no such band.
            val clearancePx = subView.resources
                .getDimensionPixelSize(R.dimen.shorts_caption_bottom_clearance)
            val lineFraction = captionLineFractionForClearance(subView.height, clearancePx)
            subView.setCues(cueGroup.cues.map { normalizeSubtitleCue(it, lineFraction) })
        }
    }

    /**
     * Monotonically-increasing token identifying the "current" bind request.
     * Every [bind] call increments this; any coroutine that was started by a
     * previous bind compares its captured generation against [generation] and
     * aborts if stale. Guarded by [AtomicInteger] so reads/writes across
     * Dispatchers are safe.
     */
    private val generation = AtomicInteger(0)

    /**
     * Internal scope for bind coroutines. A [SupervisorJob] so one failing
     * bind doesn't cancel the scope, and [Dispatchers.Main.immediate] so the
     * [Player] mutations (which require the main thread) stay on-thread.
     */
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    /** The in-flight bind job — cancelled on the next [bind] or [release]. */
    private var bindJob: Job? = null

    /**
     * Set true after [cancelScope] / [release]. Once true, [bind] is a no-op
     * because [scope] is permanently dead — preventing silent failures where
     * a fragment caller mistakenly re-uses a torn-down binder.
     */
    @Volatile private var scopeCancelled: Boolean = false

    private val _failureEvents = MutableSharedFlow<String>(
        extraBufferCapacity = 4,
        onBufferOverflow = BufferOverflow.DROP_OLDEST
    )
    /** Emits the failing videoId when stream resolution throws or returns null. */
    val failureEvents: SharedFlow<String> = _failureEvents.asSharedFlow()

    private val _resolvedEvents = MutableSharedFlow<Pair<String, ResolvedStreams>>(
        replay = 1, // late collectors (fragment attaches after cached resolve) still see the last event
        extraBufferCapacity = 4,
        onBufferOverflow = BufferOverflow.DROP_OLDEST
    )
    /**
     * Emits `(videoId, resolvedStreams)` whenever stream resolution succeeds.
     * Used by the shorts fragment to decide whether to show the audio-language
     * rail button for the currently-playing short. Does not replay — callers
     * should also query [resolvedStreamsFor] at attach time.
     */
    val resolvedEvents: SharedFlow<Pair<String, ResolvedStreams>> = _resolvedEvents.asSharedFlow()

    /** Retained across bind calls so forceRefreshCurrent can re-use the same channel context. */
    @Volatile private var boundSourceChannelId: String? = null

    /** Exact currently bound short id. Do not infer this from cache recency. */
    @Volatile private var boundVideoId: String? = null

    /**
     * Detach the player from any previously bound PlayerView, attach it to
     * [target], then resolve and begin playback for [videoId].
     *
     * Non-suspending: self-serializes via an internal scope. Each call
     * cancels the prior in-flight bind and bumps a generation token, so late
     * resolutions from previous binds cannot mutate the player.
     *
     * On stream-resolution failure, emits to [failureEvents] (suppressed —
     * never throws) so the fragment can skip past the bad short.
     */
    fun bind(target: PlayerView, videoId: String, sourceChannelId: String? = null) {
        bindInternal(target, videoId, sourceChannelId, forceRefresh = false, resetPlayerBeforeResolve = true)
    }

    private fun bindInternal(
        target: PlayerView,
        videoId: String,
        sourceChannelId: String?,
        forceRefresh: Boolean,
        resetPlayerBeforeResolve: Boolean
    ) {
        // Early-return rather than throw if cancelScope has already run.
        // A late-arriving callback (e.g. ViewPager scroll posted on the main
        // queue during onDestroyView teardown) hitting this path is a benign
        // race, not a programmer error worth crashing the host activity over.
        if (scopeCancelled) {
            // Surface at WARN so production telemetry catches a real misuse
            // (e.g. a fragment that stores the binder reference and re-binds
            // after teardown). The expected late-callback path is benign but
            // we still want a signal — silent no-ops are debugging traps.
            android.util.Log.w(
                "PlayerBinder",
                "bind ignored after cancelScope (videoId=$videoId) — late-callback race or stale binder reuse"
            )
            return
        }
        val myGen = generation.incrementAndGet()
        savedCopyPlaying = null
        boundSourceChannelId = sourceChannelId
        boundVideoId = videoId

        // Cancel any in-flight resolve for the prior bind. The coroutine body
        // also checks myGen against generation as a second line of defence in
        // case the resolution network call completes between cancel() and the
        // player mutation (cancellation is cooperative).
        bindJob?.cancel()

        // Synchronously attach the PlayerView and stop current playback so the
        // previous short's audio/video doesn't bleed through while we resolve.
        if (boundView !== target) {
            boundView?.let { attach.attach(it, attached = false) }
            attach.attach(target, attached = true)
            boundView = target
            // Side-loaded captions: fixed readable text size + clean style.
            target.subtitleView?.applyCaptionStyle()
            // Re-register cueRewriteListener AFTER PlayerView's internal
            // listener (which was just added by `attach.attach(target, true)`
            // → `view.player = player`). Player.Listener#onCues fires in
            // registration order, so re-adding ours last guarantees our
            // bottom-anchor setCues is the final write per cue tick.
            player?.removeListener(cueRewriteListener)
            player?.addListener(cueRewriteListener)
        }
        if (resetPlayerBeforeResolve) {
            playerOps.stop()
            playerOps.clearMediaItems()
        }

        // Cancel the prior TTL watcher BEFORE launching the new resolve. The
        // watcher is otherwise only cancelled inside prepareAndPlay (after
        // setMediaSource) — if the prior coroutine is cancelled mid-resolve,
        // that cancellation line never runs and the stale watcher can fire
        // forceRefreshCurrent on top of the in-flight rebind.
        ttlWatcher?.cancel()
        ttlWatcher = null

        bindJob = scope.launch {
            prepareAndPlay(videoId, myGen, sourceChannelId, forceRefresh)
        }
    }

    /**
     * Caches the last successfully resolved streams per videoId so the download
     * button can show the quality picker immediately without re-resolving. The
     * map is bounded: we only keep the most recent [MAX_RESOLVED_CACHE] entries,
     * which in practice is "the currently playing short plus a prefetch buffer".
     */
    private val resolvedCache: LinkedHashMap<String, ResolvedStreams> =
        object : LinkedHashMap<String, ResolvedStreams>(8, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ResolvedStreams>?): Boolean =
                size > MAX_RESOLVED_CACHE
        }

    /**
     * Return the last successfully resolved streams for [videoId], or null if
     * no successful resolution has happened yet for this session.
     */
    fun resolvedStreamsFor(videoId: String): ResolvedStreams? =
        synchronized(resolvedCache) { resolvedCache[videoId] }

    /**
     * Once the user picks an audio language for a video, remember it here so
     * any subsequent re-resolve (URL expiry, rebuffer recovery, prefetch
     * refresh, etc.) keeps playing that language — otherwise the factory's
     * "max bitrate audio" rule can flip the user's ORIGINAL pick to a dubbed
     * track of equal bitrate on every reprepare.
     */
    private val stickyAudioLanguageByVideoId = mutableMapOf<String, String>()

    /** Record the user's preferred audio language for [videoId]. */
    fun rememberAudioLanguage(videoId: String, language: String?) {
        synchronized(stickyAudioLanguageByVideoId) {
            if (language.isNullOrBlank()) stickyAudioLanguageByVideoId.remove(videoId)
            else stickyAudioLanguageByVideoId[videoId] = language
        }
    }

    /** Return remembered audio language for [videoId], or null if user hasn't picked. */
    fun rememberedAudioLanguage(videoId: String): String? =
        synchronized(stickyAudioLanguageByVideoId) { stickyAudioLanguageByVideoId[videoId] }

    /**
     * Re-resolve the currently bound video with `forceRefresh=true` and
     * re-prepare the player. Used by the fragment's stall-watchdog when a
     * BUFFERING state has lasted longer than the threshold — typical cause
     * is an expired progressive URL.
     */
    fun forceRefreshCurrent(expectedVideoId: String? = null) {
        val view = boundView ?: return
        val currentVideoId = boundVideoId ?: return
        // Skip if the watchdog or TTL watcher was scheduled for a different
        // short (rapid swipe race). Without this, a stall on short A whose
        // 6s watchdog runnable fires after the user has swiped to B would
        // force-refresh B — wrong video, wasted extraction budget.
        if (expectedVideoId != null && expectedVideoId != currentVideoId) {
            android.util.Log.d(
                "PlayerBinder",
                "forceRefreshCurrent skipped: expected=$expectedVideoId, current=$currentVideoId"
            )
            return
        }
        bindInternal(
            view,
            currentVideoId,
            boundSourceChannelId,
            forceRefresh = true,
            resetPlayerBeforeResolve = false
        )
    }

    /** The Short bound to its saved file: as the regular player playing a download, nothing to download, no quality. */
    @Volatile private var savedCopyPlaying: String? = null

    fun playsSavedCopy(videoId: String): Boolean = savedCopyPlaying == videoId

    private suspend fun prepareAndPlay(
        videoId: String,
        myGen: Int,
        sourceChannelId: String?,
        forceRefresh: Boolean
    ) {
        // A saved Short plays its file, as the regular player's loadVideo/resolveDownload: online only past the stream
        // gates (a hidden one fails like an unavailable stream), offline ungated; an audio-only copy only offline. One
        // progressive source; DefaultDataSource reads file:.
        val online = isOnline()
        savedCopy(videoId)?.takeIf { !online || !it.request.audioOnly }?.let { copy ->
            val hidden = online && savedCopyHidden(copy.request)
            if (myGen != generation.get()) return
            if (hidden) {
                _failureEvents.tryEmit(videoId)
                return
            }
            val uri = java.io.File(checkNotNull(copy.filePath)).toURI().toString()
            // The copy's own title, channel and duration stand in for a resolve's; a local file has no tracks to pick.
            val local = ResolvedStreams(
                videoId, emptyList(), emptyList(), durationSeconds = copy.request.durationSeconds,
                title = copy.request.title, uploaderChannelId = copy.request.channelId, uploaderName = copy.request.channelName,
            )
            savedCopyPlaying = videoId
            _resolvedEvents.tryEmit(videoId to local)
            val factory = dataSourceFactoryProvider.forStreams(local)
            playerOps.setMediaSource(ProgressiveMediaSource.Factory(factory).createMediaSource(MediaItem.fromUri(uri)))
            playerOps.setRepeatModeOne()
            playerOps.prepare()
            playerOps.setPlayWhenReady(true)
            return
        }
        val initial: ResolvedStreams? = runCatching {
            playerRepository.resolveStreams(videoId, forceRefresh = forceRefresh, sourceChannelId = sourceChannelId)
        }.onFailure { error ->
            android.util.Log.w(
                "PlayerBinder",
                "resolveStreams failed for $videoId (forceRefresh=$forceRefresh): ${error.javaClass.simpleName} ${error.message}"
            )
        }.getOrNull()

        // Discard if a newer bind has superseded this one.
        if (myGen != generation.get()) return

        // Stale-URL guard (mirrors PlayerViewModel): the extractor cache can return
        // a progressive/synthetic stream up to 30 min old, but googlevideo segment
        // URLs expire sooner and 403 on the first chunk -> frozen first frame when a
        // page is (re)bound. If this wasn't already a forced refresh and the URLs look
        // expired, re-resolve fresh once. HLS/DASH carry their own refreshable
        // manifests, so the guard is scoped to progressive streams.
        val resolved: ResolvedStreams? =
            if (!forceRefresh && initial != null &&
                initial.hlsUrl == null && initial.dashUrl == null && initial.areUrlsExpired()
            ) {
                android.util.Log.d("PlayerBinder", "cached URLs expired for $videoId — re-resolving fresh")
                val fresh = runCatching {
                    playerRepository.resolveStreams(videoId, forceRefresh = true, sourceChannelId = sourceChannelId)
                }.getOrNull()
                if (myGen != generation.get()) return
                fresh ?: initial
            } else {
                initial
            }

        if (resolved == null) {
            _failureEvents.tryEmit(videoId)
            return
        }

        synchronized(resolvedCache) { resolvedCache[videoId] = resolved }
        _resolvedEvents.tryEmit(videoId to resolved)

        // Pin a default language on first resolve so subsequent re-resolves
        // (URL expiry, rebuffer recovery, prefetch warm-up) keep the same
        // audio. Without this the factory picks "max bitrate audio" each
        // time, which can flip between dub languages of equal bitrate
        // mid-stall — user-visible bug. Default = ORIGINAL track when
        // NewPipe marks one, else the first language.
        val stickyLang = rememberedAudioLanguage(videoId) ?: run {
            val default = resolved.audioTracks.firstOrNull { it.trackType == AudioTrackKind.ORIGINAL }
                ?.language
                ?: resolved.audioTracks.firstOrNull { !it.language.isNullOrBlank() }?.language
            if (!default.isNullOrBlank()) rememberAudioLanguage(videoId, default)
            default
        }
        val effectiveResolved = if (!stickyLang.isNullOrBlank()) {
            val stickyTracks = resolved.audioTracks.filter { it.language == stickyLang }
            if (stickyTracks.isNotEmpty()) resolved.copy(audioTracks = stickyTracks) else resolved
        } else resolved

        // Prefer the lean DashSourceBuilder — same single source-selection path
        // the main PlayerFragment uses. When it produces a source it is the
        // local DASH/ABR path (ExoPlayer's default track selector auto-picks
        // the highest quality that fits the bandwidth). Progressive is kept as
        // a safety net for resolve paths where the builder returns null.
        val built = tryDashBuild(effectiveResolved)
        val source = built?.source ?: buildProgressiveSource(effectiveResolved)
        if (source == null) {
            _failureEvents.tryEmit(videoId)
            return
        }

        // Final staleness gate — in case buildProgressiveSource or any prior
        // suspension point yielded and a newer bind arrived in the meantime.
        if (myGen != generation.get()) return

        playerOps.setMediaSource(source)
        playerOps.setRepeatModeOne()
        playerOps.prepare()
        playerOps.setPlayWhenReady(true)
        ttlWatcher?.cancel()
        ttlWatcher = null
        if (featureFlags?.isTtlWatcherEnabled == true &&
            mpdRegistry != null &&
            built?.decision is com.albunyaan.tube.player.SourceDecision.LocalDash) {
            ttlWatcher = com.albunyaan.tube.player.MpdTtlWatcher(
                videoId = videoId,
                registry = mpdRegistry,
                // expectedVideoId: the watcher firing at 90% TTL only refreshes
                // if this short is still bound — protects against late-firing
                // watchers from a video the user already swiped past.
                //
                // The refresh fires regardless of playWhenReady. A skip-when-
                // paused variant was considered to avoid a rare play-state
                // stomp race during resume, but MpdTtlWatcher is single-shot
                // so a skip leaves no later opportunity to refresh — a user
                // pausing through 90% TTL and resuming later would then get
                // a visible reactive 403 stall on the first segment.
                onRefreshNeeded = { forceRefreshCurrent(expectedVideoId = videoId) }
            ).also { it.start(scope) }
        }
    }

    private fun buildProgressiveSource(
        resolved: ResolvedStreams,
        qualityCapHeight: Int? = SHORTS_FALLBACK_STARTUP_MAX_HEIGHT
    ): MediaSource? {
        // UA-matched to the client that minted these URLs (NewPipe-iOS /
        // NewPipe-Android). Using a fixed Android UA here 403s on iOS-minted streams.
        val dataSourceFactory = dataSourceFactoryProvider.forStreams(resolved)

        // Prefer muxed (video+audio) progressive tracks. Pick a fast-start
        // quality first; shorts can upgrade through the adaptive path when it
        // is available, but fallback should not start at max bitrate.
        val muxed: VideoTrack? = chooseProgressiveTrack(
            tracks = resolved.videoTracks.filter { !it.isVideoOnly && !it.url.isNullOrBlank() },
            qualityCapHeight = qualityCapHeight
        )

        if (muxed != null) {
            return ProgressiveMediaSource.Factory(dataSourceFactory)
                .createMediaSource(MediaItem.fromUri(muxed.url))
        }

        val bestVideo: VideoTrack? = chooseProgressiveTrack(
            tracks = resolved.videoTracks.filter { !it.url.isNullOrBlank() },
            qualityCapHeight = qualityCapHeight
        )
        val bestAudio: AudioTrack? = resolved.audioTracks
            .filter { !it.url.isNullOrBlank() }
            .maxByOrNull { it.bitrate ?: 0 }

        if (bestVideo != null && bestAudio != null) {
            val videoSource = ProgressiveMediaSource.Factory(dataSourceFactory)
                .createMediaSource(MediaItem.fromUri(bestVideo.url))
            val audioSource = ProgressiveMediaSource.Factory(dataSourceFactory)
                .createMediaSource(MediaItem.fromUri(bestAudio.url))
            return MergingMediaSource(videoSource, audioSource)
        }

        if (bestVideo != null) {
            return ProgressiveMediaSource.Factory(dataSourceFactory)
                .createMediaSource(MediaItem.fromUri(bestVideo.url))
        }

        return null
    }

    /** Run the lean DashSourceBuilder for [resolved]; null on failure or when no builder is wired (tests). */
    private fun tryDashBuild(resolved: ResolvedStreams): com.albunyaan.tube.player.DashSourceBuilder.BuiltSource? =
        dashSourceBuilder?.let {
            runCatching { it.build(resolved) }
                .onFailure { error ->
                    android.util.Log.w(
                        "PlayerBinder",
                        "DashSourceBuilder.build failed for ${resolved.streamId}: ${error.javaClass.simpleName} ${error.message}"
                    )
                }
                .getOrNull()
        }

    private fun chooseProgressiveTrack(
        tracks: List<VideoTrack>,
        qualityCapHeight: Int?
    ): VideoTrack? {
        val playable = tracks.filter { !it.url.isNullOrBlank() }
        val highestQuality = compareBy<VideoTrack> { trackStartupSize(it) }.thenBy { it.bitrate ?: 0 }
        if (qualityCapHeight == null) {
            return playable.maxWithOrNull(highestQuality)
        }

        val capped = playable.filter { track -> trackStartupSize(track) in 1..qualityCapHeight }
        if (capped.isNotEmpty()) {
            return capped.maxWithOrNull(highestQuality)
        }

        return playable.minWithOrNull(
            compareBy<VideoTrack> { trackStartupSize(it).takeIf { size -> size > 0 } ?: Int.MAX_VALUE }
                .thenBy { it.bitrate ?: Int.MAX_VALUE }
        )
    }

    private fun trackStartupSize(track: VideoTrack): Int {
        val dimensions = listOfNotNull(track.width, track.height).filter { it > 0 }
        return dimensions.minOrNull() ?: track.height ?: 0
    }

    /**
     * Swap the audio track for the currently-bound video without tearing the
     * player down. Rebuilds the MediaSource with [chosen] as the sole audio
     * stream — the adaptive factory (or progressive fallback) merges it with
     * the current video path. Preserves playback position and play/pause
     * state so the short resumes exactly where the user was.
     *
     * Safe no-op if there is no cached resolved-streams entry for [videoId]
     * (e.g. called before the first successful resolve).
     */
    fun switchAudioTrack(videoId: String, chosen: AudioTrack) {
        // Staleness gate: the audio-language picker can resolve a result for short A
        // after the user has already swiped to short B (the picker stores the video id
        // at open time). Without this guard we'd swap A's media onto the SHARED player
        // that is now showing B. This method is synchronous up to setMediaSource, so a
        // single entry check fully closes the race. Mirrors bind()'s generation gate.
        if (videoId != boundVideoId) return
        val resolved = resolvedStreamsFor(videoId) ?: return
        // Pin the user's language choice so subsequent re-resolves keep the
        // same audio instead of letting the factory re-pick by bitrate.
        rememberAudioLanguage(videoId, chosen.language)
        // Playback uses ONLY the chosen track (no track-selector ambiguity). But for a web-dub pick the
        // CACHE must keep the VR-native "Original" so the picker can switch back — the Shorts picker reads
        // Original from resolvedStreamsFor() (dubs come from its own dubLanguagesByVideoId map), so caching
        // listOf(chosen) alone would drop Original. Non-dub switches keep the original behavior.
        val forPlayback = resolved.copy(audioTracks = listOf(chosen))
        val forCache = if (chosen.source == AudioTrackSource.WEB_DUB) {
            val vrNative = resolved.audioTracks.filter { it.source == AudioTrackSource.VR_NATIVE }
            resolved.copy(audioTracks = vrNative + chosen)
        } else {
            forPlayback
        }
        val position = playerOps.getCurrentPosition()
        val wasPlaying = playerOps.getPlayWhenReady()

        val built = tryDashBuild(forPlayback)
        // qualityCapHeight = null on the progressive fallback: a mid-watch audio
        // swap should keep full quality, not drop back to the startup cap.
        val source = built?.source ?: buildProgressiveSource(forPlayback, qualityCapHeight = null) ?: return

        // Source is ready — now abort any still-in-flight bind for this short so a resolve that
        // completes after this swap can't resume past its generation gate and re-setMediaSource
        // with the default audio. Done after the build so we never cancel-then-bail. Mirrors bind().
        generation.incrementAndGet()
        bindJob?.cancel()

        // Refresh cache so a subsequent download picker reflects the active
        // audio choice alongside the existing video tracks.
        synchronized(resolvedCache) { resolvedCache[videoId] = forCache }

        playerOps.setMediaSource(source)
        playerOps.setRepeatModeOne()
        playerOps.prepare()
        playerOps.seekTo(position)
        playerOps.setPlayWhenReady(wasPlaying)
    }

    /**
     * Switch the playback quality cap for the currently-bound video.
     * `capHeightPx == 0` (or negative) clears the cap (auto / ABR-driven).
     *
     * The lean [DashSourceBuilder.build] takes no quality cap, so a MANUAL cap
     * is honoured by rebuilding a progressive source whose single track is
     * chosen at the requested cap. A cleared cap (AUTO) routes through the
     * adaptive lean path (multi-rep DASH when eligible), letting the track
     * selector pick by bandwidth.
     *
     * Preserves position and playWhenReady so the short resumes exactly
     * where the user was. Safe no-op if there is no cached resolved-
     * streams entry for [videoId].
     */
    fun switchQuality(videoId: String, capHeightPx: Int) {
        // Staleness gate (same race as switchAudioTrack): a quality pick for short A
        // must not swap media onto the shared player once the user has swiped to B.
        if (videoId != boundVideoId) return
        val resolved = resolvedStreamsFor(videoId) ?: return
        val cap = capHeightPx.takeIf { it > 0 }
        val position = playerOps.getCurrentPosition()
        val wasPlaying = playerOps.getPlayWhenReady()

        // Honour the user's pinned (sticky) audio language. Without this filter
        // the source builders re-pick audio by max bitrate, reverting a
        // non-default dub the user explicitly chose via switchAudioTrack. Mirror
        // the bind path's sticky-language block.
        val stickyLang = rememberedAudioLanguage(videoId)
        val effectiveResolved = if (!stickyLang.isNullOrBlank()) {
            val stickyTracks = resolved.audioTracks.filter { it.language == stickyLang }
            if (stickyTracks.isNotEmpty()) resolved.copy(audioTracks = stickyTracks) else resolved
        } else resolved

        // The lean DashSourceBuilder.build() takes no quality cap, so a MANUAL
        // cap is honoured via the cap-aware progressive builder (it selects a
        // single track at the cap). A cleared cap (AUTO) routes through the
        // adaptive lean path, which lets the track selector pick by bandwidth.
        val built = if (cap == null) tryDashBuild(effectiveResolved) else null
        val source = built?.source ?: buildProgressiveSource(effectiveResolved, qualityCapHeight = cap) ?: return

        // Source is ready — now abort any still-in-flight bind (done after the build so we never
        // cancel-then-bail). Mirrors switchAudioTrack / bind.
        generation.incrementAndGet()
        bindJob?.cancel()

        playerOps.setMediaSource(source)
        playerOps.setRepeatModeOne()
        playerOps.prepare()
        playerOps.seekTo(position)
        playerOps.setPlayWhenReady(wasPlaying)
    }

    /** Flip between play and pause on a tap. */
    fun togglePlayPause() {
        playerOps.setPlayWhenReady(!playerOps.getPlayWhenReady())
    }

    /** True if playback is currently running. */
    fun isPlaying(): Boolean = playerOps.getPlayWhenReady()

    /**
     * Pause playback without releasing the player. Used for lifecycle
     * transitions (fragment backgrounded) so audio/video stop bleeding through
     * when the user isn't looking. Distinct from [togglePlayPause] which the
     * user triggers via the tap target.
     */
    fun pause() { playerOps.setPlayWhenReady(false) }

    /** Resume playback. Pair with [pause] on lifecycle return. */
    fun resume() { playerOps.setPlayWhenReady(true) }

    /** Detach the player from any bound PlayerView. Safe to call multiple times. */
    fun detach() {
        // Remove our cue listener from the VM-owned player (which outlives this
        // fragment). Without this, every fragment recreation — rotation,
        // multi-window resize, or theme change on the Shorts screen — leaks a
        // PlayerBinder + listener on the long-lived player. Symmetric with the
        // stallListener removal in ShortsPlayerFragment.onDestroyView. bind()
        // re-registers (removeListener + addListener) on the next bind, so this
        // is safe even if the binder is reused.
        player?.removeListener(cueRewriteListener)
        boundView?.let { attach.attach(it, attached = false) }
        boundView = null
    }

    /**
     * Cancel the internal coroutine scope without releasing the player.
     *
     * Use this from the fragment lifecycle (e.g. `onDestroyView`) when the
     * player itself is owned by another component (the ViewModel) that will
     * outlive the fragment. Cancelling the scope aborts any in-flight
     * [bind] resolution and prevents late-arriving resolutions from mutating
     * the player after the fragment view is gone.
     */
    fun cancelScope() {
        // Set the cancelled flag FIRST so any concurrent bind() call from a
        // posted runnable (e.g. on the same Main thread re-entering during
        // onDestroyView) trips the check at the top of bindInternal before
        // it can stomp the now-empty fields.
        scopeCancelled = true
        ttlWatcher?.cancel()
        ttlWatcher = null
        scope.cancel()
        bindJob = null
        boundVideoId = null
        boundSourceChannelId = null
    }


    companion object {
        /** Max number of resolved-stream entries kept for the download picker. */
        private const val MAX_RESOLVED_CACHE = 8

        /** Progressive fallback starts low for first frame speed, then adaptive can upgrade. */
        private const val SHORTS_FALLBACK_STARTUP_MAX_HEIGHT = 480
    }
}
