import AVFoundation
import Observation

/// Keeps the folder readable for as long as AVPlayer can request bytes from it.
final class MediaFolderAccess {
    private let folder: URL
    private let hasAccess: Bool

    init(_ folder: URL) {
        self.folder = folder
        hasAccess = folder.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasAccess { folder.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
@Observable
final class ComparisonPlayback {
    struct Position {
        let frame: Int64
        let sourceID: RenderPlan.SourceID
        let targetPlaybackTime: CMTime
        let samplePTS: CMTime?
        let originalSeekTime: CMTime
    }

    struct Marker: Identifiable {
        var id: Int64 { position.frame }
        let position: Position
    }

    private enum PreviewError: LocalizedError {
        case noPlayableVideo
        case seekFailed

        var errorDescription: String? {
            switch self {
            case .noPlayableVideo: "影片沒有可合成的視訊區間"
            case .seekFailed: "無法定位對照畫面"
            }
        }
    }

    private struct Source {
        let original: OriginalVideo
        let canReadSamples: Bool
    }

    let originalPlayer = AVPlayer()
    let composedPlayer = AVPlayer()
    private(set) var plan: RenderPlan?
    private(set) var position: Position?
    private(set) var markers: [Marker] = []
    private(set) var playing = false
    private(set) var seeking = false
    private(set) var showingOriginal = false
    private(set) var error: String?
    private(set) var truncatedSources: Set<RenderPlan.SourceID> = []

    @ObservationIgnored private var access: MediaFolderAccess?
    @ObservationIgnored private var sources: [RenderPlan.SourceID: Source] = [:]
    @ObservationIgnored private var originalID: RenderPlan.SourceID?
    @ObservationIgnored private var timeObservation: Any?
    @ObservationIgnored private var endObservation: NSObjectProtocol?
    @ObservationIgnored private var originalStatus: NSKeyValueObservation?
    @ObservationIgnored private var composedStatus: NSKeyValueObservation?
    @ObservationIgnored private var seekID = 0
    @ObservationIgnored private var seekResults: [Bool] = []
    @ObservationIgnored private var clockStatus: NSKeyValueObservation?
    @ObservationIgnored private var sourceSync: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init() {
        for player in [originalPlayer, composedPlayer] {
            player.isMuted = true
            player.actionAtItemEnd = .pause
            player.automaticallyWaitsToMinimizeStalling = false
        }
    }

    func load(folder: URL, files: [MediaFile]) async {
        close()
        let generation = generation
        let access = MediaFolderAccess(folder)
        do {
            var clips: [RenderPlan.Clip] = []
            var truncated: Set<RenderPlan.SourceID> = []
            var loaded: [RenderPlan.SourceID: Source] = [:]
            for file in files {
                let original = try await OriginalVideo.load(url: file.url)
                let supportsCursor = try await original.track.load(.canProvideSampleCursors)
                try Task.checkCancellation()
                guard let range = original.playableTimeRanges.max(by: { $0.duration < $1.duration }),
                      let frameCount = RenderPlan.wholeFrames(inSourceDuration: range.duration),
                      frameCount > 0 else { throw PreviewError.noPlayableVideo }
                if original.playableTimeRanges.count > 1 { truncated.insert(file.relativePath) }
                clips.append(.init(sourceID: file.relativePath, sourcePlaybackRange: range,
                                   geometry: original.geometry, frameCount: frameCount))
                loaded[file.relativePath] = Source(original: original, canReadSamples: supportsCursor)
            }
            let plan = try RenderPlan(clips: clips)
            let result = try VideoCompositionBuilder.build(plan: plan, sources: loaded.mapValues(\.original))
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            self.access = access
            self.sources = loaded
            truncatedSources = truncated
            self.plan = plan
            let item = result.makePlayerItem()
            composedPlayer.replaceCurrentItem(with: item)
            composedStatus = observeStatus(of: item, on: composedPlayer)
            observeCompositionEnd(item)
            observeCompositionClock()
            timeObservation = composedPlayer.addPeriodicTimeObserver(
                forInterval: RenderPlan.frameDuration, queue: .main
            ) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation, self.playing, !self.seeking else { return }
                    self.updateDuringPlayback(at: time)
                }
            }
            seek(to: 0)
        } catch where !Task.isCancelled && self.generation == generation {
            self.error = error.localizedDescription
        } catch {}
    }

    func close() {
        generation += 1
        playing = false
        cancelSeeks()
        if let timeObservation { composedPlayer.removeTimeObserver(timeObservation) }
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        timeObservation = nil
        endObservation = nil
        originalStatus = nil
        composedStatus = nil
        clockStatus = nil
        composedPlayer.replaceCurrentItem(with: nil)
        originalPlayer.replaceCurrentItem(with: nil)
        access = nil
        sources = [:]
        originalID = nil
        plan = nil
        position = nil
        markers = []
        truncatedSources = []
        seeking = false
        showingOriginal = false
        error = nil
    }

    func togglePlay() {
        guard let position, !seeking else { return }
        if playing {
            pause()
        } else {
            let frame = position.frame == plan.map({ $0.frameCount - 1 }) ? 0 : position.frame
            seek(to: frame, playAfter: true)
        }
    }

    func pause() {
        guard playing else { return }
        seek(to: frame(at: composedPlayer.currentTime()) ?? position?.frame ?? 0)
    }

    func step(_ delta: Int64) {
        guard let position else { return }
        let current = playing ? frame(at: composedPlayer.currentTime()) ?? position.frame : position.frame
        seek(to: current + delta)
    }

    func addMarker() {
        guard let position, !playing, !seeking, !markers.contains(where: { $0.id == position.frame }) else {
            return
        }
        markers.append(Marker(position: position))
    }

    func seek(to requestedFrame: Int64, playAfter: Bool = false) {
        guard let plan else { return }
        let frame = min(max(0, requestedFrame), plan.frameCount - 1)
        guard let position = locate(frame: frame),
              let item = prepareOriginal(for: position.sourceID) else { return }
        cancelSeeks()
        playing = false
        seeking = true
        showingOriginal = false
        self.position = position
        error = nil
        let seekID = seekID
        // Submit both requests in this turn. Completion handlers from canceled
        // seeks cannot update the state of a newer seek.
        let complete: @Sendable (Bool) -> Void = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.seekID == seekID, self.originalPlayer.currentItem === item else { return }
                self.seekResults.append(finished)
                guard self.seekResults.count == 2 else { return }
                self.seeking = false
                guard self.seekResults.allSatisfy({ $0 }) else {
                    self.error = PreviewError.seekFailed.localizedDescription
                    return
                }
                self.showingOriginal = true
                if playAfter {
                    self.playing = true
                    self.composedPlayer.play()
                }
            }
        }
        composedPlayer.seek(to: RenderPlan.time(atFrame: frame), toleranceBefore: .zero,
                            toleranceAfter: .zero, completionHandler: complete)
        originalPlayer.seek(to: position.originalSeekTime, toleranceBefore: .zero, toleranceAfter: .zero,
                            completionHandler: complete)
    }

    private func cancelSeeks() {
        seekID += 1
        seekResults.removeAll()
        sourceSync?.cancel()
        sourceSync = nil
        composedPlayer.pause()
        originalPlayer.pause()
        composedPlayer.currentItem?.cancelPendingSeeks()
        originalPlayer.currentItem?.cancelPendingSeeks()
    }

    private func locate(frame: Int64) -> Position? {
        guard let target = plan?.sourcePosition(atOutputFrame: frame),
              let source = sources[target.sourceID] else { return nil }
        let targetTime = target.playbackTime
        if source.canReadSamples,
           let edit = source.original.timing.edit(atPlaybackTime: targetTime),
           let mediaTime = edit.mediaTime(atPlaybackTime: targetTime),
           let cursor = source.original.track.makeSampleCursor(presentationTimeStamp: mediaTime),
           let seekTime = edit.playbackTime(forSamplePTS: cursor.presentationTimeStamp,
                                            duration: cursor.currentSampleDuration) {
            return Position(frame: frame, sourceID: target.sourceID, targetPlaybackTime: targetTime,
                            samplePTS: cursor.presentationTimeStamp, originalSeekTime: seekTime)
        }
        return Position(frame: frame, sourceID: target.sourceID, targetPlaybackTime: targetTime,
                        samplePTS: nil, originalSeekTime: targetTime)
    }

    private func prepareOriginal(for sourceID: RenderPlan.SourceID) -> AVPlayerItem? {
        if originalID == sourceID, let item = originalPlayer.currentItem, item.status != .failed {
            return item
        }
        guard let source = sources[sourceID] else { return nil }
        showingOriginal = false
        originalPlayer.pause()
        originalPlayer.currentItem?.cancelPendingSeeks()
        let item = AVPlayerItem(asset: source.original.asset)
        originalPlayer.replaceCurrentItem(with: item)
        originalStatus = observeStatus(of: item, on: originalPlayer)
        originalID = sourceID
        return item
    }

    private func frame(at time: CMTime) -> Int64? {
        guard let plan, let frame = RenderPlan.wholeFrames(inSourceDuration: time) else { return nil }
        return min(frame, plan.frameCount - 1)
    }

    private func updateDuringPlayback(at time: CMTime) {
        guard let frame = frame(at: time) else { return }
        if position?.frame != frame {
            position = locate(frame: frame)
        }
        guard let position else { return }
        let changedSource = originalID != position.sourceID
        let currentTime = originalPlayer.currentTime()
        let drift = abs((currentTime - position.targetPlaybackTime).seconds)
        guard changedSource || (sourceSync == nil && (!showingOriginal || !drift.isFinite || drift > 0.12)) else {
            return
        }
        sourceSync?.cancel()
        guard let item = prepareOriginal(for: position.sourceID) else { return }
        originalPlayer.pause()
        originalPlayer.currentItem?.cancelPendingSeeks()
        let target = position.originalSeekTime
        sourceSync = Task { [weak self, originalPlayer] in
            guard !Task.isCancelled else { return }
            let completed = await originalPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, let self, originalPlayer.currentItem === item else { return }
            self.sourceSync = nil
            self.showingOriginal = completed
            self.followCompositionClock()
        }
    }

    private func observeStatus(of item: AVPlayerItem, on player: AVPlayer) -> NSKeyValueObservation {
        item.observe(\.status, options: [.initial, .new]) { [weak self, weak player] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, let player, player.currentItem === item else { return }
                self.cancelSeeks()
                self.playing = false
                self.seeking = false
                self.error = item.error?.localizedDescription ?? "無法播放影片"
            }
        }
    }

    private func observeCompositionClock() {
        clockStatus = composedPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.followCompositionClock() }
        }
    }

    private func followCompositionClock() {
        if playing && showingOriginal && sourceSync == nil && composedPlayer.timeControlStatus == .playing {
            originalPlayer.play()
        } else {
            originalPlayer.pause()
        }
    }

    private func observeCompositionEnd(_ item: AVPlayerItem) {
        endObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playing, self.composedPlayer.currentItem === item,
                      let plan = self.plan else { return }
                self.seek(to: plan.frameCount - 1)
            }
        }
    }
}
