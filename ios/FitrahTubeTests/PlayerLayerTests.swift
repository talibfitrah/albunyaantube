import CoreGraphics
import Testing
@testable import FitrahTube

struct PlayerLayerTests {
    @Test func miniIsAboutHalfThePhoneWidthAt16By9() {
        let s = PlayerLayer.miniSize(shellWidth: 400, widthClass: .compact)
        #expect(s.width == 180)
        #expect(s.height == 101.25)
    }

    @Test func miniIsFixedOnIPad() {
        #expect(PlayerLayer.miniSize(shellWidth: 1000, widthClass: .regular) == CGSize(width: 320, height: 180))
    }

    /// Review Focus 6: a list's end clears the mini window (its height and bottom gap) plus a gap; none without one.
    @Test func listEndRoomOnlyWhileMinimized() {
        let mini = NowPlaying(args: PlayerArgs(videoId: "a"), minimized: true)
        #expect(PlayerLayer.miniRoom(mini, shellWidth: 400, widthClass: .compact) == 133.25) // 101.25 + 2 × 16
        #expect(PlayerLayer.miniRoom(mini, shellWidth: 1000, widthClass: .regular) == 220) // 180 + 2 × 20
        var expanded = mini
        expanded.minimized = false
        #expect(PlayerLayer.miniRoom(expanded, shellWidth: 400, widthClass: .compact) == 0)
        #expect(PlayerLayer.miniRoom(nil, shellWidth: 400, widthClass: .compact) == 0)
    }

    /// Review Focus 4: the shell's cast strip would stack with the mini window, so it hides while the player exists.
    @Test func castStripHidesWhileThePlayerExists() {
        #expect(MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: false))
        #expect(!MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: true))
    }
}
