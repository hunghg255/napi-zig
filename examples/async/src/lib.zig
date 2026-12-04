//! Work off the JS thread: `Async(T)` with cancellation, promises settled
//! from Zig, thread-safe functions, env cleanup hooks, async iterators and
//! streams.

const std = @import("std");
const builtin = @import("builtin");
const napi = @import("napi");

// --- leak checks -----------------------------------------------------------------

/// napi-zig's allocator (task arenas, wakers, stream state...), counting
/// its live allocations so that the tests can check that nothing leaks.
pub const napi_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &CountingAllocator.vtable };

/// Rejected tasks carry the stack of the call that started them (off by
/// default; the tests check it).
pub const napi_async_stack_traces = true;

const CountingAllocator = struct {
    /// What napi-zig would use otherwise.
    const backing: std.mem.Allocator = if (!builtin.cpu.arch.isWasm())
        std.heap.smp_allocator
    else if (builtin.single_threaded)
        std.heap.wasm_allocator
    else
        napi.wasm_heap.allocator;

    var live = std.atomic.Value(isize).init(0);

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    /// Fault injection: while non-zero, the allocation this count reaches
    /// 1 at fails (and the count is back to 0).
    var fail_countdown = std.atomic.Value(u32).init(0);

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        var left = fail_countdown.load(.monotonic);
        while (left != 0) {
            left = fail_countdown.cmpxchgWeak(left, left - 1, .monotonic, .monotonic) orelse {
                if (left == 1) return null;
                break;
            };
        }
        const memory = backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = live.fetchAdd(1, .monotonic);
        return memory;
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        return backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        backing.rawFree(memory, alignment, ret_addr);
        _ = live.fetchSub(1, .monotonic);
    }
};

/// How many blocks napi-zig's allocator has handed out and not got back.
pub fn liveAllocations() f64 {
    return @floatFromInt(CountingAllocator.live.load(.monotonic));
}

/// Makes the `n`th allocation of napi-zig's allocator from now fail, on
/// whichever thread it happens (0: none). What tests check failure paths
/// with: does a call that runs out of memory release what it took?
pub fn failAllocation(n: u32) void {
    CountingAllocator.fail_countdown.store(n, .monotonic);
}

/// Whether the failure `failAllocation` set up has not happened yet.
pub fn allocationFailurePending() bool {
    return CountingAllocator.fail_countdown.load(.monotonic) != 0;
}

// --- async ---------------------------------------------------------------------

fn fibWork(n: u32) u64 {
    return if (n < 2) n else fibWork(n - 1) + fibWork(n - 2);
}

/// Computes a Fibonacci number on a worker thread.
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

/// Arguments (here a string) stay valid until the promise settles.
pub fn shoutAsync(text: []const u8, times: u32) napi.Async([]const u8) {
    return .spawn(shoutWork, .{ text, times });
}

/// The result type of `statsAsync`.
pub const Range = struct { min: f64, max: f64 };

fn statsWork(values: []const f64) Range {
    var min = std.math.inf(f64);
    var max = -std.math.inf(f64);
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ .min = min, .max = max };
}

pub fn statsAsync(values: []const f64) !napi.Async(Range) {
    if (values.len == 0) return error.EmptyInput;
    return .spawn(statsWork, .{values});
}

/// `spin` work functions running right now (tests wait for one to start
/// instead of sleeping).
var spinning_now = std.atomic.Value(u32).init(0);

fn spinWork(token: napi.CancelToken, iterations: u64) !u64 {
    _ = spinning_now.fetchAdd(1, .monotonic);
    defer _ = spinning_now.fetchSub(1, .monotonic);
    var i: u64 = 0;
    while (i < iterations) : (i += 1) {
        if (i % 1024 == 0 and token.isCancelled()) return error.Cancelled;
        std.atomic.spinLoopHint();
    }
    return i;
}

/// A long computation that can be cancelled with an `AbortSignal`.
pub fn spin(iterations: u64, signal: ?napi.AbortSignal) napi.Async(u64) {
    return napi.Async(u64).spawn(spinWork, .{iterations}).cancelOn(signal);
}

/// How many `spin` tasks are running on the pool right now.
pub fn spinning() u32 {
    return spinning_now.load(.monotonic);
}

// --- results of aborted tasks (1.13) -----------------------------------------------

var live_blobs = std.atomic.Value(i32).init(0);
var finished_blob_work = std.atomic.Value(u32).init(0);

/// Native memory behind a handle; counts its instances.
const Blob = struct {
    bytes: []u8,

    pub fn deinit(self: *Blob) void {
        napi.allocator.free(self.bytes);
        _ = live_blobs.fetchSub(1, .monotonic);
    }
};

/// A result that owns native resources in three ways: an external, a
/// buffer handed over without a copy, and an optional one more.
pub const Owned = struct {
    blob: napi.External(Blob),
    bytes: napi.OwnedBuffer,
    spare: ?napi.External(Blob),
};

fn makeBlob(size: usize) !napi.External(Blob) {
    const bytes = try napi.allocator.alloc(u8, size);
    errdefer napi.allocator.free(bytes);
    const blob = try napi.External(Blob).create(.{ .bytes = bytes });
    _ = live_blobs.fetchAdd(1, .monotonic);
    return blob;
}

fn ownedWork(size: u32) !Owned {
    defer _ = finished_blob_work.fetchAdd(1, .release);
    const blob = try makeBlob(size);
    const bytes = try napi.allocator.alloc(u8, size);
    @memset(bytes, 7);
    return .{ .blob = blob, .bytes = .{ .data = bytes, .allocator = napi.allocator }, .spare = try makeBlob(size) };
}

/// Makes native resources on a worker thread. If `signal` aborts after the
/// work has run, the result is never converted: napi-zig releases it.
pub fn ownedAsync(size: u32, signal: ?napi.AbortSignal) napi.Async(Owned) {
    return napi.Async(Owned).spawn(ownedWork, .{size}).cancelOn(signal);
}

/// How many `ownedAsync` work functions have finished.
pub fn ownedWorkFinished() u32 {
    return finished_blob_work.load(.acquire);
}

/// How many `Blob`s are alive (made and not yet released).
pub fn liveBlobs() i32 {
    return live_blobs.load(.monotonic);
}

/// The size of a blob, through its handle.
pub fn blobSize(blob: napi.External(Blob)) u32 {
    return @intCast(blob.ptr.bytes.len);
}

// --- arguments a task owns (`napi_task_owned`, 1.23) ---------------------------------

var live_jobs = std.atomic.Value(i32).init(0);

/// A job's own copy of its input, released by the task when it ends - or
/// at once, if the task cannot be made.
const Job = struct {
    bytes: []u8,

    pub const napi_task_owned = true;

    fn init(text: []const u8) !Job {
        const bytes = try napi.allocator.dupe(u8, text);
        _ = live_jobs.fetchAdd(1, .monotonic);
        return .{ .bytes = bytes };
    }

    pub fn deinit(self: *Job) void {
        napi.allocator.free(self.bytes);
        _ = live_jobs.fetchSub(1, .monotonic);
    }
};

fn jobWork(job: Job, fail: bool) !u32 {
    if (fail) return error.JobFailed;
    var sum: u32 = 0;
    for (job.bytes) |byte| sum +%= byte;
    return sum;
}

/// Sums the bytes of `text` on the thread pool, from a copy the task owns.
pub fn ownedJobAsync(text: []const u8, fail: bool, signal: ?napi.AbortSignal) !napi.Async(u32) {
    return napi.Async(u32).spawn(jobWork, .{ try Job.init(text), fail }).cancelOn(signal);
}

/// How many `Job`s are alive.
pub fn liveJobs() i32 {
    return live_jobs.load(.monotonic);
}

// --- rejections with a message and a code (1.23) -------------------------------------

fn parseWork(arena: std.mem.Allocator, text: []const u8) napi.Result(u32) {
    const n = std.fmt.parseInt(u32, text, 10) catch |err|
        return .failPrint(arena, "GenericFailure", "Parse '{s}' failed: {s}", .{ text, @errorName(err) });
    if (n == 0) return .{ .err = .{ .kind = .range_error, .code = "ERR_ZERO", .message = "zero is not allowed" } };
    return .{ .ok = n };
}

/// Rejects as napi-rs's `Error::new(Status::GenericFailure, msg)` would:
/// an `Error` with that message and `code`.
pub fn parseAsync(text: []const u8) napi.Async(napi.Result(u32)) {
    return .spawn(parseWork, .{text});
}

/// The same, synchronous: `.err` is thrown.
pub fn parseSync(alloc: std.mem.Allocator, text: []const u8) napi.Result(u32) {
    return parseWork(alloc, text);
}

/// A work function that may fail with a Zig error, too.
fn maybeFailWork(abrupt: bool) !napi.Result(void) {
    if (abrupt) return error.Unlucky;
    return .fail(null, "no code here");
}

pub fn maybeFail(abrupt: bool) napi.Async(napi.Result(void)) {
    return .spawn(maybeFailWork, .{abrupt});
}

/// A result whose conversion fails halfway: `n` is not a safe integer
/// (a `RangeError`), and the blobs after it were never converted - napi-zig
/// releases them (1.23; they leaked before).
pub const HalfConverted = struct {
    first: napi.External(Blob),
    n: u64,
    rest: [2]napi.External(Blob),
    tail: ?napi.External(Blob),
};

fn halfConvertedWork(n: u64) !HalfConverted {
    return .{ .first = try makeBlob(1), .n = n, .rest = .{ try makeBlob(2), try makeBlob(3) }, .tail = try makeBlob(4) };
}

pub fn halfConverted(n: u64) napi.Async(HalfConverted) {
    return .spawn(halfConvertedWork, .{n});
}

/// The same with a failing element in a slice.
fn halfConvertedListWork(arena: std.mem.Allocator) ![]const napi.Result(napi.External(Blob)) {
    const list = try arena.alloc(napi.Result(napi.External(Blob)), 4);
    list[0] = .{ .ok = try makeBlob(1) };
    list[1] = .fail("GenericFailure", "element 1 failed");
    list[2] = .{ .ok = try makeBlob(2) };
    list[3] = .{ .ok = try makeBlob(3) };
    return list;
}

pub fn halfConvertedList() napi.Async([]const napi.Result(napi.External(Blob))) {
    return .spawn(halfConvertedListWork, .{});
}

// --- promises ------------------------------------------------------------------

/// A promise settled by hand.
pub fn resolvedWith(env: napi.Env, value: i32) !napi.Promise(i32) {
    const deferred = try napi.Deferred(i32).init(env);
    try deferred.resolve(env, value);
    return deferred.promise();
}

const Doubler = struct {
    deferred: napi.Deferred(i32),

    fn onResolved(self: *Doubler, env: napi.Env, value: i32) !void {
        defer napi.allocator.destroy(self);
        try self.deferred.resolve(env, value * 2);
    }

    fn onRejected(self: *Doubler, env: napi.Env, reason: napi.Value) !void {
        defer napi.allocator.destroy(self);
        try self.deferred.rejectValue(env, reason);
    }
};

/// Awaits a JS promise (or thenable, or plain value) from Zig and returns a
/// new promise for twice its value.
pub fn doubleLater(env: napi.Env, input: napi.Promise(i32)) !napi.Promise(i32) {
    const state = try napi.allocator.create(Doubler);
    errdefer napi.allocator.destroy(state);
    state.* = .{ .deferred = try .init(env) };
    try input.then(state, Doubler.onResolved, Doubler.onRejected);
    return state.deferred.promise();
}

// --- thread-safe functions -----------------------------------------------------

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
    // spawn + detach, in a form that also works on threaded WebAssembly.
    try napi.spawnDetached(countdownThread, .{ from, progress });
}

/// Like `countdown`, as a job on the thread pool `Async` uses rather than
/// on a thread of its own.
pub fn countdownPooled(env: napi.Env, from: u32, progress: Progress) !void {
    errdefer progress.release();
    try napi.spawnOnPool(env, countdownThread, .{ from, progress });
}

/// Like `countdown`, with the callback first.
pub fn countdownFrom(progress: Progress, from: u32) !void {
    return countdown(from, progress);
}

// --- thread-safe functions that return (1.8) -----------------------------------

/// The callback answers with a number - or a promise of one.
const Ask = napi.ThreadsafeFunction(fn (u32) i64);

fn sumAnswersWork(alloc: std.mem.Allocator, ask: Ask, count: u32) !napi.Outcome(i64) {
    defer ask.release();
    var sum: i64 = 0;
    for (0..count) |i| switch (try ask.callWait(alloc, .{@intCast(i)})) {
        .returned => |answer| sum += answer,
        // Rejects with exactly what the callback threw.
        .threw => |thrown| return .{ .threw = thrown },
    };
    return .{ .returned = sum };
}

/// Asks `ask(0)`, `ask(1)`, ... `ask(count - 1)` from a pool thread, one
/// at a time, waiting for each answer; resolves with their sum.
pub fn sumAnswers(count: u32, ask: Ask) napi.Async(napi.Outcome(i64)) {
    return .spawn(sumAnswersWork, .{ ask, count });
}

fn askWithin(alloc: std.mem.Allocator, ask: Ask, timeout_ms: u32) !napi.Outcome(i64) {
    defer ask.release();
    const pending = try ask.start(.{1});
    errdefer pending.deinit();
    return pending.timedWait(alloc, @as(u64, timeout_ms) * std.time.ns_per_ms);
}

/// `ask(1)`, rejecting with `Timeout` if the answer takes longer than
/// `timeout_ms`.
pub fn askTimeout(timeout_ms: u32, ask: Ask) napi.Async(napi.Outcome(i64)) {
    return .spawn(askWithin, .{ ask, timeout_ms });
}

/// Waiting on the JS thread would deadlock: this throws `WouldDeadlock`.
pub fn askOnJsThread(alloc: std.mem.Allocator, ask: Ask) !i64 {
    defer ask.release();
    return (try ask.callWait(alloc, .{1})).unwrap();
}

const Rewrite = napi.ThreadsafeFunction(fn ([]const u8) []const u8);

fn rewriteWork(alloc: std.mem.Allocator, waker: napi.Waker, pending: Rewrite.Pending) !napi.Poll(napi.Outcome([]const u8)) {
    return switch (pending.poll(alloc, waker)) {
        .pending => .pending,
        .ready => |outcome| .{ .ready = try outcome },
    };
}

/// `rewrite(text)`, awaited by a task that holds no thread while JS runs.
pub fn rewriteAsync(text: []const u8, rewrite: Rewrite) !napi.Async(napi.Outcome([]const u8)) {
    defer rewrite.release();
    // Queued now; it runs on the JS thread once this call has returned.
    const pending = try rewrite.start(.{text});
    return .spawn(rewriteWork, .{pending});
}

/// A few bytes of plain arguments: sent without allocating (the data
/// pointer of the call carries them).
pub const Direction = enum { up, down };
const Pulse = napi.ThreadsafeFunction(fn (u16, i8, Direction) void);

fn pulseThread(count: u16, pulse: Pulse) void {
    defer pulse.release();
    for (0..count) |i| {
        const n: u16 = @intCast(i);
        pulse.callBlocking(.{ n, @as(i8, @intCast(@as(i32, @intCast(i % 256)) - 128)), if (i % 2 == 0) .up else .down }) catch return;
    }
}

/// Calls `pulse(i, (i % 256) - 128, i even ? 'up' : 'down')` for i in
/// 0..count from another thread.
pub fn pulses(count: u16, pulse: Pulse) !void {
    errdefer pulse.release();
    try napi.spawnDetached(pulseThread, .{ count, pulse });
}

const Report = napi.ThreadsafeFunction(fn (?anyerror, u32) void);

fn reportThread(fail: bool, report: Report) void {
    defer report.release();
    report.call(.{ if (fail) error.DiskFull else null, 7 }) catch {};
}

/// Calls `report(null, 7)` or `report(Error('DiskFull'), 7)` from another
/// thread (an err-first callback).
pub fn reportFrom(fail: bool, report: Report) !void {
    errdefer report.release();
    try napi.spawnDetached(reportThread, .{ fail, report });
}

const Echo = napi.ThreadsafeFunction(fn (napi.Captured) void);

fn echoThread(value: napi.Captured, echo: Echo) void {
    defer echo.release();
    echo.call(.{value}) catch value.deinit();
}

/// Hands `value` - any JS value - to another thread and back to `echo`.
pub fn echoLater(value: napi.Captured, echo: Echo) !void {
    errdefer echo.release();
    errdefer value.deinit();
    try napi.spawnDetached(echoThread, .{ value, echo });
}

// --- handles that outlive their env (#35) --------------------------------------

/// What a worker hands over before it exits, for another thread to use
/// and release afterwards (process-wide).
var late_held: struct {
    mutex: std.Io.Mutex = .init,
    captured: ?napi.Captured = null,
    callback: ?Progress = null,
    reader: ?HeldReader = null,
} = .{};

const HeldReader = napi.ReadableStreamReader([]const u8);

/// Keeps `value` - captured in the calling env - for `useHeldLate`.
pub fn holdCaptured(value: napi.Captured) void {
    late_held.mutex.lockUncancelable(io);
    defer late_held.mutex.unlock(io);
    if (late_held.captured) |old| old.deinit();
    late_held.captured = value;
}

/// Hands the held value back to JS - in the calling env.
pub fn takeHeld() ?napi.Captured {
    late_held.mutex.lockUncancelable(io);
    defer late_held.mutex.unlock(io);
    defer late_held.captured = null;
    return late_held.captured;
}

/// Keeps `callback` (a thread-safe function, which keeps the calling env's
/// event loop alive) for `useHeldLate`.
pub fn holdCallback(callback: Progress) void {
    late_held.mutex.lockUncancelable(io);
    defer late_held.mutex.unlock(io);
    if (late_held.callback) |old| old.release();
    late_held.callback = callback;
}

/// Keeps a reader of `stream` for `useHeldLate`.
pub fn holdStreamReader(stream: HeldReader) void {
    late_held.mutex.lockUncancelable(io);
    defer late_held.mutex.unlock(io);
    if (late_held.reader) |old| old.deinit();
    late_held.reader = stream;
}

/// What `useHeldLate` found.
pub const LateUse = struct {
    /// Captured values released.
    released: u32 = 0,
    /// How a call of the held callback ended: "ok" or the error's name.
    call: ?[]const u8 = null,
    /// How a cancel of the held reader ended.
    cancel: ?[]const u8 = null,
};

fn useHeldThread(result: *LateUse) void {
    late_held.mutex.lockUncancelable(io);
    defer late_held.mutex.unlock(io);
    if (late_held.captured) |value| {
        value.deinit();
        result.released += 1;
    }
    late_held.captured = null;
    if (late_held.callback) |callback| {
        result.call = if (callback.call(.{ 1, "late" })) "ok" else |err| @errorName(err);
        callback.release();
    }
    late_held.callback = null;
    if (late_held.reader) |reader| {
        result.cancel = if (reader.cancel("late")) |pending| blk: {
            pending.deinit();
            break :blk "ok";
        } else |err| @errorName(err);
        reader.deinit();
    }
    late_held.reader = null;
}

/// Uses and releases what was held, on a thread of its own (joined): the
/// env they belong to may be gone by now.
pub fn useHeldLate() !LateUse {
    var result: LateUse = .{};
    const thread = try std.Thread.spawn(napi.thread_config, useHeldThread, .{&result});
    thread.join();
    return result;
}

// --- a wait on a call whose env goes away (#44) ---------------------------------

/// A call into a worker that another thread waits for, while the worker
/// exits (process-wide).
var late_wait: struct {
    mutex: std.Io.Mutex = .init,
    /// The waiting thread, joined once it has a result.
    thread: ?std.Thread = null,
    /// How its wait ended: "returned", "threw" or the error's name.
    result: ?[]const u8 = null,
    /// A call `pollLateCall` polls.
    pending: ?Ask.Pending = null,
} = .{};

/// How `waitOnCall` waits for the answer.
pub const WaitMode = enum {
    /// `callWait` on a thread of its own.
    call_wait,
    /// `start` here, `Pending.wait` on a thread of its own.
    wait,
    /// `start` here, polled by the task `pollLateCall` makes.
    poll,
};

fn lateOutcome(outcome: anytype) []const u8 {
    const o = outcome catch |err| return @errorName(err);
    return switch (o) {
        .returned => "returned",
        .threw => |thrown| blk: {
            thrown.deinit();
            break :blk "threw";
        },
    };
}

fn lateWaitThread(ask: ?Ask, pending: ?Ask.Pending) void {
    const result = if (pending) |p| lateOutcome(p.wait(napi.allocator)) else blk: {
        defer ask.?.release();
        break :blk lateOutcome(ask.?.callWait(napi.allocator, .{1}));
    };
    late_wait.mutex.lockUncancelable(io);
    defer late_wait.mutex.unlock(io);
    late_wait.result = result;
}

/// Calls `ask(1)` and waits for the answer on another thread (or in a
/// task: `.poll`), however long it takes - e.g. for a promise that never
/// settles, in a worker that exits meanwhile.
pub fn waitOnCall(mode: WaitMode, ask: Ask) !void {
    late_wait.mutex.lockUncancelable(io);
    defer late_wait.mutex.unlock(io);
    if (mode == .call_wait) {
        errdefer ask.release();
        late_wait.thread = try std.Thread.spawn(napi.thread_config, lateWaitThread, .{ ask, null });
        return;
    }
    defer ask.release();
    const pending = try ask.start(.{1});
    if (mode == .poll) {
        late_wait.pending = pending;
        return;
    }
    errdefer pending.deinit();
    late_wait.thread = try std.Thread.spawn(napi.thread_config, lateWaitThread, .{ null, pending });
}

/// How the wait `waitOnCall` started on a thread ended, or null while it
/// still waits.
pub fn lateWaitResult() ?[]const u8 {
    late_wait.mutex.lockUncancelable(io);
    const result = late_wait.result orelse {
        late_wait.mutex.unlock(io);
        return null;
    };
    late_wait.result = null;
    const thread = late_wait.thread;
    late_wait.thread = null;
    late_wait.mutex.unlock(io);
    if (thread) |t| t.join();
    return result;
}

fn pollLateWork(alloc: std.mem.Allocator, waker: napi.Waker) !napi.Poll([]const u8) {
    late_wait.mutex.lockUncancelable(io);
    defer late_wait.mutex.unlock(io);
    const pending = late_wait.pending orelse return error.NothingPending;
    return switch (pending.poll(alloc, waker)) {
        .pending => .pending,
        .ready => |outcome| blk: {
            late_wait.pending = null;
            break :blk .{ .ready = lateOutcome(outcome) };
        },
    };
}

/// Waits - in this env, holding no thread - for the call that
/// `waitOnCall('poll', ...)` started; resolves with how its wait ended.
pub fn pollLateCall() napi.Async([]const u8) {
    return .spawn(pollLateWork, .{});
}

// --- a value of the addon's own per env (napi.InstanceData) -------------------

var per_env_deinits = std.atomic.Value(u32).init(0);
var next_env_label = std.atomic.Value(u32).init(1);

/// Made on first use in each env (its `init`), released with it.
const EnvState = struct {
    hits: u32 = 0,
    /// Allocated, so that the leak check sees a missing `deinit`.
    label: []u8,

    pub fn init() !EnvState {
        const n = next_env_label.fetchAdd(1, .monotonic);
        return .{ .label = try std.fmt.allocPrint(napi.allocator, "env {d}", .{n}) };
    }

    pub fn deinit(self: *EnvState, env: napi.Env) void {
        _ = env;
        napi.allocator.free(self.label);
        _ = per_env_deinits.fetchAdd(1, .monotonic);
    }
};

/// A second per-env value, made from its defaults: each type has a slot.
const EnvCounter = struct {
    count: i32 = 0,
};

/// Counts a hit in the calling env; returns its label and hits so far.
pub fn envHit(env: napi.Env) !struct { []const u8, u32 } {
    const state = try napi.InstanceData(EnvState).getOrInit(env);
    state.hits += 1;
    return .{ state.label, state.hits };
}

/// Replaces the calling env's state (the old one's `deinit` runs).
pub fn envReset(env: napi.Env, label: []const u8) !void {
    _ = try napi.InstanceData(EnvState).set(env, .{ .label = try napi.allocator.dupe(u8, label) });
}

/// Takes the calling env's state away (null if it has none): its hits.
pub fn envTake(env: napi.Env) ?u32 {
    var state = napi.InstanceData(EnvState).take(env) orelse return null;
    defer state.deinit(env);
    return state.hits;
}

/// Adds `by` to the calling env's counter.
pub fn envCount(env: napi.Env, by: i32) !i32 {
    const counter = try napi.InstanceData(EnvCounter).getOrInit(env);
    counter.count += by;
    return counter.count;
}

/// How many `EnvState` values have been released (process-wide).
pub fn envStateDeinits() u32 {
    return per_env_deinits.load(.monotonic);
}

/// Whether this build checks for misuse (Debug, ReleaseSafe).
pub fn runtimeSafety() bool {
    return std.debug.runtime_safety;
}

var foreign_instance_data: u64 = 0;

/// What napi-zig must not be done to: the env's instance data replaced by
/// a raw `napi_set_instance_data`. Then uses the env's state.
pub fn clobberInstanceData(env: napi.Env) !void {
    _ = try napi.InstanceData(EnvCounter).getOrInit(env);
    _ = napi.c.napi_set_instance_data(env.raw, &foreign_instance_data, null, null);
    _ = try napi.InstanceData(EnvCounter).getOrInit(env);
}

// --- pool jobs that wait without a thread (1.8) --------------------------------

/// A gate that pool jobs wait at (process-wide).
var pool_gate: struct {
    mutex: std.Io.Mutex = .init,
    open: bool = false,
    waiters: [64]napi.Waker = undefined,
    waiting: usize = 0,
    runs: u32 = 0,
} = .{};

fn gatedJob(waker: napi.Waker, id: u32, report: Progress) !napi.Poll(void) {
    {
        pool_gate.mutex.lockUncancelable(io);
        defer pool_gate.mutex.unlock(io);
        pool_gate.runs += 1;
        if (!pool_gate.open) {
            if (pool_gate.waiting == pool_gate.waiters.len) return error.TooManyWaiters;
            pool_gate.waiters[pool_gate.waiting] = waker;
            pool_gate.waiting += 1;
            return .pending; // the pool thread is free again
        }
    }
    defer report.release();
    try report.call(.{ id, "through" });
    return .{ .ready = {} };
}

/// A job on the `Async` pool that waits for `openPoolGate` without holding
/// a pool thread, then calls `report(id, 'through')`.
pub fn waitAtPoolGate(env: napi.Env, id: u32, report: Progress) !void {
    errdefer report.release();
    try napi.spawnOnPool(env, gatedJob, .{ id, report });
}

/// Opens (or closes again) the gate; opening wakes every waiting job.
pub fn setPoolGate(open: bool) void {
    var wake: [64]napi.Waker = undefined;
    var count: usize = 0;
    {
        pool_gate.mutex.lockUncancelable(io);
        defer pool_gate.mutex.unlock(io);
        pool_gate.open = open;
        if (open) {
            count = pool_gate.waiting;
            @memcpy(wake[0..count], pool_gate.waiters[0..count]);
            pool_gate.waiting = 0;
        }
    }
    for (wake[0..count]) |w| w.wake();
}

/// How many times gated jobs have run (a parked job runs once more when
/// woken).
pub fn poolGateRuns() u32 {
    pool_gate.mutex.lockUncancelable(io);
    defer pool_gate.mutex.unlock(io);
    return pool_gate.runs;
}

// --- env cleanup hooks ---------------------------------------------------------

var teardowns = std.atomic.Value(u32).init(0);

fn onTeardown(counter: *std.atomic.Value(u32)) void {
    _ = counter.fetchAdd(1, .monotonic);
}

/// Registers a hook that runs when the calling env (e.g. a worker thread)
/// shuts down.
pub fn trackTeardown(env: napi.Env) !void {
    try env.addCleanupHook(&teardowns, onTeardown);
}

pub fn teardownCount() u32 {
    return teardowns.load(.monotonic);
}

// --- async iterators -----------------------------------------------------------

var live_async_iterators = std.atomic.Value(i32).init(0);

const Squares = struct {
    next_value: u32 = 0,
    limit: u32,
    work_per_item: u64,

    /// Runs on the thread pool, one call per `await`.
    pub fn next(self: *Squares) ?u32 {
        if (self.next_value == self.limit) return null;
        var i: u64 = 0;
        while (i < self.work_per_item) : (i += 1) std.atomic.spinLoopHint(); // stands in for real work
        defer self.next_value += 1;
        return self.next_value * self.next_value;
    }

    pub fn deinit(_: *Squares) void {
        _ = live_async_iterators.fetchSub(1, .monotonic);
    }
};

/// `for await (const n of squares(5))` - each value is produced off the JS thread.
pub fn squares(limit: u32, work_per_item: ?u32) napi.AsyncIterator(Squares) {
    _ = live_async_iterators.fetchAdd(1, .monotonic);
    return .{ .state = .{ .limit = limit, .work_per_item = work_per_item orelse 0 } };
}

const Chunks = struct {
    text: []u8,
    offset: usize = 0,
    size: usize,

    pub fn next(self: *Chunks, alloc: std.mem.Allocator) !?[]const u8 {
        if (self.offset >= self.text.len) return null;
        const end = @min(self.offset + self.size, self.text.len);
        const chunk = self.text[self.offset..end];
        self.offset = end;
        if (std.mem.indexOfScalar(u8, chunk, '!') != null) return error.BadChunk;
        return try std.ascii.allocUpperString(alloc, chunk);
    }

    pub fn deinit(self: *Chunks) void {
        napi.allocator.free(self.text);
        _ = live_async_iterators.fetchSub(1, .monotonic);
    }
};

/// Yields `text` upper-cased in pieces of `size` bytes; a piece containing
/// `!` fails. Feed it to `stream.Readable.from` for a stream.
pub fn upperChunks(text: []const u8, size: u32) !napi.AsyncIterator(Chunks) {
    if (size == 0) return error.EmptyChunk;
    const copy = try napi.allocator.dupe(u8, text);
    _ = live_async_iterators.fetchAdd(1, .monotonic);
    return .{ .state = .{ .text = copy, .size = size } };
}

pub fn liveAsyncIterators() i32 {
    return live_async_iterators.load(.monotonic);
}

// --- when deinit runs (1.15) ------------------------------------------------------

var probe_deinits = std.atomic.Value(u32).init(0);
/// A `Probe` step is running and waits for `releaseProbe`.
var probe_held = std.atomic.Value(bool).init(false);
var probe_release = std.atomic.Value(bool).init(false);

const Probe = struct {
    next_value: u32 = 0,
    limit: u32,
    /// `next` fails here (null: never).
    fail_at: ?u32,
    /// `next` waits for `releaseProbe` before producing this value.
    hold_at: ?u32,
    /// Cleared by `deinit`: a step after it would see it.
    alive: bool = true,

    pub fn next(self: *Probe) !?u32 {
        if (!self.alive) @panic("Probe.next after deinit");
        if (self.hold_at == self.next_value) {
            probe_held.store(true, .release);
            while (!probe_release.load(.acquire)) std.atomic.spinLoopHint();
            probe_release.store(false, .monotonic);
            probe_held.store(false, .release);
        }
        if (self.fail_at == self.next_value) return error.ProbeFailed;
        if (self.next_value == self.limit) return null;
        defer self.next_value += 1;
        return self.next_value;
    }

    pub fn deinit(self: *Probe) void {
        if (!self.alive) @panic("Probe.deinit twice");
        self.alive = false;
        _ = probe_deinits.fetchAdd(1, .monotonic);
    }
};

/// Counts to `limit`, failing at `fail_at` and pausing before `hold_at`
/// until `releaseProbe()`; reads `read_ahead` ahead. Counts its `deinit`s
/// in `probeDeinits`.
pub fn probe(limit: u32, fail_at: ?u32, hold_at: ?u32, read_ahead: ?u32) napi.AsyncIterator(Probe) {
    return .{ .state = .{ .limit = limit, .fail_at = fail_at, .hold_at = hold_at }, .read_ahead = read_ahead orelse 0 };
}

/// `probe` as a `ReadableStream`.
pub fn probeStream(limit: u32, high_water_mark: ?u32) napi.ReadableStream(Probe) {
    return .{ .state = .{ .limit = limit, .fail_at = null, .hold_at = null }, .high_water_mark = high_water_mark orelse 1 };
}

/// How many `Probe`s have run `deinit`.
pub fn probeDeinits() u32 {
    return probe_deinits.load(.monotonic);
}

/// Whether a `Probe` step waits for `releaseProbe`.
pub fn probeHeld() bool {
    return probe_held.load(.acquire);
}

/// Lets the waiting `Probe` step go on.
pub fn releaseProbe() void {
    probe_release.store(true, .release);
}

// --- read-ahead -----------------------------------------------------------------

var counted = std.atomic.Value(u32).init(0);

const Counting = struct {
    next_value: u32 = 0,
    limit: u32,

    pub fn next(self: *Counting) ?u32 {
        if (self.next_value == self.limit) return null;
        _ = counted.fetchAdd(1, .monotonic);
        defer self.next_value += 1;
        return self.next_value;
    }
};

/// Counts to `limit`, producing up to `read_ahead` values before they are
/// asked for: a bounded buffer that pauses the producer when it is full.
pub fn countTo(limit: u32, read_ahead: u32) napi.AsyncIterator(Counting) {
    counted.store(0, .monotonic);
    return .{ .state = .{ .limit = limit }, .read_ahead = read_ahead };
}

/// How many values the last `countTo` iterator has produced so far.
pub fn countedSoFar() u32 {
    return counted.load(.monotonic);
}

const FailingCount = struct {
    next_value: u32 = 0,
    fail_at: u32,

    pub fn next(self: *FailingCount) !?u32 {
        if (self.next_value == self.fail_at) return error.CountFailed;
        defer self.next_value += 1;
        return self.next_value;
    }
};

/// Yields 0, 1, ... and fails at `fail_at`, reading `read_ahead` ahead.
pub fn countThenFail(fail_at: u32, read_ahead: u32) napi.AsyncIterator(FailingCount) {
    return .{ .state = .{ .fail_at = fail_at }, .read_ahead = read_ahead };
}

// --- a ReadableStream made in Zig (napi.ReadableStream, 1.11) -------------------------

/// Counts to `limit` as a `ReadableStream<number>`, pulled by the stream:
/// it produces only while fewer than `high_water_mark` values are queued.
/// (Shares `countedSoFar` with `countTo`.)
pub fn countStream(limit: u32, high_water_mark: ?u32) napi.ReadableStream(Counting) {
    counted.store(0, .monotonic);
    return .{ .state = .{ .limit = limit }, .high_water_mark = high_water_mark orelse 1 };
}

/// `countStream` built with another `ReadableStream` class (a subclass or
/// a polyfill) instead of the global one.
pub fn countStreamOf(stream_class: napi.Typed(napi.Value, "typeof ReadableStream"), limit: u32) napi.ReadableStream(Counting) {
    counted.store(0, .monotonic);
    return .{ .state = .{ .limit = limit }, .class = stream_class.value };
}

/// `text` upper-cased in pieces of `size` bytes as a byte stream; a piece
/// containing `!` errors the stream. Counted in `liveAsyncIterators`.
pub fn upperStream(text: []const u8, size: u32) !napi.ReadableStream(ByteChunks) {
    if (size == 0) return error.EmptyChunk;
    const copy = try napi.allocator.dupe(u8, text);
    _ = live_async_iterators.fetchAdd(1, .monotonic);
    return .{ .state = .{ .inner = .{ .text = copy, .size = size } } };
}

const ByteChunks = struct {
    inner: Chunks,

    pub fn next(self: *ByteChunks, alloc: std.mem.Allocator) !?napi.Bytes {
        const chunk = try self.inner.next(alloc) orelse return null;
        return .{ .data = chunk };
    }

    pub fn deinit(self: *ByteChunks) void {
        self.inner.deinit();
    }
};

// --- streams --------------------------------------------------------------------

/// What a `Tally` and the sinks it hands out share.
const TallyShared = struct {
    bytes: std.atomic.Value(usize) = .init(0),
    chunks: std.atomic.Value(u32) = .init(0),
    checksum: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),

    fn release(shared: *TallyShared) void {
        if (shared.refs.fetchSub(1, .acq_rel) == 1) napi.allocator.destroy(shared);
    }
};

var live_sinks = std.atomic.Value(i32).init(0);

/// Consumes byte chunks on the thread pool.
const TallySink = struct {
    shared: *TallyShared,
    fail_on: ?u8,

    pub fn write(self: *TallySink, chunk: napi.Bytes) !void {
        for (chunk.data) |byte| {
            if (self.fail_on == byte) return error.RejectedByte;
            self.shared.checksum.store(self.shared.checksum.load(.monotonic) *% 31 +% byte, .monotonic);
        }
        _ = self.shared.bytes.fetchAdd(chunk.data.len, .monotonic);
        _ = self.shared.chunks.fetchAdd(1, .release);
    }

    pub fn close(self: *TallySink) void {
        self.shared.closed.store(true, .release);
    }

    pub fn abort(self: *TallySink) void {
        self.shared.aborted.store(true, .release);
    }

    pub fn deinit(self: *TallySink) void {
        self.shared.release();
        _ = live_sinks.fetchSub(1, .monotonic);
    }
};

/// Counts the bytes written to its sinks.
pub const Tally = struct {
    _shared: *TallyShared,

    pub fn init() !Tally {
        const shared = try napi.allocator.create(TallyShared);
        shared.* = .{};
        return .{ ._shared = shared };
    }

    pub fn deinit(self: *Tally) void {
        self._shared.release();
    }

    /// A `WritableStream` of bytes; a chunk containing `fail_on` fails.
    pub fn sink(self: *Tally, high_water_mark: ?u32, fail_on: ?u8) napi.Sink(TallySink) {
        _ = self._shared.refs.fetchAdd(1, .monotonic);
        _ = live_sinks.fetchAdd(1, .monotonic);
        return .{
            .state = .{ .shared = self._shared, .fail_on = fail_on },
            .high_water_mark = high_water_mark orelse 1,
        };
    }

    pub fn bytes(self: *const Tally) usize {
        return self._shared.bytes.load(.monotonic);
    }

    pub fn chunks(self: *const Tally) u32 {
        return self._shared.chunks.load(.acquire);
    }

    pub fn checksum(self: *const Tally) u32 {
        return self._shared.checksum.load(.monotonic);
    }

    pub fn closed(self: *const Tally) bool {
        return self._shared.closed.load(.acquire);
    }

    pub fn aborted(self: *const Tally) bool {
        return self._shared.aborted.load(.acquire);
    }
};

/// Sinks, line splitters and pipes not yet collected.
pub fn liveSinks() i32 {
    return live_sinks.load(.monotonic);
}

/// The most complete lines any splitter has held at once.
var max_lines_held = std.atomic.Value(u32).init(0);

/// A transform: bytes in, lines out. `write` appends to a buffer, `next`
/// cuts the next line off it; both run on the pool, one at a time.
const LineSplitter = struct {
    pending: std.ArrayList(u8) = .empty,
    start: usize = 0,
    input_ended: bool = false,

    pub fn write(self: *LineSplitter, chunk: napi.Bytes) !void {
        if (std.mem.indexOfScalar(u8, chunk.data, 0) != null) return error.NulByte;
        // Drop what has been consumed before growing the buffer.
        self.pending.replaceRangeAssumeCapacity(0, self.start, &.{});
        self.start = 0;
        try self.pending.appendSlice(napi.allocator, chunk.data);
        const held: u32 = @intCast(std.mem.count(u8, self.pending.items, "\n"));
        _ = max_lines_held.fetchMax(held, .monotonic);
    }

    /// The next complete line; null until more input (or, at the end,
    /// the last unterminated line, then null for good).
    pub fn next(self: *LineSplitter, alloc: std.mem.Allocator) !?[]const u8 {
        const rest = self.pending.items[self.start..];
        if (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
            self.start += end + 1;
            if (std.mem.eql(u8, rest[0..end], "boom")) return error.Boom;
            return try alloc.dupe(u8, rest[0..end]);
        }
        if (self.input_ended and rest.len > 0) {
            self.start = self.pending.items.len;
            return try alloc.dupe(u8, rest);
        }
        return null;
    }

    pub fn close(self: *LineSplitter) void {
        self.input_ended = true;
    }

    pub fn deinit(self: *LineSplitter) void {
        self.pending.deinit(napi.allocator);
        _ = live_sinks.fetchSub(1, .monotonic);
    }
};

/// `{ readable, writable }`: write bytes, read lines.
pub fn lineSplitter(readable_high_water_mark: ?u32) napi.Duplex(LineSplitter) {
    _ = live_sinks.fetchAdd(1, .monotonic);
    return .{ .state = .{}, .readable_high_water_mark = readable_high_water_mark orelse 1 };
}

pub fn maxLinesHeld() u32 {
    return max_lines_held.swap(0, .monotonic);
}

// --- a concurrent duplex ----------------------------------------------------------

/// What pipes block with. napi-zig's pool threads are not tasks of an `Io`
/// instance; the futexes of the process-wide one work from any thread.
const io = std.Io.Threaded.global_single_threaded.io();

/// The most messages any pipe has held at once, and how many its `next`
/// has handed out in all (reset by `pipeStats`).
var pipe_max_held = std.atomic.Value(u32).init(0);
var pipe_taken = std.atomic.Value(u32).init(0);
var pipe_aborts = std.atomic.Value(u32).init(0);

/// A bounded in-memory pipe from the writable side to the readable side,
/// which is what a socket looks like from the inside: `write` blocks while
/// the pipe is full, `next` while it is empty, at the same time on two
/// pool threads. Messages come out as they went in, except that "end"
/// ends the readable side, "boom" fails it and "refused" fails the
/// writing side.
const Pipe = struct {
    pub const napi_duplex = .concurrent;

    capacity: u32,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    messages: std.ArrayList([]u8) = .empty,
    /// Index of the oldest message in `messages`.
    head: usize = 0,
    closed: bool = false,
    aborted: bool = false,

    fn held(self: *const Pipe) usize {
        return self.messages.items.len - self.head;
    }

    pub fn write(self: *Pipe, message: []const u8) !void {
        if (std.mem.eql(u8, message, "refused")) return error.Refused;
        const owned = try napi.allocator.dupe(u8, message);
        errdefer napi.allocator.free(owned);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.held() >= self.capacity and !self.aborted) self.changed.waitUncancelable(io, &self.mutex);
        if (self.aborted) return error.Aborted;
        try self.messages.append(napi.allocator, owned);
        _ = pipe_max_held.fetchMax(@intCast(self.held()), .monotonic);
        self.changed.broadcast(io);
    }

    /// The next message; waits for one. Null - the end of the readable
    /// side - once the writable side is closed and everything has been
    /// read, or at an "end" message.
    pub fn next(self: *Pipe, alloc: std.mem.Allocator) !?[]const u8 {
        const message = taken: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            while (self.held() == 0 and !self.closed and !self.aborted) self.changed.waitUncancelable(io, &self.mutex);
            if (self.aborted) return error.Aborted;
            if (self.held() == 0) return null;
            const message = self.messages.items[self.head];
            self.head += 1;
            if (self.head == self.messages.items.len) {
                self.messages.clearRetainingCapacity();
                self.head = 0;
            }
            // (Counted before a waiting write can see the room it makes.)
            _ = pipe_taken.fetchAdd(1, .monotonic);
            self.changed.broadcast(io);
            break :taken message;
        };
        defer napi.allocator.free(message);
        if (std.mem.eql(u8, message, "boom")) return error.Boom;
        // The readable side ends on its own; the writable side carries on.
        if (std.mem.eql(u8, message, "end")) return null;
        return try alloc.dupe(u8, message);
    }

    /// The writable side has ended: `next` ends once the pipe is empty.
    pub fn close(self: *Pipe) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.changed.broadcast(io);
    }

    /// On the JS thread, while `next` or `write` may be waiting: wakes them.
    pub fn abort(self: *Pipe) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.aborted = true;
        self.changed.broadcast(io);
        _ = pipe_aborts.fetchAdd(1, .monotonic);
    }

    pub fn deinit(self: *Pipe) void {
        for (self.messages.items[self.head..]) |message| napi.allocator.free(message);
        self.messages.deinit(napi.allocator);
        _ = live_sinks.fetchSub(1, .monotonic);
    }
};

/// `{ readable, writable }` over a pipe holding up to `capacity` messages
/// (default 4): reads and writes run concurrently, like a socket's. The
/// readable side reads on demand unless given a high-water mark.
pub fn pipe(capacity: ?u32, readable_high_water_mark: ?u32) napi.Duplex(Pipe) {
    _ = live_sinks.fetchAdd(1, .monotonic);
    var duplex: napi.Duplex(Pipe) = .{ .state = .{ .capacity = @max(capacity orelse 4, 1) } };
    if (readable_high_water_mark) |hwm| duplex.readable_high_water_mark = hwm;
    return duplex;
}

pub const PipeStats = struct {
    /// The most messages a pipe has held at once.
    max_held: u32,
    /// Messages handed to the readable sides.
    taken: u32,
    /// `abort` calls.
    aborts: u32,
};

/// What pipes have done since the last call.
pub fn pipeStats() PipeStats {
    return .{
        .max_held = pipe_max_held.swap(0, .monotonic),
        .taken = pipe_taken.swap(0, .monotonic),
        .aborts = pipe_aborts.swap(0, .monotonic),
    };
}

// --- a concurrent duplex that waits without a thread ------------------------------

var channel_waiting_reads = std.atomic.Value(u32).init(0);
var channel_waiting_writes = std.atomic.Value(u32).init(0);
var channel_aborts = std.atomic.Value(u32).init(0);

/// `Pipe` again, but no step ever blocks a pool thread: `next` on an empty
/// channel and `write` to a full one return `.pending`, and whatever
/// changes the channel calls `waker.wake()` - from the other step's
/// thread, or from the JS thread in `close` - so the engine runs the
/// waiting step again. Any number of channels can wait at once, whatever
/// the size of the pool. Same messages as `Pipe`: "end" ends the readable
/// side, "boom" fails it and "refused" fails the writing side.
const Channel = struct {
    pub const napi_duplex = .concurrent;

    capacity: u32,
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    closed: bool = false,
    aborted: bool = false,
    /// The stream's waker (the same one for both sides); null until a step
    /// has run.
    waker: ?napi.Waker = null,
    /// What `channelStats` counts: a step that returned `.pending` and has
    /// not got what it waits for yet.
    reader_waiting: bool = false,
    writer_waiting: bool = false,

    fn held(self: *const Channel) usize {
        return self.messages.items.len - self.head;
    }

    fn waiting(flag: *bool, counter: *std.atomic.Value(u32), now: bool) void {
        if (flag.* == now) return;
        flag.* = now;
        _ = if (now) counter.fetchAdd(1, .monotonic) else counter.fetchSub(1, .monotonic);
    }

    pub fn write(self: *Channel, waker: napi.Waker, message: []const u8) !napi.Poll(void) {
        if (std.mem.eql(u8, message, "refused")) return error.Refused;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.aborted) return error.Aborted;
        self.waker = waker;
        if (self.held() >= self.capacity) {
            // Woken by `next` when it makes room.
            waiting(&self.writer_waiting, &channel_waiting_writes, true);
            return .pending;
        }
        waiting(&self.writer_waiting, &channel_waiting_writes, false);
        const owned = try napi.allocator.dupe(u8, message);
        errdefer napi.allocator.free(owned);
        try self.messages.append(napi.allocator, owned);
        // A read may be waiting for this.
        waker.wake();
        return .{ .ready = {} };
    }

    /// The next message, or `.pending` while there is none. Null - the end
    /// of the readable side - as for `Pipe`.
    pub fn next(self: *Channel, alloc: std.mem.Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
        const message = taken: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.aborted) return error.Aborted;
            self.waker = waker;
            if (self.held() == 0) {
                if (self.closed) {
                    waiting(&self.reader_waiting, &channel_waiting_reads, false);
                    return .{ .ready = null };
                }
                // Woken by `write` or `close`.
                waiting(&self.reader_waiting, &channel_waiting_reads, true);
                return .pending;
            }
            waiting(&self.reader_waiting, &channel_waiting_reads, false);
            const message = self.messages.items[self.head];
            self.head += 1;
            if (self.head == self.messages.items.len) {
                self.messages.clearRetainingCapacity();
                self.head = 0;
            }
            // A write may be waiting for the room - unless this read is
            // about to fail: the error tears the stream down and ends that
            // write with it, whereas a wake could let it complete first.
            if (!std.mem.eql(u8, message, "boom")) waker.wake();
            break :taken message;
        };
        defer napi.allocator.free(message);
        if (std.mem.eql(u8, message, "boom")) return error.Boom;
        if (std.mem.eql(u8, message, "end")) return .{ .ready = null };
        return .{ .ready = try alloc.dupe(u8, message) };
    }

    /// On the pool, like a write: a read waiting on an empty channel ends.
    pub fn close(self: *Channel) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        if (self.waker) |waker| waker.wake();
    }

    /// On the JS thread at teardown. Nothing blocks, so there is nothing
    /// to wake: the engine ends steps that are parked by itself.
    pub fn abort(self: *Channel) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.aborted = true;
        waiting(&self.reader_waiting, &channel_waiting_reads, false);
        waiting(&self.writer_waiting, &channel_waiting_writes, false);
        _ = channel_aborts.fetchAdd(1, .monotonic);
    }

    pub fn deinit(self: *Channel) void {
        waiting(&self.reader_waiting, &channel_waiting_reads, false);
        waiting(&self.writer_waiting, &channel_waiting_writes, false);
        for (self.messages.items[self.head..]) |message| napi.allocator.free(message);
        self.messages.deinit(napi.allocator);
        _ = live_sinks.fetchSub(1, .monotonic);
    }
};

/// `{ readable, writable }` over a channel holding up to `capacity`
/// messages (default 4), like `pipe`, but whose steps wait without holding
/// a pool thread.
pub fn channel(capacity: ?u32, readable_high_water_mark: ?u32) napi.Duplex(Channel) {
    _ = live_sinks.fetchAdd(1, .monotonic);
    var duplex: napi.Duplex(Channel) = .{ .state = .{ .capacity = @max(capacity orelse 4, 1) } };
    if (readable_high_water_mark) |hwm| duplex.readable_high_water_mark = hwm;
    return duplex;
}

pub const ChannelStats = struct {
    /// Channels whose read returned `.pending` and still waits.
    waiting_reads: u32,
    /// Channels whose write returned `.pending` and still waits.
    waiting_writes: u32,
    /// `abort` calls so far.
    aborts: u32,
};

pub fn channelStats() ChannelStats {
    return .{
        .waiting_reads = channel_waiting_reads.load(.monotonic),
        .waiting_writes = channel_waiting_writes.load(.monotonic),
        .aborts = channel_aborts.load(.monotonic),
    };
}

// --- an async iterator that waits without a thread -------------------------------

var feed_waiting_reads = std.atomic.Value(u32).init(0);

/// What a `Feed` and its reader share: messages pushed from JS (or from
/// another thread) and the reader's waker.
const FeedShared = struct {
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    ended: bool = false,
    failed: bool = false,
    /// The reader's waker, while it has one: a waker is only valid until
    /// its iterator's `deinit` returns, which clears it.
    waker: ?napi.Waker = null,
    has_reader: bool = false,
    /// A `next` returned `.pending` and has not got its message yet.
    reader_waiting: bool = false,
    refs: std.atomic.Value(u32) = .init(1),

    fn release(shared: *FeedShared) void {
        if (shared.refs.fetchSub(1, .acq_rel) != 1) return;
        for (shared.messages.items[shared.head..]) |message| napi.allocator.free(message);
        shared.messages.deinit(napi.allocator);
        napi.allocator.destroy(shared);
    }

    fn setWaiting(shared: *FeedShared, now: bool) void {
        if (shared.reader_waiting == now) return;
        shared.reader_waiting = now;
        _ = if (now) feed_waiting_reads.fetchAdd(1, .monotonic) else feed_waiting_reads.fetchSub(1, .monotonic);
    }

    /// Any thread. Wakes the reader if it waits.
    fn push(shared: *FeedShared, text: []const u8) !void {
        const owned = try napi.allocator.dupe(u8, text);
        errdefer napi.allocator.free(owned);
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        try shared.messages.append(napi.allocator, owned);
        if (shared.waker) |waker| waker.wake();
    }

    fn finish(shared: *FeedShared, failed: bool) void {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.ended = true;
        shared.failed = failed;
        if (shared.waker) |waker| waker.wake();
    }
};

/// The consuming end of a `Feed`: `next` returns `.pending` while there is
/// nothing to read, and whoever pushes calls the waker.
const FeedReader = struct {
    shared: *FeedShared,

    pub fn next(self: *FeedReader, alloc: std.mem.Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
        const shared = self.shared;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.waker = waker;
        if (shared.head == shared.messages.items.len) {
            if (shared.ended) {
                shared.setWaiting(false);
                if (shared.failed) return error.FeedFailed;
                return .{ .ready = null };
            }
            shared.setWaiting(true);
            return .pending;
        }
        shared.setWaiting(false);
        const message = shared.messages.items[shared.head];
        shared.head += 1;
        if (shared.head == shared.messages.items.len) {
            shared.messages.clearRetainingCapacity();
            shared.head = 0;
        }
        defer napi.allocator.free(message);
        return .{ .ready = try alloc.dupe(u8, message) };
    }

    pub fn deinit(self: *FeedReader) void {
        {
            self.shared.mutex.lockUncancelable(io);
            defer self.shared.mutex.unlock(io);
            self.shared.waker = null;
            self.shared.has_reader = false;
            self.shared.setWaiting(false);
        }
        self.shared.release();
        _ = live_async_iterators.fetchSub(1, .monotonic);
    }
};

fn pushLater(shared: *FeedShared, text: []u8) void {
    defer shared.release();
    defer napi.allocator.free(text);
    shared.push(text) catch {};
}

/// Messages pushed from JS, read with `for await` from `reader()`: the
/// reader's steps wait without holding a pool thread (`napi.Poll`).
pub const Feed = struct {
    _shared: *FeedShared,

    pub fn init() !Feed {
        const shared = try napi.allocator.create(FeedShared);
        shared.* = .{};
        return .{ ._shared = shared };
    }

    pub fn deinit(self: *Feed) void {
        self._shared.release();
    }

    pub fn push(self: *Feed, text: []const u8) !void {
        try self._shared.push(text);
    }

    /// Pushes from a thread of its own: the wake comes from that thread.
    pub fn pushFromThread(self: *Feed, text: []const u8) !void {
        const copy = try napi.allocator.dupe(u8, text);
        errdefer napi.allocator.free(copy);
        _ = self._shared.refs.fetchAdd(1, .monotonic);
        errdefer _ = self._shared.refs.fetchSub(1, .monotonic);
        try napi.spawnDetached(pushLater, .{ self._shared, copy });
    }

    /// No more messages: the reader ends once it has read the rest.
    pub fn end(self: *Feed) void {
        self._shared.finish(false);
    }

    /// The reader fails once it has read the rest.
    pub fn fail(self: *Feed) void {
        self._shared.finish(true);
    }

    /// The feed's one reader as a `ReadableStream<string>`: its steps wait
    /// without a thread, and a cancel ends a waiting one.
    pub fn stream(self: *Feed, high_water_mark: ?u32) !napi.ReadableStream(FeedReader) {
        const iterator = try self.reader(0);
        return .{ .state = iterator.state, .high_water_mark = high_water_mark orelse 1 };
    }

    /// The feed's one reader, reading up to `read_ahead` messages ahead.
    pub fn reader(self: *Feed, read_ahead: ?u32) !napi.AsyncIterator(FeedReader) {
        {
            self._shared.mutex.lockUncancelable(io);
            defer self._shared.mutex.unlock(io);
            if (self._shared.has_reader) return error.AlreadyReading;
            self._shared.has_reader = true;
        }
        _ = self._shared.refs.fetchAdd(1, .monotonic);
        _ = live_async_iterators.fetchAdd(1, .monotonic);
        return .{ .state = .{ .shared = self._shared }, .read_ahead = read_ahead orelse 0 };
    }
};

/// Feed readers whose `next` returned `.pending` and still waits.
pub fn feedWaitingReads() u32 {
    return feed_waiting_reads.load(.monotonic);
}

// --- a sink that waits without a thread --------------------------------------------

var outbox_waiting_writes = std.atomic.Value(u32).init(0);
var outbox_waiting_closes = std.atomic.Value(u32).init(0);
var outbox_aborts = std.atomic.Value(u32).init(0);

const OutboxShared = struct {
    mutex: std.Io.Mutex = .init,
    capacity: u32,
    messages: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    closed: bool = false,
    aborted: bool = false,
    /// The waker of the sink that wrote last: the one `take` makes room
    /// for. (Each sink's own is only valid until its `deinit` returns.)
    waker: ?napi.Waker = null,
    refs: std.atomic.Value(u32) = .init(1),

    fn held(shared: *const OutboxShared) usize {
        return shared.messages.items.len - shared.head;
    }

    fn release(shared: *OutboxShared) void {
        if (shared.refs.fetchSub(1, .acq_rel) != 1) return;
        for (shared.messages.items[shared.head..]) |message| napi.allocator.free(message);
        shared.messages.deinit(napi.allocator);
        napi.allocator.destroy(shared);
    }
};

fn setFlag(flag: *bool, counter: *std.atomic.Value(u32), now: bool) void {
    if (flag.* == now) return;
    flag.* = now;
    _ = if (now) counter.fetchAdd(1, .monotonic) else counter.fetchSub(1, .monotonic);
}

/// A sink into a bounded outbox that JS empties with `take()`: a write to
/// a full outbox and a close before it is empty (a flush) return
/// `.pending`, and `take` wakes them.
const OutboxSink = struct {
    shared: *OutboxShared,
    /// This sink's step returned `.pending` and still waits (what
    /// `outboxStats` counts).
    write_waiting: bool = false,
    close_waiting: bool = false,
    /// This sink's waker, once a step has run.
    waker: ?napi.Waker = null,

    pub fn write(self: *OutboxSink, waker: napi.Waker, message: []const u8) !napi.Poll(void) {
        if (std.mem.eql(u8, message, "refused")) return error.Refused;
        const shared = self.shared;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (shared.aborted) return error.Aborted;
        self.waker = waker;
        shared.waker = waker;
        if (shared.held() >= shared.capacity) {
            setFlag(&self.write_waiting, &outbox_waiting_writes, true);
            return .pending;
        }
        setFlag(&self.write_waiting, &outbox_waiting_writes, false);
        const owned = try napi.allocator.dupe(u8, message);
        errdefer napi.allocator.free(owned);
        try shared.messages.append(napi.allocator, owned);
        return .{ .ready = {} };
    }

    /// Done once everything written has been taken.
    pub fn close(self: *OutboxSink, waker: napi.Waker) !napi.Poll(void) {
        const shared = self.shared;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (shared.aborted) return error.Aborted;
        self.waker = waker;
        shared.waker = waker;
        if (shared.held() > 0) {
            setFlag(&self.close_waiting, &outbox_waiting_closes, true);
            return .pending;
        }
        setFlag(&self.close_waiting, &outbox_waiting_closes, false);
        shared.closed = true;
        return .{ .ready = {} };
    }

    pub fn abort(self: *OutboxSink) void {
        const shared = self.shared;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.aborted = true;
        setFlag(&self.write_waiting, &outbox_waiting_writes, false);
        setFlag(&self.close_waiting, &outbox_waiting_closes, false);
        _ = outbox_aborts.fetchAdd(1, .monotonic);
    }

    pub fn deinit(self: *OutboxSink) void {
        {
            const shared = self.shared;
            shared.mutex.lockUncancelable(io);
            defer shared.mutex.unlock(io);
            // (Another sink of the outbox may have written since.)
            if (shared.waker != null and self.waker != null and shared.waker.?.hub == self.waker.?.hub) shared.waker = null;
            setFlag(&self.write_waiting, &outbox_waiting_writes, false);
            setFlag(&self.close_waiting, &outbox_waiting_closes, false);
        }
        self.shared.release();
        _ = live_sinks.fetchSub(1, .monotonic);
    }
};

/// An outbox of up to `capacity` messages (default 1), filled through
/// `sink()` and emptied with `take()`.
pub const Outbox = struct {
    _shared: *OutboxShared,

    pub fn init(capacity: ?u32) !Outbox {
        const shared = try napi.allocator.create(OutboxShared);
        shared.* = .{ .capacity = @max(capacity orelse 1, 1) };
        return .{ ._shared = shared };
    }

    pub fn deinit(self: *Outbox) void {
        self._shared.release();
    }

    /// A `WritableStream<string>` into the outbox; "refused" fails.
    pub fn sink(self: *Outbox) napi.Sink(OutboxSink) {
        _ = self._shared.refs.fetchAdd(1, .monotonic);
        _ = live_sinks.fetchAdd(1, .monotonic);
        return .{ .state = .{ .shared = self._shared } };
    }

    /// The oldest message, if any; makes room for a waiting write.
    pub fn take(self: *Outbox, alloc: std.mem.Allocator) !?[]const u8 {
        const shared = self._shared;
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (shared.held() == 0) return null;
        const message = shared.messages.items[shared.head];
        shared.head += 1;
        if (shared.head == shared.messages.items.len) {
            shared.messages.clearRetainingCapacity();
            shared.head = 0;
        }
        defer napi.allocator.free(message);
        if (shared.waker) |waker| waker.wake();
        return try alloc.dupe(u8, message);
    }

    /// Whether a sink's close has completed.
    pub fn closed(self: *Outbox) bool {
        self._shared.mutex.lockUncancelable(io);
        defer self._shared.mutex.unlock(io);
        return self._shared.closed;
    }
};

pub const OutboxStats = struct {
    /// Sinks whose write returned `.pending` and still waits.
    waiting_writes: u32,
    /// Sinks whose close returned `.pending` and still waits.
    waiting_closes: u32,
    /// `abort` calls so far.
    aborts: u32,
};

pub fn outboxStats() OutboxStats {
    return .{
        .waiting_writes = outbox_waiting_writes.load(.monotonic),
        .waiting_closes = outbox_waiting_closes.load(.monotonic),
        .aborts = outbox_aborts.load(.monotonic),
    };
}

// --- Async tasks that wait without a thread (napi.Poll) -------------------------

/// A one-shot event: `Async` tasks wait for it without holding a pool
/// thread (their work function returns `.pending` until it opens). The
/// latches are static, so a task's work function - which may run again
/// late, after a wake that comes after the task was aborted - never finds
/// one gone.
const Latch = struct {
    mutex: std.Io.Mutex = .init,
    state: union(enum) { closed, open: u32, failed } = .closed,
    /// The wakers of the tasks that wait, each once.
    wakers: std.ArrayList(napi.Waker) = .empty,
    /// How many times work functions ran against it.
    runs: u32 = 0,

    fn set(latch: *Latch, state: @FieldType(Latch, "state")) void {
        latch.mutex.lockUncancelable(io);
        defer latch.mutex.unlock(io);
        latch.state = state;
        // (Waking under the lock is fine: `wake` never runs the task.)
        for (latch.wakers.items) |waker| waker.wake();
        latch.wakers.clearRetainingCapacity();
    }

    /// With the lock held: what a waiting work function returns.
    fn poll(latch: *Latch, waker: napi.Waker) !napi.Poll(u32) {
        latch.runs += 1;
        switch (latch.state) {
            .open => |value| return .{ .ready = value },
            .failed => return error.LatchFailed,
            .closed => {},
        }
        for (latch.wakers.items) |registered| {
            if (registered.hub == waker.hub) break;
        } else try latch.wakers.append(napi.allocator, waker);
        return .pending;
    }
};

var latches: [8]Latch = @splat(.{});

fn latchAt(id: u32) !*Latch {
    if (id >= latches.len) return error.NoSuchLatch;
    return &latches[id];
}

fn latchWaitWork(token: napi.CancelToken, waker: napi.Waker, latch: *Latch) !napi.Poll(u32) {
    // (Not reached for a parked task that is aborted: it is never run
    // again. A run that is under way when the abort comes can stop early.)
    if (token.isCancelled()) return error.Cancelled;
    latch.mutex.lockUncancelable(io);
    defer latch.mutex.unlock(io);
    return latch.poll(waker);
}

/// Resolves with the latch's value once it opens; waits without a thread.
pub fn latchWait(id: u32, signal: ?napi.AbortSignal) !napi.Async(u32) {
    return napi.Async(u32).spawn(latchWaitWork, .{try latchAt(id)}).cancelOn(signal);
}

fn latchTextWork(alloc: std.mem.Allocator, waker: napi.Waker, latch: *Latch, prefix: []const u8) !napi.Poll([]const u8) {
    const value = value: {
        latch.mutex.lockUncancelable(io);
        defer latch.mutex.unlock(io);
        break :value switch (try latch.poll(waker)) {
            .pending => return .pending,
            .ready => |value| value,
        };
    };
    // The argument and the result live in the task's arena, across runs.
    return .{ .ready = try std.fmt.allocPrint(alloc, "{s}{d}", .{ prefix, value }) };
}

/// `prefix` followed by the latch's value, once it opens.
pub fn latchText(id: u32, prefix: []const u8) !napi.Async([]const u8) {
    return .spawn(latchTextWork, .{ try latchAt(id), prefix });
}

/// Opens the latch: every task waiting on it resolves with `value`.
pub fn latchOpen(id: u32, value: u32) !void {
    (try latchAt(id)).set(.{ .open = value });
}

fn openLatch(latch: *Latch, value: u32) void {
    latch.set(.{ .open = value });
}

/// Opens the latch from a thread of its own: the wakes come from there.
pub fn latchOpenFromThread(id: u32, value: u32) !void {
    try napi.spawnDetached(openLatch, .{ try latchAt(id), value });
}

/// Fails the latch: every task waiting on it rejects with `LatchFailed`.
pub fn latchFail(id: u32) !void {
    (try latchAt(id)).set(.failed);
}

/// Closes the latch again and forgets its waiters.
pub fn latchReset(id: u32) !void {
    const latch = try latchAt(id);
    latch.mutex.lockUncancelable(io);
    defer latch.mutex.unlock(io);
    latch.state = .closed;
    latch.wakers.clearRetainingCapacity();
    latch.runs = 0;
}

/// Tasks registered on the latch since it was last opened or reset.
pub fn latchWaiting(id: u32) !u32 {
    const latch = try latchAt(id);
    latch.mutex.lockUncancelable(io);
    defer latch.mutex.unlock(io);
    return @intCast(latch.wakers.items.len);
}

/// Runs of the work functions waiting on the latch since its last reset.
pub fn latchRuns(id: u32) !u32 {
    const latch = try latchAt(id);
    latch.mutex.lockUncancelable(io);
    defer latch.mutex.unlock(io);
    return latch.runs;
}

fn selfWakeWork(waker: napi.Waker, runs: *u32, times: u32) napi.Poll(u32) {
    runs.* += 1;
    if (runs.* >= times) return .{ .ready = runs.* };
    // A wake that comes before the run has even returned `.pending`.
    waker.wake();
    return .pending;
}

/// Runs `times` times, each run waking itself before it returns
/// `.pending`: the wake must not be lost. Resolves with the number of runs.
pub fn selfWakeAsync(alloc: std.mem.Allocator, times: u32) !napi.Async(u32) {
    // (State across runs, in the task's arena.)
    const runs = try alloc.create(u32);
    runs.* = 0;
    return .spawn(selfWakeWork, .{ runs, times });
}

fn wakeAndSignal(waker: napi.Waker, done: *std.atomic.Value(bool)) void {
    waker.wake();
    done.store(true, .release);
}

fn threadWakeWork(waker: napi.Waker, runs: *u32, times: u32) !napi.Poll(u32) {
    runs.* += 1;
    if (runs.* >= times) return .{ .ready = runs.* };
    // The same, the wake coming from another thread.
    var done = std.atomic.Value(bool).init(false);
    try napi.spawnDetached(wakeAndSignal, .{ waker, &done });
    while (!done.load(.acquire)) std.atomic.spinLoopHint();
    return .pending;
}

/// Like `selfWakeAsync`, each wake coming from a thread of its own.
pub fn threadWakeAsync(alloc: std.mem.Allocator, times: u32) !napi.Async(u32) {
    const runs = try alloc.create(u32);
    runs.* = 0;
    return .spawn(threadWakeWork, .{ runs, times });
}

// --- waiting for an event without wakers by hand (napi.Latch, napi.Channel, 1.15) ---

/// A one-shot event JS (or another thread) opens with a value, awaited by
/// any number of promises that hold no thread meanwhile: `napi.Latch`
/// keeps the wakers.
pub const Gate = struct {
    _latch: napi.Latch(u32),

    pub fn init() !Gate {
        return .{ ._latch = try .init() };
    }

    pub fn deinit(self: *Gate) void {
        // (Tasks that wait have handles of their own.)
        self._latch.deinit();
    }

    /// Resolves with the value once the gate opens.
    pub fn wait(self: *Gate) napi.Async(u32) {
        return self._latch.task();
    }

    /// The same, from a pool thread that blocks until the gate opens -
    /// or, with `timeout_ms`, rejects with `Timeout` after that long.
    pub fn waitBlocking(self: *Gate, timeout_ms: ?u32) napi.Async(u32) {
        return .spawn(gateBlockingWork, .{ self._latch.share(), timeout_ms });
    }

    /// Blocks the JS thread on the gate - which napi-zig refuses: throws
    /// `WouldDeadlock`, open or not (`timedWait` with `timeout_ms`).
    pub fn waitHere(self: *Gate, timeout_ms: ?u32) !u32 {
        const ms = timeout_ms orelse return self._latch.wait();
        return self._latch.timedWait(@as(u64, ms) * std.time.ns_per_ms);
    }

    /// Opens the gate; false if it was open already (the first value stays).
    pub fn open(self: *Gate, value: u32) bool {
        return self._latch.set(value);
    }

    /// Opens the gate from a thread of its own.
    pub fn openFromThread(self: *Gate, value: u32) !void {
        const latch = self._latch.share();
        errdefer latch.deinit();
        try napi.spawnDetached(openGateThread, .{ latch, value });
    }

    /// The value, once open.
    pub fn current(self: *Gate) ?u32 {
        return self._latch.get();
    }

    pub fn isOpen(self: *Gate) bool {
        return self._latch.isSet();
    }
};

fn gateBlockingWork(latch: napi.Latch(u32), timeout_ms: ?u32) !u32 {
    // (The task owns the handle: it is released when the task ends.)
    const ms = timeout_ms orelse return latch.wait();
    return latch.timedWait(@as(u64, ms) * std.time.ns_per_ms);
}

fn openGateThread(latch: napi.Latch(u32), value: u32) void {
    defer latch.deinit();
    _ = latch.set(value);
}

/// What `ticks` sends: the label is formatted on the producing thread's
/// stack, and the channel copies it.
pub const Tick = struct { n: u32, label: []const u8 };
const Ticks = napi.Channel(Tick);

/// Ticks sent so far (what the tests watch the backpressure with).
var ticks_sent = std.atomic.Value(u32).init(0);

/// Producer threads still running (each counts itself out once its
/// handle is released).
var tick_producers = std.atomic.Value(u32).init(0);

fn tickThread(out: Ticks, from: u32, count: u32, producer: u32) void {
    defer _ = tick_producers.fetchSub(1, .monotonic);
    defer out.deinit();
    var buf: [32]u8 = undefined;
    for (from..from + count) |i| {
        const label = std.fmt.bufPrint(&buf, "p{d} tick {d}", .{ producer, i }) catch unreachable;
        // Blocks while the channel is full; the reader is gone: stop.
        out.sendWait(.{ .n = @intCast(i), .label = label }) catch return;
        _ = ticks_sent.fetchAdd(1, .monotonic);
    }
}

/// `count` ticks from each of `producers` threads (default 1), through a
/// channel of `capacity` (default 2), read with `for await`. Each
/// producer counts on from where the previous one stops.
pub fn ticks(count: u32, capacity: ?u32, producers: ?u32) !napi.AsyncIterator(Ticks.Receiver) {
    const out: Ticks = try .init(capacity orelse 2);
    // The last producer to finish ends the iteration.
    defer out.deinit();
    var receiver = try out.receiver();
    errdefer receiver.deinit();
    for (0..producers orelse 1) |p| {
        const sender = out.share();
        errdefer sender.deinit();
        _ = tick_producers.fetchAdd(1, .monotonic);
        errdefer _ = tick_producers.fetchSub(1, .monotonic);
        try napi.spawnDetached(tickThread, .{ sender, @as(u32, @intCast(p)) * count, count, @as(u32, @intCast(p)) });
    }
    return .{ .state = receiver };
}

/// How many ticks the producers have sent (and resets the count).
pub fn ticksSent() u32 {
    return ticks_sent.swap(0, .monotonic);
}

/// How many `ticks` producer threads are still running.
pub fn tickProducers() u32 {
    return tick_producers.load(.monotonic);
}

const Letters = napi.Channel([]const u8);

/// Messages JS sends and reads back - with `for await`, as a stream or
/// from a pool thread - through a channel of bounded capacity.
pub const Mailbox = struct {
    _channel: Letters,

    pub fn init(capacity: ?u32) !Mailbox {
        return .{ ._channel = try .init(capacity orelse 2) };
    }

    pub fn deinit(self: *Mailbox) void {
        self._channel.deinit();
    }

    /// Sends now: throws `Full` when the mailbox is full, `Closed` once it
    /// is closed or its reader is gone.
    pub fn send(self: *Mailbox, text: []const u8) !void {
        try self._channel.send(text);
    }

    /// `sendWait` on the JS thread: throws `WouldDeadlock`, room or not.
    pub fn sendHere(self: *Mailbox, text: []const u8) !void {
        try self._channel.sendWait(text);
    }

    /// Takes the reader and reads it with `nextWait` on the JS thread:
    /// throws `WouldDeadlock`, messages waiting or not (the reader goes).
    pub fn readHere(self: *Mailbox, alloc: std.mem.Allocator) !?[]const u8 {
        var receiver = try self._channel.receiver();
        defer receiver.deinit();
        return receiver.nextWait(alloc);
    }

    /// Resolves once there was room for `text`; waits without a thread.
    pub fn sendLater(self: *Mailbox, text: []const u8) napi.Async(void) {
        // (`text` lives in the task's arena, across runs.)
        return .spawn(sendLaterWork, .{ self._channel.share(), text });
    }

    /// No more messages: the reader ends once it has read the rest.
    pub fn close(self: *Mailbox) void {
        self._channel.close();
    }

    pub fn isClosed(self: *Mailbox) bool {
        return self._channel.isClosed();
    }

    /// The mailbox's one reader (`AlreadyReceiving` the second time).
    pub fn messages(self: *Mailbox) !napi.AsyncIterator(Letters.Receiver) {
        return .{ .state = try self._channel.receiver() };
    }

    /// The reader as a `ReadableStream<string>`.
    pub fn stream(self: *Mailbox) !napi.ReadableStream(Letters.Receiver) {
        return .{ .state = try self._channel.receiver() };
    }

    /// Reads every message on a pool thread (blocking it), until the
    /// mailbox is closed.
    pub fn collect(self: *Mailbox) !napi.Async([]const []const u8) {
        return .spawn(collectWork, .{try self._channel.receiver()});
    }
};

fn sendLaterWork(waker: napi.Waker, out: Letters, text: []const u8) !napi.Poll(void) {
    return switch (out.pollSend(waker, text)) {
        .pending => .pending,
        .ready => |sent| .{ .ready = try sent },
    };
}

fn collectWork(alloc: std.mem.Allocator, receiver: Letters.Receiver) ![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var r = receiver;
    while (try r.nextWait(alloc)) |message| try all.append(alloc, message);
    return all.items;
}

comptime {
    napi.module(@This());
}

// --- reading a JS ReadableStream (napi.ReadableStreamReader, 1.9) ---------------------------

const ByteStream = napi.ReadableStreamReader(napi.Bytes);
const TextStream = napi.ReadableStreamReader([]const u8);

/// What a polling read loop does with each chunk; `null` keeps reading.
fn ReadLoop(comptime Chunk: type, comptime R: type, comptime State: type, comptime onChunk: fn (*State, std.mem.Allocator, Chunk) anyerror!?R, comptime onEnd: fn (*State) R) type {
    return struct {
        fn run(alloc: std.mem.Allocator, waker: napi.Waker, reader: napi.ReadableStreamReader(Chunk), state: *State) !napi.Poll(napi.Outcome(R)) {
            while (true) switch (reader.next(alloc, waker)) {
                .pending => return .pending,
                .ready => |step| switch (try step) {
                    .returned => |chunk| {
                        const c = chunk orelse return .{ .ready = .{ .returned = onEnd(state) } };
                        if (try onChunk(state, alloc, c)) |done| return .{ .ready = .{ .returned = done } };
                    },
                    // The promise rejects with the stream's own error.
                    .threw => |thrown| return .{ .ready = .{ .threw = thrown } },
                },
            };
        }
    };
}

const ByteCount = struct {
    total: u32 = 0,
    chunks: u32 = 0,

    fn add(self: *ByteCount, _: std.mem.Allocator, chunk: napi.Bytes) !?ByteCount {
        self.total += @intCast(chunk.data.len);
        self.chunks += 1;
        return null;
    }

    fn end(self: *ByteCount) ByteCount {
        return self.*;
    }
};

/// Reads a byte stream to the end: `{ total, chunks }`. No thread waits
/// while JS produces the chunks.
pub fn countBytes(alloc: std.mem.Allocator, stream: ByteStream) !napi.Async(napi.Outcome(ByteCount)) {
    // The reader is ours until it is handed to the task (which then
    // owns it, even if it cannot be made).
    errdefer stream.deinit();
    const state = try alloc.create(ByteCount);
    state.* = .{};
    return .spawn(ReadLoop(napi.Bytes, ByteCount, ByteCount, ByteCount.add, ByteCount.end).run, .{ stream, state });
}

const Joined = struct {
    text: std.ArrayList(u8) = .empty,
    alloc: std.mem.Allocator,

    fn add(self: *Joined, _: std.mem.Allocator, chunk: []const u8) !?[]const u8 {
        if (self.text.items.len > 0) try self.text.append(self.alloc, ',');
        try self.text.appendSlice(self.alloc, chunk);
        return null;
    }

    fn end(self: *Joined) []const u8 {
        return self.text.items;
    }
};

/// Joins a stream of strings with commas (chunks converted like any
/// argument: a chunk that is not a string rejects with a TypeError).
pub fn joinStrings(alloc: std.mem.Allocator, stream: TextStream) !napi.Async(napi.Outcome([]const u8)) {
    errdefer stream.deinit();
    const state = try alloc.create(Joined);
    state.* = .{ .alloc = alloc };
    return .spawn(ReadLoop([]const u8, []const u8, Joined, Joined.add, Joined.end).run, .{ stream, state });
}

const FirstN = struct {
    want: u32,
    read: u32 = 0,
    reason: ?[]const u8,
    cancel: ?ByteStream.Cancel = null,
};

fn firstNWork(alloc: std.mem.Allocator, waker: napi.Waker, reader: ByteStream, state: *FirstN) !napi.Poll(napi.Outcome(u32)) {
    while (state.cancel == null) {
        if (state.read == state.want) {
            state.cancel = try reader.cancel(state.reason);
            break;
        }
        switch (reader.next(alloc, waker)) {
            .pending => return .pending,
            .ready => |step| switch (try step) {
                .returned => |chunk| if (chunk == null) return .{ .ready = .{ .returned = state.read } } else {
                    state.read += 1;
                },
                .threw => |thrown| return .{ .ready = .{ .threw = thrown } },
            },
        }
    }
    // What `reader.cancel()` did: a rejection rejects the task.
    switch (state.cancel.?.poll(alloc, waker)) {
        .pending => return .pending,
        .ready => |r| switch (try r) {
            .returned => {
                // Ended: no more chunks, whatever the source has.
                std.debug.assert(reader.isEnded());
                return .{ .ready = .{ .returned = state.read } };
            },
            .threw => |thrown| return .{ .ready = .{ .threw = thrown } },
        },
    }
}

/// Reads `n` chunks, then cancels the stream with `reason` (from the pool
/// thread) and resolves with the number read once the cancel settled.
pub fn readFirst(alloc: std.mem.Allocator, stream: ByteStream, n: u32, reason: ?[]const u8) !napi.Async(napi.Outcome(u32)) {
    errdefer stream.deinit();
    const state = try alloc.create(FirstN);
    state.* = .{ .want = n, .reason = reason };
    return .spawn(firstNWork, .{ stream, state });
}

fn awaitCancel(alloc: std.mem.Allocator, waker: napi.Waker, cancel: ByteStream.Cancel) !napi.Poll(napi.Outcome(void)) {
    return switch (cancel.poll(alloc, waker)) {
        .pending => .pending,
        .ready => |r| .{ .ready = try r },
    };
}

/// A stream read on a task, which a later JS call can stop: `close()`
/// cancels on the JS thread at once (`cancelNow`), ending a read that
/// waits even if it never settles.
pub const StreamCounter = struct {
    _reader: ?ByteStream,
    _cancel: ByteStream,

    pub fn init(stream: ByteStream) StreamCounter {
        return .{ ._reader = stream, ._cancel = stream.share() };
    }

    pub fn deinit(self: *StreamCounter) void {
        if (self._reader) |r| r.deinit();
        self._cancel.deinit();
    }

    /// Counts the bytes until the end (or a close).
    pub fn count(self: *StreamCounter, env: napi.Env, alloc: std.mem.Allocator) !napi.Async(napi.Outcome(ByteCount)) {
        const reader = self._reader orelse return env.throw(.@"error", "count() was already called", .{});
        self._reader = null;
        return countBytes(alloc, reader);
    }

    /// Cancels the stream now (the source's `cancel` has run when this
    /// returns); resolves once `reader.cancel()` settled.
    pub fn close(self: *StreamCounter, env: napi.Env, reason: ?[]const u8) !napi.Async(napi.Outcome(void)) {
        return .spawn(awaitCancel, .{try self._cancel.cancelNow(env, reason)});
    }

    pub fn ended(self: *StreamCounter) bool {
        return self._cancel.isEnded();
    }
};

// --- throw() on an async iterator (1.12) ------------------------------------------

const Retrying = struct {
    next_value: u32 = 0,
    limit: u32,
    retries: u32 = 0,

    pub fn next(self: *Retrying) ?u32 {
        if (self.next_value == self.limit) return null;
        defer self.next_value += 1;
        return self.next_value;
    }

    /// `throw(error)`: starts again from 0 the first two times; then the
    /// error ends the iteration (the promise rejects with it).
    pub fn throw(self: *Retrying, thrown: napi.Captured) napi.Outcome(?u32) {
        if (self.retries == 2) return .{ .threw = thrown };
        thrown.deinit();
        self.retries += 1;
        self.next_value = 1;
        return .{ .returned = 0 };
    }
};

/// Counts to `limit`; `throw()` restarts it twice (a `throw` hook).
pub fn retrying(limit: u32) napi.AsyncIterator(Retrying) {
    return .{ .state = .{ .limit = limit } };
}

// --- an async generator class (napi_iterator = .async, 1.12) ----------------------

var live_inboxes = std.atomic.Value(i32).init(0);

/// Messages pushed from JS, read with `for await` from the instance itself.
/// `next`, `ret` and `throw` run on the thread pool, one at a time, while
/// `push` and `end` run on the JS thread: what they share is behind a lock.
pub const Inbox = struct {
    _mutex: std.Io.Mutex = .init,
    _messages: std.ArrayList([]u8) = .empty,
    _ended: bool = false,
    _waker: ?napi.Waker = null,
    /// Steps that ran (atomic: read on the JS thread while one runs).
    _steps: std.atomic.Value(u32) = .init(0),
    /// Whether the latest `next` step is parked, waiting for a message.
    _parked: bool = false,
    /// `throw()` with an error is survived this many times.
    _tolerance: u32,

    pub const napi_iterator = .async;

    pub fn init(tolerance: ?u32) Inbox {
        _ = live_inboxes.fetchAdd(1, .monotonic);
        return .{ ._tolerance = tolerance orelse 0 };
    }

    pub fn deinit(self: *Inbox) void {
        for (self._messages.items) |message| napi.allocator.free(message);
        self._messages.deinit(napi.allocator);
        _ = live_inboxes.fetchSub(1, .monotonic);
    }

    /// The next message, with `prefix` (if given) in front; waits for one
    /// without holding a thread.
    pub fn next(self: *Inbox, alloc: std.mem.Allocator, waker: napi.Waker, prefix: ?[]const u8) !napi.Poll(?[]const u8) {
        _ = self._steps.fetchAdd(1, .monotonic);
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        self._parked = false;
        if (self._messages.items.len == 0) {
            if (self._ended) return .{ .ready = null };
            self._waker = waker;
            self._parked = true;
            return .pending;
        }
        const message = self._messages.orderedRemove(0);
        defer napi.allocator.free(message);
        if (std.mem.eql(u8, message, "fail")) return error.BadMessage;
        return .{ .ready = try std.mem.concat(alloc, u8, &.{ prefix orelse "", message }) };
    }

    /// `return(reason)`: drops the unread messages; the final value is how
    /// many there were, or null for a `reason` of "quiet".
    pub fn ret(self: *Inbox, reason: ?[]const u8) ?u32 {
        _ = self._steps.fetchAdd(1, .monotonic);
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        const unread: u32 = @intCast(self._messages.items.len);
        for (self._messages.items) |message| napi.allocator.free(message);
        self._messages.clearRetainingCapacity();
        self._ended = true;
        if (reason) |r| if (std.mem.eql(u8, r, "quiet")) return null;
        return unread;
    }

    /// `throw(error)`: survived `tolerance` times (the step answers
    /// "recovered"); after that the error ends the iteration.
    pub fn throw(self: *Inbox, alloc: std.mem.Allocator, thrown: napi.Captured) !napi.Outcome(?[]const u8) {
        _ = self._steps.fetchAdd(1, .monotonic);
        if (self._tolerance == 0) return .{ .threw = thrown };
        thrown.deinit();
        self._tolerance -= 1;
        return .{ .returned = try alloc.dupe(u8, "recovered") };
    }

    /// JS thread, concurrently with a step.
    pub fn push(self: *Inbox, text: []const u8) !void {
        const owned = try napi.allocator.dupe(u8, text);
        errdefer napi.allocator.free(owned);
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        try self._messages.append(napi.allocator, owned);
        if (self._waker) |waker| waker.wake();
    }

    /// No more messages: the iteration ends once the rest are read.
    pub fn end(self: *Inbox) void {
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        self._ended = true;
        if (self._waker) |waker| waker.wake();
    }

    pub fn steps(self: *const Inbox) u32 {
        return self._steps.load(.monotonic);
    }

    /// Whether a `next` step is parked, waiting for a message (tests wait
    /// for this instead of sleeping).
    pub fn parked(self: *Inbox) bool {
        self._mutex.lockUncancelable(io);
        defer self._mutex.unlock(io);
        return self._parked;
    }
};

pub fn liveInboxes() i32 {
    return live_inboxes.load(.monotonic);
}
