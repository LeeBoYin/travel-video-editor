import AppKit
import CoreMedia
import Observation
import SwiftUI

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

    /// Both work on the same storyboard. Only what is above it changes.
    enum Workspace { case pick, board }

    /// A place on the storyboard. Nil is after the last card.
    struct Slot { let before: UUID? }

    let store: ProjectStore
    let monitor = Monitor()
    let film: Film

    private(set) var filter = Filter.unreviewed
    var layout = Layout.grid
    var focus: Target? { didSet { if focus != oldValue { place = nil } } }
    var hover: Target?
    /// A short message about the last action, cleared after a moment.
    private(set) var notice: String?
    /// Changes when the focused item should be brought into view.
    var reveal = 0
    /// Clips chosen together, for merging or one review of all.
    var picked: Set<UUID> = []
    /// A range being chosen on the filmstrip. Nothing is cut until it is reviewed or split.
    private(set) var selection: RangeSelection?
    private(set) var isDragging = false

    // The storyboard, see BoardEditing.swift.
    private(set) var workspace = Workspace.pick
    /// Cards chosen together. A single card is only the focus.
    var pickedCards: Set<UUID> = []
    var carry: Carry?
    var carryPoint = CGPoint.zero
    var insertion: BoardLayout.Insertion?
    var marquee: CGRect?
    /// How fast the storyboard scrolls while something is dragged near its edge.
    var boardScroll: CGFloat = 0
    /// Cards that just moved, marked for a moment.
    var landed: Set<UUID> = []
    var framing: Framing?
    /// The end that the arrow keys and the length buttons move. Nil works on the whole shot.
    var activeEdge: Framing.Edge?
    var isReframing = false
    @ObservationIgnored var board = BoardPlace()
    @ObservationIgnored var marqueeStart: CGPoint?
    @ObservationIgnored var reframe: Reframe?
    @ObservationIgnored var wheelEnd: Task<Void, Never>?
    /// Escape gave up the drag, but the button is still down.
    @ObservationIgnored var dragSpent = false
    /// What was selected in the other workspace.
    @ObservationIgnored private var parked: Target?
    @ObservationIgnored private var landing: Task<Void, Never>?

    /// Snaps lengths to beats. Kept from one selection to the next.
    private(set) var snaps = true
    /// The first and the last picture of the selected range.
    let edges = (first: SourcePreview(surface: .preview), last: SourcePreview(surface: .preview))

    /// Set by the views, so the up and down keys can move by one row.
    @ObservationIgnored var columns = 1
    /// After an action the next clip slides under a resting pointer. It must not count as hovering.
    @ObservationIgnored private var restingPointer: NSPoint?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Where the focused clip was left, so passing over other clips does not lose it.
    @ObservationIgnored private var place: CMTime?
    /// The last picture pointed at. A context menu takes the pointer away before its command runs.
    @ObservationIgnored private var pointed: (clip: UUID, time: CMTime)?
    @ObservationIgnored private var drag: RangeDrag?
    /// Cuts wait for the exact picture times. Keys pressed meanwhile run after them, in order.
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var pendingCount = 0

    private enum RangeDrag { case from(CMTime), move(CMTime, origin: CMTime) }

    init(store: ProjectStore) {
        self.store = store
        film = Film(store: store)
        film.didEnd = { [weak self] in self?.filmEnded() }
        store.didRestore = { [weak self] old, new in self?.follow(from: old, to: new) }
    }

    var catalog: Catalog { store.catalog }

    var visible: [Catalog.Clip] {
        guard let mark = filter.mark else { return catalog.clips }
        return catalog.clips.filter { $0.mark == mark }
    }

    /// Where the next key or button goes.
    var target: Target? {
        monitor.playing || film.playing || selection != nil || framing != nil || !pickedCards.isEmpty ? focus : hover ?? focus
    }

    func clip(_ target: Target?) -> Catalog.Clip? {
        switch target {
        case .clip(let id): catalog.clip(id)
        case .card(let id): catalog.clip(ofCard: id)
        case nil: nil
        }
    }

    func exists(_ target: Target?) -> Bool {
        switch target {
        case .clip(let id): catalog.clip(id).map { filter.mark == nil || $0.mark == filter.mark } ?? false
        case .card(let id): catalog.shot(id) != nil
        case nil: false
        }
    }

    func content(_ target: Target?) -> Monitor.Content? {
        guard let clip = clip(target), let file = clip.file else { return nil }
        if case .card(let id) = target, let shot = catalog.shot(id) {
            return .init(file: file, range: shot.trim.sourceRange)
        }
        if let selection, target == .clip(selection.clip) { return .init(file: file, range: selection.range) }
        return .init(file: file, range: clip.range)
    }

    // MARK: Showing

    /// Call when the folder changes or its videos have been read.
    func refresh() {
        if !exists(focus) { focus = visible.first.map { .clip($0.id) } }
        if !exists(hover) { hover = nil }
        picked = picked.filter { exists(.clip($0)) }
        keepPickedCards()
        if let selection, catalog.clip(selection.clip)?.range != selection.bounds { closeSelection() }
        guard framing == nil, !film.isUp, monitor.content != content(target) else { return }
        show(target)
    }

    func reset() {
        filter = .unreviewed
        focus = nil
        hover = nil
        notice = nil
        picked = []
        pickedCards = []
        parked = nil
        cancelBoardDrag()
        closeFraming()
        closeSelection()
        film.close()
        monitor.close()
        refresh()
    }

    /// Selections are kept apart, so going back and forth returns to the same place.
    func open(_ next: Workspace) {
        guard next != workspace else { return }
        if framing != nil { finishRefining() }
        closeSelection()
        picked = []
        hover = nil
        workspace = next
        let last = focus, card = clip(last).flatMap { clip in catalog.shots.first { catalog.clip(ofCard: $0.card) == clip } }
        focus = parked
        parked = last
        if !exists(focus) {
            focus = next == .board ? (card ?? catalog.shots.first).map { .card($0.card) } : visible.first.map { .clip($0.id) }
        }
        if case .card = focus {} else { pickedCards = [] }
        show(focus)
        reveal += 1
    }

    func show(_ target: Target?, at time: CMTime? = nil, moving: Bool = false) {
        if film.isUp || film.waiting { film.hide() }
        monitor.show(content(target), in: store.folder, at: time, moving: moving)
    }

    func setFilter(_ next: Filter) {
        filter = next
        hover = nil
        picked = []
        closeSelection()
        focus = visible.first.map { .clip($0.id) }
        show(focus)
        reveal += 1
    }

    func select(_ target: Target, at fraction: Double? = nil, modifiers: NSEvent.ModifierFlags = []) {
        let several = modifiers.contains(.shift) || modifiers.contains(.command)
        switch target {
        case .clip(let id) where several: return pick(id, through: modifiers.contains(.shift))
        case .card(let id) where framing != nil: return refine(id)
        case .card(let id) where several: return pickCard(id, through: modifiers.contains(.shift))
        default: break
        }
        picked = []
        pickedCards = []
        closeSelection()
        let changed = focus != target || monitor.playing
        focus = target
        if monitor.content != content(target) || changed { show(target) }
        guard let fraction else { return }
        place = monitor.time(at: fraction)
        show(target, at: place)
    }

    /// Command adds or removes one clip. Shift takes everything from the focused clip, as listed.
    private func pick(_ id: UUID, through: Bool) {
        closeSelection()
        pickedCards = []
        let list = visible.map(\.id)
        if case .clip(let first) = focus, let from = list.firstIndex(of: first) {
            if picked.isEmpty { picked = [first] }
            if through, let to = list.firstIndex(of: id) {
                picked = Set(list[min(from, to)...max(from, to)])
                return
            }
        }
        if picked.contains(id) {
            picked.remove(id)
        } else {
            picked.insert(id)
            focus = .clip(id)
            show(focus)
        }
        if picked.count < 2 { picked = [] }
    }

    // MARK: Skimming

    func skim(_ target: Target, at fraction: Double) {
        // Playback is not interrupted by passing over other clips.
        guard !monitor.playing, !film.playing, selection == nil, framing == nil, carry == nil, marquee == nil,
              pickedCards.isEmpty else { return }
        // The library stays under the other views, and still hears the pointer.
        if case .clip = target, workspace == .board { return }
        if let restingPointer {
            guard restingPointer != NSEvent.mouseLocation else { return }
            self.restingPointer = nil
        }
        if hover != target {
            hover = target
            monitor.show(content(target), in: store.folder, moving: true)
        }
        monitor.show(content(target), in: store.folder, at: monitor.time(at: fraction), moving: true)
        if case .clip(let id) = target { pointed = (id, monitor.time) }
    }

    /// Dragging the position under the preview.
    func scrub(to fraction: Double, moving: Bool) {
        place = monitor.time(at: fraction)
        show(focus, at: place, moving: moving)
    }

    func endSkim(_ target: Target) {
        guard hover == target else { return }
        hover = nil
        // A paused film comes back by itself.
        if !monitor.playing, !film.isUp, framing == nil { show(focus, at: place) }
    }

    func holdHover() {
        hover = nil
        restingPointer = NSEvent.mouseLocation
    }

    // MARK: Playing

    func togglePlay() {
        if film.playing || framing != nil || workspace == .board { return toggleFilm() }
        if monitor.playing {
            monitor.pause()
            place = monitor.time
            return
        }
        if let hover { focus = hover }
        if selection != nil { show(focus) }
        monitor.play()
    }

    // MARK: Reviewing

    func review(_ mark: Project.Mark, _ chosen: Target? = nil) {
        guard let target = chosen ?? target else { return }
        if chosen == nil, selection != nil { return take(as: mark) }
        if case .clip(let id) = target, picked.contains(id) { return reviewPicked(as: mark) }
        if case .card(let id) = target, pickedCards.contains(id) { return takeOff(chosenCards, as: mark) }
        closeSelection()
        switch target {
        case .card(let id): takeOff([id], as: mark)
        case .clip(let id): review(clip: id, as: mark)
        }
    }

    /// `slot` puts a kept clip at a chosen place instead of by shooting time.
    func review(clip id: UUID, as mark: Project.Mark, at slot: Slot? = nil) {
        let before = visible
        guard let index = before.firstIndex(where: { $0.id == id }) else { return }
        // Playing on is a choice the user already made by pressing play.
        let playing = monitor.playing
        store.edit(mark.name) { project in
            if let slot { project.keep([id], before: slot.before) } else { project.mark(id, as: mark) }
        }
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

    func reviewPicked(as mark: Project.Mark, at slot: Slot? = nil) {
        let ids = visible.map(\.id).filter(picked.contains)
        let next = visible.drop { $0.id != ids.last }.dropFirst().first?.id
        store.edit(mark.name) { project in
            if let slot { project.keep(ids, before: slot.before) } else { for id in ids { project.mark(id, as: mark) } }
        }
        holdHover()
        picked = []
        focus = next.map { .clip($0) }
        if !exists(focus) { focus = visible.last.map { .clip($0.id) } }
        show(focus)
        reveal += 1
        say("\(ids.count) 段\(mark == .unreviewed ? "回到未審" : mark.name)")
    }

    /// Reviewing storyboard cards changes their clips and takes the cards away. The rest keep their order.
    private func takeOff(_ cards: [UUID], as mark: Project.Mark) {
        let clips = cards.compactMap(catalog.clip(ofCard:))
        guard mark != .keep, let first = clips.first,
              let index = catalog.shots.firstIndex(where: { $0.card == cards[0] }) else { return }
        store.edit(mark.name) { project in for clip in clips { project.mark(clip.id, as: mark) } }
        holdHover()
        pickedCards = []
        let shots = catalog.shots
        focus = shots.isEmpty ? visible.first.map { .clip($0.id) } : .card(shots[min(index, shots.count - 1)].card)
        show(focus)
        say("\(clips.count > 1 ? "\(clips.count) 段" : "#\(first.number) ")已移出故事板，\(mark == .unreviewed ? "回到未審" : "改為" + mark.name)")
    }

    /// Z clears the mark of what is pointed at. In the queue of unreviewed clips it takes back the latest review.
    func takeBack() {
        if selection != nil {
            cancel()
            return
        }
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
        picked = []
        cancelBoardDrag()
        closeSelection()
        keepPickedCards()
        if framing != nil { return syncFraming() }
        let was = Set(old.chapters.flatMap(\.cards)), now = Set(new.chapters.flatMap(\.cards))
        if was == now, let moved = changedCards(from: old, to: new) {
            // Only the storyboard changed.
            if !exists(focus) { focus = .card(moved[0]) }
            land(moved)
        } else if let changed = new.segments.first(where: { marks[$0.id] != $0 }), exists(.clip(changed.id)) {
            focus = .clip(changed.id)
            reveal += 1
        } else if !exists(focus) {
            focus = visible.first.map { .clip($0.id) }
        }
        show(focus)
    }

    // MARK: Choosing a range

    /// `slop` is how close, as a part of the width, counts as grabbing an edge of the range.
    func beginRange(in id: UUID, at fraction: Double, slop: Double) {
        guard let clip = catalog.clip(id), let bounds = clip.range, let file = clip.file, let folder = store.folder else {
            return say(Project.SplitProblem.unread.localizedDescription)
        }
        func time(_ fraction: Double) -> CMTime {
            bounds.start + .near(bounds.duration.seconds * min(max(fraction, 0), 1))
        }
        let point = time(fraction)
        if monitor.playing { monitor.pause() }
        hover = nil
        picked = []
        isDragging = true
        if let selection, selection.clip == id {
            let reach = CMTime.near(bounds.duration.seconds * slop)
            if CMTimeAbsoluteValue(point - selection.range.start) <= reach { drag = .from(selection.range.end); return }
            if CMTimeAbsoluteValue(point - selection.range.end) <= reach { drag = .from(selection.range.start); return }
            if selection.range.containsTime(point) {
                drag = .move(point - selection.range.start, origin: selection.range.start)
                return
            }
        } else {
            for still in [edges.first, edges.last] {
                still.replace(SourcePreviewReader(folder: folder, media: file, imageLimit: 960, window: bounds),
                              at: fraction, moving: true)
            }
        }
        focus = .clip(id)
        drag = .from(point)
        selection = RangeSelection(clip: id, bounds: bounds, period: store.project.rhythm.map { BeatGrid($0).period }, at: point)
    }

    /// `point` in the window lets the whole range be carried to the storyboard.
    func dragRange(to fraction: Double, modifiers: NSEvent.ModifierFlags, point window: CGPoint? = nil) {
        guard !dragSpent, var next = selection, let drag else { return }
        let bounds = next.bounds
        let point = bounds.start + .near(bounds.duration.seconds * fraction)
        switch drag {
        case .from(let anchor):
            next.drag(from: anchor, to: point, snap: snap(modifiers))
        case .move(let offset, let origin):
            if let window { carry(.range, to: window) }
            next.move(startingAt: carry == nil ? point - offset : origin)
        }
        selection = next
        showEdges(moving: true)
    }

    func endRange() {
        dragSpent = false
        guard isDragging else { return }
        isDragging = false
        drag = nil
        if carry != nil { return drop() }
        showEdges(moving: false)
    }

    private func snap(_ modifiers: NSEvent.ModifierFlags) -> RangeSelection.Snap {
        if modifiers.contains(.option) { return .free }
        if modifiers.contains(.shift) { return .beat }
        return snaps ? .pair : .free
    }

    /// The magnet. Off keeps the length as it was dragged and locks it.
    func toggleSnap() {
        guard var next = selection else { return }
        snaps = next.free
        next.setSnap(snaps ? .pair : .free)
        selection = next
        showEdges(moving: false)
    }

    private func showEdges(moving: Bool) {
        guard let selection else { return }
        for (still, time) in [(edges.first, selection.range.start), (edges.last, selection.lastFrame)] {
            let fraction = (time - selection.bounds.start).seconds / selection.bounds.duration.seconds
            if moving {
                if still.fraction != fraction { still.move(to: fraction) }
            } else { still.settle(at: fraction) }
        }
    }

    func closeSelection() {
        isDragging = false
        drag = nil
        guard selection != nil else { return }
        if monitor.playing { monitor.pause() }
        selection = nil
        edges.first.close()
        edges.last.close()
    }

    /// Escape. False when there was nothing to give up.
    @discardableResult
    func cancel() -> Bool {
        if cancelBoardDrag() || cancelReframing() { return true }
        if framing != nil {
            finishRefining()
            return true
        }
        guard selection != nil || !picked.isEmpty || !pickedCards.isEmpty else { return false }
        picked = []
        pickedCards = []
        closeSelection()
        show(focus)
        return true
    }

    /// Cuts out the range and reviews it. The rest stays in the library.
    func take(as mark: Project.Mark, unsnapped: Bool = false, at slot: Slot? = nil) {
        guard mark != .unreviewed, var selection, let file = catalog.clip(selection.clip)?.file else { return }
        if unsnapped { selection.setSnap(.free) }
        if let span = store.project.footage(around: selection.range.start, in: selection.clip) { selection.align(to: span.start) }
        cut(selection.range, in: file) { [self] range in
            let middle = try store.edit("\(mark.name)選段") {
                let middle = try $0.take(range, in: selection.clip, as: mark, use: selection.range,
                                         length: selection.length, needsAlign: selection.isShort)
                if let slot { $0.keep([middle], before: slot.before) }
                return middle
            }
            guard let middle, let clip = catalog.clip(middle) else { return }
            // Carry on with what follows in the same video, then with the next clip.
            let following = catalog.clips.drop { $0.id != middle }.dropFirst().filter { exists(.clip($0.id)) }
            let earlier = catalog.clips.prefix { $0.id != middle }.last { exists(.clip($0.id)) }
            focus = (following.first { $0.mark == .unreviewed } ?? following.first ?? earlier ?? visible.first)
                .map { .clip($0.id) }
            let position = clip.position.map { "，故事板第 \($0) 段" } ?? ""
            say("#\(clip.number) \(mark.name)\(position)" + (mark == .keep && selection.isShort ? "，長度待調整" : ""))
        }
    }

    // MARK: Splitting

    /// S cuts out the selected range, or cuts once where the preview is.
    func split() {
        if let selection {
            guard let file = catalog.clip(selection.clip)?.file else { return }
            return cut(selection.range, in: file) { [self] range in
                guard let middle = try store.edit("分割素材", { try $0.isolate(range, in: selection.clip) }) else { return }
                focus = .clip(middle)
                say("已切出 #\(catalog.clip(middle)?.number ?? "")")
            }
        }
        guard case .clip(let id) = target, let clip = catalog.clip(id), let file = clip.file else {
            return say("在素材庫選一段再分割")
        }
        guard clip.range != nil else { return say(Project.SplitProblem.unread.localizedDescription) }
        let playing = monitor.playing, time = monitor.time
        enqueue { [self] in
            guard let video = try? await VideoCache.shared.video(at: file.url) else { return say("無法讀取原片") }
            commit {
                // The picture on screen becomes the first one of the later part.
                guard let exact = video.sample(at: time)?.start else { throw Project.SplitProblem.picture }
                guard let later = try store.edit("分割素材", { try $0.split(id, at: exact) }) else { return }
                focus = .clip(later)
                say("已切成 #\(catalog.clip(id)?.number ?? "") 和 #\(catalog.clip(later)?.number ?? "")")
            }
            if playing, !monitor.playing { monitor.play() }
        }
    }

    /// From the context menu: cuts where the pointer was.
    func splitPointed(_ id: UUID) {
        if selection?.clip != id {
            let time = pointed.flatMap { $0.clip == id ? $0.time : nil }
            select(.clip(id))
            hover = nil
            if let time { show(focus, at: time) }
        }
        split()
    }

    private func cut(_ range: CMTimeRange, in file: MediaFile, _ change: @escaping (CMTimeRange) throws -> Void) {
        enqueue { [self] in
            guard let video = try? await VideoCache.shared.video(at: file.url) else { return say("無法讀取原片") }
            commit {
                // Cut between pictures, taking in every one the range shows.
                let last = video.playableTimeRanges.last?.end ?? .zero
                guard let start = video.sample(at: range.start)?.start,
                      let end = range.end >= last ? last : video.nextSampleStart(from: range.end) else {
                    throw Project.SplitProblem.picture
                }
                try change(CMTimeRange(start: start, end: end))
            }
        }
    }

    private func commit(_ change: () throws -> Void) {
        do {
            try withAnimation(moves) { try change() }
            holdHover()
            closeSelection()
            show(focus)
            reveal += 1
        } catch {
            say(error.localizedDescription)
        }
    }

    var moves: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .smooth(duration: 0.3)
    }

    private func enqueue(_ action: @escaping @MainActor () async -> Void) {
        let last = pending
        pendingCount += 1
        pending = Task {
            await last?.value
            await action()
            pendingCount -= 1
            if pendingCount == 0 { pending = nil }
        }
    }

    /// Runs a key or button now, or after a cut that is still being made.
    func perform(_ action: @escaping @MainActor () -> Void) {
        if pending == nil { action() } else { enqueue { action() } }
    }

    /// Lets tests wait for cuts.
    func finishCuts() async { while let pending { await pending.value } }

    // MARK: Merging

    var joinProblem: Project.SplitProblem? { store.project.joinProblem(picked) }

    func join() {
        let ids = picked
        commit {
            guard let joined = try store.edit("合併素材", { try $0.join(ids) }) else { return }
            picked = []
            focus = .clip(joined)
            say("已合併成 #\(catalog.clip(joined)?.number ?? "")")
        }
    }

    // MARK: Moving

    func move(_ step: Int, rows: Bool = false) {
        let playing = monitor.playing
        holdHover()
        picked = []
        pickedCards = []
        closeSelection()
        if case .card(let id) = focus {
            let shots = catalog.shots
            guard let index = shots.firstIndex(where: { $0.card == id }),
                  let next = rows ? board.layout.neighbour(of: index, rows: step) : index + step,
                  shots.indices.contains(next) else { return }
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
        open(.pick)
        setFilter(.keep)
        focus = .clip(clip.id)
        show(focus)
        reveal += 1
    }

    func land(_ cards: [UUID]) {
        landed = Set(cards)
        landing?.cancel()
        landing = Task {
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { landed = [] }
        }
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
