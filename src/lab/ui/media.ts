import { precision } from '../cases/precision'
import { t01 } from '../cases/t01'
import { inspect, decode, type Metadata, type Position } from '../../media/decode/probe'
import { isProxy, matchProxy, resolveSource, supported, walk, type Entry } from '../../media/import/catalog'
import { readCadence } from '../../media/import/timing'
import { environment, measure } from '../metrics/run'

const el = <T extends HTMLElement = HTMLElement>(id: string) => document.getElementById(id) as T
const list = el<HTMLSelectElement>('clips')
const source = el<HTMLSelectElement>('source')
const canvas = el<HTMLCanvasElement>('frame')
const status = el('probe-status')
const info = el('metadata')
const result = el('probe-result')
const controls = el<HTMLFieldSetElement>('controls')
const picker = el<HTMLInputElement>('files')
const folder = el<HTMLButtonElement>('folder')
const save = el<HTMLButtonElement>('probe-save')
type Clip = Entry & { id: string, meta?: Metadata, duration: number | null, error?: string }
let files: Clip[] = []
const matches = new Map<string, { proxy?: Clip, reason: string }>()
let reports: unknown[] = []
let batch = ''

function busy(state: boolean) {
  controls.disabled = state || !list.length
  folder.disabled = picker.disabled = state
  save.disabled = state || !reports.length
}

function selected(precise = false) {
  const original = files.find(f => f.id === list.value)!
  const { proxy, reason } = matches.get(original.id)!
  source.disabled = !proxy
  const clip = resolveSource(original, source.value === 'proxy' ? proxy : undefined, precise ? 'trim' : 'preview')
  return { clip, reason, original }
}

function show() {
  canvas.width = 0
  result.textContent = ''
  el('upload-result').textContent = ''
  if (!list.length) { info.textContent = ''; return }
  const { clip, reason } = selected()
  const meta = clip.meta
  info.textContent = [clip.path, reason, meta ? JSON.stringify({
    ...meta.video, timebase: '1/' + meta.video.scale, audio: meta.audio, selected: meta.selected,
    time: meta.time, gps: meta.gps ?? '未知',
  }, null, 2) : clip.error].join('\n')
}

async function mount(entries: AsyncIterable<Entry> | Iterable<Entry>) {
  files = []
  matches.clear()
  reports = [{ ...environment(), startedAt: new Date().toISOString() }]
  batch = crypto.randomUUID()
  list.replaceChildren()
  show()
  busy(true)
  status.textContent = '讀取檔案中…'
  const start = performance.now()
  try {
    for await (const entry of entries) {
      if (!supported(entry.path)) continue
      const clip: Clip = { ...entry, id: 'M' + (files.length + 1), duration: null }
      const before = performance.now()
      try {
        clip.meta = await inspect(entry.file)
        clip.duration = clip.meta.video.duration
      } catch (error) {
        clip.error = error instanceof Error ? error.message : '無法讀取'
      }
      files.push(clip)
      const meta = clip.meta
      reports.push({ id: clip.id, proxy: isProxy(clip.path), elapsedMs: performance.now()-before,
        video: meta?.video, audio: meta?.audio, selected: meta?.selected, timeSource: meta?.time.source,
        hasGps: !!meta?.gps, readable: !!meta })
      status.textContent = '已讀取 ' + files.length + ' 個檔案'
    }
    const pairs = []
    for (const file of files.filter(f => !isProxy(f.path))) {
      const pair = await matchProxy(file, files, clip => readCadence(clip.file))
      matches.set(file.id, pair)
      const { reason, proxy } = pair
      list.add(new Option(file.id + ' · ' + file.path + (file.error ? '（讀取失敗）' : ''), file.id))
      pairs.push({ id: file.id, reason, proxy: proxy?.id })
    }
    reports.push({ pairs, scanMs: performance.now()-start })
    status.textContent = '原檔 ' + list.length + ' · 已配對 ' + pairs.filter(p => p.proxy).length +
      ' · 未配對代理 ' + (files.length-list.length-pairs.filter(p => p.proxy).length) +
      ' · 讀取失敗 ' + files.filter(f => f.error).length
    resetSource()
  } catch { status.textContent = '列舉失敗，請檢查資料夾讀取權限並重選。' }
  finally { busy(false) }
}

type DirectoryWindow = Window & { showDirectoryPicker?: () => Promise<FileSystemDirectoryHandle> }
folder.onclick = async () => {
  const browser = window as DirectoryWindow
  if (!browser.showDirectoryPicker) { status.textContent = '請使用桌面版 Chrome 或選取單檔。'; return }
  try { await mount(walk(await browser.showDirectoryPicker())) }
  catch (error) {
    if (!(error instanceof DOMException && error.name === 'AbortError')) status.textContent = '未取得目錄權限'
  }
}
picker.onchange = () => {
  const file = picker.files?.[0]
  if (file) void mount([{ file, path: file.name }])
  picker.value = ''
}
function resetSource() {
  const proxy = matches.get(list.value)?.proxy
  source.value = proxy?.meta?.video.supported ? 'proxy' : 'original'
  show()
}
list.onchange = resetSource
source.onchange = show

async function probe(position: Position, precise = false) {
  const { clip, original } = selected(precise)
  const kind = clip === original ? '原檔' : '代理'
  const meta = clip.meta
  if (!meta) { result.textContent = '無法解析此檔案'; return }
  busy(true)
  canvas.width = 0
  result.textContent = '解碼中…'
  try {
    const inputs = { id: clip.id, originalId: original.id, position, purpose: precise ? 'trim' : 'preview' }
    const report = await measure('0B-decode', inputs, async () =>
      [await decode(clip.file, meta, position, canvas, original.duration!)])
    reports.push({ ...report, error: report.error ? 'decode failed' : null })
    const check = report.trials.at(-1)?.checks[0]
    result.textContent = kind + ' · ' + (report.error ?? (check ?
      (report.pass ? '3 輪通過' : '請檢查') + ' · 來源 PTS ' + check.pts +
      ' · 解碼 PTS ' + check.decodedPts + ' · 首段音訊 ' + check.audio +
      ' · 中位數 ' + report.medianMs?.toFixed(2) + ' ms' : '未取得樣本'))
  } finally { busy(false) }
}
for (const key of ['first','middle','last'] as const) el(key).onclick = () => probe(key)
el('seek').onclick = () => probe(el<HTMLInputElement>('second').valueAsNumber)
el('precise').onclick = () => probe(el<HTMLInputElement>('second').valueAsNumber, true)
save.onclick = () => {
  const link = document.createElement('a')
  link.download = 'Lab-' + batch + '.json'
  link.href = URL.createObjectURL(new Blob([JSON.stringify({ batch, reports },null,2)], { type:'application/json' }))
  link.click()
  setTimeout(() => URL.revokeObjectURL(link.href),1000)
}

function rangeName(value: boolean | null | undefined) {
  return value == null ? '未知' : value ? 'Full' : 'Limited'
}

el('upload').onclick = async () => {
  const { clip, original } = selected()
  const out = el('upload-result')
  if (!clip.meta) { out.textContent = '無法解析此檔案'; return }
  const seconds = el<HTMLInputElement>('second').valueAsNumber
  const run = { caseId: '0C-1', id: clip.id, originalId: original.id, seconds, runId: crypto.randomUUID() }
  busy(true)
  out.textContent = '檢查中…'
  try {
    const report = await t01(clip.file, clip.meta, seconds, original.duration!)
    reports.push({ ...run, ...report })
    const { data } = report
    out.textContent = [
      clip.id + ' · PTS ' + report.pts + ' / ' + report.scale + (report.ptsMatch ? '' : ' 解碼 PTS 不符'),
      '範圍（檔案 → 解碼）' + rangeName(report.track.fullRange) + ' → ' + rangeName(data.color.fullRange),
      (data.format ?? '格式未公開') + ' · Y 階數 ' + ('levels' in data.native ? data.native.levels : data.native.error),
      ...data.textures.map(t => t.format + ' · ' + ('levels' in t ? 'R 階數 ' + t.levels : t.error)),
      '讀回 ' + data.readback + ' · 詳細像素見匿名報告',
    ].join('\n')
  } catch (e) {
    const error = e instanceof RangeError ? '超出片長' : '解碼或 WebGL2 探測失敗'
    reports.push({ ...run, error })
    out.textContent = error
  } finally { busy(false) }
}

el('precision').onclick = async () => {
  const { clip, original } = selected()
  const out = el('upload-result')
  if (!clip.meta) { out.textContent = '無法解析此檔案'; return }
  const seconds = el<HTMLInputElement>('second').valueAsNumber
  const run = { caseId:'0C-1b', id:clip.id, originalId:original.id, seconds, runId:crypto.randomUUID() }
  busy(true)
  out.textContent = '檢查中…'
  try {
    const report = await precision(clip.file, clip.meta, seconds)
    reports.push({ ...run, ...report })
    const { control } = report
    out.textContent = [
      clip.id + ' · PTS ' + report.pts + ' / ' + report.scale,
      'R16UI 對照組 · ' + ('error' in control ? control.error : control.exact ? '逐點一致' : '讀回不符'),
      ...report.attempts.map(a => {
        const d = a.data
        const label = a.hardwareAcceleration + ' · '
        if (!d) return label + (a.supported === false ? '不支援' : a.stage + ' ' + (a.error ?? ''))
        if ('error' in d) return label + d.stage + ' ' + d.error
        return label + d.format + ' · Y 階數 ' + d.native.levels +
          ('error' in d.gpu ? ' · ' + d.gpu.error : d.gpu.exact ? ' · GPU 一致' : ' · GPU 不符')
      }),
    ].join('\n')
  } catch (e) {
    const error = e instanceof RangeError ? '超出片長' : '無法取得解碼設定或封包'
    reports.push({ ...run, error })
    out.textContent = error
  } finally { busy(false) }
}
