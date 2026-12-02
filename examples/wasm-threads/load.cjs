// Loads a napi-zig addon built for threaded WebAssembly
// (wasm32-wasi with the `atomics` feature) through emnapi.
// Dependencies: @emnapi/core, @emnapi/runtime, @emnapi/wasi-threads.
'use strict'

const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { WASI } = require('node:wasi')
const { Worker } = require('node:worker_threads')
const { instantiateNapiModuleSync } = require('@emnapi/core')
const { getDefaultContext } = require('@emnapi/runtime')

// Bun's node:wasi has no `initialize` (the entry point of reactor modules
// such as this one); do what it does there.
function newWasi() {
  const wasi = new WASI({ version: 'preview1' })
  if (typeof wasi.initialize !== 'function') {
    wasi.initialize = (instance) => {
      wasi.setMemory(instance.exports.memory)
      instance.exports._initialize?.()
    }
  }
  return wasi
}

// emnapi keeps the event loop alive while work is pending (a task, a
// referenced thread-safe function) by holding a referenced MessagePort.
// Deno does not count those, so it would leave the loop - and exit, or
// fail a test - with a promise still waiting on a wasm thread. There a
// referenced timer does the job instead.
function context() {
  const ctx = getDefaultContext()
  if (globalThis.Deno && ctx.refCounter && !ctx.refCounter.napiZigTimer) {
    let count = 0
    let timer = null
    ctx.refCounter = {
      napiZigTimer: true,
      increase() {
        if (count++ === 0) timer = setInterval(() => {}, 1 << 30)
      },
      decrease() {
        if (count === 0) return
        if (--count === 0) clearInterval(timer)
      },
    }
  }
  return ctx
}

// The limits of the memory a module imports as env.memory, read from its
// import section (WebAssembly.Module.imports() does not report them). The
// same function as in the CLI's generated loaders (cli/lib/wasm-memory.mjs),
// which checks that this copy stays identical.
function wasmMemoryImport(source) {
  const bytes = ArrayBuffer.isView(source)
    ? new Uint8Array(source.buffer, source.byteOffset, source.byteLength)
    : new Uint8Array(source)
  let at = 0
  let end = bytes.length
  const fail = (what) => {
    throw new Error(`not a valid WebAssembly module: ${what} (at byte ${at})`)
  }
  const byte = () => {
    if (at >= end) fail('unexpected end')
    return bytes[at++]
  }
  // Unsigned LEB128 of at most `bits` bits, as a Number (exact up to 2^53).
  const unsigned = (bits) => {
    let value = 0
    let scale = 1
    for (let shift = 0; ; shift += 7) {
      const b = byte()
      // The last byte may only use the bits that are left.
      if (shift + 7 > bits && b >> (bits - shift) !== 0) fail('integer too large')
      value += (b & 0x7f) * scale
      scale *= 128
      if ((b & 0x80) === 0) break
    }
    if (value > Number.MAX_SAFE_INTEGER) fail('integer too large')
    return value
  }
  // Signed LEB128 of at most 33 bits (a heap type); only skipped.
  const skipSigned33 = () => {
    for (let shift = 0; ; shift += 7) {
      if (shift >= 35) fail('integer too long')
      if ((byte() & 0x80) === 0) return
    }
  }
  const name = () => {
    const length = unsigned(32)
    if (length > end - at) fail('name runs past its section')
    let text = ''
    for (let i = 0; i < length; i++) text += String.fromCharCode(bytes[at + i])
    at += length
    return text
  }
  // A value or reference type: one byte, or (ref null? <heap type>).
  const skipType = () => {
    const b = byte()
    if (b === 0x63 || b === 0x64) skipSigned33()
  }
  const limits = () => {
    const flags = byte()
    if (flags & ~0x0f) fail(`unknown limits flags 0x${flags.toString(16)}`)
    const memory64 = (flags & 0x04) !== 0
    const bits = memory64 ? 64 : 32
    const initial = unsigned(bits)
    const maximum = flags & 0x01 ? unsigned(bits) : undefined
    // (Custom page sizes: the page size's log2 follows.)
    const pageSize = flags & 0x08 ? 2 ** unsigned(32) : 65536
    return { initial, maximum, shared: (flags & 0x02) !== 0, memory64, pageSize }
  }

  if (bytes.length < 8) fail('too short')
  if (bytes[0] !== 0x00 || bytes[1] !== 0x61 || bytes[2] !== 0x73 || bytes[3] !== 0x6d) fail('no \\0asm magic')
  if (bytes[4] !== 0x01 || bytes[5] !== 0x00 || bytes[6] !== 0x00 || bytes[7] !== 0x00) fail('not a version 1 core module')
  at = 8
  while (at < bytes.length) {
    end = bytes.length
    const id = byte()
    const size = unsigned(32)
    if (size > bytes.length - at) fail('section runs past the end')
    const sectionEnd = at + size
    // Custom sections (0) may come anywhere and the type section (1)
    // before the imports; any other section comes after them.
    if (id === 2) {
      end = sectionEnd
      const count = unsigned(32)
      for (let i = 0; i < count; i++) {
        const module = name()
        const field = name()
        const kind = byte()
        if (kind === 0x00) {
          unsigned(32) // a function: its type index
        } else if (kind === 0x01) {
          skipType() // a table
          limits()
        } else if (kind === 0x02) {
          const memory = limits()
          if (module === 'env' && field === 'memory') return memory
        } else if (kind === 0x03) {
          skipType() // a global
          if (byte() > 1) fail('bad global mutability')
        } else if (kind === 0x04) {
          byte() // a tag: its attribute, then its type index
          unsigned(32)
        } else {
          fail(`unknown import kind 0x${kind.toString(16)}`)
        }
      }
      if (at !== sectionEnd) fail('import section size mismatch')
      return null
    }
    if (id !== 0 && id !== 1) return null
    at = sectionEnd
  }
  return null
}

module.exports = function loadThreadedWasmAddon(path, options = {}) {
  const wasi = newWasi()
  const bytes = readFileSync(path)
  // One memory shared by every thread, with the bounds the module imports it
  // with (as linked: addAddon's wasm_initial_memory / wasm_max_memory).
  // `options.initialMemory` / `options.maxMemory` (bytes) override them.
  const imported = wasmMemoryImport(bytes) ?? { initial: (32 << 20) / 65536, maximum: (1 << 30) / 65536 }
  const memory = new WebAssembly.Memory({
    initial: options.initialMemory != null ? Math.ceil(options.initialMemory / 65536) : imported.initial,
    maximum: options.maxMemory != null ? Math.ceil(options.maxMemory / 65536) : imported.maximum,
    shared: true,
  })
  const { napiModule } = instantiateNapiModuleSync(bytes, {
    context: context(),
    wasi,
    // Each `std.Thread.spawn` becomes a worker running worker.cjs.
    onCreateWorker: () => new Worker(join(__dirname, 'worker.cjs'), { env: process.env }),
    // Wait until a new thread is really running before spawn returns.
    waitThreadStart: 5000,
    // Under Bun, keep the worker of a thread that has finished for the next
    // one instead of terminating it: tearing down a worker that instantiated
    // the module races with any other thread growing the shared memory
    // (JavaScriptCore reads the dying worker's instance and crashes,
    // "Segmentation fault at address 0x10"). Kept workers are unreferenced
    // and do not hold the process open.
    reuseWorker: globalThis.Bun ? true : undefined,
    overwriteImports(imports) {
      imports.env.memory = memory
    },
  })
  return napiModule.exports
}
