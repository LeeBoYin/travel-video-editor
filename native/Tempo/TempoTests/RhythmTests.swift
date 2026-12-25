import CoreMedia
import XCTest
@testable import Tempo

final class RhythmTests: XCTestCase {
    /// One kept card per duration in seconds.
    private func board(_ seconds: [Double], rhythm: Rhythm? = nil) -> Project {
        var project = Project.withTestFolder
        project.merge(seconds.indices.map { MediaFile(url: URL(filePath: "/\($0).mov"), relativePath: "\($0).mov", fileSize: 1) })
        for (index, length) in seconds.enumerated() {
            project.sources[index].playable = [MediaRange(CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 600)))]
            project.mark(project.segments[index].id, as: .keep)
        }
        if rhythm != nil { project.setMusic(nil, rhythm: rhythm) }
        return project
    }

    private func boundaries(_ project: Project) -> [Int64] {
        project.shots.reduce(into: []) { $0.append(($0.last ?? 0) + $1.frames) }
    }

    func testAutomaticSlotMatchesSpec() {
        for (bpm, beats) in [(60.0, 4), (72, 8), (96, 8), (107, 8), (120, 8), (144, 12), (168, 16)] {
            XCTAssertEqual(Rhythm.automaticSlot(bpm: bpm), beats, "\(bpm)")
        }
    }

    func testAutomaticLengthFollowsAvailableSource() {
        let project = board([12, 3.2, 2.3, 1.8, 1.1, 0.8, 0.3], rhythm: Rhythm(bpm: 120))
        XCTAssertEqual(project.shots.map(\.status),
                       [.aligned(beats: 8), .aligned(beats: 4), .aligned(beats: 4), .aligned(beats: 2),
                        .aligned(beats: 2), .short, .short])
        XCTAssertEqual(project.shots.map(\.frames), [240, 120, 120, 60, 60, 48, 18])
        XCTAssertEqual(board([0.8], rhythm: Rhythm(bpm: 160)).shots.map(\.status), [.aligned(beats: 2)])
        XCTAssertEqual(board([12, 3]).shots.map(\.frames), [300, 180])
    }

    func testCutsDoNotAccumulateRounding() {
        // 107 BPM: eight beats are 269.158… frames.
        let project = board(Array(repeating: 12, count: 40), rhythm: Rhythm(bpm: 107))
        let expected = (1...40).map { Int64((Double($0) * 8 * 3600 / 107).rounded()) }
        XCTAssertEqual(boundaries(project), expected)
    }

    func testCutsFollowDriftingBeatsAndPickup() throws {
        // Slows down from 500 to 600 ms. One pickup beat before the first bar.
        var time = 100, beats: [Int] = []
        for index in 0..<200 {
            beats.append(time)
            time += 500 + index / 2
        }
        let detected = Rhythm.Detected(bpm: 110, beats: beats, downbeat: 1, fourFour: true)
        let project = board([12, 12, 12], rhythm: Rhythm(detected: detected, slotBeats: 8))
        XCTAssertEqual(boundaries(project), [9, 17, 25].map { Int64((Double(beats[$0]) * 0.06).rounded()) })

        let normal = BeatGrid(Rhythm(detected: detected)), doubled = BeatGrid(Rhythm(detected: detected, density: 1))
        let start = doubled.beat(at: normal.position(ofBeat: 8))
        XCTAssertEqual(start, start.rounded(), accuracy: 1e-6)
        XCTAssertEqual(doubled.position(ofBeat: start + 2), normal.position(ofBeat: 9), accuracy: 1e-6)
        for beat in [-3.0, 0, 4.25, 77, 500] {
            let grid = BeatGrid(Rhythm(detected: detected))
            XCTAssertEqual(grid.beat(at: grid.position(ofBeat: beat)), beat, accuracy: 1e-6)
        }
    }

    func testOpeningNearABarLineIsNotASliver() {
        for offset in stride(from: 0, to: 2000, by: 50) {
            var project = board([12, 12], rhythm: Rhythm(bpm: 120, offset: offset))
            project.cards[0].length = .beats(2)
            project.cards[0].start = MediaTime(.zero)
            XCTAssertGreaterThanOrEqual(project.shots[0].frames, 30, "\(offset)")
            XCTAssertLessThanOrEqual(project.shots[0].frames, 90, "\(offset)")
            XCTAssertEqual(project.shots[1].frames, 240, "\(offset)")
        }
        // Beat 1 at 1.5 s and 80 BPM: two beats already end on it, eight end on a later bar.
        var opening = board([12, 12], rhythm: Rhythm(bpm: 80, offset: 1500))
        XCTAssertEqual(boundaries(opening), [450, 810])
        opening.cards[0].length = .beats(2)
        XCTAssertEqual(boundaries(opening), [90, 450])
    }

    func testChangingSongKeepsFreeAndCentersChosenLengths() throws {
        var project = board([12, 12, 12, 0.8, 12])
        project.cards[0].start = MediaTime(CMTime(value: 1, timescale: 1))
        project.cards[0].length = .free(MediaTime(CMTime(value: 27, timescale: 10)))
        project.cards[1].start = MediaTime(CMTime(value: 4, timescale: 1))
        project.cards[1].length = .seconds(MediaTime(CMTime(value: 18, timescale: 10)))
        project.cards[2].start = MediaTime(.zero)
        project.cards[2].length = .seconds(MediaTime(CMTime(value: 4, timescale: 1)))
        project.cards[3].start = MediaTime(.zero)
        project.cards[3].length = .seconds(MediaTime(CMTime(value: 8, timescale: 10)))

        let first = project.changingMusic(to: .init(name: "a"), rhythm: Rhythm(bpm: 120))
        XCTAssertNoThrow(try first.validate())
        XCTAssertEqual(first.shots.map(\.status),
                       [.free, .aligned(beats: 4), .aligned(beats: 8), .short, .aligned(beats: 8)])
        XCTAssertEqual(first.shots.map(\.frames), [162, 120, 240, 48, 240])
        XCTAssertEqual(first.shots[1].trim.startFrame, 234) // 1.8 s grew to 2 s around the same center.

        let second = first.changingMusic(to: .init(name: "b"), rhythm: Rhythm(bpm: 90))
        XCTAssertEqual(second.shots[0].trim, first.shots[0].trim)
        XCTAssertEqual(second.cards[2].length, .beats(6))
        XCTAssertNil(second.cards[4].length)
        // Changing nothing changes nothing.
        XCTAssertEqual(second.changingMusic(to: second.song, rhythm: second.rhythm), second)

        let silent = second.changingMusic(to: nil, rhythm: second.rhythm)
        XCTAssertEqual(silent.shots.map(\.trim), second.shots.map(\.trim))
        XCTAssertEqual(try Project(data: silent.encoded()), silent)
        let unaligned = second.changingMusic(to: nil, rhythm: nil)
        XCTAssertTrue(unaligned.musicGroups.isEmpty)
        XCTAssertEqual(unaligned.shots[2].frames, second.shots[2].frames)
    }

    func testDetectionCleansBeatsAndFindsFirstBar() throws {
        let beats = [4, 420, 920, 1420, 1420, 1920, 2420, 2920, 3420, 3920, 4420].map { CMTime(value: $0, timescale: 1000) }
        let bars = [420, 2420, 4420].map { CMTime(value: $0, timescale: 1000) }
        let detected = try BeatAnalyzer.detected(beats: beats, bars: bars, bpm: 120)
        XCTAssertEqual(detected.beats.count, 10)
        XCTAssertEqual(detected.downbeat, 1)
        XCTAssertTrue(detected.fourFour)
        XCTAssertThrowsError(try BeatAnalyzer.detected(beats: [], bars: [], bpm: nil))
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(BeatAnalyzer.bpm(taps: (0..<5).map { start + Double($0) * 0.5 }), 120)
        XCTAssertNil(BeatAnalyzer.bpm(taps: [start, start + 1]))
    }
}
