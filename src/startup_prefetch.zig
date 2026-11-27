const std = @import("std");
const builtin = @import("builtin");

/// Best-effort read-ahead of the embedded engine's first-evaluation code.
/// The host chooses when it expects to load a script package.
///
/// Pages already in the page cache are left alone. Linux reports that only to
/// a process that owns the executable or may write to it; any other process
/// sees every page as resident. Such a process requests the whole range.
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

    var cold = false;
    var offset: usize = 0;
    while (offset < len) : (offset += window) {
        const next = @min(offset + window, len);
        if (needsRead(resident[offset / page .. next / page])) {
            cold = true;
            if (linux.madvise(@ptrFromInt(base + offset), next - offset, linux.MADV.WILLNEED) != 0) return;
        }
    }
    // No cold page: the code is warm, or the answer was withheld.
    if (!cold and !residencyIsReported()) _ = linux.madvise(@ptrFromInt(base), len, linux.MADV.WILLNEED);
}

fn needsRead(residency: []const u8) bool {
    for (residency) |bits| {
        if (bits & 1 == 0) return true;
    }
    return false;
}

/// Whether `mincore` tells this process the truth about its own executable.
/// One `statx` settles it for the owner and for a file nobody else may write.
/// When the file cannot be examined the answer is no, and the read-ahead goes
/// ahead.
fn residencyIsReported() bool {
    const linux = std.os.linux;
    const executable = "/proc/self/exe";
    var stat: linux.Statx = undefined;
    if (linux.statx(linux.AT.FDCWD, executable, 0, .{ .UID = true, .MODE = true }, &stat) != 0) return false;
    return switch (residencyReportedTo(linux.geteuid(), stat.uid, stat.mode)) {
        .yes => true,
        .no => false,
        .if_writable => linux.access(executable, linux.W_OK) == 0,
    };
}

/// The rule of Linux `can_do_mincore`: the file's owner, or a process that
/// may write to it. Root is both.
fn residencyReportedTo(user: u32, owner: u32, mode: u16) enum { yes, no, if_writable } {
    if (user == 0 or user == owner) return .yes;
    // Without a group or world write bit only the owner may write.
    if (mode & 0o022 == 0) return .no;
    return .if_writable;
}

test "startup prefetch detects a cold page within a partly resident window" {
    try std.testing.expect(!needsRead(&.{ 1, 3, 255 }));
    try std.testing.expect(needsRead(&.{ 1, 2, 1 }));
    try std.testing.expect(needsRead(&.{0}));
}

test "startup prefetch trusts residency only where Linux reports it" {
    // The owner and root.
    try std.testing.expectEqual(.yes, residencyReportedTo(1000, 1000, 0o755));
    try std.testing.expectEqual(.yes, residencyReportedTo(1000, 1000, 0o555));
    try std.testing.expectEqual(.yes, residencyReportedTo(0, 1000, 0o755));
    // A root-installed binary run by another user.
    try std.testing.expectEqual(.no, residencyReportedTo(1000, 0, 0o755));
    // Group- or world-writable: whatever the write check says.
    try std.testing.expectEqual(.if_writable, residencyReportedTo(1000, 0, 0o775));
    try std.testing.expectEqual(.if_writable, residencyReportedTo(1000, 0, 0o757));
}
