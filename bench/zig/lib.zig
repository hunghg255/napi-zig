//! Benchmark workloads, napi-zig version. The same functions exist in
//! `../c/addon.c` (hand-written Node-API), `../rs` (napi-rs) and `../run.mjs`
//! (plain JavaScript).

const std = @import("std");
const napi = @import("napi");

pub fn add(a: i32, b: i32) i32 {
    return a +% b;
}

pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

pub fn sumArray(values: []const f64) f64 {
    var total: f64 = 0;
    for (values) |v| total += v;
    return total;
}

/// `[0, 0.5, 1, ...]`, `count` numbers: an array converted to JS.
pub fn makeArray(alloc: std.mem.Allocator, count: u32) ![]f64 {
    const values = try alloc.alloc(f64, count);
    for (values, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) * 0.5;
    return values;
}

/// Sums bytes with explicit SIMD. Zig 0.17 does not auto-vectorize the
/// obvious scalar loop (`sumBufferScalar` below), so hot loops over large
/// buffers are written with `@Vector`: each step widens a block of bytes
/// into u32 lanes and adds them to a vector accumulator.
pub fn sumBuffer(buffer: napi.Buffer) u32 {
    const lanes = comptime std.simd.suggestVectorLength(u8) orelse 16;
    const Bytes = @Vector(lanes, u8);
    const Sums = @Vector(lanes, u32);

    const data = buffer.data;
    var sums: Sums = @splat(0);
    var i: usize = 0;
    while (i + lanes <= data.len) : (i += lanes) {
        const block: Bytes = data[i..][0..lanes].*;
        sums +%= @as(Sums, block);
    }
    var total: u32 = @reduce(.Add, sums);
    for (data[i..]) |byte| total +%= byte;
    return total;
}

/// The straightforward loop, for comparison.
pub fn sumBufferScalar(buffer: napi.Buffer) u32 {
    var total: u32 = 0;
    for (buffer.data) |byte| total +%= byte;
    return total;
}

pub const Point = struct { x: f64, y: f64 };

pub fn midpoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
}

pub fn fib(n: u32) u32 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

pub const Counter = struct {
    value: i32,

    pub fn init(start: i32) Counter {
        return .{ .value = start };
    }

    pub fn inc(self: *Counter) i32 {
        self.value +%= 1;
        return self.value;
    }
};

// --- strings -------------------------------------------------------------------

/// Byte length of the UTF-8 form of `text`: a string in, a number out.
pub fn utf8Length(text: []const u8) u32 {
    return @intCast(text.len);
}

/// ASCII upper-casing (multi-byte characters pass through unchanged): a
/// string in, a string of the same length out. Upper-cases the arena copy
/// the binding made, like the Rust version does with its owned `String`.
///
/// The loop is written with `@Vector` for the same reason as `sumBuffer`:
/// rustc and clang vectorize the scalar loop, Zig 0.17 does not.
pub fn upperAscii(text: []u8) []u8 {
    const lanes = comptime std.simd.suggestVectorLength(u8) orelse 16;
    const Bytes = @Vector(lanes, u8);
    var i: usize = 0;
    while (i + lanes <= text.len) : (i += lanes) {
        const block: Bytes = text[i..][0..lanes].*;
        const lower = (block >= @as(Bytes, @splat('a'))) & (block <= @as(Bytes, @splat('z')));
        text[i..][0..lanes].* = @select(u8, lower, block - @as(Bytes, @splat(32)), block);
    }
    for (text[i..]) |*byte| byte.* = std.ascii.toUpper(byte.*);
    return text;
}

// --- typed arrays --------------------------------------------------------------

/// A plain, ordered sum (no reassociation, so no SIMD on any side).
pub fn sumFloat64(values: napi.TypedArray(f64)) f64 {
    var total: f64 = 0;
    for (values.data) |v| total += v;
    return total;
}

// --- class churn ---------------------------------------------------------------

pub const Particle = struct {
    x: f64,
    y: f64,
    z: f64,

    pub fn init(x: f64, y: f64, z: f64) Particle {
        return .{ .x = x, .y = y, .z = z };
    }
};

// --- nested objects ------------------------------------------------------------

pub const Customer = struct { name: []const u8, email: []const u8 };
pub const LineItem = struct { sku: []const u8, qty: u32, price: f64 };
pub const Order = struct {
    id: u32,
    customer: Customer,
    items: []const LineItem,
    tags: []const []const u8,
};
pub const Summary = struct { orders: u32, items: u32, total: f64 };

/// Converts an array of nested objects, then reads every field.
pub fn summarizeOrders(orders: []const Order) Summary {
    var summary: Summary = .{ .orders = @intCast(orders.len), .items = 0, .total = 0 };
    for (orders) |order| {
        for (order.items) |item| {
            summary.items += item.qty;
            summary.total += @as(f64, @floatFromInt(item.qty)) * item.price;
        }
    }
    return summary;
}

/// Builds `count` orders (three items and two tags each) and returns them.
pub fn makeOrders(alloc: std.mem.Allocator, count: u32) ![]Order {
    const orders = try alloc.alloc(Order, count);
    for (orders, 0..) |*order, i| {
        const items = try alloc.alloc(LineItem, 3);
        for (items, 0..) |*item, j| item.* = .{
            .sku = try std.fmt.allocPrint(alloc, "sku-{d}-{d}", .{ i, j }),
            .qty = @intCast(j + 1),
            .price = @as(f64, @floatFromInt(i)) + 0.5,
        };
        const tags = try alloc.alloc([]const u8, 2);
        tags[0] = "new";
        tags[1] = "priority";
        order.* = .{
            .id = @intCast(i),
            .customer = .{
                .name = try std.fmt.allocPrint(alloc, "customer {d}", .{i}),
                .email = try std.fmt.allocPrint(alloc, "c{d}@example.com", .{i}),
            },
            .items = items,
            .tags = tags,
        };
    }
    return orders;
}

// --- async tasks ---------------------------------------------------------------

fn addWork(a: i32, b: i32) i32 {
    return a +% b;
}

/// `add` on the thread pool: the cost of a task round trip.
pub fn addAsync(a: i32, b: i32) napi.Async(i32) {
    return .spawn(addWork, .{ a, b });
}

/// `fib` on the thread pool: CPU-bound tasks in parallel.
pub fn fibAsync(n: u32) napi.Async(u32) {
    return .spawn(fib, .{n});
}

// --- thread-safe functions -----------------------------------------------------

const Callback = napi.ThreadsafeFunction(fn (u32) void);

fn callLoop(count: u32, callback: Callback) void {
    defer callback.release();
    for (0..count) |i| callback.callBlocking(.{@as(u32, @intCast(i))}) catch return;
}

/// Calls `callback(0)` ... `callback(count - 1)` from a new native thread.
pub fn callFromThread(count: u32, callback: Callback) !void {
    errdefer callback.release();
    try napi.spawnDetached(callLoop, .{ count, callback });
}

// --- async iterators -----------------------------------------------------------

const Range = struct {
    next_value: u32 = 0,
    limit: u32,

    pub fn next(self: *Range) ?u32 {
        if (self.next_value == self.limit) return null;
        defer self.next_value += 1;
        return self.next_value;
    }
};

/// `for await (const n of range(limit))`: each step runs off the JS thread.
pub fn range(limit: u32) napi.AsyncIterator(Range) {
    return .{ .state = .{ .limit = limit } };
}

/// `range` as a `ReadableStream` (bench/fairness.mjs).
pub fn rangeStream(limit: u32) napi.ReadableStream(Range) {
    return .{ .state = .{ .limit = limit } };
}

// --- streams ---------------------------------------------------------------------

/// Adds up the numbers written to it.
const Tally = struct {
    total: u64 = 0,

    pub fn write(self: *Tally, n: u32) void {
        self.total += n;
    }
};

/// A `WritableStream<number>`: each `write` runs on the pool.
pub fn tally() napi.Sink(Tally) {
    return .{ .state = .{} };
}

/// A transform: each number written comes out doubled.
const Doubler = struct {
    held: ?u32 = null,

    pub fn write(self: *Doubler, n: u32) void {
        self.held = n;
    }

    pub fn next(self: *Doubler) ?u32 {
        const n = self.held orelse return null;
        self.held = null;
        return n *% 2;
    }
};

/// `{ readable, writable }` doubling numbers: each step runs on the pool.
pub fn doubler() napi.Duplex(Doubler) {
    return .{ .state = .{} };
}

const io = std.Io.Threaded.global_single_threaded.io();

/// A concurrent duplex: numbers written come out of the readable side, in
/// order, through a queue of up to 16 (writes and reads run at the same
/// time, on two pool threads).
const Echo = struct {
    pub const napi_duplex = .concurrent;

    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: [16]u32 = undefined,
    head: u32 = 0,
    len: u32 = 0,
    closed: bool = false,
    aborted: bool = false,

    pub fn write(self: *Echo, n: u32) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.len == self.queue.len and !self.aborted) self.changed.waitUncancelable(io, &self.mutex);
        if (self.aborted) return error.Aborted;
        self.queue[(self.head + self.len) % self.queue.len] = n;
        self.len += 1;
        self.changed.broadcast(io);
    }

    pub fn next(self: *Echo) !?u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.len == 0 and !self.closed and !self.aborted) self.changed.waitUncancelable(io, &self.mutex);
        if (self.aborted) return error.Aborted;
        if (self.len == 0) return null;
        const n = self.queue[self.head];
        self.head = (self.head + 1) % @as(u32, self.queue.len);
        self.len -= 1;
        self.changed.broadcast(io);
        return n;
    }

    pub fn close(self: *Echo) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.changed.broadcast(io);
    }

    pub fn abort(self: *Echo) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.aborted = true;
        self.changed.broadcast(io);
    }
};

/// `{ readable, writable }` over an `Echo` queue.
pub fn echo() napi.Duplex(Echo) {
    return .{ .state = .{} };
}

// --- iterators and generator classes --------------------------------------------

const Count = struct {
    at: u32 = 0,
    limit: u32,

    pub fn next(self: *Count) ?u32 {
        if (self.at == self.limit) return null;
        defer self.at += 1;
        return self.at;
    }
};

/// `for (const n of countTo(limit))`: a `napi.Iterator`, each step a call.
pub fn countTo(limit: u32) napi.Iterator(Count) {
    return .{ .state = .{ .limit = limit } };
}

/// The same as a generator class: `for (const n of new CountGen(limit))`.
pub const CountGen = struct {
    count: Count,

    pub const napi_iterator = .sync;

    pub fn init(limit: u32) CountGen {
        return .{ .count = .{ .limit = limit } };
    }

    pub fn next(self: *CountGen) ?u32 {
        return self.count.next();
    }
};

/// `range` as a generator class: `for await (const n of new RangeGen(limit))`.
pub const RangeGen = struct {
    range: Range,

    pub const napi_iterator = .async;

    pub fn init(limit: u32) RangeGen {
        return .{ .range = .{ .limit = limit } };
    }

    pub fn next(self: *RangeGen) ?u32 {
        return self.range.next();
    }
};

comptime {
    napi.module(@This());
}
