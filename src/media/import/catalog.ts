import { validLrvTail, type Cadence } from './timing'

export type Entry = { file: File, path: string }
export const isProxy = (path: string) => /\.(lrf|lrv)$/i.test(path)
export const supported = (path: string) => /\.(mov|mp4|lrf|lrv)$/i.test(path)

export async function* walk(dir: FileSystemDirectoryHandle, prefix = ''): AsyncGenerator<Entry> {
  for await (const item of dir.values()) {
    const path = prefix + item.name
    if (item.kind === 'directory') yield* walk(item, path + '/')
    else if (supported(path)) yield { file: await item.getFile(), path }
  }
}

type Clip = { path: string, duration: number | null }
export async function matchProxy<T extends Clip>(
  source: T, files: T[], cadence: (clip: T) => Promise<Cadence | null>,
): Promise<{ proxy?: T, reason: string }> {
  const split = source.path.lastIndexOf('/') + 1
  const dir = source.path.slice(0, split)
  const name = source.path.slice(split)
  const target = /^dji_.+\.mp4$/i.test(name) ? name.slice(0,-4) + '.lrf'
    : /^vid_.+\.mp4$/i.test(name) ? 'lrv_' + name.slice(4,-4) + '.lrv' : null
  if (!target) return { reason: '無原生代理' }
  const candidates = files.filter(f => f.path.startsWith(dir) &&
    f.path.slice(split).toLowerCase() === target.toLowerCase())
  if (!candidates.length) return { reason: '缺少代理' }
  const proxy = candidates[0]!
  if (candidates.length !== 1 || files.filter(f => f.path.startsWith(dir) &&
    f.path.slice(split).toLowerCase() === name.toLowerCase()).length !== 1)
    return { reason: '同名衝突' }
  if (!source.duration || !proxy.duration || source.duration <= 0 || proxy.duration <= 0 ||
      !Number.isFinite(source.duration) || !Number.isFinite(proxy.duration))
    return { reason: '片長未知' }
  if (Math.round(source.duration*1e6) === Math.round(proxy.duration*1e6))
    return { proxy, reason: '檔名與片長吻合' }

  if (target.endsWith('.lrv') && proxy.duration > source.duration) {
    try {
      const a = await cadence(source)
      const b = await cadence(proxy)
      if (a && b && validLrvTail(a, b, source.duration, proxy.duration))
        return { proxy, reason: 'LRV 末幀對齊，預覽截止於原檔片尾' }
    } catch {
      return { reason: '無法驗證 LRV 時間，使用原檔' }
    }
  }
  return { reason: '片長不符' }
}

export type Purpose = 'preview' | 'trim' | 'export'
export function resolveSource<T>(original: T, proxy: T | undefined, purpose: Purpose) {
  return purpose === 'preview' && proxy ? proxy : original
}

export function shootingTime(raw: unknown, created: Date | null | undefined, file: File) {
  if (typeof raw === 'string' && Number.isFinite(Date.parse(raw))) return { source: 'QuickTime', value: raw }
  if (created && Number.isFinite(created.getTime())) return { source: 'mvhd', value: created.toISOString() }
  const stamp = /^(?:DJI_(\d{8})(\d{6})|VID_(\d{8})_(\d{6}))/i.exec(file.name)
  if (stamp) {
    const date = stamp[1] ?? stamp[3]!
    const time = stamp[2] ?? stamp[4]!
    const value = [date.slice(0,4),date.slice(4,6),date.slice(6)].join('-') + 'T' +
      [time.slice(0,2),time.slice(2,4),time.slice(4)].join(':')
    if (Number.isFinite(Date.parse(value+'Z'))) return { source: '檔名（時區未知）', value }
  }
  return { source: '修改時間', value: new Date(file.lastModified).toISOString() }
}
