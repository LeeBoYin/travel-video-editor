import CoreMedia
import Foundation
import Observation

/// Looks through the footage in the background, earliest first, while the user picks. Suggestions only:
/// it never changes the project, the order or what is selected.
@MainActor @Observable
final class Analyzer {
    enum Step: Int, CaseIterable {
        case glance, study, describe
        var name: String {
            switch self {
            case .glance: "先看一輪"
            case .study: "分析標籤"
            case .describe: "草擬標題"
            }
        }
    }

    struct Item: Sendable {
        let source: UUID
        let file: MediaFile
        let sport: String?
    }

    private(set) var step: Step?
    private(set) var done = 0
    private(set) var total = 0
    private(set) var failed: Set<UUID> = []
    var paused = UserDefaults.standard.bool(forKey: "analysisPaused") {
        didSet { UserDefaults.standard.set(paused, forKey: "analysisPaused") }
    }

    @ObservationIgnored private(set) var insights: [UUID: Insight] = [:]
    /// Pairs of videos that look alike.
    @ObservationIgnored private var links: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var times: [UUID: Date] = [:]
    @ObservationIgnored private var items: [Item] = []
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let cache: InsightCache
    /// Playing and exporting go first.
    @ObservationIgnored var busy: () -> Bool = { false }
    @ObservationIgnored var changed: () -> Void = {}
    /// Everything that can be has been watched and listened to.
    @ObservationIgnored var studied: () -> Void = {}

    init(cache: InsightCache = .init()) { self.cache = cache }

    var progress: Double { total == 0 ? 1 : Double(done) / Double(total) }

    /// Starts over with what is there now. What is known already is not done again.
    func update(_ items: [Item], times: [UUID: Date]) {
        guard items.map(\.source) != self.items.map(\.source) || items.map(\.file) != self.items.map(\.file) else { return }
        self.items = items
        self.times = times
        let present = Set(items.map(\.source))
        insights = insights.filter { present.contains($0.key) }
        links = links.filter { present.contains($0.key) }
        failed.formIntersection(present)
        work?.cancel()
        work = Task { await run() }
    }

    func retry() {
        failed = []
        work?.cancel()
        work = Task { await run() }
    }

    func stop() {
        work?.cancel()
        work = nil
        items = []
        insights = [:]
        links = [:]
        stacks = [:]
        failed = []
        step = nil
    }

    /// Lets tests wait.
    func finish() async { await work?.value }

    /// Videos that look alike, each named by the earliest of them.
    @ObservationIgnored private(set) var stacks: [UUID: UUID] = [:]

    private func show() {
        stacks = gathered
        changed()
    }

    private var gathered: [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for item in items where result[item.source] == nil && !(links[item.source] ?? []).isEmpty {
            var open = [item.source]
            while let next = open.popLast() {
                guard result[next] == nil else { continue }
                result[next] = item.source
                open += links[next] ?? []
            }
        }
        return result
    }

    private func run() async {
        defer { if !Task.isCancelled { step = nil } }
        let cache = cache, unknown = items.filter { insights[$0.source] == nil }
        let known = await Task.detached(priority: .utility) {
            unknown.compactMap { item in cache.load(item.file).map { (item.source, $0) } }
        }.value
        guard !Task.isCancelled else { return }
        for (source, insight) in known { insights[source] = insight }
        for (source, _) in known { compare(source) }
        if !known.isEmpty { show() }

        await go(.glance, items.filter { insights[$0.source] == nil }, atOnce: 4, share: 12) { item in
            try await Looking.glance(at: try await Self.video(of: item.file))
        }
        let before = insights
        await go(.study, items.filter { (insights[$0.source]?.stage ?? .glance) < .full }, atOnce: 3, share: 4) { item in
            var insight = try await Looking.study(try await Self.video(of: item.file))
            // Proxies may come without sound.
            insight.loudness = try? await Looking.loudness(of: try await OriginalVideo.load(url: item.file.url))
            try Task.checkCancellation()
            if let old = before[item.source] { (insight.title, insight.summary, insight.described) = (old.title, old.summary, old.described) }
            return insight
        }
        guard !Task.isCancelled else { return }
        studied()
        while LocalModel.state == .preparing {
            guard !Task.isCancelled else { return }
            step = nil
            try? await Task.sleep(for: .seconds(60))
        }
        guard LocalModel.state == .ready else { return }
        let ready = insights
        await go(.describe, items.filter { insights[$0.source].map { $0.described != true } ?? false }, atOnce: 1, share: 4) { item in
            guard var insight = ready[item.source] else { throw CancellationError() }
            let video = try await Self.video(of: item.file)
            if let whole = video.playableTimeRanges.max(by: { $0.duration < $1.duration }) {
                let middle = whole.start + CMTimeMultiplyByFloat64(whole.duration, multiplier: 0.5)
                let picture = try await Looking.picture(of: video, at: middle, size: 512)
                // Some pictures are refused. The computed title stays.
                let words = try? await LocalModel.describe(picture, sport: item.sport)
                try Task.checkCancellation()
                insight.title = words?.title
                insight.summary = words?.summary
            }
            insight.described = true
            return insight
        }
    }

    nonisolated static func video(of file: MediaFile) async throws -> OriginalVideo {
        if let proxy = await VideoCache.shared.proxy(of: file) { return proxy }
        return try await OriginalVideo.load(url: file.url)
    }

    /// `share` results are shown at a time, since each one redraws the library.
    private func go(_ step: Step, _ list: [Item], atOnce: Int, share: Int,
                    _ work: @escaping @Sendable (Item) async throws -> Insight) async {
        let list = list.filter { !failed.contains($0.source) }
        guard !list.isEmpty, !Task.isCancelled else { return }
        (self.step, done, total) = (step, 0, list.count)
        let cache = cache
        var waiting = 0
        await withTaskGroup(of: (UUID, Insight?).self) { group in
            var next = list.makeIterator(), running = 0
            func start() async {
                await turn()
                guard !Task.isCancelled, let item = next.next() else { return }
                running += 1
                group.addTask(priority: .utility) {
                    guard let insight = try? await work(item), !Task.isCancelled else { return (item.source, nil) }
                    cache.save(insight, for: item.file)
                    return (item.source, insight)
                }
            }
            for _ in 0..<atOnce { await start() }
            while running > 0, let (source, insight) = await group.next() {
                running -= 1
                guard !Task.isCancelled else { group.cancelAll(); continue }
                if let insight { insights[source] = insight } else { failed.insert(source) }
                if insight != nil, step == .study { compare(source) }
                done += 1
                waiting += 1
                if waiting >= share { show(); waiting = 0 }
                await start()
            }
        }
        if waiting > 0, !Task.isCancelled { show() }
    }

    /// Waits while the user paused, or while the film plays or is exported.
    private func turn() async {
        while !Task.isCancelled, paused || busy() { try? await Task.sleep(for: .milliseconds(300)) }
    }

    /// Only shots taken within ten minutes of each other count as alike.
    private func compare(_ source: UUID) {
        guard let own = insights[source], own.stage == .full, let time = times[source] else { return }
        for item in items where item.source != source {
            guard let other = insights[item.source], other.stage == .full, let there = times[item.source],
                  abs(there.timeIntervalSince(time)) <= 600, own.isAlike(other) else { continue }
            links[source, default: []].insert(item.source)
            links[item.source, default: []].insert(source)
        }
    }
}
