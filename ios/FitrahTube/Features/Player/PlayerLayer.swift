import SwiftUI

/// Draws the one `PlayerScreen` for `Router.nowPlaying` over the tabs (`MainShellView.body`), so opening other
/// screens, switching tabs or crossing 600 pt never tears the player down. Expanded it ends at the tab bar's top
/// (`tabBarInset`), leaving the bar usable; fullscreen covers everything.
struct PlayerLayer: View {
    let nowPlaying: NowPlaying
    let tabBarInset: CGFloat

    @Environment(\.container) private var container
    @Environment(\.router) private var router

    /// The mini window: about 45% of a phone's width, a fixed 320 pt on tablets; always 16:9.
    static func miniSize(shellWidth: CGFloat, widthClass: WidthClass) -> CGSize {
        let width = widthClass == .compact ? shellWidth * 0.45 : 320
        return CGSize(width: width, height: width * 9 / 16)
    }

    var body: some View {
        let fullscreen = router.isFullscreen
        VStack(spacing: 0) {
            if !fullscreen { minimizeBar }
            MainShellView.playerScreen(for: nowPlaying.args, container: container)
                .id(nowPlaying.args)
        }
        .background(Color.background)
        .padding(.bottom, fullscreen ? 0 : tabBarInset)
        .ignoresSafeArea(edges: fullscreen ? .all : .bottom)
        .environment(\.playerMinimized, nowPlaying.minimized)
    }

    private var minimizeBar: some View {
        HStack {
            Button { router.minimizePlayer() } label: {
                Image(systemName: "chevron.down")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "player_action_minimize"))
            .accessibilityIdentifier("player.minimize")
            Spacer()
        }
        .frame(height: 44)
    }
}

extension EnvironmentValues {
    /// Whether the player is the mini window (`NowPlaying.minimized`), set by `PlayerLayer` for the screen it draws.
    @Entry var playerMinimized: Bool = false
}
