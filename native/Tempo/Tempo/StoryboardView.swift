import SwiftUI

/// The whole window below the toolbar: chapters on the left, picking, film or refining above the storyboard,
/// and the overview over all of it. The large picture stays in one place, because moving its layer would undo
/// what was prepared on it.
struct WorkspaceView: View {
    @Bindable var reviewer: Reviewer
    @AppStorage("boardHeight") private var boardHeight = 240.0
    @AppStorage("boardFolded") private var boardFolded = false
    @AppStorage("chaptersShown") private var sidebar = true
    @AppStorage("panelShown") private var panel = true
    @State private var immersed = false
    @State private var resizing: Double?

    private var preparesFilm: Bool { reviewer.workspace != .pick || reviewer.framing != nil }

    var body: some View {
        let picking = reviewer.workspace == .pick, refining = reviewer.framing != nil, overview = reviewer.workspace == .overview
        let tight = immersed && !picking && !refining
        HStack(spacing: 0) {
            if !picking, sidebar, !tight {
                ChapterSidebar(reviewer: reviewer).frame(width: 216)
                Divider()
            }
            VStack(spacing: 0) {
                ZStack {
                    PickView(reviewer: reviewer)
                        .opacity(picking && !refining ? 1 : 0)
                        .allowsHitTesting(picking && !refining)
                        .accessibilityHidden(!picking || refining)
                    if !picking {
                        FilmView(reviewer: reviewer, shown: !refining, sidebar: $sidebar, panel: $panel, immersed: $immersed)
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
                .frame(minHeight: 300, maxHeight: .infinity)
                boardEdge
                BoardStrip(reviewer: reviewer, folded: $boardFolded)
                    .frame(height: boardFolded ? BoardStrip.bars : tight ? min(boardHeight, 190) : boardHeight)
            }
        }
        .accessibilityHidden(overview)
        .overlay {
            if overview { OverviewView(reviewer: reviewer) }
        }
        .overlay { CarryGhost(reviewer: reviewer) }
        .overlay { if reviewer.help { HelpView(reviewer: reviewer) } }
        .background(Theme.workspace)
        .foregroundStyle(Theme.text)
        .background(KeyMonitor(handle: handle))
        .onChange(of: reviewer.store.catalog.clips) { reviewer.refresh() }
        .onChange(of: reviewer.store.catalog.shots) { reviewer.syncFraming() }
        .onChange(of: reviewer.store.catalog.film, initial: true) { reviewer.film.refresh(preparing: preparesFilm) }
        .onChange(of: reviewer.store.soundtrack) { reviewer.film.refresh(preparing: preparesFilm) }
        .onChange(of: reviewer.store.effects) { reviewer.film.refresh(preparing: preparesFilm) }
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
                Capsule().fill(Theme.secondary.opacity(0.5)).frame(width: 36, height: 3)
                    .frame(maxWidth: .infinity).frame(height: 10).contentShape(.rect)
                    .pointerStyle(.rowResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = resizing ?? boardHeight
                            resizing = start
                            boardFolded = false
                            boardHeight = min(max(start - drag.translation.height, 160), 560)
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
        if event.characters == "?" {
            if !repeats { reviewer.help.toggle() }
            return true
        }
        if reviewer.help, key == .cancel {
            reviewer.help = false
            return true
        }
        if reviewer.framing != nil { return handleRefining(event, key, modifiers) }

        if modifiers == .option, key == .keep, reviewer.selection != nil {
            if !repeats { reviewer.perform { reviewer.take(as: .keep, unsnapped: true) } }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if reviewer.workspace == .overview {
            guard key == .play || key == .cancel else { return false }
            if key == .cancel { return reviewer.cancel() }
            if !repeats { reviewer.togglePlay() }
            return true
        }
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
        case .note:
            guard let clip = reviewer.clip(reviewer.target) else { return false }
            reviewer.sheet = .note(clip.id)
        case .delete:
            // Only for things that are not in the library. Clips are put away with X, C or Z.
            guard case .card(let id) = reviewer.target, reviewer.store.catalog.shot(id)?.isStill == true else { return false }
            reviewer.perform { reviewer.review(.reject) }
        case .previous, .next, .all, .shorter, .longer: return false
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
        if key == .shorter || key == .longer, modifiers.subtracting(.shift).isEmpty {
            // Shift is part of typing a plus sign, so it only makes minus finer.
            reviewer.stepLength(key == .longer ? 1 : -1, fine: key == .shorter && modifiers == .shift, repeating: repeats)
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
        case .back, .reject, .maybe, .keep, .split, .all, .note, .delete, .shorter, .longer: break
        }
        return true
    }
}

/// The film with its music, and what is known about the selection.
private struct FilmView: View {
    let reviewer: Reviewer
    let shown: Bool
    @Binding var sidebar: Bool
    @Binding var panel: Bool
    @Binding var immersed: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                StageArea(shows: shown)
                HStack(spacing: 10) {
                    Button { sidebar.toggle() } label: {
                        Image(systemName: "sidebar.left").frame(width: 24, height: 24).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("章節")
                    .accessibilityLabel("章節")
                    FilmTransport(reviewer: reviewer, panel: $panel, immersed: $immersed)
                }
            }
            .padding(12)
            if panel, !immersed {
                Divider()
                SidePanel(reviewer: reviewer).frame(width: 264)
            }
        }
        .background(Theme.panel)
        .onChange(of: immersed) { if reviewer.framing != nil { immersed = false } }
    }
}

private struct FilmTransport: View {
    let reviewer: Reviewer
    @Binding var panel: Bool
    @Binding var immersed: Bool

    var body: some View {
        let film = reviewer.film, count = film.frameCount
        let frame = place(in: film)
        HStack(spacing: 10) {
            button("從頭播放", "backward.end.fill") { reviewer.playFromStart() }
            button(film.playing ? "暫停" : "播放", film.playing ? "pause.fill" : "play.fill") { reviewer.togglePlay() }
            button("試看接縫　⇧Space", "arrow.left.and.right.square") { reviewer.playSeam() }
                .disabled(reviewer.chosenCards.isEmpty)
            if reviewer.pickedCards.count > 1 {
                button("只播選取的片段", "play.square.stack") { reviewer.playChosen() }
            }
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
            button(immersed ? "返回原本的布局" : "放大預覽", immersed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { immersed.toggle() }
            button("資訊面板　⌘I", "sidebar.right") { panel.toggle() }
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
