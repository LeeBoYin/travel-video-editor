import { expect, it } from 'vitest'
import { Ratio, ptsTime } from '../src/core/time'
import { boundaries } from '../src/core/timeline'
import { checkGrid } from '../src/lab/cases/t03'

const beat = { mode: 'beat', sourceBpm: 107, beatsPerSlot: 8, playbackRate: 1, beatOffsetSec: '0' } as const
const full = { halfSlots: 2 }
const mixed = [{ halfSlots: 1 }, { freeSec: '6.3' }, { halfSlots: 4 }]

it('reproduces the six PRD reference boundaries', () => {
  expect(checkGrid().map(x => x.actual)).toEqual([269,538,26916,294,564,26941])
})
it('rounds ties toward the later frame, including signed positions', () => {
  expect(['-1.5','-0.51','-0.5','0.49','0.5'].map(s => Ratio.decimal(s).ticks(new Ratio(1n))))
    .toEqual([-1n,-1n,0n,0n,1n])
})
it('preserves exact decimal and large source timestamps', () => {
  expect(Ratio.decimal('0.4200')).toEqual(new Ratio(21n,50n))
  const pts = 9007199254740993n
  expect(ptsTime(pts, new Ratio(1n,90000n)).ticks(new Ratio(90000n))).toBe(pts)
})
it('uses absolute sample positions for 60000/1001', () => {
  const samples = [1n,2n,60000n].map(f => ptsTime(f,new Ratio(1001n,60000n)).ticks(new Ratio(48000n)))
  expect(samples).toEqual([801n,1602n,48048000n])
})
it('keeps every boundary within half a frame without accumulating drift', () => {
  const points = boundaries(Array(10000).fill(full), beat)
  let total = 0n
  for (const [i, frame] of points.entries()) {
    const delta = frame * 107n - BigInt(i) * 28800n
    if (delta < -53n || delta > 53n) throw new Error('Drift at ' + i)
    if (i) total += frame - points[i-1]!
  }
  expect(total).toBe(2691589n)
})
it('keeps Free fixed across song changes, correction and playback rate', () => {
  expect(boundaries(mixed, beat)).toEqual([0n,135n,513n,1051n])
  expect(boundaries(mixed, {...beat,correctedBpm: 100, playbackRate: 1.2})).toEqual([0n,120n,498n,978n])
  expect(boundaries(mixed, {...beat,sourceBpm: 120})).toEqual([0n,120n,498n,978n])
})
it('fits the remaining time by slot weight after deducting Free', () => {
  expect(boundaries(mixed,{mode:'fit',durationSec:'16.3'})).toEqual([0n,120n,498n,978n])
})
it('snaps once including nonzero chapter start and fixed seconds', () => {
  expect(boundaries([full,full],{mode:'fixed',slotSec:'0.024'},new Ratio(60n),Ratio.decimal('0.005')))
    .toEqual([0n,2n,3n])
})
it('rejects invalid timing and empty frame ranges', () => {
  expect(() => boundaries(mixed,{mode:'fit',durationSec:'6.3'})).toThrow()
  expect(() => boundaries([full],{...beat,sourceBpm:0})).toThrow()
  expect(() => boundaries([{freeSec:'0.001'}],beat)).toThrow()
  expect(() => Ratio.decimal('NaN')).toThrow()
})
