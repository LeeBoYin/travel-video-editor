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
        /// One-based position on the storyboard.
        let position: Int?

        var id: UUID { segment.id }
        var mark: Project.Mark { segment.mark }
    }

    private(set) var clips: [Clip] = []
    private(set) var shots: [Shot] = []
    private(set) var counts: [Project.Mark: Int] = [:]
    /// Pictures already on the storyboard, by source.
    private(set) var used: [UUID: [CMTimeRange]] = [:]
    private var clipIndex: [UUID: Int] = [:]
    private var shotIndex: [UUID: Int] = [:]
    private var segmentOfCard: [UUID: UUID] = [:]

    init() {}

    init(_ project: Project, files: [MediaFile]) {
        shots = project.shots
        shotIndex = Dictionary(uniqueKeysWithValues: shots.enumerated().map { ($1.card, $0) })
        segmentOfCard = Dictionary(uniqueKeysWithValues: project.cards.map { ($0.id, $0.segment) })
        used = Dictionary(grouping: shots, by: \.source.id).mapValues { $0.map(\.trim.sourceRange) }
        let position = Dictionary(shots.enumerated().compactMap { index, shot in
            segmentOfCard[shot.card].map { ($0, index + 1) }
        }) { first, _ in first }
        let file = Dictionary(files.map { ($0.relativePath, $0) }) { first, _ in first }
        let parts = Dictionary(grouping: project.segments, by: \.source)

        for (index, source) in project.sources.sorted(by: { $0.isEarlier(than: $1) }).enumerated() {
            let footage = source.footage
            let ordered = (parts[source.id] ?? []).sorted {
                ($0.range?.start.time ?? .zero) < ($1.range?.start.time ?? .zero)
            }
            for (part, segment) in ordered.enumerated() {
                let number = String(format: "%03d", index + 1) + (ordered.count > 1 ? ".\(part + 1)" : "")
                clips.append(Clip(segment: segment, file: file[source.path],
                                  name: (source.path as NSString).lastPathComponent, number: number,
                                  range: segment.range?.timeRange ?? footage, footage: footage,
                                  isSplit: ordered.count > 1, position: position[segment.id]))
            }
        }
        clipIndex = Dictionary(uniqueKeysWithValues: clips.enumerated().map { ($1.id, $0) })
        counts = Dictionary(clips.map { ($0.mark, 1) }, uniquingKeysWith: +)
    }

    func clip(_ segment: UUID) -> Clip? { clipIndex[segment].map { clips[$0] } }
    func clip(ofCard card: UUID) -> Clip? { segmentOfCard[card].flatMap { clip($0) } }
    func shot(_ card: UUID) -> Shot? { shotIndex[card].map { shots[$0] } }

    var reviewed: Int { clips.count - (counts[.unreviewed] ?? 0) }
}

extension Project.Source {
    /// From the first to the last picture, gaps included.
    var footage: CMTimeRange? {
        guard let first = playable?.first?.timeRange, let last = playable?.last?.timeRange else { return nil }
        return CMTimeRange(start: first.start, end: last.end)
    }
}
