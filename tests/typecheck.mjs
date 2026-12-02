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
