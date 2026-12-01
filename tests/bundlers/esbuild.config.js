// esbuild: leaves `new URL('./x', import.meta.url)` and
// `new Worker(new URL(...))` as they are, so the apps load the packages
// through '<package>/<target>/load' with the URLs esbuild gives the .wasm
// ('<package>/<target>/wasm' through the file loader) and the thread worker
// ('<package>/<target>/worker', an entry point of its own) - the main
// package's re-exports of the wasm package's, which a pnpm app cannot
// import itself.
//
// (tests/bundlers/run.mjs: `node esbuild.config.js <dir>`, then writes the
// pages that load single.js and threads.js.)
import { build } from 'esbuild'

await build({
  absWorkingDir: import.meta.dirname,
  entryPoints: [
    { in: 'src/single-load.js', out: 'single' },
    { in: 'src/threads.js', out: 'threads' },
    { in: 'src/threads-worker-load.js', out: 'threads-worker' },
    { in: 'napi-zig-fixture-threads/wasm32-wasi-threads/worker', out: 'addon-thread' },
  ],
  bundle: true,
  format: 'esm',
  loader: { '.wasm': 'file' },
  outdir: process.argv[2] ?? 'dist/esbuild',
  logLevel: 'warning',
})
