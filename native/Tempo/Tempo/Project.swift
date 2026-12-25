import CoreMedia
import Foundation

/// The edit decisions of one film (schema v5). The media stays in its folders and is never written to.
/// Value semantics keep undo, saving and validation on the same data.
struct Project: Codable, Equatable {
    static let currentVersion = 5

    enum Mark: String, Codable { case unreviewed, keep, maybe, reject }

    /// A folder of footage. Where it is belongs to this Mac, so only its name is saved.
    struct Folder: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
    }

    /// Two folders may hold files with the same path, so a path alone does not identify a file.
    struct Location: Codable, Hashable {
        var folder: UUID
        var path: String
    }

    struct Source: Codable, Equatable, Identifiable {
        var id = UUID()
        var location: Location
        var fileSize: Int64?
        /// Uninterrupted spans in asset playback time. Nil until the media has been read.
        var playable: [MediaRange]?
        /// Shooting time in whole seconds. Decides the order in the library and on an automatic board.
        var captured: Date?

        var path: String { location.path }
        var name: String { (path as NSString).lastPathComponent }
    }

    /// A separately reviewable part of a source. Splitting adds segments, never files.
    struct Segment: Codable, Equatable, Identifiable {
        var id = UUID()
        var source: UUID
        /// Nil covers the whole source, so review does not have to wait for media loading.
        var range: MediaRange?
        var mark = Mark.unreviewed
        /// Grows with every review, so the latest one can be taken back after reopening.
        var reviewed: Int?
    }

    /// One use of a segment on the storyboard.
    struct Card: Codable, Equatable, Identifiable {
        var id = UUID()
        var segment: UUID
        /// Nil until the user frames the shot.
        var start: MediaTime?
        var length: Length?
        var needsAlign = false
        var volume = 0.3
        var muted = false
    }

    /// What the user asked for. Only `free` is protected when the rhythm changes.
    enum Length: Equatable {
        case beats(Int), seconds(MediaTime), free(MediaTime)
    }

    struct Chapter: Codable, Equatable, Identifiable {
        enum Order: String, Codable { case auto, manual }
        var id = UUID()
        var title: String?
        var order = Order.auto
        var cards: [UUID] = []
    }

    struct Track: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        /// Nil means outside every folder of the project, found through a bookmark on this Mac.
        var location: Location?
        var volume = 1.0
    }

    struct MusicGroup: Codable, Equatable, Identifiable {
        var id = UUID()
        var chapters: [UUID]
        /// Empty while the user edits to a tempo before choosing a song.
        var tracks: [Track] = []
        /// Nil edits by seconds.
        var rhythm: Rhythm?
    }

    enum Node: Equatable { case chapter(UUID), group(UUID) }

    var schemaVersion = currentVersion
    var id = UUID()
    var folders: [Folder] = []
    var sources: [Source] = []
    var segments: [Segment] = []
    var cards: [Card] = []
    /// Always at least one. An untitled single chapter is not shown as a chapter.
    var chapters: [Chapter]
    var musicGroups: [MusicGroup] = []
    var arrangement: [Node]

    init() {
        let chapter = Chapter()
        chapters = [chapter]
        arrangement = [.chapter(chapter.id)]
    }
}

// MARK: - Time

/// Exact rational time, written as `[value, timescale]`.
struct MediaTime: Codable, Equatable {
    var time: CMTime

    init(_ time: CMTime) { self.time = time }

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        let value = try list.decode(Int64.self), scale = try list.decode(Int32.self)
        guard scale > 0, list.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: list, debugDescription: "無效的時間")
        }
        time = CMTime(value: value, timescale: scale)
    }

    func encode(to encoder: Encoder) throws {
        guard time.isNumeric, time.epoch == 0 else {
            throw EncodingError.invalidValue(time, .init(codingPath: encoder.codingPath, debugDescription: "無效的時間"))
        }
        var list = encoder.unkeyedContainer()
        try list.encode(time.value)
        try list.encode(time.timescale)
    }
}

struct MediaRange: Codable, Equatable {
    var start: MediaTime
    var end: MediaTime
    var timeRange: CMTimeRange { CMTimeRange(start: start.time, end: end.time) }

    init(_ range: CMTimeRange) {
        start = MediaTime(range.start)
        end = MediaTime(range.end)
    }
}

extension Project.Length: Codable {
    private enum Key: String, CodingKey { case beats, seconds, free }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        guard box.allKeys.count == 1, let key = box.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "無效的長度"))
        }
        switch key {
        case .beats: self = .beats(try box.decode(Int.self, forKey: key))
        case .seconds: self = .seconds(try box.decode(MediaTime.self, forKey: key))
        case .free: self = .free(try box.decode(MediaTime.self, forKey: key))
        }
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: Key.self)
        switch self {
        case .beats(let count): try box.encode(count, forKey: .beats)
        case .seconds(let time): try box.encode(time, forKey: .seconds)
        case .free(let time): try box.encode(time, forKey: .free)
        }
    }
}

extension Project.Node: Codable {
    private enum Key: String, CodingKey { case chapter, group }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        guard box.allKeys.count == 1, let key = box.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "無效的片序"))
        }
        let id = try box.decode(UUID.self, forKey: key)
        self = key == .chapter ? .chapter(id) : .group(id)
    }

    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: Key.self)
        switch self {
        case .chapter(let id): try box.encode(id, forKey: .chapter)
        case .group(let id): try box.encode(id, forKey: .group)
        }
    }
}

// MARK: - File format

extension Project {
    enum FormatError: LocalizedError, Equatable {
        case newer(Int), unsupported(Int), broken(String)

        var errorDescription: String? {
            switch self {
            case .newer(let version): "這個專案由較新版的 Tempo 建立（格式 \(version)），請先更新 App。檔案沒有被更動。"
            case .unsupported(let version): "不支援格式 \(version) 的專案檔。檔案沒有被更動。"
            case .broken(let reason): "專案檔內容不一致：\(reason)"
            }
        }
    }

    init(data: Data) throws {
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let version = try decoder.decode(Header.self, from: data).schemaVersion
        guard version <= Self.currentVersion else { throw FormatError.newer(version) }
        guard version == Self.currentVersion else { throw FormatError.unsupported(version) }
        self = try decoder.decode(Project.self, from: data)
        try validate()
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard try Project(data: data) == self else { throw FormatError.broken("寫入後無法還原") }
        return data
    }

    func validate() throws {
        func require(_ condition: Bool, _ reason: String) throws {
            if !condition { throw FormatError.broken(reason) }
        }
        func unique<T: Identifiable>(_ items: [T], _ name: String) throws -> Set<T.ID> {
            let ids = Set(items.map(\.id))
            try require(ids.count == items.count, "\(name)重複")
            return ids
        }
        let folderIDs = try unique(folders, "素材資料夾")
        func inFolder(_ location: Location) -> Bool {
            let path = location.path
            return folderIDs.contains(location.folder) && !path.isEmpty && !path.hasPrefix("/")
                && !path.split(separator: "/").contains("..")
        }
        func valid(_ range: MediaRange) -> Bool { range.start.time < range.end.time }
        func positive(_ length: Length?) -> Bool {
            switch length {
            case nil: true
            case .beats(let count): count > 0
            case .seconds(let time), .free(let time): time.time > .zero
            }
        }

        let sourceIDs = try unique(sources, "來源")
        let segmentIDs = try unique(segments, "子素材")
        let cardIDs = try unique(cards, "卡片")
        let chapterIDs = try unique(chapters, "章節")
        let groupIDs = try unique(musicGroups, "配樂群組")
        _ = try unique(musicGroups.flatMap(\.tracks), "歌曲")

        try require(Set(sources.map(\.location)).count == sources.count, "來源路徑重複")
        try require(sources.allSatisfy { inFolder($0.location) && ($0.playable ?? []).allSatisfy(valid) }, "來源無效")
        try require(segments.allSatisfy { sourceIDs.contains($0.source) && ($0.range.map(valid) ?? true) }, "子素材無效")
        for parts in Dictionary(grouping: segments, by: \.source).values where parts.count > 1 {
            let ranges = parts.compactMap { $0.range?.timeRange }.sorted { $0.start < $1.start }
            try require(ranges.count == parts.count && zip(ranges, ranges.dropFirst()).allSatisfy { $0.end <= $1.start },
                        "子素材重疊")
        }
        try require(cards.allSatisfy { segmentIDs.contains($0.segment) && positive($0.length)
            && (0...1).contains($0.volume) }, "卡片無效")
        try require(Set(cards.map(\.segment)) == Set(segments.filter { $0.mark == .keep }.map(\.id)), "留用與故事板不符")

        let placed = chapters.flatMap(\.cards)
        try require(!chapters.isEmpty && placed.count == cardIDs.count && Set(placed) == cardIDs, "卡片與章節不符")
        var arrangedChapters: [UUID] = [], arrangedGroups: [UUID] = []
        for node in arrangement {
            switch node {
            case .chapter(let id): arrangedChapters.append(id)
            case .group(let id): arrangedGroups.append(id)
            }
        }
        arrangedChapters += musicGroups.flatMap(\.chapters)
        try require(arrangedChapters.count == chapterIDs.count && Set(arrangedChapters) == chapterIDs, "章節與片序不符")
        try require(arrangedGroups.count == groupIDs.count && Set(arrangedGroups) == groupIDs, "配樂群組與片序不符")
        try require(musicGroups.flatMap(\.tracks).allSatisfy { ($0.location.map(inFolder) ?? true)
            && (0...1).contains($0.volume) }, "歌曲無效")
        try require(musicGroups.compactMap(\.rhythm).allSatisfy(\.isValid), "節奏無效")
    }
}

extension Project.Source {
    /// The same file, wherever it is now.
    func matches(_ file: MediaFile) -> Bool {
        fileSize != nil && file.fileSize == fileSize && file.url.lastPathComponent == name
    }

    func isEarlier(than other: Self) -> Bool {
        let (a, b) = (captured ?? .distantFuture, other.captured ?? .distantFuture)
        return a == b ? path.utf8.lexicographicallyPrecedes(other.path.utf8) : a < b
    }
}

// MARK: - Edits

extension Project {
    /// Adds new files as unreviewed and follows files that moved, also to another folder.
    /// Missing sources stay, with their edits, until the user relinks them.
    mutating func merge(_ files: [MediaFile]) {
        let found = Set(files.map(\.location))
        let known = Set(sources.map(\.location))
        var fresh = files.filter { !known.contains($0.location) }
        let missing = sources.indices.filter { !found.contains(sources[$0].location) }

        // Relink only one-to-one matches. Anything ambiguous is left for the user.
        let moves = missing.compactMap { index -> (Int, MediaFile)? in
            let options = fresh.filter { sources[index].matches($0) }
            guard options.count == 1, missing.filter({ sources[$0].matches(options[0]) }).count == 1 else { return nil }
            return (index, options[0])
        }
        for (index, file) in moves {
            sources[index].location = file.location
            fresh.removeAll { $0 == file }
        }
        let captured = Dictionary(files.map { ($0.location, $0.captured) }) { first, _ in first }
        for index in sources.indices where sources[index].captured == nil {
            sources[index].captured = captured[sources[index].location] ?? nil
        }
        for file in fresh {
            let source = Source(location: file.location, fileSize: file.fileSize, captured: file.captured)
            sources.append(source)
            segments.append(Segment(source: source.id))
        }
    }

    /// Forgets folders that nothing refers to any more. `linked` ones stay, as files may still arrive there.
    mutating func dropUnusedFolders(except linked: Set<UUID>) {
        let used = Set(sources.map(\.location.folder) + musicGroups.flatMap(\.tracks).compactMap(\.location?.folder))
        folders.removeAll { !linked.contains($0.id) && !used.contains($0.id) }
    }

    /// Keep places one card on the board, by shooting time until the user arranges cards by hand.
    /// Any other mark takes the cards off the board.
    mutating func mark(_ segment: UUID, as mark: Mark) {
        guard let index = segments.firstIndex(where: { $0.id == segment }), segments[index].mark != mark else { return }
        segments[index].mark = mark
        segments[index].reviewed = mark == .unreviewed ? nil : (segments.compactMap(\.reviewed).max() ?? 0) + 1
        if mark == .keep {
            let card = Card(segment: segment)
            cards.append(card)
            let later = chapters[0].order == .auto ? firstCard(after: card.id) : nil
            chapters[0].cards.insert(card.id, at: later ?? chapters[0].cards.count)
        } else {
            let removed = Set(cards.filter { $0.segment == segment }.map(\.id))
            cards.removeAll { removed.contains($0.id) }
            for i in chapters.indices { chapters[i].cards.removeAll(where: removed.contains) }
        }
    }

    private func firstCard(after card: UUID) -> Int? {
        let places = shootingPlaces()
        guard let new = places[card] else { return nil }
        return chapters[0].cards.firstIndex { places[$0].map { new < $0 } ?? false }
    }

    /// Framing a shot also keeps it.
    mutating func setTrim(_ trim: SlipTrim, for segment: UUID) {
        guard let segment = segments.first(where: { $0.id == segment }),
              let source = sources.firstIndex(where: { $0.id == segment.source }) else { return }
        let span = MediaRange(trim.playableRange)
        if sources[source].playable?.contains(span) != true {
            sources[source].playable = (sources[source].playable ?? []) + [span]
        }
        mark(segment.id, as: .keep)
        let current = shots.first { shot in cards.contains { $0.id == shot.card && $0.segment == segment.id } }
        guard let card = cards.firstIndex(where: { $0.segment == segment.id }) else { return }
        // Sliding keeps the length the user asked for. Only a new length replaces it.
        if cards[card].start == nil || current?.frames != trim.frameCount {
            cards[card].length = .seconds(MediaTime(trim.sourceRange.duration))
            cards[card].needsAlign = rhythm != nil
        }
        cards[card].start = MediaTime(trim.sourceRange.start)
    }

    /// Media facts are not edits, so undo must not drop them.
    mutating func copyMedia(from other: Project) {
        let known = Dictionary(uniqueKeysWithValues: other.sources.map { ($0.id, $0.playable) })
        for index in sources.indices where sources[index].playable == nil {
            sources[index].playable = known[sources[index].id] ?? nil
        }
    }

    /// The single song available before chapters and playlists exist.
    var song: Track? { musicGroups.first?.tracks.first }

    /// Removing the song keeps the rhythm, so the cut stays as it was.
    mutating func setMusic(_ track: Track?, rhythm: Rhythm?) {
        if track == nil, rhythm == nil {
            guard let group = musicGroups.first else { return }
            arrangement = arrangement.flatMap { $0 == .group(group.id) ? group.chapters.map(Node.chapter) : [$0] }
            musicGroups.removeFirst()
            return
        }
        if musicGroups.isEmpty {
            let group = MusicGroup(chapters: chapters.map(\.id))
            musicGroups = [group]
            arrangement = [.group(group.id)]
        }
        musicGroups[0].tracks = track.map { [$0] } ?? []
        musicGroups[0].rhythm = rhythm
    }
}
