import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, collectUntil, gc, runtime } from '../load.mjs'

const turn = () => new Promise((resolve) => setTimeout(resolve, 1))

/// Waits (generously) for something the thread pool will get to.
async function eventually(condition, what) {
  for (let attempt = 0; attempt < 5000 && !condition(); attempt++) await turn()
  assert.ok(condition(), what)
}

// Through a reader rather than `for await`, which not every host has on
// web streams.
async function readAll(stream) {
  const items = []
  const reader = stream.getReader()
  for (;;) {
    const { value, done } = await reader.read()
    if (done) return items
    items.push(value)
  }
}

const text = (chunks) => new TextDecoder().decode(new Uint8Array(chunks.flatMap((chunk) => [...chunk])))

describe('ReadableStream from Zig (napi.ReadableStream)', () => {
  test('a ReadableStream that reads every item, then closes', async () => {
    const stream = addon.countStream(5)
    assert.ok(stream instanceof ReadableStream)
    assert.deepEqual(await readAll(stream), [0, 1, 2, 3, 4])
    assert.deepEqual(await readAll(addon.countStream(0)), [])
  })

  test('byte chunks, and an error errors the stream in order', async () => {
    const chunks = await readAll(addon.upperStream('hello from zig', 4))
    assert.ok(chunks.every((chunk) => chunk instanceof Uint8Array))
    assert.equal(text(chunks), 'HELLO FROM ZIG')

    const reader = addon.upperStream('hello! world', 3).getReader()
    assert.equal(text([(await reader.read()).value]), 'HEL')
    await assert.rejects(reader.read(), { code: 'BadChunk' })
    await assert.rejects(reader.closed, { code: 'BadChunk' })
    assert.throws(() => addon.upperStream('x', 0), { code: 'EmptyChunk' })
  })

  test('the stream pulls up to its highWaterMark ahead of the reader', async () => {
    const stream = addon.countStream(1000, 3)
    await eventually(() => addon.countedSoFar() === 3, 'the queue fills up to the high-water mark')
    for (let i = 0; i < 20; i++) await turn()
    assert.equal(addon.countedSoFar(), 3, 'then the producer waits')
    const reader = stream.getReader()
    assert.deepEqual(await reader.read(), { value: 0, done: false })
    await eventually(() => addon.countedSoFar() === 4, 'a read makes room for one more')
    for (let i = 0; i < 20; i++) await turn()
    assert.equal(addon.countedSoFar(), 4)
    await reader.cancel()

    // highWaterMark 0: only what a read asks for.
    const lazy = addon.countStream(1000, 0).getReader()
    for (let i = 0; i < 20; i++) await turn()
    assert.equal(addon.countedSoFar(), 0, 'nothing is produced before a read')
    assert.deepEqual(await lazy.read(), { value: 0, done: false })
    assert.deepEqual(await lazy.read(), { value: 1, done: false })
    for (let i = 0; i < 20; i++) await turn()
    assert.equal(addon.countedSoFar(), 2)
    await lazy.cancel()
  })

  test('cancel ends the iteration', async () => {
    const reader = addon.countStream(1_000_000, 2).getReader()
    assert.deepEqual(await reader.read(), { value: 0, done: false })
    assert.deepEqual(await reader.read(), { value: 1, done: false })
    await reader.cancel('user cancelled')
    assert.deepEqual(await reader.read(), { value: undefined, done: true })
    const produced = addon.countedSoFar()
    for (let i = 0; i < 20; i++) await turn()
    assert.equal(addon.countedSoFar(), produced, 'nothing runs after the cancel')
    assert.ok(produced <= 5, `produced ${produced}`)
  })

  test('pipes into a WritableStream', async () => {
    const seen = []
    await addon.countStream(6, 2).pipeTo(new WritableStream({ write: (value) => void seen.push(value) }))
    assert.deepEqual(seen, [0, 1, 2, 3, 4, 5])
  })

  test('another ReadableStream class', async () => {
    class Counted extends ReadableStream {}
    const stream = addon.countStreamOf(Counted, 3)
    assert.ok(stream instanceof Counted)
    assert.deepEqual(await readAll(stream), [0, 1, 2])
    assert.throws(() => addon.countStreamOf({}, 3), { name: 'TypeError', message: /not a constructor/ })
  })

  test('steps that wait without a thread; a cancel ends a waiting one', async () => {
    const base = addon.feedWaitingReads()
    const feed = new addon.Feed()
    const reader = feed.stream().getReader()
    const first = reader.read()
    await eventually(() => addon.feedWaitingReads() === base + 1, 'the pull is parked')
    feed.push('a')
    assert.deepEqual(await first, { value: 'a', done: false })
    feed.pushFromThread('b')
    assert.deepEqual(await reader.read(), { value: 'b', done: false })
    // The stream pulls the next one ahead (highWaterMark 1), which waits.
    await eventually(() => addon.feedWaitingReads() === base + 1, 'the pull ahead is parked')
    await reader.cancel(new Error('enough'))
    assert.deepEqual(await reader.read(), { value: undefined, done: true })
    feed.push('late')
    for (let i = 0; i < 10; i++) await turn()
    assert.deepEqual(await reader.read(), { value: undefined, done: true })

    const ended = new addon.Feed()
    const all = readAll(ended.stream(0))
    ended.push('x')
    ended.push('y')
    ended.end()
    assert.deepEqual(await all, ['x', 'y'])
  })

  test('a read waiting on a parked pull keeps the stream alive', async () => {
    // Nothing but the pending read refers to the stream and its reader.
    const feed = new addon.Feed()
    const base = addon.feedWaitingReads()
    const read = feed.stream().getReader().read()
    await eventually(() => addon.feedWaitingReads() === base + 1, 'the pull is parked')
    for (let i = 0; i < 5; i++) {
      gc()
      await turn()
    }
    feed.push('still here')
    assert.deepEqual(await read, { value: 'still here', done: false })
    feed.end()
  })

  test('deinit runs once a stream is over, or once an abandoned one is collected', async () => {
    await collectUntil(() => addon.liveAsyncIterators() === 0, { timeoutMs: 1000 })
    const before = addon.liveAsyncIterators()

    // Cancelled or read to the end, and still referenced: deinit runs
    // without a collection (1.15).
    const kept = []
    for (let i = 0; i < 5; i++) {
      const stream = addon.upperStream('a b c', 2)
      await stream.cancel()
      kept.push(stream)
    }
    const done = addon.upperStream('ab', 1)
    await readAll(done)
    kept.push(done)
    await eventually(() => addon.liveAsyncIterators() <= before, `live=${addon.liveAsyncIterators()} before=${before}`)

    // Dropped before the end, read from or not: deinit runs once the
    // stream is collected.
    const abandoned = 10
    await (async () => {
      for (let i = 0; i < abandoned / 2; i++) await addon.upperStream('a b c', 2).getReader().read()
      for (let i = 0; i < abandoned / 2; i++) addon.upperStream('abc', 1)
    })()
    // Bun's collector scans the native stack conservatively. Collecting
    // between setImmediate turns (as this test did up to 1.18), it kept
    // the last of them alive for good in about 1 run in 100 of this file,
    // and in up to 1 in 3 after other stream tests: always the very last
    // stream, never another. A heap snapshot then shows it with no
    // referrer and no root but the stack scan; creating the streams in a
    // deeper frame or zeroing the dead stack below the test does not
    // release it, while going back to the event loop another way (a timer,
    // as collectUntil does) or Bun.shrink() does: the stale word is in a
    // live native frame of the event loop, out of the test's reach. So one
    // may remain there; V8 scans precisely.
    const slack = runtime === 'bun' ? 1 : 0
    const released = await collectUntil(() => addon.liveAsyncIterators() - before <= slack, { timeoutMs: 2000 })
    assert.ok(released, `${addon.liveAsyncIterators() - before} of ${abandoned} abandoned streams not released`)
    assert.equal(kept.length, 6)
  })
})
