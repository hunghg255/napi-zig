//! The public build API: `addAddon` turns a Zig root file into a Node.js
//! addon (`<name>.node`) plus its TypeScript declarations.
//!
//! This file is re-exported by the package's `build.zig`, so consumers
//! reach it as `@import("napi").addAddon`.

const std = @import("std");

pub const default_napi_version = 8;

pub const AddonOptions = struct {
    /// Output is `<name>.node`.
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    /// The napi-zig package: `b.dependency("napi", .{})`.
    napi: *std.Build.Dependency,
    /// Extra modules importable from the addon.
    imports: []const std.Build.Module.Import = &.{},
    /// File name of the generated TypeScript declarations; null disables
    /// generation. The declarations describe the addon as built for `target`.
    dts: ?[]const u8 = "index.d.ts",
    /// Node-API version the addon declares to Node.js.
    napi_version: i32 = default_napi_version,
    /// How the addon finds the Node-API functions of the process that loads it.
    host_binding: HostBinding = .import,
    /// Dynamic host binding only. `.scan` is a testing aid.
    host_lookup: HostLookup = .auto,
    /// Import binding only: resolve each Node-API function from the host
    /// process on its first call instead of having the loader bind it.
    /// Always the case on Windows (see `HostBinding.import`); elsewhere a
    /// testing aid that runs the Windows code path on any platform.
    delay_load: bool = false,
    /// Defaults to true everywhere except Windows (and threaded wasm,
    /// which has no libc: always false there). Threads created by an
    /// addon must be libc threads to coexist with Node.js.
    /// On Windows, where napi-zig itself needs no libc, the default leaves
    /// it to the addon (1.23): libc is linked when a module or library of
    /// the addon links it - a static library of C code built with
    /// `.link_libc = true`, say - and not otherwise; before, the default
    /// was `false`, which made such a build fail until the addon set
    /// `.link_libc = true` itself. `false` still forbids it.
    link_libc: ?bool = null,
    /// Threaded WebAssembly only (shared memory must declare its bounds):
    /// initial and maximum memory size in bytes, multiples of 64 KiB.
    wasm_initial_memory: u64 = 32 << 20,
    wasm_max_memory: u64 = 1 << 30,
    /// Defaults to stripping debug info in fast and small release modes.
    strip: ?bool = null,
};

pub const HostBinding = enum {
    /// Import the functions by name; the OS loader binds them. On Windows,
    /// where an import names its DLL, they are delay-loaded instead: each
    /// is resolved on its first call from the process's own executable
    /// (`node.exe`, `bun.exe`, `deno.exe`, ...) or `node.dll` /
    /// `libnode.dll` - what node-gyp's delay-load hook does - so the addon
    /// imports nothing from its host and loads under any of them.
    import,
    /// Look the functions up in the running process when the addon is
    /// loaded. Works with any host executable name (Electron, renamed or
    /// embedded Node.js) and needs no import library - the equivalent of
    /// node-gyp's Windows delay-load hook, on every platform.
    dynamic,
};

pub const HostLookup = enum {
    /// Windows: the executable, then `node.dll` / `libnode.dll`, then every
    /// loaded module. Elsewhere: the process's global symbol scope.
    auto,
    /// Skip the well-known locations and scan the loaded modules right
    /// away. Only useful to test that fallback on an ordinary Node.js.
    scan,
};

pub const Addon = struct {
    name: []const u8,
    /// The shared library compile step.
    lib: *std.Build.Step.Compile,
    /// The addon's root module, e.g. to add more imports.
    module: *std.Build.Module,
    /// The `napi` module the addon imports.
    napi_module: *std.Build.Module,
    /// `<name>.node`
    node_file: std.Build.LazyPath,
    node_file_name: []const u8,
    /// Generated declarations, if enabled.
    dts_file: ?std.Build.LazyPath,
    dts_file_name: ?[]const u8,
    /// The step that writes the declarations, if enabled. It also stops
    /// the build when the root file does not call `napi.module(@This())`.
    dts_step: ?*std.Build.Step.Run = null,

    /// Installs `<name>.node` (and the `.d.ts`) into the root of the install
    /// prefix (`zig-out/`) as part of the default install step.
    pub fn install(addon: *const Addon, b: *std.Build) void {
        addon.installTo(b, b.getInstallStep(), .prefix);
    }

    /// Installs the outputs into `dir` when `step` runs.
    pub fn installTo(addon: *const Addon, b: *std.Build, step: *std.Build.Step, dir: std.Build.InstallDir) void {
        step.dependOn(&b.addInstallFileWithDir(addon.node_file, dir, addon.node_file_name).step);
        if (addon.dts_file) |dts| {
            step.dependOn(&b.addInstallFileWithDir(dts, dir, addon.dts_file_name.?).step);
        }
    }

    /// Experimental (1.23): builds `options.root_source_file` once more,
    /// as a compilation of its own for another CPU of the addon's
    /// architecture, and links the object into the addon - the build half
    /// of runtime CPU dispatch (docs/API.md, "Runtime CPU dispatch").
    ///
    /// Zig 0.17 has no per-function target features, and a module of the
    /// addon's compilation is compiled for the compilation's CPU whatever
    /// its own `target` says (its `builtin.cpu` follows the module, its
    /// machine code does not), so code for another CPU must be a separate
    /// compilation. The file sees `@import("cpu_variant").name` (the
    /// variant's name) and exports its functions under names that include
    /// it - `@export(&sum, .{ .name = "sum_" ++ variant.name, .visibility
    /// = .hidden })` - which the addon declares `extern` and picks between
    /// at run time. A file can be a variant any number of times, but not
    /// also a module of the addon (Zig refuses a file in two modules).
    ///
    /// Returns null, building nothing, when `options.cpu` is a CPU of
    /// another architecture (an x86_64 level in an aarch64 build): the
    /// addon must then not reference the variant's symbols.
    pub fn addCpuVariant(addon: *const Addon, b: *std.Build, options: CpuVariantOptions) ?*std.Build.Step.Compile {
        const target = addon.module.resolved_target.?;
        var query = target.query;
        if (options.cpu) |model| {
            const known = for (target.result.cpu.arch.allCpuModels()) |m| {
                if (m == model) break true;
            } else false;
            if (!known) return null;
            query.cpu_model = .{ .explicit = model };
        }
        query.cpu_features_add.addFeatureSet(options.cpu_features_add);
        const variant = b.addOptions();
        variant.addOption([]const u8, "name", options.name);
        const module = b.createModule(.{
            .root_source_file = options.root_source_file,
            .target = b.resolveTargetQuery(query),
            .optimize = addon.module.optimize,
            .single_threaded = addon.module.single_threaded,
            .strip = addon.module.strip,
            // Linked into a shared library.
            .pic = true,
            .imports = options.imports,
        });
        module.addImport("cpu_variant", variant.createModule());
        const object = b.addObject(.{ .name = b.fmt("{s}-{s}", .{ addon.name, options.name }), .root_module = module });
        addon.module.addObject(object);
        return object;
    }
};

/// Options of `Addon.addCpuVariant` (experimental, 1.23).
pub const CpuVariantOptions = struct {
    /// Tells the variants apart: `@import("cpu_variant").name` in the file,
    /// and part of the object's name. Letters, digits and `_`.
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    /// The CPU to build for, e.g. `&std.Target.x86.cpu.x86_64_v3`; null
    /// keeps the addon's (with `cpu_features_add` on top).
    cpu: ?*const std.Target.Cpu.Model = null,
    /// Features to add to the CPU's.
    cpu_features_add: std.Target.Cpu.Feature.Set = .empty,
    /// Modules the file imports.
    imports: []const std.Build.Module.Import = &.{},
};

/// Builds a Node.js addon from a Zig root file.
pub fn addAddon(b: *std.Build, options: AddonOptions) *Addon {
    return addAddonFrom(b, options.napi.builder, options);
}

/// `addAddon` with the napi-zig package given as a builder instead of a
/// dependency (the repository's own build has no dependency on itself).
pub fn addAddonFrom(b: *std.Build, napi_builder: *std.Build, options: AddonOptions) *Addon {
    const os = options.target.result.os.tag;

    const dynamic_host = options.host_binding == .dynamic and !options.target.result.cpu.arch.isWasm();
    const napi_module = createNapiModule(b, napi_builder, .{
        .typegen = false,
        .napi_version = options.napi_version,
        .dynamic_host = dynamic_host,
        .dynamic_host_scan = options.host_lookup == .scan,
        .delay_load = options.delay_load,
        .image_name = options.name,
    });
    const is_wasm = options.target.result.cpu.arch.isWasm();
    // WebAssembly with the `atomics` feature is the threaded flavour: it
    // uses `std.Thread` over wasi-threads, which Zig implements itself -
    // the bundled wasi-libc only has pthread stubs, so libc must stay out.
    const wasm_threads = is_wasm and std.Target.wasm.featureSetHas(options.target.result.cpu.features, .atomics);
    const link_libc: ?bool = if (wasm_threads)
        false
    else if (dynamic_host and os != .windows)
        true // dlsym, used for dynamic binding, comes from libc
    else
        options.link_libc orelse if (os == .windows) null else true;
    const strip = options.strip orelse (options.optimize == .fast or options.optimize == .small);

    // `module` is the addon's own root file. It normally is the root of the
    // compilation too; the threaded wasm build wraps it (see
    // src/wasm_threads_root.zig).
    const module = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = options.target,
        .optimize = options.optimize,
        .single_threaded = if (is_wasm) !wasm_threads else null,
        .link_libc = link_libc,
        .strip = strip,
        .imports = options.imports,
    });
    module.addImport("napi", napi_module);
    // The raw bindings are importable on their own as well.
    module.addImport("napi-sys", napi_module.import_table.get("napi-sys").?);

    const root_module = if (wasm_threads) b.createModule(.{
        .root_source_file = napi_builder.path("src/wasm_threads_root.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .single_threaded = false,
        .link_libc = false,
        .strip = strip,
        .imports = &.{
            .{ .name = "napi", .module = napi_module },
            .{ .name = "addon", .module = module },
        },
    }) else module;

    const lib = if (is_wasm) wasm: {
        // Experimental: a WebAssembly module for emnapi-style runtimes. The
        // host supplies `napi_*` as imports and needs `malloc`/`free`.
        const exe = b.addExecutable(.{ .name = options.name, .root_module = root_module });
        exe.entry = .disabled;
        exe.rdynamic = true;
        exe.wasi_exec_model = .reactor;
        // Callbacks are called through the function table.
        exe.export_table = true;
        if (wasm_threads) {
            // Every thread is another instance of the module over one
            // shared memory, which the loader creates and passes in.
            exe.import_memory = true;
            exe.shared_memory = true;
            exe.initial_memory = options.wasm_initial_memory;
            exe.max_memory = options.wasm_max_memory;
            root_module.export_symbol_names = &.{ "malloc", "free", "wasi_thread_start" };
        } else {
            root_module.export_symbol_names = &.{ "malloc", "free" };
        }
        break :wasm exe;
    } else b.addLibrary(.{
        .linkage = .dynamic,
        .name = options.name,
        .root_module = module,
    });
    // `napi_*` symbols live in the host process (node) and are bound when
    // the addon is loaded: ELF allows them to stay undefined and Mach-O
    // needs `-undefined dynamic_lookup`.
    // (Windows needs nothing: there the functions are delay-loaded, or
    // looked up with dynamic binding; see src/sys/sys.zig.)
    lib.linker_allow_shlib_undefined = true;

    const node_file_name = b.fmt("{s}.{s}", .{ options.name, if (is_wasm) "wasm" else "node" });
    const addon = b.allocator.create(Addon) catch @panic("OOM");
    addon.* = .{
        .name = options.name,
        .lib = lib,
        .module = module,
        .napi_module = napi_module,
        // Node.js picks the loader by extension, so give the library its
        // `.node` name already inside the cache.
        .node_file = b.addWriteFiles().addCopyFile(lib.getEmittedBin(), node_file_name),
        .node_file_name = node_file_name,
        .dts_file = null,
        .dts_file_name = options.dts,
    };

    if (options.dts) |dts_name| {
        // The type model is computed for the *target* - signatures can
        // depend on it, and the root file need not compile for the host -
        // by compiling an object file that only contains the model (see
        // src/typegen/embed.zig). Nothing is linked or run for the target.
        // It imports the addon's own module (1.23; before, a copy made
        // here, without what was added to `addon.module` afterwards - a
        // `b.addTranslateC` import, include paths, C macros - so such an
        // addon failed to generate its declarations): embed.zig, as the
        // root, puts `napi` into typegen mode. The object goes into a static
        // library: as an object file alone, with the C sources and objects
        // of the addon's module linked into it, Zig 0.17.1 drops the Zig
        // code's own output for WebAssembly; an archive keeps each object
        // as it is, and the host tool finds the model in it.
        const typegen_napi = createNapiModule(b, napi_builder, .{ .typegen = true, .napi_version = options.napi_version });
        const model = b.addLibrary(.{
            .linkage = .static,
            .name = b.fmt("{s}-types", .{options.name}),
            // Zig 0.17.1's own x86_64 backend emits part of a large constant
            // as undefined bytes in object files; LLVM's output is intact.
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = napi_builder.path("src/typegen/embed.zig"),
                .target = options.target,
                .optimize = .debug,
                // `strip` and `single_threaded` as the addon's module, which
                // it imports: Zig 0.17.1 crashes compiling the async example
                // for threaded wasm with a stripped module under a root that
                // is not. (Threaded wasm has no std page allocator, which
                // even an object with only data in it references for panics:
                // embed.zig supplies napi-zig's, as wasm_threads_root.zig.)
                .strip = strip,
                .single_threaded = if (is_wasm) !wasm_threads else null,
                .link_libc = link_libc,
                .imports = &.{
                    .{ .name = "napi", .module = napi_module },
                    .{ .name = "addon", .module = module },
                },
            }),
        });

        // A host tool reads the model out of the object file and prints the
        // declarations, with parameter names and doc comments from the source.
        const writer = b.addExecutable(.{
            .name = "napi-typegen",
            .root_module = b.createModule(.{
                .root_source_file = napi_builder.path("src/typegen/main.zig"),
                .target = b.graph.host,
                .optimize = .debug,
                .imports = &.{.{ .name = "napi", .module = typegen_napi }},
            }),
        });
        const run = b.addRunArtifact(writer);
        addon.dts_file = run.addOutputFileArg(dts_name);
        addon.dts_step = run;
        run.addFileArg(model.getEmittedBin());
        run.addFileArg(options.root_source_file);
    }

    return addon;
}

pub const NapiModuleOptions = struct {
    typegen: bool,
    napi_version: i32,
    dynamic_host: bool = false,
    dynamic_host_scan: bool = false,
    delay_load: bool = false,
    /// What tells this addon's type tags from another napi-zig addon's
    /// (`napi.External`, iterators, streams; 1.13): the addon's name.
    image_name: []const u8 = "",
};

/// Creates one instance of the `napi` module (and the `napi-sys` module
/// under it) configured by `options`. Each addon gets its own instance
/// because the configuration is compiled in.
pub fn createNapiModule(b: *std.Build, napi_builder: *std.Build, options: NapiModuleOptions) *std.Build.Module {
    const build_options = b.addOptions();
    build_options.addOption(bool, "typegen", options.typegen);
    build_options.addOption(i32, "napi_version", options.napi_version);
    build_options.addOption(bool, "dynamic_host", options.dynamic_host);
    build_options.addOption(bool, "dynamic_host_scan", options.dynamic_host_scan);
    build_options.addOption(bool, "delay_load", options.delay_load);
    build_options.addOption(u64, "image_id", imageId(options.image_name));

    const options_module = build_options.createModule();

    const sys = b.createModule(.{ .root_source_file = napi_builder.path("src/sys/sys.zig") });
    sys.addImport("napi_build_options", options_module);

    const module = b.createModule(.{ .root_source_file = napi_builder.path("src/napi.zig") });
    module.addImport("napi_build_options", options_module);
    module.addImport("napi-sys", sys);
    return module;
}

/// The seed of an addon's type tags (1.13): a hash of its name, so that two
/// addons - even two builds of the same source under different names -
/// refuse each other's handles, while every build stays reproducible.
pub fn imageId(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6e6170692d696d67, name); // "napi-img"
}

/// Generates the import library that binds `napi_*` to `node.exe`, from the
/// vendored module definition file. napi-zig addons do not need it (see
/// `HostBinding.import`); it is for C code linked the traditional way,
/// such as the benchmarks' hand-written addon.
pub fn nodeImportLibrary(b: *std.Build, napi_builder: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const machine = switch (target.result.cpu.arch) {
        .x86_64 => "i386:x86-64",
        .x86 => "i386",
        .aarch64 => "arm64",
        .arm, .thumb => "arm",
        else => @panic("napi-zig: unsupported Windows architecture"),
    };
    const dlltool = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", machine, "-D", "node.exe", "-d" });
    dlltool.addFileArg(napi_builder.path("vendor/node-api-headers/def/node.def"));
    dlltool.addArg("-l");
    return dlltool.addOutputFileArg("node.lib");
}
