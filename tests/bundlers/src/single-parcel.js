// The single-threaded package with Parcel: load() from
// '<package>/wasm32-wasi/load' (the main package's re-export; "packageExports"
// is on in package.json). Parcel copies the .wasm the loader names with
// `new URL('./x.wasm', import.meta.url)` by itself, but the browser entry
// ('<package>') instantiates with top-level await, which Parcel only gets
// right when it scope-hoists - in production builds, not on its dev server.
import { load } from 'napi-zig-fixture-single/wasm32-wasi/load'
import { checkSingle, report } from './checks.js'

report(async () => checkSingle(await load(), await load()))
