//! TypeScript declaration generation.
//!
//! `describe(Root)` runs at comptime over the same reflection data the
//! runtime binding uses and yields a plain data model; `render` prints it as
//! a `.d.ts`. Parameter names and doc comments are not available through
//! `@typeInfo`, so `render` optionally takes a `SourceInfo` recovered from
//! the addon's source file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const naming = @import("../core/naming.zig");
const convert = @import("../convert/convert.zig");
const class = @import("../binding/class.zig");
const function = @import("../binding/function.zig");
const module = @import("../binding/module.zig");
const generator = @import("../binding/generator.zig");

pub const SourceInfo = @import("source.zig").SourceInfo;

pub const Param = struct {
    /// Index of the parameter in the Zig function (injected parameters such
    /// as `Env` or `Allocator` are skipped, so indices may have gaps).
    index: usize,
    ts: []const u8,
    optional: bool,
    /// The name to print when the source has none (a member typegen
    /// adds, such as a generator's `throw(e)`).
    name: ?[]const u8 = null,
};

pub const Func = struct {
    zig_name: []const u8,
    js_name: []const u8,
    params: []const Param,
    ret: []const u8,
    static: bool = false,
};

pub const Field = struct {
    zig_name: []const u8,
    js_name: []const u8,
    ts: []const u8,
    optional: bool = false,
    readonly: bool = false,
};

pub const ClassDecl = struct {
    name: []const u8,
    /// Where the members are declared in the source: the struct's own
    /// name, or that of the type function that made it (`Stack` for
    /// `pub const IntStack = Stack(i32);`).
    source_name: []const u8 = "",
    /// Name of the base class, for `extends`.
    extends: ?[]const u8 = null,
    /// Parameters of `init`, or null when the class is constructed from an
    /// object of its fields.
    init: ?[]const Param,
    /// All fields (the shape accepted by the field-wise constructor).
    shape: []const Field,
    /// `napi_constructor = false`: `private constructor()`. (1.9)
    factory_only: bool = false,
    /// Fields exposed as properties.
    fields: []const Field,
    /// Static properties (`napi_static_accessors`).
    statics: []const Field = &.{},
    methods: []const Func,
    /// For an instantiation of a type function: the generic interface it
    /// implements, with this instantiation's type arguments.
    generic: ?GenericRef = null,
    /// Another interface it implements (a generator class's
    /// `Iterator<Y, R, N>` / `AsyncIterator<Y, R, N>`, 1.12).
    implements: ?[]const u8 = null,
};

pub const GenericRef = struct {
    /// The interface, named after the type function (`Stack`).
    name: []const u8,
    /// The TypeScript type of each argument of the type function, or null
    /// where the members never mention it (a value argument, say).
    args: []const ?[]const u8,
};

/// What every exported instantiation of a type function has in common,
/// with the type arguments as type parameters: `interface Stack<T>`.
/// Member types refer to argument `i` as `"\x01" ++ i ++ "\x04"` and to the
/// interface itself as `"\x03"`; `render` spells them out.
pub const GenericInterface = struct {
    name: []const u8,
    arity: usize,
    fields: []const Field,
    methods: []const Func,
};

pub const Decl = union(enum) {
    function: Func,
    class: ClassDecl,
    interface: struct { name: []const u8, fields: []const Field },
    alias: struct { name: []const u8, ts: []const u8 },
    /// A second export of a class already declared under `target`.
    class_alias: struct { name: []const u8, target: []const u8 },
    generic_interface: GenericInterface,
    constant: struct { name: []const u8, ts: []const u8 },
    /// `export declare enum name { A = 0, ... }`: a numeric enum (1.23).
    enumeration: struct { name: []const u8, members: []const EnumMember },
    /// `export declare namespace name { ... }` (1.9); `call`: the namespace
    /// is also this function.
    namespace: Namespace,
};

pub const EnumMember = struct {
    name: []const u8,
    value: i64,
};

pub const Namespace = struct {
    name: []const u8,
    call: ?Func,
    decls: []const Decl,
};

/// Describes everything `napi.module(Root)` exports.
pub fn describe(comptime Root: type) []const Decl {
    return describeScope(Root, Root);
}

/// The decls of `Scope` (the root or a namespace in it); types are spelled
/// as seen from `Root`.
fn describeScope(comptime Root: type, comptime Scope: type) []const Decl {
    comptime {
        @setEvalBranchQuota(200_000);
        const names = @typeInfo(Scope).@"struct".decl_names;
        // (Room for a generic interface in front of every class.)
        var list: [2 * names.len]Decl = undefined;
        var n: usize = 0;
        var families: []const []const u8 = &.{};
        for (names) |name| {
            switch (module.declKind(Scope, name)) {
                .skip => continue,
                .function => {
                    var f = describeFn(Root, name, @field(Scope, name), null, null);
                    f.js_name = module.memberJsName(Scope, name);
                    list[n] = .{ .function = f };
                },
                .namespace => {
                    const NS = @field(Scope, name);
                    const call: ?Func = if (@typeInfo(@TypeOf(NS.napi_namespace)) == .@"fn")
                        describeFn(Root, name, NS.napi_namespace, null, null)
                    else
                        null;
                    list[n] = .{ .namespace = .{ .name = name, .call = call, .decls = describeScope(Root, NS) } };
                },
                .class => {
                    const T = @field(Scope, name);
                    const first = class.exportName(Scope, T).?;
                    if (!std.mem.eql(u8, first, name)) {
                        list[n] = .{ .class_alias = .{ .name = name, .target = first } };
                    } else {
                        var decl = describeClass(Root, T, null);
                        decl.name = name;
                        if (Scope == Root) if (genericFamily(Root, T)) |family| {
                            const seen = for (families) |prefix| {
                                if (std.mem.eql(u8, prefix, family.prefix)) break true;
                            } else false;
                            if (!seen) {
                                families = families ++ .{family.prefix};
                                list[n] = .{ .generic_interface = genericInterface(Root, family) };
                                n += 1;
                            }
                            decl.generic = .{ .name = family.name, .args = genericArgs(Root, T) };
                        };
                        list[n] = .{ .class = decl };
                    }
                },
                .type_only => {
                    const T = @field(Scope, name);
                    list[n] = switch (@typeInfo(T)) {
                        .@"struct" => if (@hasDecl(T, "napi_typed"))
                            .{ .alias = .{ .name = name, .ts = T.napi_ts.literal } }
                        else
                            .{ .interface = .{ .name = name, .fields = objectFields(Root, T, null) } },
                        else => .{ .alias = .{ .name = name, .ts = structuralType(Root, T, null) } },
                    };
                },
                .constant => list[n] = .{ .constant = .{ .name = name, .ts = tsType(Root, @TypeOf(@field(Scope, name))) } },
                .enumeration => list[n] = .{ .enumeration = .{ .name = name, .members = enumMembers(@field(Scope, name)) } },
            }
            n += 1;
        }
        const final = list[0..n].*;
        return &final;
    }
}

fn enumMembers(comptime E: type) []const EnumMember {
    const e = @typeInfo(E).@"enum";
    var list: [e.field_names.len]EnumMember = undefined;
    for (e.field_names, e.field_values, 0..) |name, value, i| list[i] = .{ .name = name, .value = value };
    const final = list;
    return &final;
}

fn describeFn(comptime Root: type, comptime name: []const u8, comptime func: anytype, comptime Self: ?type, comptime subst: ?Subst) Func {
    const F = @TypeOf(func);
    return .{
        .zig_name = name,
        .js_name = naming.jsName(name),
        .params = params(Root, F, Self, subst),
        .ret = tsTypeIn(Root, function.Payload(F), subst),
    };
}

fn params(comptime Root: type, comptime F: type, comptime Self: ?type, comptime subst: ?Subst) []const Param {
    const info = @typeInfo(F).@"fn";
    var list: [info.param_types.len]Param = undefined;
    var n: usize = 0;
    for (info.param_types, 0..) |maybe, i| {
        const P = maybe.?;
        if (function.paramKind(P, i, Self) != .js) continue;
        list[n] = .{ .index = i, .ts = paramType(Root, P, subst), .optional = false };
        n += 1;
    }
    // Trailing nullable parameters may be omitted by the caller.
    var i = n;
    while (i > 0) : (i -= 1) {
        const P = info.param_types[list[i - 1].index].?;
        if (@typeInfo(P) != .optional) break;
        list[i - 1].optional = true;
    }
    const final = list[0..n].*;
    return &final;
}

/// The type of a JS argument: as `tsTypeIn`, except that a 64-bit integer
/// (or a nullable one) also takes a `bigint`, as its conversion does
/// (#23). Results, fields and nested values stay `number`.
fn paramType(comptime Root: type, comptime P: type, comptime subst: ?Subst) []const u8 {
    const I, const nullable = switch (@typeInfo(P)) {
        .optional => |o| .{ o.child, true },
        else => .{ P, false },
    };
    if (@typeInfo(I) != .int or !takesBigInt(I) or isTypeArgument(I, subst)) return tsTypeIn(Root, P, subst);
    return if (nullable) "number | bigint | null" else "number | bigint";
}

/// An integer that converts from a `number` (a safe integer) or a
/// `bigint`: wider than 32 bits, up to 64.
fn takesBigInt(comptime I: type) bool {
    const bits = @typeInfo(I).int.bits;
    return bits > 32 and bits <= 64;
}

fn isTypeArgument(comptime T: type, comptime subst: ?Subst) bool {
    const sub = subst orelse return false;
    for (sub.args) |arg| if (std.mem.eql(u8, @typeName(T), arg)) return true;
    return false;
}

fn describeClass(comptime Root: type, comptime T: type, comptime subst: ?Subst) ClassDecl {
    const s = @typeInfo(T).@"struct";

    var fields: [s.field_names.len + class.accessorNames(T).len]Field = undefined;
    var field_count: usize = 0;
    for (s.field_names, s.field_types) |name, F| {
        const access = class.fieldAccess(T, name, F);
        if (access == .none) continue;
        fields[field_count] = .{
            .zig_name = name,
            .js_name = class.memberTsName(T, name) orelse continue,
            .ts = tsTypeIn(Root, F, subst),
            .readonly = access == .read_only,
        };
        field_count += 1;
    }

    for (class.accessorNames(T)) |name| {
        const A = class.Accessor(T, name);
        fields[field_count] = .{
            .zig_name = name,
            .js_name = class.memberTsName(T, name) orelse continue,
            .ts = tsTypeIn(Root, A.Type, subst),
            .readonly = !A.has_set,
        };
        field_count += 1;
    }

    var statics: [class.staticAccessorNames(T).len]Field = undefined;
    var static_count: usize = 0;
    for (class.staticAccessorNames(T)) |name| {
        const A = class.StaticAccessor(T, name);
        statics[static_count] = .{
            .zig_name = name,
            .js_name = class.memberTsName(T, name) orelse continue,
            .ts = tsTypeIn(Root, A.Type, subst),
            .readonly = !A.has_set,
        };
        static_count += 1;
    }
    const final_statics = statics[0..static_count].*;

    var methods: [s.decl_names.len + generator.memberCount(T)]Func = undefined;
    var method_count: usize = 0;
    for (s.decl_names) |name| {
        const kind = class.memberKind(T, name);
        if (kind == .skip) continue;
        methods[method_count] = describeFn(Root, name, @field(T, name), T, subst);
        methods[method_count].js_name = class.memberTsName(T, name) orelse continue;
        methods[method_count].static = kind == .static_method;
        method_count += 1;
    }

    var implements: ?[]const u8 = null;
    if (generator.flavorOf(T)) |flavor| {
        const iterator = generatorMembers(Root, T, flavor, subst);
        implements = iterator.implements;
        for (iterator.methods) |m| {
            // (A member the struct declares itself takes precedence.)
            const declared = for (methods[0..method_count]) |earlier| {
                if (!earlier.static and std.mem.eql(u8, earlier.js_name, m.js_name)) break true;
            } else false;
            if (declared) continue;
            methods[method_count] = m;
            method_count += 1;
        }
    }

    const final_fields = fields[0..field_count].*;
    const final_methods = methods[0..method_count].*;
    const has_init = @hasDecl(T, "init");
    return .{
        .name = exportedName(Root, T) orelse convert.shortName(T),
        .source_name = sourceName(T),
        .statics = &final_statics,
        .extends = if (class.baseOf(T)) |B| (exportedName(Root, B) orelse convert.shortName(B)) else null,
        .init = if (has_init) params(Root, @TypeOf(T.init), null, subst) else null,
        .shape = if (has_init or class.isFactoryOnly(T)) &.{} else objectFields(Root, T, subst),
        .factory_only = class.isFactoryOnly(T),
        .fields = &final_fields,
        .methods = &final_methods,
        .implements = implements,
    };
}

/// The iterator protocol of a generator class (1.12): `next`, `return`,
/// `throw` and `[Symbol.iterator]` (`[Symbol.asyncIterator]`), and the
/// `Iterator<Y, R, N>` (`AsyncIterator<Y, R, N>`) the class implements.
fn generatorMembers(comptime Root: type, comptime T: type, comptime flavor: generator.Flavor, comptime subst: ?Subst) struct { implements: ?[]const u8, methods: [4]Func } {
    const Sig = generator.Signature(T);
    const item = tsTypeIn(Root, Sig.Item, subst);
    const final = if (Sig.Final) |F| tsTypeIn(Root, F, subst) ++ " | undefined" else "undefined";
    const next_param = hookParam(Root, T, "next", subst);
    const sent = if (next_param.len == 0) "undefined" else next_param[0].ts;
    const step = "IteratorResult<" ++ item ++ ", " ++ final ++ ">";
    const answer = if (flavor == .async) "Promise<" ++ step ++ ">" else step;
    const thrown: []const Param = if (@hasDecl(T, "throw") and hookParam(Root, T, "throw", subst).len == 1)
        hookParam(Root, T, "throw", subst)
    else
        &.{.{ .index = std.math.maxInt(usize), .ts = "unknown", .optional = true, .name = "e" }};
    // `return(value)` takes a `TReturn` in the protocol's types: a class
    // whose `ret` hook takes something else only has the members.
    const ret_param = if (@hasDecl(T, "ret")) hookParam(Root, T, "ret", subst) else &.{};
    const conforms = ret_param.len == 0 or (Sig.Final != null and std.mem.eql(u8, ret_param[0].ts, tsTypeIn(Root, Sig.Final.?, subst)));
    return .{
        .implements = if (!conforms) null else (if (flavor == .async) "AsyncIterator<" else "Iterator<") ++ item ++ ", " ++ final ++ ", " ++ sent ++ ">",
        .methods = .{
            .{ .zig_name = "next", .js_name = "next", .params = next_param, .ret = answer },
            .{ .zig_name = "ret", .js_name = "return", .params = ret_param, .ret = answer },
            .{ .zig_name = "throw", .js_name = "throw", .params = thrown, .ret = answer },
            .{ .zig_name = "", .js_name = if (flavor == .async) "[Symbol.asyncIterator]" else "[Symbol.iterator]", .params = &.{}, .ret = "this" },
        },
    };
}

/// The JS argument of a generator hook, always optional (the protocol
/// calls `next()` without one); a nullable type is spelled without `null`.
fn hookParam(comptime Root: type, comptime T: type, comptime hook: []const u8, comptime subst: ?Subst) []const Param {
    const value = generator.valueParam(T, @TypeOf(@field(T, hook))) orelse return &.{};
    const V = switch (@typeInfo(value.type)) {
        .optional => |o| o.child,
        else => value.type,
    };
    return &.{.{ .index = value.index, .ts = tsTypeIn(Root, V, subst), .optional = true }};
}

/// `Stack` for `lib.Stack(i32)`, `Counter` for `lib.Counter`.
fn sourceName(comptime T: type) []const u8 {
    const short = convert.shortName(T);
    return short[0 .. std.mem.indexOfScalar(u8, short, '(') orelse short.len];
}

// ---------------------------------------------------------------------------
// Generic classes: one interface for the instantiations of a type function
// ---------------------------------------------------------------------------
//
// `pub const NumberStack = Stack(f64);` and `pub const StringStack =
// Stack([]const u8);` are two classes at runtime, so they stay two classes
// in the `.d.ts`. What they have in common is `interface Stack<T>`, which
// each `implements`. Reflection does not reveal the type function or its
// arguments as types, only the instantiation's name, `lib.Stack(f64)`: the
// arguments are matched by name against the types in member signatures
// (`push(item: f64)` -> `push(item: T)`), and a member is part of the
// interface only if every instantiation agrees on its generic form - so
// a member whose types depend on `T` in some other way, or that cannot be
// told apart from a type argument, is left out rather than mistyped.

/// What a member type is generalized over: the instantiation and the
/// spelling of its arguments.
const Subst = struct {
    self: type,
    args: []const []const u8,
};

const self_placeholder = "\x03";

const Family = struct {
    /// `lib.Stack`: identifies the type function.
    prefix: []const u8,
    /// `Stack`: the interface.
    name: []const u8,
};

/// `lib.Stack(f64)` -> `{ "lib.Stack", { "f64" } }`; null unless the name
/// is a call of a type function and nothing else (`lib.Outer(i32).Inner`).
fn typeArguments(comptime full: []const u8) ?struct { prefix: []const u8, args: []const []const u8 } {
    const open = std.mem.indexOfScalar(u8, full, '(') orelse return null;
    if (open == 0 or full[full.len - 1] != ')') return null;
    var args: []const []const u8 = &.{};
    var depth: usize = 0;
    var in_string = false;
    var start = open + 1;
    var i = open;
    while (i < full.len) : (i += 1) {
        const ch = full[i];
        if (in_string) {
            if (ch == '\\') i += 1 else if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;
                if (depth == 0 and i != full.len - 1) return null;
            },
            ',' => if (depth == 1) {
                args = args ++ .{std.mem.trim(u8, full[start..i], " ")};
                start = i + 1;
            },
            else => {},
        }
    }
    const last = std.mem.trim(u8, full[start .. full.len - 1], " ");
    if (last.len != 0) args = args ++ .{last};
    return .{ .prefix = full[0..open], .args = args };
}

/// Names a generic interface must not take: the globals the declarations
/// themselves refer to.
const reserved_names = [_][]const u8{
    "AbortSignal",    "Array",       "ArrayBuffer", "AsyncIterableIterator", "BigInt64Array",     "BigUint64Array",
    "Buffer",         "Date",        "Error",       "ExternalObject",        "Float16Array",      "Float32Array",
    "Float64Array",   "Function",    "Int16Array",  "Int32Array",            "Int8Array",         "IterableIterator",
    "Map",            "Object",      "Promise",     "ReadableStream",        "Record",            "Set",
    "Symbol",         "Uint16Array", "Uint32Array", "Uint8Array",            "Uint8ClampedArray", "WeakRef",
    "WritableStream",
};

/// The type function `T` was made by, if it gets an interface: a class
/// whose name is that of a call, with no export or global of that name.
fn genericFamily(comptime Root: type, comptime T: type) ?Family {
    const parsed = typeArguments(@typeName(T)) orelse return null;
    if (parsed.args.len == 0) return null;
    const dot = std.mem.lastIndexOfScalar(u8, parsed.prefix, '.');
    const name = parsed.prefix[if (dot) |d| d + 1 else 0..];
    if (name.len == 0) return null;
    for (reserved_names) |reserved| {
        if (std.mem.eql(u8, reserved, name)) return null;
    }
    for (@typeInfo(Root).@"struct".decl_names) |decl| {
        if (std.mem.eql(u8, decl, name)) return null;
    }
    // Another type function of the same name (in another file) got there
    // first: only the first family that claims a name has an interface.
    for (@typeInfo(Root).@"struct".decl_names) |decl| {
        if (module.declKind(Root, decl) != .class) continue;
        const other = typeArguments(@typeName(@field(Root, decl))) orelse continue;
        if (other.args.len == 0) continue;
        const other_dot = std.mem.lastIndexOfScalar(u8, other.prefix, '.');
        if (!std.mem.eql(u8, other.prefix[if (other_dot) |d| d + 1 else 0..], name)) continue;
        if (!std.mem.eql(u8, other.prefix, parsed.prefix)) return null;
        break;
    }
    return .{ .prefix = parsed.prefix, .name = name };
}

/// The instance side of `T`, generalized over its type arguments.
fn genericMembers(comptime Root: type, comptime T: type) ClassDecl {
    return describeClass(Root, T, .{ .self = T, .args = typeArguments(@typeName(T)).?.args });
}

/// The classes of `family` exported by `Root` (each once).
fn familyMembers(comptime Root: type, comptime family: Family) []const type {
    var list: []const type = &.{};
    for (@typeInfo(Root).@"struct".decl_names) |decl| {
        if (module.declKind(Root, decl) != .class) continue;
        const T = @field(Root, decl);
        if (!std.mem.eql(u8, class.exportName(Root, T).?, decl)) continue;
        const parsed = typeArguments(@typeName(T)) orelse continue;
        if (std.mem.eql(u8, parsed.prefix, family.prefix)) list = list ++ .{T};
    }
    return list;
}

/// `ts` without the concrete types inside argument placeholders.
fn generalized(comptime ts: []const u8) []const u8 {
    var out: []const u8 = "";
    var i: usize = 0;
    while (i < ts.len) : (i += 1) {
        if (ts[i] == '\x02') {
            i = std.mem.indexOfScalarPos(u8, ts, i, '\x04').? - 1;
            continue;
        }
        out = out ++ ts[i .. i + 1];
    }
    return out;
}

fn fieldSignature(comptime f: Field) []const u8 {
    return (if (f.readonly) "readonly " else "") ++ generalized(f.ts);
}

fn methodSignature(comptime m: Func) []const u8 {
    var out: []const u8 = "(";
    for (m.params) |p| out = out ++ generalized(p.ts) ++ (if (p.optional) "?" else "") ++ ",";
    return out ++ ")" ++ generalized(m.ret);
}

fn generalizeField(comptime f: Field) Field {
    var out = f;
    out.ts = generalized(f.ts);
    return out;
}

fn generalizeMethod(comptime m: Func) Func {
    var list: [m.params.len]Param = undefined;
    for (m.params, &list) |p, *slot| {
        slot.* = p;
        slot.ts = generalized(p.ts);
    }
    const final = list;
    var out = m;
    out.params = &final;
    out.ret = generalized(m.ret);
    return out;
}

/// The members every instantiation of `family` has, with the same
/// generic signature.
fn genericInterface(comptime Root: type, comptime family: Family) GenericInterface {
    const members = familyMembers(Root, family);
    const first = genericMembers(Root, members[0]);
    var fields: []const Field = &.{};
    for (first.fields) |f| {
        const shared = for (members[1..]) |Other| {
            const match = for (genericMembers(Root, Other).fields) |g| {
                if (std.mem.eql(u8, g.js_name, f.js_name)) break std.mem.eql(u8, fieldSignature(g), fieldSignature(f));
            } else false;
            if (!match) break false;
        } else true;
        if (shared) fields = fields ++ .{generalizeField(f)};
    }
    var methods: []const Func = &.{};
    for (first.methods) |m| {
        if (m.static) continue;
        const shared = for (members[1..]) |Other| {
            const match = for (genericMembers(Root, Other).methods) |g| {
                if (std.mem.eql(u8, g.js_name, m.js_name)) break !g.static and std.mem.eql(u8, methodSignature(g), methodSignature(m));
            } else false;
            if (!match) break false;
        } else true;
        if (shared) methods = methods ++ .{generalizeMethod(m)};
    }
    return .{
        .name = family.name,
        .arity = typeArguments(@typeName(members[0])).?.args.len,
        .fields = fields,
        .methods = methods,
    };
}

/// The TypeScript type of each of `T`'s type arguments, read back from
/// the placeholders in its members.
fn genericArgs(comptime Root: type, comptime T: type) []const ?[]const u8 {
    const decl = genericMembers(Root, T);
    var all: []const u8 = "";
    for (decl.fields) |f| all = all ++ f.ts;
    for (decl.methods) |m| {
        for (m.params) |p| all = all ++ p.ts;
        all = all ++ m.ret;
    }
    const arity = typeArguments(@typeName(T)).?.args.len;
    var args: [arity]?[]const u8 = undefined;
    for (&args, 0..) |*slot, i| {
        const open = std.fmt.comptimePrint("\x01{d}\x02", .{i});
        slot.* = if (std.mem.indexOf(u8, all, open)) |at| blk: {
            const start = at + open.len;
            break :blk all[start..std.mem.indexOfScalarPos(u8, all, start, '\x04').?];
        } else null;
    }
    const final = args;
    return &final;
}

fn objectFields(comptime Root: type, comptime T: type, comptime subst: ?Subst) []const Field {
    const s = @typeInfo(T).@"struct";
    var list: [s.field_names.len]Field = undefined;
    var n: usize = 0;
    for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
        if (attrs.@"comptime") continue;
        const field = convert.objectField(T, name);
        list[n] = .{
            .zig_name = name,
            .js_name = field.js_name,
            .ts = tsTypeIn(Root, F, subst),
            .optional = attrs.default_value_ptr != null or @typeInfo(F) == .optional,
            .readonly = !field.isWritable(),
        };
        n += 1;
    }
    const final = list[0..n].*;
    return &final;
}

/// The name under which `T` is exported from `Root`, if it is: qualified
/// (`ns.inner.Name`) for a type in a namespace.
fn exportedName(comptime Root: type, comptime T: type) ?[]const u8 {
    for (@typeInfo(Root).@"struct".decl_names) |name| {
        if (@TypeOf(@field(Root, name)) != type) continue;
        if (@field(Root, name) != T) continue;
        return switch (module.declKind(Root, name)) {
            .class, .type_only, .enumeration => name,
            else => null,
        };
    }
    for (@typeInfo(Root).@"struct".decl_names) |name| {
        if (@TypeOf(@field(Root, name)) != type) continue;
        if (module.declKind(Root, name) != .namespace) continue;
        if (exportedName(@field(Root, name), T)) |inner| return name ++ "." ++ inner;
    }
    return null;
}

/// Whether `ts` is a function type at its top level (`(a: A) => R`), which
/// must be parenthesized as a member of a union - `(() => R) | null`, not
/// `() => R | null` (a function returning `R | null`) - or of an array.
fn isFunctionType(comptime ts: []const u8) bool {
    var depth: usize = 0;
    for (ts, 0..) |ch, i| switch (ch) {
        '(', '[', '{', '<' => depth += 1,
        ')', ']', '}' => depth -= 1,
        '>' => if (i > 0 and ts[i - 1] == '=') {
            // `=>` outside any brackets: the type is a function.
            if (depth == 0) return true;
        } else {
            depth -= 1;
        },
        else => {},
    };
    return false;
}

/// `ts` as one member of a union.
fn unionMember(comptime ts: []const u8) []const u8 {
    return if (isFunctionType(ts)) "(" ++ ts ++ ")" else ts;
}

fn arrayOf(comptime element: []const u8) []const u8 {
    for (element) |ch| {
        if (ch == ' ' or ch == '|') return "Array<" ++ element ++ ">";
    }
    return element ++ "[]";
}

/// `[N]T` is a tuple type while that stays readable, `T[]` beyond.
fn fixedArray(comptime element: []const u8, comptime len: usize) []const u8 {
    if (len == 0 or len > 8) return arrayOf(element);
    var out: []const u8 = "[";
    for (0..len) |i| out = out ++ (if (i == 0) "" else ", ") ++ element;
    return out ++ "]";
}

/// The TypeScript spelling of a Zig type as seen from JS.
pub fn tsType(comptime Root: type, comptime T: type) []const u8 {
    return tsTypeIn(Root, T, null);
}

/// `tsType`, with the type arguments of an instantiation (and the
/// instantiation itself) replaced by placeholders: see `GenericInterface`.
fn tsTypeIn(comptime Root: type, comptime T: type, comptime subst: ?Subst) []const u8 {
    if (subst) |sub| {
        if (T == sub.self) return self_placeholder;
        for (sub.args, 0..) |arg, i| {
            if (std.mem.eql(u8, @typeName(T), arg)) {
                return std.fmt.comptimePrint("\x01{d}\x02", .{i}) ++ tsType(Root, T) ++ "\x04";
            }
        }
    }
    if (convert.hasHook(T, "napi_typed")) {
        if (exportedName(Root, T)) |name| return name;
    }
    if (convert.hasHook(T, "napi_ts")) {
        const d = T.napi_ts;
        const D = @TypeOf(d);
        if (@hasField(D, "literal")) return d.literal;
        if (@hasField(D, "type")) return tsTypeIn(Root, d.type, subst);
        if (@hasField(D, "record")) return "Record<string, " ++ tsTypeIn(Root, d.record, subst) ++ ">";
        if (@hasField(D, "map")) return "Map<" ++ tsTypeIn(Root, d.map[0], subst) ++ ", " ++ tsTypeIn(Root, d.map[1], subst) ++ ">";
        if (@hasField(D, "readable_stream")) return "ReadableStream<" ++ tsTypeIn(Root, d.readable_stream, subst) ++ ">";
        if (@hasField(D, "writable_stream")) return "WritableStream<" ++ tsTypeIn(Root, d.writable_stream, subst) ++ ">";
        if (@hasField(D, "duplex")) return "{ readable: ReadableStream<" ++ tsTypeIn(Root, d.duplex[1], subst) ++ ">; writable: WritableStream<" ++ tsTypeIn(Root, d.duplex[0], subst) ++ "> }";
        if (@hasField(D, "async_iterator")) return "AsyncIterableIterator<" ++ tsTypeIn(Root, d.async_iterator, subst) ++ ">";
        if (@hasField(D, "iterator")) return "IterableIterator<" ++ tsTypeIn(Root, d.iterator, subst) ++ ">";
        if (@hasField(D, "promise")) return "Promise<" ++ tsTypeIn(Root, d.promise, subst) ++ ">";
        if (@hasField(D, "function")) {
            const ret = functionType(Root, d.function, @hasField(D, "returns_void"), subst);
            if (!@hasField(D, "returns_awaitable")) return ret;
            // A thread-safe function waits for a returned promise.
            const R = @typeInfo(d.function).@"fn".return_type.?;
            return ret ++ " | Promise<" ++ tsTypeIn(Root, R, subst) ++ ">";
        }
        @compileError("napi: unknown napi_ts descriptor on '" ++ @typeName(T) ++ "'");
    }
    if (convert.hasHook(T, "fromNapi") or convert.hasHook(T, "toNapi")) return "unknown";

    return switch (@typeInfo(T)) {
        .void => "void",
        .null => "null",
        .bool => "boolean",
        .int => |i| if (i.bits > 64) "bigint" else "number",
        .float, .comptime_int, .comptime_float => "number",
        .error_set => "Error",
        .optional => |o| unionMember(tsTypeIn(Root, o.child, subst)) ++ " | null",
        .error_union => |eu| tsTypeIn(Root, eu.payload, subst),
        .array => |a| fixedArray(tsTypeIn(Root, a.child, subst), a.len),
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8) "string" else arrayOf(tsTypeIn(Root, p.child, subst)),
            .one => switch (@typeInfo(p.child)) {
                .array => |a| if (a.child == u8) "string" else fixedArray(tsTypeIn(Root, a.child, subst), a.len),
                .@"struct" => tsTypeIn(Root, p.child, subst),
                else => "unknown",
            },
            else => "unknown",
        },
        .@"enum", .@"union" => exportedName(Root, T) orelse structuralType(Root, T, subst),
        .@"struct" => |s| blk: {
            if (s.is_tuple) {
                var out: []const u8 = "[";
                for (s.field_types, 0..) |F, i| out = out ++ (if (i == 0) "" else ", ") ++ tsTypeIn(Root, F, subst);
                break :blk out ++ "]";
            }
            if (exportedName(Root, T)) |name| break :blk name;
            if (class.isClass(T)) break :blk convert.shortName(T);
            break :blk structuralType(Root, T, subst);
        },
        else => "unknown",
    };
}

/// The inline (unnamed) TypeScript shape of an enum, union or plain struct.
fn structuralType(comptime Root: type, comptime T: type, comptime subst: ?Subst) []const u8 {
    switch (@typeInfo(T)) {
        .@"enum" => |e| {
            var out: []const u8 = "";
            if (convert.isNumericEnum(T)) {
                // Not exported: its numbers (1.23).
                for (e.field_values, 0..) |value, i| out = out ++ (if (i == 0) "" else " | ") ++ std.fmt.comptimePrint("{d}", .{value});
                if (e.mode == .nonexhaustive) return "number";
                return if (out.len == 0) "never" else out;
            }
            for (e.field_names, 0..) |name, i| out = out ++ (if (i == 0) "" else " | ") ++ "'" ++ name ++ "'";
            // Unnamed values of a non-exhaustive enum cross as numbers.
            if (e.mode == .nonexhaustive) return out ++ (if (out.len == 0) "" else " | ") ++ "number";
            return if (out.len == 0) "never" else out;
        },
        .@"union" => |u| {
            // A discriminated union, keyed by `napi_union.tag` (1.10).
            const layout = convert.unionLayout(T);
            var out: []const u8 = "";
            for (u.field_names, u.field_types, 0..) |name, F, i| {
                out = out ++ (if (i == 0) "" else " | ") ++ "{ " ++ layout.tag ++ ": '" ++ name ++ "'";
                if (F == void) {
                    // (no payload)
                } else if (layout.flatten) {
                    for (objectFields(Root, F, subst)) |f| out = out ++ "; " ++ inlineField(f);
                } else {
                    out = out ++ "; value: " ++ tsTypeIn(Root, F, subst);
                }
                out = out ++ " }";
            }
            return if (out.len == 0) "never" else out;
        },
        .@"struct" => {
            var out: []const u8 = "{ ";
            for (objectFields(Root, T, subst), 0..) |f, i| {
                out = out ++ (if (i == 0) "" else "; ") ++ inlineField(f);
            }
            return out ++ " }";
        },
        else => unreachable,
    }
}

/// A member of an inline object type: `readonly name?: T`.
fn inlineField(comptime f: Field) []const u8 {
    return (if (f.readonly) "readonly " else "") ++ f.js_name ++ (if (f.optional) "?: " else ": ") ++ f.ts;
}

fn functionType(comptime Root: type, comptime Signature: type, comptime returns_void: bool, comptime subst: ?Subst) []const u8 {
    const info = @typeInfo(Signature).@"fn";
    var out: []const u8 = "(";
    for (info.param_types, 0..) |P, i| {
        out = out ++ (if (i == 0) "" else ", ") ++ std.fmt.comptimePrint("arg{d}: ", .{i}) ++ tsTypeIn(Root, P.?, subst);
    }
    return out ++ ") => " ++ (if (returns_void) "void" else tsTypeIn(Root, info.return_type.?, subst));
}

// ---------------------------------------------------------------------------
// Rendering (runtime)
// ---------------------------------------------------------------------------

/// (The CLI tells generated declarations from a project's own by this
/// first line, 1.23: keep it.)
pub const header =
    \\// This file is generated by napi-zig. Do not edit.
    \\/* eslint-disable */
    \\
    \\
;

/// The type of `napi.External(T)` handles: opaque, branded with the name
/// of `T`.
pub const external_object =
    \\declare const napiExternal: unique symbol
    \\/** An opaque native value (napi.External), branded with its type. */
    \\export interface ExternalObject<T extends string> {
    \\  readonly [napiExternal]: T
    \\}
    \\
;

/// Whether any type in `decls` contains `needle`.
fn mentions(decls: []const Decl, needle: []const u8) bool {
    const has = struct {
        fn in(text: []const u8, n: []const u8) bool {
            return std.mem.indexOf(u8, text, n) != null;
        }
        fn func(f: Func, n: []const u8) bool {
            if (in(f.ret, n)) return true;
            for (f.params) |p| if (in(p.ts, n)) return true;
            return false;
        }
        fn fields(list: []const Field, n: []const u8) bool {
            for (list) |f| if (in(f.ts, n)) return true;
            return false;
        }
    };
    for (decls) |decl| switch (decl) {
        .function => |f| if (has.func(f, needle)) return true,
        .class => |cls| {
            if (has.fields(cls.shape, needle) or has.fields(cls.fields, needle) or has.fields(cls.statics, needle)) return true;
            for (cls.methods) |m| if (has.func(m, needle)) return true;
            if (cls.init) |ps| for (ps) |p| if (has.in(p.ts, needle)) return true;
        },
        .interface => |iface| if (has.fields(iface.fields, needle)) return true,
        .alias => |a| if (has.in(a.ts, needle)) return true,
        .constant => |k| if (has.in(k.ts, needle)) return true,
        .enumeration => {},
        .generic_interface => |g| {
            if (has.fields(g.fields, needle)) return true;
            for (g.methods) |m| if (has.func(m, needle)) return true;
        },
        .class_alias => {},
        .namespace => |ns| {
            if (ns.call) |f| if (has.func(f, needle)) return true;
            if (mentions(ns.decls, needle)) return true;
        },
    };
    return false;
}

/// Prints `decls` as a TypeScript declaration file.
pub fn render(w: *std.Io.Writer, decls: []const Decl, source: ?*const SourceInfo) std.Io.Writer.Error!void {
    try w.writeAll(header);
    if (mentions(decls, "ExternalObject<")) try w.writeAll(external_object);
    try renderDecls(w, decls, source);
}

/// A namespace: its decls rendered as at the top level, then indented and
/// without `declare` (the namespace is the ambient context).
fn renderNamespace(w: *std.Io.Writer, ns: Namespace, source: ?*const SourceInfo) std.Io.Writer.Error!void {
    if (ns.call) |f| {
        try renderDoc(w, source, null, ns.name, "");
        try w.print("export declare function {s}(", .{ns.name});
        try renderParams(w, source, null, ns.name, f.params);
        try w.print("): {s}\n", .{f.ret});
    } else {
        try renderDoc(w, source, null, ns.name, "");
    }
    var inner: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer inner.deinit();
    // Docs and parameter names of the members are looked up under
    // `ns.`.
    const outer = SourceInfo.scope;
    defer SourceInfo.scope = outer;
    var scope_buf: [512]u8 = undefined;
    SourceInfo.scope = std.fmt.bufPrint(&scope_buf, "{s}{s}.", .{ outer, ns.name }) catch outer;
    renderDecls(&inner.writer, ns.decls, source) catch return error.WriteFailed;
    try w.print("export declare namespace {s} {{\n", .{ns.name});
    var lines = std.mem.splitScalar(u8, inner.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const declare = "export declare ";
        if (std.mem.startsWith(u8, line, declare)) {
            try w.print("  export {s}\n", .{line[declare.len..]});
        } else {
            try w.print("  {s}\n", .{line});
        }
    }
    try w.writeAll("}\n");
}

fn renderDecls(w: *std.Io.Writer, decls: []const Decl, source: ?*const SourceInfo) std.Io.Writer.Error!void {
    for (decls) |decl| switch (decl) {
        .namespace => |ns| try renderNamespace(w, ns, source),
        .function => |f| {
            try renderDoc(w, source, null, f.zig_name, "");
            try w.print("export declare function {s}(", .{f.js_name});
            try renderParams(w, source, null, f.zig_name, f.params);
            try w.print("): {s}\n", .{f.ret});
        },
        .class => |cls| {
            try renderDoc(w, source, null, cls.name, "");
            // (Members are documented where they are declared.)
            const members = if (cls.source_name.len != 0) cls.source_name else cls.name;
            try w.print("export declare class {s}", .{cls.name});
            if (cls.extends) |base| try w.print(" extends {s}", .{base});
            if (cls.generic) |generic| {
                try w.print(" implements {s}<", .{generic.name});
                const type_params = typeParamsOf(source, generic.name, generic.args.len);
                var first = true;
                for (generic.args, 0..) |arg, i| {
                    if (!type_params.isType(i)) continue;
                    try w.print("{s}{s}", .{ if (first) "" else ", ", arg orelse "unknown" });
                    first = false;
                }
                try w.writeAll(">");
            }
            if (cls.implements) |iface| try w.print("{s} {s}", .{ if (cls.generic == null) " implements" else ",", iface });
            try w.writeAll(" {\n");
            if (cls.factory_only) {
                try w.writeAll("  private constructor()\n");
            } else if (cls.init) |init_params| {
                try renderDoc(w, source, members, "init", "  ");
                try w.writeAll("  constructor(");
                try renderParams(w, source, members, "init", init_params);
                try w.writeAll(")\n");
            } else {
                try w.writeAll("  constructor(fields");
                var all_optional = true;
                for (cls.shape) |f| {
                    if (!f.optional) all_optional = false;
                }
                try w.writeAll(if (all_optional) "?: { " else ": { ");
                for (cls.shape, 0..) |f, i| {
                    try w.print("{s}{s}{s}{s}", .{ if (i == 0) "" else "; ", f.js_name, if (f.optional) "?: " else ": ", f.ts });
                }
                try w.writeAll(" })\n");
            }
            for (cls.statics) |f| {
                try renderDoc(w, source, members, f.zig_name, "  ");
                try w.print("  static {s}{s}: {s}\n", .{ if (f.readonly) "readonly " else "", f.js_name, f.ts });
            }
            for (cls.fields) |f| {
                try renderDoc(w, source, members, f.zig_name, "  ");
                try w.print("  {s}{s}: {s}\n", .{ if (f.readonly) "readonly " else "", f.js_name, f.ts });
            }
            for (cls.methods) |m| {
                try renderDoc(w, source, members, m.zig_name, "  ");
                try w.print("  {s}{s}(", .{ if (m.static) "static " else "", m.js_name });
                try renderParams(w, source, members, m.zig_name, m.params);
                try w.print("): {s}\n", .{m.ret});
            }
            try w.writeAll("}\n");
        },
        .interface => |iface| {
            try renderDoc(w, source, null, iface.name, "");
            try w.print("export interface {s} {{\n", .{iface.name});
            for (iface.fields) |f| {
                try renderDoc(w, source, iface.name, f.zig_name, "  ");
                try w.print("  {s}{s}{s}: {s}\n", .{ if (f.readonly) "readonly " else "", f.js_name, if (f.optional) "?" else "", f.ts });
            }
            try w.writeAll("}\n");
        },
        .generic_interface => |iface| {
            const type_params = typeParamsOf(source, iface.name, iface.arity);
            const spell: Spelling = .{ .name = iface.name, .type_params = type_params };
            try renderDoc(w, source, null, iface.name, "");
            try w.writeAll("export interface ");
            try spell.writeSelf(w);
            try w.writeAll(" {\n");
            for (iface.fields) |f| {
                try renderDoc(w, source, iface.name, f.zig_name, "  ");
                try w.print("  {s}{s}: ", .{ if (f.readonly) "readonly " else "", f.js_name });
                try spell.write(w, f.ts);
                try w.writeAll("\n");
            }
            for (iface.methods) |m| {
                try renderDoc(w, source, iface.name, m.zig_name, "  ");
                try w.print("  {s}(", .{m.js_name});
                const names: []const []const u8 = if (source) |src| src.paramNames(iface.name, m.zig_name) else &.{};
                for (m.params, 0..) |param, i| {
                    if (i != 0) try w.writeAll(", ");
                    try writeParamName(w, names, param, i);
                    try w.writeAll(if (param.optional) "?: " else ": ");
                    try spell.write(w, param.ts);
                }
                try w.writeAll("): ");
                try spell.write(w, m.ret);
                try w.writeAll("\n");
            }
            try w.writeAll("}\n");
        },
        .class_alias => |alias| {
            try renderDoc(w, source, null, alias.name, "");
            try w.print("export declare const {s}: typeof {s}\nexport type {s} = {s}\n", .{ alias.name, alias.target, alias.name, alias.target });
        },
        .alias => |alias| {
            try renderDoc(w, source, null, alias.name, "");
            try w.print("export type {s} = {s}\n", .{ alias.name, alias.ts });
        },
        .constant => |constant| {
            try renderDoc(w, source, null, constant.name, "");
            try w.print("export declare const {s}: {s}\n", .{ constant.name, constant.ts });
        },
        .enumeration => |e| {
            try renderDoc(w, source, null, e.name, "");
            try w.print("export declare enum {s} {{\n", .{e.name});
            for (e.members, 0..) |member, i| {
                try renderDoc(w, source, e.name, member.name, "  ");
                try w.writeAll("  ");
                if (isIdentifier(member.name)) try w.writeAll(member.name) else try w.print("'{s}'", .{member.name});
                try w.print(" = {d}{s}\n", .{ member.value, if (i + 1 == e.members.len) "" else "," });
            }
            try w.writeAll("}\n");
        },
    };
}

/// Whether `name` can be written as it is as a TypeScript enum member.
fn isIdentifier(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') return false;
    return true;
}

fn renderParams(
    w: *std.Io.Writer,
    source: ?*const SourceInfo,
    container: ?[]const u8,
    func: []const u8,
    list: []const Param,
) std.Io.Writer.Error!void {
    const names: []const []const u8 = if (source) |s| s.paramNames(container, func) else &.{};
    for (list, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try writeParamName(w, names, p, i);
        try w.print("{s}{s}", .{ if (p.optional) "?: " else ": ", p.ts });
    }
}

fn writeParamName(w: *std.Io.Writer, names: []const []const u8, p: Param, i: usize) std.Io.Writer.Error!void {
    if (p.index < names.len and names[p.index].len != 0 and !std.mem.eql(u8, names[p.index], "_")) {
        try w.writeAll(names[p.index]);
    } else if (p.name) |name| {
        try w.writeAll(name);
    } else {
        try w.print("arg{d}", .{i});
    }
}

/// The type parameters of a type function: which of its arguments are
/// types, and their names - from the source when it has the function
/// (`fn Ring(comptime T: type, comptime n: usize)` has one), otherwise
/// every argument, as `T` or `T0`, `T1`, ...
const TypeParams = struct {
    names: []const []const u8 = &.{},
    types: []const bool = &.{},
    arity: usize,

    fn fromSource(self: TypeParams) bool {
        return self.types.len == self.arity and self.names.len == self.arity;
    }

    fn isType(self: TypeParams, i: usize) bool {
        return if (self.fromSource()) self.types[i] else true;
    }

    fn write(self: TypeParams, w: *std.Io.Writer, i: usize) std.Io.Writer.Error!void {
        if (self.fromSource() and self.names[i].len != 0) return w.writeAll(self.names[i]);
        if (self.arity == 1) return w.writeAll("T");
        try w.print("T{d}", .{i});
    }
};

fn typeParamsOf(source: ?*const SourceInfo, name: []const u8, arity: usize) TypeParams {
    const src = source orelse return .{ .arity = arity };
    return .{ .names = src.paramNames(null, name), .types = src.typeParams(null, name), .arity = arity };
}

/// Prints the member types of a generic interface (see `GenericInterface`).
const Spelling = struct {
    name: []const u8,
    type_params: TypeParams,

    /// `Stack<T>`
    fn writeSelf(self: Spelling, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}<", .{self.name});
        var first = true;
        for (0..self.type_params.arity) |i| {
            if (!self.type_params.isType(i)) continue;
            if (!first) try w.writeAll(", ");
            try self.type_params.write(w, i);
            first = false;
        }
        try w.writeAll(">");
    }

    fn write(self: Spelling, w: *std.Io.Writer, ts: []const u8) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < ts.len) : (i += 1) switch (ts[i]) {
            '\x03' => try self.writeSelf(w),
            '\x01' => {
                const end = std.mem.indexOfScalarPos(u8, ts, i, '\x04') orelse ts.len;
                const index = std.fmt.parseInt(usize, ts[i + 1 .. end], 10) catch 0;
                if (index < self.type_params.arity) try self.type_params.write(w, index) else try w.writeAll("unknown");
                i = end;
            },
            else => try w.writeByte(ts[i]),
        };
    }
};

fn renderDoc(
    w: *std.Io.Writer,
    source: ?*const SourceInfo,
    container: ?[]const u8,
    name: []const u8,
    indent: []const u8,
) std.Io.Writer.Error!void {
    const doc = (if (source) |s| s.doc(container, name) else null) orelse return;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    if (std.mem.indexOfScalar(u8, doc, '\n') == null) {
        try w.print("{s}/** {s} */\n", .{ indent, doc });
        return;
    }
    try w.print("{s}/**\n", .{indent});
    while (lines.next()) |line| {
        try w.print("{s} *{s}{s}\n", .{ indent, if (line.len == 0) "" else " ", line });
    }
    try w.print("{s} */\n", .{indent});
}

// ---------------------------------------------------------------------------
// Crossing from the target to the host
// ---------------------------------------------------------------------------
//
// Reflection has to run for the addon's *target*: signatures may depend on
// it (`usize`, `if (builtin.os.tag == .windows) A else B`, platform types),
// and a root file written for one OS need not even compile for another. But
// the target's code cannot run on the build machine. So the model is
// produced at comptime inside an object file compiled for the target
// (`embed.zig`), as JSON between two markers, and a host tool (`main.zig`)
// finds it in the object's bytes - no linking, no execution.

pub const marker_begin = "\x00napi-zig:typegen:begin\x01";
pub const marker_end = "\x01napi-zig:typegen:end\x00";

/// Present in the object file when the root calls `napi.module(@This())`
/// (#24).
pub const module_marker = module.module_marker;

/// Whether the object file's root registers itself with `napi.module`.
pub fn registersModule(bytes: []const u8) bool {
    return std.mem.indexOf(u8, bytes, module_marker) != null;
}

/// The model of `Root` as JSON, at comptime.
pub fn encode(comptime Root: type) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        return jsonOf(describe(Root));
    }
}

/// Parses what `encode` produced. Everything is allocated in `arena`.
pub fn decode(arena: Allocator, json: []const u8) ![]const Decl {
    return std.json.parseFromSliceLeaky([]const Decl, arena, json, .{});
}

/// Finds the encoded model inside the bytes of an object file.
pub fn findEmbedded(bytes: []const u8) ?[]const u8 {
    // The marker strings may also be emitted on their own, so look for them
    // around the JSON array they enclose.
    const opening = marker_begin ++ "[";
    const closing = "]" ++ marker_end;
    const start = (std.mem.indexOf(u8, bytes, opening) orelse return null) + marker_begin.len;
    const end = (std.mem.indexOfPos(u8, bytes, start, closing) orelse return null) + 1;
    return bytes[start..end];
}

/// A minimal comptime JSON encoder for the model's types: structs, tagged
/// unions (`{"tag": payload}`, as `std.json` reads them), slices, optionals,
/// strings, booleans and integers.
fn jsonOf(comptime value: anytype) []const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .bool => return if (value) "true" else "false",
        .int, .comptime_int => return std.fmt.comptimePrint("{d}", .{value}),
        .optional => return if (value) |v| jsonOf(v) else "null",
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return jsonString(value);
            if (p.size == .one and @typeInfo(p.child) == .array) return jsonOf(@as([]const @typeInfo(p.child).array.child, value));
            if (p.size != .slice) @compileError("typegen: cannot encode " ++ @typeName(T));
            var out: []const u8 = "[";
            for (value, 0..) |item, i| out = out ++ (if (i == 0) "" else ",") ++ jsonOf(item);
            return out ++ "]";
        },
        .@"struct" => |info| {
            var out: []const u8 = "{";
            for (info.field_names, 0..) |name, i| {
                out = out ++ (if (i == 0) "" else ",") ++ jsonString(name) ++ ":" ++ jsonOf(@field(value, name));
            }
            return out ++ "}";
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return "{" ++ jsonString(@tagName(tag)) ++ ":" ++ jsonOf(payload) ++ "}",
        },
        else => @compileError("typegen: cannot encode " ++ @typeName(T)),
    }
}

fn jsonString(comptime text: []const u8) []const u8 {
    var out: []const u8 = "\"";
    for (text) |ch| {
        out = out ++ switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => if (ch < 0x20) std.fmt.comptimePrint("\\u{x:0>4}", .{ch}) else &[_]u8{ch},
        };
    }
    return out ++ "\"";
}

test "the model survives the trip through an object file" {
    const Fixture = struct {
        pub const Color = enum { red, green };
        pub const Point = struct { x: f64, label: ?[]const u8 = null };
        pub const Counter = struct {
            value: i64,
            pub fn init(start: i64) Counter {
                return .{ .value = start };
            }
            pub fn inc(self: *Counter, by: ?i64) i64 {
                self.value += by orelse 1;
                return self.value;
            }
        };
        pub const VERSION = "1.0 \"quoted\" \\ ok";
        pub fn nearest(points: []const Point, color: Color) ?Point {
            _ = color;
            return if (points.len == 0) null else points[0];
        }
    };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // As the host tool sees it: the JSON somewhere inside other bytes.
    const object_file = "\x7fELF..." ++ marker_begin ++ comptime encode(Fixture) ++ marker_end ++ "...\x00";
    const decls = try decode(arena.allocator(), findEmbedded(object_file).?);

    var direct: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer direct.deinit();
    try render(&direct.writer, comptime describe(Fixture), null);
    var decoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer decoded.deinit();
    try render(&decoded.writer, decls, null);
    try std.testing.expectEqualStrings(direct.written(), decoded.written());
    try std.testing.expect(std.mem.indexOf(u8, decoded.written(), "export declare class Counter") != null);
    try std.testing.expect(findEmbedded("no markers here") == null);
}

/// Renders the declarations of `Root` into an allocated string.
pub fn declarations(gpa: Allocator, comptime Root: type, source: ?*const SourceInfo) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    render(&out.writer, comptime describe(Root), source) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test "declarations" {
    const napi = @import("../napi.zig");
    const Fixture = struct {
        pub const VERSION = "1.0.0";
        pub const Color = enum { red, green };
        pub const Point = struct { x: f64, y: f64 = 0, label: ?[]const u8 };
        pub const Shape = union(enum) { circle: f64, none };
        pub const Counter = struct {
            value: i64,
            name: []const u8,
            _hidden: u8 = 0,
            pub fn init(start: i64, name: ?[]const u8) Counter {
                return .{ .value = start, .name = name orelse "" };
            }
            pub fn inc(self: *Counter, by: ?i64) i64 {
                self.value += by orelse 1;
                return self.value;
            }
            pub fn zero() Counter {
                return .{ .value = 0, .name = "" };
            }
        };
        pub const Options = struct {
            max_size: u32 = 1,
            pub fn describe_it(self: @This()) u32 {
                return self.max_size;
            }
        };
        pub fn sum(a: i32, b: i32) i32 {
            return a + b;
        }
        pub fn greet(alloc: Allocator, name: []const u8, color: ?Color) ![]u8 {
            _ = color;
            return alloc.dupe(u8, name);
        }
        pub fn distance(env: napi.Env, a: Point, b: Point) f64 {
            _ = env;
            return a.x - b.x;
        }
        pub fn heavy(n: u64) napi.Async(u64) {
            _ = n;
            return .{ .task = null };
        }
        pub fn each(items: []const i32, f: napi.Function(fn (i32, []const u8) bool)) void {
            _ = .{ items, f };
        }
        pub fn cross(a: [3]f64, b: [3]f64) [3]f64 {
            return .{ a[0] * b[0], a[1] * b[1], a[2] * b[2] };
        }
        pub fn pair(buf: napi.Buffer, big: u128) struct { u32, ?[]const u8 } {
            _ = .{ buf, big };
            return .{ 0, null };
        }
        pub fn shape(s: Shape) Shape {
            return s;
        }
        pub fn snake_case_name(v: napi.Value) void {
            _ = v;
        }
        fn private() void {}
    };

    const text = try declarations(std.testing.allocator, Fixture, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(header ++
        \\export declare const VERSION: string
        \\export type Color = 'red' | 'green'
        \\export interface Point {
        \\  x: number
        \\  y?: number
        \\  label?: string | null
        \\}
        \\export type Shape = { type: 'circle'; value: number } | { type: 'none' }
        \\export declare class Counter {
        \\  constructor(arg0: number | bigint, arg1?: string | null)
        \\  value: number
        \\  readonly name: string
        \\  inc(arg0?: number | bigint | null): number
        \\  static zero(): Counter
        \\}
        \\export declare class Options {
        \\  constructor(fields?: { maxSize?: number })
        \\  maxSize: number
        \\  describeIt(): number
        \\}
        \\export declare function sum(arg0: number, arg1: number): number
        \\export declare function greet(arg0: string, arg1?: Color | null): string
        \\export declare function distance(arg0: Point, arg1: Point): number
        \\export declare function heavy(arg0: number | bigint): Promise<number>
        \\export declare function each(arg0: number[], arg1: (arg0: number, arg1: string) => boolean): void
        \\export declare function cross(arg0: [number, number, number], arg1: [number, number, number]): [number, number, number]
        \\export declare function pair(arg0: Buffer, arg1: bigint): [number, string | null]
        \\export declare function shape(arg0: Shape): Shape
        \\export declare function snakeCaseName(arg0: unknown): void
        \\
    , text);
}

test "numeric enums" {
    const Fixture = struct {
        pub const Filter = enum(u32) {
            Nearest = 0,
            Lanczos3 = 4,
            pub const napi_enum = .numeric;
        };
        const Hidden = enum(i8) {
            low = -1,
            high = 1,
            pub const napi_enum = .numeric;
        };
        pub const Named = enum { a, b };
        pub fn pick(filter: Filter, hidden: ?Hidden, named: Named) Filter {
            _ = .{ hidden, named };
            return filter;
        }
    };
    var source = try SourceInfo.parse(std.testing.allocator,
        \\/// Resize filters.
        \\pub const Filter = enum(u32) {
        \\    /// Fastest.
        \\    Nearest = 0,
        \\    Lanczos3 = 4,
        \\};
    );
    defer source.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render(&out.writer, comptime describe(Fixture), &source);
    try std.testing.expectEqualStrings(header ++
        \\/** Resize filters. */
        \\export declare enum Filter {
        \\  /** Fastest. */
        \\  Nearest = 0,
        \\  Lanczos3 = 4
        \\}
        \\export type Named = 'a' | 'b'
        \\export declare function pick(arg0: Filter, arg1: -1 | 1 | null, arg2: Named): Filter
        \\
    , out.written());
}

test "function types in unions and arrays are parenthesized" {
    const napi = @import("../napi.zig");
    const F = napi.Function(fn (i32) i32);
    try std.testing.expectEqualStrings("((arg0: number) => number) | null", comptime tsType(struct {}, ?F));
    try std.testing.expectEqualStrings("Array<((arg0: number) => number) | null>", comptime tsType(struct {}, []const ?F));
    try std.testing.expectEqualStrings("Array<(arg0: number) => number>", comptime tsType(struct {}, []const F));
    try std.testing.expectEqualStrings("(arg0: ((arg0: number) => number) | null) => ((arg0: number) => number) | null", comptime tsType(struct {}, napi.Function(fn (?F) ?F)));
    try std.testing.expectEqualStrings("((a: number) => void) | null", comptime tsType(struct {}, ?napi.Typed(napi.Value, "(a: number) => void")));
    // Not functions: a function type nested in brackets, generics.
    try std.testing.expectEqualStrings("{ f: (arg0: number) => number } | null", comptime tsType(struct {}, ?struct { f: F }));
    try std.testing.expectEqualStrings("Promise<number> | null", comptime tsType(struct {}, ?napi.Typed(napi.Value, "Promise<number>")));
    try std.testing.expectEqualStrings("Array<(arg0: number) => number> | null", comptime tsType(struct {}, ?[]const F));
}

test "generic interfaces" {
    const Fixture = struct {
        fn Pair(comptime A: type, comptime B: type) type {
            return struct {
                first: A,
                second: B,
                /// Depends on `A` other than by being `A`.
                width: if (A == i32) u8 else bool,

                pub fn init(first: A, second: B) @This() {
                    return .{ .first = first, .second = second, .width = undefined };
                }
                pub fn swap(self: *const @This()) struct { B, A } {
                    return .{ self.second, self.first };
                }
                pub fn count(self: *const @This()) u32 {
                    _ = self;
                    return 2;
                }
                /// `bool` is also `B` of FloatPair: no telling them apart.
                pub fn same(self: *const @This(), other: *const @This()) bool {
                    _ = .{ self, other };
                    return false;
                }
                pub fn copyFrom(self: *@This(), other: *const @This()) void {
                    self.first = other.first;
                }
                pub fn make(first: A) @This() {
                    return .{ .first = first, .second = undefined, .width = undefined };
                }
            };
        }
        /// Named like a global the declarations use: no interface.
        fn Map(comptime T: type) type {
            return struct {
                value: T,
                pub fn get(self: *const @This()) T {
                    return self.value;
                }
            };
        }
        pub const IntPair = Pair(i32, []const u8);
        pub const FloatPair = Pair(f64, bool);
        pub const IntMap = Map(i32);
    };

    // Without the source, type parameters are numbered.
    const text = try declarations(std.testing.allocator, Fixture, null);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(header ++
        \\export interface Pair<T0, T1> {
        \\  first: T0
        \\  swap(): [T1, T0]
        \\  count(): number
        \\  copyFrom(arg0: Pair<T0, T1>): void
        \\}
        \\export declare class IntPair implements Pair<number, string> {
        \\  constructor(arg0: number, arg1: string)
        \\  first: number
        \\  readonly second: string
        \\  width: number
        \\  swap(): [string, number]
        \\  count(): number
        \\  same(arg0: IntPair): boolean
        \\  copyFrom(arg0: IntPair): void
        \\  static make(arg0: number): IntPair
        \\}
        \\export declare class FloatPair implements Pair<number, boolean> {
        \\  constructor(arg0: number, arg1: boolean)
        \\  first: number
        \\  second: boolean
        \\  width: boolean
        \\  swap(): [boolean, number]
        \\  count(): number
        \\  same(arg0: FloatPair): boolean
        \\  copyFrom(arg0: FloatPair): void
        \\  static make(arg0: number): FloatPair
        \\}
        \\export declare class IntMap {
        \\  constructor(fields: { value: number })
        \\  value: number
        \\  get(): number
        \\}
        \\
    , text);

    // With it, they are named after the type function's parameters, and
    // only those that take a type count.
    var source = try SourceInfo.parse(std.testing.allocator,
        \\/// Two values.
        \\fn Pair(comptime A: type, comptime B: type) type {
        \\    return struct {
        \\        /// The first.
        \\        first: A,
        \\        pub fn copyFrom(self: *@This(), other: *const @This()) void {}
        \\    };
        \\}
        \\fn Ring(comptime T: type, comptime size: usize) type {
        \\    return struct { items: [size]T };
        \\}
    );
    defer source.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render(&out.writer, comptime describe(Fixture), &source);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), header ++
        \\/** Two values. */
        \\export interface Pair<A, B> {
        \\  /** The first. */
        \\  first: A
        \\  swap(): [B, A]
        \\  count(): number
        \\  copyFrom(other: Pair<A, B>): void
        \\}
        \\export declare class IntPair implements Pair<number, string> {
        \\
    ));

    // A value parameter is no type parameter.
    const ring: TypeParams = .{ .names = source.paramNames(null, "Ring"), .types = source.typeParams(null, "Ring"), .arity = 2 };
    try std.testing.expect(ring.isType(0) and !ring.isType(1));
    try std.testing.expect(comptime typeArguments("lib.Ring(u8, 16)").?.args.len == 2);
    try std.testing.expectEqualStrings("lib.Ring", comptime typeArguments("lib.Ring(u8, 16)").?.prefix);
    try std.testing.expectEqualStrings("struct { i32, u8 }", comptime typeArguments("lib.Box(struct { i32, u8 })").?.args[0]);
    try std.testing.expectEqualStrings("\"a,b\"", comptime typeArguments("lib.Tag(\"a,b\", u8)").?.args[0]);
    try std.testing.expect(comptime typeArguments("lib.Outer(i32).Inner") == null);
    try std.testing.expect(comptime typeArguments("lib.Counter") == null);
}
