// Bundler tests for the WebAssembly packages, used by `zig build test-bundlers`:
//
//     node tests/bundlers/run.mjs <wasm.wasm> <wasm-threads.wasm>
//
// Lays the two modules out as the npm packages `napi-zig artifacts` makes
// of them - a main package whose browser.mjs is the CLI's template, and
// its wasm32-wasi (or wasm32-wasi-threads) package with the generated
// loaders - installs them into this directory's node_modules as pnpm lays
// out packages (strictly: the apps can import the main packages, not the
// wasm packages they depend on), builds the apps in src/ with Vite,
// webpack, Rollup, esbuild and Parcel (their configs are next to this
// file; Parcel's is the "alias" of package.json), serves each output with
// cross-origin isolation headers and checks in headless browsers through
// Playwright that the addon's calls work: on a page with the
// single-threaded package, and in a worker with the threaded one (Async
// tasks on its thread pool, a thread-safe function).
//
// Vite, webpack and Parcel take the packages' browser entries as they
// are; Rollup and esbuild, which copy neither assets nor workers named by
// `new URL(..., import.meta.url)`, go through '<wasm package>/load' with
// the URLs of '<wasm package>/wasm' and '<wasm package>/worker' (see the
// configs) - as the main package re-exports them,
// '<package>/<target>/load' and so on.
//
// The bundlers are this directory's dependencies, pinned: `npm ci` here.
// Without them (or without Playwright) the tests are skipped - or fail,
// with NAPI_ZIG_REQUIRE_RUNTIME set (CI). Every browser engine Playwright
// has installed is tested; NAPI_ZIG_BROWSERS=chromium picks.
import { test, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { createServer } from 'node:http'
import { createServer as createNetServer } from 'node:net'
import { copyFileSync, cpSync, createReadStream, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { dirname, extname, join, normalize, resolve, sep } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { artifacts } from '../../cli/lib/artifacts.mjs'

const here = fileURLToPath(new URL('.', import.meta.url))
const root = fileURLToPath(new URL('../..', import.meta.url))
const modules = join(here, 'node_modules')
const [wasmPath, threadsPath] = process.argv.slice(2).map((p) => resolve(p))
const required = Boolean(process.env.NAPI_ZIG_REQUIRE_RUNTIME)

const engines = ['chromium', 'firefox', 'webkit']
const requested = process.env.NAPI_ZIG_BROWSERS?.split(',').map((name) => name.trim()).filter(Boolean)
for (const name of requested ?? []) {
  if (!engines.includes(name)) throw new Error(`NAPI_ZIG_BROWSERS: unknown browser '${name}' (${engines.join(', ')})`)
}

let playwright = null
let skip = false
try {
  playwright = createRequire(import.meta.url)('playwright')
} catch {
  skip = 'playwright is not installed (npm install --no-save playwright && npx playwright install chromium)'
}
if (!skip && !existsSync(join(modules, 'vite'))) skip = 'the bundlers are not installed (npm ci in tests/bundlers)'
if (skip && required) {
  console.error(`${skip}; NAPI_ZIG_REQUIRE_RUNTIME is set`)
  process.exit(1)
}

/** Why `name` is not tested, or false. */
function unavailable(name) {
  if (requested && !requested.includes(name)) return 'not in NAPI_ZIG_BROWSERS'
  let executable = null
  try {
    executable = playwright[name].executablePath()
  } catch {}
  if (executable && existsSync(executable)) return false
  // Asked for by name: not having it is an error, reported by launch().
  if (requested) return false
  return `${name} is not installed (npx playwright install ${name})`
}
const browsers = skip ? [] : engines.filter((name) => !unavailable(name))
if (!skip && !browsers.length) skip = 'no browser is installed (npx playwright install chromium)'

const work = mkdtempSync(join(tmpdir(), 'napi-zig-bundlers-'))
after(() => rmSync(work, { recursive: true, force: true }))

// --- the packages -------------------------------------------------------------

/**
 * `name` from the CLI's templates and `napi-zig artifacts`, installed into
 * node_modules the way pnpm does it (its default, isolated layout): each
 * package in node_modules/.pnpm/<name>@<version>/node_modules/<name>, next
 * to links to its own dependencies, and only the app's dependency - the
 * main package - linked at the top. The wasm package, an optional
 * dependency of the main package, is not importable from the apps: they
 * reach it through the main package (its browser entry, or its re-exports
 * '<package>/<target>/load', '/wasm' and '/worker').
 */
function installPackage(name, addonName, target, wasmFile) {
  const project = join(work, 'projects', name)
  mkdirSync(project, { recursive: true })
  const values = { PACKAGE_NAME: name, ADDON_NAME: addonName, TARGETS: JSON.stringify([target]) }
  for (const file of ['package.json', 'browser.mjs', 'browser.d.mts', 'index.js', 'index.d.mts']) {
    const text = readFileSync(join(root, 'cli', 'template', `${file}.tmpl`), 'utf8')
    writeFileSync(join(project, file), text.replace(/\{\{([A-Z_]+)\}\}/g, (match, key) => values[key] ?? match))
  }
  copyFileSync(wasmFile, join(project, `${addonName}.${target}.wasm`))
  // (Declarations are not what these tests are about.)
  writeFileSync(join(project, 'index.d.ts'), 'export {}\n')
  const log = console.log
  console.log = () => {}
  try {
    artifacts({ cwd: project })
  } finally {
    console.log = log
  }
  const pkg = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
  const platformName = `${name}-${target}`
  const stored = (packageName) => join(modules, '.pnpm', `${packageName}@${pkg.version}`, 'node_modules', packageName)
  const link = (target, path) => {
    mkdirSync(dirname(path), { recursive: true })
    symlinkSync(target, path, 'junction')
  }

  const main = stored(name)
  mkdirSync(main, { recursive: true })
  for (const file of ['package.json', ...pkg.files]) cpSync(join(project, file), join(main, file), { recursive: true })
  const platform = stored(platformName)
  cpSync(join(project, 'npm', target), platform, { recursive: true })
  link(platform, join(dirname(main), platformName))
  for (const dependency of Object.keys(JSON.parse(readFileSync(join(platform, 'package.json'), 'utf8')).dependencies)) {
    link(join(modules, dependency), join(dirname(platform), dependency))
  }
  for (const top of [name, platformName]) rmSync(join(modules, top), { recursive: true, force: true })
  link(main, join(modules, name))
}

// --- the bundlers -------------------------------------------------------------

function bin(pkg, name = pkg) {
  const json = JSON.parse(readFileSync(join(modules, pkg, 'package.json'), 'utf8'))
  return join(modules, pkg, typeof json.bin === 'string' ? json.bin : json.bin[name])
}

const BUNDLERS = {
  vite: { command: (out) => [bin('vite'), 'build', '--outDir', out], pages: false },
  'vite (dev server)': { start: viteDevServer },
  webpack: { command: (out) => [bin('webpack-cli', 'webpack-cli'), '--config', 'webpack.config.js', '--output-path', out], pages: true },
  rollup: { command: (out) => [bin('rollup'), '-c', 'rollup.config.js', '--dir', out], pages: true },
  esbuild: { command: (out) => ['esbuild.config.js', out], pages: true },
  // (Its options: "alias", "@parcel/resolver-default" and
  // "@parcel/bundler-default" in package.json. Its cache in the work
  // directory: cold on every run, as in CI.)
  parcel: { command: (out) => parcel('build', out, '--no-source-maps'), pages: false },
  'parcel (dev server)': { start: parcelDevServer },
}

function parcel(command, out, ...flags) {
  const pages = ['parcel/single.html', 'parcel/threads.html']
  return [bin('parcel'), command, ...pages, '--dist-dir', out, '--cache-dir', join(work, 'parcel-cache'), '--no-autoinstall', ...flags]
}

// The pages of the bundlers that do not make them (Vite and Parcel build
// single.html and threads.html).
const page = (title, script) => `<!doctype html>
<meta charset="utf-8" />
<title>${title}</title>
<script>
  addEventListener('error', (e) => (window.__result ??= { ok: false, error: String(e.error?.stack || e.message) }))
</script>
<script type="module" src="./${script}"></script>
`

function bundle(name) {
  const out = join(work, 'dist', name)
  const run = spawnSync(process.execPath, BUNDLERS[name].command(out), { cwd: here, encoding: 'utf8', timeout: 120_000 })
  assert.equal(run.status, 0, `${name} failed:\n${run.stdout}${run.stderr}${run.error ?? ''}`)
  if (BUNDLERS[name].pages) {
    writeFileSync(join(out, 'single.html'), page(`napi-zig through ${name}: wasm32-wasi`, 'single.js'))
    writeFileSync(join(out, 'threads.html'), page(`napi-zig through ${name}: wasm32-wasi-threads`, 'threads.js'))
  }
  return out
}

// --- serving and checking ---------------------------------------------------

const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.wasm': 'application/wasm' }

function serve(dir) {
  const base = dir.endsWith(sep) ? dir : dir + sep
  const server = createServer((request, response) => {
    const file = normalize(join(dir, decodeURIComponent(new URL(request.url, 'http://localhost').pathname)))
    if (!file.startsWith(base) || !existsSync(file) || !statSync(file).isFile()) {
      response.writeHead(404).end('not found')
      return
    }
    response.writeHead(200, {
      'Content-Type': TYPES[extname(file)] ?? 'application/octet-stream',
      // Cross-origin isolation: SharedArrayBuffer, for the threaded module.
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
      'Cache-Control': 'no-store',
    })
    createReadStream(file).pipe(response)
  })
  return new Promise((done) =>
    server.listen(0, '127.0.0.1', () => done({ origin: `http://127.0.0.1:${server.address().port}`, close: () => server.close() })),
  )
}

/** `vite` (dev): the sources served as they are, dependencies pre-bundled, headers from vite.config.js. */
async function viteDevServer() {
  const { createServer } = await import(pathToFileURL(join(modules, 'vite', 'dist', 'node', 'index.js')).href)
  const server = await createServer({
    configFile: join(here, 'vite.config.js'),
    root: here,
    cacheDir: join(work, 'vite-cache'),
    server: { host: '127.0.0.1', port: 0, hmr: false, watch: null },
  })
  await server.listen()
  return { origin: server.resolvedUrls.local[0].replace(/\/$/, ''), close: () => server.close() }
}

/**
 * `parcel serve`: what Parcel's dev server makes of the apps (no scope
 * hoisting, hot reloading), headers from .proxyrc.cjs.
 */
async function parcelDevServer() {
  const port = await new Promise((done, fail) => {
    const probe = createNetServer().once('error', fail)
    probe.listen(0, '127.0.0.1', () => {
      const { port } = probe.address()
      probe.close(() => done(port))
    })
  })
  const out = join(work, 'dist', 'parcel-serve')
  const child = spawn(process.execPath, parcel('serve', out, '--host', '127.0.0.1', '--port', String(port)), { cwd: here })
  let output = ''
  await new Promise((done, fail) => {
    const timer = setTimeout(() => fail(new Error(`parcel serve did not start:\n${output}`)), 60_000)
    const read = (chunk) => {
      output += chunk
      if (/Server running at/.test(output)) {
        clearTimeout(timer)
        done()
      }
    }
    child.stdout.on('data', read)
    child.stderr.on('data', read)
    child.once('exit', (code) => {
      clearTimeout(timer)
      fail(new Error(`parcel serve exited with code ${code}:\n${output}`))
    })
  }).catch((err) => {
    child.kill()
    throw err
  })
  return {
    origin: `http://127.0.0.1:${port}`,
    close: () => new Promise((done) => (child.exitCode !== null ? done() : (child.once('exit', done), child.kill()))),
  }
}

const launched = {}
async function browser(name) {
  launched[name] ??= playwright[name].launch()
  return launched[name]
}
after(async () => {
  for (const pending of Object.values(launched)) await (await pending).close()
})

async function reportFrom(name, url) {
  const page = await (await browser(name)).newPage()
  const problems = []
  page.on('pageerror', (err) => problems.push(String(err)))
  page.on('console', (message) => {
    if (message.type() === 'error') problems.push(message.text())
  })
  try {
    await page.goto(url)
    await page.waitForFunction(() => window.__result, null, { timeout: 60_000 })
    const result = await page.evaluate(() => window.__result)
    assert.equal(result.ok, true, `${result.error}\n${problems.join('\n')}`)
    return result
  } catch (err) {
    err.message += `\n${problems.join('\n')}`
    throw err
  } finally {
    await page.close()
  }
}

if (!skip) {
  rmSync(join(modules, '.pnpm'), { recursive: true, force: true })
  installPackage('napi-zig-fixture-single', 'single', 'wasm32-wasi', wasmPath)
  installPackage('napi-zig-fixture-threads', 'threads', 'wasm32-wasi-threads', threadsPath)
}

test('the layout is strict: the apps cannot import the wasm packages', { skip }, () => {
  const require = createRequire(join(here, 'app.js'))
  assert.ok(require.resolve('napi-zig-fixture-single/package.json'))
  assert.throws(() => require.resolve('napi-zig-fixture-single-wasm32-wasi/package.json'), { code: 'MODULE_NOT_FOUND' })
  assert.throws(() => require.resolve('napi-zig-fixture-threads-wasm32-wasi-threads/package.json'), { code: 'MODULE_NOT_FOUND' })
})

for (const name of Object.keys(BUNDLERS)) {
  test(`${name}`, { skip, timeout: 300_000 }, async (t) => {
    const { origin, close } = BUNDLERS[name].start ? await BUNDLERS[name].start() : await serve(bundle(name))
    try {
      for (const engine of browsers) {
        await t.test(`${engine}: the wasm32-wasi package on a page`, async () => {
          const result = await reportFrom(engine, `${origin}/single.html`)
          assert.equal(result.sum, 5)
          assert.equal(result.greet, 'Hello, bundler!')
          assert.equal(result.counter, 42)
          assert.equal(result.thrown, 'EmptyName')
          assert.equal(result.another, 7, 'load() makes another instance')
          assert.equal(result.separate, true)
        })
        await t.test(`${engine}: the wasm32-wasi-threads package in a worker`, async () => {
          const result = await reportFrom(engine, `${origin}/threads.html`)
          assert.equal(result.isolated, true, 'the page must be cross-origin isolated')
          assert.equal(result.sum, 5)
          assert.equal(result.fib, 6765, 'an Async task on a thread')
          assert.deepEqual(result.pooled, Array(4).fill(20000), 'Async tasks on the pool')
          assert.deepEqual(result.countdown, [2, 1, 0], 'a ThreadsafeFunction')
        })
      }
    } finally {
      await close()
    }
  })
}
