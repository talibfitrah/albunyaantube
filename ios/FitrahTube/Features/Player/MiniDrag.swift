import SwiftUI
import UIKit

/// A corner of the player layer, leading and trailing as the language reads (Android `NowPlaying.MiniCorner`).
nonisolated struct MiniCorner: Equatable {
    var top = false
    var trailing = true

    var alignment: Alignment { Alignment(horizontal: trailing ? .trailing : .leading, vertical: top ? .top : .bottom) }

    /// The edges the mini window keeps its gap from.
    var edges: Edge.Set { [top ? .top : .bottom, trailing ? .trailing : .leading] }
}

/// What a released drag does to the player (Android `MiniDrag`, the same thresholds).
enum MiniDrag {
    enum Outcome: Equatable { case minimize, stay }

    /// pt/s: a release faster than this counts as a fling.
    static let fling: CGFloat = 1000

    /// How far ahead a release throws the mini window: its speed for this long.
    static let throwSeconds: CGFloat = 0.15

    /// Expanded: down past a third of the `travel` (layer height − mini height), or a downward fling, minimizes.
    static func expandedRelease(dy: CGFloat, travel: CGFloat, velocityY: CGFloat, fling: CGFloat) -> Outcome {
        dy > travel / 3 || velocityY > fling ? .minimize : .stay
    }

    /// Expanded: the drag starts on a mostly downward move past the touch slop (Android decides by displacement, not
    /// speed), and only while the player's own scroll is at its top; any other move stays the scrubber's or the scroll's.
    static func expandedStart(dx: CGFloat, dy: CGFloat, scrollAtTop: Bool) -> Bool {
        scrollAtTop && dy > abs(dx)
    }

    /// Owner 2026-12-16 (as YouTube's floating player): the mini window goes where it is thrown, to the nearest corner
    /// of `area`; thrown past the side edge it is let go beside, it closes (nil). Centre and speed from the leading edge, as the language reads.
    static func miniRelease(center: CGPoint, velocity: CGSize, area: CGSize) -> MiniCorner? {
        let x = center.x + velocity.width * throwSeconds
        let y = center.y + velocity.height * throwSeconds
        // Off the side it was let go on: thrown across from the other half, it only crosses to that side's corner.
        if x < 0 && center.x < area.width / 2 || x > area.width && center.x > area.width / 2 { return nil }
        return MiniCorner(top: y < area.height / 2, trailing: x > area.width / 2)
    }
}

/// The player's drag, a UIKit pan so it can run alongside AVKit's own gestures. Expanded it starts only on a downward,
/// mostly vertical move with the player scrolled to its top (`MiniDrag.expandedStart`); minimized any move starts it.
/// The player's scroll waits for it, so a drag down at the top moves the player instead of rubber-banding the scroll
/// (Android intercepts the same way).
struct MiniDragRecognizer: UIGestureRecognizerRepresentable {
    let minimized: Bool
    /// The finger's move so far, UIKit's way (x grows rightwards).
    let onChange: (CGSize) -> Void
    /// The finger's whole move and its speed when lifted; a cancelled drag ends unmoved.
    let onEnd: (_ translation: CGSize, _ velocity: CGSize) -> Void

    /// For a player with no drag (fullscreen, or outside `PlayerLayer`): attached all the same, so the video box keeps
    /// one shape and the host under it is never rebuilt, but it moves nothing.
    static let off = MiniDragRecognizer(minimized: false, onChange: { _ in }, onEnd: { _, _ in })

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
            onEnd(CGSize(width: t.x, height: t.y), CGSize(width: v.x, height: v.y))
        case .cancelled, .failed:
            onEnd(.zero, .zero)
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
