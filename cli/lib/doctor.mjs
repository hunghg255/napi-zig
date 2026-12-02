// `napi-zig doctor`: what stands between this machine and a build or a
// release of the project, as a checklist.
import { spawnSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { gunzipSync } from 'node:zlib'
import { zigExe } from './exec.mjs'
import { loadProject } from './project.mjs'
import { TARGETS, androidLibcFile, androidNdk, hostTargetId } from './targets.mjs'
import { platformPackageName } from './artifacts.mjs'
import { npmCommand } from './publish.mjs'
import { parseVersion } from './version.mjs'
import { EMNAPI_DEPENDENCIES, EMNAPI_THREADS_DEPENDENCIES } from './wasm.mjs'
import { NAPI_ZIG_URL } from './new.mjs'

const cliPackage = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))
// The Zig the napi-zig release of this CLI needs, as new projects declare it.
const templateZon = readFileSync(new URL('../template/build.zig.zon.tmpl', import.meta.url), 'utf8')

const PACKAGE_NAME = /^(@[a-z0-9-~][a-z0-9-._~]*\/)?[a-z0-9-~][a-z0-9-._~]*$/
const SYMBOLS = { ok: '✓', warning: '!', error: '✗', info: 'i' }

/** A field of a build.zig.zon (`.name = "value"`), first match. */
function zonString(text, field) {
  return new RegExp(`\\.${field}\\s*=\\s*"((?:[^"\\\\]|\\\\.)*)"`).exec(text)?.[1] ?? null
}

/** The `.napi = .{ ... }` entry of a build.zig.zon's dependencies: `{ url, hash, path, lazy }`, or null. */
export function napiDependency(zon) {
  const deps = /\.dependencies\s*=\s*\.\{/.exec(zon)
  if (!deps) return null
  const rest = zon.slice(deps.index + deps[0].length)
  const entry = /(?:^|[\s,{])\.(?:napi|@"napi")\s*=\s*\.\{([^}]*)\}/.exec(rest)
  if (!entry) return null
  return {
    url: zonString(entry[1], 'url'),
    hash: zonString(entry[1], 'hash'),
    path: zonString(entry[1], 'path'),
  }
}

/** The leading `major.minor.patch` (and prerelease) of a Zig version, e.g. `0.17.0-dev.12+abc`. */
function zigVersion(text) {
  const match = /^(\d+)\.(\d+)\.(\d+)(-[0-9A-Za-z.-]+)?/.exec(String(text ?? '').trim())
  return match && { major: +match[1], minor: +match[2], patch: +match[3], pre: match[4] ?? '', text: match[0] }
}

/**
 * Whether Zig `actual` satisfies a package's `minimum_zig_version`. Before
 * Zig 1.0 every minor release breaks the language and the build API, so
 * it must be the same minor, at that patch or later.
 */
export function zigSatisfies(actual, minimum) {
  const a = zigVersion(actual)
  const m = zigVersion(minimum)
  if (!a || !m) return false
  if (a.major !== m.major || (m.major === 0 && a.minor !== m.minor)) return false
  if (a.minor !== m.minor) return a.minor > m.minor
  if (a.patch !== m.patch) return a.patch > m.patch
  // 0.17.0-dev.N comes before 0.17.0.
  return !a.pre || Boolean(m.pre)
}

/** `0.17.x` for a minimum of `0.17.0`. */
function zigSeries(minimum) {
  const m = zigVersion(minimum)
  return m ? (m.major === 0 ? `${m.major}.${m.minor}.x` : `${m.major}.x`) : minimum
}

/** The text of `<top directory>/<name>` in a gzipped tarball, or null. */
function readFromTarball(file, name) {
  const tar = gunzipSync(readFileSync(file))
  let paxPath = null
  for (let offset = 0; offset + 512 <= tar.length; ) {
    const header = tar.subarray(offset, offset + 512)
    if (header.every((byte) => byte === 0)) break
    const field = (start, length) => header.subarray(start, start + length).toString('utf8').replace(/\0.*$/s, '')
    const size = parseInt(field(124, 12).trim() || '0', 8)
    const type = field(156, 1)
    const prefix = field(345, 155)
    const path = paxPath ?? (prefix ? `${prefix}/${field(0, 100)}` : field(0, 100))
    const body = tar.subarray(offset + 512, offset + 512 + size)
    paxPath = null
    if (type === 'x') {
      paxPath = /(?:^|\n)\d+ path=([^\n]*)\n/.exec(body.toString('utf8'))?.[1] ?? null
    } else if ((type === '0' || type === '') && path.split('/').length === 2 && path.endsWith(`/${name}`)) {
      return body.toString('utf8')
    }
    offset += 512 + Math.ceil(size / 512) * 512
  }
  return null
}

/** Zig's global cache directory: ZIG_GLOBAL_CACHE_DIR, else what `zig env` says. */
function zigGlobalCache(zig) {
  if (process.env.ZIG_GLOBAL_CACHE_DIR) return process.env.ZIG_GLOBAL_CACHE_DIR
  const result = spawnSync(zig, ['env'], { encoding: 'utf8' })
  if (result.status !== 0) return null
  // ZON since Zig 0.15 (.global_cache_dir = "..."), JSON before.
  return /\.?"?global_cache_dir"?\s*[:=]\s*"((?:[^"\\]|\\.)*)"/.exec(result.stdout ?? '')?.[1]?.replace(/\\\\/g, '\\') ?? null
}

/**
 * The build.zig.zon of the napi package a project depends on, if it is on
 * this machine: at `.path`, or - for `.url` + `.hash` - unpacked in the
 * project's `zig-pkg/` (Zig 0.17), in the global cache's `p/<hash>/`, or as
 * the global cache's `p/<hash>.tar.gz`. Returns `{ text, where }` or null.
 */
function napiPackageZon(project, dependency, zig) {
  if (dependency.path) {
    const file = join(resolve(project.dir, dependency.path), 'build.zig.zon')
    return existsSync(file) ? { text: readFileSync(file, 'utf8'), where: file } : null
  }
  if (!dependency.hash) return null
  const local = join(project.dir, 'zig-pkg', dependency.hash, 'build.zig.zon')
  if (existsSync(local)) return { text: readFileSync(local, 'utf8'), where: local }
  const cache = zigGlobalCache(zig)
  if (!cache) return null
  const unpacked = join(cache, 'p', dependency.hash, 'build.zig.zon')
  if (existsSync(unpacked)) return { text: readFileSync(unpacked, 'utf8'), where: unpacked }
  const tarball = join(cache, 'p', `${dependency.hash}.tar.gz`)
  if (existsSync(tarball)) {
    try {
      const text = readFromTarball(tarball, 'build.zig.zon')
      if (text) return { text, where: tarball }
    } catch {
      // (A tarball we cannot read is not worth failing the diagnosis.)
    }
  }
  return null
}

/** The version of `name` installed where `dir`'s require would find it. */
function installedVersion(dir, name) {
  for (let d = dir; ; d = dirname(d)) {
    const file = join(d, 'node_modules', ...name.split('/'), 'package.json')
    if (existsSync(file)) {
      try {
        return JSON.parse(readFileSync(file, 'utf8')).version ?? '?'
      } catch {
        return '?'
      }
    }
    if (dirname(d) === d) return null
  }
}

function runVersion(command, args, spawnOptions = {}) {
  const result = spawnSync(command, args, { ...spawnOptions, encoding: 'utf8' })
  if (result.error || result.status !== 0) return { error: result.error?.code === 'ENOENT' ? 'not found' : (result.stderr || result.error?.message || `exit code ${result.status}`).trim() }
  return { version: result.stdout.trim() }
}

/**
 * Checks the toolchain and the project in `cwd` (if it has a package.json).
 * Returns `{ ok, errors, warnings, checks }`: each check is
 * `{ section, status: 'ok' | 'warning' | 'error' | 'info', message, hint? }`.
 * `env` stands in for process.env (the Android NDK variables).
 */
export function diagnose(options = {}) {
  const dir = resolve(options.cwd ?? '.')
  const env = options.env ?? process.env
  const checks = []
  const add = (section, status, message, hint) => checks.push({ section, status, message, ...(hint ? { hint } : {}) })

  // --- The project, read first: the Zig it needs comes from its napi package.
  let project = null
  let projectError = null
  if (existsSync(join(dir, 'package.json'))) {
    try {
      project = loadProject(dir)
    } catch (err) {
      projectError = err.message
    }
  }
  const zig = zigExe()
  const zigRun = runVersion(zig, ['version'])
  const zonPath = project && join(dir, 'build.zig.zon')
  const zon = zonPath && existsSync(zonPath) ? readFileSync(zonPath, 'utf8') : null
  const dependency = zon ? napiDependency(zon) : null
  const napiZon = project && dependency ? napiPackageZon(project, dependency, zig) : null

  // --- Toolchain
  const nodeVersion = process.versions.node
  const [nodeMajor, nodeMinor] = nodeVersion.split('.').map(Number)
  if (nodeMajor < 18 || (nodeMajor === 18 && nodeMinor < 17)) {
    add('Toolchain', 'error', `Node.js ${nodeVersion}: napi-zig needs 18.17 or later`, 'install a current Node.js (20, 22 or 24) from nodejs.org')
  } else if (nodeMajor < 20) {
    add('Toolchain', 'warning', `Node.js ${nodeVersion}: works, but Node.js 18 is past its end of life and not tested in CI`, 'use Node.js 20, 22 or 24')
  } else {
    add('Toolchain', 'ok', `Node.js ${nodeVersion}`)
  }

  const minimum = (napiZon && zonString(napiZon.text, 'minimum_zig_version')) ?? zonString(templateZon, 'minimum_zig_version')
  const requirementSource = napiZon ? 'the napi package' : `napi-zig ${cliPackage.version}`
  const needs = `${requirementSource} needs Zig ${zigSeries(minimum)}${zigVersion(minimum)?.patch ? ` (${minimum} or later)` : ''}`
  if (zigRun.error) {
    add(
      'Toolchain',
      'error',
      `Zig: '${zig}' ${zigRun.error === 'not found' ? 'was not found' : `failed: ${zigRun.error}`}; ${needs}`,
      process.env.NAPI_ZIG_ZIG ? 'NAPI_ZIG_ZIG names the zig executable; fix it or unset it' : 'install Zig from https://ziglang.org/download/ and put it on PATH (or set NAPI_ZIG_ZIG)',
    )
  } else if (!zigSatisfies(zigRun.version, minimum)) {
    add('Toolchain', 'error', `Zig ${zigRun.version}: ${needs}`, `install Zig ${zigSeries(minimum)} from https://ziglang.org/download/`)
  } else {
    add('Toolchain', 'ok', `Zig ${zigRun.version} (${needs})`)
  }

  const [npmExe, npmArgs, npmOptions] = npmCommand(['--version'])
  const npmRun = runVersion(npmExe, npmArgs, npmOptions)
  if (npmRun.error) add('Toolchain', 'warning', `npm: ${npmRun.error}`, '"napi-zig publish" runs npm (or NAPI_ZIG_NPM)')
  else add('Toolchain', 'ok', `npm ${npmRun.version}`)

  // --- Project
  if (projectError) {
    add('Project', 'error', `package.json: ${projectError}`)
  } else if (!project) {
    add('Project', 'warning', `no package.json in ${dir}: only the toolchain was checked`, 'run napi-zig doctor in the project, or create one with "napi-zig new <name>"')
  }
  if (project) checkProject(project, { add, zon, dependency, napiZon, env })

  const errors = checks.filter((check) => check.status === 'error').length
  const warnings = checks.filter((check) => check.status === 'warning').length
  return { ok: errors === 0, errors, warnings, dir, checks }
}

function checkProject(project, { add, zon, dependency, napiZon, env }) {
  const { pkg, dir } = project
  const section = 'Project'

  // package.json
  const fields = []
  if (!pkg.name) fields.push(['error', 'package.json has no "name"', 'npm needs one to publish'])
  else if (!PACKAGE_NAME.test(pkg.name)) fields.push(['error', `package.json: "${pkg.name}" is not a valid npm package name`])
  if (!pkg.version) fields.push(['error', 'package.json has no "version"', 'set one, e.g. "0.1.0"'])
  else if (!parseVersion(pkg.version)) fields.push(['error', `package.json: version "${pkg.version}" is not a valid semantic version`])
  if (!pkg.napi) {
    fields.push(['warning', 'package.json has no "napi" section', 'add "napi": { "name": "<addon name in build.zig>", "targets": [...] }'])
  }
  for (const [status, message, hint] of fields) add(section, status, message, hint)
  if (!fields.some(([status]) => status === 'error')) add(section, 'ok', `package.json: ${pkg.name}@${pkg.version}`)

  // The addon name: build.zig's addAddon .name, and the file names.
  const addonName = project.addonName
  if (!/^[A-Za-z0-9_][A-Za-z0-9._-]*$/.test(addonName)) {
    add(section, 'error', `addon name "${addonName}" cannot be a file name`, 'set "napi.name" to the .name given to addAddon in build.zig')
  } else {
    const buildZig = join(dir, 'build.zig')
    const source = existsSync(buildZig) ? readFileSync(buildZig, 'utf8') : null
    if (source && !source.includes(`"${addonName}"`)) {
      add(
        section,
        'warning',
        `addon name "${addonName}"${pkg.napi?.name ? '' : ' (from the package name)'} does not appear in build.zig`,
        `"napi.name" must be the .name given to addAddon (the build writes <name>.node); set one of them to match`,
      )
    } else {
      add(section, 'ok', `addon name "${addonName}": binaries ${addonName}.<target>.node`)
    }
  }

  // napi.targets
  const targets = pkg.napi?.targets
  if (targets !== undefined && !Array.isArray(targets)) {
    add(section, 'error', '"napi.targets" must be a list of target ids', 'see "napi-zig targets"')
  } else if (!targets?.length) {
    add(section, 'warning', 'no "napi.targets": "napi-zig build --all" and "artifacts" have nothing to build or package', 'list the targets to publish; see "napi-zig targets"')
  } else {
    const unknown = targets.filter((id) => !TARGETS.some((target) => target.id === id))
    const duplicates = targets.filter((id, index) => targets.indexOf(id) !== index)
    if (unknown.length) add(section, 'error', `"napi.targets": unknown ${unknown.map((id) => `"${id}"`).join(', ')}`, `known targets: ${TARGETS.map((t) => t.id).join(', ')}`)
    if (duplicates.length) add(section, 'warning', `"napi.targets" lists ${[...new Set(duplicates)].join(', ')} more than once`)
    if (!unknown.length) add(section, 'ok', `${targets.length} target${targets.length === 1 ? '' : 's'}: ${targets.join(', ')}`)
  }
  if (pkg.main && !existsSync(join(dir, pkg.main))) {
    add(section, 'warning', `"main" is ${pkg.main}, which does not exist`, 'napi-zig new writes index.js, the loader that picks the binary')
  }

  // --- The Zig side
  const zigSection = 'Zig build'
  add(zigSection, existsSync(join(dir, 'build.zig')) ? 'ok' : 'error', existsSync(join(dir, 'build.zig')) ? 'build.zig' : 'no build.zig', existsSync(join(dir, 'build.zig')) ? undefined : 'napi-zig build runs "zig build": the project needs a build.zig calling addAddon')
  const fetch = `zig fetch --save=napi ${NAPI_ZIG_URL}`
  if (!zon) {
    add(zigSection, 'error', 'no build.zig.zon', `create it with "zig init" (or "napi-zig new"), then: ${fetch}`)
  } else if (!dependency) {
    add(zigSection, 'error', 'build.zig.zon has no "napi" dependency', fetch)
  } else if (dependency.path) {
    const where = resolve(dir, dependency.path)
    if (napiZon) add(zigSection, 'ok', `napi dependency: path ${dependency.path}`)
    else add(zigSection, 'error', `napi dependency: path ${dependency.path} has no build.zig.zon (${where})`, `point .path at a napi-zig checkout, or: ${fetch}`)
  } else if (!dependency.url) {
    add(zigSection, 'error', 'the "napi" dependency in build.zig.zon has neither .url nor .path', fetch)
  } else if (!dependency.hash) {
    add(zigSection, 'error', `napi dependency: ${dependency.url} has no .hash`, `let zig write it: zig fetch --save=napi ${dependency.url}`)
  } else {
    add(zigSection, 'ok', `napi dependency: ${dependency.url}`)
    if (!napiZon) add(zigSection, 'info', 'the napi package is not fetched yet (the first zig build fetches it)')
  }
  if (napiZon) {
    const name = /\.name\s*=\s*\.(\w+|@"[^"]*")/.exec(napiZon.text)?.[1]
    const depVersion = zonString(napiZon.text, 'version')
    if (name && name !== 'napi') add(zigSection, 'error', `the "napi" dependency is the package "${name}", not napi-zig (${napiZon.where})`, fetch)
    else if (depVersion) {
      const dep = parseVersion(depVersion)
      const cli = parseVersion(cliPackage.version)
      if (dep && cli && (dep.major !== cli.major || dep.minor !== cli.minor)) {
        add(
          zigSection,
          'warning',
          `napi-zig ${depVersion} (Zig package) with napi-zig-cli ${cliPackage.version}: the two are released together`,
          `use the same release: ${fetch}, or npm install -D @hunghg255/napi-zig-cli@${dep.major}.${dep.minor}`,
        )
      } else {
        add(zigSection, 'ok', `napi-zig ${depVersion} (Zig package), napi-zig-cli ${cliPackage.version}`)
      }
    }
  }

  // --- Platform packages
  checkPackages(project, Array.isArray(targets) ? targets : [], add)

  // --- What the targets need from this machine
  if (!Array.isArray(targets)) return
  const known = targets.map((id) => TARGETS.find((target) => target.id === id)).filter(Boolean)
  const targetSection = 'Targets'
  for (const target of known.filter((t) => t.ndk)) {
    const ndk = androidNdk(env)
    if (!ndk) {
      add(targetSection, 'warning', `${target.id}: no Android NDK (ANDROID_NDK_HOME is not set)`, 'install the NDK (Android Studio, or sdkmanager "ndk;<version>") and set ANDROID_NDK_HOME to it; GitHub\'s Ubuntu runners set ANDROID_NDK_LATEST_HOME')
      continue
    }
    try {
      androidLibcFile(ndk, target)
      add(targetSection, 'ok', `${target.id}: Android NDK at ${ndk}`)
    } catch (err) {
      add(targetSection, 'error', `${target.id}: ${err.message}`, 'point ANDROID_NDK_HOME at an NDK (r23 or later) that has API 24 libraries')
    }
  }
  const darwin = known.filter((t) => t.os === 'darwin')
  if (darwin.length && process.platform !== 'darwin') {
    add(
      targetSection,
      'info',
      `${darwin.map((t) => t.id).join(', ')}: cross-compiled from ${process.platform} without the macOS SDK`,
      "fine for an addon that links only libSystem (Zig ships its headers); one that links other macOS frameworks needs the SDK: napi-zig build ... -- --sysroot <path to MacOSX.sdk>",
    )
  }
  const wasm = known.filter((t) => t.wasm)
  if (wasm.length) {
    const needed = Object.keys(wasm.some((t) => t.threads) ? EMNAPI_THREADS_DEPENDENCIES : EMNAPI_DEPENDENCIES)
    const missing = needed.filter((name) => !installedVersion(dir, name))
    if (missing.length) {
      add(
        targetSection,
        'warning',
        `${wasm.map((t) => t.id).join(', ')}: ${missing.join(', ')} not installed, so the wasm build cannot be loaded here`,
        `npm install -D ${missing.join(' ')} (to test the wasm build; the published wasm packages depend on them already)`,
      )
    } else {
      add(targetSection, 'ok', `${wasm.map((t) => t.id).join(', ')}: ${needed.map((name) => `${name} ${installedVersion(dir, name)}`).join(', ')}`)
    }
  }
  const host = hostTargetId()
  if (known.length && !known.some((t) => t.id === host || t.merge?.includes(host))) {
    add(targetSection, 'info', `this machine (${host}) is not in "napi.targets": its tests load ${wasm.length ? 'a local build or the wasm fallback' : 'only a local build'}`)
  }
}

function checkPackages(project, targets, add) {
  const { pkg, dir } = project
  const section = 'Platform packages'
  const npmDir = join(dir, 'npm')
  const sync = 'run "napi-zig version" to sync it'
  const pins = pkg.optionalDependencies ?? {}
  const names = new Map(TARGETS.map((target) => [platformPackageName(pkg, target.id), target.id]))
  let problems = 0
  const problem = (status, message, hint) => {
    problems++
    add(section, status, message, hint)
  }

  const packaged = []
  if (!existsSync(npmDir)) {
    add(section, 'info', 'no npm/ yet ("napi-zig artifacts" creates the packages from the built binaries)')
  } else {
    for (const entry of readdirSync(npmDir, { withFileTypes: true })) {
      const file = join(npmDir, entry.name, 'package.json')
      if (!entry.isDirectory() || !existsSync(file)) continue
      const id = entry.name
      let manifest
      try {
        manifest = JSON.parse(readFileSync(file, 'utf8'))
      } catch (err) {
        problem('error', `npm/${id}/package.json is not valid JSON (${err.message})`, 're-run "napi-zig artifacts"')
        continue
      }
      if (!TARGETS.some((target) => target.id === id)) {
        problem('error', `npm/${id}: ${id} is not a napi-zig target`, 'remove the directory')
        continue
      }
      packaged.push(id)
      if (targets.length && !targets.includes(id)) problem('error', `npm/${id}: ${id} is not in "napi.targets", and publish refuses it`, 'remove it with "napi-zig artifacts --clean", or add it to "napi.targets"')
      const expected = platformPackageName(pkg, id)
      if (manifest.name !== expected) problem('error', `npm/${id}: named ${manifest.name}, expected ${expected}`, 're-run "napi-zig artifacts"')
      if (manifest.version !== pkg.version) problem('error', `npm/${id}: version ${manifest.version}, but package.json has ${pkg.version}`, sync)
    }
    const missing = targets.filter((id) => TARGETS.some((t) => t.id === id) && !packaged.includes(id))
    if (missing.length) problem('warning', `not packaged yet: ${missing.join(', ')}`, 'build them, then run "napi-zig artifacts"')
  }

  for (const [name, version] of Object.entries(pins)) {
    const id = names.get(name)
    if (!id) continue
    if (version !== pkg.version) problem('error', `optionalDependencies["${name}"] is ${JSON.stringify(version)}, but package.json has ${pkg.version}`, sync)
    if (targets.length && !targets.includes(id)) problem('warning', `optionalDependencies lists ${name}, but ${id} is not in "napi.targets"`, '"napi-zig artifacts --clean" removes it')
  }
  for (const id of packaged) {
    const name = platformPackageName(pkg, id)
    if (!(name in pins)) problem('warning', `optionalDependencies does not list ${name}`, 're-run "napi-zig artifacts"')
  }
  if (!problems) {
    const pinned = Object.keys(pins).filter((name) => names.has(name)).length
    if (packaged.length || pinned) add(section, 'ok', `${packaged.length} package${packaged.length === 1 ? '' : 's'} in npm/ and ${pinned} optionalDependencies at ${pkg.version}`)
  }
}

/** Prints a report from `diagnose` as a checklist. */
export function formatReport(report) {
  const lines = []
  let section = null
  for (const check of report.checks) {
    if (check.section !== section) {
      section = check.section
      lines.push(`${lines.length ? '\n' : ''}${section}${section === 'Project' ? ` (${report.dir})` : ''}`)
    }
    lines.push(`  ${SYMBOLS[check.status]} ${check.message}`)
    if (check.hint) lines.push(`      ${check.hint}`)
  }
  const count = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`
  lines.push('', report.errors ? `${count(report.errors, 'error')}, ${count(report.warnings, 'warning')}` : report.warnings ? `No errors, ${count(report.warnings, 'warning')}` : 'Everything looks fine')
  return lines.join('\n')
}

/**
 * `napi-zig doctor`: prints the checklist (or, with `json`, the report as
 * JSON) and sets a non-zero exit code when there are errors.
 */
export function doctor(options = {}) {
  const report = diagnose(options)
  console.log(options.json ? JSON.stringify(report, null, 2) : formatReport(report))
  if (!report.ok) process.exitCode = 1
  return report
}
