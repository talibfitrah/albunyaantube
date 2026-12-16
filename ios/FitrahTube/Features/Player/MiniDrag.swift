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

    /// Expanded: the drag starts on a mostly downward move past the touch slop (Android decides by displacement, not
    /// speed), and only while the player's own scroll is at its top; any other move stays the scrubber's or the scroll's.
    static func expandedStart(dx: CGFloat, dy: CGFloat, scrollAtTop: Bool) -> Bool {
        scrollAtTop && dy > abs(dx)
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
/// mostly vertical move with the player scrolled to its top (`MiniDrag.expandedStart`); minimized any move starts it.
/// The player's scroll waits for it, so a drag down at the top moves the player instead of rubber-banding the scroll
/// (Android intercepts the same way).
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

        /// The player's own scroll view: the one whose pan UIKit offers alongside this drag (only scroll views under the
        /// finger take part in a touch), so it is the expanded player's, never a list behind it.
        weak var scroll: UIScrollView?

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard !minimized, let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let t = pan.translation(in: nil)
            let atTop = scroll.map { $0.contentOffset.y <= -$0.adjustedContentInset.top + 0.5 } ?? true
            return MiniDrag.expandedStart(dx: t.x, dy: t.y, scrollAtTop: atTop)
        }

        /// The scroll starts only once this drag has declined the move.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let view = other.view as? UIScrollView, other === view.panGestureRecognizer else { return false }
            scroll = view
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

extension EnvironmentValues {
    /// The player's drag, supplied by `PlayerLayer` and attached by `PlayerScreen` to its video box.
    @Entry var playerDrag: MiniDragRecognizer? = nil
}
