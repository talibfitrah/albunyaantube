import SwiftUI

/// The save sheet's presentation identity (`.sheet(item:)`, Task 5 fold-in 2): the videoId, so the
/// sheet stays pinned to the video whose Save was tapped even if the toolbar's `args` advance.
///
/// A wrapper carrying the args, NOT `PlayerArgs: Identifiable` (Cubic P3-2): that conformance was
/// app-wide though only this one sheet needed it, and any future `ForEach`/`sheet` over
/// `PlayerArgs` would then silently treat two different args for the same video (online vs the
/// `offlineItemId` variant) as one identity. Nothing outside this file constructs it.
nonisolated struct SaveSheetArgs: Identifiable {
    let args: PlayerArgs
    var id: String { args.videoId }
}

/// The action row between the player and the metadata panel (spec §10, Android's `PlayerFragment`
/// action-row placement): Favorite, Share, Report, and — Phase 3 Task 5 — Save for offline.
/// The Save slot renders per `SaveAffordance.state` (gate × kill-switch × item status,
/// `OfflineGateTests`' table): nothing at all until the gate affirms (fail-closed; the
/// kill-switch OFF state hides it silently), the quality sheet when saveable, live progress
/// while an item runs, Open when it completed.
struct PlayerToolbar: View {
    let args: PlayerArgs
    /// The per-open `offlineAllowed` answer, fetched once by `PlayerScreen` (reconciliation
    /// note 3); nil = not landed yet = hidden. Defaults keep fixture/preview call sites on the
    /// pre-Phase-3 three-button row.
    var saveGate: GateAnswer? = nil
    /// The remote config's kill-switch (`RemoteConfig.isDownloadsEnabled`), read per open.
    var saveEnabled: Bool = true
    /// Task 7 (`PlayerViewModel.isOfflinePlayback`): while playing a saved file the whole Save
    /// slot is hidden — there is nothing to save and Open would open the screen it's on.
    /// favorite/share/report stay (link sharing is allowed; only media files never leave).
    var isOfflinePlayback: Bool = false

    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @Environment(\.widthClass) private var widthClass
    @Environment(\.locale) private var locale
    @State private var isFavorite = false
    @State private var bannerMessage: BannerMessage?
    /// Captured at the tap, for the reason `saveSheetArgs` is: an advance while the sheet is up replaces `args`.
    @State private var report: ReportContext?
    /// Task 5 review fold-in 2: the args CAPTURED at tap time, not a `Bool` re-reading `self.args`
    /// — `PlayerViewModel.swapArgs` replaces `args` in place on a queue auto-advance, and an
    /// `isPresented` sheet re-evaluating its content closure mid-selection would silently re-aim
    /// the quality picker (and its Save) at the advanced-to video. `.sheet(item:)` keeps the
    /// tapped video; its identity is `SaveSheetArgs.id`
    /// (`SavedScreenTests.theSaveSheetIdentityIs...`).
    @State private var saveSheetArgs: SaveSheetArgs?
    /// Reaches the hosted `GCKUICastButton` so `castSlot`'s own `Button` can replay a tap into it
    /// (cubic R2-6). `@State` so it survives every re-render of this view.
    @State private var castHandle = CastButtonHandle()
    /// Every slot's icon box: 24 pt at the default size (Android's 24dp action icons), scaling with
    /// Dynamic Type like the glyph inside it, so all slots share one box at any size and a large
    /// glyph never spills into its caption.
    @ScaledMetric(relativeTo: .body) private var iconBox: CGFloat = 24

    var body: some View {
        // Equal columns (Android's `layout_weight="1"` row): each slot fills `maxWidth: .infinity`
        // via `slotLabel`, so 3, 4 or 5 slots tile the row, instead of `Spacer`s equalising the
        // gaps while every slot kept its own content width.
        HStack(alignment: .top, spacing: 0) {
            if FavoriteAffordance.isVisible(args: args, isOfflinePlayback: isOfflinePlayback) {
                favoriteButton
            }
            ShareLink(item: args.shareURL, subject: Text(args.title ?? args.videoId),
                      message: Text(args.shareMessage(locale: locale))) {
                toolbarLabel(systemImage: "square.and.arrow.up", title: String(localized: "player_action_share"))
            }
            .accessibilityIdentifier("player.shareButton")
            reportButton
            if !isOfflinePlayback, saveButtonState != .hidden {
                saveSlot
            }
            if CastAffordance.isVisible(castAvailable: container.castController.castAvailable,
                                        isOfflinePlayback: isOfflinePlayback) {
                castSlot
            }
        }
        .frame(maxWidth: widthClass == .compact ? nil : Size.playerActionRowMaxWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Spacing.md(widthClass))
        .padding(.vertical, Spacing.sm)
        .transientBanner($bannerMessage)
        .sheet(item: $report) { context in
            ReportSheet(context: context) {
                bannerMessage = BannerMessage(text: String(localized: "report_success"))
            }
        }
        .sheet(item: $saveSheetArgs) { presented in
            SaveOfflineSheet(args: presented.args)
        }
        // `.task(id:)`, not `.task` (Cubic #12): `PlayerViewModel.swapArgs` mutates `args` in place
        // on every advance / Up Next tap, and an id-less task runs once per view lifetime -- so the
        // heart kept the FIRST video's favorite state for the whole queue.
        .task(id: args.videoId) {
            isFavorite = container.favorites.isFavorite(args.videoId)
        }
    }

    private var favoriteButton: some View {
        Button(action: toggleFavorite) {
            toolbarLabel(systemImage: isFavorite ? "heart.fill" : "heart",
                        title: String(localized: isFavorite ? "player_action_favorited" : "player_action_favorite"))
        }
        .accessibilityIdentifier("player.favoriteButton")
        // Task 10 (spec §6.11 "Favorite, Not favorited" example): a constant role label + a value
        // that carries the toggled state, plus `.isSelected` (same toggle idiom `NavigationRailView`/
        // `SettingsView`'s theme rows already use) -- rather than the visible caption's own
        // Favorite/Favorited swap doubling as the accessibility label.
        .accessibilityLabel(String(localized: "player_action_favorite"))
        .accessibilityValue(String(localized: isFavorite ? "player_action_favorited" : "player_action_not_favorited"))
        .accessibilityAddTraits(isFavorite ? [.isSelected] : [])
    }

    /// `SwiftDataFavoritesStore.isFavorite` reads live from the SwiftData context on every call --
    /// it is not a tracked `@Observable` stored property, so nothing re-renders this view when a
    /// favorite changes elsewhere. `isFavorite` above is therefore local `@State`, flipped
    /// optimistically here for instant feedback and reverted if the store throws -- the
    /// SwiftData-store side of that (a failed save rolling its own mutation back) already happens
    /// inside `SwiftDataFavoritesStore.toggle`; `FavoriteToggle.perform` only has to keep this
    /// view's own `@State` in sync with whichever outcome actually happened.
    private func toggleFavorite() {
        let result = FavoriteToggle.perform(item: args.contentItem, wasFavorite: isFavorite, store: container.favorites)
        isFavorite = result.isFavorite
        bannerMessage = result.banner
    }

    private var reportButton: some View {
        Button {
            report = args.reportContext
        } label: {
            toolbarLabel(systemImage: "flag", title: String(localized: "player_action_report"))
        }
        .accessibilityIdentifier("player.reportButton")
    }

    // MARK: - Cast (Phase 3 Task 8, spec §10)

    /// The SDK's own `GCKUICastButton` (spec §10 names it), captioned like every other slot so the
    /// five-button row stays one shape. The SDK button owns its icon states and the device chooser;
    /// the first tap is also what starts discovery, so nothing here does.
    ///
    /// Cubic R2-6 + re-review m3: the slot is now a `Button` around icon AND caption, exactly like
    /// its four siblings, and it REPLAYS the tap into the SDK button (`CastButtonHandle.tap`). Two
    /// earlier shapes both failed the ≥44 pt floor from opposite sides: `.frame(minWidth: 44,
    /// minHeight: 44)` on the representable padded only the SwiftUI layout box, leaving the
    /// `UIButton`'s own rect — its hit area AND its accessibility frame — at 24×24; and resizing
    /// the `UIButton` to 44×44 grows the toolbar row by a measured 22 pt (fix round 1 measured the
    /// same 20 pt from the SwiftUI side) and drops the cast caption out of line with the others.
    /// The wrapping `Button` gives the slot its siblings' whole-slot target and a real button
    /// element carrying the label/value, at the row's existing size.
    ///
    /// Fix round 1 (review Important 3) asked for a real button element rather than the
    /// `.accessibilityElement(children: .combine)` non-button it replaced; a SwiftUI `Button` is
    /// one, so the UI test still finds `player.castButton` in `buttons`. The `favoriteButton`
    /// idiom in full: a constant role label plus a VALUE carrying the live state (the connected
    /// receiver's name). The SDK button is hidden from accessibility so the slot is ONE element.
    // ponytail: the SDK button hides its own glyph in one state (`startDiscoveryAfterFirstTap...`
    // docs: after the first tap, with no Wi-Fi connection), which would leave this slot's caption
    // standing over an invisible icon. Reading `castState` to hide the whole slot needs a second
    // SDK observer in `CastController`; add it if that state is ever seen in practice.
    private var castSlot: some View {
        Button {
            castHandle.tap()
        } label: {
            slotLabel(title: String(localized: "player_action_cast")) {
                CastButton(handle: castHandle)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("player.castButton")
        .accessibilityLabel(String(localized: "player_action_cast"))
        .accessibilityValue(container.castController.connectedDeviceName ?? "")
    }

    // MARK: - Save for offline (Phase 3 Task 5)

    /// The row for this video, live from the `@Observable` store — progress re-renders as the
    /// manager persists `bytesWritten` (Task 4's throttle), no extra plumbing.
    private var offlineItem: OfflineItem? {
        container.offlineStore.items.first { $0.videoId == args.videoId }
    }

    private var saveButtonState: SaveButtonState {
        SaveAffordance.state(gate: saveGate, downloadsEnabled: saveEnabled,
                             itemStatus: offlineItem.flatMap { OfflineStatus(rawValue: $0.status) })
    }

    /// The `favoriteButton` a11y idiom: a constant role label (`offline_save`) plus a value that
    /// carries the current state, instead of the visible caption doubling as the label.
    @ViewBuilder private var saveSlot: some View {
        switch saveButtonState {
        case .save:
            Button {
                saveSheetArgs = SaveSheetArgs(args: args)
            } label: {
                toolbarLabel(systemImage: "arrow.down.circle", title: String(localized: "offline_save"))
            }
            .accessibilityIdentifier("player.saveButton")
            .accessibilityLabel(String(localized: "offline_save"))
        case .progress:
            slotLabel(title: progressCaption) { SaveProgressRing(fraction: offlineItem?.progressFraction ?? 0) }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("player.saveProgress")
            .accessibilityLabel(String(localized: "offline_save"))
            .accessibilityValue(progressCaption)
        case .open:
            // Task 7: Open plays the saved file directly — the same `.player` route with
            // `offlineItemId` set that the Saved screen's own Open pushes.
            Button {
                guard let itemId = offlineItem?.id else { return }
                var offlineArgs = args
                offlineArgs.offlineItemId = itemId
                router.push(.player(offlineArgs))
            } label: {
                toolbarLabel(systemImage: "checkmark.circle", title: String(localized: "offline_action_open"))
            }
            .accessibilityIdentifier("player.saveButton")
            .accessibilityLabel(String(localized: "offline_save"))
            .accessibilityValue(String(localized: "offline_status_completed"))
        case .hidden:
            EmptyView()
        }
    }

    private var progressCaption: String { SaveProgressRing.caption(offlineItem) }

    private func toolbarLabel(systemImage: String, title: String) -> some View {
        slotLabel(title: title) { Image(systemName: systemImage) }
    }

    /// The ONE slot shape (icon + caption) every variant routes through. The icon sits in a fixed
    /// `iconBox` square, so glyphs of different heights (`square.and.arrow.up` 18 pt vs the 14-15 pt
    /// heart/flag) no longer push their caption to different y; the caption wraps and centres rather
    /// than truncating (Dynamic Type); the column is `.infinity` wide, 44 pt minimum, top-aligned.
    /// The frame and `contentShape` live INSIDE the label so the whole column is the tap target of
    /// the `Button`/`ShareLink` around it, not just the icon and text.
    private func slotLabel<Icon: View>(title: String, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 4) {
            icon().frame(width: iconBox, height: iconBox)
            Text(title).font(TypeScale.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.textPrimary)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .top)
        .contentShape(Rectangle())
    }
}

/// The Save slot's running state, shared by `PlayerToolbar` and `ShortsOverlay`'s rail: a determinate ring,
/// icon-sized. Not `ProgressView(value:).progressViewStyle(.circular)` -- on iOS that renders the indeterminate
/// spinner regardless of the value. `track`: the Shorts rail draws on black, not the app's background.
struct SaveProgressRing: View {
    let fraction: Double
    var track: Color = .textPrimary

    var body: some View {
        ZStack {
            Circle().stroke(track.opacity(0.2), lineWidth: 2)
            Circle().trim(from: 0, to: fraction)
                .stroke(Color.brand, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 20, height: 20)
    }

    /// The Saved row's own status→key mapping (`SavedRowText`), not a third copy of it.
    static func caption(_ item: OfflineItem?) -> String {
        let status = item.flatMap { OfflineStatus(rawValue: $0.status) } ?? .queued
        return String(localized: String.LocalizationValue(SavedRowText.statusKey(status)))
    }
}

extension PlayerArgs {
    /// B4 task 3: shared by `PlayerToolbar` and `ShortsOverlay`'s rail -- ONE share URL, always the
    /// app's own via `ShareLinks` (owner directive 2026-08-27: never a youtube.com / youtu.be link).
    var shareURL: URL { ShareLinks.video(videoId) }

    /// The share body (title + "Watch in FitrahTube" + promo; the URL is its own activity item).
    func shareMessage(locale: Locale) -> String {
        ShareLinks.message(for: .video(videoId), title: title ?? videoId, locale: locale)
    }

    /// Plan C task 3: the player's report context. Parent precedence is Android's kebab path
    /// (`PlayerFragment.kt:1832-1838`): playlist over channel over none.
    var reportContext: ReportContext {
        ReportContext(targetType: .video, targetId: videoId,
                      parentType: playlistId != nil ? .playlist : (channelId != nil ? .channel : nil),
                      parentId: playlistId ?? channelId, contentSubType: isLive ? .livestream : nil)
    }

    /// The favorites-store shape of this video, for `FavoriteToggle.perform`.
    var contentItem: ContentItem {
        // No id fallback: a titleless video is refused by the store until its resolve brings the title (round 7).
        ContentItem(id: videoId, type: .video, title: title ?? "", category: nil,
                    description: description, thumbnailURL: thumbnailURL,
                    durationSeconds: durationSeconds, uploadedDaysAgo: nil, viewCount: viewCount,
                    channelTitle: channelName, subscribers: nil, videoCount: nil, itemCount: nil)
    }
}

/// iOS pipeline stage 5 F1 (Android stage 7 item 2 parity): the offline player's heart needs the
/// duration and channel name the save stamped. A row saved before V8 has no duration, and one saved
/// from a surface with no channel name has none: its favourite would be a 0:00 card with a blank
/// channel the backend refuses (400, dropped as permanent). The heart is hidden for those rather than
/// writing a bad row. Online, nothing changes.
nonisolated enum FavoriteAffordance {
    static func isVisible(args: PlayerArgs, isOfflinePlayback: Bool) -> Bool {
        guard isOfflinePlayback else { return true }
        let channel = args.channelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return args.durationSeconds != nil && !channel.isEmpty
    }
}

/// Pure optimistic-toggle logic (TDD'd in `PlayerToolbarTests` against a fake throwing
/// `FavoritesStore`, no SwiftUI/SwiftData involved): the banner text is chosen from the PRE-toggle
/// state (Phase-1 `FavoritesView` failure-banner pattern), so it reads correctly whether the
/// toggle actually happened or not. `isFavorite` on the success path is read back from the store
/// (not `!wasFavorite`) -- the store flips whatever it actually has persisted, independently of
/// the caller's belief, which can be stale (e.g. `PlayerToolbar`'s `.task` seed hasn't completed
/// yet when the user taps). Negating a stale belief reports the opposite of reality.
enum FavoriteToggle {
    struct Result {
        let isFavorite: Bool
        let banner: BannerMessage
    }

    static func perform(item: ContentItem, wasFavorite: Bool, store: any FavoritesStore) -> Result {
        do {
            try store.toggle(item)
            // T8-R1 fix: the banner text used to be keyed on `wasFavorite` (the caller's PRE-toggle
            // belief) while `isFavorite` above was already correctly read back from the store --
            // when that belief is stale (see `toggleReadsBackTheStoresActualStateWhenTheCallersBeliefIsStale`
            // below), the two disagreed and the banner announced the opposite of what happened.
            // Both are now keyed on the same post-toggle read.
            let now = store.isFavorite(item.id)
            return Result(isFavorite: now, banner: BannerMessage(
                text: String(localized: now ? "player_added_to_favorites" : "player_removed_from_favorites")))
        } catch FavoritesError.missingMetadata {
            // Its title or channel is not known yet (the stream is still resolving): not a failure, a wait.
            return Result(isFavorite: wasFavorite, banner: BannerMessage(text: String(localized: "shorts_download_preparing")))
        } catch {
            return Result(isFavorite: wasFavorite, banner: BannerMessage(text: String(localized: "player_favorite_toggle_error")))
        }
    }
}

#if DEBUG
#Preview {
    PlayerToolbar(args: PlayerArgs(videoId: "preview", title: "Preview video"))
        .environment(\.container, .sharedFake)
}
#endif
