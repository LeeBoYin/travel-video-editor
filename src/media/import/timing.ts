import { BlobSource, EncodedPacketSink, Input, MP4 } from 'mediabunny'

export type Cadence = { scale: number, first: number, step: number, count: number }

// Decode order may differ from presentation order. Only read packet headers.
export async function readCadence(file: File): Promise<Cadence | null> {
  const input = new Input({ formats: [MP4], source: new BlobSource(file) })
  try {
    const track = await input.getPrimaryVideoTrack()
    if (!track) return null
    const scale = await track.getTimeResolution()
    const pts: number[] = []
    let step = 0
    const sink = new EncodedPacketSink(track)
    for await (const packet of sink.packets(undefined, undefined, { metadataOnly: true })) {
      const duration = Math.round(packet.duration * scale)
      if (duration <= 0 || (step && step !== duration)) return null
      step = duration
      pts.push(Math.round(packet.timestamp * scale))
    }
    pts.sort((a,b) => a-b)
    const first = pts[0]
    if (first === undefined || !pts.every((t,i) => t === first + i * step)) return null
    return { scale, first, step, count: pts.length }
  } finally { input.dispose() }
}

// With 2:1 sampling, an odd final source frame occupies half a proxy frame.
// Matching starts, cadence and counts imply identical last PTS and exactly one extra source tick interval.
export function validLrvTail(a: Cadence, b: Cadence, originalSec: number, proxySec: number) {
  if (![a,b].every(t => [t.scale,t.first,t.step,t.count].every(Number.isSafeInteger)
      && t.scale > 0 && t.step > 0 && t.count > 1)) return false
  return a.count === 2 * b.count - 1
    && BigInt(a.first) * BigInt(b.scale) === BigInt(b.first) * BigInt(a.scale)
    && 2n * BigInt(a.step) * BigInt(b.scale) === BigInt(b.step) * BigInt(a.scale)
    && Math.round(originalSec * a.scale) === a.count * a.step
    && Math.round(proxySec * b.scale) === b.count * b.step
}
