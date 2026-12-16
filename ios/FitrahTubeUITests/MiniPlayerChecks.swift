import XCTest

/// The mini player's behaviours a unit test cannot see: one player across minimize, browsing, expand and an iPad window
/// resize; ✕ stops it; the edge swipe on the expanded player leaves the tab's stack alone; a finite list ends above the
/// window. Fixture container and player, no network: `-fitrah-fake-player-long` plays the fixture clip for 10 minutes,
/// so `player.debugRoute`'s clock shows "still playing" and "not restarted". Opt-in, like `SinglePlayerChecks`:
///
///     TEST_RUNNER_FITRAH_PLAYER_CHECKS=1 xcodebuild test-without-building -project ios/FitrahTube.xcodeproj \
///       -scheme FitrahTube -derivedDataPath ios/DerivedData -testPlan FitrahTubeUITests \
///       -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:FitrahTubeUITests/MiniPlayerChecks
final class MiniPlayerChecks: XCTestCase {
    private static let video = "fixture-video"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FITRAH_PLAYER_CHECKS"] == "1",
                          "opt-in: FITRAH_PLAYER_CHECKS=1")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testMinimizeKeepsPlaying() throws {
        let app = openPlayer()
        let before = try time(app)
        let box = app.otherElements["player.videoBox"]
        let down = box.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        down.press(forDuration: 0.05, thenDragTo: down.withOffset(CGVector(dx: 0, dy: 450)))
        XCTAssertTrue(app.descendants(matching: .any)["player.mini"].waitForExistence(timeout: 5), "dragging down did not minimize")
        assertOnePlayerPlaying(app, from: before)
    }

    func testBrowseWhileMinimized() throws {
        let app = openPlayer()
        let before = try time(app)
        minimize(app)
        for tab in ["Videos", "Channels"] {   // the tab bar and the iPad rail alike
            let button = app.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "no \(tab) tab")
            button.tap()
        }
        // A link, not a Channels row: the fixture catalog's rows are all videos. It pushes onto the Channels tab. Through
        // the system, not `app.open`, which launches the app again (measured: the clock restarted from 0).
        XCUIDevice.shared.system.open(URL(string: "albunyaantube://channel/UCmMcOjsVehVlEOteyrhjI2Q")!)
        XCTAssertTrue(app.descendants(matching: .any)["channel.tab.videos"].waitForExistence(timeout: 20), "the channel never opened")
        XCTAssertTrue(app.descendants(matching: .any)["player.mini"].exists, "the mini window left while browsing")
        assertOnePlayerPlaying(app, from: before)
    }

    /// The probe lives in the player, so it leaves with it; the next video opened is then the only player playing.
    func testMiniCloseStops() throws {
        let app = openPlayer()
        minimize(app)
        app.buttons["player.mini.close"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.mini"].waitForNonExistence(timeout: 5), "✕ left the mini window")
        XCTAssertTrue(probe(app).waitForNonExistence(timeout: 5), "✕ left the player mounted")
        let card = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "s1-0")).firstMatch   // Home
        XCTAssertTrue(card.waitForExistence(timeout: 20), "Home's card s1-0 never appeared")
        card.tap()
        XCTAssertTrue(waitPlaying(app) { !$0.hasPrefix("video=\(Self.video);") }, "the next video never played\n\(probes(app))")
        assertOnePlayerPlaying(app, from: 0)
    }

    /// iPad (the simulator's iPhone has no inline PiP button): ✕ on the mini window ends a live PiP window too (owner
    /// ruling 2026-12-16); minimizing leaves it playing. The PiP window is SpringBoard's.
    func testMiniCloseEndsPiP() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the simulator's iPhone has no inline PiP button")
        let app = openPlayer()
        // At 15 % height: a centre tap hits AVKit's Play/Pause. The controls hide again within seconds.
        app.otherElements["player.videoBox"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        let pipButton = app.buttons["PIP Button"]
        XCTAssertTrue(pipButton.waitForExistence(timeout: 2), "no inline PiP button")
        pipButton.tap()
        let pip = XCUIApplication(bundleIdentifier: "com.apple.springboard").windows["PIP-SBInteractionPassThroughView"]
        XCTAssertTrue(pip.waitForExistence(timeout: 10), "PiP never started")
        // Drag down: in Arabic the PiP window docks over the ⌄ (Task 5 finding C).
        let box = app.otherElements["player.videoBox"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        box.press(forDuration: 0.05, thenDragTo: box.withOffset(CGVector(dx: 0, dy: 450)))
        XCTAssertTrue(app.descendants(matching: .any)["player.mini"].waitForExistence(timeout: 5), "no mini window")
        assertOnePlayerPlaying(app, from: 0)
        XCTAssertTrue(pip.exists, "minimizing ended PiP")
        app.buttons["player.mini.close"].tap()
        XCTAssertTrue(probe(app).waitForNonExistence(timeout: 5), "✕ left the player mounted")
        XCTAssertTrue(pip.waitForNonExistence(timeout: 5), "✕ left the PiP window up")
    }

    func testEdgeSwipeOnExpandedPlayerDoesNotPopTab() { edgeSwipeLeavesTheChannel(language: "en", locale: "en_US") }

    func testEdgeSwipeOnExpandedPlayerDoesNotPopTabInArabic() { edgeSwipeLeavesTheChannel(language: "ar", locale: "ar") }

    func testTapMiniExpands() throws {
        let app = openPlayer()
        let before = try time(app)
        minimize(app)
        app.descendants(matching: .any)["player.mini"].tap()
        XCTAssertTrue(app.buttons["player.minimize"].waitForExistence(timeout: 5), "tapping the mini window did not expand it")
        assertOnePlayerPlaying(app, from: before)
    }

    /// Owner 2026-12-16 (as YouTube's floating player): the mini window goes to the corner it is dragged to, playing on;
    /// thrown off the side, it closes.
    func testMiniDragsToAnyCornerAndOffTheSide() throws { try dragsToAnyCorner(language: "en", locale: "en_US") }

    /// In Arabic the window starts at the bottom left (trailing) and goes to the top right all the same.
    func testMiniDragsToAnyCornerInArabic() throws { try dragsToAnyCorner(language: "ar", locale: "ar") }

    private func dragsToAnyCorner(language: String, locale: String) throws {
        let rtl = language == "ar"
        let app = openPlayer(language: language, locale: locale)
        let at = try time(app)
        minimize(app)
        let mini = app.descendants(matching: .any)["player.mini"]
        let start = mini.frame
        let centre = mini.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // The opposite side's top corner: the top left, the top right in Arabic.
        let across = app.coordinate(withNormalizedOffset: CGVector(dx: rtl ? 0.85 : 0.15, dy: 0.15))
        centre.press(forDuration: 0.1, thenDragTo: across, withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(waitUntil { abs(mini.frame.midX - start.midX) > 100 && mini.frame.minY < start.minY - 100 },
                      "the mini window never moved across and up: \(mini.frame) from \(start)")
        let moved = mini.frame
        if rtl {
            XCTAssertGreaterThan(moved.maxX, app.frame.width * 3 / 4, "not in the top right: \(moved)")
        } else {
            XCTAssertLessThan(moved.minX, app.frame.width / 4, "not in the top left: \(moved)")
        }
        XCTAssertLessThan(moved.minY, app.frame.height / 4, "not in a top corner: \(moved)")
        _ = assertOnePlayerPlaying(app, from: at)
        let fling = mini.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        fling.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: rtl ? 0.02 : 0.98, dy: 0.15)),
                    withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(probe(app).waitForNonExistence(timeout: 5), "thrown off the side, the player stayed")
    }

    /// Owner 2026-12-16 (as YouTube and Netflix): Home over the playing mini window floats the video. iPad only: the
    /// simulator's iPhone has no PiP.
    func testLeavingTheAppFloatsTheMiniWindow() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the simulator's iPhone has no PiP")
        let app = openPlayer()
        _ = try time(app)
        minimize(app)
        XCUIDevice.shared.press(.home)
        let pip = XCUIApplication(bundleIdentifier: "com.apple.springboard").windows["PIP-SBInteractionPassThroughView"]
        XCTAssertTrue(pip.waitForExistence(timeout: 10), "leaving the app did not float the video")
        app.activate()
        XCTAssertTrue(probe(app).waitForExistence(timeout: 10), "coming back lost the player")
    }

    /// Owner 2026-12-16: the ⌄ took AVKit's fullscreen button's corner, and the player's own button stands in. Going in and
    /// out plays on, on the iPad too (AVKit's own fullscreen paused on its exit there). An iPhone turns and turns back.
    func testFullscreenButtonPlaysOn() throws {
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = openPlayer()
        var at = try time(app)
        app.buttons["player.fullscreenEnter"].tap()
        XCTAssertTrue(app.buttons["player.fullscreenExit"].waitForExistence(timeout: 10), "never went fullscreen")
        at = assertOnePlayerPlaying(app, from: at)
        app.buttons["player.fullscreenExit"].tap()
        XCTAssertTrue(app.buttons["player.fullscreenEnter"].waitForExistence(timeout: 10), "never left fullscreen")
        XCTAssertTrue(waitUntil { app.frame.width < app.frame.height || UIDevice.current.userInterfaceIdiom == .pad },
                      "the iPhone never turned back upright")
        at = assertOnePlayerPlaying(app, from: at)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        // Held sideways, the exit stays out: the screen keeps the phone's way, and no turn re-enters.
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["player.fullscreenExit"].waitForExistence(timeout: 10), "sideways never went fullscreen")
        app.buttons["player.fullscreenExit"].tap()
        XCTAssertTrue(app.buttons["player.fullscreenEnter"].waitForExistence(timeout: 10), "never left fullscreen sideways")
        XCTAssertFalse(waitUntil(timeout: 4) { app.buttons["player.fullscreenExit"].exists }, "the exit re-entered")
        XCTAssertGreaterThan(app.frame.width, app.frame.height, "the exit turned a phone held sideways upright")
        assertOnePlayerPlaying(app, from: at)
    }

    /// Owner 2026-12-16: a saved video played in the app minimizes like any other. The seeded completed row's file is the
    /// 2 s fixture, so this reads the probe's saved-copy flag and clock, not a long play: the mini window keeps the same
    /// player on the saved copy, its Play plays it there, and a tap expands it.
    func testSavedVideoMinimizes() throws {
        let app = launch(["-fitrah-seed-offline", "-fitrah-seed-offline-file", "-fitrah-route", "offline"])
        let open = app.buttons.matching(NSPredicate(format: "label == %@ AND value CONTAINS %@", "Open", "Seeded Lecture")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 20), "no saved row to open")
        open.tap()
        XCTAssertTrue(waitUntil(timeout: 20) { self.probes(app).contains { $0.contains("offline=true") && (Self.field("time", in: $0) ?? 0) >= 1 } },
                      "the saved copy never played\n\(probes(app))")
        let before = try time(app)
        minimize(app)
        let saved = probes(app)
        XCTAssertEqual(saved.count, 1, "not one player\n\(saved)")
        XCTAssertTrue(saved.first?.contains("offline=true") == true, "the mini window left the saved copy\n\(saved)")
        XCTAssertGreaterThanOrEqual(try time(app), before, "minimizing restarted the saved video")
        let playPause = app.buttons["player.mini.playPause"]
        XCTAssertTrue(waitUntil { self.probes(app).first.flatMap { Self.field("playing", in: $0) } == 0 }, "the 2 s clip never ended")
        playPause.tap()
        XCTAssertTrue(waitUntil { self.probes(app).first.flatMap { Self.field("playing", in: $0) } == 1 },
                      "the mini's Play did not play the saved copy\n\(probes(app))")
        app.descendants(matching: .any)["player.mini"].tap()
        XCTAssertTrue(app.buttons["player.minimize"].waitForExistence(timeout: 5), "tapping the mini window did not expand it")
        XCTAssertTrue(probes(app).first?.contains("offline=true") == true, "expanding left the saved copy\n\(probes(app))")
    }

    /// A finite playlist (one page of 20) longer than the screen: its last row ends above the window, and without the
    /// window the list's end comes down by at least the window's height, so the room went with it.
    func testListEndsAboveMini() throws {
        let app = launch(["-fitrah-fake-player-queue", "-fitrah-fake-browse-pages", "1", "20",
                          "-fitrah-route", "playlist", "PLfixture", "Fixture Playlist"])
        let first = app.descendants(matching: .any)["playlist.row.1"]
        XCTAssertTrue(first.waitForExistence(timeout: 20), "the playlist never listed its rows")
        first.tap()
        minimize(app)
        let mini = app.descendants(matching: .any)["player.mini"], window = mini.frame
        let last = app.descendants(matching: .any)["playlist.row.20"]
        scrollToEnd(app, last)
        let withMini = last.frame
        print("MINIPLAYER list end: last=\(withMini) mini=\(window)")
        XCTAssertLessThanOrEqual(withMini.maxY, window.minY, "the last row ends under the mini window")
        app.buttons["player.mini.close"].tap()
        XCTAssertTrue(mini.waitForNonExistence(timeout: 5))
        scrollToEnd(app, last)
        print("MINIPLAYER list end without the mini: last=\(last.frame)")
        XCTAssertGreaterThanOrEqual(last.frame.maxY - withMini.maxY, window.height, "the end room stayed after ✕")
    }

    /// F3: on a phone the mini window is 45 % of the screen's short edge, the same size turned (Android `miniWidth`). In
    /// landscape it was 45 % of the long side, and covered most of the room above the tab bar.
    func testMiniSizeFollowsTheShortEdge() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "a fixed 320 pt on iPad")
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = openPlayer()
        minimize(app)
        let mini = app.descendants(matching: .any)["player.mini"], portrait = mini.frame
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil { app.frame.width > app.frame.height }, "the app never turned")
        XCTAssertTrue(mini.exists, "turning the phone took the mini window away")
        XCTAssertTrue(waitForSettled { mini.frame }, "the mini window never settled")
        let landscape = mini.frame, short = min(app.frame.width, app.frame.height)
        print("MINIPLAYER short edge: app=\(app.frame) portrait=\(portrait) landscape=\(landscape)")
        XCTAssertLessThanOrEqual(landscape.width, 0.45 * short + 1, "the landscape mini is wider than 45 % of the short edge")
        XCTAssertEqual(landscape.width, portrait.width, accuracy: 0.1 * portrait.width, "turned, the mini changed size")
    }

    /// F5: the keyboard is not the tab bar. With it up on Search the mini window stays where it was, above the bar. Needs
    /// the software keyboard on screen, else skipped: the Simulator app running, with its hardware keyboard off (a
    /// headless simulator has one, and keeps the software keyboard off screen):
    ///
    ///     defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false && open -g -a Simulator
    func testKeyboardLeavesTheMiniInPlace() throws {
        let app = openPlayer()
        minimize(app)
        let mini = app.descendants(matching: .any)["player.mini"], before = mini.frame
        app.buttons["Search"].firstMatch.tap()   // Search focuses its field on appear
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "no keyboard on Search")
        XCTAssertTrue(waitForSettled { keyboard.frame }, "the keyboard never settled")
        print("MINIPLAYER keyboard: before=\(before) with=\(mini.frame) keyboard=\(keyboard.frame) app=\(app.frame)")
        try XCTSkipUnless(keyboard.frame.minY < app.frame.maxY,
                          "the software keyboard is off screen: run the Simulator app with its hardware keyboard off (see the doc comment)")
        XCTAssertEqual(mini.frame, before, "the keyboard moved the mini window")
    }

    /// iPad: the window resized across 600 pt (rail ↔ tab bar) and back, by dragging its bottom-trailing corner, the way
    /// a user resizes on iPadOS 26. One player playing throughout, its clock never going back.
    func testIPadSplitResizeKeepsOnePlayer() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "a window resize is the iPad's")
        addTeardownBlock { Self.resizeWindow(to: CGVector(dx: 1, dy: 1)) }   // the window keeps its size across launches
        let app = openPlayer()
        let rail = app.descendants(matching: .any)["navigationRail"]
        XCTAssertTrue(rail.exists, "no rail before the resize")
        var before = try time(app)
        Self.resizeWindow(to: CGVector(dx: 0.45, dy: 0.7))
        XCTAssertTrue(rail.waitForNonExistence(timeout: 10), "the window never went under 600 pt: \(app.frame)")
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10), "no tab bar under 600 pt")
        print("MINIPLAYER compact window=\(app.frame)")
        before = assertOnePlayerPlaying(app, from: before)
        Self.resizeWindow(to: CGVector(dx: 1, dy: 1))
        XCTAssertTrue(rail.waitForExistence(timeout: 10), "the window never came back over 600 pt: \(app.frame)")
        print("MINIPLAYER regular window=\(app.frame)")
        assertOnePlayerPlaying(app, from: before)
    }

    // MARK: - Helpers

    private func launch(_ extra: [String], language: String = "en", locale: String = "en_US") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-fitrah-fake-container", "-fitrah-fake-auth", "active", "-theme", "light",
                               "-onboarding_completed", "YES", "-AppleLanguages", "(\(language))", "-AppleLocale", locale,
                               "-fitrah-fake-player", "-fitrah-fake-player-long", "-fitrah-route-probe", "YES"] + extra
        app.launch()
        return app
    }

    private func openPlayer(language: String = "en", locale: String = "en_US") -> XCUIApplication {
        let app = launch(["-fitrah-route", "player", Self.video], language: language, locale: locale)
        XCTAssertTrue(waitPlaying(app) { $0.hasPrefix("video=\(Self.video);") }, "the fixture never played\n\(probes(app))")
        return app
    }

    private func minimize(_ app: XCUIApplication) {
        let arrow = app.buttons["player.minimize"]
        XCTAssertTrue(arrow.waitForExistence(timeout: 20), "no player")
        arrow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["player.mini"].waitForExistence(timeout: 5), "no mini window")
    }

    /// From the screen's very edge (`ShortsGestureChecks.edgeSwipe`): the pop edge is the leading one, the right in
    /// Arabic. Then the ⌄ still minimizes (the player stayed open) and the channel the player was opened from is there.
    private func edgeSwipeLeavesTheChannel(language: String, locale: String) {
        let app = launch(["-fitrah-fake-browse-pages", "3", "6", "-fitrah-route", "channel", "UCfixturechannel", "Fixture Channel"],
                         language: language, locale: locale)
        let row = app.descendants(matching: .any)["channel.videos.row.video-0-0"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "no channel videos")
        row.tap()
        XCTAssertTrue(app.buttons["player.minimize"].waitForExistence(timeout: 20), "no player")
        let rtl = language == "ar"
        app.coordinate(withNormalizedOffset: CGVector(dx: rtl ? 0.995 : 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: rtl ? 0.1 : 0.9, dy: 0.5)))
        let tab = app.descendants(matching: .any)["channel.tab.videos"]
        XCTAssertTrue(waitForSettled { tab.exists ? tab.frame : .zero }, "the screen never settled after the edge swipe")
        minimize(app)
        XCTAssertTrue(tab.exists && tab.isHittable, "the edge swipe popped the channel under the player (\(language))")
    }

    /// Drags iPadOS 26's resize grabber (SpringBoard's, at the window's bottom-right corner) to `point` of the screen.
    private static func resizeWindow(to point: CGVector) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let grabber = springboard.otherElements["resize-grabber"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 5), "no resize grabber")
        grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.5, thenDragTo: springboard.coordinate(withNormalizedOffset: point))
        XCTAssertTrue(waitForSettled { grabber.exists ? grabber.frame : .zero }, "the window never settled after the resize")
    }

    private func scrollToEnd(_ app: XCUIApplication, _ last: XCUIElement) {
        for _ in 0..<20 where !(last.exists && last.isHittable) { app.swipeUp() }
        app.swipeUp(); app.swipeUp()
        XCTAssertTrue(last.exists, "never reached the list's end")
        XCTAssertTrue(waitForSettled { last.frame }, "the list never stopped scrolling")
    }

    /// Five samples a second apart: exactly one player playing, the same clock never going back past `from` and moving
    /// on. Returns the last time read.
    @discardableResult
    private func assertOnePlayerPlaying(_ app: XCUIApplication, from: Int) -> Int {
        var samples: [String] = [], last = from
        for _ in 0..<5 {
            Thread.sleep(forTimeInterval: 1)
            samples.append(probes(app).joined(separator: " | "))
        }
        print("MINIPLAYER from=\(from) samples:\n" + samples.joined(separator: "\n"))
        let times = samples.compactMap { Self.field("time", in: $0) }
        XCTAssertTrue(samples.allSatisfy { Self.field("playing", in: $0) == 1 }, "not exactly one player playing:\n\(samples)")
        XCTAssertEqual(times.count, samples.count, "a sample had no probe:\n\(samples)")
        XCTAssertEqual(times, times.sorted(), "the clock went back:\n\(samples)")
        if let first = times.first, let end = times.last {
            XCTAssertGreaterThanOrEqual(first, from, "restarted: \(from) -> \(first)")
            XCTAssertGreaterThan(end, first, "the clock stood still:\n\(samples)")
            last = end
        }
        return last
    }

    private func time(_ app: XCUIApplication) throws -> Int {
        try XCTUnwrap(probes(app).first.flatMap { Self.field("time", in: $0) }, "no probe\n\(probes(app))")
    }

    private func probe(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["player.debugRoute"] }

    private func probes(_ app: XCUIApplication) -> [String] {
        app.descendants(matching: .any).matching(identifier: "player.debugRoute").allElementsBoundByIndex
            .compactMap { $0.value as? String }
    }

    static func field(_ name: String, in probe: String) -> Int? {
        probe.components(separatedBy: CharacterSet(charactersIn: ";|"))
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(name + "=") }
            .flatMap { Int($0.trimmingCharacters(in: .whitespaces).dropFirst(name.count + 1)) }
    }

    /// A matching probe reports a clock of at least 3 s that is still moving.
    private func waitPlaying(_ app: XCUIApplication, timeout: TimeInterval = 30,
                             _ matches: @escaping (String) -> Bool) -> Bool {
        func time() -> Int? { probes(app).first(where: matches).flatMap { Self.field("time", in: $0) } }
        var t0 = 0
        guard waitUntil(timeout: timeout, { t0 = time() ?? 0; return t0 >= 3 }) else { return false }
        return waitUntil(timeout: 5) { (time() ?? 0) > t0 }
    }
}

/// Waits until `condition` holds, polled by XCTest's predicate expectation (AGENTS.md: no sleeps in tests).
func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
    let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
    return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
}

/// Waits until `frame` reads the same twice running: an animation (a turn, a scroll, the keyboard, a resize) has ended.
func waitForSettled(timeout: TimeInterval = 10, _ frame: @escaping () -> CGRect) -> Bool {
    var last = CGRect.null
    return waitUntil(timeout: timeout) {
        let now = frame()
        defer { last = now }
        return now == last
    }
}
