import AVFoundation
import XCTest
@testable import Tempo

final class SourcePreviewTests: XCTestCase {
    func testExactOriginalSamplesAtHeadTailAndReverseVFR() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("portrait.mov")
        let offset = CMTime(value: 2, timescale: 30)
        try await writeTestClip(to: url, sessionStart: offset,
                               sampleTicks: [0, 1, 2, 3, 5, 8, 12, 13], endTick: 16, portrait: true)
        let asset = try await OriginalVideo.load(url: url)
        let edit = try XCTUnwrap(asset.timing.edits.first)
        XCTAssertEqual(edit.mediaRange.start, offset)
        XCTAssertEqual(edit.playbackRange.start, .zero)

        let reader = SourcePreviewReader(folder: folder, file: url, imageLimit: 288)
        let head = try await reader.frame(at: 0, exact: true)
        XCTAssertEqual(head.samplePTS, offset)
        XCTAssertEqual(head.actualTime, .zero)
        XCTAssertLessThan(head.image.width, head.image.height)

        let tail = try await reader.frame(at: 1, exact: true)
        XCTAssertEqual(tail.samplePTS, CMTime(value: 13, timescale: 30))
        XCTAssertEqual(tail.actualTime, CMTime(value: 11, timescale: 30))
        XCTAssertEqual(tail.requestedTime, edit.playbackRange.end)

        let fraction = CMTime(value: 5, timescale: 30).seconds / edit.playbackRange.duration.seconds
        let middle = try await reader.frame(at: fraction, exact: true)
        XCTAssertEqual(middle.samplePTS, CMTime(value: 5, timescale: 30))
        XCTAssertEqual(middle.actualTime, CMTime(value: 3, timescale: 30))

        // At 60 fps the final included tick before 6/30 still belongs to
        // the sample at 3/30, not the next VFR sample at the exclusive end.
        let span = try XCTUnwrap(head.continuousRange)
        let trim = try XCTUnwrap(SlipTrim(playableRange: span, frameCount: 6, startFrame: 6))
        let trimmed = SourcePreviewReader(folder: folder, file: url, imageLimit: 288, trimRange: span)
        let final = try await trimmed.frame(at: 11 / Double(trim.capacity - 1), exact: true)
        XCTAssertEqual(final.requestedTime, trim.lastFrameTime)
        XCTAssertEqual(final.samplePTS, CMTime(value: 5, timescale: 30))

        let approximate = try await reader.frame(at: fraction, exact: false)
        XCTAssertEqual(approximate.samplePTS - offset, approximate.actualTime)
        XCTAssertTrue([2, 3, 5, 8, 12, 13].map { CMTime(value: Int64($0), timescale: 30) }
            .contains(approximate.samplePTS))
    }

    @MainActor
    func testContinuousMotionPublishesIntermediateFramesAndCancelsOnSmallReversal() async throws {
        let reader = ControlledReader()
        let preview = SourcePreview(surface: .preview)
        defer { preview.close() }
        preview.select(reader)
        try await reader.waitForRequest(0, exact: true)
        await reader.complete(0, exact: true)
        try await waitForPTS(0, in: preview)

        preview.move(to: 0.18)
        try await reader.waitForRequest(0.18, exact: false)
        preview.move(to: 0.27)
        preview.move(to: 0.37)
        await reader.complete(0.18, exact: false)
        try await reader.waitForRequest(0.37, exact: false)
        XCTAssertEqual(preview.frame?.samplePTS, CMTime(value: 18, timescale: 100))

        preview.move(to: 0.46)
        preview.move(to: 0.57)
        await reader.complete(0.37, exact: false)
        try await reader.waitForRequest(0.57, exact: false)
        XCTAssertEqual(preview.frame?.samplePTS, CMTime(value: 37, timescale: 100))

        // The first reversed step is smaller than the previous distance limit.
        preview.move(to: 0.53)
        try await reader.waitForCancellation(0.57, exact: false)
        try await reader.waitForRequest(0.53, exact: false)
        await reader.complete(0.57, exact: false)
        preview.move(to: 0.44)
        await reader.complete(0.53, exact: false)
        try await reader.waitForRequest(0.44, exact: false)
        XCTAssertEqual(preview.frame?.samplePTS, CMTime(value: 53, timescale: 100))

        preview.settle(at: 0.44)
        try await reader.waitForCancellation(0.44, exact: false)
        try await reader.waitForRequest(0.44, exact: true)
        await reader.complete(0.44, exact: false)
        await reader.complete(0.44, exact: true)
        try await waitForPTS(44, in: preview)
        XCTAssertTrue(preview.isExact)
    }

    @MainActor
    func testReverseMotionSuppressesStaleFrameAndSettlesPrecisely() async throws {
        let reader = ControlledReader()
        let preview = SourcePreview(surface: .preview)
        preview.select(reader)
        try await reader.waitForRequest(0, exact: true)
        await reader.complete(0, exact: true)
        try await waitForPTS(0, in: preview)

        preview.move(to: 0.9)
        try await reader.waitForRequest(0.9, exact: false)
        preview.move(to: 0.1)
        XCTAssertFalse(preview.isExact)
        try await reader.waitForCancellation(0.9, exact: false)
        try await reader.waitForRequest(0.1, exact: false)
        await reader.complete(0.9, exact: false)
        XCTAssertEqual(preview.frame?.samplePTS, .zero)
        try await reader.waitForRequest(0.1, exact: true)
        await reader.complete(0.1, exact: true)
        try await waitForPTS(10, in: preview)
        await reader.complete(0.1, exact: false)
        XCTAssertTrue(preview.isExact)
        preview.close()
    }

    @MainActor
    func testSwitchAndCloseInvalidateInflightResults() async throws {
        let first = ControlledReader()
        let next = ControlledReader()
        let preview = SourcePreview(surface: .preview)
        preview.select(first, at: 0.8)
        try await first.waitForRequest(0.8, exact: true)
        preview.select(next, at: 0.2)
        try await next.waitForRequest(0.2, exact: true)
        await next.complete(0.2, exact: true)
        try await waitForPTS(20, in: preview)
        await first.complete(0.8, exact: true)

        preview.move(to: 0.7)
        try await next.waitForRequest(0.7, exact: false)
        XCTAssertEqual(preview.frame?.samplePTS, CMTime(value: 20, timescale: 100))
        preview.close()
        await next.complete(0.7, exact: false)
        XCTAssertNil(preview.frame)
        XCTAssertFalse(preview.isExact)
    }

    @MainActor
    private func waitForPTS(_ ticks: Int64, in preview: SourcePreview) async throws {
        let target = CMTime(value: ticks, timescale: 100)
        let deadline = ContinuousClock.now + .seconds(3)
        while preview.frame?.samplePTS != target, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(preview.frame?.samplePTS, target)
    }
}

private actor ControlledReader: SourcePreviewReading {
    private struct Key: Hashable {
        let fraction: Double
        let exact: Bool
    }

    private var requests: [Key: CheckedContinuation<SourcePreviewFrame, Error>] = [:]
    private var cancellations: Set<Key> = []

    func frame(at fraction: Double, exact: Bool) async throws -> SourcePreviewFrame {
        let key = Key(fraction: fraction, exact: exact)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requests[key] = continuation
            }
        } onCancel: {
            Task { await self.recordCancellation(key) }
        }
    }

    private func recordCancellation(_ key: Key) {
        cancellations.insert(key)
    }

    func waitForCancellation(_ fraction: Double, exact: Bool) async throws {
        let key = Key(fraction: fraction, exact: exact)
        let deadline = ContinuousClock.now + .seconds(3)
        while !cancellations.contains(key), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(cancellations.contains(key))
    }

    func waitForRequest(_ fraction: Double, exact: Bool) async throws {
        let key = Key(fraction: fraction, exact: exact)
        let deadline = ContinuousClock.now + .seconds(3)
        while requests[key] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(requests[key])
    }

    func complete(_ fraction: Double, exact: Bool) {
        let key = Key(fraction: fraction, exact: exact)
        let time = CMTime(value: Int64((fraction * 100).rounded()), timescale: 100)
        let image = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        requests.removeValue(forKey: key)?.resume(returning:
            SourcePreviewFrame(image: image, playableStart: .zero, playableEnd: CMTime(value: 1, timescale: 1),
                               requestedTime: time, actualTime: time, samplePTS: time)
        )
    }
}
