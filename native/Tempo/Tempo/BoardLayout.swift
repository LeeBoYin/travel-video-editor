import CoreGraphics
import Foundation

/// Where storyboard cards lie. Rows are only a way to fit the window: the end of one row and the start
/// of the next are the same place in the film. Every chapter starts a new row under its own title.
struct BoardLayout: Equatable {
    static let gap: CGFloat = 8
    static let margin: CGFloat = 12
    /// Room above the first row, so the selection border is not cut off.
    static let top: CGFloat = 3
    static let title: CGFloat = 26

    struct Chapter: Equatable {
        var id: UUID?
        var widths: [CGFloat]
        /// Dashed places after the last card, for music that goes on without pictures.
        var places = 0
        var folded = false
    }

    struct Block: Equatable {
        let id: UUID?
        /// Cards of this chapter, counted through the film.
        var cards: Range<Int>
        var title: CGRect?
        var rows: Range<Int>
        /// Where a card may be dropped when the chapter has none.
        var empty: CGRect?
        var places: [CGRect] = []
        var bottom: CGFloat = 0
    }

    private(set) var rows: [Range<Int>] = []
    private(set) var frames: [CGRect] = []
    private(set) var blocks: [Block] = []
    let cardHeight: CGFloat
    private(set) var height: CGFloat = 0

    init(widths: [CGFloat] = [], cardHeight: CGFloat = 0, width: CGFloat = 0) {
        self.init(chapters: [Chapter(widths: widths)], titled: false, cardHeight: cardHeight, width: width)
    }

    init(chapters: [Chapter], titled: Bool, cardHeight: CGFloat, width: CGFloat) {
        self.cardHeight = cardHeight
        var y = Self.top
        for chapter in chapters {
            let firstCard = frames.count, firstRow = rows.count
            var block = Block(id: chapter.id, cards: firstCard..<firstCard, rows: firstRow..<firstRow)
            if titled {
                block.title = CGRect(x: Self.margin, y: y, width: max(1, width - 2 * Self.margin), height: Self.title)
                y += Self.title + 4
            }
            var x = Self.margin, start = firstCard
            let usual = chapter.widths.last ?? (cardHeight * 16 / 9)
            for (offset, wanted) in (chapter.widths + Array(repeating: usual, count: chapter.folded ? 0 : chapter.places)).enumerated() {
                let isCard = offset < chapter.widths.count
                // A folded chapter keeps its cards, all under the title.
                if chapter.folded {
                    frames.append(CGRect(x: Self.margin, y: y - Self.title - 4, width: 0, height: 0))
                    continue
                }
                let card = min(wanted, max(1, width - 2 * Self.margin))
                if x > Self.margin, x + card > width - Self.margin {
                    if isCard || start < frames.count {
                        rows.append(start..<frames.count)
                        start = frames.count
                    }
                    (x, y) = (Self.margin, y + cardHeight + Self.gap)
                }
                let frame = CGRect(x: x, y: y, width: card, height: cardHeight)
                if isCard { frames.append(frame) } else { block.places.append(frame) }
                x += card + Self.gap
            }
            block.cards = firstCard..<frames.count
            if chapter.folded { /* Only the title is left. */ }
            else if chapter.widths.isEmpty, block.places.isEmpty {
                if titled {
                    let frame = CGRect(x: Self.margin, y: y, width: min(220, max(1, width - 2 * Self.margin)), height: min(cardHeight, 48))
                    block.empty = frame
                    y = frame.maxY + Self.gap
                }
            } else {
                if start < frames.count { rows.append(start..<frames.count) }
                y += cardHeight + Self.gap
            }
            block.rows = firstRow..<rows.count
            if titled { y += 6 }
            block.bottom = y
            blocks.append(block)
        }
        height = y > Self.top ? y - Self.gap + Self.margin : 0
    }

    /// How wide a card is beside one of the usual length. Limited, so short shots stay readable.
    static func stretch(_ ratio: Double) -> CGFloat {
        let points: [(ratio: Double, width: Double)] = [(0.25, 0.65), (0.5, 0.8), (1, 1), (1.5, 1.25), (2, 1.5)]
        guard ratio > points[0].ratio else { return points[0].width }
        for (a, b) in zip(points, points.dropFirst()) where ratio <= b.ratio {
            return a.width + (b.width - a.width) * (ratio - a.ratio) / (b.ratio - a.ratio)
        }
        return points[points.count - 1].width
    }

    func card(at point: CGPoint) -> Int? { frames.firstIndex { $0.contains(point) } }

    func cards(in rect: CGRect) -> [Int] { frames.indices.filter { frames[$0].width > 0 && frames[$0].intersects(rect) } }

    struct Insertion: Equatable {
        /// The card that will follow, or the number of cards for the end of the film.
        let index: Int
        let line: CGRect
        var chapter: UUID?
        /// At the end of its chapter, where the next card belongs to another one.
        var isLast = false
    }

    func insertion(at point: CGPoint) -> Insertion {
        let block = blocks.first { point.y < $0.bottom - 3 } ?? blocks.last
        guard let block, !block.rows.isEmpty else {
            let frame = block?.empty ?? block?.title ?? block?.places.first
            let y = frame?.minY ?? Self.top
            return Insertion(index: block?.cards.upperBound ?? 0,
                             line: CGRect(x: (frame?.minX ?? Self.margin) - 1.5, y: y, width: 3, height: frame?.height ?? max(cardHeight, 40)),
                             chapter: block?.id, isLast: true)
        }
        // The gap between two rows is shared by both.
        let row = block.rows.first { point.y < frames[rows[$0].lowerBound].maxY + Self.gap / 2 }
        let cards = rows[row ?? block.rows.upperBound - 1]
        let index = row == nil ? cards.upperBound : cards.first { point.x < frames[$0].midX } ?? cards.upperBound
        // In the middle of the gap, or just outside the first and last card.
        let x = index > cards.lowerBound ? frames[index - 1].maxX + Self.gap / 2 : frames[index].minX - Self.gap / 2
        return Insertion(index: index, line: CGRect(x: x - 1.5, y: frames[cards.lowerBound].minY, width: 3, height: cardHeight),
                         chapter: block.id, isLast: index == block.cards.upperBound)
    }

    /// The card in the row above or below whose middle is nearest.
    func neighbour(of index: Int, rows step: Int) -> Int? {
        guard let row = rows.firstIndex(where: { $0.contains(index) }), rows.indices.contains(row + step) else { return nil }
        let x = frames[index].midX
        return rows[row + step].min { abs(frames[$0].midX - x) < abs(frames[$1].midX - x) }
    }
}
