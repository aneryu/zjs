//! Same-size reinterpretation of in-memory bytes.
//!
//! `@bitCast` reinterprets a value's logical bits and does not accept
//! `extern` structs or unions, whose representation is their memory layout.
//! This reads that memory as another type of the same size.

const std = @import("std");

/// The bytes of `value` read as a `T`. Both types must have a defined
/// in-memory layout and the same size.
pub inline fn reinterpret(comptime T: type, value: anytype) T {
    comptime {
        assertDefinedLayout(T);
        assertDefinedLayout(@TypeOf(value));
        std.debug.assert(@sizeOf(T) == @sizeOf(@TypeOf(value)));
    }
    return @as(*align(1) const T, @ptrCast(&value)).*;
}

fn assertDefinedLayout(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .float => {},
        .array => |info| assertDefinedLayout(info.child),
        .vector => |info| assertDefinedLayout(info.child),
        inline .@"struct", .@"union" => |info| if (info.layout == .auto)
            @compileError(@typeName(T) ++ " has compiler-chosen layout; reinterpret needs an extern or packed type"),
        else => @compileError(@typeName(T) ++ " has no defined in-memory layout to reinterpret"),
    }
}

test "reinterpret reads an extern struct as its integer overlay and back" {
    const Pair = extern struct { lo: u32, hi: u32 };
    const word = reinterpret(u64, Pair{ .lo = 1, .hi = 2 });
    const back = reinterpret(Pair, word);
    try std.testing.expectEqual(@as(u32, 1), back.lo);
    try std.testing.expectEqual(@as(u32, 2), back.hi);
    comptime std.debug.assert(reinterpret(u32, extern struct { a: u16 = 0x0102, b: u16 = 0x0304 }{}) == reinterpret(u32, [2]u16{ 0x0102, 0x0304 }));
}
