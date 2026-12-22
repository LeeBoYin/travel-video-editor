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

    static func load(url: URL, trackID: CMPersistentTrackID? = nil) async throws -> OriginalVideo {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first(where: { trackID == nil || $0.trackID == trackID }) else {
            throw LoadError.videoTrackUnavailable
        }
        let (size, transform, edits) = try await track.load(.naturalSize, .preferredTransform, .segments)
        let timing = VideoTrackTiming(mappings: edits.filter { !$0.isEmpty }.map(\.timeMapping))
        return OriginalVideo(asset: asset, track: track, timing: timing,
                             geometry: .init(naturalSize: size, preferredTransform: transform))
    }
}

enum VideoCompositionBuilder {
    struct Result {
        let composition: AVComposition
        let videoComposition: AVVideoComposition

        func makePlayerItem() -> AVPlayerItem {
            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            return item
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

    static func build(plan: RenderPlan, sources: [RenderPlan.SourceID: OriginalVideo],
                      into composition: AVMutableComposition) throws -> Result {
        guard let track = composition.addMutableTrack(withMediaType: .video,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw BuildError.cannotCreateVideoTrack
        }
        track.naturalTimeScale = RenderPlan.framesPerSecond

        let instructions = try plan.segments.map { segment in
            try Task.checkCancellation()
            guard let source = sources[segment.sourceID] else {
                throw BuildError.missingSource(segment.sourceID)
            }
            guard source.playableTimeRanges.contains(where: { $0.containsTimeRange(segment.sourcePlaybackRange) }) else {
                throw BuildError.rangeOutsideSource(segment.sourceID)
            }

            let outputRange = segment.outputRange
            try track.insertTimeRange(segment.sourcePlaybackRange, of: source.track, at: outputRange.start)

            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(segment.transform, at: outputRange.start)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = outputRange
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instruction.layerInstructions = [layer]
            return instruction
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
        return Result(composition: composition, videoComposition: video)
    }
}
