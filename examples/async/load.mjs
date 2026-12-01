// Locates the built addon: the path handed over by the repository's test
// runner, or the output of a standalone `zig build` in this directory.
import assert from 'node:assert/strict'
import { createRequire } from 'node:module'
import { fileURLToPath } from 'node:url'
import v8 from 'node:v8'
import vm from 'node:vm'

export const addonPath = process.env.NAPI_ZIG_ADDON ?? fileURLToPath(new URL('./zig-out/async.node', import.meta.url))
export const dtsPath = process.env.NAPI_ZIG_DTS ?? fileURLToPath(new URL('./zig-out/index.d.ts', import.meta.url))

// A WebAssembly build (the repository also runs this suite against
// wasm32-wasi and wasm32-wasi-threads builds) is loaded through emnapi, by
// the loader of the wasm examples (NAPI_ZIG_WASM_LOADER: a path relative
// to this file, or absolute).
export const wasm = addonPath.endsWith('.wasm')
const require = createRequire(import.meta.url)
export const wasmLoaderPath = wasm ? require.resolve(process.env.NAPI_ZIG_WASM_LOADER ?? '../wasm/load.cjs') : null
export const addon = wasm ? require(wasmLoaderPath)(addonPath) : require(addonPath)

// The JS runtime the tests run in (the suites also run under Bun and Deno).
export const runtime = globalThis.Bun ? 'bun' : globalThis.Deno ? 'deno' : 'node'

// A full garbage collection, for tests of finalizers and weak references.
export const gc = runtime === 'bun'
  ? () => globalThis.Bun.gc(true)
  : (v8.setFlagsFromString('--expose-gc'), vm.runInNewContext('gc'))

const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

// Waits until `condition()` holds, polling, and fails with `what` if it
// does not within `timeoutMs` - a bound far beyond what it should take.
// Tests wait for the state they need (a counter or flag the addon reports)
// rather than sleeping for a fixed time, which a slow machine can outlast.
export async function eventually(condition, what = 'the condition', timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`gave up after ${timeoutMs} ms waiting for ${what}`)
    await pause(1)
  }
}

// Collects garbage until `condition()` holds: for at least `rounds` rounds
// and, with `timeoutMs`, until that much time has passed. Returns whether
// it holds. (Finalizers run from the event loop, after a collection.)
export async function collectUntil(condition, { rounds = 40, timeoutMs = 0 } = {}) {
  const deadline = Date.now() + timeoutMs
  for (let round = 0; !condition() && (round < rounds || Date.now() < deadline); round++) {
    gc()
    await pause(1)
  }
  return condition()
}

// napi-zig's live allocations once earlier tests' garbage is collected:
// the count has stayed the same over a few collections.
export async function quiet() {
  let last = -1
  for (let same = 0, round = 0; same < 5 && round < 500; round++) {
    gc()
    await pause(1)
    const now = addon.liveAllocations()
    same = now === last ? same + 1 : 0
    last = now
  }
  return last
}

// Collects garbage until napi-zig's allocator is back to `before`. Bun
// runs every file of a suite in one process, where other files' objects
// may still be finalized meanwhile: there the count may only fall.
export async function assertReleased(before) {
  const settled = () => runtime === 'bun' ? addon.liveAllocations() <= before : addon.liveAllocations() === before
  assert.ok(await collectUntil(settled, { timeoutMs: 10_000 }), `live allocations: ${addon.liveAllocations()}, before: ${before}`)
}
