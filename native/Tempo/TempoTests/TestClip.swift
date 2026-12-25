import AVFoundation
import XCTest
@testable import Tempo

extension ExportSnapshot {
    init(folder: URL, files: [MediaFile], trims: [URL: SlipTrim], soundtrack: Soundtrack, effects: RenderPlan.Effects) {
        self.init(folder: folder, shots: files.map { TimelineShot(file: $0, trim: trims[$0.url]) },
                  soundtrack: soundtrack, effects: effects)
    }
}

func writeTestClip(
    to url: URL,
    sessionStart: CMTime = .zero,
    sampleTicks: [Int64] = Array(0..<8),
    endTick: Int64 = 8,
    portrait: Bool = false,
    captured: Date? = nil
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let width = portrait ? 96 : 64
    let height = 64
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height
    ])
    if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
    if let captured {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataCreationDate
        item.value = captured.ISO8601Format() as NSString
        writer.metadata = [item]
    }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    writer.startSession(atSourceTime: sessionStart)
    let pool = try XCTUnwrap(adaptor.pixelBufferPool)
    for (frame, tick) in sampleTicks.enumerated() {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while !input.isReadyForMoreMediaData && writer.status == .writing && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        if let base = CVPixelBufferGetBaseAddress(image) {
            memset(base, Int32(frame * 20), CVPixelBufferGetDataSize(image))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        guard input.isReadyForMoreMediaData,
              adaptor.append(image, withPresentationTime: CMTime(value: tick, timescale: 30)) else {
            writer.cancelWriting()
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: endTick, timescale: 30))
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}
