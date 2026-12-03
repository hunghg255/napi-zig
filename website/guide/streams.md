# Iterators & streams

For results that arrive over time, napi-zig turns a small Zig struct into
the matching JS protocol:

| Zig | JS | Steps run |
| --- | --- | --- |
| `napi.Iterator(Iter)` | `IterableIterator<Item>` (`for...of`) | on the JS thread |
| `napi.AsyncIterator(Iter)` | `AsyncIterableIterator<Item>` (`for await`) | on the thread pool |
| `napi.ReadableStream(Iter)` | `ReadableStream<Item>`, pulled from Zig | on the thread pool |
| `napi.Sink(S)` | `WritableStream<Chunk>` | on the thread pool |
| `napi.Duplex(D)` | `{ readable, writable }` (a transform, or socket-style) | on the thread pool |
| `napi.ReadableStreamReader(T)` (parameter) | a JS `ReadableStream<T>` read from Zig | in a polling `Async` task |

All of them are built on the WHATWG stream classes every host has (Node.js,
Bun, Deno, browsers); Node.js streams are one `Readable.from` /
`Writable.fromWeb` / `Duplex.fromWeb` away. Pool steps of one stream run one
at a time, so the Zig value needs no lock (except in a concurrent duplex).
Examples come from
[`examples/async`](https://github.com/hunghg255/napi-zig/blob/main/examples/async/src/lib.zig)
and `examples/basic`.

## Iterators

`Iter` is any struct with `pub fn next(self: *Iter) ?Item` (or `!?Item`, and
optionally an `Allocator` parameter); `null` ends the iteration, and an
optional `deinit` runs when the iterator is collected (a `napi.AsyncIterator`
runs it sooner: below).

```zig
const FibIterator = struct {
    a: u64 = 0,
    b: u64 = 1,
    left: u32,

    pub fn next(self: *FibIterator) ?u64 {
        if (self.left == 0) return null;
        self.left -= 1;
        const value = self.a;
        self.a = self.b;
        self.b += value;
        return value;
    }
};

/// A lazy JS iterable backed by a Zig iterator.
pub fn fibonacci(count: u32) napi.Iterator(FibIterator) {
    return .{ .state = .{ .left = count } };
}
```

```js
[...addon.fibonacci(10)] // [0, 1, 1, 2, 3, 5, 8, 13, 21, 34]
for (const n of addon.fibonacci(1e6)) if (n > 100) break // lazy, one at a time
```

A class whose instances *are* iterators is a
[generator class](/guide/classes#generator-classes).

## Async iterators

`napi.AsyncIterator(Iter)` takes the same `Iter`, but each `next` runs on the
thread pool, so the JS thread never waits for it:

```zig
const Chunks = struct {
    text: []u8,
    offset: usize = 0,
    size: usize,

    pub fn next(self: *Chunks, alloc: std.mem.Allocator) !?[]const u8 {
        if (self.offset >= self.text.len) return null;
        const end = @min(self.offset + self.size, self.text.len);
        const chunk = self.text[self.offset..end];
        self.offset = end;
        if (std.mem.indexOfScalar(u8, chunk, '!') != null) return error.BadChunk;
        return try std.ascii.allocUpperString(alloc, chunk);
    }

    pub fn deinit(self: *Chunks) void {
        napi.allocator.free(self.text);
    }
};

/// Yields `text` upper-cased in pieces of `size` bytes; a piece containing
/// `!` fails. Feed it to `stream.Readable.from` for a stream.
pub fn upperChunks(text: []const u8, size: u32) !napi.AsyncIterator(Chunks) {
    if (size == 0) return error.EmptyChunk;
    const copy = try napi.allocator.dupe(u8, text);
    return .{ .state = .{ .text = copy, .size = size } };
}
```

```js
for await (const chunk of addon.upperChunks('hello world', 4)) console.log(chunk)
// 'HELL', 'O WO', 'RLD'
await Readable.from(addon.upperChunks('hello world', 4)).toArray() // a Node.js stream
```

The iterator outlives the call, so it copies `text` with `napi.allocator`
and frees it in `deinit` (which runs on the JS thread). An error from `next`
rejects that `next()` and ends the iteration; `return()` (leaving a
`for await` early) ends it too.

`deinit` runs as soon as the iteration is over - the end, an error,
`return()` - and no step is in flight (with one in flight, when it
finishes). An iterator dropped before its end runs it once it is collected.
(From 1.15; before, `deinit` always waited for the collection, which a
conservative collector such as Bun's can put off for good: a producer
thread blocked on a full channel then never learnt that its reader had
gone.)

### How fast items come <Badge type="tip" text="1.18" />

Each step is a round trip to the thread pool, which costs about 30 us
when the threads have to wake up for it. From 1.18 the pool thread that
ran a step waits a little (up to 50 us, spinning) for the next one, so
a `for await` that asks for the next item at once hands it straight to
that thread, and the result is back before the JS thread goes to sleep:
about 260k items per second under Node.js on a 4-core machine instead of
about 33k (Bun: about 2.5x). The wait is bounded - at most three pool
threads wait at a time (two before 1.21, and two under Bun from 1.22), a thread goes back to the pool after 128 steps,
and after a wait in vain the next steps do not wait - so a slow consumer
costs no extra CPU and other work on the pool still gets its turn.
Nothing changes in what you write; for tiny items, yielding a batch per
step is still cheaper.
From 1.20 the items do not keep the event loop from its other work:
after about 75 us of results without a turn (100 us before 1.21 and under Bun), the next ones wait for one
(see *How fast chunks move* below).

### Read-ahead

By default each `next()` runs exactly one step. With `read_ahead = n` the
producer keeps running while the consumer is busy, until `n` items are
waiting, then pauses without holding a thread:

```zig
pub fn countTo(limit: u32, read_ahead: u32) napi.AsyncIterator(Counting) {
    return .{ .state = .{ .limit = limit }, .read_ahead = read_ahead };
}
```

### Waiting for data without a thread

A `next` that has to wait (for a message, a timer, a socket) would hold a
pool thread. Like an [`Async` work function](/guide/async#waiting-without-a-thread-napi-poll-and-napi-waker),
it can take a `napi.Waker` and return `napi.Poll(?Item)`:

```zig
pub fn next(self: *FeedReader, alloc: std.mem.Allocator, waker: napi.Waker) !napi.Poll(?[]const u8) {
    const shared = self.shared;
    shared.mutex.lockUncancelable(io);
    defer shared.mutex.unlock(io);
    shared.waker = waker; // whoever pushes calls waker.wake()
    if (shared.head == shared.messages.items.len) {
        if (shared.ended) return .{ .ready = null };
        return .pending; // gives the pool thread back
    }
    // ... take the next message
}
```

`return()` ends a parked step; an iterator nobody waits for any more is
collected even with a read-ahead step parked. The waker is valid until the
iterator's `deinit` returns. See `Feed` in `examples/async`.

### `throw()`

`it.throw(err)` ends the iteration and rejects with `err` itself, unless
`Iter` has a `throw` hook, which runs as a step and answers with an item, the
end (`null`), an error, or `napi.Outcome(?Item)` with `.threw`:

```zig
const Retrying = struct {
    next_value: u32 = 0,
    limit: u32,
    retries: u32 = 0,

    pub fn next(self: *Retrying) ?u32 {
        if (self.next_value == self.limit) return null;
        defer self.next_value += 1;
        return self.next_value;
    }

    /// `throw(error)`: starts again from 0 the first two times; then the
    /// error ends the iteration (the promise rejects with it).
    pub fn throw(self: *Retrying, thrown: napi.Captured) napi.Outcome(?u32) {
        if (self.retries == 2) return .{ .threw = thrown };
        thrown.deinit();
        self.retries += 1;
        self.next_value = 1;
        return .{ .returned = 0 };
    }
};
```

## `ReadableStream` from Zig

`napi.ReadableStream(Iter)` takes an async iterator's `Iter` and returns a
real `ReadableStream<Item>` that *pulls* it: a step runs whenever the
stream's queue is below `high_water_mark` (default 1; 0 = only while a
`read()` waits), so a slow reader holds the producer back without holding a
thread.

```zig
/// Counts to `limit` as a `ReadableStream<number>`, pulled by the stream:
/// it produces only while fewer than `high_water_mark` values are queued.
pub fn countStream(limit: u32, high_water_mark: ?u32) napi.ReadableStream(Counting) {
    return .{ .state = .{ .limit = limit }, .high_water_mark = high_water_mark orelse 1 };
}
```

```js
await addon.countStream(5, 2).pipeTo(destination)
for await (const n of addon.countStream(5)) console.log(n) // 0 1 2 3 4
```

`null` closes the stream, a Zig error errors it, and `cancel(reason)` ends
the iteration like `return()`; either way `deinit` runs then, as for an
async iterator (from 1.15). The stream is built with
`new ReadableStream({ pull, cancel })`, so it works on Node.js 20 too; set
`.class` to construct another `ReadableStream` class (a polyfill or a
subclass). Yield `napi.Bytes` for a byte stream (`ReadableStream<Uint8Array>`).

## Writable streams: `napi.Sink`

`S.write(self, chunk) !void` runs on the pool, one chunk at a time, after
the chunk was converted (copied) on the JS thread. Optional hooks: `close`
(end of data), `abort` (the stream was torn down) and `deinit`.

```zig
/// Blocking I/O from pool threads: the process-wide `Io` instance.
const io = std.Io.Threaded.global_single_threaded.io();

const FileSink = struct {
    file: std.Io.File,

    /// On the thread pool, one chunk at a time.
    pub fn write(self: *FileSink, chunk: napi.Bytes) !void {
        try self.file.writeStreamingAll(io, chunk.data);
    }

    pub fn deinit(self: *FileSink) void {
        self.file.close(io);
    }
};

/// A `WritableStream<Uint8Array>` into a new file at `path`.
pub fn fileSink(path: []const u8) !napi.Sink(FileSink) {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    return .{ .state = .{ .file = file }, .high_water_mark = 4 };
}
```

```ts
/** A `WritableStream<Uint8Array>` into a new file at `path`. */
export declare function fileSink(path: string): WritableStream<Uint8Array>
```

```js
await source.pipeTo(addon.fileSink('out.bin'))               // a WritableStream
const writable = Writable.fromWeb(addon.fileSink('out.bin')) // a Node.js stream.Writable
```

`high_water_mark` bounds the queue: backpressure reaches JS through
`writer.ready` and `write()`'s promise. An error from `write` errors the
stream. A `write` (and `close`) can also take a `napi.Waker` and return
`napi.Poll(void)` to wait for room - or for a flush - without a thread (see
`Outbox` in `examples/async`).

## Transforms and sockets: `napi.Duplex`

`napi.Duplex(D)` adds `next(self) !?Out` to a sink and returns
`{ readable, writable }`, the shape `pipeThrough` expects. In the default
(transform) mode every step runs one at a time; `next` returning `null`
means "nothing until the next write", and after `close` it ends the
readable side:

```zig
/// A transform: bytes in, lines out.
const LineSplitter = struct {
    pending: std.ArrayList(u8) = .empty,
    start: usize = 0,
    input_ended: bool = false,

    pub fn write(self: *LineSplitter, chunk: napi.Bytes) !void {
        // Drop what has been consumed before growing the buffer.
        self.pending.replaceRangeAssumeCapacity(0, self.start, &.{});
        self.start = 0;
        try self.pending.appendSlice(napi.allocator, chunk.data);
    }

    /// The next complete line; null until more input (or, at the end,
    /// the last unterminated line, then null for good).
    pub fn next(self: *LineSplitter, alloc: std.mem.Allocator) !?[]const u8 {
        const rest = self.pending.items[self.start..];
        if (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
            self.start += end + 1;
            return try alloc.dupe(u8, rest[0..end]);
        }
        if (self.input_ended and rest.len > 0) {
            self.start = self.pending.items.len;
            return try alloc.dupe(u8, rest);
        }
        return null;
    }

    pub fn close(self: *LineSplitter) void {
        self.input_ended = true;
    }

    pub fn deinit(self: *LineSplitter) void {
        self.pending.deinit(napi.allocator);
    }
};

/// `{ readable, writable }`: write bytes, read lines.
pub fn lineSplitter(readable_high_water_mark: ?u32) napi.Duplex(LineSplitter) {
    return .{ .state = .{}, .readable_high_water_mark = readable_high_water_mark orelse 1 };
}
```

```js
const lines = byteStream.pipeThrough(addon.lineSplitter())
for await (const line of lines) console.log(line)
```

### Concurrent (socket-style) duplex

Declare `pub const napi_duplex = .concurrent;` in `D` and the two sides are
independent, like the two directions of a socket: a read step and a write
step run *at the same time* on two pool threads (so `D` must synchronize
what they share), `next` may wait for data and `null` ends the readable
side, `close` is a half-close, and `abort` runs on the JS thread at teardown
to wake whatever is blocked:

```zig
const Connection = struct {
    pub const napi_duplex = .concurrent;
    // ...
    pub fn write(self: *Connection, msg: []const u8) !void { ... }      // may block (e.g. when full)
    pub fn next(self: *Connection, alloc: Allocator) !?[]const u8 { ... } // may block for data; null = end
    pub fn close(self: *Connection) void { ... }                        // half-close of the writing side
    pub fn abort(self: *Connection) void { ... }                        // JS thread: wake blocked next/write
};
```

Blocking steps hold a pool thread each; return `napi.Poll` from `next` /
`write` with a `napi.Waker` to wait without one. `pipe()` (blocking) and
`channel()` (polling) in `examples/async` are complete implementations.

### How fast chunks move <Badge type="tip" text="1.19" />

Each step of a sink or duplex - a write, a read, a close - runs on the
thread pool, and used to cost a full round trip there: about 30 us when
the threads have to wake up for it, however little the step did. From
1.19 the streams run their steps like async iterators do (see *How fast
items come* above): the pool thread that ran a step waits a little for
the next one, so a loop of `await writer.write()`, `pipeThrough` or
`pipeline` through a duplex, or a `for await` over its readable side
hands each step straight to that thread. A transform, which takes up to
three steps per chunk, gains the most. Under Node.js on a 4-core machine,
a write loop went from about 18k to 185k chunks per second and a transform
through `pipeThrough` from about 7k to 66k (Bun: about 9x and 10x). The same bounds
apply (at most three waiting pool threads or two under Bun, back-off after a wait in vain,
never after an error, a `.pending` step or the end), and nothing changes
in what you write.

Fast steps do not take the event loop over: from 1.20, once results have
come for about 75 us without a turn of the event loop, the next ones wait
for one, so timers, `setImmediate` and other I/O callbacks run in between.
A single write loop or transform keeps its speed. In 1.20 several fast
streams at once gave up some of theirs (up to about a quarter under
Node.js) for those turns; from 1.21 the pool threads keep their lanes
through the turn and a third one may wait: under Node.js several streams
at once run about as fast as in 1.19 or faster, with more turns than in
1.20 (bench/README.md), at the price of one more pool thread taken while
three or more streams are busy.
Under Bun, whose pool runs the file system calls too and whose event loop
turns more often, that cost four transforms a quarter of an `fs.stat`
loop's calls next to them, so from 1.22 the lanes keep 1.20's settings
there (two waiting threads, 100 us, no sleeping through the turn): about
1.20's items and turns.

## Reading a JS `ReadableStream` from Zig

A parameter of type `napi.ReadableStreamReader(T)` locks a JS stream and
reads it chunk by chunk from a polling `Async` task - no thread waits while
JS produces data:

```zig
const ByteStream = napi.ReadableStreamReader(napi.Bytes);

const ByteCount = struct { total: u32 = 0, chunks: u32 = 0 };

fn countWork(alloc: std.mem.Allocator, waker: napi.Waker, reader: ByteStream, count: *ByteCount) !napi.Poll(napi.Outcome(ByteCount)) {
    while (true) switch (reader.next(alloc, waker)) {
        .pending => return .pending,
        .ready => |step| switch (try step) {
            .returned => |chunk| {
                const c = chunk orelse return .{ .ready = .{ .returned = count.* } };
                count.total += @intCast(c.data.len);
                count.chunks += 1;
            },
            // The promise rejects with the stream's own error.
            .threw => |thrown| return .{ .ready = .{ .threw = thrown } },
        },
    };
}

/// Reads a byte stream to the end: `{ total, chunks }`.
pub fn countBytes(alloc: std.mem.Allocator, stream: ByteStream) !napi.Async(napi.Outcome(ByteCount)) {
    const count = try alloc.create(ByteCount);
    count.* = .{};
    return .spawn(countWork, .{ stream, count });
}
```

```js
await addon.countBytes(new Blob(['hello', 'world']).stream()) // { total: 10, chunks: 2 }
```

Chunks are converted as `T` on the JS thread (a chunk of the wrong type
rejects with a `TypeError`); the task owns the reader and releases it when
it ends. `reader.cancel(reason)` (any thread) and `cancelNow(env, reason)`
(JS thread) end the reader at once, and `share()` gives another handle to
cancel from elsewhere - see `readFirst` and `StreamCounter` in
`examples/async`.

## Keep in mind

- A step that blocks holds a pool thread until it returns; never let more
  blocking steps wait at once than the pool has threads (libuv: 4 by
  default) - or use `napi.Poll`.
- A waiting step keeps its stream - and the process - alive, like a pending
  socket read. `close`, `cancel`, `abort` or `return()` streams you
  abandon.
- Single-threaded WebAssembly has no thread pool, so none of the
  pool-based types are available there; the threaded target has them all.
