// With Node.js's module resolution, a wasm package's "." is its CommonJS
// loader (the "node" condition): the addon, as its module.exports (1.17;
// before, TypeScript found no declarations).
import addon from '@acme/hello-zig-wasm32-wasi'
import threaded from '@acme/hello-zig-wasm32-wasi-threads'
// @ts-expect-error the CommonJS loader has no load()
import { load } from '@acme/hello-zig-wasm32-wasi'

export const sum: number = addon.sum(2, 3)
export const fib: Promise<number> = threaded.fib(10)
export const unused = load
