package com.albunyaan.tube.data.shorts

import javax.inject.Inject
import javax.inject.Singleton

/**
 * The Me feed's Shorts as shown, in order, across channels (owner 2026-12-13: swipe up to the next Short on Me, as on a
 * channel's Shorts tab). The Me tab writes it on a tap; the Shorts player reads it once, when it opens. One slot,
 * like [com.albunyaan.tube.data.channel.ChannelVideosHandover]: empty after process death, when the tapped Short plays
 * alone.
 */
@Singleton
class ShortsQueueHandover @Inject constructor() {
    @Volatile var items: List<ShortsItem> = emptyList()
}
