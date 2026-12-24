import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon } from '../load.mjs'

describe('binary data', () => {
  test('Buffer in, Buffer out', () => {
    const out = addon.xorBuffer(Buffer.from([1, 2, 3]), 0xff)
    assert.ok(Buffer.isBuffer(out))
    assert.deepEqual([...out], [254, 253, 252])
    assert.deepEqual([...addon.xorBuffer(new Uint8Array([0]), 7)], [7])
    assert.throws(() => addon.xorBuffer('abc', 1), TypeError)
  })

  test('buffers are zero-copy views', () => {
    const buf = Buffer.alloc(4)
    addon.fillBuffer(buf, 9)
    assert.deepEqual([...buf], [9, 9, 9, 9])
    addon.fillBuffer(Buffer.alloc(0), 1)
    // A view of part of a buffer: only that part changes.
    const whole = Buffer.alloc(5)
    addon.fillBuffer(whole.subarray(1, 3), 7)
    assert.deepEqual([...whole], [0, 7, 7, 0, 0])
  })

  test('typed arrays and ArrayBuffers are changed in place', () => {
    // (On WebAssembly emnapi hands native code a copy in wasm memory;
    // napi-zig copies it back after the call.)
    const floats = new Float64Array([1, -2.5, 3])
    addon.negateInPlace(floats)
    assert.deepEqual([...floats], [-1, 2.5, -3])
    const backing = new Float64Array([1, 2, 3, 4])
    addon.negateInPlace(backing.subarray(1, 3))
    assert.deepEqual([...backing], [1, -2, -3, 4])
    const raw = new ArrayBuffer(4)
    addon.fillArrayBuffer(raw, 9, 2)
    assert.deepEqual([...new Uint8Array(raw)], [9, 9, 0, 0])
    addon.fillArrayBuffer(raw, 1)
    assert.deepEqual([...new Uint8Array(raw)], [1, 1, 1, 1])
  })

  test('SIMD loops handle every length', () => {
    for (const length of [0, 1, 15, 16, 17, 63, 64, 65, 1000, 64 * 1024 + 3]) {
      const buf = Buffer.alloc(length)
      let expected = 0
      for (let i = 0; i < length; i++) {
        buf[i] = (i * 31 + 7) & 0xff
        expected += buf[i]
      }
      assert.equal(addon.sumBytes(buf), expected, `length ${length}`)
    }
    assert.equal(addon.sumBytes(new Uint8Array([255, 255])), 510)
    assert.throws(() => addon.sumBytes([1, 2, 3]), { name: 'TypeError', message: /expected a Buffer or Uint8Array/ })
  })

  test('many pieces of a buffer in one call', () => {
    const buf = Buffer.from([1, 2, 3, 4, 5])
    assert.deepEqual([...addon.sumRanges(buf, new Uint32Array([0, 2, 1, 3, 5, 0]))], [3, 9, 0])
    assert.deepEqual([...addon.sumRanges(buf, new Uint32Array(0))], [])
    for (const range of [[4, 2], [6, 0], [1, 0xffffffff]]) {
      assert.throws(() => addon.sumRanges(buf, new Uint32Array(range)), /RangeOutOfBounds/)
    }
  })

  test('typed arrays', () => {
    assert.equal(addon.sumFloat64(new Float64Array([1.5, 2.5])), 4)
    assert.throws(() => addon.sumFloat64(new Float32Array(1)), { name: 'TypeError', message: /expected a Float64Array/ })
    const r = addon.range(4)
    assert.ok(r instanceof Uint32Array)
    assert.deepEqual([...r], [0, 1, 2, 3])
    assert.equal(addon.range(0).length, 0)
  })

  test('ArrayBuffer', () => {
    assert.equal(addon.arrayBufferLength(new ArrayBuffer(16)), 16)
    assert.throws(() => addon.arrayBufferLength(Buffer.alloc(1)), TypeError)
  })
})

describe('napi.TypedArrayAny (1.23)', () => {
  test('takes a typed array of any kind', () => {
    assert.equal(addon.describeTypedArray(new Uint8Array(3)), 'Uint8Array 3 3')
    assert.equal(addon.describeTypedArray(Buffer.alloc(2)), 'Uint8Array 2 2')
    assert.equal(addon.describeTypedArray(new Uint8ClampedArray(1)), 'Uint8ClampedArray 1 1')
    assert.equal(addon.describeTypedArray(new Float64Array(4).subarray(1)), 'Float64Array 3 24')
    assert.equal(addon.describeTypedArray(new BigInt64Array(2)), 'BigInt64Array 2 16')
    assert.throws(() => addon.describeTypedArray(new ArrayBuffer(4)), { name: 'TypeError', message: 'expected a typed array' })
    assert.throws(() => addon.describeTypedArray(new DataView(new ArrayBuffer(4))), TypeError)
    assert.throws(() => addon.describeTypedArray([1, 2]), TypeError)
  })

  test('slice(T) gives the elements of the right kind, in place', () => {
    const floats = new Float32Array([1, 2.5])
    addon.doubleInPlace(floats)
    assert.deepEqual([...floats], [2, 5])
    const ints = new Int32Array([3, -4])
    addon.doubleInPlace(ints)
    assert.deepEqual([...ints], [6, -8])
    assert.throws(() => addon.doubleInPlace(new Uint16Array(1)), { code: 'UnsupportedArray' })
  })

  test('Either<string, Uint8Array> without raw calls', () => {
    assert.equal(addon.byteLengthOf('héllo'), 6)
    assert.equal(addon.byteLengthOf(new Uint8Array(5)), 5)
    assert.equal(addon.byteLengthOf(Buffer.from('abc')), 3)
    assert.throws(() => addon.byteLengthOf(new Float32Array(1)), { name: 'TypeError', message: 'expected a string or a Uint8Array, got a Float32Array' })
    assert.throws(() => addon.byteLengthOf(1), { name: 'TypeError', message: 'expected a typed array' })
  })
})

describe('runtime CPU dispatch (1.23)', () => {
  const vectors = (n) => {
    // Small integers: every build sums them exactly, whatever its order.
    const a = new Float32Array(n)
    const b = new Float32Array(n)
    let expected = 0
    for (let i = 0; i < n; i++) {
      a[i] = (i % 13) - 6
      b[i] = (i % 7) - 3
      expected += a[i] * b[i]
    }
    return { a, b, expected }
  }

  test('dot() uses the fastest build this CPU runs', () => {
    const levels = addon.cpuLevels()
    assert.ok(levels.includes('baseline'))
    assert.equal(addon.cpuLevel(), levels.at(-1))
    for (const n of [0, 1, 3, 4, 7, 8, 31, 32, 33, 1000, 4099]) {
      const { a, b, expected } = vectors(n)
      assert.equal(addon.dot(a, b), expected, `length ${n}`)
    }
    assert.throws(() => addon.dot(new Float32Array(2), new Float32Array(3)), { code: 'LengthMismatch' })
  })

  test('each build gives the same results', () => {
    const { a, b, expected } = vectors(1027)
    for (const level of addon.cpuLevels()) assert.equal(addon.dotWith(level, a, b), expected, level)
    for (const level of ['baseline', 'x86_64_v3']) {
      if (!addon.cpuLevels().includes(level)) assert.throws(() => addon.dotWith(level, a, b), { code: 'Unsupported' })
    }
  })
})

describe('zero-copy buffers', () => {
  test('OwnedBuffer hands memory to JS', () => {
    const buf = addon.zeroCopyBuffer(1024, 7)
    assert.ok(Buffer.isBuffer(buf))
    assert.equal(buf.length, 1024)
    assert.ok(buf.every((byte) => byte === 7))
    buf[0] = 1
    assert.equal(buf[0], 1)
    assert.equal(addon.zeroCopyBuffer(0, 0).length, 0)
  })

  test('many external buffers can be created and collected', () => {
    for (let i = 0; i < 2000; i++) addon.zeroCopyBuffer(4096, i & 0xff)
  })
})
