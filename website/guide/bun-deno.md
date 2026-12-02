# Bun & Deno

Bun and Deno implement Node-API, so napi-zig addons load there unchanged -
native builds with either host binding, and WebAssembly builds. Both are
stable from napi-zig 1.4; CI runs every example's test suite under Bun 1.4
and Deno 2 on Linux, macOS and Windows.

## Loading

```js
// Bun
const addon = require('./my-addon.linux-x64-gnu.node') // or require('my-addon')

// Deno (Node compatibility)
import { createRequire } from 'node:module'
const require = createRequire(import.meta.url)
const addon = require('my-addon')

// Either, a package made by napi-zig's CLI from 1.18 (index.mjs)
import { sum } from 'my-addon'
```

On Windows the default import binding is delay-loaded, so the addon finds
Node-API in `bun.exe` or `deno.exe` without `--dynamic-host`.

## Known differences

| | Bun | Deno |
| --- | --- | --- |
| Method receivers | not checked by the runtime; napi-zig checks the type tag itself (so `Base.prototype.method.call(derived)` works here, unlike on Node.js) | same as Bun |
| Finalizers | conservative stack scanning can keep an object - and its `deinit` - alive a little longer | - |
| `napi_get_node_version` | - | reports the release `"Deno"` |
| `napi_members` `.writable = false` on methods | honoured | ignored: Deno defines every class method as writable |
| WebAssembly | `node:wasi` lacks `initialize` (the reference loaders supply it) | emnapi's `MessagePort` does not keep the event loop alive (the reference loaders use a timer) |

Every Node-API function napi-zig declares is exported by Bun 1.4 and Deno
2.9. With dynamic host binding, `napi.sys.isAvailable(name)` tells whether
the host has a function before you call it.

## Running the repository's suites

```sh
zig build test-bun    # needs bun on PATH, or: npm install --no-save bun
zig build test-deno   # needs deno on PATH, or: npm install --no-save deno
```

Both are skipped when the runtime is missing.
