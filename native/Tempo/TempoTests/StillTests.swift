import AVFoundation
import XCTest
@testable import Tempo

/// Photos, colours, words and transitions, read back from an exported film.
final class StillTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func photo(_ width: Int, _ height: Int) throws -> URL {
        let url = folder.appending(path: "\(width)x\(height).png")
        let image = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        try CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return url
    }

    /// Red, green and blue in the middle of a frame, or at another place given from 0 to 1.
    private func pixel(_ image: CGImage, _ x: Double = 0.5, _ y: Double = 0.5) -> [Int] {
        var data = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -Double(image.width) * x, y: -Double(image.height) * (1 - y), width: Double(image.width), height: Double(image.height)))
        return data.prefix(3).map(Int.init)
    }

    func testStillsTitlesAndTransitionsReachTheExportedFilm() async throws {
        let clip = folder.appending(path: "clip.mov")
        try await writeTestClip(to: clip, sampleTicks: Array(0..<60), endTick: 60)
        let span = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        let file = MediaFile(url: clip, relativePath: "clip.mov")
        let red = Still(content: .photo(try photo(1600, 900), .init(look: .full, motion: .still), .init(), caption: nil, .sans), frames: 60)
        let white = Still(content: .color("ffffff"), frames: 60)
        let words = Still(content: .title("██████████", detail: nil, .sans), frames: 90)
        let shots = [
            TimelineShot(still: red, title: words),
            TimelineShot(still: white, transition: .init(kind: .dissolve, frames: 30)),
            TimelineShot(file: file, trim: try XCTUnwrap(SlipTrim(playableRange: span, frameCount: 60, startFrame: 30)), transition: .init(kind: .black, frames: 30)),
            TimelineShot(still: white)
        ]
        let destination = folder.appending(path: "film.mp4")
        try await MP4Exporter.export(ExportSnapshot(access: [], shots: shots, soundtrack: .init(), effects: .init()), to: destination) { _ in }

        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 4, accuracy: 0.02)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 960, height: 540)
        func frame(_ index: Int64) async throws -> CGImage { try await generator.image(at: RenderPlan.time(atFrame: index)).image }

        let first = pixel(try await frame(20), 0.95, 0.05)
        XCTAssertGreaterThan(first[0], 200)
        XCTAssertLessThan(first[1], 60)
        // Half way through the dissolve the photo is half gone.
        let mixed = pixel(try await frame(60), 0.95, 0.05)
        XCTAssertGreaterThan(mixed[0], 200)
        XCTAssertTrue((70...200).contains(mixed[1]), "\(mixed)")
        let plain = pixel(try await frame(95), 0.95, 0.05)
        XCTAssertGreaterThan(plain.min() ?? 0, 240, "\(plain)")
        // The cut to the clip goes through black.
        let black = pixel(try await frame(120), 0.95, 0.05)
        XCTAssertLessThan(black.max() ?? 255, 30, "\(black)")
        // A hard cut shows the next picture from its very first frame.
        let last = pixel(try await frame(179), 0.95, 0.05), next = pixel(try await frame(180), 0.95, 0.05)
        XCTAssertLessThan(last.max() ?? 255, 240)
        XCTAssertGreaterThan(next.min() ?? 0, 240)
        // The words lie over the photo, and fade in.
        let middle = try await frame(45), start = try await frame(0)
        var changed = false
        for y in stride(from: 0.3, through: 0.9, by: 0.02) where pixel(middle, 0.08, y)[1] > 120 { changed = true }
        XCTAssertTrue(changed, "title is not visible")
        for y in stride(from: 0.3, through: 0.9, by: 0.02) { XCTAssertLessThan(pixel(start, 0.08, y)[1], 100) }
    }

    func testGalleryKeepsTheWholePhotoOnBlack() throws {
        let still = Still(content: .photo(try photo(900, 1600), .init(look: .gallery, motion: .still), .init(), caption: "2026.10.08", .mono), frames: 60)
        let image = try StillPainter(still).image(at: 0)
        let picture = try XCTUnwrap(CIContext().createCGImage(image, from: CGRect(origin: .zero, size: StillPainter.size)))
        XCTAssertGreaterThan(pixel(picture)[0], 180)
        XCTAssertLessThan(pixel(picture, 0.05, 0.5).max() ?? 255, 30)
    }
}
