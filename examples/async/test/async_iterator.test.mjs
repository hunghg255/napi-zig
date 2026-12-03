import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { Readable } from 'node:stream'
import { stat } from 'node:fs'
import { addon, eventually, gc, runtime } from '../load.mjs'

async function collectUntil(condition) {
  for (let attempt = 0; attempt < 40 && !condition(); attempt++) {
    gc()
    await new Promise((resolve) => setImmediate(resolve))
  }
  return condition()
}

// (Array.fromAsync needs Node.js 22.)
async function collect(iterable) {
  const items = []
  for await (const item of iterable) items.push(item)
  return items
}

describe('AsyncIterator', () => {
  test('for await', async () => {
    const seen = []
    for await (const value of addon.squares(5)) seen.push(value)
    assert.deepEqual(seen, [0, 1, 4, 9, 16])
    assert.deepEqual(await collect(addon.squares(0)), [])
  })

  test('the protocol by hand', async () => {
    const it = addon.squares(2)
    assert.equal(it[Symbol.asyncIterator](), it)
    const first = it.next()
    assert.ok(first instanceof Promise)
    assert.deepEqual(await first, { value: 0, done: false })
    assert.deepEqual(await it.next(), { value: 1, done: false })
    assert.deepEqual(await it.next(), { value: undefined, done: true })
    assert.deepEqual(await it.next(), { value: undefined, done: true })
  })

  test('values are produced off the JS thread', async () => {
    let ticks = 0
    const timer = setInterval(() => ticks++, 1)
    let work = 2_000_000
    // Grow the per-item work until one iteration outlasts the timer.
    while (ticks === 0 && work < 2 ** 31) {
      for await (const _ of addon.squares(3, work)) void _
      await new Promise((resolve) => setImmediate(resolve))
      work *= 4
    }
    clearInterval(timer)
    assert.ok(ticks > 0, 'the event loop keeps running between and during steps')
  })

  test('concurrent next() calls are serialized', async () => {
    const it = addon.squares(6, 10_000)
    const results = await Promise.all(Array.from({ length: 8 }, () => it.next()))
    const values = results.filter((r) => !r.done).map((r) => r.value)
    assert.deepEqual(values.sort((a, b) => a - b), [0, 1, 4, 9, 16, 25])
    assert.equal(results.filter((r) => r.done).length, 2)
  })

  test('breaking out of the loop ends the iteration', async () => {
    const it = addon.squares(1_000_000)
    const seen = []
    for await (const value of it) {
      seen.push(value)
      if (seen.length === 3) break
    }
    assert.deepEqual(seen, [0, 1, 4])
    assert.deepEqual(await it.next(), { value: undefined, done: true })
    assert.deepEqual(await addon.squares(3).return(), { value: undefined, done: true })
  })

  test('allocating items and errors', async () => {
    assert.deepEqual(await collect(addon.upperChunks('hello world', 4)), ['HELL', 'O WO', 'RLD'])
    const failing = addon.upperChunks('ok! no', 3)
    await assert.rejects(failing.next(), { code: 'BadChunk' })
    assert.deepEqual(await failing.next(), { value: undefined, done: true }, 'an iterator that failed is finished')
    assert.throws(() => addon.upperChunks('x', 0), { code: 'EmptyChunk' })
    const { next } = addon.squares(1)
    assert.throws(() => next(), { name: 'TypeError', message: /incompatible receiver/ })
  })

  test('feeds Node.js and web streams', async () => {
    const chunks = []
    for await (const chunk of Readable.from(addon.upperChunks('streams from zig', 5))) chunks.push(chunk)
    assert.equal(chunks.join(''), 'STREAMS FROM ZIG')

    const web = ReadableStream.from(addon.squares(4))
    const read = []
    for await (const value of web) read.push(value)
    assert.deepEqual(read, [0, 1, 4, 9])
  })

  test('fast consumers: long runs, several at once, with read-ahead, break and errors (1.18)', async () => {
    // Steps handed straight to a pool thread that waits for them (and
    // back to the pool every 128 steps, and when more iterators than
    // waiting threads run at once) keep their order and their ends.
    const expected = Array.from({ length: 1000 }, (_, i) => i * i)
    const runs = await Promise.all(Array.from({ length: 6 }, () => collect(addon.squares(1000))))
    for (const run of runs) assert.deepEqual(run, expected)
    for (const readAhead of [1, 4, 300]) {
      assert.deepEqual(await collect(addon.countTo(700, readAhead)), Array.from({ length: 700 }, (_, i) => i))
    }
    const it = addon.squares(1_000_000)
    let seen = 0
    for await (const value of it) {
      assert.equal(value, seen * seen)
      if (++seen === 500) break
    }
    assert.deepEqual(await it.next(), { value: undefined, done: true })
    const failing = addon.countThenFail(300, 2)
    const before = []
    await assert.rejects(async () => {
      for await (const value of failing) before.push(value)
    }, { code: 'CountFailed' })
    assert.deepEqual(before, Array.from({ length: 300 }, (_, i) => i))
  })

  test('deinit runs after the iterator is collected', async () => {
    await collectUntil(() => addon.liveAsyncIterators() === 0)
    const before = addon.liveAsyncIterators()
    await (async () => {
      for (let i = 0; i < 10; i++) await addon.upperChunks('a b c', 2).next()
      for (let i = 0; i < 10; i++) addon.squares(3)
    })()
    assert.ok(await collectUntil(() => addon.liveAsyncIterators() <= before), `live=${addon.liveAsyncIterators()} before=${before}`)
  })
})

describe('deinit runs once the iteration is over (1.15)', () => {
  // (Without a collection: a conservative collector, such as Bun's, may
  // keep an abandoned iterator for long.)
  test('after break', async () => {
    const base = addon.probeDeinits()
    const it = addon.probe(100)
    for await (const n of it) if (n === 1) break
    assert.equal(addon.probeDeinits(), base + 1)
    // Later calls answer without the value.
    assert.deepEqual(await it.next(), { value: undefined, done: true })
    assert.deepEqual(await it.return(7), { value: 7, done: true })
    await assert.rejects(it.throw('late'), (reason) => reason === 'late')
    assert.equal(addon.probeDeinits(), base + 1, 'once')

    // Reading ahead: a step may still be in flight at the break.
    const ahead = addon.probe(1_000_000, null, null, 8)
    for await (const n of ahead) if (n === 3) break
    await eventually(() => addon.probeDeinits() === base + 2, 'deinit after the step in flight')
    assert.deepEqual(await ahead.next(), { value: undefined, done: true })
  })

  test('after the end', async () => {
    const base = addon.probeDeinits()
    const seen = []
    for await (const n of addon.probe(3)) seen.push(n)
    assert.deepEqual(seen, [0, 1, 2])
    assert.equal(addon.probeDeinits(), base + 1)

    // The producer ends ahead of the consumer: the items read ahead are
    // still handed out.
    // (Reading ahead starts with the first next().)
    const ahead = addon.probe(3, null, null, 8)
    assert.deepEqual(await ahead.next(), { value: 0, done: false })
    await eventually(() => addon.probeDeinits() === base + 2, 'deinit at the end of the read-ahead')
    assert.deepEqual(await collect(ahead), [1, 2])
    assert.deepEqual(await ahead.next(), { value: undefined, done: true })
  })

  test('after an error', async () => {
    const base = addon.probeDeinits()
    const seen = []
    await assert.rejects(async () => { for await (const n of addon.probe(10, 2)) seen.push(n) }, { code: 'ProbeFailed' })
    assert.deepEqual(seen, [0, 1])
    assert.equal(addon.probeDeinits(), base + 1)

    const ahead = addon.probe(10, 2, null, 8)
    assert.deepEqual(await ahead.next(), { value: 0, done: false })
    await eventually(() => addon.probeDeinits() === base + 2, 'deinit at the error of the read-ahead')
    assert.deepEqual(await ahead.next(), { value: 1, done: false })
    await assert.rejects(ahead.next(), { code: 'ProbeFailed' })
    assert.deepEqual(await ahead.next(), { value: undefined, done: true })
  })

  test('with a step in flight at return(): once the step is over', async () => {
    const base = addon.probeDeinits()
    const it = addon.probe(10, null, 0)
    const first = it.next()
    const second = it.next()
    await eventually(() => addon.probeHeld(), 'the step waits')
    assert.deepEqual(await it.return('bye'), { value: 'bye', done: true })
    assert.equal(addon.probeDeinits(), base, 'not while the step uses the value')
    addon.releaseProbe()
    assert.deepEqual(await first, { value: 0, done: false })
    assert.deepEqual(await second, { value: undefined, done: true })
    assert.equal(addon.probeDeinits(), base + 1)
    assert.deepEqual(await it.next(), { value: undefined, done: true })
  })

  test('return() racing with a step handed to a waiting pool thread (1.18)', async () => {
    // Right after a result, the pool thread that produced it waits for the
    // next step, so a next() just before return() is handed straight to
    // it. That step runs to the end or not at all, deinit runs once and
    // after it, and no step runs after deinit (Probe panics on either).
    const base = addon.probeDeinits()
    for (let k = 1; k <= 40; k++) {
      const it = addon.probe(1_000_000, null, null, k % 4 === 0 ? 2 : 0)
      for (let i = 0; i < k; i++) assert.deepEqual(await it.next(), { value: i, done: false })
      const pending = it.next()
      const ended = it.return()
      const last = await pending
      assert.ok(last.done ? last.value === undefined : last.value === k, `${k}: ${JSON.stringify(last)}`)
      assert.deepEqual(await ended, { value: undefined, done: true })
      assert.deepEqual(await it.next(), { value: undefined, done: true })
      await eventually(() => addon.probeDeinits() === base + k, `the deinit of iterator ${k}`)
    }
  })

  test('a ReadableStream: once closed, errored or cancelled', async () => {
    const base = addon.probeDeinits()
    const reader = addon.probeStream(3, 0).getReader()
    for (let i = 0; i < 3; i++) assert.deepEqual(await reader.read(), { value: i, done: false })
    assert.deepEqual(await reader.read(), { value: undefined, done: true })
    assert.equal(addon.probeDeinits(), base + 1)

    const cancelled = addon.probeStream(1_000_000, 4)
    const r = cancelled.getReader()
    assert.deepEqual(await r.read(), { value: 0, done: false })
    await r.cancel('enough')
    await eventually(() => addon.probeDeinits() === base + 2, 'deinit after the cancel')
  })

  test('an iterator or stream dropped before its end is released once collected', async () => {
    const base = addon.probeDeinits()
    await (async () => {
      for (let i = 0; i < 5; i++) await addon.probe(10).next()
      for (let i = 0; i < 5; i++) addon.probe(10)
      for (let i = 0; i < 5; i++) await addon.probeStream(10).getReader().read()
    })()
    // (Bun scans the stack conservatively, so the last of them may stay
    // reachable for a while yet - why an iterator that ends no longer
    // waits for its collection.)
    const expected = runtime === 'bun' ? 13 : 15
    const enough = () => addon.probeDeinits() - base >= expected
    let released = false
    for (let round = 0; round < (runtime === 'bun' ? 5 : 1) && !released; round++) released = await collectUntil(enough)
    assert.ok(released, `deinits: ${addon.probeDeinits() - base} of 15`)
    assert.ok(addon.probeDeinits() - base <= 15)
  })
})

describe('other callbacks get turns while results come fast (1.20)', () => {
  // A pool thread that serves the next step at once (1.18, 1.19) posts the
  // results through a thread-safe function, whose posts Node.js runs in a
  // loop for as long as new ones come in (up to 1000; Bun without a
  // limit): fast iterators and streams kept the JS thread there while
  // timers, setImmediate and file system callbacks waited. They now get a
  // turn at least every 100 us or so of results. The bounds are far
  // beyond that - a loop of a few calls at a time, item counts in the
  // millions - so that a slow or busy machine passes: this checks that
  // the others are not starved, not how often they run.
  test('timers, setImmediate and fs callbacks run next to fast iterators and a duplex', { timeout: 120_000 }, async () => {
    const wanted = 25
    const counts = { immediate: 0, timeout: 0, stat: 0 }
    const enough = () => Object.values(counts).every((n) => n >= wanted)
    let on = true
    const immediate = () => { if (on) { counts.immediate++; setImmediate(immediate) } }
    const timeout = () => { if (on) { counts.timeout++; setTimeout(timeout, 0) } }
    const fsLoop = () => { if (on) stat(import.meta.dirname, (err) => { assert.ifError(err); counts.stat++; fsLoop() }) }
    immediate()
    timeout()
    fsLoop()

    // Producers that never wait for the consumer: four plain iterators
    // (more than the pool threads that may wait for a step), one reading
    // ahead and a duplex whose sides run at once.
    const limit = 2_000_000
    let items = 0
    const until = async (iterable) => {
      for await (const _ of iterable) {
        if (enough() || items >= limit) break
        items++
      }
    }
    const { readable, writable } = addon.pipe(8)
    const writer = writable.getWriter()
    const writing = (async () => {
      while (!enough() && items < limit) await writer.write('x')
      await writer.close()
    })()
    // (The readable side reads to the end the writer makes.)
    const reading = (async () => {
      for await (const _ of readable) items++
    })()
    await Promise.all([
      ...Array.from({ length: 4 }, () => until(addon.countTo(4_000_000_000, 0))),
      until(addon.countTo(4_000_000_000, 8)),
      reading,
      writing,
    ])
    on = false
    assert.ok(enough(), `after ${items} items: ${JSON.stringify(counts)}`)
  })
})
