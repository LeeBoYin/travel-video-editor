import { boundaries } from '../../core/timeline'

export const inputs = {
  sourceBpm: 107, beatsPerSlot: 8, playbackRate: 1, fps: '60/1', slots: 100,
  reference: [
    { beatOffsetSec: '0', expected: [269, 538, 26916] },
    { beatOffsetSec: '0.42', expected: [294, 564, 26941] },
  ],
}

export function checkGrid() {
  const cards = Array.from({ length: inputs.slots }, () => ({ halfSlots: 2 }))
  return inputs.reference.flatMap(({ beatOffsetSec, expected }) => {
    const points = boundaries(cards, { ...inputs, mode: 'beat', beatOffsetSec })
    return [1, 2, 100].map((slot, i) => {
      const actual = Number(points[slot])
      return { beatOffsetSec, slot, expected: expected[i]!, actual, pass: actual === expected[i] }
    })
  })
}
