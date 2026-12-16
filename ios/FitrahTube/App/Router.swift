import AVFoundation
import Foundation
import Observation
import SwiftUI

/// What a tap on the already-selected tab should do (`shell-home.md:A3`): pop that tab's stack to
/// root if it's pushed somewhere, or signal the root screen to scroll to top if already there.
nonisolated enum ReselectAction: Equatable {
    case popToRoot
    case scrollToTop
}

/// The regular player, held by the router (not pushed on a tab's stack) so the shell can draw it over the
/// tabs and shrink it to the mini window instead of tearing it down.
nonisolated struct NowPlaying: Equatable {
    var args: PlayerArgs
    var minimized: Bool
}

/// One `Router` per app, owning a per-tab `NavigationStack` path each (`shell-home.md:A3` -- a
/// deliberate improvement over Android's single shared back stack) plus the deep-link hold
/// (RULING 4: a pending deep link is held until the shell has actually appeared, then applied
/// exactly once).
@MainActor @Observable final class Router {
    /// The DEBUG environment default below (gate A-I2). `@Entry` generates a *computed* default
    /// (`static var defaultValue: Router { Router() }`), so every un-injected read of `\.router`
    /// used to mint a **different** instance: a preview's `selectionBinding` getter read one
    /// Router, `select(_:)` mutated another, `pathBinding` a third, and tab switching / deep links
    /// / the banner all looked dead with nothing to explain it. One stored instance, mirroring
    /// `AppContainer.sharedFake`.
    static let shared = Router()

    var selectedTab: Tab = .home
    var paths: [Tab: [Route]] = Dictionary(uniqueKeysWithValues: Tab.allCases.map { ($0, []) })
    var pendingRoute: Route?
    /// The one open regular player, expanded or minimized. A tap on the video it plays now only expands it
    /// (`isPlaying`), any other open replaces it, a Short or sign-out clears it, and any other navigation minimizes it.
    private(set) var nowPlaying: NowPlaying?
    /// Where the mini window rests: bottom trailing at first, then wherever the user last dragged it (`MiniDrag`).
    var miniCorner = MiniCorner()
    /// The video the player is on now: the one it opened with, until its screen reports another (Up next, an advance,
    /// the saved copy it chose) or none, once its queue ended (`PlayerViewModel.playingArgs`). Android
    /// `NowPlaying.playingVideoId`.
    @ObservationIgnored var playingArgs: PlayerArgs?
    /// Counts the opens that replace the player: the player layer's identity, so an open equal to the one before (Play
    /// all again) still builds a new player. Android `NowPlaying.State.openId`.
    private(set) var playerOpens = 0
    /// Android's Toast for the category-filter-applied message: a system-level overlay that must
    /// survive the "pop to origin" navigation that happens in the same gesture (`CategoriesView`/
    /// `SubcategoriesView` set this, then immediately `popToRoot`) -- so it lives on the shell,
    /// shown by `MainShellView.transientBanner`, not on the screen that's about to disappear.
    var pendingBanner: BannerMessage?
    /// Set by the player screen on entering/exiting fullscreen (B5); hides the iPad rail while true
    /// (and the stack screens hide the compact tab bar; the shell's player layer covers the rest, `PlayerLayer`).
    var isFullscreen = false
    /// Bumped by `reselect(_:)` when it returns `.scrollToTop` -- carries which tab so only that
    /// tab's own root view reacts (`.onChange(of:)` needs a value that actually changes, which a
    /// bare `Tab` wouldn't on a second consecutive reselect of a tab already at rest).
    // Consumed by every scrollable tab root: `HomeView`, `ContentListView`
    // (channels/playlists/videos) and `MeSignedInView`.
    var scrollToTopSignal: ScrollToTopSignal?
    /// Task 27 fix round / M7: bumped when a submission is created from a screen that is NOT My
    /// Submissions. `MySubmissionsScreen` re-reads on a change, so the row is there when the user
    /// gets back to it -- the same re-read the **+** ON that screen already does for its own sheet,
    /// reaching the sibling route that has its own ViewModel and cannot be called into directly.
    /// Cross-screen state on the router, `pendingBanner`'s precedent.
    ///
    /// A TOKEN, not a `Bool`: `.onChange` needs a value that actually changes, so two consecutive
    /// submits are two refreshes rather than one silently dropped (`scrollToTopSignal`'s reason).
    private(set) var submissionsToken = 0
    /// Bumped on a return to the foreground after an idle spell (`FitrahTubeApp.isCatalogReloadDue`): Home and the
    /// three list tabs refresh in place, so newly approved content shows. A token for `submissionsToken`'s reason.
    private(set) var catalogToken = 0

    private var shellIsReady = false
    /// The players a video open pauses (`push`), and that play one at a time (`playsAlone`). A parameter only so a test
    /// can pass its own table instead of pausing the suite's parallel players, `RootView.didRoute`'s reason.
    private let players: NSHashTable<AVPlayer>
    /// G1 (Cubic P1): one video plays at a time, however it starts. The mini player outlives the screens under it, so
    /// a start that is no open (a Short's swipe or its play tap, the mini's Play, AVKit's own button, PiP, the lock
    /// screen, a resume) must also pause the rest. Every start passes the player's rate, so this watches the rate and
    /// leaves the call sites alone. Only a start acts: a preloaded or HD-staging player never plays, and a cast
    /// receiver is no player here (the phone's own stays paused under it, `pausedForCast`).
    @ObservationIgnored nonisolated(unsafe) private var playsAlone: NSObjectProtocol?

    /// The player screens an open, ✕ and a start hold or close (`PlayerViewModel.all`), a parameter for `players`' reason.
    private let models: NSHashTable<PlayerViewModel>

    init(players: NSHashTable<AVPlayer> = PlayerHostView.builtPlayers,
         models: NSHashTable<PlayerViewModel> = PlayerViewModel.all) {
        self.players = players
        self.models = models
        // The unit-test host never watches the app's own table (H2): its tests build players side by side, and one
        // starting would pause the others'. A test that needs the watcher passes its own (`Router(players:)`).
        if players === PlayerHostView.builtPlayers, LaunchArguments.isUnitTestHost { return }
        // `.main` from the main thread runs the block before `play()` returns, so no second player is ever heard.
        playsAlone = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: nil,
                                                            queue: .main) { [weak self] note in
            let started = note.object as? AVPlayer
            MainActor.assumeIsolated { self?.pauseOthers(started) }
        }
    }

    deinit { playsAlone.map(NotificationCenter.default.removeObserver) }

    private func pauseOthers(_ started: AVPlayer?) {
        guard let started, started.rate != 0, players.contains(started) else { return }
        players.allObjects.filter { $0 !== started }.forEach { $0.pause() }
        // And holds their screens, as an open does (H1): a start already in flight on one (its stream landing, an advance,
        // recovery, the cast hand-back) must not take over from the one just started. The user's Play releases it.
        models.allObjects.filter { $0.currentPlayer !== started }.forEach { $0.heldByOpen = true }
    }

    nonisolated struct ScrollToTopSignal: Equatable {
        let tab: Tab
        let token: Int
    }

    /// Owner 2026-12-13: every Short opens in the Shorts screen, wherever it is tapped. Set by `FitrahTubeApp.init`;
    /// nil (tests, previews) pushes every route as given.
    var shorts: ShortsDetector?
    /// A video open waiting on `shorts`' answer (at most ~2 s). A second tap meanwhile is dropped: one open per tap.
    private(set) var pendingOpen: Task<Void, Never>?

    /// `playback`: Play all / shuffle, which play a list in the regular player whatever its first video is.
    func push(_ route: Route, playback: Bool = false) {
        switch route {
        case .player(let args) where !playback:
            let tab = selectedTab
            // Shorts first (G3, owner 2026-12-13): a Short the regular player plays still opens in the Shorts screen.
            openVideo(args) { [weak self] in self?.isPlaying(args) == true ? self?.expandPlayer() : self?.show(route, on: tab) }
        case .shorts(let args):
            // The channel Shorts tab's and Me's Shorts rows are Shorts by their source; a bare deep link may not be.
            if args.queueChannelId != nil || args.queueItems != nil {
                shorts?.rememberShorts([args.videoId] + (args.queueItems ?? []).map(\.id))
            }
            show(route)
        default:
            show(route)
        }
    }

    /// The ONE place that decides where a tapped video opens: a Short in the Shorts screen, alone; anything else (and a
    /// video YouTube did not answer for) through `otherwise` -- the player push, or an Up next tap's queue jump.
    func openVideo(_ args: PlayerArgs, otherwise: @escaping @MainActor () -> Void) {
        guard pendingOpen == nil else { return }
        guard let shorts, !args.shuffled, !args.isLive, args.liveChannelId == nil else { return otherwise() }
        if let known = shorts.cached(args.videoId) { return known ? show(.shorts(args.loneShort)) : otherwise() }
        let tab = selectedTab
        let depth = paths[tab]?.count ?? 0
        pendingOpen = Task { [weak self] in
            let isShort = await shorts.isShort(args.videoId)
            guard let self else { return }
            pendingOpen = nil
            // The user left (Back, another tab) while YouTube answered: the tap's screen is gone, so nothing opens.
            guard selectedTab == tab, (paths[tab]?.count ?? 0) == depth else { return }
            if isShort == true { show(.shorts(args.loneShort), on: tab) } else { otherwise() }
        }
    }

    private func show(_ route: Route, on tab: Tab? = nil) {
        // A player or Shorts push is always a tap or a deep link: the user's Play (round 3 m2). Here,
        // not where the screen mounts (round 5, N2): an iPad resize across 600 pt re-runs the mount.
        // One video plays at a time (2026-11-03 double audio): every open of a new one -- tap, deep
        // link, the saved copy's Open -- pauses what plays now. The screen it covers stops nothing
        // itself: its host's dismantle pauses, but a live PiP window defers that (`PiPDismantlePolicy`).
        // And holds them (review P1): an automatic start already in flight must not restart one under
        // the new video. The opened screen's model is built after this, so it is never held.
        func pauseForOpen() {
            BackgroundPlaybackController.userAskedToPlay()
            players.allObjects.forEach { $0.pause() }
            // And ends the replaced player's live PiP window, as ✕ does (`closePlayer`).
            models.allObjects.forEach { $0.heldByOpen = true; $0.closed = true }
        }
        switch route {
        case .player(let args):
            pauseForOpen()
            nowPlaying = NowPlaying(args: args, minimized: false)
            playingArgs = args
            playerOpens += 1
        case .shorts:
            pauseForOpen()
            nowPlaying = nil
            paths[tab ?? selectedTab, default: []].append(route)
        default:
            minimizePlayer()
            paths[tab ?? selectedTab, default: []].append(route)
        }
    }

    /// Whether a tap on `args` finds the video the player is on now, in the same queue and live context: then it only
    /// expands. Play all and Shuffle never ask (`push`'s `playback`). A Saved row is the same only as the saved copy
    /// playing; any other tap also matches that copy, which its own open would prefer (`preferringSavedCopy`).
    private func isPlaying(_ args: PlayerArgs) -> Bool {
        guard nowPlaying != nil, let now = playingArgs else { return false }
        return args.videoId == now.videoId && (args.offlineItemId == nil || args.offlineItemId == now.offlineItemId)
            && args.playlistId == now.playlistId && args.queueChannelId == now.queueChannelId && args.shuffled == now.shuffled
            && args.liveChannelId == now.liveChannelId && args.liveLink == now.liveLink && args.isLive == now.isLive
    }

    func minimizePlayer() { if nowPlaying?.minimized == false { nowPlaying?.minimized = true } }
    func expandPlayer() { if nowPlaying?.minimized == true { nowPlaying?.minimized = false } }
    /// Also ends a live PiP window (`PlayerViewModel.closed`). Every model, like `pauseForOpen`'s hold: the slot holds the
    /// one player screen, and a Shorts screen never has a PiP window (no controls, no auto-PiP).
    func closePlayer() {
        models.allObjects.forEach { $0.closed = true }
        nowPlaying = nil
    }

    /// See `submissionsToken`.
    func submissionsChanged() { submissionsToken += 1 }

    /// See `catalogToken`.
    func catalogChanged() { catalogToken += 1 }

    /// Shared tap handler for the bottom `TabView` and the leading `NavigationRailView` (task-7b)
    /// -- switching tabs assigns directly; tapping the already-selected tab reselects (pop to
    /// root, or scroll to top if already there) instead of a no-op. One function so the two bars
    /// can never disagree on reselect semantics.
    func select(_ tab: Tab) {
        minimizePlayer()
        if tab == selectedTab {
            _ = reselect(tab)
        } else {
            selectedTab = tab
        }
    }

    func popToRoot(_ tab: Tab) {
        paths[tab] = []
    }

    func reselect(_ tab: Tab) -> ReselectAction {
        minimizePlayer()
        if paths[tab]?.isEmpty == false {
            popToRoot(tab)
            return .popToRoot
        }
        scrollToTopSignal = ScrollToTopSignal(tab: tab, token: (scrollToTopSignal?.token ?? 0) + 1)
        return .scrollToTop
    }

    /// Parses `url` via `DeepLinkParser`; an unrecognized URL is silently ignored -- there's
    /// nowhere to route it. Before the shell has appeared there are no tab paths to push onto yet,
    /// so the route is held in `pendingRoute` (RULING 4) instead of applied immediately.
    func open(_ url: URL) {
        guard let route = DeepLinkParser.route(for: url) else { return }
        if shellIsReady {
            push(route)
        } else {
            pendingRoute = route
        }
    }

    /// Called once the shell view has appeared. Applies any deep link that arrived before then,
    /// exactly once: `pendingRoute` is cleared as it's consumed, so a second call is a no-op.
    func shellDidAppear() {
        shellIsReady = true
        guard let route = pendingRoute else { return }
        pendingRoute = nil
        push(route)
    }
}

extension EnvironmentValues {
    /// Owned by `FitrahTubeApp` (not `MainShellView`) so a deep link that arrives before the
    /// shell exists -- e.g. tapped while Onboarding is still showing -- has somewhere to land.
    ///
    /// One shared instance, never a fresh Router per read (gate A-I2) and never a trap: the root's
    /// `.environment(\.router, …)` reads this default before it writes (see `\.container`).
    @Entry var router: Router = .shared
}
