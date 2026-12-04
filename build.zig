//! napi-zig build script.
//!
//! As a dependency, this file is the public build API: import it from your
//! `build.zig` and call `addAddon` to build a `.node` file plus its
//! TypeScript declarations.
//!
//!     const napi = @import("napi");
//!
//!     pub fn build(b: *std.Build) void {
//!         const addon = napi.addAddon(b, .{
//!             .name = "my-addon",
//!             .root_source_file = b.path("src/lib.zig"),
//!             .target = b.standardTargetOptions(.{}),
//!             .optimize = b.standardOptimizeOption(.{}),
//!             .napi = b.dependency("napi", .{}),
//!         });
//!         addon.install(b);
//!     }
//!
//! The implementation lives in `build/`: `addon.zig` is the public API,
//! `dev.zig` the steps used to develop napi-zig itself.

const std = @import("std");
const addon = @import("build/addon.zig");

pub const addAddon = addon.addAddon;
pub const Addon = addon.Addon;
pub const AddonOptions = addon.AddonOptions;
pub const CpuVariantOptions = addon.CpuVariantOptions;
pub const HostBinding = addon.HostBinding;
pub const HostLookup = addon.HostLookup;
pub const default_napi_version = addon.default_napi_version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Modules for consumers that wire things up without `addAddon`:
    //   - `napi`: the framework;
    //   - `napi-sys`: only the raw Node-API declarations.
    const build_options = b.addOptions();
    build_options.addOption(bool, "typegen", false);
    build_options.addOption(i32, "napi_version", default_napi_version);
    build_options.addOption(bool, "dynamic_host", false);
    build_options.addOption(bool, "dynamic_host_scan", false);
    build_options.addOption(bool, "delay_load", false);
    build_options.addOption(u64, "image_id", addon.imageId(""));
    const sys_module = b.addModule("napi-sys", .{
        .root_source_file = b.path("src/sys/sys.zig"),
        .target = target,
        .optimize = optimize,
    });
    const options_module = build_options.createModule();
    sys_module.addImport("napi_build_options", options_module);
    const napi_module = b.addModule("napi", .{
        .root_source_file = b.path("src/napi.zig"),
        .target = target,
        .optimize = optimize,
    });
    napi_module.addImport("napi_build_options", options_module);
    napi_module.addImport("napi-sys", sys_module);

    // Everything else is for developing napi-zig itself. A fetched package
    // ships without examples, tests and benchmarks (see `.paths` in
    // build.zig.zon), so stop here when used as a dependency.
    if (b.pkg_hash.len != 0) return;
    @import("build/dev.zig").addSteps(b, target, optimize, napi_module);
}
