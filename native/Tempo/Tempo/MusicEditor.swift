import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Chooses the song and rhythm. Everything here is a draft until the user applies it.
struct MusicEditor: View {
    let store: ProjectStore
    @Environment(\.dismiss) private var dismiss

    @State private var track: Project.Track?
    @State private var url: URL?
    @State private var rhythm: Rhythm?
    @State private var tempoText = ""
    @State private var taps: [Date] = []
    @State private var analysis: Task<Void, Never>?
    @State private var analyzing = false
    @State private var message: String?
    @State private var importing = false
    @State private var player: AVAudioPlayer?
    @State private var access: MediaFolderAccess?

    var body: some View {
        let draft = store.project.changingMusic(to: track, rhythm: rhythm)
        VStack(alignment: .leading, spacing: 16) {
            song
            if let message { Text(message).foregroundStyle(.orange) }
            Divider()
            Toggle("按拍編排", isOn: Binding(get: { rhythm != nil }, set: { enable($0) }))
                .toggleStyle(.switch)
            if rhythm != nil { controls }
            Divider()
            MusicChangePreview(before: store.project, after: draft)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("套用") {
                    store.setMusic(track, rhythm: rhythm)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(analyzing || draft == store.project)
            }
        }
        .padding(20)
        .frame(width: 560)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): choose(url)
            case .failure(let error): message = error.localizedDescription
            }
        }
        .onAppear {
            track = store.project.song
            rhythm = store.project.rhythm
            url = store.songURL
            showTempo()
            if track != nil, url == nil { message = "找不到這首歌，請重新選擇。" }
            prepare()
        }
        .onDisappear {
            analysis?.cancel()
            player?.stop()
        }
    }

    private var song: some View {
        HStack {
            Button("選擇配樂", systemImage: "music.note") { importing = true }
            Text(track?.name ?? "未加入配樂")
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(track == nil ? .secondary : .primary)
            if analyzing { ProgressView().controlSize(.small).accessibilityLabel("正在分析節拍") }
            Spacer()
            if let player {
                SwiftUI.TimelineView(.animation) { _ in
                    HStack {
                        if let rhythm { BeatLamps(grid: BeatGrid(rhythm), player: player) }
                        Button(player.isPlaying ? "暫停" : "試聽",
                               systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                            if player.isPlaying { player.pause() } else { player.play() }
                        }
                    }
                }
            }
            if track != nil {
                Button("移除") {
                    analysis?.cancel()
                    analyzing = false
                    track = nil
                    url = nil
                    message = nil
                    prepare()
                }
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("BPM").foregroundStyle(.secondary)
                HStack {
                    TextField("BPM", text: $tempoText).frame(width: 64).onSubmit(commitTempo)
                    Button("÷2") { scale(-1) }
                    Button("×2") { scale(1) }
                    Button(taps.count > 1 ? "敲拍 \(taps.count)" : "敲拍", action: tap)
                        .help("跟著音樂連續按四下以上")
                    if rhythm?.detected != nil, rhythm?.bpm != nil {
                        Button("改回偵測結果") {
                            rhythm?.bpm = nil
                            showTempo()
                        }
                    }
                }
            }
            GridRow {
                Text("第 1 拍").foregroundStyle(.secondary)
                HStack {
                    Button("−10 ms") { rhythm?.offset -= 10 }
                    Text("\(rhythm?.offset ?? 0) ms").monospacedDigit().frame(width: 64)
                    Button("+10 ms") { rhythm?.offset += 10 }
                    Button("往後一拍") { rhythm?.firstBeat = ((rhythm?.firstBeat ?? 0) + 1) % 4 }
                }
            }
            GridRow {
                Text("每格").foregroundStyle(.secondary)
                Picker("每格", selection: Binding(get: { rhythm?.slotBeats }, set: { rhythm?.slotBeats = $0 })) {
                    let bpm = rhythm?.tempo ?? 120
                    Text("自動 · \(slotName(Rhythm.automaticSlot(bpm: bpm), bpm))").tag(Int?.none)
                    ForEach([4, 8, 12, 16], id: \.self) { Text(slotName($0, bpm)).tag(Int?.some($0)) }
                }
                .labelsHidden().fixedSize()
            }
        }
        if rhythm?.detected?.fourFour == false {
            Label("這首歌可能不是 4/4 拍，切點以四拍一小節計算。請試聽確認。", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        }
    }

    private func slotName(_ beats: Int, _ bpm: Double) -> String {
        "\(beats) 拍（\(String(format: "%.2f", Double(beats) * 60 / bpm)) 秒）"
    }

    private func enable(_ on: Bool) {
        guard on else { return rhythm = nil }
        rhythm = Rhythm(bpm: 120)
        showTempo()
        analyze()
    }

    private func choose(_ picked: URL) {
        // Keep reading access open until the sheet closes.
        access = MediaFolderAccess(picked)
        url = picked
        track = store.track(for: picked)
        message = nil
        prepare()
        analyze()
    }

    private func prepare() {
        player?.stop()
        player = nil
        guard let url else { return }
        if access == nil { access = MediaFolderAccess(url) }
        do {
            player = try AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
        } catch { message = "無法播放這首歌：\(error.localizedDescription)" }
    }

    private func analyze() {
        analysis?.cancel()
        guard let url else { return }
        analyzing = true
        analysis = Task {
            do {
                let detected = try await BeatAnalyzer.analyze(url)
                guard !Task.isCancelled else { return }
                rhythm = Rhythm(detected: detected, slotBeats: rhythm?.slotBeats)
                showTempo()
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
            analyzing = false
        }
    }

    private func showTempo() {
        tempoText = rhythm.map { $0.tempo.formatted(.number.precision(.fractionLength(0...1)).grouping(.never)) } ?? ""
        taps = []
    }

    private func commitTempo() {
        guard let bpm = Double(tempoText), Rhythm.bpmRange.contains(bpm) else { return showTempo() }
        rhythm?.bpm = bpm
    }

    private func scale(_ step: Int) {
        guard var next = rhythm else { return }
        if let bpm = next.bpm { next.bpm = bpm * pow(2, Double(step)) }
        else { next.density += step }
        guard next.isValid else { return }
        rhythm = next
        showTempo()
    }

    private func tap() {
        let now = Date.now
        // A pause starts a new count.
        if let last = taps.last, now.timeIntervalSince(last) > 2 { taps = [] }
        taps.append(now)
        if let bpm = BeatAnalyzer.bpm(taps: taps) {
            rhythm?.bpm = bpm
            tempoText = bpm.formatted(.number.precision(.fractionLength(0...1)).grouping(.never))
        }
    }
}

/// Lights the current beat of the bar, so the user can hear and see whether beat 1 is right.
private struct BeatLamps: View {
    let grid: BeatGrid
    let player: AVAudioPlayer

    var body: some View {
        let beat = Int(grid.beat(at: player.currentTime * Double(RenderPlan.framesPerSecond)).rounded(.down))
        HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { index in
                Circle()
                    .fill(player.isPlaying && ((beat % 4) + 4) % 4 == index
                          ? (index == 0 ? Color.orange : .accentColor) : Color.secondary.opacity(0.3))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct MusicChangePreview: View {
    let before: Project
    let after: Project

    var body: some View {
        let old = Dictionary(uniqueKeysWithValues: before.shots.map { ($0.card, $0) })
        let shots = after.shots
        let short = shots.filter { $0.status == .short }.count
        let free = shots.filter { $0.status == .free }.count
        let crossing = shots.filter(\.crossesSplit).count
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("變更預覽").font(.headline)
                Spacer()
                Text("\(seconds(before.shots)) → \(seconds(shots)) 秒").monospacedDigit()
            }
            if shots.isEmpty {
                Text("還沒有留用的片段。之後留用的片段會照這個節奏取長度。").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 14) {
                    Text("共 \(shots.count) 段")
                    if free > 0 { Text("Free \(free)") }
                    if crossing > 0 { Text("跨分割線 \(crossing)") }
                    if short > 0 { Text("待調整 \(short)").foregroundStyle(.orange) }
                }
                .foregroundStyle(.secondary)
                List(shots, id: \.card) { shot in
                    HStack {
                        Text(shot.source.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(old[shot.card].map { seconds([$0]) } ?? "–") → \(seconds([shot])) 秒")
                        Text(name(shot)).frame(width: 64, alignment: .trailing)
                            .foregroundStyle(shot.status == .short ? .orange : .secondary)
                    }
                    .monospacedDigit()
                }
                .frame(height: 160)
                if let rhythm = after.rhythm, let first = shots.first, case .aligned(let beats) = first.status,
                   abs(Double(first.frames) / Double(RenderPlan.framesPerSecond) - Double(beats) * 60 / rhythm.tempo) > 0.1 {
                    Text("第 1 段會配合歌曲的第一個小節伸縮，後面的切點才會落在拍子上。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func seconds(_ shots: [Shot]) -> String {
        String(format: "%.2f", Double(shots.reduce(0) { $0 + $1.frames }) / Double(RenderPlan.framesPerSecond))
    }

    private func name(_ shot: Shot) -> String {
        switch shot.status {
        case .aligned(let beats): "\(beats) 拍"
        case .seconds: "秒數"
        case .free: "Free"
        case .short: "待調整"
        }
    }
}
