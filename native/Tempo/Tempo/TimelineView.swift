import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TimelineView: View {
    let shots: [TimelineShot]
    @Binding var soundtrack: Soundtrack
    @Binding var effects: RenderPlan.Effects
    var initialPreview: Int? = nil
    var export: ExportController? = nil
    /// The project the film is exported from.
    var store: ProjectStore? = nil
    var editMusic: (() -> Void)? = nil

    private struct Request: Hashable {
        let music: URL?
        let transition: AudioTransition
        let gains: [Int: Float]
        let effects: RenderPlan.Effects
        let shots: [TimelineShot]
    }

    @State private var playback = TimelinePlayback()
    @State private var scrub: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let editMusic {
                    Button("配樂與節奏", systemImage: "music.note", action: editMusic)
                }
                Text(soundtrack.url?.lastPathComponent ?? "未加入配樂")
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(soundtrack.url == nil ? .secondary : .primary)
                if let export {
                    Spacer()
                    Button("匯出 MP4", systemImage: "square.and.arrow.up") { chooseDestination(export) }
                        .disabled(export.isRunning)
                }
            }
            HStack {
                Picker("畫面", selection: $effects.dissolveFrames) {
                    Text("硬切").tag(Int64(0))
                    Text("交叉淡化 0.3 秒").tag(Int64(18))
                    Text("交叉淡化 0.5 秒").tag(Int64(30))
                }.fixedSize()
                Toggle("片頭淡入", isOn: $effects.fadeIn)
                Toggle("片尾淡出", isOn: $effects.fadeOut)
            }
            HStack {
                Picker("原音接縫", selection: $soundtrack.transition.milliseconds) {
                    Text("硬切").tag(0)
                    ForEach([300, 500, 800, 1200], id: \.self) { ms in
                        Text(String(format: "%.1f 秒", Double(ms) / 1000)).tag(ms)
                    }
                }.fixedSize()
                Picker("曲線", selection: $soundtrack.transition.curve) {
                    Text("等功率").tag(AudioTransition.Curve.equalPower)
                    Text("線性").tag(AudioTransition.Curve.linear)
                }
                .pickerStyle(.segmented).fixedSize()
                .disabled(soundtrack.transition.milliseconds == 0)
            }
            if let error = playback.error {
                ContentUnavailableView("無法連播", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                Color.black
                    .overlay { PlayerSurface(player: playback.player, layer: playback.layer) }
                    .overlay {
                        if playback.timeline == nil { Color.black.overlay { ProgressView("正在組合影片與音訊") } }
                    }
                    .frame(minHeight: 120)
                if let plan = playback.timeline?.plan {
                    transport(plan)
                    previewControls(plan)
                    HStack(spacing: 20) {
                        volume("原音", $soundtrack.original)
                        volume("配樂", $soundtrack.music).disabled(soundtrack.url == nil)
                    }
                }
            }
            Text("依清單順序連播 · 留用片段依節奏取長度，其他取前 2 秒 · 配樂播放一次")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .task(id: Request(music: soundtrack.url, transition: soundtrack.transition,
                          gains: soundtrack.gains, effects: effects, shots: shots)) {
            scrub = nil
            let requested = soundtrack
            await playback.load(shots: shots, soundtrack: requested,
                                effects: effects, initialPreview: initialPreview)
            if !Task.isCancelled, requested != soundtrack { playback.updateMix(soundtrack) }
        }
        .onChange(of: soundtrack) { old, new in
            if old.url == new.url, old.transition == new.transition, old.gains == new.gains {
                playback.updateMix(new)
            }
        }
        .onDisappear { playback.close() }
    }

    private func chooseDestination(_ export: ExportController) {
        guard !export.isRunning else { return }
        let snapshot = ExportSnapshot(access: store.map { Array($0.links.values) } ?? [], shots: shots,
                                      soundtrack: soundtrack, effects: effects)
        let panel = NSSavePanel()
        let delegate = NewFilePanelDelegate(store: store)
        panel.delegate = delegate
        panel.title = "匯出 MP4"
        panel.prompt = "匯出"
        panel.message = "請選擇新的檔名，避免覆寫既有檔案。"
        panel.nameFieldStringValue = (store?.name ?? "Tempo") + ".mp4"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        let response = withExtendedLifetime(delegate) { panel.runModal() }
        guard response == .OK, let destination = panel.url else { return }
        export.start(snapshot, to: destination)
    }

    @ViewBuilder
    private func transport(_ plan: RenderPlan) -> some View {
        let current = scrub ?? Double(playback.frame)
        let frame = Int64(current.rounded())
        HStack {
            Button(action: playback.toggle) {
                Label(playback.playing ? "暫停" : "播放",
                      systemImage: playback.playing ? "pause.fill" : "play.fill")
            }
            .keyboardShortcut(.space, modifiers: [])
            Slider(value: Binding(get: { current }, set: { scrub = $0 }),
                   in: 0...Double(max(1, plan.frameCount - 1)), step: 1) { editing in
                if !editing, let scrub {
                    playback.seek(Int64(scrub.rounded()))
                    self.scrub = nil
                }
            }
            .disabled(plan.frameCount == 1)
            .accessibilityLabel("連播位置")
            Text(String(format: "%.2f / %.2f 秒", current / 60, plan.duration.seconds))
                .monospacedDigit()
        }
        HStack {
            Text("\(shots.count) 段").foregroundStyle(.secondary)
            Text(plan.sourcePosition(atOutputFrame: frame)?.sourceID.split(separator: "/").last ?? "")
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("第 \(frame + 1) / \(plan.frameCount) 格").monospacedDigit()
        }
        .font(.callout)
    }

    @ViewBuilder
    private func previewControls(_ plan: RenderPlan) -> some View {
        let index = playback.targetIndex
        HStack {
            Picker("試看", selection: Binding(get: { index }, set: {
                playback.seek(plan.segments[$0].outputFrames.lowerBound)
            })) {
                ForEach(shots.indices, id: \.self) { i in
                    Text("第 \(i + 1) 段").tag(i)
                }
            }.fixedSize()
            Button("接縫試看 C") { playback.preview(playback.targetIndex) }
                .keyboardShortcut("c", modifiers: [])
            Button("只看下一切點") { playback.preview(playback.targetIndex, focused: true) }
                .disabled(index + 1 == shots.count)
            if playback.previewRange != nil {
                Button("回到連播") { playback.seek(playback.frame) }
            }
        }
        .disabled(scrub != nil)
        if effects.dissolveFrames > 0, plan.dissolveCuts.count < shots.count - 1 {
            let skipped = plan.segments.dropLast().enumerated().compactMap { i, segment in
                plan.dissolveCuts[segment.outputFrames.upperBound] == nil ? String(i + 1) : nil
            }
            Text("第 \(skipped.joined(separator: "、")) 段後改為硬切。請縮短轉場或在試剪保留前後各 \(effects.dissolveFrames / 2) 格，並確認片長足夠。")
                .foregroundStyle(.orange).font(.caption)
        }
    }

    private func volume(_ name: String, _ value: Binding<Float>) -> some View {
        HStack {
            Slider(value: value, in: 0...1) { Text(name) }
            Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit().frame(width: 48, alignment: .trailing)
        }
    }
}

/// Never replaces a file, and never writes among the footage.
final class NewFilePanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private let store: ProjectStore?

    init(store: ProjectStore?) { self.store = store }

    func panel(_ sender: Any, validate url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) == false else {
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: "這個檔名已存在，請改用新的檔名。"
            ])
        }
        if let folder = MainActor.assumeIsolated({ store?.folder(containing: url) }) {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "「\(folder.name)」是素材資料夾，Tempo 不會寫入。請選擇其他位置。"
            ])
        }
    }
}
