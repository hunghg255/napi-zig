//! `AsyncIterator(Iter)`: a Zig iterator whose `next` runs on the thread
//! pool, consumed from JS with `for await`.
//!
//!     const Lines = struct {
//!         file: File,
//!         pub fn next(self: *Lines, alloc: std.mem.Allocator) !?[]const u8 { ...blocking read... }
//!         pub fn deinit(self: *Lines) void { self.file.close(); }
//!     };
//!
//!     pub fn lines(path: []const u8) !napi.AsyncIterator(Lines) {
//!         return .{ .state = .{ .file = try open(path) } };
//!     }
//!
//!     for await (const line of addon.lines('big.log')) { ... }
//!
//! Each `next()` call returns a promise and runs `Iter.next` off the JS
//! thread, so `next` may block or compute for as long as it likes. Steps
//! never overlap: the iterator state is never used by two threads at once
//! (concurrent `next()` calls queue up). `next` has the same shapes as for
//! `napi.Iterator` (`?Item` or `!?Item`, optional allocator - here an arena
//! that lives until the item has been converted). Leaving a `for await`
//! loop early calls `return()`, which ends the iteration.
//!
//! ## When `deinit` runs
//!
//! On the JS thread, once the iteration is over - `return()`, the end
//! (`next` returned null), an error, or a `throw()` that ends it - and no
//! step is in flight: right away, or when the step in flight finishes
//! (from 1.15; before, only once the JS object was collected, which a
//! conservative collector such as Bun's may put off indefinitely). Items
//! already read ahead are still handed out after the end; `return()`
//! drops them. Later `next()` / `return()` calls answer `{ done: true }`
//! without touching the value. An iterator dropped before its end runs
//! `deinit` once it is collected (and no step is in flight).
//!
//! ## Read-ahead and backpressure
//!
//!     return .{ .state = ..., .read_ahead = 16 };
//!
//! By default a step runs only when the consumer asks for an item. With
//! `read_ahead = n` the producer keeps going on the pool while the consumer
//! is busy, until `n` items are waiting (a bounded buffer of converted
//! values); then it pauses - no thread is held - and resumes as soon as the
//! consumer takes one. An error is delivered in order, after the items
//! produced before it. A result that cannot be kept (out of memory, or the
//! env going away) ends the iteration there: the `next()` after the items
//! kept before it rejects with the error (1.19).
//!
//! ## Which thread runs a step
//!
//! A step runs on the libuv thread pool (Node.js' and Deno's; Bun's own
//! pool under Bun). From 1.18 a pool thread that has just run a step may
//! wait there for the next one, for up to 50 us: when the consumer asks
//! for items as fast as they come (a `for await` loop, a read-ahead
//! buffer), the steps then skip the trip through the pool's queue and the
//! results reach the JS thread before it goes back to sleep - up to about
//! 8x the items per second under Node.js, 2.5x under Bun. The wait is
//! bounded (at most two pool threads wait at a time, a thread goes back to
//! the pool after 128 steps, and a slow consumer turns it off), so other
//! work on the pool keeps its turn. Natively only; on WebAssembly every
//! step is queued.
//!
//! The JS object is an `AsyncIterableIterator`, so it also feeds anything
//! that accepts one: `stream.Readable.from(it)`, `ReadableStream.from(it)`.
//!
//! ## Waiting without a thread (`napi.Poll`)
//!
//!     pub fn next(self: *Iter, [allocator,] waker: napi.Waker) !napi.Poll(?Item)
//!
//! A producer that waits for something - a message, a timer, a socket -
//! can return `.pending` after arranging for `waker.wake()` to be called,
//! from any thread, once it may have an item; the step then gives its pool
//! thread back and runs again when woken (a wake that comes while it is
//! still running is not lost). So any number of iterators can wait at
//! once, whatever the size of the pool. A parked step that a `next()`
//! waits for keeps the process alive, like a pending socket read;
//! `return()` ends it without running it again, and so does collecting
//! the iterator when no `next()` waits (a read-ahead step). The waker is
//! the same for every step and stays valid until `deinit` returns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const Value = @import("../core/value.zig").Value;
const step = @import("step.zig");
const waker = @import("waker.zig");
const Waker = waker.Waker;

pub fn AsyncIterator(comptime Iter: type) type {
    const E = Engine(Iter, .owned, "napi.AsyncIterator: " ++ @typeName(Iter));

    return struct {
        state: Iter,
        /// How many items the producer may run ahead of the consumer
        /// (see "Read-ahead and backpressure" above). 0: one step per `next()`.
        read_ahead: u32 = 0,

        const Self = @This();
        pub const Item = E.Item;
        pub const napi_ts = .{ .async_iterator = Item };

        const type_tag: c.napi_type_tag = config.typeTag(0x6e6170692d616974, @typeName(Iter)); // "napi-ait"

        /// Runs `Iter.deinit` for a value that never reached JS (an aborted
        /// `Async` result, 1.13).
        pub fn napiAbandon(self: Self, _: Env) void {
            if (@hasDecl(Iter, "deinit")) {
                var state = self.state;
                state.deinit();
            }
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            const box = try E.createOwned(env, self.state, self.read_ahead);
            var owned = false;
            errdefer if (!owned) E.detach(env, box);

            const object = try env.createObject();
            inline for (.{ .{ "next", E.Kind.next }, .{ "return", E.Kind.ret }, .{ "throw", E.Kind.throw } }) |method| {
                var function: c.napi_value = null;
                try env.check(c.napi_create_function(env.raw, method[0], method[0].len, &Method(method[1]).callback, null, &function));
                try env.check(c.napi_set_named_property(env.raw, object, method[0], function));
            }
            try setReturnThis(env, object);
            try env.check(c.napi_type_tag_object(env.raw, object, &type_tag));
            try env.check(c.napi_wrap(env.raw, object, box, &finalize, null, null));
            owned = true;
            return object;
        }

        fn finalize(raw_env: c.napi_env, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            E.detach(.{ .raw = raw_env }, @ptrCast(@alignCast(raw.?)));
        }

        fn Method(comptime kind: E.Kind) type {
            return struct {
                fn callback(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
                    const env: Env = .{ .raw = raw_env };
                    return call(env, info) catch |err| {
                        env.throwZigError(err);
                        return null;
                    };
                }

                fn call(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    const args = try thisAndArgument(env, info);
                    var tagged = false;
                    if (c.napi_check_object_type_tag(env.raw, args.this, &type_tag, &tagged) != .ok or !tagged) {
                        return env.throw(.type_error, "called on an incompatible receiver", .{});
                    }
                    var raw: ?*anyopaque = null;
                    try env.check(c.napi_unwrap(env.raw, args.this, &raw));
                    return E.request(env, @ptrCast(@alignCast(raw.?)), kind, args.argument);
                }
            };
        }
    };
}

/// `this` and the first argument (`undefined` if there is none).
pub fn thisAndArgument(env: Env, info: c.napi_callback_info) Error!struct { this: c.napi_value, argument: c.napi_value } {
    var argv: [1]c.napi_value = undefined;
    var argc: usize = 1;
    var this: c.napi_value = null;
    try env.check(c.napi_get_cb_info(env.raw, info, &argc, &argv, &this, null));
    if (argc == 0) argv[0] = try env.getUndefined();
    return .{ .this = this, .argument = argv[0] };
}

/// `object[Symbol.asyncIterator] = function () { return this }`.
pub fn setReturnThis(env: Env, object: c.napi_value) Error!void {
    // emnapi (WebAssembly) only accepts identifiers as function names, so
    // it stays anonymous there.
    const name: [:0]const u8 = if (@import("builtin").cpu.arch.isWasm()) "" else "[Symbol.asyncIterator]";
    var self_fn: c.napi_value = null;
    try env.check(c.napi_create_function(env.raw, name.ptr, name.len, &returnThis, null, &self_fn));
    const global: Value = .{ .env = env, .raw = try env.getGlobal() };
    const symbol = try (try global.get("Symbol")).get("asyncIterator");
    try env.check(c.napi_set_property(env.raw, object, symbol.raw, self_fn));
}

fn returnThis(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var this: c.napi_value = null;
    _ = c.napi_get_cb_info(raw_env, info, null, null, &this, null);
    return this;
}

/// Who owns the Zig value an engine steps: the engine itself
/// (`napi.AsyncIterator`), or a class instance it borrows it from (an
/// async generator class, 1.12).
pub const Mode = enum { owned, borrowed };

/// The parameters of a hook that runs on the pool: `*Self`, then an
/// optional `Allocator`, an optional `napi.Waker` (`next` only), and an
/// optional value converted from the JS argument on the JS thread.
fn Hook(comptime T: type, comptime F: type, comptime what: []const u8, comptime shape: []const u8, comptime may_wait: bool, comptime takes_value: bool) type {
    const params = @typeInfo(F).@"fn".param_types;
    const wants_allocator = params.len > 1 and params[1] == Allocator;
    const waker_index = 1 + @as(usize, @intFromBool(wants_allocator));
    const wants_waker = may_wait and params.len > waker_index and params[waker_index] == Waker;
    const value_index = waker_index + @as(usize, @intFromBool(wants_waker));
    const takes = takes_value and params.len > value_index;
    if (params.len == 0 or params[0] != *T or params.len != value_index + @as(usize, @intFromBool(takes))) {
        @compileError(what ++ " must be " ++ shape);
    }
    if (takes) {
        const P = params[value_index].?;
        if (P == Allocator or P == Waker or P == Env or P == Value) {
            @compileError(what ++ " runs on the thread pool: its value parameter cannot be a " ++ @typeName(P) ++
                " (take a type converted on the JS thread, or napi.Captured)");
        }
    }
    const R = @typeInfo(F).@"fn".return_type.?;
    return struct {
        pub const allocator = wants_allocator;
        pub const waker_at = waker_index;
        pub const wants_a_waker = wants_waker;
        pub const value_at = value_index;
        pub const Arg = if (takes) params[value_index].? else void;
        /// The return type without its error set.
        pub const Payload = switch (@typeInfo(R)) {
            .error_union => |eu| eu.payload,
            else => R,
        };

        pub fn call(comptime func: anytype, self: *T, alloc: Allocator, hub: anytype, arg: Arg) R {
            var args: std.meta.ArgsTuple(F) = undefined;
            args[0] = self;
            if (allocator) args[1] = alloc;
            if (wants_waker) args[waker_at] = .{ .hub = hub };
            if (takes) args[value_at] = arg;
            return @call(.auto, func, args);
        }
    };
}

/// Whether `P` is a `napi.Outcome(...)`.
fn isOutcome(comptime P: type) bool {
    return @typeInfo(P) == .@"union" and @hasDecl(P, "napi_outcome");
}

/// The state machine behind `napi.AsyncIterator` and async generator
/// classes: requests (`next`, `return`, `throw`) are queued on the JS thread
/// and answered in order by one pool step at a time.
pub fn Engine(comptime T: type, comptime mode: Mode, comptime what: []const u8) type {
    const borrowed = mode == .borrowed;
    const N = Hook(T, @TypeOf(T.next), what ++ ".next", if (borrowed)
        "fn (*Self, [Allocator,] [napi.Waker,] [value]) ?Item"
    else
        "fn (*Self, [Allocator,] [napi.Waker]) ?Item", true, borrowed);
    const polls = waker.isPoll(N.Payload);
    if (polls and !N.wants_a_waker) @compileError(what ++ ".next returns napi.Poll, so it must take a napi.Waker (after the allocator, if any) to be woken with");
    if (N.wants_a_waker and !polls) @compileError(what ++ ".next takes a napi.Waker, so it must return napi.Poll(?Item) (.pending until woken)");
    const Returned = if (polls) N.Payload.napi_poll else N.Payload;
    const ItemType = switch (@typeInfo(Returned)) {
        .optional => |o| o.child,
        else => @compileError(what ++ ".next must return an optional (null ends the iteration)"),
    };

    const has_ret = borrowed and @hasDecl(T, "ret");
    const has_throw = @hasDecl(T, "throw");
    const RetHook = if (has_ret) Hook(T, @TypeOf(T.ret), what ++ ".ret", "fn (*Self, [Allocator,] [value]) ?Result", false, true) else void;
    const ThrowHook = if (has_throw) Hook(T, @TypeOf(T.throw), what ++ ".throw", "fn (*Self, [Allocator,] [thrown]) ?Item", false, true) else void;
    // What `ret` returns: the `value` of the final result (null or void:
    // `undefined`).
    const RetSlot = if (has_ret) RetHook.Payload else void;
    if (has_ret and RetSlot != void and @typeInfo(RetSlot) != .optional) @compileError(what ++ ".ret must return void or an optional (the value of the final result)");
    const throw_outcome = has_throw and isOutcome(ThrowHook.Payload);
    if (has_throw) {
        const Thrown = if (throw_outcome) ThrowHook.Payload.napi_outcome else ThrowHook.Payload;
        if (Thrown != ?ItemType) @compileError(what ++ ".throw must return ?" ++ @typeName(ItemType) ++ " (an item, or null: the end) or napi.Outcome(?" ++ @typeName(ItemType) ++ ")");
    }

    return struct {
        pub const Item = ItemType;
        pub const NextArg = N.Arg;
        pub const RetArg = if (has_ret) RetHook.Arg else void;
        pub const ThrowArg = if (has_throw) ThrowHook.Arg else void;
        pub const RetValue = RetSlot;
        pub const hooks = .{ .ret = has_ret, .throw = has_throw };

        pub const Kind = enum { next, ret, throw };

        /// What a request asks the step that answers it to do.
        const Args = union(Kind) { next: NextArg, ret: RetArg, throw: ThrowArg };

        const Request = struct {
            deferred: c.napi_deferred,
            args: Args,
            /// Holds what the arguments point to (strings, slices).
            arena: ?*ArenaAllocator = null,
            /// The JS argument of `return()` / `throw()`, for answering
            /// without a step (the iteration ended first).
            held: ?step.Held = null,
            /// The arguments went to the step in flight.
            moved: bool = false,
        };

        pub const Owner = struct {
            context: *anyopaque,
            /// Releases the value (JS thread), once the engine is done
            /// with it.
            destroy: *const fn (context: *anyopaque, env: Env) void,
        };

        /// Shared by the JS object and the step in flight. Everything but
        /// the iterated value (used by one step at a time), `serving` (set
        /// before a step starts) and the atomics is only touched on the JS
        /// thread.
        pub const Box = struct {
            state: if (borrowed) *T else T,
            read_ahead: u32,
            /// One for the JS object, one for the step in flight.
            refs: u32 = 1,
            /// `return()` / `throw()` ended the iteration; a `next` step
            /// that has not started yet ends instead of calling `next`.
            stopped: std.atomic.Value(bool) = .init(false),
            /// Set by the step that saw the end (or an error).
            exhausted: std.atomic.Value(bool) = .init(false),
            in_flight: bool = false,
            /// No step will be started any more.
            finished: bool = false,
            /// A result read ahead could not be kept (out of memory, or
            /// the env is going away and runs no JS any more): the
            /// iteration ended there, and the `next()` after the items
            /// kept before it rejects with this error.
            lost: ?anyerror = null,
            /// Results produced ahead of the consumer, oldest first.
            buffered: std.ArrayList(Buffered) = .empty,
            /// `next()` / `return()` / `throw()` calls waiting, oldest first.
            requests: std.ArrayList(Request) = .empty,
            /// What the step in flight does.
            serving: Args = undefined,
            /// Its arguments' memory, released when the step is over (a
            /// step that polls may run several times).
            serving_arena: ?*ArenaAllocator = null,
            /// The step in flight answers `requests[0]` (else it reads
            /// ahead).
            answers_request: bool = false,

            // Steps that may return `.pending` (`napi.Poll`):
            /// Wakes the parked step.
            hub: if (polls) waker.Hub else void = if (polls) undefined else {},
            /// The step in flight returned `.pending` and waits for a wake
            /// (it stays `in_flight`, with its reference).
            parked: bool = false,
            /// The epoch the current step started at.
            started_at: u32 = 0,
            /// Set by a step that returned `.pending`.
            returned_pending: std.atomic.Value(bool) = .init(false),
            /// The JS object is gone: only waiting requests remain.
            collected: bool = false,
            /// `T.deinit` has run (an owned value, once the iteration is
            /// over and no step uses it; 1.15).
            retired: bool = false,
            /// Released while a wake was still on its way to the JS
            /// thread; the wake frees the memory.
            dead: bool = false,

            // Borrowed values (a class instance's):
            /// The instance: weak, strong while a step is in flight (the
            /// step uses its value).
            instance: if (borrowed) c.napi_ref else void = if (borrowed) null else {},
            owner: if (borrowed) Owner else void = if (borrowed) undefined else {},

            // Steps run through a lane (1.18; not on WebAssembly):
            lane: if (step.Lane.enabled) step.Lane else void = if (step.Lane.enabled) .{ .vtable = &lane_vtable } else {},
            /// The last step's result, until it is delivered.
            produced: if (step.Lane.enabled) anyerror!Step else void = undefined,
            /// The steps' allocator, reset once a result is delivered.
            arena: if (step.Lane.enabled) ArenaAllocator else void = if (step.Lane.enabled) .init(config.allocator) else {},
        };

        const lane_vtable: step.Lane.VTable = .{ .run = laneRun, .deliver = laneDeliver, .hold = laneHold, .release = laneRelease };

        /// What a step's arena keeps for the next step.
        const retained_arena = 16 * 1024;

        /// The parked step's bit in the hub.
        const lane_bit: u32 = 1;

        const Buffered = struct { ok: bool, held: step.Held };

        /// What a step resolves with: `{ value, done }`.
        const Step = struct {
            item: ?ItemType = null,
            /// The final value (`return()` with a `ret` hook).
            ret_value: RetSlot = if (RetSlot == void) {} else null,
            /// The `throw` hook gave the thrown value back: reject with it.
            threw: if (throw_outcome) ?@import("../types/captured.zig").Captured else void = if (throw_outcome) null else {},

            pub fn toNapi(s: Step, env: Env) Error!c.napi_value {
                if (throw_outcome) {
                    if (s.threw) |thrown| return thrown.rethrow(env);
                }
                if (s.item) |item| return result(env, try convert.toJs(env, item), false);
                const value = if (RetSlot == void) try env.getUndefined() else if (s.ret_value) |v| try convert.toJs(env, v) else try env.getUndefined();
                return result(env, value, true);
            }
        };

        fn result(env: Env, value: c.napi_value, is_done: bool) Error!c.napi_value {
            const object = try env.createObject();
            var done: c.napi_value = null;
            try env.check(c.napi_get_boolean(env.raw, is_done, &done));
            try env.check(c.napi_set_named_property(env.raw, object, "value", value));
            try env.check(c.napi_set_named_property(env.raw, object, "done", done));
            return object;
        }

        fn doneResult(env: Env) Error!c.napi_value {
            return result(env, try env.getUndefined(), true);
        }

        pub fn createOwned(env: Env, state: T, read_ahead: u32) Error!*Box {
            comptime std.debug.assert(!borrowed);
            const box = try config.allocator.create(Box);
            box.* = .{ .state = state, .read_ahead = read_ahead };
            if (polls) {
                box.hub = waker.Hub.init(env, &onWake) catch |err| {
                    if (@hasDecl(T, "deinit")) box.state.deinit();
                    config.allocator.destroy(box);
                    return err;
                };
            }
            return box;
        }

        /// An engine for the value of the class instance `object`, which
        /// `owner.destroy` releases once both the instance is gone
        /// (`detach`) and no step uses it any more.
        pub fn createBorrowed(env: Env, state: *T, object: c.napi_value, owner: Owner) Error!*Box {
            comptime std.debug.assert(borrowed);
            const box = try config.allocator.create(Box);
            errdefer config.allocator.destroy(box);
            box.* = .{ .state = state, .read_ahead = 0, .owner = owner };
            if (polls) box.hub = try waker.Hub.init(env, &onWake);
            try env.check(c.napi_create_reference(env.raw, object, 0, &box.instance));
            return box;
        }

        fn target(box: *Box) *T {
            return if (borrowed) box.state else &box.state;
        }

        fn release(env: Env, box: *Box) void {
            box.refs -= 1;
            if (box.refs != 0) return;
            for (box.buffered.items) |entry| entry.held.deinit(env);
            box.buffered.deinit(config.allocator);
            // (Requests cannot outlive the producer: a step is always in
            // flight while there are any.)
            for (box.requests.items) |r| abandon(env, r);
            box.requests.deinit(config.allocator);
            if (borrowed) {
                _ = c.napi_delete_reference(env.raw, box.instance);
                box.owner.destroy(box.owner.context, env);
            } else {
                retire(box);
            }
            if (step.Lane.enabled) box.arena.deinit();
            // A waker may be called until `deinit` returns, so a wake
            // posted just before may still be on its way.
            if (polls and box.hub.postInFlight()) {
                box.dead = true;
                return;
            }
            config.allocator.destroy(box);
        }

        /// Runs an owned value's `deinit` (once). The box - and with it the
        /// waker's hub - stays until the JS object is collected, so a wake
        /// that comes after is harmless.
        fn retire(box: *Box) void {
            if (borrowed or box.retired) return;
            box.retired = true;
            if (@hasDecl(T, "deinit")) box.state.deinit();
        }

        /// Once the iteration is over and no step uses the value, an owned
        /// value is released at once rather than when the JS object is
        /// collected (which a conservative collector may put off for
        /// long, holding whatever the value holds: threads blocked on a
        /// channel, files, sockets). Items already read ahead stay for
        /// `next()`. A class instance's value (borrowed) is the
        /// instance's own: it goes with the instance.
        fn settleEnd(box: *Box) void {
            if (box.finished and !box.in_flight) retire(box);
        }

        /// A step starts: it holds the box (and a borrowed value's
        /// instance).
        fn hold(env: Env, box: *Box) void {
            box.refs += 1;
            if (borrowed) _ = c.napi_reference_ref(env.raw, box.instance, null);
        }

        /// A step is over.
        fn unhold(env: Env, box: *Box) void {
            if (borrowed) _ = c.napi_reference_unref(env.raw, box.instance, null);
            release(env, box);
        }

        /// The JS object is gone (collected, or the env torn down).
        pub fn detach(env: Env, box: *Box) void {
            // A parked step nobody waits for (a read-ahead) can no longer
            // be observed: it ends, rather than keep the process alive.
            // (One still running ends when it returns `.pending`.)
            box.collected = true;
            if (polls and box.parked and box.requests.items.len == 0) {
                box.finished = true;
                endParked(env, box);
            }
            release(env, box);
        }

        fn freeServing(box: *Box) void {
            if (box.serving_arena) |arena| {
                arena.deinit();
                config.allocator.destroy(arena);
                box.serving_arena = null;
            }
        }

        /// Gives back what a request holds (JS thread).
        fn abandon(env: Env, r: Request) void {
            if (!r.moved) switch (r.args) {
                inline else => |arg| if (comptime convert.hasHook(@TypeOf(arg), "napiAbandon")) arg.napiAbandon(env),
            };
            if (r.arena) |arena| {
                arena.deinit();
                config.allocator.destroy(arena);
            }
            if (r.held) |held| held.deinit(env);
        }

        /// On a pool thread: one step.
        fn stepWork(alloc: Allocator, box: *Box) anyerror!Step {
            const hub = if (polls) &box.hub else {};
            switch (box.serving) {
                .next => |arg| {
                    if (box.stopped.load(.acquire)) {
                        box.exhausted.store(true, .release);
                        return .{};
                    }
                    const produced = N.call(T.next, target(box), alloc, hub, arg);
                    const returned = if (@typeInfo(@TypeOf(produced)) == .error_union) produced catch |err| {
                        box.exhausted.store(true, .release);
                        return err;
                    } else produced;
                    const item: ?ItemType = if (polls) switch (returned) {
                        .pending => {
                            box.returned_pending.store(true, .release);
                            return .{};
                        },
                        .ready => |item| item,
                    } else returned;
                    if (polls) box.returned_pending.store(false, .release);
                    if (item == null) box.exhausted.store(true, .release);
                    return .{ .item = item };
                },
                .ret => |arg| if (!has_ret) unreachable else {
                    if (polls) box.returned_pending.store(false, .release);
                    box.exhausted.store(true, .release);
                    const produced = RetHook.call(T.ret, target(box), alloc, hub, arg);
                    const value = if (@typeInfo(@TypeOf(produced)) == .error_union) try produced else produced;
                    return .{ .ret_value = value };
                },
                .throw => |arg| if (!has_throw) unreachable else {
                    if (polls) box.returned_pending.store(false, .release);
                    const produced = ThrowHook.call(T.throw, target(box), alloc, hub, arg);
                    const returned = if (@typeInfo(@TypeOf(produced)) == .error_union) produced catch |err| {
                        box.exhausted.store(true, .release);
                        return err;
                    } else produced;
                    const item: ?ItemType = if (throw_outcome) switch (returned) {
                        .returned => |item| item,
                        .threw => |thrown| {
                            box.exhausted.store(true, .release);
                            return .{ .threw = thrown };
                        },
                    } else returned;
                    if (item == null) box.exhausted.store(true, .release);
                    return .{ .item = item };
                },
            }
        }

        /// Runs the step set up in `serving`: `stepDone` gets its outcome.
        /// If this fails, nothing runs.
        fn startStep(env: Env, box: *Box) Error!void {
            if (step.Lane.enabled) return box.lane.start(env);
            return step.run(env, Step, stepWork, .{box}, box, stepDone);
        }

        fn laneBox(lane: *step.Lane) *Box {
            return @alignCast(@fieldParentPtr("lane", lane));
        }

        /// On a pool thread.
        fn laneRun(lane: *step.Lane) bool {
            const box = laneBox(lane);
            box.produced = stepWork(box.arena.allocator(), box);
            _ = box.produced catch return false;
            if (polls and box.returned_pending.load(.acquire)) return false;
            return !box.exhausted.load(.acquire) and !box.stopped.load(.acquire);
        }

        fn laneDeliver(lane: *step.Lane, env: Env, ran: bool) void {
            const box = laneBox(lane);
            // (A null reason: not even the error object could be made.)
            const outcome: step.Outcome = if (!ran)
                .{ .rejected = env.createZigError(error.AsyncWorkCancelled) catch null }
            else if (box.produced) |produced|
                if (produced.toNapi(env)) |value| .{ .resolved = value } else |err| .{
                    .rejected = env.takeException() orelse (env.createZigError(err) catch null),
                }
            else |err|
                .{ .rejected = env.createZigError(err) catch null };
            // (The next step may start from `stepDone`.)
            _ = box.arena.reset(.{ .retain_with_limit = retained_arena });
            stepDone(box, env, outcome);
        }

        fn laneHold(lane: *step.Lane, _: Env) void {
            laneBox(lane).refs += 1;
        }

        fn laneRelease(lane: *step.Lane, env: Env) void {
            release(env, laneBox(lane));
        }

        /// Starts a step if one is wanted: for the oldest request, or to
        /// fill the read-ahead buffer.
        fn pump(env: Env, box: *Box) Error!void {
            if (box.in_flight or box.finished) return;
            const answers = box.requests.items.len > 0;
            if (!answers and box.buffered.items.len >= box.read_ahead) return;
            try box.buffered.ensureUnusedCapacity(config.allocator, 1);
            if (answers) {
                const head = &box.requests.items[0];
                box.serving = head.args;
                box.serving_arena = head.arena;
                head.arena = null;
                head.moved = true;
            } else if (NextArg == void) {
                box.serving = .{ .next = {} };
            } else unreachable; // (no read-ahead: a borrowed engine's `read_ahead` is 0)
            box.answers_request = answers;
            box.in_flight = true;
            hold(env, box);
            if (polls) box.started_at = box.hub.epochNow();
            startStep(env, box) catch |err| {
                box.in_flight = false;
                box.answers_request = false;
                freeServing(box);
                if (borrowed) _ = c.napi_reference_unref(env.raw, box.instance, null);
                box.refs -= 1;
                return err;
            };
        }

        /// On the JS thread: a step is over.
        fn stepDone(box: *Box, env: Env, outcome: step.Outcome) void {
            if (polls and outcome == .resolved and box.returned_pending.load(.acquire)) {
                // Nobody can observe a read-ahead step of a collected
                // iterator: it is the end.
                if (box.collected and box.requests.items.len == 0) box.finished = true;
            }
            if (polls and outcome == .resolved and box.returned_pending.load(.acquire) and !box.finished) {
                // Not over: it waits for a wake, or runs again at once if
                // one came while it ran. (After `return()` it is the end.)
                if (box.hub.park(env, lane_bit, box.started_at)) {
                    box.parked = true;
                } else {
                    rerun(env, box);
                }
                return;
            }
            defer unhold(env, box);
            box.in_flight = false;
            freeServing(box);
            if (box.exhausted.load(.acquire)) box.finished = true;
            const read_ahead_step = !box.answers_request and box.requests.items.len == 0;
            deliver(env, box, outcome) catch |err| if (read_ahead_step) {
                // Rather than drop the result and read on - which, while
                // the env is torn down (a worker exits or is terminated),
                // queued steps until the end of the iteration, so that a
                // worker reading ahead from a long or endless producer
                // never exited - the iteration ends here, with the error.
                box.finished = true;
                box.lost = err;
            };
            if (box.finished) {
                // Nothing more is coming for the others.
                endWaiters(env, box);
            } else {
                pump(env, box) catch |err| failWaiters(env, box, err);
            }
            settleEnd(box);
        }

        /// Runs the parked (or just returned) step again; it is still in
        /// flight, with its reference.
        fn rerun(env: Env, box: *Box) void {
            box.started_at = box.hub.epochNow();
            startStep(env, box) catch |err| {
                box.in_flight = false;
                freeServing(box);
                failWaiters(env, box, err);
                unhold(env, box);
            };
        }

        /// A wake arrived on the JS thread.
        fn onWake(hub: *waker.Hub, maybe_env: ?Env) void {
            const box: *Box = @alignCast(@fieldParentPtr("hub", hub));
            hub.received();
            if (box.dead) return config.allocator.destroy(box);
            const env = maybe_env orelse return;
            if (!box.parked or !hub.wokenSince(box.started_at)) return;
            box.parked = false;
            hub.unpark(env, lane_bit);
            rerun(env, box);
        }

        /// Ends the parked step without running it again (`finished` is
        /// set: nothing more will be produced).
        fn endParked(env: Env, box: *Box) void {
            box.parked = false;
            box.hub.unpark(env, lane_bit);
            box.in_flight = false;
            freeServing(box);
            endWaiters(env, box);
            unhold(env, box);
        }

        fn settle(env: Env, deferred: c.napi_deferred, ok: bool, value: c.napi_value) Error!void {
            try env.check(if (ok) c.napi_resolve_deferred(env.raw, deferred, value) else c.napi_reject_deferred(env.raw, deferred, value));
        }

        fn deliver(env: Env, box: *Box, outcome: step.Outcome) Error!void {
            const ok = outcome == .resolved;
            const value = switch (outcome) {
                .resolved, .rejected => |v| v orelse try env.createZigError(error.OutOfMemory),
            };
            if (box.answers_request) {
                box.answers_request = false;
                const r = box.requests.orderedRemove(0);
                abandon(env, r);
                return settle(env, r.deferred, ok, value);
            }
            // A read-ahead step: the oldest `next()` takes it, unless a
            // `return()` or `throw()` came first (then it is dropped).
            if (box.requests.items.len > 0) {
                if (box.requests.items[0].args != .next) return;
                const r = box.requests.orderedRemove(0);
                abandon(env, r);
                return settle(env, r.deferred, ok, value);
            }
            // An end needs no buffering (`finished` answers later calls),
            // and after `return()` nothing is delivered any more.
            if ((ok and box.finished) or box.stopped.load(.acquire)) return;
            // `pump` reserved the capacity.
            box.buffered.appendAssumeCapacity(.{ .ok = ok, .held = try step.Held.init(env, value) });
        }

        /// Answers every request without a step: the iteration is over.
        fn endWaiters(env: Env, box: *Box) void {
            box.answers_request = false;
            while (box.requests.items.len > 0) {
                const r = box.requests.orderedRemove(0);
                defer abandon(env, r);
                answerEnded(env, r) catch {};
            }
        }

        /// `next()` and `return()` are done (`return(value)`: with that
        /// value); `throw(value)` rejects with the value.
        fn answerEnded(env: Env, r: Request) Error!void {
            const argument = if (r.held) |held| try held.get(env) else try env.getUndefined();
            if (r.args == .throw) return settle(env, r.deferred, false, argument);
            return settle(env, r.deferred, true, try result(env, if (r.args == .ret) argument else try env.getUndefined(), true));
        }

        fn failWaiters(env: Env, box: *Box, err: anyerror) void {
            box.finished = true;
            // (Every caller has ended the step in flight, if any.)
            defer settleEnd(box);
            box.answers_request = false;
            const reason = env.takeException() orelse (env.createZigError(err) catch null);
            while (box.requests.items.len > 0) {
                const r = box.requests.orderedRemove(0);
                _ = c.napi_reject_deferred(env.raw, r.deferred, reason);
                abandon(env, r);
            }
        }

        /// Ends the iteration now (`return()` / `throw()` without a hook,
        /// or once it is over).
        fn stop(env: Env, box: *Box) void {
            box.stopped.store(true, .release);
            box.finished = true;
            box.lost = null;
            for (box.buffered.items) |entry| entry.held.deinit(env);
            box.buffered.clearRetainingCapacity();
            if (polls and box.parked) {
                // A parked step is not run again: every request ends now.
                endParked(env, box);
            } else if (!box.in_flight) {
                // (A step in flight still answers the oldest request.)
                endWaiters(env, box);
            }
            // (Or, with a step in flight, once that step is over.)
            settleEnd(box);
        }

        /// `next(value)`, `return(value)` or `throw(value)` from JS: a
        /// promise for the answer. A value that does not convert throws
        /// (nothing is queued).
        pub fn request(env: Env, box: *Box, kind: Kind, argument: c.napi_value) Error!c.napi_value {
            const needs_step = switch (kind) {
                .next => true,
                .ret => has_ret,
                .throw => has_throw,
            };
            var r: Request = .{ .deferred = null, .args = undefined, .moved = true };
            if (needs_step) {
                r.args = switch (kind) {
                    inline else => |k| @unionInit(Args, @tagName(k), try decode(env, @FieldType(Args, @tagName(k)), argument, &r.arena)),
                };
                r.moved = false;
            }
            var queued = false;
            defer if (!queued) abandon(env, r);

            var deferred: c.napi_deferred = null;
            var promise: c.napi_value = null;
            try env.check(c.napi_create_promise(env.raw, &deferred, &promise));
            if (kind != .next and (!needs_step or box.finished)) {
                // Without a hook (or once it is over) `return()` and
                // `throw()` end the iteration at once.
                stop(env, box);
                if (kind == .throw) {
                    try settle(env, deferred, false, argument);
                } else {
                    try settle(env, deferred, true, try result(env, argument, true));
                }
                return promise;
            }
            if (kind == .next and box.requests.items.len == 0 and (box.buffered.items.len > 0 or box.finished)) {
                if (box.buffered.items.len > 0) {
                    const entry = box.buffered.orderedRemove(0);
                    const value = try entry.held.take(env);
                    try settle(env, deferred, entry.ok, value);
                } else if (box.lost) |err| {
                    box.lost = null;
                    try settle(env, deferred, false, try env.createZigError(err));
                } else {
                    try settle(env, deferred, true, try doneResult(env));
                }
                pump(env, box) catch |err| failWaiters(env, box, err);
                return promise;
            }

            if (kind != .next) {
                r.held = try step.Held.init(env, argument);
                // Items read ahead are not for after `return()` / `throw()`.
                for (box.buffered.items) |entry| entry.held.deinit(env);
                box.buffered.clearRetainingCapacity();
            }
            try box.requests.ensureUnusedCapacity(config.allocator, 1);
            r.deferred = deferred;
            box.requests.appendAssumeCapacity(r);
            queued = true;
            pump(env, box) catch |err| {
                // Only reachable with a request queued: reject it rather
                // than throw (the promise is already the caller's).
                failWaiters(env, box, err);
            };
            return promise;
        }

        /// Converts a request's argument (on the JS thread, into an arena
        /// of its own that lives until the step is over).
        fn decode(env: Env, comptime A: type, argument: c.napi_value, arena_slot: *?*ArenaAllocator) Error!A {
            if (A == void) return {} else return decodeInto(env, A, argument, arena_slot);
        }

        fn decodeInto(env: Env, comptime A: type, argument: c.napi_value, arena_slot: *?*ArenaAllocator) Error!A {
            const arena = try config.allocator.create(ArenaAllocator);
            arena.* = .init(config.allocator);
            arena_slot.* = arena;
            errdefer {
                arena.deinit();
                config.allocator.destroy(arena);
                arena_slot.* = null;
            }
            return convert.fromJs(A, env, argument, arena.allocator());
        }
    };
}
