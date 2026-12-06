//! A thread-safe allocator for threaded WebAssembly.
//!
//! The standard library's wasm allocator is single-threaded only, and the
//! threaded wasm build links no libc, so napi-zig brings a small allocator
//! of its own: power-of-two size classes with intrusive free lists, backed
//! by `memory.grow`, behind one spin lock (critical sections are a handful
//! of instructions; threads here are coarse-grained workers).
//!
//! Small blocks (up to half a page) are carved out of 64 KiB pages; larger
//! ones take a power-of-two number of pages. Freed blocks go back to the
//! free list of their class and are reused; memory is never returned to the
//! engine, which WebAssembly cannot do anyway.
//!
//! Free large blocks also serve the other classes, so that what a workload
//! frees at one size is not lost to the next at another: a block missing
//! from its class is cut out of the smallest larger free block (the rest
//! going back to the lists, one block per class in between), and when the
//! memory cannot grow any more, adjacent free blocks are put back together
//! (and cut again into the largest power-of-two blocks each run holds)
//! before the allocation fails. Neither costs anything while a block of
//! the right class is free, which is the common case.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const page_size = 64 * 1024;
const min_shift = 4; // 16 bytes: room for the free-list link, and max scalar alignment
const page_shift = 16;
const small_classes = page_shift - min_shift; // 16 B .. 32 KiB
const large_classes = 16; // 1 page .. 2 GiB

var locked = std.atomic.Value(bool).init(false);
var small_free: [small_classes]usize = @splat(0);
var large_free: [large_classes]usize = @splat(0);
/// The unused tail of the page currently being carved for each small class.
var small_next: [small_classes]usize = @splat(0);
var small_end: [small_classes]usize = @splat(0);

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
};

fn lock() void {
    while (locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn unlock() void {
    locked.store(false, .release);
}

/// The size of the slot that holds `len` bytes at `alignment`: a power of
/// two, so the slot is naturally aligned to anything up to its own size.
fn slotShift(len: usize, alignment: Alignment) ?u6 {
    const needed = @max(len, alignment.toByteUnits(), 1 << min_shift);
    const size = std.math.ceilPowerOfTwo(usize, needed) catch return null;
    return @intCast(std.math.log2(size));
}

fn growPages(count: usize) usize {
    const index = @wasmMemoryGrow(0, count);
    if (index == -1) return 0;
    return @as(usize, @intCast(index)) * page_size;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const shift = slotShift(len, alignment) orelse return null;
    lock();
    defer unlock();

    if (shift < page_shift) {
        const class = shift - min_shift;
        if (small_free[class] != 0) {
            const address = small_free[class];
            small_free[class] = @as(*usize, @ptrFromInt(address)).*;
            return @ptrFromInt(address);
        }
        if (small_next[class] == small_end[class]) {
            const page = takePages(0);
            if (page == 0) return null;
            small_next[class] = page;
            small_end[class] = page + page_size;
        }
        const address = small_next[class];
        small_next[class] += @as(usize, 1) << @intCast(shift);
        return @ptrFromInt(address);
    }

    const class = shift - page_shift;
    if (class >= large_classes) return null;
    const address = takePages(class);
    return if (address == 0) null else @ptrFromInt(address);
}

/// A block of 2^class pages: a free one, cut out of a larger free one, new
/// memory, or (the memory at its maximum) one that adjacent free blocks
/// make. 0 if there is none. Called with the lock held.
fn takePages(class: usize) usize {
    var address = takeFree(class);
    if (address != 0) return address;
    address = growPages(@as(usize, 1) << @intCast(class));
    if (address != 0) return address;
    coalesce();
    return takeFree(class);
}

fn push(class: usize, address: usize) void {
    @as(*usize, @ptrFromInt(address)).* = large_free[class];
    large_free[class] = address;
}

fn pop(class: usize) usize {
    const address = large_free[class];
    if (address != 0) large_free[class] = @as(*usize, @ptrFromInt(address)).*;
    return address;
}

/// A free block of 2^class pages, cut out of the smallest larger one if
/// its own list is empty: the block keeps the first 2^class pages, and the
/// rest goes back as one block of each class from `class` up.
fn takeFree(class: usize) usize {
    const own = pop(class);
    if (own != 0) return own;
    for (class + 1..large_classes) |from| {
        const address = pop(from);
        if (address == 0) continue;
        for (class..from) |c| push(c, address + (@as(usize, page_size) << @intCast(c)));
        return address;
    }
    return 0;
}

/// Puts adjacent free large blocks back together: every free block, in
/// address order, joined to its neighbours, and each run cut again into
/// the largest power-of-two blocks it holds.
fn coalesce() void {
    // One list of every free block, its length in its second word.
    var list: usize = 0;
    for (&large_free, 0..) |*head, class| {
        var address = head.*;
        while (address != 0) {
            const words: *[2]usize = @ptrFromInt(address);
            const next = words[0];
            words.* = .{ list, @as(usize, page_size) << @intCast(class) };
            list = address;
            address = next;
        }
        head.* = 0;
    }
    var address = sortByAddress(list);
    while (address != 0) {
        const start = address;
        var end = address;
        while (address != 0 and address == end) {
            const words: *[2]usize = @ptrFromInt(address);
            end += words[1];
            address = words[0];
        }
        var at = start;
        while (at < end) {
            const class = @min(std.math.log2_int(usize, (end - at) / page_size), large_classes - 1);
            push(class, at);
            at += @as(usize, page_size) << @intCast(class);
        }
    }
}

/// Merge sort of a list linked through each block's first word.
fn sortByAddress(list: usize) usize {
    var head = list;
    var width: usize = 1;
    while (true) : (width *= 2) {
        var merges: usize = 0;
        var tail: usize = 0;
        var p = head;
        head = 0;
        while (p != 0) {
            merges += 1;
            var q = p;
            var p_len: usize = 0;
            while (p_len < width and q != 0) : (p_len += 1) q = nextOf(q);
            var q_len: usize = width;
            while (p_len > 0 or (q_len > 0 and q != 0)) {
                var take: usize = undefined;
                if (p_len == 0) {
                    take = q;
                    q = nextOf(q);
                    q_len -= 1;
                } else if (q_len == 0 or q == 0 or p < q) {
                    take = p;
                    p = nextOf(p);
                    p_len -= 1;
                } else {
                    take = q;
                    q = nextOf(q);
                    q_len -= 1;
                }
                if (tail == 0) head = take else @as(*usize, @ptrFromInt(tail)).* = take;
                tail = take;
            }
            p = q;
        }
        if (tail != 0) @as(*usize, @ptrFromInt(tail)).* = 0;
        if (merges <= 1) return head;
    }
}

fn nextOf(address: usize) usize {
    return @as(*const usize, @ptrFromInt(address)).*;
}

/// A block can change length in place as long as it stays in its slot.
fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    const old = slotShift(memory.len, alignment) orelse return false;
    const new = slotShift(new_len, alignment) orelse return false;
    return old == new;
}

fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(context, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const shift = slotShift(memory.len, alignment) orelse return;
    const address = @intFromPtr(memory.ptr);
    lock();
    defer unlock();
    const list = if (shift < page_shift) &small_free[shift - min_shift] else &large_free[shift - page_shift];
    @as(*usize, @ptrFromInt(address)).* = list.*;
    list.* = address;
}
