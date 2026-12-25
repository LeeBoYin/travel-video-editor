import SwiftUI

/// The storyboard shared by picking, arranging and refining.
struct BoardStrip: View {
    let reviewer: Reviewer
    @Binding var folded: Bool
    let editMusic: () -> Void
    @AppStorage("boardCardWidth") private var cardWidth = 116.0
    @State private var position = ScrollPosition()
    /// The view follows the playing shot until the user scrolls away.
    @State private var following = true
    @State private var restoring = false

    var body: some View {
        let shots = reviewer.store.catalog.shots
        VStack(spacing: 0) {
            header(shots)
            if !folded { cards(shots) }
        }
        .background(Theme.panel)
    }

    private func header(_ shots: [Shot]) -> some View {
        let short = shots.filter { $0.status == .short }.count
        let total = RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +))
        let song = reviewer.store.project.song?.name
        return HStack(spacing: 12) {
            Text("故事板").font(.headline)
            Text("\(shots.count) 段 · \(total.clock)").monospacedDigit().foregroundStyle(Theme.secondary)
            if reviewer.pickedCards.count > 1 { Text("已選 \(reviewer.pickedCards.count) 段").monospacedDigit() }
            if short > 0 {
                Label("待調整 \(short)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            if reviewer.film.playing, !following {
                Button("返回播放位置", systemImage: "scope") { following = true }
            }
            if reviewer.store.project.chapters[0].order == .manual, reviewer.outOfShootingOrder > 0 {
                Button("恢復拍攝順序", systemImage: "arrow.up.arrow.down") { restoring = true }
                    .confirmationDialog("依拍攝時間重新排列？", isPresented: $restoring) {
                        Button("重新排列") { reviewer.restoreShootingOrder() }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("\(reviewer.outOfShootingOrder) 段會換位置，手動排好的順序會改掉。之後留用的片段也會依拍攝時間插入。可以用 ⌘Z 復原。")
                    }
            }
            Button(action: editMusic) {
                Label(song ?? (reviewer.store.project.rhythm.map { "\(Int($0.tempo.rounded())) BPM" } ?? "加入配樂"),
                      systemImage: "music.note").lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: 220)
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
    }

    /// Without a tempo there is no usual length, so all cards are one size.
    private func widths(_ shots: [Shot]) -> [CGFloat] {
        guard let rhythm = reviewer.store.project.rhythm else { return shots.map { _ in CGFloat(cardWidth) } }
        let usual = Double(rhythm.slot) * BeatGrid(rhythm).period
        return shots.map { shot in
            (cardWidth * Double(BoardLayout.stretch(Double(shot.frames) / usual))).rounded()
        }
    }

    private func cards(_ shots: [Shot]) -> some View {
        GeometryReader { geometry in
            let layout = BoardLayout(widths: widths(shots), cardHeight: (cardWidth * 9 / 16).rounded(), width: geometry.size.width)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BoardLayout.gap) {
                    ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: BoardLayout.gap) {
                            ForEach(row.map { (index: $0, shot: shots[$0]) }, id: \.shot.card) { index, shot in
                                BoardCard(reviewer: reviewer, shot: shot, position: index + 1)
                                    .frame(width: layout.frames[index].width, height: layout.cardHeight)
                            }
                        }
                    }
                }
                .padding(.horizontal, BoardLayout.margin)
                .padding(.top, BoardLayout.top).padding(.bottom, BoardLayout.margin)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                .contentShape(.rect)
                .overlay(alignment: .topLeading) { DragMarks(reviewer: reviewer) }
                .onTapGesture { if reviewer.framing == nil { reviewer.pickedCards = [] } }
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
                if shots.isEmpty {
                    Text("按 V 留用，或把素材拖到這裡").foregroundStyle(Theme.secondary).allowsHitTesting(false)
                }
            }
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
            .onChange(of: reviewer.film.current) { if following { reveal(reviewer.film.current) } }
            .onChange(of: following) { if following { reveal(reviewer.film.current) } }
            .onChange(of: reviewer.film.playing) { if reviewer.film.playing { following = true } }
            .task(id: reviewer.boardScroll != 0) { await scrollWhileDragging() }
        }
    }

    private func reveal(_ card: UUID?) {
        let board = reviewer.board
        // The new layout may not have been measured yet, so look the card up when it has.
        guard let card, reviewer.carry == nil, reviewer.marquee == nil, board.viewport.height > 0,
              let index = reviewer.store.catalog.shots.firstIndex(where: { $0.card == card }),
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

/// The insertion line and the selection frame, apart from the cards so moving them redraws nothing else.
private struct DragMarks: View {
    let reviewer: Reviewer

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let line = reviewer.insertion?.line {
                Capsule().fill(Theme.highlight).frame(width: line.width, height: line.height)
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
                let landing = reviewer.insertion != nil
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
            return "#\(catalog.clip(ofCard: card)?.number ?? "")"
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
                if let file = clip?.file {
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
        .overlay(alignment: .bottom) { if reviewer.film.current == shot.card { FilmProgress(film: reviewer.film, card: shot.card) } }
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(landed ? Theme.keep : chosen ? Theme.highlight : hovered ? Theme.highlight.opacity(0.4) : .clear,
                              lineWidth: landed ? 3 : 2)
                .allowsHitTesting(false)
        }
        .opacity(isCarried ? 0.35 : 1)
        .onTapGesture(count: 2) { reviewer.perform { reviewer.refine(shot.card) } }
        .simultaneousGesture(TapGesture().onEnded { reviewer.select(target, modifiers: NSEvent.sentModifiers) })
        .contextMenu { menu }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("故事板第 \(position) 段，\(clip?.name ?? "")，\(length)")
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { reviewer.select(target) }
        .accessibilityAction(named: "精修") { reviewer.refine(shot.card) }
    }

    @ViewBuilder private var menu: some View {
        let count = reviewer.pickedCards.contains(shot.card) ? reviewer.pickedCards.count : 1
        if count == 1 {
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
            Text(text).monospacedDigit()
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
