# Mini Player — iOS Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Dragging the regular player down shrinks it into a floating window at the bottom trailing corner. It keeps playing while the user browses, and an ✕ closes it.

**Architecture:**
- `.player` routes stop being appended to a tab's `NavigationStack` path.
- `Router` gets a `nowPlaying` slot (args + minimized flag). `MainShellView` draws one `PlayerScreen` for it in a layer outside `layoutBody`. That layer survives tab switches and the TabView ↔ rail swap across 600 pt.
- Minimize and expand change only the frame and modifiers of that one view, so `AVPlayerViewController` and its `AVPlayer` are never rebuilt.

**Tech Stack:** SwiftUI (iOS 18.0 target), `@Observable` Router, AVKit, `UIGestureRecognizerRepresentable` (iOS 18), Swift Testing for unit tests, XCTest UI tests.

**Spec:** `docs/superpowers/specs/2026-12-14-mini-player-design.md`

**Owner rulings after this plan (2026-12-15/16), which override the task text below:**
- There is no separate minimize bar. The ⌄ sits on the video, below AVKit's top-start buttons (AVKit has no API to hide its own buttons or to report whether they show), and stays visible while the player is expanded. The video fills the old bar's space.
- ✕ ends a live PiP window. So do replacing the video and opening a Short.
- The phone mini window is 45 % of the shell's short edge (the same size turned), not of its width.

## Global Constraints

- iPhone and iPad (iOS has no TV target). No new dependencies.
- RTL: use `.trailing`/`.leading` only. The mini window is bottom trailing, which SwiftUI flips for Arabic.
- ✕, play/pause and minimize have localized labels (en/ar/nl) and hit targets ≥ 44 pt.
- Strings come only from `Localizable.xcstrings`. It is generated from the Android `values*/strings.xml` by `python3 ios/scripts/convert-strings.py`; `test.sh` runs `--check`.
- No YouTube naming in any user-visible text.
- The expanded player keeps today's look: video, metadata and Up next, with the tab bar or rail still visible. Fullscreen still covers everything.
- Unit test gate: `IPAD_SIM="" ios/scripts/test.sh` from the repo root (iPhone 17). The full gate with the iPad also runs `ios/scripts/test.sh`.
- Commit format: `[PREFIX]: Description` (≤50 chars), with the session's Co-Authored-By/Claude-Session trailer.

## Review Focus

1. **Sign-out with a mini player.** `RootView.didRoute(to: .signIn)` must clear `router.nowPlaying`, not only pop paths; otherwise the next account sees the old video. Test in Task 1.
2. **Crossing 600 pt (iPad Split View resize) while playing.** The same `AVPlayer` must keep playing, with no second player and no restart. That is the whole point of putting the layer outside `layoutBody`. UI check in Task 4.
3. **The edge swipe on the expanded player.** It must not pop the hidden tab stack underneath. UI test in Task 4, with the fix decided there.
4. **Cast while minimized.** The shell's cast strip must not stack with the mini window; the strip hides while `nowPlaying != nil`. Test in Task 2.
5. **A Short opened from any path** (Up next, channel Shorts tab, deep link, Shorts overlay). Every `.shorts` goes through `Router.show`, which clears the slot. Test in Task 1.
6. **Lists under the mini window** (Android 1.0.14 lesson): the last item of every vertical list must scroll clear of the mini; lists that already end behind the tab bar on iPhone are the same bug. Task 3 + Task 4 check 7.

---

## File Structure

| File | Responsibility |
|---|---|
| Modify `FitrahTube/App/Router.swift` | `NowPlaying` slot; `show` fills it; non-player routes, tab select and reselect step aside; `.shorts` clears it |
| Modify `FitrahTube/App/RootView.swift:135-146` | Sign-out closes the slot |
| Create `FitrahTube/Features/Player/MiniDrag.swift` | Pure release decision + `MiniDragRecognizer` (`UIGestureRecognizerRepresentable`, pan) |
| Create `FitrahTube/Features/Player/PlayerLayer.swift` | Positions the one `PlayerScreen`: expanded / mini frame, top minimize bar, drag offset |
| Modify `FitrahTube/Features/Shell/MainShellView.swift` | Mount `PlayerLayer` in the top `ZStack`; measure the tab bar inset; hide the cast strip while the slot is filled; `.player` destination → shared builder |
| Modify `FitrahTube/Features/Player/PlayerScreen.swift` | Read `\.playerMinimized`; hide metadata and Up next when minimized; mini controls overlay; drag on the video box; drop the inert `.toolbar` line |
| Modify `FitrahTube/Features/Player/PlayerHostView.swift` | `showsPlaybackControls = !minimized` |
| Modify `android/app/src/main/res/values{,-ar,-nl}/strings.xml` (if absent) + regenerate `FitrahTube/Resources/Localizable.xcstrings` | `player_action_close` |

Tests go under `ios/FitrahTubeTests/` (Swift Testing) and `ios/FitrahTubeUITests/` (XCTest).

---

### Task 1: Router owns the now-playing slot

**Files:**
- Modify: `FitrahTube/App/Router.swift`, `FitrahTube/App/RootView.swift`
- Test: `FitrahTubeTests/RouterTests.swift`, `FitrahTubeTests/ShortsDetectorTests.swift:99-160`, `FitrahTubeTests/RootViewDestinationTests.swift:205-222`

**Interfaces — Produces:**
```swift
struct NowPlaying: Equatable { var args: PlayerArgs; var minimized: Bool }
// on Router:
private(set) var nowPlaying: NowPlaying?
func minimizePlayer()   // expanded -> minimized; else no-op
func expandPlayer()     // minimized -> expanded; else no-op
func closePlayer()      // nowPlaying = nil
```

- [ ] **Step 1: Write the failing tests** in `RouterTests.swift`. Use the existing `Router()` and `PlayerArgs(videoId:)` fixtures from the file.
  ```swift
  @Test func openingAVideoFillsTheSlotNotThePath()          // push(.player(a), playback: true) -> nowPlaying == NowPlaying(args: a, minimized: false); paths[.home] == []
  @Test func openingAnotherVideoReplacesTheMiniPlayer()     // open a, minimizePlayer(), open b -> nowPlaying == (b, false)
  @Test func openingTheSameVideoOnlyExpands()               // open a, minimize, open a -> (a, false); a player in `players` is NOT paused
  @Test func pushingAScreenWhileExpandedMinimizes()         // open a, push(.categories) -> nowPlaying?.minimized == true; paths[.home] == [.categories]
  @Test func pushingAScreenWhileMinimizedLeavesItMinimized()
  @Test func selectingATabWhileExpandedMinimizes()          // open a, select(.channels) -> minimized, selectedTab == .channels
  @Test func reselectingWhileExpandedMinimizesAndKeepsItsAction() // open a on .home with paths[.home] == [.categories]; reselect(.home) == .popToRoot; minimized
  @Test func openingAShortClosesThePlayer()                 // open a, push(.shorts(s)) -> nowPlaying == nil; paths[.home] == [.shorts(s)]
  @Test func closeEmptiesTheSlot()
  ```
  Then update the existing tests:
  - `shellDidAppear…` (:52-63) now expects `nowPlaying?.args == args` and `paths[.home] == []`.
  - `openingAVideoPausesThePlayersAlreadyPlaying` (:114-125), `.player` case: unchanged expectation (players paused). It still holds, because `show` keeps the pause.
  - `ShortsDetectorTests` (:99-160): each `paths[.home] == [.player(x)]` becomes `nowPlaying?.args == x && paths[.home] == []`.
  - `RootViewDestinationTests` (:205-222): add `#expect(router.nowPlaying == nil)` after sign-out, with the slot filled beforehand.

- [ ] **Step 2: Run them to verify they fail.**
Run: `IPAD_SIM="" ios/scripts/test.sh`
Expected: build FAIL (`nowPlaying` undefined).

- [ ] **Step 3: Implement in `Router`.**
  - **`show(_:on:)` (:111-127):**
    - `.player(args)`:
      - If `nowPlaying?.args.videoId == args.videoId && nowPlaying?.args.offlineItemId == args.offlineItemId`, set `nowPlaying?.minimized = false` and return, with no pause.
      - Otherwise keep the existing `userAskedToPlay()`, pause-all and `heldByOpen` lines, then `nowPlaying = NowPlaying(args: args, minimized: false)`. Do not append.
      - The `on tab:` value still selects nothing for the player; `openVideo`'s depth guard is unchanged.
    - `.shorts`: existing lines, plus `nowPlaying = nil` before the append.
    - Any other route: `minimizePlayer()`, then the existing append.
  - **`select(_:)` and `reselect(_:)`:** call `minimizePlayer()` first, then run the existing logic unchanged.
  - **`RootView.didRoute`:** after the `popToRoot` loop, call `router.closePlayer()`.

- [ ] **Step 4: Run them to verify they pass.** Same command; expected PASS (all suites).

- [ ] **Step 5: Commit** `[FEAT]: Router holds the now-playing slot`

---

### Task 2: The shell draws the player layer (expanded only)

**Files:**
- Create: `FitrahTube/Features/Player/PlayerLayer.swift`
- Modify: `FitrahTube/Features/Shell/MainShellView.swift`, `FitrahTube/Features/Player/PlayerScreen.swift:57-60`
- Test: `FitrahTubeTests/MainShellRoutingTests.swift:51-71`, plus a new `FitrahTubeTests/PlayerLayerTests.swift`

**Interfaces:**
- Consumes: `Router.nowPlaying`, `Router.isFullscreen`, `Router.minimizePlayer()`.
- Produces:
  - `static func MainShellView.playerScreen(for args: PlayerArgs, container: AppContainer) -> PlayerScreen`. It is the existing `.player` destination body (:217-221) moved out; the `.player` destination case calls it.
  - `struct PlayerLayer: View { let nowPlaying: NowPlaying; let tabBarInset: CGFloat }`.
  - `@Entry var playerMinimized: Bool = false`, defined in `PlayerLayer.swift`.
  - `static func PlayerLayer.miniSize(shellWidth: CGFloat, widthClass: WidthClass) -> CGSize`.

- [ ] **Step 1: Write the failing tests.**
  - `MainShellRoutingTests.thePlayerRouteOpensAFullySavedVideoLocally`: reflect `MainShellView.playerScreen(for:container:)` instead of `destination(for: .player)`. Same assertion on `args.offlineItemId`.
  - `PlayerLayerTests`:
    ```swift
    @Test func miniIsAboutHalfThePhoneWidthAt16By9() { let s = PlayerLayer.miniSize(shellWidth: 400, widthClass: .compact); #expect(s.width == 180); #expect(s.height == 101.25) }
    @Test func miniIsFixedOnIPad() { #expect(PlayerLayer.miniSize(shellWidth: 1000, widthClass: .regular) == CGSize(width: 320, height: 180)) }
    @Test func castStripHidesWhileThePlayerExists()   // the strip's show condition: extract it as `static func MainShellView.showsCastStrip(sessionActive:isSelected:fullscreen:playerOpen:) -> Bool` and assert it is false when playerOpen
    ```

- [ ] **Step 2: Run them to verify they fail.** `IPAD_SIM="" ios/scripts/test.sh`. Expected: build FAIL.

- [ ] **Step 3: Implement.**
  - **`MainShellView` body (:42-53):** after the rail, add `if let nowPlaying = router.nowPlaying { PlayerLayer(nowPlaying: nowPlaying, tabBarInset: tabBarInset) }`.
  - **Tab bar inset:** `@State private var tabBarInset: CGFloat = 0`. It is measured inside `navigationStack(for:)` on the root view, for the selected tab only, with `.onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { if tab == router.selectedTab { tabBarInset = $0 } }`.
  - **Cast strip:** the condition (:147-160) becomes `showsCastStrip(sessionActive:isSelected:fullscreen:playerOpen: router.nowPlaying != nil)`.
  - **`PlayerLayer` (expanded):**
    - `VStack(spacing: 0) { minimizeBar; MainShellView.playerScreen(for: nowPlaying.args, container:).id(nowPlaying.args) }` on `Color.background`.
    - It fills the shell, with the bottom ending `tabBarInset` above the shell's bottom safe area edge. Use `.padding(.bottom, tabBarInset)` on a view that ignores the bottom safe area; the builder verifies visually that it ends exactly at the tab bar's top. It is leading-inset by the rail width when the rail shows, like `layoutBody`'s `.safeAreaPadding(.leading, railInset)`.
    - `minimizeBar`: 44 pt tall. A leading `Button { router.minimizePlayer() }` with SF Symbol `chevron.down`, `accessibilityLabel("player_action_minimize")` and identifier `player.minimize`.
    - When `router.isFullscreen`: no `minimizeBar`, no bottom padding, `.ignoresSafeArea()`.
  - **`PlayerScreen.swift:60`:** delete the `.toolbar(... for: .navigationBar, .tabBar)` line and its comment (:57-59). The view is no longer inside a `NavigationStack`, so the line is inert.

- [ ] **Step 4: Run them to verify they pass.** Same command; expected PASS.

- [ ] **Step 5: Run the existing player UI checks**, which open the player through `-fitrah-route player`. Expected: PASS.
  Run the Task 4 Step 2 command with `-only-testing:FitrahTubeUITests/SinglePlayerChecks` instead of `MiniPlayerChecks`.

- [ ] **Step 6: Commit** `[FEAT]: Player draws in a shell layer`

---

### Task 3: Mini mode, mini controls and drag

**Files:**
- Create: `FitrahTube/Features/Player/MiniDrag.swift`
- Modify: `FitrahTube/Features/Player/PlayerLayer.swift`, `PlayerScreen.swift`, `PlayerHostView.swift`, `android/app/src/main/res/values{,-ar,-nl}/strings.xml`, `FitrahTube/Resources/Localizable.xcstrings` (generated)
- Test: `FitrahTubeTests/MiniDragTests.swift`

**Interfaces:**
- Consumes: `PlayerLayer`, `\.playerMinimized` and the Router API from Tasks 1-2.
- Produces:
  ```swift
  enum MiniDrag {
      enum Outcome: Equatable { case minimize, expand, close, stay }
      static func expandedRelease(dy: CGFloat, travel: CGFloat, velocityY: CGFloat, fling: CGFloat) -> Outcome
      static func miniRelease(dx: CGFloat, dy: CGFloat, width: CGFloat, height: CGFloat,
                              velocityX: CGFloat, velocityY: CGFloat, fling: CGFloat) -> Outcome
      static let fling: CGFloat = 1000   // pt/s
  }
  struct MiniDragRecognizer: UIGestureRecognizerRepresentable { let minimized: Bool; let onChange: (CGSize) -> Void; let onEnd: (MiniDrag.Outcome) -> Void }
  @Entry var playerDrag: MiniDragRecognizer? = nil   // supplied by PlayerLayer, attached by PlayerScreen to the video box
  ```

- [ ] **Step 1: Write the failing tests** in `MiniDragTests.swift`. They use the same cases and values as the Android plan, so both apps behave the same:
  ```swift
  #expect(MiniDrag.expandedRelease(dy: 301, travel: 900, velocityY: 0, fling: 1000) == .minimize)
  #expect(MiniDrag.expandedRelease(dy: 299, travel: 900, velocityY: 0, fling: 1000) == .stay)
  #expect(MiniDrag.expandedRelease(dy: 50, travel: 900, velocityY: 1001, fling: 1000) == .minimize)
  #expect(MiniDrag.expandedRelease(dy: 50, travel: 900, velocityY: -2000, fling: 1000) == .stay)
  #expect(MiniDrag.miniRelease(dx: 0, dy: -113, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .expand)
  #expect(MiniDrag.miniRelease(dx: 0, dy: -50, width: 400, height: 225, velocityX: 0, velocityY: -1001, fling: 1000) == .expand)
  #expect(MiniDrag.miniRelease(dx: 201, dy: 10, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .close)
  #expect(MiniDrag.miniRelease(dx: -30, dy: 0, width: 400, height: 225, velocityX: -1001, velocityY: 0, fling: 1000) == .close)
  #expect(MiniDrag.miniRelease(dx: 40, dy: -40, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .stay)
  ```

- [ ] **Step 2: Run them to verify they fail.** `IPAD_SIM="" ios/scripts/test.sh`. Expected: build FAIL.

- [ ] **Step 3: Strings.**
  - If `player_action_close` is not already in Android `values/strings.xml` (the Android plan adds it), add it next to `player_action_minimize` (:275): en "Close player", ar "إغلاق المشغل", nl "Speler sluiten".
  - Run `python3 ios/scripts/convert-strings.py`, then `python3 ios/scripts/convert-strings.py --check`. Expected: exit 0.

- [ ] **Step 4: Implement.**
  - **`MiniDrag`:** the same rules as Android. Horizontal-dominant first in `miniRelease`. `travel` = layer height − mini height.
  - **`MiniDragRecognizer`:** a `UIPanGestureRecognizer`. Its delegate lets it begin only when:
    - expanded: the move is vertical-dominant and downward;
    - minimized: any move.

    It recognizes simultaneously with others. On `.changed` it reports the translation; on `.ended` it reports the outcome from `MiniDrag` using `velocity(in:)`.
  - **`PlayerLayer`:**
    - **Mini frame:** `miniSize(...)` (width = 45% of the shell on `.compact`, 320 pt otherwise; height × 9/16). Aligned `.bottomTrailing`, padded `Spacing.md(widthClass)` from the trailing edge and `tabBarInset + Spacing.md(widthClass)` from the bottom. Rounded 8 pt with a shadow.
    - **The same view tree in both modes:** no `if minimized` around `PlayerScreen`; only `.frame`, `.offset`, `.clipShape`, `.environment(\.playerMinimized, nowPlaying.minimized)` and the hiding of `minimizeBar` change.
    - **Animation:** `withAnimation(.snappy)` on mode change (`.none` when Reduce Motion is on).
    - **Drag follow:** the offset follows `onChange` while dragging. Release: `.minimize` → `router.minimizePlayer()`, `.expand` → `expandPlayer()`, `.close` → `closePlayer()`, `.stay` → spring the offset back to zero.
  - **`PlayerScreen`:**
    - `@Environment(\.playerMinimized)`. When minimized, hide metadata, Up next and the exit-fullscreen button, exactly like fullscreen hides them (:413-443). Keep the `PlayerHostView` branch (:326-345) structurally untouched.
    - Attach `.gesture(drag)` from `@Environment(\.playerDrag)` to the `player.videoBox` ZStack (:411).
    - When minimized, overlay `MiniControls` on the video box:
      - the whole surface is a tap → `router.expandPlayer()`, identifier `player.mini`;
      - a centered play/pause `Button`, hidden while `container.castController.isSessionActive` (a tap must never start local audio during a cast). It toggles `model.currentPlayer` the way `ShortsOverlay.togglePlayPause` (:148-163) does, and sets `model.heldByOpen = false` on play, as `ShortsScreen.swift:223` does. Label `player_action_play` / `player_action_pause`, identifier `player.mini.playPause`;
      - a top-trailing ✕ `Button` → `router.closePlayer()`. SF Symbol `xmark`, label `player_action_close`, identifier `player.mini.close`.

      All of these are ≥ 44 pt.
  - **`PlayerHostView`:** in `updateUIViewController`, `controller.showsPlaybackControls = !context.environment.playerMinimized`.
  - **List end room (owner 2026-12-15, "same as YouTube"; Android shipped it in 1.0.14):** while the mini window shows, every vertically scrolling list in the tab area gets extra room at its end, so its last item scrolls fully clear of the window with about `Spacing.md` to spare. Nothing moves when the window appears (it still floats over content); with no window the lists are exactly as today. Horizontal rows (Home sections) are never changed, and the player's own lists are not touched.
    - Prefer one shell-level change over editing each screen: e.g. `.contentMargins(.bottom, miniRoom, for: .scrollContent)` on each tab's stack root in `navigationStack(for:)`, with `miniRoom = nowPlaying?.minimized == true ? miniHeight + Spacing.md : 0`. Verify it does not change horizontal `ScrollView`s' heights; if it does, scope it to vertical axes.
    - Load-more / pagination that fires "when the list fits" must not count this room as content (Android hit exactly this).
    - Test: a `PlayerLayerTests` case for the `miniRoom` value (0 when expanded or closed), and Task 4 check 7.

- [ ] **Step 5: Run the tests.** `IPAD_SIM="" ios/scripts/test.sh`. Expected: PASS.

- [ ] **Step 6: Commit** `[FEAT]: Mini player mode, controls and drag`

---

### Task 4: UI checks for the behaviours a unit test cannot see

**Files:**
- Create: `FitrahTubeUITests/MiniPlayerChecks.swift`. Gate it like `SinglePlayerChecks` (`FITRAH_PLAYER_CHECKS=1`) and launch with `-fitrah-fake-player -fitrah-route player <id>`. Read the `player.debugRoute` probe for `playing=`.
- Modify (only if test 4 fails): `FitrahTube/Features/Shell/MainShellView.swift`

- [ ] **Step 1: Write the checks.** Use the fixture id that `SinglePlayerChecks` uses.
  1. `testMinimizeKeepsPlaying`: swipe down on `player.videoBox`. `player.mini` exists and the probe shows one player playing, with the same position-or-later.
  2. `testBrowseWhileMinimized`: minimize, tap two other tabs and open a channel. Still exactly one player playing.
  3. `testMiniCloseStops`: tap `player.mini.close`. `player.mini` is gone and the probe shows nothing playing.
  4. `testEdgeSwipeOnExpandedPlayerDoesNotPopTab`: push a channel, open the player, edge-swipe from the leading edge over the player, then tap `player.minimize`. The channel screen is still showing. Run in en and ar.
  5. `testTapMiniExpands`: tap `player.mini`; `player.minimize` exists.
  6. `testIPadSplitResizeKeepsOnePlayer`: iPad only (skip on iPhone). Open, then change the window size across 600 pt with the same mechanism the rail checks in `ShortsGestureChecks` use. Exactly one player playing, no restart.
  7. `testListEndsAboveMini`: minimize, open a finite list (Favorites or a channel's Playlists tab), scroll to the end; the last cell's frame ends above `player.mini`'s frame. Close the mini; the extra room is gone.

- [ ] **Step 2: Run them.**
Run: `FITRAH_PLAYER_CHECKS=1 xcodebuild test-without-building -project ios/FitrahTube.xcodeproj -scheme FitrahTube -derivedDataPath ios/DerivedData -testPlan FitrahTubeUITests -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:FitrahTubeUITests/MiniPlayerChecks`. Build first with `ios/scripts/test.sh`'s `build-for-testing` line. Repeat with `name=iPad Pro 13-inch (M5)`.
Expected: PASS.

- [ ] **Step 3: Only if check 4 fails.** Add a zero-size `UIViewControllerRepresentable` background to the selected tab's root in `navigationStack(for:)`. It sets its `navigationController?.interactivePopGestureRecognizer?.isEnabled = !(router.nowPlaying.map { !$0.minimized } ?? false)` on every update. Re-run check 4; expected PASS.

- [ ] **Step 4: Commit** `[TEST]: Mini player UI checks`

### Task 5: Device verification (the spec's Verification list)

Use the iPhone 17 simulator, the iPad Pro 13-inch simulator in Split View across 600 pt, and Arabic. Take one screenshot each.
1. Minimize mid-play with no restart.
2. Browse three tabs and a channel with the audio continuous.
3. Expand and the position is kept.
4. ✕ stops playback (Now Playing is cleared).
5. ⌄ minimizes; drag down minimizes; drag up on the mini window expands; a sideways fling closes it.
6. Opening another video replaces the mini player.
7. Opening a Short (Up next and a channel's Shorts tab) closes it.
8. Fullscreen, PiP and cast still work from expanded; the cast strip and mini window never stack.
9. Light and dark: the mini controls stay readable on both.
10. Sign out with the mini window open, then sign in: no player.

Any failure goes back to the owning task as a new failing test first.
