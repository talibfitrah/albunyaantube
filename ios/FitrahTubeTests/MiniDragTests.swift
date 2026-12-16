import CoreGraphics
import Testing
@testable import FitrahTube

/// The same cases and values as Android's `MiniDragTest`, so both apps release a drag the same way.
struct MiniDragTests {
    @Test func expandedRelease() {
        #expect(MiniDrag.expandedRelease(dy: 301, travel: 900, velocityY: 0, fling: 1000) == .minimize)
        #expect(MiniDrag.expandedRelease(dy: 299, travel: 900, velocityY: 0, fling: 1000) == .stay)
        #expect(MiniDrag.expandedRelease(dy: 50, travel: 900, velocityY: 1001, fling: 1000) == .minimize)
        #expect(MiniDrag.expandedRelease(dy: 50, travel: 900, velocityY: -2000, fling: 1000) == .stay)
    }

    /// A 1000 x 2000 area; the release speed counts for 0.15 s (Android `MiniDragTest`).
    private func mini(_ x: CGFloat, _ y: CGFloat, vx: CGFloat = 0, vy: CGFloat = 0) -> MiniCorner? {
        MiniDrag.miniRelease(center: CGPoint(x: x, y: y), velocity: CGSize(width: vx, height: vy),
                             area: CGSize(width: 1000, height: 2000))
    }

    @Test func miniSettlesInTheNearestCorner() {
        #expect(mini(200, 300) == MiniCorner(top: true, trailing: false))
        #expect(mini(800, 300) == MiniCorner(top: true, trailing: true))
        #expect(mini(200, 1700) == MiniCorner(top: false, trailing: false))
        #expect(mini(800, 1700) == MiniCorner(top: false, trailing: true))
    }

    @Test func miniGoesWhereItIsThrown() {
        #expect(mini(800, 1700, vx: -4000, vy: -8000) == MiniCorner(top: true, trailing: false))
    }

    /// A hard throw across the screen from the other half crosses to that corner; only the near side's edge closes.
    @Test func miniThrownHardAcrossReachesTheFarCorner() {
        #expect(mini(800, 1700, vx: -8000) == MiniCorner(top: false, trailing: false))   // 800 - 1200, let go right
    }

    @Test func miniOffTheSideCloses() {
        #expect(mini(-1, 1700) == nil)
        #expect(mini(1001, 300) == nil)
        #expect(mini(800, 1700, vx: 1400) == nil)   // flung out: 800 + 210
    }

    /// Expanded the drag starts on a mostly downward move past the touch slop (Android: displacement, not speed), and
    /// only while the player's scroll is at its top -- elsewhere the move is the scroll's (fix round 1, item 4 + M1).
    @Test func expandedStart() {
        #expect(MiniDrag.expandedStart(dx: 2, dy: 12, scrollAtTop: true))
        #expect(!MiniDrag.expandedStart(dx: 12, dy: 10, scrollAtTop: true))   // sideways: the scrubber's
        #expect(!MiniDrag.expandedStart(dx: 0, dy: -12, scrollAtTop: true))   // up: the scroll's
        #expect(!MiniDrag.expandedStart(dx: 0, dy: 12, scrollAtTop: false))   // scrolled: the scroll's
    }
}
