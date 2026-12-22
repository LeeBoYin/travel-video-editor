import AVFoundation
import XCTest
@testable import Tempo

final class RenderPlanTests: XCTestCase {
    private let landscape = RenderPlan.Geometry(naturalSize: CGSize(width: 3840, height: 2160),
                                                preferredTransform: .identity)

    func testPreviewWindowsStayWithinAdjacentClips() throws {
        let plan = try RenderPlan(clips: [120, 20, 130, 35].enumerated().map { index, count in
            .init(sourceID: String(index), sourcePlaybackRange: frames(30, Int64(count)),
                  geometry: landscape, frameCount: Int64(count))
        })

        XCTAssertEqual(plan.previewFrames(around: 0), 0..<140)
        XCTAssertEqual(plan.previewFrames(around: 1), 30..<230)
        XCTAssertEqual(plan.previewFrames(around: 2), 120..<305)
        XCTAssertEqual(plan.previewFrames(around: 3), 180..<305)
        XCTAssertEqual(plan.previewFrames(around: 0, focused: true), 30..<140)
        XCTAssertEqual(plan.previewFrames(around: 1, focused: true), 120..<230)
        XCTAssertEqual(plan.previewFrames(around: 2, focused: true), 180..<305)
        XCTAssertNil(plan.previewFrames(around: 3, focused: true))
        XCTAssertNil(plan.previewFrames(around: -1))
        XCTAssertNil(plan.previewFrames(around: 4))
    }

    func testDissolveRequiresUnequalHandlesForOddLengthAndKeepsTiming() throws {
        let outgoing = RenderPlan.Clip(sourceID: "A", sourcePlaybackRange: frames(20, 30),
                                       geometry: landscape, frameCount: 30, playableRange: frames(20, 40))
        var incoming = RenderPlan.Clip(sourceID: "B", sourcePlaybackRange: frames(20, 30),
                                       geometry: landscape, frameCount: 30, playableRange: frames(11, 39))
        let effects = RenderPlan.Effects(dissolveFrames: 19)
        let hardCut = try RenderPlan(clips: [outgoing, incoming])
        let dissolve = try RenderPlan(clips: [outgoing, incoming], effects: effects)

        XCTAssertEqual(hardCut.dissolveCuts, [:])
        XCTAssertEqual(dissolve.dissolveCuts, [30: 19])
        XCTAssertEqual(dissolve.duration, hardCut.duration)
        XCTAssertEqual(dissolve.segments.map(\.outputFrames), hardCut.segments.map(\.outputFrames))
        XCTAssertEqual(dissolve.segments.map(\.sourcePlaybackRange), hardCut.segments.map(\.sourcePlaybackRange))
        XCTAssertEqual(dissolve.sourcePosition(atOutputFrame: 29)?.sourceID, "A")
        XCTAssertEqual(dissolve.sourcePosition(atOutputFrame: 30)?.playbackTime, RenderPlan.time(atFrame: 20))
        XCTAssertEqual(dissolve.videoSegment(at: 0).sourcePlaybackRange, frames(20, 40))
        XCTAssertEqual(dissolve.videoSegment(at: 1).sourcePlaybackRange, frames(11, 39))

        incoming.playableRange = frames(12, 38)
        XCTAssertEqual(try RenderPlan(clips: [outgoing, incoming], effects: effects).dissolveCuts, [:])
        incoming.playableRange = frames(11, 39)
        var shortOutgoing = outgoing
        shortOutgoing.playableRange = frames(20, 39)
        XCTAssertEqual(try RenderPlan(clips: [shortOutgoing, incoming], effects: effects).dissolveCuts, [:])
        shortOutgoing.playableRange = nil
        XCTAssertEqual(try RenderPlan(clips: [shortOutgoing, incoming], effects: effects).dissolveCuts, [:])
    }

    func testShortMiddleClipKeepsTheFirstDissolveWhenBothWouldOverlap() throws {
        let clips: [RenderPlan.Clip] = [30, 18, 30].enumerated().map { index, count in
            .init(sourceID: String(index), sourcePlaybackRange: frames(20, Int64(count)),
                  geometry: landscape, frameCount: Int64(count), playableRange: frames(0, 60))
        }
        let plan = try RenderPlan(clips: clips, effects: .init(dissolveFrames: 19))
        XCTAssertEqual(plan.dissolveCuts, [30: 19])
        XCTAssertEqual(plan.segments.map(\.outputFrames), [0..<30, 30..<48, 48..<78])
    }

    func testVideoInstructionsPlaceFadesAtTheEndsAndTwoLayersAroundTheCut() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeTestClip(to: url, sampleTicks: (0..<12).map { Int64($0 * 4) }, endTick: 48)
        let source = try await OriginalVideo.load(url: url)
        let playable = try XCTUnwrap(source.playableTimeRanges.first)
        let plan = try RenderPlan(clips: [25, 20].map { start in
            .init(sourceID: "fixture", sourcePlaybackRange: frames(Int64(start), 30),
                  geometry: source.geometry, frameCount: 30, playableRange: playable)
        }, effects: .init(dissolveFrames: 19, fadeIn: true, fadeOut: true))
        let result = try VideoCompositionBuilder.build(plan: plan, sources: ["fixture": source])
        let instructions = try result.videoComposition.instructions.map {
            try XCTUnwrap($0 as? AVVideoCompositionInstruction)
        }

        XCTAssertEqual(result.composition.duration, plan.duration)
        XCTAssertEqual(instructions.map(\.timeRange), [frames(0, 21), frames(21, 19), frames(40, 20)])
        XCTAssertEqual(instructions.map { $0.layerInstructions.count }, [1, 2, 1])
        for (index, instruction) in instructions.enumerated() {
            let top = try XCTUnwrap(instruction.layerInstructions.first)
            var start: Float = -1
            var end: Float = -1
            var range = CMTimeRange.invalid
            XCTAssertTrue(top.getOpacityRamp(for: instruction.timeRange.start, startOpacity: &start,
                                             endOpacity: &end, timeRange: &range))
            XCTAssertEqual(range, instruction.timeRange)
            XCTAssertEqual(start, index == 2 ? 1 : 0)
            XCTAssertEqual(end, index == 2 ? 0 : 1)
        }
    }

    private func frames(_ start: Int64, _ count: Int64) -> CMTimeRange {
        CMTimeRange(start: RenderPlan.time(atFrame: start), duration: RenderPlan.time(atFrame: count))
    }

    func testQuantizesAbsoluteBoundariesOnceWithHalfFrameGoingLater() throws {
        let boundaries = [0, 1, 2, 3].map { CMTime(value: Int64($0), timescale: 120) }
        let frames = try boundaries.map { try XCTUnwrap(RenderPlan.frame(atAbsoluteBoundary: $0)) }
        XCTAssertEqual(frames, [0, 1, 1, 2])
        XCTAssertEqual(RenderPlan.frame(atAbsoluteBoundary: CMTime(value: 49, timescale: 6000)), 0)
        XCTAssertEqual(RenderPlan.wholeFrames(inSourceDuration: CMTime(value: 5, timescale: 120)), 2)
    }

    func testMapsHardCutsAndRepeatedSourcesWithoutSnappingSourceTime() throws {
        let start = CMTime(value: 90101, timescale: 90000)
        let duration = CMTime(value: 4667, timescale: 90000)
        let plan = try RenderPlan(clips: ["A", "B", "A"].map {
            .init(sourceID: $0, sourcePlaybackRange: .init(start: start, duration: duration),
                  geometry: landscape, frameCount: 3)
        })

        XCTAssertEqual(plan.frameCount, 9)
        XCTAssertEqual(plan.segments.map(\.outputFrames), [0..<3, 3..<6, 6..<9])
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 2)?.playbackTime,
                       CMTime(value: 93101, timescale: 90000))
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 3)?.sourceID, "B")
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 3)?.playbackTime, start)
        XCTAssertNil(plan.sourcePosition(atOutputFrame: -1))
        XCTAssertNil(plan.sourcePosition(atOutputFrame: 9))

        let sourcePlaybackTime = CMTime(value: 91703, timescale: 90000)
        let matches = plan.outputTimes(forSource: .init(sourceID: "A", playbackTime: sourcePlaybackTime))
        XCTAssertEqual(matches, [CMTime(value: 1602, timescale: 90000), CMTime(value: 10602, timescale: 90000)])
        XCTAssertEqual(plan.sourcePosition(atOutputTime: matches[0])?.playbackTime, sourcePlaybackTime)
        XCTAssertEqual(plan.outputTimes(forSource: .init(sourceID: "A", playbackTime: plan.segments[0].sourcePlaybackRange.end)), [])
    }

    func testSlipKeepsNonzeroOriginAndMatchesFirstAndLastRenderedFrames() throws {
        let playable = CMTimeRange(start: CMTime(value: 90101, timescale: 90000),
                                   duration: CMTime(value: 4667, timescale: 90000))
        var trim = try XCTUnwrap(SlipTrim(playableRange: playable, frameCount: 2, startFrame: -1))
        XCTAssertEqual(trim.sourceRange.start, playable.start)
        XCTAssertEqual(trim.maxStartFrame, 1)
        trim.move(to: .max)
        XCTAssertEqual(trim.startFrame, 1)
        XCTAssertEqual(trim.sourceRange.start, CMTime(value: 91601, timescale: 90000))
        XCTAssertEqual(trim.sourceRange.duration, RenderPlan.time(atFrame: 2))
        XCTAssertEqual(trim.lastFrameTime, CMTime(value: 93101, timescale: 90000))

        let plan = try RenderPlan(clips: [
            .init(sourceID: "A", sourcePlaybackRange: trim.sourceRange,
                  geometry: landscape, frameCount: trim.frameCount)
        ])
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 0)?.playbackTime, trim.sourceRange.start)
        XCTAssertEqual(plan.sourcePosition(atOutputFrame: 1)?.playbackTime, trim.lastFrameTime)
        XCTAssertNil(plan.sourcePosition(atOutputFrame: 2))
        trim.move(to: .min)
        XCTAssertEqual(trim.startFrame, 0)
        XCTAssertEqual(trim.frameCount, 2)
    }

    func testSlipResizeKeepsCenterUntilConstrainedBySourceEdges() throws {
        let playable = CMTimeRange(start: .zero, duration: RenderPlan.time(atFrame: 300))
        var trim = try XCTUnwrap(SlipTrim(playableRange: playable, frameCount: 60, startFrame: 90))
        XCTAssertTrue(trim.resize(to: 120))
        XCTAssertEqual(trim.startFrame, 60)
        XCTAssertEqual(trim.frameCount, 120)
        XCTAssertTrue(trim.resize(to: 59))
        XCTAssertLessThanOrEqual(abs(2 * trim.startFrame + trim.frameCount - 240), 1)
        trim.move(to: 230)
        XCTAssertTrue(trim.resize(to: 120))
        XCTAssertEqual(trim.sourceRange.end, playable.end)
        trim.move(to: 5)
        XCTAssertTrue(trim.resize(to: 180))
        XCTAssertEqual(trim.startFrame, 0)
    }

    func testSingleFrameSlipRejectsInvalidLengthsWithoutChangingSelection() throws {
        let playable = CMTimeRange(start: .zero, duration: CMTime(value: 3, timescale: 120))
        XCTAssertNil(SlipTrim(playableRange: playable, frameCount: 0))
        XCTAssertNil(SlipTrim(playableRange: playable, frameCount: 2))
        var trim = try XCTUnwrap(SlipTrim(playableRange: playable, frameCount: 1))
        XCTAssertFalse(trim.resize(to: 0))
        XCTAssertFalse(trim.resize(to: 2))
        XCTAssertEqual(trim.maxStartFrame, 0)
        XCTAssertEqual(trim.frameCount, 1)
        XCTAssertEqual(trim.lastFrameTime, trim.sourceRange.start)
    }

    func testRotatedPortraitFitsAndCentersWithBlackBars() throws {
        let size = CGSize(width: 1920, height: 1080)
        let rotation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1920)
        let transform = try RenderPlan.Geometry(naturalSize: size, preferredTransform: rotation).aspectFitTransform()
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        XCTAssertEqual(bounds.width, 1215, accuracy: 0.001)
        XCTAssertEqual(bounds.height, 2160, accuracy: 0.001)
        XCTAssertEqual(bounds.midX, 1920, accuracy: 0.001)
        XCTAssertEqual(bounds.minY, 0, accuracy: 0.001)
        XCTAssertEqual(CGPoint.zero.applying(transform).y, 2160, accuracy: 0.001)
    }

    func testRejectsAnEditThatWouldOutlastTheSource() {
        XCTAssertThrowsError(try RenderPlan(clips: [
            .init(sourceID: "A", sourcePlaybackRange: .init(start: CMTime(value: 7, timescale: 24),
                                                  duration: CMTime(value: 1, timescale: 24)),
                  geometry: landscape, frameCount: 3)
        ])) { XCTAssertEqual($0 as? RenderPlan.PlanError, .invalidFrameCount) }
    }
}
