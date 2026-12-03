// Copyright (c) 2026 zjs contributors
//

//! Binary64 ↔ text for `Number#toString` / `toFixed` / `toPrecision` /
//! `toExponential`, `ToNumber`, `parseInt` / `parseFloat`, source literals,
//! and JSON.
//!
//! Two kernels, no heap. Callers pass the output buffer; `WordInt`
//! workspace is stack-allocated inside each kernel.
//!
//! ```
//! formatNumber / formatRadix / formatDtoaChecked
//!   └─ floatToText
//!        ├─ non-finite | ±0 | exact integer
//!        ├─ shortest / toFixed / toPrecision → ScaledDigits
//!        └─ writeLayout
//!
//! parseNumberPrefix / parseNumberExact
//!   └─ textToFloat
//!        ├─ scanNumber (sign / prefix / digits / exponent)
//!        └─ convertScanned
//!             ├─ radix 10, ≤19 digits: Clinger, else Eisel-Lemire
//!             └─ otherwise convertWordIntToBits → buildFloat64
//! ```
//!
//! `std.fmt.float` cannot replace the formatter: it re-rounds the shortest
//! digit string and pads zeros past 17 digits, so `(1.005).toFixed(2)` and
//! `(0.1).toPrecision(30)` come out wrong, and it has no radix mode.
//!
//! Radix-10 shortest uses unrounded scaling, checked against Ryū in tests.
//! On normal powers of two above the smallest normal, the interval is asymmetric.
//! Accounting for both ends gives the shortest string even there
//! (`2**-1017` → `7.120236347223045e-307`).
//!
//! Parsing tries Clinger, then Eisel-Lemire, then the `WordInt` path.
//! Accepted and rejected bytes follow the JS number grammars.
const std = @import("std");
const lookup_table = @import("lookup_table.zig");

// ============================================================
// Public types
// ============================================================

/// Digit-count policy of `floatToText`.
pub const Format = enum {
    /// Shortest round-tripping digits (`Number#toString`).
    free,
    /// Exactly `n_digits` significant digits (`toPrecision`, `toExponential`).
    fixed,
    /// `n_digits` digits after the point (`toFixed`).
    frac,
};

/// Exponent-notation policy.
pub const ExpMode = enum {
    /// Exponent when the decimal exponent leaves the JS `toString` window.
    auto,
    /// Always exponent notation.
    enabled,
    /// Never exponent notation (radix `toString`).
    disabled,
};

pub const FormatOptions = struct {
    format: Format = .free,
    exp: ExpMode = .auto,
    /// Keep the sign on negative zero.
    minus_zero: bool = false,
};

/// Grammar switches for `parseNumberPrefix`.
pub const ParseFlags = packed struct {
    /// Integer digits only: no fraction, no exponent, no `Infinity`.
    int_only: bool = false,
    /// `0b` / `0o` prefixes (`0x` is always taken when radix is 0 or 16).
    accept_bin_oct: bool = false,
    /// `_` between digits.
    accept_underscores: bool = false,
    /// Recognise a radix prefix after a sign (`-0x10`); parseInt only.
    accept_prefix_after_sign: bool = false,
    /// Fraction and `@` / `p` exponent in a non-decimal radix. Only the
    /// `formatRadix` round-trip tests want this; JS grammars never do.
    accept_radix_fraction: bool = false,
};

/// Result of `parseNumberPrefix`: `len` bytes were consumed. `len` is 0 and
/// `value` is NaN when no number starts at the text.
pub const Parsed = struct {
    value: f64,
    len: usize,
};

// ============================================================
// Engine-facing format API
// ============================================================

/// Default `Number#toString` decimal (FREE + EXP_AUTO). Non-finite values are
/// static slices and do not touch `buf`. Finite values use the same capacity
/// check as `formatDtoaChecked`.
pub fn formatNumber(buf: []u8, value: f64) ![]const u8 {
    if (std.math.isNan(value)) return "NaN";
    if (std.math.isPositiveInf(value)) return "Infinity";
    if (std.math.isNegativeInf(value)) return "-Infinity";
    return formatChecked(buf, value, 10, 0, .{});
}

pub fn formatInt32(buf: []u8, value: i32) []const u8 {
    const len = writeI32(buf, value);
    return buf[0..len];
}

pub fn formatInt64(buf: []u8, value: i64) []const u8 {
    const len = writeI64(buf, value);
    return buf[0..len];
}

/// Upper bound on the byte length `formatRadix` will write for these
/// arguments, so a caller can size its buffer instead of guessing. Radix 2
/// with `EXP_DISABLED` runs past a thousand digits on a denormal, which is why
/// guessing does not work.
pub fn radixMaxLen(value: f64, radix: i32, n_digits: i32, options: FormatOptions) !usize {
    try checkRadix(radix);
    return floatToTextMaxLen(value, radix, n_digits, options) + 1;
}

/// `Number.prototype.toString(radix)` for any radix in 2..36. Digit generation
/// is the same `floatToText` path radix 10 uses.
/// `n_digits` follows `options.format`: significant digits for `.fixed`,
/// places after the point for `.frac`, ignored for `.free`.
pub fn formatRadix(buf: []u8, value: f64, radix: i32, n_digits: i32, options: FormatOptions) ![]const u8 {
    return formatChecked(buf, value, radix, n_digits, options);
}

/// Capacity-checked decimal format for `toFixed` / `toExponential` / `toPrecision`.
/// `n_digits` follows `options.format`, same as `formatRadix`.
pub fn formatDtoaChecked(buf: []u8, value: f64, n_digits: i32, options: FormatOptions) ![]const u8 {
    return formatChecked(buf, value, 10, n_digits, options);
}

fn checkRadix(radix: i32) error{InvalidRadix}!void {
    if (radix < 2 or radix > radix_max) return error.InvalidRadix;
}

fn formatChecked(buf: []u8, value: f64, radix: i32, n_digits: i32, options: FormatOptions) ![]const u8 {
    const needed = try radixMaxLen(value, radix, n_digits, options);
    if (needed > buf.len) return error.NoSpaceLeft;
    const len = floatToText(buf, value, radix, n_digits, options);
    if (len >= buf.len) return error.NoSpaceLeft;
    return buf[0..len];
}

/// Parse the longest number at the start of `text`: optional sign, optional
/// radix prefix, digits with the separators and fraction / exponent the
/// flags allow, or `Infinity` unless `int_only`.
/// `radix` 0 means 10 unless a prefix says otherwise. The caller trims
/// whitespace first and decides whether trailing bytes are an error.
pub fn parseNumberPrefix(text: []const u8, radix: u8, flags: ParseFlags) Parsed {
    // All flag combinations accept a complete decimal integer in these radixes.
    if ((radix == 0 or radix == 10) and text.len <= FAST_MANTISSA_DIGITS + 1) {
        const sign = takeSign(text);
        const digits = text[sign.after_sign..];
        if (digits.len != 0 and digits.len <= FAST_MANTISSA_DIGITS) {
            const run = absorbDecimalDigits(digits, 0, 0, 0);
            if (run.bytes == digits.len and run.mant <= @as(u64, 1) << 53) {
                return finishParse(float64AsUint64(@floatFromInt(run.mant)), sign.negative, text.len);
            }
        }
    }
    return textToFloat(text, radix, flags) orelse .{ .value = std.math.nan(f64), .len = 0 };
}

/// `parseNumberPrefix` that must consume all of `text`; null otherwise.
pub fn parseNumberExact(text: []const u8, radix: u8, flags: ParseFlags) ?f64 {
    const parsed = parseNumberPrefix(text, radix, flags);
    if (parsed.len != text.len) return null;
    return parsed.value;
}

// ============================================================
// Internal constants and tables
// ============================================================

const word_bits = 32;
/// One base-2^32 digit of a `WordInt`.
const Word = u32;
const radix_max = 36;
const max_words = 52;

const mul_log2_radix_base_log2 = 24;

const RoundMode = enum {
    /// IEEE default: nearest, ties to even.
    nearest_even,
    /// Nearest, ties away from zero (`toFixed` / `toPrecision`).
    nearest_away,
    toward_zero,
};

const pow5_tables = blk: {
    var low: [17]u32 = undefined;
    var high: [4]u8 = undefined;
    var value: u64 = 1;
    for (&low, 0..) |*slot, index| {
        value *= 5;
        slot.* = @truncate(value);
        if (index >= 13) high[index - 13] = @truncate(value >> 32);
    }
    break :blk .{ .low = low, .high = high };
};

const radix_word_tables = blk: {
    var digits: [radix_max - 1]u8 = undefined;
    var base: [radix_max - 1]u32 = undefined;
    // `radix^n == 2^32` does not fit in a `u32`, so those bases are stored as 0.
    const word_limit: u64 = 1 << 32;
    for (&digits, &base, 0..) |*digit, *word, index| {
        const radix: u32 = @intCast(index + 2);
        var value: u64 = 1;
        var count: u8 = 0;
        while (value * radix <= word_limit) {
            value *= radix;
            count += 1;
            if (value == word_limit) break;
        }
        digit.* = count;
        word.* = if (value == word_limit) 0 else @intCast(value);
    }
    break :blk .{ .digits = digits, .base = base };
};

const pow5_table: [17]u32 = pow5_tables.low;
const pow5h_table: [4]u8 = pow5_tables.high;

const pow5_inv_table = [13]u32{
    0x99999999, 0x47ae147a, 0x0624dd2f, 0xa36e2eb1,
    0x4f8b588e, 0x0c6f7a0b, 0xad7f29ab, 0x5798ee23,
    0x12e0be82, 0xb7cdfd9d, 0x5fd7fe17, 0x19799812,
    0xc25c2684,
};

const mul_log2_radix_table = [radix_max - 1]u32{
    0x000000, 0xa1849d, 0x000000, 0x6e40d2,
    0x6308c9, 0x5b3065, 0x000000, 0x50c24e,
    0x4d104d, 0x4a0027, 0x4768ce, 0x452e54,
    0x433d00, 0x418677, 0x000000, 0x3ea16b,
    0x3d645a, 0x3c43c2, 0x3b3b9a, 0x3a4899,
    0x39680b, 0x3897b3, 0x37d5af, 0x372069,
    0x367686, 0x35d6df, 0x354072, 0x34b261,
    0x342bea, 0x33ac62, 0x000000, 0x32bfd9,
    0x3251dd, 0x31e8d6, 0x318465,
};

const digits_per_word_table: [radix_max - 1]u8 = radix_word_tables.digits;
const radix_base_table: [radix_max - 1]u32 = radix_word_tables.base;

const max_format_digits = [radix_max - 1]u8{
    54, 35, 28, 24, 22, 20, 19, 18, 17, 17, 16, 16, 15, 15, 15, 14, 14, 14,
    14, 14, 13, 13, 13, 13, 13, 13, 13, 12, 12, 12, 12, 12, 12, 12, 12,
};

/// Significant digits `scanNumber` keeps. Past the limit, power-of-two radixes
/// fold the rest into a sticky bit (exact). Other radixes drop them: radix 10
/// is allowed to by RoundMVResult (more than 20 significant digits; the
/// result is one of its two permitted roundings) and parseInt's
/// implementation-approximated cases, the others by parseInt's approximation
/// clause. V8 rounds exactly, so 40+ digit inputs can differ from node.
const max_parse_digits = [radix_max - 1]u8{
    64, 80, 32, 55, 49, 45, 21, 40, 38, 37, 35, 34,
    33, 32, 16, 31, 30, 30, 29, 29, 28, 28, 27, 27,
    27, 26, 26, 26, 26, 25, 12, 25, 25, 24, 24,
};

const max_exponent = [radix_max - 1]i16{
    1024, 647, 512, 442, 397, 365, 342, 324,
    309,  297, 286, 277, 269, 263, 256, 251,
    246,  242, 237, 234, 230, 227, 224, 221,
    218,  216, 214, 211, 209, 207, 205, 203,
    202,  200, 199,
};

const min_exponent = [radix_max - 1]i16{
    -1075, -679, -538, -463, -416, -383, -359, -340,
    -324,  -311, -300, -291, -283, -276, -269, -263,
    -258,  -254, -249, -245, -242, -238, -235, -232,
    -229,  -227, -224, -222, -220, -217, -215, -214,
    -212,  -210, -208,
};

/// Decimal digits `textToFloat` accumulates in a `u64` before spilling to
/// `WordInt`. 10^19 < 2^64.
const FAST_MANTISSA_DIGITS: i32 = 19;

/// 10^0 .. 10^22 are exactly representable in binary64, so a single
/// multiply or divide by one of them is a single correctly rounded operation
/// (Clinger 1990).
const CLINGER_MAX_EXP10: i32 = 22;
const clinger_pow10 = blk: {
    var t: [CLINGER_MAX_EXP10 + 1]f64 = undefined;
    var v: f64 = 1;
    for (&t) |*e| {
        e.* = v;
        v *= 10;
    }
    break :blk t;
};

/// Eisel-Lemire table: the 128 most significant bits of 5^q for
/// q in [EL_Q_MIN, EL_Q_MAX], truncated for q >= 0 and rounded up for q < 0
/// exactly as fast_float generates them (verified entry-for-entry against
/// Zig std's literal table). Built at comptime, about 1 s of sema, so the
/// 10 KB of constants are not pasted into the source.
const EL_Q_MIN: i32 = -342;
const EL_Q_MAX: i32 = 308;
const el_pow5_128 = lookup_table.store(".rodata.zjs.decimal", blk: {
    @setEvalBranchQuota(2_000_000);
    const Big = u1856; // 2*z+128 bits for 5^342 (z = 800) is 1728, plus headroom
    var table: [EL_Q_MAX - EL_Q_MIN + 1][2]u64 = undefined;
    const one: Big = 1;
    // q >= 0: running power, kept to its top 128 bits.
    var p: Big = 1;
    var q: i32 = 0;
    while (q <= EL_Q_MAX) : (q += 1) {
        var c = p;
        while (c >= (one << 128)) c >>= 1;
        while (c < (one << 127)) c <<= 1;
        table[@intCast(q - EL_Q_MIN)] = .{ @truncate(c >> 64), @truncate(c) };
        p *= 5;
    }
    // q < 0: 2^b / 5^|q| rounded up; b differs below q = -27 as in fast_float.
    p = 5;
    q = -1;
    while (q >= EL_Q_MIN) : (q -= 1) {
        const z: u32 = @bitSizeOf(Big) - @clz(p - 1); // smallest z with 2^z >= 5^|q|
        var c: Big = undefined;
        if (q >= -27) {
            c = ((one << @intCast(z + 127)) / p) + 1;
        } else {
            c = ((one << @intCast(2 * z + 128)) / p) + 1;
            while (c >= (one << 128)) c >>= 1;
        }
        table[@intCast(q - EL_Q_MIN)] = .{ @truncate(c >> 64), @truncate(c) };
        p *= 5;
    }
    break :blk table;
});

/// Ryu tables (Adams 2018, "Ryū: fast float-to-string conversion"): the top
/// 125 bits of 5^i (floor) and of 2^k / 5^i (plus one), exactly the
/// `DOUBLE_POW5_SPLIT` / `DOUBLE_POW5_INV_SPLIT` full tables of the reference
/// implementation. Built at comptime like `el_pow5_128`.
const RYU_POW5_BITCOUNT = 125;
const RYU_POW5_INV_BITCOUNT = 125;
const RYU_POW5_TABLE_SIZE = 326;
const RYU_POW5_INV_TABLE_SIZE = 342;
const ryu_pow5_split = lookup_table.store(".rodata.zjs.decimal", blk: {
    @setEvalBranchQuota(1_000_000);
    const Big = u1024;
    var table: [RYU_POW5_TABLE_SIZE][2]u64 = undefined;
    var p: Big = 1;
    for (&table) |*entry| {
        const bits: u32 = @bitSizeOf(Big) - @clz(p);
        const c: Big = if (bits > RYU_POW5_BITCOUNT) p >> @intCast(bits - RYU_POW5_BITCOUNT) else p << @intCast(RYU_POW5_BITCOUNT - bits);
        entry.* = .{ @truncate(c), @truncate(c >> 64) };
        p *= 5;
    }
    break :blk table;
});
const ryu_pow5_inv_split = lookup_table.store(".rodata.zjs.decimal", blk: {
    @setEvalBranchQuota(1_000_000);
    const Big = u1024;
    var table: [RYU_POW5_INV_TABLE_SIZE][2]u64 = undefined;
    var p: Big = 1;
    for (&table) |*entry| {
        const bits: u32 = @bitSizeOf(Big) - @clz(p);
        const c: Big = ((@as(Big, 1) << @intCast(bits - 1 + RYU_POW5_INV_BITCOUNT)) / p) + 1;
        entry.* = .{ @truncate(c), @truncate(c >> 64) };
        p *= 5;
    }
    break :blk table;
});

/// `radix = odd_part × 2^pow2_shift`. 10 → (5, 1); 16 → (1, 4).
const RadixSpec = struct {
    radix: i32,
    odd_part: i32,
    pow2_shift: i32,
    /// Bit width when `radix` is a power of two, otherwise 0.
    bit_width: i32,

    fn of(radix: i32) RadixSpec {
        const pow2_shift = ctz32(@intCast(radix));
        const odd_part: i32 = radix >> @intCast(pow2_shift);
        return .{
            .radix = radix,
            .odd_part = odd_part,
            .pow2_shift = pow2_shift,
            .bit_width = if (odd_part == 1) pow2_shift else 0,
        };
    }

    fn tableIndex(self: RadixSpec) usize {
        return @intCast(self.radix - 2);
    }
};

/// Unpacked binary64 used by the formatter.
const Ieee64 = struct {
    bits: u64,
    negative: bool,
    biased_exp: i32,
    frac: u64,

    fn unpack(d: f64) Ieee64 {
        const bits = float64AsUint64(d);
        return .{
            .bits = bits,
            .negative = bits >> 63 != 0,
            .biased_exp = @intCast((bits >> 52) & 0x7ff),
            .frac = bits & ((@as(u64, 1) << 52) - 1),
        };
    }

    fn isNonFinite(self: Ieee64) bool {
        return self.biased_exp == 0x7ff;
    }

    fn isZero(self: Ieee64) bool {
        return self.biased_exp == 0 and self.frac == 0;
    }

    /// Hidden bit restored; `value = ±mantissa × 2^(exp - 53)`.
    fn normalized(self: Ieee64) struct { mantissa: u64, exp: i32 } {
        var e = self.biased_exp;
        var m = self.frac;
        if (e == 0) {
            const lead = clz64(m) - 11;
            e -= lead - 1;
            m <<= @intCast(lead);
        } else {
            m |= @as(u64, 1) << 52;
        }
        return .{ .mantissa = m, .exp = e - 1022 };
    }
};

// ============================================================
// Bit helpers
// ============================================================

fn writtenLen(buf: []const u8, cursor: []const u8) usize {
    return @intFromPtr(cursor.ptr) - @intFromPtr(buf.ptr);
}

inline fn clz32(a: u32) i32 {
    return @intCast(@clz(a));
}

inline fn clz64(a: u64) i32 {
    return @intCast(@clz(a));
}

inline fn ctz32(a: u32) i32 {
    return @intCast(@ctz(a));
}

inline fn float64AsUint64(d: f64) u64 {
    return @bitCast(d);
}

inline fn uint64AsFloat64(u: u64) f64 {
    return @bitCast(u);
}

// ============================================================
// Word arithmetic
// ============================================================

fn addWord(words: []Word, addend: Word) Word {
    var carry = addend;
    for (words) |*entry| {
        if (carry == 0) break;
        const sum = entry.* +% carry;
        carry = @intFromBool(sum < carry);
        entry.* = sum;
    }
    return carry;
}

fn mulByWord(words: []Word, multiplier: Word, carry_in: Word) Word {
    var carry = carry_in;
    for (words) |*slot| {
        const wide: u64 = @as(u64, slot.*) * @as(u64, multiplier) + carry;
        slot.* = @truncate(wide);
        carry = @truncate(wide >> word_bits);
    }
    return carry;
}

fn reciprocal(divisor: Word) Word {
    const hi: Word = ~divisor;
    const lo: Word = 0xFFFFFFFF;
    const numerator: u64 = (@as(u64, hi) << word_bits) | lo;
    return @truncate(numerator / divisor);
}

const DivStep = struct { quotient: Word, remainder: Word };

fn divNormalized(hi: Word, lo: Word, divisor: Word, inv: Word) DivStep {
    const n1m: Word = @bitCast(@as(i32, @bitCast(lo)) >> (word_bits - 1));
    const n_adj = lo +% (n1m & divisor);
    var acc: u64 = @as(u64, inv) * @as(u64, hi -% n1m) + n_adj;
    var quotient: Word = @as(Word, @truncate(acc >> word_bits)) +% hi;
    acc = (@as(u64, hi) << word_bits) | lo;
    acc = acc -% @as(u64, quotient) * @as(u64, divisor) -% divisor;
    const acc_hi: Word = @truncate(acc >> word_bits);
    quotient +%= 1 +% acc_hi;
    return .{ .quotient = quotient, .remainder = @as(Word, @truncate(acc)) +% (acc_hi & divisor) };
}

fn divByWord(words: []Word, divisor: Word) Word {
    var remainder: Word = 0;
    var i = words.len;
    while (i > 0) {
        i -= 1;
        const wide: u64 = (@as(u64, remainder) << word_bits) | words[i];
        words[i] = @truncate(wide / divisor);
        remainder = @truncate(wide % divisor);
    }
    return remainder;
}

fn shiftWordsRight(words: []Word, shift: u5, high: Word) Word {
    var prev = high;
    var i = words.len;
    while (i > 0) {
        i -= 1;
        const digit = words[i];
        words[i] = (digit >> shift) | (prev << @as(u5, @truncate(@as(u32, word_bits) - shift)));
        prev = digit;
    }
    return prev & ((@as(Word, 1) << shift) - 1);
}

fn shiftWordsLeft(words: []Word, shift: u5, low: Word) Word {
    var prev = low;
    for (words) |*slot| {
        const digit = slot.*;
        slot.* = (digit << shift) | prev;
        prev = digit >> @as(u5, @truncate(@as(u32, word_bits) - shift));
    }
    return prev;
}

/// Unsigned little-endian `Word` integer, fixed 52-word stack buffer.
/// Not `libs.bigint.BigInt`: no heap, no sign, only wide enough for binary64 ↔ text.
const WordInt = struct {
    len: usize,
    words: [max_words]Word,

    fn used(self: *WordInt) []Word {
        return self.words[0..@max(self.len, 1)];
    }

    fn isZero(self: *const WordInt) bool {
        return self.len <= 1 and self.words[0] == 0;
    }

    fn setZero(self: *WordInt) void {
        self.len = 1;
        self.words[0] = 0;
    }

    fn stripLeadingZeros(self: *WordInt) void {
        while (self.len > 1 and self.words[self.len - 1] == 0) {
            self.len -= 1;
        }
    }

    fn bit(self: *const WordInt, k: u32) bool {
        const word_index = k / word_bits;
        const bit_index: u5 = @truncate(k & (word_bits - 1));
        if (word_index >= self.len) return false;
        return (self.words[word_index] >> bit_index) & 1 != 0;
    }

    noinline fn shl(self: *WordInt, shift: u32) void {
        if (shift == 0) return;
        const word_count = shift / word_bits;
        const bit_shift: u5 = @truncate(shift & (word_bits - 1));

        if (bit_shift != 0) {
            const n = self.len;
            self.words[n] = shiftWordsLeft(self.words[0..n], bit_shift, 0);
            self.len += 1;
            self.stripLeadingZeros();
        }
        if (word_count > 0) {
            const n = self.len;
            var i = n;
            while (i > 0) {
                i -= 1;
                self.words[i + word_count] = self.words[i];
            }
            @memset(self.words[0..word_count], 0);
            self.len += word_count;
        }
    }

    fn shrRound(self: *WordInt, shift: u32, mode: RoundMode) void {
        if (shift == 0) return;

        var add_one = false;
        switch (mode) {
            .toward_zero => {},
            .nearest_even, .nearest_away => {
                if (self.bit(shift - 1)) {
                    const sticky = if (mode == .nearest_away) true else blk: {
                        if (shift < 2) break :blk false;
                        const k = shift - 1;
                        const word_index = k / word_bits;
                        const bit_index: u5 = @truncate(k & (word_bits - 1));
                        const lim = @min(word_index, self.len);
                        var bits: Word = 0;
                        for (self.words[0..lim]) |w| bits |= w;
                        if (word_index < self.len) {
                            bits |= self.words[word_index] & ((@as(Word, 1) << bit_index) - 1);
                        }
                        break :blk bits != 0;
                    };
                    add_one = sticky or self.bit(shift);
                }
            },
        }

        const word_count = shift / word_bits;
        const bit_shift: u5 = @truncate(shift & (word_bits - 1));

        if (word_count >= self.len) {
            self.len = 1;
            self.words[0] = @intFromBool(add_one);
            return;
        }
        if (word_count > 0) {
            self.len -= word_count;
            for (0..self.len) |j| {
                self.words[j] = self.words[j + word_count];
            }
        }
        if (bit_shift != 0) {
            _ = shiftWordsRight(self.words[0..self.len], bit_shift, 0);
            self.stripLeadingZeros();
        }
        if (add_one) {
            const carry = addWord(self.words[0..self.len], 1);
            if (carry != 0) {
                self.words[self.len] = carry;
                self.len += 1;
            }
        }
    }

    /// Signed shift: positive is `shrRound`, negative is exact `shl`.
    noinline fn shiftRound(self: *WordInt, shift: i32, mode: RoundMode) void {
        if (shift > 0) {
            self.shrRound(@intCast(shift), mode);
        } else if (shift < 0) {
            self.shl(@intCast(-shift));
        }
    }

    fn order(self: *const WordInt, other: *const WordInt) std.math.Order {
        if (self.len < other.len) return .lt;
        if (self.len > other.len) return .gt;
        var i = self.len;
        while (i > 0) {
            i -= 1;
            const a = self.words[i];
            const b = other.words[i];
            if (a != b) return if (a < b) .lt else .gt;
        }
        return .eq;
    }

    fn setU64(self: *WordInt, value: u64) void {
        self.words[0] = @truncate(value);
        self.words[1] = @truncate(value >> word_bits);
        self.len = if (self.words[1] == 0) 1 else 2;
    }

    fn toU64(self: *const WordInt) u64 {
        if (self.len == 1) return self.words[0];
        return @as(u64, self.words[0]) | (@as(u64, self.words[1]) << word_bits);
    }

    fn floorLog2(self: *const WordInt) i32 {
        const top = self.words[self.len - 1];
        if (top == 0) return -1;
        return @as(i32, @intCast(self.len)) * @as(i32, word_bits) - 1 - clz32(top);
    }

    fn mulBaseAdd(self: *WordInt, base: Word, addend: Word) void {
        if (self.isZero()) {
            self.words[0] = addend;
            return;
        }
        if (base == 0) {
            var i = self.len;
            while (i > 0) {
                i -= 1;
                self.words[i + 1] = self.words[i];
            }
            self.words[0] = addend;
        } else {
            self.words[self.len] = mulByWord(self.words[0..self.len], base, addend);
        }
        self.len += 1;
        self.stripLeadingZeros();
    }

    fn grow(self: *WordInt, high: Word) void {
        self.words[self.len] = high;
        self.len += 1;
    }

    fn divWord(self: *WordInt, divisor: Word) Word {
        const rem = divByWord(self.words[0..self.len], divisor);
        self.stripLeadingZeros();
        return rem;
    }

    /// In-place Barrett division by a left-normalized divisor. `norm_shift` is
    /// the leading-zero count of the divisor; leftover bits stay in the remainder.
    fn divWordNormalized(self: *WordInt, divisor: Word, inv: Word, norm_shift: u5) Word {
        var remainder: Word = 0;
        if (norm_shift != 0) {
            remainder = shiftWordsLeft(self.words[0..self.len], norm_shift, 0);
        }
        var i = self.len;
        while (i > 0) {
            i -= 1;
            const step = divNormalized(remainder, self.words[i], divisor, inv);
            self.words[i] = step.quotient;
            remainder = step.remainder;
        }
        if (norm_shift != 0) remainder >>= norm_shift;
        return remainder;
    }
};

// ============================================================
// Radix powers and log
// ============================================================

fn mulLog2Radix(a: i32, radix: i32) i32 {
    if ((@as(u32, @bitCast(radix)) & (@as(u32, @bitCast(radix)) - 1)) == 0) {
        const radix_bits: i32 = 31 - clz32(@bitCast(radix));
        var a2 = a;
        if (a2 < 0) a2 -= radix_bits - 1;
        return @divTrunc(a2, radix_bits);
    }
    const mult = mul_log2_radix_table[RadixSpec.of(radix).tableIndex()];
    return @intCast(@divFloor(@as(i64, a) * @as(i64, mult), @as(i64, 1 << mul_log2_radix_base_log2)));
}

fn powU32(radix: u32, n: u32) u64 {
    if (n == 0) return 1;
    if (n == 1) return radix;

    if ((radix == 5 or radix == 10) and n <= 17) {
        var r: u64 = pow5_table[n - 1];
        if (n >= 14) {
            r |= @as(u64, pow5h_table[n - 14]) << 32;
        }
        if (radix == 10) {
            r <<= @as(u6, @truncate(n));
        }
        return r;
    }

    var r: u64 = radix;
    const n_bits: i32 = 32 - clz32(n);
    var i: i32 = n_bits - 2;
    while (i >= 0) : (i -= 1) {
        r *= r;
        if ((n >> @intCast(i)) & 1 != 0) {
            r *= radix;
        }
    }
    return r;
}

/// `a^b` normalised to the top bit, with the shift applied and the
/// reciprocal `divNormalized` needs.
const NormalizedPower = struct { value: u32, inverse: u32, shift: i32 };

fn normalizedPow(a: u32, b: u32) NormalizedPower {
    if (a == 5 and b >= 1 and b <= 13) {
        var r: u32 = pow5_table[b - 1];
        const shift: i32 = clz32(r);
        r <<= @intCast(shift);
        return .{ .value = r, .inverse = pow5_inv_table[b - 1], .shift = shift };
    }

    const r: u64 = powU32(a, b);
    var r32: u32 = @truncate(r);
    const shift = clz32(r32);
    r32 <<= @intCast(shift);
    return .{ .value = r32, .inverse = reciprocal(r32), .shift = shift };
}

// ============================================================
// Integer ASCII
// ============================================================

fn writeU32Padded(buf: []u8, n: u32, len: usize) void {
    var n2 = n;
    var i: isize = @as(isize, @intCast(len)) - 1;
    while (i >= 0) : (i -= 1) {
        const digit = n2 % 10;
        n2 /= 10;
        buf[@as(usize, @intCast(i))] = @as(u8, @intCast(digit)) + '0';
    }
}

fn writeU64Bits(buf: []u8, n: u64, radix_bits: u5, len: usize) void {
    const mask: u64 = (@as(u64, 1) << radix_bits) - 1;
    var n2 = n;
    var i: isize = @as(isize, @intCast(len)) - 1;
    while (i >= 0) : (i -= 1) {
        const digit: u8 = @truncate(n2 & mask);
        n2 >>= radix_bits;
        buf[@intCast(i)] = std.fmt.digitToChar(digit, .lower);
    }
}

fn writeWordDigits(buf: []u8, n: Word, radix: i32, len: i32) void {
    if (radix == 10) {
        writeU32Padded(buf, n, @intCast(len));
        return;
    }

    var n2 = n;
    const r: u32 = @intCast(radix);
    var i: i32 = len - 1;
    while (i >= 0) : (i -= 1) {
        const digit: Word = n2 % r;
        n2 /= r;
        buf[@intCast(i)] = std.fmt.digitToChar(@truncate(digit), .lower);
    }
}

fn decimalDigitCount(n: u32) usize {
    if (n < 10) return 1;
    if (n < 100) return 2;
    if (n < 1000) return 3;
    if (n < 10000) return 4;
    if (n < 100000) return 5;
    if (n < 1000000) return 6;
    if (n < 10000000) return 7;
    if (n < 100000000) return 8;
    if (n < 1000000000) return 9;
    return 10;
}

/// Digits written in place from the end: the length is known up front, so
/// there is no staging buffer and no variable-length copy (which went
/// through the out-of-line memcpy on every short integer).
noinline fn writeU32(buf: []u8, n: u32) usize {
    const len = decimalDigitCount(n);
    writeU32Padded(buf, n, len);
    return len;
}

fn writeI32(buf: []u8, n: i32) usize {
    if (n >= 0) {
        return writeU32(buf, @intCast(n));
    }
    buf[0] = '-';
    return writeU32(buf[1..], @bitCast(-%@as(i32, @bitCast(n)))) + 1;
}

fn writeU64(buf: []u8, n: u64) usize {
    if (n < 0x100000000) {
        return writeU32(buf, @truncate(n));
    }

    var q = buf;
    var n2 = n;
    var n1 = n2 / 1000000000;
    n2 %= 1000000000;

    if (n1 >= 0x100000000) {
        var n3: u32 = @truncate(n1 / 1000000000);
        n1 %= 1000000000;
        if (n3 >= 10) {
            q[0] = @as(u8, @intCast(n3 / 10)) + '0';
            q = q[1..];
            n3 %= 10;
        }
        q[0] = @as(u8, @intCast(n3)) + '0';
        q = q[1..];

        writeU32Padded(q[0..9], @truncate(n1), 9);
        q = q[9..];
    } else {
        const len = writeU32(q, @truncate(n1));
        q = q[len..];
    }

    writeU32Padded(q[0..9], @truncate(n2), 9);
    q = q[9..];

    return writtenLen(buf, q);
}

fn writeI64(buf: []u8, n: i64) usize {
    if (n >= 0) {
        return writeU64(buf, @intCast(n));
    }
    buf[0] = '-';
    return writeU64(buf[1..], @bitCast(-%@as(i64, @bitCast(n)))) + 1;
}

fn writeU64Radix(buf: []u8, n: u64, radix: u32) usize {
    if (radix == 10) {
        return writeU64(buf, n);
    }
    if ((radix & (radix - 1)) == 0) {
        const radix_bits: u5 = @intCast(31 - @clz(radix));
        const l: usize = if (n == 0)
            @as(usize, 1)
        else
            @intCast((64 - @as(u7, @clz(n)) + radix_bits - 1) / radix_bits);
        writeU64Bits(buf[0..l], n, radix_bits, l);
        return l;
    }

    var buf1: [65]u8 = undefined;
    var pos: usize = 65;
    var n2 = n;
    while (true) {
        pos -= 1;
        var digit: u8 = @truncate(n2 % radix);
        n2 /= radix;
        if (digit < 10) {
            digit += '0';
        } else {
            digit += 'a' - 10;
        }
        buf1[pos] = digit;
        if (n2 == 0) break;
    }
    const len = 65 - pos;
    @memcpy(buf[0..len], buf1[pos..]);
    return len;
}

// ============================================================
// Scale and round: mantissa × radix^f → 53-bit
// ============================================================

fn scaleByRadixPower(a: *WordInt, radix1: i32, radix_shift: i32, f: i32, is_int: bool, e: i32) i32 {
    var e_offset: i32 = -f * radix_shift;

    if (radix1 != 1) {
        const d: i32 = digits_per_word_table[@intCast(radix1 - 2)];

        if (f >= 0) {
            var b: u64 = 0;
            var n0: i32 = 0;
            var f2 = f;
            while (f2 != 0) {
                const n: i32 = @min(f2, d);
                if (n != n0) {
                    b = powU32(@intCast(radix1), @intCast(n));
                    n0 = n;
                }
                const h = mulByWord(a.used(), @truncate(b), 0);
                if (h != 0) a.grow(h);
                f2 -= n;
            }
        } else {
            var f2 = -f;
            const l: i32 = @divTrunc(f2 + d - 1, d);
            e_offset += l * @as(i32, word_bits);

            var extra_bits: i32 = undefined;
            if (!is_int) {
                extra_bits = @max(e - a.floorLog2(), @as(i32, 0));
            } else {
                extra_bits = @max(2 + e - e_offset, @as(i32, 0));
            }
            e_offset += extra_bits;
            a.shl(@intCast(l * @as(i32, word_bits) + extra_bits));

            var power: NormalizedPower = .{ .value = 0, .inverse = 0, .shift = 0 };
            var n0: i32 = 0;
            var rem: Word = 0;
            while (f2 != 0) {
                const n: i32 = @min(f2, d);
                if (n != n0) {
                    power = normalizedPow(@intCast(radix1), @intCast(n));
                    n0 = n;
                }
                rem |= a.divWordNormalized(power.value, power.inverse, @intCast(power.shift));
                a.stripLeadingZeros();
                f2 -= n;
            }
            a.words[0] |= @intFromBool(rem != 0);
        }
    }

    return e_offset;
}

fn setScaledRounded(tmp1: *WordInt, m: u64, e: i32, radix1: i32, radix_shift: i32, f: i32, mode: RoundMode) void {
    tmp1.setU64(m);
    const e_offset = scaleByRadixPower(tmp1, radix1, radix_shift, f, true, e);
    tmp1.shiftRound(-e + e_offset, mode);
}

/// A binary64 mantissa/exponent pair before `buildFloat64` packs it.
const Rounded = struct { mantissa: u64, exponent: i32 };

fn roundToFloat(a: *WordInt, e_offset: i32, mode: RoundMode) Rounded {
    if (a.isZero()) return .{ .mantissa = 0, .exponent = 0 };

    var e_val = a.floorLog2() + 1 - e_offset;
    const prec1: i32 = 53;
    const e_min: i32 = -1021;
    var prec: i32 = undefined;

    if (e_val < e_min) {
        prec = prec1 - (e_min - e_val);
    } else {
        prec = prec1;
    }

    a.shiftRound(e_val + e_offset - prec, mode);
    var m = a.toU64();
    m <<= @intCast(53 - prec);

    if (m >= (@as(u64, 1) << 53)) {
        m >>= 1;
        e_val += 1;
    }

    return .{ .mantissa = m, .exponent = e_val };
}

fn scaleRoundToFloat(a: *WordInt, radix1: i32, radix_shift: i32, f: i32, mode: RoundMode) Rounded {
    const e_offset = scaleByRadixPower(a, radix1, radix_shift, f, false, 55);
    return roundToFloat(a, e_offset, mode);
}

// ============================================================
// Digit emission and JS toString layout
// ============================================================

fn writeDigits(buf: []u8, a: *WordInt, radix: i32, n_digits1: i32, dot_pos: i32) usize {
    var n_digits = n_digits1;
    const radix_bits: i32 = if ((@as(u32, @bitCast(radix)) & (@as(u32, @bitCast(radix)) - 1)) == 0)
        @as(i32, 31) - clz32(@bitCast(radix))
    else
        0;
    const digits_per_word = digits_per_word_table[@intCast(radix - 2)];

    if (radix_bits != 0) {
        const radix_bits_u5: u5 = @intCast(radix_bits);
        while (true) {
            const n: i32 = @min(n_digits, @as(i32, digits_per_word));
            n_digits -= n;
            const offset: usize = @intCast(n_digits);
            writeU64Bits(buf[offset..], a.words[0], radix_bits_u5, @intCast(n));
            if (n_digits == 0) break;
            a.shrRound(@intCast(digits_per_word * radix_bits), .toward_zero);
        }
    } else {
        while (n_digits != 0) {
            const n: i32 = @min(n_digits, @as(i32, digits_per_word));
            n_digits -= n;
            const r = a.divWord(radix_base_table[@intCast(radix - 2)]);
            const offset: usize = @intCast(n_digits);
            // Write through to `buf`. A `[9]u8` bounce used to sit here,
            // sized only for radix 10 (9 digits/word). Radix 3 writes 20.
            writeWordDigits(buf[offset..][0..@intCast(n)], r, radix, n);
        }
    }

    var len: usize = @intCast(n_digits1);
    if (dot_pos != n_digits1) {
        const dp: usize = @intCast(dot_pos);
        const n1: usize = @intCast(n_digits1);
        const move_len = n1 - dp;
        std.mem.copyBackwards(u8, buf[dp + 1 .. dp + 1 + move_len], buf[dp .. dp + move_len]);
        buf[dp] = '.';
        len += 1;
    }
    return len;
}

/// Rounded digit string before layout: `value = digits × radix^(exp - significant)`.
/// `digits` stay in the caller's `WordInt`; this is only the two-integer scale.
const ScaledDigits = struct {
    significant: i32,
    exp: i32,
};

const Layout = struct {
    digits: *WordInt,
    scale: ScaledDigits,
    radix: RadixSpec,
    n_digits: i32,
    options: FormatOptions,
};

/// Place the already-rounded digits: scientific, `0.00ddd`, or `ddd.ddd` / `ddd000`.
/// `.frac` (`toFixed`) is always fixed-point, even if `exp` is `.auto` / `.enabled`.
/// Returns the length written into `out` (the sign, if any, is the caller's).
fn writeLayout(out: []u8, layout: Layout) usize {
    var q = out;
    const radix = layout.radix.radix;
    const P = layout.scale.significant;
    const E = layout.scale.exp;
    const exp_limit: i32 = if (layout.options.format == .fixed)
        layout.n_digits
    else
        max_format_digits[layout.radix.tableIndex()] + 4;
    const use_exp = layout.options.format != .frac and
        (layout.options.exp == .enabled or (layout.options.exp == .auto and (E <= -6 or E > exp_limit)));

    if (use_exp) {
        q = q[writeDigits(q, layout.digits, radix, P, 1)..];
        var exp = E - 1;
        if (radix == 10) {
            q[0] = 'e';
            q = q[1..];
        } else if (layout.radix.odd_part == 1 and layout.radix.pow2_shift <= 4) {
            exp *= layout.radix.pow2_shift;
            q[0] = 'p';
            q = q[1..];
        } else {
            q[0] = '@';
            q = q[1..];
        }
        if (exp < 0) {
            q[0] = '-';
            q = q[1..];
            exp = -exp;
        } else {
            q[0] = '+';
            q = q[1..];
        }
        q = q[writeU32(q, @intCast(exp))..];
    } else if (E <= 0) {
        q[0] = '0';
        q[1] = '.';
        q = q[2..];
        for (0..@intCast(-E)) |_| {
            q[0] = '0';
            q = q[1..];
        }
        q = q[writeDigits(q, layout.digits, radix, P, P)..];
    } else {
        q = q[writeDigits(q, layout.digits, radix, P, @min(P, E))..];
        for (0..@intCast(@max(E - P, 0))) |_| {
            q[0] = '0';
            q = q[1..];
        }
    }

    return writtenLen(out, q);
}

/// `toFixed` E-estimate can be one high: drop a leading `'0'` that is not `"0."`.
fn stripFracLeadingZero(body: []u8, len: usize) usize {
    if (len >= 2 and body[0] == '0' and body[1] != '.') {
        std.mem.copyForwards(u8, body[0 .. len - 1], body[1..len]);
        return len - 1;
    }
    return len;
}

// ============================================================
// f64 → digits (unrounded scaling for radix-10 shortest; WordInt otherwise)
// ============================================================

const fixed_magnitude_slack: i32 = 10;
const scientific_suffix_len: i32 = 1 + 1 + 6;
const format_len_floor: i32 = 9;

fn floatToTextMaxLen(d: f64, radix: i32, n_digits: i32, options: FormatOptions) usize {
    const spec = RadixSpec.of(radix);
    var n: i32 = 0;

    if (options.format != .frac) {
        n = if (options.format == .free) max_format_digits[spec.tableIndex()] else n_digits;
        if (options.exp == .disabled) {
            const ieee = Ieee64.unpack(d);
            if (ieee.isNonFinite()) {
                n = 0;
            } else {
                n += fixed_magnitude_slack + @as(i32, @intCast(@abs(mulLog2Radix(ieee.biased_exp - 1024, radix))));
            }
        } else {
            n += scientific_suffix_len;
        }
    } else {
        const ieee = Ieee64.unpack(d);
        if (ieee.isNonFinite()) {
            n = 0;
        } else {
            const e = ieee.biased_exp - 1023;
            n = if (e < 0) 1 else 2 + mulLog2Radix(e - 1, radix);
            n += 1 + 1 + 1 + n_digits;
        }
    }
    return @intCast(@max(n, format_len_floor));
}

fn writeNonFinite(buf: []u8, ieee: Ieee64) usize {
    var out = buf;
    if (ieee.frac == 0) {
        if (ieee.negative) {
            out[0] = '-';
            out = out[1..];
        }
        @memcpy(out[0..8], "Infinity");
        out = out[8..];
    } else {
        @memcpy(out[0..3], "NaN");
        out = out[3..];
    }
    return writtenLen(buf, out);
}

fn writeZero(buf: []u8, digits: *WordInt, spec: RadixSpec, n_digits: i32, options: FormatOptions, negative: bool) usize {
    digits.setZero();
    const signed = negative and options.minus_zero;
    if (signed) buf[0] = '-';
    const out = if (signed) buf[1..] else buf;
    return @intFromBool(signed) + writeLayout(out, .{
        .digits = digits,
        .scale = .{
            .significant = switch (options.format) {
                .free => 1,
                .frac => n_digits + 1,
                .fixed => n_digits,
            },
            .exp = 1,
        },
        .radix = spec,
        .n_digits = n_digits,
        .options = options,
    });
}

/// `Format.free` of an exact integer: print the integer digits and skip scaling.
fn writeExactInteger(out: []u8, mantissa: u64, exp: i32, spec: RadixSpec, options: FormatOptions) ?usize {
    if (options.format != .free or options.exp == .enabled) return null;
    if (exp < 1 or exp > 53) return null;
    if ((mantissa & ((@as(u64, 1) << @intCast(53 - exp)) - 1)) != 0) return null;
    return writeU64Radix(out, mantissa >> @intCast(53 - exp), @intCast(spec.radix));
}

/// Shortest digit string that still round-trips to `(m, e)`.
const ShortestDecimal = struct { mantissa: u64, exponent: i32 };

inline fn ryuMulShift64(m: u64, mul: [2]u64, j: u32) u64 {
    // j is always in (64, 128) for binary64.
    const b0 = @as(u128, m) * mul[0];
    const b2 = @as(u128, m) * mul[1];
    return @intCast(((b0 >> 64) + b2) >> @intCast(j - 64));
}

inline fn ryuLog10Pow2(e: u32) u32 {
    return @intCast((@as(u64, e) * 169464822037455) >> 49);
}

inline fn ryuLog10Pow5(e: u32) u32 {
    return @intCast((@as(u64, e) * 196742565691928) >> 48);
}

inline fn ryuPow5Bits(e: u32) u32 {
    return @intCast(((@as(u64, e) * 163391164108059) >> 46) + 1);
}

fn ryuPow5Factor(value_in: u64) u32 {
    var value = value_in;
    var count: u32 = 0;
    while (value > 0) : ({
        count += 1;
        value /= 5;
    }) {
        if (value % 5 != 0) return count;
    }
    return 0;
}

inline fn ryuMultipleOfPowerOf5(value: u64, p: u32) bool {
    return ryuPow5Factor(value) >= p;
}

inline fn ryuMultipleOfPowerOf2(value: u64, p: u32) bool {
    return (value & ((@as(u64, 1) << @intCast(p)) - 1)) == 0;
}

/// Ryu shortest round-trip decimal for a finite, non-zero binary64:
/// `mantissa * 10^exponent`, the shortest digit string that parses back to
/// the same double and, among those, the closest (ties to even). Same
/// answer as `shortestRadixScale` in radix 10, without the `WordInt` trials.
/// Structure follows the reference `d2d` (Adams 2018).
fn shortestDecimalRyu(ieee: Ieee64) ShortestDecimal {
    const mantissa_bits = 52;
    const bias = 1023;
    const ieee_mantissa = ieee.frac;
    const ieee_exponent: u32 = @intCast(ieee.biased_exp);

    var e2: i32 = undefined;
    var m2: u64 = undefined;
    if (ieee_exponent == 0) {
        e2 = 1 - bias - mantissa_bits - 2;
        m2 = ieee_mantissa;
    } else {
        e2 = @as(i32, @intCast(ieee_exponent)) - bias - mantissa_bits - 2;
        m2 = (@as(u64, 1) << mantissa_bits) | ieee_mantissa;
    }
    const accept_bounds = (m2 & 1) == 0;

    // Interval of decimals that round to this double, scaled by 4.
    const mv = 4 * m2;
    const mm_shift: u1 = @intFromBool(ieee_mantissa != 0 or ieee_exponent <= 1);

    var vr: u64 = undefined;
    var vp: u64 = undefined;
    var vm: u64 = undefined;
    var e10: i32 = undefined;
    var vm_is_trailing_zeros = false;
    var vr_is_trailing_zeros = false;
    if (e2 >= 0) {
        const q: u32 = ryuLog10Pow2(@intCast(e2)) - @intFromBool(e2 > 3);
        e10 = @intCast(q);
        const k: i32 = @intCast(RYU_POW5_INV_BITCOUNT + ryuPow5Bits(q) - 1);
        const i: u32 = @intCast(-e2 + @as(i32, @intCast(q)) + k);
        const pow5 = ryu_pow5_inv_split[q];
        vr = ryuMulShift64(mv, pow5, i);
        vp = ryuMulShift64(mv + 2, pow5, i);
        vm = ryuMulShift64(mv - 1 - mm_shift, pow5, i);
        if (q <= 21) {
            if (mv % 5 == 0) {
                vr_is_trailing_zeros = ryuMultipleOfPowerOf5(mv, q);
            } else if (accept_bounds) {
                vm_is_trailing_zeros = ryuMultipleOfPowerOf5(mv - 1 - mm_shift, q);
            } else {
                vp -= @intFromBool(ryuMultipleOfPowerOf5(mv + 2, q));
            }
        }
    } else {
        const q: u32 = ryuLog10Pow5(@intCast(-e2)) - @intFromBool(-e2 > 1);
        e10 = @as(i32, @intCast(q)) + e2;
        const i: i32 = -e2 - @as(i32, @intCast(q));
        const k: i32 = @as(i32, @intCast(ryuPow5Bits(@intCast(i)))) - RYU_POW5_BITCOUNT;
        const j: u32 = @intCast(@as(i32, @intCast(q)) - k);
        const pow5 = ryu_pow5_split[@intCast(i)];
        vr = ryuMulShift64(mv, pow5, j);
        vp = ryuMulShift64(mv + 2, pow5, j);
        vm = ryuMulShift64(mv - 1 - mm_shift, pow5, j);
        if (q <= 1) {
            vr_is_trailing_zeros = true;
            if (accept_bounds) {
                vm_is_trailing_zeros = mm_shift == 1;
            } else {
                vp -= 1;
            }
        } else if (q < 63) {
            vr_is_trailing_zeros = ryuMultipleOfPowerOf2(mv, q);
        }
    }

    // Shortest representation inside the interval.
    var removed: i32 = 0;
    var last_removed_digit: u8 = 0;
    if (vm_is_trailing_zeros or vr_is_trailing_zeros) {
        while (vp / 10 > vm / 10) {
            vm_is_trailing_zeros = vm_is_trailing_zeros and vm % 10 == 0;
            vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0;
            last_removed_digit = @intCast(vr % 10);
            vr /= 10;
            vp /= 10;
            vm /= 10;
            removed += 1;
        }
        if (vm_is_trailing_zeros) {
            while (vm % 10 == 0) {
                vr_is_trailing_zeros = vr_is_trailing_zeros and last_removed_digit == 0;
                last_removed_digit = @intCast(vr % 10);
                vr /= 10;
                vp /= 10;
                vm /= 10;
                removed += 1;
            }
        }
        if (vr_is_trailing_zeros and last_removed_digit == 5 and vr % 2 == 0) {
            last_removed_digit = 4; // exactly halfway, round to even
        }
        const round_up = (vr == vm and (!accept_bounds or !vm_is_trailing_zeros)) or last_removed_digit >= 5;
        return .{ .mantissa = vr + @intFromBool(round_up), .exponent = e10 + removed };
    }
    // Common case: no trailing-zero bookkeeping needed.
    while (vp / 10 > vm / 10) {
        last_removed_digit = @intCast(vr % 10);
        vr /= 10;
        vp /= 10;
        vm /= 10;
        removed += 1;
    }
    const round_up = vr == vm or last_removed_digit >= 5;
    return .{ .mantissa = vr + @intFromBool(round_up), .exponent = e10 + removed };
}

// Cox, "Floating-Point Printing and Parsing Can Be Simple And Fast".
// Adapted from Go's internal/strconv/uscale.go (The Go Authors, see LICENSE).
// A normalized power of ten, rounded upward to 128 bits and represented
// as hi * 2^64 - lo. Powers of two in 10^p disappear on normalization.
const DecimalPower = struct { hi: u64, lo: u64 };
const shortest_min_power = -292;
const shortest_powers = lookup_table.store(".rodata.zjs.decimal", blk: {
    @setEvalBranchQuota(2_000_000);
    const Big = u1024;
    var powers: [324 - shortest_min_power + 1]DecimalPower = undefined;
    var five: Big = 1;
    for (0..325) |magnitude| {
        const bits = @bitSizeOf(Big) - @as(usize, @clz(five));
        const normalized: Big = if (bits <= 128)
            five << @intCast(128 - bits)
        else
            ((five - 1) >> @intCast(bits - 128)) + 1;
        powers[magnitude + (-shortest_min_power)] = decimalPower(normalized);
        if (magnitude > 0 and magnitude <= -shortest_min_power) {
            const numerator = @as(Big, 1) << @intCast(127 + bits);
            powers[-shortest_min_power - magnitude] = decimalPower((numerator - 1) / five + 1);
        }
        five *= 5;
    }
    break :blk powers;
});

fn decimalPower(comptime value: comptime_int) DecimalPower {
    const low: u64 = @truncate(value);
    return .{ .hi = @as(u64, @intCast(value >> 64)) + @intFromBool(low != 0), .lo = 0 -% low };
}

// The low two bits retain the half and sticky bits until final rounding.
fn unroundedScale(x: u64, power: DecimalPower, shift: u6) u64 {
    const product = @as(u128, x) * power.hi;
    const high: u64 = @truncate(product >> 64);
    const truncated = high >> shift;
    if (truncated << shift != high) return truncated | 1;
    const middle: u64 = @truncate(product);
    const correction: u64 = @truncate((@as(u128, x) * power.lo) >> 64);
    const corrected = high - @intFromBool(middle < correction);
    return (corrected >> shift) | @intFromBool(middle -% correction > 1);
}

fn shortestDecimalUnrounded(ieee: Ieee64) ShortestDecimal {
    const normal = ieee.biased_exp != 0;
    const raw: u64 = ieee.frac | (@as(u64, @intFromBool(normal)) << 52);
    const shift: u6 = @intCast(@clz(raw)); // finite, nonzero
    const exponent = @as(i32, @max(ieee.biased_exp, 1)) - 1075;
    const center = raw << shift;
    const half_spacing = @as(u64, 1) << (shift - 1);
    const asymmetric = ieee.frac == 0 and ieee.biased_exp > 1;
    const log_width = if (asymmetric) (exponent * 631305 - 261663) >> 21 else (exponent * 78913) >> 18;
    const p = -log_width;
    const power = shortest_powers[@intCast(p - shortest_min_power)];
    const right: u6 = @intCast(-(exponent - shift + ((p * 108853) >> 15) + 3));
    const odd = raw & 1;
    const lower = (unroundedScale(center - (half_spacing >> @intFromBool(asymmetric)), power, right) + odd + 3) >> 2;
    const upper = (unroundedScale(center + half_spacing, power, right) - odd) >> 2;
    const shorter = upper / 10;
    if (shorter * 10 >= lower) return .{ .mantissa = shorter, .exponent = 1 - p };
    if (lower == upper) return .{ .mantissa = lower, .exponent = -p };
    const u = unroundedScale(center, power, right);
    return .{ .mantissa = (u + 1 + ((u >> 2) & 1)) >> 2, .exponent = -p };
}

/// Radix-10 shortest via unrounded scaling: digits into `tmp1`.
/// value = digits × 10^(exp - significant).
fn shortestDecimalScale(tmp1: *WordInt, ieee: Ieee64) ScaledDigits {
    var dec = shortestDecimalUnrounded(ieee);
    while (dec.mantissa % 10 == 0) {
        dec.mantissa /= 10;
        dec.exponent += 1;
    }
    var P: i32 = 1;
    var scale: u64 = 10;
    while (scale <= dec.mantissa) : (scale *= 10) P += 1;
    tmp1.setU64(dec.mantissa);
    return .{ .significant = P, .exp = dec.exponent + P };
}

fn shortestRadixScale(tmp1: *WordInt, m: u64, e: i32, spec: RadixSpec) ScaledDigits {
    const radix = spec.radix;
    const radix1 = spec.odd_part;
    const radix_shift = spec.pow2_shift;
    const P_max: i32 = max_format_digits[spec.tableIndex()];
    const E0 = 1 + mulLog2Radix(e - 1, radix);
    var E_found: i32 = 0;
    var P_found: i32 = 0;
    var mant_found: u64 = 0;
    var P = P_max;

    while (true) {
        var E = E0;
        while (true) {
            setScaledRounded(tmp1, m, e - 53, radix1, radix_shift, P - E, .nearest_even);
            const mant = tmp1.toU64();
            const mant_max1 = powU32(@intCast(radix), @intCast(P));
            if (mant < mant_max1) break;
            E += 1;
        }
        var mant2 = tmp1.toU64();
        const r: u32 = @intCast(radix);
        while (mant2 != 0 and (mant2 % r) == 0) {
            mant2 /= r;
            P -= 1;
        }
        if (P_found == 0) {
            P_found = P;
            E_found = E;
            mant_found = mant2;
            if (P == 1) break;
            P -= 1;
            continue;
        }
        tmp1.setU64(mant2);
        const rounded = scaleRoundToFloat(tmp1, radix1, radix_shift, E - P, .nearest_even);
        if (rounded.mantissa == m and rounded.exponent == e) {
            P_found = P;
            E_found = E;
            mant_found = mant2;
            if (P == 1) break;
            P -= 1;
        } else {
            break;
        }
    }
    tmp1.setU64(mant_found);
    return .{ .significant = P_found, .exp = E_found };
}

/// `n_digits` places after the point (`toFixed`). `E_est` can be one high;
/// `stripFracLeadingZero` after `writeLayout` drops that extra `'0'`.
fn scaleFrac(tmp1: *WordInt, m: u64, e: i32, E_est: i32, spec: RadixSpec, n_digits: i32) ScaledDigits {
    setScaledRounded(tmp1, m, e - 53, spec.odd_part, spec.pow2_shift, n_digits, .nearest_away);
    const tot = @max(E_est + 1, @as(i32, 1)) + n_digits;
    const dot = @max(E_est + 1, @as(i32, 1));
    return .{ .significant = tot, .exp = dot };
}

/// `P` significant digits. Returns the adjusted exponent.
fn adjustFixedExp(tmp1: *WordInt, mant_max: *WordInt, m: u64, e: i32, E_in: i32, spec: RadixSpec, P: i32) i32 {
    var E = E_in;
    mant_max.setU64(1);
    const pow_shift = scaleByRadixPower(mant_max, spec.odd_part, spec.pow2_shift, P, false, 0);
    mant_max.shiftRound(pow_shift, .toward_zero);

    while (true) {
        setScaledRounded(tmp1, m, e - 53, spec.odd_part, spec.pow2_shift, P - E, .nearest_away);
        if (tmp1.order(mant_max) == .lt) break;
        E += 1;
    }
    return E;
}

fn floatToText(buf: []u8, d: f64, radix: i32, n_digits: i32, options: FormatOptions) usize {
    var digits: WordInt = undefined;
    var scratch: WordInt = undefined;

    const spec = RadixSpec.of(radix);
    const ieee = Ieee64.unpack(d);

    if (ieee.isNonFinite()) return writeNonFinite(buf, ieee);
    if (ieee.isZero()) return writeZero(buf, &digits, spec, n_digits, options, ieee.negative);

    const signed = ieee.negative;
    if (signed) buf[0] = '-';
    const out = if (signed) buf[1..] else buf;
    const prefix: usize = @intFromBool(signed);

    const norm = ieee.normalized();
    if (writeExactInteger(out, norm.mantissa, norm.exp, spec, options)) |len| {
        return prefix + len;
    }

    const m = norm.mantissa;
    const e = norm.exp;
    const e_est = 1 + mulLog2Radix(e - 1, radix);
    const scale: ScaledDigits = switch (options.format) {
        .free => if (radix == 10)
            shortestDecimalScale(&digits, ieee)
        else
            shortestRadixScale(&digits, m, e, spec),
        .frac => scaleFrac(&digits, m, e, e_est, spec, n_digits),
        .fixed => .{
            .significant = n_digits,
            .exp = adjustFixedExp(&digits, &scratch, m, e, e_est, spec, n_digits),
        },
    };

    var len = writeLayout(out, .{
        .digits = &digits,
        .scale = scale,
        .radix = spec,
        .n_digits = n_digits,
        .options = options,
    });
    if (options.format == .frac) len = stripFracLeadingZero(out, len);
    return prefix + len;
}

// ============================================================
// digits → f64 (Clinger / Eisel-Lemire / WordInt)
// ============================================================

/// True when all eight bytes of the little-endian word are '0'..'9'.
inline fn isEightAsciiDigits(v: u64) bool {
    const a = v +% 0x4646_4646_4646_4646;
    const b = v -% 0x3030_3030_3030_3030;
    return ((a | b) & 0x8080_8080_8080_8080) == 0;
}

/// Value of eight ASCII digits held little-endian in `v` (first byte is the
/// most significant digit). Standard SWAR reduction: pairs, then quads, then
/// the two halves. Precondition: `isEightAsciiDigits(v)`.
inline fn parseEightAsciiDigits(v_in: u64) u64 {
    var v = v_in -% 0x3030_3030_3030_3030;
    v = (v * 10) + (v >> 8);
    const mask: u64 = 0x0000_00ff_0000_00ff;
    const v1 = (v & mask) *% 0x000f_4240_0000_0064;
    const v2 = ((v >> 16) & mask) *% 0x0000_2710_0000_0001;
    return @as(u32, @truncate((v1 +% v2) >> 32));
}

inline fn toDigit(c: u8) i32 {
    return switch (c) {
        '0'...'9' => @as(i32, c) - '0',
        'A'...'Z' => @as(i32, c) - 'A' + 10,
        'a'...'z' => @as(i32, c) - 'a' + 10,
        else => 36,
    };
}

const ExponentScan = struct {
    i: usize,
    expn: i32 = 0,
    overflow: bool = false,
    is_bin_exp: bool = false,
};

fn parseExponent(
    str: []const u8,
    i_in: usize,
    after_sign: usize,
    radix: i32,
    radix_bits: i32,
    flags: ParseFlags,
    sep: ?u8,
) ExponentScan {
    if (flags.int_only or i_in >= str.len or i_in == after_sign) {
        return .{ .i = i_in };
    }

    const c0 = str[i_in];
    const has_exp = (radix == 10 and (c0 == 'e' or c0 == 'E')) or
        (radix != 10 and flags.accept_radix_fraction and (c0 == '@' or (radix_bits >= 1 and radix_bits <= 4 and (c0 == 'p' or c0 == 'P'))));
    if (!has_exp) return .{ .i = i_in };

    var i = i_in + 1;
    var exp_is_neg = false;
    if (i < str.len and str[i] == '+') {
        i += 1;
    } else if (i < str.len and str[i] == '-') {
        exp_is_neg = true;
        i += 1;
    }
    // An exponent marker without digits is not part of the number
    // (`parseFloat("1e")` is 1).
    if (i >= str.len or toDigit(str[i]) >= 10) {
        return .{ .i = i_in };
    }

    var expn = toDigit(str[i]);
    i += 1;
    var expn_overflow = false;
    while (i < str.len) {
        if (sep) |s| {
            if (str[i] == s and i + 1 < str.len and toDigit(str[i + 1]) < 10)
                i += 1;
        }
        const c1 = toDigit(str[i]);
        if (c1 >= 10) break;
        if (!expn_overflow) {
            if (expn > (@as(i32, std.math.maxInt(i32)) - 2 - 9) / 10) {
                expn_overflow = true;
            } else {
                expn = expn * 10 + c1;
            }
        }
        i += 1;
    }
    if (exp_is_neg) expn = -expn;
    return .{
        .i = i,
        .expn = expn,
        .overflow = expn_overflow,
        .is_bin_exp = (c0 == 'p' or c0 == 'P'),
    };
}

/// Binary64 bits of `mant * 10^exp10` when both operands are exact binary64
/// values, so the one IEEE operation is the one rounding. Covers every
/// literal with at most 15 digits and |exp10| <= 22, plus the "disguised"
/// case where shifting digits into the mantissa keeps it below 2^53.
fn convertClinger(mant: u64, exp10: i32) ?u64 {
    const max_mant: u64 = @as(u64, 1) << 53;
    if (mant > max_mant) return null;
    var m = mant;
    var e = exp10;
    if (e > CLINGER_MAX_EXP10) {
        // Disguised fast path: move digits from the exponent into the
        // mantissa while it stays below 2^53. 10^16 already exceeds 2^53,
        // so larger shifts cannot work (and 10^20 would not fit a u64).
        const shift = e - CLINGER_MAX_EXP10;
        if (shift > 15) return null;
        var pow10: u64 = 1;
        for (0..@intCast(shift)) |_| pow10 *= 10;
        const scaled = @mulWithOverflow(m, pow10);
        if (scaled[1] != 0 or scaled[0] > max_mant) return null;
        m = scaled[0];
        e = CLINGER_MAX_EXP10;
    } else if (e < -CLINGER_MAX_EXP10) {
        return null;
    }
    const f: f64 = @floatFromInt(m);
    const r = if (e < 0) f / clinger_pow10[@intCast(-e)] else f * clinger_pow10[@intCast(e)];
    return @bitCast(r);
}

/// Eisel-Lemire (Lemire 2021, "Number Parsing at a Gigabyte per Second",
/// sections 5-6): binary64 bits of `w * 10^q` for any 64-bit `w`, or null
/// when the 128-bit product cannot prove the rounding and WordInt must
/// decide. Structure follows the reference implementation in fast_float.
fn convertEiselLemire(q: i32, w_in: u64) ?u64 {
    const mantissa_bits = 52;
    const min_exp2 = -1023;
    const infinite_power = 0x7ff;
    var w = w_in;
    if (w == 0 or q < EL_Q_MIN) return 0;
    if (q > EL_Q_MAX) return @as(u64, infinite_power) << mantissa_bits;

    const lz: u6 = @intCast(@clz(w));
    w <<= lz;

    // 128-bit approximation of w * 5^q; a second multiply only when the
    // low word does not settle the bits we keep (mantissa + 3 precision).
    const mask: u64 = 0xffff_ffff_ffff_ffff >> (mantissa_bits + 3);
    const pow5 = el_pow5_128[@intCast(q - EL_Q_MIN)];
    var prod: u128 = @as(u128, w) * pow5[0];
    var hi: u64 = @truncate(prod >> 64);
    var lo: u64 = @truncate(prod);
    if (hi & mask == mask) {
        prod = @as(u128, w) * pow5[1];
        const second_hi: u64 = @truncate(prod >> 64);
        lo +%= second_hi;
        if (second_hi > lo) hi += 1;
    }
    if (lo == 0xffff_ffff_ffff_ffff and (q < -27 or q > 55)) return null;

    const upper_bit: i32 = @intCast(hi >> 63);
    const drop: u6 = @intCast(upper_bit + 64 - mantissa_bits - 3);
    var mantissa: u64 = hi >> drop;
    var power2: i32 = ((q *% (152170 + 65536)) >> 16) + 63 + upper_bit - @as(i32, lz) - min_exp2;
    if (power2 <= 0) {
        if (-power2 + 1 >= 64) return 0;
        mantissa >>= @intCast(-power2 + 1);
        mantissa += mantissa & 1;
        mantissa >>= 1;
        const carried: u64 = @intFromBool(mantissa >= (@as(u64, 1) << mantissa_bits));
        return (carried << mantissa_bits) | (mantissa & ((@as(u64, 1) << mantissa_bits) - 1));
    }
    // Exact halfway between two binary64 values with an even basis: do not
    // round up. Only possible when 5^q fits in 64 bits (q in [-4, 23]).
    if (lo <= 1 and q >= -4 and q <= 23 and mantissa & 3 == 1 and (mantissa << drop) == hi) {
        mantissa &= ~@as(u64, 1);
    }
    mantissa += mantissa & 1;
    mantissa >>= 1;
    if (mantissa >= (@as(u64, 2) << mantissa_bits)) {
        mantissa = @as(u64, 1) << mantissa_bits;
        power2 += 1;
    }
    mantissa &= ~(@as(u64, 1) << mantissa_bits);
    if (power2 >= infinite_power) return @as(u64, infinite_power) << mantissa_bits;
    return (@as(u64, @intCast(power2)) << mantissa_bits) | mantissa;
}

/// Digits of a decimal mantissa that did not fill a whole word yet.
const PendingWord = struct { word: Word, digit_count: i32 };

/// Push the full words of `mant` into `words` and return the partial tail.
fn replayMantissa(words: *WordInt, mant: u64, digit_count: i32) PendingWord {
    const digits_per_word: i32 = 9;
    const radix_base: Word = 1_000_000_000;
    var full_words = @divTrunc(digit_count, digits_per_word);
    const tail_digits = @rem(digit_count, digits_per_word);
    const tail_pow: u64 = @intFromFloat(clinger_pow10[@intCast(tail_digits)]);
    var head: u64 = mant / tail_pow;
    var divisor: u64 = 1;
    var k: i32 = 1;
    while (k < full_words) : (k += 1) divisor *= radix_base;
    while (full_words > 0) : (full_words -= 1) {
        words.mulBaseAdd(radix_base, @truncate(head / divisor));
        head %= divisor;
        divisor /= radix_base;
    }
    return .{ .word = @truncate(mant % tail_pow), .digit_count = tail_digits };
}

/// Replay `mant` and flush the leftover word. Convert's only u64 → `WordInt` path.
fn flushDecimalMantissa(words: *WordInt, mant: u64, digit_count: i32) void {
    const pending = replayMantissa(words, mant, digit_count);
    if (pending.digit_count != 0) {
        words.mulBaseAdd(@truncate(powU32(10, @intCast(pending.digit_count))), pending.word);
    }
}

/// Radix-10 conversion for inputs whose significant digits fit `mant`
/// (at most FAST_MANTISSA_DIGITS). Null means "let WordInt decide".
fn convertDecimalFast(mant: u64, exp10: i32) ?u64 {
    if (convertClinger(mant, exp10)) |bits| return bits;
    return convertEiselLemire(exp10, mant);
}

/// Grammar scan: bytes consumed and the digit/exponent payload. `words` is
/// filled during the scan only when digits spill past a `u64` or the radix
/// is not 10. Convert owns the u64 → `WordInt` fallback.
const ScannedNumber = struct {
    consumed: usize,
    negative: bool,
    infinity: bool = false,
    spec: RadixSpec,
    mant: u64 = 0,
    digit_count: i32 = 0,
    expn_offset: i32 = 0,
    expn: i32 = 0,
    expn_overflow: bool = false,
    is_bin_exp: bool = false,
};

fn convertWordIntToBits(words: *WordInt, scan: ScannedNumber) u64 {
    if (scan.digit_count == 0) return 0;
    if (scan.expn_overflow) {
        return if (scan.expn < 0) 0 else @as(u64, 0x7ff) << 52;
    }

    const spec = scan.spec;
    if (spec.bit_width != 0) {
        var expn_adj = scan.expn;
        if (!scan.is_bin_exp) expn_adj *= spec.bit_width;
        expn_adj -= scan.expn_offset * spec.bit_width;
        const expn1 = expn_adj + scan.digit_count * spec.bit_width;
        if (expn1 >= 1024 + spec.bit_width) return @as(u64, 0x7ff) << 52;
        if (expn1 <= -1075) return 0;
        const rounded = roundToFloat(words, -expn_adj, .nearest_even);
        return buildFloat64(rounded.mantissa, rounded.exponent);
    }

    const expn_adj = scan.expn - scan.expn_offset;
    const expn1 = expn_adj + scan.digit_count;
    if (expn1 >= max_exponent[spec.tableIndex()] + 1) return @as(u64, 0x7ff) << 52;
    if (expn1 <= min_exponent[spec.tableIndex()]) return 0;
    const rounded = scaleRoundToFloat(words, spec.odd_part, spec.pow2_shift, expn_adj, .nearest_even);
    return buildFloat64(rounded.mantissa, rounded.exponent);
}

fn convertScanned(scan: ScannedNumber, words: *WordInt) u64 {
    if (scan.infinity) return @as(u64, 0x7ff) << 52;
    if (scan.spec.radix == 10 and scan.digit_count > 0 and scan.digit_count <= FAST_MANTISSA_DIGITS) {
        if (!scan.expn_overflow) {
            if (convertDecimalFast(scan.mant, scan.expn - scan.expn_offset)) |bits| {
                return bits;
            }
        }
        flushDecimalMantissa(words, scan.mant, scan.digit_count);
    }
    return convertWordIntToBits(words, scan);
}

fn buildFloat64(m: u64, e: i32) u64 {
    if (m == 0) return 0;
    if (e > 1024) return @as(u64, 0x7ff) << 52;
    if (e < -1073) return 0;
    if (e < -1021) {
        return m >> @intCast(-e - 1021);
    }
    return (@as(u64, @intCast(e + 1022)) << 52) | (m & ((@as(u64, 1) << 52) - 1));
}

fn finishParse(bits: u64, negative: bool, consumed: usize) Parsed {
    const signed = bits | (@as(u64, @intFromBool(negative)) << 63);
    return .{ .value = uint64AsFloat64(signed), .len = consumed };
}

const SignScan = struct {
    after_sign: usize,
    negative: bool,
};

fn takeSign(str: []const u8) SignScan {
    if (str.len > 0 and str[0] == '+') return .{ .after_sign = 1, .negative = false };
    if (str.len > 0 and str[0] == '-') return .{ .after_sign = 1, .negative = true };
    return .{ .after_sign = 0, .negative = false };
}

const PrefixScan = struct {
    i: usize,
    radix: i32,
    sep: ?u8,
    infinity: bool = false,
};

/// Prefix rules: `0x`/`0o`/`0b`, legacy `0777`, or `Infinity`.
fn consumePrefix(str: []const u8, i_in: usize, radix_arg: i32, flags: ParseFlags, sep_in: ?u8) ?PrefixScan {
    var i = i_in;
    var radix = radix_arg;
    const signed = i_in != 0;

    if (i < str.len and str[i] == '0' and (!signed or flags.accept_prefix_after_sign)) {
        // `| 0x20` folds only X/O/B. A failed letter gate is not an octal digit,
        // so it stays `no_prefix`. Legacy octal still reads the raw byte.
        var no_prefix = true;
        if (i + 1 < str.len) {
            const mark = str[i + 1];
            switch (mark | 0x20) {
                'x' => if (radix == 0 or radix == 16) {
                    i += 2;
                    radix = 16;
                    no_prefix = false;
                },
                'o' => if (radix == 0 and flags.accept_bin_oct) {
                    i += 2;
                    radix = 8;
                    no_prefix = false;
                },
                'b' => if (radix == 0 and flags.accept_bin_oct) {
                    i += 2;
                    radix = 2;
                    no_prefix = false;
                },
                else => {},
            }
        }
        if (!no_prefix) {
            if (i >= str.len or toDigit(str[i]) >= radix) return null;
        }
    } else if (!flags.int_only and i + 8 <= str.len and std.mem.eql(u8, str[i..][0..8], "Infinity")) {
        return .{ .i = i + 8, .radix = radix, .sep = sep_in, .infinity = true };
    }

    if (radix == 0) radix = 10;
    return .{ .i = i, .radix = radix, .sep = sep_in };
}

fn canTakeDot(str: []const u8, i: usize, after_sign: usize, radix: i32, flags: ParseFlags) bool {
    return i < str.len and str[i] == '.' and
        (i != after_sign or (i + 1 < str.len and toDigit(str[i + 1]) < radix)) and
        !flags.int_only and (radix == 10 or flags.accept_radix_fraction);
}

const DigitCursor = struct {
    i: usize,
    pos: i32,
    dot_pos: i32,
};

fn skipLeadingZeros(
    str: []const u8,
    cur: DigitCursor,
    after_sign: usize,
    radix: i32,
    flags: ParseFlags,
    sep: ?u8,
) DigitCursor {
    var next = cur;
    while (next.i < str.len) {
        if (canTakeDot(str, next.i, after_sign, radix, flags)) {
            if (next.dot_pos >= 0) break;
            next.dot_pos = next.pos;
            next.i += 1;
        }
        if (sep) |s| {
            if (next.i != after_sign and next.i < str.len and str[next.i] == s and
                next.i + 1 < str.len and str[next.i + 1] == '0')
                next.i += 1;
        }
        if (next.i >= str.len or str[next.i] != '0') break;
        next.i += 1;
        next.pos += 1;
    }
    return next;
}

fn absorbDecimalDigits(p: []const u8, pos: i32, digit_count: i32, mant: u64) struct { bytes: usize, pos: i32, digit_count: i32, mant: u64 } {
    var rest = p;
    var at = pos;
    var count = digit_count;
    var acc = mant;
    while (rest.len >= 8 and count + 8 <= FAST_MANTISSA_DIGITS) {
        const word = std.mem.readInt(u64, rest[0..8], .little);
        if (!isEightAsciiDigits(word)) break;
        acc = acc * 100_000_000 + parseEightAsciiDigits(word);
        count += 8;
        at += 8;
        rest = rest[8..];
    }
    while (rest.len > 0 and count < FAST_MANTISSA_DIGITS) {
        const d = rest[0] -% '0';
        if (d > 9) break;
        acc = acc * 10 + d;
        count += 1;
        at += 1;
        rest = rest[1..];
    }
    return .{ .bytes = p.len - rest.len, .pos = at, .digit_count = count, .mant = acc };
}

fn scanNumber(str: []const u8, radix_arg: u8, flags: ParseFlags, words: *WordInt) ?ScannedNumber {
    const sign = takeSign(str);
    const after_sign = sign.after_sign;
    var sep: ?u8 = if (flags.accept_underscores) '_' else null;

    const prefix = consumePrefix(str, after_sign, radix_arg, flags, sep) orelse return null;
    if (prefix.infinity) {
        return .{
            .consumed = prefix.i,
            .negative = sign.negative,
            .infinity = true,
            .spec = RadixSpec.of(if (prefix.radix == 0) 10 else prefix.radix),
        };
    }
    sep = prefix.sep;
    const radix = prefix.radix;
    const spec = RadixSpec.of(radix);

    var cur_word: Word = 0;
    var digit_count: i32 = 0;
    var word_digit_count: i32 = 0;
    const max_digits: i32 = max_parse_digits[spec.tableIndex()];
    const digits_per_word: i32 = digits_per_word_table[spec.tableIndex()];
    const radix_base: Word = radix_base_table[spec.tableIndex()];

    words.setZero();
    var extra_digits: Word = 0;
    var mant: u64 = 0;

    var cur = skipLeadingZeros(str, .{ .i = prefix.i, .pos = 0, .dot_pos = -1 }, after_sign, radix, flags, sep);
    const sig_pos = cur.pos;

    while (cur.i < str.len) {
        if (canTakeDot(str, cur.i, after_sign, radix, flags)) {
            if (cur.dot_pos >= 0) break;
            cur.dot_pos = cur.pos;
            cur.i += 1;
        }
        if (sep) |s| {
            if (cur.i != after_sign and cur.i + 1 < str.len and str[cur.i] == s and toDigit(str[cur.i + 1]) < radix)
                cur.i += 1;
        }

        if (cur.i >= str.len) break;
        // Radix 10: swallow a run of digit bytes into `mant` while they fit.
        // A digit byte is never '.' or the separator, so this equals the same
        // number of trips through the generic body; whatever stops the run is
        // handled there.
        if (radix == 10) {
            const eaten = absorbDecimalDigits(str[cur.i..], cur.pos, digit_count, mant);
            cur.i += eaten.bytes;
            cur.pos = eaten.pos;
            digit_count = eaten.digit_count;
            mant = eaten.mant;
            if (eaten.bytes != 0) continue;
        }
        const c = toDigit(str[cur.i]);
        if (c >= radix) break;
        cur.i += 1;
        cur.pos += 1;
        if (digit_count < max_digits) {
            // Radix 10 only reaches here once `mant` is full: hand its digits
            // to the `WordInt` and continue grouping digits by word.
            if (radix == 10 and digit_count == FAST_MANTISSA_DIGITS) {
                const pending = replayMantissa(words, mant, digit_count);
                cur_word = pending.word;
                word_digit_count = pending.digit_count;
            }
            cur_word = cur_word * @as(Word, @intCast(radix)) + @as(Word, @intCast(c));
            word_digit_count += 1;
            if (word_digit_count == digits_per_word) {
                words.mulBaseAdd(radix_base, cur_word);
                cur_word = 0;
                word_digit_count = 0;
            }
            digit_count += 1;
        } else {
            extra_digits |= @as(Word, @intCast(c));
        }
    }

    if (word_digit_count != 0) {
        words.mulBaseAdd(@truncate(powU32(@intCast(radix), @intCast(word_digit_count))), cur_word);
    }

    var expn_offset: i32 = 0;
    var dot_pos = cur.dot_pos;
    if (digit_count != 0) {
        if (dot_pos < 0) dot_pos = cur.pos;
        expn_offset = sig_pos + digit_count - dot_pos;
    }

    if (spec.bit_width != 0 and extra_digits != 0) {
        words.words[0] |= 1;
    }

    const exp = parseExponent(str, cur.i, after_sign, radix, spec.bit_width, flags, sep);
    if (exp.i == after_sign) return null;

    return .{
        .consumed = exp.i,
        .negative = sign.negative,
        .spec = spec,
        .mant = mant,
        .digit_count = digit_count,
        .expn_offset = expn_offset,
        .expn = exp.expn,
        .expn_overflow = exp.overflow,
        .is_bin_exp = exp.is_bin_exp,
    };
}

/// Text → binary64 kernel.
/// Returns the value and bytes consumed, or null when no number starts at `str`.
noinline fn textToFloat(str: []const u8, radix_arg: u8, flags: ParseFlags) ?Parsed {
    var words: WordInt = undefined;
    const scan = scanNumber(str, radix_arg, flags, &words) orelse return null;
    return finishParse(convertScanned(scan, &words), scan.negative, scan.consumed);
}

// ============================================================
// Tests
// ============================================================

test "WordInt shl and shrRound toward_zero invert aligned shifts" {
    var a: WordInt = undefined;
    a.setU64(0x1234_5678_9abc_def0);
    a.shl(40);
    a.shrRound(40, .toward_zero);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), a.toU64());
    a.shiftRound(-7, .toward_zero);
    a.shiftRound(7, .toward_zero);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), a.toU64());
    try std.testing.expect(a.order(&a) == .eq);
    a.setZero();
    try std.testing.expect(a.isZero());
}

test "formatNumber and parseNumberExact" {
    const n = parseNumberExact("12.5", 10, .{}).?;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("12.5", try formatNumber(&buf, n));
    try std.testing.expect(std.math.isPositiveInf(parseNumberExact("+Infinity", 10, .{}).?));
}

test "parseNumberPrefix agrees with decimal conversion at integer boundaries" {
    const inputs = [_][]const u8{
        "0",                "-0",               "+000",             "0078",                "-12345678",           "123456789012345",
        "9007199254740991", "9007199254740992", "9007199254740993", "0000000000000000012", "9999999999999999999", "18446744073709551616",
        "14.25",            "1e4",              "17x",              "12_3",                "0x13",                "0b10",
        "-",                "",
    };
    for (inputs) |input| {
        for ([_]u8{ 0, 10, 16 }) |radix| {
            for ([_]ParseFlags{ .{}, .{ .int_only = true }, .{ .accept_underscores = true, .accept_bin_oct = true } }) |flags| {
                const expected = textToFloat(input, radix, flags) orelse Parsed{ .value = std.math.nan(f64), .len = 0 };
                const actual = parseNumberPrefix(input, radix, flags);
                try std.testing.expectEqual(expected.len, actual.len);
                try std.testing.expectEqual(float64AsUint64(expected.value), float64AsUint64(actual.value));
            }
        }
    }
}

test "textToFloat underscore separator stops at end of input" {
    // Regression: `1_` must parse the `1` and stop at `_`, not read past the
    // end of the slice.
    const parsed = parseNumberPrefix("1_", 10, .{ .accept_underscores = true });
    try std.testing.expectEqual(@as(f64, 1), parsed.value);
    try std.testing.expectEqual(@as(usize, 1), parsed.len);
}

test "formatInt32 formatInt64" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatInt32(&buf, 0));
    try std.testing.expectEqualStrings("-2147483648", formatInt32(&buf, std.math.minInt(i32)));
    try std.testing.expectEqualStrings("9223372036854775807", formatInt64(&buf, std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("-9223372036854775808", formatInt64(&buf, std.math.minInt(i64)));
}

test "formatRadix round-trips odd and power-of-two radices" {
    const values = [_]f64{ 0.1, 1.5, 123456.789, -2.5e-7, 1e300, 3.0 };
    const radices = [_]u8{ 2, 3, 7, 10, 16, 36 };
    var buf: [2200]u8 = undefined;
    for (values) |v| {
        for (radices) |radix| {
            const text = try formatRadix(&buf, v, radix, 0, .{});
            const back = parseNumberExact(text, radix, .{ .accept_radix_fraction = true }).?;
            try std.testing.expectEqual(v, back);
        }
    }
}

test "format wrappers reject bad radix and short buffers" {
    var tiny: [1]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatNumber(&tiny, 1.5));
    try std.testing.expectError(error.NoSpaceLeft, formatDtoaChecked(&tiny, 1.5, 2, .{ .format = .frac }));
    try std.testing.expectError(error.InvalidRadix, formatRadix(&tiny, 1.5, 1, 0, .{}));
    try std.testing.expectError(error.InvalidRadix, formatRadix(&tiny, 1.5, 37, 0, .{}));
    try std.testing.expectError(error.InvalidRadix, radixMaxLen(1.5, 1, 0, .{}));
    // Non-finite formatNumber does not touch the buffer.
    try std.testing.expectEqualStrings("NaN", try formatNumber(&tiny, std.math.nan(f64)));
    try std.testing.expectEqualStrings("Infinity", try formatNumber(&tiny, std.math.inf(f64)));
}

test "formatDtoaChecked FRAC FIXED and EXP" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("1.50", try formatDtoaChecked(&buf, 1.5, 2, .{ .format = .frac }));
    try std.testing.expectEqualStrings("1.2e+2", try formatDtoaChecked(&buf, 123.0, 2, .{ .format = .fixed, .exp = .enabled }));
    try std.testing.expectEqualStrings("123", try formatDtoaChecked(&buf, 123.0, 3, .{ .format = .fixed, .exp = .disabled }));
}

test "toFixed stays fixed-point and keeps carry" {
    var buf: [128]u8 = undefined;
    const frac = FormatOptions{ .format = .frac };
    try std.testing.expectEqualStrings("10", try formatDtoaChecked(&buf, 9.5, 0, frac));
    try std.testing.expectEqualStrings("-10", try formatDtoaChecked(&buf, -9.5, 0, frac));
    // 0.015 is the binary64 value below the decimal, so two places is 0.01;
    // 0.125 is exact and rounds away from zero.
    try std.testing.expectEqualStrings("0.01", try formatDtoaChecked(&buf, 0.015, 2, frac));
    try std.testing.expectEqualStrings("0.13", try formatDtoaChecked(&buf, 0.125, 2, frac));
    try std.testing.expectEqualStrings("0.00", try formatDtoaChecked(&buf, 1e-7, 2, frac));
    try std.testing.expectEqualStrings("0", try formatDtoaChecked(&buf, 0.4, 0, frac));
    try std.testing.expectEqualStrings("0.00", try formatDtoaChecked(&buf, 0.0, 2, frac));
    try std.testing.expectEqualStrings("-0.00", try formatDtoaChecked(&buf, -0.0, 2, .{ .format = .frac, .minus_zero = true }));
    try std.testing.expectEqualStrings("1.00", try formatDtoaChecked(&buf, 1.005, 2, frac));
    try std.testing.expectEqualStrings("1000000000000000000000", try formatDtoaChecked(&buf, 1e21, 0, frac));
    // `.frac` is toFixed: never scientific, even if the caller sets exp.
    try std.testing.expectEqualStrings("0.00", try formatDtoaChecked(&buf, 1e-7, 2, .{ .format = .frac, .exp = .enabled }));
    try std.testing.expectEqualStrings("1000000000000000000000", try formatDtoaChecked(&buf, 1e21, 0, .{ .format = .frac, .exp = .enabled }));
}

test "decimal fast path agrees with the correctly rounded reference" {
    // Clinger, disguised Clinger, Eisel-Lemire, its WordInt fallback (exact
    // halfway cases), subnormal boundaries, and the 19/20-digit spill.
    const cases = [_][]const u8{
        "7",                                                       "12345",                   "3.14159",
        "0.1",                                                     "1e-7",                    "2.718281828459045",
        "123e25",                                                  "9007199254740993",        "9007199254740992.5",
        "1.7976931348623157e308",                                  "1.7976931348623158e308",  "1.7976931348623159e308",
        "4.9406564584124654e-324",                                 "2.4703282292062327e-324", "2.4703282292062328e-324",
        "2.2250738585072011e-308",                                 "2.2250738585072012e-308", "8.98846567431158e307",
        "1e23",                                                    "1.0000000000000002",      "0.30000000000000004",
        "1234567890123456789",                                     "12345678901234567890",    "1234567890123456789012345678901234567890",
        "1.00000000000000011102230246251565404236316680908203125", "1e-400",                  "1e400",
        "0.000000000000000000000000000000000000001",               "5e42",                    "1e37",
        "9007199254740991e38",                                     "123e30",
    };
    for (cases) |text| {
        const expected = try std.fmt.parseFloat(f64, text);
        const got = parseNumberExact(text, 10, .{}).?;
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(got)));
    }
}

test "exact integer radix tables match the handwritten literals" {
    const pow5_low = [_]u32{
        0x00000005, 0x00000019, 0x0000007d, 0x00000271,
        0x00000c35, 0x00003d09, 0x0001312d, 0x0005f5e1,
        0x001dcd65, 0x009502f9, 0x02e90edd, 0x0e8d4a51,
        0x48c27395, 0x6bcc41e9, 0x1afd498d, 0x86f26fc1,
        0xa2bc2ec5,
    };
    const pow5_high = [_]u8{ 0x01, 0x07, 0x23, 0xb1 };
    const digits = [_]u8{
        32, 20, 16, 13, 12, 11, 10, 10, 9, 9, 8, 8, 8, 8, 8, 7, 7, 7,
        7,  7,  7,  7,  6,  6,  6,  6,  6, 6, 6, 6, 6, 6, 6, 6, 6,
    };
    const base = [_]u32{
        0x00000000, 0xcfd41b91, 0x00000000, 0x48c27395,
        0x81bf1000, 0x75db9c97, 0x40000000, 0xcfd41b91,
        0x3b9aca00, 0x8c8b6d2b, 0x19a10000, 0x309f1021,
        0x57f6c100, 0x98c29b81, 0x00000000, 0x18754571,
        0x247dbc80, 0x3547667b, 0x4c4b4000, 0x6b5a6e1d,
        0x94ace180, 0xcaf18367, 0x0b640000, 0x0e8d4a51,
        0x1269ae40, 0x17179149, 0x1cb91000, 0x23744899,
        0x2b73a840, 0x34e63b41, 0x40000000, 0x4cfa3cc1,
        0x5c13d840, 0x6d91b519, 0x81bf1000,
    };
    try std.testing.expectEqualSlices(u32, &pow5_low, &pow5_table);
    try std.testing.expectEqualSlices(u8, &pow5_high, &pow5h_table);
    try std.testing.expectEqualSlices(u8, &digits, &digits_per_word_table);
    try std.testing.expectEqualSlices(u32, &base, &radix_base_table);
}

test "parseNumberPrefix follows JS number scan rules" {
    // Stops at the first byte that cannot continue the number.
    const a = parseNumberPrefix("12.5e3xyz", 10, .{});
    try std.testing.expectEqual(@as(f64, 12500), a.value);
    try std.testing.expectEqual(@as(usize, 6), a.len);
    // Exponent marker without digits is not consumed.
    const b = parseNumberPrefix("1e", 10, .{});
    try std.testing.expectEqual(@as(f64, 1), b.value);
    try std.testing.expectEqual(@as(usize, 1), b.len);
    // int_only: the dot is not consumed.
    const c = parseNumberPrefix("42.5", 10, .{ .int_only = true });
    try std.testing.expectEqual(@as(f64, 42), c.value);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    // Negative zero survives the fast path.
    const z = parseNumberPrefix("-0.0", 10, .{});
    try std.testing.expect(z.value == 0 and std.math.signbit(z.value));
    // Prefix after a sign only with the parseInt flag.
    try std.testing.expectEqual(@as(usize, 2), parseNumberPrefix("-0x10", 0, .{}).len);
    try std.testing.expectEqual(@as(f64, -16), parseNumberPrefix("-0x10", 0, .{ .accept_prefix_after_sign = true }).value);
    // Fraction only in radix 10 unless asked for.
    try std.testing.expectEqual(@as(usize, 3), parseNumberPrefix("0x1.8", 0, .{}).len);
    try std.testing.expectEqual(@as(f64, 1.5), parseNumberExact("0x1.8", 0, .{ .accept_radix_fraction = true }).?);
    // Plain leading zero is a number, not a prefix.
    try std.testing.expectEqual(@as(f64, 0), parseNumberExact("0", 0, .{}).?);
    try std.testing.expectEqual(@as(f64, 0.5), parseNumberExact("0.5", 0, .{ .accept_bin_oct = true }).?);
    try std.testing.expectEqual(@as(f64, 10), parseNumberExact("010", 0, .{ .accept_bin_oct = true }).?);
    // Nothing to parse.
    try std.testing.expectEqual(@as(usize, 0), parseNumberPrefix("-", 10, .{}).len);
    try std.testing.expectEqual(@as(usize, 0), parseNumberPrefix(".", 10, .{}).len);
    try std.testing.expectEqual(@as(usize, 0), parseNumberPrefix("", 10, .{}).len);
    try std.testing.expectEqual(@as(usize, 0), parseNumberPrefix("0x", 0, .{}).len);
    // Prefix grammars.
    try std.testing.expectEqual(@as(f64, 10), parseNumberExact("0b1010", 0, .{ .accept_bin_oct = true }).?);
    try std.testing.expectEqual(@as(f64, 15), parseNumberExact("0o17", 0, .{ .accept_bin_oct = true }).?);
    try std.testing.expectEqual(@as(f64, 1000.5), parseNumberExact("1_000.5", 10, .{ .accept_underscores = true }).?);
    try std.testing.expect(parseNumberExact("1_000", 10, .{}) == null);
    // Byte index, not pointer identity: a subslice that is not the allocation start.
    const hosted = "xx-0x10yy";
    const mid = parseNumberPrefix(hosted[2..], 0, .{ .accept_prefix_after_sign = true });
    try std.testing.expectEqual(@as(f64, -16), mid.value);
    try std.testing.expectEqual(@as(usize, 5), mid.len);
}

fn checkShortestAgainstRyu(bits: u64) !void {
    const ieee = Ieee64.unpack(@bitCast(bits));
    if (ieee.isNonFinite() or ieee.isZero()) return;
    var actual = shortestDecimalUnrounded(ieee);
    while (actual.mantissa != 0 and actual.mantissa % 10 == 0) {
        actual.mantissa /= 10;
        actual.exponent += 1;
    }
    try std.testing.expectEqual(shortestDecimalRyu(ieee), actual);
}

test "shortest decimal matches Ryu across binade boundaries and random significands" {
    var prng = std.Random.DefaultPrng.init(42);
    for (0..2047) |exponent| {
        const base = @as(u64, exponent) << 52;
        if (base != 0) try checkShortestAgainstRyu(base - 1);
        try checkShortestAgainstRyu(base);
        try checkShortestAgainstRyu(base + 1);
        for (0..64) |_| try checkShortestAgainstRyu(base | prng.random().int(u52));
    }
}

test "shortest decimal is Ryu-exact and round-trips" {
    var buf: [64]u8 = undefined;
    // Asymmetric interval on a power of two: 16 digits suffice.
    const p = std.math.ldexp(@as(f64, 1), -1017);
    try std.testing.expectEqualStrings("7.120236347223045e-307", try formatNumber(&buf, p));
    try std.testing.expectEqual(p, parseNumberExact("7.120236347223045e-307", 10, .{}).?);
    // Layout thresholds and classic cases.
    try std.testing.expectEqualStrings("1e+21", try formatNumber(&buf, 1e21));
    try std.testing.expectEqualStrings("100000000000000000000", try formatNumber(&buf, 1e20));
    try std.testing.expectEqualStrings("1e-7", try formatNumber(&buf, 1e-7));
    try std.testing.expectEqualStrings("0.000001", try formatNumber(&buf, 1e-6));
    var tenth: f64 = 0.1;
    _ = &tenth;
    try std.testing.expectEqualStrings("0.30000000000000004", try formatNumber(&buf, tenth + 0.2));
    try std.testing.expectEqualStrings("5e-324", try formatNumber(&buf, 5e-324));
    try std.testing.expectEqualStrings("1.7976931348623157e+308", try formatNumber(&buf, std.math.floatMax(f64)));
    try std.testing.expectEqualStrings("9007199254740992", try formatNumber(&buf, 9007199254740992));
    try std.testing.expectEqualStrings("-2.5", try formatNumber(&buf, -2.5));
    // Every printed double parses back to itself.
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..20000) |_| {
        const v: f64 = @bitCast(r.int(u64));
        if (!std.math.isFinite(v)) continue;
        const text = try formatNumber(&buf, v);
        try std.testing.expectEqual(v, parseNumberExact(text, 10, .{}).?);
    }
}

test "writeU32 matches std.fmt at every digit-count boundary" {
    var expected: [16]u8 = undefined;
    var actual: [16]u8 = undefined;
    var power: u64 = 1;
    while (power <= std.math.maxInt(u32)) : (power *= 10) {
        for ([_]i64{ -1, 0, 1 }) |delta| {
            const candidate = @as(i64, @intCast(power)) + delta;
            if (candidate < 0 or candidate > std.math.maxInt(u32)) continue;
            const n: u32 = @intCast(candidate);
            const want = try std.fmt.bufPrint(&expected, "{d}", .{n});
            const len = writeU32(&actual, n);
            try std.testing.expectEqualStrings(want, actual[0..len]);
        }
    }
    const max_len = writeU32(&actual, std.math.maxInt(u32));
    try std.testing.expectEqualStrings("4294967295", actual[0..max_len]);
}
