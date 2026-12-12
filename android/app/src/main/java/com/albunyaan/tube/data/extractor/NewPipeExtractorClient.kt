package com.albunyaan.tube.data.extractor

import android.os.SystemClock
import androidx.annotation.VisibleForTesting
import com.albunyaan.tube.BuildConfig
import com.albunyaan.tube.analytics.ExtractorMetricsReporter
import com.albunyaan.tube.data.extractor.cache.MetadataCache
import com.albunyaan.tube.data.model.ContentType
import java.io.IOException
import java.util.Locale
import java.util.regex.Pattern
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.schabi.newpipe.extractor.NewPipe
import org.schabi.newpipe.extractor.ServiceList
import org.schabi.newpipe.extractor.channel.ChannelInfo
import org.schabi.newpipe.extractor.exceptions.ContentNotAvailableException
import org.schabi.newpipe.extractor.exceptions.ExtractionException
import org.schabi.newpipe.extractor.linkhandler.ListLinkHandler
import org.schabi.newpipe.extractor.localization.ContentCountry
import org.schabi.newpipe.extractor.localization.Localization
import org.schabi.newpipe.extractor.playlist.PlaylistInfo
import org.schabi.newpipe.extractor.services.youtube.linkHandler.YoutubeChannelLinkHandlerFactory
import org.schabi.newpipe.extractor.services.youtube.linkHandler.YoutubePlaylistLinkHandlerFactory
import org.schabi.newpipe.extractor.services.youtube.linkHandler.YoutubeStreamLinkHandlerFactory
import org.schabi.newpipe.extractor.stream.DeliveryMethod
import org.schabi.newpipe.extractor.stream.StreamInfo
import org.schabi.newpipe.extractor.stream.StreamType

class NewPipeExtractorClient(
    // Typed as the abstract NewPipe [org.schabi.newpipe.extractor.downloader.Downloader]
    // so the Hilt graph can swap in [RateLimitedDownloader] (which wraps the
    // production [OkHttpDownloader]) without changing this client. The
    // wrapper enforces the global rate limit + cooldown gates per spec §4.4.
    private val downloader: org.schabi.newpipe.extractor.downloader.Downloader,
    private val cache: MetadataCache,
    private val metrics: ExtractorMetricsReporter,
    /** Raw InnerTube `/player` caller: its IOS_PRODUCER client streams what NewPipe's VISIONOS refuses. */
    private val playerClient: DubAudioEnumerator,
    /**
     * Clock provider for timestamps. Uses SystemClock.elapsedRealtime() by default
     * to match StreamModels.areUrlsExpired() which also uses elapsedRealtime().
     * This ensures URL TTL checks work correctly regardless of wall-clock changes.
     *
     * IMPORTANT: If the clock implementation is changed (e.g., from System.currentTimeMillis()
     * to SystemClock.elapsedRealtime()), increment [CACHE_TIMEBASE_VERSION] to invalidate
     * existing cache entries. Different time bases produce incompatible timestamps that
     * can cause incorrect TTL comparisons.
     *
     * For tests that inject a custom clock, ensure the injected clock uses a consistent
     * time base. The timebase version check in cache lookup will automatically invalidate
     * entries created with a different version.
     */
    private val clock: () -> Long = { SystemClock.elapsedRealtime() }
) : ExtractorClient {

    private val youtubeService = ServiceList.YouTube
    private val streamLinkHandlerFactory = YoutubeStreamLinkHandlerFactory.getInstance()
    private val channelLinkHandlerFactory = YoutubeChannelLinkHandlerFactory.getInstance()
    private val playlistLinkHandlerFactory = YoutubePlaylistLinkHandlerFactory.getInstance()
    private val localization = Localization.fromLocale(Locale.US)
    private val contentCountry = ContentCountry("US")
    private val streamCache = object : LinkedHashMap<String, CacheEntry<ResolvedStreams>>(
        MAX_STREAM_CACHE_SIZE, 0.75f, true // accessOrder=true for LRU
    ) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, CacheEntry<ResolvedStreams>>?): Boolean {
            return size > MAX_STREAM_CACHE_SIZE
        }
    }
    private val streamCacheLock = Any()

    init {
        initializeNewPipe()
    }

    /**
     * Resolve stream URLs for the given video.
     * @param forceRefresh If true, bypass cache and fetch fresh URLs (use for recovery from playback failures).
     *        Note: On forceRefresh, old cache is NOT removed before fetch - it's only replaced on success.
     *        This allows subsequent non-forceRefresh calls to still use cached data if the refresh failed.
     */
    suspend fun resolveStreams(videoId: String, forceRefresh: Boolean = false): ResolvedStreams? = withContext(Dispatchers.IO) {
        if (!YOUTUBE_ID_PATTERN.matcher(videoId).matches()) return@withContext null
        val now = clock()
        // Only use cache if not forcing refresh and entry has matching timebase version
        if (!forceRefresh) {
            val cached = synchronized(streamCacheLock) {
                streamCache[videoId]?.takeIf { entry ->
                    isStreamCacheUsable(
                        isLive = entry.value.isLive,
                        ageMillis = now - entry.timestamp,
                        timebaseMatches = entry.timebaseVersion == CACHE_TIMEBASE_VERSION,
                    )
                }
            }
            if (cached != null) {
                metrics.onCacheHit(ContentType.VIDEOS, 1)
                return@withContext cached.value
            }
        }
        // Don't remove cache entry before fetch - successful fetch will overwrite it,
        // and keeping it preserves fallback data if fresh fetch fails
        metrics.onCacheMiss(ContentType.VIDEOS, 1)
        val start = clock()
        // Stream resolution goes through NewPipe (below). The hand-rolled ANDROID_VR fast path
        // that used to run first was REMOVED on 2026-08-18: YouTube extended its GVS poToken
        // requirement to ANDROID_VR, so its URLs now serve ~60s of media and then 403 every
        // subsequent range request — the "Resolving stream…/Unable to recover playback" report.
        // The VR path still *resolved* fine (tracks and all), so it never fell through to here;
        // it just handed the player URLs that die a minute in.
        //
        // Verified rather than assumed (throwaway probe run against live YouTube, 2026-08-18,
        // plus on-device playback; see memory/youtube-403-at-60s-vr-potoken.md): appending a
        // backend-minted poToken to a VR URL still 403s, and so does sending one in the VR player
        // request — VR needs an Android-attested token this app cannot mint. NewPipeExtractor
        // 0.26.5's own extraction sustains past the boundary (HTTP 206 at t+70s) with NO poToken
        // provider registered at all, so the fix is to stop bypassing it. On-device this then
        // played 1:49+ on a 1080p SYNTH_ADAPTIVE source with zero 403s. yt-dlp now marks every
        // client GVS-poToken-required, so do not reintroduce a "token-free client" fast path.
        try {
            extractAndCache(videoId, start)
        } catch (c: CancellationException) {
            throw c
        } catch (throwable: Throwable) {
            // YouTube's InnerTube API sometimes omits visitorData on the first request
            // from a fresh session (new IP, no prior cookies). One transparent retry
            // with a fresh extractor instance usually succeeds because the second
            // request to YouTube gets a response that includes the field.
            if (throwable is ExtractionException &&
                throwable.message?.contains("visitorData", ignoreCase = true) == true
            ) {
                try {
                    extractAndCache(videoId, start)?.let { return@withContext it }
                } catch (cancellation: CancellationException) {
                    // Structured concurrency: never swallow cancellation. The outer
                    // catch path only rethrows CancellationException for the first
                    // attempt; the retry needs its own rethrow.
                    throw cancellation
                } catch (_: Throwable) {
                    // Retry also failed; fall through to normal error handling
                }
            }
            metrics.onStreamResolveFailure(videoId, throwable)
            if (throwable is IOException || throwable is ExtractionException) {
                throw throwable
            } else {
                throw ExtractionException("Unexpected stream extraction failure", throwable)
            }
        }
    }

    /**
     * One extraction: NewPipe first, then IOS_PRODUCER for anything it cannot stream. NewPipe 0.27.1 reads
     * streams from VISIONOS only, which answers UNPLAYABLE for made-for-kids videos; ANDROID, their old path,
     * went SABR-only (no URLs). Live probe 2026-12-11. Only that untyped refusal falls back: a bot check, a typed
     * verdict (private, age, geo, paid…) or a parse error is final, as on iOS.
     * Caches non-live results and records success. Null when nothing is playable.
     */
    private suspend fun extractAndCache(videoId: String, start: Long): ResolvedStreams? {
        val resolved = try {
            val extractor = youtubeService.getStreamExtractor(streamLinkHandlerFactory.fromId(videoId))
            // CRITICAL: Must call fetchPage() before getInfo() to get ALL video formats!
            extractor.fetchPage()
            StreamInfo.getInfo(extractor).toResolvedStreams(videoId, clock(), ExtractionClient.NEWPIPE_IOS)
        } catch (e: ContentNotAvailableException) {
            if (e.javaClass != ContentNotAvailableException::class.java) throw e
            producerStreams(videoId) ?: throw e
        } ?: producerStreams(videoId) ?: return null
        // Live is never cached — see isStreamCacheUsable.
        if (!resolved.isLive) {
            synchronized(streamCacheLock) { streamCache[videoId] = CacheEntry(resolved, resolved.urlGeneratedAt) }
        }
        metrics.onStreamResolveSuccess(videoId, clock() - start)
        return resolved
    }

    override suspend fun fetchVideoMetadata(ids: List<String>): Map<String, VideoMetadata> {
        return fetch(ContentType.VIDEOS, ids, cache::getVideo, cache::putVideo) { id ->
            loadVideoMetadata(id)
        }
    }

    override suspend fun fetchChannelMetadata(ids: List<String>): Map<String, ChannelMetadata> {
        return fetch(ContentType.CHANNELS, ids, cache::getChannel, cache::putChannel) { id ->
            loadChannelMetadata(id)
        }
    }

    override suspend fun fetchPlaylistMetadata(ids: List<String>): Map<String, PlaylistMetadata> {
        return fetch(ContentType.PLAYLISTS, ids, cache::getPlaylist, cache::putPlaylist) { id ->
            loadPlaylistMetadata(id)
        }
    }

    private suspend fun <T> fetch(
        type: ContentType,
        ids: List<String>,
        cacheReader: (String, Long) -> T?,
        cacheWriter: (String, T, Long) -> Unit,
        loader: suspend (String) -> T?
    ): Map<String, T> {
        if (ids.isEmpty()) return emptyMap()
        val now = clock()
        val result = mutableMapOf<String, T>()
        val misses = mutableListOf<String>()
        ids.forEach { id ->
            val cached = cacheReader(id, now)
            if (cached != null) {
                result[id] = cached
            } else {
                misses += id
            }
        }
        if (result.isNotEmpty()) {
            metrics.onCacheHit(type, result.size)
        }
        if (misses.isEmpty()) {
            return result
        }
        metrics.onCacheMiss(type, misses.size)
        val start = clock()
        var successCount = 0
        for (id in misses) {
            val metadata = try {
                loader(id)
            } catch (t: Throwable) {
                if (t is CancellationException) throw t
                metrics.onFetchFailure(type, listOf(id), t)
                null
            }
            if (metadata != null) {
                successCount += 1
                val timestamp = clock()
                cacheWriter(id, metadata, timestamp)
                result[id] = metadata
            }
        }
        if (successCount > 0) {
            val duration = clock() - start
            metrics.onFetchSuccess(type, successCount, duration)
        }
        return result
    }

    private suspend fun loadVideoMetadata(id: String): VideoMetadata? = withContext(Dispatchers.IO) {
        if (!YOUTUBE_ID_PATTERN.matcher(id).matches()) return@withContext null
        runCatching {
            val handler = streamLinkHandlerFactory.fromId(id)
            val extractor = youtubeService.getStreamExtractor(handler)
            StreamInfo.getInfo(extractor)
        }.map { info ->
            if (info.streamType == StreamType.NONE) return@map null
            VideoMetadata(
                title = info.name,
                channelName = info.uploaderName?.takeIf { it.isNotBlank() },
                description = info.description?.content?.takeIf { it.isNotBlank() },
                thumbnailUrl = info.thumbnails.chooseBestUrl(),
                durationSeconds = info.duration.takeIf { it > 0 }?.toInt(),
                viewCount = info.viewCount.takeIf { it >= 0 }
            )
        }.getOrElse { throwable ->
            if (throwable is IOException || throwable is ExtractionException) {
                throw throwable
            } else {
                throw ExtractionException("Unexpected video extraction failure", throwable)
            }
        }
    }

    private suspend fun loadChannelMetadata(id: String): ChannelMetadata? = withContext(Dispatchers.IO) {
        val handler = createChannelLinkHandler(id) ?: return@withContext null
        runCatching {
            val extractor = youtubeService.getChannelExtractor(handler)
            extractor.fetchPage()
            ChannelInfo.getInfo(extractor)
        }.map { info ->
            ChannelMetadata(
                name = info.name,
                description = info.description?.takeIf { it.isNotBlank() },
                thumbnailUrl = info.avatars.chooseBestUrl(),
                subscriberCount = info.subscriberCount.takeIf { it >= 0 },
                videoCount = null
            )
        }.getOrElse { throwable ->
            if (throwable is IOException || throwable is ExtractionException) {
                throw throwable
            } else {
                throw ExtractionException("Unexpected channel extraction failure", throwable)
            }
        }
    }

    private suspend fun loadPlaylistMetadata(id: String): PlaylistMetadata? = withContext(Dispatchers.IO) {
        val handler = createPlaylistLinkHandler(id) ?: return@withContext null
        runCatching {
            val extractor = youtubeService.getPlaylistExtractor(handler)
            extractor.fetchPage()
            PlaylistInfo.getInfo(extractor)
        }.map { info ->
            PlaylistMetadata(
                title = info.name,
                description = info.description?.content?.takeIf { it.isNotBlank() },
                thumbnailUrl = info.thumbnails.chooseBestUrl(),
                itemCount = info.streamCount.toIntSafely()
            )
        }.getOrElse { throwable ->
            if (throwable is IOException || throwable is ExtractionException) {
                throw throwable
            } else {
                throw ExtractionException("Unexpected playlist extraction failure", throwable)
            }
        }
    }

    private fun List<org.schabi.newpipe.extractor.Image>.chooseBestUrl(): String? {
        if (isEmpty()) return null
        return maxByOrNull { image ->
            val height = image.height
            val width = image.width
            when {
                height > 0 -> height
                width > 0 -> width
                else -> 0
            }
        }?.url
    }

    private fun createChannelLinkHandler(rawId: String): ListLinkHandler? {
        return tryCandidates(rawId, ::expandChannelId) { candidate ->
            channelLinkHandlerFactory.fromId(candidate)
        }
    }

    private fun createPlaylistLinkHandler(rawId: String): ListLinkHandler? {
        return tryCandidates(rawId, ::expandPlaylistId) { candidate ->
            playlistLinkHandlerFactory.fromId(candidate)
        }
    }

    private fun <T> tryCandidates(
        original: String,
        expansion: (String) -> List<String>,
        block: (String) -> T
    ): T? {
        val attempts = buildList {
            add(original)
            addAll(expansion(original))
        }.distinct()
        for (candidate in attempts) {
            try {
                return block(candidate)
            } catch (_: Exception) {
                // try next
            }
        }
        return null
    }

    private fun expandChannelId(id: String): List<String> = buildList {
        if (id.startsWith("channel/") || id.startsWith("user/") || id.startsWith("c/") || id.startsWith("@")) {
            // already qualified
        } else if (id.startsWith("UC", ignoreCase = true)) {
            add("channel/$id")
        } else {
            add("c/$id")
        }
    }

    private fun expandPlaylistId(id: String): List<String> = buildList {
        if (id.startsWith("playlist?list=") || id.startsWith("channel/") || id.startsWith("user/")) {
            // already url-like
        } else if (id.startsWith("PL", ignoreCase = true) || id.startsWith("UU", ignoreCase = true)
            || id.startsWith("OL", ignoreCase = true)
        ) {
            add("playlist?list=$id")
        }
    }

    private fun StreamInfo.toResolvedStreams(streamId: String, generatedAt: Long, extractionClient: ExtractionClient): ResolvedStreams? {
        // Combine both muxed AND video-only streams to get ALL qualities
        val allVideoStreams = (videoStreams + videoOnlyStreams).distinctBy { it.content }

        // Debug logging for stream counts
        if (BuildConfig.DEBUG) {
            android.util.Log.d("NewPipeExtractor", "Video streams (muxed): ${videoStreams.size}")
            android.util.Log.d("NewPipeExtractor", "Video-only streams: ${videoOnlyStreams.size}")
            android.util.Log.d("NewPipeExtractor", "Total combined video streams: ${allVideoStreams.size}")
        }

        // PR6.1 Measurement: Log stream metadata for synthetic DASH feasibility assessment
        val durationSec = duration.takeIf { it > 0 }
        logSyntheticDashMetrics(streamId, allVideoStreams, audioStreams, durationSec)

        val videoTracks = allVideoStreams
            .filter { it.content.isNotBlank() }
            .map { stream ->
                // Create proper quality label based on height (e.g., "720p", "1080p")
                val properLabel = when {
                    stream.height > 0 -> "${stream.height}p${if (stream.fps > 30) stream.fps else ""}"
                    stream.width > 0 -> "${stream.width}x${stream.height}"
                    else -> stream.quality // Fallback to NewPipe's label
                }
                if (BuildConfig.DEBUG) {
                    android.util.Log.d("NewPipeExtractor", "Video stream: $properLabel (${stream.width}x${stream.height}), bitrate=${stream.bitrate}, videoOnly=${stream.isVideoOnly()}")
                }

                // Build SyntheticDashMetadata for every video-only stream that carries byte ranges,
                // regardless of delivery method. NewPipe tags YouTube's adaptive video-only formats
                // as DeliveryMethod.DASH (never PROGRESSIVE_HTTP) yet still populates init/index
                // ranges on the ItagItem, so the old PROGRESSIVE_HTTP gate silently dropped the
                // entire (poToken'd) adaptive ladder → MPD generation failed → 360p muxed fallback.
                // ANDROID_VR never had this problem because it reads ranges unconditionally; mirror
                // that here. hasValidRanges() excludes OTF/muxed (ranges = -1) so only genuine
                // SegmentBase streams survive.
                val syntheticDashMeta = stream.itagItem?.let { itag ->
                    if (stream.isVideoOnly()) {
                        SyntheticDashMetadata(
                            itag = stream.itag,
                            initStart = stream.initStart.toLong(),
                            initEnd = stream.initEnd.toLong(),
                            indexStart = stream.indexStart.toLong(),
                            indexEnd = stream.indexEnd.toLong(),
                            approxDurationMs = itag.approxDurationMs,
                            codec = stream.codec
                        ).takeIf { it.hasValidRanges() }
                    } else null
                }

                VideoTrack(
                    url = stream.content,
                    mimeType = stream.format?.mimeType,
                    width = stream.width.takeIf { it > 0 },
                    height = stream.height.takeIf { it > 0 },
                    bitrate = stream.bitrate.takeIf { it > 0 },
                    qualityLabel = properLabel,
                    fps = stream.fps.takeIf { it > 0 },
                    isVideoOnly = stream.isVideoOnly(),
                    syntheticDashMetadata = syntheticDashMeta,
                    codec = stream.codec?.takeIf { it.isNotBlank() }
                )
            }
            // No additional deduplication - preserve ALL streams for maximum step-down flexibility.
            // URL-based deduplication already happened above (distinctBy { it.content }).
            // This preserves multiple bitrates at the same resolution for quality step-down.
            .sortedWith(
                compareByDescending<VideoTrack> { it.height ?: 0 }
                    .thenByDescending { it.bitrate ?: 0 }
            )

        if (BuildConfig.DEBUG) {
            android.util.Log.d("NewPipeExtractor", "Extracted ${videoTracks.size} unique video qualities: ${videoTracks.map { it.qualityLabel }}")
        }

        val audioTracksRaw = audioStreams
            .filter { it.content.isNotBlank() }
            .map { stream ->
                // Build SyntheticDashMetadata for every audio stream that carries byte ranges.
                // YouTube audio is always adaptive (DeliveryMethod.DASH); the old PROGRESSIVE_HTTP
                // gate dropped all of it, leaving the NewPipe+poToken fallback with no audio for the
                // synthetic-DASH ladder. Mirror ANDROID_VR: read ranges unconditionally and let
                // hasValidRanges() drop anything without a real SegmentBase.
                val syntheticDashMeta = stream.itagItem?.let { itag ->
                    SyntheticDashMetadata(
                        itag = stream.itag,
                        initStart = stream.initStart.toLong(),
                        initEnd = stream.initEnd.toLong(),
                        indexStart = stream.indexStart.toLong(),
                        indexEnd = stream.indexEnd.toLong(),
                        approxDurationMs = itag.approxDurationMs,
                        codec = stream.codec
                    ).takeIf { it.hasValidRanges() }
                }

                // Defensive reads: NewPipe 0.26.0 exposes audioLocale / audioTrackName /
                // audioTrackType on AudioStream, but older YouTube pages or extractor
                // versions may not populate them. Wrap each in try/catch so a missing
                // field silently falls back to null instead of failing the whole
                // resolution.
                val language: String? = try {
                    stream.audioLocale?.toLanguageTag()
                } catch (t: Throwable) {
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("NewPipeExtractor", "audioLocale unavailable: ${t.message}")
                    }
                    null
                }
                val trackName: String? = try {
                    stream.audioTrackName
                } catch (t: Throwable) {
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("NewPipeExtractor", "audioTrackName unavailable: ${t.message}")
                    }
                    null
                }
                val trackKind: AudioTrackKind? = try {
                    when (stream.audioTrackType?.name) {
                        "ORIGINAL" -> AudioTrackKind.ORIGINAL
                        "DUBBED" -> AudioTrackKind.DUBBED
                        "DESCRIPTIVE" -> AudioTrackKind.DESCRIPTIVE
                        "DUBBED_AUTO" -> AudioTrackKind.DUBBED_AUTO
                        null -> null
                        else -> AudioTrackKind.UNKNOWN
                    }
                } catch (t: Throwable) {
                    if (BuildConfig.DEBUG) {
                        android.util.Log.d("NewPipeExtractor", "audioTrackType unavailable: ${t.message}")
                    }
                    null
                }

                AudioTrack(
                    url = stream.content,
                    mimeType = stream.format?.mimeType,
                    bitrate = stream.averageBitrate.takeIf { it > 0 },
                    codec = stream.codec,
                    syntheticDashMetadata = syntheticDashMeta,
                    language = language,
                    trackName = trackName,
                    trackType = trackKind
                )
            }

        val audioTracks = deriveFallbackAudioTracks(audioTracksRaw, videoTracks)

        if (videoTracks.isEmpty() && audioTracks.isEmpty()) return null

        val durationSeconds = duration.takeIf { it > 0 }?.toInt()

        // Extract HLS/DASH URLs for adaptive streaming (better for long videos)
        val hlsStreamUrl = hlsUrl?.takeIf { it.isNotBlank() }
        val dashStreamUrl = dashMpdUrl?.takeIf { it.isNotBlank() }

        // PR6.2 Measurement: Log HLS/DASH availability for manifest backfill research
        logAdaptiveAvailabilityMetrics(
            streamId = streamId,
            hasHls = hlsStreamUrl != null,
            hasDash = dashStreamUrl != null,
            streamType = streamType,
            durationSec = durationSeconds,
            videoTrackCount = videoTracks.size,
            audioTrackCount = audioTracks.size,
            hasVideoOnlyTracks = videoTracks.any { it.isVideoOnly }
        )

        if (hlsStreamUrl == null && dashStreamUrl == null && BuildConfig.DEBUG) {
            android.util.Log.d(
                ADAPTIVE_PROBE_TAG,
                "callsite: vid=$streamId type=${streamType.name} dur=${durationSeconds ?: -1}"
            )
        }

        // Detect live streams (LIVE_STREAM or AUDIO_LIVE_STREAM)
        val isLiveStream = isLiveStreamType(streamType)

        val subtitleTracks = subtitles.mapNotNull { sub ->
            val code = sub.languageTag?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
            SubtitleTrack(
                url = if (sub.isUrl) sub.content else return@mapNotNull null,
                languageCode = code,
                languageName = sub.displayLanguageName?.takeIf { it.isNotBlank() } ?: code,
                format = sub.extension?.takeIf { it.isNotBlank() },
                isAutoGenerated = sub.isAutoGenerated
            )
        }

        return ResolvedStreams(
            streamId = streamId,
            videoTracks = videoTracks,
            audioTracks = audioTracks,
            subtitleTracks = subtitleTracks,
            durationSeconds = durationSeconds,
            hlsUrl = hlsStreamUrl,
            dashUrl = dashStreamUrl,
            isLive = isLiveStream,
            urlGeneratedAt = generatedAt,
            urlTimebaseVersion = ResolvedStreams.URL_TIMEBASE_VERSION,
            extractionClient = extractionClient,
            title = name?.takeIf { it.isNotBlank() },
            // NewPipe builds it from videoDetails.channelId: https://www.youtube.com/channel/UC…
            uploaderChannelId = uploaderUrl?.let { com.albunyaan.tube.data.me.AtomChannelFeedFetcher.CHANNEL_ID_REGEX.find(it) }
                ?.groupValues?.get(1),
            uploaderName = uploaderName?.takeIf { it.isNotBlank() },
        )
    }

    private fun Long.toIntSafely(): Int? = when {
        this <= 0L -> null
        this > Int.MAX_VALUE -> Int.MAX_VALUE
        else -> toInt()
    }

    /**
     * Cache entry with timebase version tracking.
     *
     * @param value The cached value
     * @param timestamp Timestamp when the entry was created (in the current clock's time base)
     * @param timebaseVersion Version of the clock implementation used. Entries with mismatched
     *        versions are treated as expired to prevent incorrect TTL comparisons.
     */
    private data class CacheEntry<T>(
        val value: T,
        val timestamp: Long,
        val timebaseVersion: Int = CACHE_TIMEBASE_VERSION
    )

    /**
     * PR6.1 Measurement Pass: Log stream metadata for synthetic DASH feasibility assessment.
     *
     * This logs structured data for each video/audio stream to validate whether
     * YoutubeProgressiveDashManifestCreator can be used to wrap progressive streams.
     *
     * Go/No-Go Threshold: Phase A proceeds only if ≥80% of PROGRESSIVE_HTTP streams have:
     * - Valid init/index ranges (start <= end, all >= 0)
     * - Valid ItagItem present
     * - Usable duration (StreamInfo duration or ItagItem approxDurationMs)
     *
     * Filter logcat with: adb logcat -s SyntheticDASH
     *
     * NOTE: This logging is debug-only to avoid perf/noise in production builds.
     */
    private fun logSyntheticDashMetrics(
        videoId: String,
        videoStreams: List<org.schabi.newpipe.extractor.stream.VideoStream>,
        audioStreams: List<org.schabi.newpipe.extractor.stream.AudioStream>,
        durationSec: Long?
    ) {
        // Only run in debug builds to avoid perf impact in production
        if (!BuildConfig.DEBUG) return

        // Filter to only streams with actual content (matches playable stream reality)
        val playableVideoStreams = videoStreams.filter { it.content.isNotBlank() }
        val playableAudioStreams = audioStreams.filter { it.content.isNotBlank() }

        // Track MPD generation success counts for summary (named to reflect actual meaning)
        var mpdOKVideoCount = 0
        var mpdOKAudioCount = 0

        // Log video streams with eligibility check
        playableVideoStreams.forEach { stream ->
            val itagItem = stream.itagItem
            val approxDurationMs = itagItem?.approxDurationMs

            val streamData = SyntheticDashEligibility.StreamData(
                deliveryMethod = stream.deliveryMethod,
                isVideoOnly = stream.isVideoOnly(),
                hasItagItem = itagItem != null,
                initStart = stream.initStart.toLong(),
                initEnd = stream.initEnd.toLong(),
                indexStart = stream.indexStart.toLong(),
                indexEnd = stream.indexEnd.toLong(),
                streamInfoDurationSec = durationSec,
                itagApproxDurationMs = approxDurationMs,
                hasContent = true // already filtered above
            )

            val eligibility = SyntheticDashEligibility.checkVideoStreamEligibility(streamData)

            // Attempt actual MPD generation for eligible streams (no-network validation)
            val mpdResult = if (eligibility.eligible && itagItem != null) {
                // Use ceiling division to avoid truncation to 0 for short videos (e.g., 500ms -> 1 sec, not 0)
                val fallbackDuration = durationSec ?: approxDurationMs?.let { (it + 999) / 1000 } ?: 1L
                SyntheticDashEligibility.tryGenerateMpd(stream.content, itagItem, fallbackDuration)
            } else {
                null
            }
            val mpdSuccess = mpdResult?.success == true
            if (mpdSuccess) mpdOKVideoCount++

            // Structured JSON log (single line for easy parsing)
            android.util.Log.d(
                SYNTHETIC_DASH_TAG,
                buildString {
                    append("{")
                    append("\"vid\":\"$videoId\",")
                    append("\"type\":\"video\",")
                    append("\"delivery\":\"${stream.deliveryMethod.name}\",")
                    append("\"itag\":${stream.itag},")
                    append("\"codec\":${SyntheticDashEligibility.jsonEscape(stream.codec ?: "unknown")},")
                    append("\"bitrate\":${stream.bitrate},")
                    append("\"w\":${stream.width},")
                    append("\"h\":${stream.height},")
                    append("\"fps\":${stream.fps},")
                    append("\"muxed\":${!stream.isVideoOnly()},")
                    append("\"hasItag\":${itagItem != null},")
                    append("\"initS\":${stream.initStart},")
                    append("\"initE\":${stream.initEnd},")
                    append("\"idxS\":${stream.indexStart},")
                    append("\"idxE\":${stream.indexEnd},")
                    append("\"durSec\":${durationSec ?: -1},")
                    append("\"approxMs\":${approxDurationMs ?: -1},")
                    append("\"preCheck\":${eligibility.eligible},")
                    append("\"preReasons\":${SyntheticDashEligibility.jsonArray(eligibility.failureReasons)},")
                    append("\"mpdOK\":$mpdSuccess,")
                    append("\"mpdErr\":${SyntheticDashEligibility.jsonEscape(mpdResult?.errorMessage ?: "")}")
                    append("}")
                }
            )
        }

        // Log audio streams with eligibility check
        playableAudioStreams.forEach { stream ->
            val itagItem = stream.itagItem
            val approxDurationMs = itagItem?.approxDurationMs

            val streamData = SyntheticDashEligibility.StreamData(
                deliveryMethod = stream.deliveryMethod,
                isVideoOnly = false, // Not applicable for audio; checkAudioStreamEligibility ignores this field
                hasItagItem = itagItem != null,
                initStart = stream.initStart.toLong(),
                initEnd = stream.initEnd.toLong(),
                indexStart = stream.indexStart.toLong(),
                indexEnd = stream.indexEnd.toLong(),
                streamInfoDurationSec = durationSec,
                itagApproxDurationMs = approxDurationMs,
                hasContent = true
            )

            val eligibility = SyntheticDashEligibility.checkAudioStreamEligibility(streamData)

            // Attempt actual MPD generation for eligible streams (no-network validation)
            val mpdResult = if (eligibility.eligible && itagItem != null) {
                // Use ceiling division to avoid truncation to 0 for short videos (e.g., 500ms -> 1 sec, not 0)
                val fallbackDuration = durationSec ?: approxDurationMs?.let { (it + 999) / 1000 } ?: 1L
                SyntheticDashEligibility.tryGenerateMpd(stream.content, itagItem, fallbackDuration)
            } else {
                null
            }
            val mpdSuccess = mpdResult?.success == true
            if (mpdSuccess) mpdOKAudioCount++

            android.util.Log.d(
                SYNTHETIC_DASH_TAG,
                buildString {
                    append("{")
                    append("\"vid\":\"$videoId\",")
                    append("\"type\":\"audio\",")
                    append("\"delivery\":\"${stream.deliveryMethod.name}\",")
                    append("\"itag\":${stream.itag},")
                    append("\"codec\":${SyntheticDashEligibility.jsonEscape(stream.codec ?: "unknown")},")
                    append("\"bitrate\":${stream.averageBitrate},")
                    append("\"hasItag\":${itagItem != null},")
                    append("\"initS\":${stream.initStart},")
                    append("\"initE\":${stream.initEnd},")
                    append("\"idxS\":${stream.indexStart},")
                    append("\"idxE\":${stream.indexEnd},")
                    append("\"durSec\":${durationSec ?: -1},")
                    append("\"approxMs\":${approxDurationMs ?: -1},")
                    append("\"preCheck\":${eligibility.eligible},")
                    append("\"preReasons\":${SyntheticDashEligibility.jsonArray(eligibility.failureReasons)},")
                    append("\"mpdOK\":$mpdSuccess,")
                    append("\"mpdErr\":${SyntheticDashEligibility.jsonEscape(mpdResult?.errorMessage ?: "")}")
                    append("}")
                }
            )
        }

        // Log summary for this video
        val progressiveVideoCount = playableVideoStreams.count { it.deliveryMethod == DeliveryMethod.PROGRESSIVE_HTTP }
        val progressiveAudioCount = playableAudioStreams.count { it.deliveryMethod == DeliveryMethod.PROGRESSIVE_HTTP }
        val videoOnlyProgressiveCount = playableVideoStreams.count {
            it.deliveryMethod == DeliveryMethod.PROGRESSIVE_HTTP && it.isVideoOnly()
        }

        android.util.Log.d(
            SYNTHETIC_DASH_TAG,
            buildString {
                append("{")
                append("\"vid\":\"$videoId\",")
                append("\"type\":\"summary\",")
                append("\"totalVideo\":${playableVideoStreams.size},")
                append("\"totalAudio\":${playableAudioStreams.size},")
                append("\"progVideo\":$progressiveVideoCount,")
                append("\"progAudio\":$progressiveAudioCount,")
                append("\"videoOnlyProg\":$videoOnlyProgressiveCount,")
                append("\"mpdOKVideo\":$mpdOKVideoCount,")
                append("\"mpdOKAudio\":$mpdOKAudioCount,")
                append("\"durSec\":${durationSec ?: -1}")
                append("}")
            }
        )
    }

    /**
     * PR6.2 Measurement: Log HLS/DASH manifest availability for research.
     *
     * This helps understand:
     * - What % of videos have native HLS/DASH manifests
     * - Correlation with stream type (regular, live, shorts)
     * - Correlation with duration
     * - Whether having video-only tracks correlates with manifest availability
     *
     * Filter logcat with: adb logcat -s AdaptiveAvail
     *
     * Use this data to decide whether PR6.2 (manifest backfill) is worth pursuing.
     */
    private fun logAdaptiveAvailabilityMetrics(
        streamId: String,
        hasHls: Boolean,
        hasDash: Boolean,
        streamType: StreamType,
        durationSec: Int?,
        videoTrackCount: Int,
        audioTrackCount: Int,
        hasVideoOnlyTracks: Boolean
    ) {
        // Only run in debug builds
        if (!BuildConfig.DEBUG) return

        val adaptiveStatus = when {
            hasHls && hasDash -> "BOTH"
            hasHls -> "HLS_ONLY"
            hasDash -> "DASH_ONLY"
            else -> "NONE"
        }

        android.util.Log.d(
            ADAPTIVE_AVAIL_TAG,
            buildString {
                append("{")
                append("\"vid\":\"$streamId\",")
                append("\"hasHls\":$hasHls,")
                append("\"hasDash\":$hasDash,")
                append("\"adaptive\":\"$adaptiveStatus\",")
                append("\"streamType\":\"${streamType.name}\",")
                append("\"durSec\":${durationSec ?: -1},")
                append("\"videoTracks\":$videoTrackCount,")
                append("\"audioTracks\":$audioTrackCount,")
                append("\"hasVideoOnly\":$hasVideoOnlyTracks")
                append("}")
            }
        )

        // Log warning-level for videos without adaptive manifests (easier to spot in logs)
        if (!hasHls && !hasDash) {
            android.util.Log.w(
                ADAPTIVE_AVAIL_TAG,
                "NO_ADAPTIVE: vid=$streamId, type=${streamType.name}, dur=${durationSec ?: "unknown"}s"
            )
        }
    }

    private fun initializeNewPipe() {
        synchronized(NewPipeExtractorClient::class.java) {
            val currentDownloader = runCatching { NewPipe.getDownloader() }.getOrNull()
            if (currentDownloader !== downloader) {
                NewPipe.init(downloader, localization, contentCountry)
                NewPipe.setupLocalization(localization, contentCountry)
            }
        }
    }

    private suspend fun producerStreams(videoId: String): ResolvedStreams? =
        playerClient.fetchMwebPlayerResponse(videoId, client = DubAudioEnumerator.DubClient.IOS_PRODUCER)
            ?.let { parseProducerStreams(it, videoId, clock()) }
            ?.also { android.util.Log.i(ADAPTIVE_PROBE_TAG, "IOS_PRODUCER fallback resolved $videoId") }

    /**
     * Clear the stream URL cache.
     *
     * Call this after changing extraction settings to ensure
     * subsequent resolves use the new configuration. Without clearing, cached
     * entries continue to be used until TTL expiry (30 minutes).
     *
     * @return The approximate number of entries cleared (may be slightly inaccurate due to
     *         concurrent modifications between size read and clear - acceptable for debug/ops)
     */
    fun clearStreamCache(): Int {
        val count: Int
        synchronized(streamCacheLock) {
            count = streamCache.size
            streamCache.clear()
        }
        if (BuildConfig.DEBUG) {
            android.util.Log.d(ADAPTIVE_PROBE_TAG, "clearStreamCache: cleared $count entries")
        }
        return count
    }

    companion object {
        /**
         * An IOS_PRODUCER `/player` answer as streams: its direct H.264/AAC adaptive formats, whose byte ranges feed
         * the synthetic DASH ladder, plus HLS. The URLs are not bound to a User-Agent, so the iOS-UA fetch path
         * serves them. Null unless playable with at least one video and one audio track.
         */
        internal fun parseProducerStreams(json: org.json.JSONObject, videoId: String, generatedAt: Long): ResolvedStreams? {
            if (json.optJSONObject("playabilityStatus")?.optString("status") != "OK") return null
            // The answer must be for the video asked: its streams are cached and played under that id.
            val details = json.optJSONObject("videoDetails")?.takeIf { it.optString("videoId") == videoId } ?: return null
            val streaming = json.optJSONObject("streamingData") ?: return null
            val formats = streaming.optJSONArray("adaptiveFormats") ?: return null
            val video = ArrayList<VideoTrack>()
            val audio = ArrayList<AudioTrack>()
            for (i in 0 until formats.length()) {
                val f = formats.optJSONObject(i) ?: continue
                val url = f.optString("url").takeIf { it.isNotEmpty() } ?: continue
                val mime = f.optString("mimeType")
                val dash = DubAudioResolver.parseDashMetadata(f, mime)
                val bitrate = f.optInt("bitrate").takeIf { it > 0 }
                when {
                    mime.startsWith("video/") -> {
                        val height = f.optInt("height")
                        val fps = f.optInt("fps")
                        video += VideoTrack(
                            url = url, mimeType = mime.substringBefore(';'), width = f.optInt("width").takeIf { it > 0 },
                            height = height.takeIf { it > 0 }, bitrate = bitrate,
                            qualityLabel = f.optString("qualityLabel").ifEmpty { "${height}p" }, fps = fps.takeIf { it > 0 },
                            isVideoOnly = true, syntheticDashMetadata = dash, codec = dash?.codec,
                        )
                    }
                    // Original audio only: a dub would otherwise win on bitrate (no language is carried here).
                    f.optJSONObject("audioTrack")?.optBoolean("audioIsDefault", true) == false -> continue
                    mime.startsWith("audio/") ->
                        audio += AudioTrack(url = url, mimeType = mime.substringBefore(';'), bitrate = bitrate, codec = dash?.codec, syntheticDashMetadata = dash)
                }
            }
            if (video.isEmpty() || audio.isEmpty()) return null
            return ResolvedStreams(
                streamId = videoId,
                videoTracks = video.sortedWith(compareByDescending<VideoTrack> { it.height ?: 0 }.thenByDescending { it.bitrate ?: 0 }),
                audioTracks = audio,
                durationSeconds = details.optString("lengthSeconds").toIntOrNull()?.takeIf { it > 0 },
                hlsUrl = streaming.optString("hlsManifestUrl").takeIf { it.isNotEmpty() },
                isLive = details.optBoolean("isLive"),
                urlGeneratedAt = generatedAt,
                extractionClient = ExtractionClient.NEWPIPE_IOS,
                title = details.optString("title").takeIf { it.isNotBlank() },
                uploaderChannelId = details.optString("channelId").takeIf { CHANNEL_ID.matches(it) },
                uploaderName = details.optString("author").takeIf { it.isNotBlank() },
            )
        }

        private val CHANNEL_ID = Regex("^UC[A-Za-z0-9_-]{22}$")

        /** RV I11: live means LIVE_STREAM/AUDIO_LIVE_STREAM only; an ended broadcast reads VIDEO_STREAM. */
        internal fun isLiveStreamType(type: StreamType): Boolean =
            type == StreamType.LIVE_STREAM || type == StreamType.AUDIO_LIVE_STREAM

        /**
         * Resolve the audio track list, falling back to a MUXED video track's embedded
         * audio when YouTube exposes no separate audio stream.
         *
         * The previous implementation fabricated an "audio" track from videoTracks.first(),
         * but that list is sorted highest-resolution-first and is almost always VIDEO-ONLY,
         * so ExoPlayer merged a silent video stream as the audio renderer input ->
         * "image, no sound". Only a muxed track (isVideoOnly == false) carries embedded
         * audio. If no muxed track exists, return empty rather than fabricate a
         * guaranteed-silent track: the fabricated track carries no syntheticDashMetadata,
         * so the synthetic-DASH / SYNTH_ADAPTIVE paths filter it out and playback falls
         * through to the progressive merge where the muxed source supplies real audio.
         */
        @VisibleForTesting
        internal fun deriveFallbackAudioTracks(
            audioTracksRaw: List<AudioTrack>,
            videoTracks: List<VideoTrack>
        ): List<AudioTrack> {
            if (audioTracksRaw.isNotEmpty()) return audioTracksRaw
            val muxed = videoTracks.firstOrNull { !it.isVideoOnly } ?: return emptyList()
            return listOf(
                AudioTrack(
                    url = muxed.url,
                    mimeType = muxed.mimeType,
                    bitrate = muxed.bitrate,
                    codec = null
                )
            )
        }

        // Increased cache TTL to 30 minutes for better performance
        // YouTube stream URLs typically expire after 6 hours
        private const val STREAM_CACHE_TTL_MILLIS = 30 * 60 * 1000L

        /**
         * Whether a cached resolve may be reused.
         *
         * [isLive] is the important one: the 6-hour URL lifetime the TTL above is built on holds
         * for VOD, but a LIVE manifest is only usable at the live edge. Reusing one minutes later
         * makes the very first segment fetch 403, and the player then force-re-resolves — which is
         * the "Resolving stream…" interruption users kept reporting on live channels. Measured
         * on-device: a 5-minute-old live manifest 403'd 3.7s into playback, and the refreshed one
         * played. So live always re-resolves; the app already applies the same rule to the segment
         * cache (SegmentDataSourceFactoryProvider.forStreams uses cache = !isLive).
         */
        @androidx.annotation.VisibleForTesting
        internal fun isStreamCacheUsable(
            isLive: Boolean,
            ageMillis: Long,
            timebaseMatches: Boolean,
        ): Boolean = timebaseMatches && ageMillis <= STREAM_CACHE_TTL_MILLIS && !isLive
        private const val MAX_STREAM_CACHE_SIZE = 50
        private val YOUTUBE_ID_PATTERN: Pattern = Pattern.compile("^[a-zA-Z0-9_-]{11}")

        /**
         * Cache timebase version. Increment this constant whenever the clock implementation changes
         * (e.g., switching from System.currentTimeMillis() to SystemClock.elapsedRealtime()).
         *
         * Different time bases produce incompatible timestamps:
         * - System.currentTimeMillis(): ~1734700000000 (epoch millis)
         * - SystemClock.elapsedRealtime(): ~123456 (millis since boot)
         *
         * Cache entries created with a different timebase version are treated as expired
         * to prevent incorrect TTL comparisons that could cause entries to appear
         * valid forever or expire immediately.
         *
         * Version history:
         * - 1: Initial version using SystemClock.elapsedRealtime() (monotonic time)
         */
        private const val CACHE_TIMEBASE_VERSION = 1

        // PR6.1 Measurement: Log tag for synthetic DASH feasibility assessment
        // Filter with: adb logcat -s SyntheticDASH
        private const val SYNTHETIC_DASH_TAG = "SyntheticDASH"

        // PR6.2 Measurement: Log tag for HLS/DASH manifest availability research
        // Filter with: adb logcat -s AdaptiveAvail
        private const val ADAPTIVE_AVAIL_TAG = "AdaptiveAvail"

        // PR6.2 Debug: Log tag for probe callsite + iOS flag
        // Filter with: adb logcat -s AdaptiveProbe
        private const val ADAPTIVE_PROBE_TAG = "AdaptiveProbe"
    }
}
