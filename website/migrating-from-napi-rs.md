# Migrating from napi-rs

napi-zig borrows napi-rs's ideas - declare Rust/Zig items, get a typed JS
module and per-platform npm packages - so most concepts map one to one.
The difference is *how* you declare: napi-rs uses `#[napi]` attribute
macros; napi-zig has no annotations at all - every `pub` declaration of the
root file is exported, and its Zig type decides what it becomes.

How close is it? napi-zig's
[`examples/napi-rs-compat`](https://github.com/hunghg255/napi-zig/tree/main/examples/napi-rs-compat)
re-implements napi-rs's example addon (same export names, same behaviour)
as an ordinary napi-zig addon, and runs **napi-rs's own test files**
against it: 243 tests pass, with no gap left. The rest test something
specific to Rust or napi-rs (serde, tokio, napi-rs's error texts, its
generated `.d.ts`).

## Concept mapping

| napi-rs | napi-zig |
| --- | --- |
| `#[napi] fn` | `pub fn` in the root file (`napi.module(@This())` once) |
| `#[napi(js_name = "x")]` | `napi_members = .{ .member = .{ .name = "x" } }` (classes, namespaces, plain structs); `snake_case` is camelCased automatically |
| `#[napi(object)] struct` | a plain `struct` (no `pub fn`): `interface` in the `.d.ts` |
| `#[napi] struct` + `#[napi] impl` | a `struct` with `pub fn`s: a class |
| `#[napi(constructor)]` | `pub fn init(...) T` |
| `#[napi(factory)]`, no constructor | a static `pub fn` returning `T`; `pub const napi_constructor = false` |
| `#[napi(getter)]` / `#[napi(setter)]` | `pub const napi_accessors = .{ .x = .{ .get = f, .set = g } }` |
| static getters | `napi_static_accessors` |
| `Drop` | `pub fn deinit(self: *T) void` |
| `ClassInstance<T>`, `Reference<T>` | `*T` / `*const T` parameters and results, `napi.Reference(T)` |
| `#[napi(writable = false)]`, symbol-keyed members | `napi_members` (`.writable`, `.enumerable`, `.configurable`, `.symbol`, `.symbol_for`) |
| `#[napi] enum` (string enum) | `enum`: a string union |
| numeric enums (`Kind.Dog === 0`) | an `enum` with `pub const napi_enum = .numeric;` (1.23, experimental): `export declare enum`, `InvalidArg` for a value that is no variant |
| structured enums, `#[napi(discriminant = "type2")]` | `union(enum)` with `pub const napi_union = .{ .tag = "type2", .flatten = true }` |
| `Either<A, B>` | a `napi.Value` you dispatch on, typed with `napi.Typed(napi.Value, "A \| B")`; `napi.TypedArrayAny` (1.23) for any typed array |
| `Option<T>` | `?T` (`T \| null`, also accepts `undefined`) |
| `Result<T>`, `Error::new(Status::InvalidArg, ..)` | `E!T` (`err.code` = the Zig error name); `env.throw(.type_error, "...", .{})`; `napi.Result(T)` with a message and code of your choosing, also from an async task (1.23) |
| `String`, `&str` | `[]const u8` (results from an `Allocator` parameter) |
| `Vec<T>` | `[]const T` |
| `HashMap<String, T>` | `napi.Record(T)`; `napi.Map(K, V)` for a JS `Map` |
| `BigInt`, `i64n` | `i128` / `u128` / `napi.BigInt(i64 \| u64)` |
| `Buffer`, `Uint8Array`, `Float64Array`, ... | `napi.Buffer`, `napi.TypedArray(T)`, `napi.ArrayBuffer`; `napi.OwnedBuffer` for zero-copy results; `napi.Bytes` for owned copies |
| `JsDate` | `napi.Date` |
| `JsSymbol`, `Symbol::for_desc` | `napi.Symbol` (`create`, `forKey`, `wellKnown`) |
| external Latin-1 / UTF-16 strings | `napi.ExternalString(u8 \| u16)` |
| `External<T>` | `napi.External(T)` (type-tagged; `ExternalObject<'T'>` in the `.d.ts`) |
| `JsFunction`, `Function<A, R>` | `napi.Function(fn (A) R)` |
| `ThreadsafeFunction` | `napi.ThreadsafeFunction(fn (A) void)` |
| `call_async`, `call_with_return_value` | `ThreadsafeFunction(fn (A) R)`: `callWait`, or `start` + `Pending.poll` in an `Async` task; result `napi.Outcome(R)` |
| err-first thread-safe callbacks | `napi.ThreadsafeFunction(fn (?anyerror, T) void)` |
| `AsyncTask` / `Task`, `async fn` | `napi.Async(T)` (`.spawn(work, args)`) |
| `AbortSignal` | `?napi.AbortSignal` + `.cancelOn(signal)`; `napi.CancelToken` in the work function |
| `PromiseRaw`, `Promise<T>` parameter | `napi.Promise(T)` (`.then`); `napi.Deferred(T)` to settle by hand |
| `AsyncTask::finally` / settle-time callbacks | a `toNapi` hook on the result type (runs on the JS thread as the task settles) |
| `#[napi(iterator)]` / `Generator` | generator classes: `pub const napi_iterator = .sync` (or `.async` for `AsyncGenerator`); `next` / `ret` / `throw` hooks |
| returning an iterable | `napi.Iterator(Iter)`, `napi.AsyncIterator(Iter)` |
| `ReadableStream` from Rust | `napi.ReadableStream(Iter)` |
| reading a JS `ReadableStream` | `napi.ReadableStreamReader(T)` |
| `Env::define_class`, `Property::with_getter_closure` | `napi.defineClass` / `napi.defineProperties` with functions bound to `napi.bind` data |
| `#[napi(module_exports)]` | `pub fn napi_init(env: napi.Env, exports: napi.Value) !void` |
| `#[napi(namespace = "x")]` | a struct with `pub const napi_namespace = true` |
| `Env::add_env_cleanup_hook` | `env.addCleanupHook(ctx, fn)` |
| `JsUnknown` | `napi.Value` |
| raw `napi_*` calls (`napi::sys`) | `napi.c` / the `napi-sys` module |
| a Rust `panic!` caught by napi-rs | return an error (a Zig panic aborts the process) |

## Tooling

| napi-rs | napi-zig |
| --- | --- |
| `@napi-rs/cli` | `@hunghg255/napi-zig-cli` |
| `napi new` | `npx @hunghg255/napi-zig-cli new my-addon` |
| `napi build --platform --release` | `napi-zig build` (optimized by default; `--debug`) |
| `napi build --target x86_64-unknown-linux-gnu` | `napi-zig build --target linux-x64-gnu` (target ids as in npm) |
| cross-compiling with `--zig` / `--use-cross` | built in: Zig cross-compiles every target |
| `napi artifacts` | `napi-zig artifacts` |
| `napi prepublish` + `npm publish` | `napi-zig publish` (`--dry-run`) |
| `napi version` (as the `version` script) | `napi-zig version` (as the `version` script; also bumps by itself: `napi-zig version patch`) |
| `package.json` `napi.binaryName`, `napi.targets` | `napi.name`, `napi.targets` |
| `wasm32-wasip1-threads` | `wasm32-wasi-threads` (also `wasm32-wasi` without threads) |
| generated `index.d.ts` | generated by the build itself, for the target being built |

The package layout is the familiar one: a main package with a loader and
`index.d.ts`, and one `<name>-<target>` package per platform in
`optionalDependencies`.

## A function, both ways

```rust
#[napi]
pub fn sum(a: i32, b: i32) -> i32 {
  a + b
}

#[napi]
pub fn greet(name: String) -> napi::Result<String> {
  if name.is_empty() {
    return Err(napi::Error::from_reason("EmptyName"));
  }
  Ok(format!("Hello, {}!", name))
}
```

```zig
const std = @import("std");
const napi = @import("napi");

pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0) return error.EmptyName;
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

comptime {
    napi.module(@This());
}
```

## Things that work differently

- **Validation is always on.** napi-zig checks every argument (type, integer
  range, array length, union tag) and throws its own `TypeError` /
  `RangeError`; there is no `strict` mode to opt into, and error texts
  differ from napi-rs's.
- **Memory is explicit.** Results that need memory come from an
  `Allocator` parameter (a per-call arena); anything that outlives the call
  uses `napi.allocator` and is freed in `deinit`. See
  [Allocators & memory](/guide/memory).
- **Async work is synchronous Zig on a pool thread.** There is no async
  runtime: a work function blocks, or returns `napi.Poll` with a
  `napi.Waker` to wait without holding a thread.
- **Inheritance is composition** (`napi_extends`), and generic structs are
  exported per instantiation with a shared TypeScript interface.
- **Static members** default to writable and configurable (napi-rs: no
  attributes); spell them out with `napi_members` when it matters.

For everything else, the
[compat addon's source](https://github.com/hunghg255/napi-zig/blob/main/examples/napi-rs-compat/src/lib.zig)
shows napi-zig code for each napi-rs feature, next to napi-rs's tests.
