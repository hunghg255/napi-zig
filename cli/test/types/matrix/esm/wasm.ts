// The wasm packages themselves, which only an app whose node_modules is
// flat (npm, Yarn) can import: every resolution mode.
import addon from '@acme/hello-zig-wasm32-wasi'
import { load } from '@acme/hello-zig-wasm32-wasi/load'
import wasm from '@acme/hello-zig-wasm32-wasi/wasm'
import { load as loadThreaded } from '@acme/hello-zig-wasm32-wasi-threads/load'

export const sum: number = addon.sum(2, 3)
export const loaded: Promise<string> = load({ wasm: new URL(wasm, import.meta.url) }).then((addon) => addon.greet('wasm'))
export const threaded: Promise<number> = loadThreaded({ reuseWorker: { size: 2 } }).then((addon) => addon.fib(10))
export type ThreadModule = typeof import('@acme/hello-zig-wasm32-wasi-threads/worker')
