package com.albunyaan.tube.di

import android.content.Context
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.cache.NoOpCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import dagger.Module
import dagger.Provides
import dagger.hilt.android.qualifiers.ApplicationContext
import dagger.hilt.components.SingletonComponent
import dagger.hilt.testing.TestInstallIn
import java.io.File
import javax.inject.Singleton

/**
 * A [SimpleCache] locks its folder for the whole process, and every test builds its own app graph: they all share
 * one cache, never released, as the app's one process does.
 */
@Module
@TestInstallIn(components = [SingletonComponent::class], replaces = [MediaCacheModule::class])
object TestMediaCacheModule {
    private var cache: SimpleCache? = null

    @OptIn(UnstableApi::class)
    @Provides
    @Singleton
    @Synchronized
    fun provideSimpleCache(@ApplicationContext context: Context): SimpleCache = cache
        ?: SimpleCache(File(context.cacheDir, "media3-test"), NoOpCacheEvictor(), StandaloneDatabaseProvider(context))
            .also { cache = it }
}
