import { Ratio } from '../time'

type Card = { halfSlots: number } | { freeSec: string }
type Grid =
  | { mode: 'beat', sourceBpm: number, correctedBpm?: number, playbackRate: number,
      beatsPerSlot: number, beatOffsetSec: string }
  | { mode: 'fixed', slotSec: string }
  | { mode: 'fit', durationSec: string }

const zero = new Ratio(0n)
const sec = Ratio.decimal

function positive(value: Ratio) {
  if (value.n <= 0n) throw new RangeError('Expected positive duration or rate')
  return value
}

// Adjacent entries delimit [start, end). Accumulate weights, never rounded lengths.
export function boundaries(cards: readonly Card[], grid: Grid, fps = sec(60), start = zero) {
  let totalFree = zero
  let totalUnits = 0n
  for (const card of cards) {
    if ('freeSec' in card) totalFree = totalFree.add(positive(sec(card.freeSec)))
    else {
      if (!Number.isInteger(card.halfSlots) || card.halfSlots < 1 || card.halfSlots > 6)
        throw new RangeError('Expected 1 to 6 half slots')
      totalUnits += BigInt(card.halfSlots)
    }
  }

  let unit: Ratio
  let offset = zero
  switch (grid.mode) {
    case 'beat': {
      const bpm = positive(sec(grid.correctedBpm ?? grid.sourceBpm)).mul(positive(sec(grid.playbackRate)))
      unit = sec(30).mul(positive(sec(grid.beatsPerSlot))).div(bpm)
      offset = sec(grid.beatOffsetSec)
      break
    }
    case 'fixed':
      unit = positive(sec(grid.slotSec)).div(sec(2))
      break
    case 'fit':
      unit = positive(sec(grid.durationSec).sub(totalFree)).div(new Ratio(totalUnits))
      break
  }

  let units = 0n
  let free = zero
  const points = [start.ticks(fps)]
  for (const card of cards) {
    if ('freeSec' in card) free = free.add(sec(card.freeSec))
    else units += BigInt(card.halfSlots)
    const end = start.add(free).add(units ? offset : zero).add(unit.mul(new Ratio(units)))
    const frame = end.ticks(fps)
    if (frame <= points.at(-1)!) throw new RangeError('Empty or reversed frame interval')
    points.push(frame)
  }
  return points
}
