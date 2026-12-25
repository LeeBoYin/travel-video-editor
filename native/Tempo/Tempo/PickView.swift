import AVFoundation
import SwiftUI

/// Picking: the library on the left and the preview on the right.
struct PickView: View {
    @Bindable var reviewer: Reviewer
    @State private var tileSize = 200.0
    @State private var rowHeight = 72.0
    @State private var pinched: Double?

    var body: some View {
        HSplitView {
            library
                .frame(minWidth: 300, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
            PreviewPane(reviewer: reviewer)
                .frame(minWidth: 380, idealWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
        }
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
                ForEach(Reviewer.Filter.allCases.filter { $0 != .slips || !catalog.slips.isEmpty }, id: \.self) { filter in
                    let count = filter == .slips ? catalog.slips.count : filter.mark.map { catalog.counts[$0] ?? 0 } ?? catalog.clips.count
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
                Button("尋找時刻", systemImage: "sparkle.magnifyingglass") {
                    if reviewer.finder.isOpen { reviewer.finder.close() } else { reviewer.startFinding() }
                }
                .labelStyle(.iconOnly).buttonStyle(.plain)
                .foregroundStyle(reviewer.finder.isOpen ? Theme.highlight : Theme.text)
                .help("說一個記得的時刻，從素材裡找出來　⌘F")
                NarrowMenu(reviewer: reviewer)
                IntoMenu(reviewer: reviewer)
            }
            HStack(spacing: 10) {
                ProgressView(value: Double(catalog.reviewed), total: Double(max(1, catalog.clips.count)))
                    .frame(maxWidth: 160)
                Text("已審 \(catalog.reviewed)／\(catalog.clips.count)")
                    .font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
                KeptLength(store: reviewer.store)
                if let analyzer = reviewer.store.analyzer { AnalysisStatus(analyzer: analyzer) }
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
            if reviewer.finder.isOpen { FindBar(reviewer: reviewer) }
            if reviewer.filter == .slips {
                HStack {
                    Text("不到 2 秒，可能是誤按。原檔不會動，也不算進度。").foregroundStyle(Theme.secondary)
                    Spacer(minLength: 0)
                    Button("全部放回") { reviewer.want(catalog.slips) }.controlSize(.small)
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var empty: some View {
        let kept = reviewer.store.catalog.counts[.keep] ?? 0
        return ContentUnavailableView {
            Label(reviewer.finder.found != nil ? "可能沒拍到" : !reviewer.narrowing.isEmpty ? "沒有符合篩選的素材" : reviewer.filter == .unreviewed ? "都審完了" : "沒有\(reviewer.filter.name)的素材",
                  systemImage: reviewer.filter == .unreviewed ? "checkmark.circle" : "film")
        } actions: {
            if reviewer.finder.found != nil {
                Button("看全部素材") { reviewer.finder.clear() }
            } else if !reviewer.narrowing.isEmpty {
                Button("清除篩選") { reviewer.narrow(.init()) }
            } else if reviewer.filter == .unreviewed, kept > 0 {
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
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { pinch in
                        let start = pinched ?? (reviewer.layout == .grid ? tileSize : rowHeight)
                        pinched = start
                        if reviewer.layout == .grid { tileSize = min(max(start * pinch.magnification, 120), 380) }
                        else { rowHeight = min(max(start * pinch.magnification, 44), 160) }
                    }
                    .onEnded { _ in pinched = nil })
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
}

/// The letters sit next to each other for one hand. The key position is used when an input method
/// such as Zhuyin gives the key another character.
enum Key {
    case back, reject, maybe, keep, split, play, confirm, cancel, refine, previous, next, all, note, delete, shorter, longer

    init?(_ event: NSEvent) {
        switch event.keyCode {
        case 36, 76: self = .confirm; return
        case 53: self = .cancel; return
        case 33: self = .previous; return
        case 30: self = .next; return
        case 51, 117: self = .delete; return
        case 27, 78: self = .shorter; return
        case 24, 69: self = .longer; return
        default: break
        }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let latin = typed.unicodeScalars.first.map { ("a"..."z").contains($0) } ?? false
        let letter = latin ? typed : [0: "a", 1: "s", 6: "z", 7: "x", 8: "c", 9: "v", 14: "e", 45: "n", 49: " "][event.keyCode]
        switch letter {
        case "z": self = .back
        case "x": self = .reject
        case "c": self = .maybe
        case "v": self = .keep
        case "s": self = .split
        case "e": self = .refine
        case "a": self = .all
        case "n": self = .note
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

extension NSEvent {
    /// Modifier keys as they were when the event was sent, not when it is handled.
    static var sentModifiers: ModifierFlags { NSApp.currentEvent?.modifierFlags ?? modifierFlags }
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
            if let reason = reviewer.finder.reason(for: clip) {
                Text(reason).font(.caption).foregroundStyle(Theme.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            if film, clip.findings.state == .done { QualityRibbon(clip: clip) }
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
        .accessibilityLabel("\(clip.number) \(clip.title)，\(clip.mark.name)")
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
        Button("標題與註記　N") { reviewer.sheet = .note(clip.id) }
        if reviewer.store.analyzer != nil { Button("找相似的畫面") { reviewer.finder.alike(clip, in: reviewer.store) } }
        if reviewer.filter == .slips { Button("放回素材") { reviewer.want([clip]) } }
        if reviewer.store.catalog.stack(of: clip.id) != nil, reviewer.stacks { Button("展開或收合相似畫面") { reviewer.toggleStack(clip.id) } }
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
            Text(clip.title).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail).help(clip.name)
            if clip.findings.state == .failed {
                Image(systemName: "eye.slash").foregroundStyle(Theme.secondary).help("這支沒有分析成功，不影響挑片")
            }
            if clip.segment.note != nil { Image(systemName: "note.text").foregroundStyle(Theme.secondary) }
            Spacer(minLength: 0)
            let alike = reviewer.stacked(clip)
            if alike > 1 {
                Button { reviewer.toggleStack(clip.id) } label: { Label("\(alike)", systemImage: "square.stack").monospacedDigit() }
                    .buttonStyle(.plain).help("展開 \(alike) 個相似畫面")
            }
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
        .onTapGesture { reviewer.select(target, modifiers: NSEvent.sentModifiers) }
        .gesture(toBoard)
    }

    /// Drags the clip to a place on the storyboard. On a filmstrip only the title does, the pictures choose a range.
    private var toBoard: some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .onChanged { reviewer.carryClip(clip.id, to: $0.location) }
            .onEnded { _ in reviewer.endBoardDrag() }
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
            .overlay(alignment: .topLeading) { if film { PartTags(clip: clip) } }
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
                reviewer.select(target, at: tap.location.x / max(geometry.size.width, 1), modifiers: NSEvent.sentModifiers)
            })
            .gesture(DragGesture(minimumDistance: 4)
                .onChanged { drag in
                    let width = max(geometry.size.width, 1)
                    if !reviewer.isDragging { reviewer.beginRange(in: clip.id, at: drag.startLocation.x / width, slop: 9 / width) }
                    let origin = geometry.frame(in: .global).origin
                    reviewer.dragRange(to: drag.location.x / width, modifiers: NSEvent.sentModifiers,
                                       point: CGPoint(x: origin.x + drag.location.x, y: origin.y + drag.location.y))
                }
                .onEnded { _ in reviewer.endRange() }, isEnabled: film)
            .gesture(toBoard, isEnabled: !film)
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

/// How the picture holds up along the filmstrip: green is steady, grey is ordinary, red is burnt out or black.
private struct QualityRibbon: View {
    let clip: Catalog.Clip

    var body: some View {
        let parts = clip.findings.parts, start = clip.range?.start.seconds ?? 0, length = max(clip.range?.duration.seconds ?? 1, 0.001)
        Canvas { context, size in
            for part in parts {
                let x = (part.start - start) / length * size.width, width = (part.end - part.start) / length * size.width
                context.fill(Path(CGRect(x: x, y: 0, width: max(1, width - 1), height: size.height)),
                             with: .color(part.harsh ? Theme.reject : part.steady ? Theme.keep.opacity(0.7) : Theme.secondary.opacity(0.35)))
            }
        }
        .frame(height: 4)
        .clipShape(.capsule)
        .help(parts.contains(where: \.harsh) ? "紅色的地方可能過曝或太暗。只是提示，可能不準" : "綠色是畫面平穩的地方。只是提示，可能不準")
        .accessibilityHidden(true)
    }
}

/// Tags where they apply, on shots in which the picture changes.
private struct PartTags: View {
    let clip: Catalog.Clip

    var body: some View {
        let parts = clip.findings.parts
        if clip.segment.tags == nil, parts.count > 1, let range = clip.range {
            GeometryReader { geometry in
                let scale = geometry.size.width / max(range.duration.seconds, 0.001)
                ForEach(parts, id: \.start) { part in
                    let width = (part.end - part.start) * scale
                    if !part.tags.isEmpty, width > 34 {
                        Text(part.tags.joined(separator: " "))
                            .font(.system(size: 10)).lineLimit(1)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.black.opacity(0.55), in: .rect(cornerRadius: 3))
                            .frame(maxWidth: width - 6, alignment: .leading)
                            .offset(x: (part.start - range.start.seconds) * scale + 3, y: 3)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

/// How far the background analysis is. Picking never waits for it.
private struct AnalysisStatus: View {
    @Bindable var analyzer: Analyzer

    var body: some View {
        let step = analyzer.step, failed = analyzer.failed.count, note = LocalModel.state.note
        if step != nil || failed > 0 {
            Menu {
                if let step {
                    Text("\(step.name)　\(analyzer.done)／\(analyzer.total)")
                    Button(analyzer.paused ? "繼續分析" : "暫停分析") { analyzer.paused.toggle() }
                }
                if failed > 0 { Button("重試沒有成功的 \(failed) 支") { analyzer.retry() } }
                if let note { Text(note) }
            } label: {
                if let step {
                    Text(analyzer.paused ? "分析已暫停" : "\(step.name) \(analyzer.done)／\(analyzer.total)").monospacedDigit()
                } else {
                    Text("\(failed) 支沒有分析")
                }
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .font(.caption).foregroundStyle(Theme.secondary)
            .help("背景分析，不影響挑片")
        }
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
struct Magnet: Shape {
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
struct SkimOverlay: View {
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
            StageArea(shows: reviewer.workspace == .pick && reviewer.framing == nil)
            Transport(reviewer: reviewer)
            actions
        }
        .padding(12)
        .background(Theme.panel)
    }

    @ViewBuilder private var title: some View {
        let clip = reviewer.clip(reviewer.target)
        HStack(spacing: 8) {
            if let clip {
                Text(clip.number).font(.headline).monospacedDigit()
                Text(clip.title).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail).help(clip.name)
                ForEach(clip.tags.prefix(4), id: \.self) { tag in
                    let own = clip.segment.tags != nil
                    Text(tag).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(own ? Theme.text : Theme.secondary)
                        .background(own ? Theme.raised : .clear, in: .capsule)
                        .overlay { if !own { Capsule().strokeBorder(Theme.raised) } }
                        .help(own ? "你加的標籤" : "自動標籤，可能不準。按 N 可以修改")
                }
                Button("標題與註記", systemImage: "square.and.pencil") { reviewer.sheet = .note(clip.id) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("標題、標籤與註記　N")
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

/// Where a view wants the large picture.
struct StageArea: View {
    var shows = true

    var body: some View {
        Color.clear.anchorPreference(key: Key.self, value: .bounds) { shows ? $0 : nil }
    }

    struct Key: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
    }
}

/// The large picture: the film, a clip, or the first and last picture of a range.
/// There is one for all views. The film is prepared on its layer, and moving that layer to another view would undo it.
struct Stage: View {
    let reviewer: Reviewer

    var body: some View {
        let film = reviewer.film
        ZStack {
            PlayerSurface(player: film.playback.player, layer: film.playback.layer)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("成片預覽")
            // The film stays underneath while it gets ready.
            if !film.isUp || reviewer.hover != nil {
                stills.background(Theme.panel)
            }
            if film.waiting { ProgressView().controlSize(.small).padding(10).background(.black.opacity(0.6), in: .circle) }
            if let error = film.playback.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .modifier(Magnified())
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
    }

    @ViewBuilder private var stills: some View {
        if reviewer.monitor.playing {
            MonitorSurface(monitor: reviewer.monitor)
        } else if let framing = reviewer.framing {
            pair(framing.trim.sourceRange.start - framing.trim.playableRange.start,
                 framing.trim.lastFrameTime - framing.trim.playableRange.start)
        } else if let selection = reviewer.selection {
            pair(selection.range.start - selection.bounds.start, selection.lastFrame - selection.bounds.start)
        } else if reviewer.hover == nil, case .card(let card)? = reviewer.focus, let still = reviewer.still(of: card) {
            StillThumbnail(still: still, width: 1600)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MonitorSurface(monitor: reviewer.monitor)
        }
    }

    private func pair(_ first: CMTime, _ last: CMTime) -> some View {
        HStack(spacing: 8) {
            edge("起點", reviewer.edges.first, first, .start)
            edge("終點", reviewer.edges.last, last, .end)
        }
    }

    private func edge(_ name: String, _ still: SourcePreview, _ time: CMTime, _ end: Framing.Edge) -> some View {
        VStack(spacing: 6) {
            Color.black
                .overlay {
                    if let frame = still.frame { Image(decorative: frame.image, scale: 1).resizable().scaledToFit() }
                    if let error = still.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    // Shows which end is moving. Sliding moves both.
                    if reviewer.isReframing, reviewer.activeEdge == nil || reviewer.activeEdge == end {
                        Rectangle().strokeBorder(Theme.highlight, lineWidth: 2)
                    }
                }
            Text("\(name) \(time.clock)").font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Two fingers bring details closer while checking. The film's framing stays as it is.
private struct Magnified: ViewModifier {
    @State private var zoom = 1.0
    @State private var pinched: Double?
    /// How far the middle is moved, in shares of the visible area.
    @State private var shift = CGSize.zero
    @State private var dragged: CGSize?

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            content
                .frame(width: size.width * zoom, height: size.height * zoom)
                .offset(x: (shift.width - (zoom - 1) / 2) * size.width, y: (shift.height - (zoom - 1) / 2) * size.height)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
                .contentShape(.rect)
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { pinch in
                        let start = pinched ?? zoom
                        pinched = start
                        zoom = min(max(start * pinch.magnification, 1), 8)
                        shift = kept(shift)
                    }
                    .onEnded { _ in pinched = nil })
                .gesture(DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        let start = dragged ?? shift
                        dragged = start
                        shift = kept(CGSize(width: start.width + drag.translation.width / max(size.width, 1),
                                            height: start.height + drag.translation.height / max(size.height, 1)))
                    }
                    .onEnded { _ in dragged = nil }, isEnabled: zoom > 1)
        }
        .overlay(alignment: .topTrailing) {
            if zoom > 1 {
                Button("\(zoom, specifier: "%.1f")× 還原") {
                    zoom = 1
                    shift = .zero
                }
                .controlSize(.small).monospacedDigit().padding(8)
                .help("只放大檢查，不改成片構圖")
            }
        }
    }

    /// The picture never leaves an empty edge.
    private func kept(_ shift: CGSize) -> CGSize {
        let most = (zoom - 1) / 2
        return CGSize(width: min(max(shift.width, -most), most), height: min(max(shift.height, -most), most))
    }
}

struct MonitorSurface: View {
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
            RateControl(monitor: monitor)
            Menu {
                Picker("審完一支之後", selection: Binding(get: { reviewer.autoPlay }, set: { reviewer.autoPlay = $0 })) {
                    ForEach(Reviewer.AutoPlay.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                .pickerStyle(.inline)
            } label: { Image(systemName: reviewer.autoPlay == .off ? "forward.end" : "forward.end.fill") }
                .menuStyle(.button).fixedSize().controlSize(.small)
                .help("審完一支之後：\(reviewer.autoPlay.name)")
                .accessibilityLabel("審完一支之後")
            Button { monitor.muted.toggle() } label: {
                Image(systemName: monitor.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(monitor.muted ? "開啟聲音" : "靜音")
        }
        .disabled(range == nil)
    }
}

/// What the library shows besides the marks.
private struct NarrowMenu: View {
    let reviewer: Reviewer

    var body: some View {
        let store = reviewer.store, project = store.project, clips = store.catalog.clips, now = reviewer.narrowing
        let cameras = Set(clips.compactMap(\.camera)).sorted(), days = Set(clips.compactMap { $0.context?.day }).sorted()
        let tags = Dictionary(clips.flatMap(\.tags).map { ($0, 1) }, uniquingKeysWith: +).sorted { ($1.value, $0.key) < ($0.value, $1.key) }
        Menu {
            if project.showsChapters { choice("章節", project.orderedChapters.map { ($0.id, $0.title ?? "未命名章節") }, now.chapter) { $0.chapter = $1 } }
            if !tags.isEmpty { choice("標籤", tags.map { ($0.key, "\($0.key)　\($0.value)") }, now.tag) { $0.tag = $1 } }
            if project.folders.count > 1 { choice("資料夾", project.folders.map { ($0.id, $0.name) }, now.folder) { $0.folder = $1 } }
            if cameras.count > 1 { choice("相機", cameras.map { ($0, $0) }, now.camera) { $0.camera = $1 } }
            if days.count > 1 { choice("日期", days.map { ($0, "Day \($0)") }, now.day) { $0.day = $1 } }
            Divider()
            Toggle("相似畫面收成一疊", isOn: Binding(get: { reviewer.stacks }, set: { _ in reviewer.toggleStacks() }))
            if !now.isEmpty { Button("清除篩選") { reviewer.narrow(.init()) } }
        } label: {
            Label("篩選", systemImage: now.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill").labelStyle(.iconOnly)
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize()
        .help("依章節、標籤、資料夾、相機、日期篩選")
    }

    private func choice<Value: Hashable>(_ name: String, _ options: [(Value, String)], _ now: Value?,
                                         _ set: @escaping (inout Reviewer.Narrowing, Value?) -> Void) -> some View {
        Picker(name, selection: Binding(get: { now }, set: { value in
            var next = reviewer.narrowing
            set(&next, value)
            reviewer.narrow(next)
        })) {
            Text("全部").tag(Value?.none)
            ForEach(options, id: \.0) { Text($0.1).tag(Value?.some($0.0)) }
        }
        .pickerStyle(.menu)
    }
}

/// Which chapter V puts clips in.
private struct IntoMenu: View {
    let reviewer: Reviewer

    var body: some View {
        let project = reviewer.store.project
        if project.showsChapters {
            Picker("加入至", selection: Binding(get: { reviewer.into.flatMap { project.chapterIndex($0) == nil ? nil : $0 } }, set: { reviewer.into = $0 })) {
                Text("依拍攝時間").tag(UUID?.none)
                ForEach(project.orderedChapters) { Text($0.title ?? "未命名章節").tag(UUID?.some($0.id)) }
            }
            .controlSize(.small).fixedSize()
        }
    }
}

/// How long the film is so far, beside the length that was wished for.
private struct KeptLength: View {
    let store: ProjectStore

    var body: some View {
        let seconds = Int(store.catalog.shots.map(\.frames).reduce(0, +) / 60)
        if let target = store.project.brief?.target {
            let near = seconds >= target.lowerBound * 9 / 10 && seconds <= target.upperBound * 11 / 10
            Text("已留 \(TimeInterval(seconds), format: .clockShort)／\(target.name)")
                .font(.caption).monospacedDigit().foregroundStyle(near ? Theme.keep : Theme.secondary)
                .help("留用片段的長度，和你在影片方向選的目標")
        } else if seconds > 0 {
            Text("已留 \(TimeInterval(seconds), format: .clockShort)").font(.caption).monospacedDigit().foregroundStyle(Theme.secondary)
        }
    }
}

/// Preview speed as a slider. Two fingers over it change it as well.
private struct RateControl: View {
    @Bindable var monitor: Monitor

    var body: some View {
        HStack(spacing: 4) {
            Slider(value: Binding(get: { log2(Double(monitor.rate)) }, set: { set($0) }), in: -1...2).frame(width: 70)
                .accessibilityLabel("預覽速度")
            Button("\(monitor.rate.formatted(.number.precision(.fractionLength(0...2))))×") { monitor.rate = 1 }
                .buttonStyle(.plain).font(.caption).monospacedDigit().frame(width: 38, alignment: .leading)
        }
        .controlSize(.mini)
        .background(WheelCatcher { set(log2(Double(monitor.rate)) + $0 / 120) })
        .help("預覽速度，可用兩指左右滑動。點數字回到 1×")
    }

    private func set(_ value: Double) {
        let next = min(max(value, -1), 2)
        // Quarter steps, with a rest at whole speeds.
        monitor.rate = Float((pow(2, next) * 20).rounded() / 20)
    }
}

/// Scroll wheel and two-finger movement over a control.
private struct WheelCatcher: NSViewRepresentable {
    let move: (Double) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.move = move }

    final class WheelView: NSView {
        var move: ((Double) -> Void)?
        private var token: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token) }
            token = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window, event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
                let x = event.scrollingDeltaX, y = event.scrollingDeltaY
                move?(abs(x) > abs(y) ? x : -y)
                return nil
            }
        }

        deinit { if let token { NSEvent.removeMonitor(token) } }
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
