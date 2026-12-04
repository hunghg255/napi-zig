# Zig toolchain notes

Three traps of the Zig toolchain (0.17), met porting `@napi-rs/image` to
napi-zig. They are not napi-zig's to fix, but an addon built with it meets
them, mostly as results that differ from another build's or as failures on
one platform only.

## compiler_rt's math functions can replace glibc's

Zig's compiler_rt
defines weak `sinf`, `sin`, `cos`, `expf`, `exp`, `round`, ... (from
musl). They stay out of the link until something pulls compiler_rt's
objects in: any 128-bit integer division (`__udivti3`, `__divti3`: `u128 /
u128`, `@divTrunc` or `%` on `i128`), or on aarch64 libc++'s `long double`
code (`__lttf2` and the other 128-bit float helpers). Then those local
definitions win over glibc's inside the addon - for Zig's `@sin` /
`@exp` / `@round` too, which call libm - and results change in the last
bit for some inputs (about 0.1% of them on aarch64 in the image port,
enough to move a resized pixel by 1). Only Linux with glibc is affected:
on macOS, Windows and musl the builtins already call the C library, or
compiler_rt's is the C library's. What to do: avoid 128-bit division
(divide in 64 bits when both operands fit, or a shift-and-subtract loop),
and where results must match glibc bit for bit, look the function up at
run time - `std.c.dlsym(null, "sinf")` (`RTLD_DEFAULT`: compiler_rt's
copy is not in the dynamic symbol table) - and call it through a pointer.

## `@alignOf(std.c.max_align_t)` is 8 on some 64-bit targets

Zig derives
it from `long double`, which is a `double` on aarch64-macos and on
aarch64- and x86_64-windows-msvc, so it is 8 there, while `malloc`
returns 16-byte aligned blocks (as on every other 64-bit target). An
allocator over `malloc` that trusts it as the alignment `malloc`
guarantees sends 16-byte requests (`u128`, `i128`, `@Vector`s, C++
`alignas(16)`) down its "larger alignment" path - and where it has none
(Windows: no `posix_memalign`, and `_aligned_malloc` needs its own free)
they fail as `OutOfMemory`, on those targets only. Use 16 on 64-bit
targets (`@max(@alignOf(std.c.max_align_t), 16)`), or `std.heap.c_allocator`
/ `napi.allocator`, which handle any alignment.

## `-m<feature>` C flags do not override the target's features

Zig hands
clang the target CPU's whole feature set explicitly (`baseline` unless the
target says otherwise), and `-mavx2`, `-msse4.1`, ... in
`addCSourceFiles(.flags)` do not override it when cross-compiling for a
baseline CPU: files meant for AVX2 are built without it, or the build fails
on their intrinsics. Pass the feature to clang's front end instead:
`"-Xclang", "-target-feature", "-Xclang", "+avx2"` (one pair per feature,
with the features it implies: `+sse4.1` needs `+sse2`, `+sse3`, `+ssse3`).
Per-function `__attribute__((target("avx2")))` in C works as usual. For
Zig code, which has no per-function target features, see the next
section.

## Runtime CPU dispatch (1.23, experimental)

An addon is built for its target's baseline CPU (SSE2 on x86_64) so that
it loads on every machine; AVX2 code has to be picked at run time, on
CPUs that have it. Zig 0.17 has no per-function target features, and a
module of the addon's compilation is compiled for the compilation's CPU
whatever its own `target` says (its `builtin.cpu` follows the module, so
`std.simd.suggestVectorLength` gives 8 lanes, but the machine code is
built without AVX2), so each CPU level must be a compilation of its own.
`addon.addCpuVariant(b, options)` (1.23, experimental) builds one: the
file again, as an object for another CPU of the addon's architecture,
linked into the addon. The file reads the variant's name from
`@import("cpu_variant").name` and exports its functions under names that
include it; the addon declares them `extern` and picks one.
[`examples/buffer`](https://github.com/hunghg255/napi-zig/tree/main/examples/buffer) does this for a dot product (`src/kernel.zig`):

```zig
// build.zig
const t = target.result;
_ = addon.addCpuVariant(b, .{ .name = "baseline", .root_source_file = b.path("src/kernel.zig"),
    .cpu = std.Target.Cpu.Model.baseline(t.cpu.arch, t.os) });
if (t.cpu.arch == .x86_64)
    _ = addon.addCpuVariant(b, .{ .name = "x86_64_v3", .root_source_file = b.path("src/kernel.zig"),
        .cpu = &std.Target.x86.cpu.x86_64_v3 });

// src/kernel.zig
const variant = @import("cpu_variant");
fn dot(a: [*]const f32, b: [*]const f32, len: usize) callconv(.c) f64 { ... }
comptime {
    @export(&dot, .{ .name = "dot_" ++ variant.name, .visibility = .hidden });
}

// src/lib.zig
extern fn dot_baseline(a: [*]const f32, b: [*]const f32, len: usize) f64;
const dot_x86_64_v3 = if (builtin.cpu.arch == .x86_64) struct {
    extern fn dot_x86_64_v3(a: [*]const f32, b: [*]const f32, len: usize) f64;
}.dot_x86_64_v3 else dot_baseline;
```

`options`: `name` (letters, digits, `_`), `root_source_file`, `cpu` (a
`std.Target.Cpu.Model`; null: the addon's own CPU - which is the build
machine's with `-Dcpu=native`, hence `Model.baseline` above),
`cpu_features_add`, `imports`. It returns the object's compile step, or
null - building nothing - when `cpu` is a CPU of another architecture.
The object has the addon's optimize mode and is position-independent. A
file can be built as any number of variants, but the addon cannot import
it (it imports `cpu_variant`, which only a variant has): code both use
goes in a third file, which each imports.

The check is the addon's: on x86_64 the example asks `cpuid` once (leaf 1
for FMA, MOVBE, F16C, AVX and OSXSAVE, `xgetbv` for the OS saving the YMM
registers, leaf 7 for AVX2, BMI1 and BMI2, leaf 0x80000001 for LZCNT) and
keeps the answer - in a virtual machine each `cpuid` traps to the
hypervisor (about 40 us). On aarch64 NEON is the baseline already;
`getauxval(AT_HWCAP)` (Linux) or `sysctlbyname("hw.optional.arm.FEAT_...")`
(macOS) tell the extensions above it. napi-zig has no runtime helper for
it: `std.zig.system`'s detection is not public in Zig 0.17, and which
levels are worth building is the addon's choice. Measured in
[`bench/README.md`](https://github.com/hunghg255/napi-zig/blob/main/bench/README.md#runtime-cpu-dispatch) (`zig build bench-cpu-dispatch`): 1.2-1.3x for the
dot product while the data is in the caches.
