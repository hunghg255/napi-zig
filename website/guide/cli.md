# Cross-compiling & the CLI

Zig ships the libc headers and linkers for every target it supports, and
napi-zig declares the Node-API ABI in Zig, so **one machine builds every
platform** - no cross toolchains, no Docker, no macOS runner to build Mac
binaries.

## `zig build`

`addAddon` uses the standard `-Dtarget` and `-Doptimize` options:

```sh
zig build -Dtarget=aarch64-macos -Doptimize=fast
zig build -Dtarget=x86_64-windows-gnu -Doptimize=fast
zig build -Dtarget=x86_64-linux-musl -Doptimize=small
zig build -Dtarget=x86_64-linux-gnu.2.28 -Doptimize=fast   # pin the minimum glibc
```

Supported targets: `x86_64` and `aarch64` on `linux-gnu`, `linux-musl`,
`macos` and `windows-gnu`; `arm-linux-gnueabihf`; `x86-windows-gnu`; and
`wasm32-wasi` (single-threaded, or threaded with
`-Dcpu=baseline+atomics+bulk_memory`). The `.d.ts` is generated for the
target, so cross-compiled builds get correct declarations too.

### `addAddon` options

| Option | Default | |
| --- | --- | --- |
| `name` | - | output is `<name>.node` (or `.wasm`) |
| `root_source_file`, `target`, `optimize` | - | as for any Zig artifact |
| `napi` | - | `b.dependency("napi", .{})` |
| `imports` | none | extra modules importable from the addon |
| `dts` | `"index.d.ts"` | file name of the declarations; `null` disables them |
| `napi_version` | `8` | Node-API version the addon declares (10 for zero-copy external strings) |
| `host_binding` | `.import` | `.dynamic`: find Node-API at load time ([Electron](/guide/electron)) |
| `link_libc` | true, except on WebAssembly and on Windows | on Windows, from 1.23, libc is linked when something the addon links needs it (before, never) |
| `wasm_initial_memory`, `wasm_max_memory` | 32 MiB, 1 GiB | threaded wasm only |
| `strip` | true in fast and small modes | |

`addAddon` returns an `*Addon` with `lib`, `module`, `napi_module`,
`node_file`, `dts_file`; `install(b)` installs both files into the prefix,
`installTo(b, step, dir)` somewhere else. Link a C library the usual way
through `addon.lib` / `addon.module`: from 1.23 the `.d.ts` is generated
from `addon.module` itself, so a `b.addTranslateC(...)` import, include
paths, macros and C sources added there count for it too.
`addon.addCpuVariant(b, options)` (1.23, experimental) links a file built
for another CPU: [runtime CPU dispatch](/guide/toolchain#runtime-cpu-dispatch-1-23-experimental).

## The CLI

`@hunghg255/napi-zig-cli` drives `zig build` for npm projects. It has no
dependencies; projects made with `napi-zig new` list it as a dev
dependency, so `npx napi-zig ...` uses that version.

```
napi-zig new <name> [--wasm [--threads]] [--targets <list>] [--no-ci] [--package-manager <pm>] [--napi-path <dir>] [--napi-url <url>]
napi-zig build [--target <id>]... [--all] [--debug] [--optimize <m>] [--glibc <ver>] [--dynamic-host] [-- <zig build args>]
napi-zig build --watch [--target <id>]... [--debug] [--run <cmd>]
napi-zig artifacts [--target <id>]... [--out-dir <dir>] [--clean]
napi-zig publish [--dry-run] [--tag <tag>] [--otp <code>] [--provenance] [--access <a>]
napi-zig version [<newversion> | major | minor | patch | premajor | preminor | prepatch | prerelease] [--preid <id>] [--dry-run] [--force]
napi-zig doctor [--json]
napi-zig targets
```

| Command | What it does |
| --- | --- |
| `new` | scaffolds a project: `src/lib.zig`, `build.zig`, the `index.js` loader, `browser.mjs`, tests, a GitHub Actions workflow; options (1.19, experimental) pick the targets, add WebAssembly with a browser demo, drop the workflow or use pnpm, yarn or bun - see [Starting a project](#starting-a-project) |
| `build` | runs `zig build` and writes `<name>.<target>.node` (+ `index.d.ts`) next to `package.json`; defaults to the host platform, optimized (`fast`); with `--watch` it keeps rebuilding on changes - see [Rebuilding on changes](#rebuilding-on-changes) |
| `artifacts` | creates `npm/<target>/` packages (with `os`, `cpu`, `libc`) and lists them in `optionalDependencies`; takes the binaries from `--out-dir` if `build` wrote them there; reports packages of targets no longer in `napi.targets`, and `--clean` removes them |
| `publish` | verifies the packages, then `npm publish`es each platform package and finally the main one; `--dry-run` uploads nothing. A package whose version is already on the registry (`npm view`) is skipped, so after a partial failure - a network error, a rate limit - running it again publishes the rest; the main package goes out only once every platform package is there |
| `version` | gives the main package and every `npm/<target>/` package one version and pins it in `optionalDependencies` (1.17; stable from 1.19): without an argument it syncs them to `package.json` (the form for npm's `version` script), with one it bumps them all - see [Releasing](#releasing) |
| `doctor` | checks the toolchain and the project (1.17; stable from 1.19) - see [Checking the setup](#checking-the-setup) |
| `targets` | lists the target ids |

Configuration lives in `package.json`:

```json
{
  "napi": {
    "name": "my-addon",
    "targets": ["linux-x64-gnu", "linux-arm64-gnu", "darwin-arm64", "win32-x64"]
  }
}
```

### Starting a project

`napi-zig new my-addon` starts from the eight usual native targets, npm
and a GitHub Actions workflow. Options (1.19, experimental) start
elsewhere; without them nothing changes:

```sh
npx @hunghg255/napi-zig-cli new my-addon --wasm                # + wasm32-wasi and a browser demo
npx @hunghg255/napi-zig-cli new my-addon --wasm --threads      # + wasm32-wasi-threads too
npx @hunghg255/napi-zig-cli new my-addon --targets linux-x64-gnu,darwin-arm64,win32-x64
npx @hunghg255/napi-zig-cli new my-addon --package-manager pnpm --no-ci
```

| Option | What it changes |
| --- | --- |
| `--targets <list>` | the initial `napi.targets` (comma-separated, checked against `napi-zig targets`); the workflow tests on the runners that can run them - Linux x64/arm64, macOS (darwin-x64 under Rosetta 2), Windows x64, and every OS when there is a wasm target - and has no test job when none can |
| `--wasm` | adds `wasm32-wasi` (with `--threads`, also `wasm32-wasi-threads`; a wasm id in `--targets` does the same): emnapi as devDependencies, `build:wasm` and `demo` scripts, the `<package>/<target>/load` (...) exports, `test/wasm.test.mjs`, a browser demo in `demo/`, and a workflow that tests the wasm build on every OS |
| `--no-ci` | no `.github/workflows/ci.yml` |
| `--package-manager <pm>` | `npm` (default), `pnpm`, `yarn` or `bun`: the next steps printed and the workflow's setup, install, `napi-zig` and test commands; yarn also gets a `.yarnrc.yml` with `nodeLinker: node-modules` |

With `--wasm`:

```sh
npm install
npm run build:wasm     # napi-zig build --target wasm32-wasi
npm test               # test/wasm.test.mjs too: the Node.js loader and the browser loader
npm run demo           # http://localhost:5173/demo/
```

The demo page imports the addon as an app would -
`import { load } from 'my-addon/wasm32-wasi/load'` - and `demo/serve.mjs`,
a small server with no dependencies, resolves that to the local build and
emnapi to `node_modules`, as a bundler's dev server would, with the
cross-origin isolation headers the threaded build needs. With only
`wasm32-wasi-threads` the demo runs the addon in a module worker. In an
app, a bundler does the same from the published packages: see
[WebAssembly](/guide/webassembly).

### Targets

| Target id | Zig target | Notes |
| --- | --- | --- |
| `linux-x64-gnu`, `linux-arm64-gnu` | `x86_64` / `aarch64-linux-gnu` | glibc >= 2.28 (change with `--glibc`) |
| `linux-x64-musl`, `linux-arm64-musl` | `x86_64` / `aarch64-linux-musl` | Alpine |
| `darwin-x64`, `darwin-arm64` | `x86_64` / `aarch64-macos` | |
| `darwin-universal` | both of the above | merged into one fat Mach-O file (no `lipo` needed, any host) |
| `win32-x64`, `win32-arm64` | `x86_64` / `aarch64-windows-gnu` | |
| `linux-arm-gnueabihf` | `arm-linux-gnueabihf` | 32-bit ARM with hardware float (Raspberry Pi OS 32-bit, Node.js `linux-armv7l`); glibc >= 2.28 |
| `linux-riscv64-gnu` | `riscv64-linux-gnu` | glibc >= 2.28; Node.js from distributions or unofficial builds |
| `win32-ia32` | `x86-windows-gnu` | 32-bit Windows: Node.js 22 and older |
| `freebsd-x64` | `x86_64-freebsd` | |
| `android-arm64` | `aarch64-linux-android.24` | Termux's Node.js; needs the Android NDK (below) |
| `wasm32-wasi` | `wasm32-wasi` | any platform, through emnapi ([WebAssembly](/guide/webassembly)) |
| `wasm32-wasi-threads` | `wasm32-wasi` + atomics | as above, with threads |

### The package layout

```
my-addon/                      the main package
├── index.js                   picks the binary: local build, then my-addon-<target>, then wasm
├── index.d.ts
├── index.mjs                  import { sum } from 'my-addon': index.js's exports by name (1.18)
├── index.d.mts
├── browser.mjs
└── npm/
    ├── linux-x64-gnu/         package my-addon-linux-x64-gnu: my-addon.linux-x64-gnu.node
    ├── darwin-arm64/          package my-addon-darwin-arm64
    └── ...
```

Each platform package declares `os` / `cpu` (and `libc` on Linux), so npm
installs only the matching one from `optionalDependencies`.

### Rebuilding on changes

`napi-zig build --watch` (1.18, stable from 1.22) is the development loop: it
rebuilds whenever a file the build reads changes, and `--run` reruns a
command after each build.

```sh
napi-zig build --watch --debug --run "node --test"   # npm run dev in new projects
```

```
napi-zig: [10:42:07] building linux-x64-gnu
napi-zig: [10:42:10] build ok: linux-x64-gnu (2.8s), wrote my-addon.linux-x64-gnu.node
napi-zig: [10:42:10] running node --test
...
napi-zig: [10:42:15] build failed: linux-x64-gnu (0.1s): src/lib.zig:6:18: error: expected ';' after statement
```

- It runs `zig build --watch`, so Zig watches exactly what its build graph
  reads (your sources, `build.zig`, the napi package, `@embedFile`d files)
  and keeps its cache warm. After each successful build the CLI writes the
  same files as `napi-zig build`; Zig's errors are shown above a failure
  line, the last good binary stays, and the loop goes on. Ctrl+C stops it.
- The host platform by default (Zig's `native` target), or each `--target`
  (wasm targets too), each with a `zig build --watch` of its own; not
  `--all` or `darwin-universal`.
- `--run <cmd>` runs after each build that changed the outputs. A run
  still going is stopped first, with the processes it started, so the
  addon is never replaced under a process that has it loaded.
- Where Zig's watcher cannot run (Linux before 5.17, say), the CLI watches
  the project's own `*.zig`, `*.zon` and C files with `fs.watch` and runs
  a plain `zig build` per change (`NAPI_ZIG_WATCH=node` forces this).
- Zig's watcher can miss a change (on macOS it does not listen while a
  build runs, nor for a moment after one ends). The CLI watches the same
  project files itself (1.20): when Zig has not rebuilt 1.5 s after one of
  them changed, it says so and restarts `zig build --watch`, which builds
  the files as they are. A change Zig saw never causes a restart; one to a
  file the build does not read (a `.zig` file no step uses) costs a restart
  and a build with nothing to do.
- Stopped by Ctrl+C or SIGTERM (Ctrl+Break on Windows), or, when started
  from Node.js with an IPC channel (`child_process.fork`), by the parent
  disconnecting it - the way to stop it from a script on Windows.
- CI runs it on Linux, macOS and Windows.

### Checking the setup

`napi-zig doctor` prints what building and publishing need, as a
checklist - `✓` fine, `!` a warning, `✗` an error, `i` a note - with a
hint under each problem:

```
Toolchain
  ✓ Node.js 22.12.0
  ✗ Zig 0.16.0: the napi package needs Zig 0.17.x
      install Zig 0.17.x from https://ziglang.org/download/
  ✓ npm 10.9.0

Project (/home/me/my-addon)
  ✓ package.json: my-addon@0.1.0
  ✓ addon name "my-addon": binaries my-addon.<target>.node
  ✓ 8 targets: linux-x64-gnu, linux-arm64-gnu, ...

Zig build
  ✓ build.zig
  ✓ napi dependency: git+https://github.com/hunghg255/napi-zig#v1.17.0
  ...
```

| Section | Checks |
| --- | --- |
| Toolchain | Zig on `PATH` (or `NAPI_ZIG_ZIG`) against the `minimum_zig_version` of the napi package the project uses (from its `.path`, the project's `zig-pkg/` or Zig's cache; else the CLI's own, 0.17.x) - same minor version, since every 0.x Zig release breaks the build API; Node.js 18.17 or later; npm |
| Project | `name`, a valid `version`, the `napi` section, the addon name against `addAddon`'s `.name` in `build.zig`, `napi.targets` known and unique, `main` |
| Zig build | `build.zig`; the `napi` dependency in `build.zig.zon` (a `.url` needs its `.hash`, a `.path` must lead to the package); the napi Zig package and the CLI from the same release |
| Platform packages | `npm/<target>/` names and versions, `optionalDependencies` pins (fix: `napi-zig version`), packages of targets no longer listed, targets not packaged yet |
| Targets | the Android NDK for `android-arm64`; a note on the macOS SDK for `darwin-*` built elsewhere (an addon that links only libSystem needs none); the emnapi packages wasm targets need to run locally |

The exit code is 1 when there is an error, so CI can run it before
publishing. `--json` prints the report for tools:
`{ ok, errors, warnings, dir, checks: [{ section, status, message, hint? }] }`.
Both are stable from 1.19; which checks run and their wording may still
change in a minor release.

### Releasing

`publish` refuses to start unless the main package, every `npm/<target>/`
package and the `optionalDependencies` pins carry the same version.
`napi-zig version` keeps them together, editing only the version strings
(indentation and layout stay). Let `npm version` drive it, as napi-rs
projects do with `napi version`: projects made with `napi-zig new` have

```json
"scripts": {
  "version": "napi-zig version"
}
```

and a release is

```sh
npm version patch            # minor, major, prerelease --preid beta, or 1.4.0
git push --follow-tags       # CI publishes v* tags
```

`npm version` checks that the git working tree is clean, bumps
`package.json`, runs the `version` script - `napi-zig version` without an
argument syncs the platform packages to the new version - and commits and
tags. npm stages `package.json` and `package-lock.json` itself; if you
commit `npm/` (new projects ignore it, CI recreates it with `artifacts`),
make the script `napi-zig version && git add npm`.

Without `npm version` (pnpm, yarn), `napi-zig version patch` (or `minor`,
`major`, `premajor`, `preminor`, `prepatch`, `prerelease --preid <id>`, or a
version) bumps everything, `package-lock.json`'s version included, without
committing or tagging. It refuses when the packages are out of sync to begin
with (sync them first with `napi-zig version`) or tracked files have
uncommitted changes; `--force` skips both checks, `--dry-run` writes
nothing.

### Environment variables

- `NAPI_ZIG_ZIG`: the `zig` executable to use (default: `zig` on `PATH`).
- `NAPI_ZIG_NPM`: the `npm` executable `publish` uses.
- `NAPI_ZIG_WATCH=node`: `build --watch` watches the project's files with
  `fs.watch` instead of running `zig build --watch`.
- `ANDROID_NDK_HOME` (or `ANDROID_NDK_ROOT`, `ANDROID_NDK_LATEST_HOME`,
  `ANDROID_NDK`): the Android NDK for `android-arm64`. Zig ships no
  Android libc, so the build points `zig build --libc` at the NDK's
  sysroot (API level 24). GitHub's Ubuntu runners have an NDK and set
  `ANDROID_NDK_LATEST_HOME`.

## CI

The workflow `napi-zig new` generates (`.github/workflows/ci.yml`) is a
good default:

1. **build**: one `ubuntu-latest` job runs `npx napi-zig build --all` and
   uploads every binary and `index.d.ts`;
2. **test**: the binaries are tested on Linux (x64 and arm64), macOS and
   Windows, with Node.js 22 and 24 (from 1.21; 20 reached its end of life
   in April 2026); the `darwin-x64` binary (built,
   like every other, on the Linux runner) runs under an x64 Node.js on an
   Apple silicon runner, through Rosetta 2 - GitHub is retiring its Intel
   macOS runners;
3. **publish** (on a `v*` tag): `napi-zig artifacts` and
   `napi-zig publish --provenance`, with npm trusted publishing (1.21; see
   below). npm only accepts trusted publishing and the provenance of a
   package whose `"repository"` is the repository it is published from:
   from 1.20 the job names its own repository in package.json when that
   has none.

From 1.21 the publish job needs no token. It runs on Node.js 24, whose npm
(11.5.1 or later) exchanges the job's OIDC token (`id-token: write`) for a
short-lived publish token, separately for each package `napi-zig publish`
publishes - the platform packages and the main one. For that, each of
them must trust the workflow on npmjs.com: in the package's settings,
Trusted Publisher, GitHub Actions, with your user or organization, the
repository, the workflow filename `ci.yml`, and "npm publish" among the
allowed actions; or, with npm 11.15 or later:

```sh
for pkg in my-addon my-addon-linux-x64-gnu my-addon-darwin-arm64 ...; do
  npm trust github "$pkg" --repo <owner>/<repo> --file ci.yml --allow-publish --yes
done
```

A package must exist on npm before it can trust a workflow, so the first
version of each one - and of each platform package a new target adds
later - is published another way: best `npx napi-zig publish` from your
machine (signed in to npm, with two-factor authentication), or from CI
with a granular access token that can publish in the `NPM_TOKEN` secret
(such a token must be set to bypass two-factor authentication, which npm
restricts for direct publishing). The job keeps passing that secret as
`NODE_AUTH_TOKEN`; npm uses trusted
publishing for every package that trusts the workflow and the token for
any other, so the two can be mixed while you migrate, and the secret can be
deleted once every package trusts the workflow. (npm drops a trusted
publisher that has not published within 2 days of being added: add them
shortly before the tag.) With trusted publishing,
npm makes the provenance statement even without `--provenance`, from a
public repository; npm makes none for a private repository, where
`--provenance` fails - remove it there.

From 1.20 this repository's CI runs the generated workflow for real -
the default and each `new` option, on every OS it tests on - so what it
generates is known to work on GitHub Actions.

From 1.19 the test matrix follows `napi.targets` (`--targets`): only the
runners that can run a listed binary, every OS when a wasm target can
stand in, and no test job when no runner can. A project made with
`--wasm` also installs emnapi in the test job, so `test/wasm.test.mjs`
runs everywhere; one made with `--package-manager` sets up and uses pnpm,
Yarn or Bun in every job (`napi-zig publish` still runs `npm publish`).
From 1.21 Yarn comes through Corepack installed from npm in each job
(`npm install --global --force corepack@latest`), as Node.js 25 and later no
longer bundle Corepack, and the workflow uses the current major versions
of the actions (`actions/checkout@v7`, `actions/setup-node@v7`,
`actions/upload-artifact@v7`, `actions/download-artifact@v8`,
`pnpm/action-setup@v6`).
`--no-ci` leaves the workflow out.
