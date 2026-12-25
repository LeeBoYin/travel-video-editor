import CoreGraphics
import CoreMedia

extension CMTime {
    /// A position picked by hand, on a fine whole grid. `CMTime(seconds:)` flags its result as rounded,
    /// and looking up exact pictures refuses those.
    static func near(_ seconds: Double) -> CMTime {
        CMTime(value: Int64((seconds * 600_000).rounded()), timescale: 600_000)
    }
}

/// Video-only timeline. Source ranges use the asset playback timeline after
/// track edits. Output frames are zero-based at 60/1.
struct RenderPlan {
    /// The full path of the file.
    typealias SourceID = String

    static let renderSize = CGSize(width: 3840, height: 2160)
    static let framesPerSecond: CMTimeScale = 60
    static let frameDuration = CMTime(value: 1, timescale: framesPerSecond)

    struct Geometry {
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform

        /// How the picture fills the film. `blur` fits like bars, on whole pixels so a background can stand beside it.
        enum Fill: Hashable { case fit, blur, crop(Double) }

        var isPortrait: Bool {
            let bounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            return bounds.height > bounds.width
        }

        func aspectFitTransform() throws -> CGAffineTransform { try transform(.fit) }

        func transform(_ fill: Fill) throws -> CGAffineTransform {
            let orientation = preferredTransform
            guard naturalSize.width > 0, naturalSize.height > 0,
                  [naturalSize.width, naturalSize.height, orientation.a, orientation.b,
                   orientation.c, orientation.d, orientation.tx, orientation.ty].allSatisfy(\.isFinite),
                  orientation.a * orientation.d - orientation.b * orientation.c != 0 else {
                throw PlanError.invalidGeometry
            }
            let bounds = CGRect(origin: .zero, size: naturalSize).applying(orientation)
            let canvas = RenderPlan.renderSize
            guard bounds.width.isFinite, bounds.height.isFinite,
                  bounds.width > 0, bounds.height > 0 else { throw PlanError.invalidGeometry }
            var scale = min(canvas.width / bounds.width, canvas.height / bounds.height), down = 0.5
            if case .crop(let offset) = fill {
                scale = max(canvas.width / bounds.width, canvas.height / bounds.height)
                down = min(max(offset, 0), 1)
            }
            var x = (canvas.width - bounds.width * scale) / 2
            if fill == .blur { x = x.rounded() }
            return orientation
                .concatenating(.init(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(.init(scaleX: scale, y: scale))
                .concatenating(.init(translationX: x, y: (canvas.height - bounds.height * scale) * down))
        }
    }

    struct Clip {
        let sourceID: SourceID
        let sourcePlaybackRange: CMTimeRange
        let geometry: Geometry

        /// The difference between two quantized absolute output boundaries.
        let frameCount: Int64
        /// A contiguous span of source media, including available handles.
        var playableRange: CMTimeRange? = nil
        var fill = Geometry.Fill.fit
        /// How the film enters this clip. Nil follows the effects of the whole film.
        var transition: Project.Transition? = nil
    }

    struct Effects: Hashable {
        var dissolveFrames: Int64 = 0
        var fadeIn = false
        var fadeOut = false
    }

    struct Segment {
        let sourceID: SourceID
        let sourcePlaybackRange: CMTimeRange
        let outputFrames: Range<Int64>
        let transform: CGAffineTransform
        var fill = Geometry.Fill.fit

        var outputRange: CMTimeRange {
            CMTimeRange(start: RenderPlan.time(atFrame: outputFrames.lowerBound),
                        duration: sourcePlaybackRange.duration)
        }
    }

    struct SourcePosition {
        let sourceID: SourceID
        let playbackTime: CMTime
    }

    enum PlanError: Error, Equatable {
        case empty
        case invalidSourceRange
        case invalidFrameCount
        case invalidGeometry
        case unrepresentableTime
    }

    let segments: [Segment]
    /// Picture handles only. Audio plans its own overlaps from the same cuts.
    let dissolveCuts: [Int64: Int64]
    /// Cuts through black, with the length of the fade before and after.
    let blackCuts: [Int64: (out: Int64, into: Int64)]
    let fadeInFrames: Int64
    let fadeOutFrames: Int64
    let frameCount: Int64
    var duration: CMTime { Self.time(atFrame: frameCount) }

    init(clips: [Clip], effects: Effects = .init()) throws {
        guard !clips.isEmpty else { throw PlanError.empty }
        var startFrame: Int64 = 0
        segments = try clips.map { clip in
            let range = clip.sourcePlaybackRange
            guard range.isValid, range.start.isNumeric, range.start.epoch == 0,
                  range.duration.isNumeric, range.duration > .zero else {
                throw PlanError.invalidSourceRange
            }
            let frames = clip.frameCount
            let (endFrame, overflow) = startFrame.addingReportingOverflow(frames)
            let duration = Self.time(atFrame: frames)
            guard !overflow, frames > 0, duration <= range.duration else {
                throw PlanError.invalidFrameCount
            }
            let sourcePlaybackRange = CMTimeRange(start: range.start, duration: duration)
            guard sourcePlaybackRange.end.isNumeric, !sourcePlaybackRange.end.hasBeenRounded else {
                throw PlanError.unrepresentableTime
            }
            let segment = Segment(sourceID: clip.sourceID, sourcePlaybackRange: sourcePlaybackRange,
                                  outputFrames: startFrame..<endFrame,
                                  transform: try clip.geometry.transform(clip.fill), fill: clip.fill)
            startFrame = endFrame
            return segment
        }
        frameCount = startFrame
        var cuts: [Int64: Int64] = [:], black: [Int64: (out: Int64, into: Int64)] = [:]
        // Where the picture stands alone again after the cut before.
        var previousEnd: Int64 = 0
        for i in 1..<max(1, segments.count) {
            let left = segments[i - 1], right = segments[i]
            let cut = right.outputFrames.lowerBound
            let own = clips[i].transition
            let length = own?.frames ?? effects.dissolveFrames
            let before = length / 2, after = length - before
            if own?.kind == .black {
                let out = min(before, cut - max(previousEnd, left.outputFrames.lowerBound))
                let into = min(after, right.outputFrames.upperBound - cut)
                black[cut] = (out, into)
                previousEnd = cut + into
                continue
            }
            // Keep the earlier dissolve when a short shot cannot fit both.
            guard (18...90).contains(length),
                  cut - before >= max(previousEnd, left.outputFrames.lowerBound),
                  right.outputFrames.upperBound - cut >= after,
                  let outgoing = clips[i - 1].playableRange,
                  let incoming = clips[i].playableRange else { continue }
            let end = left.sourcePlaybackRange.end + Self.time(atFrame: after)
            let start = right.sourcePlaybackRange.start - Self.time(atFrame: before)
            guard start.isNumeric, end.isNumeric, !start.hasBeenRounded, !end.hasBeenRounded,
                  outgoing.containsTimeRange(left.sourcePlaybackRange), end <= outgoing.end,
                  incoming.containsTimeRange(right.sourcePlaybackRange), start >= incoming.start else { continue }
            cuts[cut] = length
            previousEnd = cut + after
        }
        dissolveCuts = cuts
        blackCuts = black
        let firstEnd = segments[0].outputFrames.upperBound
        let lastStart = segments[segments.count - 1].outputFrames.lowerBound
        let lastOverlap = cuts[lastStart].map { $0 - $0 / 2 } ?? black[lastStart]?.into ?? 0
        let opening = firstEnd - (cuts[firstEnd].map { $0 / 2 } ?? black[firstEnd]?.out ?? 0)
        let closing = frameCount - lastStart - lastOverlap
        let own = clips[0].transition.flatMap { $0.kind == .black ? $0.frames : nil }
        let fadesIn = effects.fadeIn || own != nil
        let split = segments.count == 1 && fadesIn && effects.fadeOut
        fadeInFrames = fadesIn ? min(own ?? 30, split ? frameCount / 2 : opening) : 0
        fadeOutFrames = effects.fadeOut ? min(30, split ? frameCount - fadeInFrames : closing) : 0
    }

    func videoSegment(at index: Int) -> Segment {
        let base = segments[index]
        let frames = base.outputFrames
        let head = (dissolveCuts[frames.lowerBound] ?? 0) / 2
        let next = dissolveCuts[frames.upperBound] ?? 0
        let tail = next - next / 2
        let expanded = (frames.lowerBound - head)..<(frames.upperBound + tail)
        let range = CMTimeRange(start: base.sourcePlaybackRange.start - Self.time(atFrame: head),
                                duration: Self.time(atFrame: expanded.upperBound - expanded.lowerBound))
        return Segment(sourceID: base.sourceID, sourcePlaybackRange: range,
                       outputFrames: expanded, transform: base.transform, fill: base.fill)
    }

    static func time(atFrame frame: Int64) -> CMTime {
        CMTime(value: frame, timescale: framesPerSecond)
    }

    static func frame(atAbsoluteBoundary time: CMTime) -> Int64? {
        guard time.isNumeric, time.epoch == 0, time >= .zero else { return nil }
        let boundary = time.convertScale(framesPerSecond, method: .roundHalfAwayFromZero)
        return boundary.isNumeric ? boundary.value : nil
    }

    static func firstFrame(atOrAfter time: CMTime) -> Int64? {
        guard time.isNumeric, time.epoch == 0, time >= .zero else { return nil }
        let boundary = time.convertScale(framesPerSecond, method: .roundTowardPositiveInfinity)
        return boundary.isNumeric ? boundary.value : nil
    }

    /// Capacity for an original range. Use absolute boundaries to place edits.
    static func wholeFrames(inSourceDuration duration: CMTime) -> Int64? {
        guard duration.isNumeric, duration.epoch == 0, duration >= .zero else { return nil }
        let capacity = duration.convertScale(framesPerSecond, method: .roundTowardZero)
        return capacity.isNumeric ? capacity.value : nil
    }

    func sourcePosition(atOutputFrame frame: Int64) -> SourcePosition? {
        sourcePosition(atOutputTime: Self.time(atFrame: frame))
    }

    func sourcePosition(atOutputTime time: CMTime) -> SourcePosition? {
        guard time.isNumeric, time.epoch == 0,
              let segment = segments.first(where: { $0.outputRange.containsTime(time) }) else { return nil }
        let offset = time - segment.outputRange.start
        return SourcePosition(sourceID: segment.sourceID, playbackTime: segment.sourcePlaybackRange.start + offset)
    }

    /// Exact output instants for every occurrence of this source playback position.
    /// Callers can floor to a frame with time.convertScale(60, method: .roundTowardZero).
    func outputTimes(forSource position: SourcePosition) -> [CMTime] {
        guard position.playbackTime.isNumeric, position.playbackTime.epoch == 0 else { return [] }
        return segments.compactMap { segment in
            guard segment.sourceID == position.sourceID,
                  segment.sourcePlaybackRange.containsTime(position.playbackTime) else { return nil }
            return segment.outputRange.start + (position.playbackTime - segment.sourcePlaybackRange.start)
        }
    }
}

/// A fixed number of output frames within one uninterrupted source span.
struct SlipTrim: Hashable {
    let playableRange: CMTimeRange
    let capacity: Int64
    private(set) var frameCount: Int64
    private(set) var startFrame: Int64
    var maxStartFrame: Int64 { capacity - frameCount }
    var sourceRange: CMTimeRange {
        CMTimeRange(start: playableRange.start + RenderPlan.time(atFrame: startFrame),
                    duration: RenderPlan.time(atFrame: frameCount))
    }
    var lastFrameTime: CMTime {
        playableRange.start + RenderPlan.time(atFrame: startFrame + frameCount - 1)
    }

    init?(playableRange: CMTimeRange, frameCount: Int64, startFrame: Int64 = 0) {
        guard playableRange.isValid, playableRange.start.isNumeric, playableRange.start.epoch == 0,
              playableRange.end.isNumeric,
              let capacity = RenderPlan.wholeFrames(inSourceDuration: playableRange.duration),
              frameCount > 0, frameCount <= capacity else { return nil }
        self.playableRange = playableRange
        self.capacity = capacity
        self.frameCount = frameCount
        self.startFrame = min(max(0, startFrame), capacity - frameCount)
    }

    mutating func move(to frame: Int64) {
        startFrame = min(max(0, frame), maxStartFrame)
    }

    @discardableResult
    mutating func resize(to frames: Int64) -> Bool {
        guard frames > 0, frames <= capacity else { return false }
        let delta = frameCount - frames
        frameCount = frames
        // Preserve the center, breaking half-frame ties toward the later frame.
        move(to: startFrame + delta / 2 + max(0, delta % 2))
        return true
    }
}
