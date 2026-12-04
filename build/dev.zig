//! Build steps for developing napi-zig itself: unit tests, compile-error
//! fixtures, the examples with their Node.js test suites, the WebAssembly
//! example and the benchmarks. None of this exists when napi-zig is used as
//! a dependency.

const std = @import("std");
const addon_api = @import("addon.zig");

const addAddonFrom = addon_api.addAddonFrom;

/// Examples built for the host and tested under Node.js, once with each
/// host binding.
const node_examples = [_][]const u8{ "basic", "class", "async", "buffer" };

pub fn addSteps(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, napi_module: *std.Build.Module) void {
    const unit_step = addUnitTests(b, target, optimize, napi_module);

    const example_step = b.step("example", "Build the examples into zig-out/examples/<name>");
    const dynamic_step = b.step("example-dynamic", "Build the examples with dynamic host binding into zig-out/examples-dynamic/<name>");
    const node_step = b.step("test-node", "Run the examples' Node.js test suites");
    const node_dynamic_step = b.step("test-node-dynamic", "Run the same suites against dynamically bound addons");
    // The same suites under the other runtimes that implement Node-API.
    // Not part of `test`: they need the runtime installed (skipped if not).
    const runtime_steps: RuntimeSteps = .{
        .bun = b.step("test-bun", "Run the examples' suites under Bun, native (both host bindings) and wasm (skips if bun is not installed)"),
        .deno = b.step("test-deno", "Run the examples' suites under Deno, native (both host bindings) and wasm (skips if deno is not installed)"),
    };
    b.getInstallStep().dependOn(example_step);

    // Import binding is delay-loaded on Windows (see src/sys/sys.zig), so
    // an import-bound addon loads under bun.exe and deno.exe like under
    // node.exe. Elsewhere the same code path is built as a third variant
    // (`delay_load`, a testing aid) so that it runs on every machine too.
    const Variant = struct { binding: addon_api.HostBinding, delay_load: bool = false, dir: []const u8 };
    const variants = [_]Variant{
        .{ .binding = .import, .dir = "examples" },
        .{ .binding = .dynamic, .dir = "examples-dynamic" },
        .{ .binding = .import, .delay_load = true, .dir = "examples-delay-load" },
    };
    // The basic example once more under another name (1.13): a second
    // napi-zig addon with the very same types, whose handles the suite
    // checks each build refuses (NAPI_ZIG_TWIN).
    const twin = addAddonFrom(b, b, .{
        .name = "basic_twin",
        .root_source_file = b.path("examples/basic/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .napi = undefined,
    });
    for (node_examples) |name| {
        for (variants) |variant| {
            if (variant.delay_load and target.result.os.tag == .windows) continue;
            const example = addAddonFrom(b, b, .{
                .name = name,
                .root_source_file = b.path(b.fmt("examples/{s}/src/lib.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .napi = undefined,
                .host_binding = variant.binding,
                .delay_load = variant.delay_load,
            });
            addExampleObjects(b, name, example);
            const dir = b.fmt("{s}/{s}", .{ variant.dir, name });
            example.installTo(b, if (variant.binding == .import) example_step else dynamic_step, .{ .custom = dir });
            const tests = nodeTests(b, b.fmt("examples/{s}/test", .{name}), example);
            (if (variant.binding == .import) node_step else node_dynamic_step).dependOn(&tests.step);
            const is_basic = std.mem.eql(u8, name, "basic");
            if (is_basic) tests.addPrefixedFileArg("--env=NAPI_ZIG_TWIN=", twin.node_file);
            inline for (.{ "bun", "deno" }) |runtime| {
                const runtime_tests = runtimeTests(b, runtime, b.fmt("examples/{s}/test", .{name}), example);
                if (is_basic) runtime_tests.addPrefixedFileArg("--env=NAPI_ZIG_TWIN=", twin.node_file);
                @field(runtime_steps, runtime).dependOn(&runtime_tests.step);
            }
        }
    }

    // The Electron example, with every host binding: dynamic (also once
    // finding Node-API through the module scan, the fallback for
    // embedders, which an ordinary node never needs), import - which on
    // Windows is delay-loaded, and so resolved from electron.exe inside
    // Electron - and, elsewhere, the delay-loaded build of the Windows code
    // path. Each runs the example's suite under Node.js, Bun and Deno, and
    // all but the scan build `test-electron`.
    const ElectronVariant = struct {
        binding: addon_api.HostBinding,
        lookup: addon_api.HostLookup = .auto,
        delay_load: bool = false,
        dir: []const u8,
        in_electron: bool = true,
    };
    const electron_variants = [_]ElectronVariant{
        .{ .binding = .dynamic, .dir = "examples-dynamic/electron" },
        .{ .binding = .dynamic, .lookup = .scan, .dir = "examples-dynamic/electron-scan", .in_electron = false },
        .{ .binding = .import, .dir = "examples/electron" },
        .{ .binding = .import, .delay_load = true, .dir = "examples-delay-load/electron" },
    };
    // Not part of `test`: it needs the `electron` package and, on Linux,
    // a display.
    const electron_run = b.addSystemCommand(&.{"node"});
    electron_run.addFileArg(b.path("tests/electron.mjs"));
    electron_run.has_side_effects = true;
    const electron_step = b.step("test-electron", "Load the Electron example, with every host binding, in a real Electron (npm install --no-save electron)");
    electron_step.dependOn(&electron_run.step);
    for (electron_variants) |variant| {
        if (variant.delay_load and target.result.os.tag == .windows) continue;
        const electron = addAddonFrom(b, b, .{
            .name = "electron",
            .root_source_file = b.path("examples/electron/src/lib.zig"),
            .target = target,
            .optimize = optimize,
            .napi = undefined,
            .host_binding = variant.binding,
            .host_lookup = variant.lookup,
            .delay_load = variant.delay_load,
        });
        // What `napi.sys.binding` will say (import is delay-loaded on Windows).
        const expected: []const u8 = if (variant.binding == .dynamic)
            "dynamic"
        else if (variant.delay_load or target.result.os.tag == .windows)
            "delay_load"
        else
            "import";
        electron.installTo(b, if (variant.binding == .import) example_step else dynamic_step, .{ .custom = variant.dir });
        const env: SuiteEnv = &.{b.fmt("NAPI_ZIG_EXPECT_BINDING={s}", .{expected})};
        const tests = nodeTestsWith(b, "examples/electron/test", electron, env);
        (if (variant.binding == .import) node_step else node_dynamic_step).dependOn(&tests.step);
        inline for (.{ "bun", "deno" }) |runtime| {
            @field(runtime_steps, runtime).dependOn(&runtimeTestsWith(b, runtime, "examples/electron/test", electron, env).step);
        }
        if (variant.in_electron) electron_run.addPrefixedFileArg(b.fmt("{s}=", .{expected}), electron.node_file);
    }

    addNapiRsCompat(b, target, optimize);

    const wasm_test_step = addWasm(b, runtime_steps);
    addBench(b, target);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(unit_step);
    test_step.dependOn(node_step);
    test_step.dependOn(node_dynamic_step);
    test_step.dependOn(wasm_test_step);
}

/// napi-rs's example test suites (copied, with an ava shim) against a
/// napi-zig implementation of the same JS API: see
/// examples/napi-rs-compat/README.md. Not part of `test`: the copied files
/// are TypeScript, run through Node.js's type stripping (Node.js >= 22.6;
/// the runner skips on older versions).
fn addNapiRsCompat(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    const compat = addAddonFrom(b, b, .{
        .name = "napi-rs-compat",
        .root_source_file = b.path("examples/napi-rs-compat/src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .napi = undefined,
    });
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg(b.path("examples/napi-rs-compat/harness/run.mjs"));
    run.addFileArg(compat.node_file);
    run.has_side_effects = true;
    const step = b.step("test-napi-rs-compat", "Run napi-rs's example test suites against examples/napi-rs-compat (Node.js >= 22.6)");
    step.dependOn(&run.step);
}

/// `NAME=value` for a suite, passed as `--env=NAME=value`. (Not with
/// `setEnvironmentVariable`: that snapshots the whole environment when the
/// build is configured, and the runners look up Bun and Deno in it.)
const SuiteEnv = []const []const u8;

/// `node tests/run.mjs [--env=...] <test-dir> <addon> [index.d.ts]`
fn nodeTests(b: *std.Build, test_dir: []const u8, example: *const addon_api.Addon) *std.Build.Step.Run {
    return nodeTestsWith(b, test_dir, example, &.{});
}

fn nodeTestsWith(b: *std.Build, test_dir: []const u8, example: *const addon_api.Addon, env: SuiteEnv) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg(b.path("tests/run.mjs"));
    for (env) |entry| run.addArg(b.fmt("--env={s}", .{entry}));
    run.addDirectoryArg(b.path(test_dir));
    run.addFileArg(example.node_file);
    if (example.dts_file) |dts| run.addFileArg(dts);
    run.has_side_effects = true;
    return run;
}

const RuntimeSteps = struct { bun: *std.Build.Step, deno: *std.Build.Step };

/// `node tests/runtime.mjs [--env=...] <bun|deno> <test-dir> <addon> [index.d.ts]`
fn runtimeTests(b: *std.Build, runtime: []const u8, test_dir: []const u8, example: *const addon_api.Addon) *std.Build.Step.Run {
    return runtimeTestsWith(b, runtime, test_dir, example, &.{});
}

fn runtimeTestsWith(b: *std.Build, runtime: []const u8, test_dir: []const u8, example: *const addon_api.Addon, env: SuiteEnv) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg(b.path("tests/runtime.mjs"));
    for (env) |entry| run.addArg(b.fmt("--env={s}", .{entry}));
    run.addArg(runtime);
    run.addDirectoryArg(b.path(test_dir));
    run.addFileArg(example.node_file);
    if (example.dts_file) |dts| run.addFileArg(dts);
    run.has_side_effects = true;
    return run;
}

/// Zig unit tests plus addons that must fail to compile with a given message.
fn addUnitTests(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, napi_module: *std.Build.Module) *std.Build.Step {
    const unit_step = b.step("test-unit", "Run the Zig unit tests and the compile-error fixtures");

    // The vendored module definition file, to check `src/sys/sys.zig` against.
    napi_module.addAnonymousImport("node_def", .{ .root_source_file = b.path("vendor/node-api-headers/def/node.def") });
    const unit_tests = b.addTest(.{ .root_module = napi_module });
    unit_step.dependOn(&b.addRunArtifact(unit_tests).step);
    // `napi-sys` is a module of its own, with its own tests. They look
    // Node-API up in the test runner (and find none), which takes `dlsym`
    // and so libc outside Windows.
    const sys_module = napi_module.import_table.get("napi-sys").?;
    const sys_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = sys_module.root_source_file,
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .windows,
        .imports = &.{.{ .name = "napi_build_options", .module = sys_module.import_table.get("napi_build_options").? }},
    }) });
    unit_step.dependOn(&b.addRunArtifact(sys_tests).step);

    // (The build system matches the expected text against the end of an error line.)
    const hint = " Use a supported type or napi.Value, or make the declaration non-pub.";
    const compile_error_cases = [_]struct { file: []const u8, expected: []const u8 }{
        .{
            .file = "bad_param.zig",
            .expected = "napi: function 'resize': parameter 2 ('[*]const u8'): '[*]const u8' cannot be converted from a JS value." ++ hint,
        },
        .{
            .file = "bad_return.zig",
            .expected = "napi: method 'Image.pixels': return type '[*]u8': '[*]u8' cannot be converted to a JS value." ++ hint,
        },
        .{
            .file = "bad_static_getter.zig",
            .expected = "napi: static getter 'Config.default_level' must take no JS arguments",
        },
        .{
            .file = "poll_transform.zig",
            .expected = "napi: poll_transform.Upper: steps that return napi.Poll need a napi.Sink or a concurrent duplex (pub const napi_duplex = .concurrent;)",
        },
        .{
            .file = "poll_iterator_without_waker.zig",
            .expected = "napi.AsyncIterator: poll_iterator_without_waker.Ticks.next returns napi.Poll, so it must take a napi.Waker (after the allocator, if any) to be woken with",
        },
        .{
            .file = "waker_without_poll.zig",
            .expected = "napi: waker_without_poll.Log.write takes a napi.Waker, so it must return napi.Poll(...) (.pending until woken)",
        },
        .{
            .file = "poll_close_value.zig",
            .expected = "napi: poll_close_value.Log.close must return napi.Poll(void)",
        },
        .{
            .file = "poll_without_waker.zig",
            .expected = "napi: poll_without_waker.Socket.next returns napi.Poll, so it must take a napi.Waker (after the allocator, if any) to be woken with",
        },
        .{
            .file = "poll_async_without_waker.zig",
            .expected = "napi.Async(u32): the work function returns napi.Poll, so it must take a napi.Waker to be woken with",
        },
        .{
            .file = "waker_async_without_poll.zig",
            .expected = "napi.Async(u32): the work function takes a napi.Waker, so it must return napi.Poll(u32) (.pending until woken)",
        },
        .{
            .file = "async_of_poll.zig",
            .expected = "napi.Async(napi.Poll(u32)): a task is typed by what it resolves with: a work function that returns napi.Poll(u32) makes a napi.Async(u32)",
        },
        .{
            .file = "unknown_member.zig",
            .expected = "napi: unknown_member.Box.napi_members.sise does not name a field, accessor or method of unknown_member.Box",
        },
        .{
            .file = "unknown_member_option.zig",
            .expected = "napi: unknown option .readonly in unknown_member_option.Box.napi_members.size (expected .symbol, .symbol_for, .name, .writable, .enumerable or .configurable)",
        },
        .{
            .file = "namespace_member_option.zig",
            .expected = "napi: napi_members of a namespace only takes .name (member 'hello' has .writable)",
        },
        .{
            .file = "union_flatten_payload.zig",
            .expected = "napi: union_flatten_payload.Shape is flattened (napi_union), so the payload of .circle must be a plain struct or void, not 'f64'",
        },
        .{
            .file = "union_tag_clash.zig",
            .expected = "napi: the payload of union_tag_clash.Message.note has a field 'type', the tag property of the flattened union (rename one with napi_union.tag or napi_members)",
        },
        .{
            .file = "object_member_option.zig",
            .expected = "napi: unknown option .symbol in object_member_option.Point.napi_members.x (a plain object's field takes .name, .writable, .enumerable or .configurable)",
        },
        .{
            .file = "unbound_property.zig",
            .expected = "napi: method is bound to a '*unbound_property.Scale', so its first parameter must be '*unbound_property.Scale' or '*const unbound_property.Scale'",
        },
        .{
            .file = "function_call_alloc.zig",
            .expected = "napi.Function: return type 'types.collections.Record(i32)' needs memory; use callAlloc(arena, args)" ++
                " (a type with its own fromNapi that never allocates can declare `pub const napi_no_arena = true;`)",
        },
        .{
            .file = "generator_extends_flavour.zig",
            .expected = "napi: generator_extends_flavour.Gen is a generator class (napi_iterator = .sync) but extends generator_extends_flavour.Base, a generator class of another flavour (.async)",
        },
        .{
            .file = "generator_extends_item.zig",
            .expected = "napi: generator_extends_item.Gen.next must yield u32 as generator_extends_item.Base, the generator class it extends",
        },
        .{
            .file = "generator_extends_method.zig",
            .expected = "napi: generator_extends_method.Plain.next would replace the iterator's next() inherited from the generator class generator_extends_method.Base; " ++
                "to iterate differently, make generator_extends_method.Plain a generator class (napi_iterator) with hooks of its own",
        },
        .{
            .file = "unexported_class.zig",
            .expected = "napi: function 'make': return type 'unexported_class.Hidden': 'unexported_class.Hidden' is a struct with methods, " ++
                "so it would be a class, but it is not a pub declaration of the addon root file." ++ hint,
        },
    };
    for (compile_error_cases) |case| {
        const bad = addAddonFrom(b, b, .{
            .name = std.fs.path.stem(case.file),
            .root_source_file = b.path(b.fmt("tests/compile_errors/{s}", .{case.file})),
            .target = target,
            .optimize = optimize,
            .napi = undefined,
            .dts = null,
        });
        bad.lib.expect_errors = .{ .contains = case.expected };
        unit_step.dependOn(&bad.lib.step);
    }
    // A root file without `napi.module(@This())` compiles, but would load
    // as "Module did not self-register": the `.d.ts` step stops the build
    // with the fix instead (#24).
    {
        const unregistered = addAddonFrom(b, b, .{
            .name = "missing_module",
            .root_source_file = b.path("tests/build_errors/missing_module.zig"),
            .target = target,
            .optimize = optimize,
            .napi = undefined,
        });
        const typegen_run = unregistered.dts_step.?;
        typegen_run.expectExitCode(1);
        typegen_run.addCheck(.{ .expect_stderr_match = "missing_module.zig does not register the addon: add" });
        typegen_run.addCheck(.{ .expect_stderr_match = "napi.module(@This());" });
        unit_step.dependOn(&typegen_run.step);
    }
    // Declarations are generated for the addon's target, not for the build
    // machine: a Windows-only root whose signatures differ between 32 and
    // 64 bits must yield the right `.d.ts` for each, from any host.
    const TargetCase = struct { arch: std.Target.Cpu.Arch, expected: []const []const u8 };
    const target_cases = [_]TargetCase{
        .{ .arch = .x86, .expected = &.{
            "export type Architecture = 'x86'",
            "export declare function currentProcess(): number",
            "export declare function closeHandle(handle: number): boolean",
        } },
        .{ .arch = .x86_64, .expected = &.{
            "export type Architecture = 'x64'",
            "export declare function currentProcess(): bigint",
            "export declare function closeHandle(handle: bigint): boolean",
        } },
    };
    for (target_cases) |case| {
        const windows_only = addAddonFrom(b, b, .{
            .name = b.fmt("typegen-target-{s}", .{@tagName(case.arch)}),
            .root_source_file = b.path("tests/typegen_target/lib.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = case.arch, .os_tag = .windows, .abi = .gnu }),
            .optimize = optimize,
            .napi = undefined,
        });
        const check = b.addCheckFile(windows_only.dts_file.?, .{ .expected_matches = case.expected });
        unit_step.dependOn(&check.step);
    }
    // An addon whose signatures come from C: a translated header and a C
    // macro, added to `addon.module` after `addAddon`. The declarations are
    // generated from that very module (1.23).
    {
        const with_c = addAddonFrom(b, b, .{
            .name = "typegen-c",
            .root_source_file = b.path("tests/typegen_c/lib.zig"),
            .target = target,
            .optimize = optimize,
            .napi = undefined,
        });
        const translated = b.addTranslateC(.{ .root_source_file = b.path("tests/typegen_c/answer.h"), .target = target, .optimize = optimize });
        translated.defineCMacro("ANSWER_BITS", "64");
        with_c.module.addImport("c", translated.createModule());
        with_c.module.addIncludePath(b.path("tests/typegen_c"));
        with_c.module.addCMacro("ANSWER_BITS", "64");
        with_c.module.addCSourceFile(.{ .file = b.path("tests/typegen_c/answer.c") });
        const check = b.addCheckFile(with_c.dts_file.?, .{ .expected_matches = &.{
            "/** The answer, from a C macro of the translated header. */\nexport declare const ANSWER: number\n",
            "export declare function twice(x: number | bigint): number\n",
            "export declare function bits(): number\n",
        } });
        unit_step.dependOn(&check.step);
        unit_step.dependOn(&with_c.lib.step);
    }
    addPeImportChecks(b, unit_step, optimize);
    return unit_step;
}

/// Windows addons, cross-compiled and inspected (not run): an import-bound
/// addon must not import anything from `node.exe` - its Node-API functions
/// are delay-loaded from whichever host loads it (see src/sys/sys.zig) -
/// and neither must a dynamically bound one. A C-style addon linked
/// against the `node.exe` import library is the control.
fn addPeImportChecks(b: *std.Build, unit_step: *std.Build.Step, optimize: std.builtin.Optimize) void {
    const checker = b.addExecutable(.{
        .name = "pe_imports",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pe_imports/main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = checker.root_module })).step);

    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64, .x86 }) |arch| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows, .abi = .gnu });
        inline for (.{ addon_api.HostBinding.import, addon_api.HostBinding.dynamic }) |binding| {
            const addon = addAddonFrom(b, b, .{
                .name = b.fmt("basic-{s}-{s}", .{ @tagName(arch), @tagName(binding) }),
                .root_source_file = b.path("examples/basic/src/lib.zig"),
                .target = target,
                .optimize = optimize,
                .napi = undefined,
                .dts = null,
                .host_binding = binding,
            });
            const check = b.addRunArtifact(checker);
            check.addFileArg(addon.node_file);
            check.addArgs(&.{ "--forbid", "node.exe", "--require", "kernel32.dll" });
            check.expectExitCode(0);
            unit_step.dependOn(&check.step);
        }

        const control_module = b.createModule(.{
            .root_source_file = b.path("tests/pe_imports/node_import.zig"),
            .target = target,
            .optimize = optimize,
        });
        control_module.addObjectFile(addon_api.nodeImportLibrary(b, b, target));
        const control = b.addLibrary(.{ .linkage = .dynamic, .name = b.fmt("node-import-{s}", .{@tagName(arch)}), .root_module = control_module });
        const check = b.addRunArtifact(checker);
        check.addFileArg(control.getEmittedBin());
        check.addArgs(&.{ "--require", "node.exe" });
        check.expectExitCode(0);
        unit_step.dependOn(&check.step);
    }
}

/// The WebAssembly example, run through emnapi when its runtime is
/// installed (`npm install` at the repository root).
fn addWasm(b: *std.Build, runtime_steps: RuntimeSteps) *std.Build.Step {
    const wasm = addAddonFrom(b, b, .{
        .name = "wasm",
        .root_source_file = b.path("examples/wasm/src/lib.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
        .optimize = .small,
        .napi = undefined,
    });
    const wasm_step = b.step("wasm", "Build the WebAssembly example into zig-out/examples/wasm");
    wasm.installTo(b, wasm_step, .{ .custom = "examples/wasm" });

    // The threaded flavour: Async and ThreadsafeFunction over wasi-threads.
    const threads = addAddonFrom(b, b, .{
        .name = "wasm-threads",
        .root_source_file = b.path("examples/wasm-threads/src/lib.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
            .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory }),
        }),
        .optimize = .small,
        .napi = undefined,
    });
    threads.installTo(b, wasm_step, .{ .custom = "examples/wasm-threads" });

    const wasm_test_step = b.step("test-wasm", "Run the WebAssembly examples, and the native examples' suites built for WebAssembly, under emnapi (skips if emnapi is not installed)");
    wasm_test_step.dependOn(&nodeTests(b, "examples/wasm/test", wasm).step);
    wasm_test_step.dependOn(&nodeTests(b, "examples/wasm-threads/test", threads).step);
    inline for (.{ "bun", "deno" }) |runtime| {
        @field(runtime_steps, runtime).dependOn(&runtimeTests(b, runtime, "examples/wasm/test", wasm).step);
        @field(runtime_steps, runtime).dependOn(&runtimeTests(b, runtime, "examples/wasm-threads/test", threads).step);
    }

    // The native examples' own suites against WebAssembly builds of the
    // same sources (their load.mjs loads a .wasm through the loader named
    // by NAPI_ZIG_WASM_LOADER): everything but threads single-threaded,
    // and the async example - Async, ThreadsafeFunction, streams - on the
    // threaded target. The examples and their .d.ts are built for wasm.
    const WasmSuite = struct { name: []const u8, threaded: bool };
    const wasm_suites = [_]WasmSuite{
        .{ .name = "basic", .threaded = false },
        .{ .name = "class", .threaded = false },
        .{ .name = "buffer", .threaded = false },
        .{ .name = "async", .threaded = true },
    };
    for (wasm_suites) |suite| {
        const example = addAddonFrom(b, b, .{
            .name = suite.name,
            .root_source_file = b.path(b.fmt("examples/{s}/src/lib.zig", .{suite.name})),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .wasi,
                .cpu_features_add = if (suite.threaded) std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory }) else .empty,
            }),
            .optimize = .small,
            .napi = undefined,
        });
        addExampleObjects(b, suite.name, example);
        example.installTo(b, wasm_step, .{ .custom = b.fmt("examples-wasm/{s}", .{suite.name}) });
        // (Resolved by load.mjs, relative to the example.)
        const loader = if (suite.threaded) "../wasm-threads/load.cjs" else "../wasm/load.cjs";
        const test_dir = b.fmt("examples/{s}/test", .{suite.name});
        const env: SuiteEnv = &.{b.fmt("NAPI_ZIG_WASM_LOADER={s}", .{loader})};
        wasm_test_step.dependOn(&nodeTestsWith(b, test_dir, example, env).step);
        inline for (.{ "bun", "deno" }) |runtime| {
            @field(runtime_steps, runtime).dependOn(&runtimeTestsWith(b, runtime, test_dir, example, env).step);
        }
    }

    // Both modules in headless Chromium, Firefox and WebKit (whichever
    // Playwright has installed; NAPI_ZIG_BROWSERS picks). Not part of
    // `test`: it needs the `playwright` package and browser downloads.
    const browser_run = b.addSystemCommand(&.{"node"});
    browser_run.addFileArg(b.path("tests/browser/run.mjs"));
    browser_run.addFileArg(wasm.node_file);
    browser_run.addFileArg(threads.node_file);
    browser_run.has_side_effects = true;
    const browser_step = b.step("test-browser", "Run the WebAssembly examples in headless Chromium, Firefox and WebKit (needs playwright)");
    browser_step.dependOn(&browser_run.step);

    // Both modules as npm packages (in a pnpm node_modules layout), in apps
    // built with Vite and Parcel (also their dev servers), webpack, Rollup
    // and esbuild, in the browsers Playwright has.
    // Not part of `test`: it needs `npm ci` in tests/bundlers and Playwright
    // (skipped without them unless NAPI_ZIG_REQUIRE_RUNTIME is set).
    const bundlers_run = b.addSystemCommand(&.{"node"});
    bundlers_run.addFileArg(b.path("tests/bundlers/run.mjs"));
    bundlers_run.addFileArg(wasm.node_file);
    bundlers_run.addFileArg(threads.node_file);
    bundlers_run.has_side_effects = true;
    const bundlers_step = b.step("test-bundlers", "Run the WebAssembly packages through Vite, webpack, Rollup, esbuild and Parcel in headless browsers (needs npm ci in tests/bundlers, playwright)");
    bundlers_step.dependOn(&bundlers_run.step);
    return wasm_test_step;
}

/// What an example's own build.zig adds to its addon besides the root file:
/// the buffer example's builds of its kernel for each CPU level (1.23).
fn addExampleObjects(b: *std.Build, name: []const u8, example: *addon_api.Addon) void {
    if (!std.mem.eql(u8, name, "buffer")) return;
    const kernel = b.path("examples/buffer/src/kernel.zig");
    const t = example.module.resolved_target.?.result;
    _ = example.addCpuVariant(b, .{ .name = "baseline", .root_source_file = kernel, .cpu = std.Target.Cpu.Model.baseline(t.cpu.arch, t.os) });
    if (t.cpu.arch == .x86_64)
        _ = example.addCpuVariant(b, .{ .name = "x86_64_v3", .root_source_file = kernel, .cpu = &std.Target.x86.cpu.x86_64_v3 });
}

/// napi-zig vs hand-written C against Node-API vs plain JS (and napi-rs,
/// if `cargo build --release` was run in bench/rs).
fn addBench(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const bench_zig = addAddonFrom(b, b, .{
        .name = "bench_zig",
        .root_source_file = b.path("bench/zig/lib.zig"),
        .target = target,
        .optimize = .fast,
        .napi = undefined,
        .dts = null,
    });
    const bench_c_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .strip = true });
    bench_c_module.addCSourceFile(.{ .file = b.path("bench/c/addon.c"), .flags = &.{"-DNAPI_VERSION=8"} });
    bench_c_module.addIncludePath(b.path("vendor/node-api-headers/include"));
    const bench_c = b.addLibrary(.{ .linkage = .dynamic, .name = "bench_c", .root_module = bench_c_module });
    bench_c.linker_allow_shlib_undefined = true;
    if (target.result.os.tag == .windows) bench_c_module.addObjectFile(addon_api.nodeImportLibrary(b, b, target));

    const bench_c_node = b.addWriteFiles().addCopyFile(bench_c.getEmittedBin(), "bench_c.node");

    // `zig build bench -- --json results.json --filter Async` passes the
    // arguments after `--` to the runner.
    const runners = [_]struct { step: []const u8, description: []const u8, runtime: ?[]const u8 }{
        .{ .step = "bench", .description = "Run the benchmarks under Node.js (build bench/rs with cargo first to include napi-rs)", .runtime = null },
        .{ .step = "bench-bun", .description = "Run the benchmarks under Bun (skips if bun is not installed)", .runtime = "bun" },
    };
    for (runners) |runner| {
        const run = b.addSystemCommand(&.{"node"});
        run.addFileArg(b.path("bench/run.mjs"));
        run.addArg("--zig");
        run.addFileArg(bench_zig.node_file);
        run.addArg("--c");
        run.addFileArg(bench_c_node);
        run.addArg("--rs-dir");
        run.addDirectoryArg(b.path("bench/rs"));
        run.addArgs(&.{ "--zig-version", @import("builtin").zig_version_string });
        if (runner.runtime) |runtime| run.addArgs(&.{ "--runtime", runtime });
        run.addPassthruArgs();
        run.has_side_effects = true;
        b.step(runner.step, runner.description).dependOn(&run.step);
    }

    // The memory one call takes to convert a large array (#36).
    const handles = b.addSystemCommand(&.{"node"});
    handles.addFileArg(b.path("bench/handles.mjs"));
    handles.addArg("--zig");
    handles.addFileArg(bench_zig.node_file);
    handles.addArg("--c");
    handles.addFileArg(bench_c_node);
    handles.addPassthruArgs();
    handles.has_side_effects = true;
    b.step("bench-handles", "Measure the peak memory of converting arrays of up to 4M elements (handle scopes)").dependOn(&handles.step);

    // Runtime CPU dispatch (1.23): the buffer example's kernel, built for
    // the architecture's baseline CPU and each level above it.
    const t = target.result;
    const dispatch_addon = addAddonFrom(b, b, .{
        .name = "buffer",
        .root_source_file = b.path("examples/buffer/src/lib.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = t.cpu.arch, .os_tag = t.os.tag, .abi = t.abi }),
        .optimize = .fast,
        .napi = undefined,
        .dts = null,
    });
    addExampleObjects(b, "buffer", dispatch_addon);
    const dispatch = b.addSystemCommand(&.{"node"});
    dispatch.addFileArg(b.path("bench/cpu-dispatch.mjs"));
    dispatch.addArg("--addon");
    dispatch.addFileArg(dispatch_addon.node_file);
    dispatch.addPassthruArgs();
    dispatch.has_side_effects = true;
    b.step("bench-cpu-dispatch", "Compare the buffer example's kernel built for each CPU level (runtime CPU dispatch)").dependOn(&dispatch.step);
}
