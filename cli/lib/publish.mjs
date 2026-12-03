import { spawnSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { loadProject } from './project.mjs'
import { binaryName, findTarget } from './targets.mjs'
import { packageFiles, platformPackageName, staleTargets } from './artifacts.mjs'
import { MAIN_WASM_DIR, mainWasmFiles } from './wasm.mjs'
import { run } from './exec.mjs'

/**
 * How to start npm with `args`, as `[command, argv, spawnOptions]`.
 *
 * Node cannot spawn `npm.cmd` (or a script file) directly on Windows, so a
 * JavaScript entry point (`NAPI_ZIG_NPM=path/to/npm-cli.js`, or the npm that
 * ships next to the running node) is started with this node; only as a last
 * resort does Windows go through the shell, with every argument quoted.
 * npm runs in `npmEnv()`.
 */
export function npmCommand(args) {
  const isScript = (file) => /\.[cm]?js$/i.test(file)
  const env = npmEnv()
  const override = process.env.NAPI_ZIG_NPM
  if (override) {
    return isScript(override) ? [process.execPath, [override, ...args], { env }] : [override, args, { env }]
  }
  if (process.platform !== 'win32') return ['npm', args, { env }]
  const bundled = join(dirname(process.execPath), 'node_modules', 'npm', 'bin', 'npm-cli.js')
  if (existsSync(bundled)) return [process.execPath, [bundled, ...args], { env }]
  for (const arg of args) {
    if (/["%^&|<>!\r\n]/.test(arg)) throw new Error(`cannot pass ${JSON.stringify(arg)} to npm.cmd safely`)
  }
  return ['npm.cmd', args.map((arg) => `"${arg}"`), { shell: true, env }]
}

/**
 * The environment npm runs in: this one, without the registry Yarn 1 puts
 * in it. Under `yarn napi-zig publish` (or `yarn release`), Yarn 1 sets
 * `npm_config_registry=https://registry.yarnpkg.com`, its mirror of npm's
 * registry, which overrides the registry of every .npmrc: npm would
 * publish there, without the token .npmrc has for registry.npmjs.org (what
 * actions/setup-node's `registry-url` writes). A registry chosen any other
 * way is kept. (1.20)
 */
export function npmEnv(env = process.env) {
  const result = { ...env }
  for (const key of Object.keys(result)) {
    if (key.toLowerCase() === 'npm_config_registry' && /^https?:\/\/registry\.yarnpkg\.com\/?$/i.test(result[key])) delete result[key]
  }
  return result
}

/**
 * Checks that everything `publish` would upload is in place and consistent.
 * Returns the directories to publish, platform packages first: the main
 * package must not become installable before its binaries are.
 */
export function publishPlan(project) {
  const { pkg, addonName } = project
  if (pkg.private) throw new Error('package.json has "private": true')
  const npmDir = join(project.dir, 'npm')
  if (!existsSync(npmDir)) throw new Error('no npm/ directory: run "napi-zig artifacts" first')

  const problems = []
  const dirs = []
  for (const id of staleTargets(project)) {
    problems.push(`npm/${id}: ${id} is not in "napi.targets" (remove it with "napi-zig artifacts --clean", or add it)`)
  }
  for (const id of readdirSync(npmDir).sort()) {
    const dir = join(npmDir, id)
    const manifestPath = join(dir, 'package.json')
    if (!existsSync(manifestPath)) continue
    const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'))
    const target = findTarget(id)
    const binary = binaryName(addonName, target)
    const expectedName = platformPackageName(pkg, id)
    if (manifest.name !== expectedName) problems.push(`npm/${id}: name is ${manifest.name}, expected ${expectedName}`)
    if (manifest.version !== pkg.version) {
      problems.push(`npm/${id}: version ${manifest.version} does not match ${pkg.version} (run "napi-zig version" to sync it)`)
    }
    for (const file of packageFiles(project, target)) {
      if (!existsSync(join(dir, file))) {
        problems.push(`npm/${id}: ${file} is missing (${file === binary ? 'build it, then ' : ''}re-run "napi-zig artifacts")`)
      }
    }
    if (target.wasm) {
      for (const file of Object.keys(mainWasmFiles(expectedName, target))) {
        const path = `${MAIN_WASM_DIR}/${id}/${file}`
        if (!existsSync(join(project.dir, path))) problems.push(`${path} is missing (re-run "napi-zig artifacts")`)
      }
    }
    if (pkg.optionalDependencies?.[expectedName] !== pkg.version) {
      problems.push(`package.json: optionalDependencies["${expectedName}"] should be "${pkg.version}" (run "napi-zig version" to sync it)`)
    }
    dirs.push(dir)
  }
  if (!dirs.length) problems.push('npm/ contains no platform packages')
  // (And the files of the "." export: index.mjs, 1.18, is written by "napi-zig build" and "artifacts".)
  const leaves = (value) => (typeof value === 'string' ? [value] : value && typeof value === 'object' ? Object.values(value).flatMap(leaves) : [])
  const entryFiles = leaves(pkg.exports?.['.'] ?? (typeof pkg.exports === 'string' ? pkg.exports : null)).filter((file) => file.startsWith('./') && !file.includes('*'))
  for (const file of new Set([pkg.main, pkg.types, ...entryFiles].filter(Boolean))) {
    if (!existsSync(join(project.dir, file))) {
      problems.push(`${file} (referenced by package.json) does not exist${file === './index.mjs' ? ' (run "napi-zig build" or "napi-zig artifacts")' : ''}`)
    }
  }
  if (problems.length) throw new Error(`not ready to publish:\n  - ${problems.join('\n  - ')}`)
  return [...dirs, project.dir]
}

/**
 * `--provenance`: the npm registry rejects a provenance statement (E422,
 * after the upload) for a package whose package.json has no "repository"
 * matching the GitHub repository it is published from. Every package must
 * name one before anything is published. (1.20) Trusted publishing (1.21)
 * asks the same of each package, and makes a provenance statement without
 * `--provenance` (from a public repository); the generated workflow still
 * passes it, so this check runs there, and covers a token too.
 */
function checkProvenance(project, dirs) {
  const missing = dirs
    .map((dir) => JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8')))
    .filter((manifest) => !(typeof manifest.repository === 'string' ? manifest.repository : manifest.repository?.url))
    .map((manifest) => manifest.name)
  if (!missing.length) return
  const repository = process.env.GITHUB_REPOSITORY ?? '<owner>/<repo>'
  const main = missing.includes(project.pkg.name)
  throw new Error(
    `--provenance: npm only accepts provenance for a package whose "repository" is the repository it is published from; ` +
      `${missing.join(', ')} name${missing.length === 1 ? 's' : ''} none. ` +
      (main ? `Add "repository": "github:${repository}" to package.json, then run ` : 'Run ') +
      `"napi-zig artifacts" to copy it into npm/.`,
  )
}

/**
 * Trusted publishing (1.21): where a job can have an OIDC token - GitHub
 * Actions with `id-token: write`, or `NPM_ID_TOKEN` set - npm 11.5.1 and
 * later exchange it, package by package, for a token to publish that
 * package with, if the package trusts the workflow on npmjs.com; that
 * token is used instead of a configured one (`NODE_AUTH_TOKEN`), which
 * remains for the packages that do not. Returns what `publish` says about
 * it (`warning`: an npm too old for it), or null where there is no OIDC
 * token. `npmVersion()` is only called when there is one.
 */
export function trustedPublishing(env, npmVersion) {
  const github = env.GITHUB_ACTIONS === 'true' && Boolean(env.ACTIONS_ID_TOKEN_REQUEST_URL)
  if (!github && !env.NPM_ID_TOKEN) return null
  const version = npmVersion()
  const [major, minor, patch] = String(version).split('.').map((part) => parseInt(part, 10))
  const token = env.NODE_AUTH_TOKEN
    ? 'the token in NODE_AUTH_TOKEN'
    : `npm's configured token, if any (NODE_AUTH_TOKEN is ${env.NODE_AUTH_TOKEN === undefined ? 'not set' : 'empty'})`
  if (!(major > 11 || (major === 11 && (minor > 5 || (minor === 5 && patch >= 1))))) {
    return {
      warning:
        `npm ${version} cannot use trusted publishing (OIDC), which needs npm 11.5.1 or later ` +
        `(Node.js 24's npm, or "npm install --global npm@11"): every package is published with ${token}`,
    }
  }
  return { note: `npm ${version}: trusted publishing (OIDC) for each package that trusts this workflow on npmjs.com, ${token} for any other` }
}

/** The version of the npm `publish` runs. */
function npmVersion() {
  const [command, argv, spawnOptions] = npmCommand(['--version'])
  const result = spawnSync(command, argv, { ...spawnOptions, encoding: 'utf8' })
  return result.status === 0 ? result.stdout.trim() : 'unknown'
}

/**
 * Whether `name@version` is already on the registry, asked with `npm view`
 * in `cwd` (so that npm reads the same configuration as `npm publish`
 * there). "Not found" (E404: no such package yet) is false; any other
 * failure - network, authentication - throws, as nothing can be concluded.
 */
export function isPublished(name, version, { cwd, registry } = {}) {
  const args = ['view', `${name}@${version}`, 'version', '--json']
  if (registry) args.push('--registry', registry)
  const [command, argv, spawnOptions] = npmCommand(args)
  const result = spawnSync(command, argv, { ...spawnOptions, cwd, encoding: 'utf8' })
  if (result.error) throw result.error.code === 'ENOENT' ? new Error(`'${command}' was not found in PATH`) : result.error
  const output = `${result.stdout ?? ''}${result.stderr ?? ''}`
  if (result.status !== 0) {
    if (/\bE404\b/.test(output)) return false
    throw new Error(`could not check whether ${name}@${version} is published: npm ${args.join(' ')} exited with code ${result.status}\n${output.trim()}`)
  }
  // An existing package without that version prints nothing.
  const text = (result.stdout ?? '').trim()
  if (!text) return false
  let found
  try {
    found = JSON.parse(text)
  } catch {
    found = text
  }
  return [found].flat().includes(version)
}

/**
 * Publishes the platform packages and then the main package with
 * `npm publish`. With `dryRun`, npm packs and reports but uploads nothing.
 *
 * Resumable: a package whose version is already on the registry is skipped,
 * so after a partial failure (a network error, a rate limit) the same
 * command publishes the rest. The main package goes last, once every
 * platform package is there - it only becomes installable with them.
 * Returns the directories published (with `dryRun`: that would be).
 */
export function publish(options) {
  const project = loadProject(resolve(options.cwd ?? '.'))
  const dirs = publishPlan(project)
  if (options.provenance) checkProvenance(project, dirs)

  const oidc = trustedPublishing(process.env, npmVersion)
  if (oidc?.warning) console.warn(`napi-zig: warning: ${oidc.warning}`)
  if (oidc?.note) console.log(`napi-zig: ${oidc.note}`)

  const args = ['publish', '--access', options.access ?? 'public']
  if (options.tag) args.push('--tag', options.tag)
  if (options.otp) args.push('--otp', options.otp)
  if (options.provenance) args.push('--provenance')
  if (options.dryRun) args.push('--dry-run')

  const pending = []
  const skipped = []
  for (const dir of dirs) {
    const manifest = JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8'))
    const registry = manifest.publishConfig?.registry
    if (isPublished(manifest.name, manifest.version, { cwd: dir, registry })) {
      console.log(`napi-zig: ${manifest.name}@${manifest.version} is already published, skipping`)
      skipped.push(dir)
    } else {
      pending.push(dir)
    }
  }
  if (!pending.length) {
    console.log(`napi-zig: all ${dirs.length} packages are already published, nothing to do`)
    return []
  }

  for (const dir of pending) {
    console.log(`napi-zig: ${options.dryRun ? '[dry run] ' : ''}npm ${args.join(' ')}  (in ${dir})`)
    const [command, argv, spawnOptions] = npmCommand(args)
    run(command, argv, { ...spawnOptions, cwd: dir })
  }
  const already = skipped.length ? ` (${skipped.length} already published, skipped)` : ''
  console.log(
    options.dryRun
      ? `napi-zig: dry run complete, ${pending.length} packages checked, nothing was uploaded${already}`
      : `napi-zig: published ${pending.length} packages${already}`,
  )
  return pending
}
