declare const __BUILD__: { commit: string, lockSha256: string }

export function environment() {
  return { build: __BUILD__, browser: navigator.userAgent }
}

type Counters = { decoders: number, openFrames: number, queueDepth: number, droppedFrames: number }

export async function measure<T extends { pass: boolean }>(
  caseId: string, inputs: unknown, task: () => T[] | Promise<T[]>,
  counters?: () => Counters,
) {
  const runId = crypto.randomUUID()
  const startedAt = new Date().toISOString()
  const start = performance.now()
  const elapsed = () => performance.now() - start
  const events: { atMs: number, name: string }[] = []
  const samples: { atMs: number, heapBytes: number | null, counters: Counters | null }[] = []
  function sample() {
    const memory = (performance as Performance & { memory?: { usedJSHeapSize: number } }).memory
    samples.push({ atMs: elapsed(), heapBytes: memory?.usedJSHeapSize ?? null, counters: counters?.() ?? null })
  }
  const trials: { durationMs: number, checks: T[] }[] = []
  const timer = setInterval(sample, 1000)
  let error: string | null = null
  try {
    sample()
    for (let round = 1; round <= 3; round++) {
      events.push({ atMs: elapsed(), name: 'start-' + round })
      const before = performance.now()
      const checks = await task()
      trials.push({ durationMs: performance.now() - before, checks })
      events.push({ atMs: elapsed(), name: 'end-' + round })
    }
  } catch (cause) {
    error = String(cause)
    events.push({ atMs: elapsed(), name: 'error' })
  } finally {
    clearInterval(timer)
    sample()
  }
  const pass = error === null && trials.every(t => t.checks.length && t.checks.every(c => c.pass))
  const medianMs = trials.length === 3 ? trials.map(t => t.durationMs).sort((a,b) => a-b)[1]! : null
  return {
    runId, startedAt, caseId, inputs, ...environment(),
    pass, error, trials, medianMs, events, samples,
  }
}
