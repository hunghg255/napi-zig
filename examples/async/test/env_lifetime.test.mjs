import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { Worker } from 'node:worker_threads'
import { addon, addonPath, eventually, runtime, wasm, wasmLoaderPath } from '../load.mjs'

// A wasm module loaded in a worker is an instance of its own, with its own
// memory: nothing the worker holds can reach this thread's instance.
const sharedMemory = wasm ? 'a WebAssembly addon has no memory shared between workers' : false

const turn = () => new Promise((resolve) => setTimeout(resolve, 1))

/// Checks that napi-zig's allocator holds what it held at `before`. Bun
/// runs every file of a suite in one process, where other files' objects
/// may still be finalized meanwhile: there the count may only fall.
function assertNoLeak(before) {
  const now = addon.liveAllocations()
  if (runtime === 'bun') assert.ok(now <= before, `live allocations grew from ${before} to ${now}`)
  else assert.equal(now, before)
}

/// Runs `code` in a worker with `addon` loaded, which has made its per-env
/// value (`envHit`) first. Resolves with the worker's first message once
/// it has exited - by itself, or `terminate`d after that message - and its
/// env is torn down: the end of a teardown releases the per-env values
/// (napi.InstanceData), after late calls were stopped. (Node.js and Bun
/// have done so when `exit` is emitted; Deno may finish a little later.)
///
/// `onMessage(message, worker)`, if given, runs on that first message (then
/// the worker should exit by itself).
async function inWorker(code, { terminate = false, onMessage } = {}) {
  const deinits = addon.envStateDeinits()
  const message = await new Promise((resolve, reject) => {
    const worker = new Worker(
      `const { parentPort, workerData } = require('node:worker_threads')
       const addon = workerData.wasmLoaderPath ? require(workerData.wasmLoaderPath)(workerData.addonPath) : require(workerData.addonPath)
       addon.envHit()
       ${code}`,
      { eval: true, workerData: { addonPath, wasmLoaderPath } },
    )
    let message
    worker.once('message', (m) => {
      message = m
      onMessage?.(m, worker)
      if (terminate) worker.terminate().catch(reject)
    })
    worker.once('error', reject)
    worker.once('exit', () => resolve(message))
  })
  // (A wasm worker's value is in its own instance.)
  if (!wasm) {
    for (let attempt = 0; attempt < 5000 && addon.envStateDeinits() === deinits; attempt++) await turn()
    assert.equal(addon.envStateDeinits(), deinits + 1, 'the worker\'s env was torn down')
  }
  return message
}

describe('handles that outlive their env (#35)', () => {
  test('a Captured released after its worker exited frees only its memory', { skip: sharedMemory }, async () => {
    const before = addon.liveAllocations()
    for (let round = 0; round < 3; round++) {
      // The worker exits by itself: a held value does not keep it alive.
      const sent = await inWorker(`addon.holdCaptured({ big: new Array(1000).fill('x') }); parentPort.postMessage('held')`)
      assert.equal(sent, 'held')
      // Another thread releases it: the worker's env, its references and
      // its release queue are gone.
      assert.deepEqual(addon.useHeldLate(), { released: 1, call: null, cancel: null })
    }
    assertNoLeak(before)
  })

  test('a thread-safe function used after its worker was terminated fails with Closing', { skip: sharedMemory }, async () => {
    const before = addon.liveAllocations()
    for (let round = 0; round < 3; round++) {
      // (A held callback keeps the worker alive: it is terminated.)
      await inWorker(`addon.holdCallback(() => {}); parentPort.postMessage('held')`, { terminate: true })
      assert.deepEqual(addon.useHeldLate(), { released: 0, call: 'Closing', cancel: null })
    }
    assertNoLeak(before)
  })

  test('a ReadableStreamReader cancelled after its worker was terminated fails with Closing', { skip: sharedMemory }, async () => {
    const before = addon.liveAllocations()
    for (let round = 0; round < 3; round++) {
      await inWorker(
        `addon.holdStreamReader(new ReadableStream({ pull() {} })); parentPort.postMessage('held')`,
        { terminate: true },
      )
      assert.deepEqual(addon.useHeldLate(), { released: 0, call: null, cancel: 'Closing' })
    }
    // Deno does not finalize a thread-safe function at env teardown, and
    // the reader's state is freed by its finalizers: it stays (one block a
    // reader) rather than being freed while a finalizer could still run.
    assertNoLeak(before + (runtime === 'deno' ? 3 : 0))
  })

  test('a worker\'s Captured is not handed back to JS in another env', { skip: sharedMemory }, async () => {
    // The worker stays alive while this thread tries to use its value.
    const worker = new Worker(
      `const { parentPort, workerData } = require('node:worker_threads')
       const addon = require(workerData)
       addon.holdCaptured('from the worker')
       parentPort.postMessage('held')
       parentPort.once('message', () => process.exit(0))`,
      { eval: true, workerData: addonPath },
    )
    await new Promise((resolve, reject) => {
      worker.once('message', resolve)
      worker.once('error', reject)
    })
    // Not this env's value: its reference means nothing here (it is
    // released, back on the worker's thread).
    assert.throws(() => addon.takeHeld(), /napi\.Captured: the value belongs to another JavaScript environment/)
    assert.equal(addon.takeHeld(), null)
    const exited = new Promise((resolve) => worker.once('exit', resolve))
    worker.postMessage('done')
    await exited
    // This env's own value comes back as itself.
    addon.holdCaptured('mine')
    assert.equal(addon.takeHeld(), 'mine')
    // An exited worker's: the error, and its memory is freed.
    const before = addon.liveAllocations()
    const sent = await inWorker(`addon.holdCaptured('theirs'); parentPort.postMessage('held')`)
    assert.equal(sent, 'held')
    assert.throws(() => addon.takeHeld(), /belongs to another JavaScript environment/)
    assertNoLeak(before)
  })
})

describe('a wait on a call whose env goes away (#44)', () => {
  // The callback runs in a worker and returns a promise that never
  // settles; the worker exits (or is terminated) while another thread -
  // or a task of this env - waits for that promise. The wait ends with
  // Closing, and the call's reply is freed.
  // (`settle`: the promise is resolved as the worker exits, so its
  // reaction races with the teardown. `queued`: the worker goes before
  // the callback runs - it exits at once, or is terminated while busy.)
  const worker = (mode, { settle, queued, terminate }) => queued
    ? `addon.waitOnCall(${JSON.stringify(mode)}, () => 1)
      parentPort.postMessage('queued')
      ${terminate ? 'for (;;) {}' : 'process.exit(0)'}`
    : `let resolve
      addon.waitOnCall(${JSON.stringify(mode)}, () => {
        parentPort.postMessage('called')
        return new Promise((r) => { resolve = r })
      })
      parentPort.once('message', () => {
        ${settle ? 'resolve(1)' : ''}
        process.exit(0)
      })`

  async function waitOnGoneWorker(mode, terminate, { settle = false, queued = false } = {}) {
    let polled
    await inWorker(worker(mode, { settle, queued, terminate }), {
      terminate,
      onMessage: (_, worker) => {
        // (Started before the worker goes, so that it parks first.)
        if (mode === 'poll') polled = addon.pollLateCall()
        if (!terminate && !queued) worker.postMessage('exit')
      },
    })
    if (mode === 'poll') {
      let timer
      const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error('the task polling the call was never woken')), 10_000)
      })
      try {
        return await Promise.race([polled, timeout])
      } finally {
        clearTimeout(timer)
      }
    }
    let result = null
    await eventually(() => (result = addon.lateWaitResult()) !== null, 'the waiting thread to wake', 10_000)
    return result
  }

  for (const mode of ['call_wait', 'wait', 'poll']) {
    for (const terminate of [false, true]) {
      test(`${mode}: the worker ${terminate ? 'is terminated' : 'exits'}`, { skip: sharedMemory }, async () => {
        // (The first task that polls makes this env's pool of wakers,
        // which it keeps.)
        assert.equal(await waitOnGoneWorker(mode, terminate), 'Closing')
        const before = addon.liveAllocations()
        for (let round = 0; round < 3; round++) assert.equal(await waitOnGoneWorker(mode, terminate), 'Closing')
        assertNoLeak(before)
      })
    }

    test(`${mode}: a settle racing with the teardown is taken once`, { skip: sharedMemory }, async () => {
      await waitOnGoneWorker(mode, false, { settle: true })
      const before = addon.liveAllocations()
      for (let round = 0; round < 5; round++) {
        assert.match(await waitOnGoneWorker(mode, false, { settle: true }), /^(returned|Closing)$/)
      }
      assertNoLeak(before)
    })

    for (const terminate of [false, true]) {
      // (Deno does not tear down the env of a worker terminated in the
      // middle of running JS: nothing tells a waiting thread then.)
      const busy = terminate && runtime === 'deno' ? 'Deno keeps the env of a worker terminated while busy' : false
      test(`${mode}: a call still queued when its worker ${terminate ? 'is terminated' : 'exits'}`, { skip: sharedMemory || busy }, async () => {
        assert.equal(await waitOnGoneWorker(mode, terminate, { queued: true }), 'Closing')
        const before = addon.liveAllocations()
        for (let round = 0; round < 3; round++) assert.equal(await waitOnGoneWorker(mode, terminate, { queued: true }), 'Closing')
        // Deno does not finalize a thread-safe function at env teardown,
        // nor (always) run the calls still queued: their arguments may
        // stay (one block a call), though the waiting side is told.
        if (runtime === 'deno') {
          const grown = addon.liveAllocations() - before
          assert.ok(grown >= 0 && grown <= 3, `live allocations grew by ${grown}`)
        } else assertNoLeak(before)
      })
    }
  }
})

describe('an async iterator reading ahead when its env goes away (1.19)', () => {
  // An endless producer read ahead of a `for await` in a worker. The
  // teardown can no longer keep what a step produces; before 1.19 the
  // result was dropped and the next step queued, for as long as the
  // producer went on, so that the worker never finished exiting (Node.js
  // and Bun spun in their teardown). Next to it a plain iterator read as
  // fast as it comes, whose pool thread waits for its next step (1.18) as
  // the env goes: a result it posted then may never be dispatched (Bun
  // drops it), which before 1.19 kept the iterator - its deinit never
  // ran - in about one round in four under Bun. (Deno runs no finalizer
  // of a worker's objects at its teardown: no deinit to wait for there.)
  const released = !wasm && runtime !== 'deno'
  for (const terminate of [false, true]) {
    test(`the worker ${terminate ? 'is terminated' : 'exits'} while it reads`, { timeout: 60_000 }, async () => {
      const base = addon.liveAsyncIterators()
      for (let round = 0; round < 10; round++) {
        await inWorker(`
          let n = 0
          for (const it of [addon.countTo(4_000_000_000, 8), addon.squares(60_000)]) (async () => {
            for await (const value of it) {
              if (++n !== 200) continue
              parentPort.postMessage('reading')
              ${terminate ? '' : `setTimeout(() => process.exit(0), ${round % 3})`}
            }
          })()`, { terminate })
        if (released) await eventually(() => addon.liveAsyncIterators() <= base, `the worker's iterator released (round ${round})`, 10_000)
      }
    })
  }
})

describe('napi.InstanceData(T)', () => {
  test('is made on first use, kept, replaced and taken', () => {
    const [label, hits] = addon.envHit()
    assert.match(label, /^env \d+$/)
    assert.deepEqual(addon.envHit(), [label, hits + 1])
    // Each type has a slot of its own.
    const count = addon.envCount(0)
    assert.equal(addon.envCount(2), count + 2)
    assert.deepEqual(addon.envHit(), [label, hits + 2])

    const deinits = addon.envStateDeinits()
    addon.envReset('replaced')
    assert.equal(addon.envStateDeinits(), deinits + 1)
    assert.deepEqual(addon.envHit(), ['replaced', 1])
    assert.equal(addon.envTake(), 1)
    assert.equal(addon.envStateDeinits(), deinits + 2)
    assert.equal(addon.envTake(), null)
    const [fresh] = addon.envHit()
    assert.match(fresh, /^env \d+$/)
    assert.notEqual(fresh, label)
    assert.equal(addon.envCount(0), count + 2)
  })

  // (Bun may crash tearing down a worker's threaded wasm instance.)
  const workerInstances = wasm && runtime === 'bun' ? 'no threaded wasm instances in workers under Bun' : false

  test('each worker has its own value', { skip: workerInstances }, async () => {
    const [mine] = addon.envHit()
    const theirs = []
    for (let i = 0; i < 2; i++) theirs.push(await inWorker(`parentPort.postMessage(addon.envHit())`))
    for (const [label, hits] of theirs) {
      assert.match(label, /^env \d+$/)
      assert.equal(hits, 2)
    }
    if (!wasm) {
      // (A wasm worker has a module instance of its own, whose labels
      // start over.)
      assert.notEqual(theirs[0][0], theirs[1][0])
      assert.notEqual(theirs[0][0], mine)
    }
    assert.equal(addon.envHit()[0], mine)
  })

  test('is released when its worker exits or is terminated', { skip: sharedMemory }, async () => {
    const before = addon.liveAllocations()
    // (inWorker checks that each worker's value was released.)
    await inWorker(`addon.envCount(1); parentPort.postMessage('done')`)
    await inWorker(`setInterval(() => {}, 1000); parentPort.postMessage('done')`, { terminate: true })
    assertNoLeak(before)
  })

  test('a raw napi_set_instance_data is caught in a safe build', { skip: runtime !== 'node' ? 'spawns node' : !addon.runtimeSafety() && 'not a safe build' }, () => {
    const loader = wasmLoaderPath ? `require(${JSON.stringify(wasmLoaderPath)})(${JSON.stringify(addonPath)})` : `require(${JSON.stringify(addonPath)})`
    const result = spawnSync(process.execPath, ['-e', `${loader}.clobberInstanceData()`], { encoding: 'utf8', timeout: 30_000 })
    assert.notEqual(result.status, 0)
    if (!wasm) assert.match(result.stderr, /called napi_set_instance_data, which replaced the per-env state napi-zig keeps there\. Use napi\.InstanceData\(T\)/)
  })
})
