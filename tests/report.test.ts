import { expect, it, vi } from 'vitest'
import { measure } from '../src/lab/metrics/run'

it('retains raw measurements, per-second samples and median', async () => {
  vi.useFakeTimers()
  try {
    const durations = [2000,100,900]
    const report = await measure('test', {}, () => {
      vi.advanceTimersByTime(durations.shift()!)
      return [{ pass: true }]
    })
    expect(report.medianMs).toBe(900)
    expect(report.samples.map(s => s.atMs)).toEqual([0,1000,2000,3000,3000])
    expect(report.events).toHaveLength(6)
    expect(report.pass).toBe(true)
    expect(vi.getTimerCount()).toBe(0)
  } finally { vi.useRealTimers() }
})
it('records partial evidence when a trial throws', async () => {
  let count = 0
  const report = await measure('test', {}, () => {
    if (++count === 2) throw new Error('test failure')
    return [{ pass: true }]
  })
  expect(report.pass).toBe(false)
  expect(report.error).toContain('test failure')
  expect(report.trials).toHaveLength(1)
  expect(report.medianMs).toBeNull()
})
it('cannot pass with missing or failed checks', async () => {
  expect((await measure('test', {}, () => [])).pass).toBe(false)
  expect((await measure('test', {}, () => [{pass:false}])).pass).toBe(false)
})
