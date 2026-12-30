import CoreMedia
import XCTest
@testable import Tempo

/// Dividing a film in the middle of editing and putting films together, without media files.
final class DividingTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_760_000_000)

    private func seconds(_ from: Double, _ to: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600))
    }

    /// Clips of ten seconds an hour apart, three to a chapter, with everything kept but the last clip of each.
    private func film(_ chapters: Int, folder: Project.Folder = .init(name: "a")) throws -> Project {
        var project = Project()
        project.folders = [folder]
        project.zone = 0
        project.merge((0..<chapters * 3).map { index in
            var file = MediaFile(url: URL(fileURLWithPath: "/m/\(index).mov"), location: .init(folder: folder.id, path: "\(index).mov"), fileSize: Int64(index + 1))
            file.captured = noon.addingTimeInterval(Double(index) * 3600)
            return file
        })
        for index in project.sources.indices { project.sources[index].playable = [MediaRange(seconds(0, 10))] }
        project.adopt((0..<chapters).map { .init(title: "\($0 + 1)", start: noon.addingTimeInterval(Double($0) * 3 * 3600)) })
        for index in project.segments.indices { project.mark(project.segments[index].id, as: index % 3 == 2 ? .maybe : .keep) }
        try project.validate()
        return project
    }

    private func looks(_ project: Project) -> [String] {
        project.shots.map { shot in
            "\(project.chapters[project.chapterIndex(shot.chapter)!].title ?? "-") \(shot.source!.name) \(shot.trim.sourceRange.start.seconds) \(shot.frames)"
        }
    }

    /// Without the order of review, which starts again behind the first film's.
    private func parts(_ project: Project) -> [Project.Segment] {
        project.segments.map { part in
            var part = part
            part.reviewed = nil
            return part
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func testAFilmComesApartAndTogetherAgain() throws {
        var project = try film(3)
        project.group([project.chapterOrder[1], project.chapterOrder[2]])
        project.musicGroups[0].tracks = [.init(name: "s.mp3", file: "s.mp3", duration: 60_000)]
        project.musicGroups[0].rhythm = Rhythm()
        project.musicGroups[0].rhythm?.bpm = 97
        let split = try project.split(project.segments[2].id, at: CMTime(value: 4, timescale: 1))
        project.segments[3].note = "x"
        project.segments[0].title = "t"
        project.cards[0].transition = .init(kind: .black)
        let last = project.cards.firstIndex { $0.id == project.chapters[2].cards[0] }!
        project.cards[last].transition = .init(kind: .dissolve)
        try project.validate()

        let gone = Set([project.chapterOrder[2]])
        let first = project.part(Set(project.chapterOrder).subtracting(gone), withUndated: true), second = project.part(gone, withUndated: false)
        try first.validate()
        try second.validate()
        XCTAssertEqual(first.sources.count, 6)
        XCTAssertEqual(second.sources.count, 3)
        XCTAssertEqual(second.folders[0].only, ["6.mov", "7.mov", "8.mov"])
        XCTAssertTrue(first.segments.contains { $0.id == split })
        XCTAssertEqual(looks(first) + looks(second), looks(project))
        XCTAssertEqual(first.musicGroups.count, 1)
        XCTAssertEqual(second.musicGroups[0].tracks[0].file, "s.mp3")
        XCTAssertNil(second.shots.first.flatMap { shot in second.cards.first { $0.id == shot.card }?.transition })
        XCTAssertEqual(first.cards[0].transition?.kind, .black)

        let joined = JoinedProject(first, second, names: ("a", "b"), music: ["s.mp3"])
        try joined.project.validate()
        XCTAssertEqual(looks(joined.project), looks(project))
        XCTAssertEqual(Set(joined.project.sources.map(\.id)), Set(project.sources.map(\.id)))
        XCTAssertEqual(parts(joined.project), parts(project))
        XCTAssertEqual(joined.project.musicGroups.count, 2)
        XCTAssertEqual(joined.music, ["s.mp3": "s 2.mp3"])
        XCTAssertEqual(joined.project.folders.count, 1)
        XCTAssertEqual(joined.project.folders[0].only?.count, 9)
        XCTAssertTrue(joined.notes.isEmpty)
    }

    @MainActor func testMatchingNamesSizesAndTimesInUnconfirmedFoldersRemainSeparate() throws {
        // Two cards from different cameras, both labelled DCIM, without bookmarks on this Mac.
        var first = try film(1, folder: .init(name: "DCIM"))
        var second = try film(1, folder: .init(name: "DCIM"))
        first.sources[0].info = .init(camera: "A")
        second.sources[0].info = .init(camera: "B")
        first.segments[0].note = "one"
        second.segments[0].note = "two"
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectStore(bookmarks: Bookmarks(defaults: defaults))
        let places = store.places(of: second, in: first)
        XCTAssertTrue(places.isEmpty)
        let joined = JoinedProject(first, second, names: ("a", "b"), places: places)
        let project = joined.project
        try project.validate()
        XCTAssertEqual(project.folders.count, 2)
        XCTAssertEqual(project.sources.count, 6)
        XCTAssertEqual(project.shots.map(\.source?.id), (first.shots + second.shots).map(\.source?.id))
        XCTAssertEqual(Set(project.segments.compactMap(\.note)), ["one", "two"])
        XCTAssertTrue(joined.notes.isEmpty)
    }

    func testTwoReviewsOfTheSameFootage() throws {
        // Two folders on this Mac that are the same place, reviewed on their own.
        var first = try film(1), second = try film(1)
        let shared = first.sources[0].id
        first.mark(first.segments[1].id, as: .reject)
        first.segments[0].note = "one"
        second.segments[0].note = "two"
        first.segments[0].tags = ["a"]
        second.segments[0].tags = ["b", "a"]
        second.cards[0].start = MediaTime(CMTime(value: 5, timescale: 1))
        second.portrait = .init(fill: .crop)
        let joined = JoinedProject(first, second, names: ("a", "b"), places: [second.folders[0].id: .init(folder: first.folders[0].id)])
        let project = joined.project
        try project.validate()
        XCTAssertEqual(project.sources.count, 3)
        XCTAssertEqual(project.segments.map(\.mark), [.keep, .keep, .maybe])
        XCTAssertEqual(project.segments[0].note, "one\ntwo")
        XCTAssertEqual(project.segments[0].tags, ["a", "b"])
        XCTAssertEqual(project.cards.count, 3)
        XCTAssertEqual(project.cards.filter { $0.segment == project.segments.first { $0.source == shared }?.id }.count, 2)
        XCTAssertEqual(project.cards.map(\.portrait?.fill), [nil, .crop, .crop])
        XCTAssertEqual(looks(project).map { $0.dropFirst(2) }, (looks(first) + looks(second)).map { $0.dropFirst(2) })
        XCTAssertEqual(joined.notes.count, 1)

        // One of the two cards goes. The clip stays kept until the other goes too.
        var edited = project
        let twice = project.cards.filter { $0.segment == project.segments[0].id }.map(\.id)
        edited.takeOff([twice[0]], as: .reject)
        try edited.validate()
        XCTAssertEqual(edited.segments[0].mark, .keep)
        edited.takeOff([twice[1]], as: .reject)
        try edited.validate()
        XCTAssertEqual(edited.segments[0].mark, .reject)
    }

    func testBothWaysOfSplittingStay() throws {
        var first = try film(1), second = first
        // Cut at 4 with the shot behind it, and at 7 with the shot in front.
        first.cards[0].start = MediaTime(CMTime(value: 5, timescale: 1))
        first.cards[0].length = .seconds(MediaTime(CMTime(value: 4, timescale: 1)))
        let early = first.segments[0].id
        try first.split(early, at: CMTime(value: 4, timescale: 1))
        first.mark(early, as: .reject)
        second.cards[0].start = MediaTime(.zero)
        second.cards[0].length = .seconds(MediaTime(CMTime(value: 2, timescale: 1)))
        try second.split(early, at: CMTime(value: 3, timescale: 1))
        try second.split(second.segments[1].id, at: CMTime(value: 7, timescale: 1))
        let project = JoinedProject(first, second, names: ("a", "b")).project
        try project.validate()
        let source = project.sources[0].id, parts = project.segments.filter { $0.source == source }
        // The line at 7 would cut through the first film's shot.
        XCTAssertEqual(parts.map { $0.range!.end.time.seconds }, [3, 4, 10])
        XCTAssertEqual(parts.map(\.mark), [.keep, .reject, .keep])
        XCTAssertEqual(looks(project).filter { $0.contains(" 0.mov") }.map { $0.suffix(7) }, ["5.0 240", "0.0 120"])
        XCTAssertEqual(Set(project.segments.map(\.id)).count, project.segments.count)
    }

    func testADayCanBeCutOutOfOneChapter() throws {
        var project = try film(1)
        project.chapters[0].start = nil
        project.cutChapter(at: noon.addingTimeInterval(1800), title: "later")
        try project.validate()
        XCTAssertEqual(project.chapters.map(\.cards.count), [1, 1])
        XCTAssertEqual(project.chapterIndex(at: noon.addingTimeInterval(3600)), 1)
        let part = project.part([project.chapterOrder[1]], withUndated: false)
        try part.validate()
        XCTAssertEqual(part.sources.map(\.name), ["1.mov", "2.mov"])
    }

    @MainActor func testNewProjectsAppearTogetherOrNotAtAll() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = root.appending(path: "song.mp3")
        try Data("music".utf8).write(to: song)
        let project = try film(1), disk: @Sendable (URL) -> ProjectDisk = { ProjectDisk(package: $0, support: root.appending(path: "support")) }
        let made = try await NewProjects.write([.init(name: "a/b", project: project, music: [(song, "s 2.mp3")]), .init(name: "a-b", project: project)], to: root, makeDisk: disk)
        XCTAssertEqual(made.map(\.lastPathComponent), ["a-b.tempo", "a-b 2.tempo"])
        XCTAssertEqual(try Data(contentsOf: made[0].appending(path: "Music/s 2.mp3")), Data("music".utf8))
        guard case .project(let read) = try await disk(made[1]).load() else { return XCTFail() }
        XCTAssertEqual(read, project)

        var broken = project
        broken.cards = []
        do {
            _ = try await NewProjects.write([.init(name: "c", project: project), .init(name: "d", project: broken)], to: root, makeDisk: disk)
            XCTFail()
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "c.tempo").path))
    }
}
