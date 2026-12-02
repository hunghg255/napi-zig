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

Five runs each of `zig build bench -- --batch-ms 100 --batches 11 --json
bench/results/node-N.json` and the same with `bench-bun`, alternating, on
one machine; the raw runs are in `results/`. (The napi-rs 2.16 numbers of
earlier versions of this page are not carried over.)

### Node.js

<!-- results:node -->
Node.js v22.23.5, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-02.
Operations per second, higher is better: the median of 5 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 587.7M (648.4M) | 20.9M (23.6M) | 29.7M (33.9M) | 14.5M (15.5M) |
| `greet('napi-zig')` - short string in, string out | 159.3M (172.8M) | 11.1M (11.9M) | 7.0M (7.9M) | 5.5M (6.3M) |
| `midpoint(a, b)` - objects in, object out | 180.5M (202.0M) | 2.4M (2.6M) | 2.7M (2.9M) | 2.3M (2.5M) |
| `sumArray(1000 numbers)` - array conversion | 1.5M (1.6M) | 32.1k (36.5k) | 35.3k (38.9k) | 30.9k (34.4k) |
| `sumArray(1M numbers)` - large array in | 1.4k (1.5k) | 29 (32) | 32 (36) | 30 (34) |
| `makeArray(1M)` - large array out | 225 (250) | 14 (17) | 14 (17) | - |
| `fib(25)` - CPU-bound | 1.4k (1.5k) | 4.4k (4.8k) | 4.4k (4.9k) | 4.3k (4.7k) |
| `counter.inc()` - method call on a class instance | 129.1M (153.0M) | 16.0M (17.5M) | 20.2M (21.6M) | 4.4M (4.8M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 10.9M (13.6M) | 19.1M (21.2M) | 25.2M (27.7M) | 7.1M (7.7M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 14.8k (16.1k) | 593.5k (650.5k) | 334.5k (379.0k) | 155.7k (176.0k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 87.4k (96.3k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 170.7k (197.4k) | 173.7k (195.9k) | 176.0k (192.0k) | 173.5k (191.9k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 98.9k (107.7k) | 18.0k (19.8k) | 18.2k (20.2k) | 18.1k (20.4k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 8.6k (9.8k) | 9.1k (9.8k) | 5.2k (5.9k) | 7.3k (7.9k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 74.3M (80.3M) | 816.4k (953.2k) | 1.3M (2.3M) | 606.5k (1.3M) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 982.7k (1.1M) | 8.8k (9.7k) | - | 5.8k (6.4k) |
| `makeOrders(100)` - nested objects and arrays out | 101.0k (107.1k) | 4.5k (5.0k) | - | 4.0k (4.5k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 36.8k (39.4k) | 37.2k (39.7k) | 36.4k (40.2k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 30.7k (34.0k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 72.3k (95.2k) | 72.9k (109.6k) | 66.6k (88.1k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 152.6k (166.1k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 11.8k (14.3k) | 11.0k (14.2k) | 10.2k (14.1k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 1.7M (3.0M) | 1.8M (3.0M) | 1.3M (1.8M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 7.2M (7.4M) | 260.6k (412.2k) | - | 28.2k (32.0k) |
| `for await (new RangeGen(1000))` - the same through an async generator class (napi-zig only), per item | - | 239.8k (291.5k) | - | - |
| **Iterators** | | | | |
| `for (countTo(1000))` - sync iterator (napi.Iterator; JS: function*), per item | 75.4M (81.1M) | 4.1M (4.5M) | - | - |
| `for (new CountGen(1000))` - the same through a sync generator class (napi-zig only), per item | - | 3.9M (4.4M) | - | - |

Run-to-run noise: a run's median is typically 2% away from the merged one (the median over cells of the median deviation; 5% at the 90th percentile).
<!-- /results:node -->

The two `for await` rows were re-measured for 1.18 (napi-zig 1.18,
napi-rs 3.16.3; same machine, five runs with `--filter 'range|RangeGen'
--batch-ms 100 --batches 11`, load average about 1.4 from other work):
they are not in `results/`, so `table.mjs` regenerating the tables from
there brings back the 1.17 numbers (napi-zig 34.7k and 33.9k, napi-rs
30.2k). See *Async iterators* below.

### Bun

Only implementations that load in Bun are shown.

<!-- results:bun -->
Bun 1.4.4, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-02.
Operations per second, higher is better: the median of 5 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 1.38G (1.51G) | 9.7M (10.5M) | 14.6M (16.1M) | 8.2M (9.4M) |
| `greet('napi-zig')` - short string in, string out | 1.49G (1.55G) | 5.3M (5.8M) | 5.5M (5.9M) | 4.5M (4.8M) |
| `midpoint(a, b)` - objects in, object out | 990.4M (1.26G) | 2.5M (2.7M) | 3.1M (3.3M) | 1.9M (2.1M) |
| `sumArray(1000 numbers)` - array conversion | 1.5M (1.7M) | 63.9k (69.0k) | 74.4k (81.4k) | 57.3k (64.2k) |
| `sumArray(1M numbers)` - large array in | 1.4k (1.6k) | 57 (61) | 74 (80) | 61 (67) |
| `makeArray(1M)` - large array out | 633 (808) | 46 (52) | 57 (65) | - |
| `fib(25)` - CPU-bound | 2.2k (2.4k) | 4.5k (4.9k) | 4.5k (4.9k) | 4.3k (4.8k) |
| `counter.inc()` - method call on a class instance | 905.1M (1.03G) | 9.8M (11.3M) | 11.5M (13.3M) | 4.2M (4.5M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 31.4M (35.4M) | 7.6M (8.4M) | 9.9M (10.5M) | 4.1M (4.4M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 31.0k (33.8k) | 543.1k (613.0k) | 338.9k (372.2k) | 155.8k (169.7k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 88.4k (95.4k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 154.4k (166.7k) | 175.1k (186.7k) | 173.6k (191.0k) | 168.2k (180.6k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 285.1k (309.5k) | 49.1k (55.0k) | 57.9k (64.2k) | 56.6k (58.9k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 6.4k (6.9k) | 12.7k (14.4k) | 8.8k (9.7k) | 10.5k (11.9k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 69.7M (76.9M) | 632.7k (817.7k) | 1.5M (1.9M) | 630.5k (933.8k) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 856.0k (939.5k) | 6.8k (7.5k) | - | 5.5k (6.0k) |
| `makeOrders(100)` - nested objects and arrays out | 108.9k (122.1k) | 5.1k (5.9k) | - | 3.7k (4.1k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 28.8k (33.1k) | 29.0k (31.1k) | 29.0k (32.3k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 32.9k (38.7k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 957.8k (1.0M) | 1.1M (1.2M) | 793.9k (894.2k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 162.6k (172.8k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 14.2k (16.2k) | 14.1k (15.6k) | 13.8k (15.4k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 2.5M (2.9M) | 2.9M (3.1M) | 1.8M (2.3M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 14.5M (15.2M) | 64.4k (72.2k) | - | 31.7k (35.2k) |
| `for await (new RangeGen(1000))` - the same through an async generator class (napi-zig only), per item | - | 63.9k (82.3k) | - | - |
| **Iterators** | | | | |
| `for (countTo(1000))` - sync iterator (napi.Iterator; JS: function*), per item | 309.2M (329.7M) | 3.8M (4.0M) | - | - |
| `for (new CountGen(1000))` - the same through a sync generator class (napi-zig only), per item | - | 3.5M (4.1M) | - | - |

Run-to-run noise: a run's median is typically 2% away from the merged one (the median over cells of the median deviation; 5% at the 90th percentile).
<!-- /results:bun -->

The two `for await` rows were re-measured for 1.18 under Bun 1.4.4, as
for Node.js above (1.17: napi-zig 28.2k and 28.1k, napi-rs 33.9k).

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
  version of this table (about napi-zig's speed then, 0.7x now). We did
  not profile why; one difference is that napi-rs 3 by default calls
  Node-API through function pointers it resolves at load time (its
  `dyn-symbols` feature).
- **Methods: napi-rs 3 checks the type tag on every call.** `counter.inc()`
  is 3.6x faster in napi-zig. napi-rs 3 calls
  `napi_check_object_type_tag` on `this` before every method (a private
  property lookup in V8); napi-zig relies on the V8 signature check that
  `napi_define_class` installs under Node.js and checks the tag only on
  hosts that do not enforce it (Bun, Deno, wasm), where the two are
  closer.
- **Small buffers: napi-rs's `Buffer` takes a reference.** napi-rs's
  `Buffer` parameter creates (and later deletes) a strong reference so the
  value may outlive the call; napi-zig's `napi.Buffer` is a borrowed slice.
  That is the 2.7x on `sumBuffer(64 B)`. (napi-rs's `&[u8]` / `BufferSlice`
  would avoid it; the benchmark keeps the idiomatic type.)
- **Large buffers: write hot loops with `@Vector`.** Zig 0.17.1 does not
  auto-vectorize the obvious scalar loop (`sumBufferScalar`, 6.8x slower),
  while clang does. `sumBuffer` is the same loop written with `@Vector`
  (ten lines, see `zig/lib.zig`): 1.8x faster than the auto-vectorized C.
  napi-rs's iterator fold over `Buffer` is not vectorized as well as the C
  loop. `upperAscii` uses `@Vector` for the same reason. `sumFloat64`,
  an ordered floating-point sum that no compiler may vectorize, is a tie:
  the loop is bound by the latency of the additions, and every side (JS
  included) lands within a few percent of the others; their per-run
  medians move together as this VM's clock varies (from about 170k to
  190k in these runs, 185k to 240k in earlier ones).
- **Strings.** Short strings are faster than the C baseline: they are read
  with one Node-API call into a stack buffer, the per-call allocator serves
  them from the native stack instead of `malloc`, and ASCII results are
  created as Latin-1. Large strings in (`utf8Length`) are a tie with C and
  napi-rs. Large strings out (`upperAscii`) are 1.75x faster than C, which
  passes UTF-8 to V8's decoder: napi-zig (like napi-rs 3) transcodes text
  that is mostly non-ASCII to UTF-16 or Latin-1 itself, which V8 only has
  to copy. See *Fixes* below for what this was before.
- **Nested objects.** Reading 100 orders (`summarizeOrders`) is 1.5x
  faster than napi-rs: napi-zig copies each string into the call's arena
  (mostly the stack buffer, then retained heap blocks), napi-rs allocates a
  `String` per field and a `Vec` per array. Building them (`makeOrders`)
  is 1.1x faster: the cost is the same Node-API calls on both sides.
- **Class churn.** `new Particle` is about 1.35x faster than napi-rs, and
  about 1.6x slower than C, which only wraps. Both napi-zig and napi-rs keep
  a weak reference and a map entry per instance (so that a native pointer
  returned to JS - `return self` - maps back to its object) and a type
  tag. Measured by removing them: the reference and the map are about 40%
  of napi-zig's construction + collection cost, the type tag almost
  nothing. This is the price of instance identity; a class that never
  needs it could skip it, which napi-zig does not offer today.
- **Async tasks are a tie** between napi-zig, C and napi-rs's `AsyncTask`:
  all of them are `napi_create_async_work` on the libuv pool, and a round
  trip (~30 us) is dominated by waking a pool thread and the JS thread. The
  napi-rs `async fn` (tokio) is slower one at a time but 1.8x faster with
  100 tasks in flight under Node.js (2.1x), where each completed async
  work item pays for its own callback scope and microtask checkpoint
  (under Bun the libuv-pool versions are 6-7x faster than tokio there).
  CPU-bound tasks
  (`fibAsync`) are a tie: the pool has 4 threads on every side.
- **Thread-safe functions.** 1.3x the calls per second of napi-rs, and
  within 10-15% of C: small plain arguments now travel in the call's
  data pointer (see *Fixes*), as the C version does; napi-rs boxes each
  value. This row swings most from run to run (a native thread and the JS
  thread hand off 10000 calls; the runs' medians ranged from 1.5M to 2.4M
  for napi-zig under Node.js), but the three sides move together.
- **Async iterators** (1.18): napi-zig about 9x napi-rs under Node.js
  and 2x under Bun. Until 1.17 both were at ~30k items/s (napi-zig about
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
- **Generator classes** (napi-zig only). A sync generator class
  (`for (new CountGen(1000))`) and `napi.Iterator` (`countTo`) are a tie,
  about 4M items/s under Node.js 22. Until 1.17 `napi.Iterator` was about
  20% behind (3.5M against 4.3M, alternating builds in one process): its
  `next` checked the object's type tag on every step (a private property
  lookup), where a class method relies on the receiver check V8 does for
  it, as for `counter.inc()`. Each iterator's `next` now knows its own
  object and checks the tag only for any other receiver (+20% under
  Node.js, +5% under Bun, where a class checks the tag as well). An async
  generator class and `napi.AsyncIterator` are a tie too (the same engine
  and the same steps; see *Async iterators* above for 1.18). 1.16 made a sync
  generator's `next`, `return` and `throw` call `napi_get_cb_info` once
  instead of twice (+4%, median of 40 paired rounds).

Under **Bun** every Node-API call is slower than under Node.js, so the
differences between bindings shrink: napi-zig stays ahead of napi-rs on
methods, small buffers, nested objects, async tasks in flight and
thread-safe functions, and most other rows are close. One row where
napi-zig is behind napi-rs under Bun only (the async iterator was another
until 1.18, above): `utf8Length(64 KiB)`, about 15% slower than C and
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

## Files

`results/*.json` are the raw runs behind the tables (`--json` output);
`table.mjs` regenerates the tables from them.
