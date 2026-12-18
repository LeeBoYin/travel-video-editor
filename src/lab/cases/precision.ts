import { controlRow, nativeRow, summarize } from '../../core/color/probe'
import { decodePreferences, errorName } from '../../media/decode/precision'
import type { Metadata } from '../../media/decode/probe'
import { integerUpload } from '../../media/render/integer'

function upload(row: number[][]) {
  try { return integerUpload(row) }
  catch (e) { return { error: e instanceof Error ? e.message : 'GPU error' } }
}

async function read(frame: VideoFrame) {
  const rect = frame.visibleRect!
  const y = Math.floor(rect.height/4)*2
  const options = { rect: { x: rect.x, y: rect.y+y, width: rect.width, height: 1 } }
  const info = { format: frame.format, rect: rect.toJSON(), color: frame.colorSpace.toJSON(), y }
  let stage = 'allocationSize'
  try {
    const size = frame.allocationSize(options)
    const bytes = new Uint8Array(size)
    stage = 'copyTo'
    const start = performance.now()
    const layout = await frame.copyTo(bytes, options)
    const copyMs = performance.now() - start
    stage = 'layout'
    const row = nativeRow(frame.format, bytes, layout, rect.width)
    if (!row) return { ...info, stage, error:'Unknown layout' }
    const digest = await crypto.subtle.digest('SHA-256', new Uint16Array(row.flat()))
    const sha256 = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2,'0')).join('')
    return { ...info, size, layout, copyMs, sha256, native: summarize(row), gpu: upload(row) }
  } catch (e) { return { ...info, stage, error: errorName(e) } }
}

export async function precision(file: File, meta: Metadata, seconds: number) {
  const control = upload(controlRow())
  return { control, ...await decodePreferences(file,meta,seconds,read) }
}
