import { spawnSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { join, relative, resolve } from 'node:path'
import { loadProject } from './project.mjs'
import { TARGETS } from './targets.mjs'
import { platformPackageName } from './artifacts.mjs'

// Semantic Versioning 2.0.0 (https://semver.org), as npm accepts it.
const SEMVER =
  /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/

export const RELEASE_TYPES = ['major', 'minor', 'patch', 'premajor', 'preminor', 'prepatch', 'prerelease']

/** `{ major, minor, patch, prerelease: [...] }`, or null if `text` is not a version. */
export function parseVersion(text) {
  const match = SEMVER.exec(String(text ?? ''))
  if (!match) return null
  const prerelease = match[4] ? match[4].split('.').map((part) => (/^\d+$/.test(part) ? Number(part) : part)) : []
  return { major: Number(match[1]), minor: Number(match[2]), patch: Number(match[3]), prerelease }
}

function formatVersion({ major, minor, patch, prerelease }) {
  return `${major}.${minor}.${patch}${prerelease.length ? `-${prerelease.join('.')}` : ''}`
}

/**
 * The version after `release` - a release type (`major`, `minor`, `patch`,
 * `premajor`, `preminor`, `prepatch`, `prerelease`, with `preid` naming the
 * prerelease, as `npm version --preid`) or an explicit version (a leading
 * `v` is dropped). Follows npm's (node-semver's) rules: `patch` of
 * `1.2.3-beta.1` is `1.2.3`, `prerelease` of `1.2.3` is `1.2.4-0`.
 */
export function incrementVersion(current, release, preid) {
  if (!RELEASE_TYPES.includes(release)) {
    const explicit = String(release).replace(/^v(?=\d)/, '')
    if (!parseVersion(explicit)) {
      throw new Error(`'${release}' is neither a version (like 1.2.3 or 2.0.0-beta.1) nor one of ${RELEASE_TYPES.join(', ')}`)
    }
    return explicit
  }
  const v = parseVersion(current)
  if (!v) throw new Error(`'${current}' is not a valid version`)
  if (preid !== undefined && !/^[0-9A-Za-z-]+$/.test(preid)) throw new Error(`'${preid}' is not a valid prerelease identifier`)
  const pre = () => (preid ? [preid, 0] : [0])
  switch (release) {
    case 'major':
      // 2.0.0-rc.1 -> 2.0.0; anything else -> the next major.
      if (!(v.prerelease.length && v.minor === 0 && v.patch === 0)) v.major++
      return formatVersion({ major: v.major, minor: 0, patch: 0, prerelease: [] })
    case 'minor':
      if (!(v.prerelease.length && v.patch === 0)) v.minor++
      return formatVersion({ major: v.major, minor: v.minor, patch: 0, prerelease: [] })
    case 'patch':
      if (!v.prerelease.length) v.patch++
      return formatVersion({ ...v, prerelease: [] })
    case 'premajor':
      return formatVersion({ major: v.major + 1, minor: 0, patch: 0, prerelease: pre() })
    case 'preminor':
      return formatVersion({ major: v.major, minor: v.minor + 1, patch: 0, prerelease: pre() })
    case 'prepatch':
      return formatVersion({ ...v, patch: v.patch + 1, prerelease: pre() })
    case 'prerelease': {
      if (!v.prerelease.length) return formatVersion({ ...v, patch: v.patch + 1, prerelease: pre() })
      if (preid && v.prerelease[0] !== preid) return formatVersion({ ...v, prerelease: pre() })
      const prerelease = [...v.prerelease]
      const last = prerelease.findLastIndex((part) => typeof part === 'number')
      if (last === -1) prerelease.push(0)
      else prerelease[last]++
      return formatVersion({ ...v, prerelease })
    }
  }
}

/**
 * Where each value of a JSON text is: `{ start, end, value }`, plus
 * `entries` (a Map) for objects. `text` must be valid JSON. This is what
 * lets `version` change a string in a package.json without rewriting the
 * file - indentation, arrays kept on one line and line endings stay as
 * they were.
 */
export function jsonRanges(text) {
  JSON.parse(text) // (Its error messages are better than ours.)
  let i = 0
  const space = () => {
    while (i < text.length && ' \t\r\n\ufeff'.includes(text[i])) i++
  }
  const string = () => {
    const start = i++
    while (text[i] !== '"') i += text[i] === '\\' ? 2 : 1
    i++
    return { start, end: i, value: JSON.parse(text.slice(start, i)) }
  }
  const value = () => {
    space()
    const start = i
    if (text[i] === '"') return string()
    if (text[i] === '{' || text[i] === '[') {
      const object = text[i++] === '{'
      const entries = new Map()
      space()
      if (text[i] === (object ? '}' : ']')) return { start, end: ++i, entries }
      for (let index = 0; ; index++) {
        space()
        let key = index
        if (object) {
          key = string().value
          space()
          i++ // ':'
        }
        entries.set(key, value())
        space()
        if (text[i++] !== ',') return { start, end: i, entries }
      }
    }
    while (i < text.length && !',]} \t\r\n'.includes(text[i])) i++
    return { start, end: i, value: JSON.parse(text.slice(start, i)) }
  }
  return value()
}

/**
 * Replaces string values of a JSON text in place: `changes` is a list of
 * `[path, newValue]`, a path being a list of keys from the top. A path that
 * does not lead to a string is an error.
 */
export function setJsonStrings(text, changes) {
  const root = jsonRanges(text)
  const spans = changes.map(([path, newValue]) => {
    let node = root
    for (const key of path) node = node?.entries?.get(key)
    if (typeof node?.value !== 'string') throw new Error(`no string at ${path.join('.')}`)
    return { start: node.start, end: node.end, text: JSON.stringify(newValue) }
  })
  spans.sort((a, b) => b.start - a.start)
  for (const span of spans) text = text.slice(0, span.start) + span.text + text.slice(span.end)
  return text
}

/**
 * The platform packages under npm/ and the `optionalDependencies` entries
 * that pin them, with the versions they have. Throws for a directory that
 * is not one of ours (an unknown target id, or another package's name),
 * since writing to it would be a guess.
 */
export function platformPackages(project) {
  const { pkg } = project
  const packages = []
  const problems = []
  const npmDir = join(project.dir, 'npm')
  if (existsSync(npmDir)) {
    for (const entry of readdirSync(npmDir, { withFileTypes: true })) {
      const path = join(npmDir, entry.name, 'package.json')
      if (!entry.isDirectory() || !existsSync(path)) continue
      const id = entry.name
      const text = readFileSync(path, 'utf8')
      let manifest
      try {
        manifest = JSON.parse(text)
      } catch (err) {
        problems.push(`npm/${id}/package.json is not valid JSON (${err.message})`)
        continue
      }
      if (!TARGETS.some((target) => target.id === id)) {
        problems.push(`npm/${id}: ${id} is not a napi-zig target (see "napi-zig targets")`)
        continue
      }
      const expected = platformPackageName(pkg, id)
      if (manifest.name !== expected) {
        problems.push(`npm/${id}: the package is named ${manifest.name}, expected ${expected} (re-run "napi-zig artifacts")`)
        continue
      }
      packages.push({ id, path, name: manifest.name, version: manifest.version, stale: project.targets.length > 0 && !project.targets.includes(id) })
    }
  }
  if (problems.length) throw new Error(`cannot tell which packages to update:\n  - ${problems.join('\n  - ')}`)
  packages.sort((a, b) => a.id.localeCompare(b.id))
  const names = new Map(TARGETS.map((target) => [platformPackageName(pkg, target.id), target.id]))
  const pins = Object.entries(pkg.optionalDependencies ?? {})
    .filter(([name]) => names.has(name))
    .map(([name, version]) => ({ id: names.get(name), name, version }))
  return { packages, pins }
}

/**
 * The npm lifecycle event `napi-zig` runs in, if it was started by an npm
 * script (`npm_lifecycle_event`).
 */
function lifecycleEvent(env = process.env) {
  return env.npm_lifecycle_event ?? null
}

/**
 * Uncommitted changes to tracked files under `dir`, as `git status` lists
 * them (untracked files do not count, as for `npm version`). Empty outside
 * a git repository or without git.
 */
export function gitChanges(dir) {
  const result = spawnSync('git', ['status', '--porcelain', '--untracked-files=no', '--', '.'], { cwd: dir, encoding: 'utf8' })
  if (result.error || result.status !== 0) return []
  return result.stdout.split('\n').filter(Boolean)
}

/**
 * Sets the version of the main package and of every platform package under
 * npm/ (and the `optionalDependencies` that pin them) to one value.
 *
 * Without `release` it syncs: the main package's version is taken as it is
 * and written everywhere else. That is the form for npm's `version`
 * script, which runs after `npm version` has bumped package.json and before
 * it commits and tags: `"version": "napi-zig version"`.
 *
 * With `release` (a version, or `major`, `minor`, `patch`, `premajor`,
 * `preminor`, `prepatch`, `prerelease` with `preid`) it bumps all of them,
 * for those who do not go through `npm version`. It does not commit or tag.
 * It refuses when the packages are not in sync to start with, or when the
 * git working tree has uncommitted changes; `force` skips both checks.
 *
 * With `dryRun` nothing is written. Returns `{ from, to, files }`, the
 * files (relative to the project) that changed or would change.
 */
export function version(options = {}) {
  const project = loadProject(resolve(options.cwd ?? '.'))
  const { pkg } = project
  const from = pkg.version
  if (!parseVersion(from)) {
    throw new Error(`package.json has ${from === undefined ? 'no "version"' : `an invalid version ${JSON.stringify(from)}`}; set one, or pass it: napi-zig version <version>`)
  }
  const release = options.release
  const event = lifecycleEvent(options.env)
  if (release && /^(pre|post)?version$/.test(event ?? '')) {
    throw new Error(
      `running as npm's "${event}" script, where "npm version" decides the version: call "napi-zig version" without an argument there (it syncs the packages to package.json)`,
    )
  }
  const { packages, pins } = platformPackages(project)
  const to = release ? incrementVersion(from, release, options.preid) : from
  if (release && to === from) throw new Error(`the version is already ${from} (run "napi-zig version" without an argument to sync the packages to it)`)

  if (release && !options.force) {
    const behind = [
      ...packages.filter((p) => p.version !== from).map((p) => `npm/${p.id} is at ${p.version}`),
      ...pins.filter((p) => p.version !== from).map((p) => `optionalDependencies["${p.name}"] is ${JSON.stringify(p.version)}`),
    ]
    if (behind.length) {
      throw new Error(
        `the packages are not in sync with package.json (${from}):\n  - ${behind.join('\n  - ')}\n` +
          `Run "napi-zig version" without an argument to sync them to ${from} first, or pass --force.`,
      )
    }
    const changes = gitChanges(project.dir)
    if (changes.length) {
      throw new Error(
        `the git working tree has uncommitted changes:\n  ${changes.slice(0, 10).join('\n  ')}${changes.length > 10 ? `\n  (and ${changes.length - 10} more)` : ''}\n` +
          'Commit or stash them first, or pass --force.',
      )
    }
  }

  // file -> [[path, value], ...]
  const edits = new Map()
  const edit = (file, path, value) => {
    if (!edits.has(file)) edits.set(file, [])
    edits.get(file).push([path, value])
  }
  if (to !== from) edit(project.packagePath, ['version'], to)
  for (const pin of pins) if (pin.version !== to) edit(project.packagePath, ['optionalDependencies', pin.name], to)
  for (const p of packages) if (p.version !== to) edit(p.path, ['version'], to)
  // npm version keeps package-lock.json's own version in step; do the same.
  const lockPath = join(project.dir, 'package-lock.json')
  if (to !== from && existsSync(lockPath)) {
    const lock = JSON.parse(readFileSync(lockPath, 'utf8'))
    if (lock.version === from) edit(lockPath, ['version'], to)
    if (lock.packages?.['']?.version === from) edit(lockPath, ['packages', '', 'version'], to)
  }

  const files = []
  for (const [file, changes] of edits) {
    const updated = setJsonStrings(readFileSync(file, 'utf8'), changes)
    if (!options.dryRun) writeFileSync(file, updated)
    files.push(relative(project.dir, file).split('\\').join('/'))
  }

  const prefix = options.dryRun ? 'napi-zig: [dry run] ' : 'napi-zig: '
  const log = options.quiet ? () => {} : (line) => console.log(line)
  if (!files.length) log(`${prefix}${pkg.name} and its ${packages.length} platform packages are at ${to} already`)
  else {
    log(`${prefix}${from === to ? `synced to ${to}` : `${from} -> ${to}`}: ${options.dryRun ? 'would update' : 'updated'} ${files.join(', ')}`)
  }
  for (const p of packages.filter((p) => p.stale)) {
    if (!options.quiet) console.warn(`napi-zig: warning: npm/${p.id} is not in "napi.targets" (remove it with "napi-zig artifacts --clean")`)
  }
  for (const p of packages.filter((p) => !pins.some((pin) => pin.id === p.id))) {
    if (!options.quiet) console.warn(`napi-zig: warning: package.json does not list ${p.name} in optionalDependencies (re-run "napi-zig artifacts")`)
  }
  return { from, to, files, dryRun: Boolean(options.dryRun) }
}
