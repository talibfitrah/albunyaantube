package com.albunyaan.tube.ui.shorts

import android.os.Bundle
import androidx.core.os.bundleOf
import com.albunyaan.tube.data.shorts.ShortsDetector
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.doReturn
import org.mockito.kotlin.mock
import org.mockito.kotlin.doSuspendableAnswer
import org.mockito.kotlin.whenever
import org.mockito.kotlin.wheneverBlocking
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Owner 2026-12-13: every Short opens in the Shorts player, wherever it is tapped; anything else in the regular one. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], application = android.app.Application::class)
class VideoOpenerShortsTest {

    // Mockito answers a boxed Boolean with false, not null: unknown must be said.
    private val detector: ShortsDetector = mock { on { known(org.mockito.kotlin.any()) } doReturn null }
    private val opener = VideoOpener(detector, com.albunyaan.tube.ui.player.NowPlaying())
    private val opened = mutableListOf<Boolean>()

    @Test
    fun aKnownShortOpensInTheShortsPlayerAtOnce() = runTest {
        whenever(detector.known("s1")).thenReturn(true)

        opener.decide(backgroundScope, "s1", stillHere = { true }) { opened += it }

        assertEquals(listOf(true), opened)
    }

    @Test
    fun aKnownRegularVideoOpensInTheRegularPlayer() = runTest {
        whenever(detector.known("v1")).thenReturn(false)

        opener.decide(backgroundScope, "v1", stillHere = { true }) { opened += it }

        assertEquals(listOf(false), opened)
    }

    @Test
    fun anUnknownVideoIsAskedThenOpened() = runTest {
        wheneverBlocking { detector.isShort("s1") }.thenReturn(true)

        opener.decide(this, "s1", stillHere = { true }) { opened += it }
        advanceUntilIdle()

        assertEquals(listOf(true), opened)
    }

    @Test
    fun noAnswerOpensTheRegularPlayer() = runTest {
        wheneverBlocking { detector.isShort("v1") }.thenReturn(null)

        opener.decide(this, "v1", stillHere = { true }) { opened += it }
        advanceUntilIdle()

        assertEquals(listOf(false), opened)
    }

    @Test
    fun aSecondTapWhileAskingOpensNothingMore() = runTest {
        val answer = CompletableDeferred<Boolean?>()
        wheneverBlocking { detector.isShort("s1") } doSuspendableAnswer { answer.await() }

        opener.decide(this, "s1", stillHere = { true }) { opened += it }
        opener.decide(this, "s1", stillHere = { true }) { opened += it }
        answer.complete(true)
        advanceUntilIdle()

        assertEquals(listOf(true), opened)
    }

    @Test
    fun aTapAfterAnAnsweredOneIsAskedToo() = runTest {
        wheneverBlocking { detector.isShort("s1") }.thenReturn(true)
        wheneverBlocking { detector.isShort("v1") }.thenReturn(false)

        opener.decide(this, "s1", stillHere = { true }) { opened += it }
        advanceUntilIdle()
        opener.decide(this, "v1", stillHere = { true }) { opened += it }
        advanceUntilIdle()

        assertEquals(listOf(true, false), opened)
    }

    @Test
    fun aScreenLeftWhileAskingOpensNothing() = runTest {
        wheneverBlocking { detector.isShort("s1") }.thenReturn(true)

        opener.decide(this, "s1", stillHere = { false }) { opened += it }
        advanceUntilIdle()

        assertEquals(emptyList<Boolean>(), opened)
    }

    @Test
    fun theShortPlaysAloneWithTheRowsMetadata() {
        val args = VideoOpener.shortsArgs(
            "s1",
            bundleOf(
                "videoId" to "s1", "title" to "A talk", "channelName" to "Lecturer",
                "thumbnailUrl" to "thumb.jpg", "durationSeconds" to 42, "channelId" to "UC1",
            ),
        )

        assertEquals("s1", args.getString("initialShortId"))
        assertEquals("A talk", args.getString("initialShortTitle"))
        assertEquals("Lecturer", args.getString("initialChannelName"))
        assertEquals("thumb.jpg", args.getString("initialThumbnailUrl"))
        assertEquals(42, args.getInt("initialDurationSeconds"))
        assertEquals("UC1", args.getString("channelId"))
        assertEquals("no queue: it plays alone", false, args.getBoolean("channelQueue") || args.getBoolean("meQueue"))
    }

    @Test
    fun noChannelIdMeansNoneIsPassed() {
        val args = VideoOpener.shortsArgs("s1", Bundle())

        assertNull(args.getString("channelId"))
        assertNull(args.getString("initialThumbnailUrl"))
    }
}
