import CoreGraphics
import Testing
@testable import EvidenceVideo

struct AdaptiveLayoutTests {
    @Test func uprightPhoneKeepsControlsUnderFullWidthVideo() {
        let layout = LiveViewArrangement(size: CGSize(width: 390, height: 700))
        #expect(!layout.isSideBySide)
        #expect(layout.videoWidth == 350)
    }

    @Test func landscapePhonePutsControlsBesideVideo() {
        let layout = LiveViewArrangement(size: CGSize(width: 730, height: 320))
        #expect(layout.isSideBySide)
        #expect(layout.videoWidth * 9 / 16 <= 280)
        #expect(730 - 40 - 20 - layout.videoWidth >= 240)
    }

    @Test func unfoldedScreenKeepsControlsVisible() {
        let size = CGSize(width: 860, height: 560)
        let layout = LiveViewArrangement(size: size)
        let videoHeight = layout.videoWidth * 9 / 16
        #expect(layout.videoWidth <= size.width - 40)
        #expect(videoHeight + (layout.isSideBySide ? 0 : 130) <= size.height - 40)
    }

    @Test func partlyFoldedScreenKeepsVideoAndControlsOffTheCrease() {
        let layout = LiveViewArrangement(size: CGSize(width: 860, height: 560), creaseX: 440)
        #expect(layout.isSideBySide)
        #expect(20 + layout.videoWidth < 440)
        #expect(20 + layout.videoWidth + 20 > 440)
    }

    @Test func creaseIsIgnoredWhenOneSideIsTooNarrow() {
        let size = CGSize(width: 480, height: 400)
        #expect(LiveViewArrangement(size: size, creaseX: 240) == LiveViewArrangement(size: size))
    }

    @Test func tinyAreaStillShowsAPicture() {
        let layout = LiveViewArrangement(size: CGSize(width: 320, height: 120))
        #expect(layout.videoWidth >= 240 && layout.videoWidth <= 280)
    }
}
