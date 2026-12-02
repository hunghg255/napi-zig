import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { loadProject } from './project.mjs'
import { binaryName, findTarget } from './targets.mjs'
import {
  EMNAPI_DEPENDENCIES,
  EMNAPI_THREADS_DEPENDENCIES,
  MAIN_WASM_DIR,
  addonCjsTypesName,
  addonTypesName,
  mainWasmExports,
  mainWasmFiles,
  mainWasmTypesVersions,
  wasmLoaderFiles,
  wasmPackageEntries,
} from './wasm.mjs'
import { MAIN_ESM, exportedNames, isGenerated, wantsMainEsm, writeMainEsm } from './esm.mjs'

const templateDir = join(dirname(fileURLToPath(import.meta.url)), '..', 'template')

/** The npm package that carries the binary of one target. */
export function platformPackageName(pkg, id) {
  return `${pkg.name}-${id}`
}

/** The files of a target's package: the binary, then (wasm) the addon's declarations and the loaders. */
export function packageFiles(project, target) {
  const binary = binaryName(project.addonName, target)
  if (!target.wasm) return [binary]
  return [binary, addonTypesName(project.addonName, target), addonCjsTypesName(project.addonName, target), ...Object.keys(wasmLoaderFiles(project, target))]
}

/**
 * Where the declarations a wasm package carries come from: the ones the
 * wasm build wrote (`napi-zig build` copies them to `<name>.<target>.d.mts`),
 * else the project's `.d.ts` - in `outDir`, then next to package.json.
 */
function addonTypesSource(project, target, outDir) {
  const candidates = [join(outDir, addonTypesName(project.addonName, target)), join(outDir, project.dts), join(project.dir, project.dts)]
  return candidates.find((file) => existsSync(file)) ?? null
}

/**
 * Lays out one npm package per platform under `npm/<target>/`, the way
 * prebuilt native addons are usually published:
 *
 *   npm/linux-x64-gnu/package.json   { os: ["linux"], cpu: ["x64"], libc: ["glibc"] }
 *   npm/linux-x64-gnu/<name>.linux-x64-gnu.node
 *
 * and lists them as optionalDependencies of the main package, so that
 * `npm install` downloads only the binary matching the user's machine.
 *
 * A WebAssembly target's package fits every machine (no `os` or `cpu`):
 * it holds the `.wasm`, the Node.js loader that is its `main` and its
 * "node" export, the browser loader (an ES module) that is its "browser"
 * export (and, threaded, the worker script of each), and depends on
 * emnapi. The generated index.js falls back to it where no native package
 * fits; the generated browser.mjs imports it.
 *
 *   npm/wasm32-wasi/package.json     { main: "<name>.wasm32-wasi.cjs", exports: { node, browser, ... },
 *                                      dependencies: { "@emnapi/core", ... } }
 *   npm/wasm32-wasi/<name>.wasm32-wasi.wasm
 *   npm/wasm32-wasi/<name>.wasm32-wasi.cjs
 *   npm/wasm32-wasi/<name>.wasm32-wasi.browser.mjs
 *   npm/wasm32-wasi/<name>.wasm32-wasi.d.mts         (the addon's declarations, which
 *                                                     those of the browser modules use)
 *   npm/wasm32-wasi/<name>.wasm32-wasi.d.cts         (the same, as the CommonJS loader's)
 *
 * The binaries are taken from `outDir` (default: next to package.json),
 * where `napi-zig build --out-dir` wrote them. A package under npm/ for a
 * target that is neither in "napi.targets" (if set) nor asked for is
 * stale: it is reported, and with `clean` removed, with its
 * optionalDependencies entry.
 */
export function artifacts(options) {
  const project = loadProject(resolve(options.cwd ?? '.'))
  const { pkg, addonName } = project
  const targets = options.targets?.length ? options.targets : project.targets
  if (!targets.length) throw new Error('no targets: pass --target or set "napi.targets" in package.json')
  for (const id of targets) findTarget(id) // fails before anything is written
  const outDir = resolve(project.dir, options.outDir ?? '.')

  const created = []
  const missing = []
  for (const id of targets) {
    const target = findTarget(id)
    const binary = binaryName(addonName, target)
    const dir = join(project.dir, 'npm', id)
    mkdirSync(dir, { recursive: true })

    const platformPackage = {
      name: platformPackageName(pkg, id),
      version: pkg.version,
      description: `${pkg.name} prebuilt ${target.wasm ? 'WebAssembly build' : 'binary'} for ${id}`,
      ...(target.os ? { os: [target.os] } : {}),
      ...(target.cpu ? { cpu: target.cpu } : {}),
      ...(target.libc ? { libc: [target.libc] } : {}),
      ...(target.wasm ? wasmPackageEntries(addonName, target) : { main: binary }),
      files: packageFiles(project, target),
      ...(target.wasm ? { dependencies: target.threads ? EMNAPI_THREADS_DEPENDENCIES : EMNAPI_DEPENDENCIES } : {}),
      license: pkg.license,
      repository: pkg.repository,
      ...(pkg.publishConfig ? { publishConfig: pkg.publishConfig } : {}),
    }
    writeFileSync(join(dir, 'package.json'), JSON.stringify(platformPackage, null, 2) + '\n')

    const source = join(outDir, binary)
    if (existsSync(source)) copyFileSync(source, join(dir, binary))
    else missing.push(binary)
    if (target.wasm) {
      const types = addonTypesSource(project, target, outDir)
      if (types) {
        copyFileSync(types, join(dir, addonTypesName(addonName, target)))
        copyFileSync(types, join(dir, addonCjsTypesName(addonName, target)))
      } else missing.push(`${project.dts} (or ${addonTypesName(addonName, target)})`)
      // (Generated afresh: they only depend on the project, and the names
      // of the addon's exports in its declarations.)
      const names = types ? exportedNames(readFileSync(types, 'utf8')) : []
      for (const [name, text] of Object.entries(wasmLoaderFiles(project, target, names))) writeFileSync(join(dir, name), text)
      // And the main package's re-exports of them (1.16).
      const reexports = join(project.dir, MAIN_WASM_DIR, id)
      mkdirSync(reexports, { recursive: true })
      for (const [name, text] of Object.entries(mainWasmFiles(platformPackageName(pkg, id), target))) writeFileSync(join(reexports, name), text)
    }
    created.push(dir)
  }

  const stale = staleTargets(project, targets)
  pkg.optionalDependencies = {
    ...pkg.optionalDependencies,
    ...Object.fromEntries(targets.map((id) => [platformPackageName(pkg, id), pkg.version])),
  }
  if (options.clean) {
    for (const id of stale) {
      rmSync(join(project.dir, 'npm', id), { recursive: true, force: true })
      delete pkg.optionalDependencies[platformPackageName(pkg, id)]
    }
  }
  const exportsAdded = addMainWasmExports(pkg, targets.map(findTarget).filter((target) => target.wasm))
  if (options.clean) removeMainWasmExports(project, stale)
  const typed = addBrowserTypes(project)
  const esmAdded = addEsmEntry(project)
  writeFileSync(project.packagePath, JSON.stringify(pkg, null, 2) + '\n')
  if (exportsAdded.length) console.log(`napi-zig: package.json now exports ${exportsAdded.join(', ')}`)
  if (typed) console.log('napi-zig: package.json now gives each condition of "." its declarations (browser.d.mts for the browser entry)')
  if (esmAdded) console.log(`napi-zig: package.json now gives an import in Node.js ${MAIN_ESM}, which exports the addon's exports by name`)
  // index.mjs, from the declarations of the build (1.18).
  const mainTypes = [join(outDir, project.dts), join(project.dir, project.dts)].find((file) => existsSync(file))
  if (mainTypes) writeMainEsm(project, mainTypes)
  else if (wantsMainEsm(project)) missing.push(`${project.dts} (the names ${MAIN_ESM} exports)`)
  const browser = updateBrowserEntry(project)
  if (browser) console.log(`napi-zig: browser.mjs now loads ${browser}`)

  for (const dir of created) console.log(`napi-zig: prepared ${dir}`)
  for (const id of stale) {
    if (options.clean) console.log(`napi-zig: removed npm/${id} (not in "napi.targets")`)
    else console.warn(`napi-zig: warning: npm/${id} is not in "napi.targets" and would be published; remove it with "napi-zig artifacts --clean"`)
  }
  for (const binary of missing) console.warn(`napi-zig: warning: ${binary} has not been built yet (looked in ${outDir})`)
  return { created, missing, stale, removed: options.clean ? stale : [] }
}

/**
 * Adds the subpaths of the main package that re-export the wasm packages'
 * browser modules (`./<target>`, `./<target>/load`, `/wasm`, `/worker`) to
 * its `exports` map, and `wasm` to its `files`, where they are missing. An
 * `exports` that is not a map of subpaths is left alone (without one, the
 * files are reachable by path anyway). Returns the subpaths added. (1.16)
 */
export function addMainWasmExports(pkg, wasmTargets) {
  const added = []
  if (!wasmTargets.length) return added
  const map = pkg.exports
  if (map && typeof map === 'object' && !Array.isArray(map) && Object.keys(map).every((key) => key.startsWith('.'))) {
    for (const target of wasmTargets) {
      for (const [key, value] of Object.entries(mainWasmExports(target))) {
        if (key in map) continue
        map[key] = value
        added.push(key)
      }
      addMainWasmTypesVersions(pkg, target)
    }
  }
  if (Array.isArray(pkg.files) && !pkg.files.some((entry) => entry.replace(/^\.?\/|\/$/g, '') === MAIN_WASM_DIR)) pkg.files.push(MAIN_WASM_DIR)
  return added
}

/**
 * The subpaths of the re-exports of a wasm target that "exports" maps as
 * `mainWasmExports` does, in `typesVersions["*"]` (TypeScript's
 * "moduleResolution": "node10", which reads no "exports"), where missing.
 * A `typesVersions` without a "*" map of its own, or with other version
 * ranges (whose order would decide), is left alone. (1.18)
 */
function addMainWasmTypesVersions(pkg, target) {
  const versions = pkg.typesVersions ?? { '*': {} }
  const map = versions['*']
  if (Object.keys(versions).length !== 1 || !map || typeof map !== 'object' || Array.isArray(map)) return
  const generated = mainWasmExports(target)
  for (const [key, paths] of Object.entries(mainWasmTypesVersions(target))) {
    if (key in map || JSON.stringify(pkg.exports[`./${key}`]) !== JSON.stringify(generated[`./${key}`])) continue
    map[key] = paths
  }
  if (Object.keys(map).length) pkg.typesVersions = versions
}

/** `--clean`: drops the re-exports of stale wasm targets. */
function removeMainWasmExports(project, stale) {
  for (const id of stale) {
    let target
    try {
      target = findTarget(id)
    } catch {
      continue
    }
    if (!target.wasm) continue
    rmSync(join(project.dir, MAIN_WASM_DIR, id), { recursive: true, force: true })
    const { pkg } = project
    const versions = pkg.typesVersions?.['*']
    if (versions && typeof versions === 'object') {
      for (const [key, paths] of Object.entries(mainWasmTypesVersions(target))) {
        if (JSON.stringify(versions[key]) === JSON.stringify(paths)) delete versions[key]
      }
      if (!Object.keys(versions).length && Object.keys(pkg.typesVersions).length === 1) delete pkg.typesVersions
    }
    const map = pkg.exports
    if (!map || typeof map !== 'object') continue
    for (const key of Object.keys(mainWasmExports(target))) delete map[key]
  }
}

/**
 * The directories under npm/ that hold a package for a target that is
 * neither in "napi.targets" nor in `targets` (left over from an earlier
 * target list). Directories without a package.json are not ours to judge.
 */
export function staleTargets(project, targets = []) {
  const npmDir = join(project.dir, 'npm')
  // (Without "napi.targets" there is no list to compare with.)
  if (!project.targets.length || !existsSync(npmDir)) return []
  const wanted = new Set([...project.targets, ...targets])
  return readdirSync(npmDir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && !wanted.has(entry.name) && existsSync(join(npmDir, entry.name, 'package.json')))
    .map((entry) => entry.name)
    .sort()
}

/**
 * The WebAssembly flavour the browser entry should load, from
 * "napi.targets": `wasm32-wasi` if it is built, else `wasm32-wasi-threads`
 * (which needs a cross-origin isolated page), else none. (1.8)
 */
export function browserFlavour(targets) {
  if (targets.includes('wasm32-wasi')) return 'wasm32-wasi'
  if (targets.includes('wasm32-wasi-threads')) return 'wasm32-wasi-threads'
  return null
}

const escapeRegExp = (text) => text.replace(/[.*+?^${}()|[\]\\/]/g, '\\$&')

/** The line of a generated browser.mjs that names the wasm package it loads. */
function generatedBrowserLine(pkg) {
  return new RegExp(`^export \\{ default, load \\} from '${escapeRegExp(pkg.name)}-(wasm32-wasi(?:-threads)?)'$`, 'm')
}

/** The lines of a generated browser.d.mts that name that wasm package. (1.17) */
function generatedBrowserTypesLines(pkg) {
  return new RegExp(`^(export (?:type )?\\{ [^}]+ \\} from )'${escapeRegExp(pkg.name)}-wasm32-wasi(?:-threads)?'$`, 'gm')
}

/**
 * Points the project's browser.mjs, as `napi-zig new` wrote it (a re-export
 * of one wasm package), at the flavour in "napi.targets", and its
 * declarations, browser.d.mts (1.17), with it. A browser.mjs changed by hand
 * is left alone. Returns the package it now loads, if it changed.
 */
export function updateBrowserEntry(project) {
  const path = join(project.dir, 'browser.mjs')
  const flavour = browserFlavour(project.targets)
  if (!flavour || !existsSync(path)) return null
  const text = readFileSync(path, 'utf8')
  const generated = generatedBrowserLine(project.pkg)
  const match = text.match(generated)
  if (!match || match[1] === flavour) return null
  const target = platformPackageName(project.pkg, flavour)
  writeFileSync(path, text.replace(generated, `export { default, load } from '${target}'`))
  const typesPath = join(project.dir, 'browser.d.mts')
  if (existsSync(typesPath)) {
    const types = readFileSync(typesPath, 'utf8')
    writeFileSync(typesPath, types.replace(generatedBrowserTypesLines(project.pkg), `$1'${target}'`))
  }
  return target
}

/** The "." export of package.json as `napi-zig new` wrote it before 1.17. */
const UNTYPED_MAIN_ENTRY = { types: './index.d.ts', node: './index.js', browser: './browser.mjs', default: './index.js' }

/** The "." export of package.json as `napi-zig new` wrote it in 1.17: each condition with its declarations. */
const TYPED_MAIN_ENTRY = {
  node: { types: './index.d.ts', default: './index.js' },
  browser: { types: './browser.d.mts', default: './browser.mjs' },
  types: { import: './browser.d.mts', default: './index.d.ts' },
  default: './index.js',
}

/**
 * The "." export of package.json as `napi-zig new` writes it (1.18): each
 * condition with its declarations (1.17), and for an import in Node.js,
 * Bun and Deno the ES module entry, index.mjs, which exports index.js's
 * exports by name.
 */
export const MAIN_ENTRY = {
  node: {
    import: { types: './index.d.mts', default: './index.mjs' },
    default: { types: './index.d.ts', default: './index.js' },
  },
  browser: { types: './browser.d.mts', default: './browser.mjs' },
  // Read by TypeScript alone: with a bundler's resolution (no "node"
  // condition), what a bundler for the web loads - the browser entry, whose
  // declarations also have index.js's exports; for a require() there,
  // index.js's.
  types: { import: './browser.d.mts', default: './index.d.ts' },
  default: './index.js',
}

/** The declarations of browser.mjs as `napi-zig new` writes them, naming `wasmPackage`. (1.17) */
export function browserTypes(pkg, wasmPackage) {
  return readFileSync(join(templateDir, 'browser.d.mts.tmpl'), 'utf8')
    .replaceAll('{{PACKAGE_NAME}}-wasm32-wasi', wasmPackage)
    .replaceAll('{{PACKAGE_NAME}}', pkg.name)
}

/**
 * A project made before 1.17: where its "." export is still the one `napi-zig
 * new` wrote (one `types` for every condition - index.d.ts, which lacks the
 * browser entry's default export and load()) and its browser.mjs still the
 * generated one, writes browser.d.mts and gives each condition its
 * declarations (as 1.17 wrote them; `addEsmEntry` takes it from there),
 * listing browser.d.mts in "files". Changes `project.pkg`; returns whether
 * it did.
 */
export function addBrowserTypes(project) {
  const { pkg } = project
  const entry = pkg.exports?.['.']
  if (!entry || JSON.stringify(entry) !== JSON.stringify(UNTYPED_MAIN_ENTRY)) return false
  const browserPath = join(project.dir, 'browser.mjs')
  const match = existsSync(browserPath) && readFileSync(browserPath, 'utf8').match(generatedBrowserLine(pkg))
  if (!match) return false
  const typesPath = join(project.dir, 'browser.d.mts')
  if (!existsSync(typesPath)) writeFileSync(typesPath, browserTypes(pkg, platformPackageName(pkg, match[1])))
  pkg.exports['.'] = structuredClone(TYPED_MAIN_ENTRY)
  if (Array.isArray(pkg.files) && !pkg.files.includes('browser.d.mts')) pkg.files.push('browser.d.mts')
  return true
}

/** index.d.mts as `napi-zig new` writes it for `pkg`. (1.18) */
export function mainEsmTypes(pkg) {
  return readFileSync(join(templateDir, 'index.d.mts.tmpl'), 'utf8').replaceAll('{{PACKAGE_NAME}}', pkg.name)
}

/**
 * A project made before 1.18: where its "." export is still the one
 * `napi-zig new` wrote in 1.17 (or `addBrowserTypes` made) and its index.js
 * still the generated loader (which sets module.exports to the addon),
 * points an import in Node.js at index.mjs (MAIN_ENTRY), writes index.mjs's
 * declarations, index.d.mts, and lists both in "files" (index.mjs itself is
 * written next, from the build's declarations). A project with an
 * index.mjs or index.d.mts of its own is left alone. Changes `project.pkg`;
 * returns whether it did.
 */
export function addEsmEntry(project) {
  const { pkg } = project
  const entry = pkg.exports?.['.']
  if (!entry || JSON.stringify(entry) !== JSON.stringify(TYPED_MAIN_ENTRY)) return false
  const indexPath = join(project.dir, 'index.js')
  if (!existsSync(indexPath) || !/^module\.exports = load\(\)$/m.test(readFileSync(indexPath, 'utf8'))) return false
  const esmPath = join(project.dir, MAIN_ESM)
  if (existsSync(esmPath) && !isGenerated(readFileSync(esmPath, 'utf8'))) return false
  const typesPath = join(project.dir, 'index.d.mts')
  const types = mainEsmTypes(pkg)
  if (existsSync(typesPath) && readFileSync(typesPath, 'utf8') !== types) return false
  writeFileSync(typesPath, types)
  pkg.exports['.'] = structuredClone(MAIN_ENTRY)
  if (Array.isArray(pkg.files)) {
    for (const file of [MAIN_ESM, 'index.d.mts']) if (!pkg.files.includes(file)) pkg.files.push(file)
  }
  return true
}
