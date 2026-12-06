// The loader reads the bounds of the shared memory from the module itself
// (its import of env.memory), so they need not be repeated anywhere.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { addonPath as wasmPath } from '../load.mjs'
import { wasmMemoryImport } from '../../../cli/lib/wasm-memory.mjs'

const require = createRequire(import.meta.url)

let load = null
try {
  require.resolve('@emnapi/core')
  require.resolve('@emnapi/wasi-threads')
  load = require('../load.cjs')
} catch {
  // emnapi is an optional dev dependency: `npm install` at the repository root.
}

test('the bounds of the imported memory, read from the module', () => {
  // addAddon's defaults: 32 MiB initial, 1 GiB maximum, in 64 KiB pages.
  assert.deepEqual(wasmMemoryImport(readFileSync(wasmPath)), {
    initial: 512,
    maximum: 16384,
    shared: true,
    memory64: false,
    pageSize: 65536,
  })
})

// (Bun transpiles modules as it loads them: there a function's text is not
// its source.)
test('the reference loader carries the same parser as the generated ones', { skip: globalThis.Bun && 'Bun reformats function sources' }, () => {
  const loader = readFileSync(new URL('../load.cjs', import.meta.url), 'utf8')
  assert.ok(loader.includes(String(wasmMemoryImport)), 'examples/wasm-threads/load.cjs: copy cli/lib/wasm-memory.mjs over')
})

test('explicit bounds override the module\'s', { skip: !load && 'emnapi is not installed (npm install at the repository root)' }, () => {
  process.removeAllListeners('warning') // node:wasi is flagged experimental
  // A smaller maximum is still compatible with the import...
  assert.equal(load(wasmPath, { maxMemory: 512 << 20 }).sum(2, 3), 5)
  // ...a smaller initial size is not: what the loader had to get right.
  assert.throws(() => load(wasmPath, { initialMemory: 16 << 20 }), WebAssembly.LinkError)
})

test('freed memory serves other sizes', { skip: !load && 'emnapi is not installed (npm install at the repository root)' }, () => {
  process.removeAllListeners('warning')
  // A free 16 MiB block is cut into 1 MiB ones: the memory does not grow.
  assert.equal(load(wasmPath).heapSplitGrowth(), 0)
  // At the maximum, freed 1 MiB blocks are put back together for 16 MiB.
  assert.equal(load(wasmPath, { maxMemory: 96 << 20 }).heapRefill(1024, 16384), true)
})
