// With a bundler's module resolution, '@acme/hello-zig' is also the browser
// entry (browser.mjs, 1.17): its default export and load().
import addon, { load, type Addon, type LoadOptions } from '@acme/hello-zig'

export const total: number = addon.sum(1, 2)
const options: LoadOptions = { wasm: new Uint8Array(8) }
export const another: Promise<Addon> = load(options)
// @ts-expect-error no such option
load({ wasmUrl: '' })
