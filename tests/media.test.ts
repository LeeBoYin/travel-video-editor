import { expect, it } from 'vitest'
import { matchProxy, shootingTime } from '../src/media/import/catalog'
import { selectAudio } from '../src/media/decode/probe'

const source = { path: 'A/DJI_001.MP4', duration: 1 }
const proxy = { path: 'A/dji_001.LRF', duration: 1 }

it('matches only siblings and rejects duplicate candidates or originals', () => {
  const other = { ...proxy, path: 'B/DJI_001.LRF' }
  expect(matchProxy(source, [source, other, proxy]).proxy).toBe(proxy)
  expect(matchProxy(source, [source, other]).proxy).toBeUndefined()
  expect(matchProxy(source, [source, proxy, proxy]).proxy).toBeUndefined()
  expect(matchProxy(source, [source, source, proxy]).proxy).toBeUndefined()
})
it('rejects unavailable or mismatched durations', () => {
  for (const duration of [null, 0, 1.01]) {
    expect(matchProxy(source, [source, { ...proxy, duration }]).proxy).toBeUndefined()
  }
})
it('pairs VID with LRV in the same folder', () => {
  const original = { path: 'VID_20260101_000000.mp4', duration: 8 }
  const preview = { path: 'LRV_20260101_000000.lrv', duration: 8 }
  expect(matchProxy(original, [original, preview]).proxy).toBe(preview)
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
