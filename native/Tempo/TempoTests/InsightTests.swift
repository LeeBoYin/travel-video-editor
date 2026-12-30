import CoreMedia
import XCTest
@testable import Tempo

@MainActor
final class InsightTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appending(path: "media") }
    private var cache: InsightCache { InsightCache(folder: root.appending(path: "insights")) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: root.lastPathComponent)
        try FileManager.default.removeItem(at: root)
    }

    private func print(_ values: Float...) -> Data { values.withUnsafeBytes { Data($0) } }

    private func insight(_ tags: [String], _ value: Float, title: String? = nil) -> Insight {
        Insight(stage: .full, parts: [.init(start: 0, end: 4, tags: tags)], prints: [print(value, 0)], title: title, described: true)
    }

    private func file(_ name: String) throws -> MediaFile {
        let url = folder.appending(path: name)
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        return MediaFile(url: url, relativePath: name, fileSize: Int64(size))
    }

    /// Clips one minute apart, or eleven minutes for the last. What is known about them is put in the cache first.
    private func open(_ insights: [Insight]) async throws -> (ProjectStore, Analyzer) {
        for (index, insight) in insights.enumerated() {
            let name = "\(index).mov", minutes = index == insights.count - 1 && index > 1 ? 30.0 : Double(index)
            try await writeTestClip(to: folder.appending(path: name), sampleTicks: Array(0..<120), endTick: 120,
                                    captured: Date(timeIntervalSince1970: minutes * 60 + 1e9))
            cache.save(insight, for: try file(name))
        }
        let analyzer = Analyzer(cache: cache)
        analyzer.paused = false
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent)), support = root.appending(path: "support")
        let store = ProjectStore(bookmarks: Bookmarks(defaults: defaults), analyzer: analyzer) { ProjectDisk(package: $0, support: support) }
        await store.create(at: root.appending(path: "film.tempo"))
        await store.add([folder])
        await store.finishReading()
        await analyzer.finish()
        return (store, analyzer)
    }

    private func twoNoisyShots() -> Project {
        var project = Project.withTestFolder
        project.merge(["a.mov", "b.mov"].map { MediaFile(url: folder.appending(path: $0), relativePath: $0) })
        let duration = CMTime(value: 4, timescale: 1)
        for i in project.sources.indices {
            project.sources[i].playable = [MediaRange(CMTimeRange(start: .zero, duration: duration))]
            project.mark(project.segments[i].id, as: .keep)
            project.cards[i].length = .seconds(MediaTime(duration))
        }
        project.group(project.chapterOrder)
        project.musicGroups[0].tracks = [.init(name: "short", duration: 3500)]
        return project
    }

    func testAutomaticMuteRequiresFullMusicCoverage() {
        var project = twoNoisyShots()
        let noisy = Set(project.sources.map(\.id))
        XCTAssertEqual(project.shots.map(\.frames), [240, 240])
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [false, false])
        project.musicGroups[0].tracks[0].duration = 8000
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [true, true])
        project.musicGroups[0].tracks[0].end = 7999
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [true, false])
        project.musicGroups[0].tracks[0].volume = 0
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [false, false])
        project.musicGroups[0].tracks = [.init(name: "unknown")]
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [false, false])
    }

    func testMusicLoopAndMissingSongRespectManualMute() {
        var project = twoNoisyShots()
        let noisy = Set(project.sources.map(\.id))
        project.musicGroups[0].loops = true
        let before = project
        project.cards[1].muted = true
        project.respectSound(from: before)
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.quieted), [true, false])
        let film = project.cards.enumerated().map { index, card in
            let start = Int64(index) * 240
            return Catalog.FilmShot(card: card.id, frames: start..<(start + 240), picture: TimelineShot())
        }
        var gains = project.soundPlan(for: project.shots).gains
        XCTAssertEqual(gains, [0: 0, 1: 0])
        project.restoreUncoveredAudio(in: &gains, film: film, songs: [], ducks: [])
        XCTAssertEqual(gains, [0: 0.3, 1: 0])
        project.chapters[0].originalOnly = true
        project.quiet(noisy)
        XCTAssertEqual(project.cards.map(\.muted), [false, true])
    }

    func testNoisyShotsKeepOnlyTheMusicUntilTheUserDecides() async throws {
        var cabin = insight([Looking.cabin], 0), waterfall = insight(["水"], 5), quiet = insight([Looking.cabin], 10)
        (cabin.loudness, waterfall.loudness, quiet.loudness) = (-24, -22, -48)
        let (store, _) = try await open([cabin, waterfall, quiet])
        let undo = UndoManager()
        store.undoManager = undo
        for clip in store.catalog.clips { store.edit("留用") { $0.mark(clip.id, as: .keep) } }
        func muted() -> [Bool] { store.catalog.shots.map { store.catalog.card($0.card)!.muted } }
        XCTAssertEqual(muted(), [false, false, false], "Without music nothing would be heard")

        store.edit("music") { project in
            project.group(project.chapterOrder)
            project.musicGroups[0].tracks = [.init(name: "a", duration: 60_000)]
        }
        XCTAssertEqual(muted(), [true, false, false])
        let card = store.catalog.shots[0].card

        // Given back by hand, it stays that way whatever comes next.
        store.edit("sound") { $0.cards[$0.cards.firstIndex { $0.id == card }!].muted = false }
        store.edit("title") { $0.musicGroups[0].title = "b" }
        XCTAssertEqual(muted(), [false, false, false])
        undo.undo()
        undo.undo()
        XCTAssertEqual(muted(), [true, false, false])
        store.edit("no music") { $0.musicGroups[0].tracks = [] }
        XCTAssertEqual(muted(), [false, false, false])
    }

    func testTheFirstVersionIsListenedToAgainButKeepsItsWords() async throws {
        var old = insight([], 0, title: "雲海")
        old.version = 1
        let (store, analyzer) = try await open([old])
        let known = try XCTUnwrap(analyzer.insights.values.first)
        XCTAssertEqual(known.version, Insight.current)
        XCTAssertEqual(known.stage, .full)
        XCTAssertEqual(known.title, "雲海")
        XCTAssertNil(known.loudness, "The test clip has no sound")
        XCTAssertEqual(store.catalog.clips.count, 1)
    }

    func testTagsBelongToThePieceTheyWereSeenIn() {
        let insight = Insight(stage: .full, parts: [.init(start: 0, end: 10, tags: ["人物"]), .init(start: 10, end: 20, tags: ["水", "森林"])], prints: [])
        XCTAssertEqual(insight.tags(from: 0, to: 20), ["人物", "水", "森林"])
        XCTAssertEqual(insight.tags(from: 0, to: 9), ["人物"])
        XCTAssertEqual(insight.tags(from: 8, to: 18), ["水", "森林"], "Two seconds of ten are not enough")
    }

    func testOnlyNearlyIdenticalPicturesAreAlike() {
        XCTAssertTrue(insight([], 0).isAlike(insight([], 0.29)))
        XCTAssertFalse(insight([], 0).isAlike(insight([], 0.31)))
        XCTAssertEqual(Insight.distance(Data(), Data()), .infinity)
        XCTAssertEqual(Insight.distance(print(0, 0), print(3, 4)), 5)
    }

    func testAlikeShotsStackOnlyWhenFilmedCloseTogether() async throws {
        let (store, analyzer) = try await open([insight(["人物"], 0), insight(["人物"], 0.1), insight([], 0.05)])
        let clips = store.catalog.clips
        XCTAssertEqual(clips.count, 3)
        XCTAssertTrue(analyzer.failed.isEmpty)
        XCTAssertNotNil(store.catalog.stack(of: clips[0].id))
        XCTAssertEqual(store.catalog.stack(of: clips[0].id), store.catalog.stack(of: clips[1].id))
        XCTAssertNil(store.catalog.stack(of: clips[2].id), "Half an hour later")
    }

    func testFindingsNeverReplaceWhatTheUserWrote() async throws {
        let (store, _) = try await open([insight(["人物"], 0, title: "登山者走在稜線"), insight(["水"], 9, title: "溪流")])
        let before = store.project, clips = store.catalog.clips
        XCTAssertEqual(clips[0].tags, ["人物"])
        XCTAssertTrue(clips[0].title.hasPrefix("登山者走在稜線"))
        XCTAssertTrue(before.segments.allSatisfy { $0.title == nil && $0.tags == nil }, "Drafts stay out of the project file")
        store.edit("title") { $0.segments[0].title = "出發"; $0.segments[0].tags = [] }
        let own = try XCTUnwrap(store.catalog.clips.first { $0.segment.title != nil })
        XCTAssertEqual(own.title, "出發")
        XCTAssertEqual(own.tags, [], "Removing every tag counts as a choice")
    }

    func testReadsAVideoSecondBySecondAndRemembersIt() async throws {
        let url = folder.appending(path: "a.mov")
        try await writeTestClip(to: url, sampleTicks: Array(0..<150), endTick: 150)
        let video = try await OriginalVideo.load(url: url)
        let glance = try await Looking.glance(at: video), full = try await Looking.study(video)
        XCTAssertEqual(glance.stage, .glance)
        XCTAssertEqual(full.stage, .full)
        XCTAssertEqual(full.parts.first?.start ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(full.parts.last?.end ?? 0, 5, accuracy: 0.05)
        XCTAssertFalse(full.prints.isEmpty)
        let file = try file("a.mov")
        cache.save(full, for: file)
        XCTAssertEqual(cache.load(file), full)
        var other = file
        other.fileSize = 1
        XCTAssertNil(cache.load(other), "Another file with the same name")
    }

    func testAFileThatCannotBeAnalysedCanStillBePicked() async throws {
        let (store, analyzer) = try await open([insight([], 0)])
        let source = try XCTUnwrap(store.project.sources.first).id
        analyzer.stop()
        try Data("no video".utf8).write(to: folder.appending(path: "bad.mov"))
        analyzer.update([.init(source: source, file: try file("bad.mov"), sport: nil)], times: [:])
        await analyzer.finish()
        XCTAssertEqual(analyzer.failed, [source])
        XCTAssertEqual(store.catalog.clips.first?.findings.state, .failed)
        XCTAssertNotNil(store.catalog.clips.first?.range)
    }
}
