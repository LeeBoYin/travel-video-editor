import CoreMedia
import Foundation

/// How the songs of a group fill the time of its pictures.
extension Project.Track {
    /// The part that is played, in milliseconds. Without a known duration it runs to the end of the file.
    var used: Range<Int> {
        let first = start ?? 0
        return first..<max(first + 1, min(end ?? .max, duration ?? .max))
    }

    /// The stretches played one after another, with the extra bars but without endless repeating.
    var passes: [Range<Int>] {
        let used = used
        guard let extra, extra.from >= used.lowerBound, extra.to <= used.upperBound, extra.from < extra.to else { return [used] }
        return [used.lowerBound..<extra.to] + Array(repeating: extra.from..<extra.to, count: extra.times - 1)
            + [extra.from..<used.upperBound]
    }

    /// Nil until the song has been read.
    var playedLength: Int? { duration == nil && end == nil ? nil : passes.map(\.count).reduce(0, +) }
}

extension Rhythm {
    /// Whole bars between the first downbeat and the end of the song, for repeating without a stumble.
    func bars(in used: Range<Int>) -> Range<Int>? {
        guard used.upperBound < .max else { return nil }
        if bpm == nil, let detected {
            let every = density < 0 ? 8 : 4
            let starts = stride(from: detected.downbeat + firstBeat, to: detected.beats.count, by: every)
                .map { detected.beats[$0] + offset }.filter(used.contains)
            // Four-bar phrases repeat more naturally than odd ones.
            let count = starts.count - 1
            guard count > 0 else { return nil }
            return starts[0]..<starts[count >= 4 ? count / 4 * 4 : count]
        }
        let beat = 60_000 / tempo, bar = beat * 4
        var first = Double((detected.map { $0.beats[$0.downbeat] } ?? 0) + offset) + Double(firstBeat) * beat
        while first < Double(used.lowerBound) { first += bar }
        let count = Int((Double(used.upperBound) - first) / bar)
        guard count > 0 else { return nil }
        return Int(first.rounded())..<Int((first + Double(count >= 4 ? count / 4 * 4 : count) * bar).rounded())
    }

    /// The same beats in the time of the film, when only parts of the song play, or some play twice.
    func following(_ passes: [Range<Int>]) -> Rhythm {
        guard let first = passes.first, passes.count > 1 || first.lowerBound > 0 else { return self }
        var next = self
        guard bpm == nil, let detected else {
            next.offset -= first.lowerBound
            return next
        }
        let gap = 60_000 / detected.bpm * 0.4
        var beats: [Int] = [], downbeat: Int?, start = 0
        for pass in passes {
            for (index, beat) in detected.beats.enumerated() where pass.contains(beat) {
                let time = start + beat - pass.lowerBound
                if let last = beats.last, Double(time - last) < gap { continue }
                // Eight beats are whole bars at every density.
                if downbeat == nil, (index - detected.downbeat) % 8 == 0 { downbeat = beats.count }
                beats.append(time)
            }
            start += pass.upperBound == .max ? 0 : pass.count
        }
        guard beats.count > 1 else { return self }
        next.detected = .init(bpm: detected.bpm, beats: beats, downbeat: downbeat ?? 0, fourFour: detected.fourFour)
        return next
    }
}

extension Project.MusicGroup {
    static let usualOverlap = 3000

    /// The user's name for it, or that of its song.
    var name: String {
        if let title { return title }
        if tracks.count > 1 { return "\(tracks.count) 首歌" }
        if let track = tracks.first { return (track.name as NSString).deletingPathExtension }
        return rhythm.map { "\(Int($0.tempo.rounded())) BPM" } ?? "配樂"
    }

    /// Half an hour. Longer films keep the average tempo after it.
    private static let loopLimit = 30 * 60_000

    /// Several songs play as a list by seconds, so one beat grid cannot fit them.
    var pace: Rhythm? {
        guard tracks.count < 2, let rhythm else { return nil }
        guard let track = tracks.first else { return rhythm }
        return rhythm.following(passes(of: track, until: Self.loopLimit))
    }

    func passes(of track: Project.Track, until length: Int) -> [Range<Int>] {
        guard loops == true, tracks.count == 1, track.used.upperBound < .max else { return track.passes }
        let bars = rhythm?.bars(in: track.used) ?? track.used
        var passes = [track.used.lowerBound..<bars.upperBound], filled = passes[0].count
        while filled < length, passes.count < 2000 {
            passes.append(bars)
            filled += bars.count
        }
        return passes
    }

    /// How long the music lasts, or nil when it has no end of its own.
    var musicLength: Int? {
        guard loops != true, !tracks.isEmpty else { return nil }
        let lengths = tracks.compactMap(\.playedLength)
        guard lengths.count == tracks.count else { return nil }
        return lengths.reduce(0, +) - joins.reduce(0, +)
    }

    /// Overlap after every song but the last. Never more than half of a short song.
    private var joins: [Int] {
        zip(tracks, tracks.dropFirst()).map { a, b in
            min(overlap ?? Self.usualOverlap, (a.playedLength ?? .max) / 2, (b.playedLength ?? .max) / 2)
        }
    }

    /// Everything that sounds in the first `length` milliseconds of the group.
    func songs(for length: Int) -> [Song] {
        var songs: [Song] = [], start = 0
        let joins = joins
        for (index, track) in tracks.enumerated() where start < length {
            let before = index > 0 ? joins[index - 1] : 0, after = index < joins.count ? joins[index] : 0
            var time = start
            let passes = passes(of: track, until: length - start)
            for (part, pass) in passes.enumerated() where time < length {
                // Repeats join on a beat. A very short blend hides the edge without softening the beat.
                let blend = part > 0 ? min(30, pass.lowerBound) : 0
                let room = length - time
                let cut = pass.upperBound == .max || pass.count >= room
                var song = Song(track: track.id, source: (pass.lowerBound - blend)..<(cut ? pass.lowerBound + room : pass.upperBound),
                                start: time - blend, volume: Float(track.volume))
                song.fadeIn = part > 0 ? blend : max(before, track.fadeIn ?? 0)
                let last = part == passes.count - 1
                song.fadeOut = cut && room < pass.count ? min(track.fadeOut ?? Song.usualFade, song.source.count / 2)
                    : last ? max(after, track.fadeOut ?? 0) : 30
                songs.append(song)
                time += pass.upperBound == .max ? room : pass.count
            }
            start = time - after
        }
        return songs
    }
}

/// A stretch of one song at its place in the film. Milliseconds throughout.
struct Song: Hashable {
    /// The music ends gently when the pictures end before it.
    static let usualFade = 2000

    var track: UUID
    var url: URL? = nil
    var source: Range<Int>
    var start: Int
    var volume: Float = 1
    var fadeIn = 0
    var fadeOut = 0
    var end: Int { start + source.count }
}

/// Where the music steps back for the original sound. Milliseconds of film time.
struct Duck: Hashable {
    /// Fades before and after, provisional until it has been listened to.
    static let fade = 800

    var range: Range<Int>
    var level: Float

    /// One continuous envelope. Close ranges stay down in between, instead of coming up for a moment.
    static func merged(_ ducks: [Duck]) -> [Duck] {
        var result: [Duck] = []
        for duck in ducks.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard let last = result.last, duck.range.lowerBound - last.range.upperBound < 2 * fade else {
                result.append(duck)
                continue
            }
            if duck.level == last.level {
                result[result.count - 1].range = last.range.lowerBound..<max(last.range.upperBound, duck.range.upperBound)
            } else {
                result[result.count - 1].range = last.range.lowerBound..<duck.range.lowerBound
                result.append(duck)
            }
        }
        return result
    }

    /// The level at a time, with straight fades around every range.
    static func level(_ ducks: [Duck], at time: Int) -> Float {
        var level: Float = 1
        for duck in ducks {
            let away = max(duck.range.lowerBound - time, time - duck.range.upperBound, 0)
            guard away < fade else { continue }
            level = min(level, duck.level + (1 - duck.level) * Float(away) / Float(fade))
        }
        return level
    }
}

/// All sound decisions of the film, worked out from the project.
struct SoundPlan: Equatable {
    var songs: [Song] = []
    var ducks: [Duck] = []
    /// Volume of the original sound, by position in the film.
    var gains: [Int: Float] = [:]
}

extension Project {
    static let usualSoundJoin = 500

    /// `shots` may leave out ones whose file is missing, so what is heard fits what is seen.
    func soundPlan(for shots: [Shot]) -> SoundPlan {
        var plan = SoundPlan(), frame: Int64 = 0, starts: [UUID: (Int64, Int64)] = [:]
        let card = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        let quiet = Set(chapters.filter { $0.originalOnly == true }.map(\.id))
        for (index, shot) in shots.enumerated() {
            let range = frame..<(frame + shot.frames)
            frame = range.upperBound
            guard let card = card[shot.card] else { continue }
            if let group = shot.group { starts[group] = (starts[group]?.0 ?? range.lowerBound, range.upperBound) }
            var level: Float?, gain = Float(card.muted ? 0 : card.volume)
            switch card.sound {
            case .originalOnly: level = 0
            case .breathe, .breatheSilent:
                level = card.sound == .breathe ? 0.15 : 0
                if !card.muted { gain = 1 }
            case nil: break
            }
            if quiet.contains(shot.chapter) { level = 0 }
            if let level { plan.ducks.append(Duck(range: range.milliseconds, level: level)) }
            plan.gains[index] = shot.isStill ? 0 : gain
        }
        plan.ducks = Duck.merged(plan.ducks)
        for group in musicGroups {
            guard let (first, last) = starts[group.id] else { continue }
            let range = (first..<last).milliseconds
            plan.songs += group.songs(for: range.count).map { song in
                var song = song
                song.start += range.lowerBound
                return song
            }
        }
        plan.songs.sort { $0.start < $1.start }
        return plan
    }
}

extension Range where Bound == Int64 {
    /// Output frames as milliseconds.
    var milliseconds: Range<Int> { Int(lowerBound * 1000 / 60)..<Int(upperBound * 1000 / 60) }
}
