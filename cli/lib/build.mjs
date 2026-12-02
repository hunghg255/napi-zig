import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { loadProject } from './project.mjs'
import { DEFAULT_GLIBC, androidLibcFile, androidNdk, binaryName, findTarget, hostTargetId, zigTriple } from './targets.mjs'
import { createUniversal } from './macho.mjs'
import { run, zigExe } from './exec.mjs'
import { addonCjsTypesName, addonTypesName, wasmLoaderFiles } from './wasm.mjs'
import { exportedNames, writeMainEsm } from './esm.mjs'

const OPTIMIZE_MODES = { debug: 'debug', safe: 'safe', fast: 'fast', small: 'small' }
// Spellings used by Zig before 0.17.
const LEGACY_MODES = { Debug: 'debug', ReleaseSafe: 'safe', ReleaseFast: 'fast', ReleaseSmall: 'small' }

export function optimizeMode(name = 'fast') {
  const mode = OPTIMIZE_MODES[name] ?? LEGACY_MODES[name]
  if (!mode) throw new Error(`unknown optimize mode '${name}' (expected debug, safe, fast or small)`)
  return mode
}

/**
 * Whether `target` is built for zig's `native` target: the host's own CPU
 * model and libc. Only a plain `napi-zig build` (no `--target`, no `--all`,
 * no `--portable`) does that, for local development; anything else may end
 * up in a published package, so it gets an explicit triple - a baseline
 * CPU, and glibc 2.28 for *-gnu - even for the host platform.
 */
export function buildsNative(target, options = {}) {
  if (options.portable || options.all || options.targets?.length) return false
  return target.id === hostTargetId()
}

/** The `zig build` arguments (after `--prefix`) for one target. */
export function zigBuildArgs(target, options = {}) {
  const args = [`-Doptimize=${optimizeMode(options.optimize)}`]
  if (!buildsNative(target, options)) args.push(`-Dtarget=${zigTriple(target, options.glibc ?? DEFAULT_GLIBC)}`)
  args.push(...(target.zigArgs ?? []))
  if (options.dynamicHost) args.push('-Ddynamic-host=true')
  args.push(...(options.zigArgs ?? []))
  return args
}

/**
 * Runs `zig build` once per target and collects the results next to
 * package.json as `<name>.<target>.node` (plus `index.d.ts`, and the
 * `index.mjs` that exports its names, 1.18).
 * `quiet` leaves out the progress lines (`napi-zig build --watch` prints
 * its own).
 */
export function build(options) {
  const log = options.quiet ? () => {} : console.log
  const project = loadProject(resolve(options.cwd ?? '.'))
  const outDir = resolve(project.dir, options.outDir ?? '.')
  mkdirSync(outDir, { recursive: true })

  let targetIds = options.targets?.length ? options.targets : [hostTargetId()]
  if (options.all) {
    if (!project.targets.length) throw new Error('--all needs a "napi.targets" list in package.json')
    targetIds = project.targets
  }
  const targets = targetIds.map(findTarget)

  // Merged targets need their parts; build those first (once).
  const order = []
  for (const target of targets) {
    for (const part of target.merge ?? []) {
      if (!order.some((t) => t.id === part)) order.push(findTarget(part))
    }
    if (!order.some((t) => t.id === target.id)) order.push(target)
  }

  optimizeMode(options.optimize) // fails early on an unknown mode
  const built = []
  for (const target of order) {
    const dest = join(outDir, binaryName(project.addonName, target))
    if (target.merge) {
      const parts = target.merge.map((id) => readFileSync(join(outDir, binaryName(project.addonName, findTarget(id)))))
      log(`napi-zig: merging ${target.merge.join(' + ')} into ${target.id}`)
      writeFileSync(dest, createUniversal(parts), { mode: 0o755 })
      built.push(dest)
      continue
    }

    // Each target gets its own prefix so parallel or repeated builds never
    // pick up another target's output. `installed` maps a target to a
    // prefix zig has built it into already (`napi-zig build --watch`, whose
    // zig would reconfigure if another zig built the project): only the
    // copying below is left to do.
    const installed = options.installed?.[target.id]
    const prefix = installed ?? mkdtempSync(join(project.dir, '.zig-cache-napi-'))
    try {
      const args = ['build', '--prefix', prefix]
      if (target.ndk) {
        // Zig has no Android libc of its own: point it at the NDK's.
        const ndk = androidNdk()
        if (!ndk) throw new Error(`${target.id} needs the Android NDK: set ANDROID_NDK_HOME to its directory`)
        const libc = join(prefix, 'android-libc.txt')
        writeFileSync(libc, androidLibcFile(ndk, target))
        args.push('--libc', libc)
      }
      args.push(...zigBuildArgs(target, options))
      log(`napi-zig: building ${project.addonName} for ${target.id}`)
      if (!installed) run(zigExe(), args, { cwd: project.dir })

      const produced = `${project.addonName}.${target.ext ?? 'node'}`
      const source = join(prefix, produced)
      if (!existsSync(source)) {
        throw new Error(
          `zig build did not produce ${produced}. ` +
            `Does build.zig call addAddon with .name = "${project.addonName}" and addon.install(b)?`,
        )
      }
      copyFileSync(source, dest)
      built.push(dest)
      const dts = join(prefix, project.dts)
      // The addon's exports, which the ES module entries export by name (1.18).
      const names = existsSync(dts) ? exportedNames(readFileSync(dts, 'utf8')) : []
      // A wasm build comes with the JavaScript that loads it.
      if (target.wasm) {
        for (const [name, text] of Object.entries(wasmLoaderFiles(project, target, names))) {
          writeFileSync(join(outDir, name), text)
          built.push(join(outDir, name))
        }
      }
      // And the main package's ES module entry, next to index.js (unless
      // the build goes elsewhere: then `napi-zig artifacts` writes it).
      if (outDir === project.dir) {
        const esm = writeMainEsm(project, dts)
        if (esm && !built.includes(esm)) built.push(esm)
      }

      if (existsSync(dts)) {
        copyFileSync(dts, join(outDir, project.dts))
        // The declarations of this very build, for the wasm package: those
        // of its browser modules refer to them (`artifacts` copies them).
        // (Twice: as an ES module's for the browser modules, and as the
        // CommonJS loader's, 1.17.)
        if (target.wasm) {
          copyFileSync(dts, join(outDir, addonTypesName(project.addonName, target)))
          copyFileSync(dts, join(outDir, addonCjsTypesName(project.addonName, target)))
        }
      }
    } finally {
      if (!installed) rmSync(prefix, { recursive: true, force: true })
    }
  }
  for (const file of built) log(`napi-zig: wrote ${file}`)
  return built
}
