import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { randomInt } from 'node:crypto'
import { dirname, isAbsolute, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { findTarget } from './targets.mjs'
import { addMainWasmExports, browserFlavour, updateBrowserEntry } from './artifacts.mjs'
import { EMNAPI_THREADS_DEPENDENCIES } from './wasm.mjs'
import { loadProject } from './project.mjs'

const templateDir = join(dirname(fileURLToPath(import.meta.url)), '..', 'template')

const { version } = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))

/** The napi-zig Zig package matching this CLI release. */
export const NAPI_ZIG_URL = `git+https://github.com/hunghg255/napi-zig#v${version}`

/** The targets of a new project without `--targets`. */
export const DEFAULT_TARGETS = [
  'linux-x64-gnu',
  'linux-arm64-gnu',
  'linux-x64-musl',
  'linux-arm64-musl',
  'darwin-x64',
  'darwin-arm64',
  'win32-x64',
  'win32-arm64',
]

/**
 * How each package manager `napi-zig new --package-manager` knows installs,
 * runs a script and a dependency's executable - in the next steps it prints
 * and in the GitHub workflow. (1.19)
 */
export const PACKAGE_MANAGERS = {
  npm: { install: 'npm install', run: 'npm run', test: 'npm test', exec: 'npx' },
  // In CI, pnpm and Yarn 2+ refuse to install without a lockfile unless told
  // otherwise: the first push of a new project may not have one.
  pnpm: { install: 'pnpm install', ciInstall: 'pnpm install --no-frozen-lockfile', run: 'pnpm run', test: 'pnpm test', exec: 'pnpm exec' },
  yarn: { install: 'yarn install', run: 'yarn run', test: 'yarn test', exec: 'yarn' },
  // (`bun test` would run Bun's own test runner, not the "test" script.)
  bun: { install: 'bun install', run: 'bun run', test: 'bun run test', exec: 'bunx' },
}

/** A valid Zig identifier derived from the package name. */
export function zigName(name) {
  const ident = name.replace(/^@[^/]+\//, '').replace(/[^A-Za-z0-9_]/g, '_')
  return /^[0-9]/.test(ident) ? `_${ident}` : ident
}

/**
 * CRC-32 (IEEE, as zlib and Zig compute it) of a string's UTF-8 bytes.
 * (`zlib.crc32` needs Node.js 20.15 / 22.2; the CLI runs on 18.17.)
 */
export function crc32(text) {
  let crc = 0xffffffff
  for (const byte of Buffer.from(text, 'utf8')) {
    crc ^= byte
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1))
  }
  return (crc ^ 0xffffffff) >>> 0
}

/**
 * build.zig.zon fingerprints pair a random id (low 32 bits) with the CRC-32
 * of the package name (high 32 bits).
 */
export function fingerprint(name) {
  const id = BigInt(randomInt(1, 0xffffffff))
  return '0x' + ((BigInt(crc32(name)) << 32n) | id).toString(16)
}

function walk(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? walk(join(dir, entry.name)) : [join(dir, entry.name)],
  )
}

/**
 * Fills in a template: `{{#FLAG}}...{{/FLAG}}` is kept where `flags.FLAG`
 * is true, `{{^FLAG}}...{{/FLAG}}` where it is not (a marker alone on its
 * line goes with the line), then `{{KEY}}` becomes `values.KEY`. Anything
 * else in braces - `${{ env.X }}` in a workflow - stays as it is.
 */
export function render(text, values = {}, flags = {}) {
  const keep = (kind, flag) => (kind === '#') === Boolean(flags[flag])
  const lines = /^[ \t]*\{\{([#^])([A-Z][A-Z0-9_]*)\}\}[ \t]*\r?\n([\s\S]*?)^[ \t]*\{\{\/\2\}\}[ \t]*(?:\r?\n|$)/gm
  const inline = /\{\{([#^])([A-Z][A-Z0-9_]*)\}\}([\s\S]*?)\{\{\/\2\}\}/g
  let result = text
  for (const pattern of [lines, inline]) {
    // (Again until nothing changes: sections inside a kept one.)
    for (let previous = null; previous !== result; ) {
      previous = result
      result = result.replace(pattern, (match, kind, flag, body) => (keep(kind, flag) ? body : ''))
    }
  }
  return result.replace(/\{\{([A-Z][A-Z0-9_]*)\}\}/g, (match, key) => values[key] ?? match)
}

/** `--targets a,b c`: target ids, validated, in order. */
export function parseTargets(list) {
  const ids = (Array.isArray(list) ? list : [list]).flatMap((item) => String(item).split(/[\s,]+/)).filter(Boolean)
  if (!ids.length) throw new Error('--targets needs at least one target id (see "napi-zig targets")')
  for (const id of ids) {
    try {
      findTarget(id)
    } catch (err) {
      throw new Error(`--targets: ${err.message} (see "napi-zig targets")`)
    }
  }
  const repeated = ids.filter((id, index) => ids.indexOf(id) !== index)
  if (repeated.length) throw new Error(`--targets lists ${[...new Set(repeated)].join(', ')} more than once`)
  return ids
}

/**
 * The GitHub runners the workflow tests the binaries on, from the targets:
 * `{ os, node, arch, macX64 }` for the matrix. Linux x64 and arm64, macOS
 * and Windows x64 run their native binaries; darwin-x64 runs under Rosetta
 * 2 on Apple silicon (`macX64`: one more job). A WebAssembly target runs
 * anywhere, so with one the three systems are all tested (the native
 * binary where there is one, else the wasm fallback). Null: nothing to
 * test (musl, FreeBSD, Android... alone).
 */
export function testRunners(targets) {
  const has = (...ids) => ids.some((id) => targets.includes(id))
  const wasm = targets.some((id) => findTarget(id).wasm)
  const os = []
  if (has('linux-x64-gnu') || wasm) os.push('ubuntu-latest')
  if (has('linux-arm64-gnu')) os.push('ubuntu-24.04-arm')
  if (has('darwin-arm64', 'darwin-universal') || wasm) os.push('macos-latest')
  if (has('win32-x64') || wasm) os.push('windows-latest')
  const macX64 = has('darwin-x64', 'darwin-universal')
  if (!os.length && !macX64) return null
  // darwin-x64 alone: that one job is the whole matrix.
  if (!os.length) return { os: ['macos-latest'], node: [24], arch: 'x64', macX64: false }
  // The maintained Node.js releases (1.21: 20 reached its end of life in
  // April 2026).
  return { os, node: [22, 24], arch: 'native', macX64 }
}

/**
 * Scaffolds a new addon project in `<cwd>/<name>`.
 *
 * Options (1.19): `targets` (the initial "napi.targets"; default
 * `DEFAULT_TARGETS`), `wasm` (adds `wasm32-wasi`; with `threads` also
 * `wasm32-wasi-threads`), `ci` (false: no GitHub workflow) and
 * `packageManager` (`npm`, `pnpm`, `yarn` or `bun`: the commands in the
 * workflow and the next steps). A project with a wasm target also gets
 * emnapi as development dependencies (to load the wasm build locally),
 * `build:wasm` and `demo` scripts, `test/wasm.test.mjs` and a browser demo
 * in `demo/`, and its workflow tests the wasm build on every system.
 */
export function newProject(options) {
  const name = options.name
  if (!name) throw new Error('usage: napi-zig new <name> [--wasm [--threads]] [--targets <list>] [--no-ci] [--package-manager <pm>] [--napi-path <dir> | --napi-url <url>]')
  if (!/^(@[a-z0-9-~][a-z0-9-._~]*\/)?[a-z0-9-~][a-z0-9-._~]*$/.test(name)) {
    throw new Error(`'${name}' is not a valid npm package name`)
  }
  const pmName = options.packageManager ?? 'npm'
  const pm = PACKAGE_MANAGERS[pmName]
  if (!pm) throw new Error(`--package-manager: unknown package manager '${pmName}' (expected ${Object.keys(PACKAGE_MANAGERS).join(', ')})`)
  if (options.threads && !options.wasm) throw new Error('--threads goes with --wasm (or list wasm32-wasi-threads in --targets)')
  const targets = options.targets === undefined ? [...DEFAULT_TARGETS] : parseTargets(options.targets)
  if (options.wasm) {
    for (const id of options.threads ? ['wasm32-wasi', 'wasm32-wasi-threads'] : ['wasm32-wasi']) if (!targets.includes(id)) targets.push(id)
  }
  const wasmTargets = targets.map(findTarget).filter((target) => target.wasm)
  // The flavour the browser entry and the demo load: single-threaded if it is built.
  const flavour = browserFlavour(targets)

  const addonName = name.replace(/^@[^/]+\//, '')
  const dir = resolve(options.cwd ?? '.', addonName)
  if (existsSync(dir) && readdirSync(dir).length > 0) throw new Error(`${dir} already exists and is not empty`)

  const napiUrl = options.napiUrl ?? NAPI_ZIG_URL
  let dependency = `        // Added by: zig fetch --save=napi ${napiUrl}`
  if (options.napiPath) {
    const target = resolve(options.cwd ?? '.', options.napiPath)
    const relPath = relative(dir, target)
    // build.zig.zon only accepts paths relative to the project. On Windows
    // there is none between two drives.
    if (isAbsolute(relPath)) {
      throw new Error(`--napi-path ${target} must be on the same drive as the project (${dir}); use --napi-url instead`)
    }
    const rel = relPath.split('\\').join('/')
    dependency = `        .napi = .{ .path = "${rel}" },`
  }

  const ci = options.ci !== false
  const runners = testRunners(targets)
  const zig = zigName(name)
  const values = {
    PACKAGE_NAME: name,
    ADDON_NAME: addonName,
    ZIG_NAME: zig,
    FINGERPRINT: fingerprint(zig),
    NAPI_DEPENDENCY: dependency,
    TARGETS: JSON.stringify(targets),
    WASM_LIST: wasmTargets.map((target) => `'${target.id}'`).join(', '),
    FLAVOUR: flavour ?? '',
    BUILD_WASM: wasmTargets.map((target) => `--target ${target.id}`).join(' '),
    INSTALL: pm.install,
    CI_INSTALL: pm.ciInstall ?? pm.install,
    RUN: pm.run,
    TEST: pm.test,
    EXEC: pm.exec,
    TEST_OS: runners?.os.join(', ') ?? '',
    TEST_NODE: runners?.node.join(', ') ?? '',
    TEST_ARCH: runners?.arch ?? '',
    PUBLISH_NEEDS: runners ? 'test' : 'build',
  }
  const flags = {
    WASM: wasmTargets.length > 0,
    THREADS_DEMO: flavour === 'wasm32-wasi-threads',
    TESTS: runners !== null,
    MAC_X64: Boolean(runners?.macX64),
    NPM: pmName === 'npm',
    PNPM: pmName === 'pnpm',
    YARN: pmName === 'yarn',
    BUN: pmName === 'bun',
  }
  // The test job installs the dependencies for the wasm builds (emnapi),
  // and for running the tests through another package manager.
  flags.TEST_INSTALL = flags.WASM || !flags.NPM

  // Which template files a project gets.
  const wanted = (rel) => {
    if (/^_dot_github[\\/]/.test(rel)) return ci
    if (/^demo[\\/]/.test(rel) || rel === join('test', 'wasm.test.mjs.tmpl')) {
      if (!flags.WASM) return false
      return !/worker\.mjs\.tmpl$/.test(rel) || flags.THREADS_DEMO
    }
    if (rel === '_dot_yarnrc.yml.tmpl') return flags.YARN
    return true
  }
  for (const file of walk(templateDir)) {
    const source = relative(templateDir, file)
    if (!wanted(source)) continue
    // Dotfiles are stored without the dot so npm does not drop them.
    const rel = source.replace(/\.tmpl$/, '').replace(/(^|[\\/])_dot_/, '$1.')
    const dest = join(dir, rel)
    mkdirSync(dirname(dest), { recursive: true })
    writeFileSync(dest, render(readFileSync(file, 'utf8'), values, flags))
  }

  if (flags.WASM) {
    // package.json (a template that `napi-zig artifacts` and the tests read
    // as it is): emnapi to load the wasm build here, the scripts, and the
    // subpaths `artifacts` would add for the wasm packages' re-exports.
    const packagePath = join(dir, 'package.json')
    const pkg = JSON.parse(readFileSync(packagePath, 'utf8'))
    pkg.scripts = insertAfter(pkg.scripts, 'build:all', {
      'build:wasm': `napi-zig build ${values.BUILD_WASM}`,
      demo: 'node demo/serve.mjs',
    })
    pkg.devDependencies = { ...pkg.devDependencies, ...EMNAPI_THREADS_DEPENDENCIES }
    addMainWasmExports(pkg, wasmTargets)
    writeFileSync(packagePath, JSON.stringify(pkg, null, 2) + '\n')
    // browser.mjs and browser.d.mts name the flavour in "napi.targets".
    updateBrowserEntry(loadProject(dir))
  }

  console.log(`napi-zig: created ${dir}`)
  const steps = [`cd ${addonName}`]
  // The dependency hash is only known to zig, so it writes that entry.
  if (!options.napiPath) steps.push(`zig fetch --save=napi ${napiUrl}`)
  steps.push(pm.install, `${pm.run} build`)
  if (flags.WASM) steps.push(`${pm.run} build:wasm`)
  steps.push(pm.test)
  console.log(`\nNext steps:\n  ${steps.join('\n  ')}`)
  console.log(`\nThen "${pm.run} dev" rebuilds and reruns the tests on every change.`)
  if (flags.WASM) console.log(`"${pm.run} demo" serves a page that loads the WebAssembly build (demo/).`)
  if (ci) {
    // (1.21) Trusted publishing is set up per package, on npmjs.com.
    console.log(
      `\n.github/workflows/ci.yml publishes v* tags with npm trusted publishing: each package - ${name} and ` +
        `${name}-<target> for each of the ${targets.length} targets - must trust that workflow on npmjs.com ` +
        `("npm publish" allowed). A first version is published without it: see the comments at the top of ci.yml.`,
    )
  }
  return dir
}

/** `object` with `entries` added after its key `after` (or at the end). */
function insertAfter(object, after, entries) {
  const result = {}
  for (const [key, value] of Object.entries(object)) {
    result[key] = value
    if (key === after) Object.assign(result, entries)
  }
  return { ...result, ...entries }
}
