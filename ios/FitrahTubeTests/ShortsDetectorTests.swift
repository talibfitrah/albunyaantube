import AVFoundation
import Foundation
import InnerTubeKit
import Testing
@testable import FitrahTube

/// Owner 2026-12-13: every Short opens in the Shorts screen, wherever it is tapped. `ShortsDetector` asks YouTube
/// (`HEAD /shorts/{id}`, redirects not followed) and `Router` routes on its answer.
@MainActor @Suite struct ShortsDetectorTests {
    private static let short = "VBa1gUirtjg"
    private static let regular = "kuCeDPGJnus"

    private static func defaults() -> UserDefaults {
        let name = "ShortsDetectorTests.\(UUID().uuidString)"
        return UserDefaults(suiteName: name)!
    }

    private static let ok = HTTPResponse(status: 200, headers: [:], body: Data())
    private static func redirect(_ location: String, status: Int = 303) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Location": location], body: Data())
    }

    // MARK: - Detector

    @Test func a200IsAShort() async {
        let transport = ScriptedTransport([Self.ok])
        let detector = ShortsDetector(transport: transport, defaults: Self.defaults())
        #expect(await detector.isShort(Self.short) == true)
        #expect(transport.sent.map(\.method) == ["HEAD"])
        #expect(transport.sent.first?.url.absoluteString == "https://www.youtube.com/shorts/\(Self.short)")
    }

    @Test func aRedirectToWatchIsARegularVideo() async {
        let detector = ShortsDetector(transport: ScriptedTransport([Self.redirect("https://www.youtube.com/watch?v=\(Self.regular)")]),
                                      defaults: Self.defaults())
        #expect(await detector.isShort(Self.regular) == false)
    }

    /// Measured 2026-12-13: a non-browser User-Agent gets a 302 to m.youtube.com for a Short too, and a consent wall
    /// redirects anywhere. Only a redirect to /watch says "regular"; any other answer, or none, is unknown.
    @Test func anyOtherAnswerOrAnErrorIsUnknownAndNotKept() async {
        let transport = ScriptedTransport([
            Self.redirect("https://m.youtube.com/shorts/\(Self.short)", status: 302),
            .failing(URLError(.notConnectedToInternet)),
            HTTPResponse(status: 429, headers: [:], body: Data()),
            Self.ok,
        ])
        let detector = ShortsDetector(transport: transport, defaults: Self.defaults())
        #expect(await detector.isShort(Self.short) == nil)
        #expect(await detector.isShort(Self.short) == nil)
        #expect(await detector.isShort(Self.short) == nil)
        #expect(await detector.isShort(Self.short) == true)   // each unknown asked again
        #expect(transport.sent.count == 4)
    }

    /// Probed live 2026-12-13: an id with no video gets 404. It is no Short (so a saved copy's launch ask is answered),
    /// but it is not kept: asked again later, a returned video answers for itself.
    @Test func a404IsNotAShortAndNotKept() async {
        let transport = ScriptedTransport([HTTPResponse(status: 404, headers: [:], body: Data()), Self.ok])
        let detector = ShortsDetector(transport: transport, defaults: Self.defaults())
        #expect(await detector.isShort(Self.short) == false)
        #expect(detector.cached(Self.short) == nil)
        #expect(await detector.isShort(Self.short) == true)
    }

    @Test func anAnswerIsKeptAcrossLaunchesAndNeverAskedAgain() async {
        let defaults = Self.defaults()
        let first = ShortsDetector(transport: ScriptedTransport([Self.ok, Self.redirect("/watch?v=\(Self.regular)")]),
                                   defaults: defaults)
        #expect(await first.isShort(Self.short) == true)
        #expect(await first.isShort(Self.regular) == false)
        let relaunched = ShortsDetector(transport: ScriptedTransport([]), defaults: defaults)   // any request throws
        #expect(relaunched.cached(Self.short) == true)
        #expect(relaunched.cached(Self.regular) == false)
        #expect(await relaunched.isShort(Self.short) == true)
    }

    // MARK: - Routing

    private static func router(_ responses: [HTTPResponse], defaults: UserDefaults = defaults()) -> Router {
        let router = Router(players: NSHashTable<AVPlayer>.weakObjects())   // never pause the suite's players
        router.shorts = ShortsDetector(transport: ScriptedTransport(responses), defaults: defaults)
        return router
    }

    private static func playlistRow(_ id: String) -> PlayerArgs {
        var args = PlayerArgs(videoId: id, playlistId: "PLx", title: "T", channelName: "Uploader", channelId: "UCuploader")
        args.targetVideoId = id
        args.startIndex = 3
        args.queueItems = [ContentItem(id: id, type: .video, title: "T", category: nil, description: nil, thumbnailURL: nil,
                                       durationSeconds: nil, uploadedDaysAgo: nil, viewCount: nil, channelTitle: nil,
                                       subscribers: nil, videoCount: nil, itemCount: nil)]
        args.queueContinuation = "next"
        return args
    }

    /// A Short opens in the Shorts screen alone (no queue), as a deep link does. A playlist row's uploader is not known
    /// to be approved (owner ruling 2026-12-12), so the Short carries no channel to name -- only the name a favourite needs.
    @Test func aShortOpensAloneInTheShortsScreen() async {
        let router = Self.router([Self.ok])
        router.push(.player(Self.playlistRow(Self.short)))
        await router.pendingOpen?.value
        #expect(router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short, title: "T", channelName: "Uploader"))])
    }

    /// G3 (owner 2026-12-13, every Short opens in the Shorts player): Play all plays a playlist whose first video is a
    /// Short in the regular player; a plain tap on that row then still opens the Shorts screen, not the regular player.
    /// Shorts first, then the same-video check, as Android's `VideoOpener`.
    @Test func aShortTheRegularPlayerPlaysStillOpensInTheShortsScreen() async {
        let router = Self.router([Self.ok])
        router.push(.player(Self.playlistRow(Self.short)), playback: true)
        router.minimizePlayer()
        router.push(.player(Self.playlistRow(Self.short)))
        await router.pendingOpen?.value
        #expect(router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short, title: "T", channelName: "Uploader"))])
        #expect(router.nowPlaying == nil)
    }

    @Test func aRegularVideoOpensThePlayerUnchanged() async {
        let router = Self.router([Self.redirect("https://www.youtube.com/watch?v=\(Self.regular)")])
        router.push(.player(Self.playlistRow(Self.regular)))
        await router.pendingOpen?.value
        #expect(router.nowPlaying?.args == Self.playlistRow(Self.regular) && router.paths[.home] == [])
    }

    @Test func noAnswerOpensTheRegularPlayer() async {
        let router = Self.router([.failing(URLError(.timedOut))])
        router.push(.player(PlayerArgs(videoId: Self.short)))
        await router.pendingOpen?.value
        #expect(router.nowPlaying?.args == PlayerArgs(videoId: Self.short) && router.paths[.home] == [])
    }

    /// Review P2: Back or another tab while YouTube answers leaves the tap's screen; nothing opens late.
    @Test func aTapAnsweredAfterTheUserLeftOpensNothing() async {
        let router = Self.router([Self.ok])
        router.push(.player(PlayerArgs(videoId: Self.short)))
        router.selectedTab = .me
        await router.pendingOpen?.value
        #expect(router.paths[.home, default: []].isEmpty)
        #expect(router.paths[.me, default: []].isEmpty)
    }

    @Test func aTapAnsweredAfterBackOpensNothing() async {
        let router = Self.router([Self.ok])
        router.paths[.home] = [.channel(id: "UC1", name: nil, avatarURL: nil)]
        router.push(.player(PlayerArgs(videoId: Self.short)))
        router.paths[.home]?.removeLast()
        await router.pendingOpen?.value
        #expect(router.paths[.home, default: []].isEmpty)
    }

    /// A Shorts list keeps YouTube's own "not a Short" (as Android): its label never overturns an answer.
    @Test func aShortsListNeverOverturnsAnAnswer() {
        let router = Self.router([])
        router.shorts?.remember(Self.regular, isShort: false)
        router.shorts?.rememberShorts([Self.regular, Self.short])
        #expect(router.shorts?.cached(Self.regular) == false)
        #expect(router.shorts?.cached(Self.short) == true)
    }

    /// A known answer routes at once, with no request (offline too).
    @Test func aKnownShortRoutesWithoutAsking() {
        let router = Self.router([])
        router.shorts?.remember(Self.short, isShort: true)
        router.push(.player(PlayerArgs(videoId: Self.short)))
        #expect(router.pendingOpen == nil)
        #expect(router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short))])
    }

    @Test func aSecondTapWhileTheFirstIsBeingAskedIsDropped() async {
        let router = Self.router([Self.ok])
        router.push(.player(PlayerArgs(videoId: Self.short)))
        router.push(.player(PlayerArgs(videoId: Self.short)))
        await router.pendingOpen?.value
        #expect(router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short))])
    }

    /// Opened from that channel's own list, the Short keeps its channel: the context the Shorts tab already names it in.
    @Test func aShortFromItsChannelsOwnListKeepsTheChannel() {
        let router = Self.router([])
        router.shorts?.remember(Self.short, isShort: true)
        var args = PlayerArgs(videoId: Self.short, title: "T", channelName: "Channel", channelId: "UCc")
        args.queueChannelId = "UCc"
        args.targetVideoId = Self.short
        router.push(.player(args))
        #expect(router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short, title: "T", channelName: "Channel", channelId: "UCc"))])
    }

    /// A saved Short opens in the Shorts screen on its saved copy.
    @Test func aSavedShortKeepsItsSavedCopy() {
        let router = Self.router([])
        router.shorts?.remember(Self.short, isShort: true)
        var args = PlayerArgs(videoId: Self.short)
        args.offlineItemId = "row1"
        router.push(.player(args))
        #expect(router.paths[.home] == [.shorts(args)])
    }

    /// Play all / shuffle play a list: always the regular player, never asked.
    @Test func playbackOfAListNeverAsks() {
        let router = Self.router([])
        router.shorts?.remember(Self.short, isShort: true)
        router.push(.player(PlayerArgs(videoId: Self.short, playlistId: "PLx")), playback: true)
        #expect(router.nowPlaying?.args == PlayerArgs(videoId: Self.short, playlistId: "PLx") && router.paths[.home] == [])
    }

    /// An Up next tap on a Short opens the Shorts screen; on anything else it runs the queue jump instead.
    @Test func anUpNextTapRoutesTheSameWay() {
        let router = Self.router([])
        router.shorts?.remember(Self.short, isShort: true)
        router.shorts?.remember(Self.regular, isShort: false)
        var jumped = 0
        router.openVideo(PlayerArgs(videoId: Self.regular)) { jumped += 1 }
        #expect(jumped == 1 && router.paths[.home] == [])
        router.openVideo(PlayerArgs(videoId: Self.short)) { jumped += 1 }
        #expect(jumped == 1 && router.paths[.home] == [.shorts(PlayerArgs(videoId: Self.short))])
    }

    /// The channel Shorts tab and Me's Shorts row already know their ids are Shorts: kept, so the same Short opened
    /// from anywhere else later routes at once.
    @Test func aShortsListsIdsAreRemembered() {
        let router = Self.router([])
        var args = PlayerArgs(videoId: Self.short, channelId: "UCc")
        args.queueChannelId = "UCc"
        router.push(.shorts(args))
        #expect(router.shorts?.cached(Self.short) == true)
    }
}
