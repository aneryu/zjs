//! Global URI encode/decode and Annex B escape/unescape builtin records.
//!
//! Inputs are borrowed until their last read; native output buffers outlive
//! that read window, and returned JSValues follow the caller's root contract. Realm-aware
//! paths perform observable ToString and create named URI errors, while the
//! narrow primitive helpers remain usable without a realm. The algorithms map
//! to QuickJS URIError/decoder/encoder code.

const core = @import("../core/root.zig");
const unicode = @import("../libs/unicode.zig");
const std = @import("std");
const builtin_dispatch = @import("builtin_dispatch.zig");
const exception_ops = @import("exception_ops.zig");
const string_ops = @import("string_ops.zig");
const value_ops = @import("value_ops.zig");

const HostError = exception_ops.HostError;

/// Domain-local ids for the legacy `escape`/`unescape` globals, shared through
/// `core/uri.zig`. The four
/// `encodeURI`/`decodeURI` records use the `methodId` mode selector (1..4);
/// these continue the same `.uri` id space. All six installed globals carry
/// their record directly.
const escape_id = core.uri.escape_id;
const unescape_id = core.uri.unescape_id;

const AppendStringError = core.value_string.AppendStringError;

/// Throw a `URIError` with `message` (mirrors qjs `js_throw_URIError`,
/// quickjs.c): construct the error value, set the context exception, and
/// return the `error.URIError` sentinel. The exception value is preserved by the
/// host-call boundary's `hasException()` check, so the specific message survives.
/// On the bare-runtime path (no realm global) there is no error prototype to build
/// against, so the bare `error.URIError` sentinel is returned unchanged.
fn throwUriErrorMessage(ctx: *core.JSContext, global: ?*core.Object, message: []const u8) HostError {
    const active_global = global orelse return error.URIError;
    const error_value = try exception_ops.createNamedError(ctx, active_global, "URIError", message);
    _ = ctx.throwValue(error_value);
    return error.URIError;
}

/// Declaration table: one entry per global URI builtin plus the legacy
/// `escape`/`unescape` globals. `id` is the `methodId` mode selector (1..4)
/// for the URI functions and `escape_id`/`unescape_id` for the legacy pair,
/// reused as the dispatch `magic`. The typed record handler (`uriCall`) coerces
/// the input through the VM Annex B ToString path when a realm global is
/// present and falls back to the primitive-only bodies (`call`/`escape`/
/// `unescape`) on bare runtimes.
pub const internal_entries = [_]core.host_function.InternalEntry{
    uriEntry("encodeURI", @intFromEnum(core.uri.UriMethod.encode_uri)),
    uriEntry("encodeURIComponent", @intFromEnum(core.uri.UriMethod.encode_uri_component)),
    uriEntry("decodeURI", @intFromEnum(core.uri.UriMethod.decode_uri)),
    uriEntry("decodeURIComponent", @intFromEnum(core.uri.UriMethod.decode_uri_component)),
    uriNamedEntry("escape", escape_id),
    uriNamedEntry("unescape", unescape_id),
};

fn uriEntry(comptime name: []const u8, comptime mode: u32) core.host_function.InternalEntry {
    return uriNamedEntry(name, mode);
}

fn uriNamedEntry(comptime name: []const u8, comptime id: u32) core.host_function.InternalEntry {
    return .{
        .name = name,
        .length = 1,
        .id = id,
        .magic = id,
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(&uriCall),
    };
}

/// Shared record handler for the global URI functions and the legacy
/// `escape`/`unescape` pair. With a realm global the input is string-coerced
/// through the VM (Annex B ToString); without one the primitive-only bodies
/// preserve the legacy host behavior on bare runtimes. Both modes invoke the
/// same method bodies (`call`/`escape`/`unescape`) below, so exec routes its
/// direct call sites here through `callInternalRecord` instead of naming them.
fn uriCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    return uriCallRooted(native_ctx, native_this, native_args, native_magic) catch |err| switch (err) {
        error.RootGenerationExhausted => error.OutOfMemory,
        // These refs belong to one local, active scope on the callable realm.
        error.RootAlreadyActive, error.RootMutationDuringCollection, error.WrongRuntime, error.InactiveRoot, error.InvalidRootIndex => std.debug.panic("URI value contract: {s}", .{@errorName(err)}),
        else => |other| other,
    };
}

fn uriCallRooted(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) !core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const ctx = host_call.ctx;
    // The VM's name fallback deliberately invokes this record without a
    // function object. Observable URI functions use only the atomic realm view;
    // the optional legacy global belongs solely to that synthetic reuse.
    const call_global: ?*core.Object = if (host_call.func_obj != null) blk: {
        const realm = try builtin_dispatch.callableRealm(host_call);
        std.debug.assert(realm.realm == ctx);
        break :blk realm.global;
    } else host_call.global;
    const mode: u32 = host_call.magic;
    const input = value_ops.argOrUndefined(host_call.args, 0);
    if (call_global) |global| {
        // Realm path: coerce the argument through the user-visible ToString
        // (Annex B) before the body, except an already-string input which the
        // body consumes directly (matching the retired exec coercion glue).
        if (input.isString()) return uriBody(ctx, global, mode, input);
        var roots = core.runtime.ExactValueRoots(2){};
        try roots.activate(ctx.runtime);
        defer roots.deactivate();
        const global_root = try roots.ref(0);
        const value_root = try roots.ref(1);
        try global_root.set(ctx.runtime, global.value());
        try value_root.set(ctx.runtime, input);
        try value_root.set(ctx.runtime, try string_ops.toStringForAnnexB(
            ctx,
            host_call.output,
            global,
            try value_root.get(ctx.runtime),
            builtin_dispatch.callerBytecode(host_call),
            builtin_dispatch.callerFrame(host_call),
        ));
        return uriBody(ctx, core.Object.fromHeader((try global_root.get(ctx.runtime)).cycleMarkHeader().?), mode, try value_root.get(ctx.runtime));
    }
    // Bare-runtime primitive path (no realm global for specific URIError text).
    return uriBody(ctx, null, mode, input);
}

/// Dispatch a `.uri` record id to its primitive method body. `global` is the
/// realm global used to build specific `URIError` messages, or null on bare
/// runtimes.
fn uriBody(ctx: *core.JSContext, global: ?*core.Object, mode: u32, input: core.JSValue) HostError!core.JSValue {
    const rt = ctx.runtime;
    return switch (mode) {
        escape_id => escape(rt, input),
        unescape_id => unescape(rt, input),
        else => call(ctx, global, mode, input),
    };
}

// The single-four-byte-escape probe lives in engine core (`core/uri.zig`) so
// exec's `decodeURI(...) === String.fromCharCode(...)` fusion can reach it.
const decodeSingleFourByteEscapeUnitsFromAscii = core.uri.decodeSingleFourByteEscapeUnitsFromAscii;
const fastHexPair = core.uri.fastHexPair;

// `methodId` relocated to engine core
// (`core/host_function.zig`, `builtin_method_id_lookup.uri`) in Phase 6b-3
// STEP 2; re-exported here unchanged.
pub const methodId = core.host_function.builtin_method_id_lookup.uri.methodId;

fn uriUnitCount(bytes: []const u8, unit_size: u8) usize {
    std.debug.assert(unit_size == 1 or unit_size == 2);
    std.debug.assert(bytes.len % @as(usize, unit_size) == 0);
    return bytes.len / unit_size;
}

inline fn uriUnitAt(bytes: []const u8, unit_size: u8, index: usize) u16 {
    if (unit_size == 1) return bytes[index];
    const ptr: *const u16 = @ptrCast(@alignCast(bytes.ptr + index * 2));
    return ptr.*;
}

fn uriUtf16Bytes(units: []const u16) []const u8 {
    return std.mem.sliceAsBytes(units);
}

/// qjs `hex_decode`: `k` must point at '%' (else URIError
/// "expecting %"); two hex digits must follow within the string, else URIError
/// "expecting hex digit".
fn uriHexDecodeAt(
    ctx: *core.JSContext,
    global: ?*core.Object,
    bytes: []const u8,
    unit_size: u8,
    k: usize,
) HostError!u8 {
    const n = uriUnitCount(bytes, unit_size);
    if (k >= n or uriUnitAt(bytes, unit_size, k) != '%') return throwUriErrorMessage(ctx, global, "expecting %");
    if (k + 3 > n) return throwUriErrorMessage(ctx, global, "expecting hex digit");
    const hi = unicode.asciiHexDigitValueUnit(uriUnitAt(bytes, unit_size, k + 1)) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
    const lo = unicode.asciiHexDigitValueUnit(uriUnitAt(bytes, unit_size, k + 2)) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
    return (hi << 4) | lo;
}

/// qjs `isURIReserved`.
fn isUriReservedChar(c: u32) bool {
    if (c >= 0x100) return false;
    return std.mem.indexOfScalar(u8, "#$&+,/:;=?@", @intCast(c)) != null;
}

/// Faithful port of qjs `js_global_decodeURI`: walk the
/// source string's code units; '%' starts a hex escape; a lead byte >= 0x80
/// assembles a %XX-encoded UTF-8 sequence, validated (c_min / 0x10FFFF /
/// surrogates -> URIError "malformed UTF-8", thrown via `throwUriErrorMessage`)
/// and emitted as a code point (surrogate pair when > 0xFFFF, the qjs
/// string_buffer_putc); non-component keeps URI-reserved ASCII escaped.
noinline fn decodeUriUnits(
    ctx: *core.JSContext,
    global: ?*core.Object,
    bytes: []const u8,
    unit_size: u8,
    component: bool,
) HostError!core.JSValue {
    const rt = ctx.runtime;
    const unit_len = uriUnitCount(bytes, unit_size);
    var out = std.ArrayList(u16).empty;
    defer out.deinit(rt.nativeAllocator());
    try out.ensureTotalCapacity(rt.nativeAllocator(), unit_len);
    var k: usize = 0;
    while (k < unit_len) {
        var c: u32 = uriUnitAt(bytes, unit_size, k);
        if (c == '%') {
            const lead = try uriHexDecodeAt(ctx, global, bytes, unit_size, k);
            k += 3;
            c = lead;
            if (lead < 0x80) {
                if (!component and isUriReservedChar(c)) {
                    c = '%';
                    k -= 2;
                }
            } else {
                var n: u8 = 0;
                var c_min: u32 = 1;
                if (lead >= 0xc0 and lead <= 0xdf) {
                    n = 1;
                    c_min = 0x80;
                    c = lead & 0x1f;
                } else if (lead >= 0xe0 and lead <= 0xef) {
                    n = 2;
                    c_min = 0x800;
                    c = lead & 0x0f;
                } else if (lead >= 0xf0 and lead <= 0xf7) {
                    n = 3;
                    c_min = 0x10000;
                    c = lead & 0x07;
                } else {
                    n = 0;
                    c_min = 1;
                    c = 0;
                }
                while (n > 0) : (n -= 1) {
                    const c1 = try uriHexDecodeAt(ctx, global, bytes, unit_size, k);
                    k += 3;
                    if ((c1 & 0xc0) != 0x80) {
                        c = 0;
                        break;
                    }
                    c = (c << 6) | (c1 & 0x3f);
                }
                // js_global_decodeURI: overlong / out-of-range
                // / surrogate code point -> URIError "malformed UTF-8".
                if (c < c_min or c > 0x10FFFF or (c >= 0xD800 and c <= 0xDFFF)) {
                    return throwUriErrorMessage(ctx, global, "malformed UTF-8");
                }
            }
        } else {
            k += 1;
        }
        if (c > 0xFFFF) {
            const v = c - 0x10000;
            try out.append(rt.nativeAllocator(), @intCast(0xD800 + (v >> 10)));
            try out.append(rt.nativeAllocator(), @intCast(0xDC00 + (v & 0x3FF)));
        } else {
            try out.append(rt.nativeAllocator(), @intCast(c));
        }
    }
    return (try core.string.String.createUtf16(rt, out.items)).value();
}

/// QuickJS source map: global URI encode/decode functions in quickjs.c.
/// `global` is the realm global used to build specific `URIError` messages
/// (`js_throw_URIError`); on bare runtimes it is null and the bare
/// `error.URIError` sentinel is surfaced instead.
pub fn call(ctx: *core.JSContext, global: ?*core.Object, mode: u32, input: core.JSValue) HostError!core.JSValue {
    const rt = ctx.runtime;
    const method = std.enums.fromInt(core.uri.UriMethod, mode);
    const decode = if (method) |decoded| decoded.isDecode() else false;
    const component = if (method) |decoded| decoded.isComponent() else false;
    if (decode) {
        // Fast path: string inputs (the common case in real-world callers
        // and in tight 4-byte-UTF-8 URI sweeps) avoid the
        // `appendValueString` round-trip. We decode straight from the
        // string's owned bytes into a small stack buffer, falling back
        // to an `ArrayList` only when the result outgrows the buffer.
        // The fast path is restricted to ASCII content because the URI
        // percent escapes are ASCII. Non-ASCII flat strings use the code-unit
        // decoder directly; ropes first snapshot their original UTF-16 units.
        if (try stringInputValue(input)) |string_value| {
            if (!stringValueContainsPercent(rt, string_value)) return string_value;
            if (core.string.asFlat(string_value)) |string_data| {
                switch (string_data.resolveData()) {
                    // The stack-buffer fast path is ASCII-only; any non-ASCII
                    // unit routes to the faithful qjs js_global_decodeURI walk
                    // (previously non-ASCII was mangled byte-wise).
                    .latin1 => |bytes| {
                        for (bytes) |byte| {
                            if (byte >= 0x80) return decodeUriUnits(ctx, global, bytes, 1, component);
                        }
                    },
                    .utf16 => |units| {
                        for (units) |unit| {
                            if (unit >= 0x80) return decodeUriUnits(ctx, global, uriUtf16Bytes(units), 2, component);
                        }
                    },
                }
                if (try decodeStringDataFast(ctx, global, string_data, component)) |result| {
                    return result;
                }
            } else {
                // Snapshot rope units without flattening. The decoder may
                // allocate its result or an error after the borrow ends.
                var units = std.ArrayList(u16).empty;
                defer units.deinit(rt.nativeAllocator());
                try appendStringCodeUnits(rt, &units, string_value);
                return decodeUriUnits(ctx, global, uriUtf16Bytes(units.items), 2, component);
            }
        }
    } else if (method != null) {
        if (try stringInputValue(input)) |string_value| {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(rt.nativeAllocator());
            try encodeStringValue(ctx, global, &out, string_value, component);
            // Percent-encoding emits ASCII only: no UTF-8 decode pass.
            const str = try core.string.String.createAscii(rt, out.items);
            return str.value();
        }
    }

    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try appendValueString(rt, &bytes, input);

    if (decode) {
        // Coerced (non-string) inputs decode through the same faithful
        // unit-level walk over the real string content.
        const coerced = try core.string.String.createUtf8(rt, bytes.items);
        return switch (coerced.resolveData()) {
            .latin1 => |latin1| decodeUriUnits(ctx, global, latin1, 1, component),
            .utf16 => |units| decodeUriUnits(ctx, global, uriUtf16Bytes(units), 2, component),
        };
    }

    var out = std.ArrayList(u8).empty;
    defer out.deinit(rt.nativeAllocator());
    switch (method orelse return error.TypeError) {
        .encode_uri => try encodeBytes(rt, &out, bytes.items, false),
        .encode_uri_component => try encodeBytes(rt, &out, bytes.items, true),
        .decode_uri, .decode_uri_component => return error.TypeError,
    }

    // Percent-encoding emits ASCII only: no UTF-8 decode pass.
    const str = try core.string.String.createAscii(rt, out.items);
    return str.value();
}

/// Stack-buffered decode for `decodeURI` / `decodeURIComponent` on string
/// inputs. Non-ASCII content is routed to the code-unit decoder by the
/// caller; the nullable result defensively rejects wide non-ASCII inputs.
///
/// The stack buffer is sized so that 4-byte-UTF-8 URI sweeps
/// (`decodeURI("%F0%9F%98%80")` and similar) never spills to the heap.
/// Larger strings spill to an `ArrayList`.
fn decodeStringDataFast(ctx: *core.JSContext, global: ?*core.Object, string_value: *core.string.String, component: bool) HostError!?core.JSValue {
    const rt = ctx.runtime;
    switch (string_value.resolveData()) {
        .latin1 => |bytes| return try decodeAsciiBytes(ctx, global, bytes, component),
        .utf16 => |units| {
            for (units) |unit| if (unit > 0x7f) return null;
            var stack_buf: [128]u8 = undefined;
            if (units.len > stack_buf.len) {
                var bytes = std.ArrayList(u8).empty;
                defer bytes.deinit(rt.nativeAllocator());
                try bytes.ensureTotalCapacity(rt.nativeAllocator(), units.len);
                for (units) |unit| bytes.appendAssumeCapacity(@intCast(unit));
                return try decodeAsciiBytes(ctx, global, bytes.items, component);
            }
            for (units, 0..) |unit, idx| stack_buf[idx] = @intCast(unit);
            return try decodeAsciiBytes(ctx, global, stack_buf[0..units.len], component);
        },
    }
}

/// Decode `%XX` escapes from an ASCII byte slice. The decoded form lives on
/// a 128-byte stack buffer for the common short-input case; longer outputs
/// (or unusually large inputs) spill to a heap `ArrayList`.
fn decodeAsciiBytes(ctx: *core.JSContext, global: ?*core.Object, bytes: []const u8, component: bool) HostError!core.JSValue {
    const rt = ctx.runtime;
    if (try decodeSingleFourByteEscape(rt, bytes)) |result| return result;

    // Worst case after decoding is `bytes.len` bytes (each `%XX` triplet
    // collapses to 1 byte; reserved characters preserve their `%XX` form
    // when component=false, also length-bounded).
    var stack_buf: [128]u8 = undefined;
    if (bytes.len <= stack_buf.len) {
        var len: usize = 0;
        try decodeBytesInto(ctx, global, stack_buf[0..], bytes, component, &len);
        const str = try core.string.String.createUtf8(rt, stack_buf[0..len]);
        return str.value();
    }
    var out = std.ArrayList(u8).empty;
    defer out.deinit(rt.nativeAllocator());
    if (try decodeBytesAs(.latin1, ctx, global, &out, bytes, component)) {
        const str = try core.string.String.createLatin1(rt, out.items);
        return str.value();
    }
    out.clearRetainingCapacity();
    try decodeBytes(ctx, global, &out, bytes, component);
    const str = try core.string.String.createUtf8(rt, out.items);
    return str.value();
}

fn decodeSingleFourByteEscape(rt: *core.JSRuntime, bytes: []const u8) !?core.JSValue {
    const units = decodeSingleFourByteEscapeUnitsFromAscii(bytes) orelse return null;
    const cached = try rt.recentTwoUnitString(units.high, units.low);
    return cached.value();
}

pub fn escape(rt: *core.JSRuntime, input: core.JSValue) !core.JSValue {
    var units = std.ArrayList(u16).empty;
    defer units.deinit(rt.nativeAllocator());
    try appendValueCodeUnits(rt, &units, input);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(rt.nativeAllocator());
    for (units.items) |unit| {
        if (unit <= 0xff) {
            const ch: u8 = @intCast(unit);
            if (isAnnexBEscapeUnmodified(ch)) {
                try out.append(rt.nativeAllocator(), ch);
            } else {
                const encoded = percentEncodedByte(ch);
                try out.appendSlice(rt.nativeAllocator(), &encoded);
            }
        } else {
            const encoded = percentEncodedUnit(unit);
            try out.appendSlice(rt.nativeAllocator(), &encoded);
        }
    }
    // Percent-encoding emits ASCII only: no UTF-8 decode pass.
    const str = try core.string.String.createAscii(rt, out.items);
    return str.value();
}

pub fn unescape(rt: *core.JSRuntime, input: core.JSValue) !core.JSValue {
    var units = std.ArrayList(u16).empty;
    defer units.deinit(rt.nativeAllocator());
    try appendValueCodeUnits(rt, &units, input);

    var out = std.ArrayList(u16).empty;
    defer out.deinit(rt.nativeAllocator());
    var index: usize = 0;
    while (index < units.items.len) : (index += 1) {
        var unit = units.items[index];
        if (unit == '%' and index + 1 < units.items.len) {
            if (units.items[index + 1] == 'u' and
                index + 5 < units.items.len and
                isHexCodeUnit(units.items[index + 2]) and
                isHexCodeUnit(units.items[index + 3]) and
                isHexCodeUnit(units.items[index + 4]) and
                isHexCodeUnit(units.items[index + 5]))
            {
                unit = (@as(u16, hexCodeUnitValue(units.items[index + 2])) << 12) |
                    (@as(u16, hexCodeUnitValue(units.items[index + 3])) << 8) |
                    (@as(u16, hexCodeUnitValue(units.items[index + 4])) << 4) |
                    @as(u16, hexCodeUnitValue(units.items[index + 5]));
                index += 5;
            } else if (index + 2 < units.items.len and
                isHexCodeUnit(units.items[index + 1]) and
                isHexCodeUnit(units.items[index + 2]))
            {
                unit = (@as(u16, hexCodeUnitValue(units.items[index + 1])) << 4) |
                    @as(u16, hexCodeUnitValue(units.items[index + 2]));
                index += 2;
            }
        }
        try out.append(rt.nativeAllocator(), unit);
    }

    const str = try core.string.String.createUtf16(rt, out.items);
    return str.value();
}

fn stringInputValue(input: core.JSValue) !?core.JSValue {
    if (input.isString()) {
        return input;
    }
    if (input.is(.object)) {
        const header = input.refHeader() orelse return null;
        const object_value = core.Object.fromHeader(header);
        if (object_value.class_id == core.class.ids.string) {
            const data = object_value.objectData() orelse return error.TypeError;
            return data;
        }
    }
    return null;
}

fn encodeStringValue(ctx: *core.JSContext, global: ?*core.Object, out: *std.ArrayList(u8), value: core.JSValue, component: bool) HostError!void {
    const rt = ctx.runtime;
    const invalid: ?[]const u8 = blk: {
        var borrow = core.runtime.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        var iterator = core.string.StringValueIterator.init(value);
        var high: ?u16 = null;
        while (iterator.next()) |chunk| {
            // Latin-1 holds no surrogate: unless one is pending, a whole run
            // of characters that stay as they are is one append.
            if (high == null) switch (chunk) {
                .latin1 => |bytes| {
                    try encodeLatin1(rt, out, bytes, component);
                    continue;
                },
                .utf16 => {},
            };
            for (0..chunk.len()) |index| {
                try rt.interrupt.pollNativeWork();
                const unit: u16 = switch (chunk) {
                    .latin1 => |bytes| bytes[index],
                    .utf16 => |units| units[index],
                };
                if (high) |lead| {
                    if (!unicode.isLowSurrogateUnit(unit)) break :blk "expecting surrogate pair";
                    try encodeCodepoint(rt, out, unicode.codePointFromSurrogatePair(lead, unit), component);
                    high = null;
                } else if (unicode.isHighSurrogateUnit(unit)) {
                    high = unit;
                } else if (unicode.isLowSurrogateUnit(unit)) {
                    break :blk "invalid character";
                } else {
                    try encodeCodepoint(rt, out, unit, component);
                }
            }
        }
        if (high != null) break :blk "expecting surrogate pair";
        break :blk null;
    };
    // Constructing the named error may collect. No leaf slice or iterator
    // remains in use once this exits the no-GC read window.
    if (invalid) |message| return throwUriErrorMessage(ctx, global, message);
}

fn encodeLatin1(rt: *core.JSRuntime, out: *std.ArrayList(u8), bytes: []const u8, component: bool) !void {
    const slice_len = 4096;
    var start: usize = 0;
    while (start < bytes.len) {
        const slice = bytes[start..@min(bytes.len, start + slice_len)];
        // One interrupt unit per character, as the per-unit loop polls.
        try rt.interrupt.pollNativeBulkWork(slice.len * core.interrupt.native_bulk_bytes_per_unit);
        // A character grows to at most two escapes (six bytes).
        try out.ensureUnusedCapacity(rt.nativeAllocator(), slice.len * 6);
        var index: usize = 0;
        while (index < slice.len) {
            var end = index;
            while (end < slice.len and keepsUnescaped(slice[end], component)) end += 1;
            out.appendSliceAssumeCapacity(slice[index..end]);
            if (end == slice.len) break;
            const byte = slice[end];
            if (byte < 0x80) {
                out.appendSliceAssumeCapacity(&percentEncodedByte(byte));
            } else {
                // U+0080..U+00FF: two UTF-8 bytes.
                out.appendSliceAssumeCapacity(&percentEncodedByte(0xc0 | (byte >> 6)));
                out.appendSliceAssumeCapacity(&percentEncodedByte(0x80 | (byte & 0x3f)));
            }
            index = end + 1;
        }
        start += slice.len;
    }
}

inline fn keepsUnescaped(ch: u8, component: bool) bool {
    return ch < 0x80 and (isUnescaped(ch) or (!component and isReserved(ch)));
}

fn encodeCodepoint(rt: *core.JSRuntime, out: *std.ArrayList(u8), codepoint: u21, component: bool) !void {
    if (codepoint <= 0x7f) {
        const ch: u8 = @intCast(codepoint);
        if (isUnescaped(ch) or (!component and isReserved(ch))) {
            try out.append(rt.nativeAllocator(), ch);
            return;
        }
    }
    var encoded: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &encoded) catch return error.URIError;
    for (encoded[0..len]) |byte| try appendPercentByte(rt, out, byte);
}

fn appendPercentByte(rt: *core.JSRuntime, out: *std.ArrayList(u8), byte: u8) !void {
    const encoded = percentEncodedByte(byte);
    try out.appendSlice(rt.nativeAllocator(), &encoded);
}

fn stringValueContainsPercent(rt: *core.JSRuntime, value: core.JSValue) bool {
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    var iterator = core.string.StringValueIterator.init(value);
    while (iterator.next()) |chunk| {
        const found = switch (chunk) {
            .latin1 => |bytes| std.mem.indexOfScalar(u8, bytes, '%') != null,
            .utf16 => |units| std.mem.indexOfScalar(u16, units, '%') != null,
        };
        if (found) return true;
    }
    return false;
}

fn encodeBytes(rt: *core.JSRuntime, out: *std.ArrayList(u8), bytes: []const u8, component: bool) !void {
    for (bytes) |ch| {
        if (isUnescaped(ch) or (!component and isReserved(ch))) {
            try out.append(rt.nativeAllocator(), ch);
        } else {
            const encoded = percentEncodedByte(ch);
            try out.appendSlice(rt.nativeAllocator(), &encoded);
        }
    }
}

fn percentEncodedByte(byte: u8) [3]u8 {
    return .{ '%', unicode.asciiUpperHexDigitChar(byte >> 4), unicode.asciiUpperHexDigitChar(byte & 0x0f) };
}

fn percentEncodedUnit(unit: u16) [6]u8 {
    return .{
        '%',
        'u',
        unicode.asciiUpperHexDigitChar((unit >> 12) & 0x0f),
        unicode.asciiUpperHexDigitChar((unit >> 8) & 0x0f),
        unicode.asciiUpperHexDigitChar((unit >> 4) & 0x0f),
        unicode.asciiUpperHexDigitChar(unit & 0x0f),
    };
}

fn decodeBytes(ctx: *core.JSContext, global: ?*core.Object, out: *std.ArrayList(u8), bytes: []const u8, component: bool) HostError!void {
    _ = try decodeBytesAs(.utf8, ctx, global, out, bytes, component);
}

/// What `decodeBytesAs` writes: UTF-8, or one byte per code unit when every
/// decoded code point is Latin-1 (the string's own representation, so no
/// transcoding pass follows).
const DecodeOutput = enum { utf8, latin1 };

/// `decodeBytes` into `out` as `output`. Latin-1 output returns false, having
/// thrown nothing, at the first code point past U+00FF; `out` is then
/// partial and the caller decodes again as UTF-8. Both outputs validate in
/// the same order, so an error raised here is the error UTF-8 would raise.
fn decodeBytesAs(comptime output: DecodeOutput, ctx: *core.JSContext, global: ?*core.Object, out: *std.ArrayList(u8), bytes: []const u8, component: bool) HostError!bool {
    const rt = ctx.runtime;
    // Decoding never lengthens the text, in either output.
    try out.ensureTotalCapacity(rt.nativeAllocator(), bytes.len);
    var index: usize = 0;
    while (index < bytes.len) {
        try ctx.runtime.interrupt.pollNativeWork();
        if (bytes[index] != '%') {
            // The run up to the next escape copies as is. Short runs (the
            // usual case between escapes) are scanned in place.
            var run_end = index + 1;
            while (run_end < bytes.len and run_end - index < 16 and bytes[run_end] != '%') run_end += 1;
            if (run_end < bytes.len and bytes[run_end] != '%') {
                run_end = std.mem.indexOfScalarPos(u8, bytes, run_end, '%') orelse bytes.len;
            }
            const end = @min(run_end, index + 4096);
            // One interrupt unit per byte, as the per-byte loop polls.
            try ctx.runtime.interrupt.pollNativeBulkWork((end - index) * core.interrupt.native_bulk_bytes_per_unit);
            out.appendSliceAssumeCapacity(bytes[index..end]);
            index = end;
            continue;
        }
        // hex_decode: missing hex digits -> "expecting hex digit".
        if (index + 2 >= bytes.len) {
            return throwUriErrorMessage(ctx, global, "expecting hex digit");
        }
        const decoded = fastHexPair(bytes[index + 1], bytes[index + 2]) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
        index += 3;
        if (!component and isReserved(decoded)) {
            out.appendSliceAssumeCapacity(bytes[index - 3 .. index]);
        } else if (decoded < 0x80) {
            out.appendAssumeCapacity(decoded);
        } else {
            const codepoint = try decodeEscapedUtf8Sequence(ctx, global, bytes, &index, decoded);
            switch (output) {
                .latin1 => {
                    if (codepoint > 0xff) return false;
                    out.appendAssumeCapacity(@intCast(codepoint));
                },
                .utf8 => {
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(codepoint, &encoded) catch return throwUriErrorMessage(ctx, global, "malformed UTF-8");
                    // A sequence of n escapes (3n input bytes) encodes to n bytes.
                    out.appendSliceAssumeCapacity(encoded[0..len]);
                },
            }
        }
    }
    return true;
}

/// The code point of the UTF-8 sequence whose lead byte `lead` (>= 0x80)
/// was just decoded from an escape, reading its continuation escapes from
/// `bytes[index.*..]`. qjs js_global_decodeURI's checks, in its order.
fn decodeEscapedUtf8Sequence(ctx: *core.JSContext, global: ?*core.Object, bytes: []const u8, index: *usize, lead: u8) HostError!u21 {
    const DecodedUtf8 = struct {
        count: u3,
        min: u21,
        codepoint: u21,
    };
    var decoded_utf8: DecodedUtf8 = if (lead >= 0xc0 and lead <= 0xdf)
        .{ .count = 1, .min = 0x80, .codepoint = lead & 0x1f }
    else if (lead >= 0xe0 and lead <= 0xef)
        .{ .count = 2, .min = 0x800, .codepoint = lead & 0x0f }
    else if (lead >= 0xf0 and lead <= 0xf7)
        .{ .count = 3, .min = 0x10000, .codepoint = lead & 0x07 }
    else
        .{ .count = 0, .min = 1, .codepoint = 0 };

    var remaining = decoded_utf8.count;
    while (remaining > 0) : (remaining -= 1) {
        // hex_decode on a continuation byte: a
        // non-'%' byte -> "expecting %"; missing hex -> "expecting hex digit".
        if (index.* >= bytes.len or bytes[index.*] != '%') {
            return throwUriErrorMessage(ctx, global, "expecting %");
        }
        if (index.* + 2 >= bytes.len) {
            return throwUriErrorMessage(ctx, global, "expecting hex digit");
        }
        const continuation = fastHexPair(bytes[index.* + 1], bytes[index.* + 2]) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
        index.* += 3;
        // js_global_decodeURI: a non-continuation byte
        // resets the code point to 0, which fails the range check below.
        if ((continuation & 0xc0) != 0x80) {
            decoded_utf8.codepoint = 0;
            break;
        }
        decoded_utf8.codepoint = (decoded_utf8.codepoint << 6) | (continuation & 0x3f);
    }
    // js_global_decodeURI: overlong / out-of-range /
    // surrogate -> "malformed UTF-8".
    if (decoded_utf8.codepoint < decoded_utf8.min or decoded_utf8.codepoint > 0x10ffff or isSurrogate(decoded_utf8.codepoint)) {
        return throwUriErrorMessage(ctx, global, "malformed UTF-8");
    }
    return decoded_utf8.codepoint;
}

/// Same logic as `decodeBytes`, but the destination is a caller-provided
/// fixed-size buffer; `out_len` tracks how many bytes have been written.
/// Caller guarantees `dest.len >= bytes.len` (the worst case after URI
/// decoding never exceeds the input length).
fn decodeBytesInto(ctx: *core.JSContext, global: ?*core.Object, dest: []u8, bytes: []const u8, component: bool, out_len: *usize) HostError!void {
    var index: usize = 0;
    var len: usize = 0;
    while (index < bytes.len) {
        try ctx.runtime.interrupt.pollNativeWork();
        if (bytes[index] != '%') {
            dest[len] = bytes[index];
            len += 1;
            index += 1;
            continue;
        }
        // hex_decode: missing hex digits -> "expecting hex digit".
        if (index + 2 >= bytes.len) {
            return throwUriErrorMessage(ctx, global, "expecting hex digit");
        }
        const decoded = fastHexPair(bytes[index + 1], bytes[index + 2]) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
        index += 3;
        if (!component and isReserved(decoded)) {
            dest[len] = '%';
            dest[len + 1] = bytes[index - 2];
            dest[len + 2] = bytes[index - 1];
            len += 3;
        } else if (decoded < 0x80) {
            dest[len] = decoded;
            len += 1;
        } else {
            const DecodedUtf8 = struct {
                count: u3,
                min: u21,
                codepoint: u21,
            };
            var decoded_utf8: DecodedUtf8 = if (decoded >= 0xc0 and decoded <= 0xdf)
                .{ .count = 1, .min = 0x80, .codepoint = decoded & 0x1f }
            else if (decoded >= 0xe0 and decoded <= 0xef)
                .{ .count = 2, .min = 0x800, .codepoint = decoded & 0x0f }
            else if (decoded >= 0xf0 and decoded <= 0xf7)
                .{ .count = 3, .min = 0x10000, .codepoint = decoded & 0x07 }
            else
                .{ .count = 0, .min = 1, .codepoint = 0 };

            var remaining = decoded_utf8.count;
            while (remaining > 0) : (remaining -= 1) {
                // hex_decode on a continuation byte: a
                // non-'%' byte -> "expecting %"; missing hex -> "expecting hex digit".
                if (index >= bytes.len or bytes[index] != '%') {
                    return throwUriErrorMessage(ctx, global, "expecting %");
                }
                if (index + 2 >= bytes.len) {
                    return throwUriErrorMessage(ctx, global, "expecting hex digit");
                }
                const continuation = fastHexPair(bytes[index + 1], bytes[index + 2]) orelse return throwUriErrorMessage(ctx, global, "expecting hex digit");
                index += 3;
                // js_global_decodeURI: a non-continuation byte
                // resets the code point to 0, which fails the range check below.
                if ((continuation & 0xc0) != 0x80) {
                    decoded_utf8.codepoint = 0;
                    break;
                }
                decoded_utf8.codepoint = (decoded_utf8.codepoint << 6) | (continuation & 0x3f);
            }
            // js_global_decodeURI: overlong / out-of-range /
            // surrogate -> "malformed UTF-8".
            if (decoded_utf8.codepoint < decoded_utf8.min or decoded_utf8.codepoint > 0x10ffff or isSurrogate(decoded_utf8.codepoint)) {
                return throwUriErrorMessage(ctx, global, "malformed UTF-8");
            }
            const encoded_len = std.unicode.utf8Encode(decoded_utf8.codepoint, dest[len..]) catch return throwUriErrorMessage(ctx, global, "malformed UTF-8");
            len += encoded_len;
        }
    }
    out_len.* = len;
}

fn isSurrogate(codepoint: u21) bool {
    return unicode.isSurrogateCodePoint(codepoint);
}

fn appendValueCodeUnits(rt: *core.JSRuntime, out: *std.ArrayList(u16), value: core.JSValue) AppendStringError!void {
    if (value.is(.symbol)) return error.SymbolToString;
    if (value.isString()) return appendStringCodeUnits(rt, out, value);
    if (value.is(.object)) {
        const header = value.refHeader() orelse return;
        const object_value = core.Object.fromHeader(header);
        if (object_value.class_id == core.class.ids.string) {
            const data = object_value.objectData() orelse return error.TypeError;
            return appendStringCodeUnits(rt, out, data);
        }
    }

    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try appendValueString(rt, &bytes, value);
    for (bytes.items) |byte| try out.append(rt.nativeAllocator(), byte);
}

fn appendStringCodeUnits(rt: *core.JSRuntime, out: *std.ArrayList(u16), value: core.JSValue) !void {
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    var iterator = core.string.StringValueIterator.init(value);
    while (iterator.next()) |chunk| switch (chunk) {
        .latin1 => |bytes| for (bytes) |byte| try out.append(rt.nativeAllocator(), byte),
        .utf16 => |units| try out.appendSlice(rt.nativeAllocator(), units),
    };
}

fn isAnnexBEscapeUnmodified(ch: u8) bool {
    return unicode.isAsciiAlphanumericByte(ch) or ch == '@' or ch == '*' or ch == '_' or ch == '+' or ch == '-' or ch == '.' or ch == '/';
}

fn isHexCodeUnit(unit: u16) bool {
    return unicode.isAsciiHexDigitUnit(unit);
}

fn hexCodeUnitValue(unit: u16) u8 {
    return unicode.asciiHexDigitValueUnit(unit).?;
}

fn isUnescaped(ch: u8) bool {
    return unicode.isAsciiAlphanumericByte(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '!' or ch == '~' or ch == '*' or ch == '\'' or ch == '(' or ch == ')';
}

fn isReserved(ch: u8) bool {
    return isUriReservedChar(ch);
}

/// This file's policy for the shared bare-runtime ToString owner.
fn appendValueString(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), value: core.JSValue) AppendStringError!void {
    return core.value_string.appendValueString(rt, buffer, value, .{});
}
