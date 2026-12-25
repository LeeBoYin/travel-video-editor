import Accelerate
import AVFoundation
import CryptoKit
import Vision

/// What analysis found in one video. Kept in Caches, so it can be made again at any time.
struct Insight: Codable, Equatable, Sendable {
    /// Part of a long shot in which the picture stays about the same. Seconds in the video.
    struct Part: Codable, Equatable, Sendable {
        var start: Double
        var end: Double
        var tags: [String]
        /// Much of the picture is burnt out or black.
        var harsh = false
        /// The camera is held still or moves evenly.
        var steady = false
    }

    enum Stage: Int, Codable, Comparable, Sendable {
        /// One picture was looked at.
        case glance
        /// Every second was looked at.
        case full
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    static let current = 2
    var version = Self.current
    var stage: Stage
    var parts: [Part]
    /// Vision feature prints of some pictures, to find shots that look alike.
    var prints: [Data]
    /// The model's words for the middle picture. Drafts only.
    var title: String?
    var summary: String?
    /// How loud it mostly is, in decibels. Nil without sound.
    var loudness: Double?
    /// Asked already, whether or not anything useful came back.
    var described: Bool?

    /// Among 184 clips from mountain walks, loud ones lie above -32 and all others below -39.
    var isLoud: Bool { (loudness ?? -100) > -35 }
    /// A waterfall is loud too, so it also has to look like a cable car.
    var isNoisy: Bool { isLoud && tags(from: parts.first?.start ?? 0, to: parts.last?.end ?? 0).contains(Looking.cabin) }

    /// Shots closer than this are nearly identical. Tried on several hundred clips from mountain walks.
    static let alike: Float = 0.3

    static func distance(_ a: Data, _ b: Data) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        return a.withUnsafeBytes { x in
            b.withUnsafeBytes { y in
                var sum: Float = 0
                vDSP_distancesq(x.bindMemory(to: Float.self).baseAddress!, 1, y.bindMemory(to: Float.self).baseAddress!, 1,
                                &sum, vDSP_Length(a.count / 4))
                return sum.squareRoot()
            }
        }
    }

    func isAlike(_ other: Insight) -> Bool {
        prints.contains { print in other.prints.contains { Self.distance(print, $0) < Self.alike } }
    }

    /// Tags of a piece of the video: those that hold for a good part of it.
    func tags(from start: Double, to end: Double) -> [String] {
        var share: [String: Double] = [:], order: [String] = []
        let length = max(end - start, 0.001)
        for part in parts {
            let common = min(end, part.end) - max(start, part.start)
            guard common > 0 else { continue }
            for tag in part.tags {
                if share[tag] == nil { order.append(tag) }
                share[tag, default: 0] += common / length
            }
        }
        return order.filter { share[$0]! >= 0.3 }
    }
}

/// Reads and writes insights in Caches. A file is known by its name and size, wherever it is.
struct InsightCache: Sendable {
    var folder = URL.cachesDirectory.appending(path: "Tempo/Insights")

    private func place(_ file: MediaFile) -> URL {
        let text = "\(file.url.lastPathComponent)|\(file.fileSize ?? 0)"
        let name = SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: name + ".plist")
    }

    func load(_ file: MediaFile) -> Insight? {
        guard let data = try? Data(contentsOf: place(file)),
              var insight = try? PropertyListDecoder().decode(Insight.self, from: data) else { return nil }
        // The first version did not listen. Its words are still good.
        if insight.version == 1 { (insight.version, insight.stage) = (Insight.current, .glance) }
        return insight.version == Insight.current ? insight : nil
    }

    func save(_ insight: Insight, for file: MediaFile) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? encoder.encode(insight).write(to: place(file), options: .atomic)
    }
}

/// Looks at pictures with Vision, on this Mac only.
enum Looking {
    enum Failure: Error { case unreadable }

    /// What one picture shows.
    struct Look {
        var time: Double
        var person = false
        var labels: [String: Float] = [:]
        var print = Data()
        var bright = 0.0
        var dark = 0.0

        func strength(_ names: Set<String>) -> Float { names.compactMap { labels[$0] }.max() ?? 0 }
    }

    /// How the picture moved between two moments, in widths of the picture.
    struct Motion {
        var time: Double
        var x: Double
        var y: Double
        var scale: Double
    }

    private enum Camera: Equatable { case still, shaken, left, right, up, down, closer, away }

    /// Only labels that held up on real footage. Water and hills are hints, people are reliable.
    private static let scenes: [(tag: String, names: Set<String>, least: Float)] = [
        ("水", ["water", "water_body", "creek", "river", "waterways", "waterfall", "lake"], 0.6),
        ("水", ["ocean", "sea"], 0.5),
        ("森林", ["forest", "foliage", "tree", "evergreen", "wood_natural"], 0.6),
        ("山景", ["hill", "mountain", "volcano"], 0.5),
        (cabin, ["cableway", "chairlift"], 0.4)
    ]
    static let cabin = "纜車"
    static let person = "人物"
    static let lengthy = "冗長"

    // MARK: One picture

    static func picture(of video: OriginalVideo, at time: CMTime, size: CGFloat, slack: Double = 1) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: video.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size, height: size)
        generator.dynamicRangePolicy = .forceSDR
        generator.requestedTimeToleranceBefore = CMTime(seconds: slack, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: slack, preferredTimescale: 600)
        return try await generator.image(at: time).image
    }

    static func glance(at video: OriginalVideo) async throws -> Insight {
        guard let whole = video.span else { throw Failure.unreadable }
        let middle = whole.start + CMTimeMultiplyByFloat64(whole.duration, multiplier: 0.5)
        let look = look(VNImageRequestHandler(cgImage: try await picture(of: video, at: middle, size: 640)), at: middle.seconds)
        return Insight(stage: .glance, parts: [.init(start: whole.start.seconds, end: whole.end.seconds, tags: tags(of: [look]))],
                       prints: [look.print])
    }

    private static func look(_ handler: VNImageRequestHandler, at time: Double) -> Look {
        let scene = VNClassifyImageRequest(), people = VNDetectHumanRectanglesRequest(), print = VNGenerateImageFeaturePrintRequest()
        people.upperBodyOnly = false
        try? handler.perform([scene, people, print])
        var look = Look(time: time)
        look.labels = Dictionary((scene.results ?? []).filter { $0.confidence > 0.1 }.map { ($0.identifier, $0.confidence) }) { first, _ in first }
        look.person = (people.results ?? []).contains { $0.confidence > 0.4 } || look.strength(["people", "adult"]) > 0.5
        if let result = print.results?.first, result.elementType == .float { look.print = result.data }
        return look
    }

    private static func tags(of looks: [Look]) -> [String] {
        var tags: [String] = []
        if Double(looks.count(where: \.person)) >= 0.4 * Double(looks.count) { tags.append(person) }
        for scene in scenes where !tags.contains(scene.tag) {
            let strengths = looks.map { $0.strength(scene.names) }.sorted()
            if strengths[strengths.count / 2] > scene.least { tags.append(scene.tag) }
        }
        return tags
    }

    /// Measures of one picture that say what kind of view it is.
    struct View: Equatable, Sendable {
        var hills = 0.0, sky = 0.0, water = 0.0
        /// Height of the tallest person, as a part of the picture.
        var person = 0.0
        /// How much of the picture is orange or red.
        var warm = 0.0
    }

    static func view(_ image: CGImage) -> View {
        let scene = VNClassifyImageRequest(), people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        try? VNImageRequestHandler(cgImage: image).perform([scene, people])
        let labels = Dictionary((scene.results ?? []).map { ($0.identifier, Double($0.confidence)) }) { first, _ in first }
        func strength(_ names: String...) -> Double { names.compactMap { labels[$0] }.max() ?? 0 }
        return View(hills: strength("hill", "mountain"), sky: strength("sky", "blue_sky", "cloudy"),
                    water: strength("water", "water_body", "lake"),
                    person: (people.results ?? []).filter { $0.confidence > 0.4 }.map { Double($0.boundingBox.height) }.max() ?? 0,
                    warm: warmth(image))
    }

    private static func warmth(_ image: CGImage) -> Double {
        let (width, height) = (48, 27)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        let warm = stride(from: 0, to: pixels.count, by: 4).count { index in
            let (r, g, b) = (Double(pixels[index]) / 255, Double(pixels[index + 1]) / 255, Double(pixels[index + 2]) / 255)
            let high = max(r, g, b), spread = high - min(r, g, b)
            guard high > 0.3, spread > 0.45 * high, r == high else { return false }
            let hue = (g - b) / spread / 6
            return hue < 0.085 && hue > -0.04
        }
        return Double(warm) / Double(width * height)
    }

    // MARK: Every second

    /// Clips longer than this are sampled instead of read through.
    private static let longest = 180.0

    static func study(_ video: OriginalVideo) async throws -> Insight {
        guard let whole = video.span else { throw Failure.unreadable }
        let (looks, motion) = whole.duration.seconds > longest ? (try await sample(video, whole), []) : try read(video, whole)
        guard !looks.isEmpty else { throw Failure.unreadable }
        return Insight(stage: .full, parts: parts(looks, motion, whole.start.seconds..<whole.end.seconds), prints: prints(looks))
    }

    private static func prints(_ looks: [Look]) -> [Data] {
        let step = max(1, Int((Double(looks.count) / 10).rounded(.up)))
        return stride(from: 0, to: looks.count, by: step).map { looks[$0].print }.filter { !$0.isEmpty }
    }

    private static func sample(_ video: OriginalVideo, _ whole: CMTimeRange) async throws -> [Look] {
        let step = max(3, whole.duration.seconds / 240)
        var looks: [Look] = []
        for second in stride(from: whole.start.seconds, to: whole.end.seconds, by: step) {
            try Task.checkCancellation()
            guard let image = try? await picture(of: video, at: CMTime(seconds: second, preferredTimescale: 600), size: 640) else { continue }
            looks.append(look(VNImageRequestHandler(cgImage: image), at: second))
        }
        return looks
    }

    private static func read(_ video: OriginalVideo, _ whole: CMTimeRange) throws -> ([Look], [Motion]) {
        let reader = try AVAssetReader(asset: video.asset)
        reader.timeRange = whole
        let size = video.geometry.naturalSize, transform = video.geometry.preferredTransform
        let width = 640, height = max(2, Int((640 * size.height / max(size.width, 1) / 2).rounded()) * 2)
        let output = AVAssetReaderTrackOutput(track: video.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let angle = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        let upright: CGImagePropertyOrientation = angle == 90 ? .right : angle == -90 ? .left : abs(angle) == 180 ? .down : .up

        var looks: [Look] = [], motion: [Motion] = [], last: CVPixelBuffer?, moved = -1.0, looked = -10.0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            autoreleasepool {
                guard let picture = sample.imageBuffer else { return }
                let time = sample.presentationTimeStamp.seconds
                if time - moved >= 0.095 || moved < 0 {
                    if let last, let next = move(from: last, to: picture, at: time) { motion.append(next) }
                    last = picture
                    moved = time
                }
                if time - looked >= 0.99 {
                    var next = look(VNImageRequestHandler(cvPixelBuffer: picture, orientation: upright), at: time)
                    (next.bright, next.dark) = light(picture)
                    looks.append(next)
                    looked = time
                }
            }
        }
        if reader.status == .failed { throw reader.error ?? Failure.unreadable }
        return (looks, motion)
    }

    private static func move(from last: CVPixelBuffer, to next: CVPixelBuffer, at time: Double) -> Motion? {
        let request = VNHomographicImageRegistrationRequest(targetedCVPixelBuffer: next)
        try? VNImageRequestHandler(cvPixelBuffer: last).perform([request])
        guard let warp = request.results?.first?.warpTransform else { return nil }
        let width = Float(CVPixelBufferGetWidth(next)), height = Float(CVPixelBufferGetHeight(next))
        func place(_ x: Float, _ y: Float) -> SIMD2<Double> {
            let moved = warp * SIMD3<Float>(x, y, 1)
            return SIMD2(Double(moved.x / moved.z), Double(moved.y / moved.z))
        }
        let center = place(width / 2, height / 2), side = place(width / 2 + 100, height / 2) - center
        let motion = Motion(time: time, x: (center.x - Double(width / 2)) / Double(width), y: (center.y - Double(height / 2)) / Double(width),
                            scale: hypot(side.x, side.y) / 100)
        return (0.7..<1.4).contains(motion.scale) && abs(motion.x) < 0.5 ? motion : nil
    }

    /// Shares of the picture that are burnt out and black.
    private static func light(_ picture: CVPixelBuffer) -> (Double, Double) {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(picture)?.assumingMemoryBound(to: UInt8.self) else { return (0, 0) }
        let row = CVPixelBufferGetBytesPerRow(picture)
        var bright = 0, dark = 0, count = 0
        for y in stride(from: 0, to: CVPixelBufferGetHeight(picture), by: 4) {
            for x in stride(from: 0, to: CVPixelBufferGetWidth(picture), by: 4) {
                let pixel = base + y * row + x * 4
                let value = (Int(pixel[0]) * 18 + Int(pixel[1]) * 183 + Int(pixel[2]) * 55) >> 8
                count += 1
                if value >= 250 { bright += 1 }
                if value <= 12 { dark += 1 }
            }
        }
        return (Double(bright) / Double(max(count, 1)), Double(dark) / Double(max(count, 1)))
    }

    // MARK: Sound

    /// How loud it mostly is, in decibels below full scale, where voices are. Nil without sound.
    static func loudness(of video: OriginalVideo) async throws -> Double? {
        guard let track = try await video.asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader = try AVAssetReader(asset: video.asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1
        ])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { if reader.status == .reading { reader.cancelReading() } }
        // Between 200 and 3400 Hz, so wind on the microphone counts for less.
        let low = 1 - exp(-2 * Float.pi * 200 / 16_000), high = 1 - exp(-2 * Float.pi * 3400 / 16_000)
        var slow: Float = 0, band: Float = 0, energy: Float = 0, count = 0, levels: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try sample.dataBuffer?.withContiguousStorage { bytes in
                for value in bytes.bindMemory(to: Float.self) {
                    slow += low * (value - slow)
                    band += high * (value - slow - band)
                    energy += band * band
                    count += 1
                    if count == 640 {
                        levels.append(10 * log10(Double(energy) / 640 + 1e-12))
                        (energy, count) = (0, 0)
                    }
                }
            }
        }
        return levels.count < 10 ? nil : median(levels)
    }

    // MARK: Parts

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    private static func spread(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(max(values.count, 1))
        return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(max(values.count, 1))).squareRoot()
    }

    private static func camera(_ motion: [Motion], around time: Double) -> Camera {
        let near = motion.filter { $0.time >= time && $0.time < time + 1 }
        guard near.count >= 4 else { return .still }
        let rate = 1 / max(median(zip(near, near.dropFirst()).map { $1.time - $0.time }), 0.01)
        let x = median(near.map(\.x)) * rate, y = median(near.map(\.y)) * rate, zoom = median(near.map { log($0.scale) }) * rate
        let shake = hypot(spread(near.map(\.x)), spread(near.map(\.y))) * rate.squareRoot()
        let pan = max(abs(x), abs(y))
        if shake > 0.03, pan < 3 * shake { return .shaken }
        if pan > 0.035 { return abs(x) >= abs(y) ? (x > 0 ? .right : .left) : (y > 0 ? .up : .down) }
        if abs(zoom) > 0.03 { return zoom < 0 ? .closer : .away }
        return .still
    }

    private static func most(_ cameras: ArraySlice<Camera>) -> Camera {
        cameras.max { a, b in cameras.count { $0 == a } < cameras.count { $0 == b } } ?? .still
    }

    private static func parts(_ looks: [Look], _ motion: [Motion], _ whole: Range<Double>) -> [Insight.Part] {
        let count = looks.count
        let raw = looks.map { camera(motion, around: $0.time) }
        let cameras = raw.indices.map { count > 2 ? most(raw[max(0, $0 - 1)..<min(count, $0 + 2)]) : raw[$0] }
        var cuts = [0]
        for index in looks.indices.dropFirst() {
            guard index - cuts[cuts.count - 1] >= 3, count - index >= 3 else { continue }
            let turned = cameras[index] != cameras[index - 1] && cameras[index..<(index + 3)].allSatisfy { $0 == cameras[index] }
                && cameras[(index - 3)..<index].allSatisfy { $0 == cameras[index - 1] }
            if turned || Insight.distance(looks[index].print, looks[index - 1].print) > 0.6
                || Insight.distance(looks[index].print, looks[cuts[cuts.count - 1] + 1].print) > 0.75 { cuts.append(index) }
        }
        return zip(cuts, cuts.dropFirst() + [count]).map { first, next in
            let own = Array(looks[first..<next]), start = first == 0 ? whole.lowerBound : looks[first].time
            let end = next < count ? looks[next].time : whole.upperBound
            var part = Insight.Part(start: start, end: end, tags: tags(of: own))
            let held = most(cameras[first..<next])
            let change = own.map { Insight.distance($0.print, own[0].print) }.max() ?? 0
            if !motion.isEmpty, end - start >= 10, change < 0.4, held == .still { part.tags.append(lengthy) }
            part.harsh = own.contains { $0.bright > 0.05 } || median(own.map(\.dark)) > 0.6
            part.steady = !motion.isEmpty && held != .shaken && !part.harsh
            return part
        }
    }
}

private extension OriginalVideo {
    var span: CMTimeRange? { playableTimeRanges.max { $0.duration < $1.duration } }
}
