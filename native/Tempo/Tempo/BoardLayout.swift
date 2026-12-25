import CoreGraphics

/// Where storyboard cards lie. Rows are only a way to fit the window: the end of one row and the start
/// of the next are the same place in the film.
struct BoardLayout: Equatable {
    static let gap: CGFloat = 8
    static let margin: CGFloat = 12
    /// Room above the first row, so the selection border is not cut off.
    static let top: CGFloat = 3

    private(set) var rows: [Range<Int>] = []
    private(set) var frames: [CGRect] = []
    let cardHeight: CGFloat
    private(set) var height: CGFloat = 0

    init(widths: [CGFloat] = [], cardHeight: CGFloat = 0, width: CGFloat = 0) {
        self.cardHeight = cardHeight
        var x = Self.margin, y = Self.top, first = 0
        for (index, wanted) in widths.enumerated() {
            let card = min(wanted, max(1, width - 2 * Self.margin))
            if index > first, x + card > width - Self.margin {
                rows.append(first..<index)
                (x, y, first) = (Self.margin, y + cardHeight + Self.gap, index)
            }
            frames.append(CGRect(x: x, y: y, width: card, height: cardHeight))
            x += card + Self.gap
        }
        if !widths.isEmpty { rows.append(first..<widths.count) }
        height = widths.isEmpty ? 0 : y + cardHeight + Self.margin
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

    func cards(in rect: CGRect) -> [Int] { frames.indices.filter { frames[$0].intersects(rect) } }

    private func row(at y: CGFloat) -> Int? {
        guard !rows.isEmpty else { return nil }
        let row = Int(((y - Self.top + Self.gap / 2) / (cardHeight + Self.gap)).rounded(.down))
        return min(max(row, 0), rows.count - 1)
    }

    struct Insertion: Equatable {
        /// The card that will follow, or the number of cards for the end of the film.
        let index: Int
        let line: CGRect
    }

    func insertion(at point: CGPoint) -> Insertion {
        guard let row = row(at: point.y) else {
            return Insertion(index: 0, line: CGRect(x: Self.margin - 1.5, y: Self.top, width: 3, height: max(cardHeight, 40)))
        }
        let cards = rows[row]
        let below = point.y > frames[cards.lowerBound].maxY + Self.gap
        let index = below ? cards.upperBound : cards.first { point.x < frames[$0].midX } ?? cards.upperBound
        // In the middle of the gap, or just outside the first and last card.
        let x = index > cards.lowerBound ? frames[index - 1].maxX + Self.gap / 2 : frames[index].minX - Self.gap / 2
        return Insertion(index: index, line: CGRect(x: x - 1.5, y: frames[cards.lowerBound].minY, width: 3, height: cardHeight))
    }

    /// The card in the row above or below whose middle is nearest.
    func neighbour(of index: Int, rows step: Int) -> Int? {
        guard let row = rows.firstIndex(where: { $0.contains(index) }), rows.indices.contains(row + step) else { return nil }
        let x = frames[index].midX
        return rows[row + step].min { abs(frames[$0].midX - x) < abs(frames[$1].midX - x) }
    }
}
