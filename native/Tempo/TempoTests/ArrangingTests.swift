import CoreMedia
import XCTest
@testable import Tempo

final class ArrangingTests: XCTestCase {
    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }

    /// Kept clips shot one minute apart.
    private func film(_ seconds: [Double], bpm: Double? = nil) -> Project {
        var project = Project.withTestFolder
        for (index, length) in seconds.enumerated() {
            let range = MediaRange(CMTimeRange(start: time(0), end: time(length)))
            let source = Project.Source(location: .init(folder: testFolder.id, path: "\(index).mov"), fileSize: 1, playable: [range],
                                        captured: Date(timeIntervalSince1970: Double(index) * 60))
            project.sources.append(source)
            project.segments.append(.init(source: source.id))
            project.mark(project.segments[index].id, as: .keep)
        }
        if let bpm { project.setMusic(nil, rhythm: Rhythm(bpm: bpm)) }
        return project
    }

    private func order(_ project: Project) -> String {
        project.shots.map { ($0.source!.path as NSString).deletingPathExtension }.joined()
    }

    private func cards(_ project: Project, _ positions: Int...) -> Set<UUID> { Set(positions.map { project.shots[$0].card }) }

    func testCardsMoveAsOneGroupInFilmOrder() throws {
        let start = film(Array(repeating: 6, count: 6))
        XCTAssertEqual(order(start), "012345")
        func moved(_ positions: Set<UUID>, before index: Int?) -> String {
            var project = start
            project.move(positions, before: index.map { start.shots[$0].card })
            return order(project)
        }
        XCTAssertEqual(moved(cards(start, 4, 1), before: 0), "140235")
        XCTAssertEqual(moved(cards(start, 0, 3), before: nil), "124503")
        XCTAssertEqual(moved(cards(start, 1, 2), before: 2), "012345", "dropped inside itself")
        XCTAssertEqual(moved(cards(start, 1, 4), before: 4), "023145", "in front of a card that moves along")

        var project = start
        project.move(cards(start, 2), before: start.shots[3].card)
        XCTAssertEqual(project, start, "a drop in the same place is not an edit")
        project.move(cards(start, 5), before: start.shots[0].card)
        XCTAssertEqual(project.chapters[0].order, .manual)
        try project.validate()
    }

    func testAChosenPlaceWinsAndShootingOrderCanReturn() throws {
        var project = film(Array(repeating: 6, count: 4))
        let segment = project.segments.map(\.id)
        project.mark(segment[1], as: .maybe)
        project.mark(segment[2], as: .unreviewed)
        XCTAssertEqual(order(project), "03")

        project.keep([segment[1]], before: project.shots[0].card)
        XCTAssertEqual(order(project), "103")
        project.mark(segment[2], as: .keep)
        XCTAssertEqual(order(project), "1032", "after arranging by hand, new clips go last")
        // A clip that is already there moves instead of appearing twice.
        project.keep([segment[2], segment[0]], before: project.shots[0].card)
        XCTAssertEqual(order(project), "0213")
        try project.validate()

        project.restoreShootingOrder()
        XCTAssertEqual(order(project), "0123")
        project.mark(segment[1], as: .reject)
        project.mark(segment[1], as: .keep)
        XCTAssertEqual(order(project), "0123", "placed by time again")
        try project.validate()
    }

    func testReframingKeepsTheRightPictureAndPlaysExactlyThat() throws {
        // 107 BPM does not divide into whole frames, so every length depends on the place in the song.
        var project = film([20, 20, 20], bpm: 107)
        for position in 0..<3 {
            let card = project.shots[position].card
            var framing = try XCTUnwrap(Framing(card, in: project))
            XCTAssertEqual(framing.beats, 8)

            framing.slide(to: 300)
            project.apply(framing)
            XCTAssertEqual(project.shots[position].trim, framing.trim)
            XCTAssertEqual(project.shots[position].status, .aligned(beats: 8))

            // The number of beats changes around the center.
            let center = framing.trim.startFrame * 2 + framing.trim.frameCount
            XCTAssertTrue(framing.setBeats(4))
            XCTAssertLessThanOrEqual(abs(framing.trim.startFrame * 2 + framing.trim.frameCount - center), 1)

            // Pulling one end leaves the other. Two beats at a time, or one with Shift.
            let end = framing.trim.startFrame + framing.trim.frameCount
            framing.drag(.start, to: end - 215, snap: .pair)
            XCTAssertEqual(framing.beats, 6)
            XCTAssertEqual(framing.trim.startFrame + framing.trim.frameCount, end)
            let start = framing.trim.startFrame
            framing.drag(.end, to: start + 170, snap: .beat)
            XCTAssertEqual(framing.beats, 5)
            XCTAssertEqual(framing.trim.startFrame, start)
            project.apply(framing)
            XCTAssertEqual(project.shots[position].trim, framing.trim)

            framing.drag(.end, to: start + 170, snap: .free)
            project.apply(framing)
            XCTAssertEqual(project.shots[position].frames, 170)
            XCTAssertEqual(project.shots[position].status, .free)
            framing.toggleFree()
            XCTAssertEqual(framing.beats, 6)
            project.apply(framing)
        }
        try project.validate()
    }

    func testReframingStopsAtTheFootage() throws {
        // 1.2 seconds hold two beats at 120 BPM, not four.
        var project = film([1.2, 20], bpm: 120)
        var framing = try XCTUnwrap(Framing(project.shots[0].card, in: project))
        XCTAssertEqual(framing.beats, 2)
        XCTAssertFalse(framing.setBeats(4))
        XCTAssertFalse(framing.step(1, fine: false))
        XCTAssertFalse(framing.step(-1, fine: false))
        XCTAssertTrue(framing.step(-1, fine: true))
        XCTAssertEqual(framing.beats, 1)

        // With the end near the start of the file there is no room for a beat. The real length is marked.
        framing.drag(.end, to: 0, snap: .pair)
        framing.slide(to: 0)
        framing.drag(.end, to: 20, snap: .free)
        framing.drag(.start, to: 0, snap: .pair)
        XCTAssertTrue(framing.isShort)
        XCTAssertTrue(framing.needsAlign)
        project.apply(framing)
        XCTAssertEqual(project.shots[0].status, .short)
        XCTAssertEqual(project.shots[0].frames, 20)

        // Without a rhythm lengths are seconds. Only Option locks them.
        project = film([20])
        framing = try XCTUnwrap(Framing(project.shots[0].card, in: project))
        framing.drag(.end, to: 100, snap: .pair)
        XCTAssertEqual(framing.length, .seconds(MediaTime(RenderPlan.time(atFrame: 100))))
        XCTAssertTrue(framing.step(1, fine: false))
        XCTAssertEqual(framing.trim.frameCount, 130)
        project.apply(framing)
        XCTAssertEqual(project.shots[0].status, .seconds)
    }

    func testRowsWrapAndADropMeansTheSamePlaceAtBothEnds() {
        XCTAssertEqual([0.1, 0.25, 0.5, 0.75, 1, 1.5, 2, 9].map { (BoardLayout.stretch($0) * 1000).rounded() / 1000 },
                       [0.65, 0.65, 0.8, 0.9, 1, 1.25, 1.5, 1.5])
        // 100 + 8 + 80 fits in 224 - 24, a third card does not.
        let layout = BoardLayout(widths: [100, 80, 100, 60, 150], cardHeight: 50, width: 224)
        XCTAssertEqual(layout.rows, [0..<2, 2..<4, 4..<5])
        let first = layout.insertion(at: CGPoint(x: 220, y: 20)), second = layout.insertion(at: CGPoint(x: 0, y: 80))
        XCTAssertEqual(first.index, 2)
        XCTAssertEqual(second.index, 2)
        XCTAssertNotEqual(first.line, second.line, "the line stays by the pointer")
        XCTAssertEqual(layout.insertion(at: CGPoint(x: 70, y: 20)).index, 1)
        XCTAssertEqual(layout.insertion(at: CGPoint(x: 20, y: 900)).index, 5)
        XCTAssertEqual(layout.neighbour(of: 1, rows: 1), 3)
        XCTAssertEqual(layout.neighbour(of: 3, rows: 1), 4)
        XCTAssertNil(layout.neighbour(of: 0, rows: -1))
        XCTAssertEqual(layout.cards(in: CGRect(x: 100, y: 40, width: 30, height: 30)), [0, 1, 2, 3])
        XCTAssertEqual(BoardLayout(widths: [], cardHeight: 50, width: 224).insertion(at: .zero).index, 0)
    }
}
