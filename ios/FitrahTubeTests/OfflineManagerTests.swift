import AVFoundation
import Foundation
import InnerTubeKit
import SwiftData
import Synchronization
import Testing
@testable import FitrahTube

/// Phase 3 Task 4: `OfflineManager` — the actor that turns a save request into bytes on disk.
/// The resolver is `RecordingResolver` (PlayerTestDoubles), the limiter is a closure, the
/// download layer is `FakeOfflineEngine`; the real background `URLSession` is glue, proven by
/// the `OFFLINE_LIVE=1` smoke at the bottom.
@Suite(.perTest)
struct OfflineManagerTests {
    private static let lectureVideoId = "xc7keR2piUM"

    /// Cellular-gate inputs the closures read live. `nonisolated` (the `FakeOfflineEngine` shape):
    /// the manager's closures call into it from the actor, not from the main actor.
    nonisolated final class Flags: @unchecked Sendable {
        nonisolated(unsafe) var wifiOnly = false
        nonisolated(unsafe) var cellular = false
        /// `.allowed`, not `.unreachable` (adversarial r1 P0-2): the old default was harmless only
        /// because `begin` never asked, and the suite grew around that — a fixture that answers
        /// "no answer" while asserting a start is the violation written down as a baseline. Every
        /// test that wants a refusal now says so.
        nonisolated(unsafe) var gate: GateAnswer = .allowed
        /// Per-video overrides of `gate` (the sweep's whole-library belt needs one row to answer
        /// something other than `.gone`).
        nonisolated(unsafe) var gates: [String: GateAnswer] = [:]
        nonisolated(unsafe) var decision: Decision = .allowed
        /// Owners whose saves the manager must refuse — the departed accounts (`AccountSession`).
        nonisolated(unsafe) var refusedOwners: Set<String> = []
        /// Per-video overrides of `decision` (the starvation test blocks one id, allows the rest).
        nonisolated(unsafe) var decisions: [String: Decision] = [:]
        /// Ids whose limiter check suspends until removed (same 1 ms-poll gate as
        /// `RecordingResolver.hold`); `limiterEntered` records arrival so a test can wait for it.
        ///
        /// Cubic R5-5: both are inserted into from the `@Sendable` limiter closure ON THE ACTOR
        /// while the test task reads/reassigns them — `Set` is not thread-safe, so the plain
        /// `nonisolated(unsafe)` stored properties were a genuine (TSan-detectable) data race.
        /// Behind a lock, the `FakeOfflineEngine.pauseHeld` shape.
        private let lock = NSLock()
        private var _limiterHeld: Set<String> = []
        private var _limiterEntered: Set<String> = []
        var limiterHeld: Set<String> {
            get { lock.withLock { _limiterHeld } }
            set { lock.withLock { _limiterHeld = newValue } }
        }
        var limiterEntered: Set<String> { lock.withLock { _limiterEntered } }
        /// How many consults have ARRIVED, which `limiterEntered` (a set) cannot say — a test that
        /// waits for a SECOND attempt to reach the held limiter needs the count, not the id.
        var limiterCalls: Int { lock.withLock { _limiterCalls } }
        private var _limiterCalls = 0
        func enterLimiter(_ id: String) { lock.withLock { _ = _limiterEntered.insert(id); _limiterCalls += 1 } }
        func limiterIsHeld(_ id: String) -> Bool { lock.withLock { _limiterHeld.contains(id) } }
        nonisolated(unsafe) var now = Date()
        /// Fires once inside the manager's `now()` read — the one deterministic seam into the
        /// actor's own execution between a completion's file move and its row write (G-P1b).
        nonisolated(unsafe) var onNow: (@Sendable () -> Void)?
        /// Blocks the MAIN ACTOR inside the `wifiOnly` read so a cancel already parked in
        /// `engine.cancel` can finish while `begin` sits in that hop (R4-4); `wifiOnlyEntered` is
        /// how the test knows `begin` has reached it.
        ///
        /// Cubic R5-6: the block used to be a `while … Thread.sleep(0.001)` wall-clock spin, which
        /// silently ABANDONED the block after 2 s (the engine then started and the test failed for
        /// the wrong reason). `wifiOnly` is a synchronous `@MainActor` closure returning `Bool`, so
        /// it cannot suspend — holding the main actor IS the mechanism this scenario needs. A
        /// semaphore is the honest shape of that hold: it wakes the instant the releaser signals,
        /// and the 2 s is a FAILURE GUARD (`wifiOnlyTimedOut`), never the release mechanism.
        ///
        /// Cubic R7-21: the three flags below are written by the `@MainActor` closure and read (and
        /// written) by a `Task.detached` poller, which is the TSan-reportable class R5-5 already
        /// fixed for `limiterHeld` — they live behind the same lock, and the closure's one-shot
        /// disarm is a single critical section (`consumeWifiOnlyBlock`) rather than a
        /// read-then-write pair. The semaphore stays: `wifiOnly` is a synchronous `@MainActor`
        /// closure, so holding the main actor IS the mechanism, and the 2 s is its failure guard.
        private var _wifiOnlyBlocked = false
        private var _wifiOnlyEntered = false
        private var _wifiOnlyTimedOut = false
        var wifiOnlyBlocked: Bool {
            get { lock.withLock { _wifiOnlyBlocked } }
            set { lock.withLock { _wifiOnlyBlocked = newValue } }
        }
        var wifiOnlyEntered: Bool {
            get { lock.withLock { _wifiOnlyEntered } }
            set { lock.withLock { _wifiOnlyEntered = newValue } }
        }
        var wifiOnlyTimedOut: Bool {
            get { lock.withLock { _wifiOnlyTimedOut } }
            set { lock.withLock { _wifiOnlyTimedOut = newValue } }
        }
        /// Arms exactly once: reads the flag and clears it in one critical section.
        func consumeWifiOnlyBlock() -> Bool {
            lock.withLock { defer { _wifiOnlyBlocked = false }; return _wifiOnlyBlocked }
        }
        let wifiOnlyRelease = DispatchSemaphore(value: 0)
        /// The remote kill-switch as the manager reads it; a test replaces it to hold a refusal
        /// inside `begin`'s own `await`.
        nonisolated(unsafe) var downloadsEnabled: @Sendable () async -> Bool = { true }
        /// Review Minor 4: the same race class R5-5 fixed, two fields away — the closure runs its
        /// read-modify-write on the ACTOR while the test's `waitUntil` reads it. Behind the lock.
        private var _killSwitchCalls = 0
        var killSwitchCalls: Int { lock.withLock { _killSwitchCalls } }
        /// Increments and returns the new count in one critical section, so no caller can read a
        /// value it then acts on out of date.
        func countKillSwitchCall() -> Int { lock.withLock { _killSwitchCalls += 1; return _killSwitchCalls } }
        nonisolated(unsafe) var killSwitchHeld = false
        /// Every videoId the manager asked the per-video gate about, in order — how a test proves a
        /// start path CONSULTED the gate rather than merely surviving it. Behind the same lock as
        /// the rest: the closure appends on the actor while the test reads.
        private var _gateCalls: [String] = []
        var gateCalls: [String] { lock.withLock { _gateCalls } }
        func recordGateCall(_ videoId: String) { lock.withLock { _gateCalls.append(videoId) } }
        /// Offline review P1: every (videoId, channelId) the gate was asked, as "videoId@channel"
        /// ("-" for nil) — how a test proves each consult carried the ROW's channel.
        private var _gateAsks: [String] = []
        var gateAsks: [String] { lock.withLock { _gateAsks } }
        func recordGateAsk(_ videoId: String, _ channelId: String?) {
            lock.withLock { _gateAsks.append("\(videoId)@\(channelId ?? "-")") }
        }
        /// True exactly once per videoId (review m-2: this used to key off the GLOBAL consult
        /// count, which reads the same only while a test holds a single id). The hold below is
        /// first-consult-*per-id*, which is what its doc always claimed.
        private var _gateConsulted: Set<String> = []
        func isFirstGateConsult(_ videoId: String) -> Bool {
            lock.withLock { _gateConsulted.insert(videoId).inserted }
        }
        /// Ids whose FIRST gate consult suspends until released — the gate GET is a third, longer
        /// await inside `begin`'s claim window, and review I1 needs a cancel+retry to land in it.
        /// Only the first: the retry's own consults must not block behind the attempt they replace.
        private var _gateHeld: Set<String> = []
        var gateHeld: Set<String> {
            get { lock.withLock { _gateHeld } }
            set { lock.withLock { _gateHeld = newValue } }
        }
        func gateIsHeld(_ videoId: String) -> Bool { lock.withLock { _gateHeld.contains(videoId) } }
    }

    private struct Rig {
        let manager: OfflineManager
        let store: OfflineStore
        let container: ModelContainer
        let engine: FakeOfflineEngine
        let resolver: RecordingResolver
        let flags: Flags
        let base: URL
        var directory: URL { OfflineStorage.directoryURL(base: base) }

        /// Re-read through a FRESH context: what actually persisted, never in-memory state.
        func persisted(id: String) -> OfflineItem? {
            var d = FetchDescriptor<OfflineItem>(predicate: #Predicate { $0.id == id })
            d.fetchLimit = 1
            return try? ModelContext(container).fetch(d).first
        }
        func persisted(videoId: String) -> OfflineItem? {
            var d = FetchDescriptor<OfflineItem>(predicate: #Predicate { $0.videoId == videoId })
            d.fetchLimit = 1
            return try? ModelContext(container).fetch(d).first
        }
        func rowCount() -> Int { (try? ModelContext(container).fetchCount(FetchDescriptor<OfflineItem>())) ?? -1 }
        func cleanUp() { try? FileManager.default.removeItem(at: base) }
    }

    /// `relaunching:` reuses a previous rig's STORE, model container and files behind a fresh
    /// manager, engine and resolver — the app dying and coming back up, which is the only way to
    /// observe what a walk left persisted (R5-8).
    /// `persistent`: an on-disk store under the base, as the live container opens (stage 9 I-C10.1: the in-memory store
    /// is what `makeModelContainer` falls back to, and the thumbnail sweep must tell the two apart).
    private func makeRig(_ outcome: RecordingResolver.Outcome = .hls, relaunching previous: Rig? = nil, persistent: Bool = false,
                         thumbnail: @escaping @Sendable (URL) async -> Data? = { _ in nil },
                         askIsShort: @escaping @Sendable (String) async -> Bool = { _ in true },
                         join: @escaping @Sendable (URL, URL, URL) async throws -> Void
                            = { try await OfflineManager.combine(video: $0, audio: $1, into: $2) },
                         rejoinDelay: Duration = .seconds(5),
                         isActive: @escaping @MainActor @Sendable () -> Bool = { true }) -> Rig {
        // Round 1 / M1: a SPACE in the base, as production's `Library/Application Support` has —
        // every path lookup a fix-up missed shows here, not only on a device.
        let base = previous?.base ?? FileManager.default.temporaryDirectory
            .appending(path: "OfflineManagerTests-\(UUID().uuidString) Application Support", directoryHint: .isDirectory)
        if persistent { try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true) }
        let container = previous?.container ?? (persistent
            ? AppContainer.makeModelContainer(inMemory: false, storeURL: base.appending(path: "offline.store"))
            : AppContainer.makeModelContainer(inMemory: true))
        let store = previous?.store ?? OfflineStore(modelContainer: container)
        let engine = FakeOfflineEngine()
        let resolver = RecordingResolver(outcome)
        let flags = Flags()
        let manager = OfflineManager(
            store: store, engine: engine, resolver: resolver,
            limiterCheck: { id in
                flags.enterLimiter(id)
                await FakeOfflineEngine.hold(while: { flags.limiterIsHeld(id) }, what: "limiter check of \(id)")
                return flags.decisions[id] ?? flags.decision
            },
            wifiOnly: {
                flags.wifiOnlyEntered = true
                if flags.consumeWifiOnlyBlock() {   // one-shot: only the read the test armed blocks
                    if flags.wifiOnlyRelease.wait(timeout: .now() + 2) == .timedOut { flags.wifiOnlyTimedOut = true }
                }
                return flags.wifiOnly
            },
            isOnCellular: { flags.cellular },
            baseDirectory: base,
            gate: { videoId, channelId in
                flags.recordGateAsk(videoId, channelId)
                // Review NI2: the answer is read BEFORE the hold, so a HELD consult keeps the
                // answer that was live when it was asked. Reading it afterwards let a test
                // retroactively change a parked attempt's verdict — which is how the I1 pin came
                // to prove nothing at all. Behaviour-neutral for every test that does not hold.
                let answer = flags.gates[videoId] ?? flags.gate
                flags.recordGateCall(videoId)
                if flags.isFirstGateConsult(videoId) {
                    await FakeOfflineEngine.hold(while: { flags.gateIsHeld(videoId) },
                                                 what: "gate consult of \(videoId)")
                }
                return answer
            },
            now: {
                if let onNow = flags.onNow { flags.onNow = nil; onNow() }
                return flags.now
            },
            downloadsEnabled: { await flags.downloadsEnabled() },
            refusesOwner: { flags.refusedOwners.contains($0) },
            thumbnail: thumbnail, askIsShort: askIsShort, join: join, rejoinDelay: rejoinDelay,
            isActive: isActive)
        return Rig(manager: manager, store: store, container: container, engine: engine,
                   resolver: resolver, flags: flags, base: base)
    }

    private static let metadata = OfflineMetadata(title: "Lecture", channelName: "Channel", thumbnailUrl: nil)

    private func save(_ rig: Rig, videoId: String = lectureVideoId, audioOnly: Bool = true) async -> String {
        await rig.manager.save(videoId: videoId, quality: "360p", audioOnly: audioOnly, metadata: Self.metadata)
        return rig.persisted(videoId: videoId)?.id ?? "missing"
    }

    /// Bounded poll on a 10 s deadline (the `RecordingResolver.waitUntilCalled` shape), left at once
    /// by a cancelled task (fix r4 N-3).
    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(1)) } catch { break }
        }
        #expect(condition(), "condition never became true", sourceLocation: sourceLocation)
    }

    // MARK: - The channel playback asks about (offline review P1)

    private static let channelId = "UCmMcOjsVehVlEOteyrhjI2Q"

    /// The Save sheet stamps the PLAYER's channel — the one playback's own check asks about.
    @Test func theSaveSheetsMetadataCarriesThePlayersChannel() {
        let args = PlayerArgs(videoId: Self.lectureVideoId, title: "Lecture", channelId: Self.channelId)
        #expect(OfflineMetadata(args: args, userId: "").channelId == Self.channelId)
    }

    /// Owner 2026-12-13: a save (online by definition) asks once whether the video is a Short, so the saved copy opens
    /// in the Shorts screen offline, as on Android.
    @Test(.timeLimit(.minutes(1))) func aSaveAsksWhetherTheVideoIsAShort() async throws {
        let (asked, ask) = AsyncStream.makeStream(of: String.self)
        let rig = makeRig(.hls, askIsShort: { ask.yield($0); return true }); defer { rig.cleanUp() }
        _ = await save(rig)
        var iterator = asked.makeAsyncIterator()
        #expect(await iterator.next() == Self.lectureVideoId)
    }

    /// A copy saved before saves asked has no answer, so it opened offline in the regular player even when a Short. The
    /// launch asks about every saved video, and never waits for the answers (an ask here never returns until released).
    /// Once per process: a later `reattach` asks nothing. Its pass is awaited (`savedKindsAsk`) before the count, so a
    /// second pass cannot slip in after the assertion.
    @Test(.timeLimit(.minutes(1))) func theLaunchAsksWhetherEverySavedVideoIsAShortWithoutWaiting() async throws {
        let asked = Mutex<[String]>([])
        let released = Mutex(false)
        let rig = makeRig(.hls, askIsShort: { id in
            asked.withLock { $0.append(id) }
            await FakeOfflineEngine.hold(while: { !released.withLock { $0 } }, what: "the Shorts ask")
            return true
        }); defer { rig.cleanUp() }
        try rig.store.insert(makeOfflineItem("vidSavedOld", status: .completed, completedAt: Date()))
        try rig.store.insert(makeOfflineItem("vidSavedTwo", status: .completed, completedAt: Date()))

        await rig.manager.reattach()   // an ask it waited for would fail the hold's 10 s deadline
        released.withLock { $0 = true }
        await rig.manager.savedKindsAsk?.value
        #expect(Set(asked.withLock { $0 }) == ["vidSavedOld", "vidSavedTwo"])

        try rig.store.insert(makeOfflineItem("vidSavedThree", status: .completed, completedAt: Date()))
        await rig.manager.reattach()
        await rig.manager.savedKindsAsk?.value
        #expect(asked.withLock { $0 }.count == 2, "a second reattach asked again: \(asked.withLock { $0 })")
    }

    /// An offline launch's pass gets no answers, so it does not count: the next pass (back online) asks again, and once
    /// every kind is known no pass asks after it.
    @Test(.timeLimit(.minutes(1))) func aPassThatGotNoAnswersDoesNotCountAndTheNextAsksAgain() async throws {
        let asked = Mutex<[String]>([])
        let online = Mutex(false)
        let rig = makeRig(.hls, askIsShort: { id in
            asked.withLock { $0.append(id) }
            return online.withLock { $0 }
        }); defer { rig.cleanUp() }
        try rig.store.insert(makeOfflineItem("vidSavedOld", status: .completed, completedAt: Date()))

        await rig.manager.reattach()                       // offline: no answer
        await rig.manager.savedKindsAsk?.value
        online.withLock { $0 = true }
        await rig.manager.askSavedKinds()                  // back online
        await rig.manager.savedKindsAsk?.value
        await rig.manager.askSavedKinds()
        await rig.manager.savedKindsAsk?.value
        #expect(asked.withLock { $0 } == ["vidSavedOld", "vidSavedOld"])
    }

    /// iOS pipeline stage 5 F1: the offline player's favourite needs the duration and channel name
    /// the streaming player had (the backend refuses a blank channel), so the save carries both
    /// from the player's args onto the row.
    @Test func theSaveStampsThePlayersDurationAndChannelNameOnTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let args = PlayerArgs(videoId: Self.lectureVideoId, title: "Lecture", channelName: "Channel",
                              durationSeconds: 754)
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true,
                               metadata: OfflineMetadata(args: args, userId: ""))
        let row = try #require(rig.persisted(videoId: Self.lectureVideoId))
        #expect(row.durationSeconds == 754)
        #expect(row.channelName == "Channel")
    }

    /// Review P1: only the Save button asked about the channel, so a channel pulled after the save
    /// left the copy in place and `begin` still downloaded unfinished rows on Resume/relaunch. The
    /// save stamps the channel on the row, and `begin`, `retry` and `sweep` each ask the gate about
    /// it; a row written before V7 (nil) keeps the video-only question.
    @Test func everyGateConsultAsksAboutTheRowsChannel() async throws {
        let rig = makeRig(.failure(.allRungsFailed)); defer { rig.cleanUp() }
        var metadata = Self.metadata
        metadata.channelId = Self.channelId
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)
        #expect(rig.persisted(id: id)?.channelId == Self.channelId, "the save stamps the channel on the row")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)

        await rig.manager.retry(id)                                           // retry, then begin again
        try rig.store.insert(makeOfflineItem("vidPreV7", status: .paused))    // no channel recorded
        await rig.manager.sweep()

        let lecture = "\(Self.lectureVideoId)@\(Self.channelId)"
        #expect(rig.flags.gateAsks.filter { $0.hasPrefix(Self.lectureVideoId) } == [lecture, lecture, lecture, lecture],
                "begin, retry, begin and sweep all ask about the row's channel")
        #expect(rig.flags.gateAsks.filter { $0.hasPrefix("vidPreV7") } == ["vidPreV7@-"])
    }

    /// Exclusions at playback: a save opened with no channel (Search, a deep link, Favorites) stamps the uploader its
    /// walk answered, so the saved copy asks that channel's exclusions before it plays. A recorded channel is kept.
    @Test func aSaveWithNoChannelStampsTheUploaderItsWalkAnswered() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.resolver.uploader = Self.channelId
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.channelId == Self.channelId)

        let kept = makeRig(.hls); defer { kept.cleanUp() }
        kept.resolver.uploader = Self.channelId
        var metadata = Self.metadata
        metadata.channelId = "UCcontext"
        await kept.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)
        #expect(kept.engine.starts.count == 1, "the walk ran")
        #expect(kept.persisted(videoId: Self.lectureVideoId)?.channelId == "UCcontext")
    }

    // MARK: - Resolve path

    /// Fix r4 N-1: an audio-only save takes the plain, cache-first walk, so the common save (the
    /// player already resolved this video) sends no POST. The HLS walk is only the fallback below.
    @Test func anAudioOnlySaveTakesThePlainWalkAndTheItag140ReachesTheEngine() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        #expect(rig.resolver.calls == [.init(videoId: Self.lectureVideoId, kind: .prefetch, purpose: .prefetch,
                                             forceRefresh: false)])
        #expect(rig.engine.starts.count == 1)
        #expect(rig.engine.starts.first?.id == id)
        #expect(rig.engine.starts.first?.url.absoluteString == "https://r1/a140")
        #expect(rig.engine.starts.first?.userAgent == "UA")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// Cubic C2 / fix r4 N-1: after a step-down the plain walk answers ANDROID's `.progressive`, which
    /// has no itag 140. Only then does the save ask for the HLS shape (`requiresHLS: true`), which a
    /// step-down cannot block (the resolver half is
    /// `StreamResolverTests.anHLSWalkAfterADemotionSkipsAndroidAndYieldsTheItag140`).
    @Test func anAudioOnlySaveAnsweredWithoutItag140AsksForTheHLSWalk() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        rig.resolver.hlsOutcome = .hls
        let id = await save(rig)
        #expect(rig.resolver.calls == [
            .init(videoId: Self.lectureVideoId, kind: .prefetch, purpose: .prefetch, forceRefresh: false),
            .init(videoId: Self.lectureVideoId, kind: .prefetch, purpose: .prefetch, forceRefresh: false,
                  requiresHLS: true)])
        #expect(rig.engine.starts.count == 1)
        #expect(rig.engine.starts.first?.url.absoluteString == "https://r1/a140")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// CF-A-50 (Task 41): the save stamps its OWNER -- the account the sheet was opened under --
    /// so `LocalAccountWiper.wipeRows(of:)` can later pay that account's offline debt by uid.
    /// The library itself stays device-wide; the owner is for deletion only.
    @Test func aSaveRecordsTheAccountItWasMadeUnderAsTheRowsOwner() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        var metadata = Self.metadata
        metadata.userId = "uid-a"
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)
        #expect(rig.persisted(videoId: Self.lectureVideoId)?.userId == "uid-a")
    }

    // MARK: - Video saves: two direct files, combined on device (ANDROID's itag 18 gone, SABR only since 2026-12)

    /// The pair: the itag 140, and the video-only file at 360p, else the nearest below, else the smallest.
    /// 360p is the short side, so a Short's vertical 360x640 is 360p; of two files one size, the smaller.
    @Test func aVideoSavePicksTheItag140AndTheVideoFileAt360pOrBelow() throws {
        func file(_ width: Int, _ height: Int, _ bandwidth: Int) -> SyntheticHLS.Rendition {
            SyntheticHLS.Rendition(url: URL(string: "https://r1/\(width)x\(height)@\(bandwidth)")!, codecs: "avc1",
                                   bandwidth: bandwidth, width: width, height: height, initRange: 0...1, indexRange: 2...3,
                                   contentLength: 1)
        }
        var resolved = Resolved(stream: .hls(url: URL(string: "https://r1/m")!, isLive: false,
                                             audioOnlyURL: URL(string: "https://r1/a140")!, captionTracks: []),
                                client: .visionos, userAgent: "UA", resolvedAt: Date(), expiresAt: nil)
        resolved.videoOnly = [file(1280, 720, 9), file(640, 360, 5), file(640, 360, 4), file(256, 144, 1)]
        func pick() -> String? { OfflineManager.sources(resolved, audioOnly: false)?.video?.url.lastPathComponent }
        #expect(OfflineManager.sources(resolved, audioOnly: false)?.audio.absoluteString == "https://r1/a140")
        #expect(pick() == "640x360@4")
        resolved.videoOnly = [file(1280, 720, 9), file(426, 240, 2)]
        #expect(pick() == "426x240@2", "the nearest below")
        resolved.videoOnly = [file(640, 1138, 3), file(360, 640, 2)]            // a Short
        #expect(pick() == "360x640@2")
        resolved.videoOnly = [file(1920, 1080, 12), file(1280, 720, 9), file(1280, 720, 7)]
        #expect(pick() == "1280x720@7", "nothing at or below: the smallest size, its smaller file")
        let audio = try #require(OfflineManager.sources(resolved, audioOnly: true))
        #expect(audio.video == nil)
        resolved.videoOnly = []
        #expect(OfflineManager.sources(resolved, audioOnly: false) == nil, "no video file: nothing to save")
        resolved.videoOnly = [file(640, 360, 5)]
        resolved.stream = .progressive(url: URL(string: "https://r1/18")!, label: "360p")
        #expect(OfflineManager.sources(resolved, audioOnly: false) == nil, "no itag 140: nothing to save")
    }

    /// One resolve (the plain, cache-first walk) feeds both walks: the itag 140 first, then, once it is whole and waiting
    /// as `<id>.m4a`, the 360p video file, with no second resolve (the limiter spaces a video's resolves 30 s apart).
    /// The bar counts on across both against the whole save's size.
    @Test func aVideoSaveWalksTheAudioThenTheVideoFileFromOneResolve() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        #expect(rig.resolver.calls == [.init(videoId: Self.lectureVideoId, kind: .prefetch, purpose: .prefetch,
                                             forceRefresh: false)])
        #expect(rig.engine.starts.map(\.url.absoluteString) == ["https://r1/a140"])
        #expect(rig.persisted(id: id)?.totalBytes == 4_500, "the save's whole size, from the answer")

        try Data(count: 10).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        #expect(rig.engine.starts.map(\.url.absoluteString) == ["https://r1/a140", "https://r1/v134"])
        #expect(rig.resolver.calls.count == 1)
        #expect(rig.persisted(id: id)?.totalBytes == 4_010, "the audio half as it landed plus the video file")
        #expect(FileManager.default.fileExists(atPath: rig.directory.appending(path: "\(id).m4a").path(percentEncoded: false)))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        await rig.manager.handle(.progress(id: id, bytesWritten: 100, totalBytes: 4_000))
        #expect(rig.persisted(id: id)?.bytesWritten == 110, "the video walk counts on from the audio half")
    }

    /// The second walk's link is in memory only. After a relaunch the audio half on disk says which walk is left, and a
    /// fresh resolve walks the video file.
    @Test func aRelaunchBetweenTheTwoWalksResolvesAgainForTheVideoFile() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first, audioOnly: false)
        try Data(count: 10).write(to: first.directory.appending(path: "\(id).tmp"))
        await first.manager.pause(id)
        await first.manager.handle(.finished(id: id))                    // the final chunk raced the pause
        #expect(first.persisted(id: id)?.resumeData == nil, "the audio walk's token is spent")

        let relaunched = makeRig(.hls, relaunching: first)
        await relaunched.manager.resume(id)
        #expect(relaunched.resolver.calls.count == 1)
        #expect(relaunched.engine.starts.map(\.url.absoluteString) == ["https://r1/v134"])
    }

    /// Both halves whole: one playable mp4 with picture and sound where the store expects it, and the halves gone.
    @Test func theTwoHalvesBecomeOneMP4AndTheHalvesGo() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        await rig.manager.handle(.finished(id: id))

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        #expect(row.localPath == "\(id).mp4")
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"], "the halves stayed: \(names)")
        let asset = AVURLAsset(url: rig.directory.appending(path: "\(id).mp4"))
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty == false)
        #expect(try await asset.load(.isPlayable))
    }

    /// The halves as the walks really land them: fragmented MP4 (empty moov, moof per keyframe) whose headers also declare
    /// the full duration, so AVFoundation reads each half at twice its length (YouTube's shape; `FragmentedMP4Durations`).
    /// The video is an H.264-only file still named `.tmp`, the audio one AAC track (itag 140's shape).
    @Test func fragmentedHalvesJoinIntoOneVideoAndOneAudioTrack() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("fragmented-video", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("fragmented-audio", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        await rig.manager.handle(.finished(id: id))

        #expect(try #require(rig.persisted(id: id)).status == OfflineStatus.completed.rawValue)
        let asset = AVURLAsset(url: rig.directory.appending(path: "\(id).mp4"))
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 1)
        // The video half's real 2.1 s, not the 4.2 s its header declares. The audio half reads 1.964 s once zeroed (3.928 s
        // as declared); the joined track is that less one AAC priming (2112 samples at 8 kHz), never the declared length.
        let seconds = try await asset.load(.duration).seconds
        #expect(abs(seconds - 2.1) < 0.01, "joined \(seconds) s")
        let heard = try await #require(audio.first).load(.timeRange).duration.seconds
        #expect(abs(heard - (1.964 - 2112.0 / 8000)) < 0.01, "audio \(heard) s")
    }

    /// A join that cannot write its mp4 (a full phone; here a read-only directory) fails the row but keeps both halves
    /// and the video walk's token: the Retry resumes (the walk is whole, so its 416 finishes it) and joins again with
    /// no resolve and no download.
    @Test func aFailedJoinKeepsBothHalvesAndRetryJoinsAgainWithoutADownload() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        let directory = rig.directory.path(percentEncoded: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory)
        await rig.manager.handle(.finished(id: id))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "UNKNOWN")
        #expect(row.localPath == nil)
        #expect(row.resumeData == Data("RD".utf8), "the video walk's token went")
        var names = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasPrefix(id) }.sorted()
        #expect(names == ["\(id).m4a", "\(id).tmp"], "the halves went: \(names)")

        await rig.manager.retry(id)
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.engine.starts.count == 1, "the Retry downloaded again")
        #expect(rig.resolver.calls.count == 1, "the Retry resolved again")
        await rig.manager.handle(.finished(id: id))                       // the resume's 416 on a whole file
        #expect(rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        names = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasPrefix(id) }
        #expect(names == ["\(id).mp4"])
    }

    /// Killed mid-join: the row is still running with the video walk's token and both halves. The relaunch resumes the
    /// walk, the engine's 416 on the whole file finishes it, and the join runs again: no resolve, no download.
    @Test func aKillDuringTheJoinJoinsAgainAfterTheRelaunch() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: first.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: first.directory.appending(path: "\(id).m4a"))

        let relaunched = makeRig(.hls, relaunching: first)
        await relaunched.manager.reattach()
        #expect(relaunched.engine.resumes.map(\.id) == [id])
        #expect(relaunched.engine.starts.isEmpty)
        #expect(relaunched.resolver.calls.isEmpty)
        await relaunched.manager.handle(.finished(id: id))
        let row = try #require(relaunched.persisted(id: id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: relaunched.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"])
    }

    /// Two finishes for one row at once (a relaunch's race; a pause and resume during the join): one join, and the
    /// saved row keeps its mp4. Two joins into one name left a Saved row with no file.
    @Test func twoFinishesDuringOneJoinLeaveOneSavedFile() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        async let first: Void = rig.manager.handle(.finished(id: id))
        async let second: Void = rig.manager.handle(.finished(id: id))
        _ = await (first, second)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"], "files: \(names)")
        #expect(try await AVURLAsset(url: rig.directory.appending(path: "\(id).mp4")).load(.isPlayable))
    }

    /// A Retry whose video half is already whole joins from disk: no resume, so no 403 from a link hours dead and no
    /// re-download. (These halves cannot join, so it fails again: what matters is that it joined, offline.)
    @Test func aRetryWithBothHalvesWholeJoinsWithoutTheNetwork() async throws {
        let rig = makeRig(.hls, join: { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        #expect(rig.persisted(id: id)?.totalBytes == 4_500)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)

        await rig.manager.retry(id)
        #expect(rig.engine.resumes.isEmpty, "the Retry went to the network")
        #expect(rig.engine.starts.count == 1)
        #expect(rig.resolver.calls.count == 1)
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue, "joined again: \(row.status)")
        #expect(row.resumeData == Data("RD".utf8))
    }

    /// Killed mid-join with both halves whole (sizes the answer's own): the relaunch joins from disk, with no resume
    /// and no resolve at all.
    @Test func aRelaunchWithBothHalvesWholeJoinsFromDisk() async throws {
        let fixture = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let joinFixture: @Sendable (URL, URL, URL) async throws -> Void = { _, _, output in
            try FileManager.default.copyItem(at: fixture, to: output)
        }
        let first = makeRig(.hls, join: joinFixture); defer { first.cleanUp() }
        let id = await save(first, audioOnly: false)
        try Data(count: 500).write(to: first.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: first.directory.appending(path: "\(id).tmp"))

        let relaunched = makeRig(.hls, relaunching: first, join: joinFixture)
        await relaunched.manager.reattach()
        #expect(relaunched.engine.resumes.isEmpty)
        #expect(relaunched.engine.starts.isEmpty)
        #expect(relaunched.resolver.calls.isEmpty)
        #expect(relaunched.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: relaunched.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"])
    }

    /// The same relaunch on a plane, or on cellular with Wi-Fi only: the join needs no network, so neither the per-video
    /// gate's GET (unreachable) nor the cellular gate parks a row whose bytes are all on disk.
    @Test func aRelaunchWithBothHalvesWholeJoinsOfflineAndOnCellular() async throws {
        let fixture = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let joinFixture: @Sendable (URL, URL, URL) async throws -> Void = { _, _, output in
            try FileManager.default.copyItem(at: fixture, to: output)
        }
        let first = makeRig(.hls, join: joinFixture); defer { first.cleanUp() }
        let id = await save(first, audioOnly: false)
        try Data(count: 500).write(to: first.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: first.directory.appending(path: "\(id).tmp"))

        let relaunched = makeRig(.hls, relaunching: first, join: joinFixture)
        relaunched.flags.gate = .unreachable
        relaunched.flags.wifiOnly = true
        relaunched.flags.cellular = true
        await relaunched.manager.reattach()
        #expect(relaunched.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        #expect(try await AVURLAsset(url: relaunched.directory.appending(path: "\(id).mp4")).load(.isPlayable))
    }

    /// A video half one byte short is a walk to finish, not a join: offline (gate unreachable) or on cellular with Wi-Fi
    /// only, the relaunch parks it "Waiting" with nothing resumed.
    @Test func aShortVideoHalfStillWaitsForTheGates() async throws {
        for onCellular in [false, true] {
            let first = makeRig(.hls); defer { first.cleanUp() }
            let id = await save(first, audioOnly: false)
            try Data(count: 500).write(to: first.directory.appending(path: "\(id).m4a"))
            try Data(count: 3_999).write(to: first.directory.appending(path: "\(id).tmp"))

            let relaunched = makeRig(.hls, relaunching: first)
            if onCellular {
                relaunched.flags.wifiOnly = true
                relaunched.flags.cellular = true
            } else {
                relaunched.flags.gate = .unreachable
            }
            await relaunched.manager.reattach()
            #expect(relaunched.persisted(id: id)?.status == OfflineStatus.queued.rawValue, "on cellular: \(onCellular)")
            #expect(relaunched.engine.resumes.isEmpty, "on cellular: \(onCellular)")
        }
    }

    /// An offline Retry of a failed join whose halves are whole joins from disk: the per-video GET it cannot make does
    /// not refuse it.
    @Test func anOfflineRetryWithBothHalvesWholeJoins() async throws {
        let fixture = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let calls = Counter()
        let rig = makeRig(.hls, join: { _, _, output in
            if calls.next() == 1 { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.copyItem(at: fixture, to: output)
        }); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)

        rig.flags.gate = .unreachable
        await rig.manager.retry(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        #expect(try await AVURLAsset(url: rig.directory.appending(path: "\(id).mp4")).load(.isPlayable))
    }

    /// Out of background time (or suspended), the export stops: the row waits, running with both halves and no error,
    /// and the join runs again by itself.
    @Test func anInterruptedJoinWaitsAndJoinsAgain() async throws {
        let calls = Counter()
        let rig = makeRig(.hls, join: { video, audio, output in
            if calls.next() == 1 { throw AVError(.operationInterrupted) }
            try await OfflineManager.combine(video: video, audio: audio, into: output)
        }, rejoinDelay: .milliseconds(300)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        await rig.manager.handle(.finished(id: id))
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.running.rawValue)
        #expect(row.errorCode == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.sorted() == ["\(id).m4a", "\(id).tmp"])

        // The halves go just after the completion lands: wait for both.
        let directory = rig.directory.path(percentEncoded: false)
        await waitUntil {
            rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue
                && (try? FileManager.default.contentsOfDirectory(atPath: directory))?.filter { $0.hasPrefix(id) } == ["\(id).mp4"]
        }
    }

    /// In the background but alive (a lecture playing), interrupted joins neither count toward the cap nor run again:
    /// the join waits for the foreground, then completes.
    @Test func aBackgroundInterruptedJoinWaitsForTheForegroundAndDoesNotCount() async throws {
        let active = Flag(false), interrupting = Flag(true)
        let calls = Counter()
        let fixture = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let rig = makeRig(.hls, join: { _, _, output in
            _ = calls.next()
            if interrupting.value { throw AVError(.operationInterrupted) }
            try FileManager.default.copyItem(at: fixture, to: output)
        }, rejoinDelay: .milliseconds(20), isActive: { active.value }); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        for _ in 0..<3 { await rig.manager.handle(.finished(id: id)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue, "background interruptions counted")
        #expect(calls.next() == 4, "a join ran again in the background")

        interrupting.value = false
        active.value = true
        await waitUntil { rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue }
    }

    /// The user's Resume starts the count over: two strikes, Pause, Resume, and three more before the row fails.
    @Test func aResumeStartsTheInterruptionCountOver() async throws {
        let rig = makeRig(.hls, join: { _, _, _ in throw AVError(.operationInterrupted) },
                          rejoinDelay: .seconds(30)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        for _ in 0..<2 { await rig.manager.handle(.finished(id: id)) }
        await rig.manager.pause(id)
        await rig.manager.resume(id)                                    // joins from disk: strike one of three
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue, "the Resume kept the old strikes")
        await rig.manager.handle(.finished(id: id))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
        await rig.manager.handle(.finished(id: id))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
    }

    /// Paused inside the wait: the re-run does nothing, and the Resume joins from disk.
    @Test func aPauseInsideTheRejoinWaitLeavesTheJoinToTheResume() async throws {
        let calls = Counter()
        let fixture = try #require(Bundle.main.url(forResource: "player-fixture", withExtension: "mp4"))
        let rig = makeRig(.hls, join: { _, _, output in
            if calls.next() == 1 { throw AVError(.operationInterrupted) }
            try FileManager.default.copyItem(at: fixture, to: output)
        }, rejoinDelay: .milliseconds(50)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        await rig.manager.pause(id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        await rig.manager.resume(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        #expect(calls.next() == 3, "not exactly two joins")
        #expect(rig.engine.resumes.isEmpty, "the Resume went to the network")
    }

    /// The re-run belongs to the attempt that was interrupted. A Cancel and Retry inside the wait starts a new audio
    /// walk, and the old timer must not finish it: no move into the audio half, no token cleared, no video walk.
    @Test func anInterruptedJoinsRerunLeavesARetrysNewWalkAlone() async throws {
        let rig = makeRig(.hls, join: { _, _, _ in throw AVError(.operationInterrupted) },
                          rejoinDelay: .milliseconds(100)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        await rig.manager.cancel(id)
        await rig.manager.retry(id)
        #expect(rig.engine.starts.map(\.url.absoluteString) == ["https://r1/a140", "https://r1/a140"])
        try Data(count: 50).write(to: rig.directory.appending(path: "\(id).tmp"))   // the new audio walk, part-way
        try await Task.sleep(for: .milliseconds(400))

        #expect(!FileManager.default.fileExists(atPath: rig.directory.appending(path: "\(id).m4a").path(percentEncoded: false)))
        #expect(rig.persisted(id: id)?.resumeData == Data("RD".utf8), "the new walk's token went")
        #expect(rig.engine.starts.count == 2, "a video walk started")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// An export interrupted every time ends: the third interruption in a row fails the row, halves and token kept.
    @Test func theThirdInterruptedJoinInARowFailsTheRowKeepingTheHalves() async throws {
        let calls = Counter()
        let rig = makeRig(.hls, join: { _, _, _ in _ = calls.next(); throw AVError(.operationInterrupted) },
                          rejoinDelay: .milliseconds(1)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        await waitUntil { rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue }
        let joins = calls.next() - 1
        #expect(joins == 3)
        let row = try #require(rig.persisted(id: id))
        #expect(row.errorCode == "UNKNOWN")
        #expect(row.resumeData == Data("RD".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.sorted() == ["\(id).m4a", "\(id).tmp"])
    }

    /// A half the join cannot read fails it on every Retry: both halves and the token go, so the Retry walks anew.
    @Test func anUnreadableHalfDropsBothHalvesForAFreshWalk() async throws {
        let rig = makeRig(.hls, join: { _, _, _ in throw CocoaError(.fileReadCorruptFile) }); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 500).write(to: rig.directory.appending(path: "\(id).m4a"))
        try Data(count: 4_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.resumeData == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.isEmpty, "files: \(names)")
    }

    /// Cancel during the join: the row is cancelled and nothing of it is left on disk.
    @Test func aCancelDuringTheJoinLeavesNoFiles() async throws {
        let hold = JoinHold()
        let rig = makeRig(.hls, join: hold.join); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        async let joined: Void = rig.manager.handle(.finished(id: id))
        await waitUntil { hold.entered == 1 }
        await rig.manager.cancel(id)
        hold.held = false
        await joined
        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.isEmpty, "files: \(names)")
    }

    /// Delete during the join: the row and every file go, the join's output included.
    @Test func aDeleteDuringTheJoinLeavesNoFiles() async throws {
        let hold = JoinHold()
        let rig = makeRig(.hls, join: hold.join); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        async let joined: Void = rig.manager.handle(.finished(id: id))
        await waitUntil { hold.entered == 1 }
        await rig.manager.delete(id)
        hold.held = false
        await joined
        #expect(rig.persisted(id: id) == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.isEmpty, "files: \(names)")
    }

    /// Pause and Resume during the join: one join, one completion, and the resumed walk's own finish changes nothing.
    @Test func aPauseAndResumeDuringTheJoinCompleteOnce() async throws {
        let hold = JoinHold()
        let rig = makeRig(.hls, join: hold.join); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: rig.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: rig.directory.appending(path: "\(id).m4a"))
        async let joined: Void = rig.manager.handle(.finished(id: id))
        await waitUntil { hold.entered == 1 }
        await rig.manager.pause(id)
        await rig.manager.resume(id)
        await rig.manager.handle(.finished(id: id))                     // the resumed walk's 416, during the join
        hold.held = false
        await joined
        await rig.manager.handle(.finished(id: id))                     // and once more after it
        #expect(hold.entered == 1, "joined \(hold.entered) times")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"])
        #expect(try await AVURLAsset(url: rig.directory.appending(path: "\(id).mp4")).load(.isPlayable))
    }

    /// Killed between a join's completion and the removal of its halves: the next launch removes them.
    @Test func aRelaunchRemovesHalvesLeftBehindASavedVideo() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first, audioOnly: false)
        try Self.copyFixture("player-fixture", "mp4", to: first.directory.appending(path: "\(id).tmp"))
        try Self.copyFixture("two-audio-tracks", "m4a", to: first.directory.appending(path: "\(id).m4a"))
        await first.manager.handle(.finished(id: id))
        #expect(first.persisted(id: id)?.status == OfflineStatus.completed.rawValue)
        for name in ["\(id).tmp", "\(id).m4a", "\(id).join.mp4"] {
            try Data(count: 1).write(to: first.directory.appending(path: name))
        }

        let relaunched = makeRig(.hls, relaunching: first)
        await relaunched.manager.reattach()
        let names = try FileManager.default.contentsOfDirectory(atPath: relaunched.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) } == ["\(id).mp4"])
    }

    /// The video walk's 403 sends the row back through a fresh resolve; the bar keeps the whole audio half meanwhile.
    @Test func aRestartAfterTheAudioHalfKeepsItsBytesOnTheBar() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 10).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.resolver.calls.count == 2, "the 403 re-resolved")
        #expect(rig.persisted(id: id)?.bytesWritten == 10)
        #expect(rig.persisted(id: id)?.totalBytes == 4_010, "the half on disk plus the video file, not the new answer's 500")
    }

    /// A pause drops the in-memory video link: resumed later, the audio walk's finish resolves afresh rather than walk
    /// a link that may have expired meanwhile.
    @Test func aPausedAudioWalkResolvesTheVideoFileAfresh() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        await rig.manager.pause(id)
        await rig.manager.resume(id)
        try Data(count: 10).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        #expect(rig.resolver.calls.count == 2, "the video link came from before the pause")
    }

    /// Either walk failing reports on the row, never a saved copy. The audio half already whole stays for the Retry
    /// (like any partial) and counts in the storage footer until then.
    @Test func eitherWalkFailingFailsTheRowWithNoSavedCopy() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        await rig.manager.handle(.failed(id: id, failure: .network(resumeData: nil)))
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == "NETWORK")

        let second = makeRig(.hls); defer { second.cleanUp() }
        let other = await save(second, audioOnly: false)
        try Data(count: 10).write(to: second.directory.appending(path: "\(other).tmp"))
        await second.manager.handle(.finished(id: other))
        try Data(count: 5).write(to: second.directory.appending(path: "\(other).tmp"))
        await second.manager.handle(.failed(id: other, failure: .http(status: 500, resumeData: Data("RD".utf8))))
        let row = try #require(second.persisted(id: other))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NETWORK")
        #expect(row.localPath == nil)
        #expect(row.bytesWritten == 15, "both halves on disk count")
        #expect(!FileManager.default.fileExists(atPath: second.directory.appending(path: "\(other).mp4").path(percentEncoded: false)))
    }

    /// Cancel mid-way takes both halves with it.
    @Test func aCancelBetweenTheTwoWalksRemovesBothHalves() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        try Data(count: 10).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        try Data(count: 5).write(to: rig.directory.appending(path: "\(id).tmp"))   // the video walk's partial
        await rig.manager.cancel(id)

        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.directory.path(percentEncoded: false))
        #expect(names.filter { $0.hasPrefix(id) }.isEmpty, "files left behind: \(names)")
    }

    /// The bound: when neither answer carries the files (ANDROID's `.progressive` both times), the row fails NO_STREAM
    /// after exactly two resolves, never a loop.
    @Test func aVideoSaveWithNoFilesInEitherAnswerFailsNoStream() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true])
        #expect(rig.resolver.calls.allSatisfy { !$0.requiresMuxed }, "no save asks for the muxed itag 18")
        #expect(rig.engine.starts.isEmpty)
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NO_STREAM")
    }

    private static func copyFixture(_ name: String, _ ext: String, to url: URL) throws {
        let source = try #require(Bundle(for: RecordingResolver.self).url(forResource: name, withExtension: ext)
                                  ?? Bundle.main.url(forResource: name, withExtension: ext))
        try OfflineManager.prepareDirectory(url.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: source, to: url)
    }

    @Test func aBlockedLimiterDecisionLeavesTheItemQueuedWithARetryAndNoEngineCall() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.decision = .blocked(reason: "prefetch blocked", retryAfter: .seconds(300))
        let id = await save(rig)
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.resolver.calls.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    /// The bound: when the HLS walk still yields no itag 140, the row fails NO_STREAM after exactly
    /// two resolves (the plain walk, then the HLS walk), never a loop.
    @Test func anAudioOnlySaveWhoseHLSWalkStillLacksAudioFailsNoStream() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        let id = await save(rig)
        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true])
        #expect(rig.engine.starts.isEmpty)
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NO_STREAM")
    }

    /// Fix r5 N4-2 (controller ruling, option b): a bot check on the audio-only HLS fallback fails the
    /// row with the retryable "try again later" error instead of parking it, so no 1 s re-walk feeds
    /// the shared cooldown (the resolver records no trip for it either:
    /// `StreamResolverTests.aBotCheckedHLSWalkNeverArmsTheCooldown`). A Retry starts it over.
    @Test func aBotCheckedHLSFallbackFailsTheRowRetryablyInsteadOfParking() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        rig.resolver.hlsOutcome = .failure(.botCheck)
        let id = await save(rig)
        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true])
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "HTTP_429")
        #expect(await rig.manager.pendingRetryIds.isEmpty, "a parked row walks again in 1 s and trips again")
        #expect(rig.engine.starts.isEmpty)
    }

    /// Fix r5 N4-3: a cancel that lands while the plain walk is out must not still spend the HLS walk.
    @Test func aCancelDuringThePlainWalkSpendsNoHLSWalk() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        rig.resolver.hlsOutcome = .hls
        rig.resolver.hold(Self.lectureVideoId)
        let saving = Task { await save(rig) }
        await rig.resolver.waitUntilCalled(count: 1)                 // the plain walk is out
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)
        await rig.manager.cancel(id)
        rig.resolver.release(id: Self.lectureVideoId)
        rig.resolver.release(id: Self.lectureVideoId)                // a wrong HLS walk's own hold, if any
        _ = await saving.value

        #expect(rig.resolver.calls.map(\.requiresHLS) == [false], "the cancelled save still sent the HLS walk")
        #expect(rig.engine.starts.isEmpty)
    }

    /// Fix r5 N4-4: after a step-down, an audio-only save's FORCED walk (the 403 retry) goes straight
    /// to the HLS shape. A forced plain walk only fetched ANDROID's `.progressive` to throw it away
    /// (and cancelled a player resolve in flight through single-flight on the way).
    @Test func aSteppedDownAudioOnly403RetryAsksForTheHLSWalkDirectly() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        rig.resolver.hlsOutcome = .hls
        let id = await save(rig)
        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true])
        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))

        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true, true])
        #expect(rig.resolver.calls.last?.forceRefresh == true)
        #expect(rig.engine.starts.count == 2)
        #expect(rig.engine.starts.last?.url.absoluteString == "https://r1/a140")
    }

    /// Fix r5 N4-4, the expiry half: a cached ANDROID manifest about to expire is not refreshed with a
    /// forced plain walk first; the HLS walk is fresh by construction.
    @Test func aSteppedDownAudioOnlySaveSkipsTheExpiryRefreshForTheHLSWalk() async throws {
        let rig = makeRig(.progressive); defer { rig.cleanUp() }
        rig.resolver.hlsOutcome = .hls
        rig.flags.now = Date().addingTimeInterval(3300)               // 300 s left on the cached answer
        _ = await save(rig)

        #expect(rig.resolver.calls.map(\.requiresHLS) == [false, true])
        #expect(rig.engine.starts.first?.url.absoluteString == "https://r1/a140")
    }

    @Test func anExpiryUnderTenMinutesForcesExactlyOneRefreshBeforeTheEngine() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        // RecordingResolver answers expiresAt = now + 3600; a clock 3300 s ahead leaves 300 s.
        rig.flags.now = Date().addingTimeInterval(3300)
        _ = await save(rig)
        #expect(rig.resolver.calls.map(\.forceRefresh) == [false, true])
        #expect(rig.engine.starts.count == 1)
    }

    /// CF-D-9 reverse direction: a save during an active cooldown never becomes a failed row.
    @Test func aResolverCooldownKeepsTheItemQueuedWithARetryAtTheCooldownEnd() async throws {
        let rig = makeRig(.failure(.cooldown(until: Date().addingTimeInterval(1800)))); defer { rig.cleanUp() }
        let id = await save(rig)
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == nil)
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    /// Review F2, app side: a bot-checked muxed walk now fails overall with `.botCheck` (the
    /// walk-end trip armed the persisted cooldown). The row must stay queued with a retry —
    /// never a failed NOT_SAVEABLE/NO_STREAM row. The parked retry's own resolve then hits the
    /// resolver's cooldown self-gate (zero network) and the `.cooldown` arm reschedules it at
    /// the cooldown's exact end.
    @Test func aBotCheckedVideoSaveStaysQueuedWithARetryNeverFailed() async throws {
        let rig = makeRig(.failure(.botCheck)); defer { rig.cleanUp() }
        let id = await save(rig, audioOnly: false)
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == nil)
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    @Test func aTransportFailureFailsWithNetwork() async throws {
        let rig = makeRig(.failure(.transport("boom"))); defer { rig.cleanUp() }
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == "NETWORK")
    }

    // MARK: - 403 handling (DownloadWorker.kt:266-276 parity)

    @Test func aFirst403ReResolvesForcedAndRestartsASecondFailsHTTP403() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.resolver.calls.map(\.forceRefresh) == [false, true])
        #expect(rig.engine.starts.count == 2)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.engine.starts.count == 2)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == "HTTP_403")
    }

    /// Cubic R7-6: `reResolvedAfter403` was spent BEFORE the forced resolve ran, so a limiter that
    /// parked that resolve threw the intent away — the timer's `begin` re-entered with
    /// `forceRefresh: false`, an audio-only save was served the DEAD URL straight back out of
    /// `ManifestCache`, and the next 403 hard-failed instead of re-resolving. The intent survives
    /// the park, and it is spent only when a forced walk actually answered.
    ///
    /// A user Resume stands in for the timer's expiry: both re-enter `begin`, which is where the
    /// `forceRefresh: false` came from, and the park's own 300 s clock is the slow half.
    @Test func aParked403ReResolveIsStillForcedWhenItFinallyRuns() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        rig.flags.decision = .blocked(reason: "prefetch blocked", retryAfter: .seconds(300))

        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.resolver.calls.count == 1, "the re-resolve never ran — the limiter parked it")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        #expect(await rig.manager.pendingRetryIds == [id])

        rig.flags.decision = .allowed
        await rig.manager.resume(id)

        #expect(rig.resolver.calls.map(\.forceRefresh) == [false, true],
                "the cache bypass must survive the park, or the dead URL comes straight back")
        #expect(rig.engine.starts.count == 2)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        // And it is spent exactly once: the next 403 fails the row rather than resolving again.
        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.resolver.calls.count == 2)
        #expect(rig.persisted(id: id)?.errorCode == "HTTP_403")
    }

    /// Cubic R9-4: the handler re-entered `resolveAndStart` with NO claim of its own, so it adopted
    /// whatever attempt was live. On a background-events relaunch whose pending chunk 403s, its
    /// write hop is exactly where `reattach()` re-queues the same row and `schedule()` → `begin`
    /// claims it — one row, two drivers: a wasted rate-limited InnerTube POST in one ordering, a
    /// released claim under a live walk in the other. The handler is a CALLER of the one start
    /// funnel now, so the row is claimed once and resolved once.
    @Test func aRelaunch403ThatBeatsReattachResolvesTheRowExactlyOnce() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first)
        #expect(first.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        // The relaunch: the session's pending 403 is delivered before either `reattach()` caller
        // has run, so nothing holds a claim when the handler starts.
        let rig = makeRig(.hls, relaunching: first)
        await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        await rig.manager.reattach()

        #expect(rig.resolver.calls.map(\.forceRefresh) == [true],
                "one forced re-resolve for the row, not one per driver")
        #expect(rig.engine.starts.map(\.id) == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// Cubic R9-9, the same funnel's cheaper half: a cancel landing inside the handler's flight
    /// still spent a resolve, because nothing checked currency before the limiter and the InnerTube
    /// POST — and the recorded `.prefetch` attempt then parked the user's next Retry of that video
    /// for up to 30 s. `begin`'s claim, re-read and transition guard now sit in front of the spend.
    ///
    /// Scripted, not raced: the cancel parks inside `engine.cancel` (past its own row read, before
    /// it drops the claim) so the row still reads `.running` when the 403 arrives, and the restart
    /// parks in the kill-switch consult — the first thing `begin` does after claiming — so the
    /// cancel completes while it is suspended there.
    @Test func aCancelInsideThe403HandlersFlightSpendsNoResolve() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        let id = await save(rig)
        let resolvesAfterTheSave = rig.resolver.calls.count
        let limiterCallsAfterTheSave = flags.limiterCalls

        rig.engine.cancelHeld = [id]
        let cancelTask = Task { await rig.manager.cancel(id) }
        await waitUntil { rig.engine.cancelEntered.contains(id) }

        flags.killSwitchHeld = true
        flags.downloadsEnabled = { @Sendable in
            _ = flags.countKillSwitchCall()
            await FakeOfflineEngine.hold(while: { flags.killSwitchHeld }, what: "kill-switch consult")
            return true
        }
        let handled = Task {
            await rig.manager.handle(.failed(id: id, failure: .http(status: 403, resumeData: nil)))
        }
        await waitUntil { flags.killSwitchCalls == 1 }
        rig.engine.cancelHeld = []
        await cancelTask.value
        flags.killSwitchHeld = false
        await handled.value

        #expect(rig.resolver.calls.count == resolvesAfterTheSave, "a cancelled row spends no re-resolve")
        #expect(flags.limiterCalls == limiterCallsAfterTheSave, "nor a rate-limited attempt")
        #expect(rig.engine.starts.count == 1, "and no second walk")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
    }

    /// A transient 5xx/416 is a NETWORK failure with the `.tmp` still on disk, so the row must keep
    /// the resume token: `retry` → `begin` resumes only when the row carries one, and `engine.start`
    /// deletes the partial — a 503 used to throw away the whole download.
    @Test func aTransientHttpFailureKeepsTheResumeTokenSoTheRetryContinues() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.gate = .allowed   // retry re-consults the per-video gate (gstack P0)
        let id = await save(rig)
        try Data(repeating: 7, count: 500).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.failed(id: id, failure: .http(status: 503, resumeData: Data("RD".utf8))))
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NETWORK")
        #expect(row.resumeData == Data("RD".utf8), "without the token the retry restarts the walk from zero")
        #expect(row.bytesWritten == 500, "this failure kept its partial, so the footer still counts it")

        await rig.manager.retry(id)
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.engine.starts.count == 1, "the retry continues the walk, it does not re-start it")
    }

    /// The 416 leftover from `86affdc8` (= re-review RR-m3): 416 is the ONE http failure whose
    /// partial the engine has already deleted (its one-time clean restart, `ProgressiveEngine`
    /// R6-3) — so unlike every other transient status the row's `bytesWritten` no longer describes
    /// anything on disk, and the Saved row's bar read near-full (and the storage footer counted
    /// bytes that were gone) until the restarted walk's first tick. Fixed at the `fail()` funnel,
    /// which now reads the `.tmp`'s own size; the 503 test above pins the other direction.
    @Test func a416ZeroesTheByteCountBecauseTheEngineDroppedThePartial() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 900, totalBytes: 1_000))
        await rig.manager.handle(.failed(id: id, failure: .http(status: 416, resumeData: nil)))
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NETWORK")
        #expect(row.resumeData == nil)
        #expect(row.bytesWritten == 0, "the partial is gone, so the bar must not still read 900")
    }

    @Test func a429FailsHTTP429() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.failed(id: id, failure: .http(status: 429, resumeData: nil)))
        #expect(rig.persisted(id: id)?.errorCode == "HTTP_429")
    }

    /// Cubic r3 Part A review (Minor): a 429 threw its partial away the way a 5xx used to. The
    /// `.tmp` is untouched by a throttle response, so the token rides the failure like every other
    /// `.http` arm and the retry continues the walk instead of re-downloading the file.
    @Test func a429KeepsTheResumeTokenSoTheRetryContinuesTheWalk() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.gate = .allowed
        let id = await save(rig)
        await rig.manager.handle(.failed(id: id, failure: .http(status: 429, resumeData: Data("RD".utf8))))
        let row = try #require(rig.persisted(id: id))
        #expect(row.errorCode == "HTTP_429")
        #expect(row.resumeData == Data("RD".utf8), "without the token the retry restarts the walk from zero")

        await rig.manager.retry(id)
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.engine.starts.count == 1, "the retry continues the walk, it does not re-start it")
    }

    // MARK: - Pause / resume / cancel / delete

    @Test func pauseCapturesResumeDataAndResumeHandsItBackWithoutReResolving() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 500, totalBytes: 1_000))
        await rig.manager.pause(id)
        #expect(rig.engine.pauses == [id])
        let paused = try #require(rig.persisted(id: id))
        #expect(paused.status == OfflineStatus.paused.rawValue)
        #expect(paused.resumeData == Data("RD".utf8))
        #expect(paused.bytesWritten == 500)

        await rig.manager.resume(id)
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.engine.resumes.first?.resumeData == Data("RD".utf8))
        #expect(rig.resolver.calls.count == 1)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    @Test func cancelStopsTheTaskAndZeroesTheBytes() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 500, totalBytes: 1_000))
        await rig.manager.cancel(id)
        #expect(rig.engine.cancels == [id])
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.cancelled.rawValue)
        #expect(row.bytesWritten == 0)
        #expect(row.resumeData == nil)
    }

    /// Cubic R7-4: `cancel` read `.running`, awaited `engine.cancel`, and a `.finished` that landed
    /// inside that hop moved the bytes into place and wrote `.completed`. `removeFiles` then
    /// unlinked the finished copy while `(completed, .cancel)` silently refused — a Saved row whose
    /// `localPath` named nothing, still counting its bytes in the storage footer. The user asked for
    /// this copy to go: a row that completed under the cancel becomes the delete it already is.
    @Test func aCancelThatRacesTheCompletionRemovesTheFinishedCopyAndItsRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        rig.engine.cancelHeld = [id]
        let cancelTask = Task { await rig.manager.cancel(id) }
        await waitUntil { rig.engine.cancelEntered.contains(id) }

        try Data(repeating: 7, count: 1_024).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))   // the completion wins the race
        #expect(rig.persisted(id: id)?.status == OfflineStatus.completed.rawValue)

        rig.engine.cancelHeld = []
        await cancelTask.value

        #expect(rig.persisted(id: id) == nil, "never a Saved row whose file the cancel already deleted")
        let file = OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: rig.directory.appending(path: "\(id).tmp").path(percentEncoded: false)))
    }

    @Test func retryRequeuesAFailedRowAndResolvesAgain() async throws {
        let rig = makeRig(.failure(.allRungsFailed)); defer { rig.cleanUp() }
        rig.flags.gate = .allowed   // retry re-consults the per-video gate (gstack P0)
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
        rig.resolver.outcome = .hls
        await rig.manager.retry(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == nil)
        #expect(rig.engine.starts.count == 1)
    }

    // MARK: - The per-video gate on retry (gstack P0 — fail-CLOSED, the Save affordance's table)

    /// `retry` started a full from-zero save with no `offlineAllowed` consult, and nothing else
    /// revalidates a failed/cancelled row — so an admin flipping the flag off (fork C's same-day
    /// remedy) had no path that stopped the re-download. A refusing gate takes the row and its
    /// partial with it: a failed row has nothing worth keeping, and a revoked gate removes copies.
    @Test(arguments: [GateAnswer.notAllowed, GateAnswer.gone])
    func aRetryWhoseGateRefusesDeletesTheRowAndItsPartial(gate: GateAnswer) async throws {
        let rig = makeRig(.failure(.allRungsFailed)); defer { rig.cleanUp() }
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue)
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        let tmp = rig.directory.appending(path: "\(id).tmp")
        try Data("partial".utf8).write(to: tmp)
        rig.resolver.outcome = .hls
        rig.flags.gate = gate

        await rig.manager.retry(id)

        #expect(rig.persisted(id: id) == nil, "a revoked gate removes the row, not just the start")
        #expect(!FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)))
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.resolver.calls.count == 1, "the refused retry never resolved")
    }

    /// `unreachable` is no answer, not a "no": the retry is refused (fail-closed for SAVING) and
    /// the row stays failed with whatever is on disk — never deleted on a transport error.
    ///
    /// Cubic R5-3: it used to return with NO state change at all, which is exactly the situation a
    /// row failed with "Network error. Check your connection" already leaves the user in — the
    /// Retry button read as broken. The status and the partial are untouched; the error code
    /// becomes the network one, which is what the row's caption renders.
    @Test func aRetryWithAnUnreachableGateIsRefusedAndTheRowStaysFailed() async throws {
        let rig = makeRig(.failure(.allRungsFailed)); defer { rig.cleanUp() }
        let id = await save(rig)
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        let tmp = rig.directory.appending(path: "\(id).tmp")
        try Data("partial".utf8).write(to: tmp)
        rig.resolver.outcome = .hls
        rig.flags.gate = .unreachable

        await rig.manager.retry(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue, "the refusal changes no status")
        #expect(row.errorCode == "NETWORK", "a refused retry must leave the reason on the row")
        #expect(FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)))
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.resolver.calls.count == 1)
    }

    // MARK: - The per-video gate at `begin` (adversarial r1 P0-2 — every start, one funnel)

    /// `begin` consulted the kill-switch and the cellular gate but never `offlineAllowed`, so every
    /// start that is not a Retry — a scheduler pick, a user Resume, `reattach()`'s re-queue, the
    /// cellular re-open, the kill-switch kick — began writing bytes on authorization that could be
    /// hours stale. `.unreachable` is no answer, so the row waits: `.queued` ("Waiting"), no error
    /// code, a timer. This is also the fakes half of P1-2 — the live rigs used to assert a save
    /// COMPLETING under exactly this gate answer.
    @Test func aStartWhoseGateIsUnreachableParksTheRowInsteadOfWalking() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.gate = .unreachable

        let id = await save(rig)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue, "no answer is wait-don't-skip, never a start")
        #expect(row.errorCode == nil, "waiting is not an error")
        #expect(await rig.manager.pendingRetryIds == [id], "and it must actually be on a timer")
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.resolver.calls.isEmpty, "the refusal lands before the resolve, not after it")
        #expect(rig.flags.gateCalls == [Self.lectureVideoId])
        #expect(SavedRowText.captionKey(status: .queued, errorCode: row.errorCode) == "offline_status_queued")
    }

    /// Review m-1: `.unreachable` parks, and a user Resume on an ALREADY-parked row rewrites the
    /// `.queued`/no-code state it already has — so the Resume button (the action matrix offers it
    /// for a queued row) did nothing visible, indefinitely. A USER-initiated refusal now leaves the
    /// reason on the row, exactly as the cellular-gate and Retry refusals do; NETWORK is the
    /// accurate WHAT, since what failed is reaching the gate at all. The note lands AFTER the park,
    /// because the park itself clears the code (RR-I1).
    @Test func aResumeOnAnAlreadyParkedRowUnderAnUnreachableGateLeavesTheReasonOnTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.gate = .unreachable
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == nil, "a scheduler pick stays silent — Waiting is honest")

        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue, "still waiting, and still on a timer")
        #expect(row.errorCode == "NETWORK", "a user action that appears to do nothing must leave a trace")
        #expect(SavedRowText.captionKey(status: .queued, errorCode: row.errorCode) == "offline_error_network")
        #expect(rig.engine.starts.isEmpty)
    }

    /// Review I2 + NI1: a per-video refusal FAILS the row — it neither deletes it (I2: telling
    /// backend drift from a real revocation needs the sweep's whole-library evidence) nor parks it
    /// on a timer (NI1: a parked row only ages, so it stays the oldest and walls the queue behind it).
    /// `.failed` is the state the scheduler skips and the belted sweep collects; the caption is the
    /// existing refusal copy, and the resume token rides along so a transient drift costs no
    /// re-download.
    @Test(arguments: [GateAnswer.notAllowed, GateAnswer.gone])
    func aStartWhoseGateRefusesFailsTheRowAndDeletesNothing(gate: GateAnswer) async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidRevoked0", resumeData: Data("RD".utf8))
        try rig.store.insert(item)
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        let tmp = rig.directory.appending(path: "\(item.id).tmp")
        try Data("partial".utf8).write(to: tmp)
        rig.flags.gate = gate

        await rig.manager.schedule()

        let row = try #require(rig.persisted(id: item.id), "an unbelted per-row delete is the mass-delete vector")
        #expect(row.status == OfflineStatus.failed.rawValue)
        #expect(row.errorCode == "NOT_SAVEABLE", "the WHAT the failed caption already carries — never a why")
        #expect(SavedRowText.captionKey(status: .failed, errorCode: row.errorCode) == "offline_not_saveable")
        #expect(row.resumeData == Data("RD".utf8), "a transient drift that clears must not cost a re-download")
        #expect(await rig.manager.pendingRetryIds.isEmpty, "a refused row waits for the sweep or a Retry, not a timer")
        #expect(FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)), "the partial waits for the belted sweep")
        #expect(rig.engine.starts.isEmpty, "fail-closed still holds: nothing is written")
        #expect(rig.resolver.calls.isEmpty)
    }

    /// The other half of I2: one refused row must not take its neighbours with it. `delete` ends in
    /// `schedule()`, so a deleting `begin` re-entered itself once per queued row — the cascade.
    @Test func aRefusedStartLeavesEveryOtherQueuedRowAlone() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for index in 0..<3 {
            let item = makeOfflineItem("vidDrift\(index)", title: "Lecture \(index)")
            try rig.store.insert(item)
        }
        rig.flags.gate = .notAllowed   // the boxed-Boolean drift: every row answers the same way

        await rig.manager.schedule()

        #expect(rig.rowCount() == 3, "a drifted answer must not walk the queue deleting partials")
        #expect(rig.engine.starts.isEmpty)
    }

    /// Review NI1: a per-video verdict is not a wall. `schedule()` picks the OLDEST queued row, and
    /// a row parked on a timer only ages — so a revoked head row was re-picked every 60 s forever
    /// and every younger queued row sat at "Waiting" with no bytes and no error until a sweep
    /// deleted the offender (never, while the app stays foregrounded). Mirrors
    /// `aLimiterBlockedHeadRowDoesNotStarveAYoungerQueuedRow` one wall over: failing the head row
    /// frees the slot AND re-runs the scheduler, and `schedule()` never picks a failed row again.
    @Test func aRefusedHeadRowDoesNotStarveAYoungerQueuedRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        func insert(_ videoId: String, ageInSeconds: TimeInterval) throws -> String {
            let item = makeOfflineItem(videoId, title: videoId,
                                       createdAt: rig.flags.now.addingTimeInterval(-ageInSeconds))
            try rig.store.insert(item)
            return item.id
        }
        let head = try insert("vidRefused0", ageInSeconds: 60)     // the oldest: schedule() picks it first
        let younger = try insert("vidAllowed0", ageInSeconds: 0)
        rig.flags.gates = ["vidRefused0": .notAllowed, "vidAllowed0": .allowed]

        await rig.manager.schedule()

        #expect(rig.engine.starts.map(\.id) == [younger], "a per-video refusal must not wall the queue behind it")
        #expect(rig.persisted(id: younger)?.status == OfflineStatus.running.rawValue)
        let refused = try #require(rig.persisted(id: head), "refused is not deleted — that is the sweep's call")
        #expect(refused.status == OfflineStatus.failed.rawValue)
        #expect(refused.errorCode == "NOT_SAVEABLE")
        #expect(await rig.manager.pendingRetryIds.isEmpty, "and it must not sit on a timer that re-picks it")
    }

    /// Review I1: the gate GET is a THIRD await inside `begin`'s claim window, and the park dropped
    /// `active` unconditionally (`scheduleRetry`'s first statement) instead of through `release` —
    /// so a cancel plus a retry that re-claims the row INSIDE the gate await had its claim stripped
    /// by the older attempt's park, and its own `stillCurrent` then discarded its continuation:
    /// the user's Retry did nothing for 60 s. Same finding as
    /// `aRefusedStartNeverStripsANewerAttemptsClaim`, one await further in; that test only drives
    /// the kill-switch path, so it never saw this one.
    @Test func aParkedStartNeverStripsANewerAttemptsClaim() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        // The first consult CAPTURES `.unreachable` when it is asked and then holds, so the flip to
        // `.allowed` below cannot retroactively rescue it — the stale attempt really does reach
        // `scheduleRetry`, which is what review NI2 found this pin was not doing.
        flags.gate = .unreachable
        flags.gateHeld = [Self.lectureVideoId]

        let saveTask = Task { await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p",
                                                     audioOnly: true, metadata: Self.metadata) }
        await waitUntil { flags.gateCalls.count == 1 }
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)

        await rig.manager.cancel(id)                     // drops the first attempt's claim
        flags.gate = .allowed                            // the retry's own consults allow
        rig.resolver.hold(Self.lectureVideoId)           // park the new attempt inside its resolve
        let retryTask = Task { await rig.manager.retry(id) }
        await rig.resolver.waitUntilCalled(count: 1)

        flags.gateHeld = []                              // the park continuation runs now
        await saveTask.value
        rig.resolver.release(id: Self.lectureVideoId)
        await retryTask.value

        #expect(rig.engine.starts.map(\.id) == [id],
                "the retry's claim must survive the older attempt's park")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
        #expect(await rig.manager.pendingRetryIds.isEmpty,
                "and the stale attempt must not arm a timer over a row that is already running")
    }

    /// Cubic R7-11: `retryNow` nil'd `retries[id]` unconditionally, so a timer already past its
    /// cancellation check untracked the timer that REPLACED it — the replacement then sat outside
    /// `pendingRetryIds` (so `schedule()` could pick the very row it parks, bypassing the park) and
    /// outside `forget`'s reach, leaking a live `Task` running a `schedule()` of its own.
    ///
    /// Driven through `retryNow` directly: the window is between a timer's own cancellation check
    /// and its hop onto the actor, and the replacement cancels the timer on every path a rig can
    /// script — so the stale call is the seam, exactly as `handle(_:)` is for engine events.
    @Test func aStaleRetryTimerNeverUntracksTheOneThatReplacedIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.decision = .blocked(reason: "prefetch blocked", retryAfter: .seconds(300))
        let id = await save(rig)                     // parks under attempt 1
        #expect(await rig.manager.pendingRetryIds == [id])
        await rig.manager.resume(id)                 // re-claims and parks again, under attempt 2
        #expect(await rig.manager.pendingRetryIds == [id])

        rig.flags.decision = .allowed                // whatever gets through the park now starts
        await rig.manager.retryNow(id, 1)            // the timer attempt 2 replaced, arriving late

        #expect(await rig.manager.pendingRetryIds == [id],
                "the replacement timer must stay tracked, or nothing can cancel it")
        #expect(rig.engine.starts.isEmpty, "and the row it parks must not be picked behind its back")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
    }

    /// The cellular gate re-opening is a START. It used to walk straight into `resolveAndStart` on
    /// whatever authorization the save was granted under, however long ago the Wi-Fi-only park was.
    @Test func theCellularGateReOpeningConsultsThePerVideoGate() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.flags.gateCalls.isEmpty,
                "a row the CELLULAR gate refuses writes no bytes, so it needs no authorization and costs no GET")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)

        rig.flags.gate = .notAllowed   // revoked while the phone sat on cellular
        rig.flags.cellular = false
        await rig.manager.gateDidChange()

        #expect(rig.flags.gateCalls == [Self.lectureVideoId], "the re-open is a start, and a start asks")
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.failed.rawValue, "refused, failed, not deleted (I2/NI1)")
    }

    /// The kill-switch kick (`kickAfterConfigRefresh()` -> `gateDidChange()`, after the
    /// remote-config refresh flips it back on) is the same shape: rows queued through an
    /// off-window are started by it, and the switch coming back says nothing about whether those
    /// videos are still saveable.
    @Test func theKillSwitchKickConsultsThePerVideoGate() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.downloadsEnabled = { false }
        let item = makeOfflineItem("vidQueued00")
        try rig.store.insert(item)

        await rig.manager.kickAfterConfigRefresh()
        #expect(rig.flags.gateCalls.isEmpty, "the kill-switch is consulted first and refuses silently")

        rig.flags.downloadsEnabled = { true }
        rig.flags.gate = .notAllowed
        await rig.manager.kickAfterConfigRefresh()

        #expect(rig.flags.gateCalls == ["vidQueued00"])
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: item.id)?.status == OfflineStatus.failed.rawValue, "refused, failed, not deleted (I2/NI1)")
    }

    /// `reattach()`'s orphan re-queue is the staleest start of all — the authorization is from
    /// whenever the previous launch saved the row — and it takes `begin`'s RESUME leg, which walks
    /// bytes without resolving anything. It must ask too.
    @Test func theReattachRequeueConsultsThePerVideoGate() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidOrphan0D", title: "t", status: .running,
                                   resumeData: Data("RD".utf8))
        try rig.store.insert(item)
        rig.engine.live = []
        rig.flags.gate = .notAllowed

        await rig.manager.reattach()

        #expect(rig.flags.gateCalls == ["vidOrphan0D"])
        #expect(rig.engine.resumes.isEmpty, "the resume leg walks bytes like any other start")
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: item.id)?.status == OfflineStatus.failed.rawValue, "refused, failed, not deleted (I2/NI1)")
        #expect(rig.persisted(id: item.id)?.resumeData == Data("RD".utf8), "and its resume point is untouched")
    }

    /// R5-3, the other refusal: a user Resume the cellular gate refuses left the row EXACTLY as it
    /// was — Paused, no error, nothing started — so the Resume button read as broken too. The
    /// status is untouched (a paused row is still paused, waiting for the user) and the row gets
    /// the network code; there is no Wi-Fi-only paused wording in the catalog to prefer.
    @Test func aResumeTheCellularGateRefusesLeavesTheReasonOnTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        rig.flags.wifiOnly = true
        rig.flags.cellular = true

        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.paused.rawValue)
        #expect(row.errorCode == "NETWORK", "a refused Resume must leave a trace on the row")
        #expect(rig.engine.resumes.isEmpty)
    }

    /// Cubic R6-1 (the R5-3 regression): `note()` wrote an error code and only `retry()` ever
    /// cleared one, while `captionKey` prefers a code over ANY status — so a row that resumed
    /// successfully after a refused Resume rendered "Network error. Check your connection" while it
    /// downloaded, and permanently after it completed. Work actually starting is what makes the old
    /// reason stale.
    @Test func aRowThatResumesAfterARefusedResumeLosesTheStaleErrorCode() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        await rig.manager.resume(id)                       // refused: the row now carries NETWORK
        #expect(rig.persisted(id: id)?.errorCode == "NETWORK")

        rig.flags.cellular = false                         // the user joins Wi-Fi and taps Resume
        await rig.manager.resume(id)

        let running = try #require(rig.persisted(id: id))
        #expect(running.status == OfflineStatus.running.rawValue)
        #expect(running.errorCode == nil, "a running row cannot still be captioned with why it once refused")
        #expect(SavedRowText.captionKey(status: .running, errorCode: running.errorCode) == "offline_status_saving")

        try Data(repeating: 7, count: 128).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))

        let done = try #require(rig.persisted(id: id))
        #expect(done.status == OfflineStatus.completed.rawValue)
        #expect(done.errorCode == nil)
        #expect(SavedRowText.captionKey(status: .completed, errorCode: done.errorCode) == "offline_status_completed")
    }

    /// Cubic R6-2: a user Resume that lands on a limiter delay/block, a resolver cooldown or a
    /// bot-check parked the row on a timer — but `schedule()` picks `.queued` rows ONLY, so a row
    /// still reading `.paused` was dropped: no start, no retry, no error, exactly the broken-button
    /// shape R5-3 set out to remove. Wait-don't-skip, like a save: the row goes to "Waiting" and
    /// the timer picks it up.
    @Test(arguments: [Decision.delayed(.seconds(30), reason: "prefetch delayed"),
                      Decision.blocked(reason: "prefetch blocked", retryAfter: .seconds(300))])
    func aResumeTheLimiterParksBecomesQueuedRatherThanBeingDropped(decision: Decision) async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        // A paused row WITH resume data takes `begin`'s resume leg, which never consults the
        // limiter; the row that reaches `resolveAndStart` is the one whose pause landed during the
        // resolve, i.e. one with no token yet.
        rig.store.item(id: id)?.resumeData = nil
        try rig.store.save()
        rig.flags.decision = decision

        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue, "a parked Resume must read Waiting, not Paused")
        #expect(row.errorCode == nil, "waiting is not an error")
        #expect(await rig.manager.pendingRetryIds == [id], "and it must actually be on a timer")
        #expect(SavedRowText.captionKey(status: .queued, errorCode: row.errorCode) == "offline_status_queued")
    }

    /// Re-review RR-I1: R6-1 (work STARTING clears the code) and R6-2 (a parked Resume becomes
    /// `.queued`) are individually green and jointly broken — a park is not a start, so the code
    /// noted by the Wi-Fi-only refusal rode the promotion, and `captionKey` lets any non-nil code
    /// outrank any status. The row sat "Waiting" while rendering "Network error. Check your
    /// connection", for as long as the limiter or resolver cooldown kept re-parking it.
    @Test func aParkedResumeDropsTheReasonTheEarlierRefusalNoted() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        // No token: the row whose pause landed during the resolve, which is the one that reaches
        // `resolveAndStart` (and therefore the limiter) on Resume.
        rig.store.item(id: id)?.resumeData = nil
        try rig.store.save()
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        await rig.manager.resume(id)                       // refused: the row now carries NETWORK
        #expect(rig.persisted(id: id)?.errorCode == "NETWORK")

        rig.flags.cellular = false                         // the user joins Wi-Fi and taps Resume
        rig.flags.decision = .delayed(.seconds(30), reason: "prefetch delayed")
        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue)
        #expect(row.errorCode == nil, "parking is not an error and the old reason is stale")
        #expect(SavedRowText.captionKey(status: .queued, errorCode: row.errorCode) == "offline_status_queued")
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    /// Batch A review SR-m2: the same RR-I1 drop through the OTHER mouth. `resume()` admits
    /// `.queued` rows as well as `.paused` ones, and `scheduleRetry`'s write guard was
    /// paused-only — so a queued row that had been noted by a refusal kept the stale code through
    /// its park. The guard admits both; this is the queued half of it.
    @Test func aQueuedRowParkedAfterARefusedResumeAlsoDropsTheStaleReason() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidQueuedRR")
        try rig.store.insert(item)
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        await rig.manager.resume(item.id)                  // refused: the row now carries NETWORK
        #expect(rig.persisted(id: item.id)?.errorCode == "NETWORK")

        rig.flags.cellular = false                         // the user joins Wi-Fi and taps Resume
        rig.flags.decision = .delayed(.seconds(30), reason: "prefetch delayed")
        await rig.manager.resume(item.id)

        let row = try #require(rig.persisted(id: item.id))
        #expect(row.status == OfflineStatus.queued.rawValue)
        #expect(row.errorCode == nil, "a queued row's park drops the stale reason too")
        #expect(await rig.manager.pendingRetryIds == [item.id])
        #expect(SavedRowText.captionKey(status: .queued, errorCode: row.errorCode) == "offline_status_queued")
    }

    /// The same drop through the resolver's own cooldown arm (CF-D-9's direction).
    @Test func aResumeIntoAResolverCooldownBecomesQueuedRatherThanBeingDropped() async throws {
        let rig = makeRig(.failure(.cooldown(until: Date().addingTimeInterval(1800))))
        defer { rig.cleanUp() }
        // A row the user paused mid-resolve: `.paused`, no token, so Resume takes the resolve leg.
        let item = makeOfflineItem(Self.lectureVideoId, status: .paused)
        try rig.store.insert(item)
        let id = item.id

        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue)
        #expect(row.errorCode == nil)
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    /// The preserve clause (fork D): the kill-switch refusal NEVER announces itself, so the same
    /// Resume under an off switch leaves the row completely untouched.
    @Test func aResumeTheKillSwitchRefusesStaysSilent() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        rig.flags.downloadsEnabled = { false }

        await rig.manager.resume(id)

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.paused.rawValue)
        #expect(row.errorCode == nil, "the kill-switch governs saving silently")
        #expect(rig.engine.resumes.isEmpty)
    }

    @Test func aFinishedDownloadLandsAtTheRelativePathAndReadsCompletedOnReRead() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        let bytes = Data(repeating: 7, count: 4_321)
        try bytes.write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        #expect(row.localPath == "\(id).m4a")
        #expect(row.bytesWritten == 4_321)
        #expect(row.completedAt != nil)
        let file = OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: rig.directory.appending(path: "\(id).tmp").path(percentEncoded: false)))
    }

    @Test func eventsFromTheEngineStreamReachTheManager() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        rig.engine.emit(.progress(id: id, bytesWritten: 42, totalBytes: 100))
        await waitUntil { rig.store.item(id: id)?.bytesWritten == 42 }
        #expect(rig.store.item(id: id)?.totalBytes == 100)
    }

    /// Cubic R4-8 moved the 2 Hz throttle from the `store.save()` to the whole main-actor hop (the
    /// hop's other half is a `store.item(id:)` predicate fetch, run per engine packet). The fetch
    /// count itself has no seam to assert against — `OfflineStore` is a concrete final class and a
    /// protocol over one implementation is not worth the abstraction — so what this pins is the
    /// cadence the hop now rides: one row write per window, none inside it, unchanged from before.
    @Test func progressPersistsAtMostOncePerThrottleWindow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 100, totalBytes: 1_000))
        #expect(rig.persisted(id: id)?.bytesWritten == 100)

        await rig.manager.handle(.progress(id: id, bytesWritten: 200, totalBytes: 1_000))
        await rig.manager.pause(id)   // its own save() would flush a tick that got through
        #expect(rig.persisted(id: id)?.bytesWritten == 100, "a tick inside the window persists nothing")

        await rig.manager.resume(id)
        rig.flags.now = rig.flags.now.addingTimeInterval(1)
        await rig.manager.handle(.progress(id: id, bytesWritten: 300, totalBytes: 1_000))
        #expect(rig.persisted(id: id)?.bytesWritten == 300, "the next window persists exactly as before")
    }

    @Test func deleteRemovesTheFileThenTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        try Data("x".utf8).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))
        let file = OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        await rig.manager.delete(id)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(rig.persisted(id: id) == nil)
        #expect(rig.rowCount() == 0)
    }

    /// gstack P1: `<id>.m4a` is named only by the completion's own row write, so a Delete landing
    /// in the suspension between the file move and that write left the finished file on disk
    /// referenced by nothing — and nothing in the app ever enumerates the offline directory, so it
    /// was unreclaimable for the life of the install (and `usedBytes`, row-summed, under-reported
    /// it). `now()` is read on the actor between the move and the write: the one deterministic
    /// seam into that window.
    @Test func aDeleteInsideTheCompletionWindowLeavesNoOrphanedFile() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        try Data(repeating: 7, count: 2_048).write(to: rig.directory.appending(path: "\(id).tmp"))
        let container = rig.container
        rig.flags.onNow = {
            var descriptor = FetchDescriptor<OfflineItem>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            let context = ModelContext(container)
            guard let item = try? context.fetch(descriptor).first else { return }
            context.delete(item)
            try? context.save()
        }

        await rig.manager.handle(.finished(id: id))

        #expect(rig.persisted(id: id) == nil)
        #expect(!FileManager.default.fileExists(
            atPath: OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base).path(percentEncoded: false)),
                "a moved file whose row is gone is unreachable — nothing enumerates the directory")
    }

    /// 1.0.4 I9 (offline F4 / R6): the Saved row's thumbnail came off the network only, so offline it
    /// was a grey box (Android shows it from Coil's disk cache). The save keeps a copy next to the
    /// file -- `<id>.jpg`, derived like the file's own name -- and every teardown removes it with them.
    @Test func aSaveKeepsItsThumbnailNextToTheFileUntilTheRowGoes() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let asked = URL(string: "https://i.ytimg.com/vi/\(Self.lectureVideoId)/hqdefault.jpg")!
        let rig = makeRig(.hls, thumbnail: { $0 == asked ? jpeg : nil }); defer { rig.cleanUp() }
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true,
                               metadata: OfflineMetadata(title: "Lecture", channelName: "Channel",
                                                         thumbnailUrl: asked.absoluteString))
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)
        let copy = rig.directory.appending(path: OfflineStorage.thumbnailName(itemId: id))
        #expect((try? Data(contentsOf: copy)) == jpeg, "the save kept no thumbnail")

        await rig.manager.delete(id)
        #expect(!FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)), "the thumbnail outlived its row")
    }

    /// 1.0.4 round 3 (review m4): a cancel keeps the row (Retry is on it), so it keeps the picture.
    /// The copy goes only with the row (delete, re-save, sweep, wipe).
    @Test func aCancelKeepsTheThumbnailCopyForTheRetry() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let rig = makeRig(.hls, thumbnail: { _ in jpeg }); defer { rig.cleanUp() }
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true,
                               metadata: OfflineMetadata(title: "Lecture", channelName: "Channel",
                                                         thumbnailUrl: "https://i.ytimg.com/vi/\(Self.lectureVideoId)/hqdefault.jpg"))
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)
        let copy = rig.directory.appending(path: OfflineStorage.thumbnailName(itemId: id))
        try #require(FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))

        await rig.manager.cancel(id)

        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
        #expect((try? Data(contentsOf: copy)) == jpeg, "the cancel took the picture the Retry row still shows")
    }

    /// 1.0.4 I4 (stage 5 run 2 R2-3): the completion's row write failing (a full disk, most likely
    /// right after a big save) rolled the row back to `running` with nothing behind it -- "Saving…"
    /// for the rest of the session. The failure now reaches the row: failed and retryable, and the
    /// finished file goes, giving back the space the write needed (a Retry downloads it again anyway).
    @Test func aCompletionWhoseRowWriteFailsFailsTheRowRetryably() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        try Data(repeating: 7, count: 2_048).write(to: rig.directory.appending(path: "\(id).tmp"))
        rig.store.failNextSave = true

        await rig.manager.handle(.finished(id: id))

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.failed.rawValue, "the row was left \(row.status)")
        #expect(row.errorCode == OfflineManager.ErrorCode.unknown.rawValue)
        #expect(OfflineStateMachine.actions(for: .failed).contains(.retry))
        #expect(!FileManager.default.fileExists(
            atPath: OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base).path(percentEncoded: false)),
                "the finished file stayed behind a failed row")
    }

    /// The same orphan from the other side: `removeFiles` worked off a row SNAPSHOT, so a delete
    /// whose read predates the completion's `localPath` write removed only `<id>.tmp` and left the
    /// finished file. Every name the id can own goes, snapshot or not.
    @Test func deleteRemovesTheSavedFileEvenWhenTheRowNeverRecordedIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        let file = OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base)
        try Data("x".utf8).write(to: file)   // the completed bytes, before `localPath` is written

        await rig.manager.delete(id)

        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(rig.persisted(id: id) == nil)
    }

    /// The upsert trap (`OfflineStore.insert` doc): a re-save of the same videoId must cancel
    /// the old task and drop the old file BEFORE the row is replaced.
    @Test func aReSaveCancelsTheOldTaskAndDeletesTheOldFileBeforeUpserting() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let old = await save(rig)
        try Data("x".utf8).write(to: rig.directory.appending(path: "\(old).tmp"))
        await rig.manager.handle(.finished(id: old))
        let oldFile = OfflineStorage.fileURL(relativePath: "\(old).m4a", base: rig.base)
        #expect(FileManager.default.fileExists(atPath: oldFile.path(percentEncoded: false)))

        let new = await save(rig, audioOnly: true)
        #expect(new != old)
        #expect(rig.rowCount() == 1)
        #expect(rig.engine.cancels == [old])
        #expect(!FileManager.default.fileExists(atPath: oldFile.path(percentEncoded: false)))
        #expect(rig.engine.starts.map(\.id) == [old, new])
    }

    // MARK: - Relaunch

    @Test func reattachKeepsLiveTasksAndDemotesOrphanedRunningRows() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        func insert(_ videoId: String, resumeData: Data?) throws -> String {
            let item = makeOfflineItem(videoId, title: videoId, status: .running, resumeData: resumeData)
            try rig.store.insert(item)
            return item.id
        }
        let live = try insert("vidLive000A", resumeData: nil)
        let orphanNoData = try insert("vidOrphan0B", resumeData: nil)
        let orphanWithData = try insert("vidOrphan0C", resumeData: Data("RD".utf8))
        rig.engine.live = [live]

        await rig.manager.reattach()

        #expect(rig.persisted(id: live)?.status == OfflineStatus.running.rawValue)
        // Both orphans queue (cubic R2-2): `.paused` is the USER's state, and neither of these
        // rows was paused by a user — they were running when the app died. They STAY queued
        // here: the re-bound live task holds the serial slot (CF-D-5), so nothing resolves
        // until it finishes.
        #expect(rig.persisted(id: orphanWithData)?.status == OfflineStatus.queued.rawValue)
        #expect(rig.persisted(id: orphanNoData)?.status == OfflineStatus.queued.rawValue)
        #expect(rig.resolver.calls.isEmpty)
        #expect(rig.engine.starts.isEmpty)
    }

    /// Stage 6 I-S3: a Saved row's picture that finished loading after its row went (a delete, the account wipe) leaves
    /// `<id>.jpg` with no row. The launch's `reattach()` sweeps it; a row's own copy stays.
    @Test func reattachSweepsThumbnailCopiesThatHaveNoRow() async throws {
        let rig = makeRig(.hls, persistent: true); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidKept000A", title: "t", status: .completed, completedAt: Date())
        try rig.store.insert(item)
        try OfflineManager.prepareDirectory(rig.directory)
        let kept = OfflineStorage.thumbnailURL(itemId: item.id, base: rig.base)
        let stray = OfflineStorage.thumbnailURL(itemId: UUID().uuidString, base: rig.base)
        try Data("jpeg".utf8).write(to: kept)
        try Data("jpeg".utf8).write(to: stray)

        await rig.manager.reattach()

        #expect(FileManager.default.fileExists(atPath: kept.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: stray.path(percentEncoded: false)))
    }

    /// Stage 9 I-C10.1 (Cubic r2, URGENT): on a full or locked disk `makeModelContainer` falls back to an empty in-memory
    /// store, whose (no) rows are not the library. The sweep never runs against it: every saved thumbnail stays.
    @Test func theThumbnailSweepNeverRunsAgainstTheInMemoryStandIn() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }      // in memory: the fallback's shape, with no rows
        try OfflineManager.prepareDirectory(rig.directory)
        let saved = OfflineStorage.thumbnailURL(itemId: UUID().uuidString, base: rig.base)
        try Data("jpeg".utf8).write(to: saved)

        await rig.manager.reattach()

        #expect(FileManager.default.fileExists(atPath: saved.path(percentEncoded: false)))
    }

    /// Cubic R2-2, second leg: a relaunched row carrying stale resume data was parked as
    /// `.paused` — the state only a USER pause should produce — so the save sat at "Paused"
    /// until the user tapped Resume. With no live task holding the serial slot it continues
    /// from its `.tmp` on its own.
    @Test func reattachContinuesAnOrphanedRowThatCarriesResumeData() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidOrphan0C", title: "t", status: .running,
                                   resumeData: Data("RD".utf8))
        try rig.store.insert(item)
        rig.engine.live = []

        await rig.manager.reattach()

        #expect(rig.engine.resumes.map(\.id) == [item.id])
        #expect(rig.engine.starts.isEmpty, "a continued walk resumes from the `.tmp`, never restarts")
        #expect(rig.persisted(id: item.id)?.status == OfflineStatus.running.rawValue)
    }

    /// Cubic R5-8: `ProgressiveEngine.start` continues a partial only when the incoming token IS
    /// the walk already registered for the id, and `walks` is empty after a relaunch — so
    /// `reattach()`'s orphan path re-resolved and `engine.start` deleted a 90 %-complete `.tmp`.
    /// The walk's `{url, userAgent}` token is persisted into the row's existing `resumeData` column
    /// while it RUNS (not only when it pauses), so the orphan takes `begin`'s resume leg instead.
    @Test func aRelaunchedOrphanContinuesItsPartialInsteadOfRestartingFromZero() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first)
        #expect(first.persisted(id: id)?.status == OfflineStatus.running.rawValue)
        #expect(first.persisted(id: id)?.resumeData == Data("RD".utf8),
                "a running walk's token must be persisted, not only written on pause")

        // The relaunch: a fresh manager, engine and resolver over the SAME store and files, the
        // row still RUNNING and no live task to re-bind (the app died mid-download).
        let relaunched = makeRig(.hls, relaunching: first)
        await relaunched.manager.reattach()

        #expect(relaunched.engine.resumes.map(\.id) == [id], "the orphan continues from its `.tmp`")
        #expect(relaunched.engine.starts.isEmpty, "a restart deletes a nearly complete partial")
        #expect(relaunched.resolver.calls.isEmpty, "and it costs no re-resolve")
    }

    /// Cubic R9-10: `pauseIfRunning` stored whatever `engine.pause` returned. After a relaunch,
    /// before the adopted walk's first delegate callback registers `walks[id]`, the engine hands
    /// back nil — and the token the PREVIOUS launch's `engine.start` persisted was erased, so the
    /// next Resume took the resolve path and `engine.start` deleted the partial. A nil is "I have
    /// nothing to add", never "there is nothing".
    @Test func aPauseTheEngineCannotTokenizeKeepsThePersistedResumeToken() async throws {
        let first = makeRig(.hls); defer { first.cleanUp() }
        let id = await save(first)
        #expect(first.persisted(id: id)?.resumeData == Data("RD".utf8))

        let rig = makeRig(.hls, relaunching: first)
        rig.engine.live = [id]
        await rig.manager.reattach()
        rig.engine.pauseResumeData = nil     // the adopted walk has registered nothing yet
        await rig.manager.pause(id)

        #expect(rig.persisted(id: id)?.resumeData == Data("RD".utf8),
                "the previous launch's token still names the partial on disk")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        await rig.manager.resume(id)
        #expect(rig.engine.resumes.map(\.id) == [id], "so the Resume continues the partial")
        #expect(rig.engine.starts.isEmpty, "a restart would delete a nearly complete partial")
        #expect(rig.resolver.calls.isEmpty, "and it costs no re-resolve")
    }

    /// Cubic R2-3: on a background-events relaunch the session's pending delegate callbacks and
    /// `liveIds()`'s `getAllTasks` are both async on the delegate queue with no ordering
    /// guarantee. When the final chunk's finish lands first, `reattach()` sees no live task and
    /// queues the row — and the queued `.finished` then hit the status guard, deleting a
    /// COMPLETE file for a full re-download.
    @Test func aFinishedEventForAQueuedRowCompletesItInsteadOfDeletingTheFile() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidRelaunch", title: "t")
        try rig.store.insert(item)
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 2_048).write(to: rig.directory.appending(path: "\(item.id).tmp"))

        await rig.manager.handle(.finished(id: item.id))

        let row = try #require(rig.persisted(id: item.id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        #expect(row.localPath == "\(item.id).m4a")
        #expect(row.bytesWritten == 2_048)
        let file = OfflineStorage.fileURL(relativePath: "\(item.id).m4a", base: rig.base)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    /// Fix-first F1: a re-attached claim must carry an attempt token like `begin`'s. Without it,
    /// the designed-for expired-URL 403 after a relaunch is silently discarded (`stillCurrent`
    /// reads nil against the re-resolve's token) AND the `active` claim is never released — every
    /// later save wedges behind `schedule()`'s serial guard for the whole session.
    @Test func aReattached403SurvivorReResolvesAndTheSchedulerIsNotWedged() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidRelaunch", title: "t", status: .running, resumeData: nil)
        try rig.store.insert(item)
        rig.engine.live = [item.id]
        await rig.manager.reattach()

        // A chunk 403s (the expired googlevideo URL): the one forced re-resolve must proceed
        // and restart the engine with the fresh URL.
        await rig.manager.handle(.failed(id: item.id, failure: .http(status: 403, resumeData: nil)))
        #expect(rig.resolver.calls.map(\.forceRefresh) == [true])
        #expect(rig.engine.starts.map(\.id) == [item.id])
        #expect(rig.persisted(id: item.id)?.status == OfflineStatus.running.rawValue)

        // And once the row completes, an unrelated save is not blocked by a leaked claim.
        try Data("x".utf8).write(to: rig.directory.appending(path: "\(item.id).tmp"))
        await rig.manager.handle(.finished(id: item.id))
        let other = await save(rig, videoId: "vidOther000")
        #expect(rig.engine.starts.map(\.id) == [item.id, other])
    }

    /// Two launch callers run `reattach()` (the AppDelegate background-events hook and RootView's
    /// `.task`). A `.running` row the first one already claimed has no live engine task while its
    /// resolve is in flight, so the second re-queued it — and the engine start that followed then
    /// fed `.progress` events to a `.queued` row, which the status guard drops: the row reads
    /// "Waiting" with a frozen bar until `.finished`. A row in `active` belongs to a live attempt.
    @Test func aSecondReattachLeavesAnAlreadyClaimedRowAlone() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidRelaunch", title: "t", status: .running)
        try rig.store.insert(item)
        rig.engine.live = [item.id]
        await rig.manager.reattach()   // claims the live row

        rig.engine.live = []           // the no-live-task window of an in-flight re-resolve
        await rig.manager.reattach()

        #expect(rig.persisted(id: item.id)?.status == OfflineStatus.running.rawValue,
                "a claimed row must not be re-queued behind its own in-flight attempt")
        #expect(rig.engine.starts.isEmpty)
    }

    /// Cubic R7-1: `reattach()` re-queues a row with no live task, the background session then
    /// delivers that walk's final `.finished`, and `schedule()`'s snapshot — taken before the
    /// completion's row write — still ran `begin` for it. The completion's `forget` had already run
    /// (it landed BEFORE this attempt claimed the slot, so there was no claim to strip), the
    /// `(completed, .start)` transition silently no-oped, and the engine walked a file that was
    /// already whole. The row under the CLAIM is the authority; the snapshot is not.
    ///
    /// The completion is written straight through the store rather than through
    /// `handle(.finished:)`, because that funnel's `forget` would strip this attempt's claim and
    /// `begin` would take its `stillCurrent` exit — the half that was always safe. What `begin`
    /// never survived is a row that changed under a claim its owner still holds.
    @Test func aRowThatCompletedUnderTheClaimIsNotWalkedAgain() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidRelaunch", title: "t", resumeData: Data("RD".utf8))
        try rig.store.insert(item)
        rig.flags.gateHeld = ["vidRelaunch"]   // park `begin` inside its per-video gate GET

        let scheduleTask = Task { await rig.manager.schedule() }
        await waitUntil { rig.flags.gateCalls == ["vidRelaunch"] }
        let row = try #require(rig.store.item(id: item.id))
        row.status = OfflineStatus.completed.rawValue
        row.localPath = "\(item.id).m4a"
        try rig.store.save()
        rig.flags.gateHeld = []
        await scheduleTask.value

        #expect(rig.engine.resumes.isEmpty, "a refused transition must not walk bytes for a finished row")
        #expect(rig.engine.starts.isEmpty)
        let persisted = try #require(rig.persisted(id: item.id))
        #expect(persisted.status == OfflineStatus.completed.rawValue)
        #expect(persisted.localPath == "\(item.id).m4a", "and the finished copy is untouched")
    }

    /// The other half of R7-1: the silent no-op re-downloaded the file, and the SECOND `.finished`
    /// was then rejected by `acceptsCompletion` without releasing the claim — so every later
    /// `schedule()` exited at `guard active.isEmpty` until the next launch. A refused transition
    /// releases the slot and re-runs the scheduler, so the next queued row moves.
    @Test func aRowThatCompletedUnderTheClaimReleasesTheSlotForTheNextRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        func insert(_ videoId: String, ageInSeconds: TimeInterval, resumeData: Data?) throws -> String {
            let item = makeOfflineItem(videoId, title: videoId, resumeData: resumeData,
                                       createdAt: rig.flags.now.addingTimeInterval(-ageInSeconds))
            try rig.store.insert(item)
            return item.id
        }
        // The head row carries a token, so a walk it should not get shows up as a RESUME; the
        // younger one carries none, so the walk it should get shows up as a START.
        let head = try insert("vidFinished0", ageInSeconds: 60, resumeData: Data("RD".utf8))
        let younger = try insert("vidWaiting00", ageInSeconds: 0, resumeData: nil)
        rig.flags.gateHeld = ["vidFinished0"]

        let scheduleTask = Task { await rig.manager.schedule() }
        await waitUntil { rig.flags.gateCalls == ["vidFinished0"] }
        let row = try #require(rig.store.item(id: head))
        row.status = OfflineStatus.completed.rawValue
        try rig.store.save()
        rig.flags.gateHeld = []
        await scheduleTask.value

        #expect(rig.engine.resumes.isEmpty)
        #expect(rig.engine.starts.map(\.id) == [younger], "the leaked claim wedged the queue for the launch")
        #expect(rig.persisted(id: younger)?.status == OfflineStatus.running.rawValue)
    }

    /// Both refusal paths in `begin` dropped the `active` claim unconditionally after an await. A
    /// cancel plus retry that re-claims the row INSIDE that await had its claim removed by the
    /// older attempt's refusal continuation, and its own `stillCurrent` check then discarded the
    /// continuation — leaving the row queued with nothing running.
    @Test func aRefusedStartNeverStripsANewerAttemptsClaim() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        flags.gate = .allowed   // retry re-consults the per-video gate (gstack P0)
        // The FIRST consult holds until the test releases it and then refuses; every later consult
        // (the retry's own guard, the new attempt's) allows.
        flags.killSwitchHeld = true
        flags.downloadsEnabled = { @Sendable in
            guard flags.countKillSwitchCall() == 1 else { return true }
            await FakeOfflineEngine.hold(while: { flags.killSwitchHeld }, what: "kill-switch consult")
            return false
        }

        let saveTask = Task { await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p",
                                                     audioOnly: true, metadata: Self.metadata) }
        await waitUntil { flags.killSwitchCalls == 1 }
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)

        await rig.manager.cancel(id)                    // drops the first attempt's claim
        rig.resolver.hold(Self.lectureVideoId)          // park the new attempt inside its resolve
        let retryTask = Task { await rig.manager.retry(id) }
        await rig.resolver.waitUntilCalled(count: 1)

        flags.killSwitchHeld = false                    // the refusal continuation runs now
        await saveTask.value
        rig.resolver.release(id: Self.lectureVideoId)
        await retryTask.value

        #expect(rig.engine.starts.map(\.id) == [id],
                "the retry's claim must survive the older attempt's refusal")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    // MARK: - Cellular gate (reconciliation note 6)

    @Test func wifiOnlyPlusCellularRefusesToStartAndTheGateFlipStartsIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.engine.starts.isEmpty)
        #expect(rig.resolver.calls.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.queued.rawValue)
        // R5-3's bound: a row the SCHEDULER picked is not marked — "Waiting" is already honest,
        // and only a user action that appears to do nothing needs a reason.
        #expect(rig.persisted(id: id)?.errorCode == nil)

        rig.flags.cellular = false
        await rig.manager.gateDidChange()
        #expect(rig.engine.starts.count == 1)
        #expect(rig.engine.starts.first?.allowsCellular == false)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    @Test func flippingWifiOnlyOnWhileRunningOnCellularPausesTheTask() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.engine.starts.first?.allowsCellular == true)
        rig.flags.wifiOnly = true
        await rig.manager.gateDidChange()
        #expect(rig.engine.pauses == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
        #expect(rig.persisted(id: id)?.resumeData == Data("RD".utf8))
    }

    /// Cubic R2-2: a gate pause is not a user pause. `gateDidChange` parked running rows as
    /// `.paused` but on re-open only ran `schedule()`, which picks `.queued` rows — so a brief
    /// Wi-Fi drop under Wi-Fi-only left the save at "Paused" until the user tapped Resume.
    @Test func theGateResumesExactlyTheRowsItPaused() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        rig.flags.wifiOnly = true
        await rig.manager.gateDidChange()
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        rig.flags.cellular = false
        await rig.manager.gateDidChange()
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// Fix-round m4, the mirror of `theGateCloseLegNeverMarksARowTheUserPausedInsideIt`: when the
    /// GATE's leg pauses FIRST, the user's own Pause — in flight from a row that still read
    /// `.running` when they tapped it — finds `.paused` and used to do nothing at all, not even drop
    /// the gate's claim on it. The gate went on believing it had parked a row the user asked to
    /// stop, and its next re-open resumed it. A user pause outranks the bookkeeping whether or not
    /// it finds any work left to do.
    @Test func aUserPauseThatLostTheRaceToTheGateStillOutranksIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)

        rig.flags.wifiOnly = true
        await rig.manager.gateDidChange()   // the gate parks it and marks it its own
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        await rig.manager.pause(id)         // the user's tap, landing after the gate's own write

        rig.flags.cellular = false
        await rig.manager.gateDidChange()   // the re-open must find nothing of its own to resume

        #expect(rig.engine.resumes.isEmpty, "a user pause must wait for the user, not for the gate")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
    }

    /// Part A review, Important 1: the R2-2 ruling rests on the invariant "`gatePausedIds` holds
    /// only rows the GATE paused", and nothing enforced it — the set is written by the refuse leg
    /// and drained by the allow leg, so any id that leaves the paused state by another route (a
    /// user Resume getting to the re-opened gate first, or a `.finished` landing inside the
    /// refuse leg's own `await`) stayed behind as a live stale entry. The next genuine USER pause
    /// then looked like the gate's, and the following gate change resumed it. A user pause
    /// outranks the bookkeeping.
    @Test func aUserPauseOutranksStaleGateBookkeeping() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        // The gate parks it — the id goes into the gate-paused set.
        rig.flags.wifiOnly = true
        await rig.manager.gateDidChange()
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        // The gate re-opens, but the user's own Resume gets there before `gateDidChange` does, so
        // the set is never drained and its entry is now stale.
        rig.flags.cellular = false
        await rig.manager.resume(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        // A genuine USER pause, on a row the gate has no claim to any more.
        await rig.manager.pause(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
        let resumesBeforeTheGate = rig.engine.resumes.count

        await rig.manager.gateDidChange()   // the gate allows, and must resume nothing
        #expect(rig.engine.resumes.count == resumesBeforeTheGate,
                "a user pause must wait for the user's Resume, not for the gate")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
    }

    /// A gate flap that re-opens INSIDE the close leg's own `await pause(...)`: the re-open
    /// snapshots the gate-paused set before this leg has inserted into it, so it resumes nothing,
    /// and the late insert then left the row Paused until the next gate change or a manual Resume.
    /// Whichever leg finishes last has to reconcile the row with the gate as it now reads.
    @Test func aGateReOpeningInsideTheCloseLegNeverStrandsTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        rig.engine.pauseHeld = [id]
        rig.flags.wifiOnly = true
        let close = Task { await rig.manager.gateDidChange() }
        await waitUntil { rig.engine.pauseEntered.contains(id) }

        rig.flags.cellular = false          // the gate re-opens while the close leg is suspended
        await rig.manager.gateDidChange()   // its parked snapshot is empty: it resumes nothing
        rig.engine.pauseHeld = []
        await close.value

        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue,
                "a row parked by a gate that has since re-opened must not stay Paused")
    }

    /// Cubic R7-12: the close leg walks a SNAPSHOT, and every row after the first is reached across
    /// the whole of the previous row's pause. A user pause landing in that window makes the leg's
    /// own `pause(row.id)` a no-op — but it marked the row gate-parked anyway, so the next gate
    /// re-open resumed a row the user had paused. Only a pause this leg actually performed is the
    /// gate's to undo (the invariant `pause` protects by dropping the id, fed1e60e).
    ///
    /// The leg's `where` clause re-reads `active` LIVE, so a user pause that has already finished
    /// takes the row out of the loop by itself; what it cannot see is a user pause still suspended
    /// in `engine.pause` — the row reads `.paused` while its claim is still held. Both pauses are
    /// therefore parked, and released in the order that puts the leg on the second row while the
    /// user's own pause is still open.
    @Test func theGateCloseLegNeverMarksARowTheUserPausedInsideIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        // `store.items` sorts by TITLE, so "A" is the row the leg pauses first and holds inside.
        // A user Resume bypasses the serial floor (CF-D-5), which is how both rows come to run.
        func insert(_ videoId: String, title: String) throws -> String {
            let item = makeOfflineItem(videoId, title: title)
            try rig.store.insert(item)
            return item.id
        }
        let first = try insert("vidCloseLegA", title: "A")
        let second = try insert("vidCloseLegB", title: "B")
        await rig.manager.resume(first)
        await rig.manager.resume(second)
        #expect(rig.engine.starts.map(\.id) == [first, second])

        rig.engine.pauseHeld = [first, second]
        rig.flags.wifiOnly = true
        let close = Task { await rig.manager.gateDidChange() }
        await waitUntil { rig.engine.pauseEntered.contains(first) }   // past its readAll, inside A
        let userPause = Task { await rig.manager.pause(second) }      // the USER pauses row B
        await waitUntil { rig.engine.pauseEntered.contains(second) }

        rig.engine.pauseHeld = [second]   // the leg walks on to B while B's own pause is still open
        await close.value
        rig.engine.pauseHeld = []
        await userPause.value
        #expect(rig.persisted(id: second)?.status == OfflineStatus.paused.rawValue)

        rig.flags.cellular = false
        await rig.manager.gateDidChange()        // the gate re-opens and undoes only its OWN pause

        #expect(rig.engine.resumes.map(\.id) == [first],
                "a user pause must wait for the user, not for the gate")
        #expect(rig.persisted(id: second)?.status == OfflineStatus.paused.rawValue)
    }

    /// Cubic R9-11, the interleaving the 168-177 comment does NOT cover: the leg writes `.paused`
    /// and only THEN suspends in `engine.pause`. A user Pause dispatched while the row still
    /// rendered `.running` finds nothing in `gatePausedIds` (the leg has not inserted yet), reads
    /// `.paused`, and returns false — so the leg went on to mark as its own a row the user had asked
    /// to stop, and the next re-open resumed it. A user pause outranks the bookkeeping whether it
    /// lands before, during or after the leg's own hop.
    @Test func aUserPauseInsideTheGatesOwnEnginePauseIsNotAdoptedByTheGate() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)

        rig.engine.pauseHeld = [id]
        rig.flags.wifiOnly = true
        let close = Task { await rig.manager.gateDidChange() }
        await waitUntil { rig.engine.pauseEntered.contains(id) }
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue,
                "the leg writes `.paused` before it suspends — the tap was made on a row reading Running")

        await rig.manager.pause(id)   // the user's tap, landing inside the leg's own hop
        rig.engine.pauseHeld = []
        await close.value

        rig.flags.cellular = false
        await rig.manager.gateDidChange()   // the re-open must find nothing of its own to resume
        #expect(rig.engine.resumes.isEmpty, "a user pause must wait for the user, not for the gate")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
    }

    /// Carried minor (B-offline loop): `resumeGateParked` went through `resume(_:)`, which marks its
    /// refusals `userInitiated` — R5-3's remedy for a button that appears to do nothing. A cellular
    /// re-open meeting an unreachable per-video gate therefore noted NETWORK on a row nobody
    /// touched. The re-open is a SCHEDULER pick: "Waiting" is already honest for one of those.
    @Test func aGateReOpenRefusedByThePerVideoGateLeavesNoReasonOnTheRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.cellular = true
        let id = await save(rig)
        rig.flags.wifiOnly = true
        await rig.manager.gateDidChange()
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        rig.flags.gate = .unreachable
        rig.flags.cellular = false
        await rig.manager.gateDidChange()

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.queued.rawValue, "wait-don't-skip, exactly like a save")
        #expect(row.errorCode == nil, "nobody tapped anything, so there is nothing to explain")
        #expect(await rig.manager.pendingRetryIds == [id])
    }

    /// Cubic R9-3: `resumeGateParked` cleared `gatePausedIds` BEFORE `begin` had agreed to run, and
    /// `begin`'s kill-switch refusal `release`s silently. A row the gate parked therefore LEFT the
    /// set on a re-open that refused it: `.paused` outside the set, which `schedule()` (queued-only)
    /// and every later re-open skip — "Paused" until a manual Resume, the exact end state this path
    /// exists to prevent. The id leaves the set only when `begin` is past its gates.
    @Test func aKillSwitchRefusedGateReOpenLeavesTheRowParkedForTheNextOne() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        flags.cellular = true
        let id = await save(rig)
        flags.wifiOnly = true
        await rig.manager.gateDidChange()          // the gate parks the row
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        flags.downloadsEnabled = { @Sendable in false }   // saving switched off remotely…
        flags.cellular = false                            // …and the path comes back
        await rig.manager.gateDidChange()
        #expect(rig.engine.resumes.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
        #expect(rig.persisted(id: id)?.errorCode == nil, "the kill-switch never announces itself")

        flags.downloadsEnabled = { @Sendable in true }    // back on, and the next gate event
        flags.wifiOnly = false                            // still finds the row parked
        await rig.manager.gateDidChange()
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// Review I1, the half `aKillSwitchRefusedGateReOpenLeavesTheRowParkedForTheNextOne` cannot
    /// assert: that test flips the gate AND the switch, so it proves the row is still parked, not
    /// that the KILL-SWITCH re-enable is what recovers it. Here nothing about the gate ever moves
    /// after the park — Wi-Fi-only stays ON and the path stays Wi-Fi — so the switch is the only
    /// thing that changes, and the kick is the only event left. It was `schedule()`, which picks
    /// `.queued` rows only, so the one event that makes saving legal again could not pick up the
    /// `.paused` row a kill-switch refusal had (correctly) kept parked.
    ///
    /// Driven through `kickAfterConfigRefresh()` — the exact call
    /// `FitrahTubeApp.refreshRemoteConfigIfDue` makes — so pointing that line back at `schedule()`
    /// fails here rather than shipping.
    @Test func theKillSwitchKickResumesARowTheGateParkedWhileSavingWasOff() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        flags.cellular = true
        let id = await save(rig)
        flags.wifiOnly = true
        await rig.manager.gateDidChange()             // the gate parks the row
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        // Saving goes off, the path comes back, `begin` refuses and R9-3 keeps the id parked.
        flags.downloadsEnabled = { @Sendable in false }
        flags.cellular = false
        await rig.manager.gateDidChange()
        #expect(rig.engine.resumes.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        // Saving becomes legal again. The gate is exactly where it was, so nothing calls
        // `gateDidChange` — the config refresh's kick is the whole recovery.
        flags.downloadsEnabled = { @Sendable in true }
        await rig.manager.kickAfterConfigRefresh()

        #expect(rig.engine.resumes.map(\.id) == [id],
                "the kill-switch re-enable is the only event that changes what refused this row")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// The same finding's other path: the gate re-opens, `resumeGateParked` hands the row to
    /// `begin`, and the path flaps back to cellular INSIDE `begin`'s own kill-switch await — after
    /// `gateDidChange`'s check, before `begin`'s. That refusal must leave the row parked for the
    /// next re-open too, not stranded outside the set.
    @Test func aPathFlapInsideTheGateReOpenLeavesTheRowParkedForTheNextOne() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags
        flags.cellular = true
        let id = await save(rig)
        flags.wifiOnly = true
        await rig.manager.gateDidChange()
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        flags.killSwitchHeld = true
        flags.downloadsEnabled = { @Sendable in
            _ = flags.countKillSwitchCall()
            await FakeOfflineEngine.hold(while: { flags.killSwitchHeld }, what: "kill-switch consult")
            return true
        }
        flags.cellular = false
        let reOpen = Task { await rig.manager.gateDidChange() }
        await waitUntil { flags.killSwitchCalls == 1 }
        flags.cellular = true              // the flap, inside `begin`'s own await
        flags.killSwitchHeld = false
        await reOpen.value
        #expect(rig.engine.resumes.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        flags.cellular = false
        await rig.manager.gateDidChange()
        #expect(rig.engine.resumes.map(\.id) == [id])
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// The preserve clause of the same finding: a row the USER paused still waits for the
    /// user's Resume — a gate change must never restart it.
    @Test func aUserPausedRowIsNeverResumedByAGateChange() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        await rig.manager.gateDidChange()   // the gate allows and always did
        #expect(rig.engine.resumes.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
    }

    // MARK: - Race windows (Task 4 review fix round)

    /// Finding 1 (double-tap `resume`): two concurrent resumes of the same paused row must hand
    /// the engine exactly one task — both used to pass the status guard before either claimed
    /// the serial slot.
    @Test func aDoubleTapResumeStartsTheEngineOnce() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 500, totalBytes: 1_000))
        await rig.manager.pause(id)
        async let first: Void = rig.manager.resume(id)
        async let second: Void = rig.manager.resume(id)
        _ = await (first, second)
        #expect(rig.engine.resumes.map(\.id) == [id])
    }

    /// Finding 1 (serial-slot TOCTOU): `schedule()` used to check `active.isEmpty`, then suspend
    /// (`readAll`, the gate hop) before claiming — two interleaved passes both began the same row.
    @Test func twoConcurrentGateFlipsStartTheQueuedRowOnce() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.flags.wifiOnly = true
        rig.flags.cellular = true
        let id = await save(rig)
        #expect(rig.engine.starts.isEmpty)

        rig.flags.cellular = false
        async let first: Void = rig.manager.gateDidChange()
        async let second: Void = rig.manager.gateDidChange()
        _ = await (first, second)
        #expect(rig.engine.starts.map(\.id) == [id])
        #expect(rig.resolver.calls.count == 1)
    }

    /// Finding 2: a cancel landing while the resolve is in flight must not start the engine for
    /// the dead row when the resolve finally answers.
    @Test func cancelDuringAnInFlightResolveNeverStartsTheEngine() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        rig.resolver.hold(Self.lectureVideoId)
        let saveTask = Task { await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p",
                                                     audioOnly: true, metadata: Self.metadata) }
        await rig.resolver.waitUntilCalled(count: 1)
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)

        await rig.manager.cancel(id)
        rig.resolver.release(id: Self.lectureVideoId)
        await saveTask.value

        #expect(rig.engine.starts.isEmpty)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
    }

    /// Cubic R4-4: `!(await wifiOnly())` was evaluated inside the engine call's argument list — a
    /// main-actor hop AFTER the final `stillCurrent` guard. A cancel completing in that hop found
    /// no guard behind it and the engine started a full download for a dead row. The read is
    /// hoisted above the guard, so the guard is the last thing before the engine.
    ///
    /// The interleaving is scripted, not raced: the cancel parks inside `engine.cancel` (past its
    /// own row read, before it drops the claim), the `wifiOnly` read blocks the MAIN ACTOR, and a
    /// detached task — the only place off the main actor here — releases the cancel and unblocks
    /// the hop once the cancel has passed `removeFiles` (the `.tmp` disappearing is that signal).
    @Test func aCancelCompletingInsideTheWifiOnlyHopStartsNothing() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let flags = rig.flags, engine = rig.engine
        defer { flags.wifiOnlyBlocked = false; flags.wifiOnlyRelease.signal() }
        rig.resolver.hold(Self.lectureVideoId)
        let saveTask = Task { await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p",
                                                     audioOnly: true, metadata: Self.metadata) }
        await rig.resolver.waitUntilCalled(count: 1)
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        let tmp = rig.directory.appending(path: "\(id).tmp")
        try Data("partial".utf8).write(to: tmp)

        engine.cancelHeld = [id]
        let cancelTask = Task { await rig.manager.cancel(id) }
        await waitUntil { engine.cancelEntered.contains(id) }

        // `begin` already read the cellular gate before the resolve; only the read AFTER it counts.
        flags.wifiOnlyEntered = false
        flags.wifiOnlyBlocked = true
        let releaser = Task.detached {
            // Only once `begin` is INSIDE the hop — releasing earlier lets the post-resolve guard
            // catch the cancel, which is the window that was already closed.
            for _ in 0..<2000 {
                if flags.wifiOnlyEntered { break }
                try? await Task.sleep(for: .milliseconds(1))
            }
            engine.cancelHeld = []
            for _ in 0..<2000 {
                if !FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)) { break }
                try? await Task.sleep(for: .milliseconds(1))
            }
            flags.wifiOnlyRelease.signal()
        }
        rig.resolver.release(id: Self.lectureVideoId)
        await saveTask.value
        await cancelTask.value
        await releaser.value

        #expect(!flags.wifiOnlyTimedOut, "the hold was abandoned on its guard, so the interleaving never happened")
        #expect(rig.engine.starts.isEmpty, "the guard must be the last thing before the engine")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.cancelled.rawValue)
    }

    /// Cubic R7-13: the generic resolve `catch` called `fail()` with no `stillCurrent` guard, so an
    /// OLD attempt's error landing after a cancel plus a retry re-claimed the row `forget` the newer
    /// attempt and marked the row failed — and that attempt's own resolve then discarded its
    /// continuation on the guard the failure had just invalidated. The row sat failed with nothing
    /// running and nothing left to reschedule it.
    @Test func aStaleResolveErrorNeverFailsARowANewerAttemptOwns() async throws {
        let rig = makeRig(.failure(.transport("boom"))); defer { rig.cleanUp() }
        let flags = rig.flags
        rig.resolver.hold(Self.lectureVideoId)
        let saveTask = Task { await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p",
                                                     audioOnly: true, metadata: Self.metadata) }
        await rig.resolver.waitUntilCalled(count: 1)
        let id = try #require(rig.persisted(videoId: Self.lectureVideoId)?.id)

        await rig.manager.cancel(id)                  // drops the first attempt's claim
        flags.limiterHeld = [Self.lectureVideoId]     // park the new attempt while it HOLDS one
        let retryTask = Task { await rig.manager.retry(id) }
        await waitUntil { flags.limiterCalls == 2 }

        rig.resolver.outcome = .hls                   // what the newer attempt's own resolve answers
        rig.resolver.release(id: Self.lectureVideoId) // the stale attempt's transport error lands
        await saveTask.value

        flags.limiterHeld = []
        await rig.resolver.waitUntilCalled(count: 2)
        rig.resolver.release(id: Self.lectureVideoId)
        await retryTask.value

        #expect(rig.engine.starts.map(\.id) == [id], "the newer attempt must survive the older one's error")
        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.running.rawValue)
        #expect(row.errorCode == nil)
    }

    /// Cubic R7-14: `pause()` writes `.paused` and awaits `engine.pause` BEFORE it drops the claim,
    /// so a start completing inside that window still passed `stillCurrent`, issued its chunk under
    /// the NEWEST generation, and kept downloading — possibly on cellular — until the row flipped to
    /// Saved on its own. The last thing every start does is re-read the row it started for.
    @Test func aPauseLandingInsideTheEngineStartStopsTheWalkItBegan() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        #expect(rig.engine.pauses == [id])

        rig.engine.resumeHeld = [id]
        let resumeTask = Task { await rig.manager.resume(id) }
        await waitUntil { rig.engine.resumeEntered.contains(id) }
        await rig.manager.pause(id)          // the user pauses while the engine hop is still open
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
        rig.engine.resumeHeld = []
        await resumeTask.value

        #expect(rig.engine.pauses == [id, id, id], "the walk begun under a paused row must be stopped")
        #expect(rig.engine.live.isEmpty, "or it downloads on until it completes a row the user paused")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)
    }

    /// Fix-round I1: `stopWalkIfNotRunning`'s `!stillCurrent` disjunct is true both when this
    /// attempt's own claim was merely dropped (the pause the stop exists to catch) and when a NEWER
    /// attempt owns the row — so an old attempt's continuation could `engine.pause` a walk the new
    /// one had just started, leaving a `.running`, claimed row with no live task and nothing left to
    /// reschedule it. A non-current attempt touches nothing.
    @Test func aStaleAttemptNeverStopsTheWalkANewerAttemptStarted() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.pause(id)
        #expect(rig.engine.pauses == [id])

        rig.engine.resumeHeld = [id]
        let stale = Task { await rig.manager.resume(id) }   // attempt 2, parked in its engine hop
        await waitUntil { rig.engine.resumeEntered.contains(id) }

        await rig.manager.cancel(id)                        // frees the claim without bumping…
        await rig.manager.retry(id)                         // …and attempt 3 claims and starts
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
        #expect(rig.engine.live == [id])

        rig.engine.resumeHeld = []
        await stale.value

        #expect(rig.engine.live == [id], "a stale attempt must not stop the live walk")
        #expect(rig.engine.pauses == [id], "nor bump the generation out from under it")
        #expect(rig.persisted(id: id)?.status == OfflineStatus.running.rawValue)
    }

    /// Finding 4: a head-of-queue row parked by a limiter block must not starve a younger queued
    /// row that the limiter would allow — the block frees the slot AND re-runs the scheduler.
    @Test func aLimiterBlockedHeadRowDoesNotStarveAYoungerQueuedRow() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let older = "vidOlder000", younger = "vidYounger0"
        rig.flags.decisions[older] = .blocked(reason: "prefetch blocked", retryAfter: .seconds(300))
        rig.flags.limiterHeld = [older]

        let saveOlder = Task { await rig.manager.save(videoId: older, quality: "360p",
                                                      audioOnly: true, metadata: Self.metadata) }
        await waitUntil { rig.flags.limiterEntered.contains(older) }
        // The younger save's own schedule() bails: the older row holds the serial slot.
        _ = await save(rig, videoId: younger)
        #expect(rig.engine.starts.isEmpty)

        rig.flags.limiterHeld = []
        await saveOlder.value
        let youngerId = try #require(rig.persisted(videoId: younger)?.id)
        await waitUntil { rig.engine.starts.map(\.id) == [youngerId] }
        let olderId = try #require(rig.persisted(videoId: older)?.id)
        #expect(await rig.manager.pendingRetryIds == [olderId])
    }

    /// Finding 6: `pause()` writes `paused` before the engine hop returns, so a queued final
    /// `.finished` can land on a paused row — the completed bytes must be kept, not deleted.
    @Test func aFinishedEventForAPausedRowCompletesItInsteadOfDeletingTheFile() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let id = await save(rig)
        await rig.manager.handle(.progress(id: id, bytesWritten: 500, totalBytes: 1_000))
        await rig.manager.pause(id)
        #expect(rig.persisted(id: id)?.status == OfflineStatus.paused.rawValue)

        try Data(repeating: 7, count: 1_000).write(to: rig.directory.appending(path: "\(id).tmp"))
        await rig.manager.handle(.finished(id: id))

        let row = try #require(rig.persisted(id: id))
        #expect(row.status == OfflineStatus.completed.rawValue)
        #expect(row.localPath == "\(id).m4a")
        #expect(row.resumeData == nil)
        let file = OfflineStorage.fileURL(relativePath: "\(id).m4a", base: rig.base)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    // MARK: - Engine kill switch (finding 3: cancel/pause must hold at a chunk boundary,
    // when no task is live because the delegate is between chunks)

    /// URLProtocol that fails every load immediately — drives a started walk into the
    /// no-live-task state while its walk bookkeeping still exists.
    nonisolated final class FailingURLProtocol: StubURLProtocol {
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    /// A `ProgressiveEngine` whose session is driven by `protocolClass`, in a temp directory of
    /// its own — `directory.deletingLastPathComponent()` is the base each caller cleans up.
    private func makeStubbedEngine(_ protocolClass: AnyClass = FailingURLProtocol.self,
                                   name: String = "OfflineEngineKillSwitch")
        -> (engine: ProgressiveEngine, directory: URL) {
        // Round 1 / M1: the base carries production's space too (`makeRig`'s note).
        let base = FileManager.default.temporaryDirectory
            .appending(path: "\(name)-\(UUID().uuidString) Application Support", directoryHint: .isDirectory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass]
        let directory = OfflineStorage.directoryURL(base: base)
        return (ProgressiveEngine(directory: directory, configuration: configuration), directory)
    }

    /// A cancel issued at a chunk boundary (`task(id)` nil) must stop the walk: the delegate
    /// consults the kill switch before touching the finished chunk, so a straggler completion
    /// writes nothing and issues nothing.
    @Test func engineCancelIsAuthoritativeAtAChunkBoundary() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let id = "boundary-cancel"
        await engine.cancel(id: id)   // boundary: no live task to find

        // The straggler chunk completion the real session would deliver next.
        var request = URLRequest(url: URL(string: "https://example.invalid/file")!)
        request.setValue("bytes=0-10485759", forHTTPHeaderField: "Range")
        request.setValue("UA", forHTTPHeaderField: "User-Agent")
        let side = URLSession(configuration: .ephemeral)
        let task = side.downloadTask(with: request)   // never resumed; carries the request shape
        task.taskDescription = id
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)

        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(id).tmp").path(percentEncoded: false)),
                "a cancelled walk must not append the straggler chunk")
        #expect(FileManager.default.fileExists(atPath: location.path(percentEncoded: false)),
                "the delegate must bail before consuming the chunk")
    }

    /// `pause` must hand back a resume token even when no task is live (a chunk boundary, or a
    /// pause racing a transient failure) — the walk state, not the live task, carries it.
    @Test func enginePauseReturnsTheWalkTokenWhenNoTaskIsLive() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let id = "boundary-pause"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)
        for _ in 0..<2000 {   // the stubbed failure retires the task; wait for the no-live window
            if await engine.liveIds().isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await engine.liveIds().isEmpty)

        let token = try #require(await engine.pause(id: id))
        let decoded = try JSONDecoder().decode(WireToken.self, from: token)
        #expect(decoded.url == url)
        #expect(decoded.userAgent == "UA")
    }

    /// Serves a five-byte 206 chunk AT THE REQUEST'S OWN `Range` offset (with a Content-Range
    /// naming more to come) so a side-session task carries the real response shape a mid-walk
    /// chunk has — at offset 0 for the first chunk, mid-stream for a stale one.
    nonisolated final class PartialChunkURLProtocol: StubURLProtocol {
        override func startLoading() {
            let offset = ProgressiveEngine.offset(fromRangeHeader: request.value(forHTTPHeaderField: "Range"))
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes \(offset)-\(offset + 4)/1000000"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Serves the WHOLE file in one 206 (`Content-Range: bytes 0-4/5`): the walk's last chunk.
    nonisolated final class WholeFileChunkURLProtocol: StubURLProtocol {
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes 0-4/5"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// 1.0.3 (found by the live check): the production offline directory is
    /// `Library/Application Support/offline`, and `URL.path()` percent-encodes its space, so the
    /// engine's size lookup missed the `.tmp` it had just written, read 0 bytes, and re-issued
    /// chunk one forever (measured on the simulator: one 679 KB lecture downloaded 1,908 times in
    /// three minutes, never finished). Every other engine test ran in a temp directory with no space.
    @Test func theLastChunkFinishesTheWalkInAProductionShapedDirectory() async throws {
        let base = FileManager.default.temporaryDirectory
            .appending(path: "OfflineEngineSpaces-\(UUID().uuidString)/Application Support", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingURLProtocol.self]   // a next chunk, if issued, fails
        let directory = OfflineStorage.directoryURL(base: base)
        let engine = ProgressiveEngine(directory: directory, configuration: configuration)
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "spaced-\(UUID().uuidString)"
        let (task, side) = await runSideTask(WholeFileChunkURLProtocol.self,
                                             url: URL(string: "https://example.invalid/media?itag=18")!, description: id)
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        await waitUntil { collector.events.contains { event in
            switch event {
            case .finished(let finished): finished == id
            case .failed(let failed, _): failed == id
            default: false
            }
        } }

        #expect(collector.events.contains { if case .finished(let finished) = $0 { finished == id } else { false } },
                "the walk never finished: \(collector.events)")
        let tmp = directory.appending(path: "\(id).tmp")
        #expect((try? Data(contentsOf: tmp))?.count == 5)
    }

    /// Serves five bytes AT the request's own `Range` offset of a TEN-byte file: two chunks.
    nonisolated final class TenByteFileURLProtocol: StubURLProtocol {
        override func startLoading() {
            let offset = ProgressiveEngine.offset(fromRangeHeader: request.value(forHTTPHeaderField: "Range"))
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes \(offset)-\(offset + 4)/10"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Round 1 / M1: the APPEND branch (`OfflineEngine`'s `fileExists` on the partial). With the
    /// encoded path the second chunk found "no partial" in production's directory and REPLACED
    /// the first chunk's bytes, so a multi-chunk walk never assembled its file.
    @Test func theSecondChunkAppendsInAProductionShapedDirectory() async throws {
        let (engine, directory) = makeStubbedEngine(HangingURLProtocol.self, name: "OfflineEngineAppend")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        #expect(directory.path(percentEncoded: false).contains(" "), "the premise: a production-shaped path")
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "append-\(UUID().uuidString)"
        let url = URL(string: "https://example.invalid/media?itag=18")!

        for (offset, bytes) in [(Int64(0), "first"), (Int64(5), "secon")] {
            let (task, side) = await runSideTask(TenByteFileURLProtocol.self, url: url, offset: offset, description: id)
            let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
            try Data(bytes.utf8).write(to: location)
            engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        }
        await waitUntil { collector.events.contains { if case .finished(let finished) = $0 { finished == id } else { false } } }
        await engine.cancel(id: id)   // the hanging next-chunk task the first chunk issued

        let tmp = directory.appending(path: "\(id).tmp")
        #expect((try? Data(contentsOf: tmp)).map { String(decoding: $0, as: UTF8.self) } == "firstsecon",
                "the second chunk replaced the first instead of appending")
    }

    /// Review F4: only `start`/`resume` registered `walks[id]` — a relaunch-re-attached walk
    /// enters through the delegate's `issueChunk` and never did, so a boundary `pause` returned
    /// a nil token and the later resume restarted from zero via `engine.start` (deleting the
    /// `.tmp`). `issueChunk` must register the token itself.
    @Test func aReattachedWalkRegistersItsTokenSoABoundaryPauseCanResume() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let id = "boundary-reattach"
        let url = URL(string: "https://example.invalid/media?itag=140")!

        // The live task from the PREVIOUS launch — `start` was never called this session.
        let (task, side) = await runSideTask(PartialChunkURLProtocol.self, url: url, description: id)

        // The delegate appends the chunk and crosses the boundary (issues the next chunk, which
        // the engine's failing protocol immediately retires — the no-live-task window).
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        for _ in 0..<2000 {
            if await engine.liveIds().isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }

        let token = try #require(await engine.pause(id: id), "boundary pause on a reattached walk lost its token")
        let decoded = try JSONDecoder().decode(WireToken.self, from: token)
        #expect(decoded.url == url)
        #expect(decoded.userAgent == "UA")

        // And the resume continues from the `.tmp` (no `start`, which would have deleted it).
        await engine.resume(id: id, resumeData: token, allowsCellular: true)
        let tmp = directory.appending(path: "\(id).tmp")
        #expect((try? Data(contentsOf: tmp))?.count == 5)
    }

    /// A real `URLSessionDownloadTask` that has ALREADY run against `protocolClass` on its own
    /// side session, so the response the engine's delegate then reads off it (a 206 and its
    /// `Content-Range`) is the real thing rather than a stub. The session comes back with it — the
    /// delegate entry points take it as their first argument.
    private func runSideTask(_ protocolClass: AnyClass, url: URL, offset: Int64 = 0,
                             description: String) async
        -> (task: URLSessionDownloadTask, session: URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass]
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.setValue(ProgressiveEngine.rangeHeader(offset: offset), forHTTPHeaderField: "Range")
        request.setValue("UA", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request) { _, _, _ in }
        task.taskDescription = description
        task.resume()
        await waitUntil { task.state == .completed }
        return (task, session)
    }

    /// A chunk request that never answers — the task stays live so a test can pause it — and
    /// records the engine's OWN `URLSessionTask` (keyed by `taskDescription`) so the test can hand
    /// the delegate that exact task's late completion.
    nonisolated final class HangingURLProtocol: StubURLProtocol {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var tasks: [String: URLSessionTask] = [:]

        /// Keyed by the whole `taskDescription`, matched by row id — the description carries the
        /// walk's generation (`<id>#<n>`), and a test that wants the id's CURRENT task must not
        /// have to know which generation it is on.
        static func task(_ id: String) -> URLSessionTask? {
            lock.withLock { tasks.first { $0.key == id || $0.key.hasPrefix("\(id)#") }?.value }
        }

        override func startLoading() {
            guard let task, let id = task.taskDescription else { return }
            Self.lock.withLock { Self.tasks[id] = task }
        }
    }

    /// Stop identity is the TASK, not the row: `resume` clears the row from the engine's stop set
    /// before the background daemon delivers the PAUSED task's `.cancelled` completion, so that
    /// late completion read as a system cancel and failed the freshly resumed row — while the
    /// chunk `resume` had just issued kept downloading until `.finished` deleted it as garbage.
    /// (A Wi-Fi/cellular flap driving the gate closed then open back-to-back reaches this.)
    @Test func aLateCancelFromThePausedTaskNeverFailsTheResumedWalk() async throws {
        let (engine, directory) = makeStubbedEngine(HangingURLProtocol.self, name: "OfflineEngineStopIdentity")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }

        let id = "stop-identity-\(UUID().uuidString)"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)
        await waitUntil { HangingURLProtocol.task(id) != nil }
        let pausedTask = try #require(HangingURLProtocol.task(id))

        let token = try #require(await engine.pause(id: id))
        await engine.resume(id: id, resumeData: token, allowsCellular: true)
        // The completion the daemon delivers for the task `pause` cancelled, arriving after the
        // resume already cleared the row.
        let side = URLSession(configuration: .ephemeral)
        engine.urlSession(side, task: pausedTask, didCompleteWithError: URLError(.cancelled))

        // FIFO sentinel: the stream preserves order, so once this failure arrives every earlier
        // yield has been collected too.
        var request = URLRequest(url: url)
        request.setValue("UA", forHTTPHeaderField: "User-Agent")
        let sentinel = side.downloadTask(with: request)   // never resumed; carries the request shape
        sentinel.taskDescription = "sentinel"
        engine.urlSession(side, task: sentinel, didCompleteWithError: URLError(.timedOut))
        await waitUntil { collector.events.contains { event in
            if case .failed(let failedId, _) = event { return failedId == "sentinel" }
            return false
        } }

        #expect(!collector.events.contains { event in
            if case .failed(let failedId, _) = event { return failedId == id }
            return false
        }, "the resumed walk must not be failed by its own paused task's late cancellation")
    }

    // MARK: - Walk generations (Cubic R4-3 / CF-D-10 / CF-D-18)

    /// A walk restarted after a cancel used to inherit its predecessor's callbacks: `start` cleared
    /// the row from the stop set, so the older task's straggler chunk sailed through the kill-switch
    /// guard, appended into the NEW walk's `.tmp` and could report it finished. Every
    /// start/resume/pause/cancel bumps the id's generation, every chunk carries the generation it
    /// was issued under, and a callback from an older one is dropped whole — no append, no next
    /// chunk, no `.finished`, no `.failed`.
    @Test func aStragglerChunkFromASupersededWalkIsDroppedWhole() async throws {
        let (engine, directory) = makeStubbedEngine(HangingURLProtocol.self, name: "OfflineEngineGenerations")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }

        let id = "superseded-\(UUID().uuidString)"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)
        await waitUntil { HangingURLProtocol.task(id) != nil }
        let stale = try #require(HangingURLProtocol.task(id) as? URLSessionDownloadTask)
        await engine.cancel(id: id)
        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)   // a fresh walk

        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }
        let side = URLSession(configuration: .ephemeral)
        engine.urlSession(side, downloadTask: stale, didFinishDownloadingTo: location)

        // FIFO sentinel: the stream preserves order, so once this failure arrives anything the
        // straggler yielded has been collected too.
        var request = URLRequest(url: url)
        request.setValue("UA", forHTTPHeaderField: "User-Agent")
        let sentinel = side.downloadTask(with: request)   // never resumed; carries the request shape
        sentinel.taskDescription = "sentinel"
        engine.urlSession(side, task: sentinel, didCompleteWithError: URLError(.timedOut))
        await waitUntil { collector.events.contains { event in
            if case .failed(let failedId, _) = event { return failedId == "sentinel" }
            return false
        } }

        #expect(!collector.events.contains { event in
            switch event {
            case .progress(let eventId, _, _), .finished(let eventId), .failed(let eventId, _): return eventId == id
            }
        }, "a superseded walk's chunk must yield nothing at all")
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(id).tmp").path(percentEncoded: false)),
                "the straggler's bytes must never land in the new walk's partial")
        #expect(FileManager.default.fileExists(atPath: location.path(percentEncoded: false)),
                "the delegate must bail before consuming the chunk")
    }

    /// The other half of the same token: on a background-events relaunch the session re-delivers a
    /// previous launch's chunk before any `start`/`resume` runs, so the engine holds NO generation
    /// for that id. That callback must be ADOPTED, not dropped — the walk's `.tmp` is the only
    /// thing that survived the launch and it continues from there to completion.
    @Test func aRelaunchChunkWithNoGenerationContinuesTheWalkToCompletion() async throws {
        let (engine, directory) = makeStubbedEngine(SplitFileURLProtocol.self, name: "OfflineEngineRelaunch")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }

        let id = "relaunch-\(UUID().uuidString)"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        // The previous launch's chunk 0; its description carries no generation, exactly like a
        // pre-relaunch task.
        let (task, side) = await runSideTask(SplitFileURLProtocol.self, url: url, description: id)

        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }
        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)

        await waitUntil { collector.events.contains { if case .finished = $0 { return true }; return false } }
        #expect((try? Data(contentsOf: directory.appending(path: "\(id).tmp")))?.count == 10,
                "the adopted walk must continue the SAME partial, not restart it")
    }

    /// Cubic R7-5: the per-id generation counter restarted at 1 in EVERY launch, so a previous
    /// launch's late `X#1` chunk passed `isCurrent`'s equality against this launch's own first walk.
    /// It was taken as current, its offset did not match the partial this launch is continuing, and
    /// the mismatch threw — the `catch` then deleted the whole `.tmp` and failed the row, losing a
    /// download that was fine. Generations are launch-unique, so a description this process never
    /// issued is simply stale. (Adoption is unchanged: an id with NO generation here still adopts —
    /// `aRelaunchChunkWithNoGenerationContinuesTheWalkToCompletion` above.)
    @Test func aPreviousLaunchsChunkNeverCollidesWithThisLaunchsWalk() async throws {
        let (engine, directory) = makeStubbedEngine(HangingURLProtocol.self, name: "OfflineEngineLaunchGen")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }

        let id = "launch-gen-\(UUID().uuidString)"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        // This launch continues the partial the previous one left behind — the relaunch shape.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appending(path: "\(id).tmp")
        try Data("chunk".utf8).write(to: tmp)
        let token = try JSONEncoder().encode(WireToken(url: url, userAgent: "UA"))
        await engine.resume(id: id, resumeData: token, allowsCellular: true)
        await waitUntil { HangingURLProtocol.task(id) != nil }

        // The PREVIOUS launch's chunk 0, described with the generation that launch's first walk
        // was issued under — the one a per-process counter starting at 1 reissues here.
        let (stale, side) = await runSideTask(PartialChunkURLProtocol.self, url: url,
                                              description: ProgressiveEngine.taskKey(id, 1))

        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }
        engine.urlSession(side, downloadTask: stale, didFinishDownloadingTo: location)

        // FIFO sentinel: the stream preserves order, so once this arrives anything the straggler
        // yielded has been collected too.
        var request = URLRequest(url: url)
        request.setValue(ProgressiveEngine.rangeHeader(offset: 0), forHTTPHeaderField: "Range")
        request.setValue("UA", forHTTPHeaderField: "User-Agent")
        let sentinel = side.downloadTask(with: request)   // never resumed; carries the request shape
        sentinel.taskDescription = "sentinel"
        engine.urlSession(side, task: sentinel, didCompleteWithError: URLError(.timedOut))
        await waitUntil { collector.events.contains { event in
            if case .failed(let failedId, _) = event { return failedId == "sentinel" }
            return false
        } }

        #expect(!collector.events.contains { event in
            switch event {
            case .progress(let eventId, _, _), .finished(let eventId), .failed(let eventId, _): return eventId == id
            }
        }, "a chunk from a walk this launch never issued must yield nothing at all")
        #expect((try? Data(contentsOf: tmp))?.count == 5, "and it must never cost the partial it collided with")
        #expect(FileManager.default.fileExists(atPath: location.path(percentEncoded: false)),
                "the delegate must bail before consuming the chunk")
    }

    /// R4-3's wasted full download: `start` deleted the partial unconditionally, so the walk a
    /// relaunch or a retry restarts re-downloads bytes that are already on disk. With the
    /// generation token silencing the older walk, a start whose token IS the walk already
    /// registered for the id continues its partial — and a start on a DIFFERENT stream still
    /// begins clean, because two streams' bytes must never be spliced.
    @Test func aRestartWithTheSameTokenContinuesThePartialAndADifferentOneDoesNot() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let id = "restart-partial"
        let url = URL(string: "https://example.invalid/media?itag=140")!
        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appending(path: "\(id).tmp")
        try Data(repeating: 7, count: 64).write(to: tmp)

        await engine.start(id: id, url: url, userAgent: "UA", allowsCellular: true)
        #expect((try? Data(contentsOf: tmp))?.count == 64, "the same walk's bytes are its resume point")

        await engine.start(id: id, url: URL(string: "https://example.invalid/other")!,
                           userAgent: "UA", allowsCellular: true)
        #expect(!FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)),
                "a different stream must never splice onto the old bytes")
    }

    /// Serves a five-byte 206 chunk at the request's own offset out of a TEN-byte file, so a
    /// two-chunk walk actually completes.
    nonisolated final class SplitFileURLProtocol: StubURLProtocol {
        override func startLoading() {
            let offset = ProgressiveEngine.offset(fromRangeHeader: request.value(forHTTPHeaderField: "Range"))
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes \(offset)-\(offset + 4)/10"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// The missing-partial branch took ANY chunk as the file start: the offset guard lived only in
    /// the append branch, so a stale relaunch task landing after the `.tmp` was removed produced a
    /// file beginning mid-stream that the walk then appended to and marked complete.
    @Test func aMidStreamChunkWithNoPartialOnDiskFailsInsteadOfBecomingTheFileStart() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "stale-offset"

        let (task, side) = await runSideTask(PartialChunkURLProtocol.self,
                                            url: URL(string: "https://example.invalid/media?itag=140")!,
                                            offset: 10_485_760, description: id)

        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }
        let tmp = directory.appending(path: "\(id).tmp")
        #expect(!FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)), "the premise: the partial is gone")

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)

        await waitUntil { collector.events.contains { if case .failed = $0 { return true }; return false } }
        #expect(!collector.events.contains { if case .progress = $0 { return true }; return false },
                "a chunk that starts mid-stream must never become the file's first bytes")
        #expect(!FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)),
                "the mismatched chunk must not be left on disk as the partial")
    }

    /// A server error carries the resume token the same way a transport failure does — the `.tmp`
    /// is untouched, so the manager's retry continues the walk from it instead of restarting.
    @Test func aServerErrorChunkCarriesTheResumeToken() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "server-error"

        let (task, side) = await runSideTask(ServerErrorURLProtocol.self,
                                            url: URL(string: "https://example.invalid/media?itag=140")!,
                                            description: id)
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("body".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)

        await waitUntil { collector.events.contains { if case .failed = $0 { return true }; return false } }
        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .http(let status, let resumeData) = failure else {
            Issue.record("expected an http failure, got \(failure)")
            return
        }
        #expect(status == 503)
        #expect(resumeData != nil, "without the token the manager's retry restarts the walk from zero")
    }

    /// Serves a 416 with `Content-Range: bytes */<total>` — what googlevideo answers when the walk
    /// asks for an offset at or past the end of the file. The total rides in the URL's `total`
    /// query item rather than a static, so two tests can drive different totals in parallel.
    nonisolated final class RangeNotSatisfiableURLProtocol: StubURLProtocol {
        override func startLoading() {
            let total = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "total" }?.value ?? "0"
            let response = HTTPURLResponse(url: request.url!, statusCode: 416, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes */\(total)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Cubic R6-3: if the app dies between the engine's `.finished` and the manager's file move,
    /// the row is re-queued carrying a token for a `.tmp` that is ALREADY whole — and `resume`
    /// then asks for `bytes=<total>-`, which is a 416. Failing with the token made every Retry
    /// re-issue the same 416 forever; the only exit was Remove plus a full re-download. A partial
    /// that matches the total is simply finished.
    @Test func a416OnACompletePartialFinishesTheWalkInsteadOfLooping() async throws {
        let (engine, directory) = makeStubbedEngine(RangeNotSatisfiableURLProtocol.self,
                                                    name: "OfflineEngine416")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "range-complete"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appending(path: "\(id).tmp")
        try Data("chunk".utf8).write(to: tmp)   // 5 bytes: the whole file

        // `resume`, not `start`: this is the relaunch shape — the row came back carrying a token
        // for a partial that is already whole, and `resume` walks from the `.tmp`'s own size.
        let token = try JSONEncoder().encode(
            WireToken(url: URL(string: "https://example.invalid/media?itag=140&total=5")!, userAgent: "UA"))
        await engine.resume(id: id, resumeData: token, allowsCellular: true)

        await waitUntil { collector.events.contains { if case .finished = $0 { return true }; return false } }
        #expect(!collector.events.contains { if case .failed = $0 { return true }; return false },
                "a complete partial must never be reported as a failure the retry re-issues")
        #expect(FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)),
                "the finished bytes stay for the manager to move")
    }

    /// The other arm: a 416 whose partial does NOT match the total (or that carries no total at
    /// all) restarts clean ONCE — the `.tmp` and the token both go, so the next attempt walks from
    /// offset 0 and a second 416 is impossible.
    @Test func a416OnAMismatchedPartialRestartsCleanWithNoToken() async throws {
        let (engine, directory) = makeStubbedEngine(RangeNotSatisfiableURLProtocol.self,
                                                    name: "OfflineEngine416")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "range-mismatch"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appending(path: "\(id).tmp")
        try Data("chunk".utf8).write(to: tmp)

        let token = try JSONEncoder().encode(
            WireToken(url: URL(string: "https://example.invalid/media?itag=140&total=999")!, userAgent: "UA"))
        await engine.resume(id: id, resumeData: token, allowsCellular: true)

        await waitUntil { collector.events.contains { if case .failed = $0 { return true }; return false } }
        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .http(let status, let resumeData) = failure else {
            Issue.record("expected an http failure, got \(failure)")
            return
        }
        #expect(status == 416)
        #expect(resumeData == nil, "keeping the token is what made the 416 loop forever")
        #expect(!FileManager.default.fileExists(atPath: tmp.path(percentEncoded: false)),
                "the unusable partial must go, or the restart is not a restart")
    }

    /// Serves a 503 with a body — the shape a transient googlevideo error has.
    nonisolated final class ServerErrorURLProtocol: StubURLProtocol {
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("body".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Cubic R2-1: iOS cancels background tasks the engine never asked to stop (force-quit, a
    /// background-session disconnect). Swallowing EVERY `.cancelled` as "our own pause/cancel"
    /// left such a row at "Saving…" with no task, so the manager's `active` claim was never
    /// released and `schedule()` refused every other queued row for the rest of the session.
    /// Only an id in the engine's own stop set is silent.
    @Test func aSystemCancelFailsTheWalkWhileOurOwnStopStaysSilent() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }

        let side = URLSession(configuration: .ephemeral)
        func stoppedTask(_ id: String) -> URLSessionTask {
            var request = URLRequest(url: URL(string: "https://example.invalid/media?itag=140")!)
            request.setValue("UA", forHTTPHeaderField: "User-Agent")
            let task = side.downloadTask(with: request)   // never resumed; carries the request shape
            task.taskDescription = id
            return task
        }

        await engine.cancel(id: "ours")   // bumps the generation: this completion is ours, stay silent
        engine.urlSession(side, task: stoppedTask("ours"), didCompleteWithError: URLError(.cancelled))
        engine.urlSession(side, task: stoppedTask("theirs"), didCompleteWithError: URLError(.cancelled))

        // Cubic R7-23: waiting for `count == 1` and asserting `.first` passed or failed on the 1 ms
        // poll — a regression that yields BOTH is a count of 1 for as long as the collector is
        // between the two. The FIFO sentinel (the idiom the generation tests use) is the ordering:
        // once it arrives, every earlier yield has been collected, so "ours said nothing" is a
        // statement about the whole stream rather than about a moment in it.
        engine.urlSession(side, task: stoppedTask("sentinel"), didCompleteWithError: URLError(.timedOut))
        await waitUntil { collector.events.contains { event in
            if case .failed(let failedId, _) = event { return failedId == "sentinel" }
            return false
        } }

        let failures = collector.events.compactMap { event -> (id: String, resumeData: Data?)? in
            guard case .failed(let id, .network(let resumeData)) = event, id != "sentinel" else { return nil }
            return (id, resumeData)
        }
        #expect(collector.events.count == 2, "our own stop must yield nothing at all")
        #expect(failures.map(\.id) == ["theirs"])
        #expect(failures.first?.resumeData != nil, "the failure must carry the resume token so the row can continue")
    }

    /// Serves a 206 whose `Content-Range` names no total (`bytes 0-4/*` — what a proxy or a CDN
    /// edge that strips the length produces).
    nonisolated final class UnboundedChunkURLProtocol: StubURLProtocol {
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": "bytes 0-4/*"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Cubic R2-7: `total(fromContentRange:)` is nil for `bytes 0-x/*` (and for a missing
    /// header), and the walk's `else` branch called that `.finished` — a 10 MB partial renamed
    /// to the final file and shown as a completed save. A total the walk cannot read is a
    /// failure, never a completion.
    @Test func aPartialChunkWithNoParseableTotalFailsInsteadOfFinishing() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "unbounded-total"
        let url = URL(string: "https://example.invalid/media?itag=140")!

        let (task, side) = await runSideTask(UnboundedChunkURLProtocol.self, url: url, description: id)

        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }
        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)

        await waitUntil {
            collector.events.contains { if case .failed = $0 { return true } else { return false } }
        }
        #expect(!collector.events.contains { if case .finished = $0 { return true } else { return false } },
                "a partial with no readable total must never be reported finished")

        // Part A review, Minor 4: the point of putting the guard INSIDE the `do` rather than
        // reusing the `catch` (which deletes the partial) is that the walk stays resumable — the
        // row fails with Retry, and Retry continues from the bytes already on disk instead of
        // re-downloading the file. Assert both halves, or a refactor that folds the guard into the
        // `catch` passes green while silently losing the resume point.
        #expect((try? Data(contentsOf: directory.appending(path: "\(id).tmp")))?.count == 5,
                "the partial must stay on disk — it is the engine's resume point")
        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .network(let resumeData) = failure else {
            Issue.record("expected a resumable transport failure, got \(failure)")
            return
        }
        #expect(resumeData != nil, "without the token the retry restarts the walk from zero")
    }

    /// Fix r5 N4-5: a 206 that carries no bytes leaves the `.tmp` where it was, and the walk asked for
    /// the same range again, at once, for as long as the server kept answering empty. The second
    /// empty answer in a row fails resumably instead (the partial and the token kept).
    @Test func twoEmptyChunksInARowFailResumablyInsteadOfLooping() async throws {
        let (engine, directory) = makeStubbedEngine(HangingURLProtocol.self, name: "OfflineEngineEmpty206")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "empty-206-\(UUID().uuidString)"
        try OfflineManager.prepareDirectory(directory)
        let partial = directory.appending(path: "\(id).tmp")
        try Data("first".utf8).write(to: partial)                           // 5 of 10 bytes on disk
        let url = URL(string: "https://example.invalid/media?itag=140")!

        for _ in 0..<2 {                                                    // the same range, empty twice
            let (task, side) = await runSideTask(TenByteFileURLProtocol.self, url: url, offset: 5, description: id)
            let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
            try Data().write(to: location)
            defer { try? FileManager.default.removeItem(at: location) }
            engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        }
        await waitUntil { collector.events.contains { if case .failed = $0 { true } else { false } } }
        await engine.cancel(id: id)                                         // the hanging re-request, if any

        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .network(let resumeData) = failure else {
            Issue.record("expected the resumable transport failure, got \(failure)"); return
        }
        #expect(resumeData != nil, "without the token the retry restarts from zero")
        #expect((try? Data(contentsOf: partial))?.count == 5, "the partial is the resume point")
    }

    /// Serves an empty 200: the server ignored the `Range` and answered "the whole file" with nothing.
    nonisolated final class EmptyWholeFileURLProtocol: StubURLProtocol {
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Fix r5 N4-5: a 200 replaces the partial with its body, so an EMPTY 200 became a 0-byte `.tmp`
    /// whose total (`written`) it had just met: `.finished`, and the row showed a 0-byte file as saved.
    /// It fails resumably instead, before touching the partial.
    @Test func anEmptyWholeFileAnswerFailsInsteadOfSavingZeroBytes() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "empty-200-\(UUID().uuidString)"
        try OfflineManager.prepareDirectory(directory)
        let partial = directory.appending(path: "\(id).tmp")
        try Data("first".utf8).write(to: partial)
        let url = URL(string: "https://example.invalid/media?itag=140")!
        let (task, side) = await runSideTask(EmptyWholeFileURLProtocol.self, url: url, offset: 5, description: id)
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data().write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        await waitUntil { collector.events.contains { event in
            switch event { case .failed, .finished: true; default: false }
        } }

        #expect(!collector.events.contains { if case .finished = $0 { true } else { false } },
                "an empty answer was saved as a 0-byte file")
        #expect(collector.events.contains { if case .failed(_, .network(let token)) = $0 { token != nil } else { false } })
        #expect((try? Data(contentsOf: partial))?.count == 5, "the empty answer replaced the partial")
    }

    /// Serves five bytes as a 206 whose `Content-Range` is the request URL's `cr` query item,
    /// verbatim -- per request, so parallel tests never share a script.
    nonisolated final class ScriptedRangeURLProtocol: StubURLProtocol {
        override func startLoading() {
            let header = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "cr" }?.value ?? ""
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Range": header])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("chunk".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Stage 3c S4-1: `Content-Range` is input from the network. A 206 that does not start at the
    /// requested offset, or whose total is not a real size past its own end, is never written (a
    /// misaligned append corrupts the media; a `/0` or `/-1` total called a 5-byte prefix saved).
    /// Each fails resumably, the token kept. A misaligned start (the first argument) also restarts
    /// the walk clean, deleting the partial (O3, `aMisalignedChunkRestartsTheWalkCleanInsteadOfKeepingThePartial`;
    /// no partial is staged here); the other four leave the partial as it was.
    @Test(arguments: ["bytes 5-9/10",          // starts away from the requested offset 0
                      "bytes 0-4/0",           // no size at all
                      "bytes 0-4/-1",          // a negative size
                      "bytes 0-4/3",           // a size that ends before the chunk does
                      ""])                     // no range to check
    func aChunkWhoseContentRangeDoesNotFitTheRequestIsNeverWritten(contentRange: String) async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "bad-range-\(UUID().uuidString)"
        var components = URLComponents(string: "https://example.invalid/media?itag=140")!
        components.queryItems?.append(URLQueryItem(name: "cr", value: contentRange))
        let (task, side) = await runSideTask(ScriptedRangeURLProtocol.self, url: components.url!, description: id)
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        await waitUntil { collector.events.contains { if case .failed = $0 { true } else { false } } }

        #expect(!collector.events.contains { if case .finished = $0 { true } else { false } },
                "\(contentRange): reported finished")
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "\(id).tmp").path(percentEncoded: false)),
                "\(contentRange): the chunk was written")
        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .network(let resumeData) = failure else {
            Issue.record("\(contentRange): expected the resumable transport failure, got \(failure)")
            return
        }
        #expect(resumeData != nil, "\(contentRange): without the token the retry restarts from zero")
    }

    /// Stage 7 r2 O3: a 206 that starts away from the requested offset takes the walk's restart-clean
    /// arm: the partial goes, so the Retry starts at 0 and self-heals, instead of asking for the same
    /// misaligned answer on every Retry. Still resumable (the token keeps the URL), still unwritten.
    @Test func aMisalignedChunkRestartsTheWalkCleanInsteadOfKeepingThePartial() async throws {
        let (engine, directory) = makeStubbedEngine()
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let collector = EventCollector()
        let consumer = collector.consume(engine.events)
        defer { consumer.cancel() }
        let id = "misaligned-\(UUID().uuidString)"
        try OfflineManager.prepareDirectory(directory)
        let partial = directory.appending(path: "\(id).tmp")
        try Data("first".utf8).write(to: partial)                       // chunk 1 on disk: 5 bytes
        var components = URLComponents(string: "https://example.invalid/media?itag=140")!
        components.queryItems?.append(URLQueryItem(name: "cr", value: "bytes 0-4/10"))   // chunk 1 again
        let (task, side) = await runSideTask(ScriptedRangeURLProtocol.self, url: components.url!, offset: 5, description: id)
        let location = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        try Data("chunk".utf8).write(to: location)
        defer { try? FileManager.default.removeItem(at: location) }

        engine.urlSession(side, downloadTask: task, didFinishDownloadingTo: location)
        await waitUntil { collector.events.contains { if case .failed = $0 { true } else { false } } }

        #expect(!FileManager.default.fileExists(atPath: partial.path(percentEncoded: false)),
                "the partial stayed, so every Retry asks the same misaligned offset again")
        let failure = try #require(collector.events.compactMap { event -> OfflineDownloadFailure? in
            if case .failed(_, let failure) = event { return failure } else { return nil }
        }.first)
        guard case .network(let resumeData) = failure else {
            Issue.record("expected the resumable transport failure, got \(failure)")
            return
        }
        #expect(resumeData != nil)
    }

    // MARK: - Chunked engine arithmetic (googlevideo throttles single long GETs on adaptive
    // formats to ~playback rate — measured 31 KB/s plain vs 11.4 MB/s for a 10 MB Range, 2026-09-01)

    @Test func theEngineWalksTheFileInTenMegabyteRanges() {
        #expect(ProgressiveEngine.rangeHeader(offset: 0) == "bytes=0-10485759")
        #expect(ProgressiveEngine.rangeHeader(offset: 10_485_760) == "bytes=10485760-20971519")
    }

    @Test func theEngineReadsTheTotalAndOffsetFromContentRange() {
        #expect(ProgressiveEngine.total(fromContentRange: "bytes 0-10485759/136852236") == 136_852_236)
        #expect(ProgressiveEngine.total(fromContentRange: "bytes */136852236") == 136_852_236)
        #expect(ProgressiveEngine.total(fromContentRange: nil) == nil)
        #expect(ProgressiveEngine.offset(fromRangeHeader: "bytes=10485760-20971519") == 10_485_760)
        #expect(ProgressiveEngine.offset(fromRangeHeader: nil) == 0)
    }

    // MARK: - Storage compliance

    @Test func theFirstEngineStartCreatesTheOfflineDirectoryExcludedFromBackup() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        #expect(!FileManager.default.fileExists(atPath: rig.directory.path(percentEncoded: false)))
        _ = await save(rig)
        let values = try rig.directory.resourceValues(forKeys: [.isExcludedFromBackupKey, .isDirectoryKey])
        #expect(values.isDirectory == true)
        #expect(values.isExcludedFromBackup == true)
    }

    // MARK: - Batched teardown (Cubic P3-3)

    /// Settings' Clear-all used to loop `delete(id)`, and every `delete` ends with `schedule()` —
    /// which picks a still-existing queued row and begins its resolve (a real InnerTube POST)
    /// before the loop's next iteration deletes it. One teardown of the whole batch under the
    /// actor, one `schedule()` at the end: nothing starts, no rate-limited resolve is burned.
    @Test func clearingEveryRowTearsThemDownWithoutStartingAnyOfThem() async throws {
        let rig = makeRig(); defer { rig.cleanUp() }
        var ids: [String] = []
        for index in 0..<3 {
            let item = makeOfflineItem("vid-queued-\(index)", title: "Lecture \(index)")
            try rig.store.insert(item)
            ids.append(item.id)
        }
        await rig.manager.deleteAll(ids)
        #expect(rig.rowCount() == 0)
        #expect(rig.resolver.calls.isEmpty, "a clear must not burn a resolve on a row it is deleting")
        #expect(rig.engine.starts.isEmpty, "a clear must never start a row it is deleting")
    }

    /// Task 18 (CF-G-4): the account wipe stops every save before it deletes the files they are
    /// writing into. Same batching rule as `deleteAll` — a `schedule()` per cancelled row picks the
    /// next still-queued row and begins its resolve, so the loop would START work it is there to
    /// stop. Rows SURVIVE as `cancelled` (that is what `cancel` means); `deleteAll` takes them next.
    @Test func cancellingEveryRowStopsThemWithoutStartingAnyOfThem() async throws {
        let rig = makeRig(); defer { rig.cleanUp() }
        for index in 0..<3 {
            try rig.store.insert(makeOfflineItem("vid-queued-\(index)", title: "Lecture \(index)"))
        }
        await rig.manager.cancelAll()

        #expect(rig.rowCount() == 3)
        #expect(rig.store.items.allSatisfy { $0.status == OfflineStatus.cancelled.rawValue })
        #expect(rig.resolver.calls.isEmpty, "a cancel-all must not burn a resolve on a row it is stopping")
        #expect(rig.engine.starts.isEmpty, "a cancel-all must never start a row it is stopping")
    }

    /// CF-A-59: a save for a departing account must never land. It used to be refused only if it
    /// STARTED before the wipe's `cancelAll()` — one started during `deleteAll` (the UI is live
    /// until the drop) inserted after the id snapshot and survived a wipe booked as paid. The
    /// refusal is by OWNER now, checked in the insert's own main-actor write; `false` is the other
    /// direction: an owner nobody is deleting still saves in the same window.
    @Test(arguments: [true, false])
    func aSaveStartedDuringTheWipeIsRefusedOnlyForADepartingOwner(departing: Bool) async throws {
        let rig = makeRig(); defer { rig.cleanUp() }
        let doomed = makeOfflineItem("vid-doomed0", title: "Lecture", status: .completed, userId: "uid-a")
        try rig.store.insert(doomed)
        rig.engine.cancelHeld = [doomed.id]
        rig.flags.refusedOwners = ["uid-a"]
        let wiping = Task { await rig.manager.deleteAll([doomed.id]) }
        await waitUntil { rig.engine.cancelEntered.contains(doomed.id) }

        var metadata = Self.metadata
        metadata.userId = departing ? "uid-a" : "uid-b"
        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)
        rig.engine.cancelHeld = []
        _ = await wiping.value

        #expect((rig.persisted(videoId: Self.lectureVideoId) == nil) == departing,
                departing ? "a save for the departing account landed after the wipe's snapshot"
                          : "another owner's save was refused")
    }

    /// Cubic P3: a save whose owner starts departing mid-save must never end with NEITHER copy — the
    /// old one torn down by the upsert and the new one refused at the insert. The departure lands
    /// while the old copy's cancel is parked (the one deterministic handle on that window); the
    /// holder's copy must still be on disk, or the save must have landed before the departure did
    /// (in which case the wipe's id snapshot, taken after the marker, covers it).
    @Test func aSaveNeverTearsDownTheOldCopyAndThenRefusesItsOwnInsert() async throws {
        let rig = makeRig(); defer { rig.cleanUp() }
        let holders = makeOfflineItem(Self.lectureVideoId, title: "Lecture", status: .completed, userId: "uid-b")
        holders.localPath = "\(holders.id).m4a"
        try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
        let file = OfflineStorage.fileURL(relativePath: holders.localPath!, base: rig.base)
        try Data("x".utf8).write(to: file)
        try rig.store.insert(holders)
        // Read NOW: the upsert rewrites this same model object in place, `id` included.
        let holdersId = holders.id
        rig.engine.cancelHeld = [holdersId]
        var metadata = Self.metadata
        metadata.userId = "uid-a"
        let saving = Task { [metadata] in
            await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)
        }
        await waitUntil { rig.engine.cancelEntered.contains(holdersId) }

        rig.flags.refusedOwners = ["uid-a"]
        rig.engine.cancelHeld = []
        await saving.value

        let landed = rig.persisted(videoId: Self.lectureVideoId)
        let holdersIntact = rig.persisted(id: holdersId) != nil && FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        #expect(landed?.userId == "uid-a" || holdersIntact,
                "the old copy was torn down and the save that did it was refused: the video is gone")
    }

    /// Patch round P3: a refused save must refuse BEFORE the upsert tears the old copy down.
    /// `videoId` is unique across accounts, so the old copy can be the device holder's.
    @Test func aRefusedSaveLeavesTheHoldersCopyOfTheSameVideoAlone() async throws {
        let rig = makeRig(); defer { rig.cleanUp() }
        let holders = makeOfflineItem(Self.lectureVideoId, title: "Lecture", status: .completed, userId: "uid-b")
        try rig.store.insert(holders)
        rig.flags.refusedOwners = ["uid-a"]
        var metadata = Self.metadata
        metadata.userId = "uid-a"

        await rig.manager.save(videoId: Self.lectureVideoId, quality: "360p", audioOnly: true, metadata: metadata)

        #expect(rig.persisted(id: holders.id) != nil, "a departed account's refused save destroyed the holder's copy")
    }

    // MARK: - Sweep (Task 7 calls it; the gate answer is injected)

    @Test func sweepDeletesExpiredAndGoneAndKeepsUnreachable() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        func completed(_ videoId: String, daysAgo: Double) throws -> (id: String, file: URL) {
            let item = makeOfflineItem(videoId, title: videoId, status: .completed,
                                       completedAt: rig.flags.now.addingTimeInterval(-daysAgo * 86_400))
            item.localPath = "\(item.id).m4a"
            try FileManager.default.createDirectory(at: rig.directory, withIntermediateDirectories: true)
            let file = OfflineStorage.fileURL(relativePath: item.localPath!, base: rig.base)
            try Data("x".utf8).write(to: file)
            try rig.store.insert(item)
            return (item.id, file)
        }
        let expired = try completed("vidExpired0", daysAgo: 40)
        let fresh = try completed("vidFresh000", daysAgo: 1)
        rig.flags.gate = .unreachable
        await rig.manager.sweep()
        #expect(rig.persisted(id: expired.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: expired.file.path(percentEncoded: false)))
        #expect(rig.persisted(id: fresh.id) != nil)

        rig.flags.gate = .gone
        await rig.manager.sweep()
        #expect(rig.persisted(id: fresh.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: fresh.file.path(percentEncoded: false)))
    }

    /// gstack P1: the sweep walked `.completed` rows only, so a video pulled from the catalog while
    /// its save was queued/paused/failed/running was invisible to it — and `reattach()` resumed the
    /// save on the next launch, after which the NEXT sweep finally deleted it. The gate table
    /// applies to every row; only the TTL half still needs a `completedAt`, which only a completed
    /// row has.
    ///
    /// gstack P2 rides along: the loop used to call `delete(_:)` per row, and every `delete` ends
    /// with a `schedule()` that picks a still-existing queued row and begins its resolve — a real,
    /// rate-limited InnerTube POST for a row the next iteration deletes. One `deleteAll`, one
    /// `schedule()`, exactly like Settings' Clear-all.
    @Test(arguments: [GateAnswer.gone, GateAnswer.notAllowed])
    func theSweepAppliesTheGateTableToEveryRowNotOnlyCompletedOnes(gate: GateAnswer) async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for (index, status) in [OfflineStatus.queued, .paused, .failed, .running].enumerated() {
            let item = makeOfflineItem("vidSweep\(index)", title: "Lecture \(index)", status: status)
            try rig.store.insert(item)
        }
        // One survivor, so the pass is not a WHOLE-library removal — R5-2's belt refuses those.
        let survivor = makeOfflineItem("vidSurvivor", status: .paused)
        try rig.store.insert(survivor)
        rig.flags.gate = gate
        rig.flags.gates = ["vidSurvivor": .allowed]

        await rig.manager.sweep()

        #expect(rig.rowCount() == 1, "auto-delete on catalog removal is not a completed-rows-only rule")
        #expect(rig.persisted(id: survivor.id) != nil)
        #expect(rig.resolver.calls.isEmpty, "the sweep must not burn a resolve on a row it is deleting")
        #expect(rig.engine.starts.isEmpty)
    }

    /// A broken edge does not have to answer uniformly. With 404s on some rows and
    /// a transport error on others, `removed.count < checked` and the belt used to stand down —
    /// deleting the 404 half of a library on exactly the failure it exists to survive. The
    /// denominator is the rows that got an ANSWER, not every row asked.
    @Test func aSweepWhereEveryAnsweringRowIsGoneKeepsThemEvenAlongsideUnreachableRows() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for index in 0..<3 {
            let item = makeOfflineItem("vidMixed\(index)", title: "Lecture \(index)",
                                       status: .completed, completedAt: rig.flags.now)
            try rig.store.insert(item)
        }
        rig.flags.gate = .gone
        rig.flags.gates = ["vidMixed2": .unreachable]   // the same edge, failing differently

        await rig.manager.sweep()

        #expect(rig.rowCount() == 3, "an edge that 404s some rows and drops others is still one edge")
    }

    /// Security r1 P0-1, second half: the belt covered the `.gone` bucket only, so a backend that
    /// answers 200-with-no-flag for every row (a deploy serving a different model, a migration that
    /// nulled the boxed `Boolean`, a WAF's JSON) still deleted the whole library — the SAME
    /// whole-library-in-one-pass shape, through `deleteGateRevoked` instead of `deleteRemoved`.
    /// A gate DELETE verdict is a gate delete verdict: `.gone` and `.notAllowed` are belted
    /// together, on the same answered denominator.
    @Test(arguments: [GateAnswer.notAllowed, .gone])
    func aSweepWhereEveryAnsweringRowSaysDeleteKeepsThemAll(gate: GateAnswer) async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for index in 0..<2 {
            let item = makeOfflineItem("vidRevoked\(index)", title: "Lecture \(index)",
                                       status: .completed, completedAt: rig.flags.now)
            try rig.store.insert(item)
        }
        rig.flags.gate = gate

        await rig.manager.sweep()

        #expect(rig.rowCount() == 2, "a whole-library gate verdict in one pass is drift, not a purge")
    }

    /// The bound, on BOTH delete verdicts: two rows, one allowed and one refused, is a real
    /// per-video revocation (or a real catalog removal) and the refused row goes. Parameterised —
    /// adversarial r1 P2-2 asks for the `.gone`-plus-`.allowed` shape by name, and it is the same
    /// belt arithmetic as `.notAllowed`, not a second rule.
    @Test(arguments: [GateAnswer.notAllowed, GateAnswer.gone])
    func aSweepWithOneAllowedRowStillDeletesTheRefusedOne(gate: GateAnswer) async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for name in ["vidRevokedOne", "vidAllowedOne"] {
            let item = makeOfflineItem(name, title: name, status: .completed, completedAt: rig.flags.now)
            try rig.store.insert(item)
        }
        rig.flags.gate = gate
        rig.flags.gates = ["vidAllowedOne": .allowed]

        await rig.manager.sweep()

        #expect(rig.rowCount() == 1)
        #expect(rig.persisted(videoId: "vidAllowedOne") != nil)
    }

    /// Batch A review SR-m2 / adversarial r1 P2-2: the belt's denominator is the ANSWERING rows,
    /// and the two delete verdicts share ONE bucket — so a pass that answers `.gone` for one row,
    /// `.notAllowed` for another and nothing else is still "every answer said delete", which is
    /// drift, not a purge. Both stay. The per-verdict tests above only ever drive one answer, so
    /// nothing pinned the mixed shape a half-broken backend actually produces.
    @Test func aSweepMixingGoneAndNotAllowedWithNoAllowedRowKeepsThemAll() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        for name in ["vidGoneMix", "vidRevokedMix", "vidDeadEdgeMix"] {
            let item = makeOfflineItem(name, title: name, status: .completed, completedAt: rig.flags.now)
            try rig.store.insert(item)
        }
        rig.flags.gates = ["vidGoneMix": .gone, "vidRevokedMix": .notAllowed,
                           // Discounted from the denominator, so it cannot rescue the other two.
                           "vidDeadEdgeMix": .unreachable]

        await rig.manager.sweep()

        #expect(rig.rowCount() == 3, "404 for one row and no-flag for another is one broken edge, not two verdicts")
    }

    /// The TTL half is a LOCAL decision — nothing the network said — so the belt never covers it:
    /// an expired row goes even in the pass where every gate answer is belted.
    @Test func anExpiredRowStillDeletesWhileTheGateVerdictsAreBelted() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let expired = makeOfflineItem("vidTTLExpired", status: .completed,
                                      completedAt: rig.flags.now.addingTimeInterval(-40 * 86_400))
        try rig.store.insert(expired)
        for index in 0..<2 {
            let item = makeOfflineItem("vidBelted\(index)", title: "Lecture \(index)",
                                       status: .completed, completedAt: rig.flags.now)
            try rig.store.insert(item)
        }
        rig.flags.gate = .notAllowed

        await rig.manager.sweep()

        #expect(rig.persisted(id: expired.id) == nil, "the TTL is local: no gate answer belts it")
        #expect(rig.rowCount() == 2)
    }

    /// The bound: ONE row really can leave the catalog, and it still goes.
    @Test func aSweepWhereTheOnlyCheckedRowIsGoneStillDeletesIt() async throws {
        let rig = makeRig(.hls); defer { rig.cleanUp() }
        let item = makeOfflineItem("vidGoneOnly", status: .completed, completedAt: rig.flags.now)
        try rig.store.insert(item)
        rig.flags.gate = .gone

        await rig.manager.sweep()

        #expect(rig.rowCount() == 0)
    }

    // MARK: - Live smoke (plan Task 4 step 2; §15 "simulator download" evidence)

    /// Saves a video (`OFFLINE_LIVE_ID`, else the approved lecture) through the REAL resolver + limiter +
    /// `ProgressiveEngine` over a non-background session (the simulator test host cannot set up a background session —
    /// `OfflineEngineSupport` records the 4097 XPC error): both halves walked and joined into one mp4.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OFFLINE_LIVE"] == "1"))
    func liveSaveLandsAPlayableFileAndTheRowReadsCompleted() async throws {
        let videoId = ProcessInfo.processInfo.environment["OFFLINE_LIVE_ID"] ?? Self.lectureVideoId
        let innerTube = InnerTube(
            keyValueStore: MemoryKV(), availabilityGate: AlwaysAvailable(),
            locale: InnerTubeLocale(hl: "en", gl: "US"),
            remoteConfigURL: URL(string: "https://example.invalid/remote-config.json")!)
        let probe = try await innerTube.resolver.resolve(videoId, purpose: .player, sourceChannelId: nil, forceRefresh: false)
        let files = probe.videoOnly.map { "\($0.width ?? 0)x\($0.height ?? 0) \($0.codecs) \($0.contentLength)" }
        print("[offline-live] \(videoId) client=\(probe.client) videoOnly=\(files)")

        let container = AppContainer.makeModelContainer(inMemory: true)
        let store = OfflineStore(modelContainer: container)
        let base = FileManager.default.temporaryDirectory
            .appending(path: "OfflineManagerLive-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let engine = ProgressiveEngine(directory: OfflineStorage.directoryURL(base: base), configuration: .default)
        let manager = OfflineManager(
            store: store, engine: engine, resolver: LiveStreamResolver(resolver: innerTube.resolver, gate: nil),
            limiterCheck: { await innerTube.rateLimiter.check($0, kind: .prefetch, now: innerTube.clock.now) },
            wifiOnly: { false }, isOnCellular: { false }, baseDirectory: base,
            // `.allowed`, not `.unreachable` (adversarial r1 P1-2): this rig asserts the save
            // COMPLETES, and a save that completes without an affirmative gate answer is the
            // compliance violation, not the evidence. The refusal half is a fakes test
            // (`aStartWhoseGateIsUnreachableParksTheRowInsteadOfWalking`), so it runs in every gate.
            gate: { _, _ in .allowed }, now: { Date() })

        await manager.save(videoId: videoId, quality: "360p", audioOnly: false, metadata: Self.metadata)
        let id = try #require(store.item(videoId: videoId)?.id)
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            let status = store.item(id: id)?.status
            if status == OfflineStatus.completed.rawValue || status == OfflineStatus.failed.rawValue { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        var d = FetchDescriptor<OfflineItem>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        let row = try #require(try ModelContext(container).fetch(d).first)
        print("[offline-live] row status=\(row.status) error=\(row.errorCode ?? "nil") bytes=\(row.bytesWritten) localPath=\(row.localPath ?? "nil")")
        #expect(row.status == OfflineStatus.completed.rawValue)
        let file = OfflineStorage.fileURL(relativePath: try #require(row.localPath), base: base)
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.size] as? Int64) ?? 0
        #expect(size > 0)
        let asset = AVURLAsset(url: file)
        let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)
        print("[offline-live] file=\(file.lastPathComponent) size=\(size) isPlayable=\(isPlayable) duration=\(duration.seconds)s")
        #expect(isPlayable)
        #expect(duration.seconds > 0)
        let (video, audio) = (try await asset.loadTracks(withMediaType: .video), try await asset.loadTracks(withMediaType: .audio))
        print("[offline-live] tracks video=\(video.count) audio=\(audio.count)")
        #expect(video.count == 1 && audio.count == 1)
    }
}

/// A join that waits until released, counting how many began.
nonisolated private final class JoinHold: @unchecked Sendable {
    private let lock = NSLock()
    private var _held = true
    private var _entered = 0
    var held: Bool {
        get { lock.withLock { _held } }
        set { lock.withLock { _held = newValue } }
    }
    var entered: Int { lock.withLock { _entered } }

    func join(_ video: URL, _ audio: URL, _ output: URL) async throws {
        lock.withLock { _entered += 1 }
        await FakeOfflineEngine.hold(while: { self.held }, what: "the join")
        try await OfflineManager.combine(video: video, audio: audio, into: output)
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

nonisolated private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
