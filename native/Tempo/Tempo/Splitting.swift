import CoreMedia
import Foundation

extension Project.Segment {
    /// Both joins preserve user edits in order. Nil tags allow automatic tags,
    /// while an explicitly empty list means the user cleared them.
    mutating func mergeTagsAndNotes(from parts: [Self]) {
        let edited = parts.compactMap(\.tags)
        var seen = Set<String>()
        tags = edited.isEmpty ? nil : edited.joined().filter { seen.insert($0).inserted }
        note = Self.joinedText(parts.compactMap(\.note), separator: "\n")
    }

    static func joinedText(_ values: [String], separator: String) -> String? {
        var seen = Set<String>()
        return values.isEmpty ? nil : values.filter { seen.insert($0).inserted }.joined(separator: separator)
    }
}

/// Splitting and merging reviewable parts. The original files are never touched.
extension Project {
    enum SplitProblem: LocalizedError, Equatable {
        case unread, picture, edge, insideUse, overlapsUse
        case tooFew, otherSource, apart, manyUses, mixedMarks

        var errorDescription: String? {
            switch self {
            case .unread: "素材還沒讀完，稍後再切"
            case .picture: "無法確認這個位置的影格，沒有切開"
            case .edge: "這裡是素材的頭尾，先移到要切的位置"
            case .insideUse: "這裡在故事板取用的範圍內，請到故事板精修"
            case .overlapsUse: "選段包含故事板已取用的畫面，請到故事板精修"
            case .tooFew: "先選兩段以上"
            case .otherSource: "需為同一支原片"
            case .apart: "原片區間不連續"
            case .manyUses: "多段已在故事板中"
            case .mixedMarks: "請先統一標記"
            }
        }
    }

    private func index(of segment: UUID) throws -> Int {
        guard let index = segments.firstIndex(where: { $0.id == segment }) else { throw SplitProblem.unread }
        return index
    }

    func footage(of segment: UUID) -> CMTimeRange? {
        guard let part = segments.first(where: { $0.id == segment }) else { return nil }
        return part.range?.timeRange ?? sources.first { $0.id == part.source }?.footage
    }

    /// The unbroken footage around a time. Output frames are counted from its start.
    func footage(around time: CMTime, in segment: UUID) -> CMTimeRange? {
        let source = segments.first { $0.id == segment }?.source
        return sources.first { $0.id == source }?.playable?.map(\.timeRange).first { $0.containsTime(time) }
    }

    private func uses(of segment: UUID) -> [Shot] {
        let own = Set(cards.filter { $0.segment == segment }.map(\.id))
        return shots.filter { own.contains($0.card) }
    }

    /// Cuts a part in two and returns the later one. The earlier one keeps its identity.
    /// Unused parts of a kept clip go back to unreviewed, other marks are inherited.
    @discardableResult
    mutating func split(_ segment: UUID, at time: CMTime) throws -> UUID {
        let index = try index(of: segment)
        guard let whole = footage(of: segment) else { throw SplitProblem.unread }
        guard whole.start < time, time < whole.end else { throw SplitProblem.edge }
        let uses = uses(of: segment)
        guard uses.count == cards.filter({ $0.segment == segment }).count else { throw SplitProblem.unread }
        guard uses.allSatisfy({ $0.trim.sourceRange.start >= time || $0.trim.lastFrameTime < time }) else {
            throw SplitProblem.insideUse
        }

        let before = shots
        var later = segments[index]
        later.id = UUID()
        later.range = MediaRange(CMTimeRange(start: time, end: whole.end))
        segments[index].range = MediaRange(CMTimeRange(start: whole.start, end: time))
        let moving = Set(uses.filter { $0.trim.sourceRange.start >= time }.map(\.card))
        for card in cards.indices where moving.contains(cards[card].id) { cards[card].segment = later.id }
        segments.insert(later, at: index + 1)
        for part in [index, index + 1] where segments[part].mark == .keep {
            guard !cards.contains(where: { $0.segment == segments[part].id }) else { continue }
            segments[part].mark = .unreviewed
            segments[part].reviewed = nil
        }
        holdShots(before)
        return later.id
    }

    /// Cuts out a range and returns it. A leftover too short to pick stays with the range.
    @discardableResult
    mutating func isolate(_ range: CMTimeRange, in segment: UUID) throws -> UUID {
        guard let whole = footage(of: segment) else { throw SplitProblem.unread }
        let sliver = CMTime(value: 1, timescale: 5)
        var middle = segment, cuts = 0
        if range.start - whole.start >= sliver {
            middle = try split(middle, at: range.start)
            cuts += 1
        }
        if whole.end - range.end >= sliver {
            try split(middle, at: range.end)
            cuts += 1
        }
        guard cuts > 0 else { throw SplitProblem.edge }
        return middle
    }

    /// Cuts out a range and reviews it in one step. `use` is what the storyboard plays when it is kept.
    @discardableResult
    mutating func take(_ range: CMTimeRange, in segment: UUID, as mark: Mark, use: CMTimeRange,
                       length: Length, needsAlign: Bool) throws -> UUID {
        guard !uses(of: segment).contains(where: { !$0.trim.sourceRange.intersection(range).isEmpty }) else {
            throw SplitProblem.overlapsUse
        }
        var middle = segment
        do { middle = try isolate(range, in: segment) } catch SplitProblem.edge {} // The whole part was selected.
        self.mark(middle, as: mark)
        guard mark == .keep, let card = cards.firstIndex(where: { $0.segment == middle }) else { return middle }
        cards[card].start = MediaTime(use.start)
        cards[card].length = length
        cards[card].needsAlign = needsAlign
        return middle
    }

    /// Why these parts cannot become one, or nil when they can.
    func joinProblem(_ ids: Set<UUID>) -> SplitProblem? {
        let parts = segments.filter { ids.contains($0.id) }
        guard parts.count > 1 else { return .tooFew }
        guard Set(parts.map(\.source)).count == 1 else { return .otherSource }
        let ranges = parts.compactMap(\.range?.timeRange).sorted { $0.start < $1.start }
        guard ranges.count == parts.count, zip(ranges, ranges.dropFirst()).allSatisfy({ $0.end == $1.start }) else {
            return .apart
        }
        guard cards.filter({ card in card.segment.map(ids.contains) ?? false }).count < 2 else { return .manyUses }
        guard Set(parts.map(\.mark)).subtracting([.unreviewed]).count < 2 else { return .mixedMarks }
        return nil
    }

    /// Joins neighbouring parts into the first one, keeping the framed shot and its place.
    @discardableResult
    mutating func join(_ ids: Set<UUID>) throws -> UUID {
        if let problem = joinProblem(ids) { throw problem }
        let parts = segments.filter { ids.contains($0.id) }
            .sorted { $0.range!.start.time < $1.range!.start.time } // Checked by joinProblem.
        let before = shots
        var joined = parts[0]
        joined.title = Segment.joinedText(parts.compactMap(\.title), separator: " ／ ")
        joined.mergeTagsAndNotes(from: parts)
        let range = CMTimeRange(start: joined.range!.start.time, end: parts.last!.range!.end.time)
        joined.range = range == sources.first { $0.id == joined.source }?.footage ? nil : MediaRange(range)
        joined.mark = parts.first { $0.mark != .unreviewed }?.mark ?? .unreviewed
        joined.reviewed = joined.mark == .unreviewed ? nil : parts.compactMap(\.reviewed).max()
        for card in cards.indices where cards[card].segment.map(ids.contains) ?? false { cards[card].segment = joined.id }
        segments = segments.compactMap { $0.id == joined.id ? joined : ids.contains($0.id) ? nil : $0 }
        holdShots(before)
        return joined.id
    }

    /// Splitting changes how far automatic framing may reach. Shots that would change are fixed where they were.
    mutating func holdShots(_ before: [Shot]) {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.card, $0) })
        for step in 0..<2 {
            for shot in shots {
                guard let was = old[shot.card], was.trim.sourceRange != shot.trim.sourceRange,
                      let card = cards.firstIndex(where: { $0.id == shot.card }) else { continue }
                if step == 0 {
                    cards[card].start = MediaTime(was.trim.sourceRange.start)
                } else if case .aligned(let beats) = was.status {
                    cards[card].length = .beats(beats)
                } else {
                    cards[card].length = .seconds(MediaTime(was.trim.sourceRange.duration))
                    cards[card].needsAlign = was.status == .short
                }
            }
        }
    }
}

/// A range dragged out on the filmstrip. Its length snaps to beats. Its position does not,
/// because source time has no fixed place in the song.
struct RangeSelection: Equatable {
    enum Snap { case pair, beat, free }

    let clip: UUID
    let bounds: CMTimeRange
    /// Output frames per beat. Nil without a rhythm.
    let period: Double?
    private(set) var range: CMTimeRange
    private(set) var beats: Int?
    private(set) var free = false
    /// The length as dragged, so turning snapping off brings it back.
    private var dragged: CMTime
    private var growsForward = true

    init(clip: UUID, bounds: CMTimeRange, period: Double?, at time: CMTime) {
        self.clip = clip
        self.bounds = bounds
        self.period = period
        range = CMTimeRange(start: time, duration: RenderPlan.frameDuration)
        dragged = RenderPlan.frameDuration
    }

    /// Too short for the beats asked for. It keeps its real length and is marked for adjusting.
    var isShort: Bool { !free && beats == nil && period != nil }
    var lastFrame: CMTime { max(range.start, range.end - RenderPlan.frameDuration) }

    var length: Project.Length {
        if free { return .free(MediaTime(range.duration)) }
        return beats.map(Project.Length.beats) ?? .seconds(MediaTime(range.duration))
    }

    /// `anchor` stays, whether it is the pressed point or the edge opposite a handle.
    mutating func drag(from anchor: CMTime, to point: CMTime, snap: Snap) {
        let anchor = min(max(anchor, bounds.start), bounds.end), point = min(max(point, bounds.start), bounds.end)
        growsForward = point >= anchor
        let length = growsForward ? point - anchor : anchor - point
        dragged = RenderPlan.time(atFrame: max(1, RenderPlan.wholeFrames(inSourceDuration: length) ?? 1))
        fit(from: anchor, snap)
    }

    mutating func setSnap(_ snap: Snap) { fit(from: growsForward ? range.start : range.end, snap) }

    mutating func move(startingAt time: CMTime) {
        range.start = min(max(time, bounds.start), bounds.end - range.duration)
    }

    /// Puts the start on an output frame, so the shot neither shows the picture before the cut
    /// nor reaches past the one after it.
    mutating func align(to origin: CMTime) {
        guard let frame = RenderPlan.firstFrame(atOrAfter: range.start - origin) else { return }
        let next = origin + RenderPlan.time(atFrame: frame)
        if next + range.duration <= bounds.end {
            range.start = next
        } else if next - RenderPlan.frameDuration >= bounds.start {
            range.start = next - RenderPlan.frameDuration
        } else if beats == nil, range.duration > RenderPlan.frameDuration {
            range = CMTimeRange(start: next, duration: range.duration - RenderPlan.frameDuration)
        }
    }

    private mutating func fit(from anchor: CMTime, _ snap: Snap) {
        let room = growsForward ? bounds.end - anchor : anchor - bounds.start
        var length = min(dragged, room)
        beats = nil
        free = snap == .free
        if !free, let period {
            let unit = snap == .pair ? 2 : 1
            func time(_ count: Int) -> CMTime { RenderPlan.time(atFrame: Int64((Double(count) * period).rounded())) }
            var count = max(unit, Int((length.seconds * 60 / period / Double(unit)).rounded()) * unit)
            while count > 0, time(count) > room { count -= unit }
            if count > 0 { (beats, length) = (count, time(count)) }
        }
        range = growsForward ? CMTimeRange(start: anchor, duration: length)
            : CMTimeRange(start: anchor - length, duration: length)
    }
}
