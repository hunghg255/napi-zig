// node cpu-dispatch.mjs --addon <buffer.node>
//
// Runtime CPU dispatch (1.23): the buffer example's dot product of two
// Float32Arrays with each build of its kernel this CPU runs (`dotWith`),
// the build `dot()` picks, and plain JS. Built with `zig build
// bench-cpu-dispatch` (ReleaseFast, for the architecture's baseline CPU,
// so the only AVX2 code is the x86_64_v3 build's).
import { createRequire } from 'node:module'
import { parseArgs } from 'node:util'
import { resolve } from 'node:path'

const { values: options } = parseArgs({
  options: { addon: { type: 'string' } },
  allowPositionals: true,
})
const addon = createRequire(import.meta.url)(resolve(options.addon))

function jsDot(a, b) {
  let total = 0
  for (let i = 0; i < a.length; i++) total += a[i] * b[i]
  return total
}

/// Calls per second of `fn`, the median of 7 rounds of about 100 ms.
function rate(fn) {
  let calls = 1
  for (;;) {
    const start = performance.now()
    for (let i = 0; i < calls; i++) fn()
    if (performance.now() - start > 20) break
    calls *= 2
  }
  const rounds = []
  for (let r = 0; r < 7; r++) {
    const start = performance.now()
    const n = calls * 5
    for (let i = 0; i < n; i++) fn()
    rounds.push(n / ((performance.now() - start) / 1000))
  }
  return rounds.sort((x, y) => x - y)[3]
}

const format = (n) => n >= 1e6 ? `${(n / 1e6).toFixed(2)}M` : n >= 1e3 ? `${(n / 1e3).toFixed(1)}k` : n.toFixed(0)

console.log(`dot() picks ${addon.cpuLevel()}; this CPU runs ${addon.cpuLevels().join(', ')}`)
for (const length of [1024, 65536, 1 << 20]) {
  const a = Float32Array.from({ length }, (_, i) => Math.sin(i))
  const b = Float32Array.from({ length }, (_, i) => Math.cos(i))
  const rows = [['js', rate(() => jsDot(a, b))]]
  for (const level of addon.cpuLevels()) rows.push([level, rate(() => addon.dotWith(level, a, b))])
  rows.push(['dot()', rate(() => addon.dot(a, b))])
  const base = rows.find(([name]) => name === 'baseline')[1]
  console.log(`\n${length} elements (calls/s, against baseline)`)
  for (const [name, r] of rows) console.log(`  ${name.padEnd(10)} ${format(r).padStart(8)}  ${(r / base).toFixed(2)}x`)
}
