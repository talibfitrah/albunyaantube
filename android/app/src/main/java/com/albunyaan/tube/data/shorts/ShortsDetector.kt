package com.albunyaan.tube.data.shorts

import android.content.Context
import android.content.SharedPreferences
import androidx.annotation.VisibleForTesting
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import javax.inject.Inject
import javax.inject.Singleton

/**
 * Is this video a Short? Neither the backend nor most lists know; YouTube answers it: `/shorts/{id}`, redirects not
 * followed, is 200 for a Short and 303 to `/watch` for any other video (probed live 2026-12-13). Answers are kept in
 * memory and on disk, so a repeat tap or an offline one is instant. null = unknown: the caller plays it as a video.
 */
@Singleton
class ShortsDetector @VisibleForTesting internal constructor(
    client: OkHttpClient,
    private val prefs: SharedPreferences,
    private val baseUrl: String,
) {
    @Inject
    constructor(client: OkHttpClient, @ApplicationContext context: Context) : this(
        client,
        context.getSharedPreferences("shorts_detector", Context.MODE_PRIVATE),
        "https://www.youtube.com/",
    )

    // The shared client's interceptors are scoped to our backend's host (NetworkModule), as AtomChannelFeedFetcher
    // relies on; a tap must never wait long for an answer.
    private val client = client.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .callTimeout(2, TimeUnit.SECONDS)
        .build()

    private val memory = ConcurrentHashMap<String, Boolean>()

    /** The answer already known, without asking. */
    fun known(videoId: String): Boolean? =
        memory[videoId] ?: if (prefs.contains(videoId)) prefs.getBoolean(videoId, false).also { memory[videoId] = it } else null

    /** A video a channel's Shorts tab lists; an answer YouTube already gave is kept. */
    fun remember(videoId: String) {
        if (known(videoId) == null) store(videoId, true)
    }

    suspend fun isShort(videoId: String): Boolean? = known(videoId) ?: withContext(Dispatchers.IO) {
        val request = Request.Builder().url("${baseUrl}shorts/$videoId").head().build()
        val answer = try {
            client.newCall(request).execute().use { response ->
                when {
                    response.code == 200 -> true
                    // Only a redirect to the video's watch page says "not a Short"; a consent or sign-in wall says nothing.
                    response.isRedirect && response.header("Location").orEmpty().contains("/watch") -> false
                    else -> null
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            null
        }
        answer?.also { store(videoId, it) }
    }

    // ponytail: one entry per video ever checked, never pruned; a few bytes each, cap it if the file ever matters.
    private fun store(videoId: String, isShort: Boolean) {
        memory[videoId] = isShort
        prefs.edit().putBoolean(videoId, isShort).apply()
    }
}
