// With Node.js's module resolution, a wasm package's "." is its CommonJS
// loader (the "node" condition) - for an import, through its ES module
// entry (1.18): the addon's exports by name, and the addon as the default
// export (1.17: only the default export, the loader's module.exports).
import addon, { sum } from '@acme/hello-zig-wasm32-wasi'
import threaded, { fib } from '@acme/hello-zig-wasm32-wasi-threads'
// @ts-expect-error the CommonJS loader has no load()
import { load } from '@acme/hello-zig-wasm32-wasi'

export const total: number = addon.sum(2, 3) + sum(1, 2)
export const fibs: Promise<number[]> = Promise.all([threaded.fib(10), fib(5)])
export const unused = load
