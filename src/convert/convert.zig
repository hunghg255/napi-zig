//! The conversion engine: Zig <-> JS, dispatched at comptime on `@typeInfo`.
//!
//! A type can opt into custom conversion by declaring any of:
//!
//!     pub fn fromNapi(env: Env, raw: c.napi_value, arena: Allocator) Error!@This()
//!     pub fn toNapi(self: @This(), env: Env) Error!c.napi_value
//!     pub const napi_ts = .{ .literal = "TypeScriptType" };
//!     pub const napi_no_arena = true; // fromNapi never uses `arena`
//!
//! Everything else follows the mapping documented in ARCHITECTURE.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("napi-sys");
const naming = @import("../core/naming.zig");
const class = @import("../binding/class.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;

pub const max_safe_integer: comptime_int = (1 << 53) - 1;

pub fn hasHook(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

fn isByteSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

/// How a struct takes part in conversion.
pub const StructKind = enum { hooked, tuple, class, object };

pub fn structKind(comptime T: type) StructKind {
    if (@hasDecl(T, "fromNapi") or @hasDecl(T, "toNapi")) return .hooked;
    if (@typeInfo(T).@"struct".is_tuple) return .tuple;
    if (class.isClass(T)) return .class;
    return .object;
}

/// A field of a plain struct as a property of a JS object: its key and the
/// attributes it is defined with on output. From `napi_members` (1.10):
/// `.name`, `.writable`, `.enumerable`, `.configurable`; the defaults are
/// the camelCase name and an ordinary data property. A class's fields
/// (read by its field-wise constructor) keep the camelCase name: the
/// class's own `napi_members` describes its accessors.
pub const ObjectField = struct {
    js_name: [:0]const u8,
    attributes: c.napi_property_attributes = c.napi_default_jsproperty,

    /// Whether the property needs `napi_define_properties` rather than a
    /// plain assignment.
    pub fn isPlain(f: ObjectField) bool {
        return f.attributes == c.napi_default_jsproperty;
    }

    pub fn isWritable(f: ObjectField) bool {
        return f.attributes & c.napi_writable != 0;
    }
};

const object_member_options = [_][]const u8{ "name", "writable", "enumerable", "configurable" };

pub fn objectField(comptime T: type, comptime name: []const u8) ObjectField {
    comptime {
        var field: ObjectField = .{ .js_name = naming.jsName(name) };
        if (class.isClass(T) or !@hasDecl(T, "napi_members")) return field;
        validateObjectMembers(T);
        if (!@hasField(@TypeOf(T.napi_members), name)) return field;
        const options = @field(T.napi_members, name);
        const O = @TypeOf(options);
        if (@hasField(O, "name")) {
            const js: []const u8 = options.name;
            field.js_name = js ++ "";
        }
        for (.{ .{ "writable", c.napi_writable }, .{ "enumerable", c.napi_enumerable }, .{ "configurable", c.napi_configurable } }) |pair| {
            if (@hasField(O, pair[0])) {
                const on: bool = @field(options, pair[0]);
                if (on) field.attributes |= pair[1] else field.attributes &= ~@as(c.napi_property_attributes, pair[1]);
            }
        }
        return field;
    }
}

/// Whether any field of the plain struct `T` has other attributes than an
/// ordinary data property.
pub fn hasObjectAttributes(comptime T: type) bool {
    comptime {
        for (@typeInfo(T).@"struct".field_names) |name| {
            if (!objectField(T, name).isPlain()) return true;
        }
        return false;
    }
}

/// `napi_members` of a plain struct names fields, with the options that
/// mean something for a data property of a plain object.
fn validateObjectMembers(comptime T: type) void {
    const s = @typeInfo(T).@"struct";
    for (@typeInfo(@TypeOf(T.napi_members)).@"struct".field_names) |name| {
        const known = for (s.field_names, s.field_attrs) |f, attrs| {
            if (std.mem.eql(u8, f, name) and !attrs.@"comptime") break true;
        } else false;
        if (!known) @compileError("napi: " ++ @typeName(T) ++ ".napi_members." ++ name ++ " does not name a field of the plain struct " ++ @typeName(T));
        for (@typeInfo(@TypeOf(@field(T.napi_members, name))).@"struct".field_names) |option| {
            const ok = for (object_member_options) |o| {
                if (std.mem.eql(u8, o, option)) break true;
            } else false;
            if (!ok) @compileError("napi: unknown option ." ++ option ++ " in " ++ @typeName(T) ++ ".napi_members." ++ name ++
                " (a plain object's field takes .name, .writable, .enumerable or .configurable)");
        }
    }
}

/// How a `union(enum)` crosses the boundary, from `pub const napi_union =
/// .{ .tag = "kind", .flatten = true }` (1.10): the name of the property
/// holding the variant name (default `type`), and whether the payload's
/// fields sit next to it (`{ kind: 'move', x: 1 }`) instead of under
/// `value` (`{ type: 'move', value: { x: 1 } }`). A flattened union's
/// payloads are plain structs or `void`.
pub const UnionLayout = struct {
    tag: [:0]const u8 = "type",
    flatten: bool = false,
};

pub fn unionLayout(comptime T: type) UnionLayout {
    comptime {
        var layout: UnionLayout = .{};
        if (!@hasDecl(T, "napi_union")) return layout;
        const options = T.napi_union;
        for (@typeInfo(@TypeOf(options)).@"struct".field_names) |option| {
            if (!std.mem.eql(u8, option, "tag") and !std.mem.eql(u8, option, "flatten")) {
                @compileError("napi: unknown option ." ++ option ++ " in " ++ @typeName(T) ++ ".napi_union (expected .tag or .flatten)");
            }
        }
        if (@hasField(@TypeOf(options), "tag")) {
            const tag: []const u8 = options.tag;
            if (tag.len == 0) @compileError("napi: " ++ @typeName(T) ++ ".napi_union.tag is empty");
            layout.tag = tag ++ "";
        }
        if (@hasField(@TypeOf(options), "flatten")) layout.flatten = options.flatten;
        if (!layout.flatten) return layout;
        const u = @typeInfo(T).@"union";
        for (u.field_names, u.field_types) |variant, F| {
            if (F == void) continue;
            if (@typeInfo(F) != .@"struct" or structKind(F) != .object) {
                @compileError("napi: " ++ @typeName(T) ++ " is flattened (napi_union), so the payload of ." ++ variant ++
                    " must be a plain struct or void, not '" ++ @typeName(F) ++ "'");
            }
            for (@typeInfo(F).@"struct".field_names, @typeInfo(F).@"struct".field_attrs) |name, attrs| {
                if (attrs.@"comptime") continue;
                if (std.mem.eql(u8, objectField(F, name).js_name, layout.tag)) {
                    @compileError("napi: the payload of " ++ @typeName(T) ++ "." ++ variant ++ " has a field '" ++ layout.tag ++
                        "', the tag property of the flattened union (rename one with napi_union.tag or napi_members)");
                }
            }
        }
        return layout;
    }
}

/// Whether `T` is a numeric enum: `pub const napi_enum = .numeric;` in a
/// Zig enum (1.23). It crosses as its number (`@intFromEnum`), an exported
/// one is a JS object of its values (`export declare enum` in the
/// `.d.ts`), and a number that names no value is refused with napi-rs's
/// `InvalidArg` error. `.string` (the default) keeps the string union.
pub fn isNumericEnum(comptime T: type) bool {
    comptime {
        if (@typeInfo(T) != .@"enum" or !@hasDecl(T, "napi_enum")) return false;
        const mode = T.napi_enum;
        if (@typeInfo(@TypeOf(mode)) != .enum_literal or (mode != .numeric and mode != .string)) {
            @compileError("napi: " ++ @typeName(T) ++ ".napi_enum must be .numeric or .string");
        }
        if (mode == .string) return false;
        for (@typeInfo(T).@"enum".field_names, @typeInfo(T).@"enum".field_values) |name, value| {
            if (value > max_safe_integer or value < -max_safe_integer) {
                @compileError("napi: " ++ @typeName(T) ++ "." ++ name ++ " is not a safe integer, so it cannot be a value of a numeric enum (napi_enum = .numeric)");
            }
        }
        return true;
    }
}

/// A number as JS would print it: `3`, `1.5`, `NaN`, `-Infinity`.
fn printJsNumber(buf: []u8, number: f64) []const u8 {
    if (std.math.isNan(number)) return "NaN";
    if (std.math.isInf(number)) return if (number > 0) "Infinity" else "-Infinity";
    if (number == @trunc(number) and @abs(number) < 1e21) {
        return std.fmt.bufPrint(buf, "{d}", .{@as(i128, @intFromFloat(number))}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d}", .{number}) catch "?";
}

/// A numeric enum from a JS number. Not a number: `TypeError` (as any
/// number); a number that is not one of the values (of a non-exhaustive
/// enum: not an integer of its tag type): an `Error` with code `InvalidArg`
/// and napi-rs's message, "value `5` does not match any variant of enum
/// `Color`".
fn numericEnumFromJs(comptime T: type, env: Env, value: c.napi_value) Error!T {
    const e = @typeInfo(T).@"enum";
    var number: f64 = 0;
    if (c.napi_get_value_double(env.raw, value, &number) != .ok) return mismatch(env, value, "number");
    if (e.mode == .nonexhaustive) {
        const Tag = e.tag_type;
        const low: f64 = @floatFromInt(@max(std.math.minInt(Tag), -max_safe_integer));
        const high: f64 = @floatFromInt(@min(std.math.maxInt(Tag), max_safe_integer));
        if (number == @trunc(number) and number >= low and number <= high) {
            return @fromBackingInt(@as(Tag, @intFromFloat(number)));
        }
    } else {
        inline for (e.field_values) |v| {
            if (number == @as(f64, @floatFromInt(v))) return @enumFromInt(v);
        }
    }
    var num_buf: [64]u8 = undefined;
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "value `{s}` does not match any variant of enum `{s}`", .{ printJsNumber(&num_buf, number), comptime shortName(T) }, 0) catch
        "value does not match any variant of enum";
    return env.throwMessage(.@"error", "InvalidArg", msg);
}

/// Whether `T` can cross the JS boundary. Used to decide which struct fields
/// of a class are exposed as properties.
pub fn isSupported(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .comptime_int, .comptime_float, .null => true,
        .optional => |o| isSupported(o.child),
        .array => |a| isSupported(a.child),
        .pointer => |p| switch (p.size) {
            .slice => isSupported(p.child),
            .one => switch (@typeInfo(p.child)) {
                .array => |a| isSupported(a.child),
                else => false,
            },
            else => false,
        },
        .@"enum" => true,
        .@"union" => |u| blk: {
            if (hasHook(T, "fromNapi") or hasHook(T, "toNapi")) break :blk true;
            if (u.tag_type == null) break :blk false;
            for (u.field_types) |F| if (!isSupported(F)) break :blk false;
            break :blk true;
        },
        .@"struct" => |s| switch (structKind(T)) {
            .hooked => true,
            // Class-typed values are supported in signatures, but are not
            // auto-exposed as properties of other classes.
            .class => false,
            .tuple, .object => blk: {
                for (s.field_types) |F| if (!isSupported(F)) break :blk false;
                break :blk true;
            },
        },
        else => false,
    };
}

pub const Direction = enum { input, output };

/// Whether `T` can be converted in the given direction: `.input` is JS ->
/// Zig (parameters), `.output` is Zig -> JS (results). This mirrors the
/// dispatch in `fromJs`/`toJs` so signatures can be validated up front, with
/// an error that names the exported function.
pub fn canConvert(comptime T: type, comptime dir: Direction) bool {
    return problem(T, dir, null) == null;
}

pub const Problem = struct {
    /// The innermost type that cannot be converted.
    culprit: type,
    reason: []const u8,
};

/// Whether `T` is a pub declaration of `Scope` or of a namespace in it
/// (`napi_namespace`, 1.9).
pub fn exportedIn(comptime Scope: type, comptime T: type) bool {
    for (@typeInfo(Scope).@"struct".decl_names) |name| {
        if (@TypeOf(@field(Scope, name)) != type) continue;
        const D = @field(Scope, name);
        if (D == T) return true;
        if (@typeInfo(D) == .@"struct" and @hasDecl(D, "napi_namespace") and exportedIn(D, T)) return true;
    }
    return false;
}

/// Like `canConvert`, but says what is wrong. With `Root`, class types must
/// also be pub declarations of the addon root (otherwise JS would have no
/// constructor for them).
pub fn problem(comptime T: type, comptime dir: Direction, comptime Root: ?type) ?Problem {
    const unsupported: Problem = .{
        .culprit = T,
        .reason = if (dir == .input) "cannot be converted from a JS value" else "cannot be converted to a JS value",
    };
    if (hasHook(T, "napi_async_result")) return if (dir == .output) null else unsupported;
    if (hasHook(T, "fromNapi") or hasHook(T, "toNapi")) {
        return if (hasHook(T, if (dir == .input) "fromNapi" else "toNapi")) null else unsupported;
    }
    switch (@typeInfo(T)) {
        .void, .bool, .float => return null,
        // The unnamed values of a non-exhaustive enum are numbers.
        .@"enum" => |e| return if (e.mode == .exhaustive) null else problem(e.tag_type, dir, Root),
        .int => |i| return if (i.bits <= 128) null else unsupported,
        .comptime_int, .comptime_float, .null, .error_set => return if (dir == .output) null else unsupported,
        .optional => |o| return problem(o.child, dir, Root),
        .array => |a| return problem(a.child, dir, Root),
        .pointer => |p| switch (p.size) {
            .slice => return problem(p.child, dir, Root),
            .one => switch (@typeInfo(p.child)) {
                .array => |a| return if (dir == .output) problem(a.child, dir, Root) else unsupported,
                .@"struct" => return if (class.isClass(p.child)) problem(p.child, dir, Root) else unsupported,
                else => return unsupported,
            },
            else => return unsupported,
        },
        .@"union" => |u| {
            if (u.tag_type == null) return unsupported;
            for (u.field_types) |F| {
                if (F == void) continue;
                if (problem(F, dir, Root)) |p| return p;
            }
            return null;
        },
        .@"struct" => |s| switch (structKind(T)) {
            .hooked => unreachable,
            .class => {
                const R = Root orelse return null;
                if (exportedIn(R, T)) return null;
                return .{
                    .culprit = T,
                    .reason = "is a struct with methods, so it would be a class, but it is not a pub declaration of the addon root file",
                };
            },
            .tuple, .object => {
                for (s.field_types) |F| {
                    if (problem(F, dir, Root)) |p| return p;
                }
                return null;
            },
        },
        else => return unsupported,
    }
}

/// True when a value of type `T` holds no pointers, so it can be stored
/// beyond the call that converted it.
pub fn isPlainData(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => true,
        .optional => |o| isPlainData(o.child),
        .array => |a| isPlainData(a.child),
        .@"struct" => |s| switch (structKind(T)) {
            .hooked, .class => false,
            .tuple, .object => blk: {
                for (s.field_types) |F| if (!isPlainData(F)) break :blk false;
                break :blk true;
            },
        },
        else => false,
    };
}

fn typeName(t: c.napi_valuetype) []const u8 {
    return switch (t) {
        .undefined => "undefined",
        .null => "null",
        .boolean => "boolean",
        .number => "number",
        .string => "string",
        .symbol => "symbol",
        .object => "object",
        .function => "function",
        .external => "external",
        .bigint => "bigint",
        _ => "unknown",
    };
}

/// The slow path of a failed conversion: Node-API has already refused the
/// value, now find out what it was to say so. (Checking the type up front
/// instead would cost an extra call on every successful conversion.)
fn mismatch(env: Env, value: c.napi_value, comptime wanted: []const u8) error{PendingException} {
    @branchHint(.cold);
    const actual = env.typeOf(value) catch return error.PendingException;
    return env.throw(.type_error, "expected " ++ wanted ++ ", got {s}", .{typeName(actual)});
}

/// Where in a value a nested conversion failed (1.13).
pub const PathStep = union(enum) {
    /// An element of an array or tuple: `[1]`.
    index: usize,
    /// A property: `x`, or `["not an identifier"]`.
    field: []const u8,
    /// The value of a `Map` entry, named by its key when that is a string
    /// or a number (`["a"]`, `[1]`), else by its position (`[entry 2]`).
    map_value: struct { key: c.napi_value, entry: usize },
    /// The key of a `Map` entry: `[entry 2].key`.
    map_key: usize,
};

/// The slow path of a nested conversion that failed: the error a
/// conversion threw (a `TypeError` or `RangeError`) gets the path of the
/// failing value prepended to its message, one step per level as the
/// failure unwinds - `items[1].x: expected number, got string` (1.13).
/// Nothing on the way down: a successful conversion pays for no path.
/// Other errors (a JS `Error`, a Zig error) are passed on as they are.
pub fn atPath(env: Env, err: Error, step: PathStep) Error {
    @branchHint(.cold);
    if (err == error.PendingException) addPath(env, step);
    return err;
}

fn addPath(env: Env, step: PathStep) void {
    const exception = env.takeException() orelse return;
    prefixPath(env, exception, step) catch {
        _ = env.takeException();
    };
    _ = c.napi_throw(env.raw, exception);
}

fn prefixPath(env: Env, exception: c.napi_value, step: PathStep) Error!void {
    var is_error = false;
    try env.check(c.napi_is_error(env.raw, exception, &is_error));
    if (!is_error) return;
    var name_value: c.napi_value = null;
    try env.check(c.napi_get_named_property(env.raw, exception, "name", &name_value));
    var name_buf: [16]u8 = undefined;
    var name_len: usize = 0;
    if (c.napi_get_value_string_utf8(env.raw, name_value, &name_buf, name_buf.len, &name_len) != .ok) return;
    const name = name_buf[0..name_len];
    if (!std.mem.eql(u8, name, "TypeError") and !std.mem.eql(u8, name, "RangeError")) return;

    var message_value: c.napi_value = null;
    try env.check(c.napi_get_named_property(env.raw, exception, "message", &message_value));
    var message_buf: [1024]u8 = undefined;
    var message_len: usize = 0;
    if (c.napi_get_value_string_utf8(env.raw, message_value, &message_buf, message_buf.len, &message_len) != .ok) return;
    if (message_len + 1 >= message_buf.len) return; // (possibly cut short: leave it)
    const message = message_buf[0..message_len];

    // Does the message already start with a path (from an inner level)?
    const data = try env.instanceData();
    var continued = false;
    if (data.path_error != null) {
        var last: c.napi_value = null;
        if (c.napi_get_reference_value(env.raw, data.path_error, &last) == .ok and last != null) {
            try env.check(c.napi_strict_equals(env.raw, last, exception, &continued));
        }
    }

    var out_buf: [1280]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    writeStep(env, &out, step) catch return;
    const joiner: []const u8 = if (!continued) ": " else if (message.len > 0 and message[0] == '[') "" else ".";
    out.writeAll(joiner) catch return;
    out.writeAll(message) catch return;
    var updated: c.napi_value = null;
    try env.check(c.napi_create_string_utf8(env.raw, out.buffered().ptr, out.buffered().len, &updated));
    try env.check(c.napi_set_named_property(env.raw, exception, "message", updated));

    if (!continued) {
        var ref: c.napi_ref = null;
        try env.check(c.napi_create_reference(env.raw, exception, 0, &ref));
        if (data.path_error != null) _ = c.napi_delete_reference(env.raw, data.path_error);
        data.path_error = ref;
    }
}

fn writeStep(env: Env, out: *std.Io.Writer, step: PathStep) !void {
    switch (step) {
        .index => |i| try out.print("[{d}]", .{i}),
        .field => |key| try writeKey(out, key),
        .map_key => |entry| try out.print("[entry {d}].key", .{entry}),
        .map_value => |entry| {
            const t = env.typeOf(entry.key) catch return out.print("[entry {d}]", .{entry.entry});
            var key_buf: [256]u8 = undefined;
            var key_len: usize = 0;
            if (t == .number) {
                var number: f64 = 0;
                if (c.napi_get_value_double(env.raw, entry.key, &number) == .ok) return out.print("[{d}]", .{number});
            } else if (t == .string and c.napi_get_value_string_utf8(env.raw, entry.key, &key_buf, key_buf.len, &key_len) == .ok and key_len + 1 < key_buf.len) {
                return writeQuoted(out, key_buf[0..key_len]);
            }
            try out.print("[entry {d}]", .{entry.entry});
        },
    }
}

/// A property name as it would be written after a `.`, or in brackets.
fn writeKey(out: *std.Io.Writer, key: []const u8) !void {
    const identifier = key.len > 0 and !std.ascii.isDigit(key[0]) and for (key) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') break false;
    } else true;
    if (identifier) return out.writeAll(key);
    return writeQuoted(out, key);
}

fn writeQuoted(out: *std.Io.Writer, key: []const u8) !void {
    try out.writeAll("[\"");
    for (key) |ch| switch (ch) {
        '"', '\\' => try out.print("\\{c}", .{ch}),
        '\n' => try out.writeAll("\\n"),
        else => try out.writeByte(ch),
    };
    try out.writeAll("\"]");
}

fn expect(env: Env, value: c.napi_value, comptime wanted: c.napi_valuetype) Error!void {
    const actual = try env.typeOf(value);
    if (actual != wanted) {
        return env.throw(.type_error, "expected " ++ comptime typeName(wanted) ++ ", got {s}", .{typeName(actual)});
    }
}

// ---------------------------------------------------------------------------
// JS -> Zig
// ---------------------------------------------------------------------------

/// Converts a JS value to `T`. Anything that needs memory (strings, slices)
/// is allocated from `arena` and is not freed individually.
pub fn fromJs(comptime T: type, env: Env, value: c.napi_value, arena: Allocator) Error!T {
    if (comptime hasHook(T, "fromNapi")) return T.fromNapi(env, value, arena);

    switch (@typeInfo(T)) {
        .void => return {},
        .bool => {
            var result = false;
            if (c.napi_get_value_bool(env.raw, value, &result) != .ok) return mismatch(env, value, "boolean");
            return result;
        },
        .int => return intFromJs(T, env, value),
        .float => {
            var result: f64 = 0;
            if (c.napi_get_value_double(env.raw, value, &result) != .ok) return mismatch(env, value, "number");
            const narrowed: T = @floatCast(result);
            // A finite number too large for a narrower float would become
            // an infinity; NaN and the infinities themselves pass (#20).
            if (comptime @typeInfo(T).float.bits < 64) {
                if (std.math.isInf(narrowed) and std.math.isFinite(result)) {
                    return env.throw(.range_error, "{e} does not fit in " ++ @typeName(T), .{result});
                }
            }
            return narrowed;
        },
        .optional => |o| {
            const t = try env.typeOf(value);
            if (t == .undefined or t == .null) return null;
            return try fromJs(o.child, env, value, arena);
        },
        .pointer => |p| {
            if (p.size == .one) {
                if (@typeInfo(p.child) == .@"struct" and comptime class.isClass(p.child)) {
                    return class.Class(p.child).unwrap(env, value);
                }
                @compileError("napi: cannot convert a JS value to '" ++ @typeName(T) ++ "' (only pointers to exported class structs are supported)");
            }
            if (p.size != .slice) @compileError("napi: unsupported pointer type '" ++ @typeName(T) ++ "'");
            if (p.child == u8) return stringFromJs(T, env, value, arena);

            if (!try isArray(env, value)) return env.throw(.type_error, "expected an array", .{});
            var len: u32 = 0;
            try env.check(c.napi_get_array_length(env.raw, value, &len));
            const out = if (comptime p.sentinel()) |s|
                try arena.allocSentinel(p.child, len, s)
            else
                try arena.alloc(p.child, len);
            try elementsFromJs(p.child, env, value, out, arena);
            return out;
        },
        .array => |a| {
            if (!try isArray(env, value)) return env.throw(.type_error, "expected an array of length {d}", .{a.len});
            var len: u32 = 0;
            try env.check(c.napi_get_array_length(env.raw, value, &len));
            if (len != a.len) return env.throw(.type_error, "expected an array of length {d}, got length {d}", .{ a.len, len });
            var out: T = undefined;
            try elementsFromJs(a.child, env, value, &out, arena);
            return out;
        },
        .@"enum" => |e| {
            if (comptime isNumericEnum(T)) return numericEnumFromJs(T, env, value);
            if (e.mode == .nonexhaustive) {
                // A non-exhaustive enum also takes its unnamed values, as
                // numbers (1.12.1).
                const t = try env.typeOf(value);
                if (t == .number or t == .bigint) return @fromBackingInt(try intFromJs(e.tag_type, env, value));
                if (t != .string) return mismatch(env, value, "string or number");
            }
            var buf: [256]u8 = undefined;
            var len: usize = 0;
            if (c.napi_get_value_string_utf8(env.raw, value, &buf, buf.len, &len) != .ok) return mismatch(env, value, "string");
            const str = buf[0..len];
            inline for (e.field_names) |name| {
                if (std.mem.eql(u8, str, name)) return @field(T, name);
            }
            return env.throw(.type_error, "invalid value '{s}' for enum " ++ shortName(T), .{str});
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("napi: untagged union '" ++ @typeName(T) ++ "' cannot be converted; use union(enum)");
            const layout = comptime unionLayout(T);
            if (try env.typeOf(value) != .object) return env.throw(.type_error, "expected an object (" ++ shortName(T) ++ ")", .{});
            var tag_value: c.napi_value = null;
            try env.check(c.napi_get_named_property(env.raw, value, layout.tag.ptr, &tag_value));
            var buf: [256]u8 = undefined;
            var len: usize = 0;
            if (c.napi_get_value_string_utf8(env.raw, tag_value, &buf, buf.len, &len) != .ok) {
                if ((env.typeOf(tag_value) catch .object) == .undefined) {
                    return env.throw(.type_error, "missing property '" ++ layout.tag ++ "' (" ++ shortName(T) ++ ")", .{});
                }
                return atPath(env, mismatch(env, tag_value, "string"), .{ .field = layout.tag });
            }
            const str = buf[0..len];
            inline for (u.field_names, u.field_types) |name, F| {
                if (std.mem.eql(u8, str, name)) {
                    if (F == void) return @unionInit(T, name, {});
                    if (layout.flatten) {
                        return @unionInit(T, name, try objectFromJsAs(F, shortName(T) ++ "." ++ name, env, value, arena));
                    }
                    var payload: c.napi_value = null;
                    try env.check(c.napi_get_named_property(env.raw, value, "value", &payload));
                    return @unionInit(T, name, fromJs(F, env, payload, arena) catch |err| return atPath(env, err, .{ .field = "value" }));
                }
            }
            return env.throw(.type_error, "invalid " ++ layout.tag ++ " '{s}' for union " ++ shortName(T), .{str});
        },
        .@"struct" => |s| switch (comptime structKind(T)) {
            .hooked => @compileError("napi: '" ++ @typeName(T) ++ "' declares toNapi but not fromNapi, so it cannot be used as an input"),
            .class => return (try class.Class(T).unwrap(env, value)).*,
            .tuple => {
                if (!try isArray(env, value)) return env.throw(.type_error, "expected an array of length {d}", .{s.field_types.len});
                var len: u32 = 0;
                try env.check(c.napi_get_array_length(env.raw, value, &len));
                if (len != s.field_types.len) return env.throw(.type_error, "expected an array of length {d}, got length {d}", .{ s.field_types.len, len });
                var out: T = undefined;
                inline for (s.field_types, 0..) |F, i| {
                    var element: c.napi_value = null;
                    try env.check(c.napi_get_element(env.raw, value, i, &element));
                    out[i] = fromJs(F, env, element, arena) catch |err| return atPath(env, err, .{ .index = i });
                }
                return out;
            },
            .object => return objectFromJs(T, env, value, arena),
        },
        else => @compileError("napi: type '" ++ @typeName(T) ++ "' cannot be converted from a JS value"),
    }
}

/// Builds a plain struct from the properties of a JS object.
pub fn objectFromJs(comptime T: type, env: Env, value: c.napi_value, arena: Allocator) Error!T {
    return objectFromJsAs(T, shortName(T), env, value, arena);
}

/// `objectFromJs`, naming the struct `label` in errors (the variant of a
/// flattened union, whose payload type is usually anonymous).
fn objectFromJsAs(comptime T: type, comptime label: []const u8, env: Env, value: c.napi_value, arena: Allocator) Error!T {
    const s = @typeInfo(T).@"struct";
    if (try env.typeOf(value) != .object) return env.throw(.type_error, "expected an object (" ++ label ++ ")", .{});
    var out: T = undefined;
    inline for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
        if (attrs.@"comptime") continue;
        const js_name = comptime objectField(T, name).js_name;
        var prop: c.napi_value = null;
        try env.check(c.napi_get_named_property(env.raw, value, js_name.ptr, &prop));
        if (comptime attrs.defaultValue(F) != null) {
            @field(out, name) = if ((try env.typeOf(prop)) == .undefined)
                comptime attrs.defaultValue(F).?
            else
                fromJs(F, env, prop, arena) catch |err| return atPath(env, err, .{ .field = js_name });
        } else if (@typeInfo(F) == .optional) {
            @field(out, name) = fromJs(F, env, prop, arena) catch |err| return atPath(env, err, .{ .field = js_name });
        } else {
            // Required field: convert directly, and only on failure check
            // whether the property was missing altogether.
            @field(out, name) = fromJs(F, env, prop, arena) catch |err| {
                if (err == error.PendingException and (env.typeOf(prop) catch .object) == .undefined) {
                    _ = env.takeException();
                    return env.throw(.type_error, "missing property '" ++ js_name ++ "' (" ++ label ++ ")", .{});
                }
                return atPath(env, err, .{ .field = js_name });
            };
        }
    }
    return out;
}

/// Sets the fields of the plain struct `value` as properties of `object`:
/// assignments, or one `napi_define_properties` when `napi_members` gives
/// a field other attributes.
/// Sets the fields of `value` on `object`. Like `toJs`, it consumes
/// `value`: when a field fails to convert, the fields after it, which were
/// not converted, are released (`discard`, 1.23).
fn setObjectFields(env: Env, object: c.napi_value, value: anytype) Error!void {
    const T = @TypeOf(value);
    const s = @typeInfo(T).@"struct";
    if (comptime !hasObjectAttributes(T)) {
        inline for (s.field_names, 0..) |name, i| {
            errdefer discardFieldsFrom(env, value, i + 1);
            const prop = try toJs(env, @field(value, name));
            try env.check(c.napi_set_named_property(env.raw, object, comptime objectField(T, name).js_name.ptr, prop));
        }
        return;
    }
    var descs: [s.field_names.len]c.napi_property_descriptor = undefined;
    inline for (s.field_names, 0..) |name, i| {
        errdefer discardFieldsFrom(env, value, i + 1);
        const field = comptime objectField(T, name);
        descs[i] = .{ .utf8name = field.js_name.ptr, .value = try toJs(env, @field(value, name)), .attributes = field.attributes };
    }
    try env.check(c.napi_define_properties(env.raw, object, descs.len, &descs));
}

/// Releases the fields of a struct or tuple from index `start` on: those
/// a failed conversion never reached (1.23).
fn discardFieldsFrom(env: Env, value: anytype, comptime start: usize) void {
    const T = @TypeOf(value);
    if (comptime isPlainData(T)) return;
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_attrs, 0..) |name, attrs, i| {
        if (i >= start and !attrs.@"comptime") discard(env, @field(value, name));
    }
}

/// How many elements of a large array are converted inside one handle
/// scope (#36). Every element takes a handle or two - and the engine keeps
/// what they refer to, such as a boxed number - until its scope closes;
/// without scopes of their own, converting a million elements kept a
/// million handles until the call returned.
pub const handle_scope_chunk = 1024;

/// Whether a Zig value converted from JS holds no JS handles, so that the
/// handles made while converting it may go once it is converted. Types
/// with their own conversion are not looked into.
fn holdsNoHandles(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => true,
        .optional => |o| holdsNoHandles(o.child),
        .array => |a| holdsNoHandles(a.child),
        .pointer => |p| p.size == .slice and holdsNoHandles(p.child),
        .@"union" => |u| blk: {
            if (hasHook(T, "fromNapi") or u.tag_type == null) break :blk false;
            for (u.field_types) |F| if (!holdsNoHandles(F)) break :blk false;
            break :blk true;
        },
        .@"struct" => |s| switch (structKind(T)) {
            .hooked, .class => false,
            .tuple, .object => blk: {
                for (s.field_types) |F| if (!holdsNoHandles(F)) break :blk false;
                break :blk true;
            },
        },
        else => false,
    };
}

/// Converts the elements of the JS array `value` into `out`. A long array
/// of values that hold no handles is converted a chunk at a time, each in
/// a handle scope of its own (#36); short arrays, the common case, pay
/// nothing for it.
fn elementsFromJs(comptime Child: type, env: Env, value: c.napi_value, out: []Child, arena: Allocator) Error!void {
    // (One loop for both, so that the conversion of the element type is
    // not compiled twice.)
    const chunked = (comptime holdsNoHandles(Child)) and out.len > handle_scope_chunk;
    const step = if (chunked) handle_scope_chunk else out.len;
    var start: usize = 0;
    while (true) {
        const end = @min(out.len, start + step);
        const scope: ?HandleScope = if (chunked) try HandleScope.open(env) else null;
        defer if (scope) |s| s.close(env);
        for (out[start..end], start..) |*slot, i| {
            var element: c.napi_value = null;
            try env.check(c.napi_get_element(env.raw, value, @intCast(i), &element));
            slot.* = fromJs(Child, env, element, arena) catch |err| return atPath(env, err, .{ .index = i });
        }
        if (end == out.len) return;
        start = end;
    }
}

/// A handle scope around part of a conversion. Closing it leaves a pending
/// exception pending: the engine keeps that outside of any scope.
const HandleScope = struct {
    raw: c.napi_handle_scope,

    fn open(env: Env) Error!HandleScope {
        var raw: c.napi_handle_scope = null;
        try env.check(c.napi_open_handle_scope(env.raw, &raw));
        return .{ .raw = raw };
    }

    fn close(scope: HandleScope, env: Env) void {
        _ = c.napi_close_handle_scope(env.raw, scope.raw);
    }
};

fn isArray(env: Env, value: c.napi_value) Error!bool {
    var result = false;
    try env.check(c.napi_is_array(env.raw, value, &result));
    return result;
}

fn intFromJs(comptime T: type, env: Env, value: c.napi_value) Error!T {
    const info = @typeInfo(T).int;
    if (info.bits <= 64) {
        // Fast path: one call for the common case of a JS number.
        var double: f64 = 0;
        if (c.napi_get_value_double(env.raw, value, &double) == .ok) return intFromDouble(T, env, double);
    }
    const t = try env.typeOf(value);
    if (info.bits > 64) {
        if (info.bits > 128) @compileError("napi: integers wider than 128 bits are not supported");
        if (t != .bigint) return env.throw(.type_error, "expected bigint, got {s}", .{typeName(t)});
        // Ask for the width first: V8 reports the words a bigint needs when
        // given a short buffer, but Deno only fills what fits (so 2n**130n
        // would read as 0n).
        var count: usize = 0;
        try env.check(c.napi_get_value_bigint_words(env.raw, value, null, &count, null));
        if (count > 2) return env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
        var words: [2]u64 = .{ 0, 0 };
        count = 2;
        var sign: c_int = 0;
        try env.check(c.napi_get_value_bigint_words(env.raw, value, &sign, &count, &words));
        const magnitude: u128 = (@as(u128, words[1]) << 64) | words[0];
        if (sign == 0) {
            return std.math.cast(T, magnitude) orelse env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
        }
        if (info.signedness == .unsigned) {
            if (magnitude == 0) return 0;
            return env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
        }
        const limit: u128 = @as(u128, 1) << 127;
        if (magnitude > limit) return env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
        const wide: i128 = if (magnitude == limit) std.math.minInt(i128) else -@as(i128, @intCast(magnitude));
        return std.math.cast(T, wide) orelse env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
    }
    if (t == .bigint and info.bits > 32) {
        var lossless = false;
        if (info.signedness == .signed) {
            var result: i64 = 0;
            try env.check(c.napi_get_value_bigint_int64(env.raw, value, &result, &lossless));
            if (lossless) if (std.math.cast(T, result)) |v| return v;
        } else {
            var result: u64 = 0;
            try env.check(c.napi_get_value_bigint_uint64(env.raw, value, &result, &lossless));
            if (lossless) if (std.math.cast(T, result)) |v| return v;
        }
        return env.throw(.range_error, "bigint does not fit in " ++ @typeName(T), .{});
    }
    return env.throw(.type_error, "expected number, got {s}", .{typeName(t)});
}

/// A JS number as an integer: a `TypeError` when it is not an integer
/// (a fraction, NaN, an infinity), a `RangeError` when it is one but out
/// of range - beyond `T`, or beyond the safe integers, where the number
/// may not be the integer that was meant (#19).
fn intFromDouble(comptime T: type, env: Env, double: f64) Error!T {
    if (!(double == @trunc(double)) or std.math.isInf(double)) {
        return env.throw(.type_error, "expected an integer, got {d}", .{double});
    }
    const min: f64 = @floatFromInt(@max(std.math.minInt(T), -max_safe_integer));
    const max: f64 = @floatFromInt(@min(std.math.maxInt(T), max_safe_integer));
    if (double < min or double > max) {
        @branchHint(.cold);
        // (Both bounds are exact: powers of two, or zero.)
        const fits = double >= @as(f64, @floatFromInt(std.math.minInt(T))) and
            double < @as(f64, @floatFromInt(@as(comptime_int, std.math.maxInt(T)) + 1));
        // (Only an integer wider than 53 bits fits then, and those also
        // take a bigint, which is exact.)
        if (fits) return env.throw(.range_error, "{d} is not a safe integer; pass a bigint", .{double});
        return env.throw(.range_error, "{d} does not fit in " ++ @typeName(T), .{double});
    }
    return @intFromFloat(double);
}

fn stringFromJs(comptime T: type, env: Env, value: c.napi_value, arena: Allocator) Error!T {
    const p = @typeInfo(T).pointer;
    if (comptime p.sentinel()) |sentinel| {
        if (sentinel != 0) @compileError("napi: only 0-terminated strings are supported, got '" ++ @typeName(T) ++ "'");
    }
    // Short strings take a single call through a stack buffer. Node-API
    // only writes whole characters, so a string that did not fit can stop
    // up to 3 bytes short of a full buffer (a 4-byte character that did not
    // fit): only a result with room for one more character to spare is
    // known to be complete.
    var stack: [256]u8 = undefined;
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env.raw, value, &stack, stack.len, &len) != .ok) return mismatch(env, value, "string");
    const buf = if (len + 4 < stack.len) short: {
        const copy = try arena.allocSentinel(u8, len, 0);
        @memcpy(copy, stack[0..len]);
        break :short copy;
    } else long: {
        try env.check(c.napi_get_value_string_utf8(env.raw, value, null, 0, &len));
        const copy = try arena.allocSentinel(u8, len, 0);
        try env.check(c.napi_get_value_string_utf8(env.raw, value, copy.ptr, len + 1, null));
        break :long copy;
    };
    // A 0-terminated string ends at its first NUL for whoever reads it as
    // one: refuse a string that has one inside rather than cut it (#21).
    if (comptime p.sentinel() != null) {
        if (std.mem.indexOfScalar(u8, buf, 0) != null) return env.throw(.type_error, "string contains a NUL character", .{});
    }
    return buf;
}

// ---------------------------------------------------------------------------
// Values that never reach JS
// ---------------------------------------------------------------------------

/// Releases what a Zig value owns when it will never be converted to JS
/// (1.13): an `Async` result whose task was aborted after the work ran.
/// Values with a `napiAbandon` hook (`External`, `OwnedBuffer`,
/// `ExternalString`, iterators and streams, references) give back their
/// resource; a class instance returned by value runs its `deinit`;
/// optionals, arrays, slices, plain structs, tuples and unions are
/// walked. Everything else (numbers, strings in the arena) owns nothing.
pub fn discard(env: Env, value: anytype) void {
    const T = @TypeOf(value);
    if (comptime hasHook(T, "napiAbandon")) return value.napiAbandon(env);
    switch (@typeInfo(T)) {
        .optional => if (value) |v| discard(env, v),
        .error_union => if (value) |v| discard(env, v) else |_| {},
        .array => |a| if (comptime !isPlainData(a.child)) {
            for (value) |v| discard(env, v);
        },
        .pointer => |p| if (p.size == .slice and comptime !isPlainData(p.child)) {
            for (value) |v| discard(env, v);
        },
        .@"struct" => |s| switch (comptime structKind(T)) {
            .hooked => {},
            .class => class.Class(T).discardValue(env, value),
            .tuple, .object => inline for (s.field_names, s.field_attrs) |name, attrs| {
                if (!attrs.@"comptime") discard(env, @field(value, name));
            },
        },
        .@"union" => |u| if (u.tag_type != null) switch (value) {
            inline else => |payload| discard(env, payload),
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Zig -> JS
// ---------------------------------------------------------------------------

/// Converts a Zig value to a JS value. The Zig value is only borrowed: any
/// memory it points to is copied into the JS heap.
pub fn toJs(env: Env, value: anytype) Error!c.napi_value {
    const T = @TypeOf(value);
    if (comptime hasHook(T, "toNapi")) return value.toNapi(env);

    var result: c.napi_value = null;
    switch (@typeInfo(T)) {
        .void => return env.getUndefined(),
        .null => return env.getNull(),
        .bool => try env.check(c.napi_get_boolean(env.raw, value, &result)),
        .comptime_int, .comptime_float => try env.check(c.napi_create_double(env.raw, value, &result)),
        .float => try env.check(c.napi_create_double(env.raw, value, &result)),
        .int => |info| {
            if (info.bits > 64) {
                if (info.bits > 128) @compileError("napi: integers wider than 128 bits are not supported");
                const magnitude: u128 = @abs(@as(if (info.signedness == .signed) i128 else u128, value));
                const words = [2]u64{ @truncate(magnitude), @truncate(magnitude >> 64) };
                try env.check(c.napi_create_bigint_words(env.raw, @intFromBool(value < 0), 2, &words, &result));
            } else if (info.bits <= 32 and info.signedness == .signed) {
                try env.check(c.napi_create_int32(env.raw, value, &result));
            } else if (info.bits <= 32) {
                try env.check(c.napi_create_uint32(env.raw, value, &result));
            } else {
                if (@abs(value) > max_safe_integer) {
                    return env.throw(.range_error, "{d} is not a safe integer; return a napi.BigInt or i128 instead", .{value});
                }
                try env.check(c.napi_create_double(env.raw, @floatFromInt(value), &result));
            }
        },
        .optional => return if (value) |v| toJs(env, v) else env.getNull(),
        .pointer => |p| {
            if (comptime isByteSlice(T)) {
                const bytes: []const u8 = value;
                return env.createString(bytes);
            }
            switch (p.size) {
                .slice => return sliceToJs(env, value),
                .one => switch (@typeInfo(p.child)) {
                    .array => return sliceToJs(env, value),
                    .@"struct" => if (comptime class.isClass(p.child)) return class.Class(p.child).existing(env, value),
                    else => {},
                },
                else => {},
            }
            @compileError("napi: cannot convert '" ++ @typeName(T) ++ "' to a JS value");
        },
        .array => return sliceToJs(env, &value),
        .@"enum" => |e| {
            if (comptime isNumericEnum(T)) return toJs(env, if (e.mode == .nonexhaustive) @backingInt(value) else @intFromEnum(value));
            // An unnamed value of a non-exhaustive enum is its number.
            if (e.mode == .nonexhaustive) {
                if (std.enums.tagName(T, value)) |name| return env.createString(name);
                return toJs(env, @backingInt(value));
            }
            return env.createString(@tagName(value));
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("napi: untagged union '" ++ @typeName(T) ++ "' cannot be converted; use union(enum)");
            const layout = comptime unionLayout(T);
            // (A failure before the payload is converted releases it: a
            // conversion consumes its value either way, 1.23.)
            errdefer if (result == null) discard(env, value);
            const object = try env.createObject();
            const tag = try env.createString(@tagName(value));
            try env.check(c.napi_set_named_property(env.raw, object, layout.tag.ptr, tag));
            result = object;
            switch (value) {
                inline else => |payload| {
                    if (@TypeOf(payload) == void) {
                        // (no payload)
                    } else if (layout.flatten) {
                        try setObjectFields(env, object, payload);
                    } else {
                        const js_payload = try toJs(env, payload);
                        try env.check(c.napi_set_named_property(env.raw, object, "value", js_payload));
                    }
                },
            }
        },
        .@"struct" => |s| switch (comptime structKind(T)) {
            .hooked => @compileError("napi: '" ++ @typeName(T) ++ "' declares fromNapi but not toNapi, so it cannot be returned"),
            .class => return class.Class(T).wrapNew(env, value),
            .tuple => {
                result = env.createArray(s.field_types.len) catch |err| {
                    discard(env, value);
                    return err;
                };
                inline for (0..s.field_types.len) |i| {
                    // (What was not converted yet is released, 1.23.)
                    errdefer discardFieldsFrom(env, value, i + 1);
                    const element = try toJs(env, value[i]);
                    try env.check(c.napi_set_element(env.raw, result, i, element));
                }
            },
            .object => {
                result = env.createObject() catch |err| {
                    discard(env, value);
                    return err;
                };
                try setObjectFields(env, result, value);
            },
        },
        // An `Error` whose message and `code` are the error's name (1.8).
        .error_set => return env.createZigError(value),
        .error_union => @compileError("napi: unwrap the error union before converting '" ++ @typeName(T) ++ "'"),
        else => @compileError("napi: type '" ++ @typeName(T) ++ "' cannot be converted to a JS value"),
    }
    return result;
}

fn sliceToJs(env: Env, slice: anytype) Error!c.napi_value {
    // The elements not converted when one fails are released (1.23).
    var next: usize = 0;
    errdefer if (comptime !isPlainData(std.meta.Elem(@TypeOf(slice)))) {
        for (slice[next..]) |item| discard(env, item);
    };
    const result = try env.createArray(slice.len);
    // Each element's handle is only needed until it is stored in the
    // array: a long slice is converted in chunks, each in a handle scope
    // of its own (#36). (One loop for both, so that the conversion of the
    // element type is not compiled twice.)
    const chunked = slice.len > handle_scope_chunk;
    var start: usize = 0;
    while (true) {
        const end = @min(slice.len, start + handle_scope_chunk);
        const scope: ?HandleScope = if (chunked) try HandleScope.open(env) else null;
        defer if (scope) |s| s.close(env);
        for (slice[start..end], start..) |item, i| {
            next = i + 1;
            const element = try toJs(env, item);
            try env.check(c.napi_set_element(env.raw, result, @intCast(i), element));
        }
        if (end == slice.len) return result;
        start = end;
    }
}

/// The last component of a fully qualified type name (`lib.Counter` -> `Counter`).
pub fn shortName(comptime T: type) [:0]const u8 {
    comptime {
        const full = @typeName(T);
        var start: usize = 0;
        var depth: usize = 0;
        for (full, 0..) |ch, i| switch (ch) {
            '(' => depth += 1,
            ')' => depth -= 1,
            '.' => if (depth == 0) {
                start = i + 1;
            },
            else => {},
        };
        return full[start..] ++ "";
    }
}
