import AVFoundation
import XCTest
@testable import Tempo

final class ExportTests: XCTestCase {
    func testCancellationDuringEncodingThenRetryWithSilentVFRAndHardCut() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.mov")
        let second = folder.appendingPathComponent("second.mov")
        let destination = folder.appendingPathComponent("result.mp4")
        try await writeTestClip(to: first, sampleTicks: [0, 1, 3, 6, 7])
        try await writeTestClip(to: second, portrait: true)
        let files = [first, second].map { MediaFile(url: $0, relativePath: $0.lastPathComponent) }
        let snapshot = ExportSnapshot(folder: folder, files: files, trims: [:], soundtrack: .init(),
                                      effects: .init(dissolveFrames: 30, fadeIn: true, fadeOut: true))
        let timeline = try await snapshot.timeline()
        XCTAssertTrue(timeline.plan.dissolveCuts.isEmpty)
        XCTAssertEqual(timeline.plan.frameCount, 32)
        do {
            try await MP4Exporter.export(snapshot, to: destination) { fraction in
                if fraction < 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            XCTFail("Cancelled encode was published")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try await MP4Exporter.export(snapshot, to: destination) { _ in }
        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(duration, timeline.plan.duration)
        XCTAssertTrue(tracks.isEmpty)
    }

    func testFilmsWithHDRKeepEveryPictureAndSteadyBrightness() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appendingPathComponent("plain.mov")
        let bright = folder.appendingPathComponent("bright.mov")
        try await writeTestClip(to: plain, sampleTicks: Array(0..<12), endTick: 40)
        try await writeTestClip(to: bright, sampleTicks: Array(0..<40), endTick: 40, hdr: true)
        let loaded = try await OriginalVideo.load(url: bright)
        XCTAssertTrue(loaded.isHDR)
        for (names, dissolve) in [([plain, bright, plain], 0), ([bright, plain, bright], 0), ([bright, bright], 18)] {
            let files = names.map { MediaFile(url: $0, relativePath: $0.lastPathComponent) }
            let trim = try XCTUnwrap(SlipTrim(playableRange: loaded.playableTimeRanges[0], frameCount: 30, startFrame: 20))
            let trims = Dictionary(uniqueKeysWithValues: [plain, bright].map { ($0, trim) })
            let snapshot = ExportSnapshot(folder: folder, files: files, trims: trims, soundtrack: .init(),
                                          effects: .init(dissolveFrames: Int64(dissolve)))
            let destination = folder.appendingPathComponent(UUID().uuidString + ".mp4")
            try await MP4Exporter.export(snapshot, to: destination) { _ in }
            let plan = try await snapshot.timeline().plan
            XCTAssertEqual(plan.dissolveCuts.isEmpty, dissolve == 0)
            let light = try await brightness(of: destination)
            XCTAssertEqual(light.count, Int(plan.frameCount))
            for segment in plan.segments where segment.sourceID == "bright.mov" {
                let range = Int(segment.outputFrames.lowerBound)..<Int(segment.outputFrames.upperBound)
                for frame in range { XCTAssertEqual(light[frame], light[range.upperBound - 1], accuracy: 6, "\(names.count) \(frame)") }
            }
        }
    }

    /// Average 10-bit luma of every picture.
    private func brightness(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
        reader.add(output)
        reader.startReading()
        var result: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0) / 2
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0)).assumingMemoryBound(to: UInt16.self)
            var sum = 0
            for y in 0..<20 { for x in 0..<20 { sum += Int(base[(y + 1) * 100 * row + (x + 1) * 180] >> 6) } }
            result.append(Double(sum) / 400)
        }
        return result
    }

    func testDestinationCreatedDuringEncodeIsNeverReplaced() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("clip.mov")
        let destination = folder.appendingPathComponent("result.mp4")
        try await writeTestClip(to: source)
        let snapshot = ExportSnapshot(folder: folder, files: [.init(url: source, relativePath: "clip.mov")],
                                      trims: [:], soundtrack: .init(), effects: .init())
        let external = Data("saved by another process".utf8)
        do {
            try await MP4Exporter.export(snapshot, to: destination) { fraction in
                if fraction == 0 { try? external.write(to: destination, options: .withoutOverwriting) }
            }
            XCTFail("Destination collision must fail")
        } catch {
            XCTAssertEqual(try Data(contentsOf: destination), external)
        }
    }

    func testExportWritesTrimmedFramesAndResamplesSoundtrack() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("clip.mov")
        let music = folder.appendingPathComponent("music.wav")
        let destination = folder.appendingPathComponent("output.mp4")
        try await writeTestClip(to: source, portrait: true)
        try writeMusic(to: music)
        let playable = CMTimeRange(start: .zero, duration: CMTime(value: 8, timescale: 30))
        let trim = try XCTUnwrap(SlipTrim(playableRange: playable, frameCount: 12, startFrame: 2))
        let snapshot = ExportSnapshot(folder: folder,
                                      files: [.init(url: source, relativePath: source.lastPathComponent)],
                                      trims: [source: trim], soundtrack: .init(url: music), effects: .init())

        try await MP4Exporter.export(snapshot, to: destination, progress: { _ in })

        let asset = AVURLAsset(url: destination)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        let video = try XCTUnwrap(videoTracks.first)
        let audio = try XCTUnwrap(audioTracks.first)
        let dimensions = try await video.load(.naturalSize)
        let frameRate = try await video.load(.nominalFrameRate)
        let videoRange = try await video.load(.timeRange)
        XCTAssertEqual(dimensions, CGSize(width: 3840, height: 2160))
        XCTAssertEqual(frameRate, 60)
        XCTAssertEqual(videoRange.duration, CMTime(value: 12, timescale: 60))

        let videoFormats = try await video.load(.formatDescriptions)
        let videoFormat = try XCTUnwrap(videoFormats.first)
        let colorExtensions: [(CFString, CFString)] = [
            (kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2),
            (kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2),
            (kCMFormatDescriptionExtension_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        ]
        for (key, expected) in colorExtensions {
            XCTAssertEqual(CMFormatDescriptionGetExtension(videoFormat, extensionKey: key) as? String,
                           expected as String)
        }

        let audioFormats = try await audio.load(.formatDescriptions)
        let audioFormat = try XCTUnwrap(audioFormats.first)
        let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)).pointee
        XCTAssertEqual(stream.mSampleRate, 48_000)
        XCTAssertEqual(stream.mFormatID, kAudioFormatMPEG4AAC)

        // Passthrough reads encoded frames without allocating 4K decode buffers.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var timestamps: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            if sample.numSamples > 0 { timestamps.append(sample.presentationTimeStamp) }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(timestamps.sorted(), (0..<12).map { CMTime(value: Int64($0), timescale: 60) })

        let existing = try Data(contentsOf: destination)
        do {
            try await MP4Exporter.export(snapshot, to: destination, progress: { _ in })
            XCTFail("Expected the export to reject an existing destination")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       ["clip.mov", "music.wav", "output.mp4"])
    }

    func testExportFailureLeavesNoPartialOutput() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("output.mp4")
        let invalidSource = folder.appendingPathComponent("unreadable.mov")
        try Data("invalid video".utf8).write(to: invalidSource)
        let snapshot = ExportSnapshot(folder: folder,
                                      files: [.init(url: invalidSource, relativePath: invalidSource.lastPathComponent)],
                                      trims: [:], soundtrack: .init(), effects: .init())

        do {
            try await MP4Exporter.export(snapshot, to: destination, progress: { _ in })
            XCTFail("Expected the export to reject an invalid video")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }

        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       ["unreadable.mov"])
    }

    @MainActor
    func testControllerWaitsForCancellationAndIgnoresLateProgressOnRetry() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("output.mp4")
        let snapshot = ExportSnapshot(folder: folder, files: [], trims: [:],
                                      soundtrack: .init(), effects: .init())
        let operation = ControlledExport()
        let controller = ExportController(operation: { _, _, progress in
            try await operation.run(progress: progress)
        })

        XCTAssertTrue(controller.start(snapshot, to: destination))
        try await waitUntil { await operation.attemptCount == 1 }
        await operation.reportProgress(0.25, attempt: 0)
        try await waitUntil { controller.progress == 0.25 }

        controller.cancel()
        XCTAssertTrue(controller.isRunning)
        XCTAssertEqual(controller.status, .cancelling)
        XCTAssertFalse(controller.start(snapshot, to: destination))
        await operation.finish(attempt: 0)
        try await waitUntil { controller.status == .cancelled }

        XCTAssertTrue(controller.start(snapshot, to: destination))
        try await waitUntil { await operation.attemptCount == 2 }
        await operation.reportProgress(0.5, attempt: 1)
        try await waitUntil { controller.progress == 0.5 }
        await operation.reportProgress(0.95, attempt: 0)
        // The callback enqueues its update on the main actor.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.progress, 0.5)
        await operation.finish(attempt: 1)
        try await waitUntil { controller.status == .completed(destination) }
        XCTAssertFalse(controller.isRunning)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func writeMusic(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11_025))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for i in 0..<Int(buffer.frameLength) {
            samples[i] = 0.25 * sin(2 * .pi * 440 * Float(i) / 44_100)
        }
        try file.write(from: buffer)
    }

    @MainActor
    private func waitUntil(_ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !(await condition()) {
            guard clock.now < deadline else { throw WaitError.conditionTimedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error {
        case conditionTimedOut
    }
}

private actor ControlledExport {
    private var callbacks: [@Sendable (Double) -> Void] = []
    private var pending: [Int: CheckedContinuation<Void, Never>] = [:]

    var attemptCount: Int { callbacks.count }

    func run(progress: @escaping @Sendable (Double) -> Void) async throws {
        let attempt = callbacks.count
        callbacks.append(progress)
        await withCheckedContinuation { pending[attempt] = $0 }
        try Task.checkCancellation()
    }

    func reportProgress(_ value: Double, attempt: Int) {
        callbacks[attempt](value)
    }

    func finish(attempt: Int) {
        pending.removeValue(forKey: attempt)?.resume()
    }
}
