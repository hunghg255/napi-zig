//! `Channel(T)`: a bounded queue from any number of senders - any thread,
//! a step that waits without a thread - to one receiver, which JS can read
//! with `for await` (1.15).
//!
//!     const Ticks = napi.Channel(u32);
//!
//!     pub fn ticks(count: u32) !napi.AsyncIterator(Ticks.Receiver) {
//!         const channel: Ticks = try .init(4);   // holds up to 4 values
//!         defer channel.deinit();
//!         const receiver = try channel.receiver();
//!         errdefer receiver.deinit();
//!         try napi.spawnDetached(produce, .{ channel.share(), count });
//!         return .{ .state = receiver };          // for await (const n of addon.ticks(10))
//!     }
//!     fn produce(channel: Ticks, count: u32) void {
//!         defer channel.deinit();                 // the last sender ends the iteration
//!         for (0..count) |i| channel.sendWait(@intCast(i)) catch return;   // waits while full
//!     }
//!
//! A channel is a handle to shared, reference-counted state. Each sender
//! handle (`init`, `share`) is `deinit`ed once, from any thread (handed to
//! `napi.Async(...).spawn`, the task owns it). Values are deep-copied as a
//! thread-safe function's arguments are (slices, optionals, structs...),
//! so a sender may free what it sent right away; the receiver gets them in
//! order, copied into the allocator it reads with.
//!
//! Backpressure: `send` fails with `Full` while `capacity` values wait,
//! `sendWait` blocks the sending thread until there is room, and
//! `pollSend` - for a step that takes a `napi.Waker` (an `Async` work
//! function, a `Sink`'s `write`) - returns `.pending` and wakes the step
//! when there is room. A stream that may stop polling before it is woken
//! calls `forget(waker)` in its `deinit` (a stream's waker is not valid
//! after that; a task's stays valid).
//!
//! The receiver (`receiver()`, one per channel) reads with `next`, the
//! shape of an `AsyncIterator`'s (or `ReadableStream`'s) `next` that waits
//! without a thread, so `napi.AsyncIterator(Channel(T).Receiver)` is an
//! `AsyncIterableIterator<T>` with no code of its own; or with `nextWait`
//! on a native thread. The blocking forms, `sendWait` and `nextWait`, fail
//! with `WouldDeadlock` on a JS thread (1.16). Once every sender handle
//! is gone or `close` was called, the receiver reads what is left and then
//! gets `null`. Once the receiver is gone, sends fail with `Closed`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const waker_mod = @import("waker.zig");
const Waker = waker_mod.Waker;
const Poll = waker_mod.Poll;
const clone = @import("threadsafe_function.zig").clone;
const live = @import("../core/env.zig").live;

/// What the blocking forms wait with (see `latch.zig`).
const io = std.Io.Threaded.global_single_threaded.io();

/// A bounded queue of `T` from any number of senders to one receiver.
/// (1.15; stable from 1.18)
pub fn Channel(comptime T: type) type {
    // Values that point to memory are copied into an arena of their own
    // while they wait.
    const owned = comptime hasPointers(T);

    return struct {
        shared: *Shared,

        const Self = @This();

        pub const SendError = error{
            /// `close` was called, or the receiver is gone.
            Closed,
            /// `capacity` values wait (only `send`).
            Full,
            OutOfMemory,
        };

        /// Handed to `napi.Async(...).spawn`, the task owns the handle:
        /// it is `deinit`ed when the task ends.
        pub const napi_task_owned = true;

        const Slot = struct {
            value: T,
            arena: if (owned) ArenaAllocator.State else void,
        };

        const Shared = struct {
            mutex: std.Io.Mutex = .init,
            /// Signalled whenever a value is taken or added, or the channel
            /// ends: what `sendWait` and `nextWait` wait on.
            changed: std.Io.Condition = .init,
            /// A ring of `slots.len` (the capacity).
            slots: []Slot,
            head: usize = 0,
            len: usize = 0,
            /// Sender handles not yet `deinit`ed; 0 ends the channel.
            senders: u32 = 1,
            receiver: enum { none, taken, gone } = .none,
            closed: bool = false,
            /// The waker of the receiver's step that waits, if any.
            receiver_waker: ?Waker = null,
            /// The wakers of `pollSend`s that wait for room, each once.
            sender_wakers: std.ArrayList(Waker) = .empty,

            /// Locked.
            fn ended(s: *const Shared) bool {
                return s.closed or s.senders == 0;
            }

            /// Locked: whatever waits may be able to go on.
            fn wakeAll(s: *Shared) void {
                if (s.receiver_waker) |w| w.wake();
                s.wakeSenders();
                s.changed.broadcast(io);
            }

            fn wakeSenders(s: *Shared) void {
                for (s.sender_wakers.items) |w| w.wake();
                s.sender_wakers.clearAndFree(config.allocator);
            }

            /// Locked: adds `value` (there is room).
            fn push(s: *Shared, value: T) Allocator.Error!void {
                const slot = &s.slots[(s.head + s.len) % s.slots.len];
                if (owned) {
                    var arena: ArenaAllocator = .init(config.allocator);
                    errdefer arena.deinit();
                    slot.value = try clone(T, arena.allocator(), value);
                    slot.arena = arena.state;
                } else slot.value = value;
                s.len += 1;
                if (s.receiver_waker) |w| w.wake();
                s.changed.broadcast(io);
            }

            /// Locked: takes the oldest value (there is one), copied into
            /// `alloc`; on failure it stays.
            fn pop(s: *Shared, alloc: Allocator) Allocator.Error!T {
                const slot = &s.slots[s.head];
                const value = if (owned) try clone(T, alloc, slot.value) else slot.value;
                if (owned) slot.arena.promote(config.allocator).deinit();
                s.head = (s.head + 1) % s.slots.len;
                s.len -= 1;
                s.wakeSenders();
                s.changed.broadcast(io);
                return value;
            }

            /// Unlocked, by the last one out.
            fn destroy(s: *Shared) void {
                if (owned) {
                    for (0..s.len) |i| s.slots[(s.head + i) % s.slots.len].arena.promote(config.allocator).deinit();
                }
                config.allocator.free(s.slots);
                s.sender_wakers.deinit(config.allocator);
                config.allocator.destroy(s);
            }
        };

        /// A new channel that holds up to `capacity` values (at least 1);
        /// this is its first sender handle.
        pub fn init(capacity: u32) Allocator.Error!Self {
            const shared = try config.allocator.create(Shared);
            errdefer config.allocator.destroy(shared);
            shared.* = .{ .slots = try config.allocator.alloc(Slot, @max(capacity, 1)) };
            return .{ .shared = shared };
        }

        /// Another sender handle. Any thread.
        pub fn share(self: Self) Self {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            s.senders += 1;
            return self;
        }

        /// Lets go of this sender handle. When the last one goes, the
        /// receiver reads what is left and then gets `null`. Any thread,
        /// once per handle.
        pub fn deinit(self: Self) void {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            s.senders -= 1;
            const last = s.senders == 0;
            if (last) s.wakeAll();
            const free = last and s.receiver != .taken;
            s.mutex.unlock(io);
            if (free) s.destroy();
        }

        /// Ends the channel for every sender: further sends fail with
        /// `Closed`, and the receiver reads what is left, then `null`. Any
        /// thread.
        pub fn close(self: Self) void {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            s.closed = true;
            s.wakeAll();
        }

        /// Whether a send would fail with `Closed`. Any thread.
        pub fn isClosed(self: Self) bool {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            return s.closed or s.receiver == .gone;
        }

        /// Adds `value` (deep-copied) if there is room, else `Full`. Any
        /// thread.
        pub fn send(self: Self, value: T) SendError!void {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            if (s.closed or s.receiver == .gone) return error.Closed;
            if (s.len == s.slots.len) return error.Full;
            try s.push(value);
        }

        /// Adds `value`, blocking the calling thread while the channel is
        /// full. On a JS thread it fails with `WouldDeadlock` instead,
        /// room or not (1.16; blocked before): a receiver reading from JS
        /// would never get to run (`send` or `pollSend` there).
        pub fn sendWait(self: Self, value: T) error{ Closed, OutOfMemory, WouldDeadlock }!void {
            if (live.isJsThread()) return error.WouldDeadlock;
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            while (true) {
                if (s.closed or s.receiver == .gone) return error.Closed;
                if (s.len < s.slots.len) return s.push(value);
                s.changed.waitUncancelable(io, &s.mutex);
            }
        }

        /// For a step that takes a `napi.Waker`: adds `value` if there is
        /// room (`.ready`), else `.pending`, and `waker` is woken when
        /// there may be room (call again with the same value). Any thread.
        pub fn pollSend(self: Self, waker: Waker, value: T) Poll(error{ Closed, OutOfMemory }!void) {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            if (s.closed or s.receiver == .gone) return .{ .ready = error.Closed };
            if (s.len < s.slots.len) return .{ .ready = s.push(value) };
            for (s.sender_wakers.items) |w| {
                if (w.hub == waker.hub) return .pending;
            }
            s.sender_wakers.append(config.allocator, waker) catch return .{ .ready = error.OutOfMemory };
            return .pending;
        }

        /// Withdraws a waker `pollSend` registered, e.g. a stream's in its
        /// `deinit` (after which it is not valid). Any thread.
        pub fn forget(self: Self, waker: Waker) void {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            for (s.sender_wakers.items, 0..) |w, i| {
                if (w.hub == waker.hub) {
                    _ = s.sender_wakers.swapRemove(i);
                    break;
                }
            }
            if (s.sender_wakers.items.len == 0) s.sender_wakers.clearAndFree(config.allocator);
        }

        /// The channel's one receiver (`AlreadyReceiving` the second
        /// time). It keeps the channel alive until its `deinit`.
        pub fn receiver(self: Self) error{AlreadyReceiving}!Receiver {
            const s = self.shared;
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            if (s.receiver != .none) return error.AlreadyReceiving;
            s.receiver = .taken;
            return .{ .shared = s };
        }

        /// The receiving end: the state of a `napi.AsyncIterator` or
        /// `napi.ReadableStream`, or read by a task or a native thread.
        pub const Receiver = struct {
            shared: *Shared,

            pub const napi_task_owned = true;

            /// The oldest value, copied into `alloc`; `.pending` while
            /// there is none, and `waker` is woken when one comes; `null`
            /// once the channel has ended and every value was read. One
            /// step at a time.
            pub fn next(self: *Receiver, alloc: Allocator, waker: Waker) Allocator.Error!Poll(?T) {
                const s = self.shared;
                s.mutex.lockUncancelable(io);
                defer s.mutex.unlock(io);
                if (s.len > 0) {
                    s.receiver_waker = null;
                    return .{ .ready = try s.pop(alloc) };
                }
                if (s.ended()) {
                    s.receiver_waker = null;
                    return .{ .ready = null };
                }
                s.receiver_waker = waker;
                return .pending;
            }

            /// `next` for a native thread: blocks while the channel is
            /// empty. On a JS thread it fails with `WouldDeadlock` instead,
            /// values waiting or not (1.16; blocked before).
            pub fn nextWait(self: *Receiver, alloc: Allocator) error{ OutOfMemory, WouldDeadlock }!?T {
                if (live.isJsThread()) return error.WouldDeadlock;
                const s = self.shared;
                s.mutex.lockUncancelable(io);
                defer s.mutex.unlock(io);
                while (true) {
                    if (s.len > 0) return try s.pop(alloc);
                    if (s.ended()) return null;
                    s.changed.waitUncancelable(io, &s.mutex);
                }
            }

            /// Lets go of the receiver: values left are dropped, and
            /// sends fail with `Closed` from now on. Any thread, once.
            pub fn deinit(self: *Receiver) void {
                const s = self.shared;
                s.mutex.lockUncancelable(io);
                s.receiver = .gone;
                s.receiver_waker = null;
                s.wakeSenders();
                s.changed.broadcast(io);
                const free = s.senders == 0;
                s.mutex.unlock(io);
                if (free) s.destroy();
            }
        };
    };
}

/// Whether a `T` points to memory that a copy must take along.
fn hasPointers(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| hasPointers(o.child),
        .array => |a| hasPointers(a.child),
        .@"struct" => |s| blk: {
            // (Moved as they are: a handle made for crossing threads.)
            if (convert.hasHook(T, "napi_sendable")) break :blk false;
            inline for (s.field_types) |F| if (comptime hasPointers(F)) break :blk true;
            break :blk false;
        },
        .@"union" => |u| blk: {
            inline for (u.field_types) |F| if (comptime hasPointers(F)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

// (Channels and latches wake through Node-API, which a unit test cannot
// link: their tests are in examples/async, natively and on wasm threads.)
test hasPointers {
    try std.testing.expect(!hasPointers(struct { a: u32, b: ?[2]f64, c: union(enum) { x: u8, y: void } }));
    try std.testing.expect(hasPointers(struct { a: u32, b: ?[]const u8 }));
    try std.testing.expect(hasPointers(union(enum) { x: u8, y: *u8 }));
}
