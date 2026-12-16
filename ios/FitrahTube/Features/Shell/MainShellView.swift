import SwiftUI

/// Android's `MainShellFragment` (`shell-home.md:A1-A6`, spec §6). Compact width keeps a plain
/// `TabView` bottom bar; regular/large replace it with a leading `NavigationRailView` mirroring
/// Android's `NavigationRailView` (task-7b) -- `.tabViewStyle(.sidebarAdaptable)` is NOT used, it
/// renders iPadOS 18+'s floating top capsule bar instead, rejected by the user 2026-08-23 as
/// unlike the Android tablet UI. `TabView` itself is NOT used for the rail layout either: on this
/// SDK its own chrome (the same floating capsule) survives even `.toolbar(.hidden, for: .tabBar)`
/// -- confirmed live on iPad (screenshot showed both the rail AND the capsule at once). Instead
/// the rail layout renders a `ZStack` of all five tabs' `NavigationStack`s permanently (each one's
/// SwiftUI identity never changes, so its state/scroll position survives a tab switch same as
/// `TabView`'s own tab-keeping does), showing only the selected one via `opacity`/
/// `allowsHitTesting`/`accessibilityHidden` -- so a rail tap can never reach hidden chrome that
/// isn't there.
struct MainShellView: View {
    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @Environment(\.widthClass) private var widthClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // task-7b fold-in (task-13): the rail branch used to build all five tabs' `NavigationStack`s
    // unconditionally (see `railStacks`'s doc comment below) -- on iPad that fired every tab's
    // first load at launch. Seeded with the selected tab on first appearance, grown on every
    // subsequent selection; a tab already in the set keeps its state exactly as before (this only
    // gates the *first* mount). The bottom-bar branch needs no such gate: the modern `Tab(...)`
    // view-builder API `tabView` uses already defers a tab's content until first selected.
    @State private var mountedTabs: Set<Tab> = []
    /// The offline banner's height, which every stack is inset by while it shows (`RailInset`): it lies over their bars.
    @State private var bannerHeight: CGFloat = 0
    /// The selected tab's bottom bar height (its root's bottom safe area), which the player layer ends above.
    @State private var tabBarInset: CGFloat = 0
    /// The shell's size without the keyboard: the one measure the mini window's size, and so the lists' end room, comes
    /// from (`PlayerLayer.miniSize`).
    @State private var shellSize: CGSize = .zero
    private var bannerInset: CGFloat { container.network.isOnline ? 0 : bannerHeight }

    private var shellLayout: ShellLayout { ShellLayout(widthClass) }

    var body: some View {
        // The rail lies over the tabs' stacks, which reach the screen's leading edge under it (owner 2026-11-15):
        // UIKit's edge swipe Back is the navigation controller's own recognizer, which only sees touches inside its
        // view, and side by side (an `HStack`) the rail held that edge, so no pushed screen on iPad popped by edge
        // swipe. Everything the shell shows is then kept clear of the rail in ONE place, its leading safe area, so
        // whatever is added here later is too: the offline banner, the transient banner, each stack's cast strip.
        // The stacks' UIKit navigation controllers do not read SwiftUI's horizontal safe area, so `RailInset` gives
        // them the same inset; the rail leaves its edge strip to the edge swipe (`NavigationRailView`).
        ZStack(alignment: .leading) {
            layoutBody
                .safeAreaPadding(.leading, railInset)
            // Outside `layoutBody`, so crossing 600 pt or switching tabs never rebuilds the one player. Below the
            // offline banner, like the stacks' bars (`RailInset`); fullscreen covers everything.
            if let nowPlaying = router.nowPlaying {
                PlayerLayer(nowPlaying: nowPlaying, tabBarInset: tabBarInset, shell: shellSize)
                    .padding(.leading, railInset)
                    .padding(.top, router.isFullscreen ? 0 : bannerInset)
            }
            // Above the player layer, so it never hides them; not drawn in fullscreen, which covers everything.
            if !router.isFullscreen {
                Color.clear
                    .overlay(alignment: .top) { offlineBannerOverlay }
                    // Task 11: the category-filter-applied banner is set by CategoriesView/SubcategoriesView
                    // right before they pop themselves away, so it has to live above the NavigationStacks --
                    // on the shell itself, like Android's Toast (a system overlay that survives the
                    // `navigateUp()` in the same gesture) -- not on a screen that's about to disappear.
                    .transientBanner(bannerBinding)
                    .safeAreaPadding(.leading, railInset)
            }
            if railInset > 0 {
                NavigationRailView(selectedTab: router.selectedTab, onSelect: router.select)
            }
        }
        .background {
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { shellSize = $0 }.ignoresSafeArea(.keyboard)
        }
        .tint(.brand) // shell-home.md:A2 — selected tab/rail item is tint-only, brand green, no pill indicator.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: container.network.isOnline)
        .task { router.shellDidAppear() }
    }

    /// Gate wave-4 V12, accepted: crossing 600 pt mid-session (iPad Split View / Stage Manager
    /// resize -- not rotation, which `WidthClass.init(size:)` deliberately keeps stable) swaps
    /// these two structurally different subtrees, so every tab's content gets a new SwiftUI
    /// identity and its view-local `@State` goes: ViewModels, loaded pages, `PaginationGuard`,
    /// search field text and scroll position. What survives is what lives outside the subtree --
    /// `router.paths` (so the pushed screens are still there), `router.selectedTab`, and this
    /// view's own `mountedTabs` -- so the user lands back where they were, on a list that reloads
    /// its first page. Not cheaply fixable: SwiftUI identity is positional, and the two branches
    /// cannot share one stack set without also sharing one container -- the native `TabView` is
    /// the compact branch's whole point, and the rail branch cannot use it (see the type doc).
    @ViewBuilder
    private var layoutBody: some View {
        switch shellLayout {
        case .bottomBar: tabView
        case .rail: railStacks
        }
    }

    /// Compact width only -- `SwiftUI.Tab` disambiguates the tab-item view builder from this
    /// file's own `Tab` enum.
    private var tabView: some View {
        TabView(selection: selectionBinding) {
            ForEach(Tab.allCases, id: \.self) { tab in
                SwiftUI.Tab(tab.title, systemImage: tab.symbolName, value: tab) {
                    navigationStack(for: tab)
                }
            }
        }
    }

    /// Regular/large width only (see the type doc comment for why `TabView` isn't reused here).
    /// Only tabs in `mountedTabs` (visited at least once) are built; once mounted a tab's
    /// `NavigationStack` stays alive (same identity every render) so its state/scroll position
    /// survives being hidden, same as before -- this only changes when a tab is first built, not
    /// whether it keeps state after that.
    private var railStacks: some View {
        ZStack {
            ForEach(Tab.allCases, id: \.self) { tab in
                if mountedTabs.contains(tab) {
                    navigationStack(for: tab)
                        .opacity(tab == router.selectedTab ? 1 : 0)
                        .allowsHitTesting(tab == router.selectedTab)
                        .accessibilityHidden(tab != router.selectedTab)
                        // T0-1: an opacity change fires neither `.onAppear` nor `.onDisappear`, so
                        // a hidden tab's content had no way to know it was hidden -- and a cast
                        // claimant sitting on one decided `resume: true` and played audio the user
                        // cannot see. The three modifiers above already say "hidden" to layout,
                        // hit-testing and VoiceOver; this says it to the content itself.
                        .environment(\.tabIsSelected, tab == router.selectedTab)
                }
            }
        }
        .onAppear { mountedTabs.insert(router.selectedTab) }
        .onChange(of: router.selectedTab) { _, newValue in mountedTabs.insert(newValue) }
    }

    /// The selected tab's bar height under a screen: its bottom safe area, measured inside `ignoresSafeArea(.keyboard)`,
    /// as that safe area also counts the keyboard while it shows.
    private func tabBarProbe(_ tab: Tab) -> some View {
        Color.clear.onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: {
            if tab == router.selectedTab { tabBarInset = $0 }
        }
        .ignoresSafeArea(.keyboard)
    }

    /// The mini window's room at the end of every screen under it (`MiniRoom`); 0 with no window.
    private var miniRoom: CGFloat { PlayerLayer.miniRoom(router.nowPlaying, shell: shellSize, widthClass: widthClass) }

    /// The rail's width, which everything under it is inset by (`body`); none without a rail, or in fullscreen.
    private var railInset: CGFloat {
        shellLayout == .rail && !router.isFullscreen ? NavigationRailMetrics.width(widthClass) : 0
    }

    private func navigationStack(for tab: Tab) -> some View {
        NavigationStack(path: pathBinding(for: tab)) {
            // Every screen, not only the root: a stack can open straight onto a pushed screen (a deep link, a route),
            // and only a screen that appears can reach its navigation controller.
            rootView(for: tab)
                .modifier(MiniRoom(room: miniRoom))
                .navigationDestination(for: Route.self) {
                    destination(for: $0).modifier(MiniRoom(room: miniRoom))
                        .background(RailInset(leading: railInset, top: bannerInset))
                        .toolbar(router.isFullscreen ? .hidden : .visible, for: .tabBar)
                        .background(tabBarProbe(tab))
                }
                .background(RailInset(leading: railInset, top: bannerInset))
                // On the pushed screens too: a stack opened straight onto one never lays its root out, and the mini
                // window then sat over the tab bar (measured 2026-12-15, `-fitrah-route channel`).
                .background(tabBarProbe(tab))
                // The fullscreen layer covers the bar, but only hiding it (from the stack's top screen, so on every
                // screen) takes it from VoiceOver: `accessibilityHidden` on the `TabView` does not reach the UIKit bar
                // (measured 2026-12-15, `testPlayerB5Task4IPhone`).
                .toolbar(router.isFullscreen ? .hidden : .visible, for: .tabBar)
        }
        // The expanded player covers the stack but not the tab bar, so only the stack goes, from sight and VoiceOver:
        // the player ends at the bar's top, and the stack would show beside the floating bar. The player's own
        // background, so the band around the bar matches it.
        .overlay { if router.nowPlaying?.minimized == false { Color.background.ignoresSafeArea() } }
        .accessibilityHidden(router.nowPlaying?.minimized == false)
        // Task 8 (spec §10): the mini controller pinned above the tab bar while a session is
        // active. `safeAreaInset` INSIDE the tab's stack, not an overlay on the shell: the stack's
        // content area ends above the tab bar, so this is what "above the tab bar" means in both
        // layouts, and the inset also lifts the tab's own scroll content clear of it. Only the
        // SELECTED tab mounts one -- every mounted stack would otherwise hold its own controller.
        // Renders UI only: it drives the receiver, never this app's audio session or local player.
        // MOUNTED on the session, so the SDK's view controller actually loads its view —
        // `miniControlsActive` is written only by that controller's own delegate, so mounting on it
        // made the flag its own precondition and the strip could never appear. The flag drives
        // HEIGHT instead, which still closes the complaint the mount was meant to answer: a
        // connected session with nothing loaded on the receiver (the shape a rejected load leaves
        // behind) collapses to zero height rather than parking an empty strip above the tab bar.
        // Each of these representables makes its OWN controller (`CastController.makeMiniControls`),
        // so a tab switch — which dismantles one wrapper and creates the other in an order SwiftUI
        // does not define — can no longer have the outgoing wrapper's teardown pull a SHARED view
        // controller out of its new parent.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if Self.showsCastStrip(sessionActive: container.castController.isSessionActive,
                                   isSelected: tab == router.selectedTab, fullscreen: router.isFullscreen,
                                   playerOpen: router.nowPlaying != nil) {
                castStrip
                    .frame(height: container.castController.miniControlsActive ? nil : 0)
                    // Needed, and not because of the shared instance —
                    // `CastMiniControls.sizeThatFits` reports the SDK's own `minHeight` whatever
                    // height is proposed (there is no smaller size the control bar is willing to
                    // draw), so at `height: 0` the hosted view overflows and only this keeps it off
                    // screen. The safe-area inset is genuinely 0 either way; this is cosmetic.
                    .clipped()
                    .accessibilityHidden(!container.castController.miniControlsActive)
            }
        }
    }

    /// The player hides the strip while it exists: expanded it covers it, and minimized the two would stack.
    static func showsCastStrip(sessionActive: Bool, isSelected: Bool, fullscreen: Bool, playerOpen: Bool) -> Bool {
        sessionActive && isSelected && !fullscreen && !playerOpen
    }

    @ViewBuilder
    private var castStrip: some View {
        #if DEBUG
        if LaunchArguments.debug.contains("-fitrah-fake-cast") {
            Text(verbatim: "Fixture TV").frame(maxWidth: .infinity, minHeight: 64)
                .foregroundStyle(Color.onBrand).background(Color.brand, ignoresSafeAreaEdges: [])
                .accessibilityIdentifier("cast.miniControls")
        } else {
            CastMiniControls(controller: container.castController)
        }
        #else
        CastMiniControls(controller: container.castController)
        #endif
    }

    @ViewBuilder
    private var offlineBannerOverlay: some View {
        if !container.network.isOnline {
            OfflineBanner()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannerHeight = $0 }
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// A plain `onChange(of: selectedTab)` never fires on reselect -- SwiftUI only calls it when
    /// the value actually differs, and tapping the current tab reassigns the same case. A custom
    /// `Binding`'s setter, in contrast, is invoked by `TabView` on every tap regardless of whether
    /// the value changed, so it's the only reliable place to detect "user tapped the active tab".
    /// `router.select(_:)` is the same reselect-or-switch logic `NavigationRailView`'s buttons call
    /// directly (not via a `Binding` -- a plain tap has no "value" to set).
    private var selectionBinding: Binding<Tab> {
        Binding(get: { router.selectedTab }, set: { router.select($0) })
    }

    private func pathBinding(for tab: Tab) -> Binding<[Route]> {
        Binding(get: { router.paths[tab] ?? [] }, set: { router.paths[tab] = $0 })
    }

    private var bannerBinding: Binding<BannerMessage?> {
        Binding(get: { router.pendingBanner }, set: { router.pendingBanner = $0 })
    }

    // task-13: `.settings`/`.about` replace their placeholders. Plan C Tasks 4/5: `.playlist` and
    // `.channel` too -- the last placeholder, so the `default:` arm is gone and this switch is
    // exhaustive again. Internal, not private: `MainShellRoutingTests` pins the Plan C arms.
    /// `injected` (tests only, round 5 N6): the container the `.player` arm routes against, so
    /// `MainShellRoutingTests` never writes into the shared fake's store.
    @ViewBuilder
    func destination(for route: Route, container injected: AppContainer? = nil) -> some View {
        switch route {
        case .channel(let id, let name, let avatarURL):
            ChannelDetailScreen(id: id, name: name, avatarURL: avatarURL)
        case .playlist(let id, let title, let category, let count, let thumbnailURL):
            PlaylistDetailScreen(id: id, title: title, category: category, count: count, thumbnailURL: thumbnailURL)
        case .player(let args):
            Self.playerScreen(for: args, container: injected ?? container)
        case .shorts(let args):
            // Owner 2026-12-13: a lone Short (opened from a list, `Router.openVideo`) is local-first like `.player`; a
            // Shorts tab's or Me's keeps streaming, for its swipe queue (the offline path has none).
            let source = injected ?? container
            ShortsScreen(args: args.queueChannelId != nil || args.queueItems != nil ? args
                         : args.preferringSavedCopy(store: source.offlineStore, base: source.offlineBase,
                                                    isOnline: source.network.isOnline))
        case .featured(let categoryId, let categoryName):
            FeaturedView(categoryId: categoryId, categoryName: categoryName)
        case .search:
            SearchView()
        case .categories:
            CategoriesView()
        case .subcategories(let parentId, let parentName):
            SubcategoriesView(parentId: parentId, parentName: parentName)
        case .favorites:
            FavoritesView()
        case .settings:
            SettingsView()
        case .about:
            AboutView()
        case .offline:
            SavedScreen()
        case .profile:
            ProfileScreen()
        case .mySubmissions:
            MySubmissionsScreen()
        case .suggestContent:
            SuggestContentScreen()
        case .importFromYouTube:
            ImportFromYouTubeScreen()
        }
    }

    /// 1.0.4 I10: local-first -- every entry point reaches the player through here (`PlayerLayer`).
    static func playerScreen(for args: PlayerArgs, container: AppContainer) -> PlayerScreen {
        PlayerScreen(args: args.preferringSavedCopy(store: container.offlineStore, base: container.offlineBase,
                                                    isOnline: container.network.isOnline))
    }

    // Tab roots. The shell mounts only with an account record (`RootView.outcome`, owner ruling
    // 2026-09-24), so the Me tab is always the signed-in screen.
    @ViewBuilder
    private func rootView(for tab: Tab) -> some View {
        switch tab {
        case .home: HomeView()
        case .channels: ContentListView(type: .channels)
        case .me: MeSignedInView()
        case .playlists: ContentListView(type: .playlists)
        case .videos: ContentListView(type: .videos)
        }
    }

}

/// The mini window floats over the stacks, so every screen on them, pushed ones included, ends above it (owner
/// 2026-12-15, "same as YouTube"): a list's last item scrolls clear of it (Android `padListEnds`). On each screen and
/// not on the stack, which does not pass a safe-area inset into its screens' scroll views; and not `.contentMargins`,
/// which is environment and so also reached every sheet's scroll view and every horizontal row outside a vertical one
/// (all measured 2026-12-15). Autofill's fit check (`onContentFits`) compares content with the scroll view's full
/// height, so it is unchanged.
private struct MiniRoom: ViewModifier {
    let room: CGFloat
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: room).allowsHitTesting(false) }
    }
}

extension EnvironmentValues {
    /// T0-1: whether the tab this subtree lives in is the SELECTED one. Written only by
    /// `railStacks`, which is the one layout that keeps unselected tabs mounted — the compact
    /// `TabView` never sets it, so its content keeps reading the default and behaves exactly as
    /// before. `true` is that default for the same reason `isVisible` is false until the first
    /// `.appear`: a screen with nobody publishing a signal is a screen presented normally
    /// (a sheet, a preview, a test), and the safe answer there is "you are on screen".
    @Entry var tabIsSelected: Bool = true
}

#if DEBUG
#Preview {
    MainShellView()
        .environment(\.container, .sharedFake)
}
#endif

/// The rail lies over the tab's navigation stack (`MainShellView.layoutBody`), so the stack's controller is inset by
/// it: its bar and every screen pushed on it, the way UIKit insets them for a notch. The offline banner lies over its
/// top the same way (`top`; SwiftUI's top inset did not move the bar either, measured 2026-12-13). SwiftUI's own safe-area modifiers
/// on the stack do not reach a UIKit-hosted navigation controller horizontally (measured 2026-11-15: content and the
/// back button lay under the rail with both `.safeAreaPadding` and `.safeAreaInset`).
private struct RailInset: UIViewControllerRepresentable {
    let leading: CGFloat
    let top: CGFloat

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.leading = leading
        controller.top = top
        controller.apply()
    }

    final class Controller: UIViewController {
        var leading: CGFloat = 0
        var top: CGFloat = 0

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        /// Leading is the right in Arabic, and `additionalSafeAreaInsets` is left/right.
        func apply() {
            guard let navigation = navigationController else { return }
            let rtl = navigation.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            navigation.additionalSafeAreaInsets.left = rtl ? 0 : leading
            navigation.additionalSafeAreaInsets.right = rtl ? leading : 0
            navigation.additionalSafeAreaInsets.top = top
        }
    }
}
