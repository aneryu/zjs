//! Primitive conversion, arithmetic/comparison, BigInt, and string-value kernels.
//!
//! Inputs are borrowed value snapshots; legacy `Owned` names do not transfer
//! tracing ownership. String addition roots its operands through allocation.
//! Temporary BigInts, UTF buffers, and formatting storage are released in this
//! module. Realm-aware coercion remains in exec callers, while bare-runtime
//! string policy delegates to core. QuickJS coordinates include
//! `JS_ToNumberHintFree`, `JS_StringToBigInt` and `JS_ToCStringLen2`.

const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const dtoa = @import("../libs/number_format.zig");
const bignum = @import("../libs/bigint.zig");
const unicode_lib = @import("../libs/unicode.zig");
const std = @import("std");

const AppendStringError = core.value_string.AppendStringError;

/// `args[index]`, or `undefined` when the argument was not passed.
pub inline fn argOrUndefined(args: []const core.JSValue, index: usize) core.JSValue {
    return if (index < args.len) args[index] else core.JSValue.undefinedValue();
}

pub fn binary(rt: *core.JSRuntime, op: u8, a: core.JSValue, b: core.JSValue) !core.JSValue {
    if (op == bytecode.opcode.op.add and (a.isString() or b.isString())) return stringAdd(rt, a, b);
    if (a.is(.symbol) or b.is(.symbol)) return error.SymbolToNumber;
    if (a.isBigInt() or b.isBigInt()) {
        if (!a.isBigInt() or !b.isBigInt()) return error.BigIntToNumber;
        return binaryBigInt(rt, op, a, b);
    }
    if (op == bytecode.opcode.op.shl or op == bytecode.opcode.op.sar or op == bytecode.opcode.op.shr or
        op == bytecode.opcode.op.@"and" or op == bytecode.opcode.op.xor or op == bytecode.opcode.op.@"or")
    {
        const lhs = try toInt32(rt, a);
        const rhs = try toInt32(rt, b);
        if (op == bytecode.opcode.op.shr) {
            const out = @as(u32, @bitCast(lhs)) >> @intCast(rhs & 31);
            return numberToValue(@floatFromInt(out));
        }
        const out = switch (op) {
            bytecode.opcode.op.shl => lhs << @intCast(rhs & 31),
            bytecode.opcode.op.sar => lhs >> @intCast(rhs & 31),
            bytecode.opcode.op.@"and" => lhs & rhs,
            bytecode.opcode.op.xor => lhs ^ rhs,
            bytecode.opcode.op.@"or" => lhs | rhs,
            else => unreachable,
        };
        return core.JSValue.int32(out);
    }
    // Every remaining production binop is arithmetic.
    return binaryNumber(rt, op, a, b);
}

pub fn compare(rt: *core.JSRuntime, op: u8, a: core.JSValue, b: core.JSValue) !core.JSValue {
    if (a.isString() and b.isString()) {
        const cmp: i32 = core.string.compareStringValues(a, b) orelse return error.TypeError;
        const out = switch (op) {
            bytecode.opcode.op.lt => cmp < 0,
            bytecode.opcode.op.lte => cmp <= 0,
            bytecode.opcode.op.gt => cmp > 0,
            bytecode.opcode.op.gte => cmp >= 0,
            else => false,
        };
        return core.JSValue.boolean(out);
    }
    if (a.isBigInt() or b.isBigInt()) {
        const cmp = try compareBigIntRelational(rt, a, b) orelse return core.JSValue.boolean(false);
        const out = switch (op) {
            bytecode.opcode.op.lt => cmp == .lt,
            bytecode.opcode.op.lte => cmp == .lt or cmp == .eq,
            bytecode.opcode.op.gt => cmp == .gt,
            bytecode.opcode.op.gte => cmp == .gt or cmp == .eq,
            else => unreachable,
        };
        return core.JSValue.boolean(out);
    }
    const lhs = if (numberValue(a)) |number| number else try primitiveToNumber(rt, a);
    const rhs = if (numberValue(b)) |number| number else try primitiveToNumber(rt, b);
    const out = switch (op) {
        bytecode.opcode.op.lt => lhs < rhs,
        bytecode.opcode.op.lte => lhs <= rhs,
        bytecode.opcode.op.gt => lhs > rhs,
        bytecode.opcode.op.gte => lhs >= rhs,
        else => false,
    };
    return core.JSValue.boolean(out);
}

fn compareBigIntRelational(rt: *core.JSRuntime, a: core.JSValue, b: core.JSValue) !?std.math.Order {
    if (a.isBigInt() and b.isBigInt()) {
        return compareBigIntValues(a, b) orelse error.TypeError;
    }
    if (a.isBigInt()) return compareBigIntToNonBigInt(rt, a, b);
    const order = try compareBigIntToNonBigInt(rt, b, a) orelse return null;
    return reverseOrder(order);
}

fn compareBigIntToNonBigInt(rt: *core.JSRuntime, bigint_value: core.JSValue, other: core.JSValue) !?std.math.Order {
    if (other.isString()) {
        var parsed = parseStringToBigInt(rt, other) catch return null;
        defer parsed.deinit();
        var lhs = try core.value_format.BigIntView.init(rt.nativeAllocator(), bigint_value);
        defer lhs.deinit();
        return lhs.int.compare(parsed);
    }
    if (numberValue(other)) |number| return try compareBigIntToNumber(rt, bigint_value, number);
    if (other.as(.boolean)) |bool_value| {
        var rhs = try bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), if (bool_value) 1 else 0);
        defer rhs.deinit();
        var lhs = try core.value_format.BigIntView.init(rt.nativeAllocator(), bigint_value);
        defer lhs.deinit();
        return lhs.int.compare(rhs);
    }
    if (other.is(.null_value)) {
        const zero = bignum.BigInt{ .allocator = rt.nativeAllocator() };
        var lhs = try core.value_format.BigIntView.init(rt.nativeAllocator(), bigint_value);
        defer lhs.deinit();
        return lhs.int.compare(zero);
    }
    if (other.is(.undefined_value)) return null;
    return error.TypeError;
}

pub fn parseStringToBigInt(rt: *core.JSRuntime, value: core.JSValue) !bignum.BigInt {
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(rt.nativeAllocator());
    try appendRawString(rt, &buffer, value);
    // qjs JS_StringToBigInt skips the full JS whitespace set
    // via skip_spaces — the same trimmer ToNumber uses.
    const trimmed = core.value_format.trimJsWhitespace(buffer.items);
    if (trimmed.len == 0) return bignum.BigInt{ .allocator = rt.nativeAllocator() };
    return bignum.parseAutoAlloc(rt.nativeAllocator(), trimmed, rt);
}

fn compareBigIntToNumber(rt: *core.JSRuntime, bigint_value: core.JSValue, number: f64) !?std.math.Order {
    if (std.math.isNan(number)) return null;
    if (std.math.isPositiveInf(number)) return .lt;
    if (std.math.isNegativeInf(number)) return .gt;

    var rhs = try truncatedFiniteNumberToBigInt(rt.nativeAllocator(), number);
    defer rhs.deinit();
    var lhs = try core.value_format.BigIntView.init(rt.nativeAllocator(), bigint_value);
    defer lhs.deinit();
    const order = lhs.int.compare(rhs);
    if (order != .eq) return order;
    if (@trunc(number) == number) return .eq;
    return if (number > 0) .lt else .gt;
}

pub fn bigIntEqualsNumber(rt: *core.JSRuntime, bigint_value: core.JSValue, number: f64) !bool {
    const order = try compareBigIntToNumber(rt, bigint_value, number) orelse return false;
    return order == .eq;
}

fn truncatedFiniteNumberToBigInt(allocator: std.mem.Allocator, number: f64) !bignum.BigInt {
    const bits: u64 = @bitCast(number);
    const exp_bits: u11 = @intCast((bits >> 52) & 0x7ff);
    const frac = bits & ((@as(u64, 1) << 52) - 1);
    const negative = (bits >> 63) != 0;
    if (exp_bits == 0 and frac == 0) return .{ .allocator = allocator };

    const exponent: i32 = if (exp_bits == 0) -1022 else @as(i32, exp_bits) - 1023;
    const significand: u64 = if (exp_bits == 0) frac else ((@as(u64, 1) << 52) | frac);
    const shift = exponent - 52;

    var out = if (shift >= 0) blk: {
        var base = try bignum.BigInt.fromIntAlloc(allocator, significand);
        defer base.deinit();
        break :blk try base.shl(allocator, @intCast(shift));
    } else blk: {
        const rshift: u32 = @intCast(-shift);
        const int_part: u64 = if (rshift >= 64) 0 else significand >> @intCast(rshift);
        break :blk try bignum.BigInt.fromIntAlloc(allocator, int_part);
    };
    out.negative = negative and !out.isZero();
    return out;
}

pub fn integerNumberToBigIntValue(rt: *core.JSRuntime, number: f64) !core.JSValue {
    if (!std.math.isFinite(number)) return error.NonFiniteToBigInt;
    if (@trunc(number) != number) return error.NonIntegerToBigInt;
    var bigint = try truncatedFiniteNumberToBigInt(rt.nativeAllocator(), number);
    defer bigint.deinit();
    return createBigIntValue(rt, bigint);
}

fn reverseOrder(order: std.math.Order) std.math.Order {
    return switch (order) {
        .lt => .gt,
        .eq => .eq,
        .gt => .lt,
    };
}

pub fn strictEqual(a: core.JSValue, b: core.JSValue) core.JSValue {
    return core.JSValue.boolean(valuesEqual(a, b));
}

pub fn strictNotEqual(a: core.JSValue, b: core.JSValue) core.JSValue {
    return core.JSValue.boolean(!valuesEqual(a, b));
}

pub fn length(value: core.JSValue) !core.JSValue {
    if (value.isString()) {
        // Rope-aware: read the length off the (possibly unmaterialized) string
        // WITHOUT flattening. qjs stores the length in the rope node
        // (`JSStringRope.len`), so `.length` is O(1); flattening here would turn
        // an `s = s + x; s.length` accumulator loop into O(n) per iteration.
        const string_len = core.string.stringValueLen(value);
        if (string_len <= std.math.maxInt(i32)) return core.JSValue.int32(@intCast(string_len));
        return core.JSValue.float64(@floatFromInt(string_len));
    }
    if (value.is(.object)) {
        const header = value.refHeader() orelse return error.TypeError;
        const object_value = core.Object.fromHeader(header);
        if (object_value.isArray()) {
            if (object_value.arrayLength() <= @as(u32, @intCast(std.math.maxInt(i32)))) {
                return core.JSValue.int32(@intCast(object_value.arrayLength()));
            }
            return core.JSValue.float64(@floatFromInt(object_value.arrayLength()));
        }
        const length_value = try object_value.getProperty(core.atom.ids.length);
        if (!length_value.is(.undefined_value)) return length_value;
        return core.JSValue.undefinedValue();
    }
    if (value.is(.null_value) or value.is(.undefined_value)) return error.TypeError;
    return core.JSValue.undefinedValue();
}

pub fn unary(rt: *core.JSRuntime, op: u8, value: core.JSValue) !core.JSValue {
    if (op == bytecode.opcode.op.not and !value.isBigInt()) {
        return core.JSValue.int32(~try toInt32(rt, value));
    }
    if (value.as(.float64)) |float_value| {
        const out = switch (op) {
            bytecode.opcode.op.neg => -float_value,
            bytecode.opcode.op.to_number => float_value,
            bytecode.opcode.op.dec, bytecode.opcode.op.post_dec => float_value - 1,
            bytecode.opcode.op.inc, bytecode.opcode.op.post_inc => float_value + 1,
            else => unreachable,
        };
        return numberToValue(out);
    }
    if (value.isBigInt()) {
        if (op == bytecode.opcode.op.to_number) return error.BigIntUnaryPlus;
        if (value.as(.short_big_int)) |short| {
            if (shortBigIntUnary(op, short)) |out| return out;
        }
        // A heap operand (every caller keeps it in a published stack slot):
        // negation is the same limbs under the other sign, and a step by one
        // is the binary add or subtract of a short 1. The general path
        // below clones the operand into a malloc'd block first.
        if (heapBigInt(value)) |big| {
            switch (op) {
                bytecode.opcode.op.neg => return bigIntFromStackLimbs(rt, big.limbs(), !big.negative()),
                bytecode.opcode.op.inc, bytecode.opcode.op.post_inc => return binaryBigInt(rt, bytecode.opcode.op.add, value, core.JSValue.shortBigInt(1)),
                bytecode.opcode.op.dec, bytecode.opcode.op.post_dec => return binaryBigInt(rt, bytecode.opcode.op.sub, value, core.JSValue.shortBigInt(1)),
                else => {},
            }
        }
        var out = try cloneBigIntValue(rt, value);
        defer out.deinit();
        switch (op) {
            bytecode.opcode.op.neg => out.negative = !out.negative and !out.isZero(),
            bytecode.opcode.op.dec, bytecode.opcode.op.post_dec => {
                var one = try bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), 1);
                defer one.deinit();
                var next = try bignum.subAlloc(rt.nativeAllocator(), out, one);
                defer next.deinit();
                return createBigIntValue(rt, next);
            },
            bytecode.opcode.op.inc, bytecode.opcode.op.post_inc => {
                var one = try bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), 1);
                defer one.deinit();
                var next = try bignum.addAlloc(rt.nativeAllocator(), out, one);
                defer next.deinit();
                return createBigIntValue(rt, next);
            },
            bytecode.opcode.op.not => {
                var next = try out.bitNot(rt.nativeAllocator());
                defer next.deinit();
                return createBigIntValue(rt, next);
            },
            else => unreachable,
        }
        return createBigIntValue(rt, out);
    }
    if (op == bytecode.opcode.op.neg or op == bytecode.opcode.op.to_number or
        op == bytecode.opcode.op.dec or op == bytecode.opcode.op.post_dec or
        op == bytecode.opcode.op.inc or op == bytecode.opcode.op.post_inc)
    {
        const number_value = try toNumberValue(rt, value);
        const number = numberValue(number_value) orelse return error.TypeError;
        const out = switch (op) {
            bytecode.opcode.op.neg => -number,
            bytecode.opcode.op.to_number => number,
            bytecode.opcode.op.dec, bytecode.opcode.op.post_dec => number - 1,
            bytecode.opcode.op.inc, bytecode.opcode.op.post_inc => number + 1,
            else => unreachable,
        };
        return numberToValue(out);
    }
    // `not` returned above; every other production unary op is in the arm above.
    unreachable;
}

pub fn toStringValue(rt: *core.JSRuntime, value: core.JSValue) !core.JSValue {
    if (try primitiveToStringValueFast(rt, value)) |fast| return fast;
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(rt.nativeAllocator());
    try appendValueString(rt, &buffer, value);
    return createStringValue(rt, buffer.items);
}

fn primitiveToStringValueFast(rt: *core.JSRuntime, value: core.JSValue) !?core.JSValue {
    if (value.isString()) return value;
    if (value.as(.int)) |int_value| {
        if (int_value >= 0 and int_value < 256) {
            const cached = try rt.smallIntString(@intCast(int_value));
            return cached.value();
        }
        var int_buf: [32]u8 = undefined;
        return try createAsciiStringValue(rt, dtoa.formatInt32(&int_buf, int_value));
    }
    if (value.as(.float64)) |float_value| {
        if (std.math.isNan(float_value)) return try createAsciiStringValue(rt, "NaN");
        if (std.math.isPositiveInf(float_value)) return try createAsciiStringValue(rt, "Infinity");
        if (std.math.isNegativeInf(float_value)) return try createAsciiStringValue(rt, "-Infinity");
        if (std.math.isNegativeZero(float_value)) return try createAsciiStringValue(rt, "0");
        var float_buf: [64]u8 = undefined;
        return try createAsciiStringValue(rt, formatFiniteNumberAssumeCapacity(&float_buf, float_value));
    }
    if (value.as(.short_big_int)) |bigint_value| {
        var bigint_buf: [32]u8 = undefined;
        return try createAsciiStringValue(rt, dtoa.formatInt64(&bigint_buf, bigint_value));
    }
    if (value.as(.boolean)) |bool_value| {
        return try createAsciiStringValue(rt, if (bool_value) "true" else "false");
    }
    if (value.is(.undefined_value)) return try createAsciiStringValue(rt, "undefined");
    if (value.is(.null_value)) return try createAsciiStringValue(rt, "null");
    return null;
}

fn fastStringToInt32(bytes: []const u8) ?i32 {
    if (bytes.len == 0 or bytes.len > 10) return null;
    var res: i64 = 0;
    for (bytes) |ch| {
        if (ch < '0' or ch > '9') return null;
        res = res * 10 + @as(i64, ch - '0');
    }
    if (res > std.math.maxInt(i32)) return null;
    return @intCast(res);
}

pub fn toNumberValue(rt: *core.JSRuntime, value: core.JSValue) !core.JSValue {
    if (value.is(.symbol)) return error.SymbolToNumber;
    // qjs JS_ToNumberHintFree: the BIG_INT/SHORT_BIG_INT
    // arm throws TypeError "cannot convert bigint to number" under the plain
    // ToNumber hint; only ToNumeric passes bigints through. Callers that need
    // ToNumeric semantics convert via bigIntToNumber before calling.
    if (value.isBigInt()) return error.BigIntToNumber;
    if (numberValue(value)) |number| return numberToValue(number);
    if (value.as(.boolean)) |bool_value| return core.JSValue.int32(if (bool_value) 1 else 0);
    if (value.is(.null_value)) return core.JSValue.int32(0);
    if (value.isString()) {
        // Flat Latin1 keeps its direct parser fast path. Other string forms
        // stream into native UTF-8 storage without materialization or GC.
        if (core.string.asFlat(value)) |str| switch (str.resolveData()) {
            .latin1 => |bytes| {
                if (fastStringToInt32(bytes)) |val| return core.JSValue.int32(val);
                // Latin1 0x80-0xFF are single code points, not UTF-8 lead bytes
                // (qjs skip_spaces qjs:11230 classifies by code point after ToCString).
                return numberToValue(core.value_format.parseJsNumberLatin1(bytes));
            },
            .utf16 => {},
        };
        var bytes = std.ArrayList(u8).empty;
        defer bytes.deinit(rt.nativeAllocator());
        try appendRawString(rt, &bytes, value);
        return numberToValue(parseJsNumber(bytes.items));
    }
    return core.JSValue.float64(std.math.nan(f64));
}

pub fn asN(rt: *core.JSRuntime, bits_value: core.JSValue, bigint_value: core.JSValue, unsigned: bool) !core.JSValue {
    if (bits_value.isBigInt()) return error.BigIntToNumber;
    if (bits_value.is(.symbol)) return error.SymbolToNumber;
    const bits_number = try primitiveToNumber(rt, bits_value);
    const truncated = @trunc(bits_number);
    // ToIndex(bits).
    if (!(truncated >= 0 and truncated <= 9007199254740991.0)) return error.InvalidArrayIndex;
    const bits: usize = @intFromFloat(truncated);
    // A BigInt read in place: one that already fits is its own answer (a
    // BigInt has no identity to copy), and a non-negative one wrapped to at
    // most four limbs is a masked copy of its low limbs. The general path
    // below clones the operand into a malloc'd block before it looks.
    if (bigint_value.isBigInt() and bits != 0) {
        var scratch: [2]bignum.Limb = undefined;
        if (core.bigint.BigInt.partsFromValue(bigint_value, &scratch)) |x| {
            const limbs = x.limbs;
            const bit_length: usize = if (limbs.len == 0) 0 else (limbs.len - 1) * 64 + (64 - @as(usize, @clz(limbs[limbs.len - 1])));
            const fits = if (unsigned) !x.negative and bit_length <= bits else bit_length < bits;
            if (fits) return bigint_value;
            if (unsigned and !x.negative and bits <= 4 * 64) {
                var low: [4]bignum.Limb = undefined;
                const words = (bits + 63) / 64;
                std.debug.assert(limbs.len >= words);
                for (0..words) |index| low[index] = limbs[index];
                const top_bits = bits - (words - 1) * 64;
                if (top_bits < 64) low[words - 1] &= (@as(bignum.Limb, 1) << @intCast(top_bits)) - 1;
                return bigIntFromStackLimbs(rt, low[0..words], false);
            }
        }
    }
    var input = try toBigIntValue(rt, bigint_value);
    defer input.deinit();
    if (bits == 0) return createBigIntI128(rt, 0);

    const input_bit_length = input.bitLengthAbs();
    if (unsigned) {
        if (!input.negative and input_bit_length <= bits) return createBigIntValue(rt, input);
    } else if (input_bit_length < bits) {
        return createBigIntValue(rt, input);
    }

    var reduced = try input.modPowerOfTwo(rt.nativeAllocator(), bits);
    defer reduced.deinit();
    if (!unsigned and reduced.testBit(bits - 1)) {
        var modulus = try bignum.pow2(rt.nativeAllocator(), bits);
        defer modulus.deinit();
        var signed = try bignum.subAlloc(rt.nativeAllocator(), reduced, modulus);
        defer signed.deinit();
        return createBigIntValue(rt, signed);
    }
    return createBigIntValue(rt, reduced);
}

pub fn numberToValue(value: f64) core.JSValue {
    if (value >= -2147483648 and value <= 2147483647) {
        const int_val: i32 = @intFromFloat(value);
        if (@as(f64, @floatFromInt(int_val)) == value and !std.math.isNegativeZero(value)) {
            return core.JSValue.int32(int_val);
        }
    }
    return core.JSValue.float64(value);
}

/// `createStringValue` for host bytes that need not be UTF-8 (a file path):
/// ill-formed sequences become U+FFFD instead of failing.
pub fn createStringValueLossy(rt: *core.JSRuntime, bytes: []const u8) !core.JSValue {
    return createStringValue(rt, bytes) catch |err| switch (err) {
        error.InvalidUtf8 => {
            const replaced = try std.fmt.allocPrint(rt.nativeAllocator(), "{f}", .{std.unicode.fmtUtf8(bytes)});
            defer rt.nativeAllocator().free(replaced);
            return createStringValue(rt, replaced);
        },
        else => |other| return other,
    };
}

/// Mint a string value from bytes (cached empty string, ASCII, or UTF-8).
/// `noinline` so the many callers share one copy.
pub noinline fn createStringValue(rt: *core.JSRuntime, bytes: []const u8) !core.JSValue {
    if (bytes.len == 0) {
        const cached = try rt.emptyString();
        return cached.value();
    }
    const str = if (core.string.isAsciiBytes(bytes))
        try core.string.String.createAscii(rt, bytes)
    else
        try core.string.String.createUtf8(rt, bytes);
    return str.value();
}

fn createAsciiStringValue(rt: *core.JSRuntime, bytes: []const u8) !core.JSValue {
    if (bytes.len == 0) {
        const cached = try rt.emptyString();
        return cached.value();
    }
    return (try core.string.String.createAscii(rt, bytes)).value();
}

test "createStringValue leftover noinline shares empty and ascii mint" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const empty = try createStringValue(rt, "");
    const cached = try rt.emptyString();
    try std.testing.expect(empty.asStringBodyRaw().? == cached);

    const again = try createStringValue(rt, "");
    try std.testing.expect(again.asStringBodyRaw().? == cached);

    const ascii = try createStringValue(rt, "abc");
    try std.testing.expect(ascii.asStringBody().?.eqlBytes("abc"));

    const utf8_bytes = "\xc3\xa9";
    const utf8 = try createStringValue(rt, utf8_bytes);
    const expected_utf8 = try core.string.String.createUtf8(rt, utf8_bytes);
    try std.testing.expect(utf8.asStringBody().?.eqlString(expected_utf8));
}

pub fn createBigIntI128(rt: *core.JSRuntime, value: i128) !core.JSValue {
    if (core.JSValue.shortBigIntFits(value)) {
        return core.JSValue.shortBigInt(@intCast(value));
    }
    const big = try core.bigint.BigInt.create(rt, value);
    return big.valueRef();
}

fn createBigIntOwned(rt: *core.JSRuntime, value: bignum.BigInt) !core.JSValue {
    var owned = value;
    errdefer owned.deinit();
    if (owned.toI64()) |val| {
        if (core.JSValue.shortBigIntFits(val)) {
            owned.deinit();
            return core.JSValue.shortBigInt(val);
        }
    }
    // Operator results of ordinary size become one inline cell; only very
    // long values keep the library's allocation as external storage rather
    // than copy it.
    if (owned.limbs.len <= inline_bigint_result_limbs) {
        const big = try core.bigint.BigInt.createInlineFromLimbs(rt, owned.limbs, owned.negative);
        owned.deinit();
        return big.valueRef();
    }
    const big = try core.bigint.BigInt.createFromOwned(rt, owned);
    return big.valueRef();
}

/// Largest operator result copied into an inline cell (4096 bits).
const inline_bigint_result_limbs = 64;

pub fn createBigIntValue(rt: *core.JSRuntime, value: bignum.BigInt) !core.JSValue {
    if (value.toI64()) |val| {
        if (core.JSValue.shortBigIntFits(val)) {
            return core.JSValue.shortBigInt(val);
        }
    }
    const big = try core.bigint.BigInt.createFromBigInt(rt, value);
    return big.valueRef();
}

pub const numberValue = core.number.numberValue;

/// qjs `js_bigint_to_float64`: one correctly rounded conversion from the
/// limbs, no decimal round trip.
pub fn bigIntToNumber(rt: *core.JSRuntime, value: core.JSValue) !f64 {
    if (value.as(.short_big_int)) |short| return @floatFromInt(short);
    var bigint = try core.value_format.BigIntView.init(rt.nativeAllocator(), value);
    defer bigint.deinit();
    return bigint.int.toFloat64();
}

pub const primitiveToNumber = core.typed_array.primitiveToNumber;
pub const toIndexUsize = core.typed_array.toIndexUsize;

pub fn toBigIntValue(rt: *core.JSRuntime, value: core.JSValue) !bignum.BigInt {
    if (value.isBigInt()) return cloneBigIntValue(rt, value);
    if (value.isNumber()) return error.CannotConvertToBigInt;
    if (value.as(.boolean)) |bool_value| return bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), if (bool_value) 1 else 0);

    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(rt.nativeAllocator());
    if (value.isString() or value.is(.object)) {
        try appendValueString(rt, &buffer, value);
        // qjs JS_StringToBigInt + skip_spaces.
        const trimmed = core.value_format.trimJsWhitespace(buffer.items);
        if (trimmed.len == 0) return bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), 0);
        return bignum.parseAutoAlloc(rt.nativeAllocator(), trimmed, rt) catch |err| switch (err) {
            // qjs js_atobigint throws its RangeError through js_atof rather
            // than folding it into the bad-literal SyntaxError.
            error.BigIntTooLarge => error.BigIntTooLarge,
            error.OutOfMemory => error.OutOfMemory,
            error.Interrupted => error.Interrupted,
            error.InvalidBigInt => error.SyntaxError,
        };
    }
    return error.CannotConvertToBigInt;
}

test "string boundary numeric conversion reads ropes without materialization" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = core.runtime.ExactValueRoots(3){};
    try roots.activate(rt);
    defer roots.deactivate();
    const left = try roots.ref(0);
    const right = try roots.ref(1);
    const input = try roots.ref(2);
    const cases = [_]struct { units: []const u16, expected: f64 }{
        .{ .units = &.{}, .expected = 0 },
        .{ .units = &.{ '4', '2' }, .expected = 42 },
        .{ .units = &.{ 0xa0, '-', '0', 0x2028 }, .expected = -0.0 },
        .{ .units = &.{ 0xfeff, '1', '.', '2', '5', 'e', '2', 0x2000 }, .expected = 125 },
        .{ .units = &.{ '0', 'x', 'f', 'f' }, .expected = 255 },
        .{ .units = &.{ '0', 'b', '1', '0' }, .expected = 2 },
        .{ .units = &.{ '-', 'I', 'n', 'f', 'i', 'n', 'i', 't', 'y' }, .expected = -std.math.inf(f64) },
        .{ .units = &.{ '1', '2', 'x' }, .expected = std.math.nan(f64) },
        .{ .units = &.{ 0xd800, 0xdc00 }, .expected = std.math.nan(f64) },
        .{ .units = &.{0xd800}, .expected = std.math.nan(f64) },
    };
    for (cases) |case| {
        const split = case.units.len / 2;
        try left.set(rt, (try core.string.String.createUtf16(rt, case.units[0..split])).value());
        try right.set(rt, (try core.string.String.createUtf16(rt, case.units[split..])).value());
        const rope = try core.string.String.createRope(rt, try left.get(rt), try right.get(rt));
        try input.set(rt, rope.value());
        const epoch = rt.gc.collection_epoch;
        rt.setMemoryLimit(0);
        defer rt.setMemoryLimit(null);
        const number = numberValue(try toNumberValue(rt, try input.get(rt))).?;
        rt.setMemoryLimit(null);
        if (std.math.isNan(case.expected)) {
            try std.testing.expect(std.math.isNan(number));
        } else try std.testing.expectEqual(@as(u64, @bitCast(case.expected)), @as(u64, @bitCast(number)));
        try std.testing.expect(!rope.isLinearized());
        try std.testing.expectEqual(epoch, rt.gc.collection_epoch);
    }
    try left.set(rt, (try core.string.String.createAscii(rt, "123456789012345")).value());
    try right.set(rt, (try core.string.String.createAscii(rt, "678901234567890")).value());
    const rope = try core.string.String.createRope(rt, try left.get(rt), try right.get(rt));
    try input.set(rt, rope.value());
    rt.setMemoryLimit(0);
    defer rt.setMemoryLimit(null);
    var bigint = try toBigIntValue(rt, try input.get(rt));
    defer bigint.deinit();
    const decimal = try bigint.formatBase10Alloc(rt.nativeAllocator(), null);
    defer rt.nativeAllocator().free(decimal);
    try std.testing.expectEqualStrings("123456789012345678901234567890", decimal);
    try std.testing.expect(!rope.isLinearized());
    rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, toNumberValue(rt, try input.get(rt)));
    try std.testing.expect(!rope.isLinearized());
}

test "string boundary BigInt conversion preserves allocation failures" {
    var failed: usize = 0;
    var succeeded = false;
    for (0..64) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const rt = try core.JSRuntime.create(failing.allocator(), .{});
        defer rt.destroy();
        const value = (try core.string.String.createAscii(rt, "123456789012345678901234567890123456789012345678901234567890")).value();
        const native_before = rt.allocation_diagnostics.allocated_bytes;
        const epoch = rt.gc.collection_epoch;
        failing.fail_index = failing.alloc_index + offset;
        const result = toBigIntValue(rt, value);
        failing.fail_index = std.math.maxInt(usize);
        if (result) |big_value| {
            var big = big_value;
            big.deinit();
            succeeded = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failed += 1;
        }
        try std.testing.expectEqual(native_before, rt.allocation_diagnostics.allocated_bytes);
        try std.testing.expectEqual(epoch, rt.gc.collection_epoch);
        if (succeeded) break;
    }
    try std.testing.expect(succeeded and failed >= 2);
}

/// The heap BigInt behind a value, or null for short BigInts and non-BigInts.
inline fn heapBigInt(value: core.JSValue) ?*core.bigint.BigInt {
    if (!value.isBigInt()) return null;
    const header = value.refHeader() orelse return null;
    return @alignCast(@fieldParentPtr("header", header));
}

fn heapBigIntLimbCount(value: core.JSValue) usize {
    return if (heapBigInt(value)) |big| big.limbs().len else 1;
}

fn bigIntFromValueBorrowed(rt: *core.JSRuntime, value: core.JSValue) !bignum.BigInt {
    if (value.as(.short_big_int)) |big_int| return bignum.BigInt.fromIntAlloc(rt.nativeAllocator(), big_int);
    if (value.isBigInt() and value.refHeader() != null) {
        const header = value.refHeader().?;
        const big: *core.bigint.BigInt = @alignCast(@fieldParentPtr("header", header));
        return big.borrowedValue(rt.nativeAllocator());
    }
    return error.TypeError;
}

pub fn isTruthy(value: core.JSValue) bool {
    return core.value_semantics.toBoolean(value);
}

pub fn isFunctionObject(value: core.JSValue) bool {
    const header = value.refHeader() orelse return false;
    if (!value.is(.object)) return false;
    const object = core.Object.fromHeader(header);
    if (object.proxyTarget() != null) return proxyTargetIsFunction(value);
    return object.class_id == core.class.ids.c_function or
        core.class.isBytecodeFunctionClass(object.class_id) or
        object.class_id == core.class.ids.bound_function or
        object.class_id == core.class.ids.c_function_data or
        core.class.isAsyncFunctionResumeClass(object.class_id);
}

fn proxyTargetIsFunction(value: core.JSValue) bool {
    const header = value.refHeader() orelse return false;
    if (!value.is(.object)) return false;
    const object = core.Object.fromHeader(header);
    const target = object.proxyTarget() orelse return false;
    return target.is(.function_bytecode) or isFunctionObject(target);
}

test "function predicate recognizes every bytecode function class" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const class_ids = [_]core.ClassId{
        core.class.ids.bytecode_function,
        core.class.ids.generator_function,
        core.class.ids.async_function,
        core.class.ids.async_generator_function,
    };
    for (class_ids) |class_id| {
        const function_object = try core.Object.create(rt, class_id, null);
        try std.testing.expect(isFunctionObject(function_object.value()));
    }

    const plain_object = try core.Object.create(rt, core.class.ids.object, null);
    try std.testing.expect(!isFunctionObject(plain_object.value()));
}

pub fn atomNameEql(rt: *core.JSRuntime, atom_id: core.Atom, name: []const u8) bool {
    return if (rt.atoms.name(atom_id)) |atom_name| std.mem.eql(u8, atom_name, name) else false;
}

/// Append the UTF-8 (WTF-8 for lone surrogates) encoding of a string value.
/// Mirrors qjs JS_ToCStringLen2: ASCII latin1 is copied
/// as-is, latin1 code points 0x80-0xFF widen to two-byte UTF-8 sequences,
/// and UTF-16 units encode with surrogate-pair combining. The latin1 bytes
/// MUST NOT be appended raw: every consumer treats the buffer as UTF-8
/// (createStringValue re-decode, atom interning, host/FS boundaries), and
/// raw 0x80-0xFF bytes are invalid UTF-8 lead/continuation bytes.
/// Published under this name in the embedding API (`src/root.zig`); the
/// implementation is `core.string.appendValueUtf8`, which the whole tree
/// shares.
pub fn appendRawString(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), value: core.JSValue) !void {
    return core.string.appendValueUtf8(rt, buffer, value);
}

pub fn formatFiniteNumberAssumeCapacity(buffer: []u8, value: f64) []const u8 {
    return core.value_format.formatFiniteNumberAssumeCapacity(buffer, value);
}

/// Operands up to this many limbs add and subtract in a stack buffer.
const stack_bigint_add_limbs = 64;

/// `a + b` / `a - b` for BigInts of ordinary size, computed in a stack
/// buffer: the result is then either a short BigInt or one inline cell, with
/// no library allocation to copy from and free. Null for larger operands.
fn bigIntAddSubWithoutHeapScratch(rt: *core.JSRuntime, subtract: bool, a: core.JSValue, b: core.JSValue) !?core.JSValue {
    var a_scratch: [2]bignum.Limb = undefined;
    var b_scratch: [2]bignum.Limb = undefined;
    const x = core.bigint.BigInt.partsFromValue(a, &a_scratch) orelse return null;
    const y = core.bigint.BigInt.partsFromValue(b, &b_scratch) orelse return null;
    if (x.limbs.len > stack_bigint_add_limbs or y.limbs.len > stack_bigint_add_limbs) return null;
    const y_negative = if (subtract) !y.negative else y.negative;

    var buf: [stack_bigint_add_limbs + 1]bignum.Limb = undefined;
    var len: usize = 0;
    var negative = x.negative;
    if (x.negative == y_negative) {
        // Same sign: magnitudes add.
        const long, const short = if (x.limbs.len >= y.limbs.len) .{ x.limbs, y.limbs } else .{ y.limbs, x.limbs };
        var carry: bignum.Limb = 0;
        for (long, 0..) |limb, i| {
            const addend: bignum.Limb = if (i < short.len) short[i] else 0;
            const s1 = @addWithOverflow(limb, addend);
            const s2 = @addWithOverflow(s1[0], carry);
            buf[i] = s2[0];
            carry = @as(bignum.Limb, s1[1]) + @as(bignum.Limb, s2[1]);
        }
        len = long.len;
        if (carry != 0) {
            buf[len] = carry;
            len += 1;
        }
    } else {
        // Opposite signs: the larger magnitude minus the smaller, with its sign.
        const order = bignum.compareParts(false, x.limbs, false, y.limbs);
        if (order == .eq) return core.JSValue.shortBigInt(0);
        const big, const small = if (order == .gt) .{ x.limbs, y.limbs } else .{ y.limbs, x.limbs };
        negative = if (order == .gt) x.negative else y_negative;
        var borrow: bignum.Limb = 0;
        for (big, 0..) |limb, i| {
            const subtrahend: bignum.Limb = if (i < small.len) small[i] else 0;
            const d1 = @subWithOverflow(limb, subtrahend);
            const d2 = @subWithOverflow(d1[0], borrow);
            buf[i] = d2[0];
            borrow = @as(bignum.Limb, d1[1]) + @as(bignum.Limb, d2[1]);
        }
        std.debug.assert(borrow == 0);
        len = big.len;
        while (len > 0 and buf[len - 1] == 0) len -= 1;
    }
    if (len == 0) return core.JSValue.shortBigInt(0);
    if (len == 1) {
        // The same canonical form `createBigIntOwned` produces: a value in
        // the short range is never a heap BigInt.
        const magnitude: i128 = buf[0];
        const signed: i128 = if (negative) -magnitude else magnitude;
        if (core.JSValue.shortBigIntFits(signed)) return core.JSValue.shortBigInt(@intCast(signed));
    }
    return (try core.bigint.BigInt.createInlineFromLimbs(rt, buf[0..len], negative)).valueRef();
}

/// The canonical value of a computed magnitude: a short BigInt when it fits,
/// else one inline cell holding `limbs`.
fn bigIntFromStackLimbs(rt: *core.JSRuntime, limbs: []const bignum.Limb, negative: bool) !core.JSValue {
    var len = limbs.len;
    while (len > 0 and limbs[len - 1] == 0) len -= 1;
    if (len == 0) return core.JSValue.shortBigInt(0);
    if (len == 1) {
        const magnitude: i128 = limbs[0];
        const signed: i128 = if (negative) -magnitude else magnitude;
        if (core.JSValue.shortBigIntFits(signed)) return core.JSValue.shortBigInt(@intCast(signed));
    }
    return (try core.bigint.BigInt.createInlineFromLimbs(rt, limbs[0..len], negative)).valueRef();
}

/// `a / b` or `a % b` for an `a` of ordinary size and a non-zero `b` of one
/// limb, short or heap (values past the 48-bit short range up to 2^64 are
/// one-limb heap BigInts): BigInt division truncates toward zero and the
/// remainder takes the dividend's sign. One limb by one limb is a native
/// division. Null for anything else (a zero divisor keeps the general path
/// and its RangeError).
fn bigIntDivRemByLimbWithoutHeapScratch(rt: *core.JSRuntime, remainder_only: bool, a: core.JSValue, b: core.JSValue) !?core.JSValue {
    var divisor_scratch: [2]bignum.Limb = undefined;
    const divisor_parts = core.bigint.BigInt.partsFromValue(b, &divisor_scratch) orelse return null;
    if (divisor_parts.limbs.len != 1) return null;
    const divisor = divisor_parts.limbs[0];
    var dividend_scratch: [2]bignum.Limb = undefined;
    const dividend = core.bigint.BigInt.partsFromValue(a, &dividend_scratch) orelse return null;
    const limbs = dividend.limbs;
    if (limbs.len == 0 or limbs.len > inline_bigint_result_limbs) return null;
    var quotient: [inline_bigint_result_limbs]bignum.Limb = undefined;
    const quotient_len = if (limbs[limbs.len - 1] >= divisor) limbs.len else limbs.len - 1;
    const remainder = bignum.divRemAbsByLimb(limbs, divisor, quotient[0..quotient_len]);
    if (remainder_only) {
        const magnitude: i128 = remainder;
        return try createBigIntI128(rt, if (dividend.negative) -magnitude else magnitude);
    }
    return try bigIntFromStackLimbs(rt, quotient[0..quotient_len], dividend.negative != divisor_parts.negative);
}

/// `a << b` / `a >> b` for a short shift count and a result of ordinary
/// size, in a stack buffer (see `bigIntAddSubWithoutHeapScratch`). BigInt
/// `>>` rounds toward negative infinity, so a negative value that loses set
/// bits ends one further from zero. Null for anything else.
fn bigIntShiftWithoutHeapScratch(rt: *core.JSRuntime, right: bool, a: core.JSValue, b: core.JSValue) !?core.JSValue {
    const count_signed = b.as(.short_big_int) orelse return null;
    var a_scratch: [2]bignum.Limb = undefined;
    const x = core.bigint.BigInt.partsFromValue(a, &a_scratch) orelse return null;
    if (x.limbs.len > stack_bigint_add_limbs) return null;
    const effective_right = right != (count_signed < 0);
    const count: u64 = @abs(count_signed);
    const limb_bits = @bitSizeOf(bignum.Limb);
    var buf: [stack_bigint_add_limbs * 2 + 1]bignum.Limb = undefined;
    if (!effective_right) {
        if (x.limbs.len == 0) return core.JSValue.shortBigInt(0);
        const limb_shift = count / limb_bits;
        const bit_shift: u6 = @intCast(count % limb_bits);
        if (x.limbs.len + limb_shift + 1 > buf.len) return null;
        const words: usize = @intCast(limb_shift);
        @memset(buf[0..words], 0);
        var carry: bignum.Limb = 0;
        for (x.limbs, 0..) |limb, i| {
            buf[words + i] = if (bit_shift == 0) limb else (limb << bit_shift) | carry;
            carry = if (bit_shift == 0) 0 else limb >> @intCast(@as(u7, limb_bits) - bit_shift);
        }
        buf[words + x.limbs.len] = carry;
        return try bigIntFromStackLimbs(rt, buf[0 .. words + x.limbs.len + 1], x.negative);
    }
    const limb_shift = count / limb_bits;
    if (limb_shift >= x.limbs.len) return core.JSValue.shortBigInt(if (x.negative) -1 else 0);
    const words: usize = @intCast(limb_shift);
    const bit_shift: u6 = @intCast(count % limb_bits);
    var lost = false;
    for (x.limbs[0..words]) |limb| lost = lost or limb != 0;
    if (bit_shift != 0) lost = lost or (x.limbs[words] & ((@as(bignum.Limb, 1) << bit_shift) - 1)) != 0;
    const out_len = x.limbs.len - words;
    for (0..out_len) |i| {
        const low = x.limbs[words + i];
        const high: bignum.Limb = if (words + i + 1 < x.limbs.len) x.limbs[words + i + 1] else 0;
        buf[i] = if (bit_shift == 0) low else (low >> bit_shift) | (high << @intCast(@as(u7, limb_bits) - bit_shift));
    }
    var len = out_len;
    if (x.negative and lost) {
        // Magnitude + 1 for floor rounding of a negative value.
        var i: usize = 0;
        while (true) : (i += 1) {
            if (i == len) {
                buf[len] = 1;
                len += 1;
                break;
            }
            buf[i] +%= 1;
            if (buf[i] != 0) break;
        }
    }
    return try bigIntFromStackLimbs(rt, buf[0..len], x.negative);
}

/// `&`, `|`, `^` of two non-negative BigInts of ordinary size: on
/// non-negative values the two's-complement operators are the plain limb
/// operations. Negative operands keep the general path.
fn bigIntBitwiseNonNegativeWithoutHeapScratch(rt: *core.JSRuntime, op: u8, a: core.JSValue, b: core.JSValue) !?core.JSValue {
    var a_scratch: [2]bignum.Limb = undefined;
    var b_scratch: [2]bignum.Limb = undefined;
    const x = core.bigint.BigInt.partsFromValue(a, &a_scratch) orelse return null;
    const y = core.bigint.BigInt.partsFromValue(b, &b_scratch) orelse return null;
    if (x.negative or y.negative) return null;
    if (x.limbs.len > stack_bigint_add_limbs or y.limbs.len > stack_bigint_add_limbs) return null;
    var buf: [stack_bigint_add_limbs]bignum.Limb = undefined;
    const len = if (op == bytecode.opcode.op.@"and") @min(x.limbs.len, y.limbs.len) else @max(x.limbs.len, y.limbs.len);
    for (0..len) |i| {
        const l: bignum.Limb = if (i < x.limbs.len) x.limbs[i] else 0;
        const r: bignum.Limb = if (i < y.limbs.len) y.limbs[i] else 0;
        buf[i] = switch (op) {
            bytecode.opcode.op.@"and" => l & r,
            bytecode.opcode.op.@"or" => l | r,
            else => l ^ r,
        };
    }
    return try bigIntFromStackLimbs(rt, buf[0..len], false);
}

pub fn binaryBigInt(rt: *core.JSRuntime, op: u8, a: core.JSValue, b: core.JSValue) !core.JSValue {
    if (a.as(.short_big_int)) |lhs| {
        if (b.as(.short_big_int)) |rhs| {
            if (shortBigIntBinary(op, lhs, rhs)) |out| return out;
        }
    }

    // One dispatch on the operator: each arm runs only its own shortcuts
    // before the general path, instead of every operator testing them all.
    const op_codes = bytecode.opcode.op;
    switch (op) {
        op_codes.add, op_codes.sub => {
            // Add/subtract up to `stack_bigint_add_limbs` limbs computes on the
            // stack and allocates the result once; a short operand reads
            // through scratch.
            if (try bigIntAddSubWithoutHeapScratch(rt, op == op_codes.sub, a, b)) |out| return out;
            // Past that size, a positive short addend still avoids the
            // general path. (qjs adds into a uniquely-referenced heap BigInt
            // in place; a tracer-owned BigInt has no count to prove
            // uniqueness, so every heap add allocates its result.)
            if (op == op_codes.add) {
                if (b.as(.short_big_int)) |rhs| {
                    if (rhs > 0) {
                        if (try addPositiveShortToBigInt(rt, a, @intCast(rhs))) |out| return out;
                    }
                }
                if (a.as(.short_big_int)) |lhs| {
                    if (lhs > 0) {
                        if (try addPositiveShortToBigInt(rt, b, @intCast(lhs))) |out| return out;
                    }
                }
            }
        },
        op_codes.div, op_codes.mod => {
            // A dividend already smaller in magnitude than a heap divisor is
            // its own remainder and has a zero quotient -- modular code
            // reduces values that are mostly in range already, and a BigInt
            // has no identity to copy.
            if (heapBigInt(b)) |divisor| {
                var scratch: [2]bignum.Limb = undefined;
                if (core.bigint.BigInt.partsFromValue(a, &scratch)) |dividend| {
                    if (bignum.compareAbsParts(dividend.limbs, divisor.limbs()) == .lt) {
                        return if (op == op_codes.mod) a else core.JSValue.shortBigInt(0);
                    }
                }
            }
            // Quadratic in the limb count: charge the native interrupt
            // countdown so a loop over large operands polls (contract C8).
            try rt.interrupt.pollNativeBulkWork(heapBigIntLimbCount(a) * heapBigIntLimbCount(b) * @sizeOf(bignum.Limb));
            // Any dividend over a one-limb divisor: one pass of the one-limb
            // kernel into a stack quotient. The remainder is below the
            // divisor, so `%` allocates only past the short range; `/`
            // allocates only a quotient that does not compact to a short BigInt.
            if (try bigIntDivRemByLimbWithoutHeapScratch(rt, op == op_codes.mod, a, b)) |out| return out;
        },
        op_codes.mul => {
            try rt.interrupt.pollNativeBulkWork(heapBigIntLimbCount(a) * heapBigIntLimbCount(b) * @sizeOf(bignum.Limb));
            // Single-allocation multiplication: the wrapper and the product's
            // limbs come from one createWithFam (qjs js_bigint_new's
            // topology). Either operand may already be in inline storage, so
            // a chain of multiplies does not fall back after the first one.
            if (heapBigInt(a)) |lhs_big| {
                if (heapBigInt(b)) |rhs_big| {
                    if (core.bigint.BigInt.mulResultCannotCompactToShort(lhs_big, rhs_big)) {
                        const product = try core.bigint.BigInt.createMulInline(rt, lhs_big, rhs_big);
                        return product.valueRef();
                    }
                }
            }
            // A heap BigInt times a short one: one carry pass into the result
            // cell (qjs mp_mul1). A one-limb heap operand keeps the general
            // path, whose product may compact to a short BigInt.
            const heap_and_short: ?struct { *core.bigint.BigInt, i64 } = if (heapBigInt(a)) |lhs_big|
                (if (b.as(.short_big_int)) |rhs| .{ lhs_big, rhs } else null)
            else if (heapBigInt(b)) |rhs_big|
                (if (a.as(.short_big_int)) |lhs| .{ rhs_big, lhs } else null)
            else
                null;
            if (heap_and_short) |pair| {
                const big, const factor = pair;
                if (factor == 0) return core.JSValue.shortBigInt(0);
                if (big.len >= 2 and big.len < bignum.max_limbs) {
                    const product = try core.bigint.BigInt.createMulLimbInline(rt, big, @abs(factor), factor < 0);
                    return product.valueRef();
                }
            }
            // One limb by one limb, either side short or heap (a value past
            // the 48-bit short range is a one-limb heap BigInt): the product
            // is one native 64x64 multiply, at most two limbs, and may
            // compact to a short BigInt. The general path below would build
            // it in a malloc'd limb block and copy it into the result cell.
            {
                var lhs_scratch: [2]bignum.Limb = undefined;
                var rhs_scratch: [2]bignum.Limb = undefined;
                if (core.bigint.BigInt.partsFromValue(a, &lhs_scratch)) |x| {
                    if (core.bigint.BigInt.partsFromValue(b, &rhs_scratch)) |y| {
                        if (x.limbs.len <= 1 and y.limbs.len <= 1) {
                            if (x.limbs.len == 0 or y.limbs.len == 0) return core.JSValue.shortBigInt(0);
                            const wide = @as(u128, x.limbs[0]) * @as(u128, y.limbs[0]);
                            const product = [2]bignum.Limb{ @truncate(wide), @truncate(wide >> 64) };
                            return try bigIntFromStackLimbs(rt, &product, x.negative != y.negative);
                        }
                    }
                }
            }
        },
        op_codes.pow => {
            try rt.interrupt.pollNativeBulkWork(heapBigIntLimbCount(a) * heapBigIntLimbCount(b) * @sizeOf(bignum.Limb));
            // `x ** 2n` is `x * x`: the same single-allocation product,
            // instead of the library's square plus a copy into the result.
            if (b.as(.short_big_int)) |exponent| {
                if (exponent == 2) {
                    if (heapBigInt(a)) |base_big| {
                        if (core.bigint.BigInt.mulResultCannotCompactToShort(base_big, base_big)) {
                            const product = try core.bigint.BigInt.createMulInline(rt, base_big, base_big);
                            return product.valueRef();
                        }
                    }
                }
            }
        },
        op_codes.shl, op_codes.sar => {
            if (try bigIntShiftWithoutHeapScratch(rt, op == op_codes.sar, a, b)) |out| return out;
        },
        op_codes.@"and", op_codes.@"or", op_codes.xor => {
            if (try bigIntBitwiseNonNegativeWithoutHeapScratch(rt, op, a, b)) |out| return out;
        },
        else => {},
    }

    const lhs = try bigIntFromValueBorrowed(rt, a);
    const lhs_is_owned = a.as(.short_big_int) != null;
    defer if (lhs_is_owned) {
        var owned = lhs;
        owned.deinit();
    };

    const rhs = try bigIntFromValueBorrowed(rt, b);
    const rhs_is_owned = b.as(.short_big_int) != null;
    defer if (rhs_is_owned) {
        var owned = rhs;
        owned.deinit();
    };

    const allocator = rt.nativeAllocator();
    // Division of operands of ordinary size: the quotient and remainder are
    // no longer than the operands, so `createBigIntOwned` copies them into
    // an inline cell and frees the library's result -- let that result live
    // in stack memory (with a heap fallback) instead of a malloc/free pair.
    if ((op == bytecode.opcode.op.div or op == bytecode.opcode.op.mod) and
        lhs.limbs.len <= inline_bigint_result_limbs and rhs.limbs.len <= inline_bigint_result_limbs)
    {
        var stack_memory_buffer: [2048]u8 = undefined;
        var stack_memory: std.heap.BufferFirstAllocator = .init(&stack_memory_buffer, allocator);
        const result_allocator = stack_memory.allocator();
        var lhs_view = lhs;
        lhs_view.allocator = result_allocator;
        var rhs_view = rhs;
        rhs_view.allocator = result_allocator;
        const result = if (op == bytecode.opcode.op.div) try lhs_view.div(rhs_view) else try lhs_view.rem(rhs_view);
        std.debug.assert(result.limbs.len <= inline_bigint_result_limbs);
        return createBigIntOwned(rt, result);
    }
    const out = switch (op) {
        bytecode.opcode.op.mul => try bignum.mulAlloc(allocator, lhs, rhs),
        // Propagate error.DivisionByZero / error.NegativeExponent unchanged so
        // the exception mapping (runtimeErrorInfo) renders qjs's specific
        // RangeError text ("BigInt division by zero" / the negative-exponent
        // message) instead of a bare empty-message RangeError.
        bytecode.opcode.op.div => try lhs.div(rhs),
        bytecode.opcode.op.mod => try lhs.rem(rhs),
        bytecode.opcode.op.add => try bignum.addAlloc(allocator, lhs, rhs),
        bytecode.opcode.op.sub => try bignum.subAlloc(allocator, lhs, rhs),
        bytecode.opcode.op.pow => lhs.pow(rhs, allocator) catch |err| switch (err) {
            error.NegativeExponent => return err,
            // error.BigIntTooLarge propagates: the exception mapping renders it
            // as RangeError "BigInt is too large to allocate" (js_bigint_new
            // quickjs.c).
            else => return err,
        },
        bytecode.opcode.op.@"and" => try lhs.bitwise(rhs, allocator, .@"and"),
        bytecode.opcode.op.xor => try lhs.bitwise(rhs, allocator, .xor),
        bytecode.opcode.op.@"or" => try lhs.bitwise(rhs, allocator, .@"or"),
        bytecode.opcode.op.shl => try shiftBigInt(allocator, lhs, rhs, .left),
        bytecode.opcode.op.sar => try shiftBigInt(allocator, lhs, rhs, .right),
        bytecode.opcode.op.shr => return error.BigIntUnsignedShift,
        else => unreachable,
    };
    return createBigIntOwned(rt, out);
}

fn addPositiveShortToBigInt(rt: *core.JSRuntime, value: core.JSValue, addend: bignum.Limb) !?core.JSValue {
    if (!value.isBigInt()) return null;
    const header = value.refHeader() orelse return null;
    const big: *core.bigint.BigInt = @alignCast(@fieldParentPtr("header", header));
    if (big.negative()) return null;

    var out = try big.borrowedValue(rt.nativeAllocator()).cloneWithAllocator(rt.nativeAllocator());
    errdefer out.deinit();
    try out.addPositiveSmallInPlace(addend);
    return try createBigIntOwned(rt, out);
}

pub fn shortBigIntBinary(op: u8, lhs: i64, rhs: i64) ?core.JSValue {
    return switch (op) {
        bytecode.opcode.op.add => shortBigIntAdd(lhs, rhs),
        bytecode.opcode.op.sub => shortBigIntSub(lhs, rhs),
        bytecode.opcode.op.mul => shortBigIntMul(lhs, rhs),
        // BigInt division truncates toward zero and the remainder takes the
        // dividend's sign: exactly @divTrunc / @rem. A zero divisor (the
        // RangeError) and the one overflowing quotient stay generic.
        bytecode.opcode.op.div => if (rhs == 0 or (rhs == -1 and lhs == std.math.minInt(i64)))
            null
        else
            shortBigIntResult(@divTrunc(lhs, rhs)),
        bytecode.opcode.op.mod => if (rhs == 0) null else core.JSValue.shortBigInt(if (rhs == -1) 0 else @rem(lhs, rhs)),
        bytecode.opcode.op.@"and" => core.JSValue.shortBigInt(lhs & rhs),
        bytecode.opcode.op.xor => core.JSValue.shortBigInt(lhs ^ rhs),
        bytecode.opcode.op.@"or" => core.JSValue.shortBigInt(lhs | rhs),
        // BigInt `<<` multiplies by 2^n and `>>` floors a division by 2^n
        // (BigInt::leftShift / signedRightShift); a negative count shifts the
        // other way. Only a left shift can leave the short range.
        bytecode.opcode.op.shl => if (rhs >= 0) shortBigIntShiftLeft(lhs, rhs) else core.JSValue.shortBigInt(shortBigIntShiftRight(lhs, rhs)),
        bytecode.opcode.op.sar => if (rhs <= 0) shortBigIntShiftLeft(lhs, -%rhs) else core.JSValue.shortBigInt(shortBigIntShiftRight(lhs, -%rhs)),
        else => null,
    };
}

/// `lhs * 2^count` when it stays a short BigInt, else null (the general path
/// widens). `count` is non-negative; minInt negated wraps and is rejected by
/// the range test.
fn shortBigIntShiftLeft(lhs: i64, count: i64) ?core.JSValue {
    if (count < 0 or count >= 63) return if (lhs == 0) core.JSValue.shortBigInt(0) else null;
    const shifted = @shlWithOverflow(lhs, @as(u6, @intCast(count)));
    if (shifted[1] != 0) return null;
    return shortBigIntResult(shifted[0]);
}

/// `floor(lhs / 2^-count)` for a non-positive `count` (an arithmetic shift
/// floors toward negative infinity, as BigInt `>>` does).
fn shortBigIntShiftRight(lhs: i64, count: i64) i64 {
    std.debug.assert(count <= 0);
    if (count <= -63) return if (lhs < 0) -1 else 0;
    return lhs >> @as(u6, @intCast(-count));
}

pub fn shortBigIntUnary(op: u8, value: i64) ?core.JSValue {
    return switch (op) {
        bytecode.opcode.op.neg => shortBigIntSub(0, value),
        bytecode.opcode.op.dec, bytecode.opcode.op.post_dec => shortBigIntSub(value, 1),
        bytecode.opcode.op.inc, bytecode.opcode.op.post_inc => shortBigIntAdd(value, 1),
        bytecode.opcode.op.not => core.JSValue.shortBigInt(~value),
        else => null,
    };
}

fn shortBigIntResult(value: i64) ?core.JSValue {
    if (!core.JSValue.shortBigIntFits(value)) return null;
    return core.JSValue.shortBigInt(value);
}

fn shortBigIntAdd(lhs: i64, rhs: i64) ?core.JSValue {
    const result = @addWithOverflow(lhs, rhs);
    if (result[1] != 0) return null;
    if (!core.JSValue.shortBigIntFits(result[0])) return null;
    return core.JSValue.shortBigInt(result[0]);
}

fn shortBigIntSub(lhs: i64, rhs: i64) ?core.JSValue {
    const result = @subWithOverflow(lhs, rhs);
    if (result[1] != 0) return null;
    if (!core.JSValue.shortBigIntFits(result[0])) return null;
    return core.JSValue.shortBigInt(result[0]);
}

fn shortBigIntMul(lhs: i64, rhs: i64) ?core.JSValue {
    const result = @mulWithOverflow(lhs, rhs);
    if (result[1] != 0) return null;
    if (!core.JSValue.shortBigIntFits(result[0])) return null;
    return core.JSValue.shortBigInt(result[0]);
}

fn binaryNumber(rt: *core.JSRuntime, op: u8, a: core.JSValue, b: core.JSValue) !core.JSValue {
    const lhs = if (numberValue(a)) |number| number else try primitiveToNumber(rt, a);
    const rhs = if (numberValue(b)) |number| number else try primitiveToNumber(rt, b);
    const out = switch (op) {
        bytecode.opcode.op.mul => lhs * rhs,
        bytecode.opcode.op.div => lhs / rhs,
        bytecode.opcode.op.mod => core.number.remainder(lhs, rhs),
        bytecode.opcode.op.add => lhs + rhs,
        bytecode.opcode.op.sub => lhs - rhs,
        bytecode.opcode.op.pow => core.number.exponentiate(lhs, rhs),
        else => unreachable,
    };
    // qjs js_add_slow / js_binary_arith_slow: two JS_TAG_INT operands take the
    // int32 path (normalized result, overflow→float); any float operand goes
    // ToFloat64 + bare __JS_NewFloat64 with NO int32 renormalization. Mirror that
    // so a float-involving result is not silently re-tagged int32.
    if (a.is(.int) and b.is(.int)) return numberToValue(out);
    return core.JSValue.float64(out);
}

fn toInt32(rt: *core.JSRuntime, value: core.JSValue) !i32 {
    return core.number.toInt32(try primitiveToNumber(rt, value));
}

pub fn stringAdd(rt: *core.JSRuntime, a: core.JSValue, b: core.JSValue) !core.JSValue {
    if (a.is(.symbol) or b.is(.symbol)) return error.SymbolToString;
    if (a.isString() and b.is(.int)) {
        return stringAddStringInt(rt, a, b.as(.int).?, .suffix);
    }
    if (a.is(.int) and b.isString()) {
        return stringAddStringInt(rt, b, a.as(.int).?, .prefix);
    }
    if (a.isString() and b.isString()) return stringAddStringsOwned(rt, a, b);
    var values = [_]core.JSValue{ a, b };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(rt.nativeAllocator());
    try appendValueString(rt, &buffer, values[0]);
    try appendValueString(rt, &buffer, values[1]);
    return createStringValue(rt, buffer.items);
}

const StringIntPosition = enum {
    prefix,
    suffix,
};

fn stringAddStringInt(rt: *core.JSRuntime, string_value: core.JSValue, int_value: i32, position: StringIntPosition) !core.JSValue {
    var values = [_]core.JSValue{ string_value, core.JSValue.int32(int_value) };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    // Preserve the tree path, rooting the input through digit allocation.
    if (string_value.ropeBody()) |node| {
        if (node.len == 0) return try toStringValue(rt, core.JSValue.int32(int_value));
        values[1] = try toStringValue(rt, values[1]);
        const left = if (position == .prefix) values[1] else values[0];
        const right = if (position == .prefix) values[0] else values[1];
        return try core.string.String.createBalancedRope(rt, left, right);
    }

    // Callers checked isString() and ropes returned above.
    const string = core.string.asFlat(string_value).?;
    if (string.len() == 0) {
        return try toStringValue(rt, core.JSValue.int32(int_value));
    }

    // Flat Latin-1: digits formatted once, one allocation, two block copies.
    // The string is re-read from its root slot after the allocation.
    if (!string.isWide()) {
        const Fill = struct {
            slot: *const core.JSValue,
            digits: []const u8,
            prefix: bool,
            fn fill(self: @This(), out: []u8) void {
                const bytes = core.string.asFlat(self.slot.*).?.latin1();
                if (self.prefix) {
                    @memcpy(out[0..self.digits.len], self.digits);
                    @memcpy(out[self.digits.len..], bytes);
                } else {
                    @memcpy(out[0..bytes.len], bytes);
                    @memcpy(out[bytes.len..], self.digits);
                }
            }
        };
        var digit_buffer: [12]u8 = undefined;
        const digits = dtoa.formatInt32(&digit_buffer, int_value);
        const result = try core.string.String.createFlatLatin1Filled(rt, string.len() + digits.len, Fill{
            .slot = &values[0],
            .digits = digits,
            .prefix = position == .prefix,
        }, Fill.fill);
        return result.value();
    }

    // Allocate first and read the strings afterward. Int32 digits are written
    // directly into the result; no borrowed bytes span a cache allocation.
    if (position == .prefix) std.mem.swap(core.JSValue, &values[0], &values[1]);
    const result = core.string.String.createConcatParts(rt, &values) catch |err| switch (err) {
        error.ExpectedString => @panic("string/int concat passed an invalid part"),
        else => |other| return other,
    };
    return result.value();
}

/// Direct both-string addition. The legacy Owned spelling does not transfer
/// tracing ownership: inputs are rooted for the operation, results belong to GC.
/// `addStringsOwned` for operands the caller keeps rooted in place (the
/// published VM operand stack): two non-empty flat Latin-1 strings that the
/// flat arm below would concatenate (a short of the tail-buffer seed, b no
/// longer than a short rope leaf), joined without that path's root frames.
/// Null, nothing done, for everything else.
pub fn addShortFlatLatin1InPlace(rt: *core.JSRuntime, parts: *const [2]core.JSValue) !?core.JSValue {
    const a = core.string.asFlat(parts[0]) orelse return null;
    const b = core.string.asFlat(parts[1]) orelse return null;
    if (a.isWide() or b.isWide()) return null;
    const a_len = a.len();
    const b_len = b.len();
    if (a_len == 0 or b_len == 0) return null;
    if (a_len >= core.string.String.tail_buffer_seed_len or b_len > core.string.String.rope_short_len) return null;
    return (try core.string.String.createConcatFlatLatin1(rt, parts)).value();
}

pub fn addStringsOwned(rt: *core.JSRuntime, lhs: core.JSValue, rhs: core.JSValue) !core.JSValue {
    return stringAddStringsOwned(rt, lhs, rhs);
}

/// Consume a known string and append an ASCII literal with one result
/// allocation. Mirrors qjs `JS_ConcatString3(ctx, "", value, suffix)` without
/// first materializing `suffix` as a second JSString.
pub fn appendAsciiSuffixOwned(rt: *core.JSRuntime, value: core.JSValue, suffix: []const u8) !core.JSValue {
    return (try core.string.String.createValueAsciiSuffix(rt, value, suffix)).value();
}

/// The append a loop builds a short string with: two flat Latin-1 strings,
/// the left still below the tail-buffer seed. `stringAddStringsOwned`
/// reaches the same `createConcatFlatLatin1` for it through three more
/// decisions and a second root frame; this is that path alone, small enough
/// to be called straight from `s += "..."`. Null, with nothing done, for
/// every other pair.
pub noinline fn concatShortFlatLatin1(rt: *core.JSRuntime, a: core.JSValue, b: core.JSValue) !?core.JSValue {
    if (a.ropeBody() != null or b.ropeBody() != null) return null;
    const a_string = a.asStringBodyRaw() orelse return null;
    const b_string = b.asStringBodyRaw() orelse return null;
    const a_len = a_string.len();
    const b_len = b_string.len();
    if (a_len == 0 or b_len == 0 or a_len > core.string.String.rope_short2_len or
        a_len >= core.string.String.tail_buffer_seed_len or b_len > core.string.String.rope_short_len) return null;
    const a_bytes = a_string.borrowLatin1() orelse return null;
    // A leading '%' may be a cached percent-escape.
    if (a_bytes[0] == '%' or b_string.borrowLatin1() == null) return null;
    var parts = [_]core.JSValue{ a, b };
    const part_slots: []core.JSValue = &parts;
    const part_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &part_slots }};
    var part_roots = core.runtime.ValueRootFrame{ .slices = &part_slices };
    part_roots.activate(rt);
    defer part_roots.deactivate(rt);
    return (try core.string.String.createConcatFlatLatin1(rt, &parts)).value();
}

/// Root both inputs and any detached children/merged result across allocations.
pub fn stringAddStringsOwned(rt: *core.JSRuntime, a: core.JSValue, b: core.JSValue) !core.JSValue {
    if (try concatShortFlatLatin1(rt, a, b)) |joined| return joined;
    var values = [_]core.JSValue{ a, b, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const b_rope = b.ropeBody();
    if (b_rope == null) {
        const b_string = b.asStringBodyRaw() orelse {
            return error.TypeError;
        };
        const b_len = b_string.len();
        if (b_len == 0) {
            return a;
        }

        const a_rope = a.ropeBody();
        if (a_rope) |node| {
            if (node.len == 0) {
                return b;
            }

            // TGC S2-i: `s` is already a dependent view over a tail buffer,
            // so the append writes only `b`'s units (or, once the right is
            // spent / the buffer full, doubles it). This has to precede the
            // QJS short-right merge below: a view's `right` is an undefined
            // VALUE, which that arm would read.
            if (node.buffer != null) {
                const appended = try core.string.appendTailBufferRope(rt, node, b_string);
                return appended.value();
            }

            if (b_len <= core.string.String.rope_short_len and
                !node.isLinearized())
            {
                if (node.right.asStringBodyRaw()) |right_string| {
                    if (right_string.len() <= core.string.String.rope_short_len) {
                        // Snapshot the prefix before allocation can change
                        // the source node's cached representation.
                        values[2] = node.left;
                        values[3] = try concatFlatStringBodiesOwned(rt, right_string, b_string);
                        return core.string.String.createBalancedRope(rt, values[2], values[3]);
                    }
                }
            }
        } else {
            const a_string = a.asStringBodyRaw() orelse {
                return error.TypeError;
            };
            const a_len = a_string.len();
            if (a_len == 0) {
                return b;
            }
            if (a_len <= core.string.String.rope_short2_len) {
                // TGC S2-i: past the seed length the flat arm below is the
                // quadratic term of `s = s + x`; start a tail buffer instead
                // and pay `a`'s copy exactly once. A long `b` takes the rope
                // below instead (QuickJS's split): seeding would copy both
                // sides where the rope copies neither.
                if (a_len >= core.string.String.tail_buffer_seed_len and
                    b_len <= core.string.String.rope_short_len)
                {
                    const seeded = try core.string.createTailBufferRope(rt, a_string, b_string);
                    return seeded.value();
                }
                if (b_len <= core.string.String.rope_short_len) return concatFlatStringBodiesOwned(rt, a_string, b_string);
            }
        }
    } else {
        const node = b_rope.?;
        if (node.len == 0) {
            return a;
        }
        if (a.ropeBody() == null) {
            const a_string = a.asStringBodyRaw() orelse {
                return error.TypeError;
            };
            if (a_string.len() == 0) {
                return b;
            }
            if (!node.isLinearized()) {
                if (node.left.asStringBodyRaw()) |left_string| {
                    if (left_string.len() <= core.string.String.rope_short_len) {
                        values[2] = node.right;
                        values[3] = try concatFlatStringBodiesOwned(rt, a_string, left_string);
                        return core.string.String.createBalancedRope(rt, values[3], values[2]);
                    }
                }
            }
        }
    }

    return core.string.String.createBalancedRope(rt, values[0], values[1]);
}

fn concatFlatStringBodiesOwned(
    rt: *core.JSRuntime,
    a_string: *core.string.String,
    b_string: *core.string.String,
) !core.JSValue {
    var parts = [_]core.JSValue{ a_string.value(), b_string.value() };
    const slots: []core.JSValue = &parts;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    // The percent probe consumes its borrowed bytes before a cache miss can
    // allocate. General concatenation rederives both operands after allocation.
    if (a_string.borrowLatin1()) |a_bytes| {
        if (b_string.borrowLatin1()) |b_bytes| {
            if (try percentHexConcat(rt, a_bytes, b_bytes)) |result| return result;
            if (a_bytes.len != 0 and b_bytes.len != 0) return (try core.string.String.createConcatFlatLatin1(rt, &parts)).value();
        }
    }
    const result = core.string.String.createConcatParts(rt, &parts) catch |err| switch (err) {
        error.ExpectedString => @panic("flat string concat passed an invalid part"),
        else => |other| return other,
    };
    return result.value();
}

fn percentHexConcat(rt: *core.JSRuntime, a: []const u8, b: []const u8) !?core.JSValue {
    if (a.len == 1 and b.len == 1 and a[0] == '%' and upperHexValue(b[0]) != null) {
        const cached = try rt.recentTwoUnitString('%', b[0]);
        return cached.value();
    }
    if (a.len == 2 and b.len == 1 and a[0] == '%') {
        const high = upperHexValue(a[1]) orelse return null;
        const low = upperHexValue(b[0]) orelse return null;
        const cached = try rt.percentHexString((high << 4) | low);
        return cached.value();
    }
    return null;
}

fn upperHexValue(byte: u8) ?u8 {
    return unicode_lib.asciiUpperHexDigitValueByte(byte);
}

fn shiftBigInt(allocator: std.mem.Allocator, lhs: bignum.BigInt, rhs: bignum.BigInt, direction: enum { left, right }) !bignum.BigInt {
    var shift_value = try rhs.cloneWithAllocator(allocator);
    defer shift_value.deinit();
    const negative_shift = shift_value.negative;
    shift_value.negative = false;
    const effective_right = (direction == .right) != negative_shift;
    const amount = shift_value.toUsize() orelse {
        // Shift counts beyond one limb: qjs saturates the effective right
        // shift to 0/-1 (js_bigint_shr d >= a->len arm) and fails the
        // effective left shift of a nonzero value against JS_BIGINT_MAX_SIZE
        // (js_bigint_shl -> js_bigint_new quickjs.c).
        if (effective_right) return bignum.BigInt.fromIntAlloc(allocator, if (lhs.negative) -1 else 0);
        if (lhs.isZero()) return bignum.BigInt{ .allocator = allocator };
        return error.BigIntTooLarge;
    };
    return switch (direction) {
        .left => if (negative_shift) lhs.shr(allocator, amount) else lhs.shl(allocator, amount),
        .right => if (negative_shift) lhs.shl(allocator, amount) else lhs.shr(allocator, amount),
    };
}

fn parseJsNumber(bytes: []const u8) f64 {
    return core.value_format.parseJsNumber(bytes);
}

fn valuesEqual(a: core.JSValue, b: core.JSValue) bool {
    if (a.isBigInt() and b.isBigInt()) {
        return (compareBigIntValues(a, b) orelse return false) == .eq;
    }
    // IEEE `==` is already false for NaN.
    if (a.isNumber() and b.isNumber()) return numberValue(a).? == numberValue(b).?;
    if (a.as(.boolean)) |ab| {
        if (b.as(.boolean)) |bb| return ab == bb;
    }
    if (a.is(.null_value) or a.is(.undefined_value)) return a.same(b);
    if (a.isString() and b.isString()) {
        return core.string.stringValuesEqual(a, b);
    }
    return a.same(b);
}

const compareBigIntValues = core.value.compareBigIntValues;

pub fn isHTMLDDA(value: core.JSValue) bool {
    return core.value_semantics.isHTMLDDA(value);
}

// Strict equality over runtime values (moved from the VM call runtime).

pub fn valuesStrictEqual(rt: *core.JSRuntime, a: core.JSValue, b: core.JSValue) !bool {
    _ = rt;
    if (a.isNumber() and b.isNumber()) {
        const av = numberValue(a) orelse return false;
        const bv = numberValue(b) orelse return false;
        if (std.math.isNan(av) or std.math.isNan(bv)) return false;
        return av == bv;
    }
    if (a.as(.boolean)) |ab| {
        if (b.as(.boolean)) |bb| return ab == bb;
    }
    if (a.is(.null_value) or a.is(.undefined_value)) return a.same(b);
    if (a.isBigInt() and b.isBigInt()) return a.sameValue(b);
    // Code-unit comparison, rope-aware and allocation-free: the same
    // equality `===` uses in the interpreter.
    if (a.isString() and b.isString()) return core.string.stringValuesEqual(a, b);
    return a.same(b);
}

/// Published under this name for exec callers; the implementation is
/// `core.value_format.cloneBigIntValue`.
pub fn cloneBigIntValue(rt: *core.JSRuntime, value: core.JSValue) !bignum.BigInt {
    return core.value_format.cloneBigIntValue(rt.nativeAllocator(), value);
}

/// This file's policy for the shared bare-runtime ToString owner.
pub fn appendValueString(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), value: core.JSValue) AppendStringError!void {
    return core.value_string.appendValueString(rt, buffer, value, .{ .symbol = .describe });
}

// ----- Primitive coercion -----
// Primitive coercion: ToPrimitive/ToNumber/ToLength/ToUint32 helpers and wrapper extraction.
const frame_mod = @import("frame.zig");
const call_runtime = @import("call_runtime.zig");
const object_ops = @import("object_ops.zig");
const property_ops = @import("property_ops.zig");
const exception_ops = @import("exception_ops.zig");
const callObjectToPrimitiveMethod = object_ops.callObjectToPrimitiveMethod;
const callValueOrBytecodeSyncInternal = call_runtime.callValueOrBytecodeSyncInternalOutlined;
const getValueProperty = object_ops.getValueProperty;
const isCallableValue = call_runtime.isCallableValue;
const objectFromValue = core.value_semantics.objectFromValue;
const throwTypeErrorMessage = exception_ops.throwTypeErrorMessage;
pub inline fn toPrimitiveForAdditionFree(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
) !core.JSValue {
    if (!value.is(.object)) return value;
    return toPrimitiveForAdditionObject(ctx, output, global, value);
}

/// The `Free` suffix is a refcount-era spelling of qjs `JS_ToPrimitiveFree`
/// (it consumed its argument). Under the tracing GC nothing is consumed, so
/// the "borrowing wrapper" is literally the same call; both names stay because
/// each reads correctly at its own VM call sites.
pub const toPrimitiveForAddition = toPrimitiveForAdditionFree;
fn toPrimitiveForAdditionObject(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
) !core.JSValue {
    return toPrimitiveWithHint(ctx, output, global, value, "default", null, null);
}

pub fn toPrimitiveForNumber(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
) !core.JSValue {
    if (!value.is(.object)) return value;
    return toPrimitiveWithHint(ctx, output, global, value, "number", null, null);
}

/// ToPrimitive(value, string): `toString` before `valueOf`.
pub fn toPrimitiveForString(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (!value.is(.object)) return value;
    return toPrimitiveWithHint(ctx, output, global, value, "string", caller_function, caller_frame);
}

fn toPrimitiveWithHint(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    comptime hint: []const u8,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    const symbol_to_primitive = comptime core.atom.predefinedId("Symbol.toPrimitive", .symbol).?;
    // GetMethod(input, @@toPrimitive) on a chain of ordinary objects whose
    // shapes hold no such key is undefined without running any code.
    if (ordinaryChainLacksProperty(values[1], symbol_to_primitive)) {
        return ordinaryToPrimitive(ctx, output, objectFromValue(values[0]).?, values[1], comptime std.mem.eql(u8, hint, "string"), caller_function, caller_frame);
    }
    values[2] = try getValueProperty(ctx, output, objectFromValue(values[0]).?, values[1], symbol_to_primitive, caller_function, caller_frame);
    if (!values[2].is(.undefined_value) and !values[2].is(.null_value)) {
        // JS_ToPrimitiveInternal (quickjs.c JS_CallFree): a non-callable
        // Symbol.toPrimitive is still called and reports "not a function"; an
        // object return value throws a TypeError.
        if (!isCallableValue(values[2])) return throwTypeErrorMessage(ctx, objectFromValue(values[0]).?, "not a function");
        // The intrinsic Date.prototype[@@toPrimitive] maps "number" to a
        // number-first and "string"/"default" to a string-first
        // OrdinaryToPrimitive on any object receiver; run that directly.
        if (objectFromValue(values[2])) |method| {
            if (core.function.decodeNativeBuiltinId(method.nativeFunctionId())) |ref| {
                if (ref.domain == .date and ref.id == @backingInt(core.host_function.builtin_method_ids.date.PrototypeMethod.to_primitive)) {
                    return ordinaryToPrimitive(ctx, output, objectFromValue(values[0]).?, values[1], comptime !std.mem.eql(u8, hint, "number"), caller_function, caller_frame);
                }
            }
        }
        values[3] = try createStringValue(ctx.runtime, hint);
        const primitive = try callValueOrBytecodeSyncInternal(ctx, output, objectFromValue(values[0]).?, values[1], values[2], values[3..4], caller_function, caller_frame);
        if (primitive.is(.object)) {
            return throwTypeErrorMessage(ctx, objectFromValue(values[0]).?, "Symbol.toPrimitive must return a primitive value");
        }
        return primitive;
    }

    return ordinaryToPrimitive(ctx, output, objectFromValue(values[0]).?, values[1], comptime std.mem.eql(u8, hint, "string"), caller_function, caller_frame);
}

/// Whether `value`'s prototype chain provably has no `key` property: every
/// object on it is ordinary (no exotic methods, not a Proxy) and its shape
/// holds no entry for `key`. Anything undecidable -- an accessor, an
/// auto-init slot, a long chain -- answers false and leaves the lookup to the
/// full [[Get]]. For well-known symbol keys only: no class keeps a symbol
/// outside its shape, so this skips the per-class checks that
/// `property_ops.ordinaryDataPropertyLookup` needs for arbitrary keys.
pub fn ordinaryChainLacksProperty(value: core.JSValue, key: core.Atom) bool {
    std.debug.assert(key.isConst());
    var cursor: ?*core.Object = objectFromValue(value) orelse return false;
    var depth: usize = 0;
    while (cursor) |object| : (depth += 1) {
        if (depth == 8) return false;
        if (object.hasExoticMethods() or object.proxyTarget() != null) return false;
        var slow = false;
        if (object.findOwnDataValueFast(key, &slow) != null or slow) return false;
        cursor = object.getPrototype();
    }
    return true;
}

/// OrdinaryToPrimitive: `toString` first for the string hint, `valueOf`
/// first otherwise.
pub fn ordinaryToPrimitive(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    comptime string_first: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const order = if (string_first)
        [2]core.Atom{ core.atom.ids.toString, core.atom.ids.valueOf }
    else
        [2]core.Atom{ core.atom.ids.valueOf, core.atom.ids.toString };
    inline for (order, 0..) |method, step| {
        // A method held as a plain data property: a bytecode function is
        // called with no further lookup, and the intrinsic
        // Object.prototype.valueOf (which returns the object itself) is
        // skipped. Anything else takes the generic Get/Call.
        const found = property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, values[1], method);
        values[2] = found orelse core.JSValue.undefinedValue();
        const kind: enum { bytecode, object_value_of, other } = if (found) |candidate| blk: {
            const function = objectFromValue(candidate) orelse break :blk .other;
            if (function.class_id == core.class.ids.bytecode_function) break :blk .bytecode;
            if (method == core.atom.ids.valueOf) {
                if (core.function.decodeNativeBuiltinId(function.nativeFunctionId())) |ref| {
                    if (ref.domain == .object and ref.id == @backingInt(object_ops.PrototypeMethod.value_of)) break :blk .object_value_of;
                }
            }
            break :blk .other;
        } else .other;
        if (step == 0 and kind != .bytecode) {
            if (try object_ops.intrinsicOrdinaryToPrimitive(ctx, output, objectFromValue(values[0]).?, values[1], string_first, caller_function, caller_frame)) |primitive| return primitive;
        }
        switch (kind) {
            .bytecode => {
                const result = try callValueOrBytecodeSyncInternal(ctx, output, objectFromValue(values[0]).?, values[1], values[2], &.{}, caller_function, caller_frame);
                if (!result.is(.object)) return result;
            },
            .object_value_of => {},
            .other => if (try callObjectToPrimitiveMethod(ctx, output, objectFromValue(values[0]).?, values[1], method, caller_function, caller_frame)) |primitive| return primitive,
        }
    }
    // JS_ToPrimitiveInternal: no primitive from either method.
    return throwTypeErrorMessage(ctx, objectFromValue(values[0]).?, "cannot convert object to primitive value");
}

pub fn valueTruthy(value: core.JSValue) bool {
    return isTruthy(value);
}

pub fn toUint16CodeUnit(number: f64) u16 {
    // ToUint16 is ToUint32's low half: 2^16 divides 2^32.
    return @truncate(toUint32Number(number));
}

pub fn toLengthIndex(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue) !usize {
    var index: usize = undefined;
    try toLengthIndexInto(ctx, output, global, value, &index);
    return index;
}

/// QJS's `JS_ToLengthFree` returns an integer status and writes the converted
/// length through an out pointer. Keep the same ABI shape here so callers do
/// not need a 16-byte `!usize` result slot around the tag switch.
noinline fn toLengthIndexInto(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue, index: *usize) !void {
    // QJS `JS_ToLengthFree` enters `JS_ToInt64SatFree`, whose first switch
    // handles integer/float tags directly and invokes ToNumber only for other
    // values. Keep object/Symbol/BigInt coercion on the observable slow path.
    if (fastToLengthIndex(value)) |converted| {
        index.* = converted;
        return;
    }
    index.* = try toLengthIndexSlow(ctx, output, global, value);
}

/// Observable ToPrimitive/ToNumber half of ToLength. Callers that have
/// already rejected the numeric tags can enter here without repeating the
/// primitive discriminator.
pub fn toLengthIndexSlow(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue) !usize {
    const length_number = try toLengthNumber(ctx, output, global, value);
    if (length_number >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
    return @intFromFloat(length_number);
}

/// ToNumber through ToPrimitive(number); like JS_ToNumber, a BigInt throws
/// "cannot convert bigint to number". Always returns an int32 or float64.
pub fn toNumberRejectingBigInt(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue) !core.JSValue {
    const primitive = try toPrimitiveForNumber(ctx, output, global, value);
    if (primitive.isBigInt()) return throwTypeErrorMessage(ctx, global, "cannot convert bigint to number");
    return toNumberValue(ctx.runtime, primitive);
}

pub fn toLengthNumber(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue) !f64 {
    const number = numberValue(try toNumberRejectingBigInt(ctx, output, global, value)).?;
    if (std.math.isNan(number) or number <= 0) return 0;
    const max_length = 9007199254740991.0;
    if (number >= max_length) return max_length;
    return @floor(number);
}

pub fn fastToLengthIndex(value: core.JSValue) ?usize {
    if (value.as(.int)) |int_value| {
        if (int_value <= 0) return 0;
        return @intCast(int_value);
    }
    if (value.as(.float64)) |number| {
        if (std.math.isNan(number) or number <= 0) return 0;
        const max_length = 9007199254740991.0;
        const clamped = if (number >= max_length) max_length else @floor(number);
        if (clamped >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
        return @intFromFloat(clamped);
    }
    return null;
}

pub fn toUint32Number(number: f64) u32 {
    // Below 2^63 the integral part converts to i64 exactly (truncating
    // toward zero, as ToIntegerOrInfinity does), and its two's-complement
    // low word is that integer modulo 2^32. NaN fails the compare.
    if (@abs(number) < 0x1p63) {
        const integer: i64 = @intFromFloat(number);
        return @truncate(@as(u64, @bitCast(integer)));
    }
    if (std.math.isNan(number) or !std.math.isFinite(number) or number == 0) return 0;
    const integer = if (number < 0) -@floor(@abs(number)) else @floor(number);
    const modulo = @mod(integer, 4294967296.0);
    return @intFromFloat(modulo);
}

pub fn uint32NumberValue(value: u32) core.JSValue {
    if (value <= @as(u32, @intCast(std.math.maxInt(i32)))) return core.JSValue.int32(@intCast(value));
    return core.JSValue.float64(@floatFromInt(value));
}

pub fn coerceOptionalNumberMethodArgument(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
) !?core.JSValue {
    if (args.len == 0 or args[0].is(.undefined_value)) return null;
    return try toNumberRejectingBigInt(ctx, output, global, args[0]);
}

/// The `[[PrimitiveValue]]` slot of a Number/Boolean/BigInt/Symbol wrapper, or
/// null for anything else.
pub fn primitiveWrapperStoredValue(value: core.JSValue) ?core.JSValue {
    if (!value.is(.object)) return null;
    const object = core.value_semantics.objectFromValue(value) orelse return null;
    switch (object.class_id) {
        core.class.ids.number,
        core.class.ids.boolean,
        core.class.ids.big_int,
        core.class.ids.symbol,
        => if (object.objectData()) |stored| return stored else return null,
        else => return null,
    }
}

// ----- Primitive-wrapper and Symbol records -----
// Native record tables and dispatch for primitive wrappers and Symbol helpers.
//
// Boolean, BigInt, String, Number valueOf, and Symbol records share this
// domain because they converge on the same wrapper/coercion machinery; Number
// formatting stays in `number_ops`. Call inputs are borrowed and returned
// values are owned.
const builtin_dispatch = @import("builtin_dispatch.zig");
const builtin_glue = @import("builtin_glue.zig");
const HostError = exception_ops.HostError;
pub const canBeHeldWeakly = core.symbol.canBeHeldWeakly;

/// `.primitive` ids are `object_ops.primitiveBuiltinId`. Methods 6 and 7 are
/// constructor statics and do not route through `primitivePrototypeMethod`.
const primitiveBuiltinId = object_ops.primitiveBuiltinId;

/// Boolean's slice of the `.primitive` native-builtin domain: the
/// `Boolean.prototype` toString/valueOf and `Boolean(...)` called as a
/// function. The domain also carries the generic Number/BigInt/String prototype
/// toString/valueOf entries below because their dispatch is the same shared exec
/// op.
pub const boolean_entries = [_]core.host_function.InternalEntry{
    primitiveEntry("toString", 0, primitiveBuiltinId(.boolean, .to_string), &primitiveCall),
    primitiveEntry("valueOf", 0, primitiveBuiltinId(.boolean, .value_of), &primitiveCall),
    // Boolean(...) called as a function (constructor path id, method 3).
    primitiveEntry("Boolean", 1, primitiveBuiltinId(.boolean, .constructor_call), &primitiveCall),
};
pub const shared_entries = [_]core.host_function.InternalEntry{
    primitiveEntry("valueOf", 0, primitiveBuiltinId(.number, .value_of), &primitiveCall),
    primitiveEntry("toString", 0, primitiveBuiltinId(.big_int, .to_string), &primitiveCall),
    primitiveEntry("valueOf", 0, primitiveBuiltinId(.big_int, .value_of), &primitiveCall),
    primitiveEntry("toLocaleString", 0, primitiveBuiltinId(.big_int, .to_locale_string), &primitiveCall),
    primitiveEntry("toString", 0, primitiveBuiltinId(.string, .to_string), &primitiveCall),
    primitiveEntry("valueOf", 0, primitiveBuiltinId(.string, .value_of), &primitiveCall),
};
pub const symbol_entries = [_]core.host_function.InternalEntry{
    primitiveEntry("toString", 0, primitiveBuiltinId(.symbol, .to_string), &primitiveCall),
    primitiveEntry("valueOf", 0, primitiveBuiltinId(.symbol, .value_of), &primitiveCall),
    primitiveEntry("Symbol", 0, primitiveBuiltinId(.symbol, .constructor_call), &primitiveCall),
    primitiveEntry("get description", 0, primitiveBuiltinId(.symbol, .description_get), &primitiveCall),
    primitiveEntry("[Symbol.toPrimitive]", 1, primitiveBuiltinId(.symbol, .to_primitive), &primitiveCall),
};
pub const bigint_asintn_id: u32 = primitiveBuiltinId(.big_int, .static_a);
pub const bigint_asuintn_id: u32 = primitiveBuiltinId(.big_int, .static_b);
pub const bigint_static_entries = [_]core.host_function.InternalEntry{
    primitiveStaticEntry("asIntN", 2, bigint_asintn_id, &primitiveStaticCall),
    primitiveStaticEntry("asUintN", 2, bigint_asuintn_id, &primitiveStaticCall),
};
pub const symbol_for_id: u32 = primitiveBuiltinId(.symbol, .static_a);
pub const symbol_key_for_id: u32 = primitiveBuiltinId(.symbol, .static_b);
pub const symbol_static_entries = [_]core.host_function.InternalEntry{
    primitiveStaticEntry("for", 1, symbol_for_id, &primitiveStaticCall),
    primitiveStaticEntry("keyFor", 1, symbol_key_for_id, &primitiveStaticCall),
};
const primitiveEntry = builtin_dispatch.entryWithHandler;

/// Shared record handler for the `.primitive` domain. It consumes the atomic
/// final-call realm view and delegates to `primitivePrototypeMethod`, which stays in
/// exec because the VM's prototype-method fast path also calls it.
fn primitiveCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    const ctx = realm.realm;
    const function_object = host_call.func_obj orelse return error.TypeError;
    return object_ops.primitivePrototypeMethod(
        ctx,
        host_call.output,
        realm.global,
        function_object,
        host_call.this_value,
        host_call.magic,
        host_call.args,
        builtin_dispatch.callerBytecode(host_call),
        builtin_dispatch.callerFrame(host_call),
    );
}

fn primitiveStaticEntry(comptime name: []const u8, comptime arity: u8, comptime id: u32, comptime handler: anytype) core.host_function.InternalEntry {
    var entry = builtin_dispatch.entryWithHandler(name, arity, id, handler);
    entry.managed = &primitiveStaticDirect;
    return entry;
}

/// Shared record handler for the wrapper-primitive *constructor* statics
/// (method ids 6+). These are ordinary `JS_CFUNC_*_DEF` entries in qjs, so
/// they belong on the record path like every other builtin.
fn primitiveStaticCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    return primitiveStaticDispatch(realm.realm, host_call.output, realm.global, host_call.magic, host_call.args, builtin_dispatch.callerBytecode(host_call), builtin_dispatch.callerFrame(host_call));
}

fn primitiveStaticDispatch(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    magic: u32,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!core.JSValue {
    return switch (magic) {
        // qjs js_bigint_asUintN with magic 1 == signed.
        bigint_asintn_id => builtin_glue.bigIntAsN(ctx, output, global, args, false, caller_function, caller_frame),
        // qjs js_bigint_asUintN with magic 0 == unsigned.
        bigint_asuintn_id => builtin_glue.bigIntAsN(ctx, output, global, args, true, caller_function, caller_frame),
        // qjs js_symbol_for.
        symbol_for_id => builtin_glue.symbolFor(ctx, output, global, args, caller_function, caller_frame),
        // qjs js_symbol_keyFor.
        symbol_key_for_id => builtin_glue.symbolKeyFor(ctx.runtime, args),
        else => error.TypeError,
    };
}

/// Environment-free body of the primitive-domain statics
/// (`BigInt.asIntN/asUintN`, `Symbol.for/keyFor`).
noinline fn primitiveStaticDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, primitiveStaticCall(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    return builtin_dispatch.hostResultToValue(ctx, primitiveStaticDispatch(ctx, view.output, global, entry.magic, args, view.caller_function, view.caller_frame));
}
