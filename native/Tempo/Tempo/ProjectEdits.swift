import CoreMedia
import Foundation

/// Changes to the project that keep it valid. Each one is a single step for undo.
extension Project {
    /// Adds new files as unreviewed and follows files that moved, also to another folder.
    /// Missing sources stay, with their edits, until the user relinks them.
    mutating func merge(_ files: [MediaFile]) {
        let only = Dictionary(uniqueKeysWithValues: folders.compactMap { folder in folder.only.map { (folder.id, Set($0)) } })
        let files = files.filter { only[$0.location.folder]?.contains($0.location.path) ?? true }
        let found = Set(files.map(\.location))
        let known = Set(sources.map(\.location))
        var fresh = files.filter { !known.contains($0.location) }
        let missing = sources.indices.filter { !found.contains(sources[$0].location) }

        // Relink only one-to-one matches. Anything ambiguous is left for the user.
        let moves = missing.compactMap { index -> (Int, MediaFile)? in
            let options = fresh.filter { sources[index].matches($0) }
            guard options.count == 1, missing.filter({ sources[$0].matches(options[0]) }).count == 1 else { return nil }
            return (index, options[0])
        }
        for (index, file) in moves {
            sources[index].location = file.location
            fresh.removeAll { $0 == file }
        }
        let read = Dictionary(files.map { ($0.location, $0) }) { first, _ in first }
        for index in sources.indices {
            guard let file = read[sources[index].location] else { continue }
            if sources[index].captured == nil { sources[index].captured = file.captured }
            if sources[index].info == nil { sources[index].info = file.info }
        }
        for file in fresh {
            var source = Source(location: file.location, fileSize: file.fileSize, captured: file.captured, info: file.info)
            // A camera that was corrected stays corrected when more of its videos arrive.
            source.shift = sources.first {
                $0.location.folder == file.location.folder && $0.info?.camera == file.info?.camera && $0.shift != nil
            }?.shift
            sources.append(source)
            segments.append(Segment(source: source.id))
        }
    }

    /// Forgets folders that nothing refers to any more. `linked` ones stay, as files may still arrive there.
    mutating func dropUnusedFolders(except linked: Set<UUID>) {
        let songs = musicGroups.flatMap { $0.tracks + ($0.draft?.tracks ?? []) }.compactMap(\.location?.folder)
        let used = Set(sources.map(\.location.folder) + songs + activities.compactMap(\.location?.folder)
            + cards.compactMap(\.photo?.location?.folder))
        folders.removeAll { !linked.contains($0.id) && !used.contains($0.id) }
    }

    /// Takes a folder with all its footage out of the film. The files stay where they are.
    mutating func remove(folder: UUID) {
        let gone = Set(sources.filter { $0.location.folder == folder }.map(\.id))
        let parts = Set(segments.filter { gone.contains($0.source) }.map(\.id))
        removeCards(Set(cards.filter { card in
            card.segment.map(parts.contains) ?? false || card.photo?.location?.folder == folder
        }.map(\.id)))
        segments.removeAll { parts.contains($0.id) }
        sources.removeAll { gone.contains($0.id) }
        activities.removeAll { $0.location?.folder == folder }
        for index in musicGroups.indices {
            musicGroups[index].tracks.removeAll { $0.location?.folder == folder }
            musicGroups[index].draft?.tracks.removeAll { $0.location?.folder == folder }
        }
        folders.removeAll { $0.id == folder }
    }

    // MARK: Reviewing

    /// Keep places one card on the board, by shooting time until the user arranges cards by hand.
    /// Any other mark takes the cards off the board. Without `chapter`, shooting time decides the chapter.
    /// Puts videos that looked like accidents among the others.
    mutating func want(_ wanted: Set<UUID>) {
        for index in sources.indices where wanted.contains(sources[index].id) { sources[index].wanted = true }
    }

    mutating func mark(_ segment: UUID, as mark: Mark, in chapter: UUID? = nil) {
        guard let index = segments.firstIndex(where: { $0.id == segment }), segments[index].mark != mark else { return }
        segments[index].mark = mark
        segments[index].reviewed = mark == .unreviewed ? nil : (segments.compactMap(\.reviewed).max() ?? 0) + 1
        // Looked at by the user, so it does not go back to the accidental ones.
        if let source = sources.firstIndex(where: { $0.id == segments[index].source }), sources[source].isBrief { sources[source].wanted = true }
        if mark == .keep {
            var card = Card(segment: segment)
            card.slot = brief?.slot
            cards.append(card)
            let place = chapter.flatMap(chapterIndex) ?? chapterIndex(forSegment: segment)
            let later = chapters[place].order == .auto ? firstCard(after: card.id, in: place) : nil
            chapters[place].cards.insert(card.id, at: later ?? chapters[place].cards.count)
        } else {
            removeCards(Set(cards.filter { $0.segment == segment }.map(\.id)))
        }
    }

    func chapterIndex(_ id: UUID) -> Int? { chapters.firstIndex { $0.id == id } }
    func chapter(ofCard card: UUID) -> Int? { chapters.firstIndex { $0.cards.contains(card) } }

    /// The chapter that covers when a part was filmed, or the last chapter of the film.
    func chapterIndex(forSegment segment: UUID) -> Int {
        guard chapters.count > 1 else { return 0 }
        if let part = segments.first(where: { $0.id == segment }),
           let time = sources.first(where: { $0.id == part.source })?.time, let index = chapterIndex(at: time) { return index }
        return chapterOrder.last.flatMap(chapterIndex) ?? 0
    }

    func chapterIndex(at time: Date) -> Int? {
        let started = chapters.indices.filter { chapters[$0].start != nil }.sorted { chapters[$0].start! < chapters[$1].start! }
        return started.last { chapters[$0].start! <= time } ?? started.first
    }

    /// Takes cards away. A segment without a card is no longer kept, which the caller settles.
    mutating func removeCards(_ removed: Set<UUID>) {
        cards.removeAll { removed.contains($0.id) }
        for index in chapters.indices { chapters[index].cards.removeAll(where: removed.contains) }
    }

    /// Takes cards off the board. A clip that is there twice stays kept while one of its cards is left.
    mutating func takeOff(_ removed: Set<UUID>, as mark: Mark) {
        let parts = cards.filter { removed.contains($0.id) }.compactMap(\.segment)
        let left = Set(cards.filter { !removed.contains($0.id) }.compactMap(\.segment))
        for part in parts where !left.contains(part) { self.mark(part, as: mark) }
        removeCards(removed)
    }

    private func firstCard(after card: UUID, in chapter: Int) -> Int? {
        let places = shootingPlaces()
        guard let new = places[card] else { return nil }
        return chapters[chapter].cards.firstIndex { places[$0].map { new < $0 } ?? false }
    }

    /// Framing a shot also keeps it.
    mutating func setTrim(_ trim: SlipTrim, for segment: UUID) {
        guard let segment = segments.first(where: { $0.id == segment }),
              let source = sources.firstIndex(where: { $0.id == segment.source }) else { return }
        let span = MediaRange(trim.playableRange)
        if sources[source].playable?.contains(span) != true {
            sources[source].playable = (sources[source].playable ?? []) + [span]
        }
        mark(segment.id, as: .keep)
        guard let card = cards.firstIndex(where: { $0.segment == segment.id }) else { return }
        let current = shots.first { $0.card == cards[card].id }
        // Sliding keeps the length the user asked for. Only a new length replaces it.
        if cards[card].start == nil || current?.frames != trim.frameCount {
            cards[card].length = .seconds(MediaTime(trim.sourceRange.duration))
            cards[card].needsAlign = rhythm(ofCard: cards[card].id) != nil
        }
        cards[card].start = MediaTime(trim.sourceRange.start)
    }

    /// Media facts are not edits, so undo must not drop them.
    mutating func copyMedia(from other: Project) {
        let known = Dictionary(uniqueKeysWithValues: other.sources.map { ($0.id, $0) })
        for index in sources.indices {
            guard let source = known[sources[index].id] else { continue }
            if sources[index].playable == nil { sources[index].playable = source.playable }
            if sources[index].info == nil { sources[index].info = source.info }
        }
    }

    // MARK: Music

    /// The song of a film with a single one.
    var song: Track? { musicGroups.first?.tracks.first }

    /// One song for the whole film. Removing it keeps the rhythm, so the cut stays as it was.
    mutating func setMusic(_ track: Track?, rhythm: Rhythm?) {
        if track == nil, rhythm == nil {
            if let group = musicGroups.first { dissolve(group.id) }
            return
        }
        if musicGroups.isEmpty { group(chapterOrder) }
        musicGroups[0].tracks = track.map { [$0] } ?? []
        musicGroups[0].rhythm = rhythm
    }
}
