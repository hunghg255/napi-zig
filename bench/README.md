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
Node.js v22.23.5, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-01.
Operations per second, higher is better: the median of 5 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 678.0M (820.3M) | 28.1M (34.4M) | 38.1M (46.1M) | 17.9M (22.0M) |
| `greet('napi-zig')` - short string in, string out | 206.2M (244.2M) | 13.5M (16.6M) | 8.8M (10.6M) | 7.3M (8.9M) |
| `midpoint(a, b)` - objects in, object out | 226.5M (286.3M) | 2.9M (3.7M) | 3.0M (3.9M) | 2.6M (3.2M) |
| `sumArray(1000 numbers)` - array conversion | 1.6M (2.0M) | 35.8k (45.8k) | 38.6k (46.4k) | 34.8k (43.4k) |
| `fib(25)` - CPU-bound | 1.4k (1.6k) | 5.3k (6.4k) | 4.7k (5.9k) | 5.5k (6.3k) |
| `counter.inc()` - method call on a class instance | 174.1M (223.2M) | 16.9M (23.8M) | 20.2M (26.2M) | 4.7M (5.6M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 12.7M (16.4M) | 24.5M (31.2M) | 29.3M (37.5M) | 8.1M (10.7M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 19.9k (24.1k) | 534.7k (751.8k) | 379.3k (489.1k) | 177.3k (223.6k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 95.2k (123.5k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 193.1k (249.1k) | 193.2k (246.0k) | 193.3k (248.7k) | 232.4k (243.0k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 106.0k (135.1k) | 17.4k (21.7k) | 18.4k (22.4k) | 17.1k (21.2k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 9.8k (12.5k) | 8.4k (10.5k) | 5.1k (5.5k) | 7.7k (9.6k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 59.3M (68.2M) | 684.3k (900.9k) | 1.4M (2.3M) | 540.0k (975.6k) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 1.1M (1.4M) | 9.6k (11.8k) | - | 6.7k (8.5k) |
| `makeOrders(100)` - nested objects and arrays out | 99.5k (120.2k) | 5.0k (6.6k) | - | 4.3k (5.6k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 32.4k (36.3k) | 31.4k (35.6k) | 30.0k (33.7k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 26.2k (30.1k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 59.8k (80.9k) | 61.9k (80.1k) | 59.0k (75.6k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 107.6k (129.2k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 11.0k (13.0k) | 10.5k (14.1k) | 11.6k (15.3k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 2.7M (3.4M) | 3.0M (3.3M) | 1.4M (2.2M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 8.4M (10.8M) | 29.9k (36.5k) | - | 26.0k (34.5k) |

Run-to-run noise: a run's median is typically 3% away from the merged one (the median over cells of the median deviation; 8% at the 90th percentile).
<!-- /results:node -->

### Bun

Only implementations that load in Bun are shown.

<!-- results:bun -->
Bun 1.4.4, Zig 0.17.1, napi-rs 3.16.3 (rustc 1.97.0); linux-x64, Intel(R) Xeon(R) Processor @ 2.10GHz, 4 cores, 16 GiB; 2026-12-01.
Operations per second, higher is better: the median of 5 runs (each the median of 11 batches of ~100 ms after a warm-up), best batch in parentheses.

| Workload | plain JS | napi-zig | C (Node-API) | napi-rs |
| --- | ---: | ---: | ---: | ---: |
| **Calls and conversions** | | | | |
| `add(1, 2)` - call overhead | 1.49G (1.95G) | 6.7M (8.7M) | 7.8M (11.3M) | 6.0M (7.1M) |
| `greet('napi-zig')` - short string in, string out | 1.71G (1.95G) | 4.0M (5.4M) | 4.1M (5.2M) | 3.9M (4.8M) |
| `midpoint(a, b)` - objects in, object out | 1.03G (1.34G) | 2.5M (3.1M) | 2.6M (3.2M) | 1.7M (2.2M) |
| `sumArray(1000 numbers)` - array conversion | 1.6M (2.0M) | 79.2k (100.6k) | 85.8k (104.7k) | 69.5k (89.3k) |
| `fib(25)` - CPU-bound | 2.6k (3.1k) | 5.6k (6.7k) | 4.5k (5.6k) | 5.6k (7.2k) |
| `counter.inc()` - method call on a class instance | 945.9M (1.27G) | 6.4M (8.2M) | 7.1M (9.0M) | 4.1M (5.1M) |
| **Binary data** | | | | |
| `sumBuffer(64 B)` - zero-copy Buffer | 21.1M (25.4M) | 5.8M (7.8M) | 6.7M (8.8M) | 3.4M (4.5M) |
| `sumBuffer(64 KiB)` - a tight loop over bytes | 32.3k (44.1k) | 481.6k (690.9k) | 330.6k (462.8k) | 167.6k (213.2k) |
| `sumBufferScalar(64 KiB)` - the same loop without @Vector (napi-zig only) | - | 94.4k (118.5k) | - | - |
| `sumFloat64(8192 doubles)` - zero-copy Float64Array, ordered sum | 184.8k (237.9k) | 194.8k (232.2k) | 188.4k (235.5k) | 177.0k (231.8k) |
| **Strings** | | | | |
| `utf8Length(64 KiB)` - large UTF-8 string in (multi-byte) | 282.9k (379.4k) | 48.3k (64.7k) | 59.4k (78.1k) | 57.1k (76.8k) |
| `upperAscii(64 KiB)` - large UTF-8 string in and out | 6.0k (7.9k) | 8.0k (10.5k) | 7.1k (10.0k) | 7.0k (7.8k) |
| **Objects and classes** | | | | |
| `new Particle(x, y, z)` - class construction + GC/finalization churn | 36.2M (49.7M) | 552.9k (817.1k) | 1.2M (1.4M) | 508.4k (629.8k) |
| `summarizeOrders(100 orders)` - nested objects and arrays in | 898.6k (989.9k) | 7.4k (8.4k) | - | 5.9k (7.0k) |
| `makeOrders(100)` - nested objects and arrays out | 29.7k (36.2k) | 4.8k (5.7k) | - | 3.9k (4.6k) |
| **Async and threads** | | | | |
| `await addAsync(1, 2)` - one task round trip at a time (napi-rs: AsyncTask) | - | 24.0k (27.8k) | 25.3k (28.8k) | 23.5k (28.3k) |
| `await addAsyncFn(1, 2)` - the same as a napi-rs `async fn` (tokio) | - | - | - | 26.6k (33.1k) |
| `100 x addAsync(1, 2)` - tasks in flight together, per task | - | 716.8k (819.7k) | 714.9k (817.5k) | 558.7k (714.6k) |
| `100 x addAsyncFn(1, 2)` - the same as a napi-rs `async fn`, per task | - | - | - | 126.1k (148.1k) |
| `8 x fibAsync(25)` - CPU-bound tasks on the pool, per task | - | 12.9k (17.4k) | 14.6k (16.2k) | 14.1k (17.4k) |
| `callFromThread(10000, cb)` - thread-safe function calls from a native thread, per call | - | 2.6M (3.2M) | 2.6M (3.1M) | 1.4M (1.8M) |
| `for await (range(1000))` - async iterator, each step off the JS thread, per item | 15.5M (21.8M) | 22.9k (26.5k) | - | 23.5k (30.3k) |

Run-to-run noise: a run's median is typically 3% away from the merged one (the median over cells of the median deviation; 8% at the 90th percentile).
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
| `countTo`, `CountGen`, `RangeGen` (1.16) | `napi.Iterator(Count)`; generator classes (`napi_iterator = .sync` / `.async`) whose `next` hook steps the same state as `countTo` / `range` | - | napi-zig only (plain JS: a `function*` for `countTo`): what a generator class costs over the iterator types. Not yet in the tables above, which predate them. |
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
- **Call overhead: napi-zig is within about 25% of hand-written C, and
  ahead of napi-rs 3.** The gap to C on `add` is the integer validation
  napi-zig does (it rejects `1.5` and out-of-range values where
  `napi_get_value_int32` silently truncates). Relative to napi-zig and C,
  napi-rs 3 is slower per call than napi-rs 2.16 was in the previous
  version of this table (about napi-zig's speed then, 0.65x now). We did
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
  That is the 3x on `sumBuffer(64 B)`. (napi-rs's `&[u8]` / `BufferSlice`
  would avoid it; the benchmark keeps the idiomatic type.)
- **Large buffers: write hot loops with `@Vector`.** Zig 0.17.1 does not
  auto-vectorize the obvious scalar loop (`sumBufferScalar`, 5.6x slower),
  while clang does. `sumBuffer` is the same loop written with `@Vector`
  (ten lines, see `zig/lib.zig`): 1.4x faster than the auto-vectorized C.
  napi-rs's iterator fold over `Buffer` is not vectorized as well as the C
  loop. `upperAscii` uses `@Vector` for the same reason. `sumFloat64`,
  an ordered floating-point sum that no compiler may vectorize, is a tie:
  the loop is bound by the latency of the additions, and the per-run
  medians of every side (JS included) range from about 185k to 240k as
  this VM's clock varies, so napi-rs's higher merged cell under Node.js is
  noise.
- **Strings.** Short strings are faster than the C baseline: they are read
  with one Node-API call into a stack buffer, the per-call allocator serves
  them from the native stack instead of `malloc`, and ASCII results are
  created as Latin-1. Large strings in (`utf8Length`) are a tie with C and
  napi-rs. Large strings out (`upperAscii`) are 1.6x faster than C, which
  passes UTF-8 to V8's decoder: napi-zig (like napi-rs 3) transcodes text
  that is mostly non-ASCII to UTF-16 or Latin-1 itself, which V8 only has
  to copy. See *Fixes* below for what this was before.
- **Nested objects.** Reading 100 orders (`summarizeOrders`) is 1.4x
  faster than napi-rs: napi-zig copies each string into the call's arena
  (mostly the stack buffer, then retained heap blocks), napi-rs allocates a
  `String` per field and a `Vec` per array. Building them (`makeOrders`)
  is 1.15x faster: the cost is the same Node-API calls on both sides.
- **Class churn.** `new Particle` is about 1.3x faster than napi-rs, and
  about 2x slower than C, which only wraps. Both napi-zig and napi-rs keep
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
  100 tasks in flight under Node.js, where each completed async work item
  pays for its own callback scope and microtask checkpoint (under Bun the
  libuv-pool versions are 5-6x faster than tokio there). CPU-bound tasks
  (`fibAsync`) are a tie: the pool has 4 threads on every side.
- **Thread-safe functions.** 2x the calls per second of napi-rs, and
  within 10% of C: small plain arguments now travel in the call's data
  pointer (see *Fixes*), as the C version does; napi-rs boxes each value.
- **Async iterators** are close to napi-rs (napi-zig about 15% ahead under
  Node.js, a tie under Bun): one step off the JS thread and one promise
  per item, ~30 k items/s on either. For many small items, yield them in
  batches.
- **Generator classes** (1.16 rows, napi-zig only; measured apart from the
  tables, on the same VM while it was busy, alternating builds in one
  process). A sync generator class steps about 4.3M items/s under Node.js
  22 (`for (new CountGen(1000))`), about 20% more than `napi.Iterator`
  (3.5M), whose `next` checks the object's type tag on every step (a
  private property lookup) where a class method relies on the receiver
  check V8 does for it, as for `counter.inc()`. An async generator class
  and `napi.AsyncIterator` are a tie when measured alternately (one step
  on the pool and one promise per item each); on the busy VM both swung
  between about 15k and 180k items/s from batch to batch, so a single `zig
  build bench` run can show either far ahead. 1.15 added a second
  `napi_get_cb_info` to every call of a sync generator's `next`, `return`
  and `throw` (the receiver has to be found before the arguments are
  decoded); 1.16 asks once and decodes from what it got: +4% on `for (new
  CountGen(1000))` and on hand-written `next()` loops under Node.js 22 and
  Bun 1.4.5 (median of 40 paired rounds; the `countTo` control row, whose
  code did not change, moved by under 3%).

Under **Bun** every Node-API call is slower than under Node.js, so the
differences between bindings shrink: most rows are a tie, napi-zig stays
ahead on methods, small buffers, nested objects, async tasks in flight and
thread-safe functions. One row where napi-zig is behind under Bun only:
`utf8Length(64 KiB)`, 15-20% slower than C and napi-rs. napi-zig makes
one more call per string than they do (the 256-byte stack-buffer attempt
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
