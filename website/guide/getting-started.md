# Getting started

This page takes you from nothing to a published npm package with prebuilt
binaries for every platform. It takes about ten minutes, most of it
waiting for the first build.

## 1. Install the tools

| Tool | Version | Why |
| --- | --- | --- |
| [Zig](https://ziglang.org/download/) | **0.17** (0.17.1 recommended) | compiles the addon, for every target |
| [Node.js](https://nodejs.org) | **18.17** or later (20, 22 or 24 recommended) | runs the CLI and the tests |

Zig is a single archive: download it for your system from
[ziglang.org/download](https://ziglang.org/download/), unpack it and put the
directory on your `PATH` (package managers such as Homebrew, Scoop or
`pip install ziglang` work too, as long as they give you 0.17). Check:

```sh
zig version    # 0.17.1
node --version # v18.17.0 or later
```

You do **not** need Python, node-gyp, Visual Studio, Xcode or any C
compiler: Zig declares the Node-API ABI itself and ships the linkers for
every target.

## 2. Create a project

```sh
npx @hunghg255/napi-zig-cli new my-addon
cd my-addon
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.22.0
npm install
```

`zig fetch` adds the napi-zig Zig package to `build.zig.zon` (only Zig
knows its hash, so the CLI leaves that step to you). `npx napi-zig doctor`
then checks the setup - the Zig version against the one the package needs,
the dependency, the `napi` section of `package.json` - and says how to fix
what it finds. The project looks like this:

```
my-addon/
├── src/lib.zig            your addon
├── build.zig              napi.addAddon(...)
├── build.zig.zon          the napi dependency
├── index.js               loader: picks the binary for the platform
├── index.d.mts            types of index.mjs, the ES module entry that build writes
├── browser.mjs            entry for browsers and bundlers (WebAssembly)
├── test/                  node:test tests (require and import)
├── package.json           "napi": { "name", "targets" }, scripts
└── .github/workflows/ci.yml   build every target, test on each OS, publish on a tag
```

`new` takes a few options (1.19, experimental) for other starting points:

```sh
npx @hunghg255/napi-zig-cli new my-addon --wasm             # also WebAssembly, with a browser demo
npx @hunghg255/napi-zig-cli new my-addon --wasm --threads   # both wasm flavours
npx @hunghg255/napi-zig-cli new my-addon --targets linux-x64-gnu,darwin-arm64,win32-x64
npx @hunghg255/napi-zig-cli new my-addon --package-manager pnpm   # or yarn, bun
npx @hunghg255/napi-zig-cli new my-addon --no-ci            # no GitHub workflow
```

`--targets` sets `napi.targets` (step 5) and the systems the workflow
tests on; `--package-manager` changes the commands the workflow and the
next steps use. `--wasm` adds `wasm32-wasi` to the targets, emnapi to the
devDependencies, `test/wasm.test.mjs`, and a `demo/` page:
`npm run build:wasm` builds the WebAssembly module and `npm run demo`
serves the page that loads it, at `http://localhost:5173/demo/`. See
[Starting a project](/guide/cli#starting-a-project).

`src/lib.zig` starts with a few examples:

```zig
const std = @import("std");
const napi = @import("napi");

/// Adds two numbers.
pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

/// Returns a greeting. `alloc` is a per-call arena managed by napi-zig.
pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

/// Structs with pub fns become JS classes.
pub const Counter = struct {
    value: i64,

    pub fn init(start: ?i64) Counter {
        return .{ .value = start orelse 0 };
    }

    pub fn inc(self: *Counter) i64 {
        self.value += 1;
        return self.value;
    }
};

fn fibWork(n: u32) u64 {
    return if (n < 2) n else fibWork(n - 1) + fibWork(n - 2);
}

/// Runs on a worker thread and resolves a Promise.
pub fn fib(n: u32) napi.Async(u64) {
    return .spawn(fibWork, .{n});
}

comptime {
    napi.module(@This());
}
```

Every `pub` declaration is exported; the `comptime` block at the end is what
registers them. Without it the build stops with `error: napi-zig: src/lib.zig
does not register the addon: add comptime { napi.module(@This()); }` - the
addon would export nothing, and Node.js would only say "Module did not
self-register".

## 3. Build

```sh
npm run build          # napi-zig build: optimized, for this machine
npm run build:debug    # napi-zig build --debug: safety checks and debug info
```

This writes `my-addon.<target>.node` (for example
`my-addon.linux-x64-gnu.node`), `index.d.ts` and `index.mjs` next to
`package.json`. `index.js` loads the binary for the current platform:

```js
const addon = require('my-addon') // or require('.') inside the project
addon.sum(2, 3)            // 5
await addon.fib(30)        // 832040
```

From an ES module, import the exports by name, or the addon as the
default export - `index.mjs` re-exports `index.js`'s exports by name:

```js
import addon, { sum, fib } from 'my-addon'
sum(2, 3)                  // 5
await fib(30)              // 832040
```

and `index.d.ts` describes it:

```ts
/** Adds two numbers. */
export declare function sum(a: number, b: number): number
/** Returns a greeting. `alloc` is a per-call arena managed by napi-zig. */
export declare function greet(name: string): string
/** Structs with pub fns become JS classes. */
export declare class Counter {
  constructor(start?: number | bigint | null)
  value: number
  inc(): number
}
/** Runs on a worker thread and resolves a Promise. */
export declare function fib(n: number): Promise<number>
```

The optional `start: ?i64` became an optional parameter, the allocator
disappeared from `greet`'s signature (it is
[injected](/guide/functions#injected-parameters)), and the doc comments
came along.

## 4. Test

```sh
npm test    # node --test
```

`test/index.test.js` uses `node:test`; add your own cases next to it.
A typical edit-build-test loop is `npm run build:debug && npm test`, or
let `npm run dev` (`napi-zig build --watch --debug --run "node --test"`,
experimental, 1.18) do it: it rebuilds whenever a source file changes and
runs the tests after each build, until Ctrl+C.

## 5. Build every platform

The `napi.targets` list in `package.json` says which platforms you ship:

```json
{
  "napi": {
    "name": "my-addon",
    "targets": [
      "linux-x64-gnu", "linux-arm64-gnu", "linux-x64-musl", "linux-arm64-musl",
      "darwin-x64", "darwin-arm64", "win32-x64", "win32-arm64"
    ]
  }
}
```

Zig cross-compiles, so one machine builds them all:

```sh
npm run build:all      # napi-zig build --all
```

`npx napi-zig targets` lists every target id, including `darwin-universal`
(one file for both Mac architectures) and the WebAssembly targets
`wasm32-wasi` and `wasm32-wasi-threads` (see [WebAssembly](/guide/webassembly)).

## 6. Publish with prebuilt platform packages

napi-zig uses the layout of popular prebuilt addons: the main package holds
`index.js`, `index.mjs`, their declarations and `browser.mjs`, and each
platform is a small package `<name>-<target>` listed in
`optionalDependencies`, so npm installs only the one that matches the
user's machine.

```sh
npx napi-zig artifacts          # npm/<target>/package.json (os, cpu, libc) + optionalDependencies
npx napi-zig publish --dry-run  # check everything; uploads nothing
npx napi-zig publish            # platform packages first, the main package last; rerun to resume
```

`npm run release` does all three steps. In practice you let CI do it: the
generated `.github/workflows/ci.yml` builds every target on one Linux
runner, tests the binaries on Linux, macOS and Windows with Node.js 22 and
24, and publishes when you push a `v*` tag, with `--provenance`. It
publishes with npm trusted publishing (OIDC), so no token is stored:
on npmjs.com, every package - the main one and each `<name>-<target>` -
must trust the repository's `ci.yml` workflow with "npm publish" allowed
(or, with npm 11.15 or later,
`npm trust github <package> --repo <owner>/<repo> --file ci.yml --allow-publish`).
A package must exist
before it can trust a workflow, so publish each package's first version
another way: `npx napi-zig publish` from your machine, or a granular access
token in the `NPM_TOKEN` repository secret, which the job uses for any
package that does not trust it yet. See [CI](/guide/cli#ci).

```sh
npm version patch          # its "version" script, napi-zig version, keeps npm/ in step
git push --follow-tags
```

## Without the CLI

The CLI only drives `zig build`. To add an addon to an existing Zig
project, fetch the package and call `addAddon` from `build.zig`:

```sh
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.22.0
```

```zig
const std = @import("std");
const napi = @import("napi");

pub fn build(b: *std.Build) void {
    const addon = napi.addAddon(b, .{
        .name = "my-addon",
        .root_source_file = b.path("src/lib.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .napi = b.dependency("napi", .{}),
    });
    addon.install(b); // zig-out/my-addon.node + zig-out/index.d.ts
}
```

```sh
zig build                                   # debug, this machine
zig build -Doptimize=fast                   # release
zig build -Dtarget=x86_64-windows-gnu       # cross-compile
```

```js
const addon = require('./zig-out/my-addon.node')
```

`addAddon` returns an `*Addon` with `lib`, `module`, `node_file` and
`dts_file` for further customisation (more imports, linking a C library,
installing elsewhere with `installTo`). See
[Cross-compiling & the CLI](/guide/cli) for the options.

## Next steps

- [Functions & type mapping](/guide/functions): what each Zig type becomes in JS.
- [Classes](/guide/classes) and [Async tasks](/guide/async).
- The [`examples/`](https://github.com/hunghg255/napi-zig/tree/main/examples)
  directory: one standalone, tested project per feature area
  (`basic`, `class`, `async`, `buffer`, `electron`, `wasm`, `wasm-threads`).
  `cd examples/class && zig build && node --test` runs one.
