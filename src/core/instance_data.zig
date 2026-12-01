//! `InstanceData(T)`: a value of the addon's own per env - one for the
//! main thread, one for each worker - made on first use and released with
//! the env. (1.14; stable from 1.16)
//!
//!     const Stats = struct {
//!         calls: u32 = 0,
//!         log: std.ArrayList(u8) = .empty,
//!
//!         pub fn deinit(self: *Stats) void {   // at env teardown
//!             self.log.deinit(napi.allocator);
//!         }
//!     };
//!
//!     pub fn hit(env: napi.Env) !u32 {
//!         const stats = try napi.InstanceData(Stats).getOrInit(env);
//!         stats.calls += 1;
//!         return stats.calls;
//!     }
//!
//! napi-zig keeps its own per-env state with `napi_set_instance_data`, so
//! an addon must not call that function (or `napi.c.napi_set_instance_data`)
//! itself: it would replace napi-zig's state, and classes, `Captured`
//! values, wakers and more would then break. A safe build panics with an
//! explanation when napi-zig finds a pointer it did not store there. Each
//! `T` has its own slot, so libraries built on napi-zig can keep theirs
//! side by side.
//!
//! `T`'s `deinit(self: *T)` (or `deinit(self: *T, env: napi.Env)`), if it
//! has one, runs once at env teardown on the JS thread, newest value
//! first, after napi-zig has stopped other threads' late calls into the env
//! (`napi.Captured`, thread-safe functions, wakers) and before it frees its
//! own state - so a `deinit` may still delete references or release
//! handles. JS cannot run any more by then.

const std = @import("std");
const config = @import("config.zig");
const env_mod = @import("env.zig");
const Env = env_mod.Env;
const Error = env_mod.Error;

pub fn InstanceData(comptime T: type) type {
    return struct {
        /// Its address names `T` among the env's values.
        var id_byte: u8 = 0;

        const has_deinit = switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "deinit"),
            else => false,
        };
        const has_init = switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "init"),
            else => false,
        };

        fn id() *const anyopaque {
            return &id_byte;
        }

        /// The env's value, or null if it has none. JS thread.
        pub fn get(env: Env) ?*T {
            const data = env.existingInstanceData() orelse return null;
            const slot = data.findUserSlot(id()) orelse return null;
            return @ptrCast(@alignCast(slot.value));
        }

        /// Sets the env's value, replacing (and `deinit`-ing) the one it
        /// had, if any; returns where it lives: the same place for the
        /// life of the env. JS thread.
        pub fn set(env: Env, value: T) Error!*T {
            if (get(env)) |existing| {
                deinitValue(existing, env);
                existing.* = value;
                return existing;
            }
            const slot = try newSlot(env);
            slot.* = value;
            return slot;
        }

        /// The env's value, made on first use: by `T.init(env)` or
        /// `T.init()` if `T` declares an `init` (which may fail), else as
        /// `T{}` (every field has a default). JS thread.
        pub fn getOrInit(env: Env) !*T {
            if (get(env)) |existing| return existing;
            const value: T = if (has_init) blk: {
                const params = @typeInfo(@TypeOf(T.init)).@"fn".param_types;
                const result = if (params.len == 1) T.init(env) else T.init();
                break :blk if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
            } else if (@typeInfo(T) == .@"struct")
                .{}
            else
                @compileError("napi.InstanceData(" ++ @typeName(T) ++ ").getOrInit: give the type an 'init' (or default values for every field), or use set()");
            // (`init` may have set it.)
            if (get(env)) |existing| {
                deinitValue(existing, env);
                existing.* = value;
                return existing;
            }
            const slot = newSlot(env) catch |err| {
                var doomed = value;
                deinitValue(&doomed, env);
                return err;
            };
            slot.* = value;
            return slot;
        }

        /// Removes the env's value and hands it over, without `deinit`
        /// (null if it had none). JS thread.
        pub fn take(env: Env) ?T {
            const data = env.existingInstanceData() orelse return null;
            for (data.user_slots.items, 0..) |slot, i| if (slot.id == id()) {
                _ = data.user_slots.orderedRemove(i);
                const ptr: *T = @ptrCast(@alignCast(slot.value));
                const value = ptr.*;
                config.allocator.destroy(ptr);
                return value;
            };
            return null;
        }

        /// Room for the value in a new slot (undefined until set).
        fn newSlot(env: Env) Error!*T {
            const data = try env.instanceData();
            if (data.finalizing) return env.throw(.@"error", "napi.InstanceData: the env is being torn down", .{});
            try data.user_slots.ensureUnusedCapacity(config.allocator, 1);
            const ptr = try config.allocator.create(T);
            data.user_slots.appendAssumeCapacity(.{ .id = id(), .value = ptr, .destroy = destroy });
            return ptr;
        }

        fn deinitValue(value: *T, env: Env) void {
            if (has_deinit) {
                if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2) value.deinit(env) else value.deinit();
            }
        }

        fn destroy(raw: *anyopaque, env: Env) void {
            const ptr: *T = @ptrCast(@alignCast(raw));
            deinitValue(ptr, env);
            config.allocator.destroy(ptr);
        }
    };
}
