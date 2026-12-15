package com.albunyaan.tube.ui.detail.tabs

import android.os.Bundle
import android.util.Log
import android.view.View
import androidx.core.view.isVisible
import androidx.fragment.app.Fragment
import androidx.fragment.app.viewModels
import androidx.lifecycle.lifecycleScope
import androidx.navigation.fragment.findNavController
import androidx.recyclerview.widget.ConcatAdapter
import androidx.recyclerview.widget.GridLayoutManager
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.BuildConfig
import com.albunyaan.tube.R
import com.albunyaan.tube.data.channel.ChannelShort
import com.albunyaan.tube.data.channel.ChannelTab
import com.albunyaan.tube.data.channel.Page
import com.albunyaan.tube.databinding.FragmentChannelShortsTabBinding
import com.albunyaan.tube.player.PlaybackFeatureFlags
import com.albunyaan.tube.player.PredictivePrefetchController
import com.albunyaan.tube.player.StreamPrefetchService
import com.albunyaan.tube.ui.detail.ChannelDetailFragment
import com.albunyaan.tube.ui.detail.ChannelDetailViewModel
import com.albunyaan.tube.ui.detail.adapters.ChannelShortsAdapter
import com.albunyaan.tube.ui.detail.adapters.ListFooterAdapter
import com.albunyaan.tube.ui.player.PlayerFragment
import com.albunyaan.tube.ui.utils.DpadReturnFocus
import dagger.hilt.android.AndroidEntryPoint
import dagger.hilt.android.lifecycle.withCreationCallback
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import javax.inject.Inject
import com.albunyaan.tube.ui.player.canScrollToMoreItems

/**
 * Fragment for the Shorts tab in Channel Detail.
 * Displays shorts in a grid layout (9:16 thumbnails).
 */
@AndroidEntryPoint
class ChannelShortsTabFragment : Fragment(R.layout.fragment_channel_shorts_tab) {

    @Inject
    lateinit var prefetchService: StreamPrefetchService

    @Inject
    lateinit var featureFlags: PlaybackFeatureFlags

    private var prefetchController: PredictivePrefetchController? = null

    private var binding: FragmentChannelShortsTabBinding? = null

    private var delayedRecheckRetries = 0
    private var delayedAppendRecheckJob: Job? = null
    private var delayedAutofillRecheckJob: Job? = null

    // Footer adapter for pagination (Load More button, loading spinner, error)
    private var footerAdapter: ListFooterAdapter? = null
    private val returnFocus = DpadReturnFocus { adapter.currentList.getOrNull(it)?.id }

    private val channelId: String by lazy {
        requireNotNull(requireParentFragment().arguments?.getString("channelId")) {
            "ChannelShortsTabFragment requires channelId argument"
        }
    }

    private val channelName: String by lazy {
        requireParentFragment().arguments?.getString("channelName") ?: ""
    }

    private val channelAvatarUrl: String? by lazy {
        requireParentFragment().arguments
            ?.getString(ChannelDetailFragment.ARG_CHANNEL_AVATAR_URL)
            ?.takeIf { it.isNotBlank() }
    }

    private val viewModel: ChannelDetailViewModel by viewModels(
        ownerProducer = { requireParentFragment() },
        extrasProducer = {
            requireParentFragment().defaultViewModelCreationExtras.withCreationCallback<ChannelDetailViewModel.Factory> { factory ->
                factory.create(channelId)
            }
        }
    )

    private val adapter by lazy {
        ChannelShortsAdapter { short ->
            findNavController().navigate(
                R.id.action_global_shortsPlayerFragment,
                Bundle().apply {
                    putString("initialShortId", short.id)
                    putString("channelId", channelId)
                    putString("initialShortTitle", short.title)
                    putString("initialChannelName", channelName)
                    putString("initialThumbnailUrl", short.thumbnailUrl)
                    putString("initialChannelAvatarUrl", channelAvatarUrl)
                    putInt("initialDurationSeconds", short.durationSeconds ?: 0)
                    // Marks the player surface as a Short so the kebab's
                    // Report action targets the channel's shorts exclusion
                    // bucket instead of the regular videos bucket.
                    putString(PlayerFragment.ARG_CONTENT_SUBTYPE, "SHORT")
                    // Owner request: swipe up to this channel's next Short.
                    putBoolean("channelQueue", true)
                }
            )
        }
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        binding = FragmentChannelShortsTabBinding.bind(view)
        returnFocus.viewCreated(savedInstanceState)

        setupRecyclerView()
        setupSwipeRefresh()
        setupErrorRetry()
        observeState()
        if (featureFlags.isPredictivePrefetchEnabled) {
            prefetchController = PredictivePrefetchController(
                prefetchService,
                viewLifecycleOwner.lifecycleScope,
                videoIdResolver = { pos -> adapter.currentList.getOrNull(pos)?.id }
            )
            binding?.shortsRecycler?.let { prefetchController?.attach(it) }
        }
    }

    private fun setupRecyclerView() {
        binding?.apply {
            // Get span count from resources (2 for phone, 4-5 for tablet/TV)
            val spanCount = resources.getInteger(R.integer.channel_shorts_span_count)
            val layoutManager = GridLayoutManager(requireContext(), spanCount)

            // Create footer adapter for pagination footer
            footerAdapter = ListFooterAdapter(
                onLoadMoreClick = { onLoadMoreClicked() },
                onRetryClick = {
                    resetAutofillCounter()
                    viewModel.retryAppend(ChannelTab.SHORTS)
                }
            )

            // Use ConcatAdapter to combine content adapter with footer
            val concatAdapter = ConcatAdapter(adapter, footerAdapter!!)
            shortsRecycler.layoutManager = layoutManager
            shortsRecycler.adapter = concatAdapter

            // Make footer span full width in grid layout
            layoutManager.spanSizeLookup = object : GridLayoutManager.SpanSizeLookup() {
                override fun getSpanSize(position: Int): Int {
                    // Footer is always the last item when visible
                    // If position >= content adapter item count, it's the footer
                    return if (position >= adapter.itemCount) spanCount else 1
                }
            }

            // Pagination scroll listener
            shortsRecycler.addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrolled(recyclerView: RecyclerView, dx: Int, dy: Int) {
                    if (dy > 0) {
                        val lm = recyclerView.layoutManager as GridLayoutManager
                        val lastVisible = lm.findLastVisibleItemPosition()
                        val total = lm.itemCount
                        val accepted = viewModel.onListScrolled(ChannelTab.SHORTS, lastVisible, total)
                        if (!accepted) scheduleDelayedAppendRecheck()
                    }
                }
            })
        }
    }

    private fun scheduleDelayedAppendRecheck() {
        if (delayedAppendRecheckJob?.isActive == true) return
        delayedAppendRecheckJob = viewLifecycleOwner.lifecycleScope.launch {
            try {
                delay(AUTOFILL_RECHECK_DELAY_MS)
                if (binding == null || !isAdded || !isResumed) return@launch
                val currentState = viewModel.shortsState.value
                // Retry if Loaded+not appending, OR if ErrorAppend (append failed and should retry)
                val shouldRetry = when (currentState) {
                    is ChannelDetailViewModel.PaginatedState.Loaded ->
                        currentState.nextPage != null && !currentState.isAppending
                    is ChannelDetailViewModel.PaginatedState.ErrorAppend ->
                        currentState.nextPage != null
                    else -> false
                }
                if (shouldRetry) {
                    viewModel.loadNextPage(ChannelTab.SHORTS)
                }
            } finally {
                delayedAppendRecheckJob = null
            }
        }
    }

    /**
     * Called when user taps "Load More" button in the footer.
     * Clears pending re-checks and loads the next page.
     */
    private fun onLoadMoreClicked() {
        resetAutofillCounter()
        viewModel.loadNextPage(ChannelTab.SHORTS)
    }

    private fun setupSwipeRefresh() {
        binding?.swipeRefresh?.setColorSchemeResources(R.color.primary_green)
        binding?.swipeRefresh?.setOnRefreshListener {
            resetAutofillCounter()
            viewModel.loadInitial(ChannelTab.SHORTS, forceRefresh = true)
        }
    }

    /**
     * Clear pending autofill re-checks and the Load-more flag on a fresh load (pull-to-refresh, Load more).
     */
    private fun resetAutofillCounter() {
        delayedRecheckRetries = 0
        delayedAppendRecheckJob?.cancel()
        delayedAppendRecheckJob = null
        delayedAutofillRecheckJob?.cancel()
        delayedAutofillRecheckJob = null
        // Clear the load more footer flag when resetting
        viewModel.setShowLoadMoreFooter(ChannelTab.SHORTS, false)
    }

    private fun setupErrorRetry() {
        binding?.shortsErrorState?.retryButton?.setOnClickListener {
            resetAutofillCounter() // Reset counter when retrying after error
            viewModel.retryInitial(ChannelTab.SHORTS)
        }
    }

    private fun observeState() {
        viewLifecycleOwner.lifecycleScope.launch {
            viewModel.shortsState.collect { state ->
                updateUI(state)
            }
        }
    }

    private fun updateUI(state: ChannelDetailViewModel.PaginatedState<ChannelShort>) {
        binding?.apply {
            swipeRefresh.isRefreshing = false

            when (state) {
                is ChannelDetailViewModel.PaginatedState.Idle -> {
                    viewModel.loadInitial(ChannelTab.SHORTS)
                }
                is ChannelDetailViewModel.PaginatedState.LoadingInitial -> {
                    shortsSkeletonContainer.isVisible = true
                    shortsRecycler.isVisible = false
                    shortsEmptyState.root.isVisible = false
                    shortsErrorState.root.isVisible = false
                }
                is ChannelDetailViewModel.PaginatedState.Loaded -> {
                    shortsSkeletonContainer.isVisible = false
                    shortsRecycler.isVisible = true
                    shortsEmptyState.root.isVisible = false
                    shortsErrorState.root.isVisible = false
                    adapter.submitList(state.items)

                    // Update footer state
                    footerAdapter?.setState(
                        when {
                            state.isAppending -> ListFooterAdapter.FooterState.Loading
                            state.showLoadMoreFooter && state.nextPage != null -> ListFooterAdapter.FooterState.LoadMore
                            else -> ListFooterAdapter.FooterState.Hidden
                        }
                    )

                    // Auto-load more if list can't scroll (too few items to fill viewport)
                    checkAutofillPagination(state.items.size, state.nextPage, state.isAppending)
                }
                is ChannelDetailViewModel.PaginatedState.Empty -> {
                    shortsSkeletonContainer.isVisible = false
                    shortsRecycler.isVisible = false
                    shortsEmptyState.root.isVisible = true
                    shortsErrorState.root.isVisible = false
                    shortsEmptyState.emptyBody.setText(R.string.channel_shorts_empty)
                }
                is ChannelDetailViewModel.PaginatedState.ErrorInitial -> {
                    shortsSkeletonContainer.isVisible = false
                    shortsRecycler.isVisible = false
                    shortsEmptyState.root.isVisible = false
                    shortsErrorState.root.isVisible = true
                }
                is ChannelDetailViewModel.PaginatedState.ErrorAppend -> {
                    // Keep list visible, show error in footer with retry option
                    shortsSkeletonContainer.isVisible = false
                    shortsRecycler.isVisible = true
                    shortsEmptyState.root.isVisible = false
                    shortsErrorState.root.isVisible = false
                    adapter.submitList(state.items)
                    // Show error in footer with retry button
                    footerAdapter?.setState(ListFooterAdapter.FooterState.Error(state.message))
                }
            }
        }
    }

    /**
     * Check if we need to auto-load more items because the list can't scroll.
     * This handles the case where the first page has too few items to fill the viewport,
     * so scroll-based pagination never triggers.
     *
     * @param itemCount Current number of items in the list
     * @param nextPage The next page token if available
     * @param isAppending Whether a load is already in progress
     */
    private fun checkAutofillPagination(itemCount: Int, nextPage: Page?, isAppending: Boolean) {
        val recyclerView = binding?.shortsRecycler ?: return

        // Only autofill if we have more pages available and not already loading
        if (nextPage == null) return
        if (isAppending) return // Already loading

        // No cap (CLAUDE.md: a list whose items fit must load the next page itself; owner 2026-12-13: every video
        // down to the first upload). It stops when the list can scroll or the channel has no next page; the
        // ViewModel's 1 s minimum between appends bounds the rate.
        // Post to ensure layout is complete before checking scroll capability
        recyclerView.post {
            // Lifecycle safety: check if view is still attached
            if (binding == null || !isAdded || !isResumed) {
                if (BuildConfig.DEBUG) {
                    Log.d(TAG, "SHORTS: skipping autofill - view no longer active")
                }
                return@post
            }

            // If can't scroll down, but there are more pages, load them
            if (!recyclerView.canScrollToMoreItems()) {
                val accepted = viewModel.loadNextPage(ChannelTab.SHORTS)
                if (accepted) {
                    delayedRecheckRetries = 0  // a later rate-limited request gets its re-check again
                    if (BuildConfig.DEBUG) {
                        Log.d(TAG, "SHORTS: autofill triggered, $itemCount items, canScroll=false")
                    }
                } else {
                    // Request was rate-limited or already loading; schedule delayed re-check
                    if (BuildConfig.DEBUG) {
                        Log.d(TAG, "SHORTS: autofill request rejected (rate limited or already loading), scheduling re-check")
                    }
                    scheduleDelayedAutofillRecheck()
                }
            }
        }
    }

    /**
     * Schedule a delayed re-check for autofill pagination after rate limiting.
     * This ensures we retry after the rate limit window expires.
     */
    private fun scheduleDelayedAutofillRecheck() {
        if (delayedRecheckRetries >= MAX_DELAYED_RECHECK_RETRIES) {
            if (BuildConfig.DEBUG) {
                Log.d(TAG, "SHORTS: delayed recheck limit reached ($MAX_DELAYED_RECHECK_RETRIES), stopping")
            }
            return
        }
        if (delayedAutofillRecheckJob?.isActive == true) return

        delayedAutofillRecheckJob = viewLifecycleOwner.lifecycleScope.launch {
            try {
                delay(AUTOFILL_RECHECK_DELAY_MS)
                delayedRecheckRetries++
                // Re-check only if view is still active
                if (binding != null && isAdded && isResumed) {
                    val currentState = viewModel.shortsState.value
                    if (currentState is ChannelDetailViewModel.PaginatedState.Loaded) {
                        checkAutofillPagination(currentState.items.size, currentState.nextPage, currentState.isAppending)
                    }
                }
            } finally {
                delayedAutofillRecheckJob = null
            }
        }
    }

    override fun onResume() {
        super.onResume()
        // Posted: the pager's restoring layout clears focus (ViewPager2 calls clearFocus() on page selection) after this.
        binding?.shortsRecycler?.let { list -> list.post { returnFocus.restore(list) } }
    }

    override fun onStop() {
        super.onStop()
        returnFocus.remember(binding?.shortsRecycler)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        returnFocus.save(outState) // the process may die in the background
    }

    override fun onDestroyView() {
        delayedAppendRecheckJob?.cancel()
        delayedAppendRecheckJob = null
        delayedAutofillRecheckJob?.cancel()
        delayedAutofillRecheckJob = null
        prefetchController?.detach()
        prefetchController = null
        footerAdapter = null
        binding = null
        super.onDestroyView()
    }

    companion object {
        private const val TAG = "ChannelShortsTab"
        /**
         * Delay before re-checking autofill pagination after rate-limiting.
         * Set slightly above the rate limit interval (1000ms) to ensure the next request is accepted.
         */
        private const val AUTOFILL_RECHECK_DELAY_MS = 1100L

        private const val MAX_DELAYED_RECHECK_RETRIES = 1
    }
}
