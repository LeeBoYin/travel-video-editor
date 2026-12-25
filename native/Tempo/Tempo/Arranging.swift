import CoreMedia
import Foundation

/// Arranging the storyboard by hand, and going back to shooting order.
extension Project {
    /// Moves cards as one group, in film order, in front of `target`. Nil puts them last in `chapter`,
    /// or last in the film.
    mutating func move(_ moving: Set<UUID>, before target: UUID?, in chapter: UUID? = nil) {
        let order = chapterOrder.compactMap(chapterIndex).flatMap { chapters[$0].cards }
        let group = order.filter(moving.contains)
        guard let place = target.flatMap(self.chapter(ofCard:)) ?? chapter.flatMap(chapterIndex)
            ?? chapterOrder.last.flatMap(chapterIndex) else { return }
        let own = chapters[place].cards
        // Dropping in front of a card that moves along means in front of the next one that stays.
        let next = target.flatMap(own.firstIndex).flatMap { own[$0...].first { !moving.contains($0) } }
        var rest = own.filter { !moving.contains($0) }
        rest.insert(contentsOf: group, at: next.flatMap(rest.firstIndex) ?? rest.count)
        guard rest != own else { return }
        let before = shots
        for index in chapters.indices where index != place { chapters[index].cards.removeAll(where: moving.contains) }
        chapters[place].cards = rest
        chapters[place].order = .manual
        holdLengths(before)
    }

    /// Keeps parts at a chosen place. Ones already on the storyboard move there instead of appearing twice.
    mutating func keep(_ parts: [UUID], before target: UUID?, in chapter: UUID? = nil) {
        let into = target.flatMap(self.chapter(ofCard:)).map { chapters[$0].id } ?? chapter ?? chapterOrder.last
        for part in parts { mark(part, as: .keep, in: into) }
        move(Set(cards.filter { card in card.segment.map(parts.contains) ?? false }.map(\.id)), before: target, in: into)
        if let place = into.flatMap(chapterIndex) { chapters[place].order = .manual }
    }

    /// Puts a photo or a colour between shots.
    mutating func insert(_ new: [Card], before target: UUID?, in chapter: UUID? = nil) {
        cards += new
        let place = target.flatMap(self.chapter(ofCard:)) ?? chapter.flatMap(chapterIndex) ?? chapterOrder.last.flatMap(chapterIndex) ?? 0
        let spot = target.flatMap(chapters[place].cards.firstIndex) ?? chapters[place].cards.count
        chapters[place].cards.insert(contentsOf: new.map(\.id), at: spot)
        chapters[place].order = .manual
    }

    /// Orders the cards of one chapter, or of all, by shooting time again. Later keeps go back to being placed by time.
    /// Photos and colours stay behind the shot they follow.
    mutating func restoreShootingOrder(of chapter: UUID? = nil) {
        let places = shootingPlaces()
        for index in chapters.indices where chapter == nil || chapters[index].id == chapter {
            var runs: [[UUID]] = []
            for card in chapters[index].cards {
                if places[card] == nil, !runs.isEmpty { runs[runs.count - 1].append(card) } else { runs.append([card]) }
            }
            chapters[index].cards = runs.enumerated().sorted { a, b in
                guard let first = places[a.element[0]], let second = places[b.element[0]] else { return a.offset < b.offset }
                return first < second || (!(second < first) && a.offset < b.offset)
            }.flatMap(\.element)
            chapters[index].order = .auto
        }
    }

    struct ShootingPlace {
        let source: Source
        let start: CMTime

        static func < (a: Self, b: Self) -> Bool {
            a.source.id == b.source.id ? a.start < b.start : a.source.isEarlier(than: b.source)
        }
    }

    func shootingPlaces() -> [UUID: ShootingPlace] {
        let source = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let segment = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        return Dictionary(uniqueKeysWithValues: cards.compactMap { card in
            guard let part = card.segment.flatMap({ segment[$0] }), let source = source[part.source] else { return nil }
            return (card.id, ShootingPlace(source: source, start: card.start?.time ?? part.range?.start.time ?? .zero))
        })
    }

    mutating func apply(_ framing: Framing) {
        guard let card = cards.firstIndex(where: { $0.id == framing.card }) else { return }
        if cards[card].segment != nil { cards[card].start = MediaTime(framing.trim.sourceRange.start) }
        cards[card].length = framing.length
        cards[card].needsAlign = framing.needsAlign
    }
}

/// One storyboard shot being reframed. It counts output frames from the start of the unbroken footage and
/// takes beat lengths from the shot's own place in the song, so what is dragged is what the film plays.
struct Framing: Equatable {
    enum Edge { case start, end }

    /// A tenth of a second. Shorter shots cannot be seen or grabbed.
    static let shortest: Int64 = 6

    let card: UUID
    private(set) var trim: SlipTrim
    private(set) var length: Project.Length
    /// Too little footage for the beats asked for.
    private(set) var isShort: Bool
    private let clock: BoardClock

    init?(_ card: UUID, in project: Project) {
        guard let (shot, clock) = project.shotWithClock(card) else { return nil }
        self.card = card
        self.clock = clock
        trim = shot.trim
        isShort = shot.status == .short
        // An automatic length becomes the user's own once the shot is touched.
        length = switch shot.status {
        case .aligned(let beats): .beats(beats)
        case .seconds: .seconds(MediaTime(shot.trim.sourceRange.duration))
        case .free: .free(MediaTime(shot.trim.sourceRange.duration))
        case .short: project.cards.first { $0.id == card }?.length ?? .seconds(MediaTime(shot.trim.sourceRange.duration))
        }
    }

    var hasRhythm: Bool { clock.grid != nil }
    var isFree: Bool { if case .free = length { true } else { false } }
    var beats: Int? { if case .beats(let count) = length, !isShort { count } else { nil } }
    /// Seconds only need aligning when beats were wanted. A length in beats says so by itself.
    var needsAlign: Bool { if case .seconds = length { isShort } else { false } }

    mutating func slide(to frame: Int64) { trim.move(to: frame) }

    /// Moves one end and leaves the other. Lengths snap to beats unless `snap` is free.
    mutating func drag(_ edge: Edge, to frame: Int64, snap: RangeSelection.Snap) {
        let fixed = edge == .start ? trim.startFrame + trim.frameCount : trim.startFrame
        let room = edge == .start ? fixed : trim.capacity - fixed
        let wanted = min(max(edge == .start ? fixed - frame : frame - fixed, min(Self.shortest, room)), room)
        if snap != .free, hasRhythm {
            let options = counts(snap == .pair ? 2 : 1, near: wanted).filter { $0.frames <= room }
            if let best = options.min(by: { abs($0.frames - wanted) < abs($1.frames - wanted) }) {
                return set(best.frames, .beats(best.beats), moving: edge)
            }
            return set(wanted, nil, short: true, moving: edge)
        }
        set(wanted, snap == .free ? .free(MediaTime(RenderPlan.time(atFrame: wanted))) : nil, moving: edge)
    }

    /// Sets the length around the center, or from the end opposite `edge`. False when the footage is too short.
    @discardableResult
    mutating func setBeats(_ beats: Int, moving edge: Edge? = nil) -> Bool {
        let frames = clock.frames(for: beats)
        guard hasRhythm, beats > 0, fits(frames, edge) else { return false }
        set(frames, .beats(beats), moving: edge)
        return true
    }

    /// The next length up or down: beats with a rhythm, seconds without one.
    @discardableResult
    mutating func step(_ direction: Int, fine: Bool, moving edge: Edge? = nil) -> Bool {
        guard hasRhythm else {
            let frames = trim.frameCount + Int64(direction) * (fine ? 6 : 30)
            guard frames >= Self.shortest, fits(frames, edge) else { return false }
            set(frames, nil, moving: edge)
            return true
        }
        let now = trim.frameCount
        let options = counts(fine ? 1 : 2, near: now)
        guard let next = direction > 0 ? options.first(where: { $0.frames > now }) : options.last(where: { $0.frames < now })
        else { return false }
        return setBeats(next.beats, moving: edge)
    }

    /// Locks the length as it is, or returns to the nearest beats.
    mutating func toggleFree() {
        guard isFree else { return length = .free(MediaTime(trim.sourceRange.duration)) }
        let now = trim.frameCount
        guard hasRhythm else { return set(now, nil, moving: nil) }
        let options = counts(2, near: now).filter { $0.frames <= trim.capacity }
        if let best = options.min(by: { abs($0.frames - now) < abs($1.frames - now) }) {
            setBeats(best.beats)
        } else {
            set(now, nil, short: true, moving: nil)
        }
    }

    private func fits(_ frames: Int64, _ edge: Edge?) -> Bool {
        switch edge {
        case .start: frames <= trim.startFrame + trim.frameCount
        case .end: frames <= trim.capacity - trim.startFrame
        case nil: frames <= trim.capacity
        }
    }

    private func counts(_ unit: Int, near frames: Int64) -> [(beats: Int, frames: Int64)] {
        guard let period = clock.grid?.period else { return [] }
        let last = Int(Double(frames) / period) + 4 + 2 * unit
        return stride(from: unit, through: last, by: unit).map { ($0, clock.frames(for: $0)) }
    }

    /// Without `length` the shot keeps its seconds.
    private mutating func set(_ frames: Int64, _ length: Project.Length?, short: Bool = false, moving edge: Edge?) {
        let start = trim.startFrame, end = start + trim.frameCount
        trim.resize(to: frames)
        switch edge {
        case .start: trim.move(to: end - frames)
        case .end: trim.move(to: start)
        case nil: break
        }
        self.length = length ?? .seconds(MediaTime(trim.sourceRange.duration))
        isShort = short
    }
}
