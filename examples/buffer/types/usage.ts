// Type-level test: this file must compile against the generated index.d.ts.
import * as addon from 'buffer-example'

export const buffer: Buffer = addon.xorBuffer(Buffer.from('abc'), 1)
export const floats: number = addon.sumFloat64(new Float64Array(2))
export const ints: Uint32Array = addon.range(3)
export const owned: Buffer = addon.zeroCopyBuffer(8, 0)
export const byteSum: number = addon.sumBytes(Buffer.alloc(4))
export const size: number = addon.arrayBufferLength(new ArrayBuffer(8))
addon.negateInPlace(new Float64Array(2))
addon.fillArrayBuffer(new ArrayBuffer(8), 1, null)
// napi.TypedArrayAny (1.23): any typed array.
export const described: string = addon.describeTypedArray(new Float32Array(1)) + addon.describeTypedArray(Buffer.alloc(1))
addon.doubleInPlace(new Int32Array(1))
export const either: number = addon.byteLengthOf('a') + addon.byteLengthOf(new Uint8Array(1))
// @ts-expect-error an ArrayBuffer is no typed array
addon.describeTypedArray(new ArrayBuffer(1))

// @ts-expect-error a string is not a Buffer
addon.xorBuffer('abc', 1)
// @ts-expect-error wrong typed array
addon.sumFloat64(new Float32Array(2))
