# Contributing to napi-zig

Thanks for taking the time to contribute. This page gets you from a clone to
a reviewed pull request; [ARCHITECTURE.md](ARCHITECTURE.md) explains how the
code is organised and why.

## Setup

| Tool | Version | Needed for |
| --- | --- | --- |
| [Zig](https://ziglang.org/download/) | **0.17.1** (0.17.x) | everything |
| [Node.js](https://nodejs.org) | 20, 22 or 24 (what CI runs; addons and the CLI support >= 18.17) | end-to-end tests, CLI |
| Python 3 | any recent | only to regenerate `src/sys/sys.zig` wrappers |
| Rust / cargo | optional | only for the napi-rs column of the benchmarks |

```sh
git clone https://github.com/hunghg255/napi-zig && cd napi-zig
npm install        # optional dev dependencies: TypeScript and the emnapi runtime
zig build test     # everything except the CLI tests
```

`npm install` is optional: without it the TypeScript check of the generated
declarations and the WebAssembly tests are skipped, not failed.

## Finding your way

```
src/sys        raw Node-API declarations (the `napi-sys` module), host lookup
src/core       Env, Value, config, naming
src/convert    Zig <-> JS conversion engine
src/types      Buffer, BigInt, Date, Record/Map, Function, Iterator
src/async      Async, Promise/Deferred, ThreadsafeFunction, spawnDetached, AsyncIterator, streams
src/binding    function wrapping, classes, module registration
src/typegen    .d.ts generation
build/         addon.zig = public addAddon API, dev.zig = this repo's build steps
examples/      one focused, standalone project per feature area, with its tests
tests/         Node.js / Bun / Deno runners, browser harness, TypeScript checker, compile-error fixtures
cli/           @hunghg255/napi-zig-cli
```

Every public name is re-exported in `src/napi.zig`; the right-hand side of
that line is the file to open. A layer may only import from layers listed
above it in this tree (see "Layers" in ARCHITECTURE.md).

## Running the tests

| Command | What it runs |
| --- | --- |
| `zig build test` | all of the rows below except the CLI |
| `zig build test-unit` | Zig unit tests (`test` blocks in `src/`), `tests/compile_errors/` (addons that must fail to compile with a specific message), `tests/build_errors/` (addons whose build must stop at a later step, such as the `.d.ts` writer, with a specific message), and `tests/pe_imports/` (addons cross-compiled for Windows must import nothing from `node.exe`) |
| `zig build test-node` | builds `examples/{basic,class,async,buffer}` and runs their `test/*.test.mjs`; off Windows also against a delay-loaded build (the code path Windows import binding takes) |
| `zig build test-node-dynamic` | the same examples built with dynamic host binding, plus `examples/electron` |
| `zig build test-wasm` | `examples/wasm` and `examples/wasm-threads` under emnapi, plus the suites of `basic`, `class`, `buffer` (built for `wasm32-wasi`) and `async` (built for threaded wasm) through the wasm loaders |
| `zig build test-browser` | both wasm examples - by hand, and through the browser entries the CLI generates for their packages - in every headless browser Playwright has (Chromium, Firefox, WebKit; `NAPI_ZIG_BROWSERS=firefox` picks); needs `npm install --no-save playwright && npx playwright install chromium firefox webkit` |
| `zig build test-bundlers` | both wasm examples as the npm packages `napi-zig artifacts` makes, installed as pnpm lays them out, in apps (`tests/bundlers/src`) built with Vite and Parcel (also served by their dev servers), webpack, Rollup and esbuild - the versions pinned in `tests/bundlers/package.json` - in the same browsers as `test-browser`; needs `cd tests/bundlers && npm ci` and Playwright as above (skipped without them unless `NAPI_ZIG_REQUIRE_RUNTIME` is set). CI runs it in Chromium |
| `zig build test-bun`, `zig build test-deno` | the example suites (native with both host bindings, and wasm) under Bun or Deno; needs the runtime on PATH or `npm install --no-save bun deno`, skipped otherwise |
| `zig build test-napi-rs-compat` | napi-rs's example test suites against `examples/napi-rs-compat` (Node.js >= 22.6, skipped before); see its README for the results and how to update `harness/manifest.mjs` |
| `zig build test-electron` | `examples/electron`, built with each host binding, inside a real Electron; needs `npm install --no-save electron`, and a display on Linux (`xvfb-run -a zig build test-electron`); skipped without Electron unless `NAPI_ZIG_REQUIRE_RUNTIME` is set |
| `zig build test-node test-node-dynamic -Doptimize=safe` (also `fast`, `small`) | release-mode runs; do this for anything touching memory or threads |
| `cd cli && npm test` | the CLI: scaffolding, building, cross-compiling, packaging, publish dry-run, and the packages' declarations under every TypeScript module resolution (`cli/test/type-matrix.mjs`; arethetypeswrong too, from the root `npm install`) |
| `node tools/run-generated-ci.mjs <variant>` | the GitHub workflow `napi-zig new` writes, run for real: the project (variants `npm`, `pnpm`, `yarn`, `yarn-berry`, `bun`, `wasm-threads`, `targets`) is generated with this checkout's CLI, and its build job, its test job's combinations for this machine and its publish job (as a dry run) run their commands here, each in a fresh copy of the project; `--jobs test`, `--actionlint <path>`, see the script's header. Run it with Node.js 24, which the build and publish jobs ask for (from 1.21; `--jobs test` with 22 too). Needs the package manager of the variant (and network); the **Generated CI** workflow runs every variant on `ubuntu-latest` and the test job on Windows, macOS and arm64 Linux |
| `zig build example example-dynamic -Dtarget=<triple> -Doptimize=small` | cross-compilation; CI does this for every target the CLI offers |
| `zig build bench` | benchmarks (`cd bench/rs && cargo build --release` first to include napi-rs); `zig build bench-bun` runs them under Bun; `zig build bench-handles` measures the peak memory of converting large arrays |
| `zig fmt --check build.zig build src examples tests bench cli/template` | formatting, as CI checks it |

To work on one example in isolation: `cd examples/class && zig build && node --test`.

CI runs the test suites on Linux, macOS and Windows. Every job has a
`timeout-minutes`, so a hung test fails in minutes rather than after six
hours. Besides x64 and Apple silicon, the suites run on arm64 Linux and
Windows runners (`ubuntu-24.04-arm`, `windows-11-arm`), as 32-bit Windows
binaries under a 32-bit Node.js, and as `arm-linux-gnueabihf` binaries
under QEMU user mode; riscv64, FreeBSD and Android builds are only
cross-compiled (GitHub has no such runners, and Node.js publishes no
official binaries for riscv64 or Android).

To run the suites for another Linux CPU on an x64 machine the way CI does
(here 32-bit ARM; `aarch64-linux-gnu` with `qemu-aarch64`, the `arm64`
cross packages and Node.js's `linux-arm64` build works the same way):

```sh
sudo apt-get install qemu-user qemu-user-binfmt libc6-armhf-cross libstdc++6-armhf-cross libatomic1-armhf-cross
# unpack node-v22.x.y-linux-armv7l.tar.xz from nodejs.org, then:
PATH=/path/to/node-armv7l/bin:$PATH QEMU_LD_PREFIX=/usr/arm-linux-gnueabihf \
  NODE_OPTIONS=--max-old-space-size=1024 zig build test-node -Dtarget=arm-linux-gnueabihf.2.28
```

(`--max-old-space-size`: a 32-bit V8 sizes its heap from the host's memory
and fails at once without it.) If your change touches
paths, process spawning, linking or threads, think about all three - and say
in the pull request what you could not test locally. For Windows linking,
`zig build test-unit` at least checks the import directories of
cross-compiled builds, and the delay-load code path runs everywhere.

### Runtime versions

CI pins the Bun and Deno it tests with (`BUN_VERSION` and `DENO_VERSION`
at the top of `.github/workflows/ci.yml`; `BUN_VERSION` again in
`generated-ci.yml`), so a runtime release cannot
turn a pull request red on its own. The **Runtimes (latest)** workflow
(`runtimes-latest.yml`) runs the same suites against the newest releases
every Monday and can be started by hand. To bump a pin: check that
workflow (or run `zig build test-bun` / `test-deno` with the new release,
`NAPI_ZIG_BUN` / `NAPI_ZIG_DENO` pointing at it), fix what it finds,
change the version in `ci.yml`, and say so in `CHANGELOG.md`. Dependabot
keeps the GitHub Actions themselves up to date (`.github/dependabot.yml`).

## Common tasks

**Add or change a Node-API function.** Edit the `sig` table in
`src/sys/sys.zig` (one line per function, the single source of truth), then
regenerate the call wrappers below it:

```sh
python3 tools/gen_c_wrappers.py          # rewrite the generated block
python3 tools/gen_c_wrappers.py --check  # what CI runs
```

A unit test checks every name against `vendor/node-api-headers/def/node.def`.

**Add a convertible type.** Prefer a wrapper type with `fromNapi` / `toNapi`
/ `napi_ts` in `src/types/` (see `date.zig` for the smallest example), export
it from `src/napi.zig`, teach `src/typegen/typegen.zig` its TypeScript
spelling if `napi_ts = .{ .literal = ... }` is not enough, and add it to the
type mapping tables in ARCHITECTURE.md and README.md.

**Add a feature.** Put the code in the layer it belongs to, add a function
that uses it to the matching example's `src/lib.zig`, a behavioural test in
that example's `test/`, and a line in its `types/usage.ts` so the generated
declarations are type-checked. The `basic`, `class`, `buffer` and `async`
suites also run against WebAssembly builds: a test that cannot hold there
checks `wasm` from `load.mjs` and says why (load through `wasmLoaderPath`
in workers and child processes). Features with a compile-time failure mode get
a fixture in `tests/compile_errors/` and an entry in `build/dev.zig`.

**"Module did not self-register".** Node.js says only this when an addon
exports no `napi_register_module_v1` - a root file without
`comptime { napi.module(@This()); }`. Comptime reflection cannot see that
a `comptime` block is missing, so the build checks it instead: in the
object file that carries the type model (`src/typegen/embed.zig`),
`napi.module` leaves a marker (`module_marker` in
`src/binding/module.zig`), and the `.d.ts` writer
(`src/typegen/main.zig`) stops the build with the fix when it is absent.
The check runs with the declarations, so an addon built with `.dts = null`
is not checked. `tests/build_errors/missing_module.zig` is its fixture
(the last entry of the compile errors in `build/dev.zig`, with
`Addon.dts_step`).

**Work on the documentation site.** <https://hunghg255.github.io/napi-zig/>
is built with [VitePress](https://vitepress.dev) from `website/`, which has
its own `package.json` (not part of the root one):

```sh
cd website
npm ci
npm run docs:dev       # live preview at http://localhost:5173/napi-zig/
npm run docs:build     # what CI runs; fails on dead links
npm run docs:preview   # serve the built site
```

The guide pages are `website/guide/*.md` (and `website/vi/` for the
Vietnamese ones). The API reference, the changelog, this page, the
benchmarks and the type mapping table are generated from `docs/API.md`,
`CHANGELOG.md`, `CONTRIBUTING.md`, `bench/README.md` and `ARCHITECTURE.md`
by `website/scripts/sync.mjs` on every build - edit those files, not the
generated pages. Code in the guide should come from an example (whose
tests cover it) or be compiled and run before it goes in.
`.github/workflows/docs.yml` builds the site on pull requests that touch
it and deploys it to GitHub Pages from `main`.

**Change the public API.** [docs/API.md](docs/API.md) is the contract. Stable
entries only change in a major release; new things start as experimental.
Add a `CHANGELOG.md` entry under the next version.

## Style

- `zig fmt`. Names follow the Zig style guide (`camelCase` functions,
  `snake_case` fields and variables, `TitleCase` types).
- Comments explain *why*: constraints, invariants, platform quirks. Doc
  comments (`///`) on everything public.
- No allocation without an allocator in sight: per-call memory comes from the
  call's arena, long-lived memory from `config.allocator`.
- Error messages name the offending export or value and say what to do.
- JavaScript (CLI, tests): ES modules, no dependencies, no build step.

## Commits and pull requests

- One logical change per commit; the tree builds and tests pass at each one.
- Subject line in the imperative, at most ~72 characters, no trailing period
  ("Add Date conversion", not "added date"). Use the body for the reasoning.
- Keep pull requests focused. Fill in the template: what changed, how it was
  tested, which platforms you ran.
- A pull request needs green CI and an approving review from a code owner
  (see `.github/CODEOWNERS`).
- By contributing you agree that your work is licensed under the
  [MIT license](LICENSE) of the project.

## Releasing (maintainers)

1. Bump `.version` in `build.zig.zon` and `version` in `cli/package.json`,
   the `version` constant in `website/.vitepress/config.mts` and the
   `zig fetch ...#vX.Y.Z` lines of the two `website/**/getting-started.md`
   pages, and move the `CHANGELOG.md` entries under the new version; merge
   that to `main`.
2. Actions → **Release** → *Run workflow*, with the tag (e.g. `v1.20.0`). It
   runs the tests, checks the versions match, creates and pushes the tag, and
   publishes `@hunghg255/napi-zig-cli` through npm Trusted Publishing (no
   token: the package's npm settings trust `release.yml` of this repository).
   Pushing a `v*` tag yourself does the same minus the tag creation.

## Reporting bugs and asking for features

Use the issue templates. For a bug, the most useful thing is a minimal
`src/lib.zig` plus the JS that calls it. Security problems: please follow
[SECURITY.md](SECURITY.md) instead of opening a public issue.

Everyone taking part in the project is expected to follow the
[Code of Conduct](CODE_OF_CONDUCT.md).
