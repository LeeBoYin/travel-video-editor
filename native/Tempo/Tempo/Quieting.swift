import Foundation

/// Shots in places as loud as a cable car keep only the music, unless the user has set their sound.
extension Project {
    /// Whether something is heard once the original of this shot is silent.
    private func hasMusic(_ card: Card) -> Bool {
        guard let group = group(ofCard: card.id), !group.tracks.isEmpty else { return false }
        return chapters.first { $0.cards.contains(card.id) }?.originalOnly != true
    }

    /// Mutes noisy shots that nobody has touched, and gives the sound back where the music is gone.
    mutating func quiet(_ noisy: Set<UUID>) {
        guard !noisy.isEmpty || cards.contains(where: { $0.quieted == true }) else { return }
        let source = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0.source) })
        for index in cards.indices {
            let card = cards[index]
            guard let own = card.segment.flatMap({ source[$0] }) else { continue }
            if card.quieted == true {
                if !hasMusic(card) { (cards[index].muted, cards[index].quieted) = (false, nil) }
            } else if card.quieted == nil, noisy.contains(own), card.volume == 0.3, !card.muted, card.sound == nil, hasMusic(card) {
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
