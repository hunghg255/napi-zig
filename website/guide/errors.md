# Errors

Errors are values in Zig, and napi-zig keeps them that way: a function that
returns an error union throws in JS.

## Zig errors become JS errors

```zig
pub fn divide(a: f64, b: f64) !f64 {
    if (b == 0) return error.DivisionByZero;
    return a / b;
}
```

```js
try {
  addon.divide(1, 0)
} catch (err) {
  err instanceof Error // true
  err.message          // 'DivisionByZero'
  err.code             // 'DivisionByZero'
}
```

`E!T` appears as plain `T` in the `.d.ts`. The error name is both the
`message` and the `code`, so JS code can branch on `err.code` without
parsing text.

## Custom messages and error classes

To choose the message and the error class, take a `napi.Env` and return
`env.throw(kind, format, args)`. It throws, and returns
`error.PendingException`, which tells napi-zig an exception is already
pending - so it composes with `try` and `return`:

```zig
pub fn checkedSqrt(env: napi.Env, value: f64) !f64 {
    if (value < 0) return env.throw(.range_error, "cannot take the square root of {d}", .{value});
    return @sqrt(value);
}
```

```js
addon.checkedSqrt(-1) // RangeError: cannot take the square root of -1
```

`napi.ErrorKind` is `.@"error"`, `.type_error` or `.range_error`. `napi.Env`
also has `throwValue` (throw any JS value), `throwZigError`,
`createZigError`, `isExceptionPending` and `takeException`.

## Errors as values: `napi.Result` (1.23, experimental)

Where there is no `napi.Env` to throw with - a [`napi.Async`](/guide/async)
work function runs on another thread - return a `napi.Result(T)`: `.ok`
with the value, or `.err` with a `napi.JsError` (a message, an optional
`code` and a `kind`). From a function it is the value or a throw; from a
task, the value or a rejection. The `.d.ts` says `T`.

```zig
fn parseWork(arena: std.mem.Allocator, text: []const u8) napi.Result(u32) {
    const n = std.fmt.parseInt(u32, text, 10) catch |err|
        return .failPrint(arena, "GenericFailure", "Parse '{s}' failed: {s}", .{ text, @errorName(err) });
    if (n == 0) return .{ .err = .{ .kind = .range_error, .code = "ERR_ZERO", .message = "zero is not allowed" } };
    return .{ .ok = n };
}

pub fn parseAsync(text: []const u8) napi.Async(napi.Result(u32)) {
    return napi.Async(napi.Result(u32)).spawn(parseWork, .{text});
}
```

```js
await addon.parseAsync('42')  // 42
await addon.parseAsync('4x2') // Error: Parse '4x2' failed: InvalidCharacter (code 'GenericFailure')
await addon.parseAsync('0')   // RangeError: zero is not allowed (code 'ERR_ZERO')
```

`fail(code, message)` takes a message that outlives the call (a literal);
`failPrint` formats one into an allocator - in a task, its arena - and
falls back to the format string if that runs out of memory. A `JsError`
returned on its own is an `Error` *object*, not a throw.

## Conversion errors

Arguments that do not convert never reach your function. napi-zig throws a
`TypeError` or `RangeError` naming the problem:

| Call | Error |
| --- | --- |
| `sum('1', 2)` for `i32` | `TypeError: expected number, got string` |
| `sum(1.5, 2)` | `TypeError: expected an integer, got 1.5` |
| `sum(2 ** 31, 0)` | `RangeError: 2147483648 does not fit in i32` |
| `halveI64(2 ** 53)` for `i64` | `RangeError: 9007199254740992 is not a safe integer; pass a bigint` |
| `toF32(1e39)` for `f32` | `RangeError: 1e39 does not fit in f32` (NaN and the infinities pass) |
| `cLength('a\0b')` for `[:0]const u8` | `TypeError: string contains a NUL character` |
| `unixSeconds(new Date(NaN))` for `napi.Date` | `RangeError: invalid date` |
| `dot([1, 2], ...)` for `[3]f64` | `TypeError: expected an array of length 3, got length 2` |
| `swapPair([1, 'a', 'b'])` for a tuple `struct { i32, []const u8 }` | `TypeError: expected an array of length 2, got length 3` |
| `nextColor('pink')` for an `enum` | `TypeError: invalid value 'pink' for enum Color` |
| `midpoint({ x: 1 }, ...)` for a struct | `TypeError: missing property 'y' (Point)` |
| `echoEvent({ kind: 'nope' })` for a `napi_union` | `TypeError: invalid kind 'nope' for union Event` |
| a `*Animal` parameter given another class | `TypeError` - never a bad pointer cast |

When the value that fails is nested inside an argument, the message starts
with the path to it (1.13): `[i]` for an element of an array, slice or
tuple, the property name for a struct field, a `napi.Record` entry or a
union's tag / `value`, and `["key"]` (or `[entry i]`) for a `napi.Map`
value:

```zig
pub const Drawing = struct {
    lines: []const Line = &.{},
    shapes: []const Shape = &.{},
    events: []const Event = &.{},
    layers: napi.Record([]const Point) = .{ .entries = &.{} },
    weights: napi.Map([]const u8, [2]f64) = .{ .entries = &.{} },
    span: struct { u32, Point } = .{ 0, .{ .x = 0, .y = 0 } },
};

pub const Line = struct { at: Point, to: Point };

pub fn drawingSize(drawing: Drawing) u32 { ... }
```

| Call | Error |
| --- | --- |
| `drawingSize({ lines: [line, { at: { x: 'a', y: 0 }, to }] })` | `TypeError: lines[1].at.x: expected number, got string` |
| `drawingSize({ lines: [line, { at }] })` | `TypeError: lines[1]: missing property 'to' (Line)` |
| `drawingSize({ span: [-1, point] })` | `RangeError: span[0]: -1 does not fit in u32` |
| `drawingSize({ layers: { 'top layer': [{ x: 1 }] } })` | `` TypeError: layers["top layer"][0]: missing property 'y' (Point) `` |
| `drawingSize({ weights: new Map([['b', [1, 'x']]]) })` | `TypeError: weights["b"][1]: expected number, got string` |
| `drawingSize({ shapes: [{ type: 'circle', value: '1' }] })` | `TypeError: shapes[0].value: expected number, got string` |

The path costs nothing when the conversion succeeds: it is added as the
error unwinds. Only `TypeError`s and `RangeError`s get one; an exception a
getter throws passes through unchanged.

Results are checked too: a `u64` result outside the safe-integer range
throws `RangeError: ... is not a safe integer; return a napi.BigInt or i128
instead`.

## Exceptions from JS callbacks

When a [`napi.Function`](/guide/functions#callbacks) you call throws, `call`
returns an error and the JS exception stays pending. Propagate it with
`try` and the caller receives the original exception, class and all:

```zig
pub fn mapInts(alloc: std.mem.Allocator, items: []const i32, f: napi.Function(fn (i32, u32) i32)) ![]i32 {
    const out = try alloc.alloc(i32, items.len);
    for (items, 0..) |item, i| out[i] = try f.call(.{ item, @intCast(i) });
    return out;
}
```

```js
addon.mapInts([1], () => { throw new RangeError('mine') }) // RangeError: mine
```

## Errors in async code

- A [`napi.Async`](/guide/async) work function that returns an error
  rejects the promise with an `Error` whose `code` is the error name; one
  that returns a [`napi.Result`](#errors-as-values-napi-result-1-23-experimental)
  rejects with the message, code and class it chose (1.23).
- With `pub const napi_async_stack_traces = true;` in the root file, those
  rejections carry the JS stack of the call that started the task. It costs
  a few microseconds per task, so it is off by default.
- What JS threw can cross threads unchanged: a work function that returns
  `napi.Outcome(T)` resolves with `.returned` or rejects with `.threw` - the
  very value JS threw, not a copy. See
  [thread-safe function results](/guide/threads#waiting-for-the-result).
- Zig errors can also be *passed* to JS: an `anyerror` or `?anyerror`
  argument of a thread-safe function becomes an `Error` object (or `null`),
  which is how err-first callbacks are written.

## Panics

A Zig panic is not an exception: it aborts the process, as in any Zig
program. Return errors for anything a caller can cause, and build with
`-Doptimize=safe` (or debug) while developing to get safety checks with
stack traces.
