# Changelog

All notable changes to napi-zig are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
follows [Semantic Versioning](https://semver.org/). `docs/API.md` defines
what the version number covers.

## [Unreleased]

### Changed

- **`napi-zig build --watch` and `--run <cmd>` are stable** (1.18): 1.21
  did not change them. What is covered - the files written, restarting Zig
  after a missed change, the `fs.watch` fallback, `--run`, how it stops - is
  listed in `docs/API.md`; the status lines' wording is not, and
  `watch(options)` stays experimental with the programmatic API. The status
  line no longer says "experimental".

- **Under Bun, async iterators and streams give other I/O its turns
  again as 1.20 did.** 1.21's settings cost an `fs.stat` loop next to
  four busy transforms about a quarter of its calls under Bun 1.4.5
  (12.5k/s against 1.20's 16k on a 4-core VM). Measured, the loop got as
  many turns of the event loop as before, but each call took longer
  (80 us instead of 60): Bun's thread pool has one thread per CPU and
  runs the file system calls too, and with three threads waiting for
  steps on four CPUs a call had to wait for a thread. So under Bun the
  lanes keep 1.20's settings: at most two pool threads wait at a time, a
  thread whose result waits for a turn goes back to the pool rather than
  sleeping (waking it cost more than the short turns Bun takes), and
  results come for 100 us before a turn. napi-zig tells Bun apart as it
  already did for its receiver checks (a `Bun` global). Alternating the
  1.20, 1.21 and new builds in one process (bench/fairness.mjs, medians
  of 21 rounds, two runs; bench/README.md), four transforms get about
  16k calls/s again for about 1.20's items (55k/s against 59k with
  1.21); four `ReadableStream`s, write loops or generator classes and two
  concurrent duplexes get 5-15% more calls for up to about 8% fewer
  items than with 1.21, four `napi.AsyncIterator` loops about a tenth
  more items for as many calls; single loops are unchanged.
  The price under Bun is the speed 1.21 gave four transforms by taking
  the calls. Shorter bursts with three waiting threads got the calls
  back as well, at about the same cost in items. On machines with more
  CPUs, where Bun's pool has more threads, a third waiting thread may
  not have cost anything; we have not measured that. Node.js and Deno
  keep 1.21's settings and speed. Natively only, as before.

## [1.21.0]

### Changed

- **A wasm package's `./load`, `./wasm` and `./worker` exports are
  stable** (1.15), with the threaded browser `load({ worker })`, the main
  package's re-exports (`<package>/<target>/load`, ..., 1.16) and their
  declarations: 1.19 and 1.20 did not change them. See `docs/API.md`.

- **The workflow `napi-zig new` generates publishes with npm trusted
  publishing (OIDC).** npm restricts direct publishing with tokens that
  bypass two-factor authentication, which is what a CI token had to be.
  The publish job (already `id-token: write`) now runs on Node.js 24,
  whose npm (11.5.1 or later) exchanges the job's OIDC token for a
  short-lived publish token; `napi-zig publish` runs `npm publish` once
  per package, so the exchange happens for each platform package and the
  main package in turn, and each of them must trust the repository's
  `ci.yml` on npmjs.com ("npm publish" allowed; `npm trust github` does it
  from npm 11.15). A package must exist to trust a workflow, so a first
  version is still published another way - from your machine, or with the
  `NPM_TOKEN` secret, which the step still passes as `NODE_AUTH_TOKEN`
  (empty without the secret, so npm sends no token): npm uses trusted
  publishing for each package that trusts the workflow and the token for
  any other. The workflow's comments, `napi-zig new`'s output, the CLI
  README and the CI guide say how. `--provenance` stays: trusted
  publishing makes the statement anyway (from a public repository), but
  with it `publish` still checks that every package names its
  `"repository"`, which trusted publishing needs as well, before anything
  is uploaded, and a token still publishes with provenance. The publish
  job turns off setup-node's caching (`package-manager-cache: false`), as
  npm advises for a job that can publish. In GitHub Actions with an OIDC
  token, `napi-zig publish` now says which npm publishes and how, and
  warns when that npm is older than 11.5.1.
- **The generated workflow tests on Node.js 22 and 24.** Node.js 20
  reached its end of life in April 2026; the test matrix drops it, and the
  build job, the publish job and the darwin-x64 job under Rosetta 2 run
  Node.js 24. The generated package.json still sets no `engines`: the
  addon is a Node-API 8 addon and loads on every Node.js with it (18.17
  and later, as docs/API.md says), whichever versions its own CI runs.
  napi-zig's CI keeps testing the framework on Node.js 20 (Linux), which
  it still supports.
- **The generated workflow uses the actions' current major versions**:
  `actions/checkout@v7`, `actions/setup-node@v7`,
  `actions/upload-artifact@v7`, `actions/download-artifact@v8` and
  `pnpm/action-setup@v6` (from v4); `mlugg/setup-zig@v2` and
  `oven-sh/setup-bun@v2` are current. They run on Node.js 24 (self-hosted
  runners need Actions Runner 2.327.1 or later). For this workflow they
  behave as before: setup-node caches by itself only for a package.json
  naming npm as its package manager, which a new project does not;
  upload-artifact still zips and leaves out hidden files (since 4.4), and
  download-artifact still extracts a named artifact into its path, now
  failing on a digest mismatch. The Generated CI workflow moves to the same
  versions.
- **Generated CI** (`.github/workflows/generated-ci.yml`) runs the
  generated workflow's build and publish jobs on Node.js 24 and its test
  job on Node.js 22 on Linux (Yarn 4 too) instead of Node.js 20.
  `tools/run-generated-ci.mjs` gives a job with `id-token: write` what
  GitHub gives it for OIDC, a URL to ask for an ID token, served by a
  stand-in that hands out none: the publish job's dry run passes only if
  npm asked it for a token for registry.npmjs.org for every package
  `napi-zig publish` publishes (an npm too old for trusted publishing asks
  for none). It also leaves hidden files out of uploaded artifacts, as
  upload-artifact does, installs `npm install --global` packages into the
  job's own directory (for real on a GitHub runner), refuses `corepack enable` with no Corepack installed
  by the job, and refuses setup-node's automatic cache without a lockfile.

- **Several fast streams at once keep their speed while the event loop
  gets its turns.** 1.20's turns cost several busy async iterators and
  streams up to about a quarter of their items per second under Node.js.
  Measured, most of that was not the turns' own work but steps falling
  back to the thread pool's queue, which costs the JS thread several times
  as much per step: a pool thread whose result waited for the turn gave up
  its wait (50 us) before the turn was over, and with only two pool
  threads allowed to wait, the steps of a third and fourth stream all went
  through the queue. Now a pool thread whose result waits for a turn
  sleeps until its next step comes (up to 1 ms; the JS thread wakes it
  as it hands the step over), up to three pool threads wait at a time
  instead of two (one fewer than the CPUs on smaller machines; while three
  wait they give their CPU to other threads between checks), and the
  results run for 75 us without a turn instead of 100. Alternating the
  1.19, 1.20 and new builds in one process (bench/fairness.mjs, medians
  of 21 and 31 rounds; bench/README.md), items/s and `fs.stat` calls/s
  next to them under Node.js 22: four `ReadableStream`s 151.4k / 1.7k
  (1.19) -> 112.5k / 4.0k (1.20) -> 133.2k / 5.9k, two concurrent
  duplexes 40.5k / 4.8k -> 34.8k / 8.4k -> 47.9k / 9.6k, four write loops
  69.3k / 4.0k -> 68.8k / 5.9k -> 115.1k / 6.9k, four transforms 39.7k /
  5.1k -> 37.0k / 7.2k -> 56.9k / 8.4k; four `for await` loops over
  plain iterators about 1.8x. Single loops keep their speed; one
  `ReadableStream` stays about 10% behind 1.19 (the turns' own work on
  the JS thread, for 10k instead of 4.4k `fs.stat` calls/s). Under Bun
  1.4.5 four transforms trade turns for items (64.9k / 12.8k against
  51.5k / 18.5k in 1.20 and 50.3k / 17.0k in 1.19); the other cases are
  mostly within about a tenth of 1.20 on both counts. The price is pool
  capacity: with three or more streams busy, other pool work (file system
  calls, `Async` tasks) has one of libuv's four threads to itself instead
  of two (four concurrent `fs.stat` loops next to the streams still got
  more calls through than with 1.20); raise `UV_THREADPOOL_SIZE` if a
  workload needs more. `bench/fairness.mjs` takes `--stat-loops <n>` for
  that measurement. Natively only, as before.

### Fixed

- **Yarn in the generated workflow no longer relies on the Corepack
  bundled with Node.js**, which Node.js 25 and later no longer bundle.
  Each job that uses Yarn installs it first (`npm install --global
  --force corepack@latest`, then `corepack enable`), on Node.js 22 and 24
  as well, where this also replaces the bundled Corepack with the current
  one. `--force` replaces the `yarn` command a runner may already have
  installed globally (the Windows runners do).
- 1.20's entry below said npm "no longer issues automation tokens". More
  precisely: npm's classic tokens, automation tokens among them, can no
  longer be created and were revoked in late 2025; granular access
  tokens, which can be set to bypass two-factor authentication, remain.

## [1.20.0]

### Added

- **`napi-zig build --watch` stops when an IPC parent disconnects**: started
  from Node.js with an IPC channel (`child_process.fork`), the watch stops
  and cleans up when the parent disconnects (or exits) - the way to stop it
  from a script on Windows, where Node.js cannot send a child Ctrl+C. Ctrl+Break
  and closing the console window stop it cleanly on Windows too.

- **The workflow `napi-zig new` generates runs in CI.** Until now only its
  text was checked. The new **Generated CI** workflow
  (`.github/workflows/generated-ci.yml`) generates a project for each of
  seven variants - the npm default, pnpm, Yarn 1, Yarn 4 (as `corepack
  use yarn@4` would pin it), Bun, `--wasm --threads`, and a `--targets`
  list with cross targets no runner tests, darwin-x64 and a wasm build -
  with this checkout's CLI (`npm pack`) and napi-zig (`--napi-path`), and
  runs its `.github/workflows/ci.yml` with `tools/run-generated-ci.mjs`:
  the build job (every target, from Linux), the test job's combinations
  for the runner, and the publish job as `napi-zig publish --dry-run` on a
  pretend `v*` tag. Each job starts from a fresh copy of the project with
  no lockfile, as the first push of a new project does; files move between
  jobs only through the upload/download-artifact steps and their path
  patterns, and the test runs must pass with nothing skipped. The test
  job also runs on `windows-latest` (npm, Yarn 1, Bun, a wasm stand-in),
  `macos-latest` (native, and darwin-x64 under Rosetta 2), and
  `ubuntu-24.04-arm`, and on Node.js 20, with the binaries the Linux job
  built. Every generated workflow is linted with actionlint (1.7.12, as are
  this repository's own workflows) and every `runs-on`, per matrix
  combination, must be a GitHub-hosted runner label. The runner reads the
  YAML with `tools/workflow-yaml.mjs`, a strict reader without
  dependencies; `cli/test/new.test.mjs` uses both to check the generated
  matrices, job names, `if:` conditions and steps of every variant.

### Changed

- **Fast async iterators and streams leave the event loop its turns.**
  Since 1.18 (iterators) and 1.19 (`napi.Sink` / `napi.Duplex`) a step's
  result reaches JS through a thread-safe function, whose posts Node.js
  runs in a loop for as long as new ones come in (up to 1000 in a row;
  Bun without a limit). Where the next step was handed over while a
  result was delivered - read-ahead, a `ReadableStream`, a transform, a
  duplex's two sides, several streams at once - the JS thread stayed in
  that loop, and timers, `setImmediate` and I/O callbacks waited: an
  `fs.stat` loop next to a concurrent duplex got 3.3k calls/s (1.18:
  13.7k). Once results have come for 100 us without a turn of the event
  loop, the next ones now wait for one, through a second thread-safe
  function that the loop checks before the first; the JS thread notices a
  turn by an empty marker it posts there. Results that the loop already
  turns between are not held up. Alternating the 1.18, 1.19 and new
  builds in one process (bench/fairness.mjs, medians of 21 rounds;
  bench/README.md), `fs.stat` calls/s next to one concurrent duplex 3.3k
  -> 7.5k, two 4.2k -> 7.2k, four write loops 4.4k -> 5.4k, four
  transforms 5.3k -> 6.3k, a `ReadableStream` 4.0k -> 8.0k under Node.js
  22; a single write loop, transform or `for await` over a plain
  iterator keeps its speed, several at once (or a stream reading ahead)
  lose up to about a quarter of their items per second under Node.js and
  up to about a seventh under Bun 1.4.5, where `fs.stat` gains 15-50%.
  1.18's rates for `fs.stat` are not reached next to several streams:
  those came with streams 2-3x slower. Tested in
  `examples/async/test/async_iterator.test.mjs` (timers, `setImmediate`
  and `fs` callbacks run while fast iterators and a duplex run).
  Natively only: WebAssembly queues every step, as before.

### Fixed

- **`napi-zig build --watch` no longer misses changes Zig's watcher
  misses.** On macOS, Zig 0.17's watcher listens (a new FSEvents stream
  "since now") only while it waits, so a file written during a build or
  the moment one ended - an edit saved right after a failed build, say -
  was never rebuilt. The CLI now also watches the project's `*.zig`,
  `*.zon` and C files with `fs.watch` in Zig's mode and notes their mtime
  and size when each round starts; when Zig is idle 1.5 s after a change
  and a file differs from the start of the last round, it restarts
  `zig build --watch`. A change Zig saw never causes a restart. The test's
  macOS re-save workaround and the documented caveat are gone, and a test
  with a stand-in Zig whose watcher never fires covers the recovery on
  Linux and macOS.
- **`napi-zig build --watch` on Windows**: stopping or restarting Zig ends
  the whole process tree (`taskkill /T`): `zig.exe` runs the build runner
  as a child process there (elsewhere zig execs it), which `kill()` left
  running, watching and holding the CLI's pipes, so `stop()` could hang
  (Ctrl+C reaches every process on the console, so it did not).
  Removing the watch prefixes retries while Windows still holds a file.
  The watch tests now run on Windows in CI (stopped through the IPC
  channel).

- **`napi-zig publish` under Yarn 1 published to Yarn's registry.** `yarn
  napi-zig publish` (the generated workflow's publish step in a yarn
  project) and `yarn release` run with `npm_config_registry` set to
  `https://registry.yarnpkg.com`, which overrode `.npmrc`: npm published
  there, without the token actions/setup-node writes for
  registry.npmjs.org. npm now runs without that variable (another
  registry set that way is kept).
- **The generated publish job failed on its first tag.** npm rejects the
  provenance statement of `--provenance` for a package whose
  package.json has no `"repository"` matching the GitHub repository it is
  published from, and `napi-zig new` cannot know that repository. The
  publish job now sets `repository` to the workflow's repository when
  package.json names none, before `napi-zig artifacts` copies it into the
  platform packages. `napi-zig publish --provenance` itself refuses to
  start, saying what to add, when a package to publish has no
  `repository`, instead of failing after the first upload attempt.
- The generated workflow's comment asks for an npm granular access token:
  npm's classic tokens, automation tokens among them, can no longer be
  created (wording corrected in 1.21).

## [1.19.0]

### Added

- **`napi-zig new` starting points** (experimental): options for the
  usual first edits, generated consistently with what `artifacts`,
  `version` and `doctor` expect. Without them `new` writes exactly what
  1.18 did.
  - `--targets <list>`: the initial `napi.targets` (comma-separated or
    repeated; unknown ids and repeats are refused before anything is
    written). The workflow's test matrix now follows the targets: the
    runners that can run them (Linux x64/arm64, macOS with darwin-x64
    under Rosetta 2, Windows x64), every OS when a wasm target can stand
    in, and no test job when none can (publish then follows the build).
  - `--wasm` adds `wasm32-wasi`, `--threads` with it also
    `wasm32-wasi-threads` (a wasm id in `--targets` counts as well). Such a
    project gets `@emnapi/core`, `@emnapi/runtime` and
    `@emnapi/wasi-threads` as devDependencies, `build:wasm` and `demo`
    scripts, the main package's `<package>/<target>[/load|/wasm|/worker]`
    exports (what `artifacts` would add), `browser.mjs` naming the
    flavour it has, `test/wasm.test.mjs` (the Node.js loader, and the
    single-threaded build through the browser loader given the `.wasm`'s
    bytes; skipped until built) and `demo/`: a page that imports `load()`
    from `<package>/wasm32-wasi/load` as an app would - in a module worker
    when only the threaded build is there - served by `demo/serve.mjs`, a
    server without dependencies that resolves package imports to the
    local build and `node_modules` (as a bundler's dev server does) and
    makes the page cross-origin isolated. Its workflow uploads the browser
    loaders and installs emnapi in the test job, so the wasm tests run on
    every OS.
  - `--no-ci`: no `.github/workflows/ci.yml`.
  - `--package-manager npm|pnpm|yarn|bun`: the next steps `new` prints and
    the workflow's setup, install (not frozen, so that the first push works
    without a lockfile), `napi-zig` and test commands; yarn projects get a
    `.yarnrc.yml` with `nodeLinker: node-modules`. Publishing still runs
    `npm publish`.
  `cli/test/new.test.mjs` generates each variant, builds it with Zig (the
  host, plus its wasm targets), runs its tests and `napi-zig doctor` (no
  errors or warnings), checks that `artifacts` has nothing to add, and
  opens the demo page in Chromium where Playwright has it. Also
  `newProject({ targets, wasm, threads, ci, packageManager })`.

### Changed

- **`napi-zig version` and `napi-zig doctor` are stable** (experimental
  since 1.17): 1.18 did not change them. For `doctor` the stable contract
  is the exit code and the `--json` report's fields; which checks run and
  their wording may still change in a minor release. See docs/API.md.

- **`napi.Sink` and `napi.Duplex` move chunks several times faster.**
  Each write, read or close step of a stream was a full round trip
  through the thread pool, like an async iterator's step before 1.18:
  about 30 us however little the step did, and a transform takes up to
  three steps per chunk (the write, the read that produces the output,
  the read that finds nothing more). The streams now run their steps the
  way 1.18 runs an async iterator's (`step.Lane`, the same code): the pool
  thread that ran a step posts its result and waits up to 50 us,
  spinning, for the next, which the JS thread hands over without queueing
  work. A sink or transform has one such lane, a concurrent duplex one
  per side. So a loop of `await writer.write()`, `stream.pipeline` or
  `pipeThrough` through a duplex and `for await` over its readable side
  no longer wait for a thread to wake per chunk. New `bench` rows,
  alternating the 1.18 and new builds in one process (medians of 21
  rounds; bench/README.md): a loop of `await writer.write(n)` into a sink
  17.6k -> 185.1k chunks/s, a transform through `pipeThrough` 7.1k ->
  65.6k, a concurrent duplex 15.8k -> 74.7k under Node.js 22; 16.6k ->
  149.6k, 5.8k -> 59.9k and 18.7k -> 97.4k under Bun 1.4.5 (similar under
  1.4.4), with 3-5x less CPU time per chunk. The wait
  is bounded as for iterators (never after an error, a `.pending` step,
  the end of a concurrent duplex's readable side, a sink's close or an
  abort; back-off after a wait in vain; at most two waiting pool threads
  in the process). An `fs.stat` loop running next to the streams is not
  starved but gets fewer event-loop turns, which the streams now keep
  busy: 5.8k calls/s next to one write loop (1.18: 15.7k, while the sink
  ran 8x faster), 2.0k next to four (7.1k); more than before next to a
  transform (21.7k against 14.7k). Ordering, backpressure (`high_water_mark`), half-close,
  abort/cancel and their reasons, `napi.Poll` / `napi.Waker` parked
  steps, errors, which side a step in flight keeps reachable, and when
  `deinit` runs are unchanged. Natively only: WebAssembly queues every
  step, as before.

### Fixed

- **A worker reading ahead from an async iterator never finished
  exiting.** When a worker's env was torn down (`process.exit()` in the
  worker, or `worker.terminate()`) while a `napi.AsyncIterator` with
  `read_ahead` was filling its buffer, the result of each step could no
  longer be kept (the env runs no JS any more), was dropped, and the next
  step was queued: Node.js and Bun wait in their teardown for work on the
  thread pool to finish, so for a long or endless producer the worker's
  thread spun there and never exited (Deno was not affected). Present
  since read-ahead came in (1.3). A read-ahead result that cannot be kept
  now ends the iteration; outside a teardown (out of memory), the `next()`
  after the items kept before it rejects with the error rather than the
  item being skipped silently. Tested in
  `examples/async/test/env_lifetime.test.mjs`, which hangs before the fix.

- **Under Bun, terminating a worker could skip an async iterator's
  `deinit`** (1.18). A pool thread that serves an iterator's next step
  (the 1.18 lane) posts each result through a thread-safe function; when
  Bun tears a worker down it drops the calls still queued, and the step
  whose result was dropped held the iterator for good: its `deinit` never
  ran, and its memory stayed (about one iterator in four, for a worker
  terminated while it read one as fast as it came). The work's
  completion, which every host runs, now delivers a result still on its
  way itself; the post's dispatch, if it ever comes, only frees the pool
  job (a dispatch Bun drops leaves just that job's few bytes). Tested in `examples/async/test/env_lifetime.test.mjs` (fails every
  time under Bun before the fix).

## [1.18.0]

### Added

- **`napi-zig build --watch`** (experimental): a development loop. It runs
  `zig build --watch` - one per target: the host platform by default, or
  each `--target`, wasm targets included - so Zig watches exactly the files
  its build graph reads (sources, `build.zig`, the napi package,
  `@embedFile`d files) and keeps its cache warm. The CLI follows the rounds
  on zig's stderr (`--error-style verbose_clear` marks the start of each
  rebuild, `--summary line` its end and result) and after each successful
  one writes the same files as `napi-zig build`, copied from the watch's
  own prefix (`build()` takes such a prefix as `installed`: a second zig
  building the project would make the watching one reconfigure). It
  prints a line per build - `building`, `build ok` with the time and what
  it wrote, or `build failed` with the first error under Zig's own output
  - keeps going after failures and stops cleanly on Ctrl+C. Where Zig's
  watcher cannot run (an OS it has none for, or Linux before 5.17) it
  falls back to a debounced `fs.watch` of the project's own sources and
  build files and a plain `zig build` per change (`NAPI_ZIG_WATCH=node`
  forces this); when `build.zig` stops compiling, which ends
  `zig build --watch`, it is started again on the next change.
  `--run <cmd>` reruns a shell command after each build that changed the
  outputs, stopping a run still going (and what it started) first, so the
  addon is never replaced under a process that has it loaded. New
  projects get `"dev": "napi-zig build --watch --debug --run \"node
  --test\""`. Not available with `--all` or `darwin-universal`. Tested in
  `cli/test/watch.test.mjs` with a real project: a change picked up by
  `--run`, a compile error and the recovery, through both watchers, and a
  wasm target; skipped on Windows, where it is not tested yet.

- **Named imports that work when the program runs** (experimental):
  `import { sum, Counter } from 'my-addon'` in Node.js, Bun and Deno.
  TypeScript accepted it before, but `index.js` sets `module.exports` at
  run time, so Node.js (which reads a CommonJS module's source for the
  names of its exports) saw none and only the default import worked. The
  `"node"` branch of the main package's `"."` export now sends an import
  to `index.mjs` (types: `index.d.mts`) and a `require()` to `index.js` as
  before; `index.mjs` imports `index.js` and exports the addon as its
  default export and each of its exports by name. The names are the
  addon's value exports in the declarations of the build (functions,
  classes, constants, namespaces: `export declare ...` at the start of a
  line), so `napi-zig build` writes `index.mjs` next to `index.js` (not
  with `--out-dir`) and `napi-zig artifacts` writes it again from the
  `index.d.ts` it finds; `index.d.mts` is a template file. Each wasm
  package gets the same for its CommonJS loader:
  `<name>.<target>.node.mjs` and `.node.d.mts`, under the `"import"` of
  its `"node"` condition. A generated entry starts with
  `// Generated by napi-zig:`; one without that line is the project's own
  and is left alone. New projects git-ignore `index.mjs` (as
  `index.d.ts`), upload it with the binaries in their workflow, and test
  the named imports (`test/esm.test.mjs`). For a project made with 1.17
  (or before) whose `"."` export and `index.js` are still the generated
  ones, `artifacts` writes `index.d.mts`, replaces `"."` and adds both
  files to `files`. `napi-zig publish` now also refuses a release whose
  `"."` export names a file that does not exist. arethetypeswrong's
  `named-exports` rule passes, and the CLI's tests import the packed
  packages by name - natively and through each wasm build - in Node.js,
  and in Bun and Deno where they are installed.

- **TypeScript's `node10` module resolution** (classic `"node"`), which
  reads no `exports`: `napi-zig artifacts` lists the main package's
  re-export subpaths (`<package>/<target>`, `/load`, `/wasm`, `/worker`)
  in `typesVersions` - those whose `exports` entry is the generated one,
  into a `typesVersions` without version ranges of its own; `--clean`
  removes them with the target - and each wasm package lists its
  `./load`, `./wasm` and `./worker`. The type matrix
  (`cli/test/type-matrix.mjs`) compiles with `node10` too - a CommonJS
  app with `"module": "commonjs"` and an ES module app with `"module":
  "esnext"`, both with `esModuleInterop` - and arethetypeswrong now
  checks every resolution it knows, not only `node16`.

### Changed

- The docs no longer advise importing the default export under Node.js
  (docs/API.md "Bundlers", the CLI README, the WebAssembly, TypeScript,
  CLI, Bun & Deno and Getting started guides, in English and
  Vietnamese).

- **`for await` over an async iterator is several times faster.** Each
  step of a `napi.AsyncIterator` (and so of an async generator class and
  a `napi.ReadableStream`) used to be a full round trip through the
  thread pool - a pool thread woken for the step, the JS thread woken for
  its result - about 30 us per item whatever the step did. Now the pool
  thread that ran a step posts its result through a thread-safe function
  and waits up to 50 us, spinning, for the next step, which the JS thread
  hands over without queueing work; when the consumer asks at once, the
  next result usually arrives before the JS thread sleeps. `for await
  (range(1000))`, alternating the 1.17 and new builds in one process:
  33k -> 268k items/s under Node.js 22, 26k -> 66k under Bun 1.4.4
  (napi-rs 3: 28k and 32k; bench/README.md). The wait is bounded: never
  after the end, an error or `.pending`; after a wait in vain the next 1,
  2, 4 ... 64 steps do not wait (a slow consumer pays no extra CPU); at
  most two pool threads wait in the process (one with two CPUs, none
  with one), and a thread goes back to the pool after 128 steps, so other
  pool work (file system calls, `napi.Async` tasks) keeps its turn. The
  order of steps and results, read-ahead and backpressure, `return()` /
  `throw()`, `napi.Poll` / `napi.Waker` and when `deinit` runs are
  unchanged; a step's allocator is now one arena per iterator, reset after
  each item. Natively only: WebAssembly queues every step, as before.

- **`napi.Latch(T)`, `napi.Channel(T)` and `napi_extends` with generator
  classes are stable** (experimental since 1.15): a release without
  changes (1.16 was the last to change them; 1.17 did not touch
  `latch.zig`, `channel.zig`, `generator.zig` or the class code). The faster async
  iterator steps above run under async generator classes and a channel's
  receiver too, without changing their contract. The wasm packages'
  `./load`, `./wasm` and `./worker` exports stay experimental (1.17
  changed their declarations).

## [1.17.0]

### Added

- **A type-checking matrix in the CLI's tests.** The packed packages of
  a new project, installed as npm (flat) and pnpm (isolated) lay them out,
  are compiled with `node16`, `nodenext`, `bundler` and `bundler` with
  `"module": "preserve"`, from an ES module app (`"type": "module"`) and a
  CommonJS one, declarations included (`cli/test/type-matrix.mjs`,
  `cli/test/types/matrix/`); a few seconds. Where
  `@arethetypeswrong/cli` is installed (a new dev dependency of the
  repository, pinned to 0.18.5) it checks the tarballs too. New projects'
  `.gitignore` covers the generated `.d.cts`.

- **`napi-zig version`** (experimental): one version for the main package
  and every `npm/<target>/` package, pinned in `optionalDependencies`.
  Without an argument it syncs them to the version in `package.json` -
  the form for npm's `version` script, which runs after `npm version` has
  bumped `package.json` and before it commits and tags (as napi-rs
  projects use `napi version`). With `<newversion>`, `major`, `minor`,
  `patch`, `premajor`, `preminor`, `prepatch` or `prerelease` (`--preid`)
  it bumps them all, and `package-lock.json`'s version, without committing
  or tagging, for pnpm and yarn users; it refuses when the packages are out
  of sync to begin with or tracked files have uncommitted changes
  (`--force`), and stops when given a version while running as npm's
  `version` script. `--dry-run` writes nothing. Only the version strings
  are edited, so the files keep their formatting. New projects have
  `"version": "napi-zig version"` in their scripts; the release flow
  (`npm version patch && git push --follow-tags`) is described in the CLI
  README and the CLI guide.

- **`napi-zig doctor`** (experimental): a checklist (`✓`, `!`, `✗`) of
  what building and publishing need, with a hint for each problem: Zig and
  its version against the `minimum_zig_version` of the napi package the
  project depends on (read from its `.path`, the project's `zig-pkg/` or
  Zig's global cache, tarballs included; else the CLI's own requirement) -
  the same 0.x minor, at least that patch; Node.js and npm; `package.json`
  (`name`, `version`, the `napi` section, the addon name against
  `addAddon`'s `.name` in `build.zig`, `napi.targets`); `build.zig` and the
  `napi` dependency in `build.zig.zon` (URL and hash, or path), and whether
  the Zig package and the CLI come from the same release; the
  `npm/<target>/` packages and `optionalDependencies` pins against the
  targets and the version; the Android NDK for `android-arm64`, a note on
  the macOS SDK when `darwin-*` targets are cross-compiled, and the emnapi
  packages for wasm targets. Exit code 1 on errors; `--json` for tools.

### Changed

- `napi-zig publish` names `napi-zig version` as the fix when a platform
  package or an `optionalDependencies` pin does not carry the main
  package's version (it already refused to publish them).

- **`napi.Iterator`'s `next` no longer checks the type tag on every
  step**, which made it about 20% slower than a sync generator class's.
  Each iterator's `next` function now carries the iterator's state as its
  data, and when the object it is called on wraps that very state - only
  its own object can - the step goes ahead without the tag check (a
  private property lookup of its own). Any other receiver - another
  iterator's `next` borrowed with `a.next.call(b)`, a foreign or
  non-iterator object - is checked by type tag as before, with the same
  errors. The function holds the state too (so its data cannot dangle
  when it outlives its object), while `deinit` still runs when the
  iterator object is collected. A step also no longer sets up an arena
  unless `next` takes an `Allocator`, and fetches `undefined` only for
  the end. `for (countTo(1000))`: 3.45M -> 4.11M items/s under Node.js 22
  (+20%, now level with a generator class), +5% under Bun 1.4.4;
  `countTo(10)`, where creating the iterator weighs more, +13% and +3%
  (medians of 40 rounds alternating both builds in one process). The
  async iterator's JS-thread work was left as it is: a step costs a
  round trip to the thread pool (~30 us) and the tag check is lost in it
  (`for await (range(1000))` unchanged within 1%).

- **Benchmark tables regenerated** (`bench/README.md`, the summary in
  `README.md`): five alternating `zig build bench` / `bench-bun` runs on
  the same 4-core VM with napi-rs 3.16.3, now with the rows the tables
  lacked - 1M-element arrays in and out, the async generator class
  (`RangeGen`) and the sync iterators (`countTo`, `CountGen`), measured
  with the change above. Ratios that moved are updated in the text (e.g.
  `@Vector` 1.8x auto-vectorized C, call overhead within about 30% of C);
  napi-rs is now about 20% ahead on the async iterator under Bun.

### Fixed

- **A wasm package's `.` had no declarations with Node.js's module
  resolution.** With `"moduleResolution": "node16"` or `"nodenext"`,
  TypeScript matches the `node` condition, the CommonJS loader, which
  nothing declared (ES modules fell back to the browser entry's `.d.mts`,
  CommonJS files found nothing). Every branch of `.` now has its own
  `types`: `node` and `default` the new `<name>.<target>.d.cts` (the
  addon's declarations again, as the loader's `module.exports`; `napi-zig
  build` writes it next to the `.d.mts` and `artifacts` copies it into the
  package), `browser` and `import` the browser entry's `.d.mts`. The
  package also has a top-level `types`. What loads at run time is
  unchanged.

- **The main package's browser entry had no declarations.** Its `.`
  export had one `types` for every condition, `index.d.ts`, so with a
  bundler's resolution TypeScript knew no `load` and typed the default
  export as `index.js`'s. New projects get `browser.d.mts` - the browser
  entry's default export and `load()` (with `Addon` and `LoadOptions`),
  plus `index.js`'s exports, since a bundler's resolution cannot tell a
  bundle for the web from one for Node.js - and a `.` export with
  `types` per branch: `node` `index.d.ts`, `browser` `browser.d.mts`, and
  a `types` branch only TypeScript reads (`import` `browser.d.mts`, a
  `require()` `index.d.ts`). `napi-zig artifacts` keeps `browser.d.mts`
  naming the flavour `browser.mjs` loads, and moves projects made before
  1.17 over where `.` and `browser.mjs` are still the generated ones. The
  1.16 re-exports (`<package>/<target>`, `/load`, `/wasm`, `/worker`) are
  checked to resolve through the main package in every mode.

## [1.16.0]

### Added

- **TypeScript declarations for the wasm packages' browser modules**
  (experimental, as the exports they describe). `./load`, `./wasm` and
  `./worker` have a `types` condition, and the browser entry a `.d.mts`
  next to it: `load(options?: LoadOptions): Promise<Addon>`, with
  `LoadOptions` listing what the loader takes (`wasm`, `wasi`, `context`;
  threaded also `worker`, `onCreateWorker`, `reuseWorker`, `memory`) and
  `Addon` the addon as its generated `.d.ts` describes it; the URL string
  of `./wasm`; a module without exports for `./worker`; and, with a
  bundler's module resolution, the default export of the browser entry.
  Each wasm package carries the declarations of its own build as
  `<name>.<target>.d.mts`: `napi-zig build` writes them next to the
  `.wasm` and `artifacts` copies them (falling back to the project's
  `index.d.ts`). The CLI's test type-checks a browser app's use of the
  packed packages (`cli/test/types/wasm-usage.ts`). New projects' workflow
  uploads the `.d.mts` with the binaries, and their `.gitignore` covers
  the generated browser modules.

- **The wasm packages' browser modules through the main package, for
  pnpm** (experimental). pnpm (and other strict package managers) lets an
  app import only its own dependencies; the wasm package is the main
  package's, so `<wasm package>/load` could not be imported without making
  it a dependency of the app as well. `napi-zig artifacts` now writes
  re-exports into the main package, `wasm/<target>/`, and adds them to its
  `exports` map (where missing; an `exports` that is not a subpath map is
  left alone) and `wasm` to its `files`: `<package>/<target>/load`,
  `/wasm` and `/worker` are the wasm package's exports, and
  `<package>/<target>` that flavour's browser entry. Bundlers resolve the
  wasm package from the re-export's real path, inside the main package,
  where pnpm links it. `--clean` drops those of a target no longer listed,
  and `publish` checks they are there. Run `napi-zig artifacts` again to
  get them; new projects' `.gitignore` covers `wasm/`.
  `zig build test-bundlers` now installs the packages as pnpm lays them out
  (the layout a real pnpm install gives them), checks that the apps cannot
  import the wasm packages, and builds the esbuild and Rollup apps through
  the re-exports; the docs use them for every setup.

- **Parcel** (2.16.4, pinned in `tests/bundlers`) in `zig build
  test-bundlers`: a production build and `parcel serve`, both flavours.
  Parcel copies the `.wasm` and bundles the thread worker that the
  loaders name with `new URL(..., import.meta.url)`, so the loaders need
  no change, but the browser entry's top-level await does not survive it:
  its dev server does not scope-hoist, and it turns module workers into
  classic ones unless every browser it targets runs module workers (by
  its tables, only Chromium's). So with Parcel the apps call `await
  load()` from `<package>/<target>/load`, with
  `"@parcel/resolver-default": { "packageExports": true }`, `"alias": {
  "buffer": false, "process": false }` (emnapi mentions both globals,
  which Parcel would otherwise polyfill or fail on) and, threaded,
  `"@parcel/bundler-default": { "minBundleSize": 100000000 }`: Parcel
  2.16 puts emnapi, shared by the app's worker and the thread workers, in
  a bundle of its own that the classic workers then fail to load ("Cannot
  find module"). A `.proxyrc.cjs` sends the isolation headers from
  `parcel serve`. Documented in "Bundlers" in `docs/API.md` and the
  webassembly page of the guide.

### Changed

- **`napi.InstanceData(T)` is stable** (experimental since 1.14): a
  release cycle without changes (`src/core/instance_data.zig` is as 1.14
  left it) and green CI. What 1.15 added stays experimental for another
  release: `napi.Latch(T)` / `napi.Channel(T)` (changed below),
  `napi_extends` with generator classes, and a wasm package's `./load`,
  `./wasm` and `./worker` exports.

- **Blocking waits on a JS thread fail with `error.WouldDeadlock`**
  instead of hanging: `napi.Latch(T).wait` / `timedWait`,
  `napi.Channel(T).sendWait` and `Receiver.nextWait` (experimental since
  1.15, where this was documented but not detected), as a
  `ThreadsafeFunction`'s `callWait` and `Pending.wait` already did. Whatever
  would end the wait - JS, a task's completion, a waker - may need the
  very thread that blocks, so they refuse at once, whether or not they
  would have had to wait (the mistake shows on every run, not only on
  the unlucky one); `get`, `send`, `poll`, `pollSend`, `next` and
  `task()` are the forms for that thread. A latch or channel is not tied
  to an env, so napi-zig now records each env's JS thread when the addon
  registers (its per-env state is made then rather than on first use).

- **A sync generator class's `next`, `return` and `throw` call
  `napi_get_cb_info` once again**, as before 1.15, which added a second
  call to find the receiver (and with it the generator's state) before
  decoding the arguments: they now decode from what the first call
  fetched. About 4% more items per second through `for...of` under
  Node.js 22 and Bun 1.4.5 (alternating builds in one process).
- **Benchmarks for iterators and generator classes**: `for (countTo(1000))`
  (`napi.Iterator`), `for (new CountGen(1000))` and `for await (new
  RangeGen(1000))` (generator classes) in `bench/`, with what they showed
  in `bench/README.md`; the result tables are not regenerated yet.

### Fixed

- **A task that cannot be made releases the handles it was to own.**
  When `napi.Async(T).spawn` could not allocate its task (out of memory;
  the promise rejects with `OutOfMemory`), the handles in its arguments
  that a task owns - a `napi.Latch` (so one reference leaked from every
  failed `Latch.task()`), a `napi.Channel` or its `Receiver`, a
  `napi.ReadableStreamReader` - were dropped without `deinit`. They are
  now released at once, as when the task ends: from the call to `spawn`
  on they are the task's whatever happens. `examples/async` checks it by
  failing each allocation of a call in turn (`failAllocation(n)` on its
  counting allocator) and comparing the live allocations afterwards.

- **Threaded WebAssembly no longer crashes Bun now and then.** The
  `examples/wasm-threads` suite (and the `async` suite built for wasm)
  occasionally died under Bun with `Segmentation fault at address 0x10`.
  The fault is in JavaScriptCore: growing a shared `WebAssembly.Memory`
  updates every instance that uses it, and while a worker that
  instantiated the module is being torn down, its instance can still be
  on that list after its memory object was freed. napi-zig's allocator
  grows the memory from any thread, and emnapi terminates a thread's
  worker as soon as the thread finishes (`spawnDetached`), so the two
  could meet. The reference loader `examples/wasm-threads/load.cjs` and
  the Node.js loader of threaded wasm packages the CLI generates now pass
  emnapi's `reuseWorker: true` under Bun (only there): a finished
  thread's worker is kept, unreferenced, for the next thread instead of
  being terminated. Run `napi-zig artifacts` again to regenerate a
  package's loader; a loader of your own needs the same option. Bun 1.4.4
  is affected as well as 1.4.5. See "Bun and threads" under WebAssembly
  in `docs/API.md`.

## [1.15.0]

### Added

- **The browser build through real bundlers.** `zig build test-bundlers`
  lays out the two wasm examples as the npm packages `napi-zig artifacts`
  makes, builds apps that use them with Vite (and serves them with its
  dev server), webpack, Rollup and esbuild - the versions pinned in
  `tests/bundlers/package.json` - and checks in Playwright's browsers
  that calls work: the `wasm32-wasi` package on a page, the
  `wasm32-wasi-threads` one in a worker of a cross-origin isolated page,
  with Async tasks on its pool and a thread-safe function. A new CI job
  runs it in Chromium. Vite (with `worker: { format: 'es' }`) and webpack
  take the browser entries as they are.

- **esbuild and Rollup, threads included** (experimental). They copy
  neither `new URL('./x.wasm', import.meta.url)` nor `new Worker(new
  URL(...))`, and the browser entry instantiates on import (the threaded
  one starting its workers at once), so there was no way to tell it where
  those files went. A wasm package now also exports `./load` (`load()`
  without an instance on import, in the new
  `<name>.<target>.browser-load.mjs`; the browser entry re-exports it),
  `./wasm` (the module, for an asset loader such as esbuild's `file`
  loader or `@rollup/plugin-url`) and, threaded, `./worker` (what each
  thread runs, to bundle as an entry point of its own); the threaded
  `load()` takes `worker`, the URL of that bundle. Run `napi-zig
  artifacts` again to get them. See "Bundlers" in `docs/API.md` and the
  webassembly page of the guide.

- **`napi_extends` with generator classes** (experimental): a generator
  class (`napi_iterator = .sync` / `.async`) can extend a class and be
  extended, which was a compile error. A plain class that extends a
  generator class inherits its protocol (the base's hooks run on the
  embedded base; the prototype chain reaches `Iterator.prototype` through
  the base's; a `next` or `throw` method of its own is a compile error, as
  it would replace the inherited member). A generator class that extends a plain class has `next`,
  `return`, `throw` and `[Symbol.iterator]()` / `[Symbol.asyncIterator]()`
  on its own prototype, whose parent is the base's prototype - a
  prototype has one parent and `instanceof Base` must hold - so
  `for...of` / `for await` work while the iterator helpers need
  `Iterator.from(...)`. A generator class that extends another of the same
  flavour (directly or through plain classes) runs its own hooks, which
  keep the base's item, final value and argument types; mixing flavours
  or changing those types is a compile error (the `.d.ts` would not
  type-check). Each generator class in a chain keeps its own iteration
  state (async: its own engine) in the instance, found through the class
  info rather than the instance box layout; an instance whose chain has an
  async generator class is released, with its most derived `deinit`, once
  it is collected and none of its engines is in a step. Examples:
  `Countdown`, `ScaledFib`, `EvenFib`, `TaggedFib`, `Ticker`,
  `NamedTicker`, `DoubleTicker` in `examples/class`.

- **`napi.Latch(T)` and `napi.Channel(T)`** (experimental): waiting for an
  event without registering wakers by hand. `Latch(T)` is a one-shot
  event with a value, set from any thread and awaited by a step or task
  that takes a `napi.Waker` (`poll`), a ready-made `Async(T)` (`task()`)
  or a blocked thread (`wait`, `timedWait`). `Channel(T)` is a bounded
  queue from any number of senders - `send` (`Full` when full),
  `sendWait` (blocks), `pollSend` (a step that waits for room) - to one
  receiver, which is the state of a `napi.AsyncIterator` or
  `napi.ReadableStream` as it is (`for await` over it), or read by a
  blocked thread (`nextWait`); values are deep-copied, and the iteration
  ends when the last sender goes or on `close()`. Both are
  reference-counted handles (`share`, `deinit`) that a task owns when
  spawned with one. `Gate`, `ticks` and `Mailbox` in `examples/async`
  show them, tested on Node.js, Bun, Deno and threaded WebAssembly.

### Changed

- **An `AsyncIterator` runs `deinit` once its iteration is over**, not
  when its JS object is collected: after `return()` (a `break` out of
  `for await`, a `ReadableStream`'s cancel), the end, an error or a
  `throw()` that ends it, as soon as no step is in flight (a step in
  flight at `return()`: when it finishes). Bun scans the stack
  conservatively, so an iterator left by `break` could stay reachable
  for good, and with it what its value held: a `napi.Channel` receiver
  whose producer threads then blocked in `sendWait` forever (seen as a
  flaky leak check on macOS). Items already read ahead are still handed
  out, later calls answer `{ done: true }` without the value, and the
  waker stays valid until `deinit` returns as before. An iterator dropped
  before its end is still released on collection. Async generator
  classes are unchanged: their value is the instance's.

- **Generator classes are stable** (`napi_iterator`, 1.12): 1.13 changed
  the async flavour's prototype, 1.14 left them alone, and their suites
  passed on every system, runtime and browser. Only `napi_extends` with
  them (above) is experimental.

### Fixed

- **A wait on a thread-safe call whose env goes away ends** (#44).
  `callWait`, and `start` followed by `Pending.wait` / `timedWait` /
  `poll`, waited forever when the callback's env (a worker that exits or
  is terminated) was torn down while a promise the callback returned
  was still pending, and the reply leaked. The env's teardown now
  settles every result it has yet to settle with `error.Closing` and the
  reply is freed once, also when the promise settles as the teardown
  runs. The same goes for a call still queued at teardown under a host
  that never runs it (Deno), and a call whose callback could not run
  because its worker was being terminated ends with `error.Closing`
  rather than `error.Unexpected`.

## [1.14.0]

### Added

- **`napi.InstanceData(T)`** (experimental; #35): a value of the addon's
  own per env - the main thread, each worker; on WebAssembly each
  instance - so that an addon never needs `napi_set_instance_data`.
  `get(env)`, `set(env, value)` (replaces, running the old value's
  `deinit`), `getOrInit(env)` (`T.init(env)` / `T.init()`, else the
  field defaults) and `take(env)`; each `T` has a slot of its own.
  `T.deinit(self)` or `deinit(self, env)` runs once at env teardown,
  newest value first, after other threads' late calls into the env have
  been stopped and before napi-zig frees its own state.

- **More CLI targets** (#34): `linux-arm-gnueabihf` (32-bit ARM, glibc),
  `linux-riscv64-gnu`, `win32-ia32` (32-bit Windows, for Node.js 22 and
  older), `freebsd-x64` and `android-arm64` (experimental). Each gets the
  npm `os` / `cpu` / `libc` fields Node.js reports (`arm`, `riscv64`,
  `ia32`, `freebsd`, `android`), `napi-zig targets` lists them with a note
  where one applies, and `build` / `artifacts` handle them like the others.
  Zig ships no Android libc, so `android-arm64` (API level 24, for
  Termux's Node.js) takes Bionic from the Android NDK named by
  `ANDROID_NDK_HOME` (or `ANDROID_NDK_ROOT` / `ANDROID_NDK_LATEST_HOME` /
  `ANDROID_NDK`) through a `zig build --libc` file the CLI writes. The
  generated `index.js` looks for `linux-arm-gnueabihf` on 32-bit ARM
  Linux (projects made before should copy that line from a new project);
  a CLI test runs it as every native target. CI cross-compiles the
  examples for all of them, `riscv64-linux-gnu`, `x86_64-freebsd` and
  `aarch64-linux-android` (with the runner's NDK) included.

### Changed

- **A foreign `napi_set_instance_data` is caught** (#35). napi-zig keeps
  its per-env state with `napi_set_instance_data`; an addon (or a C
  library it links) that called it replaced that state, and classes,
  `Captured` values and wakers misbehaved. Debug and ReleaseSafe builds
  now panic with an explanation when the env's instance data is not
  napi-zig's (a magic number checked on lookup); the declaration in
  `napi-sys` says not to call it, and `napi.InstanceData(T)` is the
  replacement.

- **CI runs the 32-bit and arm64 builds, not only compiles them** (#32).
  The test job adds `ubuntu-24.04-arm` and `windows-11-arm` (the whole
  suite, as `aarch64-linux-gnu` and `aarch64-windows-gnu`). A new
  `run-32-bit` job runs `zig build test-node test-node-dynamic` for
  `x86-windows-gnu` under a 32-bit Node.js 22 on `windows-latest`, and
  `zig build test-node` for `arm-linux-gnueabihf` under the official
  `linux-armv7l` Node.js through QEMU user mode (binfmt_misc, so the
  suites' child processes run through it too, and with
  `--max-old-space-size=1024` in `NODE_OPTIONS`, without which a 32-bit
  V8 under QEMU runs out of heap at start-up). The two Windows ones are marked
  `continue-on-error` until they have a record. riscv64, FreeBSD and
  Android are still only cross-compiled: GitHub has no such runners, and
  Node.js has no official riscv64 or Android binaries. CONTRIBUTING.md
  shows how to run the suites under QEMU locally.
- **The CI workflow of new projects** (#26) no longer uses the retired
  `macos-13` runner: every binary is still cross-compiled on the Linux
  runner, and the `darwin-x64` one is now tested with an x64 Node.js on
  `macos-latest` (Apple silicon, through Rosetta 2). Node.js 24 joins 20
  and 22 in the test matrix, and the workflow gets a top-level
  `permissions: contents: read` and a `timeout-minutes` on every job.
  Existing projects can copy `.github/workflows/ci.yml` from a new one.
- **CI** (#25): the test matrix adds Node.js 24 on Linux, macOS and
  Windows (next to 22, and 20 on Linux). Bun and Deno are pinned
  (`BUN_VERSION` 1.4.5, `DENO_VERSION` 2.9.6 in `ci.yml`) instead of
  `latest` / `v2.x`, so a runtime release can no longer turn CI red by
  itself; a weekly **Runtimes (latest)** workflow runs the suites against
  the newest releases to show when to bump them (CONTRIBUTING.md, "Runtime
  versions"), and Dependabot keeps the actions up to date. Every job of
  the CI, docs and release workflows has a `timeout-minutes`; the three
  workflows already had a top-level `permissions: contents: read` (from
  1.12.1).
- **`napi-zig publish` is resumable** (#33). Before uploading anything it
  asks the registry (`npm view <name>@<version>`, against the package's
  `publishConfig.registry` if it has one) which packages are already
  there, and skips them, so after a partial failure - a network error, a
  rate limit after some platform packages went out - running it again
  publishes the rest instead of failing on the first one. The main
  package still goes last, and only after every platform package
  published or was found; once everything is there, `publish` says so and
  does nothing. A "not found" (E404) means not published; any other
  failure of `npm view` stops before anything is uploaded. `--dry-run`
  checks the registry the same way.

- **An integer that is not safe is a `RangeError`** (#19). An integer
  parameter given a `number` beyond `Number.MAX_SAFE_INTEGER` (`2 ** 53`
  for an `i64`) threw `TypeError: expected an integer`, although the
  value is an integer. It now throws a `RangeError`: `9007199254740992 is
  not a safe integer; pass a bigint` where the type could hold it (a
  64-bit integer, which also takes a `bigint`), else `... does not fit in
  i32` like any other value out of range. A fraction, `NaN` or an
  infinity is still a `TypeError` (`expected an integer, got 1.5`).
- **A 0-terminated string refuses an embedded NUL** (#21). A JS string
  with a `\0` inside, converted to a `[:0]const u8`, reached Zig whole but
  0-terminated, so any C API it was handed to read it only up to the NUL.
  It now throws `TypeError: string contains a NUL character`. `[]const
  u8` keeps taking the whole string.
- **`.d.ts`: 64-bit integer parameters are `number | bigint`** (#23).
  `i64`, `u64`, `isize` and `usize` parameters (and nullable ones) have
  always taken a `bigint` as well as a safe-integer `number`, but the
  declarations said `number`, so TypeScript refused `addU64(5n, 6)`.
  Function, method and constructor parameters now say `number | bigint`;
  results, fields and nested values stay `number`.

### Fixed

- **Handles used after their worker was gone reached freed memory**
  (#35). A `napi.Captured` released - or a `ThreadsafeFunction` called,
  acquired or released, a `ReadableStreamReader` cancelled, a task's
  `napi.Waker` woken while its env tore down - from a native thread after
  the worker that owned it had exited or been terminated called
  `napi_call_threadsafe_function` on a thread-safe function the host had
  freed: Node.js aborted in `uv_mutex_lock` (reproduced with a worker
  that hands a `Captured`, a callback or a stream reader to a global and
  exits, then a thread that releases it). napi-zig now tracks which envs
  are alive by their serial: a teardown retires its env (in a cleanup
  hook, and in the instance data finalizer) before the host frees its
  thread-safe functions and waits for that env's calls in flight; a late
  `Captured.deinit` then only frees napi-zig's memory, a call (or
  `acquire`, or a reader's `cancel`) fails with `error.Closing`,
  `release` / `abort` do nothing and a wake does not post. A
  `Captured` handed back to JS in another env than its own now throws an
  `Error` instead of reading a reference of another env.

- **`napi-zig artifacts` ignored `--out-dir` and kept stale packages**
  (#27). It looked for the binaries next to `package.json` only, so after
  `napi-zig build --out-dir dist` every one was reported as not built; it
  now takes `--out-dir` (relative to the project, or absolute) as `build`
  does. A package under `npm/` for a target that is no longer in
  `napi.targets` (nor passed with `--target`) used to stay there and be
  published with the rest: `artifacts` now warns about it, `artifacts
  --clean` removes it together with its `optionalDependencies` entry, and
  `publish` refuses to run while one is there. Unknown `--target` ids
  fail before anything is written.
- **Timing-dependent async tests** (#28). Tests in `examples/async` that
  slept a few milliseconds and hoped the thread pool had got somewhere
  (`async_generator`, `threadsafe_return`, `cancel`) now wait for the
  state they need: `Inbox.parked()` (a step is parked), `spinning()` (a
  `spin` task is running) and the pool gate's run count, through
  `eventually(...)` / `collectUntil(...)` helpers with a generous deadline
  in the example's `load.mjs`. The late answer of the `askTimeout` test is
  held back until the wait has timed out instead of racing a 200 ms timer,
  and the pool-gate test now checks that every job parked (24 runs).

- **`napi.Record` read inherited keys** (#16). Converting an object to a
  `napi.Record(T)` listed its keys with `napi_get_property_names`, which
  walks the prototype chain, so `Object.create({ inherited: 1 })` gave a
  record with an `inherited` entry (and a value there that did not convert
  failed the call). Only the object's own enumerable string keys are read
  now, as documented - what `Object.keys` lists.
- **`.d.ts`: optional function types took `null` into their result**
  (#17). `?napi.Function(fn (i32) i32)` was declared `(arg0: number) =>
  number | null`, which TypeScript reads as a function returning
  `number | null`, so passing `null` failed under `tsc --strict`; the same
  held for arrays of optional functions and for `napi.Typed` function
  types. A function type that is a member of a union is now
  parenthesized: `((arg0: number) => number) | null`.
- **Tuples did not check the array's length** (#18). A JS array
  converted to a tuple (`struct { A, B }`) ignored extra elements, and a
  missing one came through as `undefined` and failed with an unrelated
  type error. Like a `[N]T`, a tuple now takes an array of exactly its
  length, else `TypeError: expected an array of length 2, got length 3`.
- **`f32` parameters overflowed to `Infinity`** (#20). A finite number
  beyond the range of `f32` (`1e39`) became `Infinity` without a word.
  It now throws `RangeError: 1e39 does not fit in f32`, as an integer
  out of range does; NaN and the infinities still pass unchanged (also
  for `f16`).
- **`napi.Date` methods failed obscurely on an Invalid Date** (#22). A
  `new Date(NaN)` argument reached Zig with `ms` NaN, and `seconds()`
  then hit illegal behaviour (a panic naming a float-to-int conversion,
  undefined in release builds). An Invalid Date is now refused where it
  is converted, with `RangeError: invalid date` (also for `?napi.Date`;
  nested values name their path), so a `Date` from JS always has a time.
  `Date.isValid()` and `Date.max_ms` are new, for dates made in Zig.
- **Converting a large array kept a handle per element** (#36). An array
  or slice converted to or from JS created a handle (or two) per element
  in the call's single handle scope, and the engine kept each handle's
  value - a boxed number, say - until the call returned: converting 4M
  numbers in took 26 bytes an element beyond the copy. Arrays longer than
  1024 elements are now converted a chunk of 1024 at a time, each in a
  handle scope of its own (from JS, when the element type holds no
  handles itself), so the memory stays flat: 8 bytes an element, the
  copy. Short arrays are unchanged; `zig build bench-handles` measures
  it, and `bench` has 1M-element rows.
- **A root file without `napi.module(@This())` built an addon Node.js
  could not load** (#24), with nothing but `Module did not
  self-register` to go on. The `.d.ts` step now stops the build: `error:
  napi-zig: src/lib.zig does not register the addon: add comptime {
  napi.module(@This()); }`. (`napi.module` leaves a marker in the object
  file the declarations are read from; an addon built with `.dts = null`
  is not checked.) `Addon.dts_step` is the step that writes the
  declarations.

## [1.13.0]

### Fixed

- **`napi.Async` results leaked when the signal aborted after the work
  ran** (#29). A task whose `AbortSignal` fired after its work function
  had returned, but before the result was converted, rejected with the
  reason and dropped the result without releasing it: a `napi.External`,
  a `napi.OwnedBuffer` or anything else that owns memory leaked (an audit
  saw 100 tasks made and 50 freed). Such a result is now released as a
  conversion would have handed it over: `napi.External`, `OwnedBuffer` and
  `ExternalString` free their memory, iterator and stream states and
  class instances returned by value run their `deinit`, and optionals,
  arrays, slices, plain structs, tuples and unions are walked for them. A
  type with its own conversion can take part with the (experimental)
  `napiAbandon` hook. `examples/async` counts allocations to check it.
- **Two napi-zig addons accepted each other's handles** (#30). The type
  tag of `napi.External(T)` came from `T`'s name alone, so two addons that
  both had a `Cursor` accepted each other's externals and read them with
  the wrong layout; iterators, async iterators and streams were tagged
  the same way. Every tag now also carries the addon: `addAddon` passes a
  hash of its `.name` (deterministic, so builds stay reproducible), and
  the shared tag of class instances gets it too. The repository builds
  `examples/basic` a second time as `basic_twin` and checks that each
  refuses the other's handles. Addons built with the same name share
  tags, as before; the `napi` module `build.zig` exports for addons wired
  up without `addAddon` uses an empty name.

### Changed

- **Conversion errors name the failing element or field** (#31). A value
  that fails to convert inside an argument now says where it is:
  `lines[1].at.x: expected number, got string` instead of `expected
  number, got string`. Elements of slices, arrays and tuples are `[i]`;
  struct fields, `napi.Record` entries and a union's tag or `value` are
  named (`["..."]` when not an identifier); `napi.Map` values are
  `["key"]` / `[n]` (else `[entry i]`) and keys `[entry i].key`. Only the
  `TypeError` / `RangeError` the conversion threw gets a path - a
  top-level argument's message is unchanged, and so is an exception a
  getter throws. Nothing is tracked on the way down: each level adds its
  step as the failure unwinds, so successful conversions cost the same
  (`zig build bench`: call overhead, objects in/out, array conversion and
  nested objects within run-to-run noise).
- **Async generator classes inherit `%AsyncIteratorPrototype%`.** It is
  found without running a script, as the prototype of the prototype of a
  `ReadableStream`'s async iterator (which the WHATWG streams standard
  defines so; Node.js, Bun, Deno, Chromium, Firefox), and checked to look
  the part; where it cannot be found the prototype inherits nothing, as in
  1.12. `napi_extends` with generator classes stays a compile error: a
  derived instance's box has another layout, through which the generator
  state would have to be found, and a prototype with a base class cannot
  also inherit `%IteratorPrototype%` (see ARCHITECTURE.md, item 31).
- **Stable:** `throw()` on `napi.AsyncIterator` (1.12), unchanged.
  Generator classes stay experimental for another release, since 1.13
  changes the async flavour's prototype.

## [1.12.2]

### Changed

- **Faster large strings.** A synchronous call's arena now keeps its heap
  memory (up to 1 MiB per env) for the next call in the same env instead
  of returning it: the default allocator maps blocks over 32 KiB straight
  from the OS, so every call with a large string or array argument paid
  for an `mmap` / `munmap` pair and fresh page faults: a 64 KiB string
  argument was read about 1.3x slower than by hand-written C, and 3x
  slower when ASCII; it is now on par. Strings returned to JS are created
  the way the engine copies fastest: pure ASCII as Latin-1, and large
  strings that are mostly not ASCII transcoded to Latin-1 or UTF-16 first
  (V8 decodes non-ASCII UTF-8 slowly), into a buffer the env keeps (up to
  1 MiB). Taking a 64 KiB string and returning one is 1.5x (Latin-1 text)
  to 2x (ASCII) faster on Node.js 22. On WebAssembly strings are still
  created from UTF-8. Invalid UTF-8 is still decoded by the engine (U+FFFD
  replacements, as before).
- **Cheaper thread-safe function calls with small arguments.** When a
  `ThreadsafeFunction`'s arguments are a few bytes of plain values
  (integers, floats, bools, enums; smaller than a pointer) and no result
  is waited for, `call` / `callBlocking` pass them in the call's data
  pointer instead of allocating a packet that the JS thread frees: about
  1.35x more calls per second from a native thread, close to
  hand-written C.
- `bench/`: napi-rs 3, new workloads (async tasks, thread-safe functions,
  large strings, class churn, nested objects, `Float64Array`, async
  iterators), median and best of several batches, `--json`, a table
  generator, and `zig build bench-bun`.

## [1.12.1]

### Added

- **Documentation site** (`website/`, VitePress, deployed to
  https://hunghg255.github.io/napi-zig/ by `.github/workflows/docs.yml`):
  a getting-started guide, a guide per topic, a migration guide from
  napi-rs, and pages generated from `docs/API.md`, `CHANGELOG.md`,
  `CONTRIBUTING.md` and `bench/README.md`; home and getting started also
  in Vietnamese.

### Fixed

- **Class accessors could crash on Node.js with a foreign receiver.** V8
  checks the receiver of a class method before native code runs, but not
  of a getter or setter, and napi-zig skipped its own type-tag check on
  Node.js for both. An object wrapped by another addon, handed to a field
  accessor or a `napi_accessors` getter or setter (directly, or with
  `Object.setPrototypeOf`), was read as a napi-zig instance and crashed
  the process. Accessor receivers are now always type-checked (a
  `TypeError`); methods keep the fast path.
- **`napi-zig build --all` published binaries tuned to the build
  machine.** The host platform was built for Zig's `native` target, so
  the template CI's linux-x64 package used the runner's CPU features
  (AVX-512) and libc. With `--target` or `--all` every target, the host's
  included, now gets an explicit triple (baseline CPU, glibc 2.28 for
  `*-gnu`); a plain `napi-zig build` stays native for local development.
- **`napi.Function(...).call` crashed for return types that allocate.**
  Every type with its own `fromNapi` was treated as allocation-free, so
  `call` handed `napi.Record`, `napi.Map`, `napi.Bytes`, `napi.Typed` of
  an allocating type and user hook types an undefined allocator. Those
  now need `callAlloc` (a compile error points to it); a hook type whose
  `fromNapi` never allocates can say so with `pub const napi_no_arena =
  true;`, as napi-zig's own handles (`napi.Value`, `napi.Function`,
  `napi.BigInt`, `napi.Date`, `napi.External`, buffer views...) do.
- **Failed Node-API calls lost their message.** `Env.check` asked whether
  an exception was pending before reading the last error info, which that
  call clears, so every failure threw "Node-API call failed" instead of
  e.g. "An array was expected" or "A bigint was expected" (Node.js, Bun,
  Deno). On WebAssembly, which cannot read the error info, the message is
  now Node.js's text for the status followed by the status, e.g. "An
  array was expected (napi_array_expected)".
- **Deno: bigints wider than 128 bits converted to wrong values.** An
  `i128` / `u128` parameter given e.g. `2n ** 130n` read `0n` on Deno,
  which does not report the words a bigint needs when the buffer is short.
  The width is now queried first: a `RangeError` on every runtime.
- **A non-exhaustive enum value without a name panicked.** Returning such
  a value aborted the process in `@tagName`. Unnamed values of a
  non-exhaustive enum (`enum(u8) { a, b, _ }`) now cross as their integer
  in both directions, named ones as strings as before; the `.d.ts` type
  is `'a' | 'b' | number`.
- **The CLI did not start on Node.js 18 and 20 before 20.15** (it
  imported `zlib.crc32`), although `engines` says `>=18.17`. It computes
  CRC-32 itself now. README, `docs/API.md` and CONTRIBUTING agree on the
  supported versions (18.17 and later; CI runs 22, and 20 on Linux).
- Release workflow: the verification job installs the test dependencies,
  so the TypeScript and WebAssembly tests run instead of being skipped; a
  manual run must start from the default branch; the publishing job pins
  npm 11 instead of `npm@latest`; workflows default to read-only
  permissions.

## [1.12.0]

### Added

- **Generator classes** (experimental): `pub const napi_iterator = .sync;`
  in a class struct makes its instances iterators. The struct's `next`,
  `ret` and `throw` are hooks behind `next(value)`, `return(value)` and
  `throw(error)`, and the class gets `[Symbol.iterator]()` returning
  `this`; its prototype inherits `%IteratorPrototype%`
  (`Iterator.prototype`), so `for...of`, spreading and the iterator
  helpers work on instances. Hooks are called like methods with at most
  one JS argument, converted before anything changes; `throw` may answer
  with an item, the end, an error or `napi.Outcome(.threw)`. Once done the
  hooks are not called again; without a `ret` / `throw` hook those calls
  close the generator (`throw` throws the value back). Results without a
  value are `{ done: true }`, as napi-rs's generators answer.
  `napi_iterator = .async` makes instances async iterators: the same
  calls return promises and the hooks run on the thread pool, one step at
  a time in request order, through the `napi.AsyncIterator` engine (`next`
  may take a `napi.Waker` and return `napi.Poll`); the instance is held
  while a step runs. The `.d.ts` declares the protocol members and
  `implements Iterator<Y, R, N>` / `AsyncIterator<Y, R, N>`. Generator
  classes cannot take part in `napi_extends` (JS subclasses work).
- **`throw()` on `napi.AsyncIterator`** (experimental): a `throw` hook in
  `Iter` receives the value (converted on the JS thread, e.g. a
  `napi.Captured`) as a step after the requests before it, and answers
  with an item, the end, an error or `napi.Outcome(.threw)` to reject with
  the value itself; without the hook the iteration ends and the promise
  rejects with the value itself.

### Changed

- `napi.ReadableStream` is stable (unchanged since 1.11, after a release
  of green CI).
- `return(value)` on a `napi.AsyncIterator` resolves `{ value, done: true }`
  with the value it was given (`undefined` before, whatever was passed).
  A `pub fn throw` in an `AsyncIterator`'s `Iter` is now its throw hook.
- The napi-rs compatibility suite passes 243 tests (from 214), with none
  left to port (from 30): all of `generator.spec` (24), two of
  `hidden-property` (the third asserts napi-rs's internal property, N/A),
  `CssStyleSheet` / `CssRuleList` (a `napi.WeakRef` to the parent
  instance), `extendsJavascriptError`, and `async-exit` (a minimal `fetch`
  over `std.Io.net` against the test's local HTTP server).
  `async-generator-gc` (skipped upstream except on macOS arm64) passes when
  run, so it is no longer marked as not ported; `type-tag`'s manual-wrap
  test exercises napi-rs's `wrap_and_tag` and is N/A.

## [1.11.0]

### Added

- **`napi.ReadableStream(Iter)`** (experimental): a Zig producer handed to
  JS as a `ReadableStream<Item>` that pulls it. `Iter` is an
  `napi.AsyncIterator`'s (`next` on the pool, `!?Item`, or
  `napi.Poll(?Item)` with a `napi.Waker`; optional `deinit`); fields
  `state`, `high_water_mark` (default 1: the chunks the stream queues
  ahead of its reader; 0: a step only while a `read()` waits) and
  `class` (another `ReadableStream` class to construct, e.g. a polyfill).
  The stream is made with `new ReadableStream({ pull, cancel }, {
  highWaterMark })`, so it works where `ReadableStream.from` does not
  (Node.js 20). `null` closes it, an error errors it, `cancel` ends the
  iteration like `return()` (a parked step is not run again); once the
  stream has ended it lets go of the iterator, whose `deinit` then runs
  on collection. A pull waiting for a step holds the stream, so whoever
  waits on it stays reachable.

### Changed

- Stable now (unchanged since 1.10, after a release of green CI):
  `napi_union`, `napi_members` for plain structs, the caller's stack on
  async rejections (`napi_async_stack_traces`), `napi.defineClass` /
  `napi.defineProperties` / `napi.Property` / `napi.bind`, and
  `napi_init`.
- The napi-rs compatibility suite passes 214 tests (from 209): the three
  `createReadableStream*` tests (and the erroring-stream regression test
  now drains real errored streams), `Option<T>` validation from `strict`,
  and references across two loads of the addon from `multi-env`. The
  `strict`, `multi-env` and `async-task-settle` files are classified test
  by test - most assert napi-rs's error texts or internals - so the tests
  not ported went from 87 to 30. The harness maps `web-streams-polyfill`
  to a subclass of the host's `ReadableStream`, and the manifest takes an
  explicit `pass` status.

## [1.10.0]

### Fixed

- **A duplex could hang when one side was collected.** A promise pending
  on one side of a `napi.Duplex` (a read waiting for a write's output, a
  write waiting for its turn behind a read) is settled by a step started
  from the other side, but only the side of the step in flight was held,
  so a garbage collection in between could take the waiting side - and
  everything awaiting it - and the promise never settled (seen as rare
  timeouts under Bun with the threaded WebAssembly build). The two
  underlying objects now hold each other, and the next step starts before
  the last one's side is let go.

### Added

- **`napi_union`** (experimental): `pub const napi_union = .{ .tag =
  "kind", .flatten = true };` in a `union(enum)` names the tag property
  (default `type`) and, with `.flatten`, puts the payload's fields next to
  it (`{ kind: 'click', x: 1, y: 2 }`) instead of under `value`. Both
  directions and the `.d.ts` (a discriminated union on the tag) follow it.
  Flattened payloads are plain structs (their defaults, optionals and
  `napi_members` apply) or `void`; anything else, or a payload field named
  like the tag, is a compile error.
- **`napi_members` for plain structs** (experimental): `.name` renames a
  field's key in both directions, `.writable` / `.enumerable` /
  `.configurable` set the attributes of the property made on output; the
  `.d.ts` marks non-writable fields `readonly`. Other options are compile
  errors.
- **Async rejections carry the caller's stack** (experimental): a
  `napi.Async` task records the JS frames of the call that starts it, and
  an error made as it settles (a Zig error; natively also an exception
  thrown while converting the result) gets them, so the rejection says
  where the call came from. Errors thrown by JS keep their own stack. Off
  by default (the capture costs about 4.5 us per task on V8 in a loop of
  trivial tasks); `pub const napi_async_stack_traces = true;` in the root
  turns it on.
- **Classes and properties defined at run time** (experimental):
  `napi.defineClass(env, name, constructor, properties)` and
  `napi.defineProperties(object, properties)` take `napi.Property` lists
  (`.method`, `.accessor`, `.value`, string or symbol keys, `.with()` for
  attributes and `static`), converted like exports. A property's functions
  can be bound to data (`napi.bind(env, value)`: memory the env owns,
  released with `D.deinit` at env teardown) that they take as their first
  parameter - closures, the Zig way.
- **`napi_init`** (experimental): `pub fn napi_init(env, exports) !void`
  in the root runs once per env after the declarations are exported, to
  add exports a declaration cannot name.

### Changed

- Stable now (unchanged since 1.9, after a release of green CI):
  `napi.ReadableStreamReader`, namespaces, `napi_constructor = false`, and
  the results of thread-safe function calls (`callWait`, `start` /
  `Pending`).
- An object that is not a `union(enum)`'s shape now fails with
  `expected an object (Union)` and a missing tag with `missing property
  'type' (Union)` (before: `expected object, got ...` and `expected
  string, got undefined`); a payload field of a flattened union names
  `Union.variant`.
- The napi-rs compatibility suite passes 209 tests (from 193) with no gap
  left (from 10): flattened unions, the caller's stack, run-time classes
  and closure accessors (all of `define-class-closure`), the module
  exports hook, and newly ported `type-tag` and `typed-array-input-gc`
  tests.

## [1.9.0]

### Added

- **`napi.ReadableStreamReader(T)`** (experimental): read a JS
  `ReadableStream` handed in, from Zig. As a parameter it locks the stream
  (`getReader()`); `next(alloc, waker)` in the work function of a polling
  `napi.Async` task starts one `reader.read()` at a time and returns
  `.pending` while it is in flight, then the chunk (converted as `T` on the
  JS thread, e.g. `napi.Bytes`), `null` at the end, or the stream's error
  as a `napi.Captured`, so the task rejects with that very error.
  `cancel(reason)` (any thread) and `cancelNow(env, reason)` (JS thread:
  the source's `cancel` has run when it returns, a synchronous throw is
  thrown) end the reader at once, even while a read that never settles is
  in flight; both return what `reader.cancel()` did, to poll or wait for.
  `share()` gives another handle; a task the reader is handed to owns it.
- **Namespaces** (experimental): `pub const napi_namespace = true;` in a
  pub struct exports it as a nested object of its declarations (functions,
  classes, constants, namespaces); `napi_namespace = someFn` makes the
  namespace that function. `napi_members` in a namespace renames members
  (`.name`). The `.d.ts` declares `export declare namespace`, with types in
  namespaces spelled qualified wherever they are used.
- **Factory-only classes** (experimental): `pub const napi_constructor =
  false;` makes `new` throw a `TypeError`; instances come from Zig. The
  `.d.ts` says `private constructor()`.
- `napi.Bytes` can be an argument or result of a thread-safe function call.

### Changed

- A thread-safe function call's returned value is followed as `await`
  follows it: a `then` getter that throws rejects the call (before, the
  value counted as not thenable), and a native promise is followed with
  `Promise.prototype.then` even if its own `then` was replaced.
- Stable now (unchanged since 1.8, after a release of green CI):
  `napi.Outcome`, `napi.Captured`, `napi_members`, `napi.External`, and the
  `napi.Waker` of a `napi.spawnOnPool` job. Thread-safe function results
  stay experimental for one more release because of the change above.
- The napi-rs compatibility suite passes 193 tests (from 173): the 18
  stream-reading tests and both namespace tests; its remaining gaps went
  from 31 to 10.

## [1.8.0]

### Added

- **Results of `ThreadsafeFunction` calls** (experimental): with a
  return type in the signature (`napi.ThreadsafeFunction(fn (u32) i64)`,
  `(arg0: number) => number | Promise<number>` in the `.d.ts`),
  `callWait(alloc, args)` blocks the calling thread until the callback has
  returned - or a promise or thenable it returned has settled - and gives
  an `napi.Outcome(R)`: `.returned` (converted on the JS thread, copied
  into `alloc`) or `.threw`. `start(args)` returns a `Pending` to `wait`,
  `timedWait` (`error.Timeout`), `poll` with a `napi.Waker` (an `Async`
  task can await JS without holding a pool thread) or drop. A result that
  does not convert counts as a throw of the conversion's `TypeError`;
  waiting on the JS thread returns `error.WouldDeadlock`.
- **`napi.Outcome(T)` and `napi.Captured`** (experimental): `Captured`
  holds any JS value (an exception keeps its identity, class, `cause` and
  own properties; primitives work too) so it can cross threads, is a
  parameter type, converts back to the very value, and is released from
  any thread. `Outcome(T)` as a function's or task's result rethrows
  `.threw`, so a promise rejects with exactly what JS threw.
- Zig error values convert to `Error` objects (`message` and `code`: the
  error name), so err-first thread-safe callbacks take `?anyerror`.
- **`napi_members`** (experimental): per-member keys and attributes of a
  class - well-known symbols (`.symbol = .iterator`, `.to_string_tag`,
  `.to_primitive`, `.has_instance`, `.dispose`, ...), `Symbol.for` keys
  (`.symbol_for = "key"`), other names (`.name`), and `.writable` /
  `.enumerable` / `.configurable` - for fields, accessors, static
  accessors and methods. The `.d.ts` shows `[Symbol.iterator]` members and
  `readonly` for non-writable fields; `Symbol.for` members are left out.
  Unknown members or options are compile errors; a runtime without the
  well-known symbol fails the class definition with
  `Symbol.<name> is not available in this runtime`.
  `napi.Symbol.WellKnown` gains `dispose` and `async_dispose`.
- **`napi.External(T)`** (experimental): an opaque, type-tagged handle to
  a native value; externals of another type (or another addon) are
  refused with a `TypeError`, `T.deinit` runs when it is collected, and
  the `.d.ts` brands it `ExternalObject<'T'>`.
- `napi.spawnOnPool` accepts a job that takes a `napi.Waker` and returns
  `napi.Poll(void)`: it parks instead of holding a pool thread
  (experimental).
- The CLI's `artifacts` points a generated `browser.mjs` at `wasm32-wasi`
  if it is in `napi.targets`, else at `wasm32-wasi-threads` (a line
  edited by hand is left alone).

- `napi.createFunction(env, name, func)`: a JS function made at run time
  from a Zig function, with the same argument conversion, injected
  parameters and error handling as an exported function.
- `napi.c` declares the Node-API functions it lacked: `napi_run_script`,
  `napi_get_value_string_latin1` / `_utf16`, escapable handle scopes,
  `napi_get_all_property_names`, `napi_get_prototype`,
  `napi_has_own_property`, `napi_delete_property` / `_element`,
  `napi_has_element`, `napi_create_array`, `napi_coerce_to_object`,
  `napi_object_seal`, `napi_add_finalizer`, data views, detached array
  buffers, `napi_get_threadsafe_function_context`, `napi_fatal_exception`,
  `node_api_create_syntax_error` / `node_api_throw_syntax_error`,
  `node_api_get_module_file_name`, `node_api_symbol_for`,
  `node_api_create_property_key_*`, `node_api_create_buffer_from_arraybuffer`.
- `examples/napi-rs-compat` and `zig build test-napi-rs-compat`: napi-rs's
  example test suites (copied, MIT) run against a napi-zig implementation
  of the same JS API, with the results and the gaps found in its README.
  Running it found most of the above; it now passes 173 of the copied
  tests (126 before 1.8), and its README lists the remaining gaps.

### Changed

- **Stable**: `napi.Poll` / `napi.Waker` for the work function of a
  `napi.Async` task, and the CLI's browser/bundler entries of the wasm
  packages (ES module loaders, `exports` maps, memory bounds read from the
  module), unchanged since 1.7.

### Fixed

- A string argument longer than about 250 bytes was truncated when the
  first 256 bytes ended inside a multi-byte UTF-8 character (Node-API only
  writes whole characters, so the short-string buffer was not full and the
  string looked complete).

## [1.7.0]

### Added
- **`napi.Poll` for `napi.Async`**: a work function may take a
  `napi.Waker` (injected like the allocator and `napi.CancelToken`) and
  return `napi.Poll(T)` or `!napi.Poll(T)`. `.pending` gives the pool
  thread back; the task is parked and runs again (same arguments, same
  arena) after `waker.wake()` from any thread, so any number of tasks can
  wait for external events whatever the size of the libuv or wasm pool.
  A wake during a run is not lost; a parked task keeps the process alive;
  aborting its `cancelOn` signal rejects it at once with `signal.reason`
  without running it again. A task's waker may be called even after the
  task settled (wakers of tasks are pooled per env and never freed, so a
  late wake is ignored or spurious). Examples: `latchWait`/`latchText`,
  `selfWakeAsync`/`threadWakeAsync` in `examples/async` (also on threaded
  wasm, and in a child with `UV_THREADPOOL_SIZE=2`), `gateWait` in
  `examples/wasm-threads` and in the Chromium page. Compile errors for
  `Poll` without a `Waker`, a `Waker` without `Poll`, and
  `napi.Async(napi.Poll(T))`. (Experimental.)
- **Browser/bundler entry of the CLI's wasm packages**:
  `<name>.<target>.browser.mjs` fetches the `.wasm` through
  `new URL('./<file>.wasm', import.meta.url)`, instantiates it through
  emnapi on import (`export default`) and exports `load(options)`; the
  threaded one starts its threads as module workers
  (`<name>.<target>.browser-worker.mjs`) and needs a cross-origin isolated
  page. A minimal browser WASI (console, clocks, random bytes) is built
  in. The wasm packages get a `browser` field and an `exports` map
  (`node` -> the CommonJS loader, `browser` / `import` -> the ES module);
  new projects get `browser.mjs` and an `exports` map with Node.js still
  on `index.js`. Tested in Chromium (unbundled) by the browser harness.
  (Experimental.)
- `cli/lib/wasm-memory.mjs`: reads the limits of a module's `env.memory`
  import from its binary (min, max, shared, memory64, page size).
- The example `async` counts the live allocations of `napi.allocator`
  (`liveAllocations()`), for leak checks.

### Changed
- **Stable**: `napi.Poll` / `napi.Waker` for `AsyncIterator` (`next`) and
  `Sink` (`write`, `close`), and a concurrent duplex's `close` that waits,
  unchanged since 1.6.
- The wasm loaders - the reference `examples/wasm-threads/load.cjs` and
  the ones `napi-zig build` writes - size the shared memory from the
  module's own import instead of assuming `addAddon`'s defaults.
  `{ initialMemory, maxMemory }` and `"napi": { "wasm": ... }` are now
  optional overrides.
- `Async`'s `start` listens to the `AbortSignal` before queuing the
  task, so a failing listener can no longer free a task that is already
  on the threaded-wasm pool.

## [1.6.0]

### Added
- **`napi.Poll` for `AsyncIterator` and `Sink`**: an async iterator's
  `next(self, [allocator,] waker) !napi.Poll(?Item)` and a sink's
  `write(self, [allocator,] waker, chunk) !napi.Poll(void)` may return
  `.pending` and give their pool thread back until `waker.wake()`, like
  the concurrent duplex; `close(self, [allocator,] waker) !napi.Poll(void)`
  may wait too (a flush), in a sink and in a concurrent duplex.
  `return()` ends a parked iterator step, and collecting an iterator ends
  a parked read-ahead step nobody waits for; `writer.abort()` ends a
  parked write or close at once. Examples: `Feed` (an async iterator fed
  from JS or another thread) and `Outbox` (a sink whose writes wait for
  room and whose close waits for the flush) in `examples/async`, also run
  on threaded WebAssembly, with more waiting iterators and sinks than
  pool threads, also in a process with `UV_THREADPOOL_SIZE=2`.
  (Experimental.)
- **WebAssembly packages in the CLI**: `napi-zig build` writes a wasm
  target's loader next to the `.wasm` (`<name>.<target>.cjs`, plus a
  worker script when threaded), `napi-zig artifacts` lays out
  `npm/wasm32-wasi[-threads]/` - the `.wasm`, the loader as `main`,
  emnapi as dependencies, installable on every platform - and `publish`
  checks it; the generated `index.js` loads the native binary for the
  platform if there is one, then `wasm32-wasi-threads`, then
  `wasm32-wasi`. `"napi": { "wasm": { "initialMemory", "maxMemory" } }`
  matches the threaded loader to changed memory bounds. An end-to-end
  test builds, packs, installs and loads the packages under Node.js.
- Compile errors for misuse of `napi.Poll` in async iterators and sinks
  (`Poll` without a `Waker`, a `Waker` without `Poll`, a `close` that
  produces a value).

### Changed
- **Stable**: steps of a concurrent duplex that wait without a thread
  (`napi.Poll`, `napi.Waker`), unchanged since 1.5, and the CLI's
  `wasm32-wasi` / `wasm32-wasi-threads` target ids.
- A write or close in flight - running or parked - when a stream is torn
  down by an error, `writer.abort(reason)` or `readable.cancel(reason)`
  rejects with that reason when it fails or is cut short, rather than
  with a generic `Aborted` error or the error the step returned once the
  teardown woke it. A queued write of a transform whose readable side was
  cancelled rejects with the cancel reason instead of `ReadableCancelled`.
- `napi-zig targets` notes the wasm targets as "any platform, through
  emnapi" instead of "experimental".

### Fixed
- `writer.abort()` on a concurrent duplex whose write was blocked (or
  parked) waited forever: the WHATWG streams only call the sink's `abort`
  once the write in flight is over, and the write only ended when `abort`
  woke it. The engine now tears the stream down as `abort()` is called
  (through the controller's `signal`).

## [1.5.0]

### Added
- **Stream steps that wait without a thread**: a concurrent `napi.Duplex`'s
  `next` and `write` may take a `napi.Waker` and return `napi.Poll(...)`
  - `.pending` after arranging for `waker.wake()` to be called from any
  thread. The step gives its pool thread back and runs again when woken,
  so any number of streams can wait at once, whatever the size of the
  pool; the blocking form is unchanged. Wakes that race a step are not
  lost; a parked step keeps its stream and the process alive; error,
  abort and cancel end parked steps. Examples: `channel()` in
  `examples/async` (also tested with more parked reads and writes than
  pool threads, in a process with `UV_THREADPOOL_SIZE=2`), `mailbox()` in
  `examples/wasm-threads` (six parked reads on its two-thread pool, also
  in the browser). (Experimental.)
- The native examples' own test suites run against WebAssembly builds:
  `basic`, `class` and `buffer` on `wasm32-wasi`, `async` on
  `wasm32-wasi-threads`, under Node.js, Bun and Deno (`test-wasm`,
  `test-bun`, `test-deno`).
- `test-electron` loads the Electron example built with every host
  binding - dynamic, import (delay-loaded from `electron.exe` on Windows)
  and off Windows the delay-loaded testing build - in Electron's main,
  renderer and utility processes; the example reports `binding()`. CI's
  Electron job fails instead of skipping without Electron.
- Compile errors for misuse of `napi.Poll` (outside a concurrent duplex,
  without a `napi.Waker`).
- `tests/run.mjs` and `tests/runtime.mjs` take `--env=NAME=value`.

### Changed
- **Stable**: the concurrent duplex (`napi_duplex = .concurrent`,
  `napi.DuplexMode`), the shared `interface X<T>` of generic classes, the
  delay-loaded import binding on Windows, and the **WebAssembly targets**
  (`wasm32-wasi` through emnapi, threaded `wasm32-wasi`, the reference
  loaders) with the limitations listed in `docs/API.md`. The CLI's
  `wasm32-wasi` target ids stay experimental: its packaging and generated
  `index.js` handle native binaries only.
- A failed Node-API call on WebAssembly names its status
  (`Node-API call failed (napi_invalid_arg)`).

### Fixed
- `napi.Iterator` and `napi.AsyncIterator` failed under emnapi, which
  rejects `[Symbol.iterator]` as a function name; those functions are
  anonymous on WebAssembly.
- On WebAssembly, what a call wrote into a `Buffer`, `ArrayBuffer` or
  `TypedArray` argument was lost (emnapi hands native code a copy); it is
  copied back when the call returns.
- Under Deno, a threaded wasm addon's pending `Async` did not keep the
  event loop alive (Deno ignores emnapi's referenced `MessagePort`): the
  process could exit, or a test fail, before the promise settled. The
  reference loaders keep Deno's loop alive with a timer while work is
  pending.

## [1.4.0]

### Added
- **Concurrent, socket-style `napi.Duplex`**: `pub const napi_duplex =
  .concurrent;` in the value type runs a read step and a write (or close)
  step at the same time, so `next` may block until input arrives and
  `write` may block for room; `null` from `next` ends the readable side,
  `close` is a half-close, backpressure is per side (the readable side
  reads on demand by default), and on an error, abort or cancel `abort`
  runs at once on the JS thread to wake blocked steps. `napi.DuplexMode`
  names the two modes. Examples: `pipe()` in `examples/async`,
  `loopback()` in `examples/wasm-threads` (also run in the browsers).
  (Experimental.)
- **A shared interface for generic classes**: the exported instantiations
  of a type function also get `export interface Stack<T>` in the `.d.ts`
  - the instance members every instantiation agrees on, in terms of the
  type parameters (named as in the type function) - and each class
  `implements Stack<number>` etc. (Experimental.)
- `AddonOptions.delay_load`: builds the Windows delay-load path on other
  platforms (a testing aid; the example suites run against it).
- `napi.sys.binding` (`.import`, `.delay_load`, `.dynamic`).
- `zig build test-unit` cross-compiles addons for x86_64, aarch64 and x86
  Windows and checks that their PE images import nothing from `node.exe`
  (`tests/pe_imports`, with a control that does).
- The basic example loads its addon from a renamed copy of the host
  executable, under every binding and runtime.

### Changed
- **Import binding on Windows is delay-loaded**: the addon no longer links
  an import library naming `node.exe`; each Node-API function is resolved
  on its first call from the executable that loads it (`node.exe`,
  `bun.exe`, `deno.exe`, ...) or `node.dll` / `libnode.dll`, the effect of
  node-gyp's delay-load hook. Import-bound addons now load under Bun, Deno
  and renamed hosts on Windows; a function the host lacks fails when
  called, with an error naming it, instead of failing the load.
  (Experimental; the mechanism, not the `.import` option.)
- **Stable**: `napi.Sink`, `napi.Duplex` (transform mode),
  `AsyncIterator.read_ahead`, `napi.Bytes`, `napi.spawnOnPool`,
  `napi.Typed`, generic classes, `napi_static_accessors`, and Bun and Deno
  as runtimes, after a release of green CI.
- CI requires the Bun and Deno jobs on macOS and Windows and the Firefox
  and WebKit browser jobs (no more `continue-on-error`); `test-bun` and
  `test-deno` run the import-bound builds on Windows too.
- `napi.ExternalString` with `.napi_version = 10` checks the host for the
  function under delay loading instead of assuming it.

### Fixed
- A stream step in flight held its stream only weakly, so code awaiting
  a `Sink`, `Duplex` or one of their sides - reachable only through the
  stream - could be garbage collected mid-step, leaving its promise
  pending forever. The side a step will settle is now held until the step
  is over; an abandoned stream with no step in flight is still collected.

## [1.3.0]

### Added
- **Bun and Deno** (experimental): `zig build test-bun` / `test-deno` run
  every example suite - native with both host bindings, and both wasm
  examples - under the runtime's own `node:test` runner
  (`tests/runtime.mjs`; skipped when the runtime is absent), and a CI job
  runs them on Linux, macOS and Windows. A support matrix with the known
  differences is in `docs/API.md`.
- **`napi.Sink(S)`**: a Zig value with `write` (optional `close`, `abort`,
  `deinit`) as a `WritableStream`; writes run on the thread pool one at a
  time, `high_water_mark` bounds the queue. (Experimental.)
- **`napi.Duplex(D)`**: `write` plus `next` as a `{ readable, writable }`
  pair for `pipeThrough` / `Duplex.fromWeb`; a slow reader holds back the
  writer, and errors, abort and cancel cross over. (Experimental.)
- **Read-ahead for `napi.AsyncIterator`**: `.read_ahead = n` lets the
  producer run up to `n` items ahead in a bounded buffer and pause when
  it is full. (Experimental.)
- `napi.Bytes`: owned bytes from a string, typed array or `ArrayBuffer`.
- `napi.spawnOnPool(env, func, args)`: a fire-and-forget job on the
  `Async` pool - on threaded wasm, `ThreadsafeFunction` jobs no longer
  need a Web Worker each.
- **`napi.Typed(T, "ts type")`**: custom TypeScript types for
  `napi.Value` and any other convertible type; exported, a type alias.
- **Generic classes**: exported instantiations of a type function are
  classes named after their declaration (`pub const IntStack =
  Stack(i32);`), with parameter names and docs from the type function.
- **Static getters and setters**: `pub const napi_static_accessors`.
- Browser tests on **Firefox and WebKit** besides Chromium
  (`NAPI_ZIG_BROWSERS` picks); CI runs all three.
- The wasm examples run their streams and pooled jobs in Node.js and in
  the browser.

### Changed
- `AsyncIterator` steps are scheduled from the JS thread: concurrent
  `next()` calls queue instead of spinning on pool threads, and `deinit`
  always runs on the JS thread.
- Class methods check their receiver's type tag on hosts that call native
  methods with any `this` (Bun, Deno, emnapi); Node.js and Electron keep
  relying on V8's own check.
- Class constructors and error messages use the class's export name.

### Fixed
- A class constructor called without `new` under Deno wrapped `this`
  (Deno reports `undefined` as `new.target`); it now throws a `TypeError`.
- `ArrayBuffer` / `TypedArray` results were empty on WebAssembly (emnapi
  keeps their contents outside wasm memory; they are synced now).
- The wasm loaders work with Bun's `node:wasi` (no `initialize`).
- `tests/browser/run.mjs` no longer hangs when a browser fails to launch.
- A class exported under another name than its struct's
  (`pub const Public = Impl;`) was declared as `class Impl` in the
  `.d.ts`, which does not match the export; it is `class Public` now.

## [1.2.0]

### Added
- **`napi.AsyncIterator(Iter)`**: a Zig iterator whose `next` runs on the
  thread pool, consumed with `for await`; it also feeds
  `stream.Readable.from` and `ReadableStream.from`.
- **`napi.Symbol`** (create, `Symbol.for`, description, well-known symbols)
  and `Value.getProperty` / `setProperty` / `hasProperty` for keys of any
  type.
- **`napi.WeakRef`**: a weak reference whose `deref()` yields `?Value`.
- **`napi.ExternalString(u8 | u16)`**: Latin-1 / UTF-16 string results
  shared with the engine through Node-API 10, copied where that is not
  available.
- **A thread pool for `Async` on threaded WebAssembly** (bounded,
  `pub const napi_wasm_pool_size`, default 4); tasks cancelled while queued
  never run.
- Browser tests: both WebAssembly examples run in headless Chromium
  (`zig build test-browser`), the threaded one in a worker of a
  cross-origin isolated page.
- Electron tests: the Electron example is loaded in the main process, a
  renderer and a utility process of a real Electron on Linux, macOS and
  Windows (`zig build test-electron`).

### Changed
- **TypeScript declarations are generated for the addon's target** instead
  of the build machine: the type model is computed inside an object file
  compiled for the target and read back by a host tool. Root files with
  platform-specific code, signatures that depend on the target, and
  `imports` that pin a target now work, and cross-compiled addons get the
  types of the platform they are built for.
- On threaded WebAssembly `Async` no longer starts one thread per task.

### Fixed
- A malformed line in the generated `node.def` (the Windows import library
  lacked `node_api_create_property_key_utf8`).

## [1.1.1]

### Changed
- Releases are published with npm Trusted Publishing (OIDC) from
  `release.yml`; no npm token is stored in the repository.
- The Release workflow can be started by hand and creates the tag itself.

## [1.1.0]

### Added
- **Threads on WebAssembly.** Targeting `wasm32-wasi` with the `atomics`
  feature (CLI target `wasm32-wasi-threads`) builds a threaded module in
  which `napi.Async`, `napi.ThreadsafeFunction` and `std.Thread` work, with
  an emnapi loader in `examples/wasm-threads`. Experimental.
- `napi.spawnDetached(func, args)`: fire-and-forget threads that are also
  safe on wasi-threads, and `napi.thread_config` for threads you join.
- **`napi-sys` module**: the raw Node-API declarations, importable on their
  own (`@import("napi-sys")`) and exposed as `napi.sys`.
- Dynamic host binding finds Node-API in any loaded module of the process
  (`K32EnumProcessModules` fallback), reports where it was found
  (`sys.hostSource()`), and turns a function the host lacks into an error
  that names it instead of a crash.
- `examples/buffer` shows explicit SIMD for hot loops over large buffers;
  the benchmark's 64 KiB buffer workload is now 1.5x faster than
  auto-vectorized C.
- Community files: `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`,
  issue and pull request templates, `CODEOWNERS`, `.editorconfig`.

### Changed
- **The CLI is published as `@hunghg255/napi-zig-cli`** (the `@napi-zig`
  scope is not available on npm). The command is still `napi-zig`;
  generated projects depend on the new name. Earlier entries keep the old
  name; it was never published.
- **Repository layout.** The library is organised in layers under `src/`
  (`sys`, `core`, `convert`, `types`, `async`, `binding`, `typegen`); the
  build helper moved to `build/addon.zig`; the single showcase example was
  split into `basic`, `class`, `async`, `buffer`, `electron`, `wasm` and
  `wasm-threads`; shared test tooling lives in `tests/`. Nothing changes for
  users: `@import("napi")`, `napi.addAddon` and the CLI are as in 1.0.
- `host_binding = .dynamic` is now part of the stable API.
- `napi.Buffer` parameters cost one Node-API call instead of two.

### Deprecated
- `napi.c` is now an alias of `napi.sys`. It keeps working.

### Migration notes
- Code that imported napi-zig's source files by path (never part of the
  public API) must follow the new paths, e.g. `src/c.zig` is now
  `src/sys/sys.zig`.
- The optional development dependencies moved from `examples/basic` and
  `test/wasm` to one `package.json` at the repository root: run
  `npm install` there.

## [1.0.0]

First stable release. The 0.x entries below were development milestones on
the way here and were not published separately.

### Added
- `docs/API.md`: the public API, split into stable and experimental parts.
- Benchmarks against hand-written C, napi-rs and plain JS (`zig build bench`).
- npm metadata for `@napi-zig/cli`, a programmatic entry point, and release
  workflows. The Zig package is consumed with
  `zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.0.0`.

### Changed
- Conversions take one Node-API call on the success path; short strings are
  read through a stack buffer; synchronous calls allocate from the native
  stack first. Call overhead is now within about 20% of hand-written C.
- The repository's development build steps are skipped when napi-zig is used
  as a dependency.

## [0.4.0]

### Added
- `host_binding = .dynamic`: Node-API functions are resolved in the host
  process at load time, so addons work under Electron and renamed hosts
  without a Windows import library.
- Experimental `wasm32-wasi` target for emnapi.
- CLI: `publish` (with `--dry-run`), `darwin-universal` binaries (fat Mach-O
  written directly, no `lipo` needed), `wasm32-wasi`, `--dynamic-host`.
- GitHub Actions workflows for this repository and for generated projects.

### Changed
- `src/c.zig` is now a signature table plus generated call wrappers
  (`tools/gen_c_wrappers.py`).

### Fixed
- Instance boxes on 32-bit targets, where the header could be laid out
  after the value.

## [0.3.0]

### Added
- `napi_accessors`: computed properties with getters and setters.
- `napi_extends`: class inheritance by composition, with a real JS prototype
  chain.
- Returning `*T` yields the existing JS object; `napi.Reference(T)` keeps an
  instance alive from Zig; `deinit` may take a `napi.Env`.
- `napi.Iterator(Iter)`: Zig iterators as lazy JS iterables.
- `Async(T).cancelOn(signal)` with `napi.AbortSignal` and `napi.CancelToken`.
- `Env.addCleanupHook` / `removeCleanupHook`.

## [0.2.0]

### Added
- `napi.OwnedBuffer` (zero-copy output), `napi.Date`, `napi.Record(T)`,
  `napi.Map(K, V)`.
- `napi.Promise(T)` (accepts promises, thenables and plain values; `then`)
  and `napi.Deferred(T)`.
- Compile errors for unsupported signatures name the exported function or
  method and the offending type.
- Unit test checking every declared Node-API symbol against the upstream
  `.def` file.

## [0.1.0]

### Added
- Core: comptime-derived bindings for functions, classes, structs, enums,
  tagged unions, tuples, optionals, slices, strings, buffers and typed
  arrays; error unions as JS exceptions.
- `napi.Async(T)` and `napi.ThreadsafeFunction`.
- `addAddon` build helper with cross-compilation and TypeScript declaration
  generation (parameter names and doc comments recovered from the source).
- `@napi-zig/cli`: `new`, `build`, `artifacts`.
