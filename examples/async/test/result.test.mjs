import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, collectUntil } from '../load.mjs'

describe('napi_task_owned on a type of the addon (1.23)', () => {
  test('the task releases what it owns when it resolves or rejects', async () => {
    const before = addon.liveJobs()
    assert.equal(await addon.ownedJobAsync('ab', false, null), 97 + 98)
    await assert.rejects(addon.ownedJobAsync('ab', true, null), { code: 'JobFailed' })
    assert.equal(addon.liveJobs(), before)
  })

  test('and when a signal aborts it', async () => {
    const before = addon.liveJobs()
    const controller = new AbortController()
    const promise = addon.ownedJobAsync('abc', false, controller.signal)
    controller.abort(new Error('stop'))
    await assert.rejects(promise, { message: 'stop' })
    // The work may still be running: the task ends, and releases the
    // job, when it is done.
    for (let i = 0; i < 200 && addon.liveJobs() !== before; i++) await new Promise((r) => setTimeout(r, 5))
    assert.equal(addon.liveJobs(), before)
  })
})

describe('napi.Result: rejections with a message and a code (1.23)', () => {
  test('a task resolves with .ok', async () => {
    assert.equal(await addon.parseAsync('42'), 42)
  })

  test('a task rejects with .err: message, code and class', async () => {
    await assert.rejects(addon.parseAsync('4x2'), (err) => {
      assert.ok(err instanceof Error)
      assert.equal(err.constructor, Error)
      assert.equal(err.message, "Parse '4x2' failed: InvalidCharacter")
      assert.equal(err.code, 'GenericFailure')
      return true
    })
    await assert.rejects(addon.parseAsync('0'), { name: 'RangeError', code: 'ERR_ZERO', message: 'zero is not allowed' })
  })

  test('an error without a code has no code property', async () => {
    await assert.rejects(addon.maybeFail(false), (err) => {
      assert.equal(err.message, 'no code here')
      assert.equal('code' in err, false)
      return true
    })
    // A Zig error of the work function still rejects as before.
    await assert.rejects(addon.maybeFail(true), { message: 'Unlucky', code: 'Unlucky' })
  })

  test('returned from a function, .err is thrown', () => {
    assert.equal(addon.parseSync('7'), 7)
    assert.throws(() => addon.parseSync(''), { name: 'Error', code: 'GenericFailure', message: "Parse '' failed: InvalidCharacter" })
    assert.throws(() => addon.parseSync('0'), { name: 'RangeError', code: 'ERR_ZERO' })
  })
})

describe('a result whose conversion fails is released (1.23)', () => {
  test('the fields of a struct after the one that failed', async () => {
    const before = addon.liveBlobs()
    await assert.rejects(addon.halfConverted(2n ** 60n), { name: 'RangeError' })
    // `first` was handed to JS (collected later); `rest` and `tail` never
    // were, and are released at once.
    // (At most: under Bun other files' blobs may be finalized meanwhile.)
    assert.ok(addon.liveBlobs() <= before + 1, `live blobs: ${addon.liveBlobs()}, before: ${before}`)
    assert.ok(await collectUntil(() => addon.liveBlobs() <= before), `live blobs: ${addon.liveBlobs()}, before: ${before}`)
    const ok = await addon.halfConverted(5)
    assert.equal(ok.n, 5)
    assert.equal(addon.blobSize(ok.tail), 4)
  })

  test('the elements of a slice after the one that failed', async () => {
    const before = addon.liveBlobs()
    await assert.rejects(addon.halfConvertedList(), { code: 'GenericFailure', message: 'element 1 failed' })
    // (At most: under Bun other files' blobs may be finalized meanwhile.)
    assert.ok(addon.liveBlobs() <= before + 1, `live blobs: ${addon.liveBlobs()}, before: ${before}`)
    assert.ok(await collectUntil(() => addon.liveBlobs() <= before), `live blobs: ${addon.liveBlobs()}, before: ${before}`)
  })
})
