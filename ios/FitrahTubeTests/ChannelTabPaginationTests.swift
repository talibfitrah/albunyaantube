import Foundation
import InnerTubeKit
import Testing
@testable import FitrahTube

/// Plan C Task 2: the channel tabs' pagination machine (`ChannelTabAutofill`), the per-tab state
/// (`TabState`). All pure, no `await`, no wall clock.
@Suite(.perTest)
struct ChannelTabPaginationTests {
    private static func videos(_ count: Int) -> [VideoItem] {
        (0..<count).map { VideoItem(id: "v\($0)", title: "Lecture \($0)", channelName: "Channel") }
    }

    // MARK: - ChannelTabAutofill

    @Test func aListThatFitsKeepsLoadingWithNoCap() {
        // Owner 2026-12-13 + CLAUDE.md: a list whose rows fit loads its next page itself, every time, down to the
        // channel's first upload. The old cap (1 page on a phone, 2 wider, then a Load-more button) is gone.
        var a = ChannelTabAutofill()
        let t0 = Date(timeIntervalSince1970: 0)
        for page in 0..<10 {
            #expect(ChannelTabAutofill.shouldAutoLoad(hasMore: true, isAppending: false, appendFailed: false, contentFits: true))
            #expect(a.accepts(at: t0.addingTimeInterval(Double(page))))
            a.recordAppend(accepted: true, at: t0.addingTimeInterval(Double(page)))
        }
    }

    @Test func noMoreOrInFlightOrFailedOrNotFittingNeverAutofills() {
        #expect(ChannelTabAutofill.shouldAutoLoad(hasMore: false, isAppending: false, appendFailed: false, contentFits: true) == false)
        #expect(ChannelTabAutofill.shouldAutoLoad(hasMore: true, isAppending: true, appendFailed: false, contentFits: true) == false)
        #expect(ChannelTabAutofill.shouldAutoLoad(hasMore: true, isAppending: false, appendFailed: false, contentFits: false) == false)
        // Review P1: a failed append that still fits waits for Retry instead of re-firing every second.
        #expect(ChannelTabAutofill.shouldAutoLoad(hasMore: true, isAppending: false, appendFailed: true, contentFits: true) == false)
    }

    @Test func appendsAreRateLimitedToOnePerSecond() {
        // ChannelDetailViewModel.kt:283-289 + MIN_APPEND_INTERVAL_MS (:1137).
        var a = ChannelTabAutofill()
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(a.accepts(at: t0))
        a.recordAppend(accepted: true, at: t0)
        #expect(a.accepts(at: t0.addingTimeInterval(0.9)) == false)
        #expect(a.accepts(at: t0.addingTimeInterval(1.0)))
    }

    @Test func aRejectedAppendSchedulesExactlyOneRecheck() {
        // BaseChannelListTabFragment.kt:76-112,410-415: a rejected (too-soon) append schedules ONE
        // re-check 1 100 ms later; a second rejection while it is pending schedules nothing.
        var a = ChannelTabAutofill()
        let t0 = Date(timeIntervalSince1970: 0)
        a.recordAppend(accepted: true, at: t0)
        let r9 = a.recordAppend(accepted: false, at: t0.addingTimeInterval(0.5))
        #expect(r9 == 1.1)
        let r10 = a.recordAppend(accepted: false, at: t0.addingTimeInterval(0.6))
        #expect(r10 == nil)
        a.recordAppend(accepted: true, at: t0.addingTimeInterval(1.2))
        let r11 = a.recordAppend(accepted: false, at: t0.addingTimeInterval(1.3))
        #expect(r11 == 1.1)
    }

    @Test func aFiredRecheckReleasesTheSlotForTheNextRejection() {
        // Review I1: the recheck fires 1.1 s later and re-evaluates; if that evaluation is rejected too
        // (a Load-more append landed 0.4 s earlier) the slot must be free again or the list stalls
        // forever -- Android nulls the job in `finally` (BaseChannelListTabFragment.kt:76-112).
        var a = ChannelTabAutofill()
        let t0 = Date(timeIntervalSince1970: 0)
        a.recordAppend(accepted: true, at: t0)
        #expect(a.recordAppend(accepted: false, at: t0.addingTimeInterval(0.5)) == 1.1)
        var stalled = a
        #expect(stalled.recordAppend(accepted: false, at: t0.addingTimeInterval(1.6)) == nil) // without recheckFired()
        a.recheckFired()
        let r13 = a.recordAppend(accepted: false, at: t0.addingTimeInterval(1.6))
        #expect(r13 == 1.1)
    }

    // MARK: - TabState

    @Test func appendFailureKeepsTheItemsAndTheCursor() {
        // ChannelDetailViewModel.kt:951-979 -- an append error must never blank a populated list.
        let items = Self.videos(5)
        let state = TabState.loaded(items: items, continuation: "TOKEN", isAppending: true, showsLoadMore: false)
            .appendFailed(messageKey: "load_more_error")
        #expect(state == .errorAppend(messageKey: "load_more_error", items: items, continuation: "TOKEN", showsLoadMore: false))
        #expect(state.items == items)
        #expect(state.continuation == "TOKEN")
    }
}
