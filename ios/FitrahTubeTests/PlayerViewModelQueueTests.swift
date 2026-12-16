import AVFoundation
import Foundation
import InnerTubeKit
import Testing
@testable import FitrahTube

/// Plan B5 Task 2: the queue inside `PlayerViewModel` -- auto-advance, auto-skip, prefetch and
/// paging, all driven through `playToEnd()` (the end-of-item hook) with no AVFoundation involved.
@Suite(.perTest)
struct PlayerViewModelQueueTests {
    private func makeSettings(safeMode: Bool) -> UserDefaultsSettingsStore {
        let settings = UserDefaultsSettingsStore(
            defaults: UserDefaults(suiteName: "PlayerViewModelQueueTests.\(UUID().uuidString)")!)
        settings.safeMode = safeMode
        return settings
    }

    /// `queue:` becomes a single-page `FakeQueueSource`; `source:` overrides it. `unplayable:` ids
    /// fail on every lane; `cooldown:` ids fail on the `.prefetch` lane only.
    private func makeModel(args: PlayerArgs, queue: [String] = [], unplayable: [String] = [],
                           cooldown: [String] = [], source: FakeQueueSource? = nil,
                           settings: UserDefaultsSettingsStore? = nil, safeMode: Bool = false)
        -> (vm: PlayerViewModel, resolver: RecordingResolver) {
        let resolver = RecordingResolver(.hls)
        resolver.outcomes = Dictionary(uniqueKeysWithValues: unplayable.map {
            ($0, RecordingResolver.Outcome.failure(.unavailable(videoId: $0)))
        })
        resolver.prefetchRefusals = Set(cooldown)
        let vm = PlayerViewModel(resolver: resolver, settings: settings ?? makeSettings(safeMode: safeMode),
                                 args: args,
                                 queueSource: source ?? FakeQueueSource(pages: [(ids: queue, next: nil)]))
        return (vm, resolver)
    }

    /// 1.0.4 round 5 (re-review N1, test b): the advance's flag outlived the swap through the
    /// prefetch, so a SHORT next lecture that ended meanwhile hit the one-advance guard and the
    /// playlist stopped. The flag clears once the advance lands; the next end advances again.
    @Test(.timeLimit(.minutes(1))) func aShortNextLectureThatEndsDuringThePrefetchStillAdvances() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"],
                                       cooldown: ["c"])   // open() leaves c unprefetched
        await vm.open()
        resolver.prefetchRefusals = []
        resolver.hold("c")                                 // the advance to b now waits in c's prefetch
        let first = Task { await vm.playToEnd() }
        await resolver.waitUntilCalled(count: 5)           // a, b, c(refused) at open; b(.player), c(.prefetch, held)
        #expect(vm.args.videoId == "b")

        let second = Task { await vm.playToEnd() }         // b, a 16 s clip, ends while c's prefetch is out
        await resolver.waitUntilCalled(count: 6)           // c on .player, held
        resolver.release(id: "c")
        resolver.release(id: "c")
        await first.value
        await second.value
        #expect(vm.advanceCalls == 2, "b's end was swallowed")
        #expect(vm.args.videoId == "c")
    }

    /// Round 3 m1's other half (re-review: pin it): one end, one advance. A second end for the same
    /// ended item while its advance is still resolving (a `.resume` that plays it) must not skip.
    @Test(.timeLimit(.minutes(1))) func aSecondEndWhileTheAdvanceResolvesIsIgnored() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        resolver.hold("b")
        let first = Task { await vm.playToEnd() }
        await resolver.waitUntilCalled(count: 4)           // a, b, c at open; b on .player, held
        await vm.playToEnd()                               // the same end again
        resolver.release(id: "b")
        await first.value
        #expect(vm.advanceCalls == 1, "one end advanced twice")
        #expect(vm.args.videoId == "b")
    }

    @Test func endOfItemAdvancesToTheNextQueuedVideo() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
        #expect(vm.state.isPlayable)
        #expect(vm.args.playlistId == "PL")   // the queue context survives the advance
    }

    /// Owner issue 1: the player shows the next video's own title once its resolve lands; the Up
    /// Next rows keep their list titles (ruling (b) is separate).
    @Test func anAdvanceShowsTheNextVideosResolvedTitleAndLeavesUpNextRowsAlone() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        resolver.titles = ["b": "orig-b"]
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.title == "orig-b")
        #expect(vm.queue.upcoming.map(\.title) == ["T-c"])
    }

    /// Cubic r1 P2 (review of a2c737ba): a picked rendition is the old stream's own size -- carried onto a video of
    /// another shape it caps it oddly, matches no row (no checkmark) and still skips the network clamps -- so the next
    /// video starts on Auto. Data Saver is a mode, not a size: it carries.
    @Test func theNextVideoStartsOnAutoButKeepsDataSaver() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        vm.selectedQuality = .rendition(width: 1280, height: 720)
        await vm.play(at: 1)
        #expect(vm.args.videoId == "b")
        #expect(vm.selectedQuality == .auto)
        vm.selectedQuality = .dataSaver
        await vm.play(at: 2)
        #expect(vm.args.videoId == "c")
        #expect(vm.selectedQuality == .dataSaver)
    }

    /// Captions bug: Up Next keeps the chosen caption LANGUAGE, like Android's
    /// `setPreferredTextLanguage` on its one player (`PlayerFragment.kt:549-553`). The next video's
    /// track is the same language at a different URL, so matching by URL dropped the captions AND
    /// the menu's checkmark on every hop.
    @Test func upNextKeepsTheChosenCaptionLanguage() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        let arabicOnA = CaptionTrack(url: URL(string: "https://example.com/a/ar.vtt")!, languageCode: "ar",
                                     languageName: "Arabic", isAutoGenerated: true)
        let arabicOnB = CaptionTrack(url: URL(string: "https://example.com/b/ar.vtt")!, languageCode: "ar",
                                     languageName: "Arabic", isAutoGenerated: true)
        resolver.captionTracks = ["a": [arabicOnA], "b": [arabicOnB]]
        await vm.open()
        CaptionsMenu.pick(CaptionChoice(languageCode: "ar", isAutoGenerated: true), vm)   // the pick on A
        #expect(CaptionsMenu.overlayTrack(vm) == arabicOnA)

        await vm.play(at: 1)

        #expect(vm.args.videoId == "b")
        #expect(CaptionsMenu.overlayTrack(vm) == arabicOnB)
    }

    /// Carry-over crosses kinds: an UPLOADER Arabic pick on A lands on B's auto-generated Arabic
    /// when that is the only Arabic B has (same kind first, then the other kind, else Off).
    @Test func upNextCarriesAnUploaderPickToTheNextVideosAutoGeneratedTrack() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        let arabicOnB = CaptionTrack(url: URL(string: "https://example.com/b/ar.vtt")!, languageCode: "ar",
                                     languageName: "Arabic", isAutoGenerated: true)
        resolver.captionTracks = ["b": [arabicOnB]]
        await vm.open()
        vm.captionChoice = CaptionChoice(languageCode: "ar", isAutoGenerated: false)   // the pick on A

        await vm.play(at: 1)

        #expect(vm.args.videoId == "b")
        #expect(CaptionsMenu.overlayTrack(vm) == arabicOnB)
    }

    /// Cubic R2-4: `swapArgs` resets `airPlayFellBack` so the AirPlay mirroring fallback is per
    /// stream, but the `allowsExternalPlayback = false` it wrote lives on the `AVPlayer` —
    /// which `PlayerHostView.player(for:replacing:)` REUSES across advances and only ever sets
    /// true on a freshly built player (deliberately, so an update pass cannot undo the fallback
    /// while it is still wanted). So after one 403 fallback every later queue item silently
    /// mirrored instead of playing on the AirPlay device, and a later failure re-ran the fallback
    /// against an already-disabled route. The reset has to reach the same player the fallback did.
    @Test func anAdvanceUndoesTheAirPlayMirroringFallbackOnTheReusedPlayer() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        let player = AVPlayer()
        vm.currentPlayer = player
        player.allowsExternalPlayback = false      // what the fallback wrote for THIS stream
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
        #expect(player.allowsExternalPlayback,
                "the next queue item mirrors instead of playing on the AirPlay device")
    }

    /// R4-2: `swapArgs` reset `currentTime` and the per-stream flags but not `pausedForCast`, so
    /// after an Up Next tap mid-cast the phone played B while the cast bookkeeping still described
    /// A — and the session's end then seeked B to A's receiver position and played it. The pause
    /// belongs to the video it was taken for.
    @Test func anAdvanceSpendsThePauseThatBelongedToTheVideoThatIsGone() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        vm.currentPlayer = AVPlayer()
        vm.pauseForCast()
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
        #expect(vm.pausedForCast == false, "the pause belonged to A's cast, not to B")
    }

    @Test func safeModeDisablesAutoAdvanceButNotTheQueue() async {
        // Ruling 58 + spec §10 "auto-advance on end UNLESS Safe Mode" + plan §6.10. The queue is
        // still populated and a TAP still plays -- only the automatic hop is gone.
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"], safeMode: true)
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "a")                    // did not advance
        #expect(vm.queue.upcoming.map(\.id) == ["b"])      // queue intact -- ruling 33 shows it
        await vm.play(at: 1)
        #expect(vm.args.videoId == "b")                    // manual tap is unaffected
    }

    @Test func safeModeReadsTheViewModelPropertyNotTheStoreDirectly() async {
        // CF-B3-2: one Safe Mode reader in the player. Flipping the store mid-session must take
        // effect on the NEXT end-of-item, because `safeMode` is a live computed read.
        let settings = makeSettings(safeMode: true)
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"], settings: settings)
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "a")
        settings.safeMode = false
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
    }

    /// G2 (Cubic P2): a finished queue plays nothing, so a tap on its last video opens it anew (`Router.isPlaying`)
    /// instead of only expanding the "queue ended" card.
    @Test func anEndedQueueHasNoVideoPlaying() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a"])
        await vm.open()
        #expect(vm.playingArgs == vm.args)
        await vm.playToEnd()
        #expect(vm.state == .queueEnded)
        #expect(vm.playingArgs == nil)
    }

    @Test func endOfItemWithAnExhaustedQueueStopsInsteadOfLooping() async {
        // `PlayerViewModel.kt:1920-1923`: no next item, no more pages -> playback stops. On iOS that
        // must NOT be `.idle` (reconciliation note 9: `.idle` renders as an eternal "Loading..."
        // spinner with no Retry -- `PlayerStateView.swift:28-32`), so the terminus is its own state.
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a"])
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "a")
        #expect(vm.state == .queueEnded)
        #expect(vm.state != .idle)
    }

    @Test func endOfItemInSingleVideoModeLeavesThePlayerAlone() async {
        // No playlist, no queue: the end of the video is the end of the video. AVKit sits on the
        // last frame with its own replay; a "playlist ended" card would be a lie.
        let (vm, _) = makeModel(args: .init(videoId: "a"))
        await vm.open()
        await vm.playToEnd()
        #expect(vm.state.isPlayable)
        #expect(vm.queue.items.isEmpty)
    }

    /// The lock screen's next/previous (`PlayerHostView.trackSkip`): the neighbours of the lecture on screen, and a
    /// skip that never shows the loading card -- a `.loading` hop dismantles the host and its audio session, which is
    /// what keeps a locked phone playing.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipPlaysTheNeighbourWithoutTheLoadingCard() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        #expect(vm.queueNeighbour(-1) == nil)
        let next = try #require(vm.queueNeighbour(1))
        resolver.hold("b")
        let skip = Task { await vm.play(at: next, showLoading: false) }
        await resolver.waitUntilCalled(count: 4)           // a, b, c at open; b on .player, held
        #expect(vm.state != .loading)
        resolver.release(id: "b")
        await skip.value
        #expect(vm.args.videoId == "b")
        #expect(vm.queueNeighbour(-1) == 0)
        #expect(vm.queueNeighbour(1) == 2)
        #expect(vm.queueNeighbour(2) == nil)
    }

    /// Codex adversarial P2: with no loading card the outgoing lecture keeps playing while the skip resolves, so its
    /// end can land meanwhile -- it is the end of the lecture on screen, not of the one the user skipped to.
    @Test(.timeLimit(.minutes(1))) func theOutgoingLecturesEndDuringALockScreenSkipDoesNotAdvance() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        resolver.hold("b")
        let skip = Task { await vm.play(at: 1, showLoading: false) }
        await resolver.waitUntilCalled(count: 4)           // a, b, c at open; b on .player, held
        await vm.playToEnd()                               // a ends under the skip
        resolver.release(id: "b")
        await skip.value
        #expect(vm.advanceCalls == 0, "a's end advanced past the lecture the user skipped to")
        #expect(vm.args.videoId == "b")
    }

    /// `PlayerHostView.trackSkip`: nil at the queue's edge (the lock-screen button is off), the user's Play, and the
    /// neighbour read again at each press -- the closure outlives a skip until SwiftUI reruns the host.
    @Test(.timeLimit(.minutes(1))) func theLockScreensNextReadsTheQueueAtEachPress() async throws {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        #expect(PlayerHostView.trackSkip(vm, by: -1) == nil)
        let next = try #require(PlayerHostView.trackSkip(vm, by: 1))
        vm.heldByOpen = true
        next()
        while vm.args.videoId != "b" { try await Task.sleep(for: .milliseconds(5)) }
        #expect(vm.heldByOpen == false)
        next()                                             // the same closure, not rebuilt
        while vm.args.videoId != "c" { try await Task.sleep(for: .milliseconds(5)) }
        #expect(vm.queueNeighbour(1) == nil)
    }

    /// Codex review P2: the outgoing lecture keeps playing while a skip resolves, so the lock screen's pause lands on it;
    /// the next lecture must land held, not start under that pause.
    @Test(.timeLimit(.minutes(1))) func aPauseWhileASkipResolvesHoldsTheNextLecture() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        coordinator.adopt(vm)
        let policy = PlayerHostView.policyHandler(coordinator: coordinator)
        policy(.pause)
        #expect(vm.heldByOpen == false)                    // nothing pending: the player's own pause is all it takes
        resolver.hold("b")
        let skip = Task { await vm.play(at: 1, showLoading: false) }
        await resolver.waitUntilCalled(count: 4)           // a, b, c at open; b on .player, held
        policy(.pause)
        #expect(vm.heldByOpen)
        resolver.release(id: "b")
        await skip.value
    }

    /// Codex review P2: a list holding the same lecture twice. Without the loading card the host keeps the item, so the
    /// pick must start it over rather than carry on from where the first occurrence was.
    @Test(.timeLimit(.minutes(1))) func pickingTheSameLectureFurtherDownStartsItOver() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "a", "b"])
        await vm.open()
        let player = AVPlayer(url: url)
        vm.currentPlayer = player
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 0.5)
        await vm.play(at: 1, showLoading: false)
        #expect(vm.queue.index == 1)
        #expect(player.currentTime().seconds < 0.1)
    }

    /// Presses the lock screen's next (`offset` 1) or previous (-1) and waits until the skip settles: a lecture on
    /// screen that is not `from`, or a state with nothing playable (which dismantles the host, its audio session and
    /// the lock screen's controls).
    private func pressTrack(_ vm: PlayerViewModel, by offset: Int, from: String) async throws {
        let press = try #require(PlayerHostView.trackSkip(vm, by: offset))
        press()
        while vm.state.isPlayable, vm.hostVideoId == from { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Owner report 2026-11-12: a lock-screen next onto a lecture that does not play stopped the phone. The skip passes
    /// over it to the next playable one, and the stream on screen never leaves the playable branch on the way.
    @Test(.timeLimit(.minutes(1))) func aLockScreenNextPassesOverALectureThatDoesNotPlay() async throws {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"], unplayable: ["b"])
        await vm.open()
        try await pressTrack(vm, by: 1, from: "a")
        #expect(vm.state.isPlayable, "the skip showed \(vm.state) and stopped the locked phone")
        #expect(vm.hostVideoId == "c")
        #expect(vm.args.videoId == "c")
        #expect(vm.queueNeighbour(1) == nil)
    }

    /// The same for previous: the pass-over keeps the direction of the press.
    @Test(.timeLimit(.minutes(1))) func aLockScreenPreviousPassesOverALectureThatDoesNotPlay() async throws {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"], unplayable: ["b"])
        await vm.open()
        await vm.play(at: 2)
        try await pressTrack(vm, by: -1, from: "c")
        #expect(vm.state.isPlayable, "the skip showed \(vm.state) and stopped the locked phone")
        #expect(vm.hostVideoId == "a")
        #expect(vm.queue.index == 0)
    }

    /// Bounded as an auto-advance (`AutoSkipPolicy`, 3): past three lectures that do not play, the fourth's card shows,
    /// as today, instead of walking the whole list.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipStopsOnTheFourthLectureThatDoesNotPlay() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "x1", "x2", "x3", "x4", "z"], unplayable: ["x1", "x2", "x3", "x4"])
        await vm.open()
        try await pressTrack(vm, by: 1, from: "a")
        #expect(vm.args.videoId == "x4")
        #expect(vm.state == .contentUnavailable)
        #expect(!resolver.calls.contains { $0.videoId == "z" && $0.kind == .player })
    }

    /// The queue's last lecture does not play either: nothing is past it, so its card shows.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipShowsTheCardWhenNothingPlayableIsPastIt() async throws {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"], unplayable: ["b", "c"])
        await vm.open()
        try await pressTrack(vm, by: 1, from: "a")
        #expect(vm.args.videoId == "c")
        #expect(vm.state == .contentUnavailable)
    }

    /// Review P1: a skip that has landed is done. A pick the user makes while its prefetch is still out wins, even
    /// while that pick's own resolve is still running.
    @Test(.timeLimit(.minutes(1))) func aPickDuringALockScreenSkipWins() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "b", "c", "d", "e", "f", "g"], unplayable: ["b"])
        await vm.open()
        resolver.hold("d")
        resolver.hold("f")
        let skip = Task { await vm.skip(by: 1) }
        while !resolver.calls.contains(where: { $0.videoId == "d" }) { try await Task.sleep(for: .milliseconds(5)) }
        let pick = Task { await vm.play(at: 5) }
        while !resolver.calls.contains(where: { $0.videoId == "f" && $0.kind == .player }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        resolver.release(id: "d")
        await skip.value
        resolver.release(id: "f")
        await pick.value
        #expect(vm.args.videoId == "f")
        #expect(!resolver.calls.contains { $0.videoId == "g" && $0.kind == .player }, "the skip moved past the user's pick")
    }

    /// Review P2: a cooldown is the rate limiter's answer, not the lecture's: walking on would only ask again. It shows.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipStopsOnACooldown() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        let until = Date().addingTimeInterval(60)
        resolver.outcomes = ["b": .failure(.cooldown(until: until))]
        try await pressTrack(vm, by: 1, from: "a")
        #expect(vm.state == .cooldown(until: until))
        #expect(!resolver.calls.contains { $0.videoId == "c" && $0.kind == .player })
    }

    /// Cubic + Codex P2: a transport failure (offline, a blip) says nothing about the lecture. It shows on the lecture
    /// pressed to, whose Retry then plays it, instead of walking the list past lectures that would play.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipStopsOnATransientFailure() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        resolver.outcomes = ["b": .failure(.transport("offline"))]
        try await pressTrack(vm, by: 1, from: "a")
        #expect(vm.args.videoId == "b")
        #expect(vm.state == .error(messageKey: "player_error_message"))
        #expect(!resolver.calls.contains { $0.videoId == "c" && $0.kind == .player })
    }

    /// Codex P2: the same lecture again further down the list, and it does not play this time: the outgoing play keeps
    /// its place, and the skip goes on past it.
    @Test(.timeLimit(.minutes(1))) func aLockScreenSkipPassesOverAFailingRepeatOfTheLectureOnScreen() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "a", "c"])
        await vm.open()
        let player = AVPlayer(url: url)
        vm.currentPlayer = player
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        resolver.outcomes = ["a": .failure(.unavailable(videoId: "a"))]
        await vm.skip(by: 1)
        #expect(vm.hostVideoId == "c")
        #expect(vm.state.isPlayable)
        #expect(player.currentTime().seconds > 0.5, "the held repeat restarted the lecture still playing")
    }

    @Test func queueEndedIsEquatableToItself() {
        // `StreamState.==` has a `default: return false` arm -- without an explicit tuple case the
        // assertion above would silently fail forever (reconciliation note 9's enumeration table).
        #expect(StreamState.queueEnded == StreamState.queueEnded)
        #expect(StreamState.queueEnded != StreamState.idle)
    }

    @Test func aUserTapDuringAGatedAdvancePageFetchWins() async {
        // Cubic #4: `advance()` suspends in `await pageIfNeeded()` and then unconditionally moved
        // the queue -- a `play(at:)` landing during that suspension was overridden by the resumed
        // advance (its resolve superseded the user's pick). Same gated window as
        // `anAdvanceDuringAnInFlightPageFetchWaitsInsteadOfEndingTheQueue`: a near-page-end launch
        // holds `open()`'s page fetch, the end-of-item advance joins that in-flight fetch, and the
        // user taps "g" while both are held open.
        let source = FakeQueueSource(pages: [(ids: ["a", "b", "c", "d", "e", "f", "g"], next: "P2"),
                                             (ids: ["h"], next: nil)],
                                     gateFrom: 1)
        let (vm, _) = makeModel(args: .init(videoId: "e", playlistId: "PL", targetVideoId: "e"),
                                source: source)
        let opening = Task { await vm.open() }   // loadQueue (call 0), then pageIfNeeded holds call 1
        await source.waitUntilPageCalled(count: 2)
        let advancing = Task { await vm.playToEnd() }      // advance joins the held fetch, pre-queue.advance()
        for _ in 0..<2000 {
            if vm.advanceCalls >= 1 { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(vm.advanceCalls >= 1)
        let playing = Task { await vm.play(at: 6) }        // the user taps "g" mid-fetch
        for _ in 0..<2000 {                                // the tap's own resolve must land first
            if vm.args.videoId == "g" { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(vm.args.videoId == "g")
        source.release()
        await opening.value
        await advancing.value
        await playing.value
        #expect(vm.args.videoId == "g")                    // the user's pick survives the resumed advance
        #expect(vm.state.isPlayable)
    }

    /// Review F1: `advance()` re-checks supersession after `pageIfNeeded()` but not after its OWN
    /// resolve. Traced: advance's resolve for "b" in flight -> the user taps "d" (`play(at:)`
    /// cancels it, sets `.loading`, bumps generation) -> advance resumes, sees `.loading` (not
    /// playable), enters the skip recursion, `queue.advance()` moves off the user's pick and
    /// its own resolve supersedes the tap.
    @Test(.timeLimit(.minutes(1))) func aUserTapDuringTheAdvancesOwnResolveWins() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "b", "c", "d", "e"])
        await vm.open()
        resolver.hold("b")                                 // the advance's own resolve
        resolver.hold("d")                                 // the tap's resolve: held so the resumed
                                                           // advance sees `.loading` -- the traced window
        let advancing = Task { await vm.playToEnd() }      // -> b, resolve held
        await resolver.waitUntilCalled(count: 4)           // open: a(.player), b/c(.prefetch); then b(.player)
        let playing = Task { await vm.play(at: 3) }        // the user taps "d" mid-resolve
        await resolver.waitUntilCalled(count: 5)           // the tap's resolve for d is out (held)
        resolver.release(id: "b")                          // the advance resumes into the race window
        await advancing.value
        #expect(vm.args.videoId == "d")                    // the tap's pick wins; no skip burned onto "e"
        resolver.release(id: "d")
        await playing.value
        #expect(vm.args.videoId == "d")
        #expect(vm.state.isPlayable)
    }

    /// Task 6 review M1: a step-down's `demote` is a real suspension. An Up Next tap that lands in it
    /// owns the screen; the resumed recovery must not force-resolve the tapped video on the
    /// `.autoRecovery` lane and supersede the tap's own resolve.
    @Test(.timeLimit(.minutes(1))) func anUpNextTapDuringTheStepDownsDemoteWins() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        let gate = Gate()
        resolver.demoteGate = gate
        let recovering = Task { await vm.handleRecoveryEvent(.playbackError, httpStatus: 401) }
        await gate.waitUntilBlocked()                      // recovery is inside `demote`
        await vm.play(at: 1)                               // the user taps "b"
        await gate.release()
        await recovering.value
        #expect(resolver.demotions == ["a:visionos"])
        #expect(!resolver.calls.contains { $0.kind == .autoRecovery })
        #expect(vm.args.videoId == "b")
        #expect(vm.state.isPlayable)
    }

    /// R2-1: the step-down guard is the stepped-down VIDEO's, so it survives a Retry but not a change
    /// of video. The next video that flakes to exhaustion still demotes its own rung.
    @Test(.timeLimit(.minutes(1))) func theStepDownGuardDoesNotFollowTheQueueToTheNextVideo() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        await vm.handleRecoveryEvent(.playbackError, httpStatus: 401)   // a steps down
        await vm.play(at: 1)                                             // the user taps "b"
        vm.recordPlaybackProgress()
        for _ in 0..<RecoveryBudget.maxRetries {
            await vm.handleRecoveryEvent(.playbackError)                // b flakes, plays again
            vm.recordPlaybackProgress()
        }
        await vm.handleRecoveryEvent(.playbackError)

        #expect(vm.args.videoId == "b")
        #expect(resolver.demotions == ["a:visionos", "b:visionos"])
    }

    /// Fix r4 N-5: one remembered id lost a's guard to b, so a -> b -> a demoted a's fallback at its
    /// next exhaustion and pointed Retry back at the rung that had 401'd. Every stepped-down video
    /// keeps its guard.
    @Test(.timeLimit(.minutes(1))) func theStepDownGuardSurvivesAToBToA() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        await vm.handleRecoveryEvent(.playbackError, httpStatus: 401)   // a steps down
        await vm.play(at: 1)
        await vm.handleRecoveryEvent(.playbackError, httpStatus: 401)   // b steps down
        await vm.play(at: 0)                                             // back to a
        vm.recordPlaybackProgress()
        for _ in 0..<RecoveryBudget.maxRetries {
            await vm.handleRecoveryEvent(.playbackError)                // a's fallback flakes, plays again
            vm.recordPlaybackProgress()
        }
        await vm.handleRecoveryEvent(.playbackError)

        #expect(vm.args.videoId == "a")
        #expect(!vm.state.isPlayable, "a never reached the Retry card")
        #expect(resolver.demotions == ["a:visionos", "b:visionos"])
    }

    /// Stage 5 F4: a recovery an Up Next tap superseded can stay suspended on the network for a
    /// long time (a `Task.value` does not end when its awaiter is cancelled). Its claim on the
    /// recovery slot ends with the tap, so the next video's one-shot failure is still recovered.
    @Test(.timeLimit(.minutes(1))) func aSupersededRecoveryDoesNotSwallowTheNextVideosFailure() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        let gate = Gate()
        resolver.demoteGate = gate
        let recovering = Task { await vm.handleRecoveryEvent(.playbackError, httpStatus: 401) }
        await gate.waitUntilBlocked()                      // a's recovery hangs inside `demote`
        await vm.play(at: 1)                               // the user taps "b", which plays

        await vm.handleRecoveryEvent(.playbackError)       // b's item fails once (no status: same rung)

        #expect(resolver.calls.contains { $0.videoId == "b" && $0.kind == .autoRecovery },
                "b's failure was dropped behind a's superseded recovery")
        await gate.release()
        await recovering.value
    }

    /// Final review M1(b): the outgoing item dies while an auto-advance's resolve is out. That
    /// failure belongs to the video `state` still shows, not to the one `args` now names, so
    /// recovery must not force-resolve the NEXT video on the `.autoRecovery` lane and supersede the
    /// advance (which would skip its prefetch, paging and auto-skip).
    @Test(.timeLimit(.minutes(1))) func aFailureDuringAnAdvancesResolveDoesNotRecoverTheNextVideo() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        resolver.hold("b")
        let advancing = Task { await vm.playToEnd() }      // -> b, its resolve held
        await resolver.waitUntilCalled(count: 3)           // open: a(.player), b(.prefetch); then b(.player)
        let recovering = Task { await vm.handleRecoveryEvent(.playbackError) }   // a's item dies now
        try? await Task.sleep(for: .milliseconds(50))      // let a wrong recovery reach the resolver
        resolver.release(id: "b")
        resolver.release(id: "b")                          // a wrong recovery's own resolve of b, if any
        await recovering.value
        await advancing.value
        #expect(!resolver.calls.contains { $0.kind == .autoRecovery }, "recovered the next video")
        #expect(vm.args.videoId == "b")
        #expect(vm.state.isPlayable)
    }

    @Test func autoSkipWalksPastUnplayableItemsAndStopsAfterThree() async {
        // `PlayerViewModel.kt:1349-1366`. Four dead items in a row: skip 1, 2, 3, then STOP on the
        // 4th with the real terminal state so the user sees something instead of a silent walk.
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                queue: ["a", "x1", "x2", "x3", "x4", "z"],
                                unplayable: ["x1", "x2", "x3", "x4"])
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "x4")
        #expect(vm.state == .contentUnavailable)   // ruling 14's one terminal surface
    }

    /// Ruling 2026-11-12, the owner's case: a playlist playing on a locked phone, a lecture ends and the next one is not
    /// available. The advance passes over it while the ended lecture stays on screen: a state with nothing playable
    /// dismantles the host, and with it the audio session and the lock screen's controls.
    @Test(.timeLimit(.minutes(1))) func anAutoAdvancePassesOverALectureThatDoesNotPlayWithoutLeavingThePlayer() async throws {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"], unplayable: ["b"])
        await vm.open()
        resolver.hold("c")
        let advancing = Task { await vm.playToEnd() }
        while !resolver.calls.contains(where: { $0.videoId == "c" && $0.kind == .player }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(vm.state.isPlayable, "the advance showed \(vm.state) and stopped the locked phone")
        resolver.release(id: "c")
        await advancing.value
        #expect(vm.hostVideoId == "c")
        #expect(vm.state.isPlayable)
    }

    /// Cubic r4 P2: every rung answering without a stream (and a malformed id) is the lecture's own answer, shown as the
    /// generic error card but passed over like an unavailable one, so the locked phone keeps playing.
    @Test(.timeLimit(.minutes(1))) func anAutoAdvancePassesOverALectureNoRungPlays() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c", "d"])
        await vm.open()
        resolver.outcomes = ["b": .failure(.allRungsFailed), "c": .failure(.invalidVideoId)]
        await vm.playToEnd()
        #expect(vm.args.videoId == "d")
        #expect(vm.state.isPlayable)
    }

    /// The same rule as the lock screen's skip: an error (offline, a blip) says nothing about the lecture, so it shows
    /// on the next one, whose Retry plays it, instead of walking the list.
    @Test(.timeLimit(.minutes(1))) func anAutoAdvanceStopsOnATransientFailure() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b", "c"])
        await vm.open()
        resolver.outcomes = ["b": .failure(.transport("offline"))]
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
        #expect(vm.state == .error(messageKey: "player_error_message"))
        #expect(!resolver.calls.contains { $0.videoId == "c" && $0.kind == .player })
    }

    @Test func aSuccessfulAdvanceResetsTheSkipCounter() async {
        // `PlayerViewModel.kt:1916`: consecutive, not cumulative. Three dead items after `b` are
        // three skips -- one short of the cap -- so the walk lands on `c`, playing.
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                queue: ["a", "x1", "b", "x2", "x3", "x4", "c"],
                                unplayable: ["x1", "x2", "x3", "x4"])
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")            // one skip, counter back to 0
        await vm.playToEnd()
        #expect(vm.args.videoId == "c")            // three more skips, then plays
        #expect(vm.state.isPlayable)
    }

    @Test func autoAdvanceNeverForcesARefresh() async {
        // CF-B2-2, rule (b), verbatim: "auto-advance must NEVER pass forceRefresh: true -- the next
        // video's manifest cache entry is the whole point of prefetching it."
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        await vm.prefetchUpcoming()
        await vm.playToEnd()
        #expect(resolver.calls.filter { $0.forceRefresh }.isEmpty)
    }

    @Test func prefetchResolvesTheNextTwoOnThePrefetchLane() async {
        // Ruling 16 + CF-B2-2 + reconciliation note 8.
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "b", "c", "d", "e"])
        await vm.open()
        let pre = resolver.calls.filter { $0.kind == .prefetch }
        #expect(pre.map(\.videoId) == ["b", "c"])
        #expect(pre.allSatisfy { $0.purpose == .prefetch && $0.forceRefresh == false })
    }

    @Test func aPrefetchRefusalIsSkippedSilently() async {
        // CF-B2-2, rule (a): never surfaced as .cooldown, never retried into, never blocks.
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "b", "c"], cooldown: ["b"])
        await vm.open()
        let before = vm.state
        await vm.prefetchUpcoming()
        #expect(vm.state == before)                                        // state untouched
        #expect(resolver.calls.filter { $0.videoId == "b" && $0.kind == .prefetch }.count == 2)   // open + explicit
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")                                    // and it did not block
        #expect(vm.state.isPlayable)
    }

    @Test func pagingFetchesTheNextPageAtFiveRemaining() async {
        // Seven on page 1: six upcoming at open (above the threshold, so `open()` does NOT page --
        // see `openPagesImmediatelyWhenTheLaunchLandsNearAPageEnd` for the other side).
        let source = FakeQueueSource(pages: [(ids: ["a", "b", "c", "d", "e", "f", "g"], next: "P2"),
                                             (ids: ["h", "i"], next: nil)])
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), source: source)
        await vm.open()
        #expect(vm.queue.upcoming.count == 6)
        #expect(source.pageCalls == 1)
        await vm.playToEnd()                     // now 5 remaining -> needsPage fires
        #expect(vm.queue.items.count == 9)
        #expect(source.pageCalls == 2)
    }

    /// B5 Task 4 finding: a launch that lands within `pageThreshold` of a page end (a Plan C row tap
    /// near the bottom of page 1, or a `targetVideoId` there) used to show a truncated Up Next --
    /// `open()` loaded page 1 and never asked `pageIfNeeded`, so the section listed 1 row (or none:
    /// ruling 33 hides it) while a whole second page existed. The first ADVANCE paged, so playback
    /// was never wrong; the list was.
    @Test func openPagesImmediatelyWhenTheLaunchLandsNearAPageEnd() async {
        let source = FakeQueueSource(pages: [(ids: ["a", "b", "c", "d", "e", "f"], next: "P2"),
                                             (ids: ["g", "h"], next: nil)])
        let (vm, _) = makeModel(args: .init(videoId: "e", playlistId: "PL", targetVideoId: "e"), source: source)
        await vm.open()
        #expect(vm.queue.items.count == 8)
        #expect(vm.queue.upcoming.map(\.id) == ["f", "g", "h"])
        #expect(source.pageCalls == 2)
    }

    @Test func aFailedPageStopsPagingAndPlaybackEndsCleanly() async {
        let source = FakeQueueSource(pages: [(ids: ["a", "b"], next: "P2")], failFrom: 1)
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), source: source)
        await vm.open()
        await vm.playToEnd()                     // -> b
        #expect(vm.args.videoId == "b")
        await vm.playToEnd()                     // queue empty, page failed -> stop
        #expect(vm.state == .queueEnded)
        #expect(vm.queue.hasMorePages == false)
        #expect(source.pageCalls == 2)           // the latch: no third attempt
    }

    /// Cubic P3: `pageIfNeeded`'s single-flight guard returned EARLY while another task was still
    /// suspended inside `queueSource.page(...)`. An end-of-item advance in that window saw an
    /// empty `upcoming`, took nil from `queue.advance()` and showed `.queueEnded` -- with a whole
    /// page still loading. A concurrent caller must await the in-flight fetch and advance into it.
    @Test func anAdvanceDuringAnInFlightPageFetchWaitsInsteadOfEndingTheQueue() async {
        let source = FakeQueueSource(pages: [(ids: ["a", "b"], next: "P2"), (ids: ["c", "d"], next: nil)],
                                     gateFrom: 1)
        let (vm, _) = makeModel(args: .init(videoId: "b", playlistId: "PL", targetVideoId: "b"),
                                source: source)
        let opening = Task { await vm.open() }   // loadQueue (call 0), then pageIfNeeded holds call 1
        await source.waitUntilPageCalled(count: 2)
        let advancing = Task { await vm.playToEnd() }
        for _ in 0..<2000 {                      // the advance must be underway before the release
            if vm.advanceCalls >= 1 { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(vm.advanceCalls >= 1)            // a timed-out poll must fail loudly, not test nothing
        source.release()
        await opening.value
        await advancing.value
        #expect(vm.state != .queueEnded)
        #expect(vm.args.videoId == "c")
        #expect(vm.state.isPlayable)
    }

    /// Stage 6 I-M9: the deep scan's 3 s budget is spent on pages only, never on a `/titles` wait per page; the list it
    /// found is retitled once, in one ask.
    @Test func theDeepScanRetitlesItsListOnce() async {
        let source = FakeQueueSource(pages: [(ids: ["a", "b"], next: "P1"), (ids: ["c", "d"], next: nil)])
        let (vm, _) = makeModel(args: .init(videoId: "d", playlistId: "PL", targetVideoId: "d"), source: source)
        await vm.open()
        #expect(source.pageCalls == 2)
        #expect(source.retitled == [["a", "b", "c", "d"]])
        #expect(vm.queue.current?.id == "d")
    }

    @Test func theDeepStartScanIsBoundedAndFallsBackToTheIndexHint() async {
        // `PlayerViewModel.kt:904-1031`, bounds `:1782-1785` (250 items / 3 s).
        let source = FakeQueueSource(pages: (0..<40).map { page in
            (ids: (0..<10).map { i in "v\(page * 10 + i)" }, next: page == 39 ? nil : "P\(page)")
        })
        let (vm, _) = makeModel(args: .init(videoId: "v0", playlistId: "PL", startIndex: 3,
                                            targetVideoId: "v390"),   // past the 250-item bound
                                source: source)
        await vm.open()
        #expect(vm.queue.items.count <= 250)
        #expect(vm.queue.current?.id == "v3")     // the startIndex hint
    }

    @Test func advanceResetsTheHoistedPosition() async {
        // CF-B1-8: currentTime is session-only (ruling 32), hoisted so a host rebuild can restore it.
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        vm.currentTime = 42
        await vm.playToEnd()
        #expect(vm.currentTime == 0)              // new video: starts at the beginning
    }

    @Test func advanceResetsThePerStreamOrientationAndZoomFlags() async {
        // B5 Task 3 fix round: `videoIsPortrait` is set from the OLD item's presentationSize; left
        // standing, a 9:16 -> 16:9 advance would keep a portrait-fullscreen layout on a landscape
        // video until the host's next observer tick. Unknown must read as landscape (doc comment).
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"), queue: ["a", "b"])
        await vm.open()
        vm.videoIsPortrait = true
        vm.videoZoomed = true
        await vm.playToEnd()
        #expect(vm.videoIsPortrait == false)
        #expect(vm.videoZoomed == false)
    }

    @Test func aPrefetchedVideoIsNotResolvedAgainOnTheNextAdvance() async {
        // I2 (B5 T2 review): a second `.prefetch` resolve of an already-warmed id is a cache hit
        // that still spends the per-video retry budget and the global prefetch lane. b->c->d:
        // `d` enters the window at b (targets c,d) and stays in it at c (targets d,e) -- once.
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                       queue: ["a", "b", "c", "d", "e", "f"])
        await vm.open()
        await vm.playToEnd()
        await vm.playToEnd()
        #expect(vm.args.videoId == "c")
        let pre = resolver.calls.filter { $0.kind == .prefetch }.map(\.videoId)
        #expect(pre == ["b", "c", "d", "e"])
    }

    /// B5 final review, IMPORTANT-1: `advance()` swaps `args` BEFORE its resolve lands. A SwiftUI
    /// pass in that window sees `args.videoId` = next while `state` is still the OLD `.ready`; a
    /// host keyed on `args` read that as "different video" and rebuilt the OLD url at 0 -- the
    /// outgoing video restarted, and the real resolved pass then resumed the next video off-zero.
    /// The host's key must be the video `state` describes, which only moves when a resolve lands.
    @Test(.timeLimit(.minutes(1))) func theHostKeyStaysOnTheOldVideoUntilTheAdvanceResolves() async {
        let resolver = RecordingResolver(.hls, holdsUntilReleased: true)
        let vm = PlayerViewModel(resolver: resolver, settings: makeSettings(safeMode: false),
                                 args: .init(videoId: "a", playlistId: "PL"),
                                 queueSource: FakeQueueSource(pages: [(ids: ["a", "b"], next: nil)]))
        resolver.release(); resolver.release()          // open(): a on .player, b on .prefetch
        await vm.open()
        #expect(vm.hostVideoId == "a")

        let advance = Task { await vm.playToEnd() }
        await resolver.waitUntilCalled(count: 3)        // b on .player, held
        #expect(vm.args.videoId == "b")
        #expect(vm.state.isPlayable)                    // still the OLD stream
        #expect(vm.hostVideoId == "a")                  // so the host must still key on it

        resolver.release()
        await advance.value
        #expect(vm.hostVideoId == "b")
    }

    @Test func aFailedQueueLoadNeverKillsThePlayingVideo() async {
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL"),
                                source: FakeQueueSource(pages: [], failFrom: 0))
        await vm.open()
        #expect(vm.state.isPlayable)
        #expect(vm.queue.items.isEmpty)
    }

    // MARK: - Owner issue 2: the playlist screen's rows seed the queue

    private func seed(_ ids: [String]) -> [ContentItem] {
        ids.map { ContentItem(video: VideoItem(id: $0, title: "T-\($0)", channelName: "Ch",
                                               durationSeconds: 120, thumbnailURL: nil)) }
    }

    @Test(.timeLimit(.minutes(1))) func aSeededQueueIsInPlaceBeforeTheResolveAndFetchesNoPage() async {
        let source = FakeQueueSource(pages: [], failFrom: 0)          // any page call fails
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL", targetVideoId: "a",
                                                   queueItems: seed(["a", "b", "c"])), source: source)
        resolver.hold("a")
        let opening = Task { await vm.open() }
        await resolver.waitUntilCalled(count: 1)
        #expect(vm.queue.upcoming.map(\.id) == ["b", "c"])           // while the resolve is held
        resolver.release(id: "a")
        await opening.value
        #expect(source.pageCalls == 0)
        #expect(vm.state.isPlayable)
    }

    /// §4 path 1: a `.task` cancelled mid-open must not leave Up Next empty.
    @Test(.timeLimit(.minutes(1))) func aCancelledOpenKeepsTheSeededQueue() async {
        let (vm, resolver) = makeModel(args: .init(videoId: "a", playlistId: "PL", targetVideoId: "a",
                                                   queueItems: seed(["a", "b", "c"])),
                                       source: FakeQueueSource(pages: [], failFrom: 0))
        resolver.hold("a")
        let opening = Task { await vm.open() }
        await resolver.waitUntilCalled(count: 1)
        opening.cancel()
        resolver.release(id: "a")
        await opening.value
        #expect(vm.queue.upcoming.map(\.id) == ["b", "c"])
    }

    @Test func aSeededQueuePagesOnFromThePassedToken() async {
        let source = FakeQueueSource(pages: [(ids: ["g", "h"], next: nil)])
        let (vm, _) = makeModel(args: .init(videoId: "e", playlistId: "PL", targetVideoId: "e",
                                            queueItems: seed(["a", "b", "c", "d", "e", "f"]),
                                            queueContinuation: "P2"), source: source)
        await vm.open()
        #expect(source.continuations == ["P2"])
        #expect(vm.queue.upcoming.map(\.id) == ["f", "g", "h"])
    }

    @Test func aSeededShufflePinsTheStartAndNeverPages() async {
        let source = FakeQueueSource(pages: [], failFrom: 0)
        let (vm, _) = makeModel(args: .init(videoId: "a", playlistId: "PL", shuffled: true,
                                            queueItems: seed(["a", "b", "c", "d", "e", "f"]),
                                            queueContinuation: "P2"), source: source)
        await vm.open()
        #expect(vm.queue.current?.id == "a")
        #expect(vm.queue.hasMorePages == false)
        #expect(source.pageCalls == 0)
    }

    // MARK: - Owner 2026-11-14: a channel's videos (or Shorts) as the queue

    private func channelArgs(_ id: String, rows: [String]?, continuation: String? = nil) -> PlayerArgs {
        var args = PlayerArgs(videoId: id, channelName: "Ch", channelId: "UC1")
        args.queueChannelId = "UC1"
        args.targetVideoId = id
        args.queueItems = rows.map(seed)
        args.queueContinuation = continuation
        return args
    }

    @Test func aChannelQueueListsTheVideosAfterTheTappedOne() async {
        let source = FakeQueueSource(pages: [], failFrom: 0)          // any page call fails
        let (vm, _) = makeModel(args: channelArgs("b", rows: ["a", "b", "c", "d"]), source: source)
        await vm.open()
        #expect(vm.queue.upcoming.map(\.id) == ["c", "d"])
        #expect(source.pageCalls == 0)
    }

    /// No producer opens a channel queue without rows (`ChannelDetailViewModel.playerArgs` seeds them); a guard for
    /// the shared `queueKey` fallback, which then fetches the channel as it does a playlist.
    @Test func aChannelQueueWithNoRowsFetchesTheChannel() async {
        let (vm, _) = makeModel(args: channelArgs("a", rows: nil), queue: ["a", "b", "c"])
        await vm.open()
        #expect(vm.queue.upcoming.map(\.id) == ["b", "c"])
    }

    /// The next video keeps the channel: its report's parent, the gate's channel hint, and the queue itself.
    @Test func aChannelAdvanceKeepsTheChannelForTheNextVideo() async {
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b", "c"]))
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "b")
        #expect(vm.args.queueChannelId == "UC1")
        #expect(vm.args.channelId == "UC1")
        #expect(vm.args.reportContext.parentType == .channel)
        #expect(vm.args.reportContext.parentId == "UC1")
        #expect(vm.queue.upcoming.map(\.id) == ["c"])
    }

    @Test func safeModeStopsAChannelQueuesAutoAdvanceAsAPlaylists() async {
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b"]), safeMode: true)
        await vm.open()
        await vm.playToEnd()
        #expect(vm.args.videoId == "a")
    }

    /// Up Next's last rows on screen page the channel now -- the advance alone pages only at <=5 left.
    @Test func upNextReachingItsLastRowsLoadsTheNextPage() async {
        let source = FakeQueueSource(pages: [(ids: ["k", "l"], next: nil)])
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"],
                                                  continuation: "P2"), source: source)
        await vm.open()
        #expect(source.pageCalls == 0)                               // 9 left: above the threshold
        await vm.loadMoreUpNext()
        #expect(source.continuations == ["P2"])
        #expect(vm.queue.upcoming.map(\.id).suffix(2) == ["k", "l"])
        await vm.loadMoreUpNext()                                    // exhausted: no further call
        #expect(source.pageCalls == 1)
    }

    /// The stale-report bug: after a swipe the Shorts kebab must report the Short on screen, with its channel parent.
    @Test func aShortsReportAfterASwipeTargetsTheShortOnScreen() async {
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b", "c"]))
        await vm.open()
        await vm.play(at: 1)                                         // a swipe up
        #expect(vm.args.shortsReportContext == ReportContext(targetType: .video, targetId: "b", parentType: .channel,
                                                             parentId: "UC1", contentSubType: .short))
    }

    /// Owner 2026-12-13: the Me feed's Shorts are one list across channels (`MeSignedInView.openShort`): a swipe lands
    /// on the next one with ITS channel -- the row, the avatar, the report's parent -- and nothing is ever paged.
    @Test func aMeShortsSwipeCarriesEachShortsOwnChannelAndPagesNothing() async {
        func row(_ id: String, _ channel: String) -> ContentItem {
            var item = ContentItem(video: VideoItem(id: id, title: "T-\(id)", thumbnailURL: nil), channelTitle: "Name-\(channel)")
            item.channelId = channel
            item.channelAvatarURL = URL(string: "https://example.com/\(channel).jpg")
            return item
        }
        let source = FakeQueueSource(pages: [], failFrom: 0)          // any page call fails
        var args = PlayerArgs(videoId: "a", channelName: "Name-UC1", channelId: "UC1")
        args.targetVideoId = "a"
        args.queueItems = [row("a", "UC1"), row("b", "UC2"), row("c", "UC1")]
        let (vm, _) = makeModel(args: args, source: source)
        await vm.open()
        #expect(ShortsScreen.canSwipe(vm, by: 1))

        await vm.swipe(by: 1)

        #expect(vm.args.videoId == "b")
        #expect(vm.args.channelId == "UC2")
        #expect(vm.args.channelName == "Name-UC2")
        #expect(vm.args.channelAvatarURL == URL(string: "https://example.com/UC2.jpg"))
        #expect(vm.args.shortsReportContext.parentId == "UC2")
        await vm.swipe(by: 1)
        #expect(vm.args.videoId == "c")
        #expect(!ShortsScreen.canSwipe(vm, by: 1))                  // the last Me Short: nothing after it
        #expect(source.pageCalls == 0)
    }

    @Test func aVerticalSwipeMovesOneShortAndNothingElseDoes() {
        #expect(ShortsSwipe.offset(CGSize(width: 0, height: -120)) == 1)      // up: the next, older Short
        #expect(ShortsSwipe.offset(CGSize(width: 0, height: 120)) == -1)      // down: the previous one
        #expect(ShortsSwipe.offset(CGSize(width: 4, height: -20)) == nil)     // a tap's jitter
        #expect(ShortsSwipe.offset(CGSize(width: -160, height: -100)) == nil) // mostly sideways: the scrubber, Back's edge swipe
    }

    /// Round 5 (owner: slide like YouTube): the stage follows the finger, damped where there is nothing to slide to.
    @Test func theStageFollowsTheFingerAndRubberBandsAtTheEnds() {
        #expect(ShortsSwipe.follow(CGSize(width: 0, height: -120)) { _ in true } == -120)     // up, a next Short: 1:1
        #expect(ShortsSwipe.follow(CGSize(width: 0, height: 120)) { $0 == 1 } == 30)          // down at the first: damped
        #expect(ShortsSwipe.follow(CGSize(width: 0, height: -120)) { $0 == -1 } == -30)       // up at the last: damped
        #expect(ShortsSwipe.follow(CGSize(width: -160, height: -100)) { _ in true } == 0)     // sideways never moves it
    }

    // MARK: - Review round (2026-11-14): paging and the superseded swipe

    /// P3: a swipe past the loaded end asks for the next page, and a failed page is not the end for good -- the user's
    /// swipe retries it once.
    @Test func aSwipePastTheLoadedEndRetriesTheFailedPageAndPlaysTheNextShort() async {
        let source = FakeQueueSource(pages: [(ids: [], next: nil), (ids: ["d", "e"], next: nil)], failAt: [0])
        let (vm, _) = makeModel(args: channelArgs("c", rows: ["a", "b", "c"], continuation: "P2"), source: source)
        await vm.open()                                              // its page fails: latched
        #expect(source.pageCalls == 1)
        #expect(vm.queueNeighbour(1) == nil)
        #expect(ShortsScreen.canSwipe(vm, by: 1))                    // the gesture and VoiceOver's next still offer it
        await vm.swipe(by: 1)
        #expect(source.pageCalls == 2)
        #expect(vm.args.videoId == "d")
        #expect(!ShortsScreen.canSwipe(vm, by: 2))                   // past "e", with no page left, nothing
    }

    /// Codex P2 (rounds 8 to 10): a remote Next/Previous (AirPods, lock screen) during the slide's 250 ms picks another
    /// Short first -- even after the slide's own task was queued -- and may pause it while it resolves. The slide's
    /// swipe is from the Short it started on, so it then does nothing: no second move from the newer pick's position,
    /// no clearing that Short's pause hold (it would start playing despite the Pause), and `done` still runs (the
    /// stage's spring-back).
    @Test(.timeLimit(.minutes(1))) func aSlideAfterANewerPickNeverMovesAgain() async {
        let (vm, _) = makeModel(args: channelArgs("b", rows: ["a", "b", "c"]))
        await vm.open()
        await vm.swipe(by: -1)                                       // the remote's Previous: b -> a
        #expect(vm.args.videoId == "a")
        vm.heldByOpen = true                                         // and its Pause, while a resolves

        await withCheckedContinuation { done in ShortsScreen.swipe(vm, by: 1, from: "b") { done.resume() } }

        #expect(vm.args.videoId == "a")
        #expect(vm.heldByOpen)
    }

    /// Owner 2026-11-15: a failed Up next page with more to come shows the lists' Retry footer (`ListFooter`), its
    /// spinner while the retry runs; the retry pages and the footer goes.
    @Test func aFailedUpNextPageOffersRetryUntilItPages() async {
        let source = FakeQueueSource(pages: [(ids: [], next: nil), (ids: ["d", "e"], next: nil)], failAt: [0])
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b", "c"], continuation: "P2"), source: source)
        await vm.open()                                              // its page fails
        #expect(source.pageCalls == 1)
        guard case .errorAppend(let key, _, _)? = PlayerScreen.upNextFooter(vm.queue, retrying: false) else {
            Issue.record("no Retry footer after a failed page"); return
        }
        #expect(key == "load_more_error")
        #expect(PlayerScreen.upNextFooter(vm.queue, retrying: true)?.isAppending == true)

        await vm.loadMoreUpNext()                                    // Retry
        #expect(vm.queue.upcoming.map(\.id) == ["b", "c", "d", "e"])
        #expect(PlayerScreen.upNextFooter(vm.queue, retrying: false) == nil)
    }

    /// On the last loaded video a failed page leaves nothing upcoming, and the section still shows (its header and the
    /// Retry footer): nothing else can page again.
    @Test func aFailedPageAfterTheLastVideoStillOffersRetry() async {
        let source = FakeQueueSource(pages: [(ids: [], next: nil), (ids: ["d"], next: nil)], failAt: [0])
        let (vm, _) = makeModel(args: channelArgs("c", rows: ["a", "b", "c"], continuation: "P2"), source: source)
        await vm.open()                                              // its page fails
        #expect(vm.queue.upcoming.isEmpty)
        #expect(PlayerScreen.showsUpNext(vm.queue, retrying: false))
        guard case .errorAppend? = PlayerScreen.upNextFooter(vm.queue, retrying: false) else {
            Issue.record("no Retry footer after a failed page on the last video"); return
        }
        await vm.loadMoreUpNext()                                    // Retry
        #expect(vm.queue.upcoming.map(\.id) == ["d"])
    }

    /// No next page, no footer: not for a failure, not for a retry.
    @Test func upNextHasNoFooterWithoutAnotherPage() async {
        let (vm, _) = makeModel(args: channelArgs("a", rows: ["a", "b", "c"]))
        await vm.open()
        #expect(PlayerScreen.upNextFooter(vm.queue, retrying: false) == nil)
        #expect(PlayerScreen.upNextFooter(vm.queue, retrying: true) == nil)
        #expect(PlayerScreen.showsUpNext(vm.queue, retrying: false))
        let (last, _) = makeModel(args: channelArgs("c", rows: ["a", "b", "c"]))
        await last.open()                                            // nothing upcoming, nothing to page: no section
        #expect(!PlayerScreen.showsUpNext(last.queue, retrying: false))
    }

    /// P3: one retry per user action, never a loop -- a source that keeps failing gets exactly one more call.
    @Test func loadMoreRetriesALatchedPageOnceAndNoMore() async {
        let source = FakeQueueSource(pages: [], failFrom: 0)
        let (vm, _) = makeModel(args: channelArgs("c", rows: ["a", "b", "c"], continuation: "P2"), source: source)
        await vm.open()
        #expect(source.pageCalls == 1)
        await vm.loadMoreUpNext()
        #expect(source.pageCalls == 2)
        await vm.playToEnd()                                         // an advance never retries a latched page
        #expect(source.pageCalls == 2)
    }

    /// P3: `play(at:)` pages before it prefetches, as `open()` does, so the prefetch window reaches the new page.
    @Test func aPickNearTheEndPagesBeforeItPrefetches() async {
        let source = FakeQueueSource(pages: [(ids: ["h", "i"], next: nil)])
        let (vm, resolver) = makeModel(args: channelArgs("a", rows: ["a", "b", "c", "d", "e", "f", "g"], continuation: "P2"),
                                       source: source)
        await vm.open()
        #expect(source.pageCalls == 0)                               // 6 left
        await vm.play(at: 5)                                         // f: 1 left, so it pages
        #expect(resolver.calls.contains { $0.videoId == "h" && $0.kind == .prefetch }, "the prefetch ran before the page")
    }

    /// P3: a pick a newer one superseded neither prefetches nor pages -- the newer pick owns both, after it lands.
    @Test(.timeLimit(.minutes(1))) func aSupersededPickNeitherPrefetchesNorPages() async {
        let (vm, resolver) = makeModel(args: channelArgs("a", rows: ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"]))
        await vm.open()                                              // a, then b and c prefetched
        resolver.hold("f")
        resolver.hold("b")
        let first = Task { await vm.play(at: 5) }                    // f, held
        await resolver.waitUntilCalled(count: 4)
        let second = Task { await vm.play(at: 1) }                   // b supersedes f, held
        await resolver.waitUntilCalled(count: 5)
        await first.value
        #expect(!resolver.calls.contains { $0.videoId == "d" && $0.kind == .prefetch },
                "the superseded pick prefetched b's neighbours before b landed")
        resolver.release(id: "b")
        await second.value
        #expect(vm.args.videoId == "b")
    }

    /// Round 3 P2: a swipe waiting on the next page is dropped when the user picked something else meanwhile -- the
    /// page landing must not play the forward swipe's neighbour of the newer pick.
    @Test(.timeLimit(.minutes(1))) func aSwipeWaitingOnAPageYieldsToANewerPick() async {
        let source = FakeQueueSource(pages: [(ids: [], next: nil), (ids: ["d", "e"], next: nil)], failAt: [0], gateFrom: 1)
        let (vm, resolver) = makeModel(args: channelArgs("c", rows: ["a", "b", "c"], continuation: "P2"), source: source)
        await vm.open()                                              // c; its page fails: latched
        let forward = Task { await vm.swipe(by: 1) }                 // past the end: retries the page, held
        await source.waitUntilPageCalled(count: 2)
        let back = Task { await vm.play(at: 1) }                     // the user goes back to b meanwhile
        await resolver.waitUntilCalled(count: 2)
        source.release()
        await forward.value
        await back.value
        #expect(vm.args.videoId == "b")
    }

    /// Round 5 (Cubic P2): swiping through Shorts at a human pace never shows a cooldown. 11 swipes in 55 s through the
    /// app's real limiter, prefetch included: prefetch stops at its reserve, the swipe's own resolve is never gated.
    @Test func elevenSwipesInAMinuteNeverCoolDown() async {
        let clock = FixedMonotonicClock(now: .seconds(0))
        let inner = RecordingResolver(.hls)
        let ids = (0..<15).map { "s\($0)" }
        let vm = PlayerViewModel(resolver: RateLimitedResolver(wrapping: inner, rateLimiter: ExtractionRateLimiter(),
                                                               clock: clock),
                                 settings: makeSettings(safeMode: false), args: channelArgs("s0", rows: ids),
                                 queueSource: FakeQueueSource(pages: []))
        await vm.open()
        for swipe in 1...11 {
            clock.now = .seconds(swipe * 5)
            await vm.swipe(by: 1)
            #expect(vm.args.videoId == "s\(swipe)")
            #expect(vm.state.isPlayable, "swipe \(swipe): \(vm.state)")
        }
        #expect(inner.calls.filter { $0.kind == .prefetch }.count == 7)   // the limiter still capped the speculation
    }
}
