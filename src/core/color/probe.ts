// Read only the first row of a small native-format copy. Never request RGBA conversion.
export function nativeRow(format: string | null, bytes: Uint8Array, layout: PlaneLayout[], width: number) {
  if (!['NV12','I420','I420P10'].includes(format ?? '')) return null
  const ten = format === 'I420P10'
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const get = (i: number, x: number) => {
    const offset = layout[i]!.offset!
    return ten ? view.getUint16(offset + x*2, true) : bytes[offset+x]!
  }
  return Array.from({ length: width }, (_, x) => {
    const c = Math.floor(x/2)
    return format === 'NV12' ? [get(0,x), get(1,2*c), get(1,2*c+1)]
      : [get(0,x), get(1,c), get(2,c)]
  })
}

export function summarize(row: number[][]) {
  const first = row.map(pixel => pixel[0]!)
  const points = Array.from({ length: 9 }, (_, i) => {
    const x = Math.round(i*(row.length-1)/8)
    return { x, values: row[x]! }
  })
  return { points, levels: new Set(first).size, min: Math.min(...first), max: Math.max(...first) }
}
