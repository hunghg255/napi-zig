import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import { addon, collectUntil } from '../load.mjs'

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
