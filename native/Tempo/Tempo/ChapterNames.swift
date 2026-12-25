import SwiftUI

extension ProjectStore {
    /// What the kept shots of these chapters show, in film order.
    func summaries(of chapters: [UUID]) -> [String] {
        catalog.shots.filter { chapters.contains($0.chapter) }.compactMap { shot in
            catalog.clip(ofCard: shot.card).flatMap { $0.segment.title ?? $0.findings.summary ?? $0.findings.title }
        }
    }

    /// Times and places of a chapter in words, for naming it.
    func facts(of chapter: UUID) -> String {
        let contexts = catalog.shots.filter { $0.chapter == chapter }.compactMap { catalog.clip(ofCard: $0.card)?.context }
        guard let first = contexts.first, let last = contexts.last else { return "" }
        var parts = ["第 \(first.day) 天", "\(clock.partOfDay(first.time)) \(first.clock) 到 \(last.clock)"]
        if let sport = contexts.compactMap(\.sport).first { parts.append(ClipContext.verb(sport)) }
        if let low = first.altitude, let high = last.altitude, abs(high - low) > 100 {
            parts.append("海拔從 \(Int(low))m 到 \(Int(high))m")
        }
        if let title = project.chapterIndex(chapter).flatMap({ project.chapters[$0].title }) { parts.append("目前名稱：\(title)") }
        return parts.joined(separator: "，")
    }
}

/// Names for a chapter from the model on this Mac. Nothing changes until one is chosen.
struct ChapterNames: View {
    let store: ProjectStore
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var ideas: [String] = []
    @State private var asking = false
    @State private var round = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("章節名稱").font(.title3.weight(.semibold))
            TextField("章節名稱", text: $name).textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                if asking { ProgressView().controlSize(.small); Text("正在想名稱").foregroundStyle(.secondary) }
                else if ideas.isEmpty { Text("這次沒有可用的建議，可以再試一次或自己寫。").foregroundStyle(.secondary) }
                else { ForEach(ideas, id: \.self) { idea in Button(idea) { name = idea } } }
            }
            .frame(minHeight: 24)
            Text("由 Mac 內建 AI 依畫面與時間建議，內容不會離開這台電腦。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("再想幾個", systemImage: "arrow.clockwise") { round += 1 }.disabled(asking)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") {
                    let name = name.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { store.edit("章節名稱") { $0.renameChapter(id, to: name) } }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { name = store.project.chapterIndex(id).flatMap { store.project.chapters[$0].title } ?? "" }
        .task(id: round) {
            asking = true
            defer { asking = false }
            ideas = (try? await LocalModel.names(forChapter: store.facts(of: id), shots: store.summaries(of: [id]))) ?? []
        }
    }
}
