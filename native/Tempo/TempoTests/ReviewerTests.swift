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
        let store = ProjectStore(bookmarks: Bookmarks(defaults: defaults)) { ProjectDisk(package: $0, support: support) }
        undo = UndoManager()
        store.undoManager = undo
        let reviewer = Reviewer(store: store)
        let package = root.appending(path: "film.tempo")
        if FileManager.default.fileExists(atPath: package.path) {
            await store.open(package)
        } else {
            await store.create(at: package)
            await store.add([folder])
        }
        undo.removeAllActions()
        await store.finishReading()
        reviewer.reset()
        return (store, reviewer)
    }

    private func numbers(_ reviewer: Reviewer) -> [String] { reviewer.visible.map(\.number) }
    private func focused(_ reviewer: Reviewer) -> String? { reviewer.clip(reviewer.focus)?.number }
    private func board(_ store: ProjectStore) -> [String] {
        store.catalog.shots.compactMap { store.catalog.clip(ofCard: $0.card)?.number }
    }

    /// Model and keyboard flow only. No decoder, background analysis or rendering.
    func testReviewBaselineWithOfflineMedia() async throws {
        var project = Project.withTestFolder
        let span = MediaRange(CMTimeRange(start: .zero, duration: CMTime(value: 10, timescale: 1)))
        for index in 0..<300 {
            let source = Project.Source(location: .init(folder: testFolder.id, path: "\(index).mov"),
                                        playable: [span], captured: Date(timeIntervalSince1970: 1e9 + Double(index)))
            project.sources.append(source)
            project.segments.append(.init(source: source.id))
        }
        let package = root.appending(path: "film.tempo")
        try await ProjectDisk(package: package, support: root.appending(path: "support")).create(project)
        let (store, reviewer) = try await reopen()
        XCTAssertEqual(focused(reviewer), "001")
        var samples: [Duration] = []
        for index in 0..<30 {
            let start = ContinuousClock.now
            reviewer.review(index.isMultiple(of: 2) ? .keep : .maybe)
            samples.append(start.duration(to: .now))
        }
        print("Review 30 of 300 offline clips, P95: \(samples.sorted()[28])")
        XCTAssertEqual(focused(reviewer), "031")
        XCTAssertEqual(board(store).count, 15)
        undo.undo()
        XCTAssertEqual(focused(reviewer), "030")
        undo.redo()
        let edited = store.project
        await store.open(package)
        XCTAssertEqual(store.saveState, .saved)
        XCTAssertEqual(store.project, edited)
        XCTAssertEqual(store.catalog.reviewed, 30)
    }

    func testVeryShortVideosWaitAsideUntilWanted() async throws {
        for (index, ticks) in [Int64(30), 60, 45].enumerated() {
            try await writeTestClip(to: folder.appending(path: "s\(index).mov"), sampleTicks: Array(0..<ticks), endTick: ticks,
                                    captured: Date(timeIntervalSince1970: Double(index) * 60 + 1e9))
        }
        let (store, reviewer) = try await reopen()
        XCTAssertEqual(numbers(reviewer), ["002"])
        XCTAssertEqual(store.catalog.slips.map(\.number), ["001", "003"])
        XCTAssertEqual(store.catalog.counts[.unreviewed], 1)

        // Kept from there, it is an ordinary clip, and stays one when taken back.
        reviewer.setFilter(.slips)
        XCTAssertEqual(numbers(reviewer), ["001", "003"])
        reviewer.review(.keep)
        XCTAssertEqual(board(store), ["001"])
        XCTAssertEqual(focused(reviewer), "003")
        let kept = try XCTUnwrap(store.catalog.clips.first { $0.number == "001" })
        store.edit("x") { $0.mark(kept.id, as: .unreviewed) }
        XCTAssertEqual(store.catalog.clips.map(\.number), ["001", "002"])

        reviewer.want(store.catalog.slips)
        XCTAssertEqual(numbers(reviewer), ["001", "002", "003"])
        XCTAssertEqual(reviewer.filter, .unreviewed)
        undo.undo()
        XCTAssertEqual(store.catalog.slips.map(\.number), ["003"])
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

    func testRangesAndCutsWorkWithKeysPressedInARow() async throws {
        let (store, reviewer) = try await open(2, seconds: 10)
        let first = try XCTUnwrap(reviewer.visible.first?.id)
        reviewer.beginRange(in: first, at: 0.2, slop: 0)
        reviewer.dragRange(to: 0.5, modifiers: [])
        reviewer.endRange()
        XCTAssertEqual(reviewer.selection?.range.duration, CMTime(value: 3, timescale: 1))
        // Passing over another clip leaves the range alone.
        reviewer.skim(.clip(reviewer.visible[1].id), at: 0.5)
        XCTAssertNil(reviewer.hover)

        // Keep the range, then reject what follows, before the cut has finished.
        reviewer.perform { reviewer.review(.keep) }
        reviewer.perform { reviewer.review(.reject) }
        await reviewer.finishCuts()
        XCTAssertNil(reviewer.selection)
        XCTAssertNil(reviewer.monitor.still.error)
        XCTAssertEqual(store.catalog.clips.map(\.number), ["001.1", "001.2", "001.3", "002"])
        XCTAssertEqual(store.catalog.clips.map(\.mark), [.unreviewed, .keep, .reject, .unreviewed])
        XCTAssertEqual(board(store), ["001.2"])
        XCTAssertEqual(store.catalog.shots[0].trim.sourceRange.start, CMTime(value: 2, timescale: 1))
        XCTAssertEqual(store.catalog.shots[0].frames, 180)
        undo.undo()
        undo.undo()
        XCTAssertEqual(store.catalog.clips.map(\.number), ["001", "002"])

        // One cut at the picture shown, then the later part is in focus.
        reviewer.select(.clip(first), at: 0.4)
        reviewer.split()
        await reviewer.finishCuts()
        XCTAssertEqual(focused(reviewer), "001.2")
        XCTAssertEqual(store.catalog.clips[1].range?.start, CMTime(value: 4, timescale: 1))
        // Between two pictures, the cut goes to the start of the one shown.
        reviewer.select(.clip(first), at: 0.4137)
        reviewer.split()
        await reviewer.finishCuts()
        XCTAssertEqual(store.catalog.clips[1].range?.start, CMTime(value: 49, timescale: 30))
        undo.undo()
        reviewer.select(.clip(store.catalog.clips[1].id))
        // At its first picture there is nothing to cut.
        reviewer.split()
        await reviewer.finishCuts()
        XCTAssertEqual(store.catalog.clips.count, 3)

        reviewer.select(.clip(first))
        reviewer.select(.clip(store.catalog.clips[1].id), modifiers: .shift)
        XCTAssertNil(reviewer.joinProblem)
        reviewer.join()
        XCTAssertEqual(numbers(reviewer), ["001", "002"])
        XCTAssertEqual(focused(reviewer), "001")
        XCTAssertNoThrow(try store.project.validate())
    }

    func testProxiesPairByNameAndMustMatchInTime() async throws {
        for name in ["DJI_1_D.MP4", "DJI_1_D.LRF", "VID_2018_091.mp4", "LRV_2018_091.lrv", "IMG_1.MOV", "LRV_other.lrv"] {
            try Data("x".utf8).write(to: folder.appending(path: name))
        }
        let files = try MediaFolder.files(in: folder, id: UUID())
        XCTAssertEqual(files.map { $0.proxy?.lastPathComponent }, ["DJI_1_D.LRF", nil, "LRV_2018_091.lrv"])

        func timing(_ seconds: Double) -> VideoTrackTiming {
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 60_000))
            return VideoTrackTiming(mappings: [CMTimeMapping(source: range, target: range)])
        }
        XCTAssertTrue(timing(12.296).matches(timing(12.312)))
        XCTAssertFalse(timing(12.296).matches(timing(11.9)))
    }

    // MARK: Storyboard

    /// Cards of 100 × 50 in one row, in a view that starts at y 500 of the window.
    private func layBoard(_ store: ProjectStore, _ reviewer: Reviewer) {
        reviewer.board.layout = BoardLayout(widths: store.catalog.shots.map { _ in 100 }, cardHeight: 50, width: 1000)
        reviewer.board.viewport = CGRect(x: 0, y: 500, width: 1000, height: 200)
    }

    private func middle(_ index: Int, _ reviewer: Reviewer) -> CGPoint {
        let frame = reviewer.board.layout.frames[index]
        return CGPoint(x: frame.midX, y: frame.midY + 500)
    }

    func testCardsMoveTogetherAsOneStepAndEscapeGivesUpTheDrag() async throws {
        let (store, reviewer) = try await open(5)
        for _ in 0..<4 { reviewer.review(.keep) }
        layBoard(store, reviewer)
        let cards = store.catalog.shots.map(\.card)

        // One card, dropped after the last.
        let end = CGPoint(x: 990, y: middle(0, reviewer).y)
        reviewer.dragOnBoard(from: middle(0, reviewer), to: middle(2, reviewer))
        XCTAssertEqual(board(store), ["001", "002", "003", "004"], "Nothing moves before the drop")
        reviewer.dragOnBoard(from: middle(0, reviewer), to: end)
        reviewer.endBoardDrag()
        XCTAssertEqual(board(store), ["002", "003", "004", "001"])
        XCTAssertEqual(store.project.chapters[0].order, .manual)
        undo.undo()
        XCTAssertEqual(board(store), ["001", "002", "003", "004"])
        XCTAssertEqual(reviewer.landed, Set(cards))

        // A frame around the middle two, then both to the front.
        let below = CGPoint(x: middle(2, reviewer).x, y: 620)
        reviewer.dragOnBoard(from: below, to: middle(1, reviewer))
        reviewer.endBoardDrag()
        XCTAssertEqual(reviewer.pickedCards, [cards[1], cards[2]])
        reviewer.dragOnBoard(from: middle(2, reviewer), to: CGPoint(x: 2, y: middle(0, reviewer).y))
        reviewer.endBoardDrag()
        XCTAssertEqual(board(store), ["002", "003", "001", "004"])
        XCTAssertEqual(reviewer.pickedCards, [cards[1], cards[2]], "Still chosen, to move on")

        // Escape, while the button is still down.
        reviewer.dragOnBoard(from: middle(0, reviewer), to: end)
        XCTAssertTrue(reviewer.cancel())
        reviewer.dragOnBoard(from: middle(0, reviewer), to: end)
        XCTAssertNil(reviewer.carry)
        reviewer.endBoardDrag()
        XCTAssertEqual(board(store), ["002", "003", "001", "004"])

        // Outside the storyboard nothing happens.
        reviewer.dragOnBoard(from: middle(0, reviewer), to: end)
        reviewer.dragOnBoard(from: middle(0, reviewer), to: CGPoint(x: 300, y: 100))
        reviewer.endBoardDrag()
        XCTAssertEqual(board(store), ["002", "003", "001", "004"])

        // Rejecting both is one step too.
        reviewer.review(.reject)
        XCTAssertEqual(board(store), ["001", "004"])
        undo.undo()
        XCTAssertEqual(board(store), ["002", "003", "001", "004"])
        XCTAssertEqual(reviewer.outOfShootingOrder.map(\.count).reduce(0, +), 3)
        reviewer.restoreShootingOrder(of: store.project.chapters[0].id)
        XCTAssertEqual(board(store), ["001", "002", "003", "004"])
    }

    func testClipsAndRangesDropAtAChosenPlace() async throws {
        let (store, reviewer) = try await open(5, seconds: 6)
        for _ in 0..<2 { reviewer.review(.keep) }
        layBoard(store, reviewer)
        let front = CGPoint(x: 2, y: middle(0, reviewer).y)

        // The queue goes on as if the clip had been kept with the key.
        let third = try XCTUnwrap(reviewer.visible.first?.id)
        reviewer.carryClip(third, to: CGPoint(x: 300, y: 100))
        reviewer.carryClip(third, to: front)
        reviewer.endBoardDrag()
        XCTAssertEqual(board(store), ["003", "001", "002"])
        XCTAssertEqual(focused(reviewer), "004")

        // Part of a clip. It leaves the filmstrip only over the storyboard.
        layBoard(store, reviewer)
        let fourth = try XCTUnwrap(reviewer.visible.first?.id)
        reviewer.beginRange(in: fourth, at: 0.5, slop: 0)
        reviewer.dragRange(to: 0.8, modifiers: [])
        reviewer.endRange()
        let range = try XCTUnwrap(reviewer.selection?.range)
        reviewer.beginRange(in: fourth, at: 0.6, slop: 0)
        reviewer.dragRange(to: 0.7, modifiers: [], point: front)
        XCTAssertEqual(reviewer.carry, .range)
        reviewer.endRange()
        await reviewer.finishCuts()
        let first = try XCTUnwrap(store.catalog.shots.first)
        XCTAssertEqual(first.trim.sourceRange.start, range.start)
        XCTAssertEqual(store.catalog.shots.count, 4)
        undo.undo()
        XCTAssertEqual(board(store), ["003", "001", "002"])
    }

    func testReframingShowsEachMoveButSavesOneStep() async throws {
        let (store, reviewer) = try await open(2, seconds: 6)
        store.setMusic(nil, rhythm: Rhythm(bpm: 120))
        reviewer.review(.keep)
        reviewer.review(.keep)
        let cards = store.catalog.shots.map(\.card)
        func trim() -> SlipTrim { store.catalog.shot(cards[0])!.trim }
        let before = trim()

        reviewer.refine(cards[0])
        XCTAssertEqual(reviewer.framing?.trim, before)
        reviewer.beginReframing(nil, at: before.startFrame + 10)
        for step in 1...4 as ClosedRange<Int64> {
            reviewer.reframe(to: before.startFrame + 10 + step * 10, slop: 0, modifiers: .option)
            XCTAssertEqual(trim().startFrame, before.startFrame + step * 10, "The storyboard follows")
        }
        reviewer.endReframing()
        undo.undo()
        XCTAssertEqual(trim(), before)
        XCTAssertEqual(reviewer.framing?.trim, before)

        // Escape first gives up the drag, then leaves.
        reviewer.beginReframing(.end, at: before.startFrame + before.frameCount)
        reviewer.reframe(to: before.startFrame + 60, slop: 0, modifiers: [])
        XCTAssertEqual(trim().frameCount, 60)
        XCTAssertTrue(reviewer.cancel())
        XCTAssertEqual(trim(), before)
        XCTAssertNotNil(reviewer.framing)
        reviewer.endReframing()
        XCTAssertEqual(reviewer.activeEdge, .end, "Arrow keys go on with the end that was touched")
        reviewer.nudge(-1, fine: true)
        XCTAssertEqual(trim().frameCount, before.frameCount - 30)
        undo.undo()
        reviewer.activeEdge = nil

        // Holding an arrow key is one step. Pressing it again is another.
        reviewer.nudge(1, fine: true)
        reviewer.nudge(1, fine: true, repeating: true)
        reviewer.nudge(1, fine: true, repeating: true)
        reviewer.nudge(1, fine: true)
        XCTAssertEqual(trim().startFrame, before.startFrame + 24)
        undo.undo()
        XCTAssertEqual(trim().startFrame, before.startFrame + 18)
        undo.undo()
        XCTAssertEqual(trim(), before)

        reviewer.refineNeighbour(1)
        XCTAssertEqual(reviewer.framing?.card, cards[1])
        XCTAssertTrue(reviewer.cancel())
        XCTAssertNil(reviewer.framing)
        XCTAssertEqual(reviewer.focus, .card(cards[1]))

        // Several cards take one length. The rest of the storyboard is not touched.
        reviewer.selectAll()
        reviewer.setChosenBeats(6)
        XCTAssertEqual(store.catalog.shots.map(\.frames), [180, 180])
        XCTAssertEqual(reviewer.chosenBeats, 6)
        reviewer.setChosenBeats(16)
        XCTAssertEqual(store.catalog.shots.map(\.frames), [180, 180], "Six seconds cannot hold sixteen beats")
        undo.undo()
        XCTAssertEqual(trim(), before)
    }

    func testFilmPlaysPartsAndKeepsUpWithTheStoryboard() async throws {
        let (store, reviewer) = try await open(3)
        for _ in 0..<3 { reviewer.review(.keep) }
        let film = reviewer.film, cards = store.catalog.shots.map(\.card)
        XCTAssertEqual(film.ranges.map(\.frames), [0..<120, 120..<240, 240..<360])
        XCTAssertEqual(film.seam(around: cards[0]), 0..<210)
        XCTAssertEqual(film.seam(around: cards[1]), 30..<330)
        XCTAssertEqual(film.seam(around: cards[2]), 150..<360)

        reviewer.refine(cards[1])
        film.play(110..<130)
        XCTAssertTrue(film.playing, "Also while it is being put together")
        await film.finishLoading()
        XCTAssertTrue(film.isUp)
        XCTAssertEqual(film.current, cards[0])
        for _ in 0..<60 where film.playing { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(film.playback.frame, 129)
        XCTAssertFalse(film.isUp, "Refining returns to its two pictures")
        XCTAssertNil(film.current)

        // An edit makes the film old. It is put together again before it plays.
        film.seek(to: 200)
        XCTAssertEqual(film.current, cards[1])
        reviewer.stepLength(-1, fine: true)
        let count = store.catalog.shots.map(\.frames).reduce(0, +)
        XCTAssertLessThan(count, 360)
        film.refresh(preparing: false)
        XCTAssertFalse(film.isUp)
        XCTAssertNil(film.playback.timeline)
        film.play(0..<30)
        await film.finishLoading()
        XCTAssertEqual(film.playback.timeline?.plan.frameCount, count)
        film.close()
        reviewer.monitor.close()
    }

    func testEachWorkspaceKeepsItsOwnPlace() async throws {
        let (store, reviewer) = try await open(4)
        reviewer.review(.keep)
        reviewer.review(.keep)
        let clip = reviewer.focus, cards = store.catalog.shots.map(\.card)
        XCTAssertEqual(focused(reviewer), "003")
        reviewer.open(.board)
        XCTAssertEqual(reviewer.focus, .card(cards[0]))
        reviewer.move(1)
        reviewer.open(.pick)
        XCTAssertEqual(reviewer.focus, clip)
        reviewer.open(.board)
        XCTAssertEqual(reviewer.focus, .card(cards[1]))
        reviewer.revealSource(of: cards[1])
        XCTAssertEqual(reviewer.workspace, .pick)
        XCTAssertEqual(focused(reviewer), "002")
    }
}
