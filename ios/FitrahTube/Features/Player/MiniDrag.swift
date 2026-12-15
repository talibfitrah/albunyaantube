import SwiftUI
import UIKit

/// What a released drag does to the player (Android `MiniDrag`, the same thresholds).
enum MiniDrag {
    enum Outcome: Equatable { case minimize, expand, close, stay }

    /// pt/s: a release faster than this counts as a fling.
    static let fling: CGFloat = 1000

    /// Expanded: down past a third of the `travel` (layer height − mini height), or a downward fling, minimizes.
    static func expandedRelease(dy: CGFloat, travel: CGFloat, velocityY: CGFloat, fling: CGFloat) -> Outcome {
        dy > travel / 3 || velocityY > fling ? .minimize : .stay
    }

    /// Mini: a sideways move (past half the width, or flung) closes it; up past half the height, or flung up, expands it.
    static func miniRelease(dx: CGFloat, dy: CGFloat, width: CGFloat, height: CGFloat,
                            velocityX: CGFloat, velocityY: CGFloat, fling: CGFloat) -> Outcome {
        if abs(dx) > abs(dy) && (abs(dx) > width / 2 || abs(velocityX) > fling) { return .close }
        if -dy > height / 2 || velocityY < -fling { return .expand }
        return .stay
    }
}

/// The player's drag, a UIKit pan so it can run alongside AVKit's own gestures. Expanded it starts only on a downward,
/// mostly vertical move (sideways stays the scrubber's, upward the scroll's); minimized any move starts it.
struct MiniDragRecognizer: UIGestureRecognizerRepresentable {
    let minimized: Bool
    /// Expanded: how far the player moves to become the mini window (layer height − mini height).
    let travel: CGFloat
    let miniSize: CGSize
    let onChange: (CGSize) -> Void
    let onEnd: (MiniDrag.Outcome) -> Void

    /// For a player with no drag (fullscreen, or outside `PlayerLayer`): attached all the same, so the video box keeps
    /// one shape and the host under it is never rebuilt, but it moves nothing.
    static let off = MiniDragRecognizer(minimized: false, travel: 0, miniSize: .zero, onChange: { _ in }, onEnd: { _ in })

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.minimized = minimized
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let t = pan.translation(in: nil)
        switch pan.state {
        case .changed:
            onChange(CGSize(width: t.x, height: t.y))
        case .ended:
            let v = pan.velocity(in: nil)
            onEnd(minimized
                  ? MiniDrag.miniRelease(dx: t.x, dy: t.y, width: miniSize.width, height: miniSize.height,
                                         velocityX: v.x, velocityY: v.y, fling: MiniDrag.fling)
                  : MiniDrag.expandedRelease(dy: t.y, travel: travel, velocityY: v.y, fling: MiniDrag.fling))
        case .cancelled, .failed:
            onEnd(.stay)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var minimized = false

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard !minimized, let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: nil)
            return v.y > abs(v.x)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

extension EnvironmentValues {
    /// The player's drag, supplied by `PlayerLayer` and attached by `PlayerScreen` to its video box.
    @Entry var playerDrag: MiniDragRecognizer? = nil
}
