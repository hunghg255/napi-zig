// `napi-zig new` and its starting points (1.19): --wasm [--threads],
// --targets, --no-ci, --package-manager. Each variant is generated, built
// with the real Zig (the host platform, or only its wasm build where that
// is the point), tested with its own `node --test` suite and checked by
// `napi-zig doctor`; the --wasm demo page is opened in Chromium where
// Playwright and its Chromium are installed.
import { test, describe, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { dirname, join, parse, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { DEFAULT_TARGETS, PACKAGE_MANAGERS, parseTargets, render, testRunners } from '../lib/new.mjs'
import { hostTargetId } from '../lib/targets.mjs'
import { RUNNER_LABELS, VARIANTS, evaluate, expandMatrix, interpolate, matchArtifactPaths } from '../../tools/run-generated-ci.mjs'
import { parseWorkflowYaml } from '../../tools/workflow-yaml.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')
const repo = resolve(here, '..', '..')
const WORKFLOW = join('.github', 'workflows', 'ci.yml')

function napiZig(args, cwd) {
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8' })
  return { ...result, output: `${result.stdout}${result.stderr}` }
}

function files(dir, base = dir) {
  return readdirSync(dir, { withFileTypes: true })
    .flatMap((entry) => (entry.isDirectory() ? files(join(dir, entry.name), base) : [relative(base, join(dir, entry.name)).replaceAll('\\', '/')]))
    .sort()
}

// emnapi from the repository's development dependencies (npm install at the
// root), linked into a project as its own install would put it.
const emnapi = ['@emnapi/core', '@emnapi/runtime', '@emnapi/wasi-threads', 'tslib']
const noEmnapi = !emnapi.every((name) => existsSync(join(repo, 'node_modules', name))) && 'emnapi is not installed (npm install at the repository root)'
function linkEmnapi(project) {
  for (const name of emnapi) {
    const link = join(project, 'node_modules', name)
    mkdirSync(dirname(link), { recursive: true })
    symlinkSync(join(repo, 'node_modules', name), link, 'junction')
  }
}

// Playwright's Chromium, for the demo page (not a dependency: `npm install
// --no-save playwright && npx playwright install chromium`).
const chromium = (() => {
  try {
    const { chromium } = createRequire(import.meta.url)('playwright')
    return existsSync(chromium.executablePath()) ? chromium : null
  } catch {
    return null
  }
})()

/** Serves the project's demo with demo/serve.mjs and returns what the page shows. */
async function openDemo(project) {
  const server = spawn(process.execPath, [join('demo', 'serve.mjs'), '--port', '0'], { cwd: project, stdio: ['ignore', 'pipe', 'pipe'] })
  let browser = null
  try {
    let output = ''
    const url = await new Promise((done, fail) => {
      server.stdout.on('data', (chunk) => {
        output += chunk
        const match = /http:\/\/\S+\/demo\//.exec(output)
        if (match) done(match[0])
      })
      server.stderr.on('data', (chunk) => (output += chunk))
      server.on('exit', (code) => fail(new Error(`demo/serve.mjs exited (${code}): ${output}`)))
    })
    browser = await chromium.launch()
    const page = await browser.newPage()
    const problems = []
    page.on('pageerror', (err) => problems.push(String(err)))
    await page.goto(url)
    await page.waitForSelector('body[data-status]', { timeout: 60_000 })
    return { status: await page.getAttribute('body', 'data-status'), text: await page.textContent('#output'), problems }
  } finally {
    await browser?.close()
    server.kill()
  }
}

/** Runs a project's tests: `{ status, pass, skipped, output }`. */
function runTests(project) {
  // (Not as a subtest of this run: a reporter of its own.)
  const env = { ...process.env }
  delete env.NODE_TEST_CONTEXT
  const run = spawnSync(process.execPath, ['--test', '--test-reporter=tap'], { cwd: project, encoding: 'utf8', timeout: 120_000, env })
  const count = (name) => Number(new RegExp(`^# ${name} (\\d+)$`, 'm').exec(run.stdout)?.[1])
  return { status: run.status, pass: count('pass'), skipped: count('skipped'), output: `${run.stdout}${run.stderr}` }
}

/** `napi-zig doctor --json` in a project: its errors and warnings. */
function doctor(project) {
  const result = napiZig(['doctor', '--json'], project)
  const report = JSON.parse(result.stdout)
  const problems = (status) => report.checks.filter((check) => check.status === status).map((check) => check.message)
  return { status: result.status, errors: problems('error'), warnings: problems('warning'), report }
}

describe('helpers', () => {
  test('render: sections and values', () => {
    const text = 'a {{X}}\n{{#ON}}\non\n{{/ON}}\n{{^ON}}\noff\n{{/ON}}\n  {{#OFF}}\n  nested {{#ON}}inline{{/ON}}\n  {{/OFF}}\nb{{#ON}} inline{{/ON}}{{^ON}} not{{/ON}} ${{ env.KEEP }} {{UNKNOWN}}\n'
    assert.equal(render(text, { X: 'x' }, { ON: true }), 'a x\non\nb inline ${{ env.KEEP }} {{UNKNOWN}}\n')
    assert.equal(render(text, { X: 'y' }, { OFF: true }), 'a y\noff\n  nested \nb not ${{ env.KEEP }} {{UNKNOWN}}\n')
    // Digits in names, sections inside sections.
    assert.equal(render('{{#A1}}\n{{#B_2}}\nboth\n{{/B_2}}\n{{/A1}}\nend', {}, { A1: true, B_2: true }), 'both\nend')
  })

  test('parseTargets', () => {
    assert.deepEqual(parseTargets(['linux-x64-gnu, darwin-arm64', 'wasm32-wasi']), ['linux-x64-gnu', 'darwin-arm64', 'wasm32-wasi'])
    assert.throws(() => parseTargets('linux-x64-gnu,plan9-x64'), /unknown target 'plan9-x64'/)
    assert.throws(() => parseTargets('win32-x64,win32-x64'), /win32-x64 more than once/)
    assert.throws(() => parseTargets(''), /at least one target/)
  })

  test('testRunners follows the targets', () => {
    // The default targets: the matrix new projects have had since 1.12.
    assert.deepEqual(testRunners(DEFAULT_TARGETS), { os: ['ubuntu-latest', 'ubuntu-24.04-arm', 'macos-latest', 'windows-latest'], node: [22, 24], arch: 'native', macX64: true })
    assert.deepEqual(testRunners(['linux-x64-gnu']), { os: ['ubuntu-latest'], node: [22, 24], arch: 'native', macX64: false })
    // wasm runs anywhere: every system, natively where it can.
    assert.deepEqual(testRunners(['linux-arm64-gnu', 'wasm32-wasi']).os, ['ubuntu-latest', 'ubuntu-24.04-arm', 'macos-latest', 'windows-latest'])
    assert.deepEqual(testRunners(['darwin-universal']), { os: ['macos-latest'], node: [22, 24], arch: 'native', macX64: true })
    assert.deepEqual(testRunners(['darwin-x64']), { os: ['macos-latest'], node: [24], arch: 'x64', macX64: false })
    // Nothing a GitHub runner can run.
    assert.equal(testRunners(['linux-x64-musl', 'freebsd-x64', 'android-arm64']), null)
  })
})

describe('napi-zig new: starting points', () => {
  let tmp

  before(() => {
    // Projects depend on this checkout by relative path: one drive on Windows.
    const sameDrive = process.platform !== 'win32' || parse(tmpdir()).root.toLowerCase() === parse(repo).root.toLowerCase()
    const base = sameDrive ? tmpdir() : join(repo, '.zig-cache')
    mkdirSync(base, { recursive: true })
    tmp = mkdtempSync(join(base, 'napi-zig-new-'))
  })
  after(() => rmSync(tmp, { recursive: true, force: true }))

  /** `napi-zig new <name> --napi-path <repo> ...args`: the project's directory and package.json. */
  function create(name, args = []) {
    const result = napiZig(['new', name, '--napi-path', repo, ...args], tmp)
    assert.equal(result.status, 0, result.output)
    const project = join(tmp, name.replace(/^@[^/]+\//, ''))
    for (const file of files(project)) {
      // No template syntax left behind (GitHub's own ${{ }} aside).
      assert.doesNotMatch(readFileSync(join(project, file), 'utf8'), /(?<!\$)\{\{[#^/]?[A-Z]/, file)
    }
    return { project, pkg: JSON.parse(readFileSync(join(project, 'package.json'), 'utf8')), output: result.stdout }
  }

  test('bad options are refused before anything is written', () => {
    const cases = [
      [['--threads'], /--threads goes with --wasm/],
      [['--targets', 'linux-x64-gnu,plan9-x64'], /unknown target 'plan9-x64'/],
      [['--targets', 'win32-x64', '--targets', 'win32-x64'], /more than once/],
      [['--package-manager', 'deno'], /unknown package manager 'deno' \(expected npm, pnpm, yarn, bun\)/],
      [['--target', 'linux-x64-gnu'], /takes --targets/],
    ]
    for (const [args, message] of cases) {
      const result = napiZig(['new', 'refused', ...args], tmp)
      assert.equal(result.status, 1, args.join(' '))
      assert.match(result.stderr, message)
    }
    assert.ok(!existsSync(join(tmp, 'refused')))
  })

  test('the default is unchanged: no wasm, demo or package manager extras', () => {
    const { project, pkg, output } = create('plain')
    assert.deepEqual(files(project), [
      '.github/workflows/ci.yml',
      '.gitignore',
      'browser.d.mts',
      'browser.mjs',
      'build.zig',
      'build.zig.zon',
      'index.d.mts',
      'index.js',
      'package.json',
      'src/lib.zig',
      'test/esm.test.mjs',
      'test/index.test.js',
    ])
    assert.deepEqual(pkg.napi.targets, DEFAULT_TARGETS)
    assert.deepEqual(Object.keys(pkg.devDependencies), ['@hunghg255/napi-zig-cli'])
    assert.deepEqual(Object.keys(pkg.exports), ['.', './package.json'])
    assert.equal(pkg.typesVersions, undefined)
    const workflow = readFileSync(join(project, WORKFLOW), 'utf8')
    for (const line of ['      - run: npm install', '      - run: npx napi-zig build --all', '      - run: npm test', '      - run: npx napi-zig publish --provenance']) {
      assert.ok(workflow.includes(`${line}\n`), line)
    }
    assert.doesNotMatch(workflow, /pnpm|yarn|\bbun|corepack|wasm32-wasi\*\.mjs|frozen/)
    assert.match(output, /npm install\n {2}npm run build\n {2}npm test\n/)
    // Trusted publishing is set up on npmjs.com, for each package (1.21).
    assert.match(output, /trusted publishing: each package - plain and plain-<target> for each of the 8 targets - must trust that workflow on npmjs\.com/)
  })

  test('--wasm --threads: wasm targets, emnapi, scripts, demo; built, tested, doctor, demo page', { skip: noEmnapi, timeout: 300_000 }, async () => {
    const { project, pkg, output } = create('@acme/wasm-app', ['--wasm', '--threads', '--package-manager', 'pnpm'])
    assert.deepEqual(pkg.napi.targets, [...DEFAULT_TARGETS, 'wasm32-wasi', 'wasm32-wasi-threads'])
    for (const file of ['demo/index.html', 'demo/main.mjs', 'demo/serve.mjs', 'test/wasm.test.mjs']) assert.ok(existsSync(join(project, file)), file)
    // The page loads the single-threaded build: no worker of its own.
    assert.ok(!existsSync(join(project, 'demo', 'worker.mjs')))
    assert.match(readFileSync(join(project, 'demo', 'main.mjs'), 'utf8'), /^import \{ load \} from '@acme\/wasm-app\/wasm32-wasi\/load'$/m)
    assert.deepEqual(pkg.devDependencies, {
      '@hunghg255/napi-zig-cli': pkg.devDependencies['@hunghg255/napi-zig-cli'],
      '@emnapi/core': '^1.4.0',
      '@emnapi/runtime': '^1.4.0',
      '@emnapi/wasi-threads': '^1.0.0',
    })
    assert.equal(pkg.scripts['build:wasm'], 'napi-zig build --target wasm32-wasi --target wasm32-wasi-threads')
    assert.equal(pkg.scripts.demo, 'node demo/serve.mjs')
    assert.deepEqual(Object.keys(pkg.scripts).slice(3, 6), ['build:all', 'build:wasm', 'demo'])
    // The subpaths `artifacts` re-exports the wasm packages under (1.16), already there.
    assert.deepEqual(pkg.exports['./wasm32-wasi/load'], { types: './wasm/wasm32-wasi/load.d.mts', default: './wasm/wasm32-wasi/load.mjs' })
    assert.ok(pkg.exports['./wasm32-wasi-threads/worker'])
    assert.ok(pkg.files.includes('wasm'))
    assert.deepEqual(pkg.typesVersions['*']['wasm32-wasi/load'], ['./wasm/wasm32-wasi/load.d.mts'])
    assert.match(readFileSync(join(project, 'browser.mjs'), 'utf8'), /^export \{ default, load \} from '@acme\/wasm-app-wasm32-wasi'$/m)
    assert.match(output, /pnpm install\n {2}pnpm run build\n {2}pnpm run build:wasm\n {2}pnpm test\n/)
    assert.match(output, /"pnpm run demo" serves a page/)

    const workflow = readFileSync(join(project, WORKFLOW), 'utf8')
    assert.match(workflow, /- run: pnpm exec napi-zig build --all\n/)
    assert.match(workflow, /^ {12}\*\.wasm32-wasi\*\.mjs$/m, 'uploads the browser loaders, which test/wasm.test.mjs uses')
    assert.equal(workflow.match(/- uses: pnpm\/action-setup@v6\n {8}with:\n {10}version: 10\n/g)?.length, 3, 'pnpm in every job')
    assert.equal(workflow.match(/- run: pnpm install --no-frozen-lockfile\n/g)?.length, 3, 'the test job installs emnapi too')
    assert.match(workflow, /- run: pnpm test\n/)
    assert.match(workflow, /- run: pnpm exec napi-zig publish --provenance\n/)
    assert.match(workflow, /os: \[ubuntu-latest, ubuntu-24\.04-arm, macos-latest, windows-latest\]/)
    assert.doesNotMatch(workflow, /(?<!p)npm install|npx /)

    // Before a wasm build: the wasm tests say what to run.
    linkEmnapi(project)
    const host = napiZig(['build', '--debug'], project)
    assert.equal(host.status, 0, host.output)
    const unbuilt = runTests(project)
    assert.equal(unbuilt.status, 0, unbuilt.output)
    assert.equal(unbuilt.skipped, 3, unbuilt.output)
    assert.match(unbuilt.output, /wasm-app\.wasm32-wasi\.wasm is not built yet \(pnpm run build:wasm\)/)

    for (const target of ['wasm32-wasi', 'wasm32-wasi-threads']) {
      const built = napiZig(['build', '--target', target, '--optimize', 'small'], project)
      assert.equal(built.status, 0, built.output)
    }
    const tests = runTests(project)
    assert.equal(tests.status, 0, tests.output)
    assert.equal(tests.skipped, 0, tests.output)
    // index (4), esm (2), wasm: Node.js and browser loader, threaded Node.js (3).
    assert.equal(tests.pass, 9, tests.output)

    const checked = doctor(project)
    assert.equal(checked.status, 0)
    assert.deepEqual([checked.errors, checked.warnings], [[], []])
    assert.ok(checked.report.checks.some((check) => check.status === 'ok' && /^wasm32-wasi, wasm32-wasi-threads: @emnapi\/core /.test(check.message)))

    // artifacts finds the package.json it would write: nothing to add.
    const packaged = napiZig(['artifacts', '--target', 'wasm32-wasi', '--target', 'wasm32-wasi-threads'], project)
    assert.equal(packaged.status, 0, packaged.output)
    assert.doesNotMatch(packaged.stdout, /now exports|now loads|now gives/)
    const after = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
    assert.deepEqual({ ...after, optionalDependencies: undefined }, { ...pkg, optionalDependencies: undefined })
    // version keeps them in step.
    assert.equal(napiZig(['version', '1.0.0', '--force'], project).status, 0)
    assert.equal(JSON.parse(readFileSync(join(project, 'npm', 'wasm32-wasi', 'package.json'), 'utf8')).version, '1.0.0')
    assert.deepEqual(doctor(project).errors, [])

    if (chromium) {
      const page = await openDemo(project)
      assert.equal(page.status, 'ok', `${page.text}\n${page.problems.join('\n')}`)
      assert.equal(page.text, "sum(2, 3) = 5\ngreet('browser') = \"Hello, browser!\"\nnew Counter(41).inc() = 42")
    }
  })

  test('--targets with only the threaded wasm build, yarn: the demo runs it in a worker', { skip: noEmnapi, timeout: 300_000 }, async () => {
    const { project, pkg } = create('threads-app', ['--targets', 'linux-x64-gnu,wasm32-wasi-threads', '--package-manager', 'yarn'])
    assert.deepEqual(pkg.napi.targets, ['linux-x64-gnu', 'wasm32-wasi-threads'])
    assert.equal(pkg.scripts['build:wasm'], 'napi-zig build --target wasm32-wasi-threads')
    assert.deepEqual(Object.keys(pkg.exports).filter((key) => key.includes('wasm32')), ['./wasm32-wasi-threads', './wasm32-wasi-threads/load', './wasm32-wasi-threads/wasm', './wasm32-wasi-threads/worker'])
    // browser.mjs and its declarations load the one flavour there is.
    assert.match(readFileSync(join(project, 'browser.mjs'), 'utf8'), /^export \{ default, load \} from 'threads-app-wasm32-wasi-threads'$/m)
    assert.match(readFileSync(join(project, 'browser.d.mts'), 'utf8'), /^export type \{ Addon, LoadOptions \} from 'threads-app-wasm32-wasi-threads'$/m)
    assert.match(readFileSync(join(project, 'demo', 'worker.mjs'), 'utf8'), /^import \{ load \} from 'threads-app\/wasm32-wasi-threads\/load'$/m)
    assert.match(readFileSync(join(project, '.yarnrc.yml'), 'utf8'), /^nodeLinker: node-modules$/m)
    const workflow = readFileSync(join(project, WORKFLOW), 'utf8')
    assert.match(workflow, /YARN_ENABLE_IMMUTABLE_INSTALLS: 'false'/)
    // Corepack from npm before each corepack enable: Node.js 25 and later do not bundle it.
    assert.equal(workflow.match(/- run: npm install --global --force corepack@latest\n {6}- run: corepack enable\n/g)?.length, 3)
    assert.match(workflow, /- run: yarn napi-zig build --all\n/)
    assert.match(workflow, /- run: yarn test\n/)
    // Linux natively; macOS and Windows through the wasm fallback.
    assert.match(workflow, /os: \[ubuntu-latest, macos-latest, windows-latest\]\n {8}node: \[22, 24\]\n {8}arch: \[native\]\n {4}runs-on:/)

    // Only the wasm build: index.js falls back to it (index.test.js and
    // esm.test.mjs run on it), and test/wasm.test.mjs loads it directly.
    linkEmnapi(project)
    const built = napiZig(['build', '--target', 'wasm32-wasi-threads', '--optimize', 'small'], project)
    assert.equal(built.status, 0, built.output)
    const tests = runTests(project)
    assert.equal(tests.status, 0, tests.output)
    assert.equal(tests.skipped, 0, tests.output)
    assert.equal(tests.pass, 7, tests.output)
    const checked = doctor(project)
    assert.deepEqual([checked.status, checked.errors, checked.warnings], [0, [], []])

    if (chromium) {
      const page = await openDemo(project)
      assert.equal(page.status, 'ok', `${page.text}\n${page.problems.join('\n')}`)
      assert.match(page.text, /^await fib\(25\) = 75025$/m)
    }
  })

  test('--no-ci, bun, a target no runner tests: built, tested, doctor', { timeout: 300_000 }, () => {
    const { project, pkg, output } = create('bun-app', ['--targets', 'darwin-x64', '--no-ci', '--package-manager', 'bun'])
    assert.ok(!existsSync(join(project, '.github')))
    assert.ok(!existsSync(join(project, 'demo')) && !existsSync(join(project, 'test', 'wasm.test.mjs')))
    assert.deepEqual(pkg.napi.targets, ['darwin-x64'])
    assert.match(output, /bun install\n {2}bun run build\n {2}bun run test\n/)
    assert.match(output, /"bun run dev" rebuilds/)
    assert.doesNotMatch(output, /trusted publishing/, 'no workflow')

    const built = napiZig(['build', '--debug'], project)
    assert.equal(built.status, 0, built.output)
    const tests = runTests(project)
    assert.equal(tests.status, 0, tests.output)
    assert.equal(tests.pass, 6, tests.output)
    const checked = doctor(project)
    assert.deepEqual([checked.status, checked.errors, checked.warnings], [0, [], []])
    if (hostTargetId() !== 'darwin-x64') assert.ok(checked.report.checks.some((check) => /is not in "napi.targets"/.test(check.message)))
  })

  test('every package manager: the workflow and the next steps', () => {
    for (const [name, pm] of Object.entries(PACKAGE_MANAGERS)) {
      // musl alone: no test job, publish follows the build.
      const { project, output } = create(`pm-${name}`, ['--package-manager', name, '--targets', 'linux-x64-musl'])
      assert.ok(output.includes(`\n  ${pm.install}\n  ${pm.run} build\n  ${pm.test}\n`), output)
      const workflow = readFileSync(join(project, WORKFLOW), 'utf8')
      const jobs = workflow.slice(workflow.indexOf('\njobs:\n'))
      assert.deepEqual(jobs.match(/^ {2}[a-z]+:$/gm), ['  build:', '  publish:'], name)
      assert.match(workflow, /^ {4}needs: build$/m)
      assert.equal(workflow.match(new RegExp(`- run: ${(pm.ciInstall ?? pm.install).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\n`, 'g'))?.length, 2, name)
      assert.ok(workflow.includes(`- run: ${pm.exec} napi-zig artifacts\n`), name)
      assert.equal(existsSync(join(project, '.yarnrc.yml')), name === 'yarn')
      const checked = doctor(project)
      assert.deepEqual(checked.errors, [], name)
    }
  })
})

// The workflow as GitHub reads it (1.20): parsed as YAML, its matrices
// expanded and its expressions evaluated by tools/run-generated-ci.mjs, the
// runner that the repository's Generated CI workflow runs generated
// projects' workflows with (where they run for real).
describe('the generated workflow, read as GitHub does', () => {
  let tmp
  before(() => {
    tmp = mkdtempSync(join(tmpdir(), 'napi-zig-workflow-'))
  })
  after(() => rmSync(tmp, { recursive: true, force: true }))

  /** The parsed workflow of `napi-zig new <name> ...args`. */
  function workflowOf(name, args = []) {
    const result = napiZig(['new', name, '--napi-url', 'https://example.test/napi.tar.gz', ...args], tmp)
    assert.equal(result.status, 0, result.output)
    return parseWorkflowYaml(readFileSync(join(tmp, name, WORKFLOW), 'utf8'))
  }
  /** A job's runs, one per matrix combination: "<the name GitHub shows> on <runs-on>". */
  function runs(workflow, id) {
    const job = workflow.jobs[id]
    return expandMatrix(job.strategy?.matrix).map((matrix) => {
      const context = { matrix, env: workflow.env, github: { ref: 'refs/heads/main' } }
      return `${interpolate(job.name ?? id, context)} on ${interpolate(job['runs-on'], context)}`
    })
  }

  test('the default: every test combination on a GitHub-hosted runner, publish only on a v* tag', () => {
    const workflow = workflowOf('wf-default')
    assert.deepEqual(Object.keys(workflow.jobs), ['build', 'test', 'publish'])
    // The actions' current major versions (1.21).
    const uses = Object.values(workflow.jobs).flatMap((job) => job.steps.map((step) => step.uses).filter(Boolean))
    assert.deepEqual([...new Set(uses)].sort(), ['actions/checkout@v7', 'actions/download-artifact@v8', 'actions/setup-node@v7', 'actions/upload-artifact@v7', 'mlugg/setup-zig@v2'])
    assert.deepEqual(workflow.on, { push: { branches: ['main'], tags: ['v*'] }, pull_request: null })
    assert.deepEqual(runs(workflow, 'build'), ['build on ubuntu-latest'])
    const tests = runs(workflow, 'test')
    // 4 systems x 2 Node.js versions (22 and 24; 1.21: not 20, which is
    // past its end of life), and darwin-x64 under Rosetta 2.
    assert.equal(tests.length, 9)
    assert.ok(tests.includes('test (ubuntu-24.04-arm, node 22) on ubuntu-24.04-arm'), tests.join('\n'))
    assert.ok(tests.includes('test (macos-latest, node 24, x64) on macos-latest'), tests.join('\n'))
    assert.ok(!tests.some((run) => /node 20/.test(run)), tests.join('\n'))
    for (const id of Object.keys(workflow.jobs)) {
      for (const run of runs(workflow, id)) assert.ok(RUNNER_LABELS.includes(run.split(' on ').at(-1)), run)
    }
    // The x64 Node.js is asked for by architecture; the others take the runner's.
    const setupNode = workflow.jobs.test.steps.find((step) => /^actions\/setup-node@/.test(step.uses))
    const arch = (matrix) => interpolate(setupNode.with.architecture, { matrix })
    assert.deepEqual([arch({ arch: 'x64' }), arch({ arch: 'native' })], ['x64', ''])

    const publish = workflow.jobs.publish
    assert.equal(evaluate(publish.if, { github: { ref: 'refs/tags/v0.1.0' } }), true)
    assert.equal(evaluate(publish.if, { github: { ref: 'refs/heads/main' } }), false)
    // Trusted publishing (1.21): an OIDC token, and Node.js 24, whose npm
    // (11.5.1 or later) uses it; no cache in a job that can publish. An
    // NPM_TOKEN secret still works for packages that do not trust the
    // workflow (empty without it, so npm sends no token).
    assert.deepEqual(publish.permissions, { contents: 'read', 'id-token': 'write' })
    const publishNode = publish.steps.find((step) => /^actions\/setup-node@/.test(step.uses))
    assert.deepEqual(publishNode.with, { 'node-version': 24, 'registry-url': 'https://registry.npmjs.org', 'package-manager-cache': false })
    assert.deepEqual(publish.steps.at(-1).env, { NODE_AUTH_TOKEN: '${{ secrets.NPM_TOKEN }}' })
    assert.equal(workflow.jobs.build.steps.find((step) => /^actions\/setup-node@/.test(step.uses)).with['node-version'], 24)
    // npm refuses provenance without "repository": named before artifacts copies it.
    const steps = publish.steps.map((step) => step.run ?? step.uses)
    const named = steps.findIndex((run) => run.includes('npm pkg set repository.type=git "repository.url=git+${{ github.server_url }}/${{ github.repository }}.git"'))
    assert.ok(named > 0 && named < steps.indexOf('npx napi-zig artifacts'), steps.join('\n'))
    assert.equal(steps.at(-1), 'npx napi-zig publish --provenance')
  })

  test('the variants CI runs, and a lone darwin-x64: runners, steps, no cache without a lockfile', () => {
    const variants = [...Object.entries(VARIANTS).map(([variant, { args }]) => [`wf-${variant}`, args]), ['wf-mac-x64', ['--targets', 'darwin-x64']]]
    for (const [name, args] of variants) {
      const workflow = workflowOf(name, args)
      for (const [id, job] of Object.entries(workflow.jobs)) {
        for (const run of runs(workflow, id)) assert.ok(RUNNER_LABELS.includes(run.split(' on ').at(-1)), `${name}: ${run}`)
        for (const step of job.steps) {
          // (setup-node's cache fails without a lockfile, which a new project has not.)
          if (/^actions\/setup-node@/.test(step.uses ?? '')) assert.equal(step.with.cache, undefined, name)
          assert.ok(step.uses || step.run, `${name}: ${JSON.stringify(step)}`)
        }
      }
      if (name === 'wf-mac-x64') assert.deepEqual(runs(workflow, 'test'), ['test (macos-latest, node 24, x64) on macos-latest'])
    }
  })

  test("the runner's pieces: expressions, matrices, artifact paths, strict YAML", () => {
    const context = { matrix: { os: 'macos-latest', arch: 'x64', node: 22 }, env: { ZIG: '0.17.1' }, github: { ref: 'refs/tags/v1.0.0' } }
    assert.equal(interpolate("${{ matrix.arch != 'native' && matrix.arch || '' }}", context), 'x64')
    assert.equal(interpolate("node ${{ matrix.node }}${{ matrix.arch != 'native' && format(', {0}', matrix.arch) || '' }}", context), 'node 22, x64')
    assert.equal(evaluate("startsWith(github.ref, 'refs/tags/v') && !contains(matrix.os, 'WINDOWS')", context), true)
    assert.equal(evaluate("matrix.node == '22' && env.ZIG", context), '0.17.1')
    assert.throws(() => evaluate('secrets.X', context), /unknown context 'secrets'/)
    // include: merged where it overwrites no original value, else a combination of its own.
    assert.deepEqual(expandMatrix({ os: ['a', 'b'], node: [1], include: [{ os: 'a', extra: true }, { os: 'c', node: 2 }], exclude: [{ os: 'b' }] }), [
      { os: 'a', node: 1, extra: true },
      { os: 'c', node: 2 },
    ])
    assert.deepEqual(expandMatrix({ include: [{ os: 'x' }] }), [{ os: 'x' }])

    const dir = join(tmp, 'artifact')
    mkdirSync(join(dir, 'sub'), { recursive: true })
    for (const file of ['a.node', 'b.wasm', 'b.wasm32-wasi.cjs', 'index.d.ts', 'sub/c.node', 'other.txt']) writeFileSync(join(dir, file), '')
    assert.deepEqual(matchArtifactPaths(dir, '*.node\n*.wasm\n*.wasm32-wasi*.cjs\nindex.d.ts\nmissing.mjs\n'), ['a.node', 'b.wasm', 'b.wasm32-wasi.cjs', 'index.d.ts'])
    assert.deepEqual(matchArtifactPaths(dir, 'sub'), ['sub/c.node'])
    // Hidden files are left out, as upload-artifact does, unless asked for.
    mkdirSync(join(dir, '.hidden'))
    for (const file of ['.env.node', '.hidden/d.node', 'sub/.e.node']) writeFileSync(join(dir, file), '')
    assert.deepEqual(matchArtifactPaths(dir, '*.node\n.hidden\nsub'), ['a.node', 'sub/c.node'])
    assert.deepEqual(matchArtifactPaths(dir, '*.node\n.hidden\nsub', { includeHidden: true }), ['.env.node', '.hidden/d.node', 'a.node', 'sub/.e.node', 'sub/c.node'])

    assert.deepEqual(parseWorkflowYaml("a: 1\nb: [x, 'y z', 2]\nc:\n  - d: |\n      line\n        more\n    e: ~\n# note\nf: \"q\\tq\" # c\n"), {
      a: 1,
      b: ['x', 'y z', 2],
      c: [{ d: 'line\n  more\n', e: null }],
      f: 'q\tq',
    })
    for (const text of ['a: &x 1\n', 'a: {b: 1}\n', 'a: 1\na: 2\n', 'a: >\n  x\n', 'a: b\n  c\n', 'a:\n\t- b\n']) {
      assert.throws(() => parseWorkflowYaml(text), /YAML line \d+/, text)
    }
  })
})
