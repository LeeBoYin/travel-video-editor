import { AudioSampleSink, BlobSource, EncodedPacketSink, Input, MP4, QTFF, VideoSampleSink, type VideoSample } from 'mediabunny'
import { shootingTime } from '../import/catalog'

export function open(file: File) {
  return new Input({ formats: [MP4, QTFF], source: new BlobSource(file) })
}

type Track = { codec: string | null, channels: number, tag: string }
export function selectAudio<T extends Track>(tracks: T[]) {
  const usable = tracks.filter(t => !/apac/i.test(t.tag))
  return usable.find(t => t.codec === 'aac' && t.channels === 2)
    ?? usable.find(t => t.codec === 'aac' || t.codec?.startsWith('pcm-'))
}

export async function inspect(file: File) {
  const input = open(file)
  try {
    const video = await input.getPrimaryVideoTrack()
    if (!video) throw new Error('無視訊軌')
    const scale = await video.getTimeResolution()
    const first = await video.getFirstTimestampOrNull()
    const last = await new EncodedPacketSink(video).getPacket(Infinity, { metadataOnly: true })
    if (first === null || !last) throw new Error('無可讀影格')
    const audio = await Promise.all((await input.getAudioTracks()).map(async track => ({
      id: track.id, codec: await track.getCodec(), tag: String(await track.getInternalCodecId() ?? ''),
      channels: await track.getNumberOfChannels(), hz: await track.getSampleRate(),
    })))
    const tags = await input.getMetadataTags()
    const color = await video.getColorSpace()
    const gps = tags.raw?.['com.apple.quicktime.location.ISO6709']
    return {
      video: {
        codec: await video.getCodec(), format: await video.getCodecParameterString(),
        width: await video.getDisplayWidth(), height: await video.getDisplayHeight(),
        rotation: await video.getRotation(), color: {
          primaries: color.primaries ?? null, transfer: color.transfer ?? null,
          matrix: color.matrix ?? null, fullRange: color.fullRange ?? null,
        },
        supported: await video.canDecode(), scale,
        firstPts: Math.round(first * scale), lastPts: Math.round(last.timestamp * scale),
        duration: (await video.computeDuration({metadataOnly:true})) - first,
      },
      audio, selected: selectAudio(audio)?.id ?? null,
      time: shootingTime(tags.raw?.['com.apple.quicktime.creationdate'], tags.creationTime, file),
      gps: typeof gps === 'string' ? gps : null,
    }
  } finally { input.dispose() }
}

export type Metadata = Awaited<ReturnType<typeof inspect>>
export type Position = 'first' | 'middle' | 'last' | number

export async function withSample<T>(file: File, meta: Metadata, position: Position, originalDuration: number,
  read: (sample: VideoSample, input: Input) => Promise<T>) {
  const { firstPts, lastPts, scale } = meta.video
  const duration = Math.min(originalDuration, meta.video.duration)
  const seconds = position === 'first' ? 0 : position === 'middle' ? duration / 2 :
    position === 'last' ? (lastPts-firstPts)/scale : position
  if (!Number.isFinite(seconds) || seconds < 0 || seconds >= duration) throw new RangeError('超出片長')
  const input = open(file)
  try {
    const video = await input.getPrimaryVideoTrack()
    if (!video) throw new Error('無視訊軌')
    const at = position === 'last' ? lastPts/scale : firstPts/scale + seconds
    const packet = await new EncodedPacketSink(video).getPacket(at, { metadataOnly: true })
    if (!packet) throw new Error('找不到來源 PTS')
    const sample = await new VideoSampleSink(video).getSample(at)
    if (!sample) throw new Error('無解碼畫面')
    const pts = Math.round(packet.timestamp * scale)
    const decodedPts = Math.round(sample.timestamp * scale)
    try {
      return { seconds, pts, decodedPts, data: await read(sample, input) }
    } finally { sample.close() }
  } finally { input.dispose() }
}

export async function decode(file: File, meta: Metadata, position: Position, canvas: HTMLCanvasElement, originalDuration = meta.video.duration) {
  const { width, height } = meta.video
  const { seconds, pts, decodedPts, data } = await withSample(file, meta, position, originalDuration, async (sample, input) => {
    const ratio = Math.min(1, 960/width, 540/height)
    canvas.width = Math.round(width*ratio)
    canvas.height = Math.round(height*ratio)
    sample.draw(canvas.getContext('2d')!, 0, 0, canvas.width, canvas.height)

    let audio = meta.audio.length ? '無適用音軌' : '無音軌'
    let audioOk = !meta.audio.length
    if (meta.selected !== null) {
      try {
        const track = (await input.getAudioTracks()).find(t => t.id === meta.selected)!
        const chunk = await new AudioSampleSink(track).getSample(await track.getFirstTimestamp())
        if (chunk) {
          try {
            audioOk = chunk.numberOfFrames > 0
            audio = chunk.numberOfFrames + ' samples · ' + chunk.sampleRate + ' Hz'
          } finally { chunk.close() }
        } else audio = '無音訊樣本'
      } catch { audio = '音訊解碼失敗' }
    }
    return { audio, audioOk }
  })
  return { seconds, pts, decodedPts, audio: data.audio, pass: pts === decodedPts && data.audioOk }
}
