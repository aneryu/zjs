//! Growable byte buffer with the interface of `std.ArrayList(u8)`.
//!
//! `std.ArrayList` inlines its growth path (capacity arithmetic, remap,
//! allocate, copy, free) into every `append`; the engine appends bytes from
//! several hundred sites. Here an append inlines the capacity test and the
//! store, and growth is one outlined function, like QuickJS `DynBuf`
//! (`dbuf_putc` over `dbuf_realloc`). Methods that are not on a per-byte path
//! forward to the std implementation out of line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Std = std.ArrayList(u8);

pub const ByteList = struct {
    items: []u8 = &.{},
    capacity: usize = 0,

    pub const empty: ByteList = .{};

    inline fn list(self: *const ByteList) Std {
        var as_std: Std = .empty;
        as_std.items = self.items;
        as_std.capacity = self.capacity;
        return as_std;
    }

    inline fn adopt(self: *ByteList, from: Std) void {
        self.items = from.items;
        self.capacity = from.capacity;
    }

    pub fn initCapacity(gpa: Allocator, num: usize) Allocator.Error!ByteList {
        var self: ByteList = .empty;
        try self.ensureTotalCapacityPrecise(gpa, num);
        return self;
    }

    pub noinline fn deinit(self: *ByteList, gpa: Allocator) void {
        var from = self.list();
        from.deinit(gpa);
        self.* = undefined;
    }

    pub noinline fn toOwnedSlice(self: *ByteList, gpa: Allocator) Allocator.Error![]u8 {
        var from = self.list();
        defer self.adopt(from);
        return from.toOwnedSlice(gpa);
    }

    noinline fn grow(self: *ByteList, gpa: Allocator, additional: usize) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.ensureUnusedCapacity(gpa, additional);
    }

    pub inline fn ensureUnusedCapacity(self: *ByteList, gpa: Allocator, additional: usize) Allocator.Error!void {
        if (self.capacity - self.items.len < additional) try self.grow(gpa, additional);
    }

    pub noinline fn ensureTotalCapacity(self: *ByteList, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.ensureTotalCapacity(gpa, new_capacity);
    }

    pub noinline fn ensureTotalCapacityPrecise(self: *ByteList, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.ensureTotalCapacityPrecise(gpa, new_capacity);
    }

    pub inline fn append(self: *ByteList, gpa: Allocator, byte: u8) Allocator.Error!void {
        if (self.items.len == self.capacity) try self.grow(gpa, 1);
        self.appendAssumeCapacity(byte);
    }

    pub inline fn appendAssumeCapacity(self: *ByteList, byte: u8) void {
        std.debug.assert(self.items.len < self.capacity);
        self.items.len += 1;
        self.items[self.items.len - 1] = byte;
    }

    pub inline fn appendSlice(self: *ByteList, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        try self.ensureUnusedCapacity(gpa, bytes.len);
        self.appendSliceAssumeCapacity(bytes);
    }

    pub inline fn appendSliceAssumeCapacity(self: *ByteList, bytes: []const u8) void {
        const old_len = self.items.len;
        std.debug.assert(self.capacity - old_len >= bytes.len);
        self.items.len = old_len + bytes.len;
        @memcpy(self.items[old_len..][0..bytes.len], bytes);
    }

    pub inline fn appendNTimes(self: *ByteList, gpa: Allocator, byte: u8, n: usize) Allocator.Error!void {
        try self.ensureUnusedCapacity(gpa, n);
        self.appendNTimesAssumeCapacity(byte, n);
    }

    pub inline fn appendNTimesAssumeCapacity(self: *ByteList, byte: u8, n: usize) void {
        @memset(self.addManyAsSliceAssumeCapacity(n), byte);
    }

    pub inline fn addManyAsSliceAssumeCapacity(self: *ByteList, n: usize) []u8 {
        const old_len = self.items.len;
        std.debug.assert(self.capacity - old_len >= n);
        self.items.len = old_len + n;
        return self.items[old_len..][0..n];
    }

    pub noinline fn resize(self: *ByteList, gpa: Allocator, new_len: usize) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.resize(gpa, new_len);
    }

    pub noinline fn insertSlice(self: *ByteList, gpa: Allocator, index: usize, bytes: []const u8) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.insertSlice(gpa, index, bytes);
    }

    pub fn print(self: *ByteList, gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        var from = self.list();
        defer self.adopt(from);
        return from.print(gpa, fmt, args);
    }

    pub noinline fn orderedRemove(self: *ByteList, index: usize) u8 {
        var from = self.list();
        defer self.adopt(from);
        return from.orderedRemove(index);
    }

    pub noinline fn clearAndFree(self: *ByteList, gpa: Allocator) void {
        var from = self.list();
        defer self.adopt(from);
        from.clearAndFree(gpa);
    }

    pub inline fn shrinkRetainingCapacity(self: *ByteList, new_len: usize) void {
        std.debug.assert(new_len <= self.items.len);
        self.items.len = new_len;
    }

    pub inline fn clearRetainingCapacity(self: *ByteList) void {
        self.items.len = 0;
    }

    pub inline fn pop(self: *ByteList) ?u8 {
        if (self.items.len == 0) return null;
        const byte = self.items[self.items.len - 1];
        self.items.len -= 1;
        return byte;
    }
};

test "ByteList grows, shrinks and hands off like std.ArrayList(u8)" {
    const gpa = std.testing.allocator;
    var bytes: ByteList = .empty;
    defer bytes.deinit(gpa);
    for (0..300) |i| try bytes.append(gpa, @truncate(i));
    try bytes.appendSlice(gpa, "tail");
    try bytes.appendNTimes(gpa, '.', 3);
    try std.testing.expectEqual(@as(usize, 307), bytes.items.len);
    try std.testing.expectEqual(@as(u8, 43), bytes.items[299]);
    try std.testing.expectEqualStrings("tail...", bytes.items[300..]);
    try bytes.insertSlice(gpa, 0, "ab");
    try std.testing.expectEqual(@as(u8, 'a'), bytes.orderedRemove(0));
    try std.testing.expectEqual(@as(?u8, '.'), bytes.pop());
    bytes.shrinkRetainingCapacity(1);
    try bytes.print(gpa, "{d}", .{42});
    const owned = try bytes.toOwnedSlice(gpa);
    defer gpa.free(owned);
    try std.testing.expectEqualStrings("b42", owned);
    try std.testing.expectEqual(@as(usize, 0), bytes.items.len);
}
