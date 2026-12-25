import CoreMedia
import Foundation

/// Chapters and music groups: which exist, in what order, and which music covers them.
extension Project {
    /// Chapters in film order.
    var chapterOrder: [UUID] {
        arrangement.flatMap { node -> [UUID] in
            switch node {
            case .chapter(let id): [id]
            case .group(let id): musicGroups.first { $0.id == id }?.chapters ?? []
            }
        }
    }

    /// An untitled single chapter is not shown as a chapter.
    var showsChapters: Bool { chapters.count > 1 || chapters[0].title != nil }

    func groupIndex(ofChapter chapter: UUID) -> Int? { musicGroups.firstIndex { $0.chapters.contains(chapter) } }

    func group(ofCard card: UUID) -> MusicGroup? {
        chapter(ofCard: card).flatMap { groupIndex(ofChapter: chapters[$0].id) }.map { musicGroups[$0] }
    }

    func rhythm(ofCard card: UUID) -> Rhythm? { group(ofCard: card)?.rhythm }

    // MARK: Chapters

    /// A place in the film: in front of a chapter, or at the end of a group or of the film.
    enum ChapterSlot: Equatable {
        case before(UUID), endOf(group: UUID), beforeGroup(UUID), end
    }

    @discardableResult
    mutating func addChapter(_ title: String?, at slot: ChapterSlot = .end) -> UUID {
        let chapter = Chapter(title: title)
        chapters.append(chapter)
        insert(chapter.id, at: slot)
        return chapter.id
    }

    mutating func renameChapter(_ id: UUID, to title: String) {
        guard let index = chapterIndex(id) else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        chapters[index].title = title.isEmpty ? nil : title
        chapters[index].suggested = nil
    }

    /// Moves chapters as one run. Shots keep their pictures and lengths, whatever music they come under.
    mutating func moveChapters(_ ids: [UUID], to slot: ChapterSlot) {
        let moving = chapterOrder.filter(ids.contains)
        if case .before(let target) = slot, moving.contains(target) { return }
        let before = shots
        for id in moving { detach(id) }
        switch slot {
        case .before, .beforeGroup: for id in moving { insert(id, at: slot) }
        case .endOf, .end: for id in moving { insert(id, at: slot) }
        }
        holdLengths(before)
    }

    /// A group moves with its chapters and music. It can only stand at the top level.
    mutating func moveGroup(_ id: UUID, before target: Node?) {
        guard target != .group(id), let from = arrangement.firstIndex(of: .group(id)) else { return }
        arrangement.remove(at: from)
        let to = target.flatMap { target in arrangement.firstIndex(of: target) } ?? arrangement.count
        arrangement.insert(.group(id), at: to)
    }

    /// Cuts a chapter in front of a card. Both parts stay under the same music.
    @discardableResult
    mutating func splitChapter(before card: UUID, title: String?) -> UUID? {
        guard let index = chapter(ofCard: card), let place = chapters[index].cards.firstIndex(of: card), place > 0 else { return nil }
        var later = Chapter(title: title, order: chapters[index].order, cards: Array(chapters[index].cards[place...]))
        later.originalOnly = chapters[index].originalOnly
        let times = shootingPlaces()
        if chapters[index].start != nil { later.start = times[card]?.source.time }
        chapters[index].cards.removeSubrange(place...)
        if let group = groupIndex(ofChapter: chapters[index].id),
           let spot = musicGroups[group].chapters.firstIndex(of: chapters[index].id) {
            musicGroups[group].chapters.insert(later.id, at: spot + 1)
        } else if let spot = arrangement.firstIndex(of: .chapter(chapters[index].id)) {
            arrangement.insert(.chapter(later.id), at: spot + 1)
        }
        chapters.append(later)
        return later.id
    }

    /// Joins a chapter to the one before it in the film. The cards keep their places.
    mutating func joinChapterToPrevious(_ id: UUID) {
        let order = chapterOrder
        guard let place = order.firstIndex(of: id), place > 0,
              let into = chapterIndex(order[place - 1]), let from = chapterIndex(id) else { return }
        let before = shots
        chapters[into].cards += chapters[from].cards
        if chapters[from].order == .manual { chapters[into].order = .manual }
        if let a = chapters[into].start, let b = chapters[from].start { chapters[into].start = min(a, b) }
        chapters[into].suggested = nil
        detach(id)
        chapters.removeAll { $0.id == id }
        holdLengths(before)
    }

    /// An empty chapter disappears. One with cards joins its neighbour, so no shot is lost.
    mutating func removeChapter(_ id: UUID) {
        guard chapters.count > 1, let index = chapterIndex(id) else { return }
        if chapters[index].cards.isEmpty {
            detach(id)
            chapters.removeAll { $0.id == id }
        } else if chapterOrder.first == id {
            let next = chapterOrder[1]
            guard let into = chapterIndex(next) else { return }
            let before = shots
            chapters[into].cards = chapters[index].cards + chapters[into].cards
            chapters[into].start = chapters[index].start ?? chapters[into].start
            detach(id)
            chapters.removeAll { $0.id == id }
            holdLengths(before)
        } else {
            joinChapterToPrevious(id)
        }
    }

    private mutating func detach(_ chapter: UUID) {
        arrangement.removeAll { $0 == .chapter(chapter) }
        for index in musicGroups.indices { musicGroups[index].chapters.removeAll { $0 == chapter } }
    }

    private mutating func insert(_ chapter: UUID, at slot: ChapterSlot) {
        switch slot {
        case .before(let target):
            if let group = groupIndex(ofChapter: target), let place = musicGroups[group].chapters.firstIndex(of: target) {
                musicGroups[group].chapters.insert(chapter, at: place)
            } else {
                arrangement.insert(.chapter(chapter), at: arrangement.firstIndex(of: .chapter(target)) ?? arrangement.count)
            }
        case .endOf(let group):
            if let index = musicGroups.firstIndex(where: { $0.id == group }) { musicGroups[index].chapters.append(chapter) }
            else { arrangement.append(.chapter(chapter)) }
        case .beforeGroup(let group):
            arrangement.insert(.chapter(chapter), at: arrangement.firstIndex(of: .group(group)) ?? arrangement.count)
        case .end:
            arrangement.append(.chapter(chapter))
        }
    }

    // MARK: Music groups

    /// Whether these chapters stand next to each other, so one song can cover them.
    func adjoin(_ ids: Set<UUID>) -> Bool {
        let places = chapterOrder.indices.filter { ids.contains(chapterOrder[$0]) }
        return !places.isEmpty && places.last! - places.first! == places.count - 1
    }

    /// Puts neighbouring chapters under music of their own. Other groups they were in keep the rest.
    @discardableResult
    mutating func group(_ ids: [UUID], id: UUID = UUID()) -> UUID? {
        let run = chapterOrder.filter(ids.contains)
        guard let first = run.first, adjoin(Set(run)) else { return nil }
        let group = MusicGroup(id: id, chapters: run)
        let place: Int
        if let old = groupIndex(ofChapter: first), let node = arrangement.firstIndex(of: .group(musicGroups[old].id)) {
            // A run from the middle of a group splits it. What follows keeps the same music settings.
            let members = musicGroups[old].chapters, start = members.firstIndex(of: first) ?? 0
            let rest = members[start...].filter { !run.contains($0) }
            if start > 0, !rest.isEmpty {
                var tail = musicGroups[old]
                tail.id = UUID()
                tail.chapters = Array(rest)
                tail.tracks = tail.tracks.map { track in
                    var copy = track
                    copy.id = UUID()
                    return copy
                }
                tail.draft = nil
                musicGroups[old].chapters.removeAll(where: rest.contains)
                musicGroups.append(tail)
                arrangement.insert(.group(tail.id), at: node + 1)
            }
            place = start > 0 ? node + 1 : node
        } else {
            place = arrangement.firstIndex(of: .chapter(first)) ?? arrangement.count
        }
        let anchor = arrangement.indices.contains(place) ? arrangement[place] : nil
        for id in run { detach(id) }
        musicGroups.append(group)
        // Taking the chapters out may have shortened the list.
        let spot = anchor.flatMap { arrangement.firstIndex(of: $0) } ?? min(place, arrangement.count)
        arrangement.insert(.group(group.id), at: spot)
        dropEmptyGroups()
        return group.id
    }

    /// Groups that lost every chapter to another one go, unless music was chosen for them.
    private mutating func dropEmptyGroups() {
        let empty = Set(musicGroups.filter { $0.chapters.isEmpty && $0.tracks.isEmpty && $0.rhythm == nil }.map(\.id))
        musicGroups.removeAll { empty.contains($0.id) }
        arrangement.removeAll { if case .group(let id) = $0 { empty.contains(id) } else { false } }
    }

    /// Takes the music away. The chapters stay in place with the lengths they have.
    mutating func ungroup(_ id: UUID) {
        let before = shots
        dissolve(id)
        holdLengths(before)
    }

    mutating func dissolve(_ id: UUID) {
        guard let index = musicGroups.firstIndex(where: { $0.id == id }) else { return }
        let members = musicGroups[index].chapters
        arrangement = arrangement.flatMap { $0 == .group(id) ? members.map(Node.chapter) : [$0] }
        musicGroups.remove(at: index)
    }

    /// Shots that came under other music, and changed because of it, get the length they had. Free stays free,
    /// beats asked for become seconds that wait to be aligned.
    mutating func holdLengths(_ before: [Shot]) {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.card, $0) })
        for shot in shots {
            guard let was = old[shot.card], was.group != shot.group, was.frames != shot.frames || was.status != shot.status,
                  let index = cards.firstIndex(where: { $0.id == shot.card }) else { continue }
            if case .free = cards[index].length { continue }
            if cards[index].segment != nil { cards[index].start = MediaTime(was.trim.sourceRange.start) }
            cards[index].length = .seconds(MediaTime(was.trim.sourceRange.duration))
            cards[index].needsAlign = rhythm(ofCard: shot.card) != nil
        }
    }
}
