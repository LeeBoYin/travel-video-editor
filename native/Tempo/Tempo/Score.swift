import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What a composer needs to know about a stretch of film, worked out on this Mac.
struct ScorePlan: Equatable {
    /// What may be written into the text. Only style, length and tempo go in unless the user adds more.
    struct Choices: Equatable {
        var names = false
        var moods = false
        var motion = false
        var light = false
    }

    enum Energy: String { case opening, calm, building, peak, release, closing
        var name: String {
            switch self {
            case .opening: "開場"
            case .calm: "平緩"
            case .building: "漸強"
            case .peak: "高潮"
            case .release: "舒展"
            case .closing: "收尾"
            }
        }

        var text: String {
            switch self {
            case .opening: "sparse opening, one or two instruments"
            case .calm: "steady and calm, light texture"
            case .building: "gradually building, layers added one by one"
            case .peak: "full arrangement, the emotional peak"
            case .release: "open and relaxed, energy eases off"
            case .closing: "gentle ending that resolves completely"
            }
        }
    }

    struct Section: Equatable, Identifiable {
        let id: UUID
        var name: String
        /// Milliseconds of the group.
        var range: Range<Int>
        var energy: Energy
        var mood: String?
        /// Hiking, cycling and so on, never numbers.
        var motion: String?
        var light: String?
        var originalOnly: Bool
    }

    var sections: [Section] = []
    var tempo: Double?
    var length: Int { sections.last?.range.upperBound ?? 0 }

    init(sections: [Section], tempo: Double?) {
        self.sections = sections
        self.tempo = tempo
    }

    @MainActor init(_ group: Project.MusicGroup, in store: ProjectStore) {
        tempo = group.pace?.tempo
        let shots = store.catalog.shots.filter { $0.group == group.id }
        var frame: Int64 = 0, heights: [Double?] = []
        for id in group.chapters {
            let own = shots.filter { $0.chapter == id }
            guard !own.isEmpty, let index = store.project.chapterIndex(id) else { continue }
            let chapter = store.project.chapters[index]
            let end = frame + own.map(\.frames).reduce(0, +)
            let contexts = own.compactMap { store.catalog.clip(ofCard: $0.card)?.context }
            let altitudes = contexts.compactMap(\.altitude)
            let climb = (altitudes.last ?? 0) - (altitudes.first ?? 0)
            heights.append(altitudes.max())
            let sport = contexts.compactMap(\.sport).first
            sections.append(Section(id: id, name: chapter.title ?? "整部片", range: (frame..<end).milliseconds,
                                    energy: climb > 100 ? .building : climb < -100 ? .release : .calm, mood: chapter.mood,
                                    motion: sport.map(Self.motion), light: Self.light(contexts), originalOnly: chapter.originalOnly == true))
            frame = end
        }
        // The highest chapter of an outing is where the music arrives.
        if sections.count > 2, let top = heights.compactMap({ $0 }).max(), let low = heights.compactMap({ $0 }).min(), top - low > 200,
           let peak = heights.firstIndex(of: top) { sections[peak].energy = .peak }
        if sections.count > 1 {
            if sections[0].energy == .calm { sections[0].energy = .opening }
            if sections[sections.count - 1].energy != .peak { sections[sections.count - 1].energy = .closing }
        }
    }

    private static func motion(_ sport: String) -> String {
        switch sport {
        case "cycling": "cycling"
        case "hiking", "climbing": "hiking in the mountains"
        case "running": "running"
        case "skiing": "skiing"
        default: "walking"
        }
    }

    private static func light(_ contexts: [ClipContext]) -> String? {
        guard !contexts.isEmpty else { return nil }
        if contexts.filter(\.golden).count * 2 > contexts.count { return "golden hour light" }
        let hours = contexts.compactMap { Int($0.clock.prefix(2)) }.sorted()
        guard !hours.isEmpty else { return nil }
        return switch hours[hours.count / 2] {
        case 4..<7: "early morning"
        case 7..<11: "morning"
        case 11..<17: "daytime"
        case 17..<20: "evening"
        default: "night"
        }
    }

    static func clock(_ milliseconds: Int) -> String { String(format: "%d:%02d", milliseconds / 60_000, milliseconds / 1000 % 60) }

    /// English, because music services follow it best.
    func text(style: String, _ choices: Choices) -> String {
        var lines = ["Instrumental film score, no vocals.", "Total length: \(Self.clock(length)) (\(length / 1000) seconds)."]
        if !style.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append("Style: \(style)") }
        if let tempo { lines.append("Tempo: \(Int(tempo.rounded())) BPM throughout, 4/4, clear and steady beat.") }
        lines.append("Keep one key and one main theme from start to end.")
        if sections.count > 1 {
            lines += ["", "Sections:"]
            for (index, section) in sections.enumerated() {
                var parts = [section.originalOnly ? "very quiet, the film's own sound is heard here" : section.energy.text]
                if choices.motion, let motion = section.motion { parts.append(motion) }
                if choices.light, let light = section.light { parts.append(light) }
                if choices.moods, let mood = section.mood { parts.append("mood: \(mood)") }
                let name = choices.names ? " \(section.name)" : ""
                lines.append("\(index + 1). \(Self.clock(section.range.lowerBound))–\(Self.clock(section.range.upperBound))\(name): \(parts.joined(separator: ", "))")
            }
        }
        lines += ["", "End with a natural, complete ending exactly at \(Self.clock(length))."]
        return lines.joined(separator: "\n")
    }
}

extension Project.Brief {
    /// A starting point for the music, from the feelings that were chosen.
    var style: String {
        let words = (feelings ?? []).map { feeling in
            switch feeling {
            case .calm: "wide cinematic ambient, soft pads, clean electric guitar"
            case .driven: "energetic post-rock, driving drums, bright guitars"
            case .playful: "light and playful indie, ukulele and claps"
            case .warm: "warm acoustic guitar and felt piano"
            case .plain: "understated lo-fi, quiet piano, brushed drums"
            }
        }
        return words.isEmpty ? "cinematic post-rock, clean electric guitar, warm and spacious" : words.joined(separator: "; ")
    }
}

/// The text for a composer or a music service, and the way back in for the finished audio.
struct ScoreView: View {
    let reviewer: Reviewer
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var choices = ScorePlan.Choices()
    @State private var copied = false
    @State private var importing = false
    @State private var asking = false
    @State private var trouble: String?
    @AppStorage(Composer.enabledKey) private var offered = true
    @AppStorage("scoreWay") private var way = Way.copy

    private enum Way: String { case copy, draft, final }

    private var store: ProjectStore { reviewer.store }

    var body: some View {
        let group = store.project.musicGroups.first { $0.id == id }
        VStack(alignment: .leading, spacing: 14) {
            Text(offered ? "AI 配樂與作曲說明" : "作曲說明").font(.title3.weight(.semibold))
            if let group {
                let plan = ScorePlan(group, in: store)
                let style = group.style ?? store.project.brief?.style ?? Project.Brief().style
                let text = plan.text(style: style, choices)
                if offered {
                    Picker("做法", selection: $way) {
                        Text("自己貼到作曲服務").tag(Way.copy)
                        Text("ElevenLabs 草稿循環").tag(Way.draft)
                        Text("ElevenLabs 正式配樂").tag(Way.final)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                Text(way == .draft && offered ? "片長還沒定時，先做 30～45 秒可以循環的樣曲，跟著節奏排片。"
                     : "依「\(group.name)」目前的片序與長度整理。內容只在這台 Mac 產生，\(way == .copy || !offered ? "按「複製」後由你自己貼到作曲服務。" : "你同意後才會送出。")")
                    .foregroundStyle(.secondary)
                TextField("曲風", text: Binding(get: { style }, set: { next in
                    store.edit("配樂曲風", gesture: "style \(id)") { project in
                        if let index = project.musicGroups.firstIndex(where: { $0.id == id }) { project.musicGroups[index].style = next }
                    }
                }), axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
                if LocalModel.state == .ready {
                    HStack(spacing: 8) {
                        Button("用 Mac 內建 AI 建議曲風", systemImage: "wand.and.sparkles") { suggest(group) }.disabled(asking)
                        if asking { ProgressView().controlSize(.small) }
                        if let trouble { Text(trouble).font(.caption).foregroundStyle(.secondary) }
                    }
                    .controlSize(.small)
                }
                sections(plan)
                HStack(spacing: 14) {
                    Text("另外寫進去").foregroundStyle(.secondary)
                    Toggle("章節名稱", isOn: $choices.names)
                    Toggle("章節氣氛", isOn: $choices.moods).disabled(!plan.sections.contains { $0.mood != nil })
                    Toggle("活動類型", isOn: $choices.motion).disabled(!plan.sections.contains { $0.motion != nil })
                    Toggle("光線時段", isOn: $choices.light).disabled(!plan.sections.contains { $0.light != nil })
                }
                if offered, way != .copy {
                    ComposeSection(reviewer: reviewer, group: group, plan: plan, style: style, choices: choices, finished: way == .final)
                } else {
                    ScrollView { Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
                        .frame(height: 200)
                        .background(Theme.card, in: .rect(cornerRadius: 7))
                    Text("不會寫入註記、精確位置與心率數值。").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("匯入做好的音檔…", systemImage: "square.and.arrow.down") { importing = true }
                        .help("取代這個群組目前的配樂，之前的可以換回來")
                    Spacer()
                    Button("關閉", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    if way == .copy || !offered {
                        Button(copied ? "已複製" : "複製", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            copied = true
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(plan.sections.isEmpty)
                    }
                }
                .onChange(of: text) { copied = false }
            } else {
                Text("這個配樂群組已經不在了。").foregroundStyle(.secondary)
                Button("關閉") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 640)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { reviewer.sheet = .music(.score(id, url)) }
        }
    }

    /// The answer goes into the field like something typed, so it can be edited and undone.
    private func suggest(_ group: Project.MusicGroup) {
        let feelings = (store.project.brief?.feelings ?? []).map(\.name), shots = store.summaries(of: group.chapters)
        asking = true
        trouble = nil
        Task {
            defer { asking = false }
            guard let style = try? await LocalModel.style(feelings: feelings, shots: shots) else {
                trouble = "這次沒有可用的建議，可以再試一次或自己寫。"
                return
            }
            store.edit("建議曲風") { project in
                if let index = project.musicGroups.firstIndex(where: { $0.id == id }) { project.musicGroups[index].style = style }
            }
        }
    }

    @ViewBuilder private func sections(_ plan: ScorePlan) -> some View {
        if plan.sections.isEmpty {
            Text("這段配樂底下還沒有片段。先留用一些片段，才知道要多長。").foregroundStyle(.orange)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(plan.sections) { section in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(section.name).lineLimit(1)
                            Text("\(ScorePlan.clock(section.range.lowerBound)) · \(section.originalOnly ? "僅原音" : section.energy.name)")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .background(Theme.card, in: .rect(cornerRadius: 6))
                    }
                }
            }
        }
    }
}
