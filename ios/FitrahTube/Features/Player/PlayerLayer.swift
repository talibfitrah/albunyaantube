import SwiftUI

/// Draws the one `PlayerScreen` for `Router.nowPlaying` over the tabs (`MainShellView.body`), so opening other
/// screens, switching tabs or crossing 600 pt never tears the player down. Expanded it ends at the tab bar's top
/// (`tabBarInset`), leaving the bar usable; fullscreen covers everything. Minimized it is the mini window in its corner
/// (`Router.miniCorner`, bottom trailing at first), above the bar, beside the rail: the same view, only its frame and
/// modifiers change, so the `AVPlayer` lives on.
struct PlayerLayer: View {
    let nowPlaying: NowPlaying
    let tabBarInset: CGFloat
    /// The shell's size (`MainShellView.shellSize`), which the mini window's size comes from.
    let shell: CGSize

    @Environment(\.container) private var container
    @Environment(\.router) private var router
    @Environment(\.widthClass) private var widthClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// The layer's area above the tab bar, which the drag's travel comes from.
    @State private var area: CGSize = .zero
    /// Where the finger has taken the player while dragging. A box only `FollowsDrag` reads, so a drag's every frame
    /// moves the player without re-running this body (and the `PlayerScreen` under it).
    @State private var drag = DragOffset()

    /// The mini window: 45% of a phone's short edge, the same size turned (Android `miniWidth`); a fixed 320 pt on
    /// tablets; always 16:9.
    static func miniSize(shell: CGSize, widthClass: WidthClass) -> CGSize {
        let width = widthClass == .compact ? min(shell.width, shell.height) * 0.45 : 320
        return CGSize(width: width, height: width * 9 / 16)
    }

    /// The room every list under the tabs leaves at its end while the mini window shows: the window's reach above the
    /// tab bar (height and bottom gap) plus a gap, so the last item scrolls clear of it (Android `padListEnds`).
    static func miniRoom(_ nowPlaying: NowPlaying?, corner: MiniCorner, shell: CGSize, widthClass: WidthClass) -> CGFloat {
        guard nowPlaying?.minimized == true, !corner.top else { return 0 }
        return miniSize(shell: shell, widthClass: widthClass).height + 2 * Spacing.md(widthClass)
    }

    var body: some View {
        let fullscreen = router.isFullscreen
        let minimized = nowPlaying.minimized
        let mini = Self.miniSize(shell: shell, widthClass: widthClass)
        let gap = minimized ? Spacing.md(widthClass) : 0
        let corner = router.miniCorner
        MainShellView.playerScreen(for: nowPlaying.args, container: container)
            .id(router.playerOpens)   // a new player per open, even of equal args
        .background(Color.background)
        .frame(width: minimized ? mini.width : nil, height: minimized ? mini.height : nil)
        .clipShape(RoundedRectangle(cornerRadius: minimized ? 8 : 0))
        .shadow(color: .black.opacity(minimized ? 0.3 : 0), radius: 8)
        .modifier(FollowsDrag(drag: drag))
        .padding(corner.edges, gap)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
        .padding(.bottom, fullscreen ? 0 : tabBarInset)
        .ignoresSafeArea(edges: fullscreen ? .all : .bottom)
        .environment(\.playerMinimized, minimized)
        .environment(\.playerDrag, fullscreen ? nil : MiniDragRecognizer(
            minimized: minimized, onChange: { follow($0, minimized: minimized) },
            onEnd: { release($0, velocity: $1, minimized: minimized, mini: mini, gap: gap) }))
        .animation(reduceMotion ? nil : .snappy, value: minimized)
        // A drag whose end never comes (fullscreen turns the recognizer off mid-drag) must not leave the player offset.
        .onChange(of: fullscreen) { drag.value = .zero }
        .onChange(of: nowPlaying) { drag.value = .zero }
    }

    /// Expanded the player only follows the finger down; the mini window follows it anywhere. The finger's move is
    /// UIKit's (x grows rightwards); SwiftUI mirrors `.offset`'s x in Arabic, so it is mirrored back there.
    private func follow(_ translation: CGSize, minimized: Bool) {
        let x = layoutDirection == .rightToLeft ? -translation.width : translation.width
        drag.value = minimized ? CGSize(width: x, height: translation.height) : CGSize(width: 0, height: max(0, translation.height))
    }

    /// Expanded, a long or quick drag down minimizes. The mini window glides to the corner it was thrown to, or closes
    /// off a side edge (`MiniDrag.miniRelease`); a tap, not a drag, expands it.
    private func release(_ translation: CGSize, velocity: CGSize, minimized: Bool, mini: CGSize, gap: CGFloat) {
        let animation: Animation? = reduceMotion ? nil : .snappy
        guard minimized else {
            let outcome = MiniDrag.expandedRelease(dy: translation.height, travel: area.height - mini.height,
                                                   velocityY: velocity.height, fling: MiniDrag.fling)
            return withAnimation(animation) {
                drag.value = .zero
                if outcome == .minimize { router.minimizePlayer() }
            }
        }
        let mirror: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
        let from = router.miniCorner
        let center = CGPoint(
            x: (from.trailing ? area.width - gap - mini.width / 2 : gap + mini.width / 2) + mirror * translation.width,
            y: (from.top ? gap + mini.height / 2 : area.height - gap - mini.height / 2) + translation.height)
        let corner = MiniDrag.miniRelease(center: center, velocity: CGSize(width: mirror * velocity.width, height: velocity.height),
                                          area: area)
        withAnimation(animation) {
            drag.value = .zero
            if let corner { router.miniCorner = corner } else { router.closePlayer() }
        }
    }
}

@Observable final class DragOffset { var value: CGSize = .zero }

private struct FollowsDrag: ViewModifier {
    let drag: DragOffset
    func body(content: Content) -> some View { content.offset(drag.value) }
}

extension EnvironmentValues {
    /// Whether the player is the mini window (`NowPlaying.minimized`), set by `PlayerLayer` for the screen it draws.
    @Entry var playerMinimized: Bool = false
}
