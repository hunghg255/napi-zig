// An ES module app ("type": "module"), every resolution mode (node10 with
// "module": "esnext"), every node_modules layout: the main package and its
// re-exports of the wasm packages (1.16), which an app can import whatever
// its package manager.
import addon from '@acme/hello-zig'
import single, { load as loadSingle, type Addon, type LoadOptions } from '@acme/hello-zig/wasm32-wasi'
import { load } from '@acme/hello-zig/wasm32-wasi-threads/load'
import type { LoadOptions as ThreadedOptions } from '@acme/hello-zig/wasm32-wasi-threads/load'
import wasm from '@acme/hello-zig/wasm32-wasi/wasm'
import threadsWasm from '@acme/hello-zig/wasm32-wasi-threads/wasm'

// The default export is the addon wherever it is loaded.
export const sum: number = addon.sum(2, 3)
export const greeting: string = addon.greet('types')
export const count: number = new addon.Counter(41).inc()
// @ts-expect-error the addon has no such function
addon.product(2, 3)

export const viaEntry: number = single.sum(1, 2)
const options: LoadOptions = { wasm: new URL(wasm, import.meta.url) }
export const again: Promise<Addon> = loadSingle(options)
// @ts-expect-error the single-threaded build starts no workers
loadSingle({ worker: './addon-thread.js' })

export async function threaded(): Promise<number> {
  const options: ThreadedOptions = { wasm: new URL(threadsWasm, import.meta.url), worker: './addon-thread.js', reuseWorker: 2 }
  const addon = await load(options)
  return addon.fib(10)
}

// What each thread runs: a module with no exports.
export type ThreadModule = typeof import('@acme/hello-zig/wasm32-wasi-threads/worker')
