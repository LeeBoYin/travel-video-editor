import AVFoundation
import Observation

struct Soundtrack: Equatable {
    /// Songs with the place of their file.
    var songs: [Song] = []
    var ducks: [Duck] = []
    /// Levels for everything at once. Each shot and song has its own on top.
    var original: Float = 1
    var music: Float = 1
    var transition = AudioTransition()
    var gains: [Int: Float] = [:]

    var urls: [URL] { Array(Set(songs.compactMap(\.url))) }

    /// What is left when only volumes change. While this stays the same, the film needs no new composition.
    var structure: Soundtrack {
        var plain = self
        plain.ducks = []
        plain.original = 1
        plain.music = 1
        plain.gains = gains.mapValues { $0 > 0 ? 1 : 0 }
        for index in plain.songs.indices {
            plain.songs[index].volume = 1
            plain.songs[index].fadeIn = 0
            plain.songs[index].fadeOut = 0
        }
        return plain
    }
}

/// One picture in the film. A file may appear several times with different framing.
struct TimelineShot: Hashable {
    /// Nil for a photo or a colour, which is drawn instead.
    var file: MediaFile? = nil
    /// Nil plays the first two seconds.
    var trim: SlipTrim? = nil
    var still: Still? = nil
    /// Nil leaves bars beside a tall picture.
    var portrait: Project.Portrait? = nil
    var transition: Project.Transition? = nil
    /// Words that start with this shot and may run on over the next ones.
    var title: Still? = nil

    /// The file that has to be there for this shot.
    var url: URL? {
        if case .photo(let url, _, _, _, _)? = still?.content { return url }
        return file?.url
    }
}

/// Keep the composition and mix usable by both AVPlayerItem and an export session.
struct Timeline {
    let plan: RenderPlan
    let video: VideoCompositionBuilder.Result
    let audio: TimelineAudio

    static func clip(file: MediaFile, geometry: RenderPlan.Geometry, ranges: [CMTimeRange],
                     trim: SlipTrim?) throws -> RenderPlan.Clip {
        guard let span = ranges.max(by: { $0.duration < $1.duration }),
              let capacity = RenderPlan.wholeFrames(inSourceDuration: span.duration),
              let window = trim ?? SlipTrim(playableRange: span, frameCount: min(120, capacity)),
              let playable = ranges.first(where: { $0.containsTimeRange(window.sourceRange) }) else {
            throw VideoCompositionBuilder.BuildError.rangeOutsideSource(file.url.path)
        }
        return .init(sourceID: file.url.path, sourcePlaybackRange: window.sourceRange,
                     geometry: geometry, frameCount: window.frameCount, playableRange: playable)
    }

    static func build(shots: [TimelineShot], sound: Soundtrack = .init(),
                      effects: RenderPlan.Effects = .init()) async throws -> Timeline {
        var sources: [RenderPlan.SourceID: OriginalVideo] = [:]
        var clips: [RenderPlan.Clip] = []
        func load(_ url: URL) async throws -> OriginalVideo {
            if let loaded = sources[url.path] { return loaded }
            let source = try await OriginalVideo.load(url: url)
            sources[url.path] = source
            return source
        }
        // A few at a time. The loop below finds them finished.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, still) in Set(shots.flatMap { [$0.still, $0.title] }.compactMap(\.self)).enumerated() {
                if index >= 3 { try await group.next() }
                group.addTask { _ = try await StillStore.shared.video(of: still) }
            }
            try await group.waitForAll()
        }
        for shot in shots {
            try Task.checkCancellation()
            var next: RenderPlan.Clip
            if let still = shot.still {
                let url = try await StillStore.shared.video(of: still)
                let source = try await load(url)
                let whole = CMTimeRange(start: .zero, duration: RenderPlan.time(atFrame: still.length))
                next = .init(sourceID: url.path,
                             sourcePlaybackRange: CMTimeRange(start: RenderPlan.time(atFrame: Still.handle),
                                                              duration: RenderPlan.time(atFrame: still.frames)),
                             geometry: source.geometry, frameCount: still.frames, playableRange: whole)
            } else if let file = shot.file {
                let source = try await load(file.url)
                next = try clip(file: file, geometry: source.geometry, ranges: source.playableTimeRanges, trim: shot.trim)
                if source.geometry.isPortrait, let portrait = shot.portrait {
                    next.fill = switch portrait.fill {
                    case .blur: .blur
                    case .crop: .crop(portrait.offset)
                    case .black: .fit
                    }
                }
            } else { continue }
            next.transition = shot.transition
            clips.append(next)
        }
        let plan = try RenderPlan(clips: clips, effects: effects)
        var backdrops: [Int: OriginalVideo] = [:], titles: [VideoCompositionBuilder.Title] = []
        for index in plan.segments.indices {
            let segment = plan.videoSegment(at: index)
            if segment.fill == .blur, let source = sources[segment.sourceID] {
                let url = try await StillStore.shared.backdrop(of: source, segment.sourcePlaybackRange,
                                                               frames: Int64(segment.outputFrames.count))
                backdrops[index] = try await OriginalVideo.load(url: url)
            }
            if let title = shots[index].title {
                let start = plan.segments[index].outputFrames.lowerBound
                let video = try await OriginalVideo.load(url: try await StillStore.shared.video(of: title))
                titles.append(.init(video: video, frames: start..<min(plan.frameCount, start + title.frames)))
            }
        }
        let composition = AVMutableComposition()
        let video = try VideoCompositionBuilder.build(plan: plan, sources: sources, backdrops: backdrops, titles: titles,
                                                      into: composition)
        let audio = try await TimelineAudio.build(composition: composition, plan: plan, sources: sources,
                                                  songs: sound.songs, transition: sound.transition, gains: sound.gains)
        guard composition.duration == plan.duration else {
            throw VideoCompositionBuilder.BuildError.unexpectedDuration
        }
        return Timeline(plan: plan, video: video, audio: audio)
    }
}

extension RenderPlan {
    /// Half-open, absolute timeline frames. Do not borrow from a second neighbor.
    func previewFrames(around index: Int, focused: Bool = false) -> Range<Int64>? {
        guard segments.indices.contains(index) else { return nil }
        let current = segments[index].outputFrames
        let cut = current.upperBound
        let hasNext = index + 1 < segments.count
        guard !focused || hasNext else { return nil }
        let left = focused ? current : segments[max(0, index - 1)].outputFrames
        let start = max(left.lowerBound, (focused ? cut : current.lowerBound) - 90)
        let tail = hasNext ? min(90, segments[index + 1].outputFrames.upperBound - cut) : 0
        return start..<(cut + tail)
    }
}

@MainActor @Observable
final class TimelinePlayback {
    let player = AVPlayer()
    /// Shown by the view from the start, because the film is prepared on it.
    let layer = AVPlayerLayer()
    private(set) var timeline: Timeline?
    private(set) var frame: Int64 = 0 { didSet { if frame != oldValue { didMove?(frame) } } }
    private(set) var playing = false
    private(set) var error: String?
    @ObservationIgnored var didMove: ((Int64) -> Void)?
    /// Called when playback reaches the end by itself.
    @ObservationIgnored var didEnd: (() -> Void)?
    @ObservationIgnored private var access: [MediaFolderAccess] = []
    @ObservationIgnored private var clock: Any?
    @ObservationIgnored private var end: NSObjectProtocol?
    /// Stops a part of the film on its last picture. `forwardPlaybackEndTime` would do so too, but every
    /// change of it restarts the HDR conversion, and the next picture comes out too pale.
    @ObservationIgnored private var stop: Any?
    @ObservationIgnored private let stopQueue = DispatchQueue(label: "local.tempo.stop", qos: .userInteractive)
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var pendingMix: Soundtrack?
    @ObservationIgnored private var mixTask: Task<Void, Never>?

    private struct Resume {
        let frame: Int64
        let playing: Bool
        let ended: Bool
        let preview: Int?
        let focused: Bool
    }
    @ObservationIgnored private var pendingResume: Resume?
    @ObservationIgnored private var focusedPreview = false
    private(set) var previewIndex: Int?
    private(set) var previewRange: Range<Int64>?

    func load(shots: [TimelineShot], soundtrack: Soundtrack,
              effects: RenderPlan.Effects, initialPreview: Int? = nil) async {
        guard !Task.isCancelled else { return }
        // Retain the request across multiple cancelled builds while comparing settings.
        let resume = timeline == nil ? pendingResume :
            Resume(frame: frame, playing: playing, ended: ended, preview: previewIndex, focused: focusedPreview)
        close()
        pendingResume = resume
        let token = revision
        let resources = soundtrack.urls.map(MediaFolderAccess.init)
        do {
            let result = try await Timeline.build(shots: shots, sound: soundtrack, effects: effects)
            guard token == revision, !Task.isCancelled else { return }
            let mix = await result.audio.previewMix(soundtrack)
            guard token == revision, !Task.isCancelled else { return }
            let item = result.video.makePlayerItem()
            item.audioMix = mix
            player.replaceCurrentItem(with: item)
            await result.video.warmUp(layer)
            guard token == revision, !Task.isCancelled else {
                if player.currentItem === item { player.replaceCurrentItem(with: nil) }
                return
            }
            access = resources
            timeline = result
            status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor in
                    guard let self, self.player.currentItem === item else { return }
                    self.playing = false
                    self.error = item.error?.localizedDescription ?? "無法播放合成影片"
                }
            }
            clock = player.addPeriodicTimeObserver(forInterval: RenderPlan.time(atFrame: 2), queue: .main) {
                [weak self, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self, let item, self.player.currentItem === item, !self.seeking,
                          let value = RenderPlan.wholeFrames(inSourceDuration: item.currentTime()) else { return }
                    self.frame = min(value, (self.previewRange?.upperBound ?? result.plan.frameCount) - 1)
                }
            }
            end = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                         object: item, queue: .main) { [weak self, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self, let item, self.player.currentItem === item, !self.seeking, self.playing,
                          item.currentTime() >= result.plan.duration else { return }
                    self.finish(at: result.plan.frameCount - 1)
                }
            }
            // Some edited sources initially settle several frames past the first cut.
            pendingResume = nil
            if let resume {
                if let index = resume.preview,
                   let range = result.plan.previewFrames(around: index, focused: resume.focused) {
                    // Replay the same excerpt for A/B comparison, but respect manual pause.
                    focusedPreview = resume.focused
                    previewIndex = index
                    previewRange = range
                    playing = resume.playing || resume.ended
                    position(at: playing ? range.lowerBound : resume.frame)
                } else {
                    playing = resume.playing
                    seek(resume.frame)
                    ended = resume.ended
                }
            } else if let initialPreview {
                preview(initialPreview)
            } else {
                seek(0)
            }
        } catch where token == revision && !Task.isCancelled {
            self.error = error.localizedDescription
        } catch {}
    }

    func updateMix(_ settings: Soundtrack) {
        guard let audio = timeline?.audio, let item = player.currentItem else { return }
        // Coalesce slider events. Only one mix is built at a time for this item.
        pendingMix = settings
        guard mixTask == nil else { return }
        mixTask = Task { [weak self] in
            guard let self else { return }
            while let next = pendingMix {
                pendingMix = nil
                let mix = await audio.previewMix(next)
                guard !Task.isCancelled, player.currentItem === item else { return }
                if pendingMix == nil { item.audioMix = mix }
            }
            mixTask = nil
        }
    }

    func toggle() {
        playing.toggle()
        if !playing { player.pause() }
        else if ended { position(at: previewRange?.lowerBound ?? 0) }
        else if !seeking { player.play() }
    }

    // Read the live playhead when a keyboard shortcut fires. SwiftUI may retain
    // the original shortcut action while the displayed selection changes.
    var targetIndex: Int {
        previewIndex ?? timeline?.plan.segments.firstIndex { $0.outputFrames.contains(frame) } ?? 0
    }

    func preview(_ index: Int, focused: Bool = false) {
        guard let range = timeline?.plan.previewFrames(around: index, focused: focused) else { return }
        focusedPreview = focused
        previewIndex = index
        previewRange = range
        playing = true
        position(at: range.lowerBound)
    }

    /// Plays part of the film.
    func play(_ range: Range<Int64>) {
        guard timeline != nil, !range.isEmpty else { return }
        previewIndex = nil
        previewRange = range
        playing = true
        position(at: range.lowerBound)
    }

    func seek(_ target: Int64) {
        previewIndex = nil
        previewRange = nil
        position(at: target)
    }

    private func position(at target: Int64) {
        guard let timeline else { return }
        revision += 1
        let token = revision
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        setStop(at: previewRange.map(\.upperBound))
        seeking = true
        ended = false
        frame = min(max(0, target), timeline.plan.frameCount - 1)
        player.seek(to: RenderPlan.time(atFrame: frame), toleranceBefore: .zero, toleranceAfter: .zero) {
            [weak self] finished in
            Task { @MainActor in
                guard let self, token == self.revision else { return }
                self.seeking = false
                if !finished { self.playing = false }
                if self.playing { self.player.play() }
            }
        }
    }

    private func finish(at last: Int64) {
        frame = last
        ended = true
        playing = false
        didEnd?()
    }

    private func setStop(at end: Int64?) {
        if let stop {
            player.removeTimeObserver(stop)
            // One that already fired must not pause what comes next.
            stopQueue.sync {}
        }
        stop = nil
        guard let end, let timeline, end < timeline.plan.frameCount else { return }
        let token = revision, player = player
        // Half way through the last picture leaves time to stop before the next one.
        let time = RenderPlan.time(atFrame: end) - CMTime(value: 1, timescale: 120)
        stop = player.addBoundaryTimeObserver(forTimes: [NSValue(time: time)], queue: stopQueue) { [weak self] in
            player.rate = 0
            Task { @MainActor in
                guard let self, token == self.revision, self.playing else { return }
                if RenderPlan.wholeFrames(inSourceDuration: player.currentTime()) != end - 1 {
                    _ = await player.seek(to: RenderPlan.time(atFrame: end - 1), toleranceBefore: .zero, toleranceAfter: .zero)
                    guard token == self.revision else { return }
                }
                self.finish(at: end - 1)
            }
        }
    }

    func close() {
        revision += 1
        setStop(at: nil)
        mixTask?.cancel()
        mixTask = nil
        pendingMix = nil
        player.pause()
        if let clock { player.removeTimeObserver(clock) }
        if let end { NotificationCenter.default.removeObserver(end) }
        clock = nil
        end = nil
        status = nil
        player.replaceCurrentItem(with: nil)
        previewRange = nil
        previewIndex = nil
        pendingResume = nil
        timeline = nil
        access = []
        frame = 0
        playing = false
        seeking = false
        ended = false
        error = nil
    }
}
