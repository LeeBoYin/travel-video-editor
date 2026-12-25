import AVFoundation
import Observation

/// Plays the storyboard with its music, without leaving the view the user is working in.
@MainActor @Observable
final class Film {
    private struct Contents: Equatable {
        var folder: URL
        var cards: [UUID]
        var shots: [TimelineShot]
        var music: URL?
        var transition: AudioTransition
        var gains: [Int: Float]
        var effects: RenderPlan.Effects
    }

    let playback = TimelinePlayback()
    /// Over the still preview, from the first picture until the user looks at something else.
    private(set) var isUp = false
    /// The card being played. Changes once per shot, so the storyboard is not redrawn for every frame.
    private(set) var current: UUID?
    var soundtrack = Soundtrack() { didSet { if loaded != nil, soundtrack != oldValue { playback.updateMix(soundtrack) } } }
    var effects = RenderPlan.Effects()

    @ObservationIgnored private let store: ProjectStore
    @ObservationIgnored private var loaded: Contents?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Still waiting for more edits. Playing does not wait.
    @ObservationIgnored private var delayed = false
    /// Asked for while the film is still being put together.
    private var wanted: Range<Int64>?
    @ObservationIgnored var didEnd: (() -> Void)?

    init(store: ProjectStore) {
        self.store = store
        playback.didMove = { [weak self] _ in self?.follow() }
        playback.didEnd = { [weak self] in self?.didEnd?() }
    }

    var waiting: Bool { wanted != nil }
    var playing: Bool { playback.playing || waiting }

    private var contents: Contents? {
        guard let folder = store.folder else { return nil }
        let catalog = store.catalog
        let found = catalog.shots.compactMap { shot in
            catalog.clip(ofCard: shot.card)?.file.map { (shot.card, TimelineShot(file: $0, trim: shot.trim)) }
        }
        return found.isEmpty ? nil : Contents(folder: folder, cards: found.map(\.0), shots: found.map(\.1),
                                              music: soundtrack.url, transition: soundtrack.transition,
                                              gains: soundtrack.gains, effects: effects)
    }

    // MARK: Places in the film

    /// Output frames of each card. Cards without their file are not in the film.
    var ranges: [(card: UUID, frames: Range<Int64>)] {
        var start: Int64 = 0
        let catalog = store.catalog
        return catalog.shots.compactMap { shot in
            guard catalog.clip(ofCard: shot.card)?.file != nil else { return nil }
            defer { start += shot.frames }
            return (shot.card, start..<(start + shot.frames))
        }
    }

    var frameCount: Int64 { ranges.last?.frames.upperBound ?? 0 }

    func range(of card: UUID) -> Range<Int64>? { ranges.first { $0.card == card }?.frames }

    /// A shot with a second and a half before and after it, never reaching past its neighbours.
    func seam(around card: UUID) -> Range<Int64>? {
        let all = ranges
        guard let index = all.firstIndex(where: { $0.card == card }) else { return nil }
        let shot = all[index].frames
        let before = index > 0 ? all[index - 1].frames.lowerBound : shot.lowerBound
        let after = index + 1 < all.count ? all[index + 1].frames.upperBound : shot.upperBound
        return max(before, shot.lowerBound - 90)..<min(after, shot.upperBound + 90)
    }

    // MARK: Playing

    func play(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        wanted = range
        if delayed { loaded = nil }
        prepare()
        start()
    }

    func pause() {
        wanted = nil
        if playback.playing { playback.toggle() }
    }

    /// Gives the preview back to stills and single clips.
    func hide() {
        pause()
        if isUp { isUp = false }
        if current != nil { current = nil }
    }

    func seek(to frame: Int64) {
        wanted = nil
        prepare()
        guard playback.timeline != nil else { return }
        isUp = true
        playback.seek(frame)
        follow()
    }

    private func start() {
        guard playback.timeline != nil, let range = wanted else { return }
        wanted = nil
        isUp = true
        playback.play(range)
        follow()
    }

    private func follow() {
        guard isUp, let loaded else { return }
        var end: Int64 = 0
        let index = loaded.shots.firstIndex { shot in
            end += shot.trim?.frameCount ?? 0
            return playback.frame < end
        }
        let next = index.map { loaded.cards[$0] }
        if next != current { current = next }
    }

    /// Puts the film together ahead of time, so playing starts at once. `delay` waits for more edits.
    func prepare(after delay: Duration = .zero) {
        let next = contents
        guard next != loaded else { return }
        loading?.cancel()
        playback.close()
        loaded = next
        delayed = next != nil && delay > .zero
        guard let next else { return }
        loading = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            delayed = false
            let settings = soundtrack
            await playback.load(folder: next.folder, shots: next.shots, soundtrack: settings, effects: next.effects)
            guard !Task.isCancelled else { return }
            if settings != soundtrack { playback.updateMix(soundtrack) }
            if playback.error != nil { wanted = nil }
            start()
        }
    }

    /// Call after edits. A film that no longer matches the storyboard stops.
    func refresh(preparing: Bool) {
        guard contents != loaded else { return }
        let wasUp = isUp
        hide()
        if preparing { prepare(after: .milliseconds(wasUp ? 100 : 400)) } else { close() }
    }

    func close() {
        loading?.cancel()
        hide()
        playback.close()
        loaded = nil
    }

    /// Lets tests wait for loading.
    func finishLoading() async { await loading?.value }
}
