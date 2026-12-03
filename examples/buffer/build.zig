const std = @import("std");
const napi = @import("napi");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const addon = napi.addAddon(b, .{
        .name = "buffer",
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = b.standardOptimizeOption(.{}),
        .napi = b.dependency("napi", .{}),
    });
    // Runtime CPU dispatch (1.23, experimental): src/kernel.zig built for
    // the architecture's baseline CPU (SSE2 on x86_64, even with
    // -Dcpu=native) and, on x86_64, for x86_64_v3 (AVX2, FMA); src/lib.zig
    // picks one when called.
    const t = target.result;
    _ = addon.addCpuVariant(b, .{ .name = "baseline", .root_source_file = b.path("src/kernel.zig"), .cpu = std.Target.Cpu.Model.baseline(t.cpu.arch, t.os) });
    if (t.cpu.arch == .x86_64)
        _ = addon.addCpuVariant(b, .{ .name = "x86_64_v3", .root_source_file = b.path("src/kernel.zig"), .cpu = &std.Target.x86.cpu.x86_64_v3 });
    // zig-out/buffer.node + zig-out/index.d.ts
    addon.install(b);
}
