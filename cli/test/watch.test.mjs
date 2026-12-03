// `napi-zig build --watch`, with a real Zig and a project
// made by `napi-zig new`: a change to the source is rebuilt and picked up
// by `--run`, a compile error is reported and the next fix recovers - also
// when zig's watcher misses the changes (a stand-in zig that never
// rebuilds), which the CLI notices itself.
import { test, describe, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, utimesSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, parse, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { ZigOutput, changedSources, firstError, snapshotSources } from '../lib/watch.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')
const repo = resolve(here, '..', '..')

const zig = spawnSync(process.env.NAPI_ZIG_ZIG ?? 'zig', ['version'], { encoding: 'utf8' })
const skip = zig.status !== 0 && 'zig not found'

function napiZig(args, cwd) {
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8' })
  return { ...result, output: `${result.stdout}${result.stderr}` }
}

/**
 * `napi-zig build --watch ...` in the background, its output collected.
 * With an IPC channel: disconnecting it stops the watch, the way to stop it
 * on Windows, where Node.js cannot send a child Ctrl+C (kill() terminates
 * it at once).
 */
function startWatch(cwd, args, env = {}) {
  const child = spawn(process.execPath, [cli, 'build', '--watch', ...args], {
    cwd,
    env: { ...process.env, ...env },
    stdio: ['ignore', 'pipe', 'pipe', 'ipc'],
  })
  let output = ''
  let waiter = null
  const check = () => {
    if (waiter && waiter.pattern.test(output.slice(waiter.from))) {
      clearTimeout(waiter.timer)
      const { resolve } = waiter
      waiter = null
      resolve()
    }
  }
  for (const stream of [child.stdout, child.stderr]) {
    stream.setEncoding('utf8')
    stream.on('data', (chunk) => {
      output += chunk
      check()
    })
  }
  const exited = new Promise((done) => child.on('exit', (code, signal) => done({ code, signal })))
  return {
    child,
    exited,
    get output() {
      return output
    },
    /** Resolves once `pattern` shows up in the output after `mark()`. */
    waitFor(pattern, from, timeout = 240_000) {
      return new Promise((resolve, reject) => {
        waiter = {
          pattern,
          from,
          resolve,
          timer: setTimeout(() => {
            waiter = null
            reject(new Error(`timed out waiting for ${pattern}; output:\n${output}`))
          }, timeout),
        }
        check()
      })
    },
    mark() {
      return output.length
    },
    /** Ctrl+C (SIGINT) or, on Windows or with `ipc`, a disconnect. */
    stop(how = process.platform === 'win32' ? 'ipc' : 'signal') {
      if (how === 'ipc') {
        if (child.connected) child.disconnect()
      } else child.kill('SIGINT')
    },
  }
}

describe('build --watch helpers', () => {
  test('ZigOutput: start markers, lines, colors', () => {
    const events = []
    const out = new ZigOutput({ onStart: () => events.push('start'), onLine: (line, plain) => events.push(plain) })
    // The marker may arrive split, and before or with other output.
    out.push('Build Summary: 10/10 steps succeeded\n\x1b[2J\x1b[')
    out.push('3J\x1b[Hsrc/lib.zig:6:18: \x1b[31merror: \x1b[0moops\r\n  ^')
    out.flush()
    assert.deepEqual(events, ['Build Summary: 10/10 steps succeeded', 'start', 'src/lib.zig:6:18: error: oops', '  ^'])
  })

  test('snapshotSources, changedSources', () => {
    const dir = mkdtempSync(join(tmpdir(), 'napi-zig-watch-snap-'))
    try {
      writeFileSync(join(dir, 'build.zig'), '')
      writeFileSync(join(dir, 'probe.cjs'), '')
      for (const sub of ['src', '.zig-cache-napi-x', 'zig-out', 'node_modules']) {
        mkdirSync(join(dir, sub))
        writeFileSync(join(dir, sub, 'a.zig'), 'x')
      }
      const before = snapshotSources(dir)
      assert.deepEqual([...before.keys()].sort(), [join(dir, 'build.zig'), join(dir, 'src', 'a.zig')])
      assert.deepEqual(changedSources(before, snapshotSources(dir)), [])
      // Same size, another mtime: changed.
      const later = new Date(Date.now() + 5000)
      utimesSync(join(dir, 'src', 'a.zig'), later, later)
      writeFileSync(join(dir, 'zig-out', 'a.zig'), 'y')
      writeFileSync(join(dir, 'probe.cjs'), 'y')
      assert.deepEqual(changedSources(before, snapshotSources(dir)), [join(dir, 'src', 'a.zig')])
      rmSync(join(dir, 'build.zig'))
      writeFileSync(join(dir, 'src', 'b.c'), '')
      assert.deepEqual(changedSources(before, snapshotSources(dir)).sort(), [join(dir, 'build.zig'), join(dir, 'src', 'a.zig'), join(dir, 'src', 'b.c')])
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('firstError', () => {
    assert.equal(firstError(['install', '+- compile lib x 1 errors', 'src/a.zig:1:2: error: bad', 'error: 1 compilation errors']), 'src/a.zig:1:2: error: bad')
    assert.equal(firstError(['', 'error: something']), 'error: something')
    assert.equal(firstError([]), '')
  })

  test('arguments', () => {
    const dir = mkdtempSync(join(tmpdir(), 'napi-zig-watch-args-'))
    try {
      writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: 'demo', napi: { targets: ['linux-x64-gnu'] } }))
      assert.match(napiZig(['build', '--run', 'true'], dir).stderr, /--run needs --watch/)
      assert.match(napiZig(['build', '--watch', '--all'], dir).stderr, /not --all/)
      assert.match(napiZig(['build', '--watch', '--target', 'darwin-universal'], dir).stderr, /watch darwin-x64 or darwin-arm64/)
      assert.match(napiZig(['help'], dir).stdout, /--watch {9}keep running and rebuild on changes/)
      // New projects have it as `npm run dev`.
      const template = JSON.parse(readFileSync(join(here, '..', 'template', 'package.json.tmpl'), 'utf8').replace('{{TARGETS}}', '[]'))
      assert.equal(template.scripts.dev, 'napi-zig build --watch --debug --run "node --test"')
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})

describe('build --watch', { skip }, () => {
  let tmp
  let project
  let source
  let original
  let deafZig

  before(() => {
    // The project depends on this checkout by relative path, which must
    // stay on one drive on Windows (CI checks out to D:, TEMP is on C:).
    const sameDrive = process.platform !== 'win32' || parse(tmpdir()).root.toLowerCase() === parse(repo).root.toLowerCase()
    const base = sameDrive ? tmpdir() : join(repo, '.zig-cache')
    mkdirSync(base, { recursive: true })
    tmp = mkdtempSync(join(base, 'napi-zig-watch-'))
    const created = napiZig(['new', 'watch-demo', '--napi-path', repo], tmp)
    assert.equal(created.status, 0, created.output)
    project = join(tmp, 'watch-demo')
    source = join(project, 'src', 'lib.zig')
    original = readFileSync(source, 'utf8')
    // What --run runs: a fresh process, so it loads the latest build.
    writeFileSync(join(project, 'probe.cjs'), "console.log('SUM=' + require('./index.js').sum(1, 2))\n")
    // A zig whose watcher never sees a change (what macOS's sometimes
    // does): with --watch it builds once, like the first round of a real
    // one, then waits until it is stopped.
    deafZig = join(tmp, 'deaf-zig')
    writeFileSync(
      deafZig,
      `#!${process.execPath}
const args = process.argv.slice(2)
const watching = args.includes('--watch')
const result = require('node:child_process').spawnSync(
  process.env.DEAF_ZIG_REAL,
  args.filter((arg) => arg !== '--watch').map((arg) => (arg === 'verbose_clear' ? 'verbose' : arg)),
  { stdio: 'inherit' },
)
if (!watching) process.exit(result.status ?? 1)
setInterval(() => {}, 1 << 30)
`,
    )
    chmodSync(deafZig, 0o755)
  })
  after(() => rmSync(tmp, { recursive: true, force: true, maxRetries: 5 }))

  const setSum = (expr) => writeFileSync(source, original.replace('return a + b;', `return ${expr};`))

  // The scenario, through zig build --watch, through the fs.watch fallback
  // (NAPI_ZIG_WATCH=node) and through a zig that misses every change.
  async function scenario(env, { deaf = false } = {}) {
    // (NAPI_ZIG_WATCH=node set for the whole run counts too.)
    const viaNode = (env.NAPI_ZIG_WATCH ?? process.env.NAPI_ZIG_WATCH) === 'node'
    setSum('a + b')
    // Prefixes an earlier scenario left (a killed CLI's zig can recreate
    // its prefix after the cleanup below) are not this one's.
    const prefixes = () => readdirSync(project).filter((name) => name.startsWith('.zig-cache-napi-'))
    const before = new Set(prefixes())
    const watch = startWatch(project, ['--debug', '--run', 'node probe.cjs'], env)
    // With the deaf zig, the CLI restarts it for each change.
    const restarted = (from) => {
      if (deaf) assert.match(watch.output.slice(from), /zig build --watch did not rebuild [\w-]+ after a change to src[\\/]lib\.zig; restarting it/)
    }
    try {
      await watch.waitFor(/build ok: .*wrote watch-demo\.[\w-]+\.node[\s\S]*SUM=3\b[\s\S]*exited with code 0/, 0)
      assert.match(watch.output, viaNode ? /fs\.watch/ : /zig build --watch/)

      // The rebuild's status may share a read with the first round's last
      // line (zig can start a round of its own right after the first one,
      // which then picks the edit up), so look from the end of that line.
      const firstDone = watch.output.search(/exited with code 0/)
      let from = watch.mark()
      setSum('a + b + 100')
      await watch.waitFor(/SUM=103\b/, from)
      assert.match(watch.output.slice(firstDone), /exited with code 0[\s\S]*building [\w-]+\n[\s\S]*build ok: [\s\S]*SUM=103\b/)
      restarted(from)

      from = watch.mark()
      setSum('a + b +')
      await watch.waitFor(/build failed: [\w-]+.*src[\\/]lib\.zig:\d+:\d+: error: /, from)
      // It keeps going: the binary of the last good build stays.
      assert.equal(watch.child.exitCode, null)
      restarted(from)

      // Written the moment the failed round ended: the edit macOS's watcher
      // used to miss.
      from = watch.mark()
      setSum('a + b + 1000')
      await watch.waitFor(/SUM=1003\b[\s\S]*exited with code 0/, from)
      assert.doesNotMatch(watch.output.slice(from), /build failed/)
      restarted(from)

      // With fs.watch there is no zig watcher to restart. (zig's own
      // watcher can miss an edit on Linux too - seen on CI right after the
      // first round - and then a restart is the recovery, not a bug.)
      if (viaNode) assert.doesNotMatch(watch.output, /restarting it/)

      watch.stop()
      const { code } = await watch.exited
      assert.equal(code, 0, watch.output)
      assert.match(watch.output, /stopped watching/)
      // The watch prefixes are gone.
      assert.deepEqual(prefixes().filter((name) => !before.has(name)), [])
    } finally {
      watch.child.kill('SIGKILL')
      await watch.exited
      // A failed run leaves its prefix; don't let it fail the next scenario.
      for (const name of readdirSync(project)) {
        if (name.startsWith('.zig-cache-napi-')) rmSync(join(project, name), { recursive: true, force: true, maxRetries: 5 })
      }
    }
  }

  test('rebuilds on changes with zig build --watch, reruns --run, recovers from errors', { timeout: 600_000 }, () => scenario({}))

  test('the fs.watch fallback does the same', { timeout: 600_000 }, () => scenario({ NAPI_ZIG_WATCH: 'node' }))

  // (Windows cannot run the stand-in, a script, as NAPI_ZIG_ZIG.)
  test(
    'changes zig build --watch misses are built all the same',
    {
      timeout: 600_000,
      skip:
        (process.platform === 'win32' && 'the stand-in zig is a script') ||
        (process.env.NAPI_ZIG_WATCH === 'node' && 'NAPI_ZIG_WATCH=node: no zig build --watch'),
    },
    () => scenario({ NAPI_ZIG_ZIG: deafZig, DEAF_ZIG_REAL: process.env.NAPI_ZIG_ZIG ?? 'zig' }, { deaf: true }),
  )

  test('a wasm target', { timeout: 600_000 }, async () => {
    setSum('a + b')
    const watch = startWatch(project, ['--debug', '--target', 'wasm32-wasi'])
    try {
      await watch.waitFor(/build ok: wasm32-wasi .*wrote watch-demo\.wasm32-wasi\.wasm and \d+ more files/, 0)
      const wasm = join(project, 'watch-demo.wasm32-wasi.wasm')
      const first = readFileSync(wasm)
      assert.match(readFileSync(join(project, 'watch-demo.wasm32-wasi.cjs'), 'utf8'), /emnapi/)
      const from = watch.mark()
      setSum('a + b + 7')
      await watch.waitFor(/build ok: wasm32-wasi .*wrote/, from)
      assert.notDeepEqual(readFileSync(wasm), first)
      // (Stopped through the IPC channel on every platform.)
      watch.stop('ipc')
      assert.equal((await watch.exited).code, 0, watch.output)
      assert.match(watch.output, /stopped watching/)
    } finally {
      watch.child.kill('SIGKILL')
      await watch.exited
      setSum('a + b')
    }
  })
})
