//! napi-zig: write Node.js native addons in plain Zig.
//!
//!     const napi = @import("napi");
//!
//!     pub fn sum(a: i32, b: i32) i32 {
//!         return a + b;
//!     }
//!
//!     comptime {
//!         napi.module(@This());
//!     }

const std = @import("std");

/// Raw Node-API C ABI, for anything the wrappers do not cover yet. This is
/// the `napi-sys` module, which can also be imported on its own.
pub const sys = @import("napi-sys");
/// Alias of `sys` (its name before 1.1).
pub const c = sys;
pub const config = @import("core/config.zig");
/// The allocator of threaded WebAssembly builds (internal).
pub const wasm_heap = @import("core/wasm_heap.zig");

pub const Env = @import("core/env.zig").Env;
pub const Error = @import("core/env.zig").Error;
pub const ErrorKind = @import("core/env.zig").ErrorKind;
pub const Value = @import("core/value.zig").Value;
pub const Ref = @import("core/value.zig").Ref;
pub const This = @import("core/value.zig").This;
/// A value of the addon's own per env (main thread, each worker), released
/// at env teardown; use it instead of `napi_set_instance_data`, which
/// napi-zig owns (1.14; stable from 1.16).
pub const InstanceData = @import("core/instance_data.zig").InstanceData;

pub const Buffer = @import("types/buffer.zig").Buffer;
pub const ArrayBuffer = @import("types/buffer.zig").ArrayBuffer;
pub const Bytes = @import("types/buffer.zig").Bytes;
pub const TypedArray = @import("types/buffer.zig").TypedArray;
/// A typed array of any element type, borrowed for the call (1.23).
pub const TypedArrayAny = @import("types/buffer.zig").TypedArrayAny;
pub const BigInt = @import("types/bigint.zig").BigInt;
pub const Function = @import("types/js_function.zig").Function;
pub const OwnedBuffer = @import("types/buffer.zig").OwnedBuffer;
pub const Date = @import("types/date.zig").Date;
pub const Record = @import("types/collections.zig").Record;
pub const Map = @import("types/collections.zig").Map;

pub const Promise = @import("async/promise.zig").Promise;
pub const Deferred = @import("async/promise.zig").Deferred;

pub const Async = @import("async/work.zig").Async;
pub const AbortSignal = @import("async/work.zig").AbortSignal;
pub const CancelToken = @import("async/work.zig").CancelToken;
pub const Iterator = @import("types/iterator.zig").Iterator;
pub const AsyncIterator = @import("async/async_iterator.zig").AsyncIterator;
pub const Sink = @import("async/stream.zig").Sink;
pub const Duplex = @import("async/stream.zig").Duplex;
pub const DuplexMode = @import("async/stream.zig").DuplexMode;
/// Reads a JS `ReadableStream` from Zig, a chunk at a time (1.9).
pub const ReadableStreamReader = @import("async/stream_reader.zig").ReadableStreamReader;
pub const ReadError = @import("async/stream_reader.zig").ReadError;
/// A Zig iterator handed to JS as a `ReadableStream`, pulled by it (1.11).
pub const ReadableStream = @import("async/readable_stream.zig").ReadableStream;
pub const Poll = @import("async/waker.zig").Poll;
pub const Waker = @import("async/waker.zig").Waker;
/// A one-shot event with a value: set from any thread, awaited by a step
/// that takes a `Waker`, a task (`task()`) or a blocked thread (1.15).
pub const Latch = @import("async/latch.zig").Latch;
/// A bounded queue from any number of senders to one receiver, which an
/// `AsyncIterator` or a step reads without a thread (1.15).
pub const Channel = @import("async/channel.zig").Channel;
pub const Symbol = @import("types/symbol.zig").Symbol;
pub const WeakRef = @import("types/weak_ref.zig").WeakRef;
pub const ExternalString = @import("types/external_string.zig").ExternalString;
pub const Typed = @import("types/typed.zig").Typed;
pub const ThreadsafeFunction = @import("async/threadsafe_function.zig").ThreadsafeFunction;
/// A native value handed to JS as an opaque, type-tagged handle (1.8).
pub const External = @import("types/external.zig").External;
/// A JS value held so it can cross threads, e.g. a thrown exception (1.8).
pub const Captured = @import("types/captured.zig").Captured;
/// What a JS call did: returned a `T` or threw (1.8).
pub const Outcome = @import("types/captured.zig").Outcome;
/// A JS error described in Zig - message, `code`, class - and a result
/// that is a value or such an error, e.g. for a `napi.Async` work function
/// to reject with napi-rs's `Error::new(status, message)` (1.23).
pub const JsError = @import("types/result.zig").JsError;
pub const Result = @import("types/result.zig").Result;
pub const Class = @import("binding/class.zig").Class;
pub const Reference = @import("binding/class.zig").Reference;

pub const module = @import("binding/module.zig").module;

/// A JS function created at run time from a Zig function, converted like
/// an export: `try napi.createFunction(env, "name", func)`. (1.8)
pub const createFunction = @import("binding/function.zig").create;

/// A property defined at run time: a method, accessor or value, whose
/// functions may be bound to data (closures). (1.10)
pub const Property = @import("binding/property.zig").Property;
/// A class defined at run time from a constructor and `napi.Property`
/// members (1.10).
pub const defineClass = @import("binding/property.zig").defineClass;
/// Defines `napi.Property` members on an object (1.10).
pub const defineProperties = @import("binding/property.zig").defineProperties;
/// Moves a value into memory owned by the env, for run-time properties to
/// be bound to; released at env teardown (1.10).
pub const bind = @import("binding/property.zig").bind;

pub const convert = @import("convert/convert.zig");
pub const fromJs = convert.fromJs;
pub const toJs = convert.toJs;
pub const jsName = @import("core/naming.zig").jsName;

/// `.d.ts` generation (comptime); used by the build step.
pub const typegen = @import("typegen/typegen.zig");

/// Starts a thread nobody will join. Use it instead of
/// `std.Thread.spawn(...).detach()` so the same code also works on threaded
/// WebAssembly, where detaching is not safe (see `async/thread.zig`).
pub const spawnDetached = @import("async/thread.zig").spawnDetached;

/// Runs a short fire-and-forget job on the `Async` thread pool instead of a
/// thread of its own (see `async/thread.zig`). (1.3)
pub const spawnOnPool = @import("async/thread.zig").spawnOnPool;

/// Spawn options for threads you `join` yourself: threaded WebAssembly
/// needs an allocator for the thread's stack, native targets ignore it.
pub const thread_config: std.Thread.SpawnConfig = .{ .allocator = config.allocator };

/// The allocator napi-zig uses internally. See `config.allocator`.
pub const allocator = config.allocator;

test "c.zig only declares symbols that Node.js exports" {
    // Every extern must exist in the upstream module definition file;
    // a typo here would otherwise only show up as a load-time failure.
    const def: []const u8 = @embedFile("node_def");
    var exported: std.StringHashMapUnmanaged(void) = .empty;
    defer exported.deinit(std.testing.allocator);
    var lines = std.mem.tokenizeAny(u8, def, "\r\n");
    while (lines.next()) |line| try exported.put(std.testing.allocator, std.mem.trim(u8, line, " \t"), {});

    var checked: usize = 0;
    inline for (@typeInfo(c.sig).@"struct".decl_names) |name| {
        if (!exported.contains(name)) {
            std.debug.print("src/sys/sys.zig declares '{s}', which node does not export\n", .{name});
            return error.UnknownSymbol;
        }
        // Every signature has its generated wrapper.
        try std.testing.expect(@hasDecl(c, name));
        checked += 1;
    }
    try std.testing.expect(checked > 100);
}

test {
    _ = @import("core/env.zig");
    _ = @import("core/naming.zig");
    _ = @import("typegen/typegen.zig");
    _ = @import("async/threadsafe_function.zig");
    _ = @import("async/waker.zig");
    _ = @import("async/channel.zig");
    _ = @import("binding/function.zig");
    _ = @import("convert/utf8.zig");
}
