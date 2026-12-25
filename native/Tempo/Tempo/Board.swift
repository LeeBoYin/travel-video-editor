import CoreMedia

/// One storyboard card resolved to exact frames.
struct Shot: Equatable {
    enum Status: Equatable {
        case aligned(beats: Int)
        /// Seconds chosen before there was a rhythm, or an automatic length without one.
        case seconds
        case free
        /// Not enough source for the beats asked for. Plays at its real length.
        case short
    }

    var card: UUID
    /// Nil for photos and plain colours, which have no length of their own.
    let source: Project.Source?
    let trim: SlipTrim
    let status: Status
    let automatic: Bool
    /// Uses picture beyond the line where the segment was split.
    let crossesSplit: Bool
    var chapter: UUID
    /// The music group it plays under.
    var group: UUID?
    var isStill: Bool { source == nil }
    var frames: Int64 { trim.frameCount }
}

/// Walks the film from card to card. A free or short shot shifts what follows in beat space,
/// so later cuts keep their own lengths instead of silently moving.
struct BoardClock: Equatable {
    let rhythm: Rhythm?
    /// Automatic length without a rhythm, in frames. Nil leaves it to the card.
    let slot: Int64?
    let grid: BeatGrid?
    private(set) var frame: Int64 = 0
    private var beat = 0.0

    init(_ group: Project.MusicGroup?) {
        self.init(group?.pace, slot: group?.slotSeconds.map { max(6, Int64(($0 * 60).rounded())) })
    }

    init(_ rhythm: Rhythm?, slot: Int64? = nil) {
        self.rhythm = rhythm
        self.slot = slot
        grid = rhythm.map(BeatGrid.init)
        beat = grid?.beat(at: 0) ?? 0
    }

    private func end(after beats: Int, _ grid: BeatGrid) -> Double {
        let target = beat + Double(beats)
        guard frame == 0 else { return target }
        // The film may start between bar lines. The opening shot takes up the difference,
        // so every later cut lands on a bar, a half bar or a beat, like the lengths chosen.
        let step = beats % 4 == 0 ? 4.0 : beats % 2 == 0 ? 2 : 1
        let line = (target / step).rounded() * step
        return line - beat < Double(beats) / 2 ? line + step : line
    }

    func automatic(_ card: Project.Card) -> Int64 {
        slot ?? card.slot.map { max(6, Int64(($0 * 60).rounded())) } ?? Project.automaticFrames
    }

    func frames(for beats: Int) -> Int64 {
        guard let grid else { return Int64(beats) * 30 }
        return grid.frame(ofBeat: end(after: beats, grid)) - frame
    }

    mutating func advance(_ shot: Shot) {
        guard let grid else { return frame += shot.frames }
        if case .aligned(let beats) = shot.status {
            let target = end(after: beats, grid)
            frame += shot.frames
            beat = target
        } else {
            frame += shot.frames
            beat = grid.beat(at: Double(frame))
        }
    }
}

extension Project {
    static let automaticFrames: Int64 = 300

    /// The rhythm of the first music, for a film with a single group.
    var rhythm: Rhythm? { musicGroups.first?.rhythm }

    /// A stretch of the film with one clock: a music group, or a chapter without music.
    struct Section {
        let group: MusicGroup?
        let chapters: [UUID]
    }

    var sections: [Section] {
        let group = Dictionary(uniqueKeysWithValues: musicGroups.map { ($0.id, $0) })
        return arrangement.map { node in
            switch node {
            case .chapter(let id): Section(group: nil, chapters: [id])
            case .group(let id): Section(group: group[id], chapters: group[id]?.chapters ?? [])
            }
        }
    }

    /// Cards in film order. Sources that have not been read yet are left out.
    var shots: [Shot] { walk { _, _ in true } }

    /// A shot with the clock as it stands when the shot starts.
    func shotWithClock(_ card: UUID) -> (Shot, BoardClock)? {
        var found: (Shot, BoardClock)?
        walk { shot, clock in
            if shot.card == card { found = (shot, clock) }
            return found == nil
        }
        return found
    }

    /// Resolves cards one by one, with music starting anew in every section. Stops when `visit` returns false.
    @discardableResult
    private func walk(_ visit: (Shot, BoardClock) -> Bool) -> [Shot] {
        let lookup = Lookup(self)
        let card = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        let chapter = Dictionary(uniqueKeysWithValues: chapters.map { ($0.id, $0) })
        var result: [Shot] = []
        for section in sections {
            var clock = BoardClock(section.group)
            for id in section.chapters {
                for card in (chapter[id]?.cards ?? []).compactMap({ card[$0] }) {
                    guard let shot = lookup.place(card, clock, chapter: id, group: section.group?.id) else { continue }
                    result.append(shot)
                    guard visit(shot, clock) else { return result }
                    clock.advance(shot)
                }
            }
        }
        return result
    }

    private struct Lookup {
        let source: [UUID: Source]
        let segment: [UUID: Segment]

        init(_ project: Project) {
            source = Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0) })
            segment = Dictionary(uniqueKeysWithValues: project.segments.map { ($0.id, $0) })
        }

        /// Photos and colours can be as long as anyone wants.
        private static let still = CMTimeRange(start: .zero, duration: RenderPlan.time(atFrame: 60 * 600))

        private func placeStill(_ card: Card, _ clock: BoardClock, chapter: UUID, group: UUID?) -> Shot? {
            let frames: Int64, status: Shot.Status
            switch card.length {
            case .free(let time), .seconds(let time):
                frames = RenderPlan.frame(atAbsoluteBoundary: time.time) ?? clock.automatic(card)
                status = if case .free = card.length { .free } else { card.needsAlign ? .short : .seconds }
            case .beats(let beats): (frames, status) = (clock.frames(for: beats), .aligned(beats: beats))
            case nil:
                if let beats = clock.rhythm?.slot { (frames, status) = (clock.frames(for: beats), .aligned(beats: beats)) }
                else { (frames, status) = (clock.automatic(card), .seconds) }
            }
            return SlipTrim(playableRange: Self.still, frameCount: min(max(1, frames), 60 * 600)).map {
                Shot(card: card.id, source: nil, trim: $0, status: status, automatic: card.length == nil,
                     crossesSplit: false, chapter: chapter, group: group)
            }
        }

        func place(_ card: Card, _ clock: BoardClock, chapter: UUID, group: UUID?) -> Shot? {
            guard let part = card.segment else { return placeStill(card, clock, chapter: chapter, group: group) }
            guard let segment = segment[part], let source = source[segment.source],
                  let playable = source.playable?.map(\.timeRange) else { return nil }
            // An automatic card stays inside its segment. A framed one may cross a split.
            let inside = playable.map { segment.range?.timeRange.intersection($0) ?? $0 }
            let span: CMTimeRange?, window: CMTimeRange?
            // Whole output frames inside the window, so a shot never shows the picture before a split.
            if let start = card.start?.time {
                span = playable.first { $0.containsTime(start) }
                window = span
            } else {
                window = inside.max { $0.duration < $1.duration }
                span = window.flatMap { inner in playable.first { $0.containsTimeRange(inner) } }
            }
            guard let span, let window, window.duration > .zero,
                  let first = RenderPlan.firstFrame(atOrAfter: window.start - span.start),
                  let last = RenderPlan.wholeFrames(inSourceDuration: window.end - span.start), last > first,
                  let start = card.start.map({ RenderPlan.frame(atAbsoluteBoundary: $0.time - span.start) }) ?? first
            else { return nil }
            let capacity = last - first

            var frames: Int64, status: Shot.Status
            switch card.length {
            case .free(let time), .seconds(let time):
                frames = RenderPlan.frame(atAbsoluteBoundary: time.time) ?? capacity
                status = if case .free = card.length { .free } else { card.needsAlign ? .short : .seconds }
            case .beats(let beats):
                frames = clock.frames(for: beats)
                status = .aligned(beats: beats)
            case nil:
                if let slot = clock.rhythm?.slot {
                    let options = [slot] + stride(from: (slot - 1) / 4 * 4, to: 0, by: -4) + (slot > 2 ? [2] : [])
                    let beats = options.first { clock.frames(for: $0) <= capacity }
                    frames = beats.map(clock.frames) ?? capacity
                    status = beats.map { .aligned(beats: $0) } ?? .short
                } else {
                    frames = min(clock.automatic(card), capacity)
                    status = .seconds
                }
            }
            if frames > capacity {
                frames = capacity
                if case .aligned = status { status = .short }
            }
            guard let trim = SlipTrim(playableRange: span, frameCount: max(1, frames), startFrame: start) else { return nil }
            let crosses = segment.range.map { !$0.timeRange.containsTimeRange(trim.sourceRange) } ?? false
            return Shot(card: card.id, source: source, trim: trim, status: status,
                        automatic: card.length == nil, crossesSplit: crosses, chapter: chapter, group: group)
        }
    }

    /// The same film with other music in one group. Automatic lengths follow the new rhythm, chosen lengths go
    /// to the nearest beats around the same center, and free lengths stay. Nothing is written until applied.
    func aligning(_ group: UUID, after change: (inout MusicGroup) -> Void) -> Project {
        guard let index = musicGroups.firstIndex(where: { $0.id == group }) else { return self }
        let before = Dictionary(uniqueKeysWithValues: shots.map { ($0.card, $0) })
        let oldPeriod = musicGroups[index].pace.map { BeatGrid($0).period }
        var next = self
        change(&next.musicGroups[index])
        next.realign(next.musicGroups[index], before, oldPeriod)
        return next
    }

    func changingMusic(to track: Track?, rhythm new: Rhythm?) -> Project {
        let before = Dictionary(uniqueKeysWithValues: shots.map { ($0.card, $0) })
        let oldPeriod = musicGroups.first?.pace.map { BeatGrid($0).period }
        var next = self
        next.setMusic(track, rhythm: new)
        if let group = next.musicGroups.first {
            next.realign(group, before, oldPeriod)
        } else {
            next.holdLengths(shots)
        }
        return next
    }

    private mutating func realign(_ group: MusicGroup, _ before: [UUID: Shot], _ oldPeriod: Double?) {
        var clock = BoardClock(group)
        let lookup = Lookup(self)
        for chapter in group.chapters {
            for id in chapterIndex(chapter).map({ chapters[$0].cards }) ?? [] {
                guard let index = cards.firstIndex(where: { $0.id == id }) else { continue }
                var card = cards[index]
                if let shot = before[id] {
                    Self.realign(&card, shot, clock, oldPeriod)
                    cards[index] = card
                }
                if let shot = lookup.place(card, clock, chapter: chapter, group: group.id) { clock.advance(shot) }
            }
        }
    }

    private static func realign(_ card: inout Card, _ shot: Shot, _ clock: BoardClock, _ oldPeriod: Double?) {
        var wanted = Double(shot.frames), unit = 2
        switch card.length {
        case nil, .free: return
        case .beats(let count):
            if let oldPeriod { wanted = Double(count) * oldPeriod }
            if count % 2 == 1 { unit = 1 }
        case .seconds: break
        }
        var trim = shot.trim
        card.needsAlign = false
        if let grid = clock.grid {
            var beats = max(unit, Int((wanted / grid.period / Double(unit)).rounded()) * unit)
            while beats > 0, !trim.resize(to: clock.frames(for: beats)) { beats -= unit }
            card.length = beats > 0 ? .beats(beats) : .seconds(MediaTime(trim.sourceRange.duration))
            card.needsAlign = beats <= 0
        } else {
            card.length = .seconds(MediaTime(trim.sourceRange.duration))
        }
        if card.segment != nil { card.start = MediaTime(trim.sourceRange.start) }
    }
}
