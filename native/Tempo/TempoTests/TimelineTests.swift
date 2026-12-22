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
        await playback.load(folder: url.deletingLastPathComponent(), files: files, trims: [:],
                            soundtrack: .init(), effects: .init())
        let item = try XCTUnwrap(playback.player.currentItem)
        playback.seek(120)
        for _ in 0..<3 {
            playback.preview(playback.targetIndex)
            XCTAssertEqual(playback.targetIndex, 1)
            XCTAssertEqual(playback.frame, 30)
            XCTAssertEqual(item.forwardPlaybackEndTime, RenderPlan.time(atFrame: 330))
        }
        playback.preview(0, focused: true)
        XCTAssertEqual(item.forwardPlaybackEndTime, RenderPlan.time(atFrame: 210))
        playback.toggle()
        playback.seek(250)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(item.forwardPlaybackEndTime.isValid)
        XCTAssertNil(playback.previewRange)
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(playback.frame, 250)
        XCTAssertTrue(playback.player.currentItem === item)
    }
}
