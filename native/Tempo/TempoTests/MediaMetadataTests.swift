import AVFoundation
import XCTest
@testable import Tempo

final class MediaMetadataTests: XCTestCase {
    func testReadsPCM24WithNoVideoTrack() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "pcm24.wav")
        let frameCount = 480
        let byteCount = frameCount * 2 * 3
        var wave = Data("RIFF".utf8)
        append(UInt32(36 + byteCount), to: &wave)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16), to: &wave)
        append(UInt16(1), to: &wave)
        append(UInt16(2), to: &wave)
        append(UInt32(48_000), to: &wave)
        append(UInt32(48_000 * 6), to: &wave)
        append(UInt16(6), to: &wave)
        append(UInt16(24), to: &wave)
        wave.append(contentsOf: "data".utf8)
        append(UInt32(byteCount), to: &wave)
        wave.append(Data(count: byteCount))
        try wave.write(to: url)

        let result = try await MediaMetadataReader.read(url)
        XCTAssertTrue(result.videos.isEmpty)
        XCTAssertEqual(result.audios.count, 1)
        let format = try XCTUnwrap(result.audios.first?.formats.first)
        XCTAssertEqual(format.codec, "lpcm")
        XCTAssertEqual(format.channelCount, 2)
        XCTAssertEqual(format.sampleRate, 48_000)
        XCTAssertEqual(format.bitsPerChannel, 24)
    }

    func testVideoFormatKeepsColorTagsAndUnknownBitDepth() throws {
        var description: CMVideoFormatDescription?
        let colorTags = [
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction as String: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        ]
        XCTAssertEqual(CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_HEVC,
            width: 1920, height: 1080, extensions: colorTags as CFDictionary,
            formatDescriptionOut: &description
        ), noErr)
        let format = MediaMetadataReader.videoFormat(try XCTUnwrap(description))
        XCTAssertEqual(format.codec, "hvc1")
        XCTAssertEqual(format.dimensions?.width, 1920)
        XCTAssertEqual(format.dimensions?.height, 1080)
        XCTAssertEqual(format.colorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(format.transferFunction, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        XCTAssertEqual(format.yCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String)
        XCTAssertNil(format.bitDepth)
        XCTAssertNil(format.dolbyVisionProfile)
    }

    func testOrientationReadsTrackTransform() {
        let portrait = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        XCTAssertEqual(MediaMetadata.Orientation(portrait)?.degrees, 90)
        XCTAssertEqual(MediaMetadata.Orientation(portrait)?.mirrored, false)
        let reflected = CGAffineTransform(scaleX: -1, y: 1)
        XCTAssertEqual(MediaMetadata.Orientation(reflected)?.degrees, 0)
        XCTAssertEqual(MediaMetadata.Orientation(reflected)?.mirrored, true)
        XCTAssertNil(MediaMetadata.Orientation(.init(scaleX: 0, y: 0)))
    }

    func testFolderListsSupportedRegularFilesInUTF8Order() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nested = folder.appending(path: "B")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        for path in ["signed.MOV", "B/reference.mp4", "A.mp4", ".hidden.mov", "proxy.lrf"] {
            try Data().write(to: folder.appending(path: path))
        }
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "alias.mov"),
                                                  withDestinationURL: folder.appending(path: "signed.MOV"))
        XCTAssertEqual(try MediaFolder.files(in: folder, id: UUID()).map(\.relativePath),
                       ["A.mp4", "B/reference.mp4", "signed.MOV"])
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
