// Variant without terminate(): a worker keeps making garbage instances over
// (clones of) a shared memory and lets its GC collect them, while the main
// thread grows that memory. Crashes the same way if the GC destroys a dead
// instance's WebAssembly.Memory wrapper before the instance itself.
import { Worker } from 'node:worker_threads'

const SECONDS = Number(process.env.SECONDS ?? 5)
const MAX_PAGES = 65536
const memory = new WebAssembly.Memory({ initial: 1, maximum: MAX_PAGES, shared: true })
const wasm = new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
  0x02, 0x12, 0x01,
  0x03, 0x65, 0x6e, 0x76,
  0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79,
  0x02, 0x03, 0x01, 0x80, 0x80, 0x04, // memory, shared, min 1, max 65536
])
const wasmModule = new WebAssembly.Module(wasm)

const source = `
const { workerData } = require('node:worker_threads')
const { wasmModule, memory } = workerData
for (;;) {
  for (let i = 0; i < 1000; i++) new WebAssembly.Instance(wasmModule, { env: { memory: structuredClone(memory) } })
}
`
const worker = new Worker(source, { eval: true, workerData: { wasmModule, memory } })
worker.unref()
await new Promise((resolve) => setTimeout(resolve, 100))
const end = performance.now() + SECONDS * 1000
let pages = 1
let due = performance.now()
while (performance.now() < end && pages < MAX_PAGES) {
  if (performance.now() >= due) {
    pages = memory.grow(1) + 1
    due += 1
  }
}
console.log('ok', pages, 'pages')
process.exit(0)
