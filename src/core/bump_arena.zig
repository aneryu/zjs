//! A single-threaded bump arena.
//!
//! `std.heap.ArenaAllocator` is thread-safe: every allocation is an atomic
//! read-modify-write plus a compare-exchange on the chunk's end index. A
//! compilation's arena belongs to one thread and allocates many small
//! records, so that synchronization is pure overhead. This arena bumps a
//! pointer, frees or resizes only its most recent allocation in place, and
//! keeps its first chunk across `reset` so a reused arena allocates nothing
//! from its child until it outgrows it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const BumpArena = struct {
    child: Allocator,
    /// Most recent chunk; chunks link backwards through `Chunk.previous`.
    chunk: ?*Chunk = null,
    cursor: usize = 0,
    limit: usize = 0,

    const Chunk = struct {
        previous: ?*Chunk,
        /// Total allocation size, header included.
        size: usize,
    };

    const header_size = std.mem.alignForward(usize, @sizeOf(Chunk), 16);
    const min_chunk_size = 16 * 1024;

    pub fn init(child: Allocator) BumpArena {
        return .{ .child = child };
    }

    pub fn allocator(self: *BumpArena) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn deinit(self: *BumpArena) void {
        var chunk = self.chunk;
        while (chunk) |current| {
            chunk = current.previous;
            self.freeChunk(current);
        }
        self.* = .{ .child = self.child };
    }

    /// Drop every allocation. The oldest chunk is kept for reuse when it is
    /// no larger than `retain_limit` bytes; every other chunk is freed.
    pub fn reset(self: *BumpArena, retain_limit: usize) void {
        var chunk = self.chunk;
        var oldest: ?*Chunk = null;
        while (chunk) |current| {
            chunk = current.previous;
            if (current.previous == null) {
                oldest = current;
            } else {
                self.freeChunk(current);
            }
        }
        if (oldest) |kept| {
            if (kept.size <= retain_limit) {
                self.chunk = kept;
                self.cursor = @intFromPtr(kept) + header_size;
                self.limit = @intFromPtr(kept) + kept.size;
                return;
            }
            self.freeChunk(kept);
        }
        self.chunk = null;
        self.cursor = 0;
        self.limit = 0;
    }

    fn freeChunk(self: *BumpArena, chunk: *Chunk) void {
        const bytes: [*]align(16) u8 = @ptrCast(@alignCast(chunk));
        self.child.free(bytes[0..chunk.size]);
    }

    fn newChunk(self: *BumpArena, request: usize, alignment: Alignment) bool {
        const previous_size = if (self.chunk) |chunk| chunk.size else 0;
        const needed = header_size + request + alignment.toByteUnits();
        const size = @max(needed, @max(min_chunk_size, previous_size * 2));
        const bytes = self.child.alignedAlloc(u8, .@"16", size) catch return false;
        const chunk: *Chunk = @ptrCast(bytes.ptr);
        chunk.* = .{ .previous = self.chunk, .size = size };
        self.chunk = chunk;
        self.cursor = @intFromPtr(bytes.ptr) + header_size;
        self.limit = @intFromPtr(bytes.ptr) + size;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        var start = alignment.forward(self.cursor);
        if (self.chunk == null or start + len > self.limit) {
            if (!self.newChunk(len, alignment)) return null;
            start = alignment.forward(self.cursor);
        }
        self.cursor = start + len;
        return @ptrFromInt(start);
    }

    fn isLast(self: *const BumpArena, memory: []u8) bool {
        return @intFromPtr(memory.ptr) + memory.len == self.cursor;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = alignment;
        _ = ret_addr;
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        if (!self.isLast(memory)) return new_len <= memory.len;
        const start = @intFromPtr(memory.ptr);
        if (start + new_len > self.limit) return false;
        self.cursor = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        if (self.isLast(memory)) self.cursor = @intFromPtr(memory.ptr);
    }
};

test "bump arena allocates, grows the last allocation in place and keeps its first chunk" {
    var arena = BumpArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try a.alloc(u8, 10);
    @memset(first, 1);
    const grown = try a.realloc(first, 100);
    try std.testing.expectEqual(first.ptr, grown.ptr);
    const aligned = try a.alignedAlloc(u64, .@"64", 3);
    try std.testing.expect(@intFromPtr(aligned.ptr) % 64 == 0);
    const big = try a.alloc(u8, 100 * 1024);
    @memset(big, 2);
    arena.reset(64 * 1024);
    const again = try a.alloc(u8, 16);
    try std.testing.expect(arena.chunk != null);
    @memset(again, 3);
    arena.reset(0);
    try std.testing.expect(arena.chunk == null);
}
