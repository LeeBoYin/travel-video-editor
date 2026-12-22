import CoreMedia
import XCTest
@testable import Tempo

final class RenderPlanTests: XCTestCase {
    private let landscape = RenderPlan.Geometry(naturalSize: CGSize(width: 3840, height: 2160),
                                                preferredTransform: .identity)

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
