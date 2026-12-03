// `napi-zig build --watch` (stable from 1.22): rebuild on changes.
//
// Each target gets a `zig build --watch` of its own, so Zig decides what to
// watch - exactly the files its build graph read, the napi package and any
// `@embedFile` included - and keeps its cache warm between rounds. The CLI
// reads zig's stderr to follow the rounds:
//
//   - `--error-style verbose_clear` makes zig write "clear the screen"
//     (ESC[2J ESC[3J ESC[H) at the start of every rebuild: the start marker
//     (it is taken out, not passed on to the terminal);
//   - `--summary line` ends every round with one `Build Summary: ...` line,
//     which says whether a step failed.
//
// After a successful round the outputs zig installed into the watch's own
// prefix are compared with the ones next to package.json; if they differ,
// `build()` copies them from that prefix (`installed`), so that watch mode
// writes exactly the files `napi-zig build` writes - the wasm loaders and
// declarations included. (It does not run zig again: a second zig building
// the project makes the watching one reconfigure and rebuild.)
//
// Where `zig build --watch` cannot run (a platform zig has no watcher for,
// or one it cannot start, such as fanotify refused by an old kernel), the
// CLI watches the project's own Zig sources and build files with
// `fs.watch` instead and runs a plain `zig build` after each change. It
// does the same, until the next change, when zig stops on its own: zig
// cannot watch while build.zig itself does not compile.
//
// Missed changes. Zig's watcher does not see every change on every
// platform. On macOS (Zig 0.17, lib/compiler/Maker/Watch/FsEvents.zig)
// each wait for changes creates a new FSEvents stream starting "since now"
// (`since_event = .since_now`, which Zig chose to avoid redundant
// rebuilds), and the stream only exists while zig waits. A file written
// while a round runs (after the compiler read it), or between the end of a
// round (its summary line, which is when the CLI reports it) and the start
// of the next stream (after `updateWatch`), produces an event nobody
// listens to: zig then waits for the next change, however long that takes
// (CI saw nothing in four minutes for an edit written the moment a failed
// round ended). Linux (fanotify marks that persist between rounds, events
// queued meanwhile) and Windows (directory handles kept open, each
// re-armed as it is read) keep their watches across rounds, yet CI has
// seen Linux miss an edit written right after the first round too, so the
// CLI depends on none of them. So, in zig mode too, it watches the
// project's own sources and build files (`*.zig`, `*.zon`, C) with
// `fs.watch`, and notes their mtime and size when each round starts. When
// zig is between rounds `GRACE_MS` after the last such change or the end of
// the last round - long past zig's 50 ms debounce, so a change zig did see
// has started its round by then - and a file differs from what it was at
// the start of the last round, zig missed it: the CLI restarts
// `zig build --watch` (stopping the old one first, so two zigs never build
// at once), which builds the files as they are now with a warm cache. A
// change zig noticed never leads to a restart: its round starts within the
// grace period and takes a new snapshot. A changed file that is not an
// input of the build at all (a `.zig` file no step reads) costs one
// restart and a round with nothing to do.
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, watch as fsWatch, writeFileSync } from 'node:fs'
import { basename, join, relative, resolve } from 'node:path'
import { build, optimizeMode, writesDeclarations, zigBuildArgs } from './build.mjs'
import { loadProject } from './project.mjs'
import { androidLibcFile, androidNdk, binaryName, findTarget, hostTargetId } from './targets.mjs'
import { zigExe } from './exec.mjs'

// What zig writes at the start of a rebuild with --error-style *_clear.
const CLEAR = '\x1b[2J\x1b[3J\x1b[H'
// eslint-disable-next-line no-control-regex
const ANSI = /\x1b\[[0-9;?]*[A-Za-z]/g
const SUMMARY = /^Build Summary: (\d+)\/(\d+) steps succeeded(.*)$/
// zig's own watcher is unusable: no implementation for this OS, it could
// not start (fanotify, inotify limits, ...), or a zig without --watch.
const NO_WATCH = /--watch not yet implemented|file watching (is unavailable|failed)|unrecognized (argument|option)[^\n]*--watch|fanotify|inotify|old kernel/i
// Files whose change may matter to a build, for the fs.watch fallback.
const SOURCE = /\.(zig|zon|c|h|cc|cpp|hpp|m|s|S)$/
const IGNORED_DIRS = /^(\.zig-cache.*|zig-out|zig-pkg|node_modules|npm|\.git|wasm)$/
const DEBOUNCE_MS = 200
// Ctrl+C and kill; on Windows (where SIGTERM is never delivered) Ctrl+Break
// and the console window closing (SIGHUP there: Windows ends the process
// soon after, so clean up first).
const SIGNALS = ['SIGINT', 'SIGTERM', ...(process.platform === 'win32' ? ['SIGBREAK', 'SIGHUP'] : [])]
// How long zig gets to start a round for a change before the CLI checks
// whether it missed it (see the top of this file).
const GRACE_MS = 1500

function clock() {
  return new Date().toTimeString().slice(0, 8)
}

function status(message) {
  console.log(`napi-zig: [${clock()}] ${message}`)
}

function seconds(start) {
  return `${((Date.now() - start) / 1000).toFixed(1)}s`
}

function sameFile(a, b) {
  try {
    return readFileSync(a).equals(readFileSync(b))
  } catch {
    return false
  }
}

/** The first compile error of a round, for the status line. */
export function firstError(lines) {
  return (
    lines.find((line) => /: error: /.test(line)) ??
    lines.find((line) => /\berror\b/i.test(line)) ??
    lines.find((line) => line.trim()) ??
    ''
  ).trim()
}

/**
 * Splits zig's stderr into lines, reporting the start marker of a round as
 * soon as it arrives (a successful rebuild prints nothing else until its
 * summary).
 */
export class ZigOutput {
  constructor({ onStart, onLine }) {
    this.buffer = ''
    this.onStart = onStart
    this.onLine = onLine
  }

  push(chunk) {
    this.buffer += chunk
    while (this.buffer.includes(CLEAR)) {
      this.buffer = this.buffer.replace(CLEAR, '')
      this.onStart()
    }
    let newline
    while ((newline = this.buffer.indexOf('\n')) !== -1) {
      const line = this.buffer.slice(0, newline).replace(/\r$/, '')
      this.buffer = this.buffer.slice(newline + 1)
      this.onLine(line, line.replace(ANSI, ''))
    }
  }

  flush() {
    if (this.buffer) this.push('\n')
  }
}

/**
 * The project's source and build files (what the fs.watch fallback
 * watches), each with its mtime and size: `Map<path, string>`.
 */
export function snapshotSources(dir) {
  const files = new Map()
  const walk = (path) => {
    let entries = []
    try {
      entries = readdirSync(path, { withFileTypes: true })
    } catch {}
    for (const entry of entries) {
      const file = join(path, entry.name)
      if (entry.isDirectory()) {
        if (!IGNORED_DIRS.test(entry.name)) walk(file)
      } else if (SOURCE.test(entry.name)) {
        try {
          const stat = statSync(file)
          files.set(file, `${stat.mtimeMs}:${stat.size}`)
        } catch {}
      }
    }
  }
  walk(dir)
  return files
}

/** The files added, removed or changed between two `snapshotSources`. */
export function changedSources(before, after) {
  const changed = []
  for (const [file, stamp] of after) if (before.get(file) !== stamp) changed.push(file)
  for (const file of before.keys()) if (!after.has(file)) changed.push(file)
  return changed
}

/**
 * Stops a process and what it started: zig.exe runs the build runner as a
 * child process on Windows (elsewhere zig execs it, so it is the same
 * process), and TerminateProcess - what `kill()` does there - would leave
 * that running, still watching and holding our pipes.
 */
function killTree(child, signal = 'SIGTERM') {
  if (child.pid === undefined) return
  try {
    if (process.platform === 'win32') spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore' })
    else child.kill(signal)
  } catch {}
}

/**
 * fs.watch on every directory of the project (not recursive: that needs
 * Node.js 20 on Linux), calling `onChange(file)` for source files.
 */
function watchSources(dir, onChange) {
  const watchers = new Map()
  const add = (path) => {
    if (watchers.has(path)) return
    let watcher
    try {
      watcher = fsWatch(path, (event, name) => {
        if (!name) return
        const file = join(path, name.toString())
        if (SOURCE.test(file)) onChange(file)
        if (event === 'rename' && !IGNORED_DIRS.test(basename(file))) {
          try {
            if (statSync(file).isDirectory()) add(file)
          } catch {}
        }
      })
    } catch {
      return
    }
    watcher.on('error', () => {
      watcher.close()
      watchers.delete(path)
    })
    watchers.set(path, watcher)
    let entries = []
    try {
      entries = readdirSync(path, { withFileTypes: true })
    } catch {}
    for (const entry of entries) {
      if (entry.isDirectory() && !IGNORED_DIRS.test(entry.name)) add(join(path, entry.name))
    }
  }
  add(dir)
  return {
    close() {
      for (const watcher of watchers.values()) watcher.close()
      watchers.clear()
    },
  }
}

/** Runs `--run <cmd>` after builds, stopping a previous run first. */
class Runner {
  constructor(command, cwd) {
    this.command = command
    this.cwd = cwd
    this.child = null
  }

  start() {
    if (!this.command) return
    status(`running ${this.command}`)
    // Its own process group (POSIX), so that stopping it stops what it
    // started too (a shell, then node --test and its workers).
    const child = spawn(this.command, {
      cwd: this.cwd,
      shell: true,
      stdio: 'inherit',
      detached: process.platform !== 'win32',
    })
    this.child = child
    child.exited = new Promise((done) => {
      child.on('exit', (code, signal) => {
        if (!child.stopping) status(`${this.command} ${signal ? `ended by ${signal}` : `exited with code ${code}`}`)
        done()
      })
      child.on('error', (err) => {
        status(`${this.command} could not start: ${err.message}`)
        done()
      })
    })
  }

  /** Stops a run still going; resolves once it is gone. */
  async stop() {
    const child = this.child
    this.child = null
    if (!child || child.exitCode !== null || child.signalCode !== null) return
    child.stopping = true
    status(`stopping ${this.command}`)
    const kill = (signal) => {
      try {
        if (process.platform === 'win32') spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore' })
        else process.kill(-child.pid, signal)
      } catch {}
    }
    kill('SIGTERM')
    let timer
    const forced = new Promise((done) => {
      timer = setTimeout(() => {
        kill('SIGKILL')
        done()
      }, 5000)
    })
    await Promise.race([child.exited, forced])
    clearTimeout(timer)
    await child.exited
  }
}

/**
 * Watches the project and rebuilds on changes; see the top of this file.
 * Takes `build()`'s options (not `all`) plus `run`, a shell command run
 * after each build that changed the outputs. Returns `{ stop, stopped }`:
 * `stop()` ends it (so do Ctrl+C, SIGTERM and, when started with an IPC
 * channel, the parent disconnecting), `stopped` resolves when it has ended.
 */
export function watch(options) {
  const project = loadProject(resolve(options.cwd ?? '.'))
  const outDir = resolve(project.dir, options.outDir ?? '.')
  if (options.all) throw new Error('--watch builds the host platform or the --target platforms, not --all')
  const targets = (options.targets?.length ? options.targets : [hostTargetId()]).map(findTarget)
  for (const target of targets) {
    if (target.merge) {
      throw new Error(`--watch cannot build ${target.id}: watch ${target.merge.join(' or ')} instead`)
    }
  }
  optimizeMode(options.optimize)
  const color = process.stderr.isTTY ? 'on' : 'off'
  const useZigWatch = process.env.NAPI_ZIG_WATCH !== 'node'
  const runner = new Runner(options.run, project.dir)
  let stopping = false
  let resolveStopped
  const stopped = new Promise((done) => (resolveStopped = done))
  let sources = null
  let debounce = null
  let changed = new Set()
  let grace = null

  const sessions = targets.map((target) => ({
    target,
    // The prefix zig installs into: compared with the files next to
    // package.json after each round.
    prefix: mkdtempSync(join(project.dir, '.zig-cache-napi-')),
    mode: useZigWatch ? 'zig' : 'node',
    child: null,
    // A round: when it started (null: not known), what zig printed.
    start: null,
    lines: [],
    ok: false,
    // 'node' mode: a build is running / another is due after it.
    busy: false,
    again: false,
    // 'zig' mode: zig exited, restart it after the next change.
    waiting: false,
    // 'zig' mode: the project's sources when the last round started.
    seen: new Map(),
  }))

  function zigArgs(session, watching) {
    const args = ['build']
    if (watching) args.push('--watch')
    args.push('--prefix', session.prefix, '--summary', 'line', '--error-style', watching ? 'verbose_clear' : 'verbose', '--color', color)
    if (session.target.ndk) {
      const ndk = androidNdk()
      if (!ndk) throw new Error(`${session.target.id} needs the Android NDK: set ANDROID_NDK_HOME to its directory`)
      const libc = join(session.prefix, 'android-libc.txt')
      writeFileSync(libc, androidLibcFile(ndk, session.target))
      args.push('--libc', libc)
    }
    args.push(...zigBuildArgs(session.target, options))
    return args
  }

  function started(session) {
    session.start = Date.now()
    session.lines = []
    if (session.mode === 'zig') session.seen = snapshotSources(project.dir)
    status(`building ${session.target.id}`)
  }

  // Starts `zig build --watch` (again); its first round has no start marker.
  function watchWithZig(session) {
    started(session)
    spawnZig(session, true)
  }

  function spawnZig(session, watching) {
    if (!watching) started(session)
    let args
    try {
      args = zigArgs(session, watching)
    } catch (err) {
      status(`build failed: ${session.target.id}: ${err.message}`)
      return
    }
    const child = spawn(zigExe(), args, { cwd: project.dir, stdio: ['ignore', 'pipe', 'pipe'] })
    session.child = child
    let summaries = 0
    const output = new ZigOutput({
      onStart: () => started(session),
      onLine: (line, plain) => {
        const summary = SUMMARY.exec(plain)
        if (summary) {
          summaries++
          const failed = /\bfailed\b/.test(summary[3])
          roundDone(session, failed)
          return
        }
        session.lines.push(plain)
        // The command line of each failed step is long and says little
        // here (`napi-zig build` shows it).
        if (plain.startsWith('failed command: ')) return
        process.stderr.write(`${line}\n`)
      },
    })
    child.stdout.on('data', (chunk) => process.stdout.write(chunk))
    child.stderr.setEncoding('utf8')
    child.stderr.on('data', (chunk) => output.push(chunk))
    child.on('error', (err) => {
      session.child = null
      status(`build failed: ${session.target.id}: ${err.code === 'ENOENT' ? `'${zigExe()}' was not found in PATH` : err.message}`)
      // Nothing can be built without zig.
      process.exitCode = 1
      if (!stopping) stop()
    })
    child.on('close', (code, signal) => {
      output.flush()
      if (session.child === child) session.child = null
      // Ctrl+C reaches zig too (and may do so before it reaches us).
      if (stopping || signal === 'SIGINT' || code === 0xc000013a) return
      // Stopped by checkMissed(): start it again.
      if (child.restarting) {
        watchWithZig(session)
        return
      }
      if (!watching) {
        // A plain `zig build` that stopped before its summary (build.zig
        // did not compile, say).
        if (summaries === 0) roundDone(session, true, `zig build exited with code ${code}`)
        session.busy = false
        if (session.again) rebuild(session)
        return
      }
      // zig build --watch only ends on its own when something is wrong.
      const text = session.lines.join('\n')
      if (NO_WATCH.test(text)) {
        status(`zig build --watch is not usable here (${firstError(session.lines)}); watching the project's files instead`)
        session.mode = 'node'
        watchFiles()
        rebuild(session)
        return
      }
      roundDone(session, true, `zig build exited (${signal ?? `code ${code}`})`)
      status("zig build --watch stopped; it starts again on the next change to the project's files")
      session.waiting = true
      watchFiles()
    })
  }

  async function roundDone(session, failed, reason) {
    const took = session.start === null ? '' : ` (${seconds(session.start)})`
    const lines = session.lines
    session.start = null
    session.lines = []
    // Did a change land while it ran, unseen by zig? (See the top.)
    if (session.mode === 'zig' && session.child) checkSoon()
    if (failed) {
      session.ok = false
      status(`build failed: ${session.target.id}${took}: ${firstError(lines) || reason || 'see above'}`)
      return
    }
    const produced = join(session.prefix, `${project.addonName}.${session.target.ext ?? 'node'}`)
    const dest = join(outDir, binaryName(project.addonName, session.target))
    const dts = join(session.prefix, project.dts)
    const unchanged =
      session.ok &&
      sameFile(produced, dest) &&
      (!existsSync(dts) || !writesDeclarations(join(outDir, project.dts)) || sameFile(dts, join(outDir, project.dts)))
    if (unchanged) {
      status(`build ok: ${session.target.id}${took}, outputs unchanged`)
      return
    }
    // A run still going may have the addon loaded (Windows locks the file;
    // elsewhere overwriting a mapped library can crash it): stop it first.
    await runner.stop()
    if (stopping) return
    let written
    try {
      written = build({
        ...options,
        // (No --target: the host's native build, as zig --watch made it.)
        targets: options.targets?.length ? [session.target.id] : undefined,
        all: false,
        installed: { [session.target.id]: session.prefix },
        quiet: true,
      })
    } catch (err) {
      session.ok = false
      status(`build failed: ${session.target.id}: ${err.message}`)
      return
    }
    session.ok = true
    // (A wasm build writes its loaders too: name the module only.)
    const more = written.length > 1 ? ` and ${written.length - 1} more files` : ''
    status(`build ok: ${session.target.id}${took}, wrote ${relative(outDir, written[0])}${more}`)
    // --run once every target has been built.
    if (sessions.every((s) => s.ok)) runner.start()
  }

  // 'node' mode, or a zig --watch that stopped: a plain `zig build`.
  function rebuild(session) {
    if (stopping) return
    if (session.busy) {
      session.again = true
      return
    }
    session.busy = true
    session.again = false
    spawnZig(session, false)
  }

  // In zig mode: check, once things are quiet, that zig saw the changes.
  function checkSoon() {
    if (stopping || !useZigWatch) return
    clearTimeout(grace)
    grace = setTimeout(checkMissed, GRACE_MS)
  }

  function checkMissed() {
    let now = null
    for (const session of sessions) {
      const child = session.child
      // (A round running now checks again when it ends.)
      if (session.mode !== 'zig' || session.waiting || !child || child.restarting || session.start !== null) continue
      now ??= snapshotSources(project.dir)
      const missed = changedSources(session.seen, now).map((file) => relative(project.dir, file))
      if (!missed.length) continue
      status(
        `zig build --watch did not rebuild ${session.target.id} after a change to ${missed.slice(0, 3).join(', ')}${missed.length > 3 ? ', ...' : ''}; restarting it`,
      )
      child.restarting = true
      killTree(child)
    }
  }

  function watchFiles() {
    if (sources || stopping) return
    sources = watchSources(project.dir, (file) => {
      checkSoon()
      changed.add(relative(project.dir, file))
      clearTimeout(debounce)
      debounce = setTimeout(() => {
        const files = [...changed]
        changed = new Set()
        const due = sessions.filter((s) => s.mode === 'node' || s.waiting)
        if (!due.length) return
        status(`changed: ${files.slice(0, 3).join(', ')}${files.length > 3 ? ', ...' : ''}`)
        for (const session of due) {
          if (session.waiting) {
            session.waiting = false
            watchWithZig(session)
          } else {
            rebuild(session)
          }
        }
      }, DEBOUNCE_MS)
    })
  }

  async function stop() {
    if (stopping) return stopped
    stopping = true
    clearTimeout(debounce)
    clearTimeout(grace)
    sources?.close()
    const closed = sessions.map((session) => {
      const child = session.child
      if (!child || child.exitCode !== null || child.signalCode !== null) return null
      const done = new Promise((resolve) => child.once('close', resolve))
      killTree(child)
      return done
    })
    await runner.stop()
    await Promise.all(closed)
    for (const session of sessions) {
      try {
        // (Windows may hold a file a moment after its process ended.)
        rmSync(session.prefix, { recursive: true, force: true, maxRetries: 5 })
      } catch (err) {
        status(`could not remove ${relative(project.dir, session.prefix)}: ${err.message}`)
      }
    }
    for (const signal of SIGNALS) process.off(signal, onSignal)
    process.off('disconnect', onDisconnect)
    console.log('napi-zig: stopped watching')
    resolveStopped()
    return stopped
  }

  let signals = 0
  function onSignal() {
    // A second Ctrl+C does not wait for anything.
    if (++signals > 1) process.exit(130)
    stop()
  }
  for (const signal of SIGNALS) process.on(signal, onSignal)
  // Started with an IPC channel (child_process.fork): the parent ending it
  // stops the watch too. It is also the way to stop it where no signal can
  // be sent to a process (Windows: kill() terminates it at once).
  function onDisconnect() {
    stop()
  }
  if (process.channel) process.once('disconnect', onDisconnect)

  const how = useZigWatch ? 'zig build --watch' : "fs.watch on the project's files"
  console.log(
    `napi-zig: watching ${project.addonName} for ${targets.map((t) => t.id).join(', ')} (${how}); Ctrl+C to stop`,
  )
  for (const session of sessions) {
    if (session.mode === 'zig') watchWithZig(session)
    else rebuild(session)
  }
  // Both modes: in zig mode it catches the changes zig misses.
  watchFiles()
  return { stop, stopped }
}
