import SwiftUI

/// Memo for column packing — comparing IDs is cheaper than re-balancing every body pass.
private final class MasonryDistributeCache<Item: Identifiable> {
    var ids: [Item.ID] = []
    var columns = 0
    var width: CGFloat = 0
    var cols: [[Item]] = []
}

/// The packed columns themselves, with no scroll container of their own, so they can sit
/// inside a page that already scrolls (a profile below its header, say). `containerWidth`
/// is the full width available — the horizontal gutters come out of it here.
struct MasonryColumns<Item: Identifiable & Hashable, Cell: View>: View where Item.ID: Equatable {
    let items: [Item]
    let containerWidth: CGFloat
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: () -> Void
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    @Environment(AppSettings.self) private var settings
    @State private var cache = MasonryDistributeCache<Item>()

    static var spacing: CGFloat { 4 }
    /// How many posts from the end of the list still count as "near the bottom" — page
    /// then, not when the sentinel finally appears, so the next screenful is already loaded.
    private var prefetchLead: Int { 16 }
    /// Gutters between masonry cards. One-column is a list, so posts sit flush and
    /// draw their own hairline instead of floating in a 4pt gap.
    private var spacing: CGFloat { columns <= 1 ? 0 : Self.spacing }
    /// One column when the view settings ask for it; otherwise as many as the width allows.
    private var columns: Int {
        settings.cardView.forcedColumns ?? AppSettings.columns(forWidth: containerWidth)
    }

    /// Column width for a masonry laid out in `containerWidth`, gutters removed.
    static func columnWidth(containerWidth: CGFloat, columns: Int) -> CGFloat {
        let gutter: CGFloat = columns <= 1 ? 0 : spacing
        return (containerWidth - gutter * CGFloat(columns + 1)) / CGFloat(columns)
    }

    private func distribute(colWidth: CGFloat) -> [[Item]] {
        guard columns > 1 else { return [items] }
        var cols: [[Item]] = Array(repeating: [], count: columns)
        var heights = Array(repeating: CGFloat(0), count: columns)
        for item in items {
            let target = heights.enumerated().min { $0.element < $1.element }!.offset
            cols[target].append(item)
            heights[target] += estimatedHeight(item, colWidth) + spacing
        }
        return cols
    }

    private func packedColumns(colWidth: CGFloat) -> [[Item]] {
        let ids = items.map(\.id)
        if cache.ids == ids, cache.columns == columns, cache.width == colWidth {
            return cache.cols
        }
        let cols = distribute(colWidth: colWidth)
        cache.ids = ids
        cache.columns = columns
        cache.width = colWidth
        cache.cols = cols
        return cols
    }

    var body: some View {
        let colWidth = Self.columnWidth(containerWidth: containerWidth, columns: columns)
        let cols = packedColumns(colWidth: colWidth)
        HStack(alignment: .top, spacing: spacing) {
            ForEach(0..<cols.count, id: \.self) { c in
                LazyVStack(spacing: spacing) {
                    ForEach(cols[c]) { item in
                        cell(item, colWidth)
                            .onAppear {
                                // Page well before the last card — waiting for the sentinel
                                // used to flash empty cells as you hit the end of what loaded.
                                if let idx = items.firstIndex(where: { $0.id == item.id }),
                                   idx >= max(0, items.count - prefetchLead) {
                                    onReachEnd()
                                }
                            }
                    }
                    // Backup trigger when a column's bottom nears the viewport.
                    Color.clear
                        .frame(height: 1)
                        .onAppear { onReachEnd() }
                }
            }
        }
        .padding(.horizontal, spacing)
    }
}

/// Column-balanced masonry: items are distributed into N columns by estimated height
/// (shortest column wins), each column is a LazyVStack so off-screen cells stay cheap.
/// Matches artsky's masonryLayout.ts approach.
struct MasonryGrid<Item: Identifiable & Hashable, Cell: View>: View {
    let items: [Item]
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: () -> Void
    var scrollToTopSignal: Int = 0
    /// Home's tab re-tap glides back up. Hiding read posts jumps instead: anything that scrolled
    /// past on the way would be marked read without ever being seen.
    var scrollToTopAnimated: Bool = true
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    MasonryColumns(items: items,
                                   containerWidth: geo.size.width,
                                   estimatedHeight: estimatedHeight,
                                   onReachEnd: onReachEnd,
                                   cell: cell)
                        .padding(.bottom, 24)
                        .id("masonry-top")
                }
                .scrollDismissesKeyboard(.interactively)
                .background(Color.canvas)
                .onChange(of: scrollToTopSignal) {
                    if scrollToTopAnimated {
                        withAnimation { proxy.scrollTo("masonry-top", anchor: .top) }
                    } else {
                        var jump = Transaction()
                        jump.disablesAnimations = true
                        withTransaction(jump) { proxy.scrollTo("masonry-top", anchor: .top) }
                    }
                }
            }
        }
    }
}
