// Type-level test: the declarations of the wasm packages' browser modules
// (1.16), as a browser app compiled with a bundler's module resolution sees
// them. `cli.test.mjs` copies this file next to the node_modules it
// installs the packed packages of hello-zig (the CLI's template) into, and
// runs the TypeScript compiler over it.
import addon, { load as loadAgain, type Addon } from '@acme/hello-zig-wasm32-wasi'
import { load, type LoadOptions } from '@acme/hello-zig-wasm32-wasi/load'
import wasm from '@acme/hello-zig-wasm32-wasi/wasm'
import { load as loadThreaded } from '@acme/hello-zig-wasm32-wasi-threads/load'
import threadsWasm from '@acme/hello-zig-wasm32-wasi-threads/wasm'
// The same through the main package, which re-exports them (1.16): what an
// app installed with pnpm imports.
import viaMain, { load as loadViaMain } from '@acme/hello-zig/wasm32-wasi'
import { load as loadThreadedViaMain, type LoadOptions as ThreadedOptions } from '@acme/hello-zig/wasm32-wasi-threads/load'
import threadsWasmViaMain from '@acme/hello-zig/wasm32-wasi-threads/wasm'

// The browser entry: an instance made on import, and load().
export const sum: number = addon.sum(2, 3)
export const greeting: string = addon.greet('types')
export const count: number = new addon.Counter(41).inc()
// @ts-expect-error the addon has no such function
addon.product(2, 3)
export const another: Promise<Addon> = loadAgain()

export async function single(): Promise<number> {
  // '<package>/wasm' is what the asset loader gives: a URL string.
  const url: string = wasm
  const options: LoadOptions = { wasm: new URL(url, import.meta.url) }
  const fromUrl = await load(options)
  const fromBytes = await load({ wasm: new Uint8Array(8), wasi: undefined })
  const fromResponse = await load({ wasm: await fetch(url) })
  // @ts-expect-error the single-threaded build starts no workers
  await load({ worker: new URL('./addon-thread.js', import.meta.url) })
  // @ts-expect-error no such option
  await load({ wasmUrl: url })
  return fromUrl.sum(1, 2) + fromBytes.sum(3, 4) + new fromResponse.Counter(null).inc()
}

export async function threaded(): Promise<number> {
  const addon = await loadThreaded({
    wasm: new URL(threadsWasm, import.meta.url),
    worker: new URL('./addon-thread.js', import.meta.url),
    reuseWorker: { size: 2, strict: true },
    memory: new WebAssembly.Memory({ initial: 512, maximum: 16384, shared: true }),
  })
  const other = await loadThreaded({
    onCreateWorker: ({ type, name }) => new Worker(new URL(`./addon-thread.js#${type}-${name}`, import.meta.url), { type: 'module' }),
  })
  // An Async result is a promise.
  const fib: Promise<number> = addon.fib(20)
  // @ts-expect-error reuseWorker takes a size, not a list
  await loadThreaded({ reuseWorker: [2] })
  return (await fib) + other.sum(1, 2)
}

// '<package>/worker' is an entry point of its own: a module with no exports.
export type ThreadModule = typeof import('@acme/hello-zig-wasm32-wasi-threads/worker')
export type ThreadModuleViaMain = typeof import('@acme/hello-zig/wasm32-wasi-threads/worker')

export async function throughTheMainPackage(): Promise<number> {
  const options: ThreadedOptions = { wasm: new URL(threadsWasmViaMain, import.meta.url), worker: './addon-thread.js' }
  const threaded = await loadThreadedViaMain(options)
  const single = await loadViaMain()
  // @ts-expect-error the single-threaded build starts no workers
  await loadViaMain({ worker: './addon-thread.js' })
  return viaMain.sum(1, 2) + single.sum(3, 4) + (await threaded.fib(10))
}
