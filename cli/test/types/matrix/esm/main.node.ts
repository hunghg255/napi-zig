// With Node.js's module resolution ("node16", "nodenext"), '@acme/hello-zig'
// is index.js: the addon, as its module.exports.
import addon from '@acme/hello-zig'
// @ts-expect-error index.js has no load(): that is the browser entry's
import { load } from '@acme/hello-zig'

export const total: number = addon.sum(1, 2) + new addon.Counter(null).inc()
export const unused = load
