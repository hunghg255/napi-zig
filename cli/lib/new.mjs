import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { randomInt } from 'node:crypto'
import { dirname, isAbsolute, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const templateDir = join(dirname(fileURLToPath(import.meta.url)), '..', 'template')

const { version } = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'))

/** The napi-zig Zig package matching this CLI release. */
export const NAPI_ZIG_URL = `git+https://github.com/hunghg255/napi-zig#v${version}`

const DEFAULT_TARGETS = [
  'linux-x64-gnu',
  'linux-arm64-gnu',
  'linux-x64-musl',
  'linux-arm64-musl',
  'darwin-x64',
  'darwin-arm64',
  'win32-x64',
  'win32-arm64',
]

/** A valid Zig identifier derived from the package name. */
export function zigName(name) {
  const ident = name.replace(/^@[^/]+\//, '').replace(/[^A-Za-z0-9_]/g, '_')
  return /^[0-9]/.test(ident) ? `_${ident}` : ident
}

/**
 * CRC-32 (IEEE, as zlib and Zig compute it) of a string's UTF-8 bytes.
 * (`zlib.crc32` needs Node.js 20.15 / 22.2; the CLI runs on 18.17.)
 */
export function crc32(text) {
  let crc = 0xffffffff
  for (const byte of Buffer.from(text, 'utf8')) {
    crc ^= byte
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1))
  }
  return (crc ^ 0xffffffff) >>> 0
}

/**
 * build.zig.zon fingerprints pair a random id (low 32 bits) with the CRC-32
 * of the package name (high 32 bits).
 */
export function fingerprint(name) {
  const id = BigInt(randomInt(1, 0xffffffff))
  return '0x' + ((BigInt(crc32(name)) << 32n) | id).toString(16)
}

function walk(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? walk(join(dir, entry.name)) : [join(dir, entry.name)],
  )
}

/** Scaffolds a new addon project in `<cwd>/<name>`. */
export function newProject(options) {
  const name = options.name
  if (!name) throw new Error('usage: napi-zig new <name> [--napi-path <dir> | --napi-url <url>]')
  if (!/^(@[a-z0-9-~][a-z0-9-._~]*\/)?[a-z0-9-~][a-z0-9-._~]*$/.test(name)) {
    throw new Error(`'${name}' is not a valid npm package name`)
  }
  const addonName = name.replace(/^@[^/]+\//, '')
  const dir = resolve(options.cwd ?? '.', addonName)
  if (existsSync(dir) && readdirSync(dir).length > 0) throw new Error(`${dir} already exists and is not empty`)

  const napiUrl = options.napiUrl ?? NAPI_ZIG_URL
  let dependency = `        // Added by: zig fetch --save=napi ${napiUrl}`
  if (options.napiPath) {
    const target = resolve(options.cwd ?? '.', options.napiPath)
    const relPath = relative(dir, target)
    // build.zig.zon only accepts paths relative to the project. On Windows
    // there is none between two drives.
    if (isAbsolute(relPath)) {
      throw new Error(`--napi-path ${target} must be on the same drive as the project (${dir}); use --napi-url instead`)
    }
    const rel = relPath.split('\\').join('/')
    dependency = `        .napi = .{ .path = "${rel}" },`
  }

  const zig = zigName(name)
  const values = {
    PACKAGE_NAME: name,
    ADDON_NAME: addonName,
    ZIG_NAME: zig,
    FINGERPRINT: fingerprint(zig),
    NAPI_DEPENDENCY: dependency,
    TARGETS: JSON.stringify(DEFAULT_TARGETS),
  }

  for (const file of walk(templateDir)) {
    // Dotfiles are stored without the dot so npm does not drop them.
    const rel = relative(templateDir, file).replace(/\.tmpl$/, '').replace(/(^|[\\/])_dot_/, '$1.')
    const dest = join(dir, rel)
    mkdirSync(dirname(dest), { recursive: true })
    const text = readFileSync(file, 'utf8').replace(/\{\{([A-Z_]+)\}\}/g, (match, key) => values[key] ?? match)
    writeFileSync(dest, text)
  }

  console.log(`napi-zig: created ${dir}`)
  const steps = [`cd ${addonName}`]
  // The dependency hash is only known to zig, so it writes that entry.
  if (!options.napiPath) steps.push(`zig fetch --save=napi ${napiUrl}`)
  steps.push('npm install', 'npm run build', 'npm test')
  console.log(`\nNext steps:\n  ${steps.join('\n  ')}`)
  console.log('\nThen "npm run dev" rebuilds and reruns the tests on every change.')
  return dir
}
