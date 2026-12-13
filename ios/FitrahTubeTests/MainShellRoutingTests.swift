import Foundation
import SwiftUI
import Testing
@testable import FitrahTube

/// `MainShellView.destination(for:)` is an exhaustive switch since Plan C Task 5, so a missing arm is
/// a compile error; these tests pin that each Plan C route resolves to its real screen. They walk the
/// `_ConditionalContent` chain the `@ViewBuilder` switch produces down to the leaf view that was
/// actually chosen for the route.
@Suite(.perTest)
struct MainShellRoutingTests {
    /// Task 25 moved the walk itself to `Support/TestDoubles.swift` — `MySubmissionsScreen`'s four
    /// state arms need the same descent, and a second copy is the wave-2 W9 lesson again.
    private func leaf(for route: Route) -> String {
        leafTypeName(of: MainShellView().destination(for: route))
    }

    @Test func thePlaylistRouteRendersTheRealScreen() {
        #expect(leaf(for: .playlist(id: "PL1", title: "T", category: nil, count: 3)) == "PlaylistDetailScreen")
    }

    /// A list tap carries the playlist's thumbnail: the hero reads it, and with a title present the
    /// screen never fetches a header that could supply it instead.
    @Test func aPlaylistItemsRouteCarriesItsThumbnail() {
        let thumbnail = URL(string: "https://i.ytimg.com/vi/abc/hqdefault.jpg")!
        let item = ContentItem(id: "PL1", type: .playlist, title: "T", category: nil, description: nil,
                               thumbnailURL: thumbnail, durationSeconds: nil, uploadedDaysAgo: nil, viewCount: nil,
                               channelTitle: nil, subscribers: nil, videoCount: nil, itemCount: 3)
        #expect(Route(item: item) == .playlist(id: "PL1", title: "T", category: nil, count: 3, thumbnailURL: thumbnail))
    }

    @Test func theChannelRouteRendersTheRealScreen() {
        #expect(leaf(for: .channel(id: "UC1", name: nil, avatarURL: nil)) == "ChannelDetailScreen")
    }

    /// Phase 3 Task 6: the ONE new `Route` case this plan adds.
    @Test func theOfflineRouteRendersTheSavedScreen() {
        #expect(leaf(for: .offline) == "SavedScreen")
    }

    // The `.emailVerification` / `.profileBootstrap` / `.ageIneligible` rows went with their
    // `Route` cases (R7-P3 bloat): nothing pushed any of the three, and all three screens are
    // reached from `RootView` instead — the first two as `SplashDestination`s
    // (`RootViewDestinationTests.everySplashDestinationRendersItsScreen`), the third as the full
    // screen cover R7-P1 #3 presents on `AccountSession.isAgeIneligible`.

    /// 1.0.4 I10 (review m3): every `.player` push reaches the player through this one arm, and a
    /// video saved in full opens its file. Reverting the arm to `PlayerScreen(args: args)` fails it.
    /// Round 5 (N6): on its own fake container (its own in-memory store, a temp base), never the
    /// shared one.
    @Test func thePlayerRouteOpensAFullySavedVideoLocally() throws {
        let container = AppContainer.fake(offlineAllowedVideoId: "route-test")   // base: the temp directory
        let item = OfflineItem(videoId: "route-\(UUID().uuidString.prefix(8))", title: "T", channelName: "C",
                               thumbnailUrl: nil, qualityLabel: "360p", audioOnly: false,   // a video save: I-C10.2
                               status: OfflineStatus.completed.rawValue, completedAt: Date())
        item.localPath = "\(item.id).mp4"
        let file = OfflineStorage.fileURL(relativePath: "\(item.id).mp4", base: container.offlineBase)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try container.offlineStore.insert(item)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? container.offlineStore.delete(item)
        }

        let leaf = leafValue(of: MainShellView().destination(for: .player(PlayerArgs(videoId: item.videoId)),
                                                             container: container))
        let args = Mirror(reflecting: leaf).children.first { $0.label == "args" }?.value as? PlayerArgs
        #expect(args?.offlineItemId == item.id, "the player route opened a saved video streaming")
    }

    /// Owner 2026-12-13: a Short opened from any list arrives as a lone `.shorts` route (`Router.openVideo`); saved in
    /// full, it plays its file there as it did in the player (offline too). A channel Shorts tab's keeps streaming: its
    /// swipe queue is the channel's, which the offline path has none of.
    @Test func aLoneShortsRouteOpensASavedShortLocally() throws {
        let container = AppContainer.fake(offlineAllowedVideoId: "route-test")
        let item = OfflineItem(videoId: "short-\(UUID().uuidString.prefix(8))", title: "T", channelName: "C",
                               thumbnailUrl: nil, qualityLabel: "360p", audioOnly: false,
                               status: OfflineStatus.completed.rawValue, completedAt: Date())
        item.localPath = "\(item.id).mp4"
        let file = OfflineStorage.fileURL(relativePath: "\(item.id).mp4", base: container.offlineBase)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try container.offlineStore.insert(item)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? container.offlineStore.delete(item)
        }
        func opened(_ args: PlayerArgs) -> PlayerArgs? {
            let leaf = leafValue(of: MainShellView().destination(for: .shorts(args), container: container))
            return Mirror(reflecting: leaf).children.first { $0.label == "args" }?.value as? PlayerArgs
        }
        #expect(opened(PlayerArgs(videoId: item.videoId))?.offlineItemId == item.id, "a lone saved Short streamed")
        var tab = PlayerArgs(videoId: item.videoId, channelId: "UCc")
        tab.queueChannelId = "UCc"
        #expect(opened(tab)?.offlineItemId == nil, "the Shorts tab's swipe queue was dropped for the saved copy")
    }

    /// Phase 4 Task 17: the ONE new `Route` case this task adds — it lands WITH its screen, and
    /// with the Me kebab row that pushes it (`MeKebabItem.landed`).
    @Test func theProfileRouteRendersTheRealScreen() {
        #expect(leaf(for: .profile) == "ProfileScreen")
    }

    /// Phase 4 Task 25: the ONE new `Route` case this task adds — it lands WITH its screen, and
    /// with the moderator-only Me kebab row that pushes it (`MeKebabItem.landed`, ruling C4).
    @Test func theMySubmissionsRouteRendersTheRealScreen() {
        #expect(leaf(for: .mySubmissions) == "MySubmissionsScreen")
    }

    /// Phase 4 Task 27: the ONE new `Route` case this task adds — it lands WITH its screen, and
    /// with the second half of ruling C4's moderator-only kebab pair (`MeKebabItem.landed`).
    @Test func theSuggestContentRouteRendersTheRealScreen() {
        #expect(leaf(for: .suggestContent) == "SuggestContentScreen")
    }

    /// Phase 4 Task 29: the ONE new `Route` case this task adds — it lands WITH its screen and with
    /// the LAST Me kebab row (`MeKebabItem.landed` is now every case). Unlike the C4 pair the gate
    /// on this row is capability, not role: `MeViewModel.enabledKebabItems` drops it in a build
    /// without Google sign-in.
    @Test func theImportFromYouTubeRouteRendersTheRealScreen() {
        #expect(leaf(for: .importFromYouTube) == "ImportFromYouTubeScreen")
    }

    /// T0-1: `railStacks` is the only publisher of `\.tabIsSelected` — the compact `TabView` sets
    /// nothing, and neither does a sheet, a preview or a test host. So the DEFAULT is what every
    /// one of those readers gets, and it has to mean "you are on screen": `false` there would have
    /// `PlayerScreen`'s `.onChange` arm reconcile `.disappear` on a player nobody hid, releasing
    /// its cast stamp and refusing to resume the phone on hand-back.
    @Test func anUnpublishedTabVisibilitySignalReadsAsOnScreen() {
        #expect(EnvironmentValues().tabIsSelected)
    }

    @Test func theWalkerReachesADistinctLeafPerRoute() {
        // Guards the helper: Plan C Task 5 gave the last route its screen, so no placeholder route is
        // left to pin; two different routes resolving to two different leaves proves the walker
        // still descends to the chosen branch rather than stopping at the outer conditional.
        #expect(leaf(for: .settings) == "SettingsView")
        #expect(leaf(for: .about) == "AboutView")
    }
}
