// Bun: growing a shared WebAssembly.Memory while a worker that instantiated
// a module on it is being torn down can segfault the growing thread (a null
// read at 0x10 in JSC::SharedArrayBufferContents::tryGrow, reached from
// JSC::Wasm::Memory::grow).
//
//   bun repro.mjs
//
// Each round: a fresh shared memory; a worker instantiates a tiny module
// that imports it, INSTANCES times, and says it is ready; the main thread
// terminates the worker and grows the memory a page at a time for WINDOW ms
// (one grow every SPACING ms) while the worker's VM is torn down.
// Node.js runs it to the end.
import { Worker } from 'node:worker_threads'

const ROUNDS = Number(process.env.ROUNDS ?? 50)
const INSTANCES = Number(process.env.INSTANCES ?? 5000)
const WINDOW = Number(process.env.WINDOW ?? 40)
const SPACING = Number(process.env.SPACING ?? 0.05)
const MAX_PAGES = 1024

// (module (import "env" "memory" (memory 1 1024 shared)))
const wasm = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
  0x02, 0x11, 0x01, // import section, 17 bytes, 1 import
  0x03, 0x65, 0x6e, 0x76, // "env"
  0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, // "memory"
  0x02, 0x03, 0x01, 0x80, 0x08, // memory, shared, min 1, max 1024
])
const wasmModule = new WebAssembly.Module(wasm)

const source = `
const { parentPort, workerData } = require('node:worker_threads')
const { wasmModule, memory, instances } = workerData
const keep = []
for (let i = 0; i < instances; i++) keep.push(new WebAssembly.Instance(wasmModule, { env: { memory } }))
parentPort.postMessage('ready')
`

let grows = 0
for (let round = 0; round < ROUNDS; round++) {
  const memory = new WebAssembly.Memory({ initial: 1, maximum: MAX_PAGES, shared: true })
  const worker = new Worker(source, { eval: true, workerData: { wasmModule, memory, instances: INSTANCES } })
  await new Promise((resolve) => worker.once('message', resolve))
  worker.terminate()
  let pages = 1
  const start = performance.now()
  let due = start
  while (performance.now() - start < WINDOW && pages < MAX_PAGES) {
    if (performance.now() >= due) {
      pages = memory.grow(1) + 1
      grows++
      due += SPACING
    }
  }
}
console.log('ok', ROUNDS, 'rounds', grows, 'grows')
