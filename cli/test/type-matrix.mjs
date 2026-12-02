// The type-checking matrix of an addon's packages (1.17; node10, 1.18): packed packages
// installed as npm lays them out (flat) and as pnpm does (isolated: an app
// sees only its own dependencies), and the usage files in types/matrix/ -
// an ES module app and a CommonJS one - compiled against them with each of
// RESOLUTION_MODES (Node.js's resolution and a bundler's). Not a test file
// of its own: cli.test.mjs runs it on the packages of hello-zig.
import { spawnSync } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, symlinkSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import { RESOLUTION_MODES, typecheckWith } from '../../tests/typecheck.mjs'

const usage = join(dirname(fileURLToPath(import.meta.url)), 'types', 'matrix')

/** Unpacks an npm tarball (`npm pack`) into `dir`. */
export function untar(file, dir) {
  mkdirSync(dir, { recursive: true })
  // (Relative paths: GNU tar reads C:\... as a remote host.)
  const result = spawnSync('tar', ['-xzf', relative(dirname(file), file), '-C', relative(dirname(file), dir), '--strip-components=1'], {
    cwd: dirname(file),
    encoding: 'utf8',
  })
  if (result.status !== 0) throw new Error(`tar failed: ${result.stderr}`)
}

/** Puts a package - a tarball, or a directory to copy - at `dir`. */
function place(source, dir) {
  if (source.endsWith('.tgz')) untar(source, dir)
  else cpSync(source, dir, { recursive: true })
}

/** `{ name: source }` installed flat into `<app>/node_modules`, as npm does. */
export function installFlat(app, packages) {
  for (const [name, source] of Object.entries(packages)) place(source, join(app, 'node_modules', name))
}

/**
 * `{ name: source }` installed as pnpm does: each package in
 * `node_modules/.pnpm/<name>/node_modules/<name>`, next to links to its own
 * dependencies (those among `packages`), and only `top` linked into the
 * app's node_modules.
 */
export function installIsolated(app, packages, top) {
  const store = join(app, 'node_modules', '.pnpm')
  const home = (name) => join(store, name.replace('/', '+'), 'node_modules', name)
  const link = (target, path) => {
    mkdirSync(dirname(path), { recursive: true })
    symlinkSync(target, path, process.platform === 'win32' ? 'junction' : 'dir')
  }
  for (const [name, source] of Object.entries(packages)) place(source, home(name))
  for (const name of Object.keys(packages)) {
    const pkg = JSON.parse(readFileSync(join(home(name), 'package.json'), 'utf8'))
    const deps = Object.keys({ ...pkg.dependencies, ...pkg.optionalDependencies }).filter((dep) => dep in packages)
    for (const dep of deps) link(home(dep), join(store, name.replace('/', '+'), 'node_modules', dep))
  }
  for (const name of top) link(home(name), join(app, 'node_modules', name))
}

/**
 * The usage files of types/matrix/ copied into `app`, and those that apply
 * to `mode` and the layout (`flat`: whether the app can import the wasm
 * packages themselves): `*.node.ts` with Node.js's resolution (and node10's),
 * `*.bundler.ts` with a bundler's, `wasm*.ts` in a flat layout, `cjs/` where
 * CommonJS files can take part, `esm/` where ES modules can.
 */
function usageFiles(app, mode, flat) {
  const { node, cjs, esm = true } = RESOLUTION_MODES[mode]
  const files = []
  for (const format of ['esm', 'cjs']) {
    if (format === 'cjs' && !cjs) continue
    if (format === 'esm' && !esm) continue
    const dir = join(app, format)
    if (!existsSync(dir)) cpSync(join(usage, format), dir, { recursive: true })
    for (const file of readdirSync(dir).filter((f) => f.endsWith('.ts')).sort()) {
      if (file.endsWith('.node.ts') && !node) continue
      if (file.endsWith('.bundler.ts') && node) continue
      if (file.startsWith('wasm') && !flat) continue
      files.push(join(dir, file))
    }
  }
  return files
}

/**
 * Lays out `packages` (`{ name: source }`, `main` the one the app depends
 * on) flat and isolated under `base`, then compiles the usage files with each
 * resolution mode: `{ mode: diagnostics }`, or null without TypeScript.
 */
export async function typecheckMatrix(base, packages, main) {
  const layouts = { flat: join(base, 'flat'), isolated: join(base, 'isolated') }
  installFlat(layouts.flat, packages)
  installIsolated(layouts.isolated, packages, [main])
  const results = {}
  for (const mode of Object.keys(RESOLUTION_MODES)) {
    const files = [...usageFiles(layouts.flat, mode, true), ...usageFiles(layouts.isolated, mode, false)]
    const diagnostics = await typecheckWith(mode, files)
    if (diagnostics === null) return null
    results[mode] = diagnostics.map((d) => d.replace(base, '<matrix>'))
  }
  return results
}
