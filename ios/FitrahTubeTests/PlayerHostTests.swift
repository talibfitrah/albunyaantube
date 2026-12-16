import AVFoundation
import AVKit
import Foundation
import InnerTubeKit
import Network
import SwiftUI
import Testing
@testable import FitrahTube

@Suite(.perTest)
struct PlayerHostTests {
    static func resolved(_ stream: ResolvedStream, userAgent: String = "TestUA") -> Resolved {
        Resolved(stream: stream, client: .visionos, userAgent: userAgent, resolvedAt: Date(), expiresAt: nil)
    }

    // MARK: - .ready builds a player carrying the resolved URL + User-Agent (plan constraint: the
    // resolved User-Agent MUST be set on the AVURLAsset)

    @Test func readyStateBuildsPlayerWithResolvedURL() throws {
        let url = URL(string: "https://127.0.0.1:9/stream.m3u8")!
        let resolved = Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []), userAgent: "FitrahTube/1.0")

        let player = PlayerHostView.player(for: .ready(resolved), replacing: nil)

        let asset = try #require(player?.currentItem?.asset as? AVURLAsset)
        #expect(asset.url == url)
    }

    /// Captions bug, cause 2: at its default (true) AVFoundation applies the system caption setting
    /// ("Closed Captions + SDH") to every item and selects YouTube's `DEFAULT=NO,AUTOSELECT=YES`
    /// subtitle rendition by itself. The flag lives on the `AVPlayer`, so the item a later
    /// `replaceCurrentItem` swaps in (Up Next, recovery) is covered by the same player.
    @Test func builtPlayerNeverAutoSelectsMediaFromTheSystemCaptionSetting() throws {
        let first = Self.resolved(.hls(url: URL(string: "https://127.0.0.1:9/a.m3u8")!, isLive: false,
                                       audioOnlyURL: nil, captionTracks: []))
        let next = Self.resolved(.hls(url: URL(string: "https://127.0.0.1:9/b.m3u8")!, isLive: false,
                                      audioOnlyURL: nil, captionTracks: []))

        let player = try #require(PlayerHostView.player(for: .ready(first), replacing: nil))
        #expect(player.appliesMediaSelectionCriteriaAutomatically == false)

        let advanced = PlayerHostView.player(for: .ready(next), replacing: player, continuesCurrentVideo: false)
        #expect(advanced === player)
        #expect(advanced?.appliesMediaSelectionCriteriaAutomatically == false)
    }

    @Test func readyStateAssetOptionsCarryTheResolvedUserAgent() {
        // `AVURLAsset` doesn't expose its `options` dictionary back out once built, so this asserts
        // the options `player(for:replacing:)` actually passes to `AVURLAsset(url:options:)` --
        // the only place the User-Agent value is inspectable.
        let options = PlayerHostView.assetOptions(userAgent: "FitrahTube/1.0")
        #expect(options[AVURLAssetHTTPUserAgentKey] as? String == "FitrahTube/1.0")
    }

    @Test func rung2ProgressiveStateAlsoBuildsAPlayer() throws {
        let url = URL(string: "https://127.0.0.1:9/a.mp4")!
        let resolved = Self.resolved(.progressive(url: url, label: "360p"))

        let player = PlayerHostView.player(for: .rung2Progressive(resolved), replacing: nil)

        let asset = try #require(player?.currentItem?.asset as? AVURLAsset)
        #expect(asset.url == url)
    }

    // MARK: - Non-playable states never build a player
    // Five plain functions, not `@Test(arguments:)` (`PlayerViewModelTests`'s pattern for
    // `ExtractionError`) -- `StreamState` isn't `Sendable` (Task 2's type, not this task's to touch)
    // and Swift Testing's `arguments:` needs its element type to cross that boundary.

    @Test func idleBuildsNoPlayer() {
        #expect(PlayerHostView.player(for: .idle, replacing: nil) == nil)
    }

    @Test func loadingBuildsNoPlayer() {
        #expect(PlayerHostView.player(for: .loading, replacing: nil) == nil)
    }

    @Test func contentUnavailableBuildsNoPlayer() {
        #expect(PlayerHostView.player(for: .contentUnavailable, replacing: nil) == nil)
    }

    @Test func errorBuildsNoPlayer() {
        #expect(PlayerHostView.player(for: .error(messageKey: "player_error_message"), replacing: nil) == nil)
    }

    @Test func cooldownBuildsNoPlayer() {
        #expect(PlayerHostView.player(for: .cooldown(until: Date()), replacing: nil) == nil)
    }

    // MARK: - Ruling 32: session-only resume -- replacing an existing player for the SAME URL keeps it

    @Test func sameURLReusesTheExistingPlayerInstance() {
        let url = URL(string: "https://127.0.0.1:9/stream.m3u8")!
        let resolved = Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let first = PlayerHostView.player(for: .ready(resolved), replacing: nil)

        let second = PlayerHostView.player(for: .ready(resolved), replacing: first)

        #expect(second === first)
    }

    /// I7 (B1 final review): a same-URL re-resolve after the item FAILED must not hand the dead
    /// item back -- an `AVPlayerItem` whose status is `.failed` never recovers, so reusing it
    /// freezes the player on a retry that looks like it did something.
    @Test func sameURLDoesNotReuseAPlayerWhoseItemFailed() async throws {
        // A local file that doesn't exist fails deterministically (and fast) once the player
        // tries to load it -- the only way to get a real `.failed` item in a unit target.
        let url = URL(fileURLWithPath: "/nonexistent/fitrah-failed-item.mp4")
        let resolved = Self.resolved(.progressive(url: url, label: "360p"))
        let first = try #require(PlayerHostView.player(for: .rung2Progressive(resolved), replacing: nil))
        let failedItem = try #require(first.currentItem)
        var waited = 0
        while failedItem.status != .failed, waited < 100 {
            try await Task.sleep(for: .milliseconds(50))
            waited += 1
        }
        #expect(failedItem.status == .failed)

        let second = PlayerHostView.player(for: .rung2Progressive(resolved), replacing: first)

        #expect(second === first) // same AVPlayer -- only the dead ITEM must be replaced
        #expect(second?.currentItem !== failedItem)
    }

    // MARK: - A state update to a DIFFERENT URL replaces the item, carrying `currentTime` over

    /// B5 Task 4 finding: an advance (or Up Next tap) to a video whose stream URL equals the
    /// current one handed the ENDED item back untouched -- no restart, no second end-of-item, so
    /// the queue silently stalled one short of `.queueEnded`. Same URL only ever happens with the
    /// fixture resolver today, but the rule is the right one regardless: `continuesCurrentVideo`
    /// already says "this is a different video", and a different video is never the same item.
    @Test func aDifferentVideoNeverReusesTheItemEvenOnTheSameURL() throws {
        let url = URL(string: "https://127.0.0.1:9/stream.m3u8")!
        let resolved = Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let player = try #require(PlayerHostView.player(for: .ready(resolved), replacing: nil))
        let firstItem = try #require(player.currentItem)
        // An ended item leaves the player `.paused` (actionAtItemEnd). I5's "never resume a stream
        // the user paused" is about the SAME video; a different one must always start.
        player.pause()

        let advanced = PlayerHostView.player(for: .ready(resolved), replacing: player, continuesCurrentVideo: false)

        #expect(advanced === player)
        #expect(advanced?.currentItem !== firstItem)
        #expect(advanced?.timeControlStatus != .paused, "the advanced-to video must play")
    }

    @Test func differentURLReplacesTheItemOnTheSamePlayer() throws {
        let firstURL = URL(string: "https://127.0.0.1:9/a.m3u8")!
        let secondURL = URL(string: "https://127.0.0.1:9/b.m3u8")!
        let first = Self.resolved(.hls(url: firstURL, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let second = Self.resolved(.hls(url: secondURL, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let player = PlayerHostView.player(for: .ready(first), replacing: nil)

        let updated = PlayerHostView.player(for: .ready(second), replacing: player)

        #expect(updated === player) // same AVPlayer instance, new item swapped in
        let asset = try #require(updated?.currentItem?.asset as? AVURLAsset)
        #expect(asset.url == secondURL)
    }

    // MARK: - Mid-play recovery keeps the position (playback hardening, spec §4.4)
    // The clock waits below are negated (`!(x >= 1)`, `!(abs(...) <= tol)`): AVFoundation's clock can read an invalid
    // time (NaN) around an item swap, and a NaN compares false, so `where x < 1` / `where abs(...) > tol` took it as
    // "landed" and spun out the rest of the budget without sleeping. NaN now means "not yet"; the asserts are unchanged.

    /// A re-resolve after an expired URL (403/410) hands the host a fresh URL for the SAME video: the
    /// item is rebuilt on the same player and seeked to where the dead one was. Characterization pin --
    /// the builder already does this, and recovery now depends on it.
    @Test(.timeLimit(.minutes(1))) func aMidPlayReResolveRebuildsTheItemAtTheSamePosition() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        // The same file under a different URL string -- what a fresh googlevideo URL is to the host.
        let fresh = try #require(URL(string: url.deletingLastPathComponent().absoluteString + "./" + url.lastPathComponent))
        let player = try #require(PlayerHostView.player(
            for: .rung2Progressive(Self.resolved(.progressive(url: url, label: "360p"))), replacing: nil))
        for _ in 0..<300 where !(player.currentTime().seconds >= 1) { try await Task.sleep(for: .milliseconds(10)) }
        player.pause()
        let position = player.currentTime().seconds
        #expect(position >= 1)
        let deadItem = player.currentItem

        let rebuilt = PlayerHostView.player(
            for: .rung2Progressive(Self.resolved(.progressive(url: fresh, label: "360p"))), replacing: player)

        #expect(rebuilt === player)
        #expect(rebuilt?.currentItem !== deadItem)
        for _ in 0..<300 where !(abs(player.currentTime().seconds - position) <= 0.1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(player.currentTime().seconds - position) <= 0.1)
    }

    /// Owner report 2026-11-02, issue 2: a lower quality pick on the SAME url must not hand the item back -- its buffer
    /// still holds the higher rendition (`QualityOption.needsFreshItem`). The item is rebuilt on the same player at the
    /// same position, exactly as a re-resolve's is.
    @Test(.timeLimit(.minutes(1))) func aFreshItemRequestRebuildsTheSameURLAtTheSamePosition() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        for _ in 0..<300 where !(player.currentTime().seconds >= 1) { try await Task.sleep(for: .milliseconds(10)) }
        player.pause()
        let position = player.currentTime().seconds
        #expect(position >= 1)
        let oldItem = player.currentItem

        let rebuilt = PlayerHostView.player(for: state, replacing: player, freshItem: true)

        #expect(rebuilt === player)
        #expect(rebuilt?.currentItem !== oldItem)
        // Review of a2c737ba: the SAME asset, as `HDStager.handOver` does -- no new master, playlist or `sidx` request.
        #expect(rebuilt?.currentItem?.asset === oldItem?.asset)
        for _ in 0..<300 where !(abs(player.currentTime().seconds - position) <= 0.1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(player.currentTime().seconds - position) <= 0.1)
        #expect(player.timeControlStatus == .paused, "a paused player stays paused (I5)")
    }

    /// Codex review: two lower picks in a row (1080p -> 720p -> 480p within a second). The first rebuild's exact seek has
    /// not landed when the second rebuild reads the position, and the new item's clock reads 0 until it does: the second
    /// rebuild must carry the first one's target, not restart the video.
    @Test(.timeLimit(.minutes(1))) func aSecondFreshItemRequestBeforeTheFirstSeekLandsKeepsThePosition() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        for _ in 0..<300 where !(player.currentTime().seconds >= 1) { try await Task.sleep(for: .milliseconds(10)) }
        player.pause()
        let position = player.currentTime().seconds
        #expect(position >= 1)

        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)
        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)

        for _ in 0..<300 where !(abs(player.currentTime().seconds - position) <= 0.1) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(abs(player.currentTime().seconds - position) <= 0.1)
    }

    /// Codex review of the fix: an item that fails before its seek lands never reached the target, and recovery's
    /// replacement reads its position from it -- the target stays, or the video restarts at 0 (measured: the seek's
    /// completion never runs for it; `LandingItem` keeps a failed item's target either way).
    @Test(.timeLimit(.minutes(1))) func aFailedItemKeepsItsLandingTarget() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        let player = AVPlayer(playerItem: LandingItem(url: missing))
        PlayerHostView.seek(player, to: 30, exact: true)
        for _ in 0..<300 where player.currentItem?.status != .failed { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))   // the completion's main-actor hop
        #expect(player.currentItem?.status == .failed)
        #expect(PlayerHostView.position(of: player) == 30)
    }

    /// A seek of the user's own (AVKit's scrubber) during the landing window supersedes the landing target.
    @Test(.timeLimit(.minutes(1))) func aLaterSeekSupersedesTheLandingTarget() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        for _ in 0..<300 where !(player.currentTime().seconds >= 1) { try await Task.sleep(for: .milliseconds(10)) }
        player.pause()
        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)
        #expect(PlayerHostView.position(of: player) >= 1, "the rebuild left a landing target")
        player.seek(to: CMTime(seconds: 0.3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        for _ in 0..<300 where !(abs(player.currentTime().seconds - 0.3) <= 0.05) { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(PlayerHostView.position(of: player) - 0.3) <= 0.05)
    }

    /// A lower pick, then a scrub, then another replacement before the scrub lands: the replacement resumes at the scrub.
    /// AVKit's scrubber seeks with exactly this call (probed on the iOS 18.6 and 26.2 timelines: `AVPlayer.seek(to:
    /// toleranceBefore:toleranceAfter:completionHandler:)`). Every read from the scrub to its landing is the scrub target,
    /// never the cut-off pick's target nor the swapped-in item's 0 clock.
    @Test(.timeLimit(.minutes(1))) func aReplacementBeforeAScrubLandsResumesAtTheScrub() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        for _ in 0..<300 where !(player.currentTime().seconds >= 1) { try await Task.sleep(for: .milliseconds(10)) }
        player.pause()
        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)
        #expect(PlayerHostView.position(of: player) >= 1, "the pick left a landing target")

        player.seek(to: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        var reads = [PlayerHostView.position(of: player)]
        for _ in 0..<300 where !(abs(player.currentTime().seconds - 0.4) <= 0.05) {
            try await Task.sleep(for: .milliseconds(1))
            reads.append(PlayerHostView.position(of: player))
        }
        #expect(reads.allSatisfy { abs($0 - 0.4) <= 0.05 }, "reads during the scrub's landing: \(reads)")
        #expect(abs(player.currentTime().seconds - 0.4) <= 0.05, "the scrub landed")
        let landed = try #require(player.currentItem as? LandingItem)
        for _ in 0..<300 where landed.landingTarget != nil { try await Task.sleep(for: .milliseconds(1)) }
        #expect(landed.landingTarget == nil, "a landed seek hands the position back to the clock")

        // The bug's sequence end to end: pick, scrub, a second replacement inside the scrub's landing window.
        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)
        player.seek(to: CMTime(seconds: 0.7, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        _ = PlayerHostView.player(for: state, replacing: player, freshItem: true)
        for _ in 0..<300 where !(abs(player.currentTime().seconds - 0.7) <= 0.05) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(abs(player.currentTime().seconds - 0.7) <= 0.05)
    }

    /// The app's other seeks (double tap, lock screen, Shorts scrubber, the Cast hand-back) use the shorter `AVPlayer`
    /// forms. Each one's target is the position from the call on, before it lands.
    @Test func everyCMTimeSeekFormRecordsItsTarget() throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let player = AVPlayer(playerItem: LandingItem(url: url))
        player.seek(to: CMTime(seconds: 0.4, preferredTimescale: 600))
        #expect(PlayerHostView.position(of: player) == 0.4)
        player.seek(to: CMTime(seconds: 0.6, preferredTimescale: 600), completionHandler: { _ in })
        #expect(PlayerHostView.position(of: player) == 0.6)
        player.seek(to: CMTime(seconds: 0.8, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(PlayerHostView.position(of: player) == 0.8)
    }

    /// Re-review of the fix: a rebuild never reuses the asset of the item recovery just reported failed (M4: never handed
    /// back, whatever its status says).
    @Test(.timeLimit(.minutes(1))) func aFreshItemRequestNeverReusesTheFailedItemsAsset() throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        player.pause()
        let failed = player.currentItem
        let rebuilt = PlayerHostView.player(for: state, replacing: player, failedItem: failed, freshItem: true)
        #expect(rebuilt?.currentItem?.asset !== failed?.asset)
    }

    /// Review of a2c737ba: a live stream keeps its item on a lower pick. A replacement live item starts at the live edge
    /// (`resumePosition`), so a viewer behind live would lose their place; the lower cap binds the next segments anyway.
    @Test(.timeLimit(.minutes(1))) func aFreshItemRequestOnALiveStreamKeepsTheItem() throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.ready(Resolved(stream: .hls(url: url, isLive: true, audioOnlyURL: nil, captionTracks: []),
                                               client: .visionos, userAgent: "TestUA", resolvedAt: Date(), expiresAt: nil,
                                               isLiveNow: true))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        player.pause()
        let item = player.currentItem
        #expect(PlayerHostView.player(for: state, replacing: player, freshItem: true)?.currentItem === item)
    }

    // MARK: - Recovery chain at the host (Task 7: resume intent; fix round 2: the wall-clock sampler)

    /// Task 7 fix round 1 (review N1): `lastPlayingAt` is per player and only the periodic sampler
    /// stamped it. Recovery played rung 2's replacement, which then failed more than 3 s after rung
    /// 1's last stamp with no tick in between (it never produced a frame), so `shouldResume` read
    /// the stale stamp as "the user had paused" and the third attempt stayed paused. The two
    /// failures are posted by hand inside one main-actor turn, so no tick can refresh the stamp;
    /// `.playbackError` vs `.failedBeforeFirstFrame` is the same answer in `shouldResume`.
    @Test(.timeLimit(.minutes(1))) func aResumedReplacementThatFailsLateStillResumesTheNextAttempt() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }

        // Rung 1 dies under the user (stamp fresh -> resume), and the failure pauses the player.
        Self.postFailure(on: player)
        player.pause()
        try await Task.sleep(for: .milliseconds(3300))     // past `resumeWindow`; paused, so no stamps

        // Rung 2's replacement: resumed by `observe`, then fails before any tick, and pauses.
        try Self.swap(player, to: Self.unanswered, coordinator, model)
        #expect(player.timeControlStatus != .paused, "recovery's replacement must play")
        Self.postFailure(on: player)
        player.pause()

        // The third attempt: the user never paused, so it must play.
        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)
        #expect(player.timeControlStatus != .paused, "the third attempt stayed paused")
    }

    /// Fix round 2 (review I1): the periodic time observer runs on the ITEM's timeline, which stops
    /// while AVPlayer waits for data, so it stamped nothing during a stall although the player never
    /// stopped wanting to play. Here rung 2's replacement waits on a localhost server that never
    /// sends a sample (`waitingServer`); after 4 s of that, its failure must still resume the next attempt.
    @Test(.timeLimit(.minutes(1))) func aFailureAfterFourSecondsOfWaitingStillResumesTheNextAttempt() async throws {
        let server = try Self.waitingServer()
        await server.start()
        defer { server.stop() }
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }

        try await Self.swapToStall(player, server, coordinator, model)
        let floor = coordinator.errorLogFloor
        try await Task.sleep(for: .seconds(4))
        #expect(player.timeControlStatus == .waitingToPlayAtSpecifiedRate, "not a real wait")
        // Fix round 3 (N2): waiting is not playing -- an error logged during the wait is this
        // incident's and must stay readable, so the floor does not move.
        #expect(coordinator.errorLogFloor == floor, "a wait moved the error-log floor")
        Self.postFailure(on: player)
        player.pause()

        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)
        #expect(player.timeControlStatus != .paused, "a failure after a long wait left the next attempt paused")
    }

    /// Fix round 4 (re-review Minor 2): a stall never pauses the player, so `fire` carries no resume
    /// intent (`shouldResume(.stall) == false`) and the stall's replacement plays only because the
    /// swap keeps a WAITING player wanting to play. Measured in this round: AVPlayer keeps `rate` 1
    /// across `replaceCurrentItem`, so tightening the builder's `wasPlaying` to `== .playing` alone
    /// changes nothing, but anything in the swap that pauses a waiting player (e.g. that plus an
    /// `else { pause() }`) fails here and nowhere else. The 6 s watchdog is not waited out; the swap
    /// is made from the state it fires in (waiting, no resume flag).
    @Test(.timeLimit(.minutes(1))) func aStallReplacementOnAWaitingPlayerPlays() async throws {
        let server = try Self.waitingServer()
        await server.start()
        defer { server.stop() }
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }

        try await Self.swapToStall(player, server, coordinator, model)
        try #require(player.timeControlStatus == .waitingToPlayAtSpecifiedRate, "not a real wait")

        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)   // no pause: the stall's replacement
        #expect(player.timeControlStatus != .paused, "a waiting player's stall replacement was built paused")
    }

    /// F4: returning from PiP brings the player back expanded (`PlayerScreen` forwards `Router.expandPlayer`) before AVKit's
    /// completion, so a minimized player does not restore as a mini window.
    @Test func returningFromPiPExpandsThePlayerFirst() {
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        defer { coordinator.stopMonitoring() }
        var events: [String] = []
        coordinator.onPiPRestore = { events.append("expand") }
        coordinator.playerViewController(AVPlayerViewController(),
                                         restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: {
                                             events.append("restored \($0)")
                                         })
        #expect(events == ["expand", "restored true"])
    }

    /// 1.0.4 I7 (Cubic B5, stage 5 F8): a failure while the network is down says nothing about the
    /// rung, yet a first-frame failure stepped down at once -- a demotion sticky for the session, so a
    /// brief drop between resolve and load kept the video at 360p. Offline, recovery waits instead;
    /// back online it fetches a fresh URL from the same rung and demotes nothing.
    @Test(.timeLimit(.minutes(1))) func aFailureWhileOfflineWaitsForTheNetworkThenRetriesTheSameRung() async throws {
        let resolver = RecordingResolver(.hls)
        let model = PlayerViewModel(resolver: resolver, settings: Self.settings(), args: PlayerArgs(videoId: "fixture-1"))
        await model.open()
        try #require(resolver.calls.count == 1)
        let player = try #require(PlayerHostView.player(for: Self.progressive(Self.unanswered), replacing: nil))
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.isOnline = { false }
        coordinator.lastVideoId = "fixture-1"
        let item = try #require(player.currentItem)
        coordinator.observe(item: item, player: player, model: model, isLive: false, playToEnd: .none)
        defer { coordinator.stopObserving(); player.pause() }

        let deadline = ContinuousClock.now + .seconds(10)   // the discard port refuses: no first frame
        while coordinator.failedItem !== item, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(coordinator.failedItem === item, "the item never failed")
        try await Task.sleep(for: .milliseconds(300))        // room for a recovery that would start
        #expect(resolver.calls.count == 1, "recovery re-resolved while offline")
        #expect(resolver.demotions.isEmpty, "an outage demoted the rung")

        coordinator.isOnline = { true }
        // The path monitor's REAL handler (round 3, m3), so the hook itself is pinned, not just
        // `networkChanged`: without it a parked failure waits forever on a dead item.
        coordinator.monitor.pathUpdateHandler?(coordinator.monitor.currentPath)
        await resolver.waitUntilCalled(count: 2)
        #expect(resolver.calls.last?.forceRefresh == true)
        #expect(resolver.calls.last?.kind == .autoRecovery)
        #expect(resolver.demotions.isEmpty, "the outage's failure stepped down once the network was back")
        coordinator.monitor.pathUpdateHandler?(coordinator.monitor.currentPath)   // spent: runs nothing
        try await Task.sleep(for: .milliseconds(300))
        #expect(resolver.calls.count == 2)
    }

    /// Stage 6 I-M1 (re-review N2): a failure parks only while the shell shows its offline banner, i.e. exactly when
    /// `NetworkMonitor.isOnline(for:)` says offline. Runs the coordinator's REAL default `isOnline`, so reverting its
    /// predicate (`== .satisfied`) parks `.requiresConnection` with no banner on screen and this fails.
    @Test(.timeLimit(.minutes(1)), arguments: [NWPath.Status.satisfied, .requiresConnection, .unsatisfied])
    func aFailureParksExactlyWhenTheShellShowsTheOfflineBanner(_ status: NWPath.Status) async throws {
        let resolver = RecordingResolver(.hls)
        let model = PlayerViewModel(resolver: resolver, settings: Self.settings(), args: PlayerArgs(videoId: "fixture-1"))
        await model.open()
        try #require(resolver.calls.count == 1)
        let player = try #require(PlayerHostView.player(for: Self.progressive(Self.unanswered), replacing: nil))
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.pathStatus = { status }
        coordinator.lastVideoId = "fixture-1"
        let item = try #require(player.currentItem)
        coordinator.observe(item: item, player: player, model: model, isLive: false, playToEnd: .none)
        defer { coordinator.stopObserving(); player.pause() }
        let deadline = ContinuousClock.now + .seconds(10)
        while coordinator.failedItem !== item, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(coordinator.failedItem === item, "the item never failed")
        if NetworkMonitor.isOnline(for: status) {
            await resolver.waitUntilCalled(count: 2)    // the banner is down, so recovery runs
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(resolver.calls.count == 1, "recovery ran with the offline banner showing")
        }
    }

    /// Stage 9 Cubic r3 P2 (I-C9b): `makeUIViewController` attaches the background controller BEFORE the recovery
    /// observers hand the coordinator its model, so the seed's "an advance is in flight counts as playing" read nil.
    @Test(.timeLimit(.minutes(1))) func aFreshCoordinatorSeesAnAdvanceInFlightBeforeItObservesAnything() async throws {
        let resolver = RecordingResolver(.hls)
        let settings = Self.settings()
        settings.safeMode = false                       // Safe Mode disables auto-advance
        let model = PlayerViewModel(resolver: resolver, settings: settings,
                                    args: PlayerArgs(videoId: "a", playlistId: "PL"),
                                    queueSource: FakeQueueSource(pages: [(ids: ["a", "b"], next: nil)]))
        await model.open()
        resolver.hold("b")
        let advancing = Task { await model.playToEnd() }
        for _ in 0..<500 where !model.isAdvancing { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isAdvancing)
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.adopt(model)
        #expect(coordinator.background.resumeIntentPending?() == true)
        resolver.release(id: "b")
        await advancing.value
    }

    /// 1.0.4 round 5 (re-review N1, test c): the auto-advance end had no "still the current item"
    /// guard (its failed-to-end sibling has one). An end AVFoundation delivers for the OLD item after
    /// the swap (queued on main before the observer went) must not advance a second time; the current
    /// item's end still does.
    @Test(.timeLimit(.minutes(1))) func aLateEndFromTheOldItemDoesNotAdvance() async throws {
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: Self.settings(),
                                    args: PlayerArgs(videoId: "fixture-1"))
        let player = try #require(PlayerHostView.player(for: Self.progressive(try Self.fixtureURL()), replacing: nil))
        defer { player.pause() }
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        let old = try #require(player.currentItem)
        coordinator.observe(item: old, player: player, model: model, isLive: false, playToEnd: .advance)
        defer { coordinator.stopObserving() }
        _ = PlayerHostView.player(for: Self.progressive(Self.unanswered), replacing: player, continuesCurrentVideo: false)
        let current = try #require(player.currentItem)
        coordinator.observe(item: current, player: player, model: model, isLive: false, playToEnd: .advance)

        coordinator.itemEnded(old)                       // the late end the observer's block delivers
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.playToEndCalls == 0, "a late end from the old item advanced")
        coordinator.itemEnded(current)                   // the current item's own end still advances
        let deadline = ContinuousClock.now + .seconds(10)
        while model.playToEndCalls == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.playToEndCalls == 1)
    }

    /// 1.0.4 round 3 (review m6): the live rig's probe says whether the open is the saved file, so
    /// "no Save button" can no longer pass for a streaming open whose Save is hidden.
    @Test func theRouteProbeSaysWhetherTheOpenIsTheSavedFile() {
        var args = PlayerArgs(videoId: "fixture-1")
        args.offlineItemId = "row-1"
        let saved = PlayerViewModel(resolver: RecordingResolver(.hls), settings: Self.settings(), args: args)
        let streaming = PlayerViewModel(resolver: RecordingResolver(.hls), settings: Self.settings(),
                                        args: PlayerArgs(videoId: "fixture-1"))
        let cast = AppContainer.sharedFake.castController
        #expect(AirPlayRouteProbe.ProbeView(model: saved, cast: cast).accessibilityValue?.contains("offline=true") == true)
        #expect(AirPlayRouteProbe.ProbeView(model: streaming, cast: cast).accessibilityValue?.contains("offline=false") == true)
    }

    /// Fix round 2 (pre-existing P1, same cause as I1): the stall watchdog was fed by the same
    /// item-timeline observer, so a REAL stall never fired `.stall` and recovery waited for
    /// AVFoundation's own timeout. The server hands AVPlayer the clip's metadata (`.readyToPlay`,
    /// the watchdog armed) and then never one sample byte: a wait whose buffer never grows.
    /// Fix round 3 (re-review Minor A), same stall, no second 8 s wait: a stall never pauses the
    /// player, so its replacement must follow the player's LIVE state -- a pause made while the
    /// re-resolve is out (the user, headphones pulled) holds.
    @Test(.timeLimit(.minutes(1))) func aRealStallFiresTheWatchdogAndAPauseDuringItsReResolveHolds() async throws {
        let clip = try Self.moovFirstFixture()
        let server = try StallingServer(body: clip.body, withheldFrom: clip.mediaStart)
        await server.start()
        defer { server.stop() }
        let resolver = RecordingResolver(.hls)
        let model = PlayerViewModel(resolver: resolver, settings: Self.settings(), args: PlayerArgs(videoId: "fixture-1"))
        await model.open()           // a resolved state, so the stall reaches the budget machine
        let player = try #require(PlayerHostView.player(for: Self.progressive(server.url), replacing: nil))
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.isOnline = { true }   // the server is localhost: the machine's own network is moot (N2)
        coordinator.observe(item: try #require(player.currentItem), player: player, model: model,
                            isLive: false, playToEnd: .none)
        defer { coordinator.stopObserving(); player.pause() }

        // 6 s of stall (`vodStallThreshold`) plus the first ticks of a 1 s main-thread timer, which
        // a loaded machine starves: a 30 s deadline on the call itself, inside the 1 min limit.
        let deadline = ContinuousClock.now + .seconds(30)
        while !resolver.calls.contains(where: { $0.kind == .autoRecovery }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(player.currentItem?.status == .readyToPlay)
        #expect(player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        #expect(resolver.calls.contains { $0.kind == .autoRecovery }, "a real stall never fired the watchdog")

        player.pause()                                     // during the stall's re-resolve
        try Self.swap(player, to: Self.unanswered, coordinator, model)
        #expect(player.timeControlStatus == .paused, "the stall's replacement overrode a pause")
    }

    /// Final review I1: a new video the BUILDER starts (an auto-advance: `continuesCurrentVideo:
    /// false` on the reused coordinator) was not stamped until the sampler's first tick a second
    /// later. A rung-1 failure inside that second read the previous video's stamp -- more than 3 s
    /// old, since that video had ended and paused -- and the step-down's replacement stayed paused.
    @Test(.timeLimit(.minutes(1))) func aFailureInTheFirstSecondAfterAnAdvanceStillResumes() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        player.pause()                                     // the previous video ended
        try await Task.sleep(for: .milliseconds(3300))

        // The advance: the builder starts the next video on the same player, before any tick.
        _ = PlayerHostView.player(for: Self.progressive(Self.unanswered), replacing: player,
                                  continuesCurrentVideo: false)
        coordinator.observe(item: try #require(player.currentItem), player: player, model: model,
                            isLive: false, playToEnd: .none)
        #expect(player.timeControlStatus != .paused, "the builder starts a different video")
        Self.postFailure(on: player)                       // rung 1 dies inside its first second
        player.pause()

        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)
        #expect(player.timeControlStatus != .paused, "the step-down's replacement stayed paused")
    }

    /// Final review M4 (pre-existing I7; new evidence in spec §3 and the 2026-10-15 probe): an item
    /// that failed to play to end STAYS `.readyToPlay`, so the reuse guard handed a same-URL
    /// re-resolve -- every offline open resolves the same `file://` URL -- the dead item back: a
    /// paused player, no error, no Retry. The coordinator names the item recovery fired for, and the
    /// builder never reuses it.
    @Test(.timeLimit(.minutes(1))) func aSameURLReResolveAfterAFailureToPlayToEndBuildsANewItem() async throws {
        let (_, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        let dead = try #require(player.currentItem)
        Self.postFailure(on: player)
        #expect(dead.status == .readyToPlay, "the status alone cannot tell")

        let rebuilt = PlayerHostView.player(for: Self.progressive(try Self.fixtureURL()), replacing: player,
                                            failedItem: coordinator.failedItem)

        #expect(rebuilt === player)
        #expect(player.currentItem !== dead, "the dead item was handed back")
    }

    /// Review M1 (I5 at the host): a failure while the USER had paused, long after the last time the
    /// player wanted to play, must not start playback on the replacement.
    @Test(.timeLimit(.minutes(1))) func aFailureWhileTheUserPausedLeavesTheReplacementPaused() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        player.pause()                                     // the user
        try await Task.sleep(for: .milliseconds(3300))
        Self.postFailure(on: player)

        try Self.swap(player, to: Self.unanswered, coordinator, model)
        #expect(player.timeControlStatus == .paused, "recovery resumed a video the user had paused")
    }

    /// Cubic A6: a failure has already paused the player, so a pause made while its re-resolve is out
    /// (headphones unplugged, the remote pause) changed nothing the swap could read, and `fire`'s
    /// resume intent played the replacement through the speaker. The pause reaches the host through
    /// the production policy handler and drops the intent: what a stall gets from the live player
    /// state. (End to end from the notification: `BackgroundPlaybackControllerTests`, fix r4.)
    @Test(.timeLimit(.minutes(1))) func aPolicyPauseDuringAFailuresReResolveKeepsTheReplacementPaused() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        Self.postFailure(on: player)                       // dies under the user -> resume intent
        player.pause()                                     // what the failure does to the player

        PlayerHostView.policyHandler(coordinator: coordinator)(.pause)

        try Self.swap(player, to: Self.unanswered, coordinator, model)
        #expect(player.timeControlStatus == .paused, "the failure's replacement overrode a pause")
    }

    /// Review M1: the resume intent is spent by the ONE replacement it was for. A later same-player
    /// swap (the audio-only toggle) after the user paused stays paused.
    @Test(.timeLimit(.minutes(1))) func theResumeIntentIsSpentByTheFirstReplacement() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        Self.postFailure(on: player)                       // dies under the user -> resume
        player.pause()
        try Self.swap(player, to: Self.unanswered, coordinator, model)
        #expect(player.timeControlStatus != .paused, "recovery's replacement must play")

        player.pause()                                     // the user
        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)
        #expect(player.timeControlStatus == .paused, "a spent resume intent played a later swap")
    }

    /// A URL nothing answers on (the discard port): an item that never produces a frame.
    static let unanswered = URL(string: "https://127.0.0.1:9/replacement.m3u8")!

    private static func fixtureURL() throws -> URL {
        try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
    }

    private static func progressive(_ url: URL) -> StreamState {
        .rung2Progressive(resolved(.progressive(url: url, label: "360p")))
    }

    private static func settings() -> UserDefaultsSettingsStore {
        UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "PlayerHostTests.\(UUID().uuidString)")!)
    }

    /// The bundled clip on a real coordinator, playing, and sampled at least once while it played.
    /// Fix round 3 (re-review Minor B): polls for the stamps themselves instead of sleeping and hoping
    /// the timer had ticked -- a nil `lastPlayingAt` reads as "resume" and would let the N1 mutation
    /// survive.
    static func playingHarness() async throws
        -> (model: PlayerViewModel, player: AVPlayer, coordinator: PlayerHostView.Coordinator) {
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: settings(),
                                    args: PlayerArgs(videoId: "fixture-1"))
        let player = try #require(PlayerHostView.player(for: progressive(try fixtureURL()), replacing: nil))
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.lastVideoId = "fixture-1"
        coordinator.observe(item: try #require(player.currentItem), player: player, model: model,
                            isLive: false, playToEnd: .none)
        // Stage 7 r2: the clip is 2 s and the sampler ticks once a second on the main run loop. On a
        // loaded machine (load 65+, round 1) the clip played out before any tick saw `.playing`: no
        // error-log floor, the player paused at its end, five tests red. Rewind and play again
        // until a tick has seen it playing, on a 10 s deadline rather than a count of polls. Exit
        // only while it still plays (close R2-3): the clip could end between the last tick and the
        // check below, which would then fail on a starved main thread.
        let deadline = ContinuousClock.now + .seconds(10)
        while coordinator.lastPlayingAt == nil || coordinator.errorLogFloor == nil
                || player.timeControlStatus == .paused, ContinuousClock.now < deadline {
            if player.timeControlStatus == .paused, player.currentItem?.status == .readyToPlay {
                await player.seek(to: .zero)
                player.play()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(coordinator.lastPlayingAt != nil, "the wall-clock sampler never stamped a playing player")
        #expect(coordinator.errorLogFloor != nil, "a playing player sets the error-log floor (N2)")
        #expect(player.timeControlStatus != .paused)
        return (model, player, coordinator)
    }

    /// The playing clip's `swap` to `waitingServer`, played as a tap plays it (`waitingServer` says why not the builder's
    /// own play), then back once the player waits, on a 10 s deadline.
    static func swapToStall(_ player: AVPlayer, _ server: StallingServer, _ coordinator: PlayerHostView.Coordinator,
                            _ model: PlayerViewModel) async throws {
        player.pause()
        try swap(player, to: server.url, coordinator, model)
        player.play()
        let deadline = ContinuousClock.now + .seconds(10)
        while player.timeControlStatus != .waitingToPlayAtSpecifiedRate, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// One same-player item swap the way the host makes it: the builder, then `observe`.
    static func swap(_ player: AVPlayer, to url: URL, _ coordinator: PlayerHostView.Coordinator,
                             _ model: PlayerViewModel) throws {
        _ = PlayerHostView.player(for: progressive(url), replacing: player)
        coordinator.observe(item: try #require(player.currentItem), player: player, model: model,
                            isLive: false, playToEnd: .none)
    }

    /// What AVFoundation posts when the item dies mid-play. Posted on main to a `.main` observer, it
    /// runs before `post` returns (the N1 test's GREEN depends on exactly that).
    static func postFailure(on player: AVPlayer) {
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: player.currentItem)
    }

    /// A server AVPlayer really WAITS on, on both runtimes the app supports (iOS 18, 26): the clip's metadata, then never a
    /// sample byte, under an item whose `play()` comes after it (a fresh player, a tap, `swapToStall`). Measured 2026-12-13
    /// on the iOS 18.6 simulator, where iOS 26.3 waits in every case: a server that never answers makes AVPlayer drop its
    /// rate to 0 by itself (no reason, no item error), and an item swapped into an already PLAYING player (which keeps its
    /// rate across `replaceCurrentItem`) reads `.paused` within about a second on this server too, never waiting.
    static func waitingServer() throws -> StallingServer {
        let clip = try moovFirstFixture()
        return try StallingServer(body: clip.body, withheldFrom: clip.mediaStart)
    }

    /// The bundled clip with its `moov` moved ahead of the `mdat` and its chunk offsets moved with it
    /// (faststart): no sample byte is ever served, so only the metadata has to be right. AVPlayer reads a
    /// file this small in one sequential request, so with the `moov` last it never got past the withheld
    /// bytes. Offsets left as they were pointed into the served `moov`, which AVPlayer read as the clip's
    /// first 0.8 s (measured 2026-12-13 on the iOS 18.6 simulator).
    private static func moovFirstFixture() throws -> (body: Data, mediaStart: Int) {
        let file = try Data(contentsOf: try fixtureURL())
        func int(_ range: Range<Int>) -> Int { file[range].reduce(0) { $0 << 8 | Int($1) } }
        var boxes: [String: Range<Int>] = [:]
        var offset = 0
        while offset + 8 <= file.count {
            var size = int(offset..<offset + 4)
            if size == 1 { size = int(offset + 8..<offset + 16) }    // 64-bit largesize
            boxes[String(decoding: file[offset + 4..<offset + 8], as: UTF8.self)] = offset..<offset + size
            offset += size
        }
        let ftyp = try #require(boxes["ftyp"]), moov = try #require(boxes["moov"]), mdat = try #require(boxes["mdat"])
        let shift = ftyp.count + moov.count - mdat.lowerBound   // where the `mdat` lands, less where it was
        var head = Data(file[moov])   // the clip's one track has one `stco`: version and flags, count, offsets
        let count = try #require(head.range(of: Data("stco".utf8))).upperBound + 4, at = moov.lowerBound
        for slot in stride(from: count + 4, to: count + 4 + 4 * int(at + count..<at + count + 4), by: 4) {
            let shifted = UInt32(int(at + slot..<at + slot + 4) + shift)
            head.replaceSubrange(slot..<slot + 4, with: withUnsafeBytes(of: shifted.bigEndian) { Data($0) })
        }
        return (Data(file[ftyp]) + head + file[mdat], ftyp.count + moov.count)
    }

    // MARK: - Task 3: audio-only URL selection and the same-player swap

    /// 2026-11-12: the bare itag 140 file never started -- AVPlayer reads it with one open-ended GET, which googlevideo
    /// throttles. Audio only plays it as a byte-range playlist through the loader, on the same player, and an update pass
    /// on the same stream keeps that item. `.invalid` never resolves: no network.
    @Test func togglingAudioOnlyPlaysTheItag140AsAByteRangePlaylistOnTheSamePlayer() throws {
        let video = URL(string: "https://fixture.invalid/x.m3u8")!
        let audio = URL(string: "https://fixture.invalid/a140")!
        var resolved = Self.resolved(.hls(url: video, isLive: false, audioOnlyURL: audio, captionTracks: []))
        resolved.audioOnly = .init(url: audio, codecs: "mp4a.40.2", bandwidth: 1, initRange: 0...1, indexRange: 2...3,
                                   contentLength: 9, isDefault: true)
        let state = StreamState.ready(resolved)
        let first = PlayerHostView.player(for: state, replacing: nil, audioOnly: false)

        let second = PlayerHostView.player(for: state, replacing: first, audioOnly: true)

        #expect(second === first)  // same AVPlayer -- position carries via replaceCurrentItem + seek
        let asset = try #require(second?.currentItem?.asset as? AVURLAsset)
        #expect(asset.url.scheme == "fitrah-hls")
        #expect(asset.url.lastPathComponent == "a0.m3u8")
        #expect(asset.resourceLoader.delegate is SyntheticHLSLoader)
        let item = try #require(second?.currentItem)
        #expect(PlayerHostView.player(for: state, replacing: second, audioOnly: true)?.currentItem === item,
                "an update pass on the same stream rebuilt the audio item")
        let back = PlayerHostView.player(for: state, replacing: second, audioOnly: false)
        #expect((back?.currentItem?.asset as? AVURLAsset)?.url == video)
        back?.replaceCurrentItem(with: nil)
    }

    /// No byte-range rendition (the toggle is hidden then: `audioOnlyAvailable`): the video plays on, never the bare file.
    @Test func audioOnlyKeepsTheVideoWithoutAByteRangeRendition() throws {
        let video = URL(string: "https://fixture.invalid/x.m3u8")!
        let state = StreamState.ready(Self.resolved(.hls(url: video, isLive: false,
                                                         audioOnlyURL: URL(string: "https://fixture.invalid/a140")!, captionTracks: [])))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil, audioOnly: true))
        #expect((player.currentItem?.asset as? AVURLAsset)?.url == video)
        player.replaceCurrentItem(with: nil)
    }

    @Test func audioOnlyAssetCarriesTheResolvedUserAgent() {
        // The itag 140 URL is IP+UA-bound exactly like the manifest; a bare asset 403s.
        #expect(PlayerHostView.assetOptions(userAgent: "UA")[AVURLAssetHTTPUserAgentKey] as? String == "UA")
    }

    /// I2 (B4 T2 fix round 2): the repeat-one loop. Real clip (`player-fixture.mp4`, the fake-player
    /// fixture) so the seek lands on a loaded item; the end notification is posted by hand because
    /// waiting for a 2 s clip to play out is what the wall clock is for, not this test.
    @Test(.timeLimit(.minutes(1))) func restartLoopSeeksToZeroOnPlayToEndAndOnlyWhileObserving() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(Self.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        let item = try #require(player.currentItem)
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.observe(item: item, player: player, model: nil, isLive: false, playToEnd: .restart)

        let one = CMTime(seconds: 1, preferredTimescale: 600)
        await player.seek(to: one, toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 0.5)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
        await Task.yield()   // the observer runs on `.main`; one turn is all it needs
        for _ in 0..<200 where !(player.currentTime().seconds <= 0.1) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(player.currentTime().seconds < 0.1)

        coordinator.stopObserving()
        player.pause()
        await player.seek(to: one, toleranceBefore: .zero, toleranceAfter: .zero)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.currentTime().seconds > 0.5)
    }

    // MARK: - A non-playable state tears playback down instead of leaving a stale player

    // MARK: - Task 5: Picture in Picture

    @Test func pictureInPictureIsEnabledAndAutoStartFollowsTheBackgroundPlaySetting() {
        // ruling 43 + plan §6.5: PiP is on; auto-start-from-inline is on only when the user has
        // allowed background playback, so backgrounding with the setting OFF cannot smuggle video
        // into a floating window the user asked not to have (ruling 34).
        let controller = AVPlayerViewController()
        PlayerHostView.configurePictureInPicture(controller, backgroundPlay: true)
        #expect(controller.allowsPictureInPicturePlayback)
        #expect(controller.canStartPictureInPictureAutomaticallyFromInline)

        PlayerHostView.configurePictureInPicture(controller, backgroundPlay: false)
        #expect(controller.allowsPictureInPicturePlayback)
        #expect(controller.canStartPictureInPictureAutomaticallyFromInline == false)
    }

    // MARK: - Task 5: the teardown truth table (pure -- the AVKit path itself is untestable here)

    @Test func teardownReleasesEverythingWhenNoPiPWindowIsHoldingThePlayer() {
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: false, hostDismantled: true)
                == PiPTeardownActions(detachBackground: true, releasePlayer: true, deferUntilPiPStops: false))
    }

    @Test func teardownDefersEverythingWhilePiPIsActive() {
        // Detaching would hand back the audio session and clear Now Playing under a live PiP
        // window; pausing/nil-ing the player would blank it.
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: true, hostDismantled: true)
                == PiPTeardownActions(detachBackground: false, releasePlayer: false, deferUntilPiPStops: true))
    }

    /// Owner ruling 2026-12-16 (Task 5 finding A): the mini window's ✕ (`Router.closePlayer`) is an explicit stop, so
    /// it ends a live PiP window too. Any other unmount with PiP live (a back-navigation, a tab change) still defers.
    @Test func anExplicitCloseEndsALivePiPWindowWhileAnyOtherUnmountDefers() {
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: true, hostDismantled: true, closed: true)
                == PiPTeardownActions(detachBackground: true, releasePlayer: true, deferUntilPiPStops: false))
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: true, hostDismantled: true, closed: false)
                == PiPTeardownActions(detachBackground: false, releasePlayer: false, deferUntilPiPStops: true))
    }

    @Test func pipStoppingWithTheHostStillMountedTearsNothingDown() {
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: false, hostDismantled: false)
                == PiPTeardownActions(detachBackground: false, releasePlayer: false, deferUntilPiPStops: false))
        #expect(PiPDismantlePolicy.teardown(pictureInPictureActive: true, hostDismantled: false)
                == PiPTeardownActions(detachBackground: false, releasePlayer: false, deferUntilPiPStops: false))
    }

    // MARK: - Owner ruling 2026-09-24: nothing plays behind the sign-in wall

    /// Sign-out unmounts the shell, and the dismantle above DEFERS the pause while a PiP window is
    /// up — so without this, a PiP video kept playing over the sign-in root. Every player the
    /// builder ever made is reachable here, whether or not its host or coordinator still exists.
    @Test func stoppingAllPlaybackPausesAndEmptiesEveryBuiltPlayer() throws {
        let url = URL(string: "https://127.0.0.1:9/stop.m3u8")!
        let player = try #require(PlayerHostView.player(
            for: .ready(Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []))),
            replacing: nil))
        #expect(player.rate > 0, "the builder autoplays a fresh player")
        #expect(PlayerHostView.builtPlayers.contains(player), "the sign-out stop cannot reach an unregistered player")

        // Its own table: the shared one holds the parallel tests' players too.
        let table = NSHashTable<AVPlayer>.weakObjects()
        table.add(player)
        PlayerHostView.stopAllPlayback(table, clearNowPlaying: {})   // the lock screen is `NowPlayingSnapshotTests`' global

        #expect(player.rate == 0)
        #expect(player.currentItem == nil)
    }

    /// 2026-11-03 double audio, the PiP path: a share link tapped in another app while a lecture
    /// plays (auto-PiP is on with background play, the default) opens a second player screen. The
    /// first screen's host is dismantled with PiP live, which keeps its player playing in the window
    /// (`PiPDismantlePolicy`), and the new screen's fresh player autoplays. The open is a `.player`
    /// push: after it, exactly one player plays, and it is the new one.
    @Test func aVideoOpenedOverAPiPWindowLeavesOnlyTheNewPlayerPlaying() throws {
        func ready(_ name: String) -> StreamState {
            .ready(Self.resolved(.hls(url: URL(string: "https://127.0.0.1:9/\(name).m3u8")!, isLive: false,
                                      audioOnlyURL: nil, captionTracks: [])))
        }
        let first = try #require(PlayerHostView.player(for: ready("first"), replacing: nil))
        let controller = AVPlayerViewController()
        controller.player = first
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        coordinator.background.pictureInPictureActive = true
        PlayerHostView.dismantleUIViewController(controller, coordinator: coordinator)
        #expect(first.rate > 0, "the PiP window keeps the first video playing through its screen's dismantle")
        let table = NSHashTable<AVPlayer>.weakObjects()   // the shared one holds the parallel tests' players
        table.add(first)

        Router.isolated(players: table).push(.player(PlayerArgs(videoId: "second")))
        let second = try #require(PlayerHostView.player(for: ready("second"), replacing: nil))

        #expect(second.rate > 0, "the opened video plays")
        #expect(first.rate == 0, "the PiP video plays on under it")
        second.pause()
        coordinator.background.pictureInPictureActive = false
        coordinator.playerViewControllerDidStopPictureInPicture(controller)   // the deferred teardown
    }

    // MARK: - 2026-11-03 review P1: nothing automatic restarts a player a newer open paused

    /// The covered screen was still loading when a newer video opened over it (a deep link, a tap in
    /// another tab). Its stream lands after the open's pause, and the fresh player its host builds
    /// autoplayed under the opened one. Hosted in a window: the make pass is the app's.
    @Test(.timeLimit(.minutes(1))) func aStreamLandingAfterANewerOpenStaysPaused() async throws {
        let resolver = RecordingResolver(.progressive)
        resolver.playedURL = try Self.fixtureURL()
        resolver.hold("86BEvUxr1LE")
        let covered = PlayerViewModel(resolver: resolver, settings: Self.settings(),
                                      args: PlayerArgs(videoId: "86BEvUxr1LE"))
        let opening = Task { await covered.open() }
        await resolver.waitUntilCalled(count: 1)

        Router.isolated(models: covered).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))
        let (opened, server) = try await Self.openedPlayer()
        defer { opened.pause(); server.stop() }
        resolver.release(id: "86BEvUxr1LE")
        await opening.value
        let window = Self.host(covered)
        defer { Self.unhost(window) }
        let first = try await Self.hostedPlayer(covered)

        #expect(opened.rate > 0, "the opened video plays")
        #expect(Self.playingCount([first, opened]) == 1, "the covered screen's first stream played under the opened one")
    }

    /// H1: a start that is no open (a Short's play, the mini's Play) holds the screens it pauses, as an open does. The
    /// covered screen's stream lands after the other player started, and its fresh player stays paused.
    @Test(.timeLimit(.minutes(1))) func aStreamLandingAfterAnotherPlayerStartedStaysPaused() async throws {
        let resolver = RecordingResolver(.progressive)
        resolver.playedURL = try Self.fixtureURL()
        resolver.hold("86BEvUxr1LE")
        let covered = PlayerViewModel(resolver: resolver, settings: Self.settings(),
                                      args: PlayerArgs(videoId: "86BEvUxr1LE"))
        let opening = Task { await covered.open() }
        await resolver.waitUntilCalled(count: 1)

        let players = NSHashTable<AVPlayer>.weakObjects(), models = NSHashTable<PlayerViewModel>.weakObjects()
        models.add(covered)
        let router = Router(players: players, models: models)
        let (started, server) = try await Self.openedPlayer()
        defer { started.pause(); server.stop() }
        started.pause()
        players.add(started)
        started.play()   // the user's Play on the other screen
        resolver.release(id: "86BEvUxr1LE")
        await opening.value
        let window = Self.host(covered)
        defer { Self.unhost(window) }
        let first = try await Self.hostedPlayer(covered)

        #expect(started.rate > 0, "the player the user started plays")
        #expect(Self.playingCount([first, started]) == 1, "the covered screen's stream played under the one started")
        withExtendedLifetime(router) {}
    }

    /// An auto-advance whose next lecture lands after a newer open paused the screen: "a different
    /// video always starts" played it under the opened one. The clip plays out for real, so the end,
    /// the advance and the update pass are all the app's.
    @Test(.timeLimit(.minutes(1))) func anAutoAdvanceLandingAfterANewerOpenStaysPaused() async throws {
        let resolver = RecordingResolver(.progressive)
        resolver.playedURL = try Self.fixtureURL()
        let settings = Self.settings()
        settings.safeMode = false                        // Safe Mode disables auto-advance
        let covered = PlayerViewModel(resolver: resolver, settings: settings,
                                      args: PlayerArgs(videoId: "86BEvUxr1LE", playlistId: "PL"),
                                      queueSource: FakeQueueSource(pages: [(ids: ["86BEvUxr1LE", "nhaGO__rxHQ"], next: nil)]))
        await covered.open()                             // 86BEvUxr1LE on .player, nhaGO__rxHQ on .prefetch
        resolver.hold("nhaGO__rxHQ")
        let window = Self.host(covered)
        defer { Self.unhost(window) }
        let first = try await Self.hostedPlayer(covered)
        await resolver.waitUntilCalled(count: 3)         // the 2 s clip ended: the advance's resolve, held
        let ended = first.currentItem
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(first)

        Router.isolated(players: players, models: covered).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))
        let (opened, server) = try await Self.openedPlayer()
        defer { opened.pause(); server.stop() }
        resolver.release(id: "nhaGO__rxHQ")
        let deadline = ContinuousClock.now + .seconds(10)   // the advance's update pass swaps the item
        while first.currentItem === ended, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

        try #require(first.currentItem !== ended, "the advance never landed")
        #expect(opened.rate > 0, "the opened video plays")
        #expect(Self.playingCount([first, opened]) == 1, "the auto-advanced lecture played under the opened one")
    }

    /// Recovery's replacement for an item that died under the user, landing after a newer open paused
    /// the screen: `observe` played it, as the failure's resume intent said, under the opened one.
    @Test(.timeLimit(.minutes(1))) func aRecoveryReplacementLandingAfterANewerOpenStaysPaused() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        Self.postFailure(on: player)                     // dies under the user -> resume intent
        player.pause()                                   // what the failure does to the player
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)

        Router.isolated(players: players, models: model).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))
        let (opened, server) = try await Self.openedPlayer()
        defer { opened.pause(); server.stop() }
        try Self.swap(player, to: Self.unanswered, coordinator, model)

        #expect(opened.rate > 0, "the opened video plays")
        #expect(Self.playingCount([player, opened]) == 1, "recovery's replacement played under the opened one")
    }

    /// A stall's replacement starts nothing by itself: it follows the live player (`shouldResume`),
    /// and the open's pause is what that reads. Pinned so it stays that way.
    @Test(.timeLimit(.minutes(1))) func aStallReplacementLandingAfterANewerOpenStaysPaused() async throws {
        let server = try Self.waitingServer()
        await server.start()
        defer { server.stop() }
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        try await Self.swapToStall(player, server, coordinator, model)
        try #require(player.timeControlStatus == .waitingToPlayAtSpecifiedRate, "not a real wait")
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)

        Router.isolated(players: players, models: model).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))
        let (opened, openServer) = try await Self.openedPlayer()
        defer { opened.pause(); openServer.stop() }
        try Self.swap(player, to: Self.fixtureURL(), coordinator, model)   // the stall's replacement

        #expect(opened.rate > 0, "the opened video plays")
        #expect(Self.playingCount([player, opened]) == 1, "the stall's replacement played under the opened one")
    }

    /// A Short's end AVFoundation queued on main before a newer open paused it: the loop played it
    /// again under the opened one.
    @Test(.timeLimit(.minutes(1))) func aShortsLoopEndingAfterANewerOpenStaysPaused() async throws {
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: Self.settings(),
                                    args: PlayerArgs(videoId: "86BEvUxr1LE"))
        let player = try #require(PlayerHostView.player(for: Self.progressive(try Self.fixtureURL()), replacing: nil))
        let item = try #require(player.currentItem)
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.observe(item: item, player: player, model: model, isLive: false, playToEnd: .restart)
        defer { coordinator.stopObserving(); player.pause() }
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)

        Router.isolated(players: players, models: model).push(.shorts(PlayerArgs(videoId: "nhaGO__rxHQ")))
        let (opened, server) = try await Self.openedPlayer()
        defer { opened.pause(); server.stop() }
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)   // runs before `post` returns

        #expect(opened.rate > 0, "the opened video plays")
        #expect(Self.playingCount([player, opened]) == 1, "the Short's loop played under the opened one")
    }

    /// The user's Play is never held: played again (the AVKit button, PiP, the lock screen), the
    /// covered lecture's own automatic starts work again -- here, a failure's resumed replacement.
    @Test(.timeLimit(.minutes(1))) func theUsersPlayReleasesTheHoldOfANewerOpen() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)
        Router.isolated(players: players, models: model).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))

        await player.seek(to: .zero)
        let played = Date()
        player.play()                                    // the user
        let deadline = ContinuousClock.now + .seconds(10)   // it plays for a while (a sampler tick sees it)
        while (coordinator.lastPlayingAt ?? .distantPast) <= played, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        Self.postFailure(on: player)                     // dies under the user -> resume intent
        player.pause()
        try Self.swap(player, to: Self.unanswered, coordinator, model)

        #expect(player.rate > 0, "a lecture the user played again stayed held")
    }

    /// The user's Play releases the hold as it starts, not at the next 1 s sample: played with a moment left, a Short's
    /// end found it still held and never looped.
    @Test(.timeLimit(.minutes(1))) func aPlayEndingBeforeTheNextSampleStillLoops() async throws {
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: Self.settings(),
                                    args: PlayerArgs(videoId: "86BEvUxr1LE"))
        let player = try #require(PlayerHostView.player(for: Self.progressive(try Self.fixtureURL()), replacing: nil))
        let item = try #require(player.currentItem)
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.observe(item: item, player: player, model: model, isLive: false, playToEnd: .restart)
        defer { coordinator.stopObserving(); player.pause() }
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)
        Router.isolated(players: players, models: model).push(.shorts(PlayerArgs(videoId: "nhaGO__rxHQ")))
        for _ in 0..<500 where item.status != .readyToPlay { try await Task.sleep(for: .milliseconds(10)) }
        try #require(item.status == .readyToPlay)

        await player.seek(to: item.duration - CMTime(seconds: 0.1, preferredTimescale: 600))
        player.play()                                    // the user, with a moment left
        let deadline = ContinuousClock.now + .seconds(5) // the end's loop seeks back to the start
        while player.currentTime().seconds > 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

        try #require(player.currentTime().seconds <= 1, "the Short never ended")
        #expect(player.rate > 0, "the user's Play was still held at the end")
    }

    /// Up Next and Retry are the user's Play too (both call `userAskedToPlay`), at the tap: their work runs in a task,
    /// and a newer open landing before that task runs holds the lecture again.
    @Test(.timeLimit(.minutes(1))) func upNextAndRetryReleaseTheHoldAtTheTap() async throws {
        let resolver = RecordingResolver(.hls)
        let model = PlayerViewModel(resolver: resolver, settings: Self.settings(),
                                    args: PlayerArgs(videoId: "86BEvUxr1LE", playlistId: "PL"),
                                    queueSource: FakeQueueSource(pages: [(ids: ["86BEvUxr1LE", "nhaGO__rxHQ"], next: nil)]))
        await model.open()
        let router = Router.isolated(models: model)

        router.push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))
        PlayerScreen.playUpNext(model, at: 1)
        #expect(!model.heldByOpen, "Up Next left the lecture held")
        var calls = resolver.calls.count
        router.push(.player(PlayerArgs(videoId: "newer1")))   // before Up Next's task runs; another video: the same one only expands
        await resolver.waitUntilCalled(count: calls + 1)
        #expect(model.heldByOpen, "Up Next's task undid a newer open's hold")

        PlayerScreen.retryTapped(model)
        #expect(!model.heldByOpen, "Retry left the lecture held")
        calls = resolver.calls.count
        router.push(.player(PlayerArgs(videoId: "newer2")))   // before Retry's task runs
        await resolver.waitUntilCalled(count: calls + 1)
        #expect(model.heldByOpen, "Retry's task undid a newer open's hold")
    }

    /// Back-navigation to the covered screen: before and after this fix it stays paused. The pop's
    /// `.onAppear` (`reconcile(.appear)`) plays nothing, and nothing else runs on a pop.
    @Test(.timeLimit(.minutes(1))) func goingBackToTheCoveredScreenLeavesItPaused() async throws {
        let (model, player, coordinator) = try await Self.playingHarness()
        defer { coordinator.stopObserving(); player.pause() }
        let players = NSHashTable<AVPlayer>.weakObjects()
        players.add(player)
        Router.isolated(players: players, models: model).push(.player(PlayerArgs(videoId: "nhaGO__rxHQ")))

        model.reconcile(.appear)                         // the pop uncovers it
        try await Task.sleep(for: .milliseconds(1500))   // a sampler tick passes

        #expect(player.rate == 0, "going back resumed the covered lecture by itself")
    }

    /// Played after a race: exactly one of these, the opened video's.
    private static func playingCount(_ players: [AVPlayer]) -> Int { players.filter { $0.rate > 0 }.count }

    /// The opened screen's fresh player, as its host builds it, on a local server that accepts and never answers. On iOS 26
    /// it wants to play for the whole test; on iOS 18.6 AVPlayer drops the rate to 0 by itself about 1 s in (no reason, no
    /// item error; measured 2026-12-13), so a check of `rate` comes before that. The discard port refuses at once, and a
    /// failed item stops playing.
    static func openedPlayer() async throws -> (player: AVPlayer, server: StallingServer) {
        let server = try StallingServer(body: Data(), withheldFrom: 0)
        await server.start()
        return (try #require(PlayerHostView.player(for: progressive(server.url), replacing: nil)), server)
    }

    /// `PlayerScreen.stateView`'s mount of the host, in a real window: its make and update passes are the app's.
    private struct HostedPlayer: View {
        let model: PlayerViewModel
        var body: some View {
            if model.state.isPlayable {
                PlayerHostView(state: model.state, quality: model.selectedQuality, audioOnly: model.audioOnly, model: model)
            }
        }
    }

    private static func host(_ model: PlayerViewModel) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: HostedPlayer(model: model))
        window.isHidden = false
        return window
    }

    /// Dismantles the host, whose teardown pauses and releases its player.
    private static func unhost(_ window: UIWindow) {
        window.rootViewController = nil
        window.isHidden = true
    }

    /// The host's player, once its make pass has handed it to the model.
    private static func hostedPlayer(_ model: PlayerViewModel) async throws -> AVPlayer {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.currentPlayer == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return try #require(model.currentPlayer, "the host never built a player")
    }

    /// J1 (Cubic P2): a single video plays to its end and stays on its last frame; the mini window hides AVKit's replay,
    /// so its Play starts the video again from the top. `play()` alone on an ended item does nothing.
    @Test(.timeLimit(.minutes(1))) func theMiniPlayReplaysAnEndedVideo() async throws {
        let player = AVPlayer(url: try Self.fixtureURL())
        defer { player.pause() }
        let item = try #require(player.currentItem)
        let ended = Task { for await _ in NotificationCenter.default.notifications(named: .AVPlayerItemDidPlayToEndTime, object: item) { return } }
        player.play()
        await ended.value

        MiniControls.play(player)

        let deadline = ContinuousClock.now + .seconds(5)
        while !(player.rate > 0 && player.currentTime() < item.duration), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(player.rate > 0, "the Play did not start the ended video")
        #expect(player.currentTime() < item.duration, "the Play left the video on its end")
    }

    // MARK: - Task 5: the delegate wiring

    @Test func pipStateFlipsOnWillStartNotDidStart() {
        // WILL, not DID: the HD stager and the foreground re-resolve read `pictureInPictureActive`, and the
        // ordering of the AVKit delegate callback against the app's background transition is not guaranteed.
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        let controller = AVPlayerViewController()
        coordinator.playerViewControllerWillStartPictureInPicture(controller)
        #expect(coordinator.background.pictureInPictureActive)
        coordinator.playerViewControllerDidStopPictureInPicture(controller)
        #expect(coordinator.background.pictureInPictureActive == false)
    }

    /// Task 5 review minor: AVKit BLOCKS the PiP-stop transition on this completion handler, so
    /// an implementation that stashed it (or answered on a later run-loop turn) would leave the
    /// floating window stuck mid-dismissal. The player screen is still mounted behind it, so the
    /// only correct answer is `true`, now.
    @Test func restoringTheInterfaceForAPiPStopAnswersTrueSynchronously() {
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        var answered: Bool?
        coordinator.playerViewController(
            AVPlayerViewController(),
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { answered = $0 })
        #expect(answered == true)
    }

    @Test func dismantlingDuringPiPKeepsThePlayerUntilPiPStops() {
        let url = URL(string: "https://127.0.0.1:9/a.m3u8")!
        let resolved = Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: true)
        let controller = AVPlayerViewController()
        controller.player = PlayerHostView.player(for: .ready(resolved), replacing: nil)
        coordinator.playerViewControllerWillStartPictureInPicture(controller)

        PlayerHostView.dismantleUIViewController(controller, coordinator: coordinator)
        #expect(controller.player != nil)   // a live PiP window is still playing it

        coordinator.playerViewControllerDidStopPictureInPicture(controller)
        #expect(controller.player == nil)   // the deferred teardown finally runs
    }

    // MARK: - A non-playable state tears playback down instead of leaving a stale player (cont.)

    @Test func transitioningToANonPlayableStatePausesTheExistingPlayer() {
        let url = URL(string: "https://127.0.0.1:9/a.m3u8")!
        let resolved = Self.resolved(.hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []))
        let player = PlayerHostView.player(for: .ready(resolved), replacing: nil)

        let result = PlayerHostView.player(for: .contentUnavailable, replacing: player)

        #expect(result == nil)
        #expect(player?.rate == 0) // paused, not left running detached from any view
    }

    /// Review Focus 3 (spec §9.3(a)): a live replacement starts at the live edge, never at the old item's clock.
    @Test func aLiveStreamResumesAtTheLiveEdgeNotTheOldClock() {
        #expect(PlayerHostView.resumePosition(isLive: true, continuesCurrentVideo: true, live: 1234, fallback: 99) == 0)
        #expect(PlayerHostView.resumePosition(isLive: false, continuesCurrentVideo: true, live: 1234, fallback: 99) == 1234)
        #expect(PlayerHostView.resumePosition(isLive: false, continuesCurrentVideo: true, live: nil, fallback: 99) == 99)
        #expect(PlayerHostView.resumePosition(isLive: false, continuesCurrentVideo: false, live: 1234, fallback: 99) == 0)
    }
}

// MARK: - B4 Task 2: `PlayerPresentation` -- the pure knob table behind `PlayerHostView.presentation`

@Suite struct PlayerPresentationTests {
    @Test func shortsPresentationSwitchesOffEveryMainPlayerAffordance() {
        // Spec 10 Shorts: no stock transport, fill-and-crop (Android resize_mode="zoom"), repeat-one.
        // Ruling 43 + CF-B2-15: no background playback => backgroundPolicy .pauses AND
        // canStartPictureInPictureAutomaticallyFromInline false, both of which key off this one flag.
        #expect(PlayerPresentation.shorts.showsPlaybackControls == false)
        #expect(PlayerPresentation.shorts.videoGravity == .resizeAspectFill)
        #expect(PlayerPresentation.shorts.loops)
        #expect(PlayerPresentation.shorts.allowsBackgroundPlayback == false)
    }

    @Test func standardPresentationIsUnchangedFromB1AndB2() {
        // The regression guard for the defaulted parameter: nothing about the main player moved.
        #expect(PlayerPresentation.standard.showsPlaybackControls)
        #expect(PlayerPresentation.standard.videoGravity == .resizeAspect)
        #expect(PlayerPresentation.standard.loops == false)
        #expect(PlayerPresentation.standard.allowsBackgroundPlayback)
    }

    @Test func shortsNeverAskAVFoundationToKeepPlayingInTheBackground() {
        // CF-B2-15's cost cannot arise on this screen: with backgroundPlay false the policy is .pauses
        // for EVERY stream shape, itag 140 or not, so nothing pulls video for a screen nobody sees.
        #expect(AudioSessionPolicy.backgroundPolicy(backgroundPlay: false, pictureInPictureActive: false) == .pauses)
    }

    /// I4 (B4 final review): the ONE read of the setting, `PlayerHostView.effectiveBackgroundPlay`,
    /// wired into the coordinator it builds. Coordinator half only: `makeUIViewController` needs a
    /// `UIViewControllerRepresentableContext`, which cannot be built outside a SwiftUI host, so the
    /// controller's `showsPlaybackControls` / `videoGravity` stay pinned via `PlayerPresentation`
    /// above and the UI matrix (`ScreenshotTests.testShortsB4Task4IPhone`: no transport, 9:16 fill).
    @Test func shortsCoordinatorForcesBackgroundPlayOffEvenWhenTheSettingIsOn() {
        let settings = UserDefaultsSettingsStore(
            defaults: UserDefaults(suiteName: "PlayerPresentationTests.\(UUID().uuidString)")!)
        settings.backgroundPlay = true
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: settings,
                                    args: PlayerArgs(videoId: "xc7keR2piUM"))
        #expect(model.backgroundPlay)

        let shorts = PlayerHostView(state: .idle, quality: .auto, audioOnly: false, model: model, presentation: .shorts)
        #expect(shorts.makeCoordinator().background.backgroundPlay == false)
        let standard = PlayerHostView(state: .idle, quality: .auto, audioOnly: false, model: model, presentation: .standard)
        #expect(standard.makeCoordinator().background.backgroundPlay)
    }

    @Test func theLoopRestartsFromZeroRatherThanAdvancing() {
        // Android REPEAT_MODE_ONE (PlayerBinder.kt:154). The decision is pure so the notification glue
        // has nothing to decide: an ended item under .shorts seeks to zero and plays; under .standard
        // it asks the VM to advance (`playToEnd` owns Safe Mode / empty queue / queue end).
        #expect(PlayerPresentation.shorts.actionOnPlayToEnd == .restart)     // never advances
        #expect(PlayerPresentation.standard.actionOnPlayToEnd == .advance)   // playToEnd() no-ops on an empty queue
    }

    @Test func positionIsPreservedOnlyWhileTheVideoIsTheSameOne() {
        // The host seeks a replacement item back to the outgoing item's time. That is right for a
        // re-resolve or an audio-only swap and WRONG for an auto-advance -- it would start the next
        // video at the previous one's position.
        #expect(PlayerHostView.shouldPreservePosition(previous: "a", next: "a"))
        #expect(PlayerHostView.shouldPreservePosition(previous: nil, next: "a"))  // first build
        #expect(PlayerHostView.shouldPreservePosition(previous: "a", next: "b") == false)
    }

    @Test(.timeLimit(.minutes(1))) func anAdvanceBuildsTheNextItemAtZeroAndAResolveKeepsThePosition() async throws {
        // B5: `continuesCurrentVideo == false` (an advance or an Up Next tap) must not carry the
        // outgoing item's clock OR the hoisted `resumeFallback` into the next video; a fresh player
        // for the same video (host rebuilt after a state hop, CF-B1-8) still seeks to the fallback.
        // Real clip so the seeks land on a loaded item (2 s long, hence 1 s not 42 for the resume).
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(PlayerHostTests.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        player.pause()
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 0.5)

        // A DIFFERENT url (a temp copy of the clip): the same url would hit the builder's reuse path.
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let next = StreamState.rung2Progressive(PlayerHostTests.resolved(.progressive(url: copy, label: "360p")))
        let advanced = try #require(PlayerHostView.player(for: next, replacing: player,
                                                          continuesCurrentVideo: false, resumeFallback: 1))
        #expect(advanced === player)
        try await Self.settle(advanced) { $0 < 0.1 }
        #expect(advanced.currentTime().seconds < 0.1)

        let rebuilt = try #require(PlayerHostView.player(for: state, replacing: nil,
                                                         continuesCurrentVideo: true, resumeFallback: 1))
        try await Self.settle(rebuilt) { $0 > 0.9 }
        #expect(abs(rebuilt.currentTime().seconds - 1) < 0.1)
    }

    /// Live Task 31 fix round 1 (Minor 2): the call site, not only `resumePosition`. A live-now replacement of the SAME
    /// video (the refresh, a recovery) starts at the live edge, never at the old item's clock or the fallback.
    @Test(.timeLimit(.minutes(1))) func aLiveReplacementOfTheSameVideoStartsAtTheLiveEdge() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        func live(_ url: URL) -> StreamState {
            .ready(Resolved(stream: .hls(url: url, isLive: true, audioOnlyURL: nil, captionTracks: []), client: .visionos,
                            userAgent: "TestUA", resolvedAt: Date(), expiresAt: nil, isLiveNow: true))
        }
        let player = try #require(PlayerHostView.player(for: live(url), replacing: nil))
        player.pause()
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        #expect(player.currentTime().seconds > 0.5)

        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let refreshed = try #require(PlayerHostView.player(for: live(copy), replacing: player,
                                                           continuesCurrentVideo: true, resumeFallback: 1))
        #expect(refreshed === player)
        let deadline = ContinuousClock.now + .seconds(10)
        while refreshed.currentItem?.status != .readyToPlay, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(200))                          // room for a carried seek to land
        #expect(refreshed.currentTime().seconds < 0.1)
    }

    /// B5 final review, IMPORTANT-1 (host half): the two passes an advance produces, in order. The
    /// intermediate pass (old url, still the same video per `hostVideoId`) must REUSE -- same
    /// player, same item, no restart; the resolved pass (new url, different video) builds at 0
    /// and plays.
    @Test(.timeLimit(.minutes(1))) func anIntermediatePassReusesTheItemAndTheResolvedPassStartsAtZero() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let old = StreamState.rung2Progressive(PlayerHostTests.resolved(.progressive(url: url, label: "360p")))
        let player = try #require(PlayerHostView.player(for: old, replacing: nil))
        let item = try #require(player.currentItem)
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)

        let intermediate = PlayerHostView.player(for: old, replacing: player, continuesCurrentVideo: true)
        #expect(intermediate === player)
        #expect(intermediate?.currentItem === item)
        #expect(player.currentTime().seconds > 0.5)     // not restarted

        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let next = StreamState.rung2Progressive(PlayerHostTests.resolved(.progressive(url: copy, label: "360p")))
        let resolved = try #require(PlayerHostView.player(for: next, replacing: player, continuesCurrentVideo: false))
        #expect(resolved === player)
        #expect(resolved.currentItem !== item)
        try await Self.settle(resolved) { $0 < 0.1 }
        #expect(resolved.currentTime().seconds < 0.1)
        #expect(resolved.timeControlStatus != .paused)
    }

    /// C1 (B5 T2 review): the periodic observer hoists `currentTime` into the VM. Between an
    /// advance's `swapArgs` (which zeroes it for the NEXT video) and the update pass that swaps the
    /// item, the OLD item is still ticking -- and a fresh coordinator after a dismantle would read
    /// that stale clock back as the new video's resume point. The write is gated on the
    /// coordinator's last-built video still being the VM's current one.
    @Test(.timeLimit(.minutes(1))) func theHoistedPositionIsNotWrittenWhileTheViewModelIsOnAnotherVideo() async throws {
        let url = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let state = StreamState.rung2Progressive(PlayerHostTests.resolved(.progressive(url: url, label: "360p")))
        let settings = UserDefaultsSettingsStore(
            defaults: UserDefaults(suiteName: "PlayerHostTests.\(UUID().uuidString)")!)
        let model = PlayerViewModel(resolver: RecordingResolver(.hls), settings: settings,
                                    args: PlayerArgs(videoId: "fixture-1"))
        let player = try #require(PlayerHostView.player(for: state, replacing: nil))
        let item = try #require(player.currentItem)
        let coordinator = PlayerHostView.Coordinator(backgroundPlay: false)
        coordinator.lastVideoId = "fixture-0"   // the coordinator last built the PREVIOUS video
        coordinator.observe(item: item, player: player, model: model, isLive: false, playToEnd: .none)

        // The seek is a time jump, which fires the observer with a time >= 1 -- the stale write this
        // test pins. Waited out on the PLAYER's clock, not the wall: half a second of playback past
        // the seek, however late a loaded machine plays it (`play()`: the 2 s clip may have ended).
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        try await Self.settle(player) { $0 >= 1.5 }
        #expect(model.currentTime == 0)

        coordinator.lastVideoId = "fixture-1"
        await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        let deadline = ContinuousClock.now + .seconds(10)
        while model.currentTime <= 0.5, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.currentTime > 0.5)
        coordinator.stopObserving()
    }

    /// Polls the live clock until `done` holds (seeks without a completion handler are async), on a
    /// 10 s deadline rather than a count of polls.
    private static func settle(_ player: AVPlayer, until done: (Double) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done(player.currentTime().seconds), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Fix round 2: a localhost HTTP server for REAL AVPlayer waits. It serves `body` by byte range but
/// never sends a byte at or past `withheldFrom`: a request reaching that far gets what comes before
/// it and is then held open, unanswered (`withheldFrom: 0` accepts and never answers at all). Main
/// queue throughout -- this target is MainActor by default. Not private: the interruption tests
/// (`BackgroundPlaybackControllerTests`) need a real wait too.
final class StallingServer {
    private let listener: NWListener
    private var connections: [NWConnection] = []

    init(body: Data, withheldFrom: Int) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.connections.append(connection) }   // the listener runs on .main
            connection.start(queue: .main)
            Self.serve(connection, body: body, withheldFrom: withheldFrom)
        }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/clip.mp4")! }

    func start() async {
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready, .failed, .cancelled:
                    listener.stateUpdateHandler = nil
                    ready.resume()
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        connections.forEach { $0.cancel() }
        listener.cancel()
    }

    nonisolated private static func serve(_ connection: NWConnection, body: Data, withheldFrom: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
            guard let data, !data.isEmpty else { return }
            let request = String(decoding: data, as: UTF8.self)
            var lower = 0, upper = body.count - 1
            if let range = request.range(of: #"bytes=\d+-\d*"#, options: .regularExpression) {
                let bounds = request[range].dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                lower = Int(bounds[0]) ?? 0
                upper = min(Int(bounds[1]) ?? upper, upper)
            }
            let cut = min(upper + 1, max(lower, withheldFrom))
            guard cut > lower else { return }                      // nothing it may send: hold, unanswered
            let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n"
                + "Content-Range: bytes \(lower)-\(upper)/\(body.count)\r\nContent-Length: \(upper - lower + 1)\r\n\r\n"
            connection.send(content: Data(head.utf8) + body[lower..<cut], completion: .contentProcessed { _ in
                if cut > upper { serve(connection, body: body, withheldFrom: withheldFrom) }   // keep-alive
            })
        }
    }
}
