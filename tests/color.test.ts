import { expect, test } from 'vitest'
import { compareReadback, controlRow, nativeRow, summarize } from '../src/core/color/probe'

test('NV12 reads interleaved chroma at plane offsets, respecting subarray bounds', () => {
  const bytes = new Uint8Array([0,16,235,0,0,100,140]).subarray(1)
  expect(nativeRow('NV12', bytes, [{offset:0,stride:4},{offset:4,stride:4}], 2))
    .toEqual([[16,100,140],[235,100,140]])
})

test('I420P10 retains high bits and uses planar 4:2:0 chroma', () => {
  const bytes = new Uint8Array(new Uint16Array([64,940,512,513]).buffer)
  expect(nativeRow('I420P10', bytes, [0,4,6].map(offset => ({offset,stride:4})), 2))
    .toEqual([[64,512,513],[940,512,513]])
})

test('opaque frames are not treated as 8-bit input', () => {
  expect(nativeRow(null,new Uint8Array(),[],1)).toBeNull()
})

test('count distinct samples across the row, excluding repeated highlights', () => {
  const ramp = Array.from({length:1024}, (_,x) => [Math.min(x+64,940)])
  expect(summarize(ramp)).toMatchObject({levels:877,min:64,max:940})
  expect(summarize(ramp).points.at(-1)).toEqual({x:1023,values:[940]})
})

test('padded I420P10 uses separate strides and half-height chroma', () => {
  const bytes = new Uint8Array(44)
  const view = new DataView(bytes.buffer)
  for (const [offset, v] of [[16,65],[18,939],[28,500],[40,600]] as const)
    view.setUint16(offset,v,true)
  expect(nativeRow('I420P10',bytes,[{offset:0,stride:8},{offset:24,stride:4},{offset:32,stride:8}],2,2))
    .toEqual([[65,500,600],[939,500,600]])
})

test('control detects chroma swaps and a single lost bit', () => {
  const row = controlRow()
  expect(summarize(row).levels).toBe(877)
  const pixels = Float32Array.from(row.flatMap(p => [...p,1]))
  expect(compareReadback(row,pixels).exact).toBe(true)
  pixels.set([65,1023,0])
  expect(compareReadback(row,pixels)).toEqual({exact:false,differences:[1,1,1]})
})
