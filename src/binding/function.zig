//! Turns plain Zig functions into `napi_callback`s.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const class = @import("class.zig");
const async_mod = @import("../async/work.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const Value = @import("../core/value.zig").Value;
const This = @import("../core/value.zig").This;

/// The allocator handed to a synchronous call: a small buffer on the native
/// stack, falling back to an arena. Most calls (a short string in, a short
/// string out) never touch the heap.
///
/// With an env (`initIn`), the arena's heap memory is kept for the next
/// call in that env (up to `retained_limit` bytes) instead of being given
/// back: large blocks would otherwise be mapped and unmapped by the
/// allocator on every call (`std.heap.smp_allocator` maps anything over
/// 32 KiB directly), which made a 64 KiB string argument several times
/// slower to read than with `malloc`.
pub const CallAllocator = struct {
    buffer: [stack_size]u8 align(16) = undefined,
    used: usize = 0,
    arena: ArenaAllocator,
    /// The env whose spare arena this call may borrow, until it has tried.
    env: ?Env = null,
    /// Where this call's arena goes back to (the env's slot), once the
    /// stack buffer overflowed.
    slot: ?*?ArenaAllocator.State = null,

    pub const stack_size = 1024;
    pub const retained_limit = 1024 * 1024;

    pub fn init() CallAllocator {
        return .{ .arena = .init(config.allocator) };
    }

    /// A call allocator that reuses the heap memory of earlier calls in `env`.
    pub fn initIn(env: Env) CallAllocator {
        return .{ .arena = .init(config.allocator), .env = env };
    }

    pub fn deinit(self: *CallAllocator) void {
        if (self.slot) |slot| {
            // A nested call may have filled the slot meanwhile: keep one.
            if (slot.* == null and self.arena.reset(.{ .retain_with_limit = retained_limit })) {
                slot.* = self.arena.state;
                return;
            }
        }
        self.arena.deinit();
    }

    /// Takes the env's spare arena, if there is one, on the first
    /// allocation the stack buffer cannot serve.
    fn borrow(self: *CallAllocator) void {
        const env = self.env orelse return;
        self.env = null;
        // (The unit tests link no Node-API.)
        if (@import("builtin").is_test) return;
        const data = env.instanceDataOrNull() orelse return;
        self.slot = &data.spare_call_arena;
        if (data.spare_call_arena) |state| {
            self.arena.deinit();
            self.arena = state.promote(config.allocator);
            data.spare_call_arena = null;
        }
    }

    pub fn allocator(self: *CallAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn owns(self: *CallAllocator, memory: []u8) bool {
        const start = @intFromPtr(&self.buffer);
        const address = @intFromPtr(memory.ptr);
        return address >= start and address < start + stack_size;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CallAllocator = @ptrCast(@alignCast(ctx));
        const start = alignment.forward(@intFromPtr(&self.buffer) + self.used) - @intFromPtr(&self.buffer);
        if (start <= stack_size and len <= stack_size - start) {
            self.used = start + len;
            return self.buffer[start..].ptr;
        }
        if (self.env != null) self.borrow();
        return self.arena.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CallAllocator = @ptrCast(@alignCast(ctx));
        if (!self.owns(memory)) return self.arena.allocator().rawResize(memory, alignment, new_len, ret_addr);
        // Only the most recent stack allocation can change size in place.
        const start = @intFromPtr(memory.ptr) - @intFromPtr(&self.buffer);
        if (start + memory.len != self.used) return new_len <= memory.len;
        if (new_len > stack_size - start) return false;
        self.used = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CallAllocator = @ptrCast(@alignCast(ctx));
        if (!self.owns(memory)) return self.arena.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CallAllocator = @ptrCast(@alignCast(ctx));
        if (!self.owns(memory)) return self.arena.allocator().rawFree(memory, alignment, ret_addr);
        const start = @intFromPtr(memory.ptr) - @intFromPtr(&self.buffer);
        if (start + memory.len == self.used) self.used = start;
    }
};

test CallAllocator {
    var call: CallAllocator = .init();
    defer call.deinit();
    const a = call.allocator();

    const small = try a.alloc(u8, 100);
    try std.testing.expect(call.owns(small));
    var list: std.ArrayList(u64) = .empty;
    for (0..2000) |i| try list.append(a, i); // grows past the stack buffer
    try std.testing.expect(!call.owns(std.mem.sliceAsBytes(list.items)));
    for (list.items, 0..) |item, i| try std.testing.expectEqual(i, item);
    @memset(small, 0xaa);
    const big = try a.alloc(u8, 4096);
    try std.testing.expect(!call.owns(big));
    a.free(big);
    const text = try std.fmt.allocPrint(a, "{s}-{d}", .{ "call", 42 });
    try std.testing.expectEqualStrings("call-42", text);
    try std.testing.expectEqual(@as(u8, 0xaa), small[99]);
}

/// What a parameter receives. Everything except `.js` is injected by the
/// framework and does not consume a JS argument.
pub const ParamKind = enum { js, env, allocator, this, self, bound };

pub fn paramKind(comptime P: type, comptime index: usize, comptime Self: ?type) ParamKind {
    return boundParamKind(P, index, Self, null);
}

/// `paramKind` for a function bound to data of type `Bound` (a run-time
/// property, see `property.zig`): its first parameter is that data.
fn boundParamKind(comptime P: type, comptime index: usize, comptime Self: ?type, comptime Bound: ?type) ParamKind {
    if (Bound) |B| {
        if (index == 0 and (P == *B or P == *const B)) return .bound;
    }
    if (P == Env) return .env;
    if (P == Allocator) return .allocator;
    if (P == This) return .this;
    if (Self) |S| {
        if (index == 0 and isSelfType(P, S)) return .self;
    }
    return .js;
}

pub fn isSelfType(comptime P: type, comptime S: type) bool {
    return P == S or P == *S or P == *const S;
}

pub fn jsParamCount(comptime F: type, comptime Self: ?type) usize {
    return boundJsParamCount(F, Self, null);
}

fn boundJsParamCount(comptime F: type, comptime Self: ?type, comptime Bound: ?type) usize {
    var n: usize = 0;
    for (@typeInfo(F).@"fn".param_types, 0..) |P, i| {
        if (boundParamKind(P orelse return n, i, Self, Bound) == .js) n += 1;
    }
    return n;
}

/// The return type of `func` with the error union (if any) stripped.
pub fn Payload(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type orelse
        @compileError("napi: functions with a generic return type cannot be exported");
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
}

/// Compile-time check of an exported signature. `label` names the export
/// in the error, e.g. "function 'resize'" or "method 'Image.resize'".
pub fn validate(comptime label: []const u8, comptime F: type, comptime Self: ?type, comptime Root: ?type) void {
    validateBound(label, F, Self, null, Root);
}

pub fn validateBound(comptime label: []const u8, comptime F: type, comptime Self: ?type, comptime Bound: ?type, comptime Root: ?type) void {
    const hint = " Use a supported type or napi.Value, or make the declaration non-pub.";
    const info = @typeInfo(F).@"fn";
    if (info.is_generic) @compileError("napi: " ++ label ++ " is generic and cannot be exported");
    if (Bound) |B| {
        if (info.param_types.len == 0 or boundParamKind(info.param_types[0].?, 0, Self, B) != .bound) {
            @compileError("napi: " ++ label ++ " is bound to a '*" ++ @typeName(B) ++ "', so its first parameter must be '*" ++
                @typeName(B) ++ "' or '*const " ++ @typeName(B) ++ "'");
        }
    }
    for (info.param_types, 0..) |maybe, i| {
        const P = maybe.?;
        if (boundParamKind(P, i, Self, Bound) != .js) continue;
        if (convert.problem(P, .input, Root)) |p| {
            @compileError(std.fmt.comptimePrint("napi: {s}: parameter {d} ('{s}'): '{s}' {s}." ++ hint, .{
                label, i + 1, @typeName(P), @typeName(p.culprit), p.reason,
            }));
        }
    }
    const R = Payload(F);
    if (convert.problem(R, .output, Root)) |p| {
        @compileError(std.fmt.comptimePrint("napi: {s}: return type '{s}': '{s}' {s}." ++ hint, .{
            label, @typeName(R), @typeName(p.culprit), p.reason,
        }));
    }
}

/// Decodes the JS arguments of the current call and invokes `func`.
///
/// `Self` is the class the function is a method of (its first parameter may
/// then be `Self`, `*Self` or `*const Self`, taken from `this`).
pub fn invoke(
    comptime func: anytype,
    comptime Self: ?type,
    env: Env,
    info: c.napi_callback_info,
    arena: Allocator,
) anyerror!Payload(@TypeOf(func)) {
    return invokeBound(func, Self, null, .method, env, info, arena);
}

/// `invoke` for a function whose first parameter is a `*Bound`: the data
/// the JS function was created with.
fn invokeBound(
    comptime func: anytype,
    comptime Self: ?type,
    comptime Bound: ?type,
    comptime receiver: class.Receiver,
    env: Env,
    info: c.napi_callback_info,
    arena: Allocator,
) anyerror!Payload(@TypeOf(func)) {
    const F = @TypeOf(func);
    var argv: [boundJsParamCount(F, Self, Bound)]c.napi_value = undefined;
    var args = try decodeInto(func, Self, Bound, receiver, env, info, arena, &argv, null);
    const result = @call(.auto, func, args);
    if (comptime @import("builtin").cpu.arch.isWasm()) writeBack(F, Self, Bound, env, &args, &argv);
    return if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
}

/// A call's `this` and the JS arguments a method `func` of `Self` takes,
/// fetched once with `fetchCall` (1.16): a caller that needs `this` before
/// it decodes the arguments (a generator, to find its state) asks the host
/// once instead of twice. `argv` has room for at least `min_args` (a
/// generator's `return(value)` / `throw(error)` need the value even when
/// their hook does not take it).
pub fn CallInfo(comptime func: anytype, comptime Self: type, comptime min_args: usize) type {
    return struct {
        this: c.napi_value = null,
        /// Arguments not passed are `undefined`.
        argv: [@max(min_args, jsParamCount(@TypeOf(func), Self))]c.napi_value = @splat(null),
    };
}

/// Fetches what `CallInfo` holds, in one `napi_get_cb_info`.
pub fn fetchCall(comptime func: anytype, comptime Self: type, comptime min_args: usize, env: Env, info: c.napi_callback_info) Error!CallInfo(func, Self, min_args) {
    var call: CallInfo(func, Self, min_args) = .{};
    var argc: usize = call.argv.len;
    try env.check(c.napi_get_cb_info(env.raw, info, &argc, if (call.argv.len == 0) null else &call.argv, &call.this, null));
    // Node-API fills the slots of arguments not passed with `undefined`;
    // for a host that leaves them, so does this (one call, only then).
    var undefined_value: c.napi_value = null;
    for (&call.argv) |*arg| {
        if (arg.* == null) {
            if (undefined_value == null) undefined_value = try env.getUndefined();
            arg.* = undefined_value;
        }
    }
    return call;
}

/// The decoded arguments of a call to `func`, a method of `Self` called
/// on `self` (the receiver, already unwrapped from `call.this`; `call`
/// from `fetchCall`), without calling it: every JS argument is converted
/// first, so a caller that keeps state (a generator, 1.12) changes nothing
/// when this fails. Release resources the arguments hold with
/// `abandonArgs` if the function is then not called.
pub fn decodeArgs(
    comptime func: anytype,
    comptime Self: type,
    env: Env,
    call: anytype,
    arena: Allocator,
    self: *Self,
) anyerror!std.meta.ArgsTuple(@TypeOf(func)) {
    const count = comptime jsParamCount(@TypeOf(func), Self);
    return decodeFetched(func, Self, null, .method, env, call.this, null, call.argv[0..count], arena, self);
}

/// Gives back what decoded arguments acquired (see `decodeArgs`).
pub fn abandonArgs(env: Env, args: anytype) void {
    inline for (args) |arg| abandon(env, arg);
}

fn decodeInto(
    comptime func: anytype,
    comptime Self: ?type,
    comptime Bound: ?type,
    comptime receiver: class.Receiver,
    env: Env,
    info: c.napi_callback_info,
    arena: Allocator,
    argv: *[boundJsParamCount(@TypeOf(func), Self, Bound)]c.napi_value,
    /// The receiver, if the caller unwrapped it already.
    known_self: if (Self) |S| ?*S else ?*anyopaque,
) anyerror!std.meta.ArgsTuple(@TypeOf(func)) {
    const F = @TypeOf(func);
    const fn_info = @typeInfo(F).@"fn";
    if (fn_info.is_generic) @compileError("napi: generic functions cannot be exported");

    const js_count = comptime boundJsParamCount(F, Self, Bound);
    var argc: usize = js_count;
    var this: c.napi_value = null;
    var data: ?*anyopaque = null;
    try env.check(c.napi_get_cb_info(env.raw, info, &argc, if (js_count == 0) null else argv, &this, if (Bound == null) null else &data));
    return decodeFetched(func, Self, Bound, receiver, env, this, data, argv, arena, known_self);
}

/// `decodeInto` once the host has been asked for `this`, the arguments
/// and the data pointer.
fn decodeFetched(
    comptime func: anytype,
    comptime Self: ?type,
    comptime Bound: ?type,
    comptime receiver: class.Receiver,
    env: Env,
    this: c.napi_value,
    data: ?*anyopaque,
    argv: *const [boundJsParamCount(@TypeOf(func), Self, Bound)]c.napi_value,
    arena: Allocator,
    known_self: if (Self) |S| ?*S else ?*anyopaque,
) anyerror!std.meta.ArgsTuple(@TypeOf(func)) {
    const F = @TypeOf(func);
    const fn_info = @typeInfo(F).@"fn";

    var args: std.meta.ArgsTuple(F) = undefined;
    comptime var js_index: usize = 0;
    inline for (fn_info.param_types, 0..) |maybe_param, i| {
        const P = maybe_param.?;
        switch (comptime boundParamKind(P, i, Self, Bound)) {
            .bound => args[i] = @ptrCast(@alignCast(data.?)),
            .env => args[i] = env,
            .allocator => args[i] = arena,
            .this => args[i] = .{ .value = .{ .env = env, .raw = this } },
            .self => {
                const ptr = known_self orelse try class.Class(Self.?).unwrapThis(receiver, env, this);
                args[i] = if (P == Self.?) ptr.* else ptr;
            },
            .js => {
                args[i] = convert.fromJs(P, env, argv[js_index], arena) catch |err| {
                    // The function will not run: give back what earlier
                    // arguments acquired (e.g. thread-safe functions).
                    inline for (0..i) |done| abandon(env, args[done]);
                    return err;
                };
                js_index += 1;
            },
        }
    }
    return args;
}

/// WebAssembly: emnapi hands native code a copy of a JS buffer's contents
/// in wasm memory, so what the call wrote into a `Buffer`, `ArrayBuffer`
/// or `TypedArray` argument is copied back (`napiWriteBack`).
fn writeBack(comptime F: type, comptime Self: ?type, comptime Bound: ?type, env: Env, args: anytype, argv: anytype) void {
    comptime var js_index: usize = 0;
    inline for (@typeInfo(F).@"fn".param_types, 0..) |maybe_param, i| {
        const P = maybe_param.?;
        if (comptime boundParamKind(P, i, Self, Bound) == .js) {
            const Inner = switch (@typeInfo(P)) {
                .optional => |o| o.child,
                else => P,
            };
            if (comptime convert.hasHook(Inner, "napiWriteBack")) {
                const arg: ?Inner = args[i];
                if (arg) |a| a.napiWriteBack(env, argv[js_index]);
            }
            js_index += 1;
        }
    }
}

/// Releases a converted argument that owns a resource, when the call is
/// aborted before the user function could take ownership of it.
fn abandon(env: Env, arg: anytype) void {
    if (comptime convert.hasHook(@TypeOf(arg), "napiAbandon")) arg.napiAbandon(env);
}

/// Wraps a free function (or, with `Self`, a method) as a `napi_callback`.
pub fn callback(comptime func: anytype, comptime Self: ?type) c.napi_callback {
    return callbackFor(func, Self, null, .method);
}

/// `callback` for the getter or setter of a class accessor: unlike a
/// method's, its receiver is always type-checked (see `class.Receiver`).
pub fn accessorCallback(comptime func: anytype, comptime Self: ?type) c.napi_callback {
    return callbackFor(func, Self, null, .accessor);
}

/// `callback` for a function bound to data of type `Bound`, passed as the
/// callback's data pointer.
pub fn boundCallback(comptime func: anytype, comptime Self: ?type, comptime Bound: ?type) c.napi_callback {
    return callbackFor(func, Self, Bound, .accessor);
}

fn callbackFor(comptime func: anytype, comptime Self: ?type, comptime Bound: ?type, comptime receiver: class.Receiver) c.napi_callback {
    const P = Payload(@TypeOf(func));
    const is_async = comptime async_mod.isAsync(P);

    return &struct {
        fn cb(raw_env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
            const env: Env = .{ .raw = raw_env };
            return run(env, info) catch |err| {
                env.throwZigError(err);
                return null;
            };
        }

        fn run(env: Env, info: c.napi_callback_info) anyerror!c.napi_value {
            if (is_async) {
                // The arena outlives this call: it is handed to the task and
                // released when the promise settles.
                const arena = try config.allocator.create(ArenaAllocator);
                arena.* = .init(config.allocator);
                const task = invokeBound(func, Self, Bound, receiver, env, info, arena.allocator()) catch |err| {
                    arena.deinit();
                    config.allocator.destroy(arena);
                    return err;
                };
                return task.start(env, arena);
            }
            var call: CallAllocator = .initIn(env);
            defer call.deinit();
            const result = try invokeBound(func, Self, Bound, receiver, env, info, call.allocator());
            return convert.toJs(env, result);
        }
    }.cb;
}

/// A JS function made at run time from a Zig function: the same argument
/// conversion, injected parameters, error handling and async results as an
/// exported function, under the JS name `name`. (napi-rs:
/// `Env::create_function`.) The function holds no state; to give it some,
/// close over a pub `var` or a struct the caller keeps.
pub fn create(env: Env, comptime name: [:0]const u8, comptime func: anytype) @import("../core/env.zig").Error!Value {
    comptime validate("function '" ++ name ++ "'", @TypeOf(func), null, null);
    var result: c.napi_value = null;
    try env.check(c.napi_create_function(env.raw, name.ptr, name.len, callback(func, null), null, &result));
    return .{ .env = env, .raw = result };
}
