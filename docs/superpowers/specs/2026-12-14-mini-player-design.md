# Mini player (minimize to corner) — design

Date: 2026-12-14 · Platforms: Android + iOS (phones and tablets; not TV) · Status: owner questions answered 2026-12-15; "My calls" stay overridable

## Intent

While a regular video plays, the user drags the player down and it shrinks into a small floating window in the
bottom corner. The video keeps playing while they browse the rest of the app: other tabs, channels, playlists,
search. Tapping the small window (or dragging it up) brings the full player back. Owner: "it must work exactly like
the YouTube app."

## Goals

- Drag the expanded player down to minimize it into a floating window at the bottom **end** corner (right in
  English/Dutch, left in Arabic). Playback continues with no reload, rebuffer or restart.
- While minimized, every screen and tab stays usable underneath.
- In the mini window:
  - an **✕ close button at its top end corner** (owner requirement) that stops playback and removes the window;
  - a play/pause control;
  - tapping the video expands it.
- Dragging the mini window up expands it; flinging it sideways off-screen closes it (same as ✕).
- Back on the expanded player minimizes it (YouTube). Back in fullscreen first leaves fullscreen (YouTube).
- Up next / auto-advance keep working while minimized; the window shows whatever plays.
- Opening another regular video while one is minimized replaces it and opens expanded.
- Opening a Short closes the mini player. Shorts never minimize.

## Non-goals

- TV (owner 2026-12-14: "the TV doesn't need this feature for now"). TV keeps today's behaviour: Back closes the
  player.
- Resizable or freely positioned mini window: it lives in one corner.
- Restoring the mini player after the app is killed.
- Any change to the system picture-in-picture behaviour.

## Anti-goals (a failure even if it "works")

- Two videos audible at once, or a covered/hidden player still playing.
- The expanded player looking or behaving differently from today: controls, fullscreen, cast, captions, audio
  track, quality, Up next, the approved-only channel row (owner 2026-12-12), downloads, PiP.
- A visible reload or restart when minimizing or expanding.
- Broken RTL, or broken phone / `sw600dp` / `sw720dp` layouts.

## Approaches (owner picked A, 2026-12-14)

- **A. One persistent player layer above the tabs; minimizing shrinks that same player (chosen).** The player
  stops being a screen pushed into a tab's history and becomes a single layer in the app shell. Minimize and
  expand change only its size and position, so the video engine is never torn down. It's the smallest change,
  because the existing player code is reused as is. On iOS it also gives the one app-wide player that closes two
  known double-audio gaps (memory: ios-playback-ownership-open).
- **B. Move the video engine into an app-wide service and draw it in two places (full and mini).** This rewrites
  most of the 4,600-line `PlayerFragment` and the iOS player host for the same visible result. Rejected.
- **C. System picture-in-picture.** On Android the in-app UI cannot be used behind it. Rejected.

## How it works

### Shared state model

The shell owns one optional "now playing" slot with a mode: `none` / `expanded` / `minimized` (plus
`fullscreen`, which is only reachable from `expanded` and already exists on both apps). Every "open a regular
video" path that today pushes the player route instead fills this slot as `expanded`. The existing single entry
points are already funnels: Android `VideoOpener.open` and the `action_global_playerFragment` callers, and iOS
`Router.push(.player)` / `Router.openVideo`. Shorts keep their own route unchanged and clear the slot first.

### Android

- `fragment_main_shell.xml` (all three qualifiers, same view IDs) gains one `FragmentContainerView`
  (`playerOverlay`) above `main_shell_nav_host`. Phone: below the bottom nav in z-order, as today. Tablet: beside
  the rail. `PlayerFragment` is added there by `MainShellFragment` instead of being a `main_tabs_nav`
  destination. The `playerFragment` destination and `action_global_playerFragment` go away; callers route
  through one shell method.
- Expanded: the container fills the content area exactly as the player does today (bottom nav/rail still visible,
  today's look).
- Minimized: the container animates (platform `View.animate()` / `ChangeBounds`, no new dependency) to a
  16:9 window at the bottom end corner, above the bottom nav, with `spacing_md` margin. Phone width is about 45%
  of the screen's short edge, the same size turned; on tablets it's a fixed width (builder's call, around 320dp). The player's scroll area and app bar are
  hidden; only `PlayerView` remains, with controls replaced by the mini overlay (play/pause, ✕ top end).
  It floats over the screen underneath (owner 2026-12-15); while it is shown, `categoriesFab`
  (`fragment_channels_new.xml`) and `fabSubmit` (`fragment_my_submissions.xml`) are raised above it.
  Every vertically scrolling list under it gets extra room at its end while it is shown, so the last item scrolls
  fully clear of it, as in the YouTube app (checked on the emulator 2026-12-15). Nothing moves when it appears.
- Drag: vertical drag on the video surface while expanded follows the finger (translate + scale toward the
  corner); release past ~⅓ of the travel or a downward fling minimizes it, otherwise it snaps back. The existing
  `PlayerGestureDetector` (double-tap seek, etc.) keeps working; the drag only claims clearly vertical moves.
- Navigation from inside the player (channel row, playlist, description links) minimizes first, then navigates
  the shell's tab `NavController`. Today those calls use `findNavController()` from inside the nav graph. In the
  overlay, `findNavController()` would resolve to the activity's outer graph, so they must go through the shell.
- Back (`OnBackPressedCallback` on the shell): fullscreen → exit fullscreen; expanded → minimize; minimized → not
  handled (normal Back for the screen underneath). TV: Back closes the player as today, and there is no drag or
  mini mode.
- PiP, cast, MediaSession/notification, audio-only, captions and fullscreen code paths stay in `PlayerFragment`
  and are untouched; only its host changes. Fullscreen still hides the bottom nav via the existing
  `setBottomNavVisibility`.
- Closing (✕ or fling): remove the fragment. Its existing `onDestroyView` already releases the player and session.

### iOS

- `MainShellView`'s top `ZStack` gains the player layer **outside** `layoutBody`. It therefore survives the
  `TabView` ↔ rail swap across 600 pt, which today rebuilds covered player screens (double-audio gap #1).
- `Router` gets the now-playing slot (`args` + mode). `.player` routes are no longer appended to `paths`; `show`
  fills the slot instead. The existing pause-every-other-player + `heldByOpen` logic in `show` stays, and there is
  only ever one `PlayerScreen`.
- One `PlayerScreen` instance whose frame animates between full and the corner rect. Its identity must stay
  stable (same position in the view tree, frame/offset changes only), so `AVPlayerViewController` and the
  `AVPlayer` are never rebuilt. Mini mode hides metadata/Up next and shows the mini overlay (play/pause, ✕ top
  end). Corner = bottom trailing, which SwiftUI flips for RTL.
- Drag: `DragGesture` on the video area while expanded, same thresholds as Android. Tap or drag up on mini
  expands it.
- Navigation from inside the player (channel row, Up next Short) minimizes first, then pushes onto the selected
  tab's path.
- Existing PiP (`PiPDismantlePolicy`), cast (`CastOwnership`), background audio and sign-out stop
  (`stopAllPlayback`) keep working; sign-out also clears the slot.
- Owner rulings 2026-12-15/16: there is no separate minimize bar. The ⌄ sits on the video, below AVKit's top-start
  buttons (AVKit has no API to hide its own buttons or to report whether they show), and stays visible while the
  player is expanded; the video fills the old bar's space. ✕ ends a live PiP window, and so do replacing the video
  and opening a Short. The phone mini window's width is 45% of the short edge, as on Android.

## Constraints

- Hilt DI on Android; no service locators. No new third-party dependencies on either platform.
- `fitsSystemWindows="true"` stays on every `fragment_main_shell.xml`; same view IDs across qualifiers.
- RTL: corner and ✕ use start/end (`viewStart`, `.trailing`), never left/right.
- Accessibility: ✕ and play/pause have localized labels (en/ar/nl), with touch targets ≥ 48dp / 44pt.
- No YouTube naming in any user-visible text.

## Decided by the owner

- Approach A (2026-12-14).
- TV excluded (2026-12-14).
- Bottom end corner; Up next continues; another video replaces it; swipe away closes it (2026-12-14, accepted
  defaults).
- ✕ close button at the top end corner of the mini window (2026-12-14).
- The mini window floats over the screen underneath; content is not pushed up (2026-12-15). Floating buttons it
  would cover move up while it is shown: `categoriesFab` (Channels) and `fabSubmit` (My Submissions) on Android.
- Lists get extra room at their end while the mini window shows, so the last item can be scrolled clear of it, as
  the YouTube app does (owner 2026-12-15: "same as YouTube").
- Must behave like the YouTube app.

## My calls (owner can override)

- The expanded player keeps today's look, with the bottom nav/rail still visible. Real YouTube hides the tab bar
  when expanded; I kept today's UI to honour the "never break working UI" rule.
- Back on the expanded player minimizes instead of closing (YouTube behaviour). Today Back closes it. Back in
  fullscreen exits fullscreen first; today a touch Back in fullscreen closes the player.
- The mini window shows play/pause in addition to ✕.
- Opening a Short closes the mini player instead of pausing it.
- Tapping a tab/rail item (or reselecting the current one) while expanded minimizes the player, then does the
  tab's normal action. The player is never destroyed by tab navigation.
- iOS: the expanded player has no navigation bar of its own any more (it is outside every `NavigationStack`).
  A ⌄ "minimize" chevron (YouTube's) sits on the video instead (owner ruling above), and the edge swipe is disabled while expanded so
  it can't pop the hidden tab stack underneath.
- Casting: minimizing during a cast still shows the mini window. Its play/pause is hidden while casting (the
  remote and the expanded player drive the TV), so a tap can never start local audio. On iOS, the shell's existing cast strip is hidden while the mini window exists, so they never stack.
- TV: the player uses the same overlay host but never minimizes. A navigation from inside the player (channel
  row) closes the player, then navigates. Back from that channel no longer returns to the player (today it does,
  rebuilt). Owner: TV doesn't need the feature; this keeps a single hosting path.

## Left to the builder

Exact mini sizes per width class, animation durations/curves, drag thresholds within the ranges above, and how the
mini overlay's controls are laid out (within the constraints).

## Verification

Android emulator (phone, `sw600dp`, `sw720dp`, Arabic RTL) and iOS simulator (iPhone, iPad, iPad Split View
across 600 pt), each showing:

1. Minimize mid-play with no restart.
2. Browse three tabs and a channel, with audio continuous.
3. Expand and the position is kept.
4. ✕ stops playback.
5. Back behaviour as specified.
6. Opening another video replaces the mini player.
7. Opening a Short closes it.
8. Fullscreen / PiP / cast still work from expanded.
9. TV build unchanged.
