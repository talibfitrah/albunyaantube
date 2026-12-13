package com.albunyaan.tube.ui.me

import com.albunyaan.tube.data.me.ChipItem
import com.albunyaan.tube.data.me.MeFeedVideo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The Shorts player names and opens only a subscribed channel (owner ruling 2026-12-12). */
class MeShortsItemTest {

    private val channels = mapOf(
        "UCsub" to ChipItem.Channel(id = "UCsub", label = "Subscribed", imageUrl = "https://a/x.jpg", channelUrl = ""),
    )

    private fun row(channelId: String, channelName: String) = MeFeedVideo(
        videoId = "s1", channelId = channelId, channelName = channelName, title = "A Short", thumbnailUrl = "",
        durationSeconds = 42L, viewCount = null, uploadedAt = 0L, isShort = true,
    )

    @Test
    fun aSubscribedChannelsShortCarriesThatChannel() {
        val item = row("UCsub", "").toShortsItem(channels)

        assertEquals("UCsub", item.channelId)
        assertEquals("Subscribed", item.channelName)
        assertEquals("https://a/x.jpg", item.channelAvatarUrl)
        assertNull(item.thumbnailUrl)
        assertEquals(42, item.durationSeconds)
    }

    @Test
    fun aSavedPlaylistsShortFromAnUnsubscribedUploaderCarriesNoChannel() {
        val item = row("UCother", "Uploader").toShortsItem(channels)

        assertEquals("", item.channelId)
        assertEquals("Uploader", item.channelName)
        assertNull(item.channelAvatarUrl)
    }
}
