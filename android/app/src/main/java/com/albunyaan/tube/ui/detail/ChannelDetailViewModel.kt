package com.albunyaan.tube.ui.detail

import android.util.Log
import androidx.annotation.VisibleForTesting
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.albunyaan.tube.data.channel.ChannelDetailRepository
import com.albunyaan.tube.data.channel.ChannelHeader
import com.albunyaan.tube.data.channel.ChannelLiveStream
import com.albunyaan.tube.data.channel.ChannelPlaylist
import com.albunyaan.tube.data.channel.ChannelShort
import com.albunyaan.tube.data.channel.ChannelTab
import com.albunyaan.tube.data.channel.ChannelVideo
import com.albunyaan.tube.data.channel.ChannelVideosHandover
import com.albunyaan.tube.data.channel.Page
import com.albunyaan.tube.data.local.ChannelVideoCache
import com.albunyaan.tube.data.local.ChannelVideoCacheDao
import com.albunyaan.tube.data.source.AvailabilityCheckType
import com.albunyaan.tube.data.source.ContentService
import com.albunyaan.tube.data.source.Exclusions
import com.albunyaan.tube.player.StreamRequestTelemetry
import dagger.assisted.Assisted
import dagger.assisted.AssistedFactory
import dagger.assisted.AssistedInject
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Named
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * ViewModel for the Channel Detail screen.
 * Uses NewPipeExtractor directly via ChannelDetailRepository (no backend calls).
 *
 * Manages:
 * - Channel header state (loading, success, error)
 * - Per-tab paginated content states
 * - Rate limiting for pagination requests
 * - Selected tab persistence for state restoration
 */
@HiltViewModel(assistedFactory = ChannelDetailViewModel.Factory::class)
class ChannelDetailViewModel @AssistedInject constructor(
    private val repository: ChannelDetailRepository,
    private val telemetry: StreamRequestTelemetry,
    private val channelVideoCacheDao: ChannelVideoCacheDao,
    @Named("real") private val contentService: ContentService,
    private val exclusions: Exclusions,
    private val channelVideosHandover: ChannelVideosHandover,
    @Assisted private val channelId: String
) : ViewModel() {

    /**
     * Time provider for rate limiting. Defaults to system clock.
     * Exposed for testing to allow deterministic time control.
     */
    @VisibleForTesting
    internal var timeProvider: () -> Long = { System.currentTimeMillis() }

    /**
     * Test-only method to force inconsistent internal state for edge-case testing.
     * This clears the controller state (hasReachedEnd=true, nextPage=null).
     * When combined with ErrorAppend state containing a valid nextPage, tests the
     * restoration logic in loadNextPage that recovers from this inconsistency.
     */
    @VisibleForTesting
    internal fun forceInconsistentState(tab: ChannelTab) {
        paginationControllers[tab]?.apply {
            hasReachedEnd = true
            nextPage = null
        }
    }

    // Header state
    private val _headerState = MutableStateFlow<HeaderState>(HeaderState.Loading)
    val headerState: StateFlow<HeaderState> = _headerState.asStateFlow()

    // Tab-specific paginated states
    private val _videosState = MutableStateFlow<PaginatedState<ChannelVideo>>(PaginatedState.Idle)
    val videosState: StateFlow<PaginatedState<ChannelVideo>> = _videosState.asStateFlow()

    private val _liveState = MutableStateFlow<PaginatedState<ChannelLiveStream>>(PaginatedState.Idle)
    val liveState: StateFlow<PaginatedState<ChannelLiveStream>> = _liveState.asStateFlow()

    private val _shortsState = MutableStateFlow<PaginatedState<ChannelShort>>(PaginatedState.Idle)
    val shortsState: StateFlow<PaginatedState<ChannelShort>> = _shortsState.asStateFlow()

    private val _playlistsState = MutableStateFlow<PaginatedState<ChannelPlaylist>>(PaginatedState.Idle)
    val playlistsState: StateFlow<PaginatedState<ChannelPlaylist>> = _playlistsState.asStateFlow()

    // About tab reuses header state
    val aboutState: StateFlow<HeaderState> get() = headerState

    // Selected tab for state restoration
    private val _selectedTab = MutableStateFlow(0)
    val selectedTab: StateFlow<Int> = _selectedTab.asStateFlow()

    // Pagination controllers per tab
    private val paginationControllers = mutableMapOf<ChannelTab, TabPaginationController>()

    init {
        // Initialize pagination controllers
        ChannelTab.entries.forEach { tab ->
            paginationControllers[tab] = TabPaginationController()
        }
        // Fire header and the currently-selected tab's first page in
        // parallel. Sequencing them serialised the videos fetch behind
        // ~300-600 ms of channel-info HTTP latency on cold first-open.
        // The Videos tab's channel-tab fetch needs the same channel info,
        // which the repository fetches once for both (single-flight).
        // ensureTabLoaded() in loadHeader's success path is still safe —
        // it gates on Idle state and becomes a no-op once we've already
        // transitioned to LoadingInitial here.
        loadHeader()
        loadInitial(tabForPosition(_selectedTab.value))
    }

    /**
     * Load channel header information.
     */
    fun loadHeader(forceRefresh: Boolean = false) {
        viewModelScope.launch {
            try {
                Log.d(TAG, "Loading header for channel: $channelId")
                _headerState.value = HeaderState.Loading

                // Availability gate: check with backend before doing any NewPipe work.
                // Fail-open on transport errors so offline users are not blocked.
                val available = try {
                    contentService.verifyAvailable(AvailabilityCheckType.CHANNEL, channelId)
                } catch (e: Exception) {
                    Log.w(TAG, "Availability check failed for $channelId; proceeding with NewPipe", e)
                    true
                }
                if (!available) {
                    Log.i(TAG, "Channel $channelId is unavailable per backend; emitting ContentUnavailable")
                    _headerState.value = HeaderState.ContentUnavailable
                    return@launch
                }

                val header = repository.getChannelHeader(channelId, forceRefresh)
                _headerState.value = HeaderState.Success(header)
                Log.d(TAG, "Header loaded: ${header.title}")

                // Load whichever tab the user is actually viewing. This
                // matters when the user switches tabs before the header
                // finishes; Shorts/Playlists should not wait for fragment
                // lifecycle timing to kick off their first page.
                ensureTabLoaded(tabForPosition(_selectedTab.value))
            } catch (e: Exception) {
                val errorMsg = "Failed to load channel: ${e.message}"
                _headerState.value = HeaderState.Error(errorMsg)
                Log.e(TAG, errorMsg, e)
            }
        }
    }

    /**
     * Load initial content for a tab.
     *
     * Always resets state and loads fresh data from the beginning.
     * Use for initial load or pull-to-refresh.
     *
     * @param tab The channel tab to load content for
     * @param forceRefresh Pull-to-refresh and Retry: re-read the channel page first. Every tab's first page comes from
     *        it, cached for 30 minutes, so without this a refresh shows the same page: no new uploads, no Live tab
     *        the channel has added since.
     */
    fun loadInitial(tab: ChannelTab, forceRefresh: Boolean = false) {
        // Do not start tab loads when the channel is confirmed unavailable.
        if (_headerState.value == HeaderState.ContentUnavailable) return

        val controller = paginationControllers[tab] ?: return

        // Skip if already loading. The flag flip must happen before
        // launching so two synchronous loadInitial calls (e.g. init {}
        // and loadHeader's success path racing against test virtual time)
        // can't both pass the guard and fan out duplicate fetches.
        if (controller.isInitialLoading) {
            Log.d(TAG, "Skipping loadInitial for $tab - already loading")
            return
        }
        controller.isInitialLoading = true
        controller.appendJob?.cancel()
        controller.appendGeneration++
        controller.isAppending = false
        controller.hasReachedEnd = false
        controller.nextPage = null
        // Reset the Videos cursor-family flag with the cursor it gates: loadVideosInitial
        // re-sets it per load, but resetting here keeps flag and token in lockstep so a
        // future branch that sets nextPage without the flag can't silently re-introduce
        // the cross-family append bug (Stage-1 P3).
        controller.videosUseChannelTab = false

        viewModelScope.launch {
            try {
                // Race-safe availability gate: loadInitial and loadHeader fire in
                // parallel from init {}. The synchronous guard above only catches the
                // case where ContentUnavailable was already set (e.g. a later explicit
                // call after the header settled). For the parallel init race we need
                // an independent backend check here so archived-channel content is
                // never sent to NewPipe, even when loadHeader hasn't finished yet.
                // Fail-open on transport errors to keep offline behaviour unchanged.
                val available = try {
                    contentService.verifyAvailable(AvailabilityCheckType.CHANNEL, channelId)
                } catch (e: Exception) {
                    Log.w(TAG, "loadInitial availability check failed for $channelId; proceeding", e)
                    true
                }
                if (!available) {
                    Log.i(TAG, "loadInitial: channel $channelId is unavailable; aborting tab load")
                    _headerState.value = HeaderState.ContentUnavailable
                    return@launch
                }

                Log.d(TAG, "Loading initial content for tab: $tab")
                updateTabState(tab, PaginatedState.LoadingInitial)

                if (forceRefresh) {
                    try {
                        repository.getChannelHeader(channelId, forceRefresh = true)
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Log.w(TAG, "Refresh of channel $channelId failed; the tab loads from what it has", e)
                    }
                }

                when (tab) {
                    ChannelTab.VIDEOS -> loadVideosInitial(controller)
                    ChannelTab.LIVE -> loadLiveInitial(controller)
                    ChannelTab.SHORTS -> loadShortsInitial(controller)
                    ChannelTab.PLAYLISTS -> loadPlaylistsInitial(controller)
                    ChannelTab.ABOUT -> {
                        // About uses header state, no separate loading needed
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Failed to load $tab", e)
                degradeToErrorPreservingCachedItems(tab, e.message ?: "Unknown error")
            } finally {
                controller.isInitialLoading = false
            }
        }
    }

    /**
     * Load next page of content for a tab.
     *
     * @return true if the request was accepted (will be processed), false if rejected
     *         (rate limited, already loading, etc.). Callers can use this to track
     *         actual fetch attempts vs. rejected requests.
     */
    fun loadNextPage(tab: ChannelTab): Boolean {
        val controller = paginationControllers[tab] ?: return false

        // Guard: already loading (a reload's first page comes first)
        if (controller.isAppending || controller.isInitialLoading) {
            Log.d(TAG, "Skipping loadNextPage for $tab - already appending")
            return false
        }

        // Restore controller state from ErrorAppend if needed (for retry path)
        // This must happen BEFORE the hasReachedEnd check because an error may have
        // occurred after hasReachedEnd was incorrectly set, and ErrorAppend.nextPage
        // is the source of truth for whether more pages actually exist.
        val errorNextPage = getNextPageFromErrorState(tab)
        if (errorNextPage != null && controller.nextPage == null) {
            controller.nextPage = errorNextPage
            controller.hasReachedEnd = false
            Log.d(TAG, "Restored nextPage for $tab from ErrorAppend state")
        }

        // Guard: reached end (checked after restoration to handle edge cases)
        if (controller.hasReachedEnd) {
            Log.d(TAG, "Skipping loadNextPage for $tab - reached end")
            return false
        }

        // Guard: no next page
        if (controller.nextPage == null) {
            Log.d(TAG, "Skipping loadNextPage for $tab - no next page")
            return false
        }

        val now = timeProvider()
        if (now - controller.lastAppendRequestMs < MIN_APPEND_INTERVAL_MS) {
            Log.d(TAG, "Skipping loadNextPage for $tab - rate limited")
            return false
        }
        // Update timestamp immediately to prevent race condition
        controller.lastAppendRequestMs = now

        val generation = controller.appendGeneration
        controller.appendJob = viewModelScope.launch {
            try {
                Log.d(TAG, "Loading next page for tab: $tab")
                controller.isAppending = true

                when (tab) {
                    ChannelTab.VIDEOS -> loadVideosNextPage(controller)
                    ChannelTab.LIVE -> loadLiveNextPage(controller)
                    ChannelTab.SHORTS -> loadShortsNextPage(controller)
                    ChannelTab.PLAYLISTS -> loadPlaylistsNextPage(controller)
                    ChannelTab.ABOUT -> { /* No pagination for About */ }
                }
            } catch (e: CancellationException) {
                throw e // a reload cancelled it: no error footer over the fresh page
            } catch (e: Exception) {
                Log.e(TAG, "Failed to load next page for $tab", e)
                // A cancelled withContext rethrows the block's own failure, not a CancellationException.
                if (generation == controller.appendGeneration) handleAppendError(tab, e.message ?: "Unknown error")
            } finally {
                if (generation == controller.appendGeneration) controller.isAppending = false
            }
        }
        return true // Request accepted and queued
    }

    /**
     * Retry initial load for a tab after error.
     */
    fun retryInitial(tab: ChannelTab) {
        loadInitial(tab, forceRefresh = true)
    }

    /**
     * Retry append after error.
     */
    fun retryAppend(tab: ChannelTab) {
        // A failed first load over cached rows left no next page to retry: load the tab again.
        val state = stateFor(tab)
        if (state is PaginatedState.ErrorAppend && state.nextPage == null &&
            paginationControllers[tab]?.nextPage == null
        ) {
            loadInitial(tab, forceRefresh = true)
            return
        }
        loadNextPage(tab)
    }

    /**
     * Set whether to show the "Load More" footer for a tab (fragments clear it on a fresh load).
     */
    fun setShowLoadMoreFooter(tab: ChannelTab, show: Boolean) {
        when (tab) {
            ChannelTab.VIDEOS -> {
                val current = _videosState.value
                if (current is PaginatedState.Loaded) {
                    _videosState.value = current.copy(showLoadMoreFooter = show)
                }
            }
            ChannelTab.LIVE -> {
                val current = _liveState.value
                if (current is PaginatedState.Loaded) {
                    _liveState.value = current.copy(showLoadMoreFooter = show)
                }
            }
            ChannelTab.SHORTS -> {
                val current = _shortsState.value
                if (current is PaginatedState.Loaded) {
                    _shortsState.value = current.copy(showLoadMoreFooter = show)
                }
            }
            ChannelTab.PLAYLISTS -> {
                val current = _playlistsState.value
                if (current is PaginatedState.Loaded) {
                    _playlistsState.value = current.copy(showLoadMoreFooter = show)
                }
            }
            ChannelTab.ABOUT -> { /* No pagination for About */ }
        }
    }

    /**
     * Called when user scrolls the list. Triggers pagination if near end.
     */
    fun onListScrolled(tab: ChannelTab, lastVisibleItem: Int, totalCount: Int): Boolean {
        if (totalCount - lastVisibleItem <= PAGINATION_THRESHOLD) {
            return loadNextPage(tab)
        }
        return true
    }

    /**
     * Update selected tab index for state restoration.
     */
    fun setSelectedTab(position: Int) {
        _selectedTab.value = position
        if (_headerState.value is HeaderState.Success) {
            ensureTabLoaded(tabForPosition(position))
        }
    }

    fun ensureTabLoaded(tab: ChannelTab) {
        if (tab == ChannelTab.ABOUT) return
        if (stateFor(tab) is PaginatedState.Idle) {
            loadInitial(tab)
        }
    }

    // Private loading methods for each tab type

    /** What this tab loaded, for a tapped video's Up next to continue from (ChannelVideosHandover). */
    private fun handOverVideos(items: List<ChannelVideo>, controller: TabPaginationController) = channelVideosHandover.put(
        channelId,
        ChannelVideosHandover.Snapshot(items, controller.nextPage, controller.videosUseChannelTab),
    )

    private suspend fun loadVideosInitial(controller: TabPaginationController) {
        val startMs = System.currentTimeMillis()
        channelVideosHandover.remove(channelId) // a reload: the player scans until the fresh rows arrive
        var pageFetches = 0
        var accumulatedItems = emptyList<ChannelVideo>()
        var cachedEmittedCount = 0
        var loadError: String? = null
        try {
            // Step 6: paint cached videos before NewPipe responds. The fresh
            // fetch overwrites this cached state on completion. If the fetch
            // throws, [loadInitial]'s catch checks for an existing Loaded
            // state and degrades to ErrorAppend (footer error + visible
            // cached list) instead of ErrorInitial (blank error screen).
            val cached = readCachedVideosFor(channelId)
            if (cached.isNotEmpty()) {
                _videosState.value = PaginatedState.Loaded(
                    cached,
                    nextPage = null,
                    showLoadMoreFooter = false,
                )
                cachedEmittedCount = cached.size
                Log.d(TAG, "Videos initial: emitted ${cached.size} cached items pre-NewPipe")
            }

            // The channel tab is the Videos tab's paged source (09675e2a: a JVM probe paged a
            // 5000+ upload channel to the end with no early cap). The UU uploads playlist is
            // loaded only when the tab gives nothing at all (content beats a blank screen); its
            // tokens then stay on getVideos, which could not page past ~100 uploads. A first page
            // that is empty (YouTube's, or every row excluded) but has a next page keeps the
            // tab, as the other tabs do: the footer shows and autofill walks on.
            pageFetches = 1
            val tabResult = runCatching { repository.getVideosViaChannelTab(channelId) }
            val tab = tabResult.getOrNull()
            if (tab != null && (tab.items.isNotEmpty() || tab.nextPage != null)) {
                accumulatedItems = tab.items
                controller.nextPage = tab.nextPage
                controller.hasReachedEnd = tab.nextPage == null
                controller.videosUseChannelTab = true
                _videosState.value = PaginatedState.Loaded(
                    tab.items,
                    tab.nextPage,
                    showLoadMoreFooter = tab.items.isEmpty(),
                )
                handOverVideos(tab.items, controller)
                Log.d(TAG, "Videos initial: ${tab.items.size} items via channel-tab, hasMore=${tab.nextPage != null}")
            } else {
                // Channel-tab unavailable: fall back to the UU uploads playlist, so the latest
                // uploads show instead of a blank screen. The append loop continues on getVideos.
                val uuResult = runCatching { repository.getVideos(channelId, null) }
                val uu = uuResult.getOrNull()
                when {
                    uu != null && uu.items.isNotEmpty() -> {
                        accumulatedItems = uu.items
                        controller.nextPage = uu.nextPage
                        controller.hasReachedEnd = uu.nextPage == null
                        controller.videosUseChannelTab = false
                        _videosState.value = PaginatedState.Loaded(
                            uu.items,
                            uu.nextPage,
                            showLoadMoreFooter = false,
                        )
                        handOverVideos(uu.items, controller)
                        Log.d(TAG, "Videos initial: ${uu.items.size} items via UU fallback (channel-tab unavailable), hasMore=${uu.nextPage != null}")
                    }
                    // Both paths failed: surface it so loadInitial's catch routes to
                    // ErrorInitial (no cache) or ErrorAppend (cached items still visible).
                    tabResult.isFailure && uuResult.isFailure -> {
                        throw tabResult.exceptionOrNull()
                            ?: uuResult.exceptionOrNull()
                            ?: java.io.IOException("Channel videos fetch failed via both paths")
                    }
                    cachedEmittedCount > 0 -> {
                        Log.w(
                            TAG,
                            "Videos initial: both NewPipe paths returned 0 items but $cachedEmittedCount cached items already shown — preserving cached state",
                        )
                    }
                    else -> {
                        _videosState.value = PaginatedState.Empty
                    }
                }
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            loadError = "Cancelled"
            throw e
        } catch (e: Throwable) {
            loadError = e::class.simpleName ?: "Unknown"
            throw e
        } finally {
            telemetry.recordChannelTabLoad(
                channelId = channelId,
                tab = "Videos",
                durationMs = System.currentTimeMillis() - startMs,
                pageFetches = pageFetches,
                emptyContinuations = 0,
                itemsReturned = accumulatedItems.size,
                isAppend = false,
                success = loadError == null,
                error = loadError,
                cachedItemsEmitted = cachedEmittedCount,
            )
        }
    }

    private suspend fun loadVideosNextPage(controller: TabPaginationController) {
        val currentState = _videosState.value
        // Allow retry from ErrorAppend state by extracting items
        val currentShowLoadMore = when (currentState) {
            is PaginatedState.Loaded -> currentState.showLoadMoreFooter
            is PaginatedState.ErrorAppend -> currentState.showLoadMoreFooter
            else -> false
        }
        val (currentItems, canProceed) = when (currentState) {
            is PaginatedState.Loaded -> currentState.items to true
            is PaginatedState.ErrorAppend -> currentState.items to true
            else -> emptyList<ChannelVideo>() to false
        }
        if (!canProceed) return

        // Transition to Loaded with isAppending=true for retry from ErrorAppend
        _videosState.value = PaginatedState.Loaded(currentItems, controller.nextPage, isAppending = true, showLoadMoreFooter = currentShowLoadMore)

        val startMs = System.currentTimeMillis()
        var pageFetches = 0
        var emptyContinuations = 0
        var accumulatedNewItems = emptyList<ChannelVideo>()
        var loadError: String? = null
        try {
            // Loop through empty pages with continuations (bounded to prevent infinite loops)
            var currentNextPage = controller.nextPage

            while (pageFetches < MAX_APPEND_EMPTY_PAGE_FETCHES && currentNextPage != null) {
                pageFetches++
                // Continue on the same path the initial load settled on: the channel-tab
                // continuation token is only valid for getVideosViaChannelTab, while the
                // UU uploads-playlist token is only valid for getVideos. Mixing them
                // silently breaks append (the reported "only the first set loads").
                val page = if (controller.videosUseChannelTab) {
                    repository.getVideosViaChannelTab(channelId, currentNextPage)
                } else {
                    repository.getVideos(channelId, currentNextPage)
                }
                accumulatedNewItems = accumulatedNewItems + page.items

                controller.nextPage = page.nextPage
                controller.hasReachedEnd = page.nextPage == null

                // If we have new items or no more pages, we're done
                if (accumulatedNewItems.isNotEmpty() || page.nextPage == null) {
                    break
                }

                // Empty page with continuation - continue fetching
                emptyContinuations++
                Log.d(TAG, "Videos append: empty page $pageFetches with continuation, auto-fetching next")
                currentNextPage = page.nextPage
            }

            val newItems = currentItems + accumulatedNewItems

            // Normalize to Empty if final result has no items and no continuation
            if (newItems.isEmpty() && controller.nextPage == null) {
                _videosState.value = PaginatedState.Empty
            } else {
                _videosState.value = PaginatedState.Loaded(
                    newItems,
                    controller.nextPage,
                    showLoadMoreFooter = accumulatedNewItems.isEmpty() && controller.nextPage != null,
                )
                handOverVideos(newItems, controller)
            }
            Log.d(TAG, "Videos append: +${accumulatedNewItems.size} items after $pageFetches fetches, total=${newItems.size}")
        } catch (e: kotlinx.coroutines.CancellationException) {
            loadError = "Cancelled"
            throw e
        } catch (e: Throwable) {
            loadError = e::class.simpleName ?: "Unknown"
            throw e
        } finally {
            telemetry.recordChannelTabLoad(
                channelId = channelId,
                tab = "Videos",
                durationMs = System.currentTimeMillis() - startMs,
                pageFetches = pageFetches,
                emptyContinuations = emptyContinuations,
                itemsReturned = accumulatedNewItems.size,
                isAppend = true,
                success = loadError == null,
                error = loadError,
            )
        }
    }

    private suspend fun loadLiveInitial(controller: TabPaginationController) {
        val startMs = System.currentTimeMillis()
        var pageFetches = 0
        var emptyContinuations = 0
        var accumulatedItems = emptyList<ChannelLiveStream>()
        var loadError: String? = null
        try {
            // Fetch one page for the first paint; continuation walking belongs to append/autofill.
            var currentNextPage: Page? = null

            while (pageFetches < MAX_INITIAL_EMPTY_PAGE_FETCHES) {
                pageFetches++
                val page = repository.getLiveStreams(channelId, currentNextPage)
                accumulatedItems = accumulatedItems + page.items

                controller.nextPage = page.nextPage
                controller.hasReachedEnd = page.nextPage == null

                if (accumulatedItems.isNotEmpty() || page.nextPage == null) {
                    break
                }

                emptyContinuations++
                Log.d(TAG, "Live: empty page $pageFetches with continuation, exposing Load More")
                currentNextPage = page.nextPage
            }

            if (accumulatedItems.isEmpty() && controller.nextPage == null) {
                _liveState.value = PaginatedState.Empty
            } else {
                _liveState.value = PaginatedState.Loaded(
                    accumulatedItems,
                    controller.nextPage,
                    showLoadMoreFooter = accumulatedItems.isEmpty() && controller.nextPage != null,
                )
            }
            Log.d(TAG, "Live initial: ${accumulatedItems.size} items after $pageFetches fetches, hasMore=${controller.nextPage != null}")
        } catch (e: kotlinx.coroutines.CancellationException) {
            loadError = "Cancelled"
            throw e
        } catch (e: Throwable) {
            loadError = e::class.simpleName ?: "Unknown"
            throw e
        } finally {
            telemetry.recordChannelTabLoad(
                channelId = channelId,
                tab = "Live",
                durationMs = System.currentTimeMillis() - startMs,
                pageFetches = pageFetches,
                emptyContinuations = emptyContinuations,
                itemsReturned = accumulatedItems.size,
                isAppend = false,
                success = loadError == null,
                error = loadError,
            )
        }
    }

    private suspend fun loadLiveNextPage(controller: TabPaginationController) {
        val currentState = _liveState.value
        // Allow retry from ErrorAppend state by extracting items
        val currentShowLoadMore = when (currentState) {
            is PaginatedState.Loaded -> currentState.showLoadMoreFooter
            is PaginatedState.ErrorAppend -> currentState.showLoadMoreFooter
            else -> false
        }
        val (currentItems, canProceed) = when (currentState) {
            is PaginatedState.Loaded -> currentState.items to true
            is PaginatedState.ErrorAppend -> currentState.items to true
            else -> emptyList<ChannelLiveStream>() to false
        }
        if (!canProceed) return

        // Transition to Loaded with isAppending=true for retry from ErrorAppend
        _liveState.value = PaginatedState.Loaded(currentItems, controller.nextPage, isAppending = true, showLoadMoreFooter = currentShowLoadMore)

        var accumulatedNewItems = emptyList<ChannelLiveStream>()
        var currentNextPage = controller.nextPage
        var fetchCount = 0

        while (fetchCount < MAX_APPEND_EMPTY_PAGE_FETCHES && currentNextPage != null) {
            fetchCount++
            val page = repository.getLiveStreams(channelId, currentNextPage)
            accumulatedNewItems = accumulatedNewItems + page.items

            controller.nextPage = page.nextPage
            controller.hasReachedEnd = page.nextPage == null

            if (accumulatedNewItems.isNotEmpty() || page.nextPage == null) {
                break
            }

            Log.d(TAG, "Live append: empty page $fetchCount with continuation, auto-fetching next")
            currentNextPage = page.nextPage
        }

        val newItems = currentItems + accumulatedNewItems

        if (newItems.isEmpty() && controller.nextPage == null) {
            _liveState.value = PaginatedState.Empty
        } else {
            _liveState.value = PaginatedState.Loaded(
                newItems,
                controller.nextPage,
                showLoadMoreFooter = accumulatedNewItems.isEmpty() && controller.nextPage != null,
            )
        }
        Log.d(TAG, "Live append: +${accumulatedNewItems.size} items after $fetchCount fetches, total=${newItems.size}")
    }

    private suspend fun loadShortsInitial(controller: TabPaginationController) {
        val startMs = System.currentTimeMillis()
        var pageFetches = 0
        var emptyContinuations = 0
        var accumulatedItems = emptyList<ChannelShort>()
        var loadError: String? = null
        try {
            // Fetch one page for the first paint; continuation walking belongs to append/autofill.
            var currentNextPage: Page? = null

            while (pageFetches < MAX_INITIAL_EMPTY_PAGE_FETCHES) {
                pageFetches++
                val page = repository.getShorts(channelId, currentNextPage)
                accumulatedItems = accumulatedItems + page.items

                controller.nextPage = page.nextPage
                controller.hasReachedEnd = page.nextPage == null

                if (accumulatedItems.isNotEmpty() || page.nextPage == null) {
                    break
                }

                emptyContinuations++
                Log.d(TAG, "Shorts: empty page $pageFetches with continuation, exposing Load More")
                currentNextPage = page.nextPage
            }

            if (accumulatedItems.isEmpty() && controller.nextPage == null) {
                _shortsState.value = PaginatedState.Empty
            } else {
                _shortsState.value = PaginatedState.Loaded(
                    accumulatedItems,
                    controller.nextPage,
                    showLoadMoreFooter = accumulatedItems.isEmpty() && controller.nextPage != null,
                )
            }
            Log.d(TAG, "Shorts initial: ${accumulatedItems.size} items after $pageFetches fetches, hasMore=${controller.nextPage != null}")
        } catch (e: kotlinx.coroutines.CancellationException) {
            loadError = "Cancelled"
            throw e
        } catch (e: Throwable) {
            loadError = e::class.simpleName ?: "Unknown"
            throw e
        } finally {
            telemetry.recordChannelTabLoad(
                channelId = channelId,
                tab = "Shorts",
                durationMs = System.currentTimeMillis() - startMs,
                pageFetches = pageFetches,
                emptyContinuations = emptyContinuations,
                itemsReturned = accumulatedItems.size,
                isAppend = false,
                success = loadError == null,
                error = loadError,
            )
        }
    }

    private suspend fun loadShortsNextPage(controller: TabPaginationController) {
        val currentState = _shortsState.value
        // Allow retry from ErrorAppend state by extracting items
        val currentShowLoadMore = when (currentState) {
            is PaginatedState.Loaded -> currentState.showLoadMoreFooter
            is PaginatedState.ErrorAppend -> currentState.showLoadMoreFooter
            else -> false
        }
        val (currentItems, canProceed) = when (currentState) {
            is PaginatedState.Loaded -> currentState.items to true
            is PaginatedState.ErrorAppend -> currentState.items to true
            else -> emptyList<ChannelShort>() to false
        }
        if (!canProceed) return

        // Transition to Loaded with isAppending=true for retry from ErrorAppend
        _shortsState.value = PaginatedState.Loaded(currentItems, controller.nextPage, isAppending = true, showLoadMoreFooter = currentShowLoadMore)

        var accumulatedNewItems = emptyList<ChannelShort>()
        var currentNextPage = controller.nextPage
        var fetchCount = 0

        while (fetchCount < MAX_APPEND_EMPTY_PAGE_FETCHES && currentNextPage != null) {
            fetchCount++
            val page = repository.getShorts(channelId, currentNextPage)
            accumulatedNewItems = accumulatedNewItems + page.items

            controller.nextPage = page.nextPage
            controller.hasReachedEnd = page.nextPage == null

            if (accumulatedNewItems.isNotEmpty() || page.nextPage == null) {
                break
            }

            Log.d(TAG, "Shorts append: empty page $fetchCount with continuation, auto-fetching next")
            currentNextPage = page.nextPage
        }

        val newItems = currentItems + accumulatedNewItems

        if (newItems.isEmpty() && controller.nextPage == null) {
            _shortsState.value = PaginatedState.Empty
        } else {
            _shortsState.value = PaginatedState.Loaded(
                newItems,
                controller.nextPage,
                showLoadMoreFooter = accumulatedNewItems.isEmpty() && controller.nextPage != null,
            )
        }
        Log.d(TAG, "Shorts append: +${accumulatedNewItems.size} items after $fetchCount fetches, total=${newItems.size}")
    }

    private suspend fun loadPlaylistsInitial(controller: TabPaginationController) {
        val startMs = System.currentTimeMillis()
        var pageFetches = 0
        var emptyContinuations = 0
        var accumulatedItems = emptyList<ChannelPlaylist>()
        var loadError: String? = null
        try {
            // Fetch one page for the first paint; continuation walking belongs to append/autofill.
            var currentNextPage: Page? = null

            while (pageFetches < MAX_INITIAL_EMPTY_PAGE_FETCHES) {
                pageFetches++
                val page = repository.getPlaylists(channelId, currentNextPage)
                accumulatedItems = accumulatedItems + page.items

                controller.nextPage = page.nextPage
                controller.hasReachedEnd = page.nextPage == null

                if (accumulatedItems.isNotEmpty() || page.nextPage == null) {
                    break
                }

                emptyContinuations++
                Log.d(TAG, "Playlists: empty page $pageFetches with continuation, exposing Load More")
                currentNextPage = page.nextPage
            }

            if (accumulatedItems.isEmpty() && controller.nextPage == null) {
                _playlistsState.value = PaginatedState.Empty
            } else {
                _playlistsState.value = PaginatedState.Loaded(
                    accumulatedItems,
                    controller.nextPage,
                    showLoadMoreFooter = accumulatedItems.isEmpty() && controller.nextPage != null,
                )
            }
            Log.d(TAG, "Playlists initial: ${accumulatedItems.size} items after $pageFetches fetches, hasMore=${controller.nextPage != null}")
        } catch (e: kotlinx.coroutines.CancellationException) {
            loadError = "Cancelled"
            throw e
        } catch (e: Throwable) {
            loadError = e::class.simpleName ?: "Unknown"
            throw e
        } finally {
            telemetry.recordChannelTabLoad(
                channelId = channelId,
                tab = "Playlists",
                durationMs = System.currentTimeMillis() - startMs,
                pageFetches = pageFetches,
                emptyContinuations = emptyContinuations,
                itemsReturned = accumulatedItems.size,
                isAppend = false,
                success = loadError == null,
                error = loadError,
            )
        }
    }

    private suspend fun loadPlaylistsNextPage(controller: TabPaginationController) {
        val currentState = _playlistsState.value
        // Allow retry from ErrorAppend state by extracting items
        val currentShowLoadMore = when (currentState) {
            is PaginatedState.Loaded -> currentState.showLoadMoreFooter
            is PaginatedState.ErrorAppend -> currentState.showLoadMoreFooter
            else -> false
        }
        val (currentItems, canProceed) = when (currentState) {
            is PaginatedState.Loaded -> currentState.items to true
            is PaginatedState.ErrorAppend -> currentState.items to true
            else -> emptyList<ChannelPlaylist>() to false
        }
        if (!canProceed) return

        // Transition to Loaded with isAppending=true for retry from ErrorAppend
        _playlistsState.value = PaginatedState.Loaded(currentItems, controller.nextPage, isAppending = true, showLoadMoreFooter = currentShowLoadMore)

        var accumulatedNewItems = emptyList<ChannelPlaylist>()
        var currentNextPage = controller.nextPage
        var fetchCount = 0

        while (fetchCount < MAX_APPEND_EMPTY_PAGE_FETCHES && currentNextPage != null) {
            fetchCount++
            val page = repository.getPlaylists(channelId, currentNextPage)
            accumulatedNewItems = accumulatedNewItems + page.items

            controller.nextPage = page.nextPage
            controller.hasReachedEnd = page.nextPage == null

            if (accumulatedNewItems.isNotEmpty() || page.nextPage == null) {
                break
            }

            Log.d(TAG, "Playlists append: empty page $fetchCount with continuation, auto-fetching next")
            currentNextPage = page.nextPage
        }

        val newItems = currentItems + accumulatedNewItems

        if (newItems.isEmpty() && controller.nextPage == null) {
            _playlistsState.value = PaginatedState.Empty
        } else {
            _playlistsState.value = PaginatedState.Loaded(
                newItems,
                controller.nextPage,
                showLoadMoreFooter = accumulatedNewItems.isEmpty() && controller.nextPage != null,
            )
        }
        Log.d(TAG, "Playlists append: +${accumulatedNewItems.size} items after $fetchCount fetches, total=${newItems.size}")
    }

    @Suppress("UNCHECKED_CAST")
    private fun updateTabState(tab: ChannelTab, state: PaginatedState<*>) {
        when (tab) {
            ChannelTab.VIDEOS -> _videosState.value = state as PaginatedState<ChannelVideo>
            ChannelTab.LIVE -> _liveState.value = state as PaginatedState<ChannelLiveStream>
            ChannelTab.SHORTS -> _shortsState.value = state as PaginatedState<ChannelShort>
            ChannelTab.PLAYLISTS -> _playlistsState.value = state as PaginatedState<ChannelPlaylist>
            ChannelTab.ABOUT -> { /* Uses header state */ }
        }
    }

    /**
     * Extract nextPage from ErrorAppend state for retry path.
     * Returns null if tab is not in ErrorAppend state.
     */
    private fun getNextPageFromErrorState(tab: ChannelTab): Page? {
        return when (tab) {
            ChannelTab.VIDEOS -> (_videosState.value as? PaginatedState.ErrorAppend)?.nextPage
            ChannelTab.LIVE -> (_liveState.value as? PaginatedState.ErrorAppend)?.nextPage
            ChannelTab.SHORTS -> (_shortsState.value as? PaginatedState.ErrorAppend)?.nextPage
            ChannelTab.PLAYLISTS -> (_playlistsState.value as? PaginatedState.ErrorAppend)?.nextPage
            ChannelTab.ABOUT -> null
        }
    }

    private fun stateFor(tab: ChannelTab): PaginatedState<*> {
        return when (tab) {
            ChannelTab.VIDEOS -> _videosState.value
            ChannelTab.LIVE -> _liveState.value
            ChannelTab.SHORTS -> _shortsState.value
            ChannelTab.PLAYLISTS -> _playlistsState.value
            ChannelTab.ABOUT -> PaginatedState.Empty
        }
    }

    private fun tabForPosition(position: Int): ChannelTab {
        return ChannelTab.entries.getOrNull(position) ?: ChannelTab.VIDEOS
    }

    private fun handleAppendError(tab: ChannelTab, message: String) {
        when (tab) {
            ChannelTab.VIDEOS -> {
                val current = _videosState.value
                if (current is PaginatedState.Loaded) {
                    _videosState.value = PaginatedState.ErrorAppend(message, current.items, current.nextPage, current.showLoadMoreFooter)
                }
            }
            ChannelTab.LIVE -> {
                val current = _liveState.value
                if (current is PaginatedState.Loaded) {
                    _liveState.value = PaginatedState.ErrorAppend(message, current.items, current.nextPage, current.showLoadMoreFooter)
                }
            }
            ChannelTab.SHORTS -> {
                val current = _shortsState.value
                if (current is PaginatedState.Loaded) {
                    _shortsState.value = PaginatedState.ErrorAppend(message, current.items, current.nextPage, current.showLoadMoreFooter)
                }
            }
            ChannelTab.PLAYLISTS -> {
                val current = _playlistsState.value
                if (current is PaginatedState.Loaded) {
                    _playlistsState.value = PaginatedState.ErrorAppend(message, current.items, current.nextPage, current.showLoadMoreFooter)
                }
            }
            ChannelTab.ABOUT -> { /* No pagination for About */ }
        }
    }

    /**
     * If a tab is already in [PaginatedState.Loaded] (e.g. Videos painted from
     * the Step 6 cache), an initial-load failure should not blow the list
     * away. Convert to [PaginatedState.ErrorAppend] which preserves the
     * visible items and surfaces the error inline. For tabs without a cache
     * pre-emit, fall through to the original [PaginatedState.ErrorInitial]
     * behaviour.
     */
    private fun degradeToErrorPreservingCachedItems(tab: ChannelTab, message: String) {
        when (tab) {
            ChannelTab.VIDEOS -> {
                val current = _videosState.value
                if (current is PaginatedState.Loaded) {
                    _videosState.value = PaginatedState.ErrorAppend(
                        message = message,
                        items = current.items,
                        nextPage = current.nextPage,
                        showLoadMoreFooter = current.showLoadMoreFooter,
                    )
                } else {
                    _videosState.value = PaginatedState.ErrorInitial(message)
                }
            }
            ChannelTab.LIVE -> {
                val current = _liveState.value
                if (current is PaginatedState.Loaded) {
                    _liveState.value = PaginatedState.ErrorAppend(
                        message = message,
                        items = current.items,
                        nextPage = current.nextPage,
                        showLoadMoreFooter = current.showLoadMoreFooter,
                    )
                } else {
                    _liveState.value = PaginatedState.ErrorInitial(message)
                }
            }
            ChannelTab.SHORTS -> {
                val current = _shortsState.value
                if (current is PaginatedState.Loaded) {
                    _shortsState.value = PaginatedState.ErrorAppend(
                        message = message,
                        items = current.items,
                        nextPage = current.nextPage,
                        showLoadMoreFooter = current.showLoadMoreFooter,
                    )
                } else {
                    _shortsState.value = PaginatedState.ErrorInitial(message)
                }
            }
            ChannelTab.PLAYLISTS -> {
                val current = _playlistsState.value
                if (current is PaginatedState.Loaded) {
                    _playlistsState.value = PaginatedState.ErrorAppend(
                        message = message,
                        items = current.items,
                        nextPage = current.nextPage,
                        showLoadMoreFooter = current.showLoadMoreFooter,
                    )
                } else {
                    _playlistsState.value = PaginatedState.ErrorInitial(message)
                }
            }
            ChannelTab.ABOUT -> { /* About uses header state, no list to preserve */ }
        }
    }

    /**
     * Step 6: read previously-fetched videos from local cache so the Videos
     * tab can paint immediately on channel re-open. Returns an empty list if
     * the cache is empty or unavailable. Errors are swallowed so a cache
     * failure cannot block the NewPipe fetch path.
     */
    private suspend fun readCachedVideosFor(channelId: String): List<ChannelVideo> {
        return try {
            // Owner bug 2026-11-03: a row cached before its exclusion must not resurrect. loadInitial's gate has just
            // fetched this channel's answer, so this is a memo read.
            val hidden = exclusions.videoIds(listOf(channelId))
            channelVideoCacheDao.getForChannel(channelId)
                .filter { !it.isShort && it.videoId !in hidden }
                .map { it.toChannelVideo() }
        } catch (e: Exception) {
            Log.w(TAG, "Cache read failed for channel $channelId: ${e.message}")
            emptyList()
        }
    }

    private fun ChannelVideoCache.toChannelVideo(): ChannelVideo = ChannelVideo(
        id = videoId,
        title = title,
        thumbnailUrl = thumbnailUrl,
        durationSeconds = durationSeconds?.toInt(),
        viewCount = viewCount,
        // publishedTime is the textual upload date from NewPipe (e.g. "3 days
        // ago"). The cache only stores the parsed millis, not the textual
        // form, so we leave this null on cache reads — UI handles the
        // null/blank case and the NewPipe refresh fills it in.
        publishedTime = null,
        uploaderName = channelName,
    )

    // State classes

    sealed class HeaderState {
        data object Loading : HeaderState()
        data class Success(val header: ChannelHeader) : HeaderState()
        data class Error(val message: String) : HeaderState()
        /** Backend confirmed this channel is archived/unavailable. No retry possible. */
        data object ContentUnavailable : HeaderState()
    }

    sealed class PaginatedState<out T> {
        data object Idle : PaginatedState<Nothing>()
        data object LoadingInitial : PaginatedState<Nothing>()
        data class Loaded<T>(
            val items: List<T>,
            val nextPage: Page?,
            val isAppending: Boolean = false,
            /**
             * When true, UI should show a "Load More" button at the bottom.
             * Set when a page came back empty but more pages exist.
             */
            val showLoadMoreFooter: Boolean = false
        ) : PaginatedState<T>()
        data object Empty : PaginatedState<Nothing>()
        data class ErrorInitial(val message: String) : PaginatedState<Nothing>()
        data class ErrorAppend<T>(
            val message: String,
            val items: List<T>,
            val nextPage: Page?,
            val showLoadMoreFooter: Boolean = false
        ) : PaginatedState<T>()
    }

    /**
     * Tracks pagination state for a single tab.
     */
    private data class TabPaginationController(
        var isInitialLoading: Boolean = false,
        var isAppending: Boolean = false,
        var nextPage: Page? = null,
        var hasReachedEnd: Boolean = false,
        var lastAppendRequestMs: Long = 0L,
        /**
         * Videos tab only: true when the initial load came from the channel tab (the usual path), so [nextPage]
         * holds a channel-tab continuation token and the append loop continues via
         * [ChannelDetailRepository.getVideosViaChannelTab]. False after the uploads-playlist fallback, whose
         * token is valid only in [ChannelDetailRepository.getVideos].
         */
        var videosUseChannelTab: Boolean = false,
        /** The append in flight: a reload cancels it, or its rows and cursor would land over the fresh first page. */
        var appendJob: Job? = null,
        /** Bumped by a reload: an older append that still ends (late failure, blocked socket) writes and clears nothing. */
        var appendGeneration: Int = 0,
    )

    @AssistedFactory
    interface Factory {
        fun create(channelId: String): ChannelDetailViewModel
    }

    companion object {
        private const val TAG = "ChannelDetailViewModel"
        private const val MIN_APPEND_INTERVAL_MS = 1000L // Rate limit: 1 second between requests
        private const val PAGINATION_THRESHOLD = 5 // Trigger pagination when 5 items from end
        // Initial load must paint after one extractor page. More continuation
        // walking happens through fragment autofill/manual pagination where
        // footer state is visible instead of appearing as a frozen tab.
        private const val MAX_INITIAL_EMPTY_PAGE_FETCHES = 1
        private const val MAX_APPEND_EMPTY_PAGE_FETCHES = 5
    }
}
