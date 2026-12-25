import AVFoundation
import XCTest
@testable import Tempo

final class ComparisonPlaybackTests: XCTestCase {
    @MainActor
    func testLastSeekWinsAndMarkerReturnsToSourceSample() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.mov")
        let second = folder.appendingPathComponent("second.mov")
        try await writeTestClip(to: first)
        try FileManager.default.copyItem(at: first, to: second)

        let playback = ComparisonPlayback()
        defer { playback.close() }
        await playback.load(files: try MediaFolder.files(in: folder, id: UUID()))
        let plan = try XCTUnwrap(playback.plan)
        let cut = plan.segments[1].outputFrames.lowerBound

        playback.seek(to: 3)
        try await waitForSeek(playback)
        playback.addMarker()
        let marker = try XCTUnwrap(playback.markers.first)
        XCTAssertEqual(marker.position.frame, 3)
        XCTAssertEqual(marker.position.targetPlaybackTime, CMTime(value: 3, timescale: 60))
        XCTAssertEqual(marker.position.samplePTS, CMTime(value: 1, timescale: 30))

        for index in 0..<24 {
            playback.seek(to: index.isMultiple(of: 2) ? 1 : cut + 1)
        }
        playback.seek(to: cut + 3)
        try await waitForSeek(playback)
        XCTAssertEqual(playback.position?.frame, cut + 3)
        XCTAssertEqual(playback.position?.sourceID.hasSuffix("/second.mov"), true)
        XCTAssertEqual(playback.composedPlayer.currentTime(), RenderPlan.time(atFrame: cut + 3))
        XCTAssertEqual(playback.originalPlayer.currentTime(), CMTime(value: 1, timescale: 30))

        playback.seek(to: marker.id)
        try await waitForSeek(playback)
        XCTAssertEqual(playback.position?.sourceID.hasSuffix("/first.mov"), true)
        XCTAssertEqual(playback.composedPlayer.currentTime(), RenderPlan.time(atFrame: marker.id))
        XCTAssertEqual(playback.originalPlayer.currentTime(), marker.position.originalSeekTime)
    }

    func testEditStartsAtItsFirstPicture() {
        func ticks(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 90000) }
        let mapping = CMTimeMapping(source: .init(start: ticks(10294), duration: ticks(90000)),
                                    target: .init(start: .zero, duration: ticks(90000)))
        let late = VideoTrackTiming.trim(mapping, toFirstSample: ticks(10523))
        XCTAssertEqual(late.source, .init(start: ticks(10523), end: ticks(100294)))
        XCTAssertEqual(late.target, .init(start: ticks(229), end: ticks(90000)))
        // An edit that starts partway through a picture already shows it.
        XCTAssertEqual(VideoTrackTiming.trim(mapping, toFirstSample: ticks(10000)).source, mapping.source)
    }

    func testTrackEditsMapBothDirectionsWithoutCrossingGapsOrBoundaries() throws {
        func seconds(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1) }
        func range(_ start: Int64, _ duration: Int64) -> CMTimeRange {
            CMTimeRange(start: seconds(start), duration: seconds(duration))
        }

        let timing = VideoTrackTiming(mappings: [
            .init(source: .invalid, target: range(0, 2)),
            .init(source: range(5, 2), target: range(2, 2)),
            .init(source: range(12, 4), target: range(4, 2)),
            .init(source: range(5, 2), target: range(7, 2))
        ])
        XCTAssertEqual(timing.playableRanges, [range(2, 4), range(7, 2)])
        XCTAssertNil(timing.edit(atPlaybackTime: seconds(1)))
        XCTAssertNil(timing.edit(atPlaybackTime: seconds(6)))
        XCTAssertNil(timing.edit(atPlaybackTime: seconds(9)))

        let first = try XCTUnwrap(timing.edit(atPlaybackTime: seconds(2)))
        XCTAssertEqual(first.mediaTime(atPlaybackTime: seconds(3)), seconds(6))
        XCTAssertEqual(first.playbackTime(forSamplePTS: seconds(6), duration: .zero), seconds(3))
        XCTAssertEqual(first.playbackTime(forSamplePTS: seconds(4), duration: seconds(2)), seconds(2))
        XCTAssertNil(first.playbackTime(forSamplePTS: seconds(4), duration: seconds(1)))
        XCTAssertNil(first.playbackTime(forSamplePTS: seconds(7), duration: seconds(1)))
        XCTAssertNil(first.mediaTime(atPlaybackTime: seconds(4)))

        let rateChange = try XCTUnwrap(timing.edit(atPlaybackTime: seconds(4)))
        XCTAssertEqual(rateChange.mediaTime(atPlaybackTime: seconds(4)), seconds(12))
        XCTAssertEqual(rateChange.mediaTime(atPlaybackTime: seconds(5)), seconds(14))
        XCTAssertEqual(rateChange.playbackTime(forSamplePTS: seconds(13), duration: .zero),
                       CMTime(value: 9, timescale: 2))

        let repeated = try XCTUnwrap(timing.edit(atPlaybackTime: seconds(8)))
        XCTAssertEqual(repeated.mediaTime(atPlaybackTime: seconds(8)), seconds(6))
        XCTAssertEqual(repeated.playbackTime(forSamplePTS: seconds(6), duration: .zero), seconds(8))
    }

    @MainActor
    func testNonzeroMediaStartKeepsRawPTSSeparateFromOriginalSeekTime() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("offset.mov")
        let mediaStart = CMTime(value: 2, timescale: 30)
        try await writeTestClip(to: url, sessionStart: mediaStart)
        let track = try await OriginalVideo.load(url: url).track
        let edits = try await track.load(.segments)
        let mapping = try XCTUnwrap(edits.first(where: { !$0.isEmpty })?.timeMapping)
        // Assert the writer produced an actual media offset before exercising playback.
        XCTAssertEqual(mapping.source.start, mediaStart)
        XCTAssertEqual(mapping.target.start, .zero)

        let playback = ComparisonPlayback()
        defer { playback.close() }
        await playback.load(files: try MediaFolder.files(in: folder, id: UUID()))
        playback.seek(to: 3)
        try await waitForSeek(playback)
        let position = try XCTUnwrap(playback.position)
        XCTAssertEqual(position.targetPlaybackTime, CMTime(value: 3, timescale: 60))
        XCTAssertEqual(position.samplePTS, CMTime(value: 3, timescale: 30))
        XCTAssertEqual(position.originalSeekTime, CMTime(value: 1, timescale: 30))
        XCTAssertEqual(playback.composedPlayer.currentTime(), CMTime(value: 3, timescale: 60))
        XCTAssertEqual(playback.originalPlayer.currentTime(), CMTime(value: 1, timescale: 30))
    }

    @MainActor
    private func waitForSeek(_ playback: ComparisonPlayback) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while playback.seeking && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(playback.seeking)
        XCTAssertNil(playback.error)
        XCTAssertTrue(playback.showingOriginal)
    }

}
