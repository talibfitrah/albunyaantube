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

    /// Review Focus 4: the shell's cast strip would stack with the mini window, so it hides while the player exists.
    @Test func castStripHidesWhileThePlayerExists() {
        #expect(MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: false))
        #expect(!MainShellView.showsCastStrip(sessionActive: true, isSelected: true, fullscreen: false, playerOpen: true))
    }
}
