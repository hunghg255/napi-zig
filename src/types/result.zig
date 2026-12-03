//! `JsError` and `Result(T)`: a JS error described in Zig - a message, a
//! `code` and its class - and a result that is either a value or such an
//! error. (1.23)
//!
//! A work function of a `napi.Async` task runs on a pool thread and cannot
//! make JS values, so until 1.23 it could only fail with a Zig error, which
//! rejects with an `Error` whose `message` and `code` are the error's name.
//! A `Result` carries napi-rs's `Error::new(Status::GenericFailure, msg)`
//! instead:
//!
//!     fn decodeWork(arena: std.mem.Allocator, bytes: []const u8) napi.Result(Image) {
//!         const image = codec.decode(bytes) catch |err|
//!             return .failPrint(arena, "GenericFailure", "Decode image failed: {s}", .{@errorName(err)});
//!         return .{ .ok = image };
//!     }
//!
//!     pub fn decode(bytes: []const u8) napi.Async(napi.Result(Image)) {
//!         return .spawn(decodeWork, .{bytes});
//!     }
//!
//! The promise resolves with the image, or rejects with an `Error` whose
//! `message` is "Decode image failed: ..." and whose `code` is
//! "GenericFailure". Returned from an exported function, `.err` is thrown.
//! TypeScript sees `T` (`Promise<T>` for the task).

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("napi-sys");
const convert = @import("../convert/convert.zig");
const env_mod = @import("../core/env.zig");
const Env = env_mod.Env;
const Error = env_mod.Error;
const ErrorKind = env_mod.ErrorKind;

/// A JS error to be: its class (`kind`), `message` and `code` (none:
/// no `code` property). The strings are only read when the error is made,
/// on the JS thread: string literals, or memory that lives until then (a
/// task's arena lives until its promise settles; a call's until it
/// returns).
pub const JsError = struct {
    message: []const u8,
    code: ?[]const u8 = null,
    kind: ErrorKind = .@"error",

    pub const napi_ts = .{ .literal = "Error" };

    pub fn init(code: ?[]const u8, message: []const u8) JsError {
        return .{ .code = code, .message = message };
    }

    /// The message formatted into `arena` (an allocator that outlives the
    /// error, such as a task's). Out of memory, the message is `fmt`
    /// itself, unformatted.
    pub fn print(arena: Allocator, code: ?[]const u8, comptime fmt: []const u8, args: anytype) JsError {
        return .{ .code = code, .message = std.fmt.allocPrint(arena, fmt, args) catch fmt };
    }

    /// Makes the `Error` (`TypeError`, `RangeError`) object, without
    /// throwing it.
    pub fn create(self: JsError, env: Env) Error!c.napi_value {
        const message = try env.createString(self.message);
        const code = if (self.code) |text| try env.createString(text) else null;
        var result: c.napi_value = null;
        try env.check(switch (self.kind) {
            .@"error" => c.napi_create_error(env.raw, code, message, &result),
            .type_error => c.napi_create_type_error(env.raw, code, message, &result),
            .range_error => c.napi_create_range_error(env.raw, code, message, &result),
        });
        return result;
    }

    /// Throws it (unless an exception is already pending).
    pub fn throw(self: JsError, env: Env) error{PendingException} {
        if (env.isExceptionPending()) return error.PendingException;
        const value = self.create(env) catch return error.PendingException;
        return env.throwValue(value);
    }

    /// As a value (an argument of a JS callback, a field of a result) it
    /// is the error object, not thrown.
    pub fn toNapi(self: JsError, env: Env) Error!c.napi_value {
        return self.create(env);
    }
};

/// A `T`, or a `JsError`. As the result of an exported function or of a
/// `napi.Async` task, `.ok` is converted as `T` and `.err` is thrown - the
/// task's promise rejects with it. `.d.ts`: `T`. (1.23)
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: JsError,

        const Self = @This();
        pub const napi_ts = .{ .type = T };
        pub const napi_result = T;

        /// `.err` with this `code` and `message` (see `JsError`).
        pub fn fail(code: ?[]const u8, message: []const u8) Self {
            return .{ .err = .init(code, message) };
        }

        /// `.err` with a message formatted into `arena` (see `JsError.print`).
        pub fn failPrint(arena: Allocator, code: ?[]const u8, comptime fmt: []const u8, args: anytype) Self {
            return .{ .err = .print(arena, code, fmt, args) };
        }

        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            switch (self) {
                .ok => |value| return convert.toJs(env, value),
                .err => |e| return e.throw(env),
            }
        }
    };
}
