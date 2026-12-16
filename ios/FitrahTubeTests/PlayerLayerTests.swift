import CoreGraphics
import Testing
@testable import FitrahTube

struct PlayerLayerTests {
    @Test func miniIsAboutHalfThePhoneWidthAt16By9() {
        let s = PlayerLayer.miniSize(shell: CGSize(width: 400, height: 800), widthClass: .compact)
        #expect(s.width == 180)
        #expect(s.height == 101.25)
    }

    /// F3: from the short edge, so a phone turned keeps the same mini window (Android `miniWidth`).
    @Test func aTurnedPhoneKeepsTheMiniSize() {
        #expect(PlayerLayer.miniSize(shell: CGSize(width: 800, height: 400), widthClass: .compact).width == 180)
    }

    @Test func miniIsFixedOnIPad() {
        #expect(PlayerLayer.miniSize(shell: CGSize(width: 1000, height: 800), widthClass: .regular) == CGSize(width: 320, height: 180))
    }

    /// Review Focus 6: a list's end clears the mini window (its height and bottom gap) plus a gap; none without one, nor
    /// for one dragged to a top corner (owner 2026-12-16).
    @Test func listEndRoomOnlyWhileMinimizedAtTheBottom() {
        let mini = NowPlaying(args: PlayerArgs(videoId: "a"), minimized: true)
        let bottom = MiniCorner()
        #expect(PlayerLayer.miniRoom(mini, corner: bottom, shell: CGSize(width: 400, height: 800), widthClass: .compact) == 133.25) // 101.25 + 2 × 16
        #expect(PlayerLayer.miniRoom(mini, corner: bottom, shell: CGSize(width: 1000, height: 800), widthClass: .regular) == 220) // 180 + 2 × 20
        #expect(PlayerLayer.miniRoom(mini, corner: MiniCorner(top: true, trailing: false), shell: CGSize(width: 400, height: 800),
                                     widthClass: .compact) == 0)
        var expanded = mini
        expanded.minimized = false
        #expect(PlayerLayer.miniRoom(expanded, corner: bottom, shell: CGSize(width: 400, height: 800), widthClass: .compact) == 0)
        #expect(PlayerLayer.miniRoom(nil, corner: bottom, shell: CGSize(width: 400, height: 800), widthClass: .compact) == 0)
    }

    /// Review Focus 4: the shell's cast strip would stack with the mini window, so it hides while the player exists.
    @Test func castStripHidesWhileThePlayerExists() {
        #expect(MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: false))
        #expect(!MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: true))
    }
}
