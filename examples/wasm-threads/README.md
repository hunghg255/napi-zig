# Threads on WebAssembly

Build an addon for `wasm32-wasi` **with the `atomics` and `bulk_memory` CPU
features** and `napi.addAddon` produces a threaded module: shared memory,
[wasi-threads](https://github.com/WebAssembly/wasi-threads), no libc.

```sh
zig build                      # build.zig sets the target and features
node --test                    # needs @emnapi/core, @emnapi/runtime, @emnapi/wasi-threads
```

From another project: `zig build -Dtarget=wasm32-wasi -Dcpu=baseline+atomics+bulk_memory`
or `napi-zig build --target wasm32-wasi-threads`.

What works, with the same source as a native build:

| | How it runs here |
| --- | --- |
| `napi.Async(T)` | a bounded thread pool (4 threads by default, `pub const napi_wasm_pool_size` in the root file); further tasks wait in a queue. Completion is delivered to the JS thread through a thread-safe function. `cancelOn(signal)` and `CancelToken` work; a task cancelled while queued never runs. |
| `napi.ThreadsafeFunction` | callable from any wasm thread |
| `napi.spawnDetached(f, args)` | fire-and-forget threads (see below) |
| `napi.spawnOnPool(env, f, args)` | a fire-and-forget job on the `Async` pool: no new thread - here, no new Web Worker - for short jobs that report through a `ThreadsafeFunction` (`countdownPooled`) |
| `napi.Sink`, `napi.Duplex`, `AsyncIterator` | every step on the pool (`upperStream`) |
| concurrent `napi.Duplex` (`napi_duplex = .concurrent`) | a read and a write step at the same time on two pool threads, blocking on `memory.atomic.wait32` (`loopback`); `abort` runs on the JS thread, where the example only takes a spin lock, never waits. With `napi.Poll` / `napi.Waker` (1.5) steps wait without a thread: six `mailbox()` reads park at once on the pool's two threads |
| `napi.AsyncIterator` with `napi.Poll` (1.6) | `Bell.rings(n)`: `next` waits for `ring()` without a thread; six iterators park at once on the pool's two threads, and `return()` ends a parked step |
| `napi.Async` with `napi.Poll` (1.7) | `gateWait(signal)`: the work function returns `.pending` until `gateSet(value)`; ten tasks park at once on the pool's two threads, and aborting a parked one rejects it with the reason |
| `std.Thread.spawn(napi.thread_config, f, args)` + `join()` | threads you manage yourself |

`load.cjs` and `worker.cjs` are a complete loader: the first creates the
shared memory - with the bounds it reads from the module's import of
`env.memory` - and starts a `worker_threads` worker (running the second) for
every wasm thread. The CLI generates the same loader for a
`wasm32-wasi-threads` package, plus an ES module and a module-worker script
for browsers and bundlers.

## Things to know

- **Do not `detach()` a thread.** A detached wasi thread frees its own
  stack while running on its creator's stack. Use `napi.spawnDetached`
  (which joins finished threads lazily) or `join()`.
- **The pool is napi-zig's own.** emnapi's pool is a C library built on
  pthreads, which Zig's bundled wasi-libc only stubs out, so `Async` uses a
  small pool on `std.Thread` and wasm atomics (`src/async/wasm_pool.zig`).
  Pool threads are started on demand and then stay; each wasm thread is a JS
  worker with its own module instance.
- **Memory bounds are fixed at link time** (`wasm_initial_memory`,
  `wasm_max_memory` in `addAddon`, 32 MiB / 1 GiB by default); the loader
  must create the shared memory with compatible bounds. `load.cjs` reads
  them from the module (from 1.7; `WebAssembly.Module.imports()` does not
  report limits, so it parses the import section) and takes
  `{ initialMemory, maxMemory }` in bytes as overrides.
- The standard library has no allocator for threaded wasm, so napi-zig
  ships one (`src/core/wasm_heap.zig`) and installs it as the page allocator.
- Each `load()` is an instance of its own, with its own memory: a worker
  thread that loads the addon shares no Zig globals with the main thread.
- Stable from 1.5. Tested on Node.js, Bun and Deno and in headless
  Chromium, Firefox and WebKit with emnapi 1.x; besides this example, the
  repository runs the full suite of the native `async` example (`Async`,
  cancellation, promises, `ThreadsafeFunction`, async iterators, `Sink`,
  `Duplex` in both modes) against a threaded wasm build. The limitations
  of [the single-threaded target](../wasm/README.md) apply here too.
- Deno does not count emnapi's referenced `MessagePort` as keeping the
  event loop alive, so `load.cjs` uses a timer there while work is
  pending; a loader of your own needs the same.
- Under Bun, terminating a worker that instantiated the module while
  another thread grows the shared memory can crash the process (a
  JavaScriptCore bug), and emnapi terminates a thread's worker when the
  thread finishes, so `load.cjs` passes `reuseWorker: true` there: the
  worker waits, unreferenced, for the next thread. A loader of your own
  needs the same.

## In the browser

`tests/browser/` in the repository is a working browser setup
(`zig build test-browser` runs it with Playwright):

- the page must be **cross-origin isolated** (`Cross-Origin-Opener-Policy:
  same-origin`, `Cross-Origin-Embedder-Policy: require-corp`), or there is
  no `SharedArrayBuffer`;
- load the addon **in a Web Worker**, not on the page: a threaded module
  occasionally has to wait, which the main thread of a page may not do;
- workers cannot start while their creator is busy, so let emnapi keep some
  ready: `reuseWorker: { size: N, strict: true }` with N >= the pool size
  plus the threads you spawn yourself (jobs started with `spawnOnPool`
  need none of their own);
- no WASI is needed: pass a stub (`{ wasiImport: {}, initialize() {} }`).

The `wasm32-wasi-threads` package `napi-zig artifacts` makes does all of
this in its browser entry. `tests/bundlers/` builds apps that use it with
Vite, webpack, Rollup, esbuild and Parcel (`zig build test-bundlers`);
with esbuild and Rollup, which bundle no workers by themselves, load it
from `<package>/wasm32-wasi-threads/load` with the URL of
`<package>/wasm32-wasi-threads/worker` bundled as an entry point of its
own, and with Parcel, whose workers cannot use top-level await, from the
same `load` (see "WebAssembly" in [docs/API.md](../../docs/API.md)).
