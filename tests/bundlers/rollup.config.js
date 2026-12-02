// Rollup: leaves `new URL('./x', import.meta.url)` and
// `new Worker(new URL(...))` as they are, so the apps load the packages
// through '<package>/<target>/load' with the URLs Rollup gives the .wasm
// ('<package>/<target>/wasm', emitted by @rollup/plugin-url) and the thread
// worker ('<package>/<target>/worker', an entry point of its own) - the
// main package's re-exports of the wasm package's, which a pnpm app cannot
// import itself.
//
// (tests/bundlers/run.mjs: `rollup -c --dir <dir>`, then writes the pages
// that load single.js and threads.js.)
import { nodeResolve } from '@rollup/plugin-node-resolve'
import url from '@rollup/plugin-url'

export default {
  input: {
    single: 'src/single-load.js',
    threads: 'src/threads.js',
    'threads-worker': 'src/threads-worker-load.js',
    'addon-thread': 'napi-zig-fixture-threads/wasm32-wasi-threads/worker',
  },
  output: { format: 'es' },
  plugins: [
    nodeResolve({ browser: true }),
    // limit: 0 - always a file, never a data: URL.
    url({ include: ['**/*.wasm'], limit: 0, fileName: '[name]-[hash][extname]' }),
  ],
}
