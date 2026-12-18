import { EncodedPacketSink } from 'mediabunny'
import { open, type Metadata } from './probe'

export function errorName(e: unknown) {
  return e instanceof DOMException ? e.name : e instanceof Error ? e.name : 'UnknownError'
}

// Feed packets in decode order through the target, then flush reordered pictures.
async function attempt<T>(sink: EncodedPacketSink, config: VideoDecoderConfig, at: number,
  scale: number, pts: number, read: (frame: VideoFrame) => Promise<T>) {
  const result: {
    hardwareAcceleration?: HardwareAcceleration, supported?: boolean, stage: string,
    error?: string, decodedPts?: number, decodeMs?: number, packets: number, data?: T
  } = { hardwareAcceleration: config.hardwareAcceleration, stage: 'support', packets: 0 }
  let decoder: VideoDecoder | undefined
  let target: VideoFrame | undefined
  let failure: DOMException | undefined
  try {
    result.supported = !!(await VideoDecoder.isConfigSupported(config)).supported
    if (!result.supported) return result
    result.stage = 'key'
    let packet = await sink.getKeyPacket(at)
    if (!packet) return result
    result.stage = 'configure'
    decoder = new VideoDecoder({
      output(frame) {
        const tick = Math.round(frame.timestamp * scale / 1e6)
        if (tick === pts && !target) {
          target = frame
          result.decodedPts = tick
        } else frame.close()
      },
      error(e) { failure = e },
    })
    const start = performance.now()
    decoder.configure(config)
    result.stage = 'decode'
    while (packet) {
      if (failure) throw failure
      decoder.decode(packet.toEncodedVideoChunk())
      result.packets++
      if (Math.round(packet.timestamp * scale) === pts) break
      packet = await sink.getNextPacket(packet)
    }
    await decoder.flush()
    result.decodeMs = performance.now() - start
    result.stage = 'missingPTS'
    if (!target) return result
    result.stage = 'read'
    result.data = await read(target)
    result.stage = 'decoded'
  } catch (e) { result.error = errorName(failure ?? e) }
  finally {
    if (decoder && decoder.state !== 'closed') decoder.close()
    target?.close()
  }
  return result
}

export async function decodePreferences<T>(file: File, meta: Metadata, seconds: number,
  read: (frame: VideoFrame) => Promise<T>) {
  const { firstPts, scale, color, duration } = meta.video
  if (!Number.isFinite(seconds) || seconds < 0 || seconds >= duration) throw new RangeError()
  const input = open(file)
  try {
    const video = await input.getPrimaryVideoTrack()
    const config = await video?.getDecoderConfig()
    if (!video || !config) throw new Error('Missing decoder config')
    const sink = new EncodedPacketSink(video)
    const at = firstPts / scale + seconds
    const packet = await sink.getPacket(at, { metadataOnly: true })
    if (!packet) throw new Error('Missing packet')
    const pts = Math.round(packet.timestamp * scale)
    const attempts = []
    for (const hardwareAcceleration of ['no-preference','prefer-hardware','prefer-software'] as const) {
      attempts.push(await attempt(sink, { ...config, hardwareAcceleration }, at, scale, pts, read))
    }
    return { pts, scale, track: color, attempts }
  } finally { input.dispose() }
}
