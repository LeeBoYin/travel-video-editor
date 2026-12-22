import AVFoundation

/// The composition owns the edits. Replacing the mix only changes gain, so
/// preview and export can use the same tracks without rebuilding the timeline.
struct TimelineAudio {
    private let originalTrack: AVCompositionTrack?
    private let musicTrack: AVCompositionTrack?

    enum BuildError: LocalizedError {
        case cannotCreateTrack
        case noMusic

        var errorDescription: String? {
            switch self {
            case .cannotCreateTrack: return "無法建立音軌。"
            case .noMusic: return "找不到可用的配樂音軌，請改選其他檔案。"
            }
        }
    }

    static func build(composition: AVMutableComposition, plan: RenderPlan,
                      sources: [RenderPlan.SourceID: OriginalVideo], music: URL?) async throws -> TimelineAudio {
        var originalTrack: AVMutableCompositionTrack?
        var musicTrack: AVMutableCompositionTrack?

        func addTrack() throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw BuildError.cannotCreateTrack
            }
            track.naturalTimeScale = 48_000
            return track
        }

        for segment in plan.segments {
            try Task.checkCancellation()
            guard let source = sources[segment.sourceID] else {
                throw VideoCompositionBuilder.BuildError.missingSource(segment.sourceID)
            }
            guard let audio = try await preferredTrack(in: source.asset) else { continue }
            for span in try await playableSpans(of: audio) {
                let range = span.intersection(segment.sourcePlaybackRange)
                guard range.isValid, range.duration > .zero else { continue }
                // Align to asset playback time, including late audio starts and empty edits.
                let placement = segment.outputRange.start + (range.start - segment.sourcePlaybackRange.start)
                let track = try originalTrack ?? addTrack()
                try track.insertTimeRange(range, of: audio, at: placement)
                originalTrack = track
            }
        }

        if let music {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: music, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let audio = try await preferredTrack(in: asset) else { throw BuildError.noMusic }
            let spans = try await playableSpans(of: audio)
            guard let start = spans.first?.start else { throw BuildError.noMusic }
            let window = CMTimeRange(start: start, duration: plan.duration)
            let track = try addTrack()
            // Independent of the cuts. A shorter song plays once, then falls silent.
            for span in spans {
                let range = span.intersection(window)
                guard range.isValid, range.duration > .zero else { continue }
                try track.insertTimeRange(range, of: audio, at: range.start - start)
            }
            musicTrack = track
        }
        guard composition.duration <= plan.duration else { throw VideoCompositionBuilder.BuildError.unexpectedDuration }
        return TimelineAudio(originalTrack: originalTrack, musicTrack: musicTrack)
    }

    func mix(original: Float, music: Float) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = [(originalTrack, original), (musicTrack, music)].compactMap { track, volume in
            guard let track else { return nil }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(min(max(volume, 0), 1), at: .zero)
            return parameters
        }
        return mix
    }

    static func priority(codec: String?, channels: UInt32?) -> Int? {
        switch codec {
        case "apac", nil: return nil
        case "aac" where channels == 2: return 0
        case "lpcm", "aac": return 1
        default: return 2
        }
    }

    private static func preferredTrack(in asset: AVAsset) async throws -> AVAssetTrack? {
        var best: AVAssetTrack?
        var rank = Int.max
        for track in try await asset.loadTracks(withMediaType: .audio) {
            guard let description = try await track.load(.formatDescriptions).first else { continue }
            let format = MediaMetadataReader.audioFormat(description)
            guard let candidate = priority(codec: format.codec, channels: format.channelCount),
                  candidate < rank else { continue }
            best = track
            rank = candidate
            if rank == 0 { break }
        }
        return best
    }

    private static func playableSpans(of track: AVAssetTrack) async throws -> [CMTimeRange] {
        let edits = try await track.load(.segments)
        let ranges = edits.isEmpty ? [try await track.load(.timeRange)] :
            edits.filter { !$0.isEmpty }.map(\.timeMapping.target)
        return ranges.filter { $0.start.isNumeric && $0.duration.isNumeric && $0.duration > .zero }
    }
}
