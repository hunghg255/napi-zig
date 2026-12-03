# napi-zig là gì?

napi-zig biến một file Zig bình thường thành
[native addon cho Node.js](https://nodejs.org/api/n-api.html). Bạn viết hàm
và struct `pub` như thường lệ; một dòng

```zig
comptime {
    napi.module(@This());
}
```

duyệt các khai báo công khai của file tại comptime và sinh ra phần còn lại:

- **hàm** thành hàm JS. Đối số và kết quả được chuyển đổi theo kiểu và
  được kiểm tra (tham số `u8` từ chối `1.5`, `-1` và `"1"`); error union
  thành exception; tham số `std.mem.Allocator` nhận một arena theo từng
  lần gọi;
- **struct có `pub fn`** thành class (`init` là constructor, field là
  thuộc tính, `deinit` chạy khi object bị GC thu hồi);
- **struct thường, enum và tagged union** thành object, union chuỗi và
  discriminated union;
- **`napi.Async(T)`** chạy việc trên thread pool và trả về `Promise<T>`;
  **`napi.ThreadsafeFunction`** gọi JS từ mọi thread; iterator, async
  iterator và stream WHATWG chỉ cách một kiểu bọc;
- **`index.d.ts`** được sinh từ chính phần reflection đó, kèm tên tham số và
  doc comment.

Hàm build `napi.addAddon` tạo `<name>.node` và `index.d.ts`, cross-compile
sang Linux (glibc và musl), macOS (cả universal), Windows và WebAssembly từ
bất kỳ máy nào. CLI
[`@hunghg255/napi-zig-cli`](https://www.npmjs.com/package/@hunghg255/napi-zig-cli)
tạo project, build mọi target và publish các gói npm theo từng nền tảng.

## Vì sao là Zig?

napi-zig lấy *ý tưởng* từ [napi-rs](https://napi.rs) nhưng thiết kế lại theo
thế mạnh của Zig:

| | Cách làm |
| --- | --- |
| **Không macro, không codegen binding** | `napi.module(@This())` duyệt các khai báo `pub` bằng `@typeInfo` tại comptime và sinh `napi_callback` cho từng hàm. |
| **Cấp phát tường minh** | Hàm nào cần bộ nhớ thì nhận `std.mem.Allocator` (arena theo lần gọi). Không có allocator ẩn. |
| **Lỗi là giá trị** | `E!T` -> ném JS `Error` với `code` là tên lỗi Zig. `env.throw(.type_error, "...", .{})` cho thông báo tuỳ biến. |
| **Không cần C toolchain** | ABI của Node-API được khai báo trực tiếp bằng Zig (`src/sys/sys.zig`, dùng riêng được qua module `napi-sys`), không `@cImport`, không header lúc build. |
| **Cross-compile sẵn có** | `zig build -Dtarget=aarch64-macos` trên Linux là đủ - cả Windows, không cần Visual Studio hay node-gyp. |
| **`.d.ts` từ cùng một nguồn** | Bộ sinh kiểu chạy lại đúng phần reflection đó **cho chính target đang build** (kể cả khi cross-compile, kể cả code chỉ dành cho một hệ điều hành), nên JS và TS không thể lệch nhau. |

## So với napi-rs

Cả hai đều tạo addon Node-API thông thường; khác nhau ở cách mô tả binding:
napi-rs dùng attribute macro `#[napi]`, còn napi-zig không cần chú thích gì -
mọi khai báo `pub` của file gốc đều được export, và kiểu Zig quyết định nó
thành gì ở JS. Chi phí mỗi lần gọi ngang nhau ([benchmark](/benchmarks)).

[`examples/napi-rs-compat`](https://github.com/hunghg255/napi-zig/tree/main/examples/napi-rs-compat)
chạy chính bộ test của napi-rs với một addon napi-zig cùng API JS:
**243 test qua**, không còn khoảng trống nào (phần còn lại kiểm tra những gì
riêng của Rust hoặc napi-rs). Bảng đối chiếu khái niệm có ở
[hướng dẫn chuyển từ napi-rs](/migrating-from-napi-rs) (tiếng Anh).

## Runtime được hỗ trợ

| Runtime | Trạng thái |
| --- | --- |
| Node.js >= 18.17 | ổn định; Linux, macOS, Windows |
| Electron | ổn định; main, renderer, utility process |
| Bun | ổn định (từ 1.4) |
| Deno 2 | ổn định (từ 1.4) |
| WebAssembly (emnapi) | ổn định (từ 1.5); Node.js, Bun, Deno, Chromium, Firefox, WebKit |

## Độ ổn định

Từ 1.0.0 dự án theo semantic versioning. [Tài liệu API](/reference/api) liệt
kê phần **ổn định** (chỉ đổi ở bản major) và phần **thử nghiệm** (có thể đổi
ở bản minor; hãy ghim đúng phiên bản nếu dùng). Tính năng mới bắt đầu ở mức
thử nghiệm và lên mức ổn định sau một chu kỳ release CI xanh trên mọi hệ
điều hành, runtime và trình duyệt.

Trong 1.22, phần **thử nghiệm** gồm: các tuỳ chọn của `napi-zig new` (mới
trong 1.19), module `napi-sys`, API Zig của `napi.typegen` / `napi.convert`,
`napi.Class(T)` và API lập trình của CLI. `napi-zig build --watch` lên mức ổn
định từ 1.22, các export `./load`, `./wasm`, `./worker` của gói wasm lên mức ổn
định từ 1.21, `napi-zig version` / `napi-zig doctor` từ 1.19,
`napi.Latch(T)`, `napi.Channel(T)` và `napi_extends` với generator class lên
mức ổn định từ 1.18, `napi.InstanceData(T)` từ 1.16, generator class
(`napi_iterator`) từ 1.15, `throw()` của
`napi.AsyncIterator` từ 1.13, `napi.ReadableStream` từ 1.12. Lịch sử thay đổi:
[changelog](/changelog).

## Yêu cầu

- **Zig 0.17** (0.17.x; API `@typeInfo` và build system khác các bản cũ).
- **Node.js >= 18.17** (Node-API version 8); hoặc Bun 1.4, Deno 2, emnapi
  1.x cho WebAssembly.

Sẵn sàng? [Bắt đầu thôi](/vi/guide/getting-started).
