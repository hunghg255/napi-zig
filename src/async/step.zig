//! Internal: one unit of work on the thread pool whose outcome is handled
//! by native code on the JS thread, rather than handed to JS as a promise.
//! The building block of `AsyncIterator`'s scheduling and of the streams,
//! which decide on their next step from the outcome of the last one.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const env_mod = @import("../core/env.zig");
const Env = env_mod.Env;
const Error = env_mod.Error;
const work = @import("work.zig");

/// The outcome of a step: the result converted to JS, or the rejection
/// reason (the error the work returned, or a conversion error). A reason
/// is null only if not even the error object could be created.
pub const Outcome = work.Task.Settlement;

/// Runs `func(args...)` on the pool exactly like `Async(T).spawn` (a
/// leading `Allocator` parameter gets an arena that lives until the result
/// has been converted), then calls `done(context, env, outcome)` on the JS
/// thread. If this returns an error nothing was scheduled and `done` never
/// runs; otherwise `done` runs exactly once (unless the env shuts down
/// first).
pub fn run(
    env: Env,
    comptime T: type,
    comptime func: anytype,
    args: anytype,
    context: anytype,
    comptime done: fn (@TypeOf(context), Env, Outcome) void,
) Error!void {
    const arena = try config.allocator.create(ArenaAllocator);
    arena.* = .init(config.allocator);
    return runIn(env, arena, T, func, args, context, done);
}

/// `run` with an arena the caller has already allocated from (e.g. for
/// the arguments). Takes ownership of `arena`, also on failure.
pub fn runIn(
    env: Env,
    arena: *ArenaAllocator,
    comptime T: type,
    comptime func: anytype,
    args: anytype,
    context: anytype,
    comptime done: fn (@TypeOf(context), Env, Outcome) void,
) Error!void {
    const Context = @TypeOf(context);
    if (@typeInfo(Context) != .pointer) @compileError("step.run: the context must be a pointer");
    const Erased = struct {
        fn call(erased: *anyopaque, e: Env, outcome: Outcome) void {
            done(@ptrCast(@alignCast(erased)), e, outcome);
        }
    };
    try work.Async(T).spawn(func, args).startNative(env, arena, @ptrCast(@constCast(context)), &Erased.call);
}

/// A reference to any JS value (Node-API 8 only references objects, so a
/// primitive is kept in a holder object).
pub const Held = struct {
    ref: c.napi_ref,

    pub fn init(env: Env, value: c.napi_value) Error!Held {
        const holder = try env.createObject();
        try env.check(c.napi_set_named_property(env.raw, holder, "v", value));
        var ref: c.napi_ref = null;
        try env.check(c.napi_create_reference(env.raw, holder, 1, &ref));
        return .{ .ref = ref };
    }

    /// The value; releases the reference.
    pub fn take(self: Held, env: Env) Error!c.napi_value {
        defer self.deinit(env);
        return self.get(env);
    }

    /// The value; the reference stays.
    pub fn get(self: Held, env: Env) Error!c.napi_value {
        var holder: c.napi_value = null;
        try env.check(c.napi_get_reference_value(env.raw, self.ref, &holder));
        var value: c.napi_value = null;
        try env.check(c.napi_get_named_property(env.raw, holder, "v", &value));
        return value;
    }

    pub fn deinit(self: Held, env: Env) void {
        _ = c.napi_delete_reference(env.raw, self.ref);
    }
};

/// One producer's steps, one at a time, each run on the pool like `run`'s,
/// where the pool thread of a step may serve the next one too: an async
/// iterator's (1.18), a sink's or transform's, either side of a concurrent
/// duplex (1.19). What a step does is the owner's (`VTable.run`): it sets
/// up the next step before `start`, and the pool thread reads that only
/// once the step is its.
///
/// A step costs a round trip between the JS thread and a pool thread: the
/// JS thread queues the work and a pool thread wakes up for it, then the
/// pool thread reports back and the JS thread wakes up for that. When the
/// consumer asks for the next item at once (a `for await` loop, a
/// read-ahead buffer filling up), the pool thread that ran a step posts
/// its result through a thread-safe function and then waits for the next
/// step for up to 50 us, spinning rather than sleeping: the JS thread
/// hands the step over without waking anyone, and the next result often
/// arrives before the JS thread has gone back to sleep (a thread-safe
/// function delivers its posts in a loop). If no step comes in time, the
/// pool thread goes back to the pool and the next step is queued as
/// before.
///
/// Waiting costs CPU on a pool thread and keeps that thread from other
/// work (file system calls, other tasks), so it is bounded: after a wait in
/// vain the next steps go straight back to the pool (1, then 2, 4... up to
/// 64 steps with each miss in a row); a pool thread never waits after a
/// step that ended its producer, failed or returned `.pending`; at most
/// three pool threads of the process wait at a time (one fewer than the
/// CPUs with fewer than four), whatever the number of lanes, and while
/// three do, they give their CPU to any other thread that wants it between
/// checks (1.21: two waited before, and with more lanes busy the steps of
/// the others went through the pool, which costs the JS thread several
/// times as much per step); and a pool thread gives itself back to the
/// pool after 128 steps in a row, so that work queued behind it gets its
/// turn. Not on WebAssembly (there `run` is used).
///
/// Other callbacks get their turns (1.20). Node.js runs the posts of a
/// thread-safe function in a loop for as long as new ones come in while it
/// runs them (up to 1000 in a row; Bun without a limit). A lane whose
/// next step is handed over while its result is being delivered - read-
/// ahead, a duplex's two sides, several lanes at once - kept the JS thread
/// in that loop, and timers, `setImmediate` and I/O callbacks (a file
/// system call's, a socket's) waited. So each env has a second thread-safe
/// function, made before the first, for results that are to reach JS after
/// a turn of the event loop: libuv checks its async handles in the order
/// they were made, so a post there made while the first one's loop runs
/// waits for the next turn; Bun queues each post behind the tasks queued
/// before it. Once results have come in a row for half of `burst_ns`, the
/// JS thread posts a marker there; if it is not back when they have
/// come for `burst_ns`, the loop has not turned, and the next result of
/// each lane goes there as well, which ends the loop (nothing more comes
/// in for it). Results that come with turns of the loop between them are
/// not held up. A pool thread whose result waits for a turn waits for the
/// next step as usual and then, since the turn may take longer (other
/// callbacks run in it), sleeps until the step comes, for up to `park_ns`
/// (1.21: it went back to the pool before, and the lane's next steps went
/// through the pool); not getting it in time does not count as a wait in
/// vain (the turn took the time, not the consumer).
///
/// Under Bun the lanes keep 1.20's settings (1.22): two pool threads wait
/// at most, a pool thread whose result waits for a turn goes back to the
/// pool after its 50 us, and results come for 100 us before a turn. Bun's
/// pool has one thread per CPU and runs the file system calls too, and an
/// `fs.stat` loop next to several streams gets about twice the calls it
/// gets under Node.js, so how soon a pool thread takes up such a call
/// decides how many it gets: with three threads waiting on four CPUs,
/// four transforms left an `fs.stat` loop about a quarter fewer calls
/// than 1.20 did, with its calls taking a third longer (and as many turns
/// of the loop). Sleeping through the turn did not pay under Bun either
/// (waking a sleeping thread took about 60 us on the machine measured,
/// and Bun's turns are short). ARCHITECTURE.md item 35, bench/README.md.
pub const Lane = struct {
    vtable: *const VTable,
    /// (32 bits: a pool thread may sleep on it, `parked`.)
    state: std.atomic.Value(u32) = .init(idle),
    /// Steps left before a pool thread waits again, and how many the next
    /// wait in vain sets (pool threads only, one at a time).
    skip: u8 = 0,
    backoff: u8 = 0,
    /// The step's result is to reach JS after a turn of the event loop
    /// (set by the JS thread before it hands the step over).
    after_turn: bool = false,
    /// The env's thread-safe functions for results (its `step_tsfns`), and
    /// the env's serial (set by the first `start`).
    tsfns: ?*const [2]c.napi_threadsafe_function = null,
    serial: u32 = 0,

    pub const VTable = struct {
        /// Pool thread: runs one step and keeps its result. Returns
        /// whether another step may soon follow (false after the end, an
        /// error or `.pending`).
        run: *const fn (lane: *Lane) bool,
        /// JS thread: the step is over; hands its result over (`ran`
        /// false: it never ran - the env cancelled its work).
        deliver: *const fn (lane: *Lane, env: Env, ran: bool) void,
        /// JS thread: a pool job takes the lane (`hold`) and is done with
        /// it (`release`); the lane's memory must stay in between.
        hold: *const fn (lane: *Lane, env: Env) void,
        release: *const fn (lane: *Lane, env: Env) void,
    };

    const idle: u32 = 0;
    /// A pool thread waits for the next step.
    const lingering: u32 = 1;
    /// The JS thread gave the waiting pool thread a step.
    const handed: u32 = 2;
    /// A pool thread runs a step.
    const running: u32 = 3;
    /// A pool thread whose result waits for a turn of the event loop
    /// sleeps until the next step (the JS thread wakes it as it hands the
    /// step over).
    const parked: u32 = 4;

    /// How long a pool thread waits for the next step.
    const linger_ns = 50 * std.time.ns_per_us;
    /// How long it then sleeps at most if its result waits for a turn.
    const park_ns = 1000 * std.time.ns_per_us;
    const max_backoff: u8 = 64;

    /// Steps one pool job runs at most before it gives its thread back.
    const max_steps: u32 = 128;

    /// How long results may come in a row before the event loop gets a
    /// turn (see `Lane`). Shorter gives other callbacks more turns and
    /// costs several lanes at once more of their speed (bench/README.md;
    /// 100 us in 1.20, and still under Bun: see `Lane`).
    const burst_ns = 75 * std.time.ns_per_us;
    const bun_burst_ns = 100 * std.time.ns_per_us;

    /// Per JS thread, that is per event loop: when the first result since
    /// the last turn came (0: none since), whether the marker is on its
    /// way, and whether the next results wait for a turn.
    threadlocal var burst_start: i96 = 0;
    threadlocal var marker_out: bool = false;
    threadlocal var turn_due: bool = false;
    /// The marker's data (a pointer no job has).
    var marker_target: u8 = 0;
    const marker: *anyopaque = &marker_target;

    /// How many pool threads may wait at once (0xff: not known yet):
    /// 3, or one fewer than the CPUs; 2 at most under Bun.
    var max_lingering: std.atomic.Value(u8) = .init(0xff);
    /// The host is Bun, which keeps 1.20's settings (see `Lane`). Set as
    /// an env registers the addon, before any step.
    pub var under_bun: std.atomic.Value(bool) = .init(false);
    /// Pool jobs that have waited (and still run).
    var lingering_jobs: std.atomic.Value(u32) = .init(0);

    pub const enabled = !config.is_wasm;

    /// JS thread: runs the next step (whose arguments the caller has set
    /// up), on the pool thread that waits for it or queued. If this fails,
    /// nothing runs.
    pub fn start(lane: *Lane, env: Env) Error!void {
        comptime std.debug.assert(enabled);
        lane.after_turn = turn_due;
        if (lane.state.cmpxchgStrong(lingering, handed, .acq_rel, .monotonic) == null) return;
        if (lane.state.cmpxchgStrong(parked, handed, .acq_rel, .monotonic) == null) {
            std.Io.Threaded.global_single_threaded.io().futexWake(u32, &lane.state.raw, 1);
            return;
        }
        if (lane.tsfns == null) try lane.setUp(env);
        const job = try config.allocator.create(Job);
        job.* = .{ .lane = lane };
        errdefer config.allocator.destroy(job);
        const name = try env.createString("napi-zig:async");
        try env.check(c.napi_create_async_work(env.raw, null, name, &Job.execute, &Job.complete, job, &job.work));
        errdefer _ = c.napi_delete_async_work(env.raw, job.work);
        lane.state.store(running, .monotonic);
        errdefer lane.state.store(idle, .monotonic);
        try env.check(c.napi_queue_async_work(env.raw, job.work));
        lane.vtable.hold(lane, env);
    }

    fn setUp(lane: *Lane, env: Env) Error!void {
        const data = try env.instanceData();
        // (The one for results after a turn first: see `Lane`.)
        inline for (.{ .{ 1, &dispatchAfterTurn }, .{ 0, &dispatch } }) |entry| {
            if (data.step_tsfns[entry[0]] == null) {
                const name = try env.createString("napi-zig:step");
                var tsfn: c.napi_threadsafe_function = null;
                try env.check(c.napi_create_threadsafe_function(env.raw, null, null, name, 0, 1, null, null, null, entry[1], &tsfn));
                // A pool job keeps the event loop alive while it may post
                // (it posts before it ends).
                _ = c.napi_unref_threadsafe_function(env.raw, tsfn);
                data.step_tsfns[entry[0]] = tsfn;
            }
        }
        lane.tsfns = &data.step_tsfns;
        lane.serial = data.serial;
    }

    /// JS thread: a result a pool job posted. (A null env: the env is
    /// going away and the result cannot be delivered here; the job's
    /// `complete` delivers it.)
    fn dispatch(raw_env: c.napi_env, _: c.napi_value, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        if (job.taken) return config.allocator.destroy(job);
        if (raw_env == null) {
            job.dropped = true;
            return;
        }
        job.delivered += 1;
        const lane = job.lane;
        const now = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).nanoseconds;
        if (burst_start == 0) {
            burst_start = now;
        } else if (!turn_due) {
            const elapsed = now - burst_start;
            const burst: i96 = if (under_bun.load(.monotonic)) bun_burst_ns else burst_ns;
            if (!marker_out) {
                if (elapsed >= @divTrunc(burst, 2)) marker_out = postMarker(lane);
            } else if (elapsed >= burst) {
                turn_due = true;
            }
        }
        lane.vtable.deliver(lane, .{ .raw = raw_env }, true);
    }

    /// JS thread: posts the marker (see `Lane`). False if the env is
    /// going away: a host may still run a dispatch while it tears the env
    /// down, and a post then may use a thread-safe function it has freed
    /// (Bun 1.4.5 crashed in about one run in 7 of env_lifetime.test.mjs
    /// without this check, in none of 120 with it).
    fn postMarker(lane: *Lane) bool {
        if (!env_mod.live.enter(lane.serial)) return false;
        defer env_mod.live.leave(lane.serial);
        return c.napi_call_threadsafe_function(lane.tsfns.?[1], marker, .nonblocking) == .ok;
    }

    /// JS thread: the marker or a result posted to come after a
    /// turn of the event loop, which it has had: the next results go the
    /// short way again.
    fn dispatchAfterTurn(raw_env: c.napi_env, js: c.napi_value, context: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        if (raw_env != null) {
            burst_start = 0;
            marker_out = false;
            turn_due = false;
        }
        if (data != marker) dispatch(raw_env, js, context, data);
    }

    /// Pool thread: whether to wait for the next step after this one.
    /// `slot`: the job counts among the waiting ones (it takes a place on
    /// its first wait and keeps it until it ends).
    fn shouldLinger(lane: *Lane, slot: *bool) bool {
        if (lane.skip > 0) {
            lane.skip -= 1;
            return false;
        }
        if (slot.*) return true;
        var limit = max_lingering.load(.monotonic);
        if (limit == 0xff) {
            const count = std.Thread.getCpuCount() catch 1;
            const most: usize = if (under_bun.load(.monotonic)) 2 else 3;
            limit = @intCast(@min(count -| 1, most));
            max_lingering.store(limit, .monotonic);
        }
        if (lingering_jobs.fetchAdd(1, .monotonic) >= limit) {
            _ = lingering_jobs.fetchSub(1, .monotonic);
            return false;
        }
        slot.* = true;
        return true;
    }

    /// Pool thread: posts the result of the step just run (for `job`'s
    /// dispatch, which may touch the job: this does not).
    fn post(lane: *Lane, job: *Job, after_turn: bool) bool {
        // (The env may be tearing down right now, on its own thread.)
        if (!env_mod.live.enter(lane.serial)) return false;
        defer env_mod.live.leave(lane.serial);
        return c.napi_call_threadsafe_function(lane.tsfns.?[@intFromBool(after_turn)], job, .nonblocking) == .ok;
    }

    /// Pool thread, state `lingering`: waits for a step. False if none
    /// came in time (the lane is `idle` again). `after_turn`: the result
    /// waits for a turn of the event loop, so the thread then sleeps until
    /// the step comes (`park`; under Bun it gives the lane back instead),
    /// and a wait in vain is not the consumer's (no back-off).
    fn awaitStep(lane: *Lane, after_turn: bool) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + linger_ns;
        var spins: u32 = 0;
        while (lane.state.load(.acquire) != handed) {
            std.atomic.spinLoopHint();
            spins +%= 1;
            if (spins % 64 != 0) continue;
            // (Three threads waiting leave one CPU of four to the JS
            // thread: the other threads that run - a file system call's,
            // the engine's - get theirs.)
            if (lingering_jobs.load(.monotonic) > 2) std.Thread.yield() catch {};
            if (std.Io.Timestamp.now(io, .awake).nanoseconds < deadline) continue;
            if (after_turn) {
                if (!under_bun.load(.monotonic)) {
                    if (lane.park()) break;
                    return false;
                }
                if (lane.state.cmpxchgStrong(lingering, idle, .release, .acquire) == null) return false;
                break; // (handed over just now)
            }
            // In vain: the next steps do not wait (set before the lane is
            // given back, for the next pool job to see).
            lane.backoff = if (lane.backoff == 0) 1 else @min(lane.backoff *| 2, max_backoff);
            lane.skip = lane.backoff;
            if (lane.state.cmpxchgStrong(lingering, idle, .release, .acquire) == null) return false;
            break; // (handed over just now)
        }
        lane.backoff = 0;
        lane.skip = 0;
        lane.state.store(running, .monotonic);
        return true;
    }

    /// Pool thread, state `lingering`: sleeps until the step is handed
    /// over, for up to `park_ns`. False if none came (the lane is `idle`
    /// again).
    fn park(lane: *Lane) bool {
        if (lane.state.cmpxchgStrong(lingering, parked, .acq_rel, .acquire) != null) return true; // (handed)
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + park_ns;
        while (true) {
            const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (now >= deadline) break;
            io.futexWaitTimeout(u32, &lane.state.raw, parked, .{ .duration = .{
                .raw = .{ .nanoseconds = deadline - now },
                .clock = .awake,
            } }) catch {};
            if (lane.state.load(.acquire) == handed) return true;
        }
        // (Handed over just now if this fails.)
        return lane.state.cmpxchgStrong(parked, idle, .release, .acquire) != null;
    }

    /// A pool job: runs steps until none comes in time.
    ///
    /// Its results posted through the thread-safe function carry the job
    /// (not the lane): a host may never dispatch a post made as the env
    /// goes away - Bun drops the calls still queued when it tears a worker
    /// down - and then the step would hold the producer for good, its
    /// `deinit` never run (1.19). So `complete`, which every host calls,
    /// delivers a posted result that has not been delivered yet itself,
    /// and the job stays until that post's dispatch, which only frees it.
    /// (A dispatch dropped by the host leaves only the job's own memory.)
    const Job = struct {
        lane: *Lane,
        work: c.napi_async_work = null,
        /// The last step's result was not posted: `complete` delivers it.
        owes: bool = false,
        /// Results posted - set once the job is done, so that the pool
        /// thread does not write to the job while its dispatches read it
        /// (writing it for each step costs Bun a quarter of its items per
        /// second) - and delivered by their dispatch (JS thread). A step
        /// is handed over only once the result before it was delivered,
        /// so at most the last one is still on its way.
        posted: u32 = 0,
        delivered: u32 = 0,
        /// `complete` delivered the last post: its dispatch frees the job.
        taken: bool = false,
        /// That post was dispatched without an env (not delivered).
        dropped: bool = false,

        fn execute(_: c.napi_env, data: ?*anyopaque) callconv(.c) void {
            const job: *Job = @ptrCast(@alignCast(data.?));
            const lane = job.lane;
            var slot = false;
            defer if (slot) {
                _ = lingering_jobs.fetchSub(1, .monotonic);
            };
            var steps: u32 = 0;
            var posted: u32 = 0;
            defer job.posted = posted;
            while (true) {
                const more = lane.vtable.run(lane);
                steps += 1;
                if (!more or steps == max_steps or !lane.shouldLinger(&slot)) break;
                lane.state.store(lingering, .release);
                // (Nobody can hand a step over before this one's result
                // is in, nor set up the next one: read before the post.)
                const after_turn = lane.after_turn;
                if (!post(lane, job, after_turn)) break; // (the env is going away)
                posted += 1;
                if (!lane.awaitStep(after_turn)) return;
            }
            lane.state.store(idle, .release);
            job.owes = true;
        }

        fn complete(raw_env: c.napi_env, status: c.napi_status, data: ?*anyopaque) callconv(.c) void {
            const job: *Job = @ptrCast(@alignCast(data.?));
            const env: Env = .{ .raw = raw_env };
            const lane = job.lane;
            _ = c.napi_delete_async_work(raw_env, job.work);
            const owes = job.owes;
            // The last result posted is still on its way (or will never
            // come): deliver it now, and leave the job to its dispatch.
            const posted_pending = job.posted != job.delivered;
            if (!posted_pending or job.dropped) {
                config.allocator.destroy(job);
            } else {
                job.taken = true;
            }
            if (status != .ok) {
                // Cancelled before it ran (the env is going away).
                lane.state.store(idle, .monotonic);
                lane.vtable.deliver(lane, env, false);
            } else if (owes or posted_pending) {
                lane.vtable.deliver(lane, env, true);
            }
            lane.vtable.release(lane, env);
        }
    };
};
