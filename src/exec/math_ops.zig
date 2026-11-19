//! QuickJS source map: js_math_obj / js_math_funcs in quickjs.c. Implementation
//! and declaration table live side by side, matching QuickJS's
//! JSCFunctionListEntry pattern. Standard-global bootstrap consumes
//! `internal_entries` directly from exec.

const core = @import("../core/root.zig");
const iterator_ops = @import("iterator_ops.zig");
const std = @import("std");
const builtin = @import("builtin");
const bignum = @import("../libs/bigint.zig");
const builtin_dispatch = @import("builtin_dispatch.zig");
const exception_ops = @import("exception_ops.zig");
const value_ops = @import("value_ops.zig");

const HostError = exception_ops.HostError;
const toPrimitiveForNumber = value_ops.toPrimitiveForNumber;
const toUint32Number = value_ops.toUint32Number;

pub const PI = std.math.pi;
pub const E = std.math.e;
pub const LN10 = std.math.ln10;
pub const LN2 = std.math.ln2;
pub const LOG2E = std.math.log2e;
pub const LOG10E = std.math.log10e;
pub const SQRT1_2 = std.math.sqrt1_2;
pub const SQRT2 = std.math.sqrt2;

const sum_precise_method_id: u32 = 37;

/// Declaration table: one entry per `Math.*` method. `id` doubles as the
/// dispatch `magic` for the shared numeric handler (QuickJS uses the same
/// magic pattern for its js_math_op entries). Entry order is the namespace
/// property definition order (kept from the former centralized install table).
pub const internal_entries = [_]core.host_function.InternalEntry{
    mathMinMaxEntry("min", 7),
    mathMinMaxEntry("max", 8),
    mathUnaryEntry("abs", 1),
    mathUnaryEntry("floor", 2),
    mathUnaryEntry("ceil", 3),
    mathUnaryEntry("round", 4),
    mathUnaryEntry("sqrt", 5),
    mathUnaryEntry("acos", 14),
    mathUnaryEntry("asin", 15),
    mathUnaryEntry("atan", 16),
    mathBinaryEntry("atan2", 17),
    mathUnaryEntry("cos", 12),
    mathUnaryEntry("exp", 10),
    mathUnaryEntry("log", 21),
    mathBinaryEntry("pow", 6),
    mathUnaryEntry("sin", 11),
    mathUnaryEntry("tan", 13),
    mathUnaryEntry("trunc", 22),
    mathUnaryEntry("sign", 34),
    mathUnaryEntry("cosh", 25),
    mathUnaryEntry("sinh", 35),
    mathUnaryEntry("tanh", 36),
    mathUnaryEntry("acosh", 18),
    mathUnaryEntry("asinh", 19),
    mathUnaryEntry("atanh", 20),
    mathUnaryEntry("expm1", 26),
    mathUnaryEntry("log1p", 31),
    mathUnaryEntry("log2", 32),
    mathUnaryEntry("log10", 33),
    mathUnaryEntry("cbrt", 23),
    mathHypotEntry(),
    mathRandomEntry(),
    mathUnaryEntry("f16round", 27),
    mathUnaryEntry("fround", 28),
    mathIntEntry("imul", 2, 30),
    mathIntEntry("clz32", 1, 24),
    mathEntryWithHandler("sumPrecise", 1, sum_precise_method_id, &mathSumPreciseCall),
};

fn mathOpEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    return mathEntryWithHandler(name, length, id, &mathOpCall);
}

/// `Math.imul` / `Math.clz32`: integer functions, which the float leaf
/// signatures do not fit. The exec_direct arm takes int32 arguments as they
/// are; anything else (a double, an object with valueOf) is the unchanged
/// `preparedOpCall` path, so conversions keep their order.
fn mathIntEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = mathOpEntry(name, length, id);
    entry.managed = &mathIntDirect;
    return entry;
}

/// `Math.hypot` over Number arguments only on its exec_direct arm (ToNumber
/// of a Number runs no code); anything else takes `preparedOpCall`.
fn mathHypotEntry() core.host_function.InternalEntry {
    var entry = mathOpEntry("hypot", 2, 29);
    entry.managed = &mathHypotDirect;
    return entry;
}

noinline fn mathHypotDirect(
    ctx: *core.JSContext,
    _: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    _: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    for (args) |arg| {
        if (!arg.is(.int) and !arg.is(.float64)) {
            const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
            return builtin_dispatch.hostResultToValue(ctx, preparedOpCall(ctx, builtin_dispatch.vmCallerView(ctx).output, global, 29, args));
        }
    }
    // Every argument is an int32 or float64, which `numberValue` accepts.
    return value_ops.numberToValue(mathHypotPrimitive(args) catch unreachable);
}

fn mathRandomEntry() core.host_function.InternalEntry {
    var entry = mathOpEntry("random", 0, 9);
    entry.managed = &mathRandomDirect;
    return entry;
}

noinline fn mathRandomDirect(
    ctx: *core.JSContext,
    _: core.JSValue,
    _: [*]const core.JSValue,
    _: u32,
    _: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    return core.JSValue.float64(mathRandom(ctx));
}

/// ToInt32 of a Number argument, which runs no code; null for anything that
/// needs the general conversion.
inline fn numberInt32(value: core.JSValue) ?i32 {
    if (value.as(.int)) |int| return int;
    if (value.as(.float64)) |number| return core.number.toInt32(number);
    return null;
}

noinline fn mathIntDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    _ = this_value;
    const args = argv[0..argc];
    const id: u32 = entry.magic;
    fast: {
        if (id == 30) {
            if (args.len < 2) break :fast;
            const a = numberInt32(args[0]) orelse break :fast;
            const b = numberInt32(args[1]) orelse break :fast;
            return core.JSValue.int32(a *% b);
        }
        if (args.len < 1) break :fast;
        const x = numberInt32(args[0]) orelse break :fast;
        return core.JSValue.int32(@clz(@as(u32, @bitCast(x))));
    }
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    return builtin_dispatch.hostResultToValue(ctx, preparedOpCall(ctx, builtin_dispatch.vmCallerView(ctx).output, global, id, args));
}

/// `Math.min` / `Math.max`: the shared `mathOpCall` record plus an exec_direct
/// arm (`js_call_c_function` shape) whose hot leg is qjs `js_math_min_max`
/// over int32 / float64 arguments only.
fn mathMinMaxEntry(comptime name: []const u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = mathOpEntry(name, 2, id);
    entry.managed = &mathMinMaxDirect;
    return entry;
}

/// Exec-direct twin of the `mathOpCall` min/max arm. `is_max` comes from
/// `entry.magic` (qjs passes it as `magic`: 8 = max, 7 = min). The miss
/// leg (any argument that is not an int32 / float64) is the unchanged
/// realm path `preparedOpCall`, so ToPrimitive / ToNumber ordering and
/// exceptions stay with the generic code.
noinline fn mathMinMaxDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    _: ?*core.Object,
) callconv(.c) core.JSValue {
    _ = this_value;
    const is_max = entry.magic == 8;
    const args = argv[0..argc];
    if (mathMinMaxNumberFast(args, is_max)) |value| return value;
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    return builtin_dispatch.hostResultToValue(ctx, preparedOpCall(ctx, builtin_dispatch.vmCallerView(ctx).output, global, if (is_max) 8 else 7, args));
}

/// qjs `js_math_min_max` restricted to arguments that
/// are already numbers: an int32 prefix folds with `max_int` / `min_int` and
/// returns `JS_NewInt32`; the first non-int32 argument switches to the
/// float64 leg (`generic_case`) with qjs's NaN sticky rule and the `js_fmax` /
/// `js_fmin` signed-zero rules, returning through `JS_NewFloat64` (int-valued
/// doubles collapse back to int32, as `numberToValue` does). Any other
/// argument type returns null so the caller takes the ToNumber path.
fn mathMinMaxNumberFast(args: []const core.JSValue, is_max: bool) ?core.JSValue {
    if (args.len == 0) return core.JSValue.float64(if (is_max) -std.math.inf(f64) else std.math.inf(f64));
    var index: usize = 1;
    var result: f64 = undefined;
    if (args[0].as(.int)) |first| {
        var int_result = first;
        while (index < args.len) : (index += 1) {
            const next = args[index].as(.int) orelse break;
            int_result = if (is_max) @max(int_result, next) else @min(int_result, next);
        }
        if (index == args.len) return core.JSValue.int32(int_result);
        result = @floatFromInt(int_result);
    } else {
        result = args[0].as(.float64) orelse return null;
    }
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const number: f64 = if (arg.as(.int)) |int_value|
            @floatFromInt(int_value)
        else
            arg.as(.float64) orelse return null;
        if (!std.math.isNan(result)) {
            result = if (std.math.isNan(number))
                number
            else if (is_max)
                fmax(result, number)
            else
                fmin(result, number);
        }
    }
    return value_ops.numberToValue(result);
}

const mathEntryWithHandler = builtin_dispatch.entryWithHandler;

fn mathUnaryEntry(comptime name: []const u8, comptime id: u32) core.host_function.InternalEntry {
    return .{
        .name = name,
        .length = 1,
        .id = id,
        .magic = id,
        .cproto = .f_f,
        .native_function = .{ .f_f = mathUnaryNative(id) },
        .fallback_function = &mathOpCall,
    };
}

fn mathBinaryEntry(comptime name: []const u8, comptime id: u32) core.host_function.InternalEntry {
    return .{
        .name = name,
        .length = 2,
        .id = id,
        .magic = id,
        .cproto = .f_f_f,
        .native_function = .{ .f_f_f = mathBinaryNative(id) },
        .fallback_function = &mathOpCall,
    };
}

fn mathUnaryNative(comptime id: u32) core.host_function.NativeF64Fn {
    // Keep the illegal-id check at the table site so a new unary entry
    // still fails at compile time. The outlined walk takes `id` at
    // runtime so the leftover typed copies can share one body.
    if (comptime !isUnaryId(id)) @compileError("unsupported unary Math cproto id");
    return &struct {
        fn invoke(value: f64) f64 {
            return mathUnaryInvoke(id, value);
        }
    }.invoke;
}

/// Ids whose Math function takes one number and has no other effect; the
/// single table for them is `mathUnaryInvoke`.
fn isUnaryId(id: u32) bool {
    return switch (id) {
        1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 31, 32, 33, 34, 35, 36 => true,
        else => false,
    };
}

noinline fn mathUnaryInvoke(id: u32, value: f64) f64 {
    return switch (id) {
        1 => @abs(value),
        2 => @floor(value),
        3 => @ceil(value),
        4 => mathRound(value),
        5 => @sqrt(value),
        10 => exp(value),
        11 => libm.sin(value),
        12 => libm.cos(value),
        13 => libm.tan(value),
        14 => std.math.acos(value),
        15 => std.math.asin(value),
        16 => libm.atan(value),
        18 => mathAcosh(value),
        19 => std.math.asinh(value),
        20 => std.math.atanh(value),
        21 => libm.log(value),
        22 => @trunc(value),
        23 => libm.cbrt(value),
        25 => libm.cosh(value),
        26 => libm.expm1(value),
        27 => @as(f64, @floatCast(@as(f16, @floatCast(value)))),
        28 => @as(f64, @floatCast(@as(f32, @floatCast(value)))),
        31 => libm.log1p(value),
        32 => log2(value),
        33 => libm.log10(value),
        34 => mathSign(value),
        35 => std.math.sinh(value),
        36 => std.math.tanh(value),
        else => unreachable,
    };
}

fn mathBinaryNative(comptime id: u32) core.host_function.NativeF64F64Fn {
    return &struct {
        fn invoke(lhs: f64, rhs: f64) f64 {
            return switch (id) {
                6 => mathPow(lhs, rhs),
                17 => std.math.atan2(lhs, rhs),
                else => @compileError("unsupported binary Math cproto id"),
            };
        }
    }.invoke;
}

/// qjs `xorshift64star`.
fn xorshift64star(state: *u64) u64 {
    var x = state.*;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    state.* = x;
    return x *% 0x2545F4914F6CDD1D;
}

/// qjs `js_math_random`: advance the per-realm xorshift
/// state and pack the top 52 bits into a [1.0, 2.0) double, returning d - 1.
fn mathRandom(ctx: *core.JSContext) f64 {
    const v = xorshift64star(&ctx.random_state);
    const bits: u64 = (@as(u64, 0x3ff) << 52) | (v >> 12);
    return @as(f64, @bitCast(bits)) - 1.0;
}

/// Shared record handler for the numeric `Math.*` methods (ids 1..36).
/// With a realm global the arguments take the full spec ToNumber coercion
/// path; without one (bare-runtime callers) the primitive-only `call`
/// fallback below preserves the legacy host-path behavior.
fn mathOpCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    if (host_call.func_obj == null and host_call.global == null) {
        // Explicit bare-runtime algorithmic reuse. It has no callable whose
        // realm could provide coercion or exception intrinsics.
        if (host_call.magic == 9) return value_ops.numberToValue(mathRandom(host_call.ctx));
        const number = try call(host_call.magic, host_call.args);
        return value_ops.numberToValue(number);
    }
    const global = if (host_call.func_obj != null) blk: {
        const realm = try builtin_dispatch.callableRealm(host_call);
        std.debug.assert(realm.realm == host_call.ctx);
        break :blk realm.global;
    } else host_call.global.?; // both null returned above
    return preparedOpCall(host_call.ctx, host_call.output, global, host_call.magic, host_call.args);
}

/// Realm-path scalar `Math.*` computation (ids 1..36). Its two callers are
/// both in this file — the record handler (`mathOpCall`) and the min/max
/// opcode helper (`mathMinMaxDirect`) — and they call it directly rather than
/// through the record table's function pointer: the indirect call and table
/// lookup measurably regress the hottest scalar math (Math.abs/sqrt/floor) by
/// ~5%, so this is the documented hybrid: Math keeps a specialized prepared
/// branch while every other migrated domain unifies on the table. It stays
/// `pub` for that opcode-helper contract, not for a current out-of-file caller.
/// Always invoked with a realm `global`; the bare-runtime fallback stays in
/// `mathOpCall`.
fn preparedOpCall(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, id: u32, args: []const core.JSValue) HostError!core.JSValue {
    const number = switch (id) {
        1 => @abs(try mathArg(ctx, output, global, args, 0)),
        2 => @floor(try mathArg(ctx, output, global, args, 0)),
        3 => @ceil(try mathArg(ctx, output, global, args, 0)),
        4 => mathRound(try mathArg(ctx, output, global, args, 0)),
        5 => @sqrt(try mathArg(ctx, output, global, args, 0)),
        6 => mathPow(try mathArg(ctx, output, global, args, 0), try mathArg(ctx, output, global, args, 1)),
        7 => try mathMinMax(ctx, output, global, args, false),
        8 => try mathMinMax(ctx, output, global, args, true),
        9 => mathRandom(ctx),
        17 => std.math.atan2(try mathArg(ctx, output, global, args, 0), try mathArg(ctx, output, global, args, 1)),
        24 => @as(f64, @floatFromInt(@clz(toUint32Number(try mathArg(ctx, output, global, args, 0))))),
        29 => try mathHypot(ctx, output, global, args),
        30 => @as(f64, @floatFromInt(mathImul(try mathArg(ctx, output, global, args, 0), try mathArg(ctx, output, global, args, 1)))),
        else => if (isUnaryId(id)) mathUnaryInvoke(id, try mathArg(ctx, output, global, args, 0)) else return error.TypeError,
    };
    return value_ops.numberToValue(number);
}

fn mathArg(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, args: []const core.JSValue, index: usize) !f64 {
    if (index >= args.len) return std.math.nan(f64);
    return toMathNumber(ctx, output, global, args[index]);
}

fn toMathNumber(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, value: core.JSValue) !f64 {
    const primitive = try toPrimitiveForNumber(ctx, output, global, value);
    if (primitive.isBigInt()) {
        _ = try exception_ops.throwTypeErrorMessage(ctx, global, "cannot convert bigint to number");
        unreachable;
    }
    if (primitive.is(.symbol)) {
        _ = try exception_ops.throwTypeErrorMessage(ctx, global, "cannot convert symbol to number");
        unreachable;
    }
    const number_value = try value_ops.toNumberValue(ctx.runtime, primitive);
    return value_ops.numberValue(number_value).?;
}

fn mathMinMax(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, args: []const core.JSValue, is_max: bool) !f64 {
    if (args.len == 2) {
        const a_val = args[0];
        const b_val = args[1];
        if (a_val.is(.int) and b_val.is(.int)) {
            const a_i32 = a_val.as(.int).?;
            const b_i32 = b_val.as(.int).?;
            if (a_i32 == 0 and b_i32 == 0) return 0.0;
            return @floatFromInt(if (is_max) (if (a_i32 > b_i32) a_i32 else b_i32) else (if (a_i32 < b_i32) a_i32 else b_i32));
        }
        if (a_val.isNumber() and b_val.isNumber()) {
            const a = primitiveMathNumber(a_val).?;
            const b = primitiveMathNumber(b_val).?;
            if (std.math.isNan(a)) return a;
            if (std.math.isNan(b)) return b;
            return if (is_max) fmax(a, b) else fmin(a, b);
        }
    }
    if (args.len == 0) return if (is_max) -std.math.inf(f64) else std.math.inf(f64);
    if (mathMinMaxPrimitiveFast(args, is_max)) |fast| return fast;
    var result = try toMathNumber(ctx, output, global, args[0]);
    for (args[1..]) |arg| {
        const number = try toMathNumber(ctx, output, global, arg);
        if (!std.math.isNan(result)) {
            result = if (std.math.isNan(number))
                number
            else if (is_max)
                fmax(result, number)
            else
                fmin(result, number);
        }
    }
    return result;
}

fn mathMinMaxPrimitiveFast(args: []const core.JSValue, is_max: bool) ?f64 {
    var result = if (is_max) -std.math.inf(f64) else std.math.inf(f64);
    for (args) |arg| {
        const number = primitiveMathNumber(arg) orelse return null;
        if (!std.math.isNan(result)) {
            result = if (std.math.isNan(number))
                number
            else if (is_max)
                fmax(result, number)
            else
                fmin(result, number);
        }
    }
    return result;
}

fn primitiveMathNumber(value: core.JSValue) ?f64 {
    if (value.is(.int)) return @floatFromInt(value.as(.int).?);
    if (value.is(.float64)) return value.as(.float64).?;
    if (value.as(.boolean)) |bool_value| return if (bool_value) 1 else 0;
    if (value.is(.null_value)) return 0;
    if (value.is(.undefined_value)) return std.math.nan(f64);
    return null;
}

fn fmin(a: f64, b: f64) f64 {
    if (a == 0 and b == 0) return @bitCast(@as(u64, @bitCast(a)) | @as(u64, @bitCast(b)));
    return if (a < b) a else b;
}

fn fmax(a: f64, b: f64) f64 {
    if (a == 0 and b == 0) return @bitCast(@as(u64, @bitCast(a)) & @as(u64, @bitCast(b)));
    return if (a < b) b else a;
}

const mathPow = core.number.exponentiate;

fn mathRound(a: f64) f64 {
    var bits: u64 = @bitCast(a);
    const exponent = (bits >> 52) & 0x7ff;
    if (exponent < 1023) {
        if (exponent == 1022 and bits != 0xbfe0000000000000) {
            bits = (bits & (@as(u64, 1) << 63)) | (@as(u64, 1023) << 52);
        } else {
            bits &= @as(u64, 1) << 63;
        }
    } else if (exponent < 1075) {
        const sign_bit = bits >> 63;
        const one = @as(u64, 1) << @intCast(52 - (exponent - 1023));
        const frac_mask = one - 1;
        bits +%= (one >> 1) -% sign_bit;
        bits &= ~frac_mask;
    }
    return @bitCast(bits);
}

fn mathHypot(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, args: []const core.JSValue) !f64 {
    if (args.len == 0) return 0;
    var result = try toMathNumber(ctx, output, global, args[0]);
    if (args.len == 1) return @abs(result);
    for (args[1..]) |arg| {
        const number = try toMathNumber(ctx, output, global, arg);
        result = core.number.hypot2(result, number);
    }
    return result;
}

fn mathImul(lhs: f64, rhs: f64) i32 {
    const product = toUint32Number(lhs) *% toUint32Number(rhs);
    return @bitCast(product);
}

fn mathSign(value: f64) f64 {
    if (std.math.isNan(value) or value == 0) return value;
    return if (value < 0) -1 else 1;
}

// --- Math.sumPrecise ---------------------------------------------------------

fn mathSumPreciseCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    std.debug.assert(realm.realm == host_call.ctx);
    return mathSumPrecise(
        host_call.ctx,
        host_call.output,
        realm.global,
        host_call.args,
        builtin_dispatch.callerBytecode(host_call),
        builtin_dispatch.callerFrame(host_call),
    );
}

fn mathSumPrecise(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const builtin_dispatch.Bytecode,
    caller_frame: ?*builtin_dispatch.Frame,
) HostError!core.JSValue {
    if (args.len < 1) return exception_ops.throwTypeErrorMessage(ctx, global, "cannot read property 'Symbol.iterator' of undefined");
    const iterator = try iterator_ops.getIterator(ctx, output, global, args[0], caller_function, caller_frame);

    var finite_values = std.ArrayList(f64).empty;
    defer finite_values.deinit(ctx.runtime.nativeAllocator());
    var saw_nan = false;
    var saw_positive_inf = false;
    var saw_negative_inf = false;
    var saw_positive_zero = false;
    var saw_negative_zero = false;

    while (true) {
        const step = try iterator_ops.iteratorStepValue(ctx, output, global, iterator);
        if (step.done) break;
        const number = value_ops.numberValue(step.value) orelse {
            try iterator_ops.iteratorCloseForThrow(ctx, output, global, iterator.iterator);
            return exception_ops.throwTypeErrorMessage(ctx, global, "not a number");
        };
        if (std.math.isNan(number)) {
            saw_nan = true;
        } else if (std.math.isPositiveInf(number)) {
            saw_positive_inf = true;
        } else if (std.math.isNegativeInf(number)) {
            saw_negative_inf = true;
        } else if (number == 0) {
            if (std.math.isNegativeZero(number)) {
                saw_negative_zero = true;
            } else {
                saw_positive_zero = true;
            }
        } else {
            try finite_values.append(ctx.runtime.nativeAllocator(), number);
        }
    }

    if (saw_nan or (saw_positive_inf and saw_negative_inf)) return core.JSValue.float64(std.math.nan(f64));
    if (saw_positive_inf) return core.JSValue.float64(std.math.inf(f64));
    if (saw_negative_inf) return core.JSValue.float64(-std.math.inf(f64));
    if (finite_values.items.len == 0) {
        return if (saw_positive_zero) core.JSValue.int32(0) else core.JSValue.float64(-0.0);
    }

    const rounded = try exactF64Sum(ctx.runtime.nativeAllocator(), finite_values.items);
    return value_ops.numberToValue(rounded);
}

fn exactF64Sum(allocator: std.mem.Allocator, values: []const f64) !f64 {
    var total = bignum.BigInt{ .allocator = allocator };
    defer total.deinit();

    for (values) |number| {
        var term = try exactF64ScaledInteger(allocator, number);
        defer term.deinit();
        const next = try total.add(term);
        total.deinit();
        total = next;
    }

    return try scaledIntegerToF64(allocator, total);
}

fn exactF64ScaledInteger(allocator: std.mem.Allocator, number: f64) !bignum.BigInt {
    const bits: u64 = @bitCast(number);
    const sign_bit = (bits >> 63) != 0;
    const exponent_bits: u16 = @intCast((bits >> 52) & 0x7ff);
    const fraction = bits & ((@as(u64, 1) << 52) - 1);
    const mantissa: u64 = if (exponent_bits == 0) fraction else ((@as(u64, 1) << 52) | fraction);
    const exponent: i32 = if (exponent_bits == 0) -1074 else @as(i32, exponent_bits) - 1023 - 52;
    var base = try bignum.BigInt.fromIntAlloc(allocator, if (sign_bit) -@as(i128, @intCast(mantissa)) else @as(i128, @intCast(mantissa)));
    if (mantissa == 0) return base;
    const shift: usize = @intCast(exponent + 1074);
    const shifted = try base.shl(allocator, shift);
    base.deinit();
    return shifted;
}

fn scaledIntegerToF64(allocator: std.mem.Allocator, value: bignum.BigInt) !f64 {
    if (value.isZero()) return 0;
    var magnitude = try value.cloneWithAllocator(allocator);
    defer magnitude.deinit();
    const negative = magnitude.negative;
    magnitude.negative = false;

    const bit_len = magnitude.bitLengthAbs();
    if (bit_len <= 52) {
        // At most 52 bits: always fits one limb.
        const fraction: u64 = @intCast(magnitude.toUsize().?);
        const bits = (@as(u64, @intFromBool(negative)) << 63) | fraction;
        return @bitCast(bits);
    }

    var exponent = @as(i32, @intCast(bit_len - 1)) - 1074;
    if (exponent > 1023) return if (negative) -std.math.inf(f64) else std.math.inf(f64);

    const shift = bit_len - 53;
    var top_int = if (shift == 0)
        try magnitude.cloneWithAllocator(allocator)
    else
        try magnitude.shr(allocator, shift);
    defer top_int.deinit();
    // Exactly 53 bits after the shift: always fits one limb.
    var significand: u64 = @intCast(top_int.toUsize().?);

    if (shift > 0 and shouldRoundScaledIntegerUp(magnitude, shift, significand)) {
        significand += 1;
        if (significand == (@as(u64, 1) << 53)) {
            significand >>= 1;
            exponent += 1;
            if (exponent > 1023) return if (negative) -std.math.inf(f64) else std.math.inf(f64);
        }
    }

    const exponent_bits: u64 = @intCast(exponent + 1023);
    const fraction = significand & ((@as(u64, 1) << 52) - 1);
    const bits = (@as(u64, @intFromBool(negative)) << 63) | (exponent_bits << 52) | fraction;
    return @bitCast(bits);
}

fn shouldRoundScaledIntegerUp(magnitude: bignum.BigInt, shift: usize, significand: u64) bool {
    if (!magnitude.testBit(shift - 1)) return false;
    if ((significand & 1) != 0) return true;
    var bit: usize = 0;
    while (bit + 1 < shift) : (bit += 1) {
        if (magnitude.testBit(bit)) return true;
    }
    return false;
}

// --- Primitive-only fallback (no-realm callers) ------------------------------

/// QuickJS source map: Math builtin functions in quickjs.c. Primitive-only
/// argument handling used when no realm global is available (host callers on
/// bare runtimes); the record handler above owns the full coercion path.
pub fn call(id: u32, args: []const core.JSValue) !f64 {
    const missing = std.math.nan(f64);
    const a = if (args.len >= 1) try numberValue(args[0]) else missing;
    const b = if (args.len >= 2) try numberValue(args[1]) else missing;
    return switch (id) {
        1 => @abs(a),
        2 => @floor(a),
        3 => @ceil(a),
        4 => mathRound(a),
        5 => @sqrt(a),
        6 => mathPow(a, b),
        7 => mathMinMaxPrimitiveFast(args, false) orelse error.TypeError,
        8 => mathMinMaxPrimitiveFast(args, true) orelse error.TypeError,
        // Random requires per-runtime state and is handled by mathOpCall before
        // this bare-runtime scalar fallback. Never return a fake constant.
        9 => error.TypeError,
        17 => std.math.atan2(a, b),
        24 => @floatFromInt(@clz(toUint32Number(a))),
        29 => mathHypotPrimitive(args),
        30 => @floatFromInt(mathImul(a, b)),
        else => if (isUnaryId(id)) mathUnaryInvoke(id, a) else error.TypeError,
    };
}

/// Math.acosh (§21.3.2.3): NaN below 1. std.math.acosh picks its formula by
/// |x| and returns finite values for many negative inputs.
/// glibc's libm on linux-gnu targets linked with libc, through the
/// fixed-width `*f64` aliases: the plain names bind to compiler_rt's
/// portable copies linked into the same image. Other targets keep the
/// language builtins. The C library is also what QuickJS calls.
const libm = struct {
    const use_libc = builtin.link_libc and builtin.os.tag == .linux and builtin.abi.isGnu();
    extern "c" fn expf64(x: f64) f64;
    extern "c" fn logf64(x: f64) f64;
    extern "c" fn sinf64(x: f64) f64;
    extern "c" fn cosf64(x: f64) f64;
    extern "c" fn tanf64(x: f64) f64;
    inline fn exp(x: f64) f64 {
        return if (comptime use_libc) expf64(x) else @exp(x);
    }
    inline fn log(x: f64) f64 {
        return if (comptime use_libc) logf64(x) else @log(x);
    }
    inline fn sin(x: f64) f64 {
        return if (comptime use_libc) sinf64(x) else @sin(x);
    }
    inline fn cos(x: f64) f64 {
        return if (comptime use_libc) cosf64(x) else @cos(x);
    }
    inline fn tan(x: f64) f64 {
        return if (comptime use_libc) tanf64(x) else @tan(x);
    }
    extern "c" fn atanf64(x: f64) f64;
    extern "c" fn cbrtf64(x: f64) f64;
    extern "c" fn coshf64(x: f64) f64;
    extern "c" fn expm1f64(x: f64) f64;
    extern "c" fn log1pf64(x: f64) f64;
    extern "c" fn log2f64(x: f64) f64;
    extern "c" fn log10f64(x: f64) f64;
    inline fn atan(x: f64) f64 {
        return if (comptime use_libc) atanf64(x) else std.math.atan(x);
    }
    inline fn cbrt(x: f64) f64 {
        return if (comptime use_libc) cbrtf64(x) else std.math.cbrt(x);
    }
    inline fn cosh(x: f64) f64 {
        return if (comptime use_libc) coshf64(x) else std.math.cosh(x);
    }
    inline fn expm1(x: f64) f64 {
        return if (comptime use_libc) expm1f64(x) else std.math.expm1(x);
    }
    inline fn log1p(x: f64) f64 {
        return if (comptime use_libc) log1pf64(x) else std.math.log1p(x);
    }
    inline fn log2(x: f64) f64 {
        return if (comptime use_libc) log2f64(x) else @log2(x);
    }
    inline fn log10(x: f64) f64 {
        return if (comptime use_libc) log10f64(x) else @log10(x);
    }
};

fn mathAcosh(value: f64) f64 {
    if (!(value >= 1)) return std.math.nan(f64);
    return std.math.acosh(value);
}

pub fn exp(value: f64) f64 {
    if (value == 1) return E;
    if (value == -1) return 1.0 / E;
    return libm.exp(value);
}

pub fn log2(value: f64) f64 {
    if (exactPowerOfTwoExponent(value)) |exponent| return @floatFromInt(exponent);
    return libm.log2(value);
}

fn mathHypotPrimitive(args: []const core.JSValue) !f64 {
    if (args.len == 0) return 0;
    var result = try numberValue(args[0]);
    if (args.len == 1) return @abs(result);
    for (args[1..]) |arg| result = core.number.hypot2(result, try numberValue(arg));
    return result;
}

fn exactPowerOfTwoExponent(value: f64) ?i32 {
    if (value <= 0 or !std.math.isFinite(value)) return null;
    const bits: u64 = @bitCast(value);
    const exponent_bits = (bits >> 52) & 0x7ff;
    const fraction = bits & ((@as(u64, 1) << 52) - 1);
    if (exponent_bits == 0) {
        if (fraction == 0 or (fraction & (fraction - 1)) != 0) return null;
        const bit_index: i32 = @intCast(@ctz(fraction));
        return bit_index - 1074;
    }
    if (fraction != 0) return null;
    return @as(i32, @intCast(exponent_bits)) - 1023;
}

fn numberValue(value: core.JSValue) !f64 {
    if (value.is(.int)) return @floatFromInt(value.as(.int).?);
    if (value.is(.float64)) return value.as(.float64).?;
    if (value.as(.boolean)) |v| return if (v) 1 else 0;
    if (value.is(.null_value)) return 0;
    if (value.is(.undefined_value)) return std.math.nan(f64);
    return error.TypeError;
}

test "Math.min/max entries carry the exec_direct arm on the shared handler" {
    var seen: u8 = 0;
    for (internal_entries) |entry| {
        if (entry.id != 7 and entry.id != 8) continue;
        seen += 1;
        try std.testing.expect(core.host_function.genericMagicHandler(entry).? == &mathOpCall);
        try std.testing.expect(entry.managed != null);
        try std.testing.expect(entry.managed.? == &mathMinMaxDirect);
    }
    try std.testing.expectEqual(@as(u8, 2), seen);
}

test "mathMinMaxNumberFast mirrors js_math_min_max over int32/float64 and misses otherwise" {
    const int = core.JSValue.int32;
    const flt = core.JSValue.float64;
    // int32 prefix folds with max_int / min_int and returns JS_NewInt32.
    try std.testing.expectEqual(@as(?i32, 7), mathMinMaxNumberFast(&.{ int(3), int(7), int(2) }, true).?.as(.int));
    try std.testing.expectEqual(@as(?i32, 2), mathMinMaxNumberFast(&.{ int(3), int(7), int(2) }, false).?.as(.int));
    try std.testing.expectEqual(@as(?i32, 5), mathMinMaxNumberFast(&.{int(5)}, true).?.as(.int));
    // No arguments: +/-Infinity as a float.
    try std.testing.expect(std.math.isNegativeInf(mathMinMaxNumberFast(&.{}, true).?.as(.float64).?));
    try std.testing.expect(std.math.isPositiveInf(mathMinMaxNumberFast(&.{}, false).?.as(.float64).?));
    // Mixed int / float leg: the int prefix switches to the float leg.
    try std.testing.expectEqual(@as(?f64, 7.5), mathMinMaxNumberFast(&.{ int(3), flt(7.5), int(2) }, true).?.asNumber());
    try std.testing.expectEqual(@as(?i32, 2), mathMinMaxNumberFast(&.{ int(3), flt(7.5), int(2) }, false).?.as(.int));
    // Int-valued double collapses to int32 like JS_NewFloat64.
    try std.testing.expectEqual(@as(?i32, 9), mathMinMaxNumberFast(&.{ flt(9.0), int(4) }, true).?.as(.int));
    // NaN is sticky once seen, in either position.
    try std.testing.expect(std.math.isNan(mathMinMaxNumberFast(&.{ int(1), flt(std.math.nan(f64)), int(9) }, true).?.as(.float64).?));
    try std.testing.expect(std.math.isNan(mathMinMaxNumberFast(&.{ flt(std.math.nan(f64)), int(9) }, false).?.as(.float64).?));
    // Signed zero: max(-0, +0) is +0, min(+0, -0) is -0.
    try std.testing.expectEqual(@as(?i32, 0), mathMinMaxNumberFast(&.{ flt(-0.0), int(0) }, true).?.as(.int));
    try std.testing.expect(std.math.isNegativeZero(mathMinMaxNumberFast(&.{ int(0), flt(-0.0) }, false).?.as(.float64).?));
    try std.testing.expect(std.math.isNegativeZero(mathMinMaxNumberFast(&.{ flt(-0.0), flt(0.0) }, false).?.as(.float64).?));
    // Anything that needs ToNumber misses to the generic path.
    try std.testing.expect(mathMinMaxNumberFast(&.{ int(1), core.JSValue.boolean(true) }, true) == null);
    try std.testing.expect(mathMinMaxNumberFast(&.{core.JSValue.undefinedValue()}, false) == null);
    try std.testing.expect(mathMinMaxNumberFast(&.{ flt(1.5), core.JSValue.nullValue() }, true) == null);
}

test "mathUnaryInvoke shares one walk across unary Math ids" {
    const ids = [_]u32{ 1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 23, 25, 26, 27, 28, 31, 32, 33, 34, 35, 36 };
    const samples = [_]f64{ 0.25, -2.5, 0, 1, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };
    inline for (ids) |id| {
        const specialized = mathUnaryNative(id);
        for (samples) |sample| {
            const via_id = mathUnaryInvoke(id, sample);
            const via_fn = specialized(sample);
            if (std.math.isNan(via_fn)) {
                try std.testing.expect(std.math.isNan(via_id));
            } else {
                try std.testing.expectEqual(via_fn, via_id);
            }
        }
    }
}
