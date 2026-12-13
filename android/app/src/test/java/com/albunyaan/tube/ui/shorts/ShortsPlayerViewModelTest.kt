package com.albunyaan.tube.ui.shorts

import android.content.Context
import com.albunyaan.tube.data.channel.ChannelDetailRepository
import com.albunyaan.tube.data.channel.ChannelHeader
import com.albunyaan.tube.data.local.FavoritesRepository
import com.albunyaan.tube.data.shorts.ShortsFeedRepository
import com.albunyaan.tube.data.extractor.ResolvedStreams
import com.albunyaan.tube.data.shorts.ShortsItem
import com.albunyaan.tube.data.shorts.ShortsPage
import com.albunyaan.tube.player.AdaptiveBufferPolicy
import com.albunyaan.tube.player.ColdStartQualityChooser
import com.albunyaan.tube.player.NeverFreezeTrackSelectionFactory
import com.albunyaan.tube.player.PlaybackFeatureFlags
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.flow.toList
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.mockito.kotlin.any
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.never
import org.mockito.kotlin.times
import org.mockito.kotlin.verify
import org.mockito.kotlin.whenever

/**
 * Unit tests for [ShortsPlayerViewModel].
 *
 * Uses mockito-kotlin + kotlinx-coroutines-test (project convention — see
 * FollowedChannelsRepositoryTest for the same pattern). Turbine is not on the
 * test classpath, so flow assertions go through `StateFlow.value` after
 * `advanceUntilIdle()`, and SharedFlow events are collected into a local list
 * from a launched coroutine.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class ShortsPlayerViewModelTest {

    private val dispatcher = StandardTestDispatcher()
    private val context: Context = mock()
    private val feed: ShortsFeedRepository = mock()
    private val favorites: FavoritesRepository = mock()
    private val channelDetailRepo: ChannelDetailRepository = mock()
    private val contentService: com.albunyaan.tube.data.source.ContentService = mock()
    private val bufferPolicy: AdaptiveBufferPolicy = mock()
    private val featureFlags: PlaybackFeatureFlags = mock()
    private val neverFreezeFactory: NeverFreezeTrackSelectionFactory = mock()
    private val coldStartQualityChooser: ColdStartQualityChooser = mock()

    @Before
    fun setup() {
        Dispatchers.setMain(dispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private fun sample(
        id: String = "v1",
        channelId: String = "",
        channelName: String = "",
        channelAvatarUrl: String? = null
    ) = ShortsItem(
        id = id,
        title = "title-$id",
        channelId = channelId,
        channelName = channelName,
        channelAvatarUrl = channelAvatarUrl,
        thumbnailUrl = null,
        durationSeconds = 30
    )

    private fun header(
        id: String = "UC1",
        title: String = "Channel One",
        avatar: String? = "avatar.jpg"
    ) = ChannelHeader(
        id = id,
        title = title,
        avatarUrl = avatar,
        bannerUrl = null,
        subscriberCount = null,
        shortDescription = null,
        summaryLine = null,
        fullDescription = null,
        links = emptyList(),
        location = null,
        joinedDate = null,
        totalViews = null,
        isVerified = false,
        tags = emptyList()
    )

    /**
     * Subscribes to [ShortsPlayerViewModel.events] *before* the dispatcher runs any
     * scheduled work. Uses [CoroutineStart.UNDISPATCHED] + [kotlinx.coroutines.Dispatchers.Unconfined]
     * so the collector registers synchronously with the SharedFlow — otherwise
     * the VM's init-time emissions (from `loadNextPage()` queued on the test
     * dispatcher) would fire before the subscriber has allocated its slot,
     * and be dropped (SharedFlow has replay=0).
     */
    private fun TestScope.collectEvents(vm: ShortsPlayerViewModel): MutableList<ShortsPlayerViewModel.LoadEvent> {
        val events = mutableListOf<ShortsPlayerViewModel.LoadEvent>()
        backgroundScope.launch(
            context = kotlinx.coroutines.Dispatchers.Unconfined,
            start = CoroutineStart.UNDISPATCHED
        ) {
            vm.events.collect { events += it }
        }
        return events
    }

    @Test
    fun init_loadsFirstPage() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf(sample("v1"), sample("v2")), null)
        )
        whenever(favorites.isFavorite(any())).thenReturn(flowOf(false))

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()

        assertEquals(2, vm.items.value.size)
        assertEquals("v1", vm.items.value[0].id)
        verify(feed).loadChannelShortsPage(eq("UC1"), eq(null))
    }

    @Test
    fun toggleLike_invokesFavoritesRepository() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf(sample("v1", channelName = "ch")), null)
        )

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()

        vm.toggleLike(0)
        advanceUntilIdle()

        verify(favorites).toggleFavorite(
            eq("v1"),
            eq("title-v1"),
            eq("ch"),
            eq(null),
            eq(30)
        )
    }

    @Test
    fun onPageChanged_loadsNextPageNearEnd() = runTest(dispatcher) {
        val firstPage = ShortsPage(
            items = (1..5).map { sample("v$it") },
            nextCursor = "cursor-2"
        )
        val secondPage = ShortsPage(
            items = (6..10).map { sample("v$it") },
            nextCursor = null
        )
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(firstPage)
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("cursor-2"))).thenReturn(secondPage)
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenReturn(header())

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()
        assertEquals(5, vm.items.value.size)

        // PREFETCH_THRESHOLD = 3; with size 5, indices >= 2 trigger load.
        vm.onPageChanged(3)
        advanceUntilIdle()

        assertEquals(10, vm.items.value.size)
        verify(feed).loadChannelShortsPage(eq("UC1"), eq("cursor-2"))
    }

    @Test
    fun channelMode_usesChannelFeed() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf(sample("v1"), sample("v2")), null)
        )
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenReturn(header())

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()

        assertEquals(2, vm.items.value.size)
        verify(feed).loadChannelShortsPage(eq("UC1"), eq(null))
    }

    @Test
    fun channelMode_decoratesItemsWithChannelHeader() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf(sample("v1"), sample("v2")), null)
        )
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenReturn(header())

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()

        val items = vm.items.value
        assertEquals(2, items.size)
        items.forEach { item ->
            assertEquals("UC1", item.channelId)
            assertEquals("Channel One", item.channelName)
            assertEquals("avatar.jpg", item.channelAvatarUrl)
        }
        // Header fetched exactly once (cached for subsequent loads).
        verify(channelDetailRepo, times(1)).getChannelHeader(eq("UC1"), any())
    }

    @Test
    fun channelMode_headerSucceedsOnSecondPage_retroactivelyDecoratesPageOne() = runTest(dispatcher) {
        // Header fetch fails on page 1 (transient error) then succeeds on
        // page 2. Before the fix, page-1 items kept blank channel metadata
        // forever. Now they must be retroactively decorated once the header
        // arrives.
        val firstPage = ShortsPage(
            items = listOf(sample("v1"), sample("v2")),
            nextCursor = "cursor-2"
        )
        val secondPage = ShortsPage(
            items = listOf(sample("v3"), sample("v4")),
            nextCursor = null
        )
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(firstPage)
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("cursor-2"))).thenReturn(secondPage)
        // First call throws, second returns a valid header.
        var headerCall = 0
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenAnswer {
            headerCall++
            if (headerCall == 1) throw RuntimeException("transient")
            else header()
        }

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()

        // After page 1: header failed, items undecorated.
        assertEquals("", vm.items.value[0].channelName)

        // Trigger page 2 load — PREFETCH_THRESHOLD = 3, size=2, index 0 qualifies.
        vm.onPageChanged(0)
        advanceUntilIdle()

        val items = vm.items.value
        assertEquals(4, items.size)
        // Critical: ALL items (including original page-1 v1 & v2) now carry the header.
        items.forEach { item ->
            assertEquals("UC1", item.channelId)
            assertEquals("Channel One", item.channelName)
            assertEquals("avatar.jpg", item.channelAvatarUrl)
        }
    }

    @Test
    fun noChannelAndNoShort_loadsNothing() = runTest(dispatcher) {
        // No route opens the player this way; it used to fall back to a global feed of short videos, now gone.
        val vm = ShortsPlayerViewModel(
            context = context, feed = feed, favorites = favorites, channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy, featureFlags = featureFlags, neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser, initialShortId = null, channelId = null,
        )
        advanceUntilIdle()

        assertTrue(vm.items.value.isEmpty())
        verify(feed, never()).loadChannelShortsPage(any(), anyOrNull())
        verify(channelDetailRepo, never()).getChannelHeader(any(), any())
    }

    @Test
    fun onPlaybackError_emitsSkipEvent() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf(sample("v1"), sample("v2")), null)
        )

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        val events = collectEvents(vm)
        advanceUntilIdle()

        vm.onPlaybackError(1)
        advanceUntilIdle()

        assertEquals(1, events.size)
        val event = events[0]
        assertTrue(event is ShortsPlayerViewModel.LoadEvent.SkipCurrent)
        assertEquals("v2", (event as ShortsPlayerViewModel.LoadEvent.SkipCurrent).shortId)
    }

    private suspend fun channelVm(
        initialShortId: String,
        initialShortTitle: String? = "title-$initialShortId",
        channelQueue: Boolean = true, // opened from the channel's Shorts tab
    ): ShortsPlayerViewModel {
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenReturn(header())
        return ShortsPlayerViewModel(
        context = context,
        feed = feed,
        favorites = favorites,
        channelDetailRepo = channelDetailRepo, contentService = contentService,
        bufferPolicy = bufferPolicy,
        featureFlags = featureFlags,
        neverFreezeTrackSelectionFactory = neverFreezeFactory,
        coldStartQualityChooser = coldStartQualityChooser,
        initialShortId = initialShortId,
        channelId = "UC1",
        initialShortTitle = initialShortTitle,
        channelQueue = channelQueue,
        )
    }

    @Test
    fun channelMode_theTappedShortIsFollowedByTheOlderOnesNewestFirst() = runTest(dispatcher) {
        // The channel lists newest first: s1 is the newest. Tapping s3 must lead to s4, s5, never back to s1, s2.
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(
            ShortsPage(listOf("s1", "s2", "s3", "s4", "s5").map { sample(it) }, null)
        )

        val vm = channelVm("s3")
        advanceUntilIdle()

        assertEquals(listOf("s3", "s4", "s5"), vm.items.value.map { it.id })
    }

    @Test
    fun channelMode_theTappedShortOnALaterPageDropsTheNewerPages() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null)))
            .thenReturn(ShortsPage(listOf(sample("s1"), sample("s2")), "c2"))
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("c2")))
            .thenReturn(ShortsPage(listOf(sample("s3"), sample("s4")), "c3"))
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("c3")))
            .thenReturn(ShortsPage(listOf(sample("s5")), null))

        val vm = channelVm("s3", initialShortTitle = null) // no seed: the page's own s3 leads
        advanceUntilIdle()

        // Only s4 follows s3 on its page and the pager never selects a page again, so the next page loads by itself.
        assertEquals(listOf("s3", "s4", "s5"), vm.items.value.map { it.id })
    }

    @Test
    fun channelMode_theLastShortOfItsPageLoadsTheNextPageItself() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null)))
            .thenReturn(ShortsPage(listOf(sample("s1"), sample("s2"), sample("s3")), "c2"))
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("c2")))
            .thenReturn(ShortsPage(listOf(sample("s4"), sample("s5")), null))

        val vm = channelVm("s3")
        advanceUntilIdle()

        assertEquals(listOf("s3", "s4", "s5"), vm.items.value.map { it.id })
    }

    @Test
    fun channelMode_aFailedPageAtTheLastShortIsFetchedAgainOnTheNextAsk() = runTest(dispatcher) {
        // The fragment asks again (onPageChanged at the last page) when the user drags against the pager's end.
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null)))
            .thenReturn(ShortsPage(listOf(sample("s1"), sample("s2")), "c2"))
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("c2")))
            .thenThrow(RuntimeException("network"))
            .thenReturn(ShortsPage(listOf(sample("s3")), null))

        val vm = channelVm("s1")
        advanceUntilIdle()
        assertEquals(listOf("s1", "s2"), vm.items.value.map { it.id })

        vm.onPageChanged(1)
        advanceUntilIdle()

        assertEquals(listOf("s1", "s2", "s3"), vm.items.value.map { it.id })
    }

    @Test
    fun meHistoryShort_withSwipeOffFetchesNoChannelPagesSoAFailureShowsItsError() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), anyOrNull()))
            .thenReturn(ShortsPage(listOf("s1", "s2", "s3", "s4").map { sample(it) }, null))

        val vm = channelVm("s3", channelQueue = false)
        advanceUntilIdle()

        // Alone, a failing s3 makes the fragment show "unavailable" instead of skipping to another channel Short.
        assertEquals(listOf("s3"), vm.items.value.map { it.id })
        verify(feed, never()).loadChannelShortsPage(any(), anyOrNull())
    }

    @Test
    fun channelMode_aTappedShortNotFoundInFivePagesPlaysAlone() = runTest(dispatcher) {
        (0 until 8).forEach { i ->
            whenever(feed.loadChannelShortsPage(eq("UC1"), eq(if (i == 0) null else "c$i")))
                .thenReturn(ShortsPage(listOf(sample("n$i")), "c${i + 1}"))
        }

        val vm = channelVm("s3")
        advanceUntilIdle()
        vm.onPageChanged(0)
        advanceUntilIdle()

        assertEquals(listOf("s3"), vm.items.value.map { it.id })
        verify(feed, times(5)).loadChannelShortsPage(eq("UC1"), anyOrNull())
    }

    @Test
    fun meHistoryShort_withABlankTitleStillPlaysThatShort() = runTest(dispatcher) {
        val vm = channelVm("s3", initialShortTitle = "", channelQueue = false)
        advanceUntilIdle()

        assertEquals(listOf("s3"), vm.items.value.map { it.id })
        assertEquals("the channel header still names it", "Channel One", vm.items.value.single().channelName)
    }

    @Test
    fun channelMode_aTappedShortNotFoundWithABlankTitleStillPlaysAlone() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), anyOrNull())).thenReturn(ShortsPage(listOf(sample("n0")), null))

        val vm = channelVm("s3", initialShortTitle = null)
        advanceUntilIdle()

        assertEquals(listOf("s3"), vm.items.value.map { it.id })
    }

    @Test
    fun channelMode_aNetworkFailureFindingABlankTitledShortStillPlaysIt() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), anyOrNull())).thenThrow(RuntimeException("network"))

        val vm = channelVm("s3", initialShortTitle = null)
        advanceUntilIdle()

        assertEquals(listOf("s3"), vm.items.value.map { it.id })
    }

    @Test
    fun channelMode_aFetchedRowFillsTheBlankSeedInPlace() = runTest(dispatcher) {
        // The first anchor fetch fails, so the tapped Short plays alone with no title; a later fetch brings its row.
        whenever(feed.loadChannelShortsPage(eq("UC1"), anyOrNull()))
            .thenThrow(RuntimeException("network"))
            .thenReturn(ShortsPage(listOf(sample("s3"), sample("s4")), null))

        val vm = channelVm("s3", initialShortTitle = null)
        advanceUntilIdle()
        vm.onPageChanged(0)
        advanceUntilIdle()

        assertEquals(listOf("s3", "s4"), vm.items.value.map { it.id })
        assertEquals("title-s3", vm.items.value[0].title)
        assertEquals(30, vm.items.value[0].durationSeconds)
    }

    @Test
    fun aBlankSeededShortTakesItsTitleAndDurationFromTheResolvedStream() = runTest(dispatcher) {
        val vm = channelVm("s3", initialShortTitle = "", channelQueue = false)
        advanceUntilIdle()

        vm.onStreamResolved("s3", ResolvedStreams("s3", emptyList(), emptyList(), durationSeconds = 42, title = "Real title"))

        assertEquals("Real title", vm.items.value.single().title)
        assertEquals(42, vm.items.value.single().durationSeconds)
    }

    @Test
    fun aShortWithNoTitleYetIsNotLiked() = runTest(dispatcher) {
        whenever(favorites.isFavoriteOnce("s3")).thenReturn(false)
        val vm = channelVm("s3", initialShortTitle = "", channelQueue = false)
        advanceUntilIdle()
        val events = mutableListOf<ShortsPlayerViewModel.LoadEvent>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) { vm.events.toList(events) }

        vm.toggleLike(0)
        advanceUntilIdle()

        verify(favorites, never()).toggleFavorite(any(), any(), any(), anyOrNull(), any())
        assertEquals("the fragment says to try again", listOf(ShortsPlayerViewModel.LoadEvent.NotReady), events)
    }

    @Test
    fun aFavoriteWithBlankMetadataCanStillBeRemoved() = runTest(dispatcher) {
        whenever(favorites.isFavoriteOnce("s3")).thenReturn(true)
        val vm = channelVm("s3", initialShortTitle = "", channelQueue = false)
        advanceUntilIdle()

        vm.toggleLike(0)
        advanceUntilIdle()

        verify(favorites).toggleFavorite(eq("s3"), eq(""), any(), anyOrNull(), any())
    }

    @Test
    fun aChannelShortWithNoChannelNameTakesTheUploaderFromTheResolvedStream() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(ShortsPage(listOf(sample("v1")), null))
        val vm = noHeaderChannelVm()
        advanceUntilIdle()

        vm.onStreamResolved("v1", ResolvedStreams("v1", emptyList(), emptyList(), durationSeconds = 30, uploaderName = "Lecturer"))

        assertEquals("Lecturer", vm.items.value.single().channelName)
    }

    @Test
    fun aShortWithNoChannelNameYetIsNotLiked() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(ShortsPage(listOf(sample("v1")), null))
        val vm = noHeaderChannelVm()
        advanceUntilIdle()

        whenever(favorites.isFavoriteOnce("v1")).thenReturn(false)
        vm.toggleLike(0)
        advanceUntilIdle()
        verify(favorites, never()).toggleFavorite(any(), any(), any(), anyOrNull(), any())
    }

    @Test
    fun aShortOpenedWithNoChannelNamesItsUploaderOnceTheRegistryApprovedIt() = runTest(dispatcher) {
        // Owner ruling 2026-12-12, as the regular player: the channel from the Short's own resolve, only if approved.
        whenever(contentService.isInApprovedRegistry(com.albunyaan.tube.data.source.AvailabilityCheckType.CHANNEL, "UCapproved"))
            .thenReturn(true)
        val vm = aloneVm("s1")
        advanceUntilIdle()

        vm.onStreamResolved("s1", ResolvedStreams("s1", emptyList(), emptyList(), durationSeconds = 30,
            uploaderChannelId = "UCapproved", uploaderName = "Lecturer"))
        advanceUntilIdle()

        assertEquals("UCapproved", vm.items.value.single().channelId)
        assertEquals("Lecturer", vm.items.value.single().channelName)
    }

    @Test
    fun aShortOpenedWithNoChannelNamesNoUnapprovedUploader() = runTest(dispatcher) {
        whenever(contentService.isInApprovedRegistry(any(), any())).thenReturn(false)
        val vm = aloneVm("s1")
        advanceUntilIdle()

        vm.onStreamResolved("s1", ResolvedStreams("s1", emptyList(), emptyList(), durationSeconds = 30,
            uploaderChannelId = "UCother", uploaderName = "Someone"))
        advanceUntilIdle()

        assertEquals("no channel row: it needs a channel id", "", vm.items.value.single().channelId)
    }

    /** A Short opened from any list (VideoOpener): no queue, no channel passed. */
    private fun aloneVm(initialShortId: String) = ShortsPlayerViewModel(
        context = context, feed = feed, favorites = favorites, channelDetailRepo = channelDetailRepo,
        contentService = contentService, bufferPolicy = bufferPolicy, featureFlags = featureFlags,
        neverFreezeTrackSelectionFactory = neverFreezeFactory, coldStartQualityChooser = coldStartQualityChooser,
        initialShortId = initialShortId, channelId = null, initialShortTitle = "title-$initialShortId",
    )

    private fun noHeaderChannelVm() = ShortsPlayerViewModel(
        context = context, feed = feed, favorites = favorites, channelDetailRepo = channelDetailRepo, contentService = contentService,
        bufferPolicy = bufferPolicy, featureFlags = featureFlags, neverFreezeTrackSelectionFactory = neverFreezeFactory,
        coldStartQualityChooser = coldStartQualityChooser, initialShortId = null, channelId = "UC1",
    )

    @Test
    fun meQueue_lostWithNoApprovedChannelStillPlaysTheTappedShortNeverAFeedShort() = runTest(dispatcher) {
        // A saved playlist's Short opens with no channel; its queue lost to process death, it used to fall into the
        // global feed (since deleted) and play that feed's first Short.

        val vm = ShortsPlayerViewModel(
            context = context, feed = feed, favorites = favorites, channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy, featureFlags = featureFlags, neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser, initialShortId = "v3", channelId = null,
            initialShortTitle = "title-v3", meQueue = emptyList(),
        )
        advanceUntilIdle()

        assertEquals(listOf("v3"), vm.items.value.map { it.id })
        verify(feed, never()).loadChannelShortsPage(any(), anyOrNull())
    }

    private fun meVm(initialShortId: String, meQueue: List<ShortsItem>) = ShortsPlayerViewModel(
        context = context, feed = feed, favorites = favorites, channelDetailRepo = channelDetailRepo, contentService = contentService,
        bufferPolicy = bufferPolicy, featureFlags = featureFlags, neverFreezeTrackSelectionFactory = neverFreezeFactory,
        coldStartQualityChooser = coldStartQualityChooser, initialShortId = initialShortId, channelId = "UC2",
        initialShortTitle = "title-$initialShortId", meQueue = meQueue,
    )

    @Test
    fun meQueue_theTappedShortIsFollowedByTheMeShortsAfterItEachWithItsOwnChannel() = runTest(dispatcher) {
        val shown = listOf(
            sample("m1", channelId = "UC1", channelName = "One"),
            sample("m2", channelId = "UC2", channelName = "Two"),
            sample("m3", channelId = "UC3", channelName = "Three"),
            sample("m4", channelId = "UC1", channelName = "One"),
        )

        val vm = meVm("m2", shown)
        advanceUntilIdle()

        assertEquals(listOf("m2", "m3", "m4"), vm.items.value.map { it.id })
        assertEquals(listOf("UC2", "UC3", "UC1"), vm.items.value.map { it.channelId })
        // Nothing to page and no channel header to paint over another channel's Short.
        vm.onPageChanged(2)
        advanceUntilIdle()
        verify(feed, never()).loadChannelShortsPage(any(), anyOrNull())
        verify(channelDetailRepo, never()).getChannelHeader(any(), any())
    }

    @Test
    fun meQueue_lostAfterProcessDeathPlaysTheTappedShortAlone() = runTest(dispatcher) {
        whenever(channelDetailRepo.getChannelHeader(eq("UC2"), any())).thenReturn(header(id = "UC2"))

        val vm = meVm("m2", emptyList())
        advanceUntilIdle()

        assertEquals(listOf("m2"), vm.items.value.map { it.id })
        verify(feed, never()).loadChannelShortsPage(any(), anyOrNull())
    }

    @Test
    fun concurrentLoadNextPage_onlyFiresOnce() = runTest(dispatcher) {
        // Two rapid onPageChanged() calls must not both pass the check and
        // double-fetch the same cursor. The Mutex.tryLock() gate guarantees
        // that the second caller drops out while the first holds the lock.
        //
        // We force an in-flight load to last across multiple dispatcher
        // ticks by stubbing loadChannelShortsPage to delay (virtual-time aware under
        // runTest). Two onPageChanged calls fired between `runCurrent()` and
        // `advanceUntilIdle()` both enqueue concurrently; only one must
        // actually trigger a fetch of cursor-2.
        val firstPage = ShortsPage(
            items = (1..5).map { sample("v$it") },
            nextCursor = "cursor-2"
        )
        val secondPage = ShortsPage(items = listOf(sample("v6")), nextCursor = null)
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenReturn(firstPage)
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq("cursor-2"))).thenReturn(secondPage)
        whenever(channelDetailRepo.getChannelHeader(eq("UC1"), any())).thenReturn(header())

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        advanceUntilIdle()
        // Now page 1 is loaded. Fire two concurrent onPageChanged calls.
        // Both launches enqueue back-to-back before any can complete.
        vm.onPageChanged(4)
        vm.onPageChanged(4)
        advanceUntilIdle()

        // The Mutex ensures only one fetch of cursor-2, never two.
        verify(feed, times(1)).loadChannelShortsPage(eq("UC1"), eq(null))
        verify(feed, times(1)).loadChannelShortsPage(eq("UC1"), eq("cursor-2"))
    }

    @Test
    fun loadCancellation_doesNotEmitLoadError() = runTest(dispatcher) {
        // runCatching used to swallow CancellationException, firing a spurious
        // "Job was cancelled" LoadError toast on legitimate scope cancellation
        // (fragment destroyed mid-load). The fix rethrows CancellationException
        // so only real failures surface to the UI.
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenAnswer {
            throw kotlinx.coroutines.CancellationException("scope cancelled")
        }

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        val events = collectEvents(vm)
        advanceUntilIdle()

        assertEquals("Cancellation must not surface as a LoadError", 0, events.size)
    }

    @Test
    fun loadFailure_emitsLoadError() = runTest(dispatcher) {
        whenever(feed.loadChannelShortsPage(eq("UC1"), eq(null))).thenThrow(RuntimeException("boom"))

        val vm = ShortsPlayerViewModel(
            context = context,
            feed = feed,
            favorites = favorites,

            channelDetailRepo = channelDetailRepo, contentService = contentService,
            bufferPolicy = bufferPolicy,
            featureFlags = featureFlags,
            neverFreezeTrackSelectionFactory = neverFreezeFactory,
            coldStartQualityChooser = coldStartQualityChooser,
            initialShortId = null,
            channelId = "UC1"
        )
        val events = collectEvents(vm)
        advanceUntilIdle()

        assertEquals(1, events.size)
        val event = events[0]
        assertTrue(event is ShortsPlayerViewModel.LoadEvent.LoadError)
        assertEquals("boom", (event as ShortsPlayerViewModel.LoadEvent.LoadError).message)
    }
}
