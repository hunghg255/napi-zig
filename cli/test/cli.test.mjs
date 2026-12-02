import { test, describe, before, after } from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, parse, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createRequire } from 'node:module'
import * as zlib from 'node:zlib'
import { crc32, fingerprint, zigName } from '../lib/new.mjs'
import { buildsNative, optimizeMode, zigBuildArgs } from '../lib/build.mjs'
import { ANDROID_API, TARGETS, androidLibcFile, findTarget, hostTargetId, targetId, zigTriple } from '../lib/targets.mjs'
import { createUniversal, machoArch, readUniversal } from '../lib/macho.mjs'
import { isPublished, npmCommand } from '../lib/publish.mjs'
import { wasmMemoryImport } from '../lib/wasm-memory.mjs'
import { MAIN_ENTRY } from '../lib/artifacts.mjs'
import { typecheckBrowserApp } from '../../tests/typecheck.mjs'
import { typecheckMatrix, untar } from './type-matrix.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')
const repo = resolve(here, '..', '..')

function napiZig(args, cwd, env = {}) {
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8', env: { ...process.env, ...env } })
  return { ...result, output: `${result.stdout}${result.stderr}` }
}

describe('helpers', () => {
  test('zigName', () => {
    assert.equal(zigName('my-addon'), 'my_addon')
    assert.equal(zigName('@scope/my.addon'), 'my_addon')
    assert.equal(zigName('7zip'), '_7zip')
  })

  test('crc32 needs no zlib.crc32 (Node.js < 20.15)', () => {
    assert.equal(crc32(''), 0)
    assert.equal(crc32('123456789'), 0xcbf43926)
    assert.equal(crc32('napi'), 0xa8f95e31)
    for (const text of ['hello-zig', 'my_addon', 'ünïcode-名前', 'x'.repeat(1000)]) {
      if (zlib.crc32) assert.equal(crc32(text), zlib.crc32(text), text)
    }
    // No module of the CLI may need a newer Node.js than engines.node says.
    for (const file of readdirSync(join(here, '..', 'lib')).map((f) => join(here, '..', 'lib', f)).concat(cli)) {
      assert.doesNotMatch(readFileSync(file, 'utf8'), /import \{[^}]*\bcrc32\b[^}]*\} from 'node:zlib'/, file)
    }
  })

  test('fingerprint embeds the CRC-32 of the name', () => {
    // 0xa8f95e31 is the checksum zig expects for a package named "napi".
    assert.match(fingerprint('napi'), /^0xa8f95e31[0-9a-f]{8}$/)
  })

  test('optimize modes accept both spellings', () => {
    assert.equal(optimizeMode(), 'fast')
    assert.equal(optimizeMode('small'), 'small')
    assert.equal(optimizeMode('ReleaseSafe'), 'safe')
    assert.throws(() => optimizeMode('turbo'), /unknown optimize mode/)
  })

  test('targets', () => {
    assert.ok(TARGETS.some((t) => t.id === hostTargetId()), `host ${hostTargetId()} should be a known target`)
    assert.equal(zigTriple(findTarget('linux-x64-gnu')), 'x86_64-linux-gnu.2.28')
    assert.equal(zigTriple(findTarget('darwin-arm64')), 'aarch64-macos')
    assert.throws(() => findTarget('plan9-x64'), /unknown target/)
  })

  test('more targets: 32-bit ARM and x86, riscv64, FreeBSD, Android', () => {
    const fields = (id) => {
      const { os, cpu, libc } = findTarget(id)
      return { os, cpu, libc, triple: zigTriple(findTarget(id)) }
    }
    assert.deepEqual(fields('linux-arm-gnueabihf'), { os: 'linux', cpu: ['arm'], libc: 'glibc', triple: 'arm-linux-gnueabihf.2.28' })
    assert.deepEqual(fields('linux-riscv64-gnu'), { os: 'linux', cpu: ['riscv64'], libc: 'glibc', triple: 'riscv64-linux-gnu.2.28' })
    assert.deepEqual(fields('win32-ia32'), { os: 'win32', cpu: ['ia32'], libc: undefined, triple: 'x86-windows-gnu' })
    assert.deepEqual(fields('freebsd-x64'), { os: 'freebsd', cpu: ['x64'], libc: undefined, triple: 'x86_64-freebsd' })
    assert.deepEqual(fields('android-arm64'), { os: 'android', cpu: ['arm64'], libc: undefined, triple: `aarch64-linux-android.${ANDROID_API}` })
    // The id the generated index.js computes for each platform (process.platform, process.arch).
    assert.equal(targetId('linux', 'arm'), 'linux-arm-gnueabihf')
    assert.equal(targetId('linux', 'riscv64'), 'linux-riscv64-gnu')
    assert.equal(targetId('linux', 'x64', true), 'linux-x64-musl')
    assert.equal(targetId('win32', 'ia32'), 'win32-ia32')
    assert.equal(targetId('freebsd', 'x64'), 'freebsd-x64')
    assert.equal(targetId('android', 'arm64'), 'android-arm64')
    // Every native target is reachable that way: os, cpu and libc agree with its id.
    for (const target of TARGETS.filter((t) => !t.wasm && !t.merge)) {
      assert.equal(targetId(target.os, target.cpu[0], target.libc === 'musl'), target.id)
    }
  })

  test('android: a zig --libc file for the NDK', () => {
    const ndk = mkdtempSync(join(tmpdir(), 'napi-zig-ndk-'))
    try {
      const android = findTarget('android-arm64')
      assert.throws(() => androidLibcFile(ndk, android), /does not look like an Android NDK/)
      const sysroot = join(ndk, 'toolchains', 'llvm', 'prebuilt', 'linux-x86_64', 'sysroot')
      mkdirSync(join(sysroot, 'usr', 'include', 'aarch64-linux-android'), { recursive: true })
      assert.throws(() => androidLibcFile(ndk, android, 'linux'), new RegExp(`no API ${ANDROID_API} libraries`))
      const crt = join(sysroot, 'usr', 'lib', 'aarch64-linux-android', String(ANDROID_API))
      mkdirSync(crt, { recursive: true })
      const lines = Object.fromEntries(androidLibcFile(ndk, android, 'linux').trim().split('\n').map((l) => l.split('=')))
      assert.deepEqual(lines, {
        include_dir: join(sysroot, 'usr', 'include'),
        sys_include_dir: join(sysroot, 'usr', 'include', 'aarch64-linux-android'),
        crt_dir: crt,
        cc_dir: crt,
        msvc_lib_dir: '',
        kernel32_lib_dir: '',
        darwin_sdk_dir: '',
      })
      // (Whatever the build machine: the NDK's only host directory is used.)
      assert.equal(androidLibcFile(ndk, android, 'darwin').includes(crt), true)
    } finally {
      rmSync(ndk, { recursive: true, force: true })
    }
  })

  test('the generated index.js resolves every native target', () => {
    const template = readFileSync(join(here, '..', 'template', 'index.js.tmpl'), 'utf8')
      .replaceAll('{{ADDON_NAME}}', 'demo')
      .replaceAll('{{PACKAGE_NAME}}', '@acme/demo')
    // Runs index.js as a given platform, with nothing installed: the error
    // names the packages it looked for.
    const lookups = (platform, arch, glibc) => {
      const requested = []
      const fakeRequire = (name) => {
        if (name === 'node:fs') return { existsSync: () => false }
        if (name === 'node:path') return { join: (...parts) => parts.join('/') }
        requested.push(name)
        throw new Error(`Cannot find module '${name}'`)
      }
      const fakeProcess = { platform, arch, report: { getReport: () => ({ header: glibc ? { glibcVersionRuntime: glibc } : {} }) } }
      const module = { exports: {} }
      assert.throws(
        () => new Function('require', 'module', 'exports', '__dirname', 'process', template)(fakeRequire, module, module.exports, '/x', fakeProcess),
        /no binary found/,
      )
      return requested
    }
    for (const target of TARGETS.filter((t) => !t.wasm && !t.merge)) {
      for (const arch of target.cpu) {
        const requested = lookups(target.os, arch, target.libc === 'glibc' ? '2.31' : null)
        assert.ok(requested.includes(`@acme/demo-${target.id}`), `${target.id}: looked for ${requested.join(', ')}`)
      }
    }
    assert.deepEqual(lookups('linux', 'arm', '2.36'), ['@acme/demo-linux-arm-gnueabihf', '@acme/demo-wasm32-wasi-threads', '@acme/demo-wasm32-wasi'])
    assert.ok(lookups('darwin', 'arm64').includes('@acme/demo-darwin-universal'))
  })
})

describe('portable builds', () => {
  const host = findTarget(hostTargetId())
  const hostTriple = `-Dtarget=${zigTriple(host)}`

  test('only a plain build is native', () => {
    assert.equal(buildsNative(host, {}), true)
    assert.deepEqual(zigBuildArgs(host, { optimize: 'debug' }), ['-Doptimize=debug'])
    // Anything that may be published gets an explicit (baseline CPU,
    // glibc 2.28) triple, the host platform included.
    for (const options of [{ all: true }, { targets: [host.id] }, { targets: [host.id, 'win32-x64'] }, { portable: true }]) {
      assert.equal(buildsNative(host, options), false, JSON.stringify(options))
      assert.ok(zigBuildArgs(host, options).includes(hostTriple), JSON.stringify(options))
    }
    assert.deepEqual(zigBuildArgs(findTarget('linux-x64-gnu'), { all: true, glibc: '2.31' }), ['-Doptimize=fast', '-Dtarget=x86_64-linux-gnu.2.31'])
    assert.deepEqual(zigBuildArgs(findTarget('wasm32-wasi-threads'), { all: true, dynamicHost: true, zigArgs: ['-Dx=1'] }), [
      '-Doptimize=fast', '-Dtarget=wasm32-wasi', '-Dcpu=baseline+atomics+bulk_memory', '-Ddynamic-host=true', '-Dx=1',
    ])
  })

  // `zig` is replaced by a script that records its arguments and writes
  // the expected output.
  test('build --all passes -Dtarget for every target', { skip: process.platform === 'win32' && 'needs an executable script as zig' }, () => {
    const dir = mkdtempSync(join(tmpdir(), 'napi-zig-portable-'))
    try {
      const log = join(dir, 'zig-args.jsonl')
      const fakeZig = join(dir, 'fake-zig.mjs')
      writeFileSync(fakeZig, [
        `#!${process.execPath}`,
        "import { appendFileSync, writeFileSync } from 'node:fs'",
        'const args = process.argv.slice(2)',
        `appendFileSync(${JSON.stringify(log)}, JSON.stringify(args) + '\\n')`,
        "const prefix = args[args.indexOf('--prefix') + 1]",
        "writeFileSync(prefix + '/demo.node', '')",
        '',
      ].join('\n'))
      chmodSync(fakeZig, 0o755)
      const project = join(dir, 'demo')
      mkdirSync(project)
      const targets = [host.id, 'linux-arm64-musl', 'win32-x64']
      writeFileSync(join(project, 'package.json'), JSON.stringify({ name: 'demo', napi: { targets } }))
      const calls = (args) => {
        rmSync(log, { force: true })
        const result = napiZig(args, project, { NAPI_ZIG_ZIG: fakeZig })
        assert.equal(result.status, 0, result.output)
        return readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line))
      }
      const all = calls(['build', '--all'])
      assert.equal(all.length, targets.length)
      for (const [i, id] of targets.entries()) {
        assert.ok(all[i].includes(`-Dtarget=${zigTriple(findTarget(id))}`), `${id}: ${all[i].join(' ')}`)
      }
      assert.ok(calls(['build', '--target', host.id])[0].includes(hostTriple))
      // A plain build stays native, for local development.
      assert.ok(!calls(['build'])[0].some((arg) => arg.startsWith('-Dtarget=')))
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('android-arm64 builds against the NDK through --libc', { skip: process.platform === 'win32' && 'needs an executable script as zig' }, () => {
    const dir = mkdtempSync(join(tmpdir(), 'napi-zig-android-'))
    try {
      const log = join(dir, 'zig-args.jsonl')
      const fakeZig = join(dir, 'fake-zig.mjs')
      // Records its arguments and the --libc file it was given.
      writeFileSync(fakeZig, [
        `#!${process.execPath}`,
        "import { appendFileSync, readFileSync, writeFileSync } from 'node:fs'",
        'const args = process.argv.slice(2)',
        "const libc = args.includes('--libc') ? readFileSync(args[args.indexOf('--libc') + 1], 'utf8') : null",
        `appendFileSync(${JSON.stringify(log)}, JSON.stringify({ args, libc }) + '\\n')`,
        "writeFileSync(args[args.indexOf('--prefix') + 1] + '/demo.node', '')",
        '',
      ].join('\n'))
      chmodSync(fakeZig, 0o755)
      const ndk = join(dir, 'ndk')
      const crt = join(ndk, 'toolchains', 'llvm', 'prebuilt', 'linux-x86_64', 'sysroot', 'usr', 'lib', 'aarch64-linux-android', String(ANDROID_API))
      mkdirSync(crt, { recursive: true })
      const project = join(dir, 'demo')
      mkdirSync(project)
      writeFileSync(join(project, 'package.json'), JSON.stringify({ name: 'demo' }))
      const env = { NAPI_ZIG_ZIG: fakeZig, ANDROID_NDK_HOME: '', ANDROID_NDK_ROOT: '', ANDROID_NDK_LATEST_HOME: '', ANDROID_NDK: '' }

      const without = napiZig(['build', '--target', 'android-arm64'], project, env)
      assert.equal(without.status, 1)
      assert.match(without.stderr, /android-arm64 needs the Android NDK: set ANDROID_NDK_HOME/)

      const result = napiZig(['build', '--target', 'android-arm64'], project, { ...env, ANDROID_NDK_HOME: ndk })
      assert.equal(result.status, 0, result.output)
      const [call] = readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line))
      assert.ok(call.args.includes(`-Dtarget=aarch64-linux-android.${ANDROID_API}`), call.args.join(' '))
      assert.ok(call.libc.split('\n').includes(`crt_dir=${crt}`), call.libc)
      assert.ok(existsSync(join(project, 'demo.android-arm64.node')))
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })
})

describe('napi-zig', () => {
  let tmp
  let project

  before(() => {
    // The project depends on this checkout by relative path, which must
    // stay on one drive on Windows (CI checks out to D:, TEMP is on C:).
    const sameDrive = process.platform !== 'win32' || parse(tmpdir()).root.toLowerCase() === parse(repo).root.toLowerCase()
    const base = sameDrive ? tmpdir() : join(repo, '.zig-cache')
    mkdirSync(base, { recursive: true })
    tmp = mkdtempSync(join(base, 'napi-zig-cli-'))
    project = join(tmp, 'hello-zig')
  })
  after(() => rmSync(tmp, { recursive: true, force: true }))

  test('help and unknown commands', () => {
    assert.match(napiZig(['help'], tmp).stdout, /napi-zig build/)
    const bad = napiZig(['frobnicate'], tmp)
    assert.equal(bad.status, 1)
    assert.match(bad.stderr, /unknown command/)
  })

  test('new scaffolds a project', () => {
    const result = napiZig(['new', '@acme/hello-zig', '--napi-path', repo], tmp)
    assert.equal(result.status, 0, result.output)
    for (const file of ['package.json', 'build.zig', 'build.zig.zon', 'src/lib.zig', 'index.js', 'browser.mjs', 'browser.d.mts', '.gitignore', 'test/index.test.js', '.github/workflows/ci.yml']) {
      assert.ok(existsSync(join(project, file)), `${file} should exist`)
    }
    const pkg = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
    assert.equal(pkg.name, '@acme/hello-zig')
    assert.equal(pkg.napi.name, 'hello-zig')
    // Node.js gets index.js (native, then wasm); browsers and bundlers
    // browser.mjs; each with its declarations (1.17).
    assert.deepEqual(pkg.exports['.'], {
      node: { types: './index.d.ts', default: './index.js' },
      browser: { types: './browser.d.mts', default: './browser.mjs' },
      types: { import: './browser.d.mts', default: './index.d.ts' },
      default: './index.js',
    })
    assert.deepEqual(pkg.exports['.'], MAIN_ENTRY)
    assert.match(readFileSync(join(project, 'browser.mjs'), 'utf8'), /export \{ default, load \} from '@acme\/hello-zig-wasm32-wasi'/)
    assert.match(readFileSync(join(project, 'browser.d.mts'), 'utf8'), /^export \{ default, load \} from '@acme\/hello-zig-wasm32-wasi'$/m)
    assert.match(readFileSync(join(project, 'build.zig.zon'), 'utf8'), /\.name = \.hello_zig,/)
    // "npm version <type>" keeps the platform packages in step.
    assert.equal(pkg.scripts.version, 'napi-zig version')
    // The workflow: no retired runner, current Node.js versions, darwin-x64
    // tested with an x64 Node.js on Apple silicon, every job time-limited.
    const workflow = readFileSync(join(project, '.github', 'workflows', 'ci.yml'), 'utf8')
    assert.doesNotMatch(workflow, /macos-1[0-3]\b/)
    assert.match(workflow, /node: \[20, 22, 24\]/)
    assert.match(workflow, /- os: macos-latest\n\s+node: 22\n\s+arch: x64/)
    const jobs = workflow.slice(workflow.indexOf('\njobs:\n'))
    assert.deepEqual(jobs.match(/^ {2}[a-z]+:$/gm), ['  build:', '  test:', '  publish:'])
    assert.equal(jobs.match(/^ {4}timeout-minutes: \d+$/gm)?.length, 3)
    assert.match(workflow, /^permissions:\n {2}contents: read$/m)
    assert.equal(napiZig(['new', '@acme/hello-zig'], tmp).status, 1, 'refuses to overwrite')
    assert.equal(napiZig(['new', 'Not A Name'], tmp).status, 1)
  })

  test('doctor finds nothing wrong with a new project', () => {
    const result = napiZig(['doctor', '--json'], project)
    assert.equal(result.status, 0, result.output)
    const report = JSON.parse(result.stdout)
    assert.deepEqual(report.checks.filter((check) => check.status === 'error'), [])
    assert.ok(report.checks.some((check) => check.status === 'ok' && /^Zig 0\.17\./.test(check.message)), result.stdout)
  })

  test('build produces a loadable addon and declarations for the host', { timeout: 300_000 }, () => {
    const result = napiZig(['build', '--debug'], project)
    assert.equal(result.status, 0, result.output)
    assert.ok(existsSync(join(project, `hello-zig.${hostTargetId()}.node`)))
    const dts = readFileSync(join(project, 'index.d.ts'), 'utf8')
    assert.match(dts, /export declare function sum\(a: number, b: number\): number/)
    assert.match(dts, /export declare class Counter/)

    const tests = spawnSync(process.execPath, ['--test'], { cwd: project, encoding: 'utf8' })
    assert.equal(tests.status, 0, `${tests.stdout}${tests.stderr}`)
  })

  test('build cross-compiles', { timeout: 300_000 }, () => {
    const result = napiZig(['build', '--target', 'win32-x64', '--target', 'darwin-arm64', '--optimize', 'ReleaseSmall'], project)
    assert.equal(result.status, 0, result.output)
    const dll = readFileSync(join(project, 'hello-zig.win32-x64.node'))
    assert.equal(dll.subarray(0, 2).toString('latin1'), 'MZ')
    const dylib = readFileSync(join(project, 'hello-zig.darwin-arm64.node'))
    assert.equal(dylib.readUInt32LE(0), 0xfeedfacf)
    assert.equal(napiZig(['build', '--target', 'plan9-x64'], project).status, 1)
  })

  test('darwin-universal merges both Mac architectures', { timeout: 300_000 }, () => {
    const result = napiZig(['build', '--target', 'darwin-universal', '--optimize', 'small'], project)
    assert.equal(result.status, 0, result.output)
    const universal = readFileSync(join(project, 'hello-zig.darwin-universal.node'))
    const slices = readUniversal(universal)
    assert.deepEqual(slices.map((s) => s.name), ['x86_64', 'arm64'])
    for (const slice of slices) {
      assert.equal(slice.offset % 16384, 0, 'slices are page aligned')
      const image = universal.subarray(slice.offset, slice.offset + slice.size)
      assert.equal(machoArch(image).name, slice.name)
    }
    // Each slice is byte-identical to the thin build it came from.
    const arm = readFileSync(join(project, 'hello-zig.darwin-arm64.node'))
    assert.ok(universal.subarray(slices[1].offset, slices[1].offset + slices[1].size).equals(arm))
    assert.throws(() => createUniversal([arm, arm]), /duplicate architecture/)
    assert.throws(() => createUniversal([arm, Buffer.from('not mach-o, definitely not at all')]), /not a thin 64-bit Mach-O/)
  })

  test('wasm32-wasi and dynamic host binding build', { timeout: 300_000 }, () => {
    const wasm = napiZig(['build', '--target', 'wasm32-wasi', '--optimize', 'small'], project)
    assert.equal(wasm.status, 0, wasm.output)
    assert.equal(readFileSync(join(project, 'hello-zig.wasm32-wasi.wasm')).subarray(0, 4).toString('latin1'), '\0asm')
    // A single-threaded module has a memory of its own.
    assert.equal(wasmMemoryImport(readFileSync(join(project, 'hello-zig.wasm32-wasi.wasm'))), null)

    const threads = napiZig(['build', '--target', 'wasm32-wasi-threads', '--optimize', 'small'], project)
    assert.equal(threads.status, 0, threads.output)
    const module = new WebAssembly.Module(readFileSync(join(project, 'hello-zig.wasm32-wasi-threads.wasm')))
    assert.ok(WebAssembly.Module.exports(module).some((e) => e.name === 'wasi_thread_start'))
    assert.ok(WebAssembly.Module.imports(module).some((i) => i.module === 'wasi' && i.name === 'thread-spawn'))
    // The threaded one imports it, shared, with addAddon's default bounds -
    // which the generated loaders read from the module.
    assert.deepEqual(wasmMemoryImport(readFileSync(join(project, 'hello-zig.wasm32-wasi-threads.wasm'))), {
      initial: (32 << 20) / 65536,
      maximum: 2 ** 30 / 65536,
      shared: true,
      memory64: false,
      pageSize: 65536,
    })
    const loader = readFileSync(join(project, 'hello-zig.wasm32-wasi-threads.cjs'), 'utf8')
    assert.match(loader, /maximum: imported\.maximum/, 'no bounds baked in unless package.json gives some')

    const dynamic = napiZig(['build', '--target', 'win32-x64', '--dynamic-host', '--optimize', 'small'], project)
    assert.equal(dynamic.status, 0, dynamic.output)
    const dll = readFileSync(join(project, 'hello-zig.win32-x64.node')).toString('latin1')
    assert.ok(!dll.includes('node.exe'), 'a dynamically bound addon does not import from node.exe')
    assert.ok(dll.includes('GetProcAddress'))
  })

  test('artifacts lays out per-platform npm packages', () => {
    const host = hostTargetId()
    const result = napiZig(['artifacts', '--target', host, '--target', 'win32-x64', '--target', 'linux-arm64-musl'], project)
    assert.equal(result.status, 0, result.output)
    assert.match(result.stderr, /hello-zig\.linux-arm64-musl\.node has not been built yet/)

    const platformPkg = JSON.parse(readFileSync(join(project, 'npm', 'win32-x64', 'package.json'), 'utf8'))
    assert.deepEqual(
      { name: platformPkg.name, os: platformPkg.os, cpu: platformPkg.cpu, main: platformPkg.main },
      { name: '@acme/hello-zig-win32-x64', os: ['win32'], cpu: ['x64'], main: 'hello-zig.win32-x64.node' },
    )
    assert.deepEqual(JSON.parse(readFileSync(join(project, 'npm', 'linux-arm64-musl', 'package.json'), 'utf8')).libc, ['musl'])
    assert.ok(existsSync(join(project, 'npm', host, `hello-zig.${host}.node`)))

    const pkg = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
    assert.equal(pkg.optionalDependencies[`@acme/hello-zig-${host}`], '0.1.0')
    assert.equal(pkg.optionalDependencies['@acme/hello-zig-win32-x64'], '0.1.0')
  })

  test('artifacts points browser.mjs at the wasm flavour in napi.targets', () => {
    const packagePath = join(project, 'package.json')
    const original = readFileSync(packagePath, 'utf8')
    const browserPath = join(project, 'browser.mjs')
    const originalBrowser = readFileSync(browserPath, 'utf8')
    const typesPath = join(project, 'browser.d.mts')
    const originalTypes = readFileSync(typesPath, 'utf8')
    try {
      const pkg = JSON.parse(original)
      pkg.napi.targets = [hostTargetId(), 'wasm32-wasi-threads']
      writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
      let result = napiZig(['artifacts', '--target', hostTargetId()], project)
      assert.equal(result.status, 0, result.output)
      assert.match(readFileSync(browserPath, 'utf8'), /^export \{ default, load \} from '@acme\/hello-zig-wasm32-wasi-threads'$/m)
      // Its declarations with it (1.17).
      const types = readFileSync(typesPath, 'utf8')
      assert.match(types, /^export \{ default, load \} from '@acme\/hello-zig-wasm32-wasi-threads'$/m)
      assert.match(types, /^export type \{ Addon, LoadOptions \} from '@acme\/hello-zig-wasm32-wasi-threads'$/m)
      // Both flavours: the single-threaded one, which needs no isolation.
      pkg.napi.targets = [hostTargetId(), 'wasm32-wasi-threads', 'wasm32-wasi']
      writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
      result = napiZig(['artifacts', '--target', hostTargetId()], project)
      assert.equal(result.status, 0, result.output)
      assert.equal(readFileSync(browserPath, 'utf8'), originalBrowser)
      assert.equal(readFileSync(typesPath, 'utf8'), originalTypes)
      // A project made before 1.17: its "." export gets a types condition
      // per branch, and browser.d.mts for the flavour browser.mjs loads.
      pkg.exports['.'] = { types: './index.d.ts', node: './index.js', browser: './browser.mjs', default: './index.js' }
      pkg.files = pkg.files.filter((file) => file !== 'browser.d.mts')
      writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
      rmSync(typesPath)
      result = napiZig(['artifacts', '--target', hostTargetId()], project)
      assert.equal(result.status, 0, result.output)
      assert.match(result.stdout, /gives each condition of "\." its declarations/)
      const migrated = JSON.parse(readFileSync(packagePath, 'utf8'))
      assert.deepEqual(migrated.exports['.'], MAIN_ENTRY)
      assert.ok(migrated.files.includes('browser.d.mts'))
      assert.equal(readFileSync(typesPath, 'utf8'), originalTypes)
      // A browser.mjs written by hand stays as it is.
      writeFileSync(browserPath, "export { default } from './my-loader.mjs'\n")
      pkg.napi.targets = [hostTargetId(), 'wasm32-wasi-threads']
      writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
      result = napiZig(['artifacts', '--target', hostTargetId()], project)
      assert.equal(result.status, 0, result.output)
      assert.equal(readFileSync(browserPath, 'utf8'), "export { default } from './my-loader.mjs'\n")
      // (Nor does a project with such a browser.mjs get browser.d.mts.)
      pkg.exports['.'] = { types: './index.d.ts', node: './index.js', browser: './browser.mjs', default: './index.js' }
      writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
      rmSync(typesPath)
      result = napiZig(['artifacts', '--target', hostTargetId()], project)
      assert.equal(result.status, 0, result.output)
      assert.equal(existsSync(typesPath), false)
      assert.equal(JSON.parse(readFileSync(packagePath, 'utf8')).exports['.'].types, './index.d.ts')
    } finally {
      writeFileSync(packagePath, original)
      writeFileSync(browserPath, originalBrowser)
      writeFileSync(typesPath, originalTypes)
    }
  })

  test('publish refuses an incomplete release', () => {
    const result = napiZig(['publish', '--dry-run'], project)
    assert.equal(result.status, 1)
    assert.match(result.stderr, /not ready to publish/)
    assert.match(result.stderr, /npm\/linux-arm64-musl: hello-zig\.linux-arm64-musl\.node is missing/)
  })

  test('publish --dry-run runs npm for platform packages first, then the main package', () => {
    // A stand-in for npm that records how it was called: the tests must
    // never be able to reach a registry.
    const log = join(tmp, 'npm-calls.jsonl')
    const fakeNpm = join(tmp, 'fake-npm.cjs')
    writeFileSync(fakeNpm, `#!/usr/bin/env node
require('node:fs').appendFileSync(${JSON.stringify(log)}, JSON.stringify({ cwd: process.cwd(), args: process.argv.slice(2) }) + '\\n')
`)
    chmodSync(fakeNpm, 0o755)

    rmSync(join(project, 'npm', 'linux-arm64-musl'), { recursive: true })
    const pkgPath = join(project, 'package.json')
    const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))
    delete pkg.optionalDependencies['@acme/hello-zig-linux-arm64-musl']
    writeFileSync(pkgPath, JSON.stringify(pkg, null, 2))

    const result = napiZig(['publish', '--dry-run', '--tag', 'next'], project, { NAPI_ZIG_NPM: fakeNpm })
    assert.equal(result.status, 0, result.output)
    // The host package plus win32-x64; one package when the host is win32-x64.
    const platforms = readdirSync(join(project, 'npm')).length
    const total = platforms + 1
    assert.match(result.stdout, new RegExp(`dry run complete, ${total} packages checked, nothing was uploaded`))

    const all = readFileSync(log, 'utf8').trim().split('\n').map((line) => JSON.parse(line))
    // First npm view for each package (this one answers nothing: not
    // published), then npm publish.
    const views = all.filter((call) => call.args[0] === 'view')
    assert.equal(views.length, total)
    assert.ok(all.slice(0, total).every((call) => call.args[0] === 'view'), 'everything is checked before anything is published')
    assert.deepEqual(views.at(-1).args, ['view', '@acme/hello-zig@0.1.0', 'version', '--json'])
    const calls = all.filter((call) => call.args[0] === 'publish')
    assert.equal(calls.length, total)
    for (const call of calls) assert.deepEqual(call.args, ['publish', '--access', 'public', '--tag', 'next', '--dry-run'])
    for (const call of calls.slice(0, -1)) assert.match(call.cwd, /npm[\\/]/)
    assert.ok(calls.at(-1).cwd.endsWith('hello-zig'), 'the main package goes last')
  })

  test('publish stops at the first failing package', () => {
    // npm view says "not found"; npm publish fails.
    const failingNpm = join(tmp, 'failing-npm.cjs')
    writeFileSync(failingNpm, `#!/usr/bin/env node
if (process.argv[2] === 'view') { console.error('npm error code E404'); process.exit(1) }
process.exit(1)
`)
    chmodSync(failingNpm, 0o755)
    const result = napiZig(['publish'], project, { NAPI_ZIG_NPM: failingNpm })
    assert.equal(result.status, 1)
    assert.match(result.stderr, /exited with code 1/)
  })

  const npm = (args, options = {}) => {
    const [command, argv, spawnOptions] = npmCommand(args)
    return spawnSync(command, argv, { ...spawnOptions, ...options, encoding: 'utf8' })
  }
  test('npm pack sees the right files', { skip: npm(['--version']).status !== 0 && 'npm not found' }, () => {
    const pack = (cwd) => JSON.parse(npm(['pack', '--dry-run', '--json'], { cwd }).stdout)[0]
    const host = hostTargetId()
    const platform = pack(join(project, 'npm', host))
    assert.equal(platform.name, `@acme/hello-zig-${host}`)
    assert.deepEqual(platform.files.map((f) => f.path).sort(), [`hello-zig.${host}.node`, 'package.json'])
    const main = pack(project)
    assert.deepEqual(main.files.map((f) => f.path).sort(), ['browser.d.mts', 'browser.mjs', 'index.d.ts', 'index.js', 'package.json'])
  })

  // emnapi, from the repository's development dependencies (npm install at
  // the root): what an installed wasm package would pull in.
  const emnapi = ['@emnapi/core', '@emnapi/runtime', '@emnapi/wasi-threads', 'tslib'].map((name) => join(repo, 'node_modules', name))
  const offline =
    (npm(['--version']).status !== 0 && 'npm not found') ||
    (spawnSync('tar', ['--version']).status !== 0 && 'tar not found') ||
    (!emnapi.every((dir) => existsSync(dir)) && 'emnapi is not installed (npm install at the repository root)')
  test('wasm packages: artifacts, npm pack, and index.js falls back to them', { skip: offline, timeout: 300_000 }, async () => {
    // (Built by the wasm test above, each with its loader.)
    const singleFiles = [
      'hello-zig.wasm32-wasi.wasm',
      'hello-zig.wasm32-wasi.d.mts',
      'hello-zig.wasm32-wasi.d.cts',
      'hello-zig.wasm32-wasi.cjs',
      'hello-zig.wasm32-wasi.browser.mjs',
      'hello-zig.wasm32-wasi.browser-load.mjs',
      'hello-zig.wasm32-wasi.browser.d.mts',
      'hello-zig.wasm32-wasi.browser-load.d.mts',
      'hello-zig.wasm32-wasi.wasm.d.mts',
    ]
    const threadedFiles = [
      'hello-zig.wasm32-wasi-threads.wasm',
      'hello-zig.wasm32-wasi-threads.d.mts',
      'hello-zig.wasm32-wasi-threads.d.cts',
      'hello-zig.wasm32-wasi-threads.cjs',
      'hello-zig.wasm32-wasi-threads.worker.cjs',
      'hello-zig.wasm32-wasi-threads.browser.mjs',
      'hello-zig.wasm32-wasi-threads.browser-load.mjs',
      'hello-zig.wasm32-wasi-threads.browser-worker.mjs',
      'hello-zig.wasm32-wasi-threads.browser.d.mts',
      'hello-zig.wasm32-wasi-threads.browser-load.d.mts',
      'hello-zig.wasm32-wasi-threads.wasm.d.mts',
      'hello-zig.wasm32-wasi-threads.browser-worker.d.mts',
    ]
    for (const file of [...singleFiles, ...threadedFiles].filter((f) => !f.endsWith('.wasm'))) {
      assert.ok(existsSync(join(project, file)), `napi-zig build writes ${file}`)
    }
    const result = napiZig(['artifacts', '--target', 'wasm32-wasi', '--target', 'wasm32-wasi-threads'], project)
    assert.equal(result.status, 0, result.output)
    const single = JSON.parse(readFileSync(join(project, 'npm', 'wasm32-wasi', 'package.json'), 'utf8'))
    assert.equal(single.name, '@acme/hello-zig-wasm32-wasi')
    assert.equal(single.main, 'hello-zig.wasm32-wasi.cjs')
    assert.equal(single.browser, 'hello-zig.wasm32-wasi.browser.mjs')
    assert.equal(single.types, 'hello-zig.wasm32-wasi.d.cts')
    // Each branch with its declarations (1.17): the CommonJS loader's are
    // the addon's, as a CommonJS module.
    const loaderEntry = { types: './hello-zig.wasm32-wasi.d.cts', default: './hello-zig.wasm32-wasi.cjs' }
    const browserEntry = { types: './hello-zig.wasm32-wasi.browser.d.mts', default: './hello-zig.wasm32-wasi.browser.mjs' }
    assert.deepEqual(single.exports['.'], { node: loaderEntry, browser: browserEntry, import: browserEntry, default: loaderEntry })
    assert.equal(
      readFileSync(join(project, 'npm', 'wasm32-wasi', 'hello-zig.wasm32-wasi.d.cts'), 'utf8'),
      readFileSync(join(project, 'npm', 'wasm32-wasi', 'hello-zig.wasm32-wasi.d.mts'), 'utf8'),
    )
    // For bundlers that copy neither assets nor workers by themselves (1.15),
    // with declarations (1.16).
    assert.deepEqual(single.exports['./load'], {
      types: './hello-zig.wasm32-wasi.browser-load.d.mts',
      default: './hello-zig.wasm32-wasi.browser-load.mjs',
    })
    assert.deepEqual(single.exports['./wasm'], { types: './hello-zig.wasm32-wasi.wasm.d.mts', default: './hello-zig.wasm32-wasi.wasm' })
    assert.equal(single.exports['./worker'], undefined)
    assert.deepEqual(single.files, singleFiles)
    assert.deepEqual(Object.keys(single.dependencies).sort(), ['@emnapi/core', '@emnapi/runtime'])
    assert.ok(!single.os && !single.cpu, 'a wasm package installs on every platform')
    const threaded = JSON.parse(readFileSync(join(project, 'npm', 'wasm32-wasi-threads', 'package.json'), 'utf8'))
    assert.deepEqual(threaded.files, threadedFiles)
    assert.deepEqual(threaded.exports['./worker'], {
      types: './hello-zig.wasm32-wasi-threads.browser-worker.d.mts',
      default: './hello-zig.wasm32-wasi-threads.browser-worker.mjs',
    })
    // The declarations of the threaded build itself.
    assert.match(readFileSync(join(project, 'npm', 'wasm32-wasi-threads', 'hello-zig.wasm32-wasi-threads.d.mts'), 'utf8'), /export declare function fib\(/)
    assert.ok(threaded.dependencies['@emnapi/wasi-threads'])
    const pkg = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8'))
    assert.equal(pkg.optionalDependencies['@acme/hello-zig-wasm32-wasi'], '0.1.0')
    // The main package re-exports them, for strict package managers (1.16).
    assert.deepEqual(pkg.exports['./wasm32-wasi/load'], { types: './wasm/wasm32-wasi/load.d.mts', default: './wasm/wasm32-wasi/load.mjs' })
    assert.deepEqual(
      Object.keys(pkg.exports).filter((key) => key.includes('wasm32')),
      ['./wasm32-wasi', './wasm32-wasi/load', './wasm32-wasi/wasm', './wasm32-wasi-threads', './wasm32-wasi-threads/load', './wasm32-wasi-threads/wasm', './wasm32-wasi-threads/worker'],
    )
    assert.ok(pkg.files.includes('wasm'))
    assert.equal(
      readFileSync(join(project, 'wasm', 'wasm32-wasi-threads', 'worker.mjs'), 'utf8').split('\n').filter((line) => !line.startsWith('//')).join('\n'),
      "import \"@acme/hello-zig-wasm32-wasi-threads/worker\"\n",
    )

    // publish checks the loader files too.
    rmSync(join(project, 'npm', 'wasm32-wasi', 'hello-zig.wasm32-wasi.cjs'))
    rmSync(join(project, 'wasm', 'wasm32-wasi', 'load.mjs'))
    const incomplete = napiZig(['publish', '--dry-run'], project)
    assert.equal(incomplete.status, 1)
    assert.match(incomplete.stderr, /npm\/wasm32-wasi: hello-zig\.wasm32-wasi\.cjs is missing/)
    assert.match(incomplete.stderr, /wasm\/wasm32-wasi\/load\.mjs is missing/)
    assert.equal(napiZig(['artifacts', '--target', 'wasm32-wasi'], project).status, 0)

    // Packed for real, then installed by hand into a project of a machine
    // with no native binary: nothing goes near a registry.
    const packs = join(tmp, 'packs')
    mkdirSync(packs, { recursive: true })
    const tarball = (cwd) => {
      const packed = npm(['pack', '--json', '--pack-destination', packs], { cwd })
      assert.equal(packed.status, 0, packed.stderr)
      const [info] = JSON.parse(packed.stdout)
      return { info, file: join(packs, info.filename) }
    }
    const main = tarball(project)
    assert.ok(!main.info.files.some((f) => /\.(node|wasm|cjs)$/.test(f.path)), 'the main package carries no binary')
    assert.ok(main.info.files.some((f) => f.path === 'wasm/wasm32-wasi-threads/worker.mjs'), 'and the re-exports of the wasm packages')
    const wasmPacks = Object.fromEntries(['wasm32-wasi', 'wasm32-wasi-threads'].map((id) => [id, tarball(join(project, 'npm', id))]))
    assert.deepEqual(wasmPacks['wasm32-wasi'].info.files.map((f) => f.path).sort(), [...singleFiles, 'package.json'].sort())
    assert.deepEqual(wasmPacks['wasm32-wasi-threads'].info.files.map((f) => f.path).sort(), [...threadedFiles, 'package.json'].sort())

    const consumer = join(tmp, 'consumer')
    const modules = join(consumer, 'node_modules')
    const install = (file, name) => untar(file, join(modules, name))
    install(main.file, '@acme/hello-zig')
    install(wasmPacks['wasm32-wasi'].file, '@acme/hello-zig-wasm32-wasi')
    install(wasmPacks['wasm32-wasi-threads'].file, '@acme/hello-zig-wasm32-wasi-threads')
    for (const dir of emnapi) cpSync(dir, join(modules, ...dir.split(/[\\/]/).slice(-(dir.includes('@emnapi') ? 2 : 1))), { recursive: true })
    writeFileSync(join(consumer, 'package.json'), '{ "name": "consumer", "private": true }\n')

    // The declarations of the browser modules, with the addon's own (1.16).
    cpSync(join(here, 'types', 'wasm-usage.ts'), join(consumer, 'wasm-usage.ts'))
    const diagnostics = await typecheckBrowserApp(join(consumer, 'wasm-usage.ts'))
    if (diagnostics !== null) assert.deepEqual(diagnostics, [])

    // Every export of every package, under each resolution mode, from an ES
    // module app and a CommonJS one, laid out by npm and by pnpm (1.17).
    const packages = {
      '@acme/hello-zig': main.file,
      '@acme/hello-zig-wasm32-wasi': wasmPacks['wasm32-wasi'].file,
      '@acme/hello-zig-wasm32-wasi-threads': wasmPacks['wasm32-wasi-threads'].file,
      ...Object.fromEntries(emnapi.map((dir) => [relative(join(repo, 'node_modules'), dir).replaceAll('\\', '/'), dir])),
    }
    const matrix = await typecheckMatrix(join(tmp, 'type-matrix'), packages, '@acme/hello-zig')
    if (matrix !== null) {
      for (const [mode, found] of Object.entries(matrix)) assert.deepEqual(found, [], mode)
    }
    // And what arethetypeswrong makes of the packages, where it is installed
    // (npm install at the repository root). Not problems here: named imports
    // of a CommonJS module from an ES module (TypeScript allows them, Node.js
    // cannot see the names of an addon's exports: import the default export),
    // require() of the browser modules (ES modules; import() them), and the
    // main package's browser entry (an ES module with a default export)
    // standing for index.js with a bundler's resolution, which has no
    // "browser" condition: bundlers for the web load browser.mjs.
    const attw = (() => {
      try {
        return createRequire(join(repo, 'package.json')).resolve('@arethetypeswrong/cli/package.json')
      } catch {
        return null
      }
    })()
    if (attw) {
      const bin = join(dirname(attw), JSON.parse(readFileSync(attw, 'utf8')).bin.attw)
      for (const file of Object.values(packages).filter((source) => source.endsWith('.tgz'))) {
        const run = spawnSync(
          process.execPath,
          [bin, '--format', 'ascii', '--no-emoji', '--no-color', '--profile', 'node16', '--ignore-rules', 'named-exports', 'cjs-resolves-to-esm', 'false-export-default', '--', file],
          { encoding: 'utf8', timeout: 120_000 },
        )
        assert.equal(run.status, 0, `${run.stdout}${run.stderr}`)
      }
    }

    const use = (code) => {
      const run = spawnSync(process.execPath, ['-e', code], { cwd: consumer, encoding: 'utf8', timeout: 60_000 })
      assert.equal(run.status, 0, `${run.stdout}${run.stderr}`)
      return JSON.parse(run.stdout.trim().split('\n').pop())
    }
    const loaded = (id) => `Object.keys(require.cache).some((file) => file.endsWith(${JSON.stringify(`hello-zig.${id}.cjs`)}))`
    // Both wasm builds installed: the threaded one, with Async on its threads.
    assert.deepEqual(
      use(`const addon = require('@acme/hello-zig')
addon.fib(20).then((fib) => console.log(JSON.stringify({ sum: addon.sum(2, 3), greet: addon.greet('wasm'), inc: new addon.Counter(41).inc(), fib, threads: ${loaded('wasm32-wasi-threads')} })))`),
      { sum: 5, greet: 'Hello, wasm!', inc: 42, fib: 6765, threads: true },
    )
    // The same through import (the "node" condition: index.js, then the
    // CommonJS loader, never the browser module).
    writeFileSync(join(consumer, 'esm.mjs'), `import addon from '@acme/hello-zig'
const fib = await addon.fib(10)
const { cache } = (await import('node:module')).createRequire(import.meta.url)
console.log(JSON.stringify({ sum: addon.sum(2, 3), fib, threads: Object.keys(cache).some((file) => file.endsWith('hello-zig.wasm32-wasi-threads.cjs')) }))`)
    const esm = spawnSync(process.execPath, ['esm.mjs'], { cwd: consumer, encoding: 'utf8', timeout: 60_000 })
    assert.equal(esm.status, 0, `${esm.stdout}${esm.stderr}`)
    assert.deepEqual(JSON.parse(esm.stdout.trim().split('\n').pop()), { sum: 5, fib: 55, threads: true })
    // Only the single-threaded one.
    rmSync(join(modules, '@acme', 'hello-zig-wasm32-wasi-threads'), { recursive: true })
    assert.deepEqual(
      use(`const addon = require('@acme/hello-zig')
console.log(JSON.stringify({ sum: addon.sum(2, 3), single: ${loaded('wasm32-wasi')} }))`),
      { sum: 5, single: true },
    )
    // A native package for this platform comes first.
    const host = hostTargetId()
    if (existsSync(join(project, 'npm', host, `hello-zig.${host}.node`))) {
      install(tarball(join(project, 'npm', host)).file, `@acme/hello-zig-${host}`)
      assert.deepEqual(
        use(`const addon = require('@acme/hello-zig')
console.log(JSON.stringify({ sum: addon.sum(2, 3), wasm: ${loaded('wasm32-wasi')} }))`),
        { sum: 5, wasm: false },
      )
    }
    // And nothing at all is an error that says what to install.
    rmSync(modules, { recursive: true })
    mkdirSync(modules)
    install(main.file, '@acme/hello-zig')
    const none = spawnSync(process.execPath, ['-e', "require('@acme/hello-zig')"], { cwd: consumer, encoding: 'utf8' })
    assert.notEqual(none.status, 0)
    assert.match(none.stderr, /no binary found .* nor a WebAssembly build/)
  })
})

// Packaging and publishing of a project whose binaries are stand-ins: no
// zig, and a fake npm whose registry is a file.
describe('artifacts and publish (fake binaries, fake registry)', () => {
  let dir
  let project
  let registry
  let log
  let fakeNpm
  const targets = ['linux-x64-gnu', 'linux-arm-gnueabihf', 'win32-ia32', 'freebsd-x64']

  before(() => {
    dir = mkdtempSync(join(tmpdir(), 'napi-zig-release-'))
    project = join(dir, 'demo')
    mkdirSync(join(project, 'out'), { recursive: true })
    writeFileSync(join(project, 'package.json'), JSON.stringify({
      name: '@acme/demo',
      version: '1.2.3',
      main: 'index.js',
      license: 'MIT',
      publishConfig: { registry: 'https://registry.example.test/' },
      napi: { name: 'demo', targets },
    }, null, 2))
    writeFileSync(join(project, 'index.js'), '')
    for (const id of targets) writeFileSync(join(project, 'out', `demo.${id}.node`), id)

    // The registry: one "name@version" per line. `npm view` answers the
    // version, or E404 as npm does for a package it does not know; `npm
    // publish` adds the package in its directory, and fails once
    // FAKE_NPM_PUBLISHES packages are out (a rate limit, say).
    registry = join(dir, 'registry.txt')
    log = join(dir, 'npm-calls.jsonl')
    fakeNpm = join(dir, 'fake-npm.cjs')
    writeFileSync(fakeNpm, `#!/usr/bin/env node
const fs = require('node:fs')
const args = process.argv.slice(2)
fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({ cwd: process.cwd(), args }) + '\\n')
const published = fs.existsSync(${JSON.stringify(registry)}) ? fs.readFileSync(${JSON.stringify(registry)}, 'utf8').split('\\n').filter(Boolean) : []
if (args[0] === 'view') {
  if (process.env.FAKE_NPM_VIEW_FAILS) { console.error('npm error code ETIMEDOUT'); process.exit(1) }
  if (published.includes(args[1])) { console.log(JSON.stringify(args[1].slice(args[1].lastIndexOf('@') + 1))); process.exit(0) }
  console.error('npm error code E404'); console.error('npm error 404 Not Found - GET ' + args[1]); process.exit(1)
}
if (args[0] === 'publish') {
  const limit = process.env.FAKE_NPM_PUBLISHES
  if (limit !== undefined && published.length >= Number(limit)) { console.error('npm error code E429'); process.exit(1) }
  const { name, version } = JSON.parse(fs.readFileSync('package.json', 'utf8'))
  if (published.includes(name + '@' + version)) { console.error('npm error code E403 cannot publish over'); process.exit(1) }
  fs.appendFileSync(${JSON.stringify(registry)}, name + '@' + version + '\\n')
  process.exit(0)
}
process.exit(2)
`)
    chmodSync(fakeNpm, 0o755)
  })
  after(() => rmSync(dir, { recursive: true, force: true }))

  const calls = () => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map((line) => JSON.parse(line)) : [])
  const publishedNames = () => (existsSync(registry) ? readFileSync(registry, 'utf8').trim().split('\n').filter(Boolean) : [])

  test('artifacts takes the binaries from --out-dir', () => {
    const plain = napiZig(['artifacts'], project)
    assert.equal(plain.status, 0, plain.output)
    for (const id of targets) assert.match(plain.stderr, new RegExp(`demo\\.${id}\\.node has not been built yet`))

    const result = napiZig(['artifacts', '--out-dir', 'out'], project)
    assert.equal(result.status, 0, result.output)
    assert.doesNotMatch(result.stderr, /has not been built yet/)
    for (const id of targets) assert.equal(readFileSync(join(project, 'npm', id, `demo.${id}.node`), 'utf8'), id)
    const manifest = (id) => JSON.parse(readFileSync(join(project, 'npm', id, 'package.json'), 'utf8'))
    const fields = (id) => [manifest(id).os, manifest(id).cpu, manifest(id).libc]
    assert.deepEqual(fields('linux-arm-gnueabihf'), [['linux'], ['arm'], ['glibc']])
    assert.deepEqual(fields('win32-ia32'), [['win32'], ['ia32'], undefined])
    assert.deepEqual(fields('freebsd-x64'), [['freebsd'], ['x64'], undefined])
    assert.deepEqual(manifest('freebsd-x64').publishConfig, { registry: 'https://registry.example.test/' })
    // (An absolute --out-dir too.)
    const absolute = napiZig(['artifacts', '--out-dir', join(project, 'out'), '--target', 'win32-ia32'], project)
    assert.equal(absolute.status, 0, absolute.output)
    assert.doesNotMatch(absolute.stderr, /has not been built yet/)
  })

  test('artifacts reports packages of targets no longer listed; --clean removes them', () => {
    const packagePath = join(project, 'package.json')
    const pkg = JSON.parse(readFileSync(packagePath, 'utf8'))
    // freebsd-x64 is dropped from the list after it was packaged.
    pkg.napi.targets = targets.filter((id) => id !== 'freebsd-x64')
    writeFileSync(packagePath, JSON.stringify(pkg, null, 2))

    const warned = napiZig(['artifacts', '--out-dir', 'out'], project)
    assert.equal(warned.status, 0, warned.output)
    assert.match(warned.stderr, /npm\/freebsd-x64 is not in "napi.targets" and would be published; remove it with "napi-zig artifacts --clean"/)
    assert.ok(existsSync(join(project, 'npm', 'freebsd-x64')), 'only reported')
    // publish refuses it.
    const refused = napiZig(['publish', '--dry-run'], project, { NAPI_ZIG_NPM: fakeNpm })
    assert.equal(refused.status, 1)
    assert.match(refused.stderr, /npm\/freebsd-x64: freebsd-x64 is not in "napi.targets"/)
    assert.deepEqual(calls(), [], 'npm was not run')
    // A target asked for on the command line is not stale.
    const asked = napiZig(['artifacts', '--out-dir', 'out', '--target', 'freebsd-x64'], project)
    assert.equal(asked.status, 0, asked.output)
    assert.doesNotMatch(asked.stderr, /is not in "napi.targets"/)

    const cleaned = napiZig(['artifacts', '--out-dir', 'out', '--clean'], project)
    assert.equal(cleaned.status, 0, cleaned.output)
    assert.match(cleaned.stdout, /removed npm\/freebsd-x64/)
    assert.ok(!existsSync(join(project, 'npm', 'freebsd-x64')))
    assert.deepEqual(readdirSync(join(project, 'npm')).sort(), [...pkg.napi.targets].sort())
    const cleanedPkg = JSON.parse(readFileSync(packagePath, 'utf8'))
    assert.deepEqual(Object.keys(cleanedPkg.optionalDependencies).sort(), pkg.napi.targets.map((id) => `@acme/demo-${id}`).sort())
    // Unknown target ids fail before anything is written.
    assert.equal(napiZig(['artifacts', '--target', 'plan9-x64'], project).status, 1)
    assert.ok(!existsSync(join(project, 'npm', 'plan9-x64')))
  })

  test('publish is resumable: what is on the registry is skipped, the main package goes last', () => {
    const platforms = JSON.parse(readFileSync(join(project, 'package.json'), 'utf8')).napi.targets.map((id) => `@acme/demo-${id}@1.2.3`)
    rmSync(log, { force: true })
    // Stops after two packages, as a rate limit would.
    const first = napiZig(['publish'], project, { NAPI_ZIG_NPM: fakeNpm, FAKE_NPM_PUBLISHES: '2' })
    assert.equal(first.status, 1)
    assert.match(first.stderr, /exited with code 1/)
    assert.equal(publishedNames().length, 2)
    assert.ok(!publishedNames().includes('@acme/demo@1.2.3'), 'the main package is not published without its platform packages')
    // Every package was checked, against the publishConfig registry.
    const views = calls().filter((c) => c.args[0] === 'view')
    assert.equal(views.length, platforms.length + 1)
    for (const call of views) assert.deepEqual(call.args.slice(2), ['version', '--json', '--registry', 'https://registry.example.test/'])

    // Run again: the two that went out are skipped, the rest follows.
    rmSync(log, { force: true })
    const second = napiZig(['publish'], project, { NAPI_ZIG_NPM: fakeNpm })
    assert.equal(second.status, 0, second.output)
    assert.match(second.stdout, /published 2 packages \(2 already published, skipped\)/)
    assert.equal((second.stdout.match(/is already published, skipping/g) ?? []).length, 2)
    const publishes = calls().filter((c) => c.args[0] === 'publish')
    assert.equal(publishes.length, 2)
    assert.ok(publishes.at(-1).cwd.endsWith('demo'), 'the main package goes last')
    assert.deepEqual(publishedNames().sort(), [...platforms, '@acme/demo@1.2.3'].sort())

    // Once more: nothing left to do.
    rmSync(log, { force: true })
    const third = napiZig(['publish'], project, { NAPI_ZIG_NPM: fakeNpm })
    assert.equal(third.status, 0, third.output)
    assert.match(third.stdout, /all 4 packages are already published, nothing to do/)
    assert.equal(calls().filter((c) => c.args[0] === 'publish').length, 0)
  })

  test('publish stops if npm view fails for another reason than "not found"', () => {
    rmSync(log, { force: true })
    const result = napiZig(['publish'], project, { NAPI_ZIG_NPM: fakeNpm, FAKE_NPM_VIEW_FAILS: '1' })
    assert.equal(result.status, 1)
    assert.match(result.stderr, /could not check whether @acme\/demo-\S+@1\.2\.3 is published/)
    assert.equal(calls().filter((c) => c.args[0] === 'publish').length, 0)
  })

  test('isPublished reads npm view', () => {
    const saved = process.env.NAPI_ZIG_NPM
    process.env.NAPI_ZIG_NPM = fakeNpm
    try {
      assert.equal(isPublished('@acme/demo', '1.2.3', { cwd: project }), true)
      assert.equal(isPublished('@acme/demo', '9.9.9', { cwd: project }), false)
      assert.equal(isPublished('@acme/never', '1.0.0', { cwd: project }), false)
    } finally {
      if (saved === undefined) delete process.env.NAPI_ZIG_NPM
      else process.env.NAPI_ZIG_NPM = saved
    }
  })
})

// The main package's re-exports of its wasm packages (1.16), with stand-in
// binaries: added to "exports" and "files" where missing, dropped with the
// target by --clean, and an "exports" that is not a subpath map left alone.
test('artifacts re-exports the wasm packages from the main package', () => {
  const dir = mkdtempSync(join(tmpdir(), 'napi-zig-reexports-'))
  try {
    const packagePath = join(dir, 'package.json')
    const write = (pkg) => writeFileSync(packagePath, JSON.stringify(pkg, null, 2))
    const read = () => JSON.parse(readFileSync(packagePath, 'utf8'))
    const custom = { types: './my.d.ts', default: './my-load.mjs' }
    write({
      name: 'demo',
      version: '1.0.0',
      exports: { '.': './index.js', './wasm32-wasi/load': custom },
      files: ['index.js', 'wasm/'],
      napi: { targets: ['wasm32-wasi', 'wasm32-wasi-threads'] },
    })
    writeFileSync(join(dir, 'index.d.ts'), 'export declare function sum(a: number, b: number): number\n')
    for (const id of ['wasm32-wasi', 'wasm32-wasi-threads']) writeFileSync(join(dir, `demo.${id}.wasm`), '')
    const result = napiZig(['artifacts'], dir)
    assert.equal(result.status, 0, result.output)
    assert.match(result.stdout, /package\.json now exports \.\/wasm32-wasi, \.\/wasm32-wasi\/wasm, \.\/wasm32-wasi-threads,/)
    let pkg = read()
    assert.deepEqual(pkg.exports['./wasm32-wasi/load'], custom, 'an entry of its own is kept')
    assert.deepEqual(pkg.exports['./wasm32-wasi-threads/worker'], {
      types: './wasm/wasm32-wasi-threads/worker.d.mts',
      default: './wasm/wasm32-wasi-threads/worker.mjs',
    })
    assert.deepEqual(pkg.files, ['index.js', 'wasm/'], "'wasm/' is already there")
    assert.match(readFileSync(join(dir, 'wasm', 'wasm32-wasi', 'load.mjs'), 'utf8'), /^export \{ load \} from "demo-wasm32-wasi\/load"$/m)
    assert.match(readFileSync(join(dir, 'wasm', 'wasm32-wasi', 'index.mjs'), 'utf8'), /^export \{ default, load \} from "demo-wasm32-wasi"$/m)
    assert.ok(!existsSync(join(dir, 'wasm', 'wasm32-wasi', 'worker.mjs')))

    pkg.napi.targets = ['wasm32-wasi']
    write(pkg)
    assert.equal(napiZig(['artifacts', '--clean'], dir).status, 0)
    pkg = read()
    assert.ok(!existsSync(join(dir, 'wasm', 'wasm32-wasi-threads')))
    assert.deepEqual(Object.keys(pkg.exports), ['.', './wasm32-wasi/load', './wasm32-wasi', './wasm32-wasi/wasm'])

    // A single export (no subpaths) cannot take more: the files are
    // reachable by path, 'demo/wasm/wasm32-wasi/load.mjs'.
    write({ ...pkg, exports: './index.js', files: ['index.js'] })
    const plain = napiZig(['artifacts'], dir)
    assert.equal(plain.status, 0, plain.output)
    assert.equal(read().exports, './index.js')
    assert.deepEqual(read().files, ['index.js', 'wasm'])
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
