import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import ImageIO
import VideoToolbox

/// A picture that is not a video: a photo with its style and words, a plain colour, or a chapter title.
/// Drawn the same way for the small preview, the film and the export.
struct Still: Hashable {
    enum Content: Hashable {
        case photo(URL, Project.PhotoStyle, Project.Portrait, caption: String?, Project.CaptionFont)
        case color(String)
        /// Text on a clear background, laid over the picture below.
        case title(String, detail: String?, Project.CaptionFont)
    }

    var content: Content
    var frames: Int64

    /// Pictures before and after the shot for a dissolve. The longest one takes 45 on each side.
    static let handle: Int64 = 45
    var isTitle: Bool { if case .title = content { true } else { false } }
    private var total: Int64 { isTitle ? frames : frames + 2 * Self.handle }

    /// Names the finished file. Another size or date of the photo makes a new one.
    var key: String {
        var text = "v2|\(content)|\(frames)"
        if case .photo(let url, _, _, _, _) = content {
            let facts = try? FileManager.default.attributesOfItem(atPath: url.path)
            text += "|\(facts?[.size] ?? 0)|\((facts?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var length: Int64 { total }

    static let titleFade: Int64 = 24

    /// False for a picture that looks the same as the one before it.
    func changes(at frame: Int64) -> Bool {
        switch content {
        case .photo(_, let style, _, _, _): style.motion != .still
        case .color: false
        case .title: frame <= Self.titleFade || frame >= frames - 1 - Self.titleFade
        }
    }
}

/// Draws stills. Loading the photo once keeps the frames of a moving one quick.
struct StillPainter {
    static let size = RenderPlan.renderSize
    private static let canvas = CGRect(origin: .zero, size: size)
    private static let paper = CIColor(red: 0.965, green: 0.955, blue: 0.935)
    private static let dark = CIColor(red: 12 / 255, green: 13 / 255, blue: 16 / 255)

    private let still: Still
    private let photo: CIImage?
    private let base: CIImage?
    private let words: CIImage?

    init(_ still: Still) throws {
        self.still = still
        switch still.content {
        case .color:
            (photo, base, words) = (nil, nil, nil)
        case .title(let title, let detail, let font):
            (photo, base) = (nil, nil)
            words = Self.title(title, detail, font)
        case let .photo(url, style, portrait, caption, font):
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 6000, kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
            let photo = CIImage(cgImage: image)
            self.photo = photo
            let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
            let framed = style.look == .print || style.look == .polaroid
            let text = style.look == .full || caption?.isEmpty != false ? nil : caption
            words = text.map { Self.text($0, font, size: 58, color: framed ? NSColor(white: 0.18, alpha: 1) : NSColor(white: 0.86, alpha: 1)) }
            base = Self.compose(photo, style, portrait, words)
        }
    }

    /// `progress` runs from 0 to 1 through the visible frames and a little beyond on both sides.
    func image(at progress: Double) -> CIImage {
        switch still.content {
        case .color(let hex):
            return CIImage(color: CIColor(cgColor: NSColor(hex: hex).cgColor)).cropped(to: Self.canvas)
        case .title:
            let frame = progress * Double(still.frames), fade = Double(Still.titleFade)
            let level = min(1, max(0, min(frame / fade, (Double(still.frames - 1) - frame) / fade)))
            return (words ?? .empty()).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: level, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: level, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: level, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: level)
            ]).composited(over: CIImage(color: .clear)).cropped(to: Self.canvas)
        case .photo(_, let style, _, _, _):
            guard let base else { return CIImage(color: Self.dark).cropped(to: Self.canvas) }
            // A gallery picture barely breathes, a full one drifts.
            let amount = style.look == .full ? 0.06 : 0.02
            var scale = 1.0, shift = 0.0
            switch style.motion {
            case .zoomIn: scale = 1 + amount * progress
            case .zoomOut: scale = 1 + amount * (1 - progress)
            case .pan:
                scale = 1 + amount
                shift = Self.size.width * amount / 2 * (1 - 2 * progress) * 0.9
            case .still: break
            }
            scale = max(1, scale)
            guard scale != 1 || shift != 0 else { return base }
            let center = CGPoint(x: Self.size.width / 2, y: Self.size.height / 2)
            return base.transformed(by: .init(translationX: -center.x, y: -center.y)
                .concatenating(.init(scaleX: scale, y: scale))
                .concatenating(.init(translationX: center.x + shift, y: center.y)), highQualityDownsample: true)
                .composited(over: CIImage(color: Self.dark)).cropped(to: Self.canvas)
        }
    }

    // MARK: Layout

    private static func compose(_ photo: CIImage, _ style: Project.PhotoStyle, _ portrait: Project.Portrait, _ words: CIImage?) -> CIImage {
        let black = CIImage(color: .black).cropped(to: canvas), wall = CIImage(color: dark).cropped(to: canvas)
        let size = photo.extent.size
        func placed(in box: CGRect) -> CIImage {
            photo.transformed(by: .init(translationX: -photo.extent.minX, y: -photo.extent.minY)
                .concatenating(.init(scaleX: box.width / size.width, y: box.height / size.height))
                .concatenating(.init(translationX: box.minX, y: box.minY)), highQualityDownsample: true).cropped(to: box)
        }
        func fitted(_ area: CGRect) -> CGRect {
            let scale = min(area.width / size.width, area.height / size.height)
            let fit = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            return CGRect(x: (area.midX - fit.width / 2).rounded(), y: (area.midY - fit.height / 2).rounded(), width: fit.width, height: fit.height)
        }
        switch style.look {
        case .full:
            if size.height > size.width, portrait.fill != .crop {
                let inside = placed(in: fitted(canvas))
                guard portrait.fill == .blur else { return inside.composited(over: black) }
                return inside.composited(over: backdrop(photo))
            }
            let scale = max(canvas.width / size.width, canvas.height / size.height)
            let full = CGSize(width: size.width * scale, height: size.height * scale)
            let offset = size.height > size.width ? portrait.offset : 0.5
            // Core Image counts from the bottom, people from the top.
            return placed(in: CGRect(x: (canvas.width - full.width) / 2, y: (canvas.height - full.height) * (1 - offset),
                                     width: full.width, height: full.height)).cropped(to: canvas)
        case .gallery:
            let room: CGFloat = words == nil ? 170 : 290
            let box = fitted(CGRect(x: 240, y: room, width: canvas.width - 480, height: canvas.height - room - 170))
            var result = wall
            if style.line {
                result = CIImage(color: paper).cropped(to: box.insetBy(dx: -14, dy: -14)).composited(over: result)
                result = wall.cropped(to: box.insetBy(dx: -12, dy: -12)).composited(over: result)
            }
            result = placed(in: box).composited(over: result)
            return words.map { center($0, at: box.minY - 100).composited(over: result) } ?? result
        case .print, .polaroid:
            let side: CGFloat = style.look == .print ? 44 : 60
            let bottom: CGFloat = style.look == .polaroid ? 230 : words == nil ? side : 150
            let area = CGRect(x: 260, y: 150 + bottom, width: canvas.width - 520, height: canvas.height - 300 - bottom - side)
            let box = fitted(area)
            let sheet = CGRect(x: box.minX - side, y: box.minY - bottom, width: box.width + 2 * side, height: box.height + bottom + side)
            let shadow = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.75)).cropped(to: sheet.offsetBy(dx: 0, dy: -18))
                .composited(over: CIImage(color: .clear).cropped(to: canvas))
                .applyingGaussianBlur(sigma: 34).cropped(to: canvas)
            var result = CIImage(color: paper).cropped(to: sheet).composited(over: shadow).composited(over: wall)
            result = placed(in: box).composited(over: result)
            return words.map { center($0, at: sheet.minY + bottom / 2).composited(over: result) } ?? result
        }
    }

    /// The picture itself, enlarged and out of focus, behind a tall one.
    static func backdrop(_ image: CIImage, size: CGSize = size) -> CIImage {
        let extent = image.extent, area = CGRect(origin: .zero, size: size)
        let scale = max(size.width / extent.width, size.height / extent.height) * 1.1
        return image.transformed(by: .init(translationX: -extent.midX, y: -extent.midY)
            .concatenating(.init(scaleX: scale, y: scale)).concatenating(.init(translationX: area.midX, y: area.midY)))
            .clampedToExtent().applyingGaussianBlur(sigma: size.width / 48).cropped(to: area)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.06, kCIInputSaturationKey: 0.9])
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.7])
    }

    private static func center(_ words: CIImage, at y: CGFloat) -> CIImage {
        words.transformed(by: .init(translationX: (canvas.midX - words.extent.midX).rounded(), y: (y - words.extent.midY).rounded()))
    }

    // MARK: Words

    static func font(_ font: Project.CaptionFont, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        switch font {
        case .sans: return system
        case .mono: return .monospacedSystemFont(ofSize: size, weight: weight)
        case .serif:
            let serif = system.fontDescriptor.withDesign(.serif) ?? system.fontDescriptor
            return NSFont(descriptor: serif.addingAttributes([.cascadeList: [NSFontDescriptor(name: "Songti TC", size: size)]]), size: size) ?? system
        }
    }

    private static func text(_ text: String, _ font: Project.CaptionFont, size: CGFloat, color: NSColor,
                             weight: NSFont.Weight = .regular, tracking: CGFloat = 2, shadow: Bool = false) -> CIImage {
        var attributes: [NSAttributedString.Key: Any] = [.font: Self.font(font, size: size, weight: weight), .foregroundColor: color, .kern: tracking]
        if shadow {
            let soft = NSShadow()
            soft.shadowColor = NSColor(white: 0, alpha: 0.55)
            soft.shadowBlurRadius = size * 0.28
            attributes[.shadow] = soft
        }
        let string = NSAttributedString(string: text, attributes: attributes)
        let limit = canvas.width - 480, margin = size
        let box = string.boundingRect(with: CGSize(width: limit, height: size * 5), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let width = Int(box.width.rounded(.up) + 2 * margin), height = Int(box.height.rounded(.up) + 2 * margin)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .empty() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        string.draw(with: CGRect(x: margin, y: margin, width: box.width.rounded(.up), height: box.height.rounded(.up)),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { CIImage(cgImage: $0) } ?? .empty()
    }

    /// Lower left, clear of the middle of the picture.
    private static func title(_ title: String, _ detail: String?, _ font: Project.CaptionFont) -> CIImage {
        let name = text(title, font, size: 150, color: .white, weight: font == .serif ? .regular : .medium, tracking: 6, shadow: true)
        var result = CIImage(color: .clear).cropped(to: canvas)
        var y: CGFloat = 230
        if let detail, !detail.isEmpty {
            let line = text(detail, font, size: 62, color: NSColor(white: 1, alpha: 0.88), tracking: 4, shadow: true)
            result = line.transformed(by: .init(translationX: 240 - 62, y: y - 62)).composited(over: result)
            y += line.extent.height - 2 * 62 + 30
        }
        return name.transformed(by: .init(translationX: 240 - 150, y: y - 150)).composited(over: result).cropped(to: canvas)
    }
}

extension NSColor {
    convenience init(hex: String) {
        let value = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        self.init(srgbRed: CGFloat(value >> 16 & 0xff) / 255, green: CGFloat(value >> 8 & 0xff) / 255, blue: CGFloat(value & 0xff) / 255, alpha: 1)
    }

    var hex: String {
        guard let color = usingColorSpace(.sRGB) else { return "000000" }
        return [color.redComponent, color.greenComponent, color.blueComponent]
            .map { String(format: "%02x", Int((min(max($0, 0), 1) * 255).rounded())) }.joined()
    }
}

/// Turns stills and blurred backgrounds into small video files, so the film and the export treat them like footage.
/// The files live in Caches and can be made again at any time.
actor StillStore {
    static let shared = StillStore()

    enum Failure: LocalizedError {
        case writing
        var errorDescription: String? { "無法產生照片或字卡的畫面。" }
    }

    private let folder: URL
    private var running: [String: Task<URL, Error>] = [:]
    private let context = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh])
    private static let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!

    init(folder: URL = .cachesDirectory.appending(path: "Tempo/Stills")) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // What was not used for two weeks goes.
        let old = Date.now.addingTimeInterval(-14 * 86_400)
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < old {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func make(_ key: String, _ write: @escaping @Sendable (URL) async throws -> Void) async throws -> URL {
        let target = folder.appending(path: key + ".mov")
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: target.path)
            return target
        }
        if let task = running[key] { return try await task.value }
        let draft = folder.appending(path: UUID().uuidString + ".part.mov")
        let task = Task {
            defer { try? FileManager.default.removeItem(at: draft) }
            try await write(draft)
            try FileManager.default.moveItem(at: draft, to: target)
            return target
        }
        running[key] = task
        defer { running[key] = nil }
        return try await task.value
    }

    func video(of still: Still) async throws -> URL {
        let context = context
        return try await make(still.key) { url in
            let painter = try StillPainter(still)
            let writer = try PictureWriter(url: url, size: StillPainter.size, rate: 60, bitRate: 80_000_000, alpha: still.isTitle)
            var last: CVPixelBuffer?
            for frame in 0..<still.length {
                try Task.checkCancellation()
                // A shot may start at any picture up to the handle, and a cut needs one at its exact time.
                // After that a still one is held, which is far quicker to write.
                let fresh = last == nil || still.changes(at: frame)
                guard fresh || (!still.isTitle && frame <= Still.handle) || frame % 60 == 0 else { continue }
                if fresh {
                    let place = Double(frame - (still.isTitle ? 0 : Still.handle)) / Double(max(1, still.frames - 1))
                    last = try writer.buffer { context.render(painter.image(at: place), to: $0, bounds: CGRect(origin: .zero, size: StillPainter.size),
                                                              colorSpace: Self.rec709) }
                }
                if let last { try await writer.append(last, frame: frame) }
            }
            try await writer.finish(frames: still.length)
        }
    }

    /// A blurred copy of a tall shot, small because nothing in it is sharp.
    func backdrop(of source: OriginalVideo, _ range: CMTimeRange, frames: Int64) async throws -> URL {
        let context = context, size = CGSize(width: 960, height: 540)
        let facts = try? FileManager.default.attributesOfItem(atPath: source.asset.url.path)
        let text = "b1|\(source.asset.url.path)|\(facts?[.size] ?? 0)|\(range.start.value)/\(range.start.timescale)|\(frames)"
        let key = SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return try await make(key) { url in
            let composition = AVMutableComposition()
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.writing }
            try track.insertTimeRange(range, of: source.track, at: .zero)
            // The system converts HDR here just as it does for the picture in front.
            let bounds = CGRect(origin: .zero, size: source.geometry.naturalSize).applying(source.geometry.preferredTransform)
            let scale = 480 / max(bounds.width, bounds.height)
            let small = CGSize(width: (bounds.width * scale / 2).rounded() * 2, height: (bounds.height * scale / 2).rounded() * 2)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(source.geometry.preferredTransform.concatenating(.init(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(.init(scaleX: scale, y: scale)), at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
            instruction.layerInstructions = [layer]
            let video = AVMutableVideoComposition()
            video.renderSize = small
            video.frameDuration = CMTime(value: 1, timescale: 30)
            video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            video.instructions = [instruction]
            let reader = try AVAssetReader(asset: composition)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
            output.videoComposition = video
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? Failure.writing }
            defer { if reader.status == .reading { reader.cancelReading() } }
            let writer = try PictureWriter(url: url, size: size, rate: 30, bitRate: 6_000_000, alpha: false)
            let count = (frames + 1) / 2
            var next = output.copyNextSampleBuffer(), last: CVPixelBuffer?
            for frame in 0..<count {
                try Task.checkCancellation()
                let time = CMTime(value: frame, timescale: 30)
                var fresh: CVImageBuffer?
                while let sample = next, sample.presentationTimeStamp <= time {
                    fresh = sample.imageBuffer ?? fresh
                    next = output.copyNextSampleBuffer()
                }
                if let fresh {
                    let image = StillPainter.backdrop(CIImage(cvImageBuffer: fresh), size: size)
                    last = try writer.buffer { context.render(image, to: $0, bounds: CGRect(origin: .zero, size: size), colorSpace: Self.rec709) }
                }
                guard let last else { throw reader.error ?? Failure.writing }
                try await writer.append(last, frame: frame)
            }
            try await writer.finish(frames: count)
        }
    }
}

/// Writes pictures at a steady rate, in the colours of the film.
private final class PictureWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let rate: CMTimeScale

    init(url: URL, size: CGSize, rate: CMTimeScale, bitRate: Int, alpha: Bool) throws {
        self.rate = rate
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var compression: [String: Any] = [AVVideoAverageBitRateKey: bitRate, AVVideoExpectedSourceFrameRateKey: rate]
        if !alpha { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: alpha ? AVVideoCodecType.hevcWithAlpha : .hevc,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: compression
        ])
        input.mediaTimeScale = rate * 10
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: alpha ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw StillStore.Failure.writing }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? StillStore.Failure.writing }
        writer.startSession(atSourceTime: .zero)
    }

    deinit { if writer.status == .writing { writer.cancelWriting() } }

    func buffer(_ draw: (CVPixelBuffer) -> Void) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw StillStore.Failure.writing
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        autoreleasepool { draw(buffer) }
        return buffer
    }

    func append(_ buffer: CVPixelBuffer, frame: Int64) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? StillStore.Failure.writing }
            try await Task.sleep(for: .milliseconds(1))
        }
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: frame, timescale: rate)) else {
            throw writer.error ?? StillStore.Failure.writing
        }
    }

    func finish(frames: Int64) async throws {
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: frames, timescale: rate))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? StillStore.Failure.writing }
    }
}
