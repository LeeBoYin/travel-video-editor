import CoreMedia
import Foundation

/// What the picking view and the storyboard show, derived once per project change.
struct Catalog {
    /// One reviewable part of a video.
    struct Clip: Identifiable, Equatable {
        let segment: Project.Segment
        /// Nil while the original cannot be found.
        let file: MediaFile?
        let name: String
        /// Shooting order, with a part number after splitting. Display only, never an identifier.
        let number: String
        /// Nil until the file has been read.
        let range: CMTimeRange?
        let footage: CMTimeRange?
        let isSplit: Bool
        /// Nil when nobody knows when it was filmed.
        let context: ClipContext?
        /// The chapter it was filmed in.
        let chapter: UUID?
        let folder: UUID
        let camera: String?
        let portrait: Bool
        let findings: Findings
        /// One-based position on the storyboard.
        let position: Int?

        var id: UUID { segment.id }
        var mark: Project.Mark { segment.mark }
        /// The user's own, or what analysis found.
        var tags: [String] { segment.tags ?? findings.tags }
        /// What the user calls it, or a draft with when and where it was filmed.
        var title: String {
            if let title = segment.title { return title }
            let known = [findings.title, context?.name].compactMap(\.self)
            return known.isEmpty ? name : known.joined(separator: " · ")
        }
    }

    /// Suggestions from looking at the footage. Shown, never acted on.
    struct Findings: Equatable {
        enum State { case waiting, done, failed }
        var state = State.waiting
        var tags: [String] = []
        /// Stretches of the video inside this clip, in seconds of the video.
        var parts: [Insight.Part] = []
        var title: String?
        var summary: String?
        var isLoud = false

        init(_ insight: Insight? = nil, failed: Bool = false, in range: CMTimeRange? = nil, whole: Bool = true, sport: String? = nil) {
            state = failed ? .failed : insight?.stage == .full ? .done : .waiting
            guard let insight, let range else { return }
            isLoud = insight.isLoud
            let (start, end) = (range.start.seconds, range.end.seconds)
            // Roads and sky pass for water when filmed from a bike.
            func usable(_ tags: [String]) -> [String] { sport == "cycling" ? tags.filter { $0 != "水" } : tags }
            tags = usable(insight.tags(from: start, to: end))
            parts = insight.parts.filter { $0.end > start && $0.start < end }.map { part in
                var part = part
                part.start = max(part.start, start)
                part.end = min(part.end, end)
                part.tags = usable(part.tags)
                return part
            }
            // The model saw the middle of the whole video, which a piece of it may not hold.
            if whole {
                title = insight.title
                summary = insight.summary
            }
        }
    }

    /// One picture of the finished film, with the frames it takes. Shots whose file is missing are left out.
    struct FilmShot: Equatable {
        let card: UUID
        let frames: Range<Int64>
        let picture: TimelineShot
    }

    private(set) var clips: [Clip] = []
    /// Very short videos nobody has touched. Not among the clips and not counted.
    private(set) var slips: [Clip] = []
    private var slipIndex: [UUID: Int] = [:]
    private(set) var shots: [Shot] = []
    private(set) var film: [FilmShot] = []
    /// Songs come without their files here.
    private(set) var sound = SoundPlan()
    private(set) var counts: [Project.Mark: Int] = [:]
    /// Pictures already on the storyboard, by source.
    private(set) var used: [UUID: [CMTimeRange]] = [:]
    private var clipIndex: [UUID: Int] = [:]
    private var shotIndex: [UUID: Int] = [:]
    private var segmentOfCard: [UUID: UUID] = [:]
    private var cards: [UUID: Project.Card] = [:]
    private var contexts: [UUID: ClipContext] = [:]
    private var basis: Basis?
    private var stackOf: [UUID: UUID] = [:]

    /// What times and places are worked out from. While it stays the same, so do they.
    private struct Basis: Equatable {
        let activities: [Project.Activity]
        let zone: Int
        let tracks: Set<UUID>
        let first: Date?
    }

    init() {}

    /// `photo` finds the file of a photo on this Mac.
    init(_ project: Project, files: [MediaFile], tracks: [UUID: ActivityTrack] = [:], previous: Catalog? = nil,
         insights: [UUID: Insight] = [:], failed: Set<UUID> = [], stacks: [UUID: UUID] = [:],
         photo: (Project.Photo) -> URL? = { _ in nil }) {
        shots = project.shots
        shotIndex = Dictionary(uniqueKeysWithValues: shots.enumerated().map { ($1.card, $0) })
        segmentOfCard = Dictionary(uniqueKeysWithValues: project.cards.compactMap { card in card.segment.map { (card.id, $0) } })
        cards = Dictionary(uniqueKeysWithValues: project.cards.map { ($0.id, $0) })
        used = Dictionary(grouping: shots.filter { !$0.isStill }, by: { $0.source!.id }).mapValues { $0.map(\.trim.sourceRange) }
        let position = Dictionary(shots.enumerated().compactMap { index, shot in
            segmentOfCard[shot.card].map { ($0, index + 1) }
        }) { first, _ in first }
        let file = Dictionary(files.map { ($0.location, $0) }) { first, _ in first }
        let parts = Dictionary(grouping: project.segments, by: \.source)

        let clock = TripClock(project, tracks: tracks)
        basis = Basis(activities: project.activities, zone: project.zoneOffset, tracks: Set(tracks.keys),
                      first: project.sources.compactMap(\.time).min())
        let old = previous?.basis == basis ? previous?.contexts ?? [:] : [:]

        for (index, source) in project.sources.sorted(by: { $0.isEarlier(than: $1) }).enumerated() {
            let footage = source.footage
            let ordered = (parts[source.id] ?? []).sorted {
                ($0.range?.start.time ?? .zero) < ($1.range?.start.time ?? .zero)
            }
            for (part, segment) in ordered.enumerated() {
                let offset = (segment.range?.start.time ?? .zero) - (footage?.start ?? .zero)
                let time = source.time?.addingTimeInterval(max(0, offset.seconds.isFinite ? offset.seconds : 0))
                let number = String(format: "%03d", index + 1) + (ordered.count > 1 ? ".\(part + 1)" : "")
                if let time {
                    if let known = old[segment.id], known.time == time { contexts[segment.id] = known }
                    else { contexts[segment.id] = clock.context(at: time, place: source.info?.place) }
                }
                let clip = Clip(segment: segment, file: file[source.location],
                                  name: source.name, number: number,
                                  range: segment.range?.timeRange ?? footage, footage: footage,
                                  isSplit: ordered.count > 1,
                                  context: contexts[segment.id],
                                  chapter: project.chapters.count > 1 ? time.flatMap(project.chapterIndex(at:)).map { project.chapters[$0].id } : nil,
                                  folder: source.location.folder, camera: source.info?.camera,
                                  portrait: source.info?.portrait == true,
                                  findings: Findings(insights[source.id], failed: failed.contains(source.id),
                                                     in: segment.range?.timeRange ?? footage, whole: ordered.count == 1,
                                                     sport: contexts[segment.id]?.sport),
                                  position: position[segment.id])
                let slipped = source.isBrief && ordered.count == 1 && segment.mark == .unreviewed && clip.position == nil
                if slipped { slips.append(clip) } else { clips.append(clip) }
            }
        }
        for clip in clips where !clip.isSplit { if let stack = stacks[clip.segment.source] { stackOf[clip.id] = stack } }
        clipIndex = Dictionary(uniqueKeysWithValues: clips.enumerated().map { ($1.id, $0) })
        slipIndex = Dictionary(uniqueKeysWithValues: slips.enumerated().map { ($1.id, $0) })
        counts = Dictionary(clips.map { ($0.mark, 1) }, uniquingKeysWith: +)
        makeFilm(project, photo)
    }

    private mutating func makeFilm(_ project: Project, _ photo: (Project.Photo) -> URL?) {
        let chapter = Dictionary(uniqueKeysWithValues: project.chapters.map { ($0.id, $0) })
        let lengths = Dictionary(shots.map { ($0.chapter, $0.frames) }, uniquingKeysWith: +)
        var frame: Int64 = 0, titled: Set<UUID> = [], used: [Shot] = []
        for shot in shots {
            guard let card = cards[shot.card] else { continue }
            var picture = TimelineShot(transition: card.transition)
            picture.portrait = card.portrait ?? project.portrait ?? .init()
            if let clip = clip(ofCard: shot.card) {
                guard let file = clip.file else { continue }
                picture.file = file
                picture.trim = shot.trim
            } else if let content = card.photo {
                guard let url = photo(content) else { continue }
                picture.still = Still(content: .photo(url, content.style ?? project.photoStyle ?? .init(), picture.portrait ?? .init(),
                                                      caption: content.caption, content.font ?? project.captionFont ?? .sans), frames: shot.frames)
                picture.portrait = nil
            } else if let color = card.color {
                picture.still = Still(content: .color(color), frames: shot.frames)
                picture.portrait = nil
            } else { continue }
            if let own = chapter[shot.chapter], let title = own.titleCard, titled.insert(own.id).inserted {
                picture.title = Still(content: .title(own.title ?? "", detail: title.detail, title.font),
                                      frames: min(TitleTiming.frames, lengths[own.id] ?? shot.frames))
            }
            film.append(FilmShot(card: shot.card, frames: frame..<(frame + shot.frames), picture: picture))
            used.append(shot)
            frame += shot.frames
        }
        sound = project.soundPlan(for: used)
    }

    func card(_ id: UUID) -> Project.Card? { cards[id] }

    /// What to call a card on the storyboard.
    func name(ofCard id: UUID) -> String {
        if let clip = clip(ofCard: id) { return "#\(clip.number)" }
        guard let card = cards[id] else { return "" }
        return card.photo?.name ?? "純色"
    }

    func clip(_ segment: UUID) -> Clip? { clipIndex[segment].map { clips[$0] } ?? slipIndex[segment].map { slips[$0] } }
    func clip(ofCard card: UUID) -> Clip? { segmentOfCard[card].flatMap { clip($0) } }
    func shot(_ card: UUID) -> Shot? { shotIndex[card].map { shots[$0] } }

    /// Names a group of clips that look alike.
    func stack(of clip: UUID) -> UUID? { stackOf[clip] }

    var reviewed: Int { clips.count - (counts[.unreviewed] ?? 0) }
}

enum TitleTiming {
    /// Three and a half seconds, with a fade on both ends.
    static let frames: Int64 = 210
}

extension Project.Source {
    /// From the first to the last picture, gaps included.
    var footage: CMTimeRange? {
        guard let first = playable?.first?.timeRange, let last = playable?.last?.timeRange else { return nil }
        return CMTimeRange(start: first.start, end: last.end)
    }
}
