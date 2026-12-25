import AVFoundation
import XCTest
@testable import Tempo

final class TimelineTests: XCTestCase {
    private let geometry = RenderPlan.Geometry(naturalSize: CGSize(width: 640, height: 360),
                                               preferredTransform: .identity)
    private func clip(_ name: String, _ spans: [CMTimeRange], trim: SlipTrim? = nil) throws -> RenderPlan.Clip {
        try Timeline.clip(file: MediaFile(url: URL(fileURLWithPath: name), relativePath: name),
                          geometry: geometry, ranges: spans, trim: trim)
    }

    func testCutUsesSavedSlipThenLongestDefaultAndShortClip() throws {
        let short = CMTimeRange(start: .zero, duration: RenderPlan.time(atFrame: 19))
        let span = CMTimeRange(start: CMTime(value: 51, timescale: 100), duration: RenderPlan.time(atFrame: 300))
        let trim = try XCTUnwrap(SlipTrim(playableRange: span, frameCount: 30, startFrame: 45))
        let plan = try RenderPlan(clips: [clip("A", [span], trim: trim), clip("B", [short, span]), clip("C", [short])])
        XCTAssertEqual(plan.frameCount, 169)
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 0)?.playbackTime, trim.sourceRange.start)
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 29)?.playbackTime, trim.lastFrameTime)
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 30)?.playbackTime, span.start)
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 150)?.sourceID, "C")
        XCTAssertNil(plan.sourcePosition(atOutputFrame: 169))
        XCTAssertThrowsError(try clip("A", [short], trim: trim))
        XCTAssertThrowsError(try clip("A", []))
    }
}

extension TimelineTests {
    @MainActor
    func testRapidPreviewThenManualSeekCancelsBoundary() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeTestClip(to: url, sampleTicks: [0, 15, 30, 45], endTick: 60)
        let playback = TimelinePlayback()
        defer { playback.close() }
        let files = (0..<3).map { MediaFile(url: url, relativePath: String($0)) }
        await playback.load(folder: url.deletingLastPathComponent(), shots: files.map { TimelineShot(file: $0) },
                            soundtrack: .init(), effects: .init())
        let item = try XCTUnwrap(playback.player.currentItem)
        playback.seek(120)
        for _ in 0..<3 {
            playback.preview(playback.targetIndex)
            XCTAssertEqual(playback.targetIndex, 1)
            XCTAssertEqual(playback.frame, 30)
            XCTAssertEqual(playback.previewRange, 30..<330)
        }
        playback.preview(0, focused: true)
        XCTAssertEqual(playback.previewRange, 30..<210)
        playback.toggle()
        playback.seek(250)
        try await Task.sleep(for: .milliseconds(250))
        // Changing it would restart the HDR conversion.
        XCTAssertFalse(item.forwardPlaybackEndTime.isValid)
        XCTAssertNil(playback.previewRange)
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.frame, 250)
        XCTAssertTrue(playback.player.currentItem === item)
        playback.updateMix(.init(original: 0, music: 0.5))
        XCTAssertTrue(playback.player.currentItem === item)

        // A part of the film stops on its own last picture. One that was left early never stops the next.
        var ends = 0
        playback.didEnd = { ends += 1 }
        playback.play(0..<20)
        playback.play(100..<130)
        for _ in 0..<60 where playback.playing { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.frame, 129)
        XCTAssertEqual(RenderPlan.wholeFrames(inSourceDuration: playback.player.currentTime()), 129)
        XCTAssertEqual(ends, 1)

        playback.preview(1, focused: true)
        let older = Task { @MainActor in
            await playback.load(folder: url.deletingLastPathComponent(), shots: files.map { TimelineShot(file: $0) },
                                soundtrack: .init(transition: .init(milliseconds: 300)), effects: .init())
        }
        await Task.yield()
        older.cancel()
        await playback.load(folder: url.deletingLastPathComponent(), shots: files.map { TimelineShot(file: $0) },
                            soundtrack: .init(transition: .init(milliseconds: 800, curve: .linear)),
                            effects: .init())
        await older.value
        XCTAssertEqual(playback.timeline?.audio.plan.curve, .linear)
        XCTAssertEqual(playback.previewIndex, 1)
        XCTAssertEqual(playback.previewRange, 150..<330)
        XCTAssertTrue(playback.playing)
        playback.toggle()
        let pausedAt = playback.frame
        await playback.load(folder: url.deletingLastPathComponent(), shots: files.map { TimelineShot(file: $0) },
                            soundtrack: .init(transition: .init(milliseconds: 500)), effects: .init())
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.frame, pausedAt)
        XCTAssertEqual(playback.previewRange, 150..<330)
    }
}
