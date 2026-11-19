//! A `memset` for the engine binary on aarch64.
//!
//! Zig 0.16's compiler_rt `memset` (a weak symbol, and the one this binary
//! links even beside glibc) stores one byte per iteration, so every
//! runtime-length `@memset` -- zeroing a fresh ArrayBuffer, a typed-array
//! `fill`, a GC metadata clear -- paid about one instruction per byte. This
//! strong definition writes 16-byte vectors instead.
//!
//! The stores are `volatile` so LLVM cannot recognize the loop as a memset
//! idiom and lower it back into a call to this very function. Other targets
//! keep compiler_rt's definition.

const std = @import("std");
const builtin = @import("builtin");

const enabled = builtin.cpu.arch.isAARCH64() and builtin.link_libc and !builtin.is_test;

comptime {
    if (enabled) @export(&memset, .{ .name = "memset", .linkage = .strong });
}

const V = @Vector(16, u8);

inline fn store16(p: [*]u8, v: V) void {
    @as(*align(1) volatile V, @ptrCast(p)).* = v;
}

inline fn store8(p: [*]u8, v: u64) void {
    @as(*align(1) volatile u64, @ptrCast(p)).* = v;
}

inline fn store4(p: [*]u8, v: u32) void {
    @as(*align(1) volatile u32, @ptrCast(p)).* = v;
}

pub fn memset(dest: ?[*]u8, c: u8, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    const d = dest orelse return dest;
    fill(d, c, len);
    return dest;
}

/// The fill itself, shared with the unit test (which cannot see the export).
inline fn fill(d: [*]u8, c: u8, len: usize) void {
    if (len < 16) {
        if (len >= 8) {
            const word: u64 = @as(u64, c) * 0x0101010101010101;
            store8(d, word);
            store8(d + len - 8, word);
        } else if (len >= 4) {
            const word: u32 = @as(u32, c) * 0x01010101;
            store4(d, word);
            store4(d + len - 4, word);
        } else if (len != 0) {
            const vd: [*]volatile u8 = @ptrCast(d);
            vd[0] = c;
            vd[len / 2] = c;
            vd[len - 1] = c;
        }
        return;
    }
    const v: V = @splat(c);
    var i: usize = 0;
    while (i + 64 <= len) : (i += 64) {
        store16(d + i, v);
        store16(d + i + 16, v);
        store16(d + i + 32, v);
        store16(d + i + 48, v);
    }
    while (i + 16 <= len) : (i += 16) store16(d + i, v);
    // Overlapping tail store covers the last partial vector.
    if (i != len) store16(d + len - 16, v);
}

test "vector fill writes exactly the requested range for every small length and offset" {
    var buffer: [320]u8 = undefined;
    for (0..17) |offset| {
        for (0..280) |len| {
            @memset(&buffer, 0xAA);
            fill(buffer[offset..].ptr, 0x5C, len);
            for (buffer, 0..) |byte, index| {
                const inside = index >= offset and index < offset + len;
                try std.testing.expectEqual(@as(u8, if (inside) 0x5C else 0xAA), byte);
            }
        }
    }
}
