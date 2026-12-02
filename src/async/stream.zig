//! Streams: `Sink(S)` (a `WritableStream`) and `Duplex(D)` (a readable
//! and a writable side over one Zig value). For the readable direction on
//! its own, see `AsyncIterator`.
//!
//! Both are built on the WHATWG stream classes, which every host of
//! napi-zig has (Node.js, Electron, Bun, Deno, browsers through emnapi):
//! JS gets a `WritableStream` or a `{ readable, writable }` pair. Node.js
//! streams are one call away, `Writable.fromWeb(sink)` and
//! `Duplex.fromWeb(pair)`, and `stream.pipeline` accepts web streams as
//! they are.
//!
//! ## Sink
//!
//!     const FileSink = struct {
//!         file: std.fs.File,
//!         pub fn write(self: *FileSink, chunk: napi.Bytes) !void { try self.file.writeAll(chunk.data); }
//!         pub fn close(self: *FileSink) !void { try self.file.sync(); }  // optional: end of input
//!         pub fn deinit(self: *FileSink) void { self.file.close(); }      // optional
//!     };
//!
//!     pub fn fileSink(path: []const u8) !napi.Sink(FileSink) {
//!         return .{ .state = .{ .file = try create(path) }, .high_water_mark = 4 };
//!     }
//!
//! `write(self, [allocator,] chunk)` runs on the thread pool, one chunk at
//! a time; the chunk is converted (copied) on the JS thread first, into an
//! arena that lives until the write is over - so `napi.Bytes` is the usual
//! chunk type for binary data, and any convertible type works for object
//! streams. A returned error errors the stream. `high_water_mark` is the
//! number of chunks the stream queues before `writer.ready` (or Node's
//! `write()` return value) asks the producer to wait: that is the
//! backpressure.
//!
//! ## Duplex
//!
//!     pub fn next(self: *D, [allocator]) !?Out   // also required
//!
//! A `Duplex` value has `write` (and optionally `close`) like a sink, plus a
//! `next` like an `AsyncIterator`'s - with one difference: `null` means
//! "nothing more until the next write". After `close` (the writable side
//! has ended), `null` ends the readable side. That is the shape of a
//! transform - a parser, a compressor, a line splitter - and every step
//! runs on the pool, one at a time, so the value needs no locking.
//!
//! The readable side drives the pace: a write only runs once `next` has
//! drained the output of the previous one (and only while the readable has
//! room or a reader waiting), so the output held in Zig never grows beyond
//! what one write produces, and a slow reader holds back the writer.
//! Errors cross over: an error from either side errors both, aborting the
//! writable errors the readable and cancelling the readable errors the
//! writable.
//!
//! Optional on both: `abort(self: *T) void` runs on the pool when the stream
//! is aborted or cancelled early; `deinit(self: *T) void` runs on the JS
//! thread once both JS sides are collected and no step is in flight.
//!
//! ## Concurrent duplex (socket-style)
//!
//!     pub const napi_duplex = .concurrent;
//!
//! declared in `D` makes the two sides independent, like the two
//! directions of a socket: the readable side runs `next` when its reader
//! wants data, while writes run as they arrive - a read step and a write
//! (or close) step can be on the pool at the same time, on two threads, so
//! whatever they share needs synchronizing (one `next` at a time, one
//! `write`/`close` at a time). `next` may block until it has something (a
//! socket's `recv`), and `null` ends the readable side; the writable side's
//! `close` is a half-close, after which reads go on until `next` returns
//! null. Backpressure is per side and neither waits for the other: the
//! readable side reads on demand, or up to `readable_high_water_mark`
//! items ahead of its reader (default 0), and the writable side queues
//! `writable_high_water_mark` chunks.
//!
//! Teardown crosses over as for a transform: an error from either side,
//! aborting the writable or cancelling the readable errors both. Then
//! `abort(self) void` runs at once, **on the JS thread**, possibly while
//! `next` or `write` is still running on the pool: it must not block, and
//! it must make a blocked `next` / `write` return (an error, or null) -
//! like shutting a socket down.
//!
//! ## Waiting without a thread (`napi.Poll`)
//!
//!     pub fn next(self: *D, [allocator,] waker: napi.Waker) !napi.Poll(?Out)
//!     pub fn write(self: *D, [allocator,] waker: napi.Waker, chunk: In) !napi.Poll(void)
//!
//! A concurrent duplex's `next` and `write` may instead take a
//! `napi.Waker` and return `napi.Poll`: `.ready` with what the blocking
//! form returns, or `.pending` when there is nothing to do yet - after
//! arranging for `waker.wake()` to be called, from any thread, once there
//! may be. The step then gives its pool thread back and is *parked*; a
//! wake runs it again (a wake that comes while it is still running is not
//! lost: it runs again at once). So any number of streams can wait at
//! once, whatever the size of the pool. Each of the two may use either
//! form; a pending write keeps its chunk for the next attempt (its
//! allocator is per attempt). On teardown parked steps end without
//! running again, and `abort` has nothing to wake. The waker is the same
//! for both steps of a stream and stays valid until `deinit` returns.
//!
//! A `Sink` may do the same (1.6): `write(self, [allocator,] waker,
//! chunk) !napi.Poll(void)` waits for room without a thread. So may
//! `close(self, [allocator,] waker) !napi.Poll(void)`, in a sink or a
//! concurrent duplex - a flush that waits for the data to drain. The
//! streams call a sink's `abort` only once the write in flight is over, so
//! `writer.abort(reason)` ends a parked write or close at once (through
//! the controller's abort `signal`), then `abort` runs as usual.
//!
//! ## Teardown reasons
//!
//! A write or close in flight when the stream is torn down - by an error,
//! `writer.abort(reason)` or `readable.cancel(reason)` - is rejected with
//! that reason if it is cut short (parked, or returning `.pending`) or
//! fails (say, because `abort` woke it), rather than with what it
//! returned. One that completes resolves.
//!
//! ## Lifetime
//!
//! With no step in flight a stream is held only by its JS objects, so an
//! abandoned one is collected and `deinit` runs. While a step runs (or is
//! parked), the side it will settle is held strongly: whoever waits on it
//! (a reader, a writer, a pipeline) may be reachable only through the
//! stream. The two sides of a duplex keep each other alive: a read
//! waiting for a write's output, or a write waiting for a read, may be
//! reachable only through the side that will make it progress.
//! So a concurrent duplex whose `next` or `write` waits - like a
//! socket with a read pending - stays alive until that call returns or is
//! woken: end it with `close`, `cancel` or `abort` rather than dropping
//! it. A blocking step also keeps its pool thread, so keep fewer of them
//! waiting at once than the pool has threads; a parked one keeps none
//! (but, like a pending socket read, keeps the process alive).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const Value = @import("../core/value.zig").Value;
const derefWeak = @import("../core/value.zig").derefWeak;
const step = @import("step.zig");
const waker = @import("waker.zig");
const Waker = waker.Waker;

/// A Zig value consuming chunks: a `WritableStream<Chunk>` in JS.
/// (1.3)
pub fn Sink(comptime S: type) type {
    const E = Engine(S, false);
    return struct {
        state: S,
        /// Chunks queued by the stream before it reports backpressure.
        high_water_mark: u32 = 1,

        const Self = @This();
        pub const Chunk = E.In;
        pub const napi_ts = .{ .writable_stream = Chunk };

        /// Runs `S.deinit` for a value that never reached JS (an aborted
        /// `Async` result, 1.13).
        pub fn napiAbandon(self: Self, _: Env) void {
            if (@hasDecl(S, "deinit")) {
                var state = self.state;
                state.deinit();
            }
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            return E.create(env, self.state, self.high_water_mark, 0);
        }
    };
}

/// How the two sides of a `Duplex` relate, declared in the value type as
/// `pub const napi_duplex = .concurrent;` (default `.transform`).
pub const DuplexMode = enum {
    /// Output follows input: one step at a time, a write waits until the
    /// output of the last one has been read, `null` from `next` means
    /// "nothing until the next write".
    transform,
    /// Socket-style: reads and writes run independently and at the same
    /// time, `null` from `next` ends the readable side, `abort` runs on the
    /// JS thread. `next` and `write` may return `napi.Poll` to wait
    /// without a thread. (1.4; stable from 1.5)
    concurrent,
};

/// A Zig value with a writable and a readable side: `{ readable:
/// ReadableStream<Out>, writable: WritableStream<In> }` in JS.
/// (1.3; the concurrent mode, `napi_duplex = .concurrent`, is 1.4)
pub fn Duplex(comptime D: type) type {
    const E = Engine(D, true);
    return struct {
        state: D,
        /// Chunks the writable side queues before it reports backpressure.
        writable_high_water_mark: u32 = 1,
        /// Items the readable side reads ahead of its consumer. A
        /// concurrent duplex reads on demand by default: a `next` that may
        /// wait for input only runs while a reader is waiting.
        readable_high_water_mark: u32 = if (E.is_concurrent) 0 else 1,

        const Self = @This();
        pub const In = E.In;
        pub const Out = E.Out;
        pub const napi_ts = .{ .duplex = .{ In, Out } };

        /// Runs `D.deinit` for a value that never reached JS (an aborted
        /// `Async` result, 1.13).
        pub fn napiAbandon(self: Self, _: Env) void {
            if (@hasDecl(D, "deinit")) {
                var state = self.state;
                state.deinit();
            }
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            return E.create(env, self.state, self.writable_high_water_mark, self.readable_high_water_mark);
        }
    };
}

/// The parameter shapes of `T.write`, `T.next`, `T.close`: `self`, then
/// the injected `Allocator` and `Waker` (each optional), then `extra` JS
/// values (the chunk of a write).
fn Shape(comptime T: type, comptime name: []const u8, comptime extra: usize) type {
    const info = @typeInfo(@TypeOf(@field(T, name))).@"fn";
    const params = info.param_types;
    const what = "napi: " ++ @typeName(T) ++ "." ++ name;
    if (params.len == 0 or params[0] != *T) @compileError(what ++ " must take *" ++ @typeName(T) ++ " first");
    const with_allocator = params.len > 1 and params[1] == Allocator;
    const waker_index = 1 + @as(usize, @intFromBool(with_allocator));
    const with_waker = params.len > waker_index and params[waker_index] == Waker;
    if (params.len != waker_index + @as(usize, @intFromBool(with_waker)) + extra) {
        @compileError(what ++ " has the wrong parameters (see napi.Sink / napi.Duplex)");
    }
    const Payload = switch (@typeInfo(info.return_type.?)) {
        .error_union => |eu| eu.payload,
        else => info.return_type.?,
    };
    const polls = waker.isPoll(Payload);
    if (polls and !with_waker) @compileError(what ++ " returns napi.Poll, so it must take a napi.Waker (after the allocator, if any) to be woken with");
    if (with_waker and !polls) @compileError(what ++ " takes a napi.Waker, so it must return napi.Poll(...) (.pending until woken)");
    return struct {
        pub const wants_allocator = with_allocator;
        pub const wants_waker = with_waker;
        /// Whether the step may return `.pending`.
        pub const is_poll = polls;
        pub const Last = if (extra == 1) params[params.len - 1].? else void;
        pub const Return = info.return_type.?;
        /// What the step produces when it is ready (`Poll`'s payload).
        pub const Ready = if (polls) Payload.napi_poll else Payload;
    };
}

fn Engine(comptime T: type, comptime duplex: bool) type {
    if (!@hasDecl(T, "write")) @compileError("napi: " ++ @typeName(T) ++ " needs a write(self, chunk) function");
    if (duplex and !@hasDecl(T, "next")) @compileError("napi.Duplex: " ++ @typeName(T) ++ " needs a next(self) ?Item function");
    const WriteShape = Shape(T, "write", 1);
    const NextShape = if (duplex) Shape(T, "next", 0) else void;
    const has_close = @hasDecl(T, "close");
    const CloseShape = if (has_close) Shape(T, "close", 0) else void;

    const mode: DuplexMode = if (duplex and @hasDecl(T, "napi_duplex")) T.napi_duplex else .transform;
    const concurrent = mode == .concurrent;

    const write_polls = WriteShape.is_poll;
    const read_polls = duplex and NextShape.is_poll;
    const close_polls = has_close and CloseShape.is_poll;
    const polls = write_polls or read_polls or close_polls;
    if (polls and duplex and !concurrent) {
        @compileError("napi: " ++ @typeName(T) ++ ": steps that return napi.Poll need a napi.Sink or a concurrent duplex (pub const napi_duplex = .concurrent;)");
    }
    if (write_polls and WriteShape.Ready != void) @compileError("napi: " ++ @typeName(T) ++ ".write must return napi.Poll(void)");
    if (close_polls and CloseShape.Ready != void) @compileError("napi: " ++ @typeName(T) ++ ".close must return napi.Poll(void)");

    const OutType = if (duplex) blk: {
        const R = NextShape.Ready;
        break :blk switch (@typeInfo(R)) {
            .optional => |o| o.child,
            else => @compileError("napi.Duplex: " ++ @typeName(T) ++ ".next must return an optional (null: " ++
                (if (concurrent) "the end" else "nothing until the next write") ++ ")"),
        };
    } else void;

    return struct {
        pub const In = WriteShape.Last;
        pub const Out = OutType;
        pub const is_concurrent = concurrent;

        const Box = struct {
            state: T,
            /// One per JS side, one per step in flight. Like everything
            /// below, only used on the JS thread.
            refs: u32,
            /// The steps in flight. A transform runs one at a time; a
            /// concurrent duplex one per lane.
            busy: std.EnumSet(Lane) = .empty,
            /// The lanes whose step holds a strong reference to the side
            /// it will settle a promise of (see `root`).
            rooted: std.EnumSet(Lane) = .empty,
            /// Set by a read step that produced an item.
            produced: std.atomic.Value(bool) = .init(false),

            /// Weak: the underlying sink and source objects, which hold the
            /// resolving functions of the promises the streams wait on.
            sink_object: c.napi_ref = null,
            source_object: c.napi_ref = null,
            /// Weak: the stream controllers (a strong reference would make
            /// a cycle through the streams that keeps everything alive).
            writable_controller: c.napi_ref = null,
            readable_controller: c.napi_ref = null,

            /// A write waiting for its turn (its promise is pending in the
            /// `.write` slot, as is that of the write that is running).
            write: ?Write = null,
            pending: std.EnumSet(Slot) = .empty,
            abort: std.ArrayList(c.napi_deferred) = .empty,

            /// The last read found nothing: reads wait for a write or close.
            starved: bool = false,
            input_closed: bool = false,
            /// The readable side is closed, cancelled or errored.
            readable_done: bool = !duplex,
            /// `abort` has run (or is running); nothing else will.
            aborted: bool = false,
            errored: bool = false,
            /// An error, abort or cancel is ending the stream; `reason` is
            /// why. A write or close still in flight - running or parked -
            /// is rejected with it when it ends, rather than with what a
            /// step that was woken up by the teardown returned.
            torn_down: bool = false,
            reason: ?step.Held = null,

            // Steps that may return `.pending` (`napi.Poll`):
            /// Wakes parked steps.
            hub: if (polls) waker.Hub else void = if (polls) undefined else {},
            /// The lanes whose step returned `.pending` and waits for a
            /// wake. A parked lane stays `busy`, with its reference and
            /// its root, exactly like a step that is running.
            parked: std.EnumSet(Lane) = .empty,
            /// The epoch each lane's current step started at.
            started_at: [2]u32 = .{ 0, 0 },
            /// Set by a step that returned `.pending`.
            returned_pending: [2]std.atomic.Value(bool) = .{ .init(false), .init(false) },
            /// The write being run (again and again while it returns
            /// `.pending`): its chunk must outlive every attempt.
            current_write: ?Write = null,
            /// The step on the write lane is a close, not a write.
            closing: bool = false,
            /// Released while a wake was still on its way to the JS
            /// thread; the wake frees the memory.
            dead: bool = false,

            /// The steps run through lanes (1.19; not on WebAssembly): one
            /// for a transform or sink, one per side for a concurrent
            /// duplex.
            runners: if (step.Lane.enabled) [runner_count]Runner else void = undefined,
            /// Pool jobs of the lanes: each keeps the memory (not the
            /// value: `refs`) until it ends, as one that ran a step may
            /// still wait for the next for a moment after it.
            lane_jobs: u32 = 0,
            /// `refs` reached 0: everything but the memory is gone.
            released: bool = false,

            fn release(box: *Box, env: Env) void {
                box.refs -= 1;
                if (box.refs != 0) return;
                for ([_]c.napi_ref{ box.sink_object, box.source_object, box.writable_controller, box.readable_controller }) |ref| {
                    if (ref != null) _ = c.napi_delete_reference(env.raw, ref);
                }
                if (box.write) |w| w.discard();
                if (box.reason) |held| held.deinit(env);
                if (polls) {
                    if (box.current_write) |w| w.discard();
                }
                box.abort.deinit(config.allocator);
                if (step.Lane.enabled) {
                    for (&box.runners) |*r| r.arena.deinit();
                }
                if (@hasDecl(T, "deinit")) box.state.deinit();
                box.released = true;
                box.free();
            }

            /// Frees the memory of a released box once nothing can reach
            /// it any more.
            fn free(box: *Box) void {
                if (step.Lane.enabled and box.lane_jobs != 0) return; // (the last job's end frees it)
                // A waker may be called until `deinit` returns, so a wake
                // posted just before may still be on its way.
                if (polls and box.hub.postInFlight()) {
                    box.dead = true;
                    return;
                }
                config.allocator.destroy(box);
            }
        };

        const Lane = enum { read, write, abort };

        fn laneIndex(lane: Lane) usize {
            return switch (lane) {
                .read => 0,
                .write => 1,
                .abort => unreachable,
            };
        }

        fn laneBit(lane: Lane) u32 {
            return @as(u32, 1) << @intCast(laneIndex(lane));
        }

        /// The promises a stream may be waiting on. Their resolving
        /// functions live on the underlying JS object, not in a native
        /// handle: a stream that was dropped while waiting (a reader that
        /// never comes back) must still be collectable, and a pending
        /// `napi_deferred` would keep it alive forever.
        const Slot = enum {
            write,
            close,
            pull,

            fn key(slot: Slot) [:0]const u8 {
                return switch (slot) {
                    .write => "__napiZigWrite",
                    .close => "__napiZigClose",
                    .pull => "__napiZigPull",
                };
            }

            fn owner(slot: Slot, box: *Box) c.napi_ref {
                return if (slot == .pull) box.source_object else box.sink_object;
            }
        };

        /// A write waiting to run: the converted chunk and its arena.
        const Write = struct {
            arena: *ArenaAllocator,
            chunk: In,

            fn discard(w: Write) void {
                w.arena.deinit();
                config.allocator.destroy(w.arena);
            }
        };

        const sink_tag: c.napi_type_tag = config.typeTag(0x6e6170692d736e6b, @typeName(T)); // "napi-snk"
        const source_tag: c.napi_type_tag = config.typeTag(0x6e6170692d737263, @typeName(T)); // "napi-src"

        pub fn create(env: Env, state: T, writable_hwm: u32, readable_hwm: u32) Error!c.napi_value {
            const box = try config.allocator.create(Box);
            box.* = .{ .state = state, .refs = 1 };
            if (step.Lane.enabled) {
                for (&box.runners) |*r| r.* = .{ .box = box };
            }
            if (polls) box.hub = .{ .tsfn = null, .instance = undefined, .serial = 0, .on_wake = &onWake };
            // Until the sink owns it, the box is released here.
            var sink_owned = false;
            errdefer if (!sink_owned) box.release(env);
            if (polls) box.hub = try waker.Hub.init(env, &onWake);

            const global: Value = .{ .env = env, .raw = try env.getGlobal() };

            const sink = try env.createObject();
            try methods(env, sink, .{
                .{ "start", Callbacks.writableStart },
                .{ "write", Callbacks.write },
                .{ "close", Callbacks.close },
                .{ "abort", Callbacks.abort },
            });
            try env.check(c.napi_type_tag_object(env.raw, sink, &sink_tag));
            try env.check(c.napi_create_reference(env.raw, sink, 0, &box.sink_object));
            try env.check(c.napi_wrap(env.raw, sink, box, &finalize, null, null));
            sink_owned = true;
            const writable = try construct(env, global, "WritableStream", sink, writable_hwm);
            if (!duplex) return writable;

            const source = try env.createObject();
            try methods(env, source, .{
                .{ "start", Callbacks.readableStart },
                .{ "pull", Callbacks.pull },
                .{ "cancel", Callbacks.cancel },
            });
            try env.check(c.napi_type_tag_object(env.raw, source, &source_tag));
            try env.check(c.napi_create_reference(env.raw, source, 0, &box.source_object));
            box.refs += 1;
            env.check(c.napi_wrap(env.raw, source, box, &finalize, null, null)) catch |err| {
                box.refs -= 1;
                return err;
            };
            // Each side keeps the other alive: a promise pending on one
            // side may only be settled by a step the other side starts (a
            // pull waiting for a write's output, a write waiting for its
            // turn behind a read), so a side reachable only through such a
            // promise must live as long as the other side can still start
            // one. The two still go together once neither is reachable.
            try env.check(c.napi_set_named_property(env.raw, sink, "__napiZigPeer", source));
            try env.check(c.napi_set_named_property(env.raw, source, "__napiZigPeer", sink));
            const readable = try construct(env, global, "ReadableStream", source, readable_hwm);

            const pair = try env.createObject();
            try env.check(c.napi_set_named_property(env.raw, pair, "readable", readable));
            try env.check(c.napi_set_named_property(env.raw, pair, "writable", writable));
            return pair;
        }

        fn methods(env: Env, object: c.napi_value, comptime list: anytype) Error!void {
            inline for (list) |entry| {
                var function: c.napi_value = null;
                try env.check(c.napi_create_function(env.raw, entry[0], entry[0].len, entry[1], null, &function));
                try env.check(c.napi_set_named_property(env.raw, object, entry[0], function));
            }
        }

        /// `new globalThis[class_name](underlying, { highWaterMark })`
        fn construct(env: Env, global: Value, comptime class_name: [:0]const u8, underlying: c.napi_value, hwm: u32) Error!c.napi_value {
            const ctor = try global.get(class_name);
            if (try ctor.typeOf() != .function) {
                return env.throw(.@"error", "this host has no global " ++ class_name ++ " (napi.Sink and napi.Duplex need the WHATWG streams)", .{});
            }
            const strategy = try env.createObject();
            try (Value{ .env = env, .raw = strategy }).set("highWaterMark", hwm);
            var result: c.napi_value = null;
            try env.check(c.napi_new_instance(env.raw, ctor.raw, 2, &[_]c.napi_value{ underlying, strategy }, &result));
            return result;
        }

        fn finalize(raw_env: c.napi_env, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const box: *Box = @ptrCast(@alignCast(raw.?));
            box.release(.{ .raw = raw_env });
        }

        // --- pool side ------------------------------------------------------

        /// `T.<name>(self, [allocator,] [waker,] rest...)`
        fn invoke(comptime Sh: type, comptime func: anytype, box: *Box, alloc: Allocator, rest: anytype) Sh.Return {
            var args: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
            args[0] = &box.state;
            comptime var i: usize = 1;
            if (Sh.wants_allocator) {
                args[i] = alloc;
                i += 1;
            }
            if (Sh.wants_waker) {
                args[i] = .{ .hub = &box.hub };
                i += 1;
            }
            inline for (rest) |arg| {
                args[i] = arg;
                i += 1;
            }
            return @call(.auto, func, args);
        }

        fn writeWork(alloc: Allocator, box: *Box, chunk: In) anyerror!void {
            const r = invoke(WriteShape, T.write, box, alloc, .{chunk});
            const result = if (@typeInfo(@TypeOf(r)) == .error_union) try r else r;
            if (write_polls) box.returned_pending[laneIndex(.write)].store(result == .pending, .release);
        }

        /// A write that may return `.pending`: its chunk lives in
        /// `current_write` (each attempt has an arena of its own).
        fn pollWriteWork(alloc: Allocator, box: *Box) anyerror!void {
            return writeWork(alloc, box, box.current_write.?.chunk);
        }

        fn closeWork(alloc: Allocator, box: *Box) anyerror!void {
            if (!has_close) return;
            const r = invoke(CloseShape, T.close, box, alloc, .{});
            const result = if (@typeInfo(@TypeOf(r)) == .error_union) try r else r;
            if (close_polls) box.returned_pending[laneIndex(.write)].store(result == .pending, .release);
        }

        fn abortWork(box: *Box) void {
            if (@hasDecl(T, "abort")) box.state.abort();
        }

        /// What a read step resolves with: the item, or `undefined` when
        /// there was none (`produced` tells the two apart).
        const Read = struct {
            item: if (duplex) ?Out else void,

            pub fn toNapi(r: Read, env: Env) Error!c.napi_value {
                if (duplex) {
                    if (r.item) |item| return convert.toJs(env, item);
                }
                return env.getUndefined();
            }
        };

        fn readWork(alloc: Allocator, box: *Box) anyerror!Read {
            if (!duplex) unreachable;
            const r = invoke(NextShape, T.next, box, alloc, .{});
            const result = if (@typeInfo(@TypeOf(r)) == .error_union) try r else r;
            const item: ?Out = if (read_polls) switch (result) {
                .pending => null,
                .ready => |item| item,
            } else result;
            if (read_polls) box.returned_pending[laneIndex(.read)].store(result == .pending, .release);
            box.produced.store(item != null, .release);
            return .{ .item = item };
        }

        // --- JS thread: scheduling --------------------------------------------

        /// Starts the steps that are due: one at a time for a transform,
        /// one per lane for a concurrent duplex.
        fn schedule(env: Env, box: *Box) void {
            if (!concurrent and box.busy.count() != 0) return;
            nextStep(env, box) catch |err| fail(env, box, failure(env, err));
        }

        fn nextStep(env: Env, box: *Box) Error!void {
            if (concurrent) {
                if (box.aborted or box.errored) return;
                if (!box.busy.contains(.read) and box.pending.contains(.pull) and !box.readable_done) {
                    try begin(env, box, .read, null);
                }
                if (!box.busy.contains(.write)) try nextWrite(env, box);
                return;
            }
            if (box.abort.items.len > 0 and !box.aborted) {
                box.aborted = true;
                return begin(env, box, .abort, null);
            }
            if (box.aborted or box.errored) return;
            if (duplex and box.pending.contains(.pull) and !box.starved and !box.readable_done) {
                return begin(env, box, .read, null);
            }
            return nextWrite(env, box);
        }

        /// The next write, or the close after the last one.
        fn nextWrite(env: Env, box: *Box) Error!void {
            if (box.torn_down) {
                // (The streams make no more calls once they are errored;
                // this answers any that came in between.)
                if (box.write) |w| {
                    box.write = null;
                    w.discard();
                    settle(env, box, .write, .rejected, teardownReason(env, box));
                }
                return settle(env, box, .close, .rejected, teardownReason(env, box));
            }
            if (box.write) |w| {
                // A transform waits until the readable side has drained
                // the output.
                if (duplex and !concurrent and !box.starved and !box.readable_done) return;
                box.write = null;
                if (write_polls) {
                    // The chunk outlives the attempts; `stepOver` frees it.
                    box.current_write = w;
                    return begin(env, box, .poll_write, null) catch |err| {
                        box.current_write = null;
                        w.discard();
                        return err;
                    };
                }
                // (`begin` owns the write, also when it fails.)
                return begin(env, box, .write, w);
            }
            if (box.pending.contains(.close)) {
                box.closing = true;
                return begin(env, box, .close, null) catch |err| {
                    box.closing = false;
                    return err;
                };
            }
        }

        fn begin(env: Env, box: *Box, comptime kind: Kind, w: ?Write) Error!void {
            const lane = comptime kind.lane();
            box.busy.insert(lane);
            box.refs += 1;
            errdefer {
                box.busy.remove(lane);
                box.refs -= 1;
            }
            if (polls and lane != .abort) box.started_at[laneIndex(lane)] = box.hub.epochNow();
            try launch(env, box, kind, w);
            root(env, box, lane);
        }

        /// What a step does.
        const Kind = enum {
            read,
            write,
            /// A write that may return `.pending` (its chunk is in
            /// `current_write`).
            poll_write,
            close,
            abort,

            fn lane(kind: Kind) Lane {
                return switch (kind) {
                    .read => .read,
                    .write, .poll_write, .close => .write,
                    .abort => .abort,
                };
            }
        };

        /// Runs a step of `kind` on the pool; its `...Done` gets the
        /// outcome. Takes ownership of `w` (a `.write`'s), also on
        /// failure; if this fails, nothing runs.
        fn launch(env: Env, box: *Box, comptime kind: Kind, w: ?Write) Error!void {
            if (step.Lane.enabled) {
                const r = runnerOf(box, kind.lane());
                r.kind = kind;
                r.write = w;
                return r.lane.start(env) catch |err| {
                    r.write = null;
                    if (w) |owned| owned.discard();
                    return err;
                };
            }
            return switch (kind) {
                .read => step.run(env, Read, readWork, .{box}, box, readDone),
                // (`runIn` owns the arena, also when it fails.)
                .write => step.runIn(env, w.?.arena, void, writeWork, .{ box, w.?.chunk }, box, writeDone),
                .poll_write => step.run(env, void, pollWriteWork, .{box}, box, writeDone),
                .close => step.run(env, void, closeWork, .{box}, box, closeDone),
                .abort => step.run(env, void, abortWork, .{box}, box, abortDone),
            };
        }

        // --- steps through a lane (`step.Lane`, 1.19) -------------------------

        /// A sink or a transform runs one step at a time, all on one lane;
        /// a concurrent duplex has one lane per side.
        const runner_count = if (concurrent) 2 else 1;

        /// One lane's steps. The JS thread sets `kind` and `write` before
        /// it starts a step; the pool thread that runs it sets `result`.
        const Runner = struct {
            lane: step.Lane = .{ .vtable = &runner_vtable },
            box: *Box,
            kind: Kind = .read,
            /// A `.write`'s chunk and arena (its allocator).
            write: ?Write = null,
            /// The other steps' allocator, reset once a result is
            /// delivered.
            arena: ArenaAllocator = .init(config.allocator),
            result: anyerror!Read = nothing,
        };

        const runner_vtable: step.Lane.VTable = .{ .run = runnerRun, .deliver = runnerDeliver, .hold = runnerHold, .release = runnerRelease };

        /// What a step's arena keeps for the next step.
        const retained_arena = 16 * 1024;

        /// The result of a step that is not a read.
        const nothing: Read = .{ .item = if (duplex) null else {} };

        fn runnerOf(box: *Box, lane: Lane) *Runner {
            return &box.runners[if (concurrent) laneIndex(lane) else 0];
        }

        fn laneRunner(lane: *step.Lane) *Runner {
            return @alignCast(@fieldParentPtr("lane", lane));
        }

        /// On a pool thread: one step. Returns whether another is likely
        /// to follow at once: not after an error, a step that returned
        /// `.pending`, the end of a concurrent duplex's readable side, a
        /// sink's close or an abort.
        fn runnerRun(lane: *step.Lane) bool {
            const r = laneRunner(lane);
            const box = r.box;
            const alloc = r.arena.allocator();
            r.result = switch (r.kind) {
                .read => readWork(alloc, box),
                .write => if (writeWork(r.write.?.arena.allocator(), box, r.write.?.chunk)) nothing else |err| err,
                .poll_write => if (pollWriteWork(alloc, box)) nothing else |err| err,
                .close => if (closeWork(alloc, box)) nothing else |err| err,
                .abort => blk: {
                    abortWork(box);
                    break :blk nothing;
                },
            };
            _ = r.result catch return false;
            return switch (r.kind) {
                .read => !(read_polls and box.returned_pending[laneIndex(.read)].load(.acquire)) and
                    (!concurrent or box.produced.load(.acquire)),
                .write, .poll_write => !(write_polls and box.returned_pending[laneIndex(.write)].load(.acquire)),
                .close => duplex and !concurrent,
                .abort => false,
            };
        }

        /// On the JS thread: hands the step's outcome to its `...Done`
        /// (`ran` false: the env cancelled it before it ran).
        fn runnerDeliver(lane: *step.Lane, env: Env, ran: bool) void {
            const r = laneRunner(lane);
            const box = r.box;
            const kind = r.kind;
            // (A null reason: not even the error object could be made.)
            const outcome: step.Outcome = if (!ran)
                .{ .rejected = env.createZigError(error.AsyncWorkCancelled) catch null }
            else if (r.result) |value|
                if (kind != .read)
                    .{ .resolved = env.getUndefined() catch null }
                else if (value.toNapi(env)) |converted| .{ .resolved = converted } else |err| .{
                    .rejected = env.takeException() orelse (env.createZigError(err) catch null),
                }
            else |err|
                .{ .rejected = env.createZigError(err) catch null };
            // Freed first: the `...Done` may start the next step on this
            // lane.
            if (r.write) |w| {
                r.write = null;
                w.discard();
            }
            _ = r.arena.reset(.{ .retain_with_limit = retained_arena });
            switch (kind) {
                .read => readDone(box, env, outcome),
                .write, .poll_write => writeDone(box, env, outcome),
                .close => closeDone(box, env, outcome),
                .abort => abortDone(box, env, outcome),
            }
        }

        fn runnerHold(lane: *step.Lane, _: Env) void {
            laneRunner(lane).box.lane_jobs += 1;
        }

        fn runnerRelease(lane: *step.Lane, _: Env) void {
            const box = laneRunner(lane).box;
            box.lane_jobs -= 1;
            if (box.released) box.free();
        }

        fn stepOver(env: Env, box: *Box, lane: Lane) void {
            box.busy.remove(lane);
            if (polls and lane == .write) {
                box.closing = false;
                if (box.current_write) |w| {
                    box.current_write = null;
                    w.discard();
                }
            }
            // The next step is started while this one's side is still held:
            // starting it allocates, so it may collect, and its side may be
            // reachable only through this one (see `root`).
            schedule(env, box);
            if (!box.busy.contains(lane)) unroot(env, box, lane);
            box.release(env);
        }

        // --- JS thread: steps that wait for a wake ----------------------------

        /// Runs the step of `lane` again (it is still busy, referenced and
        /// rooted from its first attempt). If that fails, the stream fails
        /// and the step is over.
        fn rerun(env: Env, box: *Box, comptime lane: Lane) void {
            box.started_at[laneIndex(lane)] = box.hub.epochNow();
            const started = switch (lane) {
                .read => launch(env, box, .read, null),
                .write => if (box.closing) launch(env, box, .close, null) else launch(env, box, .poll_write, null),
                .abort => unreachable,
            };
            started catch |err| {
                fail(env, box, failure(env, err));
                stepOver(env, box, lane);
            };
        }

        /// The step of `lane` returned `.pending`: park it until a wake,
        /// or run it again at once if one came while it ran.
        fn park(env: Env, box: *Box, comptime lane: Lane) void {
            if (!box.hub.park(env, laneBit(lane), box.started_at[laneIndex(lane)])) return rerun(env, box, lane);
            box.parked.insert(lane);
        }

        fn unpark(env: Env, box: *Box, comptime lane: Lane) void {
            box.parked.remove(lane);
            box.hub.unpark(env, laneBit(lane));
        }

        /// A wake arrived on the JS thread: run the parked steps it is for.
        fn onWake(hub: *waker.Hub, maybe_env: ?Env) void {
            const box: *Box = @alignCast(@fieldParentPtr("hub", hub));
            hub.received();
            if (box.dead) return config.allocator.destroy(box);
            // (Released, and a lane's job still holds the memory.)
            if (box.released) return;
            const env = maybe_env orelse return;
            // (Held here: a step that fails to restart can end the others.)
            box.refs += 1;
            defer box.release(env);
            inline for (.{ Lane.read, Lane.write }) |lane| {
                if (box.parked.contains(lane) and hub.wokenSince(box.started_at[laneIndex(lane)])) {
                    unpark(env, box, lane);
                    rerun(env, box, lane);
                }
            }
        }

        /// Teardown: parked steps are over without running again (their
        /// promises have been or are settled here).
        fn unparkAll(env: Env, box: *Box, reason: c.napi_value) void {
            if (!polls) return;
            inline for (.{ Lane.read, Lane.write }) |lane| {
                if (box.parked.contains(lane)) {
                    unpark(env, box, lane);
                    switch (lane) {
                        .read => settle(env, box, .pull, .resolved, null),
                        .write => settle(env, box, if (box.closing) .close else .write, .rejected, reason),
                        .abort => unreachable,
                    }
                    stepOver(env, box, lane);
                }
            }
        }

        /// While a step runs, the side whose promise it will settle is
        /// held strongly. Whoever awaits that stream (a reader, a writer,
        /// a pipeline) may be reachable only through it, and must not be
        /// collected mid-step; with no step in flight the stream is held
        /// weakly again, so an abandoned one is collectable. (The abort
        /// step settles `napi_deferred`s, which are roots of their own.)
        fn root(env: Env, box: *Box, lane: Lane) void {
            if (box.rooted.contains(lane)) return;
            const ref = rootOf(box, lane) orelse return;
            if (derefWeak(env, ref) == null) return;
            if (c.napi_reference_ref(env.raw, ref, null) == .ok) box.rooted.insert(lane);
        }

        fn unroot(env: Env, box: *Box, lane: Lane) void {
            if (!box.rooted.contains(lane)) return;
            box.rooted.remove(lane);
            _ = c.napi_reference_unref(env.raw, rootOf(box, lane).?, null);
        }

        fn rootOf(box: *Box, lane: Lane) ?c.napi_ref {
            return switch (lane) {
                .read => box.source_object,
                .write => box.sink_object,
                .abort => null,
            };
        }

        fn readDone(box: *Box, env: Env, outcome: step.Outcome) void {
            if (read_polls and outcome == .resolved and box.returned_pending[laneIndex(.read)].load(.acquire) and
                !box.readable_done and !box.aborted and !box.errored)
            {
                // Not over: it waits for a wake.
                return park(env, box, .read);
            }
            defer stepOver(env, box, .read);
            switch (outcome) {
                .rejected => |reason| return fail(env, box, reason),
                .resolved => |item| {
                    if (box.readable_done) return settle(env, box, .pull, .resolved, null);
                    if (box.produced.load(.acquire)) {
                        controllerCall(env, box.readable_controller, "enqueue", item) catch |err| return fail(env, box, failure(env, err));
                        settle(env, box, .pull, .resolved, null);
                    } else if (read_polls and box.returned_pending[laneIndex(.read)].load(.acquire)) {
                        // Pending, but the stream was torn down meanwhile
                        // (which settled the pull).
                        settle(env, box, .pull, .resolved, null);
                    } else if (concurrent or box.input_closed) {
                        // (A concurrent duplex's writable side carries on.)
                        box.readable_done = true;
                        controllerCall(env, box.readable_controller, "close", null) catch {};
                        settle(env, box, .pull, .resolved, null);
                    } else {
                        // Keep the pull pending until there is new input.
                        box.starved = true;
                    }
                },
            }
        }

        fn writeDone(box: *Box, env: Env, outcome: step.Outcome) void {
            const again = write_polls and outcome == .resolved and box.returned_pending[laneIndex(.write)].load(.acquire);
            // Not over: it waits for a wake.
            if (again and !over(box)) return park(env, box, .write);
            defer stepOver(env, box, .write);
            // The stream was torn down while the write ran: whatever made
            // it give up (`abort` waking it, say), it was cancelled.
            if (again or (outcome == .rejected and box.torn_down)) {
                return settle(env, box, .write, .rejected, teardownReason(env, box));
            }
            switch (outcome) {
                .resolved => {
                    box.starved = false;
                    settle(env, box, .write, .resolved, null);
                },
                .rejected => |reason| fail(env, box, reason),
            }
        }

        fn closeDone(box: *Box, env: Env, outcome: step.Outcome) void {
            const again = close_polls and outcome == .resolved and box.returned_pending[laneIndex(.write)].load(.acquire);
            if (again and !over(box)) return park(env, box, .write);
            defer stepOver(env, box, .write);
            if (again or (outcome == .rejected and box.torn_down)) {
                return settle(env, box, .close, .rejected, teardownReason(env, box));
            }
            switch (outcome) {
                .resolved => {
                    box.input_closed = true;
                    box.starved = false;
                    settle(env, box, .close, .resolved, null);
                },
                .rejected => |reason| fail(env, box, reason),
            }
        }

        fn abortDone(box: *Box, env: Env, _: step.Outcome) void {
            defer stepOver(env, box, .abort);
            for (box.abort.items) |deferred| _ = c.napi_resolve_deferred(env.raw, deferred, env.getUndefined() catch null);
            box.abort.clearRetainingCapacity();
        }

        /// Whether the stream is ending: no step parks any more.
        fn over(box: *Box) bool {
            return box.torn_down or box.aborted or box.errored;
        }

        /// Records why the stream is ending (the first reason wins).
        fn tearDown(env: Env, box: *Box, reason: c.napi_value) void {
            if (box.torn_down) return;
            box.torn_down = true;
            const value = reason orelse (env.getUndefined() catch return);
            box.reason = step.Held.init(env, value) catch null;
        }

        /// What a write or close cut short by the teardown is rejected with.
        fn teardownReason(env: Env, box: *Box) c.napi_value {
            if (box.reason) |held| {
                if (held.get(env)) |value| return value else |_| {}
            }
            return failure(env, error.Aborted);
        }

        /// An error on either side errors both.
        fn fail(env: Env, box: *Box, reason: c.napi_value) void {
            box.errored = true;
            // (A step that fails after a teardown failed because of it.)
            const why = if (box.torn_down) teardownReason(env, box) else reason orelse (env.createZigError(error.StreamFailed) catch null);
            tearDown(env, box, why);
            if (!box.readable_done) {
                box.readable_done = true;
                controllerCall(env, box.readable_controller, "error", why) catch {};
            }
            settle(env, box, .pull, .resolved, null);
            if (box.write) |w| {
                box.write = null;
                w.discard();
            }
            settle(env, box, .write, .rejected, why);
            settle(env, box, .close, .rejected, why);
            controllerCall(env, box.writable_controller, "error", why) catch {};
            // The step still running on the other side may be waiting for
            // this one.
            if (concurrent) abortNow(box);
            unparkAll(env, box, why);
        }

        /// A concurrent duplex's teardown: `T.abort` on the JS thread,
        /// once, possibly while steps are running (it makes them return).
        /// Nothing is scheduled after it.
        fn abortNow(box: *Box) void {
            if (box.aborted) return;
            box.aborted = true;
            if (@hasDecl(T, "abort")) box.state.abort();
        }

        fn failure(env: Env, err: anyerror) c.napi_value {
            return env.takeException() orelse (env.createZigError(err) catch null);
        }

        /// A new promise whose resolving functions are kept in `slot` (on
        /// `owner`, the underlying object - `this` of the callback).
        fn wait(env: Env, box: *Box, owner: c.napi_value, slot: Slot) Error!c.napi_value {
            const Capture = struct {
                env: Env,
                owner: c.napi_value,
                key: [:0]const u8,
                status: c.napi_status = .generic_failure,

                fn executor(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
                    var argv: [2]c.napi_value = .{ null, null };
                    var argc: usize = 2;
                    var data: ?*anyopaque = null;
                    if (c.napi_get_cb_info(raw_env, info, &argc, &argv, null, &data) != .ok) return null;
                    const capture: *@This() = @ptrCast(@alignCast(data.?));
                    // Stored right away: these handles die with this call.
                    var pair: c.napi_value = null;
                    capture.status = c.napi_create_array_with_length(raw_env, 2, &pair);
                    if (capture.status != .ok) return null;
                    for (argv, 0..) |function, i| {
                        capture.status = c.napi_set_element(raw_env, pair, @intCast(i), function);
                        if (capture.status != .ok) return null;
                    }
                    capture.status = c.napi_set_named_property(raw_env, capture.owner, capture.key.ptr, pair);
                    return null;
                }
            };
            var capture: Capture = .{ .env = env, .owner = owner, .key = slot.key() };
            var executor: c.napi_value = null;
            try env.check(c.napi_create_function(env.raw, "executor", 8, &Capture.executor, &capture, &executor));
            const global: Value = .{ .env = env, .raw = try env.getGlobal() };
            const promise_ctor = try global.get("Promise");
            var promise: c.napi_value = null;
            try env.check(c.napi_new_instance(env.raw, promise_ctor.raw, 1, &[_]c.napi_value{executor}, &promise));
            try env.check(capture.status);
            box.pending.insert(slot);
            return promise;
        }

        /// Settles the promise waiting in `slot`, if any (and if anyone can
        /// still observe it).
        fn settle(env: Env, box: *Box, slot: Slot, how: std.meta.Tag(step.Outcome), value: c.napi_value) void {
            if (!box.pending.contains(slot)) return;
            box.pending.remove(slot);
            const owner = derefWeak(env, slot.owner(box)) orelse return;
            var pair: c.napi_value = null;
            if (c.napi_get_named_property(env.raw, owner, slot.key().ptr, &pair) != .ok) return;
            var function: c.napi_value = null;
            if (c.napi_get_element(env.raw, pair, if (how == .resolved) 0 else 1, &function) != .ok) return;
            const undefined_value = env.getUndefined() catch return;
            _ = c.napi_set_named_property(env.raw, owner, slot.key().ptr, undefined_value);
            var ignored: c.napi_value = null;
            const argv = [_]c.napi_value{value orelse undefined_value};
            if (c.napi_call_function(env.raw, undefined_value, function, 1, &argv, &ignored) != .ok) _ = env.takeException();
        }

        /// `controller[method](arg)`; an exception it throws is returned
        /// as an error and cleared.
        fn controllerCall(env: Env, controller: c.napi_ref, comptime method: [:0]const u8, arg: ?c.napi_value) Error!void {
            if (controller == null) return;
            const object = derefWeak(env, controller) orelse return;
            const target: Value = .{ .env = env, .raw = object };
            const function = try target.get(method);
            var ignored: c.napi_value = null;
            const argv = [_]c.napi_value{arg orelse try env.getUndefined()};
            const status = c.napi_call_function(env.raw, object, function.raw, if (arg == null) 0 else 1, &argv, &ignored);
            if (status != .ok) {
                _ = env.takeException();
                return error.PendingException;
            }
        }

        // --- JS thread: the underlying sink and source ------------------------

        const Callbacks = struct {
            const Call = struct { box: *Box, this: c.napi_value };

            fn receiver(env: Env, info: c.napi_callback_info, tag: *const c.napi_type_tag, args: []c.napi_value) Error!Call {
                var this: c.napi_value = null;
                var argc: usize = args.len;
                try env.check(c.napi_get_cb_info(env.raw, info, &argc, args.ptr, &this, null));
                for (args[@min(argc, args.len)..]) |*arg| arg.* = try env.getUndefined();
                var tagged = false;
                if (c.napi_check_object_type_tag(env.raw, this, tag, &tagged) != .ok or !tagged) {
                    return env.throw(.type_error, "called on an incompatible receiver", .{});
                }
                var raw: ?*anyopaque = null;
                try env.check(c.napi_unwrap(env.raw, this, &raw));
                return .{ .box = @ptrCast(@alignCast(raw.?)), .this = this };
            }

            fn wrap(comptime body: fn (Env, c.napi_callback_info) Error!c.napi_value) c.napi_callback {
                return &struct {
                    fn cb(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
                        const env: Env = .{ .raw = raw_env };
                        return body(env, info) catch |err| {
                            env.throwZigError(err);
                            return null;
                        };
                    }
                }.cb;
            }

            fn resolved(env: Env) Error!c.napi_value {
                var deferred: c.napi_deferred = null;
                var promise: c.napi_value = null;
                try env.check(c.napi_create_promise(env.raw, &deferred, &promise));
                try env.check(c.napi_resolve_deferred(env.raw, deferred, try env.getUndefined()));
                return promise;
            }

            /// A weak reference: the controller holds the stream, which
            /// holds the underlying object, which must stay collectable.
            fn keep(env: Env, slot: *c.napi_ref, value: c.napi_value) Error!void {
                if (slot.* != null) return;
                try env.check(c.napi_create_reference(env.raw, value, 0, slot));
            }

            const writableStart = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const call = try receiver(env, info, &sink_tag, &args);
                    try keep(env, &call.box.writable_controller, args[0]);
                    if (watches_signal) try watchSignal(env, call.this, args[0]);
                    return env.getUndefined();
                }
            }.f);

            /// Whether the writable side reacts to `writer.abort()` at once
            /// rather than after the write or close in flight: the streams
            /// only call the sink's `abort` once that is over, but a parked
            /// step only ends when woken, and a concurrent duplex's blocked
            /// write only when `abort` wakes it.
            const watches_signal = polls or concurrent;

            /// `controller.signal.addEventListener('abort',
            /// signalAbort.bind(sink, signal))`, where the host has the
            /// signal (the WHATWG streams abort it as `abort()` is called).
            fn watchSignal(env: Env, sink: c.napi_value, controller: c.napi_value) Error!void {
                const signal = try (Value{ .env = env, .raw = controller }).get("signal");
                if (try signal.typeOf() != .object) return;
                const add = try signal.get("addEventListener");
                if (try add.typeOf() != .function) return;
                var listener: c.napi_value = null;
                try env.check(c.napi_create_function(env.raw, "onAbort", 7, signalAbort, null, &listener));
                const bind = try (Value{ .env = env, .raw = listener }).get("bind");
                var bound: c.napi_value = null;
                try env.check(c.napi_call_function(env.raw, listener, bind.raw, 2, &[_]c.napi_value{ sink, signal.raw }, &bound));
                var ignored: c.napi_value = null;
                const event = try env.createString("abort");
                try env.check(c.napi_call_function(env.raw, signal.raw, add.raw, 2, &[_]c.napi_value{ event, bound }, &ignored));
            }

            /// The writable side's signal was aborted: `writer.abort(reason)`
            /// was called, and the sink's `abort` follows once the write or
            /// close in flight is over.
            const signalAbort = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const box = (try receiver(env, info, &sink_tag, &args)).box;
                    const reason = try (Value{ .env = env, .raw = args[0] }).get("reason");
                    if (!over(box)) abortWritable(env, box, reason.raw);
                    return env.getUndefined();
                }
            }.f);

            /// The writable side is aborted: the readable side errors too,
            /// a concurrent duplex is torn down at once, and a parked step
            /// ends (in a sink, before the sink's `abort` step can run).
            fn abortWritable(env: Env, box: *Box, reason: c.napi_value) void {
                tearDown(env, box, reason);
                if (!box.readable_done) {
                    box.readable_done = true;
                    controllerCall(env, box.readable_controller, "error", reason) catch {};
                }
                settle(env, box, .pull, .resolved, null);
                if (concurrent) abortNow(box);
                unparkAll(env, box, reason);
            }

            const write = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const call = try receiver(env, info, &sink_tag, &args);
                    const box = call.box;
                    // (The stream itself never overlaps writes.)
                    if (box.pending.contains(.write) or box.pending.contains(.close)) {
                        return env.throw(.@"error", "write() while another write is in progress", .{});
                    }
                    const arena = try config.allocator.create(ArenaAllocator);
                    arena.* = .init(config.allocator);
                    errdefer {
                        arena.deinit();
                        config.allocator.destroy(arena);
                    }
                    const chunk = try convert.fromJs(In, env, args[0], arena.allocator());
                    const promise = try wait(env, box, call.this, .write);
                    box.write = .{ .arena = arena, .chunk = chunk };
                    schedule(env, box);
                    return promise;
                }
            }.f);

            const close = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [0]c.napi_value = undefined;
                    const call = try receiver(env, info, &sink_tag, &args);
                    if (call.box.pending.contains(.close)) return env.throw(.@"error", "close() called twice", .{});
                    const promise = try wait(env, call.box, call.this, .close);
                    schedule(env, call.box);
                    return promise;
                }
            }.f);

            /// Writable `abort(reason)`; the readable side errors too.
            const abort = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const box = (try receiver(env, info, &sink_tag, &args)).box;
                    abortWritable(env, box, args[0]);
                    if (concurrent) return resolved(env);
                    return abortWith(env, box);
                }
            }.f);

            const readableStart = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const call = try receiver(env, info, &source_tag, &args);
                    try keep(env, &call.box.readable_controller, args[0]);
                    return env.getUndefined();
                }
            }.f);

            const pull = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const call = try receiver(env, info, &source_tag, &args);
                    const box = call.box;
                    if (box.pending.contains(.pull)) return env.throw(.@"error", "pull() while another pull is in progress", .{});
                    if (box.readable_done) return resolved(env);
                    const promise = try wait(env, box, call.this, .pull);
                    schedule(env, box);
                    return promise;
                }
            }.f);

            /// Readable `cancel(reason)`; the writable side errors too.
            const cancel = wrap(struct {
                fn f(env: Env, info: c.napi_callback_info) Error!c.napi_value {
                    var args: [1]c.napi_value = undefined;
                    const box = (try receiver(env, info, &source_tag, &args)).box;
                    tearDown(env, box, args[0]);
                    box.readable_done = true;
                    settle(env, box, .pull, .resolved, null);
                    if (box.write) |w| {
                        box.write = null;
                        w.discard();
                        settle(env, box, .write, .rejected, args[0]);
                    }
                    controllerCall(env, box.writable_controller, "error", args[0]) catch {};
                    if (concurrent) {
                        abortNow(box);
                        unparkAll(env, box, args[0]);
                        return resolved(env);
                    }
                    return abortWith(env, box);
                }
            }.f);

            /// Runs `T.abort` (once, after any step in flight) and resolves
            /// when it is over; without one, resolves at once.
            fn abortWith(env: Env, box: *Box) Error!c.napi_value {
                if (!@hasDecl(T, "abort") or box.aborted) return resolved(env);
                var deferred: c.napi_deferred = null;
                var promise: c.napi_value = null;
                try env.check(c.napi_create_promise(env.raw, &deferred, &promise));
                try box.abort.append(config.allocator, deferred);
                schedule(env, box);
                return promise;
            }
        };
    };
}
