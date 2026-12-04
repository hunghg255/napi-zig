import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { dtsPath } from '../load.mjs'
import { typecheck } from '../../../tests/typecheck.mjs'

test('index.d.ts is generated with names and docs from the source', () => {
  const dts = readFileSync(dtsPath, 'utf8')
  assert.match(dts, /\/\*\* Adds two 32-bit integers\. \*\/\nexport declare function sum\(a: number, b: number\): number/)
  assert.match(dts, /export declare function greet\(name: string\): string/, 'injected parameters are not part of the signature')
  assert.match(dts, /export type Color = 'red' \| 'green' \| 'blue'/)
  assert.match(dts, /export type Level = 'low' \| 'high' \| number\n/)
  assert.match(dts, /export declare function levelOf\(n: number\): Level/)
  // Numeric enums (1.23).
  assert.match(dts, /\/\*\*\n \* Resize filters: [^]*?\*\/\nexport declare enum Filter \{\n {2}\/\*\* The fastest\. \*\/\n {2}Nearest = 0,\n {2}Triangle = 1,\n {2}Lanczos3 = 4\n\}\n/)
  assert.match(dts, /export declare function filterName\(filter: Filter\): string\n/)
  assert.match(dts, /export declare function sharperFilter\(filter\?: Filter \| null\): Filter\n/)
  assert.match(dts, /export interface ResizeOptions \{\n {2}width: number\n {2}filter\?: Filter \| null\n\}/)
  assert.match(dts, /export declare enum Status \{\n {2}ok = 0,\n {2}not_found = -2\n\}\n/)
  assert.match(dts, /export declare function __napiBindingTarget\(\): string\n/)
  assert.match(dts, /export interface Rect \{\n {2}topLeft: Point\n {2}bottomRight: Point\n {2}fillColor\?: Color\n\}/)
  assert.match(dts, /export type Event = \{ kind: 'click'; x: number; y: number; button\?: string \| null \} \| \{ kind: 'key'; code: string; repeat\?: boolean \} \| \{ kind: 'close' \}\n/)
  assert.match(dts, /export type Command = \{ op: 'say'; value: string \} \| \{ op: 'stop' \}\n/)
  assert.match(dts, /export interface Account \{\n {2}readonly id: number\n {2}name: string\n {2}pinHash\?: number\n\}/)
  assert.match(dts, /export declare function fibonacci\(count: number\): IterableIterator<number>/)
  assert.match(dts, /export type Describable = string \| number \| boolean \| null\n/)
  assert.match(dts, /export declare function describeValue\(value: Describable\): string/)
  // A 64-bit integer parameter also takes a bigint; its result is a number (#23).
  assert.match(dts, /export declare function addU64\(a: number \| bigint, b: number \| bigint\): number\n/)
  assert.match(dts, /export declare function halveI64\(value: number \| bigint\): number\n/)
  // A function type in a union or an array is parenthesized (#17).
  assert.match(dts, /export declare function applyOr\(value: number, f\?: \(\(arg0: number\) => number\) \| null\): number/)
  assert.match(dts, /export declare function applyAll\(value: number, fs: Array<\(\(arg0: number\) => number\) \| null>\): number/)
  assert.match(dts, /export declare function hexColor\(r: number, g: number, b: number\): `#\$\{string\}`/)
})

test('index.d.ts type-checks real usage', async (t) => {
  const usage = fileURLToPath(new URL('../types/usage.ts', import.meta.url))
  const diagnostics = await typecheck(usage, 'basic', dtsPath)
  if (diagnostics === null) return t.skip('typescript is not installed (npm install at the repository root)')
  assert.deepEqual(diagnostics, [])
})
