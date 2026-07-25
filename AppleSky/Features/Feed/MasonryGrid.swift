import SwiftUI

/// Column-balanced masonry: items are distributed into N columns by estimated height
/// (shortest column wins), each column is a LazyVStack so off-screen cells stay cheap.
/// Matches artsky's masonryLayout.ts approach.
struct MasonryGrid<Item: Identifiable & Hashable, Cell: View>: View {
    let items: [Item]
    let columns: Int
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: () -> Void
    var scrollToTopSignal: Int = 0
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    private let spacing: CGFloat = 8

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
        GeometryReader { geo in
            let colWidth = (geo.size.width - spacing * CGFloat(columns + 1)) / CGFloat(columns)
            let cols = distribute(colWidth: colWidth)
            ScrollViewReader { proxy in
                ScrollView {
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
