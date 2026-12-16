package com.albunyaan.tube.ui.player

import android.util.Rational
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** The floating window's shape stays within the system's 2.39:1 either way, or setting it throws. */
@RunWith(RobolectricTestRunner::class)
class PictureInPictureRatioTest {
    @Test
    fun keepsAnOrdinaryShapeAndClampsTheExtremes() {
        assertEquals(Rational(1920, 1080), pictureInPictureRatio(1920, 1080))
        assertEquals(Rational(1080, 1920), pictureInPictureRatio(1080, 1920))
        assertEquals(Rational(239, 100), pictureInPictureRatio(1920, 800)) // 2.4:1 film
        assertEquals(Rational(100, 239), pictureInPictureRatio(400, 1080))
        assertEquals(Rational(16, 9), pictureInPictureRatio(0, 0))
    }
}
