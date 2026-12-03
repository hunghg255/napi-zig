// A minimal WASI (preview 1) for browsers, used by the browser loaders that
// `napi-zig build` writes for WebAssembly targets.
//
// napi-zig modules import nothing from WASI unless the addon itself does
// I/O through the standard library (printing, randomness, clocks); this
// gives such an addon a console for stdout/stderr, the clocks, random
// bytes, empty argv/environ, and ENOSYS for everything else - enough for
// `std.debug.print`, `std.crypto.random` and timers, not for files. Pass a
// full implementation (e.g. `new WASI(...)` from @tybys/wasm-util) as the
// loader's `wasi` option for more.
//
// `createBrowserWasi` is embedded verbatim (through Function.prototype
// .toString) in the generated loaders, so it must stay self-contained.

/**
 * `{ wasiImport, initialize(instance) }`, the shape emnapi expects.
 * `options.memory`: the module's memory, if it imports it (threads);
 * otherwise `initialize` picks up the exported one. `options.child`: a
 * wasm thread's instance, which must not run the module's initializer.
 */
export function createBrowserWasi(options = {}) {
  let memory = options.memory ?? null
  const SUCCESS = 0
  const EBADF = 8
  const ENOSYS = 52
  const view = () => new DataView(memory.buffer)
  const pending = { 1: '', 2: '' }
  const decoders = { 1: new TextDecoder(), 2: new TextDecoder() }
  const flush = (fd, all) => {
    const text = pending[fd]
    const cut = all ? text.length : text.lastIndexOf('\n') + 1
    if (cut === 0) return
    for (const line of text.slice(0, cut).replace(/\n$/, '').split('\n')) (fd === 1 ? console.log : console.error)(line)
    pending[fd] = text.slice(cut)
  }
  const nanoseconds = (id) =>
    id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round((performance.timeOrigin + performance.now()) * 1e6))
  const sizes = (count, size) => {
    const v = view()
    v.setUint32(count, 0, true)
    v.setUint32(size, 0, true)
    return SUCCESS
  }
  const wasiImport = {
    args_sizes_get: sizes,
    args_get: () => SUCCESS,
    environ_sizes_get: sizes,
    environ_get: () => SUCCESS,
    clock_res_get(id, out) {
      view().setBigUint64(out, 1000n, true)
      return SUCCESS
    },
    clock_time_get(id, precision, out) {
      view().setBigUint64(out, nanoseconds(id), true)
      return SUCCESS
    },
    random_get(buffer, length) {
      // (getRandomValues takes at most 64 KiB, and no shared memory.)
      for (let done = 0; done < length; done += 65536) {
        const chunk = new Uint8Array(Math.min(65536, length - done))
        crypto.getRandomValues(chunk)
        new Uint8Array(memory.buffer, buffer + done, chunk.length).set(chunk)
      }
      return SUCCESS
    },
    fd_write(fd, iovs, count, written) {
      if (fd !== 1 && fd !== 2) return EBADF
      const v = view()
      let total = 0
      for (let i = 0; i < count; i++) {
        const pointer = v.getUint32(iovs + i * 8, true)
        const length = v.getUint32(iovs + i * 8 + 4, true)
        // (A copy: TextDecoder does not read shared memory.)
        pending[fd] += decoders[fd].decode(new Uint8Array(memory.buffer, pointer, length).slice(), { stream: true })
        total += length
      }
      flush(fd, false)
      v.setUint32(written, total, true)
      return SUCCESS
    },
    fd_close: (fd) => (fd <= 2 ? SUCCESS : EBADF),
    fd_fdstat_get: (fd) => (fd <= 2 ? ENOSYS : EBADF),
    // No preopened directories. wasi-libc scans preopens at startup and
    // stops at EBADF; any other answer makes it exit with code 71.
    fd_prestat_get: () => EBADF,
    fd_prestat_dir_name: () => EBADF,
    sched_yield: () => SUCCESS,
    proc_exit(code) {
      flush(1, true)
      flush(2, true)
      throw new Error(`the WebAssembly module exited with code ${code}`)
    },
  }
  return {
    // Anything else a module may import answers ENOSYS.
    wasiImport: new Proxy(wasiImport, {
      get: (target, name) => (name in target ? target[name] : () => ENOSYS),
    }),
    initialize(instance) {
      memory = memory ?? instance.exports.memory
      if (!options.child && typeof instance.exports._initialize === 'function') instance.exports._initialize()
    },
  }
}
