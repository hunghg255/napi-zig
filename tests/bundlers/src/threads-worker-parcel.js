// The threaded package in a worker built with Parcel. Parcel turns module
// workers into classic ones unless every browser it targets runs module
// workers (by its tables, only Chromium's do), and a classic worker cannot
// use top-level await - which the browser entry instantiates the addon
// with (nor can Parcel's dev server, see single-parcel.js). So load() from
// '<package>/wasm32-wasi-threads/load' (the main package's re-export;
// "packageExports" is on in package.json), awaited in a function. Parcel
// copies the .wasm and bundles the thread worker that load() names with
// `new URL(..., import.meta.url)` by itself.
import { load } from 'napi-zig-fixture-threads/wasm32-wasi-threads/load'
import { checkThreads, post } from './checks.js'

post(async () => checkThreads(await load()))
