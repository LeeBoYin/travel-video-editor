import AVFoundation
import SwiftUI

/// Loudness of songs over time, for drawing them.
actor Waveforms {
    static let shared = Waveforms()
    /// Values per second.
    static let rate = 50

    struct Wave: Sendable {
        /// Peaks from 0 to 1.
        let peaks: [Float]
        var milliseconds: Int { peaks.count * 1000 / Waveforms.rate }

        /// From the first to the last moment that can be heard.
        var audible: Range<Int> {
            let floor: Float = 0.006
            guard let first = peaks.firstIndex(where: { $0 > floor }), let last = peaks.lastIndex(where: { $0 > floor }) else { return 0..<milliseconds }
            return max(0, first * 1000 / Waveforms.rate - 20)..<min(milliseconds, (last + 1) * 1000 / Waveforms.rate + 60)
        }
    }

    private var known: [URL: Task<Wave?, Never>] = [:]

    func wave(of url: URL) async -> Wave? {
        if let task = known[url] { return await task.value }
        let task = Task.detached(priority: .utility) { Self.read(url) }
        known[url] = task
        let wave = await task.value
        // A file that comes back later gets another chance.
        if wave == nil { known[url] = nil }
        return wave
    }

    private static func read(_ url: URL) -> Wave? {
        let access = MediaFolderAccess(url)
        defer { withExtendedLifetime(access) {} }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat, step = Int(format.sampleRate) / rate
        guard step > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(step * 256)) else { return nil }
        var peaks: [Float] = []
        peaks.reserveCapacity(Int(file.length) / step + 1)
        while file.framePosition < file.length {
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            for start in stride(from: 0, to: Int(buffer.frameLength), by: step) {
                var peak: Float = 0
                for channel in 0..<Int(format.channelCount) {
                    for index in start..<min(start + step, Int(buffer.frameLength)) { peak = max(peak, abs(channels[channel][index])) }
                }
                peaks.append(min(1, peak))
            }
        }
        return peaks.isEmpty ? nil : Wave(peaks: peaks)
    }
}

/// A part of a song, drawn as bars.
struct WaveformView: View {
    let url: URL?
    /// Milliseconds of the song.
    let source: Range<Int>
    var color = Theme.secondary
    @State private var wave: Waveforms.Wave?

    var body: some View {
        Canvas { context, size in
            guard let wave, source.count > 0 else { return }
            let bars = Int(size.width / 3)
            for bar in 0..<max(1, bars) {
                let from = source.lowerBound + source.count * bar / max(1, bars), to = source.lowerBound + source.count * (bar + 1) / max(1, bars)
                let first = max(0, from * Waveforms.rate / 1000), last = min(wave.peaks.count, max(first + 1, to * Waveforms.rate / 1000))
                guard first < last else { continue }
                let height = max(1, CGFloat(wave.peaks[first..<last].max() ?? 0) * size.height)
                context.fill(Path(CGRect(x: CGFloat(bar) * 3, y: (size.height - height) / 2, width: 2, height: height)), with: .color(color))
            }
        }
        .task(id: url) {
            guard let url else { return wave = nil }
            wave = await Waveforms.shared.wave(of: url)
        }
        .accessibilityHidden(true)
    }
}

/// The film from start to end in real time: music above, and how quickly the pictures change below.
struct MusicStrip: View {
    let reviewer: Reviewer
    @AppStorage("paceHints") private var hints = true

    var body: some View {
        let store = reviewer.store, film = store.catalog.film
        let count = max(1, film.last?.frames.upperBound ?? 0)
        VStack(spacing: 3) {
            GeometryReader { geometry in
                let scale = geometry.size.width / (Double(count) * 1000 / 60)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.card)
                    ForEach(Array(store.soundtrack.songs.enumerated()), id: \.offset) { _, song in
                        WaveformView(url: song.url, source: song.source, color: Theme.secondary.opacity(0.8))
                            .frame(width: max(2, Double(song.source.count) * scale), height: geometry.size.height - 4)
                            .offset(x: Double(song.start) * scale, y: 2)
                    }
                    if store.soundtrack.songs.isEmpty {
                        Text(store.project.musicGroups.isEmpty ? "還沒有配樂" : "只有節奏，還沒有選歌")
                            .font(.caption).foregroundStyle(Theme.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    ForEach(selected(film), id: \.lowerBound) { range in
                        Rectangle().fill(Theme.highlight.opacity(0.16))
                            .frame(width: max(2, Double(range.count) / Double(count) * geometry.size.width))
                            .offset(x: Double(range.lowerBound) / Double(count) * geometry.size.width)
                    }
                    PlayheadLine(film: reviewer.film, count: count)
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    guard !film.isEmpty else { return }
                    let part = min(max(drag.location.x / max(1, geometry.size.width), 0), 1)
                    reviewer.film.seek(to: Int64((part * Double(count - 1)).rounded()))
                })
            }
            HStack(spacing: 8) {
                PaceBar(store: store, count: count).frame(height: 7)
                if hints, let run = store.evenRun {
                    Text("連續 \(run) 格等長，可以在高潮加快或在風景拉長")
                        .font(.caption2).foregroundStyle(Theme.secondary).lineLimit(1).fixedSize()
                        .contextMenu { Button("不再提示等長") { hints = false } }
                        .help("右鍵可以關閉這個提示")
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("成片時間與配樂")
        .contextMenu { Toggle("提示連續等長的片段", isOn: $hints) }
    }

    private func selected(_ film: [Catalog.FilmShot]) -> [Range<Int64>] {
        let cards = Set(reviewer.chosenCards)
        return film.filter { cards.contains($0.card) }.map(\.frames)
    }
}

private struct PlayheadLine: View {
    let film: Film
    let count: Int64

    var body: some View {
        if film.isUp {
            GeometryReader { geometry in
                Rectangle().fill(Theme.playhead).frame(width: 1.5)
                    .offset(x: Double(film.playback.frame) / Double(max(1, count - 1)) * (geometry.size.width - 1.5))
            }
            .allowsHitTesting(false)
        }
    }
}

/// Short shots light, usual ones neutral, long ones dark. Shows at a glance whether the film breathes.
private struct PaceBar: View {
    let store: ProjectStore
    let count: Int64

    var body: some View {
        let project = store.project, film = store.catalog.film
        let slots = Dictionary(uniqueKeysWithValues: project.musicGroups.map { group in
            (group.id, group.pace.map { Double($0.slot) * BeatGrid($0).period } ?? (group.slotSeconds ?? 5) * 60)
        })
        Canvas { context, size in
            for shot in film {
                let slot = store.catalog.shot(shot.card)?.group.flatMap { slots[$0] } ?? 300
                let ratio = Double(shot.frames.count) / slot
                let color = ratio <= 0.62 ? Theme.highlight.opacity(0.9) : ratio < 1.5 ? Theme.secondary.opacity(0.55) : Theme.secondary.opacity(0.25)
                let x = Double(shot.frames.lowerBound) / Double(count) * size.width
                let width = Double(shot.frames.count) / Double(count) * size.width
                context.fill(Path(CGRect(x: x, y: 0, width: max(1, width - 1), height: size.height)), with: .color(color))
            }
        }
        .clipShape(.capsule)
        .help("節奏密度：亮是快切，暗是長鏡頭")
    }
}

extension ProjectStore {
    /// The longest run of ten or more shots with the same usual number of beats.
    var evenRun: Int? {
        var longest = 0, run = 0, last: (UUID?, Int)?
        for shot in catalog.shots {
            guard case .aligned(let beats) = shot.status else {
                (run, last) = (0, nil)
                continue
            }
            run = last?.0 == shot.group && last?.1 == beats ? run + 1 : 1
            last = (shot.group, beats)
            longest = max(longest, run)
        }
        return longest >= 10 ? longest : nil
    }
}

/// Room for another shot under music that goes on.
struct EmptyPlace: View {
    let store: ProjectStore
    let group: Project.MusicGroup
    let from: Int
    let length: Int

    var body: some View {
        // What sounds there, also when the song jumps or repeats a part.
        let song = group.songs(for: from + length).last { $0.start <= from }
        let url = song.flatMap { song in group.tracks.first { $0.id == song.track } }.flatMap { store.url(of: $0) }
        ZStack {
            if let song {
                let start = song.source.lowerBound + from - song.start
                WaveformView(url: url, source: start..<(start + length), color: Theme.secondary.opacity(0.35)).padding(6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.secondary.opacity(0.4), style: .init(lineWidth: 1, dash: [4, 4])) }
    }
}

extension FormatStyle where Self == ClockShort {
    static var clockShort: ClockShort { ClockShort() }
}

/// Seconds as 00:24.
struct ClockShort: FormatStyle {
    func format(_ value: TimeInterval) -> String {
        let seconds = Int(max(0, value).rounded())
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
