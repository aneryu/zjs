//! Number builtin records, realm-aware coercion, and ECMAScript formatting.
//!
//! Pure parsers are re-exported from `core.number`; this file owns the native
//! dispatch table and VM-facing `Number.prototype` methods corresponding to
//! QuickJS's number builtin functions. Receiver/argument values are borrowed,
//! and every returned JS string/value is owned.

const core = @import("../core/root.zig");
const dtoa = @import("../libs/number_format.zig");
const std = @import("std");
const ByteList = @import("../core/byte_list.zig").ByteList;
const builtin_dispatch = @import("builtin_dispatch.zig");
const builtin_glue = @import("builtin_glue.zig");
const exception_ops = @import("exception_ops.zig");
const object_ops = @import("object_ops.zig");
const value_ops = @import("value_ops.zig");

const HostError = exception_ops.HostError;

// Pure ASCII -> f64 parse primitives live in `core/number.zig`.
const parseIntValue = core.number.parseIntValue;
const parseFloatValue = core.number.parseFloatValue;

pub const StaticMethod = core.host_function.builtin_method_ids.number.StaticMethod;
pub const PrototypeMethod = core.host_function.builtin_method_ids.number.PrototypeMethod;

pub fn staticMethodId(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "parseInt")) return @backingInt(StaticMethod.parse_int);
    if (std.mem.eql(u8, name, "parseFloat")) return @backingInt(StaticMethod.parse_float);
    if (std.mem.eql(u8, name, "isNaN")) return @backingInt(StaticMethod.is_nan);
    if (std.mem.eql(u8, name, "isFinite")) return @backingInt(StaticMethod.is_finite);
    if (std.mem.eql(u8, name, "isInteger")) return @backingInt(StaticMethod.is_integer);
    if (std.mem.eql(u8, name, "isSafeInteger")) return @backingInt(StaticMethod.is_safe_integer);
    return null;
}

pub fn prototypeMethodId(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "toString")) return @backingInt(PrototypeMethod.to_string);
    if (std.mem.eql(u8, name, "toLocaleString")) return @backingInt(PrototypeMethod.to_locale_string);
    if (std.mem.eql(u8, name, "toFixed")) return @backingInt(PrototypeMethod.to_fixed);
    if (std.mem.eql(u8, name, "toExponential")) return @backingInt(PrototypeMethod.to_exponential);
    if (std.mem.eql(u8, name, "toPrecision")) return @backingInt(PrototypeMethod.to_precision);
    return null;
}

/// Declaration table: one entry per `Number.*` static, the four global
/// number functions, and the `Number.prototype.*` methods. `id` is the
/// `StaticMethod`/`PrototypeMethod` enum value, reused as the dispatch
/// `magic`. Static parse helpers and the realm-coercing prototype/parse paths
/// reach exec VM ops through `builtin_glue`/`object_ops` (shared with the
/// fast-call entry points).
pub const internal_entries = [_]core.host_function.InternalEntry{
    numberParseEntry("parseInt", 2, @backingInt(StaticMethod.parse_int)),
    numberParseEntry("parseFloat", 1, @backingInt(StaticMethod.parse_float)),
    numberPredicateEntry("isNaN", @backingInt(StaticMethod.is_nan)),
    numberPredicateEntry("isFinite", @backingInt(StaticMethod.is_finite)),
    numberPredicateEntry("isNaN", @backingInt(StaticMethod.global_is_nan)),
    numberPredicateEntry("isFinite", @backingInt(StaticMethod.global_is_finite)),
    numberPredicateEntry("isInteger", @backingInt(StaticMethod.is_integer)),
    numberPredicateEntry("isSafeInteger", @backingInt(StaticMethod.is_safe_integer)),
    numberPrototypeEntry("toString", 1, @backingInt(PrototypeMethod.to_string)),
    numberPrototypeEntry("toLocaleString", 0, @backingInt(PrototypeMethod.to_locale_string)),
    numberPrototypeEntry("toFixed", 1, @backingInt(PrototypeMethod.to_fixed)),
    numberPrototypeEntry("toExponential", 1, @backingInt(PrototypeMethod.to_exponential)),
    numberPrototypeEntry("toPrecision", 1, @backingInt(PrototypeMethod.to_precision)),
};

const numberEntry = builtin_dispatch.entryWithHandler;

/// The numeric predicates also carry an environment-free body: they are
/// called in inner loops and their work is a tag test.
/// `parseInt` / `parseFloat` (global and `Number.*`) with an
/// environment-free body for ordinary calls.
fn numberParseEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = numberEntry(name, length, id, &numberCall);
    entry.managed = &numberParseDirect;
    return entry;
}

noinline fn numberParseDirect(
    ctx: *core.JSContext,
    _: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    return builtin_dispatch.hostResultToValue(ctx, if (entry.magic == @backingInt(StaticMethod.parse_int))
        builtin_glue.globalParseInt(ctx, global, args)
    else
        builtin_glue.globalParseFloat(ctx, global, args));
}

/// A `Number.prototype` formatter with an environment-free body for
/// ordinary calls.
fn numberPrototypeEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = numberEntry(name, length, id, &numberCall);
    entry.managed = &numberPrototypeDirect;
    return entry;
}

noinline fn numberPrototypeDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    return builtin_dispatch.hostResultToValue(ctx, numberPrototypeMethod(ctx, global, this_value, @intCast(entry.magic), args));
}

fn numberPredicateEntry(comptime name: []const u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = numberEntry(name, 1, id, &numberCall);
    entry.managed = &numberPredicateDirect;
    return entry;
}

noinline fn numberPredicateDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    _ = this_value;
    const args = argv[0..argc];
    const value = value_ops.argOrUndefined(args, 0);
    const number = value_ops.numberValue(value);
    return switch (@as(u32, @intCast(entry.magic))) {
        @backingInt(StaticMethod.is_nan) => core.JSValue.boolean(number != null and std.math.isNan(number.?)),
        @backingInt(StaticMethod.is_finite) => core.JSValue.boolean(number != null and std.math.isFinite(number.?)),
        @backingInt(StaticMethod.is_integer) => core.JSValue.boolean(numberIsInteger(value)),
        @backingInt(StaticMethod.is_safe_integer) => core.JSValue.boolean(numberIsInteger(value) and @abs(number.?) <= 9007199254740991.0),
        @backingInt(StaticMethod.global_is_nan), @backingInt(StaticMethod.global_is_finite) => {
            const is_nan = entry.magic == @backingInt(StaticMethod.global_is_nan);
            // A Number needs no ToNumber; anything else may run user code.
            if (number) |n| return core.JSValue.boolean(if (is_nan) std.math.isNan(n) else std.math.isFinite(n));
            const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
            return builtin_dispatch.hostResultToValue(ctx, builtin_glue.globalIsNaNOrFinite(ctx, global, args, is_nan));
        },
        // Only `numberPredicateEntry` installs this body, for the ids above.
        else => unreachable,
    };
}

/// Every `.number` entry carries a managed body, which is the only one the
/// entry table installs; the record slot is never dispatched.
fn numberCall(_: *core.JSContext, _: core.JSValue, _: []const core.JSValue, _: i32) HostError!core.JSValue {
    return error.TypeError;
}

/// `Number.prototype.{toString,toLocaleString,toFixed,toExponential,toPrecision}`
/// method body. Coerces the receiver to a number primitive and the optional
/// digits argument through the VM ToNumber path, then dispatches to the pure
/// formatters below; receiver/range failures map to the spec error messages.
/// `id` is a `PrototypeMethod` enum value.
fn numberPrototypeMethod(
    ctx: *core.JSContext,
    global: *core.Object,
    this_value: core.JSValue,
    id: u32,
    args: []const core.JSValue,
) HostError!core.JSValue {
    const rt = ctx.runtime;
    const primitive = object_ops.primitivePrototypeThisValue(this_value, 1) catch |err| switch (err) {
        error.TypeError => return exception_ops.throwTypeErrorMessage(ctx, global, "not a number"),
    };
    const coerced_arg: ?core.JSValue = if (id == @backingInt(PrototypeMethod.to_locale_string))
        null
    else
        try value_ops.coerceOptionalNumberMethodArgument(ctx, global, args);
    var coerced_storage: [1]core.JSValue = undefined;
    const method_args = if (coerced_arg) |value| blk: {
        coerced_storage[0] = value;
        break :blk coerced_storage[0..];
    } else args;
    return (switch (id) {
        @backingInt(PrototypeMethod.to_string) => toStringMethod(rt, primitive, method_args),
        @backingInt(PrototypeMethod.to_locale_string) => toStringMethod(rt, primitive, &.{}),
        @backingInt(PrototypeMethod.to_fixed) => toFixed(rt, primitive, method_args),
        @backingInt(PrototypeMethod.to_exponential) => toExponential(rt, primitive, method_args),
        @backingInt(PrototypeMethod.to_precision) => toPrecision(rt, primitive, method_args),
        else => error.TypeError,
    }) catch |err| switch (err) {
        error.TypeError => return exception_ops.throwTypeErrorMessage(ctx, global, "not a number"),
        error.InvalidRadix => return exception_ops.throwRangeErrorMessage(ctx, global, "radix must be between 2 and 36"),
        error.RangeError => return exception_ops.throwRangeErrorMessage(ctx, global, "invalid number of digits"),
        else => err,
    };
}

fn numberIsInteger(value: core.JSValue) bool {
    const number = value_ops.numberValue(value) orelse return false;
    return std.math.isFinite(number) and @floor(number) == number;
}

fn toString(buf: []u8, value: f64) ![]const u8 {
    return dtoa.formatNumber(buf, value);
}

pub fn toFixed(rt: *core.JSRuntime, receiver: core.JSValue, args: []const core.JSValue) !core.JSValue {
    const number = core.number.numberValue(receiver) orelse return error.TypeError;
    const fraction_digits = try integerDigitsArgument(rt, args, 0);
    if (fraction_digits < 0 or fraction_digits > 100) return error.RangeError;

    const format: dtoa.Format = if (@abs(number) >= 1e21) .free else .frac;
    return dtoaStringValue(rt, number, fraction_digits, .{ .format = format });
}

pub fn toExponential(rt: *core.JSRuntime, receiver: core.JSValue, args: []const core.JSValue) !core.JSValue {
    const number = core.number.numberValue(receiver) orelse return error.TypeError;
    const fraction_arg_undefined = args.len == 0 or args[0].is(.undefined_value);
    var fraction_digits = try integerDigitsArgument(rt, args, 0);
    if (!std.math.isFinite(number)) return numberStringValue(rt, number);
    const format: dtoa.Format = if (fraction_arg_undefined) .free else format: {
        if (fraction_digits < 0 or fraction_digits > 100) return error.RangeError;
        fraction_digits += 1;
        break :format .fixed;
    };
    return dtoaStringValue(rt, number, fraction_digits, .{ .format = format, .exp = .enabled });
}

pub fn toPrecision(rt: *core.JSRuntime, receiver: core.JSValue, args: []const core.JSValue) !core.JSValue {
    const number = core.number.numberValue(receiver) orelse return error.TypeError;
    if (args.len == 0 or args[0].is(.undefined_value)) return numberStringValue(rt, number);
    const precision = try integerDigitsArgument(rt, args, 0);
    if (!std.math.isFinite(number)) return numberStringValue(rt, number);
    if (precision < 1 or precision > 100) return error.RangeError;
    return dtoaStringValue(rt, number, precision, .{ .format = .fixed });
}

fn toStringMethod(rt: *core.JSRuntime, receiver: core.JSValue, args: []const core.JSValue) !core.JSValue {
    const number = core.number.numberValue(receiver) orelse return error.TypeError;
    // qjs js_number_toString uses js_get_radix → JS_ToInt32Sat
    // (qjs:44953 / JS_ToInt32SatFree qjs:13125) BEFORE the 2..36 range check.
    // Saturate out-of-i32 values (Infinity, 1e30, 2**31) instead of
    // `@intFromFloat` which panics in Debug/ReleaseSafe.
    const radix = try integerDigitsArgument(rt, args, 10);
    if (radix < 2 or radix > 36) return error.InvalidRadix;

    if (radix == 10 or !std.math.isFinite(number)) return numberStringValue(rt, number);

    // An integer below 2^53 has an exact digit expansion in any radix: the
    // remainder loop is what js_dtoa's free format emits for it.
    if (@abs(number) < 9007199254740992.0 and @trunc(number) == number) {
        var digits: [65]u8 = undefined;
        var at: usize = digits.len;
        var magnitude: u64 = @intFromFloat(@abs(number));
        const base: u64 = @intCast(radix);
        const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
        if (base & (base - 1) == 0) {
            // 2, 4, 8, 16, 32: a digit is a bit field.
            const shift: u6 = @intCast(@ctz(base));
            const mask = base - 1;
            while (true) {
                at -= 1;
                digits[at] = alphabet[@intCast(magnitude & mask)];
                magnitude >>= shift;
                if (magnitude == 0) break;
            }
        } else while (true) {
            at -= 1;
            digits[at] = alphabet[@intCast(magnitude % base)];
            magnitude /= base;
            if (magnitude == 0) break;
        }
        // -0 prints as "0", like the dtoa path.
        if (number < 0) {
            at -= 1;
            digits[at] = '-';
        }
        const string = try core.string.String.createAscii(rt, digits[at..]);
        return string.value();
    }

    // qjs js_number_toString -> js_dtoa2(d, base, 0, JS_DTOA_FORMAT_FREE |
    // JS_DTOA_EXP_DISABLED). The same faithful js_dtoa port
    // that radix 10 goes through, with the radix actually passed: it emits
    // digits from the exact value, which is what makes the result identify the
    // double. The hand-rolled converter this replaces generated digits from an
    // approximation and lost the last significant digit — 829 of 1,000 random
    // doubles at radices 3/5/7/11/36 decoded back to a NEIGHBOURING double.
    const options: dtoa.FormatOptions = .{ .exp = .disabled };
    const needed = try dtoa.radixMaxLen(number, @intCast(radix), 0, options);
    // Integers and short fractions fit on the stack; only long expansions
    // (small magnitudes in a low radix) need the heap.
    var stack_buffer: [128]u8 = undefined;
    var out = ByteList.empty;
    defer out.deinit(rt.nativeAllocator());
    const buffer = if (needed <= stack_buffer.len) stack_buffer[0..needed] else blk: {
        try out.resize(rt.nativeAllocator(), needed);
        break :blk out.items;
    };
    // formatRadix returns NoSpaceLeft only when the buffer is shorter than radixMaxLen, which `needed` is.
    const text = dtoa.formatRadix(buffer, number, @intCast(radix), 0, options) catch unreachable;
    const string = try core.string.String.createAscii(rt, text);
    return string.value();
}

fn numberStringValue(rt: *core.JSRuntime, number: f64) !core.JSValue {
    var buffer: [64]u8 = undefined;
    const text = toString(&buffer, number) catch unreachable;
    const string = try core.string.String.createAscii(rt, text);
    return string.value();
}

fn dtoaStringValue(rt: *core.JSRuntime, number: f64, n_digits: i32, options: dtoa.FormatOptions) !core.JSValue {
    var buffer: [768]u8 = undefined;
    const text = dtoa.formatDtoaChecked(&buffer, number, n_digits, options) catch unreachable;
    const string = try core.string.String.createAscii(rt, text);
    return string.value();
}

fn integerDigitsArgument(rt: *core.JSRuntime, args: []const core.JSValue, default: i32) !i32 {
    if (args.len == 0 or args[0].is(.undefined_value)) return default;
    // ToIntegerOrInfinity of an int is the int itself.
    if (args[0].as(.int)) |int_value| return int_value;
    if (args[0].is(.symbol)) return error.SymbolToNumber;
    if (args[0].isBigInt()) return error.BigIntToNumber;
    const number = try core.number.toNumber(rt, args[0]);
    if (std.math.isNan(number) or number == 0) return 0;
    if (!std.math.isFinite(number)) return if (number < 0) std.math.minInt(i32) else std.math.maxInt(i32);
    const truncated = @trunc(number);
    if (truncated <= @as(f64, @floatFromInt(std.math.minInt(i32)))) return std.math.minInt(i32);
    if (truncated >= @as(f64, @floatFromInt(std.math.maxInt(i32)))) return std.math.maxInt(i32);
    return @intFromFloat(truncated);
}
