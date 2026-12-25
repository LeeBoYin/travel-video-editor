import AVFoundation
import Observation
import QuartzCore

/// The large preview. Shows stills while skimming and plays a clip or the part of it on the storyboard.
@MainActor @Observable
final class Monitor {
    struct Content: Equatable {
        let file: MediaFile
        /// Nil until the file has been read. Stills work, playback waits.
        let range: CMTimeRange?
    }

    static let rates: [Float] = [0.25, 0.5, 1, 1.5, 2, 4, 8]

    let still = SourcePreview(surface: .preview)
    let player = AVPlayer()
    private(set) var content: Content?
    /// Asset playback time.
    private(set) var time = CMTime.zero
    private(set) var playing = false
    /// The player keeps its last picture up until the matching still is ready.
    private(set) var showsPlayer = false
    var rate: Float = 1 { didSet { if playing { player.rate = rate } } }
    var muted = false { didSet { player.isMuted = muted } }

    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var clock: Any?
    @ObservationIgnored private var end: NSObjectProtocol?
    @ObservationIgnored private var starting: Task<Void, Never>?

    func show(_ next: Content?, in folder: URL?, at target: CMTime? = nil, moving: Bool = false) {
        if playing { halt() }
        showsPlayer = false
        self.folder = folder
        guard let next, let folder else {
            content = nil
            still.close()
            return
        }
        let changed = next != content
        content = next
        let start = next.range?.start ?? .zero
        time = bounded(target ?? start)
        if changed {
            still.replace(SourcePreviewReader(folder: folder, media: next.file, imageLimit: 1280, window: next.range),
                          at: fraction(time), moving: moving)
        } else if moving {
            still.move(to: fraction(time))
        } else {
            still.settle(at: fraction(time))
        }
    }

    /// Where a point of the clip lies, from 0 to 1.
    func time(at fraction: Double) -> CMTime {
        guard let range = content?.range else { return .zero }
        return bounded(range.start + CMTime(seconds: range.duration.seconds * fraction, preferredTimescale: 600_000))
    }

    func fraction(_ time: CMTime) -> Double {
        guard let range = content?.range, range.duration > .zero else { return 0 }
        return min(max((time - range.start).seconds / range.duration.seconds, 0), 1)
    }

    private func bounded(_ time: CMTime) -> CMTime {
        guard let range = content?.range else { return time }
        return min(max(time, range.start), range.end)
    }

    /// Plays from the current position, or from the start when it is at the end.
    func play(from target: CMTime? = nil) {
        guard let content, let range = content.range else { return }
        halt()
        var start = bounded(target ?? time)
        if (range.end - start).seconds < 0.05 { start = range.start }
        time = start
        playing = true
        starting = Task {
            guard let video = try? await VideoCache.shared.video(at: content.file.url), !Task.isCancelled else {
                if !Task.isCancelled { playing = false }
                return
            }
            let item = AVPlayerItem(asset: video.asset)
            item.forwardPlaybackEndTime = range.end
            item.audioTimePitchAlgorithm = .timeDomain
            player.replaceCurrentItem(with: item)
            let ready = await player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
            guard ready, !Task.isCancelled, playing else { return }
            observe(item, until: range.end)
            showsPlayer = true
            player.rate = rate
        }
    }

    func pause() {
        guard playing else { return }
        if showsPlayer { time = bounded(player.currentTime()) }
        halt()
        still.settle(at: fraction(time))
    }

    private func observe(_ item: AVPlayerItem, until limit: CMTime) {
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.time = self.bounded(now)
            }
        }
        end = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                     object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.time = limit
                self.halt()
                self.still.settle(at: 1)
            }
        }
    }

    private func halt() {
        starting?.cancel()
        starting = nil
        player.pause()
        if let clock { player.removeTimeObserver(clock) }
        if let end { NotificationCenter.default.removeObserver(end) }
        clock = nil
        end = nil
        playing = false
    }

    func close() {
        halt()
        player.replaceCurrentItem(with: nil)
        showsPlayer = false
        content = nil
        still.close()
    }
}
