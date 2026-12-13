import AVFoundation
import SwiftUI

/// The pure scrub-bar arithmetic (B4 task 3). A live/unknown duration is 0 or NaN on a real
/// `AVPlayerItem`; both clamp to 0 rather than divide. `time` clamps into `[0, duration]` so a
/// released thumb never seeks past the end.
enum ShortsScrub {
    static func progress(current: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, current.isFinite else { return 0 }
        return min(max(current / duration, 0), 1)
    }

    static func time(progress: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return min(max(progress, 0), 1) * duration
    }

    /// The scrubber's spoken value. I3 (Task 3 review): a live item reports NaN/inf before its
    /// duration is known and `Int64(nan)` traps -- guard, then the one m:ss formatter.
    static func clock(_ seconds: Double) -> String {
        Format.duration(seconds.isFinite ? Int(seconds.clamped) : 0)
    }
}

private extension Double {
    /// `Int(_:)` traps above `Int.max` as surely as on NaN; no clip is a billion seconds long.
    var clamped: Double { min(max(self, 0), 1_000_000_000) }
}

/// The 44 pt circular glyph every Shorts control shares (rail, Back, kebab, and the
/// audio-language / captions menus the main player also draws). I1/I2 (Task 3 review): the SF
/// symbol scaled with Dynamic Type and burst its circle at `.accessibility3`, and the two shared
/// menus measured ~40 pt. One place, one size.
extension View {
    func shortsGlyph() -> some View {
        foregroundStyle(.white)
            .dynamicTypeSize(...DynamicTypeSize.large)
            .frame(width: 44, height: 44)
            .background(.black.opacity(0.55), in: Circle())
    }
}

/// The Shorts chrome over the Task 2 stage (Android `item_shorts_page.xml`, brief §9.2-§9.3): the
/// full-screen tap target, the play/pause flash, the bottom channel/title block, the rail
/// (Like / Share / audio language / captions / Save) and the scrub bar. Back and the kebab live in
/// `ShortsScreen`, over every branch. Exactly ONE `AVPlayer` is ever touched here --
/// `model.currentPlayer`, handed off by `PlayerHostView` -- and it can be nil on the first render,
/// so every control no-ops on nil.
struct ShortsOverlay: View {
    let model: PlayerViewModel
    let args: PlayerArgs
    /// `ShortsScreen`'s, not this overlay's: the overlay is rebuilt per Short (`.id`), and a next from the lock screen
    /// or AirPods would otherwise dismiss a Save sheet the user has not confirmed (as `ShortsScreen.report`).
    @Binding var saveSheetArgs: SaveSheetArgs?

    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @Environment(\.widthClass) private var widthClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    @State private var observer = TimeObserver()
    @State private var progress = 0.0
    @State private var currentSeconds = 0.0
    @State private var editing = false
    /// `.pause`: playback is paused, the play glyph stays until resumed. `.play`: just resumed,
    /// the pause glyph fades after 600 ms (`ShortsPageViewHolder.kt:124-154`).
    @State private var indicator: Indicator?
    @State private var flashTask: Task<Void, Never>?
    @State private var isFavorite = false
    @State private var bannerMessage: BannerMessage?
    /// The regular player's Save slot (`PlayerScreen`'s `saveGate`/`saveEnabled`, fail-closed until both land), per
    /// Short: this overlay is one per Short (`ShortsScreen`'s `.id`), so its task is that Short's gate fetch.
    @State private var saveGate: GateAnswer?
    @State private var saveEnabled = false

    private enum Indicator { case play, pause }

    /// Android `ShortsPageViewHolder.kt:44-60`: no channel row for a blank/nil channel -- an "@"
    /// with nothing after it is worse than no row. Nor without a channel to open (codex 10.2): the id-only deep link
    /// learns its uploader's name from the resolve, for its favourite, but its row is a button (`openChannel`).
    static func showsChannelRow(channelName: String?, channelId: String?) -> Bool {
        !(channelName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !(channelId ?? "").isEmpty
    }

    var body: some View {
        ZStack {
            // ABOVE the host (transport is off, nothing under it wants the tap), BELOW the chrome
            // (so a rail tap is not also a pause).
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: togglePlayPause)
                .accessibilityLabel(String(localized: "player_action_play_pause"))
                .accessibilityAddTraits(.isButton)
                .modifier(ShortsSwipeActions(model: model))

            if let indicator {
                Image(systemName: indicator == .pause ? "play.fill" : "pause.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.white)
                    .frame(width: 112, height: 112)
                    .background(.black.opacity(0.5), in: Circle())
                    .transition(reduceMotion ? .identity : .opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("shorts.playPauseIndicator")
            }

            VStack(spacing: Spacing.sm) {
                Spacer()
                HStack(alignment: .bottom, spacing: Spacing.md(widthClass)) {
                    // Task 4 live check 2: the id-only deep link has neither, and an empty scrim
                    // is a grey bar over the video.
                    if Self.showsChannelRow(channelName: args.channelName, channelId: Self.rowChannelId(args)) || args.title != nil {
                        channelAndTitle
                    }
                    Spacer(minLength: 0)
                    rail
                }
                scrubBar
            }
            .padding(Spacing.md(widthClass))
        }
        .transientBanner($bannerMessage)
        .task {
            isFavorite = container.favorites.isFavorite(args.videoId)
            // `model.args` at the ask, as `PlayerScreen`'s gate: the resolve may have filled the channel since mount.
            let slot = await PlayerScreen.saveSlot(
                for: model.args,
                downloadsEnabled: { await container.innerTube.remoteConfig.current().isDownloadsEnabled },
                gate: { await PlayerScreen.offlineGateAnswer(container.offlineGate, for: model.args) })
            guard let slot, !Task.isCancelled else { return }
            saveEnabled = slot.enabled
            saveGate = slot.gate
        }
        // The periodic observer is an OWNER: (re)start on every player hand-off, cancel on
        // disappear -- the same start/store/cancel discipline `CaptionOverlay` uses.
        .onChange(of: model.currentPlayer, initial: true) { _, player in
            observer.stop()
            guard let player else { return }
            // ponytail: this closure captures the view value (hence `model` and its `currentPlayer`);
            // `observer.stop()` on disappear is what breaks the retention. If B5's holder makes the
            // player outlive this view, revisit with CF-B4-6 / CF-B4-13.
            observer.start(player: player) { time in
                guard !editing else { return }
                currentSeconds = time.seconds
                progress = ShortsScrub.progress(current: time.seconds, duration: duration)
            }
        }
        .onDisappear {
            observer.stop()
            flashTask?.cancel()
        }
    }

    private var duration: Double {
        model.currentPlayer?.currentItem?.duration.seconds ?? 0
    }

    private func togglePlayPause() {
        guard let player = model.currentPlayer else { return }
        flashTask?.cancel()
        if player.rate > 0 {
            player.pause()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { indicator = .pause }
        } else {
            player.play()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { indicator = .play }
            flashTask = Task {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { indicator = nil }
            }
        }
    }

    // MARK: - Bottom block

    @ViewBuilder
    private var channelAndTitle: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if Self.showsChannelRow(channelName: args.channelName, channelId: Self.rowChannelId(args)), let channelName = args.channelName {
                Button(action: openChannel) {
                    HStack(spacing: Spacing.sm) {
                        RemoteImage(url: args.channelAvatarURL)
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())
                        Text(String(format: String(localized: "shorts_channel_handle"), channelName))
                            .font(TypeScale.itemMeta.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    // Task 4: measured 36 pt (the avatar); spec §6.11 wants 44 on every tap target.
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("shorts.channelHandle")
            }
            if let title = args.title {
                Text(title)
                    .font(TypeScale.itemMeta)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    // M5: a tap on the title is a stage tap (play/pause), as on Android. The iOS 26
                    // simulator measured the text and the scrim below swallowing it (2026-11-12).
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("shorts.title")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.sm)
        // Plan §6.11: overlay text on a scrim, never on bare video. Paint only: taps pass to the stage (M5).
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: Radius.thumbnail))
                .allowsHitTesting(false)
        )
    }

    /// The channel the row names: the queue's own, else the uploader once the registry approved it (a lone Short from
    /// any list; owner ruling 2026-12-12, as Android's `nameApprovedUploader`).
    static func rowChannelId(_ args: PlayerArgs) -> String? { args.channelId ?? args.approvedChannelId }

    /// Android `:631-642`: a tap goes to the channel only when the short carries an id.
    private func openChannel() {
        guard let channelId = Self.rowChannelId(args), !channelId.isEmpty else { return }
        router.push(.channel(id: channelId, name: args.channelName, avatarURL: args.channelAvatarURL))
    }

    // MARK: - Rail

    private var rail: some View {
        VStack(spacing: Spacing.md(widthClass)) {
            Button(action: toggleFavorite) {
                railGlyph(isFavorite ? "heart.fill" : "heart")
            }
            .accessibilityIdentifier("shorts.likeButton")
            // M9: the same role label + value pair `PlayerToolbar.favoriteButton` reads ("Favorite,
            // Not favorited") -- one favorites store, one vocabulary. `shorts_like_cd` is Android's
            // visible-glyph description and stays orphaned like `shorts_subscribe`.
            .accessibilityLabel(String(localized: "player_action_favorite"))
            .accessibilityValue(String(localized: isFavorite ? "player_action_favorited" : "player_action_not_favorited"))
            .accessibilityAddTraits(isFavorite ? [.isSelected] : [])

            ShareLink(item: args.shareURL, subject: Text(args.title ?? args.videoId),
                      message: Text(args.shareMessage(locale: locale))) {
                railGlyph("square.and.arrow.up")
            }
            .accessibilityIdentifier("shorts.shareButton")
            .accessibilityLabel(String(localized: "shorts_share_cd"))

            // Hides itself at <=1 option (ruling 52) -- nothing here writes its visibility.
            AudioLanguageMenu(model: model)
            CaptionsMenu(model: model)
            // Android's rail ends with its download button. A saved file has nothing to save (`PlayerToolbar`).
            if !model.isOfflinePlayback { saveButton }
        }
    }

    // MARK: - Save (`PlayerToolbar.saveSlot`'s states, as rail glyphs)

    private var offlineItem: OfflineItem? {
        container.offlineStore.items.first { $0.videoId == args.videoId }
    }

    @ViewBuilder
    private var saveButton: some View {
        switch SaveAffordance.state(gate: saveGate, downloadsEnabled: saveEnabled,
                                    itemStatus: offlineItem.flatMap { OfflineStatus(rawValue: $0.status) }) {
        case .save:
            Button {
                saveSheetArgs = SaveSheetArgs(args: model.args)
            } label: {
                railGlyph("arrow.down.circle")
            }
            .accessibilityIdentifier("shorts.saveButton")
            .accessibilityLabel(String(localized: "offline_save"))
        case .progress:
            SaveProgressRing(fraction: offlineItem?.progressFraction ?? 0, track: .white)
                .shortsGlyph()
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("shorts.saveProgress")
                .accessibilityLabel(String(localized: "offline_save"))
                .accessibilityValue(SaveProgressRing.caption(offlineItem))
        case .open:
            // The saved file, in this same screen (`ShortsScreen`'s offline open), as the toolbar's Open pushes `.player`.
            Button {
                guard let itemId = offlineItem?.id else { return }
                var offlineArgs = model.args.loneShort   // the offline open has no queue
                offlineArgs.offlineItemId = itemId
                router.push(.shorts(offlineArgs))
            } label: {
                railGlyph("checkmark.circle")
            }
            .accessibilityIdentifier("shorts.saveButton")
            .accessibilityLabel(String(localized: "offline_save"))
            .accessibilityValue(String(localized: "offline_status_completed"))
        case .hidden:
            EmptyView()
        }
    }

    private func railGlyph(_ systemImage: String) -> some View {
        Image(systemName: systemImage).shortsGlyph()
    }

    private func toggleFavorite() {
        let result = FavoriteToggle.perform(item: args.contentItem, wasFavorite: isFavorite, store: container.favorites)
        isFavorite = result.isFavorite
        bannerMessage = result.banner
    }

    // MARK: - Scrub bar

    private var scrubBar: some View {
        Slider(value: $progress, in: 0...1) { isEditing in
            // Seek only on release; while dragging the observer stops writing `progress`. M4: the
            // observer stays muted until the seek LANDS, or one pre-seek tick snaps the thumb back.
            guard !isEditing else { editing = true; return }
            guard let player = model.currentPlayer else { editing = false; return }
            let seconds = ShortsScrub.time(progress: progress, duration: duration)
            // The completion runs on AVFoundation's queue, not main -- hop, never assume. Paused,
            // the observer will not tick again, so the landed time is published here or the
            // spoken value stays stale until play. Exact (round 6): the default tolerance lands on a keyframe,
            // and the landed time written back moved the thumb off where it was dropped -- to 0 on a one-keyframe clip.
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] _ in
                let landed = player?.currentTime().seconds ?? seconds
                Task { @MainActor in
                    editing = false
                    currentSeconds = landed
                    progress = ShortsScrub.progress(current: landed, duration: duration)
                }
            }
        }
        .tint(.white)
        // Task 4 / final review I1: the stock slider measures 31 pt; the 44 pt frame alone did not
        // change that (spec §6.11 floor). `contentShape` makes the whole row the hit/a11y area --
        // measured 44 pt on en/ar/a11y3 (CF-B4-7). Declined the plan's `.scaleEffect(y:)` 3 pt
        // track: it halves the hit area along with the picture.
        .frame(height: 44)
        .contentShape(Rectangle())
        .accessibilityIdentifier("shorts.scrubber")
        .accessibilityLabel(String(localized: "shorts_seek_cd"))
        .accessibilityValue(ShortsScrub.clock(currentSeconds))
    }
}
