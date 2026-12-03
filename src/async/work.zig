//! `Async(T)`: run Zig code on the libuv thread pool and hand the result to
//! JS as a `Promise<T>`.
//!
//!     fn fibWork(n: u32) u64 { ... }                 // runs on a worker thread
//!
//!     pub fn fib(n: u32) napi.Async(u64) {           // runs on the JS thread
//!         return .spawn(fibWork, .{n});
//!     }
//!
//! The work function may return `T` or `!T` (an error rejects the promise)
//! and may take a leading `std.mem.Allocator` parameter. That allocator is
//! the call's arena: it also owns the decoded JS arguments (strings, slices)
//! and lives until the promise settles, so arguments can be passed straight
//! through and results can be allocated from it.
//!
//! The work function must not touch JS values: no `Env`, `Value`, `Function`.
//!
//! ## Cancellation
//!
//!     fn searchWork(token: napi.CancelToken, haystack: []const u8) !usize {
//!         for (haystack, 0..) |byte, i| {
//!             if (i % 4096 == 0 and token.isCancelled()) return error.Cancelled;
//!             ...
//!         }
//!     }
//!
//!     pub fn search(haystack: []const u8, signal: ?napi.AbortSignal) napi.Async(usize) {
//!         return napi.Async(usize).spawn(searchWork, .{haystack}).cancelOn(signal);
//!     }
//!
//! When the signal aborts, the promise rejects with `signal.reason`. A task
//! still waiting in the queue never runs; a running one can poll its
//! `CancelToken` (a leading parameter, like the allocator) to stop early.
//!
//! ## Waiting without a thread (`napi.Poll`)
//!
//!     fn nextJobWork(waker: napi.Waker, queue: *JobQueue) !napi.Poll(Job) {
//!         queue.mutex.lock(); defer queue.mutex.unlock();
//!         if (queue.pop()) |job| return .{ .ready = job };
//!         queue.waiter = waker;                 // whoever pushes calls waiter.wake()
//!         return .pending;
//!     }
//!
//!     pub fn nextJob(signal: ?napi.AbortSignal) napi.Async(Job) {
//!         return napi.Async(Job).spawn(nextJobWork, .{&queue}).cancelOn(signal);
//!     }
//!
//! A work function that takes a `napi.Waker` (injected like the allocator)
//! and returns `napi.Poll(T)` (or `!napi.Poll(T)`) may return `.pending`
//! when it has to wait for something outside - a message, a device, another
//! thread - after arranging for `waker.wake()` to be called, from any
//! thread, once it may be able to finish. Its pool thread is then free for
//! other tasks; the work function runs again (with the same arguments and
//! arena) after a wake, so any number of tasks can wait at once whatever
//! the size of the pool. A wake that comes while it is still running is
//! not lost: it runs again at once. Spurious wakes are harmless (return
//! `.pending` again).
//!
//! A parked task keeps the process alive, like a pending socket read.
//! Aborting its signal ends it at once, without running it again: the
//! promise rejects with `signal.reason`. The arena lives until the promise
//! settles, across every run. The waker may be called at any time while the
//! JS environment lives, even after the task has settled (a late wake is
//! ignored), so it can stay registered with whatever calls it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const wasm_pool = @import("wasm_pool.zig");
const waker = @import("waker.zig");
const Waker = waker.Waker;
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const Value = @import("../core/value.zig").Value;

/// A JS `AbortSignal` (`AbortController.signal`, `AbortSignal.timeout(ms)`).
pub const AbortSignal = struct {
    env: Env,
    raw: c.napi_value,

    pub const napi_ts = .{ .literal = "AbortSignal" };

    /// Converting from JS never allocates (see `napi.Function.call`).
    pub const napi_no_arena = true;

    pub fn fromNapi(env: Env, raw: c.napi_value, _: Allocator) Error!AbortSignal {
        const signal: Value = .{ .env = env, .raw = raw };
        if (try env.typeOf(raw) == .object and
            try (try signal.get("aborted")).typeOf() == .boolean and
            try (try signal.get("addEventListener")).typeOf() == .function)
        {
            return .{ .env = env, .raw = raw };
        }
        return env.throw(.type_error, "expected an AbortSignal", .{});
    }

    pub fn toNapi(self: AbortSignal, _: Env) Error!c.napi_value {
        return self.raw;
    }

    pub fn isAborted(self: AbortSignal) Error!bool {
        const signal: Value = .{ .env = self.env, .raw = self.raw };
        return (try signal.get("aborted")).as(bool, undefined);
    }
};

/// Lets a work function running on a worker thread see that its task was
/// cancelled. Declare it as a leading parameter of the work function.
pub const CancelToken = struct {
    flag: *const std.atomic.Value(bool),

    pub fn isCancelled(self: CancelToken) bool {
        return self.flag.load(.acquire);
    }
};

pub fn isAsync(comptime T: type) bool {
    return convert.hasHook(T, "napi_async_result");
}

/// Type-erased part of a queued task.
pub const Task = struct {
    vtable: *const VTable,
    arena: ?*ArenaAllocator = null,
    deferred: c.napi_deferred = null,
    work: c.napi_async_work = null,
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Only valid between `cancelOn` and `start` (the same native call).
    pending_signal: c.napi_value = null,
    /// An `Error` made as the task started (1.10): the JS frames of the
    /// call, for a rejection that has none of its own (see `withCallerStack`).
    caller_stack: c.napi_ref = null,
    /// The rejection is a Zig error of the work function, made by `settle`.
    zig_error: bool = false,
    signal_ref: c.napi_ref = null,
    listener_ref: c.napi_ref = null,
    /// Threaded WebAssembly only: how the task's thread reports back.
    wasm_notify: c.napi_threadsafe_function = null,
    /// Set by `startNative`: native code receives the outcome instead of a
    /// promise (internal; see `step.zig`).
    native_done: ?*const fn (context: *anyopaque, env: Env, settlement: Settlement) void = null,
    native_context: *anyopaque = undefined,
    pool_node: wasm_pool.Node = .{ .run = undefined },

    // A work function that returns `napi.Poll` (see "Waiting without a
    // thread" above):
    /// Its waker, from the env's pool; set by `launch`.
    hub: ?*TaskHub = null,
    /// The epoch the current run started at (JS thread).
    started_at: u32 = 0,
    /// Set by a run that returned `.pending` (read on the JS thread once
    /// the run is over).
    returned_pending: std.atomic.Value(bool) = .init(false),
    /// The task returned `.pending` and waits for a wake: nothing of it is
    /// queued or running (JS thread).
    parked: bool = false,

    pub const VTable = struct {
        /// Worker thread: run the user function and store its result.
        execute: *const fn (task: *Task) void,
        /// JS thread: convert the stored result. An error result becomes
        /// `.rejected`; a conversion failure is returned as an error.
        settle: *const fn (task: *Task, env: Env) Error!Settlement,
        /// JS thread: the task was aborted after its work function
        /// produced a result, which will never be converted: release what
        /// it owns (1.13; `convert.discard`).
        discard: *const fn (task: *Task, env: Env) void,
        destroy: *const fn (task: *Task) void,
        /// The work function returns `napi.Poll` and takes a `Waker`.
        polls: bool = false,
    };

    pub const Settlement = union(enum) { resolved: c.napi_value, rejected: c.napi_value };

    /// `signal.addEventListener('abort', listener)`: the listener cancels
    /// the task; it is removed again when the task completes.
    fn listen(task: *Task, env: Env, signal: c.napi_value) Error!void {
        var listener: c.napi_value = null;
        try env.check(c.napi_create_function(env.raw, "abort", 5, &abortCallback, task, &listener));
        const target: Value = .{ .env = env, .raw = signal };
        _ = try (try target.get("addEventListener")).call(target, .{ @as([]const u8, "abort"), Value{ .env = env, .raw = listener } });
        try env.check(c.napi_create_reference(env.raw, signal, 1, &task.signal_ref));
        try env.check(c.napi_create_reference(env.raw, listener, 1, &task.listener_ref));
    }

    fn unlisten(task: *Task, env: Env) void {
        defer {
            if (task.signal_ref != null) _ = c.napi_delete_reference(env.raw, task.signal_ref);
            if (task.listener_ref != null) _ = c.napi_delete_reference(env.raw, task.listener_ref);
            task.signal_ref = null;
            task.listener_ref = null;
        }
        if (task.signal_ref == null or task.listener_ref == null) return;
        var signal: c.napi_value = null;
        var listener: c.napi_value = null;
        if (c.napi_get_reference_value(env.raw, task.signal_ref, &signal) != .ok) return;
        if (c.napi_get_reference_value(env.raw, task.listener_ref, &listener) != .ok) return;
        const target: Value = .{ .env = env, .raw = signal };
        const remove = target.get("removeEventListener") catch return;
        _ = remove.call(target, .{ @as([]const u8, "abort"), Value{ .env = env, .raw = listener } }) catch {};
    }

    fn abortCallback(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
        var data: ?*anyopaque = null;
        if (c.napi_get_cb_info(raw_env, info, null, null, null, &data) != .ok) return null;
        const task: *Task = @ptrCast(@alignCast(data.?));
        task.cancelled.store(true, .release);
        if (task.parked) {
            // Waiting for a wake: nothing runs it any more, so it ends here
            // (with `signal.reason`).
            task.parked = false;
            task.hub.?.hub.unpark(.{ .raw = raw_env }, lane_bit);
            completeCallback(raw_env, .ok, task);
            return null;
        }
        // Succeeds only while the work is still queued; a running work
        // function finds out through its CancelToken.
        if (task.work != null) _ = c.napi_cancel_async_work(raw_env, task.work);
        if (config.wasm_threads and wasm_pool.cancel(&task.pool_node)) {
            // Still queued: no pool thread will ever see it, so settle it
            // here (this is the JS thread).
            const notify = task.wasm_notify;
            completeCallback(raw_env, .ok, task);
            _ = c.napi_release_threadsafe_function(notify, .release);
        }
        return null;
    }

    /// What a cancelled task rejects with: `signal.reason`.
    fn abortReason(task: *Task, env: Env) Error!c.napi_value {
        if (task.signal_ref != null) {
            var signal: c.napi_value = null;
            try env.check(c.napi_get_reference_value(env.raw, task.signal_ref, &signal));
            const reason = try (Value{ .env = env, .raw = signal }).get("reason");
            if (try reason.typeOf() != .undefined) return reason.raw;
        }
        return env.createZigError(error.Aborted);
    }

    fn deinit(task: *Task, env: Env) void {
        task.unlisten(env);
        task.free(env);
    }

    /// `deinit` without calling into JS (at env teardown).
    fn free(task: *Task, env: Env) void {
        if (task.signal_ref != null) _ = c.napi_delete_reference(env.raw, task.signal_ref);
        if (task.listener_ref != null) _ = c.napi_delete_reference(env.raw, task.listener_ref);
        if (task.caller_stack != null) _ = c.napi_delete_reference(env.raw, task.caller_stack);
        task.signal_ref = null;
        task.listener_ref = null;
        task.caller_stack = null;
        if (task.work != null) _ = c.napi_delete_async_work(env.raw, task.work);
        if (task.hub) |hub| hub.release(env, task);
        const arena = task.arena;
        task.vtable.destroy(task);
        if (arena) |a| {
            a.deinit();
            config.allocator.destroy(a);
        }
    }

    /// Queues the task's first run (with its waker, if it polls). On
    /// failure nothing was queued.
    fn launch(task: *Task, env: Env) Error!void {
        if (task.vtable.polls) task.hub = try TaskHub.acquire(env, task);
        try task.run(env);
    }

    /// Queues one run of the work function.
    fn run(task: *Task, env: Env) Error!void {
        if (task.hub) |hub| task.started_at = hub.hub.epochNow();
        if (config.wasm_threads) return task.startOnWasmPool(env);
        const name = try env.createString("napi-zig:async");
        try env.check(c.napi_create_async_work(env.raw, null, name, &Task.executeCallback, &Task.completeCallback, task, &task.work));
        errdefer {
            _ = c.napi_delete_async_work(env.raw, task.work);
            task.work = null;
        }
        try env.check(c.napi_queue_async_work(env.raw, task.work));
    }

    /// The run that just ended returned `.pending`: wait for a wake, or run
    /// again at once if one came while it ran.
    fn parkOrRerun(task: *Task, env: Env) void {
        if (task.work != null) {
            _ = c.napi_delete_async_work(env.raw, task.work);
            task.work = null;
        }
        if (task.hub.?.hub.park(env, lane_bit, task.started_at)) {
            task.parked = true;
        } else {
            task.rerun(env);
        }
    }

    fn rerun(task: *Task, env: Env) void {
        task.run(env) catch |err| {
            const reason = env.takeException() orelse (env.createZigError(err) catch null);
            task.finish(env, .{ .rejected = reason });
        };
    }

    // --- threaded WebAssembly ----------------------------------------------
    // emnapi's thread pool lives in a C library that needs a libc with
    // pthreads, which Zig's wasi-libc does not have. There tasks run on
    // napi-zig's own pool (wasm_pool.zig) and report back through a
    // thread-safe function - the one emnapi primitive that crosses threads
    // without C.

    fn startOnWasmPool(task: *Task, env: Env) Error!void {
        const name = try env.createString("napi-zig:async");
        try env.check(c.napi_create_threadsafe_function(env.raw, null, null, name, 0, 1, null, null, task, &wasmComplete, &task.wasm_notify));
        task.pool_node = .{ .run = &wasmRun };
        wasm_pool.submit(&task.pool_node) catch {
            _ = c.napi_release_threadsafe_function(task.wasm_notify, .abort);
            task.wasm_notify = null;
            return env.throw(.@"error", "could not start a thread for the async task", .{});
        };
    }

    /// On a pool thread.
    fn wasmRun(node: *wasm_pool.Node) void {
        const task: *Task = @alignCast(@fieldParentPtr("pool_node", node));
        if (!task.cancelled.load(.acquire)) task.vtable.execute(task);
        _ = c.napi_call_threadsafe_function(task.wasm_notify, null, .blocking);
    }

    /// On the JS thread, after the pool thread is done with the task.
    fn wasmComplete(raw_env: c.napi_env, _: c.napi_value, context: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const task: *Task = @ptrCast(@alignCast(context.?));
        const notify = task.wasm_notify;
        // (raw_env is null if the env is going away: nothing to settle then.)
        if (raw_env != null) completeCallback(raw_env, .ok, task);
        _ = c.napi_release_threadsafe_function(notify, .release);
    }

    fn executeCallback(_: c.napi_env, data: ?*anyopaque) callconv(.c) void {
        const task: *Task = @ptrCast(@alignCast(data.?));
        task.vtable.execute(task);
    }

    fn completeCallback(raw_env: c.napi_env, status: c.napi_status, data: ?*anyopaque) callconv(.c) void {
        const env: Env = .{ .raw = raw_env };
        const task: *Task = @ptrCast(@alignCast(data.?));
        if (status == .ok and task.returned_pending.load(.acquire) and !task.cancelled.load(.acquire)) {
            task.returned_pending.store(false, .monotonic);
            return task.parkOrRerun(env);
        }
        // (A null rejection: not even the error object could be created.)
        const settlement: Task.Settlement = if (task.cancelled.load(.acquire)) blk: {
            // Aborted, but the work may have run to the end before it saw
            // the signal: its result is dropped, not converted, so what it
            // owns is released here (1.13).
            if (status == .ok) task.vtable.discard(task, env);
            break :blk .{ .rejected = task.abortReason(env) catch null };
        } else if (status != .ok)
            .{ .rejected = env.createZigError(error.AsyncWorkCancelled) catch null }
        else
            // (A result that fails to convert is not discarded here: the
            // conversion consumes it either way, releasing what it did not
            // hand to JS - the rest of a struct, tuple, array or slice, a
            // class instance or iterator not yet wrapped (1.23) - and a
            // `toNapi` hook of your own must do the same.)
            task.vtable.settle(task, env) catch |err| .{
                .rejected = env.takeException() orelse (env.createZigError(err) catch null),
            };
        task.finish(env, settlement);
    }

    /// Hands the outcome over and frees the task.
    fn finish(task: *Task, env: Env, settlement: Settlement) void {
        defer task.deinit(env);
        if (task.native_done) |done| return done(task.native_context, env, settlement);
        if (settlement == .rejected and settlement.rejected == null) return;
        _ = switch (settlement) {
            .resolved => |v| c.napi_resolve_deferred(env.raw, task.deferred, v),
            .rejected => |v| c.napi_reject_deferred(env.raw, task.deferred, task.withCallerStack(env, v)),
        };
    }

    /// Records the JS frames of the call that starts the task: an `Error`
    /// whose stack trace the engine captures now and formats only if it is
    /// read, which `withCallerStack` does only for a rejection. Capturing
    /// costs a few microseconds per task on V8 (about 4.5 us in a loop of
    /// trivial tasks, against 14 us for the task itself), so it is off unless
    /// a root file turns it on: `pub const napi_async_stack_traces = true;`.
    fn captureCallerStack(task: *Task, env: Env) Error!void {
        var err: c.napi_value = null;
        try env.check(c.napi_create_error(env.raw, null, try env.createString(""), &err));
        try env.check(c.napi_create_reference(env.raw, err, 1, &task.caller_stack));
    }

    /// A task settles from the event loop, with no JS on the stack, so an
    /// error made then (a Zig error, an exception thrown while converting
    /// the result) has no frames: it gets those of the call that started
    /// the task, so that the rejection says where it came from. An error
    /// that has frames of its own - thrown by JS, such as the value of a
    /// `napi.Outcome` or `signal.reason` - is left alone. On WebAssembly
    /// every error has frames (emnapi makes them in JS), so there only a
    /// Zig error of the work function gets the caller's. Best effort: on
    /// any failure the rejection goes out as it is.
    fn withCallerStack(task: *Task, env: Env, rejection: c.napi_value) c.napi_value {
        if (task.caller_stack == null) return rejection;
        if (config.is_wasm and !task.zig_error) return rejection;
        var is_error = false;
        if (c.napi_is_error(env.raw, rejection, &is_error) != .ok or !is_error) return rejection;
        const arena = (task.arena orelse return rejection).allocator();
        attachStack(env, arena, rejection, task.caller_stack) catch {
            _ = env.takeException();
        };
        return rejection;
    }

    fn attachStack(env: Env, arena: Allocator, rejection: c.napi_value, caller_ref: c.napi_ref) !void {
        const err: Value = .{ .env = env, .raw = rejection };
        const own_value = try err.get("stack");
        const own = switch (try own_value.typeOf()) {
            .string => try own_value.as([]const u8, arena),
            .undefined => "",
            else => return,
        };
        var caller_raw: c.napi_value = null;
        try env.check(c.napi_get_reference_value(env.raw, caller_ref, &caller_raw));
        const caller_value = try (Value{ .env = env, .raw = caller_raw }).get("stack");
        if (try caller_value.typeOf() != .string) return;
        const caller = try caller_value.as([]const u8, arena);
        // V8 starts a stack with the error's `toString()` ("Error" for the
        // capture), then "\n    at ..." frames; Bun writes the same for
        // errors made through Node-API, but no `stack` at all for one made
        // with no JS running. JavaScriptCore's own stacks (Bun running
        // emnapi) are frames only, "fn@file:line:column".
        const v8_style = std.mem.startsWith(u8, caller, "Error\n");
        if (!config.is_wasm) {
            // Natively, an error made as the task settles has no frames.
            if (!v8_style or std.mem.indexOf(u8, own, "\n    at ") != null) return;
        } else if (!v8_style) {
            return err.set("stack", caller);
        }
        var header: c.napi_value = null;
        try env.check(c.napi_coerce_to_string(env.raw, rejection, &header));
        const text = try (Value{ .env = env, .raw = header }).as([]const u8, arena);
        try err.set("stack", try std.mem.concat(arena, u8, &.{ text, caller["Error".len..] }));
    }
};

/// A polling task's bit in its hub.
const lane_bit: u32 = 1;

/// The wake state of a task whose work function polls. Unlike a stream's,
/// a task's waker has no `deinit` to say when it is no longer called, so
/// hubs are pooled per env, reused from task to task and never freed: a
/// late wake lands on a free hub (and is ignored) or on another task's (a
/// spurious wake, which `Poll` allows) - or, once the env has gone, on a
/// hub with nothing parked, which does nothing.
pub const TaskHub = struct {
    hub: waker.Hub,
    /// The task using it, if any.
    task: ?*Task = null,

    /// Per env, in `InstanceData` (JS thread only).
    pub const Pool = struct {
        free: std.ArrayList(*TaskHub) = .empty,
        /// Every hub of the env (`free` has room for all of them).
        all: std.ArrayList(*TaskHub) = .empty,

        /// At env teardown: a parked task can no longer be woken, so it
        /// is freed. The hubs stay (a few bytes per task that ever waited
        /// at the same time), so that a late wake is still harmless.
        pub fn deinit(pool: *Pool, env: Env) void {
            for (pool.all.items) |th| {
                if (th.task) |task| {
                    if (task.parked) {
                        task.parked = false;
                        th.task = null;
                        task.hub = null;
                        task.free(env);
                    }
                }
                // Nothing parked: `wake` only bumps the epoch now.
                th.hub.parked.store(0, .seq_cst);
            }
            pool.all.deinit(config.allocator);
            pool.free.deinit(config.allocator);
        }
    };

    fn acquire(env: Env, task: *Task) Error!*TaskHub {
        const pool = &(try env.instanceData()).task_hubs;
        const th = pool.free.pop() orelse blk: {
            try pool.all.ensureUnusedCapacity(config.allocator, 1);
            try pool.free.ensureTotalCapacity(config.allocator, pool.all.items.len + 1);
            const th = try config.allocator.create(TaskHub);
            errdefer config.allocator.destroy(th);
            th.* = .{ .hub = try waker.Hub.init(env, &onWake) };
            pool.all.appendAssumeCapacity(th);
            break :blk th;
        };
        th.task = task;
        return th;
    }

    fn release(th: *TaskHub, env: Env, task: *Task) void {
        std.debug.assert(th.task == task);
        if (task.parked) {
            task.parked = false;
            th.hub.unpark(env, lane_bit);
        }
        task.hub = null;
        th.task = null;
        // (Room was made for it in `acquire`.)
        th.hub.instance.task_hubs.free.appendAssumeCapacity(th);
    }

    /// A wake arrived on the JS thread.
    fn onWake(hub: *waker.Hub, maybe_env: ?Env) void {
        const th: *TaskHub = @alignCast(@fieldParentPtr("hub", hub));
        hub.received();
        const env = maybe_env orelse return;
        const task = th.task orelse return;
        if (!task.parked or !hub.wokenSince(task.started_at)) return;
        task.parked = false;
        hub.unpark(env, lane_bit);
        task.rerun(env);
    }
};

pub fn Async(comptime T: type) type {
    if (waker.isPoll(T)) {
        const Ready = @typeName(T.napi_poll);
        @compileError("napi.Async(napi.Poll(" ++ Ready ++ ")): a task is typed by what it resolves with: a work function that returns napi.Poll(" ++ Ready ++ ") makes a napi.Async(" ++ Ready ++ ")");
    }
    return struct {
        task: ?*Task,

        const Self = @This();
        pub const napi_async_result = T;
        pub const napi_ts = .{ .promise = T };

        /// Schedules `func(args...)` on the thread pool. Call it from an
        /// exported function and return the result.
        ///
        /// Handles in `args` that a task owns (`napi_task_owned`: a
        /// `napi.Latch`, `napi.Channel`, `napi.ReadableStreamReader`...)
        /// are the task's from here on, whatever happens: if the task
        /// cannot be made (out of memory; the promise then rejects with
        /// `OutOfMemory`), they are released at once (1.16; leaked
        /// before), as they are when it ends.
        pub fn spawn(comptime func: anytype, args: anytype) Self {
            const J = Job(func, @TypeOf(args));
            const job = config.allocator.create(J) catch {
                var owned = args;
                releaseOwned(&owned);
                return .{ .task = null };
            };
            job.* = .{ .task = .{ .vtable = &J.vtable }, .args = args, .result = undefined };
            return .{ .task = &job.task };
        }

        /// Releases the handles in `args` that a task owns.
        fn releaseOwned(args: anytype) void {
            inline for (0..args.*.len) |i| {
                if (comptime convert.hasHook(@TypeOf(args.*[i]), "napi_task_owned")) args.*[i].deinit();
            }
        }

        /// Ties the task to an `AbortSignal`: aborting rejects the promise
        /// with `signal.reason`. `null` (no signal given) is a no-op.
        pub fn cancelOn(self: Self, signal: ?AbortSignal) Self {
            if (self.task) |task| {
                if (signal) |s| task.pending_signal = s.raw;
            }
            return self;
        }

        /// Queues the task and returns its promise. Takes ownership of `arena`.
        pub fn start(self: Self, env: Env, arena: *ArenaAllocator) Error!c.napi_value {
            const task = self.task orelse {
                arena.deinit();
                config.allocator.destroy(arena);
                return error.OutOfMemory;
            };
            task.arena = arena;
            errdefer task.deinit(env);

            var promise: c.napi_value = null;
            try env.check(c.napi_create_promise(env.raw, &task.deferred, &promise));
            if (task.pending_signal) |signal| {
                const aborted = try (AbortSignal{ .env = env, .raw = signal }).isAborted();
                if (aborted) {
                    // Already aborted: never run the work.
                    var reason: c.napi_value = null;
                    try env.check(c.napi_get_named_property(env.raw, signal, "reason", &reason));
                    try env.check(c.napi_reject_deferred(env.raw, task.deferred, reason));
                    task.deinit(env);
                    return promise;
                }
                try task.listen(env, signal);
            }
            if (config.async_stack_traces) try task.captureCallerStack(env);
            try task.launch(env);
            return promise;
        }

        /// Like `start`, but instead of a promise `done(context, env,
        /// settlement)` receives the outcome on the JS thread (with the
        /// result already converted, before the arena is freed). Takes
        /// ownership of `arena`. If this fails, nothing was queued and
        /// `done` is never called; otherwise it is called exactly once.
        /// Internal: the building block of `step.zig`.
        pub fn startNative(
            self: Self,
            env: Env,
            arena: *ArenaAllocator,
            context: *anyopaque,
            done: *const fn (context: *anyopaque, env: Env, settlement: Task.Settlement) void,
        ) Error!void {
            const task = self.task orelse {
                arena.deinit();
                config.allocator.destroy(arena);
                return error.OutOfMemory;
            };
            task.arena = arena;
            task.native_done = done;
            task.native_context = context;
            errdefer task.deinit(env);
            try task.launch(env);
        }

        fn Job(comptime func: anytype, comptime Args: type) type {
            const FnArgs = std.meta.ArgsTuple(@TypeOf(func));
            const info = @typeInfo(@TypeOf(func)).@"fn";
            const Returned = info.return_type.?;
            const Payload = switch (@typeInfo(Returned)) {
                .error_union => |eu| eu.payload,
                else => Returned,
            };
            const polls = waker.isPoll(Payload);
            const takes_waker = comptime for (info.param_types) |P| {
                if (P == Waker) break true;
            } else false;
            const what = "napi.Async(" ++ @typeName(T) ++ "): the work function";
            if (polls and !takes_waker) @compileError(what ++ " returns napi.Poll, so it must take a napi.Waker to be woken with");
            if (takes_waker and !polls) @compileError(what ++ " takes a napi.Waker, so it must return napi.Poll(" ++ @typeName(T) ++ ") (.pending until woken)");

            return struct {
                task: Task,
                args: Args,
                result: anyerror!T,
                /// `result` was set: the work function ran to the end
                /// (rather than not at all, or only to `.pending`).
                produced: bool = false,

                const J = @This();
                const vtable: Task.VTable = .{ .execute = &execute, .settle = &settle, .discard = &discard, .destroy = &destroy, .polls = polls };

                fn execute(task: *Task) void {
                    const job: *J = @alignCast(@fieldParentPtr("task", task));
                    // Leading Allocator / CancelToken / Waker parameters
                    // are injected; the rest come from `spawn`'s tuple.
                    var call_args: FnArgs = undefined;
                    comptime var user_index: usize = 0;
                    inline for (0..call_args.len) |i| {
                        const P = @TypeOf(call_args[i]);
                        if (P == Allocator) {
                            call_args[i] = task.arena.?.allocator();
                        } else if (P == CancelToken) {
                            call_args[i] = .{ .flag = &task.cancelled };
                        } else if (P == Waker) {
                            call_args[i] = .{ .hub = &task.hub.?.hub };
                        } else {
                            call_args[i] = job.args[user_index];
                            user_index += 1;
                        }
                    }
                    if (!polls) {
                        job.result = @call(.auto, func, call_args);
                        job.produced = true;
                        return;
                    }
                    const returned = @call(.auto, func, call_args);
                    const poll = if (@typeInfo(Returned) == .error_union) returned catch |err| {
                        job.result = err;
                        job.produced = true;
                        return;
                    } else returned;
                    switch (poll) {
                        .pending => task.returned_pending.store(true, .release),
                        .ready => |value| {
                            job.result = value;
                            job.produced = true;
                        },
                    }
                }

                fn settle(task: *Task, env: Env) Error!Task.Settlement {
                    const job: *J = @alignCast(@fieldParentPtr("task", task));
                    if (job.result) |value| {
                        return .{ .resolved = try convert.toJs(env, value) };
                    } else |err| {
                        task.zig_error = true;
                        return .{ .rejected = try env.createZigError(err) };
                    }
                }

                fn discard(task: *Task, env: Env) void {
                    const job: *J = @alignCast(@fieldParentPtr("task", task));
                    if (!job.produced) return;
                    job.produced = false;
                    if (job.result) |value| convert.discard(env, value) else |_| {}
                }

                fn destroy(task: *Task) void {
                    const job: *J = @alignCast(@fieldParentPtr("task", task));
                    // Handles the task owns (`napi.ReadableStreamReader`)
                    // go with it.
                    releaseOwned(&job.args);
                    config.allocator.destroy(job);
                }
            };
        }
    };
}
