import AppKit
import CoreMedia
import SwiftUI

/// Where the storyboard is on screen. The views keep it current, so drags work in film terms.
struct BoardPlace {
    var layout = BoardLayout()
    /// The visible part, in window coordinates.
    var viewport = CGRect.zero
    var scrolled: CGFloat = 0

    func content(at point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - viewport.minX, y: point.y - viewport.minY + scrolled)
    }
}

/// Selecting, moving and dropping on the storyboard.
extension Reviewer {
    /// What is being dragged to the storyboard. Nothing changes until it is dropped.
    enum Carry: Equatable {
        case cards(Set<UUID>), clips([UUID]), range
    }

    /// Selected cards in film order.
    var chosenCards: [UUID] {
        if !pickedCards.isEmpty { return catalog.shots.map(\.card).filter(pickedCards.contains) }
        if case .card(let id) = focus { return [id] }
        return []
    }

    /// Command adds or removes one card. Shift takes everything from the focused card, across rows.
    func pickCard(_ id: UUID, through: Bool) {
        closeSelection()
        picked = []
        let list = catalog.shots.map(\.card)
        var first: UUID?
        if case .card(let card) = focus { first = card }
        if through, let from = first.flatMap(list.firstIndex), let to = list.firstIndex(of: id) {
            pickedCards = from == to ? [] : Set(list[min(from, to)...max(from, to)])
            return
        }
        var next = pickedCards.isEmpty ? Set([first].compactMap { $0 }) : pickedCards
        if next.remove(id) == nil {
            next.insert(id)
            focus = .card(id)
            show(focus)
        }
        chooseCards(next)
    }

    private func chooseCards(_ ids: Set<UUID>) {
        pickedCards = ids.count > 1 ? ids : []
        if let first = catalog.shots.first(where: { ids.contains($0.card) })?.card {
            if case .card(let id) = focus, ids.contains(id) { return }
            focus = .card(first)
            show(focus)
        }
    }

    func keepPickedCards() {
        let left = pickedCards.filter { catalog.shot($0) != nil }
        if left != pickedCards { pickedCards = left.count > 1 ? left : [] }
    }

    /// Command A works on the area that has the focus.
    func selectAll() {
        guard framing == nil else { return }
        if case .card = focus {
            closeSelection()
            picked = []
            chooseCards(Set(catalog.shots.map(\.card)))
        } else if workspace == .pick, visible.count > 1 {
            closeSelection()
            pickedCards = []
            picked = Set(visible.map(\.id))
        }
    }

    enum Landing: Hashable { case chapter(UUID), mark(Project.Mark) }

    // MARK: Dragging

    /// One drag on the storyboard: from a card it moves cards, from an empty place it draws a selection.
    func dragOnBoard(from start: CGPoint, to point: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard !dragSpent else { return }
        if carry == nil, marqueeStart == nil {
            let place = board.content(at: start)
            if let index = board.layout.card(at: place), catalog.shots.indices.contains(index) {
                let card = catalog.shots[index].card
                if !pickedCards.contains(card) {
                    if framing == nil { select(.card(card)) }
                    return carry(.cards([card]), to: point)
                }
                return carry(.cards(pickedCards), to: point)
            }
            guard framing == nil else { return }
            hover = nil
            marqueeStart = place
            if !modifiers.contains(.shift), !modifiers.contains(.command) { pickedCards = [] }
        }
        guard let from = marqueeStart else { return carry(carry!, to: point) }
        carryPoint = point
        boardScroll = scrollSpeed(at: point)
        drawMarquee(from: from)
    }

    private func drawMarquee(from start: CGPoint) {
        let end = board.content(at: carryPoint)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        marquee = rect
        let cards = board.layout.cards(in: rect).filter(catalog.shots.indices.contains).map { catalog.shots[$0].card }
        if cards != chosenCards { chooseCards(Set(cards)) }
    }

    func endBoardDrag() {
        defer { dragSpent = false }
        if carry != nil { return drop() }
        marqueeStart = nil
        marquee = nil
        boardScroll = 0
    }

    /// A clip from the library, with the others chosen beside it.
    func carryClip(_ id: UUID, to point: CGPoint) {
        guard !dragSpent else { return }
        if carry == nil {
            if monitor.playing { monitor.pause() }
            closeSelection()
            if !picked.contains(id) { select(.clip(id)) }
            hover = nil
        }
        carry(.clips(picked.contains(id) ? visible.map(\.id).filter(picked.contains) : [id]), to: point)
    }

    func carry(_ load: Carry, to point: CGPoint) {
        guard !dragSpent else { return }
        let over = board.viewport.contains(point)
        // A range moves inside its filmstrip until it reaches the storyboard.
        if case .range = load, !over {
            carry = nil
            insertion = nil
            boardScroll = 0
            return
        }
        if carry != load { carry = load }
        if hover != nil { hover = nil }
        carryPoint = point
        let next = over ? board.layout.insertion(at: board.content(at: point)) : nil
        let place = over ? nil : landings.first { $0.value.contains(point) && accepts(load, $0.key) }?.key
        if place != landing { landing = place }
        if next != insertion { insertion = next }
        boardScroll = scrollSpeed(at: point)
    }

    private func accepts(_ load: Carry, _ place: Landing) -> Bool {
        guard case .mark = place else { return true }
        if case .cards = load { return workspace == .pick }
        return false
    }

    private func scrollSpeed(at point: CGPoint) -> CGFloat {
        let area = board.viewport, edge: CGFloat = 32
        guard point.x >= area.minX, point.x <= area.maxX, point.y > area.minY - edge, point.y < area.maxY + edge else { return 0 }
        if point.y < area.minY + edge { return max(-1, (point.y - area.minY - edge) / edge) }
        if point.y > area.maxY - edge { return min(1, (point.y - area.maxY + edge) / edge) }
        return 0
    }

    /// The pointer rests while the storyboard scrolls under it.
    func boardDidScroll(to y: CGFloat) {
        guard board.scrolled != y else { return }
        board.scrolled = y
        if let carry { self.carry(carry, to: carryPoint) }
        if let marqueeStart { drawMarquee(from: marqueeStart) }
    }

    func drop() {
        defer { dragSpent = false }
        guard let carry, insertion != nil || landing != nil else {
            cancelBoardDrag()
            return
        }
        let shots = catalog.shots
        var slot = Slot()
        if let place = insertion {
            slot = Slot(before: !place.isLast && shots.indices.contains(place.index) ? shots[place.index].card : nil, chapter: place.chapter)
        } else if case .chapter(let id) = landing {
            slot.chapter = id
        } else if case .mark(let mark) = landing, case .cards(let cards) = carry {
            cancelBoardDrag()
            return perform { [self] in takeOff(shots.map(\.card).filter(cards.contains), as: mark) }
        }
        let place = slot
        let known = Set(shots.map(\.card))
        cancelBoardDrag()
        switch carry {
        case .range: return perform { [self] in take(as: .keep, at: place) }
        case .cards(let cards):
            perform { [self] in
                withAnimation(moves) { _ = store.edit("移動片段") { $0.move(cards, before: place.before, in: place.chapter) } }
                holdHover()
                let moved = catalog.shots.map(\.card)
                guard moved != shots.map(\.card), let first = moved.firstIndex(where: cards.contains) else { return }
                land(Array(cards))
                say(cards.count > 1 ? "\(cards.count) 段已移到第 \(first + 1) 段起" : "已移到第 \(first + 1) 段")
            }
        case .clips(let clips):
            perform { [self] in
                withAnimation(moves) {
                    if clips.count > 1 { reviewPicked(clips, as: .keep, at: place) } else { review(clip: clips[0], as: .keep, at: place) }
                }
                let added = catalog.shots.map(\.card).filter { card in
                    !known.contains(card) || clips.contains { catalog.clip(ofCard: card)?.id == $0 }
                }
                land(added)
            }
        }
    }

    /// False when nothing was being dragged.
    @discardableResult
    func cancelBoardDrag() -> Bool {
        guard carry != nil || marqueeStart != nil else { return false }
        carry = nil
        insertion = nil
        landing = nil
        marqueeStart = nil
        marquee = nil
        boardScroll = 0
        dragSpent = true
        return true
    }

    /// Cards that undo put somewhere else. Nil when the order is the same.
    func changedCards(from old: Project, to new: Project) -> [UUID]? {
        let a = old.shots.map(\.card), b = new.shots.map(\.card)
        let moved = zip(a, b).filter { $0 != $1 }.map(\.1)
        return moved.isEmpty ? nil : moved
    }

    // MARK: Shooting order

    /// Chapters where the order was changed by hand, with how many cards would go somewhere else.
    var outOfShootingOrder: [(chapter: Project.Chapter, count: Int)] {
        store.project.chapters.filter { $0.order == .manual }.compactMap { chapter in
            var next = store.project
            next.restoreShootingOrder(of: chapter.id)
            let count = changedCards(from: store.project, to: next)?.count ?? 0
            return count > 0 ? (chapter, count) : nil
        }
    }

    func restoreShootingOrder(of chapter: UUID) {
        withAnimation(moves) { _ = store.edit("恢復拍攝時間排序") { $0.restoreShootingOrder(of: chapter) } }
        holdHover()
        say("已依拍攝時間排序")
    }

    // MARK: Playing the film

    func toggleFilm() {
        if film.playing {
            film.pause()
            if framing != nil || workspace == .pick { showStill() }
            return
        }
        if monitor.playing {
            monitor.pause()
            if framing != nil { showStill() }
            return
        }
        if let framing { return film.range(of: framing.card).map(film.play) ?? () }
        let count = film.frameCount
        guard count > 0 else { return say("故事板還沒有片段") }
        var from: Int64 = 0
        if case .card(let id) = hover, let range = film.range(of: id) {
            from = range.lowerBound + Int64(monitor.fraction(monitor.time) * Double(range.count - 1))
            hover = nil
        } else if film.isUp {
            from = film.playback.frame + 1
        } else if case .card(let id) = focus, let range = film.range(of: id) {
            from = range.lowerBound + Int64(monitor.fraction(monitor.time) * Double(range.count - 1))
        }
        if from >= count - 1 { from = 0 }
        holdHover()
        film.play(from..<count)
    }

    func playFromStart() {
        let count = film.frameCount
        if count > 0 { film.play(0..<count) }
    }

    /// Only the chosen shots, one after another.
    func playChosen() {
        let ranges = chosenCards.compactMap(film.range(of:))
        guard !ranges.isEmpty else { return }
        if monitor.playing { monitor.pause() }
        holdHover()
        film.play(ranges)
    }

    /// The cuts on both sides of a shot, with the music running through.
    func playSeam() {
        guard let card = framing?.card ?? cardInHand, let range = film.seam(around: card) else {
            return say("選一段故事板片段再試看接縫")
        }
        endReframing()
        if monitor.playing { monitor.pause() }
        if hover != nil { focus = .card(card) }
        holdHover()
        film.play(range)
    }

    private var cardInHand: UUID? {
        switch target {
        case .card(let id): id
        case .clip(let id): catalog.shots.first { catalog.clip(ofCard: $0.card)?.id == id }?.card
        case nil: nil
        }
    }

    /// Only this clip, without the music.
    func playSource() {
        guard let framing else { return }
        endReframing()
        film.hide()
        show(.card(framing.card))
        monitor.play(from: framing.trim.sourceRange.start)
    }

    func filmEnded() { if framing != nil || workspace == .pick { showStill() } }

    private func showStill() {
        film.hide()
        if framing == nil { show(focus) }
    }
}

/// Reframing one shot in place. Every finished gesture is one undo step.
extension Reviewer {
    struct Reframe {
        enum Part { case slide(grab: Int64), edge(Framing.Edge), wheel }
        let part: Part
        let origin: Framing
    }

    /// A line in the filmstrip where the original was split, or where another card begins or ends.
    struct SplitLine: Hashable {
        let time: CMTime
        /// First and last output frame boundary that does not show the picture on the other side.
        let after: Int64, before: Int64
    }

    func refine(_ card: UUID) {
        endReframing()
        if catalog.shot(card)?.isStill == true { return say("照片和純色片段在右側面板調整") }
        guard let next = Framing(card, in: store.project), let file = catalog.clip(ofCard: card)?.file else {
            return say("素材還沒讀完，稍後再精修")
        }
        let same = framing?.trim.playableRange == next.trim.playableRange
            && framing.flatMap { catalog.clip(ofCard: $0.card)?.file } == file
        picked = []
        pickedCards = []
        closeSelection()
        holdHover()
        focus = .card(card)
        activeEdge = nil
        framing = next
        show(focus)
        if !same {
            for (still, frame) in framingEdges(next) {
                still.replace(SourcePreviewReader(media: file, imageLimit: 960, trimRange: next.trim.playableRange),
                              at: frame, moving: false)
            }
        } else { showFraming(moving: false) }
        film.prepare(after: .milliseconds(200))
    }

    func finishRefining() {
        guard framing != nil else { return }
        endReframing()
        closeFraming()
        holdHover()
        show(focus)
        reveal += 1
    }

    func closeFraming() {
        guard framing != nil else { return }
        framing = nil
        reframe = nil
        isReframing = false
        activeEdge = nil
        edges.first.close()
        edges.last.close()
    }

    /// The previous or next shot, without leaving.
    func refineNeighbour(_ step: Int) {
        guard let framing, let index = catalog.shots.firstIndex(where: { $0.card == framing.card }),
              let next = step > 0 ? catalog.shots[(index + 1)...].first(where: { !$0.isStill }) : catalog.shots[..<index].last(where: { !$0.isStill })
        else { return }
        refine(next.card)
        reveal += 1
    }

    /// After undo, other music or a new order. The shot may have gone, or sit elsewhere in the song.
    func syncFraming() {
        guard let old = framing, !isReframing else { return }
        guard let next = Framing(old.card, in: store.project) else {
            closeFraming()
            if !exists(focus) { focus = catalog.shots.first.map { .card($0.card) } ?? visible.first.map { .clip($0.id) } }
            return show(focus)
        }
        guard next != old else { return }
        framing = next
        showFraming(moving: false)
    }

    private func framingEdges(_ framing: Framing) -> [(SourcePreview, Double)] {
        let trim = framing.trim, last = Double(max(1, trim.capacity - 1))
        return [(edges.first, Double(trim.startFrame) / last),
                (edges.last, Double(trim.startFrame + trim.frameCount - 1) / last)]
    }

    private func showFraming(moving: Bool) {
        guard let framing else { return }
        for (still, fraction) in framingEdges(framing) {
            if !moving { still.settle(at: fraction) } else if still.fraction != fraction { still.move(to: fraction) }
        }
    }

    /// Split lines inside the footage of the shot being reframed.
    var splitLines: [SplitLine] {
        guard let framing, let source = catalog.shot(framing.card)?.source?.id else { return [] }
        let span = framing.trim.playableRange
        let times = store.project.segments.filter { $0.source == source }
            .compactMap(\.range?.timeRange).flatMap { [$0.start, $0.end] }
            .filter { $0 > span.start && $0 < span.end }
        return Set(times.compactMap { time in
            guard let after = RenderPlan.firstFrame(atOrAfter: time - span.start),
                  let before = RenderPlan.wholeFrames(inSourceDuration: time - span.start) else { return nil }
            return SplitLine(time: time, after: after, before: before)
        }).sorted { $0.time < $1.time }
    }

    /// What other cards use of the same footage.
    var usedByOthers: [CMTimeRange] {
        guard let framing, let source = catalog.shot(framing.card)?.source?.id else { return [] }
        return catalog.shots.filter { $0.card != framing.card && $0.source?.id == source }.map(\.trim.sourceRange)
    }

    var framingWarning: String? {
        guard let framing, let shot = catalog.shot(framing.card) else { return nil }
        if framing.isShort { return "原片不夠長，長度待調整" }
        if usedByOthers.contains(where: { !$0.intersection(framing.trim.sourceRange).isEmpty }) { return "和另一段故事板片段的畫面重疊" }
        return shot.crossesSplit ? "取用範圍跨過分割線" : nil
    }

    // MARK: Gestures

    func beginReframing(_ part: Framing.Edge?, at frame: Int64) {
        endReframing()
        guard let framing, !dragSpent else { return }
        film.hide()
        if monitor.playing { monitor.pause() }
        activeEdge = part
        let trim = framing.trim
        let inside = (trim.startFrame..<trim.startFrame + trim.frameCount).contains(frame)
        reframe = Reframe(part: part.map { .edge($0) } ?? .slide(grab: inside ? frame - trim.startFrame : trim.frameCount / 2),
                          origin: framing)
        isReframing = true
    }

    /// `slop` is how close, in frames, a split line holds the frame. Option lets it pass freely.
    func reframe(to frame: Int64, slop: Int64, modifiers: NSEvent.ModifierFlags) {
        guard let reframe else { return }
        var next = reframe.origin
        switch reframe.part {
        case .slide(let grab):
            next.slide(to: modifiers.contains(.option) ? frame - grab : held(frame - grab, count: next.trim.frameCount, slop: slop))
        case .edge(let edge):
            next.drag(edge, to: frame, snap: modifiers.contains(.option) ? .free : modifiers.contains(.shift) ? .beat : .pair)
        case .wheel:
            next.slide(to: frame)
        }
        guard next != framing else { return }
        framing = next
        store.draft(name(reframe.part)) { $0.apply(next) }
        showFraming(moving: true)
    }

    private func name(_ part: Reframe.Part) -> String { if case .edge = part { "調整長度" } else { "調整取景" } }

    private func held(_ start: Int64, count: Int64, slop: Int64) -> Int64 {
        splitLines.flatMap { [$0.after, $0.before - count] }.filter { abs($0 - start) <= slop }
            .min { abs($0 - start) < abs($1 - start) } ?? start
    }

    func endReframing() {
        dragSpent = false
        guard isReframing else { return }
        wheelEnd?.cancel()
        reframe = nil
        isReframing = false
        store.commitDraft()
        showFraming(moving: false)
    }

    /// Escape during a drag gives up only that drag.
    func cancelReframing() -> Bool {
        guard isReframing, let origin = reframe?.origin else { return false }
        wheelEnd?.cancel()
        store.cancelDraft()
        framing = origin
        reframe = nil
        isReframing = false
        dragSpent = true
        showFraming(moving: false)
        return true
    }

    /// Two fingers slide the frame. A short pause ends the gesture.
    func slide(byWheel frames: Int64) {
        guard let framing else { return }
        if !isReframing {
            beginReframing(nil, at: 0)
            reframe = Reframe(part: .wheel, origin: framing)
            dragSpent = false
        }
        guard case .wheel = reframe?.part else { return }
        reframe(to: framing.trim.startFrame + frames, slop: 0, modifiers: [])
        wheelEnd?.cancel()
        wheelEnd = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { endReframing() }
        }
    }

    /// One step of the buttons or keys. Holding a key stays one undo step.
    private func adjust(_ name: String, gesture: String? = nil, repeating: Bool = false, _ change: (inout Framing) -> Bool) -> Bool {
        endReframing()
        guard var next = framing, change(&next) else { return false }
        film.hide()
        if monitor.playing { monitor.pause() }
        if !repeating { store.endGesture() }
        framing = next
        store.edit(name, gesture: gesture) { $0.apply(next) }
        showFraming(moving: false)
        return true
    }

    /// Left and right slide the shot, or move the end that was clicked last.
    func nudge(_ direction: Int, fine: Bool, repeating: Bool = false) {
        if let activeEdge { return stepLength(activeEdge == .start ? -direction : direction, fine: fine, repeating: repeating) }
        _ = adjust("調整取景", gesture: "nudge", repeating: repeating) {
            $0.slide(to: $0.trim.startFrame + Int64(direction) * (fine ? 6 : 30))
            return true
        }
    }

    func stepLength(_ direction: Int, fine: Bool, repeating: Bool = false) {
        let done = adjust("調整長度", gesture: "length", repeating: repeating) { $0.step(direction, fine: fine, moving: activeEdge) }
        if !done { say(direction > 0 ? "原片不夠長" : "已經是最短的長度") }
    }

    func setFramingBeats(_ beats: Int) {
        if !adjust("調整長度", { $0.setBeats(beats) }) { say("原片不夠 \(beats) 拍") }
    }

    func toggleFree() {
        _ = adjust("調整長度") {
            $0.toggleFree()
            return true
        }
    }

    // MARK: Several cards

    /// The length all selected cards share. Nil when they differ.
    var chosenBeats: Int? {
        let beats = Set(chosenCards.map { card -> Int? in
            if case .aligned(let count)? = catalog.shot(card)?.status { count } else { nil }
        })
        return beats.count == 1 ? beats.first! : nil
    }

    /// Changes only cards whose footage is long enough, and says how many are not.
    func setChosenBeats(_ beats: Int) {
        endReframing()
        let cards = chosenCards
        var short = 0
        store.edit("調整長度") { project in
            // In film order, because each length moves the ones after it in the song.
            for card in cards {
                guard var framing = Framing(card, in: project) else { continue }
                if framing.setBeats(beats) { project.apply(framing) } else { short += 1 }
            }
        }
        if framing == nil { show(focus) }
        if short > 0 { say(cards.count > 1 ? "\(short) 段原片不夠 \(beats) 拍，維持原長" : "原片不夠 \(beats) 拍") }
    }
}
