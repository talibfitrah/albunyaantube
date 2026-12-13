package com.albunyaan.tube.ui.shorts

import android.view.KeyEvent
import android.view.View
import androidx.core.view.children
import androidx.media3.ui.PlayerView
import androidx.recyclerview.widget.RecyclerView
import coil.load
import coil.request.CachePolicy
import coil.transform.CircleCropTransformation
import com.albunyaan.tube.R
import com.albunyaan.tube.data.shorts.ShortsItem
import com.albunyaan.tube.databinding.ItemShortsPageBinding

/**
 * Binds one [ShortsItem] to the views defined in `item_shorts_page.xml`.
 *
 * The ViewHolder exposes its [PlayerView] so [ShortsPlayerFragment] /
 * [PlayerBinder] can attach the shared ExoPlayer instance on page change.
 */
class ShortsPageViewHolder(
    private val binding: ItemShortsPageBinding
) : RecyclerView.ViewHolder(binding.root) {

    /** The PlayerView for this page; bound by [PlayerBinder.bind]. */
    val playerView: PlayerView get() = binding.shortPlayerView

    /** The scrubber timeline for this page; driven by the fragment. */
    val timeBar: androidx.media3.ui.DefaultTimeBar get() = binding.shortTimeBar

    fun bind(
        item: ShortsItem,
        isLiked: Boolean,
        hasMultipleAudioTracks: Boolean,
        onLike: () -> Unit,
        onShare: () -> Unit,
        onDownload: () -> Unit,
        onChannelTap: () -> Unit,
        onTapVideo: () -> Unit,
        onAudioTrackTap: () -> Unit,
        hasSubtitles: Boolean = false,
        onSubtitleTap: () -> Unit = {}
    ) {
        binding.shortTitle.text = item.title

        // The channel row only for a Short that carries its approved channel's id (a channel's
        // Shorts tab). Owner ruling 2026-12-12: a feed or id-seeded Short names no channel, even
        // once its resolve fills channelName (kept for favourites). Title and video stay visible.
        val hasChannelInfo = item.channelName.isNotBlank() && item.channelId.isNotBlank()
        binding.shortChannelAvatar.visibility = if (hasChannelInfo) View.VISIBLE else View.GONE
        binding.shortChannelHandle.visibility = if (hasChannelInfo) View.VISIBLE else View.GONE

        if (hasChannelInfo) {
            // Prefix with "@" to match common shorts UI. The string is pulled
            // from resources so RTL locales can inject a bidi control (LRM) to
            // keep the "@" on the visual left of an LTR handle inside an RTL
            // paragraph — see values-ar/strings.xml.
            val ctx = binding.shortChannelHandle.context
            binding.shortChannelHandle.text =
                ctx.getString(R.string.shorts_channel_handle, item.channelName)
        }

        setLiked(isLiked)

        // Load avatar via Coil with circle crop and a safe placeholder.
        val placeholder = R.drawable.home_channel_avatar_bg
        val avatarUrl = item.channelAvatarUrl
        if (!avatarUrl.isNullOrBlank()) {
            binding.shortChannelAvatar.load(avatarUrl) {
                placeholder(placeholder)
                error(placeholder)
                transformations(CircleCropTransformation())
                memoryCachePolicy(CachePolicy.ENABLED)
                diskCachePolicy(CachePolicy.ENABLED)
                networkCachePolicy(CachePolicy.ENABLED)
            }
        } else {
            binding.shortChannelAvatar.setImageResource(placeholder)
        }

        binding.shortLikeBtn.setOnClickListener { onLike() }
        binding.shortShareBtn.setOnClickListener { onShare() }
        binding.shortDownloadBtn.setOnClickListener { onDownload() }
        binding.shortChannelAvatar.setOnClickListener { onChannelTap() }
        binding.shortChannelHandle.setOnClickListener { onChannelTap() }
        binding.shortTapTarget.setOnClickListener { onTapVideo() }

        // Audio-language rail button: only shown when the current short
        // exposes ≥2 audio languages. Defaults to gone in XML; the adapter
        // flips it visible reactively as streams resolve.
        binding.shortAudioTrackBtn.visibility =
            if (hasMultipleAudioTracks) View.VISIBLE else View.GONE
        binding.shortAudioTrackBtn.setOnClickListener { onAudioTrackTap() }

        binding.shortSubtitleBtn.visibility = if (hasSubtitles) View.VISIBLE else View.GONE
        binding.shortSubtitleBtn.setOnClickListener { onSubtitleTap() }
    }

    /**
     * Remote: the Short on screen takes focus (else it stays on the nav rail, where Down walks the rail). Up/Down
     * [step] to the previous/next Short; toward the action column reaches it, the other side the nav rail; from the
     * column, back toward the video returns to it (the video spans the page, so focus search by position misses it).
     */
    fun takeDpadFocus(step: (Int) -> Boolean) {
        val video = binding.shortTapTarget
        val rtl = video.layoutDirection == View.LAYOUT_DIRECTION_RTL
        val towardColumn = if (rtl) KeyEvent.KEYCODE_DPAD_LEFT else KeyEvent.KEYCODE_DPAD_RIGHT
        video.setOnKeyListener { _, keyCode, event ->
            event.action == KeyEvent.ACTION_DOWN && when (keyCode) {
                // Nowhere to step (a lone Short, either end of the queue): not handled, so focus search goes on.
                KeyEvent.KEYCODE_DPAD_DOWN -> step(1)
                KeyEvent.KEYCODE_DPAD_UP -> step(-1)
                towardColumn -> binding.shortActionRail.requestFocus()
                else -> false
            }
        }
        binding.shortActionRail.children.forEach { if (rtl) it.nextFocusRightId = video.id else it.nextFocusLeftId = video.id }
        // Keys work whenever the Short has focus (a remote may take over from touch later); only taking it waits for one.
        if (!video.isInTouchMode) video.requestFocus()
    }

    /** Update only the Like icon, leaving the language and subtitle buttons as the count flows set them. */
    fun setLiked(isLiked: Boolean) {
        binding.shortLikeBtn.setImageResource(
            if (isLiked) R.drawable.ic_shorts_like_filled else R.drawable.ic_shorts_like
        )
    }

    /**
     * Update only the audio-language button visibility without rebinding the
     * whole page. Called when stream resolution completes after the initial
     * bind, so the button can appear mid-playback without flicker.
     */
    fun setAudioTrackButtonVisible(visible: Boolean) {
        binding.shortAudioTrackBtn.visibility = if (visible) View.VISIBLE else View.GONE
    }

    /**
     * Update only the subtitle button visibility without rebinding the whole
     * page. Called reactively when stream resolution populates subtitle tracks.
     */
    fun setSubtitleButtonVisible(visible: Boolean) {
        binding.shortSubtitleBtn.visibility = if (visible) View.VISIBLE else View.GONE
    }

    /**
     * Flash the centered play/pause overlay. When [isPlaying] is true the
     * indicator shows the pause glyph for [AUTO_HIDE_MS] and fades out —
     * giving quick visual feedback that a tap resumed playback. When false
     * the play glyph stays visible persistently (paused state should be
     * obvious).
     */
    fun flashPlayPauseIndicator(isPlaying: Boolean) {
        val view = binding.shortPlayPauseIndicator
        view.animate().cancel()
        view.setImageResource(
            if (isPlaying) R.drawable.ic_shorts_pause_indicator
            else R.drawable.ic_shorts_play_indicator
        )
        view.alpha = 1f
        view.visibility = View.VISIBLE
        if (isPlaying) {
            view.animate()
                .alpha(0f)
                .setStartDelay(AUTO_HIDE_MS)
                .setDuration(FADE_MS)
                .withEndAction { view.visibility = View.GONE }
                .start()
        }
    }

    /** Hide the overlay immediately — useful on page recycle. */
    fun clearPlayPauseIndicator() {
        val view = binding.shortPlayPauseIndicator
        view.animate().cancel()
        view.alpha = 0f
        view.visibility = View.GONE
    }

    companion object {
        private const val AUTO_HIDE_MS = 600L
        private const val FADE_MS = 250L
    }
}
