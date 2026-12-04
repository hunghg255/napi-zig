//! Module registration: exports `napi_register_module_v1` and registers
//! every pub declaration of the addon's root file.

const std = @import("std");
const c = @import("napi-sys");
const config = @import("../core/config.zig");
const convert = @import("../convert/convert.zig");
const function = @import("function.zig");
const class = @import("class.zig");
const step = @import("../async/step.zig");
const naming = @import("../core/naming.zig");
const Env = @import("../core/env.zig").Env;
const Error = @import("../core/env.zig").Error;
const Value = @import("../core/value.zig").Value;

/// Decl names with a meaning to napi-zig; never exported to JS.
pub fn isReservedDecl(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "napi_") or
        std.mem.eql(u8, name, "std_options") or
        std.mem.eql(u8, name, "panic") or
        std.mem.eql(u8, name, "main");
}

/// `enumeration`: a numeric enum (`napi_enum = .numeric`, 1.23), exported
/// as an object of its values.
pub const DeclKind = enum { function, class, constant, type_only, enumeration, namespace, skip };

/// Whether `T` is a namespace: a struct with `pub const napi_namespace`
/// (`true`, or a function that is the namespace object itself). (1.9)
pub fn isNamespace(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "napi_namespace");
}

/// The JS name of a function or namespace member `name` of `Scope`:
/// `napi_members = .{ .name = .{ .name = "js" } }` in a namespace, else the
/// usual mapping. (1.9)
pub fn memberJsName(comptime Scope: type, comptime name: []const u8) [:0]const u8 {
    if (isNamespace(Scope) and @hasDecl(Scope, "napi_members")) {
        const M = @TypeOf(Scope.napi_members);
        for (@typeInfo(M).@"struct".field_names) |member| {
            if (!@hasDecl(Scope, member)) @compileError("napi: napi_members of namespace '" ++ @typeName(Scope) ++ "' names '" ++ member ++ "', which is not one of its pub declarations");
            const opts = @field(Scope.napi_members, member);
            for (@typeInfo(@TypeOf(opts)).@"struct".field_names) |opt| {
                if (!std.mem.eql(u8, opt, "name")) @compileError("napi: napi_members of a namespace only takes .name (member '" ++ member ++ "' has ." ++ opt ++ ")");
            }
        }
        if (@hasField(M, name)) return @field(Scope.napi_members, name).name ++ "";
    }
    const D = @TypeOf(@field(Scope, name));
    return if (@typeInfo(D) == .@"fn") naming.jsName(name) else name ++ "";
}

/// How a pub decl of the root is exported. Shared with the `.d.ts` generator.
pub fn declKind(comptime Root: type, comptime name: []const u8) DeclKind {
    if (isReservedDecl(name)) return .skip;
    const D = @TypeOf(@field(Root, name));
    switch (@typeInfo(D)) {
        .@"fn" => |f| return if (f.is_generic) .skip else .function,
        .type => {
            const T = @field(Root, name);
            if (isNamespace(T)) return .namespace;
            return switch (@typeInfo(T)) {
                .@"struct" => |s| if (@hasDecl(T, "napi_typed"))
                    .type_only
                else if (class.isClass(T))
                    .class
                else if (s.field_names.len > 0 and !s.is_tuple and convert.structKind(T) == .object)
                    .type_only
                else
                    .skip,
                .@"enum" => if (convert.hasHook(T, "fromNapi") or convert.hasHook(T, "toNapi"))
                    .skip
                else if (convert.isNumericEnum(T))
                    .enumeration
                else
                    .type_only,
                .@"union" => |u| if (u.tag_type != null and !convert.hasHook(T, "fromNapi") and !convert.hasHook(T, "toNapi")) .type_only else .skip,
                else => .skip,
            };
        },
        else => return if (convert.isSupported(D)) .constant else .skip,
    }
}

/// Checks every exported member of a class, so that an unsupported type is
/// reported with the name of the method that uses it.
fn validateClass(comptime Root: type, comptime T: type) void {
    const type_name = convert.shortName(T);
    if (@hasDecl(T, "init")) function.validate("constructor '" ++ type_name ++ ".init'", @TypeOf(T.init), null, Root);
    for (class.staticAccessorNames(T)) |name| {
        const A = class.StaticAccessor(T, name);
        if (function.jsParamCount(@TypeOf(A.get), null) != 0) @compileError("napi: static getter '" ++ type_name ++ "." ++ name ++ "' must take no JS arguments");
        function.validate("static getter '" ++ type_name ++ "." ++ name ++ "'", @TypeOf(A.get), null, Root);
        if (A.has_set) {
            if (function.jsParamCount(@TypeOf(A.set), null) != 1) @compileError("napi: static setter '" ++ type_name ++ "." ++ name ++ "' must take one JS argument");
            function.validate("static setter '" ++ type_name ++ "." ++ name ++ "'", @TypeOf(A.set), null, Root);
        }
    }
    for (@typeInfo(T).@"struct".decl_names) |name| {
        if (class.memberKind(T, name) == .skip) continue;
        function.validate("method '" ++ type_name ++ "." ++ name ++ "'", @TypeOf(@field(T, name)), T, Root);
    }
    @import("generator.zig").validate(T, Root);
}

/// Dynamic host binding and delay loading (Windows import binding): makes
/// sure the functions registration itself
/// depends on were found, and says which one was not. (Functions used only
/// by individual features fail when called, with their own error.)
fn hostIsUsable(raw_env: c.napi_env) bool {
    const required = [_][:0]const u8{
        "napi_throw_error",           "napi_is_exception_pending", "napi_create_function",
        "napi_set_named_property",    "napi_get_cb_info",          "napi_define_class",
        "napi_create_string_utf8",    "napi_get_undefined",        "napi_typeof",
        "napi_get_instance_data",     "napi_set_instance_data",    "napi_create_reference",
        "napi_wrap",                  "napi_unwrap",               "napi_type_tag_object",
        "napi_check_object_type_tag",
    };
    const missing = c.firstMissing(&required) orelse return true;
    var buf: [256]u8 = undefined;
    if (c.hostSource() == .none) {
        // Nothing to throw with: the process has no Node-API at all.
        std.debug.print("napi-zig: this process does not export the Node-API functions (looked in the executable, " ++
            "node.dll, libnode.dll and every loaded module); the addon cannot be loaded here.\n", .{});
        return false;
    }
    const message = std.fmt.bufPrintSentinel(
        &buf,
        "napi-zig: the host does not provide the Node-API function '{s}' (found Node-API in: {s})",
        .{ missing, @tagName(c.hostSource()) },
        0,
    ) catch "napi-zig: the host lacks a required Node-API function";
    if (c.isAvailable("napi_throw_error")) {
        _ = c.napi_throw_error(raw_env, "ERR_NAPI_ZIG_HOST", message.ptr);
    } else {
        std.debug.print("{s}\n", .{message});
    }
    return false;
}

/// Whether the host rejects a foreign `this` before a class method's
/// callback runs, as V8 does for Node.js and Electron. Bun (JavaScriptCore),
/// Deno and emnapi do not, so napi-zig checks the receiver itself there.
fn hostChecksReceivers(env: Env) bool {
    if (@import("builtin").cpu.arch.isWasm()) return false;
    for ([_][:0]const u8{ "Bun", "Deno" }) |name| {
        if (hasGlobal(env, name) orelse true) return false;
    }
    return true;
}

/// Whether the global object has a property `name` (null: cannot tell).
fn hasGlobal(env: Env, name: [:0]const u8) ?bool {
    const global = env.getGlobal() catch return null;
    var has = false;
    if (c.napi_has_named_property(env.raw, global, name.ptr, &has) != .ok) return null;
    return has;
}

/// `malloc`/`free` over napi-zig's allocator, with the size kept in front of
/// each block.
const WasmHeap = struct {
    const header = 16;

    fn malloc(size: usize) callconv(.c) ?[*]u8 {
        const block = config.allocator.alignedAlloc(u8, .@"16", size + header) catch return null;
        @as(*usize, @ptrCast(block.ptr)).* = block.len;
        return block.ptr + header;
    }

    fn free(ptr: ?[*]u8) callconv(.c) void {
        const user = ptr orelse return;
        const base: [*]align(16) u8 = @alignCast(user - header);
        config.allocator.free(base[0..@as(*usize, @ptrCast(base)).*]);
    }
};

/// What `module` leaves in the typegen object file (see `module`).
pub const module_marker = "\x00napi-zig:typegen:module\x01";
const typegen_module_marker: [module_marker.len]u8 = module_marker.*;

/// Registers every pub decl of `Root` as a Node.js addon. Call it once from
/// the addon's root file:
///
///     comptime { napi.module(@This()); }
pub fn module(comptime Root: type) void {
    if (config.typegen) {
        // The object file that carries the type model records that the
        // root registers itself: the `.d.ts` writer stops the build when
        // it does not (#24), which Node.js would only report as "Module
        // did not self-register".
        @export(&typegen_module_marker, .{ .name = "napi_zig_typegen_module" });
        return;
    }

    const Registration = struct {
        fn register(raw_env: c.napi_env, exports: c.napi_value) callconv(.c) c.napi_value {
            c.bindHost();
            if (c.binding != .import and !hostIsUsable(raw_env)) return null;
            const env: Env = .{ .raw = raw_env };
            class.check_receivers.store(!hostChecksReceivers(env), .monotonic);
            // (Bun: the async lanes keep 1.20's settings; see `step.Lane`.)
            if (step.Lane.enabled and hasGlobal(env, "Bun") == true) step.Lane.under_bun.store(true, .monotonic);
            // napi-zig's per-env state from the start, rather than on first
            // use: it records the env's JS thread, which blocking waits
            // (`napi.Latch.wait`, `napi.Channel.sendWait`...) refuse to
            // block (1.16). Without it (a host that fails the call) they
            // just cannot tell.
            _ = env.instanceDataOrNull();
            populate(env, exports) catch |err| {
                env.throwZigError(err);
                return null;
            };
            if (@hasDecl(Root, "napi_init")) {
                initHook(env, exports) catch |err| {
                    env.throwZigError(err);
                    return null;
                };
            }
            return exports;
        }

        /// `pub fn napi_init(env: napi.Env, exports: napi.Value) !void` in
        /// the root runs once per env after the declarations are exported,
        /// to add what a declaration cannot say (a symbol-keyed export,
        /// values computed at load time). (1.10)
        fn initHook(env: Env, exports: c.napi_value) anyerror!void {
            const F = @TypeOf(Root.napi_init);
            const info = @typeInfo(F);
            if (info != .@"fn" or info.@"fn".param_types.len != 2 or info.@"fn".param_types[0] != Env or
                info.@"fn".param_types[1] != Value or function.Payload(F) != void)
            {
                @compileError("napi: napi_init must be `fn (napi.Env, napi.Value) void` or `!void` (the env and the exports object)");
            }
            const result = Root.napi_init(env, .{ .env = env, .raw = exports });
            if (@typeInfo(@TypeOf(result)) == .error_union) try result;
        }

        fn apiVersion() callconv(.c) i32 {
            return config.napi_version;
        }

        fn populate(env: Env, exports: c.napi_value) Error!void {
            @setEvalBranchQuota(1_000_000);
            try populateScope(env, Root, exports);
        }

        /// The pub decls of `Scope` (the root, or a namespace in it) as
        /// properties of `target`.
        fn populateScope(env: Env, comptime Scope: type, target: c.napi_value) Error!void {
            inline for (@typeInfo(Scope).@"struct".decl_names) |name| {
                const export_name = comptime memberJsName(Scope, name);
                const value: c.napi_value = switch (comptime declKind(Scope, name)) {
                    .skip, .type_only => continue,
                    .function => try makeFunction(env, export_name, @field(Scope, name)),
                    .class => blk: {
                        comptime validateClass(Root, @field(Scope, name));
                        break :blk try class.Class(@field(Scope, name)).defineIn(env, Scope);
                    },
                    .constant => try convert.toJs(env, @field(Scope, name)),
                    .enumeration => try enumObject(env, @field(Scope, name)),
                    .namespace => blk: {
                        const NS = @field(Scope, name);
                        // A namespace that is a function: its members are
                        // set on it.
                        const holder = if (comptime @typeInfo(@TypeOf(NS.napi_namespace)) == .@"fn")
                            try makeFunction(env, export_name, NS.napi_namespace)
                        else
                            try env.createObject();
                        try populateScope(env, NS, holder);
                        break :blk holder;
                    },
                };
                try env.check(c.napi_set_named_property(env.raw, target, export_name.ptr, value));
            }
        }

        /// A numeric enum as JS sees it (1.23): `{ Red: 0, Green: 1 }`,
        /// read-only enumerable properties named like the Zig fields, as
        /// napi-rs exports a `#[napi] enum`.
        fn enumObject(env: Env, comptime E: type) Error!c.napi_value {
            const e = @typeInfo(E).@"enum";
            const object = try env.createObject();
            var descs: [e.field_names.len]c.napi_property_descriptor = undefined;
            inline for (e.field_names, 0..) |field, i| {
                descs[i] = .{
                    .utf8name = field ++ "",
                    .value = try convert.toJs(env, @field(E, field)),
                    .attributes = c.napi_enumerable,
                };
            }
            if (descs.len != 0) try env.check(c.napi_define_properties(env.raw, object, descs.len, &descs));
            return object;
        }

        fn makeFunction(env: Env, comptime js_name: [:0]const u8, comptime func: anytype) Error!c.napi_value {
            comptime function.validate("function '" ++ js_name ++ "'", @TypeOf(func), null, Root);
            var result: c.napi_value = null;
            try env.check(c.napi_create_function(env.raw, js_name.ptr, js_name.len, function.callback(func, null), null, &result));
            return result;
        }
    };

    // emnapi (Node-API for WebAssembly) looks for its own entry point name.
    const is_wasm = @import("builtin").cpu.arch.isWasm();
    @export(&Registration.register, .{ .name = if (is_wasm) "napi_register_wasm_v1" else "napi_register_module_v1" });
    if (config.wasm_threads) {
        // The threaded build has no libc; emnapi still needs an allocator.
        @export(&WasmHeap.malloc, .{ .name = "malloc" });
        @export(&WasmHeap.free, .{ .name = "free" });
    }
    @export(&Registration.apiVersion, .{ .name = "node_api_module_get_api_version_v1" });
}
