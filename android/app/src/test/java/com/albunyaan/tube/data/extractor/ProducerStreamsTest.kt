package com.albunyaan.tube.data.extractor

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The IOS_PRODUCER fallback for made-for-kids videos (RROmgeOe-_A, probe 2026-12-11). The shape is a trimmed
 * live answer. Robolectric: org.json is stubbed in plain JVM tests.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ProducerStreamsTest {

    private fun answer(status: String = "OK", videoId: String = "RROmgeOe-_A") = JSONObject(
        """
        {"playabilityStatus":{"status":"$status"},
         "videoDetails":{"videoId":"$videoId","title":"مسابقة الأذكار | الجزء الأول","author":"هادي والهدهد","channelId":"UCVu5FacwjtXO1M9haBiFFGw","lengthSeconds":"883","isLive":false},
         "streamingData":{"hlsManifestUrl":"https://manifest/hls","adaptiveFormats":[
           {"itag":135,"url":"https://v/480","mimeType":"video/mp4; codecs=\"avc1.4D401F\"","bitrate":993220,"width":854,"height":480,"fps":30,
            "initRange":{"start":"0","end":"739"},"indexRange":{"start":"740","end":"2879"},"approxDurationMs":"882466"},
           {"itag":137,"url":"https://v/1080","mimeType":"video/mp4; codecs=\"avc1.640028\"","bitrate":4334386,"width":1920,"height":1080,"fps":30,
            "initRange":{"start":"0","end":"740"},"indexRange":{"start":"741","end":"2880"},"approxDurationMs":"882466"},
           {"itag":136,"mimeType":"video/mp4; codecs=\"avc1.4D401F\"","bitrate":1468195,"height":720},
           {"itag":140,"url":"https://a/140","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":131389,
            "initRange":{"start":"0","end":"631"},"indexRange":{"start":"632","end":"1735"},"approxDurationMs":"882520"},
           {"itag":140,"url":"https://a/140-dub","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":140000,
            "audioTrack":{"id":"en.4","displayName":"English","audioIsDefault":false}}
         ]}}
        """.trimIndent()
    )

    @Test fun maps_direct_formats_hls_and_uploader() {
        val r = NewPipeExtractorClient.parseProducerStreams(answer(), "RROmgeOe-_A", 7L)!!
        assertEquals(listOf("1080p", "480p"), r.videoTracks.map { it.qualityLabel }) // URL-less 720p skipped, best first
        assertEquals("video/mp4", r.videoTracks[0].mimeType)
        assertEquals("avc1.640028", r.videoTracks[0].codec)
        assertEquals(true, r.videoTracks[0].syntheticDashMetadata?.hasValidRanges())
        assertEquals("https://a/140", r.audioTracks.single().url) // the dub is left out
        assertEquals("https://manifest/hls", r.hlsUrl)
        assertEquals(883, r.durationSeconds)
        assertEquals("UCVu5FacwjtXO1M9haBiFFGw", r.uploaderChannelId)
        assertEquals("هادي والهدهد", r.uploaderName)
        assertEquals(ExtractionClient.NEWPIPE_IOS, r.extractionClient)
    }

    @Test fun refused_or_trackless_answers_are_null() {
        assertNull(NewPipeExtractorClient.parseProducerStreams(answer("UNPLAYABLE"), "RROmgeOe-_A", 7L))
        assertNull(NewPipeExtractorClient.parseProducerStreams(answer(videoId = "xc7keR2piUM"), "RROmgeOe-_A", 7L))
        assertNull(NewPipeExtractorClient.parseProducerStreams(JSONObject("""{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"x"},"streamingData":{"adaptiveFormats":[]}}"""), "x", 7L))
    }
}
