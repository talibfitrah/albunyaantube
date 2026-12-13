import InnerTubeKit
import SwiftUI

/// The Me screen's favorites block.
///
/// `me_favorites` is byte-identical to `favorites_title` in all three locales; `SectionHeader`'s
/// built-in `see_all` is likewise byte-identical to `me_see_all`, which is why no fourth spelling
/// of either is authored here.
struct MeFavoritesSection: View {
    let maxRows: Int
    let onSeeAll: () -> Void

    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @State private var viewModel: FavoritesViewModel?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if let viewModel {
                SectionHeader(
                    emoji: nil,
                    title: String(localized: "me_favorites"),
                    onSeeAll: viewModel.items.isEmpty ? nil : onSeeAll
                )
                if viewModel.items.isEmpty {
                    EmptyStateView(systemImage: "heart", title: String(localized: "favorites_empty_title"),
                                   message: String(localized: "favorites_empty_subtitle"))
                } else {
                    ForEach(viewModel.items.prefix(maxRows), id: \.videoId) { item in
                        VideoRow(item: viewModel.contentItem(for: item), subtitle: item.channelName) {
                            router.push(.player(viewModel.playerArgs(for: item)))
                        }
                    }
                }
            }
        }
        .task {
            if viewModel == nil { viewModel = FavoritesViewModel(store: container.favorites) }
        }
    }
}

/// Ruling C5's second Me screen, over LOCAL stores only: the chip rail (subscriptions + saved
/// playlists, merged), the favorites row, a Saved link and the kebab. No feed (Tasks 14-16), no
/// History rows (F10), no Content/Pending tabs (F14).
struct MeSignedInView: View {
    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @Environment(\.widthClass) private var widthClass
    @Environment(\.locale) private var locale

    @State private var model: MeViewModel?
    @State private var showSignOutConfirm = false
    /// Task 30: the one-time import offer. The PERSISTED half is `SettingsStore.importOfferShown`,
    /// written by `consumeImportOffer()` before this is ever set — this flag only drives the sheet.
    @State private var showImportOffer = false
    @State private var paginationGuard = PaginationGuard()
    /// Geometry *state*, not an event (gate B1-C1), exactly as `ContentListView` keeps it.
    @State private var feedFits = false
    /// RULINGS #24's one transient-error surface, the way Home reports a failed reload that kept
    /// its rows (`HomeView.swift:65`): it announces to VoiceOver and carries a real dismiss
    /// control, neither of which the bare `Text` this replaces had.
    @State private var feedBanner: BannerMessage?
    /// The two refreshes that are NOT owned by `.task`/`.refreshable` (a subscription change and a
    /// chip tap). Held so the next one supersedes the previous one in a single slot.
    ///
    /// R7-P3: the `.onDisappear` cancel below stops THIS wrapper and nothing more. The round itself
    /// runs in `MeFeedRepository.refresh`'s unstructured `Task`, awaited with a plain `await
    /// task.value` and no `withTaskCancellationHandler` — deliberately, unlike
    /// `AccountSession.refresh`, because the round is SHARED: cancelling it on one screen's
    /// dismissal would cancel it for every other caller coalesced onto it. Only supersession ends a
    /// round. Nothing is leaked by that: the coalescer admits no second fan-out and the generation
    /// guard refuses a superseded round's writes.
    @State private var refreshTask: Task<Void, Never>?

    /// The container's ONE feed repository, not a per-view `@State`: it holds the loaded-week depth
    /// and the per-channel refresh bookkeeping, which must survive this view being rebuilt.
    private var feed: MeFeedRepository { container.meFeed }

    private static let topAnchor = "me-signed-in-top"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg(widthClass)) {
                    Color.clear.frame(height: 0).id(Self.topAnchor)
                    if let model {
                        // Fix round 1 / M4: TWO readers of the one favorites store, deliberately.
                        // `model.favoriteTiles` decides the whole-screen empty state (it is the
                        // only place that has to know about chips as well), while the section
                        // reads the store itself and applies the same cap through `maxRows`. One store, one order, so the two can never disagree; the
                        // day the section needs to render something the view model computes, it
                        // takes the rows instead of the cap.
                        if !(model.chips.isEmpty && model.favoriteTiles.isEmpty) {
                            chipRail(model)
                            MeFavoritesSection(maxRows: MeViewModel.maxFavoriteTiles) {
                                router.push(.favorites)
                            }
                        // Task 30 / fork F14: the whole-screen empty state is Android's
                        // `b.meEmpty.root` (`MeFragment.kt:400-404`), and it speaks for the CONTENT
                        // tab only. Someone whose only content is awaiting review has an empty
                        // Content tab by definition, so on Pending it must stay out of the way —
                        // otherwise "nothing here" covers the very list they opened the tab to see.
                        } else if model.selectedTab != .pending {
                            emptyState
                        }
                        savedLink
                        if model.showsTabs { tabBar(model) }
                        // Fork F14: ONE of the two, never both. The feed's own empty state speaks
                        // for the feed only — the `selectedTab != .pending` gate above is what
                        // keeps "nothing here" off the pending list (`MeFragment.kt:51-59`).
                        if model.selectedTab == .pending {
                            awaitingSection(model)
                        } else {
                            feedSection(model)
                        }
                    }
                }
                .padding(Spacing.md(widthClass))
            }
            .refreshable {
                paginationGuard.reset()
                await refreshFeed(model?.subscribedChannelIds ?? [], force: true)
            }
            .onContentFits { fits in
                feedFits = fits
                triggerFeedAutoFill()
            }
            // The companion every other autofill site pairs with `onContentFits`
            // (`ContentListView.swift:51,101`): re-arm the guards after each completed load rather
            // than relying on the fit margin alone changing.
            .onChange(of: feed.weeks) { _, _ in triggerFeedAutoFill() }
            .onChange(of: router.scrollToTopSignal) { _, signal in
                guard signal?.tab == .me else { return }
                withAnimation { proxy.scrollTo(Self.topAnchor, anchor: .top) }
            }
            // Android's `.drop(1)` (`MeViewModel.kt:181-195`): a nil `old` is the model being built,
            // which the `.task` below already covers -- refreshing here too would double-fetch every
            // channel on first appearance. Every LATER change (subscribe/unsubscribe elsewhere, an
            // import that graduates) reaches the feed, which is the bug that comment describes: a
            // fresh install that opened Me before subscribing would otherwise stay empty forever.
            .onChange(of: model?.subscribedChannelIds.count) { old, _ in
                guard old != nil, let model else { return }
                start { await refreshFeed(model.subscribedChannelIds, force: false) }
            }
        }
        .background(Color.background.ignoresSafeArea())
        .transientBanner($feedBanner)
        .navigationTitle(String(localized: "nav_me"))
        .toolbar { ToolbarItem(placement: .topBarTrailing) { kebab } }
        .signOutConfirmation(isPresented: $showSignOutConfirm) { model?.signOut() }
        .alert(String(localized: "import_offer_title"), isPresented: $showImportOffer) {
            Button(String(localized: "import_offer_negative"), role: .cancel) {}
            Button(String(localized: "import_offer_positive")) { router.push(.importFromYouTube) }
        } message: {
            Text(String(localized: "import_offer_message"))
        }
        .onDisappear { refreshTask?.cancel() }
        .task {
            // Bound once and read back from the local, never from the `@State` this closure just
            // wrote: a `@State` write is not visible to the writing closure, and a nil read here
            // would refresh over an EMPTY channel list -- which `.onChange`'s `guard old != nil`
            // deliberately never retries.
            let model = self.model ?? MeViewModel(session: container.session, favorites: container.favorites,
                                                  subscriptions: container.subscriptions,
                                                  savedPlaylists: container.savedPlaylists,
                                                  settings: container.settings,
                                                  canImportFromYouTube: { container.canImportFromYouTube })
            self.model = model
            #if DEBUG
            // Task 30 screenshot hook: the rig cannot tap a segmented control, and the Pending tab
            // is not the default, so `me-pending-tab` needs a way to land on it.
            if LaunchArguments.debug.contains("-fitrah-me-pending") { model.select(tab: .pending) }
            #endif
            // Task 30 (fork F14), `MeFragment.kt:428-445`: at most once ever. `consumeImportOffer()`
            // writes the persisted flag BEFORE answering, so a second arrival here — a tab revisit,
            // a relaunch mid-dialog — cannot fire a second. Part B gate (ruling c / stage 3 M-5):
            // BEFORE the refresh, not after — the alert needs nothing the refresh produces, a cold
            // start with many subscriptions is a seconds-long fan-out, and a tab left during that
            // await used to spend the one offer with no alert ever shown.
            showImportOffer = model.consumeImportOffer()
            // Ruling F6's burst-if-stale, and the ONLY scheduled refresh there is: foreground only,
            // no `BGAppRefreshTask`, no `UIBackgroundModes`. `force: false` leaves the TTL and the
            // backoff ladder in charge, so a tab revisit inside 30 min sends nothing at all.
            await refreshFeed(model.subscribedChannelIds, force: false)
        }
        // Part B gate (stage 3 M-3): when the queue empties the stored selection resets too, so
        // the next awaiting row does not switch the user onto Pending with no tap.
        .onChange(of: model?.showsTabs) { _, shows in if shows == false { model?.queueEmptied() } }
    }

    /// One refresh, one banner. Posted per COMPLETED refresh rather than from
    /// `.onChange(of: feed.lastError)`, which cannot fire twice for the same message and so would
    /// stay silent on a second failed pull-to-refresh.
    ///
    /// R7-P2: the banner comes from THIS call's return value, never from `feed.lastError`. A
    /// follower and a superseded leader both return without writing that box, so reading it
    /// unconditionally banner'd an older failure over a refresh that had actually succeeded.
    private func refreshFeed(_ channelIds: [String], force: Bool) async {
        if let error = await feed.refresh(channelIds: channelIds, force: force) {
            feedBanner = BannerMessage(text: error)
        }
    }

    /// The one unstructured-task slot: the previous occupant is cancelled first, and `.onDisappear`
    /// cancels the last one.
    private func start(_ work: @escaping @MainActor () async -> Void) {
        refreshTask?.cancel()
        refreshTask = Task { await work() }
    }

    // MARK: - Chips

    /// A complete local list, so the pagination rule does not apply (Global Constraints) — there is
    /// no `loadMore()` behind it and never will be.
    private func chipRail(_ model: MeViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.sm) {
                ForEach(model.chips) { chip in
                    MeChip(title: chip.title, avatarURL: chip.avatarURL,
                           isSelected: model.selectedChipId == chip.id) {
                        // Android `MeFragment.onChipClicked`: a saved playlist's chip opens the playlist.
                        if chip.kind == .playlist {
                            router.push(.playlist(id: chip.id, title: chip.title, category: nil, count: nil,
                                                  thumbnailURL: chip.avatarURL))
                            return
                        }
                        // A channel chip: tap-to-select, tap-again-to-clear.
                        let next = model.selectedChipId == chip.id ? nil : chip.id
                        model.setFilter(next)
                        // Only a channel chip filters the feed (the Atom feed is per channel); feedFilter
                        // still drops a playlist id restored from an older selection.
                        let feedFilter = MeViewModel.feedFilter(for: next, in: model.chips)
                        // Cleared in the TAP, not in the rebucket that follows: a `.task(id:)` runs
                        // after the render, so the frame between the tap and the rebucket would
                        // show the old weeks under the new chip.
                        feed.setFilter(feedFilter)
                        paginationGuard.reset()
                        start { await feed.rebucket(filter: feedFilter) }
                    }
                }
            }
            .padding(.horizontal, Spacing.xs)
        }
    }

    // MARK: - Fork F14: the tab bar and the pending list

    /// A segmented control, the native shape of Android's two-tab `TabLayout`. Rendered ONLY when
    /// something is pending (`showsTabs`): an empty queue would otherwise leave permanent chrome
    /// over a screen with nothing to switch to (`MeFragment.kt:352-368`).
    private func tabBar(_ model: MeViewModel) -> some View {
        Picker(String(localized: "me_awaiting_section_title"), selection: Binding(
            get: { model.selectedTab },
            // `select(tab:)`, not a raw write: a same-value assignment is a no-op there, so a
            // background sync landing the first pending item cannot churn the screen (`:387-406`).
            set: { model.select(tab: $0) }
        )) {
            Text(String(localized: "me_tab_content")).tag(MeTab.content)
            Text(Format.localizedFormat("me_tab_pending", locale: locale, Int64(model.awaitingCount)))
                .tag(MeTab.pending)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("me.tabs")
    }

    /// `AwaitingImportsAdapter`: a header carrying the total, then channels, then playlists, then
    /// videos. **No row is tappable** — these ids are not in the registry, so there is nothing to
    /// open; a row that navigated would 404 on the very screen it reached.
    private func awaitingSection(_ model: MeViewModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Text(String(localized: "me_awaiting_section_title"))
                    .font(TypeScale.subtitle)
                    .foregroundStyle(Color.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text(Format.localizedFormat("me_awaiting_count", locale: locale,
                                            Int64(model.awaitingCount)))
                    .font(TypeScale.itemMeta)
                    .foregroundStyle(Color.textSecondary)
            }
            ForEach(model.awaitingItems) { item in
                HStack(spacing: Spacing.md(widthClass)) {
                    RemoteImage(url: item.thumbnailURL)
                        .frame(width: 96, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.homeThumbnail))
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(item.title)
                            .font(TypeScale.body(widthClass))
                            .foregroundStyle(Color.textPrimary)
                            .lineLimit(2)
                        Text(String(localized: "me_awaiting_pending_label"))
                            .font(TypeScale.itemMeta)
                            .foregroundStyle(Color.submissionPending)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("me.awaiting.row.\(item.id)")
            }
        }
    }

    // MARK: - Feed

    /// The week-bucketed feed over the subscribed channels' Atom caches. `LazyVStack`, not the
    /// enclosing plain `VStack`: `onAppear` in a non-lazy stack fires for every SECTION at once,
    /// which would make the per-section load-more trigger below page the whole cache on first
    /// render. (The single `Color.clear` sentinel that trigger replaced is gone — R7-P1 #2.)
    @ViewBuilder
    private func feedSection(_ model: MeViewModel) -> some View {
        LazyVStack(alignment: .leading, spacing: Spacing.lg(widthClass)) {
            // WHAT, never WHY: `me_refresh_error` says the feed didn't refresh and how to retry,
            // and it is delivered by the banner above (`refreshFeed`) rather than as a line of
            // low-emphasis body text no assistive technology announced.
            // Task 19: feed empty-state copy — an EMPTY, not-refreshing feed still renders
            // nothing, because saying so needs a string this round is not allowed to author.
            if feed.isRefreshing && feed.weeks.isEmpty {
                ProgressView()
                    .tint(.brand)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.md(widthClass))
                    .accessibilityLabel(String(localized: "loading"))
            }
            ForEach(feed.weeks) { week in
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    SectionHeader(emoji: nil, title: Self.weekTitle(week.index, locale: locale), onSeeAll: nil)
                    // `MeWeekSectionAdapter.kt`: the week's Shorts in their own row above its videos.
                    let shorts = week.items.filter(\.isShort)
                    if !shorts.isEmpty { shortsRow(shorts, model) }
                    ForEach(week.items.filter { !$0.isShort }, id: \.id) { feedRow($0) }
                }
                // R7-P1 #2: the scroll-position half of the pagination rule, hung on the LAST
                // SECTION the way `ContentListView` hangs it on the last rows
                // (`contentGrid`'s `index >= items.count - 5`). It used to be one structurally
                // stable `Color.clear` sentinel below this `ForEach`, with no `.id()` and a fixed
                // position in the stack: it fired `onAppear` ONCE and never again while it stayed
                // rendered, so a feed whose weeks are short bought exactly one extra week and then
                // stalled with the rest already in `allWeeks`. Every appended week is a new
                // section with a new identity, so this re-arms itself.
                .onAppear {
                    guard week.id == feed.weeks.last?.id else { return }
                    feed.loadMoreWeeks()
                }
            }
        }
    }

    /// `me_week_this` / `me_week_last` / `me_week_n_ago`, looked up in the passed locale's own
    /// `.lproj` so the count renders in that language's digits regardless of the device language.
    private static func weekTitle(_ index: Int, locale: Locale) -> String {
        let header = WeekBucket.headerKey(weekIndex: index)
        guard let argument = header.argument else {
            return Format.localizedFormat(header.key, locale: locale)
        }
        return Format.localizedFormat(header.key, locale: locale, Int64(argument))
    }

    /// An Atom row is missing fields, not zero fields: no duration and no view count, so `VideoRow`
    /// renders neither chip nor "0 views".
    private func feedRow(_ item: VideoItem) -> some View {
        let contentItem = ContentItem(id: item.id, type: .video, title: item.title, category: nil,
                                      description: nil, thumbnailURL: item.thumbnailURL,
                                      durationSeconds: nil, uploadedDaysAgo: nil, viewCount: nil,
                                      channelTitle: nil, subscribers: nil, videoCount: nil, itemCount: nil)
        // Humanized HERE from the exact instant, never from the row's own `publishedText`: that
        // string was humanized when the fetch WROTE the cache, so a feed served from cache (or
        // replayed through a 304) would keep saying "2 days ago" indefinitely.
        return VideoRow(item: contentItem,
                        subtitle: AtomFeedFetcher.humanizePublished(from: item.publishedAt, locale: locale)) {
            router.push(.player(PlayerArgs(videoId: item.id, title: item.title,
                                           thumbnailURL: item.thumbnailURL)))
        }
        .accessibilityIdentifier("me.feed.row.\(item.id)")
    }

    /// `item_me_shorts_section.xml` / `item_me_short.xml`: a "Shorts" title over a sideways row of 140 x 220 pt cells.
    private func shortsRow(_ shorts: [VideoItem], _ model: MeViewModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionHeader(emoji: nil, title: String(localized: "me_section_shorts"), onSeeAll: nil)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Spacing.sm) {
                    ForEach(shorts, id: \.id) { item in
                        Button { openShort(item, model) } label: {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                RemoteImage(url: item.thumbnailURL)
                                    .frame(width: 140, height: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: Radius.homeThumbnail))
                                Text(item.title).font(TypeScale.caption).foregroundStyle(Color.textPrimary)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                            }
                            .frame(width: 140, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                        .accessibilityIdentifier("me.feed.short.\(item.id)")
                    }
                }
            }
        }
    }

    /// Owner 2026-12-13: a Me Short opens in the Shorts player, like a channel's, and a swipe up goes on to the Me
    /// feed's next Short, whichever channel it is from (`MeFragment.playVideo`).
    private func openShort(_ item: VideoItem, _ model: MeViewModel) {
        router.push(.shorts(Self.shortsArgs(item, weeks: feed.weeks, chips: model.chips)))
    }

    /// The tapped Short and the loaded weeks' Shorts after it. Each carries its subscription's id, name and avatar (the
    /// chip's), else no channel: one unsubscribed since this feed rendered names nothing (`MeFeedVideo.toShortsItem`).
    static func shortsArgs(_ item: VideoItem, weeks: [WeekSection], chips: [MeChipItem]) -> PlayerArgs {
        let channels = Dictionary(chips.filter { $0.kind == .channel }.map { ($0.id, $0) }) { first, _ in first }
        func contentItem(_ short: VideoItem) -> ContentItem {
            let channel = short.channelId.flatMap { channels[$0] }
            var row = ContentItem(video: short, channelTitle: channel?.title)
            row.channelId = channel?.id
            row.channelAvatarURL = channel?.avatarURL
            return row
        }
        let first = contentItem(item)
        var args = PlayerArgs(item: first)
        args.channelId = first.channelId
        args.channelAvatarURL = first.channelAvatarURL
        args.targetVideoId = item.id
        args.queueItems = weeks.flatMap { $0.items.filter(\.isShort) }.drop { $0.id != item.id }.map(contentItem)
        return args
    }

    /// CLAUDE.md's pagination rule: a page whose loaded weeks already fit the viewport never
    /// scrolls, so the six `PaginationGuard` checks run on every layout delta instead. No async
    /// commit race here -- `loadMoreWeeks()` is synchronous.
    ///
    /// R7-P1 #2: `compactAutoFills: true`, so this runs on PHONES too. Guard 1 refuses compact for
    /// every network-paged list behind it, and rightly; the Me feed's next week costs no request at
    /// all (ruling F4 -- `loadedWeekCount += 1` over `allWeeks`), and a phone whose weeks are short
    /// is exactly the "items already fit, nothing will ever scroll out" case the rule names. Guards
    /// 2-6 are untouched, so guard 6 still hands the page back to the section trigger above the
    /// moment it overflows.
    private func triggerFeedAutoFill() {
        guard !feed.weeks.isEmpty else { return }
        var attempt = paginationGuard
        guard attempt.shouldAutoLoad(widthClass: widthClass, hasMore: !feed.reachedEnd,
                                     paginationError: false, contentFits: feedFits,
                                     itemCount: feed.weeks.reduce(0) { $0 + $1.items.count },
                                     compactAutoFills: true) else {
            paginationGuard = attempt
            return
        }
        feed.loadMoreWeeks()
        paginationGuard = attempt
    }

    private var emptyState: some View {
        EmptyStateView(
            systemImage: "square.stack.3d.up",
            title: String(localized: "me_empty_title"),
            message: String(localized: "me_empty_subtitle"),
            action: (title: String(localized: "me_empty_cta"), run: { router.select(.channels) })
        )
    }

    // MARK: - Saved

    /// Phase 3's Saved screen, reached from the Me tab. Reuses `offline_saved_title` — there is one
    /// spelling of "Saved" in this app.
    private var savedLink: some View {
        Button { router.push(.offline) } label: {
            HStack(spacing: Spacing.md(widthClass)) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Color.brand)
                Text(String(localized: "offline_saved_title"))
                    .font(TypeScale.subtitle)
                    .foregroundStyle(Color.textPrimary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .foregroundStyle(Color.textSecondary)
            }
            .padding(Spacing.md(widthClass))
            .frame(minHeight: 44)
            .background(Color.homeCard, in: RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Kebab

    /// Renders `enabledKebabItems`, NOT `items(isModerator:)`: `.importYouTube` is offered only
    /// when this build has Google sign-in configured. RULING 28 refuses a greyed row that promises
    /// otherwise; every row's DESTINATION is guaranteed by this switch being exhaustive.
    /// No `.disabled(true)` anywhere. The role gate itself is fully tested through the pure
    /// `MeKebabItem.items(isModerator:)`, which needs no rendering.
    @ViewBuilder
    private var kebab: some View {
        if let model, !model.enabledKebabItems.isEmpty {
            Menu {
                ForEach(model.enabledKebabItems, id: \.self) { item in
                    Button {
                        switch item {
                        case .signOut: showSignOutConfirm = true
                        case .profile: router.push(.profile)
                        // Ruling C4's role gate is what puts the next two in `enabledKebabItems`,
                        // and they move together, never on their own.
                        case .mySubmissions: router.push(.mySubmissions)
                        case .suggestContent: router.push(.suggestContent)
                        // Capability, not role — `enabledKebabItems` drops it in a build without
                        // Google sign-in.
                        case .importYouTube: router.push(.importFromYouTube)
                        }
                    } label: {
                        Label(String(localized: String.LocalizationValue(item.titleKey)),
                              systemImage: item.symbolName)
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(String(localized: "menu"))
        }
    }
}

extension View {
    /// The sign-out confirmation, shared by the Me kebab and the Settings Account section.
    /// An `.alert`, never a `confirmationDialog` (CF-B3-11).
    func signOutConfirmation(isPresented: Binding<Bool>, onConfirm: @escaping () -> Void) -> some View {
        alert(String(localized: "settings_account_sign_out_confirm_title"), isPresented: isPresented) {
            Button(String(localized: "settings_account_sign_out_cancel"), role: .cancel) {}
            Button(String(localized: "settings_account_sign_out_confirm_action"), role: .destructive,
                   action: onConfirm)
        } message: {
            Text(String(localized: "settings_account_sign_out_confirm_body"))
        }
    }
}

#if DEBUG
#Preview {
    NavigationStack { MeSignedInView() }
        .environment(\.container, .sharedFake)
}

#Preview("RTL") {
    NavigationStack { MeSignedInView() }
        .environment(\.container, .sharedFake)
        .environment(\.locale, Locale(identifier: "ar"))
        .environment(\.layoutDirection, .rightToLeft)
}
#endif
