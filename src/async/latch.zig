//! `Latch(T)`: a one-shot event carrying a value, set from any thread and
//! awaited without registering wakers by hand (1.15).
//!
//!     pub const Job = struct {
//!         done: napi.Latch(u32),
//!
//!         pub fn init() !Job {
//!             const job: Job = .{ .done = try .init() };
//!             try napi.spawnDetached(run, .{job.done.share()});   // the thread's own handle
//!             return job;
//!         }
//!         pub fn deinit(self: *Job) void {
//!             self.done.deinit();
//!         }
//!         /// Resolves once the thread has finished, holding no thread meanwhile.
//!         pub fn finished(self: *Job) napi.Async(u32) {
//!             return self.done.task();
//!         }
//!     };
//!     fn run(done: napi.Latch(u32)) void {
//!         defer done.deinit();
//!         _ = done.set(work());              // any thread; wakes every waiter
//!     }
//!
//! A latch is a handle to shared, reference-counted state: `share()` makes
//! another handle, and each handle is `deinit`ed once, from any thread
//! (handed to `napi.Async(...).spawn`, the task owns it and releases it
//! when it ends). A step that takes a `napi.Waker` - an `Async` work
//! function, an `AsyncIterator`'s `next`, a `Sink`'s `write`... - `poll`s
//! it: `.pending` registers the waker, which `set` wakes. `task()` is
//! such an `Async` task, ready made. A native thread blocks with `wait` /
//! `timedWait` instead; on a JS thread they fail with `WouldDeadlock`
//! (1.16), as a thread-safe function's `callWait` does. The first `set` wins and the value is kept: a
//! latch does not reset, and whoever polls or waits after it was set gets
//! the value at once.
//!
//! A stream's waker is only valid until the stream's `deinit` returns: a
//! stream whose step may stop polling before the latch is set calls
//! `forget(waker)` in its `deinit`. A task's waker stays valid (a late wake
//! is ignored), so tasks need not.

const std = @import("std");
const config = @import("../core/config.zig");
const waker_mod = @import("waker.zig");
const Waker = waker_mod.Waker;
const Poll = waker_mod.Poll;
const Async = @import("work.zig").Async;
const live = @import("../core/env.zig").live;

/// What the blocking forms wait with: napi-zig's threads are not tasks of
/// an `Io` instance; the futexes of the process-wide one work from any
/// thread (wasm threads too).
const io = std.Io.Threaded.global_single_threaded.io();

/// A one-shot event that carries a `T` (`void` for none). `T` is copied
/// as it is: memory it points to must stay valid while the latch may hand
/// it out. (1.15; stable from 1.18)
pub fn Latch(comptime T: type) type {
    return struct {
        shared: *Shared,

        const Self = @This();

        /// Handed to `napi.Async(...).spawn`, the task owns the handle:
        /// it is `deinit`ed when the task ends.
        pub const napi_task_owned = true;

        const Shared = struct {
            refs: std.atomic.Value(u32) = .init(1),
            mutex: std.Io.Mutex = .init,
            /// Set (under the lock) before `event`.
            value: ?T = null,
            event: std.Io.Event = .unset,
            /// The wakers of the steps waiting, each once (by hub).
            wakers: std.ArrayList(Waker) = .empty,
        };

        /// A new latch, not set; this is its first handle.
        pub fn init() error{OutOfMemory}!Self {
            const shared = try config.allocator.create(Shared);
            shared.* = .{};
            return .{ .shared = shared };
        }

        /// Another handle to the same latch. Any thread.
        pub fn share(self: Self) Self {
            _ = self.shared.refs.fetchAdd(1, .monotonic);
            return self;
        }

        /// Lets go of this handle; the latch goes with the last one. Any
        /// thread, once per handle.
        pub fn deinit(self: Self) void {
            const shared = self.shared;
            if (shared.refs.fetchSub(1, .acq_rel) != 1) return;
            shared.wakers.deinit(config.allocator);
            config.allocator.destroy(shared);
        }

        /// Sets the latch, waking every step that waits for it and
        /// unblocking every `wait`. False, and nothing changes, if it was
        /// set already. Any thread.
        pub fn set(self: Self, value: T) bool {
            const shared = self.shared;
            shared.mutex.lockUncancelable(io);
            defer shared.mutex.unlock(io);
            if (shared.value != null) return false;
            shared.value = value;
            shared.event.set(io);
            // (`wake` never runs a step: waking under the lock is fine.)
            for (shared.wakers.items) |w| w.wake();
            shared.wakers.clearAndFree(config.allocator);
            return true;
        }

        /// The value, if the latch is set. Any thread.
        pub fn get(self: Self) ?T {
            const shared = self.shared;
            shared.mutex.lockUncancelable(io);
            defer shared.mutex.unlock(io);
            return shared.value;
        }

        /// Whether the latch is set. Any thread.
        pub fn isSet(self: Self) bool {
            return self.shared.event.isSet();
        }

        /// For a step that takes a `napi.Waker`: `.ready` with the value
        /// once the latch is set, else `.pending`, and `waker` is woken
        /// when it is set (`OutOfMemory`: the waker could not be kept).
        pub fn poll(self: Self, waker: Waker) error{OutOfMemory}!Poll(T) {
            const shared = self.shared;
            shared.mutex.lockUncancelable(io);
            defer shared.mutex.unlock(io);
            if (shared.value) |value| return .{ .ready = value };
            for (shared.wakers.items) |w| {
                if (w.hub == waker.hub) return .pending;
            }
            try shared.wakers.append(config.allocator, waker);
            return .pending;
        }

        /// Withdraws `waker`, e.g. a stream's in its `deinit` (after which
        /// it is not valid). Any thread.
        pub fn forget(self: Self, waker: Waker) void {
            const shared = self.shared;
            shared.mutex.lockUncancelable(io);
            defer shared.mutex.unlock(io);
            for (shared.wakers.items, 0..) |w, i| {
                if (w.hub == waker.hub) {
                    _ = shared.wakers.swapRemove(i);
                    break;
                }
            }
            if (shared.wakers.items.len == 0) shared.wakers.clearAndFree(config.allocator);
        }

        /// Blocks the calling thread until the latch is set. On a JS
        /// thread it fails with `WouldDeadlock` instead, set or not (1.16;
        /// blocked before): whatever sets the latch may need that thread -
        /// a JS call, a task's completion, a waker - and blocking the
        /// event loop is never right there (`poll` or `task()` wait
        /// without it; `get` reads without waiting).
        pub fn wait(self: Self) error{WouldDeadlock}!T {
            if (live.isJsThread()) return error.WouldDeadlock;
            self.shared.event.waitUncancelable(io);
            return self.get().?;
        }

        /// `wait`, giving up after `timeout_ns` nanoseconds.
        pub fn timedWait(self: Self, timeout_ns: u64) error{ Timeout, WouldDeadlock }!T {
            if (live.isJsThread()) return error.WouldDeadlock;
            self.shared.event.waitTimeout(io, .{ .duration = .{
                .raw = .fromNanoseconds(@intCast(timeout_ns)),
                .clock = .awake,
            } }) catch {};
            return self.get() orelse error.Timeout;
        }

        /// A task that resolves with the value once the latch is set,
        /// holding no thread meanwhile (it has a handle of its own):
        /// return it from an export as a `Promise<T>`.
        pub fn task(self: Self) Async(T) {
            return .spawn(taskWork, .{self.share()});
        }

        fn taskWork(waker: Waker, self: Self) error{OutOfMemory}!Poll(T) {
            return self.poll(waker);
        }
    };
}
