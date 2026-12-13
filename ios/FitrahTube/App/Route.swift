import Foundation

/// Shell tabs, in menu order (Android `bottom_nav_menu.xml:3-22`, `shell-home.md:A2`):
/// Home → Channels → Me → Playlists → Videos.
nonisolated enum Tab: Int, CaseIterable, Sendable {
    case home, channels, me, playlists, videos
}

extension Tab {
    /// Shared by `MainShellView`'s `TabView` items and `NavigationRailView`'s rail items so the
    /// bottom bar and the leading rail (task-7b) can never disagree on a tab's title/icon.
    var title: String {
        switch self {
        case .home: String(localized: "nav_home")
        case .channels: String(localized: "nav_channels")
        case .me: String(localized: "nav_me")
        case .playlists: String(localized: "nav_playlists")
        case .videos: String(localized: "nav_videos")
        }
    }

    /// SF Symbols per `strings-assets.md:732-770`.
    var symbolName: String {
        switch self {
        case .home: "house.fill"
        case .channels: "tv"
        case .me: "person.crop.circle"
        case .playlists: "list.bullet.rectangle"
        case .videos: "film.stack"
        }
    }
}

/// One destination pushed onto a tab's `NavigationStack` (spec §6); `MainShellView.destination(for:)`
/// maps each case to its screen exhaustively (the Phase 1 placeholder is gone since Plan C Task 5).
nonisolated enum Route: Hashable, Sendable {
    case player(PlayerArgs)
    case shorts(PlayerArgs)
    case channel(id: String, name: String?, avatarURL: URL?)
    /// `thumbnailURL`: a list tap's own thumbnail, the hero's image (a titled route never fetches a header).
    case playlist(id: String, title: String?, category: String?, count: Int?, thumbnailURL: URL? = nil)
    case search
    case categories
    case subcategories(parentId: String, parentName: String)
    case featured(categoryId: String?, categoryName: String?)
    case favorites
    case settings
    case about
    /// Phase 3 Task 6: the Saved (offline library) screen — the ONE Route case Phase 3 adds.
    case offline
    // R7-P3: `.emailVerification`, `.profileBootstrap` and `.ageIneligible` were removed — nothing
    // ever pushed them; all three screens are reached as root destinations or a full screen cover.
    /// Phase 4 Task 17: the Profile screen, pushed from the signed-in Me tab's kebab (RULING 28: a
    /// kebab row lands WITH its destination, which this exhaustive enum plus `MainShellView`'s
    /// `default:`-less switch enforce at compile time).
    case profile
    /// Phase 4 Task 25: My Submissions, pushed from the signed-in Me tab's kebab. Ruling C4 gates
    /// the ROW to moderators and admins (`MeKebabItem.items(isModerator:)`); nothing else in the
    /// app pushes this case, and there is no deep link to it.
    case mySubmissions
    /// Phase 4 Task 27: Suggest Content, pushed from the signed-in Me tab's kebab. Ruling C4 gates
    /// the ROW to moderators and admins alongside `.mySubmissions` (`MeKebabItem.items(isModerator:)`
    /// moves both together); nothing else in the app pushes this case, and there is no deep link.
    case suggestContent
    /// Phase 4 Task 29: Import from YouTube, pushed from the signed-in Me tab's kebab. Unlike the
    /// C4 pair above this row is NOT role-gated — every signed-in user may import — but it is
    /// gated on this build having Google sign-in (`YouTubeAuthorizer.isAvailable`), whose picker
    /// any account authorizes through (RULING 28: absent, never disabled). Nothing else pushes this
    /// case and there is no deep link to it.
    case importFromYouTube
}

extension Route {
    /// The catalog-item → destination mapping. One copy (gate wave-2 W9): the same three-case
    /// switch was pasted into `HomeView`, `FeaturedView` (twice), `ContentListView` and
    /// `SearchView`, and RULINGS #17 records a bug born of exactly that duplication -- the
    /// `PlayerArgs(item:)` extraction below fixed only the player leg of it.
    init(item: ContentItem) {
        switch item.type {
        case .video:
            self = .player(PlayerArgs(item: item))
        case .channel:
            self = .channel(id: item.id, name: item.title, avatarURL: item.thumbnailURL)
        case .playlist:
            self = .playlist(id: item.id, title: item.title, category: item.category, count: item.itemCount,
                             thumbnailURL: item.thumbnailURL)
        }
    }
}

/// Android's `PlayerFragment` arguments (`PlayerFragment.kt:400-438`) -- the metadata fast path
/// means playback can start from what the caller already has on hand, no backend fetch first.
nonisolated struct PlayerArgs: Hashable, Sendable {
    let videoId: String
    var playlistId: String? = nil
    var title: String? = nil
    var channelName: String? = nil
    var thumbnailURL: URL? = nil
    var description: String? = nil
    var durationSeconds: Int? = nil
    var viewCount: Int64? = nil
    var channelId: String? = nil
    /// Shorts only (B4): the channel avatar the Shorts bottom overlay shows next to the @handle
    /// (`ShortsPageViewHolder.kt:44-60`). The main player has no avatar affordance, so this is nil on
    /// every `.player` route -- and nil is also the honest value for a Short opened from a deep link,
    /// where the sender supplies nothing but an id.
    var channelAvatarURL: URL? = nil
    /// Index hint from the caller's list (`PlayerFragment.kt:402-417`). NOT authoritative --
    /// `targetVideoId` wins; this is the fallback when the deep scan is exhausted.
    var startIndex: Int = 0
    /// Randomize the queue, pinning the launched video first; paging is disabled while shuffled
    /// ("can't prefetch shuffle since we don't know the order", `PlaylistDetailFragment.kt:300-303`).
    var shuffled: Bool = false
    /// The authoritative start video when the caller knows it (`PlaylistDetailFragment.kt:747`).
    var targetVideoId: String? = nil
    /// Opened from a channel's Live tab (`ChannelLiveTabFragment.kt:62-69`): the report carries
    /// `contentSubType = LIVESTREAM`. Nothing else reads it.
    var isLive: Bool = false
    /// Spec §9.1: set, the player is in live-channel mode for this channel (from a live-category list item).
    var liveChannelId: String? = nil
    /// Stage 7 I-P1 (Android e632edbb `UpNextItem.liveTitle`): the backend's own title for a live-channel item, the one
    /// D12's title match compares with the backend's list. Set where a live item is made (a list item, a switch); never
    /// the displayed `title`, which takes the stream's original title like every other video.
    var liveTitle: String? = nil
    /// An exact live link (`ContentItem.liveLink`): the player's removal heartbeat asks the link endpoint for it.
    var liveLink: Bool = false
    /// Phase 3 Task 7: set, the player plays this `OfflineItem`'s saved file through
    /// `OfflineResolver` (no network, reduced chrome — `PlayerViewModel.isOfflinePlayback`).
    /// Additive with a nil default so every existing construction — deep links included
    /// (CF-C-9's all-optionals-nil equality) — is untouched.
    var offlineItemId: String? = nil
    /// Owner issue 2 (1.0.4): the playlist screen's already-loaded rows and its next-page token. Set, the player
    /// seeds its queue from them before the resolve, with no network call; nil (a deep link, Play All during a
    /// reload) keeps the one-shot fetch. Consumed at open like `targetVideoId`: `swapArgs` builds fresh args.
    var queueItems: [ContentItem]? = nil
    var queueContinuation: String? = nil
    /// Owner 2026-11-14: opened from a channel's Videos or Shorts tab, the queue is that channel's list (Up Next, a
    /// Short's swipe), paged by `ChannelQueueSource`. Its own key, never `playlistId`: the report's parent stays the
    /// channel (`reportContext`). Rides along in `swapArgs`, as `playlistId` does.
    var queueChannelId: String? = nil
    /// The resolved uploader's channel, set by the player once the registry approved it: the channel line's link.
    /// Display only -- never `channelId`, which the availability gate probes instead of the video.
    var approvedChannelId: String? = nil

    /// Owner ruling 2026-12-12: the player names a video's channel only when the registry approved it (and then the
    /// name opens it). An unapproved or not-yet-checked channel is mentioned nowhere -- name line, lock screen, Cast.
    /// `channelName` itself stays for favourites (`PutFavoriteRequest` @NotBlank).
    var shownChannelName: String? { approvedChannelId == nil ? nil : channelName }

    /// A Short opened from anywhere but the Shorts surfaces (`Router.openVideo`): that Short alone, no queue (neither
    /// `queueChannelId` nor `queueItems`), as a deep link opens one. Its channel rides along only from that channel's
    /// own list, the context the Shorts tab names it in; any other (a playlist row's uploader) is not known to be
    /// approved (owner ruling 2026-12-12), so the overlay names none. `channelName` stays for a favourite.
    var loneShort: PlayerArgs {
        var short = PlayerArgs(videoId: videoId, title: title, channelName: channelName, thumbnailURL: thumbnailURL,
                               description: description, durationSeconds: durationSeconds, viewCount: viewCount)
        if queueChannelId != nil, queueChannelId == channelId {
            short.channelId = channelId
            short.channelAvatarURL = channelAvatarURL
        }
        short.offlineItemId = offlineItemId
        return short
    }
}

extension PlayerArgs {
    /// The catalog-item mapping every screen that can open the player needs. One copy (gate s1-2):
    /// it was pasted identically into `HomeViewModel`, `ContentListView`, `FeaturedView` and
    /// `SearchView`, which made RULINGS #17 -- `channelName` is the video's real `channelTitle`
    /// -- something that had to stay independently correct in four places. Never the category
    /// (ruling 39): a catalog row without a channel title leaves it nil, and the resolve's uploader fills it.
    init(item: ContentItem) {
        self.init(videoId: item.id, title: item.title, channelName: item.channelTitle,
                  thumbnailURL: item.thumbnailURL, description: item.description,
                  durationSeconds: item.durationSeconds, viewCount: item.viewCount, channelId: item.liveChannelId)
        liveChannelId = item.liveChannelId          // §9.3(b): the availability gate checks the channel (F15)
        if item.liveChannelId != nil { liveTitle = item.title }   // I-P1: D12's backend title, before any retitle
        liveLink = item.liveLink
    }
}
