import AVFoundation
import Observation
import SwiftUI

/// The search for a moment. What it finds is shown in the library, best first, and picked there as usual.
@MainActor @Observable
final class Finder {
    var isOpen = false
    var words = ""
    private(set) var found: [Found]?
    private(set) var note: String?
    private(set) var busy = false
    private(set) var done = 0
    private(set) var total = 0
    /// The clip that others were compared with.
    private(set) var model: UUID?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var sights = Sights()
    /// Called with true for a new list, and with false when the same search puts it in a better order.
    @ObservationIgnored var changed: (Bool) -> Void = { _ in }

    func reason(for clip: Catalog.Clip) -> String? {
        found?.first { $0.matches(clip) }.map { $0.reasons.joined(separator: "，") }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func shots(_ store: ProjectStore) -> [MomentSearch.Shot] {
        let names = Dictionary(uniqueKeysWithValues: store.project.chapters.map { ($0.id, $0.title ?? "") })
        return store.catalog.clips.filter { $0.file != nil && $0.range != nil }.map { clip in
            let text = [clip.segment.title, clip.findings.title, clip.findings.summary, clip.segment.note, clip.chapter.flatMap { names[$0] }]
                .compactMap(\.self) + clip.tags
            return .init(id: clip.id, source: clip.segment.source, time: clip.context?.time, context: clip.context,
                         text: text.joined(separator: " "), tags: clip.tags)
        }
    }

    private func search(_ store: ProjectStore) -> MomentSearch {
        let rides = store.project.activities.filter { $0.ignored != true }.compactMap { store.tracks[$0.id] }
        return MomentSearch(shots(store), clock: store.clock, tracks: rides)
    }

    func ideas(_ store: ProjectStore) -> [String] { search(store).ideas }

    func find(in store: ProjectStore) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return clear() }
        stop()
        (busy, done, total, note, model) = (true, 0, 0, nil, nil)
        let search = search(store), sights = sights
        var clips: [UUID: (file: MediaFile, range: CMTimeRange)] = [:]
        for clip in store.catalog.clips { if let file = clip.file, let range = clip.range { clips[clip.id] = (file, range) } }
        let picture: Sights.Picture = { [clips] id, size in
            guard let clip = clips[id] else { throw Looking.Failure.unreadable }
            let video = try await Analyzer.video(of: clip.file)
            return try await Looking.picture(of: video, at: clip.range.start + CMTimeMultiplyByFloat64(clip.range.duration, multiplier: 0.5), size: size)
        }
        let look: @Sendable (UUID) async -> Looking.View? = { [clips] id in
            guard let range = clips[id]?.range else { return nil }
            return await sights.view(id, range: range, picture)
        }
        var ask: (@Sendable (UUID) async -> Sight?)?
        if LocalModel.state == .ready {
            ask = { [clips] id in
                guard let range = clips[id]?.range else { return nil }
                return await sights.sight(id, range: range, picture)
            }
        }
        task = Task { [ask] in
            var first = true
            let answer = await search.find(Wish(words), look: look, ask: ask, draft: { list in
                guard !Task.isCancelled else { return }
                found = list
                changed(first)
                first = false
            }, progress: { done, total in
                if !Task.isCancelled { (self.done, self.total) = (done, total) }
            })
            guard !Task.isCancelled else { return }
            (found, note, busy) = (answer.found, answer.note, false)
            if ask == nil, note == nil { note = "Mac 內建 AI 還不能用，這次只看記錄、時間和畫面顏色。" }
            changed(first)
        }
    }

    /// Clips that look like this one, closest first.
    func alike(_ clip: Catalog.Clip, in store: ProjectStore) {
        stop()
        (isOpen, words, model, busy) = (true, "", clip.id, false)
        let insights = store.analyzer?.insights ?? [:]
        guard let own = insights[clip.segment.source], !own.prints.isEmpty else {
            (found, note) = ([], "這支還沒分析好，稍後再試。")
            return changed(true)
        }
        let present = Set(store.catalog.clips.map(\.segment.source))
        let near = insights.filter { present.contains($0.key) }.compactMap { source, insight -> (UUID, Float)? in
            let distance = own.prints.lazy.flatMap { print in insight.prints.lazy.map { Insight.distance(print, $0) } }.min() ?? .infinity
            return distance < Self.reach ? (source, distance) : nil
        }.sorted { $0.1 < $1.1 }.prefix(13)
        found = near.map { .init(id: $0.0, source: $0.0, score: -Double($0.1), reasons: $0.0 == clip.segment.source ? ["用這支找相似的"] : [], wholeSource: true) }
        note = near.count > 1 ? nil : "沒有相似的畫面。"
        changed(true)
    }

    /// About the same subject. Nearly identical is half of this.
    private static let reach: Float = 0.6

    private func stop() {
        task?.cancel()
        task = nil
    }

    /// Back to all clips. The words stay for another try.
    func clear() {
        stop()
        let had = found != nil
        (found, note, busy, model) = (nil, nil, false, nil)
        if had { changed(true) }
    }

    func close() {
        isOpen = false
        words = ""
        clear()
    }

    func reset() {
        close()
        sights = Sights()
    }
}

/// Below the filters while looking for a moment.
struct FindBar: View {
    let reviewer: Reviewer
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var finder = reviewer.finder
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass").foregroundStyle(Theme.secondary)
                TextField(finder.model == nil ? "想找的時刻，例如夕陽把山照紅" : "相似的畫面", text: $finder.words)
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .onSubmit(find)
                    .onExitCommand(perform: finder.close)
                if finder.busy {
                    ProgressView().controlSize(.small)
                    Text(finder.total > 0 ? "看畫面 \(finder.done)／\(finder.total)" : "正在找").monospacedDigit().foregroundStyle(Theme.secondary)
                } else if let found = finder.found, !found.isEmpty {
                    Text("\(found.count) 支，不一定都對").foregroundStyle(Theme.secondary)
                }
                Button("關閉尋找", systemImage: "xmark.circle.fill") { finder.close() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Theme.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.card, in: .rect(cornerRadius: 7))
            if let note = finder.note {
                Text(note).font(.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if finder.found?.isEmpty ?? !finder.busy {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(finder.ideas(reviewer.store), id: \.self) { idea in
                            Button(idea) {
                                finder.words = idea
                                find()
                            }
                            .buttonStyle(.plain).font(.caption)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Theme.raised, in: .capsule)
                        }
                    }
                }
            }
        }
        .onAppear { typing = finder.model == nil }
    }

    /// The letter keys pick clips again once the search has started.
    private func find() {
        typing = false
        reviewer.finder.find(in: reviewer.store)
    }
}
