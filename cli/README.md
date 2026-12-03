# @hunghg255/napi-zig-cli

Command line companion for [napi-zig](..): scaffold, build and package
Node.js addons written in Zig. No dependencies; it drives `zig build`.

```
napi-zig new <name> [--napi-path <dir>]   scaffold a project (with a CI workflow)
    [--wasm [--threads]] [--targets <list>] [--no-ci] [--package-manager <pm>]
                                          (1.19, experimental) starting points: see below
napi-zig build [--target <id>]... [--all] build <name>.<target>.node + index.d.ts (+ index.mjs)
napi-zig build --watch [--run <cmd>]      rebuild on every change (experimental)
napi-zig artifacts [--out-dir <dir>] [--clean]  create npm/<target>/ packages
napi-zig publish [--dry-run]              npm publish the platform packages, then the main one
                                          (skips what is already on the registry: run it again
                                          after a partial failure)
napi-zig version [<newversion> | patch | minor | major | prerelease ...]
                                          one version for the main and the npm/<target>/ packages
napi-zig doctor [--json]                  check Zig, Node.js, the project and its packages
napi-zig targets                          list supported targets
```

`build` cross-compiles out of the box - Zig ships the libc headers and
linkers for every target, so `napi-zig build --all` on one machine produces
the binaries for Linux (glibc and musl; x64, arm64, 32-bit ARM, riscv64),
macOS (also as one universal file), Windows (x64, arm64, 32-bit x86),
FreeBSD and Android, plus WebAssembly (`wasm32-wasi`,
`wasm32-wasi-threads`). `napi-zig targets` lists the ids. Zig ships no
Android libc: `android-arm64` takes Bionic (API 24) from the Android NDK
named by `ANDROID_NDK_HOME` (or `ANDROID_NDK_ROOT`,
`ANDROID_NDK_LATEST_HOME`, as on GitHub's Ubuntu runners), through a
`zig build --libc` file. `win32-ia32` is for Node.js 22 and older, the last
with official 32-bit Windows builds; the generated `index.js` looks for
`linux-arm-gnueabihf` on 32-bit ARM. The riscv64, FreeBSD and Android
targets are cross-compiled in CI but not run there.
With `--target` or `--all` each binary is built for an explicit, portable
triple - baseline CPU, glibc 2.28 for `*-gnu` - the host platform's too, so
what you publish runs on other machines. A plain `napi-zig build` (no
target) is for local development: Zig's `native` target, tuned to the
build machine's CPU and libc (`--portable` makes it portable as well).

Project configuration lives in `package.json`:

```json
{
  "napi": {
    "name": "my-addon",
    "targets": ["linux-x64-gnu", "linux-arm64-gnu", "darwin-arm64", "win32-x64"]
  }
}
```

`artifacts` writes one package per target under `npm/<target>/`, listed as
`optionalDependencies` of the main package, and the generated `index.js`
loads the one that fits the machine. It takes the binaries from where
`build` put them: next to `package.json`, or the `--out-dir` given to both.
A package under `npm/` for a target no longer in `napi.targets` is
reported (and `publish` refuses it); `artifacts --clean` removes it and its
`optionalDependencies` entry. The WebAssembly targets are packaged
too: `npm/wasm32-wasi/` holds `<name>.wasm32-wasi.wasm` and the loader
`<name>.wasm32-wasi.cjs` (its `main`), depends on `@emnapi/core` and
`@emnapi/runtime`, and installs on every platform; `wasm32-wasi-threads`
adds a worker script and `@emnapi/wasi-threads`. `index.js` tries the native
binary for the platform first, then `wasm32-wasi-threads`, then
`wasm32-wasi`. The threaded loader reads the shared memory's bounds
(`wasm_initial_memory` / `wasm_max_memory` in `build.zig`) from the module
itself; `"napi": { "wasm": { "initialMemory": ..., "maxMemory": ... } }`
(bytes) still overrides them, but is no longer needed (1.7).

Browsers and bundlers (1.7; stable from 1.8): each wasm package also carries
`<name>.<target>.browser.mjs`, an ES module that fetches the `.wasm` with
`new URL('./<file>.wasm', import.meta.url)` (which webpack and Vite turn into
an asset), instantiates it on import and exports
`load(options)` for more instances (`wasm`, `wasi`, `context`; threaded also
`memory`, `worker` (1.15), `reuseWorker`, `onCreateWorker`). The package's `exports` map
sends Node.js, Bun and Deno (condition `node`) to the CommonJS loader (for
an import, from 1.18, through `<name>.<target>.node.mjs`, which exports the
addon's exports by name) and
browsers and bundlers (`browser`, `import`) to the ES module. A minimal
WASI (console, clocks, random bytes, no files) is built in; pass a full one
as `wasi` if the addon needs it. The threaded flavour starts each thread as
a module worker (`<name>.<target>.browser-worker.mjs`), needs
`SharedArrayBuffer` - serve the page with `Cross-Origin-Opener-Policy:
same-origin` and `Cross-Origin-Embedder-Policy: require-corp` - and should
be imported in a worker, as the page's main thread may not block. New
projects get a `browser.mjs` that re-exports a wasm package and an
`exports` map that keeps Node.js on `index.js` (through `index.mjs` for an
import, 1.18); from 1.8 `artifacts` points
it at `wasm32-wasi` if that is in `napi.targets`, else at
`wasm32-wasi-threads` (a line edited by hand is left alone). Tested in
Chromium, Firefox and WebKit, and (1.15) in apps built with Vite, webpack,
Rollup and esbuild - (1.16) and Parcel, which takes `load()` from
`<package>/<target>/load` (its dev server and classic workers cannot run
the browser entry's top-level await). Vite (with `worker: { format: 'es' }`) and webpack
take the browser entry as it is. esbuild and Rollup copy neither the
`.wasm` nor workers, so a wasm package also exports `./load` (`load()`
without an instance made on import, from `<name>.<target>.browser-load.mjs`),
`./wasm` (the module, for an asset loader) and, threaded, `./worker` (to
bundle as an entry point of its own): `load({ wasm, worker })` takes their
URLs. From 1.16 these come with TypeScript declarations: `<name>.<target>.d.mts`
(the addon's own, which `build` copies from the wasm build and `artifacts`
puts in the package) and one `.d.mts` per browser module - `load(options:
LoadOptions): Promise<Addon>`, the URL string of `./wasm`, and the browser
entry's default export (with a bundler's module resolution). From 1.17
every condition of every export has its declarations, for TypeScript's
`node16`, `nodenext` and `bundler` resolution, ES modules and CommonJS:
the wasm package's CommonJS loader gets `<name>.<target>.d.cts` (the
addon's declarations again), and the main package's `browser.mjs` gets
`browser.d.mts` (its default export and `load()`, and `index.js`'s
exports), which `new` writes and `artifacts` adds to older projects. From
1.18 named imports work in Node.js, Bun and Deno too (`import { sum } from
'my-addon'`; before, only the default export did, as Node.js cannot see the
names of `index.js`'s exports, which it sets at run time): an import there
gets `index.mjs`, which `build` and `artifacts` write from the names in the
build's `index.d.ts` (exporting each, and the addon as the default export),
with `index.d.mts` for TypeScript; each wasm package gets the same for its
loader (`<name>.<target>.node.mjs`). `artifacts` moves a 1.17 project's
`exports` to it while `index.js` and the `"."` export are still the
generated ones, and adds `typesVersions` for TypeScript's `node10`
resolution, which reads no `exports`. And since an
app installed with pnpm cannot import the wasm package (a dependency of the
main package, not its own), `artifacts` (1.16) writes re-exports of them into
the main package - `wasm/<target>/`, exported as `<package>/<target>`,
`<package>/<target>/load`, `/wasm` and `/worker` - adding the subpaths to
its `exports` map where missing and `wasm` to `files`. See "Bundlers" in
docs/API.md.

## Starting points

`napi-zig new <name>` scaffolds the source, `build.zig`, the loaders,
tests and a GitHub Actions workflow for the eight usual native targets.
Options (1.19, experimental) start from somewhere else; without them the
project is the same as before:

```sh
napi-zig new my-addon --wasm                       # + wasm32-wasi, a browser demo
napi-zig new my-addon --wasm --threads             # + wasm32-wasi and wasm32-wasi-threads
napi-zig new my-addon --targets linux-x64-gnu,darwin-arm64,win32-x64
napi-zig new my-addon --package-manager pnpm --no-ci
```

- `--targets <list>`: the initial `napi.targets`, comma-separated (or the
  flag repeated), checked against `napi-zig targets`. The workflow tests
  on the GitHub runners that can run them - Linux x64 and arm64, macOS
  (darwin-x64 under Rosetta 2), Windows x64; with a wasm target, every
  OS, through the wasm fallback where there is no native binary - and has
  no test job if none can (musl, FreeBSD, Android alone).
- `--wasm` adds `wasm32-wasi` to the targets, `--threads` (with it) also
  `wasm32-wasi-threads`; listing either in `--targets` does the same.
  The project then gets `@emnapi/core`, `@emnapi/runtime` and
  `@emnapi/wasi-threads` as devDependencies (to load the wasm build
  locally), the scripts `build:wasm` (`napi-zig build --target
  wasm32-wasi ...`) and `demo`, the main package's
  `<package>/<target>[/load|/wasm|/worker]` exports that `artifacts`
  would add, a `browser.mjs` naming the flavour it has, and:
  - `test/wasm.test.mjs`: the wasm build through its Node.js loader, and
    the single-threaded one through the loader browsers use (given the
    `.wasm`'s bytes); skipped until `build:wasm` has run. The workflow
    uploads the browser loaders with the binaries and installs emnapi in
    the test job, so this runs on every OS.
  - `demo/`: `index.html` and `main.mjs`, which imports `load()` from
    `<package>/wasm32-wasi/load` as an app would (with only the threaded
    flavour, in a module worker: `worker.mjs`), and `serve.mjs`, a
    dependency-free server (`npm run demo`, `http://localhost:5173/demo/`)
    that resolves the imports of packages to the local build and to
    `node_modules` as a bundler's dev server would, and makes the page
    cross-origin isolated, as threads need.
- `--no-ci`: no `.github/workflows/ci.yml`.
- `--package-manager npm|pnpm|yarn|bun` (default `npm`): the commands of
  the next steps `new` prints and of the workflow - setting up pnpm, Yarn
  (Corepack, installed from npm in each job from 1.21: Node.js 25 and
  later no longer bundle it) or Bun, installing (not frozen, so that the first push works
  before a lockfile is committed; make it strict once it is), and running
  `napi-zig` (`pnpm exec`, `yarn`, `bunx`) and the tests (`pnpm test`,
  `yarn test`, `bun run test`). With yarn, `.yarnrc.yml` sets
  `nodeLinker: node-modules`. Publishing still goes through `npm
  publish`.

The workflow (1.21) tests on Node.js 22 and 24 (20 reached its end of
life in April 2026), builds and publishes with Node.js 24, and uses the
current major versions of the actions (`actions/checkout@v7`,
`actions/setup-node@v7`, `actions/upload-artifact@v7`,
`actions/download-artifact@v8`, `pnpm/action-setup@v6`).

### Publishing from CI: trusted publishing

The workflow publishes a `v*` tag with npm trusted publishing (1.21):
the publish job has `id-token: write`, and Node.js 24's npm (11.5.1 or
later) exchanges the job's OIDC token for a short-lived token for each
package it publishes - `napi-zig publish` runs `npm publish` once per
package, the platform packages and then the main one, and each exchange is
for that package alone. So every package must trust the workflow on
npmjs.com: the main package and each `<name>-<target>` package (`ls npm/`
after `napi-zig artifacts`). In each package's settings: Trusted
Publisher, GitHub Actions, your user or organization, the repository, the
workflow filename `ci.yml`, and "npm publish" among the allowed actions.
With npm 11.15 or later, from the command line:

```sh
npm trust github <package> --repo <owner>/<repo> --file ci.yml --allow-publish
```

- A package must already exist on npm to trust a workflow: publish the
  first version of each package (and of a platform package that a new
  target adds later) another way - best `napi-zig publish` from your
  machine, signed in to npm with two-factor authentication. npm drops a
  trusted publisher that has not published within 2 days of being added.
- An `NPM_TOKEN` repository secret still works: the publish step passes it
  as `NODE_AUTH_TOKEN` (empty without the secret, so npm sends no token).
  npm uses trusted publishing for each package that trusts the workflow
  and the token for any other, so both can be used while migrating; delete
  the secret once every package trusts the workflow. To publish from CI, a
  granular access token must be set to bypass two-factor authentication,
  which npm restricts for direct publishing.
- In GitHub Actions with an OIDC token, `napi-zig publish` prints which
  npm will publish and how, and warns when that npm is older than 11.5.1.
- Trusted publishing needs the package's `"repository"` to be the GitHub
  repository it is published from, as provenance does; the job names it
  in package.json when that has none, and `napi-zig artifacts` copies it
  into the platform packages. With trusted publishing npm makes the
  provenance statement by itself from a public repository; the workflow
  still passes `--provenance` (so `publish` checks every package's
  `"repository"` before anything is uploaded, and a token publishes with
  provenance too). npm makes no provenance for a private repository, where
  `--provenance` fails: remove it there.

The CLI's tests generate each kind of project, build it with Zig, run its
tests and `napi-zig doctor`, and open the demo page in Chromium where
Playwright is installed. The repository's Generated CI workflow runs the
generated workflows on GitHub Actions; its publish job is a dry run, in
which npm asks a stand-in for an OIDC token for every package.

## Rebuilding on changes

`napi-zig build --watch` (1.18, experimental) keeps running and rebuilds
whenever something the build reads changes:

```sh
napi-zig build --watch --debug --run "node --test"
```

It runs `zig build --watch`, so Zig decides what to watch - exactly the
files its build graph reads: your sources, `build.zig`, the napi package,
`@embedFile`d files - and keeps its cache warm; a change to one function
rebuilds in a few seconds. After each successful build the CLI writes the
same files as `napi-zig build` (`<name>.<target>.node` and `index.d.ts`;
for a wasm target the `.wasm`, its loaders and declarations), and prints
one line per build:

```
napi-zig: [10:42:07] building linux-x64-gnu
napi-zig: [10:42:10] build ok: linux-x64-gnu (2.8s), wrote my-addon.linux-x64-gnu.node
napi-zig: [10:42:15] build failed: linux-x64-gnu (0.1s): src/lib.zig:6:18: error: expected ';' after statement
```

Zig's own error output comes above a failure line; the files of the last
good build stay, and the next change is built as usual. Ctrl+C stops it.

- It builds the host platform (Zig's `native` target, as `napi-zig build`
  does), or each `--target` given - one `zig build --watch` per target,
  wasm targets included. Not `--all`, nor `darwin-universal` (watch
  `darwin-x64` or `darwin-arm64`). `--debug`, `--optimize`, `--out-dir` and
  the arguments after `--` work as for `build`.
- `--run <cmd>` runs a shell command after each build that changed the
  outputs (and after the first), such as `--run "node --test"` or a server.
  A run still going is stopped first (with what it started: it runs in a
  process group of its own), so the addon is never replaced under a
  process that has it loaded.
- Where `zig build --watch` cannot run - a platform Zig has no watcher for,
  or one it cannot start, such as Linux before 5.17 (fanotify) - the CLI
  says so and watches the project's own files (`*.zig`, `*.zon`, C sources;
  not a napi package outside the project) with `fs.watch`, running a plain
  `zig build` after each change. `NAPI_ZIG_WATCH=node` picks that mode.
  When `build.zig` itself stops compiling, Zig cannot watch either: the CLI
  starts it again on the next change to the project's files.
- Zig's watcher can miss a change: on macOS it does not listen while a
  build runs, nor for a moment after one ends. So the CLI watches the
  project's own files (as above) in Zig's mode too (1.20), and when Zig has
  not started a build 1.5 s after one of them changed, it restarts
  `zig build --watch`, which builds the files as they are now (with a warm
  cache). A change Zig saw never leads to a restart.
- Ctrl+C or SIGTERM stops it (Ctrl+Break on Windows), and so does the
  parent disconnecting when it was started with an IPC channel
  (`child_process.fork`), which is how a script stops it on Windows.

New projects (1.18) have it as `npm run dev`:
`"dev": "napi-zig build --watch --debug --run \"node --test\""`.

The CLI's tests drive a real project through a change, a compile error and
its fix, in both modes and with a stand-in Zig whose watcher misses every
change, on Linux, macOS and Windows (not the stand-in there).

## Checking the setup

`napi-zig doctor` (1.17; stable from 1.19) prints a checklist of what building and publishing
need, with `✓` (fine), `!` (a warning), `✗` (an error) and `i` (a note),
and a hint under each problem:

- Zig on `PATH` (or `NAPI_ZIG_ZIG`) and its version against the
  `minimum_zig_version` of the napi package the project depends on - found
  at its `.path`, in the project's `zig-pkg/` or in Zig's global cache -
  or else the one this CLI's release needs (0.17.x: every 0.x minor
  release of Zig breaks the build API); Node.js (18.17 or later); npm;
- `package.json`: `name`, a valid `version`, the `napi` section, the addon
  name (does `build.zig` give it to `addAddon`?), known and unique
  `napi.targets`, `main`;
- `build.zig`, and the `napi` dependency in `build.zig.zon` (a `.url`
  needs its `.hash`; a `.path` must lead to the package); a warning when
  the napi Zig package and the CLI come from different releases;
- `npm/<target>/` and `optionalDependencies`: names, versions equal to the
  main package's (else: `napi-zig version`), packages of targets no longer
  listed, targets not packaged yet;
- per target: the Android NDK for `android-arm64`, a note on the macOS SDK
  when `darwin-*` targets are cross-compiled, and the emnapi packages the
  wasm targets need to run locally.

It exits with code 1 if there is an error (warnings do not count), so CI
can run it before a release. `--json` prints the report as
`{ ok, errors, warnings, dir, checks: [{ section, status, message, hint? }] }`
with `status` one of `ok`, `warning`, `error`, `info`. Outside a project only
the toolchain is checked. The exit code and the JSON fields are stable
(1.19); which checks run and their wording may change in a minor release.

## Versions and releases

The main package and every `npm/<target>/` package must carry the same
version, and `optionalDependencies` must pin the platform packages to it -
`publish` refuses to start otherwise. `napi-zig version` (1.17; stable from
1.19) keeps them together. It edits only the version strings, so the files keep their
indentation and layout.

- `napi-zig version` (no argument) syncs: it takes the version in
  `package.json` and writes it into each `npm/<target>/package.json` and the
  `optionalDependencies` pins.
- `napi-zig version <newversion>` or `major`, `minor`, `patch`, `premajor`,
  `preminor`, `prepatch`, `prerelease` (with `--preid <id>`, as
  `npm version` takes them) bumps all of them, and `package-lock.json`'s own
  version. It does not commit or tag. It refuses when the packages are not
  in sync to begin with (run it without an argument first) or the git
  working tree has uncommitted changes to tracked files; `--force` skips
  both checks.
- `--dry-run` shows what would change.

The recommended flow goes through `npm version`, which checks the working
tree, bumps `package.json`, runs the `version` script, then commits and
tags - the way napi-rs projects use `napi version`. Projects made with
`napi-zig new` (1.17) have the script:

```json
"scripts": {
  "version": "napi-zig version"
}
```

```sh
npm version patch            # or minor, major, prerelease --preid beta, 1.4.0
git push --follow-tags       # the generated CI workflow publishes v* tags
```

npm adds `package.json` (and `package-lock.json`) to the release commit
itself. If you commit `npm/` (new projects ignore it: CI recreates it with
`napi-zig artifacts`), stage it too: `"version": "napi-zig version && git
add npm"`. As the `version` script, `napi-zig version` only syncs - given a
version there it stops, since `npm version` has decided it already. With
pnpm or yarn, which do not run a `version` script the same way, bump with
`napi-zig version patch` and commit and tag yourself.

The `zig` executable is taken from `PATH` (override with `NAPI_ZIG_ZIG`).
