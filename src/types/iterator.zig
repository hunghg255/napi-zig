//! `Iterator(Iter)`: expose a Zig iterator as a JS iterable.
//!
//!     const Countdown = struct {
//!         left: u32,
//!         pub fn next(self: *Countdown) ?u32 {
//!             if (self.left == 0) return null;
//!             self.left -= 1;
//!             return self.left;
//!         }
//!     };
//!
//!     pub fn countdown(from: u32) napi.Iterator(Countdown) {
//!         return .{ .state = .{ .left = from } };
//!     }
//!
//! JS gets an `IterableIterator`: `for (const n of addon.countdown(3))`,
//! spread, `Array.from`, and manual `.next()` all work. Items are pulled
//! lazily, one `next` call at a time.
//!
//! `next` may return `?Item` or `!?Item` and may take a `std.mem.Allocator`
//! (a per-item arena) after `self`. An optional `deinit(self: *Iter)` runs
//! when the JS iterator is garbage collected.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;

pub fn Iterator(comptime Iter: type) type {
    const next_info = @typeInfo(@TypeOf(Iter.next)).@"fn";
    const wants_allocator = next_info.param_types.len == 2 and next_info.param_types[1] == Allocator;
    if (next_info.param_types.len == 0 or next_info.param_types[0] != *Iter or (next_info.param_types.len > 1 and !wants_allocator)) {
        @compileError("napi.Iterator: " ++ @typeName(Iter) ++ ".next must be fn (*Self) ?Item or fn (*Self, Allocator) ?Item");
    }
    const Returned = switch (@typeInfo(next_info.return_type.?)) {
        .error_union => |eu| eu.payload,
        else => next_info.return_type.?,
    };
    const ItemType = switch (@typeInfo(Returned)) {
        .optional => |o| o.child,
        else => @compileError("napi.Iterator: " ++ @typeName(Iter) ++ ".next must return an optional (null ends the iteration)"),
    };

    return struct {
        state: Iter,

        const Self = @This();
        pub const Item = ItemType;
        pub const napi_ts = .{ .iterator = ItemType };

        const Box = struct {
            state: Iter,
            done: bool = false,
            /// Whether `Iter.deinit` ran: when the object is collected,
            /// even if its `next` function lives on.
            released: bool = false,
            /// The object and its `next` function each hold the box
            /// (1.17): `next` gets it as its data, so the data must not
            /// dangle while the function can still be called.
            holds: u8 = 0,
        };

        const type_tag: c.napi_type_tag = config.typeTag(0x6e6170692d697465, @typeName(Iter)); // "napi-ite"

        /// What JS calls the function. emnapi (WebAssembly) only accepts
        /// identifiers as function names, so it stays anonymous there.
        const self_fn_name: [:0]const u8 = if (@import("builtin").cpu.arch.isWasm()) "" else "[Symbol.iterator]";

        /// Runs `Iter.deinit` for a value that never reached JS (an aborted
        /// `Async` result, 1.13).
        pub fn napiAbandon(self: Self, _: Env) void {
            if (@hasDecl(Iter, "deinit")) {
                var state = self.state;
                state.deinit();
            }
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            const box = config.allocator.create(Box) catch |err| {
                self.napiAbandon(env);
                return err;
            };
            box.* = .{ .state = self.state };
            errdefer if (box.holds == 0) destroy(box) else releaseState(box);

            const object = try env.createObject();
            var next_fn: c.napi_value = null;
            var self_fn: c.napi_value = null;
            try env.check(c.napi_create_function(env.raw, "next", 4, &next, box, &next_fn));
            try env.check(c.napi_add_finalizer(env.raw, next_fn, box, &finalizeFunction, null, null));
            box.holds = 1;
            try env.check(c.napi_create_function(env.raw, self_fn_name.ptr, self_fn_name.len, &returnThis, null, &self_fn));
            try env.check(c.napi_set_named_property(env.raw, object, "next", next_fn));

            var symbol_ctor: c.napi_value = null;
            var iterator_symbol: c.napi_value = null;
            try env.check(c.napi_get_named_property(env.raw, try env.getGlobal(), "Symbol", &symbol_ctor));
            try env.check(c.napi_get_named_property(env.raw, symbol_ctor, "iterator", &iterator_symbol));
            try env.check(c.napi_set_property(env.raw, object, iterator_symbol, self_fn));

            try env.check(c.napi_type_tag_object(env.raw, object, &type_tag));
            try env.check(c.napi_wrap(env.raw, object, box, &finalizeObject, null, null));
            box.holds = 2;
            return object;
        }

        fn destroy(box: *Box) void {
            if (@hasDecl(Iter, "deinit") and !box.released) box.state.deinit();
            config.allocator.destroy(box);
        }

        /// The iteration is over for good: no receiver can reach the
        /// state any more.
        fn releaseState(box: *Box) void {
            if (@hasDecl(Iter, "deinit") and !box.released) box.state.deinit();
            box.released = true;
        }

        fn release(box: *Box) void {
            box.holds -= 1;
            if (box.holds == 0) destroy(box);
        }

        fn finalizeObject(_: c.napi_env, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const box: *Box = @ptrCast(@alignCast(raw.?));
            releaseState(box);
            release(box);
        }

        fn finalizeFunction(_: c.napi_env, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            release(@ptrCast(@alignCast(raw.?)));
        }

        fn returnThis(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
            var this: c.napi_value = null;
            _ = c.napi_get_cb_info(raw_env, info, null, null, &this, null);
            return this;
        }

        fn next(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
            const env: Env = .{ .raw = raw_env };
            return step(env, info) catch |err| {
                env.throwZigError(err);
                return null;
            };
        }

        /// The box of the iterator `next` was called on. The state hangs
        /// off `this`, so a detached `next` cannot outlive it.
        fn receiver(env: Env, this: c.napi_value, own: ?*anyopaque) Error!*Box {
            // Called on its own object, the usual case: the object wraps
            // the box this function was created for, which only that
            // object can (1.17; the type tag is a property lookup of its
            // own, which made each step about 20% slower than a generator
            // class's).
            var raw: ?*anyopaque = null;
            if (c.napi_unwrap(env.raw, this, &raw) == .ok and raw != null and raw == own) return @ptrCast(@alignCast(raw.?));
            // Another iterator's `next` (`a.next.call(b)`), or not an
            // iterator: the type tag decides.
            var tagged = false;
            if (try env.typeOf(this) == .object) try env.check(c.napi_check_object_type_tag(env.raw, this, &type_tag, &tagged));
            if (!tagged) return env.throw(.type_error, "next() called on an incompatible receiver", .{});
            try env.check(c.napi_unwrap(env.raw, this, &raw));
            return @ptrCast(@alignCast(raw.?));
        }

        fn step(env: Env, info: c.napi_callback_info) anyerror!c.napi_value {
            var this: c.napi_value = null;
            var own: ?*anyopaque = null;
            try env.check(c.napi_get_cb_info(env.raw, info, null, null, &this, &own));
            const box = try receiver(env, this, own);

            var value: ?c.napi_value = null;
            if (!box.done) {
                var arena: if (wants_allocator) std.heap.ArenaAllocator else void = if (wants_allocator) .init(config.allocator) else {};
                defer if (wants_allocator) arena.deinit();
                const produced = if (wants_allocator) box.state.next(arena.allocator()) else box.state.next();
                const maybe_item: ?ItemType = if (@typeInfo(@TypeOf(produced)) == .error_union) produced catch |err| {
                    box.done = true;
                    return err;
                } else produced;
                if (maybe_item) |item| value = try convert.toJs(env, item) else box.done = true;
            }
            const result = try env.createObject();
            var done: c.napi_value = null;
            try env.check(c.napi_get_boolean(env.raw, box.done, &done));
            try env.check(c.napi_set_named_property(env.raw, result, "value", value orelse try env.getUndefined()));
            try env.check(c.napi_set_named_property(env.raw, result, "done", done));
            return result;
        }
    };
}
