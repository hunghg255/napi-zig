# API reference and stability

napi-zig follows semantic versioning from 1.0.0. This page lists the public
surface and says, for each part, whether it is **stable** (changes only in a
major release) or **experimental** (may change in a minor release; pin the
exact version if you depend on it).

Anything not listed here - in particular everything reachable only through
file imports such as `@import("binding/class.zig")`, the layout of instance boxes,
and the `napi.config`/`napi.typegen`/`napi.convert` namespaces beyond the
functions named below - is internal.

## Stable

1.22 promotes the CLI's `napi-zig build --watch` and `--run <cmd>` (1.18)
after a release cycle without changes: 1.20 last changed them (restarting
Zig when its watcher missed a change, Windows support, stopping when an IPC
parent disconnects), and 1.21 did not touch `cli/lib/watch.mjs` or
`cli/test/watch.test.mjs` (`git log v1.20.0..v1.21.0` lists no commit for
them), while CI runs the watch tests on Linux, macOS and Windows with
Node.js 22 and 24. What is stable is listed under
[CLI](#cli-hunghg255napi-zig-cli); the status lines' wording is not, and
`watch(options)` stays experimental with the rest of the programmatic API.

1.21 promotes a wasm package's `./load`, `./wasm` and `./worker` exports
and the threaded browser `load({ worker })` (1.15), with the main
package's re-exports of them (`<package>/<target>/load`, ..., 1.16) and
their declarations, after two release cycles without changes: 1.18 last
changed them (`typesVersions` entries for `node10`, and a `.node.mjs` entry
under each wasm package's `node` condition), and 1.19 and 1.20 did not
touch `cli/lib/wasm.mjs`, `cli/lib/esm.mjs`, `cli/lib/artifacts.mjs` or
`tests/bundlers` (`git log v1.18.0..v1.20.0` lists no commit for them),
while Vite, webpack, Rollup, esbuild and Parcel build and run them in CI,
and the pnpm-layout and type-resolution matrices pass. What is stable: the
export names, what each one is (the table under
[Bundlers](#bundlers)), `load(options)`'s options and the declared types;
not the file names inside the packages.

1.19 promotes the CLI's `napi-zig version` and `napi-zig doctor` (both
1.17) after a release cycle without changes: 1.18 did not touch
`cli/lib/version.mjs`, `cli/lib/doctor.mjs`, their tests or their
flags and help text (`git log v1.17.0..v1.18.0` lists no commit for
them), and CI runs their tests (`cd cli && npm test`) on Linux, macOS
and Windows with Node.js 22 and 24, and on Linux with 20.
What is stable is listed under [CLI](#cli-hunghg255napi-zig-cli): for
`doctor`, the `--json` report's fields and the exit code, not which
checks run or their wording. What 1.19 adds to `napi-zig new` - `--wasm`,
`--threads`, `--targets`, `--no-ci`, `--package-manager` and the files
they generate - is [experimental](#experimental) for a release.

1.18 promotes `napi.Latch(T)` / `napi.Channel(T)` and `napi_extends`
with generator classes (both 1.15) after a release cycle without
changes: 1.16 last changed them (`WouldDeadlock` for blocking waits on a
JS thread; a sync generator's hooks fetching the call's info once), and
1.17 did not touch `latch.zig`, `channel.zig`, `generator.zig` or the
class code (`git log v1.16.0..v1.17.0` lists no commit for them), and
their suites pass under Node.js, Bun, Deno, WebAssembly and Chromium. 1.18
does change what runs under an async generator class - the engine it
shares with `napi.AsyncIterator`, whose steps may now be handed to a pool
thread that waits for them (see `napi.AsyncIterator` below) - and so
under a `Channel` receiver read as an async iterator, but not their
contract: the order of steps and results, read-ahead, `return()` /
`throw()`, `napi.Poll` and when `deinit` runs are unchanged, and the
same suites pass. The wasm packages' `./load`, `./wasm` and `./worker`
exports stay [experimental](#experimental): 1.17 changed their
declarations.

1.16 promotes `napi.InstanceData(T)` (1.14) after a release cycle
without changes: 1.15 did not touch it, and its suites passed on every
system, runtime and browser in 1.15's CI (one job, macOS with Node.js
22, never got a runner and was cancelled; macOS with Node.js 24, Bun and
Deno passed). What 1.15 added - `napi.Latch(T)`
and `napi.Channel(T)`, `napi_extends` with generator classes, and a wasm
package's `./load`, `./wasm` and `./worker` exports - stays
[experimental](#experimental) for another release: 1.16 changes
`Latch` and `Channel` (their blocking waits fail with `WouldDeadlock` on
a JS thread instead of blocking it, and a task that cannot be made
releases the handle it was given). Every env an addon is loaded in now
gets napi-zig's per-env state at registration rather than on first use.

1.15 promotes generator classes (`napi_iterator = .sync` / `.async`, 1.12)
after a release cycle without changes: 1.13 changed the async flavour's
prototype, 1.14 did not touch them, and their suites passed on every
system, runtime and browser in 1.14's CI. What 1.15 adds - `napi_extends`
with generator classes, on either side - is [experimental](#experimental)
for a release; it changes nothing for a generator class that neither
extends nor is extended (its own box keeps its state where it always did).

1.15: `napi.Latch(T)` and `napi.Channel(T)`, ready-made ways to wait for
an event without keeping wakers by hand, are [experimental](#experimental)
for a release. The fix for #44 changes behaviour that was already stable: a
wait on a thread-safe function call (`callWait`, `Pending`) whose env is
torn down before the result is known - a promise the callback returned
still pending, or the call still queued - ends with `error.Closing`
instead of never.

1.14: `napi.InstanceData(T)`, a per-env value of the addon's own, is
[experimental](#experimental) for a release. Its fix (#35) changes
behaviour that was already stable: a `napi.Captured`, a
`ThreadsafeFunction` (and so a `ReadableStreamReader`) or a task's
`napi.Waker` used after its env is gone - a worker that exited or was
terminated - no longer reaches the host's freed memory (Node.js aborted in
`napi_call_threadsafe_function`): `deinit` / `release` only free
napi-zig's memory, a call fails with `error.Closing`, a wake does
nothing; and a `Captured` handed back to JS in another env throws.

1.13 promotes `throw()` on `napi.AsyncIterator` (1.12), which does not
change in 1.13. Generator classes stay [experimental](#experimental) for
another release: 1.13 changes the async flavour (its prototype now
inherits `%AsyncIteratorPrototype%`), and whether `napi_extends` can be
allowed with them is still open. 1.13 adds no new API; its fixes - the
results of aborted `napi.Async` tasks are released, type tags are per
addon, conversion errors name the failing path - change behaviour that
was already stable.

1.12 promotes what 1.11 added - `napi.ReadableStream` - after a release of
green CI on every system, runtime and browser (1.11.0's CI was fully
green); it does not change in 1.12. What 1.12 adds - generator classes
(`napi_iterator`) and `throw()` on `napi.AsyncIterator` - is
[experimental](#experimental) for a release.

1.11 promotes what 1.10 added - `napi_union`, `napi_members` for plain
objects, the caller's stack on async rejections, run-time classes and
properties (`napi.defineClass`, `napi.defineProperties`, `napi.Property`,
`napi.bind`) and `napi_init` - after a release of green CI on every
system, runtime and browser (1.10.0's CI was fully green once the duplex
keep-alive fix was in); none of them changes in 1.11. What 1.11 adds -
`napi.ReadableStream` - is [experimental](#experimental) for a release.

1.10 promotes what 1.9 added - `napi.ReadableStreamReader`, namespaces,
`napi_constructor = false` - and the results of thread-safe function calls
(`callWait`, `start` / `Pending`, experimental since 1.8 and changed in
1.9) after a release of green CI on every system, runtime and browser
(1.9.0's CI was fully green); none of them changes in 1.10. What 1.10
adds - `napi_union`, `napi_members` for plain objects, the caller's stack
on async rejections, run-time classes and properties (`napi.defineClass`,
`napi.defineProperties`, `napi.Property`, `napi.bind`) and `napi_init` -
is [experimental](#experimental) for a release.

1.9 promotes what 1.8 added - `napi.Outcome`, `napi.Captured`,
`napi_members`, `napi.External`, and the `napi.Waker` of a
`napi.spawnOnPool` job - after a release of green CI on every system,
runtime and browser (1.8.0's CI was green; one macOS job was cancelled for
lack of runner capacity, not a failure); their contract is unchanged in
1.9. The results of thread-safe function calls (`callWait`, `start` /
`Pending`) stay [experimental](#experimental) for one more release: 1.9
changes how a returned value is followed (as `await` does: a `then`
getter that throws rejects, and a native promise is followed with
`Promise.prototype.then`, not its own `then`). What 1.9 adds -
`napi.ReadableStreamReader`, namespaces, `napi_constructor = false` - is
experimental for a release.

1.8 promotes what 1.7 added - `napi.Poll` / `napi.Waker` for the work
function of a `napi.Async` task, and the browser/bundler entries of the
CLI's wasm packages (with the `exports` maps and memory bounds read from
the module) - after a release of green CI on every system, runtime and
browser; their contract is unchanged in 1.8 (the CLI now also points a
generated `browser.mjs` at the flavour in `napi.targets`). What 1.8 adds -
results of thread-safe function calls, `napi.Outcome`, `napi.Captured`,
`napi_members`, `napi.External`, a `napi.Waker` for `spawnOnPool` - is
[experimental](#experimental) for a release.

1.7 promoted what 1.6 added - `napi.Poll` / `napi.Waker` for the steps of
an `AsyncIterator` (`next`) and of a `Sink` (`write`), and a `close` that
waits, in a `Sink` and in a concurrent duplex - after a release of green CI
on every system, runtime and browser. Their contract is unchanged in 1.7:
`Poll` for `napi.Async` (new in 1.7, stable from 1.8) reuses
the same wake machinery (`waker.zig`'s hub: epoch, parked bits, one wake
function per env) without changing it, and adds its own task-side state.
The 1.7 additions to the CLI's wasm packages - the browser entry, the
`exports` maps, memory bounds read from the module - were experimental too
(stable from 1.8).

1.6 promoted what 1.5 added - steps of a concurrent duplex that wait
without a thread, `napi.Poll` / `napi.Waker` - after a release of green CI
on every system, runtime and browser; their contract is unchanged in 1.6.
1.6 also makes the CLI's `wasm32-wasi` / `wasm32-wasi-threads` target ids
stable, now that `artifacts` and the generated `index.js` package and load
a `.wasm` (tested end to end: build, `artifacts`, `npm pack`, install,
`require`). What 1.6 added on top - `napi.Poll` for `AsyncIterator` and
`Sink`, and a `close` that waits - stayed experimental for a release
(stable from 1.7): it reuses the stable machinery, but its
own contract (when a parked step ends on teardown or collection) is new
and has not been through a release of CI on macOS, Windows and the
browsers yet.

1.5 promoted the additions of 1.4 - the concurrent duplex
(`napi_duplex = .concurrent`), the shared `interface X<T>` of generic
classes in the `.d.ts`, and the delay-loaded import binding on Windows -
after a release of green CI on Linux, macOS and Windows, and the
WebAssembly targets (`wasm32-wasi` through emnapi, and
`wasm32-wasi-threads`) with the limitations listed
[below](#webassembly). (1.4 did the same for the additions of 1.3:
`Sink`, `Duplex`, `AsyncIterator` read-ahead, `Bytes`, `spawnOnPool`,
`Typed`, generic classes, static accessors, Bun and Deno.)

### Registration and conventions

| API | Notes |
| --- | --- |
| `napi.module(@This())` | Registers the pub declarations of the root file. Call once, in a `comptime` block. |
| pub `fn` | Exported as a JS function. `snake_case` names become `camelCase`; leading and trailing underscores are kept (from 1.23 a run of two or more leading ones too: `__napi_binding_target` is `__napiBindingTarget`, where it was `_NapiBindingTarget`). |
| pub `struct` with fields and a pub fn | Exported as a class: `init` is the constructor, `deinit(self)` / `deinit(self, env)` the finalizer, pub fns are methods (static when they take no `self`), fields are properties (read-only if the type holds pointers, hidden if the name starts with `_`). |
| pub plain `struct`, `enum`, `union(enum)` | Type-only: appear in the `.d.ts` as `interface` / string union / discriminated union. |
| other pub values | Exported as constants. |
| `pub const napi_kind = .object` / `.class` | Overrides the class heuristic for a struct. |
| `pub const napi_accessors = .{ .name = .{ .get = f, .set = g } }` | Computed properties of a class. |
| `pub const napi_extends = Base` | Inheritance by composition (the struct must embed exactly one `Base` field). With generator classes on either side from 1.15 (stable from 1.18; below). |
| `pub const napi_static_accessors = .{ .name = .{ .get = f, .set = g } }` | Static properties of a class: `get` takes no JS argument, `set` one; `static` / `static readonly` in the `.d.ts`. (1.3) |
| Generic classes | An exported instantiation of a type function (`pub const IntStack = Stack(i32);`) is a class named after its declaration, in JS and in the `.d.ts`, with parameter names and docs from the type function; a second export of the same instantiation is `export declare const B: typeof A` / `export type B = A`. (1.3) |
| Generic interfaces in the `.d.ts` | The instantiations of a type function also get `export interface Stack<T>` (the instance members every instantiation agrees on, in terms of the type parameters, named as in the type function) and `implements Stack<...>`. Type arguments are recognized by name in member signatures; a member typegen cannot generalize is left out rather than mistyped. (1.4; stable from 1.5) |
| `pub const napi_allocator: std.mem.Allocator` (root file) | Replaces the allocator napi-zig uses internally. |
| declarations named `napi_*` | Reserved for napi-zig; never exported. |
| `napi_members` | `pub const napi_members = .{ .member = .{ ... } }` in a class, by Zig member name (field, accessor, static accessor, pub fn): `.symbol = .iterator` (a `napi.Symbol.WellKnown`, now with `.dispose` / `.async_dispose`), `.symbol_for = "key"`, `.name = "jsName"`, `.writable`, `.enumerable`, `.configurable`. A missing well-known symbol fails the class definition (`Symbol.<name> is not available in this runtime`). `.d.ts`: `[Symbol.x]` members, `readonly` for `.writable = false` fields and accessors, `Symbol.for` members left out. Unknown members and options are compile errors. Deno ignores `.writable` on methods. A namespace (1.9) reads only `.name`; a plain struct (1.10; stable from 1.11) only `.name`, `.writable`, `.enumerable`, `.configurable`. (1.8; stable from 1.9) |

### Injected parameters

`napi.Env`, `std.mem.Allocator` (per-call arena), `napi.This`, and a method's
`self` (`T`, `*T`, `*const T`). They consume no JS argument.

### Type mapping

The table in [ARCHITECTURE.md](../ARCHITECTURE.md#type-mapping) is the
contract: the JS/TypeScript type each Zig type maps to, including the error
behaviour (`TypeError` for wrong types and non-integers, `RangeError` for
out-of-range numbers, integers beyond the safe range included (#19),
`err.code` = Zig error name for error unions). From 1.13 the
message of a `TypeError` or `RangeError` thrown while converting a value
nested in an argument starts with the path to it - `lines[1].at.x:
expected number, got string`: `[i]` for an element of an array, slice or
tuple, the property name (`["..."]` when it is not an identifier) for a
struct field, a union's tag or `value`, or a `napi.Record` entry, `["key"]`
/ `[n]` (else `[entry i]`) for a `napi.Map` value and `[entry i].key` for
its key. A top-level argument's message has no path; other exceptions
(an `Error` thrown by a getter, a Zig error) are left as they are. Only
the failure path pays for it.

### Types and functions

| API | Notes |
| --- | --- |
| `napi.Env` | `throw(kind, fmt, args)`, `throwValue`, `throwZigError`, `createZigError`, `takeException`, `isExceptionPending`, `check(status)`, `getUndefined/getNull/getGlobal`, `createString/createObject/createArray`, `typeOf`, `addCleanupHook/removeCleanupHook`, `raw` |
| `napi.Error`, `napi.ErrorKind` | `error{ PendingException, OutOfMemory }`; `.@"error"`, `.type_error`, `.range_error` |
| `napi.Value` | `from`, `as`, `typeOf`, `isNullish`, `isArray`, `get/set/has`, `at/setAt/len`, `call`, `ref`; fields `env`, `raw` |
| `napi.Ref` | `get(env)`, `deinit(env)` |
| `napi.This` | field `value` |
| `napi.Buffer`, `napi.ArrayBuffer`, `napi.TypedArray(T)` | field `data`; zero-copy as input, copied as output |
| `napi.OwnedBuffer` | fields `data`, `allocator`; zero-copy output |
| `napi.BigInt(i64 \| u64)` | field `value` |
| `napi.Date` | field `ms`; `seconds()`, `fromSeconds()`, `isValid()`, `max_ms`. An Invalid Date (`new Date(NaN)`) is refused as an argument with `RangeError: invalid date` - also for `?napi.Date`, where only `null` / `undefined` are null - so a `Date` from JS is always valid; `seconds()` needs a valid date (`isValid()`: not NaN, at most `max_ms` = 8.64e15 from the epoch), which one made in Zig need not be (#22) |
| `napi.Record(T)`, `napi.Map(K, V)` | field `entries` (`Entry{ key, value }`); `Record.get(key)`. A `Record` reads the object's own enumerable string keys - what `Object.keys` lists, not inherited ones (#16) |
| `napi.Function(fn (...) R)` | `call(args)`, `callAlloc(arena, args)`, `value()`. `call` is a compile error when converting `R` may allocate - strings, slices, `napi.Record`, `napi.Map`, `napi.Bytes`, and (from 1.12.1) any type with its own `fromNapi` that does not declare `napi_no_arena = true`; use `callAlloc` there |
| `napi.Async(T)` | `spawn(work_fn, args)`, `cancelOn(signal)`; work functions may take leading `std.mem.Allocator` and `napi.CancelToken` parameters, and a `napi.Waker` with a `napi.Poll(T)` result (below). A result the signal kept from being converted (it aborted after the work function returned) is released (from 1.13; leaked before): `napiAbandon` of `napi.External`, `napi.OwnedBuffer`, `napi.ExternalString`, iterators and streams (their `deinit`), the `deinit` of a class instance returned by value, through optionals, arrays, slices, plain structs, tuples and unions; a hook type of your own may declare `pub fn napiAbandon(self, env: napi.Env) void` (an [experimental](#experimental) hook) |
| `napi.Poll` for `napi.Async` | A work function may take a `napi.Waker` (injected, like the allocator and `napi.CancelToken`) and return `napi.Poll(T)` / `!napi.Poll(T)`: `.pending` gives its pool thread back and the work function runs again (same arguments, same arena) after `waker.wake()` - from any thread; a wake during the run is not lost, spurious wakes are harmless. A parked task keeps the process alive; aborting its `cancelOn` signal rejects it at once with `signal.reason`, without running it again. The waker may be called at any time while the process lives, even after the task settled (a late wake is ignored), so it can stay registered. Misuse (`Poll` without a `Waker`, the reverse, `napi.Async(napi.Poll(T))`) is a compile error. (1.7; stable from 1.8) |
| `napi.AbortSignal`, `napi.CancelToken` | `isAborted()`; `isCancelled()` |
| `napi.Promise(T)`, `napi.Deferred(T)` | `then(ctx, on_resolved, on_rejected)`; `init(env)`, `promise()`, `resolve`, `reject`, `rejectValue` |
| `napi.ThreadsafeFunction(fn (...) void)` | `call`, `callBlocking`, `acquire`, `release`, `abort`, `ref`, `unref` (results of calls: below). Once its env is gone (a worker that exited or was terminated) `call` / `callBlocking` / `start` / `acquire` fail with `error.Closing` and `release` / `abort` do nothing (1.14; before, they reached memory the host had freed) |
| `napi.Reference(T)` | fields `ptr`, `ref`; `deinit(env)` |
| `napi.Iterator(Iter)` | field `state`; `Iter.next(*Iter[, Allocator]) ?Item` or `!?Item`, optional `Iter.deinit` |
| `napi.AsyncIterator(Iter)` | fields `state`, `read_ahead` (1.3, default 0); same `Iter` contract as `Iterator`, but `next` runs on the thread pool and JS receives an `AsyncIterableIterator<Item>` (`for await`, `Readable.from`, `ReadableStream.from`). Calls are serialized; `return()` ends the iteration (`throw()`: below, 1.12); `deinit` runs on the JS thread (from 1.3), once the iteration is over - `return()` (a `break`), the end, an error, a `throw()` that ends it - and no step is in flight (a step in flight at `return()`: when it finishes), or when the object is collected if it never ends (from 1.15; before, only on collection). Items already read ahead are still handed out after the end; later calls answer `{ done: true }`. With `read_ahead = n` the producer runs up to `n` items ahead of the consumer and pauses when the buffer is full. From 1.18 the pool thread that ran a step may wait up to 50 us (spinning) for the next one, so a consumer that asks at once skips the pool's queue (several times the items per second; at most three pool threads wait at a time (two before 1.21, and two under Bun from 1.22), a thread goes back to the pool after 128 steps, and a slow consumer turns the wait off; not on WebAssembly) - which thread runs a step is not part of the contract. (1.2; `next` may also wait without a thread, see `napi.Poll` below) |
| `throw()` on `napi.AsyncIterator` (1.12; stable from 1.13) | `it.throw(value)`: with `pub fn throw(self: *Iter, [Allocator,] thrown) ...` in `Iter` (`thrown` converted on the JS thread, typically `napi.Captured`) a step runs the hook after the requests before it: `?Item` (an item, the iteration goes on; null: the end), an error, or `napi.Outcome(?Item)` (`.threw` rejects with the captured value itself). Without the hook the iteration ends at once (as `return()`) and the promise rejects with the value itself, whatever it is; so does `throw()` on a finished iterator. `return(value)` resolves `{ value, done: true }` (from 1.12; `undefined` before). |
| `napi.Sink(S)` | Fields `state`, `high_water_mark` (default 1). `S.write(self, [Allocator,] chunk) !void` on the thread pool, optional `close(self, [Allocator]) !void`, `abort(self) void`, `deinit(self) void`. A `WritableStream<Chunk>` in JS; `Writable.fromWeb` for a Node.js stream. (1.3) A write or close in flight when the stream is torn down rejects with the reason of the teardown if it fails or is cut short (from 1.6; before, a write woken by the teardown could reject with its own error, e.g. `Aborted`). |
| `napi.Duplex(D)` | Fields `state`, `writable_high_water_mark`, `readable_high_water_mark` (default 1). `write` / `close` as for `Sink`, plus `next(self, [Allocator]) !?Out` (`null`: nothing until the next write; after `close`, the end). `{ readable: ReadableStream<Out>; writable: WritableStream<In> }` in JS. A write runs once the output of the last one has been read; an error, abort or cancel on one side ends both, and a write or close cut short by it rejects with its reason (from 1.6). (1.3) |
| Concurrent duplex: `pub const napi_duplex = .concurrent;` in `D`, `napi.DuplexMode` | Socket-style `napi.Duplex`: a read step and a write/close step run at the same time (the value synchronizes what they share), `next` may block and `null` ends the readable side, `close` is a half-close; `readable_high_water_mark` defaults to 0 (read on demand); on teardown (error, abort, cancel) `abort(self)` runs at once on the JS thread and must wake blocked calls - from 1.6 also as `writer.abort()` is called, even while a write is in flight (the streams only call the sink's `abort` once it is over). A step that blocks keeps its stream and a pool thread until it returns (see `napi.Poll` for steps that wait without one). (1.4; stable from 1.5) |
| `napi.Poll(T)`, `napi.Waker` in a concurrent duplex | `next(self, [allocator,] waker) !napi.Poll(?Out)` and `write(self, [allocator,] waker, chunk) !napi.Poll(void)` may return `.pending` after arranging for `waker.wake()` (any thread, any number of times) to be called; the step then gives its pool thread back and runs again on a wake (a wake during the step is not lost; spurious wakes are harmless). Each step may use either form; a pending write keeps its chunk. A parked step keeps its stream - and the process - alive like a pending socket read; error, abort and cancel end it without running it again, the write rejected with the reason. The waker is the same for every step of a stream and valid until `deinit` returns. Misuse (`Poll` without a `Waker` or the reverse, `Poll` in a transform) is a compile error. (1.5; stable from 1.6) |
| `napi.Poll(T)`, `napi.Waker` in an `AsyncIterator`, a `Sink`, and for `close` | `AsyncIterator`: `next(self, [allocator,] waker) !napi.Poll(?Item)`; a parked step that a `next()` waits for keeps the process alive, `return()` ends it (every waiting `next()` resolves `done`), and collecting the iterator ends one nobody waits for (a read-ahead step). `Sink`: `write(self, [allocator,] waker, chunk) !napi.Poll(void)`, and in a `Sink` or a concurrent duplex `close(self, [allocator,] waker) !napi.Poll(void)` (e.g. a flush); `writer.abort(reason)` ends a parked or running write or close with `reason` as it is called (through the controller's `signal`, where the host has it), then the sink's `abort` runs. Same waker as the duplex (valid until `deinit` returns); misuse is a compile error. (1.6; stable from 1.7) |
| `napi.Bytes` | Field `data`: bytes copied from a string, typed array or `ArrayBuffer` into the call's arena; a `Uint8Array` as a result. (1.3) |
| `napi.Typed(T, "ts")` | Converted like `T`, spelled `ts` in the `.d.ts`; a pub constant of the root becomes `export type Name = ts`. (1.3) |
| `napi.Symbol` | `create(env, ?description)`, `forKey(env, key)`, `wellKnown(env, .iterator \| .async_iterator \| ...)`, `description(arena)`, `value()`; maps to `symbol` (1.2) |
| `napi.WeakRef` | `init(value)`, `deref(env) ?Value`, `deinit(env)`; as a parameter it accepts an object or function without keeping it alive; maps to `object` (1.2) |
| `napi.ExternalString(u8 \| u16)` | fields `data`, `allocator`; `supported()`. Latin-1 / UTF-16 result shared with the engine via Node-API 10 (`.napi_version = 10`, or dynamic binding on a host that has it), copied otherwise; maps to `string` (1.2) |
| `Value.getProperty / setProperty / hasProperty` | property access with a key of any convertible type, e.g. a `napi.Symbol` (1.2) |
| `napi.spawnDetached(f, args)`, `napi.thread_config` | Portable fire-and-forget threads; spawn options for threads you join yourself (1.1) |
| `napi.spawnOnPool(env, func, args)` | A fire-and-forget job on the `Async` pool (libuv natively, napi-zig's pool on threaded wasm). (1.3) |
| `napi.fromJs`, `napi.toJs`, `napi.jsName`, `napi.allocator` | Manual conversion, the name mapping, the internal allocator |
| `napi.Outcome(T)`, `napi.Captured` | `Outcome(T)`: `union(enum) { returned: T, threw: Captured }`, `unwrap()` (`error.JsException`, releasing the value), `deinit()`; as a result (of a function or a `napi.Async` task) `.returned` converts as `T` and `.threw` is thrown again, so a promise rejects with the very value JS threw; `.d.ts`: `T`. `Captured`: any JS value held by a reference (primitives too, below Node-API 10), `capture(env, value)`, `takePending(env)`, `value(env)`, `rethrow(env)`, `deinit()` from any thread (released on the JS thread later; once the env is gone - a worker that exited - it only frees napi-zig's memory, from 1.14: before, it reached memory the host had freed), `deinitOnJsThread(env)`; `value` / handing it to JS in another env than its own throws an `Error` (1.14); as a parameter it captures the argument (`unknown`); handed to JS (returned, passed to a JS function) it is released. (1.8; stable from 1.9) |
| `napi.External(T)` | Fields `ptr`, `raw`; `init(value)`, `create(value)`, `deinit(env)` (a value never handed to JS), `tag`; as a result a Node-API external owning the value, type-tagged with `T` and, from 1.13, the addon (a hash of `addAddon`'s `.name`, so another napi-zig addon's handles are refused even for a type of the same name) (finalizer: `T.deinit`, which may take an `Env`); as a parameter only an external with `T`'s tag (`TypeError` `expected an External(T)` otherwise). `.d.ts`: `ExternalObject<'T'>`, declared at the top of the file when used. (1.8; stable from 1.9) |
| `napi.Waker` for `napi.spawnOnPool` | A job that takes a `napi.Waker` and returns `napi.Poll(void)` / `!napi.Poll(void)` parks instead of holding a pool thread, like an `Async` work function; a parked job keeps the process alive. (1.8; stable from 1.9) |
| `napi.createFunction(env, name, func)` | A JS function made at run time from a Zig function, converted like an export (1.8) |
| `napi.ReadableStreamReader(T)`, `napi.ReadError` (1.9; stable from 1.10) | As a parameter a JS `ReadableStream<T>` (anything with `getReader()`; `TypeError` otherwise), locked for good. `next(alloc, waker) Poll(ReadError!Outcome(?T))` from any thread (one reader at a time): starts `reader.read()` on the JS thread when asked, `.pending` while it is in flight, then `.returned` with the chunk (converted as `T` on the JS thread like a thread-safe function's result, copied into `alloc`) or `null` at the end, `.threw` with the rejection (or a synchronous throw of `read`) as a `napi.Captured`; after the end, an error or a cancel it keeps returning `null`. `cancel(reason) ReadError!Cancel` (any thread, queued) and `cancelNow(env, reason) Error!Cancel` (JS thread of the stream's env, else an `Error`; the source's `cancel` has run when it returns; a reader without `cancel` or a synchronous throw is thrown) call `reader.cancel(reason)` (`undefined` for no reason) and end the reader at once, waking a waiting `next`; `Cancel` is a thread-safe function `Pending` (what `reader.cancel()` returned, followed like `await`). `share()` (another handle), `isEnded()`, `deinit()` (any thread; each handle once). Handed to `napi.Async(...).spawn` the task owns it (`napi_task_owned`) and releases it when it ends (or at once if the task cannot be made, from 1.16: it leaked before). `ReadError`: `Closing` (the env is going away), `OutOfMemory`, ... Not on single-threaded wasm (no thread-safe functions). |
| `napi.ReadableStream(Iter)` (1.11; stable from 1.12) | Fields `state`, `high_water_mark` (default 1), `class` (`?napi.Value`: the `ReadableStream` class to construct, e.g. a polyfill; null: `globalThis.ReadableStream`). `Iter` is an `AsyncIterator`'s (`next(self, [Allocator,] [Waker]) ?Item` / `!?Item` / `!napi.Poll(?Item)`, optional `deinit`), run on the pool one step per pull. A `ReadableStream<Item>` made with `new ReadableStream({ pull, cancel }, { highWaterMark })` (no `ReadableStream.from`, so Node.js 20 too): the stream pulls while its queue is below `high_water_mark` (0: only while a `read()` waits); `null` closes it, an error errors it (`read()` rejects with that error); `cancel(reason)` ends the iteration like `return()` (a parked step is not run again, what a running step produces is dropped). Once closed, errored or cancelled the stream lets go of the iterator, and `deinit` runs at once (or when the step in flight finishes; from 1.15 - before, when the iterator was collected). A pull waiting for a step - running or parked - holds the stream. A `class` that is not a function is a `TypeError`. Not on single-threaded wasm. |
| `napi.InstanceData(T)` (1.14; stable from 1.16) | A value of the addon's own per env (the main thread, each worker; on WebAssembly each instance), so that an addon never calls `napi_set_instance_data`, where napi-zig keeps its own per-env state (a call would replace it: classes, `Captured`, wakers and more break; a safe build panics with an explanation when the env's instance data is not napi-zig's). `get(env) ?*T`, `set(env, value) !*T` (replaces and `deinit`s the old value; the pointer stays the same), `getOrInit(env) !*T` (`T.init(env)` or `T.init()` if `T` has an `init`, which may fail, else `T{}`), `take(env) ?T` (removed, not `deinit`ed); JS thread. Each `T` has a slot of its own. At env teardown `T.deinit(self: *T)` or `deinit(self: *T, env)`, if declared, runs once, newest value first, after late calls from other threads have been stopped and before napi-zig frees its own state (so it may still delete references or release handles; JS cannot run). |
| `napi.Latch(T)`, `napi.Channel(T)` (1.15; stable from 1.18) | Waiting for an event without keeping wakers by hand. Both are reference-counted handles to shared state: `init`, `share()` (another handle), `deinit()` (any thread, once per handle; handed to `napi.Async(...).spawn` the task owns the handle and releases it when it ends - or at once if the task cannot be made, from 1.16). `Latch(T)` (`void` for no value; `T` copied as it is): `set(value) bool` (any thread; the first wins - false after that - and the value stays: no reset), `get() ?T`, `isSet()`, `poll(waker) error{OutOfMemory}!Poll(T)` (`.pending` registers the waker, each hub once, which `set` wakes), `forget(waker)`, `wait() error{WouldDeadlock}!T` / `timedWait(ns) error{ Timeout, WouldDeadlock }!T` (a blocked native thread; on a JS thread `WouldDeadlock` at once, set or not - from 1.16, before which they blocked), `task() Async(T)` (resolves with the value, holding no thread, with a handle of its own). `Channel(T)` (bounded, any number of senders, one receiver; values deep-copied like a thread-safe function's arguments, slices and `napi_sendable` handles included): `init(capacity)` (at least 1) is the first sender handle; `send(value) SendError!void` (`Full`, `Closed`, `OutOfMemory`), `sendWait(value)` (blocks while full; on a JS thread `WouldDeadlock` at once, from 1.16), `pollSend(waker, value) Poll(error{ Closed, OutOfMemory }!void)` (`.pending` while full, woken when there may be room), `forget(waker)`, `close()`, `isClosed()`, `receiver() error{AlreadyReceiving}!Receiver`. `Receiver`: `next(alloc, waker) !Poll(?T)` - the shape of a polling `AsyncIterator` / `ReadableStream` step, so `napi.AsyncIterator(Channel(T).Receiver)` is an `AsyncIterableIterator<T>` - and `nextWait(alloc) !?T` (blocks; on a JS thread `WouldDeadlock` at once, from 1.16); values come in order, copied into `alloc`; `null` once `close()` was called or every sender handle is gone and the rest was read; `deinit()` drops unread values and makes sends fail with `Closed`. A *stream*'s waker registered with `poll` / `pollSend` must be withdrawn with `forget` in that stream's `deinit` (a task's stays valid; the receiver withdraws its own). Needs threads (not single-threaded wasm). |
| Generator classes: `pub const napi_iterator = .sync` / `.async` (1.12; stable from 1.15) | In a class struct. Its `next`, `ret` and `throw` are hooks, not methods; the class gets `next(value?)`, `return(value?)`, `throw(e?)` and `[Symbol.iterator]()` (`.async`: `[Symbol.asyncIterator]()`) returning `this`; a sync class's prototype inherits `%IteratorPrototype%` (`Iterator.prototype`, so the iterator helpers work where the runtime has them); an async class's inherits `%AsyncIteratorPrototype%` (1.13), found without running a script as the prototype of the prototype of a `ReadableStream`'s async iterator, where the host has one (Node.js, Bun, Deno, Chromium, Firefox; otherwise it inherits nothing, as in 1.12). `.sync`: each hook is called like a method (`self: *T` first; `napi.Env`, `Allocator`, `napi.This` injected) with at most one JS argument, converted before the hook runs (a value that does not convert throws and changes nothing); `next` returns `?Item` / `!?Item` (null: done), `throw` `?Item` or `napi.Outcome(?Item)` (`.threw` rethrows), `ret` `void` or an optional final value. Results: `{ value, done: false }`, `{ value, done: true }` when `ret` gives a value, else `{ done: true }` (no `value` key, as napi-rs). Once done (null, `return()`, a failing hook, a `throw` that ends it) `next()` answers `{ done: true }` without calling the hook, `return(v)` `{ value: v, done: true }`, `throw(e)` throws `e`; without a `ret` / `throw` hook those calls just close the generator. A yielded value that does not convert throws and leaves it open. `.async`: the same calls return promises; the hooks run on the thread pool one step at a time, in request order, like `napi.AsyncIterator`'s `next` (`self: *T`, then optional `Allocator`, `napi.Waker` for `next` with a `napi.Poll(?Item)` result, and one value converted on the JS thread - not `napi.Value`; `napi.Captured` holds any JS value); results always have `value` (`undefined` when there is none). The instance is held while a step runs; its other methods may run on the JS thread meanwhile (share state through atomics or a lock). JS subclasses work, and from 1.15 `napi_extends` on either side (stable from 1.18, below). `.d.ts`: the protocol members, and `implements Iterator<Y, R, N>` / `AsyncIterator<Y, R, N>` unless `ret` takes something other than its final value. |
| `napi_extends` with generator classes (1.15; stable from 1.18) | A generator class may extend a class, be extended, or both (`napi_extends` as for any class). A plain class that extends a generator class inherits its protocol: the base's hooks run on the embedded base, and its prototype chain reaches `%IteratorPrototype%` / `%AsyncIteratorPrototype%` through the base's; a `next` or `throw` method of its own would replace the inherited member, so it is a compile error (make it a generator class instead). A generator class that extends a plain class has `next`, `return`, `throw` and `[Symbol.iterator]()` / `[Symbol.asyncIterator]()` on its own prototype, whose parent is the base's prototype (a prototype has one parent, and `instanceof Base` must hold): `for...of` / `for await` and spreading work, the iterator helpers only where the base's chain has them (`Iterator.from(instance)` otherwise). A generator class that extends another, of the same flavour (directly or through plain classes; mixing `.sync` and `.async` is a compile error), runs its own hooks, which must keep the base's types: the same item type, no final value or the same one, and the same argument type where both hooks take one (a compile error otherwise, as the `.d.ts` would not type-check). Each generator class in a chain keeps its own iteration state (async: its own engine) in the instance; where a host lets a base's method run on a derived instance (Bun, Deno, WebAssembly; V8 under Node.js throws `Illegal invocation`), the base's hooks run with the base's state, and an async base's steps may run alongside the derived class's. The most derived `deinit` runs once the instance is collected and no step uses it. `.d.ts`: `class D extends B implements Iterator<...>`. |
| Namespaces: `pub const napi_namespace = true` / `= someFn` (1.9; stable from 1.10) | A pub struct with the marker is a nested object of its pub decls (functions, classes, constants, namespaces), set as a property named like the decl; with a function, the namespace is that function (its members set on it). `napi_members = .{ .member = .{ .name = "js" } }` in a namespace renames a member (other options: compile error). `.d.ts`: `export declare namespace name { ... }` (merged with `export declare function name` for a callable one); types in namespaces are spelled qualified (`ns.inner.Type`) everywhere. Structs without the marker keep their meaning. |
| `pub const napi_constructor = false` (1.9; stable from 1.10) | A class JS cannot construct: `new` throws a `TypeError` naming it; instances come from Zig (factories, results). With `init`, a compile error. `.d.ts`: `private constructor()`. |
| `ThreadsafeFunction` results (1.8; stable from 1.10) | With a non-void return type `R` in the signature (`.d.ts`: `(...) => R \| Promise<R>`): `callWait(alloc, args) CallError!napi.Outcome(R)` blocks the calling thread until the callback returned - or a promise / thenable it returned settled - with `R` converted on the JS thread into `alloc` (a value that does not convert counts as a throw of the conversion's `TypeError`); `start(args) CallError!Pending` queues it, and `Pending` has `wait(alloc)`, `timedWait(alloc, ns)` (`error.Timeout`, the call stays pending), `poll(alloc, waker) Poll(CallError!Outcome(R))` for steps and tasks that take a `napi.Waker`, `isDone()`, `deinit()` (any thread; the result is discarded). Waiting on the JS thread returns `error.WouldDeadlock`. A call whose env is torn down (a worker that exits or is terminated) before its result is known - still queued, or a promise it returned still pending - ends with `error.Closing` (1.15, #44; before, the wait never ended and the reply leaked), as does one whose callback could not run because its worker was being terminated (before, `error.Unexpected`). `call` / `callBlocking` ignore the result. From 1.9 a returned value is followed as `await` follows it (a `then` getter that throws rejects; a native promise is followed even if its own `then` was replaced), and `napi.Bytes` may be an argument or result. Arguments may also be Zig errors (`anyerror`, `?anyerror`: `Error` objects with `message` and `code` = the name) and `napi_sendable` handles (`napi.Captured`, consumed when handed to JS). |
| `napi_union` (1.10; stable from 1.11) | `pub const napi_union = .{ .tag = "kind", .flatten = true }` in a `union(enum)`: the variant name sits in the property `.tag` (default `type`); with `.flatten` the payload's fields sit next to it (payloads: plain structs, whose defaults, optionals and `napi_members` apply, or `void`) instead of under `value`. Both directions; `.d.ts`: a discriminated union on the tag. Errors: `missing property 'kind' (Union)`, `invalid kind 'x' for union Union`, and `(Union.variant)` for a payload field. Compile errors: an unknown option, a flattened payload that is not a plain struct or `void`, a payload field named like the tag. |
| `napi_members` for plain structs (1.10; stable from 1.11) | `.name` (the key, both directions) and `.writable` / `.enumerable` / `.configurable` (the data property made on output; input ignores them). Any other option, or a name that is not a field, is a compile error. `.d.ts`: the renamed key, `readonly` for `.writable = false`. A struct with attributes is built with one `napi_define_properties`, others with assignments as before. |
| Caller's stack on async rejections (1.10; stable from 1.11) | A `napi.Async` promise records the JS frames of the call that starts it (an `Error` created then, formatted only on rejection); a rejection made as the task settles - a Zig error, or (natively) any error without frames of its own, such as one thrown by a result's `toNapi` - gets them (`Error: message` then the call's frames). Errors thrown by JS keep their stack. On WebAssembly only Zig errors of the work function get them (emnapi gives every error frames). Costs about 4.5 us per task on V8 in a loop of trivial tasks, so it is off by default; `pub const napi_async_stack_traces = true;` in the root turns it on. |
| `napi.defineClass`, `napi.defineProperties`, `napi.Property`, `napi.bind` (1.10; stable from 1.11) | `defineClass(env, name, constructor, properties) !Value` (the constructor gets the new object as `napi.This`), `defineProperties(object, properties) !void`. `Property.method(key, func, data)`, `.accessor(key, get, set, data)` (`get`/`set` may be `null`), `.value(key, value)`, `.with(.{ .writable, .enumerable, .configurable, .static })`; keys are strings, `napi.Symbol`s or values. Functions convert like exports. With `data` a `*D` (from `bind`), each function takes it first (`*D` / `*const D`; a compile error otherwise); `null` binds nothing. `bind(env, value) !*D` moves a value into memory the env owns; `D.deinit(self)` / `deinit(self, env)` runs once at env teardown, never on GC (accessors and methods can outlive their class). Decl literals work in `&[_]napi.Property{ .method(...) }`; a chained `.with` needs `napi.Property.method(...).with(...)`. |
| `napi_init` (1.10; stable from 1.11) | `pub fn napi_init(env: napi.Env, exports: napi.Value) void` / `!void` in the root runs once per env after the declarations are exported (an error fails the load). Not in the `.d.ts`. Another signature is a compile error. |
| custom conversion hooks | `fromNapi(env, raw, arena)`, `toNapi(self, env)`, `napi_ts = .{ .literal = "..." }` on your own types; `napi_no_arena = true` promises that `fromNapi` never uses `arena` (so `napi.Function.call` may return the type). A conversion to JS consumes its value, whether it succeeds or fails: from 1.23 a struct, tuple, union, array or slice whose conversion fails part way releases the members it had not converted yet (those converted are JS values the GC collects), as a class instance, a `napi.Iterator` and a `napi.Async` result already did - so a `toNapi` that can fail must release what it owns on that path too. |

### Build API (`build.zig`)

| API | Notes |
| --- | --- |
| `napi.addAddon(b, options)` | Options: `name`, `root_source_file`, `target`, `optimize`, `napi`, `imports`, `dts`, `napi_version`, `host_binding`, `link_libc`, `strip`. `link_libc` defaults to true, except on WebAssembly and (1.23) on Windows, where it is left to the addon: libc is linked when something the addon links needs it (a static library of C code built with `.link_libc = true`) - before, the default was `false` there and such a build failed until the addon set it. From 1.23 the `.d.ts` is generated from the addon's own module (`addon.module`), so imports, include paths, macros and C sources added to it after `addAddon` - a `b.addTranslateC(...)` module above all - are in the build that generates it too; before, it was a copy with only `options.imports`, and an addon whose declarations named a C type failed to build its declarations. |
| `*Addon` | Fields `lib`, `module`, `napi_module`, `node_file`, `node_file_name`, `dts_file`, `dts_file_name`, `dts_step` (the run step that writes the declarations; it also stops the build, with the fix, when the root file does not call `napi.module(@This())`, #24); `install(b)`, `installTo(b, step, dir)` |
| `HostBinding` | `.import` (default): the functions are imported by name and bound by the loader. On Windows they are delay-loaded (1.4; stable from 1.5): the addon imports nothing from its host, and each function is resolved on first use from the executable (`node.exe`, `bun.exe`, `deno.exe`, `electron.exe`, ...) or `node.dll` / `libnode.dll`, so import-bound addons load in Bun, Deno, Electron and renamed hosts; a function the host lacks fails when called, naming it. `.dynamic`: Node-API is located in the running process at load time (executable, `node.dll` / `libnode.dll`, module scan), so the addon works under any host executable name. The full test suite runs in both modes on Linux, macOS and Windows in CI, including loading from a renamed copy of the host. From 1.2 CI also loads the dynamically bound addon inside a real Electron (main, renderer and utility process) on all three systems, and from 1.5 the import-bound one too (delay-loaded from `electron.exe` on Windows). |
| Modules | `napi`, and `napi-sys` importable from an addon as `@import("napi-sys")` (the module exists from 1.1; its contents are experimental, see below) |
| Outputs | `<name>.node` and `index.d.ts` in the install prefix. The declarations describe the addon **as built for `target`** (from 1.2 the type model is computed for the target, not the build machine), so target-specific root files and target-dependent signatures are supported. |
| Targets | `x86_64`/`aarch64` on `linux-gnu`, `linux-musl`, `macos`, `windows-gnu`; `arm-linux-gnueabihf`; `x86-windows-gnu`; experimental: `riscv64-linux-gnu`, `x86_64-freebsd`, `aarch64-linux-android` (with the NDK's libc through `zig build --libc`); `wasm32-wasi`, and `wasm32-wasi` with the `atomics` and `bulk_memory` features (threaded), with `wasm_initial_memory` / `wasm_max_memory` (from 1.5; see [WebAssembly](#webassembly)) |

### CLI (`@hunghg255/napi-zig-cli`)

Commands `new`, `build`, `artifacts`, `publish`, `targets` and their flags as
printed by `napi-zig help` (except those listed as
[experimental](#experimental)); `build --watch [--run <cmd>]` (1.18,
stable from 1.22): keeps running and rebuilds the host platform (or each
`--target`, with `--debug` as for `build`) on every change, writing the
same files as `napi-zig build`; a change Zig's watcher missed restarts it;
where Zig cannot watch (or with `NAPI_ZIG_WATCH=node`) it watches the
project's own `*.zig`, `*.zon` and C files with `fs.watch`; `--run` reruns
the command after each build that changed the output; Ctrl+C, SIGTERM
(on Windows Ctrl+Break or closing the console window) or an IPC parent
disconnecting stops it and removes its cache folders - not the status
lines' wording, nor which other `build` options combine with `--watch`
beyond `--target` and `--debug`; `version` (1.17, stable from 1.19): one
version for the main and the `npm/<target>/` packages - without an
argument it syncs them to `package.json` (npm's `version` script), with
`<newversion>` or `major` ... `prerelease` (`--preid`) it bumps them all
and `package-lock.json`'s own version, without committing or tagging,
refusing out-of-sync packages or a dirty git working tree unless
`--force`; `--dry-run` writes nothing; `doctor` (1.17, stable from 1.19):
exit code 1 when a check fails with an error (warnings do not count), and
`--json` printing `{ ok, errors, warnings, dir, checks: [{ section,
status, message, hint? }] }` with `status` one of `ok`, `warning`,
`error`, `info` - which checks run, their sections and wording may
change in a minor release; the `napi` section of `package.json` (`name`,
`targets`, `dts`); output naming `<name>.<target>.node`; the target ids
listed by `napi-zig targets`, including `wasm32-wasi` and `wasm32-wasi-threads`
(stable from 1.6); the `npm/<target>/` package layout - for a wasm target
`<name>.<target>.wasm`, the loader `<name>.<target>.cjs` as `main` (plus
`<name>.<target>.worker.cjs` when threaded), dependencies on `@emnapi/core`
and `@emnapi/runtime` (and `@emnapi/wasi-threads`), and no `os`/`cpu`, so
it installs everywhere; the generated `index.js` loading order: the local
or prebuilt native binary for the platform, then `wasm32-wasi-threads`,
then `wasm32-wasi`; the browser entries of the wasm packages (1.7, stable
from 1.8): `<name>.<target>.browser.mjs` (plus
`<name>.<target>.browser-worker.mjs` when threaded), an ES module that
fetches the `.wasm` via `new URL(..., import.meta.url)`, instantiates on
import (`export default`, top-level await) and exports `load(options)`
(`wasm`, `wasi`, `context`; threaded also `memory`, `worker` (1.15), `reuseWorker`,
`onCreateWorker`), with a minimal browser WASI - from 1.15 a re-export of
`load` from `<name>.<target>.browser-load.mjs`, which holds the loader
and makes no instance on import (see [Bundlers](#bundlers) for its
`exports` entries, which are experimental); the wasm packages'
`browser` field and `exports` map (`node` -> the CommonJS loader,
`browser` / `import` -> the ES module); new projects' `browser.mjs` and
`exports` map - `artifacts` points a generated `browser.mjs` at
`wasm32-wasi` if it is in `napi.targets`, else `wasm32-wasi-threads`
(1.8); `napi.wasm` (`initialMemory`, `maxMemory`) in
`package.json` - from 1.7 an override that is no longer needed: the
loaders read the bounds from the module; the `NAPI_ZIG_ZIG` and `NAPI_ZIG_NPM`
environment variables (and, for `android-arm64`, `ANDROID_NDK_HOME`).

### WebAssembly

Stable from 1.5. `addAddon` with a `wasm32-wasi` target produces a module
for [emnapi](https://github.com/toyobayashi/emnapi): it imports Node-API
from the `napi` module and exports `napi_register_wasm_v1`, `malloc` and
`free`; with `atomics` it is threaded (shared memory, wasi-threads, no
libc). The loaders `examples/wasm/load.cjs` and
`examples/wasm-threads/load.cjs` (+ `worker.cjs`) are the reference loaders
and part of the contract: `load(path)` returns the exports;
the threaded one sizes the shared memory from the module's import of
`env.memory` (from 1.7; before, it assumed `addAddon`'s defaults) and still
takes `{ initialMemory, maxMemory }` (bytes) to override them.

What is tested: the full suites of the native `basic`, `class` and
`buffer` examples against `wasm32-wasi` builds and of `async` against a
threaded build, plus both wasm examples, under Node.js, Bun and Deno
(`test-wasm`, `test-bun`, `test-deno`); both wasm examples in headless
Chromium, Firefox and WebKit (`test-browser`), from 1.7 also through the
browser entries the CLI generates for them; from 1.15 both as the npm
packages `napi-zig artifacts` makes, in apps built with Vite (also its dev
server), webpack, Rollup and esbuild, in Chromium (`test-bundlers`,
`tests/bundlers/`): calls on a page with `wasm32-wasi`, and in a worker
with `wasm32-wasi-threads`, Async tasks on its pool included; from 1.16
also with Parcel (also its dev server), and installed in pnpm's layout.

| Limitation | Details |
| --- | --- |
| Single-threaded `wasm32-wasi` | no `std.Thread`, `Async`, `ThreadsafeFunction`, `spawnDetached`, `spawnOnPool` or streams; use the threaded target |
| Threaded pool | `Async`, `spawnOnPool` jobs and stream steps run on napi-zig's own bounded pool (`pub const napi_wasm_pool_size`, default 4), not emnapi's |
| Buffers are copies | emnapi gives native code a copy of a JS buffer's contents in wasm memory; what a call writes into a `Buffer` / `ArrayBuffer` / `TypedArray` argument is copied back when it returns (from 1.5), but not later writes on either side. For a view (a `Buffer`, a `subarray`) emnapi copies the whole `ArrayBuffer` behind it, on every call: pass a big buffer once with offsets, not in small pieces |
| Error messages | `napi_get_last_error_info` and `napi_get_node_version` are C functions of emnapi that a Zig build does not link: a failed call reports Node.js's text for its status, and the status (`Invalid argument (napi_invalid_arg)`; before 1.12.1 `Node-API call failed (napi_invalid_arg)`). Native builds report the host's own message (`An array was expected`) |
| Function names | emnapi only accepts identifiers as function names (`[Symbol.iterator]` functions are anonymous there) |
| `napi.WeakRef` | a JS `WeakRef` underneath: `deref()` keeps the target alive at least until the end of the current job |
| Instances | each `load()` is an instance with its own memory; a worker that loads the addon shares no Zig globals with the main thread |
| Threads | never `detach()` a wasm thread (`spawnDetached` instead); memory bounds are fixed at link time - the loaders read them from the module (from 1.7), a loader of your own must do the same (`cli/lib/wasm-memory.mjs`) |
| Browsers | the threaded module must run in a Web Worker of a cross-origin isolated page; `napi.Buffer` results need a `Buffer` polyfill; the CLI's browser loaders bring a minimal WASI (console, clocks, random bytes; no files) |
| Deno | Deno ignores emnapi's referenced `MessagePort`, so the reference loaders keep its event loop alive with a timer while work is pending; your own loader needs the same |
| Bun and threads | Bun (JavaScriptCore; seen in 1.4.4 and 1.4.5) can crash with `Segmentation fault at address 0x10` when one thread grows a shared `WebAssembly.Memory` - as napi-zig's allocator does when it needs memory - while a worker that instantiated a module on that memory is being terminated: the grow visits the dying worker's instance after its memory object was freed. emnapi terminates the worker of a thread that has finished (`spawnDetached`) unless told to reuse workers, so the reference loader and the CLI's Node.js loader pass `reuseWorker: true` under Bun: a finished thread's worker waits, unreferenced, for the next thread (as many idle workers as threads ever ran at once, until exit). A loader of your own under Bun needs the same. Workers are still torn down when the process exits. Not a napi-zig bug: a standalone script with no addon crashes the same way |

#### Bundlers

The browser entry finds the `.wasm` with `new URL('./x.wasm',
import.meta.url)` and, threaded, starts each thread with `new Worker(new
URL('./x.browser-worker.mjs', import.meta.url), { type: 'module' })`, then
instantiates on import. Vite and webpack copy the module and bundle the
worker, so `import addon from '<package>'` is all it takes; esbuild and
Rollup (without plugins for these patterns) leave both as they are. For
them a wasm package also exports (1.15, stable from 1.21):

| Export | What |
| --- | --- |
| `<wasm package>/load` | `load(options)` alone: no instance on import |
| `<wasm package>/wasm` | the `.wasm`, for an asset loader that gives its URL |
| `<wasm package>/worker` | threaded: what each thread runs, to bundle as an entry point of its own (a module worker) |

and the threaded `load()` takes `worker`, the URL of that bundle
(`onCreateWorker`, a function returning a `Worker`, still overrides it).
With the main package `<package>`, the wasm package is
`<package>-wasm32-wasi` or `<package>-wasm32-wasi-threads`.

**Through the main package** (1.16, stable from 1.21). pnpm (and other strict
package managers) lets an app import only its own dependencies, and the
wasm package is a dependency of the main package, not of the app. So the
main package re-exports it: `<package>/<target>/load`, `/wasm` and
`/worker` (`my-addon/wasm32-wasi-threads/load`, ...) are the exports
above, and `<package>/<target>` is that flavour's browser entry (for
browsers and bundlers only; `<package>` itself loads the flavour
`browser.mjs` points at). They work with every package manager, so the
setups below use them. `napi-zig artifacts` writes them to `wasm/<target>/`
in the main package (one-line modules that import the wasm package, with
their declarations), adds them to its `exports` map where missing (an
`exports` that is not a map of subpaths is left alone: the files are
reachable by path) and `wasm` to its `files`; `--clean` drops those of a
target no longer listed. Bundlers resolve an import from the real path of
the file it is in, which for these is inside the main package, where pnpm
links the wasm package. Tested in a pnpm (isolated) `node_modules` layout,
in which the apps could not import the wasm packages themselves.

**TypeScript** (1.16, stable from 1.21, as the exports). Each export above has
a `types` condition, and each browser entry a `.d.mts` next to it, which
TypeScript finds with a bundler's module resolution (`"moduleResolution":
"bundler"`). `load` is `load(options?: LoadOptions): Promise<Addon>`,
where `Addon` is the addon as its generated `.d.ts` describes it (the wasm
package carries the declarations of its own build, `<name>.<target>.d.mts`)
and `LoadOptions` lists `wasm`, `wasi`, `context` and, threaded, `worker`,
`onCreateWorker`, `reuseWorker` and `memory`; `/wasm` is a `string` (the
URL an asset loader gives); `/worker` a module without exports. They need
the DOM's types (`Response`, `Worker`) and `@emnapi/runtime`'s (a
dependency of the wasm package), not Node.js's.

**Every resolution mode** (1.17; `node10`, 1.18). Every condition of
every export of the main package and the wasm packages has its own
`types`, so TypeScript finds declarations with `"moduleResolution"`
`"node16"`, `"nodenext"` and `"bundler"`, from ES modules (`"type":
"module"`) and CommonJS files alike - and with `"node10"` (classic
`"node"`), which reads no `exports`, through `types` and `typesVersions`:

| Export | Node.js's resolution (`node16`, `nodenext`) | A bundler's resolution (`bundler`) | `node10` |
| --- | --- | --- | --- |
| `<package>` | `index.d.mts` for an import: the addon's exports by name and as the default export (1.18); `index.d.ts` for a `require()` (`index.js`'s `module.exports`) | `browser.d.mts`: the browser entry's default export (`Addon`) and `load()`, plus `index.js`'s exports - a bundler's resolution cannot tell a bundle for the web from one for Node.js; `index.d.ts` for a `require()` | `index.d.ts` |
| `<wasm package>` | `<name>.<target>.node.d.mts` for an import (by name and default, 1.18); `<name>.<target>.d.cts` for a `require()`: the addon, as the CommonJS loader's `module.exports` (no `load()`) | the browser entry's `.d.mts`: default export and `load()`; the `.d.cts` for a `require()` | the `.d.cts` |
| `<package>/<target>[/load\|/wasm\|/worker]`, `<wasm package>/load`, `/wasm`, `/worker` | the browser modules' `.d.mts` (ES modules: a CommonJS file reaches them with `import()`, or `import('...', { with: { 'resolution-mode': 'import' } })` for a type) | the same | the same, through `typesVersions` (1.18) |

`<name>.<target>.d.cts` is the addon's generated `.d.ts` again, which
`napi-zig build` writes next to the `.d.mts` and `artifacts` copies into
the wasm package. The main package's `"."` reads `{ "node": { "import": {
"types": "./index.d.mts", "default": "./index.mjs" }, "default": {
"types": "./index.d.ts", "default": "./index.js" } }, "browser": {
"types": "./browser.d.mts", "default": "./browser.mjs" }, "types": {
"import": "./browser.d.mts", "default": "./index.d.ts" }, "default":
"./index.js" }`: the `"types"` branch is only read by TypeScript (no
runtime or bundler matches it). New projects get `browser.d.mts` from
`napi-zig new`, and `artifacts` keeps it naming the flavour `browser.mjs`
loads; for a project made before 1.17 whose `"."` and `browser.mjs` are
still the generated ones, `artifacts` writes `browser.d.mts`, replaces
`"."` and adds it to `files`. With `"moduleResolution": "bundler"` for a
Node.js program, add `"customConditions": ["node"]` to get `index.d.ts`
alone. For `node10`, `artifacts` (1.18) adds a `typesVersions["*"]` entry
for each re-export subpath whose `exports` entry is the generated one
(into a `typesVersions` that has no version ranges of its own; `--clean`
removes them), and each wasm package lists its `load`, `wasm` and `worker`
there. Tested by `cd cli && npm test`: the packed packages of a new
project, installed as npm and pnpm lay them out, compiled with each mode
from an ES module app and a CommonJS one (`node10`: the CommonJS app with
`"module": "commonjs"`, the ES module app with `"module": "esnext"`;
`cli/test/type-matrix.mjs`), and checked by
[arethetypeswrong](https://github.com/arethetypeswrong/arethetypeswrong.github.io)
when it is installed (a dev dependency of the repository), under all of
its resolution modes.

**Named imports in Node.js** (1.18, experimental). `import { sum, Counter }
from '<package>'` works when the program runs, in Node.js, Bun and Deno,
as `import addon from '<package>'` and `require('<package>')` do.
`index.js` sets `module.exports` at run time, so Node.js (which finds the
names of a CommonJS module's exports by reading its source) sees none:
the `"node"` branch of `"."` sends an import to `index.mjs`, which imports
`index.js` and exports the addon as its default export and each of its
exports by name. The names are the addon's value exports (functions,
classes, constants, namespaces) in the declarations its build generated,
so `napi-zig build` writes `index.mjs` next to `index.js` (unless
`--out-dir` puts the build elsewhere) and `napi-zig artifacts` writes it
again from the `index.d.ts` it finds (in `--out-dir`, then next to
`package.json`); its declarations, `index.d.mts`, are a template file
(those of `index.d.ts`, plus the default export). Each wasm package has
the same for its CommonJS loader: `<name>.<target>.node.mjs` and
`<name>.<target>.node.d.mts`, under the `"import"` of its `"node"`
condition. A generated `index.mjs` starts with `// Generated by napi-zig:`;
one without that line is the project's own and is not overwritten. New
projects ignore `index.mjs` in git, as `index.d.ts`, upload it with the
binaries in their workflow, and test the named imports
(`test/esm.test.mjs`); `napi-zig publish` refuses a release whose `"."`
export names a missing file. For a project made with 1.17 (or before,
through the step above) whose `"."` and `index.js` are still the
generated ones, `artifacts` writes `index.d.mts`, replaces `"."` and adds
both files to `files`. Tested by `cd cli && npm test`: named imports of
the packed packages, natively and through each wasm build, in Node.js,
and in Bun and Deno when they are installed.

| Bundler | Setup (tested in `tests/bundlers/`) |
| --- | --- |
| Vite | `import addon from '<package>'`; threaded: `worker: { format: 'es' }` in `vite.config.js` (the thread worker imports emnapi, and the entry uses top-level await), and the COOP/COEP headers in `server.headers` / `preview.headers` |
| webpack 5 | `import addon from '<package>'`; nothing to configure |
| Rollup | `@rollup/plugin-node-resolve`, and `@rollup/plugin-url` (`include: ['**/*.wasm'], limit: 0`) for `import wasm from '<package>/<target>/wasm'`; `load({ wasm: new URL(wasm, import.meta.url) })` from `<package>/<target>/load`; threaded: `<package>/<target>/worker` as another `input` and `worker: new URL('./<its name>.js', import.meta.url)` |
| esbuild | `loader: { '.wasm': 'file' }`, `format: 'esm'`, then as with Rollup; threaded: `{ in: '<package>/<target>/worker', out: 'addon-thread' }` among `entryPoints` |
| Parcel 2 (1.16) | `const addon = await load()` with `load` from `<package>/<target>/load` - Parcel copies the `.wasm` and bundles the thread worker, but its dev server (no scope hoisting) and its classic workers break the browser entry's top-level await; in `package.json`: `"@parcel/resolver-default": { "packageExports": true }` (for the subpath), `"alias": { "buffer": false, "process": false }` (emnapi mentions both globals; or install the `buffer` and `process` polyfills), and threaded `"@parcel/bundler-default": { "minBundleSize": 100000000 }` (Parcel 2.16 fails to load a bundle shared by the app's worker and the thread workers: "Cannot find module"); COOP/COEP for `parcel serve` from a `.proxyrc.cjs` middleware |

For example, the worker of a threaded app built with esbuild:

```js
// esbuild app-worker.js addon-thread=my-addon/wasm32-wasi-threads/worker \
//   --bundle --format=esm --loader:.wasm=file --outdir=dist
import { load } from 'my-addon/wasm32-wasi-threads/load'
import wasm from 'my-addon/wasm32-wasi-threads/wasm'

const addon = await load({
  wasm: new URL(wasm, import.meta.url),
  worker: new URL('./addon-thread.js', import.meta.url),
})
```

## Experimental

| API | Why |
| --- | --- |
| `AddonOptions.delay_load` | A testing aid: the Windows delay-load path on other platforms. |
| `HostLookup` / `host_lookup = .scan` | A testing aid for the module-scan fallback. |
| `napi.sys` / the `napi-sys` module (raw Node-API declarations, `sig`, `bindHost`, `hostSource`, `isAvailable`); `napi.c` is the 1.0 alias | Mirrors the C API; grows with it, and signatures may gain precision (e.g. optional pointers). An addon built with napi-zig must not call `napi_set_instance_data` (napi-zig's per-env state lives there; use `napi.InstanceData(T)`). |
| `napi.Class(T)` (`define`, `defineIn`, `unwrap`, `wrapNew`, `existing`) | Escape hatch for manual class handling (`defineIn(env, Root)` is the naming-aware `define`, 1.3); the automatic path is the stable one. |
| `napi.typegen` (`describe`, `render`, `declarations`, `SourceInfo`) | The generated `.d.ts` *content* for stable features is stable; this Zig API for producing it is not. |
| `napi.convert` (`canConvert`, `problem`, `isSupported`, ...) | Introspection helpers used by the framework itself. |
| Numeric enums: `pub const napi_enum = .numeric;` in an `enum` (1.23) | New, for napi-rs's `#[napi] enum`. The enum crosses as its integer values (both ways) instead of its names, is exported as an object of its values (`{ Nearest: 0, Triangle: 1 }`: read-only, enumerable properties) and is `export declare enum Name { A = 0, ... }` in the `.d.ts` (field docs included; an unexported one is a union of its numbers). A number that is no variant throws an `Error` with `code` `InvalidArg` and napi-rs's message ``value `5` does not match any variant of enum `Filter` ``; a non-number is a `TypeError`. A non-exhaustive enum (`_`) takes any integer of its tag type. Values must be safe integers (checked at compile time). `.string` is the default, string-union behaviour. |
| `napi.Result(T)`, `napi.JsError` (1.23) | New: a result that is a value or a JS error with a message, an optional `code` and a class (`kind`: `.@"error"`, `.type_error`, `.range_error`) - napi-rs's `Error::new(Status::..., format!(...))`. Returned from an exported function it is `T` or a throw; as the result of a `napi.Async` task, `T` or a rejection, so a task can reject with a message it formats (`Result(T).failPrint(arena, code, fmt, args)`, `fail(code, message)`, or `.{ .err = .{ .message = m, .code = c, .kind = k } }`). `.d.ts`: `T`. `JsError.create(env)` / `throw(env)` for raw use; a `JsError` returned alone is an `Error` object, not a throw. A Zig error still rejects as before (`message` and `code` the error's name). |
| `napi.TypedArrayAny` (1.23) | New: a typed array of any element type as a parameter (`Int8Array` ... `BigUint64Array`, `Float16Array`; not a `DataView` or `ArrayBuffer`: `TypeError: expected a typed array`). Fields `kind` (a `napi.TypedArrayAny.Kind`, named after the class), `bytes` (zero-copy, as `napi.TypedArray(T)`), `len` (elements), `raw`; `slice(T) ?[]T` is the elements when `T` fits the kind (`u8` for a `Uint8Array`, a `Buffer` or a `Uint8ClampedArray`), `null` otherwise; `is(env, raw)` tests a value. As a result it is `raw`, or a new array of `kind` over `bytes`. Written back on WebAssembly like the other views. `.d.ts`: the union of the classes. |
| `napi_task_owned` hook (1.23: documented for an addon's own types) | `pub const napi_task_owned = true;` in a type with `pub fn deinit(self: *T) void` makes a value of it handed to `napi.Async(T).spawn(func, args)` the task's: `deinit` runs once the task is over - after the promise settled, or after an aborted task's work returned - or at once if the task cannot be made (out of memory; the promise rejects with `OutOfMemory`). `func` gets a copy and must not `deinit` it. napi-zig's `napi.Latch`, `napi.Channel` and `napi.ReadableStreamReader` use it; `deinit` runs on the JS thread but gets no `env` and may run while the env is torn down: it must not call Node-API. |
| `napi-zig build` keeps a hand-written `.d.ts` (1.23) | `napi-zig build` (and `--watch`) writes the generated declarations over `index.d.ts` (or `--dts`) only when that file is missing or starts with `// This file is generated by napi-zig.` - the first line of every generated one; a file without it is the project's own, kept, with a note on the first build. The generated file stays in the build's output (`zig-out`). |
| `Addon.addCpuVariant(b, options)`, `CpuVariantOptions` (1.23) | New: a file built again for another CPU of the addon's architecture and linked into it, for runtime CPU dispatch ("Runtime CPU dispatch" below; `examples/buffer`). The options and what the file sees (`@import("cpu_variant").name`) may change; napi-zig may grow a runtime check. |
| `napiAbandon(self, env)` hook | Resource release for arguments of aborted calls and (1.13) for results of `napi.Async` tasks that a signal aborted before they were converted. |
| Programmatic CLI API (`import { build } from '@hunghg255/napi-zig-cli'`) | Provided for build scripts; option names may be refined. |
| `napi-zig new --wasm`, `--threads`, `--targets <list>`, `--no-ci`, `--package-manager <pm>` (1.19) | New: starting points for a project - the initial `napi.targets` (validated; the workflow's test matrix follows them), the WebAssembly targets with emnapi as development dependencies, `build:wasm` and `demo` scripts, `test/wasm.test.mjs` and a browser demo (`demo/`, served by `demo/serve.mjs`), no workflow, and the package manager the workflow and the printed steps use (`npm`, `pnpm`, `yarn`, `bun`). The default (no flag) generates what 1.18 did, apart from the workflow's changes since. The files generated and the flags' names may still change. Also `newProject({ targets, wasm, threads, ci, packageManager })` in the programmatic API. From 1.21 the generated workflow tests on Node.js 22 and 24 (not 20), builds and publishes with Node.js 24, publishes with npm trusted publishing (OIDC: each package must trust the workflow on npmjs.com; an `NPM_TOKEN` secret still works for the others), installs Corepack from npm for Yarn, and uses the current major versions of the actions. |
| `darwin-universal` target id | The file format is standard; the loader lookup order may change. |
| Target ids `linux-arm-gnueabihf`, `linux-riscv64-gnu`, `win32-ia32`, `freebsd-x64`, `android-arm64` (1.14) | New. `android-arm64` needs the Android NDK (`ANDROID_NDK_HOME`). CI runs the example suites as `arm-linux-gnueabihf` (under QEMU) and `x86-windows-gnu` binaries; the riscv64, FreeBSD and Android builds are only cross-compiled, not run. |

## Zig toolchain notes

Three traps of the Zig toolchain (0.17), met porting `@napi-rs/image` to
napi-zig. They are not napi-zig's to fix, but an addon built with it meets
them, mostly as results that differ from another build's or as failures on
one platform only.

**compiler_rt's math functions can replace glibc's.** Zig's compiler_rt
defines weak `sinf`, `sin`, `cos`, `expf`, `exp`, `round`, ... (from
musl). They stay out of the link until something pulls compiler_rt's
objects in: any 128-bit integer division (`__udivti3`, `__divti3`: `u128 /
u128`, `@divTrunc` or `%` on `i128`), or on aarch64 libc++'s `long double`
code (`__lttf2` and the other 128-bit float helpers). Then those local
definitions win over glibc's inside the addon - for Zig's `@sin` /
`@exp` / `@round` too, which call libm - and results change in the last
bit for some inputs (about 0.1% of them on aarch64 in the image port,
enough to move a resized pixel by 1). Only Linux with glibc is affected:
on macOS, Windows and musl the builtins already call the C library, or
compiler_rt's is the C library's. What to do: avoid 128-bit division
(divide in 64 bits when both operands fit, or a shift-and-subtract loop),
and where results must match glibc bit for bit, look the function up at
run time - `std.c.dlsym(null, "sinf")` (`RTLD_DEFAULT`: compiler_rt's
copy is not in the dynamic symbol table) - and call it through a pointer.

**`@alignOf(std.c.max_align_t)` is 8 on some 64-bit targets.** Zig derives
it from `long double`, which is a `double` on aarch64-macos and on
aarch64- and x86_64-windows-msvc, so it is 8 there, while `malloc`
returns 16-byte aligned blocks (as on every other 64-bit target). An
allocator over `malloc` that trusts it as the alignment `malloc`
guarantees sends 16-byte requests (`u128`, `i128`, `@Vector`s, C++
`alignas(16)`) down its "larger alignment" path - and where it has none
(Windows: no `posix_memalign`, and `_aligned_malloc` needs its own free)
they fail as `OutOfMemory`, on those targets only. Use 16 on 64-bit
targets (`@max(@alignOf(std.c.max_align_t), 16)`), or `std.heap.c_allocator`
/ `napi.allocator`, which handle any alignment.

**`-m<feature>` C flags do not override the target's features.** Zig hands
clang the target CPU's whole feature set explicitly (`baseline` unless the
target says otherwise), and `-mavx2`, `-msse4.1`, ... in
`addCSourceFiles(.flags)` do not override it when cross-compiling for a
baseline CPU: files meant for AVX2 are built without it, or the build fails
on their intrinsics. Pass the feature to clang's front end instead:
`"-Xclang", "-target-feature", "-Xclang", "+avx2"` (one pair per feature,
with the features it implies: `+sse4.1` needs `+sse2`, `+sse3`, `+ssse3`).
Per-function `__attribute__((target("avx2")))` in C works as usual. For
Zig code, which has no per-function target features, see "Runtime CPU
dispatch" below.

### Runtime CPU dispatch

An addon is built for its target's baseline CPU (SSE2 on x86_64) so that
it loads on every machine; AVX2 code has to be picked at run time, on
CPUs that have it. Zig 0.17 has no per-function target features, and a
module of the addon's compilation is compiled for the compilation's CPU
whatever its own `target` says (its `builtin.cpu` follows the module, so
`std.simd.suggestVectorLength` gives 8 lanes, but the machine code is
built without AVX2), so each CPU level must be a compilation of its own.
`addon.addCpuVariant(b, options)` (1.23, experimental) builds one: the
file again, as an object for another CPU of the addon's architecture,
linked into the addon. The file reads the variant's name from
`@import("cpu_variant").name` and exports its functions under names that
include it; the addon declares them `extern` and picks one.
`examples/buffer` does this for a dot product (`src/kernel.zig`):

```zig
// build.zig
const t = target.result;
_ = addon.addCpuVariant(b, .{ .name = "baseline", .root_source_file = b.path("src/kernel.zig"),
    .cpu = std.Target.Cpu.Model.baseline(t.cpu.arch, t.os) });
if (t.cpu.arch == .x86_64)
    _ = addon.addCpuVariant(b, .{ .name = "x86_64_v3", .root_source_file = b.path("src/kernel.zig"),
        .cpu = &std.Target.x86.cpu.x86_64_v3 });

// src/kernel.zig
const variant = @import("cpu_variant");
fn dot(a: [*]const f32, b: [*]const f32, len: usize) callconv(.c) f64 { ... }
comptime {
    @export(&dot, .{ .name = "dot_" ++ variant.name, .visibility = .hidden });
}

// src/lib.zig
extern fn dot_baseline(a: [*]const f32, b: [*]const f32, len: usize) f64;
const dot_x86_64_v3 = if (builtin.cpu.arch == .x86_64) struct {
    extern fn dot_x86_64_v3(a: [*]const f32, b: [*]const f32, len: usize) f64;
}.dot_x86_64_v3 else dot_baseline;
```

`options`: `name` (letters, digits, `_`), `root_source_file`, `cpu` (a
`std.Target.Cpu.Model`; null: the addon's own CPU - which is the build
machine's with `-Dcpu=native`, hence `Model.baseline` above),
`cpu_features_add`, `imports`. It returns the object's compile step, or
null - building nothing - when `cpu` is a CPU of another architecture.
The object has the addon's optimize mode and is position-independent. A
file can be built as any number of variants, but the addon cannot import
it (it imports `cpu_variant`, which only a variant has): code both use
goes in a third file, which each imports.

The check is the addon's: on x86_64 the example asks `cpuid` once (leaf 1
for FMA, MOVBE, F16C, AVX and OSXSAVE, `xgetbv` for the OS saving the YMM
registers, leaf 7 for AVX2, BMI1 and BMI2, leaf 0x80000001 for LZCNT) and
keeps the answer - in a virtual machine each `cpuid` traps to the
hypervisor (about 40 us). On aarch64 NEON is the baseline already;
`getauxval(AT_HWCAP)` (Linux) or `sysctlbyname("hw.optional.arm.FEAT_...")`
(macOS) tell the extensions above it. napi-zig has no runtime helper for
it: `std.zig.system`'s detection is not public in Zig 0.17, and which
levels are worth building is the addon's choice. Measured in
`bench/README.md` (`zig build bench-cpu-dispatch`): 1.2-1.3x for the
dot product while the data is in the caches.

## Runtimes

napi-zig addons are Node-API addons; where Node-API is, they load.

| Runtime | Status | What is tested | Known gaps |
| --- | --- | --- | --- |
| Node.js >= 18.17 | stable | every example, both host bindings, release modes; Linux, macOS, Windows - CI runs Node.js 22 and 24, and 20 on Linux; also on arm64 Linux and Windows, as 32-bit Windows binaries (32-bit Node.js 22) and as `arm-linux-gnueabihf` binaries (Node.js `linux-armv7l` under QEMU) | 18 is supported (Node-API 8) but not run in CI |
| Electron | stable | the Electron example in the main process, a renderer and a utility process, with dynamic and (from 1.5) import host binding - delay-loaded from `electron.exe` on Windows; Linux, macOS, Windows | the renderer needs Node integration without context isolation or sandbox |
| Bun | stable (from 1.4; experimental in 1.3) | `zig build test-bun`: every native example with both host bindings (plus the delay-loaded variant off Windows), both wasm examples and the native examples' suites built for wasm, through `bun test` (the same `node:test` suites); Linux, macOS, Windows | Native methods are called with any `this` (napi-zig checks the type tag itself, so borrowing a base class method for a derived instance works). Conservative stack scanning can keep an object - and so its `deinit` - alive while a stack slot still points to it. `node:wasi` lacks `initialize` (the example loaders supply it). Terminating a worker while another thread grows a shared WebAssembly memory can crash Bun, so the threaded wasm loaders reuse workers there (see [WebAssembly](#webassembly)). Windows import binding works from 1.4 (delay-loaded); 1.3 needed dynamic host binding there. |
| Deno 2 | stable (from 1.4; experimental in 1.3) | `zig build test-deno`, as for Bun, through `deno test`; Linux, macOS, Windows | Native methods are called with any `this` (as for Bun). `napi_get_node_version` reports the release `"Deno"`. Calling a class constructor without `new` reports `undefined` as `new.target` (napi-zig throws the usual `TypeError`). Windows import binding as for Bun. |
| WebAssembly through emnapi | stable (from 1.5) | Node.js, Bun and Deno (`test-wasm`, `test-bun`, `test-deno`: both wasm examples and the native examples' suites); Chromium, Firefox and WebKit (`test-browser`, the wasm examples - also through the CLI's browser entries from 1.7 - all three required in CI); Vite, webpack, Rollup and esbuild in Chromium (`test-bundlers`, 1.15) | see [WebAssembly](#webassembly); method receivers are checked by napi-zig |

Every Node-API function napi-zig declares is exported by Bun 1.4 and Deno
2.9 on Linux; with dynamic host binding a function a host lacks fails with
an error naming it, and `napi.sys.isAvailable(name)` tells beforehand.

napi-zig type-checks the receiver of class getters and setters (fields,
`napi_accessors`) on every runtime, Node.js included: V8 checks `this`
only for methods.

## Supported versions

- Zig 0.17.x. Zig's reflection and build APIs changed substantially in 0.17
  and may change again; each napi-zig minor release names the Zig version it
  targets.
- Node.js 18.17 and later (Node-API version 8), for addons and the CLI
  (whose `engines` says the same; before 1.12.1 the CLI needed 20.15).
  CI tests Node.js 22 and 24 on Linux, macOS and Windows and 20 on Linux;
  18 is not run in CI. Bun 1.4 and Deno 2 (stable
  from napi-zig 1.4). emnapi 1.x for WebAssembly (stable from napi-zig 1.5).
