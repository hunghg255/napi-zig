import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, wasm } from '../load.mjs'

describe('constants', () => {
  test('are exported with their Zig names', () => {
    assert.equal(addon.VERSION, '0.1.0')
    assert.equal(addon.MAX_ITEMS, 1024)
  })

  test('napi_init adds exports a declaration cannot name (1.10)', () => {
    assert.equal(addon[Symbol.for('basic.initialized')], true)
    assert.equal('napi_init' in addon, false)
    assert.equal('napiInit' in addon, false)
  })
})

describe('numbers and booleans', () => {
  test('i32', () => {
    assert.equal(addon.sum(2, 3), 5)
    assert.equal(addon.sum(-2147483648, 2147483647), -1)
  })

  test('integer parameters reject non-integers and out-of-range values', () => {
    assert.throws(() => addon.sum('1', 2), { name: 'TypeError', message: /expected number, got string/ })
    assert.throws(() => addon.sum(1.5, 2), { name: 'TypeError', message: /expected an integer/ })
    assert.throws(() => addon.sum(2 ** 31, 0), { name: 'RangeError', message: /does not fit in i32/ })
    assert.throws(() => addon.sum(NaN, 0), TypeError)
    assert.throws(() => addon.sum(1), TypeError)
  })

  test('f64 slices', () => {
    assert.equal(addon.average([1, 2, 3, 4]), 2.5)
    assert.equal(addon.average([]), 0)
    assert.throws(() => addon.average('nope'), { name: 'TypeError', message: /expected an array/ })
    assert.throws(() => addon.average([1, 'x']), TypeError)
  })

  test('f32 refuses finite numbers beyond its range (#20)', () => {
    assert.equal(addon.toF32(0.1), Math.fround(0.1))
    const max = 3.4028234663852886e38
    assert.equal(addon.toF32(max), max)
    assert.equal(addon.toF32(-max), -max)
    // (Rounds to the largest f32, not to Infinity.)
    assert.equal(addon.toF32(3.4028235e38), max)
    assert.throws(() => addon.toF32(1e39), { name: 'RangeError', message: '1e39 does not fit in f32' })
    assert.throws(() => addon.toF32(-1e39), { name: 'RangeError', message: '-1e39 does not fit in f32' })
    assert.throws(() => addon.toF32(Number.MAX_VALUE), { name: 'RangeError', message: /does not fit in f32$/ })
    assert.equal(addon.toF32(Infinity), Infinity)
    assert.equal(addon.toF32(-Infinity), -Infinity)
    assert.ok(Number.isNaN(addon.toF32(NaN)))
    assert.equal(addon.toF32(1e-50), 0)
  })

  test('bool', () => {
    assert.equal(addon.negate(true), false)
    assert.throws(() => addon.negate(1), { name: 'TypeError', message: /expected boolean, got number/ })
  })

  test('u64 as number, accepting bigint input', () => {
    assert.equal(addon.addU64(2 ** 40, 1), 2 ** 40 + 1)
    assert.equal(addon.addU64(5n, 6), 11)
    assert.throws(() => addon.addU64(-1, 1), RangeError)
    assert.throws(() => addon.addU64(Number.MAX_SAFE_INTEGER, 1), { name: 'RangeError', message: /not a safe integer/ })
  })

  test('an integer that is not safe is a RangeError, a fraction a TypeError (#19)', () => {
    assert.equal(addon.halveI64(Number.MAX_SAFE_INTEGER - 1), (Number.MAX_SAFE_INTEGER - 1) / 2)
    assert.equal(addon.halveI64(-Number.MAX_SAFE_INTEGER + 1), (-Number.MAX_SAFE_INTEGER + 1) / 2)
    assert.equal(addon.halveI64(2n ** 53n), 2 ** 52)
    const unsafe = (n) => ({ name: 'RangeError', message: `${n} is not a safe integer; pass a bigint` })
    assert.throws(() => addon.halveI64(2 ** 53), unsafe('9007199254740992'))
    assert.throws(() => addon.halveI64(-(2 ** 53)), unsafe('-9007199254740992'))
    assert.throws(() => addon.halveI64(2 ** 60), unsafe(String(2 ** 60)))
    assert.throws(() => addon.addU64(2 ** 53, 0), unsafe('9007199254740992'))
    assert.throws(() => addon.halveI64(1.5), { name: 'TypeError', message: 'expected an integer, got 1.5' })
    assert.throws(() => addon.halveI64(Infinity), TypeError)
    assert.throws(() => addon.halveI64(NaN), TypeError)
    // Out of range of the type itself.
    assert.throws(() => addon.halveI64(2 ** 64), { name: 'RangeError', message: /does not fit in i64$/ })
    assert.throws(() => addon.addU64(-(2 ** 53), 0), { name: 'RangeError', message: '-9007199254740992 does not fit in u64' })
    assert.throws(() => addon.sum(2 ** 53, 0), { name: 'RangeError', message: '9007199254740992 does not fit in i32' })
    assert.throws(() => addon.sum(-(2 ** 53), 0), { name: 'RangeError', message: '-9007199254740992 does not fit in i32' })
    assert.throws(() => addon.sum(1.5, 0), { name: 'TypeError', message: 'expected an integer, got 1.5' })
  })

  test('u128 and BigInt wrappers map to bigint', () => {
    assert.equal(addon.factorial(5), 120n)
    assert.equal(addon.factorial(30), 265252859812191058636308480000000n)
    assert.equal(addon.bigTimesTwo(-(2n ** 40n)), -(2n ** 41n))
    assert.throws(() => addon.bigTimesTwo(2n ** 70n), RangeError)
    assert.equal(addon.negateI128(-(2n ** 127n) + 1n), 2n ** 127n - 1n)
    assert.equal(addon.negateI128(-5n), 5n)
    assert.equal(addon.halveU128(2n ** 128n - 1n), 2n ** 127n - 1n)
    // Too wide for 128 bits: a RangeError on every runtime (Deno used to
    // read only the low words, so 2n ** 130n became 0n).
    for (const wide of [2n ** 128n, 2n ** 130n, 2n ** 200n + 7n, -(2n ** 130n)]) {
      assert.throws(() => addon.halveU128(wide), { name: 'RangeError', message: /does not fit in u128/ })
      assert.throws(() => addon.negateI128(wide), { name: 'RangeError', message: /does not fit in i128/ })
    }
    assert.throws(() => addon.negateI128(2n ** 127n), RangeError)
    assert.throws(() => addon.halveU128(-1n), RangeError)
    // Node-API's own message for the failed call (1.12.1: was "Node-API call
    // failed"). emnapi answers napi_number_expected here, and WebAssembly
    // reports the status with Node.js's text for it.
    const notBigint = wasm ? /^A number was expected \(napi_number_expected\)$/ : /^A bigint was expected$/
    assert.throws(() => addon.bigTimesTwo(1), { name: 'TypeError', message: notBigint })
  })
})

describe('strings', () => {
  test('allocator-backed results', () => {
    assert.equal(addon.greet('Zig'), 'Hello, Zig!')
    assert.equal(addon.greet('thế giới 🌏'), 'Hello, thế giới 🌏!')
  })

  test('utf-8 byte length', () => {
    assert.equal(addon.byteLength('héllo'), 6)
    assert.equal(addon.byteLength(''), 0)
    assert.equal(addon.byteLength('x'.repeat(100_000)), 100_000)
  })

  test('a 0-terminated string refuses an embedded NUL (#21)', () => {
    const nul = { name: 'TypeError', message: 'string contains a NUL character' }
    // `[]const u8` keeps the whole string.
    assert.equal(addon.byteLength('a\0b'), 3)
    assert.equal(addon.byteLength('\0'), 1)
    assert.equal(addon.byteLength('x'.repeat(1000) + '\0y'), 1002)
    // `[:0]const u8` would be cut at the NUL by whoever reads it as C.
    assert.equal(addon.cLength('ab'), 2)
    assert.equal(addon.cLength(''), 0)
    assert.equal(addon.cLength('é'.repeat(500)), 1000)
    assert.throws(() => addon.cLength('a\0b'), nul)
    assert.throws(() => addon.cLength('\0'), nul)
    assert.throws(() => addon.cLength('ab\0'), nul)
    assert.throws(() => addon.cLength('x'.repeat(1000) + '\0y'), nul)
    assert.throws(() => addon.makeObject('a\0b', 1), nul)
  })

  // Strings just over the 255 bytes read in one call: Node-API writes
  // whole characters only, so a multi-byte character that does not fit
  // leaves the buffer a few bytes short of full.
  test('multi-byte strings around the short-string buffer', () => {
    for (const unit of ['é', '你', '🌳', 'aé你🌳']) {
      for (let n = 60; n <= 140; n++) {
        const text = unit.repeat(n)
        assert.equal(addon.byteLength(text), new TextEncoder().encode(text).length, `${JSON.stringify(unit)} x ${n}`)
      }
    }
    const mixed = 'aé你🌳'.repeat(512)
    assert.equal(addon.greet(mixed), `Hello, ${mixed}!`)
  })

  test('functions made at run time', () => {
    const add = addon.makeAdder()
    assert.equal(add.name, 'sum')
    assert.equal(add(2, 3), 5)
    // Converted like an export: the same type checks and errors.
    assert.throws(() => add('2', 3), TypeError)
    assert.notEqual(addon.makeAdder(), add)
  })

  test('slices of strings', () => {
    assert.deepEqual(addon.splitWords('a bb  ccc'), ['a', 'bb', 'ccc'])
    assert.deepEqual(addon.splitWords(''), [])
  })
})

describe('optionals', () => {
  test('null, undefined and missing arguments are null', () => {
    assert.equal(addon.orDefault(1, 2), 1)
    assert.equal(addon.orDefault(null, 2), 2)
    assert.equal(addon.orDefault(undefined, 2), 2)
    assert.equal(addon.orDefault(), -1)
  })

  test('null results', () => {
    assert.equal(addon.findIndex([5, 6, 7], 7), 2)
    assert.equal(addon.findIndex([5, 6, 7], 8), null)
  })
})

describe('structs, enums, unions, tuples', () => {
  test('structs are objects', () => {
    assert.deepEqual(addon.midpoint({ x: 0, y: 0 }, { x: 2, y: 4 }), { x: 1, y: 2, label: null })
    assert.deepEqual(addon.midpoint({ x: 0, y: 0, label: 'a' }, { x: 2, y: 4 }), { x: 1, y: 2, label: 'a' })
    assert.throws(() => addon.midpoint({ x: 0 }, { x: 1, y: 1 }), { name: 'TypeError', message: /missing property 'y' \(Point\)/ })
    assert.throws(() => addon.midpoint(1, 2), { name: 'TypeError', message: /expected an object \(Point\)/ })
  })

  test('nested structs use camelCase keys and field defaults', () => {
    const rect = { topLeft: { x: 0, y: 0 }, bottomRight: { x: 3, y: 2 } }
    assert.equal(addon.rectArea(rect), 6)
    assert.deepEqual(addon.describeRect(rect), {
      topLeft: { x: 0, y: 0, label: null },
      bottomRight: { x: 3, y: 2, label: null },
      fillColor: 'red',
    })
    assert.equal(addon.describeRect({ ...rect, fillColor: 'blue' }).fillColor, 'blue')
  })

  test('enums are strings', () => {
    assert.equal(addon.nextColor('red'), 'green')
    assert.equal(addon.nextColor('blue'), 'red')
    assert.throws(() => addon.nextColor('pink'), { name: 'TypeError', message: /invalid value 'pink' for enum Color/ })
    assert.throws(() => addon.nextColor(0), { name: 'TypeError', message: /expected string, got number/ })
  })

  test('unnamed values of a non-exhaustive enum are numbers', () => {
    assert.equal(addon.levelOf(0), 'low')
    assert.equal(addon.levelOf(1), 'high')
    assert.equal(addon.levelOf(7), 7)
    assert.equal(addon.levelOf(255), 255)
    assert.equal(addon.levelNumber('high'), 1)
    assert.equal(addon.levelNumber(9), 9)
    assert.equal(addon.levelNumber(1), 1)
    assert.throws(() => addon.levelNumber('mid'), { name: 'TypeError', message: /invalid value 'mid' for enum Level/ })
    assert.throws(() => addon.levelNumber(256), RangeError)
    assert.throws(() => addon.levelNumber(1.5), TypeError)
    assert.throws(() => addon.levelNumber(true), { name: 'TypeError', message: /expected string or number, got boolean/ })
  })

  test('tagged unions are { type, value }', () => {
    assert.equal(addon.shapeArea({ type: 'square', value: 3 }), 9)
    assert.equal(addon.shapeArea({ type: 'empty' }), 0)
    assert.deepEqual(addon.unitSquare(), { type: 'square', value: 1 })
    assert.throws(() => addon.shapeArea({ type: 'hexagon' }), TypeError)
  })

  test('napi_union: a custom tag and flattened payload fields', () => {
    const click = { kind: 'click', x: 1, y: 2, button: 'left' }
    assert.deepEqual(addon.echoEvent(click), click)
    assert.deepEqual(addon.echoEvent({ kind: 'click', x: 3, y: 4 }), { kind: 'click', x: 3, y: 4, button: null })
    assert.deepEqual(addon.echoEvent({ kind: 'key', code: 'KeyA' }), { kind: 'key', code: 'KeyA', repeat: false })
    assert.deepEqual(addon.echoEvent({ kind: 'close' }), { kind: 'close' })
    assert.equal(Object.getPrototypeOf(addon.echoEvent({ kind: 'close' })), Object.prototype)
    assert.equal(addon.describeEvent({ kind: 'key', code: 'Enter', repeat: true }), 'key Enter (repeat)')
    assert.equal(addon.describeEvent({ kind: 'click', x: -1, y: 0, extra: true }), 'click -1,0 -')
    // The payload type is anonymous: errors name the union and the variant.
    assert.throws(() => addon.echoEvent({ kind: 'click', x: 1 }), { name: 'TypeError', message: /missing property 'y' \(Event\.click\)/ })
    assert.throws(() => addon.echoEvent({ kind: 'scroll' }), { name: 'TypeError', message: /invalid kind 'scroll' for union Event/ })
    assert.throws(() => addon.echoEvent({ type: 'close' }), { name: 'TypeError', message: /missing property 'kind' \(Event\)/ })
    assert.throws(() => addon.echoEvent({ kind: 1 }), { name: 'TypeError', message: /expected string, got number/ })
    assert.throws(() => addon.echoEvent('close'), { name: 'TypeError', message: /expected an object \(Event\)/ })
  })

  test('napi_union: a custom tag with the payload under value', () => {
    assert.deepEqual(addon.shout({ op: 'say', value: 'hi' }), { op: 'say', value: 'HI' })
    assert.deepEqual(addon.shout({ op: 'stop' }), { op: 'stop' })
    assert.throws(() => addon.shout({ type: 'stop' }), { name: 'TypeError', message: /missing property 'op' \(Command\)/ })
  })

  test('napi_members renames plain object fields and sets their attributes', () => {
    const account = addon.openAccount(7, 'ada')
    assert.deepEqual(Object.keys(account), ['id', 'name'])
    assert.equal(account.pinHash, (7 * 2654435761) % 2 ** 32)
    const id = Object.getOwnPropertyDescriptor(account, 'id')
    assert.deepEqual(id, { value: 7, writable: false, enumerable: true, configurable: false })
    assert.deepEqual(Object.getOwnPropertyDescriptor(account, 'pinHash'), { value: account.pinHash, writable: true, enumerable: false, configurable: true })
    assert.deepEqual(Object.getOwnPropertyDescriptor(account, 'name'), { value: 'ada', writable: true, enumerable: true, configurable: true })
    assert.throws(() => {
      'use strict'
      account.id = 8
    }, TypeError)
    // Input reads the same keys; attributes do not matter there.
    assert.equal(addon.accountLabel(account), `#7 ada (${account.pinHash})`)
    assert.equal(addon.accountLabel({ id: 1, name: 'bob' }), '#1 bob (0)')
    assert.throws(() => addon.accountLabel({ id: 1, displayName: 'bob' }), { name: 'TypeError', message: /missing property 'name' \(Account\)/ })
  })

  test('tuples and fixed-size arrays', () => {
    assert.deepEqual(addon.minMax([3, -1, 2]), [-1, 3])
    assert.equal(addon.dot([1, 2, 3], [4, 5, 6]), 32)
    assert.throws(() => addon.dot([1, 2], [4, 5, 6]), { name: 'TypeError', message: /length 3, got length 2/ })
  })

  test('the length of a tuple or fixed-size array is checked (#18)', () => {
    assert.deepEqual(addon.swapPair([1, 'a']), ['a', 1])
    const wrongLength = (expected, got) => ({ name: 'TypeError', message: `expected an array of length ${expected}, got length ${got}` })
    // Too short: no longer an unrelated error about an `undefined` element.
    assert.throws(() => addon.swapPair([1]), wrongLength(2, 1))
    assert.throws(() => addon.swapPair([]), wrongLength(2, 0))
    // Too long: extra elements are no longer ignored.
    assert.throws(() => addon.swapPair([1, 'a', 'extra']), wrongLength(2, 3))
    assert.throws(() => addon.dot([1, 2, 3, 4], [4, 5, 6]), wrongLength(3, 4))
    assert.throws(() => addon.dot([1, 2, 3], []), wrongLength(3, 0))
    assert.throws(() => addon.swapPair('ab'), { name: 'TypeError', message: 'expected an array of length 2' })
    // Nested, with the path.
    const point = { x: 0, y: 0 }
    assert.throws(() => addon.drawingSize({ span: [1] }), { name: 'TypeError', message: 'span: expected an array of length 2, got length 1' })
    assert.throws(() => addon.drawingSize({ span: [1, point, 2] }), { name: 'TypeError', message: 'span: expected an array of length 2, got length 3' })
    assert.throws(() => addon.drawingSize({ weights: new Map([['a', [1, 2, 3]]]) }), { name: 'TypeError', message: 'weights["a"]: expected an array of length 2, got length 3' })
  })
})

describe('numeric enums (1.23)', () => {
  test('are exported as objects of numbers', () => {
    assert.deepEqual({ ...addon.Filter }, { Nearest: 0, Triangle: 1, Lanczos3: 4 })
    assert.deepEqual(Object.keys(addon.Filter), ['Nearest', 'Triangle', 'Lanczos3'])
    // Read-only, like a TypeScript enum's members.
    assert.equal(Object.getOwnPropertyDescriptor(addon.Filter, 'Nearest').writable, false)
    assert.equal('Status' in addon, true)
  })

  test('cross as their numbers', () => {
    assert.equal(addon.filterName(addon.Filter.Lanczos3), 'Lanczos3')
    assert.equal(addon.filterName(1), 'Triangle')
    assert.equal(addon.sharperFilter(addon.Filter.Nearest), addon.Filter.Triangle)
    assert.equal(addon.sharperFilter(), 4)
    assert.equal(addon.sharperFilter(null), 4)
    assert.equal(addon.resizeFilter({ width: 1, filter: 4 }), 4)
    assert.equal(addon.resizeFilter({ width: 1 }), 0)
  })

  test('a number that names no value is an InvalidArg error, worded as napi-rs', () => {
    assert.throws(() => addon.filterName(2), { name: 'Error', code: 'InvalidArg', message: 'value `2` does not match any variant of enum `Filter`' })
    assert.throws(() => addon.filterName(1.5), { code: 'InvalidArg', message: 'value `1.5` does not match any variant of enum `Filter`' })
    assert.throws(() => addon.filterName(-1), { code: 'InvalidArg', message: 'value `-1` does not match any variant of enum `Filter`' })
    assert.throws(() => addon.filterName(NaN), { code: 'InvalidArg', message: 'value `NaN` does not match any variant of enum `Filter`' })
    assert.throws(() => addon.resizeFilter({ width: 1, filter: 3 }), { code: 'InvalidArg', message: 'value `3` does not match any variant of enum `Filter`' })
    // Not a number at all: a TypeError, as for any number.
    assert.throws(() => addon.filterName('Nearest'), { name: 'TypeError', message: 'expected number, got string' })
  })

  test('a non-exhaustive one takes any integer of its tag type', () => {
    assert.equal(addon.statusCode(addon.Status.not_found), -2)
    assert.equal(addon.statusCode(7), 7)
    assert.throws(() => addon.statusCode(40000), { code: 'InvalidArg', message: 'value `40000` does not match any variant of enum `Status`' })
    assert.throws(() => addon.statusCode(0.5), { code: 'InvalidArg' })
  })
})

describe('names', () => {
  test('leading underscores survive the camelCase mapping (1.23)', () => {
    assert.equal(addon.__napiBindingTarget(), 'native')
    assert.equal('_NapiBindingTarget' in addon, false)
  })
})

describe('errors', () => {
  test('Zig errors become JS errors with a code', () => {
    assert.equal(addon.divide(6, 3), 2)
    assert.throws(() => addon.divide(1, 0), (err) => {
      assert.ok(err instanceof Error)
      assert.equal(err.message, 'DivisionByZero')
      assert.equal(err.code, 'DivisionByZero')
      return true
    })
    assert.throws(() => addon.greet(''), { code: 'EmptyName' })
  })

  test('env.throw gives custom messages and error classes', () => {
    assert.equal(addon.checkedSqrt(9), 3)
    assert.throws(() => addon.checkedSqrt(-4), { name: 'RangeError', message: 'cannot take the square root of -4' })
  })
})

describe('raw values and callbacks', () => {
  test('napi.Value passes anything through', () => {
    assert.equal(addon.typeName(1), 'number')
    assert.equal(addon.typeName(null), 'null')
    assert.equal(addon.typeName(() => {}), 'function')
    const marker = Symbol('m')
    assert.deepEqual(addon.makeObject('key', marker), { key: marker, answer: 42 })
  })

  test('napi.Typed: values converted as usual, with a custom TypeScript type', () => {
    assert.equal(addon.describeValue('hi'), 'string hi')
    assert.equal(addon.describeValue(2.5), 'number 2.5')
    assert.equal(addon.describeValue(true), 'true')
    assert.equal(addon.describeValue(null), 'null')
    assert.deepEqual(addon.singleton('k', 3), { k: 3 })
    assert.equal(addon.hexColor(255, 0, 16), '#ff0010')
    assert.equal(addon.colorOf('green'), 'green')
    assert.equal(addon.colorOf('transparent'), null)
    assert.throws(() => addon.colorOf(5), TypeError)
    assert.throws(() => addon.colorOf('pink'), { code: 'UnknownColor' })
  })

  test('typed JS callbacks', () => {
    assert.deepEqual(addon.mapInts([1, 2, 3], (v, i) => v * 10 + i), [10, 21, 32])
    assert.equal(addon.callWithGreeting((s) => s.toUpperCase()), 'HELLO FROM ZIG')
    assert.throws(() => addon.mapInts([1], 'nope'), { name: 'TypeError', message: /expected a function/ })
    // Return types that allocate (callAlloc) and that do not (call).
    const many = Object.fromEntries(Array.from({ length: 40 }, (_, i) => [`k${i}`, i]))
    assert.equal(addon.sumScores(() => many), 780)
    assert.equal(addon.sumScores(() => ({})), 0)
    assert.equal(addon.bigFromCallback(() => 2n ** 60n), 2n ** 60n)
  })

  test('optional callbacks and arrays of them (#17)', () => {
    assert.equal(addon.applyOr(1, (x) => x + 1), 2)
    assert.equal(addon.applyOr(1, null), 1)
    assert.equal(addon.applyOr(1), 1)
    assert.equal(addon.applyAll(1, [(x) => x * 2, null, (x) => x + 1]), 3)
  })

  test('failed Node-API calls report the host\'s message', () => {
    assert.equal(addon.arrayLength([1, 2, 3]), 3)
    const notArray = wasm ? /^An array was expected \(napi_array_expected\)$/ : /^An array was expected$/
    assert.throws(() => addon.arrayLength({}), { name: 'TypeError', message: notArray })
    assert.throws(() => addon.arrayLength(5), { name: 'TypeError', message: notArray })
  })

  test('exceptions thrown by callbacks propagate unchanged', () => {
    const boom = new Error('boom')
    assert.throws(() => addon.mapInts([1], () => { throw boom }), (err) => err === boom)
  })

  test('callback results are type-checked', () => {
    assert.throws(() => addon.mapInts([1], () => 'x'), TypeError)
  })
})
