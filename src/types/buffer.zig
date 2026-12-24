//! Binary data: `Buffer`, `OwnedBuffer`, `ArrayBuffer`, `TypedArray(T)`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const c = @import("napi-sys");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const convert = @import("../convert/convert.zig");

/// A Node.js `Buffer` (any `Uint8Array` is accepted as input).
///
/// As a parameter, `data` is a zero-copy view of the JS memory: it is valid
/// for the duration of the call only (copy it before handing it to another
/// thread). As a return value, `data` is copied into a new `Buffer`.
///
/// On WebAssembly `data` is a copy, and emnapi makes it by copying the whole
/// `ArrayBuffer` behind the view on every call: take a big buffer once, with
/// offsets, rather than in many small pieces.
pub const Buffer = struct {
    data: []u8,

    pub const napi_ts = .{ .literal = "Buffer" };

    /// Converting from JS never allocates (see `napi.Function.call`).
    pub const napi_no_arena = true;

    pub fn fromNapi(env: Env, raw: c.napi_value, _: Allocator) Error!Buffer {
        // One call on the success path: asking for the contents of
        // something that is not a buffer fails, which is the type check.
        var ptr: ?*anyopaque = null;
        var len: usize = 0;
        if (c.napi_get_buffer_info(env.raw, raw, &ptr, &len) != .ok) {
            return env.throw(.type_error, "expected a Buffer or Uint8Array", .{});
        }
        return .{ .data = bytes(ptr, len) };
    }

    /// WebAssembly: what the call wrote into `data` reaches JS.
    pub fn napiWriteBack(self: Buffer, env: Env, raw: c.napi_value) void {
        syncBack(env, raw, self.data.len);
    }

    pub fn toNapi(self: Buffer, env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_create_buffer_copy(env.raw, self.data.len, self.data.ptr, null, &result));
        return result;
    }
};

/// A `Buffer` result that hands its memory to JS without copying.
///
/// `data` must have been allocated with `allocator` and must stay untouched
/// by Zig afterwards: it is freed with `allocator` when the JS `Buffer` is
/// garbage collected, possibly long after the call. Do not use the per-call
/// arena here; `napi.allocator` is the usual choice.
///
/// Runtimes that forbid external buffers (Electron's sandboxed pointers)
/// transparently get a copy instead.
pub const OwnedBuffer = struct {
    data: []u8,
    allocator: Allocator,

    pub const napi_ts = .{ .literal = "Buffer" };

    const Owner = struct {
        data: []u8,
        allocator: Allocator,

        fn finalize(_: c.napi_env, _: ?*anyopaque, hint: ?*anyopaque) callconv(.c) void {
            const owner: *Owner = @ptrCast(@alignCast(hint.?));
            const allocator = owner.allocator;
            allocator.free(owner.data);
            allocator.destroy(owner);
        }
    };

    /// Frees `data` when the buffer never reached JS (an aborted `Async`
    /// result, 1.13).
    pub fn napiAbandon(self: OwnedBuffer, _: Env) void {
        self.allocator.free(self.data);
    }

    pub fn toNapi(self: OwnedBuffer, env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        if (self.data.len == 0) {
            self.allocator.free(self.data);
            try env.check(c.napi_create_buffer(env.raw, 0, null, &result));
            return result;
        }
        const owner = self.allocator.create(Owner) catch {
            self.allocator.free(self.data);
            return error.OutOfMemory;
        };
        owner.* = .{ .data = self.data, .allocator = self.allocator };
        const status = c.napi_create_external_buffer(env.raw, self.data.len, self.data.ptr, &Owner.finalize, owner, &result);
        if (status == .ok) return result;
        // Not handed over: fall back to copying where externals are not
        // allowed, and release our side either way.
        defer Owner.finalize(null, null, owner);
        if (status != .no_external_buffers_allowed) try env.check(status);
        try env.check(c.napi_create_buffer_copy(env.raw, self.data.len, self.data.ptr, null, &result));
        return result;
    }
};

/// A JS `ArrayBuffer`. Same borrowing rules as `Buffer`.
pub const ArrayBuffer = struct {
    data: []u8,

    pub const napi_ts = .{ .literal = "ArrayBuffer" };

    /// Converting from JS never allocates (see `napi.Function.call`).
    pub const napi_no_arena = true;

    pub fn fromNapi(env: Env, raw: c.napi_value, _: Allocator) Error!ArrayBuffer {
        var is_ab = false;
        try env.check(c.napi_is_arraybuffer(env.raw, raw, &is_ab));
        if (!is_ab) return env.throw(.type_error, "expected an ArrayBuffer", .{});
        var ptr: ?*anyopaque = null;
        var len: usize = 0;
        try env.check(c.napi_get_arraybuffer_info(env.raw, raw, &ptr, &len));
        return .{ .data = bytes(ptr, len) };
    }

    /// WebAssembly: what the call wrote into `data` reaches JS.
    pub fn napiWriteBack(self: ArrayBuffer, env: Env, raw: c.napi_value) void {
        syncBack(env, raw, self.data.len);
    }

    pub fn toNapi(self: ArrayBuffer, env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        var ptr: ?*anyopaque = null;
        try env.check(c.napi_create_arraybuffer(env.raw, self.data.len, &ptr, &result));
        try fill(env, result, ptr, self.data);
        return result;
    }
};

/// Copies `data` into a new `ArrayBuffer`, through the `ptr` that
/// `napi_create_arraybuffer` returned for it.
fn fill(env: Env, arraybuffer: c.napi_value, ptr: ?*anyopaque, data: []const u8) Error!void {
    if (data.len == 0) return;
    @memcpy(bytes(ptr, data.len), data);
    if (builtin.cpu.arch.isWasm()) {
        // emnapi keeps the contents of a JS ArrayBuffer outside the wasm
        // memory: `ptr` is a copy in wasm memory that has to be written
        // back explicitly.
        var handle = arraybuffer;
        try env.check(emnapiSyncMemory()(env.raw, false, &handle, 0, data.len));
    }
}

/// emnapi's `emnapi_sync_memory(env, js_to_wasm, &value, offset, len)`:
/// copies between a JS `ArrayBuffer` (or view) and its copy in wasm memory.
fn emnapiSyncMemory() *const fn (c.napi_env, bool, *c.napi_value, usize, usize) callconv(.c) c.napi_status {
    return @extern(*const fn (c.napi_env, bool, *c.napi_value, usize, usize) callconv(.c) c.napi_status, .{
        .name = "emnapi_sync_memory",
        .library_name = "emnapi",
    });
}

/// WebAssembly: copies the wasm-side contents of an argument (a buffer,
/// typed array or `ArrayBuffer` passed in from JS) back to JS after the
/// call. Nothing to do natively, where `data` is the JS memory itself.
fn syncBack(env: Env, raw: c.napi_value, len: usize) void {
    if (!builtin.cpu.arch.isWasm() or len == 0) return;
    var handle = raw;
    _ = emnapiSyncMemory()(env.raw, false, &handle, 0, len);
}

fn bytes(ptr: ?*anyopaque, len: usize) []u8 {
    if (len == 0 or ptr == null) return &.{};
    return @as([*]u8, @ptrCast(ptr.?))[0..len];
}

/// A JS typed array with element type `T` (`TypedArray(f64)` is a
/// `Float64Array`). Same borrowing rules as `Buffer`.
pub fn TypedArray(comptime T: type) type {
    const kind: c.napi_typedarray_type, const ts_name: []const u8 = switch (T) {
        i8 => .{ .int8_array, "Int8Array" },
        u8 => .{ .uint8_array, "Uint8Array" },
        i16 => .{ .int16_array, "Int16Array" },
        u16 => .{ .uint16_array, "Uint16Array" },
        i32 => .{ .int32_array, "Int32Array" },
        u32 => .{ .uint32_array, "Uint32Array" },
        f32 => .{ .float32_array, "Float32Array" },
        f64 => .{ .float64_array, "Float64Array" },
        i64 => .{ .bigint64_array, "BigInt64Array" },
        u64 => .{ .biguint64_array, "BigUint64Array" },
        else => @compileError("napi: no typed array with element type '" ++ @typeName(T) ++ "'"),
    };
    return struct {
        data: []T,

        const Self = @This();
        pub const napi_ts = .{ .literal = ts_name };

        /// Converting from JS never allocates (see `napi.Function.call`).
        pub const napi_no_arena = true;

        pub fn fromNapi(env: Env, raw: c.napi_value, _: Allocator) Error!Self {
            var is_ta = false;
            try env.check(c.napi_is_typedarray(env.raw, raw, &is_ta));
            if (!is_ta) return env.throw(.type_error, "expected a " ++ ts_name, .{});
            var actual: c.napi_typedarray_type = undefined;
            var len: usize = 0;
            var ptr: ?*anyopaque = null;
            try env.check(c.napi_get_typedarray_info(env.raw, raw, &actual, &len, &ptr, null, null));
            if (actual != kind and !(T == u8 and actual == .uint8_clamped_array)) {
                return env.throw(.type_error, "expected a " ++ ts_name, .{});
            }
            if (len == 0 or ptr == null) return .{ .data = &.{} };
            return .{ .data = @as([*]T, @ptrCast(@alignCast(ptr.?)))[0..len] };
        }

        /// WebAssembly: what the call wrote into `data` reaches JS.
        pub fn napiWriteBack(self: Self, env: Env, raw: c.napi_value) void {
            syncBack(env, raw, self.data.len * @sizeOf(T));
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            var buffer: c.napi_value = null;
            var ptr: ?*anyopaque = null;
            const byte_len = self.data.len * @sizeOf(T);
            try env.check(c.napi_create_arraybuffer(env.raw, byte_len, &ptr, &buffer));
            try fill(env, buffer, ptr, std.mem.sliceAsBytes(self.data));
            var result: c.napi_value = null;
            try env.check(c.napi_create_typedarray(env.raw, kind, self.data.len, buffer, 0, &result));
            return result;
        }
    };
}

/// Bytes that are *owned* by Zig, for data that outlives the call - most
/// of all stream chunks, which are processed on another thread.
///
/// As a parameter, a string (as UTF-8), any typed array (a `Buffer`, a
/// `Uint8Array`, ...) or an `ArrayBuffer` is accepted and copied into the
/// call's arena, so `data` lives as long as the arena: until the call - or
/// the `Async` task, or the stream write - is over. As a result, `data` is
/// copied into a new `Uint8Array` (a plain one: also on hosts without
/// `Buffer`, such as a browser). (1.3)
pub const Bytes = struct {
    data: []const u8,

    pub const napi_ts = .{ .literal = "Uint8Array" };
    /// Holds no JS handle: can be deep-copied across threads (e.g. as a
    /// chunk read by a `napi.ReadableStreamReader`).
    pub const napi_plain_data = true;

    pub fn fromNapi(env: Env, raw: c.napi_value, arena: Allocator) Error!Bytes {
        // (Decoding a string copies it into the arena already.)
        if (try env.typeOf(raw) == .string) return .{ .data = try convert.fromJs([]const u8, env, raw, arena) };
        return .{ .data = try arena.dupe(u8, try view(env, raw)) };
    }

    /// The bytes of a typed array or `ArrayBuffer`, borrowed from JS.
    fn view(env: Env, raw: c.napi_value) Error![]const u8 {
        var is_view = false;
        try env.check(c.napi_is_typedarray(env.raw, raw, &is_view));
        if (is_view) {
            var kind: c.napi_typedarray_type = undefined;
            var len: usize = 0;
            var ptr: ?*anyopaque = null;
            try env.check(c.napi_get_typedarray_info(env.raw, raw, &kind, &len, &ptr, null, null));
            return bytes(ptr, len * elementSize(kind));
        }
        var is_ab = false;
        try env.check(c.napi_is_arraybuffer(env.raw, raw, &is_ab));
        if (is_ab) {
            var ptr: ?*anyopaque = null;
            var len: usize = 0;
            try env.check(c.napi_get_arraybuffer_info(env.raw, raw, &ptr, &len));
            return bytes(ptr, len);
        }
        return env.throw(.type_error, "expected a string, a typed array or an ArrayBuffer", .{});
    }

    pub fn toNapi(self: Bytes, env: Env) Error!c.napi_value {
        var buffer: c.napi_value = null;
        var ptr: ?*anyopaque = null;
        try env.check(c.napi_create_arraybuffer(env.raw, self.data.len, &ptr, &buffer));
        try fill(env, buffer, ptr, self.data);
        var result: c.napi_value = null;
        try env.check(c.napi_create_typedarray(env.raw, .uint8_array, self.data.len, buffer, 0, &result));
        return result;
    }
};

fn elementSize(kind: c.napi_typedarray_type) usize {
    return switch (kind) {
        .int8_array, .uint8_array, .uint8_clamped_array => 1,
        .int16_array, .uint16_array, .float16_array => 2,
        .int32_array, .uint32_array, .float32_array => 4,
        .float64_array, .bigint64_array, .biguint64_array => 8,
        _ => 1,
    };
}

/// A JS typed array of any element type (1.23): `Uint8Array`, `Buffer`,
/// `Float32Array`, ... The bytes are borrowed from JS as `Buffer`'s are,
/// for the call. For arguments that take several kinds of value - napi-rs's
/// `Either<String, Uint8Array>` - take a `napi.Value` and convert it:
///
///     pub fn load(arena: std.mem.Allocator, input: napi.Value) ![]const u8 {
///         if (try input.typeOf() == .string) return input.as([]const u8, arena);
///         const array = try input.as(napi.TypedArrayAny, arena);
///         return array.slice(u8) orelse error.ExpectedUint8Array;
///     }
pub const TypedArrayAny = struct {
    kind: Kind,
    /// The elements' bytes (`len * kind.size()`).
    bytes: []u8,
    /// The number of elements.
    len: usize,
    /// The JS object, when it came from JS (`toNapi` returns it as is;
    /// otherwise it makes a new typed array from `bytes`).
    raw: c.napi_value = null,

    /// The element type, by the JS class's name.
    pub const Kind = enum {
        Int8Array,
        Uint8Array,
        Uint8ClampedArray,
        Int16Array,
        Uint16Array,
        Int32Array,
        Uint32Array,
        Float16Array,
        Float32Array,
        Float64Array,
        BigInt64Array,
        BigUint64Array,

        /// Bytes per element.
        pub fn size(kind: Kind) usize {
            return elementSize(kind.napi());
        }

        fn napi(kind: Kind) c.napi_typedarray_type {
            return switch (kind) {
                .Int8Array => .int8_array,
                .Uint8Array => .uint8_array,
                .Uint8ClampedArray => .uint8_clamped_array,
                .Int16Array => .int16_array,
                .Uint16Array => .uint16_array,
                .Int32Array => .int32_array,
                .Uint32Array => .uint32_array,
                .Float16Array => .float16_array,
                .Float32Array => .float32_array,
                .Float64Array => .float64_array,
                .BigInt64Array => .bigint64_array,
                .BigUint64Array => .biguint64_array,
            };
        }

        fn fromNapi(kind: c.napi_typedarray_type) ?Kind {
            return switch (kind) {
                .int8_array => .Int8Array,
                .uint8_array => .Uint8Array,
                .uint8_clamped_array => .Uint8ClampedArray,
                .int16_array => .Int16Array,
                .uint16_array => .Uint16Array,
                .int32_array => .Int32Array,
                .uint32_array => .Uint32Array,
                .float16_array => .Float16Array,
                .float32_array => .Float32Array,
                .float64_array => .Float64Array,
                .bigint64_array => .BigInt64Array,
                .biguint64_array => .BigUint64Array,
                _ => null,
            };
        }

        /// Whether the elements are `T`s (`u8`: `Uint8Array` and
        /// `Uint8ClampedArray`; `f16`: `Float16Array`).
        pub fn holds(kind: Kind, comptime T: type) bool {
            return switch (T) {
                i8 => kind == .Int8Array,
                u8 => kind == .Uint8Array or kind == .Uint8ClampedArray,
                i16 => kind == .Int16Array,
                u16 => kind == .Uint16Array,
                f16 => kind == .Float16Array,
                i32 => kind == .Int32Array,
                u32 => kind == .Uint32Array,
                f32 => kind == .Float32Array,
                f64 => kind == .Float64Array,
                i64 => kind == .BigInt64Array,
                u64 => kind == .BigUint64Array,
                else => @compileError("napi: no typed array with element type '" ++ @typeName(T) ++ "'"),
            };
        }
    };

    pub const napi_ts = .{ .literal = "Int8Array | Uint8Array | Uint8ClampedArray | Int16Array | Uint16Array | Int32Array | Uint32Array | Float32Array | Float64Array | BigInt64Array | BigUint64Array" };

    /// Converting from JS never allocates (see `napi.Function.call`).
    pub const napi_no_arena = true;

    /// Whether `raw` is a typed array (a `DataView` is not).
    pub fn is(env: Env, raw: c.napi_value) Error!bool {
        var result = false;
        try env.check(c.napi_is_typedarray(env.raw, raw, &result));
        return result;
    }

    pub fn fromNapi(env: Env, raw: c.napi_value, _: Allocator) Error!TypedArrayAny {
        if (!try is(env, raw)) return env.throw(.type_error, "expected a typed array", .{});
        var actual: c.napi_typedarray_type = undefined;
        var len: usize = 0;
        var ptr: ?*anyopaque = null;
        try env.check(c.napi_get_typedarray_info(env.raw, raw, &actual, &len, &ptr, null, null));
        const kind = Kind.fromNapi(actual) orelse return env.throw(.type_error, "unsupported typed array", .{});
        return .{ .kind = kind, .bytes = bytes(ptr, len * kind.size()), .len = len, .raw = raw };
    }

    /// The elements as `[]T`, if they are `T`s (see `Kind.holds`).
    pub fn slice(self: TypedArrayAny, comptime T: type) ?[]T {
        if (!self.kind.holds(T)) return null;
        if (self.len == 0) return &.{};
        return @as([*]T, @ptrCast(@alignCast(self.bytes.ptr)))[0..self.len];
    }

    /// WebAssembly: what the call wrote into `bytes` reaches JS.
    pub fn napiWriteBack(self: TypedArrayAny, env: Env, raw: c.napi_value) void {
        syncBack(env, raw, self.bytes.len);
    }

    pub fn toNapi(self: TypedArrayAny, env: Env) Error!c.napi_value {
        if (self.raw) |raw| return raw;
        var buffer: c.napi_value = null;
        var ptr: ?*anyopaque = null;
        try env.check(c.napi_create_arraybuffer(env.raw, self.bytes.len, &ptr, &buffer));
        try fill(env, buffer, ptr, self.bytes);
        var result: c.napi_value = null;
        try env.check(c.napi_create_typedarray(env.raw, self.kind.napi(), self.len, buffer, 0, &result));
        return result;
    }
};
