const std = @import("std");
const builtin = @import("builtin");

/// Best-effort read-ahead of the embedded engine's first-evaluation code.
/// The host chooses when it expects to load a script package.
/// Linux reports page-cache residency only to a process that owns the
/// executable or may write to it. Any other process sees every page as
/// resident, so no read-ahead is requested for it.
pub fn prefetchStartupCode() void {
    if (comptime builtin.os.tag != .linux or builtin.cpu.arch != .aarch64) return;
    const begin = @extern([*]const u8, .{ .name = "__zjs_embed_text_begin", .linkage = .weak }) orelse return;
    const end = @extern([*]const u8, .{ .name = "__zjs_embed_text_end", .linkage = .weak }) orelse return;
    if (@intFromPtr(begin) >= @intFromPtr(end)) return;

    const linux = std.os.linux;
    const window = 128 * 1024;
    const limit = 1024 * 1024;
    const page = std.heap.pageSize();
    if (page < 4096 or page > window) return;
    const base = std.mem.alignBackward(usize, @intFromPtr(begin), page);
    const len = std.mem.alignForward(usize, @min(@intFromPtr(end) - base, limit), page);
    var resident: [limit / 4096]u8 = undefined;
    if (linux.mincore(@ptrFromInt(base), len, &resident) != 0) return;

    var offset: usize = 0;
    while (offset < len) : (offset += window) {
        const next = @min(offset + window, len);
        if (needsRead(resident[offset / page .. next / page])) {
            if (linux.madvise(@ptrFromInt(base + offset), next - offset, linux.MADV.WILLNEED) != 0) return;
        }
    }
}

fn needsRead(residency: []const u8) bool {
    for (residency) |bits| {
        if (bits & 1 == 0) return true;
    }
    return false;
}

test "startup prefetch detects a cold page within a partly resident window" {
    try std.testing.expect(!needsRead(&.{ 1, 3, 255 }));
    try std.testing.expect(needsRead(&.{ 1, 2, 1 }));
    try std.testing.expect(needsRead(&.{0}));
}
