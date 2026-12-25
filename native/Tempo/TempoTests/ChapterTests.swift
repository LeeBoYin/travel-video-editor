import CoreMedia
import XCTest
@testable import Tempo

/// Chapters, music groups, recordings and suggestions, all without media files.
final class ChapterTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_760_000_000)

    /// Kept clips of ten seconds, one minute apart.
    private func project(_ count: Int) -> Project {
        var project = Project.withTestFolder
        project.zone = 0
        project.merge((0..<count).map { index in
            var file = MediaFile(url: URL(fileURLWithPath: "/m/\(index).mov"), relativePath: "\(index).mov", fileSize: Int64(index + 1))
            file.captured = noon.addingTimeInterval(Double(index) * 60)
            return file
        })
        for index in project.sources.indices {
            project.sources[index].playable = [MediaRange(CMTimeRange(start: .zero, duration: CMTime(value: 10, timescale: 1)))]
            project.mark(project.segments[index].id, as: .keep)
        }
        return project
    }

    private func names(_ project: Project) -> [String] {
        project.orderedChapters.map { chapter in
            "\(chapter.title ?? "-"):" + chapter.cards.compactMap { card in
                let segment = project.cards.first { $0.id == card }?.segment
                let source = project.segments.first { $0.id == segment }?.source
                return project.sources.first { $0.id == source }?.name.first.map(String.init)
            }.joined()
        }
    }

    /// Three chapters of two shots, with the last two under one song of 120 BPM.
    private func grouped() throws -> (Project, [UUID], UUID) {
        var project = project(6)
        project.chapters[0].title = "A"
        let cards = project.shots.map(\.card)
        let b = try XCTUnwrap(project.splitChapter(before: cards[2], title: "B")), c = try XCTUnwrap(project.splitChapter(before: cards[4], title: "C"))
        let group = try XCTUnwrap(project.group([b, c]))
        project = project.aligning(group) { $0.rhythm = Rhythm(bpm: 120) }
        return (project, [project.chapters[0].id, b, c], group)
    }

    func testSplittingJoiningAndRemovingChaptersKeepsEveryShot() throws {
        var project = project(4)
        let cards = project.shots.map(\.card)
        XCTAssertFalse(project.showsChapters)
        XCTAssertNil(project.splitChapter(before: cards[0], title: "x"))
        let later = try XCTUnwrap(project.splitChapter(before: cards[2], title: "B"))
        XCTAssertEqual(names(project), ["-:01", "B:23"])
        XCTAssertEqual(project.shots.map(\.card), cards)
        project.removeChapter(project.chapterOrder[0])
        XCTAssertEqual(names(project), ["B:0123"])
        project.removeChapter(later)
        XCTAssertEqual(project.chapters.count, 1)
        XCTAssertNoThrow(try project.validate())
    }

    func testAShotKeptLaterGoesToTheChapterItWasFilmedIn() throws {
        var project = project(4)
        let last = project.segments[3].id
        project.mark(last, as: .unreviewed)
        project.chapters[0].start = noon
        _ = try XCTUnwrap(project.splitChapter(before: project.shots[1].card, title: "B"))
        let end = project.addChapter("End")
        project.mark(last, as: .keep)
        XCTAssertEqual(names(project), ["-:0", "B:123", "End:"])
        project.mark(last, as: .unreviewed)
        project.mark(last, as: .keep, in: end)
        XCTAssertEqual(names(project), ["-:0", "B:12", "End:3"])
        XCTAssertNoThrow(try project.validate())
    }

    func testMovingAChapterOutOfItsMusicKeepsLengthsAndWaitsForAligning() throws {
        var (project, chapters, group) = try grouped()
        XCTAssertEqual(project.musicGroups[0].chapters, [chapters[1], chapters[2]])
        // Ten beats at 120 BPM are the five seconds of a slot; without music the slot is five seconds as well.
        XCTAssertEqual(project.shots.map(\.group), [nil, nil, group, group, group, group])
        let card = project.shots[2].card
        var framing = try XCTUnwrap(Framing(card, in: project))
        XCTAssertTrue(framing.setBeats(4))
        project.apply(framing)
        let frames = project.shots.map(\.frames)
        XCTAssertEqual(frames[2], 120)

        project.moveChapters([chapters[1]], to: .before(chapters[0]))
        XCTAssertEqual(names(project), ["B:23", "A:01", "C:45"])
        XCTAssertEqual(project.shots[0].frames, 120)
        XCTAssertNil(project.shots[0].group)

        project.moveChapters([chapters[1]], to: .endOf(group: group))
        XCTAssertEqual(names(project), ["A:01", "C:45", "B:23"])
        XCTAssertEqual(project.shots[4].frames, 120)
        XCTAssertNoThrow(try project.validate())

        project.ungroup(group)
        XCTAssertTrue(project.musicGroups.isEmpty)
        XCTAssertEqual(names(project), ["A:01", "C:45", "B:23"])
        XCTAssertNoThrow(try project.validate())
    }

    func testGroupsHoldNeighboursOnlyAndSplitAroundANewSong() throws {
        var (project, chapters, group) = try grouped()
        XCTAssertNil(project.group([chapters[0], chapters[2]]))
        let other = project.addChapter("D", at: .endOf(group: group))
        XCTAssertEqual(project.musicGroups[0].chapters.count, 3)
        // The middle one gets its own music. Both ends keep what they had.
        let middle = try XCTUnwrap(project.group([chapters[2]]))
        XCTAssertEqual(project.musicGroups.count, 3)
        XCTAssertEqual(project.chapterOrder, [chapters[0], chapters[1], chapters[2], other])
        XCTAssertEqual(project.musicGroups.first { $0.id == middle }?.rhythm, nil)
        XCTAssertEqual(project.musicGroups.filter { $0.rhythm?.bpm == 120 }.count, 2)
        XCTAssertNoThrow(try project.validate())

        project.moveGroup(middle, before: .chapter(chapters[0]))
        XCTAssertEqual(project.chapterOrder.first, chapters[2])
        XCTAssertNoThrow(try project.validate())
    }

    func testRemovingAFolderTakesItsShotsAndNothingElse() throws {
        var project = project(3)
        let other = Project.Folder(name: "other")
        project.folders.append(other)
        var file = MediaFile(url: URL(fileURLWithPath: "/o/x.mov"), location: .init(folder: other.id, path: "x.mov"), fileSize: 9)
        file.captured = noon
        project.merge(project.sources.map { MediaFile(url: URL(fileURLWithPath: "/m/" + $0.path), location: $0.location, fileSize: $0.fileSize) } + [file])
        project.mark(project.segments[3].id, as: .keep)
        project.insert([.init(color: "000000")], before: nil)
        project.remove(folder: testFolder.id)
        XCTAssertEqual(project.sources.map(\.path), ["x.mov"])
        XCTAssertEqual(project.cards.count, 2)
        XCTAssertNoThrow(try project.validate())
    }

    // MARK: Music

    private func track(_ seconds: Int) -> Project.Track {
        var track = Project.Track(name: "\(seconds)")
        track.duration = seconds * 1000
        return track
    }

    func testAListOverlapsAndALoopRepeatsWholeBars() throws {
        var group = Project.MusicGroup(chapters: [])
        group.tracks = [track(20), track(30)]
        group.rhythm = Rhythm(bpm: 120)
        XCTAssertNil(group.pace)
        XCTAssertEqual(group.musicLength, 47_000)
        let list = group.songs(for: 60_000)
        XCTAssertEqual(list.map(\.start), [0, 17_000])
        XCTAssertEqual(list.map(\.fadeOut), [3000, 0])
        XCTAssertEqual(list[1].fadeIn, 3000)
        // Pictures that end first fade the song out.
        XCTAssertEqual(group.songs(for: 10_000).map(\.end), [10_000])
        XCTAssertEqual(group.songs(for: 10_000)[0].fadeOut, Song.usualFade)

        group.tracks = [track(21)]
        group.loops = true
        XCTAssertNil(group.musicLength)
        let loop = group.songs(for: 50_000)
        // Bars last two seconds, and phrases of four are kept whole: 16 of the 21 seconds repeat.
        XCTAssertEqual(loop.map(\.start).map { ($0 + 20) / 1000 }, [0, 16, 32, 48])
        XCTAssertEqual(loop.last?.end, 50_000)
    }

    func testExtraBarsMakeASongLongerAndKeepItsEnding() throws {
        var song = track(40)
        let rhythm = Rhythm(bpm: 120)
        let bars = try XCTUnwrap(rhythm.bars(4, near: 19_000, in: song.used))
        XCTAssertEqual(bars.count, 8000)
        XCTAssertEqual(bars.lowerBound % 2000, 0)
        song.extra = .init(from: bars.lowerBound, to: bars.upperBound, times: 2)
        XCTAssertEqual(song.playedLength, 56_000)
        XCTAssertEqual(song.passes.last?.upperBound, 40_000)
    }

    func testOriginalSoundLowersTheMusicOnceForNeighbours() throws {
        var project = project(3)
        project.cards[0].sound = .originalOnly
        project.cards[0].muted = true
        project.cards[1].sound = .originalOnly
        project.cards[2].sound = .breathe
        let plan = project.soundPlan(for: project.shots)
        XCTAssertEqual(plan.ducks.map(\.level), [0, 0.15])
        XCTAssertEqual(plan.ducks[0].range, 0..<10_000)
        // Muted stays muted, only breathing raises the original.
        XCTAssertEqual(plan.gains, [0: 0, 1: 0.3, 2: 1])
        XCTAssertEqual(Duck.level(plan.ducks, at: 5000), 0)
    }

    // MARK: Brief

    func testFeelingSetsOnlyTheLengthOfNewShots() throws {
        var project = project(2)
        project.mark(project.segments[1].id, as: .unreviewed)
        let before = project.shots
        project.brief = .init(length: .three, feelings: [.driven])
        XCTAssertEqual(project.shots, before)
        project.mark(project.segments[1].id, as: .keep)
        XCTAssertEqual(project.shots.map(\.frames), [300, 210])
        XCTAssertEqual(project.brief?.target, 180...180)
        project.brief?.toggle(.calm)
        XCTAssertNil(project.brief?.slot)
        project.brief?.toggle(.warm)
        XCTAssertEqual(project.brief?.feelings, [.calm, .warm])
        XCTAssertEqual(try Project(data: project.encoded()), project)
    }

    // MARK: Recordings

    func testReadsGPXAndTCX() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpx = folder.appending(path: "a.gpx"), tcx = folder.appending(path: "a.tcx"), bad = folder.appending(path: "a.fit")
        try Data("""
        <?xml version="1.0"?><gpx xmlns="http://www.topografix.com/GPX/1/1"><trk><type>hiking</type><trkseg>
        <trkpt lat="43.0" lon="142.0"><ele>1000</ele><time>2026-10-01T00:00:00Z</time></trkpt>
        <trkpt lat="43.01" lon="142.0"><ele>1100</ele><time>2026-10-01T00:05:00Z</time></trkpt></trkseg></trk></gpx>
        """.utf8).write(to: gpx)
        try Data("""
        <?xml version="1.0"?><TrainingCenterDatabase><Activities><Activity Sport="Biking"><Lap><Track>
        <Trackpoint><Time>2026-10-01T00:00:00Z</Time><Position><LatitudeDegrees>43.0</LatitudeDegrees><LongitudeDegrees>142.0</LongitudeDegrees></Position><AltitudeMeters>10</AltitudeMeters><DistanceMeters>0</DistanceMeters><HeartRateBpm><Value>100</Value></HeartRateBpm></Trackpoint>
        <Trackpoint><Time>2026-10-01T00:01:00Z</Time><AltitudeMeters>20</AltitudeMeters><DistanceMeters>600</DistanceMeters><HeartRateBpm><Value>120</Value></HeartRateBpm></Trackpoint>
        </Track></Lap></Activity></Activities></TrainingCenterDatabase>
        """.utf8).write(to: tcx)
        try Data([14, 32, 0, 0, 255, 255, 255, 255, 46, 70, 73, 84, 0, 0, 1, 2, 3]).write(to: bad)

        let hike = try ActivityFile.read(gpx)
        XCTAssertEqual(hike.sport, "hiking")
        let middle = try XCTUnwrap(hike.point(at: hike.start + 150))
        XCTAssertEqual(try XCTUnwrap(middle.altitude), 1050, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(middle.distance), 555, accuracy: 5)
        XCTAssertNil(hike.point(at: hike.end + 1))
        let ride = try ActivityFile.read(tcx)
        XCTAssertEqual(ride.sport, "cycling")
        XCTAssertEqual(ride.point(at: ride.start + 30)?.distance, 300)
        XCTAssertEqual(ride.point(at: ride.start + 30)?.heartRate, 110)
        XCTAssertThrowsError(try ActivityFile.read(bad))
    }

    // MARK: Suggestions

    func testChaptersFollowTheClimbAndTheNextDay() throws {
        var project = Project.withTestFolder
        project.zone = 0
        // Up for two hours, half an hour on top, down for one and a half. Four clips the next morning.
        let start = Date(timeIntervalSince1970: 1_760_054_400), top = 7200.0
        let minutes: [Double] = [-20, -15, -10, 10, 40, 80, 122, 130, 140, 170, 190, 210]
        let times = minutes.map { start.addingTimeInterval($0 * 60) } + (0..<4).map { start.addingTimeInterval(86_400 + Double($0) * 300) }
        project.merge(times.enumerated().map { index, time in
            var file = MediaFile(url: URL(fileURLWithPath: "/m/\(index).mov"), relativePath: "\(index).mov", fileSize: Int64(index + 1))
            file.captured = time
            return file
        })
        let points = stride(from: 0.0, through: 14_400, by: 60).map { second -> ActivityTrack.Point in
            let part = second < top ? second / top : second < top + 1800 ? 1 : 1 - (second - top - 1800) / 5400
            return .init(time: start.timeIntervalSince1970 + second, latitude: 43 + part * 0.05, longitude: 142, altitude: 1000 + part * 900)
        }
        let activity = Project.Activity(name: "a.fit", sport: "hiking", start: start, end: start.addingTimeInterval(14_400))
        project.activities = [activity]
        let track = try XCTUnwrap(ActivityTrack(sport: "hiking", points: points))
        let chapters = ChapterSuggestion.chapters(for: project, tracks: [activity.id: track])
        XCTAssertEqual(chapters.map { $0.title ?? "" }.map { $0.split(separator: " · ").last.map(String.init) ?? "" }.prefix(4),
                       ["出發前", "上山", "山頂", "下山"])
        XCTAssertEqual(chapters.count, 5)
        XCTAssertTrue(project.chaptersAreUntouched)
        project.adopt(chapters)
        XCTAssertEqual(project.chapterIndex(at: times[7]), 2)
        XCTAssertNoThrow(try project.validate())
        project.renameChapter(project.chapterOrder[0], to: "登山口")
        XCTAssertFalse(project.chaptersAreUntouched)
    }

    func testACameraWithLocalTimeIsMovedToTheTripsZone() {
        var project = Project.withTestFolder
        func file(_ name: String, _ camera: String, zone: Int?, local: Bool?) -> MediaFile {
            var file = MediaFile(url: URL(fileURLWithPath: "/m/" + name), relativePath: name, fileSize: 1)
            file.captured = noon
            file.info = .init(camera: camera, zone: zone, localClock: local)
            return file
        }
        project.merge([file("a.mov", "Phone", zone: 32_400, local: nil), file("b.mov", "Action", zone: nil, local: true)])
        project.settleClocks()
        XCTAssertEqual(project.zoneOffset, 32_400)
        XCTAssertEqual(project.sources.map(\.shift), [nil, -32_400])
        project.shift(project.camera(of: project.sources[1]), by: 0)
        XCTAssertEqual(project.sources[1].time, noon)
        project.settleClocks()
        XCTAssertEqual(project.sources[1].time, noon)
    }

    // MARK: Layout

    func testChaptersStartNewRowsAndCardsDropBetweenThem() {
        let ids = [UUID(), UUID(), UUID()]
        let layout = BoardLayout(chapters: [
            .init(id: ids[0], widths: [100, 100, 100]), .init(id: ids[1], widths: []), .init(id: ids[2], widths: [100])
        ], titled: true, cardHeight: 60, width: 260)
        XCTAssertEqual(layout.rows.map(\.count), [2, 1, 1])
        XCTAssertEqual(layout.frames.count, 4)
        XCTAssertNotNil(layout.blocks[1].empty)
        let first = layout.frames[3]
        let place = layout.insertion(at: CGPoint(x: first.minX + 2, y: first.midY))
        XCTAssertEqual(place.index, 3)
        XCTAssertEqual(place.chapter, ids[2])
        XCTAssertEqual(place.isLast, false)
        let empty = try? XCTUnwrap(layout.blocks[1].empty)
        XCTAssertEqual(empty.flatMap { layout.insertion(at: CGPoint(x: $0.midX, y: $0.midY)) }?.chapter, ids[1])
    }
}
