import AVFoundation

/// The composition owns the edits. Replacing the mix only changes gain, so
/// preview and export can use the same tracks without rebuilding the timeline.
struct TimelineAudio {
    let plan: AudioTransitionPlan
    private let originals: [Int: AVCompositionTrack]
    private let lanes: [Int: AVCompositionTrack]
    private let songs: [Song]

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
                      sources: [RenderPlan.SourceID: OriginalVideo], songs: [Song] = [],
                      transition: AudioTransition = .init(), gains: [Int: Float] = [:]) async throws -> TimelineAudio {
        var originals: [Int: AVMutableCompositionTrack] = [:]
        var lanes: [Int: AVMutableCompositionTrack] = [:]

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

        // Independent of the cuts. Songs that follow each other take turns, so they can overlap.
        // A track is unusable once its asset is gone, so both are kept.
        var music: [URL: (asset: AVAsset, track: AVAssetTrack, spans: [CMTimeRange])] = [:]
        for (index, song) in songs.enumerated() {
            try Task.checkCancellation()
            guard let url = song.url else { continue }
            if music[url] == nil {
                let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                guard let audio = try await preferredTrack(in: asset) else { throw BuildError.noMusic }
                music[url] = (asset, audio, try await playableSpans(of: audio))
            }
            guard let (_, audio, spans) = music[url], let first = spans.first?.start else { throw BuildError.noMusic }
            let start = time(song.start), from = first + time(song.source.lowerBound)
            let window = CMTimeRange(start: from, end: from + min(time(song.source.count), plan.duration - start))
            guard start < plan.duration else { continue }
            let track = try lanes[index % 2] ?? addTrack()
            lanes[index % 2] = track
            for span in spans {
                let range = span.intersection(window)
                guard range.isValid, range.duration > .zero else { continue }
                try track.insertTimeRange(range, of: audio, at: start + range.start - from)
            }
        }
        guard composition.duration <= plan.duration else { throw VideoCompositionBuilder.BuildError.unexpectedDuration }
        return TimelineAudio(plan: audioPlan, originals: originals, lanes: lanes, songs: songs)
    }

    private static func time(_ milliseconds: Int) -> CMTime { CMTime(value: Int64(milliseconds), timescale: 1000) }

    // Constructing hundreds of AVFoundation ramps can take several display frames.
    nonisolated func previewMix(_ settings: Soundtrack) async -> AVAudioMix {
        mix(settings)
    }

    func mix(_ settings: Soundtrack) -> AVAudioMix {
        mix(original: settings.original, music: settings.music, songs: settings.songs, ducks: settings.ducks, gains: settings.gains)
    }

    /// `songs` and `gains` may bring new volumes for what was built. Nil keeps the ones it was built with.
    func mix(original: Float, music: Float, songs changed: [Song]? = nil, ducks: [Duck] = [], gains: [Int: Float]? = nil) -> AVAudioMix {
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
                let gain = level * (gains?[piece.index] ?? piece.gain)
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
        let songs = changed.flatMap { $0.count == songs.count ? $0 : nil } ?? songs, ducks = Duck.merged(ducks)
        for lane in lanes.keys.sorted() {
            let input = AVMutableAudioMixInputParameters(track: lanes[lane])
            let own = songs.enumerated().filter { $0.offset % 2 == lane }.map(\.element)
            if let first = own.first, first.start > 0 { input.setVolume(0, at: .zero) }
            for song in own { envelope(input, song, min(max(music, 0), 1), ducks) }
            parameters.append(input)
        }
        mix.inputParameters = parameters
        return mix
    }

    /// Fades, joins and places where the music steps back become one line of straight pieces.
    private func envelope(_ input: AVMutableAudioMixInputParameters, _ song: Song, _ level: Float, _ ducks: [Duck]) {
        var points: Set<Int> = [song.start, song.end]
        for step in 0...8 {
            if song.fadeIn > 0 { points.insert(song.start + song.fadeIn * step / 8) }
            if song.fadeOut > 0 { points.insert(song.end - song.fadeOut * step / 8) }
        }
        for duck in ducks {
            points.formUnion([duck.range.lowerBound - Duck.fade, duck.range.lowerBound,
                              duck.range.upperBound, duck.range.upperBound + Duck.fade])
        }
        func volume(_ time: Int) -> Float {
            var part = 1.0
            if song.fadeIn > 0 { part = min(part, Double(time - song.start) / Double(song.fadeIn)) }
            if song.fadeOut > 0 { part = min(part, Double(song.end - time) / Double(song.fadeOut)) }
            return level * song.volume * Float(sin(max(0, part) * .pi / 2)) * Duck.level(ducks, at: time)
        }
        let line = points.filter { $0 >= song.start && $0 <= song.end }.sorted()
        input.setVolume(volume(song.start), at: Self.time(song.start))
        for (from, to) in zip(line, line.dropFirst()) {
            let (a, b) = (volume(from), volume(to))
            if abs(a - b) < 0.0005 { input.setVolume(a, at: Self.time(from)) } else {
                input.setVolumeRamp(fromStartVolume: a, toEndVolume: b,
                                    timeRange: CMTimeRange(start: Self.time(from), end: Self.time(to)))
            }
        }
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
