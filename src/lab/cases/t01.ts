import { withSample, type Metadata } from '../../media/decode/probe'
import { nativeRow, summarize } from '../../core/color/probe'
import { probeUpload } from '../../media/render/upload'

async function copyRow(frame: VideoFrame, y: number) {
  const { x, y: top, width } = frame.visibleRect!
  const options = { rect: { x, y: top+y, width, height: 1 } }
  try {
    const bytes = new Uint8Array(frame.allocationSize(options))
    const layout = await frame.copyTo(bytes, options)
    const row = nativeRow(frame.format, bytes, layout, width)
    return row ? summarize(row) : { error: 'unsupported layout' }
  } catch (e) { return { error: e instanceof DOMException ? e.name : 'copy failed' } }
}

export async function t01(file: File, meta: Metadata, seconds: number, duration: number) {
  const result = await withSample(file, meta, seconds, duration, async sample => {
    const frame = sample.toVideoFrame()
    try {
      const rect = frame.visibleRect!
      const y = Math.floor(rect.height/4)*2
      const native = await copyRow(frame, y)
      return {
        format: frame.format, color: frame.colorSpace.toJSON(), rect: rect.toJSON(), y, native,
        ...probeUpload(frame,y),
      }
    } finally { frame.close() }
  })
  return { ...result, scale: meta.video.scale, track: meta.video.color, ptsMatch: result.pts === result.decodedPts }
}
