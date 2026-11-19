//! Two heap-side ledgers the Registry owns outright.
//!
//! `Tokens` is the off-account external-memory ledger: bytes the host holds
//! that the JS heap must nevertheless pace against. `NonBlockObjectAuthority`
//! is the membership authority for published Objects the block heap did not
//! serve.
//!
//! Both deliberately keep only mechanism. The pressure counters an external
//! allocation moves (`external_bytes`, `peak_external_bytes`,
//! `allocation_debt`) belong to the statistics block, so `Tokens` reports a
//! verdict and lets the Registry do the accounting; that is what keeps the
//! ledger's invariants ("an id appears once", "a release must match the
//! recorded byte count") readable in one place.
//!
//! Neither owns an allocator: the caller passes the account the Registry
//! already has.

const std = @import("std");
const gc = @import("gc.zig");

const Header = gc.Header;

pub const Tokens = struct {
    /// One slot per live token, reused through a free list. An id names its
    /// slot and the slot's generation, so lookup and removal are an index:
    /// release order is whatever the sweep or the host produces, and every
    /// typed array's backing store holds a token (a list made a minor that
    /// freed n of them O(n^2); a hash map still hashed and moved entries on
    /// every buffer allocation and free).
    slots: std.ArrayListUnmanaged(Slot) = .empty,
    free_head: u32 = no_slot,
    live_count: usize = 0,
    live_bytes: usize = 0,

    const no_slot = std.math.maxInt(u32);

    const Slot = struct {
        bytes: usize = 0,
        /// Bumped at every release, so a stale or duplicated id stops
        /// matching. Ids are never zero (the slot part is index + 1): zero is
        /// the "no token" spelling of `ExternalMemoryToken`.
        generation: u32 = 0,
        next_free: u32 = no_slot,
        live: bool = false,
    };

    /// Idempotent: a Registry rolled back halfway through construction can
    /// reach this twice.
    pub fn deinit(self: *Tokens, account: *@import("../runtime.zig").JSRuntime) void {
        self.slots.deinit(account.nativeAllocator());
        self.* = .{};
    }

    pub fn count(self: Tokens) usize {
        return self.live_count;
    }

    pub fn totalBytes(self: Tokens) usize {
        return self.live_bytes;
    }

    /// The live entries, for the heap verifier.
    pub const LiveIterator = struct {
        tokens: *const Tokens,
        index: usize = 0,

        pub fn next(self: *LiveIterator) ?struct { id: u64, bytes: usize } {
            while (self.index < self.tokens.slots.items.len) {
                const index = self.index;
                self.index += 1;
                const slot = self.tokens.slots.items[index];
                if (slot.live) return .{ .id = encodeId(@intCast(index), slot.generation), .bytes = slot.bytes };
            }
            return null;
        }
    };

    pub fn liveEntries(self: *const Tokens) LiveIterator {
        return .{ .tokens = self };
    }

    /// Record `bytes` and return the id that discharges them.
    pub fn add(self: *Tokens, account: *@import("../runtime.zig").JSRuntime, bytes: usize) !u64 {
        const index: u32 = if (self.free_head != no_slot) reuse: {
            const index = self.free_head;
            self.free_head = self.slots.items[index].next_free;
            break :reuse index;
        } else fresh: {
            if (self.slots.items.len >= no_slot) return error.OutOfMemory;
            try self.slots.append(account.nativeAllocator(), .{});
            break :fresh @intCast(self.slots.items.len - 1);
        };
        const slot = &self.slots.items[index];
        slot.bytes = bytes;
        slot.live = true;
        slot.next_free = no_slot;
        self.live_count += 1;
        self.live_bytes = std.math.add(usize, self.live_bytes, bytes) catch std.math.maxInt(usize);
        return encodeId(index, slot.generation);
    }

    /// Every way a release can be wrong, named. The Registry counts all three
    /// failures as one `external_invalid_release_count` tick, but the ledger
    /// does not need to know that.
    pub const Release = union(enum) {
        /// Discharged; these bytes leave the live ledger.
        released: usize,
        malformed,
        unknown_id,
        byte_mismatch,
    };

    pub fn release(self: *Tokens, id: u64, bytes: usize) Release {
        if (id == 0 or bytes == 0) {
            if (id != 0 or bytes != 0) return .malformed;
            // A zero token discharging zero bytes is the no-op token.
            return .{ .released = 0 };
        }
        const slot_part: u32 = @truncate(id);
        if (slot_part == 0 or slot_part > self.slots.items.len) return .unknown_id;
        const index = slot_part - 1;
        const slot = &self.slots.items[index];
        if (!slot.live or slot.generation != @as(u32, @truncate(id >> 32))) return .unknown_id;
        if (slot.bytes != bytes) return .byte_mismatch;
        slot.live = false;
        slot.bytes = 0;
        slot.generation +%= 1;
        slot.next_free = self.free_head;
        self.free_head = index;
        self.live_count -= 1;
        self.live_bytes -|= bytes;
        return .{ .released = bytes };
    }

    fn encodeId(index: u32, generation: u32) u64 {
        return (@as(u64, generation) << 32) | (@as(u64, index) + 1);
    }
};

/// Header-external membership authority for published `.object` allocations
/// that are not served by the block heap. Block objects are enumerated by the
/// block allocation bitmap; every other traced kind remains on the intrusive
/// carrier list.
///
/// This intentionally stores only pointers. Object publication reserves one
/// slot before exposing a non-block allocation, so committing membership is a
/// no-fail append and no object/header byte is consumed. Removal is unordered:
/// collection is the only mutator, and none of the consumers assign semantic
/// meaning to allocation order.
pub const NonBlockObjectAuthority = struct {
    items: std.ArrayListUnmanaged(*Header) = .empty,
    /// Header-external condemnation lane. Object's body remains entirely
    /// semantic until its destructor strips resources, so neither live scalar
    /// nor Shape words may be borrowed by the morgue.
    doomed: std.ArrayListUnmanaged(*Header) = .empty,

    pub fn prepare(self: *NonBlockObjectAuthority, allocator: std.mem.Allocator) !void {
        try self.items.ensureUnusedCapacity(allocator, 1);
        const total_population = self.items.items.len + self.doomed.items.len + 1;
        try self.doomed.ensureTotalCapacity(allocator, total_population);
    }

    pub fn publish(self: *NonBlockObjectAuthority, header: *Header) void {
        std.debug.assert(header.metaConst().flags.kind == .object);
        std.debug.assert(!gc.Registry.isBlockCellHeader(header));
        self.items.appendAssumeCapacity(header);
    }

    fn indexOf(self: *const NonBlockObjectAuthority, header: *const Header) ?usize {
        for (self.items.items, 0..) |candidate, index| {
            if (candidate == header) return index;
        }
        return null;
    }

    pub fn remove(self: *NonBlockObjectAuthority, header: *const Header) bool {
        const index = self.indexOf(header) orelse return false;
        _ = self.items.swapRemove(index);
        return true;
    }

    pub fn condemn(self: *NonBlockObjectAuthority, header: *Header) void {
        const index = self.indexOf(header).?;
        _ = self.items.swapRemove(index);
        self.doomed.appendAssumeCapacity(header);
    }

    /// Idempotent: resets to the empty state so a partially constructed
    /// Registry can be torn down twice.
    pub fn deinit(self: *NonBlockObjectAuthority, allocator: std.mem.Allocator) void {
        std.debug.assert(self.doomed.items.len == 0);
        self.items.deinit(allocator);
        self.doomed.deinit(allocator);
        self.* = .{};
    }
};

test "external token ids name one live slot each and stop matching once released" {
    const runtime_mod = @import("../runtime.zig");
    const rt = try runtime_mod.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var tokens: Tokens = .{};
    defer tokens.deinit(rt);

    const a = try tokens.add(rt, 100);
    const b = try tokens.add(rt, 200);
    try std.testing.expect(a != 0 and b != 0 and a != b);
    try std.testing.expectEqual(@as(usize, 2), tokens.count());
    try std.testing.expectEqual(@as(usize, 300), tokens.totalBytes());

    try std.testing.expectEqual(Tokens.Release.byte_mismatch, tokens.release(a, 99));
    try std.testing.expectEqual(Tokens.Release{ .released = 100 }, tokens.release(a, 100));
    // A stale or repeated id no longer matches, even after its slot is reused.
    try std.testing.expectEqual(Tokens.Release.unknown_id, tokens.release(a, 100));
    const c = try tokens.add(rt, 100);
    try std.testing.expect(c != a);
    try std.testing.expectEqual(Tokens.Release.unknown_id, tokens.release(a, 100));
    try std.testing.expectEqual(Tokens.Release.unknown_id, tokens.release(0xffff_0000_0000, 1));
    try std.testing.expectEqual(Tokens.Release.malformed, tokens.release(0, 5));
    try std.testing.expectEqual(Tokens.Release{ .released = 0 }, tokens.release(0, 0));

    var live = tokens.liveEntries();
    var seen: usize = 0;
    while (live.next()) |token| {
        try std.testing.expect(token.id == b or token.id == c);
        seen += token.bytes;
    }
    try std.testing.expectEqual(@as(usize, 300), seen);
    try std.testing.expectEqual(Tokens.Release{ .released = 200 }, tokens.release(b, 200));
    try std.testing.expectEqual(Tokens.Release{ .released = 100 }, tokens.release(c, 100));
    try std.testing.expectEqual(@as(usize, 0), tokens.count());
    try std.testing.expectEqual(@as(usize, 0), tokens.totalBytes());
}
