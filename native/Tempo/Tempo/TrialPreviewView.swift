import AVFoundation
import SwiftUI

struct TrialSelection {
    let id = UUID()
    let segment: UUID
    let file: MediaFile
    /// Position within the whole file.
    let fraction: Double

    init?(clip: Catalog.Clip, fraction: Double) {
        guard let file = clip.file else { return nil }
        self.file = file
        segment = clip.id
        guard let range = clip.range, let footage = clip.footage, footage.duration > .zero else {
            self.fraction = fraction
            return
        }
        self.fraction = (range.start - footage.start).seconds / footage.duration.seconds
            + fraction * range.duration.seconds / footage.duration.seconds
    }
}

struct TrialClipCard: View {
    let folder: URL
    let clip: Catalog.Clip
    let selected: Bool
    let select: (Double) -> Void

    @State private var preview = SourcePreview(surface: .thumbnail)
    @State private var hoverFraction: Double?

    var body: some View {
        Button {
            select(hoverFraction ?? 0)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geometry in
                    SourceFrameSurface(frame: hoverFraction == nil ? preview.poster : preview.frame)
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                let fraction = min(max(point.x / max(geometry.size.width, 1), 0), 1)
                                hoverFraction = fraction
                                preview.move(to: fraction)
                            case .ended:
                                hoverFraction = nil
                                if preview.poster == nil {
                                    preview.settle(at: 0)
                                } else {
                                    preview.restorePoster()
                                }
                            }
                        }
                }
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
                        .allowsHitTesting(false)
                }
                Text("\(clip.number)  \(clip.name)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(clip.file?.relativePath ?? clip.name)
        .padding(.vertical, 4)
        .onAppear {
            guard let file = clip.file else { return }
            preview.select(SourcePreviewReader(folder: folder, media: file, imageLimit: 360, window: clip.range))
        }
        .onDisappear {
            preview.close()
            hoverFraction = nil
        }
    }
}

struct TrialPreviewView: View {
    let folder: URL
    let selection: TrialSelection
    let trim: SlipTrim?
    let sequence: [TimelineShot]
    let position: Int
    @Binding var soundtrack: Soundtrack
    @Binding var effects: RenderPlan.Effects
    let setTrim: (SlipTrim) -> Void
    let endTrim: () -> Void
    @State private var showingCut = false
    @State private var editing = false

    @State private var preview = SourcePreview(surface: .preview)
    @State private var dragging = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(selection.file.relativePath)
                    .font(.headline)
                    .textSelection(.enabled)

                HStack {
                    Button("接縫試看 C") { showingCut = true }
                        .keyboardShortcut("c", modifiers: [])
                    Text("依故事板順序 · 共 \(sequence.count) 段").foregroundStyle(.secondary)
                }
                if editing, let current = trim {
                    if effects.dissolveFrames > 0 {
                        let need = effects.dissolveFrames / 2
                        Text("交叉淡化每側需 \(need) 格 · 前餘 \(current.startFrame) 格，後餘 \(current.maxStartFrame - current.startFrame) 格")
                            .font(.caption)
                    }
                    SlipEditor(folder: folder, file: selection.file.url, trim: current, save: setTrim, end: endTrim)
                    Button("回到原檔預覽") { editing = false }
                } else {
                    HStack {
                        Button(trim == nil ? "固定長度裁切" : "繼續裁切") {
                            if trim == nil { reframe() }
                            editing = true
                        }
                        .disabled(trim == nil && proposedTrim == nil)
                        if trim != nil {
                            Button("從目前位置重新取景") {
                                reframe()
                                editing = true
                            }
                            .disabled(proposedTrim == nil)
                        }
                    }
                    sourceControls
                }
            }
            .monospacedDigit()
            .padding(16)
        }
        .sheet(isPresented: $showingCut) {
            VStack {
                TimelineView(folder: folder, shots: sequence, soundtrack: $soundtrack,
                             effects: $effects, initialPreview: position)
                Button("回到試剪") { showingCut = false }.keyboardShortcut(.cancelAction)
            }.padding(.bottom).frame(minWidth: 660, minHeight: 560)
        }
        .onAppear {
            preview.select(SourcePreviewReader(folder: folder, file: selection.file.url, imageLimit: 1920),
                           at: selection.fraction)
        }
        .onChange(of: selection.id) {
            editing = false
            preview.settle(at: selection.fraction)
        }
        .onDisappear { preview.close() }
    }

    private func reframe() {
        guard let proposedTrim else { return }
        setTrim(proposedTrim)
        endTrim()
    }

    private var proposedTrim: SlipTrim? {
        guard preview.isExact, let frame = preview.frame, let range = frame.continuousRange,
              let capacity = RenderPlan.wholeFrames(inSourceDuration: range.duration),
              let start = RenderPlan.frame(atAbsoluteBoundary: max(.zero, frame.requestedTime - range.start))
        else { return nil }
        return SlipTrim(playableRange: range, frameCount: min(trim?.frameCount ?? 120, capacity),
                        startFrame: start)
    }

    @ViewBuilder private var sourceControls: some View {
        SourceFrameSurface(frame: preview.frame)
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay {
                if preview.frame == nil && preview.error == nil {
                    ProgressView().controlSize(.small)
                }
            }
            .accessibilityLabel("原檔預覽")
        Slider(value: Binding(
            get: { preview.fraction },
            set: { value in
                if dragging { preview.move(to: value) }
                else { preview.settle(at: value) }
            }
        ), in: 0...1) { editing in
            dragging = editing
            if !editing { preview.settle(at: preview.fraction) }
        }
        .accessibilityLabel("原檔位置")
        .disabled(preview.frame == nil)
        if let error = preview.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        if let frame = preview.frame {
            let duration = (frame.playableEnd - frame.playableStart).seconds
            let actual = (frame.actualTime - frame.playableStart).seconds
            LabeledContent("顯示位置", value: "\(seconds(actual)) / \(seconds(duration))")
            LabeledContent("來源 PTS", value: "\(frame.samplePTS.value) / \(frame.samplePTS.timescale) 秒")
            LabeledContent("取幀", value: frameStatus)
        }
    }

    private var frameStatus: String {
        if preview.isUpdating { return "更新中" }
        if preview.error != nil { return "先前畫面" }
        return preview.isExact ? "精確" : "近似"
    }

    private func seconds(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(3))) + " 秒"
    }
}

private struct SourceFrameSurface: View {
    let frame: SourcePreviewFrame?

    var body: some View {
        Color.black
            .overlay {
                if let frame {
                    Image(decorative: frame.image, scale: 1)
                        .resizable()
                        .scaledToFit()
                }
            }
    }
}

private struct SlipEditor: View {
    let folder: URL
    let file: URL
    let trim: SlipTrim
    let save: (SlipTrim) -> Void
    /// Closes the undo step of the current drag or scroll.
    let end: () -> Void
    @State private var wheelEnd: Task<Void, Never>?
    @State private var head = SourcePreview(surface: .preview)
    @State private var tail = SourcePreview(surface: .preview)
    @State private var grabOffset: CGFloat?
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            endpoint("首幀", head, trim.sourceRange.start)
            endpoint("尾幀", tail, trim.lastFrameTime)
        }
        HStack {
            Picker("固定長度", selection: Binding(get: { trim.frameCount }, set: { frames in
                var next = trim
                next.resize(to: frames)
                update(next)
                focused = true
            })) {
                ForEach(Array(Set([30, 60, 120, 180, 300, trim.frameCount])).sorted(), id: \.self) { n in
                    if n <= trim.capacity {
                        Text("\(RenderPlan.time(atFrame: n).seconds.formatted()) 秒").tag(n)
                    }
                }
            }
            .fixedSize()
            Spacer()
            Text("\(trim.frameCount) 格 · 60 fps")
        }
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let unit = width / CGFloat(trim.capacity)
            let left = CGFloat(trim.startFrame) * unit
            let span = CGFloat(trim.frameCount) * unit
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 5).fill(.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.accentColor.opacity(0.35))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2))
                    .frame(width: max(2, span))
                    .offset(x: min(left, max(0, width - 2)))
                WheelInput { delta in
                    focused = true
                    move(trim.startFrame + delta, moving: true)
                    wheelEnd?.cancel()
                    wheelEnd = Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        if !Task.isCancelled { end() }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { event in
                    focused = true
                    let x = event.startLocation.x
                    let offset = grabOffset ?? ((left...left + span).contains(x) ? x - left : span / 2)
                    grabOffset = offset
                    move(Int64(((event.location.x - offset) / unit).rounded()), moving: true)
                }
                .onEnded { event in
                    let offset = grabOffset ?? span / 2
                    grabOffset = nil
                    move(Int64(((event.location.x - offset) / unit).rounded()))
                })
        }
        .frame(height: 36)
        .focusable()
        .focused($focused)
        .accessibilityLabel("固定長度取景框")
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { key in
            let step: Int64 = key.modifiers.contains(.shift) ? 6 : 30
            move(trim.startFrame + (key.key == .leftArrow ? -step : step))
            return .handled
        }
        .onAppear {
            focused = true
            let reader = SourcePreviewReader(folder: folder, file: file, imageLimit: 960,
                                             trimRange: trim.playableRange)
            head.select(reader, at: fraction(trim.startFrame))
            tail.select(reader, at: fraction(trim.startFrame + trim.frameCount - 1))
        }
        .onChange(of: trim.sourceRange) {
            // Undo and redo change the trim from outside the editor.
            head.settle(at: fraction(trim.startFrame))
            tail.settle(at: fraction(trim.startFrame + trim.frameCount - 1))
        }
        .onDisappear { head.close(); tail.close(); end() }
        Text("拖曳或滾動取景框 · ← → 移動 0.5 秒 · Shift + ← → 微調 0.1 秒")
            .foregroundStyle(.secondary)
            .font(.callout)
    }

    private func endpoint(_ label: String, _ preview: SourcePreview, _ time: CMTime) -> some View {
        VStack(alignment: .leading) {
            Text("\(label)  \(time.seconds, specifier: "%.3f") 秒")
            SourceFrameSurface(frame: preview.error == nil ? preview.frame : nil)
                .aspectRatio(16.0 / 9, contentMode: .fit)
            if let error = preview.error {
                Text(error).foregroundStyle(.orange)
            } else if preview.isExact, let frame = preview.frame {
                Text("PTS  \(frame.samplePTS.value) / \(frame.samplePTS.timescale)")
            } else {
                Text(preview.isUpdating ? "更新中…" : "近似畫面")
            }
        }
    }

    private func fraction(_ frame: Int64) -> Double {
        Double(frame) / Double(max(1, trim.capacity - 1))
    }

    private func move(_ frame: Int64, moving: Bool = false) {
        var next = trim
        next.move(to: frame)
        if moving && next.startFrame == trim.startFrame { return }
        update(next, moving: moving)
    }

    private func update(_ next: SlipTrim, moving: Bool = false) {
        save(next)
        let first = fraction(next.startFrame)
        let last = fraction(next.startFrame + next.frameCount - 1)
        if moving {
            head.move(to: first)
            tail.move(to: last)
        } else {
            end()
            head.settle(at: first)
            tail.settle(at: last)
        }
    }
}

/// Two-finger scrolling as a number of output frames.
struct WheelInput: NSViewRepresentable {
    let move: (Int64) -> Void
    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.move = move }

    final class WheelView: NSView {
        var move: ((Int64) -> Void)?
        private var remainder: CGFloat = 0

        override func scrollWheel(with event: NSEvent) {
            let x = event.scrollingDeltaX, y = event.scrollingDeltaY
            remainder -= (abs(x) > abs(y) ? x : y) * (event.hasPreciseScrollingDeltas ? 0.25 : 6)
            let frames = Int64(remainder)
            if frames != 0 {
                remainder -= CGFloat(frames)
                move?(frames)
            }
        }
    }
}
