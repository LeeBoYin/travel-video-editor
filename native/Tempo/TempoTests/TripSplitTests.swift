import XCTest
@testable import Tempo

/// Dividing days into films and outings into parts, on made-up walks.
final class TripSplitTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_760_054_400)

    private func project(days: [(day: Int, clips: Int, latitude: Double)]) -> Project {
        var project = Project.withTestFolder
        project.zone = 0
        var number = 0
        project.merge(days.flatMap { day in
            (0..<day.clips).map { index in
                number += 1
                var file = MediaFile(url: URL(fileURLWithPath: "/m/\(number).mov"), relativePath: "\(number).mov", fileSize: Int64(number))
                file.captured = start.addingTimeInterval(Double(day.day) * 86_400 + Double(index) * 120)
                file.info = .init(place: .init(latitude: day.latitude, longitude: 10))
                return file
            }
        })
        return project
    }

    func testDaysNearEachOtherBecomeOneFilm() {
        // Two days in one place, a stray, a near day after a gap, and one far away.
        var split = TripSplit(project(days: [(0, 20, 45), (1, 20, 45.01), (4, 3, 45), (6, 20, 45), (7, 20, 47)]), tracks: [:])
        XCTAssertEqual(split.groups.map(\.count), [2, 1, 1])
        XCTAssertEqual(split.strays.map(\.sources.count), [3])
        split.joinToPrevious(split.groups[2])
        XCTAssertEqual(split.groups.map(\.count), [2, 2])
        split.cut(split.groups[0])
        XCTAssertEqual(split.groups.map(\.count), [1, 1, 2])
        split.keep(split.strays[0])
        XCTAssertEqual(split.groups.map(\.count), [1, 1, 1, 2])
        XCTAssertTrue(split.strays.isEmpty)
    }

    func testAFewClipsAreStillAFilm() {
        XCTAssertEqual(TripSplit(project(days: [(0, 3, 45)]), tracks: [:]).groups.count, 1)
    }

    func testEveryTopAfterTheHighestIsStillATop() throws {
        // Up to 2,000 m, down to 1,800, up to 1,950, down. Half an hour on each top.
        let corners: [(minute: Double, height: Double)] = [(0, 1000), (120, 2000), (150, 2000), (190, 1800), (230, 1950), (260, 1950), (380, 1000)]
        let points = stride(from: 0.0, through: 380, by: 1).map { minute -> ActivityTrack.Point in
            let next = max(1, corners.firstIndex { $0.minute >= minute }!), a = corners[next - 1], b = corners[next]
            let height = a.height + (b.height - a.height) * (minute - a.minute) / (b.minute - a.minute)
            // Moves only while the height changes.
            let moved = corners[1..<next].enumerated().reduce(0.0) { $0 + ($1.element.height == corners[$1.offset].height ? 0 : $1.element.minute - corners[$1.offset].minute) }
                + (a.height == b.height ? 0 : minute - a.minute)
            return .init(time: start.timeIntervalSince1970 + minute * 60, latitude: 45 + moved * 0.0005, longitude: 10, altitude: height)
        }
        let track = try XCTUnwrap(ActivityTrack(sport: "hiking", points: points))
        let outing = try XCTUnwrap(ChapterSuggestion.Outing(track, filmed: []) { _ in "" })
        XCTAssertEqual(outing.stretches.map { String($0.name.prefix(3)) }, ["往山頂", "山頂 ", "往山頂", "山頂 ", "下山"])
        func name(_ minute: Double) -> String { outing.part(at: track.start + minute * 60).1 }
        XCTAssertEqual(name(135), "山頂 2,000m")
        XCTAssertEqual(name(245), "山頂 1,950m")
        XCTAssertEqual(name(-2), "往山頂 2,000m")
        XCTAssertEqual(name(-20), "出發前")
        XCTAssertEqual(name(400), "下山後")
    }
}
