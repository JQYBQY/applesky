import SwiftUI

/// Browser controls and the dock share one layout, including on phones with a home indicator.
enum BrowserDock {
    static let gap: CGFloat = 4
    static let minimumActionHeight: CGFloat = 48

    /// Reply links start on the action row. The author and text can still be
    /// revealed by pulling up without opening the entire conversation.
    static func startsMinimized(_ post: PostView?) -> Bool {
        post?.record?.reply != nil
    }

    enum Pull: Equatable {
        case none, preview, thread, minimize, close
    }

    static func pull(translation: CGSize, minimized: Bool, hasPost: Bool) -> Pull {
        let x = translation.width, y = translation.height
        if abs(x) > abs(y) { return x > 60 ? .close : .none }
        if y > 36 { return minimized ? .close : .minimize }
        if y < -28 {
            if hasPost && (!minimized || y < -90) { return .thread }
            return .preview
        }
        return .none
    }
}

/// Only the background extends beneath the home indicator. The grabber and buttons
/// remain in the safe area, leaving the same small gap above the dock at either height.
struct BrowserBottomBar<Controls: View, Content: View>: View {
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: BrowserDock.gap) {
            controls()
            content()
                .frame(maxWidth: .infinity)
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                        .fill(.background)
                        .ignoresSafeArea(edges: [.horizontal, .bottom])
                        .shadow(color: .black.opacity(0.12), radius: 8, y: -2)
                }
        }
    }
}

/// Drop only the visual count if the button gets too narrow. The button still
/// exposes the full count to VoiceOver.
struct BrowserActionLabel: View {
    let system: String
    let count: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !count.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: system)
                    Text(count).font(.subheadline.weight(.medium).monospacedDigit())
                }
                .fixedSize()
            }
            Image(systemName: system)
        }
        .font(.system(size: 21, weight: .medium))
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: BrowserDock.minimumActionHeight)
        .contentShape(Rectangle())
    }
}
