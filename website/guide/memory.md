# Allocators & memory

napi-zig never allocates behind your back in your code: a function that
needs memory says so by taking an allocator. Which allocator to use
depends on how long the memory must live.

## The per-call arena

A `std.mem.Allocator` parameter is
[injected](/guide/functions#injected-parameters): it receives an arena
that belongs to the current call and is released after the result has
been converted to JS. Allocate results from it and never free them:

```zig
pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0) return error.EmptyName;
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}
```

The arguments themselves (decoded strings, slices, structs) live in the
same arena. Small calls do not even touch the heap: the arena first serves
allocations from a 1 KiB buffer on the native stack.

Handles are not memory you manage, but they cost some: every element of
an array converted to or from JS takes one, and the engine keeps what it
refers to until its scope closes. napi-zig converts arrays longer than
1024 elements a chunk at a time, each in a handle scope of its own, so a
million-element argument or result takes no more handle memory than a
thousand-element one. (Elements that are themselves JS handles -
`napi.Value`, `napi.Function`, ... - keep theirs for the whole call.)

For a [`napi.Async`](/guide/async) task the arena is handed over to the
task and lives until the promise settles - across every run of a work
function that polls - so arguments stay valid on the pool thread and the
work function can allocate its result from it.

## Long-lived memory: `napi.allocator`

Memory that must outlive the call - class fields, iterator and stream
state, data handed to JS with `OwnedBuffer` or `ExternalString` - comes from
`napi.allocator`, the allocator napi-zig uses internally, and is freed in a
`deinit`:

```zig
pub const Animal = struct {
    name: []u8,
    legs: u32,

    pub fn init(name: []const u8, legs: u32) !Animal {
        return .{ .name = try napi.allocator.dupe(u8, name), .legs = legs };
    }

    pub fn deinit(self: *Animal) void {
        napi.allocator.free(self.name);
    }
};
```

`napi.allocator` is thread-safe (it is `std.heap.smp_allocator` natively),
so steps on the thread pool may use it too.

## Replacing the internal allocator

Declare `napi_allocator` in the root file to replace what napi-zig uses
internally - for example to count allocations in tests, as
`examples/async` does:

```zig
/// napi-zig's allocator (task arenas, wakers, stream state...), counting
/// its live allocations so that the tests can check that nothing leaks.
pub const napi_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &CountingAllocator.vtable };
```

## Per-env state: `napi.InstanceData(T)`

An addon loaded in worker threads runs once per env - the main thread and
each worker - and global variables are shared by all of them. State that
belongs to one env goes in `napi.InstanceData(T)` (1.14; stable from
1.16): one value of `T` per env, made on first use and released when the env
shuts down.

```zig
const Stats = struct {
    calls: u32 = 0,
    log: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Stats) void { // when the env (worker) shuts down
        self.log.deinit(napi.allocator);
    }
};

pub fn hit(env: napi.Env) !u32 {
    const stats = try napi.InstanceData(Stats).getOrInit(env);
    stats.calls += 1;
    return stats.calls;
}
```

`getOrInit(env)` makes the value with `T.init(env)` / `T.init()` if `T`
has one (it may fail), else from the field defaults; `get(env)` returns
null when there is none, `set(env, value)` replaces it (the old one's
`deinit` runs) and `take(env)` removes it without `deinit`. Each type has
a slot of its own, on the JS thread only. At shutdown `deinit(self)` or
`deinit(self, env)` runs once, newest value first, after other threads'
late calls into the env have been stopped and before napi-zig frees its
own state.

::: warning Do not call `napi_set_instance_data`
napi-zig keeps its own per-env state (class constructors, `Captured`
release queues, wakers...) with `napi_set_instance_data`. An addon that
calls it - through `napi.c` or a C library it links - replaces that state
and breaks them. Debug and `safe` builds panic with an explanation when
they find a pointer napi-zig did not store; use `napi.InstanceData(T)`.
:::

## Who frees what

| Thing | Lives until |
| --- | --- |
| per-call arena (`Allocator` parameter, decoded strings and slices) | the result has been converted; for `Async(T)`, the promise settles |
| `napi.Value`, `napi.Function`, `Buffer.data` (borrowed JS memory) | the current native call returns |
| class instance (`*T`) | its JS object is collected (`deinit` runs) |
| `napi.External(T)` value | the external is collected (`T.deinit` runs); in the result of an `Async` task aborted after its work ran: when the task settles (1.13) |
| `AsyncIterator` / `ReadableStream` state | the iteration is over (`return()` or `break`, a cancel, the end, an error) and no step is in flight, or else its JS object is collected (`deinit` runs on the JS thread; from 1.15 - before, only on collection) |
| `Sink` / `Duplex` state | its JS objects are collected and no step is in flight (`deinit` runs on the JS thread) |
| `ThreadsafeFunction` | every holder called `release()`, or its env shut down (calls then fail with `error.Closing`, `release()` does nothing) |
| `napi.Captured` | handed back to JS, or `deinit()` (any thread, also after its env shut down) |
| `napi.Ref` | `deinit(env)` |
| data bound with `napi.bind` | its env shuts down (`D.deinit` runs once) |
| a `napi.InstanceData(T)` value | its env shuts down (`T.deinit` runs once), or it is replaced (`set`) or taken (`take`) |
| `napi.OwnedBuffer` / `napi.ExternalString` data | the JS value is collected (freed with the allocator you gave) |

Rules that follow from this:

- Never store an arena allocation in something that outlives the call (a
  class field, a global, an iterator): copy it with `napi.allocator`.
- Never keep a `napi.Value` or a buffer view past the call. Keep a
  `napi.Ref`, `napi.Reference(T)`, `napi.WeakRef` or `napi.Captured`
  instead, or copy the bytes.
- Finalizers (`deinit`) run on the JS thread, at a time chosen by the GC.
  Do not rely on them for anything that must happen promptly - give the
  class an explicit `close()` and make `deinit` the safety net.

## Debugging leaks and crashes

Build with `-Doptimize=safe` (or debug) while developing: Zig's safety
checks catch out-of-bounds access, use of undefined values and integer
overflow, with stack traces. Release builds of the CLI default to `fast`.
