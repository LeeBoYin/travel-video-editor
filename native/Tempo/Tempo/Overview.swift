import SwiftUI
import UniformTypeIdentifiers

/// The whole film at once: real time on top, and below it the order of chapters and the music over them.
struct OverviewView: View {
    let reviewer: Reviewer
    @State private var drag: Moving?
    @State private var over: UUID?

    private struct Moving {
        let node: Project.Node
        var offset: CGFloat
        var drop: Drop?
    }

    private struct Drop: Equatable {
        var y: CGFloat
        var indented: Bool
        var target: Target
        /// The group that takes the chapter in.
        var group: UUID?

        enum Target: Equatable { case chapter(Project.ChapterSlot), group(before: Project.Node?) }
    }

    /// One line of the list. Heights are fixed, so a drag knows where it is.
    private struct Row: Identifiable {
        let node: Project.Node
        let group: UUID?
        let y: CGFloat
        let height: CGFloat
        var id: String { switch node { case .chapter(let id), .group(let id): id.uuidString } }
    }

    private static let indent: CGFloat = 28
    private var store: ProjectStore { reviewer.store }

    var body: some View {
        let project = store.project, rows = rows(project)
        VStack(spacing: 0) {
            header(project)
            OverviewTime(reviewer: reviewer).frame(height: 96).padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            ScrollView {
                ZStack(alignment: .topLeading) {
                    ForEach(rows) { row in
                        content(row, project)
                            .frame(height: row.height - 4)
                            .padding(.leading, row.group != nil && isChapter(row) ? Self.indent : 0)
                            .offset(y: row.y + (drag?.node == row.node ? drag?.offset ?? 0 : 0))
                            .opacity(drag?.node == row.node ? 0.7 : 1)
                            .zIndex(drag?.node == row.node ? 1 : 0)
                    }
                    if let drop = drag?.drop {
                        Capsule().fill(Theme.snap).frame(height: 3)
                            .padding(.leading, drop.indented ? Self.indent : 0)
                            .offset(y: drop.y - 3.5)
                            .zIndex(2)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: (rows.last.map { $0.y + $0.height } ?? 0) + 60, alignment: .topLeading)
                .coordinateSpace(.named("overview"))
                .padding(16)
            }
            .contentShape(.rect)
            .onTapGesture { reviewer.pickedChapters = [] }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.workspace)
    }

    private func isChapter(_ row: Row) -> Bool { if case .chapter = row.node { true } else { false } }

    private func rows(_ project: Project) -> [Row] {
        var rows: [Row] = [], y: CGFloat = 0
        func add(_ node: Project.Node, _ group: UUID?, _ height: CGFloat) {
            rows.append(Row(node: node, group: group, y: y, height: height))
            y += height
        }
        for node in project.arrangement {
            switch node {
            case .chapter: add(node, nil, 48)
            case .group(let id):
                add(node, id, 64)
                for chapter in project.musicGroups.first(where: { $0.id == id })?.chapters ?? [] { add(.chapter(chapter), id, 48) }
            }
        }
        return rows
    }

    private func header(_ project: Project) -> some View {
        let shots = store.catalog.shots
        let picked = reviewer.pickedChapters.filter { project.chapterIndex($0) != nil }
        return HStack(spacing: 12) {
            Text("總覽").font(.headline)
            Text("\(project.chapters.count) 章 · \(RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock)")
                .monospacedDigit().foregroundStyle(Theme.secondary)
            if let target = project.brief?.target { Text("目標 \(target.name)").foregroundStyle(Theme.secondary) }
            Spacer()
            if picked.count > 1 { Text("已選 \(picked.count) 章").foregroundStyle(Theme.secondary) }
            Button("章節", systemImage: "plus") { reviewer.addChapter() }
            Button("配樂", systemImage: "music.note") {
                let chosen = picked.isEmpty ? project.chapterOrder.filter { project.groupIndex(ofChapter: $0) == nil } : project.chapterOrder.filter(picked.contains)
                let run = chosen.isEmpty ? project.chapterOrder : chosen
                guard project.adjoin(Set(run)) else { return reviewer.say("只有相鄰的章節可以共用配樂") }
                reviewer.sheet = .music(.chapters(run, songs: []))
            }
            .help(picked.isEmpty ? "替還沒有配樂的章節加入配樂" : "選取的章節共用一段配樂")
            .disabled(!picked.isEmpty && !project.adjoin(picked))
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    // MARK: Rows

    @ViewBuilder private func content(_ row: Row, _ project: Project) -> some View {
        switch row.node {
        case .chapter(let id):
            if let index = project.chapterIndex(id) { chapter(project.chapters[index], row, project) }
        case .group(let id):
            if let group = project.musicGroups.first(where: { $0.id == id }) { self.group(group, row) }
        }
    }

    private func chapter(_ chapter: Project.Chapter, _ row: Row, _ project: Project) -> some View {
        let shots = store.catalog.shots.filter { $0.chapter == chapter.id }
        let picked = reviewer.pickedChapters.contains(chapter.id)
        let covered = over.map { $0 == chapter.id || (reviewer.pickedChapters.contains($0) && picked) } ?? false
        return HStack(spacing: 10) {
            handle(row)
            ChapterName(store: store, chapter: chapter).font(.callout.weight(.medium))
            Text(shots.isEmpty ? "空章節" : "\(shots.count) 段 · \(RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock)")
                .monospacedDigit().foregroundStyle(Theme.secondary)
            if chapter.originalOnly == true { Label("僅原音", systemImage: "waveform").foregroundStyle(Theme.secondary) }
            Spacer()
            HStack(spacing: 3) {
                ForEach(shots.prefix(6), id: \.card) { shot in
                    if let clip = store.catalog.clip(ofCard: shot.card), let file = clip.file, let range = clip.range {
                        Thumbnail(file: file, time: shot.trim.sourceRange.start, range: range).frame(width: 50, height: 28).clipShape(.rect(cornerRadius: 3))
                    }
                }
            }
            if row.group == nil {
                Button("加入配樂", systemImage: "music.note") { reviewer.sheet = .music(.chapters([chapter.id], songs: [])) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("加入配樂")
            }
            Button("打開故事板", systemImage: "arrow.right.circle") { reviewer.jump(to: chapter.id) }
                .labelStyle(.iconOnly).buttonStyle(.plain).help("在故事板打開")
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(picked ? Theme.raised : Theme.card, in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(covered ? Theme.snap : picked ? Theme.highlight.opacity(0.7) : .clear, lineWidth: 1.5) }
        .contentShape(.rect)
        .onTapGesture { pick(chapter.id, project) }
        .contextMenu { ChapterMenu(reviewer: reviewer, chapter: chapter) }
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { over == chapter.id }, set: { over = $0 ? chapter.id : over == chapter.id ? nil : over })) { providers in
            songs(providers) { reviewer.offer($0, for: chapter.id) }
        }
    }

    private func group(_ group: Project.MusicGroup, _ row: Row) -> some View {
        let shots = store.catalog.shots.filter { $0.group == group.id }
        let waiting = shots.filter { store.catalog.card($0.card)?.needsAlign == true }.count
        let used = Int(shots.map(\.frames).reduce(0, +) * 1000 / 60)
        let receives = drag?.drop?.group == group.id || over == group.id
        return HStack(spacing: 10) {
            handle(row)
            Image(systemName: "music.note.list").foregroundStyle(Theme.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(group.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    if let pace = group.pace { Text("\(Int(pace.tempo.rounded())) BPM · 每格 \(pace.slot) 拍") } else { Text("以秒數編排") }
                    if let total = group.musicLength {
                        Text("歌曲 \(TimeInterval(total) / 1000, format: .clockShort)／畫面 \(TimeInterval(used) / 1000, format: .clockShort)")
                    } else if group.loops == true { Text("草稿循環") }
                    if group.chapters.isEmpty { Text("空群組，把章節拖進來") }
                }
                .monospacedDigit().foregroundStyle(Theme.secondary)
            }
            Spacer()
            if waiting > 0 { Button("待對拍 \(waiting)") { reviewer.sheet = .music(.group(group.id)) }.help("預覽對拍後的長度，再決定要不要套用") }
            Button("配樂與節奏…") { reviewer.sheet = .music(.group(group.id)) }
            Menu {
                Button("作曲說明…") { reviewer.sheet = .score(group.id) }
                Button("移除配樂並解除群組") { store.edit("解除配樂群組") { $0.ungroup(group.id) } }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).fixedSize().accessibilityLabel("配樂選單")
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.raised, in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(receives ? Theme.snap : .clear, lineWidth: 1.5) }
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { over == group.id }, set: { over = $0 ? group.id : over == group.id ? nil : over })) { providers in
            songs(providers) { reviewer.sheet = .music(.add(group.id, $0)) }
        }
    }

    private func songs(_ providers: [NSItemProvider], _ use: @escaping ([URL]) -> Void) -> Bool {
        Task {
            var urls: [URL] = []
            for provider in providers { if let url = await provider.fileURL() { urls.append(url) } }
            let audio = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) ?? false }
            if audio.isEmpty { reviewer.say("這裡只能放音樂") } else { use(audio) }
        }
        return true
    }

    private func pick(_ id: UUID, _ project: Project) {
        let modifiers = NSEvent.sentModifiers, order = project.chapterOrder
        if modifiers.contains(.command) {
            if reviewer.pickedChapters.remove(id) == nil { reviewer.pickedChapters.insert(id) }
        } else if modifiers.contains(.shift), let first = reviewer.chapter.flatMap(order.firstIndex), let last = order.firstIndex(of: id) {
            reviewer.pickedChapters = Set(order[min(first, last)...max(first, last)])
            return
        } else {
            reviewer.pickedChapters = [id]
        }
        reviewer.chapter = id
    }

    // MARK: Dragging

    private func handle(_ row: Row) -> some View {
        Image(systemName: "line.3.horizontal").foregroundStyle(Theme.secondary)
            .frame(width: 22, height: 30).contentShape(.rect)
            .pointerStyle(drag == nil ? .grabIdle : .grabActive)
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("overview"))
                .onChanged { value in
                    drag = Moving(node: row.node, offset: value.translation.height, drop: drop(row, at: value.location))
                }
                .onEnded { _ in
                    let move = drag
                    withAnimation(reviewer.moves) {
                        drag = nil
                        if let move { finish(move) }
                    }
                })
            .accessibilityLabel("拖曳調整順序")
    }

    private func finish(_ move: Moving) {
        switch (move.node, move.drop?.target) {
        case (.chapter(let id), .chapter(let slot)?):
            let ids = reviewer.pickedChapters.contains(id) ? store.project.chapterOrder.filter(reviewer.pickedChapters.contains) : [id]
            store.edit("移動章節") { $0.moveChapters(ids, to: slot) }
        case (.group(let id), .group(let before)?): store.edit("移動配樂群組") { $0.moveGroup(id, before: before) }
        default: break
        }
    }

    private func drop(_ row: Row, at point: CGPoint) -> Drop? {
        let project = store.project, rows = rows(project)
        if case .group(let own) = row.node {
            // Groups stand between the outermost entries only.
            let tops = rows.filter { !(isChapter($0) && $0.group != nil) }
            let ends = tops.dropFirst().map(\.y) + [(rows.last.map { $0.y + $0.height } ?? 0)]
            let index = Array(zip(tops, ends)).firstIndex { point.y < ($0.0.y + $0.1) / 2 } ?? tops.count
            let before = tops.indices.contains(index) ? tops[index].node : nil
            guard before != .group(own) else { return nil }
            return Drop(y: tops.indices.contains(index) ? tops[index].y : ends.last ?? 0, indented: false, target: .group(before: before), group: nil)
        }
        let index = rows.firstIndex { point.y < $0.y + $0.height / 2 } ?? rows.count
        let next = rows.indices.contains(index) ? rows[index] : nil, previous = index > 0 ? rows[index - 1] : nil
        let y = next?.y ?? previous.map { $0.y + $0.height } ?? 0
        if let next, let group = next.group, case .chapter(let id) = next.node {
            return Drop(y: y, indented: true, target: .chapter(.before(id)), group: group)
        }
        // At the lower edge of a group the pointer chooses: right joins it, left stays outside.
        if let group = previous?.group, point.x >= Self.indent + 11 || next == nil && point.x > 60 {
            return Drop(y: y, indented: true, target: .chapter(.endOf(group: group)), group: group)
        }
        let slot: Project.ChapterSlot = switch next?.node {
        case .chapter(let id): .before(id)
        case .group(let id): .beforeGroup(id)
        case nil: .end
        }
        return Drop(y: y, indented: false, target: .chapter(slot), group: nil)
    }
}

extension NSItemProvider {
    func fileURL() async -> URL? {
        let data: Data? = await withCheckedContinuation { done in
            _ = loadDataRepresentation(for: .fileURL) { data, _ in done.resume(returning: data) }
        }
        return data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
    }
}

/// Chapters and music at their real length.
private struct OverviewTime: View {
    let reviewer: Reviewer

    var body: some View {
        let store = reviewer.store, project = store.project
        let film = store.catalog.film
        let count = Double(max(1, film.last?.frames.upperBound ?? 0))
        let spans = chapters(film, project)
        GeometryReader { geometry in
            let width = geometry.size.width
            VStack(spacing: 4) {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 5).fill(Theme.panel)
                    ForEach(spans, id: \.id) { span in
                        let chosen = reviewer.pickedChapters.contains(span.id)
                        Text(span.name).font(.caption).lineLimit(1).truncationMode(.tail)
                            .padding(.horizontal, 6)
                            .frame(width: max(2, Double(span.frames.count) / count * width - 2), height: 42, alignment: .leading)
                            .background(chosen ? Theme.raised : Theme.card, in: .rect(cornerRadius: 4))
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(chosen ? Theme.highlight : .clear) }
                            .contentShape(.rect)
                            .onTapGesture {
                                reviewer.pickedChapters = [span.id]
                                reviewer.chapter = span.id
                            }
                            .offset(x: Double(span.frames.lowerBound) / count * width)
                            .help(span.name)
                    }
                    if film.isEmpty { Text("留用片段後，這裡會照實際長度顯示整部片").font(.caption).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }
                .frame(height: 42)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 5).fill(Theme.panel)
                    ForEach(Array(store.soundtrack.songs.enumerated()), id: \.offset) { _, song in
                        let scale = width / (count * 1000 / 60)
                        WaveformView(url: song.url, source: song.source)
                            .frame(width: max(2, Double(song.source.count) * scale), height: 34)
                            .background(Theme.card, in: .rect(cornerRadius: 4))
                            .offset(x: Double(song.start) * scale)
                    }
                }
                .frame(height: 34)
                HStack {
                    Text("00:00")
                    Spacer()
                    Text(film.isEmpty ? "" : TimeInterval(count / 60).formatted(.clockShort))
                }
                .font(.caption2).monospacedDigit().foregroundStyle(Theme.secondary)
            }
        }
    }

    private func chapters(_ film: [Catalog.FilmShot], _ project: Project) -> [(id: UUID, name: String, frames: Range<Int64>)] {
        var spans: [(id: UUID, name: String, frames: Range<Int64>)] = []
        for shot in film {
            guard let id = reviewer.store.catalog.shot(shot.card)?.chapter else { continue }
            if let last = spans.last, last.id == id { spans[spans.count - 1].frames = last.frames.lowerBound..<shot.frames.upperBound }
            else { spans.append((id, project.chapterIndex(id).flatMap { project.chapters[$0].title } ?? "整部片", shot.frames)) }
        }
        return spans
    }
}
