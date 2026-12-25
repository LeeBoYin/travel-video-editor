import CoreMedia
import Foundation

/// The edit decisions of one film (schema v6). The media stays in its folders and is never written to.
/// Value semantics keep undo, saving and validation on the same data.
struct Project: Codable, Equatable {
    static let currentVersion = 6

    enum Mark: String, Codable { case unreviewed, keep, maybe, reject }

    /// A folder of footage. Where it is belongs to this Mac, so only its name is saved.
    struct Folder: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        /// The only videos of this folder the film uses. Nil uses all, also ones that arrive later.
        var only: [String]?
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
        /// Seconds added to `captured`, for a camera whose clock was wrong. Set for a whole folder or camera.
        var shift: Int?
        var info: Info?
        /// The user wants it although it is very short.
        var wanted: Bool?

        /// Facts from the file. Reading it again gives the same, so undo leaves them alone.
        struct Info: Codable, Hashable {
            var camera: String?
            var place: Place?
            /// Seconds from GMT where it was filmed, when the camera wrote that down.
            var zone: Int?
            var portrait: Bool?
            /// The camera wrote its local time as if it were GMT.
            var localClock: Bool?
        }

        var time: Date? { captured.map { $0.addingTimeInterval(TimeInterval(shift ?? 0)) } }
        var path: String { location.path }
        var name: String { (path as NSString).lastPathComponent }

        /// So short that the button was probably pressed by mistake.
        var isBrief: Bool { wanted != true && (footage.map { $0.duration.seconds < 2 } ?? false) }
    }

    struct Place: Codable, Hashable {
        var latitude: Double
        var longitude: Double
        var altitude: Double?
    }

    /// One recording of a watch or bike computer. Its points are read from the file, never saved.
    struct Activity: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        /// Nil means outside every folder of the project, found through a bookmark on this Mac.
        var location: Location?
        var sport: String?
        var start: Date
        var end: Date
        /// Seconds from GMT, when the file says so.
        var zone: Int?
        var ignored: Bool?

        /// The same outing, also from another file.
        func covers(_ other: Self) -> Bool {
            abs(start.timeIntervalSince(other.start)) < 5 && abs(end.timeIntervalSince(other.end)) < 5
        }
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
        /// Written by the user. Analysis never replaces these.
        var title: String?
        var tags: [String]?
        var note: String?
    }

    /// One place on the storyboard: part of a video, a photo, or a plain colour. Exactly one of the three.
    struct Card: Codable, Equatable, Identifiable {
        enum Sound: String, Codable {
            /// Only the music steps back. Volume and mute of the original stay as they are.
            case originalOnly
            /// The music goes down to 15% or to silence, and the original comes up to full.
            case breathe, breatheSilent
        }

        var id = UUID()
        var segment: UUID?
        var photo: Photo?
        var color: String?
        /// Nil until the user frames the shot.
        var start: MediaTime?
        var length: Length?
        var needsAlign = false
        var volume = 0.3
        var muted = false
        var sound: Sound?
        /// Muted for the user because the place was very loud. False once the user has set the sound.
        var quieted: Bool?
        /// How the film enters this card. Nil is a hard cut.
        var transition: Transition?
        /// Nil follows the project.
        var portrait: Portrait?
        /// Automatic length in seconds where there is no rhythm, from the feeling chosen when it was kept.
        var slot: Double?
    }

    struct Transition: Codable, Equatable, Hashable {
        /// `black` fades the shot before out and this one in. On the first card it only fades in.
        enum Kind: String, Codable { case dissolve, black }
        var kind: Kind
        /// Output frames, half on each side of the cut.
        var frames: Int64 = 30
    }

    /// How a picture taller than wide fills the film.
    struct Portrait: Codable, Equatable, Hashable {
        enum Fill: String, Codable, CaseIterable { case blur, crop, black }
        var fill = Fill.blur
        /// Where a crop looks, from the top 0 to the bottom 1.
        var offset = 0.5
    }

    struct Photo: Codable, Equatable {
        /// Names the bookmark of a photo outside every folder of the project.
        var id = UUID()
        var name: String
        var location: Location?
        /// Nil follows the project.
        var style: PhotoStyle?
        var caption: String?
        var font: CaptionFont?
    }

    enum CaptionFont: String, Codable, CaseIterable { case sans, mono, serif }

    struct PhotoStyle: Codable, Hashable {
        enum Look: String, Codable, CaseIterable { case full, gallery, print, polaroid }
        enum Motion: String, Codable, CaseIterable { case zoomIn, zoomOut, pan, still }
        var look = Look.full
        var motion = Motion.zoomIn
        /// The thin ivory line of the gallery look.
        var line = false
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
        /// Footage filmed from here on belongs to this chapter, until the next one starts. Nil only takes what is put in.
        var start: Date?
        /// Made from times and tracks, and not touched since. Such chapters may be suggested again.
        var suggested: Bool?
        /// Only the original sound in the whole chapter. The cards keep their own settings.
        var originalOnly: Bool?
        var titleCard: TitleCard?
        /// Mood the user confirmed or wrote, used for music.
        var mood: String?
    }

    /// Text over the start of a chapter's first shot.
    struct TitleCard: Codable, Equatable, Hashable {
        /// Date, place or anything else under the name.
        var detail: String?
        var font = CaptionFont.sans
    }

    /// What the user wants of the film. Every answer may be missing, and none changes what was already arranged.
    struct Brief: Codable, Equatable {
        enum Length: String, Codable, CaseIterable { case one, three, long, open }
        enum Audience: String, Codable, CaseIterable { case us, friends, everyone }
        enum Feeling: String, Codable, CaseIterable { case calm, driven, playful, warm, plain }

        /// A moment the user mentioned and confirmed.
        struct Moment: Codable, Equatable, Identifiable {
            var id = UUID()
            var text: String
            var chapter: UUID?
        }

        var length: Length?
        var audience: Audience?
        /// Two at most.
        var feelings: [Feeling]?
        /// The trip in one sentence, and the moments found in it. Not asked for yet.
        var sentence: String?
        var moments: [Moment]?
    }

    struct Track: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        /// Nil means outside every folder of the project, found through a bookmark on this Mac.
        var location: Location?
        var volume = 1.0
        /// Name inside the project package, for music made for this film.
        var file: String?
        /// All in milliseconds of song time.
        var duration: Int?
        var start: Int?
        var end: Int?
        var fadeIn: Int?
        var fadeOut: Int?
        /// A whole number of bars that is played again, so a short song reaches its own ending later.
        var extra: Extra?

        struct Extra: Codable, Equatable {
            var from: Int
            var to: Int
            var times = 1
        }
    }

    struct MusicGroup: Codable, Equatable, Identifiable {
        var id = UUID()
        var chapters: [UUID]
        /// Empty while the user edits to a tempo before choosing a song.
        var tracks: [Track] = []
        /// Nil edits by seconds.
        var rhythm: Rhythm?
        var title: String?
        /// The song repeats until the pictures end. For editing before the length is known.
        var loops: Bool?
        /// How long songs of a list overlap, in milliseconds.
        var overlap: Int?
        /// Length of automatic shots without a rhythm.
        var slotSeconds: Double?
        /// What the music was before the final score replaced it.
        var draft: Draft?
        /// Wishes for the score, in the user's words.
        var style: String?

        struct Draft: Codable, Equatable {
            var tracks: [Track]
            var rhythm: Rhythm?
            var loops: Bool?
        }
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
    var activities: [Activity] = []
    /// Seconds from GMT for every date shown and every day counted. Nil follows the footage.
    var zone: Int?
    var portrait: Portrait?
    var photoStyle: PhotoStyle?
    var captionFont: CaptionFont?
    /// The film ends by fading to black.
    var fadesOut: Bool?
    var brief: Brief?
    /// Crossfade of the original sound at cuts, in milliseconds. Nil uses the default, 0 cuts hard.
    var soundJoin: Int?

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
        guard version >= 5 else { throw FormatError.unsupported(version) }
        self = try decoder.decode(Project.self, from: version == 5 ? Self.migratingV5(data) : data)
        try validate()
    }

    /// Everything new in v6 is optional except the list of activities.
    private static func migratingV5(_ data: Data) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FormatError.broken("無法讀取")
        }
        root["schemaVersion"] = 6
        root["activities"] = [Any]()
        return try JSONSerialization.data(withJSONObject: root)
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
        _ = try unique(activities, "活動記錄")
        try require(activities.allSatisfy { ($0.location.map(inFolder) ?? true) && $0.start <= $0.end }, "活動記錄無效")

        try require(Set(sources.map(\.location)).count == sources.count, "來源路徑重複")
        try require(sources.allSatisfy { inFolder($0.location) && ($0.playable ?? []).allSatisfy(valid) }, "來源無效")
        try require(segments.allSatisfy { sourceIDs.contains($0.source) && ($0.range.map(valid) ?? true) }, "子素材無效")
        for parts in Dictionary(grouping: segments, by: \.source).values where parts.count > 1 {
            let ranges = parts.compactMap { $0.range?.timeRange }.sorted { $0.start < $1.start }
            try require(ranges.count == parts.count && zip(ranges, ranges.dropFirst()).allSatisfy { $0.end <= $1.start },
                        "子素材重疊")
        }
        try require(cards.allSatisfy { card in
            let contents = [card.segment != nil, card.photo != nil, card.color != nil].filter { $0 }.count
            return contents == 1 && (card.segment.map(segmentIDs.contains) ?? true) && positive(card.length)
                && (0...1).contains(card.volume) && (card.photo?.location.map(inFolder) ?? true)
                && (card.transition.map { (2...180).contains($0.frames) } ?? true)
        }, "卡片無效")
        try require(Set(cards.compactMap(\.segment)) == Set(segments.filter { $0.mark == .keep }.map(\.id)), "留用與故事板不符")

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
        try require(musicGroups.flatMap(\.tracks).allSatisfy { track in
            let start = track.start ?? 0
            return (track.location.map(inFolder) ?? true) && (0...1).contains(track.volume)
                && track.file?.contains("/") != true && start >= 0 && (track.end.map { $0 > start } ?? true)
                && (track.extra.map { $0.from >= 0 && $0.to > $0.from && (1...20).contains($0.times) } ?? true)
        }, "歌曲無效")
        try require(musicGroups.compactMap(\.rhythm).allSatisfy(\.isValid), "節奏無效")
    }
}

extension Project.Source {
    /// The same file, wherever it is now.
    func matches(_ file: MediaFile) -> Bool {
        fileSize != nil && file.fileSize == fileSize && file.url.lastPathComponent == name
    }

    func isEarlier(than other: Self) -> Bool {
        let (a, b) = (time ?? .distantFuture, other.time ?? .distantFuture)
        return a == b ? path.utf8.lexicographicallyPrecedes(other.path.utf8) : a < b
    }
}

