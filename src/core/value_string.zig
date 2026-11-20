//! The bare-runtime `ToString` fallback: rendering a JSValue as UTF-8 bytes
//! without a realm to route a user-visible `toString` through.
//!
//! Seven hand-written copies of this operation existed — in `exec/value_ops`,
//! `exec/uri_ops`, `exec/array_builtin_ops`, `exec/string_builtin_ops`,
//! `exec/regexp_ops`, `core/typed_array` and `core/number` — together with
//! seven copies of the array leg and six of a BigInt cloner. They had drifted
//! on four axes, three of them accidental:
//!
//!   * float formatting: two copies used the ECMAScript `Number::toString`
//!     algorithm, five used Zig's `{d}`, which disagrees (`1e20` renders as
//!     `1e20`, not `100000000000000000000`). Unified onto the ES algorithm.
//!     The divergence was latent — every reachable path coerces through a
//!     realm-aware `ToString` before arriving here — but it sat one call site
//!     away from being observable.
//!   * BigInt: five copies cloned the value to format it; unified onto
//!     `value_format.appendBigIntBase10`, which does not.
//!   * strings: unified onto `string.appendValueUtf8`.
//!
//! The fourth axis is real and stays, as `Policy`: callers legitimately
//! disagree about Symbols, primitive wrapper objects, and what a value with no
//! `ToString` form becomes. The primitive walk is identical for every policy,
//! so the flag is a runtime value and one outlined helper serves every site.

const std = @import("std");
const ByteList = @import("byte_list.zig").ByteList;

const dtoa = @import("../libs/number_format.zig");
const atom = @import("atom.zig");
const class = @import("class.zig");
const errors = @import("errors.zig");
const object = @import("object.zig");
const runtime = @import("../runtime.zig");
const string = @import("string.zig");
const symbol = @import("symbol.zig");
const value_format = @import("value_format.zig");
const value_mod = @import("value.zig");

const JSRuntime = runtime.JSRuntime;
const JSValue = value_mod.JSValue;
const Object = object.Object;

/// The error set every bare-runtime ToString site shares. Seven files each
/// declared this same union; they now alias it.
pub const AppendStringError = errors.RuntimeError;

pub const Policy = struct {
    /// A Symbol has no `ToString` form. `.describe` writes `Symbol(<desc>)`,
    /// the inspect form the public value printer wants; `.unsupported` falls
    /// through to the `unsupported` arm below, which is what a spec-facing
    /// conversion wants.
    symbol: enum { describe, unsupported } = .unsupported,
    /// Unwrap `Number`/`Boolean`/`BigInt`/`Symbol` wrapper objects to their
    /// primitive before rendering, instead of tagging them `[object Object]`.
    unwrap_wrappers: bool = false,
    /// What a value with no `ToString` form renders as.
    unsupported: enum { object_tag, type_error } = .object_tag,
};

pub noinline fn appendValueString(
    rt: *JSRuntime,
    buffer: *ByteList,
    value: JSValue,
    policy: Policy,
) AppendStringError!void {
    if (policy.symbol == .describe) {
        if (value.asSymbolAtom()) |atom_id| {
            const description = symbol.description(rt, atom_id) orelse "";
            try buffer.appendSlice(rt.nativeAllocator(), "Symbol(");
            try buffer.appendSlice(rt.nativeAllocator(), description);
            try buffer.append(rt.nativeAllocator(), ')');
            return;
        }
    }
    if (value.as(.int)) |int_value| {
        var int_buf: [32]u8 = undefined;
        try buffer.appendSlice(rt.nativeAllocator(), dtoa.formatInt32(&int_buf, int_value));
        return;
    }
    if (value.as(.float64)) |float_value| return appendFloat(rt, buffer, float_value);
    if (value.isBigInt()) return value_format.appendBigIntBase10(rt.nativeAllocator(), buffer, value, rt);
    if (value.as(.boolean)) |bool_value| {
        return buffer.appendSlice(rt.nativeAllocator(), if (bool_value) "true" else "false");
    }
    if (value.is(.undefined_value)) return buffer.appendSlice(rt.nativeAllocator(), "undefined");
    if (value.is(.null_value)) return buffer.appendSlice(rt.nativeAllocator(), "null");
    if (value.isString()) return string.appendValueUtf8(rt, buffer, value);
    if (value.is(.object)) return appendObjectString(rt, buffer, value, policy);
    return unsupportedValue(rt, buffer, policy);
}

fn appendFloat(rt: *JSRuntime, buffer: *ByteList, float_value: f64) AppendStringError!void {
    if (std.math.isNan(float_value)) return buffer.appendSlice(rt.nativeAllocator(), "NaN");
    if (std.math.isPositiveInf(float_value)) return buffer.appendSlice(rt.nativeAllocator(), "Infinity");
    if (std.math.isNegativeInf(float_value)) return buffer.appendSlice(rt.nativeAllocator(), "-Infinity");
    // ToString(-0) is "0", not "-0" (ES Number::toString step 2).
    if (std.math.isNegativeZero(float_value)) return buffer.append(rt.nativeAllocator(), '0');
    var float_buf: [64]u8 = undefined;
    const printed = value_format.formatFiniteNumberAssumeCapacity(&float_buf, float_value);
    return buffer.appendSlice(rt.nativeAllocator(), printed);
}

fn appendObjectString(
    rt: *JSRuntime,
    buffer: *ByteList,
    value: JSValue,
    policy: Policy,
) AppendStringError!void {
    const header = value.refHeader() orelse return;
    const object_value = Object.fromHeader(header);
    if (object_value.class_id == class.ids.string) {
        const data = object_value.objectData() orelse return error.TypeError;
        return appendValueString(rt, buffer, data, policy);
    }
    if (policy.unwrap_wrappers) {
        if (object_value.class_id == class.ids.number or object_value.class_id == class.ids.boolean or
            object_value.class_id == class.ids.big_int or object_value.class_id == class.ids.symbol)
        {
            const primitive = (object_value.objectData() orelse return error.TypeError);
            return appendValueString(rt, buffer, primitive, policy);
        }
    }
    if (object_value.class_id == class.ids.array_buffer) {
        return buffer.appendSlice(rt.nativeAllocator(), "[object ArrayBuffer]");
    }
    if (object_value.class_id == class.ids.promise) {
        return buffer.appendSlice(rt.nativeAllocator(), "[object Promise]");
    }
    if (object_value.isArray()) return appendArrayString(rt, buffer, object_value, policy);
    return buffer.appendSlice(rt.nativeAllocator(), "[object Object]");
}

fn unsupportedValue(rt: *JSRuntime, buffer: *ByteList, policy: Policy) AppendStringError!void {
    return switch (policy.unsupported) {
        .object_tag => buffer.appendSlice(rt.nativeAllocator(), "[object Object]"),
        // qjs `JS_ToString` throws for Symbols rather than tagging them; the
        // RegExp constructor legs rely on it.
        .type_error => error.TypeError,
    };
}

/// The `Array.prototype.join`-shaped rendering an array gets from ToString:
/// comma-separated elements with undefined and null rendering as empty.
/// Native property reads can materialize AUTOINIT and collect; this is not
/// a no-GC traversal even though it does not invoke JavaScript ToString.
fn appendArrayString(
    rt: *JSRuntime,
    buffer: *ByteList,
    array: *Object,
    policy: Policy,
) AppendStringError!void {
    var values = [_]JSValue{ array.value(), JSValue.undefinedValue() };
    const live: []JSValue = &values;
    const slices = [_]runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);

    // A native property read may materialize AUTOINIT; recursive array
    // rendering can reach another such read. Reacquire the owner each time.
    var index: u32 = 0;
    while (index < Object.fromHeader(values[0].cycleMarkHeader().?).arrayLength()) : (index += 1) {
        if (index != 0) try buffer.append(rt.nativeAllocator(), ',');
        values[1] = try Object.fromHeader(values[0].cycleMarkHeader().?).getProperty(atom.Atom.taggedInt(index));
        if (!values[1].is(.undefined_value) and !values[1].is(.null_value)) try appendValueString(rt, buffer, values[1], policy);
    }
}
