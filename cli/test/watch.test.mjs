// `napi-zig build --watch` (experimental), with a real Zig and a project
// made by `napi-zig new`: a change to the source is rebuilt and picked up
// by `--run`, a compile error is reported and the next fix recovers.
import { test, describe, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { ZigOutput, firstError } from '../lib/watch.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')
const repo = resolve(here, '..', '..')

const zig = spawnSync(process.env.NAPI_ZIG_ZIG ?? 'zig', ['version'], { encoding: 'utf8' })
// Windows: Ctrl+C cannot be sent to a child process from Node.js, and the
// loop is not exercised there yet (zig's watcher is ReadDirectoryChangesW).
const skip =
  (process.platform === 'win32' && 'not run on Windows: no way to send Ctrl+C to the CLI from a test') ||
  (zig.status !== 0 && 'zig not found')

function napiZig(args, cwd) {
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8' })
  return { ...result, output: `${result.stdout}${result.stderr}` }
}

/** `napi-zig build --watch ...` in the background, its output collected. */
function startWatch(cwd, args, env = {}) {
  const child = spawn(process.execPath, [cli, 'build', '--watch', ...args], {
    cwd,
    env: { ...process.env, ...env },
    stdio: ['ignore', 'pipe', 'pipe'],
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
      assert.match(napiZig(['help'], dir).stdout, /--watch .*experimental/)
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

  before(() => {
    tmp = mkdtempSync(join(tmpdir(), 'napi-zig-watch-'))
    const created = napiZig(['new', 'watch-demo', '--napi-path', repo], tmp)
    assert.equal(created.status, 0, created.output)
    project = join(tmp, 'watch-demo')
    source = join(project, 'src', 'lib.zig')
    original = readFileSync(source, 'utf8')
    // What --run runs: a fresh process, so it loads the latest build.
    writeFileSync(join(project, 'probe.cjs'), "console.log('SUM=' + require('./index.js').sum(1, 2))\n")
  })
  after(() => rmSync(tmp, { recursive: true, force: true }))

  const setSum = (expr) => writeFileSync(source, original.replace('return a + b;', `return ${expr};`))

  // The scenario, through zig build --watch and through the fs.watch
  // fallback (NAPI_ZIG_WATCH=node).
  async function scenario(env) {
    setSum('a + b')
    const watch = startWatch(project, ['--debug', '--run', 'node probe.cjs'], env)
    try {
      await watch.waitFor(/build ok: .*wrote watch-demo\.[\w-]+\.node[\s\S]*SUM=3\b[\s\S]*exited with code 0/, 0)
      assert.match(watch.output, env.NAPI_ZIG_WATCH === 'node' ? /fs\.watch/ : /zig build --watch/)

      // The rebuild's status may share a read with the first round's last
      // line (zig can start a round of its own right after the first one,
      // which then picks the edit up), so look from the end of that line.
      const firstDone = watch.output.search(/exited with code 0/)
      let from = watch.mark()
      setSum('a + b + 100')
      await watch.waitFor(/SUM=103\b/, from)
      assert.match(watch.output.slice(firstDone), /exited with code 0[\s\S]*building [\w-]+\n[\s\S]*build ok: [\s\S]*SUM=103\b/)

      from = watch.mark()
      setSum('a + b +')
      await watch.waitFor(/build failed: [\w-]+.*src[\\/]lib\.zig:\d+:\d+: error: /, from)
      // It keeps going: the binary of the last good build stays.
      assert.equal(watch.child.exitCode, null)

      from = watch.mark()
      // On macOS Zig's watcher can miss an edit that lands as a failed round
      // ends (seen on CI: nothing in four minutes); a later save is seen, so
      // save again until a round starts. The fs.watch fallback needs none.
      setSum('a + b + 1000')
      if (env.NAPI_ZIG_WATCH !== 'node' && process.platform === 'darwin') {
        for (let i = 0; i < 10 && !/building /.test(watch.output.slice(from)); i++) {
          await new Promise((done) => setTimeout(done, 5_000))
          if (!/building /.test(watch.output.slice(from))) setSum('a + b + 1000')
        }
      }
      await watch.waitFor(/SUM=1003\b[\s\S]*exited with code 0/, from)
      assert.doesNotMatch(watch.output.slice(from), /build failed/)

      watch.child.kill('SIGINT')
      const { code } = await watch.exited
      assert.equal(code, 0, watch.output)
      assert.match(watch.output, /stopped watching/)
      // The watch prefixes are gone.
      assert.deepEqual(readdirSync(project).filter((name) => name.startsWith('.zig-cache-napi-')), [])
    } finally {
      watch.child.kill('SIGKILL')
      await watch.exited
      // A failed run leaves its prefix; don't let it fail the next scenario.
      for (const name of readdirSync(project)) {
        if (name.startsWith('.zig-cache-napi-')) rmSync(join(project, name), { recursive: true, force: true })
      }
    }
  }

  test('rebuilds on changes with zig build --watch, reruns --run, recovers from errors', { timeout: 600_000 }, () => scenario({}))

  test('the fs.watch fallback does the same', { timeout: 600_000 }, () => scenario({ NAPI_ZIG_WATCH: 'node' }))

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
      watch.child.kill('SIGINT')
      assert.equal((await watch.exited).code, 0, watch.output)
    } finally {
      watch.child.kill('SIGKILL')
      setSum('a + b')
    }
  })
})
