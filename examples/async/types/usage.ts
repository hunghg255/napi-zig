// Type-level test: this file must compile against the generated index.d.ts.
import * as addon from 'async'
import type { Owned, Range } from 'async'

export const fib: Promise<number> = addon.fibAsync(10)
export const shout: Promise<string> = addon.shoutAsync('a', 2)
export const stats: Promise<Range> = addon.statsAsync([1, 2])
export const spun: Promise<number> = addon.spin(10, new AbortController().signal)
addon.spin(10)
export const spinningNow: number = addon.spinning()
// An aborted task's result is released, never converted (1.13).
export const owned: Promise<Owned> = addon.ownedAsync(8, new AbortController().signal)
export const ownedSize: Promise<number> = owned.then((o) => addon.blobSize(o.blob) + o.bytes.length + (o.spare ? addon.blobSize(o.spare) : 0))
// @ts-expect-error a buffer is not a blob handle
owned.then((o) => addon.blobSize(o.bytes))
// Async work that returns napi.Poll: still a Promise of the ready value.
export const latched: Promise<number> = addon.latchWait(0, AbortSignal.timeout(10))
export const latchedText: Promise<string> = addon.latchText(0, 'v=')
export const doubled: Promise<number> = addon.doubleLater(Promise.resolve(1))
export const settled: Promise<number> = addon.resolvedWith(1)
addon.countdown(3, (remaining: number, label: string) => void [remaining, label])
// Thread-safe functions whose result is waited for (1.8).
export const answers: Promise<number> = addon.sumAnswers(3, (i: number) => i * 2)
export const awaited: Promise<number> = addon.sumAnswers(3, async (i: number) => i * 2)
export const rewritten: Promise<string> = addon.rewriteAsync('a', (s: string) => s.toUpperCase())
addon.reportFrom(true, (err: Error | null, n: number) => void [err, n])
addon.echoLater({ any: 'value' }, (value: unknown) => void value)
// Handles used after their env is gone, and napi.InstanceData(T) (#35).
addon.holdCaptured({ any: 'value' })
addon.holdCallback((n: number, text: string) => void [n, text])
addon.holdStreamReader(new ReadableStream<string>())
export const late: addon.LateUse = addon.useHeldLate()
export const lateCall: string | null | undefined = late.call
export const heldBack: unknown = addon.takeHeld()
const waitMode: addon.WaitMode = 'poll'
addon.waitOnCall(waitMode, () => new Promise<number>(() => {}))
export const lateWait: string | null = addon.lateWaitResult()
export const latePoll: Promise<string> = addon.pollLateCall()
export const envHit: [string, number] = addon.envHit()
addon.envReset('label')
export const envTaken: number | null = addon.envTake()
export const envCounted: number = addon.envCount(1)
// @ts-expect-error envCount takes a number
addon.envCount('1')
// @ts-expect-error a reader of strings
addon.holdStreamReader(new ReadableStream<Uint8Array>())
// @ts-expect-error the answer must be a number
addon.sumAnswers(3, (i: number) => String(i))

// @ts-expect-error not an AbortSignal
addon.spin(10, 'now')
// @ts-expect-error the callback receives (number, string)
addon.countdown(3, (remaining: string) => remaining)

// AsyncIterator
export const squares: AsyncIterableIterator<number> = addon.squares(3)
export const chunks: AsyncIterableIterator<string> = addon.upperChunks('abc', 1)
export async function consume(): Promise<number[]> {
  const out: number[] = []
  for await (const n of addon.squares(3, 10)) out.push(n)
  return out
}
// @ts-expect-error items are numbers
export const wrongItems: AsyncIterableIterator<string> = addon.squares(3)

// deinit once the iteration is over (1.15)
export const probed: AsyncIterableIterator<number> = addon.probe(3, null, null, 1)
export const probedStream: ReadableStream<number> = addon.probeStream(3)
export const probeDeinits: number = addon.probeDeinits()
// Read-ahead
export const counted: AsyncIterableIterator<number> = addon.countTo(10, 4)
// A ReadableStream made in Zig (napi.ReadableStream, 1.11)
export const countStream: ReadableStream<number> = addon.countStream(10, 2)
export const lazyStream: ReadableStream<number> = addon.countStream(10)
export const byteStream: ReadableStream<Uint8Array> = addon.upperStream('abc', 1)
export const subclassStream: ReadableStream<number> = addon.countStreamOf(ReadableStream, 3)
export const feedStream: ReadableStream<string> = new addon.Feed().stream(0)
// @ts-expect-error items are numbers
export const wrongStream: ReadableStream<string> = addon.countStream(3)
// @ts-expect-error a class is expected
addon.countStreamOf({}, 3)

addon.countdownPooled(2, (remaining: number, label: string) => void [remaining, label])

// Sink: a WritableStream of bytes
const tally = new addon.Tally()
export const sink: WritableStream<Uint8Array> = tally.sink(4)
export async function writeAll(): Promise<number> {
  const writer = sink.getWriter()
  await writer.write(new Uint8Array([1, 2]))
  await writer.close()
  return tally.bytes()
}
// @ts-expect-error the sink takes bytes
sink.getWriter().write(42)

// Duplex: bytes in, lines out
export const pair: { readable: ReadableStream<string>; writable: WritableStream<Uint8Array> } = addon.lineSplitter()
export const lines: ReadableStream<string> = new ReadableStream<Uint8Array>().pipeThrough(addon.lineSplitter())
// @ts-expect-error lines are strings
export const wrongLines: ReadableStream<number> = addon.lineSplitter().readable

// A concurrent duplex has the same shape: strings both ways here.
export const socket: { readable: ReadableStream<string>; writable: WritableStream<string> } = addon.pipe(4, 0)
export const pipeCounters: number = addon.pipeStats().maxHeld + addon.pipeStats().taken + addon.pipeStats().aborts
// @ts-expect-error a pipe carries strings
addon.pipe().writable.getWriter().write(new Uint8Array(1))
// A channel waits without a pool thread (napi.Poll); in JS it is the same pair.
export const channel: { readable: ReadableStream<string>; writable: WritableStream<string> } = addon.channel(4, 0)
export const channelCounters: number = addon.channelStats().waitingReads + addon.channelStats().waitingWrites + addon.channelStats().aborts
// @ts-expect-error a channel carries strings
addon.channel().writable.getWriter().write(new Uint8Array(1))
// Async iterators and sinks that wait without a pool thread look the same
// in JS as those that block.
const feed = new addon.Feed()
feed.push('a')
export const fed: AsyncIterableIterator<string> = feed.reader(2)
export const feedWaiting: number = addon.feedWaitingReads()
// @ts-expect-error a feed carries strings
feed.push(1)
const outbox = new addon.Outbox(1)
export const outboxSink: WritableStream<string> = outbox.sink()
export const taken: string | null = outbox.take()
export const outboxCounters: number = addon.outboxStats().waitingWrites + addon.outboxStats().waitingCloses + addon.outboxStats().aborts
// A JS ReadableStream read from Zig (napi.ReadableStreamReader, 1.9).
export const byteCount: Promise<{ total?: number; chunks?: number }> = addon.countBytes(new ReadableStream<Uint8Array>())
export const joined: Promise<string> = addon.joinStrings(new ReadableStream<string>())
export const firstOnes: Promise<number> = addon.readFirst(new ReadableStream<Uint8Array>(), 2, 'enough')
// @ts-expect-error a ReadableStream of strings is not one of bytes
addon.countBytes(new ReadableStream<string>())
const streamCounter = new addon.StreamCounter(new ReadableStream<Uint8Array>())
export const closing: Promise<void> = streamCounter.close()
export const streamEnded: boolean = streamCounter.ended()
// throw() on an async iterator, and an async generator class (1.12).
export const retried: Promise<IteratorResult<number>> = addon.retrying(3).throw!(new Error('again'))
const inbox = new addon.Inbox(1)
inbox.push('hello')
export const message: Promise<IteratorResult<string, number | undefined>> = inbox.next('> ')
export const dropped: Promise<IteratorResult<string, number | undefined>> = inbox.return('why')
export const survived: Promise<IteratorResult<string, number | undefined>> = inbox.throw(new Error('x'))
export const selfIterator: addon.Inbox = inbox[Symbol.asyncIterator]()
export const inboxParked: boolean = inbox.parked()
export async function readInbox(): Promise<string[]> {
  const seen: string[] = []
  for await (const m of new addon.Inbox()) seen.push(m)
  return seen
}
// @ts-expect-error next takes a prefix string
inbox.next(1)
// napi.Latch and napi.Channel (1.15).
const gate = new addon.Gate()
export const gateValue: Promise<number> = gate.wait()
export const gateBlocked: Promise<number> = gate.waitBlocking(10)
export const gateOpened: boolean = gate.open(1)
export const gateCurrent: number | null = gate.current()
// (Blocking on the JS thread throws WouldDeadlock; typed all the same, 1.16.)
export const gateHere = (): number => gate.waitHere(1)
export async function readTicks(): Promise<addon.Tick[]> {
  const seen: addon.Tick[] = []
  for await (const tick of addon.ticks(3, 2, 1)) seen.push(tick)
  return seen
}
export const tickProducers: number = addon.tickProducers()
const mailbox = new addon.Mailbox(2)
mailbox.send('a')
export const sentLater: Promise<void> = mailbox.sendLater('b')
export const letters: AsyncIterableIterator<string> = mailbox.messages()
export const letterStream: ReadableStream<string> = mailbox.stream()
export const collected: Promise<string[]> = mailbox.collect()
export const sendHere = (): void => mailbox.sendHere('c')
export const readHere = (): string | null => mailbox.readHere()
// @ts-expect-error a mailbox carries strings
mailbox.send(1)

// napi.Result (1.23): typed as the value.
export const parsed: Promise<number> = addon.parseAsync('42')
export const jobSum: Promise<number> = addon.ownedJobAsync('ab', false, null)
export const parsedNow: number = addon.parseSync('42')
export const nothing: Promise<void> = addon.maybeFail(false)
