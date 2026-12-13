import Foundation
import InnerTubeKit
import Synchronization
import Testing
@testable import FitrahTube

/// Task 16: the glue between `AtomFeedFetcher` (Task 14), `WeekBucket`/`MeFeedRefreshGate`
/// (Task 15) and the Me screen.
///
/// Every case drives a **real** `AtomFeedFetcher` over `ScriptedTransport` + `MemoryKV`, never a
/// fetcher protocol: `AtomFeedFetcher` is a concrete `public actor` and scripting the transport
/// gives the same control for zero production surface. `now` and the `Calendar` are injected with
/// an explicit `TimeZone` and `firstWeekday` (the Task 12 lesson — `Calendar.current` on an
/// Arabic/Gulf device is the Islamic region calendar).
///
/// Concurrency note: the fan-out is concurrent, so one `ScriptedTransport` queue cannot be mapped
/// to particular channels. Every case that needs per-channel identity therefore refreshes ONE
/// channel at a time (which also exercises `.skipFresh` on the channels already fetched); the
/// multi-channel cases either assert over the whole set or use identical responses.
@Suite(.perTest)
@MainActor
struct MeFeedRepositoryTests {

    // MARK: - Fixture

    /// Friday 2027-01-15 08:00 UTC. Monday-first weeks: week 0 opens Mon 2027-01-11, week 1 opens
    /// Mon 2027-01-04, week 2 opens Mon 2026-12-28.
    private static let now = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }

    private static let week0 = "2027-01-14T10:00:00Z"
    private static let week0Older = "2027-01-12T10:00:00Z"
    private static let week1 = "2027-01-06T10:00:00Z"
    private static let week2 = "2026-12-30T10:00:00Z"

    private static let alpha = "UCchannelAlpha"
    private static let beta = "UCchannelBeta"

    /// One `<entry>`; `published == nil` omits the element entirely, which is what a feed with a
    /// malformed or missing `<published>` degrades to (`VideoItem.publishedAt == nil`).
    private func entry(_ id: String, _ published: String?) -> String {
        let publishedTag = published.map { "<published>\($0)</published>" } ?? ""
        return "<entry><yt:videoId>\(id)</yt:videoId><title>Video \(id)</title>\(publishedTag)"
            + "<media:thumbnail url=\"https://i.ytimg.com/vi/\(id)/hqdefault.jpg\"/></entry>"
    }

    private func feed(_ entries: String...) -> HTTPResponse {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<feed xmlns:yt=\"http://www.youtube.com/xml/schemas/2015\" xmlns=\"http://www.w3.org/2005/Atom\">"
            + entries.joined() + "</feed>"
        return HTTPResponse(status: 200, headers: [:], body: Data(xml.utf8))
    }

    /// `sleep` defaults to a NO-OP, not to the production clock: every case but the stagger one
    /// would otherwise really wait out `250 ms × k` per fan-out, and this gate has no wall-clock
    /// sleeps in it.
    private func makeRepo(_ transport: ScriptedTransport,
                          feedCache: MemoryKV = MemoryKV(),
                          refreshState: MemoryKV = MemoryKV(),
                          deadline: MeFeedRepository.Deadline? = nil,
                          sleep: @escaping MeFeedRepository.Sleep = { _ in }) -> MeFeedRepository {
        MeFeedRepository(atom: AtomFeedFetcher(transport: transport, keyValueStore: feedCache),
                         refreshState: refreshState, now: { Self.now }, calendar: Self.calendar,
                         deadline: deadline ?? MeFeedRepository.withDeadline, sleep: sleep)
    }

    private func allItems(_ repo: MeFeedRepository) -> [String] {
        repo.weeks.flatMap { $0.items.map(\.id) }
    }

    // MARK: - Cache-first

    @Test func aChannelInsideTheTTLIsServedFromTheCacheWithZeroSends() async {
        let transport = ScriptedTransport([feed(entry("vid-0", Self.week0))])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(transport.sent.count == 1)
        #expect(allItems(repo) == ["vid-0"])

        // Second refresh inside `MeFeedRefreshGate.ttl`: the gate says `.skipFresh`, so the feed is
        // rebuilt from `cached(_:)` and NOTHING reaches the transport. The queue is empty by now,
        // so a send would have thrown `exhausted` and shown up as a `.transport` outcome.
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(transport.sent.count == 1)
        #expect(allItems(repo) == ["vid-0"])
        #expect(repo.state(for: Self.alpha)?.consecutiveErrorCount == 0)
    }

    /// Owner 2026-12-13: each row knows its channel (the Shorts player's channel row and swipe), and a `/shorts/` entry
    /// is a Short.
    @Test func everyRowCarriesItsSubscriptionsChannelAndAShortsLinkMakesAShort() async {
        let short = "<entry><yt:videoId>short-0</yt:videoId><title>Short</title><published>\(Self.week0)</published>"
            + "<link rel=\"alternate\" href=\"https://www.youtube.com/shorts/short-0\"/></entry>"
        let repo = makeRepo(ScriptedTransport([feed(entry("vid-0", Self.week0), short)]))

        await repo.refresh(channelIds: [Self.alpha], force: false)

        let rows = repo.weeks.flatMap(\.items)
        #expect(Set(rows.map(\.id)) == ["vid-0", "short-0"])
        #expect(rows.allSatisfy { $0.channelId == Self.alpha })
        #expect(rows.filter(\.isShort).map(\.id) == ["short-0"])
    }

    @Test func forcingARefreshBypassesTheTTL() async {
        let transport = ScriptedTransport([
            feed(entry("vid-0", Self.week0)),
            feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older)),
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha], force: true)

        #expect(transport.sent.count == 2)
        #expect(allItems(repo) == ["vid-0", "vid-1"])
    }

    // MARK: - Exclusions (jar #15)

    @Test func aVideoExcludedFromItsChannelLeavesTheFeed() async {
        let transport = ScriptedTransport([feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older))])
        let alpha = Self.alpha
        let repo = MeFeedRepository(atom: AtomFeedFetcher(transport: transport, keyValueStore: MemoryKV()),
                                    refreshState: MemoryKV(), now: { Self.now }, calendar: Self.calendar,
                                    sleep: { _ in },
                                    exclusions: { id, _ in Exclusions(videoIds: id == alpha ? ["vid-1"] : []) })

        await repo.refresh(channelIds: [Self.alpha], force: false)

        #expect(allItems(repo) == ["vid-0"])
    }

    /// A pull to refresh (`force`) asks the exclusions fresh, so a new exclusion shows at once; the automatic
    /// refreshes reuse the gate's answer (up to `ExclusionMemo.maxAge`).
    @Test func onlyAPullToRefreshAsksTheExclusionsFresh() async {
        nonisolated final class Asked: @unchecked Sendable { let lock = NSLock(); var fresh: [Bool] = [] }
        let asked = Asked()
        let repo = MeFeedRepository(atom: AtomFeedFetcher(transport: ScriptedTransport([]), keyValueStore: MemoryKV()),
                                    refreshState: MemoryKV(), now: { Self.now }, calendar: Self.calendar,
                                    sleep: { _ in },
                                    exclusions: { _, fresh in asked.lock.withLock { asked.fresh.append(fresh) }; return Exclusions() })

        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha], force: true)

        #expect(asked.lock.withLock { asked.fresh } == [false, true])
    }

    /// The exclusions GETs go out at most `maxConcurrent` at a time, like the feeds.
    @Test func theExclusionsAreAskedAFewChannelsAtATime() async {
        nonisolated final class InFlight: @unchecked Sendable {
            let lock = NSLock(); var now = 0; var peak = 0
            func enter() { lock.withLock { now += 1; peak = max(peak, now) } }
            func leave() { lock.withLock { now -= 1 } }
        }
        let inFlight = InFlight()
        let channels = (0..<12).map { "UC\($0)" }
        let repo = MeFeedRepository(atom: AtomFeedFetcher(transport: ScriptedTransport([]), keyValueStore: MemoryKV()),
                                    refreshState: MemoryKV(), now: { Self.now }, calendar: Self.calendar,
                                    sleep: { _ in },
                                    exclusions: { _, _ in
                                        inFlight.enter()
                                        try? await Task.sleep(for: .milliseconds(20))
                                        inFlight.leave()
                                        return Exclusions() })

        await repo.refresh(channelIds: channels, force: false)

        #expect(inFlight.peak <= MeFeedRefreshGate.maxConcurrent)   // an upper bound: no reliance on timing
    }

    /// The exclusions are asked alongside the feeds, not after them: a refresh waits for the slower, not the sum.
    @Test func theExclusionsAreAskedWhileTheFeedsLoad() async {
        nonisolated final class Overlap: HTTPTransport, @unchecked Sendable {
            let lock = NSLock(); var asked = false; var sawAsked = false
            let response: HTTPResponse
            init(_ response: HTTPResponse) { self.response = response }
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                for _ in 0..<100 where !lock.withLock({ asked }) { try? await Task.sleep(for: .milliseconds(10)) }
                lock.withLock { sawAsked = asked }
                return response
            }
        }
        let overlap = Overlap(feed(entry("vid-0", Self.week0)))
        let repo = MeFeedRepository(atom: AtomFeedFetcher(transport: overlap, keyValueStore: MemoryKV()),
                                    refreshState: MemoryKV(), now: { Self.now }, calendar: Self.calendar,
                                    sleep: { _ in },
                                    exclusions: { _, _ in overlap.lock.withLock { overlap.asked = true }; return Exclusions() })

        await repo.refresh(channelIds: [Self.alpha], force: false)

        #expect(overlap.lock.withLock { overlap.sawAsked })
        #expect(allItems(repo) == ["vid-0"])
    }

    /// Each channel's answer as a test sets it (unset = nothing excluded); a `late` channel's answer waits on `gate`.
    nonisolated final class Answers: @unchecked Sendable {
        let lock = NSLock(); var lists: [String: Exclusions?] = [:]; var late: Set<String> = []
        let gate = Gate()
        func answer(_ id: String) async -> Exclusions? {
            let (now, isLate) = lock.withLock { (lists[id, default: Exclusions()], late.contains(id)) }
            if isLate { await gate.block() }
            return now
        }
        func set(_ id: String, _ new: Exclusions?, late: Bool = false) {
            lock.withLock { lists[id] = .some(new); if late { self.late.insert(id) } else { self.late.remove(id) } }
        }
    }

    private func exclusionsRepo(_ transport: ScriptedTransport, _ answers: Answers) -> MeFeedRepository {
        MeFeedRepository(atom: AtomFeedFetcher(transport: transport, keyValueStore: MemoryKV()),
                         refreshState: MemoryKV(), now: { Self.now }, calendar: Self.calendar, sleep: { _ in },
                         exclusions: { id, _ in await answers.answer(id) }, exclusionWait: .milliseconds(50))
    }

    /// Up to ~5 s for `condition`, polling: the late-answer cases wait on work the repository started itself.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// A slow backend no longer holds the feed: it renders after the bounded wait with the channels already answered,
    /// and a late channel's rows join when its answer does -- never before, so its excluded video never flashes.
    @Test func aLateChannelJoinsTheFeedWhenItsAnswerLands() async {
        let answers = Answers()
        let transport = ScriptedTransport([feed(entry("a-0", Self.week0)),
                                           feed(entry("b-0", Self.week0Older), entry("b-1", Self.week0))])
        let repo = exclusionsRepo(transport, answers)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        answers.set(Self.beta, Exclusions(videoIds: ["b-1"]), late: true)

        let refresh = Task { await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false) }
        await answers.gate.waitUntilBlocked()
        #expect(await eventually { !repo.isRefreshing }, "the feed waited for the answer")
        #expect(allItems(repo) == ["a-0"], "an unanswered channel's rows must not show")

        await answers.gate.release()
        await refresh.value
        #expect(await eventually { allItems(repo) == ["a-0", "b-0"] }, "the late answer must add its channel, filtered")
    }

    /// An empty feed waiting on answers is still loading, not "nothing here": the spinner stays until one lands.
    @Test func anEmptyFeedWaitingOnAnswersStillReadsAsLoading() async {
        let answers = Answers()
        answers.set(Self.alpha, Exclusions(), late: true)
        let repo = exclusionsRepo(ScriptedTransport([feed(entry("vid-0", Self.week0))]), answers)

        let refresh = Task { await repo.refresh(channelIds: [Self.alpha], force: false) }
        await answers.gate.waitUntilBlocked()
        try? await Task.sleep(for: .milliseconds(200))   // well past `exclusionWait`
        #expect(repo.weeks.isEmpty && repo.isRefreshing, "an unanswered feed must not read as empty")

        await answers.gate.release()
        await refresh.value
        #expect(await eventually { allItems(repo) == ["vid-0"] && !repo.isRefreshing })
    }

    /// No flash: a video hidden by an earlier answer stays hidden while the next round's answer is late.
    @Test func aVideoHiddenBeforeStaysHiddenWhileTheNextAnswerIsLate() async {
        let answers = Answers()
        answers.set(Self.alpha, Exclusions(videoIds: ["vid-1"]))
        let transport = ScriptedTransport([feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older)),
                                           feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older))])
        let repo = exclusionsRepo(transport, answers)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(allItems(repo) == ["vid-0"])

        answers.set(Self.alpha, Exclusions(videoIds: ["vid-1"]), late: true)
        let refresh = Task { await repo.refresh(channelIds: [Self.alpha], force: true) }
        await answers.gate.waitUntilBlocked()   // the second round has started and its answer is late
        #expect(await eventually { !repo.isRefreshing }, "the feed waited for the answer")
        #expect(allItems(repo) == ["vid-0"])

        await answers.gate.release()
        await refresh.value
    }

    /// An answer that lands while the feeds are still loading filters what is on screen at once.
    @Test func anAnswerDuringASlowFeedFiltersTheFeedAtOnce() async {
        let answers = Answers()
        let parked = Gate()
        let transport = ScriptedTransport([feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older)),
                                           feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older))],
                                          park: { if $0 == 2 { await parked.block() } })
        let repo = exclusionsRepo(transport, answers)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(allItems(repo) == ["vid-0", "vid-1"])

        answers.set(Self.alpha, Exclusions(videoIds: ["vid-1"]))
        let refresh = Task { await repo.refresh(channelIds: [Self.alpha], force: true) }
        await parked.waitUntilBlocked()
        #expect(await eventually { allItems(repo) == ["vid-0"] }, "the answer waited for the feeds")

        await parked.release()
        await refresh.value
        #expect(allItems(repo) == ["vid-0"])
    }

    /// Nor does an answer wait for the feeds when nothing is on screen yet (a launch over a saved feed, or a chip
    /// tapped during a slow refresh): the channel's saved rows show as soon as its answer lands.
    @Test func anAnswerShowsTheSavedFeedWithoutWaitingForTheFeeds() async {
        let saved = MemoryKV()
        let first = ScriptedTransport([feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older))])
        await MeFeedRepository(atom: AtomFeedFetcher(transport: first, keyValueStore: saved), refreshState: MemoryKV(),
                               now: { Self.now }, calendar: Self.calendar, sleep: { _ in })
            .refresh(channelIds: [Self.alpha], force: false)
        let answers = Answers()
        answers.set(Self.alpha, Exclusions(videoIds: ["vid-1"]))
        let parked = Gate()
        let slow = ScriptedTransport([feed(entry("vid-0", Self.week0), entry("vid-1", Self.week0Older))],
                                     park: { _ in await parked.block() })
        let repo = MeFeedRepository(atom: AtomFeedFetcher(transport: slow, keyValueStore: saved), refreshState: MemoryKV(),
                                    now: { Self.now }, calendar: Self.calendar, sleep: { _ in },
                                    exclusions: { id, _ in await answers.answer(id) }, exclusionWait: .milliseconds(50))

        let refresh = Task { await repo.refresh(channelIds: [Self.alpha], force: false) }
        await parked.waitUntilBlocked()
        #expect(await eventually { allItems(repo) == ["vid-0"] }, "the answer waited for the feeds")

        await parked.release()
        await refresh.value
    }

    /// A 410 channel (the catalog pulled it) leaves the feed, as it leaves the channel screen.
    @Test func a410ChannelLeavesTheFeed() async {
        let answers = Answers()
        answers.set(Self.alpha, nil)
        let repo = exclusionsRepo(ScriptedTransport([feed(entry("vid-0", Self.week0))]), answers)

        await repo.refresh(channelIds: [Self.alpha], force: false)

        #expect(allItems(repo).isEmpty)
    }

    /// Fail-open: a channel the gate knows nothing about (a failed ask, no answer before) still shows its rows.
    @Test func aChannelTheGateKnowsNothingAboutStillShows() async {
        let answers = Answers()
        answers.set(Self.alpha, Exclusions(registered: false))
        let repo = exclusionsRepo(ScriptedTransport([feed(entry("vid-0", Self.week0))]), answers)

        await repo.refresh(channelIds: [Self.alpha], force: false)

        #expect(allItems(repo) == ["vid-0"])
    }

    /// A failed ask after a 410 knows nothing new (the memo's `registered: false`), so the channel stays gone.
    @Test func aFailedAskAfterA410KeepsTheChannelGone() async {
        let answers = Answers()
        answers.set(Self.alpha, nil)
        let repo = exclusionsRepo(ScriptedTransport([feed(entry("vid-0", Self.week0)), feed(entry("vid-0", Self.week0))]),
                                  answers)
        await repo.refresh(channelIds: [Self.alpha], force: false)

        answers.set(Self.alpha, Exclusions(registered: false))
        await repo.refresh(channelIds: [Self.alpha], force: true)

        #expect(allItems(repo).isEmpty)
    }

    // MARK: - Bucketing

    @Test func anItemWithNoUploadInstantIsDroppedRatherThanBucketedIntoThisWeek() async {
        let transport = ScriptedTransport([feed(entry("vid-dated", Self.week0), entry("vid-undated", nil))])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)

        // The whole point: a nil `publishedAt` has no week, and week 0 is NOT the default.
        #expect(repo.weeks.count == 1)
        #expect(repo.weeks.first?.index == 0)
        #expect(allItems(repo) == ["vid-dated"])
    }

    @Test func weeksAscendAndItemsInsideAWeekAreNewestFirst() async {
        let transport = ScriptedTransport([
            feed(entry("vid-w0-older", Self.week0Older), entry("vid-w0", Self.week0),
                 entry("vid-w1", Self.week1), entry("vid-w2", Self.week2))
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        repo.loadMoreWeeks()
        repo.loadMoreWeeks()

        // Compared whole rather than per index: a subscript on an empty `weeks` traps, and a test
        // that crashes the process hides every other failure in the run.
        #expect(repo.weeks.map(\.index) == [0, 1, 2])
        #expect(repo.weeks.map { $0.items.map(\.id) }
                == [["vid-w0", "vid-w0-older"], ["vid-w1"], ["vid-w2"]])
    }

    // MARK: - F4: no deep paging

    @Test func reachedEndIsTrueOnceTheDeepestNonEmptyWeekHasBeenEmitted() async {
        let transport = ScriptedTransport([
            feed(entry("vid-w0", Self.week0), entry("vid-w1", Self.week1), entry("vid-w2", Self.week2))
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(repo.weeks.map(\.index) == [0])
        #expect(repo.reachedEnd == false)

        repo.loadMoreWeeks()
        #expect(repo.weeks.map(\.index) == [0, 1])
        #expect(repo.reachedEnd == false)

        repo.loadMoreWeeks()
        #expect(repo.weeks.map(\.index) == [0, 1, 2])
        // F4: the cache ran out, so there is nothing deeper to page to.
        #expect(repo.reachedEnd)

        repo.loadMoreWeeks()
        #expect(repo.weeks.map(\.index) == [0, 1, 2])
        #expect(transport.sent.count == 1)
    }

    // MARK: - The chip filter

    @Test func aChipFilterRebucketsWithoutRefetching() async {
        let transport = ScriptedTransport([
            feed(entry("alpha-w0", Self.week0)),
            feed(entry("beta-w0", Self.week0Older)),
        ])
        let repo = makeRepo(transport)

        // One channel at a time so each response lands on a known channel; the second call finds
        // alpha fresh and fetches beta alone.
        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        #expect(transport.sent.count == 2)
        #expect(allItems(repo).sorted() == ["alpha-w0", "beta-w0"])

        await repo.rebucket(filter: Self.alpha)
        #expect(allItems(repo) == ["alpha-w0"])
        #expect(transport.sent.count == 2)

        await repo.rebucket(filter: nil)
        #expect(allItems(repo).sorted() == ["alpha-w0", "beta-w0"])
        #expect(transport.sent.count == 2)
    }

    /// Fix round 1 / I1: `rebucket` accumulates rows across `await atom.cached(_:)` hops, so a chip
    /// tap landing inside that window used to be overwritten by the OLDER in-flight rebucket —
    /// the previous filter's rows republished under the new chip, which is the exact render
    /// `setFilter`'s synchronous clear exists to prevent.
    ///
    /// Deterministic without a clock: `Task {}` inherits this main actor and the main actor's job
    /// queue is FIFO, so the single `Task.yield()` below runs the late rebucket up to its first
    /// `await` and no further — the tap that follows is synchronous, and the rebucket's
    /// continuation can only be appended behind it.
    ///
    /// Stage 3 / M2a asked for the `Gate` rendezvous actor here instead of that assumption. It does
    /// not fit: the ordering being relied on is INSIDE `rebucket` (between its `setFilter(nil)` and
    /// its `atom.cached(_:)` hop) and `rebucket` exposes no suspension point a test can occupy —
    /// wrapping the call in a gate only moves the start LATER, which is the failing direction. Left
    /// as the documented assumption rather than given a production seam that exists only for a test.
    @Test func aLateRebucketNeverPublishesThePreviousFiltersRows() async {
        let transport = ScriptedTransport([
            feed(entry("alpha-w0", Self.week0)),
            feed(entry("beta-w0", Self.week0Older)),
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        #expect(allItems(repo).sorted() == ["alpha-w0", "beta-w0"])

        // An UNFILTERED rebucket, suspended inside its `cached(_:)` loop (its own `setFilter(nil)`
        // is a no-op — the filter is already nil — so nothing about the tap below is undone).
        let late = Task { await repo.rebucket(filter: nil) }
        await Task.yield()

        // ...and then the user taps a chip.
        repo.setFilter(Self.beta)
        await late.value

        #expect(repo.weeks.isEmpty,
                "a superseded rebucket must not republish the previous filter's rows")
    }

    @Test func setFilterClearsTheLoadedWeeksSynchronously() async {
        let transport = ScriptedTransport([
            feed(entry("vid-w0", Self.week0), entry("vid-w1", Self.week1))
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        repo.loadMoreWeeks()
        #expect(repo.weeks.count == 2)
        #expect(repo.reachedEnd)

        // No await: the clear happens before the filter is flipped, so the render between the tap
        // and the rebucket reads as loading rather than "no results" (`MeViewModel.kt:377-395`).
        repo.setFilter(Self.beta)
        #expect(repo.weeks.isEmpty)
        #expect(repo.reachedEnd == false)
    }

    // MARK: - Subscription changes

    @Test func aSubscriptionCountChangeResetsTheLoadedWeeks() async {
        let transport = ScriptedTransport([
            feed(entry("alpha-w0", Self.week0), entry("alpha-w1", Self.week1), entry("alpha-w2", Self.week2)),
            feed(entry("beta-w0", Self.week0Older)),
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        repo.loadMoreWeeks()
        repo.loadMoreWeeks()
        #expect(repo.weeks.count == 3)

        // A NEW subscription: the count moved, so the deep-loaded weeks reset to the first one.
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        #expect(repo.weeks.map(\.index) == [0])

        repo.loadMoreWeeks()
        repo.loadMoreWeeks()
        #expect(repo.weeks.count == 3)

        // Same count -> no reset. (Deliberately the UNFILTERED count: a filter is not a
        // subscription change and must not throw away the loaded weeks.)
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        #expect(repo.weeks.count == 3)
    }

    // MARK: - Fan-out

    @Test func atMostMaxConcurrentChannelsAreInFlight() async {
        let ids = (0..<8).map { "UCchannel\($0)" }
        let transport = ScriptedTransport(ids.map { _ in feed(entry("vid-0", Self.week0)) })
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: ids, force: false)

        #expect(transport.sent.count == 8)
        // Stage 3 / M3 asked for `== maxConcurrent`, and neither that nor any LOWER bound is
        // assertable here: `ScriptedTransport.send` overlaps callers through ONE `Task.yield()`, so
        // the measured peak on this host ranged 1–3 of 4 across runs depending on load, and 4 is
        // additionally unreachable because the opening burst is staggered by 250 ms per slot
        // (`MeFeedRepository.stagger`). R9-P3 #8: the `>= 1` companion this line used to carry was
        // true whenever ANY request was sent — vacuous, and its comment claimed a `> 1` the code
        // did not spell. What IS deterministic is the bound the cap actually provides (removing the
        // `limit` sends all 8 at once and fails here) plus the completeness of the round above.
        #expect(transport.peakConcurrency <= MeFeedRefreshGate.maxConcurrent, "the cap was removed")
    }

    // MARK: - Stage 3 / I2: the feed is user-scoped

    /// This repository is a container `lazy var` with process lifetime and nothing used to
    /// re-scope it, so account B rendered account A's videos on the first frame — the spinner does
    /// not cover it (`isRefreshing && weeks.isEmpty`, and `weeks` was not empty), and the same rows
    /// survived the ruling-C13 device wipe.
    @Test func aUidChangeClearsTheFeedBeforeAnythingIsFetched() async {
        let transport = ScriptedTransport([feed(entry("alpha-w0", Self.week0))])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(repo.weeks.isEmpty == false)

        repo.currentUserId = "account-b"

        #expect(repo.weeks.isEmpty, "account B rendered account A's feed")
        #expect(repo.lastError == nil)
        #expect(repo.reachedEnd == false)
    }

    /// It is on the ONE list `AccountSession.scope(to:)` and `LocalAccountWiper` walk.
    @Test func theFeedIsAUserScopedStore() {
        let transport = ScriptedTransport([])
        let repo: any UserScoped = makeRepo(transport)
        repo.currentUserId = "someone"
        #expect(repo.currentUserId == "someone")
    }

    // MARK: - Stage 3 / I3: the refresh coalescer

    /// `MeSignedInView` calls `refresh` from `.task`, from `.refreshable` and from the
    /// subscription-count `.onChange`, and only the last lived in a slot anything cancelled — so a
    /// pull-to-refresh during the opening burst fanned out over every channel a SECOND time.
    @Test func twoConcurrentUnforcedRefreshesProduceOneFanOut() async {
        let ids = (0..<4).map { "UCchannel\($0)" }
        let transport = ScriptedTransport(ids.map { _ in feed(entry("vid-0", Self.week0)) })
        let repo = makeRepo(transport)

        async let first: String? = repo.refresh(channelIds: ids, force: false)
        async let second: String? = repo.refresh(channelIds: ids, force: false)
        _ = await (first, second)

        #expect(transport.sent.count == 4, "the second caller started a second fan-out")
        #expect(repo.isRefreshing == false)
    }

    /// Stage 7 fix 2 / M9: a superseded round writes NOTHING. `performRefresh` stamped every
    /// channel's TTL/backoff state before it checked for cancellation, so a round that had already
    /// been cancelled and replaced still recorded its own `lastAttempt` (and, on a failure, its own
    /// backoff) over the state the replacing round owns.
    ///
    /// Cancelled through the re-scope path, which is the one that cancels synchronously and needs no
    /// second round to observe: the fan-out is held at its injected stagger, the uid changes (Stage 3
    /// / I2's `reset()`), and the round then resumes into a cancelled task.
    @Test func aCancelledRoundLeavesTheChannelsRefreshStateUntouched() async {
        let transport = ScriptedTransport([feed(entry("alpha-w0", Self.week0))])
        let gate = Gate()
        let repo = makeRepo(transport, sleep: { _ in await gate.block() })

        let running = Task { await repo.refresh(channelIds: [Self.alpha], force: false) }
        await gate.waitUntilBlocked()
        repo.currentUserId = "another-account"
        await gate.release()
        await running.value

        #expect(repo.state(for: Self.alpha) == nil,
                "a superseded round stamped the TTL/backoff state the round that replaced it owns")
    }

    // MARK: - Failure classification

    @Test func timeoutsCancellationsAndOfflineNeverEscalateButOtherTransportFailuresDo() async {
        let transport = ScriptedTransport([
            .failing(URLError(.timedOut)),
            .failing(URLError(.cancelled)),
            .failing(URLError(.notConnectedToInternet)),
            .failing(URLError(.badServerResponse)),
        ])
        let repo = makeRepo(transport)

        // One channel per refresh so each scripted failure lands on a known channel.
        for (index, code) in ["timedOut", "cancelled", "offline", "badServerResponse"].enumerated() {
            await repo.refresh(channelIds: ["UCfail\(index)-\(code)"], force: false)
        }

        // Task 15's `.transport` walks the 5xx ladder, so a mapping that called ambient network
        // jitter `.transport` would route around "a timeout never escalates".
        for index in 0..<3 {
            let state = repo.state(for: "UCfail\(index)-\(["timedOut", "cancelled", "offline"][index])")
            #expect(state?.consecutiveErrorCount == 0)
            #expect(state?.backoffUntil == nil)
            #expect(state?.lastAttemptAt == Self.now)
        }
        let transportFailure = repo.state(for: "UCfail3-badServerResponse")
        #expect(transportFailure?.consecutiveErrorCount == 1)
        #expect(transportFailure?.backoffUntil == Self.now + MeFeedRefreshGate.serverErrorBackoffs[0])
    }

    @Test func anHTTPErrorIsRecordedWithItsStatus() async {
        let transport = ScriptedTransport([HTTPResponse(status: 429, headers: [:], body: Data())])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)

        let state = repo.state(for: Self.alpha)
        #expect(state?.consecutiveErrorCount == 1)
        #expect(state?.backoffUntil == Self.now + MeFeedRefreshGate.rateLimitedBackoffs[0])
    }

    @Test func aChannelThatMissesThePerChannelDeadlineIsRecordedAsATimeout() async {
        let ids = [Self.alpha, Self.beta, "UCchannelGamma"]
        let transport = ScriptedTransport(ids.map { _ in feed(entry("vid-0", Self.week0)) })
        // Exactly ONE channel misses its deadline; the other two run to completion. Injected
        // rather than raced against a zero sleep: the outcome of a scheduler race is not something
        // a gate can depend on. WHICH channel loses is the scheduler's business — that a deadline
        // does not stop the fan-out (dispatcher addendum (f)) is not, and a seam that fails every
        // channel could never have shown it.
        let attempts = Mutex(0)
        let repo = makeRepo(transport, deadline: { work in
            let isFirst = attempts.withLock { (count: inout Int) -> Bool in
                count += 1
                return count == 1
            }
            if isFirst { return nil }
            return await work()
        })

        await repo.refresh(channelIds: ids, force: false)

        // The two that ran sent and rendered; the one that timed out escalated nothing.
        #expect(transport.sent.count == 2)
        let timedOut = ids.filter { repo.state(for: $0)?.lastSuccessfulFetchAt == nil }
        #expect(timedOut.count == 1)
        for id in ids {
            let state = repo.state(for: id)
            #expect(state?.lastAttemptAt == Self.now)
            #expect(state?.consecutiveErrorCount == 0)
            #expect(state?.backoffUntil == nil)
        }
        for id in timedOut {
            #expect(repo.state(for: id)?.lastErrorMessage
                    == "timeout after \(MeFeedRefreshGate.perChannelTimeout)")
        }
        #expect(repo.weeks.map(\.index) == [0])
        #expect(repo.lastError == nil, "a partial success is not a failed refresh")
    }

    /// Fix round 1 / M5: the 250 ms start stagger, through the same kind of injected seam the
    /// deadline uses. Four channels launch at 0 / 250 / 500 / 750 ms so YouTube sees a paced
    /// request stream instead of `maxConcurrent` simultaneous requests (`MeFeedRepository.kt:770`).
    @Test func theInitialBurstIsStaggeredByTwoHundredAndFiftyMilliseconds() async {
        let ids = (0..<4).map { "UCchannel\($0)" }
        let transport = ScriptedTransport(ids.map { _ in feed(entry("vid-0", Self.week0)) })
        let delays = Mutex<[Duration]>([])
        let repo = makeRepo(transport, sleep: { duration in delays.withLock { $0.append(duration) } })

        await repo.refresh(channelIds: ids, force: false)

        // Sorted: four concurrent children record these, so the ORDER they land in is the
        // scheduler's business — the spacing is what is being pinned.
        #expect(delays.withLock { $0.sorted() }
                == [.zero, .milliseconds(250), .milliseconds(500), .milliseconds(750)])
        #expect(transport.sent.count == 4)
    }

    // MARK: - Persistence

    @Test func anUndecodableRefreshStateBlobReadsAsNoStateAndTheChannelIsFetched() async {
        let refreshState = MemoryKV()
        refreshState.set(MeFeedRepository.stateKey(Self.alpha), Data("{not a state}".utf8))
        let transport = ScriptedTransport([feed(entry("vid-0", Self.week0))])
        let repo = makeRepo(transport, refreshState: refreshState)

        #expect(repo.state(for: Self.alpha) == nil)

        // A blob that cannot be decoded must not freeze the channel: it reads as "never fetched".
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(transport.sent.count == 1)
        #expect(repo.state(for: Self.alpha)?.lastSuccessfulFetchAt == Self.now)
    }

    // MARK: - The user-visible error

    @Test func aRefreshWhereNothingSucceededShowsTheRefreshErrorAndASuccessClearsIt() async {
        let transport = ScriptedTransport([
            HTTPResponse(status: 500, headers: [:], body: Data()),
            feed(entry("vid-0", Self.week0)),
        ])
        let repo = makeRepo(transport)

        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(repo.lastError == String(localized: "me_refresh_error"))

        await repo.refresh(channelIds: [Self.alpha], force: true)
        #expect(repo.lastError == nil)
        #expect(allItems(repo) == ["vid-0"])
    }

    // MARK: - R7-P1 #2: a phone feed that fits the screen still pages

    /// `MeSignedInView.triggerFeedAutoFill()`'s loop, minus SwiftUI: the geometry says the loaded
    /// weeks fit, so the guard is asked again after every completed load. On a phone that used to
    /// stop at guard 1 — the sentinel had already fired its one `onAppear`, nothing scrolled out,
    /// and weeks 1 and 2 sat in `allWeeks` unreachable for the rest of the session.
    ///
    /// Repository-level on purpose: the weeks are ALREADY IN MEMORY (ruling F4), so what has to be
    /// pinned is that two consecutive rounds each buy one, not that a view fires an event.
    @Test func aPhoneFeedWhoseWeeksFitTheScreenKeepsPagingUntilItReachesTheEnd() async {
        let transport = ScriptedTransport([
            feed(entry("vid-w0", Self.week0), entry("vid-w1", Self.week1), entry("vid-w2", Self.week2))
        ])
        let repo = makeRepo(transport)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(repo.weeks.map(\.index) == [0], "one week loaded, two more in memory")

        var paginationGuard = PaginationGuard()
        var rounds = 0
        while !repo.reachedEnd, rounds < 10 {
            rounds += 1
            var attempt = paginationGuard
            guard attempt.shouldAutoLoad(widthClass: .compact, hasMore: !repo.reachedEnd,
                                         paginationError: false, contentFits: true,
                                         itemCount: repo.weeks.reduce(0) { $0 + $1.items.count },
                                         compactAutoFills: true) else {
                paginationGuard = attempt
                break
            }
            repo.loadMoreWeeks()
            paginationGuard = attempt
        }

        #expect(repo.weeks.map(\.index) == [0, 1, 2],
                "the phone feed stalled with its remaining weeks already in memory")
        #expect(repo.reachedEnd)
        #expect(transport.sent.count == 1, "paging deeper is never another request")
    }

    // MARK: - R7-P2: a chip whose channel is gone is no filter

    /// `refresh()` ends with `await rebucket(filter: filter)` using the STORED filter, and the
    /// subscription-count change is precisely what re-drives the refresh
    /// (`MeSignedInView.swift:122-125`). So unsubscribing the filtered channel anywhere else in the
    /// app left a filter naming a channel that is no longer in `channelIds`, `rebucket` resolved it
    /// to `ids = []`, and the feed painted BLANK — with no chip highlighted (its chip is gone with
    /// the subscription) and no message. Only a CHANNEL chip is ever a non-nil filter
    /// (`MeViewModel.feedFilter`), so "not in the subscription set" means "gone".
    @Test func aFilterWhoseChannelWasUnsubscribedElsewhereFallsBackToTheWholeFeed() async {
        let transport = ScriptedTransport([
            feed(entry("alpha-w0", Self.week0)),
            feed(entry("beta-w0", Self.week0Older)),
        ])
        let repo = makeRepo(transport)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        await repo.rebucket(filter: Self.beta)
        #expect(allItems(repo) == ["beta-w0"], "the chip filters to its own channel while it exists")

        // Beta is unsubscribed on another screen; the count change re-drives the refresh.
        await repo.refresh(channelIds: [Self.alpha], force: false)

        #expect(allItems(repo) == ["alpha-w0"],
                "a stale chip filter blanked the feed after an unsubscribe")
    }

    /// R9-P2 (Cubic probe): the fallback above must RESOLVE the filter, never FORGET it.
    ///
    /// `rebucket` used to write its resolution back through `setFilter(live)`, which made this
    /// repository a SECOND owner of "which chip is selected". `MeViewModel` is the first: it keeps
    /// the raw id and merely MASKS it while the chip is missing (`selection(_:in:)`), so a
    /// re-subscribe brought the chip back highlighted — over a feed whose filter the unsubscribe
    /// round had already destroyed. A selected chip above an unfiltered feed, and nothing to
    /// un-stick it but tapping the chip twice. One owner now: both sides mask, neither forgets.
    @Test func aRefilteredChannelIsStillFilteredWhenItIsResubscribed() async {
        let transport = ScriptedTransport([
            feed(entry("alpha-w0", Self.week0)),
            feed(entry("beta-w0", Self.week0Older)),
        ])
        let repo = makeRepo(transport)
        await repo.refresh(channelIds: [Self.alpha], force: false)
        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)

        // The user taps beta's chip: the view sets the filter, then re-buckets (`MeSignedInView`).
        repo.setFilter(Self.beta)
        await repo.rebucket(filter: Self.beta)
        #expect(allItems(repo) == ["beta-w0"])

        // Beta is unsubscribed on the channel screen, then subscribed again. Both count changes
        // re-drive the refresh, which re-buckets with the STORED filter each time.
        await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(allItems(repo) == ["alpha-w0"], "a chip that is gone is no filter")

        await repo.refresh(channelIds: [Self.alpha, Self.beta], force: false)
        #expect(allItems(repo) == ["beta-w0"],
                "the chip came back highlighted over a feed that was no longer filtered")
        #expect(transport.sent.count == 2, "nothing was re-fetched: beta is still inside the TTL")
    }

    // MARK: - R7-P2: only this call's own outcome may banner

    /// `MeSignedInView.refreshFeed` awaited `refresh(...)` and then read `feed.lastError`
    /// unconditionally. A FOLLOWER returns at `await running.value` and a SUPERSEDED leader at the
    /// `guard inFlight == task`, and NEITHER writes `lastError` — the box is only ever touched by a
    /// round that ran to completion. So a `.task` or a pull-to-refresh that coalesced onto (or was
    /// replaced by) a healthy round still banner'd "couldn't refresh your feed" left over from an
    /// earlier failure. The return value is the generation guard: nil means "this call produced no
    /// outcome of its own".
    ///
    /// Driven on the superseded-leader half, which is the discriminating one — the box provably
    /// still holds the FIRST round's failure at the moment the superseded call returns, because the
    /// round that replaced it is parked inside the transport and has written nothing yet.
    @Test func aSupersededRoundReportsNothingWhileTheBoxStillHoldsAnOlderFailure() async {
        let releaseA = Gate(), releaseB = Gate()
        // #1 is alpha's failure (which sets the box), #2 is beta under the round that gets
        // superseded, #3 is beta under the round that replaces it. Beta rather than alpha for the
        // last two because alpha is in the 5xx backoff by then and an unforced round would fetch
        // nothing at all.
        let transport = ScriptedTransport(
            [.json(500, ""), .json(500, ""), feed(entry("beta-w0", Self.week0))],
            park: { index in
                switch index {
                case 2: await releaseA.block()
                case 3: await releaseB.block()
                default: break
                }
            })
        let repo = makeRepo(transport)

        let failed = await repo.refresh(channelIds: [Self.alpha], force: false)
        #expect(failed != nil, "the round that actually failed is the one that reports it")

        let superseded = Task { await repo.refresh(channelIds: [Self.beta], force: false) }
        await releaseA.waitUntilBlocked()
        let forced = Task { await repo.refresh(channelIds: [Self.beta], force: true) }
        await releaseB.waitUntilBlocked()   // the replacing round is in flight and has written nothing
        await releaseA.release()

        let supersededResult = await superseded.value
        #expect(repo.lastError != nil, "the box still holds the first round's failure at this point")
        #expect(supersededResult == nil,
                "a superseded round banner'd a failure some other round had recorded")

        await releaseB.release()
        let forcedResult = await forced.value
        #expect(forcedResult == nil)
        #expect(repo.lastError == nil, "the round that replaced it succeeded")
    }

    /// Owner 2026-12-13: a Me Short opens the Shorts player with the Me feed's Shorts after it, across weeks and
    /// channels, videos left out; a channel is named only while it is a subscription.
    @MainActor @Test func aMeShortOpensWithTheShortsAfterItEachNamedOnlyByItsSubscription() {
        func short(_ id: String, _ channel: String) -> VideoItem {
            var item = VideoItem(id: id, title: id, isShort: true)
            item.channelId = channel
            return item
        }
        var video = VideoItem(id: "v", title: "v")
        video.channelId = "UCa"
        let weeks = [WeekSection(index: 0, items: [short("s0", "UCa"), short("s1", "UCa"), video]),
                     WeekSection(index: 1, items: [short("s2", "UCgone")])]
        let chips = [MeChipItem(id: "UCa", title: "Alpha", avatarURL: URL(string: "https://a/x.jpg"), addedAt: .now,
                                kind: .channel)]

        let args = MeSignedInView.shortsArgs(short("s1", "UCa"), weeks: weeks, chips: chips)

        #expect(args.queueItems?.map(\.id) == ["s1", "s2"])
        #expect(args.targetVideoId == "s1")
        #expect(args.channelId == "UCa")
        #expect(args.channelName == "Alpha")
        #expect(args.channelAvatarURL == URL(string: "https://a/x.jpg"))
        let gone = args.queueItems?.last
        #expect(gone?.channelId == nil && gone?.channelTitle == nil && gone?.channelAvatarURL == nil)
    }
}
