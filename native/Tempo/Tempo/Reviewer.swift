import AppKit
import CoreMedia
import Observation

/// Reviewing state that is not part of the film: what is selected, hovered and filtered.
/// Every review goes through here, whether it came from a key, a button or a menu.
@MainActor @Observable
final class Reviewer {
    enum Filter: CaseIterable, Hashable {
        case unreviewed, keep, maybe, reject, all

        var mark: Project.Mark? {
            switch self {
            case .unreviewed: .unreviewed
            case .keep: .keep
            case .maybe: .maybe
            case .reject: .reject
            case .all: nil
            }
        }

        var name: String { mark?.name ?? "全部" }
    }

    enum Layout { case grid, film }

    /// The library shows a whole clip. A storyboard card shows only the part the film uses.
    enum Target: Hashable {
        case clip(UUID), card(UUID)
    }

    let store: ProjectStore
    let monitor = Monitor()

    private(set) var filter = Filter.unreviewed
    var layout = Layout.grid
    private(set) var focus: Target?
    private(set) var hover: Target?
    /// A short message about the last action, cleared after a moment.
    private(set) var notice: String?
    /// Changes when the focused item should be brought into view.
    private(set) var reveal = 0

    /// Set by the views, so the up and down keys can move by one row.
    @ObservationIgnored var columns = 1
    @ObservationIgnored var boardColumns = 1
    /// After an action the next clip slides under a resting pointer. It must not count as hovering.
    @ObservationIgnored private var restingPointer: NSPoint?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(store: ProjectStore) {
        self.store = store
        store.didRestore = { [weak self] old, new in self?.follow(from: old, to: new) }
    }

    private var catalog: Catalog { store.catalog }

    var visible: [Catalog.Clip] {
        guard let mark = filter.mark else { return catalog.clips }
        return catalog.clips.filter { $0.mark == mark }
    }

    /// Where the next key or button goes.
    var target: Target? { monitor.playing ? focus : hover ?? focus }

    func clip(_ target: Target?) -> Catalog.Clip? {
        switch target {
        case .clip(let id): catalog.clip(id)
        case .card(let id): catalog.clip(ofCard: id)
        case nil: nil
        }
    }

    private func exists(_ target: Target?) -> Bool {
        switch target {
        case .clip(let id): catalog.clip(id).map { filter.mark == nil || $0.mark == filter.mark } ?? false
        case .card(let id): catalog.shot(id) != nil
        case nil: false
        }
    }

    private func content(_ target: Target?) -> Monitor.Content? {
        guard let clip = clip(target), let file = clip.file else { return nil }
        if case .card(let id) = target, let shot = catalog.shot(id) {
            return .init(file: file, range: shot.trim.sourceRange)
        }
        return .init(file: file, range: clip.range)
    }

    // MARK: Showing

    /// Call when the folder changes or its videos have been read.
    func refresh() {
        if !exists(focus) { focus = visible.first.map { .clip($0.id) } }
        if !exists(hover) { hover = nil }
        guard monitor.content != content(target) else { return }
        show(target)
    }

    func reset() {
        filter = .unreviewed
        focus = nil
        hover = nil
        notice = nil
        monitor.close()
        refresh()
    }

    private func show(_ target: Target?, at time: CMTime? = nil, moving: Bool = false) {
        monitor.show(content(target), in: store.folder, at: time, moving: moving)
    }

    func setFilter(_ next: Filter) {
        filter = next
        hover = nil
        focus = visible.first.map { .clip($0.id) }
        show(focus)
        reveal += 1
    }

    func select(_ target: Target, at fraction: Double? = nil) {
        let changed = focus != target || monitor.playing
        focus = target
        if monitor.content != content(target) || changed { show(target) }
        if let fraction { show(target, at: monitor.time(at: fraction)) }
    }

    // MARK: Skimming

    func skim(_ target: Target, at fraction: Double) {
        // Playback is not interrupted by passing over other clips.
        guard !monitor.playing else { return }
        if let restingPointer {
            guard restingPointer != NSEvent.mouseLocation else { return }
            self.restingPointer = nil
        }
        if hover != target {
            hover = target
            show(target, moving: true)
        }
        show(target, at: monitor.time(at: fraction), moving: true)
    }

    /// Dragging the position under the preview.
    func scrub(to fraction: Double, moving: Bool) {
        show(focus, at: monitor.time(at: fraction), moving: moving)
    }

    func endSkim(_ target: Target) {
        guard hover == target else { return }
        hover = nil
        if !monitor.playing { show(focus) }
    }

    private func holdHover() {
        hover = nil
        restingPointer = NSEvent.mouseLocation
    }

    // MARK: Playing

    func togglePlay() {
        if monitor.playing { return monitor.pause() }
        if let hover { focus = hover }
        monitor.play()
    }

    // MARK: Reviewing

    func review(_ mark: Project.Mark, _ chosen: Target? = nil) {
        guard let target = chosen ?? target else { return }
        switch target {
        case .card(let id): takeOff(id, as: mark)
        case .clip(let id): review(clip: id, as: mark)
        }
    }

    private func review(clip id: UUID, as mark: Project.Mark) {
        let before = visible
        guard let index = before.firstIndex(where: { $0.id == id }) else { return }
        // Playing on is a choice the user already made by pressing play.
        let playing = monitor.playing
        store.edit(mark.name) { $0.mark(id, as: mark) }
        holdHover()
        let after = visible
        var next = id
        if after.contains(where: { $0.id == id }) {
            if mark != .unreviewed {
                let following = before[(index + 1)...] + before[..<index]
                next = following.first { $0.mark == .unreviewed }?.id
                    ?? (index + 1 < before.count ? before[index + 1].id : id)
            }
        } else {
            // The next clip moves into the freed place. At the end of the list, step back.
            next = index < after.count ? after[index].id : after.last?.id ?? id
        }
        focus = after.isEmpty ? nil : .clip(next)
        show(focus)
        reveal += 1
        if playing, focus != nil, next != id { monitor.play() }
        let clip = catalog.clip(id)
        let place = clip?.position.map { "，故事板第 \($0) 段" } ?? ""
        say("#\(clip?.number ?? "") \(mark == .unreviewed ? "回到未審" : mark.name)\(place)")
    }

    /// Reviewing a storyboard card changes its clip and takes the card away. The rest keep their order.
    private func takeOff(_ card: UUID, as mark: Project.Mark) {
        guard mark != .keep, let clip = catalog.clip(ofCard: card),
              let index = catalog.shots.firstIndex(where: { $0.card == card }) else { return }
        store.edit(mark.name) { $0.mark(clip.id, as: mark) }
        holdHover()
        let shots = catalog.shots
        focus = shots.isEmpty ? visible.first.map { .clip($0.id) } : .card(shots[min(index, shots.count - 1)].card)
        show(focus)
        say("#\(clip.number) 已移出故事板，\(mark == .unreviewed ? "回到未審" : "改為" + mark.name)")
    }

    /// Z clears the mark of what is pointed at. In the queue of unreviewed clips it takes back the latest review.
    func takeBack() {
        if filter != .unreviewed { return review(.unreviewed) }
        if case .card = target { return review(.unreviewed) }
        guard let last = store.project.segments.filter({ $0.reviewed != nil })
            .max(by: { ($0.reviewed ?? 0) < ($1.reviewed ?? 0) }) else { return say("沒有可以撤回的審核") }
        store.edit("撤回審核") { $0.mark(last.id, as: .unreviewed) }
        holdHover()
        focus = .clip(last.id)
        show(focus)
        reveal += 1
        say("#\(catalog.clip(last.id)?.number ?? "") 已撤回")
    }

    /// Undo and redo lead back to the clip they changed.
    private func follow(from old: Project, to new: Project) {
        let marks = Dictionary(uniqueKeysWithValues: old.segments.map { ($0.id, $0) })
        holdHover()
        if let changed = new.segments.first(where: { marks[$0.id] != $0 }), exists(.clip(changed.id)) {
            focus = .clip(changed.id)
            reveal += 1
        } else if !exists(focus) {
            focus = visible.first.map { .clip($0.id) }
        }
        show(focus)
    }

    // MARK: Moving

    func move(_ step: Int, rows: Bool = false) {
        let playing = monitor.playing
        holdHover()
        if case .card(let id) = focus {
            let shots = catalog.shots
            guard let index = shots.firstIndex(where: { $0.card == id }) else { return }
            let next = index + step * (rows ? boardColumns : 1)
            guard shots.indices.contains(next) else { return }
            focus = .card(shots[next].card)
        } else {
            let list = visible
            guard case .clip(let id) = focus, let index = list.firstIndex(where: { $0.id == id }) else { return refresh() }
            let next = index + step * (rows && layout == .grid ? columns : 1)
            guard list.indices.contains(next) else { return }
            focus = .clip(list[next].id)
        }
        show(focus)
        reveal += 1
        if playing { monitor.play() }
    }

    /// Finds the source of a storyboard card in the library.
    func revealSource(of card: UUID) {
        guard let clip = catalog.clip(ofCard: card) else { return }
        filter = .keep
        focus = .clip(clip.id)
        show(focus)
        reveal += 1
    }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { notice = nil }
        }
    }
}
