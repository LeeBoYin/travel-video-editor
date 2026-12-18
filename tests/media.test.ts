import { expect, it, vi } from 'vitest'
import { matchProxy, resolveSource, shootingTime } from '../src/media/import/catalog'
import { selectAudio } from '../src/media/decode/probe'

import { validLrvTail } from '../src/media/import/timing'

const noTiming = vi.fn(async () => null)
const source = { path: 'A/DJI_001.MP4', duration: 1 }
const proxy = { path: 'A/dji_001.LRF', duration: 1 }

it('matches only siblings and rejects duplicate candidates or originals', async () => {
  const other = { ...proxy, path: 'B/DJI_001.LRF' }
  expect((await matchProxy(source, [source, other, proxy], noTiming)).proxy).toBe(proxy)
  expect((await matchProxy(source, [source, other], noTiming)).proxy).toBeUndefined()
  expect((await matchProxy(source, [source, proxy, proxy], noTiming)).proxy).toBeUndefined()
  expect((await matchProxy(source, [source, source, proxy], noTiming)).proxy).toBeUndefined()
})
it('rejects unavailable or mismatched durations', async () => {
  for (const duration of [null, 0, 1.01]) {
    expect((await matchProxy(source, [source, { ...proxy, duration }], noTiming)).proxy).toBeUndefined()
  }
})
it('pairs VID with LRV in the same folder', async () => {
  const original = { path: 'VID_20260101_000000.mp4', duration: 8 }
  const preview = { path: 'LRV_20260101_000000.lrv', duration: 8 }
  expect((await matchProxy(original, [original, preview], noTiming)).proxy).toBe(preview)
})
it('prioritizes stereo AAC, ignores APAC and supports PCM and missing audio', () => {
  const apac = { codec: null, tag: 'apac', channels: 4 }
  const aac = { codec: 'aac', tag: 'mp4a', channels: 2 }
  const pcm = { codec: 'pcm-s24', tag: 'in24', channels: 2 }
  expect(selectAudio([apac, pcm, aac])).toBe(aac)
  expect(selectAudio([pcm])).toBe(pcm)
  expect(selectAudio([apac])).toBeUndefined()
  expect(selectAudio([])).toBeUndefined()
})
it('retains the QuickTime offset and applies time source precedence', () => {
  const file = new File([], 'VID_20261212_042103.mp4')
  const date = new Date(0)
  const apple = '2026-12-13T20:22:40+0800'
  expect(shootingTime(apple, date, file).value).toBe(apple)
  expect(shootingTime(null,date,file).source).toBe('mvhd')
  expect(shootingTime(null,null,file).value).toBe('2026-12-12T04:21:03')
  expect(shootingTime(null,null,new File([], 'other.mov')).source).toBe('修改時間')
})

const a = { scale: 60000, first: 0, step: 1001, count: 737 }
const b = { scale: 30000, first: 0, step: 1001, count: 369 }
const vid = { path: 'A/VID_odd.mp4', duration: 737 * 1001 / 60000 }
const lrv = { path: 'A/LRV_odd.lrv', duration: 369 * 1001 / 30000 }

it('accepts only the verified half-proxy-frame tail for LRV', async () => {
  const timing = vi.fn(async (file: typeof vid) => file === vid ? a : b)
  expect((await matchProxy(vid, [vid,lrv], timing)).proxy).toBe(lrv)
  expect(timing).toHaveBeenCalledTimes(2)
  expect((await matchProxy(vid, [vid,lrv,lrv], timing)).proxy).toBeUndefined()
  expect(timing).toHaveBeenCalledTimes(2)
  expect((await matchProxy(vid, [vid,lrv], async () => null)).proxy).toBeUndefined()
  expect((await matchProxy(vid, [vid,lrv], async () => {throw Error()})).proxy).toBeUndefined()
})

it('skips packet inspection on equal lengths, shorter proxies and LRF', async () => {
  const check = vi.fn(async () => a)
  await matchProxy(vid,[vid,{ ...lrv, duration: vid.duration }],check)
  await matchProxy(vid,[vid,{ ...lrv, duration: 1 }],check)
  await matchProxy(source,[source,{ ...proxy, duration: 1.01 }],check)
  expect(check).not.toHaveBeenCalled()
})

it('rejects inconsistent cadence, frame counts, origins and durations', () => {
  for (const change of [{first:1},{count:368},{step:1000},{scale:60000},{count:NaN}]) {
    expect(validLrvTail(a,{ ...b, ...change },vid.duration,lrv.duration)).toBe(false)
  }
  expect(validLrvTail(a,b,vid.duration,lrv.duration + 0.001)).toBe(false)
  expect(validLrvTail({...a,count:736},b,736*1001/60000,lrv.duration)).toBe(false)
})

it('reserves proxies for previews and keeps precise trim and export on originals', () => {
  for (const [original,preview] of [[source,proxy],[vid,lrv]] as const) {
    expect(resolveSource(original, preview, 'preview')).toBe(preview)
    expect(resolveSource(original, undefined, 'preview')).toBe(original)
    expect(resolveSource(original, preview, 'trim')).toBe(original)
    expect(resolveSource(original, preview, 'export')).toBe(original)
  }
})
