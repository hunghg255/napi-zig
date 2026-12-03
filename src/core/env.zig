//! `Env`: a thin, typed wrapper around `napi_env`.

const std = @import("std");
const c = @import("napi-sys");
const config = @import("config.zig");
const utf8 = @import("../convert/utf8.zig");

/// The error set used by everything that talks to the JS engine.
///
/// `PendingException` means "a JS exception has been thrown in this env and
/// is waiting to propagate": callers should unwind without throwing again.
pub const Error = error{ PendingException, OutOfMemory };

pub const ErrorKind = enum { @"error", type_error, range_error };

pub const Env = struct {
    raw: c.napi_env,

    /// Turns a Node-API status into a Zig error, throwing a JS exception
    /// describing the failure unless one is already pending.
    pub fn check(env: Env, status: c.napi_status) error{PendingException}!void {
        if (status == .ok) return;
        // Read what went wrong first: `napi_is_exception_pending` (like
        // most Node-API calls) clears the last error info.
        const missing = c.takeMissingCall();
        var buf: [256]u8 = undefined;
        var msg: [:0]const u8 = statusMessage(status);
        if (comptime !@import("builtin").cpu.arch.isWasm()) {
            // (emnapi implements napi_get_last_error_info in C, which a
            // pure Zig build does not link: wasm names the status instead.)
            var info: ?*const c.napi_extended_error_info = null;
            if (missing == null and c.isAvailable("napi_get_last_error_info") and c.napi_get_last_error_info(env.raw, &info) == .ok) {
                if (info) |i| if (i.error_message) |text| {
                    const len = @min(std.mem.len(text), buf.len - 1);
                    @memcpy(buf[0..len], text[0..len]);
                    buf[len] = 0;
                    msg = buf[0..len :0];
                };
            }
        }
        if (!env.isExceptionPending()) {
            // Dynamic host binding: was this a function the host lacks?
            if (missing) |name| {
                return env.throw(.@"error", "the Node-API function '{s}' is not available in this host", .{name});
            }
            _ = switch (status) {
                .object_expected,
                .string_expected,
                .name_expected,
                .function_expected,
                .number_expected,
                .boolean_expected,
                .array_expected,
                .bigint_expected,
                .date_expected,
                .arraybuffer_expected,
                .detachable_arraybuffer_expected,
                => c.napi_throw_type_error(env.raw, null, msg.ptr),
                else => c.napi_throw_error(env.raw, null, msg.ptr),
            };
        }
        return error.PendingException;
    }

    /// Node.js's text for a status, used where the host gives none; on
    /// WebAssembly followed by the status name, e.g. "An array was
    /// expected (napi_array_expected)".
    fn statusMessage(status: c.napi_status) [:0]const u8 {
        switch (status) {
            inline else => |tag| {
                const text = comptime switch (tag) {
                    .ok => "No error",
                    .invalid_arg => "Invalid argument",
                    .object_expected => "An object was expected",
                    .string_expected => "A string was expected",
                    .name_expected => "A string or symbol was expected",
                    .function_expected => "A function was expected",
                    .number_expected => "A number was expected",
                    .boolean_expected => "A boolean was expected",
                    .array_expected => "An array was expected",
                    .generic_failure => "Unknown failure",
                    .pending_exception => "An exception is pending",
                    .cancelled => "The async work item was cancelled",
                    .escape_called_twice => "napi_escape_handle already called on scope",
                    .handle_scope_mismatch => "Invalid handle scope usage",
                    .callback_scope_mismatch => "Invalid callback scope usage",
                    .queue_full => "Thread-safe function queue is full",
                    .closing => "Thread-safe function handle is closing",
                    .bigint_expected => "A bigint was expected",
                    .date_expected => "A date was expected",
                    .arraybuffer_expected => "An arraybuffer was expected",
                    .detachable_arraybuffer_expected => "A detachable arraybuffer was expected",
                    .would_deadlock => "Main thread would deadlock",
                    .no_external_buffers_allowed => "External buffers are not allowed",
                    .cannot_run_js => "Cannot run JavaScript",
                    _ => unreachable,
                };
                return if (comptime @import("builtin").cpu.arch.isWasm())
                    text ++ " (napi_" ++ @tagName(tag) ++ ")"
                else
                    text;
            },
            _ => return "Node-API call failed",
        }
    }

    pub fn isExceptionPending(env: Env) bool {
        var pending = false;
        _ = c.napi_is_exception_pending(env.raw, &pending);
        return pending;
    }

    /// Throws a JS exception with a formatted message and returns
    /// `error.PendingException`, so it composes with `return`/`try`:
    ///
    ///     if (n < 0) return env.throw(.range_error, "n must be >= 0, got {d}", .{n});
    pub fn throw(env: Env, kind: ErrorKind, comptime fmt: []const u8, args: anytype) error{PendingException} {
        var buf: [512]u8 = undefined;
        const msg: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch blk: {
            buf[buf.len - 4 ..][0..4].* = "...\x00".*;
            break :blk buf[0 .. buf.len - 1 :0];
        };
        return env.throwMessage(kind, null, msg);
    }

    pub fn throwMessage(env: Env, kind: ErrorKind, code: ?[*:0]const u8, msg: [*:0]const u8) error{PendingException} {
        if (!env.isExceptionPending()) {
            _ = switch (kind) {
                .@"error" => c.napi_throw_error(env.raw, code, msg),
                .type_error => c.napi_throw_type_error(env.raw, code, msg),
                .range_error => c.napi_throw_range_error(env.raw, code, msg),
            };
        }
        return error.PendingException;
    }

    /// Throws an arbitrary JS value.
    pub fn throwValue(env: Env, value: c.napi_value) error{PendingException} {
        if (!env.isExceptionPending()) _ = c.napi_throw(env.raw, value);
        return error.PendingException;
    }

    /// Makes sure a JS exception is pending for a Zig error: the exception
    /// is an `Error` whose `message` and `code` are the Zig error name.
    pub fn throwZigError(env: Env, err: anyerror) void {
        if (err == error.PendingException and env.isExceptionPending()) return;
        if (env.isExceptionPending()) return;
        const name: [:0]const u8 = @errorName(err);
        _ = c.napi_throw_error(env.raw, name.ptr, name.ptr);
    }

    /// Creates (without throwing) the `Error` object for a Zig error.
    pub fn createZigError(env: Env, err: anyerror) Error!c.napi_value {
        const name = @errorName(err);
        const str = try env.createString(name);
        var result: c.napi_value = null;
        try env.check(c.napi_create_error(env.raw, str, str, &result));
        return result;
    }

    /// Takes the pending exception (if any), leaving the env clean.
    pub fn takeException(env: Env) ?c.napi_value {
        if (!env.isExceptionPending()) return null;
        var result: c.napi_value = null;
        if (c.napi_get_and_clear_last_exception(env.raw, &result) != .ok) return null;
        return result;
    }

    pub fn getUndefined(env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_get_undefined(env.raw, &result));
        return result;
    }

    pub fn getNull(env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_get_null(env.raw, &result));
        return result;
    }

    pub fn getGlobal(env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_get_global(env.raw, &result));
        return result;
    }

    pub fn createString(env: Env, str: []const u8) Error!c.napi_value {
        var result: c.napi_value = null;
        // (emnapi's Latin-1 constructor stops at a NUL byte and copies byte
        // by byte, while its UTF-8 one is a single `TextDecoder` call.)
        if (comptime !config.is_wasm) {
            const ascii = utf8.asciiPrefix(str);
            if (ascii == str.len) {
                try env.check(c.napi_create_string_latin1(env.raw, str.ptr, str.len, &result));
                return result;
            }
            // Short strings, and strings that are mostly ASCII, are decoded
            // fastest by the engine (napi-rs measured the break-even at
            // 80-90% ASCII).
            if (str.len > 64) {
                const latin1 = utf8.fitsLatin1(str[ascii..]);
                if (latin1 or ascii <= str.len / 5 * 4) {
                    if (try env.createTranscoded(str, latin1)) |transcoded| return transcoded;
                }
            }
        }
        try env.check(c.napi_create_string_utf8(env.raw, str.ptr, str.len, &result));
        return result;
    }

    /// Transcoding buffers up to this size live on the stack; larger ones
    /// are kept by the env for the next string (up to `retained_transcode`).
    const stack_transcode = 4096;
    const retained_transcode = 1024 * 1024;

    /// `str` as a Latin-1 or UTF-16 string, or null if it is not valid
    /// UTF-8 (the engine's decoder then replaces what is invalid).
    fn createTranscoded(env: Env, str: []const u8, latin1: bool) Error!?c.napi_value {
        const size = if (latin1) str.len else 2 * str.len;
        var stack: [stack_transcode]u8 align(2) = undefined;
        var heap: []align(2) u8 = &.{};
        var slot: ?*?[]align(2) u8 = null;
        if (size > stack.len) {
            if (env.instanceDataOrNull()) |data| {
                slot = &data.transcode_buffer;
                if (data.transcode_buffer) |buffer| if (buffer.len >= size) {
                    heap = buffer;
                    data.transcode_buffer = null;
                };
            }
            if (heap.len == 0) heap = try config.allocator.alignedAlloc(u8, .@"2", size);
        }
        defer if (heap.len != 0) {
            const keep = if (slot) |s| heap.len <= retained_transcode and (s.* == null or s.*.?.len < heap.len) else false;
            if (keep) {
                if (slot.?.*) |old| config.allocator.free(old);
                slot.?.* = heap;
            } else config.allocator.free(heap);
        };
        const buffer = if (heap.len != 0) heap[0..size] else stack[0..size];

        var result: c.napi_value = null;
        if (latin1) {
            const len = utf8.toLatin1(str, buffer) orelse return null;
            try env.check(c.napi_create_string_latin1(env.raw, buffer.ptr, len, &result));
        } else {
            const units: []u16 = @ptrCast(buffer);
            const len = utf8.toUtf16(str, units) orelse return null;
            try env.check(c.napi_create_string_utf16(env.raw, units.ptr, len, &result));
        }
        return result;
    }

    pub fn createObject(env: Env) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_create_object(env.raw, &result));
        return result;
    }

    pub fn createArray(env: Env, len: usize) Error!c.napi_value {
        var result: c.napi_value = null;
        try env.check(c.napi_create_array_with_length(env.raw, len, &result));
        return result;
    }

    pub fn typeOf(env: Env, value: c.napi_value) Error!c.napi_valuetype {
        var result: c.napi_valuetype = .undefined;
        try env.check(c.napi_typeof(env.raw, value, &result));
        return result;
    }

    /// Runs `hook(context)` when this env is torn down (process exit or
    /// worker thread termination). Use it to stop threads and release
    /// resources that outlive individual calls. `context` must be a pointer.
    pub fn addCleanupHook(env: Env, context: anytype, comptime hook: fn (@TypeOf(context)) void) Error!void {
        try env.check(c.napi_add_env_cleanup_hook(env.raw, &CleanupHook(@TypeOf(context), hook).run, @ptrCast(@constCast(context))));
    }

    /// Unregisters a hook added with the same `context` and `hook`.
    pub fn removeCleanupHook(env: Env, context: anytype, comptime hook: fn (@TypeOf(context)) void) void {
        _ = c.napi_remove_env_cleanup_hook(env.raw, &CleanupHook(@TypeOf(context), hook).run, @ptrCast(@constCast(context)));
    }

    fn CleanupHook(comptime Context: type, comptime hook: fn (Context) void) type {
        return struct {
            fn run(arg: ?*anyopaque) callconv(.c) void {
                hook(@ptrCast(@alignCast(arg.?)));
            }
        };
    }

    /// Per-env state owned by napi-zig (class constructors etc.). Created on
    /// first use and destroyed with the env, so addons stay safe when loaded
    /// into several envs (worker threads).
    pub fn instanceData(env: Env) Error!*InstanceData {
        var raw: ?*anyopaque = null;
        try env.check(c.napi_get_instance_data(env.raw, &raw));
        if (raw) |p| return InstanceData.fromRaw(p);
        return InstanceData.create(env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => return env.throw(.@"error", "napi-zig could not set up its per-env state (napi_set_instance_data failed)", .{}),
        };
    }

    /// `instanceData` for callers that can do without it: null instead of
    /// an error, and no exception is thrown.
    pub fn instanceDataOrNull(env: Env) ?*InstanceData {
        var raw: ?*anyopaque = null;
        if (c.napi_get_instance_data(env.raw, &raw) != .ok) {
            _ = c.takeMissingCall();
            return null;
        }
        if (raw) |p| return InstanceData.fromRaw(p);
        return InstanceData.create(env) catch null;
    }

    /// The env's `InstanceData` if it has one; never creates it (e.g. at
    /// teardown).
    pub fn existingInstanceData(env: Env) ?*InstanceData {
        var raw: ?*anyopaque = null;
        if (c.napi_get_instance_data(env.raw, &raw) != .ok) {
            _ = c.takeMissingCall();
            return null;
        }
        return if (raw) |p| InstanceData.fromRaw(p) else null;
    }
};

/// The serial of the next env's `InstanceData` (32 bits: some targets have
/// no 64-bit atomics).
var next_serial: std.atomic.Value(u32) = .init(1);

/// Which envs are alive, by `InstanceData.serial` (#35). A handle that
/// another thread may use after its env is gone (`napi.Captured`, a
/// `ThreadsafeFunction`, a `Waker`) makes its Node-API call between
/// `enter(serial)` and `leave(serial)`: the env's teardown `retire`s its
/// serial before the host frees the env's thread-safe functions and waits
/// for that env's calls in flight, so a late call becomes a no-op instead
/// of a use of freed memory. A serial is never reused, so a new env at the
/// address of an old one is not mistaken for it.
///
/// The spin lock only guards the list, never a Node-API call: a call in
/// flight holds a count on its env's entry, which a teardown waits for
/// (only its own env's), and an `enter` during a teardown fails at once,
/// even on the thread of a call in flight - nothing waits in a cycle.
pub const live = struct {
    var locked: std.atomic.Value(bool) = .init(false);
    /// The envs alive (a handful: the main thread and the workers'), and
    /// those whose teardown waits for calls in flight.
    var entries: std.ArrayList(Entry) = .empty;

    const Entry = struct {
        serial: u32,
        /// The env's JS thread (the one that made its state).
        thread: std.Thread.Id,
        /// Calls between `enter` and `leave`.
        calls: u32 = 0,
        /// The env is being torn down: `enter` fails.
        retired: bool = false,
    };

    /// Results that JS in an env will settle later - a promise that a
    /// thread-safe function's callback returned, which a native thread
    /// waits for (#44) - by key. The env's teardown settles those still
    /// pending with `error.Closing`; a settle function called afterwards
    /// finds its key gone and does nothing. (Its memory is kept while any
    /// env is alive: a call that waits for its result tracks it.)
    var settles: std.AutoHashMapUnmanaged(u32, Tracked) = .empty;
    var next_key: u32 = 1;

    const Tracked = struct { serial: u32, settle: *Settle };

    /// A result an env will settle (embedded in it): `close` settles it
    /// with `error.Closing` when the env goes first, on the env's thread.
    pub const Settle = struct {
        close: *const fn (settle: *Settle) void,
    };

    fn lock() void {
        while (locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock() void {
        locked.store(false, .release);
    }

    /// Locked.
    fn find(serial: u32) ?*Entry {
        for (entries.items) |*entry| if (entry.serial == serial) return entry;
        return null;
    }

    /// Whether the env `serial` is alive; if so, it stays alive until
    /// `leave(serial)`. Any thread.
    pub fn enter(serial: u32) bool {
        lock();
        defer unlock();
        const entry = find(serial) orelse return false;
        if (entry.retired) return false;
        entry.calls += 1;
        return true;
    }

    /// Ends what `enter` began (only after it returned true).
    pub fn leave(serial: u32) void {
        lock();
        defer unlock();
        find(serial).?.calls -= 1;
    }

    /// On the env's JS thread.
    fn add(serial: u32) error{OutOfMemory}!void {
        lock();
        defer unlock();
        try entries.append(config.allocator, .{ .serial = serial, .thread = std.Thread.getCurrentId() });
    }

    /// Whether the calling thread is the JS thread of an env this addon is
    /// loaded in (every such env has its state from registration on): a
    /// thread that must not block on what JS would have to do (1.16). Any
    /// thread.
    pub fn isJsThread() bool {
        const me = std.Thread.getCurrentId();
        lock();
        defer unlock();
        for (entries.items) |entry| if (entry.thread == me) return true;
        return false;
    }

    /// The env `serial` is going away: from now on `enter` fails, and once
    /// the calls in flight are over, this returns. Idempotent.
    pub fn retire(serial: u32) void {
        lock();
        const entry = find(serial) orelse return unlock();
        entry.retired = true;
        while (find(serial).?.calls != 0) {
            unlock();
            std.atomic.spinLoopHint();
            lock();
        }
        for (entries.items, 0..) |item, i| if (item.serial == serial) {
            _ = entries.swapRemove(i);
            break;
        };
        if (entries.items.len == 0) entries.clearAndFree(config.allocator);
        unlock();
        defer {
            lock();
            if (entries.items.len == 0 and settles.count() == 0) settles.clearAndFree(config.allocator);
            unlock();
        }
        // No new result can be tracked for the env: settle the pending ones.
        while (takeSettle(serial)) |settle| settle.close(settle);
    }

    /// Tracks a result that JS in the env `serial` will settle, until
    /// `untrack(key)` or the env's teardown, whichever comes first (and
    /// takes it). The key is what the settle functions carry, rather than
    /// a pointer to `settle`, which the teardown may have freed by the time
    /// one of them runs. `Closing`: the env is gone or going. Any thread.
    pub fn track(serial: u32, settle: *Settle) error{ Closing, OutOfMemory }!u32 {
        lock();
        defer unlock();
        const entry = find(serial) orelse return error.Closing;
        if (entry.retired) return error.Closing;
        try settles.ensureUnusedCapacity(config.allocator, 1);
        var key = next_key;
        while (key == 0 or settles.contains(key)) key +%= 1;
        next_key = key +% 1;
        settles.putAssumeCapacityNoClobber(key, .{ .serial = serial, .settle = settle });
        return key;
    }

    /// Takes back the result `track` returned `key` for, or null if the
    /// env's teardown has taken it (and settled it). Any thread.
    pub fn untrack(key: u32) ?*Settle {
        lock();
        defer unlock();
        const kv = settles.fetchRemove(key) orelse return null;
        return kv.value.settle;
    }

    /// Takes one result tracked for the env `serial`.
    fn takeSettle(serial: u32) ?*Settle {
        lock();
        defer unlock();
        var it = settles.iterator();
        const key = while (it.next()) |kv| {
            if (kv.value_ptr.serial == serial) break kv.key_ptr.*;
        } else return null;
        return settles.fetchRemove(key).?.value.settle;
    }

    /// Whether the env `serial` is alive (a snapshot).
    pub fn isAlive(serial: u32) bool {
        if (!enter(serial)) return false;
        leave(serial);
        return true;
    }

    /// An env cleanup hook whose argument is the serial.
    fn retireHook(arg: ?*anyopaque) callconv(.c) void {
        retire(@intCast(@intFromPtr(arg)));
    }
};

/// napi-zig's per-env state, kept with `napi_set_instance_data`: an addon
/// must not call that function itself (it would replace this; use
/// `napi.InstanceData(T)` for state of its own).
pub const InstanceData = struct {
    /// Tells napi-zig's state apart from a pointer an addon stored with a
    /// raw `napi_set_instance_data` (checked in safe builds).
    magic: u64 = magic_value,
    /// Tells envs apart even when a new one reuses the address of one that
    /// is gone (worker threads): unique for the life of the process.
    serial: u32,
    /// Set while a native value is being wrapped into a fresh JS instance;
    /// the class constructor adopts it instead of calling `init`.
    pending_native: ?*anyopaque = null,
    constructors: std.ArrayList(Constructor) = .empty,
    /// Native instance address -> weak reference to its JS object, so that a
    /// `*T` returned from Zig maps back to the object that owns it.
    instances: std.AutoHashMapUnmanaged(usize, c.napi_ref) = .empty,
    /// How stream steps parked on a `napi.Waker` are woken: one
    /// thread-safe function for the env, created on first use and never
    /// released (it closes with the env). See `async/waker.zig`.
    wake_tsfn: c.napi_threadsafe_function = null,
    /// Where `napi.Captured.deinit` sends a value to be released on the JS
    /// thread: created on first use, closes with the env.
    release_tsfn: c.napi_threadsafe_function = null,
    /// Where a pool thread posts the result of an async iterator's or a
    /// stream's step before it waits for the next one (`step.Lane`, 1.18):
    /// the first for most results, the second (made first) for a result -
    /// or an empty marker - that is to reach JS after a turn of the event
    /// loop (1.20). Created on first use, close with the env.
    step_tsfns: [2]c.napi_threadsafe_function = .{ null, null },
    /// Stream steps parked on a waker; while there are any, `wake_tsfn`
    /// keeps the event loop alive.
    parked_steps: u32 = 0,
    /// The wakers of `Async` tasks that poll, reused from task to task
    /// (see `async/work.zig`).
    task_hubs: @import("../async/work.zig").TaskHub.Pool = .{},
    /// The heap memory of a synchronous call's arena, kept for the next
    /// call that outgrows its stack buffer (see `CallAllocator` in
    /// `binding/function.zig`): null while a call has borrowed it.
    spare_call_arena: ?std.heap.ArenaAllocator.State = null,
    /// A buffer `Env.createString` transcodes large strings into, kept
    /// for the next one: null while it is in use.
    transcode_buffer: ?[]align(2) u8 = null,
    /// The last conversion error whose message got a path (weak; see
    /// `convert.atPath`, 1.13): an outer value then extends that path
    /// instead of starting one.
    path_error: c.napi_ref = null,
    /// The addon's own per-env values (`napi.InstanceData(T)`), in the
    /// order they were made.
    user_slots: std.ArrayList(UserSlot) = .empty,
    /// The env is being torn down: no new user slot is made.
    finalizing: bool = false,

    const magic_value: u64 = 0x6e61_7069_7a69_6731; // "napizig1"

    /// A value of `napi.InstanceData(T)`: `id` names `T`.
    pub const UserSlot = struct {
        id: *const anyopaque,
        value: *anyopaque,
        /// Runs `T.deinit` (if any) and frees the value.
        destroy: *const fn (value: *anyopaque, env: Env) void,
    };

    fn create(env: Env) error{ OutOfMemory, Failed }!*InstanceData {
        const data = try config.allocator.create(InstanceData);
        data.* = .{ .serial = next_serial.fetchAdd(1, .monotonic) };
        live.add(data.serial) catch |err| {
            config.allocator.destroy(data);
            return err;
        };
        if (c.napi_set_instance_data(env.raw, data, &InstanceData.finalize, null) != .ok) {
            _ = c.takeMissingCall();
            live.retire(data.serial);
            config.allocator.destroy(data);
            return error.Failed;
        }
        // The env's thread-safe functions are freed in its teardown, after
        // its cleanup hooks have run (Node.js runs every hook, then closes
        // the handles; the finalizer below covers a host that does not):
        // from then on a late call from another thread is a no-op.
        _ = c.napi_add_env_cleanup_hook(env.raw, &live.retireHook, @ptrFromInt(data.serial));
        _ = c.takeMissingCall();
        return data;
    }

    fn fromRaw(raw: *anyopaque) *InstanceData {
        const data: *InstanceData = @ptrCast(@alignCast(raw));
        if (std.debug.runtime_safety and data.magic != magic_value) {
            @panic("napi-zig: this env's instance data is not napi-zig's: the addon (or a library it links) called napi_set_instance_data, which replaced the per-env state napi-zig keeps there. Use napi.InstanceData(T) for per-env data of your own.");
        }
        return data;
    }

    pub fn findUserSlot(data: *InstanceData, id: *const anyopaque) ?*UserSlot {
        for (data.user_slots.items) |*slot| {
            if (slot.id == id) return slot;
        }
        return null;
    }

    /// `name`: what the class is called in JS (its export name).
    pub const Constructor = struct { id: *const anyopaque, ref: c.napi_ref, name: []const u8 = "" };

    pub fn constructorName(data: *InstanceData, id: *const anyopaque) ?[]const u8 {
        for (data.constructors.items) |entry| {
            if (entry.id == id) return entry.name;
        }
        return null;
    }

    pub fn findConstructor(data: *InstanceData, id: *const anyopaque) ?c.napi_ref {
        for (data.constructors.items) |entry| {
            if (entry.id == id) return entry.ref;
        }
        return null;
    }

    fn finalize(raw_env: c.napi_env, raw: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const data: *InstanceData = @ptrCast(@alignCast(raw.?));
        const env: Env = .{ .raw = raw_env };
        // Other threads' late calls are no-ops from here on.
        live.retire(data.serial);
        // The addon's values first, newest first, while napi-zig's state
        // is still whole (a `deinit` may delete its references, release
        // its handles...).
        data.finalizing = true;
        while (data.user_slots.pop()) |slot| slot.destroy(slot.value, env);
        data.user_slots.deinit(config.allocator);
        for (data.constructors.items) |entry| _ = c.napi_delete_reference(raw_env, entry.ref);
        data.constructors.deinit(config.allocator);
        data.instances.deinit(config.allocator);
        data.task_hubs.deinit(env);
        if (data.spare_call_arena) |state| state.promote(config.allocator).deinit();
        if (data.transcode_buffer) |buffer| config.allocator.free(buffer);
        if (data.path_error != null) _ = c.napi_delete_reference(raw_env, data.path_error);
        config.allocator.destroy(data);
    }
};

test "live: a retired env's calls fail, a teardown waits for the calls in flight" {
    const serial = next_serial.fetchAdd(1, .monotonic);
    try live.add(serial);
    try std.testing.expect(live.isAlive(serial));
    // (`add` ran here: this is the env's thread, and only this.)
    try std.testing.expect(live.isJsThread());
    const OtherThread = struct {
        fn run(seen: *bool) void {
            seen.* = live.isJsThread();
        }
    };
    var seen_elsewhere = true;
    const other_thread = try std.Thread.spawn(.{}, OtherThread.run, .{&seen_elsewhere});
    other_thread.join();
    try std.testing.expect(!seen_elsewhere);
    try std.testing.expect(live.enter(serial));
    // A teardown on another thread waits for the call in flight.
    const Teardown = struct {
        done: std.atomic.Value(bool) = .init(false),
        fn run(t: *@This(), s: u32) void {
            live.retire(s);
            t.done.store(true, .release);
        }
    };
    var teardown: Teardown = .{};
    const thread = try std.Thread.spawn(.{}, Teardown.run, .{ &teardown, serial });
    // (Once the teardown has begun, a new call fails at once - even on the
    // thread of the call in flight.)
    while (live.isAlive(serial)) std.atomic.spinLoopHint();
    try std.testing.expect(!live.enter(serial));
    try std.testing.expect(!teardown.done.load(.acquire));
    live.leave(serial);
    thread.join();
    try std.testing.expect(teardown.done.load(.acquire));
    try std.testing.expect(!live.isAlive(serial));
    live.retire(serial);
    try std.testing.expect(!live.isAlive(0));
}

test "live: a teardown settles the results its env still tracks, once" {
    const Result = struct {
        settle: live.Settle = .{ .close = close },
        closed: u32 = 0,
        fn close(s: *live.Settle) void {
            const r: *@This() = @fieldParentPtr("settle", s);
            r.closed += 1;
        }
    };
    const serial = next_serial.fetchAdd(1, .monotonic);
    const other = next_serial.fetchAdd(1, .monotonic);
    try live.add(serial);
    try live.add(other);
    var settled: Result = .{};
    var pending: [3]Result = .{ .{}, .{}, .{} };
    var theirs: Result = .{};
    const settled_key = try live.track(serial, &settled.settle);
    for (&pending) |*r| _ = try live.track(serial, &r.settle);
    const their_key = try live.track(other, &theirs.settle);
    // Settled by JS: taken back before the teardown.
    try std.testing.expectEqual(&settled.settle, live.untrack(settled_key).?);
    live.retire(serial);
    for (pending) |r| try std.testing.expectEqual(1, r.closed);
    try std.testing.expectEqual(0, settled.closed);
    // A gone env tracks nothing; another env's results stay.
    try std.testing.expectError(error.Closing, live.track(serial, &settled.settle));
    try std.testing.expectEqual(null, live.untrack(settled_key));
    live.retire(serial);
    try std.testing.expectEqual(0, theirs.closed);
    try std.testing.expectEqual(&theirs.settle, live.untrack(their_key).?);
    // A settle function that runs after the teardown finds nothing.
    try std.testing.expectEqual(null, live.untrack(their_key));
    live.retire(other);
    try std.testing.expectEqual(0, theirs.closed);
}
