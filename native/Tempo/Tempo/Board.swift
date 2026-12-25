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

    let card: UUID
    let source: Project.Source
    let trim: SlipTrim
    let status: Status
    let automatic: Bool
    /// Uses picture beyond the line where the segment was split.
    let crossesSplit: Bool
    var frames: Int64 { trim.frameCount }
}

/// Walks the film from card to card. A free or short shot shifts what follows in beat space,
/// so later cuts keep their own lengths instead of silently moving.
struct BoardClock: Equatable {
    let rhythm: Rhythm?
    let grid: BeatGrid?
    private(set) var frame: Int64 = 0
    private var beat = 0.0

    init(_ rhythm: Rhythm?) {
        self.rhythm = rhythm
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

    var rhythm: Rhythm? { musicGroups.first?.rhythm }

    /// Cards in film order. Sources that have not been read yet are left out.
    var shots: [Shot] {
        var clock = BoardClock(rhythm)
        let lookup = Lookup(self)
        return orderedCards.compactMap { card in
            guard let shot = lookup.place(card, clock) else { return nil }
            clock.advance(shot)
            return shot
        }
    }

    /// A shot with the clock as it stands when the shot starts.
    func shotWithClock(_ card: UUID) -> (Shot, BoardClock)? {
        var clock = BoardClock(rhythm)
        for shot in shots {
            if shot.card == card { return (shot, clock) }
            clock.advance(shot)
        }
        return nil
    }

    private var orderedCards: [Card] {
        let card = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        let chapter = Dictionary(uniqueKeysWithValues: chapters.map { ($0.id, $0) })
        let group = Dictionary(uniqueKeysWithValues: musicGroups.map { ($0.id, $0) })
        let order = arrangement.flatMap { node -> [UUID] in
            switch node {
            case .chapter(let id): [id]
            case .group(let id): group[id]?.chapters ?? []
            }
        }
        return order.flatMap { chapter[$0]?.cards ?? [] }.compactMap { card[$0] }
    }

    private struct Lookup {
        let source: [UUID: Source]
        let segment: [UUID: Segment]

        init(_ project: Project) {
            source = Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0) })
            segment = Dictionary(uniqueKeysWithValues: project.segments.map { ($0.id, $0) })
        }

        func place(_ card: Card, _ clock: BoardClock) -> Shot? {
            guard let segment = segment[card.segment], let source = source[segment.source],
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
                    frames = min(Project.automaticFrames, capacity)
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
                        automatic: card.length == nil, crossesSplit: crosses)
        }
    }

    /// The same film with other music. Automatic lengths follow the new rhythm, chosen lengths go to
    /// the nearest beats around the same center, and free lengths stay. Nothing is written until applied.
    func changingMusic(to track: Track?, rhythm new: Rhythm?) -> Project {
        let before = Dictionary(uniqueKeysWithValues: shots.map { ($0.card, $0) })
        let oldPeriod = rhythm.map { BeatGrid($0).period }
        var next = self
        next.setMusic(track, rhythm: new)
        var clock = BoardClock(new)
        let lookup = Lookup(next)
        for card in orderedCards {
            var card = card
            if let shot = before[card.id] {
                switch card.length {
                case nil, .free: break
                case .beats, .seconds:
                    var wanted = Double(shot.frames), unit = 2
                    if case .beats(let count) = card.length {
                        if let oldPeriod { wanted = Double(count) * oldPeriod }
                        if count % 2 == 1 { unit = 1 }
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
                    card.start = MediaTime(trim.sourceRange.start)
                }
                if let index = next.cards.firstIndex(where: { $0.id == card.id }) { next.cards[index] = card }
            }
            if let shot = lookup.place(card, clock) { clock.advance(shot) }
        }
        return next
    }
}
