// Compiles a TypeScript usage file against a generated index.d.ts.
//
// `moduleName` is the bare specifier the usage file imports the addon by;
// it is mapped to `dtsPath`. Resolves to the list of diagnostics (empty when
// the file type-checks), or to null when TypeScript is not installed -
// it is an optional dev dependency of the repository (`npm install`).
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = join(dirname(fileURLToPath(import.meta.url)), '..')

export async function typecheck(usageFile, moduleName, dtsPath) {
  const ts = await import('typescript').then((m) => m.default, () => null)
  if (!ts) return null

  const program = ts.createProgram([usageFile], {
    strict: true,
    noEmit: true,
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.NodeNext,
    moduleResolution: ts.ModuleResolutionKind.NodeNext,
    types: ['node'],
    typeRoots: [join(root, 'node_modules', '@types')],
    baseUrl: dirname(usageFile),
    paths: { [moduleName]: [dtsPath] },
  })
  return ts.getPreEmitDiagnostics(program).map((d) => {
    const where = d.file ? `${d.file.fileName}:${d.file.getLineAndCharacterOfPosition(d.start).line + 1} ` : ''
    return where + ts.flattenDiagnosticMessageText(d.messageText, '\n')
  })
}

// Compiles `usageFile` as a browser app's sources are: its imports resolved
// from the node_modules around it the way bundlers resolve them (the
// "types" and "import" conditions of exports maps), with the DOM's types
// and none of Node.js's. Resolves like typecheck().
export async function typecheckBrowserApp(usageFile) {
  const ts = await import('typescript').then((m) => m.default, () => null)
  if (!ts) return null

  const program = ts.createProgram([usageFile], {
    strict: true,
    noEmit: true,
    target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    lib: ['lib.es2022.d.ts', 'lib.dom.d.ts'],
    types: [],
  })
  return ts.getPreEmitDiagnostics(program).map((d) => {
    const where = d.file ? `${d.file.fileName}:${d.file.getLineAndCharacterOfPosition(d.start).line + 1} ` : ''
    return where + ts.flattenDiagnosticMessageText(d.messageText, '\n')
  })
}

// The module settings a TypeScript project resolves an installed package
// with: Node.js's resolution (the "node" condition, then "import" or
// "require" by the format of the importing file) and a bundler's ("import",
// or "require" for `import x = require()` with "module": "preserve").
// `cjs`: whether CommonJS files take part (`import x = require()` is an
// error under "module": "esnext"); `esm`: whether ES module files do
// (`import.meta` is an error under "module": "commonjs"; default true);
// `node`: whether the "node" condition applies - or, under node10, which
// reads no "exports", whether a package's "." is what Node.js loads
// (its "types"; the subpaths through "typesVersions", 1.18).
//
// The declarations of the installed packages are type-checked too (no
// skipLibCheck), with the DOM's types (the browser modules' need them, as
// do emnapi's) - except under node16: a Node.js project as `tsc --init`
// sets one up (skipLibCheck, Node.js's types alone), which must compile all
// the same.
const lib = ['lib.es2022.d.ts', 'lib.dom.d.ts']
export const RESOLUTION_MODES = {
  // "moduleResolution": "node" (node10), as older projects have it: a
  // CommonJS Node.js project, and a bundler's of before "bundler" (ES
  // modules), both with esModuleInterop. (1.18)
  node10: { cjs: true, esm: false, node: true, options: (ts) => ({ module: ts.ModuleKind.CommonJS, moduleResolution: ts.ModuleResolutionKind.Node10, esModuleInterop: true, lib, types: ['node'] }) },
  'node10-esnext': { cjs: false, node: true, options: (ts) => ({ module: ts.ModuleKind.ESNext, moduleResolution: ts.ModuleResolutionKind.Node10, esModuleInterop: true, lib, types: [] }) },
  node16: { cjs: true, node: true, options: (ts) => ({ module: ts.ModuleKind.Node16, moduleResolution: ts.ModuleResolutionKind.Node16, lib: ['lib.es2022.d.ts'], types: ['node'], skipLibCheck: true }) },
  nodenext: { cjs: true, node: true, options: (ts) => ({ module: ts.ModuleKind.NodeNext, moduleResolution: ts.ModuleResolutionKind.NodeNext, lib, types: ['node'] }) },
  bundler: { cjs: false, node: false, options: (ts) => ({ module: ts.ModuleKind.ESNext, moduleResolution: ts.ModuleResolutionKind.Bundler, lib, types: [] }) },
  'bundler-preserve': { cjs: true, node: false, options: (ts) => ({ module: ts.ModuleKind.Preserve, moduleResolution: ts.ModuleResolutionKind.Bundler, lib, types: [] }) },
}

// Compiles `files` (whose format - ES module or CommonJS - follows from
// the package.json files around them, as Node.js decides it) with the
// settings of RESOLUTION_MODES[mode]. Resolves like typecheck().
export async function typecheckWith(mode, files) {
  const ts = await import('typescript').then((m) => m.default, () => null)
  if (!ts) return null

  const program = ts.createProgram(files, {
    strict: true,
    noEmit: true,
    skipLibCheck: false,
    target: ts.ScriptTarget.ES2022,
    typeRoots: [join(root, 'node_modules', '@types')],
    ...RESOLUTION_MODES[mode].options(ts),
  })
  return ts.getPreEmitDiagnostics(program).map((d) => {
    const where = d.file ? `${d.file.fileName}:${d.file.getLineAndCharacterOfPosition(d.start).line + 1} ` : ''
    return where + ts.flattenDiagnosticMessageText(d.messageText, '\n')
  })
}
