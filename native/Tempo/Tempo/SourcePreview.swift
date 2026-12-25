import AVFoundation
import Observation
import os

private enum SourcePreviewError: LocalizedError {
    case missingVideo
    case sampleUnavailable

    var errorDescription: String? {
        switch self {
        case .missingVideo: "影片沒有可預覽的視訊區間"
        case .sampleUnavailable: "無法確認這個位置的來源影格"
        }
    }
}

struct SourcePreviewFrame {
    let image: CGImage
    let playableStart: CMTime
    let playableEnd: CMTime
    let requestedTime: CMTime
    let actualTime: CMTime
    let samplePTS: CMTime
    var continuousRange: CMTimeRange? = nil
}

protocol SourcePreviewReading: Sendable {
    func frame(at fraction: Double, exact: Bool) async throws -> SourcePreviewFrame
}

/// Work on the original asset off the UI actor. The folder stays readable
/// until the last in-flight operation releases its reader.
actor SourcePreviewReader: SourcePreviewReading {
    private let folder: URL
    private let file: URL
    private let imageLimit: CGFloat
    private let trimRange: CMTimeRange?
    private let window: CMTimeRange?
    private let proxy: MediaFile?
    private var access: MediaFolderAccess?
    private var original: OriginalVideo?

    init(folder: URL, file: URL, imageLimit: CGFloat, trimRange: CMTimeRange? = nil) {
        self.init(folder: folder, file: file, imageLimit: imageLimit, trimRange: trimRange, window: nil, proxy: nil)
    }

    /// Fractions cover only `window`. Approximate frames may come from the camera's proxy, exact ones never do.
    init(folder: URL, media: MediaFile, imageLimit: CGFloat, window: CMTimeRange?) {
        self.init(folder: folder, file: media.url, imageLimit: imageLimit, trimRange: nil, window: window,
                  proxy: media.proxy == nil ? nil : media)
    }

    /// Fractions count the output frames of an unbroken part, from its first to its last.
    init(folder: URL, media: MediaFile, imageLimit: CGFloat, trimRange: CMTimeRange) {
        self.init(folder: folder, file: media.url, imageLimit: imageLimit, trimRange: trimRange, window: nil,
                  proxy: media.proxy == nil ? nil : media)
    }

    private init(folder: URL, file: URL, imageLimit: CGFloat, trimRange: CMTimeRange?, window: CMTimeRange?,
                 proxy: MediaFile?) {
        self.trimRange = trimRange
        self.window = window
        self.proxy = proxy
        self.folder = folder
        self.file = file
        self.imageLimit = imageLimit
    }

    func frame(at fraction: Double, exact: Bool) async throws -> SourcePreviewFrame {
        try Task.checkCancellation()
        let video: OriginalVideo
        if let original {
            video = original
        } else {
            if access == nil { access = MediaFolderAccess(folder) }
            video = try await VideoCache.shared.video(at: file)
            try Task.checkCancellation()
            original = video
        }
        let timing = video.timing
        guard let start = timing.edits.first?.playbackRange.start,
              let end = timing.edits.last?.playbackRange.end else { throw SourcePreviewError.missingVideo }

        let requested: CMTime
        if let trimRange {
            guard timing.playableRanges.contains(trimRange),
                  let capacity = RenderPlan.wholeFrames(inSourceDuration: trimRange.duration),
                  capacity > 0 else { throw SourcePreviewError.missingVideo }
            // Recover the integer output tick before adding the exact edit offset.
            let frame = Int64((fraction * Double(capacity - 1)).rounded())
            requested = trimRange.start + RenderPlan.time(atFrame: frame)
        } else if let window {
            let tick = CMTime(value: 1, timescale: 600_000)
            let offset = CMTime(value: Int64((window.duration.seconds * fraction * 600_000).rounded()), timescale: 600_000)
            requested = max(window.start, min(window.end - tick, window.start + offset))
        } else {
            let offsetTicks = Int64(((end - start).seconds * fraction * 600_000).rounded())
            requested = min(end, start + CMTime(value: offsetTicks, timescale: 600_000))
        }
        // Skip empty edits. For a gap, choose the nearest playable boundary.
        guard let edit = timing.edit(atPlaybackTime: requested) ?? timing.edits.min(by: {
            distance(requested, to: $0.playbackRange) < distance(requested, to: $1.playbackRange)
        }) else { throw SourcePreviewError.missingVideo }
        let range = edit.playbackRange
        let tick = min(CMTime(value: 1, timescale: 600_000),
                       CMTimeMultiplyByRatio(range.duration, multiplier: 1, divisor: 2))
        let target = min(max(requested, range.start), range.end - tick)
        guard let expected = video.sample(at: target) else {
            throw SourcePreviewError.sampleUnavailable
        }
        var copy: OriginalVideo?
        if !exact, let proxy { copy = await VideoCache.shared.proxy(of: proxy) }

        let generator = AVAssetImageGenerator(asset: (copy ?? video).asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: imageLimit, height: imageLimit)
        let tolerance = CMTime(value: 1, timescale: 8)
        generator.requestedTimeToleranceBefore = exact ? .zero : min(tolerance, expected.start - range.start)
        generator.requestedTimeToleranceAfter = exact ? .zero : min(tolerance, range.end - tick - expected.start)
        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: expected.start)
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        let actualPTS: CMTime
        if result.actualTime == expected.start || copy != nil {
            actualPTS = expected.pts
        } else if !exact, range.containsTime(result.actualTime),
                  let actual = video.sample(at: result.actualTime),
                  actual.start == result.actualTime {
            actualPTS = actual.pts
        } else {
            throw SourcePreviewError.sampleUnavailable
        }
        return SourcePreviewFrame(image: result.image, playableStart: start, playableEnd: end,
                                  requestedTime: requested, actualTime: result.actualTime, samplePTS: actualPTS,
                                  continuousRange: timing.playableRanges.first { $0.containsTime(target) })
    }

    private func distance(_ time: CMTime, to range: CMTimeRange) -> CMTime {
        max(.zero, range.start - time, time - range.end)
    }
}

@MainActor
@Observable
final class SourcePreview {
    enum Surface: String {
        case thumbnail
        case preview
    }

    struct Request {
        let fraction: Double
        let exact: Bool
        let start: ContinuousClock.Instant
    }

    private static let signposter = OSSignposter(subsystem: "local.tempo.Tempo", category: "SourcePreview")

    private(set) var frame: SourcePreviewFrame?
    private(set) var poster: SourcePreviewFrame?
    private(set) var isExact = false
    private(set) var isUpdating = false
    private(set) var error: String?
    private(set) var fraction: Double = 0

    @ObservationIgnored private let surface: Surface
    @ObservationIgnored private var reader: (any SourcePreviewReading)?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var settleWork: Task<Void, Never>?
    @ObservationIgnored private var pendingMotion: Request?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var activeExact = false
    @ObservationIgnored private var motionDirection: FloatingPointSign?

    init(surface: Surface) {
        self.surface = surface
    }

    func select(_ reader: any SourcePreviewReading, at fraction: Double = 0) {
        close()
        self.reader = reader
        settle(at: fraction)
    }

    /// Changes the clip but leaves the last picture up until the new one arrives, so skimming does not flash.
    func replace(_ reader: any SourcePreviewReading, at fraction: Double, moving: Bool) {
        stop()
        self.reader = reader
        if moving { move(to: fraction) } else { settle(at: fraction) }
    }

    func move(to value: Double) {
        let target = bounded(value)
        let delta = settleWork == nil ? 0 : target - fraction
        let jumped = abs(delta) >= 0.20
        let reversed = delta != 0 && motionDirection.map { $0 != delta.sign } == true
        if work != nil, activeExact || jumped || reversed {
            cancelWork()
        }

        if jumped { motionDirection = nil }
        else if delta != 0 { motionDirection = delta.sign }

        fraction = target
        isExact = false
        isUpdating = true
        error = nil
        let request = Request(fraction: target, exact: false, start: .now)
        // Publish intermediate frames from this direction while decoding only
        // the latest pending point. A reversal or jump starts a new request series.
        pendingMotion = request
        runPendingMotion()
        settleWork?.cancel()
        settleWork = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                self?.settle(at: request.fraction, started: request.start)
            } catch {}
        }
    }

    func settle(at value: Double, started: ContinuousClock.Instant = .now) {
        stop()
        isExact = false
        isUpdating = true
        error = nil
        fraction = bounded(value)
        run(Request(fraction: fraction, exact: true, start: started))
    }

    func restorePoster() {
        stop()
        frame = poster
    }

    private func stop() {
        settleWork?.cancel()
        settleWork = nil
        motionDirection = nil
        cancelWork()
        isUpdating = false
    }

    func close() {
        stop()
        reader = nil
        frame = nil
        poster = nil
        isExact = false
        error = nil
        fraction = 0
    }

    private func bounded(_ fraction: Double) -> Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : 0
    }

    private func cancelWork() {
        generation += 1
        pendingMotion = nil
        work?.cancel()
        work = nil
    }

    private func runPendingMotion() {
        guard work == nil, let request = pendingMotion else { return }
        pendingMotion = nil
        run(request)
    }

    private func run(_ request: Request) {
        guard let reader else { return }
        activeExact = request.exact
        let id = generation
        let surface = self.surface
        let signposter = Self.signposter
        let interval = signposter.beginInterval("FrameRequest", id: signposter.makeSignpostID(),
                                                "\(surface.rawValue, privacy: .public) exact=\(request.exact)")
        work = Task { [weak self] in
            defer { signposter.endInterval("FrameRequest", interval) }
            do {
                let result = try await reader.frame(at: request.fraction, exact: request.exact)
                guard let self, generation == id, !Task.isCancelled else { return }
                work = nil
                defer { runPendingMotion() }
                frame = result
                if surface == .thumbnail, request.exact, request.fraction == 0 {
                    poster = result
                }
                isExact = request.exact
                isUpdating = false
                let elapsed = request.start.duration(to: .now).components
                let ms = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
                signposter.emitEvent("FrameReady", "\(surface.rawValue, privacy: .public) exact=\(request.exact) inputToStateMs=\(ms)")
                return
            } catch {
                guard let self, generation == id, !Task.isCancelled else { return }
                if request.exact {
                    self.error = error.localizedDescription
                    isUpdating = false
                }
            }
            guard let self, generation == id, !Task.isCancelled else { return }
            work = nil
            runPendingMotion()
        }
    }
}
