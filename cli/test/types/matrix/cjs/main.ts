// A CommonJS app: Node.js's module resolution, a bundler's with "module":
// "preserve" (import x = require()), and node10 with "module": "commonjs"
// (1.18; the subpaths through "typesVersions").
import addon = require('@acme/hello-zig')

export const sum: number = addon.sum(2, 3)
export const counter: number = new addon.Counter(1).inc()

// The browser modules are ES modules: a CommonJS file gets them with import().
export async function viaImport(): Promise<number> {
  const { load } = await import('@acme/hello-zig/wasm32-wasi/load')
  const { default: wasm } = await import('@acme/hello-zig/wasm32-wasi/wasm')
  const addon = await load({ wasm })
  return addon.sum(1, 2)
}
// (A type from one: import() with resolution-mode.)
export type ThreadedOptions = import('@acme/hello-zig/wasm32-wasi-threads/load', { with: { 'resolution-mode': 'import' } }).LoadOptions
