//! Binary data: `Buffer`, `ArrayBuffer`, typed arrays, zero-copy results.

const std = @import("std");
const napi = @import("napi");
const builtin = @import("builtin");

// --- binary data ---------------------------------------------------------------

pub fn xorBuffer(alloc: std.mem.Allocator, input: napi.Buffer, key: u8) !napi.Buffer {
    const out = try alloc.dupe(u8, input.data);
    for (out) |*byte| byte.* ^= key;
    return .{ .data = out };
}

/// Mutates the caller's buffer in place (zero-copy view).
pub fn fillBuffer(target: napi.Buffer, value: u8) void {
    @memset(target.data, value);
}

/// Negates a typed array in place.
pub fn negateInPlace(values: napi.TypedArray(f64)) void {
    for (values.data) |*v| v.* = -v.*;
}

/// Fills an `ArrayBuffer` in place, or only the first `count` bytes.
pub fn fillArrayBuffer(buffer: napi.ArrayBuffer, value: u8, count: ?u32) void {
    const n = @min(buffer.data.len, count orelse buffer.data.len);
    @memset(buffer.data[0..n], value);
}

pub fn sumFloat64(values: napi.TypedArray(f64)) f64 {
    var total: f64 = 0;
    for (values.data) |v| total += v;
    return total;
}

pub fn range(alloc: std.mem.Allocator, n: u32) !napi.TypedArray(u32) {
    const data = try alloc.alloc(u32, n);
    for (data, 0..) |*slot, i| slot.* = @intCast(i);
    return .{ .data = data };
}

/// Sums the bytes of a buffer with explicit SIMD.
///
/// Zig does not auto-vectorize scalar loops the way C compilers do, so a
/// hot loop over a large buffer is worth writing with `@Vector`: this one
/// is several times faster than `for (data) |b| total += b`.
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

pub fn arrayBufferLength(buffer: napi.ArrayBuffer) usize {
    return buffer.data.len;
}

/// Hands the allocation to JS without copying; it is freed when the Buffer
/// is garbage collected.
pub fn zeroCopyBuffer(len: u32, fill: u8) !napi.OwnedBuffer {
    const data = try napi.allocator.alloc(u8, len);
    @memset(data, fill);
    return .{ .data = data, .allocator = napi.allocator };
}

/// Any typed array (1.23): its class, length and byte length.
pub fn describeTypedArray(alloc: std.mem.Allocator, array: napi.TypedArrayAny) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s} {d} {d}", .{ @tagName(array.kind), array.len, array.bytes.len });
}

/// Doubles the elements of a `Float32Array` or `Int32Array` in place.
pub fn doubleInPlace(array: napi.TypedArrayAny) !void {
    if (array.slice(f32)) |floats| {
        for (floats) |*v| v.* *= 2;
    } else if (array.slice(i32)) |ints| {
        for (ints) |*v| v.* *%= 2;
    } else return error.UnsupportedArray;
}

/// napi-rs's `Either<String, Uint8Array>`: the byte length of a string's
/// UTF-8 or of a `Uint8Array` (a `Buffer` too), without raw Node-API calls.
pub fn byteLengthOf(alloc: std.mem.Allocator, input: napi.Typed(napi.Value, "string | Uint8Array")) !usize {
    const value = input.value;
    if (try value.typeOf() == .string) return (try value.as([]const u8, alloc)).len;
    const array = try value.as(napi.TypedArrayAny, alloc);
    const data = array.slice(u8) orelse return value.env.throw(.type_error, "expected a string or a Uint8Array, got a {s}", .{@tagName(array.kind)});
    return data.len;
}

// --- runtime CPU dispatch (1.23) -------------------------------------------------

/// The builds of src/kernel.zig linked in (build.zig: `addCpuVariant`).
pub const CpuLevel = enum(u8) {
    /// The architecture's baseline CPU: SSE2 on x86_64, NEON on aarch64, ...
    baseline,
    /// AVX2 and FMA (x86_64 only).
    x86_64_v3,
};

const KernelFn = fn (a: [*]const f32, b: [*]const f32, len: usize) callconv(.c) f64;
extern fn dot_baseline(a: [*]const f32, b: [*]const f32, len: usize) f64;
const has_v3_build = builtin.cpu.arch == .x86_64;
const dot_x86_64_v3 = if (has_v3_build) struct {
    extern fn dot_x86_64_v3(a: [*]const f32, b: [*]const f32, len: usize) f64;
}.dot_x86_64_v3 else dot_baseline;

fn kernel(level: CpuLevel) *const KernelFn {
    return switch (level) {
        .baseline => dot_baseline,
        .x86_64_v3 => dot_x86_64_v3,
    };
}

/// Whether the CPU the process runs on can run `level`'s build.
fn runs(level: CpuLevel) bool {
    return switch (level) {
        .baseline => true,
        .x86_64_v3 => if (comptime has_v3_build) v3.get() else false,
    };
}

/// `hasX86_64V3()`, asked once: `cpuid` is slow in a virtual machine.
var v3: struct {
    known: std.atomic.Value(u8) = .init(0), // 0: not asked yet, 1: no, 2: yes

    fn get(self: *@This()) bool {
        var known = self.known.load(.monotonic);
        if (known == 0) {
            known = if (hasX86_64V3()) 2 else 1;
            self.known.store(known, .monotonic);
        }
        return known == 2;
    }
} = .{};

/// x86-64-v3 as `cpuid` reports it: AVX, AVX2, BMI1, BMI2, F16C, FMA,
/// LZCNT, MOVBE, and an OS that saves the AVX registers (XCR0).
fn hasX86_64V3() bool {
    const max = cpuid(0, 0)[0];
    if (max < 7) return false;
    const leaf1 = cpuid(1, 0);
    const ecx1 = leaf1[2];
    const fma = 1 << 12;
    const movbe = 1 << 22;
    const osxsave = 1 << 27;
    const avx = 1 << 28;
    const f16c = 1 << 29;
    const need1: u32 = fma | movbe | osxsave | avx | f16c;
    if (ecx1 & need1 != need1) return false;
    // XMM and YMM state enabled by the OS.
    if (xgetbv0() & 0b110 != 0b110) return false;
    const ebx7 = cpuid(7, 0)[1];
    const bmi1 = 1 << 3;
    const avx2 = 1 << 5;
    const bmi2 = 1 << 8;
    const need7: u32 = bmi1 | avx2 | bmi2;
    if (ebx7 & need7 != need7) return false;
    if (cpuid(0x80000000, 0)[0] < 0x80000001) return false;
    const lzcnt = 1 << 5;
    return cpuid(0x80000001, 0)[2] & lzcnt != 0;
}

/// eax, ebx, ecx, edx of `cpuid`.
fn cpuid(leaf: u32, subleaf: u32) [4]u32 {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (subleaf),
    );
    return .{ eax, ebx, ecx, edx };
}

fn xgetbv0() u32 {
    return asm volatile ("xgetbv"
        : [_] "={eax}" (-> u32),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
}

var picked = std.atomic.Value(?*const KernelFn).init(null);
var picked_level = std.atomic.Value(CpuLevel).init(.baseline);

/// The fastest build this CPU runs, found once (a race finds the same).
fn pick() *const KernelFn {
    if (picked.load(.acquire)) |f| return f;
    const level: CpuLevel = if (runs(.x86_64_v3)) .x86_64_v3 else .baseline;
    picked_level.store(level, .monotonic);
    picked.store(kernel(level), .release);
    return kernel(level);
}

fn checkLengths(a: napi.TypedArray(f32), b: napi.TypedArray(f32)) !void {
    if (a.data.len != b.data.len) return error.LengthMismatch;
}

/// The dot product of two `Float32Array`s, with the build of the kernel
/// that suits this CPU.
pub fn dot(a: napi.TypedArray(f32), b: napi.TypedArray(f32)) !f64 {
    try checkLengths(a, b);
    return pick()(a.data.ptr, b.data.ptr, a.data.len);
}

/// The same with the build of `level`; `error.Unsupported` if this CPU
/// cannot run it.
pub fn dotWith(level: CpuLevel, a: napi.TypedArray(f32), b: napi.TypedArray(f32)) !f64 {
    try checkLengths(a, b);
    if (!runs(level)) return error.Unsupported;
    return kernel(level)(a.data.ptr, b.data.ptr, a.data.len);
}

/// The build `dot` uses.
pub fn cpuLevel() CpuLevel {
    _ = pick();
    return picked_level.load(.monotonic);
}

/// The builds this CPU runs.
pub fn cpuLevels(alloc: std.mem.Allocator) ![]const CpuLevel {
    var out: std.ArrayList(CpuLevel) = .empty;
    for (std.enums.values(CpuLevel)) |level| {
        if (runs(level)) try out.append(alloc, level);
    }
    return out.items;
}

comptime {
    napi.module(@This());
}
