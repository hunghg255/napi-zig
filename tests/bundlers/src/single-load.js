// The single-threaded package with a bundler that leaves
// `new URL('./x.wasm', import.meta.url)` as it is (esbuild, Rollup): load()
// from '<package>/wasm32-wasi/load', which makes no instance on import,
// with the URL the bundler's asset loader gives '<package>/wasm32-wasi/wasm'
// (esbuild: `loader: { '.wasm': 'file' }`, Rollup: @rollup/plugin-url).
// The main package re-exports them from its wasm package, which the app
// cannot import itself (node_modules is laid out as pnpm does).
import { load } from 'napi-zig-fixture-single/wasm32-wasi/load'
import wasm from 'napi-zig-fixture-single/wasm32-wasi/wasm'
import { checkSingle, report } from './checks.js'

report(async () => {
  const url = new URL(wasm, import.meta.url)
  return checkSingle(await load({ wasm: url }), await load({ wasm: url }))
})
