# WebAssembly

The same Zig source builds for `wasm32-wasi` and runs under
[emnapi](https://github.com/toyobayashi/emnapi), which implements Node-API
in JavaScript. The result loads in Node.js, Bun and Deno on any OS and CPU,
and in browsers. Stable from 1.5.

There are two flavours:

| Target id (CLI) | Zig target | Threads | What works |
| --- | --- | --- | --- |
| `wasm32-wasi` | `wasm32-wasi` | no | everything without threads: functions, classes, objects, buffers, iterators, symbols, ... |
| `wasm32-wasi-threads` | `wasm32-wasi` + `atomics`, `bulk_memory` | yes (wasi-threads, shared memory) | also `napi.Async`, `ThreadsafeFunction`, `spawnDetached`, `spawnOnPool`, async iterators and streams |

## With the CLI

List the wasm targets in `napi.targets` (only if you want them: wasm
packages install on every platform):

```json
{ "napi": { "targets": ["linux-x64-gnu", "darwin-arm64", "win32-x64", "wasm32-wasi-threads"] } }
```

```sh
npx napi-zig build --target wasm32-wasi-threads
npx napi-zig artifacts
```

`build` writes `<name>.<target>.wasm` and an emnapi loader
`<name>.<target>.cjs`. `artifacts` makes a `<name>-<target>` package with no
`os`/`cpu` restriction that depends on `@emnapi/core` and `@emnapi/runtime`
(plus `@emnapi/wasi-threads` when threaded). The generated `index.js` tries
the native binary for the platform first, then `wasm32-wasi-threads`, then
`wasm32-wasi` - so wasm is a fallback (a platform or CPU without a native package), never a
replacement.

### Browsers and bundlers

Each wasm package also carries `<name>.<target>.browser.mjs`: an ES module
that fetches the `.wasm` with `new URL('./<file>.wasm', import.meta.url)`
(which webpack and Vite turn into an asset), instantiates it on
import (top-level await) and exports `load(options)` for more instances.
The package's `exports` map sends Node.js, Bun and Deno (`node`) to the
CommonJS loader and browsers and bundlers (`browser`, `import`) to the ES
module. New projects have a `browser.mjs` re-exporting one wasm package;
`artifacts` points it at `wasm32-wasi` if listed, else at
`wasm32-wasi-threads`.

```js
import addon from 'my-addon' // in a browser or bundler: the wasm build
addon.sum(2, 3)
```

For the threaded flavour in a browser:

- the page must be **cross-origin isolated** (`Cross-Origin-Opener-Policy:
  same-origin` and `Cross-Origin-Embedder-Policy: require-corp`), or there
  is no `SharedArrayBuffer`;
- import the addon **in a Web Worker**: a threaded module sometimes has to
  wait, which a page's main thread may not do;
- threads are module workers (`<name>.<target>.browser-worker.mjs`).

The browser WASI is minimal (console, clocks, random bytes; no files): pass
a full one as `load({ wasi })` if the addon needs files. Tested in Chromium,
Firefox and WebKit, and from 1.15 in apps built with each bundler below
(`zig build test-bundlers`, in Chromium; Parcel from 1.16).

### Per bundler

**Vite** and **webpack 5** copy the `.wasm` and bundle the thread worker
themselves: import the package.

```js
import addon from 'my-addon'
```

Vite needs ES module workers for the threaded flavour (its worker imports
emnapi, and the entry uses top-level await), and its servers can send the
isolation headers:

```js
// vite.config.js
import { defineConfig } from 'vite'

const headers = {
  'Cross-Origin-Opener-Policy': 'same-origin',
  'Cross-Origin-Embedder-Policy': 'require-corp',
}

export default defineConfig({
  worker: { format: 'es' },
  server: { headers },
  preview: { headers },
})
```

webpack needs no configuration (top-level await and
`new Worker(new URL(...))` are on by default).

**esbuild** and **Rollup** leave `new URL('./x.wasm', import.meta.url)`
and `new Worker(new URL(...))` as they are, and the browser entry would
then fetch files that are not there as soon as it is imported. For them,
the wasm package (`my-addon-wasm32-wasi` or `my-addon-wasm32-wasi-threads`)
also exports the following, which the main package re-exports from 1.16
as `my-addon/<target>/load` and so on:

| Export | Through the main package (1.16) | What |
| --- | --- | --- |
| `<wasm package>/load` | `my-addon/<target>/load` | `load(options)` alone, with no instance made on import |
| `<wasm package>/wasm` | `my-addon/<target>/wasm` | the `.wasm`: let the bundler's asset loader give you its URL |
| `<wasm package>/worker` | `my-addon/<target>/worker` | threaded: what each thread runs; bundle it as an entry point of its own |

Import them through the main package: that works with every package
manager, while with pnpm (or another strict one) an app cannot import the
wasm package - a dependency of `my-addon`, not of the app - at all.
`napi-zig artifacts` writes the re-exports to `wasm/<target>/` in the main
package and adds them to its `exports` map (and `wasm` to `files`); run it
again after upgrading the CLI. `my-addon/<target>` alone is that flavour's
browser entry, for when `my-addon` loads the other one.

```js
// app.js (threaded: in the app's worker)
import { load } from 'my-addon/wasm32-wasi-threads/load'
import wasm from 'my-addon/wasm32-wasi-threads/wasm'

const addon = await load({
  wasm: new URL(wasm, import.meta.url),
  // threaded only: the bundle of 'my-addon/wasm32-wasi-threads/worker'
  worker: new URL('./addon-thread.js', import.meta.url),
})
```

esbuild, with its `file` loader for the `.wasm` and the thread worker as a
second entry point:

```js
// build.js
import { build } from 'esbuild'

await build({
  entryPoints: [
    { in: 'src/app.js', out: 'app' },
    { in: 'my-addon/wasm32-wasi-threads/worker', out: 'addon-thread' },
  ],
  bundle: true,
  format: 'esm',
  loader: { '.wasm': 'file' },
  outdir: 'dist',
})
```

Rollup, with `@rollup/plugin-node-resolve` and `@rollup/plugin-url`:

```js
// rollup.config.js
import { nodeResolve } from '@rollup/plugin-node-resolve'
import url from '@rollup/plugin-url'

export default {
  input: {
    app: 'src/app.js',
    'addon-thread': 'my-addon/wasm32-wasi-threads/worker',
  },
  output: { dir: 'dist', format: 'es' },
  plugins: [
    nodeResolve({ browser: true }),
    url({ include: ['**/*.wasm'], limit: 0, fileName: '[name]-[hash][extname]' }),
  ],
}
```

The single-threaded flavour is the same without the worker entry and the
`worker` option.

**Parcel** (2, tested from 1.16) copies the `.wasm` and bundles the thread
worker by itself, but two things break the browser entry's top-level
await: its dev server does not scope-hoist, and it turns module workers
into classic ones unless every browser it targets runs module workers (by
its tables, only Chromium's). So with Parcel, call `load()` from
`my-addon/<target>/load` in a function, without options:

```js
// app.js (threaded: in the app's worker)
import { load } from 'my-addon/wasm32-wasi-threads/load'

async function main() {
  const addon = await load()
  // ...
}
main()
```

and in `package.json`:

```json
{
  "@parcel/resolver-default": { "packageExports": true },
  "alias": { "buffer": false, "process": false },
  "@parcel/bundler-default": { "minBundleSize": 100000000 }
}
```

- `packageExports` lets Parcel resolve `my-addon/<target>/load` through
  the `exports` map;
- emnapi mentions the `Buffer` and `process` globals, which Parcel would
  polyfill: `alias` leaves them out (or install the `buffer` and `process`
  packages - with a `Buffer` the addon's `napi.Buffer` results work);
- threaded only: Parcel 2.16 puts emnapi, which the app's worker and the
  thread workers share, in a bundle of its own that the classic workers
  then fail to load ("Cannot find module"); a large `minBundleSize` keeps
  it in each worker instead.

For `parcel serve`, set the isolation headers in a `.proxyrc.cjs`:

```js
// .proxyrc.cjs
module.exports = function (app) {
  app.use((request, response, next) => {
    response.setHeader('Cross-Origin-Opener-Policy', 'same-origin')
    response.setHeader('Cross-Origin-Embedder-Policy', 'require-corp')
    next()
  })
}
```

From 1.16 these exports, and the re-exports, are typed: `load()` returns
the addon as its generated `.d.ts` describes it (each wasm package carries
the declarations of its own build), its options are checked (`worker`,
`onCreateWorker`, `reuseWorker` and `memory` only exist for the threaded
flavour), and `/wasm` is a `string`. With `"moduleResolution": "bundler"`,
`import addon, { load } from 'my-addon/<target>'` is typed too. The
declarations use the DOM's types (`"lib": ["es2022", "dom"]`), not
Node.js's.

### TypeScript in every resolution mode

From 1.17 every export of the main package and of the wasm packages has
declarations for each of its conditions, so they resolve with
`"moduleResolution": "node16"`, `"nodenext"` and `"bundler"`, from ES
modules and CommonJS files, in npm's and pnpm's `node_modules` layouts -
and from 1.18 with `"node10"` (classic `"node"`), which reads no
`exports`: `artifacts` lists the subpaths in `typesVersions`.

| Import | `node16` / `nodenext` | `bundler` | `node10` |
| --- | --- | --- | --- |
| `my-addon` | the addon: by name and as the default export (`index.d.mts`), or `require()`d (`index.d.ts`) | the browser entry: `import addon, { load } from 'my-addon'`, and `index.js`'s exports | `index.d.ts` |
| `my-addon-wasm32-wasi` | the addon, as the CommonJS loader exports it: by name and as the default export, or `require()`d (`<name>.<target>.d.cts`) | the browser entry: default export and `load()` | the `.d.cts` |
| `my-addon/<target>`, `my-addon/<target>/load`, `/wasm`, `/worker` | ES modules (from CommonJS: `await import(...)`) | the same | the same |

In Node.js, Bun and Deno, named imports work when the program runs too
(1.18): `import { sum, Counter } from 'my-addon'` loads `index.mjs`, which
exports each of the addon's exports by name (and the addon as the default
export). `napi-zig build` writes it from the names in the build's
`index.d.ts`, and `artifacts` again before publishing; a wasm package does
the same for its loader. (Before 1.18, only `import addon from 'my-addon'`
worked there: `index.js` sets `module.exports` at run time, so Node.js
cannot see the names.) A Node.js program compiled with
`"moduleResolution": "bundler"` gets only `index.d.ts` with
`"customConditions": ["node"]`.

`napi-zig new` writes `browser.d.mts` next to `browser.mjs`, and
`index.d.mts` next to `index.js`; for a project made before 1.17 (or
1.18), `napi-zig artifacts` adds them and updates the `"."` export of
`package.json`, as long as it and `browser.mjs` (or `index.js`) are still
the generated ones.

The working setups are in
[`tests/bundlers/`](https://github.com/hunghg255/napi-zig/tree/main/tests/bundlers).

## With `zig build`

`addAddon` produces `<name>.wasm` for a wasm target:

```sh
zig build -Dtarget=wasm32-wasi -Doptimize=small                                   # single-threaded
zig build -Dtarget=wasm32-wasi -Dcpu=baseline+atomics+bulk_memory -Doptimize=small # threaded
```

or set the target in `build.zig`, as `examples/wasm-threads` does:

```zig
const target = b.standardTargetOptions(.{ .default_target = .{
    .cpu_arch = .wasm32,
    .os_tag = .wasi,
    .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory }),
} });
```

The module imports Node-API from the `napi` import module and exports
`napi_register_wasm_v1`, `malloc` and `free`. `examples/wasm/load.cjs` is a
complete loader for the single-threaded flavour
(`npm install @emnapi/core @emnapi/runtime`):

```js
const addon = require('./load.cjs')('./my-addon.wasm')
```

and `examples/wasm-threads/load.cjs` + `worker.cjs` for the threaded one.
They are the reference loaders the CLI's loaders are generated from.

## Threads on WebAssembly

- `napi.Async`, `spawnOnPool` jobs and stream steps run on napi-zig's own
  bounded pool (4 threads by default; `pub const napi_wasm_pool_size` in
  the root file changes it). Each wasm thread is a JS worker.
- **Never `detach()` a thread** - a detached wasi thread frees its own
  stack. Use `napi.spawnDetached`, or `join()`.
- Memory bounds are fixed at link time (`wasm_initial_memory`,
  `wasm_max_memory` in `addAddon`; 32 MiB / 1 GiB by default). The loaders
  read them from the module.

## Performance

An addon that is fast natively is not always fast here. In the order in
which it usually matters:

1. **Few calls, much work in each.** A call without a buffer costs about
   0.4 µs, a buffer argument about 20 µs plus a copy of the whole
   `ArrayBuffer` behind it. Never call in a loop over small views of one big
   buffer: pass it once with [offsets](/guide/buffers#small-pieces-of-a-big-buffer),
   and leave work on a few bytes to JavaScript.
2. **`fast` or `small`.** The CLI builds `fast` by default. `small` makes
   the module smaller, but there `std.mem.readInt` and `writeInt` read and
   write one byte at a time: a hash that reads 8 bytes at a time took 2.5
   times as long. In a hot loop, load through a pointer instead:

   ```zig
   // `bytes.len >= 8`; the value has the target's byte order (little-endian on wasm).
   const word = @as(*align(1) const u64, @ptrCast(bytes.ptr)).*;
   ```
3. **`@Vector` without SIMD is emulated.** `wasm32-wasi` does not include
   `simd128`. With `zig build`, `-Dcpu=baseline+simd128+bulk_memory` turns it
   on, and the module then needs an engine that has SIMD. Without it, a loop
   over `u64` words can be faster than one over vectors.
4. **Measure the wasm build too.** Run the benchmarks and a large input
   through both builds: none of the above shows in a native run.

## Limitations

| | |
| --- | --- |
| Single-threaded `wasm32-wasi` | no `std.Thread`, `Async`, `ThreadsafeFunction`, `spawnDetached`, `spawnOnPool` or streams; use the threaded target |
| Buffers are copies | native code gets a copy of a JS buffer's contents; what a call writes is copied back when it returns, but not later writes on either side. For a view, the whole `ArrayBuffer` behind it is copied on every call ([how to avoid it](/guide/buffers#small-pieces-of-a-big-buffer)) |
| Error messages | a failed Node-API call reports only its status (`Node-API call failed (napi_invalid_arg)`) |
| Instances | each `load()` is an instance with its own memory: a worker that loads the addon shares no Zig globals with the main thread |
| Browsers | the threaded module needs a cross-origin isolated page and a Web Worker; `napi.Buffer` results need a `Buffer` polyfill |
| Deno | the reference loaders keep Deno's event loop alive with a timer while work is pending; your own loader needs the same |

The full list is in the [API reference](/reference/api#webassembly).
