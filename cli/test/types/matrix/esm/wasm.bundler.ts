// With a bundler's module resolution, a wasm package's "." is its browser
// entry (the "import" condition): an instance made on import, and load().
import addon, { load, type Addon } from '@acme/hello-zig-wasm32-wasi'
import threaded, { load as loadThreaded } from '@acme/hello-zig-wasm32-wasi-threads'

export const sum: number = addon.sum(2, 3)
export const again: Promise<Addon> = load()
export const fib: Promise<number> = threaded.fib(10)
export const more: Promise<number> = loadThreaded({ memory: new WebAssembly.Memory({ initial: 1, maximum: 2, shared: true }) }).then((addon) => addon.fib(5))
