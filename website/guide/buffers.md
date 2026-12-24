# Buffers & typed arrays

Binary data is where native code pays off. napi-zig hands Zig a **zero-copy
slice** of a JS buffer with a single Node-API call, so a function over a
64 KiB buffer is all loop. (Native builds: on WebAssembly a buffer argument
is [copied](#on-webassembly), and how you pass it matters.) Examples come from
[`examples/buffer`](https://github.com/hunghg255/napi-zig/blob/main/examples/buffer/src/lib.zig).

| Zig | JS | As a parameter | As a result |
| --- | --- | --- | --- |
| `napi.Buffer` | `Buffer` | zero-copy view (`.data: []u8`) | copied |
| `napi.ArrayBuffer` | `ArrayBuffer` | zero-copy view | copied |
| `napi.TypedArray(T)` | `Float64Array`, `Uint32Array`, ... (by `T`) | zero-copy view (`.data: []T`) | copied |
| `napi.OwnedBuffer` | `Buffer` | - | **zero-copy**: JS takes the allocation, freed on GC |
| `napi.Bytes` | `Uint8Array` | copied into the call's arena (accepts a string, typed array or `ArrayBuffer`) | a `Uint8Array` |
| `napi.TypedArrayAny` (1.23, experimental) | any typed array | zero-copy view of any element type (`.kind`, `.bytes`, `.len`, `.slice(T)`) | the same array, or a new one of `.kind` |

## Reading and writing in place

Parameters are views of the JS memory: writes are visible to JS.

```zig
/// Mutates the caller's buffer in place (zero-copy view).
pub fn fillBuffer(target: napi.Buffer, value: u8) void {
    @memset(target.data, value);
}

/// Negates a typed array in place.
pub fn negateInPlace(values: napi.TypedArray(f64)) void {
    for (values.data) |*v| v.* = -v.*;
}

pub fn sumFloat64(values: napi.TypedArray(f64)) f64 {
    var total: f64 = 0;
    for (values.data) |v| total += v;
    return total;
}
```

```js
const values = new Float64Array([1, -2])
addon.negateInPlace(values)               // values is now [-1, 2]
addon.sumFloat64(values)                  // 1
addon.sumFloat64(new Float32Array(1))     // TypeError: expected a Float64Array
```

A view is only valid during the call: do not keep `.data` after returning
(copy it, or use `napi.Bytes`, if you need it later - for example in an
[`Async`](/guide/async) task or a stream).

## Any typed array: `napi.TypedArrayAny` (1.23, experimental)

`napi.TypedArray(T)` takes one class (`Float64Array` for `f64`).
`napi.TypedArrayAny` takes any of them - `Int8Array` to `BigUint64Array`,
`Float16Array`, a `Buffer` - and says which in `kind`; `slice(T)` is the
elements as `T` when `T` fits the kind, `null` otherwise:

```zig
pub fn doubleInPlace(array: napi.TypedArrayAny) !void {
    if (array.slice(f32)) |floats| {
        for (floats) |*v| v.* *= 2;
    } else if (array.slice(i32)) |ints| {
        for (ints) |*v| v.* *%= 2;
    } else return error.UnsupportedArray;
}
```

A `DataView`, an `ArrayBuffer` or anything else is a `TypeError: expected
a typed array`. With `napi.Typed`, it covers napi-rs's `Either<String,
Uint8Array>` without raw calls:

```zig
pub fn byteLengthOf(alloc: std.mem.Allocator, input: napi.Typed(napi.Value, "string | Uint8Array")) !usize {
    const value = input.value;
    if (try value.typeOf() == .string) return (try value.as([]const u8, alloc)).len;
    const array = try value.as(napi.TypedArrayAny, alloc);
    const data = array.slice(u8) orelse return value.env.throw(.type_error, "expected a string or a Uint8Array, got a {s}", .{@tagName(array.kind)});
    return data.len;
}
```

## Returning binary data

Returning a `Buffer` or `TypedArray` copies the slice into a new JS object,
so the slice can come from the call's arena:

```zig
pub fn xorBuffer(alloc: std.mem.Allocator, input: napi.Buffer, key: u8) !napi.Buffer {
    const out = try alloc.dupe(u8, input.data);
    for (out) |*byte| byte.* ^= key;
    return .{ .data = out };
}

pub fn range(alloc: std.mem.Allocator, n: u32) !napi.TypedArray(u32) {
    const data = try alloc.alloc(u32, n);
    for (data, 0..) |*slot, i| slot.* = @intCast(i);
    return .{ .data = data };
}
```

For large results, `napi.OwnedBuffer` hands the allocation itself to JS -
no copy - and frees it with the given allocator when the `Buffer` is
collected. It must come from a long-lived allocator, never the arena:

```zig
/// Hands the allocation to JS without copying; it is freed when the Buffer
/// is garbage collected.
pub fn zeroCopyBuffer(len: u32, fill: u8) !napi.OwnedBuffer {
    const data = try napi.allocator.alloc(u8, len);
    @memset(data, fill);
    return .{ .data = data, .allocator = napi.allocator };
}
```

## Fast loops: use `@Vector`

Zig 0.17.1 does not auto-vectorize a plain scalar loop the way clang and
rustc do. For hot loops over large buffers, write the SIMD yourself - it is
ten lines, and in the [benchmarks](/benchmarks) 6-7x faster than the
scalar loop and 1.6-1.8x faster than auto-vectorized C:

```zig
/// Sums the bytes of a buffer with explicit SIMD.
pub fn sumBytes(input: napi.Buffer) u32 {
    const lanes = comptime std.simd.suggestVectorLength(u8) orelse 16;
    const Bytes = @Vector(lanes, u8);
    const Sums = @Vector(lanes, u32);

    const data = input.data;
    var sums: Sums = @splat(0);
    var i: usize = 0;
    while (i + lanes <= data.len) : (i += lanes) {
        const block: Bytes = data[i..][0..lanes].*;
        sums +%= @as(Sums, block);
    }
    var total: u32 = @reduce(.Add, sums);
    for (data[i..]) |byte| total +%= byte; // the tail, shorter than one vector
    return total;
}
```

### Several builds of a loop: runtime CPU dispatch (1.23)

An addon is built for the target's baseline CPU - on x86_64 SSE2, so
4 lanes of `f32` - to load on every machine. To use AVX2 where the CPU
has it, build the loop once more for `x86_64_v3` with
`addon.addCpuVariant` and pick the build at run time:
[Zig toolchain notes](/guide/toolchain#runtime-cpu-dispatch-1-23-experimental). The
buffer example's dot product is 1.2-1.3x faster that way on data in the
caches.

## Strings without copies

`napi.ExternalString(u8)` (Latin-1) and `napi.ExternalString(u16)`
(UTF-16) return a string that shares memory with the engine where the host
supports it (Node-API 10: Node.js >= 22.14, with `.napi_version = 10` in
`addAddon` or dynamic host binding), and copies otherwise. The data is
freed with the given allocator:

```zig
pub fn latin1String(length: u32, byte: u8) !napi.ExternalString(u8) {
    const data = try napi.allocator.alloc(u8, length);
    @memset(data, byte);
    return .{ .data = data, .allocator = napi.allocator };
}
```

`napi.ExternalString(u8).supported()` tells whether this host shares or
copies.

## On WebAssembly

Under emnapi, native code gets a **copy** of a JS buffer's contents in wasm
memory. napi-zig copies what a call wrote back into the JS buffer when the
call returns, but a pointer kept past the call sees no later JS writes. In a
browser, `napi.Buffer` results need a `Buffer` polyfill; typed arrays work
as they are. See [WebAssembly](/guide/webassembly).

### Small pieces of a big buffer

emnapi copies the **whole `ArrayBuffer`** behind a view, on every call, even
when the view is a few bytes of it. A loop that hands an addon small
`subarray`s of one big buffer is instant natively and quadratic on
WebAssembly. With 64-byte pieces of a 16 MiB buffer (Node.js 22, x64; rounded):

| | Native | WebAssembly |
| --- | --- | --- |
| `f(big.subarray(a, b))` | 0.1 µs | 700-1400 µs |
| `f(Uint8Array.prototype.slice.call(big, a, b))` | 1 µs | 25 µs |
| 1000 pieces in one call, as below | 0.4 µs | 2800 µs in all |

So pass the big buffer once, and the pieces as offsets:

```zig
/// Sums pieces of a buffer in one call: `ranges` holds an offset and a
/// length for each. On WebAssembly a call per piece would copy the whole
/// `ArrayBuffer` behind the piece every time.
pub fn sumRanges(alloc: std.mem.Allocator, input: napi.Buffer, ranges: napi.TypedArray(u32)) !napi.TypedArray(u32) {
    const sums = try alloc.alloc(u32, ranges.data.len / 2);
    for (sums, 0..) |*sum, i| {
        const start = ranges.data[2 * i];
        const len = ranges.data[2 * i + 1];
        if (start > input.data.len or len > input.data.len - start) return error.RangeOutOfBounds;
        sum.* = 0;
        for (input.data[start..][0..len]) |byte| sum.* +%= byte;
    }
    return .{ .data = sums };
}
```

```js
addon.sumRanges(big, new Uint32Array([0, 64, 4096, 128])) // two sums
```

Where a call per piece cannot be avoided, copy the piece first with
`Uint8Array.prototype.slice.call(view)`. Two methods look like a copy and
are not: `Buffer.prototype.slice` is a view, and a small `Buffer.from(...)`
is a view of Node.js's shared pool. The call then works on the copy: what it
writes there does not reach the big buffer.
