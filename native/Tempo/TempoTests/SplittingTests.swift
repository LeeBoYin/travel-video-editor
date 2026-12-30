import CoreMedia
import XCTest
@testable import Tempo

final class SplittingTests: XCTestCase {
    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    private func range(_ start: Double, _ end: Double) -> CMTimeRange { CMTimeRange(start: time(start), end: time(end)) }

    private func sample(_ mark: Project.Mark = .unreviewed) -> (Project, UUID) {
        var project = Project.withTestFolder
        let source = Project.Source(location: .init(folder: testFolder.id, path: "a.mov"), fileSize: 1, playable: [MediaRange(range(0, 20))])
        project.sources = [source]
        project.segments = [.init(source: source.id)]
        let id = project.segments[0].id
        project.mark(id, as: mark)
        return (project, id)
    }

    private func marks(_ project: Project) -> [Project.Mark] {
        Catalog(project, files: []).clips.map(\.mark)
    }

    func testUnusedPartsInheritMarksButKeptOnesReturnToReview() throws {
        for mark in [Project.Mark.unreviewed, .maybe, .reject] {
            var (project, id) = sample(mark)
            let later = try project.split(id, at: time(12))
            XCTAssertEqual(marks(project), [mark, mark])
            XCTAssertEqual(project.footage(of: id), range(0, 12))
            XCTAssertEqual(project.footage(of: later), range(12, 20))
            XCTAssertEqual(Catalog(project, files: []).clips.map(\.number), ["001.1", "001.2"])
            try project.validate()
        }
        // The automatic shot uses 0 to 5 seconds.
        var (project, id) = sample(.keep)
        try project.split(id, at: time(12))
        XCTAssertEqual(marks(project), [.keep, .unreviewed])
        try project.validate()
    }

    func testUsedPictureIsNeverCutAndKeepsItsFraming() throws {
        var (project, id) = sample(.keep)
        project.cards[0].start = MediaTime(time(8))
        project.cards[0].length = .seconds(MediaTime(time(4)))
        let before = project
        XCTAssertThrowsError(try project.split(id, at: time(10))) {
            XCTAssertEqual($0 as? Project.SplitProblem, .insideUse)
        }
        XCTAssertThrowsError(try project.split(id, at: .zero)) { XCTAssertEqual($0 as? Project.SplitProblem, .edge) }
        XCTAssertEqual(project, before)

        // The card moves to the part that holds its picture, right at the cut.
        let later = try project.split(id, at: time(8))
        XCTAssertEqual(marks(project), [.unreviewed, .keep])
        XCTAssertEqual(project.cards[0].segment, later)
        XCTAssertEqual(project.shots[0].trim, before.shots[0].trim)
        let last = try project.split(later, at: time(12))
        XCTAssertEqual(marks(project), [.unreviewed, .keep, .unreviewed])
        XCTAssertEqual(project.shots[0].trim, before.shots[0].trim)

        let joined = try project.join([id, later, last])
        XCTAssertEqual(joined, id)
        XCTAssertEqual(project.shots[0].trim, before.shots[0].trim)
        XCTAssertEqual(marks(project), [.keep])
        XCTAssertNil(project.segments[0].range)
        try project.validate()
    }

    func testTakingARangeCutsOnlyWhereSomethingIsLeft() throws {
        var (project, id) = sample()
        let middle = try project.take(range(6, 10), in: id, as: .keep, use: range(6, 10), length: .seconds(MediaTime(time(4))),
                                      needsAlign: false)
        XCTAssertEqual(marks(project), [.unreviewed, .keep, .unreviewed])
        XCTAssertEqual(project.footage(of: middle), range(6, 10))
        XCTAssertEqual(project.shots.map(\.trim.sourceRange), [range(6, 10)])

        // The end is 0.1 seconds away, too little to be a clip of its own.
        let last = try XCTUnwrap(project.segments.last?.id)
        try project.take(range(15, 19.9), in: last, as: .reject, use: range(15, 19.9),
                         length: .seconds(MediaTime(time(4.9))), needsAlign: false)
        XCTAssertEqual(marks(project), [.unreviewed, .keep, .unreviewed, .reject])
        XCTAssertEqual(project.footage(of: try XCTUnwrap(project.segments.last?.id)), range(15, 20))

        for mark in [Project.Mark.keep, .maybe, .reject] {
            let before = project
            XCTAssertThrowsError(try project.take(range(9, 10), in: middle, as: mark, use: range(9, 10), length: .beats(2),
                                                  needsAlign: false)) {
                XCTAssertEqual($0 as? Project.SplitProblem, .overlapsUse)
            }
            XCTAssertEqual(project, before)
        }
        // Another shot can come from the same video.
        try project.take(range(1, 3), in: id, as: .keep, use: range(1, 3), length: .free(MediaTime(time(2))), needsAlign: false)
        XCTAssertEqual(project.shots.map(\.trim.sourceRange), [range(1, 3), range(6, 10)])
        try project.validate()
    }

    func testCutPointsBetweenOutputFramesNeverShowTheEarlierPicture() throws {
        var (project, id) = sample()
        let picture = CMTime(value: 1001, timescale: 30_000)
        let start = CMTimeMultiply(picture, multiplier: 90) // 3.003 s, not on the 60 fps grid.
        var pick = RangeSelection(clip: id, bounds: range(0, 20), period: nil, at: start)
        pick.drag(from: start, to: start + time(2), snap: .pair)
        pick.align(to: .zero)
        XCTAssertEqual(pick.range, CMTimeRange(start: RenderPlan.time(atFrame: 181), duration: time(2)))
        // The app cuts at the pictures around the aligned range.
        let cut = CMTimeRange(start: start, end: CMTimeMultiply(picture, multiplier: 151))
        try project.take(cut, in: id, as: .keep, use: pick.range, length: pick.length, needsAlign: false)
        let shot = try XCTUnwrap(project.shots.first)
        XCTAssertEqual(shot.trim.sourceRange, pick.range)
        XCTAssertFalse(shot.crossesSplit)

        // At the end of the clip there is no later frame to move to.
        pick.drag(from: time(18.01), to: time(20), snap: .pair)
        pick.align(to: .zero)
        XCTAssertEqual(pick.range.start, RenderPlan.time(atFrame: 1081))
        XCTAssertLessThanOrEqual(pick.range.end, time(20))
    }

    func testJoinPreservesDistinctAnnotationsInFootageOrder() throws {
        var (project, a) = sample()
        let b = try project.split(a, at: time(5)), c = try project.split(b, at: time(10))
        project.segments[0].tags = ["山景"]
        project.segments[0].note = "清晨"
        project.segments[1].title = "山屋"
        project.segments[1].tags = ["山景", "出發"]
        project.segments[1].note = "清晨"
        project.segments[2].title = "稜線"
        project.segments[2].tags = ["登頂"]
        project.segments[2].note = "起霧了"
        project.segments.reverse()
        try project.join([c, b, a])
        let saved = try Project(data: project.encoded())
        XCTAssertEqual(saved.segments.count, 1)
        let joined = try XCTUnwrap(saved.segments.first)
        XCTAssertEqual(joined.title, "山屋 ／ 稜線")
        XCTAssertEqual(joined.tags, ["山景", "出發", "登頂"])
        XCTAssertEqual(joined.note, "清晨\n起霧了")
    }

    func testJoinDoesNotDuplicateInheritedTextOrResetClearedTags() throws {
        var (project, a) = sample()
        project.segments[0].title = "山屋"
        project.segments[0].note = "想再來一次"
        let before = project
        let b = try project.split(a, at: time(5))
        try project.join([a, b])
        XCTAssertEqual(project, before)
        let c = try project.split(a, at: time(5))
        project.segments[1].tags = []
        try project.join([a, c])
        XCTAssertEqual(project.segments[0].tags, [])
    }

    func testMergingExplainsWhatIsInTheWay() throws {
        var (project, a) = sample()
        let b = try project.split(a, at: time(5)), c = try project.split(b, at: time(10))
        XCTAssertEqual(project.joinProblem([a]), .tooFew)
        XCTAssertEqual(project.joinProblem([a, c]), .apart)
        XCTAssertNil(project.joinProblem([a, b, c]))
        project.mark(a, as: .maybe)
        XCTAssertNil(project.joinProblem([a, b]))
        project.mark(b, as: .reject)
        XCTAssertEqual(project.joinProblem([a, b]), .mixedMarks)
        project.mark(a, as: .keep)
        project.mark(b, as: .keep)
        XCTAssertEqual(project.joinProblem([a, b]), .manyUses)
        XCTAssertThrowsError(try project.join([a, b]))

        let other = Project.Source(location: .init(folder: testFolder.id, path: "b.mov"), playable: [MediaRange(range(0, 5))])
        project.sources.append(other)
        project.segments.append(.init(source: other.id))
        XCTAssertEqual(project.joinProblem([a, project.segments.last!.id]), .otherSource)

        // One mark and unreviewed parts become that mark.
        project.mark(b, as: .maybe)
        let joined = try project.join([b, c])
        XCTAssertEqual(project.segments.first { $0.id == joined }?.mark, .maybe)
        XCTAssertEqual(project.footage(of: joined), range(5, 20))
        try project.validate()
    }

    func testSelectedLengthSnapsToBeatsFromThePressedPoint() {
        let bounds = range(0, 10)
        // 120 BPM, 30 frames per beat.
        var pick = RangeSelection(clip: UUID(), bounds: bounds, period: 30, at: time(2.3))
        pick.drag(from: time(2.3), to: time(4.7), snap: .pair)
        XCTAssertEqual(pick.beats, 4)
        XCTAssertEqual(pick.range, range(2.3, 4.3))
        pick.drag(from: time(2.3), to: time(4.7), snap: .beat)
        XCTAssertEqual(pick.beats, 5)
        // Dragging to the left keeps the end.
        pick.drag(from: time(4.7), to: time(2.3), snap: .pair)
        XCTAssertEqual(pick.range, range(2.7, 4.7))
        // Moving first does not lose the length that was dragged.
        pick.move(startingAt: time(20))
        XCTAssertEqual(pick.range, range(8, 10))
        pick.setSnap(.free)
        XCTAssertEqual(pick.range, range(7.6, 10))
        XCTAssertEqual(pick.length, .free(MediaTime(time(2.4))))
        // Near the end only the beats that fit are taken. Below that it stays at its real length.
        pick.drag(from: time(8.4), to: time(10), snap: .pair)
        XCTAssertEqual(pick.beats, 2)
        pick.drag(from: time(9.5), to: time(10), snap: .pair)
        XCTAssertTrue(pick.isShort)
        XCTAssertEqual(pick.range, range(9.5, 10))

        var plain = RangeSelection(clip: UUID(), bounds: bounds, period: nil, at: .zero)
        plain.drag(from: time(1), to: time(2.2), snap: .pair)
        XCTAssertEqual(plain.length, .seconds(MediaTime(time(1.2))))
        XCTAssertFalse(plain.isShort)
    }
}
