// The JavaScript that loads a WebAssembly build of an addon through emnapi
// (the Node-API implementation for WebAssembly): written next to the .wasm
// by `napi-zig build` and shipped in its npm package by `napi-zig
// artifacts`. Generated from the reference loaders of napi-zig's wasm
// examples (examples/wasm/load.cjs, examples/wasm-threads/load.cjs).

import { binaryName } from './targets.mjs'
import { wasmMemoryImport } from './wasm-memory.mjs'
import { createBrowserWasi } from './browser-wasi.mjs'
import { esmEntry, esmEntryTypes } from './esm.mjs'

/** The emnapi packages a loader needs, as npm dependency ranges. */
export const EMNAPI_DEPENDENCIES = {
  '@emnapi/core': '^1.4.0',
  '@emnapi/runtime': '^1.4.0',
}
export const EMNAPI_THREADS_DEPENDENCIES = {
  ...EMNAPI_DEPENDENCIES,
  '@emnapi/wasi-threads': '^1.0.0',
}

// The linker's defaults in addAddon (wasm_initial_memory / wasm_max_memory):
// only used if a threaded module does not import its memory as `env.memory`
// (which napi-zig's builds always do; the loaders read the bounds from there).
export const DEFAULT_INITIAL_MEMORY = 32 << 20
export const DEFAULT_MAX_MEMORY = 2 ** 30

/** `<name>.<target>.cjs`: the module that loads `<name>.<target>.wasm` in Node.js (and Bun, Deno). */
export function loaderName(addonName, target) {
  return `${addonName}.${target.id}.cjs`
}

/**
 * `<name>.<target>.node.mjs`: the ES module entry of the loader for Node.js,
 * Bun and Deno, which exports the addon's exports by name (1.18).
 */
export function nodeEsmName(addonName, target) {
  return `${addonName}.${target.id}.node.mjs`
}

/** `<name>.<target>.worker.cjs`: what each wasm thread runs in Node.js. */
export function workerName(addonName, target) {
  return `${addonName}.${target.id}.worker.cjs`
}

/** `<name>.<target>.browser.mjs`: the ES module that loads the .wasm in browsers and bundlers. */
export function browserLoaderName(addonName, target) {
  return `${addonName}.${target.id}.browser.mjs`
}

/**
 * `<name>.<target>.browser-load.mjs`: `load()` alone, for browsers and bundlers
 * (the package's "./load" export), without the instance the browser entry
 * creates on import. (1.15)
 */
export function browserLoadName(addonName, target) {
  return `${addonName}.${target.id}.browser-load.mjs`
}

/** `<name>.<target>.browser-worker.mjs`: what each wasm thread runs in a browser (a module worker). */
export function browserWorkerName(addonName, target) {
  return `${addonName}.${target.id}.browser-worker.mjs`
}

/**
 * `<name>.<target>.d.mts`: the addon's declarations (the `.d.ts` its build
 * generated), which the declarations of the browser loaders refer to as
 * `./<name>.<target>.mjs`. Copied by `napi-zig build` and `artifacts`, not
 * generated here. (1.16)
 */
export function addonTypesName(addonName, target) {
  return `${addonName}.${target.id}.d.mts`
}

/**
 * `<name>.<target>.d.cts`: the same declarations again, as those of the
 * CommonJS loader `<name>.<target>.cjs` (what the package's "node" and
 * "default" conditions load): its `module.exports` is the addon's exports.
 * TypeScript reads them for '<package>' with Node.js's module resolution
 * ("moduleResolution": "node16" / "nodenext"). Copied like the `.d.mts`. (1.17)
 */
export function addonCjsTypesName(addonName, target) {
  return `${addonName}.${target.id}.d.cts`
}

/** `x.mjs` -> `x.d.mts`, `x.wasm` -> `x.wasm.d.mts`: the declarations of a file. */
export function typesName(file) {
  return file.endsWith('.mjs') ? `${file.slice(0, -'.mjs'.length)}.d.mts` : `${file}.d.mts`
}

/**
 * The files that load a wasm target's binary: `{ name: contents }`. The
 * browser modules come with TypeScript declarations (1.16). `names`: the
 * addon's exports (`exportedNames` of its declarations), which the ES
 * module entry for Node.js exports by name (1.18).
 */
export function wasmLoaderFiles(project, target, names = []) {
  const threaded = Boolean(target.threads)
  const { addonName } = project
  const binary = binaryName(addonName, target)
  const memory = project.wasm ?? {}
  const files = {
    [loaderName(addonName, target)]: threaded ? threadedLoader(binary, workerName(addonName, target), memory) : loader(binary),
  }
  if (threaded) files[workerName(addonName, target)] = worker()
  const nodeEsm = nodeEsmName(addonName, target)
  files[nodeEsm] = esmEntry(`./${loaderName(addonName, target)}`, names)
  files[typesName(nodeEsm)] = esmEntryTypes(`./${addonTypesName(addonName, target).slice(0, -'.d.mts'.length)}.mjs`, `the declarations of ${nodeEsm}`)
  const entry = browserLoaderName(addonName, target)
  const load = browserLoadName(addonName, target)
  files[entry] = browserEntry(load, threaded)
  files[load] = threaded ? threadedBrowserLoader(binary, browserWorkerName(addonName, target), memory) : browserLoader(binary)
  if (threaded) files[browserWorkerName(addonName, target)] = browserWorker()
  // Declarations: what TypeScript reads for '<package>' (with a bundler's
  // resolution, which takes "import"), '<package>/load', '/wasm' and
  // '/worker'.
  files[typesName(entry)] = browserEntryTypes(load)
  files[typesName(load)] = loadTypes(addonTypesName(addonName, target), threaded)
  files[typesName(binary)] = wasmTypes()
  if (threaded) files[typesName(browserWorkerName(addonName, target))] = workerTypes()
  return files
}

/** The `package.json` fields that point at a wasm target's loaders. */
export function wasmPackageEntries(addonName, target) {
  const require = { types: `./${addonCjsTypesName(addonName, target)}`, default: `./${loaderName(addonName, target)}` }
  const nodeEsm = nodeEsmName(addonName, target)
  const node = { import: { types: `./${typesName(nodeEsm)}`, default: `./${nodeEsm}` }, default: require }
  const entry = browserLoaderName(addonName, target)
  const browser = { types: `./${typesName(entry)}`, default: `./${entry}` }
  const typed = (file) => ({ types: `./${typesName(file)}`, default: `./${file}` })
  const subpaths = {
    './load': browserLoadName(addonName, target),
    './wasm': binaryName(addonName, target),
    ...(target.threads ? { './worker': browserWorkerName(addonName, target) } : {}),
  }
  return {
    main: loaderName(addonName, target),
    // (TypeScript without "exports": "moduleResolution": "node10", which
    // finds the subpaths' declarations through "typesVersions", 1.18.)
    types: addonCjsTypesName(addonName, target),
    typesVersions: { '*': Object.fromEntries(Object.entries(subpaths).map(([key, file]) => [key.slice(2), [`./${typesName(file)}`]])) },
    browser: entry,
    // Node.js, Bun and Deno match "node": the CommonJS loader (node:wasi,
    // worker_threads) - for an import, through an ES module entry that
    // exports the addon's exports by name as well (1.18). Browsers and
    // bundlers for the web match "browser" (or "import"): the ES module
    // that fetches the .wasm.
    //
    // Each branch with its own declarations (1.17): TypeScript matches
    // "node" with Node.js's resolution ("node16" / "nodenext": the addon,
    // as the loader's module.exports for a require, by name and as the
    // default export for an import), "import" with a bundler's (the browser
    // entry: default and load()), and "default" for a require() with a
    // bundler's.
    //
    // For bundlers that leave `new URL('./x', import.meta.url)` and
    // `new Worker(new URL(...))` as they are (esbuild; Rollup without
    // plugins): "./load" is load() without an instance on import, "./wasm"
    // the module (for an asset loader), "./worker" what each thread runs (a
    // second entry point to bundle); load({ wasm, worker }) takes the URLs
    // the bundler gives them. (1.15) Each with its declarations (1.16): ES
    // modules, for every condition.
    exports: {
      '.': { node, browser, import: browser, default: require },
      ...Object.fromEntries(Object.entries(subpaths).map(([key, file]) => [key, typed(file)])),
      './package.json': './package.json',
      './*': './*',
    },
  }
}

const header = (what) => `// Generated by napi-zig: ${what}
// through emnapi (@emnapi/core, @emnapi/runtime).
'use strict'
`

const esmHeader = (what) => `// Generated by napi-zig: ${what}
// through emnapi (@emnapi/core, @emnapi/runtime).
`

/** Explicit bounds ("napi.wasm" in package.json, in bytes) as pages, or the module's own. */
function memoryBounds(options) {
  const pages = (bytes) => String(Math.ceil(bytes / 65536))
  return {
    initial: options.initialMemory != null ? pages(options.initialMemory) : 'imported.initial',
    maximum: options.maxMemory != null ? pages(options.maxMemory) : 'imported.maximum',
  }
}

/** Declares `memory`, the shared memory of a threaded module (`found`: what wasmMemoryImport returned). */
function memorySource(options, found, indent = '') {
  const { initial, maximum } = memoryBounds(options)
  const overridden = options.initialMemory != null || options.maxMemory != null
  return [
    '// One memory shared by every thread, with the bounds the module imports',
    `// it with (as linked by build.zig: wasm_initial_memory, wasm_max_memory)${overridden ? ',' : '.'}`,
    ...(overridden ? ['// overridden by "napi.wasm" in package.json.'] : []),
    `const imported = ${found} ?? { initial: ${DEFAULT_INITIAL_MEMORY / 65536}, maximum: ${DEFAULT_MAX_MEMORY / 65536} }`,
    `const memory = new WebAssembly.Memory({ initial: ${initial}, maximum: ${maximum}, shared: true })`,
  ].join(`\n${indent}`)
}

const shared = `
// Bun's node:wasi has no \`initialize\` (the entry point of reactor modules
// such as this one); do what it does there.
function newWasi() {
  const wasi = new WASI({ version: 'preview1' })
  if (typeof wasi.initialize !== 'function') {
    wasi.initialize = (instance) => {
      wasi.setMemory(instance.exports.memory)
      instance.exports._initialize?.()
    }
  }
  return wasi
}
`

const context = `
// emnapi keeps the event loop alive while work is pending by holding a
// referenced MessagePort, which Deno does not count: there a referenced
// timer does the job instead.
function context() {
  const ctx = getDefaultContext()
  if (globalThis.Deno && ctx.refCounter && !ctx.refCounter.napiZigTimer) {
    let count = 0
    let timer = null
    ctx.refCounter = {
      napiZigTimer: true,
      increase() {
        if (count++ === 0) timer = setInterval(() => {}, 1 << 30)
      },
      decrease() {
        if (count === 0) return
        if (--count === 0) clearInterval(timer)
      },
    }
  }
  return ctx
}
`

function loader(binary) {
  return `${header('loads the wasm32-wasi build of this addon')}
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { WASI } = require('node:wasi')
const { instantiateNapiModuleSync } = require('@emnapi/core')
const { getDefaultContext } = require('@emnapi/runtime')
${shared}${context}
const { napiModule } = instantiateNapiModuleSync(readFileSync(join(__dirname, ${JSON.stringify(binary)})), {
  context: context(),
  wasi: newWasi(),
})
module.exports = napiModule.exports
`
}

function threadedLoader(binary, workerFile, options) {
  return `${header('loads the threaded wasm32-wasi build of this addon')}
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { WASI } = require('node:wasi')
const { Worker } = require('node:worker_threads')
const { instantiateNapiModuleSync } = require('@emnapi/core')
const { getDefaultContext } = require('@emnapi/runtime')
${shared}${context}
// The limits of the memory a module imports as env.memory, read from its
// import section (WebAssembly.Module.imports() does not report them).
${wasmMemoryImport}

const bytes = readFileSync(join(__dirname, ${JSON.stringify(binary)}))
${memorySource(options, 'wasmMemoryImport(bytes)')}
const { napiModule } = instantiateNapiModuleSync(bytes, {
  context: context(),
  wasi: newWasi(),
  // Each thread the addon spawns is a worker running ${workerFile}.
  onCreateWorker: () => new Worker(join(__dirname, ${JSON.stringify(workerFile)}), { env: process.env }),
  waitThreadStart: 5000,
  // Under Bun, a finished thread's worker is kept for the next thread rather
  // than terminated: terminating one races with other threads growing the
  // shared memory and can crash Bun ("Bun and threads" under WebAssembly in
  // napi-zig's docs/API.md).
  reuseWorker: globalThis.Bun ? true : undefined,
  overwriteImports(imports) {
    imports.env.memory = memory
  },
})
module.exports = napiModule.exports
`
}

function worker() {
  return `${header('runs one thread of the threaded wasm32-wasi build of this addon')}
const { parentPort } = require('node:worker_threads')
const { WASI } = require('node:wasi')
const { instantiateNapiModuleSync, MessageHandler } = require('@emnapi/core')
${shared}
const postMessage = (message) => parentPort.postMessage(message)
// emnapi's thread-side code talks to the main thread through the web
// worker globals; give it those names on Node.js.
Object.assign(globalThis, { self: globalThis, postMessage })

const handler = new MessageHandler({
  postMessage,
  onLoad({ wasmModule, wasmMemory }) {
    return instantiateNapiModuleSync(wasmModule, {
      childThread: true,
      wasi: newWasi(),
      postMessage,
      overwriteImports(imports) {
        imports.env.memory = wasmMemory
      },
    })
  },
})

parentPort.on('message', (data) => handler.handle({ data }))
`
}

// --- browsers and bundlers ----------------------------------------------------

const fetchBytes = `
// The .wasm's bytes: \`source\` is a URL (or string), a Response, bytes, or
// a compiled WebAssembly.Module (passed through).
async function bytesOf(source) {
  if (source instanceof WebAssembly.Module || source instanceof ArrayBuffer || ArrayBuffer.isView(source)) return source
  const response = typeof Response !== 'undefined' && source instanceof Response ? source : await fetch(source)
  if (!response.ok) throw new Error(\`could not fetch \${response.url || source}: HTTP \${response.status}\`)
  return new Uint8Array(await response.arrayBuffer())
}
`

/** The browser entry ("browser" / "import"): `load` and an instance made on import. */
function browserEntry(loadFile, threaded) {
  const what = threaded ? 'the threaded wasm32-wasi build' : 'the wasm32-wasi build'
  return `${esmHeader(`loads ${what} of this addon in browsers and bundlers`)}//
//   import addon from '<package>'          // instantiated once, on import
//   import { load } from '<package>'       // load(options): another instance
//
// '<package>/load' is load() without the instance made here on import, for
// bundlers that ${threaded ? 'copy neither the .wasm nor the thread worker' : 'do not copy the .wasm'} by themselves:
// see ${loadFile}.
import { load } from ${JSON.stringify(`./${loadFile}`)}

export { load }
export default await load()
`
}

function browserLoader(binary) {
  return `${esmHeader('loads the wasm32-wasi build of this addon in browsers and bundlers')}//
//   import { load } from '<package>/load'
//   const addon = await load({ wasm, wasi, context })
//
// \`wasm\`: where the .wasm is, if not next to this file - with a bundler
// that leaves \`new URL('./x.wasm', import.meta.url)\` as it is (esbuild,
// Rollup without a plugin for it), the URL it gives '<package>/wasm' as an
// asset (or copy the .wasm next to the bundle).
import { instantiateNapiModule } from '@emnapi/core'
import { getDefaultContext } from '@emnapi/runtime'

// A console for stdout/stderr, clocks and random bytes: enough WASI for a
// module that does not touch files (pass \`wasi\` for more).
${createBrowserWasi}

// (The pattern Vite and webpack know: they copy the .wasm and rewrite the URL.)
const wasmUrl = new URL(${JSON.stringify(`./${binary}`)}, import.meta.url)
${fetchBytes}
export async function load(options = {}) {
  const { napiModule } = await instantiateNapiModule(await bytesOf(options.wasm ?? wasmUrl), {
    context: options.context ?? getDefaultContext(),
    wasi: options.wasi ?? createBrowserWasi(),
  })
  return napiModule.exports
}
`
}

function threadedBrowserLoader(binary, workerFile, options) {
  return `${esmHeader('loads the threaded wasm32-wasi build of this addon in browsers and bundlers')}//
// Threads are Web Workers sharing one WebAssembly.Memory, which takes a
// SharedArrayBuffer: the page must be cross-origin isolated (served with
// Cross-Origin-Opener-Policy: same-origin and Cross-Origin-Embedder-Policy:
// require-corp). Load it in a worker rather than on the page's main thread,
// which may not block.
//
//   import { load } from '<package>/load'
//   const addon = await load({ wasm, worker, wasi, context, memory, reuseWorker, onCreateWorker })
//
// \`wasm\` and \`worker\`: where the .wasm and the thread worker are, if not
// next to this file - with a bundler that leaves \`new URL('./x.wasm',
// import.meta.url)\` and \`new Worker(new URL(...))\` as they are (esbuild,
// Rollup without plugins for them): the URL it gives '<package>/wasm' as an
// asset, and the URL of '<package>/worker' bundled as an entry point of its
// own (a module worker). \`onCreateWorker\` replaces \`worker\` with a function
// that returns a new Worker.
import { instantiateNapiModule } from '@emnapi/core'
import { getDefaultContext } from '@emnapi/runtime'

// The limits of the memory a module imports as env.memory, read from its
// import section (WebAssembly.Module.imports() does not report them).
${wasmMemoryImport}

// A console for stdout/stderr, clocks and random bytes: enough WASI for a
// module that does not touch files (pass \`wasi\` for more).
${createBrowserWasi}

// (The pattern Vite and webpack know: they copy the .wasm and rewrite the URL.)
const wasmUrl = new URL(${JSON.stringify(`./${binary}`)}, import.meta.url)
${fetchBytes}
export async function load(options = {}) {
  const bytes = await bytesOf(options.wasm ?? wasmUrl)
  const memory = options.memory ?? createMemory(bytes instanceof WebAssembly.Module ? null : bytes)
  const { napiModule } = await instantiateNapiModule(bytes, {
    context: options.context ?? getDefaultContext(),
    wasi: options.wasi ?? createBrowserWasi({ memory }),
    // A worker cannot start while the thread that asked for it is busy, so
    // a few are kept ready (as many as napi-zig's Async pool has threads by
    // default); more are started when needed.
    reuseWorker: options.reuseWorker ?? { size: 4, strict: false },
    // Each thread the addon spawns is a module worker running ${workerFile}.
    onCreateWorker:
      options.onCreateWorker ??
      (options.worker != null
        ? () => new Worker(options.worker, { type: 'module' })
        : () => new Worker(new URL(${JSON.stringify(`./${workerFile}`)}, import.meta.url), { type: 'module' })),
    overwriteImports(imports) {
      imports.env.memory = memory
    },
  })
  return napiModule.exports
}

function createMemory(bytes) {
  ${memorySource(options, '(bytes && wasmMemoryImport(bytes))', '  ')}
  return memory
}
`
}

function browserWorker() {
  return `${esmHeader('runs one thread of the threaded wasm32-wasi build of this addon in a browser')}import { instantiateNapiModuleSync, MessageHandler } from '@emnapi/core'

${createBrowserWasi}

const handler = new MessageHandler({
  onLoad({ wasmModule, wasmMemory }) {
    return instantiateNapiModuleSync(wasmModule, {
      childThread: true,
      wasi: createBrowserWasi({ memory: wasmMemory, child: true }),
      overwriteImports(imports) {
        imports.env.memory = wasmMemory
      },
    })
  },
})

globalThis.onmessage = (event) => handler.handle(event)
`
}

// --- declarations -------------------------------------------------------------

const typesHeader = (what) => `// Generated by napi-zig: ${what}.
`

function browserEntryTypes(loadFile) {
  const from = JSON.stringify(`./${loadFile}`)
  return `${typesHeader('the declarations of the browser entry of this package')}import type { Addon } from ${from}

export { load } from ${from}
export type { Addon, LoadOptions } from ${from}

/** The addon, instantiated once, on import. */
declare const addon: Addon
export default addon
`
}

function loadTypes(addonTypes, threaded) {
  // './<name>.<target>.d.mts' is the declaration file of './<name>.<target>.mjs'.
  const addon = JSON.stringify(`./${addonTypes.slice(0, -'.d.mts'.length)}.mjs`)
  const threadOptions = threaded
    ? `
  /**
   * The thread worker: the URL of '<package>/worker' bundled as an entry
   * point of its own (a module worker), for bundlers that leave
   * \`new Worker(new URL(...))\` as it is. Default: next to this file.
   */
  worker?: string | URL
  /** A function that returns a new Worker running '<package>/worker'; replaces \`worker\`. */
  onCreateWorker?: (info: { type: 'thread' | 'async-work'; name: string }) => Worker
  /** Workers kept ready (default \`{ size: 4, strict: false }\`), as emnapi takes it. */
  reuseWorker?: boolean | number | { size: number; strict?: boolean }
  /**
   * The shared memory (default: one with the bounds the module imports
   * \`env.memory\` with).
   */
  memory?: WebAssembly.Memory`
    : ''
  return `${typesHeader(`the declarations of load() for the ${threaded ? 'threaded ' : ''}wasm32-wasi build of this addon`)}import type { Context } from '@emnapi/runtime'
import type * as AddonModule from ${addon}

/** The addon's exports, as its .d.ts describes them. */
export type Addon = typeof AddonModule

/** A WASI implementation, as emnapi takes it (node:wasi's WASI, or one for browsers). */
export interface WasiInstance {
  readonly wasiImport?: Record<string, any>
  initialize(instance: object): void
  start(instance: object): number
  getImportObject?(): any
}

export interface LoadOptions {
  /**
   * The .wasm: its URL (default: next to this file, which bundlers that
   * copy \`new URL('./x.wasm', import.meta.url)\` take care of), a Response,
   * its bytes, or a compiled module.
   */
  wasm?: string | URL | Response | ArrayBuffer | ArrayBufferView | WebAssembly.Module
  /** Default: a minimal WASI for browsers (console, clocks, random bytes; no files). */
  wasi?: WasiInstance
  /** The emnapi context (default: \`getDefaultContext()\` of @emnapi/runtime). */
  context?: Context${threadOptions}
}

/** Instantiates the addon: another instance on every call. */
export declare function load(options?: LoadOptions): Promise<Addon>
`
}

function wasmTypes() {
  return `${typesHeader("the declarations of '<package>/wasm'")}
/**
 * What the bundler's asset loader gives the .wasm: its URL (esbuild's
 * \`file\` loader, @rollup/plugin-url), relative to the bundle.
 */
declare const url: string
export default url
`
}

function workerTypes() {
  return `${typesHeader("the declarations of '<package>/worker'")}
// What each thread runs: bundled as an entry point of its own, it exports nothing.
export {}
`
}

// --- the main package's re-exports ---------------------------------------------
//
// Strict package managers (pnpm; Yarn PnP) let an app import only its own
// dependencies: not the wasm package, an optional dependency of the main
// package. So the main package re-exports what the wasm package exports
// for browsers and bundlers, as `<package>/<target>[/load|/wasm|/worker]`.
// The re-exports import the wasm package from inside the main package,
// where it is a dependency; bundlers resolve imports from a file's real
// path (pnpm's symlinks resolved), so they find it there. (1.16)

/** The directory of the main package that holds the re-exports: `wasm/<target>/`. */
export const MAIN_WASM_DIR = 'wasm'

/** The re-exports of one wasm package, `{ name: contents }`, for `wasm/<target>/`. */
export function mainWasmFiles(wasmPackage, target) {
  const header = (what) => `// Generated by napi-zig artifacts: ${what} of
// ${wasmPackage}, re-exported by this package, which depends on it
// (with pnpm, an app can only import its own dependencies).
`
  const pkg = JSON.stringify(wasmPackage)
  const sub = (path) => JSON.stringify(`${wasmPackage}/${path}`)
  const files = {
    'index.mjs': `${header('the browser entry')}export { default, load } from ${pkg}\n`,
    'index.d.mts': `${header('the declarations of the browser entry')}import type { Addon } from ${sub('load')}

export { load } from ${sub('load')}
export type { Addon, LoadOptions } from ${sub('load')}

/** The addon, instantiated once, on import. */
declare const addon: Addon
export default addon
`,
    'load.mjs': `${header("'/load'")}export { load } from ${sub('load')}\n`,
    'load.d.mts': `${header("the declarations of '/load'")}export * from ${sub('load')}\n`,
    'wasm.mjs': `${header("'/wasm' (the .wasm, through the bundler's asset loader)")}export { default } from ${sub('wasm')}\n`,
    'wasm.d.mts': `${header("the declarations of '/wasm'")}export { default } from ${sub('wasm')}\n`,
  }
  if (target.threads) {
    files['worker.mjs'] = `${header("'/worker' (what each thread runs: an entry point to bundle)")}import ${sub('worker')}\n`
    files['worker.d.mts'] = `${header("the declarations of '/worker'")}export {}\n`
  }
  return files
}

/** The main package's `exports` entries for the re-exports of a wasm target. */
export function mainWasmExports(target) {
  const entry = (name) => ({ types: `./${MAIN_WASM_DIR}/${target.id}/${name}.d.mts`, default: `./${MAIN_WASM_DIR}/${target.id}/${name}.mjs` })
  return {
    [`./${target.id}`]: entry('index'),
    [`./${target.id}/load`]: entry('load'),
    [`./${target.id}/wasm`]: entry('wasm'),
    ...(target.threads ? { [`./${target.id}/worker`]: entry('worker') } : {}),
  }
}

/**
 * The main package's `typesVersions["*"]` entries for the re-exports of a
 * wasm target: what TypeScript reads for those subpaths with
 * "moduleResolution": "node10", which knows no `exports`. (1.18)
 */
export function mainWasmTypesVersions(target) {
  return Object.fromEntries(Object.entries(mainWasmExports(target)).map(([key, entry]) => [key.slice(2), [entry.types]]))
}
