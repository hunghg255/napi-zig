//! Functions, strings, optionals, structs, enums, unions, errors, callbacks,
//! dates, dictionaries and iterators: the everyday surface of napi-zig.

const std = @import("std");
const napi = @import("napi");

// --- constants -----------------------------------------------------------------

pub const VERSION = "0.1.0";
pub const MAX_ITEMS: u32 = 1024;

// --- plain functions -----------------------------------------------------------

/// Adds two 32-bit integers.
pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

pub fn average(values: []const f64) f64 {
    if (values.len == 0) return 0;
    var total: f64 = 0;
    for (values) |v| total += v;
    return total / @as(f64, @floatFromInt(values.len));
}

pub fn negate(value: bool) bool {
    return !value;
}

/// 64-bit integers are JS numbers as long as they are safe integers.
pub fn addU64(a: u64, b: u64) u64 {
    return a + b;
}

pub fn halveI64(value: i64) i64 {
    return @divTrunc(value, 2);
}

/// The nearest `f32`; a finite number beyond its range is a `RangeError`.
pub fn toF32(value: f32) f32 {
    return value;
}

pub fn factorial(n: u32) u128 {
    var result: u128 = 1;
    var i: u128 = 2;
    while (i <= n) : (i += 1) result *= i;
    return result;
}

/// 128-bit integers are bigints; wider ones are a `RangeError`.
pub fn negateI128(value: i128) !i128 {
    return std.math.negate(value);
}

pub fn halveU128(value: u128) u128 {
    return value / 2;
}

pub fn bigTimesTwo(value: napi.BigInt(i64)) napi.BigInt(i64) {
    return .{ .value = value.value * 2 };
}

// --- strings and allocation ----------------------------------------------------

/// Builds a greeting. The allocator is a per-call arena: the result is
/// copied into a JS string and the memory is released automatically.
pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0) return error.EmptyName;
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

/// A 0-terminated string, for C APIs: a string with a NUL inside is
/// refused, since C would read it only up to there.
pub fn cLength(text: [:0]const u8) usize {
    return std.mem.len(text.ptr);
}

pub fn byteLength(text: []const u8) usize {
    return text.len;
}

pub fn splitWords(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| try words.append(alloc, word);
    return words.items;
}

// --- optionals -----------------------------------------------------------------

pub fn orDefault(value: ?i32, fallback: ?i32) i32 {
    return value orelse fallback orelse -1;
}

pub fn findIndex(haystack: []const i32, needle: i32) ?u32 {
    for (haystack, 0..) |item, i| {
        if (item == needle) return @intCast(i);
    }
    return null;
}

// --- structs, enums, unions, tuples --------------------------------------------

pub const Color = enum { red, green, blue };

/// A non-exhaustive enum: named values cross as strings, unnamed ones
/// (`_`) as their number.
pub const Level = enum(u8) { low, high, _ };

pub fn levelOf(n: u8) Level {
    return @fromBackingInt(n);
}

pub fn levelNumber(level: Level) u8 {
    return @backingInt(level);
}

/// Resize filters: a numeric enum (1.23), exported as napi-rs exports a
/// `#[napi] enum` - an object of numbers, `export declare enum` in the
/// `.d.ts` - and refused with `InvalidArg` for a number it does not name.
pub const Filter = enum(u32) {
    /// The fastest.
    Nearest = 0,
    Triangle = 1,
    Lanczos3 = 4,

    pub const napi_enum = .numeric;
};

pub fn filterName(filter: Filter) []const u8 {
    return @tagName(filter);
}

/// The next sharper filter (`Lanczos3` without one).
pub fn sharperFilter(filter: ?Filter) Filter {
    return switch (filter orelse return .Lanczos3) {
        .Nearest => .Triangle,
        .Triangle, .Lanczos3 => .Lanczos3,
    };
}

pub const ResizeOptions = struct {
    width: u32,
    filter: ?Filter = null,
};

pub fn resizeFilter(options: ResizeOptions) Filter {
    return options.filter orelse .Nearest;
}

/// A non-exhaustive numeric enum takes any integer of its tag type.
pub const Status = enum(i16) {
    ok = 0,
    not_found = -2,
    _,

    pub const napi_enum = .numeric;
};

pub fn statusCode(status: Status) i16 {
    return @backingInt(status);
}

/// Exported as `__napiBindingTarget`: leading underscores survive the
/// camelCase mapping (1.23; `_NapiBindingTarget` before).
pub fn __napi_binding_target() []const u8 {
    return "native";
}

/// A point in the plane. Plain structs cross the boundary as objects.
pub const Point = struct {
    x: f64,
    y: f64,
    /// Optional label; may be omitted.
    label: ?[]const u8 = null,
};

pub const Rect = struct {
    top_left: Point,
    bottom_right: Point,
    fill_color: Color = .red,
};

pub const Shape = union(enum) {
    circle: f64,
    square: f64,
    empty,
};

pub fn midpoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2, .label = a.label orelse b.label };
}

pub fn rectArea(rect: Rect) f64 {
    return @abs(rect.bottom_right.x - rect.top_left.x) * @abs(rect.bottom_right.y - rect.top_left.y);
}

pub fn describeRect(rect: Rect) Rect {
    return rect;
}

pub fn nextColor(color: Color) Color {
    return switch (color) {
        .red => .green,
        .green => .blue,
        .blue => .red,
    };
}

pub fn shapeArea(shape: Shape) f64 {
    return switch (shape) {
        .circle => |r| std.math.pi * r * r,
        .square => |side| side * side,
        .empty => 0,
    };
}

pub fn unitSquare() Shape {
    return .{ .square = 1 };
}

/// Nested input (1.13): a conversion error names the path to the value
/// that failed, e.g. `lines[1].at.x: expected number, got string`.
pub const Drawing = struct {
    lines: []const Line = &.{},
    shapes: []const Shape = &.{},
    events: []const Event = &.{},
    layers: napi.Record([]const Point) = .{ .entries = &.{} },
    weights: napi.Map([]const u8, [2]f64) = .{ .entries = &.{} },
    span: struct { u32, Point } = .{ 0, .{ .x = 0, .y = 0 } },
};

pub const Line = struct { at: Point, to: Point };

/// How many values a drawing holds.
pub fn drawingSize(drawing: Drawing) u32 {
    return @intCast(drawing.lines.len + drawing.shapes.len + drawing.events.len + drawing.layers.entries.len + drawing.weights.entries.len);
}

/// An input event: `napi_union` keys it by `kind` and puts each payload's
/// fields next to it (`{ kind: 'click', x: 1, y: 2 }`).
pub const Event = union(enum) {
    pub const napi_union = .{ .tag = "kind", .flatten = true };

    click: struct { x: i32, y: i32, button: ?[]const u8 = null },
    key: Key,
    close,
};

pub const Key = struct {
    code: []const u8,
    repeat: bool = false,
};

/// Returns the event it is given, converted to Zig and back.
pub fn echoEvent(event: Event) Event {
    return event;
}

pub fn describeEvent(alloc: std.mem.Allocator, event: Event) ![]const u8 {
    return switch (event) {
        .click => |c| std.fmt.allocPrint(alloc, "click {d},{d} {s}", .{ c.x, c.y, c.button orelse "-" }),
        .key => |k| std.fmt.allocPrint(alloc, "key {s}{s}", .{ k.code, if (k.repeat) " (repeat)" else "" }),
        .close => "close",
    };
}

/// A union with another tag name, payload under `value`.
pub const Command = union(enum) {
    pub const napi_union = .{ .tag = "op" };

    say: []const u8,
    stop,
};

pub fn shout(alloc: std.mem.Allocator, command: Command) !Command {
    return switch (command) {
        .say => |text| .{ .say = try std.ascii.allocUpperString(alloc, text) },
        .stop => .stop,
    };
}

/// A plain object whose properties `napi_members` renames and defines
/// with other attributes.
pub const Account = struct {
    pub const napi_members = .{
        .id = .{ .writable = false, .configurable = false },
        .display_name = .{ .name = "name" },
        .pin_hash = .{ .enumerable = false },
    };

    id: u32,
    display_name: []const u8,
    pin_hash: u32 = 0,
};

pub fn openAccount(id: u32, name: []const u8) Account {
    return .{ .id = id, .display_name = name, .pin_hash = id *% 2654435761 };
}

pub fn accountLabel(alloc: std.mem.Allocator, account: Account) ![]const u8 {
    return std.fmt.allocPrint(alloc, "#{d} {s} ({d})", .{ account.id, account.display_name, account.pin_hash });
}

pub fn minMax(values: []const i32) struct { i32, i32 } {
    var min: i32 = std.math.maxInt(i32);
    var max: i32 = std.math.minInt(i32);
    for (values) |v| {
        min = @min(min, v);
        max = @max(max, v);
    }
    return .{ min, max };
}

pub fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// A tuple in and out: its length is checked like a `[N]T`'s.
pub fn swapPair(pair: struct { i32, []const u8 }) struct { []const u8, i32 } {
    return .{ pair[1], pair[0] };
}

// --- dates, records, maps ------------------------------------------------------

pub fn addDays(date: napi.Date, days: f64) napi.Date {
    return .{ .ms = date.ms + days * 24 * 60 * 60 * 1000 };
}

pub fn unixSeconds(date: napi.Date) i64 {
    return date.seconds();
}

pub fn sumRecord(scores: napi.Record(f64)) f64 {
    var total: f64 = 0;
    for (scores.entries) |entry| total += entry.value;
    return total;
}

pub fn wordLengths(alloc: std.mem.Allocator, words: []const []const u8) !napi.Record(u32) {
    const entries = try alloc.alloc(napi.Record(u32).Entry, words.len);
    for (entries, words) |*entry, word| entry.* = .{ .key = word, .value = @intCast(word.len) };
    return .{ .entries = entries };
}

pub fn invertMap(alloc: std.mem.Allocator, map: napi.Map([]const u8, i32)) !napi.Map(i32, []const u8) {
    const Inverted = napi.Map(i32, []const u8);
    const entries = try alloc.alloc(Inverted.Entry, map.entries.len);
    for (entries, map.entries) |*out, in| out.* = .{ .key = in.value, .value = in.key };
    return .{ .entries = entries };
}

// --- errors --------------------------------------------------------------------

pub fn divide(a: f64, b: f64) !f64 {
    if (b == 0) return error.DivisionByZero;
    return a / b;
}

pub fn checkedSqrt(env: napi.Env, value: f64) !f64 {
    if (value < 0) return env.throw(.range_error, "cannot take the square root of {d}", .{value});
    return @sqrt(value);
}

// --- raw values, callbacks -----------------------------------------------------

pub fn typeName(value: napi.Value) ![]const u8 {
    return @tagName(try value.typeOf());
}

pub fn makeObject(env: napi.Env, key: [:0]const u8, value: napi.Value) !napi.Value {
    const object: napi.Value = .{ .env = env, .raw = try env.createObject() };
    try object.set(key, value);
    try object.set("answer", @as(i32, 42));
    return object;
}

// --- custom TypeScript types ----------------------------------------------------

/// What `describeValue` accepts: a raw value with a narrower TS type.
pub const Describable = napi.Typed(napi.Value, "string | number | boolean | null");

/// Typed raw values: unconverted in Zig, a precise type in TypeScript.
pub fn describeValue(alloc: std.mem.Allocator, value: Describable) ![]const u8 {
    const v = value.value;
    return switch (try v.typeOf()) {
        .string => std.fmt.allocPrint(alloc, "string {s}", .{try v.as([]const u8, alloc)}),
        .number => std.fmt.allocPrint(alloc, "number {d}", .{try v.as(f64, alloc)}),
        .boolean => if (try v.as(bool, alloc)) "true" else "false",
        else => "null",
    };
}

/// Builds `{ [key]: value }`; the result type names the shape for TS.
pub fn singleton(env: napi.Env, key: [:0]const u8, value: f64) !napi.Typed(napi.Value, "Record<string, number>") {
    const object: napi.Value = .{ .env = env, .raw = try env.createObject() };
    try object.set(key, value);
    return .{ .value = object };
}

/// Any convertible type can be re-spelled: a checked string that TS sees
/// as a template literal type.
pub fn hexColor(alloc: std.mem.Allocator, r: u8, g: u8, b: u8) !napi.Typed([]const u8, "`#${string}`") {
    return .{ .value = try std.fmt.allocPrint(alloc, "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b }) };
}

/// Names of other exported declarations work too.
pub fn colorOf(name: napi.Typed([]const u8, "Color | 'transparent'")) !?Color {
    if (std.mem.eql(u8, name.value, "transparent")) return null;
    return std.meta.stringToEnum(Color, name.value) orelse error.UnknownColor;
}

pub fn mapInts(alloc: std.mem.Allocator, items: []const i32, f: napi.Function(fn (i32, u32) i32)) ![]i32 {
    const out = try alloc.alloc(i32, items.len);
    for (items, 0..) |item, i| out[i] = try f.call(.{ item, @intCast(i) });
    return out;
}

/// A JS function made at run time from a Zig function (`sum`), converted
/// like an export: `makeAdder()(2, 3) === 5`.
pub fn makeAdder(env: napi.Env) !napi.Typed(napi.Value, "(a: number, b: number) => number") {
    return .{ .value = try napi.createFunction(env, "sum", sum) };
}

pub fn callWithGreeting(alloc: std.mem.Allocator, f: napi.Function(fn ([]const u8) []const u8)) ![]const u8 {
    return f.callAlloc(alloc, .{"hello from zig"});
}

/// `f(value)`, or `value` itself without a function: an optional function
/// type is parenthesized in the `.d.ts` (`((arg0: number) => number) |
/// null`), or `null` would be read as part of its result.
pub fn applyOr(value: i32, f: ?napi.Function(fn (i32) i32)) !i32 {
    const func = f orelse return value;
    return func.call(.{value});
}

/// Applies each function in turn, skipping the nulls.
pub fn applyAll(value: i32, fs: []const ?napi.Function(fn (i32) i32)) !i32 {
    var result = value;
    for (fs) |f| if (f) |func| {
        result = try func.call(.{result});
    };
    return result;
}

/// `array.length` through `napi.Value` (any other value fails the
/// Node-API call, which reports its own message).
pub fn arrayLength(value: napi.Value) !u32 {
    return value.len();
}

/// A callback returning a type that allocates (`napi.Record`) goes through
/// `callAlloc`; `call` would not compile.
pub fn sumScores(alloc: std.mem.Allocator, f: napi.Function(fn () napi.Record(i32))) !i64 {
    const scores = try f.callAlloc(alloc, .{});
    var total: i64 = 0;
    for (scores.entries) |entry| total += entry.value;
    return total;
}

/// A callback returning a type that never allocates (`napi.BigInt`) can use
/// `call`.
pub fn bigFromCallback(f: napi.Function(fn () napi.BigInt(u64))) !napi.BigInt(u64) {
    return f.call(.{});
}

// --- iterators -----------------------------------------------------------------

const FibIterator = struct {
    a: u64 = 0,
    b: u64 = 1,
    left: u32,

    pub fn next(self: *FibIterator) ?u64 {
        if (self.left == 0) return null;
        self.left -= 1;
        const value = self.a;
        self.a = self.b;
        self.b += value;
        return value;
    }
};

/// A lazy JS iterable backed by a Zig iterator.
pub fn fibonacci(count: u32) napi.Iterator(FibIterator) {
    return .{ .state = .{ .left = count } };
}

var live_word_iterators = std.atomic.Value(i32).init(0);

const WordIterator = struct {
    text: []u8,
    tokens: std.mem.TokenIterator(u8, .scalar),

    pub fn next(self: *WordIterator, alloc: std.mem.Allocator) !?[]const u8 {
        const word = self.tokens.next() orelse return null;
        if (std.mem.eql(u8, word, "boom")) return error.Boom;
        return try std.ascii.allocUpperString(alloc, word);
    }

    pub fn deinit(self: *WordIterator) void {
        napi.allocator.free(self.text);
        _ = live_word_iterators.fetchSub(1, .monotonic);
    }
};

pub fn upperWords(text: []const u8) !napi.Iterator(WordIterator) {
    const copy = try napi.allocator.dupe(u8, text);
    _ = live_word_iterators.fetchAdd(1, .monotonic);
    return .{ .state = .{ .text = copy, .tokens = std.mem.tokenizeScalar(u8, copy, ' ') } };
}

pub fn liveWordIterators() i32 {
    return live_word_iterators.load(.monotonic);
}

// --- symbols -------------------------------------------------------------------

/// A fresh, unique symbol.
pub fn makeSymbol(env: napi.Env, description: ?[]const u8) !napi.Symbol {
    return napi.Symbol.create(env, description);
}

/// `Symbol.for(key)`: the same symbol for the same key, everywhere.
pub fn registeredSymbol(env: napi.Env, key: []const u8) !napi.Symbol {
    return napi.Symbol.forKey(env, key);
}

pub fn symbolDescription(alloc: std.mem.Allocator, symbol: napi.Symbol) !?[]const u8 {
    return symbol.description(alloc);
}

/// Reads and writes a property whose key is a symbol.
pub fn bumpSymbolCounter(object: napi.Value, key: napi.Symbol) !i32 {
    const current: i32 = if (try object.hasProperty(key)) try (try object.getProperty(key)).as(i32, undefined) else 0;
    try object.setProperty(key, current + 1);
    return current + 1;
}

/// Uses a well-known symbol: is the value iterable?
pub fn isIterable(env: napi.Env, value: napi.Value) !bool {
    const t = try value.typeOf();
    if (t != .object and t != .string and t != .function) return false;
    const key = try napi.Symbol.wellKnown(env, .iterator);
    return try (try value.getProperty(key)).typeOf() == .function;
}

// --- weak references -----------------------------------------------------------

var observed: ?napi.WeakRef = null;

/// Remembers `target` without keeping it alive.
pub fn observe(env: napi.Env, target: napi.WeakRef) void {
    if (observed) |previous| previous.deinit(env);
    observed = target;
}

/// The observed object's `name`, or null once it has been collected.
pub fn observedName(env: napi.Env, alloc: std.mem.Allocator) !?[]const u8 {
    const weak = observed orelse return null;
    const target = try weak.deref(env) orelse return null;
    return try (try target.get("name")).as([]const u8, alloc);
}

// --- external strings ----------------------------------------------------------

/// Counts the bytes handed to JS as external strings that are still alive.
var external_bytes = std.atomic.Value(isize).init(0);

const counting_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = countingAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = countingFree,
} };

fn countingAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const ptr = napi.allocator.rawAlloc(len, alignment, ra) orelse return null;
    _ = external_bytes.fetchAdd(@intCast(len), .monotonic);
    return ptr;
}

fn countingFree(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
    _ = external_bytes.fetchSub(@intCast(memory.len), .monotonic);
    napi.allocator.rawFree(memory, alignment, ra);
}

/// A Latin-1 string of `length` copies of `byte`, handed to JS without a
/// copy where the host supports it.
pub fn latin1String(length: u32, byte: u8) !napi.ExternalString(u8) {
    const data = try counting_allocator.alloc(u8, length);
    @memset(data, byte);
    return .{ .data = data, .allocator = counting_allocator };
}

/// The same for UTF-16 code units.
pub fn utf16String(alloc: std.mem.Allocator, text: []const u8, times: u32) !napi.ExternalString(u16) {
    const unit = try std.unicode.utf8ToUtf16LeAlloc(alloc, text);
    const data = try counting_allocator.alloc(u16, unit.len * times);
    for (0..times) |i| @memcpy(data[i * unit.len ..][0..unit.len], unit);
    return .{ .data = data, .allocator = counting_allocator };
}

pub fn externalStringsSupported() bool {
    return napi.ExternalString(u8).supported();
}

pub fn externalBytesAlive() i64 {
    return external_bytes.load(.monotonic);
}

// --- the host --------------------------------------------------------------------

/// How this build reaches Node-API: "import", "delay_load" (import binding
/// on Windows: each function is bound on first use) or "dynamic".
pub fn hostBinding() napi.Typed([]const u8, "'import' | 'delay_load' | 'dynamic'") {
    return .{ .value = @tagName(napi.sys.binding) };
}

/// The module Node-API comes from: "executable", "node_dll", "libnode_dll"
/// or "module_scan" on Windows, "global_scope" elsewhere.
pub fn hostSource() []const u8 {
    return @tagName(napi.sys.hostSource());
}

// --- napi.External (1.8) ----------------------------------------------------------

var live_cursors = std.atomic.Value(i32).init(0);

/// Reads a string one character at a time; JS only holds a handle to it.
const Cursor = struct {
    text: []u8,
    pos: usize = 0,

    pub fn deinit(self: *Cursor) void {
        napi.allocator.free(self.text);
        _ = live_cursors.fetchSub(1, .monotonic);
    }
};

const Tally = struct { count: u32 = 0 };

/// A cursor at the start of `text`.
pub fn cursorOpen(text: []const u8) !napi.External(Cursor) {
    const copy = try napi.allocator.dupe(u8, text);
    errdefer napi.allocator.free(copy);
    const cursor = try napi.External(Cursor).create(.{ .text = copy });
    _ = live_cursors.fetchAdd(1, .monotonic);
    return cursor;
}

/// The next byte as a one-character string, or null at the end.
pub fn cursorNext(cursor: napi.External(Cursor)) ?[]const u8 {
    const c = cursor.ptr;
    if (c.pos == c.text.len) return null;
    c.pos += 1;
    return c.text[c.pos - 1 .. c.pos];
}

pub fn cursorPosition(cursor: ?napi.External(Cursor)) ?usize {
    return if (cursor) |c| c.ptr.pos else null;
}

/// Returns the handle it was given (the same JS value).
pub fn cursorSame(cursor: napi.External(Cursor)) napi.External(Cursor) {
    return cursor;
}

pub fn liveCursors() i32 {
    return live_cursors.load(.monotonic);
}

pub fn tallyNew() napi.External(Tally) {
    return .init(.{});
}

pub fn tallyAdd(tally: napi.External(Tally), n: u32) u32 {
    tally.ptr.count += n;
    return tally.ptr.count;
}

comptime {
    napi.module(@This());
}

// --- namespaces (1.9) ---------------------------------------------------

/// Geometry helpers, exported as a nested object: `geometry.circleArea(1)`.
pub const geometry = struct {
    pub const napi_namespace = true;
    /// Exact JS names for members the camelCase mapping would mangle.
    pub const napi_members = .{ .area_v2 = .{ .name = "area_v2" } };

    pub const UNIT: f64 = 1;

    /// The area of a circle of radius `r`.
    pub fn circle_area(r: f64) f64 {
        return std.math.pi * r * r;
    }

    pub fn area_v2(w: f64, h: f64) f64 {
        return w * h;
    }

    /// A plain object type, declared inside the namespace.
    pub const Pos = struct { x: f64, y: f64 };

    pub fn midpoint(a: Pos, b: Pos) Pos {
        return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
    }

    /// A class in a namespace.
    pub const Ruler = struct {
        length: f64,

        pub fn init(length: f64) Ruler {
            return .{ .length = length };
        }

        pub fn fits(self: *const Ruler, p: Pos) bool {
            return @abs(p.x) <= self.length and @abs(p.y) <= self.length;
        }
    };

    pub const shapes = struct {
        pub const napi_namespace = true;

        /// Uses a class of the enclosing namespace.
        pub fn unit_ruler() Ruler {
            return .{ .length = 1 };
        }
    };
};

/// A namespace that is also a function: `version()` and `version.major`.
pub const version = struct {
    pub const napi_namespace = versionString;

    fn versionString() []const u8 {
        return "2.1.0";
    }

    pub const major: u32 = 2;

    pub fn at_least(m: u32) bool {
        return major >= m;
    }
};

/// Runs once per env after the declarations are exported (1.10): adds an
/// export a declaration cannot name.
pub fn napi_init(env: napi.Env, exports: napi.Value) !void {
    try exports.setProperty(try napi.Symbol.forKey(env, "basic.initialized"), true);
}
