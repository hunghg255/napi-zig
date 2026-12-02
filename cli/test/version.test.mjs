// `napi-zig version`: one version for the main package and its platform
// packages, by itself or as npm's "version" script. No zig needed.
import { test, describe, beforeEach, afterEach } from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { incrementVersion, jsonRanges, parseVersion, setJsonStrings } from '../lib/version.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const cli = resolve(here, '..', 'bin', 'napi-zig.mjs')

function napiZig(args, cwd, env = {}) {
  // (Not as an npm script, unless a test says so.)
  const base = { ...process.env }
  delete base.npm_lifecycle_event
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8', env: { ...base, ...env } })
  return { ...result, output: `${result.stdout}${result.stderr}` }
}

const hasGit = spawnSync('git', ['--version']).status === 0
const hasNpm = (() => {
  const result = spawnSync(process.platform === 'win32' ? 'npm.cmd' : 'npm', ['--version'], { shell: process.platform === 'win32' })
  return result.status === 0
})()

describe('version arithmetic', () => {
  test('release types follow npm', () => {
    const cases = [
      ['1.2.3', 'patch', undefined, '1.2.4'],
      ['1.2.3', 'minor', undefined, '1.3.0'],
      ['1.2.3', 'major', undefined, '2.0.0'],
      ['1.2.3-beta.1', 'patch', undefined, '1.2.3'],
      ['1.2.0-beta.1', 'minor', undefined, '1.2.0'],
      ['1.2.3-beta.1', 'minor', undefined, '1.3.0'],
      ['2.0.0-rc.1', 'major', undefined, '2.0.0'],
      ['1.2.3', 'premajor', undefined, '2.0.0-0'],
      ['1.2.3', 'preminor', 'beta', '1.3.0-beta.0'],
      ['1.2.3', 'prepatch', 'rc', '1.2.4-rc.0'],
      ['1.2.3', 'prerelease', undefined, '1.2.4-0'],
      ['1.2.3', 'prerelease', 'beta', '1.2.4-beta.0'],
      ['1.2.4-beta.0', 'prerelease', 'beta', '1.2.4-beta.1'],
      ['1.2.4-beta.9', 'prerelease', undefined, '1.2.4-beta.10'],
      ['1.2.4-beta.3', 'prerelease', 'rc', '1.2.4-rc.0'],
      ['1.2.4-beta', 'prerelease', undefined, '1.2.4-beta.0'],
      ['1.2.3', '4.5.6', undefined, '4.5.6'],
      ['1.2.3', 'v4.5.6-alpha.1+build.5', undefined, '4.5.6-alpha.1+build.5'],
    ]
    for (const [from, release, preid, to] of cases) assert.equal(incrementVersion(from, release, preid), to, `${from} ${release} ${preid ?? ''}`)
    assert.throws(() => incrementVersion('1.2.3', 'bigger'), /neither a version .* nor one of major/)
    assert.throws(() => incrementVersion('1.2.3', '01.2.3'), /neither a version/)
    assert.throws(() => incrementVersion('1.2.3', 'prerelease', 'no way'), /not a valid prerelease identifier/)
    assert.equal(parseVersion('1.2'), null)
    assert.deepEqual(parseVersion('1.2.3-a.4'), { major: 1, minor: 2, patch: 3, prerelease: ['a', 4] })
  })

  test('JSON strings are replaced in place', () => {
    const text = '{\r\n\t"a": [1, 2.5e3, true, null, {"b": "x\\"y"}],\r\n\t"version" :"1.0.0", "c": {}, "d": []\r\n}\r\n'
    const ranges = jsonRanges(text)
    assert.equal(ranges.entries.get('a').entries.get(4).entries.get('b').value, 'x"y')
    const updated = setJsonStrings(text, [[['version'], '2.0.0'], [['a', 4, 'b'], 'z']])
    assert.equal(updated, text.replace('"1.0.0"', '"2.0.0"').replace('"x\\"y"', '"z"'))
    assert.throws(() => setJsonStrings(text, [[['missing'], '1']]), /no string at missing/)
    assert.throws(() => jsonRanges('{"a": }'), SyntaxError)
  })
})

describe('napi-zig version', () => {
  let dir
  // A main package written with four-space indentation and arrays on one
  // line, which must survive.
  const mainText = (version = '1.2.3', pin = version) =>
    [
      '{',
      '    "name": "@acme/demo",',
      `    "version": "${version}",`,
      '    "files": ["index.js", "npm"],',
      '    "napi": { "name": "demo", "targets": ["linux-x64-gnu", "win32-x64"] },',
      '    "optionalDependencies": {',
      `        "@acme/demo-linux-x64-gnu": "${pin}",`,
      `        "@acme/demo-win32-x64": "${pin}",`,
      '        "left-pad": "1.0.0"',
      '    }',
      '}',
      '',
    ].join('\n')
  const platformText = (id, version) => `{\n  "name": "@acme/demo-${id}",\n  "version": "${version}",\n  "os": ["${id.split('-')[0]}"]\n}\n`
  const write = (file, text) => {
    mkdirSync(dirname(join(dir, file)), { recursive: true })
    writeFileSync(join(dir, file), text)
  }
  const read = (file) => readFileSync(join(dir, file), 'utf8')
  const versions = () => ({
    main: JSON.parse(read('package.json')).version,
    pins: Object.values(JSON.parse(read('package.json')).optionalDependencies),
    linux: JSON.parse(read('npm/linux-x64-gnu/package.json')).version,
    win32: JSON.parse(read('npm/win32-x64/package.json')).version,
  })

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), 'napi-zig-version-'))
    write('package.json', mainText())
    write('npm/linux-x64-gnu/package.json', platformText('linux-x64-gnu', '1.2.3'))
    write('npm/win32-x64/package.json', platformText('win32-x64', '1.2.3'))
  })
  afterEach(() => rmSync(dir, { recursive: true, force: true }))

  test('without an argument it syncs the packages to package.json, keeping the formatting', () => {
    write('package.json', mainText('1.3.0', '1.2.3'))
    const result = napiZig(['version'], dir)
    assert.equal(result.status, 0, result.output)
    assert.match(result.stdout, /synced to 1\.3\.0: updated package\.json, npm\/linux-x64-gnu\/package\.json, npm\/win32-x64\/package\.json/)
    assert.equal(read('package.json'), mainText('1.3.0'))
    assert.equal(read('npm/win32-x64/package.json'), platformText('win32-x64', '1.3.0'))
    assert.match(read('package.json'), /"left-pad": "1\.0\.0"/, 'other dependencies are left alone')
    const again = napiZig(['version'], dir)
    assert.equal(again.status, 0, again.output)
    assert.match(again.stdout, /@acme\/demo and its 2 platform packages are at 1\.3\.0 already/)
  })

  test('with a release type it bumps them all, and package-lock.json', () => {
    write('package-lock.json', '{\n  "name": "@acme/demo",\n  "version": "1.2.3",\n  "lockfileVersion": 3,\n  "packages": {\n    "": { "name": "@acme/demo", "version": "1.2.3" }\n  }\n}\n')
    const dry = napiZig(['version', 'minor', '--dry-run'], dir)
    assert.equal(dry.status, 0, dry.output)
    assert.match(dry.stdout, /\[dry run\] 1\.2\.3 -> 1\.3\.0: would update package\.json, npm\/linux-x64-gnu\/package\.json, npm\/win32-x64\/package\.json, package-lock\.json/)
    assert.equal(read('package.json'), mainText('1.2.3'), 'a dry run writes nothing')

    const result = napiZig(['version', 'minor'], dir)
    assert.equal(result.status, 0, result.output)
    assert.equal(read('package.json'), mainText('1.3.0'))
    assert.deepEqual(versions(), { main: '1.3.0', pins: ['1.3.0', '1.3.0', '1.0.0'], linux: '1.3.0', win32: '1.3.0' })
    const lock = JSON.parse(read('package-lock.json'))
    assert.deepEqual([lock.version, lock.packages[''].version], ['1.3.0', '1.3.0'])

    assert.equal(napiZig(['version', 'prerelease', '--preid', 'beta'], dir).status, 0)
    assert.equal(versions().main, '1.3.1-beta.0')
    assert.equal(napiZig(['version', 'v2.0.0'], dir).status, 0)
    assert.deepEqual(versions(), { main: '2.0.0', pins: ['2.0.0', '2.0.0', '1.0.0'], linux: '2.0.0', win32: '2.0.0' })
  })

  test('refuses bad versions and an inconsistent state', () => {
    const bad = napiZig(['version', 'bigger'], dir)
    assert.equal(bad.status, 1)
    assert.match(bad.stderr, /'bigger' is neither a version/)
    const same = napiZig(['version', '1.2.3'], dir)
    assert.equal(same.status, 1)
    assert.match(same.stderr, /already 1\.2\.3/)

    // A platform package left behind: bumping would hide it.
    write('npm/win32-x64/package.json', platformText('win32-x64', '1.2.0'))
    const behind = napiZig(['version', 'patch'], dir)
    assert.equal(behind.status, 1)
    assert.match(behind.stderr, /not in sync with package\.json \(1\.2\.3\):\n {2}- npm\/win32-x64 is at 1\.2\.0\nRun "napi-zig version" without an argument/)
    assert.equal(versions().main, '1.2.3', 'nothing was written')
    const forced = napiZig(['version', 'patch', '--force'], dir)
    assert.equal(forced.status, 0, forced.output)
    assert.equal(versions().win32, '1.2.4')

    // A directory under npm/ that is not one of ours.
    write('npm/win32-x64/package.json', platformText('win32-x64', '1.2.4').replace('@acme/demo-win32-x64', 'someone-else'))
    const foreign = napiZig(['version'], dir)
    assert.equal(foreign.status, 1)
    assert.match(foreign.stderr, /npm\/win32-x64: the package is named someone-else, expected @acme\/demo-win32-x64/)
    write('npm/win32-x64/package.json', platformText('win32-x64', '1.2.4'))
    write('npm/plan9-x64/package.json', platformText('plan9-x64', '1.2.4'))
    const unknown = napiZig(['version'], dir)
    assert.equal(unknown.status, 1)
    assert.match(unknown.stderr, /npm\/plan9-x64: plan9-x64 is not a napi-zig target/)

    write('package.json', mainText('one'))
    const invalid = napiZig(['version'], dir)
    assert.equal(invalid.status, 1)
    assert.match(invalid.stderr, /package\.json has an invalid version "one"/)
  })

  test('warns about stale packages and missing pins, and syncs them', () => {
    write('npm/freebsd-x64/package.json', platformText('freebsd-x64', '1.0.0'))
    const result = napiZig(['version'], dir)
    assert.equal(result.status, 0, result.output)
    assert.match(result.stderr, /npm\/freebsd-x64 is not in "napi\.targets"/)
    assert.match(result.stderr, /does not list @acme\/demo-freebsd-x64 in optionalDependencies/)
    assert.equal(JSON.parse(read('npm/freebsd-x64/package.json')).version, '1.2.3')
  })

  test('refuses to bump over uncommitted changes', { skip: !hasGit && 'git not found' }, () => {
    const git = (...args) => {
      const result = spawnSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@example.test', '-c', 'commit.gpgsign=false', ...args], { cwd: dir, encoding: 'utf8' })
      assert.equal(result.status, 0, result.stderr)
    }
    git('init', '-q')
    git('add', '.')
    git('commit', '-q', '-m', 'init')
    write('untracked.txt', 'untracked files do not count, as for npm version')
    assert.equal(napiZig(['version', 'patch', '--dry-run'], dir).status, 0)

    write('package.json', mainText().replace('"files"', '"description": "edited",\n    "files"'))
    const dirty = napiZig(['version', 'patch'], dir)
    assert.equal(dirty.status, 1)
    assert.match(dirty.stderr, /uncommitted changes:\n +M package\.json\nCommit or stash them first, or pass --force/)
    assert.equal(versions().main, '1.2.3')
    // Syncing never asks: npm version has just changed package.json when it runs the script.
    assert.equal(napiZig(['version'], dir).status, 0)
    assert.equal(napiZig(['version', 'patch', '--force'], dir).status, 0)
    assert.equal(versions().main, '1.2.4')
  })

  test('publish refuses packages out of sync and says how to fix them', () => {
    write('npm/win32-x64/package.json', platformText('win32-x64', '1.2.0'))
    write('package.json', mainText('1.2.3', '1.2.2'))
    const result = napiZig(['publish', '--dry-run'], dir, { NAPI_ZIG_NPM: join(dir, 'no-npm-needed') })
    assert.equal(result.status, 1)
    assert.match(result.stderr, /npm\/win32-x64: version 1\.2\.0 does not match 1\.2\.3 \(run "napi-zig version" to sync it\)/)
    assert.match(result.stderr, /optionalDependencies\["@acme\/demo-linux-x64-gnu"\] should be "1\.2\.3" \(run "napi-zig version" to sync it\)/)
  })

  test('as npm\'s "version" script it only syncs', () => {
    const inScript = napiZig(['version', 'patch'], dir, { npm_lifecycle_event: 'version' })
    assert.equal(inScript.status, 1)
    assert.match(inScript.stderr, /running as npm's "version" script, where "npm version" decides the version/)
  })

  test('npm version runs it and the packages follow', { skip: !hasNpm && 'npm not found', timeout: 120_000 }, () => {
    const pkg = JSON.parse(read('package.json'))
    pkg.scripts = { version: `node ${JSON.stringify(cli.split('\\').join('/'))} version` }
    write('package.json', JSON.stringify(pkg, null, 2) + '\n')
    const npm = spawnSync(process.platform === 'win32' ? 'npm.cmd' : 'npm', ['version', 'minor', '--no-git-tag-version'], {
      cwd: dir,
      encoding: 'utf8',
      shell: process.platform === 'win32',
    })
    assert.equal(npm.status, 0, `${npm.stdout}${npm.stderr}`)
    assert.match(npm.stdout, /synced to 1\.3\.0/)
    assert.deepEqual(versions(), { main: '1.3.0', pins: ['1.3.0', '1.3.0', '1.0.0'], linux: '1.3.0', win32: '1.3.0' })
    assert.ok(!existsSync(join(dir, 'package-lock.json')) || JSON.parse(read('package-lock.json')).version === '1.3.0')
  })
})
