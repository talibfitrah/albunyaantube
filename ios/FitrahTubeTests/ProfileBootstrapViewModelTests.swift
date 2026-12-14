import FitrahAPI
import Foundation
import InnerTubeKit
import Testing
@testable import FitrahTube

/// Task 12. The three things nothing else pins: the password step is asked for exactly when the
/// account has no password provider, the `profileSaved` latch makes the commit two-phase (a retry
/// after a failed password sign-in re-runs ONLY that sign-in), and the local age gate refuses
/// under-13 without ever reaching the endpoint that would destroy the account permanently.
///
/// Fakes only — `ScriptedTransport` for `/api/account/*`, `FakeAuthClient` for Firebase, an
/// injected calendar and an injected `today`. No clock, no network, no sleeps.
@Suite(.perTest)
@MainActor
struct ProfileBootstrapViewModelTests {

    private static let base = URL(string: "https://api.fitrah.test/")!
    private static let meJSON = #"{"uid":"fake-uid","email":"student@fitrah.test","status":"active","role":"user"}"#
    private static let pendingJSON =
        #"{"uid":"fake-uid","email":"student@fitrah.test","status":"pending_profile","role":"user"}"#

    private static let passwordUser = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                                               isEmailVerified: true, providerIDs: ["password"])
    private static let googleUser = AuthUser(uid: "fake-uid", email: "student@fitrah.test",
                                             isEmailVerified: true, providerIDs: ["google.com"])
    private static let appleUser = AuthUser(uid: "fake-uid", email: "x1y2@privaterelay.appleid.com",
                                            isEmailVerified: true, providerIDs: ["apple.com"],
                                            displayName: "Aisha Rahman")

    private nonisolated static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private nonisolated static func day(_ year: Int, _ month: Int, _ day: Int, in calendar: Calendar = calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private nonisolated static let today = day(2026, 9, 3)
    private nonisolated static let dob = day(2000, 1, 1)

    private struct Fixture {
        let model: ProfileBootstrapViewModel
        let transport: ScriptedTransport
        let auth: FakeAuthClient
        let session: AccountSession
        let status: AccountStatusCenter
    }

    private func make(auth: FakeAuthClient, responses: [HTTPResponse] = [],
                      calendar: Calendar = ProfileBootstrapViewModelTests.calendar) -> Fixture {
        let transport = ScriptedTransport(responses)
        let account = AccountClient(transport: transport, baseURL: Self.base, deviceId: DeviceId(value: "dev-1"))
        let status = AccountStatusCenter()
        let session = AccountSession(auth: auth, account: account, stores: [],
                                     status: status, sleep: { _ in }, wipe: { _ in nil })
        let model = ProfileBootstrapViewModel(account: account, auth: auth, session: session,
                                              calendar: calendar, today: { Self.today })
        return Fixture(model: model, transport: transport, auth: auth, session: session, status: status)
    }

    /// Fills the form with a valid submission. The phone is the NATIONAL portion — the screen owns
    /// the fixed leading "+", so the model is what re-assembles E.164.
    private func fill(_ model: ProfileBootstrapViewModel, name: String = "Aisha",
                      phone: String = "31612345678", password: String = "") {
        model.displayName = name
        model.dateOfBirth = Self.dob
        model.phoneNumber = phone
        model.password = password
        model.passwordConfirm = password
    }

    private func body(_ request: HTTPRequest) -> [String: String] {
        guard let data = request.body,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return json
    }

    private func profilePosts(_ transport: ScriptedTransport) -> [HTTPRequest] {
        transport.sent.filter { $0.method == "POST" && $0.url.absoluteString.hasSuffix("/api/account/profile") }
    }

    // MARK: - passwordRequired

    @Test func aGoogleOnlyAccountIsAskedToAttachAPassword() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()
        #expect(fixture.model.state.passwordRequired)
    }

    /// Apple HIG, "Sign in with Apple": "Don't ask people to supply a password." An Apple sign-up
    /// completes the form with no password at all; only a Google-only one still attaches one.
    @Test func anAppleAccountIsNeverAskedForAPassword() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.appleUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        #expect(fixture.model.state.passwordRequired == false, "an Apple sign-up was asked for a password")

        fill(fixture.model, phone: "")
        #expect(fixture.model.isFormValid, "Continue stayed disabled without a password")
        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[0])["password"] == nil, "an Apple profile carried a password")
        #expect(fixture.auth.entryPoints.isEmpty)
        #expect(fixture.model.nav == .main)
    }

    @Test func aPasswordAccountIsNotAskedForAPasswordAgain() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        await fixture.model.load()
        #expect(fixture.model.state.passwordRequired == false)
    }

    // MARK: - One validator, two consumers

    @Test func theSubmitGateAndTheErrorDispatchShareOneValidator() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        fill(fixture.model, phone: "0612345678")   // national, no dial code: no table to add one (ruling C1)
        #expect(fixture.model.isFormValid == false)

        await fixture.model.submit()
        #expect(fixture.model.state.error == .invalidPhone)
        #expect(fixture.transport.sent.isEmpty, "an invalid form never reaches the network")
        #expect(fixture.model.nav == .idle)
    }

    /// The whole reason the age gate is duplicated on the client: the server's rejection revokes
    /// refresh tokens, disables the Firebase account and tombstones the Firestore doc, so a mistyped
    /// year would destroy the account with no recovery. It must fail as a correctable form error.
    @Test func anUnderAgeDateOfBirthNeverReachesTheServer() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        fill(fixture.model)
        fixture.model.dateOfBirth = Self.day(2020, 1, 1)

        #expect(fixture.model.isFormValid == false)
        await fixture.model.submit()
        #expect(fixture.model.state.error == .underAge)
        #expect(fixture.transport.sent.isEmpty)
        #expect(fixture.model.nav == .idle, "the local gate is a form error, NOT the terminal screen")
    }

    @Test func editingAFieldClearsTheStandingError() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        fill(fixture.model, phone: "1")
        await fixture.model.submit()
        #expect(fixture.model.state.error == .invalidPhone)

        fixture.model.phoneNumber = "31612345678"
        #expect(fixture.model.state.error == nil)
    }

    // MARK: - The owner's report (2026-09-27): a filled-in form whose Continue never enabled

    /// Owner ruling 2026-09-27: the phone is OPTIONAL. Name + date of birth is a complete form for a
    /// password account, and the request carries no `phoneNumber` at all — absent, never "" (the
    /// server's `@Pattern` refuses it) and never the bare "+" the fixed prefix would assemble.
    @Test func anEmptyPhoneEnablesSubmitAndIsNotSent() async throws {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        fill(fixture.model, phone: "")
        #expect(fixture.model.isFormValid, "Continue stayed disabled on a name and a date of birth")

        await fixture.model.submit()
        let post = try #require(profilePosts(fixture.transport).first)
        let data = try #require(post.body)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["displayName", "dateOfBirth"])
        #expect(fixture.model.nav == .main)
    }

    /// How a Dutch or Arab user writes their own number into the field after the fixed "+". The
    /// "00" international prefix (NL, the EU, the Gulf) used to arrive as "+0031…", which no E.164
    /// number can be — a leading zero is never a country code — so it is the prefix, not a digit.
    @Test(arguments: [
        ("+31 6 12345678", "+31612345678"),
        ("31612345678", "+31612345678"),
        ("0031612345678", "+31612345678"),
        ("0031 6 12345678", "+31612345678"),
        ("00966 50 123 4567", "+966501234567"),
        // ٠٠٩٦٦٥٠١٢٣٤٥٦٧ on an Arabic keypad — escaped so the source stays readable left to right.
        ("\u{0660}\u{0660}\u{0669}\u{0666}\u{0666}\u{0665}\u{0660}\u{0661}\u{0662}\u{0663}\u{0664}\u{0665}\u{0666}\u{0667}",
         "+966501234567"),
    ])
    func theWaysPeopleWriteTheirOwnNumberAreAccepted(typed: String, e164: String) {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        fill(fixture.model, phone: typed)
        #expect(fixture.model.e164 == e164)
        #expect(fixture.model.isFormValid, "\(typed) left Continue disabled")
    }

    /// The other half of the report: Continue stayed disabled and NOTHING on screen said why.
    /// `state.error` is written only inside `submit()`, which a disabled button never reaches, so
    /// every refusal the gate made was silent — a national "06…" number (no dial code to add, ruling
    /// C1), a Google account's password left blank under an explainer that reads as optional, a
    /// 7-character password, a mismatch, an under-13 date. Whatever keeps Continue disabled is on
    /// screen, once the user has started.
    @Test func aDisabledContinueAlwaysSaysWhy() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()
        #expect(fixture.model.state.passwordRequired, "precondition: the owner's fresh Google account")
        #expect(fixture.model.shownError == nil, "an untouched form is not an error")

        let spoilers: [(String, (ProfileBootstrapViewModel) -> Void, BootstrapError)] = [
            ("a national number", { $0.phoneNumber = "06 12345678" }, .invalidPhone),
            ("a blank password", { $0.password = ""; $0.passwordConfirm = "" }, .invalidPassword),
            ("7 characters", { $0.password = "hunter2"; $0.passwordConfirm = "hunter2" }, .invalidPassword),
            ("a mismatch", { $0.passwordConfirm = "hunter2hunter3" }, .passwordMismatch),
            ("an under-13 date", { $0.dateOfBirth = Self.day(2020, 1, 1) }, .underAge),
            ("no date yet", { $0.dateOfBirth = nil }, .invalidDOB),
            ("a blank name", { $0.displayName = "   " }, .invalidName),
        ]
        for (label, spoil, reason) in spoilers {
            fill(fixture.model, password: "hunter2hunter2")
            #expect(fixture.model.isFormValid, "precondition for \(label)")
            spoil(fixture.model)
            #expect(fixture.model.isFormValid == false, "\(label)")
            #expect(fixture.model.shownError?.error == reason, "\(label): Continue is disabled and nothing says why")
        }
    }

    // MARK: - Guideline 4.0: a name the provider shared is never asked for again

    /// Apple shares the name on the FIRST authorization only and Firebase keeps it as the
    /// account's display name, so the form opens with it (Android's `seedDisplayName`) — still
    /// editable. `load()` is the screen's `.task` and runs on every appearance, so it seeds an
    /// EMPTY field only: a name the user already changed survives it.
    @Test func theNameTheProviderSharedIsPrefilledAndNeverOverwritesAnEdit() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.appleUser)))

        await fixture.model.load()
        #expect(fixture.model.displayName == "Aisha Rahman", "the user was asked to type the name Apple shared")

        fixture.model.displayName = "Aisha"
        await fixture.model.load()
        #expect(fixture.model.displayName == "Aisha", "re-appearing overwrote the user's own edit")
    }

    /// The seeded name is the PROVIDER's, not the user's: a form that opens pre-filled is still
    /// untouched, so it shows no refusal until the user does something (`shownError`'s rule).
    @Test func aPrefilledNameIsNotTheUserStartingTheForm() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.appleUser)))
        await fixture.model.load()
        #expect(fixture.model.shownError == nil, "an untouched, pre-filled form already shows an error")
        fixture.model.displayName = "Aisha Rahman"   // a binding echo: the same value, not a touch
        #expect(fixture.model.shownError == nil, "an unchanged write counted as the user starting")

        // The name is not a leave-first field (Android's LEAVE_FIRST is phone/password/confirm):
        // its error goes on it as soon as it is changed.
        fixture.model.displayName = ""
        #expect(fixture.model.shownError == ShownError(error: .invalidName, onField: true),
                "clearing the seeded name is a start")
    }

    /// Cubic P3, Android parity (`ProfileBootstrapViewModel.kt`, `shownError`): any first blocker
    /// is said by Continue; it moves ON its field only once the user has LEFT that field (1.0.1 —
    /// "touched" put the password rule under the field at the first keystroke).
    /// One letter of a name used to raise "choose your date of birth" as if the name were wrong,
    /// and a Google user who picked a date got a password-length error before touching a password.
    @Test func anUntouchedFieldsBlockerIsSaidByContinueNotOnTheField() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()

        fixture.model.displayName = "A"
        #expect(fixture.model.shownError == ShownError(error: .invalidDOB, onField: false))
        fixture.model.dateOfBirth = Self.dob
        #expect(fixture.model.shownError == ShownError(error: .invalidPassword, onField: false))
        for typed in ["h", "hu", "hun", "hunter2"] {
            fixture.model.password = typed
            #expect(fixture.model.shownError == ShownError(error: .invalidPassword, onField: false),
                    "\(typed): the rule sat under a field the user is still typing in")
        }
        fixture.model.leave(.password)
        #expect(fixture.model.shownError == ShownError(error: .invalidPassword, onField: true))
    }

    /// The phone is the same rule: Continue says it while the number is being typed, the field once
    /// it is left. A picked date is a finished answer, so an under-13 one goes on its field at once.
    @Test func aPhoneErrorWaitsForTheFieldToBeLeftAndAPickedDateDoesNot() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        await fixture.model.load()
        fixture.model.displayName = "Aisha"
        fixture.model.dateOfBirth = Self.day(2020, 1, 1)
        #expect(fixture.model.shownError == ShownError(error: .underAge, onField: true))
        fixture.model.dateOfBirth = Self.dob

        fixture.model.phoneNumber = "3"
        #expect(fixture.model.shownError == ShownError(error: .invalidPhone, onField: false))
        fixture.model.leave(.phone)
        #expect(fixture.model.shownError == ShownError(error: .invalidPhone, onField: true))
    }

    /// A confirmation that is still a PREFIX of the password is unfinished ("Confirm your
    /// password"); one that has already left it is a mismatch at once. Both stay by Continue while
    /// the confirmation field is focused, and move onto it once it is left.
    @Test func aConfirmationIsAMismatchOnceItStopsBeingAPrefixOfThePassword() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        fixture.model.passwordConfirm = "hunter"
        #expect(fixture.model.shownError == ShownError(error: .confirmPassword, onField: false),
                "a half-typed confirmation was called a mismatch")
        fixture.model.passwordConfirm = "huntex"
        #expect(fixture.model.shownError == ShownError(error: .passwordMismatch, onField: false),
                "a confirmation that already differs was still 'confirm your password'")
        fixture.model.passwordConfirm = "hunter2hunter3"
        #expect(fixture.model.shownError == ShownError(error: .passwordMismatch, onField: false),
                "the mismatch sat on a field the user is still typing in")
        fixture.model.leave(.confirm)
        #expect(fixture.model.shownError == ShownError(error: .passwordMismatch, onField: true))
    }

    @Test func aValidPasswordWithAnEmptyConfirmationAsksToConfirmIt() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()
        fixture.model.displayName = "Aisha"
        fixture.model.dateOfBirth = Self.dob
        fixture.model.password = "hunter2hunter2"

        #expect(fixture.model.shownError == ShownError(error: .confirmPassword, onField: false))
        #expect(BootstrapError.confirmPassword.messageKey == "bootstrap_error_confirm_password")
        #expect(fixture.model.isFormValid == false)
        fixture.model.leave(.confirm)
        #expect(fixture.model.shownError == ShownError(error: .confirmPassword, onField: true))
    }

    /// Android parity: a shorter prefix is unfinished only while its field is focused; once LEFT it
    /// is a mismatch on the field. An EMPTY one that was left still asks to confirm, on the field.
    @Test func aShortPrefixConfirmationIsAMismatchOnceItsFieldIsLeft() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.googleUser)))
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        fixture.model.passwordConfirm = "hunter"
        fixture.model.leave(.confirm)
        #expect(fixture.model.shownError == ShownError(error: .passwordMismatch, onField: true))
        fixture.model.passwordConfirm = ""
        #expect(fixture.model.shownError == ShownError(error: .confirmPassword, onField: true))
    }

    // MARK: - The happy path

    @Test func aSuccessfulSubmitPostsTheProfileAndRoutesToMain() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        fill(fixture.model, name: "  Aisha  ")
        await fixture.model.load()
        await fixture.model.submit()

        let posts = profilePosts(fixture.transport)
        #expect(posts.count == 1)
        // Trimmed before it is sent: the validator measures the trimmed value, so sending the raw one
        // could ship a 42-character name the server's @Size(max = 40) then rejects.
        #expect(body(posts[0])["displayName"] == "Aisha")
        #expect(fixture.model.state.error == nil)
        #expect(fixture.model.nav == .main)
    }

    @Test func thePhoneIsSentInE164WithTheFixedPlus() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        fill(fixture.model, phone: "31612345678")
        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[0])["phoneNumber"] == "+31612345678")
    }

    /// The wire form is ISO `yyyy-MM-dd` in ASCII digits. A `DateFormatter` on `Locale.current` would
    /// emit Arabic-Indic digits for an `ar` user and the backend would 400 on every submit.
    @Test func theDateOfBirthIsSentAsAsciiIso() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        fill(fixture.model)
        await fixture.model.submit()

        let sent = body(profilePosts(fixture.transport)[0])["dateOfBirth"]
        #expect(sent == "2000-01-01")
        #expect(sent?.allSatisfy(\.isASCII) == true)
    }

    /// The DOB is the day the picker SHOWED, resolved in the calendar the picker used — not the UTC
    /// instant behind it. A user at UTC+13 picking 2000-01-01 holds an instant that is still
    /// 1999-12-31 in UTC, and shipping that would put every such account one day younger than it is.
    @Test func theWireDateIsTheDayThePickerShowedNotTheUtcInstant() async {
        var auckland = Calendar(identifier: .gregorian)
        auckland.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)],
                           calendar: auckland)
        fill(fixture.model)
        fixture.model.dateOfBirth = Self.day(2000, 1, 1, in: auckland)
        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[0])["dateOfBirth"] == "2000-01-01")
    }

    /// The wire date is GREGORIAN whatever the device's region calendar is. An Umm al-Qura device —
    /// the audience this app is built for — used to ship "1420-09-24" for a 2000-01-01 birthday, a
    /// permanently wrong DOB the backend parses as the year 1420.
    @Test func theWireDateIsGregorianOnAHijriDeviceCalendar() async {
        var hijri = Calendar(identifier: .islamicUmmAlQura)
        hijri.timeZone = TimeZone(identifier: "UTC")!
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)],
                           calendar: hijri)
        fill(fixture.model)
        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[0])["dateOfBirth"] == "2000-01-01")
    }

    /// ONE rule for the phone field: every character that IS a digit becomes its ASCII digit and
    /// everything else is dropped. `.telephoneNumber` autofill hands over spaces and dashes, and an
    /// Arabic keypad hands over Arabic-Indic digits — both used to dead-end on `.invalidPhone` with
    /// no way for the user to see what was wrong.
    @Test func thePhoneSetterNormalisesToAsciiDigits() {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))
        fill(fixture.model)

        fixture.model.phoneNumber = "+31 6 1234-5678"
        #expect(fixture.model.state.phoneNumber == "31612345678")
        #expect(fixture.model.isFormValid)

        // ٣١٦١٢٣٤٥٦٧٨ — escaped so the source stays readable left to right.
        fixture.model.phoneNumber =
            "\u{0663}\u{0661}\u{0666}\u{0661}\u{0662}\u{0663}\u{0664}\u{0665}\u{0666}\u{0667}\u{0668}"
        #expect(fixture.model.state.phoneNumber == "31612345678")
        #expect(fixture.model.e164 == "+31612345678")
        #expect(fixture.model.isFormValid)
    }

    /// `RootView` routes off `AccountSession.state.me?.status`, and nothing else re-reads `/me` — so
    /// without this refresh a completed profile stays `pending_profile` and the screen never exits.
    @Test func theSessionIsRefreshedSoTheRouterCanLeaveTheScreen() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.pendingJSON),   // the session's first /me
                                       .json(200, Self.meJSON),       // POST /profile
                                       .json(200, Self.meJSON)])      // the re-read submit() forces
        await fixture.session.refresh(maxAttempts: 1)
        #expect(fixture.session.state.me?.status == .pendingProfile)

        fill(fixture.model)
        await fixture.model.submit()
        #expect(fixture.session.state.me?.status == .active)
    }

    // MARK: - The two-phase commit

    /// A Google sign-up's password rides in the profile POST (the backend sets it with no recent-login window) and
    /// is never written from the client. The backend's set revokes the session, so the form signs back in with the
    /// email and that password before anything re-reads `/me`.
    @Test func aGooglePasswordRidesInThePostThenSignsBackIn() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        await fixture.model.submit()

        #expect(body(profilePosts(fixture.transport)[0])["password"] == "hunter2hunter2")
        #expect(!auth.operations.contains(.updatePassword), "the client still wrote the password itself")
        #expect(auth.passwordSignIns == [["student@fitrah.test", "hunter2hunter2"]])
        #expect(fixture.model.state.error == nil)
        #expect(fixture.model.nav == .main)
    }

    /// `profileSaved` is the latch. The backend 409s a second `POST /profile`, so a retry after a failed sign-in
    /// re-runs ONLY the sign-in, with the password the POST set (the fields stay editable), and nothing asks
    /// `/api/account/*` with the revoked session in between.
    @Test func aFailedSignInRetriesOnlyTheSignInWithTheSetPassword() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .network
        await fixture.model.submit()
        #expect(fixture.model.state.error == .passwordSetFailed)
        #expect(fixture.model.state.profileSaved, "the profile committed; only the sign-in failed")
        #expect(fixture.model.nav == .idle, "the user stays on the screen to retry")
        #expect(fixture.transport.sent.count == 1, "the revoked session asked the backend again")

        fill(fixture.model, password: "edited-after-the-failure")
        await fixture.model.submit()
        #expect(fixture.model.nav == .main)
        #expect(profilePosts(fixture.transport).count == 1, "the retry re-sent the profile")
        #expect(auth.passwordSignIns.last == ["student@fitrah.test", "hunter2hunter2"],
                "the retry signed in with a password the backend never set")
    }

    /// A wrong-password answer after a 200 says the server set nothing (a staff account whose password it skips, one
    /// that already existed, an older backend), so the session was never revoked: the form's account moves on.
    @Test func aRefusedSignInAfterA200MovesOnForTheFormsAccount() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .wrongPassword
        await fixture.model.submit()

        #expect(fixture.model.state.error == nil, "a password the server never set read as set")
        #expect(fixture.model.nav == .main)
    }

    /// …but only while the form's account is still signed in: with nobody left, it is the existing failure.
    @Test func aRefusedSignInAfterA200WithNobodySignedInIsPasswordSetFailed() async throws {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        try auth.signOut()
        auth.nextError = .invalidCredential
        await fixture.model.submit()

        #expect(fixture.model.state.error == .passwordSetFailed)
        #expect(fixture.model.nav == .idle)
    }

    /// Refusals that mean nothing was set (a 403 with no lifecycle code, a 404) ask no sign-in.
    @Test func aRefusalThatSetNothingAsksNoSignIn() async {
        for status in [403, 404] {
            let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
            let fixture = make(auth: auth, responses: [.json(status, "{}")])
            await fixture.model.load()
            fill(fixture.model, password: "hunter2hunter2")

            await fixture.model.submit()

            #expect(auth.passwordSignIns.isEmpty, "a \(status) was probed with a sign-in")
            #expect(fixture.model.state.error == .saveFailed)
        }
    }

    /// The sign-in lands on the form's own account or the form does not move on.
    @Test func aSignInAsAnotherAccountIsPasswordSetFailed() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")
        auth.user = AuthUser(uid: "someone-else", email: "student@fitrah.test", isEmailVerified: true, providerIDs: ["password"])

        await fixture.model.submit()

        #expect(fixture.model.state.error == .passwordSetFailed)
        #expect(fixture.model.nav == .idle)
        #expect(await auth.currentUser() == nil, "the other account the sign-in landed on stayed signed in")
    }

    /// Another account is signed in when the sign-in is due: the form's account is never signed in over it.
    @Test func anotherSignedInAccountIsNeverSignedOver() async throws {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.user = AuthUser(uid: "someone-else", email: "b@fitrah.test", isEmailVerified: true, providerIDs: ["password"])
        _ = try await auth.signIn(email: "b@fitrah.test", password: "theirs")
        await fixture.model.submit()
        #expect(auth.passwordSignIns.count == 1, "the form signed its account in over another one")
        #expect(fixture.model.state.error == .passwordSetFailed)
        #expect(fixture.model.state.profileSaved)
        #expect(fixture.model.nav == .idle)
    }

    /// The server sets the password BEFORE it saves the profile, and the set revokes this session: a POST that carried
    /// one and failed may have set it anyway. The form signs in with it first, and only then re-sends the profile on
    /// the fresh session (a re-send on the revoked one 401s, and Firebase signs the account out).
    @Test func aFailedPasswordPostSignsInFirstThenResendsTheProfile() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(500, "{}"), .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        await fixture.model.submit()

        #expect(auth.passwordSignIns == [["student@fitrah.test", "hunter2hunter2"]])
        #expect(profilePosts(fixture.transport).count == 2)
        #expect(body(profilePosts(fixture.transport)[1])["password"] == nil, "the account already has its password")
        #expect(fixture.model.state.error == nil)
        #expect(fixture.model.nav == .main)
    }

    /// A refused sign-in says the failed POST set no password: the usual retryable error, and the retry re-sends.
    @Test func aFailedPasswordPostWhosePasswordWasNotSetIsRetryable() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(503, "{}"),
                                                   .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .wrongPassword
        await fixture.model.submit()
        #expect(fixture.model.state.error == .saveFailed)
        #expect(fixture.model.state.profileSaved == false)
        #expect(profilePosts(fixture.transport).count == 1)

        await fixture.model.submit()
        #expect(profilePosts(fixture.transport).count == 2)
        #expect(body(profilePosts(fixture.transport)[1])["password"] == "hunter2hunter2")
        #expect(auth.passwordSignIns.count == 2, "a settled refusal was asked again, toward Firebase's throttle")
        #expect(fixture.model.nav == .main)
    }

    /// 500 `PASSWORD_SET_FAILED` says nothing was set: no sign-in (a certain refusal, and repeats draw Firebase's
    /// throttle), the retryable save error, and the retry re-sends.
    @Test func aPasswordSetFailedPostAsksNoSignIn() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(500, #"{"code":"PASSWORD_SET_FAILED"}"#),
                                                   .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        await fixture.model.submit()
        #expect(auth.passwordSignIns.isEmpty)
        #expect(fixture.model.state.error == .saveFailed)

        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[1])["password"] == "hunter2hunter2")
        #expect(auth.passwordSignIns == [["student@fitrah.test", "hunter2hunter2"]])
        #expect(fixture.model.nav == .main)
    }

    /// While a failed POST's password is undecided (every sign-in failed on the network) it is the one re-sent, even
    /// after an edit: the server may already hold it and never overwrites a password.
    @Test func anUndecidedPasswordIsTheOneResent() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser), scriptedErrors: [.network, .network])
        let fixture = make(auth: auth, responses: [.failing(URLError(.timedOut)),
                                                   .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")
        await fixture.model.submit()

        fill(fixture.model, password: "edited-after-the-failure")
        await fixture.model.submit()
        #expect(body(profilePosts(fixture.transport)[1])["password"] == "hunter2hunter2")
        #expect(auth.passwordSignIns.last == ["student@fitrah.test", "hunter2hunter2"])
        #expect(fixture.model.nav == .main)
    }

    /// The sign-in after a failed password POST can fail on the network too, which says nothing about the password.
    /// The retry asks again BEFORE re-sending: on a session the set revoked, the re-send would 401 and Firebase
    /// would sign the account out.
    @Test func aRetryAfterAnUndecidedSignInSignsInBeforeResending() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.failing(URLError(.timedOut)),
                                                   .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .network
        await fixture.model.submit()
        #expect(fixture.model.state.error == .saveFailed)

        await fixture.model.submit()
        #expect(auth.passwordSignIns == [["student@fitrah.test", "hunter2hunter2"],
                                         ["student@fitrah.test", "hunter2hunter2"]])
        #expect(body(profilePosts(fixture.transport)[1])["password"] == nil, "the re-send went out before the sign-in")
        #expect(fixture.model.nav == .main)
    }

    /// The backend's own password rule: on the password field, nothing committed, nobody signed in.
    @Test func aServerPasswordRefusalLandsOnThePasswordField() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(400, #"{"code":"invalid_password"}"#),
                                                   .json(200, Self.meJSON), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        await fixture.model.submit()

        #expect(fixture.model.shownError == ShownError(error: .invalidPassword, onField: true))
        #expect(fixture.model.state.profileSaved == false)
        #expect(auth.entryPoints.isEmpty)
        #expect(fixture.model.nav == .idle)

        // The refused password was never set, so the retry does not try to sign in with it.
        fill(fixture.model, password: "a-better-password")
        await fixture.model.submit()
        #expect(auth.passwordSignIns == [["student@fitrah.test", "a-better-password"]])
        #expect(fixture.model.nav == .main)
    }
    /// R8-P1: the WIRING half of `BootstrapValidatorTests.theFieldCapCannotHoldANameTheGateRefuses`
    /// — that the field's setter really is the validator's clamp, and not a second length rule.
    /// The `prefix(40)` it replaces counted grapheme CLUSTERS while the gate counted UTF-16 units,
    /// so 40 emoji were typeable, `isFormValid` went false, and the only button on a screen with no
    /// back gesture greyed out with nothing on screen naming the field.
    @Test func theNameFieldIsCappedInTheUnitsTheGateCounts() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)))

        fill(fixture.model, name: String(repeating: "\u{1F600}", count: 40))
        #expect(fixture.model.state.displayName.utf16.count <= BootstrapValidator.maxNameLength,
                "the field held a name the gate refuses for length")
        #expect(fixture.model.isFormValid,
                "Continue was disabled with no message for a name the field itself accepted")

        // The plain case is untouched: a 40-character ASCII name still passes whole.
        fill(fixture.model, name: String(repeating: "a", count: 40))
        #expect(fixture.model.state.displayName == String(repeating: "a", count: 40))
        #expect(fixture.model.isFormValid)
    }

    // MARK: - R9-P2: the stuck password step has an exit

    /// `profileSaved` sends every later `submit()` straight back into the sign-in, which can keep failing. The
    /// screen is a ROOT destination with the back button hidden and no tab bar, and nothing in
    /// `Features/Bootstrap/` signed anyone out — so the account was stranded, with force-quitting
    /// the app (which changes nothing) as the only move left. The action drops the session and
    /// `SplashRouter` re-routes to sign-in.
    @Test func aStuckPasswordStepCanSignOut() async throws {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.pendingJSON),  // the session's /me
                                                   .json(200, Self.meJSON)])     // POST /profile
        // The live session the router landed on this screen with — `dropSession()` has nothing to
        // drop without it, which is also why this pin would false-green on a bare fixture.
        await fixture.session.refresh(maxAttempts: 1)
        #expect(fixture.session.state.me?.status == .pendingProfile)
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .unknown
        await fixture.model.submit()
        #expect(fixture.model.state.error == .passwordSetFailed)
        #expect(fixture.model.state.profileSaved, "the profile committed; only the sign-in failed")

        fixture.model.signOutFromStuckForm()

        #expect(await auth.currentUser() == nil, "the user is still stranded on the screen")
        for _ in 0..<500 where fixture.status.pending == nil { await Task.yield() }
        #expect(fixture.status.consume()?.event == .signedOut)
    }

    /// Not a second sign-out control: the action is the recovery for a stranded form and does
    /// nothing on a screen that is merely incomplete. A failed profile save IS stranded (R2-B): a
    /// 403 `EMAIL_NOT_VERIFIED` is `.saveFailed` on every retry, with no back button and no tab bar.
    @Test func theSignOutExitIsOfferedOnlyOnAFailedSave() async throws {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(200, Self.pendingJSON)])
        await fixture.session.refresh(maxAttempts: 1)   // a session that CAN be dropped

        fixture.model.signOutFromStuckForm()
        #expect(await auth.currentUser() != nil, "an untouched form signed the user out")

        fill(fixture.model)
        await fixture.model.submit()      // the queue is dry: `.saveFailed`, not the password step
        #expect(fixture.model.state.error == .saveFailed)
        fixture.model.signOutFromStuckForm()
        #expect(await auth.currentUser() == nil, "a permanent save failure left no way off the screen")
    }
    // MARK: - Failure routing

    /// R7-P1 #3. The 422 arm used to NAVIGATE and nothing else, leaving a live session on an
    /// account the server had already disabled (`AccountProfileService.java:140`, before it
    /// answers). Any app switch then ran `refreshIfSignedIn` — `user != nil`, so no early return —
    /// `/me` 401'd, the forced mint was refused `.userDisabled`, `AuthorizedTransport` mapped that
    /// to `.blocked`, and the user read "your account has been blocked" over the one verdict whose
    /// reason is the entire point. `RootView` then re-routed off `.signedOut` and the Firebase
    /// delete the OK button owed never ran at all: a disabled credential left on the device.
    ///
    /// So the teardown happens WITH the verdict — one delete, one sign-out, one `.signedOut` — and
    /// the flag is what keeps the message on screen across it.
    ///
    /// CF-A-55 (e): the delete names the account, so the session has to know who that is — as it
    /// always does in the app, where this screen only follows a `/me` that `start()` drove.
    @Test func anAgeIneligibleResponseTearsTheSessionDownWithTheVerdict() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(200, Self.pendingJSON), .json(422, #"{"code":"AGE_INELIGIBLE"}"#)])
        let running = Task { await fixture.session.start() }; defer { running.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while fixture.session.state.me == nil, ContinuousClock.now < deadline { await Task.yield() }
        fill(fixture.model)
        await fixture.model.submit()

        #expect(fixture.session.isAgeIneligible, "the terminal screen has nothing to render it")
        #expect(fixture.auth.operations == [.deleteUser],
                "the credential the server permanently refused outlived the verdict")
        #expect(await fixture.auth.currentUser() == nil)
        // `AccountStatusCenter.post` hops to the main actor, so the event lands a turn later.
        for _ in 0..<500 where fixture.status.pending == nil { await Task.yield() }
        #expect(fixture.status.consume()?.event == .signedOut, "the per-account holders were told nothing")

        #expect(fixture.model.state.profileSaved == false)
        #expect(fixture.model.state.error == nil, "the terminal screen is the message; no inline error")

        // And the foreground hook can no longer replace it: with no user there is nothing to
        // refresh, so no 401, no refused mint, no `.blocked`.
        let sentAfterVerdict = fixture.transport.sent.count
        await fixture.session.refreshIfSignedIn()
        #expect(fixture.transport.sent.count == sentAfterVerdict,
                "a foreground refresh went out over a session the verdict had ended")
        #expect(fixture.session.isAgeIneligible, "and the terminal screen survived it")
    }

    @Test func everyOtherProfileFailureIsSaveFailed() async {
        for response in [HTTPResponse.json(500, "{}"),
                         .failing(URLError(.notConnectedToInternet))] {
            let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                               responses: [response])
            fill(fixture.model)
            await fixture.model.submit()
            #expect(fixture.model.state.error == .saveFailed)
            #expect(fixture.model.nav == .idle)
            #expect(fixture.model.state.profileSaved == false)
        }
    }

    // MARK: - Stage 3 / M4: the two AccountError arms that had no consumer

    /// The 409 arm was a dead end BY CONSTRUCTION: the server says the form is already complete, so
    /// the only thing that could move the user on is a `/me` re-read — which this arm never issued.
    /// The screen repeated "couldn't save your profile" forever over a profile the backend had
    /// already accepted.
    @Test func aProfileAlreadyCompleted409RefreshesTheSessionAndMovesOn() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(409, "{}"), .json(200, Self.meJSON)])
        fill(fixture.model)

        await fixture.model.submit()

        #expect(fixture.model.state.error == nil, "the server agrees the form is done")
        #expect(fixture.model.nav == .main)
        #expect(fixture.session.state.me != nil, "nothing re-read /me, so the router could not move")
    }

    /// A Google form whose first POST landed with its answer lost: the 409 says the profile is done. It signs in
    /// with the password it sent, which the lost POST set, and re-sends nothing.
    @Test func aGoogle409SignsInWithThePasswordItSent() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(409, "{}"), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        await fixture.model.submit()

        #expect(auth.passwordSignIns == [["student@fitrah.test", "hunter2hunter2"]])
        #expect(profilePosts(fixture.transport).count == 1)
        #expect(fixture.model.nav == .main)
    }

    /// The 409's profile may have been completed without this password, so a refused sign-in is not a dead end: it
    /// moves on as any 409 does, and `RootView` routes off whatever session is left.
    @Test func aGoogle409WhoseSignInFailsMovesOnForTheSignedInOwner() async {
        let auth = FakeAuthClient(state: .signedIn(Self.googleUser))
        let fixture = make(auth: auth, responses: [.json(409, "{}"), .json(200, Self.meJSON)])
        await fixture.model.load()
        fill(fixture.model, password: "hunter2hunter2")

        auth.nextError = .wrongPassword
        await fixture.model.submit()

        #expect(fixture.model.state.error == nil)
        #expect(fixture.model.nav == .main)
    }

    /// The 403 is NOT the 409's shape. The backend already re-checks the Firebase RECORD
    /// (`AccountController.java:117`), so it means the record itself is unverified — a federated
    /// ID such as Apple's "at Work & School", say — and `/me` still answers `pending_profile`. The
    /// old arm re-read it and "moved on" to this same form: the spinner stopped on nothing, and
    /// every retry did the same. The screen has to SAY it.
    @Test func anEmailNotVerified403IsAVisibleSaveFailed() async {
        let unverified = AuthUser(uid: "fake-uid", email: "x1y2@privaterelay.appleid.com",
                                  isEmailVerified: false, providerIDs: ["apple.com"])
        let fixture = make(auth: FakeAuthClient(state: .signedIn(unverified)),
                           responses: [.json(403, #"{"code":"EMAIL_NOT_VERIFIED"}"#),
                                       .json(200, Self.pendingJSON)])
        fill(fixture.model)

        await fixture.model.submit()

        #expect(profilePosts(fixture.transport).count == 1)
        #expect(fixture.model.state.error == .saveFailed, "the refusal was silent")
        #expect(fixture.model.state.isLoading == false)
        #expect(fixture.model.state.profileSaved == false)
        #expect(fixture.model.nav == .idle)
    }

    /// The server refuses names the local gate lets through — an RLM, the ZWJ inside an emoji
    /// sequence, a control character, a URL (`AccountProfileService.validateDisplayName`) — with a
    /// 400 naming `displayName`. Read as "couldn't save your profile", nothing said WHICH answer
    /// to change; read as `.invalidName` (R2-C), it said "1–40 characters" about a name that is.
    @Test func aServerDisplayNameRefusalLandsOnTheNameField() async {
        let fixture = make(auth: FakeAuthClient(state: .signedIn(Self.passwordUser)),
                           responses: [.json(400, #"{"code":"VALIDATION","message":"displayName: zero-width or bidi-override characters not allowed"}"#)])
        fill(fixture.model, name: "Aisha\u{200F}")
        #expect(fixture.model.isFormValid, "the local gate refused the name, so the server was never asked")

        await fixture.model.submit()

        #expect(fixture.model.shownError == ShownError(error: .invalidNameCharacters, onField: true))
        #expect(BootstrapError.invalidNameCharacters.messageKey == "bootstrap_error_invalid_name_characters")
        #expect(fixture.model.state.isLoading == false)
        #expect(fixture.model.nav == .idle)
    }
}
