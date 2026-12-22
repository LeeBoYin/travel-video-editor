import AVFoundation
import Observation

struct Soundtrack: Equatable {
    var url: URL?
    var original: Float = 0.3
    var music: Float = 1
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
            throw VideoCompositionBuilder.BuildError.rangeOutsideSource(file.relativePath)
        }
        return .init(sourceID: file.relativePath, sourcePlaybackRange: window.sourceRange,
                     geometry: geometry, frameCount: window.frameCount, playableRange: playable)
    }

    static func build(files: [MediaFile], trims: [URL: SlipTrim], music: URL?,
                      effects: RenderPlan.Effects = .init()) async throws -> Timeline {
        var sources: [RenderPlan.SourceID: OriginalVideo] = [:]
        var clips: [RenderPlan.Clip] = []
        for file in files {
            try Task.checkCancellation()
            let source = try await OriginalVideo.load(url: file.url)
            sources[file.relativePath] = source
            clips.append(try clip(file: file, geometry: source.geometry,
                                  ranges: source.playableTimeRanges, trim: trims[file.url]))
        }
        let plan = try RenderPlan(clips: clips, effects: effects)
        let composition = AVMutableComposition()
        let video = try VideoCompositionBuilder.build(plan: plan, sources: sources, into: composition)
        let audio = try await TimelineAudio.build(composition: composition, plan: plan,
                                                  sources: sources, music: music)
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
    private(set) var timeline: Timeline?
    private(set) var frame: Int64 = 0
    private(set) var playing = false
    private(set) var error: String?
    @ObservationIgnored private var access: [MediaFolderAccess] = []
    @ObservationIgnored private var clock: Any?
    @ObservationIgnored private var end: NSObjectProtocol?
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var ended = false

    private(set) var previewIndex: Int?
    private(set) var previewRange: Range<Int64>?

    func load(folder: URL, files: [MediaFile], trims: [URL: SlipTrim], soundtrack: Soundtrack,
              effects: RenderPlan.Effects, initialPreview: Int? = nil) async {
        close()
        let token = revision
        let resources = ([folder] + [soundtrack.url].compactMap { $0 }).map(MediaFolderAccess.init)
        do {
            let result = try await Timeline.build(files: files, trims: trims, music: soundtrack.url, effects: effects)
            guard token == revision, !Task.isCancelled else { return }
            access = resources
            timeline = result
            let item = result.video.makePlayerItem()
            item.audioMix = result.audio.mix(original: soundtrack.original, music: soundtrack.music)
            status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor in
                    guard let self, self.player.currentItem === item else { return }
                    self.playing = false
                    self.error = item.error?.localizedDescription ?? "無法播放合成影片"
                }
            }
            player.replaceCurrentItem(with: item)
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
                    guard let self, let item, self.player.currentItem === item, !self.seeking,
                          self.playing, item.currentTime() >= RenderPlan.time(
                            atFrame: self.previewRange?.upperBound ?? result.plan.frameCount) else { return }
                    self.frame = (self.previewRange?.upperBound ?? result.plan.frameCount) - 1
                    self.ended = true
                    self.playing = false
                }
            }
            // Some edited sources initially settle several frames past the first cut.
            if let initialPreview { preview(initialPreview) } else { seek(0) }
        } catch where token == revision && !Task.isCancelled {
            self.error = error.localizedDescription
        } catch {}
    }

    func updateMix(_ settings: Soundtrack) {
        player.currentItem?.audioMix = timeline?.audio.mix(original: settings.original, music: settings.music)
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
        previewIndex = index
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
        player.currentItem?.forwardPlaybackEndTime = previewRange.map {
            RenderPlan.time(atFrame: $0.upperBound)
        } ?? .invalid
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

    func close() {
        revision += 1
        player.pause()
        if let clock { player.removeTimeObserver(clock) }
        if let end { NotificationCenter.default.removeObserver(end) }
        clock = nil
        end = nil
        status = nil
        player.replaceCurrentItem(with: nil)
        previewRange = nil
        previewIndex = nil
        timeline = nil
        access = []
        frame = 0
        playing = false
        seeking = false
        ended = false
        error = nil
    }
}
