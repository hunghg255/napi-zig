#!/usr/bin/env node
// Runs the GitHub workflow that `napi-zig new` generates, on this machine:
//
//   node tools/run-generated-ci.mjs <variant> [--jobs build,test,publish]
//     [--os <runner label>] [--work <dir>] [--artifacts <dir>]
//     [--actionlint <path>]
//   node tools/run-generated-ci.mjs --list
//
// A variant is a set of `napi-zig new` options (VARIANTS below). The project
// is generated with this checkout's CLI (`--napi-path` to this checkout, and
// the CLI's devDependency replaced by `npm pack` of cli/: the only edit made
// to what `new` writes). Its .github/workflows/ci.yml is then read as YAML
// and its jobs are run in order, each in a fresh copy of the generated
// project, as a fresh checkout of its first commit (no lockfile) would be:
//
//   - `run:` steps run as GitHub runs them (bash -e, or pwsh on Windows,
//     with `shell:`, `working-directory:` and `env:` honoured, CI=true, and
//     `${{ }}` expressions evaluated);
//   - setup actions are checked rather than run: the job that runs this
//     script has set up Zig, Node.js, pnpm and Bun, and their versions must
//     be the ones the step asks for;
//   - upload-artifact/download-artifact move files through a directory
//     (`--artifacts`), with their path patterns and without hidden files
//     (unless `include-hidden-files`), so a file the build job does not
//     upload is missing in the test and publish jobs;
//   - of the test job's matrix, the combinations for this runner (`--os`,
//     the Node.js major running this script, its architecture) run; at
//     least one must, and their test runs must pass with nothing skipped;
//   - the publish job runs on a pretend v<version> tag of a pretend
//     napi-zig-ci/<variant> repository, with `--dry-run` added to
//     `napi-zig publish` (it checks every package, npm packs them and
//     uploads nothing; npm makes no provenance statement on a dry run).
//     A job with `id-token: write` gets what GitHub gives it for OIDC - a
//     URL to ask for an ID token, served here, which hands out none - so
//     its npm tries trusted publishing as on GitHub, then goes on without
//     a token: each package `napi-zig publish` publishes must have asked
//     for an ID token for registry.npmjs.org (an npm older than 11.5.1
//     asks for none);
//   - `npm install --global [--force] <package>` installs into a directory of the
//     job's (on a GitHub runner, as it is), and `corepack enable` its shims
//     into another, both first in PATH for the job's next steps, not next
//     to this machine's node.
//     `corepack enable` needs Corepack installed by an earlier step of the
//     job: Node.js 25 and later do not bundle it.
//
// Before any job runs, every `runs-on` of the workflow (each matrix
// combination) must be a GitHub-hosted runner label, and with
// `--actionlint` (or $ACTIONLINT) the workflow must pass actionlint.
//
// The YAML is read by tools/workflow-yaml.mjs (no dependencies; strict
// about what it does not support). See .github/workflows/generated-ci.yml
// for how CI runs this on each OS.
import { spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { createInterface } from 'node:readline'
import { tmpdir } from 'node:os'
import { delimiter, dirname, isAbsolute, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { parseWorkflowYaml } from './workflow-yaml.mjs'

const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const cliDir = join(repo, 'cli')
const CLI_PACKAGE = '@hunghg255/napi-zig-cli'

/**
 * The projects CI generates: `napi-zig new` options, and a `packageManager`
 * field to add as `corepack use` would (without one Corepack runs Yarn 1).
 */
export const VARIANTS = {
  npm: { args: [] },
  pnpm: { args: ['--package-manager', 'pnpm'] },
  yarn: { args: ['--package-manager', 'yarn'] },
  // Yarn 4 with the .yarnrc.yml `new` writes: node_modules, mutable installs.
  'yarn-berry': { args: ['--package-manager', 'yarn', '--targets', 'linux-x64-gnu,win32-x64,wasm32-wasi'], packageManager: 'yarn@4.19.0' },
  bun: { args: ['--package-manager', 'bun'] },
  'wasm-threads': { args: ['--wasm', '--threads'] },
  // Cross targets no runner tests, darwin-x64 (Rosetta 2 on Apple silicon)
  // and a wasm build standing in on Windows and macOS arm64, through pnpm.
  targets: { args: ['--targets', 'linux-x64-gnu,linux-arm64-musl,win32-arm64,darwin-x64,wasm32-wasi', '--package-manager', 'pnpm'] },
}

/**
 * GitHub-hosted runner labels (docs: "GitHub-hosted runners", standard and
 * arm64 runners for public repositories). A generated `runs-on` must be one.
 */
export const RUNNER_LABELS = [
  'ubuntu-latest', 'ubuntu-24.04', 'ubuntu-22.04', 'ubuntu-24.04-arm', 'ubuntu-22.04-arm',
  'macos-latest', 'macos-26', 'macos-15', 'macos-14', 'macos-15-intel',
  'windows-latest', 'windows-2025', 'windows-2022', 'windows-11-arm',
]

/** The label of the runner this is, by default: what `--os` says otherwise. */
function defaultRunnerLabel() {
  const arch = runnerArch()
  if (process.platform === 'linux') return arch === 'arm64' ? 'ubuntu-24.04-arm' : 'ubuntu-latest'
  if (process.platform === 'darwin') return 'macos-latest'
  if (process.platform === 'win32') return arch === 'arm64' ? 'windows-11-arm' : 'windows-latest'
  throw new Error(`no GitHub runner runs ${process.platform}`)
}

/** The machine's architecture (an x64 Node.js under Rosetta 2 says x64; the runner does not). */
function runnerArch() {
  const fromRunner = { X64: 'x64', ARM64: 'arm64', X86: 'ia32', ARM: 'arm' }[process.env.RUNNER_ARCH ?? '']
  return fromRunner ?? process.arch
}

// ---------------------------------------------------------------------------
// Expressions: the part of GitHub's `${{ }}` language workflows use.

/** Evaluates a GitHub Actions expression against `context` ({ env, matrix, github, secrets, ... }). */
export function evaluate(source, context) {
  const tokens = []
  const lexer = /\s*(?:(\d+(?:\.\d+)?)|'((?:[^']|'')*)'|(==|!=|<=|>=|&&|\|\||[<>!().,[\]])|([A-Za-z_][A-Za-z0-9_-]*))/y
  let index = 0
  source = source.trim()
  while (index < source.length) {
    lexer.lastIndex = index
    const match = lexer.exec(source)
    if (!match) throw new Error(`cannot read expression at ${JSON.stringify(source.slice(index))} in ${JSON.stringify(source)}`)
    index = lexer.lastIndex
    if (match[1] !== undefined) tokens.push({ kind: 'value', value: Number(match[1]) })
    else if (match[2] !== undefined) tokens.push({ kind: 'value', value: match[2].replaceAll("''", "'") })
    else if (match[3] !== undefined) tokens.push({ kind: 'op', value: match[3] })
    else tokens.push({ kind: 'name', value: match[4] })
  }
  let position = 0
  const peek = (value) => tokens[position]?.kind === 'op' && tokens[position].value === value
  const expect = (value) => {
    if (!peek(value)) throw new Error(`expected '${value}' in ${JSON.stringify(source)}`)
    position++
  }
  const truthy = (value) => !(value === false || value === 0 || value === '' || value === null || value === undefined || Number.isNaN(value))
  const loose = (a, b) => {
    if (typeof a === 'string' && typeof b === 'string') return a.toLowerCase() === b.toLowerCase()
    if (typeof a === typeof b) return a === b
    const number = (value) => (value === null || value === undefined ? 0 : typeof value === 'boolean' ? Number(value) : value === '' ? 0 : Number(value))
    return number(a) === number(b)
  }
  const functions = {
    startswith: (a, b) => String(a ?? '').toLowerCase().startsWith(String(b ?? '').toLowerCase()),
    endswith: (a, b) => String(a ?? '').toLowerCase().endsWith(String(b ?? '').toLowerCase()),
    contains: (a, b) => (Array.isArray(a) ? a.some((item) => loose(item, b)) : String(a ?? '').toLowerCase().includes(String(b ?? '').toLowerCase())),
    format: (text, ...args) => String(text).replace(/\{(\d+)\}/g, (match, n) => String(args[Number(n)] ?? '')),
    tojson: (value) => JSON.stringify(value, null, 2),
  }
  const or = () => {
    let left = and()
    while (peek('||')) {
      position++
      const right = and()
      left = truthy(left) ? left : right
    }
    return left
  }
  const and = () => {
    let left = comparison()
    while (peek('&&')) {
      position++
      const right = comparison()
      left = truthy(left) ? right : left
    }
    return left
  }
  const comparison = () => {
    const left = unary()
    for (const op of ['==', '!=', '<=', '>=', '<', '>']) {
      if (!peek(op)) continue
      position++
      const right = unary()
      if (op === '==') return loose(left, right)
      if (op === '!=') return !loose(left, right)
      return { '<': left < right, '>': left > right, '<=': left <= right, '>=': left >= right }[op]
    }
    return left
  }
  const unary = () => {
    if (peek('!')) {
      position++
      return !truthy(unary())
    }
    return primary()
  }
  const primary = () => {
    const token = tokens[position++]
    if (!token) throw new Error(`unexpected end of ${JSON.stringify(source)}`)
    if (token.kind === 'value') return token.value
    if (token.kind === 'op' && token.value === '(') {
      const value = or()
      expect(')')
      return value
    }
    if (token.kind !== 'name') throw new Error(`unexpected '${token.value}' in ${JSON.stringify(source)}`)
    const literal = { true: true, false: false, null: null }
    if (token.value in literal) return literal[token.value]
    if (peek('(')) {
      position++
      const args = []
      while (!peek(')')) {
        args.push(or())
        if (!peek(')')) expect(',')
      }
      position++
      const fn = functions[token.value.toLowerCase()]
      if (!fn) throw new Error(`unknown function ${token.value}() in ${JSON.stringify(source)}`)
      return fn(...args)
    }
    if (!(token.value in context)) throw new Error(`unknown context '${token.value}' in ${JSON.stringify(source)}`)
    let value = context[token.value]
    for (;;) {
      if (peek('.')) {
        position++
        const name = tokens[position++]
        if (name?.kind !== 'name') throw new Error(`expected a property name in ${JSON.stringify(source)}`)
        value = value?.[name.value] ?? null
      } else if (peek('[')) {
        position++
        const key = or()
        expect(']')
        value = value?.[key] ?? null
      } else {
        return value
      }
    }
  }
  const result = or()
  if (position !== tokens.length) throw new Error(`unexpected '${tokens[position].value}' in ${JSON.stringify(source)}`)
  return result
}

/** A string with its `${{ }}` expressions replaced by their values (as GitHub does in run, with, env...). */
export function interpolate(text, context) {
  if (typeof text !== 'string') return text
  return text.replace(/\$\{\{([\s\S]*?)\}\}/g, (match, source) => {
    const value = evaluate(source, context)
    return value === null || value === undefined ? '' : typeof value === 'object' ? JSON.stringify(value) : String(value)
  })
}

/** An `if:` condition: an expression with or without `${{ }}`. */
function condition(text, context) {
  if (text === undefined) return true
  if (typeof text === 'boolean') return text
  const source = String(text).trim().replace(/^\$\{\{([\s\S]*)\}\}$/, '$1')
  const value = evaluate(source, context)
  return !(value === false || value === 0 || value === '' || value === null)
}

/** A job's matrix combinations, with GitHub's `include`/`exclude` rules. */
export function expandMatrix(matrix) {
  if (!matrix) return [{}]
  const { include = [], exclude = [], ...axes } = matrix
  let combos = [{}]
  for (const [key, values] of Object.entries(axes)) {
    if (!Array.isArray(values)) throw new Error(`matrix.${key} is not a list`)
    combos = combos.flatMap((combo) => values.map((value) => ({ ...combo, [key]: value })))
  }
  const matches = (combo, entry) => Object.entries(entry).every(([key, value]) => combo[key] === value)
  if (!Object.keys(axes).length) combos = []
  combos = combos.filter((combo) => !exclude.some((entry) => matches(combo, entry)))
  const original = combos.map((combo) => ({ ...combo }))
  const added = []
  for (const entry of include) {
    // Merged into every original combination it overwrites no original value of...
    let merged = false
    combos.forEach((combo, i) => {
      if (Object.entries(entry).every(([key, value]) => !(key in original[i]) || original[i][key] === value)) {
        Object.assign(combo, entry)
        merged = true
      }
    })
    // ...or a combination of its own.
    if (!merged) added.push({ ...entry })
  }
  return [...combos, ...added]
}

// ---------------------------------------------------------------------------

function sh(command, args, options = {}) {
  console.log(`$ ${[command, ...args].join(' ')}`)
  const result = spawnSync(command, args, { stdio: 'inherit', ...options })
  if (result.error) throw result.error
  if (result.status !== 0) throw new Error(`${command} ${args.join(' ')} exited with code ${result.status}`)
}

function output(command, args, options = {}) {
  const result = spawnSync(command, args, { encoding: 'utf8', shell: process.platform === 'win32', ...options })
  if (result.error) throw result.error
  if (result.status !== 0) throw new Error(`${command} ${args.join(' ')} exited with code ${result.status}: ${result.stderr}`)
  return result.stdout.trim()
}

/**
 * The files in `dir` an upload-artifact `path:` pattern list selects (paths
 * relative to dir). As upload-artifact (from 4.4), without hidden files - a
 * name, or a directory in its path, starting with "." - unless
 * `includeHidden`.
 */
export function matchArtifactPaths(dir, patterns, { includeHidden = false } = {}) {
  const found = new Set()
  for (const raw of patterns.split('\n').map((line) => line.trim()).filter(Boolean)) {
    if (raw.startsWith('!') || raw.includes('**')) throw new Error(`upload-artifact pattern ${raw}: not supported by this runner`)
    const parts = raw.split('/').filter((part) => part !== '.')
    const toRegExp = (part) => new RegExp(`^${part.replace(/[.+^${}()|[\]\\]/g, '\\$&').replaceAll('*', '[^/]*').replaceAll('?', '[^/]')}$`)
    let current = ['']
    for (const part of parts) {
      const re = toRegExp(part)
      current = current.flatMap((base) => {
        const full = join(dir, base)
        if (!existsSync(full) || !statSync(full).isDirectory()) return []
        return readdirSync(full).filter((name) => re.test(name)).map((name) => (base ? `${base}/${name}` : name))
      })
    }
    for (const path of current) {
      const full = join(dir, path)
      const files = statSync(full).isDirectory() ? walk(full).map((file) => relative(dir, file).replaceAll('\\', '/')) : [path]
      for (const file of files) if (includeHidden || !file.split('/').some((part) => part.startsWith('.'))) found.add(file)
    }
  }
  return [...found].sort()
}

function walk(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => (entry.isDirectory() ? walk(join(dir, entry.name)) : [join(dir, entry.name)]))
}

/** Whether `version` (x.y.z) satisfies `^a.b.c` (or is exactly it). */
function satisfiesCaret(range, version) {
  const match = /^\^?(\d+)\.(\d+)\.(\d+)$/.exec(range)
  if (!match) return false
  const [major, minor, patch] = version.split('.').map(Number)
  const [a, b, c] = match.slice(1).map(Number)
  if (!range.startsWith('^')) return major === a && minor === b && patch === c
  return major === a && (minor > b || (minor === b && patch >= c))
}

/**
 * What a job with `id-token: write` gets for OIDC, as on GitHub: a URL to
 * ask for an ID token, and a token to ask with. Served by a process of its
 * own (the steps run synchronously), which logs each request as a JSON
 * line to `log` and answers with no token, so that npm goes on as it does
 * where it gets none (and nothing is sent to the registry). Resolves to
 * `{ env, requests(), stop() }`.
 */
export async function startOidcServer(log) {
  const token = 'napi-zig-ci-request-token'
  const source = `
    const { appendFileSync } = require('node:fs')
    const server = require('node:http').createServer((req, res) => {
      appendFileSync(process.argv[1], JSON.stringify({ method: req.method, url: req.url, authorization: req.headers.authorization ?? null }) + '\\n')
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end('{}')
    })
    server.listen(0, '127.0.0.1', () => console.log(server.address().port))
  `
  writeFileSync(log, '')
  const child = spawn(process.execPath, ['-e', source, log], { stdio: ['ignore', 'pipe', 'inherit'] })
  const port = await new Promise((resolvePort, reject) => {
    child.once('error', reject)
    child.once('exit', (code) => reject(new Error(`the OIDC stand-in exited with code ${code}`)))
    createInterface({ input: child.stdout }).once('line', (line) => resolvePort(Number(line)))
  })
  child.removeAllListeners('exit')
  return {
    env: {
      GITHUB_ACTIONS: 'true',
      ACTIONS_ID_TOKEN_REQUEST_URL: `http://127.0.0.1:${port}/token?api-version=2.0`,
      ACTIONS_ID_TOKEN_REQUEST_TOKEN: token,
    },
    requests: () => readFileSync(log, 'utf8').split('\n').filter(Boolean).map((line) => JSON.parse(line)),
    stop: () => child.kill(),
  }
}

/** Whether a job (or else the workflow) grants `id-token: write`. */
function grantsIdToken(workflow, job) {
  const permissions = job.permissions ?? workflow.permissions
  if (permissions === 'write-all') return true
  return typeof permissions === 'object' && permissions !== null && permissions['id-token'] === 'write'
}

class Runner {
  constructor({ variant, work, artifacts, os, actionlint }) {
    this.variantName = variant
    this.variant = VARIANTS[variant]
    if (!this.variant) throw new Error(`unknown variant '${variant}' (expected ${Object.keys(VARIANTS).join(', ')})`)
    this.work = work
    this.artifacts = artifacts ?? join(work, 'artifacts')
    this.os = os
    this.actionlint = actionlint
    this.name = `@napi-zig-ci/${variant}`
    this.addonName = variant
    this.testSummaries = []
  }

  /** `napi-zig new` into work/source/<name>, and this checkout's CLI as its devDependency. */
  generate() {
    const packed = join(this.work, 'cli-package')
    const source = join(this.work, 'source')
    // (What an earlier run left: `new` wants an empty directory.)
    for (const dir of [packed, source]) rmSync(dir, { recursive: true, force: true })
    mkdirSync(packed, { recursive: true })
    const [{ filename }] = JSON.parse(output('npm', ['pack', '--json', '--pack-destination', packed], { cwd: cliDir }))
    // (Named after its contents: Yarn 1 caches a file: tarball by its path,
    // and would install the CLI of an earlier run.)
    const hash = createHash('sha256').update(readFileSync(join(packed, filename))).digest('hex').slice(0, 12)
    const tarball = join(packed, filename.replace(/\.tgz$/, `-${hash}.tgz`))
    renameSync(join(packed, filename), tarball)
    mkdirSync(source, { recursive: true })
    sh(process.execPath, [join(cliDir, 'bin', 'napi-zig.mjs'), 'new', this.name, '--napi-path', repo, ...this.variant.args], { cwd: source })
    this.source = join(source, this.addonName)

    const pkgPath = join(this.source, 'package.json')
    const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))
    const cliVersion = JSON.parse(readFileSync(join(cliDir, 'package.json'), 'utf8')).version
    const range = pkg.devDependencies?.[CLI_PACKAGE]
    if (!range || !satisfiesCaret(range, cliVersion)) {
      throw new Error(`the generated package.json asks for ${CLI_PACKAGE}@${range}, which ${cliVersion} (this checkout) does not satisfy`)
    }
    // (Relative, with /: every package manager reads it the same way. Each
    // job's copy of the project sits as deep as this one.)
    pkg.devDependencies[CLI_PACKAGE] = `file:${relative(this.source, tarball).replaceAll('\\', '/')}`
    if (this.variant.packageManager) pkg.packageManager = this.variant.packageManager
    writeFileSync(pkgPath, JSON.stringify(pkg, null, 2) + '\n')
    console.log(`napi-zig-ci: ${CLI_PACKAGE} is ${pkg.devDependencies[CLI_PACKAGE]}${pkg.packageManager ? `, packageManager ${pkg.packageManager}` : ''}`)
  }

  load() {
    const file = join(this.source, '.github', 'workflows', 'ci.yml')
    this.workflowFile = file
    this.workflow = parseWorkflowYaml(readFileSync(file, 'utf8'))
    this.pkg = JSON.parse(readFileSync(join(this.source, 'package.json'), 'utf8'))
  }

  lint() {
    const actionlint = this.actionlint
    if (!actionlint) {
      console.log('napi-zig-ci: actionlint not given (--actionlint or $ACTIONLINT), not linted')
      return
    }
    // (shellcheck is used where it is on PATH, as actionlint does.)
    sh(actionlint, ['-no-color', this.workflowFile], { cwd: this.source })
    console.log('napi-zig-ci: actionlint found nothing')
  }

  /** Every runs-on, of every matrix combination, is a GitHub-hosted runner label. */
  checkRunnerLabels() {
    for (const [id, job] of Object.entries(this.workflow.jobs)) {
      for (const matrix of expandMatrix(job.strategy?.matrix)) {
        const label = interpolate(job['runs-on'], this.context({ matrix }))
        if (!RUNNER_LABELS.includes(label)) throw new Error(`job ${id}: runs-on ${JSON.stringify(label)} is not a GitHub-hosted runner label (${RUNNER_LABELS.join(', ')})`)
      }
    }
  }

  context({ matrix = {}, env = {}, ref = 'refs/heads/main' } = {}) {
    return {
      env,
      matrix,
      secrets: {},
      vars: {},
      inputs: {},
      steps: {},
      needs: {},
      strategy: {},
      job: {},
      github: { ref, ref_name: ref.replace(/^refs\/(heads|tags)\//, ''), event_name: 'push', workspace: '', server_url: 'https://github.com', repository: `napi-zig-ci/${this.variantName}` },
      runner: { os: { linux: 'Linux', darwin: 'macOS', win32: 'Windows' }[process.platform], arch: runnerArch().toUpperCase(), temp: tmpdir() },
    }
  }

  /** The jobs in an order that respects `needs`. */
  order(jobs) {
    const done = []
    const visit = (id, path = []) => {
      if (done.includes(id)) return
      if (path.includes(id)) throw new Error(`jobs depend on each other: ${[...path, id].join(' -> ')}`)
      const job = this.workflow.jobs[id]
      if (!job) throw new Error(`no job '${id}' in the workflow`)
      for (const need of [job.needs ?? []].flat()) visit(need, [...path, id])
      done.push(id)
    }
    for (const id of Object.keys(this.workflow.jobs)) visit(id)
    return done.filter((id) => jobs.includes(id) || jobs.includes('all'))
  }

  run(jobs) {
    const order = this.order(jobs)
    const missing = jobs.filter((id) => id !== 'all' && !this.workflow.jobs[id])
    if (missing.length) throw new Error(`the workflow has no ${missing.join(', ')} job (it has ${Object.keys(this.workflow.jobs).join(', ')})`)
    for (const id of order) this.runJob(id)
  }

  runJob(id) {
    const job = this.workflow.jobs[id]
    const workflowEnv = this.workflow.env ?? {}
    let ref = 'refs/heads/main'
    if (job.if !== undefined) {
      // (The publish job: it must not run on a branch, and runs on a tag.)
      const tag = `refs/tags/v${this.pkg.version}`
      if (condition(job.if, this.context({ ref }))) throw new Error(`job ${id}: its if (${job.if}) is true on ${ref} too`)
      if (!condition(job.if, this.context({ ref: tag }))) throw new Error(`job ${id}: its if (${job.if}) is false on ${tag}`)
      ref = tag
      console.log(`napi-zig-ci: job ${id} runs as on ${tag}`)
    }

    const combos = expandMatrix(job.strategy?.matrix).filter((matrix) => this.forThisRunner(id, job, matrix))
    if (!combos.length) {
      const all = expandMatrix(job.strategy?.matrix).map((matrix) => interpolate(job['runs-on'], this.context({ matrix })))
      throw new Error(`job ${id}: no combination runs here (${this.os}, Node.js ${process.versions.node} ${process.arch}); it runs on ${[...new Set(all)].join(', ')}`)
    }
    for (const matrix of combos) {
      const name = job.name ? interpolate(job.name, this.context({ matrix, env: workflowEnv, ref })) : id
      console.log(`\n=== job ${name} (${this.variantName}) ===`)
      const workspace = join(this.work, id, this.addonName)
      rmSync(workspace, { recursive: true, force: true })
      cpSync(this.source, workspace, { recursive: true })
      const testsBefore = this.testSummaries.length
      // Directories this job adds to PATH (global npm installs, corepack's
      // shims), and the packages it installed globally.
      this.jobPath = []
      this.jobInstalled = []
      // OIDC, where the job may ask for an ID token.
      this.jobEnv = grantsIdToken(this.workflow, job) && this.oidc ? this.oidc.env : {}
      const oidcBefore = this.oidc?.requests().length ?? 0
      this.publishedPackages = null
      for (const [index, step] of (job.steps ?? []).entries()) {
        const jobEnv = { ...workflowEnv, ...(job.env ?? {}) }
        const context = this.context({ matrix, env: jobEnv, ref })
        const env = Object.fromEntries(Object.entries({ ...jobEnv, ...(step.env ?? {}) }).map(([key, value]) => [key, interpolate(String(value), { ...context, env: jobEnv })]))
        if (!condition(step.if, { ...context, env })) {
          console.log(`--- step ${index + 1}: skipped (if: ${step.if})`)
          continue
        }
        const label = step.name ?? step.uses ?? step.run.split('\n')[0]
        console.log(`\n--- step ${index + 1}: ${interpolate(label, context)}`)
        if (step.uses) this.action(step, { ...context, env }, workspace)
        else this.runStep(step, { ...context, env }, env, workspace, id)
      }
      if (this.publishedPackages !== null) this.checkTrustedPublishing(name, job, this.oidc?.requests().slice(oidcBefore) ?? [])
      if (id === 'test') {
        const runs = this.testSummaries.slice(testsBefore)
        if (!runs.length) throw new Error(`job ${name}: no test run reported its results`)
        for (const { pass, fail, skipped } of runs) {
          if (!(pass > 0) || fail > 0 || skipped > 0) throw new Error(`job ${name}: tests passed ${pass}, failed ${fail}, skipped ${skipped}`)
        }
        console.log(`napi-zig-ci: job ${name}: ${runs.map((run) => `${run.pass} passed`).join(', ')}, none skipped`)
      }
    }
  }

  /**
   * After a job that ran `napi-zig publish`: it may ask for an ID token,
   * and its npm asked for one, for registry.npmjs.org, for each package -
   * what trusted publishing needs, short of a package that trusts the
   * workflow.
   */
  checkTrustedPublishing(name, job, requests) {
    if (!grantsIdToken(this.workflow, job)) throw new Error(`job ${name}: no id-token: write, which trusted publishing needs`)
    const asked = requests.filter((request) => {
      const url = new URL(request.url, 'http://localhost')
      return url.pathname === '/token' && url.searchParams.get('audience') === 'npm:registry.npmjs.org' && request.authorization === `Bearer ${this.oidc.env.ACTIONS_ID_TOKEN_REQUEST_TOKEN}`
    })
    if (asked.length !== this.publishedPackages) {
      throw new Error(
        `job ${name}: npm asked for ${asked.length} ID token(s) for registry.npmjs.org, for ${this.publishedPackages} packages ` +
          `(trusted publishing needs npm 11.5.1 or later: ${requests.length} request(s) in all)`,
      )
    }
    console.log(`napi-zig-ci: job ${name}: npm asked for an ID token for each of the ${asked.length} packages (trusted publishing)`)
  }

  /** Whether a matrix combination of a job is the one this runner can be. */
  forThisRunner(id, job, matrix) {
    const context = this.context({ matrix, env: this.workflow.env ?? {} })
    if (interpolate(job['runs-on'], context) !== this.os) return false
    // (The Node.js and its architecture: what setup-node would install.)
    for (const step of job.steps ?? []) {
      if (!/^actions\/setup-node@/.test(step.uses ?? '')) continue
      const version = interpolate(String(step.with?.['node-version'] ?? ''), context)
      const arch = interpolate(String(step.with?.architecture ?? ''), context)
      if (version && version !== process.versions.node.split('.')[0]) return false
      if ((arch || runnerArch()) !== process.arch) return false
    }
    return true
  }

  action(step, context, workspace) {
    const [action] = step.uses.split('@')
    const inputs = Object.fromEntries(Object.entries(step.with ?? {}).map(([key, value]) => [key, interpolate(String(value), context)]))
    switch (action) {
      case 'actions/checkout':
        console.log('(the job\'s copy of the generated project)')
        return
      case 'mlugg/setup-zig': {
        const version = output('zig', ['version'])
        if (inputs.version && version !== inputs.version) throw new Error(`${step.uses} asks for Zig ${inputs.version}, this is ${version}`)
        console.log(`(zig ${version})`)
        return
      }
      case 'actions/setup-node': {
        const major = process.versions.node.split('.')[0]
        if (inputs['node-version'] && inputs['node-version'] !== major) throw new Error(`${step.uses} asks for Node.js ${inputs['node-version']}, this is ${process.version}`)
        if ((inputs.architecture || runnerArch()) !== process.arch) throw new Error(`${step.uses} asks for a ${inputs.architecture || runnerArch()} Node.js, this is ${process.arch}`)
        if (inputs.cache) throw new Error(`${step.uses}: cache: ${inputs.cache} fails without a lockfile, which a new project does not have`)
        // (From v5 it caches by itself where package.json names npm as its package manager; from v6 only there.)
        const manager = this.pkg.packageManager ?? this.pkg.devEngines?.packageManager?.name ?? ''
        if (inputs['package-manager-cache'] !== 'false' && /^npm(@|$)/.test(manager)) {
          throw new Error(`${step.uses}: caches by itself, as package.json names npm as its package manager, which fails without a lockfile`)
        }
        console.log(`(node ${process.version} ${process.arch}${inputs['registry-url'] ? `, registry ${inputs['registry-url']}` : ''})`)
        return
      }
      case 'pnpm/action-setup': {
        const version = output('pnpm', ['--version'])
        if (inputs.version && version.split('.')[0] !== inputs.version.split('.')[0]) throw new Error(`${step.uses} asks for pnpm ${inputs.version}, this is ${version}`)
        console.log(`(pnpm ${version})`)
        return
      }
      case 'oven-sh/setup-bun':
        console.log(`(bun ${output('bun', ['--version'])})`)
        return
      case 'actions/upload-artifact': {
        if (!inputs.name || !inputs.path) throw new Error(`${step.uses} needs a name and a path here`)
        if ((inputs.archive ?? 'true') !== 'true') throw new Error(`${step.uses}: archive: ${inputs.archive} is not supported by this runner`)
        const files = matchArtifactPaths(workspace, inputs.path, { includeHidden: inputs['include-hidden-files'] === 'true' })
        if (!files.length && (inputs['if-no-files-found'] ?? 'warn') === 'error') throw new Error(`${step.uses}: no files match ${inputs.path}`)
        const dest = join(this.artifacts, inputs.name)
        rmSync(dest, { recursive: true, force: true })
        for (const file of files) cpSync(join(workspace, file), join(dest, file))
        console.log(`(uploaded ${inputs.name}: ${files.join(', ')})`)
        return
      }
      case 'actions/download-artifact': {
        if (!inputs.name) throw new Error(`${step.uses} needs a name here`)
        const from = join(this.artifacts, inputs.name)
        if (!existsSync(from)) throw new Error(`${step.uses}: no artifact ${inputs.name} (in ${this.artifacts})`)
        const dest = resolve(workspace, inputs.path ?? '.')
        cpSync(from, dest, { recursive: true })
        console.log(`(downloaded ${inputs.name}: ${walk(from).map((file) => relative(from, file).replaceAll('\\', '/')).join(', ')})`)
        return
      }
      default:
        throw new Error(`${step.uses}: this runner does not know this action`)
    }
  }

  runStep(step, context, env, workspace, jobId) {
    let script = interpolate(step.run, context)
    if (/\bnapi-zig publish\b/.test(script)) {
      // Check and pack every package, upload nothing.
      script = script.replace(/\bnapi-zig publish\b(.*)/g, (line, rest) => `napi-zig publish${rest} --dry-run`)
      console.log(`(a dry run: ${script.trim()})`)
      // (The platform packages and the main one: none of them is on npm.)
      const npmDir = join(workspace, 'npm')
      this.publishedPackages = 1 + (existsSync(npmDir) ? readdirSync(npmDir).filter((dir) => existsSync(join(npmDir, dir, 'package.json'))).length : 0)
    }
    const globalInstall = /^(\s*npm (?:install|i) (?:--global|-g) (?:--force )?)(\S+)\s*$/gm
    const installs = [...script.matchAll(globalInstall)]
    if (installs.length > 0) {
      for (const [, , spec] of installs) this.jobInstalled.push(spec.replace(/(.)@.*$/, '$1'))
      if (process.env.GITHUB_ACTIONS === 'true') {
        // A GitHub runner, which is thrown away: next to its node, as there.
        console.log('(installed for real: this is a GitHub runner)')
      } else {
        // Into a directory of this job's, not next to this machine's node.
        const prefix = join(this.work, 'npm-global', jobId)
        mkdirSync(prefix, { recursive: true })
        script = script.replace(globalInstall, (line, start, spec) => `${start}--prefix "${prefix}" ${spec}`)
        this.jobPath.unshift(process.platform === 'win32' ? prefix : join(prefix, 'bin'))
        console.log(`(into ${prefix}, first in PATH for the rest of the job)`)
      }
    }
    if (/^\s*corepack enable\s*$/m.test(script)) {
      if (!this.jobInstalled.includes('corepack')) throw new Error('corepack enable: no earlier step of the job installs Corepack, which Node.js 25 and later do not bundle')
      // Into a directory of this job's, not next to this machine's node.
      const shims = join(this.work, 'corepack', jobId)
      mkdirSync(shims, { recursive: true })
      script = script.replace(/^(\s*corepack enable)\s*$/gm, `$1 --install-directory "${shims}"`)
      this.jobPath.unshift(shims)
      console.log(`(shims in ${shims}, first in PATH for the rest of the job)`)
    }
    const cwd = resolve(workspace, step['working-directory'] ?? '.')
    const shell = step.shell ?? this.workflow.jobs[jobId].defaults?.run?.shell ?? this.workflow.defaults?.run?.shell ?? (process.platform === 'win32' ? 'pwsh' : 'bash-default')
    const dir = mkdtempSync(join(this.work, 'step-'))
    let command
    let args
    if (shell === 'pwsh' || shell === 'powershell') {
      // As GitHub runs it: stop on errors, and exit with the last native exit code.
      const file = join(dir, 'step.ps1')
      writeFileSync(file, `$ErrorActionPreference = 'stop'\n${script}\nif ((Test-Path -LiteralPath variable:\\LASTEXITCODE)) { exit $LASTEXITCODE }\n`)
      command = shell === 'pwsh' ? 'pwsh' : 'powershell'
      args = ['-command', `. '${file}'`]
    } else if (shell === 'bash' || shell === 'bash-default') {
      const file = join(dir, 'step.sh')
      writeFileSync(file, script)
      command = 'bash'
      args = shell === 'bash' ? ['--noprofile', '--norc', '-eo', 'pipefail', file] : ['-e', file]
    } else if (shell === 'sh') {
      const file = join(dir, 'step.sh')
      writeFileSync(file, script)
      command = 'sh'
      args = ['-e', file]
    } else if (shell === 'cmd') {
      const file = join(dir, 'step.cmd')
      writeFileSync(file, script)
      command = 'cmd'
      args = ['/D', '/E:ON', '/V:OFF', '/S', '/C', `CALL "${file}"`]
    } else {
      throw new Error(`shell: ${shell} is not supported by this runner`)
    }
    console.log(script.trimEnd().split('\n').map((line) => `> ${line}`).join('\n'))
    const stepEnv = { ...process.env, CI: 'true', ...this.jobEnv, ...env }
    const pathKey = Object.keys(stepEnv).find((key) => key.toUpperCase() === 'PATH') ?? 'PATH'
    stepEnv[pathKey] = [...this.jobPath, stepEnv[pathKey]].join(delimiter)
    const result = spawnSync(command, args, { cwd, env: stepEnv, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 256 * 1024 * 1024 })
    process.stdout.write(result.stdout ?? '')
    process.stderr.write(result.stderr ?? '')
    rmSync(dir, { recursive: true, force: true })
    if (result.error) throw result.error
    if (result.status !== 0) throw new Error(`step exited with code ${result.status}: ${script.trim()}`)
    // A `node --test` run (TAP or spec reporter): its totals.
    const count = (name) => {
      const match = new RegExp(`^(?:# |\\u2139 )${name} (\\d+)$`, 'm').exec(result.stdout ?? '')
      return match ? Number(match[1]) : undefined
    }
    if (count('tests') !== undefined) this.testSummaries.push({ pass: count('pass'), fail: count('fail'), skipped: count('skipped') })
  }
}

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      jobs: { type: 'string', default: 'all' },
      os: { type: 'string' },
      work: { type: 'string' },
      artifacts: { type: 'string' },
      actionlint: { type: 'string' },
      list: { type: 'boolean' },
    },
  })
  if (values.list) {
    console.log(JSON.stringify(Object.keys(VARIANTS)))
    return
  }
  if (positionals.length !== 1) throw new Error(`usage: node tools/run-generated-ci.mjs <${Object.keys(VARIANTS).join('|')}> [--jobs build,test,publish] [--os <label>] [--work <dir>] [--artifacts <dir>] [--actionlint <path>]`)
  // (On Windows on this checkout's drive, as --napi-path needs.)
  const work = resolve(values.work ?? mkdtempSync(join(tmpdir(), 'napi-zig-ci-')))
  // It is emptied of what a run puts there: not the checkout, nor around it.
  const inside = (child, parent) => !relative(parent, child).startsWith('..') && !isAbsolute(relative(parent, child))
  if (inside(repo, work) || (inside(work, repo) && !inside(work, join(repo, '.zig-cache')))) {
    throw new Error(`--work ${work}: use a directory outside this checkout (or in its .zig-cache)`)
  }
  mkdirSync(work, { recursive: true })
  const runner = new Runner({
    variant: positionals[0],
    work,
    artifacts: values.artifacts && resolve(values.artifacts),
    os: values.os ?? defaultRunnerLabel(),
    actionlint: values.actionlint ?? process.env.ACTIONLINT,
  })
  console.log(`napi-zig-ci: variant ${positionals[0]} on ${runner.os}, in ${work}`)
  runner.generate()
  runner.load()
  runner.lint()
  runner.checkRunnerLabels()
  const jobs = values.jobs.split(',').map((id) => id.trim()).filter(Boolean)
  runner.oidc = await startOidcServer(join(work, 'oidc-requests.jsonl'))
  try {
    runner.run(jobs)
  } finally {
    runner.oidc.stop()
  }
  console.log(`\nnapi-zig-ci: ${positionals[0]}: the generated workflow's ${values.jobs} job(s) passed`)
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((err) => {
    console.error(`napi-zig-ci: ${err.message}`)
    process.exit(1)
  })
}
