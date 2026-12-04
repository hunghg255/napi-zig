import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, assertReleased, quiet, wasm } from '../load.mjs'

/// Calls `call()` once for each allocation it makes on the JS thread,
/// failing that one (`failAllocation(n)`), until a call makes no more
/// than that. Returns what each call returned (or threw).
function failEachAllocation(call) {
  const outcomes = []
  for (let n = 1; n < 1000; n++) {
    addon.failAllocation(n)
    let outcome
    try {
      outcome = { returned: call() }
    } catch (error) {
      outcome = { threw: error }
    }
    const reached = !addon.allocationFailurePending()
    addon.failAllocation(0)
    outcomes.push(outcome)
    if (!reached) return outcomes
  }
  throw new Error('a call that never stops allocating')
}

/// Whether some outcome is a rejection or throw with `OutOfMemory`.
async function sawOutOfMemory(outcomes) {
  for (const o of outcomes) {
    const error = o.threw ?? await Promise.resolve(o.returned).then(() => null, (e) => e)
    if (error?.code === 'OutOfMemory' || /out of memory/i.test(String(error?.message))) return true
  }
  return false
}

// A task that cannot be made releases the handles it was to own (1.16):
// before, `Latch.task()` and a spawned `ReadableStreamReader` leaked one.
// (Not on WebAssembly: there napi-zig's allocator is also emnapi's
// `malloc`, whose failures break emnapi's own state rather than test
// napi-zig's, and the pool's workers and their stacks come from it too.)
describe('out of memory on the JS thread releases what a call took', { skip: wasm && 'the allocator is emnapi\'s malloc too' }, () => {
  test('napi.Latch: task()', async () => {
    const sweep = async () => {
      const gate = new addon.Gate()
      const outcomes = failEachAllocation(() => gate.wait())
      gate.open(1)
      for (const o of outcomes) await Promise.resolve(o.returned).catch(() => {})
      return outcomes
    }
    // (Warm-up: tasks that wait at the same time take wakers from a pool
    // their env keeps - and grows - for good.)
    await sweep()
    { const gate = new addon.Gate(); const w = Array.from({ length: 32 }, () => gate.wait()); gate.open(0); await Promise.all(w) }
    const before = await quiet()
    let outcomes = await sweep()
    assert.ok(outcomes.length > 1, 'no allocation failed')
    assert.ok(await sawOutOfMemory(outcomes), 'no call ran out of memory')
    outcomes = null
    await assertReleased(before)
  })

  test('a type of the addon with napi_task_owned (1.23)', async () => {
    const before = addon.liveJobs()
    let outcomes = failEachAllocation(() => addon.ownedJobAsync('xyz', false, null))
    assert.ok(outcomes.length > 1, 'no allocation failed')
    for (const o of outcomes) await Promise.resolve(o.returned).catch(() => {})
    assert.ok(await sawOutOfMemory(outcomes), 'no call ran out of memory')
    outcomes = null
    assert.equal(addon.liveJobs(), before)
  })

  test('napi.ReadableStreamReader handed to a task', async () => {
    const stream = () => new ReadableStream({
      start(controller) {
        controller.enqueue(new Uint8Array([1, 2]))
        controller.close()
      },
    })
    assert.deepEqual(await addon.countBytes(stream()), { total: 2, chunks: 1 })
    const before = await quiet()
    let outcomes = failEachAllocation(() => addon.countBytes(stream()))
    assert.ok(outcomes.length > 1, 'no allocation failed')
    for (const o of outcomes) await Promise.resolve(o.returned).catch(() => {})
    assert.ok(await sawOutOfMemory(outcomes), 'no call ran out of memory')
    outcomes = null
    await assertReleased(before)
  })
})
