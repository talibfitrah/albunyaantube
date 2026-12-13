import FitrahAPI
import Foundation
import InnerTubeKit
import Synchronization
import Testing
@testable import FitrahTube

/// `DELETE /api/account/me` -> 204 -> wipe -> Firebase `delete()` -> guest, and the three refusals
/// that must leave the device exactly as it was. CF-G-5 lives here: Android runs the post-204
/// cleanup in `viewModelScope`, so leaving the screen while the response is in flight keeps every
/// local row of an account that no longer exists.
@Suite(.perTest)
struct DeleteAccountTests {

    private static let base = URL(string: "https://api.fitrah.test/")!
    private static let meJSON = #"{"uid":"fake-uid","email":"student@fitrah.test","status":"active","role":"user"}"#

    /// What the wipe saw when it ran. `wasCancelled` is CF-G-5's whole point: an inline cleanup
    /// inherits the caller's cancellation, a detached one cannot. The other two pin the order —
    /// the wipe runs before Firebase is asked for anything and before the session is dropped.
    nonisolated struct WipeObservation: Sendable, Equatable {
        var wasCancelled: Bool
        var authOperations: [FakeAuthClient.Operation]
        var wasSignedOut: Bool
    }

    @MainActor final class WipeSpy {
        private(set) var observations: [WipeObservation] = []
        var session: AccountSession?
        var auth: FakeAuthClient?
        /// Task 33: the marker AS THE WIPE SAW IT. `performDeletion` clears it again the moment the
        /// wipe reports success, so the value at wipe time is the only moment it is observable —
        /// and it is the value that decides whether an INTERRUPTED wipe can ever be resumed.
        var marker: (any DeletionMarking)?
        private(set) var markedUids: [Set<String>] = []
        /// CF-A-53: the uids the SCOPED delete was asked for, and a hook run inside the device wipe
        /// — set after construction, because what it drives is the session the wipe belongs to.
        var scopedUids: [String] = []
        var duringWipe: (() async -> Void)?
        /// CF-A-55 (c): run inside the wipe's AWAITS, i.e. before its takeover check — `duringWipe`
        /// above runs after the deletes. `deviceDeletes` counts the wipes that got past the check.
        var beforeDeletes: (() async -> Void)?
        var deviceDeletes = 0
        var count: Int { observations.count }

        func record() {
            markedUids.append(marker?.pendingUids ?? [])
            observations.append(WipeObservation(wasCancelled: Task.isCancelled,
                                                authOperations: auth?.operations ?? [],
                                                wasSignedOut: session?.state == .signedOut))
        }
    }

    private struct Fixture {
        let model: DeleteAccountViewModel
        let session: AccountSession
        let auth: FakeAuthClient
        let status: AccountStatusCenter
        let transport: ScriptedTransport
        let wipes: WipeSpy
        let google: FakeOAuthProvider
    }

    /// `responses` are consumed in order: the `/me` that loads the account, then the DELETE.
    ///
    /// Stage 4 / I3: the fixture account is a PASSWORD account (`FakeAuthClient.defaultUser`), so
    /// every test that expects the DELETE to go out fills `model.password` first — the confirm now
    /// re-authenticates before it sends anything.
    private func makeFixture(delete response: HTTPResponse,
                             user: AuthUser = FakeAuthClient.defaultUser,
                             google: FakeOAuthProvider = FakeOAuthProvider(),
                             apple: FakeOAuthProvider = FakeOAuthProvider(isAvailable: false),
                             marker: any DeletionMarking = InMemoryDeletionMarker()) -> Fixture {
        let auth = FakeAuthClient(state: .signedOut, user: user)
        let transport = ScriptedTransport([.json(200, Self.meJSON), response])
        let status = AccountStatusCenter()
        let wipes = WipeSpy()
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [], status: status,
                                     sleep: { _ in }, wipe: { [wipes] _ in wipes.record(); return nil },
                                     marker: marker)
        wipes.session = session
        wipes.auth = auth
        wipes.marker = marker
        let model = DeleteAccountViewModel(account: account, session: session, auth: auth,
                                           google: google, apple: apple)
        model.password = "hunter2"
        return Fixture(model: model, session: session, auth: auth, status: status,
                       transport: transport, wipes: wipes, google: google)
    }

    /// Drives `start()` to a loaded account. Bounded `Task.yield()` loops, never a sleep.
    private func signedIn(_ fixture: Fixture) async throws -> Task<Void, Never> {
        let running = Task { await fixture.session.start() }
        _ = try await fixture.auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { fixture.session.state.me != nil }
        return running
    }

    /// The cleanup is detached, so the caller's `await` returns before it has finished.
    private func settle(_ fixture: Fixture) async {
        await yieldUntil { fixture.session.state == .signedOut }
        await yieldUntil { fixture.status.pending != nil }
    }

    /// A POSITIVE wait — "until X becomes true" — and condition-first: it returns the moment `done`
    /// holds. The ceiling is a wall-clock DEADLINE, never a yield count. Measured in the two-simulator
    /// gate: the main actor is idle there (a turn costs ~0.08 ms), so N yields are just ~0.04–0.2 ms
    /// x N of wall time — 500 of them is 20–100 ms — while the thing being waited for is a DETACHED
    /// job that needs a cooperative-pool thread for every hop, and under two simulators that
    /// thread's scheduling latency has a tail of several ms per hop. A count therefore raced the OS
    /// scheduler and lost at random (`wipes.count → 0`, a different test each run). The deadline is
    /// only ever spent when X never happens, which is the honest failure.
    ///
    /// Fix round 1 / M7: a `while`, not `for … where` — `where` SKIPS an iteration rather than
    /// ending the loop (`AccountSession.awaitAccount`'s own comment).
    private func yieldUntil(timeout: Duration = .seconds(10), _ done: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !done(), ContinuousClock.now < deadline { await Task.yield() }
    }

    /// A NEGATIVE wait — "X must stay false" — which by construction always spends its whole budget,
    /// so it is bounded by COUNT and stays cheap: a deadline here would make every refusing test
    /// seconds slower to assert an absence. It gives stray work a chance to show itself and proves
    /// nothing more; the refusal itself is asserted on `handle`'s return value, synchronously.
    private func yieldExpectingNothing(_ yields: Int = 200) async {
        for _ in 0..<yields { await Task.yield() }
    }

    // MARK: - The successful path

    @Test func aSuccessfulDeleteWipesThenDeletesTheFirebaseUserThenSignsOutAndPostsTheTerminalEvent() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.transport.sent.last?.method == "DELETE")
        #expect(fixture.wipes.count == 1)
        #expect(fixture.wipes.observations.first?.authOperations == [.reauthenticate],
                "Firebase was asked to delete the user before the device was wiped")
        #expect(fixture.wipes.observations.first?.wasSignedOut == false,
                "the session was dropped before the device was wiped")
        #expect(fixture.auth.operations == [.reauthenticate, .deleteUser])
        #expect(fixture.session.state == .signedOut)
        // The terminal alert owns the screen from here, so the view model never reports success.
        #expect(fixture.model.state == .deleting)
        let completion = fixture.status.consume()
        #expect(completion?.event == .deleted)
        // CF-A-53 round 2 / I1: the completion announcement names the account it was FOR. It used to
        // be pinned as unattributed, on the reasoning that it posts after `dropSession()` has
        // cleared `user` and only an unconditional nil could raise the user's own terminal alert.
        // That predates `lastKnownUid`, which survives the drop — so A's announcement is still
        // honoured for A, and is REFUSED once somebody else holds the session. Unattributed, a
        // `.deleted` consumed under B took a fresh latch for B: a full wipe of B (CF-A-47).
        #expect(completion?.uid == FakeAuthClient.defaultUser.uid, "the completion announcement lost its account")
    }

    /// Task 33 / CF-A-44: the verdict belongs to ONE account, and it is refused by every other.
    ///
    /// The record end has carried the uid since Cubic round 6 / P2b — `refreshRefusal(signedFor:)`
    /// answers only the account whose bearer the asking request carried. The DELIVERY end carried
    /// nothing: `AuthorizedTransport` posted a bare `.deleted`, and `handleDeletion()` stamps its
    /// marker from `user?.uid ?? state.me?.uid` — whoever is signed in at that instant — and wipes
    /// THAT account's scope. So a `.deleted` minted for A while A's request was in flight, arriving
    /// after B completed a sign-in, erased B's library and wrote B's uid into A's marker. The
    /// window is narrow and it is not reachable without a `GoogleService-Info.plist`, which is
    /// exactly why it is worth closing now rather than under the pressure of shipping one.
    ///
    /// Both directions in one test: the stranger's verdict is refused, and the account's own is
    /// still honoured immediately afterwards — a guard that refused everything would pass the first
    /// half and silently disable the wipe altogether.
    @Test func aVerdictMintedForAnotherAccountIsRefusedAndTheOwnersIsNotHere() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        let acted = fixture.session.handle(.deleted, for: "uid-b")
        await yieldExpectingNothing()

        #expect(acted == false, "a verdict for an account that is not signed in was acted on")
        #expect(fixture.wipes.count == 0, "the stranger's deletion wiped the signed-in account's library")
        #expect(fixture.session.state.me != nil, "the stranger's deletion dropped the wrong session")
        #expect(fixture.status.pending == nil, "the refused verdict still raised the terminal alert")

        // The positive control, on the same session: this account's own verdict still wipes.
        #expect(fixture.session.handle(.deleted, for: FakeAuthClient.defaultUser.uid))
        await settle(fixture)
        #expect(fixture.wipes.count == 1, "the guard refused the account its own deletion")
        #expect(fixture.status.consume()?.event == .deleted)
    }

    /// Task 33, review C1 — the half the first cut of CF-A-44 got WRONG, and the more dangerous
    /// half: a guard that refuses a legitimate verdict silently disables the wipe forever.
    ///
    /// On the bare-401 path the account is ALWAYS signed out by the time the verdict is delivered.
    /// Firebase force-signs it out inside the very mint that produces the verdict
    /// (`FirebaseAuthClient.idToken`'s trace of `signOutIfTokenIsInvalid` → `signOutByForce`), and
    /// `BearerRetry` then re-sends the signed original — so `.signedOut` reaches `start()` a whole
    /// network round trip before `handle` sees the verdict, and `user` (with `state.me`) is nil.
    /// Checking `user` alone therefore refused exactly the deletions the wipe exists for, with no
    /// recovery: nothing writes a marker, the refusal box is consume-once, and the next launch has
    /// no Firebase user to sign a request with.
    ///
    /// `lastKnownUid` is what answers it — the account that just LEFT is precisely who a late
    /// verdict can legitimately name, while an account that has been REPLACED is precisely who it
    /// must not. Both directions are asserted: the departed owner's verdict wipes and marks, and
    /// the stranger's still does not.
    @Test func aVerdictForTheAccountFirebaseJustSignedOutStillWipesAndMarks() async throws {
        let marker = InMemoryDeletionMarker()
        let fixture = makeFixture(delete: .json(204, ""), marker: marker)
        let running = try await signedIn(fixture); defer { running.cancel() }

        // What Firebase does to itself inside the refused mint, before the verdict is delivered.
        try fixture.auth.signOut()
        await yieldUntil { fixture.session.state == .signedOut }
        #expect(fixture.session.state.me == nil, "the precondition is that nobody is signed in")

        #expect(fixture.session.handle(.deleted, for: FakeAuthClient.defaultUser.uid),
                "the verdict for the account that was just signed out was refused")
        await yieldUntil { fixture.wipes.count > 0 }

        #expect(fixture.wipes.count == 1, "the ruling-C13 wipe never ran for a deleted account")
        // Read at WIPE time: a successful wipe clears the marker again on its way out, so this is
        // the only moment the durable record of "whose deletion is owed" is observable — and it is
        // what a launch after a crashed wipe would redeem.
        #expect(fixture.wipes.markedUids == [[FakeAuthClient.defaultUser.uid]],
                "the marker named the wrong account, or none, so an interrupted wipe was unresumable")

        // And the stranger is still refused with nobody signed in — `lastKnownUid` admits ONE
        // account, not every account that ever held this session.
        #expect(fixture.session.handle(.deleted, for: "uid-b") == false)
    }

    /// CF-A-44, the `land()` window — the same wrong direction as review C1, by another route.
    ///
    /// `SignInViewModel.land()` refreshes on a sign-in `start()` has not observed yet, and `user`
    /// is nil there ON PURPOSE (`refreshIfSignedIn`'s doc). So is `lastKnownUid`, which only
    /// `start()`'s `.signedIn` arm wrote — and `fetch`'s own `startedFor` is `user?.uid`, nil too.
    /// A verdict the transport attributes to the account Firebase really holds was therefore
    /// refused, on the app's primary sign-in path. The round itself is the only thing running in
    /// that window, so it is what asks Firebase who it is running for.
    ///
    /// Both directions: the arriving account's verdict wipes and marks, and the stranger's is
    /// still refused — the seed admits the ONE account Firebase holds, not "anyone while `user`
    /// is nil".
    @Test func aVerdictForTheAccountStartHasNotObservedYetStillWipesAndMarks() async throws {
        let arriving = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true,
                                providerIDs: ["password"])
        let fixture = makeFixture(delete: .json(204, ""), user: arriving)
        // NO `start()`: Firebase holds B and the session has not heard. The verdict lands while
        // the round is IN FLIGHT — the request is out, `/me` has not answered.
        _ = try await fixture.auth.signIn(email: "b@fitrah.test", password: "p")
        let round = Task { await fixture.session.refresh(maxAttempts: 1) }
        await yieldUntil { fixture.transport.sent.count == 1 }
        #expect(fixture.session.user == nil, "the precondition is the window start() has not closed")

        #expect(fixture.session.handle(.deleted, for: "uid-stranger") == false,
                "a verdict for an account Firebase does not hold was acted on")
        #expect(fixture.wipes.count == 0)

        #expect(fixture.session.handle(.deleted, for: arriving.uid),
                "the verdict for the account that is signing in was refused")
        await yieldUntil { fixture.wipes.count > 0 }
        #expect(fixture.wipes.count == 1, "the ruling-C13 wipe never ran for a deleted account")
        #expect(fixture.wipes.markedUids == [[arriving.uid]])
        await round.value
    }

    /// CF-A-51, the `land()` window's DURABLE half: the record follows the seed's identity, but
    /// only once B's `/me` has SUCCEEDED — a holder still naming the PREVIOUS account would
    /// downgrade B's own device wipe to a row-only delete on a relaunch, and a B whose `/me` never
    /// succeeded is, by the ruling, not the holder. `start()` never runs here, so `user` is nil
    /// throughout and the seed is the only identity the writer has.
    @Test func theLandWindowRoundRecordsTheHolderOnceItsMeSucceeds() async throws {
        let arriving = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true,
                                providerIDs: ["password"])
        let marker = InMemoryDeletionMarker()
        marker.lastSignedInUid = "uid-previous"
        let fixture = makeFixture(delete: .json(204, ""), user: arriving, marker: marker)
        _ = try await fixture.auth.signIn(email: "b@fitrah.test", password: "p")
        await fixture.session.refresh(maxAttempts: 1)

        #expect(fixture.session.user == nil, "the precondition is the window start() has not closed")
        #expect(fixture.session.state.me != nil, "the precondition is that /me succeeded")
        #expect(marker.lastSignedInUid == arriving.uid, "the durable holder still names the previous account")
    }

    /// Round 2 / item 1, the seed's re-check. `currentUser()` answers X and the round suspends on
    /// the hop; inside it X signs out, B signs in, and `start()` — which is authoritative — sets
    /// `user = B` and the latch to B. A seed that resumed and wrote its stale X over that latch
    /// made `handle` ADMIT a verdict for X, the REPLACED account, while B is signed in: B's
    /// library wiped for X's deletion, which is the hole the attribution exists to close. `user`
    /// is therefore read AFTER the await.
    ///
    /// `ParkedCurrentUserAuth` (below) is what makes the interleaving a sequence instead of a race.
    @Test func aSeedThatResumesAfterTheAccountWasReplacedDoesNotReadmitTheOldOne() async throws {
        let replaced = AuthUser(uid: "uid-x", email: "x@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        let base = FakeAuthClient(state: .signedOut, user: replaced)
        let auth = ParkedCurrentUserAuth(base)
        let wipes = WipeSpy()
        let marker = InMemoryDeletionMarker()
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let session = AccountSession(auth: auth,
                                     account: AccountClient(transport: transport, baseURL: Self.base,
                                                            deviceId: DeviceId(value: "dev-1")),
                                     stores: [], status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil }, marker: marker)
        // Firebase holds X; no `start()` yet, so the round below is nil-started and parks on X.
        _ = try await base.signIn(email: "x@fitrah.test", password: "p")
        auth.parkNextCurrentUser()
        let round = Task { await session.refresh(maxAttempts: 1) }
        await yieldUntil { auth.isParked }

        // Inside the hop: X leaves, B arrives, and `start()` observes B.
        try base.signOut()
        base.user = FakeAuthClient.defaultUser
        _ = try await base.signIn(email: "a@b.test", password: "p")
        let running = Task { await session.start() }; defer { running.cancel() }
        await yieldUntil { session.user?.uid == FakeAuthClient.defaultUser.uid }
        #expect(session.user?.uid == FakeAuthClient.defaultUser.uid, "the precondition is that start() got there first")

        auth.release()
        await round.value

        #expect(session.handle(.deleted, for: replaced.uid) == false,
                "the stale seed re-admitted the account that was replaced")
        // Round 3 / item 4: the DURABLE half sits behind the same re-check. Hoisted out of it, the
        // seed would record the REPLACED account as the device's holder over B — in memory
        // everything above still holds, and the next launch reads the wrong holder.
        #expect(marker.lastSignedInUid == FakeAuthClient.defaultUser.uid,
                "the stale seed durably recorded the replaced account as the device's holder")
        #expect(wipes.count == 0, "B's library was wiped for X's deletion")
        // The positive control: the account that IS signed in keeps its own verdict.
        #expect(session.handle(.deleted, for: FakeAuthClient.defaultUser.uid))
        await yieldUntil { wipes.count > 0 }
        #expect(wipes.count == 1)
    }

    /// The other edge of the same seed: it only ever ADDS an identity. A round also starts with no
    /// identity when nobody is signed in at all — `refresh()` itself is unguarded
    /// (`refreshIfSignedIn` is the guarded door) — and Firebase answers nil there. Writing THAT over
    /// `lastKnownUid` would forget the account that just left, which is review C1's defect again:
    /// its late verdict refused, the wipe silently disabled.
    ///
    /// What this does NOT pin: it passes with the seed line deleted entirely. It catches only the
    /// NAIVE unconditional seed (`lastKnownUid = await auth.currentUser()?.uid`); the seed's
    /// presence is `aVerdictForTheAccountStartHasNotObservedYetStillWipesAndMarks`' job.
    @Test func aGuestRefreshDoesNotForgetTheAccountThatJustLeft() async throws {
        let fixture = makeFixture(delete: .json(401, "{}"))
        let running = try await signedIn(fixture); defer { running.cancel() }
        try fixture.auth.signOut()
        await yieldUntil { fixture.session.state == .signedOut }

        await fixture.session.refresh(maxAttempts: 1)
        #expect(fixture.transport.sent.count == 2, "the precondition is that the guest round ran")

        #expect(fixture.session.handle(.deleted, for: FakeAuthClient.defaultUser.uid),
                "a guest refresh erased the account a late verdict can still legitimately name")
        await yieldUntil { fixture.wipes.count > 0 }
        #expect(fixture.wipes.count == 1)
    }

    /// Task 33, review I3 — every reviewer made the same point, and it was fair: the two new tests
    /// pinned the transport END and the session END and nothing pinned the WIRE between them, so
    /// changing only the publisher to `onStatusEvent(event, nil)` left both of them green while
    /// wrong-account deletion stayed reachable.
    ///
    /// This drives the real `AuthorizedTransport` into the real `AccountStatusCenter` the session
    /// was built with, and then does what `RootView` does with the result. It is one link short of
    /// end to end — `RootView`'s `consume()` → `handle` → alert is SwiftUI and is not constructed
    /// here. That last link (CF-A-48) is pinned on its own since: it is `RootView.route`, and
    /// `RootViewDestinationTests` drives it in both directions.
    @Test func aVerdictKeepsItsAccountAllTheWayFromTheTransportToTheWipe() async throws {
        let marker = InMemoryDeletionMarker()
        let fixture = makeFixture(delete: .json(204, ""), marker: marker)
        let running = try await signedIn(fixture); defer { running.cancel() }

        // A SECOND transport, over the same auth client and posting into the same centre the
        // session holds — the production wiring, assembled by hand.
        let base = ScriptedTransport([.json(401, "{}"), .json(401, "{}")])
        let authorized = AuthorizedTransport(
            base: base, apiHost: "api.fitrah.test", tokens: fixture.auth,
            onStatusEvent: { [status = fixture.status] event, uid in status.post(event, for: uid) },
            refreshRefusal: { [auth = fixture.auth] uid in await auth.refreshRefusal(signedFor: uid) },
            currentUid: { [auth = fixture.auth] in await auth.currentUser()?.uid })
        fixture.auth.nextMintRefusal = .userNotFound

        _ = try? await authorized.send(
            HTTPRequest(method: "GET", url: URL(string: "https://api.fitrah.test/api/account/me")!,
                        headers: [:], body: nil))

        await yieldUntil { fixture.status.pending != nil }
        let signal = try #require(fixture.status.consume(), "the transport posted nothing at all")
        #expect(signal.event == .deleted)
        #expect(signal.uid == FakeAuthClient.defaultUser.uid,
                "the verdict lost its account between the transport and the centre")

        var alert: AccountStatusAlert?
        RootView.route(signal, session: fixture.session, alert: &alert)
        #expect(alert == AccountStatusAlert(.deleted), "the account's own verdict was refused at the last link")
        await yieldUntil { fixture.wipes.count > 0 }
        #expect(fixture.wipes.markedUids == [[FakeAuthClient.defaultUser.uid]],
                "the wipe ran for the wrong account, or marked nobody")
    }

    /// CF-G-5. The calling task is cancelled while the DELETE is in flight; the cleanup still runs,
    /// to completion, and cannot see the cancellation. An inline cleanup sees `isCancelled == true`
    /// and every cancellation-aware step inside it (the engine's URLSession work, a `Task.sleep`)
    /// would abandon a device the server has already erased.
    ///
    /// Fix round 1 / M3: named for what it pins. An UNSTRUCTURED `Task { }` does not inherit
    /// cancellation either, so this is inline-vs-not-inline — not `Task { }` vs `Task.detached { }`
    /// (the detachment buys isolation from the caller's task-local values, which nothing here reads).
    @Test func theCleanupIsNotPartOfTheCallingTask() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        let deleting = Task { await fixture.model.delete() }
        deleting.cancel()
        await deleting.value
        await settle(fixture)

        #expect(fixture.wipes.count == 1)
        #expect(fixture.wipes.observations.first?.wasCancelled == false)
        #expect(fixture.session.state == .signedOut)
        #expect(fixture.auth.operations == [.reauthenticate, .deleteUser])
    }

    /// Both paths reach the wiper, and only one of them ever runs it: the 204 path posts `.deleted`
    /// itself, so `RootView` hands that same event straight back to `handle(_:)`.
    @Test func theUsersOwnDeleteAndTheDeletedEnvelopeCannotWipeTwice() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        await settle(fixture)
        fixture.session.handle(.deleted)
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.wipes.count == 1)
    }

    /// Fix round 1 / I2: the envelope can arrive BEFORE the user's own 204 — `ProfileScreen`
    /// re-syncs on every `session.state` change, so a concurrent `/me` against an account the server
    /// deletes mid-DELETE is ordinary. The latch was created with `deletingFirebaseUser: false`, so
    /// the later `true` was dropped and the Firebase credential outlived the account on the one path
    /// where deleting it was still possible. Chained onto the latched task: exactly one wipe, and
    /// exactly one `deleteUser` — never a second wipe to get the delete in.
    @Test func aLateFirebaseDeleteIsChainedOntoTheLatchInsteadOfBeingDropped() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        fixture.session.handleDeletion(deletingFirebaseUser: false)
        fixture.session.handleDeletion(deletingFirebaseUser: true)
        await settle(fixture)
        await yieldUntil { !fixture.auth.operations.isEmpty }

        #expect(fixture.auth.operations == [.deleteUser],
                "the Firebase credential outlived the account the server deleted")
        #expect(fixture.wipes.count == 1, "the device was wiped twice to get the Firebase delete in")
    }

    /// The admin-side deletion: the 403 `ACCOUNT_DELETED` envelope. The account is already gone
    /// server-side and this user cannot re-authenticate, so NO Firebase delete is attempted — the
    /// device is wiped and the session dropped, nothing more.
    @Test func anAdminSideDeletionWipesTheDeviceButDeletesNoFirebaseUser() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        fixture.session.handle(.deleted)
        await settle(fixture)

        #expect(fixture.wipes.count == 1)
        #expect(fixture.auth.operations.isEmpty)
        #expect(fixture.session.state == .signedOut)
    }

    // MARK: - The refusals: nothing local is touched

    @Test func aLastAdminRefusalLeavesTheDeviceCompletelyUntouched() async throws {
        let body = #"{"code":"LAST_ADMIN","message":"last active administrator"}"#
        let fixture = makeFixture(delete: .json(409, body))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedLastAdmin)
        #expect(fixture.wipes.count == 0)
        #expect(fixture.auth.operations == [.reauthenticate])
        #expect(fixture.session.state.me?.uid == "fake-uid")
        #expect(fixture.status.pending == nil)
    }

    @Test func aNetworkFailureLeavesTheDeviceCompletelyUntouched() async throws {
        let fixture = makeFixture(delete: .failing(URLError(.notConnectedToInternet)))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedNetwork)
        #expect(fixture.wipes.count == 0)
        #expect(fixture.session.state.me?.uid == "fake-uid")
    }

    @Test func anUnexpectedStatusLeavesTheDeviceCompletelyUntouched() async throws {
        let fixture = makeFixture(delete: .json(500, #"{"message":"boom"}"#))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedUnknown)
        #expect(fixture.wipes.count == 0)
        #expect(fixture.session.state.me?.uid == "fake-uid")
    }

    /// Three refusals, three messages — and `idle`/`deleting` carry none, so nothing can render an
    /// error banner over a request that has not failed.
    @Test func eachFailureStateCarriesItsOwnMessage() {
        let keys = [DeleteAccountState.failedLastAdmin, .failedNetwork, .failedUnknown]
            .map { DeleteAccountViewModel.messageKey(for: $0) }

        #expect(keys == ["profile_delete_account_error_last_admin",
                         "profile_delete_account_error_network",
                         "profile_delete_account_error_unknown"])
        #expect(DeleteAccountViewModel.messageKey(for: .idle) == nil)
        #expect(DeleteAccountViewModel.messageKey(for: .deleting) == nil)
        #expect(DeleteAccountViewModel.messageKey(for: .reauthenticating) == nil)
        // Reused, not authored: the same copy the password sheet renders for the same refusal.
        #expect(DeleteAccountViewModel.messageKey(for: .failedReauth(password: true))
                == "edit_password_wrong_current")
        // Stage 7 fix 2 / I2: a Google or Apple account has no password, so "Incorrect current
        // password" is a WHY, and a false one. WHAT, not WHY — and still nothing authored.
        #expect(DeleteAccountViewModel.messageKey(for: .failedReauth(password: false))
                == "auth_error_generic")
    }

    // MARK: - Stage 4 / I3: the re-authentication gate

    /// The pin. An `.alert` confirm button was the entire barrier in front of an IRREVERSIBLE,
    /// unrecoverable operation, while every reversible one (`EditEmailSheet`, `EditPasswordSheet`)
    /// re-authenticated first. Anyone with a briefly unlocked device could destroy the account.
    @Test func aWrongCurrentPasswordSendsNoDeleteAtAll() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .wrongPassword
        fixture.model.password = "not-the-password"

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedReauth(password: true))
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false,
                "the account was deleted without proving who was holding the device")
        #expect(fixture.wipes.count == 0)
        #expect(fixture.session.state.me?.uid == "fake-uid")
    }

    /// The password is not left in memory once the attempt is over, whichever way it went.
    @Test func theTypedPasswordIsClearedAfterTheAttempt() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .wrongPassword

        await fixture.model.delete()

        #expect(fixture.model.password.isEmpty)
    }

    /// A Google-only account has no password to type, so the proof is the provider's own sheet.
    @Test func aGoogleOnlyAccountReAuthenticatesThroughItsProvider() async throws {
        let google = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                              isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: google)
        let running = try await signedIn(fixture); defer { running.cancel() }

        #expect(fixture.model.requiresPassword == false)
        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.google.presentCount == 1, "the provider sheet was never presented")
        #expect(fixture.google.hints == ["student@fitrah.test"], "the chooser was not steered to this account")
        #expect(fixture.auth.operations.contains(.reauthenticateCredential))
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// Stage 9 / P1. The federated leg redeemed its credential with `auth.signIn(with:)`, which
    /// REPLACES the Firebase session with whoever the sheet returned — so on a device with a second
    /// Google account, picking the wrong one re-pointed the session and the `DELETE` that follows
    /// tombstoned that account instead. Irreversible, and `BearerRetry`'s cross-account guard cannot
    /// see a swap that happened before the request started. The absence is the assertion: no sign-in
    /// entry point is reached at all.
    @Test func aFederatedReAuthenticationNeverSignsIn() async throws {
        let google = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                              isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: google)
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.auth.operations == [.reauthenticateCredential, .deleteUser])
        // `[.signIn]` is the fixture's own sign-in above; a `.credential` alongside it is the
        // session replacement this fix exists to stop.
        #expect(fixture.auth.entryPoints == [.signIn],
                "the delete confirmation signed in with the sheet's credential")
    }

    /// The other half of P1: a credential for a DIFFERENT account. Firebase answers
    /// `User.reauthenticate(with:)` with `userMismatch` — which `AuthErrorCode(firebaseCode:)` does
    /// not name and therefore reads as `.unknown` — and that refusal must leave the device exactly
    /// as a dismissed sheet does. `signIn(with:)` had no such answer: it succeeded, under the other
    /// account.
    @Test func aMismatchedProviderCredentialSendsNoDelete() async throws {
        let google = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                              isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: google)
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .unknown

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.auth.operations == [.reauthenticateCredential],
                "the refusal came from a sign-in, which cannot refuse a valid credential for another account")
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false,
                "a credential for another account deleted this one")
        #expect(fixture.wipes.count == 0)
        #expect(fixture.session.user?.uid == "fake-uid", "the session was re-pointed at another account")
    }

    // MARK: - Guideline 5.1.1(v): an Apple account's deletion revokes its Apple token

    private static let appleUser = AuthUser(uid: "fake-uid", email: "x1y2@privaterelay.appleid.com",
                                            isEmailVerified: true, providerIDs: ["apple.com"])
    private static func appleSheet() -> FakeOAuthProvider {
        FakeOAuthProvider(credential: OAuthCredential(providerID: "apple.com", idToken: "apple-id-token",
                                                      accessTokenOrNonce: "raw-nonce",
                                                      authorizationCode: "apple-auth-code"))
    }

    /// The re-authentication sheet hands back a fresh authorization code, and that code — not any
    /// other — is what revokes the grant, before Firebase deletes the user.
    @Test func anAppleAccountsDeletionRevokesItsAppleToken() async throws {
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleUser, apple: Self.appleSheet())
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.auth.operations == [.reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"),
                                            .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// An Apple account that ALSO holds a password (the bootstrap form used to attach one) still
    /// proves itself through Apple: the password leg yields no authorization code, so it could
    /// never revoke the grant.
    @Test func anAppleAccountWithAPasswordStillRevokesThroughApple() async throws {
        let user = AuthUser(uid: "fake-uid", email: "x1y2@privaterelay.appleid.com",
                            isEmailVerified: true, providerIDs: ["apple.com", "password"])
        let fixture = makeFixture(delete: .json(204, ""), user: user, apple: Self.appleSheet())
        let running = try await signedIn(fixture); defer { running.cancel() }
        #expect(fixture.model.requiresPassword == false, "the confirmation asked for the password")

        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.auth.operations == [.reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"),
                                            .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    private static let applePasswordUser = AuthUser(uid: "fake-uid", email: "x1y2@privaterelay.appleid.com",
                                                    isEmailVerified: true, providerIDs: ["apple.com", "password"])

    /// Cubic P2: with Apple unavailable (a build without the capability) an account that also has
    /// a password is not stuck — the confirmation asks for the password, and the deletion goes
    /// ahead without a revocation (there is no code to revoke with).
    @Test func anAppleAccountWithAPasswordUsesThePasswordWhenAppleIsUnavailable() async throws {
        let apple = FakeOAuthProvider(isAvailable: false)
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }
        #expect(fixture.model.requiresPassword, "no password prompt, and no Apple sheet that can run")

        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 0)
        #expect(fixture.auth.operations == [.reauthenticate, .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// Cubic P2, the other trigger: Apple's sheet ran and was refused (another Apple ID on the
    /// device answers `userMismatch`). The refusal stands, and the NEXT confirmation asks for the
    /// password instead of offering the same failing sheet forever.
    @Test func anAppleAccountWithAPasswordFallsBackToThePasswordAfterAppleIsRefused() async throws {
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: Self.appleSheet())
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .userMismatch

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)
        #expect(fixture.model.requiresPassword, "the retry offered the same refused Apple sheet")

        fixture.model.password = "hunter2"
        await fixture.model.delete()
        await settle(fixture)

        #expect(fixture.auth.operations == [.reauthenticateCredential, .reauthenticate, .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    private static let appleGoogleUser = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                                                  isEmailVerified: true, providerIDs: ["apple.com", "google.com"])

    /// Cubic round 3: an account linked to Apple AND Google, no password. With Apple unavailable
    /// its Google sheet is the proof, as it was before Apple went first; only the revocation is
    /// skipped (there is no Apple code to revoke with).
    @Test func anAppleAndGoogleAccountUsesGoogleWhenAppleIsUnavailable() async throws {
        let apple = FakeOAuthProvider(isAvailable: false)
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleGoogleUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 0)
        #expect(fixture.google.presentCount == 1, "Apple's absence left no way to prove the account")
        #expect(fixture.auth.operations == [.reauthenticateCredential, .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// ... and with Apple's sheet refused (another Apple ID on the device), the NEXT confirmation
    /// takes Google's sheet instead of the same refused one.
    @Test func anAppleAndGoogleAccountFallsBackToGoogleAfterAppleIsRefused() async throws {
        let apple = Self.appleSheet()
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleGoogleUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .userMismatch

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)

        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 1)
        #expect(fixture.google.presentCount == 1, "the retry offered the same refused Apple sheet")
        #expect(fixture.auth.operations == [.reauthenticateCredential, .reauthenticateCredential, .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// With Apple as its ONLY method, a refused sheet is a clear, retryable failure: nothing is
    /// deleted, and the next confirmation offers Apple again (and revokes when it succeeds).
    @Test func anAppleOnlyAccountRefusedByAppleFailsClearlyAndRetriesApple() async throws {
        let apple = Self.appleSheet()
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = .unknown

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(DeleteAccountViewModel.messageKey(for: fixture.model.state) == "auth_error_generic")
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)
        #expect(fixture.model.requiresPassword == false)

        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.auth.operations == [.reauthenticateCredential, .reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"), .deleteUser])
    }

    /// 1.0.1: only a refusal that will REPEAT steps Apple aside — its sheet cannot run here, or it
    /// answered for another Apple ID. An accidental cancel or a transient failure offers Apple
    /// again, because only Apple's sheet yields the code the grant is revoked with.
    @Test func aCancelledAppleSheetOffersAppleAgainNextTime() async throws {
        let apple = Self.appleSheet()
        apple.error = .cancelled
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)
        #expect(fixture.model.requiresPassword == false, "a cancel switched Apple off for every later attempt")

        apple.error = nil
        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.auth.operations == [.reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"), .deleteUser])
    }

    @Test(arguments: [AuthErrorCode.network, .tooManyRequests])
    func aTransientAppleFailureOffersAppleAgainNextTime(_ transient: AuthErrorCode) async throws {
        let apple = Self.appleSheet()
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.auth.nextError = transient

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.model.requiresPassword == false, "\(transient) switched Apple off for every later attempt")

        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.auth.operations == [.reauthenticateCredential, .reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"), .deleteUser])
    }

    /// Final rule: a failure that is not a mismatch is retried ONCE. Two in a row — cancels
    /// included — fall back to the account's next method, so a sheet that keeps failing cannot
    /// strand an account that has another way in.
    @Test(arguments: [OAuthSignInFailure.cancelled, .failed(.appleSignInFailed)])
    func twoAppleFailuresInARowFallBackToThePassword(_ failure: OAuthSignInFailure) async throws {
        let apple = Self.appleSheet()
        apple.error = failure
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        #expect(fixture.model.requiresPassword == false, "one \(failure) already gave up on Apple")
        await fixture.model.delete()
        #expect(fixture.model.requiresPassword, "two \(failure)s in a row still offered Apple")

        fixture.model.password = "hunter2"
        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.auth.operations == [.reauthenticate, .deleteUser])
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// A transient Firebase failure counts the same way as a failed sheet.
    @Test func twoTransientAppleFailuresInARowFallBackToGoogle() async throws {
        let apple = Self.appleSheet()
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleGoogleUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        fixture.auth.nextError = .network
        await fixture.model.delete()
        fixture.auth.nextError = .network
        await fixture.model.delete()
        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.google.presentCount == 1, "two transient Apple failures still offered Apple")
        #expect(fixture.transport.sent.last?.method == "DELETE")
    }

    /// A successful Apple re-auth resets the count: a failure after it is the first again.
    @Test func aSuccessfulAppleReauthResetsTheFailureCount() async throws {
        let body = #"{"code":"LAST_ADMIN","message":"last active administrator"}"#
        let apple = Self.appleSheet()
        let fixture = makeFixture(delete: .json(409, body), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        apple.error = .cancelled
        await fixture.model.delete()                 // failure 1
        apple.error = nil
        await fixture.model.delete()                 // Apple succeeds; the server refuses the DELETE
        #expect(fixture.model.state == .failedLastAdmin)
        apple.error = .cancelled
        await fixture.model.delete()                 // failure 1 again, not 2

        #expect(fixture.model.requiresPassword == false, "a success did not reset the failure count")
    }

    /// With Apple as the ONLY method there is nothing to fall back to: it stays the retry.
    @Test func anAppleOnlyAccountKeepsOfferingAppleAfterRepeatedFailures() async throws {
        let apple = Self.appleSheet()
        apple.error = .cancelled
        let fixture = makeFixture(delete: .json(204, ""), user: Self.appleUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        for _ in 0..<3 { await fixture.model.delete() }

        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.model.requiresPassword == false)
        #expect(apple.presentCount == 3)
    }

    /// Review round: a sheet FAILURE is not "Apple unavailable". `AppleAuthProvider` maps every
    /// non-cancel `ASAuthorizationError` (and a re-entrant tap, and a missing key window) to
    /// `.failed(.appleSignInFailed)`, most of them transient, so it keeps Apple as the next attempt.
    /// Unavailable is `apple.isAvailable == false`, which `reauthMethod` already reads.
    @Test func aFailedAppleSheetOffersAppleAgainNextTime() async throws {
        let apple = Self.appleSheet()
        apple.error = .failed(.appleSignInFailed)
        let fixture = makeFixture(delete: .json(204, ""), user: Self.applePasswordUser, apple: apple)
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(fixture.model.requiresPassword == false, "one failed sheet switched Apple off for good")

        apple.error = nil
        await fixture.model.delete()
        await settle(fixture)

        #expect(apple.presentCount == 2)
        #expect(fixture.auth.operations == [.reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code"), .deleteUser])
    }

    /// BEFORE the server delete, because `DELETE /api/account/me` destroys the Firebase user
    /// (`AuthService.destroyAuthRecord`) and Firebase's revoke call needs that user's ID token.
    /// A refused DELETE is the observable proof of the order: the revocation already happened.
    @Test func theAppleRevocationRunsBeforeTheServerDeleteIsSent() async throws {
        let body = #"{"code":"LAST_ADMIN","message":"last active administrator"}"#
        let fixture = makeFixture(delete: .json(409, body), user: Self.appleUser, apple: Self.appleSheet())
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()

        #expect(fixture.model.state == .failedLastAdmin)
        #expect(fixture.auth.operations == [.reauthenticateCredential,
                                            .revokeAppleToken(authorizationCode: "apple-auth-code")])
    }

    /// A dismissed provider sheet is a refusal like any other — nothing is deleted.
    @Test func aRefusedProviderReAuthenticationSendsNoDelete() async throws {
        let google = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                              isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: google)
        let running = try await signedIn(fixture); defer { running.cancel() }
        fixture.google.error = .cancelled

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.model.state == .failedReauth(password: false))
        // Stage 7 fix 2 / I2: and the message it renders is not "Incorrect current password" —
        // this account has no password to have got wrong.
        #expect(DeleteAccountViewModel.messageKey(for: fixture.model.state) == "auth_error_generic")
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)
        #expect(fixture.wipes.count == 0)
    }

    /// Stage 9 round 5 / NB-D: an UNAVAILABLE provider is never PRESENTED. The sign-in screen
    /// refuses that call (`SignInViewModel:125`) and this leg did not, so the uncatchable
    /// `NSInvalidArgumentException` R5-P1 closed on the sign-in path stayed reachable one caller
    /// over: a client id whose reversed callback scheme is not in this bundle makes
    /// `GIDSignIn` raise, and an Objective-C exception is not a Swift `Error` — the app terminates.
    /// Unavailable is a refusal like a dismissed sheet: nothing is deleted, and the copy says WHAT.
    ///
    /// `presentCount == 0` is the discriminating assertion: `FakeOAuthProvider` THROWS when it is
    /// unavailable, so the end state was already right for the wrong reason — the real provider
    /// traps instead of throwing.
    @Test func anUnavailableProviderIsNeverPresentedAndSendsNoDelete() async throws {
        let googleUser = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                                  isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: googleUser,
                                  google: FakeOAuthProvider(isAvailable: false))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.model.delete()
        for _ in 0..<200 { await Task.yield() }

        #expect(fixture.google.presentCount == 0, "an unavailable provider was presented")
        #expect(fixture.model.state == .failedReauth(password: false))
        #expect(DeleteAccountViewModel.messageKey(for: fixture.model.state) == "auth_error_generic")
        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false)
        #expect(fixture.wipes.count == 0)
    }

    /// CF-A-55 (d): the confirm whose account is GONE by the time the DELETE would be sent.
    /// `delete()` reads `session.currentUid` before the request and passed a nil straight through —
    /// and `handleDeletion(for: nil)` is UNATTRIBUTED: it takes a fresh deletion latch, device-wipes
    /// on behalf of nobody and posts a `.deleted` no account can be matched to. The window is the
    /// provider sheet's own await (seconds of it), and Firebase force-signs a revoked or disabled
    /// account out inside exactly that kind of suspension. No account, no delete: the screen says
    /// WHAT happened with the copy it already has for a delete that did not go through.
    ///
    /// The second half is the latch. A nil-named latch is not just an extra wipe — it SWALLOWS the
    /// real verdict for the account that held this device, which would then never wipe at all.
    @Test func aConfirmWhoseAccountVanishedDuringTheReAuthenticationDeletesNothing() async throws {
        let gate = Gate()
        let googleUser = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                                  isEmailVerified: true, providerIDs: ["google.com"])
        let fixture = makeFixture(delete: .json(204, ""), user: googleUser,
                                  google: FakeOAuthProvider(gate: gate))
        let running = try await signedIn(fixture); defer { running.cancel() }

        let deleting = Task { await fixture.model.delete() }
        await gate.waitUntilBlocked()
        fixture.session.signOut()   // the sheet is still up; the session goes
        await yieldUntil { fixture.status.pending != nil }
        _ = fixture.status.consume()   // the sign-out's own announcement, not this delete's
        #expect(fixture.session.currentUid == nil, "the precondition is a confirm with no account left to name")
        await gate.release()
        await deleting.value
        await yieldExpectingNothing()

        #expect(fixture.transport.sent.contains { $0.method == "DELETE" } == false,
                "a DELETE went out for an account nobody could name")
        #expect(fixture.wipes.count == 0, "an unattributed cleanup wiped the device")
        #expect(fixture.status.pending == nil, "a .deleted was posted for nobody")
        #expect(fixture.model.state == .failedUnknown)
        #expect(DeleteAccountViewModel.messageKey(for: fixture.model.state)
                == "profile_delete_account_error_unknown")
        // CF-A-60: the sign-out already dismissed this screen, so the refusal is ALSO handed to
        // the sign-in wall's existing banner, in the same words.
        #expect(fixture.session.consumeFailureNotice() == String(localized: "profile_delete_account_error_unknown"),
                "the refusal's banner went with the screen the sign-out dismissed")

        // The latch: the departed account's own verdict still reaches the wipe, which an
        // unattributed latch taken above would have swallowed forever.
        #expect(fixture.session.handle(.deleted, for: googleUser.uid),
                "the refused confirm latched the deletion of an account it would not delete")
        await yieldUntil { fixture.wipes.count > 0 }
        #expect(fixture.wipes.count == 1)
    }

    // MARK: - CF-A-53: the detached cleanup re-checks who holds the device

    private static let meBJSON = #"{"uid":"uid-b","email":"b@fitrah.test","status":"active","role":"user"}"#
    private static let accountB = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true,
                                           providerIDs: ["password"])

    /// What the three takeover tests share: a session with a parkable sync and auth, one spy store,
    /// and both wipes as spies. `/me` answers A, then B.
    private struct Takeover {
        let session: AccountSession
        let base: FakeAuthClient
        let auth: ParkedCurrentUserAuth
        let sync: ParkedUnbindSync
        let store: AccountSessionTests.SpyStore
        let wipes: WipeSpy
        let marker: InMemoryDeletionMarker
        let status: AccountStatusCenter
    }

    private func makeTakeover(scopedDeleteFails: Bool = false, me: [String]? = nil) -> Takeover {
        struct StoreFull: Error {}
        let base = FakeAuthClient(state: .signedOut)
        let auth = ParkedCurrentUserAuth(base)
        let sync = ParkedUnbindSync()
        let store = AccountSessionTests.SpyStore(requestCount: { 0 })
        let wipes = WipeSpy()
        let marker = InMemoryDeletionMarker()
        let status = AccountStatusCenter()
        let transport = ScriptedTransport((me ?? [Self.meJSON, Self.meBJSON]).map { .json(200, $0) })
        let session = AccountSession(
            auth: auth,
            account: AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1")),
            stores: [store], status: status, sleep: { _ in },
            // `LocalAccountWiper.wipe(unlessTakenOver:)`'s shape: its awaits, the takeover check, then the deletes.
            wipe: { [wipes] takenOver in
                wipes.record()
                await wipes.beforeDeletes?()
                if takenOver() { return CancellationError() }
                wipes.deviceDeletes += 1
                await wipes.duringWipe?()
                return nil
            },
            wipeRows: { [wipes] uid in wipes.scopedUids.append(uid); return scopedDeleteFails ? StoreFull() : nil },
            marker: marker, sync: sync)
        return Takeover(session: session, base: base, auth: auth, sync: sync, store: store, wipes: wipes,
                        marker: marker, status: status)
    }

    /// A leaves, B arrives and `start()` observes it — a sequence, never a race.
    private func replaceAWithB(_ takeover: Takeover) async throws {
        takeover.session.signOut()
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { takeover.session.state.me?.uid == Self.accountB.uid }
    }

    /// CF-A-53, the reviewer's trace. The launch path (`resumePendingDeletion`) asks who holds the
    /// device three ways; this live path does the same irreversible work and asked nobody. A's
    /// verdict is admitted and the cleanup parks behind a slow pull at `unbindSync`; the user taps
    /// the terminal alert's OK (a sign-out); B signs in, which clears the latch and lets B bind and
    /// pull; A's cleanup RESUMES — and wiped B's device, re-scoped B's stores to `""`, signed B
    /// out, and on the self-delete latch (`selfDelete`) asked Firebase to delete B's CREDENTIAL.
    ///
    /// A's debt is still owed and still payable: by uid, which cannot touch B. `scopedDeleteFails`
    /// is that delete reporting an error, which keeps the durable marker like every other wipe.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aCleanupThatResumesAfterAnotherAccountTookOverPaysByUidAndLeavesThemAlone(
        scopedDeleteFails: Bool, selfDelete: Bool
    ) async throws {
        let takeover = makeTakeover(scopedDeleteFails: scopedDeleteFails)
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        takeover.sync.parkNextUnbind()
        let cleanup = session.handleDeletion(deletingFirebaseUser: selfDelete, for: FakeAuthClient.defaultUser.uid)
        await yieldUntil { takeover.sync.isParked }
        try await replaceAWithB(takeover)
        // WAIT for the sign-out's own announcement before consuming it (Cubic): `post` hops through
        // an unstructured main-actor Task, so consuming early lets it land AFTERWARDS and fail the
        // final `pending == nil` assertion for no reason.
        await yieldUntil { takeover.status.pending != nil }
        _ = takeover.status.consume()

        takeover.sync.release()
        await cleanup.value

        #expect(takeover.wipes.count == 0, "A's cleanup wiped a device B had taken over")
        #expect(takeover.wipes.scopedUids == [FakeAuthClient.defaultUser.uid], "A's debt was not paid by uid")
        #expect(session.state.me?.uid == Self.accountB.uid, "A's cleanup signed B out")
        #expect(await takeover.base.currentUser()?.uid == Self.accountB.uid)
        #expect(takeover.base.operations.contains(.deleteUser) == false, "A's cleanup deleted B's Firebase credential")
        #expect(takeover.store.currentUserId == Self.accountB.uid, "B's stores were re-scoped to the guest")
        #expect(takeover.status.pending == nil, "an unattributed .deleted was posted under B — it re-enters handle and wipes B")
        #expect(takeover.marker.pendingUids == (scopedDeleteFails ? [FakeAuthClient.defaultUser.uid] : []))
    }

    /// …and the takeover that lands DURING the device wipe, which no check before it can see. The
    /// wipe cannot be undone, but everything after it still belongs to whoever holds the device
    /// now: no sign-out, no `.deleted`, and the stores the wiper re-scoped to `""` go back to B.
    @Test func anAccountThatArrivesDuringTheWipeIsNotSignedOutByIt() async throws {
        let takeover = makeTakeover()
        takeover.wipes.duringWipe = {
            try? await replaceAWithB(takeover)
            takeover.store.currentUserId = ""   // `LocalAccountWiper.wipe()`'s own last word
        }
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        await session.handleDeletion(deletingFirebaseUser: true, for: FakeAuthClient.defaultUser.uid).value

        #expect(takeover.wipes.count == 1, "the precondition is that the device wipe was already running")
        #expect(takeover.base.operations.contains(.deleteUser) == false, "A's cleanup deleted B's Firebase credential")
        #expect(session.state.me?.uid == Self.accountB.uid, "A's cleanup signed B out")
        #expect(takeover.store.currentUserId == Self.accountB.uid, "B was left rendering the guest's scope")
        #expect(takeover.status.pending?.event != .deleted, "an unattributed .deleted was posted under B")
        #expect(takeover.marker.pendingUids.isEmpty, "the device wipe succeeded and its marker survived")
    }

    /// CF-A-55 (c): …and the one that lands inside the wiper's OWN awaits (the offline teardown),
    /// past `performDeletion`'s last check and before the deletes. B has bound and pulled by then,
    /// so the device-wide delete took B's rows, cursors and binding. The wiper is handed the check
    /// and asks it with no await before its deletes; taken over, the debt is paid by uid exactly
    /// as it is when the takeover precedes the wipe. `bLeftAgain`: B came AND went in that window,
    /// so only `lastKnownUid` still says so — B's rows are kept by a sign-out and are still there.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func anAccountThatArrivesInsideTheWipersOwnAwaitsIsNeverDeviceWiped(
        scopedDeleteFails: Bool, bLeftAgain: Bool
    ) async throws {
        let takeover = makeTakeover(scopedDeleteFails: scopedDeleteFails)
        let session = takeover.session
        takeover.wipes.beforeDeletes = {
            try? await replaceAWithB(takeover)
            if bLeftAgain { session.signOut() }
        }
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        await session.handleDeletion(deletingFirebaseUser: true, for: FakeAuthClient.defaultUser.uid).value

        #expect(takeover.wipes.count == 1, "the precondition is that the wipe was entered: nobody had arrived before it")
        #expect(takeover.wipes.deviceDeletes == 0, "the device-wide deletes ran over an account that arrived during the wipe's awaits")
        #expect(takeover.wipes.scopedUids == [FakeAuthClient.defaultUser.uid], "A's debt was not paid by uid")
        #expect(takeover.marker.pendingUids == (scopedDeleteFails ? [FakeAuthClient.defaultUser.uid] : []))
        #expect(takeover.base.operations.contains(.deleteUser) == false, "A's cleanup deleted B's Firebase credential")
        #expect(takeover.status.pending?.event != .deleted, "a .deleted was posted under B")
        if !bLeftAgain {
            #expect(session.state.me?.uid == Self.accountB.uid, "A's cleanup signed B out")
            #expect(takeover.store.currentUserId == Self.accountB.uid, "B was left rendering the guest's scope")
        }
    }

    /// Round 2 / P1: the LAUNCH wipe has the same two awaits and handed the wiper `false`.
    /// `start()` runs from `RootView`'s `.task` with the UI live: the marker names A, A was the
    /// last holder and nobody is signed in, so the device wipe is entered — and B signs in through
    /// `SignInViewModel.land()` inside the offline teardown. The seed latches B, `/me` loads, the
    /// latch is nil so sync BINDS and pulls; resumed blind, the wiper took B's rows, cursors and
    /// binding. It only ever DOWNGRADES: taken over, A's debt is paid by uid.
    /// `aCameBack` is the control: A signing back in is positive evidence, never a takeover.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func anAccountThatLandsInsideTheLaunchWipesOwnAwaitsIsNeverDeviceWiped(
        scopedDeleteFails: Bool, aCameBack: Bool
    ) async throws {
        let uidA = FakeAuthClient.defaultUser.uid
        let takeover = makeTakeover(scopedDeleteFails: scopedDeleteFails, me: [aCameBack ? Self.meJSON : Self.meBJSON])
        takeover.marker.pendingUids = [uidA]
        takeover.marker.lastSignedInUid = uidA
        takeover.wipes.beforeDeletes = {
            if !aCameBack { takeover.base.user = Self.accountB }
            _ = try? await takeover.base.signIn(email: "x@b.test", password: "p")
            await takeover.session.refresh()   // `SignInViewModel.land()`: `start()` is parked in this wipe
        }

        await takeover.session.resumePendingDeletion()

        #expect(takeover.wipes.count == 1, "the precondition is that the launch wipe was entered")
        #expect(takeover.session.state.me?.uid == (aCameBack ? uidA : Self.accountB.uid), "the precondition is a landed account")
        #expect(takeover.wipes.deviceDeletes == (aCameBack ? 1 : 0))
        #expect(takeover.wipes.scopedUids == (aCameBack ? [] : [uidA]))
        #expect(takeover.marker.pendingUids == (scopedDeleteFails ? [uidA] : []))
        if !aCameBack { #expect(takeover.marker.lastSignedInUid == Self.accountB.uid, "paying A's debt forgot who holds the device now") }
    }

    /// CF-A-55 (a): the front door's refusal pays the named account's debt by uid, and it used to
    /// return with nothing durable written — so a delete that failed, or a process killed inside
    /// it, was never retried. Marker BEFORE the work, like every other debt here; redeemed on
    /// success. CF-A-52: a debt already recorded for somebody else is never evicted, this one is
    /// recorded beside it, and paying this one does not clear theirs.
    @Test(arguments: [(nil, false), (nil, true), ("uid-other", false), ("uid-other", true)] as [(String?, Bool)])
    func aRefusedDeletionRecordsItsDebtBeforeTheScopedDeleteRuns(alreadyOwed: String?, scopedDeleteFails: Bool) async throws {
        struct StoreFull: Error {}
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = Set([alreadyOwed].compactMap { $0 })
        let wipes = WipeSpy()
        var markerDuringTheDelete: Set<String>?
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: FakeAuthClient(state: .signedOut), account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil },
                                     wipeRows: { [wipes] uid in
                                         wipes.scopedUids.append(uid)
                                         markerDuringTheDelete = marker.pendingUids
                                         return scopedDeleteFails ? StoreFull() : nil
                                     },
                                     marker: marker)

        await session.handleDeletion(for: "uid-gone").value

        #expect(wipes.scopedUids == ["uid-gone"], "the precondition is the refusal arm's scoped delete")
        #expect(wipes.count == 0)
        let owed = Set([alreadyOwed].compactMap { $0 })
        #expect(markerDuringTheDelete == owed.union(["uid-gone"]), "a kill inside the delete leaves no debt on record")
        #expect(marker.pendingUids == owed.union(scopedDeleteFails ? ["uid-gone"] : []),
                "a debt already on record for somebody else evicted this one, or was cleared by it")
    }

    /// …and never for an EMPTY uid (Stage 7 fix 2 / M2): the marker's getter reports `""` as
    /// pending, and marker-before-work would otherwise leave one behind a kill inside the delete.
    @Test func aRefusedDeletionThatNamesNobodyWritesNoMarker() async throws {
        let marker = InMemoryDeletionMarker()
        var markerDuringTheDelete: Set<String>?
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: FakeAuthClient(state: .signedOut), account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in }, wipe: { _ in nil },
                                     wipeRows: { _ in markerDuringTheDelete = marker.pendingUids; return nil },
                                     marker: marker)

        await session.handleDeletion(for: "").value

        #expect(markerDuringTheDelete == [], "an empty uid was stored as a pending deletion")
    }

    /// …and the one that lands during the Firebase delete — the self-delete path's last await. A's
    /// credential is gone by then, correctly; what must not follow is `dropSession()` under B.
    @Test func anAccountThatArrivesDuringTheFirebaseDeleteIsNotSignedOutByIt() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        takeover.auth.parkNextDeleteUser()
        let cleanup = session.handleDeletion(deletingFirebaseUser: true)
        await yieldUntil { takeover.auth.isParked }
        #expect(takeover.base.operations == [.deleteUser], "the precondition is that A's own credential was deleted")
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { session.state.me?.uid == Self.accountB.uid }

        takeover.auth.release()
        await cleanup.value

        #expect(session.state.me?.uid == Self.accountB.uid, "A's cleanup signed B out")
        #expect(await takeover.base.currentUser()?.uid == Self.accountB.uid)
        #expect(takeover.status.pending?.event != .deleted, "a .deleted was posted under B")
        #expect(takeover.marker.pendingUids.isEmpty, "the device wipe succeeded and its marker survived")
    }

    /// Round 2 / I2: the takeover the SESSION has not been told about. Firebase already holds B,
    /// but `start()` has not drained it and no seed ran, so `user` and `lastKnownUid` still say A
    /// — and `FirebaseAuthClient.deleteUser()` deletes whoever Firebase holds. Firebase is asked.
    @Test func anAccountOnlyFirebaseKnowsAboutStillCountsAsATakeover() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        takeover.sync.parkNextUnbind()
        let cleanup = session.handleDeletion(deletingFirebaseUser: true)
        await yieldUntil { takeover.sync.isParked }
        running.cancel()   // the session hears nothing from here on
        try takeover.base.signOut()
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        #expect(session.user?.uid == FakeAuthClient.defaultUser.uid, "the precondition is a session that still says A")

        takeover.sync.release()
        await cleanup.value

        #expect(takeover.wipes.count == 0, "the device was wiped while Firebase held somebody else")
        #expect(takeover.base.operations.contains(.deleteUser) == false, "B's Firebase credential was deleted")
        #expect(await takeover.base.currentUser()?.uid == Self.accountB.uid)
        #expect(takeover.wipes.scopedUids == [FakeAuthClient.defaultUser.uid])
    }

    /// CF-A-55 (e): the check-then-act gap INSIDE the Firebase delete. `takenOver()` read A from
    /// Firebase, then B arrived (unobserved by the session) before the delete ran — and a delete
    /// that names nobody deletes whoever Firebase holds by then: B's credential. It now names A,
    /// and the real client compares with no suspension before `User.delete()`.
    @Test func theFirebaseDeleteNamesTheAccountItIsForAndSparesAnyOther() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }
        running.cancel()   // the session hears nothing from here on
        // The check right after the wipe is the one guarding the delete: it answers A, then parks.
        takeover.wipes.duringWipe = { [auth = takeover.auth] in auth.parkNextCurrentUser() }

        let cleanup = session.handleDeletion(deletingFirebaseUser: true, for: FakeAuthClient.defaultUser.uid)
        await yieldUntil { takeover.auth.isParked }
        try takeover.base.signOut()
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        takeover.auth.release()
        await cleanup.value

        #expect(takeover.base.operations.contains(.deleteUser) == false, "B's Firebase credential was deleted")
        #expect(await takeover.base.currentUser()?.uid == Self.accountB.uid)
    }

    /// Patch round P1: the verdict's account is the one the request was ISSUED for. The server
    /// disables the child before it answers, so Firebase can sign the child out and B can sign in
    /// before a slow 422 lands. Read at processing time, that named B: B's credential deleted, B
    /// signed out, B shown the under-13 screen and forgotten as the device's holder.
    @Test func aLateAgeVerdictForTheChildDoesNothingToTheAccountThatArrived() async throws {
        let marker = InMemoryDeletionMarker()
        let fixture = makeFixture(delete: .json(200, Self.meBJSON), marker: marker)
        let running = try await signedIn(fixture); defer { running.cancel() }
        let issuedFor = fixture.session.currentUid   // the child, when the request went out
        try fixture.auth.signOut()                   // the refused refresh signs the child out
        fixture.auth.user = Self.accountB
        _ = try await fixture.auth.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { fixture.session.state.me?.uid == Self.accountB.uid }

        await fixture.session.terminateAgeIneligible(for: issuedFor)

        #expect(fixture.auth.operations.contains(.deleteUser) == false, "B's Firebase credential was deleted")
        #expect(fixture.session.user?.uid == Self.accountB.uid, "B was signed out by the child's verdict")
        #expect(!fixture.session.isAgeIneligible, "B was shown the child's under-13 screen")
        #expect(marker.lastSignedInUid == Self.accountB.uid, "B was forgotten as the device's holder")
    }

    /// …and B arriving INSIDE the teardown's Firebase delete: the child's credential is gone
    /// (correctly), but the drop, the screen and the announcement after it are no longer the child's.
    @Test func anAccountArrivingDuringTheAgeTeardownIsNotSignedOutByIt() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        takeover.auth.parkNextDeleteUser()
        let teardown = Task { await session.terminateAgeIneligible(for: FakeAuthClient.defaultUser.uid) }
        await yieldUntil { takeover.auth.isParked }
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { session.state.me?.uid == Self.accountB.uid }
        takeover.auth.release()
        await teardown.value

        #expect(session.state.me?.uid == Self.accountB.uid, "the child's teardown signed B out")
        #expect(!session.isAgeIneligible, "B was left under the child's under-13 screen")
    }

    /// The direction the fix could be wrong in: the child's OWN credential must still go.
    @Test func theAgeIneligibleTeardownStillDeletesTheChildsOwnCredential() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }

        await fixture.session.terminateAgeIneligible(for: FakeAuthClient.defaultUser.uid)

        #expect(fixture.auth.operations == [.deleteUser])
    }

    /// Round 2 / I1: A's completion announcement, consumed after B became current. `post` hops
    /// through a main-actor task, so B can be installed between the post and `RootView` reading it.
    @Test func aCompletionAnnouncementConsumedUnderTheNextAccountIsRefused() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }
        await session.handleDeletion(for: FakeAuthClient.defaultUser.uid).value
        takeover.base.user = Self.accountB
        _ = try await takeover.base.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { session.state.me?.uid == Self.accountB.uid }
        await yieldUntil { takeover.status.pending?.event == .deleted }

        let signal = try #require(takeover.status.consume())
        var alert: AccountStatusAlert?
        RootView.route(signal, session: session, alert: &alert)
        await yieldExpectingNothing()

        #expect(alert == nil, "B was told their account was deleted")
        #expect(takeover.wipes.count == 1, "A's announcement took a fresh latch for B and wiped them")
        #expect(session.state.me?.uid == Self.accountB.uid)
    }

    /// CF-A-55 (b), the consumer's half: a stale verdict for a replaced account is held BESIDE the
    /// departed account's own, and refusing the stale one must not stop the real one routing —
    /// its terminal alert is what the single slot used to lose.
    @Test func aStaleVerdictRefusedFirstDoesNotStopTheRealOneRouting() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }
        takeover.status.post(.deleted, for: "uid-replaced-long-ago")
        takeover.status.post(.deleted, for: FakeAuthClient.defaultUser.uid)
        await yieldUntil { takeover.status.pending != nil }
        await yieldExpectingNothing(20)

        var alert: AccountStatusAlert?
        RootView.routeAll(from: takeover.status, session: session, alert: &alert)

        #expect(alert == AccountStatusAlert(.deleted), "the departed account never saw its terminal alert")
        #expect(takeover.status.pending == nil)
        await yieldUntil { takeover.wipes.count > 0 }
        #expect(takeover.wipes.count == 1)
    }

    /// Round 2 / C1, the front door. The view model's DELETE runs in an unstructured task that
    /// outlives the screen: A confirms, backs out and signs out; B signs in; A's 204 lands — and
    /// `handleDeletion(deletingFirebaseUser: true)`, which named nobody, took a FRESH latch for
    /// whoever was current. Every takeover check then agreed the device was B's own to wipe.
    /// The 204 names the account it was asked for, and `handleDeletion` refuses a name that is not
    /// this session's — paying that account's debt by uid instead.
    @Test func aDeleteThatLandsAfterAnotherAccountSignedInNeverTouchesThem() async throws {
        let parker = ParkedUnbindSync()   // reused as a plain gate: its `unbind()` is "park once"
        let base = FakeAuthClient(state: .signedOut)
        let wipes = WipeSpy()
        let transport = ScriptedTransport([.json(200, Self.meJSON), .json(204, ""), .json(200, Self.meBJSON)],
                                          park: { index in if index == 2 { await parker.unbind() } })
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: base, account: account, stores: [], status: AccountStatusCenter(),
                                     sleep: { _ in }, wipe: { [wipes] _ in wipes.record(); return nil },
                                     wipeRows: { [wipes] uid in wipes.scopedUids.append(uid); return nil })
        let model = DeleteAccountViewModel(account: account, session: session, auth: base,
                                           google: FakeOAuthProvider(), apple: FakeOAuthProvider(isAvailable: false))
        model.password = "hunter2"
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        parker.parkNextUnbind()
        let deleting = Task { await model.delete() }
        await yieldUntil { parker.isParked }
        session.signOut()
        base.user = Self.accountB
        _ = try await base.signIn(email: "b@fitrah.test", password: "p")
        await yieldUntil { session.state.me?.uid == Self.accountB.uid }

        parker.release()
        await deleting.value
        await yieldExpectingNothing(500)

        #expect(wipes.scopedUids == [FakeAuthClient.defaultUser.uid], "A's debt was not paid by uid")
        #expect(wipes.count == 0, "A's 204 wiped B's device")
        #expect(base.operations.contains(.deleteUser) == false, "A's 204 deleted B's Firebase credential")
        #expect(session.state.me?.uid == Self.accountB.uid, "A's 204 signed B out")
    }

    // MARK: - Stage 5 / C1.2 + C2.2: the durable marker

    /// A cleanup interrupted by process death — or refused by a full store — is owed to this device
    /// forever otherwise: the server has revoked and deleted the Firebase user, so the next `/me`
    /// answers a bare 401 and nothing can reach `handleDeletion()` again.
    ///
    /// Round 3 / item 1: this used to set a marker and NOTHING else, and expect the device wipe —
    /// which encoded the old rule, "wipe the device unless something forbids it". The rule is now
    /// the inverse: the DEVICE wipe runs only on POSITIVE evidence that the pending account is the
    /// one holding the device. So this is the positive control for both shapes of that evidence:
    /// the account is still signed in (`true`), or nobody is and the durable record names it.
    @Test(arguments: [false, true])
    func aPendingMarkerMakesTheNextLaunchWipe(theAccountIsStillSignedIn: Bool) async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["fake-uid"]
        if !theAccountIsStillSignedIn { marker.lastSignedInUid = "fake-uid" }
        let wipes = WipeSpy()
        let auth = FakeAuthClient(state: theAccountIsStillSignedIn ? .signedIn(FakeAuthClient.defaultUser) : .signedOut)
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil }, marker: marker)

        await session.resumePendingDeletion()

        #expect(wipes.count == 1)
        #expect(marker.pendingUids.isEmpty, "the marker survived a wipe that succeeded")
    }

    /// Stage 7 fix 2 / M2. The marker carries a uid and nothing read it: a wipe that failed for
    /// account A left it set, and the next launch wiped the device even though account B had since
    /// signed in on it. The DEVICE wipe is redeemed only for the account it names. Review I3: for a
    /// different signed-in uid the debt is paid by uid instead (A's rows carry A's `userId`). The
    /// scoped delete is a SPY here — the default refuses, so that a session built without one can
    /// never "redeem" a debt by deleting nothing — and what is pinned is that it was asked for the
    /// marker's account and the device wipe was not; `LocalAccountWiperTests` pins which rows go.
    @Test func aPendingMarkerForAnotherAccountIsClearedNotWiped() async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["someone-elses-uid"]
        let wipes = WipeSpy()
        let auth = FakeAuthClient(state: .signedIn(FakeAuthClient.defaultUser))
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let asked = Mutex<[String]>([])
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil },
                                     wipeRows: { uid in asked.withLock { $0.append(uid) }; return nil },
                                     marker: marker)

        await session.resumePendingDeletion()

        #expect(asked.withLock { $0 } == ["someone-elses-uid"], "the departed account's rows were never asked for")
        #expect(wipes.count == 0, "another account's pending wipe erased this account's library")
        #expect(marker.pendingUids.isEmpty, "the stale marker survived and will wipe on the next launch too")
    }

    /// Task 34 / CF-A-44's positive control, and it is not optional. The refusing half — nobody
    /// signed in, and the durable record names somebody ELSE, so the device wipe must not run — is
    /// `LocalAccountWiperTests.aMarkerOwedToAnAccountThatNoLongerHoldsTheDeviceDeletesOnlyThat
    /// AccountsRows` (its `false` case), against real rows. A guard that refused every
    /// nil-current-user redemption would pass that while making the durable marker useless — an
    /// interrupted wipe would then be owed to the device forever, which is the exact failure the
    /// marker was introduced to prevent. Same marker, one field different.
    @Test func aPendingMarkerIsStillRedeemedForTheAccountThatLastHeldTheDevice() async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        marker.lastSignedInUid = "uid-a"     // nobody else has used this device
        let wipes = WipeSpy()
        let auth = FakeAuthClient(state: .signedOut)
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil }, marker: marker)

        await session.resumePendingDeletion()

        #expect(wipes.count == 1, "the deleted account's own interrupted wipe was refused")
        #expect(marker.pendingUids.isEmpty)
        // Review I2: the wiper's own standard (its prefix sweep) is that no record of the deleted
        // account's uid outlives the wipe, and this key is outside that sweep.
        #expect(marker.lastSignedInUid == nil, "the deleted account's uid survived its own wipe")
    }

    /// Round 2 / item 3: a session built WITHOUT a scoped delete must not fail open. The default
    /// used to answer nil — "deleted, no error" having deleted nothing — so any construction that
    /// forgot to pass one redeemed an irreversible debt. It refuses instead, and the marker stays.
    @Test func aSessionBuiltWithoutAScopedDeleteKeepsTheMarkerRatherThanPretending() async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        marker.lastSignedInUid = "uid-b"
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: FakeAuthClient(state: .signedOut), account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in }, wipe: { _ in nil }, marker: marker)

        await session.resumePendingDeletion()

        #expect(marker.pendingUids == ["uid-a"], "a debt was marked paid by a delete that was never wired")
    }

    /// Round 2 / item 6: WHO holds the device is the live session first and the durable record only
    /// when there is none — and nothing let the two disagree, so `lastSignedInUid ?? signedIn`
    /// passed the suite. They disagree for real: B signed in under a build that predates the key,
    /// so the record still names A, which is also the pending account. Read in the wrong order the
    /// holder "is" A, the marker matches, and the DEVICE wipe runs against a live, signed-in B.
    @Test func theLiveSessionOutranksTheDurableRecordOfWhoHoldsTheDevice() async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        marker.lastSignedInUid = "uid-a"
        let wipes = WipeSpy()
        let asked = Mutex<[String]>([])
        let holder = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: FakeAuthClient(state: .signedIn(holder)), account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil },
                                     wipeRows: { uid in asked.withLock { $0.append(uid) }; return nil },
                                     marker: marker)

        await session.resumePendingDeletion()

        #expect(wipes.count == 0, "the device-wide wipe ran against the account that is signed in right now")
        #expect(asked.withLock { $0 } == ["uid-a"])
        #expect(marker.pendingUids.isEmpty)
    }

    /// Review I3's other half: the scoped delete is a wipe like any other, and one that reported an
    /// error KEEPS the marker — dropping it there is the same stranding by another route. Both
    /// mismatch shapes (B signed in now; B signed out), and the uid it was asked for is A's.
    @Test(arguments: [false, true])
    func aScopedDeleteThatFailsKeepsTheMarkerSoTheNextLaunchTriesAgain(holderIsSignedIn: Bool) async throws {
        struct StoreFull: Error {}
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        marker.lastSignedInUid = "uid-b"
        let wipes = WipeSpy()
        let asked = Mutex<[String]>([])
        let holder = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        let auth = FakeAuthClient(state: holderIsSignedIn ? .signedIn(holder) : .signedOut)
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil },
                                     wipeRows: { uid in asked.withLock { $0.append(uid) }; return StoreFull() },
                                     marker: marker)

        await session.resumePendingDeletion()

        #expect(asked.withLock { $0 } == ["uid-a"], "the scoped delete was not asked for the account the marker names")
        #expect(wipes.count == 0)
        #expect(marker.pendingUids == ["uid-a"], "A's rows are still on disk and nothing will come back for them")
    }

    /// Review I1: the WRITE side. Every test above seeds `lastSignedInUid` by hand, so deleting the
    /// one production line that writes it (`fetch`'s write after `/me` succeeds, CF-A-51) restored
    /// the original bug — a marker owed to A wiping the device B has used since — with the whole
    /// suite green. Two sessions on ONE marker, which is what two launches are.
    @Test func theAccountThatHeldTheDeviceIsRecordedByItsOwnMeNotByTheTest() async throws {
        let marker = InMemoryDeletionMarker()
        let holder = AuthUser(uid: "uid-b", email: "b@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        let first = makeFixture(delete: .json(204, ""), user: holder, marker: marker)
        let running = try await signedIn(first)
        try first.auth.signOut()
        await yieldUntil { first.session.state == .signedOut }
        running.cancel()

        // The next launch: A's failed wipe is still owed, and nobody is signed in.
        marker.pendingUids = ["uid-a"]
        let wipes = WipeSpy()
        let asked = Mutex<[String]>([])
        let second = AccountSession(
            auth: FakeAuthClient(state: .signedOut),
            account: AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1")),
            stores: [], status: AccountStatusCenter(), sleep: { _ in },
            wipe: { [wipes] _ in wipes.record(); return nil },
            wipeRows: { uid in asked.withLock { $0.append(uid) }; return nil }, marker: marker)
        await second.resumePendingDeletion()

        #expect(wipes.count == 0, "a wipe owed to A erased the device B has used since")
        #expect(asked.withLock { $0 } == ["uid-a"], "A's debt was dropped instead of paid by uid")
        #expect(marker.pendingUids.isEmpty)
    }

    /// CF-A-51: a session whose `/me` answers `me`, on a device whose durable holder is already
    /// `uid-previous`. The three tests below are the write side's whole contract.
    private func makeSessionAnswering(_ me: HTTPResponse, marker: InMemoryDeletionMarker)
        -> (session: AccountSession, auth: FakeAuthClient, status: AccountStatusCenter) {
        let auth = FakeAuthClient(state: .signedOut)
        let status = AccountStatusCenter()
        let account = AccountClient(transport: ScriptedTransport([me]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [], status: status,
                                     sleep: { _ in }, wipe: { _ in nil }, marker: marker)
        return (session, auth, status)
    }

    /// CF-A-51: a Firebase sign-in is not proof that the account holds the device. Written at
    /// sign-in, a blocked account became the holder, and the PREVIOUS holder's pending device wipe
    /// was downgraded to a row-only delete — its search history, caches, offline files and device
    /// id never swept. The record moves only on a `/me` that SUCCEEDED for that account.
    @Test func aBlockedSignInDoesNotBecomeTheDevicesHolder() async throws {
        let marker = InMemoryDeletionMarker()
        marker.lastSignedInUid = "uid-previous"
        let (session, auth, status) = makeSessionAnswering(.json(403, #"{"code":"ACCOUNT_BLOCKED"}"#), marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { status.pending != nil }   // the block's own sign-out announcement

        #expect(session.state == .signedOut, "the precondition is that the block dropped the session")
        #expect(marker.lastSignedInUid == "uid-previous", "a blocked sign-in was recorded as the device's holder")
    }

    /// …and a `/me` that FAILED for any other reason is no proof either.
    @Test func aSignInWhoseMeFailsDoesNotBecomeTheDevicesHolder() async throws {
        let marker = InMemoryDeletionMarker()
        marker.lastSignedInUid = "uid-previous"
        let (session, auth, _) = makeSessionAnswering(.json(500, "{}"), marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { if case .failed = session.state { true } else { false } }

        #expect(marker.lastSignedInUid == "uid-previous", "a sign-in whose /me failed was recorded as the device's holder")
    }

    /// The positive control: the ONE writer. A `/me` that succeeded is the proof.
    @Test func aSuccessfulMeMakesTheAccountTheDevicesHolder() async throws {
        let marker = InMemoryDeletionMarker()
        marker.lastSignedInUid = "uid-previous"
        let (session, auth, _) = makeSessionAnswering(.json(200, Self.meJSON), marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        #expect(marker.lastSignedInUid == FakeAuthClient.defaultUser.uid, "a successful /me did not record the account as the device's holder")
    }

    /// …and the production conformer's half of it, which nothing touched: the key, the read from a
    /// SECOND instance (what a relaunch is), and the clear. An isolated suite, never `.standard`.
    @Test func theLastSignedInUidRoundTripsThroughUserDefaults() {
        let suiteName = "DeleteAccountTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        UserDefaultsDeletionMarker(defaults: defaults).lastSignedInUid = "uid-b"
        #expect(UserDefaultsDeletionMarker(defaults: defaults).lastSignedInUid == "uid-b")
        #expect(defaults.string(forKey: UserDefaultsDeletionMarker.lastSignedInKey) == "uid-b")
        #expect(UserDefaultsDeletionMarker(defaults: defaults).pendingUids.isEmpty, "the two keys are one key")

        UserDefaultsDeletionMarker(defaults: defaults).lastSignedInUid = nil
        #expect(UserDefaultsDeletionMarker(defaults: defaults).lastSignedInUid == nil)
        #expect(defaults.object(forKey: UserDefaultsDeletionMarker.lastSignedInKey) == nil)
    }

    /// Review I2, on the in-process path: a redeemed deletion forgets ITS OWN uid and nobody
    /// else's. `true` is an account that signed in while the wipe was running — `start()` has
    /// already written them as the device's holder, and erasing that would let the next stale
    /// marker fall through the nil arm and wipe their library.
    ///
    /// Round 2 / item 2: …and was then deleted too, so the MARKER is theirs by the time this wipe
    /// completes. The completion used to read `pendingUid` live, so the first account's wipe
    /// cleared the second account's debt — and compared `lastSignedInUid` against it as well.
    @Test(arguments: [false, true])
    func aRedeemedDeletionForgetsItsOwnUidAndNobodyElses(someoneElseArrivedMidWipe: Bool) async throws {
        let marker = InMemoryDeletionMarker()
        let auth = FakeAuthClient(state: .signedOut)
        let account = AccountClient(transport: ScriptedTransport([.json(200, Self.meJSON)]), baseURL: Self.base,
                                    deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [], status: AccountStatusCenter(),
                                     sleep: { _ in },
                                     wipe: { _ in
                                         if someoneElseArrivedMidWipe {
                                             marker.lastSignedInUid = "uid-b"
                                             marker.pendingUids = ["uid-b"]
                                         }
                                         return nil
                                     },
                                     marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }
        #expect(marker.lastSignedInUid == "fake-uid")

        await session.handleDeletion(deletingFirebaseUser: false).value

        #expect(marker.pendingUids == (someoneElseArrivedMidWipe ? ["uid-b"] : []))
        #expect(marker.lastSignedInUid == (someoneElseArrivedMidWipe ? "uid-b" : nil))
    }

    /// Round 3 / item 1, the trace that made the inversion necessary. A's wipe failed (marker = A);
    /// B used the device and signed out (rows kept, by design); an under-13 X signed in and was
    /// torn down, which forgets X as the holder — so the relaunch finds a pending A, nobody signed
    /// in and NO holder on record. "No holder" used to fall through to the DEVICE wipe, which took
    /// B's retained library, the guest's and the downloads for A's debt. It is not evidence that A
    /// holds the device, so A's debt is paid by uid like every other mismatch.
    @Test func aDebtWithNoHolderOnRecordIsPaidByUidNeverByWipingTheDevice() async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        let child = AuthUser(uid: "uid-x", email: "x@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        let first = makeFixture(delete: .json(204, ""), user: child, marker: marker)
        let running = try await signedIn(first)
        await first.session.terminateAgeIneligible(for: child.uid)
        running.cancel()
        #expect(marker.lastSignedInUid == nil, "the precondition is that the teardown left no holder on record")

        let wipes = WipeSpy()
        let asked = Mutex<[String]>([])
        let relaunched = AccountSession(
            auth: FakeAuthClient(state: .signedOut),
            account: AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1")),
            stores: [], status: AccountStatusCenter(), sleep: { _ in },
            wipe: { [wipes] _ in wipes.record(); return nil },
            wipeRows: { uid in asked.withLock { $0.append(uid) }; return nil }, marker: marker)
        await relaunched.resumePendingDeletion()

        #expect(wipes.count == 0, "a debt owed to A wiped a device A is not known to hold")
        #expect(asked.withLock { $0 } == ["uid-a"])
        #expect(marker.pendingUids.isEmpty)
    }

    /// Round 3 / item 3: Firebase can force-sign the child out — and `start()` can drain that
    /// `.signedOut` — BEFORE the 422 is processed, so `user` is already nil when the teardown runs
    /// and there was nothing to compare the record against: the child's uid stayed on disk.
    /// `lastKnownUid` survives exactly that sign-out, by design.
    @Test func theAgeIneligibleTeardownForgetsTheChildEvenAfterFirebaseSignedThemOutFirst() async throws {
        let marker = InMemoryDeletionMarker()
        let fixture = makeFixture(delete: .json(204, ""), marker: marker)
        let running = try await signedIn(fixture); defer { running.cancel() }
        try fixture.auth.signOut()
        await yieldUntil { fixture.session.user == nil }
        #expect(marker.lastSignedInUid == FakeAuthClient.defaultUser.uid, "the precondition is a record still naming the child")

        await fixture.session.terminateAgeIneligible(for: FakeAuthClient.defaultUser.uid)

        #expect(marker.lastSignedInUid == nil, "the under-13 account's uid outlived its teardown")
    }

    /// Round 2 / item 5: the under-13 teardown deletes the account through Firebase and used to
    /// leave that child's uid in `UserDefaults`. Only while the record still names them: `true` is
    /// somebody else having become the device's holder across the Firebase await.
    @Test(arguments: [false, true])
    func theAgeIneligibleTeardownForgetsThatAccountsUidAndNobodyElses(someoneElseHoldsTheDevice: Bool) async throws {
        let marker = InMemoryDeletionMarker()
        let fixture = makeFixture(delete: .json(204, ""), marker: marker)
        let running = try await signedIn(fixture); defer { running.cancel() }
        #expect(marker.lastSignedInUid == FakeAuthClient.defaultUser.uid)
        if someoneElseHoldsTheDevice { marker.lastSignedInUid = "uid-b" }

        await fixture.session.terminateAgeIneligible(for: FakeAuthClient.defaultUser.uid)

        #expect(marker.lastSignedInUid == (someoneElseHoldsTheDevice ? "uid-b" : nil))
        #expect(fixture.wipes.count == 0, "an age-ineligible teardown is not a device wipe")
    }

    /// The other half of M2: `handleDeletion` used to store `""` when no uid was known, and the
    /// getter reports `""` as pending — a marker that matches nobody, on a device that would then
    /// wipe itself on the next launch whoever signs in. No uid, no marker; the wipe this call owes
    /// the device still runs.
    ///
    /// The wipe FAILS here on purpose: a successful one clears the marker on its way out, which
    /// would hide whatever was written.
    @Test func noMarkerIsWrittenWithoutAUid() async throws {
        struct StoreFull: Error {}
        let marker = InMemoryDeletionMarker()
        let wipes = WipeSpy()
        let auth = FakeAuthClient(state: .signedOut)
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return StoreFull() }, marker: marker)

        await session.handleDeletion(deletingFirebaseUser: false).value

        #expect(marker.pendingUids.isEmpty, "an empty uid was stored as a pending deletion")
        #expect(wipes.count == 1, "the wipe this deletion owes the device did not run")

        // Stage 7 re-review 2 / m1: and not an EMPTY uid either. `if let uid` accepted `""`, which
        // `UserDefaultsDeletionMarker`'s getter reports as pending — the same marker naming nobody,
        // reached through a record that carries one rather than through no record at all.
        let emptyMarker = InMemoryDeletionMarker()
        let emptyWipes = WipeSpy()
        let emptyTransport = ScriptedTransport([.json(200, #"{"uid":"","email":"a@b.test","status":"active","role":"user"}"#)])
        let emptySession = AccountSession(
            auth: FakeAuthClient(state: .signedOut),
            account: AccountClient(transport: emptyTransport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1")),
            stores: [], status: AccountStatusCenter(), sleep: { _ in },
            wipe: { [emptyWipes] _ in emptyWipes.record(); return StoreFull() }, marker: emptyMarker)
        await emptySession.refresh()
        #expect(emptySession.state.me?.uid == "", "the fixture could not carry an empty uid")

        await emptySession.handleDeletion(deletingFirebaseUser: false).value

        #expect(emptyMarker.pendingUids.isEmpty, "an empty uid was stored as a pending deletion")
    }

    @Test func noMarkerMeansNoLaunchWipe() async throws {
        let marker = InMemoryDeletionMarker()
        let wipes = WipeSpy()
        let auth = FakeAuthClient(state: .signedOut)
        let transport = ScriptedTransport([.json(200, Self.meJSON)])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: AccountStatusCenter(), sleep: { _ in },
                                     wipe: { [wipes] _ in wipes.record(); return nil }, marker: marker)

        await session.resumePendingDeletion()

        #expect(wipes.count == 0)
    }

    /// A wipe that hit a full or corrupt store KEEPS the marker, so the next launch tries again
    /// rather than leaving the rows on disk under an "account deleted" alert.
    @Test func aFailedWipeKeepsTheMarkerSoTheNextLaunchTriesAgain() async throws {
        struct StoreFull: Error {}
        let marker = InMemoryDeletionMarker()
        let auth = FakeAuthClient(state: .signedOut)
        let transport = ScriptedTransport([.json(200, Self.meJSON), .json(204, "")])
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let status = AccountStatusCenter()
        let session = AccountSession(auth: auth, account: account, stores: [], status: status,
                                     sleep: { _ in }, wipe: { _ in StoreFull() }, marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        await session.handleDeletion(deletingFirebaseUser: false).value

        #expect(marker.pendingUids == ["fake-uid"],
                "the app announced the account erased over rows that are still on disk")
    }

    // MARK: - CF-A-52: a SET of owed uids

    /// Patch round P2: the offline manager refuses saves for an account whose deletion has
    /// started — on record BEFORE the detached cleanup's first await (the save the UI can still
    /// start during the wipe), and still after the debt is paid (a save parked across the whole
    /// wipe). A deleted uid cannot sign back in, so the refusal costs nothing.
    @Test func aDeletedAccountIsDepartedFromTheLatchOnAndAfterItsDebtIsPaid() async throws {
        let fixture = makeFixture(delete: .json(204, ""))
        let running = try await signedIn(fixture); defer { running.cancel() }
        let uid = FakeAuthClient.defaultUser.uid
        #expect(!fixture.session.isDeparted(uid), "the precondition: a live account saves")

        let cleanup = fixture.session.handleDeletion(for: uid)
        #expect(fixture.session.isDeparted(uid), "the wipe can start before the account is refused")
        await cleanup.value

        #expect(fixture.session.isDeparted(uid), "the refusal ended with the debt")
        #expect(!fixture.session.isDeparted("uid-b"))
        #expect(!fixture.session.isDeparted(""), "the guest's saves were refused")
    }


    /// A session with nobody signed in whose device wipe runs the wiper's takeover check and then
    /// succeeds or fails, and whose scoped delete records what it was asked for.
    private func makeOwingSession(marker: InMemoryDeletionMarker, wipeFails: Bool = false,
                                  wipes: WipeSpy = WipeSpy()) -> AccountSession {
        struct StoreFull: Error {}
        let account = AccountClient(transport: ScriptedTransport([]), baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        return AccountSession(auth: FakeAuthClient(state: .signedOut), account: account, stores: [],
                              status: AccountStatusCenter(), sleep: { _ in },
                              wipe: { [wipes] takenOver in
                                  wipes.record()
                                  if takenOver() { return CancellationError() }
                                  return wipeFails ? StoreFull() : nil
                              },
                              wipeRows: { [wipes] uid in wipes.scopedUids.append(uid); return nil },
                              marker: marker)
    }

    /// CF-A-52 (c): two deletions whose wipes BOTH fail. The one slot held the second uid only, so
    /// the first account's rows had nothing left to reach them once a third account signed in.
    @Test func twoFailedDeletionsBothStayOwed() async throws {
        struct StoreFull: Error {}
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]   // A's wipe already failed
        let auth = FakeAuthClient(state: .signedOut)
        let account = AccountClient(transport: ScriptedTransport([.json(200, Self.meJSON)]), baseURL: Self.base,
                                    deviceId: DeviceId(value: "dev-1"))
        let session = AccountSession(auth: auth, account: account, stores: [], status: AccountStatusCenter(),
                                     sleep: { _ in }, wipe: { _ in StoreFull() }, marker: marker)
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await auth.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }

        await session.handleDeletion().value

        #expect(marker.pendingUids == ["uid-a", FakeAuthClient.defaultUser.uid],
                "a second failed deletion evicted the first one's debt")
    }

    /// CF-A-52 (a): a device wipe that SUCCEEDED took every row, offline copy and per-uid key on
    /// the device, so every debt on record when its deletes ran is paid — an unattributed one
    /// (no uid, so nothing of its own to redeem) left an older debt behind, and the next launch
    /// device-wiped again, taking the guest rows made since. A failed wipe pays nobody's.
    @Test(arguments: [false, true])
    func aSuccessfulDeviceWipePaysEveryDebtItCovered(wipeFails: Bool) async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a"]
        let session = makeOwingSession(marker: marker, wipeFails: wipeFails)

        await session.handleDeletion().value

        #expect(marker.pendingUids == (wipeFails ? ["uid-a"] : []),
                wipeFails ? "a failed wipe paid a debt" : "a paid debt stayed on record for the next launch")
    }

    /// CF-A-52 (b): …but not the debt of a deletion STILL RUNNING. A's cleanup is parked; B signs
    /// in and B's deletion completes a device wipe. A's rows may still be written after B's
    /// deletes (A's own wipe has not run), so A's debt stays until A's own cleanup pays it.
    @Test func aCompletingDeletionLeavesAnotherStillRunningOwed() async throws {
        let takeover = makeTakeover()
        let session = takeover.session
        let running = Task { await session.start() }; defer { running.cancel() }
        _ = try await takeover.base.signIn(email: "a@b.test", password: "p")
        await yieldUntil { session.state.me != nil }
        takeover.sync.parkNextUnbind()
        let cleanupA = session.handleDeletion(for: FakeAuthClient.defaultUser.uid)
        await yieldUntil { takeover.sync.isParked }
        try await replaceAWithB(takeover)

        await session.handleDeletion(for: Self.accountB.uid).value

        #expect(takeover.wipes.deviceDeletes == 1, "the precondition is B's device wipe")
        #expect(takeover.marker.pendingUids == [FakeAuthClient.defaultUser.uid],
                "B's completion cleared A's debt while A's deletion was still running")
        takeover.sync.release()
        await cleanupA.value
        #expect(takeover.marker.pendingUids.isEmpty, "A's own cleanup did not pay its debt")
        #expect(takeover.wipes.scopedUids == [FakeAuthClient.defaultUser.uid])
    }

    /// The launch pays EVERY debt, and still never device-wipes without positive evidence: with
    /// no holder on record each is paid by uid; with A the holder, A's device wipe covers C too.
    @Test(arguments: [false, true])
    func theLaunchPaysEveryDebtOnRecord(aHoldsTheDevice: Bool) async throws {
        let marker = InMemoryDeletionMarker()
        marker.pendingUids = ["uid-a", "uid-c"]
        if aHoldsTheDevice { marker.lastSignedInUid = "uid-a" }
        let wipes = WipeSpy()
        let session = makeOwingSession(marker: marker, wipes: wipes)

        await session.resumePendingDeletion()

        #expect(marker.pendingUids.isEmpty, "a debt on record was never paid")
        #expect(wipes.count == (aHoldsTheDevice ? 1 : 0), "a device wipe ran without positive evidence")
        #expect(wipes.scopedUids == (aHoldsTheDevice ? [] : ["uid-a", "uid-c"]))
    }

    /// The marker a build before CF-A-52 left on disk: ONE string under the same key. It is read as
    /// a one-element set, and the first write replaces it with the array.
    @Test func aSingleSlotMarkerOnDiskIsReadAsASetAndMigratedOnWrite() {
        let suiteName = "DeleteAccountTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("uid-a", forKey: UserDefaultsDeletionMarker.defaultsKey)

        let marker = UserDefaultsDeletionMarker(defaults: defaults)
        #expect(marker.pendingUids == ["uid-a"], "an interrupted wipe from the previous build was forgotten")

        marker.pendingUids.insert("uid-b")
        #expect(UserDefaultsDeletionMarker(defaults: defaults).pendingUids == ["uid-a", "uid-b"])
        #expect(defaults.stringArray(forKey: UserDefaultsDeletionMarker.defaultsKey) == ["uid-a", "uid-b"])

        marker.pendingUids = []
        #expect(defaults.object(forKey: UserDefaultsDeletionMarker.defaultsKey) == nil)
    }
}

/// `FakeAuthClient` with ONE `currentUser()` call that answers and then parks until released — the
/// interleaving `aSeedThatResumesAfterTheAccountWasReplacedDoesNotReadmitTheOldOne` needs is "the
/// answer was read, then the account changed, then the caller resumed", and a real hop offers no
/// handle on its middle. Everything else forwards, so the fake's state machine is the one in use.
private nonisolated final class ParkedCurrentUserAuth: AuthClient {
    private let base: FakeAuthClient
    private let gate = Mutex<(armed: Bool, parked: CheckedContinuation<Void, Never>?)>((false, nil))

    init(_ base: FakeAuthClient) { self.base = base }

    func parkNextCurrentUser() { gate.withLock { $0.armed = true } }
    /// CF-A-53: `deleteUser()` runs, THEN parks — "A's credential is gone, and then B arrived".
    func parkNextDeleteUser() { deleteGateArmed.withLock { $0 = true } }
    private let deleteGateArmed = Mutex(false)
    var isParked: Bool { gate.withLock { $0.parked != nil } }
    func release() {
        gate.withLock { gate in
            let parked = gate.parked
            gate.parked = nil
            return parked
        }?.resume()
    }

    func currentUser() async -> AuthUser? {
        let answer = await base.currentUser()
        let armed = gate.withLock { gate in
            let armed = gate.armed
            gate.armed = false
            return armed
        }
        guard armed else { return answer }
        await withCheckedContinuation { continuation in gate.withLock { $0.parked = continuation } }
        return answer
    }

    var state: AsyncStream<AuthState> { base.state }
    func idToken(forceRefresh: Bool) async -> BearerToken? { await base.idToken(forceRefresh: forceRefresh) }
    func signIn(email: String, password: String) async throws(AuthErrorCode) -> AuthUser { try await base.signIn(email: email, password: password) }
    func signUp(email: String, password: String) async throws(AuthErrorCode) -> AuthUser { try await base.signUp(email: email, password: password) }
    func signIn(with credential: OAuthCredential) async throws(AuthErrorCode) -> AuthUser { try await base.signIn(with: credential) }
    func sendPasswordReset(email: String) async throws(AuthErrorCode) { try await base.sendPasswordReset(email: email) }
    func sendVerificationEmail() async throws(AuthErrorCode) { try await base.sendVerificationEmail() }
    func reload() async throws(AuthErrorCode) -> AuthUser { try await base.reload() }
    func reauthenticate(password: String) async throws(AuthErrorCode) { try await base.reauthenticate(password: password) }
    func reauthenticate(with credential: OAuthCredential) async throws(AuthErrorCode) { try await base.reauthenticate(with: credential) }
    func updatePassword(_ new: String, expecting uid: String) async throws(AuthErrorCode) { try await base.updatePassword(new, expecting: uid) }
    func verifyBeforeUpdateEmail(_ new: String) async throws(AuthErrorCode) { try await base.verifyBeforeUpdateEmail(new) }
    func revokeAppleToken(authorizationCode: String) async { await base.revokeAppleToken(authorizationCode: authorizationCode) }
    func deleteUser(expecting uid: String) async throws(AuthErrorCode) {
        try await base.deleteUser(expecting: uid)
        let armed = deleteGateArmed.withLock { armed in
            let was = armed
            armed = false
            return was
        }
        guard armed else { return }
        await withCheckedContinuation { continuation in gate.withLock { $0.parked = continuation } }
    }
    func signOut() throws(AuthErrorCode) { try base.signOut() }
    func refreshRefusal(signedFor uid: String?) async -> AuthErrorCode? { await base.refreshRefusal(signedFor: uid) }
}

/// A `SyncTriggering` whose ONE armed `unbind()` parks until released: `performDeletion`'s first
/// await is `unbindSync()`, queued behind a pull in production, and that is where CF-A-53's trace
/// suspends. Unarmed calls return at once, so a later drop's unbind cannot park unreleased.
private nonisolated final class ParkedUnbindSync: SyncTriggering {
    private let gate = Mutex<(armed: Bool, parked: CheckedContinuation<Void, Never>?)>((false, nil))

    func parkNextUnbind() { gate.withLock { $0.armed = true } }
    var isParked: Bool { gate.withLock { $0.parked != nil } }
    func release() {
        gate.withLock { gate in
            let parked = gate.parked
            gate.parked = nil
            return parked
        }?.resume()
    }

    func unbind() async {
        let armed = gate.withLock { gate in
            let armed = gate.armed
            gate.armed = false
            return armed
        }
        guard armed else { return }
        await withCheckedContinuation { continuation in gate.withLock { $0.parked = continuation } }
    }

    func bind(uid: String) async {}
    func pushDirty(uid: String) async {}
    func syncNow(uid: String) async {}
}
