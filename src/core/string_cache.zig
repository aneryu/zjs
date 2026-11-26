//! Runtime string cache: single-byte, empty, two-unit, atom, percent, and
//! small-integer strings.
//!
//! Each filled slot is a strong root for the runtime's lifetime. Lookups
//! return a borrowed string; there is no per-caller retain.

const std = @import("std");
const atom = @import("atom.zig");
const string = @import("string.zig");
const unicode = @import("../libs/unicode.zig");
const runtime_mod = @import("../runtime.zig");
const JSRuntime = runtime_mod.JSRuntime;
const RootVisitor = runtime_mod.RootVisitor;
const RootTraceError = runtime_mod.RootTraceError;

pub const RecentTwoUnit = struct {
    first: u16,
    second: u16,
    string: *string.String,
};

pub const RecentAtom = struct {
    atom_id: atom.Atom,
    string: *string.String,
};

// Most scripts use only a few decimal or Latin-1 strings and never escape a
// URI byte. Allocate the group containing a key on its first cache miss.
const ByteCache = struct {
    const Group = [32]?*string.String;
    groups: [256 / 32]?*Group = @splat(null),

    inline fn get(self: *const ByteCache, key: u8) ?*string.String {
        const group = self.groups[key / 32] orelse return null;
        return group[key % 32];
    }

    fn slot(self: *ByteCache, rt: *JSRuntime, key: u8) !*?*string.String {
        const index = key / 32;
        const group = self.groups[index] orelse blk: {
            const new = try rt.createNative(Group);
            new.* = @splat(null);
            self.groups[index] = new;
            break :blk new;
        };
        return &group[key % 32];
    }

    fn trace(self: *ByteCache, visitor: *RootVisitor) RootTraceError!void {
        for (self.groups) |maybe_group| {
            if (maybe_group) |group| for (group) |*entry| try visitor.stringSlot(entry);
        }
    }

    fn deinit(self: *ByteCache, rt: *JSRuntime) void {
        for (self.groups) |maybe_group| {
            if (maybe_group) |group| rt.destroyNative(Group, group);
        }
    }
};

/// `JSRuntime.strings`. Every slot is filled lazily and then kept until
/// runtime teardown.
pub const Cache = struct {
    /// One shared latin1 body per code unit `0..255`. Every one-code-unit
    /// producer reads it (`charAt`, `at`, one-argument `String.fromCharCode`,
    /// the string iterator, `s[i]`, a length-1 `slice`); code units `>= 0x100`
    /// still allocate. Sharing is unobservable because strings are immutable
    /// and compared by value.
    single_byte: ByteCache = .{},
    /// Uppercase percent-escaped bytes (`%00`..`%FF`) for the URI helpers.
    percent_hex: ByteCache = .{},
    /// Decimal strings "0".."255".
    small_int: ByteCache = .{},
    empty: ?*string.String = null,
    /// Most recent two-code-unit string, e.g. a surrogate pair built by both
    /// `decodeURI` and `String.fromCharCode` in the same sweep.
    recent_two_unit: ?RecentTwoUnit = null,
    /// Four-way atom-to-string cache for hot bytecode constants; regexp
    /// literals alternate between source and flags atoms.
    recent_atoms: [4]?RecentAtom = @splat(null),
    recent_atom_next: u8 = 0,
};

pub fn trace(rt: *JSRuntime, visitor: *RootVisitor) RootTraceError!void {
    const cache = &rt.strings;
    try cache.single_byte.trace(visitor);
    try cache.percent_hex.trace(visitor);
    try cache.small_int.trace(visitor);
    try visitor.stringSlot(&cache.empty);
    if (cache.recent_two_unit) |*cached| try visitor.stringField(&cached.string);
    for (&cache.recent_atoms) |*cached| {
        if (cached.*) |*stored| try visitor.stringField(&stored.string);
    }
}

pub fn deinit(rt: *JSRuntime) void {
    rt.strings.single_byte.deinit(rt);
    rt.strings.percent_hex.deinit(rt);
    rt.strings.small_int.deinit(rt);
    rt.strings = .{};
}

pub inline fn singleByte(rt: *JSRuntime, byte: u8) !*string.String {
    if (rt.strings.single_byte.get(byte)) |cached| return cached;
    return createSingleByte(rt, byte);
}

noinline fn createSingleByte(rt: *JSRuntime, byte: u8) !*string.String {
    const entry = try rt.strings.single_byte.slot(rt, byte);
    const created = try string.String.createLatin1(rt, &.{byte});
    entry.* = created;
    return created;
}

pub inline fn cachedSingleByte(rt: *JSRuntime, byte: u8) ?*string.String {
    return rt.strings.single_byte.get(byte);
}

pub fn empty(rt: *JSRuntime) !*string.String {
    if (rt.strings.empty) |cached| return cached;
    const created = try string.String.createAscii(rt, "");
    rt.strings.empty = created;
    return created;
}

pub fn recentTwoUnit(rt: *JSRuntime, first: u16, second: u16) !*string.String {
    if (rt.strings.recent_two_unit) |cached| {
        if (cached.first == first and cached.second == second) return cached.string;
    }
    const created = try string.String.createUtf16Pair(rt, first, second);
    rt.strings.recent_two_unit = .{
        .first = first,
        .second = second,
        .string = created,
    };
    return created;
}

/// `bytes` is the decimal spelling of a tagged-int atom, hence ASCII.
pub fn recentAtom(rt: *JSRuntime, atom_id: atom.Atom, bytes: []const u8) !*string.String {
    for (rt.strings.recent_atoms) |slot| {
        if (slot) |cached| {
            if (cached.atom_id == atom_id) return cached.string;
        }
    }
    std.debug.assert(string.isAsciiBytes(bytes));
    const created = try string.String.createLatin1(rt, bytes);
    rt.atoms.cacheString(rt, atom_id, created);
    const slot_index: usize = rt.strings.recent_atom_next;
    rt.strings.recent_atoms[slot_index] = .{
        .atom_id = atom_id,
        .string = created,
    };
    rt.strings.recent_atom_next = @intCast((slot_index + 1) % rt.strings.recent_atoms.len);
    return created;
}

pub inline fn smallInt(rt: *JSRuntime, value: u8) !*string.String {
    if (rt.strings.small_int.get(value)) |cached| return cached;
    return createSmallInt(rt, value);
}

noinline fn createSmallInt(rt: *JSRuntime, value: u8) !*string.String {
    const entry = try rt.strings.small_int.slot(rt, value);
    var buf: [4]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
    const cached = try string.String.createLatin1(rt, text);
    entry.* = cached;
    return cached;
}

pub inline fn percentHex(rt: *JSRuntime, value: u8) !*string.String {
    if (rt.strings.percent_hex.get(value)) |cached| return cached;
    return createPercentHex(rt, value);
}

noinline fn createPercentHex(rt: *JSRuntime, value: u8) !*string.String {
    const entry = try rt.strings.percent_hex.slot(rt, value);
    const bytes: [3]u8 = .{
        '%',
        unicode.asciiUpperHexDigitChar(value >> 4),
        unicode.asciiUpperHexDigitChar(value & 0x0f),
    };
    const created = try string.String.createAscii(rt, &bytes);
    entry.* = created;
    return created;
}

test "byte string caches allocate only used groups and trace their entries" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    for ([_]u8{ 0, 31, 32, 255 }) |key| {
        _ = try singleByte(rt, key);
        _ = try smallInt(rt, key);
        _ = try percentHex(rt, key);
    }
    _ = try rt.collectFull();
    for (rt.strings.single_byte.groups, rt.strings.small_int.groups, rt.strings.percent_hex.groups, 0..) |single, number, percent, index| {
        const used = index == 0 or index == 1 or index == 7;
        try std.testing.expectEqual(used, single != null);
        try std.testing.expectEqual(used, number != null);
        try std.testing.expectEqual(used, percent != null);
    }
    try std.testing.expectEqual(@as(u16, 255), cachedSingleByte(rt, 255).?.codeUnitAt(0));
    try std.testing.expectEqualStrings("32", rt.strings.small_int.get(32).?.latin1());
    try std.testing.expectEqualStrings("%1F", rt.strings.percent_hex.get(31).?.latin1());
}
