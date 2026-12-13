import FitrahAPI
import Foundation

extension Int {
    /// A stored or legacy-wire 0 means "length unknown" (`FavoriteVideo.durationSeconds` is non-optional);
    /// nil is the honest value, so no "0:00" chip or spoken duration is drawn for it.
    nonisolated var knownDuration: Int? { self > 0 ? self : nil }
}

nonisolated enum ContentType: String, Sendable {
    case video = "VIDEO"
    case channel = "CHANNEL"
    case playlist = "PLAYLIST"
}

nonisolated struct ContentItem: Identifiable, Hashable, Sendable {
    let id: String
    let type: ContentType
    /// `var` for the queue's one retitle of a whole list (stage 6 I-M9, `PlaylistQueueSource.retitle`).
    var title: String
    let category: String?
    let description: String?
    let thumbnailURL: URL?
    let durationSeconds: Int?
    let uploadedDaysAgo: Int?
    let viewCount: Int64?
    /// `var` for the player's Up next rows, which name no channel (`withoutChannel`).
    var channelTitle: String?
    let subscribers: Int64?
    let videoCount: Int?
    let itemCount: Int?
    /// A browse row's age to the minute (YouTube's "2 hours ago"); the backend only has days.
    var uploadedMinutesAgo: Int? = nil
    /// YouTube's own text for a stat that did not parse into a number ("1.2K watching",
    /// "Scheduled for …", "12 episodes"; `ageText` always): localized by `Format.englishStat` when it
    /// is a known pattern, else shown as it was, never turned into an invented number.
    var viewsText: String? = nil
    var ageText: String? = nil
    var itemCountText: String? = nil
    /// Spec §4.1: set on a live-category item that stands for this channel's current live.
    var liveChannelId: String? = nil
    /// An exact live link of a live category (`liveLink: true`): the player asks `/live/links/{id}` while it plays.
    var liveLink: Bool = false
    /// The Me feed's Shorts (owner 2026-12-13): each one's own subscribed channel and its avatar, carried by the Shorts
    /// swipe to the Short it lands on (`PlayerViewModel.swapArgs`). Nil on every other list.
    var channelId: String? = nil
    var channelAvatarURL: URL? = nil
}

/// Spec §4.1: `GET /api/v1/live/channels/{id}`, a live-category channel's current lives (1.0.4 live-channel mode).
nonisolated struct LiveChannelLives: Hashable, Sendable {
    nonisolated struct Live: Hashable, Sendable {
        let id: String
        let title: String
    }
    let lives: [Live]
    /// Cubic r9: the phone's /live page's one live (curated), not the channel's list. It never proves the current id
    /// ended: another running live of a multi-live channel can be the one the page shows (`LiveChannelRecovery`).
    var partial = false
}

nonisolated struct CursorPage<Item: Sendable & Hashable>: Sendable, Hashable {
    let items: [Item]
    let nextCursor: String?
    var hasMore: Bool { nextCursor != nil }
}

nonisolated struct HomeSection: Identifiable, Hashable, Sendable {
    let id: String // categoryId
    let name: String
    let localizedNames: [String: String]?
    let icon: String?
    let items: [ContentItem]
}

/// `displayName(for:)` lives in `Formatting.swift` (Task 3).
nonisolated struct Category: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let slug: String
    let parentId: String?
    let displayOrder: Int?
    let localizedNames: [String: String]?
    let icon: String?

    init(id: String, name: String, slug: String, parentId: String?,
         displayOrder: Int? = nil, localizedNames: [String: String]? = nil, icon: String? = nil) {
        self.id = id
        self.name = name
        self.slug = slug
        self.parentId = parentId
        self.displayOrder = displayOrder
        self.localizedNames = localizedNames
        self.icon = icon
    }
}

// These are the generated wire enums themselves (not a hand-rolled domain enum kept in sync by a
// `.init(rawValue:)` bridge): LiveCatalogClient used to bridge FilterState's own
// LengthFilter/DateFilter/SortFilter into these exact same cases before sending the request, which
// is dead work when the domain type just *is* the wire type. Persisted raw values (FilterStore) are
// unaffected -- they're the same strings ("SHORT", "LAST_7_DAYS", "DEFAULT", ...).
typealias LengthFilter = Operations.GetPublicContent.Input.Query.LengthPayload
typealias DateFilter = Operations.GetPublicContent.Input.Query.DatePayload
typealias SortFilter = Operations.GetPublicContent.Input.Query.SortPayload

nonisolated struct FilterState: Hashable, Sendable {
    var categoryId: String?
    var categoryName: String?
    var length: LengthFilter?
    var date: DateFilter?
    var sort: SortFilter?

    init(categoryId: String? = nil, categoryName: String? = nil, length: LengthFilter? = nil,
         date: DateFilter? = nil, sort: SortFilter? = nil) {
        self.categoryId = categoryId
        self.categoryName = categoryName
        self.length = length
        self.date = date
        self.sort = sort
    }
}

nonisolated enum ListType: String, Sendable {
    case videos = "VIDEOS"
    case channels = "CHANNELS"
    case playlists = "PLAYLISTS"
}
