package com.albunyaan.tube.ui.detail.tabs

import android.os.Bundle
import android.view.View
import androidx.fragment.app.viewModels
import androidx.lifecycle.lifecycleScope
import androidx.navigation.fragment.findNavController
import androidx.recyclerview.widget.ListAdapter
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.R
import com.albunyaan.tube.data.channel.ChannelTab
import com.albunyaan.tube.data.channel.ChannelVideo
import com.albunyaan.tube.player.PlaybackFeatureFlags
import com.albunyaan.tube.player.PredictivePrefetchController
import com.albunyaan.tube.player.StreamPrefetchService
import com.albunyaan.tube.ui.detail.ChannelDetailViewModel
import com.albunyaan.tube.ui.detail.adapters.ChannelVideoAdapter
import dagger.hilt.android.AndroidEntryPoint
import dagger.hilt.android.lifecycle.withCreationCallback
import kotlinx.coroutines.flow.StateFlow
import javax.inject.Inject

/**
 * Fragment for the Videos tab in Channel Detail.
 * Displays a paginated list of channel videos.
 */
@AndroidEntryPoint
class ChannelVideosTabFragment : BaseChannelListTabFragment<ChannelVideo>() {

    @Inject
    lateinit var prefetchService: StreamPrefetchService

    @Inject
    lateinit var featureFlags: PlaybackFeatureFlags

    @Inject
    lateinit var videoOpener: com.albunyaan.tube.ui.shorts.VideoOpener

    private var prefetchController: PredictivePrefetchController? = null

    override val tab: ChannelTab = ChannelTab.VIDEOS
    override val emptyMessageRes: Int = R.string.channel_videos_empty

    private val channelId: String by lazy {
        requireNotNull(requireParentFragment().arguments?.getString("channelId")) {
            "ChannelVideosTabFragment requires channelId argument"
        }
    }

    override val viewModel: ChannelDetailViewModel by viewModels(
        ownerProducer = { requireParentFragment() },
        extrasProducer = {
            requireParentFragment().defaultViewModelCreationExtras.withCreationCallback<ChannelDetailViewModel.Factory> { factory ->
                factory.create(channelId)
            }
        }
    )

    private val adapter by lazy {
        ChannelVideoAdapter { video ->
            prefetchService.triggerPrefetch(video.id, lifecycleScope)
            // Navigate to video player. Pass channelId so the player kebab's
            // Report action can scope the report to this channel as parent.
            videoOpener.open(
                this@ChannelVideosTabFragment,
                android.os.Bundle().apply {
                    putString("videoId", video.id)
                    putString("title", video.title)
                    putString("channelId", channelId)
                    putString("channelName", video.uploaderName ?: "")
                    putString("thumbnailUrl", video.thumbnailUrl ?: "")
                    putInt("durationSeconds", video.durationSeconds ?: 0)
                    putLong("viewCount", video.viewCount ?: -1L)
                    // Owner request: Up next lists this channel's videos after this one.
                    putBoolean("channelQueue", true)
                }
            )
        }
    }

    override fun getState(): StateFlow<ChannelDetailViewModel.PaginatedState<ChannelVideo>> = viewModel.videosState

    override fun createAdapter(): RecyclerView.Adapter<*> = adapter

    override fun itemIdAt(position: Int) = adapter.currentList.getOrNull(position)?.id

    override fun updateAdapterData(items: List<ChannelVideo>) {
        adapter.submitList(items)
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        if (featureFlags.isPredictivePrefetchEnabled) {
            prefetchController = PredictivePrefetchController(
                prefetchService,
                viewLifecycleOwner.lifecycleScope,
                videoIdResolver = { pos -> adapter.currentList.getOrNull(pos)?.id }
            )
            binding?.tabRecycler?.let { prefetchController?.attach(it) }
        }
    }

    override fun onDestroyView() {
        prefetchController?.detach()
        prefetchController = null
        super.onDestroyView()
    }
}
