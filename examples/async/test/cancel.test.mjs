import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, eventually, wasm } from '../load.mjs'

describe('AbortSignal cancellation', () => {
  const FOREVER = 2 ** 40

  test('without a signal the task completes', async () => {
    assert.equal(await addon.spin(1000), 1000)
    assert.equal(await addon.spin(1000, null), 1000)
    assert.equal(await addon.spin(1000, new AbortController().signal), 1000)
  })

  test('an already aborted signal rejects without running', async () => {
    await assert.rejects(addon.spin(FOREVER, AbortSignal.abort()), { name: 'AbortError' })
    const reason = new Error('nope')
    await assert.rejects(addon.spin(FOREVER, AbortSignal.abort(reason)), (err) => err === reason)
  })

  test('aborting stops a running task through its CancelToken', async () => {
    const controller = new AbortController()
    const started = Date.now()
    const before = addon.spinning()
    const promise = addon.spin(FOREVER, controller.signal)
    await eventually(() => addon.spinning() > before, 'the task to start')
    controller.abort()
    await assert.rejects(promise, { name: 'AbortError' })
    assert.ok(Date.now() - started < 5000, 'the worker should stop promptly')
  })

  test('queued tasks are cancelled before they start', async () => {
    const controller = new AbortController()
    // More tasks than the libuv pool has threads: some never get to run.
    const before = addon.spinning()
    const promises = Array.from({ length: 16 }, () => addon.spin(FOREVER, controller.signal))
    await eventually(() => addon.spinning() > before, 'a task to start')
    controller.abort(new RangeError('too slow'))
    const results = await Promise.allSettled(promises)
    assert.ok(results.every((r) => r.status === 'rejected' && r.reason instanceof RangeError && r.reason.message === 'too slow'))
  })

  test('AbortSignal.timeout', async () => {
    await assert.rejects(addon.spin(FOREVER, AbortSignal.timeout(20)), { name: 'TimeoutError' })
  })

  test('rejects non-signals', () => {
    assert.throws(() => addon.spin(1, {}), { name: 'TypeError', message: /expected an AbortSignal/ })
  })
})

// 1.13 (#29): a signal that aborts after the work function has returned,
// but before the result is converted, drops the result - which must
// release what it owns (externals, owned buffers) rather than leak it.
describe('results of tasks aborted after their work ran', () => {
  // Waits (on the JS thread, so that nothing can settle meanwhile) until
  // `count` work functions have finished.
  function waitForWork(count) {
    const deadline = Date.now() + 10_000
    while (addon.ownedWorkFinished() < count) {
      if (Date.now() > deadline) throw new Error('the work functions did not finish')
    }
  }

  test('are released, not leaked', async () => {
    // A result that is not aborted reaches JS whole.
    const kept = await addon.ownedAsync(16, null)
    assert.equal(addon.blobSize(kept.blob), 16)
    assert.equal(kept.bytes.length, 16)
    assert.deepEqual([...kept.bytes], new Array(16).fill(7))
    assert.equal(addon.blobSize(kept.spare), 16)

    async function abortedRound() {
      const controllers = Array.from({ length: 20 }, () => new AbortController())
      const finished = addon.ownedWorkFinished()
      const promises = controllers.map((c) => addon.ownedAsync(64, c.signal))
      // Every work function has returned its result; none has been
      // converted, since this thread has not yielded. Abort them all now.
      waitForWork(finished + controllers.length)
      const reason = new Error('too late')
      for (const c of controllers) c.abort(reason)
      const results = await Promise.allSettled(promises)
      assert.ok(results.every((r) => r.status === 'rejected' && r.reason === reason))
    }
    // (The first round also warms up: as many pool threads as it takes.)
    const blobsBefore = addon.liveBlobs()
    await abortedRound()
    const allocationsBefore = addon.liveAllocations()
    const rounds = 5
    for (let round = 0; round < rounds; round++) await abortedRound()
    // Two blobs and one buffer per task: all released.
    assert.equal(addon.liveBlobs(), blobsBefore)
    // A leak would be five blocks per task (two per blob, one buffer).
    // Natively the count does not grow: it can fall, when the collector
    // finalizes garbage from earlier tests during the rounds (Bun does,
    // by a few dozen blocks), but not rise. On threaded
    // WebAssembly memory kept for reuse comes and goes by a few dozen
    // blocks between rounds, so there allow less than one block per
    // aborted task (100 over the five rounds).
    const grown = addon.liveAllocations() - allocationsBefore
    if (wasm) assert.ok(grown < 20 * rounds, `live allocations grew by ${grown}`)
    else assert.ok(grown <= 0, `live allocations grew by ${grown}`)
    assert.equal(addon.blobSize(kept.blob), 16) // (kept alive until here)
  })
})
