import SwiftUI

/// The working area above the storyboard: picking, watching the film, or refining one shot.
struct WorkspaceView: View {
    @Bindable var reviewer: Reviewer
    let soundtrack: Soundtrack
    let effects: RenderPlan.Effects
    let editMusic: () -> Void
    @AppStorage("boardHeight") private var boardHeight = 190.0
    @AppStorage("boardFolded") private var boardFolded = false
    @State private var resizing: Double?

    private var preparesFilm: Bool { reviewer.workspace == .board || reviewer.framing != nil }

    var body: some View {
        let picking = reviewer.workspace == .pick, refining = reviewer.framing != nil
        VStack(spacing: 0) {
            ZStack {
                PickView(reviewer: reviewer)
                    .opacity(picking && !refining ? 1 : 0)
                    .allowsHitTesting(picking && !refining)
                    .accessibilityHidden(!picking || refining)
                if !picking {
                    FilmView(reviewer: reviewer, shown: !refining)
                        .allowsHitTesting(!refining)
                        .accessibilityHidden(refining)
                }
                if refining { RefineView(reviewer: reviewer) }
            }
            .overlayPreferenceValue(StageArea.Key.self) { area in
                GeometryReader { geometry in
                    let frame = area.map { geometry[$0] } ?? .zero
                    Stage(reviewer: reviewer)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
            .frame(minHeight: 320, maxHeight: .infinity)
            boardEdge
            BoardStrip(reviewer: reviewer, folded: $boardFolded, editMusic: editMusic)
                .frame(height: boardFolded ? 40 : boardHeight)
        }
        .overlay { CarryGhost(reviewer: reviewer) }
        .background(Theme.workspace)
        .foregroundStyle(Theme.text)
        .background(KeyMonitor(handle: handle))
        .onChange(of: reviewer.store.folder) { reviewer.reset() }
        .onChange(of: reviewer.store.catalog.clips) { reviewer.refresh() }
        .onChange(of: reviewer.store.catalog.shots) {
            reviewer.syncFraming()
            reviewer.film.refresh(preparing: preparesFilm)
        }
        .onChange(of: soundtrack, initial: true) {
            reviewer.film.soundtrack = soundtrack
            reviewer.film.refresh(preparing: preparesFilm)
        }
        .onChange(of: effects, initial: true) {
            reviewer.film.effects = effects
            reviewer.film.refresh(preparing: preparesFilm)
        }
        .onChange(of: reviewer.workspace, initial: true) { reviewer.film.refresh(preparing: preparesFilm) }
        .onAppear { reviewer.refresh() }
        .onDisappear {
            reviewer.finishRefining()
            reviewer.film.close()
            reviewer.monitor.close()
        }
    }

    /// `VSplitView` halves the window and ignores ideal heights, so the board keeps its own.
    private var boardEdge: some View {
        Divider()
            .overlay {
                Color.clear.frame(height: 8).contentShape(.rect)
                    .pointerStyle(.rowResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = resizing ?? boardHeight
                            resizing = start
                            boardFolded = false
                            boardHeight = min(max(start - drag.translation.height, 110), 420)
                        }
                        .onEnded { _ in resizing = nil })
            }
            .zIndex(1)
    }

    // MARK: Keys

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = Key(event), repeats = event.isARepeat
        // The same in every view.
        if key == .play, modifiers == .shift {
            if !repeats { reviewer.perform { reviewer.playSeam() } }
            return true
        }
        if key == .all, modifiers == .command {
            reviewer.selectAll()
            return true
        }
        if reviewer.framing != nil { return handleRefining(event, key, modifiers) }

        if modifiers == .option, key == .keep, reviewer.selection != nil {
            if !repeats { reviewer.perform { reviewer.take(as: .keep, unsnapped: true) } }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if let arrow = Key.arrow(event) {
            reviewer.perform { reviewer.move(arrow.step, rows: arrow.rows) }
            return true
        }
        guard let key else { return false }
        // Holding a key must not review clip after clip.
        guard !repeats else { return true }
        let arranging = reviewer.workspace == .board
        switch key {
        case .keep: if !arranging { reviewer.perform { reviewer.review(.keep) } }
        // C means "maybe" only while picking, so it cannot take a shot away by accident.
        case .maybe: if !arranging { reviewer.perform { reviewer.review(.maybe) } }
        case .reject: reviewer.perform { reviewer.review(.reject) }
        case .back: reviewer.perform { reviewer.takeBack() }
        case .split: if !arranging { reviewer.perform { reviewer.split() } }
        case .play: reviewer.perform { reviewer.togglePlay() }
        case .confirm, .refine:
            if key == .confirm, reviewer.selection != nil {
                reviewer.perform { reviewer.take(as: .keep) }
            } else if case .card(let id) = reviewer.target {
                reviewer.perform { reviewer.refine(id) }
            } else { return false }
        case .cancel: return reviewer.cancel()
        case .previous, .next, .all: return false
        }
        return true
    }

    private func handleRefining(_ event: NSEvent, _ key: Key?, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        let repeats = event.isARepeat
        if key == .play, modifiers == .option {
            if !repeats { reviewer.playSource() }
            return true
        }
        if let arrow = Key.arrow(event), !arrow.rows, modifiers.subtracting(.shift).isEmpty {
            reviewer.nudge(arrow.step, fine: modifiers == .shift, repeating: repeats)
            return true
        }
        guard modifiers.isEmpty, let key else { return false }
        guard !repeats else { return true }
        switch key {
        case .play: reviewer.togglePlay()
        case .previous: reviewer.refineNeighbour(-1)
        case .next: reviewer.refineNeighbour(1)
        case .cancel: reviewer.cancel()
        case .confirm, .refine: reviewer.finishRefining()
        // Reviewing keys do nothing here, so a slip cannot take the shot off the storyboard.
        case .back, .reject, .maybe, .keep, .split, .all: break
        }
        return true
    }
}

/// The film with its music, and the length of what is selected.
private struct FilmView: View {
    let reviewer: Reviewer
    let shown: Bool
    @AppStorage("inspectorShown") private var inspector = true

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                StageArea(shows: shown)
                FilmTransport(reviewer: reviewer, inspector: $inspector)
            }
            .padding(12)
            if inspector {
                Divider()
                Inspector(reviewer: reviewer).frame(width: 240)
            }
        }
        .background(Theme.panel)
    }
}

private struct FilmTransport: View {
    let reviewer: Reviewer
    @Binding var inspector: Bool

    var body: some View {
        let film = reviewer.film, count = film.frameCount
        let frame = place(in: film)
        HStack(spacing: 10) {
            button("從頭播放", "backward.end.fill") { reviewer.playFromStart() }
            button(film.playing ? "暫停" : "播放", film.playing ? "pause.fill" : "play.fill") { reviewer.togglePlay() }
            button("試看接縫　⇧Space", "arrow.left.and.right.square") { reviewer.playSeam() }
                .disabled(reviewer.chosenCards.isEmpty)
            GeometryReader { geometry in
                let x = count > 1 ? Double(frame) / Double(count - 1) * geometry.size.width : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised).frame(height: 4)
                    Capsule().fill(Theme.secondary).frame(width: x, height: 4)
                    Circle().fill(Theme.playhead).frame(width: 11, height: 11).offset(x: x - 5.5)
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let part = min(max(drag.location.x / max(geometry.size.width, 1), 0), 1)
                    film.seek(to: Int64((part * Double(max(0, count - 1))).rounded()))
                })
            }
            .frame(height: 24)
            .accessibilityElement()
            .accessibilityLabel("成片位置")
            .accessibilityValue(RenderPlan.time(atFrame: frame).clock)
            Text("\(RenderPlan.time(atFrame: frame).clock)／\(RenderPlan.time(atFrame: count).clock)")
                .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
            button("資訊面板　⌘I", "sidebar.right") { inspector.toggle() }
                .keyboardShortcut("i", modifiers: .command)
        }
        .disabled(count == 0)
    }

    /// Where the film stands, or the selected shot when it has not been played.
    private func place(in film: Film) -> Int64 {
        if film.isUp { return film.playback.frame }
        guard case .card(let id) = reviewer.focus, let range = film.range(of: id) else { return 0 }
        return range.lowerBound
    }

    private func button(_ name: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 24).contentShape(.rect) }
            .buttonStyle(.plain)
            .help(name)
            .accessibilityLabel(name)
    }
}

private struct Inspector: View {
    let reviewer: Reviewer

    var body: some View {
        let catalog = reviewer.store.catalog
        let cards = reviewer.chosenCards, shots = cards.compactMap(catalog.shot)
        VStack(alignment: .leading, spacing: 14) {
            if shots.isEmpty {
                Text("故事板").font(.headline)
                row("片段", "\(catalog.shots.count) 段")
                row("總長", total(catalog.shots))
            } else {
                Text(shots.count == 1 ? "#\(catalog.clip(ofCard: cards[0])?.number ?? "")" : "已選 \(shots.count) 段").font(.headline)
                if shots.count == 1 {
                    Text((shots[0].source.path as NSString).lastPathComponent)
                        .font(.caption).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                }
                row(shots.count == 1 ? "長度" : "合計", total(shots))
                if reviewer.store.project.rhythm != nil { beats }
                if shots.count == 1 {
                    Button("精修取用範圍　E", systemImage: "crop") { reviewer.refine(cards[0]) }
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Only the length changes. A dash means the selected shots differ.
    private var beats: some View {
        HStack {
            Text("拍數").foregroundStyle(Theme.secondary)
            Spacer()
            Menu {
                ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { count in
                    Button("\(count) 拍") { reviewer.setChosenBeats(count) }
                }
            } label: { Text(reviewer.chosenBeats.map { "\($0) 拍" } ?? "—").monospacedDigit() }
                .menuStyle(.button).fixedSize()
                .accessibilityLabel("拍數")
        }
    }

    private func total(_ shots: [Shot]) -> String {
        String(format: "%.2f 秒", RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +)).seconds)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(Theme.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}
