import CoreMedia
import Foundation

struct AudioTransition: Hashable {
    enum Curve: Hashable { case linear, equalPower }

    var milliseconds = 0
    var curve: Curve = .equalPower

    var duration: CMTime { CMTime(value: Int64(max(0, milliseconds)), timescale: 1_000) }
}

/// All edit points are in asset playback time (edit-list targets), never raw packet PTS.
/// Snap inward on the output sample grid. A visual frame at 60 fps is exactly 800 samples.
struct AudioTransitionPlan {
    static let rate: CMTimeScale = 48_000

    struct Piece {
        let index: Int
        var source: CMTimeRange
        var output: CMTimeRange
        var fadeIn: CMTimeRange?
        var fadeOut: CMTimeRange?
        let gain: Float
    }

    let pieces: [Piece]
    let curve: AudioTransition.Curve

    init(plan: RenderPlan, spans: [[CMTimeRange]], transition: AudioTransition,
         gains: [Int: Float] = [:]) {
        precondition(spans.count == plan.segments.count)
        curve = transition.curve
        var edits: [Piece] = []
        var previousTail: (piece: Int, handle: CMTime)?
        let requested = transition.duration.convertScale(Self.rate, method: .roundTowardZero)

        for (i, segment) in plan.segments.enumerated() {
            let gain = min(max(gains[i] ?? 1, 0), 1)
            let selected = segment.sourcePlaybackRange
            let cut = segment.outputRange.start
            var head: (piece: Int, handle: CMTime)?
            var tail: (piece: Int, handle: CMTime)?

            for span in spans[i] where gain > 0 {
                let localStart = (span.start - selected.start).convertScale(Self.rate, method: .roundTowardPositiveInfinity)
                let localEnd = (span.end - selected.start).convertScale(Self.rate, method: .roundTowardNegativeInfinity)
                let start = max(.zero, localStart)
                let end = min(selected.duration, localEnd)
                guard end > start else { continue }
                // Each handle belongs only to the edit that actually touches the cut.
                if start == .zero { head = (edits.count, .zero - localStart) }
                if end == selected.duration { tail = (edits.count, localEnd - end) }
                edits.append(Piece(index: i, source: .init(start: selected.start + start, duration: end - start),
                                   output: .init(start: cut + start, duration: end - start), gain: gain))
            }

            defer { previousTail = tail }
            guard i > 0, requested > .zero else { continue }
            let half = CMTime(value: requested.value / 2, timescale: Self.rate)
            // Earlier seams keep priority. No third active source or intersecting ramps.
            let before = previousTail.map {
                let piece = edits[$0.piece]
                return cut - (piece.fadeIn?.end ?? piece.output.start)
            } ?? .zero
            let after = head.map { edits[$0.piece].output.duration } ?? .zero

            switch (previousTail, head) {
            case let (left?, right?):
                let maxBefore = min(right.handle, before)
                let maxAfter = min(left.handle, after)
                let length = min(requested, maxBefore + maxAfter)
                guard length > .zero else { continue }
                let lead = min(maxBefore, max(half, length - maxAfter))
                let trail = length - lead
                let overlap = CMTimeRange(start: cut - lead, duration: length)
                edits[left.piece].source.duration = edits[left.piece].source.duration + trail
                edits[left.piece].output.duration = edits[left.piece].output.duration + trail
                edits[left.piece].fadeOut = overlap
                let incoming = edits[right.piece].source
                edits[right.piece].source = .init(start: incoming.start - lead, duration: incoming.duration + lead)
                edits[right.piece].output = .init(start: overlap.start, duration: after + lead)
                edits[right.piece].fadeIn = overlap
            case let (left?, nil) where before > .zero:
                let length = min(half, before)
                edits[left.piece].fadeOut = .init(start: cut - length, duration: length)
            case let (nil, right?):
                edits[right.piece].fadeIn = .init(start: cut, duration: min(half, after))
            default:
                break
            }
        }
        pieces = edits
    }
}
