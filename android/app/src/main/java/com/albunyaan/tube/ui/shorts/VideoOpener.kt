package com.albunyaan.tube.ui.shorts

import android.os.Bundle
import androidx.annotation.VisibleForTesting
import androidx.core.os.bundleOf
import androidx.fragment.app.Fragment
import androidx.lifecycle.lifecycleScope
import androidx.navigation.NavOptions
import androidx.navigation.fragment.findNavController
import com.albunyaan.tube.R
import com.albunyaan.tube.data.shorts.ShortsDetector
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import javax.inject.Inject
import javax.inject.Singleton

/**
 * Every "open a video" tap goes through here (owner 2026-12-13: "ALL shorts must open in the shorts player no matter
 * from where they are opened"). A Short opens in the Shorts player, alone; anything else, or no answer, opens as
 * before. Queue playback (Play all, shuffle, auto-advance) is not opening and stays in the regular player.
 */
@Singleton
class VideoOpener @Inject constructor(private val shorts: ShortsDetector) {

    private var asking: Job? = null

    /** A tap whose regular route is [playerDestination] with [playerArgs] (the regular player's own args). */
    fun open(
        fragment: Fragment,
        playerArgs: Bundle,
        playerDestination: Int = R.id.action_global_playerFragment,
    ) {
        val videoId = playerArgs.getString("videoId").orEmpty()
        val openRegular = { fragment.findNavController().navigate(playerDestination, playerArgs) }
        // A live stream is never a Short, and needs the regular player's live handling (heartbeat, recovery).
        if (playerArgs.getString("liveChannelId") != null || playerArgs.getString("liveLink") != null) return openRegular()
        open(fragment, videoId, shortsArgs(videoId, playerArgs), openRegular = openRegular)
    }

    /** A tap whose regular route is [openRegular]; a Short opens with [shortsArgs] (see [Companion.shortsArgs]). */
    fun open(fragment: Fragment, videoId: String, shortsArgs: Bundle, navOptions: NavOptions? = null, openRegular: () -> Unit) {
        val nav = fragment.findNavController()
        val from = nav.currentDestination?.id
        decide(fragment.viewLifecycleOwner.lifecycleScope, videoId, stillHere = { nav.currentDestination?.id == from }) { isShort ->
            if (isShort) nav.navigate(R.id.action_global_shortsPlayerFragment, shortsArgs, navOptions) else openRegular()
        }
    }

    /**
     * Opens at once when the answer is known; else asks first, then opens only if the screen is still the one tapped
     * ([stillHere]; [scope] dies with it). A tap while asking is dropped: one tap, one screen.
     */
    @VisibleForTesting
    internal fun decide(scope: CoroutineScope, videoId: String, stillHere: () -> Boolean, open: (isShort: Boolean) -> Unit) {
        if (videoId.isBlank()) return open(false)
        shorts.known(videoId)?.let { return open(it) }
        if (asking?.isActive == true) return
        asking = scope.launch {
            val isShort = shorts.isShort(videoId) == true
            if (stillHere()) open(isShort)
        }.also { job -> job.invokeOnCompletion { if (asking === job) asking = null } }
    }

    companion object {
        /** The Shorts player's args from the regular player's: the Short plays alone (as its deep link does). */
        fun shortsArgs(videoId: String, playerArgs: Bundle = Bundle.EMPTY): Bundle = bundleOf(
            "initialShortId" to videoId,
            "initialShortTitle" to playerArgs.getString("title"),
            "initialChannelName" to playerArgs.getString("channelName"),
            "initialThumbnailUrl" to playerArgs.getString("thumbnailUrl")?.takeIf { it.isNotBlank() },
            "initialDurationSeconds" to playerArgs.getInt("durationSeconds"),
            // Only a channel screen's own (approved) channel; otherwise the Shorts player names one only once the
            // registry approved its uploader (owner ruling 2026-12-12).
            "channelId" to playerArgs.getString("channelId")?.takeIf { it.isNotBlank() },
        )
    }
}
