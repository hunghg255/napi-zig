# Benchmarks

The same workloads implemented four ways:

- `zig/lib.zig` - napi-zig (plain Zig functions, bindings derived at comptime)
- `c/addon.c` - hand-written C against Node-API, compiled with `zig cc`: the
  floor for any binding layer
- `rs/` - napi-rs 3 (`#[napi]` macros; `napi` 3.16.3, `napi-derive` 3.7.2,
  `napi-build` 2.7.0, features `napi9` + `tokio_rt`), `--release` with LTO
  and one codegen unit
- plain JavaScript, in `run.mjs`

```sh
(cd bench/rs && cargo build --release)   # optional: include napi-rs
zig build bench                           # Node.js
zig build bench-bun                       # Bun (skipped if bun is not installed)
```

The napi-zig and C addons are built `ReleaseFast`. Without a Rust
toolchain (or before `cargo build`), the napi-rs column is left out.
Arguments after `--` go to the runner:

```sh
zig build bench -- --filter 'Async|Thread'          # only some workloads (regex)
zig build bench -- --batches 15 --batch-ms 100      # longer measurements
zig build bench -- --json bench/results/node-1.json # raw results (path relative to the repo root)
node bench/table.mjs bench/results/*.json --readme bench/README.md  # rewrite the tables below
```

## Method

Each workload runs through each implementation that loads and exports it.
Its result is checked against the expected value first. Then it is warmed
up for 200 ms, a batch size is calibrated to take about 50 ms, and 9 timed
batches are run; the table shows the **median** batch and, in parentheses,
the **best**. Each batch ends with one turn of the event loop
(`setImmediate`), so work the engine defers - finalizers of collected
objects, resolved promises - is paid inside the batch that caused it.
Async workloads await each operation before starting the next. A rate "per
task", "per call" or "per item" divides by the work inside one operation
(e.g. 10000 callbacks).

`table.mjs` merges repeated runs: the cell is the median of the runs'
medians, the parenthesis the best batch of any run, and the line under each
table says how much the runs disagreed.

## Results

Ten runs each of `zig build bench -- --batch-ms 100 --batches 11 --json
bench/results/node-N.json` and the same with `bench-bun` (Bun 1.4.5, the
version CI pins), alternating, on one machine with nothing else running
(load average 1.1-1.6 during the runs, the benchmark's own threads); the
raw runs are in `results/`, all from napi-zig 1.19. This VM was noisier
than for the previous tables (a run's median 3-4% from the merged one,
against 2%), and waking threads was slower: a round trip through the
thread pool (`await addAsync`) took ~55 us against ~27 us then, on every
side alike, so the async rows are lower across the board than in earlier
versions of this page. Compare within a row. (The napi-rs 2.16 numbers of
earlier versions of this page are not carried over.)

### Node.js

<!-- results:node -->
Node.js v22.23.5, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-02.
Operations per second, higher is better: the median of 10 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 552.2M (612.8M) | 21.2M (23.1M) | 28.4M (30.7M) | 13.7M (14.6M) |
| `greet('napi-zig')` - short string in, string out | 156.2M (171.0M) | 9.6M (10.9M) | 6.5M (7.2M) | 5.6M (5.9M) |
| `midpoint(a, b)` - objects in, object out | 178.8M (191.5M) | 2.3M (2.5M) | 2.6M (2.8M) | 2.1M (2.3M) |
| `sumArray(1000 numbers)` - array conversion | 1.4M (1.5M) | 32.1k (35.1k) | 33.3k (36.0k) | 30.7k (33.0k) |
| `sumArray(1M numbers)` - large array in | 1.2k (1.5k) | 28 (30) | 31 (35) | 30 (32) |
| `makeArray(1M)` - large array out | 211 (242) | 12 (16) | 13 (17) | - |
| `fib(25)` - CPU-bound | 1.3k (1.4k) | 4.5k (4.8k) | 4.4k (4.7k) | 4.2k (4.5k) |
| `counter.inc()` - method call on a class instance | 126.7M (153.6M) | 16.8M (18.5M) | 19.5M (20.6M) | 4.1M (4.5M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 10.8M (13.2M) | 20.1M (21.9M) | 24.0M (26.9M) | 6.9M (7.5M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 14.2k (15.8k) | 568.6k (619.0k) | 336.0k (355.7k) | 153.3k (163.6k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 83.7k (91.4k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 170.4k (184.2k) | 172.8k (181.7k) | 174.2k (181.9k) | 165.8k (175.4k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 92.0k (100.0k) | 17.1k (19.2k) | 17.3k (18.6k) | 17.1k (18.8k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 8.3k (8.9k) | 8.6k (9.2k) | 5.2k (5.5k) | 7.1k (7.5k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 60.5M (78.9M) | 702.6k (1.4M) | 1.5M (2.1M) | 605.6k (1.2M) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 950.1k (1.0M) | 8.1k (9.0k) | - | 5.5k (6.0k) |
| `makeOrders(100)` - nested objects and arrays out | 95.6k (104.2k) | 4.2k (4.7k) | - | 3.9k (4.2k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 18.3k (25.5k) | 18.1k (25.9k) | 18.9k (26.2k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 18.9k (25.5k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 93.4k (158.1k) | 99.2k (159.0k) | 81.5k (137.7k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 144.5k (170.3k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 9.2k (12.3k) | 9.1k (13.9k) | 8.4k (12.7k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 1.9M (2.7M) | 2.2M (3.1M) | 1.4M (2.3M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 8.4M (9.3M) | 223.9k (435.1k) | - | 18.5k (23.5k) |
| `for await (new RangeGen(1000))` - the same through an async generator class (napi-zig only), per item | - | 219.1k (419.1k) | - | - |
| **Streams** | | | | |
| `await writer.write(n) x 1000` - napi.Sink, each write on the pool (JS: a WritableStream), per chunk | 1.4M (1.6M) | 167.7k (226.4k) | - | - |
| `pipeThrough(doubler()) x 1000` - transform napi.Duplex, each step on the pool (JS: a TransformStream), per chunk | 367.9k (490.8k) | 59.7k (76.9k) | - | - |
| `pipeThrough(echo()) x 1000` - concurrent napi.Duplex, reads and writes on two pool threads (napi-zig only), per chunk | - | 75.0k (102.0k) | - | - |
| **Iterators** | | | | |
| `for (countTo(1000))` - sync iterator (napi.Iterator; JS: function*), per item | 71.8M (81.4M) | 3.8M (4.5M) | - | - |
| `for (new CountGen(1000))` - the same through a sync generator class (napi-zig only), per item | - | 3.9M (4.3M) | - | - |

Run-to-run noise: a run's median is typically 3% away from the merged one (the median over cells of the median deviation; 8% at the 90th percentile).
<!-- /results:node -->

### Bun

Only implementations that load in Bun are shown.

<!-- results:bun -->
Bun 1.4.5, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-02.
Operations per second, higher is better: the median of 10 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 1.31G (1.47G) | 9.5M (10.4M) | 13.1M (15.4M) | 7.7M (8.6M) |
| `greet('napi-zig')` - short string in, string out | 1.43G (1.52G) | 5.1M (5.5M) | 5.2M (5.8M) | 3.7M (4.7M) |
| `midpoint(a, b)` - objects in, object out | 948.9M (1.20G) | 2.3M (2.7M) | 2.8M (3.1M) | 1.8M (2.0M) |
| `sumArray(1000 numbers)` - array conversion | 1.4M (1.6M) | 68.3k (74.0k) | 77.4k (82.5k) | 64.6k (68.5k) |
| `sumArray(1M numbers)` - large array in | 1.4k (1.5k) | 60 (66) | 81 (87) | 64 (72) |
| `makeArray(1M)` - large array out | 481 (737) | 38 (46) | 50 (55) | - |
| `fib(25)` - CPU-bound | 2.1k (2.5k) | 4.4k (4.7k) | 4.3k (4.6k) | 4.3k (4.6k) |
| `counter.inc()` - method call on a class instance | 818.9M (955.3M) | 9.4M (10.6M) | 9.6M (11.7M) | 3.8M (4.3M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 22.4M (33.5M) | 7.0M (8.3M) | 9.4M (10.5M) | 3.8M (4.2M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 25.1k (33.9k) | 536.9k (564.4k) | 330.9k (348.8k) | 141.5k (160.1k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 83.2k (89.2k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 140.6k (170.1k) | 169.8k (181.2k) | 170.0k (180.4k) | 162.1k (179.4k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 262.4k (298.7k) | 45.7k (50.8k) | 55.0k (59.4k) | 54.9k (58.7k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 6.0k (6.6k) | 11.8k (13.0k) | 8.3k (9.0k) | 9.6k (11.0k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 63.4M (82.9M) | 561.2k (817.4k) | 1.3M (1.7M) | 566.1k (711.3k) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 764.9k (870.7k) | 6.3k (6.8k) | - | 5.2k (6.0k) |
| `makeOrders(100)` - nested objects and arrays out | 90.9k (110.1k) | 4.9k (5.4k) | - | 3.5k (3.8k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 14.6k (25.7k) | 15.3k (22.1k) | 14.4k (20.7k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 18.9k (25.2k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 765.1k (991.8k) | 829.0k (1.1M) | 583.4k (895.6k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 165.1k (181.6k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 9.3k (14.3k) | 9.6k (13.7k) | 9.4k (14.5k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 2.2M (2.6M) | 2.7M (3.1M) | 1.6M (2.3M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 15.2M (16.1M) | 93.5k (194.9k) | - | 18.0k (26.4k) |
| `for await (new RangeGen(1000))` - the same through an async generator class (napi-zig only), per item | - | 57.2k (78.3k) | - | - |
| **Streams** | | | | |
| `await writer.write(n) x 1000` - napi.Sink, each write on the pool (JS: a WritableStream), per chunk | 4.8M (5.2M) | 188.8k (243.0k) | - | - |
| `pipeThrough(doubler()) x 1000` - transform napi.Duplex, each step on the pool (JS: a TransformStream), per chunk | 1.0M (1.2M) | 67.8k (86.5k) | - | - |
| `pipeThrough(echo()) x 1000` - concurrent napi.Duplex, reads and writes on two pool threads (napi-zig only), per chunk | - | 115.1k (145.0k) | - | - |
| **Iterators** | | | | |
| `for (countTo(1000))` - sync iterator (napi.Iterator; JS: function*), per item | 281.7M (321.7M) | 3.4M (4.0M) | - | - |
| `for (new CountGen(1000))` - the same through a sync generator class (napi-zig only), per item | - | 3.3M (3.7M) | - | - |

Run-to-run noise: a run's median is typically 4% away from the merged one (the median over cells of the median deviation; 9% at the 90th percentile).
<!-- /results:bun -->

## The workloads

Each pair does the same work with the same allocations where the languages
allow it:

| Workload | napi-zig | napi-rs | Notes |
| --- | --- | --- | --- |
| `utf8Length`, `upperAscii` | `[]const u8` / `[]u8` parameter (copied into the call's arena), result returned as a slice | `String` parameter (copied into a `Vec`), `String` result | Both upper-case their own copy in place. The text is 64 KiB of UTF-8 mixing ASCII with 2-, 3- and 4-byte characters (no lower-case letters outside ASCII, so JS's `toUpperCase` gives the same result). The Zig loop uses `@Vector` (see `sumBuffer` below); rustc and clang vectorize theirs. |
| `sumFloat64` | `napi.TypedArray(f64)` | `Float64Array` | Zero-copy on every side; an ordered scalar sum (no reassociation, so not vectorized anywhere). |
| `new Particle(x, y, z)` | class with `init` | `#[napi(constructor)]` | Both keep a per-env map from the native value to its JS object, a weak reference and a type tag per instance; the C version only wraps. |
| `summarizeOrders`, `makeOrders` | plain structs with slices | `#[napi(object)]` structs with `Vec` and `String` | 100 orders of 3 line items and 2 tags. napi-zig formats strings into the call's arena; napi-rs allocates each `String` (and the two constant tags). No C version. |
| `addAsync`, `fibAsync` | `napi.Async(T)` | `AsyncTask<T: Task>` | Both run on the libuv pool through `napi_create_async_work`; C does the same by hand. `addAsyncFn` is the napi-rs `async fn` (tokio runtime, result posted back through a thread-safe function). |
| `callFromThread` | `napi.ThreadsafeFunction(fn (u32) void)`, `callBlocking`, thread from `napi.spawnDetached` | `ThreadsafeFunction<u32, (), u32, Status, false>`, `call(.., Blocking)`, `std::thread::spawn` | One new thread per operation, which calls back 10000 times; unbounded queue on all three sides. |
| `countTo`, `CountGen`, `RangeGen` (1.16) | `napi.Iterator(Count)`; generator classes (`napi_iterator = .sync` / `.async`) whose `next` hook steps the same state as `countTo` / `range` | - | napi-zig only (plain JS: a `function*` for `countTo`): what a generator class costs over the iterator types. |
| `tally`, `doubler`, `echo` (streams, 1.19) | `napi.Sink(Tally)`: `write` adds a number; `napi.Duplex(Doubler)` (transform): `write` keeps a number, `next` returns it doubled; `napi.Duplex(Echo)` (concurrent): a queue of 16 numbers under a mutex, `write` and `next` block while it is full or empty | - | napi-zig only; plain JS: a `WritableStream` whose `write` adds, a `TransformStream` that doubles. The write loop awaits each `writer.write(n)`; the duplexes get 0 ... 999 from a pull-based `ReadableStream` through `pipeThrough` and are read with `for await`. Every step runs on the pool. |
| `range` (async iterator) | `napi.AsyncIterator(Range)`: `next` runs on the libuv pool | `#[napi(async_iterator)]` + `AsyncGenerator`: `next` runs on the JS thread and returns a future that tokio completes | Not quite the same: napi-rs computes the item on the JS thread and only settles it through tokio, napi-zig runs the step itself on a pool thread. Both resolve one promise per item from another thread. No C version. |

## Reading them

Numbers are from a shared 4-core VM; read them as ratios within a row, not
as absolutes. Cells within about 10% of each other are a tie (see the
noise line under each table). Under Node.js:

- **Crossing the boundary is the cost.** For trivial work (`add`, `greet`,
  `midpoint`, a method call, constructing an object) plain JS is one to two
  orders of magnitude faster than *any* native addon: V8 inlines JS, while a
  Node-API call is tens of nanoseconds. Go native for work that is heavy
  per call (`fib`, large buffers, work off the JS thread), not for small
  helpers.
- **Call overhead: napi-zig is within about 30% of hand-written C, and
  ahead of napi-rs 3.** The gap to C on `add` is the integer validation
  napi-zig does (it rejects `1.5` and out-of-range values where
  `napi_get_value_int32` silently truncates). Relative to napi-zig and C,
  napi-rs 3 is slower per call than napi-rs 2.16 was in the previous
  version of this table (about napi-zig's speed then, 0.65x now). We did
  not profile why; one difference is that napi-rs 3 by default calls
  Node-API through function pointers it resolves at load time (its
  `dyn-symbols` feature).
- **Methods: napi-rs 3 checks the type tag on every call.** `counter.inc()`
  is 4x faster in napi-zig. napi-rs 3 calls
  `napi_check_object_type_tag` on `this` before every method (a private
  property lookup in V8); napi-zig relies on the V8 signature check that
  `napi_define_class` installs under Node.js and checks the tag only on
  hosts that do not enforce it (Bun, Deno, wasm), where the two are
  closer.
- **Small buffers: napi-rs's `Buffer` takes a reference.** napi-rs's
  `Buffer` parameter creates (and later deletes) a strong reference so the
  value may outlive the call; napi-zig's `napi.Buffer` is a borrowed slice.
  That is the 2.9x on `sumBuffer(64 B)`. (napi-rs's `&[u8]` / `BufferSlice`
  would avoid it; the benchmark keeps the idiomatic type.)
- **Large buffers: write hot loops with `@Vector`.** Zig 0.17.1 does not
  auto-vectorize the obvious scalar loop (`sumBufferScalar`, 6.8x slower),
  while clang does. `sumBuffer` is the same loop written with `@Vector`
  (ten lines, see `zig/lib.zig`): 1.7x faster than the auto-vectorized C.
  napi-rs's iterator fold over `Buffer` is not vectorized as well as the C
  loop. `upperAscii` uses `@Vector` for the same reason. `sumFloat64`,
  an ordered floating-point sum that no compiler may vectorize, is a tie:
  the loop is bound by the latency of the additions, and every side (JS
  included) lands within a few percent of the others; their per-run
  medians move together as this VM's clock varies (from about 160k to
  180k in these runs, 185k to 240k in earlier ones).
- **Strings.** Short strings are faster than the C baseline: they are read
  with one Node-API call into a stack buffer, the per-call allocator serves
  them from the native stack instead of `malloc`, and ASCII results are
  created as Latin-1. Large strings in (`utf8Length`) are a tie with C and
  napi-rs. Large strings out (`upperAscii`) are 1.65x faster than C, which
  passes UTF-8 to V8's decoder: napi-zig (like napi-rs 3) transcodes text
  that is mostly non-ASCII to UTF-16 or Latin-1 itself, which V8 only has
  to copy. See *Fixes* below for what this was before.
- **Nested objects.** Reading 100 orders (`summarizeOrders`) is 1.5x
  faster than napi-rs: napi-zig copies each string into the call's arena
  (mostly the stack buffer, then retained heap blocks), napi-rs allocates a
  `String` per field and a `Vec` per array. Building them (`makeOrders`)
  is 1.1x faster: the cost is the same Node-API calls on both sides.
- **Class churn.** `new Particle` is about 1.15x faster than napi-rs (1.35x
  in the previous tables; this row is among the noisiest, a collection
  falling in a batch or not), and about 2x slower than C, which only
  wraps. Both napi-zig and napi-rs keep
  a weak reference and a map entry per instance (so that a native pointer
  returned to JS - `return self` - maps back to its object) and a type
  tag. Measured by removing them: the reference and the map are about 40%
  of napi-zig's construction + collection cost, the type tag almost
  nothing. This is the price of instance identity; a class that never
  needs it could skip it, which napi-zig does not offer today.
- **Async tasks are a tie** between napi-zig, C and napi-rs's `AsyncTask`:
  all of them are `napi_create_async_work` on the libuv pool, and a round
  trip (~30 us on this VM before, ~55 us in these runs) is dominated by
  waking a pool thread and the JS thread. The napi-rs `async fn` (tokio)
  is a tie one at a time (slower in the previous tables) and 1.55x faster
  with 100 tasks in flight under Node.js, where each completed async
  work item pays for its own callback scope and microtask checkpoint
  (under Bun the libuv-pool versions are 4.5x faster than tokio there).
  CPU-bound tasks
  (`fibAsync`) are a tie: the pool has 4 threads on every side.
- **Thread-safe functions.** 1.3x the calls per second of napi-rs, and
  within 10-15% of C: small plain arguments now travel in the call's
  data pointer (see *Fixes*), as the C version does; napi-rs boxes each
  value. This row swings most from run to run (a native thread and the JS
  thread hand off 10000 calls; the runs' medians ranged from 1.6M to 2.4M
  for napi-zig under Node.js), but the three sides move together.
- **Async iterators** (1.18): napi-zig about 12x napi-rs under Node.js
  and 5x under Bun (9x and 2x in the 1.18 tables, napi-rs and 1.18 under
  Bun 1.4.4; napi-rs pays two thread wake-ups per item, which got slower
  on this VM, see above). Until 1.17 both were at ~30k items/s (napi-zig about
  15% ahead under Node.js, napi-rs about 20% ahead under Bun), the rate of
  one round trip through a thread pool at a time: `strace` counted about
  3 futex calls, 2 `epoll_pwait`, an eventfd write and read per item - a
  pool thread woken for each step and the JS thread woken for each
  result, ~30 us on this VM, of which the step itself is nothing. napi-rs
  takes the same two hops (tokio, then a thread-safe function), which is
  why it was faster under Bun only: Bun's thread-safe function is cheaper
  than its async work there (a C round-trip test: 36k against 27.5k per
  second; under Node.js 36k against 33k). From 1.18 the pool thread that
  ran a step posts the result through a thread-safe function and waits up
  to 50 us, spinning, for the next step, which the JS thread hands over
  without waking anyone (`step.Lane`, ARCHITECTURE.md item 35). Under
  Node.js a thread-safe function delivers its posts in a loop, so the
  next result usually arrives before the JS thread sleeps: neither thread
  sleeps while the loop runs. Bun wakes its loop for each post, so the
  gain is smaller there. Alternating the 1.17 and 1.18 builds in one
  process (21 rounds of 100 ms each, medians): `range` 33.0k -> 267.5k
  and `RangeGen` 33.3k -> 276.3k under Node.js, 26.5k -> 66.4k and
  26.0k -> 67.2k under Bun. The wait is bounded so that it costs neither
  CPU nor pool capacity when it does not pay: with a consumer that waits
  for a 1 ms timer, `setImmediate` or 100 us of work per item, CPU time
  per item did not grow; four iterators at once next to an `fs.stat` loop
  left that loop 7.8k calls/s (1.17: 10.6k, while the iterators ran 4x
  faster), and 8 or 16 iterators left it as much as 1.17 did. Batches of
  items per step remain cheaper for tiny items.
- **Streams** (1.19, napi-zig only). A `napi.Sink` or `napi.Duplex` runs
  each step - a write, a read, a close - on the pool, and until 1.18 each
  was a round trip there like an async iterator's step before 1.18: the
  write loop moved ~17k chunks/s, a transform through `pipeThrough` ~7k
  (it takes up to three steps per chunk: the write, the read that
  produces the output, the read that finds nothing more) and the
  concurrent `echo` ~16k. 1.19 runs the streams' steps through the same
  `step.Lane` as async iterators (ARCHITECTURE.md item 35), one lane for a
  sink or transform and one per side for a concurrent duplex. Alternating
  the 1.18 and 1.19 builds in one process (21 rounds of 100 ms each,
  medians, nothing else running): write loop 17.6k -> 185.1k, `doubler`
  7.1k -> 65.6k, `echo` 15.8k -> 74.7k under Node.js; 17.5k -> 163.6k,
  6.2k -> 68.3k, 20.2k -> 97.1k under Bun 1.4.4; 16.6k -> 149.6k, 5.8k
  -> 59.9k, 18.7k -> 97.4k under Bun 1.4.5, with CPU time per chunk down
  3-5x (the threads no longer sleep and wake per step). The plain-JS
  streams are still several times faster: their steps never leave the
  JS thread. An `fs.stat` loop next to the streams is not starved, but
  gets fewer turns of the event loop, which the streams now keep busy:
  next to one write loop 5.8k calls/s (1.18: 15.7k, while the sink ran
  8x faster), next to four 2.0k (7.1k); next to a transform 21.7k
  (14.7k), next to four 4.2k (7.1k). For comparison, a plain-JS
  `WritableStream` write loop leaves it none.
- **Turns for the rest of the event loop** (1.20). `bench/fairness.mjs`
  runs an `fs.stat` loop (one call at a time, so its rate counts the
  turns of the event loop it gets) next to 1 and 4 loops over an iterator
  or stream of the bench addon (batches of 100 items; 2 for `echo`,
  whose 4 would need more pool threads than there are) and loads several
  builds into one process, measured in alternation. A lane's results
  reach JS through a thread-safe function whose posts Node.js runs in a
  loop while new ones come in (up to 1000), so where the next step is
  handed over during the delivery - read-ahead, a duplex, several lanes -
  the loop rarely turned. 1.20 holds the next results for a turn once
  they have come for 100 us without one (ARCHITECTURE.md item 35). 1.18,
  1.19 and 1.20 builds, 21 rounds of 150 ms each, medians, items/s and
  `fs.stat` calls/s next to them, Node.js 22 (4-core VM):

  | case | 1.18 | 1.19 | 1.20 |
  | --- | --- | --- | --- |
  | `rangeStream` x1 | 120.3k / 4.0k | 124.9k / 4.0k | 107.5k / 8.0k |
  | `rangeStream` x4 | 118.1k / 1.9k | 112.6k / 1.7k | 82.4k / 3.8k |
  | `range` x4 | 167.9k / 9.7k | 177.8k / 9.2k | 179.0k / 10.3k |
  | `RangeGen` x4 | 200.5k / 9.1k | 232.9k / 9.4k | 204.7k / 10.6k |
  | `tally` x1 | 22.7k / 23.0k | 57.2k / 39.0k | 67.7k / 34.2k |
  | `tally` x4 | 35.9k / 9.1k | 75.5k / 4.4k | 81.6k / 5.4k |
  | `doubler` x4 | 12.6k / 9.5k | 39.9k / 5.3k | 39.9k / 6.3k |
  | `echo` x1 | 13.5k / 13.7k | 50.0k / 3.3k | 49.7k / 7.5k |
  | `echo` x2 | 18.7k / 9.5k | 40.5k / 4.2k | 33.8k / 7.2k |

  `fs.stat` alone: 30k/s. Under Bun 1.4.5 (whose loop has no limit of
  its own): `tally` x4 253.2k / 8.0k -> 240.5k / 11.4k, `doubler` x4
  61.5k / 11.0k -> 58.7k / 14.4k, `echo` x1 92.4k / 11.0k -> 84.3k /
  14.9k, `rangeStream` x4 195.4k / 5.9k -> 168.9k / 8.9k. A single loop
  whose results the event loop already turns between (`range`, `tally`,
  `doubler` x1) loses nothing; several lanes at once pay with idle pool
  threads while their results wait for the turn. The 100 us are a
  compromise: in the same kind of runs 50 us gave `tally` x4 6.6k and
  `echo` x2 7.8k calls/s for 24% and 29% fewer items than 1.19; 1.18's
  rates there came with 2-3x fewer items. Holding a pool thread through
  the turn (waiting up to 250 us instead of 50) cost 4 lanes another
  5-14%. The JS-only `WritableStream` loop still leaves
  `fs.stat` no turn at all.

  1.21 takes most of that cost back (ARCHITECTURE.md item 35): a pool
  thread whose result waits for the turn sleeps until its next step
  instead of going back to the pool, up to three pool threads wait (they
  yield their CPU between checks while three do), and the burst is 75 us.
  The same runs with the 1.19, 1.20 and 1.21 builds (21 rounds; a second
  run of 31 rounds in parentheses where it was repeated):

  | case | 1.19 | 1.20 | 1.21 |
  | --- | --- | --- | --- |
  | `rangeStream` alone | 146.0k | 153.0k | 150.9k |
  | `rangeStream` x1 | 145.2k / 4.4k (145.6k / 4.4k) | 134.8k / 8.5k (139.1k / 8.8k) | 131.0k / 10.2k (131.3k / 10.0k) |
  | `rangeStream` x4 | 151.4k / 1.7k (141.8k / 1.6k) | 112.5k / 4.0k (119.2k / 4.2k) | 133.2k / 5.9k (135.7k / 5.9k) |
  | `range` x4 | 141.2k / 11.0k | 142.3k / 11.3k | 258.8k / 13.7k |
  | `RangeGen` x4 | 171.8k / 14.6k | 163.8k / 13.6k | 283.5k / 14.8k |
  | `tally` x1 | 56.0k / 40.3k | 60.8k / 36.0k | 69.6k / 35.1k |
  | `tally` x4 | 69.3k / 4.0k (105.4k / 4.3k) | 68.8k / 5.9k (84.1k / 6.0k) | 115.1k / 6.9k (140.9k / 7.1k) |
  | `doubler` x4 | 39.7k / 5.1k (49.5k / 4.8k) | 37.0k / 7.2k (43.1k / 7.0k) | 56.9k / 8.4k (59.2k / 8.0k) |
  | `echo` x1 | 44.8k / 3.5k (56.3k / 3.5k) | 45.4k / 8.3k (50.7k / 8.0k) | 50.2k / 9.3k (55.7k / 9.2k) |
  | `echo` x2 | 40.5k / 4.8k (48.8k / 4.7k) | 34.8k / 8.4k (35.0k / 8.2k) | 47.9k / 9.6k (53.4k / 9.7k) |

  Single loops are where they were. A single `ReadableStream` (x1) is the
  one case that stays about 10% behind 1.19: its cost is the turns' own
  work on the JS thread (an `fs.stat` callback takes about 30-40 us of it
  on this VM; per stat call gained it gives up about four items, the same
  in 1.20 and 1.21), so less of it means fewer turns. Under Bun 1.4.5 (21
  rounds, 1.19 / 1.20 / 1.21): `rangeStream` x4 214.0k / 6.5k, 178.5k /
  9.8k, 188.4k / 8.9k; `tally` x4 268.5k / 10.0k, 252.0k / 12.1k, 247.7k /
  12.7k; `doubler` x4 50.3k / 17.0k, 51.5k / 18.5k, 64.9k / 12.8k; `echo`
  x1 93.1k / 12.5k, 84.5k / 16.8k, 77.9k / 17.9k; `echo` x2 79.6k / 15.1k,
  77.2k / 16.7k, 79.5k / 15.7k; single loops within a few percent. So
  under Bun four transforms trade turns for items (+26% items, `fs.stat`
  below 1.19's rate): the third spinning thread takes CPU that Bun's own
  threads want, which the yield only partly gives back (without it,
  `fs.stat` next to four streams fell to about half under Bun); at a
  100 us burst every multi-lane case under Bun lost turns this way. With
  `--stat-loops 4` (four `fs.stat` loops at once, which need the pool's
  threads; 15 rounds, Node.js) the three waiting threads did not cost the
  file system calls: next to four `rangeStream`s 6.1k / 15.2k / 21.7k
  calls/s, four write loops 15.6k / 20.5k / 26.2k, two `echo`s 15.8k /
  24.1k / 34.5k (1.19 / 1.20 / 1.21), and the loops alone 61.3k / 58.8k /
  56.5k. What did not pay (same kind of runs): a held thread that sleeps
  at once instead of spinning first (a fifth fewer items for a single
  stream), posting the marker at the start of each run (a tenth fewer
  items for a single stream under Bun), yielding while only two threads
  wait (5-15% off single loops next to `fs.stat`), and a fourth thread
  that sleeps rather than spins (`fs.stat` next to four streams fell to
  2k calls/s with every pool thread taken).

  1.22 keeps 1.20's settings under Bun (two waiting threads, held
  threads go back to the pool instead of sleeping, 100 us;
  ARCHITECTURE.md item 35) and 1.21's under Node.js. Under Bun the
  `fs.stat` loop next to four transforms got fewer calls with 1.21 not
  for want of turns (a `setImmediate` loop counted as many with two
  waiting threads as with three) but because each call took longer,
  80 us instead of 60: Bun's pool has one thread per CPU and runs
  `fs.stat` too. 1.20, 1.21 and the 1.22 build, 21 rounds each, two runs
  with the builds loaded in opposite orders (second in parentheses),
  items/s / `fs.stat` calls/s, Bun 1.4.5:

  | case | 1.20 | 1.21 | 1.22 |
  | --- | --- | --- | --- |
  | `rangeStream` x1 | 86.7k / 31.5k (83.9k / 31.3k) | 85.8k / 31.1k (81.4k / 30.5k) | 84.8k / 31.5k (85.5k / 32.1k) |
  | `rangeStream` x4 | 173.8k / 9.1k (157.0k / 8.6k) | 158.5k / 8.8k (166.8k / 8.5k) | 170.5k / 10.1k (157.4k / 9.2k) |
  | `range` x4 | 373.7k / 17.1k (345.6k / 16.9k) | 259.2k / 16.2k (280.4k / 16.8k) | 299.4k / 15.7k (293.0k / 16.5k) |
  | `RangeGen` x4 | 236.9k / 20.6k (238.7k / 19.9k) | 232.7k / 19.9k (234.9k / 19.7k) | 213.1k / 24.2k (222.5k / 21.3k) |
  | `tally` x4 | 231.1k / 11.8k (232.8k / 11.3k) | 237.7k / 11.1k (218.7k / 11.9k) | 216.0k / 12.8k (219.4k / 12.6k) |
  | `doubler` x4 | 50.0k / 16.2k (58.9k / 15.0k) | 59.1k / 12.3k (59.8k / 12.6k) | 59.0k / 14.4k (49.9k / 17.8k) |
  | `echo` x1 | 80.8k / 15.5k (76.4k / 14.9k) | 72.7k / 16.4k (73.3k / 16.4k) | 76.4k / 15.0k (72.9k / 15.5k) |
  | `echo` x2 | 66.3k / 16.4k (65.1k / 15.6k) | 74.1k / 15.3k (70.9k / 14.8k) | 68.7k / 16.0k (64.4k / 16.0k) |

  Four transforms get 1.20's `fs.stat` calls back (about 16k against
  12.5k) for 1.20's items (about 55k against 59k with 1.21); the other
  multi-lane cases get 5-15% more calls for up to about 8% fewer items
  than 1.21 (`RangeGen`, `echo` x2), `range` x4 more items for as many
  calls; single loops
  are unchanged. Bun 1.4.4, `doubler` x4: 59.4k / 14.4k, 69.9k / 11.8k,
  51.8k / 16.6k. `range` x4 under Bun stays behind 1.20 in every run
  (1.20 ran about 340k), also with a build of 1.21's code set to 1.20's
  settings in a separate run (in which 1.20 ran 317k and that build
  299k), which we have not explained; the noise between rounds is
  10-15%. Under Node.js 22 the 1.22 build runs 1.21's code (same
  rounds, 1.20 / 1.21 / 1.22):

  | case | 1.20 | 1.21 | 1.22 |
  | --- | --- | --- | --- |
  | `rangeStream` x1 | 110.4k / 8.0k (104.7k / 7.6k) | 118.2k / 9.6k (108.6k / 9.5k) | 127.6k / 9.9k (106.1k / 9.1k) |
  | `rangeStream` x4 | 107.6k / 3.9k (104.5k / 4.0k) | 129.2k / 5.8k (118.4k / 5.5k) | 134.4k / 5.8k (107.9k / 5.4k) |
  | `range` x4 | 189.2k / 10.7k (156.8k / 10.7k) | 276.8k / 13.4k (265.0k / 12.1k) | 319.3k / 13.0k (271.2k / 12.1k) |
  | `RangeGen` x4 | 255.8k / 11.2k (204.2k / 10.8k) | 321.3k / 15.4k (340.9k / 14.5k) | 319.1k / 13.3k (334.3k / 14.2k) |
  | `tally` x4 | 84.9k / 5.5k (81.5k / 5.8k) | 119.1k / 6.9k (135.4k / 7.1k) | 138.8k / 7.1k (124.1k / 6.8k) |
  | `doubler` x4 | 39.6k / 6.1k (35.0k / 6.2k) | 53.7k / 8.3k (52.0k / 7.6k) | 60.9k / 8.2k (51.8k / 7.7k) |
  | `echo` x1 | 51.4k / 7.4k (48.4k / 8.1k) | 50.6k / 9.1k (49.6k / 8.4k) | 54.9k / 8.7k (49.5k / 8.2k) |
  | `echo` x2 | 36.4k / 7.6k (29.0k / 6.6k) | 44.7k / 8.9k (47.0k / 8.8k) | 47.2k / 8.9k (43.3k / 8.6k) |

  A single `ReadableStream` next to `fs.stat` under Node.js (x1) is
  bound by the JS thread: it was busy 93-94% of the time with every
  build and burst length tried (87% for the stream alone; its CPU time
  from `/proc`), and items + about 4.8 x `fs.stat` calls came to about
  150k/s for 1.19, 1.21 and 1.21 with a 100 us burst alike. Each call
  gained costs the stream about five items, so no setting gives both
  1.19's items and 1.21's calls there.

  What did not pay under Bun (same kind of runs, the 1.21 code with its
  settings changed at load time): yielding more often (every 4 or 16
  spins, or with two threads waiting) and a third thread that gives its
  pool thread back, or sleeps, while its lane is held (no more `fs.stat`
  calls; the sleeping third thread 10-15% fewer items); a third thread
  that sleeps rather than spins at all (two thirds fewer items: waking a
  thread took about 60 us on this VM); spinning up to 300 us through the
  turn instead of parking (no consistent gain in items, no more calls
  next to four transforms); 40 us bursts with three threads (the calls
  back, at about the same 5-15% of items as two
  threads); one waiting thread on three CPUs (half the items of four
  streams), which is why the limit is two rather than the CPUs less
  two. On 2 and 3 CPUs (`taskset`) the waiting threads matter most:
  with none, a single `for await` loop ran at under a quarter of its
  speed.
- **Generator classes** (napi-zig only). A sync generator class
  (`for (new CountGen(1000))`) and `napi.Iterator` (`countTo`) are a tie,
  about 4M items/s under Node.js 22. Until 1.17 `napi.Iterator` was about
  20% behind (3.5M against 4.3M, alternating builds in one process): its
  `next` checked the object's type tag on every step (a private property
  lookup), where a class method relies on the receiver check V8 does for
  it, as for `counter.inc()`. Each iterator's `next` now knows its own
  object and checks the tag only for any other receiver (+20% under
  Node.js, +5% under Bun, where a class checks the tag as well). An async
  generator class and `napi.AsyncIterator` are a tie under Node.js too
  (the same engine and the same steps; see *Async iterators* above for
  1.18); under Bun 1.4.5 the class was about 40% behind in these runs
  (57k against 94k; a tie at 64k in the 1.18 tables under Bun 1.4.4),
  which we have not looked into. 1.16 made a sync
  generator's `next`, `return` and `throw` call `napi_get_cb_info` once
  instead of twice (+4%, median of 40 paired rounds).

Under **Bun** every Node-API call is slower than under Node.js, so the
differences between bindings shrink: napi-zig stays ahead of napi-rs on
methods, small buffers, nested objects, async tasks in flight and
thread-safe functions, and most other rows are close. One row where
napi-zig is behind napi-rs under Bun only (the async iterator was another
until 1.18, above): `utf8Length(64 KiB)`, about 15-20% slower than C and
napi-rs. For it, napi-zig makes one more call per string than they do (the
256-byte stack-buffer attempt
before asking for the length); it costs nothing measurable under Node.js,
and we assume, without having profiled Bun, that Bun's implementation
converts more than the 256 bytes it is asked for.

Per-call work the binding does that the C baseline does not: argument type
and range checks with descriptive errors, a type-safe `this`, an allocator
scoped to the call, and instance identity for classes.

## Fixes made while benchmarking

Running these workloads found three things worth fixing in napi-zig
itself (same machine, Node.js 22, before -> after, napi-zig only,
alternating builds in one process):

| Workload | before | after |
| --- | ---: | ---: |
| `utf8Length(64 KiB)`, mixed text | 12.2k | 15.5k (1.3x) |
| `utf8Length(64 KiB)`, ASCII | 28.6k | 83.4k (2.9x) |
| `upperAscii(64 KiB)`, mixed text | 4.5k | 7.8k (1.75x) |
| `upperAscii(64 KiB)`, ASCII | 20.7k | 43.3k (2.1x) |
| `upperAscii(64 KiB)`, Latin-1 text | 6.3k | 9.7k (1.55x) |
| `callFromThread`, per call | 2.4M | 3.3M (1.35x) |

- **A per-call arena that maps memory on every call.** A call allocates
  from a 1 KiB stack buffer, then from an arena over napi-zig's default
  allocator, `std.heap.smp_allocator`, which maps anything over 32 KiB
  directly from the OS. So every call with a 64 KiB string argument did an
  `mmap` and a `munmap` (`strace` counted one pair per call) and touched
  fresh pages. The env now keeps the arena's memory for the next call (up
  to 1 MiB).
- **Strings out through V8's UTF-8 decoder.** `napi_create_string_utf8`
  is fast for ASCII and slow for everything else. napi-zig now creates
  ASCII strings as Latin-1 and transcodes large, mostly non-ASCII strings
  to Latin-1 or UTF-16 itself (SIMD over ASCII runs) - the same choice
  napi-rs 3 makes.
- **A heap packet per thread-safe function call.** Each `call` allocated
  a packet on the calling thread that the JS thread freed. Arguments of a
  few bytes of plain values now travel in the data pointer.

## Handle memory of large arrays

`zig build bench-handles` runs `handles.mjs`: for each case and length a
fresh process builds its input, then calls the addon once, and the table
shows how much the process's peak resident memory grew during the call,
per element. It measures the handles a conversion keeps (#36). Every
element read or written takes a handle - and the engine keeps what it
refers to, such as a number boxed for it - until its handle scope
closes; napi-zig converts arrays longer than 1024 elements a chunk of
1024 at a time, each in a handle scope of its own, so this stays flat
as arrays grow. `sumArray` copies its numbers into the call's arena
(8 bytes each), so 8 is its floor; `makeArray`'s result array holds a
number per element, and napi-zig also builds the slice in Zig first (8
bytes each). The C version keeps every handle until the call returns.

Node.js 22, linux-x64, Zig 0.17.1, before -> after (bytes per element):

| Call | 100k | 1M | 4M | C, 4M |
| --- | ---: | ---: | ---: | ---: |
| `sumArray` | 14.4 -> 9.2 | 21.9 -> 9.7 | 26.2 -> 8.0 | 18.2 |
| `makeArray` | 31.5 -> 24.9 | 39.5 -> 31.5 | 40.5 -> 32.5 | 32.5 |

The scopes cost nothing measurable where they are not needed:
`add(1, 2)`, `midpoint`, `sumArray(1000)` (one chunk, no scope) and
`makeOrders(100)` (many short arrays) stayed within the noise of the two
builds measured alternately in one process (about 3%, CPU time), and
100k-element arrays in and out were 3-10% faster. `bench` has rows for
1M-element arrays in and out (`sumArray(1M numbers)`, `makeArray(1M)`).

## Runtime CPU dispatch

`zig build bench-cpu-dispatch` runs `cpu-dispatch.mjs` on the buffer
example built with `-O ReleaseFast` for the architecture's baseline CPU:
the dot product of two `Float32Array`s with each build of its kernel the
CPU runs (`dotWith(level, a, b)`; on x86_64 `baseline`, SSE2, and
`x86_64_v3`, AVX2), with the one `dot()` picks at run time, and in plain
JS (docs/API.md, "Runtime CPU dispatch"). Median of 7 rounds, calls per
second, Node.js 22, linux-x64 (a 4-core Xeon VM at 2.3 GHz with
AVX2), Zig 0.17.1:

| Elements | JS | `baseline` | `x86_64_v3` | `dot()` |
| ---: | ---: | ---: | ---: | ---: |
| 1024 | 1.33M | 6.45M | 7.68M (1.19x) | 7.92M |
| 65536 | 17.3k | 154.7k | 195.9k (1.27x) | 189.7k |
| 1M | 962 | 3.0k | 3.1k (1.03x) | 3.1k |

Twice the lanes give about a quarter more where the data is in the
caches; at 1M elements (8 MB) both builds wait for memory. Picking the
build costs nothing measurable once `cpuid` has been asked (the example
asks once: in a VM each `cpuid` traps to the hypervisor, about 40 us,
which made a first version that asked on every call about 300 times
slower at 1024 elements).

## Files

`results/*.json` are the raw runs behind the tables (`--json` output);
`table.mjs` regenerates the tables from them.
