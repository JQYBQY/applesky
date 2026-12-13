import SwiftUI
import Testing
@testable import AppleSky

struct BrowserDockTests {
    @Test func pullsStepThroughPreviewAndComments() {
        func pull(_ y: CGFloat, minimized: Bool, post: Bool = true) -> BrowserDock.Pull {
            BrowserDock.pull(translation: CGSize(width: 0, height: y), minimized: minimized, hasPost: post)
        }
        #expect(pull(-10, minimized: true) == .none)
        #expect(pull(-50, minimized: true) == .preview)
        #expect(pull(-50, minimized: false) == .thread)
        #expect(pull(-110, minimized: true) == .thread)
        #expect(pull(-110, minimized: true, post: false) == .preview)
        #expect(pull(50, minimized: false) == .minimize)
        #expect(pull(50, minimized: true) == .close)
        #expect(BrowserDock.pull(translation: CGSize(width: 72, height: 42),
                                 minimized: false, hasPost: true) == .close)
    }

    @MainActor @Test func actionRowKeepsLargeCountsOnOneLine() {
        for width: CGFloat in [320, 390, 768] {
            let row = HStack(spacing: 0) {
                BrowserActionLabel(system: "bubble.left", count: "27")
                BrowserActionLabel(system: "arrow.2.squarepath", count: "128.5K")
                BrowserActionLabel(system: "heart", count: "999.9M")
                BrowserActionLabel(system: "bookmark", count: "")
                BrowserActionLabel(system: "square.and.arrow.up", count: "")
            }
            .padding(.horizontal, 8)
            .frame(width: width)
            .environment(\.dynamicTypeSize, .xxxLarge)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 1
            let image = renderer.cgImage
            #expect(image?.width == Int(width))
            #expect(image?.height == 48)
        }
    }

    @MainActor @Test func toolbarAndDockShareOneGapAtBothHeights() {
        for width: CGFloat in [320, 390, 768] {
            for height: CGFloat in [72, 156] {
                let bar = BrowserBottomBar {
                    Color.clear.frame(height: 38)
                } content: {
                    Color.clear.frame(height: height)
                }
                .frame(width: width)
                let renderer = ImageRenderer(content: bar)
                renderer.scale = 1
                let image = renderer.cgImage
                #expect(image?.width == Int(width))
                #expect(image?.height == Int(38 + 4 + height))
            }
        }
    }
}
