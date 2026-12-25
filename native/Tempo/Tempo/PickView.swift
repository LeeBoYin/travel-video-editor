import AVFoundation
import SwiftUI

/// Picking: the library on the left, the preview on the right and the shared storyboard below.
struct PickView: View {
    @Bindable var reviewer: Reviewer
    /// Opens the framing editor for a clip.
    let refine: (UUID) -> Void
    @State private var tileSize = 200.0
    @State private var rowHeight = 72.0
    @AppStorage("boardHeight") private var boardHeight = 190.0
    @AppStorage("boardFolded") private var boardFolded = false
    @State private var resizing: Double?

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                library
                    .frame(minWidth: 300, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
                PreviewPane(reviewer: reviewer)
                    .frame(minWidth: 380, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minHeight: 320, maxHeight: .infinity)
            boardEdge
            BoardStrip(reviewer: reviewer, folded: $boardFolded, refine: refine)
                .frame(height: boardFolded ? 40 : boardHeight)
        }
        .background(Theme.workspace)
        .foregroundStyle(Theme.text)
        .background(KeyMonitor(handle: handle))
        .onChange(of: reviewer.store.folder) { reviewer.reset() }
        .onChange(of: reviewer.store.catalog.clips) { reviewer.refresh() }
        .onAppear { reviewer.refresh() }
        .onDisappear { reviewer.monitor.close() }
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

    // MARK: Library

    private var library: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if reviewer.visible.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                clips
            }
        }
        .background(Theme.panel)
    }

    private var header: some View {
        let catalog = reviewer.store.catalog
        return VStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(Reviewer.Filter.allCases, id: \.self) { filter in
                    let count = filter.mark.map { catalog.counts[$0] ?? 0 } ?? catalog.clips.count
                    Button { reviewer.setFilter(filter) } label: {
                        Text("\(filter.name) \(count)")
                            .monospacedDigit()
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(reviewer.filter == filter ? Theme.raised : .clear, in: .capsule)
                            .foregroundStyle(reviewer.filter == filter ? Theme.text : Theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(reviewer.filter == filter ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                ProgressView(value: Double(catalog.reviewed), total: Double(max(1, catalog.clips.count)))
                    .frame(maxWidth: 160)
                Text("已審 \(catalog.reviewed)／\(catalog.clips.count)")
                    .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
                Image(systemName: "photo").font(.system(size: 9)).foregroundStyle(Theme.secondary)
                if reviewer.layout == .grid {
                    Slider(value: $tileSize, in: 120...380).frame(width: 90).accessibilityLabel("縮圖大小")
                } else {
                    Slider(value: $rowHeight, in: 44...160).frame(width: 90).accessibilityLabel("膠捲高度")
                }
                Image(systemName: "photo").font(.system(size: 14)).foregroundStyle(Theme.secondary)
                Picker("顯示方式", selection: $reviewer.layout) {
                    Image(systemName: "square.grid.2x2").accessibilityLabel("網格").tag(Reviewer.Layout.grid)
                    Image(systemName: "film").accessibilityLabel("膠捲").tag(Reviewer.Layout.film)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var empty: some View {
        let kept = reviewer.store.catalog.counts[.keep] ?? 0
        return ContentUnavailableView {
            Label(reviewer.filter == .unreviewed ? "都審完了" : "沒有\(reviewer.filter.name)的素材",
                  systemImage: reviewer.filter == .unreviewed ? "checkmark.circle" : "film")
        } actions: {
            if reviewer.filter == .unreviewed, kept > 0 {
                Button("看留用的 \(kept) 段") { reviewer.setFilter(.keep) }
            }
        }
    }

    private var clips: some View {
        GeometryReader { geometry in
            let width = geometry.size.width - 24
            let columns = reviewer.layout == .film ? 1 : max(1, Int((width + 10) / (tileSize + 10)))
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                        ForEach(reviewer.visible) { clip in
                            ClipTile(reviewer: reviewer, clip: clip, film: reviewer.layout == .film,
                                     height: reviewer.layout == .film ? rowHeight : nil)
                                .id(clip.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: reviewer.reveal) {
                    if case .clip(let id) = reviewer.focus { scroll.scrollTo(id) }
                }
                .onChange(of: reviewer.layout) {
                    if case .clip(let id) = reviewer.focus { scroll.scrollTo(id, anchor: .center) }
                }
            }
            .onChange(of: columns, initial: true) { reviewer.columns = columns }
        }
    }

    // MARK: Keys

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .option, Key(event) == .keep, reviewer.selection != nil {
            if !event.isARepeat { reviewer.perform { reviewer.take(as: .keep, unsnapped: true) } }
            return true
        }
        guard modifiers.isEmpty else { return false }
        if let arrow = Key.arrow(event) {
            reviewer.perform { reviewer.move(arrow.step, rows: arrow.rows) }
            return true
        }
        guard let key = Key(event) else { return false }
        // Holding a key must not review clip after clip.
        guard !event.isARepeat else { return true }
        switch key {
        case .keep: reviewer.perform { reviewer.review(.keep) }
        case .maybe: reviewer.perform { reviewer.review(.maybe) }
        case .reject: reviewer.perform { reviewer.review(.reject) }
        case .back: reviewer.perform { reviewer.takeBack() }
        case .split: reviewer.perform { reviewer.split() }
        case .play: reviewer.perform { reviewer.togglePlay() }
        case .confirm:
            guard reviewer.selection != nil else { return false }
            reviewer.perform { reviewer.take(as: .keep) }
        case .cancel: return reviewer.cancel()
        }
        return true
    }
}

/// The letters sit next to each other for one hand. The key position is used when an input method
/// such as Zhuyin gives the key another character.
enum Key {
    case back, reject, maybe, keep, split, play, confirm, cancel

    init?(_ event: NSEvent) {
        switch event.keyCode {
        case 36, 76: self = .confirm; return
        case 53: self = .cancel; return
        default: break
        }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let latin = typed.unicodeScalars.first.map { ("a"..."z").contains($0) } ?? false
        let letter = latin ? typed : [1: "s", 6: "z", 7: "x", 8: "c", 9: "v", 49: " "][event.keyCode]
        switch letter {
        case "z": self = .back
        case "x": self = .reject
        case "c": self = .maybe
        case "v": self = .keep
        case "s": self = .split
        case " ": self = .play
        default: return nil
        }
    }

    static func arrow(_ event: NSEvent) -> (step: Int, rows: Bool)? {
        switch event.keyCode {
        case 123: (-1, false)
        case 124: (1, false)
        case 125: (1, true)
        case 126: (-1, true)
        default: nil
        }
    }
}

/// Sees keys before the focused control, unless the user is typing or a sheet is open.
struct KeyMonitor: NSViewRepresentable {
    let handle: (NSEvent) -> Bool

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.handle = handle }

    final class KeyView: NSView {
        var handle: ((NSEvent) -> Bool)?
        private var token: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token) }
            token = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      !(window.firstResponder is NSText), handle?(event) == true else { return event }
                return nil
            }
        }

        deinit { if let token { NSEvent.removeMonitor(token) } }
    }
}

// MARK: - Clip

struct ClipTile: View {
    let reviewer: Reviewer
    let clip: Catalog.Clip
    let film: Bool
    let height: CGFloat?

    private static let buttons = CGSize(width: 92, height: 32)
    private var target: Reviewer.Target { .clip(clip.id) }
    /// As they were when the event was sent, not when it is handled.
    private static var modifiers: NSEvent.ModifierFlags { NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags }
    private var selection: RangeSelection? { reviewer.selection.flatMap { $0.clip == clip.id ? $0 : nil } }

    var body: some View {
        let focused = reviewer.focus == target || reviewer.picked.contains(clip.id)
        let hovered = reviewer.hover == target
        VStack(alignment: .leading, spacing: 4) {
            if film {
                caption
                picture.frame(height: height)
            } else {
                picture.aspectRatio(16 / 9, contentMode: .fit)
                caption
            }
            if clip.isSplit { SourcePosition(clip: clip, used: reviewer.store.catalog.used[clip.segment.source] ?? []) }
        }
        .padding(5)
        .background(hovered || focused ? Theme.raised : Theme.card, in: .rect(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focused ? Theme.highlight : hovered ? Theme.highlight.opacity(0.4) : .clear, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(clip.number) \(clip.name)，\(clip.mark.name)")
        .accessibilityAddTraits(focused ? .isSelected : [])
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        if reviewer.picked.contains(clip.id) {
            let count = reviewer.picked.count, problem = reviewer.joinProblem
            Button("合併 \(count) 個素材") { reviewer.perform { reviewer.join() } }.disabled(problem != nil)
            if let problem { Text(problem.localizedDescription) }
        } else {
            Button("分割素材　S") {
                reviewer.perform { reviewer.splitPointed(clip.id) }
            }
        }
        Divider()
        ForEach([Project.Mark.keep, .maybe, .reject, .unreviewed], id: \.self) { mark in
            Button("\(mark == .unreviewed ? "移回未審" : mark.name)　\(mark.key)") {
                reviewer.perform { reviewer.review(mark, target) }
            }
        }
    }

    private var caption: some View {
        HStack(spacing: 6) {
            Text(clip.number).monospacedDigit()
            Text(clip.name).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if let position = clip.position {
                Text("故事板 \(position)").foregroundStyle(Theme.keep).monospacedDigit()
            } else if clip.mark != .unreviewed {
                Image(systemName: clip.mark.symbol).foregroundStyle(clip.mark.color)
            }
            if let range = clip.range {
                Text(range.duration.clock).monospacedDigit().foregroundStyle(Theme.secondary)
            }
        }
        .font(.caption)
        .contentShape(.rect)
        .onTapGesture { reviewer.select(target, modifiers: Self.modifiers) }
    }

    private var picture: some View {
        GeometryReader { geometry in
            Group {
                if let file = clip.file, let range = clip.range {
                    if film { Filmstrip(file: file, range: range) }
                    else { Thumbnail(file: file, time: range.start, range: range) }
                } else {
                    Theme.raised.overlay {
                        if clip.file == nil { Label("找不到檔案", systemImage: "questionmark.video").font(.caption) }
                        else if reviewer.store.unreadable.contains(clip.segment.source) {
                            Label("無法讀取", systemImage: "exclamationmark.triangle").font(.caption)
                        } else { ProgressView().controlSize(.small) }
                    }
                }
            }
            .opacity(clip.mark == .reject ? 0.45 : 1)
            .overlay { if reviewer.hover == target { SkimOverlay(reviewer: reviewer, film: film) } }
            .overlay(alignment: .bottomTrailing) { if reviewer.hover == target { quickButtons } }
            .overlay {
                if let selection {
                    RangeOverlay(reviewer: reviewer, selection: selection)
                }
            }
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    // The picture stays still while the pointer is on the buttons.
                    let overButtons = point.x > geometry.size.width - Self.buttons.width
                        && point.y > geometry.size.height - Self.buttons.height
                    if reviewer.hover == target, overButtons { return }
                    reviewer.skim(target, at: min(max(point.x / max(geometry.size.width, 1), 0), 1))
                case .ended: reviewer.endSkim(target)
                }
            }
            .gesture(SpatialTapGesture().onEnded { tap in
                reviewer.select(target, at: tap.location.x / max(geometry.size.width, 1), modifiers: Self.modifiers)
            })
            .gesture(DragGesture(minimumDistance: 4)
                .onChanged { drag in
                    let width = max(geometry.size.width, 1)
                    if !reviewer.isDragging { reviewer.beginRange(in: clip.id, at: drag.startLocation.x / width, slop: 9 / width) }
                    reviewer.dragRange(to: drag.location.x / width, modifiers: Self.modifiers)
                }
                .onEnded { _ in reviewer.endRange() }, isEnabled: film)
        }
        .clipShape(.rect(cornerRadius: 5))
    }

    private var quickButtons: some View {
        HStack(spacing: 2) {
            ForEach([Project.Mark.reject, .maybe, .keep], id: \.self) { mark in
                Button { reviewer.perform { reviewer.review(mark, target) } } label: {
                    Image(systemName: mark.symbol)
                        .foregroundStyle(mark.color)
                        .frame(width: 26, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mark.name)
            }
        }
        .padding(2)
        .background(.black.opacity(0.65), in: .rect(cornerRadius: 6))
        .padding(4)
    }
}

/// Where a part lies in its original video, with the pictures the storyboard uses.
private struct SourcePosition: View {
    let clip: Catalog.Clip
    let used: [CMTimeRange]

    var body: some View {
        Canvas { context, size in
            guard let whole = clip.footage, let own = clip.range, whole.duration > .zero else { return }
            func fill(_ range: CMTimeRange, _ color: Color) {
                let scale = size.width / whole.duration.seconds
                let rect = CGRect(x: (range.start - whole.start).seconds * scale, y: 0,
                                  width: max(2, range.duration.seconds * scale), height: size.height)
                context.fill(Path(rect), with: .color(color))
            }
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.workspace))
            fill(own, Theme.secondary)
            for range in used { fill(range, Theme.keep) }
        }
        .frame(height: 3)
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }
}

/// The chosen range on the filmstrip, with its length and actions.
private struct RangeOverlay: View {
    let reviewer: Reviewer
    let selection: RangeSelection
    private static let toolbar = CGSize(width: 232, height: 28)

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width, height = geometry.size.height
            let scale = width / max(selection.bounds.duration.seconds, 0.001)
            let left = (selection.range.start - selection.bounds.start).seconds * scale
            let right = (selection.range.end - selection.bounds.start).seconds * scale
            let playhead = (reviewer.monitor.time - selection.bounds.start).seconds * scale
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.6).frame(width: max(0, left))
                Color.black.opacity(0.6).frame(width: max(0, width - right)).offset(x: right)
                RoundedRectangle(cornerRadius: 4).strokeBorder(tint, lineWidth: 2)
                    .frame(width: max(4, right - left)).offset(x: left)
                    .pointerStyle(.grabIdle)
                ForEach([left, right], id: \.self) { edge in
                    Capsule().fill(tint).frame(width: 5, height: height * 0.45)
                        .frame(width: 16, height: height).contentShape(.rect)
                        .pointerStyle(.columnResize)
                        .offset(x: edge - 8)
                }
                if reviewer.monitor.playing {
                    Rectangle().fill(Theme.playhead).frame(width: 1.5).offset(x: playhead)
                }
                if reviewer.isDragging {
                    length.padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.8), in: .capsule)
                        .fixedSize()
                        .position(x: min(max((left + right) / 2, 44), width - 44), y: height / 2)
                } else {
                    actions
                        .frame(width: Self.toolbar.width, height: Self.toolbar.height)
                        .background(.black.opacity(0.85), in: .rect(cornerRadius: 7))
                        .position(x: min(max((left + right) / 2, Self.toolbar.width / 2 + 2), width - Self.toolbar.width / 2 - 2),
                                  y: height - Self.toolbar.height / 2 - 4)
                }
            }
        }
    }

    private var tint: Color { selection.free ? Theme.free : selection.isShort ? .orange : Theme.highlight }

    private var length: some View {
        let seconds = String(format: "%.2fs", selection.range.duration.seconds)
        return HStack(spacing: 4) {
            if selection.free { Image(systemName: "lock.open") }
            if selection.isShort { Image(systemName: "exclamationmark.triangle") }
            Text(selection.beats.map { "\($0) 拍 · \(seconds)" } ?? seconds).monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(tint)
    }

    private var actions: some View {
        HStack(spacing: 0) {
            Button { reviewer.toggleSnap() } label: {
                Magnet().stroke(selection.free ? Theme.secondary : Theme.highlight, lineWidth: 2.5)
                    .frame(width: 11, height: 11).frame(width: 28, height: 26).contentShape(.rect)
            }
            .accessibilityLabel(selection.free ? "吸附長度" : "鎖定自由長度")
            length.frame(maxWidth: .infinity)
            button(Project.Mark.reject)
            button(.maybe)
            button(.keep)
            Button { reviewer.perform { reviewer.split() } } label: {
                Image(systemName: "scissors").frame(width: 26, height: 26).contentShape(.rect)
            }
            .help("分割選取範圍　S")
            .accessibilityLabel("分割選取範圍")
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.horizontal, 2)
    }

    private func button(_ mark: Project.Mark) -> some View {
        Button { reviewer.perform { reviewer.take(as: mark) } } label: {
            Image(systemName: mark.symbol).foregroundStyle(mark.color)
                .frame(width: 26, height: 26).contentShape(.rect)
        }
        .accessibilityLabel(mark.name)
    }
}

/// SF Symbols has no magnet.
private struct Magnet: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                        startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
    }
}

/// Reads the moving position alone, so skimming redraws one tile and not the whole grid.
private struct SkimOverlay: View {
    let reviewer: Reviewer
    let film: Bool

    var body: some View {
        let monitor = reviewer.monitor
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                if !film, let frame = monitor.still.frame {
                    Color.black.overlay { Image(decorative: frame.image, scale: 1).resizable().scaledToFit() }
                }
                Rectangle().fill(Theme.playhead).frame(width: 1.5)
                    .offset(x: monitor.fraction(monitor.time) * (geometry.size.width - 1.5))
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Preview

private struct PreviewPane: View {
    @Bindable var reviewer: Reviewer

    var body: some View {
        VStack(spacing: 10) {
            title
            surface
                .overlay(alignment: .bottom) {
                    if let notice = reviewer.notice {
                        Text(notice)
                            .font(.callout)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: .capsule)
                            .padding(10)
                            .allowsHitTesting(false)
                    }
                }
            Transport(reviewer: reviewer)
            actions
        }
        .padding(12)
        .background(Theme.panel)
    }

    @ViewBuilder private var surface: some View {
        if let selection = reviewer.selection, !reviewer.monitor.playing {
            HStack(spacing: 8) {
                edge("起點", reviewer.edges.first, selection.range.start - selection.bounds.start)
                edge("終點", reviewer.edges.last, selection.lastFrame - selection.bounds.start)
            }
        } else {
            MonitorSurface(monitor: reviewer.monitor)
        }
    }

    private func edge(_ name: String, _ still: SourcePreview, _ time: CMTime) -> some View {
        VStack(spacing: 6) {
            Color.black
                .overlay {
                    if let frame = still.frame { Image(decorative: frame.image, scale: 1).resizable().scaledToFit() }
                    if let error = still.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
            Text("\(name) \(time.clock)").font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var title: some View {
        let clip = reviewer.clip(reviewer.target)
        HStack(spacing: 8) {
            if let clip {
                Text(clip.number).font(.headline).monospacedDigit()
                Text(clip.name).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                Label(clip.mark.name, systemImage: clip.mark.symbol).foregroundStyle(clip.mark.color)
                if reviewer.picked.count > 1 { Text("已選 \(reviewer.picked.count) 段") }
                if case .card = reviewer.target { Text("故事板取用範圍").foregroundStyle(Theme.secondary) }
            } else {
                Text("沒有選取素材").foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .frame(height: 20)
    }

    private var actions: some View {
        let mark = reviewer.clip(reviewer.target)?.mark
        return HStack(spacing: 10) {
            ForEach([Project.Mark.reject, .maybe, .keep], id: \.self) { choice in
                Button { reviewer.perform { reviewer.review(choice) } } label: {
                    HStack(spacing: 8) {
                        Image(systemName: choice.symbol).foregroundStyle(choice.color)
                        Text(choice.name)
                        Text(choice.key).font(.caption).foregroundStyle(Theme.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Theme.raised, in: .rect(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7).strokeBorder(mark == choice ? choice.color : .clear, lineWidth: 1.5)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(mark == nil)
    }
}

private struct MonitorSurface: View {
    let monitor: Monitor

    var body: some View {
        ZStack {
            Color.black
            if let frame = monitor.still.frame {
                Image(decorative: frame.image, scale: 1).resizable().scaledToFit()
            }
            PlayerSurface(player: monitor.player, standardRange: true).opacity(monitor.showsPlayer ? 1 : 0)
            if let error = monitor.still.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("預覽")
    }
}

private struct Transport: View {
    let reviewer: Reviewer

    var body: some View {
        @Bindable var monitor = reviewer.monitor
        let range = monitor.content?.range
        HStack(spacing: 10) {
            Button { reviewer.togglePlay() } label: {
                Image(systemName: monitor.playing ? "pause.fill" : "play.fill").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(monitor.playing ? "暫停" : "播放")
            Button { reviewer.perform { reviewer.split() } } label: {
                Image(systemName: "scissors").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(reviewer.selection == nil ? "分割素材　S" : "分割選取範圍　S")
            .accessibilityLabel(reviewer.selection == nil ? "分割素材" : "分割選取範圍")
            Scrubber(reviewer: reviewer)
                .disabled(reviewer.selection != nil)
            Text("\(range.map { (monitor.time - $0.start).clock } ?? "–")／\(range?.duration.clock ?? "–")")
                .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
            Menu {
                ForEach(Monitor.rates, id: \.self) { rate in
                    Button("\(rate.formatted())×") { monitor.rate = rate }
                }
            } label: { Text("\(monitor.rate.formatted())×").monospacedDigit() }
                .menuStyle(.button).fixedSize().controlSize(.small)
                .accessibilityLabel("預覽速度")
            Button { monitor.muted.toggle() } label: {
                Image(systemName: monitor.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(monitor.muted ? "開啟聲音" : "靜音")
        }
        .disabled(range == nil)
    }
}

private struct Scrubber: View {
    let reviewer: Reviewer

    var body: some View {
        let monitor = reviewer.monitor
        GeometryReader { geometry in
            let position = monitor.fraction(monitor.time) * geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised).frame(height: 4)
                Capsule().fill(Theme.secondary).frame(width: position, height: 4)
                Circle().fill(Theme.playhead).frame(width: 11, height: 11).offset(x: position - 5.5)
            }
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { reviewer.scrub(to: $0.location.x / max(geometry.size.width, 1), moving: true) }
                .onEnded { reviewer.scrub(to: $0.location.x / max(geometry.size.width, 1), moving: false) })
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel("播放位置")
        .accessibilityValue(monitor.time.clock)
    }
}

extension CMTime {
    /// Minutes, seconds and hundredths.
    var clock: String {
        guard isNumeric else { return "–" }
        let hundredths = Int((max(0, seconds) * 100).rounded())
        return String(format: "%d:%02d.%02d", hundredths / 6000, hundredths / 100 % 60, hundredths % 100)
    }
}

// MARK: - Storyboard

/// The storyboard shared with the other views. Cards are one size until lengths are shown by width.
private struct BoardStrip: View {
    let reviewer: Reviewer
    @Binding var folded: Bool
    let refine: (UUID) -> Void
    @State private var cardWidth = 116.0

    var body: some View {
        let shots = reviewer.store.catalog.shots
        VStack(spacing: 0) {
            header(shots)
            if !folded {
                if shots.isEmpty {
                    Text("按 V 留用的片段會依拍攝時間排在這裡")
                        .foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    cards(shots)
                }
            }
        }
        .background(Theme.panel)
    }

    private func header(_ shots: [Shot]) -> some View {
        let short = shots.filter { $0.status == .short }.count
        let total = RenderPlan.time(atFrame: shots.map(\.frames).reduce(0, +))
        return HStack(spacing: 12) {
            Text("故事板").font(.headline)
            Text("\(shots.count) 段 · \(total.clock)").monospacedDigit().foregroundStyle(Theme.secondary)
            if short > 0 {
                Label("待調整 \(short)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer()
            Slider(value: $cardWidth, in: 80...240).frame(width: 90).controlSize(.small).accessibilityLabel("卡片大小")
            Button { folded.toggle() } label: {
                Image(systemName: folded ? "chevron.up" : "chevron.down").frame(width: 24, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folded ? "展開故事板" : "收合故事板")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    private func cards(_ shots: [Shot]) -> some View {
        GeometryReader { geometry in
            let columns = max(1, Int((geometry.size.width - 24 + 8) / (cardWidth + 8)))
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: 8), count: columns),
                              alignment: .leading, spacing: 8) {
                        ForEach(Array(shots.enumerated()), id: \.element.card) { index, shot in
                            BoardCard(reviewer: reviewer, shot: shot, position: index + 1, refine: refine)
                                .id(shot.card)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 12)
                }
                .onChange(of: reviewer.focus) {
                    if case .card(let id) = reviewer.focus { scroll.scrollTo(id) }
                }
                .onChange(of: shots.map(\.card)) { old, new in
                    let known = Set(old)
                    if let added = new.first(where: { !known.contains($0) }) { scroll.scrollTo(added) }
                }
            }
            .onChange(of: columns, initial: true) { reviewer.boardColumns = columns }
        }
    }
}

private struct BoardCard: View {
    let reviewer: Reviewer
    let shot: Shot
    let position: Int
    let refine: (UUID) -> Void

    private var target: Reviewer.Target { .card(shot.card) }

    var body: some View {
        let clip = reviewer.store.catalog.clip(ofCard: shot.card)
        let focused = reviewer.focus == target, hovered = reviewer.hover == target
        GeometryReader { geometry in
            Group {
                if let file = clip?.file {
                    Thumbnail(file: file, time: shot.trim.sourceRange.start, range: shot.trim.sourceRange)
                } else { Theme.raised }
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
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay(alignment: .topLeading) { badge("\(position)", Theme.text) }
        .overlay(alignment: .bottomTrailing) { lengthBadge }
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(focused ? Theme.highlight : hovered ? Theme.highlight.opacity(0.4) : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .onTapGesture(count: 2) { if let clip { refine(clip.id) } }
        .simultaneousGesture(TapGesture().onEnded { reviewer.select(target) })
        .contextMenu {
            if let clip {
                Button("精修取用範圍") { refine(clip.id) }
                Button("顯示來源素材") { reviewer.revealSource(of: shot.card) }
                Divider()
                Button("移回未審　Z") { reviewer.perform { reviewer.review(.unreviewed, target) } }
                Button("改為備用　C") { reviewer.perform { reviewer.review(.maybe, target) } }
                Button("排除　X") { reviewer.perform { reviewer.review(.reject, target) } }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("故事板第 \(position) 段，\(clip?.name ?? "")，\(length)")
        .accessibilityAddTraits(focused ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { reviewer.select(target) }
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
