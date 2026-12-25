import AVFoundation
import MusicUnderstanding

/// How a music group places its cuts. Assumes 4/4.
struct Rhythm: Codable, Equatable {
    struct Detected: Codable, Equatable {
        var bpm: Double
        /// Every beat in milliseconds of song time. Tempo may drift, so one BPM is not enough.
        var beats: [Int]
        /// Index of the first beat that starts a bar. Earlier beats are a pickup.
        var downbeat: Int
        /// False when most detected bars do not have four beats.
        var fourFour: Bool
    }

    var detected: Detected?
    /// Set by hand or by tapping. Replaces the detected beats with an even grid.
    var bpm: Double?
    /// -1 halves and 1 doubles the detected beats.
    var density = 0
    /// Fine alignment of beat 1 in milliseconds.
    var offset = 0
    /// Moves beat 1 to a later detected beat.
    var firstBeat = 0
    /// Nil picks whole bars close to five seconds.
    var slotBeats: Int?

    static let bpmRange = 20.0...400.0

    var tempo: Double { bpm ?? (detected?.bpm ?? 120) * pow(2, Double(density)) }
    var slot: Int { slotBeats ?? Self.automaticSlot(bpm: tempo) }

    /// Whole bars nearest five seconds. Ties prefer 8 or 16 beats.
    static func automaticSlot(bpm: Double) -> Int {
        func distance(_ beats: Int) -> Double { abs(Double(beats) * 60 / bpm - 5) }
        let bars = Array(stride(from: 4, through: 64, by: 4))
        let nearest = bars.map(distance).min() ?? 0
        let tied = bars.filter { distance($0) - nearest < 1e-6 }
        return tied.first { $0 == 8 || $0 == 16 } ?? tied[0]
    }

    var isValid: Bool {
        guard Self.bpmRange.contains(tempo), (-1...1).contains(density), (0...3).contains(firstBeat),
              slotBeats.map({ $0 > 0 }) ?? true, detected != nil || bpm != nil else { return false }
        guard let detected else { return true }
        return detected.beats.count > 1 && detected.beats.indices.contains(detected.downbeat)
            && zip(detected.beats, detected.beats.dropFirst()).allSatisfy { $0 < $1 }
    }
}

/// Beat positions in output frames. Beat 0 is the start of the first bar.
struct BeatGrid: Equatable {
    let period: Double
    private let lines: [Double]
    private let origin: Int

    init(_ rhythm: Rhythm) {
        let framesPerMillisecond = Double(RenderPlan.framesPerSecond) / 1000
        period = Double(RenderPlan.framesPerSecond) * 60 / rhythm.tempo
        let shift = Double(rhythm.offset) * framesPerMillisecond
        let beats = (rhythm.detected?.beats ?? [0]).map { Double($0) * framesPerMillisecond + shift }
        let downbeat = rhythm.detected?.downbeat ?? 0
        let first: Int
        if rhythm.bpm != nil || beats.count < 2 {
            lines = [beats[downbeat]]
            first = 0
        } else if rhythm.density > 0 {
            lines = zip(beats, beats.dropFirst()).flatMap { [$0, ($0 + $1) / 2] } + [beats[beats.count - 1]]
            first = downbeat * 2
        } else if rhythm.density < 0 {
            lines = beats.indices.filter { ($0 - downbeat) % 2 == 0 }.map { beats[$0] }
            first = downbeat / 2
        } else {
            lines = beats
            first = downbeat
        }
        origin = first + rhythm.firstBeat
    }

    /// Continues at the average tempo outside the detected beats.
    private func line(_ index: Int) -> Double {
        if index < 0 { return lines[0] + Double(index) * period }
        if index >= lines.count { return lines[lines.count - 1] + Double(index - lines.count + 1) * period }
        return lines[index]
    }

    func position(ofBeat beat: Double) -> Double {
        let whole = beat.rounded(.down), index = origin + Int(whole)
        return line(index) + (beat - whole) * (line(index + 1) - line(index))
    }

    /// Exact half frames go to the later frame.
    func frame(ofBeat beat: Double) -> Int64 {
        Int64((position(ofBeat: beat) + 0.5 + 1e-6).rounded(.down))
    }

    func beat(at frame: Double) -> Double {
        let index: Int
        if frame < lines[0] {
            index = Int(((frame - lines[0]) / period).rounded(.down))
        } else if frame >= lines[lines.count - 1] {
            index = lines.count - 1 + Int(((frame - lines[lines.count - 1]) / period).rounded(.down))
        } else {
            var low = 0, high = lines.count - 1
            while high - low > 1 {
                let middle = (low + high) / 2
                if lines[middle] <= frame { low = middle } else { high = middle }
            }
            index = low
        }
        let start = line(index)
        return Double(index - origin) + (frame - start) / (line(index + 1) - start)
    }
}

enum BeatAnalyzer {
    struct NoRhythm: LocalizedError {
        var errorDescription: String? { "找不到穩定的節拍。可以手動輸入 BPM，或跟著音樂敲拍。" }
    }

    static func analyze(_ url: URL) async throws -> Rhythm.Detected {
        let access = MediaFolderAccess(url)
        defer { withExtendedLifetime(access) {} }
        let session = try await MusicUnderstandingSession(asset: AVURLAsset(url: url))
        guard let rhythm = try await session.analyze(for: [.rhythm]).rhythm else { throw NoRhythm() }
        return try detected(beats: rhythm.beats, bars: rhythm.bars, bpm: rhythm.beatsPerMinute.map(Double.init))
    }

    static func detected(beats: [CMTime], bars: [CMTime], bpm: Double?) throws -> Rhythm.Detected {
        func milliseconds(_ times: [CMTime]) -> [Int] {
            times.filter(\.isNumeric).map { Int(($0.seconds * 1000).rounded()) }
        }
        var ordered: [Int] = []
        for beat in milliseconds(beats) where beat > (ordered.last ?? .min) { ordered.append(beat) }
        guard ordered.count >= 8 else { throw NoRhythm() }
        let gaps = zip(ordered.dropFirst(), ordered).map(-).sorted()
        let tempo = bpm ?? 60_000 / Double(gaps[gaps.count / 2])
        guard Rhythm.bpmRange.contains(tempo) else { throw NoRhythm() }

        func nearest(_ time: Int) -> Int {
            ordered.indices.min { abs(ordered[$0] - time) < abs(ordered[$1] - time) } ?? 0
        }
        let starts = milliseconds(bars).map(nearest)
        let full = zip(starts.dropFirst(), starts).filter { $0 - $1 == 4 }.count
        return .init(bpm: tempo, beats: ordered, downbeat: starts.first ?? 0,
                     fourFour: starts.count > 1 && full * 2 >= starts.count - 1)
    }

    /// Nil until there are enough steady taps.
    static func bpm(taps: [Date]) -> Double? {
        guard taps.count >= 4, let first = taps.first, let last = taps.last, last > first else { return nil }
        let bpm = Double(taps.count - 1) * 60 / last.timeIntervalSince(first)
        return Rhythm.bpmRange.contains(bpm) ? (bpm * 10).rounded() / 10 : nil
    }
}
