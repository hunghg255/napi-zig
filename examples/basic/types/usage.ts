// Type-level test: this file must compile against the generated index.d.ts.
// `test/types.test.mjs` runs the TypeScript compiler over it.
import * as addon from 'basic'
import type { Account, Color, Command, Drawing, Event, Point, Rect, Shape } from 'basic'

export const version: string = addon.VERSION
export const total: number = addon.sum(1, 2)
// A 64-bit integer parameter takes a bigint too (#23); the result is a number.
export const wide: number = addon.addU64(2n ** 40n, 1) + addon.halveI64(-(2n ** 60n)) + addon.halveI64(7)
// @ts-expect-error a 32-bit integer parameter takes no bigint
addon.sum(1n, 2)
export const big: bigint = addon.factorial(20)
export const greeting: string = addon.greet('zig')
export const words: string[] = addon.splitWords('a b')
export const maybeIndex: number | null = addon.findIndex([1, 2], 2)
export const fallback: number = addon.orDefault()
export const withNull: number = addon.orDefault(null, 3)

const point: Point = { x: 1, y: 2 }
const labelled: Point = addon.midpoint(point, { x: 3, y: 4, label: 'b' })
const rect: Rect = { topLeft: point, bottomRight: labelled }
export const area: number = addon.rectArea({ ...rect, fillColor: 'green' })
export const color: Color = addon.nextColor('red')
// Numeric enums (1.23): a value of the enum, or its number.
export const filter: addon.Filter = addon.sharperFilter(addon.Filter.Nearest)
export const filterName: string = addon.filterName(addon.Filter.Lanczos3) + addon.resizeFilter({ width: 1, filter: addon.Filter.Triangle })
// @ts-expect-error a numeric enum takes no string
addon.filterName('Nearest')
export const status: number = addon.statusCode(addon.Status.not_found)
export const target: string = addon.__napiBindingTarget()
export const shape: Shape = addon.unitSquare()
export const shapeArea: number = addon.shapeArea({ type: 'circle', value: 2 }) + addon.shapeArea({ type: 'empty' })
// Nested input (1.13: errors name the failing path).
export const drawingSize: number = addon.drawingSize({
  lines: [{ at: { x: 0, y: 0 }, to: { x: 1, y: 1 } }],
  layers: { base: [{ x: 1, y: 2 }] },
  weights: new Map([['a', [1, 2]]]),
  span: [1, { x: 0, y: 0 }],
} satisfies Drawing)
// @ts-expect-error a line's points are objects
addon.drawingSize({ lines: [{ at: 1, to: 2 }] })
export const event: Event = addon.echoEvent({ kind: 'click', x: 1, y: 2 })
if (event.kind === 'key') {
  const code: string = event.code
  void code
}
export const closed: string = addon.describeEvent({ kind: 'close' })
export const command: Command = addon.shout({ op: 'say', value: 'hi' })
export const account: Account = addon.openAccount(1, 'ada')
export const accountName: string = account.name
export const label: string = addon.accountLabel({ id: 1, name: 'ada' })
export const [min, max]: [number, number] = addon.minMax([1, 2, 3])
export const dot: number = addon.dot([1, 2, 3], [4, 5, 6])
export const swapped: [string, number] = addon.swapPair([1, 'a'])
// @ts-expect-error a tuple has a fixed length
addon.swapPair([1, 'a', 'b'])

export const mapped: number[] = addon.mapInts([1, 2], (value: number, index: number) => value + index)
export const upper: string = addon.callWithGreeting((text) => text.toUpperCase())
export const added: number = addon.makeAdder()(2, 3)
// Optional function types and arrays of them (#17): `null` is the
// argument, not the callback's result.
export const applied: number = addon.applyOr(1, (x) => x + 1) + addon.applyOr(1, null) + addon.applyOr(1)
export const appliedAll: number = addon.applyAll(1, [(x) => x * 2, null, (x: number) => x + 1])
// @ts-expect-error a callback must return a number, not null
addon.applyOr(1, () => null)
export const level: addon.Level = addon.levelOf(addon.levelNumber(7))
export const levelName: 'low' | 'high' | number = addon.levelNumber('high')
export const anything: unknown = addon.makeObject('key', Symbol('value'))

export const later: Date = addon.addDays(new Date(), 1)
export const recordTotal: number = addon.sumRecord({ a: 1 })
export const lengths: Record<string, number> = addon.wordLengths(['a'])
export const inverted: Map<number, string> = addon.invertMap(new Map([['a', 1]]))
export const fibs: number[] = [...addon.fibonacci(5)]
export const wordsIter: IterableIterator<string> = addon.upperWords('a b')

// Mistakes the declarations must catch.
// @ts-expect-error wrong argument type
addon.sum('1', 2)
// @ts-expect-error missing argument
addon.sum(1)
// @ts-expect-error not a Color
addon.nextColor('pink')
// @ts-expect-error missing field
addon.midpoint({ x: 1 }, point)
// @ts-expect-error unknown union tag
addon.shapeArea({ type: 'hexagon' })
// @ts-expect-error flattened payload fields are checked per variant
addon.echoEvent({ kind: 'key', x: 1, y: 2 })
// @ts-expect-error the tag is `kind`, not `type`
addon.echoEvent({ type: 'close' })
// @ts-expect-error napi_members renames display_name to name
addon.accountLabel({ id: 1, displayName: 'ada' })
// @ts-expect-error fixed-size array of the wrong length
addon.dot([1, 2], [3, 4, 5])
// @ts-expect-error results are typed
export const wrong: string = addon.sum(1, 2)
// @ts-expect-error callback signature is checked
addon.mapInts([1], (value: string) => 1)
// @ts-expect-error Map key type is checked
addon.invertMap(new Map([[1, 1]]))

// Symbol, WeakRef, ExternalString
export const sym: symbol = addon.makeSymbol('x')
export const anonymous: symbol = addon.makeSymbol()
export const described: string | null = addon.symbolDescription(Symbol.iterator)
export const bumped: number = addon.bumpSymbolCounter({}, sym)
addon.observe({ name: 'x' })
export const observed: string | null = addon.observedName()
export const latin1: string = addon.latin1String(3, 65)
export const utf16: string = addon.utf16String('ab', 2)
// @ts-expect-error a string is not a symbol
addon.symbolDescription('x')
// @ts-expect-error a weak reference needs an object
addon.observe(1)

// napi.Typed: custom TypeScript types for raw values and conversions
export const describedValues: string = addon.describeValue(1) + addon.describeValue('a') + addon.describeValue(null)
export const value: addon.Describable = true
export const record: Record<string, number> = addon.singleton('k', 1)
export const hex: `#${string}` = addon.hexColor(1, 2, 3)
export const named: addon.Color | null = addon.colorOf('transparent')
// @ts-expect-error objects are not Describable
addon.describeValue({})
// @ts-expect-error not a color name
addon.colorOf('pink')
// @ts-expect-error the result is a `#...` string
export const notHex: `rgb(${string})` = addon.hexColor(1, 2, 3)

// How the addon was bound to its host
export const binding: 'import' | 'delay_load' | 'dynamic' = addon.hostBinding()
export const source: string = addon.hostSource()
// @ts-expect-error not a binding mode
export const noBinding: 'static' = addon.hostBinding()

// napi.External: opaque handles, branded by their type (1.8).
const cursor = addon.cursorOpen('abc')
export const nextChar: string | null = addon.cursorNext(cursor)
export const tallied: number = addon.tallyAdd(addon.tallyNew(), 1)
// @ts-expect-error a Tally is not a Cursor
addon.cursorNext(addon.tallyNew())
// @ts-expect-error nor is a plain object
addon.cursorNext({})
// Namespaces (napi_namespace, 1.9).
export const geoArea: number = addon.geometry.circleArea(1) + addon.geometry.area_v2(1, 2) + addon.geometry.UNIT
export const mid: addon.geometry.Pos = addon.geometry.midpoint({ x: 0, y: 0 }, { x: 1, y: 1 })
export const ruler: addon.geometry.Ruler = addon.geometry.shapes.unitRuler()
export const fits: boolean = new addon.geometry.Ruler(1).fits(mid)
export const versionText: string = addon.version()
export const major: number = addon.version.major
// @ts-expect-error the namespace has no such member
addon.geometry.areaV2(1, 2)
