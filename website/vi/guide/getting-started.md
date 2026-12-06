# Bắt đầu

Trang này đưa bạn từ con số không tới một gói npm đã publish, kèm binary
dựng sẵn cho mọi nền tảng. Mất khoảng mười phút, phần lớn là chờ lần build
đầu tiên.

## 1. Cài công cụ

| Công cụ | Phiên bản | Để làm gì |
| --- | --- | --- |
| [Zig](https://ziglang.org/download/) | **0.17** (khuyến nghị 0.17.1) | biên dịch addon cho mọi target |
| [Node.js](https://nodejs.org) | **18.17** trở lên (khuyến nghị 20 hoặc 22) | chạy CLI và test |

Zig chỉ là một file nén: tải bản cho hệ điều hành của bạn ở
[ziglang.org/download](https://ziglang.org/download/), giải nén và thêm thư
mục vào `PATH` (Homebrew, Scoop hay `pip install ziglang` cũng được, miễn là
bản 0.17). Kiểm tra:

```sh
zig version    # 0.17.1
node --version # v18.17.0 trở lên
```

Bạn **không** cần Python, node-gyp, Visual Studio, Xcode hay trình biên
dịch C nào: Zig tự khai báo ABI của Node-API và có sẵn linker cho mọi
target.

## 2. Tạo project

```sh
npx @hunghg255/napi-zig-cli new my-addon
cd my-addon
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.24.0
npm install
```

`zig fetch` thêm package napi-zig vào `build.zig.zon` (chỉ Zig biết hash
của nó, nên CLI để bước này cho bạn). Sau đó `npx napi-zig doctor` kiểm tra
môi trường - phiên bản Zig so với bản package cần, phụ thuộc napi, phần
`napi` trong `package.json` - và chỉ cách sửa những gì nó tìm thấy. Project
trông như sau:

```
my-addon/
├── src/lib.zig            addon của bạn
├── build.zig              napi.addAddon(...)
├── build.zig.zon          phụ thuộc napi
├── index.js               loader: chọn binary theo nền tảng
├── index.d.mts            kiểu của index.mjs, điểm vào ES module do lệnh build ghi
├── browser.mjs            điểm vào cho trình duyệt và bundler (WebAssembly)
├── test/                  test với node:test (require và import)
├── package.json           "napi": { "name", "targets" }, các script
└── .github/workflows/ci.yml   build mọi target, test trên từng OS, publish khi có tag
```

`new` có vài tùy chọn (1.19, thử nghiệm) để bắt đầu theo cách khác:

```sh
npx @hunghg255/napi-zig-cli new my-addon --wasm             # thêm WebAssembly, kèm trang demo trên trình duyệt
npx @hunghg255/napi-zig-cli new my-addon --wasm --threads   # cả hai bản wasm
npx @hunghg255/napi-zig-cli new my-addon --targets linux-x64-gnu,darwin-arm64,win32-x64
npx @hunghg255/napi-zig-cli new my-addon --package-manager pnpm   # hoặc yarn, bun
npx @hunghg255/napi-zig-cli new my-addon --no-ci            # không có workflow GitHub
```

`--targets` đặt `napi.targets` (bước 5) và các hệ điều hành mà workflow
chạy test; `--package-manager` đổi các lệnh mà workflow và phần hướng dẫn
"Next steps" dùng. `--wasm` thêm `wasm32-wasi` vào danh sách target, emnapi
vào devDependencies, `test/wasm.test.mjs` và trang `demo/`:
`npm run build:wasm` build module WebAssembly, `npm run demo` phục vụ trang
tải nó tại `http://localhost:5173/demo/`. Xem
[Starting a project](/guide/cli#starting-a-project).

`src/lib.zig` có sẵn vài ví dụ:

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

Mọi khai báo `pub` đều được export; khối `comptime` ở cuối là thứ đăng ký
chúng.

## 3. Build

```sh
npm run build          # napi-zig build: tối ưu, cho máy hiện tại
npm run build:debug    # napi-zig build --debug: có kiểm tra an toàn và debug info
```

Lệnh này ghi `my-addon.<target>.node` (ví dụ `my-addon.linux-x64-gnu.node`),
`index.d.ts` và `index.mjs` cạnh `package.json`. `index.js` nạp binary của
nền tảng hiện tại:

```js
const addon = require('my-addon') // hoặc require('.') trong chính project
addon.sum(2, 3)            // 5
await addon.fib(30)        // 832040
```

Từ một ES module, import theo tên, hoặc lấy cả addon qua default export -
`index.mjs` export lại từng export của `index.js` theo tên:

```js
import addon, { sum, fib } from 'my-addon'
sum(2, 3)                  // 5
await fib(30)              // 832040
```

và `index.d.ts` mô tả nó:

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

Tham số tuỳ chọn `start: ?i64` thành tham số có thể bỏ qua, allocator biến
mất khỏi chữ ký của `greet` (nó được
[tiêm vào](/guide/functions#injected-parameters)), và doc comment đi theo.

## 4. Test

```sh
npm test    # node --test
```

`test/index.test.js` dùng `node:test`; thêm test của bạn bên cạnh. Vòng lặp
sửa-build-test thường là `npm run build:debug && npm test`, hoặc để
`npm run dev` (`napi-zig build --watch --debug --run "node --test"`, thử
nghiệm, 1.18) làm việc đó: nó build lại mỗi khi file nguồn thay đổi và chạy
test sau mỗi lần build, cho đến khi bấm Ctrl+C.

## 5. Build mọi nền tảng

Danh sách `napi.targets` trong `package.json` quyết định bạn phát hành cho
nền tảng nào:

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

Zig cross-compile, nên một máy build được tất cả:

```sh
npm run build:all      # napi-zig build --all
```

`npx napi-zig targets` liệt kê mọi target, gồm cả `darwin-universal` (một
file cho cả hai kiến trúc Mac) và hai target WebAssembly `wasm32-wasi`,
`wasm32-wasi-threads` (xem [WebAssembly](/guide/webassembly), tiếng Anh).

## 6. Publish kèm gói binary cho từng nền tảng

Bố cục giống các addon prebuilt phổ biến: gói chính chứa `index.js`,
`index.mjs`, các file khai báo kiểu và `browser.mjs`; mỗi nền tảng là một
gói nhỏ `<name>-<target>` trong `optionalDependencies`, nên npm chỉ cài
đúng gói khớp với máy người dùng.

```sh
npx napi-zig artifacts          # npm/<target>/package.json (os, cpu, libc) + optionalDependencies
npx napi-zig publish --dry-run  # kiểm tra; không upload gì
npx napi-zig publish            # gói nền tảng trước, gói chính sau cùng; chạy lại để làm tiếp
```

`npm run release` làm cả ba bước. Thực tế bạn để CI làm: workflow
`.github/workflows/ci.yml` được sinh sẵn build mọi target trên một runner
Linux, test binary trên Linux, macOS, Windows với Node.js 22 và 24, và
publish khi bạn push tag `v*`, kèm `--provenance`. Workflow publish bằng
npm trusted publishing (OIDC), nên không cần lưu token nào: trên
npmjs.com, mọi gói - gói chính và từng gói `<name>-<target>` - phải tin
workflow `ci.yml` của repo, có cho phép "npm publish" (hoặc, với npm 11.15
trở lên,
`npm trust github <package> --repo <owner>/<repo> --file ci.yml --allow-publish`). Gói phải có trên npm rồi mới tin được một workflow, nên
phiên bản đầu tiên của mỗi gói cần publish cách khác: `npx napi-zig
publish` từ máy bạn, hoặc một granular access token trong secret
`NPM_TOKEN` của repo, mà job dùng cho gói nào chưa tin workflow. Xem
[CI](/guide/cli#ci) (tiếng Anh).

```sh
npm version patch          # script "version" của nó, napi-zig version, giữ npm/ cùng phiên bản
git push --follow-tags
```

`npm version` kiểm tra git sạch, tăng version trong `package.json`, chạy
script `version` rồi commit và tạo tag. Project tạo bằng `napi-zig new` có
sẵn `"version": "napi-zig version"`: không có tham số, lệnh này đồng bộ
version của mọi gói `npm/<target>/` và các pin trong `optionalDependencies`
theo `package.json` (`publish` từ chối chạy khi chúng lệch nhau). Không dùng
`npm version` (pnpm, yarn) thì `napi-zig version patch` (hoặc `minor`,
`major`, `prerelease --preid beta`, một version cụ thể) tự tăng tất cả, không
commit hay tag; `--dry-run` chỉ in ra những gì sẽ đổi.

## Không dùng CLI

CLI chỉ điều khiển `zig build`. Để thêm addon vào một project Zig có sẵn,
fetch package rồi gọi `addAddon` trong `build.zig`:

```sh
zig fetch --save=napi git+https://github.com/hunghg255/napi-zig#v1.24.0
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
zig build                                   # debug, máy hiện tại
zig build -Doptimize=fast                   # release
zig build -Dtarget=x86_64-windows-gnu       # cross-compile
```

`addAddon` trả về `*Addon` với `lib`, `module`, `node_file`, `dts_file` để
bạn tuỳ biến thêm (thêm import, link thư viện C, cài vào thư mục khác bằng
`installTo`). Xem [Cross-compile và CLI](/guide/cli) (tiếng Anh).

## Tiếp theo

Các trang hướng dẫn chi tiết hiện có bằng tiếng Anh:

- [Hàm và ánh xạ kiểu](/guide/functions): mỗi kiểu Zig thành gì ở JS.
- [Class](/guide/classes) và [tác vụ async](/guide/async).
- Thư mục [`examples/`](https://github.com/hunghg255/napi-zig/tree/main/examples):
  mỗi nhóm tính năng là một project độc lập có test (`basic`, `class`,
  `async`, `buffer`, `electron`, `wasm`, `wasm-threads`).
  `cd examples/class && zig build && node --test` để chạy một ví dụ.
