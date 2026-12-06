//! Threads on WebAssembly: built for wasm32-wasi with the `atomics` and
//! `bulk_memory` features, `std.Thread`, `napi.Async`,
//! `napi.ThreadsafeFunction` and the streams work as they do natively.

const std = @import("std");
const napi = @import("napi");

pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

// --- The heap: freed memory serves other sizes -------------------------------

const heap = napi.wasm_heap.allocator;

/// Frees a 16 MiB block, then takes sixteen 1 MiB blocks: the pages the
/// memory grew by meanwhile (0 when they are cut out of the freed block).
pub fn heapSplitGrowth() !u32 {
    const big = try heap.alloc(u8, 16 << 20);
    heap.free(big);
    const before = @wasmMemorySize(0);
    var blocks: [16][]u8 = undefined;
    for (&blocks) |*block| block.* = try heap.alloc(u8, 1 << 20);
    const grown: u32 = @intCast(@wasmMemorySize(0) - before);
    for (blocks) |block| heap.free(block);
    return grown;
}

/// Fills the memory up to its maximum with `small_kib` blocks, frees them
/// all, then asks for one `big_kib` block: whether it got one (adjacent
/// free blocks put back together).
pub fn heapRefill(small_kib: u32, big_kib: u32) bool {
    var blocks: [4096][]u8 = undefined;
    var count: usize = 0;
    while (count < blocks.len) : (count += 1) {
        blocks[count] = heap.alloc(u8, @as(usize, small_kib) << 10) catch break;
    }
    for (blocks[0..count]) |block| heap.free(block);
    const big = heap.alloc(u8, @as(usize, big_kib) << 10) catch return false;
    heap.free(big);
    return true;
}

// --- Async: a bounded thread pool ----------------------------------------------

/// `Async` tasks run on at most this many threads; the rest wait in a queue.
/// (The default is 4.)
pub const napi_wasm_pool_size: usize = 2;

var running = std.atomic.Value(u32).init(0);
var peak = std.atomic.Value(u32).init(0);

fn trackedWork(token: napi.CancelToken, iterations: u64) !u64 {
    const now = running.fetchAdd(1, .acq_rel) + 1;
    _ = peak.fetchMax(now, .acq_rel);
    defer _ = running.fetchSub(1, .acq_rel);
    return spinWork(token, iterations);
}

/// Like `spin`, but records how many of these ran at the same time.
pub fn trackedSpin(iterations: u64, signal: ?napi.AbortSignal) napi.Async(u64) {
    return napi.Async(u64).spawn(trackedWork, .{iterations}).cancelOn(signal);
}

/// How many `trackedSpin` tasks are running right now.
pub fn runningCount() u32 {
    return running.load(.acquire);
}

/// The highest number of `trackedSpin` tasks that were running at once.
pub fn peakConcurrency() u32 {
    return peak.load(.acquire);
}

fn fibWork(n: u32) u64 {
    return if (n < 2) n else fibWork(n - 1) + fibWork(n - 2);
}

/// Runs off the main thread and resolves a promise.
pub fn fibAsync(n: u32) napi.Async(u64) {
    return .spawn(fibWork, .{n});
}

fn shoutWork(alloc: std.mem.Allocator, text: []const u8, times: u32) ![]const u8 {
    if (times == 0) return error.NothingToShout;
    const upper = try std.ascii.allocUpperString(alloc, text);
    var out: std.ArrayList(u8) = .empty;
    for (0..times) |_| try out.appendSlice(alloc, upper);
    return out.items;
}

pub fn shoutAsync(text: []const u8, times: u32) napi.Async([]const u8) {
    return .spawn(shoutWork, .{ text, times });
}

fn spinWork(token: napi.CancelToken, iterations: u64) !u64 {
    var i: u64 = 0;
    while (i < iterations) : (i += 1) {
        if (i % 1024 == 0 and token.isCancelled()) return error.Cancelled;
        std.atomic.spinLoopHint();
    }
    return i;
}

pub fn spin(iterations: u64, signal: ?napi.AbortSignal) napi.Async(u64) {
    return napi.Async(u64).spawn(spinWork, .{iterations}).cancelOn(signal);
}

// --- ThreadsafeFunction from std.Thread ----------------------------------------

const Progress = napi.ThreadsafeFunction(fn (u32, []const u8) void);

fn countdownThread(from: u32, progress: Progress) void {
    defer progress.release();
    var buf: [32]u8 = undefined;
    var i = from;
    while (i > 0) : (i -= 1) {
        const label = std.fmt.bufPrint(&buf, "tick {d}", .{i}) catch unreachable;
        progress.callBlocking(.{ i, label }) catch return;
    }
    progress.callBlocking(.{ 0, "done" }) catch return;
}

/// Calls `progress` from a background thread, `from` + 1 times.
pub fn countdown(from: u32, progress: Progress) !void {
    errdefer progress.release();
    // Like spawn + detach, but also safe on WebAssembly.
    try napi.spawnDetached(countdownThread, .{ from, progress });
}

// --- streams ---------------------------------------------------------------------

/// Upper-cases text as it streams through; each step runs on the pool.
const Upper = struct {
    pending: ?[]u8 = null,

    pub fn write(self: *Upper, chunk: napi.Bytes) !void {
        self.pending = try std.ascii.allocUpperString(napi.allocator, chunk.data);
    }

    pub fn next(self: *Upper, alloc: std.mem.Allocator) !?napi.Bytes {
        const out = self.pending orelse return null;
        defer napi.allocator.free(out);
        self.pending = null;
        return .{ .data = try alloc.dupe(u8, out) };
    }

    pub fn deinit(self: *Upper) void {
        if (self.pending) |p| napi.allocator.free(p);
    }
};

/// A transform stream: `readable.pipeThrough(upperStream())`.
pub fn upperStream() napi.Duplex(Upper) {
    return .{ .state = .{} };
}

/// What the loopback blocks with: a spin lock for its state, and waiting
/// on a wake-up counter with `memory.atomic.wait32` (`std.Io`'s futex
/// would work too, but brings in WASI imports this module does without).
const Signal = struct {
    locked: std.atomic.Value(bool) = .init(false),
    wakeups: std.atomic.Value(u32) = .init(0),

    fn lock(s: *Signal) void {
        while (s.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(s: *Signal) void {
        s.locked.store(false, .release);
    }

    /// Unlocks and sleeps until the next `wake` (the caller re-checks).
    fn wait(s: *Signal) void {
        // Read before unlocking: a wake that slips in between changes it,
        // and the wait returns at once.
        const seen = s.wakeups.load(.acquire);
        s.unlock();
        _ = asm volatile (
            \\local.get %[ptr]
            \\local.get %[expected]
            \\i64.const -1
            \\memory.atomic.wait32 0
            \\local.set %[ret]
            : [ret] "=r" (-> u32),
            : [ptr] "r" (&s.wakeups.raw),
              [expected] "r" (seen),
        );
        s.lock();
    }

    fn wake(s: *Signal) void {
        _ = s.wakeups.fetchAdd(1, .release);
        _ = asm volatile (
            \\local.get %[ptr]
            \\i32.const -1
            \\memory.atomic.notify 0
            \\local.set %[ret]
            : [ret] "=r" (-> u32),
            : [ptr] "r" (&s.wakeups.raw),
        );
    }
};

/// A concurrent duplex: what is written comes back out of the readable
/// side, through a one-message slot. `write` waits while the slot is full
/// and `next` while it is empty, at the same time on the pool's two
/// threads.
const Loopback = struct {
    pub const napi_duplex = .concurrent;

    signal: Signal = .{},
    slot: ?[]u8 = null,
    closed: bool = false,
    aborted: bool = false,

    pub fn write(self: *Loopback, message: []const u8) !void {
        const owned = try napi.allocator.dupe(u8, message);
        self.signal.lock();
        defer self.signal.unlock();
        while (self.slot != null and !self.aborted) self.signal.wait();
        if (self.aborted) {
            napi.allocator.free(owned);
            return error.Aborted;
        }
        self.slot = owned;
        self.signal.wake();
    }

    pub fn next(self: *Loopback, alloc: std.mem.Allocator) !?[]const u8 {
        const message = taken: {
            self.signal.lock();
            defer self.signal.unlock();
            while (self.slot == null and !self.closed and !self.aborted) self.signal.wait();
            if (self.aborted) return error.Aborted;
            const message = self.slot orelse return null;
            self.slot = null;
            self.signal.wake();
            break :taken message;
        };
        defer napi.allocator.free(message);
        return try alloc.dupe(u8, message);
    }

    pub fn close(self: *Loopback) void {
        self.signal.lock();
        defer self.signal.unlock();
        self.closed = true;
        self.signal.wake();
    }

    /// Runs on the JS thread, possibly while `next` or `write` waits.
    pub fn abort(self: *Loopback) void {
        self.signal.lock();
        defer self.signal.unlock();
        self.aborted = true;
        self.signal.wake();
    }

    pub fn deinit(self: *Loopback) void {
        if (self.slot) |message| napi.allocator.free(message);
    }
};

/// Socket-style: reads and writes run concurrently.
pub fn loopback() napi.Duplex(Loopback) {
    return .{ .state = .{} };
}

/// Mailboxes whose `next` returned `.pending` and still waits.
var mailboxes_waiting = std.atomic.Value(u32).init(0);

/// `Loopback` without waiting on a pool thread: `next` on an empty slot
/// and `write` to a full one return `.pending`, and the other side wakes
/// them with the stream's `napi.Waker`. Any number of mailboxes can wait
/// at once on the pool's two threads.
const Mailbox = struct {
    pub const napi_duplex = .concurrent;

    signal: Signal = .{},
    slot: ?[]u8 = null,
    closed: bool = false,
    aborted: bool = false,
    waker: ?napi.Waker = null,
    reader_waiting: bool = false,

    fn readerWaiting(self: *Mailbox, now: bool) void {
        if (self.reader_waiting == now) return;
        self.reader_waiting = now;
        _ = if (now) mailboxes_waiting.fetchAdd(1, .monotonic) else mailboxes_waiting.fetchSub(1, .monotonic);
    }

    pub fn write(self: *Mailbox, waker: napi.Waker, message: []const u8) !napi.Poll(void) {
        self.signal.lock();
        defer self.signal.unlock();
        if (self.aborted) return error.Aborted;
        self.waker = waker;
        if (self.slot != null) return .pending;
        self.slot = try napi.allocator.dupe(u8, message);
        waker.wake();
        return .{ .ready = {} };
    }

    pub fn next(self: *Mailbox, alloc: std.mem.Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
        self.signal.lock();
        defer self.signal.unlock();
        if (self.aborted) return error.Aborted;
        self.waker = waker;
        const message = self.slot orelse {
            self.readerWaiting(!self.closed);
            return if (self.closed) .{ .ready = null } else .pending;
        };
        self.readerWaiting(false);
        defer napi.allocator.free(message);
        self.slot = null;
        waker.wake();
        return .{ .ready = try alloc.dupe(u8, message) };
    }

    pub fn close(self: *Mailbox) void {
        self.signal.lock();
        defer self.signal.unlock();
        self.closed = true;
        if (self.waker) |waker| waker.wake();
    }

    pub fn abort(self: *Mailbox) void {
        self.signal.lock();
        defer self.signal.unlock();
        self.aborted = true;
        self.readerWaiting(false);
    }

    pub fn deinit(self: *Mailbox) void {
        self.readerWaiting(false);
        if (self.slot) |message| napi.allocator.free(message);
    }
};

/// Socket-style, with steps that wait without holding a pool thread.
pub fn mailbox() napi.Duplex(Mailbox) {
    return .{ .state = .{} };
}

/// How many mailbox reads are parked.
pub fn mailboxesWaiting() u32 {
    return mailboxes_waiting.load(.monotonic);
}

// --- an async iterator that waits without a thread --------------------------------

/// Bell iterators whose `next` returned `.pending` and still waits.
var bells_waiting = std.atomic.Value(u32).init(0);

const BellShared = struct {
    signal: Signal = .{},
    rings: u32 = 0,
    /// The iterator's waker; cleared by its `deinit`, after which the waker
    /// may not be used.
    waker: ?napi.Waker = null,
    waiting: bool = false,
    refs: std.atomic.Value(u32) = .init(1),

    fn release(shared: *BellShared) void {
        if (shared.refs.fetchSub(1, .acq_rel) == 1) napi.allocator.destroy(shared);
    }

    fn setWaiting(shared: *BellShared, now: bool) void {
        if (shared.waiting == now) return;
        shared.waiting = now;
        _ = if (now) bells_waiting.fetchAdd(1, .monotonic) else bells_waiting.fetchSub(1, .monotonic);
    }
};

/// Yields 1, 2, ... `count`, one per `ring()`; `next` waits for a ring
/// without holding a pool thread.
const Rings = struct {
    shared: *BellShared,
    /// Rings of the bell answered so far (the bell's count when it began).
    seen: u32,
    taken: u32 = 0,
    count: u32,

    pub fn next(self: *Rings, waker: napi.Waker) napi.Poll(?u32) {
        if (self.taken == self.count) return .{ .ready = null };
        const shared = self.shared;
        shared.signal.lock();
        defer shared.signal.unlock();
        shared.waker = waker;
        if (shared.rings == self.seen) {
            shared.setWaiting(true);
            return .pending;
        }
        shared.setWaiting(false);
        self.seen += 1;
        self.taken += 1;
        return .{ .ready = self.taken };
    }

    pub fn deinit(self: *Rings) void {
        self.shared.signal.lock();
        self.shared.waker = null;
        self.shared.setWaiting(false);
        self.shared.signal.unlock();
        self.shared.release();
    }
};

/// A doorbell: `rings(n)` is an async iterator that waits for `ring()`.
pub const Bell = struct {
    _shared: *BellShared,

    pub fn init() !Bell {
        const shared = try napi.allocator.create(BellShared);
        shared.* = .{};
        return .{ ._shared = shared };
    }

    pub fn deinit(self: *Bell) void {
        self._shared.release();
    }

    pub fn ring(self: *Bell) void {
        self._shared.signal.lock();
        defer self._shared.signal.unlock();
        self._shared.rings += 1;
        if (self._shared.waker) |waker| waker.wake();
    }

    /// The bell's iterator (one at a time), ending after `count` rings.
    pub fn rings(self: *Bell, count: u32) napi.AsyncIterator(Rings) {
        _ = self._shared.refs.fetchAdd(1, .monotonic);
        return .{ .state = .{ .shared = self._shared, .seen = self._shared.rings, .count = count } };
    }

    /// The same, as a `ReadableStream` that pulls it (napi.ReadableStream, 1.11).
    pub fn ringStream(self: *Bell, count: u32) napi.ReadableStream(Rings) {
        return .{ .state = self.rings(count).state };
    }
};

/// How many bell iterators are parked.
pub fn bellsWaiting() u32 {
    return bells_waiting.load(.monotonic);
}

// --- Async tasks that wait without a thread -------------------------------------

/// A gate that `Async` tasks wait for: their work function returns
/// `.pending` until it opens, holding none of the pool's two threads
/// meanwhile. Static, so that a task never outlives it.
const Gate = struct {
    signal: Signal = .{},
    value: ?u32 = null,
    wakers: [64]napi.Waker = undefined,
    waiting: usize = 0,
};

var gate: Gate = .{};

fn gateWork(waker: napi.Waker) !napi.Poll(u32) {
    gate.signal.lock();
    defer gate.signal.unlock();
    if (gate.value) |value| return .{ .ready = value };
    for (gate.wakers[0..gate.waiting]) |registered| {
        if (registered.hub == waker.hub) break;
    } else {
        if (gate.waiting == gate.wakers.len) return error.TooManyWaiting;
        gate.wakers[gate.waiting] = waker;
        gate.waiting += 1;
    }
    return .pending;
}

/// Resolves with the gate's value once it opens.
pub fn gateWait(signal: ?napi.AbortSignal) napi.Async(u32) {
    return napi.Async(u32).spawn(gateWork, .{}).cancelOn(signal);
}

/// Opens the gate (`null` closes it again).
pub fn gateSet(value: ?u32) void {
    gate.signal.lock();
    defer gate.signal.unlock();
    gate.value = value;
    if (value == null) return;
    for (gate.wakers[0..gate.waiting]) |waker| waker.wake();
    gate.waiting = 0;
}

/// Tasks waiting on the gate (an aborted one counts until it opens).
pub fn gateWaiting() u32 {
    gate.signal.lock();
    defer gate.signal.unlock();
    return @intCast(gate.waiting);
}

// --- ThreadsafeFunction from the pool -------------------------------------------

/// Distinct threads that ran a pooled countdown.
var pooled_threads: [64]std.atomic.Value(u32) = @splat(.init(0));
var pooled_thread_count = std.atomic.Value(u32).init(0);

fn notePooledThread() void {
    const id: u32 = @truncate(std.Thread.getCurrentId());
    const known = pooled_thread_count.load(.acquire);
    for (pooled_threads[0..@min(known, pooled_threads.len)]) |*slot| {
        if (slot.load(.acquire) == id +% 1) return;
    }
    const index = pooled_thread_count.fetchAdd(1, .acq_rel);
    if (index < pooled_threads.len) pooled_threads[index].store(id +% 1, .release);
}

fn pooledCountdown(from: u32, progress: Progress) void {
    notePooledThread();
    countdownThread(from, progress);
}

/// `countdown`, but run as a job on the Async pool: no thread (on wasm: no
/// Web Worker) is created for it.
pub fn countdownPooled(env: napi.Env, from: u32, progress: Progress) !void {
    errdefer progress.release();
    try napi.spawnOnPool(env, pooledCountdown, .{ from, progress });
}

/// How many different threads have run pooled countdowns (at most the
/// pool size).
pub fn pooledThreadCount() u32 {
    return pooled_thread_count.load(.acquire);
}

comptime {
    napi.module(@This());
}
