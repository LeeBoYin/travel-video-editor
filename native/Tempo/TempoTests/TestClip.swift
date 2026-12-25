import AVFoundation
import VideoToolbox
import XCTest
@testable import Tempo

/// The media folder of tests that need only one.
let testFolder = Project.Folder(name: "media")

extension MediaFile {
    init(url: URL, relativePath: String, fileSize: Int64? = nil) {
        self.init(url: url, location: .init(folder: testFolder.id, path: relativePath), fileSize: fileSize)
    }
}

extension Project {
    static var withTestFolder: Project {
        var project = Project()
        project.folders = [testFolder]
        return project
    }
}

extension ExportSnapshot {
    init(files: [MediaFile], trims: [URL: SlipTrim], soundtrack: Soundtrack, effects: RenderPlan.Effects) {
        self.init(access: [], shots: files.map { TimelineShot(file: $0, trim: trims[$0.url]) },
                  soundtrack: soundtrack, effects: effects)
    }
}

func writeTestClip(
    to url: URL,
    sessionStart: CMTime = .zero,
    sampleTicks: [Int64] = Array(0..<8),
    endTick: Int64 = 8,
    portrait: Bool = false,
    hdr: Bool = false,
    captured: Date? = nil
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let width = hdr ? 256 : portrait ? 96 : 64
    let height = hdr ? 144 : 64
    var settings: [String: Any] = [
        AVVideoCodecKey: hdr ? AVVideoCodecType.hevc : .h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
    ]
    if hdr {
        settings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
        ]
        settings[AVVideoCompressionPropertiesKey] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
        ]
    }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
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
        if hdr {
            // Steady light grey, so any difference between pictures comes from the conversion.
            for (plane, value) in [(0, UInt16(700 << 6)), (1, UInt16(512 << 6))] {
                let count = CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane) / 2
                CVPixelBufferGetBaseAddressOfPlane(image, plane)?.assumingMemoryBound(to: UInt16.self)
                    .update(repeating: value, count: count)
            }
        } else if let base = CVPixelBufferGetBaseAddress(image) {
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
