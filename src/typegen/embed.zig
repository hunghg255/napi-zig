//! Root of the object file that carries an addon's type model.
//!
//! `addAddon` compiles this file **for the addon's target** with the
//! addon's root imported as `addon` and `napi` in typegen mode. Only this
//! one constant is emitted: the JSON model between two markers, which the
//! host tool (`main.zig`) reads straight out of the object file. Nothing is
//! linked or run, and no function body of the addon is even analyzed - only
//! the signatures of its pub declarations.
//!
//! The addon's module is the very module the addon is built from (1.23), so
//! everything added to it - imports (a `b.addTranslateC` module), include
//! paths, C macros, linked libraries - is there too; this declaration puts
//! its `napi` into typegen mode (`config.typegen`).

/// Read by `napi.config.typegen`.
pub const napi_zig_typegen_model = true;

const builtin = @import("builtin");

/// Threaded WebAssembly: the standard library has no page allocator there,
/// and only the root file can supply one (as src/wasm_threads_root.zig
/// does for the addon itself).
pub const os = if (builtin.cpu.arch.isWasm() and !builtin.single_threaded) struct {
    pub const heap = struct {
        pub const page_allocator = @import("napi").wasm_heap.allocator;
    };
} else struct {};

const typegen = @import("napi").typegen;
const addon = @import("addon");

const payload = typegen.marker_begin ++ typegen.encode(addon) ++ typegen.marker_end;

export const napi_zig_typegen: [payload.len]u8 = payload[0..payload.len].*;
