import SwiftUI
import UniformTypeIdentifiers

/// The storyboard shared by picking, arranging and refining.
struct BoardStrip: View {
    static let bars: CGFloat = 84

    let reviewer: Reviewer
    @Binding var folded: Bool
    @AppStorage("boardCardWidth") private var cardWidth = 116.0
    @State private var position = ScrollPosition()
    /// The view follows the playing shot until the user scrolls away.
    @State private var following = true
    @State private var restoring: Project.Chapter?
    /// All dashed places of the music that is left, instead of the first few.
    @State private var allPlaces = false
    @State private var shortOnly = false

    private var store: ProjectStore { reviewer.store }

    var body: some View {
        let shots = store.catalog.shots
        VStack(spacing: 0) {
            header(shots)
            MusicStrip(reviewer: reviewer).frame(height: 44)
            if !folded { cards(shots) }
        }
        .background(Theme.panel)
    }

    private func header(_ shots: [Shot]) -> some View {
        let short = shots.filter { $0.status == .short }, waiting = shots.filter { shot in
            store.catalog.card(shot.card)?.needsAlign == true && shot.status != .short
        }
        let total = RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +))
        return HStack(spacing: 12) {
            Text("故事板").font(.headline)
            Text("\(shots.count) 段 · \(total.clock)").monospacedDigit().foregroundStyle(Theme.secondary)
            if reviewer.pickedCards.count > 1 { Text("已選 \(reviewer.pickedCards.count) 段").monospacedDigit() }
            if !short.isEmpty {
                HStack(spacing: 2) {
                    Button { shortOnly.toggle() } label: {
                        Label("待調整 \(short.count)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    .help(shortOnly ? "顯示全部" : "淡化其他片段")
                    Button("上一個待調整", systemImage: "chevron.left") { step(short, -1) }
                    Button("下一個待調整", systemImage: "chevron.right") { step(short, 1) }
                }
                .labelStyle(StepLabels())
                .buttonStyle(.plain)
            }
            if !waiting.isEmpty { Text("待對拍 \(waiting.count)").foregroundStyle(Theme.secondary) }
            Spacer(minLength: 0)
            if reviewer.film.playing, !following {
                Button("返回播放位置", systemImage: "scope") { following = true }
            }
            restoreButton
            AddMenu(reviewer: reviewer)
            musicButton
            Slider(value: $cardWidth, in: 80...240).frame(width: 90).accessibilityLabel("卡片大小")
            Button { folded.toggle() } label: {
                Image(systemName: folded ? "chevron.up" : "chevron.down").frame(width: 24, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folded ? "展開故事板" : "收合故事板")
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .onChange(of: short.isEmpty) { if short.isEmpty { shortOnly = false } }
    }

    private func step(_ shots: [Shot], _ direction: Int) {
        let all = store.catalog.shots
        let now = reviewer.chosenCards.first.flatMap { card in all.firstIndex { $0.card == card } } ?? (direction > 0 ? -1 : all.count)
        let places = shots.compactMap { shot in all.firstIndex { $0.card == shot.card } }
        guard let next = direction > 0 ? places.first(where: { $0 > now }) ?? places.first : places.last(where: { $0 < now }) ?? places.last
        else { return }
        reviewer.select(.card(all[next].card))
    }

    @ViewBuilder private var restoreButton: some View {
        let changed = reviewer.outOfShootingOrder
        let dialog = Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })
        Group {
            if changed.count == 1 {
                Button("恢復拍攝順序", systemImage: "arrow.up.arrow.down") { restoring = changed[0].chapter }
            } else if changed.count > 1 {
                Menu("恢復拍攝順序") {
                    ForEach(changed, id: \.chapter.id) { item in
                        Button("\(item.chapter.title ?? "未命名章節")　\(item.count) 段") { restoring = item.chapter }
                    }
                }
                .fixedSize()
            }
        }
        .confirmationDialog("依拍攝時間重新排列？", isPresented: dialog, presenting: restoring) { chapter in
            Button("重新排列") { reviewer.restoreShootingOrder(of: chapter.id) }
            Button("取消", role: .cancel) {}
        } message: { chapter in
            let count = changed.first { $0.chapter.id == chapter.id }?.count ?? 0
            Text("\(chapter.title.map { "「\($0)」的 " } ?? "")\(count) 段會換位置，手動排好的順序會改掉。之後留用的片段也會依拍攝時間插入。可以用 ⌘Z 復原。")
        }
    }

    /// The music of what is selected, or a way to add some.
    @ViewBuilder private var musicButton: some View {
        let project = store.project
        let group = reviewer.chosenCards.first.flatMap(project.group(ofCard:)) ?? project.musicGroups.first
        Button {
            reviewer.sheet = .music(group.map { .group($0.id) } ?? .chapters(project.chapterOrder, songs: []))
        } label: {
            Label(group?.name ?? "加入配樂", systemImage: "music.note").lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: 200)
    }

    // MARK: Layout

    /// Without a tempo there is no usual length, so all cards of that chapter are one size.
    private func chapters(_ shots: [Shot]) -> [BoardLayout.Chapter] {
        let project = store.project
        let own = Dictionary(grouping: shots, by: \.chapter)
        return project.chapterOrder.map { id in
            let group = project.groupIndex(ofChapter: id).map { project.musicGroups[$0] }
            let usual = group?.pace.map { Double($0.slot) * BeatGrid($0).period }
            let list = own[id] ?? []
            var chapter = BoardLayout.Chapter(id: id, widths: list.map { shot in
                usual.map { (cardWidth * Double(BoardLayout.stretch(Double(shot.frames) / $0))).rounded() } ?? cardWidth
            })
            chapter.folded = project.showsChapters && reviewer.foldedChapters.contains(id)
            if let group, group.chapters.last == id {
                let count = Room(group, shots: shots.filter { $0.group == group.id })?.places ?? 0
                chapter.places = allPlaces ? min(count, 60) : min(count, 3)
            }
            return chapter
        }
    }

    /// One row of the scrolling content: a title, some cards, or an empty chapter.
    private struct Line: Identifiable {
        enum Kind { case title, cards(Range<Int>), empty, places([CGRect]) }
        let id: String
        let block: Int
        let kind: Kind
        let y: CGFloat
        let height: CGFloat
    }

    private func lines(_ layout: BoardLayout) -> [Line] {
        layout.blocks.enumerated().flatMap { index, block -> [Line] in
            var lines: [Line] = []
            if let title = block.title { lines.append(Line(id: "\(index)t", block: index, kind: .title, y: title.minY, height: title.height)) }
            if let empty = block.empty { lines.append(Line(id: "\(index)e", block: index, kind: .empty, y: empty.minY, height: empty.height)) }
            for row in block.rows {
                let cards = layout.rows[row]
                lines.append(Line(id: "\(index)r\(row)", block: index, kind: .cards(cards), y: layout.frames[cards.lowerBound].minY, height: layout.cardHeight))
            }
            return lines
        }
    }

    private func cards(_ shots: [Shot]) -> some View {
        GeometryReader { geometry in
            let project = store.project
            let layout = BoardLayout(chapters: chapters(shots), titled: project.showsChapters,
                                     cardHeight: (cardWidth * 9 / 16).rounded(), width: geometry.size.width)
            let lines = lines(layout)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        let before = index > 0 ? lines[index - 1].y + lines[index - 1].height : 0
                        content(line, layout, shots).padding(.top, max(0, line.y - before))
                    }
                }
                .frame(maxWidth: .infinity, minHeight: max(geometry.size.height, layout.height), alignment: .topLeading)
                .overlay(alignment: .topLeading) { places(layout) }
                .contentShape(.rect)
                .overlay(alignment: .topLeading) { DragMarks(reviewer: reviewer) }
                .onTapGesture { reviewer.deselect() }
                .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                    .onChanged { reviewer.dragOnBoard(from: $0.startLocation, to: $0.location, modifiers: NSEvent.sentModifiers) }
                    .onEnded { _ in reviewer.endBoardDrag() })
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { reviewer.boardDidScroll(to: $1) }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting, reviewer.film.playing { following = false }
            }
            .overlay {
                if shots.isEmpty, !project.showsChapters {
                    Text("按 V 留用，或把素材拖到這裡").foregroundStyle(Theme.secondary).allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], delegate: BoardDrop(reviewer: reviewer, origin: geometry.frame(in: .global).origin))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { reviewer.board.viewport = $0 }
            .onDisappear { reviewer.board = BoardPlace() }
            .onChange(of: layout, initial: true) { old, new in
                reviewer.board.layout = new
                // Other sizes wrap the rows elsewhere. The shot being worked on stays in view.
                if old.cardHeight != new.cardHeight || old.rows != new.rows { reveal(reviewer.chosenCards.first) }
            }
            .onChange(of: reviewer.focus) { if case .card(let id) = reviewer.focus { reveal(id) } }
            .onChange(of: reviewer.reveal) { if case .card(let id) = reviewer.focus { reveal(id) } }
            .onChange(of: reviewer.landed) { reveal(shots.first { reviewer.landed.contains($0.card) }?.card) }
            .onChange(of: shots.map(\.card)) { old, new in
                let known = Set(old)
                reveal(new.first { !known.contains($0) })
            }
            .onChange(of: reviewer.chapterReveal) {
                guard let block = reviewer.board.layout.blocks.first(where: { $0.id == reviewer.chapter }) else { return }
                position.scrollTo(y: max(0, (block.title?.minY ?? 0) - BoardLayout.top))
            }
            .onChange(of: reviewer.film.current) { if following { reveal(reviewer.film.current) } }
            .onChange(of: following) { if following { reveal(reviewer.film.current) } }
            .onChange(of: reviewer.film.playing) { if reviewer.film.playing { following = true } }
            .task(id: reviewer.boardScroll != 0) { await scrollWhileDragging() }
        }
    }

    @ViewBuilder private func content(_ line: Line, _ layout: BoardLayout, _ shots: [Shot]) -> some View {
        let block = layout.blocks[line.block]
        switch line.kind {
        case .title:
            ChapterTitle(reviewer: reviewer, id: block.id ?? UUID(), shots: Array(shots[block.cards]))
                .padding(.horizontal, BoardLayout.margin)
                .frame(height: line.height)
        case .empty:
            Text("空章節，把片段拖進來")
                .font(.caption).foregroundStyle(Theme.secondary)
                .frame(width: block.empty?.width, height: line.height)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.secondary.opacity(0.35), style: .init(lineWidth: 1, dash: [4, 4])) }
                .padding(.leading, BoardLayout.margin)
        case .cards(let row):
            HStack(spacing: BoardLayout.gap) {
                ForEach(row.map { (index: $0, shot: shots[$0]) }, id: \.shot.card) { index, shot in
                    BoardCard(reviewer: reviewer, shot: shot, position: index + 1)
                        .frame(width: layout.frames[index].width, height: layout.cardHeight)
                        .opacity(shortOnly && shot.status != .short ? 0.3 : 1)
                        .overlay(alignment: .leading) { Joint(reviewer: reviewer, shots: shots, index: index).offset(x: -BoardLayout.gap / 2 - 8) }
                }
            }
            .padding(.leading, BoardLayout.margin)
        case .places: EmptyView()
        }
    }

    /// Where more pictures would fit under the music that is left.
    private func places(_ layout: BoardLayout) -> some View {
        let project = store.project
        return ZStack(alignment: .topLeading) {
            ForEach(Array(layout.blocks.enumerated()), id: \.offset) { _, block in
                if let first = block.places.first, let group = block.id.flatMap({ project.groupIndex(ofChapter: $0) }).map({ project.musicGroups[$0] }),
                   let room = Room(group, shots: store.catalog.shots.filter { $0.group == group.id }) {
                    ForEach(Array(block.places.enumerated()), id: \.offset) { index, frame in
                        EmptyPlace(store: store, group: group, from: room.used + index * room.slot, length: room.slot)
                            .frame(width: frame.width, height: frame.height)
                            .overlay {
                                if index == block.places.count - 1, room.places > block.places.count || allPlaces {
                                    Button(allPlaces ? "收合" : "還有 \(TimeInterval(room.left - (index + 1) * room.slot) / 1000, format: .clockShort)") { allPlaces.toggle() }
                                        .controlSize(.mini)
                                }
                            }
                            .offset(x: frame.minX, y: frame.minY)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("配樂還剩 \(room.left / 1000) 秒，第一格在 \(Int(first.minX))")
                }
            }
        }
    }

    private func reveal(_ card: UUID?) {
        let board = reviewer.board
        // The new layout may not have been measured yet, so look the card up when it has.
        guard let card, reviewer.carry == nil, reviewer.marquee == nil, board.viewport.height > 0,
              let index = store.catalog.shots.firstIndex(where: { $0.card == card }),
              board.layout.frames.indices.contains(index) else { return }
        let frame = board.layout.frames[index], height = board.viewport.height
        if frame.minY - BoardLayout.top < board.scrolled {
            position.scrollTo(y: max(0, frame.minY - BoardLayout.top))
        } else if frame.maxY + BoardLayout.top > board.scrolled + height {
            position.scrollTo(y: frame.maxY + BoardLayout.margin - height)
        }
    }

    private func scrollWhileDragging() async {
        while reviewer.boardScroll != 0, !Task.isCancelled {
            let board = reviewer.board
            let last = max(0, board.layout.height - board.viewport.height)
            let next = min(max(board.scrolled + reviewer.boardScroll * 14, 0), last)
            if next != board.scrolled { position.scrollTo(y: next) }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}

/// Music that is left after the pictures of a group, in milliseconds.
struct Room {
    let used: Int
    let left: Int
    let slot: Int
    var places: Int { left / slot }

    /// Only for one song with an end, cut to its beats. Lists count in seconds and have no places.
    init?(_ group: Project.MusicGroup, shots: [Shot]) {
        guard let pace = group.pace, group.tracks.count == 1, let length = group.musicLength else { return nil }
        used = Int(shots.map(\.frames).reduce(0, +) * 1000 / 60)
        left = length - used
        slot = max(1, Int(Double(pace.slot) * 60_000 / pace.tempo))
        guard left >= slot / 2 else { return nil }
    }
}

private struct StepLabels: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            // Only the count is worth reading.
            configuration.title.lineLimit(1).fixedSize().frame(maxWidth: 80)
        }
    }
}

/// What can stand between two shots besides clips.
struct AddMenu: View {
    let reviewer: Reviewer

    var body: some View {
        Menu {
            Button("插入照片…", systemImage: "photo") { reviewer.sheet = .photos(reviewer.slotAfterSelection) }
            Divider()
            Button("黑色片段") { reviewer.insertColor("000000") }
            Button("白色片段") { reviewer.insertColor("ffffff") }
            Button("自訂顏色片段") { reviewer.insertColor("23435c") }
            Divider()
            Button("新章節", systemImage: "list.bullet.indent") { reviewer.addChapter() }
        } label: { Label("插入", systemImage: "plus") }
            .menuStyle(.button).fixedSize()
            .help("插在選取的片段後面")
    }
}

private struct ChapterTitle: View {
    let reviewer: Reviewer
    let id: UUID
    let shots: [Shot]

    var body: some View {
        let project = reviewer.store.project
        if let index = project.chapterIndex(id) {
            let chapter = project.chapters[index], folded = reviewer.foldedChapters.contains(id)
            HStack(spacing: 8) {
                Button { reviewer.fold(id) } label: {
                    Image(systemName: folded ? "chevron.right" : "chevron.down").font(.caption).frame(width: 16, height: 20).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(folded ? "展開章節" : "收合章節")
                ChapterName(store: reviewer.store, chapter: chapter).font(.callout.weight(.medium))
                Text("\(shots.count) 段 · \(RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).clock)")
                    .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
                if chapter.originalOnly == true { Label("僅原音", systemImage: "waveform").font(.caption).foregroundStyle(Theme.secondary) }
                if chapter.titleCard != nil { Image(systemName: "textformat").font(.caption).foregroundStyle(Theme.secondary).help("有章節標題") }
                Rectangle().fill(Theme.raised).frame(height: 1)
                if let group = project.groupIndex(ofChapter: id).map({ project.musicGroups[$0] }), group.chapters.first == id {
                    Label(group.name, systemImage: "music.note").font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            .contentShape(.rect)
            .contextMenu { ChapterMenu(reviewer: reviewer, chapter: chapter) }
        }
    }
}

/// The name of a chapter, changed in place with a double click.
struct ChapterName: View {
    let store: ProjectStore
    let chapter: Project.Chapter
    @State private var draft: String?
    @FocusState private var typing: Bool

    var body: some View {
        if let draft {
            TextField("章節名稱", text: Binding(get: { draft }, set: { self.draft = $0 }))
                .textFieldStyle(.plain)
                .frame(maxWidth: 200)
                .padding(.horizontal, 4).background(Theme.raised, in: .rect(cornerRadius: 4))
                .focused($typing)
                .onAppear { typing = true }
                .onSubmit(commit)
                .onExitCommand { self.draft = nil }
                .onChange(of: typing) { if !typing { commit() } }
        } else {
            Text(chapter.title ?? "未命名章節")
                .foregroundStyle(chapter.title == nil ? Theme.secondary : Theme.text)
                .lineLimit(1).truncationMode(.tail)
                .onTapGesture(count: 2) { draft = chapter.title ?? "" }
                .help("點兩下改名")
                .accessibilityAction(named: "改名") { draft = chapter.title ?? "" }
        }
    }

    private func commit() {
        guard let draft else { return }
        self.draft = nil
        guard draft != chapter.title ?? "" else { return }
        store.edit("章節改名") { $0.renameChapter(chapter.id, to: draft) }
    }
}

/// The way from one shot to the next, shown between their cards when there is something to tell.
private struct Joint: View {
    let reviewer: Reviewer
    let shots: [Shot]
    let index: Int
    @State private var open = false

    var body: some View {
        let store = reviewer.store, shot = shots[index]
        let transition = store.catalog.card(shot.card)?.transition
        let hint = transition == nil && index > 0 ? TransitionHint(from: shots[index - 1].card, to: shot.card, in: store.catalog) : nil
        if transition != nil || (hint != nil && reviewer.workspace == .board) {
            Button { open.toggle() } label: {
                Image(systemName: transition.map { $0.kind == .dissolve ? "circle.lefthalf.filled" : "square.lefthalf.filled" } ?? "lightbulb")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(transition == nil ? Theme.maybe : Theme.workspace)
                    .frame(width: 16, height: 16)
                    .background(transition == nil ? Theme.raised : Theme.highlight, in: .circle)
            }
            .buttonStyle(.plain)
            .help(transition?.name ?? hint?.text ?? "")
            .accessibilityLabel(transition?.name ?? hint?.text ?? "")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    if let hint { Text(hint.text) }
                    TransitionPicker(reviewer: reviewer, cards: [shot.card])
                }
                .padding(14).frame(width: 260)
            }
        }
    }
}

/// Finder files over the storyboard: photos go between shots, music starts the music editor.
private struct BoardDrop: DropDelegate {
    let reviewer: Reviewer
    let origin: CGPoint

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let point = CGPoint(x: origin.x + info.location.x, y: origin.y + info.location.y)
        let next = reviewer.board.layout.insertion(at: reviewer.board.content(at: point))
        if next != reviewer.insertion { reviewer.insertion = next }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) { reviewer.insertion = nil }

    func performDrop(info: DropInfo) -> Bool {
        let place = reviewer.insertion
        reviewer.insertion = nil
        let shots = reviewer.store.catalog.shots
        let slot = Reviewer.Slot(before: place.flatMap { !$0.isLast && shots.indices.contains($0.index) ? shots[$0.index].card : nil },
                                 chapter: place?.chapter)
        Task { reviewer.take(files: await info.fileURLs(), at: slot) }
        return true
    }
}

extension DropInfo {
    @MainActor func fileURLs() async -> [URL] {
        var urls: [URL] = []
        for provider in itemProviders(for: [.fileURL]) {
            let data: Data? = await withCheckedContinuation { done in
                _ = provider.loadDataRepresentation(for: .fileURL) { data, _ in done.resume(returning: data) }
            }
            if let url = data.flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) { urls.append(url) }
        }
        return urls
    }
}

/// The insertion line and the selection frame, apart from the cards so moving them redraws nothing else.
private struct DragMarks: View {
    let reviewer: Reviewer

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let line = reviewer.insertion?.line {
                Capsule().fill(Theme.snap).frame(width: line.width, height: line.height)
                    .offset(x: line.minX, y: line.minY)
                    .shadow(color: .black, radius: 2)
            }
            if let marquee = reviewer.marquee {
                Rectangle().fill(Theme.highlight.opacity(0.12))
                    .overlay { Rectangle().strokeBorder(Theme.highlight.opacity(0.7), lineWidth: 1) }
                    .frame(width: marquee.width, height: marquee.height)
                    .offset(x: marquee.minX, y: marquee.minY)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Follows the pointer while something is dragged to the storyboard.
struct CarryGhost: View {
    let reviewer: Reviewer

    var body: some View {
        GeometryReader { geometry in
            if let carry = reviewer.carry {
                let origin = geometry.frame(in: .global).origin
                let landing = reviewer.insertion != nil || reviewer.landing != nil
                Label(name(carry), systemImage: landing ? "plus.rectangle.on.rectangle" : "nosign")
                    .font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Theme.raised.opacity(0.95), in: .rect(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.highlight.opacity(landing ? 0.8 : 0.2)) }
                    .foregroundStyle(landing ? Theme.text : Theme.secondary)
                    .fixedSize()
                    .offset(x: reviewer.carryPoint.x - origin.x + 14, y: reviewer.carryPoint.y - origin.y - 34)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func name(_ carry: Reviewer.Carry) -> String {
        let catalog = reviewer.store.catalog
        switch carry {
        case .cards(let cards):
            guard cards.count == 1, let card = cards.first else { return "\(cards.count) 段" }
            return catalog.name(ofCard: card)
        case .clips(let clips):
            return clips.count == 1 ? "留用 #\(catalog.clip(clips[0])?.number ?? "")" : "留用 \(clips.count) 段"
        case .range: return "留用選段"
        }
    }
}

private struct BoardCard: View {
    let reviewer: Reviewer
    let shot: Shot
    let position: Int

    private var target: Reviewer.Target { .card(shot.card) }
    private var isCarried: Bool { if case .cards(let cards) = reviewer.carry { cards.contains(shot.card) } else { false } }

    var body: some View {
        let clip = reviewer.store.catalog.clip(ofCard: shot.card)
        let chosen = reviewer.focus == target || reviewer.pickedCards.contains(shot.card)
        let hovered = reviewer.hover == target, landed = reviewer.landed.contains(shot.card)
        GeometryReader { geometry in
            Group {
                if shot.isStill {
                    if let still = reviewer.still(of: shot.card) { StillThumbnail(still: still) }
                    else { Theme.raised.overlay { Image(systemName: "photo.badge.exclamationmark").foregroundStyle(Theme.secondary) } }
                } else if let file = clip?.file {
                    Thumbnail(file: file, time: shot.trim.sourceRange.start, range: shot.trim.sourceRange)
                } else {
                    Theme.raised.overlay { Image(systemName: "questionmark.video").foregroundStyle(Theme.secondary) }
                }
            }
            .overlay { if hovered { SkimOverlay(reviewer: reviewer, film: false) } }
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): reviewer.skim(target, at: min(max(point.x / max(geometry.size.width, 1), 0), 1))
                case .ended: reviewer.endSkim(target)
                }
            }
        }
        .overlay(alignment: .topLeading) { badge("\(position)", Theme.text) }
        .overlay(alignment: .bottomTrailing) { lengthBadge }
        .overlay(alignment: .topTrailing) { soundBadge }
        .overlay(alignment: .bottom) { if reviewer.film.current == shot.card { FilmProgress(film: reviewer.film, card: shot.card) } }
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(landed ? Theme.keep : chosen ? Theme.highlight : hovered ? Theme.highlight.opacity(0.4) : .clear,
                              lineWidth: landed ? 3 : 2)
                .allowsHitTesting(false)
        }
        .opacity(isCarried ? 0.35 : 1)
        .onTapGesture(count: 2) { if !shot.isStill { reviewer.perform { reviewer.refine(shot.card) } } }
        .simultaneousGesture(TapGesture().onEnded { reviewer.select(target, modifiers: NSEvent.sentModifiers) })
        .contextMenu { menu }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("故事板第 \(position) 段，\(clip?.title ?? reviewer.store.catalog.name(ofCard: shot.card))，\(length)")
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { reviewer.select(target) }
        .accessibilityAction(named: "精修") { reviewer.refine(shot.card) }
    }

    @ViewBuilder private var menu: some View {
        let count = reviewer.pickedCards.contains(shot.card) ? reviewer.pickedCards.count : 1
        if count == 1, shot.isStill {
            Button("試看接縫　⇧Space") {
                reviewer.select(target)
                reviewer.playSeam()
            }
        } else if count == 1 {
            Button("精修取用範圍　E") { reviewer.perform { reviewer.refine(shot.card) } }
            Button("試看接縫　⇧Space") {
                reviewer.select(target)
                reviewer.playSeam()
            }
            Button("顯示來源素材") { reviewer.revealSource(of: shot.card) }
        } else {
            Text("已選 \(count) 段")
        }
        if reviewer.framing == nil {
            Divider()
            Button("從這裡開始新章節") { reviewer.splitChapter(before: shot.card) }
            Menu("移到章節") {
                ForEach(reviewer.store.project.orderedChapters) { chapter in
                    Button(chapter.title ?? "未命名章節") { reviewer.move(shot.card, to: chapter.id) }
                }
            }
            Button("在後面插入照片…") {
                reviewer.select(target)
                reviewer.sheet = .photos(reviewer.slotAfterSelection)
            }
            Divider()
        }
        if reviewer.framing == nil, shot.isStill {
            Button("移除") { reviewer.perform { reviewer.review(.reject, target) } }
        } else if reviewer.framing == nil {
            Button("移回未審") { reviewer.perform { reviewer.review(.unreviewed, target) } }
            Button("改為備用") { reviewer.perform { reviewer.review(.maybe, target) } }
            Button("排除") { reviewer.perform { reviewer.review(.reject, target) } }
        }
    }

    private var length: String {
        let seconds = String(format: "%.1fs", Double(shot.frames) / 60)
        return switch shot.status {
        case .aligned(let beats): "\(beats) 拍"
        case .seconds, .free, .short: seconds
        }
    }

    @ViewBuilder private var soundBadge: some View {
        let card = reviewer.store.catalog.card(shot.card)
        if let sound = card?.sound { badge("", Theme.text, symbol: sound == .originalOnly ? "waveform" : "wind") }
        else if card?.muted == true, !shot.isStill { badge(card?.quieted == true ? "自動" : "", Theme.secondary, symbol: "speaker.slash") }
    }

    @ViewBuilder private var lengthBadge: some View {
        switch shot.status {
        case .short: badge("⚠ " + length, .orange)
        case .free: badge(length, Theme.free, symbol: "lock.open")
        case .aligned, .seconds: badge(length, Theme.text)
        }
    }

    private func badge(_ text: String, _ color: Color, symbol: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            if !text.isEmpty { Text(text).monospacedDigit() }
        }
        .font(.caption2)
        .foregroundStyle(color)
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(.black.opacity(0.65), in: .rect(cornerRadius: 4))
        .padding(4)
        .allowsHitTesting(false)
    }
}

/// Reads the moving frame alone, so playing redraws one card.
private struct FilmProgress: View {
    let film: Film
    let card: UUID

    var body: some View {
        GeometryReader { geometry in
            if let range = film.range(of: card) {
                let part = Double(film.playback.frame - range.lowerBound) / Double(max(1, range.count - 1))
                Rectangle().fill(Theme.playhead).frame(width: geometry.size.width * min(max(part, 0), 1))
            }
        }
        .frame(height: 3)
        .allowsHitTesting(false)
    }
}
