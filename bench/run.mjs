// node run.mjs --zig <path.node> --c <path.node> [--rs-dir <bench/rs>]
//              [--json <file>] [--batches 9] [--batch-ms 50] [--filter <regex>]
//              [--runtime bun]
//
// Runs the same workloads through every implementation that loads and
// prints operations per second (higher is better): the median and the best
// of several timed batches, after a warm-up. Run it with `zig build bench`
// (Node.js) and `zig build bench-bun` (Bun). `--json <file>` also writes the
// raw results, which `table.mjs` turns into the tables in README.md.
//
// `--runtime bun` re-runs this script under Bun (if `bun` is on PATH; it
// is skipped with a message otherwise).
import { createRequire } from 'node:module'
import { parseArgs } from 'node:util'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { spawnSync } from 'node:child_process'
import { cpus, totalmem } from 'node:os'

const require = createRequire(import.meta.url)
const { values: options } = parseArgs({
  options: {
    zig: { type: 'string' },
    c: { type: 'string' },
    'rs-dir': { type: 'string' },
    json: { type: 'string' },
    batches: { type: 'string', default: '9' },
    'batch-ms': { type: 'string', default: '50' },
    'warmup-ms': { type: 'string', default: '200' },
    filter: { type: 'string' },
    runtime: { type: 'string' },
    'zig-version': { type: 'string' },
  },
})

const isBun = typeof globalThis.Bun !== 'undefined'
if (options.runtime === 'bun' && !isBun) {
  // Re-run under Bun with the same arguments, minus `--runtime`.
  const args = process.argv.slice(2).filter((arg, i, all) => arg !== '--runtime' && all[i - 1] !== '--runtime')
  const probe = spawnSync('bun', ['--version'], { encoding: 'utf8' })
  if (probe.error || probe.status !== 0) {
    console.log('bun is not installed: skipping the Bun benchmarks')
    process.exit(0)
  }
  const run = spawnSync('bun', [new URL(import.meta.url).pathname, ...args], { stdio: 'inherit' })
  process.exit(run.status ?? 1)
}

const runtime = isBun ? `Bun ${Bun.version}` : `Node.js ${process.version}`

// --- implementations ---------------------------------------------------------

const js = {
  add: (a, b) => (a + b) | 0,
  greet: (name) => `Hello, ${name}!`,
  sumArray: (values) => {
    let total = 0
    for (let i = 0; i < values.length; i++) total += values[i]
    return total
  },
  makeArray: (count) => {
    const values = new Array(count)
    for (let i = 0; i < count; i++) values[i] = i * 0.5
    return values
  },
  sumBuffer: (buffer) => {
    let total = 0
    for (let i = 0; i < buffer.length; i++) total = (total + buffer[i]) >>> 0
    return total
  },
  midpoint: (a, b) => ({ x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 }),
  fib: function fib(n) {
    return n < 2 ? n : fib(n - 1) + fib(n - 2)
  },
  Counter: class Counter {
    constructor(start) {
      this.value = start
    }
    inc() {
      this.value = (this.value + 1) | 0
      return this.value
    }
  },
  utf8Length: (text) => Buffer.byteLength(text, 'utf8'),
  // Equal to the native ASCII upper-casing for the benchmark's text, which
  // has no lower-case letters outside ASCII.
  upperAscii: (text) => text.toUpperCase(),
  sumFloat64: (values) => {
    let total = 0
    for (let i = 0; i < values.length; i++) total += values[i]
    return total
  },
  Particle: class Particle {
    constructor(x, y, z) {
      this.x = x
      this.y = y
      this.z = z
    }
  },
  summarizeOrders: (orders) => {
    const summary = { orders: orders.length, items: 0, total: 0 }
    for (const order of orders) {
      for (const item of order.items) {
        summary.items += item.qty
        summary.total += item.qty * item.price
      }
    }
    return summary
  },
  makeOrders: (count) => {
    const orders = []
    for (let i = 0; i < count; i++) {
      const items = []
      for (let j = 0; j < 3; j++) items.push({ sku: `sku-${i}-${j}`, qty: j + 1, price: i + 0.5 })
      orders.push({ id: i, customer: { name: `customer ${i}`, email: `c${i}@example.com` }, items, tags: ['new', 'priority'] })
    }
    return orders
  },
  range: async function* range(limit) {
    for (let i = 0; i < limit; i++) yield i
  },
  countTo: function* countTo(limit) {
    for (let i = 0; i < limit; i++) yield i
  },
  tally: () => {
    let total = 0
    return new WritableStream({
      write(n) {
        total += n
      },
    })
  },
  doubler: () =>
    new TransformStream({
      transform(n, controller) {
        controller.enqueue(n * 2)
      },
    }),
}

const implementations = { 'plain JS': js }
const load = (label, file) => {
  try {
    implementations[label] = require(resolve(file))
  } catch (error) {
    console.error(`${label}: could not load ${file}: ${error.message}`)
  }
}
if (options.zig && existsSync(options.zig)) load('napi-zig', options.zig)
if (options.c && existsSync(options.c)) load('C (Node-API)', options.c)
let rsVersion = null
if (options['rs-dir']) {
  // cargo names the library for the platform, not `.node`: load it directly.
  const file = { win32: 'bench_rs.dll', darwin: 'libbench_rs.dylib' }[process.platform] ?? 'libbench_rs.so'
  const library = resolve(options['rs-dir'], 'target', 'release', file)
  if (existsSync(library)) {
    try {
      const module = { exports: {} }
      process.dlopen(module, library)
      implementations['napi-rs'] = module.exports
    } catch (error) {
      console.error(`napi-rs: could not load ${library}: ${error.message}`)
    }
    rsVersion = lockedVersion(resolve(options['rs-dir'], 'Cargo.lock'), 'napi')
  }
}

function lockedVersion(lockfile, name) {
  if (!existsSync(lockfile)) return null
  const match = readFileSync(lockfile, 'utf8').match(new RegExp(`name = "${name}"\\nversion = "([^"]+)"`))
  return match?.[1] ?? null
}

// --- inputs --------------------------------------------------------------------

const array = Array.from({ length: 1000 }, (_, i) => i * 0.5)
const million = js.makeArray(1_000_000)
const smallBuffer = Buffer.alloc(64, 7)
const buffer = Buffer.alloc(64 * 1024, 7)
const pointA = { x: 1, y: 2 }
const pointB = { x: 3, y: 4 }
// 64 KiB of UTF-8: ASCII mixed with 2-, 3- and 4-byte characters.
const text = (() => {
  const piece = 'The quick brown fox jumps over the lazy dog - 日本語のテキスト, ∑ ≠ ∞, 🚀🦊 ok. '
  let out = ''
  while (Buffer.byteLength(out + piece) <= 64 * 1024) out += piece
  return out
})()
const textBytes = Buffer.byteLength(text)
const floats = Float64Array.from({ length: 8192 }, (_, i) => i * 0.25 + 1 / (i + 1))
const orders = js.makeOrders(100)
const ordersSummary = js.summarizeOrders(orders)

const parallel = (count, start) => () => {
  const promises = new Array(count)
  for (let i = 0; i < count; i++) promises[i] = start()
  return Promise.all(promises)
}

function callsFromThread(m, count) {
  return new Promise((resolve) => {
    let seen = 0
    m.callFromThread(count, (i) => {
      if (i !== seen++) throw new Error(`out of order: ${i}`)
      if (seen === count) resolve(seen)
    })
  })
}

// Writes 0 ... count - 1 to a sink, one `await writer.write()` at a time.
async function writeLoop(m, count) {
  const writer = m.tally().getWriter()
  for (let i = 0; i < count; i++) await writer.write(i)
  await writer.close()
  return count
}

// 0 ... count - 1 as a ReadableStream.
function numbers(count) {
  let i = 0
  return new ReadableStream({
    pull(controller) {
      controller.enqueue(i++)
      if (i === count) controller.close()
    },
  })
}

// Pipes 0 ... count - 1 through a duplex and sums what comes out.
async function sumThrough(duplex, count) {
  let total = 0
  for await (const n of numbers(count).pipeThrough(duplex)) total += n
  return total
}

async function sumRange(m, limit) {
  let total = 0
  for await (const n of m.range(limit)) total += n
  return total
}

function sumCount(iterable) {
  let total = 0
  for (const n of iterable) total += n
  return total
}

async function sumAsync(iterable) {
  let total = 0
  for await (const n of iterable) total += n
  return total
}

// --- workloads -----------------------------------------------------------------
//
// `run(m, state)` does one operation (returning a promise for async ones);
// `scale` is how many units one operation stands for (e.g. 10000 callbacks),
// so that the reported rate is per unit. `expected` (or `check`) validates
// one result before timing. `native: true` leaves out plain JS.

const workloads = [
  { group: 'Calls and conversions', name: 'add(1, 2)', note: 'call overhead', run: (m) => m.add(1, 2), expected: 3 },
  { name: "greet('napi-zig')", note: 'short string in, string out', run: (m) => m.greet('napi-zig'), expected: 'Hello, napi-zig!' },
  { name: 'midpoint(a, b)', note: 'objects in, object out', run: (m) => m.midpoint(pointA, pointB).x, expected: 2 },
  { name: 'sumArray(1000 numbers)', note: 'array conversion', run: (m) => m.sumArray(array), expected: 249750 },
  { name: 'sumArray(1M numbers)', note: 'large array in', run: (m) => m.sumArray(million), expected: 249999750000 },
  {
    name: 'makeArray(1M)',
    note: 'large array out',
    run: (m) => m.makeArray(1_000_000),
    check: (a) => a.length === 1_000_000 && a[999_999] === 499999.5,
  },
  { name: 'fib(25)', note: 'CPU-bound', run: (m) => m.fib(25), expected: 75025 },
  {
    name: 'counter.inc()',
    note: 'method call on a class instance',
    setup: (m) => new m.Counter(0),
    run: (m, counter) => counter.inc() > 0,
    expected: true,
  },
  { group: 'Binary data', name: 'sumBuffer(64 B)', note: 'zero-copy Buffer', run: (m) => m.sumBuffer(smallBuffer), expected: 7 * 64 },
  { name: 'sumBuffer(64 KiB)', note: 'a tight loop over bytes', run: (m) => m.sumBuffer(buffer), expected: 7 * 64 * 1024 },
  {
    name: 'sumBufferScalar(64 KiB)',
    note: 'the same loop without @Vector (napi-zig only)',
    only: 'napi-zig',
    run: (m) => m.sumBufferScalar(buffer),
    expected: 7 * 64 * 1024,
  },
  {
    name: 'sumFloat64(8192 doubles)',
    note: 'zero-copy Float64Array, ordered sum',
    run: (m) => m.sumFloat64(floats),
    expected: js.sumFloat64(floats),
  },
  {
    group: 'Strings',
    name: 'utf8Length(64 KiB)',
    note: 'large UTF-8 string in (multi-byte)',
    run: (m) => m.utf8Length(text),
    expected: textBytes,
  },
  {
    name: 'upperAscii(64 KiB)',
    note: 'large UTF-8 string in and out',
    run: (m) => m.upperAscii(text),
    expected: js.upperAscii(text),
  },
  {
    group: 'Objects and classes',
    name: 'new Particle(x, y, z)',
    note: 'class construction + GC/finalization churn',
    run: (m) => new m.Particle(1, 2, 3),
    check: (p) => typeof p === 'object',
  },
  {
    name: 'summarizeOrders(100 orders)',
    note: 'nested objects and arrays in',
    run: (m) => m.summarizeOrders(orders),
    check: (s) => s.orders === ordersSummary.orders && s.items === ordersSummary.items && s.total === ordersSummary.total,
  },
  {
    name: 'makeOrders(100)',
    note: 'nested objects and arrays out',
    run: (m) => m.makeOrders(100),
    check: (o) => JSON.stringify(o) === JSON.stringify(orders),
  },
  {
    group: 'Async and threads',
    name: 'await addAsync(1, 2)',
    note: 'one task round trip at a time (napi-rs: AsyncTask)',
    native: true,
    async: true,
    run: (m) => m.addAsync(1, 2),
    expected: 3,
  },
  {
    name: 'await addAsyncFn(1, 2)',
    note: 'the same as a napi-rs `async fn` (tokio)',
    only: 'napi-rs',
    async: true,
    run: (m) => m.addAsyncFn(1, 2),
    expected: 3,
  },
  {
    name: '100 x addAsync(1, 2)',
    note: 'tasks in flight together, per task',
    native: true,
    async: true,
    scale: 100,
    run: (m) => parallel(100, () => m.addAsync(1, 2))().then((r) => r.length),
    expected: 100,
  },
  {
    name: '100 x addAsyncFn(1, 2)',
    note: 'the same as a napi-rs `async fn`, per task',
    only: 'napi-rs',
    async: true,
    scale: 100,
    run: (m) => parallel(100, () => m.addAsyncFn(1, 2))().then((r) => r.length),
    expected: 100,
  },
  {
    name: '8 x fibAsync(25)',
    note: 'CPU-bound tasks on the pool, per task',
    native: true,
    async: true,
    scale: 8,
    run: (m) => parallel(8, () => m.fibAsync(25))().then((r) => r[7]),
    expected: 75025,
  },
  {
    name: 'callFromThread(10000, cb)',
    note: 'thread-safe function calls from a native thread, per call',
    native: true,
    async: true,
    scale: 10000,
    uses: 'callFromThread',
    run: (m) => callsFromThread(m, 10000),
    expected: 10000,
  },
  {
    name: 'for await (range(1000))',
    note: 'async iterator, each step off the JS thread, per item',
    async: true,
    scale: 1000,
    uses: 'range',
    run: (m) => sumRange(m, 1000),
    expected: 499500,
  },
  {
    name: 'for await (new RangeGen(1000))',
    note: 'the same through an async generator class (napi-zig only), per item',
    async: true,
    scale: 1000,
    uses: 'RangeGen',
    run: (m) => sumAsync(new m.RangeGen(1000)),
    expected: 499500,
  },
  {
    group: 'Streams',
    name: 'await writer.write(n) x 1000',
    note: 'napi.Sink, each write on the pool (JS: a WritableStream), per chunk',
    async: true,
    scale: 1000,
    uses: 'tally',
    run: (m) => writeLoop(m, 1000),
    expected: 1000,
  },
  {
    name: 'pipeThrough(doubler()) x 1000',
    note: 'transform napi.Duplex, each step on the pool (JS: a TransformStream), per chunk',
    async: true,
    scale: 1000,
    uses: 'doubler',
    run: (m) => sumThrough(m.doubler(), 1000),
    expected: 999000,
  },
  {
    name: 'pipeThrough(echo()) x 1000',
    note: 'concurrent napi.Duplex, reads and writes on two pool threads (napi-zig only), per chunk',
    async: true,
    scale: 1000,
    uses: 'echo',
    run: (m) => sumThrough(m.echo(), 1000),
    expected: 499500,
  },
  {
    group: 'Iterators',
    name: 'for (countTo(1000))',
    note: 'sync iterator (napi.Iterator; JS: function*), per item',
    scale: 1000,
    uses: 'countTo',
    run: (m) => sumCount(m.countTo(1000)),
    expected: 499500,
  },
  {
    name: 'for (new CountGen(1000))',
    note: 'the same through a sync generator class (napi-zig only), per item',
    scale: 1000,
    uses: 'CountGen',
    run: (m) => sumCount(new m.CountGen(1000)),
    expected: 499500,
  },
]

// --- measurement ---------------------------------------------------------------

const batches = Number(options.batches)
const batchNs = Number(options['batch-ms']) * 1e6
const warmupNs = Number(options['warmup-ms']) * 1e6
const now = () => process.hrtime.bigint()
// Lets the event loop turn: deferred finalizers and other queued work run
// (and are paid for) inside the batch that caused them.
const turn = () => new Promise((resolve) => setImmediate(resolve))
// Results are stored here so that the JIT cannot drop the calls.
export let sink

async function timeBatch(workload, impl, state, count) {
  const start = now()
  if (workload.async) {
    for (let i = 0; i < count; i++) sink = await workload.run(impl, state)
  } else {
    for (let i = 0; i < count; i++) sink = workload.run(impl, state)
  }
  await turn()
  return Number(now() - start)
}

async function measure(workload, impl, state) {
  // Warm up (lets the JIT settle), then find a batch size that takes
  // about `batch-ms`.
  let count = 1
  const warmupEnd = now() + BigInt(warmupNs)
  while (now() < warmupEnd) await timeBatch(workload, impl, state, count)
  for (;;) {
    const ns = await timeBatch(workload, impl, state, count)
    if (ns >= batchNs) break
    count = ns < batchNs / 16 ? count * 8 : Math.ceil((count * batchNs) / Math.max(ns, 1))
  }
  const rates = []
  for (let i = 0; i < batches; i++) {
    const ns = await timeBatch(workload, impl, state, count)
    rates.push(((workload.scale ?? 1) * count * 1e9) / ns)
  }
  rates.sort((a, b) => a - b)
  return { median: rates[rates.length >> 1], best: rates[rates.length - 1], worst: rates[0], batch: count }
}

const filter = options.filter ? new RegExp(options.filter) : null
const results = []
for (const workload of workloads) {
  if (filter && !filter.test(workload.name)) continue
  const row = { group: workload.group, name: workload.name, note: workload.note, results: {} }
  for (const [label, impl] of Object.entries(implementations)) {
    if (workload.only && workload.only !== label) continue
    if (workload.native && label === 'plain JS') continue
    const fn = workload.uses ?? workload.run.toString().match(/m\.(\w+)/)?.[1]
    if (fn && !(fn in impl)) continue
    try {
      const state = workload.setup?.(impl)
      const actual = await workload.run(impl, state)
      const ok = workload.check ? workload.check(actual) : actual === workload.expected
      if (!ok) throw new Error(`got ${String(actual).slice(0, 80)}, expected ${String(workload.expected).slice(0, 80)}`)
      row.results[label] = await measure(workload, impl, state)
    } catch (error) {
      console.error(`${label} ${workload.name}: ${error.message}`)
      row.results[label] = { error: error.message }
    }
  }
  results.push(row)
}

// --- report --------------------------------------------------------------------

function version(command, args) {
  const result = spawnSync(command, args, { encoding: 'utf8' })
  return result.status === 0 ? result.stdout.trim() : null
}

const meta = {
  runtime,
  platform: `${process.platform}-${process.arch}`,
  cpu: cpus()[0]?.model.trim(),
  cores: cpus().length,
  memoryGiB: Math.round(totalmem() / 2 ** 30),
  zig: options['zig-version'] ?? version('zig', ['version']),
  rustc: implementations['napi-rs'] ? version('rustc', ['--version'])?.split(' ')[1] : null,
  napiRs: rsVersion,
  batches,
  batchMs: Number(options['batch-ms']),
  date: new Date().toISOString().slice(0, 10),
  implementations: Object.keys(implementations),
}

if (options.json) {
  writeFileSync(options.json, JSON.stringify({ meta, results }, null, 2) + '\n')
}

const format = (ops) =>
  ops >= 1e9 ? `${(ops / 1e9).toFixed(2)}G` : ops >= 1e6 ? `${(ops / 1e6).toFixed(1)}M` : ops >= 1e3 ? `${(ops / 1e3).toFixed(1)}k` : ops.toFixed(0)
const labels = meta.implementations
console.log(`${runtime}, ${meta.platform}, ${meta.cpu} x${meta.cores}; zig ${meta.zig}` + (meta.napiRs ? `, napi-rs ${meta.napiRs}` : ''))
console.log(`operations per second, median (best) of ${batches} batches of ~${meta.batchMs} ms; higher is better\n`)
console.log(`| Workload | ${labels.join(' | ')} |`)
console.log(`| --- | ${labels.map(() => '---:').join(' | ')} |`)
for (const row of results) {
  const cells = labels.map((label) => {
    const r = row.results[label]
    if (!r) return '-'
    if (r.error) return 'error'
    return `${format(r.median)} (${format(r.best)})`
  })
  console.log(`| \`${row.name}\` - ${row.note} | ${cells.join(' | ')} |`)
}
