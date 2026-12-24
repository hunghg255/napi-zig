# napi-zig

Viết native addon cho Node.js bằng **Zig thuần** — bạn viết hàm và struct bình
thường, framework lo phần binding, sinh file TypeScript `.d.ts` và đóng gói npm.

*Write Node.js native addons in plain Zig: you write ordinary functions and
structs; the framework derives the bindings, the TypeScript declarations and
the npm packaging. [English summary below](#english).*

📖 **Tài liệu / Documentation: <https://hunghg255.github.io/napi-zig/>**
(hướng dẫn cho người mới, tham chiếu API, chuyển từ napi-rs - a guide for
newcomers, the API reference, migrating from napi-rs).

```zig
const std = @import("std");
const napi = @import("napi");

/// Cộng hai số.
pub fn sum(a: i32, b: i32) i32 {
    return a + b;
}

// Lỗi Zig -> JS Error. `alloc` là arena theo từng lần gọi, tự giải phóng.
pub fn greet(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0) return error.EmptyName;
    return std.fmt.allocPrint(alloc, "Hello, {s}!", .{name});
}

// Struct có pub fn -> class JS.
pub const Counter = struct {
    value: i64,

    pub fn init(start: i64) Counter {
        return .{ .value = start };
    }

    pub fn inc(self: *Counter) i64 {
        self.value += 1;
        return self.value;
    }
};

fn fibWork(n: u32) u64 {
    return if (n < 2) n else fibWork(n - 1) + fibWork(n - 2);
}

// Chạy trên worker thread, trả về Promise<number>.
pub fn fib(n: u32) napi.Async(u64) {
    return .spawn(fibWork, .{n});
}

comptime {
    napi.module(@This());
}
```

Khối `comptime` cuối file là thứ đăng ký các export; thiếu nó, build dừng
với lỗi chỉ rõ cách sửa (`... does not register the addon: add comptime {
napi.module(@This()); }`) thay vì để Node.js chỉ báo "Module did not
self-register".

```js
const addon = require('./zig-out/my-addon.node')

addon.sum(2, 3)                 // 5
addon.greet('Zig')              // 'Hello, Zig!'
addon.greet('')                 // throws Error { message: 'EmptyName', code: 'EmptyName' }
new addon.Counter(41).inc()     // 42
await addon.fib(40)             // 102334155, không chặn event loop
```

`index.d.ts` được sinh tự động từ chính đoạn code trên (kèm tên tham số và doc comment):

```ts
/** Cộng hai số. */
export declare function sum(a: number, b: number): number
export declare function greet(name: string): string
export declare class Counter {
  constructor(start: number | bigint)
  value: number
  inc(): number
}
export declare function fib(n: number): Promise<number>
```

## Vì sao là Zig?

napi-zig lấy *ý tưởng* từ napi-rs nhưng thiết kế lại theo thế mạnh của Zig:

| | Cách làm |
| --- | --- |
| **Không macro, không codegen binding** | `napi.module(@This())` duyệt các khai báo `pub` bằng `@typeInfo` tại comptime và sinh `napi_callback` cho từng hàm. |
| **Cấp phát tường minh** | Hàm nào cần bộ nhớ thì nhận `std.mem.Allocator` (arena theo lần gọi). Không có allocator ẩn. |
| **Lỗi là giá trị** | `E!T` -> ném JS `Error` với `code` là tên lỗi Zig. `env.throw(.type_error, "...", .{})` cho thông báo tuỳ biến. |
| **Không cần C toolchain** | ABI của Node-API được khai báo trực tiếp bằng Zig (`src/sys/sys.zig`, dùng riêng được qua module `napi-sys`), không `@cImport`, không header lúc build. |
| **Cross-compile sẵn có** | `zig build -Dtarget=aarch64-macos` trên Linux là đủ; Windows import library được tạo bằng `zig dlltool`. |
| **`.d.ts` từ cùng một nguồn** | Bộ sinh kiểu chạy lại đúng phần reflection đó **cho chính target đang build** (kể cả khi cross-compile, kể cả code chỉ dành cho một hệ điều hành), nên JS và TS không thể lệch nhau. |

## Bắt đầu

Yêu cầu: **Zig 0.17**, **Node.js >= 18.17** (addon và CLI; CI chạy Node.js 20, 22 và 24,
xem [docs/API.md](docs/API.md#supported-versions)).

### Dùng CLI (khuyến nghị)

```sh
npx @hunghg255/napi-zig-cli new my-addon
cd my-addon
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.24.0
npm install
npm run build        # -> my-addon.<platform>.node + index.d.ts
npm test
```

Project sinh ra có sẵn `src/lib.zig`, `build.zig`, loader `index.js`, test và
workflow GitHub Actions (build mọi nền tảng, test, publish).
`new --wasm [--threads]` thêm bản WebAssembly kèm trang demo trên trình
duyệt, `--targets <danh sách>` chọn target ban đầu, `--no-ci` bỏ workflow,
`--package-manager pnpm|yarn|bun` đổi lệnh trong workflow (1.19, thử
nghiệm; xem [cli/README.md](cli/README.md#starting-points)).

### Tự cấu hình

```sh
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.24.0
```

`build.zig`:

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
zig build                                   # debug, máy hiện tại
zig build -Doptimize=fast                   # release
zig build -Dtarget=x86_64-windows-gnu       # cross-compile
```

`addAddon` trả về `*Addon` với `lib`, `module`, `node_file`, `dts_file` để bạn
tuỳ biến thêm (thêm import, link thư viện C, cài vào thư mục khác bằng `installTo`).

## Ánh xạ kiểu

| Zig | JavaScript / TypeScript |
| --- | --- |
| `i8`..`i32`, `u8`..`u32`, `f32`, `f64` | `number` (kiểm tra số nguyên và khoảng giá trị; `f32`: số hữu hạn vượt khoảng của nó là `RangeError`, NaN và vô cực giữ nguyên) |
| `i64`, `u64`, `isize`, `usize` | `number` (phải là safe integer, nếu không: `RangeError`; nhận cả `bigint` đầu vào, nên tham số là `number \| bigint`) |
| `i128`, `u128`, `napi.BigInt(i64)`, `napi.BigInt(u64)` | `bigint` |
| `bool`, `void` | `boolean`, `undefined` |
| `[]const u8`, `[:0]const u8`, `[]u8` | `string` (UTF-8; đầu vào `[:0]const u8` từ chối chuỗi chứa ký tự NUL: `TypeError`) |
| `[]const T` | `T[]` |
| `[N]T` | `[T, T, ...]` (kiểm tra độ dài) |
| tuple `struct { A, B }` | `[A, B]` (kiểm tra độ dài) |
| `?T` | `T \| null` (nhận cả `undefined`; tham số cuối có thể bỏ qua; kiểu hàm được đặt trong ngoặc: `((arg0: A) => R) \| null`) |
| `struct` thường | object / `interface` (field có giá trị mặc định là tuỳ chọn) |
| `struct` có `pub fn` | `class` |
| `enum` | union chuỗi: `'red' \| 'green'`; enum non-exhaustive (`_`) thêm `\| number`: giá trị không có tên là số (1.12.1) |
| `enum` có `napi_enum = .numeric` | số; `export declare enum` trong `.d.ts`, số không khớp variant nào: `Error` code `InvalidArg` như napi-rs (1.23, thử nghiệm) |
| `union(enum)` | `{ type: 'circle', value: number } \| { type: 'empty' }`; tên tag và field phẳng tuỳ chọn với `napi_union` (1.10) |
| `napi.Buffer`, `napi.ArrayBuffer`, `napi.TypedArray(T)` | `Buffer`, `ArrayBuffer`, `Float64Array`... (đầu vào zero-copy) |
| `napi.OwnedBuffer` | `Buffer` trả về zero-copy (JS giữ vùng nhớ, tự giải phóng khi GC) |
| `napi.Bytes` | `Uint8Array` — byte do Zig sở hữu (đầu vào: chuỗi, typed array hoặc `ArrayBuffer`, được copy) |
| `napi.TypedArrayAny` | typed array bất kỳ (`Int8Array`...`BigUint64Array`, `Float16Array`), zero-copy; `kind`, `slice(T)` (1.23, thử nghiệm) |
| `napi.Result(T)` | `T`; `.err` (`napi.JsError`: message, `code`, lớp lỗi) thành throw, hoặc reject khi là kết quả của `napi.Async` (1.23, thử nghiệm) |
| `napi.Date` | `Date` (đầu vào là Invalid Date: `RangeError: invalid date`) |
| `napi.Record(T)`, `napi.Map(K, V)` | `Record<string, T>` (chỉ đọc key chuỗi enumerable của chính object, như `Object.keys`; bỏ qua key kế thừa), `Map<K, V>` |
| `napi.Promise(T)` | `Promise<T>` (đầu vào nhận cả thenable và giá trị thường) |
| `napi.Iterator(Iter)` | `IterableIterator<Item>` |
| `napi.AsyncIterator(Iter)` | `AsyncIterableIterator<Item>` (mỗi bước chạy trên thread pool; `read_ahead` để đọc trước có giới hạn) |
| `napi.Sink(S)` | `WritableStream<Chunk>` |
| `napi.Duplex(D)` | `{ readable: ReadableStream<Out>; writable: WritableStream<In> }` (transform, hoặc đọc/ghi đồng thời với `napi_duplex = .concurrent`) |
| `napi.ReadableStreamReader(T)` | `ReadableStream<T>` — Zig đọc từng chunk của stream JS, không giữ thread khi chờ (1.9) |
| `napi.Symbol` | `symbol` (tạo, `Symbol.for`, well-known symbol làm khoá thuộc tính) |
| `napi.WeakRef` | `object` — tham chiếu yếu, `deref()` trả về `?Value` |
| `napi.ExternalString(u8 \| u16)` | `string` Latin-1 / UTF-16 dùng chung bộ nhớ với engine (Node-API 10, tự copy nếu không có) |
| `napi.AbortSignal` | `AbortSignal` |
| `*T`, `napi.Reference(T)` (T là class) | instance của class (trả về `*T` = chính object JS đang bọc nó) |
| `napi.Function(fn (A) R)` | `(arg0: A) => R` |
| `napi.ThreadsafeFunction(fn (A) void)` | `(arg0: A) => void`, gọi được từ mọi thread |
| `napi.ThreadsafeFunction(fn (A) R)` | `(arg0: A) => R \| Promise<R>`: thread gọi chờ được kết quả (1.8) |
| `napi.External(T)` | `ExternalObject<'T'>` — handle mờ tới giá trị native, gắn type tag (1.8) |
| `napi.Captured` | `unknown` — giữ một giá trị JS bất kỳ, chuyển được sang thread khác (1.8) |
| `napi.Outcome(T)` | `T` — kết quả hoặc exception của một lời gọi JS; `.threw` được ném lại nguyên vẹn (1.8) |
| lỗi Zig (`anyerror`, `?anyerror`) | `Error` (`message` và `code` là tên lỗi; chỉ chiều trả về, 1.8) |
| `napi.Async(T)` | `Promise<T>` |
| `napi.Value` | `unknown` (không chuyển đổi) |
| `napi.Typed(T, "kiểu TS")` | chuyển đổi như `T`, nhưng `.d.ts` ghi `kiểu TS` |
| `E!T` | `T`, ném exception khi lỗi |

Tham số được "tiêm" — không chiếm đối số JS và không xuất hiện trong `.d.ts`:
`napi.Env`, `std.mem.Allocator`, `napi.This`, và `self` của method.

Tên `snake_case` của hàm, method và field được đổi thành `camelCase` ở phía JS;
dấu gạch dưới ở đầu và cuối tên được giữ nguyên, kể cả một dãy nhiều dấu (1.23:
`__napi_binding_target` là `__napiBindingTarget`, trước đây `_NapiBindingTarget`).

**Namespace (1.9).** Một struct có `pub const napi_namespace = true;` được
export thành object lồng nhau chứa các khai báo pub của nó (hàm, class, hằng,
namespace con); `napi_namespace = mộtHàm` thì chính namespace là hàm đó.
`napi_members = .{ .xxh3_64 = .{ .name = "xxh3_64" } }` giữ nguyên tên JS.
`.d.ts` có `export declare namespace`. Struct thường không có dấu này vẫn giữ
nghĩa cũ.

```zig
pub const geometry = struct {
    pub const napi_namespace = true;
    pub fn circle_area(r: f64) f64 { return std.math.pi * r * r; }  // geometry.circleArea
    pub const Ruler = struct { ... };                                // new geometry.Ruler(2)
};
```

**Class chỉ tạo bằng factory (1.9).** `pub const napi_constructor = false;`
trong class: `new` ném `TypeError`, instance chỉ đến từ Zig (hàm factory,
kết quả); `.d.ts` ghi `private constructor()`.

**Union có tag tuỳ chọn và field phẳng (1.10).** `pub const napi_union =
.{ .tag = "kind", .flatten = true };` trong một `union(enum)`: tag nằm ở
thuộc tính `kind` (mặc định `type`) và field của payload (struct thường hoặc
`void`) nằm ngay cạnh nó thay vì trong `value`. Cả hai chiều và `.d.ts`
(discriminated union) đều theo bố cục này.

```zig
pub const Event = union(enum) {
    pub const napi_union = .{ .tag = "kind", .flatten = true };
    click: struct { x: i32, y: i32 },   // { kind: 'click', x: 1, y: 2 }
    close,                              // { kind: 'close' }
};
```

**`napi_members` cho object thường (1.10).** Struct thường (không phải class)
nhận `.name` (đổi khoá JS, cả hai chiều) và `.writable` / `.enumerable` /
`.configurable` (thuộc tính khi trả về); `.d.ts` ghi `readonly` cho field
không writable.

```zig
pub const Account = struct {
    pub const napi_members = .{ .id = .{ .writable = false }, .display_name = .{ .name = "name" } };
    id: u32,
    display_name: []const u8,
};
```

**Hook `napi_init` (1.10).** `pub fn napi_init(env: napi.Env, exports:
napi.Value) !void` trong file gốc chạy một lần cho mỗi env sau khi các khai
báo đã được export, để thêm thứ một khai báo không diễn tả được (export khoá
bằng symbol, giá trị tính lúc nạp).

**Enum dạng số (1.23, thử nghiệm).** `pub const napi_enum = .numeric;` trong
một `enum`: giá trị qua lại JS là số nguyên của nó (như `#[napi] enum` của
napi-rs), export thành object chỉ đọc (`Filter.Lanczos3 === 4`) và `.d.ts` có
`export declare enum Filter { Nearest = 0, ... }`. Số không ứng với variant
nào ném `Error` có `code` `InvalidArg` với thông điệp của napi-rs.

```zig
pub const Filter = enum(u32) {
    pub const napi_enum = .numeric;
    Nearest = 0,
    Triangle = 1,
    Lanczos3 = 4,
};
```

**`napi.Result(T)` / `napi.JsError` (1.23, thử nghiệm).** Kết quả là giá trị
hoặc một lỗi JS với message, `code` tuỳ chọn và lớp lỗi (`Error`,
`TypeError`, `RangeError`). Trả về từ hàm: giá trị hoặc throw; là kết quả của
task `napi.Async`: resolve hoặc reject - task trên thread pool reject được với
message tự định dạng, như `Error::new(Status::GenericFailure, format!(...))`:

```zig
fn parseWork(arena: std.mem.Allocator, text: []const u8) napi.Result(u32) {
    const n = std.fmt.parseInt(u32, text, 10) catch |err|
        return .failPrint(arena, "GenericFailure", "Parse '{s}' failed: {s}", .{ text, @errorName(err) });
    return .{ .ok = n };
}
```

**`napi_task_owned` (1.23, thử nghiệm, nay có tài liệu cho kiểu của addon).**
Kiểu có `pub const napi_task_owned = true;` và `deinit(self: *T)` truyền vào
`napi.Async(T).spawn` thuộc về task: `deinit` chạy khi task kết thúc (kể cả
khi bị abort), hoặc ngay lập tức nếu không tạo được task.

**`.d.ts` viết tay (1.23).** `napi-zig build` chỉ ghi đè `index.d.ts` khi file
chưa có hoặc bắt đầu bằng `// This file is generated by napi-zig.`; file của
dự án (không có dòng đó) được giữ nguyên.

**Ghi chú về toolchain Zig và dispatch theo CPU (1.23).** `docs/API.md` mục
"Zig toolchain notes" ghi ba cái bẫy: hàm toán yếu của compiler_rt thay hàm
của glibc khi có phép chia 128-bit (hoặc `__lttf2` của libc++ trên aarch64);
`@alignOf(std.c.max_align_t)` là 8 trên aarch64-macos và Windows 64-bit; cờ C
`-m<feature>` không ghi đè được feature của target. `addon.addCpuVariant`
(thử nghiệm) build lại một file cho CPU khác (ví dụ `x86_64_v3`, AVX2) và
link vào addon để chọn lúc chạy - xem `examples/buffer`.

## Tính năng

### Class

```zig
pub const Counter = struct {
    value: i64,              // -> thuộc tính đọc/ghi
    name: []u8,              // -> chỉ đọc (kiểu có con trỏ)
    _allocator: Allocator,   // tiền tố `_` -> ẩn

    // Thuộc tính tính toán (getter / setter)
    pub const napi_accessors = .{
        .doubled = .{ .get = getDoubled, .set = setDoubled },
    };

    pub fn init(start: i64, name: ?[]const u8) !Counter { ... }   // constructor
    pub fn deinit(self: *Counter) void { ... }                    // khi object bị GC thu hồi
    pub fn inc(self: *Counter) *Counter { ... return self; }      // method; trả về `this` để chain
    pub fn isGreater(self: *const Counter, other: *const Counter) bool { ... }  // nhận instance khác
    pub fn withStep(start: i64, step: i64) !Counter { ... }       // static, trả về instance mới
};
```

- Thuộc tính tĩnh: `pub const napi_static_accessors = .{ .precision = .{ .get = getPrecision, .set = setPrecision } };`
  -> `Temperature.precision` (`static precision: number` trong `.d.ts`; không có `set` thì `static readonly`).
- Struct không có `init` được tạo từ object các field: `new Vec2({ x: 1, y: 2 })`.
- Truyền nhầm object sẽ ra `TypeError`, không bao giờ cast sai con trỏ.
- `napi.Reference(T)` giữ một instance sống từ phía Zig (ví dụ làm field của class khác).
- Ghi đè cách phân loại bằng `pub const napi_kind = .object;` hoặc `.class`.

**Khoá symbol và thuộc tính của từng member (1.8).** `napi_members` gọi tên
member theo tên Zig (field, accessor, accessor tĩnh, `pub fn`) và đổi cách
định nghĩa nó:

```zig
pub const Ticket = struct {
    id: u32,
    pub const napi_members = .{
        .id = .{ .writable = false },                    // chỉ đọc (không setter)
        .tag = .{ .symbol = .to_string_tag },            // [Symbol.toStringTag]
        .punches = .{ .symbol = .iterator },             // for (const n of ticket)
        .owner = .{ .symbol_for = "app.owner" },         // [Symbol.for('app.owner')]
        .useOnce = .{ .name = "punch" },                 // tên JS khác
        .describe = .{ .writable = false, .enumerable = true },
        .isTicket = .{ .symbol = .has_instance },        // static: `x instanceof Ticket`
    };
    ...
};
```

Mặc định: field/accessor enumerable + configurable; method writable +
configurable. Well-known symbol xuất hiện trong `.d.ts` dạng
`[Symbol.iterator](): ...`; khoá `Symbol.for` không viết được trong
TypeScript nên bị bỏ khỏi `.d.ts`. Gọi tên member không tồn tại hoặc tuỳ
chọn lạ là lỗi biên dịch; runtime thiếu một well-known symbol (ví dụ
`Symbol.dispose`) thì class báo lỗi `Symbol.dispose is not available in
this runtime` thay vì lặng lẽ dùng khoá chuỗi. Ví dụ: `Ticket` trong
`examples/class`.

**Generic class.** Hàm trả về kiểu (`fn Stack(comptime T: type) type`) được
export theo từng bản cụ thể; mỗi bản là một class riêng mang tên khai báo:

```zig
fn Stack(comptime T: type) type {
    return struct {
        items: std.ArrayList(T) = .empty,
        pub fn init() @This() { return .{}; }
        pub fn push(self: *@This(), item: T) !void { ... }
    };
}

pub const NumberStack = Stack(f64);       // class NumberStack { push(item: number): void }
pub const StringStack = Stack([]const u8); // class StringStack { push(item: string): void }
```

`.d.ts` khai báo hai class cụ thể - ở runtime đó là hai constructor khác
nhau, mỗi cái kiểm tra kiểu phần tử của riêng nó (`NumberStack` từ chối
chuỗi) - cùng một `interface Stack<T>` chung mà cả hai `implements`, nên
viết được code generic cho mọi bản:

```ts
export interface Stack<T> { push(item: T): void; pop(): T | null; size(): number; takeAll(other: Stack<T>): void }
export declare class NumberStack implements Stack<number> { ... }
export declare class StringStack implements Stack<string> { ... }

function drain<T>(stack: Stack<T>): T[] { ... }   // dùng được cho cả hai
```

Interface chỉ gồm các member mà mọi bản đều có cùng dạng generic (kiểu
tham số được nhận ra theo tên trong chữ ký member). Tên tham số kiểu
(`T`), tên tham số và doc comment lấy từ hàm `Stack`.

**Kế thừa bằng composition.** Zig không có kế thừa, nên class con *nhúng* class cha:

```zig
pub const Dog = struct {
    pub const napi_extends = Animal;
    animal: Animal,          // đúng một field kiểu cha
    tricks: u32 = 0,

    pub fn init(name: []const u8) !Dog { return .{ .animal = try Animal.init(name, 4) }; }
    pub fn learn(self: *Dog) u32 { ... }
};
```

Phía JS là `class Dog extends Animal` thật: `dog instanceof Animal`, gọi được
method/field của `Animal`, override được, class JS kế thừa tiếp được, và hàm
nhận `*Animal` chấp nhận cả `Dog`.

**Class và thuộc tính định nghĩa lúc chạy (1.10).** Khi member chỉ biết lúc
chạy, `napi.defineClass(env, name, constructor, properties)` và
`napi.defineProperties(object, properties)` nhận danh sách `napi.Property`
(`.method`, `.accessor`, `.value`, khoá chuỗi hoặc symbol, `.with(.{ .static
= true, ... })`). Hàm được chuyển đổi như hàm export. Zig không có closure,
nên một thuộc tính có thể gắn với dữ liệu: `napi.bind(env, value)` chuyển giá
trị vào vùng nhớ của env, hàm gắn với nó nhận `*D` làm tham số đầu; dữ liệu
được giải phóng (`D.deinit`) khi env tắt, không phải khi GC.

```zig
fn scaled(scale: *const Scale, this: napi.This) !f64 { ... }

pub fn defineUnitClass(env: napi.Env, name: []const u8) !napi.Value {
    const scale = try napi.bind(env, Scale{ .factor = 2 });
    return napi.defineClass(env, name, constructUnit, &[_]napi.Property{
        .method("toBase", toBase, null),
        .accessor("scaled", scaled, setFactor, scale),
    });
}
```

### Iterator và AsyncIterator

```zig
const Fib = struct {
    a: u64 = 0, b: u64 = 1, left: u32,
    pub fn next(self: *Fib) ?u64 { ... }      // null = kết thúc
};

pub fn fibonacci(count: u32) napi.Iterator(Fib) {
    return .{ .state = .{ .left = count } };
}
```

```js
for (const n of addon.fibonacci(10)) { ... }   // lười, từng phần tử một
```

`napi.AsyncIterator(Iter)` giống hệt nhưng mỗi lần `next` chạy trên thread
pool, phía JS dùng `for await` — hợp với đọc file, giải nén, parse theo từng
phần. Nó cũng là nguồn cho stream: `stream.Readable.from(it)` hoặc
`ReadableStream.from(it)`.

```zig
pub fn lines(path: []const u8) !napi.AsyncIterator(LineReader) { ... }
```

```js
for await (const line of addon.lines('big.log')) { ... }   // không chặn event loop
```

**Đọc trước có giới hạn (backpressure).** `return .{ .state = ..., .read_ahead = 16 };`:
producer tiếp tục chạy trên pool trong lúc consumer bận, tới khi có 16 phần tử
chờ sẵn thì dừng (không giữ thread nào) và chạy tiếp ngay khi consumer lấy bớt.
Mặc định (`0`) mỗi `next()` chạy đúng một bước.

**Chờ mà không giữ thread (1.6; ổn định từ 1.7).** Producer phải chờ (tin nhắn,
timer, socket) có thể nhận `napi.Waker` và trả `napi.Poll`, như stream bên dưới:

```zig
pub fn next(self: *Inbox, alloc: Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
    if (self.empty()) {
        self.waker = waker;      // ai đẩy tin vào sẽ gọi waker.wake()
        return .pending;         // trả thread về pool
    }
    return .{ .ready = try self.take(alloc) };   // null = hết
}
```

`return()` (thoát `for await`, `Readable.from(it).destroy()`, huỷ
`ReadableStream.from(it)`) kết thúc bước đang chờ; iterator bị bỏ mặc mà
bước đọc trước (`read_ahead`) đang chờ thì được thu gom. Ví dụ: `Feed` trong
`examples/async`.

**`throw()` (1.12; ổn định từ 1.13).** `it.throw(err)` của một `AsyncIterator`: nếu `Iter` có
hook `pub fn throw(self: *Iter, [alloc,] thrown: napi.Captured) ...` thì hook
chạy trên pool như một bước (theo thứ tự sau các `next()` trước nó) và trả về
một phần tử (`?Item`: iterator chạy tiếp), `null` (kết thúc), lỗi, hoặc
`napi.Outcome(?Item)` với `.threw` để reject bằng chính giá trị đã ném; không
có hook thì iterator kết thúc và Promise reject bằng đúng giá trị đó
(`undefined`, symbol, ... cũng vậy). `return(v)` trả `{ value: v, done: true }`.

### Generator class (1.12; ổn định từ 1.15)

Một class mà instance chính là iterator: thêm `pub const napi_iterator =
.sync;` (hoặc `.async`). `next`, `ret`, `throw` của struct là *hook*, không phải
method:

```zig
pub const Fib = struct {
    current: u64 = 0,
    following: u64 = 1,

    pub const napi_iterator = .sync;

    pub fn init() Fib { return .{}; }

    /// next(n): bỏ qua n số trước; null = kết thúc.
    pub fn next(self: *Fib, skip: ?u32) ?u64 { ... }
    /// Tuỳ chọn: return(value) - giá trị trả về là value của kết quả cuối.
    pub fn ret(self: *Fib, reason: ?[]const u8) ?[]const u8 { ... }
    /// Tuỳ chọn: throw(err) - một phần tử (chạy tiếp), null (hết), lỗi,
    /// hoặc napi.Outcome(?u64) với .threw để ném lại.
    pub fn throw(self: *Fib, thrown: napi.Captured) napi.Outcome(?u64) { ... }
};
```

```js
const fib = new Fib()
fib.next()                         // { value: 1, done: false }
fib instanceof Iterator            // true: prototype kế thừa Iterator.prototype
[...new Fib().take(5)]             // iterator helper (khi runtime có)
fib.return('bye')                  // { value: 'BYE', done: true }
fib.next()                         // { done: true }
```

Class có `next(value?)`, `return(value?)`, `throw(e?)` và `[Symbol.iterator]()`
(trả `this`) trên prototype; prototype kế thừa `%IteratorPrototype%`
(`Iterator.prototype` nơi có global đó; Node.js 20 không có helper nhưng
`for...of` vẫn chạy). Hook được gọi như method (nhận `napi.Env`, `Allocator`,
`napi.This`), với tối đa một tham số JS được chuyển đổi *trước* khi chạy: giá
trị sai kiểu ném lỗi mà không làm gì cả. Khi đã kết thúc (`next` trả `null`,
`return()`, hook lỗi, `throw` kết thúc), `next()` trả `{ done: true }` mà không
gọi hook nữa, `return(v)` trả `{ value: v, done: true }`, `throw(e)` ném lại
`e`. Không có hook `ret`/`throw` thì `return()`/`throw()` chỉ đóng generator
(`throw` ném lại đúng giá trị). Kết quả không có giá trị là `{ done: true }`
(như napi-rs).

`.async`: `next`/`return`/`throw` trả Promise, `[Symbol.asyncIterator]()` trả
`this`, hook chạy trên thread pool lần lượt từng bước theo thứ tự gọi - đúng
cơ chế của `napi.AsyncIterator` (`next` có thể nhận `napi.Waker` và trả
`napi.Poll`); tham số của hook được chuyển đổi trên thread JS (không được là
`napi.Value`; `napi.Captured` giữ giá trị JS bất kỳ); từ 1.13 prototype kế thừa
`%AsyncIteratorPrototype%` (lấy qua async iterator của `ReadableStream`, không
chạy script; runtime không có thì không kế thừa gì). Trong lúc một bước chạy,
instance được giữ sống, nhưng các method khác của nó có thể chạy đồng thời trên
thread JS: phần dùng chung phải qua atomic hoặc khoá. `.d.ts`: class
`implements Iterator<Y, R, N>` / `AsyncIterator<Y, R, N>` (bỏ `implements` khi
`ret` nhận kiểu khác giá trị cuối) với các member của giao thức. Ví dụ: `Fib`,
`Letters` trong `examples/class`, `Inbox` trong `examples/async`.

Từ 1.15 (ổn định từ 1.18) generator class dùng được với `napi_extends` ở cả hai phía:

```zig
/// Class thường kế thừa generator class: thừa hưởng giao thức của Fib.
pub const ScaledFib = struct {
    pub const napi_extends = Fib;
    fib: Fib,
    factor: u32,
    pub fn scaled(self: *const ScaledFib) u64 { return self.fib.current * self.factor; }
};

/// Generator class kế thừa class thường: có next/return/throw riêng.
pub const Countdown = struct {
    pub const napi_extends = Tape;
    pub const napi_iterator = .sync;
    tape: Tape,
    left: u32,
    pub fn next(self: *Countdown) ?u32 { ... }
};
```

- Class thường kế thừa generator class: hook của class gốc chạy trên phần
  class gốc được nhúng, prototype đi qua prototype của class gốc tới
  `Iterator.prototype` (có iterator helper).
- Generator class kế thừa class thường: `next`/`return`/`throw` và
  `[Symbol.iterator]` nằm trên prototype của nó, còn cha của prototype là
  prototype của class gốc (một prototype chỉ có một cha, và `instanceof` class
  gốc phải đúng): `for...of`, `for await`, spread chạy được; iterator helper thì
  không (dùng `Iterator.from(x)`).
- Generator class kế thừa generator class cùng loại (`.sync` với `.sync`,
  `.async` với `.async`, có thể qua class thường ở giữa): hook của class con
  thay hook của class gốc và phải giữ nguyên kiểu (cùng kiểu phần tử, không có
  hoặc cùng kiểu giá trị cuối, cùng kiểu tham số) - sai thì báo lỗi lúc biên
  dịch, vì `.d.ts` sẽ không type-check được.

Mỗi generator class trong chuỗi có trạng thái riêng (bản async có engine
riêng) trong instance. Ví dụ: `Countdown`, `ScaledFib`, `EvenFib`, `Ticker`,
`DoubleTicker` trong `examples/class`.

### Stream: Sink và Duplex

```zig
const FileSink = struct {
    file: std.fs.File,
    pub fn write(self: *FileSink, chunk: napi.Bytes) !void { try self.file.writeAll(chunk.data); }  // trên thread pool
    pub fn close(self: *FileSink) !void { ... }   // tuỳ chọn: hết dữ liệu
    pub fn deinit(self: *FileSink) void { self.file.close(); }
};

pub fn fileSink(path: []const u8) !napi.Sink(FileSink) {
    return .{ .state = .{ .file = try open(path) }, .high_water_mark = 4 };
}
```

```js
await stream.pipeline(source, addon.fileSink('out.bin'))   // WritableStream
const node = Writable.fromWeb(addon.fileSink('out.bin'))   // stream.Writable của Node
```

`napi.Sink(S)` là một `WritableStream`: mỗi chunk được chuyển đổi (copy) trên
thread JS rồi `write` chạy trên thread pool, từng chunk một; `high_water_mark`
giới hạn hàng đợi (backpressure qua `writer.ready` / giá trị trả về của
`write()`). Lỗi trả về làm stream lỗi; `abort` (tuỳ chọn) chạy khi stream bị
huỷ sớm.

`napi.Duplex(D)` có thêm `next(self) !?Out` và trả về cặp `{ readable, writable }`
(dùng với `readable.pipeThrough(pair)` hoặc `Duplex.fromWeb(pair)`). `next` trả
`null` nghĩa là "chưa có gì cho tới lần write sau"; sau `close` thì `null` kết
thúc readable — đúng hình dạng của một transform (parser, nén, tách dòng). Mọi
bước chạy trên pool, lần lượt, nên `D` không cần khoá. Một write chỉ chạy khi
readable đã đọc hết đầu ra của write trước, nên reader chậm sẽ giữ writer lại;
lỗi ở một phía làm lỗi cả hai phía. Ví dụ: `examples/async` (`Tally`, `lineSplitter`).

**Duplex đọc/ghi đồng thời (kiểu socket).** Khai báo `pub const napi_duplex = .concurrent;`
trong `D` thì hai phía độc lập như hai chiều của một socket:

```zig
const Connection = struct {
    pub const napi_duplex = .concurrent;
    ...
    pub fn write(self: *Connection, msg: []const u8) !void { ... }     // có thể chờ (ví dụ khi đầy)
    pub fn next(self: *Connection, alloc: Allocator) !?[]const u8 { ... } // có thể chờ dữ liệu; null = hết
    pub fn close(self: *Connection) void { ... }                       // half-close phía ghi
    pub fn abort(self: *Connection) void { ... }                       // trên thread JS: đánh thức next/write đang chờ
};
```

Một bước đọc và một bước ghi chạy *cùng lúc* trên hai thread của pool (phần
dùng chung cần đồng bộ), `next` được phép chặn tới khi có dữ liệu, và
backpressure tách riêng từng phía: readable đọc theo yêu cầu (hoặc trước
`readable_high_water_mark` phần tử), writable xếp hàng
`writable_high_water_mark` chunk, không phía nào chờ phía kia. Lỗi, `abort`
hay `cancel` ở một phía làm lỗi cả hai và gọi `abort` ngay trên thread JS
để đánh thức bước đang chờ. Ví dụ: `pipe()` trong `examples/async`,
`loopback()` trong `examples/wasm-threads`.

**Chờ mà không giữ thread (1.5; ổn định từ 1.6).** Một `next`/`write` bị chặn giữ
một thread của pool, nên số stream chờ cùng lúc không được vượt số thread.
Thay vì chặn, bước đó có thể nhận `napi.Waker` và trả về `napi.Poll`:

```zig
pub fn next(self: *Connection, alloc: Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
    // ... khoá
    if (self.received.items.len == 0 and !self.closed) {
        self.waker = waker;      // thread nhận dữ liệu sẽ gọi waker.wake()
        return .pending;         // trả thread về pool
    }
    return .{ .ready = try self.take(alloc) };   // null = hết
}
pub fn write(self: *Connection, waker: napi.Waker, msg: []const u8) !napi.Poll(void) { ... }
```

`.pending` trả thread về pool; `waker.wake()` (gọi từ thread bất kỳ) làm bước
đó chạy lại. Wake đến trong lúc bước còn chạy không bị mất. Bao nhiêu stream
chờ cùng lúc cũng được, bất kể kích thước pool; lỗi/abort/cancel kết thúc
bước đang chờ. Ví dụ: `channel()` trong `examples/async`, `mailbox()` trong
`examples/wasm-threads`.

Từ 1.6 (ổn định từ 1.7) `napi.Sink` cũng vậy: `write(self, [alloc,] waker, chunk) !napi.Poll(void)`
chờ chỗ trống, và `close(self, [alloc,] waker) !napi.Poll(void)` - ở Sink và
duplex đồng thời - có thể chờ dữ liệu được xả hết (flush). `writer.abort(lý do)`
kết thúc bước đang chờ ngay (qua `controller.signal`), rồi `abort` của Sink
chạy. Ví dụ: `Outbox` trong `examples/async`.

**Lý do huỷ (1.6).** Khi stream bị huỷ (lỗi, `writer.abort(lý do)`,
`readable.cancel(lý do)`), một `write`/`close` vẫn đang chạy hay đang chờ sẽ
reject đúng với lý do đó - kể cả khi nó trả lỗi riêng vì `abort` đánh thức nó -
thay vì một lỗi `Aborted` chung chung. Ở duplex đồng thời, `writer.abort()`
huỷ stream ngay cả khi một `write` đang chặn (trước đây phải đợi write xong).

**Tạo `ReadableStream` của JS từ Zig (1.11).** `napi.ReadableStream(Iter)`
nhận đúng `Iter` của `AsyncIterator` (`next` chạy trên thread pool, có thể
dùng `napi.Poll`) và trả về một `ReadableStream<Item>` dựng thẳng bằng
`new ReadableStream({ pull, cancel }, { highWaterMark })` - không cần
`ReadableStream.from`, nên chạy cả trên Node.js 20. Stream tự kéo: mỗi lần
hàng đợi ít hơn `high_water_mark` (mặc định 1; 0: chỉ khi có `read()` đang
chờ) thì chạy một bước, nên reader chậm giữ nhà sản xuất lại mà không giữ
thread nào. `null` đóng stream, lỗi Zig làm stream lỗi (`read()` reject với
đúng lỗi đó), `cancel` kết thúc vòng lặp như `return()`; stream đã kết thúc
thả iterator ra để `deinit` chạy khi nó bị thu gom. `.class` dựng một lớp
`ReadableStream` khác (polyfill, lớp con).

```zig
pub fn lines(path: []const u8) !napi.ReadableStream(Lines) {
    return .{ .state = .{ .file = try open(path) }, .high_water_mark = 4 };
}
```

```js
await addon.lines('big.log').pipeTo(destination)
```

**Đọc `ReadableStream` của JS (1.9; ổn định từ 1.10).** Tham số
`napi.ReadableStreamReader(T)` khoá stream (`getReader()`), rồi
`reader.next(alloc, waker)` - trong hàm work của một `napi.Async` dùng
`napi.Poll` - đọc từng chunk (chuyển đổi như `T` trên thread JS): `.pending`
khi lần đọc đang chờ JS, `.returned` với chunk hoặc `null` (hết), `.threw`
với đúng lỗi của stream. Chỉ đọc khi được hỏi, nên `highWaterMark` của stream
quyết định nguồn chạy trước bao xa. `cancel(lý do)` (mọi thread) và
`cancelNow(env, lý do)` (thread JS; `cancel` của nguồn chạy xong trước khi
trả về) kết thúc reader ngay, đánh thức cả lần đọc không bao giờ settle.
`share()` cho thêm một handle (để huỷ từ chỗ khác); task `Async` nhận reader
thì sở hữu và giải phóng nó.

```zig
const Reader = napi.ReadableStreamReader(napi.Bytes);

fn countWork(alloc: Allocator, waker: napi.Waker, reader: Reader, n: *u32) !napi.Poll(napi.Outcome(u32)) {
    while (true) switch (reader.next(alloc, waker)) {
        .pending => return .pending,
        .ready => |step| switch (try step) {
            .returned => |chunk| if (chunk == null) return .{ .ready = .{ .returned = n.* } } else n.* += 1,
            .threw => |err| return .{ .ready = .{ .threw = err } },
        },
    };
}
```

### Async và thread

```zig
fn work(alloc: std.mem.Allocator, text: []const u8, times: u32) ![]const u8 { ... }

pub fn shout(text: []const u8, times: u32) napi.Async([]const u8) {
    return .spawn(work, .{ text, times });
}
```

Hàm `work` chạy trên thread pool của libuv. Arena của lần gọi được chuyển cho
task và sống tới khi Promise hoàn tất, nên chuỗi/slice đối số dùng được trực
tiếp trong worker, và kết quả có thể cấp phát từ `alloc`. Lỗi trả về sẽ reject Promise.
Từ 1.10, nếu bật `pub const napi_async_stack_traces = true;` trong file
gốc, lỗi đó mang stack của nơi gọi `shout` (napi-zig ghi lại stack khi task
bắt đầu, chỉ định dạng khi reject; tốn vài micro giây mỗi task trên V8 nên
mặc định tắt). Lỗi do
JS ném (giá trị của `napi.Outcome`, `signal.reason`) giữ nguyên stack của nó.

```zig
const Progress = napi.ThreadsafeFunction(fn (u32, []const u8) void);

pub fn watch(cb: Progress) !void {
    errdefer cb.release();
    const t = try std.Thread.spawn(.{}, worker, .{cb});
    t.detach();
}

fn worker(cb: Progress) void {
    defer cb.release();
    cb.call(.{ 1, "tick" }) catch {};   // đối số được deep-copy sang thread JS
}
```

**Lấy kết quả của callback JS (1.8).** Khi chữ ký có kiểu trả về, thread gọi
có thể chờ giá trị JS trả về - hoặc exception nó ném:

```zig
const Ask = napi.ThreadsafeFunction(fn (u32) i64);   // JS: (n) => number | Promise<number>

fn sumWork(alloc: Allocator, ask: Ask, count: u32) !napi.Outcome(i64) {
    defer ask.release();
    var sum: i64 = 0;
    for (0..count) |i| switch (try ask.callWait(alloc, .{@intCast(i)})) {   // chặn thread này
        .returned => |n| sum += n,
        .threw => |thrown| return .{ .threw = thrown },   // Promise reject đúng giá trị JS đã ném
    };
    return .{ .returned = sum };
}

pub fn sumAnswers(count: u32, ask: Ask) napi.Async(napi.Outcome(i64)) {
    return .spawn(sumWork, .{ ask, count });
}
```

Callback trả Promise (hay thenable) thì lời gọi chờ nó settle; kết quả được
chuyển đổi trên thread JS (sai kiểu thì thành exception `TypeError`).
`start(args)` trả về `Pending` để `wait`, `timedWait(alloc, ns)` hoặc
`poll(alloc, waker)` - trong hàm work có `napi.Waker` thì không thread nào
bị giữ trong lúc JS chạy. Đừng chờ trên chính thread JS (sẽ deadlock: trả
`error.WouldDeadlock`). Đối số có thể là lỗi Zig (`?anyerror` cho callback
kiểu err-first: `null` hoặc một `Error`) và `napi.Captured` - một giá trị JS
bất kỳ, giữ lại trên thread JS và trả về JS nguyên vẹn (exception giữ class,
`cause`, thuộc tính riêng). Ví dụ: `sumAnswers`, `rewriteAsync`,
`reportFrom`, `echoLater` trong `examples/async`.

**Huỷ bằng `AbortSignal`:**

```zig
fn searchWork(token: napi.CancelToken, data: []const u8) !usize {
    for (data, 0..) |byte, i| {
        if (i % 4096 == 0 and token.isCancelled()) return error.Cancelled;
        ...
    }
}

pub fn search(data: []const u8, signal: ?napi.AbortSignal) napi.Async(usize) {
    return napi.Async(usize).spawn(searchWork, .{data}).cancelOn(signal);
}
```

Khi signal abort, Promise reject với `signal.reason`; task còn trong hàng đợi sẽ không chạy.
Nếu signal abort khi hàm work đã chạy xong nhưng kết quả chưa được chuyển sang
JS, kết quả bị bỏ và được giải phóng (từ 1.13; trước đó bị rò rỉ): `napi.External`,
`napi.OwnedBuffer`, `napi.ExternalString`, iterator/stream (`deinit`), instance
class trả theo giá trị (`deinit`), kể cả khi nằm trong struct, mảng, optional.

**Task chờ mà không giữ thread (1.7; ổn định từ 1.8).** Hàm work nhận thêm
`napi.Waker` và trả `napi.Poll(T)` có thể trả `.pending` khi phải chờ một
sự kiện bên ngoài (tin nhắn, thiết bị, thread khác): thread của pool được
trả lại, và hàm work chạy lại (cùng đối số, cùng arena) khi có ai gọi
`waker.wake()` - từ thread bất kỳ:

```zig
fn nextJobWork(waker: napi.Waker, queue: *JobQueue) !napi.Poll(Job) {
    queue.mutex.lock(); defer queue.mutex.unlock();
    if (queue.pop()) |job| return .{ .ready = job };
    queue.waiter = waker;          // ai đẩy job vào sẽ gọi waiter.wake()
    return .pending;               // trả thread về pool
}

pub fn nextJob(signal: ?napi.AbortSignal) napi.Async(Job) {
    return napi.Async(Job).spawn(nextJobWork, .{&queue}).cancelOn(signal);
}
```

Bao nhiêu task chờ cùng lúc cũng được, bất kể kích thước pool (libuv hay pool
wasm). Wake đến khi hàm còn đang chạy không bị mất; task đang chờ giữ process
sống; abort `signal` thì Promise reject ngay với `signal.reason` mà không chạy
lại hàm. Waker gọi muộn (sau khi task xong) là vô hại, nên có thể để nó đăng ký
ở nơi gọi. Ví dụ: `latchWait` trong `examples/async`, `gateWait` trong
`examples/wasm-threads`.

**Không cần tự giữ waker (1.15; ổn định từ 1.18).** `napi.Latch(T)` là sự kiện một
lần mang theo giá trị: `set` từ thread bất kỳ, `task()` là `napi.Async(T)` chờ
nó mà không giữ thread, `poll(waker)` cho hàm work hay bước stream của bạn,
`wait` / `timedWait` cho thread native. `napi.Channel(T)` là hàng đợi có giới
hạn từ nhiều bên gửi (`send`, `sendWait` chặn khi đầy, `pollSend` chờ như một
bước; từ 1.16 các hàm chặn - `wait`, `timedWait`, `sendWait`, `nextWait` - gọi
trên thread JS trả về `error.WouldDeadlock` thay vì treo) tới một bên nhận; bên nhận chính là state của `napi.AsyncIterator`
(`for await`), hết khi bên gửi cuối cùng `deinit` hoặc `close()`. Cả hai là
handle đếm tham chiếu (`share()`, `deinit()`); ví dụ: `Gate`, `ticks`,
`Mailbox` trong `examples/async`.

**Promise từ phía Zig:** `napi.Promise(T)` làm tham số (nhận promise, thenable
hoặc giá trị thường) và `.then(ctx, onResolved, onRejected)`; `napi.Deferred(T)`
để tự `resolve`/`reject`. `env.addCleanupHook(ctx, fn)` chạy khi env/worker tắt.

**Việc ngắn trên pool:** `napi.spawnOnPool(env, func, args)` chạy một việc
fire-and-forget trên chính thread pool của `Async` thay vì một thread riêng —
hợp với việc ngắn báo kết quả qua `ThreadsafeFunction`. Trên WebAssembly đa
luồng mỗi thread là một Web Worker, nên tiết kiệm đáng kể. Việc chạy lâu hoặc
chờ JS (vòng lặp sự kiện, watcher) vẫn nên dùng `spawnDetached`. Từ 1.8
việc phải chờ có thể nhận `napi.Waker` và trả `napi.Poll(void)` như hàm work
của `Async`: `.pending` trả thread về pool, `waker.wake()` chạy lại nó
(`waitAtPoolGate` trong `examples/async`).

**Thread tự tạo:** dùng `napi.spawnDetached(func, args)` thay cho
`std.Thread.spawn(...).detach()` — giống nhau trên native, và an toàn trên
WebAssembly đa luồng (`wasm32-wasi` + `atomics`), nơi `Async` và
`ThreadsafeFunction` cũng chạy được ([examples/wasm-threads](examples/wasm-threads/README.md)).

### Callback, giá trị thô, lỗi

```zig
pub fn mapInts(alloc: Allocator, items: []const i32, f: napi.Function(fn (i32) i32)) ![]i32 {
    const out = try alloc.alloc(i32, items.len);
    for (items, out) |item, *slot| slot.* = try f.call(.{item});   // exception JS tự lan truyền
    return out;
}

pub fn checkedSqrt(env: napi.Env, x: f64) !f64 {
    if (x < 0) return env.throw(.range_error, "cannot take the square root of {d}", .{x});
    return @sqrt(x);
}

pub fn inspect(v: napi.Value) ![]const u8 {   // truy cập thẳng Node-API khi cần
    return @tagName(try v.typeOf());
}
```

**Handle tới giá trị native (1.8):** `napi.External(T)` đưa cho JS một handle
mờ (không thuộc tính, không prototype) tới một `T` trên heap; JS chỉ có thể
truyền lại nó. Handle gắn type tag theo `T` và (từ 1.13) theo tên addon, nên
external của kiểu khác hay của addon napi-zig khác - kể cả kiểu trùng tên - bị
từ chối bằng `TypeError`; khi bị thu gom thì `T.deinit` chạy. `.d.ts` ghi `ExternalObject<'T'>`.

```zig
pub fn cursorOpen(text: []const u8) !napi.External(Cursor) { return .create(.{ .text = ... }); }
pub fn cursorNext(cursor: napi.External(Cursor)) ?[]const u8 { cursor.ptr.pos += 1; ... }
```

**Hàm tạo lúc chạy:** `napi.createFunction(env, "name", func)` trả về một
hàm JS gọi `func`, chuyển đổi đối số y như hàm được export.

**Kiểu TypeScript tuỳ biến:** `napi.Typed(T, "kiểu TS")` chuyển đổi y như `T`
nhưng `.d.ts` ghi kiểu bạn chọn — hữu ích nhất cho `napi.Value` (mặc định là
`unknown`). Khai báo `pub` ở file gốc thì nó thành type alias:

```zig
pub const Primitive = napi.Typed(napi.Value, "string | number | boolean | null");
pub fn describe(value: Primitive) ![]const u8 { ... value.value ... }       // describe(value: Primitive): string
pub fn hexColor(alloc: Allocator, r: u8, g: u8, b: u8) !napi.Typed([]const u8, "`#${string}`") { ... }
```

**Lỗi chuyển đổi chỉ ra vị trí (1.13):** giá trị sai kiểu nằm sâu trong một
tham số được báo kèm đường dẫn tới nó: `lines[1].at.x: expected number, got
string` (phần tử mảng/tuple `[i]`, field, `napi.Record` `.key`, `napi.Map`
`["key"]`, tag và `value` của union). Không tốn gì khi chuyển đổi thành công.

**Dữ liệu riêng theo từng env (1.14, ổn định từ 1.16):**
`napi.InstanceData(T)` giữ một giá trị `T` của addon cho mỗi env (thread
chính, mỗi worker) - tạo khi dùng lần đầu, `T.deinit` chạy khi env tắt.
napi-zig giữ trạng thái của chính nó bằng `napi_set_instance_data`, nên addon
**không được** gọi hàm đó (kể cả `napi.c.napi_set_instance_data`): nó sẽ ghi
đè trạng thái của napi-zig (class, `Captured`, waker... hỏng); bản build an
toàn (Debug, ReleaseSafe) panic kèm giải thích khi phát hiện.

```zig
const Stats = struct {
    calls: u32 = 0,
    pub fn deinit(self: *Stats) void { ... }   // khi env (worker) tắt
};

pub fn hit(env: napi.Env) !u32 {
    const stats = try napi.InstanceData(Stats).getOrInit(env);   // get, set, take
    stats.calls += 1;
    return stats.calls;
}
```

Kiểu riêng có thể tự định nghĩa cách chuyển đổi bằng `fromNapi` / `toNapi` /
`napi_ts` (xem [ARCHITECTURE.md](ARCHITECTURE.md)). Toàn bộ C ABI có ở `napi.c`.

## Runtime được hỗ trợ

Addon napi-zig là addon Node-API thông thường, nên chạy được ở mọi nơi cài đặt
Node-API. CI chạy toàn bộ bộ test ví dụ trên từng runtime:

| Runtime | Trạng thái | Ghi chú |
| --- | --- | --- |
| Node.js >= 18.17 | ổn định | Linux, macOS, Windows; cả hai kiểu binding; CI chạy Node.js 22 và 24 (và 20 trên Linux); cả trên arm64 (Linux, Windows), Windows 32-bit (Node.js 32-bit) và ARM 32-bit (`arm-linux-gnueabihf`, qua QEMU) |
| Electron | ổn định | main, renderer, utility process; cả dynamic lẫn import binding (từ 1.5; trên Windows delay-load từ `electron.exe`) |
| Bun | ổn định (từ 1.4) | mọi ví dụ (native + wasm), cả hai kiểu binding, trên Linux, macOS, Windows |
| Deno 2 | ổn định (từ 1.4) | như Bun; `hostInfo().release` là `"Deno"` |
| WebAssembly (emnapi) | ổn định (từ 1.5) | Node.js, Bun, Deno (cả bộ test của các ví dụ native build ra wasm); trình duyệt Chromium, Firefox, WebKit; giới hạn: [docs/API.md](docs/API.md#webassembly) |

Khác biệt đã biết: Bun và Deno không tự kiểm tra `this` của method native như
V8 trong Node.js, nên napi-zig tự kiểm tra (type tag) trên các runtime này
(getter/setter thì V8 cũng không kiểm tra, nên napi-zig luôn tự kiểm tra trên
mọi runtime);
hệ quả là `Base.prototype.method.call(derived)` chạy được ở đó. Bun quét stack
theo kiểu conservative, nên finalizer (`deinit`) của object còn được tham chiếu
từ stack có thể chạy muộn hơn. Từ 1.4, trên Windows addon import binding được
*delay-load*: không import gì từ `node.exe`, mỗi hàm Node-API được tìm ở lần
gọi đầu trong file thực thi của process (`node.exe`, `bun.exe`, `deno.exe`...)
hoặc `node.dll`/`libnode.dll` - như delay-load hook của node-gyp - nên chạy
được trên Bun, Deno và host đổi tên mà không cần `--dynamic-host`. Chi tiết:
[docs/API.md](docs/API.md#runtimes).

## Đóng gói và publish npm

```sh
napi-zig build --all        # build mọi target trong package.json "napi.targets"
napi-zig artifacts          # tạo npm/<target>/package.json (os/cpu/libc) + optionalDependencies
                            # (--out-dir: nơi build --out-dir ghi binary; --clean: xoá gói của target đã bỏ)
napi-zig publish --dry-run  # kiểm tra; bỏ --dry-run để publish thật
napi-zig doctor             # kiểm tra Zig, Node.js, package.json, build.zig.zon, npm/ (1.17)
```

Version của gói chính, các gói `npm/<target>/` và pin trong
`optionalDependencies` phải giống nhau (`publish` từ chối nếu lệch).
Project tạo bằng `napi-zig new` có script `"version": "napi-zig version"`
(1.17), nên `npm version patch && git push --follow-tags` tăng version, đồng
bộ các gói nền tảng rồi commit và tag; không dùng `npm version` thì
`napi-zig version patch` tự tăng tất cả.

Bố cục giống các addon prebuilt phổ biến: gói chính chứa `index.js` (loader
chọn binary theo nền tảng) và `index.d.ts`; mỗi nền tảng là một gói
`<name>-<target>` trong `optionalDependencies`. `publish` đẩy các gói nền tảng
trước, gói chính sau cùng; gói nào đã có trên registry (`npm view`) thì bỏ
qua, nên nếu publish dừng giữa chừng (lỗi mạng, rate limit) chỉ cần chạy lại.

| Target | Ghi chú |
| --- | --- |
| `linux-x64-gnu`, `linux-arm64-gnu` | glibc >= 2.28 (đổi bằng `--glibc`) |
| `linux-x64-musl`, `linux-arm64-musl` | Alpine |
| `darwin-x64`, `darwin-arm64` | |
| `darwin-universal` | gộp hai bản trên thành một file fat Mach-O (không cần `lipo`, chạy được trên mọi host) |
| `win32-x64`, `win32-arm64` | |
| `linux-arm-gnueabihf` | ARM 32-bit (Raspberry Pi OS 32-bit, Node.js `linux-armv7l`) |
| `linux-riscv64-gnu` | RISC-V 64-bit (Node.js từ bản phân phối hoặc bản build không chính thức) |
| `win32-ia32` | Windows 32-bit: Node.js 22 trở xuống |
| `freebsd-x64` | FreeBSD |
| `android-arm64` | Node.js trên Termux; cần Android NDK (`ANDROID_NDK_HOME`) vì Zig không kèm libc của Android |
| `wasm32-wasi` | chạy qua emnapi trên mọi nền tảng — xem [examples/wasm](examples/wasm/README.md). Ổn định (trong CLI từ 1.6) |
| `wasm32-wasi-threads` | như trên, có thread: `Async` (thread pool), `ThreadsafeFunction`, stream; chạy được trên Node.js, Bun, Deno và trình duyệt — xem [examples/wasm-threads](examples/wasm-threads/README.md) |

**Trình duyệt và bundler (1.7; ổn định từ 1.8).** Gói wasm còn có
`<name>.<target>.browser.mjs`: một ES module tải `.wasm` qua
`new URL('./<file>.wasm', import.meta.url)` (mẫu mà webpack và Vite
hiểu), khởi tạo khi import (`import addon from '<gói>'`, top-level await)
và export `load(options)` để tạo instance khác; kèm một WASI tối giản cho
trình duyệt (console, đồng hồ, số ngẫu nhiên; không có file). `exports` của
gói chọn loader CommonJS cho Node.js, Bun, Deno (điều kiện `node`) và ES
module cho trình duyệt/bundler (`browser`, `import`). Project mới có thêm
`browser.mjs` (re-export một gói wasm) và `exports` tương ứng: Node.js
vẫn dùng `index.js` (native trước, wasm sau). Từ 1.8 `napi-zig artifacts`
trỏ `browser.mjs` tới `wasm32-wasi` nếu có trong `napi.targets`, không thì
`wasm32-wasi-threads` (dòng đã sửa tay thì giữ nguyên). Bản threads trên trình duyệt:
thread là Web Worker dạng module (`<name>.<target>.browser-worker.mjs`),
trang phải cross-origin isolated (header `Cross-Origin-Opener-Policy:
same-origin` và `Cross-Origin-Embedder-Policy: require-corp`, để có
`SharedArrayBuffer`), và nên import addon trong một worker vì main thread
của trang không được chặn.

**Bundler (1.15).** CI build một app dùng hai gói wasm bằng Vite (cả dev
server), webpack, Rollup và esbuild rồi chạy trên Chromium
(`zig build test-bundlers`). Vite (cần `worker: { format: 'es' }`) và
webpack dùng thẳng `import addon from '<gói>'`: chúng tự chép `.wasm` và
đóng gói worker. esbuild và Rollup không chép file trong
`new URL(..., import.meta.url)`, nên gói wasm có thêm `'<gói-wasm>/load'`
(chỉ có `load()`, không khởi tạo khi import), `'<gói-wasm>/wasm'` (file
`.wasm`, cho loader asset: esbuild `loader: { '.wasm': 'file' }`, Rollup
`@rollup/plugin-url`) và với bản threads `'<gói-wasm>/worker'` (build thành
một entry point riêng); `load({ wasm, worker })` nhận URL của chúng:

```js
import { load } from 'my-addon/wasm32-wasi-threads/load'
import wasm from 'my-addon/wasm32-wasi-threads/wasm'
const addon = await load({
  wasm: new URL(wasm, import.meta.url),
  worker: new URL('./addon-thread.js', import.meta.url), // entry 'my-addon/wasm32-wasi-threads/worker'
})
```

Từ 1.16 gói chính re-export các entry đó thành `'<gói>/<target>/load'`,
`/wasm`, `/worker` (`napi-zig artifacts` ghi vào `wasm/<target>/` và thêm
vào `exports`), nên app cài bằng pnpm - vốn không import được gói wasm, một
dependency của gói chính - vẫn dùng được; các entry có khai báo TypeScript
(`load(options): Promise<Addon>`). Parcel (1.16): gọi `await load()` từ
`'<gói>/<target>/load'` trong một hàm (dev server và worker classic của
Parcel không chạy được top-level await của browser entry); cấu hình
`package.json` xem [docs/API.md](docs/API.md#bundlers).

**Gói WebAssembly (1.6).** `napi-zig build --target wasm32-wasi` ghi
`<name>.wasm32-wasi.wasm` kèm loader `<name>.wasm32-wasi.cjs`; `artifacts` tạo
gói `<name>-wasm32-wasi` (file `.wasm`, loader là `main`, phụ thuộc
`@emnapi/core` và `@emnapi/runtime`; bản threads thêm worker và
`@emnapi/wasi-threads`). Gói wasm không giới hạn `os`/`cpu` nên cài được ở
mọi nơi, và `index.js` thử binary native của nền tảng trước, rồi
`wasm32-wasi-threads`, rồi `wasm32-wasi` - ví dụ trên một nền tảng hay CPU
không có bản build. Từ 1.7 loader đọc giới hạn bộ nhớ của bản threads
(`wasm_initial_memory` / `wasm_max_memory` trong `build.zig`) từ chính file
`.wasm`, nên không cần khai báo lại; `"napi": { "wasm": { "initialMemory",
"maxMemory" } }` vẫn được nhận, nhưng chỉ để ghi đè.

**Electron / host đổi tên:** build với `--dynamic-host`
(`host_binding = .dynamic` trong `addAddon`). Addon sẽ tự tìm mọi hàm Node-API
trong process đang chạy lúc load, trên mọi hệ điều hành. Thứ tự tìm trên
Windows: file thực thi → `node.dll`/`libnode.dll` → mọi module đã nạp; hàm nào
host không có sẽ báo lỗi rõ tên thay vì crash. CI nạp addon trong Electron thật
(main, renderer, utility process) trên Linux, macOS và Windows. Xem [examples/electron](examples/electron/README.md).
Từ 1.4 bản import binding mặc định cũng không còn gắn với `node.exe` (xem
trên), và từ 1.5 CI nạp cả bản đó trong Electron thật: trên Windows các hàm
được tìm trong `electron.exe`.

## Hiệu năng

`zig build bench` so sánh với C viết tay trên Node-API, napi-rs 3 và JS thuần
(`zig build bench-bun` chạy cùng bộ đo trên Bun; chi tiết và cách đọc:
[bench/README.md](bench/README.md)). Tóm tắt trên linux-x64, Node.js 22, số
thao tác mỗi giây (trung vị):

| | napi-zig | C (Node-API) | napi-rs 3 |
| --- | ---: | ---: | ---: |
| `add(1, 2)` | 21.2M | 28.4M | 13.7M |
| `greet('napi-zig')` | 9.6M | 6.5M | 5.6M |
| `counter.inc()` (method) | 16.8M | 19.5M | 4.1M |
| `sumBuffer(64 KiB)` (`@Vector`) | 568.6k | 336.0k | 153.3k |
| `upperAscii` (chuỗi UTF-8 64 KiB vào và ra) | 8.6k | 5.2k | 7.1k |
| `new Particle(x, y, z)` (tạo + GC) | 702.6k | 1.5M | 605.6k |
| `summarizeOrders` (100 object lồng nhau) | 8.1k | - | 5.5k |
| `await addAsync(1, 2)` | 18.3k | 18.1k | 18.9k |
| thread-safe function, mỗi lần gọi | 1.9M | 2.2M | 1.4M |
| `for await` trên async iterator, mỗi item | 223.9k | - | 18.5k |

`for await` trên một async iterator (1000 item, mỗi bước chạy trên thread
pool) từ 1.18 nhanh hơn khoảng 8 lần so với 1.17 dưới Node.js. Từ 1.19
`napi.Sink` và `napi.Duplex` chạy các bước theo cùng cách: vòng lặp
`await writer.write()` từ khoảng 18k lên 185k chunk mỗi giây, một transform
qua `pipeThrough` từ khoảng 7k lên 66k (Node.js, chạy xen kẽ bản 1.18 và
1.19 trong một process) - xem bench/README.md. Các số trong bảng đo trên
một VM mà lúc đo việc đánh thức thread chậm hơn các lần trước (mọi bên như
nhau), nên hãy so sánh trong cùng một hàng.

Chi phí gọi hàm cách C viết tay khoảng 30% (napi-zig kiểm tra kiểu/khoảng
giá trị của mọi đối số) và nhanh hơn hoặc ngang napi-rs 3 ở hầu hết các
workload (ngoại lệ: xem bench/README.md).

Mảng lớn được chuyển đổi theo từng khối 1024 phần tử, mỗi khối trong một
handle scope riêng, nên bộ nhớ handle không tăng theo độ dài mảng (#36;
`zig build bench-handles` đo điều này).

## Kiến trúc và bố cục repo

Thư viện chia thành các tầng, tầng trên chỉ phụ thuộc tầng dưới:

```
src/
  sys/       ABI thô của Node-API (bảng chữ ký viết tay + wrapper sinh tự động),
             tìm Node-API trong process (dynamic host binding) — cũng là module `napi-sys` độc lập
  core/      Env, Value, cấu hình, quy tắc đặt tên, allocator cho wasm đa luồng
  convert/   bộ chuyển đổi Zig <-> JS, phân nhánh theo @typeInfo tại comptime
  types/     Buffer, OwnedBuffer, TypedArray, BigInt, Date, Record, Map, Function, Iterator
  async/     Async(T) + AbortSignal, Promise/Deferred, ThreadsafeFunction, spawnDetached,
             AsyncIterator, stream (Sink, Duplex)
  binding/   hàm Zig -> napi_callback, struct -> class, napi.module()
  typegen/   sinh .d.ts (mô hình comptime + tên tham số/doc từ std.zig.Ast)
  napi.zig   API công khai
build.zig    điểm vào của package; build/addon.zig = addAddon(), build/dev.zig = các bước dev
examples/    basic · class · async · buffer · electron · wasm · wasm-threads
             (mỗi ví dụ là một project độc lập: build.zig, src/lib.zig, test/, types/usage.ts)
tests/       runner Node.js / Bun / Deno, trình duyệt, kiểm tra kiểu TypeScript, các addon "phải lỗi biên dịch"
bench/       benchmark so với C, napi-rs, JS thuần
cli/         @hunghg255/napi-zig-cli: new / build / artifacts / publish
tools/       gen_c_wrappers.py (sinh lại wrapper trong src/sys/sys.zig)
docs/API.md  API công khai: phần ổn định và phần thử nghiệm
vendor/      node-api-headers (header tham khảo + file .def cho Windows)
```

Muốn tìm một tính năng: `napi.Xxx` được re-export trong `src/napi.zig`, dòng
đó chỉ thẳng tới file cài đặt. Chi tiết từng file, interface và các quyết định
thiết kế: [ARCHITECTURE.md](ARCHITECTURE.md). Hướng dẫn đóng góp:
[CONTRIBUTING.md](CONTRIBUTING.md).

## Phát triển

```sh
npm install               # tuỳ chọn: TypeScript (kiểm tra .d.ts) và emnapi (test wasm)
zig build test            # tất cả: unit + lỗi biên dịch mong đợi + Node.js (2 kiểu binding) + wasm
zig build test-unit       # chỉ phần Zig (+ kiểm tra PE import của bản build Windows)
zig build test-node       # các ví dụ, import binding (và biến thể delay-load trên Linux/macOS)
zig build test-node-dynamic   # các ví dụ + electron, dynamic host binding
zig build test-wasm       # wasm, wasm-threads và bộ test basic/class/buffer/async build ra wasm, qua emnapi
zig build test-browser    # hai bản wasm trên Chromium, Firefox, WebKit headless (cần playwright)
zig build test-bundlers   # hai gói wasm (cài như pnpm) qua Vite, webpack, Rollup, esbuild, Parcel trên trình duyệt (cần npm ci trong tests/bundlers, playwright)
zig build test-bun        # các bộ test ví dụ trên Bun (bỏ qua nếu chưa cài bun)
zig build test-deno       # các bộ test ví dụ trên Deno (bỏ qua nếu chưa cài deno)
zig build test-napi-rs-compat  # bộ test của napi-rs chạy với examples/napi-rs-compat (Node.js >= 22.6)
zig build test-electron   # ví dụ electron (mọi kiểu binding) trong Electron thật (cần gói electron; Linux: xvfb-run)
zig build bench           # benchmark
cd cli && npm test        # test CLI (scaffold, build, cross-compile, universal, publish dry-run)
python3 tools/gen_c_wrappers.py    # sau khi sửa bảng chữ ký trong src/sys/sys.zig
```

Trang tài liệu nằm trong `website/` (VitePress): `cd website && npm ci && npm run docs:dev`.

Xem [CONTRIBUTING.md](CONTRIBUTING.md) để biết quy ước commit/PR và cách thêm tính năng.

## Độ ổn định

Từ 1.0.0 dự án theo semantic versioning. [docs/API.md](docs/API.md) liệt kê
phần API **ổn định** (quy ước export, bảng ánh xạ kiểu, các kiểu `napi.*` - từ
1.4 gồm cả stream, `Typed`, generic class, getter/setter tĩnh; từ 1.5 duplex
đồng thời, `interface X<T>` chung, delay-load trên Windows -, `addAddon`,
dynamic host binding, Bun và Deno, WebAssembly (từ 1.5), lệnh CLI) và phần
**thử nghiệm** (`napi-sys`, API typegen). Từ 1.18 `napi.Latch(T)` /
`napi.Channel(T)` và `napi_extends` với generator class (đều từ 1.15) là ổn
định; từ 1.16
`napi.InstanceData(T)` là ổn định; từ 1.15 generator class (`napi_iterator`) là ổn định; từ 1.13
`throw()` của `napi.AsyncIterator` là ổn định; từ 1.12 `napi.ReadableStream` là ổn định; từ 1.11 `napi_union`, `napi_members` cho object thường, stack của nơi gọi
trong lỗi `napi.Async`, `napi.defineClass` / `napi.defineProperties` /
`napi.Property` / `napi.bind` và `napi_init` là ổn định; từ 1.10
`napi.ReadableStreamReader`, namespace,
`napi_constructor = false` và kết quả của `ThreadsafeFunction` là ổn định; từ
1.9 `napi.Outcome`, `napi.Captured`, `napi_members` (cho class),
`napi.External` và `napi.Waker` cho `spawnOnPool`.
Từ 1.6 `napi.Poll`/`napi.Waker` của duplex đồng thời và target wasm trong
CLI (đóng gói `.wasm`) là ổn định; từ 1.7 cả `napi.Poll` cho
`AsyncIterator`/`Sink` và `close` chờ; từ 1.8 `napi.Poll` cho `napi.Async`
và bản trình duyệt của gói wasm. Lịch sử thay đổi:
[CHANGELOG.md](CHANGELOG.md).

## Giới hạn hiện tại

- Cần Zig 0.17 (API `@typeInfo` và build system khác các bản cũ).
- `i64`/`u64` ngoài khoảng safe integer sẽ ném `RangeError` khi trả về — dùng `napi.BigInt` hoặc `i128`.
- Trên Node.js, method của class cha không "mượn" được cho instance class con qua
  `Base.prototype.method.call(derived)` (V8 gắn mỗi native method với class định
  nghĩa nó); gọi trực tiếp trên instance thì bình thường. (Bun và Deno thì được.)
- Generic class chỉ tồn tại qua các bản cụ thể được export (`pub const IntStack = Stack(i32);`);
  `interface Stack<T>` chung chỉ là kiểu trong `.d.ts` (không có ở runtime) và bỏ qua member
  phụ thuộc `T` theo cách khác ngoài chính `T` (hoặc không phân biệt được với một tham số kiểu).
- `napi.Typed` là lời hứa với TypeScript: napi-zig không kiểm tra kiểu TS khớp với giá trị.
- `napi.Duplex` kiểu transform: `next` không được chờ dữ liệu mà chính writable side của nó
  chưa nhận (mọi bước chạy lần lượt) - dùng `napi_duplex = .concurrent` cho việc đó.
- Duplex đồng thời, `AsyncIterator`, `Sink`, `Async`: một bước/task đang *chặn* giữ một thread
  của pool tới khi nó trả về, nên đừng để số bước chặn cùng lúc vượt số thread của pool (libuv
  mặc định 4) - hoặc dùng `napi.Poll` để chờ mà không giữ thread. Task `Async` đang chờ
  (`.pending`) cũng giữ process sống tới khi được wake hoặc bị abort. Bước đang chờ (chặn hay `.pending`) giữ stream
  và cả process sống (như socket đang đọc) - hãy `close`/`cancel`/`abort`/`return()` thay vì bỏ
  mặc (riêng bước đọc trước của `AsyncIterator` không ai chờ thì kết thúc khi iterator bị thu gom;
  với `napi.ReadableStream`, lần kéo trước theo `highWaterMark` cũng là một bước đang chờ, nên hãy
  `cancel` stream thay vì bỏ mặc).
- `Sink` có bước chặn (không `napi.Poll`): `writer.abort()` chờ `write` đang chạy xong rồi mới
  gọi `abort` (như mọi `WritableStream`).
- Gói wasm cài trên mọi nền tảng (kể cả nơi đã có binary native) nên tăng dung lượng cài đặt;
  chỉ liệt kê target wasm trong `napi.targets` khi cần.
- Bun/Deno: xem [bảng runtime](#runtime-được-hỗ-trợ).
- `Buffer`/`TypedArray` thường khi trả về được copy; dùng `OwnedBuffer` để zero-copy.
- `ExternalString` chỉ thật sự zero-copy khi host có Node-API 10 (Node.js >= 22.14)
  và addon khai báo `.napi_version = 10` hoặc dùng dynamic host binding; còn lại sẽ copy.
- WebAssembly đa luồng: không được `detach()` thread — dùng `napi.spawnDetached`;
  trên trình duyệt addon phải chạy trong Web Worker của trang cross-origin isolated.
- Bun (lỗi của JavaScriptCore, gặp ở 1.4.4 và 1.4.5): terminate một worker đã instantiate
  module trong lúc thread khác `grow` bộ nhớ WebAssembly dùng chung có thể làm Bun crash
  (`Segmentation fault at address 0x10`). Vì vậy dưới Bun, loader wasm đa luồng (ví dụ và
  loader Node.js do CLI sinh ra) dùng `reuseWorker: true` của emnapi: worker của thread đã
  xong được giữ lại (unref) cho thread sau thay vì bị terminate. Loader tự viết cần làm
  tương tự. Chi tiết: [docs/API.md](docs/API.md#webassembly).
- Deno định nghĩa mọi method của class là writable, bất kể `napi_members` (`.writable = false`
  của method chỉ có tác dụng trên Node.js, Electron, Bun). Khoá `Symbol.for` không có trong `.d.ts`.
- `ThreadsafeFunction.callWait`/`Pending.wait` chặn thread gọi: đừng gọi trên thread JS, và
  một Promise không bao giờ settle sẽ giữ thread đó mãi (dùng `timedWait` hoặc `poll`).
  `napi.Captured` phải được trả về JS hoặc `deinit` (nếu không, giá trị bị giữ tới khi env tắt).
  Dùng `napi.Captured`, `ThreadsafeFunction` hay waker của task sau khi env của nó đã tắt
  (worker đã thoát) là an toàn (1.14, #35): `deinit`/`release` chỉ giải phóng bộ
  nhớ của napi-zig, lời gọi trả `error.Closing`.
- Bản trình duyệt của gói wasm (1.7) được test trên Chromium, Firefox, WebKit, và từ 1.15
  qua Vite, webpack, Rollup, esbuild (chỉ trên Chromium). Với esbuild và Rollup (không tự chép
  `.wasm` hay worker) hãy dùng `'<gói-wasm>/load'` với `load({ wasm, worker })`. WASI trên
  trình duyệt chỉ tối giản: addon đọc/ghi file cần truyền một WASI đầy đủ (`load({ wasi })`).
- WebAssembly (emnapi): bản đơn luồng không có `Async`/`ThreadsafeFunction`/stream; buffer
  truyền vào là bản copy trong bộ nhớ wasm (napi-zig chép lại phần đã ghi khi hàm trả về, nhưng
  không đồng bộ về sau). Truyền một `subarray` nhỏ của buffer lớn thì mỗi lần gọi emnapi vẫn chép
  **cả** `ArrayBuffer` phía sau: đừng gọi trong vòng lặp, hãy truyền buffer một lần kèm mảng offset
  ([cách làm](website/guide/buffers.md#small-pieces-of-a-big-buffer)). Lỗi Node-API chỉ báo mã trạng thái; mỗi lần `load()` là một instance
  riêng (worker không chia sẻ biến toàn cục Zig). Danh sách đầy đủ: [docs/API.md](docs/API.md#webassembly).
- Electron: renderer chỉ `require` được addon khi `nodeIntegration: true`,
  `contextIsolation: false`, `sandbox: false`; nên nạp addon ở main/utility process.
- Zig 0.17.1 không auto-vectorize vòng lặp vô hướng; vòng lặp nóng trên buffer
  lớn nên viết bằng `@Vector` (xem `examples/buffer`, nhanh hơn ~6 lần).

## Lộ trình

1.24: heap WebAssembly có thread dùng lại vùng nhớ đã giải phóng cho
kích thước khác (cắt từ khối lớn hơn, gộp các khối liền nhau khi bộ nhớ chạm
mức tối đa).

1.23, từ việc port `@napi-rs/image`: enum dạng số
(`napi_enum = .numeric`), `napi.Result` / `napi.JsError` (reject với message
và code tuỳ chọn), `napi.TypedArrayAny`, `Addon.addCpuVariant` cho dispatch
theo CPU lúc chạy (đều thử nghiệm); tài liệu cho `napi_task_owned` và ghi chú
về toolchain Zig; giữ dãy gạch dưới đầu tên; `napi-zig build` giữ `.d.ts` viết
tay; typegen dùng chính module của addon (import C qua `addTranslateC`, include
path, macro); `link_libc` mặc định "khi cần" trên Windows; chuyển đổi thất bại
giữa chừng giải phóng phần chưa chuyển; WASI của loader trình duyệt trả
`EBADF` cho `fd_prestat_get`.

1.22: `napi-zig build --watch` / `--run` lên mức ổn định; dưới Bun, async
iterator và stream dùng lại cài đặt lane của 1.20 (tối đa hai thread pool chờ,
không park) để I/O khác lấy lại lượt - `fs.stat` cạnh `doubler` x4 về lại mức
1.20, đổi lại phần item tăng thêm của 1.21 ở đó; Node.js và Deno giữ nguyên
1.21.

1.21: nhiều stream nhanh chạy cùng lúc giữ được tốc độ trong khi vẫn nhường
lượt cho event loop - thread pool có kết quả đang chờ lượt giữ bước của nó
thay vì trả về pool (Node.js: `rangeStream` x4 133k item/s so với 112k ở 1.20,
`fs.stat` bên cạnh 5,9k so với 4,0k); các export `./load`, `./wasm`, `./worker`
của gói wasm lên mức ổn định; workflow `napi-zig new` sinh ra publish bằng npm
trusted publishing (OIDC), test trên Node.js 22 và 24, dùng các action bản mới
nhất và cài Corepack từ npm (Node.js 25+ không còn đi kèm).

1.20: async iterator và stream nhanh nhường lượt cho event loop - `fs.stat`
chạy cạnh chúng được nhiều lượt hơn 1.19 (khoảng 1,2-2,3 lần), vòng lặp đơn
giữ nguyên tốc độ (`bench/fairness.mjs`); `napi-zig build --watch` không còn bỏ
lỡ thay đổi mà watcher của Zig bỏ qua (macOS, đôi khi Linux) và chạy trên
Windows; workflow `napi-zig new` sinh ra được chạy thật trong CI (7 biến thể,
Windows/macOS/arm, actionlint); sửa `napi-zig publish` dưới Yarn 1 và job
publish được sinh ra lỗi ở tag đầu tiên.

1.19: `napi.Sink` / `napi.Duplex` (và transform qua `pipeThrough`) dùng
cùng cơ chế với 1.18: ghi vào sink nhanh khoảng 10 lần, transform khoảng 9
lần, duplex đồng thời khoảng 5 lần (Node.js); bảng benchmark chạy lại toàn bộ,
có thêm nhóm Streams; sửa worker đọc trước từ async iterator không thoát được
khi terminate/`process.exit()`, và `deinit` bị bỏ qua khi Bun tắt worker;
test `ReadableStream` chập chờn trên Bun được tìm ra nguyên nhân (GC quét stack
bảo thủ) và làm cho tất định; `napi-zig version` / `napi-zig doctor` lên mức ổn
định; `napi-zig new` có `--wasm [--threads]`, `--targets`, `--no-ci`,
`--package-manager` (thử nghiệm).

1.18: `for await` trên `napi.AsyncIterator` (và generator class `.async`,
`napi.ReadableStream`) nhanh hơn nhiều lần khi bên dùng lấy item ngay: thread
pool vừa chạy xong một bước chờ bước kế tiếp tới 50 µs (quay vòng, có giới
hạn) thay vì trả thread về pool, nên bước sau không phải đi qua hàng đợi của
pool và kết quả về tới thread JS trước khi nó ngủ (khoảng 8 lần số item mỗi
giây dưới Node.js, 2,5 lần dưới Bun); `napi.Latch(T)` / `napi.Channel(T)` và
`napi_extends` với generator class lên mức ổn định; `import { sum } from
'my-addon'` chạy được trên Node.js, Bun và Deno (CLI sinh `index.mjs` export
từng tên) và `moduleResolution: node10` thấy kiểu của các subpath;
`napi-zig build --watch [--run <lệnh>]` build lại mỗi khi code đổi (thử
nghiệm), dự án mới có sẵn `npm run dev`.

1.17: `napi.Iterator` nhanh hơn khoảng 20% (ngang generator class đồng bộ);
gói wasm và gói chính có kiểu TypeScript đúng ở mọi chế độ resolution (NodeNext,
Node16, Bundler; ESM và CJS; npm và pnpm); CLI có `napi-zig version` (nâng/đồng
bộ version của gói chính và các gói `npm/<target>/`) và `napi-zig doctor`
(kiểm tra môi trường build/release), đều thử nghiệm; bảng benchmark chạy lại
với napi-rs 3.

1.16: `napi.InstanceData(T)` lên mức ổn định; các hàm chờ chặn của
`napi.Latch(T)` / `napi.Channel(T)` gọi trên thread JS trả về
`error.WouldDeadlock` thay vì treo; task không tạo được (hết bộ nhớ) giải
phóng handle nó được giao (`Latch.task()`, `ReadableStreamReader`) thay vì rò
rỉ; gói wasm có kiểu TypeScript cho `/load`, `/wasm`, `/worker`, gói chính
re-export chúng cho pnpm, và Parcel có test như các bundler khác; bản threads
dưới Bun dùng lại worker thay vì terminate (tránh một lỗi crash của
JavaScriptCore khi memory dùng chung tăng kích thước); gọi `next()` của
generator class đồng bộ nhanh hơn khoảng 4%.

1.15: generator class lên mức ổn định; generator class dùng
được với `napi_extends` ở cả hai phía (thử nghiệm: trạng thái generator được
tìm qua thông tin class thay vì bố cục box); `napi.Latch(T)` và
`napi.Channel(T)` để chờ sự kiện mà không tự giữ waker (thử nghiệm); chờ kết
quả của `ThreadsafeFunction` (`callWait`, `Pending`) khi worker đã thoát trả
về `error.Closing` thay vì treo (#44); bản wasm chạy qua Vite, webpack,
Rollup và esbuild (có test trong CI), bản threads dùng được với esbuild và
Rollup qua `load({ worker })`.

1.14: `napi.InstanceData(T)` - dữ liệu riêng của addon theo từng env,
thay cho `napi_set_instance_data` (thử nghiệm); `napi.Captured`,
`ThreadsafeFunction`, `ReadableStreamReader` và waker dùng sau khi worker đã
thoát không còn chạm vào bộ nhớ đã giải phóng (#35).

Đã xong trong 1.13: kết quả của task `napi.Async` bị abort sau khi hàm work
chạy xong được giải phóng thay vì rò rỉ (#29); type tag của `napi.External`,
iterator, stream và class gắn với tên addon, nên hai addon napi-zig từ chối
handle của nhau kể cả với kiểu trùng tên (#30); lỗi chuyển đổi chỉ ra đường dẫn
tới giá trị sai (`items[1].x: ...`, #31); generator class async kế thừa
`%AsyncIteratorPrototype%`; `throw()` của `napi.AsyncIterator` lên mức ổn định.

Đã xong trong 1.12: generator class (`napi_iterator = .sync` / `.async`:
instance là iterator hay async iterator, có `next`/`return`/`throw` và
`[Symbol.iterator]`/`[Symbol.asyncIterator]`, prototype kế thừa
`Iterator.prototype` nên có iterator helper; bản async chạy hook trên pool
bằng chính cơ chế của `AsyncIterator`, kể cả `napi.Poll`); `throw()` cho
`napi.AsyncIterator` (hook nhận `napi.Captured`, hoặc kết thúc và reject bằng
đúng giá trị); `napi.ReadableStream` lên mức ổn định. Bộ test của napi-rs qua
từ 214 lên 243 test và không còn test nào chưa port (30 trước đó): toàn bộ
`generator.spec` (24), `hidden-property` (2), `CssStyleSheet`
(`napi.WeakRef` tới instance cha), `extendsJavascriptError`, `fetch` của
`async-exit`; test wrap thủ công của `type-tag` là N/A.

Đã xong trong 1.11: tạo `ReadableStream` của JS từ Zig
(`napi.ReadableStream(Iter)`: stream kéo dữ liệu từ một `AsyncIterator`,
backpressure theo `highWaterMark`, `cancel`, lỗi, `napi.Poll`, lớp
`ReadableStream` tuỳ chọn; dựng trực tiếp nên chạy cả trên Node.js 20); phần
mới của 1.10 (`napi_union`, `napi_members` cho object thường, stack của nơi
gọi, `napi.defineClass`/`napi.defineProperties`/`napi.bind`, `napi_init`) lên
mức ổn định. Bộ test của napi-rs qua từ 209 lên 214 test (các test
`createReadableStream*`, `Option<T>` của strict, tham chiếu khi nạp addon hai
lần); các file strict, multi-env, async-task-settle được phân loại từng test
(phần lớn kiểm tra nội bộ hay câu báo lỗi của napi-rs), nên số test chưa port
giảm từ 87 còn 30.

Đã xong trong 1.10: union có tag tuỳ chọn và field phẳng (`napi_union`);
`napi_members` cho object thường (đổi tên, writable/enumerable/configurable);
lỗi của `napi.Async` mang stack của nơi gọi (bật bằng
`napi_async_stack_traces = true`, mặc định tắt); class và thuộc tính định nghĩa lúc chạy
từ hàm gắn dữ liệu (`napi.defineClass`, `napi.defineProperties`,
`napi.bind`); hook `napi_init` để thêm export; `napi.ReadableStreamReader`,
namespace, `napi_constructor = false` và kết quả `ThreadsafeFunction` lên
mức ổn định. Bộ test của napi-rs qua từ 193 lên 209 test và không còn khoảng
trống nào (10 trước đó).

Đã xong trong 1.9: đọc một `ReadableStream` của JS từ Zig
(`napi.ReadableStreamReader(T)`: `next` với `napi.Waker` trong task `Async`,
`cancel`/`cancelNow`, lỗi của stream trả về nguyên vẹn); namespace
(`napi_namespace`, kể cả namespace là hàm, `export declare namespace` trong
`.d.ts`); class chỉ tạo bằng factory (`napi_constructor = false`); kết quả
của `ThreadsafeFunction` theo dõi thenable như `await`; `napi.Outcome`,
`napi.Captured`, `napi_members`, `napi.External`, `napi.Waker` cho
`spawnOnPool` lên mức ổn định. Bộ test của napi-rs qua từ 173 lên 193 test
(khoảng trống từ 31 còn 10).

Đã xong trong 1.8: `ThreadsafeFunction` trả kết quả JS về thread gọi
(`callWait`, `start`/`Pending` với `wait`/`timedWait`/`poll`, chờ cả Promise),
`napi.Outcome`/`napi.Captured` để exception và giá trị JS bất kỳ qua lại giữa
các thread nguyên vẹn, lỗi Zig thành `Error` (callback err-first); member của
class khoá bằng symbol (well-known, `Symbol.for`), đổi tên, và thuộc tính
writable/enumerable/configurable từng member (`napi_members`);
`napi.External(T)` có type tag; `napi.Waker` cho `napi.spawnOnPool`; chọn bản
wasm cho `browser.mjs` theo `napi.targets`; `napi.Poll` cho `napi.Async` và
bản trình duyệt của gói wasm lên mức ổn định. Bộ test của napi-rs
(`examples/napi-rs-compat`) qua từ 126 lên 173 test.

Đã xong trong 1.7: `napi.Poll` cho `AsyncIterator`/`Sink` và `close` chờ lên
mức ổn định; `napi.Async` có thể chờ mà không giữ thread (hàm work nhận
`napi.Waker`, trả `napi.Poll(T)`; abort khi đang chờ, pool libuv và pool wasm);
gói wasm có bản cho trình duyệt và bundler (ES module, Web Worker, WASI tối
giản, `exports` theo điều kiện `node`/`browser`); loader đọc giới hạn bộ nhớ
của bản wasm threads từ chính file `.wasm`.

Đã xong trong 1.6: `napi.Poll`/`napi.Waker` của duplex đồng thời lên mức ổn
định; `napi.Poll` cho `AsyncIterator` (`next`) và `Sink` (`write`, `close`),
và `close` chờ được ở duplex đồng thời; đóng gói `.wasm` trong CLI (gói
`<name>-wasm32-wasi[-threads]` kèm loader emnapi, `index.js` dùng wasm khi
không có binary native) nên target wasm trong CLI ổn định; `write`/`close`
bị huỷ khi đang chạy reject với đúng lý do huỷ, và `writer.abort()` huỷ ngay
duplex đồng thời có `write` đang chặn.

Đã xong trong 1.5: các phần của 1.4 (duplex đồng thời, `interface X<T>`
chung, delay-load trên Windows) lên mức ổn định; target WebAssembly ổn định
(bộ test của các ví dụ native chạy trên wasm, sửa `Iterator`, ghi vào buffer,
thông báo lỗi và vòng lặp sự kiện của Deno dưới emnapi); duplex đồng thời có
`next`/`write` chờ mà không giữ thread của pool (`napi.Poll`, `napi.Waker`);
Electron nạp cả bản import binding (delay-load từ `electron.exe` trên Windows).

Đã xong trong 1.4: các phần của 1.3 (stream, `read_ahead`, `Bytes`,
`spawnOnPool`, `Typed`, generic class, getter/setter tĩnh, Bun và Deno) lên
mức ổn định, CI bắt buộc pass Bun/Deno trên macOS/Windows và Firefox/WebKit;
import binding cho Bun/Deno trên Windows (delay-load); duplex đọc/ghi đồng
thời kiểu socket (`napi_duplex = .concurrent`); `interface Stack<T>` chung
cho các bản của generic class trong `.d.ts`.

Đã xong trong 1.3: chạy trên Bun và Deno (CI trên Linux, macOS, Windows);
stream ghi và hai chiều (`napi.Sink`, `napi.Duplex`) và backpressure cho
`AsyncIterator` (`read_ahead`); test wasm trên Chromium, Firefox và WebKit,
`napi.spawnOnPool` cho việc chạy `ThreadsafeFunction` trên thread pool;
`napi.Typed`, generic class, getter/setter tĩnh.

Đã xong trong 1.2: Electron thật trong CI, thread pool cho `Async` trên
WebAssembly, test trên trình duyệt, `AsyncIterator` / `Symbol` / `WeakRef` /
`ExternalString`, sinh `.d.ts` theo đúng target.

Tiếp theo: xem [các issue đang mở](https://github.com/hunghg255/napi-zig/issues).

---

<a name="english"></a>

## English

The documentation site, with a step-by-step guide, is at
<https://hunghg255.github.io/napi-zig/>.

napi-zig turns a plain Zig file into a Node.js addon. `napi.module(@This())`
reflects over the root file's `pub` declarations at comptime:

- **functions** become JS functions (arguments and results are converted by
  type; error unions become exceptions; a `std.mem.Allocator` parameter
  receives a per-call arena),
- **structs with pub fns** become classes (`init` -> constructor, fields ->
  accessors, `deinit` -> finalizer),
- **plain structs / enums / tagged unions** become objects, string unions and
  discriminated unions (1.10: `napi_union = .{ .tag = "kind", .flatten =
  true }` picks the tag property and puts the payload's fields next to it;
  `napi_members` renames a plain struct's fields and sets their
  attributes),
- **`napi.Async(T)`** runs work on the libuv pool and returns a `Promise<T>`
  (cancellable with an `AbortSignal`); **`napi.ThreadsafeFunction`** calls JS
  from any thread; **`napi.Promise` / `napi.Deferred`** work with JS promises
  from Zig; **`napi.Iterator`** / **`napi.AsyncIterator`** turn a Zig
  iterator into a JS (async) iterable, with bounded read-ahead
  (`read_ahead`) as backpressure; **`napi.Sink`** / **`napi.Duplex`** turn
  a Zig value into a `WritableStream` or a `{ readable, writable }` pair
  whose steps run on the thread pool - a transform, or with
  `napi_duplex = .concurrent` a socket-style duplex whose reads and
  writes run at the same time - and, returning `napi.Poll` with a
  `napi.Waker` (1.5; stable from 1.6), wait without holding a pool thread,
  as can an async iterator's `next` and a sink's `write` and `close`
  (1.6; stable from 1.7) and, from 1.7 (stable from 1.8), the work
  function of a `napi.Async` task or (1.8) a `napi.spawnOnPool` job -
  with the wakers kept for you by `napi.Latch(T)` (a one-shot event with
  a value) and `napi.Channel(T)` (a bounded queue whose receiver is an
  async iterator; both 1.15, stable from 1.18; their blocking waits fail with
  `error.WouldDeadlock` on a JS thread from 1.16); a
  thread-safe function whose signature returns a value can be called and
  waited for (1.8: `callWait`, or `start` and then `wait` / `timedWait` /
  `poll` with a waker), awaiting a returned promise, with what JS threw
  coming back as an `napi.Outcome(T)` whose `.threw` rethrows the very
  value (`napi.Captured` carries any JS value across threads, and Zig
  errors become `Error` objects for err-first callbacks); a write or close cut short by an error, abort or
  cancel rejects with its reason; `napi.Symbol`, `napi.WeakRef` and
  zero-copy `napi.ExternalString` cover the rest of the value model, and
  `napi.External(T)` (1.8) hands JS an opaque, type-tagged handle to a
  native value (`ExternalObject<'T'>` in the `.d.ts`; from 1.13 the tag
  includes the addon's name, so another napi-zig addon's handles are
  refused even for a type of the same name); the result of a task whose
  signal aborts after its work ran is released, not leaked (1.13);
  conversion errors name the path to the failing value (1.13:
  `lines[1].at.x: expected number, got string`);
  **`napi.ReadableStreamReader(T)`** (1.9) reads a JS `ReadableStream`
  handed in, a chunk at a time, from a polling `napi.Async` task - no
  thread waits for JS, the stream's own error comes back as itself, and
  `cancel` / `cancelNow` end it at once; **`napi.ReadableStream(Iter)`**
  (1.11; stable from 1.12) goes the other way: an async iterator's
  producer handed to JS as a `ReadableStream` that pulls it, with the
  stream's `highWaterMark` as backpressure (built with `new
  ReadableStream`, so Node.js 20 too); an async iterator's `throw()`
  (1.12; stable from 1.13) goes to a `throw` hook (the value as a `napi.Captured`) or ends
  it, rejecting with the value itself,
- **generator classes** (1.12; stable from 1.15): `pub const napi_iterator = .sync;` (or
  `.async`) makes a class's instances iterators (async iterators): the
  struct's `next` / `ret` / `throw` are hooks behind `next(value)`,
  `return(value)` and `throw(error)`, the prototype inherits
  `Iterator.prototype` (so the iterator helpers work; an async one's
  inherits `%AsyncIteratorPrototype%` from 1.13, where the host's
  `ReadableStream` leads to it), and an async generator's hooks run on
  the thread pool, one step at a time, like an `AsyncIterator`'s; from
  1.15 (stable from 1.18) they extend and are extended with `napi_extends`,
- structs marked `pub const napi_namespace = true;` (1.9) become nested
  objects (`export declare namespace` in the `.d.ts`; a namespace can also
  be a function),
- classes support computed and static properties (`napi_accessors`,
  `napi_static_accessors`), members keyed by well-known or `Symbol.for`
  symbols, renamed, or with their own writable / enumerable / configurable
  attributes (`napi_members`, 1.8), classes JS cannot `new`
  (`napi_constructor = false`, 1.9), inheritance by composition (`napi_extends`),
  strong references (`napi.Reference`), and generic classes: each exported
  instantiation of a type function (`pub const IntStack = Stack(i32);`) is
  a concrete class of that name, and the `.d.ts` adds the
  `interface Stack<T>` they all implement; classes whose members are only
  known at run time come from `napi.defineClass` / `napi.defineProperties`
  with `napi.Property` lists whose functions can be bound to data
  (`napi.bind`, released with the env) - closures, the Zig way (1.10),
- a rejected `napi.Async` promise carries the stack of the call that
  started the task (1.10; opt in with `napi_async_stack_traces = true`,
  off by default), and `pub fn napi_init(env, exports)` adds exports a
  declaration cannot name (1.10),
- `napi.Typed(T, "ts type")` gives any value - above all a raw
  `napi.Value` - a TypeScript type of your choosing,
- from 1.23 (experimental): numeric enums (`pub const napi_enum =
  .numeric;`: integers both ways, a read-only object of values, `export
  declare enum` in the `.d.ts`, napi-rs's `InvalidArg` error for a number
  that is no variant); `napi.Result(T)` / `napi.JsError`, a value or a JS
  error with a message, code and class - a throw from a function, a
  rejection from a `napi.Async` task; `napi.TypedArrayAny`, any typed
  array as a zero-copy parameter; `napi_task_owned` on an addon's own
  types (released by the task however it ends); and
  `addon.addCpuVariant`, a file built again for another CPU (`x86_64_v3`)
  and linked into the addon for runtime CPU dispatch. `docs/API.md` has
  "Zig toolchain notes": compiler_rt's math functions replacing glibc's
  after a 128-bit division, `max_align_t` being 8 on aarch64-macos and
  64-bit Windows, `-m<feature>` C flags not reaching clang.

Quick start:

```sh
npx @hunghg255/napi-zig-cli new my-addon && cd my-addon
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.24.0
npm install && npm run build && npm test
```

(`new --wasm` adds the WebAssembly build and a browser demo; `--targets`,
`--no-ci` and `--package-manager pnpm|yarn|bun` pick other starting points:
see [cli/README.md](cli/README.md#starting-points), 1.19, experimental.)

The root file registers its exports with `comptime { napi.module(@This()); }`;
without it the build stops with that fix (an addon that would only load as
"Module did not self-register").

The build helper `napi.addAddon` produces `<name>.node` and an `index.d.ts`
generated from the same reflection - evaluated for the target being built, so
platform-specific addons get correct types from any host - and cross-compiles
to Linux (glibc/musl; x64, arm64, 32-bit ARM, riscv64),
macOS (including universal binaries), Windows (x64, arm64, 32-bit x86),
FreeBSD and Android (with the NDK's libc) from any host, and to
WebAssembly through emnapi (stable from 1.5; single-threaded, or threaded
with a pool for `Async` and streams; the native examples' suites run on it
under Node.js, Bun and Deno, and the wasm examples in Chromium, Firefox and
WebKit). Addons are tested inside a real Electron with both host bindings. `@hunghg255/napi-zig-cli` scaffolds projects, builds
every target, lays out per-platform npm packages - from 1.6 also a
`<name>-wasm32-wasi[-threads]` package with the `.wasm` and an emnapi
loader, which the generated `index.js` falls back to where no native binary
fits, and from 1.7 a browser/bundler entry (an ES module that fetches the
`.wasm` through `new URL(..., import.meta.url)`, Web Workers for threads,
a minimal browser WASI; stable from 1.8, and `napi-zig artifacts` points
`browser.mjs` at the flavour in `napi.targets`) selected by the package's `exports`
for browsers while Node.js keeps the native-then-wasm loader; from 1.15
tested in apps built with Vite, webpack, Rollup and esbuild, with
`<wasm package>/load`, `/wasm` and `/worker` for the bundlers that copy
neither the `.wasm` nor workers (esbuild, Rollup) - and
publishes them (`napi-zig publish --dry-run` to rehearse; a publish that
stopped halfway resumes when run again, skipping what is on the registry). The loaders read
the threaded module's memory bounds from the `.wasm` itself (1.7), so
`"napi": { "wasm": ... }` in package.json is only an override now. Call overhead is within about
30% of hand-written C, and napi-zig is ahead of or on par with napi-rs 3 on
almost every workload measured ([benchmarks](bench/README.md)). Large
arrays are converted 1024 elements at a time, each chunk in a handle scope
of its own, so their handle memory stays flat (#36; `zig build
bench-handles`).

**Runtimes.** Addons are plain Node-API addons. CI runs the example suites
on Node.js, Electron (with dynamic and, from 1.5, import host binding), Bun and Deno (`zig build
test-bun` / `test-deno`; stable from 1.4) on Linux, macOS and Windows; the
Node.js suites also run on arm64 Linux and Windows, as 32-bit Windows
binaries and as 32-bit ARM binaries (under QEMU). On
Windows, import binding is delay-loaded from 1.4: the addon imports nothing
from `node.exe`, and each Node-API function is resolved on first use from
the process's executable (`node.exe`, `bun.exe`, `deno.exe`, ...) or
`node.dll` / `libnode.dll`, the effect of node-gyp's delay-load hook - so
import-bound addons load under Bun, Deno, Electron (`electron.exe`) and renamed hosts. Known differences: Bun and Deno do not check the receiver of
native methods the way V8 does under Node.js, so napi-zig checks it itself
there (and borrowing a base class method for a derived instance works; the
receiver of a getter or setter, which V8 does not check either, is checked
by napi-zig on every runtime);
Bun's conservative stack scanning can delay finalizers; Deno reports its
own name as the release. The matrix is in [docs/API.md](docs/API.md#runtimes).

**Limitations** (besides the Vietnamese list above): Zig 0.17 only;
`i64`/`u64` results outside the safe-integer range throw (use
`napi.BigInt`); generic classes exist only as exported instantiations (the
shared interface is type-only and leaves out members it cannot generalize);
`napi.Typed` is not checked against the value; a generator class that
extends a plain class (1.15) has the protocol members but not the iterator
helpers (a prototype has one parent: its base's), and an async generator's
other methods run on the JS thread while a step runs on the pool (share state through atomics or a
lock); a transform `Duplex`'s
`next` must not wait for input its own writable side has yet to receive
(use the concurrent mode); a blocking step (concurrent duplex,
`AsyncIterator`, `Sink`, `Async`) holds a pool thread until it returns
(return `napi.Poll` to wait without one), and a waiting step or task keeps
its stream and the process alive (except a read-ahead step nobody waits for, which ends
when its iterator is collected); a blocking sink's `writer.abort()` waits
for the write in flight, as for any `WritableStream`; wasm packages install
on every platform, so list wasm targets only when you want the fallback;
the browser entry of the wasm packages (1.7) is tested in Chromium, Firefox
and WebKit, and through Vite, webpack, Rollup and esbuild in Chromium (1.15);
esbuild and Rollup leave `new URL(..., import.meta.url)` and
`new Worker(new URL(...))` alone, so with them load the addon from
`<wasm package>/load` with `load({ wasm, worker })` (see docs/API.md);
its WASI has no files (pass a full one to `load({ wasi })`);
under Bun (a JavaScriptCore bug, seen in 1.4.4 and 1.4.5) terminating a
worker that instantiated the module while another thread grows the shared
memory can crash the process, so the threaded wasm loaders keep finished
threads' workers for reuse there (emnapi's `reuseWorker`) instead of
terminating them - a loader of your own needs the same (see docs/API.md);
Deno defines every class method as writable whatever `napi_members` says,
and `Symbol.for` keys cannot be named in the `.d.ts`; waiting for a
thread-safe function's result blocks the calling thread (never wait on the
JS thread; use `timedWait` or `poll` when the promise may never settle),
and a `napi.Captured` must be handed back to JS or released (from
1.14 it, a thread-safe function or a task's waker may also be used
after its worker has exited: `deinit` / `release` then only free
napi-zig's memory and calls fail with `error.Closing`, #35); an addon
must not call `napi_set_instance_data`, where napi-zig keeps its per-env
state - `napi.InstanceData(T)` (1.14; stable from 1.16) is a typed
per-env slot of its own, released with the env;
on WebAssembly single-threaded builds have no threads, buffer arguments
are copies (written back when the call returns), Node-API errors name only
the status, and each load is a separate instance (see
[docs/API.md](docs/API.md#webassembly)).

**Roadmap.** Done in 1.24: the WebAssembly threads heap reuses freed
memory for other sizes (cut out of larger free blocks, and adjacent free
blocks merged when the memory is at its maximum).

Done in 1.23, from porting `@napi-rs/image`: numeric
enums, `napi.Result` / `napi.JsError`, `napi.TypedArrayAny` and
`Addon.addCpuVariant` (all experimental); `napi_task_owned` documented
for an addon's own types; Zig toolchain notes; a run of leading
underscores kept in names (`__napiBindingTarget`); `napi-zig build`
keeps a hand-written `index.d.ts`; the declarations generated from the
addon's own module (C imports, include paths, macros); `link_libc` "as
needed" by default on Windows; a conversion that fails part way releases
what it had not converted; the browser loaders' WASI answers
`fd_prestat_get` with `EBADF`.

Done in 1.22: `napi-zig build --watch` / `--run` are
stable; under Bun, async iterators and streams go back to 1.20's lane
settings (at most two waiting pool threads, no parking) so other I/O gets
its calls back - `fs.stat` next to `doubler` x4 is back at the 1.20 level,
for the items 1.21 had gained there; Node.js and Deno keep 1.21's.

Done in 1.21: several fast streams at once keep their
speed while the event loop gets its turns - a pool thread whose result
waits for a turn keeps its lane instead of going back to the pool (Node.js:
`rangeStream` x4 133k items/s against 112k in 1.20, with 5.9k `fs.stat`
calls/s next to it against 4.0k); a wasm package's `./load`, `./wasm` and
`./worker` exports are stable; the workflow `napi-zig new` generates
publishes with npm trusted publishing (OIDC), tests on Node.js 22 and 24,
uses the actions' current majors and installs Corepack from npm (Node.js
25 and later no longer bundle it).

Done in 1.20: fast async iterators and streams leave the
event loop its turns - an `fs.stat` loop next to them gets about 1.2-2.3x
the turns it got in 1.19, while single loops keep their speed
(`bench/fairness.mjs`); `napi-zig build --watch` no longer misses changes
Zig's watcher skips (macOS, sometimes Linux) and works on Windows; the
workflow `napi-zig new` generates runs in real CI (seven variants, Windows,
macOS, arm, actionlint); fixed `napi-zig publish` under Yarn 1 and the
generated publish job failing on its first tag.

Done in 1.19: `napi.Sink` / `napi.Duplex` steps (and
transforms through `pipeThrough`) use the 1.18 lane: a sink write loop is
about 10x faster, a transform about 9x, a concurrent duplex about 5x
(Node.js); the benchmark tables are regenerated in full, with a Streams
group; fixed a worker reading ahead from an async iterator never finishing
`terminate()` / `process.exit()`, and Bun skipping `deinit` when it tears
a worker down; the flaky `ReadableStream` test under Bun is traced to the
conservative stack scan and made deterministic; `napi-zig version` and
`napi-zig doctor` are stable; `napi-zig new` gains `--wasm [--threads]`,
`--targets`, `--no-ci` and `--package-manager` (experimental).
Done in 1.18: `for await` over a `napi.AsyncIterator` (and
an `.async` generator class, a `napi.ReadableStream`) is several times
faster when the consumer asks for items as they come: the pool thread
that ran a step waits up to 50 us (spinning, bounded) for the next one
instead of going back to the pool, so the step skips the pool's queue and
its result reaches the JS thread before it sleeps (about 8x the items
per second under Node.js, 2.5x under Bun); `napi.Latch(T)` /
`napi.Channel(T)` and `napi_extends` with generator classes are stable;
`import { sum } from 'my-addon'` works at run time in Node.js, Bun and
Deno (the CLI writes an `index.mjs` exporting each name) and
`moduleResolution: node10` sees the subpaths' types;
`napi-zig build --watch [--run <cmd>]` rebuilds on every change
(experimental), and new projects get `npm run dev`.
Done in 1.17: `napi.Iterator` is about 20% faster (level
with a sync generator class); the wasm packages and the main package have
correct TypeScript types in every resolution mode (NodeNext, Node16,
Bundler; ESM and CJS; npm and pnpm layouts); the CLI gains
`napi-zig version` (bump or sync the main and `npm/<target>/` packages)
and `napi-zig doctor` (diagnose a build and release setup), both
experimental; the benchmark tables are regenerated against napi-rs 3.
Done in 1.16: `napi.InstanceData(T)` is stable; the
blocking waits of `napi.Latch(T)` / `napi.Channel(T)` fail with
`error.WouldDeadlock` on a JS thread instead of hanging; a task that
cannot be made (out of memory) releases the handles it was given
(`Latch.task()`, a `ReadableStreamReader`) instead of leaking them; the
wasm packages have TypeScript types for `/load`, `/wasm` and `/worker`, the
main package re-exports them for pnpm, and Parcel is tested like the other
bundlers; the threaded flavour reuses its workers under Bun instead of
terminating them (avoiding a JavaScriptCore crash when a shared memory
grows); a sync generator class's `next()` is about 4% faster.
Done in 1.15: generator classes are stable;
generator classes work with `napi_extends` on either side (experimental:
the generator state is found through the class info rather than the box
layout); `napi.Latch(T)` and `napi.Channel(T)` wait for events without
hand-kept wakers (experimental); a wait on a thread-safe function's result
(`callWait`, `Pending`) whose worker has gone ends with `error.Closing`
instead of hanging (#44); the wasm packages are tested through Vite,
webpack, Rollup and esbuild in CI, and the threaded flavour works with
esbuild and Rollup through `load({ worker })`. Done in 1.14: `napi.InstanceData(T)`, a per-env value of the
addon's own instead of `napi_set_instance_data` (experimental); a
`napi.Captured`, thread-safe function, `ReadableStreamReader` or waker
used after its worker has exited no longer touches freed memory (#35).
Done in 1.13: the result of a `napi.Async` task whose signal
aborts after the work ran is released instead of leaked (#29); the type
tags of `napi.External`, iterators, streams and classes include the
addon's name, so two napi-zig addons refuse each other's handles even for
types of the same name (#30); conversion errors name the path to the
failing value (`items[1].x: ...`, #31); async generator classes inherit
`%AsyncIteratorPrototype%`; `napi.AsyncIterator`'s `throw()` is stable.
Done in 1.12: generator classes (`napi_iterator = .sync` /
`.async`: instances that are iterators or async iterators, with `next` /
`return` / `throw` and `[Symbol.iterator]` / `[Symbol.asyncIterator]`, a
prototype inheriting `Iterator.prototype` for the helpers, and async hooks
run on the pool by the `AsyncIterator` engine, `napi.Poll` included);
`throw()` for `napi.AsyncIterator` (a hook receives a `napi.Captured`, or
the iteration ends rejecting with the value itself); `napi.ReadableStream`
is stable. napi-rs's tests now pass 243 (from 214) with none left to port
(from 30): all of `generator.spec` (24), `hidden-property` (2),
`CssStyleSheet` (a `napi.WeakRef` to the parent instance),
`extendsJavascriptError` and `async-exit`'s `fetch`; `type-tag`'s manual
wrap test is N/A. Done in 1.11: creating a JS `ReadableStream` from Zig
(`napi.ReadableStream(Iter)`: the stream pulls an async iterator's
producer, with `highWaterMark` backpressure, cancel, errors, `napi.Poll`
steps and an optional `ReadableStream` class; constructed directly, so it
works on Node.js 20); the 1.10 additions (`napi_union`, `napi_members` for
plain objects, the caller's stack, `napi.defineClass` /
`napi.defineProperties` / `napi.bind`, `napi_init`) are stable. napi-rs's
tests now pass 214 (from 209: `createReadableStream*`, strict's
`Option<T>`, references across two loads of the addon); the strict,
multi-env and async-task-settle files are classified test by test (most
assert napi-rs internals or error texts), so the tests not ported went
from 87 to 30. Done in 1.10: tagged unions with a custom tag and flattened
payload fields (`napi_union`); `napi_members` for plain objects (renames,
writable / enumerable / configurable); async rejections with the caller's
stack; classes and properties defined at run time from bound functions
(`napi.defineClass`, `napi.defineProperties`, `napi.bind`); a `napi_init`
hook; `napi.ReadableStreamReader`, namespaces, factory-only classes and
thread-safe function results are stable. napi-rs's tests now pass 209
(from 193), with no gap left (from 10). Done in 1.9: reading a JS `ReadableStream` from Zig
(`napi.ReadableStreamReader(T)`: `next` with a waker in an `Async` task,
`cancel` / `cancelNow`, the stream's error as itself); namespaces
(`napi_namespace`, callable ones too, `export declare namespace` in the
`.d.ts`); factory-only classes (`napi_constructor = false`); thread-safe
function results follow thenables as `await` does; `napi.Outcome`,
`napi.Captured`, `napi_members`, `napi.External` and the `spawnOnPool`
waker are stable. napi-rs's tests now pass 193 (from 173; gaps down from
31 to 10). Done in 1.8: thread-safe function calls that return the JS
result to the calling thread (`callWait`; `start` and a `Pending` to wait
for, time out on or poll with a waker; returned promises are awaited),
`napi.Outcome` / `napi.Captured` so that exceptions and any JS value cross
threads as themselves, Zig errors as `Error` objects; class members keyed
by well-known and `Symbol.for` symbols, renamed, and with per-member
attributes (`napi_members`); a type-tagged `napi.External(T)`; a
`napi.Waker` for `napi.spawnOnPool`; `browser.mjs` follows `napi.targets`;
`napi.Poll` for `napi.Async` and the browser entry are stable. napi-rs's
own tests (`examples/napi-rs-compat`) now pass 173 (from 126). Done in 1.7: the 1.6 `napi.Poll` additions (`AsyncIterator`
`next`, `Sink` `write`/`close`, a concurrent duplex's `close`) are stable;
`napi.Async` work functions can wait without a pool thread (`napi.Waker`
in, `napi.Poll(T)` out; abort while parked; libuv and wasm pools); a
browser/bundler flavour of the wasm packages (ES module entry, module
workers for threads, a minimal browser WASI, `node`/`browser` export
conditions); the loaders read the threaded module's memory bounds from the
module. Done in 1.6: the concurrent duplex's `napi.Poll` /
`napi.Waker` are stable; `napi.Poll` for `AsyncIterator` (`next`) and
`Sink` (`write`, `close`), and a `close` that waits in a concurrent duplex
(experimental); `.wasm` packaging in the CLI (a `<name>-wasm32-wasi[-threads]`
package with an emnapi loader, and an `index.js` that falls back to it), so
the CLI's wasm target ids are stable; a write or close cut short rejects
with the cancel/abort reason, and `writer.abort()` tears a concurrent
duplex down at once even while a write blocks. Done in 1.5: the 1.4 additions (concurrent duplex, shared
generic interfaces, delay-loaded import binding on Windows) are stable;
the WebAssembly targets are stable, after running the native examples'
suites on them and fixing what that found (iterators under emnapi, writes
to buffer arguments, error messages, Deno's event loop); concurrent duplex
steps that wait without a pool thread (`napi.Poll`, `napi.Waker`);
Electron tests of import-bound builds (delay-loaded from `electron.exe` on
Windows). Done in 1.4: the 1.3 additions (streams, read-ahead, `Bytes`,
`spawnOnPool`, `Typed`, generic classes, static accessors, Bun and Deno)
are stable and CI requires Bun/Deno on every system and Firefox/WebKit;
import-bound Bun/Deno on Windows (delay-loaded Node-API); a concurrent,
socket-style duplex (`napi_duplex = .concurrent`); a shared
`interface Stack<T>` for the instantiations of a generic class. Done in
1.3: Bun and Deno, writable and duplex streams, read-ahead for
`AsyncIterator`, Firefox and WebKit browser tests, `napi.spawnOnPool`,
`napi.Typed`, generic classes, static accessors. Next: see the
[open issues](https://github.com/hunghg255/napi-zig/issues).

The public API and its stability guarantees are in [docs/API.md](docs/API.md);
changes are in [CHANGELOG.md](CHANGELOG.md).

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design, the type mapping table
above, and [`examples/`](examples) (basic, class, async, buffer, electron, wasm,
wasm-threads) for every feature in use. [CONTRIBUTING.md](CONTRIBUTING.md)
explains the repository layout and how to run each test suite.

## License

MIT. Vendored Node-API headers: MIT, see `vendor/node-api-headers/LICENSE`.
