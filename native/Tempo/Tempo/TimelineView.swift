import SwiftUI
import UniformTypeIdentifiers

struct TimelineView: View {
    let folder: URL
    let files: [MediaFile]
    let trims: [URL: SlipTrim]
    @Binding var soundtrack: Soundtrack
    @State private var playback = TimelinePlayback()
    @State private var importing = false
    @State private var importError: String?
    @State private var scrub: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("選擇配樂", systemImage: "music.note") { importing = true }
                if let url = soundtrack.url {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button("移除") { soundtrack.url = nil }
                } else {
                    Text("未加入配樂").foregroundStyle(.secondary)
                }
            }
            if let importError { Text(importError).foregroundStyle(.orange) }
            if let error = playback.error {
                ContentUnavailableView("無法連播", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else if let plan = playback.timeline?.plan {
                Color.black.overlay { PlayerSurface(player: playback.player) }
                    .frame(minHeight: 120)
                transport(plan)
                HStack(spacing: 20) {
                    volume("原音", $soundtrack.original)
                    volume("配樂", $soundtrack.music).disabled(soundtrack.url == nil)
                }
            } else {
                ProgressView("正在組合影片與音訊").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("依清單順序連播 · 沿用試剪範圍，未裁切取前 2 秒 · 配樂播放一次")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            do {
                soundtrack.url = try result.get()
                importError = nil
            } catch { importError = error.localizedDescription }
        }
        .task(id: soundtrack.url) {
            scrub = nil
            await playback.load(folder: folder, files: files, trims: trims, soundtrack: soundtrack)
        }
        .onChange(of: soundtrack) { old, new in
            if old.url == new.url { playback.updateMix(new) }
        }
        .onDisappear { playback.close() }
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
            Text("\(files.count) 段").foregroundStyle(.secondary)
            Text(plan.sourcePosition(atOutputFrame: frame)?.sourceID ?? "")
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("第 \(frame + 1) / \(plan.frameCount) 格").monospacedDigit()
        }
        .font(.callout)
    }

    private func volume(_ name: String, _ value: Binding<Float>) -> some View {
        HStack {
            Slider(value: value, in: 0...1) { Text(name) }
            Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit().frame(width: 48, alignment: .trailing)
        }
    }
}
