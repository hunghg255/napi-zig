// `napi-zig doctor`, with a stand-in zig, npm, Android NDK and napi
// package: no toolchain or network needed.
import { test, describe, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { gzipSync } from 'node:zlib'
import { napiDependency, zigSatisfies } from '../lib/doctor.mjs'
import { ANDROID_API } from '../lib/targets.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')
const cliVersion = JSON.parse(readFileSync(join(here, '..', 'package.json'), 'utf8')).version
// (The stand-ins for zig and npm are scripts run through their #! line.)
const scripts = process.platform === 'win32' && 'needs an executable script as zig'

/** A gzipped ustar archive of `{ path: text }`, as Zig keeps fetched packages. */
function tarball(files) {
  const blocks = []
  for (const [path, text] of Object.entries(files)) {
    const body = Buffer.from(text)
    const header = Buffer.alloc(512)
    const put = (value, offset, length) => header.write(value.slice(0, length), offset, 'utf8')
    put(path, 0, 100)
    put('0000644\0', 100, 8)
    put('0000000\0', 108, 8)
    put('0000000\0', 116, 8)
    put(`${body.length.toString(8).padStart(11, '0')}\0`, 124, 12)
    put('00000000000\0', 136, 12)
    put('        ', 148, 8)
    put('0', 156, 1)
    put('ustar\0', 257, 6)
    put('00', 263, 2)
    const sum = header.reduce((total, byte) => total + byte, 0)
    put(`${sum.toString(8).padStart(6, '0')}\0 `, 148, 8)
    blocks.push(header, body, Buffer.alloc((512 - (body.length % 512)) % 512))
  }
  return gzipSync(Buffer.concat([...blocks, Buffer.alloc(1024)]))
}

describe('doctor helpers', () => {
  test('zig versions: the same minor, at least the minimum', () => {
    assert.equal(zigSatisfies('0.17.1', '0.17.0'), true)
    assert.equal(zigSatisfies('0.17.0', '0.17.0'), true)
    assert.equal(zigSatisfies('0.17.3\n', '0.17.1'), true)
    assert.equal(zigSatisfies('0.17.0', '0.17.1'), false)
    assert.equal(zigSatisfies('0.16.0', '0.17.0'), false)
    assert.equal(zigSatisfies('0.18.0', '0.17.0'), false, 'every 0.x minor breaks the build API')
    assert.equal(zigSatisfies('0.17.0-dev.123+abcdef', '0.17.0'), false)
    assert.equal(zigSatisfies('0.18.0-dev.4+abc', '0.18.0-dev.1+def'), true)
    assert.equal(zigSatisfies('1.2.0', '1.0.0'), true)
    assert.equal(zigSatisfies('garbage', '0.17.0'), false)
  })

  test('the napi dependency in build.zig.zon', () => {
    const zon = (deps) => `.{\n    .name = .demo,\n    .version = "0.1.0",\n    .dependencies = .{\n${deps}\n    },\n    .paths = .{ "build.zig" },\n}\n`
    assert.deepEqual(napiDependency(zon('        .napi = .{\n            .url = "git+https://example.test/napi#v1.0.0",\n            .hash = "napi-1.0.0-abc",\n        },')), {
      url: 'git+https://example.test/napi#v1.0.0',
      hash: 'napi-1.0.0-abc',
      path: null,
    })
    assert.deepEqual(napiDependency(zon('        .other = .{ .path = "x" },\n        .napi = .{ .path = "../napi-zig" },')), { url: null, hash: null, path: '../napi-zig' })
    assert.equal(napiDependency(zon('        // Added by: zig fetch --save=napi ...')), null)
    assert.equal(napiDependency(zon('        .napi_extra = .{ .path = "x" },')), null)
    assert.equal(napiDependency('.{ .name = .demo }'), null)
  })
})

test('help lists doctor and version', () => {
  const help = spawnSync(process.execPath, [cli, 'help'], { encoding: 'utf8' }).stdout
  assert.match(help, /^ {2}napi-zig doctor \[--json\]$/m)
  assert.match(help, /^ {2}napi-zig version \[<newversion> \| major \| minor \| patch/m)
})

describe('napi-zig doctor', { skip: scripts }, () => {
  let dir
  let fakeZig
  let fakeNpm
  let ndk
  let napiPackage

  before(() => {
    dir = mkdtempSync(join(tmpdir(), 'napi-zig-doctor-'))
    fakeZig = join(dir, 'fake-zig.cjs')
    writeFileSync(fakeZig, `#!/usr/bin/env node
const args = process.argv.slice(2)
if (args[0] === 'version') { console.log(process.env.FAKE_ZIG_VERSION || '0.17.1'); process.exit(0) }
if (args[0] === 'env') { console.log('.{\\n    .global_cache_dir = ' + JSON.stringify(process.env.FAKE_ZIG_CACHE || '/nonexistent') + ',\\n}'); process.exit(0) }
process.exit(2)
`)
    chmodSync(fakeZig, 0o755)
    fakeNpm = join(dir, 'fake-npm.cjs')
    writeFileSync(fakeNpm, "#!/usr/bin/env node\nconsole.log('10.9.0')\n")
    chmodSync(fakeNpm, 0o755)

    // An NDK with the API level the build needs.
    ndk = join(dir, 'ndk')
    const sysroot = join(ndk, 'toolchains', 'llvm', 'prebuilt', 'linux-x86_64', 'sysroot')
    mkdirSync(join(sysroot, 'usr', 'include', 'aarch64-linux-android'), { recursive: true })
    mkdirSync(join(sysroot, 'usr', 'lib', 'aarch64-linux-android', String(ANDROID_API)), { recursive: true })

    // The napi package, by path.
    napiPackage = join(dir, 'napi-zig')
    mkdirSync(napiPackage)
    writeFileSync(join(napiPackage, 'build.zig.zon'), `.{\n    .name = .napi,\n    .version = "${cliVersion}",\n    .minimum_zig_version = "0.17.0",\n}\n`)
  })
  after(() => rmSync(dir, { recursive: true, force: true }))

  /** A project that passes every check; `edit` changes it. */
  function makeProject(name, edit = {}) {
    const project = join(dir, name)
    mkdirSync(project, { recursive: true })
    const targets = edit.targets ?? ['linux-x64-gnu', 'darwin-arm64', 'android-arm64', 'wasm32-wasi-threads']
    const pkg = {
      name: '@acme/demo',
      version: '1.2.3',
      main: 'index.js',
      napi: { name: 'demo', targets },
      optionalDependencies: Object.fromEntries(targets.map((id) => [`@acme/demo-${id}`, '1.2.3'])),
      ...edit.pkg,
    }
    writeFileSync(join(project, 'package.json'), JSON.stringify(pkg, null, 2))
    writeFileSync(join(project, 'index.js'), '')
    writeFileSync(join(project, 'build.zig'), 'const addon = napi.addAddon(b, .{ .name = "demo" });\n')
    const dependency = edit.dependency ?? `.napi = .{ .path = ${JSON.stringify(napiPackage.split('\\').join('/'))} },`
    writeFileSync(join(project, 'build.zig.zon'), `.{\n    .name = .demo,\n    .version = "1.2.3",\n    .dependencies = .{\n        ${dependency}\n    },\n}\n`)
    for (const id of targets) {
      mkdirSync(join(project, 'npm', id), { recursive: true })
      writeFileSync(join(project, 'npm', id, 'package.json'), JSON.stringify({ name: `@acme/demo-${id}`, version: '1.2.3' }))
    }
    for (const name of edit.emnapi ?? ['core', 'runtime', 'wasi-threads']) {
      mkdirSync(join(project, 'node_modules', '@emnapi', name), { recursive: true })
      writeFileSync(join(project, 'node_modules', '@emnapi', name, 'package.json'), JSON.stringify({ name: `@emnapi/${name}`, version: '1.5.0' }))
    }
    return project
  }

  function doctor(project, env = {}, args = []) {
    const base = { ...process.env }
    for (const name of ['ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT', 'ANDROID_NDK_LATEST_HOME', 'ANDROID_NDK', 'ZIG_GLOBAL_CACHE_DIR']) delete base[name]
    const result = spawnSync(process.execPath, [cli, 'doctor', ...args], {
      cwd: project,
      encoding: 'utf8',
      env: { ...base, NAPI_ZIG_ZIG: fakeZig, NAPI_ZIG_NPM: fakeNpm, ANDROID_NDK_HOME: ndk, ...env },
    })
    return { ...result, output: `${result.stdout}${result.stderr}` }
  }
  const report = (result) => JSON.parse(result.stdout)
  const statuses = (result) => report(result).checks.map((check) => `${check.status}: ${check.message}`)

  test('a healthy project passes', () => {
    const project = makeProject('healthy')
    const result = doctor(project)
    assert.equal(result.status, 0, result.output)
    for (const line of [
      /^Toolchain$/m,
      /^ {2}✓ Zig 0\.17\.1 \(the napi package needs Zig 0\.17\.x\)$/m,
      /^ {2}✓ npm 10\.9\.0$/m,
      /^ {2}✓ package\.json: @acme\/demo@1\.2\.3$/m,
      /^ {2}✓ addon name "demo": binaries demo\.<target>\.node$/m,
      new RegExp(`^ {2}✓ napi-zig ${cliVersion.replaceAll('.', '\\.')} \\(Zig package\\)`, 'm'),
      /^ {2}✓ 4 packages in npm\/ and 4 optionalDependencies at 1\.2\.3$/m,
      /^ {2}✓ android-arm64: Android NDK at /m,
      /^ {2}✓ wasm32-wasi-threads: @emnapi\/core 1\.5\.0, @emnapi\/runtime 1\.5\.0, @emnapi\/wasi-threads 1\.5\.0$/m,
      /^Everything looks fine$/m,
    ]) {
      assert.match(result.stdout, line)
    }
    if (process.platform !== 'darwin') assert.match(result.stdout, /^ {2}i darwin-arm64: cross-compiled from \S+ without the macOS SDK$/m)
    assert.doesNotMatch(result.stdout, /[✗!] /)

    const json = doctor(project, {}, ['--json'])
    assert.equal(json.status, 0, json.output)
    const parsed = report(json)
    assert.equal(parsed.ok, true)
    assert.equal(parsed.errors, 0)
    assert.equal(parsed.warnings, 0)
    assert.ok(parsed.checks.every((check) => ['ok', 'info'].includes(check.status) && check.section && check.message))
  })

  test('the Zig version is checked against the napi package', () => {
    const project = makeProject('zig-versions')
    const old = doctor(project, { FAKE_ZIG_VERSION: '0.16.0' })
    assert.equal(old.status, 1)
    assert.match(old.stdout, /^ {2}✗ Zig 0\.16\.0: the napi package needs Zig 0\.17\.x\n {6}install Zig 0\.17\.x from https:\/\/ziglang\.org\/download\/$/m)
    assert.match(old.stdout, /^1 error, 0 warnings$/m)
    assert.equal(doctor(project, { FAKE_ZIG_VERSION: '0.18.0-dev.1+abc' }).status, 1)
    assert.equal(doctor(project, { FAKE_ZIG_VERSION: '0.17.2' }).status, 0)

    // The napi package's own requirement wins over the CLI's.
    writeFileSync(join(napiPackage, 'build.zig.zon'), readFileSync(join(napiPackage, 'build.zig.zon'), 'utf8').replace('"0.17.0"', '"0.17.2"'))
    try {
      const below = doctor(project, { FAKE_ZIG_VERSION: '0.17.1' })
      assert.equal(below.status, 1)
      assert.match(below.stdout, /✗ Zig 0\.17\.1: the napi package needs Zig 0\.17\.x \(0\.17\.2 or later\)/)
    } finally {
      writeFileSync(join(napiPackage, 'build.zig.zon'), readFileSync(join(napiPackage, 'build.zig.zon'), 'utf8').replace('"0.17.2"', '"0.17.0"'))
    }

    const missing = doctor(project, { NAPI_ZIG_ZIG: join(dir, 'no-such-zig') })
    assert.equal(missing.status, 1)
    assert.match(missing.stdout, /✗ Zig: '.*no-such-zig' was not found; the napi package needs Zig 0\.17\.x/)
    assert.match(missing.stdout, /NAPI_ZIG_ZIG names the zig executable/)
  })

  test('reports what is wrong with a project', () => {
    const project = makeProject('broken', {
      targets: ['linux-x64-gnu', 'plan9-x64', 'android-arm64', 'wasm32-wasi'],
      pkg: { version: 'one' },
      dependency: '.napi = .{ .url = "git+https://example.test/napi#v1.0.0" },',
      emnapi: [],
    })
    // Leftovers of an earlier version and target list.
    writeFileSync(join(project, 'npm', 'linux-x64-gnu', 'package.json'), JSON.stringify({ name: '@acme/demo-linux-x64-gnu', version: '1.0.0' }))
    mkdirSync(join(project, 'npm', 'freebsd-x64'))
    writeFileSync(join(project, 'npm', 'freebsd-x64', 'package.json'), JSON.stringify({ name: '@acme/demo-freebsd-x64', version: 'one' }))
    writeFileSync(join(project, 'build.zig'), 'const addon = napi.addAddon(b, .{ .name = "other" });\n')
    const emptyNdk = mkdtempSync(join(dir, 'not-an-ndk-'))

    const result = doctor(project, { ANDROID_NDK_HOME: emptyNdk }, ['--json'])
    assert.equal(result.status, 1, result.output)
    const lines = statuses(result)
    for (const expected of [
      'error: package.json: version "one" is not a valid semantic version',
      'warning: addon name "demo" does not appear in build.zig',
      'error: "napi.targets": unknown "plan9-x64"',
      'error: napi dependency: git+https://example.test/napi#v1.0.0 has no .hash',
      'error: npm/linux-x64-gnu: version 1.0.0, but package.json has one',
      'error: npm/freebsd-x64: freebsd-x64 is not in "napi.targets", and publish refuses it',
      'warning: wasm32-wasi: @emnapi/core, @emnapi/runtime not installed, so the wasm build cannot be loaded here',
    ]) {
      assert.ok(lines.includes(expected), `expected "${expected}" in:\n${lines.join('\n')}`)
    }
    assert.ok(lines.some((line) => line.startsWith(`error: android-arm64: ${emptyNdk} does not look like an Android NDK`)), lines.join('\n'))
    const parsed = report(result)
    assert.equal(parsed.ok, false)
    assert.equal(parsed.errors, lines.filter((line) => line.startsWith('error:')).length)
    assert.equal(parsed.checks.find((check) => check.message.includes('has no .hash')).hint, 'let zig write it: zig fetch --save=napi git+https://example.test/napi#v1.0.0')

    // Text: one symbol per status, hints below.
    const text = doctor(project, { ANDROID_NDK_HOME: '' })
    assert.equal(text.status, 1)
    assert.match(text.stdout, /^ {2}✗ "napi\.targets": unknown "plan9-x64"\n {6}known targets: linux-x64-gnu, /m)
    assert.match(text.stdout, /^ {2}! android-arm64: no Android NDK \(ANDROID_NDK_HOME is not set\)$/m)
    assert.match(text.stdout, /^\d+ errors, \d+ warnings$/m)
  })

  test('optionalDependencies pins must match, with napi-zig version as the fix', () => {
    const project = makeProject('pins', { targets: ['linux-x64-gnu', 'win32-x64'] })
    const pkg = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
    pkg.optionalDependencies['@acme/demo-win32-x64'] = '1.2.2'
    pkg.optionalDependencies['@acme/demo-darwin-x64'] = '1.2.3'
    writeFileSync(join(project, 'package.json'), JSON.stringify(pkg))
    const result = doctor(project, {}, ['--json'])
    assert.equal(result.status, 1)
    const checks = report(result).checks
    const pin = checks.find((check) => check.message.startsWith('optionalDependencies["@acme/demo-win32-x64"]'))
    assert.equal(pin.status, 'error')
    assert.equal(pin.hint, 'run "napi-zig version" to sync it')
    assert.ok(checks.some((check) => check.status === 'warning' && check.message === 'optionalDependencies lists @acme/demo-darwin-x64, but darwin-x64 is not in "napi.targets"'))
    assert.equal(spawnSync(process.execPath, [cli, 'version'], { cwd: project }).status, 0)
    assert.equal(report(doctor(project, {}, ['--json'])).errors, 0, 'napi-zig version fixed it')
  })

  test('finds a fetched napi package in zig-pkg/ or the global cache', () => {
    const hash = 'napi-1.2.0-AAAAexamplehash'
    const project = makeProject('fetched', {
      targets: ['linux-x64-gnu'],
      dependency: `.napi = .{ .url = "git+https://example.test/napi#v1.2.0", .hash = "${hash}" },`,
    })
    const zon = '.{\n    .name = .napi,\n    .version = "1.2.0",\n    .minimum_zig_version = "0.17.1",\n}\n'
    const cache = join(dir, 'zig-cache')
    mkdirSync(join(cache, 'p'), { recursive: true })
    writeFileSync(join(cache, 'p', `${hash}.tar.gz`), tarball({ [`${hash}/build.zig`]: '', [`${hash}/build.zig.zon`]: zon, [`${hash}/src/build.zig.zon`]: 'not this one' }))

    const notFetched = doctor(project)
    assert.equal(notFetched.status, 0, notFetched.output)
    assert.match(notFetched.stdout, /i the napi package is not fetched yet/)
    assert.match(notFetched.stdout, new RegExp(`napi-zig ${cliVersion.replaceAll('.', '\\.')} needs Zig 0\\.17\\.x`), "the CLI's own requirement")

    for (const env of [{ FAKE_ZIG_CACHE: cache }, { ZIG_GLOBAL_CACHE_DIR: cache, FAKE_ZIG_CACHE: '/nonexistent' }]) {
      const result = doctor(project, { ...env, FAKE_ZIG_VERSION: '0.17.0' })
      assert.equal(result.status, 1, result.output)
      assert.match(result.stdout, /✗ Zig 0\.17\.0: the napi package needs Zig 0\.17\.x \(0\.17\.1 or later\)/)
      if (cliVersion.split('.').slice(0, 2).join('.') !== '1.2') {
        assert.match(result.stdout, new RegExp(`! napi-zig 1\\.2\\.0 \\(Zig package\\) with napi-zig-cli ${cliVersion.replaceAll('.', '\\.')}: the two are released together`))
      }
    }

    // Zig 0.17 unpacks into the project's zig-pkg/.
    mkdirSync(join(project, 'zig-pkg', hash), { recursive: true })
    writeFileSync(join(project, 'zig-pkg', hash, 'build.zig.zon'), zon.replace('"0.17.1"', '"0.17.2"'))
    assert.match(doctor(project).stdout, /✗ Zig 0\.17\.1: the napi package needs Zig 0\.17\.x \(0\.17\.2 or later\)/)
  })

  test('outside a project only the toolchain is checked', () => {
    const empty = mkdtempSync(join(dir, 'empty-'))
    const result = doctor(empty)
    assert.equal(result.status, 0, result.output)
    assert.match(result.stdout, /! no package\.json in .*: only the toolchain was checked/)
    assert.match(result.stdout, /^No errors, 1 warning$/m)
  })
})
