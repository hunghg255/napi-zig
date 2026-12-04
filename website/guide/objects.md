# Objects, unions & enums

A struct *without* `pub fn`s is data: it crosses the boundary as a plain JS
object, converted field by field in both directions. Enums become string
unions and tagged unions become discriminated unions. These types also show
up in the `.d.ts` as `interface` and `type` declarations when they are
`pub`.

## Plain structs

```zig
pub const Color = enum { red, green, blue };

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

pub fn midpoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2, .label = a.label orelse b.label };
}

pub fn rectArea(rect: Rect) f64 {
    return @abs(rect.bottom_right.x - rect.top_left.x) * @abs(rect.bottom_right.y - rect.top_left.y);
}
```

```ts
export type Color = 'red' | 'green' | 'blue'
/** A point in the plane. Plain structs cross the boundary as objects. */
export interface Point {
  x: number
  y: number
  /** Optional label; may be omitted. */
  label?: string | null
}
export interface Rect {
  topLeft: Point
  bottomRight: Point
  fillColor?: Color
}
export declare function midpoint(a: Point, b: Point): Point
export declare function rectArea(rect: Rect): number
```

```js
addon.midpoint({ x: 0, y: 0 }, { x: 2, y: 2, label: 'b' }) // { x: 1, y: 1, label: 'b' }
addon.rectArea({ topLeft: { x: 0, y: 0 }, bottomRight: { x: 2, y: 3 } }) // 6
addon.midpoint({ x: 1 }, { x: 1, y: 1 }) // TypeError: missing property 'y' (Point)
```

- Field names are camelCased (`top_left` is `topLeft`).
- Fields with a default value are optional in JS and in the `.d.ts`.
- `?T` fields accept `null` and `undefined`, and come back as `null`.

## Renaming fields and setting attributes

`napi_members` in a plain struct renames a field's key (both directions) and
sets the attributes of the property made when the struct is returned:

```zig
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
```

```js
const account = addon.openAccount(1, 'ada')
account               // { id: 1, name: 'ada' }   (pinHash is not enumerable)
account.id = 2        // TypeError in strict mode: id is read-only
```

```ts
export interface Account {
  readonly id: number
  name: string
  pinHash?: number
}
```

Allowed options are `.name`, `.writable`, `.enumerable` and
`.configurable`; anything else, or a name that is not a field, is a compile
error. (Classes accept more options - see
[Classes](/guide/classes#per-member-options-napi-members).)

## Enums

An `enum` is a string union of its tag names:

```zig
pub fn nextColor(color: Color) Color {
    return switch (color) {
        .red => .green,
        .green => .blue,
        .blue => .red,
    };
}
```

```js
addon.nextColor('red')  // 'green'
addon.nextColor('pink') // TypeError: invalid value 'pink' for enum Color
```

### Numeric enums (1.23, experimental)

`pub const napi_enum = .numeric;` makes an enum cross as its integer
values, as napi-rs's `#[napi] enum` does. Exported, it is an object of its
values (read-only), and the `.d.ts` declares a TypeScript `enum`:

```zig
pub const Filter = enum(u32) {
    pub const napi_enum = .numeric;
    /// The fastest.
    Nearest = 0,
    Triangle = 1,
    Lanczos3 = 4,
};

pub fn filterName(filter: Filter) []const u8 {
    return @tagName(filter);
}
```

```ts
export declare enum Filter {
  /** The fastest. */
  Nearest = 0,
  Triangle = 1,
  Lanczos3 = 4
}
export declare function filterName(filter: Filter): string
```

```js
addon.Filter.Lanczos3                    // 4
addon.filterName(addon.Filter.Lanczos3)  // 'Lanczos3'
addon.filterName(2)         // Error: value `2` does not match any variant of enum `Filter` (code 'InvalidArg')
addon.filterName('Nearest') // TypeError: expected number, got string
```

A non-exhaustive enum (`_`) takes any integer of its tag type. The values
must be safe integers (checked at compile time). Without `napi_enum`, or
with `.string`, an enum is the string union above.

## Tagged unions

A `union(enum)` is a discriminated union. By default the tag is in `type`
and the payload in `value` (a `void` payload has no `value`):

```zig
pub const Shape = union(enum) {
    circle: f64,
    square: f64,
    empty,
};

pub fn shapeArea(shape: Shape) f64 {
    return switch (shape) {
        .circle => |r| std.math.pi * r * r,
        .square => |side| side * side,
        .empty => 0,
    };
}
```

```ts
export type Shape = { type: 'circle'; value: number } | { type: 'square'; value: number } | { type: 'empty' }
```

```js
addon.shapeArea({ type: 'circle', value: 2 }) // 12.566370614359172
addon.shapeArea({ type: 'empty' })            // 0
```

### Custom tag and flattened payloads

`napi_union` picks the tag property, and `.flatten = true` puts a struct
payload's fields next to the tag instead of under `value`:

```zig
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

/// A union with another tag name, payload under `value`.
pub const Command = union(enum) {
    pub const napi_union = .{ .tag = "op" };

    say: []const u8,
    stop,
};
```

```ts
export type Event = { kind: 'click'; x: number; y: number; button?: string | null } | { kind: 'key'; code: string; repeat?: boolean } | { kind: 'close' }
export type Command = { op: 'say'; value: string } | { op: 'stop' }
```

```js
addon.echoEvent({ kind: 'click', x: 1, y: 2 }) // { kind: 'click', x: 1, y: 2, button: null }
addon.echoEvent({ kind: 'nope' })   // TypeError: invalid kind 'nope' for union Event
addon.echoEvent({ x: 1 })           // TypeError: missing property 'kind' (Event)
```

Flattened payloads must be plain structs (their defaults, optionals and
`napi_members` apply) or `void`; a payload field named like the tag is a
compile error.

## Tuples and fixed-size arrays

A tuple `struct { A, B }` is `[A, B]`, and `[N]T` is a JS array whose length
is checked:

```zig
pub fn dot(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
```

```ts
export declare function dot(a: [number, number, number], b: [number, number, number]): number
```

## Struct or class?

napi-zig decides by shape: a struct with fields (or an `init`) **and** at
least one `pub fn` is a [class](/guide/classes); otherwise it is a plain
object. Override the heuristic with `pub const napi_kind = .object;` or
`.class`. A struct marked `napi_namespace` is neither - see
[Namespaces](/guide/namespaces).

## Custom conversions

Any struct, union or enum can define its own conversion by declaring
`fromNapi`, `toNapi` and `napi_ts`:

```zig
pub fn fromNapi(env: napi.Env, v: napi.c.napi_value, arena: std.mem.Allocator) napi.Error!@This()
pub fn toNapi(self: @This(), env: napi.Env) napi.Error!napi.c.napi_value
pub const napi_ts = .{ .literal = "..." }; // what the .d.ts prints
```

For example, `examples/class` returns "a number or a string" from a union
with only a `toNapi` hook:

```zig
const Primitive = union(enum) {
    number: u32,
    text: []const u8,

    pub fn toNapi(self: Primitive, env: napi.Env) napi.Error!napi.c.napi_value {
        return switch (self) {
            .number => |n| napi.toJs(env, n),
            .text => |t| napi.toJs(env, t),
        };
    }
};
```

and spells its TypeScript type with
[`napi.Typed`](/guide/typescript#napi-typed): `napi.Typed(Primitive, "number | string")`.
