import SwiftUI

/// The packed columns themselves, with no scroll container of their own, so they can sit
/// inside a page that already scrolls (a profile below its header, say). `containerWidth`
/// is the full width available — the horizontal gutters come out of it here.
struct MasonryColumns<Item: Identifiable & Hashable, Cell: View>: View {
    let items: [Item]
    let containerWidth: CGFloat
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: () -> Void
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    static var spacing: CGFloat { 8 }
    private var spacing: CGFloat { Self.spacing }
    private var columns: Int { AppSettings.columns(forWidth: containerWidth) }

    /// Column width for a masonry laid out in `containerWidth`, gutters removed.
    static func columnWidth(containerWidth: CGFloat, columns: Int) -> CGFloat {
        (containerWidth - spacing * CGFloat(columns + 1)) / CGFloat(columns)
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

    var body: some View {
        let colWidth = Self.columnWidth(containerWidth: containerWidth, columns: columns)
        let cols = distribute(colWidth: colWidth)
        HStack(alignment: .top, spacing: spacing) {
            ForEach(0..<cols.count, id: \.self) { c in
                LazyVStack(spacing: spacing) {
                    ForEach(cols[c]) { item in
                        cell(item, colWidth)
                    }
                    // Trigger pagination when a column's bottom nears the viewport.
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
                .onChange(of: scrollToTopSignal) {
                    withAnimation { proxy.scrollTo("masonry-top", anchor: .top) }
                }
            }
        }
    }
}
