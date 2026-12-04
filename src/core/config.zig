//! Build-time and root-overridable configuration.

const std = @import("std");
const root = @import("root");
const build_options = @import("napi_build_options");

/// True when the `napi` module is compiled into the host-side `.d.ts`
/// generator, or into the object file that carries an addon's type model
/// (whose root, `typegen/embed.zig`, says so - from 1.23 that object
/// compiles the addon's own module, with its imports, include paths and C
/// macros): nothing is exported and no `napi_*` symbol is referenced.
pub const typegen: bool = build_options.typegen or @hasDecl(root, "napi_zig_typegen_model");

/// True when Node-API functions are looked up in the host process at load
/// time instead of being imported by name (see `sys/sys.zig`).
pub const dynamic_host: bool = build_options.dynamic_host;

/// Testing aid for dynamic host binding: skip the well-known modules and
/// find Node-API by scanning the loaded modules (Windows).
pub const dynamic_host_scan: bool = build_options.dynamic_host_scan;

/// Mixed into the type tags of `napi.External`, iterators and streams so
/// that another napi-zig addon's handles are refused (1.13): a hash of the
/// addon's name (`addAddon`'s `.name`).
pub const image_id: u64 = if (@hasDecl(build_options, "image_id")) build_options.image_id else 0;

/// A type tag of this addon image: `lower` names the kind of handle,
/// `name` the Zig type behind it.
pub fn typeTag(comptime lower: u64, comptime name: []const u8) @import("napi-sys").napi_type_tag {
    return .{ .lower = lower, .upper = std.hash.Wyhash.hash(image_id, name) };
}

/// The Node-API version reported to Node.js.
pub const napi_version: i32 = build_options.napi_version;

/// The allocator napi-zig uses for its own bookkeeping, for per-call arenas
/// and for class instances. Override it by declaring in the addon root file:
///
///     pub const napi_allocator: std.mem.Allocator = my_allocator;
pub const allocator: std.mem.Allocator = if (@hasDecl(root, "napi_allocator"))
    root.napi_allocator
else if (is_wasm)
    (if (wasm_threads) @import("wasm_heap.zig").allocator else std.heap.wasm_allocator)
else
    std.heap.smp_allocator;

const builtin = @import("builtin");

pub const is_wasm = builtin.cpu.arch.isWasm();

/// True for a WebAssembly build with threads (the `atomics` CPU feature):
/// `std.Thread` works there, and so do `Async` and `ThreadsafeFunction`.
pub const wasm_threads = is_wasm and !builtin.single_threaded;

/// Threaded WebAssembly: how many threads run `Async` tasks at most.
/// Override it by declaring in the addon root file:
///
///     pub const napi_wasm_pool_size: usize = 8;
pub const wasm_pool_size: usize = if (@hasDecl(root, "napi_wasm_pool_size")) root.napi_wasm_pool_size else 4;

/// Whether a rejected `napi.Async` promise whose error has no stack frames
/// of its own gets those of the call that started the task (1.10). Off by
/// default, since the capture costs a few microseconds per task; turn it on
/// in the addon root file:
///
///     pub const napi_async_stack_traces = true;
pub const async_stack_traces: bool = if (@hasDecl(root, "napi_async_stack_traces")) root.napi_async_stack_traces else false;
