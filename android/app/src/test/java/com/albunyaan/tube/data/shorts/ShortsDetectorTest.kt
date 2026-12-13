package com.albunyaan.tube.data.shorts

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** YouTube answers it: /shorts/{id} is 200 for a Short, 303 to /watch for any other video (probed live 2026-12-13). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31], application = android.app.Application::class)
class ShortsDetectorTest {

    private lateinit var server: MockWebServer
    private val prefs by lazy {
        ApplicationProvider.getApplicationContext<Context>().getSharedPreferences("shorts_test", Context.MODE_PRIVATE)
    }

    @Before
    fun setUp() {
        server = MockWebServer().also { it.start() }
        prefs.edit().clear().commit()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    private fun detector() = ShortsDetector(OkHttpClient(), prefs, server.url("/").toString())

    @Test
    fun aShortAnswers200() = runTest {
        server.enqueue(MockResponse().setResponseCode(200))

        assertEquals(true, detector().isShort("VBa1gUirtjg"))
        val request = server.takeRequest()
        assertEquals("HEAD", request.method)
        assertEquals("/shorts/VBa1gUirtjg", request.path)
    }

    @Test
    fun aRegularVideoIsRedirectedToWatch() = runTest {
        server.enqueue(MockResponse().setResponseCode(303).setHeader("Location", "https://www.youtube.com/watch?v=kuCeDPGJnus"))

        assertEquals(false, detector().isShort("kuCeDPGJnus"))
        assertEquals("the redirect is not followed", 1, server.requestCount)
    }

    @Test
    fun aRedirectElsewhereIsUnknown() = runTest {
        // An EU consent wall, a sign-in: says nothing about the video.
        server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "https://consent.youtube.com/m?continue=x"))

        assertNull(detector().isShort("kuCeDPGJnus"))
    }

    @Test
    fun aTapGivesUpAfter2sAndABackgroundAskWaitsLonger() = runTest {
        // YouTube itself takes 1-1.5 s; a background ask (DownloadRepository) must not lose its answer to the tap's cap.
        server.enqueue(MockResponse().setResponseCode(200).setHeadersDelay(2_500, java.util.concurrent.TimeUnit.MILLISECONDS))
        server.enqueue(MockResponse().setResponseCode(200).setHeadersDelay(2_500, java.util.concurrent.TimeUnit.MILLISECONDS))
        val detector = detector()

        assertNull("a tap's ask gives up at 2 s", detector.isShort("VBa1gUirtjg"))
        assertEquals(true, detector.isShort("VBa1gUirtjg", timeoutMs = 10_000))
    }

    @Test
    fun anErrorIsUnknownAndNotRemembered() = runTest {
        server.enqueue(MockResponse().setResponseCode(500))
        server.enqueue(MockResponse().setResponseCode(200))
        val detector = detector()

        assertNull(detector.isShort("VBa1gUirtjg"))
        assertEquals("asked again", true, detector.isShort("VBa1gUirtjg"))
    }

    @Test
    fun aNetworkFailureIsUnknown() = runTest {
        val detector = detector()
        server.shutdown()

        assertNull(detector.isShort("VBa1gUirtjg"))
    }

    @Test
    fun anAnswerIsAskedOnceAndSurvivesARestart() = runTest {
        server.enqueue(MockResponse().setResponseCode(200))
        val detector = detector()
        detector.isShort("VBa1gUirtjg")

        assertEquals(true, detector.isShort("VBa1gUirtjg"))
        assertEquals("a fresh detector (process restart, offline) still knows", true, detector().known("VBa1gUirtjg"))
        assertEquals(1, server.requestCount)
    }

    @Test
    fun aRememberedShortIsKnownWithoutAsking() = runTest {
        detector().remember("VBa1gUirtjg")

        assertEquals(true, detector().isShort("VBa1gUirtjg"))
        assertEquals(0, server.requestCount)
    }

    @Test
    fun rememberNeverOverturnsYouTubesAnswer() = runTest {
        server.enqueue(MockResponse().setResponseCode(303).addHeader("Location", "https://www.youtube.com/watch?v=kuCeDPGJnus"))
        val detector = detector()
        detector.isShort("kuCeDPGJnus")

        detector.remember("kuCeDPGJnus")

        assertEquals(false, detector().known("kuCeDPGJnus"))
    }
}
