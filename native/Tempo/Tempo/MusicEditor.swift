import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Songs and rhythm of one music group. Everything here is a draft until the user applies it.
struct MusicEditor: View {
    let reviewer: Reviewer
    let target: Reviewer.MusicTarget
    @Environment(\.dismiss) private var dismiss

    /// The project as it would be with an empty group in place, before any music.
    @State private var base = Project()
    @State private var group = Project.MusicGroup(chapters: [])
    @State private var urls: [UUID: URL] = [:]
    @State private var access: [UUID: MediaFolderAccess] = [:]
    @State private var chosen: UUID?
    @State private var tempoText = ""
    @State private var taps: [Date] = []
    @State private var analysis: Task<Void, Never>?
    @State private var analyzing = false
    @State private var message: String?
    @State private var importing = false
    @State private var player: AVAudioPlayer?
    @State private var playing: UUID?
    @State private var ready = false
    @AppStorage(Composer.enabledKey) private var offersAI = true

    private var store: ProjectStore { reviewer.store }
    private var isNew: Bool { !store.project.musicGroups.contains { $0.id == group.id } }
    private var track: Project.Track? { group.tracks.first { $0.id == chosen } ?? group.tracks.first }

    var body: some View {
        let after = ready ? result(base) : store.project
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("配樂與節奏").font(.title3.weight(.semibold))
                Text(coverage).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("加入歌曲…", systemImage: "music.note") { importing = true }
            }
            songs
            if let message { Text(message).foregroundStyle(.orange) }
            Divider()
            pace
            Divider()
            MusicChangePreview(before: store.project, after: after, group: group.id)
            HStack {
                if !isNew { Button("移除配樂並解除群組") { ungroup() } }
                Button(offersAI ? "AI 配樂與作曲說明…" : "作曲說明…") {
                    if isNew || after != store.project { apply() }
                    reviewer.sheet = .score(group.id)
                }
                .help("先套用目前的設定，再整理給作曲服務的文字")
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("套用") {
                    apply()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(analyzing || !ready || after == store.project)
            }
        }
        .padding(20)
        .frame(width: 680)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let picked): add(picked)
            case .failure(let error): message = error.localizedDescription
            }
        }
        .onAppear(perform: load)
        .onDisappear {
            analysis?.cancel()
            player?.stop()
        }
    }

    // MARK: Draft

    private var coverage: String {
        let names = base.orderedChapters.filter { group.chapters.contains($0.id) }.map { $0.title ?? "整部片" }
        return names.count > 3 ? "涵蓋 \(names.count) 章" : names.joined(separator: "、")
    }

    private func load() {
        guard !ready else { return }
        var project = store.project, fresh: [URL] = []
        switch target {
        case .group(let id): group = project.musicGroups.first { $0.id == id } ?? group
        case .add(let id, let songs):
            group = project.musicGroups.first { $0.id == id } ?? group
            fresh = songs
        case .score(let id, let song, let loops):
            group = project.musicGroups.first { $0.id == id } ?? group
            // The earlier music can be brought back.
            if !group.tracks.isEmpty { group.draft = .init(tracks: group.tracks, rhythm: group.rhythm, loops: group.loops) }
            group.tracks = []
            group.loops = loops ? true : nil
            fresh = [song]
        case .chapters(let ids, let songs):
            let before = project.shots
            let id = UUID()
            project.group(ids, id: id)
            project.holdLengths(before)
            group = project.musicGroups.first { $0.id == id } ?? group
            fresh = songs
        }
        base = project
        ready = true
        for track in group.tracks { urls[track.id] = store.url(of: track) }
        chosen = group.tracks.first?.id
        showTempo()
        let lost = group.tracks.filter { urls[$0.id] == nil }.map(\.name)
        if !lost.isEmpty { message = "找不到這些歌：\(lost.joined(separator: "、"))。請移除後重新加入。" }
        if !fresh.isEmpty { add(fresh) }
        Task { for track in group.tracks { await measure(track.id) } }
    }

    private func result(_ project: Project) -> Project {
        let draft = group
        return project.aligning(draft.id) { group in
            let members = group.chapters
            group = draft
            group.chapters = members
        }
    }

    private func apply() {
        store.edit("變更配樂與節奏") { $0 = result(base) }
    }

    private func ungroup() {
        store.edit("解除配樂群組") { $0.ungroup(group.id) }
        dismiss()
    }

    private func edit(_ id: UUID, _ change: (inout Project.Track) -> Void) {
        guard let index = group.tracks.firstIndex(where: { $0.id == id }) else { return }
        change(&group.tracks[index])
    }

    private func add(_ picked: [URL]) {
        let first = group.tracks.isEmpty
        message = nil
        var fresh: [UUID] = []
        for url in picked {
            let track = store.track(for: url)
            access[track.id] = MediaFolderAccess(url)
            urls[track.id] = url
            group.tracks.append(track)
            fresh.append(track.id)
        }
        chosen = fresh.first
        if group.tracks.count > 1 {
            group.rhythm = nil
            group.loops = nil
        }
        Task { for id in fresh { await measure(id) } }
        if first, picked.count == 1 { analyze() }
    }

    /// Reads the length, and leaves out silence at both ends of songs in a list.
    private func measure(_ id: UUID) async {
        guard let url = urls[id], let wave = await Waveforms.shared.wave(of: url) else { return }
        let trims = group.tracks.count > 1
        edit(id) { track in
            if track.duration == nil { track.duration = wave.milliseconds }
            guard trims, track.start == nil, track.end == nil else { return }
            let audible = wave.audible
            if audible.lowerBound > 200 { track.start = audible.lowerBound }
            if wave.milliseconds - audible.upperBound > 200 { track.end = audible.upperBound }
        }
    }

    // MARK: Songs

    @ViewBuilder private var songs: some View {
        if group.tracks.isEmpty {
            HStack {
                Image(systemName: "music.note").foregroundStyle(.secondary)
                Text("還沒有選歌。可以先用 BPM 排片，或從 Finder 拖一首歌進來。").foregroundStyle(.secondary)
                Spacer()
                if group.draft != nil { Button("換回之前的配樂", action: restoreDraft) }
            }
            .padding(12).frame(maxWidth: .infinity)
            .background(Theme.card, in: .rect(cornerRadius: 7))
            .dropDestination(for: URL.self) { urls, _ in
                add(urls)
                return !urls.isEmpty
            }
        } else {
            VStack(spacing: 4) {
                ForEach(Array(group.tracks.enumerated()), id: \.element.id) { index, track in row(track, index) }
            }
            .dropDestination(for: URL.self) { urls, _ in
                add(urls)
                return !urls.isEmpty
            }
            if let track { detail(track) }
            HStack {
                if group.tracks.count == 1 {
                    Toggle("循環到畫面結束", isOn: Binding(get: { group.loops == true }, set: { group.loops = $0 ? true : nil }))
                        .help("片長還沒定時先用這首歌的律動排片，之後再換正式配樂。")
                } else {
                    Text("歌曲重疊").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { Double(group.overlap ?? Project.MusicGroup.usualOverlap) / 1000 },
                                          set: { group.overlap = Int(($0 * 2).rounded() * 500) }), in: 0...6).frame(width: 140)
                    Text(String(format: "%.1f 秒", Double(group.overlap ?? Project.MusicGroup.usualOverlap) / 1000)).monospacedDigit()
                }
                Spacer()
                if group.draft != nil { Button("換回之前的配樂", action: restoreDraft) }
                if let length = group.musicLength { Text("配樂共 \(TimeInterval(length) / 1000, format: .clockShort)").monospacedDigit().foregroundStyle(.secondary) }
            }
        }
    }

    private func restoreDraft() {
        guard let draft = group.draft else { return }
        let now = Project.MusicGroup.Draft(tracks: group.tracks, rhythm: group.rhythm, loops: group.loops)
        (group.tracks, group.rhythm, group.loops) = (draft.tracks, draft.rhythm, draft.loops)
        group.draft = now.tracks.isEmpty ? nil : now
        for track in group.tracks { urls[track.id] = store.url(of: track) }
        chosen = group.tracks.first?.id
        showTempo()
    }

    private func row(_ track: Project.Track, _ index: Int) -> some View {
        HStack(spacing: 8) {
            Button { play(track.id) } label: {
                Image(systemName: playing == track.id && player?.isPlaying == true ? "pause.fill" : "play.fill").frame(width: 22, height: 22).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityLabel("試聽 \(track.name)")
            if group.tracks.count > 1 { Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary) }
            Text(track.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let length = track.playedLength { Text(TimeInterval(length) / 1000, format: .clockShort).monospacedDigit().foregroundStyle(.secondary) }
            if group.tracks.count > 1 {
                Button("往前", systemImage: "chevron.up") { group.tracks.swapAt(index, index - 1) }.disabled(index == 0)
                Button("往後", systemImage: "chevron.down") { group.tracks.swapAt(index, index + 1) }.disabled(index == group.tracks.count - 1)
            }
            Button("移除", systemImage: "xmark") { remove(track.id) }
        }
        .labelStyle(.iconOnly).buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(track.id == self.track?.id ? Theme.raised : Theme.card, in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onTapGesture { chosen = track.id }
    }

    private func remove(_ id: UUID) {
        if playing == id { player?.stop() }
        analysis?.cancel()
        analyzing = false
        group.tracks.removeAll { $0.id == id }
        // The rhythm stays, so what was cut to it stays as it was.
        chosen = group.tracks.first?.id
    }

    private func detail(_ track: Project.Track) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SongTrimmer(track: track, url: urls[track.id], player: playing == track.id ? player : nil) { change in edit(track.id, change) }
            HStack(spacing: 14) {
                LabeledSlider(name: "音量", value: track.volume, range: 0...1, text: "\(Int((track.volume * 100).rounded()))%") { value in
                    edit(track.id) { $0.volume = (value * 20).rounded() / 20 }
                    player?.volume = Float(value)
                }
                LabeledSlider(name: "淡入", value: Double(track.fadeIn ?? 0) / 1000, range: 0...8, text: String(format: "%.1f 秒", Double(track.fadeIn ?? 0) / 1000)) { value in
                    edit(track.id) { $0.fadeIn = Int((value * 2).rounded() * 500) }
                }
                LabeledSlider(name: "淡出", value: Double(track.fadeOut ?? 0) / 1000, range: 0...8, text: String(format: "%.1f 秒", Double(track.fadeOut ?? 0) / 1000)) { value in
                    edit(track.id) { $0.fadeOut = Int((value * 2).rounded() * 500) }
                }
            }
            if group.tracks.count == 1, let rhythm = group.rhythm {
                HStack {
                    Text("延長").foregroundStyle(.secondary)
                    if let extra = track.extra {
                        Text("從 \(TimeInterval(extra.from) / 1000, format: .clockShort) 重複 \(extra.times) 次，多 \(String(format: "%.1f", Double((extra.to - extra.from) * extra.times) / 1000)) 秒").monospacedDigit()
                        Button("−") { edit(track.id) { $0.extra = extra.times > 1 ? .init(from: extra.from, to: extra.to, times: extra.times - 1) : nil } }
                        Button("+") { edit(track.id) { $0.extra?.times = min(20, extra.times + 1) } }
                    } else {
                        ForEach([4, 8], id: \.self) { bars in
                            Button("重複 \(bars) 小節") {
                                let place = playing == track.id ? player.map { Int($0.currentTime * 1000) } : nil
                                guard let part = rhythm.bars(bars, near: place ?? (track.used.lowerBound + track.used.upperBound) / 2, in: track.used) else {
                                    return message = "歌曲不夠長，找不到完整的 \(bars) 小節。"
                                }
                                edit(track.id) { $0.extra = .init(from: part.lowerBound, to: part.upperBound) }
                            }
                        }
                        Text("從試聽的位置開始，原本的結尾會保留").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(track.duration == nil || group.loops == true)
            }
        }
        .controlSize(.small)
    }

    private func play(_ id: UUID) {
        if playing == id, let player {
            if player.isPlaying { player.pause() } else { player.play() }
            // Redraws the button.
            playing = id
            return
        }
        player?.stop()
        guard let url = urls[id], let track = group.tracks.first(where: { $0.id == id }) else { return message = "找不到這首歌。" }
        if access[id] == nil { access[id] = MediaFolderAccess(url) }
        do {
            let next = try AVAudioPlayer(contentsOf: url)
            next.volume = Float(track.volume)
            next.currentTime = Double(track.start ?? 0) / 1000
            next.play()
            player = next
            playing = id
            chosen = id
        } catch { message = "無法播放這首歌：\(error.localizedDescription)" }
    }

    // MARK: Pace

    @ViewBuilder private var pace: some View {
        let list = group.tracks.count > 1
        HStack {
            Picker("編排", selection: Binding(get: { group.rhythm != nil && !list }, set: { enable($0) })) {
                Text("按拍編排").tag(true)
                Text("固定秒數").tag(false)
            }
            .pickerStyle(.segmented).fixedSize()
            .disabled(list)
            if analyzing { ProgressView().controlSize(.small).accessibilityLabel("正在分析節拍") }
            Spacer()
            if group.musicLength != nil, !base.shots.isEmpty { Button("配合歌長", action: fit).help("調整每段的自動長度，讓畫面總長接近這段音樂") }
        }
        if list { Text("多首歌以秒數編排，不會逐首重算鏡頭長度。").font(.caption).foregroundStyle(.secondary) }
        if group.rhythm != nil, !list { controls } else {
            HStack {
                Text("每段").foregroundStyle(.secondary)
                Slider(value: Binding(get: { group.slotSeconds ?? 5 }, set: { group.slotSeconds = ($0 * 2).rounded() / 2 }), in: 1...15).frame(width: 220)
                Text(String(format: "%.1f 秒", group.slotSeconds ?? 5)).monospacedDigit()
                Text("只影響沒有自己調過長度的片段").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The usual length that brings the pictures closest to the end of the music.
    private func fit() {
        guard let length = group.musicLength else { return }
        func total(_ change: (inout Project.MusicGroup) -> Void) -> Int {
            var next = group
            change(&next)
            let project = base.aligning(next.id) { old in
                let members = old.chapters
                old = next
                old.chapters = members
            }
            return Int(project.shots.filter { $0.group == next.id }.map(\.frames).reduce(0, +) * 1000 / 60)
        }
        if group.rhythm != nil, group.tracks.count < 2 {
            let best = [2, 4, 6, 8, 12, 16].min { a, b in
                abs(total { $0.rhythm?.slotBeats = a } - length) < abs(total { $0.rhythm?.slotBeats = b } - length)
            }
            if let best { group.rhythm?.slotBeats = best }
        } else {
            let best = stride(from: 1.0, through: 15, by: 0.5).min { a, b in
                abs(total { $0.slotSeconds = a } - length) < abs(total { $0.slotSeconds = b } - length)
            }
            if let best { group.slotSeconds = best }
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
                    if group.rhythm?.detected != nil, group.rhythm?.bpm != nil {
                        Button("改回偵測結果") {
                            group.rhythm?.bpm = nil
                            showTempo()
                        }
                    }
                    if group.rhythm?.detected == nil, !group.tracks.isEmpty { Button("偵測節拍", action: analyze).disabled(analyzing) }
                    if let player, let rhythm = group.rhythm, playing != nil {
                        SwiftUI.TimelineView(.animation) { _ in BeatLamps(grid: BeatGrid(rhythm), player: player) }
                    }
                }
            }
            GridRow {
                Text("第 1 拍").foregroundStyle(.secondary)
                HStack {
                    Button("−10 ms") { group.rhythm?.offset -= 10 }
                    Text("\(group.rhythm?.offset ?? 0) ms").monospacedDigit().frame(width: 64)
                    Button("+10 ms") { group.rhythm?.offset += 10 }
                    Button("往後一拍") { group.rhythm?.firstBeat = ((group.rhythm?.firstBeat ?? 0) + 1) % 4 }
                }
            }
            GridRow {
                Text("每格").foregroundStyle(.secondary)
                Picker("每格", selection: Binding(get: { group.rhythm?.slotBeats }, set: { group.rhythm?.slotBeats = $0 })) {
                    let bpm = group.rhythm?.tempo ?? 120
                    Text("自動 · \(slotName(Rhythm.automaticSlot(bpm: bpm), bpm))").tag(Int?.none)
                    ForEach([2, 4, 6, 8, 12, 16], id: \.self) { Text(slotName($0, bpm)).tag(Int?.some($0)) }
                }
                .labelsHidden().fixedSize()
            }
        }
        if group.rhythm?.detected?.fourFour == false {
            Label("這首歌可能不是 4/4 拍，切點以四拍一小節計算。請試聽確認。", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        }
    }

    private func slotName(_ beats: Int, _ bpm: Double) -> String {
        "\(beats) 拍（\(String(format: "%.2f", Double(beats) * 60 / bpm)) 秒）"
    }

    private func enable(_ on: Bool) {
        guard on else { return group.rhythm = nil }
        group.rhythm = Rhythm(bpm: 120)
        showTempo()
        analyze()
    }

    private func analyze() {
        analysis?.cancel()
        guard let track = group.tracks.first, let url = urls[track.id] else { return }
        analyzing = true
        analysis = Task {
            do {
                let detected = try await BeatAnalyzer.analyze(url)
                guard !Task.isCancelled else { return }
                if group.tracks.count == 1 { group.rhythm = Rhythm(detected: detected, slotBeats: group.rhythm?.slotBeats) }
                showTempo()
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
            analyzing = false
        }
    }

    private func showTempo() {
        tempoText = group.rhythm.map { $0.tempo.formatted(.number.precision(.fractionLength(0...1)).grouping(.never)) } ?? ""
        taps = []
    }

    private func commitTempo() {
        guard let bpm = Double(tempoText), Rhythm.bpmRange.contains(bpm) else { return showTempo() }
        group.rhythm?.bpm = bpm
    }

    private func scale(_ step: Int) {
        guard var next = group.rhythm else { return }
        if let bpm = next.bpm { next.bpm = bpm * pow(2, Double(step)) }
        else { next.density += step }
        guard next.isValid else { return }
        group.rhythm = next
        showTempo()
    }

    private func tap() {
        let now = Date.now
        // A pause starts a new count.
        if let last = taps.last, now.timeIntervalSince(last) > 2 { taps = [] }
        taps.append(now)
        if let bpm = BeatAnalyzer.bpm(taps: taps) {
            group.rhythm?.bpm = bpm
            tempoText = bpm.formatted(.number.precision(.fractionLength(0...1)).grouping(.never))
        }
    }
}

extension Rhythm {
    /// Whole bars starting at the downbeat closest to a time.
    func bars(_ count: Int, near time: Int, in used: Range<Int>) -> Range<Int>? {
        guard used.upperBound < .max else { return nil }
        if bpm == nil, let detected {
            let every = density < 0 ? 8 : 4
            let starts = stride(from: detected.downbeat + firstBeat, to: detected.beats.count, by: every).map { detected.beats[$0] + offset }
            let options = starts.indices.filter { starts.indices.contains($0 + count) && starts[$0] >= used.lowerBound && starts[$0 + count] <= used.upperBound }
            return options.min { abs(starts[$0] - time) < abs(starts[$1] - time) }.map { starts[$0]..<starts[$0 + count] }
        }
        let bar = 240_000 / tempo
        let first = Double((detected.map { $0.beats[$0.downbeat] } ?? 0) + offset) + Double(firstBeat) * bar / 4
        let low = ((Double(used.lowerBound) - first) / bar).rounded(.up), high = ((Double(used.upperBound) - first) / bar).rounded(.down) - Double(count)
        guard low <= high else { return nil }
        let start = first + min(max(((Double(time) - first) / bar).rounded(), low), high) * bar
        return Int(start.rounded())..<Int((start + Double(count) * bar).rounded())
    }
}

private struct LabeledSlider: View {
    let name: String
    let value: Double
    let range: ClosedRange<Double>
    let text: String
    let set: (Double) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(name).foregroundStyle(.secondary)
            Slider(value: Binding(get: { value }, set: set), in: range).frame(width: 86).accessibilityLabel(name)
            Text(text).monospacedDigit().frame(width: 46, alignment: .leading)
        }
    }
}

/// The whole song with the part that is played. Both ends can be dragged, a click moves the playhead.
private struct SongTrimmer: View {
    let track: Project.Track
    let url: URL?
    let player: AVAudioPlayer?
    let change: ((inout Project.Track) -> Void) -> Void

    private static let shortest = 3000

    var body: some View {
        GeometryReader { geometry in
            let length = max(1, track.duration ?? 1), scale = geometry.size.width / Double(length)
            let left = Double(track.used.lowerBound) * scale, right = Double(min(track.used.upperBound, length)) * scale
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(Theme.card)
                WaveformView(url: url, source: 0..<length)
                if let extra = track.extra {
                    Rectangle().fill(Theme.snap.opacity(0.25)).frame(width: Double(extra.to - extra.from) * scale).offset(x: Double(extra.from) * scale)
                }
                Rectangle().fill(.black.opacity(0.6)).frame(width: max(0, left))
                Rectangle().fill(.black.opacity(0.6)).frame(width: max(0, geometry.size.width - right)).offset(x: right)
                if let player {
                    SwiftUI.TimelineView(.animation) { _ in
                        Rectangle().fill(Theme.playhead).frame(width: 1.5).offset(x: player.currentTime * 1000 * scale)
                    }
                }
            }
            .contentShape(.rect)
            .gesture(SpatialTapGesture().onEnded { player?.currentTime = $0.location.x / scale / 1000 })
            .overlay(alignment: .topLeading) {
                handle(left, geometry.size.height) { x in
                    let time = Int(x / scale)
                    change { track in
                        track.start = min(max(0, time), min(track.used.upperBound, length) - Self.shortest)
                        track.extra = nil
                    }
                }
                handle(right, geometry.size.height) { x in
                    let time = Int(x / scale)
                    change { track in
                        track.end = max(min(length, time), track.used.lowerBound + Self.shortest)
                        track.extra = nil
                    }
                }
            }
            .coordinateSpace(.named("song"))
        }
        .frame(height: 52)
        .disabled(track.duration == nil)
    }

    private func handle(_ x: CGFloat, _ height: CGFloat, _ move: @escaping (CGFloat) -> Void) -> some View {
        Capsule().fill(Theme.highlight).frame(width: 4, height: height * 0.6)
            .frame(width: 16, height: height).contentShape(.rect)
            .pointerStyle(.columnResize)
            .offset(x: x - 8)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("song")).onChanged { move($0.location.x) })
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
    let group: UUID

    var body: some View {
        let old = Dictionary(uniqueKeysWithValues: before.shots.map { ($0.card, $0) })
        let shots = after.shots.filter { $0.group == group }
        let was = shots.compactMap { old[$0.card] }
        let short = shots.filter { $0.status == .short }.count
        let free = shots.filter { $0.status == .free }.count
        let crossing = shots.filter(\.crossesSplit).count
        let names = Dictionary(uniqueKeysWithValues: after.cards.map { ($0.id, $0.photo?.name ?? "純色") })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("變更預覽").font(.headline)
                Spacer()
                Text("畫面 \(seconds(was)) → \(seconds(shots)) 秒").monospacedDigit()
            }
            if shots.isEmpty {
                Text("這裡還沒有片段。之後留用的片段會照這個節奏取長度。").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 14) {
                    Text("共 \(shots.count) 段")
                    if free > 0 { Text("自由長度 \(free)") }
                    if crossing > 0 { Text("跨分割線 \(crossing)") }
                    if short > 0 { Text("待調整 \(short)").foregroundStyle(.orange) }
                }
                .foregroundStyle(.secondary)
                List(shots, id: \.card) { shot in
                    HStack {
                        Text(shot.source?.name ?? names[shot.card] ?? "").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(old[shot.card].map { seconds([$0]) } ?? "–") → \(seconds([shot])) 秒")
                        Text(name(shot)).frame(width: 64, alignment: .trailing)
                            .foregroundStyle(shot.status == .short ? .orange : .secondary)
                    }
                    .monospacedDigit()
                }
                .frame(height: 130)
                if let rhythm = after.musicGroups.first(where: { $0.id == group })?.pace, let first = shots.first, case .aligned(let beats) = first.status,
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
        case .free: "自由"
        case .short: "待調整"
        }
    }
}
