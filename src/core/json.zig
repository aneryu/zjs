//! JSON serialization formatting primitives.
//!
//! These are the pure string-factory + JSON-escaping helpers used when
//! building the result of `JSON.stringify`. They depend only on
//! `core.string.String` (the flat string factory), `core.atom` (tagged-int /
//! name lookups), `core.runtime` rooting, and the `libs/unicode` codec. They
//! carry zero exec/opcode dependency, so they live in core and are
//! consumed by the JSON serializer and standard-global install path
//! (which re-exports them).

const std = @import("std");

const core = @import("root.zig");
const value_format = @import("value_format.zig");
const unicode = @import("../libs/unicode.zig");

/// Wrap finished serializer bytes in a JSValue string, choosing the ASCII
/// fast path when the buffer holds no high bytes.
pub fn createJsonStringValue(rt: *core.JSRuntime, bytes: []const u8) !core.JSValue {
    const str = if (core.string.isAsciiBytes(bytes))
        try core.string.String.createAscii(rt, bytes)
    else
        try core.string.String.createUtf8(rt, bytes);
    return str.value();
}

/// Append the JSON quoted-string form of a string JSValue to `buffer`.
/// Only native output storage may grow. Borrowed leaves never cross a GC or
/// materialization point; a surrogate pair may span two different leaves.
pub fn appendJsonStringValue(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), value: core.JSValue) !void {
    if (!value.isString()) return appendEscapedJsonString(rt, buffer, "");
    // A flat Latin-1 string is one leaf: nothing below allocates on the GC
    // heap, so the borrow needs no scope and no leaf iterator.
    if (core.string.asFlat(value)) |flat| {
        if (flat.borrowLatin1()) |bytes| {
            try buffer.ensureUnusedCapacity(rt.nativeAllocator(), bytes.len + 2);
            buffer.appendAssumeCapacity('"');
            try appendEscapedJsonLatin1Units(rt, buffer, bytes);
            return buffer.append(rt.nativeAllocator(), '"');
        }
    }
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    try buffer.append(rt.nativeAllocator(), '"');
    var iterator = core.string.StringValueIterator.init(value);
    var pending_high: ?u16 = null;
    while (iterator.next()) |chunk| switch (chunk) {
        .latin1 => |bytes| {
            if (pending_high) |high| try appendEscapedJsonUnit(rt, buffer, high);
            pending_high = null;
            try appendEscapedJsonLatin1Units(rt, buffer, bytes);
        },
        .utf16 => |units| {
            if (units.len == 0) continue;
            var start: usize = 0;
            if (pending_high) |high| {
                if (unicode.isLowSurrogateUnit(units[0])) {
                    try appendUtf8CodePoint(rt, buffer, unicode.codePointFromSurrogatePair(high, units[0]));
                    start = 1;
                } else try appendEscapedJsonUnit(rt, buffer, high);
                pending_high = null;
            }
            var end = units.len;
            if (end > start and unicode.isHighSurrogateUnit(units[end - 1])) {
                end -= 1;
                pending_high = units[end];
            }
            try appendEscapedJsonUtf16Units(rt, buffer, units[start..end]);
        },
    };
    if (pending_high) |high| try appendEscapedJsonUnit(rt, buffer, high);
    try buffer.append(rt.nativeAllocator(), '"');
}

/// Append the JSON quoted-string form of a property key atom to `buffer`,
/// rendering tagged-int atoms as their decimal index.
pub fn appendJsonAtomName(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), atom_id: core.Atom) !void {
    if (atom_id.isTaggedInt()) {
        var int_buf: [10]u8 = undefined;
        const printed = std.fmt.bufPrint(&int_buf, "{d}", .{atom_id.toUInt32()}) catch unreachable;
        return appendEscapedJsonString(rt, buffer, printed);
    }
    const name = rt.atoms.name(atom_id) orelse "";
    // Property KEYS escape like string values: atom names are WTF-8, and a
    // lone-surrogate key must emit as \udXXX (qjs JO key via the same
    // string_buffer escaper) instead of leaking raw WTF-8 bytes into the
    // output (audit json#5). An ASCII name holds no surrogate.
    if (!core.string.isAsciiBytes(name) and std.unicode.wtf8ValidateSlice(name) and !std.unicode.utf8ValidateSlice(name)) {
        const view = std.unicode.Wtf8View.init(name) catch return appendEscapedJsonString(rt, buffer, name);
        var iter = view.iterator();
        try buffer.append(rt.nativeAllocator(), '"');
        while (iter.nextCodepoint()) |cp| {
            if (cp >= 0xD800 and cp <= 0xDFFF) {
                try appendEscapedJsonUnit(rt, buffer, @as(u16, @intCast(cp)));
            } else if (cp <= 0x7f) {
                try appendEscapedJsonByte(rt, buffer, @intCast(cp));
            } else {
                try appendUtf8CodePoint(rt, buffer, cp);
            }
        }
        try buffer.append(rt.nativeAllocator(), '"');
        return;
    }
    return appendEscapedJsonString(rt, buffer, name);
}

/// Append `bytes` (treated as ASCII/UTF-8 source) as a JSON quoted string.
pub fn appendEscapedJsonString(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), bytes: []const u8) !void {
    try buffer.ensureUnusedCapacity(rt.nativeAllocator(), bytes.len + 2);
    buffer.appendAssumeCapacity('"');
    var rest = bytes;
    while (true) {
        const plain = jsonVerbatimPrefix(rest);
        try buffer.appendSlice(rt.nativeAllocator(), rest[0..plain]);
        if (plain == rest.len) break;
        // UTF-8 source: a non-ASCII byte is already encoded and passes through.
        try appendEscapedJsonByte(rt, buffer, rest[plain]);
        rest = rest[plain + 1 ..];
    }
    try buffer.append(rt.nativeAllocator(), '"');
}

fn appendEscapedJsonLatin1Units(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), bytes: []const u8) !void {
    var rest = bytes;
    while (true) {
        const plain = jsonVerbatimPrefix(rest);
        try buffer.appendSlice(rt.nativeAllocator(), rest[0..plain]);
        if (plain == rest.len) return;
        const byte = rest[plain];
        if (byte <= 0x7f) {
            try appendEscapedJsonByte(rt, buffer, byte);
        } else {
            try appendUtf8CodePoint(rt, buffer, byte);
        }
        rest = rest[plain + 1 ..];
    }
}

/// Length of the prefix of `bytes` a JSON string copies as it is: ASCII
/// with no control character, quote or backslash. Sixteen bytes at a time,
/// so the usual key or value is one or two block tests and a block copy
/// rather than a decision and an append per byte. The same bytes end the
/// plain part of a string literal being parsed.
pub fn jsonVerbatimPrefix(bytes: []const u8) usize {
    const Block = @Vector(16, u8);
    var index: usize = 0;
    while (index + 16 <= bytes.len) : (index += 16) {
        const block: Block = bytes[index..][0..16].*;
        // `block -% 0x20 >= 0x60` is "below 0x20 or at least 0x80".
        const special = @intFromBool((block -% @as(Block, @splat(0x20))) >= @as(Block, @splat(0x60))) |
            @intFromBool(block == @as(Block, @splat('"'))) |
            @intFromBool(block == @as(Block, @splat('\\')));
        if (@reduce(.Or, special) != 0) break;
    }
    while (index < bytes.len) : (index += 1) {
        const byte = bytes[index];
        if (byte -% 0x20 >= 0x60 or byte == '"' or byte == '\\') break;
    }
    return index;
}

fn appendEscapedJsonUtf16Units(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), units: []const u16) !void {
    var index: usize = 0;
    while (index < units.len) : (index += 1) {
        const unit = units[index];
        if (unicode.isHighSurrogateUnit(unit)) {
            if (index + 1 < units.len) {
                const next = units[index + 1];
                if (unicode.isLowSurrogateUnit(next)) {
                    try appendUtf8CodePoint(rt, buffer, @intCast(unicode.codePointFromSurrogatePair(unit, next)));
                    index += 1;
                    continue;
                }
            }
            try appendEscapedJsonUnit(rt, buffer, unit);
        } else if (unicode.isLowSurrogateUnit(unit)) {
            try appendEscapedJsonUnit(rt, buffer, unit);
        } else if (unit <= 0x7f) {
            try appendEscapedJsonByte(rt, buffer, @intCast(unit));
        } else {
            try appendUtf8CodePoint(rt, buffer, unit);
        }
    }
}

fn appendEscapedJsonByte(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), byte: u8) !void {
    switch (byte) {
        '"' => try buffer.appendSlice(rt.nativeAllocator(), "\\\""),
        '\\' => try buffer.appendSlice(rt.nativeAllocator(), "\\\\"),
        0x08 => try buffer.appendSlice(rt.nativeAllocator(), "\\b"),
        0x09 => try buffer.appendSlice(rt.nativeAllocator(), "\\t"),
        0x0a => try buffer.appendSlice(rt.nativeAllocator(), "\\n"),
        0x0c => try buffer.appendSlice(rt.nativeAllocator(), "\\f"),
        0x0d => try buffer.appendSlice(rt.nativeAllocator(), "\\r"),
        0x00...0x07, 0x0b, 0x0e...0x1f => try appendEscapedJsonUnit(rt, buffer, byte),
        else => try buffer.append(rt.nativeAllocator(), byte),
    }
}

fn appendEscapedJsonUnit(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), unit: anytype) !void {
    const digits = value_format.hex4(@as(u16, unit));
    try buffer.appendSlice(rt.nativeAllocator(), "\\u");
    try buffer.appendSlice(rt.nativeAllocator(), &digits);
}

fn appendUtf8CodePoint(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), cp: u32) !void {
    return unicode.appendUtf8CodePoint(rt.nativeAllocator(), buffer, cp);
}
