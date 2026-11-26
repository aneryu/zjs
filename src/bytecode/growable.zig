//! Growable native slices for the compiler's append-heavy buffers.
//!
//! A growable slice keeps `slice.*.len` as the used count and
//! `slice.*.ptr[0..capacity.*]` as the allocator-owned backing buffer.
const std = @import("std");

/// Geometric growth helper.
///
/// Maintains the contract that `slice.*.len` is the *used* count while the
/// allocator-owned backing buffer is `slice.*.ptr[0..capacity.*]`. Returns a
/// writable view of the freshly grown tail (length `n`).
///
/// Start small for wide rows such as parameters and scopes. Every parsed
/// function retains its own tables until finalization. Doubling still makes
/// repeated appends amortised O(1) per item.
pub noinline fn growSliceBy(
    comptime T: type,
    allocator: std.mem.Allocator,
    slice: *[]T,
    capacity: *usize,
    n: usize,
) ![]T {
    const used = slice.len;
    const new_used = used + n;
    if (new_used <= capacity.*) {
        slice.* = slice.ptr[0..new_used];
        return slice.ptr[used..new_used];
    }
    const initial_capacity = @max(1, @min(8, 32 / @max(1, @sizeOf(T))));
    var new_cap: usize = if (capacity.* == 0) initial_capacity else capacity.* * 2;
    if (new_cap < new_used) new_cap = new_used;
    const new_buf = try allocator.alloc(T, new_cap);
    if (used != 0) @memcpy(new_buf[0..used], slice.ptr[0..used]);
    var old_buf: []T = &.{};
    if (capacity.* != 0) old_buf = slice.ptr[0..capacity.*];
    slice.* = new_buf[0..new_used];
    capacity.* = new_cap;
    if (old_buf.len != 0) allocator.free(old_buf);
    return slice.ptr[used..new_used];
}

/// Free the full backing buffer of a growable slice and reset both the
/// visible slice and its capacity. Growth and install keep `capacity == 0`
/// only for an empty slice.
pub fn freeGrowableSlice(
    comptime T: type,
    allocator: std.mem.Allocator,
    slice: *[]T,
    capacity: *usize,
) void {
    std.debug.assert(capacity.* != 0 or slice.len == 0);
    var old_buf: []T = &.{};
    if (capacity.* != 0) old_buf = slice.ptr[0..capacity.*];
    slice.* = &.{};
    capacity.* = 0;
    if (old_buf.len != 0) allocator.free(old_buf);
}

test "growable metadata keeps a single row within a small allocation" {
    const Row = [32]u8;
    var storage: [@sizeOf(Row)]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = fixed.allocator();
    var rows: []Row = &.{};
    var capacity: usize = 0;
    defer freeGrowableSlice(Row, allocator, &rows, &capacity);

    const first = try growSliceBy(Row, allocator, &rows, &capacity, 1);
    first[0] = @splat(17);
    try std.testing.expectError(error.OutOfMemory, growSliceBy(Row, allocator, &rows, &capacity, 1));
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(Row, @splat(17)), rows[0]);
}
