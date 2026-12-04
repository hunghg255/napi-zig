//! Structs as JS classes.
//!
//! A struct is exported as a class when it has fields (or an `init`) and at
//! least one pub fn. Override the choice with
//! `pub const napi_kind = .object;` or `.class`.
//!
//!   - `pub fn init(...) T` / `!T`          -> `constructor(...)`
//!   - pub fns taking `T`, `*T`, `*const T` -> methods
//!   - other pub fns                        -> static methods
//!   - fields                               -> accessor properties
//!   - `pub const napi_accessors = .{ .area = .{ .get = getArea, .set = setArea } };`
//!                                          -> computed properties
//!   - `pub const napi_extends = Base;`     -> `class T extends Base` (see below)
//!   - `pub fn deinit(self: *T) void`       -> called when the object is collected
//!     (it may also take a `napi.Env`)
//!   - `pub const napi_members = .{ .tag = .{ .symbol = .to_string_tag }, .id = .{ .writable = false } };`
//!                                          -> per-member key and attributes (see below)
//!
//! ## Member keys and attributes (1.8)
//!
//! `napi_members` names members (fields, accessors, static accessors and
//! pub fns, by their Zig names) and changes how they are defined:
//!
//!   - `.symbol = .iterator`      keyed by a well-known symbol (`Symbol.iterator`,
//!                                `.to_string_tag`, `.has_instance`, `.dispose`, ...)
//!   - `.symbol_for = "app.key"`  keyed by `Symbol.for("app.key")`
//!   - `.name = "jsName"`         keyed by this string instead of the camelCase name
//!   - `.writable`, `.enumerable`, `.configurable` (bools): the property
//!     attributes. `.writable = false` makes a field or accessor read-only
//!     (no setter) and a method impossible to reassign.
//!
//! Defaults: fields and accessors are enumerable and configurable; methods
//! are writable and configurable, not enumerable. A member keyed by a
//! well-known symbol appears in the `.d.ts` as `[Symbol.iterator]`; one
//! keyed by `Symbol.for` cannot be named there and is left out.
//!
//! ## Inheritance by composition
//!
//! Zig has no inheritance, so a derived class *embeds* its base:
//!
//!     pub const Dog = struct {
//!         pub const napi_extends = Animal;
//!         animal: Animal,      // exactly one field of the base type
//!         ...
//!     };
//!
//! In JS `Dog.prototype` inherits from `Animal.prototype`, `dog instanceof
//! Animal` holds, and base methods called on a `Dog` receive a pointer to
//! the embedded `Animal`. A `Dog` is accepted wherever an `*Animal` is
//! expected. The derived `init` builds the whole struct, base included.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const function = @import("function.zig");
const generator = @import("generator.zig");
const naming = @import("../core/naming.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;

pub const Kind = enum { object, class };

const WellKnown = @import("../types/symbol.zig").Symbol.WellKnown;

/// What a member is keyed by.
pub const MemberKey = union(enum) {
    name: [:0]const u8,
    well_known: WellKnown,
    symbol_for: []const u8,

    fn eql(a: MemberKey, b: MemberKey) bool {
        return switch (a) {
            .name => |n| b == .name and std.mem.eql(u8, n, b.name),
            .well_known => |w| b == .well_known and w == b.well_known,
            .symbol_for => |k| b == .symbol_for and std.mem.eql(u8, k, b.symbol_for),
        };
    }
};

/// How a member is defined: from `napi_members`, or the defaults.
pub const MemberSpec = struct {
    key: MemberKey,
    writable: ?bool = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    /// `defaults` with the explicit attributes applied.
    fn attributes(spec: MemberSpec, defaults: c.napi_property_attributes) c.napi_property_attributes {
        var bits = defaults;
        inline for (.{ .{ "writable", c.napi_writable }, .{ "enumerable", c.napi_enumerable }, .{ "configurable", c.napi_configurable } }) |pair| {
            if (@field(spec, pair[0])) |on| {
                if (on) bits |= pair[1] else bits &= ~@as(c.napi_property_attributes, pair[1]);
            }
        }
        return bits;
    }
};

const member_options = [_][]const u8{ "symbol", "symbol_for", "name", "writable", "enumerable", "configurable" };

/// The key and attributes of the member `zig_name` of `T`.
pub fn memberSpec(comptime T: type, comptime zig_name: []const u8) MemberSpec {
    comptime {
        validateMembers(T);
        var spec: MemberSpec = .{ .key = .{ .name = naming.jsName(zig_name) } };
        if (!@hasDecl(T, "napi_members") or !@hasField(@TypeOf(T.napi_members), zig_name)) return spec;
        const options = @field(T.napi_members, zig_name);
        const O = @TypeOf(options);
        var keys: usize = 0;
        if (@hasField(O, "symbol")) {
            spec.key = .{ .well_known = options.symbol };
            keys += 1;
        }
        if (@hasField(O, "symbol_for")) {
            const key: []const u8 = options.symbol_for;
            spec.key = .{ .symbol_for = key };
            keys += 1;
        }
        if (@hasField(O, "name")) {
            const name: []const u8 = options.name;
            spec.key = .{ .name = name ++ "" };
            keys += 1;
        }
        if (keys > 1) @compileError("napi: " ++ @typeName(T) ++ ".napi_members." ++ zig_name ++ " names more than one key (.symbol, .symbol_for, .name)");
        if (@hasField(O, "writable")) spec.writable = options.writable;
        if (@hasField(O, "enumerable")) spec.enumerable = options.enumerable;
        if (@hasField(O, "configurable")) spec.configurable = options.configurable;
        return spec;
    }
}

/// Every entry of `napi_members` names a member and only known options.
fn validateMembers(comptime T: type) void {
    if (!@hasDecl(T, "napi_members")) return;
    const s = @typeInfo(T).@"struct";
    for (@typeInfo(@TypeOf(T.napi_members)).@"struct".field_names) |name| {
        const known = for (s.field_names) |f| {
            if (std.mem.eql(u8, f, name)) break true;
        } else for (accessorNames(T) ++ staticAccessorNames(T)) |a| {
            if (std.mem.eql(u8, a, name)) break true;
        } else for (s.decl_names) |d| {
            if (std.mem.eql(u8, d, name) and memberKind(T, d) != .skip) break true;
        } else false;
        if (!known) @compileError("napi: " ++ @typeName(T) ++ ".napi_members." ++ name ++ " does not name a field, accessor or method of " ++ @typeName(T));
        for (@typeInfo(@TypeOf(@field(T.napi_members, name))).@"struct".field_names) |option| {
            const ok = for (member_options) |o| {
                if (std.mem.eql(u8, o, option)) break true;
            } else false;
            if (!ok) @compileError("napi: unknown option ." ++ option ++ " in " ++ @typeName(T) ++ ".napi_members." ++ name ++
                " (expected .symbol, .symbol_for, .name, .writable, .enumerable or .configurable)");
        }
    }
}

/// How the member appears in the `.d.ts`, or null if it cannot be named
/// there (a `Symbol.for` key).
pub fn memberTsName(comptime T: type, comptime zig_name: []const u8) ?[]const u8 {
    return switch (memberSpec(T, zig_name).key) {
        .name => |n| n,
        .well_known => |w| "[Symbol." ++ w.propertyName() ++ "]",
        .symbol_for => null,
    };
}

/// Decl names that have a meaning to napi-zig and are never exported as methods.
pub const reserved_decls = [_][]const u8{ "init", "deinit", "fromNapi", "toNapi" };

pub fn isReserved(comptime name: []const u8) bool {
    for (reserved_decls) |r| if (std.mem.eql(u8, r, name)) return true;
    return std.mem.startsWith(u8, name, "napi_");
}

/// `pub const napi_constructor = false;`: instances come only from Zig
/// (factories, results); `new` throws a `TypeError`. (1.9)
pub fn isFactoryOnly(comptime T: type) bool {
    if (!@hasDecl(T, "napi_constructor")) return false;
    if (@TypeOf(T.napi_constructor) != bool or T.napi_constructor) {
        @compileError("napi: " ++ @typeName(T) ++ ".napi_constructor can only be `false` (a class JS cannot construct)");
    }
    if (@hasDecl(T, "init")) @compileError("napi: " ++ @typeName(T) ++ " has both `init` and `napi_constructor = false`");
    return true;
}

pub fn isClass(comptime T: type) bool {
    const s = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => return false,
    };
    if (s.is_tuple) return false;
    if (@hasDecl(T, "fromNapi") or @hasDecl(T, "toNapi")) return false;
    if (@hasDecl(T, "napi_kind")) return @as(Kind, T.napi_kind) == .class;
    if (s.field_names.len == 0 and !@hasDecl(T, "init") and !@hasDecl(T, "napi_constructor")) return false;
    for (s.decl_names) |name| {
        if (@typeInfo(@TypeOf(@field(T, name))) == .@"fn") return true;
    }
    return false;
}

pub const MemberKind = enum { method, static_method, skip };

pub fn memberKind(comptime T: type, comptime name: []const u8) MemberKind {
    if (isReserved(name)) return .skip;
    // (`next`, `ret`, `throw` of a generator class become its iterator
    // methods.)
    if (generator.isHook(T, name)) return .skip;
    const D = @TypeOf(@field(T, name));
    const info = switch (@typeInfo(D)) {
        .@"fn" => |f| f,
        else => return .skip,
    };
    if (info.is_generic) return .skip;
    if (info.param_types.len > 0 and function.isSelfType(info.param_types[0].?, T)) return .method;
    return .static_method;
}

pub const FieldAccess = enum { none, read_only, read_write };

pub fn fieldAccess(comptime T: type, comptime name: []const u8, comptime F: type) FieldAccess {
    if (name.len > 0 and name[0] == '_') return .none;
    if (baseOf(T)) |B| {
        // The embedded base is reached through inheritance, not as a property.
        if (F == B) return .none;
    }
    if (hasAccessor(T, naming.jsName(name))) return .none;
    if (!convert.isSupported(F)) return .none;
    const writable = memberSpec(T, name).writable;
    if (writable == true and !convert.isPlainData(F)) {
        @compileError("napi: " ++ @typeName(T) ++ "." ++ name ++ " cannot be writable: only fields without pointers get a setter");
    }
    return if (convert.isPlainData(F) and writable != false) .read_write else .read_only;
}

/// The name of the first pub declaration of `Root` that is `T`, if any.
pub fn exportName(comptime Root: type, comptime T: type) ?[:0]const u8 {
    for (@typeInfo(Root).@"struct".decl_names) |name| {
        if (@TypeOf(@field(Root, name)) != type) continue;
        if (@field(Root, name) == T) return name;
    }
    return null;
}

/// The declared base class of `T`, if any.
pub fn baseOf(comptime T: type) ?type {
    if (!@hasDecl(T, "napi_extends")) return null;
    const B: type = T.napi_extends;
    if (!isClass(B)) @compileError("napi: " ++ @typeName(T) ++ ".napi_extends must name a class struct");
    _ = baseFieldName(T, B);
    return B;
}

fn baseFieldName(comptime T: type, comptime B: type) []const u8 {
    const s = @typeInfo(T).@"struct";
    var found: ?[]const u8 = null;
    for (s.field_names, s.field_types) |name, F| {
        if (F != B) continue;
        if (found != null) @compileError("napi: " ++ @typeName(T) ++ " extends " ++ @typeName(B) ++ " but has several fields of that type");
        found = name;
    }
    return found orelse @compileError("napi: " ++ @typeName(T) ++ " extends " ++ @typeName(B) ++
        ", so it must embed it: add a field of type " ++ @typeName(B));
}

/// Names of the computed properties declared in `napi_accessors`.
pub fn accessorNames(comptime T: type) []const [:0]const u8 {
    if (!@hasDecl(T, "napi_accessors")) return &.{};
    return @typeInfo(@TypeOf(T.napi_accessors)).@"struct".field_names;
}

pub fn hasAccessor(comptime T: type, comptime js_name: []const u8) bool {
    for (accessorNames(T)) |name| {
        if (std.mem.eql(u8, naming.jsName(name), js_name)) return true;
    }
    return false;
}

/// Names of the static properties declared in `napi_static_accessors`.
pub fn staticAccessorNames(comptime T: type) []const [:0]const u8 {
    if (!@hasDecl(T, "napi_static_accessors")) return &.{};
    return @typeInfo(@TypeOf(T.napi_static_accessors)).@"struct".field_names;
}

/// A static property: `get` takes no JS argument (it may take a
/// `napi.Env`), `set` takes the new value.
pub fn StaticAccessor(comptime T: type, comptime name: []const u8) type {
    return AccessorOf(T, name, @field(T.napi_static_accessors, name));
}

pub fn Accessor(comptime T: type, comptime name: []const u8) type {
    return AccessorOf(T, name, @field(T.napi_accessors, name));
}

fn AccessorOf(comptime T: type, comptime name: []const u8, comptime spec: anytype) type {
    const Spec = @TypeOf(spec);
    if (!@hasField(Spec, "get")) @compileError("napi: accessor '" ++ name ++ "' of " ++ @typeName(T) ++ " needs a .get function");
    return struct {
        pub const get = spec.get;
        /// A setter is defined (`napi_members` can take it away).
        pub const has_set = @hasField(Spec, "set") and memberSpec(T, name).writable != false;
        pub const set = if (has_set) spec.set else {};
        /// The property type: what the getter returns.
        pub const Type = function.Payload(@TypeOf(spec.get));
    };
}

/// Static description of a class, shared by every instance box. The chain
/// of `parent` links is what lets a derived instance be used as its base.
pub const ClassInfo = struct {
    name: []const u8,
    parent: ?*const ClassInfo,
    /// Offset of the embedded base inside this class's struct.
    parent_offset: usize,
    /// Where the struct sits relative to the box header. (Zig is free to
    /// order the two fields either way, so this may be negative.)
    value_delta: isize,
    /// Where the iteration state of each generator class this class
    /// extends sits in this class's box, relative to the header (1.15).
    /// (A generator class finds its own state in its own box layout.)
    generators: []const GeneratorSlot = &.{},
    /// Drops a hold on a box whose chain has an async generator class:
    /// the JS object and each engine of such a class hold it (1.15).
    release: ?*const fn (env: Env, header: *Header) void = null,
};

pub const GeneratorSlot = struct {
    info: *const ClassInfo,
    delta: isize,
};

/// The `destroy` of the `Owner` an async generator's engine gets: the
/// context is the instance's header.
pub fn releaseBox(context: *anyopaque, env: Env) void {
    const header: *Header = @ptrCast(@alignCast(context));
    header.info.release.?(env, header);
}

/// What kind of class member a callback's receiver (`this`) belongs to.
/// V8 under Node.js and Electron checks the receiver of a *method* (one
/// defined with `napi_define_class`, which gives it a signature) before the
/// callback runs, but not the receiver of a getter or setter. So an
/// `.accessor` receiver is always type-checked, while a `.method` receiver
/// is checked only where `check_receivers` says the host does not.
pub const Receiver = enum { method, accessor };

/// Whether the receiver of a method has to be type-checked by napi-zig.
/// V8 under Node.js and Electron checks it before the callback runs; Bun,
/// Deno and emnapi call the callback with any `this`, which may even be an
/// object wrapped by another addon. Starts out safe; module registration
/// clears it on hosts known to check. (A process-wide flag: every env of a
/// process runs on the same host.) Accessors are always checked.
pub var check_receivers: std.atomic.Value(bool) = .init(true);

/// What `napi_wrap` actually stores: a header followed by the struct.
pub const Header = struct {
    info: *const ClassInfo,
};

/// One tag for every object wrapped by this addon; the class is then
/// identified through the header. (A foreign object never has the tag:
/// another napi-zig addon's has another `config.image_id` mixed in, 1.13.)
const box_tag: c.napi_type_tag = config.typeTag(0x6e6170692d7a6967, @typeName(Header) ++ @typeName(ClassInfo)); // "napi-zig"

pub fn Class(comptime T: type) type {
    if (!isClass(T)) @compileError("napi: '" ++ @typeName(T) ++ "' is not a class (it needs fields and at least one pub fn)");

    return struct {
        pub const js_name = convert.shortName(T);
        pub const Base: ?type = baseOf(T);

        comptime {
            // A generator class may extend (through plain classes) only a
            // generator class of its own flavour: its prototype would get
            // both protocols otherwise.
            if (generator.generatorBase(T)) |G| {
                if (generator.flavorOf(T)) |flavor| {
                    if (generator.flavorOf(G).? != flavor) @compileError("napi: " ++ @typeName(T) ++ " is a generator class (napi_iterator = ." ++ @tagName(flavor) ++
                        ") but extends " ++ @typeName(G) ++ ", a generator class of another flavour (." ++ @tagName(generator.flavorOf(G).?) ++ ")");
                } else for ([_][]const u8{ "next", "throw" }) |name| {
                    // A method of that name would replace the inherited
                    // protocol member (and break the `.d.ts`).
                    if (@hasDecl(T, name) and memberKind(T, name) == .method) @compileError("napi: " ++ @typeName(T) ++ "." ++ name ++ " would replace the iterator's " ++ name ++
                        "() inherited from the generator class " ++ @typeName(G) ++ "; to iterate differently, make " ++ @typeName(T) ++ " a generator class (napi_iterator) with hooks of its own");
                }
            }
        }

        const has_async = generator.chainHasAsync(T);

        const Box = struct {
            header: Header,
            value: T,
            /// The iteration states of the generator classes in the chain
            /// (1.12, 1.15).
            gen: generator.States(T) = .{},
            /// The JS object (once collected) and each async generator
            /// engine that still uses the value (1.15).
            holds: if (has_async) u32 else void = if (has_async) 0 else {},
        };

        /// Where the generator classes this class extends keep their
        /// states in its box.
        const generator_slots = blk: {
            var list: [chainLength(T)]GeneratorSlot = undefined;
            var n: usize = 0;
            var offset: isize = @as(isize, @offsetOf(Box, "gen")) - @as(isize, @offsetOf(Box, "header"));
            var O: type = T;
            while (baseOf(O)) |B| : (O = B) {
                offset += @offsetOf(generator.States(O), "base");
                if (generator.flavorOf(B) == null) continue;
                list[n] = .{ .info = &Class(B).info, .delta = offset + @offsetOf(generator.States(B), "own") };
                n += 1;
            }
            const final = list[0..n].*;
            break :blk final;
        };

        fn chainLength(comptime O: type) usize {
            return if (baseOf(O)) |B| 1 + chainLength(B) else 0;
        }

        pub const info: ClassInfo = .{
            .name = js_name,
            .parent = if (Base) |B| &Class(B).info else null,
            .parent_offset = if (Base) |B| @offsetOf(T, baseFieldName(T, B)) else 0,
            .value_delta = @as(isize, @offsetOf(Box, "value")) - @as(isize, @offsetOf(Box, "header")),
            .generators = &generator_slots,
            .release = if (has_async) &releaseHold else null,
        };

        /// Identifies this class in the per-env constructor table.
        const id: *const anyopaque = &info;

        /// A property descriptor and its key (a symbol key is filled in
        /// when the class is defined).
        const Prop = struct {
            desc: c.napi_property_descriptor,
            key: MemberKey,
        };

        const properties = blk: {
            @setEvalBranchQuota(1_000_000);
            var list: [propertyCount(T)]Prop = undefined;
            var n: usize = 0;
            // Own members first: they shadow inherited ones of the same name.
            var Owner: ?type = T;
            while (Owner) |O| : (Owner = baseOf(O)) {
                for (ownProperties(O)) |prop| {
                    if (prop.desc.attributes & c.napi_static != 0 and O != T) continue;
                    var shadowed = false;
                    for (list[0..n]) |earlier| {
                        const same_side = (earlier.desc.attributes & c.napi_static) == (prop.desc.attributes & c.napi_static);
                        if (same_side and earlier.key.eql(prop.key)) shadowed = true;
                    }
                    if (shadowed) continue;
                    list[n] = prop;
                    n += 1;
                }
            }
            const final = list[0..n].*;
            break :blk final;
        };

        fn propertyCount(comptime O: type) usize {
            const s = @typeInfo(O).@"struct";
            const own = s.field_names.len + s.decl_names.len + accessorNames(O).len + staticAccessorNames(O).len + generator.memberCount(O);
            return own + if (baseOf(O)) |B| propertyCount(B) else 0;
        }

        fn named(comptime key: MemberKey) ?[*:0]const u8 {
            return switch (key) {
                .name => |n| n.ptr,
                else => null,
            };
        }

        /// Properties declared by `O` itself. Callbacks unwrap `this` as `O`,
        /// so they also work on instances of classes derived from `O`.
        fn ownProperties(comptime O: type) []const Prop {
            const s = @typeInfo(O).@"struct";
            var list: [s.field_names.len + s.decl_names.len + accessorNames(O).len + staticAccessorNames(O).len + generator.memberCount(O)]Prop = undefined;
            var n: usize = 0;
            const accessor_defaults = c.napi_enumerable | c.napi_configurable;
            for (s.field_names, s.field_types) |name, F| {
                const access = fieldAccess(O, name, F);
                if (access == .none) continue;
                const spec = memberSpec(O, name);
                list[n] = .{ .key = spec.key, .desc = .{
                    .utf8name = named(spec.key),
                    .getter = &FieldAccessor(O, name).get,
                    .setter = if (access == .read_write) &FieldAccessor(O, name).set else null,
                    .attributes = spec.attributes(accessor_defaults) & ~@as(c.napi_property_attributes, c.napi_writable),
                } };
                n += 1;
            }
            for (accessorNames(O)) |name| {
                const A = Accessor(O, name);
                const spec = memberSpec(O, name);
                list[n] = .{ .key = spec.key, .desc = .{
                    .utf8name = named(spec.key),
                    .getter = function.accessorCallback(A.get, O),
                    .setter = if (A.has_set) function.accessorCallback(A.set, O) else null,
                    .attributes = spec.attributes(accessor_defaults) & ~@as(c.napi_property_attributes, c.napi_writable),
                } };
                n += 1;
            }
            for (staticAccessorNames(O)) |name| {
                const A = StaticAccessor(O, name);
                const spec = memberSpec(O, name);
                list[n] = .{ .key = spec.key, .desc = .{
                    .utf8name = named(spec.key),
                    .getter = function.accessorCallback(A.get, null),
                    .setter = if (A.has_set) function.accessorCallback(A.set, null) else null,
                    .attributes = (spec.attributes(accessor_defaults) & ~@as(c.napi_property_attributes, c.napi_writable)) | c.napi_static,
                } };
                n += 1;
            }
            for (s.decl_names) |name| {
                const kind = memberKind(O, name);
                if (kind == .skip) continue;
                const spec = memberSpec(O, name);
                const attributes = spec.attributes(c.napi_default_method);
                list[n] = .{ .key = spec.key, .desc = .{
                    .utf8name = named(spec.key),
                    .method = function.callback(@field(O, name), O),
                    .attributes = if (kind == .static_method) attributes | c.napi_static else attributes,
                } };
                n += 1;
            }
            // A generator class's iterator methods (1.12), after the
            // struct's own members, which take precedence.
            for (generator.members(O)) |member| {
                const key: MemberKey = switch (member.key) {
                    .name => |name| .{ .name = name },
                    .iterator => .{ .well_known = .iterator },
                    .async_iterator => .{ .well_known = .async_iterator },
                };
                list[n] = .{ .key = key, .desc = .{
                    .utf8name = named(key),
                    .method = member.method,
                    .attributes = c.napi_default_method,
                } };
                n += 1;
            }
            const final = list[0..n].*;
            return &final;
        }

        /// The descriptors, with the symbols of symbol keys made in `env`.
        fn descriptors(env: Env) Error![properties.len]c.napi_property_descriptor {
            var out: [properties.len]c.napi_property_descriptor = undefined;
            inline for (properties, &out) |prop, *desc| {
                desc.* = prop.desc;
                switch (prop.key) {
                    .name => {},
                    .well_known => |which| desc.name = try wellKnownSymbol(env, which),
                    .symbol_for => |key| desc.name = try registeredSymbol(env, key),
                }
            }
            return out;
        }

        /// Defines the class in `env` and returns its constructor.
        pub fn define(env: Env) Error!c.napi_value {
            return defineAs(env, js_name, null);
        }

        /// `define`, with the class (and its bases) named after the
        /// declarations of `Root` that export them. That is what names
        /// instances of generic types: `pub const IntStack = Stack(i32);`
        /// is the class `IntStack`.
        pub fn defineIn(env: Env, comptime Root: type) Error!c.napi_value {
            return defineAs(env, comptime exportName(Root, T) orelse js_name, Root);
        }

        /// The class's name in JS, for messages.
        fn displayName(env: Env) []const u8 {
            const data = env.instanceData() catch return js_name;
            return data.constructorName(id) orelse js_name;
        }

        fn defineAs(env: Env, comptime name: [:0]const u8, comptime Root: ?type) Error!c.napi_value {
            const data = try env.instanceData();
            if (data.findConstructor(id)) |known| {
                var ctor: c.napi_value = null;
                try env.check(c.napi_get_reference_value(env.raw, known, &ctor));
                return ctor;
            }
            var ctor: c.napi_value = null;
            const descs = try descriptors(env);
            try env.check(c.napi_define_class(
                env.raw,
                name.ptr,
                name.len,
                &construct,
                null,
                descs.len,
                &descs,
                &ctor,
            ));
            if (Base) |B| try inherit(env, ctor, try if (Root) |R| Class(B).defineIn(env, R) else Class(B).define(env));
            // A prototype has one parent: a derived class's is its base's
            // prototype (1.15), so only a generator class that extends
            // nothing inherits `%IteratorPrototype%` directly.
            if (Base == null) try generator.linkPrototype(T, env, ctor);

            var ref: c.napi_ref = null;
            try env.check(c.napi_create_reference(env.raw, ctor, 1, &ref));
            errdefer _ = c.napi_delete_reference(env.raw, ref);
            try data.constructors.append(config.allocator, .{ .id = id, .ref = ref, .name = name });
            return ctor;
        }

        /// Links the prototype chains: instance members (for `instanceof`
        /// and overriding in JS subclasses) and static members.
        fn inherit(env: Env, ctor: c.napi_value, base_ctor: c.napi_value) Error!void {
            var object_ctor: c.napi_value = null;
            var set_prototype_of: c.napi_value = null;
            try env.check(c.napi_get_named_property(env.raw, try env.getGlobal(), "Object", &object_ctor));
            try env.check(c.napi_get_named_property(env.raw, object_ctor, "setPrototypeOf", &set_prototype_of));
            var proto: c.napi_value = null;
            var base_proto: c.napi_value = null;
            try env.check(c.napi_get_named_property(env.raw, ctor, "prototype", &proto));
            try env.check(c.napi_get_named_property(env.raw, base_ctor, "prototype", &base_proto));
            try env.check(c.napi_call_function(env.raw, object_ctor, set_prototype_of, 2, &[_]c.napi_value{ proto, base_proto }, null));
            try env.check(c.napi_call_function(env.raw, object_ctor, set_prototype_of, 2, &[_]c.napi_value{ ctor, base_ctor }, null));
        }

        /// Returns the native instance behind a JS object, or throws a
        /// `TypeError` if the object is not an instance of this class (or of
        /// a class derived from it).
        pub fn unwrap(env: Env, value: c.napi_value) Error!*T {
            // A non-object makes the check fail, which also means "not ours".
            return (try unwrapLocated(env, value)).ptr;
        }

        /// An instance's struct (as this class) and the header of its box.
        pub const Located = struct { ptr: *T, header: *Header };

        /// The struct of this class in the box of `header`, if the box
        /// holds an instance of this class or of one derived from it.
        fn locate(header: *Header) ?*T {
            var current: ?*const ClassInfo = header.info;
            var address = @intFromPtr(header) +% @as(usize, @bitCast(header.info.value_delta));
            while (current) |class_info| : (current = class_info.parent) {
                if (class_info == &info) return @ptrFromInt(address);
                address += class_info.parent_offset;
            }
            return null;
        }

        fn unwrapLocated(env: Env, value: c.napi_value) Error!Located {
            // A non-object makes the check fail, which also means "not ours".
            var tagged = false;
            if (c.napi_check_object_type_tag(env.raw, value, &box_tag, &tagged) == .ok and tagged) {
                var raw: ?*anyopaque = null;
                try env.check(c.napi_unwrap(env.raw, value, &raw));
                const header: *Header = @ptrCast(@alignCast(raw.?));
                if (locate(header)) |ptr| return .{ .ptr = ptr, .header = header };
            }
            return env.throw(.type_error, "expected an instance of {s}", .{displayName(env)});
        }

        /// `unwrap` for the receiver of a method or accessor defined by
        /// `napi_define_class`. Under Node.js, V8 only lets a *method* run
        /// on objects created by the class's own constructor (anything else
        /// is an "Illegal invocation" before native code is reached), so
        /// the type tag of a method's receiver does not need to be checked
        /// again. Accessors get no such check from V8 (Node passes no
        /// signature for getters and setters), and other hosts (Bun, Deno,
        /// emnapi) make no promise for methods either; see `Receiver` and
        /// `check_receivers`.
        pub fn unwrapThis(comptime receiver: Receiver, env: Env, this: c.napi_value) Error!*T {
            return (try unwrapThisLocated(receiver, env, this)).ptr;
        }

        /// `unwrapThis`, with the header of the instance's box.
        pub fn unwrapThisLocated(comptime receiver: Receiver, env: Env, this: c.napi_value) Error!Located {
            if (receiver == .accessor or check_receivers.load(.monotonic)) return unwrapLocated(env, this);
            var raw: ?*anyopaque = null;
            if (c.napi_unwrap(env.raw, this, &raw) == .ok) {
                if (raw) |pointer| {
                    const header: *Header = @ptrCast(@alignCast(pointer));
                    if (locate(header)) |ptr| return .{ .ptr = ptr, .header = header };
                }
            }
            return env.throw(.type_error, "expected an instance of {s}", .{displayName(env)});
        }

        /// Moves a native value into a new JS instance of the class.
        pub fn wrapNew(env: Env, value: T) Error!c.napi_value {
            // Until the box holds it, a failure releases the value (its
            // `deinit`): a conversion consumes its value (1.23).
            var boxed = false;
            errdefer if (!boxed) discardValue(env, value);
            const data = try env.instanceData();
            const ref = data.findConstructor(id) orelse
                return env.throw(.@"error", "class {s} is not exported by this module", .{displayName(env)});
            var ctor: c.napi_value = null;
            try env.check(c.napi_get_reference_value(env.raw, ref, &ctor));

            const box = try config.allocator.create(Box);
            boxed = true;
            box.* = .{ .header = .{ .info = &info }, .value = value };
            data.pending_native = box;
            var instance: c.napi_value = null;
            const status = c.napi_new_instance(env.raw, ctor, 0, null, &instance);
            if (data.pending_native != null) {
                // The constructor never adopted the value.
                data.pending_native = null;
                destroy(env, box);
            }
            try env.check(status);
            return instance;
        }

        /// The JS object that wraps `ptr`, for returning an existing
        /// instance (e.g. `return self;` for chaining).
        pub fn existing(env: Env, ptr: *const T) Error!c.napi_value {
            const data = try env.instanceData();
            if (data.instances.get(@intFromPtr(ptr))) |ref| {
                var result: c.napi_value = null;
                try env.check(c.napi_get_reference_value(env.raw, ref, &result));
                if (result != null) return result;
            }
            return env.throw(.@"error", "the returned *{s} is not a live JS instance; return the struct by value to create one", .{displayName(env)});
        }

        /// Every address under which this box can be looked up: the value
        /// itself and each embedded base.
        fn forEachAddress(box: *Box, context: anytype, comptime visit: fn (@TypeOf(context), usize) void) void {
            var current: ?*const ClassInfo = &info;
            var address = @intFromPtr(&box.value);
            while (current) |class_info| : (current = class_info.parent) {
                visit(context, address);
                address += class_info.parent_offset;
            }
        }

        fn destroy(env: Env, box: *Box) void {
            deinitValue(T, env, &box.value);
            config.allocator.destroy(box);
        }

        /// The iteration state of this generator class in the box of
        /// `header`, an instance of this class or of one derived from it
        /// (1.12; found through the class info since 1.15: a derived
        /// class's box has another layout).
        pub fn generatorState(header: *Header) *generator.State(T) {
            comptime std.debug.assert(generator.flavorOf(T) != null);
            if (header.info == &info) {
                const box: *Box = @alignCast(@fieldParentPtr("header", header));
                return &box.gen.own;
            }
            for (header.info.generators) |slot| {
                if (slot.info == &info) return @ptrFromInt(@intFromPtr(header) +% @as(usize, @bitCast(slot.delta)));
            }
            unreachable; // (every class derived from this one has a slot for it)
        }

        /// Drops a hold on the box (`ClassInfo.release`): the last one, of
        /// the collected JS object or of an async generator's engine whose
        /// last step is over, releases the value.
        fn releaseHold(env: Env, header: *Header) void {
            const box: *Box = @alignCast(@fieldParentPtr("header", header));
            box.holds -= 1;
            if (box.holds == 0) destroy(env, box);
        }

        /// Detaches the engines of the async generator classes in `O`'s
        /// part of the chain; each one holds the box until its last step
        /// is over.
        fn detachEngines(env: Env, box: *Box, comptime O: type, states: *generator.States(O)) void {
            if (comptime generator.flavorOf(O) == .async) {
                if (states.own.engine) |engine| {
                    box.holds += 1;
                    generator.AsyncEngine(O).detach(env, engine);
                }
            }
            if (comptime baseOf(O)) |B| detachEngines(env, box, B, &states.base);
        }

        /// Releases a value that was never wrapped (an `Async` result
        /// whose task was aborted, 1.13): its `deinit`, as a collection
        /// would.
        pub fn discardValue(env: Env, value: T) void {
            var copy = value;
            deinitValue(T, env, &copy);
        }

        /// Runs the most derived `deinit` there is: a class without one
        /// falls back to its base's.
        fn deinitValue(comptime O: type, env: Env, ptr: *O) void {
            if (@hasDecl(O, "deinit")) {
                if (@typeInfo(@TypeOf(O.deinit)).@"fn".param_types.len == 2) ptr.deinit(env) else ptr.deinit();
            } else if (baseOf(O)) |B| {
                deinitValue(B, env, &@field(ptr, baseFieldName(O, B)));
            }
        }

        fn finalize(raw_env: c.napi_env, raw: ?*anyopaque, hint: ?*anyopaque) callconv(.c) void {
            const env: Env = .{ .raw = raw_env };
            const header: *Header = @ptrCast(@alignCast(raw.?));
            const box: *Box = @alignCast(@fieldParentPtr("header", header));
            const data: *@import("../core/env.zig").InstanceData = @ptrCast(@alignCast(hint.?));
            const self_ref = data.instances.get(@intFromPtr(&box.value));
            forEachAddress(box, data, struct {
                fn remove(d: *@import("../core/env.zig").InstanceData, address: usize) void {
                    _ = d.instances.remove(address);
                }
            }.remove);
            if (self_ref) |ref| _ = c.napi_delete_reference(raw_env, ref);
            if (has_async) {
                // A step may still use the value: the last engine to be
                // done with it releases it.
                box.holds = 1;
                detachEngines(env, box, T, &box.gen);
                return releaseHold(env, header);
            }
            destroy(env, box);
        }

        fn construct(raw_env: c.napi_env, cb_info: c.napi_callback_info) callconv(.c) c.napi_value {
            const env: Env = .{ .raw = raw_env };
            return constructInner(env, cb_info) catch |err| {
                env.throwZigError(err);
                return null;
            };
        }

        fn constructInner(env: Env, cb_info: c.napi_callback_info) anyerror!c.napi_value {
            var new_target: c.napi_value = null;
            try env.check(c.napi_get_new_target(env.raw, cb_info, &new_target));
            // (Deno reports `undefined` rather than no value for a plain call.)
            if (new_target == null or try env.typeOf(new_target) == .undefined) {
                return env.throw(.type_error, "Class constructor {s} cannot be invoked without 'new'", .{displayName(env)});
            }

            const data = try env.instanceData();
            const box: *Box = if (data.pending_native) |pending| blk: {
                data.pending_native = null;
                break :blk @ptrCast(@alignCast(pending));
            } else if (comptime isFactoryOnly(T)) {
                return env.throw(.type_error, "{s} cannot be constructed with 'new': its instances come from the addon", .{displayName(env)});
            } else blk: {
                var arena: ArenaAllocator = .init(config.allocator);
                defer arena.deinit();
                const value: T = try initValue(env, cb_info, arena.allocator());
                const box = try config.allocator.create(Box);
                box.* = .{ .header = .{ .info = &info }, .value = value };
                break :blk box;
            };
            var adopted = false;
            errdefer if (!adopted) destroy(env, box);

            var this: c.napi_value = null;
            try env.check(c.napi_get_cb_info(env.raw, cb_info, null, null, &this, null));

            // Reserve the lookup entries first so that nothing can fail
            // after the JS object owns the box.
            var count: u32 = 0;
            forEachAddress(box, &count, struct {
                fn add(n: *u32, _: usize) void {
                    n.* += 1;
                }
            }.add);
            try data.instances.ensureUnusedCapacity(config.allocator, count);
            var self_ref: c.napi_ref = null;
            try env.check(c.napi_create_reference(env.raw, this, 0, &self_ref));
            errdefer if (!adopted) {
                _ = c.napi_delete_reference(env.raw, self_ref);
            };
            try env.check(c.napi_type_tag_object(env.raw, this, &box_tag));
            try env.check(c.napi_wrap(env.raw, this, &box.header, &finalize, data, null));
            adopted = true;

            const Registrar = struct { data: *@import("../core/env.zig").InstanceData, ref: c.napi_ref };
            forEachAddress(box, Registrar{ .data = data, .ref = self_ref }, struct {
                fn add(r: Registrar, address: usize) void {
                    r.data.instances.putAssumeCapacity(address, r.ref);
                }
            }.add);
            return this;
        }

        fn initValue(env: Env, cb_info: c.napi_callback_info, arena: std.mem.Allocator) anyerror!T {
            if (@hasDecl(T, "init")) {
                if (function.Payload(@TypeOf(T.init)) != T) {
                    @compileError("napi: " ++ @typeName(T) ++ ".init must return " ++ @typeName(T) ++ " or !" ++ @typeName(T));
                }
                return function.invoke(T.init, null, env, cb_info, arena);
            }
            // No `init`: `new T({ field: value, ... })`.
            var argv: [1]c.napi_value = undefined;
            var argc: usize = 1;
            try env.check(c.napi_get_cb_info(env.raw, cb_info, &argc, &argv, null, null));
            const source = if (try env.typeOf(argv[0]) == .undefined) try env.createObject() else argv[0];
            return convert.objectFromJs(T, env, source, arena);
        }
    };
}

/// `Symbol[name]`, or an `Error` "Symbol.<name> is not available in this
/// runtime" (a member is never keyed by anything else instead).
fn wellKnownSymbol(env: Env, which: WellKnown) Error!c.napi_value {
    const symbol_ctor = try globalSymbol(env, which.propertyName());
    var result: c.napi_value = null;
    try env.check(c.napi_get_named_property(env.raw, symbol_ctor, which.propertyName().ptr, &result));
    if (try env.typeOf(result) != .symbol) return unavailable(env, which.propertyName());
    return result;
}

/// `Symbol.for(key)`.
fn registeredSymbol(env: Env, key: []const u8) Error!c.napi_value {
    const symbol_ctor = try globalSymbol(env, "for");
    var registry: c.napi_value = null;
    try env.check(c.napi_get_named_property(env.raw, symbol_ctor, "for", &registry));
    if (try env.typeOf(registry) != .function) return unavailable(env, "for");
    var result: c.napi_value = null;
    try env.check(c.napi_call_function(env.raw, symbol_ctor, registry, 1, &[_]c.napi_value{try env.createString(key)}, &result));
    if (try env.typeOf(result) != .symbol) return unavailable(env, "for");
    return result;
}

fn globalSymbol(env: Env, member: []const u8) Error!c.napi_value {
    var symbol_ctor: c.napi_value = null;
    try env.check(c.napi_get_named_property(env.raw, try env.getGlobal(), "Symbol", &symbol_ctor));
    const kind = try env.typeOf(symbol_ctor);
    if (kind != .function and kind != .object) return unavailable(env, member);
    return symbol_ctor;
}

fn unavailable(env: Env, member: []const u8) error{PendingException} {
    return env.throw(.@"error", "Symbol.{s} is not available in this runtime", .{member});
}

fn FieldAccessor(comptime O: type, comptime field: []const u8) type {
    return struct {
        fn get(raw_env: c.napi_env, cb_info: c.napi_callback_info) callconv(.c) c.napi_value {
            const env: Env = .{ .raw = raw_env };
            var this: c.napi_value = null;
            if (c.napi_get_cb_info(raw_env, cb_info, null, null, &this, null) != .ok) return null;
            const self = Class(O).unwrapThis(.accessor, env, this) catch return null;
            return convert.toJs(env, @field(self, field)) catch |err| {
                env.throwZigError(err);
                return null;
            };
        }

        fn set(raw_env: c.napi_env, cb_info: c.napi_callback_info) callconv(.c) c.napi_value {
            const env: Env = .{ .raw = raw_env };
            var this: c.napi_value = null;
            var argv: [1]c.napi_value = undefined;
            var argc: usize = 1;
            if (c.napi_get_cb_info(raw_env, cb_info, &argc, &argv, &this, null) != .ok) return null;
            const self = Class(O).unwrapThis(.accessor, env, this) catch return null;
            // Only pointer-free field types get a setter, so no
            // allocation can happen here.
            @field(self, field) = convert.fromJs(@FieldType(O, field), env, argv[0], config.allocator) catch return null;
            return null;
        }
    };
}

/// A strong reference to a class instance: keeps the JS object (and so the
/// native struct) alive while Zig holds on to it, e.g. in a field of another
/// class. Release it with `deinit(env)` - a class `deinit` may take a
/// `napi.Env` for exactly this purpose.
pub fn Reference(comptime T: type) type {
    return struct {
        ptr: *T,
        ref: c.napi_ref,

        const Self = @This();
        pub const napi_ts = .{ .type = T };

        /// Converting from JS never allocates (see `napi.Function.call`).
        pub const napi_no_arena = true;

        pub fn fromNapi(env: Env, raw: c.napi_value, _: std.mem.Allocator) Error!Self {
            const ptr = try Class(T).unwrap(env, raw);
            var ref: c.napi_ref = null;
            try env.check(c.napi_create_reference(env.raw, raw, 1, &ref));
            return .{ .ptr = ptr, .ref = ref };
        }

        /// The JS object.
        pub fn toNapi(self: Self, env: Env) Error!c.napi_value {
            var result: c.napi_value = null;
            try env.check(c.napi_get_reference_value(env.raw, self.ref, &result));
            return result;
        }

        pub fn deinit(self: Self, env: Env) void {
            _ = c.napi_delete_reference(env.raw, self.ref);
        }

        pub fn napiAbandon(self: Self, env: Env) void {
            self.deinit(env);
        }
    };
}
