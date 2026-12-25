import AVFoundation
import Observation

/// Plays the storyboard with its music, without leaving the view the user is working in.
@MainActor @Observable
final class Film {
    private struct Contents: Equatable {
        var cards: [UUID]
        var shots: [TimelineShot]
        var sound: Soundtrack
        var effects: RenderPlan.Effects
    }

    let playback = TimelinePlayback()
    /// Over the still preview, from the first picture until the user looks at something else.
    private(set) var isUp = false
    /// The card being played. Changes once per shot, so the storyboard is not redrawn for every frame.
    private(set) var current: UUID?
    @ObservationIgnored private let store: ProjectStore
    @ObservationIgnored private var loaded: Contents?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Still waiting for more edits. Playing does not wait.
    @ObservationIgnored private var delayed = false
    /// Asked for while the film is still being put together.
    private var wanted: Range<Int64>?
    /// More parts to play after this one.
    @ObservationIgnored private var queue: [Range<Int64>] = []
    @ObservationIgnored var didEnd: (() -> Void)?

    init(store: ProjectStore) {
        self.store = store
        playback.didMove = { [weak self] _ in self?.follow() }
        playback.didEnd = { [weak self] in
            guard let self else { return }
            if queue.isEmpty { return didEnd?() ?? () }
            playback.play(queue.removeFirst())
            follow()
        }
    }

    var waiting: Bool { wanted != nil }
    var playing: Bool { playback.playing || waiting }

    private var contents: Contents? {
        let film = store.catalog.film
        return film.isEmpty ? nil : Contents(cards: film.map(\.card), shots: film.map(\.picture),
                                             sound: store.soundtrack, effects: store.effects)
    }

    // MARK: Places in the film

    /// Output frames of each card. Cards without their file are not in the film.
    var ranges: [Catalog.FilmShot] { store.catalog.film }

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

    /// Parts that touch play through without a stop in between.
    func play(_ ranges: [Range<Int64>]) {
        var joined: [Range<Int64>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, last.upperBound == range.lowerBound { joined[joined.count - 1] = last.lowerBound..<range.upperBound }
            else { joined.append(range) }
        }
        guard let first = joined.first else { return }
        play(first)
        queue = Array(joined.dropFirst())
    }

    func play(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        queue = []
        wanted = range
        if delayed { loaded = nil }
        prepare()
        start()
    }

    func pause() {
        wanted = nil
        queue = []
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
        queue = []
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
            end += shot.still?.frames ?? shot.trim?.frameCount ?? 0
            return playback.frame < end
        }
        let next = index.map { loaded.cards[$0] }
        if next != current { current = next }
    }

    /// True when the film that is loaded shows this already. Volumes change while it plays on.
    private func settle(_ next: Contents?) -> Bool {
        guard next != loaded else { return true }
        guard let next, var old = loaded, playback.error == nil else { return false }
        old.sound = old.sound.structure
        var plain = next
        plain.sound = next.sound.structure
        guard old == plain else { return false }
        loaded = next
        playback.updateMix(next.sound)
        return true
    }

    /// Puts the film together ahead of time, so playing starts at once. `delay` waits for more edits.
    func prepare(after delay: Duration = .zero) {
        let next = contents
        guard !settle(next) else { return }
        loading?.cancel()
        playback.close()
        loaded = next
        delayed = next != nil && delay > .zero
        guard let next else { return }
        loading = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            delayed = false
            await playback.load(shots: next.shots, soundtrack: next.sound, effects: next.effects)
            guard !Task.isCancelled else { return }
            if let loaded, loaded.sound != next.sound { playback.updateMix(loaded.sound) }
            if playback.error != nil { wanted = nil }
            start()
        }
    }

    /// Call after edits. A film that no longer matches the storyboard stops.
    func refresh(preparing: Bool) {
        guard !settle(contents) else { return }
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
