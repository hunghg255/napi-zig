// A CommonJS app requiring the wasm packages (flat node_modules only): their
// CommonJS loaders, the addon as module.exports (1.17).
import addon = require('@acme/hello-zig-wasm32-wasi')
import threaded = require('@acme/hello-zig-wasm32-wasi-threads')

export const sum: number = addon.sum(2, 3)
export const fib: Promise<number> = threaded.fib(10)
// @ts-expect-error the CommonJS loader has no load()
addon.load()
