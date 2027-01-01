import SwiftUI

extension View {
    /// Keeps forms and buttons at a comfortable width on an unfolded iPhone
    /// Duo, iPad or landscape window. Narrow screens are unchanged.
    func readableWidth(_ maximum: CGFloat = 560) -> some View {
        frame(maxWidth: maximum).frame(maxWidth: .infinity)
    }

    /// Reports whether a foldable iPhone is held partly open.
    @ViewBuilder
    func onPartlyFoldedChange(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            onHingeChange { _, context in
                action(context.hinge?.status == .partiallyOpen)
            }
        } else {
            self
        }
    }
}

/// Places the live video and its controls. Whichever arrangement shows the
/// larger picture without pushing the controls off screen is used.
nonisolated struct LiveViewArrangement: Equatable {
    let isSideBySide: Bool
    let videoWidth: CGFloat

    static let padding: CGFloat = 20
    static let spacing: CGFloat = 20
    private static let minimumControlsWidth: CGFloat = 240
    private static let stackedControlsHeight: CGFloat = 130

    /// - Parameter creaseX: horizontal position of a vertical crease in this
    ///   area while a foldable iPhone is partly open.
    init(size: CGSize, creaseX: CGFloat? = nil) {
        let width = max(0, size.width - Self.padding * 2)
        let height = max(0, size.height - Self.padding * 2)
        if let creaseX, size.width > size.height,
           creaseX >= Self.minimumControlsWidth + Self.padding,
           size.width - creaseX >= Self.minimumControlsWidth + Self.padding {
            isSideBySide = true
            videoWidth = creaseX - Self.padding - Self.spacing / 2
            return
        }
        let stacked = min(width, (height - Self.stackedControlsHeight) * 16 / 9)
        let side = min(width - Self.spacing - Self.minimumControlsWidth, height * 16 / 9)
        isSideBySide = side > stacked
        // Very small areas scroll instead of shrinking the picture away.
        videoWidth = max(isSideBySide ? side : stacked, min(width, 240))
    }
}
