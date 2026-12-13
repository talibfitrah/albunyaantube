package com.albunyaan.tube.ui.shorts

import android.content.Context
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.exoplayer.ExoPlayer
import com.albunyaan.tube.data.channel.ChannelDetailRepository
import com.albunyaan.tube.data.channel.ChannelHeader
import com.albunyaan.tube.data.local.FavoritesRepository
import com.albunyaan.tube.data.shorts.ShortsFeedRepository
import com.albunyaan.tube.data.shorts.ShortsItem
import com.albunyaan.tube.player.QualityTrackSelector
import dagger.assisted.Assisted
import dagger.assisted.AssistedFactory
import dagger.assisted.AssistedInject
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex

/**
 * ViewModel for the custom shorts player.
 *
 * Holds the list of [ShortsItem]s, exposes the current page index, and delegates
 * like actions to the [FavoritesRepository].
 *
 * From a channel's Shorts tab (channelQueue), the tapped Short and the channel's older ones; from Me (meQueue), the
 * tapped Short and the Me feed's Shorts after it, across channels. Channel items come from
 * [ShortsFeedRepository.loadChannelShortsPage] and are decorated once with [ChannelDetailRepository.getChannelHeader].
 * A Short opened outside both queues plays alone.
 *
 * Transient playback / load failures are emitted via [events] as one-shot
 * [LoadEvent]s (a [SharedFlow]). This avoids the "can't emit same value twice"
 * and "fragment must clear the state" foot-guns of StateFlow<String?>.
 */
class ShortsPlayerViewModel @AssistedInject constructor(
    @ApplicationContext context: Context,
    private val feed: ShortsFeedRepository,
    private val favorites: FavoritesRepository,
    private val channelDetailRepo: ChannelDetailRepository,
    @javax.inject.Named("real") private val contentService: com.albunyaan.tube.data.source.ContentService,
    private val bufferPolicy: com.albunyaan.tube.player.AdaptiveBufferPolicy,
    private val featureFlags: com.albunyaan.tube.player.PlaybackFeatureFlags,
    private val neverFreezeTrackSelectionFactory: com.albunyaan.tube.player.NeverFreezeTrackSelectionFactory,
    private val coldStartQualityChooser: com.albunyaan.tube.player.ColdStartQualityChooser,
    @Assisted("initialShortId") private val initialShortId: String?,
    @Assisted("channelId") private val channelId: String?,
    @Assisted("initialShortTitle") private val initialShortTitle: String? = null,
    @Assisted("initialChannelName") private val initialChannelName: String? = null,
    @Assisted("initialThumbnailUrl") private val initialThumbnailUrl: String? = null,
    @Assisted("initialChannelAvatarUrl") private val initialChannelAvatarUrl: String? = null,
    @Assisted("initialDurationSeconds") private val initialDurationSeconds: Int = 0,
    /** Opened from the channel's Shorts tab: the channel's older Shorts follow the tapped one (swipe on). */
    @Assisted("channelQueue") private val channelQueue: Boolean = false,
    /**
     * Opened from Me: its Shorts as shown, each with its own channel
     * ([com.albunyaan.tube.data.shorts.ShortsQueueHandover]).
     */
    @Assisted("meQueue") private val meQueue: List<ShortsItem> = emptyList(),
) : ViewModel() {

    /**
     * ExoPlayer owned by the ViewModel so it survives configuration changes
     * (e.g. rotation) and is released exactly once in [onCleared]. The fragment
     * attaches/detaches this player from PlayerViews via PlayerBinder.
     *
     * Mirrors the main PlayerFragment's setup so shorts get the same buffering
     * behaviour: AdaptiveBufferPolicy sizes buffers by device memory class
     * (smaller on low-end, larger on high-end) — substantially reducing
     * stalls on weak networks. Decoder fallback + audio-becoming-noisy +
     * NETWORK wake-mode mirror PlayerFragment.kt setupPlayer().
     */
    /** Track selector kept at class scope so the kebab quality picker can call
     *  applyQualityConstraint / clear after the player is built. Initialised
     *  lazily alongside [player]. */
    private lateinit var trackSelector: QualityTrackSelector

    /** User-applied quality cap (height in px). 0 = AUTO (no cap). Surfaced
     *  to the kebab picker so it pre-checks the active row. */
    private var userQualityCapHeight: Int = 0

    val player: ExoPlayer by lazy {
        // LegacySubtitleRenderersFactory re-enables legacy TTML/VTT decoding
        // on the TextRenderer; required because Media3 1.10 disables it by
        // default and our side-loaded subtitle pipeline needs it (see the
        // factory's KDoc).
        val renderersFactory = com.albunyaan.tube.player.LegacySubtitleRenderersFactory(context)
            .setEnableDecoderFallback(true)
        val selector = if (featureFlags.isNeverFreezeAbrEnabled) {
            QualityTrackSelector(context, neverFreezeTrackSelectionFactory.create())
        } else {
            QualityTrackSelector.createForDiscreteQualities(context)
        }
        trackSelector = selector
        // Bound ABR on cellular so shorts don't stall on weak networks (no-op on WiFi).
        val ceiling = runCatching { coldStartQualityChooser.chooseCeiling(context) }.getOrNull()
        selector.applyNetworkCeiling(ceiling?.maxHeight, ceiling?.maxBitrateBps)
        ExoPlayer.Builder(context, renderersFactory)
            .setLoadControl(bufferPolicy.buildLoadControl())
            .setTrackSelector(selector)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(androidx.media3.common.C.WAKE_MODE_NETWORK)
            .build()
    }

    /**
     * Apply a user-selected quality cap to the active player track selector.
     * `heightPx == 0` clears the cap (auto / ABR-driven).
     *
     * Uses CAP so the player picks the highest track ≤ heightPx and ABR can
     * step down on network congestion. CAP doesn't lock the rendition, so a
     * stall won't get stuck at the picked height — useful for shorts which
     * loop and would otherwise drain battery on a single buffering rendition.
     */
    fun applyQualityCap(heightPx: Int) {
        // Touch player so trackSelector is initialised even if caller hits
        // this before the first playback.
        player
        if (heightPx <= 0) {
            userQualityCapHeight = 0
            // AUTO: honor the active network ceiling (cellular) instead of clearing to MAX,
            // which would let ABR climb back into a stall on weak networks.
            trackSelector.selectAutoQuality()
        } else {
            userQualityCapHeight = heightPx
            trackSelector.applyQualityConstraint(
                heightPx,
                com.albunyaan.tube.data.extractor.QualityConstraintMode.CAP
            )
        }
    }

    /** Currently applied user quality cap; 0 means AUTO. */
    fun getUserQualityCap(): Int = userQualityCapHeight

    /**
     * Standard quality ladder for the kebab picker. Hard-coded list (highest →
     * lowest) so the dialog renders even before the resolved-streams metadata
     * lands. Heights that the active stream doesn't actually publish are still
     * harmless — CAP just picks the next-lower available track.
     *
     * Known limitation (tracked follow-up): for a single-progressive-track short
     * (a short whose adaptive build isn't available, or an
     * MPD-gen failure) the track selector has only one rendition, so a pick is a
     * silent no-op — unlike the main player, this picker isn't gated on
     * adaptive-ness because the ViewModel doesn't hold the binder's resolved
     * streams / adaptive state to gate it. Acceptable for the rare fallback path.
     */
    fun getQualityOptions(): List<Pair<Int, String>> = listOf(
        2160 to "2160p",
        1440 to "1440p",
        1080 to "1080p",
        720 to "720p",
        480 to "480p",
        360 to "360p",
        240 to "240p",
        144 to "144p",
    )

    /** Channel mode: the tapped Short was found in the channel's pages, so the pages after it follow it. */
    private var anchorFound = false

    private val _items = MutableStateFlow<List<ShortsItem>>(emptyList())
    val items: StateFlow<List<ShortsItem>> = _items.asStateFlow()

    private val _events = MutableSharedFlow<LoadEvent>(
        extraBufferCapacity = 4,
        onBufferOverflow = BufferOverflow.DROP_OLDEST
    )
    val events: SharedFlow<LoadEvent> = _events.asSharedFlow()

    private var nextCursor: String? = null
    /** No more pages to load. */
    var exhausted = false
        private set
    private var cachedChannelHeader: ChannelHeader? = null

    /**
     * Serializes [loadNextPage] to prevent a concurrent double-fetch when two
     * [onPageChanged] calls race past the pre-launch check. tryLock() returns
     * false immediately if a load is already in flight, so the second call
     * is dropped (next prefetch trigger will try again on the new cursor).
     */
    private val loadMutex = Mutex()

    init {
        if (!seedMeQueue()) {
            seedInitialShortIfAvailable()
            loadNextPage()
        }
    }

    /**
     * Me: the tapped Short leads and the Me feed's Shorts after it follow, as a channel's older ones do; nothing to
     * page. Not in the list (the handover lost after process death): false, and it plays alone as before.
     */
    private fun seedMeQueue(): Boolean {
        val at = meQueue.indexOfFirst { it.id == initialShortId }
        if (at < 0) return false
        _items.value = meQueue.drop(at)
        exhausted = true
        return true
    }

    /** The page on screen, so Back from a Short's channel lands on it again (the fragment's pager is new). */
    var currentIndex = 0
        private set

    fun onPageChanged(index: Int) {
        currentIndex = index
        if (!exhausted && index >= _items.value.size - PREFETCH_THRESHOLD) {
            loadNextPage()
        }
    }

    /**
     * A Short with no title, duration or channel name (seeded by id alone, or a feed row without a channel) takes them
     * from its resolved stream. The resolve carries no thumbnail.
     */
    fun onStreamResolved(videoId: String, resolved: com.albunyaan.tube.data.extractor.ResolvedStreams) {
        _items.value = _items.value.map {
            if (it.id != videoId) it
            else it.copy(
                title = it.title.ifBlank { resolved.title.orEmpty() },
                durationSeconds = it.durationSeconds.takeIf { d -> d > 0 } ?: resolved.durationSeconds ?: 0,
                channelName = it.channelName.ifBlank { resolved.uploaderName.orEmpty() },
            )
        }
        nameApprovedUploader(videoId, resolved)
    }

    /**
     * A Short opened with no channel (from any list, a deep link) names its uploader only once the registry approved
     * it, as the regular player does (owner ruling 2026-12-12; isInApprovedRegistry fails closed). The channel row
     * needs the channel id, so an unapproved uploader stays unnamed.
     */
    private fun nameApprovedUploader(videoId: String, resolved: com.albunyaan.tube.data.extractor.ResolvedStreams) {
        val uploader = resolved.uploaderChannelId ?: return
        if (_items.value.none { it.id == videoId && it.channelId.isBlank() }) return
        viewModelScope.launch {
            if (!contentService.isInApprovedRegistry(com.albunyaan.tube.data.source.AvailabilityCheckType.CHANNEL, uploader)) return@launch
            _items.value = _items.value.map {
                if (it.id != videoId || it.channelId.isNotBlank()) it
                else it.copy(channelId = uploader, channelName = resolved.uploaderName ?: it.channelName)
            }
        }
    }

    /**
     * Likes or unlikes the Short. Adding one whose title or channel name is not known yet (its stream has not resolved)
     * is refused with [LoadEvent.NotReady]: the server rejects such a favourite (PutFavoriteRequest @NotBlank).
     * Removing one always goes through.
     */
    fun toggleLike(index: Int) {
        val item = _items.value.getOrNull(index) ?: return
        viewModelScope.launch {
            if ((item.title.isBlank() || item.channelName.isBlank()) && !favorites.isFavoriteOnce(item.id)) {
                _events.tryEmit(LoadEvent.NotReady)
                return@launch
            }
            favorites.toggleFavorite(
                item.id,
                item.title,
                item.channelName,
                item.thumbnailUrl,
                item.durationSeconds
            )
        }
    }

    fun isLikedFlow(videoId: String): Flow<Boolean> = favorites.isFavorite(videoId)

    /**
     * Signals a playback error for the given page. The fragment collects
     * [events] and advances the pager by one when it observes a
     * [LoadEvent.SkipCurrent] carrying the offending short id.
     */
    fun onPlaybackError(index: Int) {
        val id = _items.value.getOrNull(index)?.id ?: return
        _events.tryEmit(LoadEvent.SkipCurrent(id))
    }

    private fun loadNextPage() {
        if (exhausted) return
        viewModelScope.launch {
            var anchoredNow = false
            // tryLock serializes concurrent callers — the second caller
            // observes a locked mutex and bails out immediately. This replaces
            // the prior `loading` boolean which had a check/set race.
            if (!loadMutex.tryLock()) return@launch
            try {
                if (exhausted) return@launch
                runCatching {
                    val header = ensureChannelHeader()
                    // A Short opened with no queue (Me, its queue lost to process death; a deep link): nothing follows
                    // it, so a failed one shows its error instead of skipping to another Short. With or without a
                    // channel: a saved playlist's Short has none (MeFeedVideo.toShortsItem).
                    if (initialShortId != null && !channelQueue) {
                        playAlone(header)
                        exhausted = true
                        return@runCatching
                    }
                    // Every route passes a Short or a channel (the global feed this once fell back to is gone).
                    if (channelId == null) {
                        exhausted = true
                        return@runCatching
                    }
                    var page = feed.loadChannelShortsPage(channelId, nextCursor)
                    var incoming = page.items
                    // A channel's Shorts run newest to oldest, like its tab: the tapped Short leads, the older ones
                    // follow, the newer ones before it go. Not found in the first pages: it plays alone, never another.
                    if (channelQueue && initialShortId != null && !anchorFound) {
                        var searched = 1
                        var at = page.items.indexOfFirst { it.id == initialShortId }
                        while (at < 0 && searched < MAX_ANCHOR_SEARCH_PAGES) {
                            page = feed.loadChannelShortsPage(channelId, page.nextCursor ?: break)
                            searched++
                            at = page.items.indexOfFirst { it.id == initialShortId }
                        }
                        if (at < 0) {
                            playAlone(header)
                            exhausted = true
                            return@runCatching
                        }
                        anchorFound = true
                        anchoredNow = true
                        incoming = page.items.drop(at)
                    }
                    val decorated = if (header != null) {
                        incoming.map { it.withChannelHeader(header) }
                    } else {
                        incoming
                    }
                    _items.value = appendDistinct(_items.value, decorated)
                    nextCursor = page.nextCursor
                    exhausted = page.nextCursor == null
                }.onFailure {
                    // runCatching catches CancellationException too — rethrow so
                    // user-initiated cancellation (fragment destroyed, VM cleared)
                    // doesn't surface a misleading "Job was cancelled" toast.
                    if (it is CancellationException) throw it
                    // A channel Short not found yet: play it alone (by id), not an empty pager and a "No shorts" toast.
                    // Not exhausted, so the next page selection searches again.
                    if (channelQueue && !anchorFound && _items.value.isEmpty()) {
                        playAlone(cachedChannelHeader)
                        if (_items.value.isNotEmpty()) return@onFailure
                    }
                    _events.tryEmit(LoadEvent.LoadError(it.message ?: "load failed"))
                }
            } finally {
                loadMutex.unlock()
            }
            // The pager sits on the tapped Short (index 0) and selects no page again until a swipe: a short tail after
            // it must load the next page now, or the swipe has nowhere to go.
            if (anchoredNow) onPageChanged(0)
        }
    }

    private suspend fun ensureChannelHeader(): ChannelHeader? {
        val id = channelId ?: return null
        cachedChannelHeader?.let { return it }
        val header = try {
            channelDetailRepo.getChannelHeader(id)
        } catch (ce: kotlinx.coroutines.CancellationException) {
            throw ce
        } catch (_: Exception) {
            return null
        }
        cachedChannelHeader = header
        // Retroactively decorate items that were loaded before the header
        // resolved (e.g. header failed on page 1 and succeeded on page 2).
        // Without this, page-1 items would keep blank channelName forever.
        val current = _items.value
        if (current.any { it.channelName.isBlank() || it.channelAvatarUrl.isNullOrBlank() || it.channelId.isBlank() }) {
            _items.value = current.map { item ->
                if (item.channelName.isBlank() || item.channelAvatarUrl.isNullOrBlank() || item.channelId.isBlank()) {
                    item.withChannelHeader(header)
                } else {
                    item
                }
            }
        }
        return header
    }

    /** Nothing follows the tapped Short and nothing fetched it: seed it even without a title, never an empty pager. */
    private fun playAlone(header: ChannelHeader?) {
        if (_items.value.isNotEmpty()) return
        seedInitialShortIfAvailable(allowBlankTitle = true)
        if (header != null) _items.value = _items.value.map { it.withChannelHeader(header) }
    }

    /**
     * A blank title only where nothing else would show the Short ([playAlone]); a fetched row ([appendDistinct]) or the
     * resolved stream ([onStreamResolved]) fills it in later.
     */
    private fun seedInitialShortIfAvailable(allowBlankTitle: Boolean = false) {
        val id = initialShortId?.takeIf { it.isNotBlank() } ?: return
        val title = initialShortTitle?.takeIf { it.isNotBlank() } ?: if (allowBlankTitle) "" else return
        _items.value = listOf(
            ShortsItem(
                id = id,
                title = title,
                channelId = channelId.orEmpty(),
                channelName = initialChannelName.orEmpty(),
                channelAvatarUrl = initialChannelAvatarUrl,
                thumbnailUrl = initialThumbnailUrl,
                durationSeconds = initialDurationSeconds.coerceAtLeast(0),
            )
        )
    }

    override fun onCleared() {
        player.release()
        super.onCleared()
    }

    private fun ShortsItem.withChannelHeader(header: ChannelHeader): ShortsItem {
        val resolvedChannelId = header.id.ifBlank { this@ShortsPlayerViewModel.channelId ?: "" }
        return copy(
            channelId = resolvedChannelId,
            channelName = header.title.ifBlank { channelName },
            channelAvatarUrl = header.avatarUrl ?: channelAvatarUrl
        )
    }

    private fun appendDistinct(current: List<ShortsItem>, incoming: List<ShortsItem>): List<ShortsItem> {
        if (incoming.isEmpty()) return current
        // A Short seeded by id alone (no title) takes its fetched row's metadata, in place.
        val fetched = incoming.associateBy { it.id }
        val filled = current.map { c ->
            val f = fetched[c.id]?.takeIf { c.title.isBlank() } ?: return@map c
            c.copy(title = f.title, thumbnailUrl = f.thumbnailUrl ?: c.thumbnailUrl,
                durationSeconds = f.durationSeconds.takeIf { it > 0 } ?: c.durationSeconds)
        }
        val seen = current.asSequence().map { it.id }.toMutableSet()
        return filled + incoming.filter { seen.add(it.id) }
    }

    sealed interface LoadEvent {
        data class SkipCurrent(val shortId: String) : LoadEvent
        data class LoadError(val message: String) : LoadEvent
        /** A Like refused until the Short's title and channel are known. */
        data object NotReady : LoadEvent
    }

    @AssistedFactory
    interface Factory {
        fun create(
            @Assisted("initialShortId") initialShortId: String?,
            @Assisted("channelId") channelId: String?,
            @Assisted("initialShortTitle") initialShortTitle: String?,
            @Assisted("initialChannelName") initialChannelName: String?,
            @Assisted("initialThumbnailUrl") initialThumbnailUrl: String?,
            @Assisted("initialChannelAvatarUrl") initialChannelAvatarUrl: String?,
            @Assisted("initialDurationSeconds") initialDurationSeconds: Int,
            @Assisted("channelQueue") channelQueue: Boolean,
            @Assisted("meQueue") meQueue: List<ShortsItem>,
        ): ShortsPlayerViewModel
    }

    companion object {
        private const val PREFETCH_THRESHOLD = 3
        private const val MAX_ANCHOR_SEARCH_PAGES = 5
    }
}
