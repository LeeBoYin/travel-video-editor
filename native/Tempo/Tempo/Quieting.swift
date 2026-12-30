import Foundation

/// Shots in places as loud as a cable car keep only the music, unless the user has set their sound.
extension Project {
    /// In film milliseconds, using the same overlaps, loops and silent passages as the mix.
    /// An unread song has no reliable end yet, so leave the original on.
    private func musicCoverage(_ songs: [Song], ducks: [Duck]) -> RangeSet<Int> {
        let known = Set(musicGroups.flatMap(\.tracks).filter { $0.duration != nil }.map(\.id))
        var coverage = RangeSet<Int>()
        for song in songs where song.volume > 0 && known.contains(song.track) {
            coverage.insert(contentsOf: song.start..<song.end)
        }
        for duck in ducks where duck.level == 0 { coverage.remove(contentsOf: duck.range) }
        return coverage
    }

    /// The rendered film can omit offline shots or songs. Recheck saved automatic mutes
    /// against the resolved timeline without changing the user's project on disk.
    func restoreUncoveredAudio(in gains: inout [Int: Float], film: [Catalog.FilmShot], songs: [Song], ducks: [Duck]) {
        let automatic = Dictionary(uniqueKeysWithValues: cards.filter { $0.quieted == true }.map { ($0.id, Float($0.volume)) })
        guard !automatic.isEmpty else { return }
        let coverage = musicCoverage(songs, ducks: ducks)
        for (index, shot) in film.enumerated() {
            if let volume = automatic[shot.card], !RangeSet(shot.frames.milliseconds).isSubset(of: coverage) {
                gains[index] = volume
            }
        }
    }

    /// Mutes noisy shots that nobody has touched, and gives the sound back where the music is gone.
    mutating func quiet(_ noisy: Set<UUID>) {
        guard !noisy.isEmpty || cards.contains(where: { $0.quieted == true }) else { return }
        let candidates = Set(segments.lazy.filter { noisy.contains($0.source) }.map(\.id))
        guard cards.contains(where: { $0.quieted == true || ($0.quieted == nil && $0.segment.map(candidates.contains) == true) }) else { return }
        let shots = self.shots, plan = soundPlan(for: shots)
        let coverage = musicCoverage(plan.songs, ducks: plan.ducks)
        var frame: Int64 = 0, covered = Set<UUID>()
        for shot in shots {
            let range = frame..<(frame + shot.frames)
            frame = range.upperBound
            if RangeSet(range.milliseconds).isSubset(of: coverage) { covered.insert(shot.card) }
        }
        for index in cards.indices {
            let card = cards[index]
            guard let segment = card.segment else { continue }
            if card.quieted == true {
                if !covered.contains(card.id) { (cards[index].muted, cards[index].quieted) = (false, nil) }
            } else if card.quieted == nil, candidates.contains(segment), card.volume == 0.3, !card.muted, card.sound == nil, covered.contains(card.id) {
                (cards[index].muted, cards[index].quieted) = (true, true)
            }
        }
    }

    /// Sound the user has set is never changed again.
    mutating func respectSound(from old: Project) {
        let before = Dictionary(uniqueKeysWithValues: old.cards.map { ($0.id, $0) })
        for index in cards.indices {
            let card = cards[index]
            guard let was = before[card.id], was.quieted == card.quieted else { continue }
            if was.volume != card.volume || was.muted != card.muted || was.sound != card.sound { cards[index].quieted = false }
        }
    }

    /// Shots that were muted for the user and are not any more were given back on purpose.
    mutating func keepSound(givenBackFrom old: Project) {
        let muted = Set(old.cards.filter { $0.quieted == true }.map(\.id))
        for index in cards.indices where cards[index].quieted == nil && muted.contains(cards[index].id) { cards[index].quieted = false }
    }
}
