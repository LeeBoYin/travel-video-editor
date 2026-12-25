import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

/// Chapters, photos and colours on the storyboard, from any view.
extension Reviewer {
    func deselect() {
        guard framing == nil else { return }
        pickedCards = []
        if case .card = focus, workspace == .board { focus = nil }
    }

    func fold(_ chapter: UUID) {
        withAnimation(moves) { if foldedChapters.remove(chapter) == nil { foldedChapters.insert(chapter) } }
    }

    /// Shows a chapter on the storyboard. Only the view moves.
    func jump(to id: UUID) {
        chapter = id
        foldedChapters.remove(id)
        if workspace == .overview { open(.board) }
        if let first = catalog.shots.first(where: { $0.chapter == id }) { select(.card(first.card)) }
        else if workspace == .board { deselect() }
        chapterReveal += 1
    }

    @discardableResult
    func addChapter(at slot: Project.ChapterSlot = .end) -> UUID? {
        guard let id = store.edit("新章節", { project in
            // The film so far becomes a chapter that can be named as well.
            if !project.showsChapters { project.chapters[0].title = "第 1 章" }
            return project.addChapter("新章節", at: slot)
        }) else { return nil }
        chapter = id
        chapterReveal += 1
        return id
    }

    func splitChapter(before card: UUID) {
        guard let id = store.edit("從這裡分章", { project -> UUID? in
            let named = project.showsChapters
            guard let later = project.splitChapter(before: card, title: "新章節") else { return nil }
            if !named { project.chapters[0].title = "第 1 章" }
            return later
        }) ?? nil else { return say("這裡已經是章節的開頭") }
        chapter = id
        chapterReveal += 1
    }

    func move(_ card: UUID, to chapter: UUID) {
        let cards = pickedCards.contains(card) ? pickedCards : [card]
        withAnimation(moves) { _ = store.edit("移到章節") { $0.move(cards, before: nil, in: chapter) } }
        land(Array(cards))
    }

    // MARK: Photos and colours

    /// Behind what is selected, or at the end of the chapter in view.
    var slotAfterSelection: Slot {
        guard let last = chosenCards.last, let index = catalog.shots.firstIndex(where: { $0.card == last }) else { return Slot(chapter: chapter) }
        let next = catalog.shots.indices.contains(index + 1) ? catalog.shots[index + 1] : nil
        return Slot(before: next?.chapter == catalog.shots[index].chapter ? next?.card : nil, chapter: catalog.shots[index].chapter)
    }

    func insert(_ cards: [Project.Card], _ name: String, at slot: Slot) {
        guard !cards.isEmpty else { return }
        withAnimation(moves) {
            _ = store.edit(name) { project in
                let slot = slot.chapter.map { project.chapterIndex($0) == nil } == true ? Slot() : slot
                project.insert(cards.map { card in
                    var card = card
                    card.slot = project.brief?.slot
                    return card
                }, before: slot.before, in: slot.chapter)
            }
        }
        focus = .card(cards[0].id)
        pickedCards = cards.count > 1 ? Set(cards.map(\.id)) : []
        show(focus)
        land(cards.map(\.id))
    }

    func insertColor(_ hex: String) { insert([Project.Card(color: hex)], "插入純色片段", at: slotAfterSelection) }

    func insertPhotos(_ urls: [URL], at slot: Slot) {
        insert(urls.map { Project.Card(photo: store.photo(for: $0)) }, urls.count > 1 ? "插入 \(urls.count) 張照片" : "插入照片", at: slot)
    }

    /// Files dropped from the Finder.
    func take(files: [URL], at slot: Slot) {
        func type(_ url: URL) -> UTType? { UTType(filenameExtension: url.pathExtension) }
        let photos = files.filter { type($0)?.conforms(to: .image) ?? false }
        let songs = files.filter { type($0)?.conforms(to: .audio) ?? false }
        let folders = files.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
        let recordings = files.filter { ActivityFile.types.contains($0.pathExtension.lowercased()) }
        insertPhotos(photos, at: slot)
        if !folders.isEmpty { Task { await store.add(folders) } }
        if !recordings.isEmpty { Task { await store.addActivities(recordings) } }
        if !songs.isEmpty { offer(songs, for: slot.chapter ?? store.project.chapterOrder.first) }
        if photos.isEmpty, songs.isEmpty, folders.isEmpty, recordings.isEmpty { say("這裡可以放照片、音樂、素材資料夾或活動記錄") }
    }

    /// Opens the music editor for a chapter, or for the chosen run it belongs to. Nothing changes before it is applied.
    func offer(_ songs: [URL], for chapter: UUID?) {
        let project = store.project
        guard let chapter else { return }
        if pickedChapters.count > 1, pickedChapters.contains(chapter) {
            guard project.adjoin(pickedChapters) else { return say("只有相鄰的章節可以共用配樂") }
            sheet = .music(.chapters(project.chapterOrder.filter(pickedChapters.contains), songs: songs))
        } else if !project.showsChapters {
            sheet = .music(.chapters(project.chapterOrder, songs: songs))
        } else {
            sheet = .music(.chapters([chapter], songs: songs))
        }
    }

    func still(of card: UUID) -> Still? { catalog.film.first { $0.card == card }?.picture.still }
}

extension Project {
    var orderedChapters: [Chapter] { chapterOrder.compactMap(chapterIndex).map { chapters[$0] } }
}

/// A photo or a colour as the film shows it, in a small size.
struct StillThumbnail: View {
    let still: Still
    var width: CGFloat = 480
    var progress = 0.0
    @State private var image: CGImage?

    private struct Request: Equatable {
        let still: Still
        let width: CGFloat
    }

    var body: some View {
        Theme.raised
            .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() } }
            .clipped()
            // Length has no effect on the picture.
            .task(id: Request(still: Still(content: still.content, frames: 300), width: width)) {
                if let next = await StillThumbnails.shared.image(of: Still(content: still.content, frames: 300), width: width) { image = next }
            }
    }
}

actor StillThumbnails {
    static let shared = StillThumbnails()

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()
    private let context = CIContext(options: [.cacheIntermediates: false])

    init() { cache.totalCostLimit = 200 << 20 }

    func image(of still: Still, width: CGFloat) -> CGImage? {
        let key = "\(still.key)|\(Int(width))" as NSString
        if let entry = cache.object(forKey: key) { return entry.image }
        guard !Task.isCancelled, let painter = try? StillPainter(still) else { return nil }
        let scale = width / StillPainter.size.width
        let small = painter.image(at: still.isTitle ? 0.5 : 0).transformed(by: .init(scaleX: scale, y: scale), highQualityDownsample: true)
        guard let image = context.createCGImage(small, from: CGRect(x: 0, y: 0, width: width, height: width * 9 / 16)) else { return nil }
        cache.setObject(Entry(image), forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

// MARK: - Sidebar

/// Chapters in film order: names, counts and lengths. Cards can be dropped on them.
struct ChapterSidebar: View {
    let reviewer: Reviewer

    var body: some View {
        let store = reviewer.store, project = store.project, chapters = project.orderedChapters
        let shots = Dictionary(grouping: store.catalog.shots, by: \.chapter)
        VStack(spacing: 0) {
            HStack {
                Text("章節").font(.headline)
                Spacer()
                Button { reviewer.addChapter() } label: { Image(systemName: "plus").frame(width: 24, height: 24).contentShape(.rect) }
                    .buttonStyle(.plain)
                    .help("新章節")
                    .accessibilityLabel("新章節")
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            Divider()
            if project.showsChapters {
                List {
                    ForEach(chapters) { chapter in
                        row(chapter, shots[chapter.id] ?? [], project)
                            .listRowInsets(.init(top: 2, leading: 6, bottom: 2, trailing: 6))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    .onMove { from, to in
                        let ids = from.map { chapters[$0].id }
                        store.edit("移動章節") { $0.moveChapters(ids, to: slot(at: to, moving: ids, chapters.map(\.id), project)) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                VStack(spacing: 10) {
                    Text("還沒有分章，整部片是一段。").foregroundStyle(Theme.secondary)
                    Button("依時間與活動建議章節") {
                        if !store.suggestChapters() { reviewer.say("目前的素材看不出可以分成幾章") }
                    }
                }
                .font(.callout)
                .multilineTextAlignment(.center)
                .padding(16)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .background(Theme.panel)
    }

    /// Between two chapters of one group a chapter joins it. At the edge of a group it stays outside,
    /// unless it was a member already.
    private func slot(at index: Int, moving: [UUID], _ order: [UUID], _ project: Project) -> Project.ChapterSlot {
        let before = order[..<index].last { !moving.contains($0) }, after = order[index...].first { !moving.contains($0) }
        let own = moving.first.flatMap(project.groupIndex(ofChapter:))
        let left = before.flatMap(project.groupIndex(ofChapter:)), right = after.flatMap(project.groupIndex(ofChapter:))
        if let after, right == nil || right == left || right == own { return .before(after) }
        if let left, left == own { return .endOf(group: project.musicGroups[left].id) }
        if let right { return .beforeGroup(project.musicGroups[right].id) }
        return .end
    }

    private func row(_ chapter: Project.Chapter, _ shots: [Shot], _ project: Project) -> some View {
        let current = reviewer.currentChapter == chapter.id, over = reviewer.landing == .chapter(chapter.id)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                ChapterName(store: reviewer.store, chapter: chapter)
                HStack(spacing: 6) {
                    Text(shots.isEmpty ? "空章節" : "\(shots.count) 段 · \(RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock)").monospacedDigit()
                    if project.groupIndex(ofChapter: chapter.id) != nil { Image(systemName: "music.note") }
                    if chapter.originalOnly == true { Image(systemName: "waveform") }
                }
                .font(.caption).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal").font(.caption).foregroundStyle(Theme.secondary.opacity(0.6))
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(current ? Theme.raised : .clear, in: .rect(cornerRadius: 6))
        .overlay { if over { RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.snap, lineWidth: 2) } }
        .contentShape(.rect)
        .onTapGesture { reviewer.jump(to: chapter.id) }
        .contextMenu { ChapterMenu(reviewer: reviewer, chapter: chapter) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { reviewer.landings[.chapter(chapter.id)] = $0 }
        .onDisappear { reviewer.landings[.chapter(chapter.id)] = nil }
        .accessibilityAddTraits(current ? [.isButton, .isSelected] : .isButton)
    }
}

extension Reviewer {
    /// Where the user is working: the chapter of the selected shot, or the one chosen by name.
    var currentChapter: UUID? { chosenCards.first.flatMap { catalog.shot($0)?.chapter } ?? chapter }
}

struct ChapterMenu: View {
    let reviewer: Reviewer
    let chapter: Project.Chapter

    var body: some View {
        let store = reviewer.store, project = store.project, group = project.groupIndex(ofChapter: chapter.id).map { project.musicGroups[$0] }
        if let group {
            Button("配樂與節奏…") { reviewer.sheet = .music(.group(group.id)) }
            Button("離開配樂群組") {
                store.edit("離開配樂群組") { $0.moveChapters([chapter.id], to: outside(group, project)) }
            }
        } else {
            Button("加入配樂…") { reviewer.sheet = .music(.chapters([chapter.id], songs: [])) }
        }
        Toggle("僅原音", isOn: Binding(get: { chapter.originalOnly == true }, set: { on in
            store.edit("僅原音") { project in
                guard let index = project.chapterIndex(chapter.id) else { return }
                project.chapters[index].originalOnly = on ? true : nil
            }
        }))
        Toggle("在開頭顯示章節標題", isOn: Binding(get: { chapter.titleCard != nil }, set: { on in
            store.edit("章節標題") { project in
                guard let index = project.chapterIndex(chapter.id) else { return }
                project.chapters[index].titleCard = on ? .init(detail: store.titleDetail(of: chapter.id), font: project.captionFont ?? .sans) : nil
            }
        }))
        if LocalModel.state == .ready { Button("建議名稱…") { reviewer.sheet = .names(chapter.id) }.disabled(chapter.cards.isEmpty) }
        if project.chapters.count > 1 {
            let chosen = reviewer.pickedChapters.contains(chapter.id) ? reviewer.pickedChapters : [chapter.id]
            Button(chosen.count > 1 ? "把 \(chosen.count) 章拆成新專案…" : "拆成新專案…") { reviewer.sheet = .divide(chosen) }
        }
        Divider()
        Button("在前面加入章節") { reviewer.addChapter(at: .before(chapter.id)) }
        if project.chapterOrder.first != chapter.id {
            Button("併入前一章") { store.edit("合併章節") { $0.joinChapterToPrevious(chapter.id) } }
        }
        Button(chapter.cards.isEmpty ? "刪除空章節" : "取消這個章節，片段併入相鄰章節") { store.edit("移除章節") { $0.removeChapter(chapter.id) } }
            .disabled(project.chapters.count < 2)
    }

    /// Behind the group, so the rest keeps its order.
    private func outside(_ group: Project.MusicGroup, _ project: Project) -> Project.ChapterSlot {
        guard let index = project.arrangement.firstIndex(of: .group(group.id)), project.arrangement.indices.contains(index + 1) else { return .end }
        return switch project.arrangement[index + 1] {
        case .chapter(let id): .before(id)
        case .group(let id): .beforeGroup(id)
        }
    }
}

extension ProjectStore {
    /// The date of a chapter's first shot, for its title.
    func titleDetail(of chapter: UUID) -> String? {
        let first = catalog.shots.first { $0.chapter == chapter && !$0.isStill }.flatMap { catalog.clip(ofCard: $0.card) }
        return (first?.context?.time ?? project.chapterIndex(chapter).flatMap { project.chapters[$0].start }).map(clock.date)
    }
}

// MARK: - Transitions

extension Project.Transition {
    var name: String {
        let seconds = String(format: "%.1f 秒", Double(frames) / 60)
        return kind == .dissolve ? "交叉淡化 \(seconds)" : "淡出至黑 \(seconds)"
    }
}

/// Something happened between two shots that a hard cut does not tell.
struct TransitionHint: Equatable {
    let text: String

    init?(from: UUID, to: UUID, in catalog: Catalog) {
        guard let a = catalog.clip(ofCard: from)?.context, let b = catalog.clip(ofCard: to)?.context else { return nil }
        let gap = b.time.timeIntervalSince(a.time)
        guard gap > 1800 else { return nil }
        let away = a.place.flatMap { from in b.place.map { from.distance(to: $0) } }
        if b.day > a.day {
            text = "到了隔天，可以淡出至黑或換一段配樂。"
        } else if let away, away > 5000 {
            text = "中間移動了 \(ClipContext.kilometres(away)) 公里，可以用交叉淡化或淡出至黑。"
        } else {
            let minutes = Int(gap / 60)
            text = "中間停了\(minutes < 120 ? " \(minutes) 分鐘" : " \(minutes / 60) 小時")，可以用淡出至黑或換一段配樂。"
        }
    }
}

struct TransitionPicker: View {
    let reviewer: Reviewer
    let cards: [UUID]

    private enum Choice: Hashable { case cut, dissolve, black, mixed }

    var body: some View {
        let catalog = reviewer.store.catalog
        let all = Set(cards.map { catalog.card($0)?.transition })
        let one = all.count == 1 ? all.first! : nil
        let first = cards.count == 1 && catalog.shots.first?.card == cards[0]
        let choice: Choice = all.count > 1 ? .mixed : one.map { $0.kind == .dissolve ? .dissolve : .black } ?? .cut
        VStack(alignment: .leading, spacing: 8) {
            Picker(first ? "片頭" : "進入方式", selection: Binding(get: { choice }, set: { set($0, one?.frames ?? 30) })) {
                if choice == .mixed { Text("—").tag(Choice.mixed) }
                Text(first ? "直接開始" : "硬切").tag(Choice.cut)
                if !first { Text("交叉淡化").tag(Choice.dissolve) }
                Text(first ? "淡入" : "淡出至黑").tag(Choice.black)
            }
            if let one {
                HStack {
                    Slider(value: Binding(get: { Double(one.frames) }, set: { set(choice, Int64(($0 / 6).rounded()) * 6) }),
                           in: 18...Double(Still.handle * 2))
                        .accessibilityLabel("轉場長度")
                    Text(String(format: "%.1f 秒", Double(one.frames) / 60)).monospacedDigit().frame(width: 48, alignment: .trailing)
                }
                if one.kind == .dissolve, let problem = problem(one.frames) {
                    HStack {
                        Label(problem.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Spacer()
                        if problem.longest >= 18 { Button("縮短") { set(.dissolve, problem.longest) } }
                        Button("改硬切") { set(.cut, 0) }
                    }
                    .font(.caption).controlSize(.small)
                }
            }
        }
    }

    /// A dissolve needs picture on both sides beyond the cut. Without enough of it the film cuts hard.
    private func problem(_ frames: Int64) -> (text: String, longest: Int64)? {
        let shots = reviewer.store.catalog.shots
        let rooms = cards.compactMap { card -> Int64? in
            guard let index = shots.firstIndex(where: { $0.card == card }), index > 0 else { return nil }
            let before = shots[index - 1], after = shots[index]
            let out = before.isStill ? Still.handle : before.trim.capacity - before.trim.startFrame - before.trim.frameCount
            let into = after.isStill ? Still.handle : after.trim.startFrame
            return 2 * min(out, into, before.frames / 2, after.frames / 2)
        }
        guard let least = rooms.min(), least < frames else { return nil }
        return ("前後畫面不夠 \(String(format: "%.1f", Double(frames) / 60)) 秒，會改成硬切", least / 6 * 6)
    }

    private func set(_ choice: Choice, _ frames: Int64) {
        guard choice != .mixed else { return }
        reviewer.change(cards, "轉場", gesture: "transition") { card in
            card.transition = choice == .cut ? nil : .init(kind: choice == .dissolve ? .dissolve : .black, frames: max(18, frames))
        }
    }
}

extension Reviewer {
    /// Changes only what `change` touches on every chosen card. The same `gesture` stays one undo step.
    func change(_ cards: [UUID], _ name: String, gesture: String? = nil, _ change: (inout Project.Card) -> Void) {
        let chosen = Set(cards)
        store.edit(name, gesture: gesture.map { "\($0) \(cards.map(\.uuidString).joined())" }) { project in
            for index in project.cards.indices where chosen.contains(project.cards[index].id) { change(&project.cards[index]) }
        }
    }
}
