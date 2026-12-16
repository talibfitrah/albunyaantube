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

    @Test func miniRelease() {
        #expect(MiniDrag.miniRelease(dx: 0, dy: -113, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .expand)
        #expect(MiniDrag.miniRelease(dx: 0, dy: -50, width: 400, height: 225, velocityX: 0, velocityY: -1001, fling: 1000) == .expand)
        #expect(MiniDrag.miniRelease(dx: 201, dy: 10, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .close)
        #expect(MiniDrag.miniRelease(dx: -30, dy: 0, width: 400, height: 225, velocityX: -1001, velocityY: 0, fling: 1000) == .close)
        #expect(MiniDrag.miniRelease(dx: 40, dy: -40, width: 400, height: 225, velocityX: 0, velocityY: 0, fling: 1000) == .stay)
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
