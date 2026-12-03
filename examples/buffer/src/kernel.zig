//! A kernel built once per CPU level (`addon.addCpuVariant` in build.zig,
//! 1.23): each build exports `dot_<level>`, and lib.zig picks the one the
//! CPU it runs on can execute. `std.simd.suggestVectorLength` follows the
//! level: 4 lanes of f32 with x86_64's baseline SSE2, 8 with AVX2.

const std = @import("std");
const variant = @import("cpu_variant");

fn dot(a: [*]const f32, b: [*]const f32, len: usize) callconv(.c) f64 {
    const lanes = comptime std.simd.suggestVectorLength(f32) orelse 4;
    const V = @Vector(lanes, f32);
    // Four accumulators hide the latency of the additions.
    var acc: [4]V = @splat(@splat(0));
    var i: usize = 0;
    while (i + 4 * lanes <= len) : (i += 4 * lanes) {
        inline for (0..4) |k| {
            const x: V = a[i + k * lanes ..][0..lanes].*;
            const y: V = b[i + k * lanes ..][0..lanes].*;
            acc[k] += x * y;
        }
    }
    while (i + lanes <= len) : (i += lanes) {
        const x: V = a[i..][0..lanes].*;
        const y: V = b[i..][0..lanes].*;
        acc[0] += x * y;
    }
    var total: f64 = @reduce(.Add, (acc[0] + acc[1]) + (acc[2] + acc[3]));
    while (i < len) : (i += 1) total += a[i] * b[i];
    return total;
}

comptime {
    @export(&dot, .{ .name = "dot_" ++ variant.name, .visibility = .hidden });
}
