// The page of the threaded app built with Parcel: as threads.js, with a
// worker that does without top-level await (threads-worker-parcel.js).
import { report } from './checks.js'

report(
  () =>
    new Promise((resolve, reject) => {
      const worker = new Worker(new URL('./threads-worker-parcel.js', import.meta.url), { type: 'module' })
      worker.onmessage = (event) => resolve(event.data)
      worker.onerror = (event) => reject(new Error(`worker: ${event.message || 'failed to load'}`))
    }),
)
