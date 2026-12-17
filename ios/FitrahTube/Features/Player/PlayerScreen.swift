import AVFoundation
import Foundation
import InnerTubeKit
import SwiftUI
import UIKit

/// The SwiftUI screen for `Route.player(PlayerArgs)` (spec §10). Phase-1 VM-creation pattern:
/// `@Environment(\.container)` read inside `.task`, `@State private var model: PlayerViewModel?`
/// held across body re-renders (`FavoritesView`/`SearchView`).
struct PlayerScreen: View {
    let args: PlayerArgs

    @Environment(\.container) private var container
    @Environment(\.widthClass) private var widthClass
    /// Task 10 (spec §6.11): compact vertical size class == iPhone landscape -- the signal that
    /// hides the metadata panel below the player. iPad landscape stays `.regular` (a much taller
    /// window even in landscape), so this never fires there.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.router) private var router
    /// The mini window (`PlayerLayer`): only the video shows, under `MiniControls`.
    @Environment(\.playerMinimized) private var minimized
    @Environment(\.playerDrag) private var drag
    @State private var model: PlayerViewModel?
    /// B5 Task 3 (reconciliation note 3): the fullscreen exit control's latch. Suppresses the
    /// auto-enter until the device rotates out of the fullscreen orientation; no timers.
    @State private var userExitedFullscreen = false
    /// The fullscreen button (`fullscreenEnterButton`), until an exit or a turn back to portrait.
    @State private var userEnteredFullscreen = false
    /// The fullscreen button turned an upright iPhone sideways for a landscape video (`turnBackUpright` undoes it).
    @State private var buttonTurnedSideways = false
    /// Same flag name Android uses (`PlayerFragment.kt:3473-3484`).
    @AppStorage("fullscreen_zoom_hint_shown") private var zoomHintShown = false
    /// Phase 3 Task 5 (reconciliation note 3): the per-open `offlineAllowed` answer — nil until
    /// the ONE fetch per player open lands, and the Save button stays hidden until then
    /// (fail-closed). Held here, not in the toolbar: a fullscreen toggle rebuilds the toolbar
    /// and must not refetch.
    @State private var saveGate: GateAnswer?
    /// The remote kill-switch (`RemoteConfig.isDownloadsEnabled`), read per open. False until that
    /// read lands, like `saveGate` above and for the same fail-closed reason.
    @State private var saveEnabled = false
    /// The Up next footer's Retry is in flight (`upNextFooter`).
    @State private var retryingUpNext = false

    var body: some View {
        // The mini window is never fullscreen, whatever the device's orientation.
        let fullscreen = !minimized && (model.map(isFullscreen) ?? false)
        Group {
            if let model {
                stateView(model.state, model: model, fullscreen: fullscreen)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) { if !minimized { minimizeButton(fullscreen: false).padding() } }
            }
        }
        // Over every state, not only the video: a mini window that is still loading or shows an error card needs its ✕.
        .overlay { if minimized { MiniControls(model: model).gesture(drag ?? .off) } }
        // VoiceOver's two-finger scrub, the Back the player lost with its navigation bar. A no-op on the mini window.
        .accessibilityAction(.escape) { minimize(fullscreen: fullscreen) }
        .statusBarHidden(fullscreen)
        // Ruling 42/CF-B2-10: the shell reads this to hide the navigation rail (regular) --
        // `Router.swift:33-34`, `MainShellView.swift:62`. B5 is the plan its doc comment was
        // waiting for. `avKitFullscreen` is folded in so the iPad's stock
        // AVKit fullscreen also clears the rail.
        .onChange(of: fullscreen || model?.avKitFullscreen == true, initial: true) { _, isFS in
            router.isFullscreen = isFS
        }
        // Not optional: Android restores system UI unconditionally in `onDestroyView`
        // (`PlayerFragment.kt:822-829`); without this, popping the player while fullscreen leaves
        // the app with no tab bar.
        .onDisappear {
            router.isFullscreen = false
            turnBackUpright() // the player went (a sign-out, another video) in the button's fullscreen
            // A claimant that goes away must give its stamp back, or the NEXT video the user opens
            // during the same session cannot claim it and never casts — the phone plays locally
            // while the TV keeps the old video.
            //
            // The player lives in `PlayerLayer`, so minimizing, browsing and tab switches never fire
            // this: the player going (✕, an open that replaces it) does, and so does AVKit's own
            // fullscreen covering a screen that is still alive (I-D1). So the release surrenders the
            // STAMP only (`lastStreamPosition` survives for the hand-back) and `.onAppear` below
            // reconciles on the way back.
            model?.reconcile(.disappear)     // also stops HD (plan review M11), after AVKit fullscreen (I-D1, `reconcile`)
        }
        // The return leg of the release above: take the claim back if the receiver is still playing
        // our video, re-cast if the session is live but it is not, or pay the hand-back the
        // session-end arm could not (it found no stamp, because we had surrendered it).
        .onAppear { model?.reconcile(.appear) }
        // The video on screen now (Up next, an advance, the saved copy), which a tap on it only expands (`Router.isPlaying`);
        // none once the queue ended (`PlayerViewModel.playingArgs`).
        .onChange(of: model.map(\.playingArgs)) { _, live in if let live { router.playingArgs = live } }
        // Minimized from the button's fullscreen (a drag, a link): the mini window comes back upright, as the ⌄ does.
        .onChange(of: minimized) { _, mini in if mini { turnBackUpright(); userEnteredFullscreen = false } }
        // Reconciliation note 3: rotating out of the fullscreen orientation re-arms the auto-enter.
        .onChange(of: verticalSizeClass) { _, new in
            if new != .compact { userExitedFullscreen = false; userEnteredFullscreen = false; buttonTurnedSideways = false }
        }
        .onChange(of: fullscreen, initial: true) { _, isFS in
            guard isFS, !zoomHintShown else { return }
            zoomHintShown = true
            model?.banner = BannerMessage(text: String(localized: "player_fullscreen_zoom_hint"))
        }
        // Task 8 (spec §10 Chromecast): `CastController` publishes, the MOUNTED screen reacts —
        // the controller holds no ViewModel, so a session that starts or ends with no player on
        // screen simply has no reader. `.onChange` (not `.task(id:)`) so only real transitions
        // fire: no spurious hand-back on mount, where there was never a session to come back from.
        //
        // `isSessionActive` is app-wide and `MainShellView` keeps every visited tab's stack
        // mounted, so SEVERAL `PlayerScreen`s can read this — which is exactly why the view decides
        // nothing here. It reports what happened; `PlayerViewModel.reconcile` asks the one table
        // whether this screen owns anything and what it owes.
        .onChange(of: container.castController.isSessionActive) { _, _ in
            model?.reconcile(.sessionChanged)
        }
        // Spec §10: "observe the load result and surface 'Couldn't play on {device}' on failure
        // (Android swallows it)". Only a non-nil write is news — the reconcile that shows the
        // banner clears it, and that clear re-fires this. R7-3: every failure is a distinct value
        // (`CastLoadFailure.id`), so a second refusal by the same receiver fires this too.
        .onChange(of: container.castController.lastLoadFailure) { _, failure in
            guard failure != nil else { return }
            model?.reconcile(.loadFailed)
        }
        .task {
            guard model == nil else { return }
            // Task 7 (reconciliation note 5): an offline open builds the SAME VM over
            // `OfflineResolver` — no network, no player fork — and passes NO queue source, so
            // Up Next/queue paging are disabled by construction (`loadQueue` guards on it).
            let vm: PlayerViewModel
            if let offlineItemId = args.offlineItemId {
                vm = PlayerViewModel(resolver: OfflineResolver(store: container.offlineStore,
                                                               itemId: offlineItemId,
                                                               base: container.offlineBase,
                                                               gate: container.browseGate),
                                     settings: container.settings, args: args,
                                     cast: container.castController)
            } else {
                vm = PlayerViewModel(resolver: Self.resolver(container: container),
                                     settings: container.settings, args: args,
                                     queueSource: Self.queueSource(container: container, args: args),
                                     cast: container.castController,
                                     hd: Self.hdUpgrade(container: container),
                                     liveLookup: { [catalog = container.catalog, page = container.liveChannelPage] id, notFound in
                                         try await page.lives(channelId: id, backend: { try await catalog.liveChannel(id: id, live: $0) },
                                                              notFound: notFound)
                                     },
                                     liveCheck: { [catalog = container.catalog] channel, video in
                                         try await catalog.liveChannel(id: channel, live: video)
                                     },
                                     linkCheck: { [catalog = container.catalog] video in
                                         try await catalog.liveLink(videoId: video)
                                     },
                                     channelApproved: { [gate = container.browseGate] id in
                                         await gate.channelIsApproved(id)
                                     })
            }
            model = vm
            // Minor 1 (r8 review): the model is live from here and `open()` can take seconds — a
            // `.sessionChanged`/`.loadFailed` landing in that window decided `resume: false` on a
            // screen the user is looking at. `didMount()` below replays this (idempotent: with no
            // claim yet it only sets the flag), because the `.videoStarted` half has to stay AFTER
            // `open()` — a cast needs a resolved stream to hand the receiver.
            vm.reconcile(.appear)
            await vm.open()
            #if DEBUG
            // Task 9 screenshot rig: jumps straight to `.recoveryExhausted` after a real fixture
            // resolve (see `PlayerViewModel.debugForceRecoveryExhausted`) -- the budget machine
            // itself is exhaustively unit-tested in `PlaybackRecoveryTests` and would otherwise need
            // a genuinely failing `AVPlayerItem` to drive for real.
            if LaunchArguments.debug.contains("-fitrah-fake-player-recovery-exhausted") {
                vm.debugForceRecoveryExhausted()
            }
            #endif
            // `.onChange` fires only on TRANSITIONS, so a screen that mounts with the session
            // already up had nothing to react to — the user connected to a receiver, then opened
            // another video, and the phone played it locally while the TV kept the old one. The
            // same trigger `swapArgs` raises for the next video in a queue. It is `didMount`
            // rather than one `reconcile` because `.onAppear` above already fired against a nil
            // model, and what that appearance was supposed to record is owed here too.
            vm.didMount()
        }
        // Phase 3 Task 5: one gate fetch per player open, re-run when the queue advances to a new
        // video (`PlayerViewModel.swapArgs` mutates `args` in place — the `.task(id:)` lesson from
        // this file's favorite seed). Reset FIRST so the button is hidden while the answer for the
        // new video is in flight.
        .task(id: model?.args.videoId ?? args.videoId) {
            // BOTH halves of the fail-closed answer, at one point. `saveGate` was reset here and
            // `saveEnabled` only where its own fetch landed, so between the two the new video
            // carried the previous one's kill-switch verdict — harmless only because a nil gate
            // already hides the button, i.e. the safety was incidental rather than structural.
            saveGate = nil
            saveEnabled = false
            // Task 5 review fold-in 1: `.task(id:)` cancels the old task on advance but does NOT
            // prevent its in-flight continuation from resuming — without this guard a stale
            // `.allowed` fetched for video A could land AFTER the reset for video B ran (the
            // gate fetch can take ~15 s against a slow backend), showing Save on a video the
            // gate never affirmed. Both halves are assigned together, after it: `SaveAffordance`
            // reads `saveEnabled` only alongside an `.allowed` gate, so nothing renders between.
            let slot = await Self.saveSlot(
                for: args,
                downloadsEnabled: { await container.innerTube.remoteConfig.current().isDownloadsEnabled },
                gate: { await Self.offlineGateAnswer(container.offlineGate, for: model?.args ?? args) })
            guard let slot, !Task.isCancelled else { return }
            saveEnabled = slot.enabled
            saveGate = slot.gate
        }
        // Task 9: the announcement `PlayerStateView` can't make itself, since `.rung2Progressive`
        // mounts the player (Task 7's identity note keeps both playable rungs in the switch case
        // below). `.onChange` fires only on a real transition, so entering it announces exactly once.
        .rungAnnouncements(model: model)
    }

    /// The error card's Retry, on both screens: a user tap, so the user's Play (round 4), then the retry. The hold goes at
    /// the tap, not in the task: an open landing before the task runs holds this screen again.
    static func retryTapped(_ model: PlayerViewModel) {
        BackgroundPlaybackController.userAskedToPlay()
        model.heldByOpen = false
        Task { await model.retry() }
    }

    /// Owner 2026-12-13: a Short in Up next opens the Shorts screen, as from any list (`Router.openVideo`).
    private func openUpNext(_ model: PlayerViewModel, _ item: ContentItem, at index: Int) {
        router.openVideo(PlayerArgs(item: item)) {
            // An auto-advance while YouTube answered may have moved the queue: play only the row still tapped.
            guard model.queue.items.indices.contains(index), model.queue.items[index].id == item.id else { return }
            Self.playUpNext(model, at: index)
        }
    }

    /// An Up Next tap is the user's Play (round 3, m2), then the queue jump. The hold goes at the tap, as Retry's. The
    /// lock screen's next/previous does the same (`PlayerHostView.trackSkip`).
    static func playUpNext(_ model: PlayerViewModel, at index: Int) {
        BackgroundPlaybackController.userAskedToPlay()
        model.heldByOpen = false
        Task { await model.play(at: index) }
    }

    /// The Save button's gate question: the channel playback's own check asks about, so Save never
    /// offers what won't play (offline review P1). Static so `OfflineGateTests` pins the argument.
    static func offlineGateAnswer(_ gate: OfflineGateClient, for args: PlayerArgs) async -> GateAnswer {
        await gate.answer(args.videoId, channelId: args.channelId)
    }

    /// The Save slot for one open: the kill switch, then the gate (`gateAnswer`). nil for an offline
    /// open, which asks neither (Task 7; 1.0.3 R4 b): every save affordance is hidden by the offline
    /// flag, so the answers would go unread. Closure-fed so a test can count what was asked.
    static func saveSlot(for args: PlayerArgs, downloadsEnabled: () async -> Bool,
                         gate: () async -> GateAnswer) async -> (enabled: Bool, gate: GateAnswer?)? {
        guard args.offlineItemId == nil else { return nil }
        let enabled = await downloadsEnabled()
        return (enabled, await gateAnswer(enabled: enabled, fetch: gate))
    }

    /// The per-video gate answer for the Save slot, or nil when there is no point asking. Static and
    /// closure-fed for the same reason as the announcement below: the `.task(id:)` arm above cannot
    /// be driven from a test, and whether a backend GET is spent at all is worth pinning.
    static func gateAnswer(enabled: Bool, fetch: () async -> GateAnswer) async -> GateAnswer? {
        // R8-5: `SaveAffordance.state` hides Save outright while the switch is off, whatever the
        // gate says, so the request buys an answer nothing can render. nil is what the caller's
        // fail-closed reset already wrote, and skipping is silent — the kill-switch never announces
        // itself (fork D).
        guard enabled else { return nil }
        return await fetch()
    }

    /// What `rungAnnouncements` says for `model`'s current state: the one entry both player screens
    /// use, so the offline flag cannot be left off at a call site (round 1 / M3).
    static func transitionAnnouncement(of model: PlayerViewModel?) -> String? {
        transitionAnnouncement(for: model?.state, offline: model?.isOfflinePlayback ?? false)
    }

    /// What a transition INTO `state` says out loud, or nil for silence. Pure, so
    /// `PlayerStateViewTests` can pin it: `.onChange` can't be asked.
    ///
    /// 1.0.3 R3: never for an `offline` open. A saved file is one rendition the extraction ladder
    /// never walked, so the rung pill is hidden there (`stateView`) and its sentence is silent too.
    static func transitionAnnouncement(for state: StreamState?, offline: Bool = false) -> String? {
        if offline { return nil }
        switch state {
        case .rung2Progressive:
            // The announcement is a sentence about what just happened
            // ("Playing in standard quality", spec §6.6 Transitions row, verbatim); the PILL is a
            // standing label ("Standard quality (360p)"). Reading the pill's noun phrase out as an
            // event was the wrong register -- two different strings, deliberately.
            return String(localized: "player_announce_standard_quality")
        default:
            return nil
        }
    }

    /// Ruling 42's rule with this screen's inputs (`PlayerFullscreen.isActive`). Compact HEIGHT is
    /// the iPhone-landscape signal (Task 10's existing rule); iPad landscape stays regular.
    private func isFullscreen(_ model: PlayerViewModel) -> Bool {
        PlayerFullscreen.isActive(widthClass: widthClass, deviceIsLandscape: verticalSizeClass == .compact,
                                  videoIsPortrait: model.videoIsPortrait, userExited: userExitedFullscreen,
                                  userEntered: userEnteredFullscreen)
    }

    @ViewBuilder
    private func stateView(_ state: StreamState, model: PlayerViewModel, fullscreen: Bool) -> some View {
        switch state {
        // Task 7: ONE branch for both playable rungs, deliberately. Two `case`s each building their
        // own `PlayerHostView` gave SwiftUI two different view identities, so a mid-play demotion
        // (`.ready` -> `.rung2Progressive`) dismantled the host and rebuilt it from scratch --
        // dropping the `AVPlayer` whose `currentTime()` is the only thing carrying the position
        // over (`PlayerHostView.player(for:replacing:)`). Sharing the branch keeps one host across
        // the demotion; the rung-specific chrome differs inside it.
        case .ready, .rung2Progressive:
            let isRung1 = Self.isRung1(state)
            // B5 Task 3 / ruling C: fullscreen is a MODIFIER change on this one tree, never a second
            // `PlayerHostView` placement and never a `.fullScreenCover` -- both would be a second
            // view identity, which drops the `AVPlayer` (Task 7's note above).
            // Task 8: metadata panel below the player, toolbar between the two (Android's
            // action-row placement) -- ONE branch still, per Task 7's identity note above: the
            // `PlayerHostView` call below is unconditional in both cases, so its view identity
            // (and the live `AVPlayer` it wraps) survives a `.ready` <-> `.rung2Progressive`
            // demotion exactly as before. Only the surrounding layout (full-bleed ZStack -> video
            // box + scrolling content below) changed.
            // B5 Task 3: the reader is a PERMANENT wrapper (no conditional tree), only there to hand
            // the fullscreen box the container's own aspect ratio -- `aspectRatio(nil)` would fit
            // the HOST's ideal ratio, not the screen's, and a `ScrollView` proposes no height.
            GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .topTrailing) {
                        PlayerHostView(state: state, quality: model.selectedQuality,
                                       audioOnly: model.audioOnly, model: model, isFullscreen: fullscreen,
                                       onPiPRestore: { router.expandPlayer() })
                        #if DEBUG
                        if UserDefaults.standard.bool(forKey: "fitrah-route-probe") {   // DeviceChecks only
                            AirPlayRouteProbe(model: model, cast: container.castController)
                                .frame(width: 1, height: 1).allowsHitTesting(false)
                        }
                        #endif
                        // The auto-generated captions are drawn inside the host itself
                        // (`PlayerHostView.HostedCaptions`), so they travel into AVKit's fullscreen.
                        // Not in the mini window, whose corner is the ✕ (`MiniControls`).
                        if !minimized {
                            // Owner 2026-12-15/16 (Android `minimizeButton`): the ⌄ sits on the video in its top start
                            // corner, opposite this column; no bar is reserved above the video for it. That corner is
                            // where AVKit draws its own top-start cluster (fullscreen; on iPad with PiP), a 38 pt glass
                            // shape 8 pt in, which no public API moves or hides (safe-area insets move only its bottom
                            // bar, measured 2026-12-16). So the ⌄ takes its place at its size, over AVKit's fullscreen
                            // button, and `fullscreenEnterButton` beside this column stands in for that button.
                            minimizeButton(fullscreen: fullscreen)
                                .padding(.leading, Self.avKitInset - Self.minimizeSlop)
                                .padding(.top, Self.avKitInset - Self.minimizeSlop)
                                .padding(fullscreen ? geo.safeAreaInsets : EdgeInsets())
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            // B5 Task 3: the fullscreen button sits beside this column, never over the controls,
                            // which stay available in fullscreen; beside, not first in it, so the column is no
                            // taller on a small iPhone's video (2026-12-16).
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .trailing, spacing: 8) {
                                    // While audio-only there is no video rendition to cap, no subtitle
                                    // track and no alternate audible group on an m4a item -- every one of
                                    // these controls would be inert, so none of them is shown. The
                                    // audio-only button itself stays, so the user can get back out.
                                    if model.audioOnly {
                                        // A status PILL, stacked with the rest of this
                                        // column, never a fill over the video surface. The surface is
                                        // AVKit's own -- an opaque full-bleed status sat on top of the
                                        // stock transport, so while audio-only there was no way to pause.
                                        // `allowsHitTesting(false)`: chrome, not a control.
                                        statusPill(String(localized: "player_status_audio_only"),
                                                   identifier: "player.audioOnlyPill")
                                            .allowsHitTesting(false)
                                    } else {
                                        // Rung 2 (progressive, single rendition) shows the persistent pill;
                                        // spec §10's "Rung 2 hides the control" holds unless HD is coming (below).
                                        // Task 7: neither offline -- a saved file has exactly one
                                        // rendition, and the rung-2 pill is a statement about the
                                        // extraction ladder, which an offline open never walked.
                                        // Rung 1 shows the menu once its stream's renditions load (`qualityOptions`
                                        // stays empty for a single rendition -- nothing to choose). Owner report
                                        // 2026-11-03: rung 2 shows it too while HD is on its way (the renditions HD
                                        // brings), above the pill that still says what plays now.
                                        if !model.isOfflinePlayback {
                                            if !model.qualityOptions.isEmpty { qualityMenu(model) }
                                            if !isRung1 { rung2Pill }
                                        }
                                        AudioLanguageMenu(model: model)
                                        CaptionsMenu(model: model)
                                    }
                                    if PlayerViewModel.audioOnlyAvailable(for: state) {
                                        audioOnlyButton(model)
                                    }
                                }
                                if fullscreen {
                                    fullscreenExitButton
                                } else {
                                    fullscreenEnterButton(model)
                                }
                            }
                            .padding()
                            // The reader below ignores the safe area in fullscreen, so this column
                            // (the fullscreen button beside it) re-applies the insets to clear the island/corners.
                            .padding(fullscreen ? geo.safeAreaInsets : EdgeInsets())
                        }
                    }
                    .aspectRatio(fullscreen && geo.size.height > 0 ? geo.size.width / geo.size.height : 16.0 / 9.0,
                                 contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .frame(height: fullscreen ? geo.size.height : nil)
                    .background(Color.black)
                    .overlay { seekFeedback(model) }
                    // Reduce Motion: an instant show/hide, not a fade (spec §14).
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: model.seekFeedback)
                    // `.contain` first: an identifier on a bare container is inherited by every child
                    // element and would overwrite `player.fullscreenExit` / the quality menu's.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("player.videoBox")
                    .gesture(drag ?? .off)

                    if !fullscreen && !minimized {

                    // Task 10 (spec §6.11): compact-height landscape (iPhone landscape) hides the
                    // METADATA panel only -- the toolbar (favorite/share/report) stays available,
                    // which is what the comment always claimed and the code never did. Favorite is
                    // the one action with no other route in from the player, so hiding it in
                    // landscape lost it entirely.
                    // B5: `model.args`, never this screen's own `args` -- after an advance the
                    // screen's value is only the INITIAL video.
                    PlayerToolbar(args: model.args, saveGate: saveGate, saveEnabled: saveEnabled,
                                  isOfflinePlayback: model.isOfflinePlayback)
                    if verticalSizeClass != .compact {
                        PlayerMetadataView(args: model.args)
                    }
                    // Ruling 33: the whole section, header included, is absent when there is nothing
                    // queued and nothing to retry (`showsUpNext`). Android renders the header over nothing (`fragment_player.xml:608-625`,
                    // defect-adjacent). Below the toolbar, outside the metadata guard, so the
                    // non-fullscreen landscape column keeps it.
                    if Self.showsUpNext(model.queue, retrying: retryingUpNext) {
                        Text(String(localized: "player_up_next_header"))
                            .font(TypeScale.sectionTitle).fontWeight(.bold)
                            .foregroundStyle(Color.textPrimary)
                            .padding(.horizontal, Spacing.md(widthClass)).padding(.top, Spacing.md(widthClass))
                            .accessibilityIdentifier("player.upNext.header")
                            #if DEBUG
                            // CF-B5-h: the VM's end-of-item / advance counters, readable by XCUITest.
                            .accessibilityValue("playToEnd=\(model.playToEndCalls) advance=\(model.advanceCalls)")
                            #endif
                        upNextList(model)
                    }
                    }   // !fullscreen && !minimized
                }
                // Task 10 (`ios-app-design.md` §11 `content_max_width`): the ONE screen where a
                // tablet content column isn't full width -- nil below the sw600 threshold, 1200/
                // 1600 pt above it (`Size.playerMaxWidth`). The outer `.frame(maxWidth: .infinity)`
                // centers this narrower column within the full scroll width.
                .frame(maxWidth: fullscreen ? nil : Size.playerMaxWidth(widthClass))
                .frame(maxWidth: .infinity)
            }
            .scrollDisabled(fullscreen || minimized)
            .background(Color.background.ignoresSafeArea())
            }   // GeometryReader
            .ignoresSafeArea(edges: fullscreen ? .all : [])
            .transientBanner(Bindable(model).banner)
        // Task 9: every non-playable state (`.idle`/`.loading`/`.error`/`.contentUnavailable`/
        // `.cooldown`/`.recoveryExhausted`) shares ONE `PlayerStateView` mount -- see that type's
        // doc comment for why one shared view identity (not a case per state) is what makes the
        // cross-dissolve animation and transition announcements work.
        default:
            // No secondary action and no confirmation dialog: owner directive 2026-08-27 bans every
            // redirect and hand-off to YouTube, so a terminal state offers Retry or nothing. Nothing
            // in this app calls `UIApplication.open` with a YouTube URL, in any Safe Mode setting.
            PlayerStateView(state: state, isOnline: container.network.isOnline,
                            thumbnailURL: model.args.thumbnailURL) {
                Self.retryTapped(model)
            }
            .overlay(alignment: .topLeading) { if !minimized { minimizeButton(fullscreen: false).padding() } }
        }
    }

    /// Up Next (B5): one column on compact, two on regular/large (`PlayerFragment.kt:895-908`),
    /// collapsing to one at `.accessibility1+`. `VideoRow`/`VideoGridCell` unmodified -- they
    /// already carry `videoAccessibilityLabel`, `DurationChip` and `Format` (rulings 37/48).
    /// Owner ruling 2026-12-12: a row's channel is not checked against the registry, so it names none, spoken
    /// label included (`withoutChannel`).
    @ViewBuilder
    private func upNextList(_ model: PlayerViewModel) -> some View {
        let columns = GridRules.columns(widthClass == .compact ? 1 : 2, dynamicTypeSize: dynamicTypeSize)
        // Keyed and tapped by absolute queue index, not `item.id` (Cubic P2, same class as
        // 23b3c325): a playlist can repeat a video id, which collapsed duplicate rows to one
        // SwiftUI identity and sent a tap on the later duplicate to the first occurrence. The
        // a11y identifier keeps the video id AFTER the unique index so XCUITest can still
        // address a row by video.
        if columns == 1 {
            ForEach(Array(zip(model.queue.upcoming.indices, model.queue.upcoming)), id: \.0) { index, item in
                VideoRow(item: item.withoutChannel) { openUpNext(model, item, at: index) }
                    .accessibilityIdentifier("player.upNext.row.\(index).\(item.id)")
                    .modifier(UpNextEnd(model: model, index: index))
            }
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: GridRules.cardGap(widthClass)),
                                     count: columns), spacing: GridRules.cardGap(widthClass)) {
                ForEach(Array(zip(model.queue.upcoming.indices, model.queue.upcoming)), id: \.0) { index, item in
                    VideoGridCell(item: item.withoutChannel) { openUpNext(model, item, at: index) }
                        .accessibilityIdentifier("player.upNext.row.\(index).\(item.id)")
                        .modifier(UpNextEnd(model: model, index: index))
                }
            }
            .padding(.horizontal, Spacing.md(widthClass))
        }
        if let footer = Self.upNextFooter(model.queue, retrying: retryingUpNext) {
            ListFooter(state: footer) {
                retryingUpNext = true
                Task {
                    await model.loadMoreUpNext()
                    retryingUpNext = false
                }
            }
        }
    }

    /// The FitrahTube toolbar's own SwiftUI quality control -- NOT AVKit chrome. On this SDK
    /// (Xcode 26.3 / iOS 26.2) `AVPlayerViewController`'s stock transport exposes no separate
    /// accessibility elements for XCUITest to anchor on (task-3-report.md), so this button/menu is
    /// what `testPlayerQualityMenu` drives, via `player.qualityMenu.button` /
    /// `player.qualityOption.*` -- never an AVKit identifier.
    @ViewBuilder
    private func qualityMenu(_ model: PlayerViewModel) -> some View {
        Menu {
            Section(String(localized: "player_quality_dialog_title")) {
                ForEach(model.qualityOptions, id: \.self) { option in
                    Button {
                        model.selectedQuality = option
                    } label: {
                        if option == model.selectedQuality {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                    .accessibilityIdentifier("player.qualityOption.\(option.id)")
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .foregroundStyle(.white)
                .padding(10)
                .background(.black.opacity(0.55), in: Circle())
        }
        .accessibilityIdentifier("player.qualityMenu.button")
        // Task 10 (spec §6.11 "label + value on custom controls"): label = the control's role
        // ("Quality"), value = the live pick ("Auto") -- same split `CategoryPill` already uses
        // (`Components.swift`). `QualityOption.label` is deliberately unlocalized (its own doc
        // comment), matching the brief's own "Quality, Auto" example verbatim.
        .accessibilityLabel(String(localized: "player_quality_selector"))
        .accessibilityValue(model.selectedQuality.label)
    }

    /// The audio-only toggle (ruling 34, spec §10). Offered only while the resolved stream really
    /// carries an itag 140 rendition (`PlayerViewModel.audioOnlyAvailable`) -- rung 2's muxed
    /// progressive has no separate audio, and neither does live.
    /// `.accessibilityAddTraits(.isSelected)`, not an `accessibilityValue`: no existing string key
    /// carries generic on/off wording (the favorite button uses two DISTINCT labels because it
    /// changes meaning; this one does not), and B2 adds no new keys. The selected trait is what
    /// VoiceOver reads for a toggle button.
    private func audioOnlyButton(_ model: PlayerViewModel) -> some View {
        Button {
            model.audioOnly.toggle()
        } label: {
            Image(systemName: model.audioOnly ? "headphones.circle.fill" : "headphones")
                .foregroundStyle(.white)
                .padding(10)
                .background(.black.opacity(0.55), in: Circle())
        }
        .accessibilityIdentifier("player.audioOnly.button")
        .accessibilityLabel(String(localized: "player_audio_only_label"))
        .accessibilityAddTraits(model.audioOnly ? [.isSelected] : [])
    }

    /// The captions menu's AUTO-GENERATED source (`kind=asr`, drawn by `CaptionOverlay`). Only
    /// `.hls` carries `captionTracks` (rung-2 progressive has none). The uploader's tracks also
    /// appear in `captionTracks`, but the menu takes those from the item's legible group instead
    /// (`CaptionsMenu.load`) so AVFoundation draws them -- hence the filter. Not `private`:
    /// `CaptionsProviderTests` pins the filter directly, same pattern as
    /// `PlayerHostView.player(for:replacing:)`.
    static func captionTracks(_ state: StreamState) -> [CaptionTrack] {
        guard case .ready(let resolved) = state, case .hls(_, _, _, let tracks, _) = resolved.stream else { return [] }
        return tracks.filter(\.isAutoGenerated)
    }

    private static func isRung1(_ state: StreamState) -> Bool {
        if case .ready = state { return true }
        return false
    }

    /// The ⌄ on the video (Android `minimizeButton`), in `fullscreenExitButton`'s scrim chrome: in fullscreen it leaves
    /// fullscreen first (a mini window cannot hold the fullscreen layout), otherwise it minimizes the player.
    private func minimizeButton(fullscreen: Bool) -> some View {
        Button {
            minimize(fullscreen: fullscreen)
        } label: {
            Image(systemName: "chevron.down")
                .foregroundStyle(.white)
                .dynamicTypeSize(...DynamicTypeSize.large)   // the glyph stays inside its circle, like the mini ✕
                .frame(width: Self.avKitButton, height: Self.avKitButton)
                .modifier(AVKitBacking())
                .padding(Self.minimizeSlop)   // a 44 pt target around the 38 pt circle
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "player_action_minimize"))
        .accessibilityIdentifier("player.minimize")
        // In fullscreen it does what `fullscreenExitButton` does: one element per action for VoiceOver (G4).
        .accessibilityHidden(fullscreen)
    }

    /// The ⌄ and VoiceOver's escape (the old navigation Back): leave fullscreen first, else minimize.
    private func minimize(fullscreen: Bool) {
        if fullscreen { exitFullscreen() } else { router.minimizePlayer() }
    }

    /// A fullscreen the button turned sideways turns back upright, as YouTube's does: the screen is sideways and the
    /// phone is not held so. Held sideways, the screen would follow it back, and that portrait moment clears the exit.
    /// Lying flat (or unknown) counts as not sideways: it comes back upright rather than stay sideways with no fullscreen.
    private func exitFullscreen() {
        turnBackUpright()
        userExitedFullscreen = true
        userEnteredFullscreen = false
    }

    /// Undoes the fullscreen button's turn sideways, unless the phone is held sideways.
    private func turnBackUpright() {
        if buttonTurnedSideways, !UIDevice.current.orientation.isLandscape { OrientationLock.request(.portrait) }
        buttonTurnedSideways = false
    }

    /// AVKit's top-start buttons: their glass shape's height, and its inset from the video's corner (measured 2026-12-15).
    static let avKitButton: CGFloat = 38
    static let avKitInset: CGFloat = 8
    /// What the ⌄'s 44 pt target adds around its 38 pt circle, on each side.
    static let minimizeSlop: CGFloat = 3

    /// B5 Task 3: the fullscreen exit control -- ≥44 pt tap target on the same scrim chrome as
    /// `qualityMenu`, never on bare video (spec §14). Action: [exitFullscreen], the latch, and back upright after the
    /// button's own turn.
    private var fullscreenExitButton: some View {
        Button {
            exitFullscreen()
        } label: {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .foregroundStyle(.white)
                .frame(minWidth: 44, minHeight: 44)
                .background(.black.opacity(0.55), in: Circle())
        }
        .accessibilityIdentifier("player.fullscreenExit")
        .accessibilityLabel(String(localized: "player_action_fullscreen"))
    }

    /// The way into fullscreen, standing in for AVKit's own button under the ⌄. On an iPhone a landscape video turns the
    /// screen sideways, where the auto-enter takes it (YouTube's button does the same); turning back or the exit ends it.
    private func fullscreenEnterButton(_ model: PlayerViewModel) -> some View {
        Button {
            userExitedFullscreen = false
            userEnteredFullscreen = true
            if widthClass == .compact, !model.videoIsPortrait {
                OrientationLock.request(.landscape)
                buttonTurnedSideways = true
            }
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .foregroundStyle(.white)
                .frame(minWidth: 44, minHeight: 44)
                .background(.black.opacity(0.55), in: Circle())
        }
        .accessibilityIdentifier("player.fullscreenEnter")
        .accessibilityLabel(String(localized: "player_action_fullscreen"))
    }

    /// B5 Task 3: the ±10 s flash. Chrome for a gesture VoiceOver users do not perform (they use
    /// AVKit's ±10 s buttons), so hidden from both hit-testing and accessibility. The SF Symbols
    /// carry the "10" and mirror themselves; the HStack is pinned LTR because the zones are spatial.
    @ViewBuilder
    private func seekFeedback(_ model: PlayerViewModel) -> some View {
        if let zone = model.seekFeedback {
            HStack {
                if zone == .forward { Spacer() }
                Image(systemName: zone == .back ? "gobackward.10" : "goforward.10")
                    .font(.system(size: 44))
                    .foregroundStyle(.white)
                    .padding(Spacing.lg(widthClass))
                if zone == .back { Spacer() }
            }
            .environment(\.layoutDirection, .leftToRight)
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .accessibilityIdentifier("player.seekFeedback")
        }
    }

    /// The persistent rung-2 badge (spec §10): rung 2 is a single 360p progressive rendition, so
    /// instead of a quality control the user gets a standing statement of what they're watching --
    /// which is also the visible half of "never silently swap a native stream" (the demotion is a
    /// distinct `StreamState`, and Task 9's state-view announcements read it out).
    private var rung2Pill: some View {
        statusPill(String(localized: "player_standard_quality"), identifier: "player.rung2Pill")
    }

    /// The shared status-pill chrome (rung-2 badge, audio-only status). Sized to its own text and
    /// only translucent, so whatever it sits over -- here, AVKit's stock transport -- stays visible
    /// and usable underneath.
    private func statusPill(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.55), in: Capsule())
            .accessibilityIdentifier(identifier)
    }

    #if DEBUG
    /// `-fitrah-fake-player-synthetic <baseURL>` (spec R34): the Range server `screenshots.sh` runs over InnerTubeKit's
    /// synthetic test fixture.
    static var syntheticFixtureBase: URL? {
        LaunchArguments.value(after: "-fitrah-fake-player-synthetic").flatMap { URL(string: $0) }
    }
    #endif

    /// Spec R43: the HD upgrade every live player gets. No exception for the other `-fitrah-fake-player*` hooks (plan
    /// review, deletable scope 3): they run on fixture containers, whose resolver has no solver (R20), and fixture ids
    /// fail `isValidVideoId`, so `upgrade` returns nil before any request. The synthetic hook (R34) is the one exception.
    static func hdUpgrade(container: AppContainer) -> HDUpgrade {
        #if DEBUG
        if let base = syntheticFixtureBase { return fixtureHD(base: base) }
        #endif
        return .live(container.resolver, network: container.network)
    }

    /// `-fitrah-fake-player`: the UI-test/screenshot hook -- swaps the real InnerTubeKit-backed
    /// resolver for `FixturePlayerResolver` (below), which resolves to the bundled local fixture
    /// clip, so the screenshot rig never touches the network. Compiled out of Release with every
    /// other debug hook in this app (`FitrahTubeApp.swift`).
    /// Not private (B4): `ShortsScreen` walks the same ladder -- one copy, so a future fixture hook
    /// lands on both screens.
    static func resolver(container: AppContainer) -> any StreamResolving {
        #if DEBUG
        if let base = syntheticFixtureBase { return FixtureSyntheticResolver(base: base) }
        // Playback hardening (plan Task 7): both rungs on `screenshots.sh`'s local server -- rung 1
        // serves its playlist and two segments, then answers HTTP 401; rung 2 is `rung2/master.m3u8`
        // (`FixtureLadderResolver`) -- the step-down proof, with no network beyond localhost.
        if let i = LaunchArguments.debug.firstIndex(of: "-fitrah-fake-player-rung1-401"),
           LaunchArguments.debug.indices.contains(i + 1), let url = URL(string: LaunchArguments.debug[i + 1]) {
            return FixtureLadderResolver(rung1: url)
        }
        if LaunchArguments.debug.contains("-fitrah-fake-player-hls") {
            return FixtureHLSPlayerResolver()
        }
        // Task 9 screenshot rig: each of these throws the `ExtractionError` `PlayerViewModel.map`
        // maps onto the state it's named for, so `ScreenshotTests` can capture every row of spec
        // §6.6's state table with no network access.
        if LaunchArguments.debug.contains("-fitrah-fake-player-error") {
            return FixtureErrorResolver()
        }
        if LaunchArguments.debug.contains("-fitrah-fake-player-unavailable") {
            return FixtureUnavailableResolver()
        }
        if LaunchArguments.debug.contains("-fitrah-fake-player-cooldown") {
            return FixtureCooldownResolver()
        }
        if LaunchArguments.debug.contains("-fitrah-fake-player") {
            return FixturePlayerResolver(long: LaunchArguments.debug.contains("-fitrah-fake-player-long"))
        }
        #endif
        // The `#if DEBUG` fixture resolvers above are returned UNWRAPPED -- the screenshot rig must
        // never be rate limited.
        return RateLimitedResolver(wrapping: LiveStreamResolver(resolver: container.resolver, gate: container.browseGate),
                                   rateLimiter: container.innerTube.rateLimiter,
                                   clock: container.innerTube.clock)
    }

    /// B5: the playlist queue behind Up Next -- same `#if DEBUG` ladder shape as `resolver(container:)`.
    /// `-fitrah-fake-player-queue` serves ~8 fixture items; `-dead` makes three of them unplayable
    /// under `FixturePlayerResolver`'s dead-id rule (the auto-skip capture). Opened from a channel
    /// (owner 2026-11-14), the channel's Videos tab.
    /// Owner 2026-11-15: the Up next footer is the lists' (`ListFooter`): a failed page with more to come offers Retry,
    /// the retry shows the spinner, anything else shows nothing. The last row scrolled into view still retries on its
    /// own (`UpNextEnd`); this is for a user whose last row is already on screen.
    static func upNextFooter(_ queue: PlayerQueue, retrying: Bool) -> TabState<ContentItem>? {
        guard queue.cursor != nil, !queue.items.isEmpty else { return nil }
        if retrying { return .loaded(items: queue.items, continuation: queue.cursor, isAppending: true) }
        guard queue.pagingFailed else { return nil }
        return .errorAppend(messageKey: "load_more_error", items: queue.items, continuation: queue.cursor)
    }

    /// Up next shows, its header included, for rows or a footer: on the last loaded video a failed page leaves nothing
    /// upcoming, and Retry is then the only way to page again (Android's list shows on rows OR footer). The header
    /// stays so the failed message says what failed to load.
    static func showsUpNext(_ queue: PlayerQueue, retrying: Bool) -> Bool {
        !queue.upcoming.isEmpty || upNextFooter(queue, retrying: retrying) != nil
    }

    static func queueSource(container: AppContainer, args: PlayerArgs) -> any PlaylistQueueSource {
        #if DEBUG
        if LaunchArguments.debug.contains("-fitrah-fake-player-queue-dead") {
            return FixtureQueueSource(deadItems: true)
        }
        if LaunchArguments.debug.contains("-fitrah-fake-player-queue") {
            return FixtureQueueSource(deadItems: false)
        }
        #endif
        if args.queueChannelId != nil { return ChannelQueueSource(browse: container.browse, channelTitle: args.channelName) }
        return LivePlaylistQueueSource(client: container.innerTube.browse, titles: container.titles, gate: container.browseGate)
    }
}

/// Owner 2026-11-14: the last Up Next row scrolled into view pages the queue now (`loadMoreUpNext`). Scroll
/// visibility, not `.onAppear`: the phone's column is a plain `VStack`, where every row "appears" at once. A page that
/// still fits on screen brings its new last row into view, so a short list fills itself (the tablet-grid rule).
private struct UpNextEnd: ViewModifier {
    let model: PlayerViewModel
    let index: Int

    func body(content: Content) -> some View {
        content.onScrollVisibilityChange { visible in
            guard visible, index == model.queue.items.count - 1 else { return }
            Task { await model.loadMoreUpNext() }
        }
    }
}

private extension ContentItem {
    var withoutChannel: ContentItem { var row = self; row.channelTitle = nil; return row }
}

#if DEBUG
/// Same bundled fixture as `FixturePlayerResolver`, tagged `.hls` instead of `.progressive` so
/// `PlayerViewModel.map` resolves to `.ready`, not `.rung2Progressive` -- rung-1 chrome with no real
/// HLS asset and no network. It is one rendition, so it offers no quality menu (`QualityOption.menu(for:)`).
/// `AVPlayer` plays the local file identically either way; only this app's own state-mapping tag differs.
private struct FixtureHLSPlayerResolver: StreamResolving {
    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        guard let url = Bundle.main.url(forResource: "player-fixture", withExtension: "mp4") else {
            throw ExtractionError.transport("player-fixture.mp4 missing from the app bundle")
        }
        return Resolved(stream: .hls(url: url, isLive: false, audioOnlyURL: nil, captionTracks: []),
                         client: .visionos, userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}
}

/// Resolves every video id to `player-fixture.mp4` (`ios/FitrahTube/Resources/`), a 2s local clip
/// generated with AVFoundation for exactly this purpose (no ffmpeg on the build machine, no network
/// dependency in the UI-test rig). `.progressive`, not `.hls`: the fixture is a plain local file,
/// which AVPlayer plays natively without an HLS manifest -- `PlayerScreen` routes `.rung2Progressive`
/// through the same `PlayerHostView` as `.ready`, so this still exercises the real playback path.
/// `long` (`-fitrah-fake-player-long`, `MiniPlayerChecks`): the same clip repeated to 10 minutes, so a probe can tell
/// "still playing" and "not restarted" from the clock.
private struct FixturePlayerResolver: StreamResolving {
    var long = false

    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        // B5: `-fitrah-fake-player-queue-dead`'s unplayable ids.
        if videoId.hasPrefix("dead-") { throw ExtractionError.unavailable(videoId: videoId) }
        guard let url = Bundle.main.url(forResource: "player-fixture", withExtension: "mp4") else {
            throw ExtractionError.transport("player-fixture.mp4 missing from the app bundle")
        }
        return Resolved(stream: .progressive(url: long ? try await Self.repeated(url) : url, label: "360p"),
                        client: .visionos, userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}

    /// The clip 300 times over, remuxed once per install (passthrough, no re-encode) into Caches. Exported to a unique
    /// name and then moved, so a concurrent resolve or a killed export never leaves a half file under the final name.
    private static func repeated(_ clip: URL) async throws -> URL {
        let out = URL.cachesDirectory.appending(path: "player-fixture-long.mp4")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        let asset = AVURLAsset(url: clip)
        let range = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let composition = AVMutableComposition()
        for _ in 0..<300 { try await composition.insertTimeRange(range, of: asset, at: composition.duration) }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw ExtractionError.transport("no passthrough export for the fixture clip")
        }
        let partial = URL.cachesDirectory.appending(path: "\(UUID().uuidString).mp4")
        try await export.export(to: partial, as: .mp4)
        if (try? FileManager.default.moveItem(at: partial, to: out)) == nil {   // another resolve won the race
            try? FileManager.default.removeItem(at: partial)
        }
        return out
    }
}

/// Task 9 screenshot rig: `.transport` maps to `.error(messageKey: "player_error_message")` --
/// the real error path a network failure takes, exercised here with no network at all.
private struct FixtureErrorResolver: StreamResolving {
    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        throw ExtractionError.transport("fixture error")
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}
}

/// Task 9 screenshot rig: `.unavailable` maps to `.contentUnavailable` (ruling 14: one
/// non-retryable "not playable" surface for every terminal not-available reason).
private struct FixtureUnavailableResolver: StreamResolving {
    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        throw ExtractionError.unavailable(videoId: videoId)
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}
}

/// Task 9 screenshot rig: `.cooldown(until:)` maps straight through to `StreamState.cooldown`.
/// 45s out so the captured frame always shows a non-trivial countdown.
private struct FixtureCooldownResolver: StreamResolving {
    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        throw ExtractionError.cooldown(until: Date().addingTimeInterval(45))
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}
}

/// Playback hardening (plan Task 7; final review M3): a two-rung ladder that honours `demote`, both
/// rungs on the local server `screenshots.sh` runs. Rung 1 (`.hls`) serves its playlist and two
/// 1 s segments, then answers HTTP 401 -- the production shape, ready -> segment 401 ->
/// `.playbackError` -- so the REAL coordinator reads a real 401 out of AVPlayer's error log. Rung 2
/// (the sibling `rung2/` playlist, all segments served) is tagged `.progressive`, so the rung-2 pill
/// shows. A forced rung-1 re-resolve THROWS: rung 1 refuses this client for good (V2Brp_esIVI), so a
/// same-rung retry after a 401 is the wrong answer and must show -- without spec R4's 401 rule the
/// ladder would otherwise still reach rung 2 one retry later and the proof would stay green.
private actor FixtureLadderResolver: StreamResolving {
    let rung1: URL
    private var demoted = false

    init(rung1: URL) { self.rung1 = rung1 }

    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind,
                 sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        guard demoted else {
            if forceRefresh { throw ExtractionError.transport("rung 1 re-resolved after its 401") }
            return Resolved(stream: .hls(url: rung1, isLive: false, audioOnlyURL: nil, captionTracks: []),
                            client: .visionos, userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
        }
        let rung2 = rung1.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("rung2/master.m3u8")
        return Resolved(stream: .progressive(url: rung2, label: "360p"), client: .android,
                        userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
    }

    func demote(_ videoId: String, failed: ClientFamily) async { demoted = true }
}

/// Playback Phase 2 (spec R34): the 360p half of the swap proof -- the fixture's muxed clip from the local Range server,
/// tagged `.progressive` so the rung-2 pill shows.
private struct FixtureSyntheticResolver: StreamResolving {
    let base: URL

    func resolve(_ videoId: String, purpose: Purpose, kind: RequestKind, sourceChannelId: String?, forceRefresh: Bool,
                 requiresMuxed: Bool, requiresHLS: Bool) async throws -> Resolved {
        var resolved = Resolved(stream: .progressive(url: base.appending(path: "muxed.mp4"), label: "360p"), client: .android,
                                userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
        // As the ANDROID answer lists them: the HD model's sizes, so the menu is there while the 360p plays.
        if let data = try? await URLSession.shared.data(from: base.appending(path: "synthetic.json")).0,
           let model = try? JSONDecoder().decode(SyntheticHLS.self, from: data) {
            resolved.videoSizes = QualityOption.sizes(of: model)
        }
        return resolved
    }

    func demote(_ videoId: String, failed: ClientFamily) async {}
}

/// The HD half: three seconds in, the synthetic fixture (two avc1 renditions + AAC, the shipping loader, byte ranges
/// from the Range server). Synthetic test-pattern media; no YouTube content.
private func fixtureHD(base: URL) -> HDUpgrade {
    HDUpgrade(upgrade: { _ in
        try? await Task.sleep(for: .seconds(3))     // the swap lands after >= 3 s of 360p: the UI test's restart check
        guard let response = try? await URLSession.shared.data(from: base.appending(path: "synthetic.json")),
              var model = try? JSONDecoder().decode(SyntheticHLS.self, from: response.0) else { return nil }
        for i in model.video.indices { model.video[i].url = base.appending(path: model.video[i].url.relativeString) }
        for i in model.audio.indices { model.audio[i].url = base.appending(path: model.audio[i].url.relativeString) }
        var hd = Resolved(stream: .hls(url: URL(string: "\(SyntheticHLSLoader.scheme)://\(UUID().uuidString)/master.m3u8")!,
                                       isLive: false, audioOnlyURL: model.audio.first?.url, captionTracks: [], synthetic: model),
                          client: .tvSamsung, userAgent: "FitrahTube/DebugFixture", resolvedAt: Date(), expiresAt: nil)
        hd.audioOnly = model.audio.first            // as `StreamResolver.mintHD`
        return hd
    }, failed: { _ in }, refused: {})
}

/// B5 screenshot rig: one page of eight fixture items. With `deadItems`, three ids carry the
/// `dead-` prefix that `FixturePlayerResolver` refuses, so the walk skips them.
private struct FixtureQueueSource: PlaylistQueueSource {
    let deadItems: Bool

    func retitle(_ items: [ContentItem]) async -> [ContentItem] { items }

    func page(playlistId: String, continuation: String?) async throws
        -> (items: [ContentItem], continuation: String?) {
        let ids = deadItems
            ? ["fixture-1", "dead-2", "dead-3", "dead-4", "fixture-5", "fixture-6", "fixture-7", "fixture-8"]
            : (1...8).map { "fixture-\($0)" }
        return (ids.enumerated().map { i, id in
            ContentItem(video: VideoItem(id: id, title: "Lecture \(i + 1): Tafsir of Surah Al-Kahf",
                                         channelName: "Fixture Channel", durationSeconds: 600 + i * 90,
                                         thumbnailURL: nil))
        }, nil)
    }
}

#Preview {
    PlayerScreen(args: PlayerArgs(videoId: "preview"))
        .environment(\.container, .sharedFake)
}
#endif

/// AVKit's button backing: its glass on iOS 26, which AVKit draws there; the player's scrim circle before it.
private struct AVKitBacking: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular, in: .circle).environment(\.colorScheme, .dark)
        } else {
            content.background(.black.opacity(0.55), in: Circle())
        }
    }
}

/// The mini window's controls over the video (spec: tap to expand, play/pause, ✕ at the top end). Play/pause is hidden
/// during a cast, so a tap can never start local audio: the TV plays.
struct MiniControls: View {
    let model: PlayerViewModel?

    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @State private var playing = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { router.expandPlayer() }
                .accessibilityLabel(String(localized: "player_action_expand"))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { router.expandPlayer() }
                .accessibilityIdentifier("player.mini")
            if !container.castController.isSessionActive, let model, let player = model.currentPlayer {
                Button { toggle(player, model) } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").shortsGlyph()
                }
                .accessibilityLabel(String(localized: playing ? "player_action_pause" : "player_action_play"))
                .accessibilityIdentifier("player.mini.playPause")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onReceive(player.publisher(for: \.rate).receive(on: RunLoop.main)) { playing = $0 > 0 }
            }
            // A smaller disc than play/pause, inset from the corner; the hit target stays 44 pt.
            Button { router.closePlayer() } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .frame(width: 28, height: 28)
                    .background(.black.opacity(0.55), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "player_action_close"))
            .accessibilityIdentifier("player.mini.close")
        }
    }

    /// A Play is the user's, so it lifts the hold here, as `ShortsScreen.swipe` does (the Shorts tap's is lifted by its
    /// host's time observer, `PlayerViewModel.heldByOpen`).
    private func toggle(_ player: AVPlayer, _ model: PlayerViewModel) {
        if player.rate > 0 {
            player.pause()
        } else {
            model.heldByOpen = false
            Self.play(player)
        }
    }

    /// J1: an item that played to its end starts again from the top. A single video stays on its last frame
    /// (`PlayerViewModel.playToEnd`) for AVKit's replay, which the mini window hides, and `play()` there does nothing.
    static func play(_ player: AVPlayer) {
        if let item = player.currentItem, item.duration.isNumeric, player.currentTime() >= item.duration {
            player.seek(to: .zero)
        }
        player.play()
    }
}
