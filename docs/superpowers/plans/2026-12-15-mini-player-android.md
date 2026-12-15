# Mini Player — Android Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Dragging the regular player down shrinks it into a floating window at the bottom end corner. It keeps playing while the user browses, and an ✕ closes it.

**Architecture:**
- `PlayerFragment` stops being a destination in `main_tabs_nav`. It becomes the single child of a new `playerOverlay` container in `MainShellFragment`.
- A `@Singleton NowPlaying` state holder (`NONE / EXPANDED / MINIMIZED` plus the open args) is the one thing every "open a video" path writes to. The shell renders that state: it adds, replaces or removes the fragment and resizes the container.
- Minimize and expand only resize the container, so ExoPlayer is never rebuilt.

**Tech Stack:** Kotlin, AndroidX Fragment/Navigation, Hilt, Media3 PlayerView, platform `TransitionManager`/`ChangeBounds`, JUnit4 + Robolectric (sdk 31), Hilt instrumented tests.

**Spec:** `docs/superpowers/specs/2026-12-14-mini-player-design.md`

## Global Constraints

- Phones and tablets only. TV (`DeviceConfig.isTV(context)`) never minimizes: Back or minimize closes the player, and there is no drag.
- Hilt DI only; no service locators. No new third-party dependencies.
- `fitsSystemWindows="true"` stays on all three `fragment_main_shell.xml` files. Same view IDs across `layout/`, `layout-sw600dp/` and `layout-sw720dp/`.
- RTL: use start/end and gravity `bottom|end`, never left/right. The mini window sits bottom-right in en/nl and bottom-left in ar.
- ✕ and play/pause need localized labels (en/ar/nl) and touch targets ≥ 48dp.
- No YouTube naming in any user-visible text.
- Test timeout: 300 s wall, 30 s per method.
- JDK: `export JAVA_HOME=~/.local/jdk/jdk-17.0.20.1+1/Contents/Home` before Gradle.
- Commit format: `[PREFIX]: Description` (≤50 chars), with the session's Co-Authored-By/Claude-Session trailer.

## Review Focus

1. **Sign-out while a mini player exists.** The next account must not land in the old video. `NowPlaying` is a process-wide singleton, so `MainActivity.observeSignedOut` must call `nowPlaying.close()`. Test in Task 4.
2. **Rotation and config change while minimized.** The fragment is restored by the FragmentManager and must stay minimized with no second player. The shell's render is idempotent through the `KEY_OPEN_ID` argument. Test in Task 2.
3. **A Short opened from any path.** Up next row, Shorts deep link, Channel Shorts tab or a direct `action_global_shortsPlayerFragment` navigate must close the player, never leave it playing under the Shorts screen. The shell's destination listener covers all of them. Test in Task 4.
4. **TV D-pad Back and focus.** Back on the expanded player closes it, focus lands on the screen underneath (not lost), and fullscreen D-pad Back still exits fullscreen first. Manual check on the TV emulator or home TV in Task 7.
5. **Fullscreen from the overlay.** The overlay must cover the whole screen, the bottom nav must hide, and the shell background must restore on exit. `findShellRootView()` must find the shell now that the parent chain is one level shorter. Test `fullscreenCoversTheShellAndRestores` in Task 3, plus Task 7 item 8.

---

## File Structure

| File | Responsibility |
|---|---|
| Create `ui/player/NowPlaying.kt` | `@Singleton` state holder + `Mode`; FAB-lift extension `View.liftAboveMiniPlayer` |
| Create `ui/player/MiniDrag.kt` | Pure release-decision function shared by the drag handlers |
| Create `ui/player/PlayerOverlayLayout.kt` | `FrameLayout` that hosts the player, claims vertical drags (expanded) and drags or flings (minimized) |
| Modify `ui/MainShellFragment.kt` | Renders `NowPlaying` into `playerOverlay`; `handleBack()`; tab selection steps aside; Shorts destination closes the player; `tabNavController`; `Fragment.tabNavController()` |
| Modify `res/layout{,-sw600dp,-sw720dp}/fragment_main_shell.xml` | Add `playerOverlay` between `main_shell_nav_host` and `mainBottomNav` |
| Modify `ui/player/PlayerFragment.kt` | Mini mode UI, minimize button, channel link via the tab nav, `openDownload` via `NowPlaying`, `findShellRootView`, `exitFullscreenIfActive()` |
| Modify `res/layout{,-sw600dp}/fragment_player.xml` | `miniControls` (play/pause + ✕) inside `playerContainer` |
| Modify `ui/shorts/VideoOpener.kt` | Regular opens go to `NowPlaying.open`; the navigation uses `tabNavController()` |
| Modify `ui/MainActivity.kt` | Back asks the shell first; notification and video deep link go through `NowPlaying`; sign-out closes it |
| Modify the callers that open the player | `PlaylistDetailFragment.kt:725`, `ChannelLiveTabFragment.kt:61-72`, `DownloadsFragment.kt:174-179`, `MeFragment.kt:641,661` |
| Modify `res/navigation/main_tabs_nav.xml` | Delete the `playerFragment` destination (244-263) and `action_global_playerFragment` (315-317) |
| Modify `fragment_channels_new.xml` / `ChannelsFragmentNew.kt`, `fragment_my_submissions.xml` / `MySubmissionsFragment.kt` | FAB lift |
| Modify `res/values{,-ar,-nl}/strings.xml`, `res/values/dimens.xml` | `player_action_close`, `mini_player_width_tablet` |

All paths are under `android/app/src/main/java/com/albunyaan/tube/` or `android/app/src/main/res/`. Tests are under `android/app/src/test/java/com/albunyaan/tube/` and `android/app/src/androidTest/java/com/albunyaan/tube/`.

---

### Task 1: NowPlaying state + MiniDrag decision

**Files:**
- Create: `ui/player/NowPlaying.kt`, `ui/player/MiniDrag.kt`
- Test: `test/.../ui/player/NowPlayingTest.kt`, `test/.../ui/player/MiniDragTest.kt`

**Interfaces — Produces:**
```kotlin
@Singleton class NowPlaying @Inject constructor() {
    enum class Mode { NONE, EXPANDED, MINIMIZED }
    data class State(val mode: Mode = Mode.NONE, val args: Bundle? = null, val openId: Long = 0L)
    val state: StateFlow<State>
    val miniClearancePx: StateFlow<Int>          // 0 unless MINIMIZED; set by the shell
    fun open(args: Bundle)                       // EXPANDED; a new openId unless it is the same video (see test)
    fun minimize()                               // EXPANDED -> MINIMIZED, else no-op
    fun expand()                                 // MINIMIZED -> EXPANDED, else no-op
    fun close()                                  // -> State() (NONE, args null; openId kept so it never repeats)
    fun stepAside(isTv: Boolean): Boolean        // EXPANDED -> MINIMIZED (TV: close()); true if it changed state
    fun setMiniClearance(px: Int)
    companion object { const val KEY_OPEN_ID = "nowPlayingOpenId" }  // put into the fragment's arguments by the shell
}
object MiniDrag {
    enum class Outcome { MINIMIZE, EXPAND, CLOSE, STAY }
    fun expandedRelease(dy: Float, travel: Float, velocityY: Float, fling: Float): Outcome
    fun miniRelease(dx: Float, dy: Float, width: Float, height: Float, velocityX: Float, velocityY: Float, fling: Float): Outcome
}
```

- [ ] **Step 1: Write the failing tests.** These are Robolectric tests, because `Bundle` needs it. Mirror `PlayerArgsTest`'s runner and config.

```kotlin
@Test fun openExpandsWithFreshId() { n.open(bundleOf("videoId" to "a")); assertEquals(EXPANDED, n.state.value.mode); assertEquals(1L, n.state.value.openId) }
@Test fun openingAnotherVideoReplaces() { n.open(v("a")); n.minimize(); n.open(v("b")); assertEquals(EXPANDED, s.mode); assertEquals(2L, s.openId); assertEquals("b", s.args!!.getString("videoId")) }
@Test fun openingTheSameVideoOnlyExpands() { n.open(v("a")); n.minimize(); n.open(v("a")); assertEquals(EXPANDED, s.mode); assertEquals(1L, s.openId) }
@Test fun sameVideoButDownloadReplaces() { n.open(v("a")); n.open(bundleOf("videoId" to "a", "downloadId" to "d")); assertEquals(2L, s.openId) }
@Test fun minimizeAndExpandOnlyFromTheOtherMode() { n.minimize(); assertEquals(NONE, s.mode); n.open(v("a")); n.expand(); assertEquals(EXPANDED, s.mode) }
@Test fun stepAsideMinimizesOnPhone() { n.open(v("a")); assertTrue(n.stepAside(isTv = false)); assertEquals(MINIMIZED, s.mode); assertFalse(n.stepAside(false)) }
@Test fun stepAsideClosesOnTv() { n.open(v("a")); assertTrue(n.stepAside(isTv = true)); assertEquals(NONE, s.mode) }
@Test fun closeClearsArgsAndClearance() { n.open(v("a")); n.setMiniClearance(300); n.close(); assertEquals(State(openId = 1L), s); assertEquals(0, n.miniClearancePx.value) }
@Test fun clearanceIsZeroUnlessMinimized() { n.open(v("a")); n.setMiniClearance(300); assertEquals(0, n.miniClearancePx.value); n.minimize(); assertEquals(300, n.miniClearancePx.value) }
```
`MiniDragTest` is plain JUnit. Use `fling = 1000f`, `travel = 900f`, mini `width = 400f`, `height = 225f`:
```kotlin
expandedRelease(dy = 301f, travel = 900f, velocityY = 0f, fling = 1000f) == MINIMIZE
expandedRelease(299f, 900f, 0f, 1000f) == STAY
expandedRelease(50f, 900f, 1001f, 1000f) == MINIMIZE     // downward fling
expandedRelease(50f, 900f, -2000f, 1000f) == STAY        // upward fling never minimizes
miniRelease(dx = 0f, dy = -113f, 400f, 225f, 0f, 0f, 1000f) == EXPAND   // up past half the height
miniRelease(0f, -50f, 400f, 225f, 0f, -1001f, 1000f) == EXPAND          // upward fling
miniRelease(201f, 10f, 400f, 225f, 0f, 0f, 1000f) == CLOSE              // sideways past half the width
miniRelease(-30f, 0f, 400f, 225f, -1001f, 0f, 1000f) == CLOSE           // sideways fling, either direction
miniRelease(40f, -40f, 400f, 225f, 0f, 0f, 1000f) == STAY
```

- [ ] **Step 2: Run them to verify they fail.**
Run: `cd android && ./gradlew testPlayDebugUnitTest --tests 'com.albunyaan.tube.ui.player.NowPlayingTest' --tests 'com.albunyaan.tube.ui.player.MiniDragTest'`
Expected: compilation FAIL (unresolved `NowPlaying`, `MiniDrag`).

- [ ] **Step 3: Implement both files.**
  - "Same video" means the same `videoId` and the same `downloadId` (null counts as equal) as the current `args`, while the mode is not `NONE`.
  - `miniClearancePx` is derived: `combine(state, clearance) { s, px -> if (s.mode == MINIMIZED) px else 0 }`, exposed with `stateIn(... Eagerly)` on a `CoroutineScope(Dispatchers.Main.immediate)`, or keep it as a `MutableStateFlow` updated on every transition. The builder picks; the tests decide.
  - In `miniRelease`, a horizontal-dominant move (`|dx| > |dy|`) is checked for CLOSE first; otherwise check for EXPAND.
  - Add `fun View.liftAboveMiniPlayer(owner: LifecycleOwner, nowPlaying: NowPlaying)`. It collects `miniClearancePx` while `STARTED` and sets `animate().translationY(-px.toFloat())`.

- [ ] **Step 4: Run them to verify they pass** (same command). Expected: PASS.

- [ ] **Step 5: Commit** `[FEAT]: Now-playing state for the mini player`

---

### Task 2: Shell hosts the player (overlay container + render)

**Files:**
- Create: `ui/player/PlayerOverlayLayout.kt`
- Modify: `res/layout/fragment_main_shell.xml`, `res/layout-sw600dp/fragment_main_shell.xml`, `res/layout-sw720dp/fragment_main_shell.xml`, `ui/MainShellFragment.kt`, `res/values/dimens.xml`
- Test: `androidTest/.../ui/MiniPlayerShellTest.kt` (`@HiltAndroidTest`; launch `MainShellFragment` the way `navigation/NavigationGraphTest.kt` does)

**Interfaces:**
- Consumes: `NowPlaying` and `MiniDrag` (Task 1).
- Produces:
  - `MainShellFragment.tabNavController: NavController` (the `main_shell_nav_host` controller).
  - `MainShellFragment.handleBack(): Boolean`.
  - Top-level `fun Fragment.tabNavController(): NavController`. It returns the nearest ancestor `MainShellFragment`'s `tabNavController`, else `findNavController()`.
  - `PlayerOverlayLayout`:
    - `var mode: NowPlaying.Mode`
    - `var dragEnabled: Boolean`
    - `var onRelease: (MiniDrag.Outcome) -> Unit`

- [ ] **Step 1: Write the failing instrumented tests.**
  - `openingShowsThePlayerExpanded`: `nowPlaying.open(bundleOf("videoId" to FIXTURE))`. Then `childFragmentManager.findFragmentById(R.id.playerOverlay)` is a `PlayerFragment`, and the overlay's height equals `main_shell_nav_host`'s.
  - `minimizingShrinksToTheEndCorner`: after `minimize()`, the overlay width is `< 50%` of the shell width. Its bottom is `≤` the shell height minus `bottom_nav_height`. Its end edge sits `spacing_md` from the shell's end edge. Assert in both LTR and RTL by running once with `Locale("ar")`; RTL means the left edge sits `spacing_md` from the shell's left.
  - `closeRemovesThePlayer`: after `close()`, `findFragmentById(R.id.playerOverlay) == null`.
  - `recreateKeepsOnePlayerMinimized`: open, minimize, `scenario.recreate()`. Expect exactly one `PlayerFragment` in the overlay, still minimized (same width check), with the same `KEY_OPEN_ID`.
  - `backMinimizesThenFallsThrough`: open. `handleBack()` returns true and the mode is MINIMIZED. A second `handleBack()` returns false.

  `FIXTURE = "test_video_123"`, the id `DeepLinkNavigationTest:184` already uses. Never use a music video id. The player may fail to resolve it; the tests assert hosting and layout, not playback.

- [ ] **Step 2: Run them to verify they fail.**
Run: `cd android && ./gradlew connectedPlayDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.albunyaan.tube.ui.MiniPlayerShellTest` (emulator `api36phone` running)
Expected: compilation FAIL (`R.id.playerOverlay` missing).

- [ ] **Step 3: Add the container to all three shell layouts.** Add `<com.albunyaan.tube.ui.player.PlayerOverlayLayout android:id="@+id/playerOverlay" match_parent × match_parent android:visibility="gone" android:elevation="@dimen/elevation_lg">`.
  - **Phone:** place it after `offlineBanner` and before `mainBottomNav`, so the nav draws above it. Give it the same `elevation_lg` as the nav; XML order then decides which draws on top.
  - **sw600dp / sw720dp:** place it after `main_shell_nav_host`, with `layout_marginStart="@dimen/navigation_rail_width"`.

  Add `<dimen name="mini_player_width_tablet">320dp</dimen>` to `values/dimens.xml`.

- [ ] **Step 4: Implement `PlayerOverlayLayout`.**
  - `onInterceptTouchEvent`:
    - **EXPANDED:** claim only a move that started inside the child `R.id.playerContainer`, passed `ViewConfiguration.scaledTouchSlop`, is downward, and has `|dy| > |dx|`.
    - **MINIMIZED:** claim any move past slop, so taps still reach the children.
  - `onTouchEvent`:
    - EXPANDED: follow the finger with `translationY = dy` and a scale that shrinks toward the end corner. The exact curve is the builder's call.
    - MINIMIZED: follow with translationX/Y.
    - On UP, track velocity (`VelocityTracker`) and call `onRelease(MiniDrag.expandedRelease(...))` or `onRelease(MiniDrag.miniRelease(...))`. Then animate translation and scale back to 0/1.
  - Inputs to the release functions: `travel` = height − mini height; `fling` = 1000dp/s in px.
  - When `!dragEnabled`, never intercept.

- [ ] **Step 5: Render the state in `MainShellFragment`** (`@Inject lateinit var nowPlaying: NowPlaying`). Collect `nowPlaying.state` with `repeatOnLifecycle(STARTED)` on `viewLifecycleOwner` and call `private fun render(s: NowPlaying.State)`:
  1. Let `current = childFragmentManager.findFragmentById(R.id.playerOverlay)`.
     - If `s.mode == NONE`: remove `current` if present and set the overlay to GONE.
     - Otherwise, if `current == null` or `current.arguments?.getLong(KEY_OPEN_ID) != s.openId`: `commit { replace(R.id.playerOverlay, PlayerFragment().apply { arguments = Bundle(s.args).apply { putLong(KEY_OPEN_ID, s.openId) } }) }`.
  2. Lay out the container:
     - **EXPANDED:** `match_parent`, gravity unset, margins as in XML.
     - **MINIMIZED:** width = `mini_player_width_tablet` if `requireContext().isTablet()`, else 45% of the shell width. Height = width × 9 / 16. Gravity `bottom|end`, `marginEnd = spacing_md`, `bottomMargin = bottom_nav_height + spacing_md`.
     - Wrap the change in `TransitionManager.beginDelayedTransition(shellRoot, ChangeBounds())`.
     - Call `nowPlaying.setMiniClearance(height + spacing_md)`.
  3. Set `overlay.mode = s.mode` and `overlay.dragEnabled = !DeviceConfig.isTV(requireContext())`.

  Then:
  - `overlay.onRelease`: MINIMIZE → `minimize()`, EXPAND → `expand()`, CLOSE → `close()`.
  - `handleBack()`: `(player as? PlayerFragment)?.exitFullscreenIfActive() == true || nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))`. In this task write only `nowPlaying.stepAside(...)`; Task 3 adds the fullscreen half.
  - `setBottomNavVisibility` also sets the overlay's `marginStart` exactly like the nav host's, but only while EXPANDED (fullscreen).

- [ ] **Step 6: Run the tests.** Same command; expected PASS.

- [ ] **Step 7: Commit** `[FEAT]: Shell hosts the player in an overlay`

---

### Task 3: PlayerFragment works from the overlay

**Files:**
- Modify: `ui/player/PlayerFragment.kt`, `ui/MainShellFragment.kt` (`handleBack`), `res/layout/fragment_player.xml`, `res/layout-sw600dp/fragment_player.xml`, `res/values{,-ar,-nl}/strings.xml`
- Test: `androidTest/.../ui/MiniPlayerShellTest.kt` (extend), `androidTest/.../ui/player/PlayerDownloadScreenTest.kt:258-277` (rewrite)

**Interfaces:**
- Consumes: `NowPlaying`, `Fragment.tabNavController()`, `MainShellFragment.render` and `handleBack` (Task 2). This task adds one line to the shell: in `handleBack`, prefix `(player as? PlayerFragment)?.exitFullscreenIfActive() == true ||`.
- Produces: `PlayerFragment.exitFullscreenIfActive(): Boolean`. Private: `setMiniMode(mini: Boolean)`, driven by the fragment's own collection of `nowPlaying.state.map { it.mode == MINIMIZED }.distinctUntilChanged()` in `onViewCreated` (`repeatOnLifecycle(STARTED)`). A freshly added fragment has no view when the shell renders, so the shell never calls into it for this.

- [ ] **Step 1: Write the failing tests.**
  - `PlayerDownloadScreenTest` (replace lines 258-277): `openDownloadOpensTheLocalCopy`. Use the existing fixture and its trigger. Expect `nowPlaying.state.value.args!!.getString(PlayerFragment.ARG_DOWNLOAD_ID) == entry.request.id`, and the `openId` has incremented.
  - `MiniPlayerShellTest.miniModeShowsOnlyVideoAndMiniControls`: open and minimize. Expect:
    - `miniControls`, `miniPlayPause` and `miniClose` are VISIBLE;
    - `playerScrollView` and `playerOverlayControls` are GONE;
    - `playerView.useController == false`.
    Then expand and expect the reverse.
  - `MiniPlayerShellTest.miniCloseStops`: minimize, `onView(withId(R.id.miniClose)).perform(click())`. Expect mode NONE and no fragment.
  - `MiniPlayerShellTest.tappingMiniExpands`: minimize, click `miniControls`. Expect EXPANDED.
  - `MiniPlayerShellTest.channelLinkMinimizesAndOpensChannel`: open the args of a video with an approved channel. Use the args the existing player tests use for `approvedChannelId`; if none exist, drive `authorName.performClick()` after setting state through the test doubles. Expect MINIMIZED and the tab nav at `R.id.channelDetailFragment`.
  - `MiniPlayerShellTest.fullscreenCoversTheShellAndRestores`: open, click `fullscreenButton`, wait for the rotation. The overlay's size equals the shell root's and `mainBottomNav` is GONE. Click again: `mainBottomNav` is VISIBLE, the overlay is back to `main_shell_nav_host`'s height, and the shell root background is `ColorDrawable` with `getColor(R.color.background_gray)`.
  - `MiniPlayerShellTest.minimizeButtonMinimizes`: click `minimizeButton` and expect MINIMIZED. Its `contentDescription` must equal `getString(R.string.player_action_minimize)`.

- [ ] **Step 2: Run them to verify they fail.**
Run: `cd android && ./gradlew connectedPlayDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.albunyaan.tube.ui.MiniPlayerShellTest,com.albunyaan.tube.ui.player.PlayerDownloadScreenTest`
Expected: FAIL (no `miniControls`; `openDownload` still navigates).

- [ ] **Step 3: Strings and layout.**
  - Add `player_action_close` to `values` ("Close player"), `values-ar` ("إغلاق المشغل") and `values-nl` ("Speler sluiten").
  - In both `fragment_player.xml` files, inside `playerContainer` and constrained to `playerView`'s bounds, add `miniControls` (FrameLayout, GONE, clickable). It holds:
    - `miniPlayPause`: ImageButton 48dp, centered, `@drawable/ic_pause`/`ic_play`, `contentDescription` `player_action_pause`/`player_action_play`.
    - `miniClose`: ImageButton 48dp, `layout_gravity="top|end"`, `@drawable/ic_close`, `contentDescription` `@string/player_action_close`.

- [ ] **Step 4: Implement in `PlayerFragment`.**
  - `@Inject lateinit var nowPlaying: NowPlaying`.
  - `setMiniMode(mini)`. Model it on `updateFullscreenUi()` (3808-4067), which already resizes the same views:
    - **Mini:** `playerScrollView` GONE, `playerOverlayControls` GONE, `playerView.useController = false` (hide its controller), `miniControls` VISIBLE, `collapsingToolbar.minimumHeight = 0` and the collapsing scroll flags cleared (otherwise `player_min_height` holds it at 120dp+).
    - **Not mini:** restore all of those, including flags `scroll|exitUntilCollapsed|snap` exactly as lines 4016-4019 do.
    - Ignore the call while `isFullscreen`.
  - `miniPlayPause`: toggles `player`. Its icon and label follow `Player.Listener.onIsPlayingChanged` on the existing `playbackListener`. It is GONE while `castContext?.sessionManager?.currentCastSession?.isConnected == true`, so a tap can never start local audio during a cast. ✕ and tap-to-expand stay. There is no automated test for this: instrumented tests can't fake a cast session. Task 7 item 8 checks it.
  - `miniClose` → `nowPlaying.close()`. `miniControls` click → `nowPlaying.expand()`.
  - `minimizeButton` (703-706):
    - Click → `nowPlaying.stepAside(DeviceConfig.isTV(requireContext()))`.
    - On non-TV, set the icon to `ic_expand_more` and the `contentDescription` to `player_action_minimize`.
    - On TV, keep `ic_arrow_back` / `navigate_back`.
  - `authorName` (601-607): call `nowPlaying.stepAside(isTv)`, then `tabNavController().navigate(R.id.action_global_channelDetailFragment, …)`.
  - `openDownload` (3539-3543) → `nowPlaying.open(Bundle().apply { putString(ARG_DOWNLOAD_ID, entry.request.id) })`.
  - Up next Short (143-148): drop `replaceThis` and call `videoOpener.open(this, item.streamId, shortArgs) { … }`. Task 4 makes Shorts close the player.
  - `findShellRootView()` (4134-4141): `parentFragment?.view`, with the KDoc updated to "PlayerFragment → MainShellFragment".
  - `exitFullscreenIfActive(): Boolean`: if `isFullscreen`, call `toggleFullscreen()` and return true; else false.
  - Leave the D-pad `fullscreenBack` callback (463-472) unchanged.

- [ ] **Step 5: Run the tests.** Same command; expected PASS. Also run `./gradlew testPlayDebugUnitTest --tests 'com.albunyaan.tube.ui.player.*'`; expected PASS.

- [ ] **Step 6: Commit** `[FEAT]: Player mini mode and overlay navigation`

---

### Task 4: Every open path goes through NowPlaying

**Files:**
- Modify:
  - `ui/shorts/VideoOpener.kt`, `ui/MainActivity.kt`, `ui/MainShellFragment.kt`
  - `ui/detail/PlaylistDetailFragment.kt:725`, `ui/detail/tabs/ChannelLiveTabFragment.kt:61-72`, `ui/download/DownloadsFragment.kt:174-179`
  - `ui/me/MeFragment.kt:641,661`
  - `res/navigation/main_tabs_nav.xml`
- Test:
  - `androidTest/.../navigation/DeepLinkNavigationTest.kt`, `androidTest/.../ui/download/DownloadsFragmentTest.kt:152-153`
  - `androidTest/.../ui/MiniPlayerShellTest.kt` (extend)
  - `test/.../ui/shorts/VideoOpenerShortsTest.kt` (must still pass)

**Interfaces:**
- Consumes: `NowPlaying.open/close/stepAside/expand` and `Fragment.tabNavController()`.
- Produces: `VideoOpener.open(fragment: Fragment, playerArgs: Bundle)`, with the `playerDestination` parameter removed.

- [ ] **Step 1: Update and write the failing tests.**
  - `DeepLinkNavigationTest`: every wait for `R.id.playerFragment` (183-209, 250, 287, and teardown 105-112) becomes a wait for `NowPlaying.state.value.mode == EXPANDED` with the expected `videoId`. The warm-start case "already on the player" expects the `openId` unchanged (same video ⇒ expand only).
  - `DownloadsFragmentTest:152-153`: expect `nowPlaying.state.value.args!!.getString("downloadId")`.
  - `MiniPlayerShellTest.openingAShortClosesThePlayer`: open, minimize, `tabNavController.navigate(R.id.action_global_shortsPlayerFragment, VideoOpener.shortsArgs(FIXTURE))`. Expect mode NONE.
  - `MiniPlayerShellTest.selectingATabWhileExpandedMinimizes`: open, then click the bottom-nav item `R.id.channelsFragment`. Expect MINIMIZED and the tab shown. Reselecting the current tab while expanded also gives MINIMIZED.
  - `MiniPlayerShellTest.notificationTapExpands`: open, minimize, set `PlaybackService.activeVideoId` to the open id, deliver `ACTION_OPEN_PLAYER` (the way `handleOpenPlayerIntent`'s existing tests or intent extras do). Expect EXPANDED with the same `openId`.
  - `MiniPlayerShellTest.signOutClosesThePlayer`: open, then sign out through the fake auth used by the existing sign-out tests. Expect mode NONE.

- [ ] **Step 2: Run them to verify they fail.**
Run: `cd android && ./gradlew connectedPlayDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.albunyaan.tube.ui.MiniPlayerShellTest,com.albunyaan.tube.navigation.DeepLinkNavigationTest,com.albunyaan.tube.ui.download.DownloadsFragmentTest`
Expected: FAIL.

- [ ] **Step 3: Implement.**
  - **`VideoOpener`:**
    - Inject `NowPlaying`.
    - `openRegular = { nowPlaying.open(playerArgs) }`.
    - In the second overload, `val nav = fragment.tabNavController()`.
    - Delete the `playerDestination` parameter.
    - Fix the live check on the line it touches: `playerArgs.getBoolean("liveLink")`. It is stored as a Boolean (`argsFor`, line 4540), so today's `getString` is always null.
  - **Direct callers:**
    - `PlaylistDetailFragment:725`, `ChannelLiveTabFragment:61-72` and `DownloadsFragment:174-179` → `nowPlaying.open(bundle)`, each with an injected `NowPlaying`.
    - `MeFragment:641,661` → drop the third argument.
  - **`MainShellFragment`:**
    - `tabNavController.addOnDestinationChangedListener`: when `destination.id == R.id.shortsPlayerFragment`, call `nowPlaying.close()`.
    - In the `setOnItemSelectedListener` and reselect listener, first call `nowPlaying.stepAside(isTv)`, then run the existing logic unchanged.
  - **`MainActivity`:**
    - **Back callback (146-172):** before the nested pop, `if (currentFragment is MainShellFragment && currentFragment.handleBack()) return`.
    - **`handleOpenPlayerIntent` (301-359):** if `nowPlaying.state.value.mode != NONE`, call `nowPlaying.expand()`; else `nowPlaying.open(bundleOf("videoId" to activeVideoId))`. Delete the nested-nav waiting branches for this path; the shell renders the state whenever it appears.
    - **`handleDeepLink` (364-396):**
      - Non-Short branch: `openDeepLink(uri) { nowPlaying.open(bundleOf("videoId" to videoId)) }`.
      - Short branch: keep as is; the shell's destination listener closes the player.
    - **`observeSignedOut` (206-230):** in the first collector, next to `PlaybackService.stopForSignOut`, call `nowPlaying.close()`.
  - **`main_tabs_nav.xml`:** delete the `playerFragment` destination (244-263) and `action_global_playerFragment` (315-317). Then `grep -rn "playerFragment\b\|action_global_playerFragment" android/app/src` must return nothing but comments.

- [ ] **Step 4: Run the tests.** Same command plus `./gradlew testPlayDebugUnitTest --tests 'com.albunyaan.tube.ui.shorts.*'`. Expected: PASS.

- [ ] **Step 5: Commit** `[REFACTOR]: All video opens go through NowPlaying`

---

### Task 5: Floating buttons clear the mini window

**Files:**
- Modify: `ui/ChannelsFragmentNew.kt:90`, `ui/me/submissions/MySubmissionsFragment.kt:40`
- Test: `androidTest/.../ui/MiniPlayerShellTest.kt` (extend)

- [ ] **Step 1: Write the failing test** `fabsRiseAboveTheMiniWindow`. Open, minimize, then switch to the Channels tab. Expect `categoriesFab`'s bottom on screen to be `≤` the overlay's top on screen. After `close()`, expect its `translationY == 0f`.
- [ ] **Step 2: Run it to verify it fails.** Same `MiniPlayerShellTest` command; expected FAIL.
- [ ] **Step 3: Implement.** Inject `NowPlaying` into both fragments, then call `binding.categoriesFab.liftAboveMiniPlayer(viewLifecycleOwner, nowPlaying)` and `binding.fabSubmit.liftAboveMiniPlayer(viewLifecycleOwner, nowPlaying)`.
- [ ] **Step 4: Run it to verify it passes.**
- [ ] **Step 5: Commit** `[FEAT]: Floating buttons clear the mini player`

---

### Task 6: Full suite

- [ ] **Step 1:** Run `cd android && ./gradlew testPlayDebugUnitTest assemblePlayDebug`. Expected: BUILD SUCCESSFUL, 0 failures.
- [ ] **Step 2:** Run `./gradlew connectedPlayDebugAndroidTest` on `api36phone`. Expected: 0 failures. A failure that was already there on `main` before Task 1 gets listed, not fixed here.
- [ ] **Step 3:** If any test needed changes beyond Tasks 1-5, commit `[TEST]: Player tests follow the overlay host`.

### Task 7: Device verification (the spec's Verification list)

Install the play debug build. Check each item on the phone emulator, a `sw600dp` and a `sw720dp` emulator, in Arabic RTL, and on TV (emulator or home TV, see memory `home-tv-dreammax-adb`). Take one screenshot per item.

1. Minimize mid-play with no restart. The position keeps counting across the transition.
2. Browse three tabs and one channel with the audio continuous.
3. Expand and the position is kept.
4. ✕ stops playback (audio stops, notification gone).
5. Back: expanded → mini; mini → screen underneath; fullscreen → exits fullscreen first.
6. Opening another video replaces the mini player.
7. Opening a Short (from Up next and from a channel's Shorts tab) closes it.
8. Fullscreen, PiP and cast still work from expanded. The tab background stays correct after leaving fullscreen (regression check for `79ce975f`).
9. TV: no drag; Back closes the player; D-pad focus lands on the screen underneath.
10. Rotate while minimized: one player, still minimized.
11. Light and dark theme: the mini controls stay readable on both.

Any failure goes back to the owning task as a new failing test first.
