# Functions & type mapping

Every `pub fn` of the root file is exported as a JS function. Its
parameters and result are converted according to their Zig types, and the
same types produce its TypeScript signature.

```zig
/// Adds two 32-bit integers.
pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

pub fn average(values: []const f64) f64 {
    if (values.len == 0) return 0;
    var total: f64 = 0;
    for (values) |v| total += v;
    return total / @as(f64, @floatFromInt(values.len));
}
```

```js
addon.sum(2, 3)               // 5
addon.average([1, 2, 3, 4])   // 2.5
addon.sum('1', 2)             // TypeError: expected number, got string
addon.sum(1.5, 2)             // TypeError: expected an integer, got 1.5
addon.sum(2 ** 31, 0)         // RangeError: 2147483648 does not fit in i32
addon.sum(1)                  // TypeError (missing argument)
```

Arguments are always checked: integer parameters reject non-integers and
out-of-range values instead of truncating them, an `f32` parameter refuses
a finite number beyond its range (`RangeError: 1e39 does not fit in f32`)
instead of turning it into `Infinity`, and the error says what was
expected. (Examples on this page come from
[`examples/basic`](https://github.com/hunghg255/napi-zig/tree/main/examples/basic),
whose tests check them.)

## Names

`snake_case` names of functions, methods and fields become `camelCase` in
JS (`fn add_days` is `addDays`). Type names and `ALL_CAPS` constants keep
their names. Leading and trailing underscores are kept: from 1.23 a run of
them too (`__napi_binding_target` is `__napiBindingTarget`). Declarations whose name starts with `napi_` are reserved and
never exported.

Other `pub` values are exported as constants:

```zig
pub const VERSION = "0.1.0";
pub const MAX_ITEMS: u32 = 1024;
```

```js
addon.VERSION    // '0.1.0'
addon.MAX_ITEMS  // 1024
```

## Numbers

```zig
/// 64-bit integers are JS numbers as long as they are safe integers.
pub fn addU64(a: u64, b: u64) u64 {
    return a + b;
}

pub fn factorial(n: u32) u128 {
    var result: u128 = 1;
    var i: u128 = 2;
    while (i <= n) : (i += 1) result *= i;
    return result;
}

pub fn bigTimesTwo(value: napi.BigInt(i64)) napi.BigInt(i64) {
    return .{ .value = value.value * 2 };
}
```

```js
addon.addU64(2 ** 40, 1)       // 1099511627777
addon.addU64(5n, 6)            // 11 (bigint accepted as input)
addon.addU64(Number.MAX_SAFE_INTEGER, 1) // RangeError: not a safe integer
addon.factorial(30)            // 265252859812191058636308480000000n
addon.bigTimesTwo(-(2n ** 40n)) // -2199023255552n
```

`i64` / `u64` / `isize` / `usize` are `number`s and must be safe integers;
use `i128`, `u128` or `napi.BigInt(i64 | u64)` when you need `bigint`. As
parameters they also take a `bigint` (`number | bigint` in the `.d.ts`),
which is exact; a `number` beyond
`Number.MAX_SAFE_INTEGER` is refused with a `RangeError` (`9007199254740992
is not a safe integer; pass a bigint`), since it may not be the integer
that was meant. A fraction, `NaN` or an infinity is a `TypeError`.

## Strings, slices, arrays and tuples

`[]const u8` is a UTF-8 string. (A `[:0]const u8` parameter is the same
string, 0-terminated for C APIs; it refuses a string with a NUL character
inside - `TypeError: string contains a NUL character` - which C would read
only up to there, while `[]const u8` keeps it whole.) A function that
builds a new string asks for an allocator - see
[Allocators & memory](/guide/memory):

```zig
/// Builds a greeting. The allocator is a per-call arena: the result is
/// copied into a JS string and the memory is released automatically.
pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0) return error.EmptyName;
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

pub fn splitWords(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| try words.append(alloc, word);
    return words.items;
}

pub fn minMax(values: []const i32) struct { i32, i32 } {
    var min: i32 = std.math.maxInt(i32);
    var max: i32 = std.math.minInt(i32);
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ min, max };
}

pub fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
```

```js
addon.greet('thế giới 🌏')   // 'Hello, thế giới 🌏!'
addon.splitWords('a b  c')   // ['a', 'b', 'c']
addon.minMax([3, 1, 2])      // [1, 3]
addon.dot([1, 2, 3], [4, 5, 6]) // 32
addon.dot([1, 2], [3, 4, 5])    // TypeError: the length is checked
```

The length of a `[N]T` or a tuple must match exactly: a shorter or
longer array throws `TypeError: expected an array of length 3, got length
2`.

## Optionals

`?T` is `T | null` and also accepts `undefined`; trailing optional
parameters may be left out. A function type is parenthesized in a union
or an array: `?napi.Function(fn (i32) i32)` is `((arg0: number) =>
number) | null`.

```zig
pub fn orDefault(value: ?i32, fallback: ?i32) i32 {
    return value orelse fallback orelse -1;
}

pub fn findIndex(haystack: []const i32, needle: i32) ?u32 {
    for (haystack, 0..) |item, i| {
        if (item == needle) return @intCast(i);
    }
    return null;
}
```

```js
addon.orDefault()          // -1
addon.orDefault(null, 3)   // 3
addon.findIndex([1, 2], 5) // null
```

```ts
export declare function orDefault(value?: number | null, fallback?: number | null): number
export declare function findIndex(haystack: number[], needle: number): number | null
```

## Injected parameters

Some parameter types are not JS arguments. napi-zig fills them in, and they
do not appear in the `.d.ts`:

| Parameter | What you get |
| --- | --- |
| `std.mem.Allocator` | a per-call arena, released after the result has been converted ([more](/guide/memory)) |
| `napi.Env` | the Node-API environment: throw errors, create values, cleanup hooks |
| `napi.This` | the JS `this` of the call (`.value`) |
| `self` of a method | the class instance (`T`, `*T` or `*const T`) - see [Classes](/guide/classes) |

They may appear anywhere in the parameter list; the remaining parameters are
the JS arguments, in order.

## Dates, records and maps

```zig
pub fn addDays(date: napi.Date, days: f64) napi.Date {
    return .{ .ms = date.ms + days * 24 * 60 * 60 * 1000 };
}

pub fn sumRecord(scores: napi.Record(f64)) f64 {
    var total: f64 = 0;
    for (scores.entries) |entry| total += entry.value;
    return total;
}

pub fn invertMap(alloc: std.mem.Allocator, map: napi.Map([]const u8, i32)) !napi.Map(i32, []const u8) {
    const Inverted = napi.Map(i32, []const u8);
    const entries = try alloc.alloc(Inverted.Entry, map.entries.len);
    for (entries, map.entries) |*out, in| out.* = .{ .key = in.value, .value = in.key };
    return .{ .entries = entries };
}
```

```ts
export declare function addDays(date: Date, days: number): Date
export declare function sumRecord(scores: Record<string, number>): number
export declare function invertMap(map: Map<string, number>): Map<number, string>
```

A `napi.Date` is never an Invalid Date: `new Date(NaN)` as an argument
throws `RangeError: invalid date` (for a `?napi.Date` too - only `null` and
`undefined` are null), so `date.seconds()` always has a time to work with.
A date made in Zig can be checked with `date.isValid()`.

A `napi.Record` reads the object's own enumerable string keys - what
`Object.keys` lists. Inherited keys and symbols are left out.

## Callbacks

`napi.Function(fn (...) R)` is a typed handle to a JS function. Calling it
converts the arguments to JS and the result back; an exception thrown by the
callback propagates as a Zig error and is rethrown to the caller untouched.

```zig
pub fn mapInts(alloc: std.mem.Allocator, items: []const i32, f: napi.Function(fn (i32, u32) i32)) ![]i32 {
    const out = try alloc.alloc(i32, items.len);
    for (items, 0..) |item, i| out[i] = try f.call(.{ item, @intCast(i) });
    return out;
}

pub fn callWithGreeting(alloc: std.mem.Allocator, f: napi.Function(fn ([]const u8) []const u8)) ![]const u8 {
    return f.callAlloc(alloc, .{"hello from zig"});
}
```

```js
addon.mapInts([1, 2, 3], (value, index) => value * 10 + index) // [10, 21, 32]
addon.callWithGreeting((text) => text.toUpperCase())          // 'HELLO FROM ZIG'
```

```ts
export declare function mapInts(items: number[], f: (arg0: number, arg1: number) => number): number[]
```

Use `callAlloc` when the result needs memory (strings, slices). A
`napi.Function` is only valid during the call that received it; to call JS
later or from another thread, use a
[`ThreadsafeFunction`](/guide/threads).

`napi.createFunction(env, name, func)` goes the other way: it makes a JS
function from a Zig function at run time, converted like an export.

```zig
pub fn makeAdder(env: napi.Env) !napi.Typed(napi.Value, "(a: number, b: number) => number") {
    return .{ .value = try napi.createFunction(env, "sum", sum) };
}
```

## Raw values

`napi.Value` is an unconverted JS value (`unknown` in the `.d.ts`), with
helpers such as `typeOf`, `get` / `set`, `as(T, alloc)` and `call`. Wrap it
in `napi.Typed` to give it a precise TypeScript type (see
[TypeScript](/guide/typescript)).

```zig
pub fn typeName(value: napi.Value) ![]const u8 {
    return @tagName(try value.typeOf());
}

pub fn makeObject(env: napi.Env, key: [:0]const u8, value: napi.Value) !napi.Value {
    const object: napi.Value = .{ .env = env, .raw = try env.createObject() };
    try object.set(key, value);
    try object.set("answer", @as(i32, 42));
    return object;
}
```

The whole C API is available as `napi.c` for anything the framework does
not wrap.

## Type mapping

The contract between Zig types and JS / TypeScript (from
[ARCHITECTURE.md](https://github.com/hunghg255/napi-zig/blob/main/ARCHITECTURE.md#type-mapping)):

<!--@include: ./_type-mapping.md-->
