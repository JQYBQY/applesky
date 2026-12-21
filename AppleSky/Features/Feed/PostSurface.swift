import SwiftUI

/// Home uses brighter gutters around dark cards. Other screens keep their theme canvas.
enum PostSurface: ShapeStyle {
    case backdrop, homeBackdrop, homePreview, readCard, card, preview

    func resolve(in environment: EnvironmentValues) -> Color {
        switch self {
        case .homeBackdrop: environment.colorScheme == .dark ? Color(white: 0.14) : Color(white: 0.93)
        case .homePreview: environment.colorScheme == .dark ? Color(white: 0.045) : .white
        case .backdrop: environment.colorScheme == .dark ? .canvas : Color(white: 0.93)
        case .preview: environment.colorScheme == .dark ? Color(white: 0.115) : .white
        case .readCard: environment.colorScheme == .dark ? Color(white: 0.012) : Color(white: 0.96)
        case .card: environment.colorScheme == .dark ? .black : .white
        }
    }
}

// Scope the palette to posts. Keep system list styling and unread tint in light mode.
private struct PostListRowFill: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let unread: Bool
    let isPost: Bool
    let endsGroup: Bool

    func body(content: Content) -> some View {
        if scheme == .dark && isPost {
            content.listRowBackground(
                Rectangle().fill(PostSurface.card)
                    .overlay(alignment: .bottom) {
                        if endsGroup { Rectangle().fill(PostSurface.backdrop).frame(height: 4) }
                    }
            )
        } else {
            content.listRowBackground(unread ? Color.accentColor.opacity(0.06) : nil)
        }
    }
}

private struct PostListCanvas: ViewModifier {
    func body(content: Content) -> some View {
        content.scrollContentBackground(.hidden).background(Color.canvas)
    }
}

private struct DarkPostFill: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let surface: PostSurface

    func body(content: Content) -> some View {
        content.background {
            if scheme == .dark { Rectangle().fill(surface) }
        }
    }
}

private struct ForumListSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if scheme == .dark {
            content.scrollContentBackground(.hidden).background(PostSurface.card)
        } else {
            content
        }
    }
}

extension View {
    func forumListSurface() -> some View { modifier(ForumListSurface()) }

    func postListRow(unread: Bool = false, isPost: Bool = true, endsGroup: Bool = true) -> some View {
        modifier(PostListRowFill(unread: unread, isPost: isPost, endsGroup: endsGroup))
    }

    func postListCanvas() -> some View { modifier(PostListCanvas()) }
    func threadPostSurface() -> some View { modifier(DarkPostFill(surface: .card)) }
    func threadBackdrop() -> some View { background(Color.canvas) }
}

extension EnvironmentValues {
    /// Shared by all columns so a reply in another column can identify the root.
    @Entry var loadedThreadRoots: Set<String> = []
    @Entry var hasReplyBelow = false
}

struct FeedThreadLabel: View {
    let context: FeedThreadContext
    var overMedia = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: context.kind == .reply ? "arrowshape.turn.up.left.fill" : "bubble.left.and.bubble.right.fill")
                .font(.caption2)
                .accessibilityHidden(true)
            Text(verbatim: context.title)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(overMedia ? Color.white : Color.accentColor)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("post-thread-context")
    }
}
