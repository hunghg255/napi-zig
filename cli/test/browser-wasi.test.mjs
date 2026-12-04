// The minimal WASI of the generated browser loaders, against a memory of
// its own (Node.js has the same globals: TextDecoder, crypto, performance).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createBrowserWasi } from '../lib/browser-wasi.mjs'

function setup(shared = false) {
  const memory = new WebAssembly.Memory({ initial: 2, maximum: 2, shared })
  const wasi = createBrowserWasi({ memory })
  const bytes = new Uint8Array(memory.buffer)
  const view = new DataView(memory.buffer)
  /** Writes `text` at 1024 and one iovec for it at 0. */
  const iovec = (text) => {
    const encoded = new TextEncoder().encode(text)
    bytes.set(encoded, 1024)
    view.setUint32(0, 1024, true)
    view.setUint32(4, encoded.length, true)
    return encoded.length
  }
  return { memory, wasi, bytes, view, iovec, imports: wasi.wasiImport }
}

function capture(fn) {
  const lines = []
  const { log, error } = console
  console.log = (line) => lines.push(['out', line])
  console.error = (line) => lines.push(['err', line])
  try {
    fn()
  } finally {
    Object.assign(console, { log, error })
  }
  return lines
}

test('stdout and stderr go to the console, line by line (also from shared memory)', () => {
  for (const shared of [false, true]) {
    const { imports, view, iovec } = setup(shared)
    const lines = capture(() => {
      let length = iovec('hello ')
      assert.equal(imports.fd_write(1, 0, 1, 16), 0)
      assert.equal(view.getUint32(16, true), length)
      length = iovec('wörld\nsecond\nrest')
      assert.equal(imports.fd_write(1, 0, 1, 16), 0)
      iovec('oops\n')
      assert.equal(imports.fd_write(2, 0, 1, 16), 0)
    })
    assert.deepEqual(lines, [['out', 'hello wörld'], ['out', 'second'], ['err', 'oops']])
    assert.equal(imports.fd_write(3, 0, 1, 16), 8, 'EBADF for anything but stdout and stderr')
  }
})

test('clocks, random bytes, empty argv and environ', () => {
  const { imports, view, bytes } = setup(true)
  assert.equal(imports.clock_time_get(0, 0n, 8), 0)
  const now = view.getBigUint64(8, true)
  assert.ok(Math.abs(Number(now / 1000000n) - Date.now()) < 1000)
  assert.equal(imports.clock_time_get(1, 0n, 8), 0)
  assert.ok(view.getBigUint64(8, true) > 0n)
  assert.equal(imports.random_get(100, 70000), 0)
  assert.ok(bytes.subarray(100, 70100).some((b) => b !== 0))
  view.setUint32(0, 7, true)
  assert.equal(imports.args_sizes_get(0, 4), 0)
  assert.equal(view.getUint32(0, true), 0)
  assert.equal(imports.environ_sizes_get(0, 4), 0)
})

test('anything else is ENOSYS; proc_exit throws', () => {
  const { imports } = setup()
  assert.equal(imports.path_open(), 52)
  assert.equal(typeof imports.fd_read, 'function')
  assert.throws(() => imports.proc_exit(3), /exited with code 3/)
})

test('no preopened directories: EBADF, which ends the preopen scan of wasi-libc', () => {
  const { imports } = setup()
  assert.equal(imports.fd_prestat_get(3, 0), 8)
  assert.equal(imports.fd_prestat_dir_name(3, 0, 0), 8)
})

test('initialize runs the module initializer, except in a wasm thread', () => {
  let runs = 0
  const memory = new WebAssembly.Memory({ initial: 1 })
  const instance = { exports: { memory, _initialize: () => runs++ } }
  createBrowserWasi().initialize(instance)
  assert.equal(runs, 1)
  createBrowserWasi({ memory, child: true }).initialize(instance)
  assert.equal(runs, 1)
})

test('is self-contained, so that the loaders can embed its source', () => {
  const embedded = new Function(`${createBrowserWasi}; return createBrowserWasi`)()
  assert.equal(embedded({ memory: new WebAssembly.Memory({ initial: 1 }) }).wasiImport.sched_yield(), 0)
})
