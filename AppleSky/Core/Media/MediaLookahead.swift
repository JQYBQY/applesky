import SwiftUI

/// Leave a strip of the neighboring photo visible. Use the same width
/// for the list's lookahead decode and the displayed slide.
enum ForumAlbumLayout {
    private static let fraction: CGFloat = 0.88

    static func slideWidth(_ width: CGFloat) -> CGFloat { width * fraction }

    static func aspect(first: Double) -> CGFloat {
        let ratio = first.isFinite && first > 0 ? first : 1
        return CGFloat(min(max(ratio, 0.8), 2)) / fraction
    }
}

/// Successive six-row windows usually share five rows. Reuse their URLs
/// without caching moderation decisions, post models, or array positions.
final class PreviewURLs {
    private var entries: [String: URL] = [:]
    private(set) var misses = 0

    func resolve(_ raw: String) -> URL? {
        if let cached = entries[raw] { return cached }
        guard let url = URL(string: raw) else { return nil }
        misses &+= 1
        if entries.count >= 64 { entries.removeAll(keepingCapacity: true) }
        entries[raw] = url
        return url
    }
}

/// Plan only the next few rows in the actual display order. No player or
/// image view is mounted offscreen, and every request uses the view's width.
struct MediaWindow {
    enum Layout: Equatable {
        case cards, photos, profile, forum, reels

        func lead(wifi: Bool) -> Int {
            switch self {
            case .reels: wifi ? 2 : 3
            case .forum: wifi ? 8 : 4
            case .cards, .photos, .profile: wifi ? 18 : 10
            }
        }
    }

    struct Picture: Hashable {
        let url: URL
        let width: CGFloat
    }

    struct Clip: Equatable {
        let url: URL
        let width: CGFloat
        let aspect: Double
    }

    var pictures: [Picture] = []
    var clip: Clip?

    static func eligible(_ post: PostView, allowSensitive: Bool) -> Bool {
        let viewer = post.author.viewer
        return viewer?.muted != true && viewer?.blockedBy != true && viewer?.blocking == nil
            && (allowSensitive || !ContentLabels.isNsfw(post))
    }

    static func plan(after index: Int, count: Int, backward: Bool, width: CGFloat,
                     layout: Layout, wifi: Bool, allowSensitive: Bool,
                     fast: Bool = false, parse: (String) -> URL? = { URL(string: $0) },
                     post: (Int) -> PostView) -> Self {
        var result = Self()
        guard width > 0, (0..<count).contains(index) else { return result }
        let limit = layout.lead(wifi: wifi)
        // Scan past text-only stretches without increasing the bitmap budget.
        let budget = wifi ? 10 : 5
        var avatars: [Picture] = []
        for step in 1...limit {
            let i = backward ? index - step : index + step
            guard i >= 0, i < count, result.pictures.count < budget else { break }
            let row = post(i)
            guard eligible(row, allowSensitive: allowSensitive) else { continue }
            if !fast, layout == .cards || layout == .photos, step <= (wifi ? 5 : 2),
               let raw = row.author.avatar, let url = parse(raw), url.scheme == "https" {
                // Card avatars share the smallest decode bucket (under 64 points).
                avatars.append(Picture(url: url, width: 44))
            }
            guard let source = PostMedia.source(row.embed) else {
                if let quote = row.embed?.quotedRecord, !quote.isDetached, !quote.isBlocked, !quote.isNotFound,
                   allowSensitive || !ContentLabels.isNsfw(quote),
                   let preview = quote.previewMedia?.preview(at: 0, parse: parse) {
                    // Quoted cards use their own decode width independent of the feed column.
                    result.pictures.append(Picture(url: preview, width: layout == .cards ? 240 : 420))
                }
                continue
            }
            if case let .video(playlist, _, _, aspect) = source {
                if let poster = source.preview(at: 0, parse: parse) {
                    result.pictures.append(Picture(url: poster, width: layout == .reels ? 600 : width))
                }
                if !fast, wifi, layout != .profile, layout != .reels, step <= 4, result.clip == nil,
                   let url = parse(playlist), url.scheme?.lowercased() == "https", url.host != nil {
                    result.clip = Clip(url: url, width: width, aspect: aspect)
                }
                continue
            }

            let carousel = layout == .photos || layout == .reels
            let forumAlbum = layout == .forum && source.count > 1
            let previewWidth = forumAlbum ? ForumAlbumLayout.slideWidth(width) : width
            let shown = min(source.count, fast ? 1 : (carousel || forumAlbum ? 2 : 4), budget - result.pictures.count)
            for slide in 0..<shown {
                guard let url = source.preview(at: slide, parse: parse) else { continue }
                result.pictures.append(Picture(url: url, width: previewWidth))
            }
            // Only the nearest carousel's first slide gets a full decode.
            if !fast, carousel, wifi, step == 1, result.pictures.count < budget, width <= 500, let first = source.first, !first.isGIF,
               let full = first.fullURL, full != first.thumbURL || layout == .reels {
                result.pictures.append(Picture(url: full, width: width * 2))
            }
        }
        result.pictures.insert(contentsOf: avatars, at: min(3, result.pictures.count))
        return result
    }
}

/// SwiftUI can mount a screenful of cells in one update. Plan once per
/// column after that update, using the last request in each column.
@MainActor
final class LookaheadBatch {
    private var latest: [Int: (Bool) -> Void] = [:]
    private var scheduled: Task<Void, Never>?

    func submit(lane: Int, _ update: @escaping (_ isLast: Bool) -> Void) {
        latest[lane] = update
        guard scheduled == nil else { return }
        scheduled = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            scheduled = nil
            flush()
        }
    }

    func flush() {
        let updates = latest
        cancel()
        for (index, update) in updates.values.enumerated() {
            update(index == updates.count - 1)
        }
    }

    func cancel() {
        scheduled?.cancel()
        scheduled = nil
        latest.removeAll(keepingCapacity: true)
    }
}

/// A small queue shared by the columns of a single scroll surface. Keep
/// overlapping requests alive. The foreground view can join the same decode.
@MainActor
final class MediaLookahead {
    private typealias Picture = MediaWindow.Picture
    private var urls = PreviewURLs()
    private var anchors: [Int: (index: Int, time: TimeInterval, backward: Bool)] = [:]
    private var windows: [Int: MediaWindow] = [:]
    private var pending: [Picture] = []
    private var handoff: [Int: [Picture]] = [:]
    private var running: [Picture: Task<Void, Never>] = [:]
    private var completed = Set<Picture>()
    private var clip: MediaWindow.Clip?
    private var preparation: Task<Void, Never>?

    func move(to index: Int, count: Int, lane: Int = 0, width: CGFloat, layout: MediaWindow.Layout,
              allowSensitive: Bool, scale: CGFloat, isLast: Bool, post: (Int) -> PostView) {
        let network = NetworkMonitor.shared
        guard network.canPreloadImages else { stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let oldAnchor = anchors[lane]
        let previous = oldAnchor?.index
        let distance = index - (previous ?? index)
        let backward = distance == 0 ? oldAnchor?.backward ?? false : distance < 0
        let fast = layout != .reels && distance != 0 &&
            now - (oldAnchor?.time ?? now) < 0.10 * Double(min(4, abs(distance)))
        if distance != 0 || previous == nil { anchors[lane] = (index, now, backward) }
        // At speed, spend the same byte/request budget on more first frames.
        let plan = MediaWindow.plan(after: index, count: count, backward: backward,
                                    width: width, layout: layout, wifi: network.canPreloadVideo,
                                    allowSensitive: allowSensitive, fast: fast, parse: urls.resolve, post: post)
        // LazyVStack can mount several rows in one turn. Let their image
        // views join work from the previous window before dropping it.
        let old = windows.updateValue(plan, forKey: lane)
        handoff[lane] = previous.map { abs($0 - index) <= 3 } == true ? old?.pictures : nil
        // Reconcile only after every column has its new window. Otherwise
        // we can start work for stale rows and cancel it in this same turn.
        guard isLast else { return }
        // Interleave columns so a tall gallery never blocks the other side.
        let lists = windows.values
        pending.removeAll(keepingCapacity: true)
        var needed = Set<Picture>()
        for position in 0..<lists.reduce(0, { max($0, $1.pictures.count) }) {
            for list in lists where position < list.pictures.count {
                let picture = list.pictures[position]
                if needed.insert(picture).inserted && !completed.contains(picture) && running[picture] == nil {
                    pending.append(picture)
                }
            }
        }
        completed.formIntersection(needed)
        for (picture, task) in running where !needed.contains(picture) {
            if handoff.values.contains(where: { $0.contains(picture) }) { continue }
            task.cancel()
            running[picture] = nil
        }
        pending.reverse()
        pump()
        // Keep a still-relevant warmup even if the other column mounted last.
        if clip == nil || !lists.contains(where: { $0.clip == clip }) {
            prepare(plan.clip ?? lists.lazy.compactMap(\.clip).first, scale: scale)
        }
    }

    private func pump() {
        while running.count < 4, let picture = pending.popLast() {
            if ImageLoader.shared.cached(picture.url, targetWidth: picture.width)?.exact == true {
                completed.insert(picture)
                continue
            }
            running[picture] = Task(priority: .utility) { [weak self] in
                guard !Task.isCancelled else { return }
                let image = await ImageLoader.shared.image(for: picture.url, targetWidth: picture.width)
                guard !Task.isCancelled, let self else { return }
                running[picture] = nil
                if image != nil { completed.insert(picture) }
                pump()
            }
        }
    }

    private func prepare(_ next: MediaWindow.Clip?, scale: CGFloat) {
        guard next != clip else { return }
        preparation?.cancel()
        clip = next
        guard let next else { return }
        preparation = Task {
            await Task.yield()
            guard !Task.isCancelled, NetworkMonitor.shared.canPreloadVideo else { return }
            let limit = PreviewResolution.maximum(width: next.width, scale: scale, aspect: next.aspect)
            VideoWarmup.shared.preparePreview(next.url, resolution: limit)
        }
    }

    func stop() {
        preparation?.cancel()
        clip = nil
        urls = PreviewURLs()
        anchors.removeAll()
        windows.removeAll()
        handoff.removeAll()
        pending.removeAll()
        completed.removeAll()
        for task in running.values { task.cancel() }
        running.removeAll()
    }
}

/// One instance per list. The trigger changes for a newly mounted row,
/// appended page, reactivated tab, or a change to the actual decode size.
@MainActor
struct MediaPreloader: DynamicProperty {
    @Environment(\.scenePhase) private var phase
    @Environment(\.displayScale) private var scale
    @Environment(\.feedPlaybackActive) private var active
    @Environment(AppSettings.self) private var settings
    @State private var queue = MediaLookahead()
    @State private var batch = LookaheadBatch()

    struct Trigger: Equatable {
        let index: Int
        let count: Int
        let width: CGFloat
        let layout: MediaWindow.Layout
        let sensitive: Bool
        let wifi: Bool
        let scope: UUID?

        init(index: Int, count: Int, width: CGFloat, layout: MediaWindow.Layout,
             sensitive: Bool, wifi: Bool, scope: UUID? = nil) {
            self.index = index
            // Count is an exclusive upper bound. Appends beyond it should not
            // retrigger mounted rows, even in a long Reels feed.
            self.count = min(count, index + layout.lead(wifi: wifi) + 1)
            self.width = width
            self.layout = layout
            self.sensitive = sensitive
            self.wifi = wifi
            self.scope = scope
        }

        func fits(pageCount: Int, scope: UUID) -> Bool {
            self.scope == scope && index >= 0 && index < count && count <= pageCount
        }
    }

    func trigger(index: Int, count: Int, width: CGFloat, layout: MediaWindow.Layout,
                 scope: UUID? = nil, enabled: Bool = true) -> Trigger? {
        guard enabled, active, phase == .active, !settings.textOnly, width > 0,
              NetworkMonitor.shared.canPreloadImages else { return nil }
        let wifi = NetworkMonitor.shared.canPreloadVideo
        return Trigger(index: index, count: count, width: width, layout: layout,
                       sensitive: settings.nsfw == .nsfw, wifi: wifi, scope: scope)
    }

    func update(_ trigger: Trigger?, lane: Int = 0, post: @escaping (Int) -> PostView) {
        guard let trigger else { stop(); return }
        let scale = scale
        batch.submit(lane: lane) { [queue] isLast in
            queue.move(to: trigger.index, count: trigger.count, lane: lane, width: trigger.width,
                       layout: trigger.layout, allowSensitive: trigger.sensitive, scale: scale, isLast: isLast, post: post)
        }
    }

    func stop() {
        batch.cancel()
        queue.stop()
    }
}
