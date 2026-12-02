// With Node.js's module resolution ("node16", "nodenext"), '@acme/hello-zig'
// is index.mjs for an import: the addon's exports by name, and the addon as
// the default export (1.18; index.js's module.exports before). With node10,
// which reads no "exports", index.js's declarations: the same names.
import addon, { sum, Counter, type Counter as CounterType } from '@acme/hello-zig'
// @ts-expect-error index.js has no load(): that is the browser entry's
import { load } from '@acme/hello-zig'

export const total: number = addon.sum(1, 2) + new addon.Counter(null).inc()
export const named: number = sum(1, 2) + new Counter(1).inc()
export const counter: CounterType = new addon.Counter(2)
export const unused = load
