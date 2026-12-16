import AVFoundation
import Foundation
import Observation
import Testing
@testable import FitrahTube

@Suite(.perTest)
struct RouterTests {
    @Test func reselectAtRootSignalsScrollToTop() {
        let router = Router()
        #expect(router.reselect(.home) == .scrollToTop)
    }

    @Test func reselectOnPushedScreenPopsToRoot() {
        let router = Router()
        router.push(.search)
        #expect(router.paths[.home] == [.search])

        #expect(router.reselect(.home) == .popToRoot)
        #expect(router.paths[.home] == [])
    }

    @Test func pushAppendsToSelectedTabsPathOnly() {
        let router = Router()
        router.selectedTab = .channels
        router.push(.categories)

        #expect(router.paths[.channels] == [.categories])
        #expect(router.paths[.home] == [])
    }

    @Test func popToRootClearsOnlyThatTabsPath() {
        let router = Router()
        router.push(.search)
        router.selectedTab = .videos
        router.push(.categories)

        router.popToRoot(.home)

        #expect(router.paths[.home] == [])
        #expect(router.paths[.videos] == [.categories])
    }

    @Test func openBeforeShellReadyHoldsPendingRoute() {
        let router = Router()
        router.open(URL(string: "albunyaantube://video/abc123")!)

        #expect(router.pendingRoute == .player(PlayerArgs(videoId: "abc123")))
        #expect(router.paths[.home] == [])
    }

    @Test func shellDidAppearAppliesPendingRouteOnce() {
        let router = Router(players: NSHashTable<AVPlayer>.weakObjects())   // never pause the suite's players
        router.open(URL(string: "albunyaantube://video/abc123")!)

        router.shellDidAppear()
        #expect(router.pendingRoute == nil)
        #expect(router.nowPlaying?.args == PlayerArgs(videoId: "abc123"))
        #expect(router.paths[.home] == [])

        // A second shellDidAppear() (e.g. the view reappearing) must not re-apply/duplicate it.
        router.shellDidAppear()
        #expect(router.nowPlaying?.args == PlayerArgs(videoId: "abc123"))
        #expect(router.paths[.home] == [])
    }

    @Test func openAfterShellIsReadyAppliesImmediately() {
        let router = Router()
        router.shellDidAppear()

        router.open(URL(string: "albunyaantube://channel/chan1")!)

        #expect(router.pendingRoute == nil)
        #expect(router.paths[.home] == [.channel(id: "chan1", name: nil, avatarURL: nil)])
    }

    @Test func invalidDeepLinkIsIgnored() {
        let router = Router()
        router.open(URL(string: "mailto:test@example.com")!)

        #expect(router.pendingRoute == nil)
        #expect(router.paths[.home] == [])
    }

    // task-7b: `select(_:)` is the shared tap handler both the bottom `TabView` and the leading
    // `NavigationRailView` call -- one function, so the two bars can never disagree on reselect
    // semantics.
    @Test func selectDifferentTabSwitchesSelection() {
        let router = Router()
        router.select(.channels)
        #expect(router.selectedTab == .channels)
    }

    @Test func selectSameTabAtRootSignalsScrollToTop() {
        let router = Router()
        router.select(.home)
        #expect(router.selectedTab == .home)
        #expect(router.scrollToTopSignal?.tab == .home)
    }

    @Test func selectSameTabOnPushedScreenPopsToRoot() {
        let router = Router()
        router.push(.search)
        #expect(router.paths[.home] == [.search])

        router.select(.home)
        #expect(router.paths[.home] == [])
        #expect(router.scrollToTopSignal == nil)
    }

    // MARK: - The now-playing slot

    private static func quietRouter() -> Router { Router(players: NSHashTable<AVPlayer>.weakObjects()) }
    private static let a = PlayerArgs(videoId: "a")
    private static let b = PlayerArgs(videoId: "b")

    @Test func openingAVideoFillsTheSlotNotThePath() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        #expect(router.nowPlaying == NowPlaying(args: Self.a, minimized: false))
        #expect(router.paths[.home] == [])
    }

    @Test func openingAnotherVideoReplacesTheMiniPlayer() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.minimizePlayer()
        router.push(.player(Self.b), playback: true)
        #expect(router.nowPlaying == NowPlaying(args: Self.b, minimized: false))
    }

    @Test func openingTheSameVideoOnlyExpands() {
        let playing = Self.playingPlayer()
        let players = NSHashTable<AVPlayer>.weakObjects()
        let router = Router(players: players)
        router.push(.player(Self.a))
        router.minimizePlayer()
        players.add(playing)
        router.push(.player(Self.a))
        #expect(router.nowPlaying == NowPlaying(args: Self.a, minimized: false))
        #expect(router.playerOpens == 1)
        #expect(playing.rate > 0, "reopening the same video restarted it")
        playing.pause()
    }

    /// F1: Play all and Shuffle always open anew (Android `NowPlaying.open`, "a playlist play ... always opens anew"):
    /// Shuffle after Play all of the same playlist, Play all of a playlist whose first video already plays alone, and
    /// Play all again with the very same args (a new open, so a new player screen: `playerOpens`).
    @Test func playAllAndShuffleAlwaysOpenAnew() {
        let router = Self.quietRouter()
        let inOrder = PlayerArgs(videoId: "a", playlistId: "P")
        var shuffled = inOrder
        shuffled.shuffled = true
        router.push(.player(Self.a))
        router.minimizePlayer()
        router.push(.player(inOrder), playback: true)
        #expect(router.nowPlaying == NowPlaying(args: inOrder, minimized: false), "Play all only expanded the lone video")
        router.minimizePlayer()
        router.push(.player(shuffled), playback: true)
        #expect(router.nowPlaying == NowPlaying(args: shuffled, minimized: false), "Shuffle only expanded Play all")
        router.push(.player(shuffled), playback: true)
        #expect(router.playerOpens == 4, "Play all with the same args did not open anew")
    }

    /// F2: after Up next or an auto-advance from a to b (the screen reports b), a tap on b only expands, and a tap on a
    /// opens a (Android `NowPlaying.playingVideoId`).
    @Test func aTapFollowsTheVideoPlayingNow() {
        let router = Self.quietRouter()
        router.push(.player(Self.a))
        router.playingArgs = Self.b
        router.minimizePlayer()
        router.push(.player(Self.b))
        #expect(router.nowPlaying == NowPlaying(args: Self.a, minimized: false))
        #expect(router.playerOpens == 1, "a tap on the video playing now restarted it")
        router.minimizePlayer()
        router.push(.player(Self.a))
        #expect(router.playerOpens == 2, "a tap on the video it played before only expanded the player")
    }

    /// F2: the same video in another queue or live context is another open; the saved copy the player chose
    /// (`preferringSavedCopy`) is the same video, so its Saved row only expands it.
    @Test func theSameVideoInAnotherContextOpensAnew() {
        let router = Self.quietRouter()
        var saved = Self.a
        saved.offlineItemId = "item-a"
        router.push(.player(Self.a))
        router.playingArgs = saved
        router.push(.player(saved))
        #expect(router.playerOpens == 1, "the Saved row of the saved copy playing now restarted it")
        var live = Self.a
        live.liveChannelId = "UClive"
        var inPlaylist = Self.a
        inPlaylist.playlistId = "P"
        var inChannel = Self.a
        inChannel.queueChannelId = "UCchannel"
        for (opens, other) in [live, inPlaylist, inChannel].enumerated() {
            router.playingArgs = Self.a
            router.push(.player(other))
            #expect(router.playerOpens == opens + 2, "\(other) only expanded the player")
        }
    }

    /// F8: replacing the video, or opening a Short, ends the old video's live PiP window as ✕ does (`closed`).
    @Test(arguments: [Route.player(PlayerArgs(videoId: "b")), .shorts(PlayerArgs(videoId: "b"))])
    func replacingThePlayerEndsItsPiP(route: Route) {
        let router = Self.quietRouter()
        router.push(.player(Self.a))
        let settings = UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "RouterTests.\(UUID().uuidString)")!)
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: settings, args: Self.a)
        router.push(route)
        #expect(model.closed, "the replaced player's PiP window was left playing")
    }

    @Test func theSavedCopyOfThePlayingVideoReplacesIt() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.minimizePlayer()
        var saved = Self.a
        saved.offlineItemId = "item-a"
        router.push(.player(saved), playback: true)
        #expect(router.nowPlaying == NowPlaying(args: saved, minimized: false))
    }

    @Test func pushingAScreenWhileExpandedMinimizes() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.push(.categories)
        #expect(router.nowPlaying?.minimized == true)
        #expect(router.paths[.home] == [.categories])
    }

    @Test func pushingAScreenWhileMinimizedLeavesItMinimized() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.minimizePlayer()
        router.push(.categories)
        #expect(router.nowPlaying == NowPlaying(args: Self.a, minimized: true))
    }

    @Test func selectingATabWhileExpandedMinimizes() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.select(.channels)
        #expect(router.nowPlaying?.minimized == true)
        #expect(router.selectedTab == .channels)
    }

    @Test func reselectingWhileExpandedMinimizesAndKeepsItsAction() {
        let router = Self.quietRouter()
        router.paths[.home] = [.categories]
        router.push(.player(Self.a), playback: true)
        #expect(router.reselect(.home) == .popToRoot)
        #expect(router.nowPlaying?.minimized == true)
    }

    @Test func openingAShortClosesThePlayer() {
        let router = Self.quietRouter()
        let s = PlayerArgs(videoId: "s")
        router.push(.player(Self.a), playback: true)
        router.push(.shorts(s))
        #expect(router.nowPlaying == nil)
        #expect(router.paths[.home] == [.shorts(s)])
    }

    @Test func expandAndMinimizeAreNoOpsWithoutAMatchingState() {
        let router = Self.quietRouter()
        router.minimizePlayer()
        router.expandPlayer()
        #expect(router.nowPlaying == nil)
        router.push(.player(Self.a), playback: true)
        router.expandPlayer()
        #expect(router.nowPlaying?.minimized == false)
        router.minimizePlayer()
        router.expandPlayer()
        #expect(router.nowPlaying?.minimized == false)
    }

    @Test func closeEmptiesTheSlot() {
        let router = Self.quietRouter()
        router.push(.player(Self.a), playback: true)
        router.closePlayer()
        #expect(router.nowPlaying == nil)
    }

    /// 2026-11-03 double audio: a video opened while another plays (a deep link, a tap in another
    /// tab, the toolbar's Open of the saved copy) adds a second player screen. Only the first screen's
    /// teardown stopped its player, and a live PiP window defers that (`PiPDismantlePolicy`). Every
    /// one of those opens is a `.player`/`.shorts` push, so the push pauses every player there is;
    /// the screen it opens builds the one that plays next.
    @Test(arguments: [Route.player(PlayerArgs(videoId: "b")), .shorts(PlayerArgs(videoId: "b"))])
    func openingAVideoPausesThePlayersAlreadyPlaying(route: Route) {
        let playing = Self.playingPlayer()
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(playing)
        let router = Router(players: players)
        #expect(playing.rate > 0)

        router.push(route)

        #expect(playing.rate == 0, "the first video plays on under the second")
    }

    /// The share link's own path: `.onOpenURL` -> `open(_:)` -> the same push.
    @Test func aVideoDeepLinkPausesThePlayerAlreadyPlaying() {
        let playing = Self.playingPlayer()
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(playing)
        let router = Router(players: players)
        router.shellDidAppear()
        #expect(playing.rate > 0)

        router.open(URL(string: "https://app.fitrahtube.com/watch/nhaGO__rxHQ")!)

        #expect(playing.rate == 0)
    }

    /// Browsing away from a playing lecture (its channel, search) is not a new video: it plays on.
    @Test func aNonVideoPushLeavesPlaybackAlone() {
        let playing = Self.playingPlayer()
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(playing)
        let router = Router(players: players)

        router.push(.search)

        #expect(playing.rate > 0)
        playing.pause()
    }

    /// G1 (Cubic P1): with the mini player alive, a play that is no open -- a Short's swipe or its play tap, the mini's
    /// Play, AVKit's or the lock screen's -- also leaves one video playing. Both directions: a Short over the mini, the
    /// mini over the Short.
    @Test func startingAnyPlayerPausesTheOthers() {
        let players = NSHashTable<AVPlayer>.weakObjects()
        let router = Router(players: players, models: NSHashTable<PlayerViewModel>.weakObjects())
        let mini = Self.playingPlayer(), short = AVPlayer(url: URL(string: "https://127.0.0.1:9/short.m3u8")!)
        players.add(mini)
        players.add(short)

        short.play()
        #expect(short.rate > 0)
        #expect(mini.rate == 0, "the Short plays over the mini")

        mini.play()
        #expect(mini.rate > 0)
        #expect(short.rate == 0, "the mini plays over the Short")
        mini.pause()
        withExtendedLifetime(router) {}
    }

    /// J2: the watcher holds only its own router's screens. A test's router passes its own table, so a start in one
    /// test never holds another test's player screen.
    @Test func theHoldStaysInTheRoutersOwnModels() {
        let players = NSHashTable<AVPlayer>.weakObjects(), models = NSHashTable<PlayerViewModel>.weakObjects()
        let router = Router(players: players, models: models)
        let mine = Self.model(), other = Self.model()
        models.add(mine)
        let started = AVPlayer(url: URL(string: "https://127.0.0.1:9/started.m3u8")!)
        players.add(started)

        started.play()

        #expect(mine.heldByOpen, "the router's own screen was not held")
        #expect(!other.heldByOpen, "a screen outside the router's table was held")
        started.pause()
        withExtendedLifetime(router) {}
    }

    private static func model() -> PlayerViewModel {
        PlayerViewModel(resolver: RecordingResolver(.hls),
                        settings: UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "RouterTests.\(UUID())")!),
                        args: PlayerArgs(videoId: "held"))
    }

    private static func playingPlayer() -> AVPlayer {
        let player = AVPlayer(url: URL(string: "https://127.0.0.1:9/first.m3u8")!)
        player.play()
        return player
    }

    /// Task 8 follow-up: `SplashView` now reacts to `router.pendingRoute` via `.onChange`, not by
    /// polling between animation steps. `.onChange(of:)` is powered by exactly this Observation
    /// primitive (`withObservationTracking`) -- this proves a `pendingRoute` mutation is observable
    /// the moment it happens, not just at the next poll checkpoint, which is what makes "a link
    /// arrives mid-animation -> completes immediately" true instead of "-> completes within ~550ms".
    @Test func pendingRouteMutationIsObservableTheMomentItHappens() {
        let router = Router()
        // `onChange` below is `@Sendable`; this test runs single-threaded and mutates it
        // synchronously (Observation invokes `onChange` inline with the mutating access, not on a
        // background queue), so `nonisolated(unsafe)` is the accurate annotation, not a lock.
        nonisolated(unsafe) var observedChange = false
        withObservationTracking {
            _ = router.pendingRoute
        } onChange: {
            observedChange = true
        }

        router.open(URL(string: "albunyaantube://video/abc123")!)

        #expect(observedChange)
    }

    /// Task 27 fix round / M7. A submit made from the Suggest screen has to reach My Submissions,
    /// which is a SIBLING route with its own ViewModel — the **+** ON that screen already refreshes,
    /// because it is the screen showing the result. A TOKEN, not a flag, for `scrollToTopSignal`'s
    /// reason: `.onChange` needs a value that actually changes, so two consecutive submits are two
    /// refreshes rather than one silently dropped.
    @Test func everySubmissionMadeElsewhereIsItsOwnRefreshToken() {
        let router = Router()
        var seen = [router.submissionsToken]
        router.submissionsChanged()
        seen.append(router.submissionsToken)
        router.submissionsChanged()
        seen.append(router.submissionsToken)

        #expect(Set(seen).count == 3, "a Bool would collapse the second submit into no refresh")
    }
}
