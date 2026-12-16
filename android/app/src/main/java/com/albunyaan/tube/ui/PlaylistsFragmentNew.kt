package com.albunyaan.tube.ui

import android.os.Bundle
import android.util.Log
import android.view.View
import androidx.core.os.bundleOf
import androidx.fragment.app.Fragment
import androidx.fragment.app.viewModels
import androidx.lifecycle.lifecycleScope
import androidx.navigation.fragment.findNavController
import androidx.recyclerview.widget.GridLayoutManager
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import com.albunyaan.tube.R
import com.albunyaan.tube.ui.utils.DpadReturnFocus
import com.albunyaan.tube.app.AppLifecycleTracker
import com.albunyaan.tube.data.filters.FilterManager
import com.albunyaan.tube.data.model.ContentItem
import com.albunyaan.tube.data.model.ContentType
import com.albunyaan.tube.data.source.ContentService
import com.albunyaan.tube.databinding.FragmentSimpleListBinding
import com.albunyaan.tube.ui.adapters.PlaylistAdapter
import com.albunyaan.tube.ui.detail.PlaylistDetailFragment
import com.albunyaan.tube.ui.utils.AutofillPaginationHelper
import com.albunyaan.tube.ui.utils.isTablet
import com.albunyaan.tube.ui.utils.updateCategoryFilter
import com.google.android.material.snackbar.Snackbar
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import javax.inject.Inject
import javax.inject.Named

@AndroidEntryPoint
class PlaylistsFragmentNew : Fragment(R.layout.fragment_simple_list) {

    private var binding: FragmentSimpleListBinding? = null
    private lateinit var adapter: PlaylistAdapter

    @Inject
    @Named("real")
    lateinit var contentService: ContentService

    @Inject
    lateinit var filterManager: FilterManager

    @Inject
    lateinit var lifecycleTracker: AppLifecycleTracker

    private val viewModel: ContentListViewModel by viewModels {
        ContentListViewModel.Factory(
            contentService,
            ContentType.PLAYLISTS,
            lifecycleTracker.returnsAfterIdle,
        )
    }

    private val autofillHelper = AutofillPaginationHelper(TAG)

    /** Remote: Back from the screen a row opened focuses that row again, not the first tab (`DpadReturnFocus`). */
    private val returnFocus = DpadReturnFocus { adapter.currentList.getOrNull(it)?.id }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        binding = FragmentSimpleListBinding.bind(view)
        returnFocus.viewCreated(savedInstanceState)

        setupRecyclerView()
        setupSwipeRefresh()
        setupSearchButton()
        observeFilters()
        observeViewModel()
    }

    private fun setupSearchButton() {
        binding?.searchButton?.setOnClickListener { findNavController().navigate(R.id.searchFragment) }
    }

    private fun observeFilters() {
        viewLifecycleOwner.lifecycleScope.launch {
            filterManager.state.collectLatest { filterState ->
                Log.d(TAG, "Filter state changed: category=${filterState.category}")
                autofillHelper.reset()
                viewModel.setFilters(filterState)
                binding?.filterChip?.updateCategoryFilter(filterState.category, filterState.categoryName) {
                    Log.d(TAG, "Clearing category filter")
                    filterManager.setCategory(null)
                }
            }
        }
    }

    private fun setupSwipeRefresh() {
        binding?.swipeRefresh?.setOnRefreshListener {
            autofillHelper.reset()
            viewModel.refresh()
        }
    }

    private fun setupRecyclerView() {
        adapter = PlaylistAdapter { playlist ->
            val args = bundleOf(
                PlaylistDetailFragment.ARG_PLAYLIST_ID to playlist.id,
                PlaylistDetailFragment.ARG_PLAYLIST_TITLE to playlist.title
            )
            findNavController().navigate(R.id.action_playlistsFragment_to_playlistDetailFragment, args)
        }

        binding?.recyclerView?.apply {
            // Use grid layout on tablets for better use of screen real estate
            // Phone: 1 column (list), Tablet: 3 columns, TV: 4 columns (from resources)
            layoutManager = if (requireContext().isTablet()) {
                val spanCount = resources.getInteger(R.integer.grid_span_count_default).coerceIn(2, 4)
                GridLayoutManager(requireContext(), spanCount)
            } else {
                LinearLayoutManager(requireContext())
            }
            adapter = this@PlaylistsFragmentNew.adapter

            // Infinite scroll listener with Fragment-side guards
            addOnScrollListener(object : RecyclerView.OnScrollListener() {
                override fun onScrolled(recyclerView: RecyclerView, dx: Int, dy: Int) {
                    // Only trigger on scroll down
                    if (dy <= 0) return

                    // Fragment-side guard: early exit if cannot load more
                    if (!viewModel.canLoadMore) return

                    val lm = recyclerView.layoutManager
                    val totalItems = lm?.itemCount ?: return
                    val lastVisible = when (lm) {
                        is GridLayoutManager -> lm.findLastVisibleItemPosition()
                        is LinearLayoutManager -> lm.findLastVisibleItemPosition()
                        else -> return
                    }

                    // Load more when 5 items from bottom (threshold for smooth UX)
                    if (lastVisible >= totalItems - LOAD_MORE_THRESHOLD) {
                        viewModel.loadMore()
                    }
                }
            })
        }
    }

    private fun observeViewModel() {
        viewLifecycleOwner.lifecycleScope.launch {
            viewModel.content.collect { state ->
                // A recreated view starts with an empty adapter: put back the rows a load or a failure keeps up.
                if (state !is ContentListViewModel.ContentState.Success && adapter.currentList.isEmpty() && state.items.isNotEmpty()) {
                    adapter.submitList(state.items.filterIsInstance<ContentItem.Playlist>())
                }
                when (state) {
                    is ContentListViewModel.ContentState.Loading -> {
                        Log.d(TAG, "Loading playlists (type=${state.type})...")
                        when (state.type) {
                            ContentListViewModel.LoadingType.INITIAL -> {
                                binding?.swipeRefresh?.isRefreshing = false
                                binding?.swipeRefresh?.visibility = View.GONE
                                binding?.listSkeleton?.root?.visibility = View.VISIBLE
                                binding?.loadingMore?.visibility = View.GONE
                                binding?.emptyState?.visibility = View.GONE
                            }
                            ContentListViewModel.LoadingType.REFRESH -> {
                                binding?.swipeRefresh?.isRefreshing = true
                                binding?.loadingMore?.visibility = View.GONE
                            }
                            ContentListViewModel.LoadingType.PAGINATION -> {
                                binding?.swipeRefresh?.isRefreshing = false
                                binding?.loadingMore?.visibility = View.VISIBLE
                            }
                        }
                    }
                    is ContentListViewModel.ContentState.Success -> {
                        val playlists = state.items.filterIsInstance<ContentItem.Playlist>()
                        Log.d(TAG, "Playlists loaded: ${playlists.size} items, hasMore=${state.hasMoreData}")
                        binding?.let { binding ->
                            binding.listSkeleton.root.visibility = View.GONE
                            binding.swipeRefresh.visibility = View.VISIBLE
                            binding.swipeRefresh.isRefreshing = false
                            binding.loadingMore.visibility = View.GONE

                            state.paginationError?.let { errorMessage ->
                                val message = if (errorMessage.isBlank()) getString(R.string.list_error_title) else errorMessage
                                Snackbar.make(binding.root, message, Snackbar.LENGTH_SHORT).show()
                            }

                            val screenWidthDp = resources.configuration.smallestScreenWidthDp
                            val rv = binding.recyclerView
                            val toTop = opensAtTop(adapter.currentList, playlists, state.inPlace, atTop = !rv.canScrollVertically(-1))
                            adapter.submitList(playlists) {
                                if (toTop) rv.scrollToPosition(0)
                                autofillHelper.check(
                                    itemCount = playlists.size,
                                    hasMoreData = state.hasMoreData,
                                    hasPaginationError = state.paginationError != null,
                                    smallestScreenWidthDp = screenWidthDp,
                                    recyclerView = rv,
                                    isViewActive = { this@PlaylistsFragmentNew.binding != null && isAdded },
                                    canLoadMore = { viewModel.canLoadMore },
                                    loadMore = { viewModel.loadMore() }
                                )
                            }

                            if (playlists.isEmpty()) {
                                binding.emptyState.visibility = View.VISIBLE
                                binding.recyclerView.visibility = View.GONE
                                binding.emptyIcon.setImageResource(R.drawable.ic_playlists)
                                binding.emptyTitle.text = getString(R.string.playlists_empty_title)
                                binding.emptySubtitle.text = getString(R.string.playlists_empty_subtitle)
                            } else {
                                binding.emptyState.visibility = View.GONE
                                binding.recyclerView.visibility = View.VISIBLE
                            }
                        }
                    }
                    is ContentListViewModel.ContentState.Error -> {
                        binding?.swipeRefresh?.isRefreshing = false
                        binding?.loadingMore?.visibility = View.GONE
                        if (adapter.currentList.isEmpty()) {
                            // Initial load failure (typically offline): keep skeletons,
                            // global banner explains why.
                            binding?.listSkeleton?.root?.visibility = View.VISIBLE
                            binding?.swipeRefresh?.visibility = View.GONE
                        } else {
                            binding?.listSkeleton?.root?.visibility = View.GONE
                            binding?.swipeRefresh?.visibility = View.VISIBLE
                        }
                        Log.e(TAG, "Error loading playlists: ${state.message}")
                    }
                }
            }
        }
    }

    companion object {
        private const val TAG = "PlaylistsFragmentNew"
        private const val LOAD_MORE_THRESHOLD = 5
    }

    override fun onResume() {
        super.onResume()
        binding?.recyclerView?.let { list -> list.post { returnFocus.restore(list) } }
    }

    override fun onStop() {
        super.onStop()
        returnFocus.remember(binding?.recyclerView)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        returnFocus.save(outState) // the process may die in the background
    }

    override fun onDestroyView() {
        autofillHelper.reset()
        binding = null
        super.onDestroyView()
    }
}
