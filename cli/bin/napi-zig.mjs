#!/usr/bin/env node
import { parseArgs } from 'node:util'
import { readFileSync } from 'node:fs'
import { build } from '../lib/build.mjs'
import { watch } from '../lib/watch.mjs'
import { artifacts } from '../lib/artifacts.mjs'
import { newProject } from '../lib/new.mjs'
import { publish } from '../lib/publish.mjs'
import { version } from '../lib/version.mjs'
import { doctor } from '../lib/doctor.mjs'
import { TARGETS, hostTargetId } from '../lib/targets.mjs'

const HELP = `napi-zig - build Node.js addons written in Zig

Usage:
  napi-zig new <name> [--wasm [--threads]] [--targets <list>] [--no-ci]
               [--package-manager <pm>] [--napi-path <dir>] [--napi-url <url>]
      Scaffold a new addon project in ./<name> (source, build files, loader,
      tests and GitHub Actions workflow).
        --targets <list>  the initial "napi.targets", comma-separated (see
                          "targets"; default: Linux x64/arm64 glibc and musl,
                          macOS x64/arm64, Windows x64/arm64)
        --wasm            add wasm32-wasi: emnapi as devDependencies, a
                          build:wasm script, test/wasm.test.mjs and a browser
                          demo (demo/, "npm run demo"); CI tests the wasm
                          build on every OS. Also with wasm ids in --targets
        --threads         with --wasm: add wasm32-wasi-threads as well
        --no-ci           no GitHub Actions workflow
        --package-manager <pm>
                          npm (default), pnpm, yarn or bun: the commands of
                          the workflow and of the next steps printed
        --napi-path <dir> depend on a local napi-zig checkout
        --napi-url <url>  the napi-zig package to fetch (default: this release)

  napi-zig build [--target <id>]... [--all] [--debug] [--out-dir <dir>] [--watch [--run <cmd>]] [-- <zig build args>]
      Run zig build and write <name>.<target>.node (+ index.d.ts) next to
      package.json. Defaults to the host platform, optimized, for the host's
      own CPU and libc (local development). With --target or --all every
      target, the host's included, gets an explicit portable triple
      (baseline CPU, glibc 2.28 for *-gnu): use those for releases.
        --target <id>   build for a platform (repeatable); see "targets"
        --all           build every target listed in package.json "napi.targets"
        --debug         same as --optimize debug
        --optimize <m>  debug | safe | fast (default) | small
        --portable      a portable build of the host platform without --target
        --glibc <ver>   minimum glibc for *-gnu targets (default 2.28)
        --dynamic-host  resolve Node-API at load time (Electron, renamed hosts)
      The target darwin-universal merges darwin-x64 and darwin-arm64 into one
      file. wasm32-wasi and wasm32-wasi-threads write <name>.<target>.wasm
      plus the <name>.<target>.cjs that loads it through emnapi.
        --watch         (experimental) keep running and rebuild on changes,
                        through zig build --watch: it watches exactly the
                        files the build reads. Host platform by default, or
                        each --target (not --all or darwin-universal).
                        Prints a line per build (ok, or failed with the
                        first error) and keeps going after failures;
                        Ctrl+C stops it.
        --run <cmd>     with --watch: run a shell command after each build
                        that changed the outputs, e.g. --run "node --test";
                        a run still going is stopped first.

  napi-zig artifacts [--target <id>]... [--out-dir <dir>] [--clean]
      Create npm/<target>/ packages for the built binaries and list them as
      optionalDependencies in package.json. A wasm target's package carries
      the .wasm and its loader and depends on emnapi; the generated index.js
      falls back to it where no native binary fits.
        --out-dir <dir> where the binaries are (as given to build --out-dir)
        --clean         remove npm/<target>/ packages of targets no longer in
                        "napi.targets" (without it they are only reported)

  napi-zig publish [--dry-run] [--tag <tag>] [--otp <code>] [--provenance] [--access <a>]
      Verify the npm/<target>/ packages, then "npm publish" each of them and
      finally the main package. A package whose version is already on the
      registry ("npm view") is skipped, so a publish that stopped halfway
      can be run again. --dry-run uploads nothing.

  napi-zig version [<newversion> | major | minor | patch | premajor | preminor | prepatch | prerelease]
                   [--preid <id>] [--dry-run] [--force]
      Give the main package and every npm/<target>/ package one version, and
      pin it in "optionalDependencies". Without an argument it syncs them to
      the version in package.json: use it as the "version" script, so that
      "npm version <type>" keeps the packages in step. With an argument it
      bumps them all itself (no commit or tag), refusing if they are out of
      sync or the git working tree has uncommitted changes (--force).
        --preid <id>    prerelease identifier (prerelease 1.2.3 --preid beta: 1.2.4-beta.0)
        --dry-run       show what would change, write nothing

  napi-zig doctor [--json]
      Check what building and publishing need: Zig (the version the napi
      package asks for), Node.js and npm, the "napi" section of package.json,
      build.zig and the napi dependency in build.zig.zon, the npm/<target>/
      packages and their versions, and what the targets need (the Android
      NDK, emnapi for wasm). Exits with code 1 if anything is wrong.
        --json          the report as JSON

  napi-zig targets
      List the supported targets.
`

function main() {
  const argv = process.argv.slice(2)
  const separator = argv.indexOf('--')
  const zigArgs = separator === -1 ? [] : argv.slice(separator + 1)
  const { values, positionals } = parseArgs({
    args: separator === -1 ? argv : argv.slice(0, separator),
    allowPositionals: true,
    options: {
      target: { type: 'string', multiple: true, short: 't' },
      all: { type: 'boolean' },
      debug: { type: 'boolean' },
      optimize: { type: 'string' },
      portable: { type: 'boolean' },
      glibc: { type: 'string' },
      'dynamic-host': { type: 'boolean' },
      watch: { type: 'boolean', short: 'w' },
      run: { type: 'string' },
      'dry-run': { type: 'boolean' },
      preid: { type: 'string' },
      force: { type: 'boolean' },
      json: { type: 'boolean' },
      tag: { type: 'string' },
      otp: { type: 'string' },
      access: { type: 'string' },
      provenance: { type: 'boolean' },
      'out-dir': { type: 'string' },
      clean: { type: 'boolean' },
      cwd: { type: 'string' },
      'napi-path': { type: 'string' },
      'napi-url': { type: 'string' },
      targets: { type: 'string', multiple: true },
      wasm: { type: 'boolean' },
      threads: { type: 'boolean' },
      // (parseArgs only knows --no-<flag> from Node.js 22.4.)
      'no-ci': { type: 'boolean' },
      'package-manager': { type: 'string' },
      help: { type: 'boolean', short: 'h' },
      version: { type: 'boolean', short: 'v' },
    },
  })

  const [command, ...rest] = positionals
  if (values.version) {
    const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))
    console.log(pkg.version)
    return
  }
  if (values.help || !command || command === 'help') {
    console.log(HELP)
    return
  }

  switch (command) {
    case 'new':
      if (values.target) throw new Error('new takes --targets <list> (the initial "napi.targets"), not --target')
      newProject({
        name: rest[0],
        cwd: values.cwd,
        napiPath: values['napi-path'],
        napiUrl: values['napi-url'],
        targets: values.targets,
        wasm: values.wasm,
        threads: values.threads,
        ci: !values['no-ci'],
        packageManager: values['package-manager'],
      })
      break
    case 'build': {
      if (values.run !== undefined && !values.watch) throw new Error('--run needs --watch')
      const options = {
        cwd: values.cwd,
        targets: values.target,
        all: values.all,
        optimize: values.optimize ?? (values.debug ? 'debug' : 'fast'),
        portable: values.portable,
        glibc: values.glibc,
        dynamicHost: values['dynamic-host'],
        outDir: values['out-dir'],
        zigArgs,
      }
      if (values.watch) watch({ ...options, run: values.run })
      else build(options)
      break
    }
    case 'artifacts':
      artifacts({ cwd: values.cwd, targets: values.target, outDir: values['out-dir'], clean: values.clean })
      break
    case 'publish':
      publish({
        cwd: values.cwd,
        dryRun: values['dry-run'],
        tag: values.tag,
        otp: values.otp,
        access: values.access,
        provenance: values.provenance,
      })
      break
    case 'version':
      if (rest.length > 1) throw new Error('usage: napi-zig version [<newversion> | major | minor | patch | ...]')
      version({ cwd: values.cwd, release: rest[0], preid: values.preid, dryRun: values['dry-run'], force: values.force })
      break
    case 'doctor':
      doctor({ cwd: values.cwd, json: values.json })
      break
    case 'targets':
      for (const target of TARGETS) {
        const how = target.merge ? `(${target.merge.join(' + ')})` : target.zig
        const notes = [target.id === hostTargetId() && 'host', target.wasm && 'any platform, through emnapi', target.note].filter(Boolean)
        console.log(`${target.id.padEnd(20)} ${how.padEnd(26)}${notes.length ? ` [${notes.join(', ')}]` : ''}`.trimEnd())
      }
      break
    default:
      throw new Error(`unknown command '${command}'. Run 'napi-zig help'.`)
  }
}

try {
  main()
} catch (err) {
  console.error(`napi-zig: error: ${err.message}`)
  process.exitCode = 1
}
