# napi-zig architecture

napi-zig lets you write Node.js native addons as plain Zig. There is no macro
layer and no code generator for bindings: every binding is derived at compile
time from `@typeInfo` of the user's root module.

```
user code (plain Zig)            napi-zig (comptime)                          Node.js
---------------------            ------------------------------------         ----------------
pub fn sum(a: i32, b: i32) i32   binding/module.zig   walk pub decls     -->  napi_register_module_v1
pub const Counter = struct {..}  binding/function.zig fn -> napi_callback
pub fn heavy() napi.Async(u64)   binding/class.zig    struct -> class
                                 convert/convert.zig  Zig <-> JS values
                                 async/work.zig       Async(T) -> Promise
                                 typegen/typegen.zig  same reflection -> index.d.ts
```

## Layers

The library is a stack of layers; a file only imports from its own layer or
the ones below it. (Two deliberate exceptions, both comptime-only: the
conversion engine asks `binding/class.zig` whether a struct is a class, and
function wrapping asks `async/work.zig` whether a return type is a task.)

```
            typegen/        .d.ts model, source parser, host executable
               |
            binding/        function wrapping, classes, module registration
           /        \
      async/        types/  Async, promises, thread-safe functions | Buffer, Date, Map, ...
           \        /
            convert/        the type-directed conversion engine
               |
            core/           Env, Value, config, naming, wasm heap
               |
            sys/            the raw Node-API C ABI          (also the standalone `napi-sys` module)
```

## Module boundaries

| File | Responsibility |
| --- | --- |
| **`src/sys/`** | **Module `napi-sys`: no dependencies, usable on its own.** |
| `sys/sys.zig` | The Node-API C ABI, declared by hand: types, a table of function types (`sig`), and generated call wrappers (`tools/gen_c_wrappers.py`). No `@cImport`, so no C toolchain or header is needed. How a call reaches the host (`binding`: load-time import, delay loading on Windows, dynamic), `bindHost()`, the missing-function stubs. |
| `sys/host.zig` | Finds the module of the running process that provides Node-API (executable, `node.dll`/`libnode.dll`, module scan; `dlsym` on POSIX), for dynamic binding and delay loading. |
| **`src/core/`** | |
| `core/env.zig` | `Env`: thin wrapper around `napi_env` - status checking, throwing, primitives, cleanup hooks, per-env instance data (class constructors, instance identity, the wake function of parked stream steps, the addon's own values), checked to be napi-zig's in safe builds; `live`, which envs are alive by serial, so that other threads' late calls into a dead env become no-ops (1.14, #35), and the results its JS has yet to settle for other threads, settled with `Closing` at its teardown (1.15, #44). |
| `core/instance_data.zig` | `InstanceData(T)` (1.14): a value of the addon's own per env, kept in a slot of napi-zig's instance data and released at teardown. |
| `core/value.zig` | `Value`: an untyped JS value handle plus object/array/function helpers. `Ref`, `This`. |
| `core/config.zig` | Build options (`typegen`, `napi_version`, `dynamic_host`) and the root-overridable `allocator`. |
| `core/naming.zig` | Comptime `snake_case` -> `camelCase`, shared by the runtime binding and typegen. |
| `core/wasm_heap.zig` | Thread-safe allocator for threaded WebAssembly (the standard library has none). |
| **`src/convert/`** | |
| `convert/convert.zig` | The conversion engine: `fromJs(T, env, value, arena)`, `toJs(env, value)`, `problem(T, dir, Root)`. Pure comptime dispatch on `@typeInfo`. `unionLayout` (`napi_union`: tag name, flattening) and `objectField` (a plain struct's keys and attributes from `napi_members`) (1.10), shared with typegen. `atPath` (1.13): a nested conversion that failed prefixes the path to the value to its error. `discard` (1.13): releases what a value that will never reach JS owns. Arrays and slices longer than `handle_scope_chunk` (1024) elements are converted a chunk at a time, each chunk in a handle scope of its own (#36): into JS always, from JS when the element type holds no handles (`napi.Value`, `napi.Function` and other types with their own conversion keep theirs until the call returns). |
| `convert/utf8.zig` | UTF-8 -> Latin-1 / UTF-16 transcoding (with validation) for `Env.createString`, which picks the form the engine copies fastest. |
| **`src/types/`** | **Wrapper types with custom conversions (`fromNapi` / `toNapi` hooks).** |
| `types/buffer.zig` | `Buffer`, `OwnedBuffer`, `ArrayBuffer`, `TypedArray(T)`, `TypedArrayAny` (1.23), `Bytes` (owned, copied into the arena). |
| `types/result.zig` | `JsError` and `Result(T)` (1.23): a value or a JS error with a message, code and class, thrown (or rejecting a task) when converted. |
| `types/typed.zig` | `Typed(T, ts)`: `T`'s conversion with a TypeScript spelling of your choice. |
| `types/bigint.zig`, `types/date.zig`, `types/collections.zig` | `BigInt(T)`; `Date`; `Record(T)`, `Map(K, V)`. |
| `types/js_function.zig` | `Function(Signature)`: a typed handle to a JS function. |
| `types/iterator.zig` | `Iterator(Iter)`: a Zig iterator as a JS iterable. |
| `types/symbol.zig`, `types/weak_ref.zig`, `types/external_string.zig` | `Symbol`; `WeakRef`; `ExternalString(u8 \| u16)` (Node-API 10, with a copying fallback). |
| `types/external.zig` | `External(T)`: a heap value behind a Node-API external, type-tagged with `T` (1.8). |
| `types/captured.zig` | `Captured` (any JS value held by a reference, sendable to other threads, released from any thread through a per-env queue - a no-op but for napi-zig's memory once the env is gone) and `Outcome(T)` (returned or threw; rethrows as a result) (1.8). |
| **`src/async/`** | |
| `async/work.zig` | `Async(T)`: a task off the JS thread, surfaced as a `Promise<T>`; `AbortSignal` / `CancelToken`; a work function that returns `napi.Poll` is parked and run again when woken (per-env pool of wakers). libuv pool natively, napi-zig's own pool on threaded wasm. A task records the caller's stack as it starts and gives it to a frameless rejection (1.10). A result the signal kept from being converted is `discard`ed (1.13). |
| `async/promise.zig` | `Promise(T)` (adopt and react to JS promises) and `Deferred(T)` (settle one by hand). |
| `async/threadsafe_function.zig` | `ThreadsafeFunction(Signature)`: call a JS callback from any thread; arguments are deep-copied per call (`napi_sendable` handles and error values pass as they are). A call may carry a reply (1.8): the JS thread converts the result (awaiting a returned thenable) or captures the exception, and the caller waits on an event or polls with a `Waker` (`callWait`, `start` -> `Pending`); a reply not settled when its env goes is settled with `Closing` (1.15, #44). |
| `async/thread.zig` | `spawnDetached`: fire-and-forget threads that are also safe on wasi-threads; `spawnOnPool`: a fire-and-forget job on the `Async` pool (one that takes a `Waker` is an `Async(void)` task that polls, 1.8). |
| `async/async_iterator.zig` | `AsyncIterator(Iter)`: a Zig iterator stepped on the thread pool, an `AsyncIterableIterator` in JS; steps are scheduled from the JS thread (queued `next()` / `return()` / `throw()` requests, bounded `read_ahead`); a `next` that returns `napi.Poll` parks until woken (`waker.zig`). The state machine is `Engine(T, mode)`, which also steps a value it borrows from a class instance (async generator classes, 1.12). |
| `async/readable_stream.zig` | `ReadableStream(Iter)` (1.11): an `AsyncIterator` handed to JS inside a `ReadableStream` the host constructs; the underlying source's `pull` / `cancel` are native functions that call the iterator's `next()` / `return()` and enqueue, close or error through the controller. |
| `async/stream_reader.zig` | `ReadableStreamReader(T)` (1.9): a JS `ReadableStream` read from Zig. Two thread-safe functions whose JS callbacks are native functions bound to the JS reader (`read`, `cancel`), built on the reply machinery of `threadsafe_function.zig`; a refcounted state (spin lock) holds the read in flight and the `Waker` of the `next` waiting for it, which a cancel wakes. |
| `async/stream.zig` | `Sink(S)` (a `WritableStream`) and `Duplex(D)` (a `{ readable, writable }` pair, a transform or - `napi_duplex = .concurrent` - socket-style): one engine that schedules write, read, close and abort steps on the pool, one at a time, or one per lane (read, write) for a concurrent duplex; a sink's or a concurrent duplex's steps may also park until woken (`waker.zig`). Teardown (error, abort, cancel, the writable's abort signal) records its reason, which a write or close cut short rejects with. |
| `async/waker.zig` | `Poll(T)` and `Waker`: stream steps (a concurrent duplex's, a sink's, an async iterator's) and `Async` work functions that return `.pending` are parked and run again when woken from any thread (an epoch counter, and one thread-safe function per env that posts parked streams and tasks to the JS thread). |
| `async/latch.zig` | `Latch(T)` (1.15; stable from 1.18): a one-shot event with a value; a reference-counted handle whose state keeps the wakers of the steps that poll it (deduplicated by hub) and an `std.Io.Event` for blocked threads; `task()` is an `Async` work function that polls it. |
| `async/channel.zig` | `Channel(T)` (1.15; stable from 1.18): a bounded ring from any number of sender handles to one `Receiver` (an `AsyncIterator` state: `next(alloc, waker)`); values deep-copied with the thread-safe functions' `clone`, into an arena per value when `T` points to memory; one lock, a condition for blocked threads, the receiver's waker and those of senders waiting for room. Ends when the last sender handle goes or on `close`. |
| `async/step.zig` | Internal: a pool step whose outcome native code handles on the JS thread (`Async.startNative`); `Lane` (1.18), the steps of one async iterator - from 1.19 also of a sink, a transform, or one side of a concurrent duplex - where the pool thread of a step may wait for the next (item 35); and `Held`, a reference to any JS value. |
| `async/wasm_pool.zig` | The bounded thread pool `Async` uses on threaded WebAssembly (queue + futex on wasm atomics). |
| **`src/binding/`** | |
| `binding/function.zig` | `callback(fn, Self)` turns a Zig function or method into a `napi_callback`: argument decoding, injected parameters, the per-call allocator, error union -> JS exception. `boundCallback(fn, Self, Bound)` (1.10): the same with a first parameter taken from the callback's data pointer. `validate` for named compile errors. |
| `binding/generator.zig` | Generator classes (1.12, `napi_iterator`): the `next` / `return` / `throw` / `[Symbol.iterator]` members of a class whose instances are iterators - sync ones run the hooks on the JS thread with a done flag in the instance's box, async ones queue requests on an `async_iterator.Engine` that borrows the instance's value; with `napi_extends` (1.15) the state of each generator class of the chain, found through the class info; linking the prototype to `%IteratorPrototype%`; checks and the signature typegen reads. |
| `binding/class.zig` | `Class(T)`: struct -> JS class (`init`, methods, field, `napi_accessors` and `napi_static_accessors` properties, `napi_extends`, `deinit`), named after its export (`defineIn`); `napi_members` (1.8) re-keys members (well-known / `Symbol.for` symbols, other names) and sets their attributes. `Reference(T)`. |
| `binding/module.zig` | `module(Root)`: exports `napi_register_module_v1` and registers every pub decl; a `napi_namespace` struct (1.9) is registered the same way into a nested object (or function); then the root's `napi_init(env, exports)`, if any (1.10). |
| `binding/property.zig` | Run-time classes and properties (1.10): `Property` (method, accessor, value; string or symbol key; attributes), `defineClass`, `defineProperties`, and `bind` (data owned by the env, released by a cleanup hook) for functions bound to data - `function.zig`'s callbacks with a bound first parameter read from the Node-API data pointer. |
| **`src/typegen/`** | |
| `typegen/typegen.zig` | `describe(Root)`: comptime model of the exports, built from the same predicates the runtime uses. `render`: prints it as `.d.ts`. |
| `typegen/source.zig` | `SourceInfo`: parameter names and doc comments recovered from the addon source with `std.zig.Ast`. |
| `typegen/embed.zig` | Root of an object file compiled **for the target** that contains nothing but the model, as JSON between two markers. It imports the addon's own module (1.23), with whatever the build added to it (C imports, include paths, macros, objects); its `napi_zig_typegen_model` declaration puts `napi` into typegen mode (`core/config.zig`). |
| `typegen/main.zig` | Host executable run by the build: `typegen <out.d.ts> <model.o> [root.zig]` reads the model out of the object file and prints the declarations; it fails the build when the root does not call `napi.module` (#24). |
| **Roots** | |
| `src/napi.zig` | The public API: re-exports of everything above. |
| `src/wasm_threads_root.zig` | Root file placed in front of an addon in threaded wasm builds (installs the page allocator). |
| **`build/`** | **Build-time code, not part of the library.** |
| `build/addon.zig` | `addAddon`, `Addon`, `AddonOptions`: `.node` / `.wasm` output, typegen step; `nodeImportLibrary` for C code linked the traditional way. Re-exported by `build.zig`. |
| `build/dev.zig` | Steps for developing napi-zig: unit tests, compile-error fixtures, PE import checks, examples and their suites (import, dynamic and delay-loaded builds), wasm, benchmarks. |

### Key interfaces

```zig
// convert/convert.zig
pub fn fromJs(comptime T: type, env: Env, v: c.napi_value, arena: Allocator) Error!T
pub fn toJs(env: Env, value: anytype) Error!c.napi_value
pub fn isSupported(comptime T: type) bool

// custom conversions: any struct/union/enum may opt in by declaring
pub fn fromNapi(env: Env, v: c.napi_value, arena: Allocator) Error!@This()
pub fn toNapi(self: @This(), env: Env) Error!c.napi_value
pub const napi_ts = .{ .literal = "..." };     // what typegen prints; also .promise = T, .function = fn (...) R
pub fn napiAbandon(self: @This(), env: Env) void        // optional: release a resource if the call is aborted
                                                        // (an argument, or an Async result never converted, 1.13)

// binding/function.zig
pub fn callback(comptime func: anytype, comptime Self: ?type) c.napi_callback
pub fn invoke(comptime func, comptime Self: ?type, env, info, arena) !Payload(func)
pub fn paramKind(comptime P: type, index, Self) ParamKind   // .js | .env | .allocator | .this | .self

// binding/class.zig
pub fn isClass(comptime T: type) bool          // struct with fields (or init) and at least one pub fn
pub fn Class(comptime T: type) type            // .define(env), .unwrap(env, v), .wrapNew(env, T)

// binding/module.zig
pub fn module(comptime Root: type) void        // call inside `comptime { ... }`

// typegen/typegen.zig
pub fn describe(comptime Root: type) []const Decl
pub fn render(w: *std.Io.Writer, decls: []const Decl, source: ?*const SourceInfo) !void
pub fn declarations(gpa, comptime Root: type, source: ?*const SourceInfo) ![]u8
```

## Design decisions

1. **Reflection, not macros.** `napi.module(@This())` iterates the pub decls of
   the root file. Functions become JS functions, structs with pub fns become
   classes, plain structs/enums become TypeScript `interface`/union types, other
   values become constants.
2. **Explicit allocation.** A function that needs memory asks for a
   `std.mem.Allocator` parameter. It receives a per-call arena that is released
   after the return value has been converted to JS, so `![]u8` results never
   leak. For `Async(T)` the arena is handed over to the task and lives until the
   promise settles.
3. **Errors are values.** Error unions map to JS exceptions (`err.code` is the
   Zig error name). `env.throw*()` returns `error.PendingException` so custom
   messages compose with `try`.
4. **No C toolchain needed.** The C ABI is declared in Zig. The Node-API headers
   are vendored only for reference and for the Windows `.def` files.
5. **Late symbol binding.** `.node` files leave `napi_*` undefined on ELF/Mach-O
   (resolved from the host process). Windows binds imports by DLL *file
   name*, so an import library naming `node.exe` (what 1.3 linked) ties
   the addon to that executable: it cannot load in `bun.exe`, `deno.exe` or
   a renamed `node.exe`. From 1.4 import binding on Windows is therefore
   delay-loaded, by napi-zig itself rather than a PE delay-import helper:
   every function has a slot that its first call fills from the module
   that provides Node-API - the executable, else `node.dll` /
   `libnode.dll`, found as for dynamic binding - which is the effect of
   node-gyp's `win_delay_load_hook`. The addon imports nothing from its
   host (`zig build test-unit` checks the PE import directories of
   cross-compiled builds), and a call costs one relaxed load and a
   predictable branch more than an import-table call. With
   `host_binding = .dynamic` every function is resolved at registration
   instead, on every platform: `sys.bindHost()` locates the module
   (`sys/host.zig`) and fills the whole table, which is also how an addon
   finds Node-API in an embedder (Electron, module scan). Either way,
   functions the host lacks get a stub that fails with a status, so a
   missing function is an error message, not a crash. The delay-load path
   also builds on Linux and macOS (`AddonOptions.delay_load`), where the
   example suites run against it.
6. **Typegen runs the same reflection, for the target.** Signatures can
   depend on the target and a root file need not compile for the build
   machine, but target code cannot run there. So the model is computed at
   comptime inside an object file compiled for the target
   (`typegen/embed.zig`: `napi` in typegen mode, nothing exported but one
   constant), and a host tool reads it straight out of the object's bytes.
   Nothing is linked or executed, and since only signatures are inspected,
   no function body of the addon is analyzed. The same object tells
   whether the root calls `napi.module(@This())`, which reflection cannot
   see: in typegen mode `module` exports a second constant, a marker, and
   the host tool stops the build with the fix when it is missing (#24) -
   such an addon would export no entry point, and Node.js would say only
   "Module did not self-register".
7. **Multi-env safety.** No mutable globals for JS state: class constructors
   live in per-env instance data, so the addon works in worker threads,
   and an image loaded twice in one thread has two sets of classes. Type
   tags (item 8) belong to the addon, not the env, so such loads accept
   each other's instances: same code, same layout, same thread. (From
   1.13 the addon's name is mixed into every tag - item 23 - so another
   napi-zig addon's never match.)
8. **Type-safe unwrapping.** Every wrapped object carries one napi-zig type
   tag and a header pointing to a static `ClassInfo`; passing a foreign
   object where a class is expected is a `TypeError`, never a bad pointer
   cast.
9. **Inheritance is composition.** `napi_extends = Base` requires the struct
   to embed a `Base` field. `ClassInfo.parent` plus the field offset lets a
   derived instance be unwrapped as its base. Because V8 binds each native
   method to the class that defined it, a derived class gets its own copies
   of the inherited methods (unwrapping `this` as the base), and the JS
   prototype chain is linked so `instanceof`, statics and JS subclasses work.
10. **Pay for diagnostics on the failure path.** A conversion makes the one
    Node-API call that does the work; only if that fails does it ask for the
    value's type to build the error message. Synchronous calls allocate from
    a 1 KiB buffer on the native stack before touching the arena, and the
    arena's heap memory is kept by the env for the next call (up to 1 MiB),
    so that large arguments do not map and unmap memory on every call.
    The same goes for where a nested value failed (1.13): nothing tracks
    the path on the way down; each container catches a failed element or
    field and prefixes its step to the message of the `TypeError` /
    `RangeError` on the way up (`items[1].x: ...`), and the env weakly
    remembers the last error it gave a path, so that the next level
    extends it rather than starting a new one. `zig build bench` measures
    no difference on the success path.
    Strings are handed to the engine in the form it copies fastest: ASCII
    as Latin-1, large mostly-non-ASCII text transcoded to Latin-1 or UTF-16
    (`convert/utf8.zig`), the rest as UTF-8.
11. **Identity of instances.** A per-env map from native address to a weak
    reference makes `return self;` (a `*T`) resolve to the JS object that
    already wraps it.
12. **Threads on WebAssembly without libc.** Zig's wasi-libc only stubs
    pthreads, so the threaded wasm build links no libc and cannot use
    emnapi's C thread pool. `Async` runs on napi-zig's own bounded pool
    (`async/wasm_pool.zig`) and reports back through a thread-safe function; `spawnDetached` joins
    finished threads lazily because a detached wasi thread frees its own
    stack; the allocator and the page allocator are napi-zig's own.
13. **Streams are scheduled on the JS thread.** `AsyncIterator`, `Sink` and
    `Duplex` keep their state machine on the JS thread and run one pool
    step at a time (`step.zig`), deciding on the next from the outcome of
    the last: that is what makes read-ahead bounded, keeps a duplex's
    writer behind its reader, and means the Zig value never needs a lock.
    Built on the WHATWG stream classes, which every host has (Node.js,
    Bun, Deno, browsers), with Node.js streams one `fromWeb` away. A
    promise a stream waits on keeps its resolving functions on the
    underlying JS object rather than in a `napi_deferred` (a GC root), and
    controllers are held weakly, so an abandoned stream is collectable.
    While a step runs, though, the side it will settle is held strongly
    (from 1.4): whoever awaits a stream may be reachable only through it,
    and must not be collected mid-step; the next step starts before the
    last one's side is let go. The two underlying objects of a duplex
    hold each other: a promise pending on one side may only be
    settled by a step the other side starts - a pull waiting for a
    write's output, a write waiting behind a read - and whoever awaits
    it may be reachable through nothing else.
14. **Receivers are checked where the host does not.** V8 under Node.js
    rejects a foreign `this` before a class method's callback runs; Bun,
    Deno and emnapi do not. Registration notes which kind of host it is
    (`class.check_receivers`), and on the others `unwrapThis` checks the
    type tag like any other argument. V8 gives getters and setters no such
    signature, so an accessor's receiver (`class.Receiver.accessor`: field
    accessors and `napi_accessors`) is type-tag checked on every host
    (1.12.1; before, an object wrapped by another addon could reach an
    accessor on Node.js and be read as a napi-zig instance).
15. **Generic classes are concrete, with a shared interface.** Zig generics
    are instantiated at comptime; each exported instantiation is a separate
    struct, constructor and set of runtime checks, so it becomes a class of
    its own, named after the root declaration that exports it - not one
    TypeScript generic class, which would promise a single constructor for
    every `T`. What the instantiations share is declared as
    `interface Stack<T>`, which each class `implements` (1.4). Reflection
    only reveals an instantiation's name (`lib.Stack(f64)`), not the type
    function or its arguments as types, so arguments are recognized by
    name in member signatures and a member joins the interface only if
    every instantiation agrees on its generic form: a member typegen
    cannot generalize is left out rather than mistyped. Type parameter
    names come from the type function's source.
16. **A concurrent duplex is two lanes, not two streams.** Socket-style
    reading and writing (`napi_duplex = .concurrent`) uses the same engine
    with one read lane and one write lane, each still one step at a time
    and scheduled from the JS thread, so per-side backpressure and the
    error/abort crossover stay those of the WHATWG streams. The value is
    shared by both lanes and synchronizes itself; that is the price of a
    `next` that may block until input arrives. Teardown calls `abort` on
    the JS thread at once rather than as a pool step: with every pool
    thread blocked in a `next`, a step could never run to wake them. The
    readable side reads on demand by default, so a `next` that may block
    only runs while someone is waiting for its result.
17. **Waiting is parking, not blocking (1.5).** A blocking step holds a
    pool thread, so more waiting streams than threads deadlock. A step may
    instead return `napi.Poll.pending`: the lane stays busy, referenced
    and rooted exactly as if the step were running, but the thread is
    free. `Waker.wake` (any thread) bumps an atomic epoch and, only if a
    lane is parked, posts the stream once to the JS thread through a
    single per-env thread-safe function; a lane records the epoch it
    started at and runs again at once if the epoch moved before it parked
    (the parked bit is set before the epoch is re-read, so either the step
    or the waker sees the other). One thread-safe function per env, rather
    than per stream, keeps streams cheap; it is referenced only while some
    step is parked, so a parked read keeps the process alive like a
    pending socket read and nothing else does. Teardown ends parked steps
    on the JS thread without running them again; a stream released while
    a wake is still in flight is freed when that wake arrives. From 1.6 the
    same machinery serves an `AsyncIterator`'s `next` (one lane; `return()`
    ends a parked step, and so does collecting the iterator when no
    `next()` waits for it - a read-ahead step nobody can observe must not
    keep the process alive) and a `Sink`'s `write` and `close` (the write
    lane; a parked close is a flush).
    From 1.7 it also serves `Async` work functions (one lane per task).
    The run/park/rerun loop lives in the task, so libuv's pool and the
    threaded-wasm pool share it: a run that returned `.pending` is parked
    (or re-queued at once if the epoch moved), and a rerun is a fresh
    async work (or completion function on wasm) - Node-API does not
    promise that a completed one can be queued again. A task's waker has
    no `deinit` to bound it, and an aborted parked task settles without
    its work function running again to withdraw the waker, so whatever
    holds it may call it late: task hubs are pooled per env, reused and
    never freed. A late wake lands on a free hub (ignored), on another
    task's (a spurious wake, which `Poll` allows) or, after the env's
    teardown, on a hub whose parked bits were cleared (a no-op); parked
    tasks are freed at teardown. The cost is a few bytes per task that
    ever waited at the same time.
18. **A teardown has one reason (1.6).** The first error, abort or cancel
    is recorded with its reason, and a write or close that was in flight -
    running or parked - and fails or is cut short is rejected with it,
    not with whatever the step returned once the teardown woke it. The
    WHATWG streams only call a sink's `abort` after the write in flight
    settles; a step that waits for that `abort` (a parked step, or a
    concurrent duplex's blocked write) would wait forever, so where the
    engine can end such steps it listens to the writable controller's
    `signal`, which is aborted as `writer.abort()` is called.
19. **WebAssembly packages are ordinary platform packages (1.6).** The
    CLI ships a wasm build like a native one - `<name>-wasm32-wasi` among
    the `optionalDependencies` - but with its loader (generated from the
    reference loaders) as `main` and emnapi as dependencies, and with no
    `os`/`cpu`, so it installs everywhere. The generated `index.js` tries
    the native package of the platform first and only then wasm, threaded
    first: a fallback, never a replacement. From 1.7 a wasm package also
    has a browser entry (an ES module: `new URL('./x.wasm',
    import.meta.url)`, which bundlers turn into an asset, module workers
    for the threads, a minimal WASI) selected by the `browser` condition
    of its `exports`, while `node` - which Node.js, Bun and Deno all
    match - keeps the CommonJS loader. Bundlers that copy neither the
    `.wasm` nor workers (esbuild, Rollup) get `./load` (the loader
    without an instance made on import, which would fail before it could
    be told where things are), `./wasm` and `./worker` (1.15), with
    declarations (1.16); the main package re-exports them as
    `<package>/<target>/load` and so on (1.16), since a strict package
    manager (pnpm) does not let an app import its dependencies'
    dependencies, while a bundler resolves the re-export's own import
    from inside the main package. The loaders read the shared
    memory's bounds from the module's import section
    (`cli/lib/wasm-memory.mjs`) instead of trusting `package.json` to
    repeat `build.zig`: the JS API reports imports without their limits.
20. **WebAssembly is emnapi's contract.** The same sources build for
    `wasm32-wasi` and run under emnapi, which implements Node-API in JS.
    Where emnapi differs, napi-zig adapts rather than the addon: it copies
    in-place writes to buffer arguments back after a call (emnapi hands
    native code a copy), names functions emnapi would reject anonymously,
    reports a failed call's status (emnapi's error-info function is C),
    and checks method receivers itself. The repository runs the native
    examples' own suites against wasm builds to find such differences.

21. **Symbol keys go through `napi_define_class` (1.8).** A member keyed
    by a symbol could have been added to the prototype afterwards with
    `napi_define_properties`, but then V8 would not check its receiver
    (only `napi_define_class`'s templates get a signature), and napi-zig
    skips that check under Node.js. So the comptime descriptor table
    carries each member's key, and `define` copies it to the stack and
    fills in the symbols (`Symbol[name]`, `Symbol.for(key)`) for the env
    before one `napi_define_class` call. A well-known symbol the runtime
    lacks fails the definition rather than silently keying the member by
    a string. Static and instance members are deduplicated separately (a
    class may have both an instance and a static `[Symbol.toPrimitive]`).
22. **A thread-safe call's result is converted on the JS thread (1.8).**
    The JS value cannot leave the JS thread, so the reply carries the
    signature's return type, converted (`fromJs`) where the callback ran,
    into an arena owned by the reply; the caller copies it into its own
    allocator with the same deep copy as the arguments (`clone`). An
    exception - or a rejection, or a value that does not convert - is
    held as a `Captured`: a reference to a one-element array holding the
    value (references to primitives need Node-API 10), which converts back
    to the same value, so `Outcome(T)` can rethrow exactly what JS threw.
    A `Captured` dropped on another thread is released through one
    unref'd thread-safe function per env. Waiting uses `std.Io.Event` (the
    process-wide `Io`'s futex, which works on wasm threads too); polling
    registers a `Waker` under a spin lock that `complete` reads.
23. **External handles are tagged per type (1.8).** `External(T)` tags
    its external with `T`'s type-name hash (`napi_type_tag_object` works
    on externals from Node-API 8), so another addon's external, a raw
    `napi_create_external` or an `External(U)` is refused before its
    pointer is read. A type name alone does not tell two napi-zig addons
    apart (both may have a `Cursor`), so from 1.13 the hash is seeded with
    `config.image_id`, a hash of the addon's name that `addAddon` passes
    as a build option - deterministic, so builds stay reproducible, unlike
    a random value, and the same on wasm, unlike the address of a static
    (two wasm modules lay out their statics alike). Iterators, async
    iterators, streams and class instances (whose header is checked too)
    are tagged the same way.
24. **A JS stream is read on demand, through the reply machinery (1.9).**
    `ReadableStreamReader` issues `reader.read()` only when `next` asks,
    as a thread-safe function call with a reply, so the JS side's queueing
    (`highWaterMark`) is the only buffering, the result is converted and
    a rejection captured exactly as for any other call, and a task waits
    with a `Waker` instead of a thread. A cancel does not wait for the read
    in flight (which may never settle): it drops that reply and wakes the
    reader, which reports the end. `cancelNow` checks the env by a serial
    number in `InstanceData`, unique for the process, since a new worker's
    env can reuse the address of one that is gone. The reader's
    thread-safe functions are unref'd: a parked task keeps the process
    alive, not the reader.
25. **Namespaces are opt-in (1.9).** A struct of declarations already
    means something (an interface, or a class if it has methods), so a
    namespace needs `napi_namespace`. Registration and the `.d.ts` both
    recurse with the namespace as the scope; types are named from the
    root, qualified with their namespace path, so a signature in one
    namespace can name a class of another.
26. **A union's layout is declared, its payloads reuse struct conversion
    (1.10).** `napi_union` only names the tag property and whether the
    payload is flattened; a flattened payload is converted by the same
    code as any plain struct (defaults, optionals, `napi_members`), so the
    layouts cannot drift apart, and typegen reads the same `unionLayout`.
    A payload field that would overwrite the tag is a compile error rather
    than a silent loss.
27. **Plain objects pay for attributes only when they have them (1.10).**
    `napi_members` on a plain struct turns its conversion into one
    `napi_define_properties` (descriptors with values); without attributes
    it stays a sequence of assignments, the cheaper path for the common
    case.
28. **Async stacks are captured eagerly, formatted lazily (1.10).** A task
    settles from the event loop with no JS on the stack, so the call site
    must be recorded when the task starts: an `Error` whose frames the
    engine captures then (structured, unformatted). Its `stack` is read
    only for a rejection that has no frames of its own. Capturing the
    frames is the cost (about 4.5 us per task on V8; creating the `Error`
    natively or through `Error.captureStackTrace` measured the same), so it
    is off by default and a root turns it on. Under emnapi every error has frames (it makes
    them in JS), so there only napi-zig's own Zig-error rejections get the
    caller's.
29. **Run-time closures are data owned by the env (1.10).** A Node-API
    property has one data pointer and no finalizer of its own, and a
    method or accessor taken off a prototype can outlive its class, so data
    bound to run-time properties (`napi.bind`) lives until env teardown (a
    cleanup hook releases it), not until GC; one value may back any
    number of properties and classes and is released once. A bound
    function's first parameter is that data, the way a method's is `self`.
30. **A Zig `ReadableStream` is an async iterator the stream pulls (1.11).**
    Rather than a third mode of the stream engine, `napi.ReadableStream`
    is the very `AsyncIterator` object, read by the underlying source of a
    stream made with the host's (or a given) `ReadableStream` constructor:
    `pull` returns `next().then(onItem, onError)` (bound to the source and
    the controller), so the stream's own queue and `highWaterMark` are the
    read-ahead, steps stay one at a time, and `napi.Poll` steps work
    unchanged. No `ReadableStream.from` (Node.js 20 lacks it, and it would
    add a queue). The lesson of item 13 holds by construction: the
    iterator's pending `napi_deferred` holds the promise whose reaction
    holds the source, the controller and so the stream, for as long as the
    step can settle it. Once the stream closes, errors or is cancelled the
    source drops its iterator, so `deinit` does not wait for the stream
    object to go - and from 1.15 not for the iterator either: an owned
    iterator runs `deinit` as soon as its iteration is over and no step
    uses the value. A collector that scans the stack conservatively
    (Bun's) may keep an abandoned iterator for good, and whatever its
    value holds with it - a channel receiver whose producer threads then
    block forever. The box (and the waker's hub in it) stays until the
    JS object goes, so a late wake still lands on live memory, and a
    later `next()` / `return()` answers `done` from the box alone.
31. **A generator is a class with hooks, its state in the box (1.12;
    stable from 1.15).**
    `napi.Iterator` makes a fresh JS object around a Zig value; a generator
    class's instances must be the iterators themselves (so `instanceof`,
    other methods, JS subclasses and `Iterator.prototype`'s helpers all
    apply), so the protocol members go on the class prototype and the
    struct's `next` / `ret` / `throw` become hooks. The sync flavour keeps
    a done flag in the instance's box and converts a hook's argument
    before anything changes, so a bad argument never advances or closes
    it. The
    async flavour reuses the `AsyncIterator` engine rather than a second
    scheduler: requests (`next(value)`, `return(value)`, `throw(value)`)
    queue with their argument converted on the JS thread into an arena the
    step owns (kept across reruns of a polling step), and one step at a
    time runs the matching hook. The engine borrows the value from the
    instance: it holds the instance weakly, strongly only while a step is
    in flight (the lesson of item 13 - whoever awaits a step may only be
    reachable through it), and once both the instance and the last step
    are gone it releases the value, so a collection or an env teardown
    during a step never frees what the step uses. The prototype inherits
    `%IteratorPrototype%`, found as the prototype of an array iterator's
    prototype, so it also works where the `Iterator` global is missing
    (Node.js 20). `%AsyncIteratorPrototype%` has no such path through the
    built-ins of the language without running a script - which a host may
    forbid (a page's CSP blocks emnapi's `napi_run_script`) - so 1.12
    inherited nothing; from 1.13 it is taken from the WHATWG streams, whose
    standard makes it the prototype of the prototype of a
    `ReadableStream`'s async iterator, checked to look the part, and
    async generator classes still define `[Symbol.asyncIterator]`
    themselves for hosts without it. `napi_extends` (1.15, stable from
    1.18; a compile error before): an instance's box carries the state of every
    generator class in its chain, nested the way the struct embeds its
    bases, and a generator member finds its class's state from the box
    header - in its own box layout when the instance is exactly of its
    class, else through `ClassInfo.generators` of the instance's class,
    which says where each generator base keeps it in that box (the
    member already has the header: it unwraps `this`). An async
    engine's owner is the box header, not the value: the box counts its
    holds (the collected JS object, each engine still in a step), and
    the last one runs the most derived `deinit`. A prototype has one
    parent, and `instanceof Base` must hold, so only a generator class
    with no base inherits `%IteratorPrototype%` directly: one that
    extends a generator class reaches it through the base, one that
    extends a plain class has the protocol members (on its own
    prototype) but not the helpers. A generator class that extends
    another replaces the base's protocol members, so the flavours must
    match and the member types stay the base's (checked at compile
    time: the `.d.ts` would not type-check otherwise); each class keeps
    its own state, which only matters where a host lets a base's method
    run on a derived instance (not V8, item 9).
32. **A result nobody converts is released (1.13).** A task's result
    becomes JS only when it settles; when a signal aborts after the work
    function returned, the promise rejects with the reason and the result
    is dropped. `convert.discard` releases it the way a conversion would
    have handed it over: `napiAbandon` (externals, owned buffers and
    strings, iterator and stream states, references), a class value's
    `deinit`, and a walk through the containers that can hold those. The
    task knows a result exists (`produced`) because a polling work
    function may have only returned `.pending`.
33. **Late calls into a gone env are no-ops (1.14, #35).** A
    `Captured`, a `ThreadsafeFunction` or a task's `Waker` can sit on a
    native thread when its worker exits, and the host frees the env's
    thread-safe functions at teardown: `napi_call_threadsafe_function`
    on one then reads freed memory (Node.js aborted in `uv_mutex_lock`).
    Every such call now runs between `live.enter(serial)` and
    `live.leave(serial)` (`core/env.zig`), and the env's teardown
    `retire`s its serial first - in a cleanup hook (Node.js runs every
    cleanup hook before it closes the handles that free thread-safe
    functions) and in the instance data finalizer (for a host that does
    not) - waiting for that env's calls in flight. The serial, unique for
    the process (item 24), is the identity, not the `napi_env` address,
    which a new worker may reuse. A spin lock guards only the list, never
    a Node-API call: a call holds a count on its env's entry, a teardown
    marks the entry and waits for the count, and an `enter` during a
    teardown fails at once, so nothing can wait in a cycle (a rwlock that
    blocked new readers behind a waiting teardown could, for a call made
    inside another). What the calls did becomes `error.Closing`, a
    `release` that does nothing, a `Captured` whose box is freed (its
    reference went with the env), a wake that does not post. A host that
    does not finalize a thread-safe function at teardown (Deno 2.9) keeps a
    `ReadableStreamReader`'s state, which its finalizers free: leaked
    rather than freed while a finalizer could still run. Using the
    instance data slot for this needs it to be napi-zig's: an addon that
    calls `napi_set_instance_data` replaces it, so the state carries a
    magic number that safe builds check on every lookup, panicking with
    the remedy (`napi.InstanceData(T)`, a list of typed slots in the same
    state, released at teardown after the serial is retired and before
    napi-zig's own state goes).
34. **A result that JS will never settle is settled by the teardown
    (1.15, #44).** A thread that waits for a thread-safe call's result
    waits for its env: for the call to run, then for a promise it
    returned. If the env is torn down first, nothing would ever settle
    it, so from the moment the call is queued until it is settled the
    reply is tracked by key with its env's serial (`live.track`), and
    `retire` settles what is still tracked with `error.Closing`. Whoever
    takes it out of the table - the call, a settle function, the
    teardown - settles it, so it is settled once and the reply's two
    holds (caller, JS side) still free it once. The settle functions
    carry the key, not the reply's address: one that runs after the
    teardown (a promise resolved as its worker exits) may find the reply
    freed, and finds the key gone instead. This also covers a host that
    never runs a call still queued at teardown (Deno 2.9), though there
    the call's arguments stay.
35. **An async iterator's pool thread may wait for its next step (1.18).**
    A step of an async iterator used to cost a full trip through the
    pool: queue the work, wake a pool thread (a futex), run, signal the
    loop (an eventfd), wake the JS thread (epoll) - about 30 us on a VM,
    nearly all of it waking threads, so a `for await` ran at about the
    rate of `await addAsync()`. `step.Lane` keeps the pool thread for the
    next step when it comes soon: after a step it posts the result through
    a thread-safe function of the env (`step_tsfn`) and spins for up to
    50 us; the JS thread hands the next step over with a compare-and-swap
    (`lingering` -> `handed`) instead of queueing work, and since a
    thread-safe function delivers its posts in a loop, the next result
    often arrives before the JS thread sleeps (Node.js: about 8x the
    items per second; Bun, whose thread-safe function wakes its loop for
    each post: about 2.5x). Otherwise the thread gives the lane back
    (`lingering` -> `idle`) and the work's completion delivers the result,
    as before; both sides go through the same compare-and-swap, so a step
    is either handed over or queued. The wait is bounded because it takes
    a thread from the pool (file system calls and other tasks share it)
    and burns CPU: never after the end, an error or `.pending`; after a
    wait in vain the next 1, 2, 4 ... 64 steps do not wait; at most two
    pool threads wait in the process (one with two CPUs, none with one);
    a thread goes back to the pool after 128 steps, so work queued behind
    it gets a turn. What a step does, its order, read-ahead, `Poll` and
    when `deinit` runs are the engine's and unchanged; the lane only
    changes which thread runs a step and how its result travels, and it
    holds the engine's box (a reference of its own) until its work
    completes. A post made as the env goes away may never be dispatched
    (Bun drops the calls still queued when it tears a worker down, and
    the step would then hold the iterator for good), so a post carries
    the pool job rather than the lane: the work's completion, which every
    host runs, delivers a result still on its way itself, and the job
    stays until that post's dispatch, which only frees it (1.19). Not on
    WebAssembly, whose pool is napi-zig's own.

    1.19 runs the steps of `Sink` and `Duplex` the same way, through the
    same `Lane` rather than a copy: a sink or transform has one lane for
    all its steps (write, read, close, abort - one at a time, as before), a
    concurrent duplex one per side. The engine keeps a runner per lane
    that records the kind of the next step and a write's chunk before
    `start`; the pool thread reads them only after the step is its (the
    compare-and-swap, or queueing the work). The rest of the engine -
    which step is due, roots, parking, teardown - did not change; a lane
    only stops waiting after an error, a `.pending` step, the end of a
    concurrent readable side, a sink's close or an abort. A lane's pool
    job keeps the engine's memory, not its value: `deinit` still runs
    once both JS sides are collected and no step is in flight, and the
    memory goes when the last job ends. A transform takes up to three
    steps per chunk (the write, the read that produces the output, the
    read that finds nothing more), so it gained most: about 9x items per
    second through `pipeThrough` under Node.js (bench/README.md).

    1.20 gives the rest of the event loop its turns. Node.js runs the posts
    of a thread-safe function in a loop for as long as new ones come in
    while it runs them (`Dispatch` in src/node_api.cc: up to 1000 in a row,
    each call with its own callback scope, so the microtasks a result
    resolves run - and hand the next step over - before the loop checks for
    more); Bun's loop has no limit. A lane whose next step is handed over
    while its result is delivered - read-ahead, a transform, a duplex's two
    sides, several lanes at once - kept the JS thread in that loop, so
    timers, `setImmediate` and I/O callbacks (a file system call completes
    through libuv's own async handle, a socket through epoll) waited: next
    to two concurrent duplexes an `fs.stat` loop got 4.2k calls/s, against
    9.5k with 1.18 (7.2k now). Each env now has a second thread-safe
    function (`step_tsfns[1]`), made before the first. libuv runs the async
    handles that have been signalled in the order they were made, in one
    pass per turn of the loop, so a post there made while the first one's
    loop runs waits for the next turn; Bun queues each post as a task behind
    those queued before it (its file system callbacks come as such tasks; in
    our measurements its `setImmediate` gained little). On the JS thread a
    result notes when the run it belongs to started; after half of
    `burst_ns` (100 us) an empty marker is posted through the second
    function, and if results still come at `burst_ns` without the marker
    having come back, the loop has not turned: every lane's next result goes
    through the second function too (`after_turn`, read by the pool thread
    before it posts), nothing more comes in for the first, and its loop
    ends. Whatever was ready runs, then the held results, which start a new
    run. When the loop turns by itself between results (a consumer that
    awaits I/O, one lane whose next step comes only after the loop checked
    for more), the marker comes back at the next turn and starts a new run:
    no result is held up, so a single write loop or `for await` over a plain
    iterator keeps its speed, at the cost of a marker per 50 us. The cost
    falls on several fast lanes at once, whose pool threads idle while their
    results wait for the turn (bench/README.md: up to about a quarter of
    their items per second under Node.js, a seventh under Bun). A pool
    thread whose result waits for a turn waits for its next step as usual
    (spinning longer through the turn cost more than it saved: the spinning
    threads take the CPUs the turn's other work needs), and a wait in vain
    there does not count towards the back-off. The state is per JS thread
    (`threadlocal`), which is per event loop; per result it costs a clock
    read (a vDSO call on Linux). The JS thread posts the marker between
    `live.enter` and `live.leave`, as a pool thread posts a result: a host
    may still run a dispatch while it tears the env down (Bun 1.4.5 crashed
    now and then in env_lifetime.test.mjs without that).

    1.21 cuts what those turns cost several lanes at once. Measured (step
    counters and a trace of the JS thread, `bench/fairness.mjs`), the cost
    was not the turns' own work but where the steps went: a pool thread
    whose result waited for the turn spun its 50 us, gave up (a turn with
    an `fs.stat` callback and other lanes' completions took about 100 us
    with four lanes) and went back to the pool, so the lane's next step was
    queued; and with two waiting threads for four lanes the other two took
    every step through the pool, whose completions each turn now ran - a
    queued step costs the JS thread several times as much as a handed-over
    one (the work object, its queueing, its completion). Three changes:
    a pool thread whose result waits for a turn spins as before and then
    sleeps on the lane's state (`parked`, a futex on the now 32-bit state)
    for up to `park_ns` (1 ms); `start` hands a parked lane its step with
    the same compare-and-swap (`parked` -> `handed`) plus a wake, so the
    lane keeps its thread through the turn. Up to three pool threads wait
    (one fewer than the CPUs below four), and while three do they yield
    their CPU between checks (`sched_yield` every 64 spins): without the
    yield, three spinning threads on four CPUs took the time the `fs.stat`
    pool thread and the engine's threads needed (`fs.stat` next to four
    streams fell from 3.8k to 2.3k calls/s under Node.js and to half under
    Bun), and yielding with only two waiting cost single loops 5-15%
    next to `fs.stat`, so it is reserved for the third. And `burst_ns` is 75 us (100 in 1.20):
    the third thread makes the lanes faster, which under Bun took turns
    away (at 100 us every multi-lane case there got fewer `fs.stat` calls
    than with 1.20; at 75 us four transforms still do, below 1.19's rate,
    for a quarter more items: bench/README.md). What did not pay: a thread that sleeps at once instead of
    spinning first (every forced turn of a single lane then waits for a
    wake-up: a fifth fewer items), posting the marker with the first result
    of a run rather than after half the burst (more turns noticed under
    Node.js, but a tenth fewer items for a single stream under Bun, where
    each post is a task), spinning 250 us through the turn (1.20's
    measurement), and a sleeping (not spinning) fourth waiting thread
    (with every pool thread taken, `fs.stat` stalled). The price is
    pool capacity: with three lanes busy, other pool work (file system
    calls, `Async` tasks) has one of libuv's four threads to itself instead
    of two, plus each waiting thread when it misses, parks in vain or
    reaches 128 steps; four concurrent `fs.stat` loops next to the streams
    still got more calls through than with 1.20 (bench/README.md), but a
    workload that needs the pool's full parallelism next to three or more
    busy streams should raise `UV_THREADPOOL_SIZE`.

    Under Bun the lanes keep 1.20's settings (1.22): at most two waiting
    threads, a held lane's thread goes back to the pool after its 50 us
    instead of parking, and `burst_ns` is 100 us. The addon's registration
    notes the host (a `Bun` global, as for the receiver checks) in
    `Lane.under_bun`, which `shouldLinger`, `dispatch` and `awaitStep`
    read. Measured on a 4-CPU VM: with 1.21's settings four transforms
    left an `fs.stat` loop about 12.5k calls/s against 1.20's 16k, and its
    calls took 80 us instead of 60, while a `setImmediate` loop next to
    them counted as many turns as with two waiting threads. So under Bun,
    whose `fs.stat` loop gets about twice the calls it gets under Node.js
    next to the same streams, a call's latency rather than the number of
    turns bounds the calls: Bun's pool has one thread per CPU and runs `fs.stat` too, and with
    three threads waiting on four CPUs the call waits for a thread and a
    CPU (with `UV_THREADPOOL_SIZE=5`, which Bun honours, most of the gap
    closed; yielding more often - every 4 or 16 spins, or with two
    threads waiting - did not help, nor did a third thread that gives its
    pool thread back or sleeps when held). Two waiting threads brought the
    calls back; parking held threads on top cost several `for await`
    loops 10-15% of their items under Bun (a futex wake took about 60 us
    on that VM, and Bun's turns are short), and the 75 us burst traded
    items for turns at a worse rate than under Node.js. Shorter bursts
    with three threads (40 us) also brought the calls back, at about
    the same cost in items as two threads. On a 3-CPU machine two waiting
    threads did not cost `fs.stat` next to four transforms under Bun, so
    the limit is a fixed two rather than a function of the CPUs (one
    waiting thread halved four streams' items there); with more CPUs Bun
    has more pool threads, so this may give up items it need not, which
    we have not measured. Node.js keeps 1.21's settings.

## Lifetimes

| Thing | Lives until |
| --- | --- |
| Per-call arena (`Allocator` parameter, decoded strings/slices) | the return value has been converted; for `Async(T)`, until the promise settles (across every run of a work function that polls) |
| `napi.Value`, `napi.Function`, `Buffer.data` (borrowed JS memory) | the current native call returns |
| Class instance (`*T`) | the JS object is garbage collected (`deinit` is then called) |
| `ThreadsafeFunction` | every holder has called `release()`, or its env is torn down (then a call fails with `Closing` and `release()` does nothing; 1.14, #35) |
| `AsyncIterator` / `ReadableStream` state | the iteration is over - `return()` (a `break`, a stream's cancel), the end, an error, a `throw()` that ends it - and no step is in flight, or else its JS object is collected and no step is in flight (`deinit` then runs on the JS thread; from 1.15 - before, only on collection); a step in flight - or parked on a `Waker` - holds the iterator (a parked step only while a `next()` waits for it). An async generator class's value is the instance's (class instance row) |
| `Sink` / `Duplex` state | its JS objects are collected and no step is in flight (`deinit` then runs on the JS thread); a step in flight - or parked on a `Waker` - holds the side it will settle |
| `napi.Waker` | the stream's `deinit` returns; an `Async` task's: the process (a wake after the task settled, or after its env's teardown, is ignored - from 1.14 also one racing with the teardown) |
| Stream chunk (`write`'s argument, e.g. `napi.Bytes`) | the write step is over |
| `napi.Ref` | `deinit(env)` |
| `napi.Captured` | handed back to JS (returned, passed to a JS function, rethrown) or `deinit()` (any thread; once the env is gone its value went with it, and `deinit()` frees the rest - before #35 it had to be while the env lived). In another env it is not handed back: `value` throws |
| `napi.InstanceData(T)` value (1.14) | its env is torn down (`T.deinit` then runs, newest value first), replaced with `set`, or `take`n |
| `ThreadsafeFunction` call result (`Pending`) | consumed by `wait` / `poll` (`.ready`) / `deinit`; the reply itself until both the caller and the JS side are done with it - the JS side is done once the call ran and any promise it returned settled, or its env was torn down first (`error.Closing`; 1.15, #44) |
| `napi.ReadableStream(Iter)` state (1.11) | as an `AsyncIterator`'s; the stream holds the iterator until it closes, errors or is cancelled, and a pull waiting for a step holds the stream |
| `napi.ReadableStreamReader(T)` | every handle (the parameter and each `share()`) has been `deinit`ed - a handle handed to `napi.Async(...).spawn` when the task ends - and its thread-safe functions finalized (at the latest at env teardown); the JS stream stays locked |
| `napi.External(T)` value | the external is garbage collected (`T.deinit` then runs); one made by `init` and never returned: `deinit(env)`; the result of an `Async` task aborted after its work ran: when the task settles (1.13) |
| Data bound with `napi.bind` (1.10) | its env is torn down (`D.deinit` then runs once) |

## Type mapping

| Zig | JS / TypeScript |
| --- | --- |
| `i8..i32`, `u8..u32`, `f32`, `f64` | `number` (integers: checked, `TypeError` for a fraction, `RangeError` out of range; `f32`: a finite number beyond its range is a `RangeError`, NaN and the infinities pass) |
| `i64`, `u64`, `isize`, `usize` | `number` (checked: must be a safe integer, else `RangeError`; BigInt accepted as input, so a parameter is `number \| bigint`) |
| `i128`, `u128`, `napi.BigInt(i64)`, `napi.BigInt(u64)` | `bigint` |
| `bool` / `void` | `boolean` / `undefined` (`void`) |
| `[]const u8`, `[:0]const u8`, `[]u8` | `string` (UTF-8; as input, `[:0]const u8` refuses a string with a NUL inside: `TypeError`) |
| `[]const T` | `T[]` |
| `[N]T` | `[T, T, ...]` (length checked) |
| tuple `struct { A, B }` | `[A, B]` (length checked) |
| `?T` | `T \| null` (also accepts `undefined`; a function type is parenthesized: `((arg0: A) => R) \| null`) |
| plain `struct` | object / `interface` (fields with defaults are optional; `napi_members` renames fields and sets their attributes, 1.10) |
| `struct` with pub fns | class |
| `enum` | string union `'a' \| 'b'`; a non-exhaustive enum (`_`) adds `\| number`: its unnamed values cross as their integer, both ways (1.12.1) |
| `enum` with `napi_enum = .numeric` | `number` (`export declare enum E { A = 0, ... }` when exported, as a read-only object of its values; a number that is no variant: `Error`, `code` `InvalidArg`; 1.23, experimental) |
| `union(enum)` | `{ type: 'a', value: A } \| ...`; with `napi_union = .{ .tag = "kind", .flatten = true }` (1.10) `{ kind: 'a', ...fields of A } \| ...` (payloads: plain structs or `void`) |
| `napi.Buffer` / `napi.ArrayBuffer` / `napi.TypedArray(T)` | `Buffer` / `ArrayBuffer` / `Float64Array`... |
| `napi.OwnedBuffer` | `Buffer` (zero-copy result) |
| `napi.Date` | `Date` (an Invalid Date as input: `RangeError: invalid date`) |
| `napi.Record(T)` / `napi.Map(K, V)` | `Record<string, T>` (as input: the object's own enumerable string keys, as `Object.keys` lists them) / `Map<K, V>` |
| `napi.Promise(T)` | `Promise<T>` (as input: any thenable or value) |
| `napi.Iterator(Iter)` | `IterableIterator<Item>` |
| `napi.AsyncIterator(Iter)` | `AsyncIterableIterator<Item>` |
| `napi.Sink(S)` | `WritableStream<Chunk>` |
| `napi.Duplex(D)` | `{ readable: ReadableStream<Out>; writable: WritableStream<In> }` (transform or concurrent) |
| `napi.ReadableStream(Iter)` | `ReadableStream<Item>` (result; pulled from the iterator, 1.11) |
| `napi.ReadableStreamReader(T)` | `ReadableStream<T>` (parameter only; 1.9) |
| `napi.Bytes` | `Uint8Array` (as input: string, typed array or `ArrayBuffer`, copied) |
| `napi.TypedArrayAny` | any typed array (zero-copy, element type in `kind`; 1.23, experimental) |
| `napi.Result(T)` | `T`; `.err` (a `napi.JsError`) is thrown, or rejects a `napi.Async` task (1.23, experimental) |
| `napi.Typed(T, "ts")` | `ts` (converted like `T`) |
| `napi.Symbol` | `symbol` |
| `napi.WeakRef` | `object` (not kept alive) |
| `napi.ExternalString(u8 \| u16)` | `string` (Latin-1 / UTF-16, shared with the engine when possible) |
| `napi.AbortSignal` | `AbortSignal` |
| `*T` / `*const T` (class) | the class; as a result, the existing JS instance |
| exported instantiations of `fn G(comptime T: type) type` | one class each, plus `interface G<T>` that they implement |
| `napi.Reference(T)` | the class |
| `napi.Function(fn (A, B) R)` | `(arg0: A, arg1: B) => R` |
| `napi.ThreadsafeFunction(fn (A, B) void)` | `(arg0: A, arg1: B) => void` |
| `napi.ThreadsafeFunction(fn (A) R)` | `(arg0: A) => R \| Promise<R>` (the result can be waited for, 1.8) |
| `napi.External(T)` | `ExternalObject<'T'>` (opaque, type-tagged, 1.8) |
| `napi.Captured` / `napi.Outcome(T)` | `unknown` / `T` (1.8) |
| error value (`anyerror`, `?anyerror`), as a result or argument to JS | `Error` (`message`, `code`: the error name; 1.8) |
| `napi.Async(T)` | `Promise<T>` |
| `napi.Value` | `unknown` |
| `E!T` | `T`, throws (`err.code` is the Zig error name) |

Injected parameters (`napi.Env`, `std.mem.Allocator`, `napi.This`, and a
method's `self`) do not consume JS arguments and do not appear in the `.d.ts`.

Names: `snake_case` functions, methods and fields are exposed as `camelCase`;
type names and `ALL_CAPS` constants are kept, and so are leading and trailing
underscores (from 1.23 a run of them too: `__napi_binding_target` is
`__napiBindingTarget`).

## Repository layout

```
build.zig, build.zig.zon     package entry point: modules `napi`, `napi-sys`; re-exports build/addon.zig
build/                       addon.zig (public build API), dev.zig (this repository's own steps)
src/                         the library, in layers (see above)
examples/
  basic/                     functions, strings, structs, enums, unions, errors, callbacks, Date/Record/Map, iterators
  class/                     classes, computed and static properties, generic classes, inheritance, references
  async/                     Async, cancellation, promises, thread-safe functions, cleanup hooks,
                             async iterators with read-ahead, Sink and Duplex streams (transform,
                             concurrent, and steps that wait without a thread - also in async
                             iterators and sinks)
  buffer/                    Buffer, typed arrays, zero-copy results, SIMD
  electron/                  host bindings in Electron and renamed hosts (built dynamic and import)
  wasm/                      WebAssembly through emnapi
  wasm-threads/              threads on WebAssembly (wasi-threads)
    each: build.zig + build.zig.zon (standalone project), src/lib.zig, test/*.test.mjs, load.mjs, types/usage.ts
tests/
  run.mjs                    Node.js test runner used by `zig build test-node`
  runtime.mjs                the same suites under Bun / Deno (`zig build test-bun`, `test-deno`)
  typecheck.mjs              compiles an example's types/usage.ts against its generated index.d.ts, and
                             installed packages under each TypeScript module resolution (RESOLUTION_MODES)
  electron.mjs               runs examples/electron/app in a real Electron
  browser/                   Playwright harness: both wasm examples in headless Chromium, Firefox, WebKit,
                             by hand and through the CLI's generated browser entries
  bundlers/                  both wasm packages (pnpm layout) in apps built with Vite, webpack, Rollup, esbuild, Parcel (own package.json)
  typegen_target/            a Windows-only root with target-dependent signatures (typegen fixture)
  pe_imports/                checker for the import directories of Windows builds, and its control
  compile_errors/            addons that must fail to compile, with the expected message in build/dev.zig
bench/                       napi-zig vs C vs napi-rs vs plain JS
cli/                         @hunghg255/napi-zig-cli: new / build / artifacts / publish (bin, lib, template, test);
                             lib/wasm.mjs generates the emnapi loaders of wasm packages (Node.js and browser),
                             lib/wasm-memory.mjs reads a module's memory bounds, lib/browser-wasi.mjs is their WASI,
                             lib/esm.mjs the ES module entries that export an addon's exports by name
tools/gen_c_wrappers.py      regenerates the call wrappers in src/sys/sys.zig
docs/API.md                  public API: stable vs experimental
vendor/node-api-headers/     upstream headers + .def files (MIT)
package.json                 optional dev dependencies (TypeScript, emnapi); not a published package
```

Where do tests live?

| What | Where | Run with |
| --- | --- | --- |
| Unit tests of pure Zig logic | next to the code (`test` blocks in `src/`) | `zig build test-unit` |
| Expected compile errors | `tests/compile_errors/` | `zig build test-unit` |
| End-to-end behaviour | `examples/<name>/test/` | `zig build test-node`, `test-node-dynamic` |
| Generated `.d.ts` | `examples/<name>/types/usage.ts` | part of the suites above |
| WebAssembly | `examples/wasm*/test/`, and the `basic`, `class`, `buffer` (single-threaded) and `async` (threaded) suites against wasm builds | `zig build test-wasm` |
| WebAssembly in a browser | `tests/browser/` | `zig build test-browser` (needs playwright and its browsers) |
| WebAssembly packages through bundlers | `tests/bundlers/` (Vite and Parcel, also their dev servers; webpack; Rollup; esbuild) | `zig build test-bundlers` (needs `npm ci` in `tests/bundlers`, playwright) |
| Bun and Deno | the example suites above | `zig build test-bun`, `zig build test-deno` (skipped without the runtime) |
| Electron | `examples/electron/app/`, `tests/electron.mjs` (every host binding) | `zig build test-electron` (needs electron) |
| Typegen for another target | `tests/typegen_target/` | `zig build test-unit` |
| Windows builds import nothing from `node.exe` | `tests/pe_imports/` (cross-compiled, inspected, not run) | `zig build test-unit` |
| CLI, including a wasm package built, packed, installed and loaded through `index.js`, and the packages' declarations in the type matrix (`type-matrix.mjs`: npm and pnpm layouts × node16, nodenext, bundler × ES module and CommonJS apps) | `cli/test/` | `cd cli && npm test` (the wasm package test needs emnapi: `npm install` at the root) |
