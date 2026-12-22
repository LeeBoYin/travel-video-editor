import AVFoundation

/// The composition owns the edits. Replacing the mix only changes gain, so
/// preview and export can use the same tracks without rebuilding the timeline.
struct TimelineAudio {
    let plan: AudioTransitionPlan
    private let originals: [Int: AVCompositionTrack]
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
                      sources: [RenderPlan.SourceID: OriginalVideo], music: URL?,
                      transition: AudioTransition = .init(), gains: [Int: Float] = [:]) async throws -> TimelineAudio {
        var originals: [Int: AVMutableCompositionTrack] = [:]
        var musicTrack: AVMutableCompositionTrack?

        func addTrack() throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw BuildError.cannotCreateTrack
            }
            track.naturalTimeScale = AudioTransitionPlan.rate
            return track
        }

        var inputs: [AVAssetTrack?] = []
        var spans: [[CMTimeRange]] = []
        for segment in plan.segments {
            try Task.checkCancellation()
            guard let source = sources[segment.sourceID] else {
                throw VideoCompositionBuilder.BuildError.missingSource(segment.sourceID)
            }
            let audio = try await preferredTrack(in: source.asset)
            inputs.append(audio)
            if let audio {
                spans.append(try await playableSpans(of: audio))
            } else {
                spans.append([])
            }
        }
        let audioPlan = AudioTransitionPlan(plan: plan, spans: spans, transition: transition, gains: gains)
        for piece in audioPlan.pieces {
            try Task.checkCancellation()
            guard let audio = inputs[piece.index] else { continue }
            let lane = transition.milliseconds > 0 ? piece.index % 2 : 0
            let track = try originals[lane] ?? addTrack()
            try track.insertTimeRange(piece.source, of: audio, at: piece.output.start)
            originals[lane] = track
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
        return TimelineAudio(plan: audioPlan, originals: originals, musicTrack: musicTrack)
    }

    // Constructing hundreds of AVFoundation ramps can take several display frames.
    nonisolated func previewMix(_ settings: Soundtrack) async -> AVAudioMix {
        mix(original: settings.original, music: settings.music)
    }

    func mix(original: Float, music: Float) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        let level = min(max(original, 0), 1)
        var parameters: [AVAudioMixInputParameters] = []
        for lane in originals.keys.sorted() {
            let input = AVMutableAudioMixInputParameters(track: originals[lane])
            let pieces = plan.pieces.filter { originals.count == 1 || $0.index % 2 == lane }
            // Without an explicit leading hold, AVFoundation can render the start
            // of a late track at unity even when every ramp requests silence.
            if let first = pieces.first, first.output.start > .zero {
                input.setVolume(0, at: .zero)
            }
            for piece in pieces {
                let gain = level * piece.gain
                if let range = piece.fadeIn {
                    ramp(input, range: range, gain: gain, rising: true)
                    if range.end < (piece.fadeOut?.start ?? piece.output.end) {
                        input.setVolume(gain, at: range.end)
                    }
                } else {
                    // A reused track may still be at zero from its previous fade-out.
                    input.setVolume(gain, at: piece.output.start)
                }
                if let range = piece.fadeOut {
                    ramp(input, range: range, gain: gain, rising: false)
                }
            }
            parameters.append(input)
        }
        if let musicTrack {
            let input = AVMutableAudioMixInputParameters(track: musicTrack)
            input.setVolume(min(max(music, 0), 1), at: .zero)
            parameters.append(input)
        }
        mix.inputParameters = parameters
        return mix
    }

    private func ramp(_ input: AVMutableAudioMixInputParameters, range: CMTimeRange,
                      gain: Float, rising: Bool) {
        let length = range.duration.convertScale(AudioTransitionPlan.rate, method: .roundTowardZero).value
        let steps = plan.curve == .linear ? 1 : min(32, length)
        guard steps > 0 else { return }
        var start = range.start
        var volume: Float = rising ? 0 : gain
        for i in 1...steps {
            let offset = length * i / steps
            let end = range.start + CMTime(value: offset, timescale: AudioTransitionPlan.rate)
            let fraction = Double(rising ? offset : length - offset) / Double(length)
            let next = gain * Float(plan.curve == .linear ? fraction : sin(fraction * .pi / 2))
            input.setVolumeRamp(fromStartVolume: volume, toEndVolume: next,
                                timeRange: CMTimeRange(start: start, end: end))
            start = end
            volume = next
        }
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
