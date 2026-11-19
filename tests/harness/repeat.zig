//! Comptime string repetition for test inputs.
//!
//! A one-byte unit is `@as([n]u8, @splat('x'))`; this covers units of more
//! than one byte, which `@splat` cannot express.

/// `unit` written `count` times, as a string literal would be.
pub fn repeat(comptime unit: []const u8, comptime count: usize) *const [unit.len * count:0]u8 {
    const out = comptime out: {
        @setEvalBranchQuota(1000 + 4 * count);
        var buffer: [unit.len * count:0]u8 = undefined;
        for (0..count) |i| @memcpy(buffer[i * unit.len ..][0..unit.len], unit);
        break :out buffer;
    };
    return &out;
}

test "repeat writes the unit count times and keeps the sentinel" {
    const std = @import("std");
    try std.testing.expectEqualStrings("ababab", repeat("ab", 3));
    try std.testing.expectEqualStrings("", repeat("ab", 0));
    try std.testing.expectEqual(@as(u8, 0), repeat("ab", 3)[6]);
}
