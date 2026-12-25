import AVFoundation

/// A track edit maps raw media PTS to the asset times used by AVPlayer and
/// AVComposition. An edit disambiguates media reused at several playback times.
struct VideoTrackTiming {
    struct Edit {
        let mediaRange: CMTimeRange
        let playbackRange: CMTimeRange

        func mediaTime(atPlaybackTime playbackTime: CMTime) -> CMTime? {
            guard playbackRange.containsTime(playbackTime) else { return nil }
            return translate(playbackTime, from: playbackRange, to: mediaRange)
        }

        func playbackTime(forSamplePTS pts: CMTime, duration: CMTime) -> CMTime? {
            guard pts.isNumeric, pts < mediaRange.end else { return nil }
            // An edit may start partway through a sample. It is only visible
            // from the edit start, even though its raw PTS precedes the edit.
            if pts < mediaRange.start {
                guard duration.isNumeric, pts + duration > mediaRange.start else { return nil }
                return playbackRange.start
            }
            return translate(pts, from: mediaRange, to: playbackRange)
        }

        private func translate(_ time: CMTime, from: CMTimeRange, to: CMTimeRange) -> CMTime? {
            let mapped = from.duration == to.duration
                ? to.start + (time - from.start)
                : CMTimeMapTimeFromRangeToRange(time, fromRange: from, toRange: to)
            return mapped.isNumeric && !mapped.hasBeenRounded ? mapped : nil
        }
    }

    let edits: [Edit]
    let playableRanges: [CMTimeRange]

    init(mappings: [CMTimeMapping]) {
        edits = mappings.compactMap { mapping in
            guard mapping.source.start.isNumeric, mapping.target.start.isNumeric,
                  mapping.source.duration.isNumeric, mapping.source.duration > .zero,
                  mapping.target.duration.isNumeric, mapping.target.duration > .zero else { return nil }
            return Edit(mediaRange: mapping.source, playbackRange: mapping.target)
        }
        var ranges: [CMTimeRange] = []
        for edit in edits {
            let span = edit.playbackRange
            // Ordinary cuts may span adjacent edits without crossing a gap.
            if let last = ranges.last, last.end == span.start {
                ranges[ranges.count - 1] = last.union(span)
            } else {
                ranges.append(span)
            }
        }
        playableRanges = ranges
    }

    /// Whether a camera's small copy shows the same moments at the same times. Allows for its lower frame rate.
    func matches(_ copy: VideoTrackTiming) -> Bool {
        guard playableRanges.count == 1, copy.playableRanges.count == 1 else { return false }
        let (a, b) = (playableRanges[0], copy.playableRanges[0])
        let limit = CMTime(value: 1, timescale: 20)
        return CMTimeAbsoluteValue(a.start - b.start) <= limit && CMTimeAbsoluteValue(a.end - b.end) <= limit
    }

    /// Some phones start an edit a few milliseconds before the first picture. A cut placed there
    /// would show the previous shot's last picture, so the edit starts at the picture instead.
    static func trim(_ mapping: CMTimeMapping, toFirstSample pts: CMTime) -> CMTimeMapping {
        let gap = pts - mapping.source.start
        guard gap.isNumeric, gap > .zero, gap < mapping.source.duration,
              mapping.source.duration == mapping.target.duration else { return mapping }
        return CMTimeMapping(source: CMTimeRange(start: pts, end: mapping.source.end),
                             target: CMTimeRange(start: mapping.target.start + gap, end: mapping.target.end))
    }

    func edit(atPlaybackTime time: CMTime) -> Edit? {
        edits.first { $0.playbackRange.containsTime(time) }
    }
}

/// Loads original media independently from the editing decisions in RenderPlan.
struct OriginalVideo {
    enum LoadError: Error {
        case videoTrackUnavailable
    }

    let asset: AVURLAsset
    let track: AVAssetTrack
    let timing: VideoTrackTiming
    var playableTimeRanges: [CMTimeRange] { timing.playableRanges }
    let geometry: RenderPlan.Geometry
    var isHDR = false

    static func load(url: URL, trackID: CMPersistentTrackID? = nil) async throws -> OriginalVideo {
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        // The system does not know the cameras' proxy file types, but the content is MPEG-4.
        if MediaFolder.proxyTypes.contains(url.pathExtension.lowercased()) {
            options[AVURLAssetOverrideMIMETypeKey] = "video/mp4"
        }
        let asset = AVURLAsset(url: url, options: options)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first(where: { trackID == nil || $0.trackID == trackID }) else {
            throw LoadError.videoTrackUnavailable
        }
        let (size, transform, edits, traits) = try await track.load(.naturalSize, .preferredTransform, .segments,
                                                                    .mediaCharacteristics)
        let mappings = edits.filter { !$0.isEmpty }.map { edit in
            // The cursor lands on the sample shown at that time, or on the first one after it.
            track.makeSampleCursor(presentationTimeStamp: edit.timeMapping.source.start)
                .map { VideoTrackTiming.trim(edit.timeMapping, toFirstSample: $0.presentationTimeStamp) } ?? edit.timeMapping
        }
        let timing = VideoTrackTiming(mappings: mappings)
        return OriginalVideo(asset: asset, track: track, timing: timing,
                             geometry: .init(naturalSize: size, preferredTransform: transform),
                             isHDR: traits.contains(.containsHDRVideo))
    }
}

extension OriginalVideo {
    struct Sample {
        /// When the picture appears in asset playback time.
        let start: CMTime
        let pts: CMTime
    }

    func sample(at time: CMTime) -> Sample? {
        guard let edit = timing.edit(atPlaybackTime: time),
              let mediaTime = edit.mediaTime(atPlaybackTime: time),
              let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTime),
              let start = edit.playbackTime(forSamplePTS: cursor.presentationTimeStamp,
                                            duration: cursor.currentSampleDuration) else { return nil }
        return Sample(start: start, pts: cursor.presentationTimeStamp)
    }

    /// The first picture that starts at or after a time, or the end of the footage around it.
    func nextSampleStart(from time: CMTime) -> CMTime? {
        guard let edit = timing.edit(atPlaybackTime: time), let shown = sample(at: time) else { return nil }
        if shown.start == time { return time }
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: shown.pts),
              cursor.stepInPresentationOrder(byCount: 1) == 1,
              let next = edit.playbackTime(forSamplePTS: cursor.presentationTimeStamp,
                                           duration: cursor.currentSampleDuration),
              next > time else { return edit.playbackRange.end }
        return next
    }
}

/// Keeps recently used files open, so moving between clips does not read their tables again.
actor VideoCache {
    static let shared = VideoCache()
    private static let limit = 96

    private var loads: [URL: Task<OriginalVideo, Error>] = [:]
    private var recent: [URL] = []

    func video(at url: URL) async throws -> OriginalVideo {
        recent.removeAll { $0 == url }
        recent.append(url)
        if recent.count > Self.limit { loads[recent.removeFirst()] = nil }
        if let load = loads[url] { return try await load.value }
        let load = Task { try await OriginalVideo.load(url: url) }
        loads[url] = load
        do {
            return try await load.value
        } catch {
            loads[url] = nil
            throw error
        }
    }

    /// The camera's small copy, once its timing is known to match.
    func proxy(of file: MediaFile) async -> OriginalVideo? {
        guard let url = file.proxy, let copy = try? await video(at: url), let original = try? await video(at: file.url),
              original.timing.matches(copy.timing) else { return nil }
        return copy
    }

    func clear() {
        loads = [:]
        recent = []
    }
}

enum VideoCompositionBuilder {
    struct Result {
        let composition: AVComposition
        let videoComposition: AVVideoComposition
        /// The system converts the first HDR picture of every track too pale, and the rest correctly.
        /// Rendering these frames once before the film is shown or written puts that picture out of sight.
        let warmUps: [CMTime]

        func makePlayerItem() -> AVPlayerItem {
            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            return item
        }

        /// The conversion starts over whenever something is attached to the player, so this needs the
        /// layer that will show the film. Cover it meanwhile. Without a screen it only gives up waiting.
        @MainActor
        func warmUp(_ layer: AVPlayerLayer) async {
            for time in warmUps {
                await layer.player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                let limit = ContinuousClock.now + .milliseconds(500)
                while !layer.isReadyForDisplay, !Task.isCancelled, ContinuousClock.now < limit {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    enum BuildError: Error {
        case missingSource(RenderPlan.SourceID)
        case rangeOutsideSource(RenderPlan.SourceID)
        case cannotCreateVideoTrack
        case unexpectedDuration
    }

    static func build(plan: RenderPlan, sources: [RenderPlan.SourceID: OriginalVideo]) throws -> Result {
        try build(plan: plan, sources: sources, into: AVMutableComposition())
    }

    /// Text over the film, on a clear background.
    struct Title {
        let video: OriginalVideo
        let frames: Range<Int64>
    }

    /// `backdrops` are blurred copies that stand beside tall pictures, as long as the shot with its dissolves.
    static func build(plan: RenderPlan, sources: [RenderPlan.SourceID: OriginalVideo],
                      backdrops: [Int: OriginalVideo] = [:], titles: [Title] = [],
                      into composition: AVMutableComposition) throws -> Result {
        func addTrack() throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw BuildError.cannotCreateVideoTrack
            }
            track.naturalTimeScale = RenderPlan.framesPerSecond
            return track
        }
        let tracks = try (0..<(plan.dissolveCuts.isEmpty ? 1 : 2)).map { _ in try addTrack() }
        var behind: [Int: AVMutableCompositionTrack] = [:]
        let shots = try plan.segments.indices.map { index in
            try Task.checkCancellation()
            let segment = plan.videoSegment(at: index)
            guard let source = sources[segment.sourceID] else {
                throw BuildError.missingSource(segment.sourceID)
            }
            guard source.playableTimeRanges.contains(where: { $0.containsTimeRange(segment.sourcePlaybackRange) }) else {
                throw BuildError.rangeOutsideSource(segment.sourceID)
            }
            let track = tracks[index % tracks.count]
            try track.insertTimeRange(segment.sourcePlaybackRange, of: source.track, at: segment.outputRange.start)
            let canvas = CGRect(origin: .zero, size: RenderPlan.renderSize)
            let bounds = CGRect(origin: .zero, size: source.geometry.naturalSize).applying(segment.transform).intersection(canvas)
            var tiles = [Tile(track: track, transform: segment.transform, rect: bounds)]
            if let backdrop = backdrops[index] {
                let lane = index % tracks.count
                let track = try behind[lane] ?? addTrack()
                behind[lane] = track
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: segment.outputRange.duration),
                                          of: backdrop.track, at: segment.outputRange.start)
                let size = backdrop.geometry.naturalSize
                let transform = CGAffineTransform(scaleX: canvas.width / size.width, y: canvas.height / size.height)
                // Only what the picture leaves free. The strips never lie under it, so both fade as one image.
                for strip in [CGRect(x: 0, y: 0, width: bounds.minX, height: canvas.height),
                              CGRect(x: bounds.maxX, y: 0, width: canvas.width - bounds.maxX, height: canvas.height)]
                where strip.width >= 1 {
                    tiles.append(Tile(track: track, transform: transform, rect: strip, cropped: true))
                }
            }
            return Shot(segment: segment, bounds: tiles.count > 1 ? canvas : bounds, tiles: tiles)
        }

        let warmUps = tracks.indices.compactMap { lane in
            plan.segments.indices.first { $0 % tracks.count == lane && sources[plan.segments[$0].sourceID]?.isHDR == true }
                .map { index in
                    let frames = plan.segments[index].outputFrames
                    return RenderPlan.time(atFrame: (frames.lowerBound + frames.upperBound) / 2)
                }
        }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        var cursor: CMTime = .zero
        for (index, shot) in shots.enumerated() {
            let end = shot.segment.outputRange.end
            let next = index + 1 < shots.count ? shots[index + 1] : nil
            let soloEnd = next?.segment.outputRange.start ?? end
            if cursor < soloEnd {
                let range = CMTimeRange(start: cursor, end: soloEnd)
                let layers = shot.layers(at: cursor), frames = plan.segments[index].outputFrames
                let opening = index == 0 ? plan.fadeInFrames : plan.blackCuts[frames.lowerBound]?.into ?? 0
                let closing = next == nil ? plan.fadeOutFrames : plan.blackCuts[frames.upperBound]?.out ?? 0
                for layer in layers {
                    if opening > 0 {
                        layer.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1,
                                             timeRange: .init(start: RenderPlan.time(atFrame: frames.lowerBound),
                                                              duration: RenderPlan.time(atFrame: opening)))
                    }
                    if closing > 0 {
                        layer.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0,
                                             timeRange: .init(start: RenderPlan.time(atFrame: frames.upperBound - closing),
                                                              duration: RenderPlan.time(atFrame: closing)))
                    }
                }
                instructions.append(instruction(range, layers: layers))
            }
            if let next, soloEnd < end {
                let range = CMTimeRange(start: soloEnd, end: end)
                instructions.append(instruction(range, layers: dissolve(from: shot, to: next, over: range)))
            }
            cursor = end
        }
        if !titles.isEmpty {
            let track = try addTrack()
            for title in titles {
                let range = CMTimeRange(start: RenderPlan.time(atFrame: title.frames.lowerBound),
                                        duration: RenderPlan.time(atFrame: Int64(title.frames.count)))
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: range.duration), of: title.video.track, at: range.start)
                for instruction in instructions where !instruction.timeRange.intersection(range).isEmpty {
                    instruction.layerInstructions.insert(AVMutableVideoCompositionLayerInstruction(assetTrack: track), at: 0)
                }
            }
        }
        guard composition.duration == plan.duration else { throw BuildError.unexpectedDuration }

        let video = AVMutableVideoComposition()
        video.renderSize = RenderPlan.renderSize
        video.frameDuration = RenderPlan.frameDuration
        video.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        video.instructions = instructions
        return Result(composition: composition, videoComposition: video, warmUps: warmUps)
    }

    /// A part of the picture. The tiles of a shot never overlap.
    private struct Tile {
        let track: AVCompositionTrack
        let transform: CGAffineTransform
        let rect: CGRect
        var cropped = false

        /// Nil when nothing of the tile lies inside `area`.
        func layer(at time: CMTime, in area: CGRect? = nil) -> AVMutableVideoCompositionLayerInstruction? {
            let shown = area.map(rect.intersection) ?? rect
            guard !shown.isNull, shown.width > 0, shown.height > 0 else { return nil }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(transform, at: time)
            if cropped || shown != rect { layer.setCropRectangle(shown.applying(transform.inverted()), at: time) }
            return layer
        }
    }

    private struct Shot {
        let segment: RenderPlan.Segment
        let bounds: CGRect
        let tiles: [Tile]

        func layers(at time: CMTime, in area: CGRect? = nil) -> [AVMutableVideoCompositionLayerInstruction] {
            tiles.compactMap { $0.layer(at: time, in: area) }
        }
    }

    private static func instruction(_ range: CMTimeRange, layers: [AVVideoCompositionLayerInstruction])
        -> AVMutableVideoCompositionInstruction {
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = range
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        instruction.layerInstructions = layers
        return instruction
    }

    /// Source-over already attenuates the rear image under the front layer.
    /// Only exposed strips outside the front image need their own opacity ramp.
    private static func dissolve(from outgoing: Shot, to incoming: Shot, over range: CMTimeRange)
        -> [AVVideoCompositionLayerInstruction] {
        let fadeIn = incoming.bounds.contains(outgoing.bounds)
        let front = fadeIn ? incoming : outgoing
        let rear = fadeIn ? outgoing : incoming
        let top = front.layers(at: range.start)
        for layer in top {
            layer.setOpacityRamp(fromStartOpacity: fadeIn ? 0 : 1, toEndOpacity: fadeIn ? 1 : 0, timeRange: range)
        }
        let common = rear.bounds.intersection(front.bounds)
        if common == rear.bounds { return top + rear.layers(at: range.start) }

        var layers = top + rear.layers(at: range.start, in: common)
        var remainder = rear.bounds
        for edge in [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge] {
            let amount: CGFloat
            switch edge {
            case .minXEdge: amount = common.minX - remainder.minX
            case .maxXEdge: amount = remainder.maxX - common.maxX
            case .minYEdge: amount = common.minY - remainder.minY
            case .maxYEdge: amount = remainder.maxY - common.maxY
            }
            guard amount > 0 else { continue }
            let (strip, rest) = remainder.divided(atDistance: amount, from: edge)
            remainder = rest
            for layer in rear.layers(at: range.start, in: strip) {
                layer.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1, timeRange: range)
                layers.append(layer)
            }
        }
        return layers
    }
}
