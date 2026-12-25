import CoreMedia
import SwiftUI

/// Reframing one shot without leaving the storyboard below.
struct RefineView: View {
    let reviewer: Reviewer
    @State private var zoom = 1.0
    @State private var pinched: Double?

    var body: some View {
        if let framing = reviewer.framing {
            VStack(spacing: 10) {
                title(framing)
                StageArea()
                controls(framing)
                if let clip = reviewer.store.catalog.clip(ofCard: framing.card), let file = clip.file {
                    FramingStrip(reviewer: reviewer, framing: framing, file: file, zoom: zoom)
                        .frame(height: 72)
                        .simultaneousGesture(MagnifyGesture()
                            .onChanged { pinch in
                                let start = pinched ?? zoom
                                pinched = start
                                zoom = min(max(start * pinch.magnification, 1), 12)
                            }
                            .onEnded { _ in pinched = nil })
                }
            }
            .padding(12)
            .background(Theme.panel)
            .onChange(of: framing.card) { zoom = 1 }
        }
    }

    private func title(_ framing: Framing) -> some View {
        let clip = reviewer.store.catalog.clip(ofCard: framing.card)
        return HStack(spacing: 8) {
            Text("精修").font(.headline)
            Text("故事板第 \(clip?.position ?? 0) 段").monospacedDigit()
            Text("#\(clip?.number ?? "") \(clip?.title ?? "")").foregroundStyle(Theme.secondary).lineLimit(1).help(clip?.name ?? "")
            if let warning = reviewer.framingWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            icon("上一段　[", "chevron.left") { reviewer.refineNeighbour(-1) }
            icon("下一段　]", "chevron.right") { reviewer.refineNeighbour(1) }
            Button("完成　Esc") { reviewer.finishRefining() }
        }
        .font(.callout)
        .frame(height: 24)
    }

    private func controls(_ framing: Framing) -> some View {
        let playing = reviewer.film.playing || reviewer.monitor.playing
        return HStack(spacing: 8) {
            icon(playing ? "暫停　Space" : "配樂試看　Space", playing ? "pause.fill" : "play.fill") { reviewer.togglePlay() }
            Button("接縫　⇧Space") { reviewer.playSeam() }.help("前一段結尾 1.5 秒、這一段、下一段開頭 1.5 秒")
            Button("只播素材　⌥Space") { reviewer.playSource() }.help("只播這段素材的原音，不帶配樂")
            Spacer()
            icon("縮短", "minus") { reviewer.stepLength(-1, fine: NSEvent.sentModifiers.contains(.shift)) }
            Menu {
                ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { count in
                    Button("\(count) 拍") { reviewer.setFramingBeats(count) }
                }
            } label: { Text(framing.beats.map { "\($0) 拍" } ?? (framing.isFree ? "自由" : "秒數")).monospacedDigit() }
                .menuStyle(.button).fixedSize()
                .disabled(!framing.hasRhythm)
                .accessibilityLabel("拍數")
            icon("加長", "plus") { reviewer.stepLength(1, fine: NSEvent.sentModifiers.contains(.shift)) }
            Text(String(format: "%.2f 秒", framing.trim.sourceRange.duration.seconds)).monospacedDigit()
                .frame(width: 64, alignment: .trailing)
            Button { reviewer.toggleFree() } label: {
                Magnet().stroke(framing.isFree ? Theme.secondary : Theme.highlight, lineWidth: 2.5)
                    .frame(width: 11, height: 11).frame(width: 26, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(framing.isFree ? "吸附長度" : "鎖定自由長度，換歌時不重算")
            .accessibilityLabel(framing.isFree ? "吸附長度" : "鎖定自由長度")
            Spacer()
            Image(systemName: "minus.magnifyingglass").foregroundStyle(Theme.secondary)
            Slider(value: $zoom, in: 1...12).frame(width: 100).accessibilityLabel("膠捲縮放")
        }
        .controlSize(.small)
        .font(.callout)
        .frame(height: 26)
    }

    private func icon(_ name: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 24).contentShape(.rect) }
            .buttonStyle(.plain)
            .help(name)
            .accessibilityLabel(name)
    }
}

/// The whole unbroken footage with the part the film uses. Drag the middle to slide it, the ends to change its length.
private struct FramingStrip: View {
    let reviewer: Reviewer
    let framing: Framing
    let file: MediaFile
    let zoom: Double
    @State private var position = ScrollPosition()

    private static let grip: CGFloat = 9

    var body: some View {
        let trim = framing.trim
        GeometryReader { geometry in
            let width = max(1, geometry.size.width * zoom), scale = width / Double(trim.capacity)
            let left = Double(trim.startFrame) * scale, right = Double(trim.startFrame + trim.frameCount) * scale
            ScrollView(.horizontal, showsIndicators: zoom > 1) {
                ZStack(alignment: .topLeading) {
                    Filmstrip(file: file, range: trim.playableRange)
                    Color.black.opacity(0.6).frame(width: max(0, left))
                    Color.black.opacity(0.6).frame(width: max(0, width - right)).offset(x: right)
                    marks(scale)
                    frame(left, right, geometry.size.height)
                    WheelInput { reviewer.slide(byWheel: $0) }
                }
                .frame(width: width, height: geometry.size.height)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        func frame(_ x: CGFloat) -> Int64 { Int64((x / scale).rounded()) }
                        if !reviewer.isReframing {
                            let x = drag.startLocation.x
                            // On a very short shot the nearer end wins.
                            let near = [(Framing.Edge.start, abs(x - left)), (.end, abs(x - right))].min { $0.1 < $1.1 }!
                            reviewer.beginReframing(near.1 <= Self.grip ? near.0 : nil, at: frame(x))
                            // A click only chooses the end.
                            if drag.translation == .zero, near.1 <= Self.grip { return }
                        }
                        reviewer.reframe(to: frame(drag.location.x), slop: Int64(8 / scale), modifiers: NSEvent.sentModifiers)
                    }
                    .onEnded { _ in reviewer.endReframing() })
            }
            .scrollPosition($position)
            .scrollDisabled(zoom == 1)
            .clipShape(.rect(cornerRadius: 5))
            .onChange(of: zoom) { center(left, right, geometry.size.width) }
            .onChange(of: reviewer.isReframing) { if !reviewer.isReframing { center(left, right, geometry.size.width) } }
            .onChange(of: trim.startFrame) { if !reviewer.isReframing { center(left, right, geometry.size.width) } }
        }
        .accessibilityElement()
        .accessibilityLabel("取用範圍")
        .accessibilityValue("\((trim.sourceRange.start - trim.playableRange.start).clock)，長 \(trim.sourceRange.duration.clock)")
        .accessibilityAdjustableAction { reviewer.nudge($0 == .increment ? 1 : -1, fine: false) }
    }

    private func center(_ left: CGFloat, _ right: CGFloat, _ visible: CGFloat) {
        if zoom > 1 { position.scrollTo(x: max(0, (left + right - visible) / 2)) }
    }

    /// Where the original was split, and what other cards use.
    private func marks(_ scale: Double) -> some View {
        let start = framing.trim.playableRange.start
        return ZStack(alignment: .topLeading) {
            ForEach(reviewer.splitLines, id: \.self) { line in
                Rectangle().fill(Theme.maybe).frame(width: 1.5)
                    .offset(x: (line.time - start).seconds * 60 * scale - 0.75)
            }
            ForEach(Array(reviewer.usedByOthers.enumerated()), id: \.offset) { _, range in
                Rectangle().fill(Theme.keep).frame(width: max(2, range.duration.seconds * 60 * scale), height: 4)
                    .offset(x: (range.start - start).seconds * 60 * scale)
            }
        }
        .allowsHitTesting(false)
    }

    private func frame(_ left: CGFloat, _ right: CGFloat, _ height: CGFloat) -> some View {
        let tint = framing.isShort ? Color.orange : framing.isFree ? Theme.free : Theme.highlight
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4).strokeBorder(tint, lineWidth: 2)
                .frame(width: max(4, right - left)).offset(x: left)
            ForEach([(Framing.Edge.start, left), (.end, right)], id: \.0) { edge, x in
                Capsule().fill(reviewer.activeEdge == edge ? Theme.playhead : tint)
                    .frame(width: reviewer.activeEdge == edge ? 8 : 5, height: height * 0.45)
                    .frame(width: 2 * Self.grip, height: height)
                    .offset(x: x - Self.grip)
            }
        }
        .allowsHitTesting(false)
    }
}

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
