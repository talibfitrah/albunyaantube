package com.albunyaan.tube.ui.player

import com.albunyaan.tube.R
import com.albunyaan.tube.download.DownloadEntry
import com.albunyaan.tube.download.DownloadFileMetadata
import com.albunyaan.tube.download.DownloadRequest
import com.albunyaan.tube.download.DownloadStatus
import com.albunyaan.tube.util.NetworkMonitor
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.mockito.kotlin.doAnswer
import org.mockito.kotlin.doReturn
import org.mockito.kotlin.doSuspendableAnswer
import org.mockito.kotlin.mock
import org.mockito.kotlin.stub
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * Offline downloads (1.0.3, R1/R2): a completed download plays inside FitrahTube's
 * own player from its local file — the Android counterpart of iOS's OfflineResolver
 * (PlayerScreen.swift:141-158). No stream resolution, no metadata fetch, no queue.
 * Replaces the 2026-10-14 RED test that pinned the external-app hand-off.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class PlayerViewModelDownloadPlaybackTest {

    @get:Rule val tmp = TemporaryFolder()

    private val testDispatcher = StandardTestDispatcher()
    private val streams = FakePlayerRepository()
    private val metadata = FakeExtractorClient()
    private val downloads = FakeDownloadRepository()
    private val favorites = FakeFavoritesRepository()

    @Before fun setUp() = Dispatchers.setMain(testDispatcher)

    @After fun tearDown() = Dispatchers.resetMain()

    private fun completed(
        id: String,
        videoId: String,
        file: File,
        audioOnly: Boolean = false,
        status: DownloadStatus = DownloadStatus.COMPLETED,
        channelId: String? = null,
    ) = DownloadEntry(
        request = DownloadRequest(
            id = id, title = "Request title", videoId = videoId, audioOnly = audioOnly,
            thumbnailUrl = "https://i.example/t.jpg", channelId = channelId,
        ),
        status = status,
        progress = 100,
        filePath = file.absolutePath,
        metadata = DownloadFileMetadata(
            sizeBytes = file.length(), completedAtMillis = 0L,
            mimeType = if (audioOnly) "audio/mp4" else "video/mp4", title = "Lecture",
        ),
    )

    private fun noNetwork() {
        assertEquals("stream resolution must not run for a download", 0, streams.resolveCallCount)
        assertEquals("metadata fetch must not run for a download", 0, metadata.calls)
    }

    @Test fun `a completed download plays from its local file with no network and no queue`() = runTest {
        val file = tmp.newFile("v1.mp4")
        downloads.entries.value = listOf(completed("d1", "v1", file))
        val vm = createViewModel()

        vm.loadDownload("d1")
        advanceUntilIdle()

        val state = vm.state.value
        val ready = state.streamState as StreamState.Ready
        val uri = file.toURI().toString()
        assertEquals("v1", ready.streamId)
        assertEquals(uri, ready.selection.video?.url)
        assertEquals(uri, ready.selection.audio.url)
        assertTrue("no captions to fetch offline", ready.selection.resolved.subtitleTracks.isEmpty())
        assertTrue(state.playingDownload)
        assertFalse(state.audioOnly)
        assertEquals("Lecture", state.currentItem?.title)
        assertEquals("https://i.example/t.jpg", state.currentItem?.thumbnailUrl)
        assertTrue(state.upNext.isEmpty())
        assertFalse(state.hasNext)
        assertFalse(state.hasPrevious)
        noNetwork()
    }

    @Test fun `an audio-only download plays as audio`() = runTest {
        val file = tmp.newFile("a1.m4a")
        downloads.entries.value = listOf(completed("d2", "a1", file, audioOnly = true))
        val vm = createViewModel()

        vm.loadDownload("d2")
        advanceUntilIdle()

        val ready = vm.state.value.streamState as StreamState.Ready
        assertTrue(vm.state.value.audioOnly)
        assertNull(ready.selection.video)
        assertEquals(file.toURI().toString(), ready.selection.audio.url)
        noNetwork()
    }

    @Test fun `a missing file shows the unavailable error and never goes online`() = runTest {
        val file = File(tmp.root, "gone.mp4")
        downloads.entries.value = listOf(completed("d3", "v3", file))
        val vm = createViewModel()

        vm.loadDownload("d3")
        advanceUntilIdle()

        assertEquals(StreamState.Error(R.string.player_stream_unavailable), vm.state.value.streamState)
        noNetwork()
    }

    @Test fun `an unknown download shows the unavailable error`() = runTest {
        val vm = createViewModel()

        vm.loadDownload("nope")
        advanceUntilIdle()

        assertEquals(StreamState.Error(R.string.player_stream_unavailable), vm.state.value.streamState)
        noNetwork()
    }

    @Test fun `retry and refresh re-read the local file and never go online`() = runTest {
        val file = tmp.newFile("v4.mp4")
        downloads.entries.value = listOf(completed("d4", "v4", file))
        val vm = createViewModel()
        vm.loadDownload("d4")
        advanceUntilIdle()

        vm.forceRefreshForAutoRecovery()
        advanceUntilIdle()
        assertTrue(vm.state.value.streamState is StreamState.Ready)

        // Deleted or expired while open: the next re-read shows the error, never a stream.
        file.delete()
        vm.retryCurrentStream()
        advanceUntilIdle()

        assertEquals(StreamState.Error(R.string.player_stream_unavailable), vm.state.value.streamState)
        noNetwork()
    }

    @Test fun `a player restored after process death waits for the repository's startup load`() = runTest {
        // The OS restores PlayerFragment with its downloadId before DefaultDownloadRepository's
        // init has listed the files; refreshPersistedDownloads() waits for that load.
        val file = tmp.newFile("v5.mp4")
        downloads.listedOnRefresh = listOf(completed("d5", "v5", file))
        val vm = createViewModel()

        vm.loadDownload("d5")
        advanceUntilIdle()

        val ready = vm.state.value.streamState as StreamState.Ready
        assertEquals(file.toURI().toString(), ready.selection.audio.url)
        assertEquals("Lecture", vm.state.value.currentItem?.title)
        noNetwork()
    }

    @Test fun `a failed entry listed first does not hide the completed download`() = runTest {
        val file = tmp.newFile("v6.mp4")
        downloads.entries.value = listOf(
            completed("failed", "v6", File(tmp.root, "none.m4a"), audioOnly = true, status = DownloadStatus.FAILED),
            completed("done", "v6", file),
        )
        val vm = createViewModel()

        vm.loadVideo(videoId = "v6")
        advanceUntilIdle()

        // The streaming player's Download button opens this entry (PlayerFragment.updateDownloadControls).
        assertEquals("done", vm.state.value.currentDownload?.request?.id)
        assertEquals(DownloadStatus.COMPLETED, vm.state.value.currentDownload?.status)
    }

    @Test fun `an active download is not hidden behind an older failed one`() = runTest {
        // Otherwise the streaming player's Download button stays on the quality picker and a
        // second tap enqueues a duplicate.
        for (active in listOf(DownloadStatus.QUEUED, DownloadStatus.RUNNING, DownloadStatus.PAUSED)) {
            downloads.entries.value = listOf(
                completed("failed", "v7", File(tmp.root, "none.m4a"), audioOnly = true, status = DownloadStatus.FAILED),
                completed("active", "v7", File(tmp.root, "partial.mp4"), status = active),
            )
            val vm = createViewModel()

            vm.loadVideo(videoId = "v7")
            advanceUntilIdle()

            assertEquals("$active", "active", vm.state.value.currentDownload?.request?.id)
        }
    }

    @Test fun `a completed download still wins over an active one`() = runTest {
        val file = tmp.newFile("v8.mp4")
        downloads.entries.value = listOf(
            completed("active", "v8", File(tmp.root, "partial8.mp4"), status = DownloadStatus.RUNNING),
            completed("done", "v8", file),
        )
        val vm = createViewModel()

        vm.loadVideo(videoId = "v8")
        advanceUntilIdle()

        assertEquals("done", vm.state.value.currentDownload?.request?.id)
    }

    // Stage 1346 C1 / stage 5 F6: a saved lecture used to favourite with a blank channel and
    // 0:00, which the server rejects (400) and sync then drops without a word.
    @Test fun `a download keeps the channel and duration the streaming player knows`() = runTest {
        val vm = createViewModel()
        vm.loadVideo(videoId = "lec9", title = "Lecture", channelName = "Lecturer", durationSeconds = 1800)
        advanceUntilIdle()

        vm.downloadCurrent(targetHeight = 360)

        val request = downloads.enqueued.single()
        assertEquals("Lecturer", request.channelName)
        assertEquals(1800, request.durationSeconds)
    }

    @Test fun `a saved lecture favourites with its channel and duration`() = runTest {
        val file = tmp.newFile("v10.mp4")
        val entry = completed("d10", "v10", file)
        downloads.entries.value = listOf(
            entry.copy(request = entry.request.copy(channelName = "Lecturer", durationSeconds = 1800))
        )
        val vm = createViewModel()
        vm.loadDownload("d10")
        advanceUntilIdle()

        vm.toggleFavorite()
        advanceUntilIdle()

        assertEquals(Triple("v10", "Lecturer", 1800), favorites.toggled.single())
    }

    // 1.0.4 A9 (R3 local-first): Home, Search, Favorites, History, Me, a channel tab and a deep link
    // all open a single video through loadVideo. A saved copy plays from its file, as from Downloads.
    @Test fun `opening a saved video from any entry point plays the local file`() = runTest {
        val file = tmp.newFile("v11.mp4")
        downloads.entries.value = listOf(completed("d11", "v11", file))
        val vm = createViewModel()

        vm.loadVideo(videoId = "v11", title = "From Home", channelName = "Lecturer")
        advanceUntilIdle()

        val ready = vm.state.value.streamState as StreamState.Ready
        assertTrue(vm.state.value.playingDownload)
        assertEquals(file.toURI().toString(), ready.selection.video?.url)
        noNetwork()
    }

    // The first open of a process (Home after launch, a cold deep link, a restored player) comes
    // before DefaultDownloadRepository's startup load has listed the saved files.
    @Test fun `the first open of a process waits for the saved files to be listed`() = runTest {
        val file = tmp.newFile("v14.mp4")
        val load = kotlinx.coroutines.CompletableDeferred<Unit>()
        downloads.startupLoad = load
        val vm = createViewModel()

        vm.loadVideo(videoId = "v14")
        downloads.entries.value = listOf(completed("d14", "v14", file)) // what the startup load finds
        load.complete(Unit)
        advanceUntilIdle()

        assertTrue(vm.state.value.playingDownload)
        noNetwork()
    }

    // Stage 9 r2: while the first open waits, the player shows its Loading surface for this video, never
    // "No video is currently playing." (which is what an unset currentItem renders).
    @Test fun `the first open shows a loading state for the video while it waits`() = runTest {
        downloads.startupLoad = kotlinx.coroutines.CompletableDeferred<Unit>()
        val vm = createViewModel()

        vm.loadVideo(videoId = "v23", title = "Lecture 23", channelName = "Lecturer")
        testScheduler.runCurrent()

        assertEquals(StreamState.Loading, vm.state.value.streamState)
        assertEquals("v23", vm.state.value.currentItem?.streamId)
        assertEquals("Lecture 23", vm.state.value.currentItem?.title)
    }

    // 1.0.4 round 2: a copy saved before the channel name was kept (or saved blank from a
    // standalone playlist) lost the heart once Home opened it locally. The entry point knows the name.
    @Test fun `a local-first open keeps the entry point's channel and duration for the favourite`() = runTest {
        downloads.entries.value = listOf(completed("d15", "v15", tmp.newFile("v15.mp4")))
        val vm = createViewModel()

        vm.loadVideo(videoId = "v15", title = "From Home", channelName = "Lecturer", durationSeconds = 1800)
        advanceUntilIdle()
        assertTrue(vm.state.value.playingDownload)
        assertTrue("the heart shows for a known channel", vm.state.value.canFavorite)

        vm.toggleFavorite()
        advanceUntilIdle()

        assertEquals(Triple("v15", "Lecturer", 1800), favorites.toggled.single())
    }

    // Round 4 (review m3): with no channel name anywhere (Home's live cards carry none), a favourite
    // would be sent blank, rejected with a 400 and dropped by sync. The 1.0.3 rule hides the heart.
    @Test fun `a streamed item with no channel name anywhere offers no favourite`() = runTest {
        val vm = createViewModel()

        vm.loadVideo(videoId = "live1", title = "Live")
        advanceUntilIdle()

        assertFalse(vm.state.value.playingDownload)
        assertFalse("no channel name is known", vm.state.value.canFavorite)

        val named = createViewModel()
        named.loadVideo(videoId = "lec21", title = "Lecture", channelName = "Lecturer")
        advanceUntilIdle()
        assertTrue(named.state.value.canFavorite)
    }

    // Round 7: a title nothing filled in (no resolve title, no metadata) is the same 400, so no heart either.
    @Test fun `a streamed item with no title anywhere offers no favourite`() = runTest {
        val vm = createViewModel()

        vm.loadVideo(videoId = "lec22", title = "", channelName = "Lecturer")
        advanceUntilIdle()

        assertFalse("no title is known", vm.state.value.canFavorite)
        assertFalse("nor a download", vm.downloadCurrent())
    }

    // Round 4 (review m6): the first open waits for the startup load at most 2 s, then streams.
    @Test fun `a startup load that never ends holds the first open for 2 s at most`() = runTest {
        downloads.startupLoad = kotlinx.coroutines.CompletableDeferred<Unit>() // never completes
        val vm = createViewModel()

        vm.loadVideo(videoId = "v22")
        testScheduler.advanceTimeBy(1_999)
        testScheduler.runCurrent()
        assertEquals("still waiting", 0, streams.resolveCallCount)
        testScheduler.advanceTimeBy(2)
        testScheduler.runCurrent()

        assertTrue("streams after the 2 s cap", streams.resolveCallCount > 0)
        assertFalse(vm.state.value.playingDownload)
    }

    // Cubic r5 #9: the first open's wait was never cancelled, so its late call replaced a newer open.
    @Test fun `a newer open during the first open's wait is never replaced by it`() = runTest {
        downloads.startupLoad = kotlinx.coroutines.CompletableDeferred<Unit>() // never completes: the 2 s cap
        val vm = createViewModel()
        vm.loadVideo(videoId = "v24")
        testScheduler.advanceTimeBy(1_000)
        testScheduler.runCurrent()

        vm.loadVideo(videoId = "v25")                                    // a second into v24's wait
        advanceUntilIdle()

        assertEquals("the newer open stays", "v25", vm.state.value.currentItem?.streamId)
        assertFalse("the replaced open never resolves", "v24" in streams.resolvedVideoIds)
    }

    // ...and the view recreated in that wait (onViewCreated loads again) waits for the files itself: its open is local-first
    // too, and the first open's late call never re-loads on top of it.
    @Test fun `a view recreated during the first open's wait still plays the saved copy`() = runTest {
        val load = kotlinx.coroutines.CompletableDeferred<Unit>()
        downloads.startupLoad = load
        val vm = createViewModel()
        vm.loadVideo(videoId = "v26")
        testScheduler.runCurrent()

        vm.onPlayerViewDestroyed()
        vm.loadVideo(videoId = "v26")                                    // onViewCreated again, the files still being listed
        downloads.entries.value = listOf(completed("d26", "v26", tmp.newFile("v26.mp4")))
        load.complete(Unit)
        advanceUntilIdle()

        assertTrue(vm.state.value.playingDownload)
        noNetwork()
    }

    @Test fun `a saved video copy wins over an audio-only one, and a missing file streams`() = runTest {
        val video = tmp.newFile("v12.mp4")
        downloads.entries.value = listOf(
            completed("audio", "v12", tmp.newFile("v12.m4a"), audioOnly = true),
            completed("video", "v12", video),
            completed("gone", "v13", File(tmp.root, "v13.mp4")),
        )
        val vm = createViewModel()

        vm.loadVideo(videoId = "v12")
        advanceUntilIdle()
        assertEquals(video.toURI().toString(), (vm.state.value.streamState as StreamState.Ready).selection.video?.url)

        val streaming = createViewModel()
        streaming.loadVideo(videoId = "v13")
        advanceUntilIdle()
        assertFalse("a deleted file never blocks the stream", streaming.state.value.playingDownload)
        assertTrue(streams.resolveCallCount > 0)
    }

    // Stage 3 M6: R3 is about saving, not about forcing audio. Online an audio-only copy would hide the video, its
    // quality, cast and Up Next; it stands in for the video only when nothing can stream.
    @Test fun `an audio-only copy plays only offline, and online the video streams`() = runTest {
        downloads.entries.value = listOf(completed("d16", "v16", tmp.newFile("v16.m4a"), audioOnly = true))

        val vm = createViewModel()
        vm.loadVideo(videoId = "v16", title = "From Home", channelName = "Lecturer")
        advanceUntilIdle()
        assertFalse("online, the video streams", vm.state.value.playingDownload)
        assertTrue(streams.resolveCallCount > 0)

        online = false
        val offline = createViewModel()
        offline.loadVideo(videoId = "v16", title = "From Home", channelName = "Lecturer")
        advanceUntilIdle()
        assertTrue("offline, the saved audio plays", offline.state.value.playingDownload)
        assertTrue(offline.state.value.audioOnly)
    }

    // Cubic r4: startDownload set audio-only from the saved copy and leaveDownload kept it, so after an audio-only copy
    // played offline the next online stream opened audio-only too (stage 3 M6: online, the video streams).
    @Test fun `an audio-only copy played offline leaves the next online stream as video`() = runTest {
        downloads.entries.value = listOf(completed("d18", "v18", tmp.newFile("v18.m4a"), audioOnly = true))
        online = false
        val vm = createViewModel()
        vm.loadVideo(videoId = "v18")
        advanceUntilIdle()
        assertTrue("offline, the saved audio plays", vm.state.value.audioOnly)

        online = true
        vm.loadVideo(videoId = "v19")
        advanceUntilIdle()

        assertFalse(vm.state.value.playingDownload)
        assertFalse("online, the next video streams with its picture", vm.state.value.audioOnly)
    }

    // Stage 9 r3 (Cubic): loadDownload's local-file flag outlived it, so a later stream (the view recreated after the
    // saved copy was deleted) re-read the gone file: "not available", with Retry, Cast, Quality and Up Next hidden.
    @Test fun `a stream after a local file plays the stream`() = runTest {
        val file = tmp.newFile("v17.mp4")
        downloads.entries.value = listOf(completed("d17", "v17", file))
        streams.resolvedStreams = com.albunyaan.tube.data.extractor.ResolvedStreams(
            streamId = "v17",
            videoTracks = listOf(com.albunyaan.tube.data.extractor.VideoTrack("https://v.test/v17", "video/mp4", 640, 360, 1, "360p", 30, isVideoOnly = false)),
            audioTracks = listOf(com.albunyaan.tube.data.extractor.AudioTrack("https://a.test/v17", "audio/mp4", 128_000, "mp4a.40.2")),
            durationSeconds = 60,
        )
        val vm = createViewModel()
        vm.loadVideo(videoId = "v17")
        advanceUntilIdle()
        assertTrue(vm.state.value.playingDownload)

        file.delete()
        vm.loadVideo(videoId = "v17")                                    // the view recreated: no copy, so it streams
        advanceUntilIdle()

        assertFalse(vm.state.value.playingDownload)
        assertEquals("https://v.test/v17", (vm.state.value.streamState as StreamState.Ready).selection.video?.url)
    }

    // Owner ruling: a saved copy is played like a stream: what its uploader's channel hides, or a gone channel, does not.
    @Test fun `a saved copy its uploader's channel hides does not play, and offline it does`() = runTest {
        api.stub {
            onBlocking { getChannel("UClecturer") } doReturn retrofit2.Response.success(
                com.albunyaan.tube.data.source.api.RegistryEntry(excludedVideoIds = listOf("v20"))
            )
            onBlocking { getChannel("UCgone") } doReturn retrofit2.Response.error(410, okhttp3.ResponseBody.create(null, ""))
        }
        downloads.entries.value = listOf(
            completed("d20", "v20", tmp.newFile("v20.mp4"), channelId = "UClecturer"),
            completed("d21", "v21", tmp.newFile("v21.mp4"), channelId = "UCgone"),
        )
        val vm = createViewModel()

        vm.loadDownload("d20")
        advanceUntilIdle()
        assertEquals(StreamState.ContentUnavailable, vm.state.value.streamState)
        vm.loadVideo(videoId = "v21") // a list's local-first open
        advanceUntilIdle()
        assertEquals(StreamState.ContentUnavailable, vm.state.value.streamState)
        assertEquals("a hidden saved copy never streams instead", 0, streams.resolveCallCount)

        online = false
        val offline = createViewModel()
        offline.loadDownload("d20")
        advanceUntilIdle()
        assertTrue("offline, the saved copy plays", offline.state.value.streamState is StreamState.Ready)
    }

    // Ruling, specific beats general: a saved copy gets the stream gates in their order. The video's own 410 blocks
    // (a copy with no channel id too); a gone channel blocks only a video nothing approved on its own.
    @Test fun `a saved copy the video's own 410 or a gone channel hides does not play, unless the video is approved`() = runTest {
        val gone = retrofit2.Response.error<Unit>(410, okhttp3.ResponseBody.create(null, ""))
        api.stub {
            onBlocking { checkVideoAvailable("v22") } doReturn gone
            onBlocking { checkVideoAvailable("v23") } doReturn retrofit2.Response.success(Unit)
            onBlocking { checkVideoAvailable("v24") } doReturn retrofit2.Response.error(404, okhttp3.ResponseBody.create(null, ""))
            onBlocking { getChannel("UCgone") } doReturn retrofit2.Response.error(410, okhttp3.ResponseBody.create(null, ""))
        }
        downloads.entries.value = listOf(
            completed("d22", "v22", tmp.newFile("v22.mp4")),                       // saved before channel ids
            completed("d23", "v23", tmp.newFile("v23.mp4"), channelId = "UCgone"), // approved on its own
            completed("d24", "v24", tmp.newFile("v24.mp4"), channelId = "UCgone"), // only its gone channel answers
        )
        val vm = createViewModel(com.albunyaan.tube.data.source.RetrofitContentService(api, exclusions))

        vm.loadDownload("d22")
        advanceUntilIdle()
        assertEquals(StreamState.ContentUnavailable, vm.state.value.streamState)
        vm.loadDownload("d23")
        advanceUntilIdle()
        assertTrue("the video's own approval outranks its channel's 410", vm.state.value.streamState is StreamState.Ready)
        org.mockito.kotlin.verify(api, org.mockito.kotlin.times(1)).checkVideoAvailable("v23") // one HEAD, its answer reused
        vm.loadDownload("d24")
        advanceUntilIdle()
        assertEquals(StreamState.ContentUnavailable, vm.state.value.streamState)
    }

    @Test fun `a saved copy whose video check fails plays though its channel is gone`() = runTest {
        api.stub {
            onBlocking { checkVideoAvailable("v25") } doAnswer { throw java.io.IOException("backend down") }
            onBlocking { getChannel("UCgone") } doReturn retrofit2.Response.error(410, okhttp3.ResponseBody.create(null, ""))
        }
        downloads.entries.value = listOf(completed("d25", "v25", tmp.newFile("v25.mp4"), channelId = "UCgone"))
        val vm = createViewModel(com.albunyaan.tube.data.source.RetrofitContentService(api, exclusions))

        vm.loadDownload("d25")
        advanceUntilIdle()
        assertTrue("unknown is not 'not approved'", vm.state.value.streamState is StreamState.Ready)
    }

    @Test fun `a slow video check plays, and a copy with no channel id answers to its video alone`() = runTest {
        val gone = retrofit2.Response.error<Unit>(410, okhttp3.ResponseBody.create(null, ""))
        api.stub {
            onBlocking { checkVideoAvailable("v28") } doSuspendableAnswer { kotlinx.coroutines.delay(3_000); gone }
            onBlocking { checkVideoAvailable("v29") } doReturn retrofit2.Response.error(404, okhttp3.ResponseBody.create(null, ""))
            onBlocking { getChannel("UCgone") } doReturn retrofit2.Response.error(410, okhttp3.ResponseBody.create(null, ""))
        }
        downloads.entries.value = listOf(
            completed("d28", "v28", tmp.newFile("v28.mp4"), channelId = "UCgone"),
            completed("d29", "v29", tmp.newFile("v29.mp4")), // its 404 alone, no channel to block it
        )
        val vm = createViewModel(com.albunyaan.tube.data.source.RetrofitContentService(api, exclusions))

        vm.loadDownload("d28")
        advanceUntilIdle()
        assertTrue("a 3 s answer is past the 2 s wait: plays", vm.state.value.streamState is StreamState.Ready)
        vm.loadDownload("d29")
        advanceUntilIdle()
        assertTrue(vm.state.value.streamState is StreamState.Ready)
    }

    private val api = mock<com.albunyaan.tube.data.source.api.ContentApi>()
    private val exclusions = com.albunyaan.tube.data.source.Exclusions(
        api, { 0L }, kotlinx.coroutines.CoroutineScope(testDispatcher),
    )

    private var online = true
    private val network = mock<NetworkMonitor> { on { isCurrentlyOnline() } doAnswer { online } }

    private fun createViewModel(
        contentService: com.albunyaan.tube.data.source.ContentService = com.albunyaan.tube.data.source.FakeContentService(),
    ) = playerViewModel(
        repository = streams, downloadRepository = downloads, favoritesRepository = favorites, extractorClient = metadata,
        networkMonitor = network, exclusions = exclusions, contentService = contentService,
    )
}
