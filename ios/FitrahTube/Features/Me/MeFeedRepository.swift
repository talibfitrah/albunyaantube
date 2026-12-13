import Foundation
import InnerTubeKit
import Observation

/// One week's worth of the Me feed, already bucketed. Only NON-EMPTY weeks are ever built, so a
/// header never renders over nothing (`WeekBucket`'s "week 0 can be one day long" note).
nonisolated struct WeekSection: Sendable, Equatable, Identifiable {
    var index: Int
    var items: [VideoItem]

    var id: Int { index }
}

/// The Me tab's subscribed-channel feed: fan out over the subscribed channels under
/// `MeFeedRefreshGate`, let `AtomFeedFetcher` persist what came back, then bucket its CACHE by week.
///
/// Two properties decide the whole shape:
///  - the fetcher owns the rows. `latest(_:)` writes the per-channel cache and this type never
///    keeps a second copy of it, so a refresh that half-fails still renders every channel that
///    ever succeeded — `rebucket` reads `cached(_:)`, which needs no network at all.
///  - ruling F4: there is no deep paging. `loadMoreWeeks()` walks further down the SAME bucketed
///    list; when the deepest non-empty week has been emitted the feed has `reachedEnd`, because
///    the 15-entry Atom window is all the data that exists.
///
/// Foreground only (ruling F6): the Me tab's `.task` bursts if stale and pull-to-refresh forces.
/// No `BGAppRefreshTask`, no `UIBackgroundModes`.
@MainActor @Observable final class MeFeedRepository: UserScoped {
    /// `UserScoped.reload()`: nothing to re-read — the sync manager never writes feed rows.
    func reload() {}

    /// Runs one channel's attempt under `MeFeedRefreshGate.perChannelTimeout`; `nil` means the
    /// deadline won. Injected rather than raced against a fake sleep on purpose: a race decided by
    /// the scheduler is a flaky test on a host running at load average 200+, and what is worth
    /// pinning is that a deadline is recorded as `.timeout` and never escalates, not that
    /// `Task.sleep` can lose a race.
    typealias Deadline = @Sendable (
        @escaping @Sendable () async -> MeFeedRefreshGate.Outcome
    ) async -> MeFeedRefreshGate.Outcome?

    /// Sleeps. The 250 ms start stagger's clock, injected for the same reason the deadline above
    /// is: a test asserts the SPACING between two launches and never waits for it.
    typealias Sleep = @Sendable (Duration) async -> Void

    private let atom: AtomFeedFetcher
    private let states: any KeyValueStore
    private let now: () -> Date
    private let calendar: Calendar
    private let deadline: Deadline
    private let sleep: Sleep
    /// A channel's admin exclusions (jar #15), as `BackendAvailabilityGate.exclusions(channelId:fresh:)` answers them; its
    /// cached rows are filtered by them at bucketing (`landed`).
    private let exclusions: @Sendable (_ channelId: String, _ fresh: Bool) async -> Exclusions?
    private let exclusionWait: Duration

    /// The loaded prefix of `allWeeks`, newest week first.
    private(set) var weeks: [WeekSection] = []
    /// True once the deepest non-empty week has been emitted — F4's stop signal.
    private(set) var reachedEnd = false
    /// `me_refresh_error`, or nil. Never a raw error description: `ChannelRefreshState`'s
    /// `lastErrorMessage` is the diagnostic field and is not user-visible (Task 15, deviation 4).
    private(set) var lastError: String?
    /// True while `refresh` is in flight, or while an empty feed waits on exclusions answers (its channels are held
    /// back). An empty feed under this is LOADING; an empty feed without it is a feed with nothing in it, and the two
    /// must not render the same blank gap.
    var isRefreshing: Bool { refreshing || (weeks.isEmpty && !exclusionsPending.isEmpty) }
    private var refreshing = false

    /// Every non-empty week from the last bucketing; `weeks` is its loaded prefix.
    private var allWeeks: [WeekSection] = []
    private var loadedWeekCount = 1
    private var channelIds: [String] = []
    /// Each channel's exclusions as last answered, which `rebucket` reads without a fetch. Kept across rounds, so a
    /// video hidden once stays hidden while the next answer is on its way. `goneChannelIds` answered 410.
    private var hiddenByChannel: [String: Set<String>] = [:]
    private var goneChannelIds: Set<String> = []
    /// The running round's exclusion asks (`askExclusions`). Each answer filters the feed as it lands (`landed`), and
    /// a channel not answered yet stays held back however long that takes: the rows never wait on `exclusionWait`.
    /// It bounds only the round's end (the spinner, the final rebucket): feeds in, and every answer or
    /// `exclusionWait` since the asks went out, whichever is first.
    private var exclusionsRound = 0
    private var exclusionsPending: Set<String> = []
    private var exclusionsWaiting: Task<Void, Never>?
    private var exclusionsTask: Task<Void, Never>?
    private var filter: String?
    /// The UNFILTERED channel count at the last refresh (`MeViewModel.kt:181-195`).
    private var lastChannelCount: Int?
    /// Bumped by `setFilter` and by every `rebucket`; a `rebucket` that started under an older one is refused at publish
    /// time. The `PaginationGuard.generation` pattern (`PaginationGuard.swift:14-24`), for the same
    /// reason: the work spans awaits, and the newest decision has to win.
    private var generation = 0

    /// Stage 3 / I2: this repository is a container `lazy var` with process lifetime, and nothing
    /// used to re-scope it — not `AccountSession.scope(to:)`, not `signOut()`, not
    /// `LocalAccountWiper.wipe()` (which sweeps the per-channel UserDefaults keys and stops there).
    /// So account A signed out, account B signed in, and `MeSignedInView.feedSection` rendered A's
    /// videos under B's account on the first frame — the spinner does not cover it, because its
    /// guard is `isRefreshing && weeks.isEmpty` and `weeks` was not empty. The same survival
    /// applied after the ruling-C13 device wipe, which is the ruling that says nothing of a deleted
    /// account may remain renderable. Conforming to `UserScoped` and joining
    /// `AppContainer.userScopedStores` is what puts it on the ONE list that gets re-scoped.
    var currentUserId: String = "" {
        didSet {
            guard oldValue != currentUserId else { return }
            reset()
        }
    }

    /// Everything this repository holds for the account that just left. `generation` moves so a
    /// `rebucket` already in flight cannot publish the old account's rows behind it, and the
    /// in-flight refresh is cancelled for the same reason.
    private func reset() {
        inFlight?.cancel()
        inFlight = nil
        refreshing = false
        weeks = []
        allWeeks = []
        channelIds = []
        hiddenByChannel = [:]
        goneChannelIds = []
        exclusionsTask?.cancel()
        exclusionsWaiting?.cancel()
        exclusionsTask = nil
        exclusionsWaiting = nil
        exclusionsPending = []
        exclusionsRound += 1
        filter = nil
        lastChannelCount = nil
        loadedWeekCount = 1
        reachedEnd = false
        lastError = nil
        generation += 1
    }

    /// Stage 3 / I3: the refresh currently running. `MeSignedInView` calls `refresh` from `.task`
    /// (`force: false`), from `.refreshable` (`force: true`) and from the subscription-count
    /// `.onChange`, and only the last lived in a slot anything cancelled — so a pull-to-refresh
    /// during the opening burst fanned out over every channel a SECOND time (duplicate youtube.com
    /// requests, which is what `MeFeedRefreshGate`'s TTL, backoff ladder and 250 ms stagger exist to
    /// avoid), let the first finisher clear `isRefreshing` while the second was still running, and
    /// raced `lastError` between rounds. Same coalescer `AccountSession.refresh` already uses.
    private var inFlight: Task<Void, Never>?
    /// Whether the running refresh is a forced one, so a `force: true` can supersede a `force: false`
    /// but never the other way round.
    private var inFlightForced = false

    init(atom: AtomFeedFetcher, refreshState: any KeyValueStore,
         now: @escaping () -> Date, calendar: Calendar,
         deadline: @escaping Deadline = MeFeedRepository.withDeadline,
         sleep: @escaping Sleep = MeFeedRepository.wallClockSleep,
         exclusions: @escaping @Sendable (String, Bool) async -> Exclusions? = { _, _ in Exclusions() },
         exclusionWait: Duration = .seconds(2)) {
        self.atom = atom
        self.states = refreshState
        self.now = now
        self.calendar = calendar
        self.deadline = deadline
        self.sleep = sleep
        self.exclusions = exclusions
        self.exclusionWait = exclusionWait
    }

    // MARK: - Refresh

    /// `force` bypasses TTL and backoff (pull-to-refresh); otherwise `MeFeedRefreshGate.decide` rules.
    ///
    /// `channelIds` is always the UNFILTERED subscription list — the chip filter is a rendering
    /// concern (`rebucket`), never a fetching one, and the loaded-week reset below keys off this
    /// list's size for exactly that reason (`MeViewModel.kt:181-195`: an AWAITING import that later
    /// graduates should also be able to reset the feed).
    ///
    /// COALESCED (Stage 3 / I3): a second `force: false` joins the running round rather than
    /// starting a second fan-out, and a `force: true` supersedes a running `force: false` — pull to
    /// refresh means "now", so it cancels and replaces rather than queueing behind a TTL-respecting
    /// burst. The leader's arguments are the ones that run, as in `AccountSession.refresh`.
    /// R7-P2: RETURNS this call's own outcome — the banner copy, or nil. `MeSignedInView` used to
    /// await this and then read `lastError` unconditionally, but a FOLLOWER (returning at `await
    /// running.value`) and a SUPERSEDED leader (at the `guard inFlight == task`) both write nothing
    /// to that box, so either could banner "couldn't refresh your feed" for a round some earlier
    /// failure had recorded and a healthy round was about to clear. nil means "this call produced
    /// no outcome of its own"; the box itself is left exactly as the last COMPLETED round wrote it,
    /// and nothing renders from it — `MeSignedInView` banners this return value and `lastError` is
    /// the round's own bookkeeping.
    @discardableResult
    func refresh(channelIds: [String], force: Bool) async -> String? {
        if let running = inFlight {
            guard force, !inFlightForced else {
                await running.value
                return nil
            }
            running.cancel()
        }
        inFlightForced = force
        refreshing = true
        let task = Task { await self.performRefresh(channelIds: channelIds, force: force) }
        inFlight = task
        await task.value
        // A superseded leader must NOT clear the flag the round that replaced it is still using.
        guard inFlight == task else { return nil }
        inFlight = nil
        refreshing = false
        return lastError
    }

    private func performRefresh(channelIds: [String], force: Bool) async {
        // Stage 7 re-review 2 / m3: the three assignments below are writes too, and they sat above
        // every cancellation check — so "a superseded round writes NOTHING" was false of them. A
        // `Task {}` body starts asynchronously, so a `force: true` that cancelled this round before
        // it ran still reached them and stamped the superseded round's channel list over the
        // replacing round's. This is the only window: nothing suspends between here and the fetch.
        guard !Task.isCancelled else { return }
        if lastChannelCount != channelIds.count { loadedWeekCount = 1 }
        lastChannelCount = channelIds.count
        self.channelIds = channelIds

        // Jar #15: every subscribed channel's exclusions, here and never in `rebucket` -- a chip tap clears the feed
        // first and must not wait on the network to refill it. Asked alongside the feeds.
        let answered = askExclusions(channelIds, fresh: force)
        let at = now()
        let due = channelIds.filter { MeFeedRefreshGate.decide(state(for: $0), now: at, force: force) == .fetch }
        if due.isEmpty {
            lastError = nil
        } else {
            let atom = atom
            let deadline = deadline
            let outcomes = await Self.fanOut(due, limit: MeFeedRefreshGate.maxConcurrent,
                                             sleep: sleep) { id in
                await deadline { await Self.fetch(id, atom: atom) } ?? .timeout
            }
            let after = now()
            // A superseded round must write NOTHING — not the banner, not the bucketed rows, and
            // (Stage 7 fix 2 / M9) not the per-channel gate state either. This guard used to sit
            // below the loop, so a `force: false` round that pull-to-refresh had already cancelled
            // and replaced still stamped every channel's `lastAttempt` (and, on a failure, its
            // backoff) underneath the round that replaced it.
            guard !Task.isCancelled else { return }
            for (id, outcome) in outcomes {
                write(MeFeedRefreshGate.apply(outcome, to: state(for: id), now: after), for: id)
            }
            // One rule, deliberately coarse: the banner says "couldn't refresh your feed", which is
            // true exactly when nothing this round did. A partial success renders its rows and says
            // nothing — an error over a feed that just grew would be noise.
            lastError = outcomes.values.contains(.success) ? nil : String(localized: "me_refresh_error")
        }
        await answered.value
        guard !Task.isCancelled else { return }
        await rebucket(filter: filter)
    }

    /// Asks every channel's exclusions, bounded like the feeds; no stagger, as the memo answers most of these without
    /// a request. `fresh` (a pull to refresh) skips the memo, so a new exclusion shows at once; the automatic refreshes
    /// reuse an answer up to `ExclusionMemo.maxAge` old. Returns the round's wait: every answer in, or `exclusionWait`,
    /// whichever is first. A slow backend (30 channels could take 24 s) holds the round's end no longer than that;
    /// its late answers still filter in place, and their channels stay hidden until they do.
    private func askExclusions(_ ids: [String], fresh: Bool) -> Task<Void, Never> {
        exclusionsTask?.cancel()
        exclusionsWaiting?.cancel()   // a superseded round stops waiting and sees its cancellation
        exclusionsRound += 1
        let round = exclusionsRound
        exclusionsPending = Set(ids)
        let wait = Task { [exclusionWait] in _ = try? await Task.sleep(for: exclusionWait) }
        if ids.isEmpty { wait.cancel() }
        exclusionsWaiting = wait
        let ask = exclusions
        exclusionsTask = Task {
            _ = await Self.fanOut(ids, limit: MeFeedRefreshGate.maxConcurrent, sleep: { _ in }) { id in
                await self.landed(id, await ask(id, fresh), round: round)
            }
        }
        return wait
    }

    /// One channel's answer, kept as it lands; one that changes what the feed shows rebuckets it at once (rows of a
    /// channel not answered yet never show). nil = 410, the catalog pulled the channel. `registered == false` is
    /// the gate knowing nothing (a failed fetch, or a channel it does not list): the last answer stands, else none.
    private func landed(_ id: String, _ answer: Exclusions?, round: Int) async {
        guard round == exclusionsRound else { return }
        let before = (hiddenByChannel[id], goneChannelIds.contains(id))
        switch answer {
        case nil: goneChannelIds.insert(id)
        case let lists? where lists.registered:
            hiddenByChannel[id] = lists.videoIds
            goneChannelIds.remove(id)
        case _?: hiddenByChannel[id] = hiddenByChannel[id] ?? []
        }
        exclusionsPending.remove(id)
        if exclusionsPending.isEmpty { exclusionsWaiting?.cancel() }
        if before != (hiddenByChannel[id], goneChannelIds.contains(id)) {
            await rebucket(filter: filter)
        }
    }

    /// `STAGGER_MS` (`MeFeedRepository.kt:146`): the k-th channel of the opening burst waits
    /// `k × 250 ms` before its first request.
    static let stagger: Duration = .milliseconds(250)

    /// Bounded fan-out: `limit` channels in flight, the next started as each finishes. `nonisolated`
    /// so the children run off the main actor — the only main-actor work is the bookkeeping above.
    private nonisolated static func fanOut<Result: Sendable>(
        _ ids: [String], limit: Int, sleep: @escaping Sleep,
        run: @escaping @Sendable (String) async -> Result
    ) async -> [String: Result] {
        await withTaskGroup(of: (String, Result).self) { group in
            var results: [String: Result] = [:]
            var next = 0
            while next < min(max(limit, 1), ids.count) {
                let id = ids[next]
                // The OPENING burst only, unlike Android's `mapIndexed` (`:770`), which launches
                // every channel at once and therefore has to scale the delay over the whole list.
                // Here the group starts `limit` and then starts one per completion, so everything
                // after the burst is already paced by the fetch it is replacing — scaling those
                // too would just add 7.5 s to a 30-channel refresh.
                let slot = next
                next += 1
                group.addTask {
                    await sleep(stagger * slot)
                    return (id, await run(id))
                }
            }
            while let (id, outcome) = await group.next() {
                results[id] = outcome
                if next < ids.count {
                    let id = ids[next]
                    next += 1
                    // R7-P3: `addTaskUnlessCancelled`, so a superseded 30-channel round stops
                    // creating children instead of creating the remaining ones only to cancel them
                    // at birth. Efficiency only — a cancelled child answers `.timeout`, which
                    // records the attempt and escalates nothing either way.
                    _ = group.addTaskUnlessCancelled { (id, await run(id)) }
                }
            }
            return results
        }
    }

    /// One channel's fetch, with every failure mapped onto a `MeFeedRefreshGate.Outcome`.
    ///
    /// The mapping is load-bearing, not cosmetic: `.transport` walks the 5xx backoff ladder
    /// (Task 15), so classifying ambient network jitter as `.transport` would route around the
    /// "a timeout never escalates" guarantee. A timed-out, cancelled or offline request is
    /// `.timeout` — it records the attempt and leaves the counter and the cooldown alone.
    ///
    /// The items are discarded: `latest(_:)` has already written them to the per-channel cache,
    /// and `rebucket` reads that cache. Keeping a second copy here is what would let the two
    /// disagree.
    private nonisolated static func fetch(_ id: String, atom: AtomFeedFetcher) async -> MeFeedRefreshGate.Outcome {
        do {
            _ = try await atom.latest(id)
            return .success
        } catch AtomFeedError.httpError(let status) {
            return .httpError(status)
        } catch is CancellationError {
            return .timeout
        } catch let error as URLError {
            switch error.code {
            case .timedOut, .cancelled, .notConnectedToInternet: return .timeout
            default: return .transport
            }
        } catch {
            return .transport
        }
    }

    // MARK: - Bucketing

    /// Re-buckets from `cached(_:)` with NO fetch — the chip filter and the `loadMoreWeeks` path.
    ///
    /// A filter naming a channel that is not (or no longer) subscribed buckets the WHOLE feed
    /// rather than nothing: see `live` below. A saved-playlist chip — the Me rail merges both kinds
    /// — never arrives here as an id at all; `MeViewModel.feedFilter` resolves it to nil, because
    /// the Atom feed is per channel and a playlist's videos were never fetched.
    func rebucket(filter channelId: String?) async {
        // R7-P2: resolved against the CURRENT subscription set, every time. `refresh()` re-drives
        // this with the STORED filter, and a subscription-count change is exactly what re-drives
        // the refresh (`MeSignedInView.swift:129-132`) — so unsubscribing the filtered channel
        // anywhere else in the app left a filter naming a channel that is no longer in
        // `channelIds`, and the old expression resolved it to `[]`: a blank feed, with no chip
        // highlighted (its chip went with the subscription) and no message. Only a CHANNEL chip is
        // ever a non-nil filter (`MeViewModel.feedFilter`), so "not in the set" means "gone", and a
        // filter that is gone is no filter.
        //
        // R9-P2 (Cubic probe): the resolution is used and NOT written back. `setFilter(live)` used
        // to persist it, which made this a SECOND owner of "which chip is selected": the view
        // model's `rawSelection` keeps the id and masks it while the chip is missing
        // (`MeViewModel.selection(_:in:)`), so an unsubscribe followed by a re-subscribe brought
        // the highlight back over a feed whose filter this method had already destroyed. One owner
        // now — the view model's raw selection — and both sides MASK the same way instead of one
        // of them forgetting.
        let live = channelId.flatMap { channelIds.contains($0) ? $0 : nil }
        // Every rebucket moves the generation, so the newest owns the publish: a late exclusions answer's rebucket
        // (`landed`) must not be overtaken by an older one that read the lists before it.
        generation += 1
        let started = generation
        let ids = live.map { [$0] } ?? channelIds

        var items: [VideoItem] = []
        // A channel not answered yet is held back: its rows could include a video it excludes.
        for id in ids where !goneChannelIds.contains(id) {
            guard let hidden = hiddenByChannel[id] else { continue }
            // The Atom rows name no channel: each takes its subscription's id, which the Shorts row hands the Shorts player.
            items += await atom.cached(id).filter { !hidden.contains($0.id) }.map { var item = $0; item.channelId = id; return item }
            guard generation == started else { return }   // a newer rebucket owns it: read no more caches
        }
        // A chip tapped during those hops has already cleared the feed and moved the generation
        // on; publishing here would put the PREVIOUS filter's rows under the new chip, which is
        // exactly the render `setFilter`'s synchronous clear exists to prevent. The newer
        // rebucket owns the publish.
        guard generation == started else { return }

        let at = now()
        var buckets: [Int: [VideoItem]] = [:]
        for item in items {
            // A nil upload instant is DROPPED, never defaulted into week 0: the browse path leaves
            // `publishedAt` nil and an undated Atom entry degrades to nil too, so "no date" piling
            // into "This week" would be a lie the user cannot correct.
            guard let publishedAt = item.publishedAt,
                  let index = WeekBucket.weekIndexOf(publishedAt, now: at, calendar: calendar)
            else { continue }
            buckets[index, default: []].append(item)
        }
        allWeeks = buckets.keys.sorted().map { index in
            WeekSection(index: index, items: buckets[index]!.sorted {
                $0.publishedAt == $1.publishedAt ? $0.id < $1.id : ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast)
            })
        }
        publish()
    }

    /// Clears the loaded weeks SYNCHRONOUSLY, then flips the filter (`MeViewModel.kt:377-395`).
    ///
    /// Without the clear there is one render in which the already-loaded week indices are matched
    /// against the NEW filter; a chip with nothing in those weeks paints an empty feed that is
    /// visually identical to "no results", so users tapped the chip a second time before the
    /// rebucket could repopulate. Clearing first makes that render explicitly a loading state.
    func setFilter(_ channelId: String?) {
        guard channelId != filter else { return }
        weeks = []
        allWeeks = []
        loadedWeekCount = 1
        reachedEnd = false
        filter = channelId
        generation += 1
    }

    /// F4: one more week off the SAME bucketed list, never another request.
    func loadMoreWeeks() {
        guard !reachedEnd else { return }
        loadedWeekCount += 1
        publish()
    }

    private func publish() {
        weeks = Array(allWeeks.prefix(loadedWeekCount))
        reachedEnd = weeks.count == allWeeks.count
    }

    // MARK: - Per-channel refresh state

    /// One key per subscribed channel, so the prefix is also what the account wiper sweeps —
    /// spelled once, here, next to the only writer (`LocalAccountWiper`).
    nonisolated static let stateKeyPrefix = "MeFeedRepository.refreshState."

    /// The storage key for one channel's `ChannelRefreshState`. Internal so a test can plant a
    /// corrupt blob under it.
    nonisolated static func stateKey(_ channelId: String) -> String {
        "\(stateKeyPrefix)\(channelId)"
    }

    /// Internal, not private: the tests read back what a refresh recorded.
    ///
    /// A blob that will not decode reads as NO state — never as an error, and never as a state
    /// that happens to look backed off. `ChannelRefreshState` decodes strictly (Task 15, concern
    /// 3), so one bad write would otherwise freeze that channel's feed forever.
    func state(for channelId: String) -> ChannelRefreshState? {
        guard let data = states.get(Self.stateKey(channelId)) else { return nil }
        return try? JSONDecoder().decode(ChannelRefreshState.self, from: data)
    }

    private func write(_ state: ChannelRefreshState, for channelId: String) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        states.set(Self.stateKey(channelId), data)
    }

    // MARK: - Injected clocks

    /// The production `Sleep`: the real clock. A cancelled sleep returns immediately — a cancelled
    /// refresh must not sit out the rest of its stagger before noticing.
    nonisolated static func wallClockSleep(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    /// The production `Deadline`: whichever of the fetch and `perChannelTimeout` finishes first.
    nonisolated static func withDeadline(
        _ work: @escaping @Sendable () async -> MeFeedRefreshGate.Outcome
    ) async -> MeFeedRefreshGate.Outcome? {
        await withTaskGroup(of: MeFeedRefreshGate.Outcome?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: MeFeedRefreshGate.perChannelTimeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
