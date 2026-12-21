import SwiftUI

/// Memo for column packing — comparing IDs is cheaper than re-balancing every body pass.
@MainActor
final class MasonryDistributeCache<Item: Identifiable> {
    nonisolated init() {}
    var ids: [Item.ID] = []
    var columns = 0
    var width: CGFloat = 0
    var indices: [[Int]] = []
    var textOnly = false
    var mode: CardViewMode?
    var appendScope: UUID?
    private var rowCount = 0
    private var trustedPrefix = false
    private var rowSpacing: CGFloat = 0
    var heights: [CGFloat] = []
    var typeSize: DynamicTypeSize?

    func pack(_ items: [Item], columns count: Int, width colWidth: CGFloat,
              mode: CardViewMode, textOnly: Bool, typeSize: DynamicTypeSize,
              appendScope: UUID?, trustedPrefix: Bool = false, spacing: CGFloat, estimatedHeight: (Item, CGFloat) -> CGFloat) -> [MasonryColumn<Item>] {
        guard count > 1 else { return [MasonryColumn(rows: items, offsets: nil)] }
        let sameLayout = self.columns == count && self.width == colWidth &&
            self.mode == mode && self.textOnly == textOnly && self.appendScope == appendScope && self.typeSize == typeSize
        // Home and filtered profile sections invalidate their scope on *any*
        // change to an existing row. Other callers still need ID validation.
        let trusted = trustedPrefix && appendScope != nil
        let matches = sameLayout && self.trustedPrefix == trusted && rowSpacing == spacing &&
            items.count >= rowCount && (items.count == rowCount || appendScope != nil) &&
            (trusted || ids.indices.allSatisfy { ids[$0] == items[$0].id })
        if !matches || rowCount != items.count {
            let start = matches ? rowCount : 0
            if !matches {
                ids.removeAll(keepingCapacity: !trusted)
                indices = Array(repeating: [], count: count)
                heights = Array(repeating: 0, count: count)
            }
            self.trustedPrefix = trusted
            rowCount = items.count
            rowSpacing = spacing
            if !trusted { ids.reserveCapacity(items.count) }
            for i in start..<items.count {
                if !trusted { ids.append(items[i].id) }
                // Give each column a real cell before balancing later rows.
                var target = i < count ? i : 0
                if i >= count {
                    for c in 1..<count where heights[c] < heights[target] { target = c }
                }
                indices[target].append(i)
                let estimate = estimatedHeight(items[i], colWidth)
                heights[target] += (estimate.isFinite ? max(1, estimate) : 1) + spacing
            }
            self.columns = count
            self.width = colWidth
            self.mode = mode
            self.textOnly = textOnly
            self.typeSize = typeSize
            self.appendScope = appendScope
        }
        // Keep placement stable across refreshes, but render the latest version and counts.
        return self.indices.map { MasonryColumn(rows: items, offsets: $0) }
    }
}

protocol TimelineEntry: Identifiable, Hashable {
    var feedEntry: FeedViewPost { get }
}

extension FeedViewPost: TimelineEntry { var feedEntry: FeedViewPost { self } }
extension ProfileRowData: TimelineEntry { var feedEntry: FeedViewPost { item } }

/// Keep the original rows and read through the packing offsets. Building
/// another copy of every post per layout pass defeats the lazy stacks.
struct MasonryColumn<Row>: RandomAccessCollection {
    let rows: [Row]
    let offsets: [Int]?
    var startIndex: Int { 0 }
    var endIndex: Int { offsets?.count ?? rows.count }
    func sourceIndex(_ index: Int) -> Int { offsets?[index] ?? index }
    subscript(index: Int) -> Row { rows[sourceIndex(index)] }
}

/// The packed columns themselves, with no scroll container of their own, so they can sit
/// inside a page that already scrolls (a profile below its header, say). `containerWidth`
/// is the full width available — the horizontal gutters come out of it here.
struct MasonryColumns<Item: TimelineEntry, Cell: View>: View where Item.ID: Equatable {
    let items: [Item]
    let containerWidth: CGFloat
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: (() -> Void)?
    var threadRoots: Set<String>? = nil
    /// Only callers with immutable rows and a fresh ID on reset can reuse a prefix.
    var appendScope: UUID? = nil
    var trustedPrefix = false
    // A profile owns the placement across section switches, never the card views.
    var packing: MasonryDistributeCache<Item>? = nil
    var preloadEnabled = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    @Environment(AppSettings.self) private var settings
    @State private var localPacking = MasonryDistributeCache<Item>()
    var preload = MediaPreloader()

    static var spacing: CGFloat { 4 }
    /// How many posts from the end of the list still count as "near the bottom" — page
    /// then, not when the sentinel finally appears, so the next screenful is already loaded.
    private var prefetchLead: Int { 16 }
    /// Full-width rows keep the vertical gap but have no side margins.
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

    var body: some View {
        let count = columns
        let mode = settings.cardView
        let colWidth = max(0, Self.columnWidth(containerWidth: containerWidth, columns: count))
        let width = PostCardView.mediaWidth(column: colWidth, mode: mode)
        let cols = (packing ?? localPacking).pack(items, columns: count, width: colWidth,
            mode: mode, textOnly: settings.textOnly, typeSize: typeSize, appendScope: appendScope, trustedPrefix: trustedPrefix,
            spacing: Self.spacing, estimatedHeight: estimatedHeight)
        HStack(alignment: .top, spacing: spacing) {
            ForEach(0..<cols.count, id: \.self) { c in
                let column = cols[c]
                let timeline = mode == .oneColumn
                LazyVStack(spacing: count == 1 ? 0 : Self.spacing) {
                    ForEach(column.enumerated(), id: \.element.id) { index, item in
                        let separate = timeline && index > 0 && !item.feedEntry.isConnected(to: column[index - 1].feedEntry)
                        cell(item, colWidth)
                            .environment(\.hasReplyBelow, timeline && index + 1 < column.count &&
                                item.feedEntry.hasDirectReply(column[index + 1].feedEntry))
                            .padding(.top, separate ? Self.spacing : 0)
                            .onChange(of: preload.trigger(index: index, count: column.count, width: width,
                                                         layout: mode == .artOnly ? .photos : .cards,
                                                         enabled: preloadEnabled), initial: true) { _, trigger in
                                preload.update(trigger, lane: c) { column[$0].feedEntry.post }
                            }
                            .onAppear {
                                // Page well before the last card — waiting for the sentinel
                                // used to flash empty cells as you hit the end of what loaded.
                                if let onReachEnd, column.sourceIndex(index) >= items.count - prefetchLead {
                                    onReachEnd()
                                }
                            }
                    }
                    // Backup trigger when a column's bottom nears the viewport.
                    if let onReachEnd {
                        Color.clear
                            .frame(height: 1)
                            .onAppear { onReachEnd() }
                    }
                }
                // Lazy stacks can have no mounted rows during a mode switch.
                // Never let one stack take the other column's width.
                .frame(width: colWidth, alignment: .top)
            }
        }
        // A single full-width stack and a grid have different row identities
        // and height estimates. Discard SwiftUI's old lazy layout on transitions.
        .onDisappear { preload.stop() }
        .id(count)
        .id(mode)
        .padding(.horizontal, spacing)
        .environment(\.loadedThreadRoots, threadRoots ?? Set(items.lazy.compactMap { $0.feedEntry.threadRootURI }))
    }
}

/// Column-balanced masonry: items are distributed into N columns by estimated height
/// (shortest column wins), each column is a LazyVStack so off-screen cells stay cheap.
/// Matches artsky's masonryLayout.ts approach.
struct MasonryGrid<Item: TimelineEntry, Cell: View>: View {
    let items: [Item]
    /// Estimated cell height at the given column width — used only for column balancing.
    let estimatedHeight: (Item, CGFloat) -> CGFloat
    let onReachEnd: () -> Void
    var threadRoots: Set<String>? = nil
    var appendScope: UUID? = nil
    var trustedPrefix = false
    var backdrop: PostSurface = .backdrop
    var viewSettings: Binding<Bool> = .constant(false)
    /// Inset both the first row and native refresh control beneath floating controls.
    var topSpacing: CGFloat = 0
    var scrollToTopSignal: Int = 0
    /// Home's tab re-tap glides back up. Hiding read posts jumps instead: anything that scrolled
    /// past on the way would be marked read without ever being seen.
    var scrollToTopAnimated: Bool = true
    var initialItem: (() -> Item.ID?)? = nil
    var layoutAnchor: (() -> Item.ID?)? = nil
    @Environment(AppSettings.self) private var settings
    @ViewBuilder let cell: (Item, CGFloat) -> Cell

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    MasonryColumns(items: items,
                                   containerWidth: geo.size.width,
                                   estimatedHeight: estimatedHeight,
                                   onReachEnd: onReachEnd,
                                   threadRoots: threadRoots,
                                   appendScope: appendScope, trustedPrefix: trustedPrefix,
                                   cell: cell)
                        .padding(.bottom, 24)
                        .id("masonry-top")
                        .dismissViewSettingsOnTap(viewSettings)
                }
                .safeAreaPadding(.top, topSpacing)
                .scrollDismissesKeyboard(.interactively)
                .background(backdrop)
                .task {
                    // Restore only a post still in the current feed. Never crawl pages for it.
                    // Restoring the first card directly would skip the space above it.
                    guard let id = initialItem?(), id != items.first?.id,
                          items.contains(where: { $0.id == id }) else { return }
                    await Task.yield()
                    if !Task.isCancelled { proxy.scrollTo(id, anchor: .top) }
                }
                .onChange(of: settings.cardView) {
                    // A raw scroll offset from the taller timeline can land past
                    // one column's end. Restore a post in the newly packed grid.
                    guard let layoutAnchor else { return }
                    let anchor = layoutAnchor()
                    var jump = Transaction()
                    jump.disablesAnimations = true
                    withTransaction(jump) {
                        if let anchor, anchor != items.first?.id, items.contains(where: { $0.id == anchor }) {
                            proxy.scrollTo(anchor, anchor: .top)
                        } else {
                            proxy.scrollTo("masonry-top", anchor: .top)
                        }
                    }
                }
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
