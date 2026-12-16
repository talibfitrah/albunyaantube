package com.albunyaan.tube.di

import android.app.ActivityManager
import android.content.Context
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.android.qualifiers.ApplicationContext
import dagger.hilt.components.SingletonComponent
import java.io.File
import javax.inject.Singleton

/**
 * The player's media cache, alone in its module so instrumentation tests can replace it: a [SimpleCache] locks its
 * folder for the whole process, and every test builds its own app graph.
 */
@Module
@InstallIn(SingletonComponent::class)
object MediaCacheModule {
    private const val MEDIA3_CACHE_LOW_RAM_BYTES = 256L * 1024L * 1024L
    private const val MEDIA3_CACHE_DEFAULT_BYTES = 512L * 1024L * 1024L

    @OptIn(UnstableApi::class)
    @Provides
    @Singleton
    fun provideSimpleCache(@ApplicationContext context: Context): SimpleCache {
        val cacheDir = File(context.cacheDir, "media3")
        val dbProvider = StandaloneDatabaseProvider(context)
        val evictor = LeastRecentlyUsedCacheEvictor(media3CacheSizeBytes(context))
        return SimpleCache(cacheDir, evictor, dbProvider)
    }

    private fun media3CacheSizeBytes(context: Context): Long {
        val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        return if (activityManager?.isLowRamDevice == true) {
            MEDIA3_CACHE_LOW_RAM_BYTES
        } else {
            MEDIA3_CACHE_DEFAULT_BYTES
        }
    }
}
