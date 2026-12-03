// node bench/fairness.mjs [--rounds 15] [--ms 150] [--filter <regex>] [--stat-loops 1]
//                         <label>=<bench_zig.node> [<label>=<bench_zig.node> ...]
//
// How much of the event loop the async iterators and streams leave to other
// I/O: an `fs.stat` loop (one call at a time) runs next to 0, 1 and 4 loops
// over a stream or iterator of the bench addon, and both rates are counted
// (ops per second; `--stat-loops 4`: four `fs.stat` loops at once, which
// need as many pool threads). Several builds of the addon (e.g. two releases) are
// loaded into one process and measured in alternation, round after round,
// so that a noisy machine slows them alike; the medians are printed.
// Runs under Bun too (`bun bench/fairness.mjs ...`). Build the addon with
// `zig build bench -- --filter none` and find bench_zig.node in .zig-cache.
import { createRequire } from 'node:module'
import { parseArgs } from 'node:util'
import { stat } from 'node:fs'

const require = createRequire(import.meta.url)
const { values: options, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    rounds: { type: 'string', default: '15' },
    ms: { type: 'string', default: '150' },
    filter: { type: 'string' },
    'stat-loops': { type: 'string', default: '1' },
  },
})
const rounds = Number(options.rounds)
const windowMs = Number(options.ms)
const statLoops = Number(options['stat-loops'])
const builds = positionals.map((arg) => {
  const at = arg.indexOf('=')
  return { label: arg.slice(0, at), m: require(arg.slice(at + 1)) }
})
const runtime = typeof Bun !== 'undefined' ? `Bun ${Bun.version}` : `Node.js ${process.version}`
const batch = 100

function numbers(count) {
  let i = 0
  return new ReadableStream({
    pull(controller) {
      controller.enqueue(i++)
      if (i === count) controller.close()
    },
  })
}

async function drain(iterable, run) {
  for await (const _ of iterable) {
    if (!run.on) break
    run.items++
  }
}

// One loop of a workload: batches of `batch` items until stopped.
const workloads = {
  range: async (m, run) => {
    while (run.on) await drain(m.range(batch), run)
  },
  RangeGen: async (m, run) => {
    while (run.on) await drain(new m.RangeGen(batch), run)
  },
  rangeStream: async (m, run) => {
    while (run.on) await drain(m.rangeStream(batch), run)
  },
  tally: async (m, run) => {
    while (run.on) {
      const writer = m.tally().getWriter()
      for (let i = 0; i < batch && run.on; i++) {
        await writer.write(i)
        run.items++
      }
      await writer.close()
    }
  },
  doubler: async (m, run) => {
    while (run.on) await drain(numbers(batch).pipeThrough(m.doubler()), run)
  },
  echo: async (m, run) => {
    while (run.on) await drain(numbers(batch).pipeThrough(m.echo()), run)
  },
}

function statLoop(run) {
  return new Promise((resolve) => {
    const next = () => {
      if (!run.on) return resolve()
      stat(import.meta.dirname, (err) => {
        if (err) throw err
        run.items++
        next()
      })
    }
    next()
  })
}

async function measure(m, workload, loops, withStat) {
  const runs = Array.from({ length: loops }, () => ({ on: true, items: 0 }))
  const statRun = { on: withStat, items: 0 }
  const done = runs.map((run) => workloads[workload](m, run))
  if (withStat) for (let i = 0; i < statLoops; i++) done.push(statLoop(statRun))
  const start = performance.now()
  await new Promise((resolve) => setTimeout(resolve, windowMs))
  const seconds = (performance.now() - start) / 1000
  for (const run of runs) run.on = false
  statRun.on = false
  const items = runs.reduce((sum, run) => sum + run.items, 0)
  const stats = statRun.items
  await Promise.all(done)
  await new Promise((resolve) => setTimeout(resolve, 10))
  return { items: items / seconds, stats: stats / seconds }
}

const cases = [{ name: statLoops === 1 ? 'fs.stat alone' : `fs.stat x${statLoops} alone`, workload: 'range', loops: 0, stat: true, show: 'stats' }]
for (const workload of Object.keys(workloads)) {
  cases.push({ name: `${workload} alone`, workload, loops: 1, stat: false, show: 'items' })
  cases.push({ name: `${workload} x1 + stat`, workload, loops: 1, stat: true, show: 'both' })
  // (Four `echo`s can deadlock a pool of four threads: each blocks a pool
  // thread in a step that waits for its other side.)
  const many = workload === 'echo' ? 2 : 4
  cases.push({ name: `${workload} x${many} + stat`, workload, loops: many, stat: true, show: 'both' })
}
const selected = options.filter ? cases.filter((c) => new RegExp(options.filter).test(c.name)) : cases

const samples = new Map()
const key = (c, b, what) => `${c.name}|${b.label}|${what}`
const push = (k, v) => (samples.has(k) ? samples.get(k) : samples.set(k, []).get(k)).push(v)

for (const c of selected) {
  for (const b of builds) {
    if (process.env.FAIR_DEBUG) process.stderr.write(`warm-up: ${c.name} ${b.label}\n`)
    await measure(b.m, c.workload, c.loops, c.stat)
  }
}
for (let round = 0; round < rounds; round++) {
  for (const c of selected) {
    const order = round % 2 === 0 ? builds : [...builds].reverse()
    for (const b of order) {
      if (process.env.FAIR_DEBUG) process.stderr.write(`${c.name} ${b.label}\n`)
      const r = await measure(b.m, c.workload, c.loops, c.stat)
      push(key(c, b, 'items'), r.items)
      push(key(c, b, 'stats'), r.stats)
    }
  }
  process.stderr.write(`round ${round + 1}/${rounds}\r`)
}

const median = (values) => {
  const sorted = [...values].sort((a, b) => a - b)
  const mid = sorted.length >> 1
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
}
const fmt = (v) => (v >= 1000 ? `${(v / 1000).toFixed(1)}k` : v.toFixed(0))
console.log(`${runtime}, ${rounds} rounds of ${windowMs} ms, medians (stream items/s, fs.stat calls/s)`)
const header = ['case', ...builds.flatMap((b) => [`${b.label} items`, `${b.label} stat`])]
console.log(header.join('\t'))
for (const c of selected) {
  const row = [c.name]
  for (const b of builds) {
    row.push(c.show === 'stats' ? '' : fmt(median(samples.get(key(c, b, 'items')))))
    row.push(c.show === 'items' ? '' : fmt(median(samples.get(key(c, b, 'stats')))))
  }
  console.log(row.join('\t'))
}
