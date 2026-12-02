# Bun: segfault in `SharedArrayBufferContents::tryGrow` when a shared `WebAssembly.Memory` grows while a worker that instantiated a module on it is torn down

Standalone reproduction (plain JS, a 27-byte hand-written wasm module, no
dependencies, no native addon), written as an upstream Bun report. napi-zig works around it since 1.16 by reusing wasm thread workers under Bun (`reuseWorker`).

## Run

```sh
bun repro.mjs                                 # 50 rounds, 5000 instances per worker
ROUNDS=100 INSTANCES=20000 bun repro.mjs      # what the rates below used
node repro.mjs                                # Node.js: always "ok ..."
```

`run-many.sh` runs it repeatedly and counts crashes:

```sh
./run-many.sh 20 bun                  # 20 runs, prints runs=/crashes=
BUN_OPTIONS=--smol ./run-many.sh 20 bun
```

What one round does (`repro.mjs`):

1. the main thread creates a fresh `WebAssembly.Memory({ initial: 1, maximum: 1024, shared: true })`;
2. a `node:worker_threads` worker receives the memory and a compiled
   `WebAssembly.Module` (`(module (import "env" "memory" (memory 1 1024 shared)))`)
   through `workerData`, instantiates it INSTANCES times (keeping the
   instances alive), and posts "ready";
3. the main thread calls `worker.terminate()` and then, for WINDOW ms,
   calls `memory.grow(1)` every SPACING ms - i.e. it grows the memory while
   the worker's VM is being torn down.

## Observed

```
panic(main thread): Segmentation fault at address 0x10
oh no: Bun has crashed. This indicates a bug in Bun, not your code.
```

Rates on Linux x64 (glibc 2.39, 4 vCPU), `ROUNDS=100 INSTANCES=20000`:

| Bun | `BUN_OPTIONS` | crashes |
| --- | --- | --- |
| 1.4.5 (a7733435c) | `--smol` | 1 / 20 runs |
| 1.4.5 (a7733435c) | (none) | 0 / 20 runs |
| 1.4.4 (38afee6) | `--smol` | 0 / 20 runs |
| 1.4.4 (38afee6) | (none) | 4 / 20 runs, then 1 / 8 |
| Node.js 22.23.5 | - | 0 / 5 runs |

The rate depends on timing and machine load (it is a race); several runs
may be needed. Crash report URLs from this script (not opened):

```
1.4.5: https://bun.report/1.4.5/la1a773343gwBggggCsnh90F27m1gG+9ywiGgqh6iG__msx30Bkgm93B6hk93Bmqx86Bo0nh3Bov0g3Bm1kp2Bqzsg3Bik4uuCq1g5pD848zkDs8qg3B0qq1pD4rg1pDA2AgB
1.4.4: https://bun.report/1.4.4/la138afee6gwBggggCs3tu2F27/whG+1qsjGgi51jG__m86h1Bk7yw5B68ww5Bmvo/8Bojw93Bo+883Bm3yg3Bqi183Bi53q1Cqi2q1C8zvigCsrz83B0tu83B4nt83BA2AgB
```

## Where it crashes

Symbolized with the `bun-linux-x64-profile` build of 1.4.5 (same build id,
b5188e4f53b53f3a346614bd78ba53f2ff234402, so the release binary's addresses
map 1:1), decoding the addresses in the bun.report trace:

```
0x5a74276  JSC::SharedArrayBufferContents::tryGrow(...)      ArrayBuffer.cpp (JSWebAssemblyInstance.h:248 inlined)
0x6054dbb  JSC::Wasm::Memory::grow(JSC::VM&, JSC::PageCount)  WasmMemory.cpp:326
0x61425df  JSC::JSWebAssemblyMemory::grow(...)                 (from JS memory.grow)
           -- or, from wasm code: --
0x60f0d92  operationGrowMemory / 0x601f604 ipint_extern_memory_grow / ipint_op_memory_grow
```

Under gdb (release binary, symbols from the profile build) the faulting
instruction is

```
0x5a7425d: mov    0x28(%r13),%rsi     ; instance->m_memories (span)
0x5a7426a: mov    0x8(%rsi),%rsi      ; memories[0]: JSWebAssemblyMemory*  (non-null)
0x5a74273: mov    0x10(%rsi),%rsi     ; JSWebAssemblyMemory::m_memory (Wasm::Memory*) -> NULL
0x5a74277: cmp    %rcx,0x10(%rsi)     ; <- SIGSEGV, address 0x10   (rsi = 0)
```

`tryGrow` walks the memory handle's `ThreadSafeWeakHashSet<Wasm::InstanceAnchor>`
and, under each anchor's lock, takes the anchor's `JSWebAssemblyInstance*`
and calls its `updateCachedMemoryBaseSizePair` when
`instance->memory(0)->memory()->handle()` is this memory. The anchor's
instance pointer is only cleared in `JSWebAssemblyInstance::destroy`, but
`JSWebAssemblyMemory::destroy` nulls `m_memory` (`movq $0, 0x10(%rdi)`).
When the worker's heap is torn down, the instance's `JSWebAssemblyMemory`
can be destroyed before the instance itself; in that window a grow on any
other thread dereferences the dead memory wrapper's null `m_memory`.

So any program that terminates a worker holding an instance over a shared
memory while another thread (main or worker) grows that memory - e.g.
emnapi's wasi-threads, which terminates a thread's worker when the thread
exits, together with an allocator that calls `memory.grow` - can crash.
A worker that is never terminated (emnapi's `reuseWorker`) avoids it.

## Not the cause

- Terminating workers that only touch the memory's buffer (no instance),
  then growing: no crash in 6000 rounds.
- A live worker whose GC keeps collecting dead instances over clones of the
  memory while the main thread grows it (`repro-gc.mjs`): no crash seen, so
  the window seems specific to a worker VM's teardown.
