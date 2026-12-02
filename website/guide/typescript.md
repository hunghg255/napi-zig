# TypeScript declarations

Every build writes an `index.d.ts` next to the addon. It is produced from
the same comptime reflection that produces the bindings, so the declarations
and the runtime behaviour cannot disagree.

## How it is generated

- **Same model, same rules.** Typegen reads the comptime model of your
  exports - the very predicates the runtime binding uses to decide what is a
  class, what is optional, which parameters are injected - and prints it.
- **For the target being built.** The model is computed inside an object
  file compiled *for the target* and read back by a host tool, so a root
  file with Windows-only code, or signatures that depend on the target,
  gets correct types even when you cross-compile from Linux.
- **Names and docs from the source.** Parameter names and `///` doc
  comments are recovered from your source with `std.zig.Ast`, and become
  JSDoc comments.

```zig
/// Fills an `ArrayBuffer` in place, or only the first `count` bytes.
pub fn fillArrayBuffer(buffer: napi.ArrayBuffer, value: u8, count: ?u32) void {
    const n = @min(buffer.data.len, count orelse buffer.data.len);
    @memset(buffer.data[0..n], value);
}
```

```ts
/** Fills an `ArrayBuffer` in place, or only the first `count` bytes. */
export declare function fillArrayBuffer(buffer: ArrayBuffer, value: number, count?: number | null): void
```

What ends up in the file:

| Zig declaration | `.d.ts` |
| --- | --- |
| `pub fn` | `export declare function` (injected parameters left out) |
| class struct | `export declare class` (`extends`, `implements`, `private constructor()`, `static`, `readonly`, `[Symbol.x]` members) |
| plain struct | `export interface` |
| `enum` / `union(enum)` | `export type` string union / discriminated union |
| exported instantiations of a type function | one class each + `export interface Name<T>` |
| other `pub` constants | `export declare const` |
| `napi_namespace` struct | `export declare namespace` |
| `pub const X = napi.Typed(T, "ts")` | `export type X = ts` |

A parameter is typed by what its conversion accepts, a result by what it
gives: a 64-bit integer parameter (`i64`, `u64`, `isize`, `usize` on a
64-bit target) is `number | bigint`, its result `number`. Fields and
values nested in other types keep `number`.

The full Zig-to-TS mapping is in
[Functions & type mapping](/guide/functions#type-mapping).

## Using it

The CLI's project template points `package.json` at it:

```json
{
  "main": "index.js",
  "types": "index.d.ts",
  "exports": {
    ".": {
      "node": {
        "import": { "types": "./index.d.mts", "default": "./index.mjs" },
        "default": { "types": "./index.d.ts", "default": "./index.js" }
      },
      "browser": { "types": "./browser.d.mts", "default": "./browser.mjs" },
      "types": { "import": "./browser.d.mts", "default": "./index.d.ts" },
      "default": "./index.js"
    }
  }
}
```

so `import { sum } from 'my-addon'` and `require('my-addon')` are typed
with no further setup, under every `moduleResolution`. The named import
works when the program runs too (1.18): `index.mjs`, which `napi-zig build`
writes from the names in `index.d.ts`, exports each of the addon's exports
by name. With
`addAddon` directly, the file is installed next to `<name>.node`
(`zig-out/index.d.ts`); `.dts = "addon.d.ts"` renames it and `.dts = null`
turns generation off.

## `napi.Typed`

`napi.Typed(T, "ts")` converts exactly like `T` but is spelled `ts` in the
declarations. It is most useful for raw `napi.Value`s (otherwise
`unknown`), and for narrowing a converted type:

```zig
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
```

```ts
/** What `describeValue` accepts: a raw value with a narrower TS type. */
export type Describable = string | number | boolean | null
export declare function describeValue(value: Describable): string
export declare function hexColor(r: number, g: number, b: number): `#${string}`
export declare function colorOf(name: Color | 'transparent'): Color | null
```

`napi.Typed` is a promise to TypeScript: napi-zig does not check that the
value matches the type you wrote.

A type with its own conversion (`fromNapi` / `toNapi`) declares its
spelling with `pub const napi_ts = .{ .literal = "..." };` - see
[custom conversions](/guide/objects#custom-conversions).

## Opaque handles

[`napi.External(T)`](/guide/values#napi-external-t-opaque-native-handles)
values are typed `ExternalObject<'T'>`, a branded interface declared at the
top of the file when used, so handles of different types cannot be mixed
up in TypeScript either.

## Testing your declarations

The repository checks its own declarations with a `types/usage.ts` per
example, compiled with `tsc` against the generated file. It uses
`@ts-expect-error` to check that mistakes are caught, too:

```ts
import * as addon from 'basic'

export const total: number = addon.sum(1, 2)
// @ts-expect-error wrong argument type
addon.sum('1', 2)
// @ts-expect-error not a Color
addon.nextColor('pink')
// @ts-expect-error flattened payload fields are checked per variant
addon.echoEvent({ kind: 'key', x: 1, y: 2 })
```

The same pattern works for your addon: a `.ts` file that uses the API and a
`tsc --noEmit` step in CI.
