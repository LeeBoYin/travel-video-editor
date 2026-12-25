import CoreMedia
import XCTest
@testable import Tempo

@MainActor
final class ReviewerTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appending(path: "media") }
    private var undo: UndoManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: root.lastPathComponent)
        try FileManager.default.removeItem(at: root)
    }

    /// Clips shot one minute apart. The names run the other way, so order must come from the time.
    private func open(_ count: Int, seconds: Int64 = 2) async throws -> (ProjectStore, Reviewer) {
        for index in 0..<count {
            let url = folder.appending(path: "\(count - index).mov")
            try await writeTestClip(to: url, sampleTicks: Array(0..<(seconds * 30)), endTick: seconds * 30,
                                    captured: Date(timeIntervalSince1970: Double(index) * 60 + 1e9))
        }
        return try await reopen()
    }

    private func reopen() async throws -> (ProjectStore, Reviewer) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let support = root.appending(path: "support")
        let store = ProjectStore(bookmarks: FolderBookmarks(defaults: defaults)) { ProjectDisk(folder: $0, support: support) }
        undo = UndoManager()
        store.undoManager = undo
        let reviewer = Reviewer(store: store)
        await store.open(folder)
        await store.finishReading()
        reviewer.reset()
        return (store, reviewer)
    }

    private func numbers(_ reviewer: Reviewer) -> [String] { reviewer.visible.map(\.number) }
    private func focused(_ reviewer: Reviewer) -> String? { reviewer.clip(reviewer.focus)?.number }
    private func board(_ store: ProjectStore) -> [String] {
        store.catalog.shots.compactMap { store.catalog.clip(ofCard: $0.card)?.number }
    }

    func testQueueFillsTheFreedPlaceAndEveryKeyUndoesAlone() async throws {
        let (store, reviewer) = try await open(4)
        XCTAssertEqual(store.catalog.clips.map(\.name), ["4.mov", "3.mov", "2.mov", "1.mov"])
        XCTAssertEqual(focused(reviewer), "001")

        // Quick keys, all within one run loop pass.
        reviewer.review(.keep)
        reviewer.review(.maybe)
        reviewer.review(.reject)
        XCTAssertEqual(numbers(reviewer), ["004"])
        XCTAssertEqual(focused(reviewer), "004")
        XCTAssertEqual(store.catalog.reviewed, 3)

        undo.undo()
        XCTAssertEqual(numbers(reviewer), ["003", "004"])
        XCTAssertEqual(focused(reviewer), "003")
        undo.undo()
        XCTAssertEqual(numbers(reviewer), ["002", "003", "004"])
        undo.redo()
        XCTAssertEqual(numbers(reviewer), ["003", "004"])

        reviewer.review(.keep)
        reviewer.review(.keep)
        XCTAssertNil(reviewer.focus)
        XCTAssertEqual(board(store), ["001", "003", "004"])
    }

    func testTakingBackFollowsReviewOrderEvenAfterReopening() async throws {
        var (store, reviewer) = try await open(3)
        reviewer.review(.reject)
        reviewer.review(.keep)
        await store.flush()
        (store, reviewer) = try await reopen()
        reviewer.takeBack()
        XCTAssertEqual(numbers(reviewer), ["002", "003"])
        XCTAssertEqual(focused(reviewer), "002")
        XCTAssertTrue(store.project.cards.isEmpty)
        reviewer.takeBack()
        XCTAssertEqual(numbers(reviewer), ["001", "002", "003"])
        reviewer.takeBack()
        XCTAssertEqual(numbers(reviewer), ["001", "002", "003"])
    }

    func testOtherFiltersKeepOrderAndAllIncludesRejected() async throws {
        let (store, reviewer) = try await open(3)
        reviewer.review(.reject)
        reviewer.setFilter(.all)
        XCTAssertEqual(numbers(reviewer), ["001", "002", "003"])
        // In a list that keeps its items, the next unreviewed clip is chosen.
        reviewer.review(.maybe, reviewer.focus)
        XCTAssertEqual(focused(reviewer), "002")
        XCTAssertEqual(store.catalog.counts[.maybe], 1)
        reviewer.setFilter(.maybe)
        reviewer.takeBack()
        XCTAssertTrue(reviewer.visible.isEmpty)
        XCTAssertEqual(store.catalog.reviewed, 0)
    }

    func testBoardFollowsShootingTimeUntilArrangedByHand() async throws {
        let (store, reviewer) = try await open(4)
        let id = Dictionary(uniqueKeysWithValues: store.catalog.clips.map { ($0.number, $0.id) })
        for number in ["003", "001"] { reviewer.review(.keep, id[number].map { .clip($0) }) }
        XCTAssertEqual(board(store), ["001", "003"])
        store.edit("手排") { $0.chapters[0].order = .manual }
        reviewer.review(.keep, id["002"].map { .clip($0) })
        XCTAssertEqual(board(store), ["001", "003", "002"])
        // Keeping it again does not add another card.
        reviewer.setFilter(.all)
        reviewer.review(.keep, id["002"].map { .clip($0) })
        XCTAssertEqual(store.project.cards.count, 3)

        // A card reviewed from the storyboard leaves it, and the others stay in place.
        reviewer.review(.maybe, .card(store.catalog.shots[1].card))
        XCTAssertEqual(board(store), ["001", "002"])
        XCTAssertEqual(store.catalog.counts[.maybe], 1)
        guard case .card = reviewer.focus else { return XCTFail("應留在故事板") }
        XCTAssertNoThrow(try store.project.validate())
    }

    func testProxiesPairByNameAndMustMatchInTime() async throws {
        for name in ["DJI_1_D.MP4", "DJI_1_D.LRF", "VID_2018_091.mp4", "LRV_2018_091.lrv", "IMG_1.MOV", "LRV_other.lrv"] {
            try Data("x".utf8).write(to: folder.appending(path: name))
        }
        let files = try MediaFolder.files(in: folder)
        XCTAssertEqual(files.map { $0.proxy?.lastPathComponent }, ["DJI_1_D.LRF", nil, "LRV_2018_091.lrv"])

        func timing(_ seconds: Double) -> VideoTrackTiming {
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 60_000))
            return VideoTrackTiming(mappings: [CMTimeMapping(source: range, target: range)])
        }
        XCTAssertTrue(timing(12.296).matches(timing(12.312)))
        XCTAssertFalse(timing(12.296).matches(timing(11.9)))
    }
}
