//! QuickJS source map: js_json_obj / js_json_funcs (JS_ParseJSON,
//! js_json_stringify) in quickjs.c. Implementation and declaration table live
//! side by side, matching QuickJS's JSCFunctionListEntry pattern.

const core = @import("../core/root.zig");
const array_list_erased = @import("../core/array_list_erased.zig");
const unicode = @import("../libs/unicode.zig");
const std = @import("std");
const builtin_dispatch = @import("builtin_dispatch.zig");
const call_runtime = @import("call_runtime.zig");
const call_site_mod = @import("call_site.zig");
const CallSite = call_site_mod.CallSite;
const exception_ops = @import("exception_ops.zig");
const object_ops = @import("object_ops.zig");
const array_ops = @import("array_ops.zig");
const string_ops = @import("string_ops.zig");
const value_ops = @import("value_ops.zig");
const number_format = @import("../libs/number_format.zig");

const Bytecode = builtin_dispatch.Bytecode;
const Frame = builtin_dispatch.Frame;
const HostError = exception_ops.HostError;

const SimpleJsonError = std.mem.Allocator.Error || error{
    // A long parse or stringify polls the interrupt handler (interrupt.State.pollNativeWork).
    Interrupted,
    IncompatibleDescriptor,
    InvalidAtom,
    InvalidClassId,
    InvalidArrayLength,
    NotExtensible,
    ReadOnly,
    UnsupportedSimpleJson,
    SyntaxError,
    // Native recursion guard; JSON.parse reports it as QuickJS does.
    StackOverflow,
    StringTooLong,
};

// The id enum lives in `core.host_function.builtin_method_ids.json` so
// import-free exec sites (e.g. exec/module.zig's synthetic JSON loader) can name
// `JSON.parse`'s native id without importing this operation Module.
const StaticMethod = core.host_function.builtin_method_ids.json.StaticMethod;

/// Declaration table: one entry per `JSON.*` method.
pub const internal_entries = [_]core.host_function.InternalEntry{
    jsonEntry("isRawJSON", 1, @intFromEnum(StaticMethod.is_raw_json), &jsonIsRawJsonCall),
    jsonDirectEntry("parse", 2, @intFromEnum(StaticMethod.parse), &jsonParseRecordCall, builtin_dispatch.realmMagicMethodManaged(jsonParseCall, &jsonParseRecordCall)),
    jsonEntry("rawJSON", 1, @intFromEnum(StaticMethod.raw_json), &jsonRawJsonCall),
    jsonDirectEntry("stringify", 3, @intFromEnum(StaticMethod.stringify), builtin_dispatch.realmMagicMethod(jsonStringifyCall), builtin_dispatch.realmMagicMethodManaged(jsonStringifyCall, builtin_dispatch.realmMagicMethod(jsonStringifyCall))),
};

fn jsonEntry(
    comptime name: []const u8,
    comptime length: u8,
    comptime id: u32,
    comptime handler: anytype,
) core.host_function.InternalEntry {
    return .{
        .name = name,
        .length = length,
        .id = id,
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(handler),
    };
}

fn jsonDirectEntry(
    comptime name: []const u8,
    comptime length: u8,
    comptime id: u32,
    comptime handler: anytype,
    comptime direct: core.native_entry.ManagedFn,
) core.host_function.InternalEntry {
    var entry = jsonEntry(name, length, id, handler);
    entry.managed = direct;
    return entry;
}

fn jsonIsRawJsonCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    return core.JSValue.boolean(host_call.args.len >= 1 and isRawJSON(host_call.args[0]));
}

fn jsonRawJsonCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    std.debug.assert(realm.realm == host_call.ctx);
    const value = if (host_call.args.len >= 1) host_call.args[0] else core.JSValue.undefinedValue();
    var owned_input: ?core.JSValue = null;
    const input = if (!value.isString()) input: {
        owned_input = try string_ops.toStringForAnnexB(host_call.ctx, host_call.output, realm.global, value, builtin_dispatch.callerBytecode(host_call), builtin_dispatch.callerFrame(host_call));
        break :input owned_input.?;
    } else value;
    return rawJSON(host_call.ctx.runtime, input) catch |err| switch (err) {
        error.SyntaxError => exception_ops.throwSyntaxErrorMessage(host_call.ctx, realm.global, "invalid rawJSON string"),
        else => err,
    };
}

fn jsonParseRecordCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const ctx = host_call.ctx;
    // JSON modules reuse the parse record as an algorithmic operation and have
    // no observable C-function carrier. In that explicit synthetic arm, the
    // module loader's context/global pair is the realm authority. Ordinary JS
    // calls must still use the realm owned by their callable.
    const global = if (host_call.callable_realm) |realm| blk: {
        std.debug.assert(realm.realm == ctx);
        break :blk realm.global;
    } else blk: {
        // Only the loader's explicit algorithmic reuse may omit the callable
        // carrier. Keep an inconsistent observable-call environment from
        // silently falling back to caller authority.
        if (host_call.func_obj != null) return error.InvalidBuiltinRegistry;
        break :blk host_call.global orelse return error.InvalidBuiltinRegistry;
    };
    return jsonParseCall(ctx, host_call.output, global, host_call.args, builtin_dispatch.callerBytecode(host_call), builtin_dispatch.callerFrame(host_call));
}

pub fn parse(rt: *core.JSRuntime, global: ?*core.Object, value: core.JSValue) !core.JSValue {
    var globals = [_]core.JSValue{ if (global) |object| object.value() else core.JSValue.nullValue(), value };
    const live: []core.JSValue = &globals;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    // A flat ASCII input is already its own UTF-8 spelling. It stays rooted
    // above and string carriers never move, so the simple parser can read
    // its bytes in place instead of a native copy.
    if (core.string.asFlat(value)) |flat| {
        if (!flat.isWide() and core.string.isAsciiBytes(flat.latin1())) {
            if (try parseSimpleJsonValue(rt, object_ops.objectFromValue(globals[0]), flat.latin1())) |parsed| return parsed;
        }
    }

    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    // Consume the input before any parsing allocation; the fallback reads
    // this native snapshot exclusively.
    try appendJsonInputString(rt, &bytes, globals[1]);

    if (try parseSimpleJsonValue(rt, object_ops.objectFromValue(globals[0]), bytes.items)) |parsed| return parsed;
    return jsonParseFullFromBytes(rt, object_ops.objectFromValue(globals[0]), bytes.items);
}

test "json boundary parser reads rope sources without materialization" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var roots = core.runtime.ExactValueRoots(3){};
    try roots.activate(rt);
    defer roots.deactivate();
    const left = try roots.ref(0);
    const right = try roots.ref(1);
    const input = try roots.ref(2);
    for ([_]bool{ false, true }) |recorded| {
        try left.set(rt, (try core.string.String.createAscii(rt, "{\"a\":[1],\"b\":\"\\u")).value());
        try right.set(rt, (try core.string.String.createAscii(rt, "0041\"}")).value());
        const rope = try core.string.String.createRope(rt, try left.get(rt), try right.get(rt));
        try input.set(rt, rope.value());
        const result = if (recorded) blk: {
            var parsed = try parseWithRecord(rt, null, try input.get(rt));
            defer parsed.deinit(rt);
            break :blk parsed.value;
        } else try parse(rt, null, try input.get(rt));
        const object = object_ops.objectFromValue(result).?;
        const b = try object.getProperty(try rt.internAtom("b"));
        try std.testing.expect(core.string.asFlat(b).?.eqlBytes("A"));
        try std.testing.expect(!rope.isLinearized());
    }
}

const JsonParseWithRecord = struct {
    value: core.JSValue,
    record: JsonParseRecord,
    /// The parsed code units, which primitive records' source spans index.
    units: []u16,

    fn deinit(self: *JsonParseWithRecord, rt: *core.JSRuntime) void {
        self.record.deinit(rt);
        rt.nativeAllocator().free(self.units);
        self.units = &.{};
        self.value = core.JSValue.undefinedValue();
    }

    fn primitiveSource(self: *const JsonParseWithRecord, record: *const JsonParseRecord) []const u16 {
        const p = record.primitive;
        return self.units[p.source_start..][0..p.source_len];
    }
};

test "json boundary parser preserves WTF16 source and propagates snapshot OOM" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const units = [_]u16{ '"', 0xe9, 0x100, 0xd83d, 0xde00, 0xd800, '"' };
    var roots = core.runtime.ExactValueRoots(1){};
    try roots.activate(rt);
    defer roots.deactivate();
    const input = try roots.ref(0);
    try input.set(rt, (try core.string.String.createUtf16(rt, &units)).value());
    for ([_]bool{ false, true }) |recorded| {
        var record: ?JsonParseWithRecord = null;
        defer if (record) |*parsed| parsed.deinit(rt);
        const result = if (recorded) blk: {
            record = try parseWithRecord(rt, null, try input.get(rt));
            break :blk record.?.value;
        } else try parse(rt, null, try input.get(rt));
        try std.testing.expectEqual(@as(usize, 5), core.string.stringValueLenUnchecked(result));
        for (units[1..6], 0..) |unit, index| try std.testing.expectEqual(unit, core.string.stringValueCodeUnitAtUnchecked(result, index));
        if (record) |*parsed| try std.testing.expectEqualSlices(u16, &units, parsed.primitiveSource(&parsed.record));
    }
    const before = rt.active_value_roots;
    rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, parse(rt, null, try input.get(rt)));
    try std.testing.expectError(error.OutOfMemory, parseWithRecord(rt, null, try input.get(rt)));
    try std.testing.expect(rt.active_value_roots == before);
}

test "json boundary parser roots recursive construction during allocation GC" {
    const Probe = struct {
        rt: *core.JSRuntime,
        calls: usize = 0,
        failure: ?anyerror = null,
        fn collect(raw: ?*anyopaque, _: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.rt.collectForTest() catch |err| {
                self.failure = err;
                return;
            };
            self.calls += 1;
        }
    };
    const sources = [_][]const u8{
        "{\"a\":[{\"b\":\"x\"},2],\"a\":[3,{\"c\":\"y\"}]}",
        "{\"a\":[{\"b\":\"\\u0078\"},2],\"a\":[3,{\"c\":\"y\"}]}",
    };
    for ([_]bool{ false, true }) |nursery| {
        for (sources) |source| {
            for ([_]bool{ false, true }) |recorded| {
                const rt = try core.JSRuntime.create(std.testing.allocator, .{});
                defer rt.destroy();
                rt.gc.nursery.enabled = nursery;
                rt.gc.scheduler.host_quiescent = true;
                const input = (try core.string.String.createAscii(rt, source)).value();
                var probe = Probe{ .rt = rt };
                _ = rt.gc.heap_budget.installProbe(.{ .run = Probe.collect, .context = &probe });
                defer rt.gc.heap_budget.restoreProbe(null);
                var record: ?JsonParseWithRecord = null;
                defer if (record) |*parsed| parsed.deinit(rt);
                const result = if (recorded) blk: {
                    record = try parseWithRecord(rt, null, input);
                    break :blk record.?.value;
                } else try parse(rt, null, input);
                rt.gc.heap_budget.restoreProbe(null);
                if (probe.failure) |err| return err;
                try std.testing.expect(probe.calls >= 3);
                const object = object_ops.objectFromValue(result).?;
                const array = object_ops.objectFromValue(try object.getProperty(try rt.internAtom("a"))).?;
                try std.testing.expectEqual(@as(i32, 3), (try array.getProperty(core.Atom.taggedInt(0))).as(.int).?);
                const nested = object_ops.objectFromValue(try array.getProperty(core.Atom.taggedInt(1))).?;
                const text = try nested.getProperty(try rt.internAtom("c"));
                try std.testing.expect(core.string.asFlat(text).?.eqlBytes("y"));
                if (record) |parsed| {
                    try std.testing.expectEqual(@as(usize, 2), parsed.record.object.entries.len);
                    const first = parsed.record.object.entries[0].record.array.elements[0].object.value;
                    const old_text = try object_ops.objectFromValue(first).?.getProperty(try rt.internAtom("b"));
                    try std.testing.expect(core.string.asFlat(old_text).?.eqlBytes("x"));
                }
                try std.testing.expect(rt.active_value_roots == null);
            }
        }
    }
}

/// Parse `value` and build the parallel parse-record tree in lockstep, mirroring
/// qjs js_json_parse's reviver branch which calls JS_ParseJSON3 with a live
/// `pr`. Unlike `parse`, this never takes the record-less
/// simple fast path: the reviver needs the full record for `context.source`.
/// The caller owns the native record tree; deinit releases that storage only.
/// Root the returned value and record edges before the next potential GC.
fn parseWithRecord(rt: *core.JSRuntime, global: ?*core.Object, value: core.JSValue) !JsonParseWithRecord {
    const units = if (value.isString()) try jsonStringUnits(rt, value) else blk: {
        var bytes = std.ArrayList(u8).empty;
        defer bytes.deinit(rt.nativeAllocator());
        try appendJsonInputString(rt, &bytes, value);
        break :blk try jsonUnitsFromBytes(rt, bytes.items);
    };
    errdefer rt.nativeAllocator().free(units);
    var parsed = try jsonParseFullWithRecord(rt, global, units);
    parsed.units = units;
    return parsed;
}

fn jsonParseFullWithRecord(rt: *core.JSRuntime, global: ?*core.Object, units: []const u16) !JsonParseWithRecord {
    var parser = JsonUnitParser{ .rt = rt, .global = if (global) |object| object.value() else core.JSValue.nullValue(), .units = units };
    const live: []core.JSValue = @as(*[1]core.JSValue, &parser.global);
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    var pending_roots = JsonPendingRecordRoots{ .runtime = rt, .head = &parser.pending_records };
    try pending_roots.activate();
    defer pending_roots.deactivate();
    var record: JsonParseRecord = undefined;
    const value = try parser.parseValueRecord(&record);
    errdefer {
        record.deinit(rt);
    }
    parser.skipWhitespace();
    if (parser.index != parser.units.len) return error.SyntaxError;
    return .{ .value = value, .record = record, .units = &.{} };
}

/// Decode the owned WTF-8 snapshot without allocating a GC string. Code units
/// remain valid across all recursive parsing allocations, including fallback.
fn jsonParseFullFromBytes(rt: *core.JSRuntime, global: ?*core.Object, bytes: []const u8) !core.JSValue {
    const units = try jsonUnitsFromBytes(rt, bytes);
    defer rt.nativeAllocator().free(units);
    return jsonParseFull(rt, global, units);
}

/// A string input's code units, copied straight from its chunks (the WTF-8
/// round trip through `appendJsonInputString` is for non-string inputs).
fn jsonStringUnits(rt: *core.JSRuntime, value: core.JSValue) ![]u16 {
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    const units = try rt.nativeAllocator().alloc(u16, core.string.stringValueLen(value));
    errdefer rt.nativeAllocator().free(units);
    var iterator = core.string.StringValueIterator.init(value);
    var offset: usize = 0;
    while (iterator.next()) |chunk| {
        switch (chunk) {
            .latin1 => |bytes| for (bytes, units[offset..][0..bytes.len]) |byte, *unit| {
                unit.* = byte;
            },
            .utf16 => |chunk_units| @memcpy(units[offset..][0..chunk_units.len], chunk_units),
        }
        offset += chunk.len();
    }
    std.debug.assert(offset == units.len);
    return units;
}

fn jsonUnitsFromBytes(rt: *core.JSRuntime, bytes: []const u8) ![]u16 {
    const view = std.unicode.Wtf8View.init(bytes) catch return error.SyntaxError;
    var iterator = view.iterator();
    var units = std.ArrayList(u16).empty;
    errdefer units.deinit(rt.nativeAllocator());
    while (iterator.nextCodepoint()) |cp| {
        if (cp <= 0xffff) {
            try units.append(rt.nativeAllocator(), @intCast(cp));
        } else {
            const offset = cp - 0x10000;
            try units.appendSlice(rt.nativeAllocator(), &.{ @as(u16, @intCast(0xd800 + (offset >> 10))), @as(u16, @intCast(0xdc00 + (offset & 0x3ff))) });
        }
    }
    return units.toOwnedSlice(rt.nativeAllocator());
}

/// Faithful port of the qjs JSON parser (js_json_parse -> json_next_token /
/// json_parse_value, quickjs.c): recursive descent over the source
/// string's CODE UNITS (WTF-16; lone surrogates in string literals are legal
/// JSON and round-trip, unlike the retired std.json backend), JSON whitespace
/// only, strict number grammar, last-duplicate-key-wins, own "__proto__"
/// property (no prototype mutation). Depth is bounded by the native stack
/// guard (json_next_token js_check_stack_overflow, quickjs.c).
fn jsonParseFull(rt: *core.JSRuntime, global: ?*core.Object, units: []const u16) !core.JSValue {
    var parser = JsonUnitParser{ .rt = rt, .global = if (global) |object| object.value() else core.JSValue.nullValue(), .units = units };
    const live: []core.JSValue = @as(*[1]core.JSValue, &parser.global);
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const value = try parser.parseValue();
    parser.skipWhitespace();
    if (parser.index != parser.units.len) return error.SyntaxError;
    return value;
}

const JsonParseError = std.mem.Allocator.Error || error{
    // A long parse or stringify polls the interrupt handler (interrupt.State.pollNativeWork).
    Interrupted,
    SyntaxError,
    StackOverflow,
    TypeError,
    IncompatibleDescriptor,
    InvalidAtom,
    InvalidClassId,
    InvalidArrayLength,
    NotExtensible,
    ReadOnly,
    StringTooLong,
};

/// Parallel parse-record tree, mirroring qjs's `JSONParseRecord`.
/// Built during parse *only* when a reviver is present, so
/// `internalize_json_property` can attach `context.source` for primitives and
/// perform the `js_same_value(pr->value, val)` guard. Each
/// node caches the value produced at parse time (`value`, dup'd so it survives
/// reviver mutations that would otherwise free the original) and, for
/// primitives, the raw source-text span. Object entries are stored in document
/// order and `findObjectEntry` returns the LAST entry for a key, the one whose
/// value the property holds (CreateJSONParseRecord: `{"a":"lost","a":"kept"}`
/// keeps the source of "kept"; QuickJS takes the first and loses it).
const JsonParseRecord = union(enum) {
    /// Non-object leaf (string / number / boolean / null). `source` holds the
    /// WTF-8 bytes of the original source span (qjs stores source_pos/source_len
    /// into text_str; quickjs.c).
    /// Non-object leaf (string / number / boolean / null). The source span
    /// indexes the parse's code units, which the parse result keeps alive for
    /// the whole reviver walk (qjs stores source_pos/source_len into text_str).
    primitive: struct { value: core.JSValue, source_start: usize, source_len: usize },
    array: struct { value: core.JSValue, elements: []JsonParseRecord },
    object: struct { value: core.JSValue, entries: []JsonParseRecordEntry },

    fn recordValue(self: *const JsonParseRecord) core.JSValue {
        return switch (self.*) {
            .primitive => |p| p.value,
            .array => |a| a.value,
            .object => |o| o.value,
        };
    }

    /// Locate the child record for `atom` under an object record: the last
    /// definition wins, like the parsed property value.
    fn findObjectEntry(self: *const JsonParseRecord, atom: core.Atom) ?*const JsonParseRecord {
        switch (self.*) {
            .object => |o| {
                var index = o.entries.len;
                while (index > 0) {
                    index -= 1;
                    if (o.entries[index].atom == atom) return &o.entries[index].record;
                }
                return null;
            },
            else => return null,
        }
    }

    /// Atom -> child record for an object record with many entries; small
    /// ones are scanned by `findObjectEntry`.
    const EntryIndex = struct {
        map: std.AutoHashMapUnmanaged(core.Atom, *const JsonParseRecord) = .empty,

        const min_entries = 16;

        fn init(allocator: std.mem.Allocator, record: ?*const JsonParseRecord) !EntryIndex {
            var index: EntryIndex = .{};
            const parent = record orelse return index;
            const entries = switch (parent.*) {
                .object => |o| o.entries,
                else => return index,
            };
            if (entries.len < min_entries) return index;
            errdefer index.map.deinit(allocator);
            try index.map.ensureTotalCapacity(allocator, @intCast(entries.len));
            // Forward, so the last definition of a key wins.
            for (entries) |*entry| index.map.putAssumeCapacity(entry.atom, &entry.record);
            return index;
        }

        fn deinit(self: *EntryIndex, allocator: std.mem.Allocator) void {
            self.map.deinit(allocator);
        }

        fn find(self: *const EntryIndex, record: ?*const JsonParseRecord, atom: core.Atom) ?*const JsonParseRecord {
            if (self.map.count() != 0) return self.map.get(atom);
            const parent = record orelse return null;
            return parent.findObjectEntry(atom);
        }
    };

    fn arrayElement(self: *const JsonParseRecord, index: usize) ?*const JsonParseRecord {
        switch (self.*) {
            .array => |a| {
                if (index < a.elements.len) return &a.elements[index];
                return null;
            },
            else => return null,
        }
    }

    /// Recursively free the record tree's native memory: the primitive source
    /// bytes and the element/entry arrays. Mirrors json_free_parse_record.
    /// The cached `value` and the entry atoms are NOT freed
    /// here — under tracing GC they are reported as roots by `JsonRecordRoots`
    /// / `JsonPendingRecordRoots` and reclaimed by the collector.
    fn deinit(self: *JsonParseRecord, rt: *core.JSRuntime) void {
        switch (self.*) {
            .primitive => {},
            .array => |*a| {
                for (a.elements) |*element| element.deinit(rt);
                rt.nativeAllocator().free(a.elements);
            },
            .object => |*o| {
                for (o.entries) |*entry| {
                    entry.record.deinit(rt);
                }
                rt.nativeAllocator().free(o.entries);
            },
        }
    }
};

const JsonParseRecordEntry = struct {
    atom: core.Atom,
    record: JsonParseRecord,
};

/// TGC S3 §2.2 root G: the parse-record tree is a native (non-GC) tree that
/// holds both atom ids and JSValues. Once the reviver deletes a property the
/// record is the ONLY holder of that key's atom, and the walk between two
/// reviver calls allocates freely, so the tree needs a root provider of its
/// own -- the `PendingDescriptorRoots` pattern in call_runtime.zig.
///
/// The value half was previously covered by a flat `collectValues` snapshot;
/// reporting the slots in place instead keeps them mutable (a moving
/// collector could rewrite them) and drops the parallel array.
const JsonRecordRoots = struct {
    runtime: *core.JSRuntime,
    /// Null until `parseWithRecord` has handed the tree over. The provider is
    /// armed BEFORE the parse so the hand-off itself -- `registerRootProvider`
    /// grows an array, and a growth is an allocation, and an allocation is a
    /// collection point -- happens with the tree already covered.
    record: ?*JsonParseRecord = null,
    registered: bool = false,
    /// `young_set_retirements` when `record` was handed over. The tree is
    /// immutable from then on, so once a retirement has followed, every
    /// value and atom it names is old and a minor can skip the whole walk --
    /// which otherwise costs the size of the document on every minor of the
    /// reviver walk.
    frozen_at: u64 = 0,

    fn traceRecord(record: *JsonParseRecord, visitor: *core.runtime.RootVisitor) core.runtime.RootTraceError!void {
        switch (record.*) {
            .primitive => |*p| try visitor.value(&p.value),
            .array => |*a| {
                try visitor.value(&a.value);
                for (a.elements) |*element| try traceRecord(element, visitor);
            },
            .object => |*o| {
                try visitor.value(&o.value);
                for (o.entries) |*entry| {
                    try visitor.atomRoot(entry.atom);
                    try traceRecord(&entry.record, visitor);
                }
            },
        }
    }

    fn traceRoots(context: *anyopaque, visitor: *core.runtime.RootVisitor) core.runtime.RootTraceError!void {
        const self: *JsonRecordRoots = @ptrCast(@alignCast(context));
        const record = self.record orelse return;
        if (visitor.minor_old_skip and self.runtime.gc.young_set_retirements != self.frozen_at) return;
        try traceRecord(record, visitor);
    }

    fn provider(self: *JsonRecordRoots) core.runtime.RootProvider {
        return .{ .context = @ptrCast(self), .trace = traceRoots };
    }

    fn activate(self: *JsonRecordRoots) !void {
        try self.runtime.registerRootProvider(self.provider());
        self.registered = true;
    }

    fn deactivate(self: *JsonRecordRoots) void {
        if (!self.registered) return;
        self.runtime.unregisterRootProvider(self.provider());
        self.registered = false;
    }
};

/// One in-flight object/array parse. `JsonRecordRoots` cannot help here: the
/// record tree does not exist until the whole parse returns, while the halves
/// already built live in native `ArrayList`s the collector cannot see.
///
/// For every key but a duplicate that does not matter -- a recorded child
/// value is also the parent object's property value, and the parent is rooted
/// by `parseObject`'s own value frame. A duplicate key breaks exactly that
/// invariant: parsing `{"x":{},"x":1}` overwrites the property, after which
/// the FIRST occurrence's value is reachable only from `entries`.
/// `findObjectEntry` returns the LAST entry, so the reviver walk never reads
/// it, but the record must not hold a dangling value: the rest of the parse
/// allocates freely (source spans, key atoms, list growth), so an unrooted
/// value can be collected while its record is still live.
///
/// `pending` covers the one moment a completed child record is in neither
/// place: after the recursive call filled the caller's `child_slot_storage`
/// and before the appending `ArrayList` grew to hold it.
const JsonPendingRecordFrame = struct {
    previous: ?*JsonPendingRecordFrame,
    entries: ?*std.ArrayList(JsonParseRecordEntry) = null,
    elements: ?*std.ArrayList(JsonParseRecord) = null,
    pending: ?*JsonParseRecord = null,
};

/// One provider for the whole recursion: the parser owns the chain head and
/// each `parseObject`/`parseArray` pushes and pops its frame. Registering per
/// frame instead would make `registerRootProvider`'s duplicate scan quadratic
/// in the nesting depth.
const JsonPendingRecordRoots = struct {
    runtime: *core.JSRuntime,
    head: *?*JsonPendingRecordFrame,
    registered: bool = false,

    fn traceRoots(context: *anyopaque, visitor: *core.runtime.RootVisitor) core.runtime.RootTraceError!void {
        const self: *JsonPendingRecordRoots = @ptrCast(@alignCast(context));
        var cursor = self.head.*;
        while (cursor) |frame| : (cursor = frame.previous) {
            if (frame.entries) |list| {
                for (list.items) |*entry| {
                    try visitor.atomRoot(entry.atom);
                    try JsonRecordRoots.traceRecord(&entry.record, visitor);
                }
            }
            if (frame.elements) |list| {
                for (list.items) |*element| try JsonRecordRoots.traceRecord(element, visitor);
            }
            if (frame.pending) |slot| try JsonRecordRoots.traceRecord(slot, visitor);
        }
    }

    fn provider(self: *JsonPendingRecordRoots) core.runtime.RootProvider {
        return .{ .context = @ptrCast(self), .trace = traceRoots };
    }

    fn activate(self: *JsonPendingRecordRoots) !void {
        try self.runtime.registerRootProvider(self.provider());
        self.registered = true;
    }

    fn deactivate(self: *JsonPendingRecordRoots) void {
        if (!self.registered) return;
        self.runtime.unregisterRootProvider(self.provider());
        self.registered = false;
    }
};

const JsonUnitParser = struct {
    rt: *core.JSRuntime,
    global: core.JSValue,
    units: []const u16,
    index: usize = 0,
    /// Innermost in-flight object/array record frame (`JsonPendingRecordRoots`).
    pending_records: ?*JsonPendingRecordFrame = null,

    const Self = @This();

    fn peek(self: *const Self) ?u16 {
        if (self.index >= self.units.len) return null;
        return self.units[self.index];
    }

    fn skipWhitespace(self: *Self) void {
        while (self.index < self.units.len) : (self.index += 1) {
            switch (self.units[self.index]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    fn expectLiteral(self: *Self, comptime text: []const u8) !void {
        if (self.index + text.len > self.units.len) return error.SyntaxError;
        inline for (text, 0..) |byte, offset| {
            if (self.units[self.index + offset] != byte) return error.SyntaxError;
        }
        self.index += text.len;
    }

    fn parseValue(self: *Self) JsonParseError!core.JSValue {
        return self.parseValueRecord(null);
    }

    /// Faithful port of qjs json_parse_value(s, pr). When
    /// `record` is non-null, the parse also fills the parallel parse-record
    /// (value + primitive source span) so the reviver walk can attach
    /// `context.source` and run the same-value guard.
    fn parseValueRecord(self: *Self, record: ?*JsonParseRecord) JsonParseError!core.JSValue {
        if (self.rt.stack.checkNativeOverflow(0)) return error.StackOverflow;
        self.skipWhitespace();
        const start = self.index;
        const unit = self.peek() orelse return error.SyntaxError;
        const value = switch (unit) {
            '{' => return self.parseObject(record),
            '[' => return self.parseArray(record),
            '"' => try self.parseString(),
            't' => blk: {
                try self.expectLiteral("true");
                break :blk core.JSValue.boolean(true);
            },
            'f' => blk: {
                try self.expectLiteral("false");
                break :blk core.JSValue.boolean(false);
            },
            'n' => blk: {
                try self.expectLiteral("null");
                break :blk core.JSValue.nullValue();
            },
            '-', '0'...'9' => try self.parseNumber(),
            else => return error.SyntaxError,
        };
        // Primitive leaf: record the value plus its raw source span
        // (json_parse_record_init_primitive, quickjs.c). The span is
        // the code units [start, index); for strings this includes the
        // enclosing quotes, matching qjs's s->token.ptr..s->buf_ptr.
        if (record) |slot| {
            slot.* = .{ .primitive = .{ .value = value, .source_start = start, .source_len = self.index - start } };
        }
        return value;
    }

    fn parseObject(self: *Self, record: ?*JsonParseRecord) JsonParseError!core.JSValue {
        self.index += 1; // '{'
        var object_value = (try core.Object.create(self.rt, core.class.ids.object, objectPrototypeFromGlobal(self.rt, object_ops.objectFromValue(self.global)))).value();
        const live: []core.JSValue = @as(*[1]core.JSValue, &object_value);
        const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
        var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
        root_frame.activate(self.rt);
        defer root_frame.deactivate(self.rt);
        errdefer {
            object_value = core.JSValue.undefinedValue();
        }
        // json_parse_record_init_obj: the object record
        // caches the object value plus one entry per key OCCURRENCE (dup keys
        // add separate entries, document order).
        var entries = std.ArrayList(JsonParseRecordEntry).empty;
        errdefer if (record != null) {
            for (entries.items) |*entry| {
                entry.record.deinit(self.rt);
            }
            entries.deinit(self.rt.nativeAllocator());
        };
        // TGC S3-d: the entries built so far are native memory. Declared
        // after the errdefer above so the pop runs BEFORE the free.
        var pending_frame = JsonPendingRecordFrame{ .previous = self.pending_records, .entries = &entries };
        if (record != null) self.pending_records = &pending_frame;
        defer if (record != null) {
            self.pending_records = pending_frame.previous;
        };
        self.skipWhitespace();
        if (self.peek() == '}') {
            self.index += 1;
            if (record) |slot| slot.* = .{ .object = .{ .value = object_value, .entries = try array_list_erased.toOwnedSlice(&entries, self.rt.nativeAllocator()) } };
            return object_value;
        }
        while (true) {
            try self.rt.interrupt.pollNativeWork();
            self.skipWhitespace();
            if (self.peek() != '"') return error.SyntaxError;
            const key_atom = try self.parseKeyAtom();
            // TGC S3 §4 class B: the key is a bare id held across the
            // recursive value parse, which allocates freely.
            var key_atom_roots = core.runtime.rootAtoms(.{&key_atom});
            key_atom_roots.activate(self.rt);
            defer key_atom_roots.deactivate(self.rt);
            self.skipWhitespace();
            if (self.peek() != ':') return error.SyntaxError;
            self.index += 1;
            var child_slot_storage: JsonParseRecord = undefined;
            const child_slot: ?*JsonParseRecord = if (record != null) &child_slot_storage else null;
            var child = try self.parseValueRecord(child_slot);
            const child_live: []core.JSValue = @as(*[1]core.JSValue, &child);
            const child_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &child_live }};
            var child_roots = core.runtime.ValueRootFrame{ .slices = &child_slices };
            child_roots.activate(self.rt);
            defer child_roots.deactivate(self.rt);
            // Append the record entry BEFORE defineOwnProperty so any later
            // failure is covered by the `entries` errdefer (no orphaned
            // child_slot_storage). A dup key adds a separate entry
            // (json_parse_record_add, quickjs.c).
            if (child_slot) |slot| {
                pending_frame.pending = slot;
                array_list_erased.append(&entries, self.rt.nativeAllocator(), .{ .atom = key_atom, .record = slot.* }) catch |err| {
                    pending_frame.pending = null;
                    slot.deinit(self.rt);
                    return err;
                };
                pending_frame.pending = null;
            }
            // Re-derived from the ROOTED value rather than from a pointer
            // taken before the recursive parse: that parse allocates, and a
            // moving young generation updates the slot, not a bare local.
            try core.Object.fromHeader(object_value.refHeaderAssumeObject())
                .defineJsonParseDataProperty(self.rt, key_atom, child);
            self.skipWhitespace();
            const next = self.peek() orelse return error.SyntaxError;
            if (next == '}') {
                self.index += 1;
                if (record) |slot| slot.* = .{ .object = .{ .value = object_value, .entries = try array_list_erased.toOwnedSlice(&entries, self.rt.nativeAllocator()) } };
                return object_value;
            }
            if (next != ',') return error.SyntaxError;
            self.index += 1;
        }
    }

    fn parseArray(self: *Self, record: ?*JsonParseRecord) JsonParseError!core.JSValue {
        self.index += 1; // '['
        const object = try core.Object.createArray(self.rt, arrayPrototypeFromGlobal(self.rt, object_ops.objectFromValue(self.global)));
        var object_value = object.value();
        const live: []core.JSValue = @as(*[1]core.JSValue, &object_value);
        const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
        var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
        root_frame.activate(self.rt);
        defer root_frame.deactivate(self.rt);
        // json_parse_record_init_array: one element record
        // per array slot, in order.
        var elements = std.ArrayList(JsonParseRecord).empty;
        errdefer if (record != null) {
            for (elements.items) |*element| element.deinit(self.rt);
            elements.deinit(self.rt.nativeAllocator());
        };
        // Array elements are never overwritten, so their values stay
        // reachable through the array itself; the frame is here for the
        // duplicate-key orphan a nested OBJECT element can carry.
        var pending_frame = JsonPendingRecordFrame{ .previous = self.pending_records, .elements = &elements };
        if (record != null) self.pending_records = &pending_frame;
        defer if (record != null) {
            self.pending_records = pending_frame.previous;
        };
        self.skipWhitespace();
        if (self.peek() == ']') {
            self.index += 1;
            if (record) |slot| slot.* = .{ .array = .{ .value = object_value, .elements = try array_list_erased.toOwnedSlice(&elements, self.rt.nativeAllocator()) } };
            return object_value;
        }
        var index: u32 = 0;
        while (true) {
            try self.rt.interrupt.pollNativeWork();
            var child_slot_storage: JsonParseRecord = undefined;
            const child_slot: ?*JsonParseRecord = if (record != null) &child_slot_storage else null;
            var child = try self.parseValueRecord(child_slot);
            const child_live: []core.JSValue = @as(*[1]core.JSValue, &child);
            const child_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &child_live }};
            var child_roots = core.runtime.ValueRootFrame{ .slices = &child_slices };
            child_roots.activate(self.rt);
            defer child_roots.deactivate(self.rt);
            // Append the element record BEFORE storing into the array so any
            // later failure is covered by the `elements` errdefer.
            if (child_slot) |slot| {
                pending_frame.pending = slot;
                array_list_erased.append(&elements, self.rt.nativeAllocator(), slot.*) catch |err| {
                    pending_frame.pending = null;
                    slot.deinit(self.rt);
                    return err;
                };
                pending_frame.pending = null;
            }
            const current = core.Object.fromHeader(object_value.refHeaderAssumeObject());
            if (!try current.appendDenseArrayLiteralIndex(self.rt, index, child)) {
                // The parser owns this fresh array, so this fallback cannot
                // encounter an AUTOINIT property whose builder widens the
                // generic define error set.
                current.defineOwnProperty(self.rt, core.Atom.taggedInt(index), core.Descriptor.data(child, .all)) catch |err| return @errorCast(err);
            }
            index += 1;
            self.skipWhitespace();
            const next = self.peek() orelse return error.SyntaxError;
            if (next == ']') {
                self.index += 1;
                if (record) |slot| slot.* = .{ .array = .{ .value = object_value, .elements = try array_list_erased.toOwnedSlice(&elements, self.rt.nativeAllocator()) } };
                return object_value;
            }
            if (next != ',') return error.SyntaxError;
            self.index += 1;
        }
    }

    fn parseKeyAtom(self: *Self) !core.Atom {
        var key_units = std.ArrayList(u16).empty;
        defer key_units.deinit(self.rt.nativeAllocator());
        try self.parseStringUnits(&key_units);
        var key_bytes = std.ArrayList(u8).empty;
        defer key_bytes.deinit(self.rt.nativeAllocator());
        try unicode.appendUtf16UnitsAsUtf8(self.rt.nativeAllocator(), &key_bytes, key_units.items);
        return self.rt.internAtom(key_bytes.items);
    }

    fn parseString(self: *Self) !core.JSValue {
        var out = std.ArrayList(u16).empty;
        defer out.deinit(self.rt.nativeAllocator());
        try self.parseStringUnits(&out);
        return (try core.string.String.createUtf16(self.rt, out.items)).value();
    }

    /// qjs js_parse_string JSON mode: raw code units pass through (including
    /// lone surrogates), \uXXXX escapes decode to bare units.
    fn parseStringUnits(self: *Self, out: *std.ArrayList(u16)) !void {
        self.index += 1; // opening quote
        while (true) {
            if (self.index >= self.units.len) return error.SyntaxError;
            const unit = self.units[self.index];
            self.index += 1;
            if (unit == '"') return;
            if (unit == '\\') {
                if (self.index >= self.units.len) return error.SyntaxError;
                const escape = self.units[self.index];
                self.index += 1;
                switch (escape) {
                    '"' => try out.append(self.rt.nativeAllocator(), '"'),
                    '\\' => try out.append(self.rt.nativeAllocator(), '\\'),
                    '/' => try out.append(self.rt.nativeAllocator(), '/'),
                    'b' => try out.append(self.rt.nativeAllocator(), 0x08),
                    'f' => try out.append(self.rt.nativeAllocator(), 0x0c),
                    'n' => try out.append(self.rt.nativeAllocator(), 0x0a),
                    'r' => try out.append(self.rt.nativeAllocator(), 0x0d),
                    't' => try out.append(self.rt.nativeAllocator(), 0x09),
                    'u' => {
                        if (self.index + 4 > self.units.len) return error.SyntaxError;
                        var code: u16 = 0;
                        inline for (0..4) |_| {
                            const digit = unicode.asciiHexDigitValueUnit(self.units[self.index]) orelse return error.SyntaxError;
                            code = (code << 4) | digit;
                            self.index += 1;
                        }
                        try out.append(self.rt.nativeAllocator(), code);
                    },
                    else => return error.SyntaxError,
                }
                continue;
            }
            if (unit < 0x20) return error.SyntaxError;
            // A `u8` source unit widens implicitly into the `u16` output.
            try out.append(self.rt.nativeAllocator(), unit);
        }
    }

    fn parseNumber(self: *Self) !core.JSValue {
        const start = self.index;
        var ascii = std.ArrayList(u8).empty;
        defer ascii.deinit(self.rt.nativeAllocator());
        var had_fraction = false;
        if (self.peek() == '-') self.index += 1;
        // integer part: 0 | [1-9][0-9]*
        const first = self.peek() orelse return error.SyntaxError;
        if (first == '0') {
            self.index += 1;
        } else if (first >= '1' and first <= '9') {
            while (self.peek()) |unit| {
                if (unit < '0' or unit > '9') break;
                self.index += 1;
            }
        } else return error.SyntaxError;
        if (self.peek() == '.') {
            had_fraction = true;
            self.index += 1;
            var digits: usize = 0;
            while (self.peek()) |unit| {
                if (unit < '0' or unit > '9') break;
                self.index += 1;
                digits += 1;
            }
            if (digits == 0) return error.SyntaxError;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            had_fraction = true;
            self.index += 1;
            if (self.peek() == '+' or self.peek() == '-') self.index += 1;
            var digits: usize = 0;
            while (self.peek()) |unit| {
                if (unit < '0' or unit > '9') break;
                self.index += 1;
                digits += 1;
            }
            if (digits == 0) return error.SyntaxError;
        }
        try ascii.ensureTotalCapacity(self.rt.nativeAllocator(), self.index - start);
        for (self.units[start..self.index]) |unit| ascii.appendAssumeCapacity(@intCast(unit));
        const text = ascii.items;
        if (!had_fraction) {
            if (core.value_format.parseAsciiInt(i64, text, 10)) |int_value| {
                // `-0` parses to the integer 0; keep its sign.
                if (int_value == 0 and text[0] == '-') return core.JSValue.float64(-0.0);
                if (int_value >= std.math.minInt(i32) and int_value <= std.math.maxInt(i32)) {
                    return core.JSValue.int32(@intCast(int_value));
                }
                return core.JSValue.float64(@floatFromInt(int_value));
            } else |_| {}
        }
        const float_value = number_format.parseNumberExact(text, 10, .{}) orelse return error.SyntaxError;
        return core.JSValue.float64(float_value);
    }
};

pub fn rawJSON(rt: *core.JSRuntime, value: core.JSValue) !core.JSValue {
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    // Snapshot the input without GC. Validation and construction consume
    // only native bytes, so the original value need not survive their GC.
    appendJsonInputString(rt, &bytes, value) catch |err| switch (err) {
        error.TypeError => {
            if (value.is(.object)) return error.SyntaxError;
            return error.TypeError;
        },
        else => return err,
    };
    if (bytes.items.len == 0 or isRawJsonEdgeWhitespace(bytes.items[0]) or isRawJsonEdgeWhitespace(bytes.items[bytes.items.len - 1])) return error.SyntaxError;

    {
        const validated = try jsonParseFullFromBytes(rt, null, bytes.items);
        if (validated.is(.object)) return error.SyntaxError;
    }

    var values = [_]core.JSValue{ core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    values[0] = (try core.Object.create(rt, core.class.ids.raw_json, null)).value();
    values[1] = try createJsonStringValue(rt, bytes.items);
    try core.Object.fromHeader(values[0].cycleMarkHeader().?).defineOwnProperty(rt, core.atom.ids.rawJSON, core.Descriptor.data(values[1], .{ .enumerable = true }));
    try core.Object.fromHeader(values[0].cycleMarkHeader().?).seal(rt);
    return values[0];
}

fn isRawJsonEdgeWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

pub fn isRawJSON(value: core.JSValue) bool {
    const header = value.refHeader() orelse return false;
    if (!value.is(.object)) return false;
    const object = core.Object.fromHeader(header);
    return object.class_id == core.class.ids.raw_json;
}

fn createSimpleJsonAsciiStringValue(rt: *core.JSRuntime, bytes: []const u8) !core.JSValue {
    return (try core.string.String.createAscii(rt, bytes)).value();
}

/// Record-less JSON.parse over the WTF-8 input snapshot. It accepts the whole
/// JSON grammar; `error.UnsupportedSimpleJson` means "not well-formed as far as
/// this parser can tell" and hands the document to `JsonUnitParser`, which
/// owns every SyntaxError decision. A valid document is therefore parsed
/// exactly once, with no code-unit copy of the source.
const SimpleJsonParser = struct {
    rt: *core.JSRuntime,
    global: core.JSValue,
    bytes: []const u8,
    index: usize = 0,
    /// Decoded code units of the one string literal being read, when it holds
    /// an escape or a non-ASCII byte. Never live across a nested parse.
    string_units: std.ArrayList(u16) = .empty,
    /// UTF-8 spelling of such a literal used as a property key.
    key_bytes: std.ArrayList(u8) = .empty,
    /// The atoms of recent ASCII keys, direct-mapped by a cheap hash of the
    /// spelling: the records of an array repeat their keys, and comparing a
    /// key against a remembered atom's name is far cheaper than interning it
    /// again. Entries are not held; `stringAtomSpells` checks each use.
    recent_keys: [64]core.Atom = @splat(core.atom.null_atom),

    fn deinit(self: *SimpleJsonParser) void {
        self.string_units.deinit(self.rt.nativeAllocator());
        self.key_bytes.deinit(self.rt.nativeAllocator());
    }

    fn parse(self: *SimpleJsonParser) !?core.JSValue {
        const value = self.parseValue() catch |err| switch (err) {
            error.UnsupportedSimpleJson => return null,
            else => return err,
        };
        self.skipWhitespace();
        if (self.index != self.bytes.len) {
            return null;
        }
        return value;
    }

    fn parseValue(self: *SimpleJsonParser) SimpleJsonError!core.JSValue {
        if (self.rt.stack.checkNativeOverflow(0)) return error.StackOverflow;
        self.skipWhitespace();
        const byte = self.peek() orelse return error.UnsupportedSimpleJson;
        return switch (byte) {
            '{' => self.parseObject(),
            '[' => self.parseArray(),
            '"' => blk: {
                if (try self.parseStringLiteral()) |text| break :blk try createSimpleJsonAsciiStringValue(self.rt, text);
                break :blk (try core.string.String.createUtf16(self.rt, self.string_units.items)).value();
            },
            't' => if (self.consumeLiteral("true")) core.JSValue.boolean(true) else error.UnsupportedSimpleJson,
            'f' => if (self.consumeLiteral("false")) core.JSValue.boolean(false) else error.UnsupportedSimpleJson,
            'n' => if (self.consumeLiteral("null")) core.JSValue.nullValue() else error.UnsupportedSimpleJson,
            '-', '0'...'9' => self.parseNumber(),
            else => error.UnsupportedSimpleJson,
        };
    }

    fn parseObject(self: *SimpleJsonParser) !core.JSValue {
        try self.expectByte('{');
        self.skipWhitespace();
        const object = try core.Object.createWithOwnPropertyCapacity(
            self.rt,
            core.class.ids.object,
            objectPrototypeFromGlobal(self.rt, object_ops.objectFromValue(self.global)),
            if (self.peek() == '}') 0 else 4,
        );
        var object_value = object.value();
        const live: []core.JSValue = @as(*[1]core.JSValue, &object_value);
        const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
        var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
        root_frame.activate(self.rt);
        defer root_frame.deactivate(self.rt);
        errdefer {
            object_value = core.JSValue.undefinedValue();
        }
        if (self.consumeByte('}')) return object_value;

        while (true) {
            try self.rt.interrupt.pollNativeWork();
            self.skipWhitespace();
            if (self.peek() != '"') return error.UnsupportedSimpleJson;
            const key = if (try self.parseStringLiteral()) |key_text|
                try self.internKey(key_text)
            else blk: {
                self.key_bytes.clearRetainingCapacity();
                try unicode.appendUtf16UnitsAsUtf8(self.rt.nativeAllocator(), &self.key_bytes, self.string_units.items);
                break :blk try self.rt.internAtom(self.key_bytes.items);
            };
            // TGC S3 §4 class B.
            var key_roots = core.runtime.rootAtoms(.{&key});
            key_roots.activate(self.rt);
            defer key_roots.deactivate(self.rt);
            self.skipWhitespace();
            try self.expectByte(':');
            const item_value = try self.parseValue();
            var root_item = item_value;
            const item_live: []core.JSValue = @as(*[1]core.JSValue, &root_item);
            const item_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &item_live }};
            var item_root_frame = core.runtime.ValueRootFrame{ .slices = &item_slices };
            // Only a heap value can be lost to a collection the store runs.
            const item_rooted = item_value.heapReference() != null;
            if (item_rooted) item_root_frame.activate(self.rt);
            defer if (item_rooted) item_root_frame.deactivate(self.rt);
            // A record like the ones before it appends along transitions the
            // shape registry remembers: no probe for the key, nothing to grow.
            const target = core.Object.fromHeader(object_value.refHeaderAssumeObject());
            if (!target.tryDefinePlainDataPropertyMemoized(self.rt, key, root_item))
                try target.defineJsonParseDataProperty(self.rt, key, root_item);
            self.skipWhitespace();
            if (self.consumeByte('}')) return object_value;
            try self.expectByte(',');
        }
    }

    fn internKey(self: *SimpleJsonParser, key_text: []const u8) !core.Atom {
        if (key_text.len == 0) return self.rt.internAtom(key_text);
        const mixed = key_text.len *% 31 +% key_text[0] *% 7 +% key_text[key_text.len - 1] *% 13 +% key_text[key_text.len / 2];
        const slot = &self.recent_keys[mixed % self.recent_keys.len];
        if (self.rt.atoms.stringAtomSpells(slot.*, key_text)) return slot.*;
        const interned = try self.rt.internAtom(key_text);
        slot.* = interned;
        return interned;
    }

    fn parseArray(self: *SimpleJsonParser) SimpleJsonError!core.JSValue {
        try self.expectByte('[');
        const rt = self.rt;
        const prototype = arrayPrototypeFromGlobal(rt, object_ops.objectFromValue(self.global));
        self.skipWhitespace();
        if (self.consumeByte(']')) return (try core.Object.createArray(rt, prototype)).value();

        // The first few elements are gathered here: an array that ends within
        // them (a pair, a point, a short list) is then built in one piece,
        // elements in its own cell, instead of growing a buffer one by one.
        var head: [core.Object.inline_element_capacity]core.JSValue = @splat(core.JSValue.undefinedValue());
        var object_value = core.JSValue.undefinedValue();
        var head_live: []core.JSValue = head[0..0];
        const object_live: []core.JSValue = @as(*[1]core.JSValue, &object_value);
        const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &head_live }, .{ .mutable = &object_live } };
        var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
        root_frame.activate(rt);
        defer root_frame.deactivate(rt);

        var index: u32 = 0;
        while (true) {
            try rt.interrupt.pollNativeWork();
            const item_value = try self.parseValue();
            if (index < head.len) {
                head[index] = item_value;
                head_live = head[0 .. index + 1];
                index += 1;
                self.skipWhitespace();
                const ended = self.consumeByte(']');
                if (!ended) {
                    try self.expectByte(',');
                    if (index < head.len) continue;
                }
                // Short: one cell holding the elements. Longer: move the head
                // into a growable array and carry on appending.
                const array = if (ended)
                    try core.Object.createArrayForElements(rt, prototype, head_live.len)
                else
                    try core.Object.createArray(rt, prototype);
                object_value = array.value();
                if (!ended) try array.reserveDenseArrayElements(rt, 2 * head.len);
                for (head_live, 0..) |element, position| {
                    const current = core.Object.fromHeader(object_value.refHeaderAssumeObject());
                    // A fresh dense array takes every index; the general
                    // parser is the answer if that ever stops being true.
                    if (!(try current.appendDenseArrayLiteralIndex(rt, @intCast(position), element))) return error.UnsupportedSimpleJson;
                }
                if (ended) return object_value;
                head_live = head[0..0];
                continue;
            }
            var root_item = item_value;
            const item_live: []core.JSValue = @as(*[1]core.JSValue, &root_item);
            const item_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &item_live }};
            var item_root_frame = core.runtime.ValueRootFrame{ .slices = &item_slices };
            // Only a heap value can be lost to a collection the store runs.
            const item_rooted = item_value.heapReference() != null;
            if (item_rooted) item_root_frame.activate(rt);
            defer if (item_rooted) item_root_frame.deactivate(rt);
            const current = core.Object.fromHeader(object_value.refHeaderAssumeObject());
            if (!(try current.appendDenseArrayLiteralIndex(rt, index, root_item))) {
                // The parser owns this fresh array, so this fallback cannot
                // encounter an AUTOINIT property whose builder widens the
                // generic define error set.
                current.defineOwnProperty(rt, core.Atom.taggedInt(index), core.Descriptor.data(root_item, .all)) catch |err| return @errorCast(err);
            }
            index += 1;
            self.skipWhitespace();
            if (self.consumeByte(']')) return object_value;
            try self.expectByte(',');
        }
    }

    /// Read one string literal. A literal made only of printable ASCII with no
    /// escape is returned as a borrowed slice of the source; any other literal
    /// is decoded into `string_units` and reported as null.
    fn parseStringLiteral(self: *SimpleJsonParser) !?[]const u8 {
        try self.expectByte('"');
        const start = self.index;
        // The literal's plain part ends at exactly the bytes a JSON writer
        // would have to escape.
        self.index += core.json.jsonVerbatimPrefix(self.bytes[start..]);
        if (self.index < self.bytes.len) {
            const byte = self.bytes[self.index];
            if (byte == '"') {
                const out = self.bytes[start..self.index];
                self.index += 1;
                return out;
            }
            if (byte < 0x20) return error.UnsupportedSimpleJson;
        }
        try self.decodeStringUnits(start);
        return null;
    }

    /// qjs js_parse_string JSON mode over WTF-8: source code units pass
    /// through (a 3-byte surrogate encoding stays the lone surrogate it
    /// spells), `\uXXXX` decodes to one bare unit.
    fn decodeStringUnits(self: *SimpleJsonParser, start: usize) !void {
        const allocator = self.rt.nativeAllocator();
        const out = &self.string_units;
        out.clearRetainingCapacity();
        // Every source byte yields at most one unit.
        try out.ensureTotalCapacity(allocator, self.index - start);
        for (self.bytes[start..self.index]) |byte| out.appendAssumeCapacity(byte);
        while (true) {
            if (self.index >= self.bytes.len) return error.UnsupportedSimpleJson;
            const byte = self.bytes[self.index];
            if (byte == '"') {
                self.index += 1;
                return;
            }
            if (byte < 0x20) return error.UnsupportedSimpleJson;
            if (byte < 0x80 and byte != '\\') {
                self.index += 1;
                try out.append(allocator, byte);
                continue;
            }
            if (byte == '\\') {
                if (self.index + 1 >= self.bytes.len) return error.UnsupportedSimpleJson;
                const escape = self.bytes[self.index + 1];
                self.index += 2;
                const unit: u16 = switch (escape) {
                    '"', '\\', '/' => escape,
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => 0x0a,
                    'r' => 0x0d,
                    't' => 0x09,
                    'u' => blk: {
                        if (self.index + 4 > self.bytes.len) return error.UnsupportedSimpleJson;
                        var code: u16 = 0;
                        inline for (0..4) |_| {
                            const digit = unicode.asciiHexDigitValueByte(self.bytes[self.index]) orelse return error.UnsupportedSimpleJson;
                            code = (code << 4) | digit;
                            self.index += 1;
                        }
                        break :blk code;
                    },
                    else => return error.UnsupportedSimpleJson,
                };
                try out.append(allocator, unit);
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(byte) catch return error.UnsupportedSimpleJson;
            if (self.index + len > self.bytes.len) return error.UnsupportedSimpleJson;
            const cp = std.unicode.wtf8Decode(self.bytes[self.index..][0..len]) catch return error.UnsupportedSimpleJson;
            self.index += len;
            if (cp <= 0xffff) {
                try out.append(allocator, @intCast(cp));
            } else {
                const offset = cp - 0x10000;
                try out.appendSlice(allocator, &.{ @as(u16, @intCast(0xd800 + (offset >> 10))), @as(u16, @intCast(0xdc00 + (offset & 0x3ff))) });
            }
        }
    }

    /// JSON number grammar: `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`.
    fn parseNumber(self: *SimpleJsonParser) !core.JSValue {
        const start = self.index;
        _ = self.consumeByte('-');
        if (!self.consumeByte('0')) {
            const first = self.peek() orelse return error.UnsupportedSimpleJson;
            if (first < '1' or first > '9') return error.UnsupportedSimpleJson;
            _ = self.skipDigits();
        }
        var integral = true;
        if (self.consumeByte('.')) {
            integral = false;
            if (self.skipDigits() == 0) return error.UnsupportedSimpleJson;
        }
        if (self.peek() == 'e' or self.peek() == 'E') {
            integral = false;
            self.index += 1;
            if (self.peek() == '+' or self.peek() == '-') self.index += 1;
            if (self.skipDigits() == 0) return error.UnsupportedSimpleJson;
        }
        const text = self.bytes[start..self.index];
        if (integral) {
            // Up to nine digits always fit an i32: accumulate them directly.
            const negative = text[0] == '-';
            const digits = text[@intFromBool(negative)..];
            if (digits.len <= 9) {
                var magnitude: i32 = 0;
                for (digits) |digit| magnitude = magnitude * 10 + (digit - '0');
                if (magnitude == 0 and negative) return core.JSValue.float64(-0.0);
                return core.JSValue.int32(if (negative) -magnitude else magnitude);
            }
            if (core.value_format.parseAsciiInt(i64, text, 10)) |int_value| {
                // `-0` parses to the integer 0; keep its sign.
                if (int_value == 0 and text[0] == '-') return core.JSValue.float64(-0.0);
                if (int_value >= std.math.minInt(i32) and int_value <= std.math.maxInt(i32)) {
                    return core.JSValue.int32(@intCast(int_value));
                }
                return core.JSValue.float64(@floatFromInt(int_value));
            } else |_| {}
        }
        const float_value = number_format.parseNumberExact(text, 10, .{}) orelse return error.UnsupportedSimpleJson;
        return core.JSValue.float64(float_value);
    }

    fn skipDigits(self: *SimpleJsonParser) usize {
        const start = self.index;
        while (self.index < self.bytes.len and unicode.isAsciiDigitByte(self.bytes[self.index])) self.index += 1;
        return self.index - start;
    }

    fn skipWhitespace(self: *SimpleJsonParser) void {
        while (self.peek()) |byte| {
            switch (byte) {
                ' ', '\t', '\n', '\r' => self.index += 1,
                else => return,
            }
        }
    }

    fn consumeLiteral(self: *SimpleJsonParser, text: []const u8) bool {
        if (self.index + text.len > self.bytes.len) return false;
        if (!std.mem.eql(u8, self.bytes[self.index .. self.index + text.len], text)) return false;
        self.index += text.len;
        return true;
    }

    fn consumeByte(self: *SimpleJsonParser, byte: u8) bool {
        if (self.peek() != byte) return false;
        self.index += 1;
        return true;
    }

    fn expectByte(self: *SimpleJsonParser, byte: u8) !void {
        if (!self.consumeByte(byte)) return error.UnsupportedSimpleJson;
    }

    fn peek(self: *const SimpleJsonParser) ?u8 {
        if (self.index >= self.bytes.len) return null;
        return self.bytes[self.index];
    }
};

fn parseSimpleJsonValue(rt: *core.JSRuntime, global: ?*core.Object, bytes: []const u8) !?core.JSValue {
    var parser = SimpleJsonParser{ .rt = rt, .global = if (global) |object| object.value() else core.JSValue.nullValue(), .bytes = bytes };
    defer parser.deinit();
    const live: []core.JSValue = @as(*[1]core.JSValue, &parser.global);
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    return try parser.parse();
}

test "simple JSON parser uses shared ASCII digit classification for integers" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const int_value = (try parseSimpleJsonValue(rt, null, "12345")).?;
    try std.testing.expectEqual(@as(?i32, 12345), int_value.as(.int));

    const zero_value = (try parseSimpleJsonValue(rt, null, "0")).?;
    try std.testing.expectEqual(@as(?i32, 0), zero_value.as(.int));

    try std.testing.expect((try parseSimpleJsonValue(rt, null, "01")) == null);
    try std.testing.expectEqual(@as(?f64, 1.5), (try parseSimpleJsonValue(rt, null, "1.5")).?.as(.float64));
}

test "byte JSON parser covers the whole grammar and defers every malformed input" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const numbers = [_]struct { []const u8, f64 }{
        .{ "-0", -0.0 },      .{ "0.25", 0.25 },             .{ "-1e3", -1000 },              .{ "1E+2", 100 },
        .{ "12.5e-1", 1.25 }, .{ "2147483648", 2147483648 }, .{ "-2147483649", -2147483649 }, .{ "123456789012345678901234567890", 123456789012345678901234567890.0 },
    };
    for (numbers) |case| {
        const value = (try parseSimpleJsonValue(rt, null, case[0])).?;
        const number: f64 = if (value.as(.int)) |int| @floatFromInt(int) else value.as(.float64).?;
        try std.testing.expectEqual(case[1], number);
        try std.testing.expectEqual(std.math.signbit(case[1]), std.math.signbit(number));
    }

    // Escapes, raw non-ASCII, an escaped pair, a raw astral scalar and lone
    // surrogates (escaped, and as the 3-byte WTF-8 a JS string snapshot holds).
    const text = (try parseSimpleJsonValue(rt, null, "\"a\\n\\\"\\/\\u00e9\xc3\xa9\\ud83d\\ude00\xf0\x9f\x98\x80\\ud800\xed\xa0\x80z\"")).?;
    const expected = [_]u16{ 'a', '\n', '"', '/', 0xe9, 0xe9, 0xd83d, 0xde00, 0xd83d, 0xde00, 0xd800, 0xd800, 'z' };
    try std.testing.expectEqual(expected.len, core.string.stringValueLenUnchecked(text));
    for (expected, 0..) |unit, index| try std.testing.expectEqual(unit, core.string.stringValueCodeUnitAtUnchecked(text, index));

    const malformed = [_][]const u8{
        "",        "1.",         ".5",        "1e",          "+1",     "-",        "1 2",      "tru",
        "\"a",     "\"\\x\"",    "\"\\u12\"", "\"\\u12g4\"", "\"\t\"", "\"\xff\"", "\"\xc3\"", "[1,]",
        "{\"a\"}", "{\"a\":1,}", "{a:1}",     "[1 2]",
    };
    for (malformed) |source| try std.testing.expect((try parseSimpleJsonValue(rt, null, source)) == null);
}

fn objectPrototypeFromGlobal(rt: *core.JSRuntime, global: ?*core.Object) ?*core.Object {
    return object_ops.objectPrototypeFromGlobal(rt, global orelse return null);
}

fn arrayPrototypeFromGlobal(rt: *core.JSRuntime, global: ?*core.Object) ?*core.Object {
    return array_ops.arrayPrototypeFromGlobal(rt, global orelse return null);
}

fn appendJsonInputString(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), value: core.JSValue) !void {
    // This is the pre-parse snapshot, with no VM coercion or JS allocation.
    // Only native output/BigInt formatting buffers may grow while borrowing.
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    if (value.isString()) return core.string.appendValueUtf8(rt, buffer, value);
    if (value.is(.symbol)) return error.SymbolToString;
    if (value.is(.null_value)) return buffer.appendSlice(rt.nativeAllocator(), "null");
    if (value.is(.undefined_value)) return buffer.appendSlice(rt.nativeAllocator(), "undefined");
    if (value.as(.boolean)) |bool_value| return buffer.appendSlice(rt.nativeAllocator(), if (bool_value) "true" else "false");
    if (value.as(.int)) |int_value| {
        var int_buf: [20]u8 = undefined;
        const printed = number_format.formatInt64(&int_buf, @as(i64, int_value));
        return buffer.appendSlice(rt.nativeAllocator(), printed);
    }
    if (value.as(.float64)) |float_value| {
        if (float_value == 0) return buffer.append(rt.nativeAllocator(), '0');
        var float_buf: [128]u8 = undefined;
        const printed = value_ops.formatFiniteNumberAssumeCapacity(&float_buf, float_value);
        return buffer.appendSlice(rt.nativeAllocator(), printed);
    }
    if (value.isBigInt()) return core.value_format.appendBigIntBase10(rt.nativeAllocator(), buffer, value, rt);
    if (value.is(.object)) {
        const header = value.refHeader() orelse return error.TypeError;
        const object = core.Object.fromHeader(header);
        const primitive = jsonPrimitiveWrapperValue(object) orelse return error.TypeError;
        return appendJsonInputString(rt, buffer, primitive);
    }
    return error.TypeError;
}

// JSON-formatting primitives (string factory + escape suite) live in
// `core/json.zig`.
const createJsonStringValue = core.json.createJsonStringValue;
const appendJsonStringValue = core.json.appendJsonStringValue;
const appendJsonAtomName = core.json.appendJsonAtomName;

// --- VM-coercing JSON.parse/JSON.stringify ---------------------------------

const SimpleJsonStringifyError = std.mem.Allocator.Error || error{
    // A long parse or stringify polls the interrupt handler (interrupt.State.pollNativeWork).
    Interrupted,
    InvalidUtf8,
    TypeError,
    StackOverflow,
    StringTooLong,
};

const JsonStringifyVmOptions = struct {
    replacer: core.JSValue = core.JSValue.undefinedValue(),
    replacer_call: ?*CallSite = null,
    property_list: []const core.Atom = &.{},
    has_property_list: bool = false,
    gap: []const u8 = "",
};

const JsonStringifyPropertyList = struct {
    items: []core.Atom = &.{},
    has_property_list: bool = false,

    fn deinit(self: JsonStringifyPropertyList, rt: *core.JSRuntime) void {
        rt.nativeAllocator().free(self.items);
    }
};

const SimpleJsonResult = enum {
    appended,
    omitted,
    fallback,
};

pub fn jsonParseCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !core.JSValue {
    var values = [_]core.JSValue{ global.value(), if (args.len >= 1) args[0] else core.JSValue.undefinedValue(), if (args.len >= 2) args[1] else core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    values[3] = try string_ops.toStringForAnnexB(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], caller_function, caller_frame);

    if (!call_runtime.isCallableValue(values[2])) {
        // Nesting past the native stack is a resource limit, not a syntax
        // error: error.StackOverflow surfaces as the engine's stack overflow.
        return try parse(ctx.runtime, object_ops.objectFromValue(values[0]).?, values[3]);
    }

    // Reviver present: build the parallel parse-record tree in lockstep so
    // internalize can attach context.source and run the same-value guard,
    // mirroring qjs js_json_parse (JS_ParseJSON3 with a live pr,
    // quickjs.c).
    // Root every cached record value AND every recorded key atom for the
    // duration of the walk (qjs keeps both alive via the ref-counted
    // JSONParseRecord fields; TGC S3 needs an explicit provider). Armed
    // BEFORE the parse and left tracing nothing until the tree exists:
    // `activate` can grow the provider array, and that allocation is a
    // collection point the finished tree must not be exposed to.
    var record_roots = JsonRecordRoots{ .runtime = ctx.runtime };
    try record_roots.activate();
    defer record_roots.deactivate();

    var parse_result = try parseWithRecord(ctx.runtime, object_ops.objectFromValue(values[0]).?, values[3]);
    record_roots.frozen_at = ctx.runtime.gc.young_set_retirements;
    record_roots.record = &parse_result.record;
    // The record tree is freed only after the walk returns, and the provider
    // stops naming it in the same statement that frees it.
    defer {
        record_roots.record = null;
        parse_result.deinit(ctx.runtime);
    }
    values[4] = parse_result.value;
    parse_result.value = core.JSValue.undefinedValue();

    const holder = try core.Object.create(ctx.runtime, core.class.ids.object, object_ops.objectPrototypeFromGlobal(ctx.runtime, object_ops.objectFromValue(values[0]).?));
    values[5] = holder.value();
    const root_key = core.atom.ids.empty_string;
    try holder.defineOwnProperty(ctx.runtime, root_key, core.Descriptor.data(values[4], .all));
    values[4] = core.JSValue.undefinedValue();

    var reviver_call = CallSite.initInternal(
        ctx,
        output,
        object_ops.objectFromValue(values[0]).?,
        values[5],
        values[2],
        caller_function,
        caller_frame,
    );
    reviver_call.activateRoots();
    defer reviver_call.deinit();
    return try jsonInternalizeProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[5], root_key, values[2], &reviver_call, &parse_result.record, parse_result.units, caller_function, caller_frame);
}

test "JSON.parse roots direct function bytecode input while coercing to string" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-json-parse-input-bytecode-symbol");
    const fb = try core.FunctionBytecode.createPublishedFixture(rt, .{ .cpool_count = 1 }, &.{try rt.symbolValue(symbol_atom)});

    const input = core.JSValue.functionBytecode(&fb.header);
    const args = [_]core.JSValue{input};

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    try std.testing.expectError(error.SyntaxError, jsonParseCall(ctx, null, global, &args, null, null));
    try std.testing.expect(rt.atoms.name(symbol_atom) != null);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

/// Faithful port of internalize_json_property. `record` is the
/// parse record for `holder[key]` (already located by the caller; the root
/// call passes the record for the whole parsed value, recursion passes the
/// located child record), or null when there is no record / it was cleared by
/// the same-value guard. Performs exactly ONE [[Get]] per property (json#9: the
/// prior implementation did up to three), then recurses over children, then
/// invokes the reviver with a `context` carrying `source` only for primitives
/// whose parse-time value still matches (json#8).
fn jsonInternalizeProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    holder_value: core.JSValue,
    key: core.Atom,
    reviver: core.JSValue,
    reviver_call: *CallSite,
    record: ?*const JsonParseRecord,
    units: []const u16,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) HostError!core.JSValue {
    var values = [_]core.JSValue{ global.value(), holder_value, reviver, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    const atoms = [_]core.runtime.AtomRootSlot{.{ .single = &key }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices, .atoms = &atoms };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    // ONE [[Get]] per property (val = JS_GetProperty(holder, name),
    // quickjs.c).
    values[3] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], key, caller_function, caller_frame);

    // Same-value guard: if the current value no longer matches the value
    // recorded at parse time (the reviver mutated the holder during the
    // walk), drop the record so no `context.source` is attached below it.
    var active_record = record;
    if (active_record) |rec| {
        if (!rec.recordValue().sameValue(values[3])) active_record = null;
    }

    if (values[3].is(.object)) {
        if (try core.array.isArrayValue(values[3])) {
            const length_value = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], core.atom.ids.length, caller_function, caller_frame);
            const length = try value_ops.toLengthIndex(ctx, output, object_ops.objectFromValue(values[0]).?, length_value);
            for (0..length) |index| {
                const child_key = try object_ops.propertyAtomFromLengthIndex(ctx.runtime, index);
                defer child_key.deinit(ctx.runtime);
                const child_record: ?*const JsonParseRecord = if (active_record) |rec| rec.arrayElement(index) else null;
                try jsonInternalizeChild(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], child_key.atom, values[2], reviver_call, child_record, units, caller_function, caller_frame);
            }
        } else {
            // qjs snapshots own enumerable STRING property names ONCE via
            // JS_GetOwnPropertyNamesInternal(JS_GPN_ENUM_ONLY | JS_GPN_STRING_MASK),
            // then iterates that fixed list unconditionally.
            // Enumerability and string-ness are captured at snapshot time; a
            // reviver that later deletes / redefines a property does NOT change
            // which names are visited (the recursion's single [[Get]] surfaces
            // the mutated/deleted value). Doing the descriptor probe per
            // iteration instead would wrongly skip a deleted key (json#9 walk
            // matrix: `del-mut` must still visit `c`).
            const keys = try object_ops.objectRestOwnKeys(ctx, output, object_ops.objectFromValue(values[0]).?, object_ops.objectFromValue(values[3]).?);
            defer core.Object.freeKeys(ctx.runtime, keys);
            const key_atoms = [_]core.runtime.AtomRootSlot{.{ .list = &keys }};
            var key_roots = core.runtime.ValueRootFrame{ .atoms = &key_atoms };
            key_roots.activate(ctx.runtime);
            defer key_roots.deactivate(ctx.runtime);
            var enumerable_keys = std.ArrayList(core.Atom).empty;
            defer enumerable_keys.deinit(ctx.runtime.nativeAllocator());
            for (keys) |child_key| {
                if (ctx.runtime.atoms.isPublicSymbol(child_key)) continue;
                const desc = try object_ops.objectRestOwnPropertyDescriptor(ctx, output, object_ops.objectFromValue(values[0]).?, object_ops.objectFromValue(values[3]).?, child_key) orelse continue;
                if (desc.enumerable != true) continue;
                try enumerable_keys.append(ctx.runtime.nativeAllocator(), child_key);
            }
            // A wide object looks each key up once: index its entries instead
            // of scanning them per key.
            var entry_index = try JsonParseRecord.EntryIndex.init(ctx.runtime.nativeAllocator(), active_record);
            defer entry_index.deinit(ctx.runtime.nativeAllocator());
            for (enumerable_keys.items) |child_key| {
                const child_record = entry_index.find(active_record, child_key);
                try jsonInternalizeChild(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], child_key, values[2], reviver_call, child_record, units, caller_function, caller_frame);
            }
        }
    }

    values[4] = try ctx.runtime.atoms.toStringValue(ctx.runtime, key);
    // context.source only for primitives with a surviving record
    // (quickjs.c: the source branch is in the `else` of JS_IsObject(val)).
    const primitive_record: ?*const JsonParseRecord = if (object_ops.objectFromValue(values[3]) == null) active_record else null;
    values[5] = try jsonReviverContext(ctx.runtime, object_ops.objectFromValue(values[0]).?, primitive_record, units);
    const result = try reviver_call.callWithThis(values[1], &.{ values[4], values[3], values[5] });
    return result;
}

/// Recurse into one child then define/delete the result (the loop body of
/// internalize_json_property, quickjs.c). The recursion performs the
/// single [[Get]] for this child; no prefetch Get is done here.
fn jsonInternalizeChild(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    holder_value: core.JSValue,
    key: core.Atom,
    reviver: core.JSValue,
    reviver_call: *CallSite,
    record: ?*const JsonParseRecord,
    units: []const u16,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) HostError!void {
    var values = [_]core.JSValue{ global.value(), holder_value, reviver, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    const atoms = [_]core.runtime.AtomRootSlot{.{ .single = &key }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices, .atoms = &atoms };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    values[3] = try jsonInternalizeProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], key, values[2], reviver_call, record, units, caller_function, caller_frame);
    if (values[3].is(.undefined_value)) {
        _ = try object_ops.deleteValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, object_ops.objectFromValue(values[1]).?, key, caller_function, caller_frame);
    } else {
        try jsonCreateDataProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], key, values[3], caller_function, caller_frame);
    }
}

/// Build the reviver's `context` argument (qjs `internalize_json_property`,
/// the primitive source branch). `record` is non-null only for a
/// primitive value whose parse-time value survived the same-value guard; in
/// that case `context.source` is created from the recorded source span.
fn jsonReviverContext(rt: *core.JSRuntime, global: *core.Object, record: ?*const JsonParseRecord, units: []const u16) !core.JSValue {
    var values = [_]core.JSValue{ global.value(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    // A fresh ordinary object, and `source` -- when there is one -- is the
    // C_W_E data property an object literal `{ source }` gets: one cached
    // transition rather than the generic descriptor definition.
    const object = try core.Object.createPlainObjectInline(rt, object_ops.objectPrototypeFromGlobal(rt, object_ops.objectFromValue(values[0]).?), core.Object.inline_capacity_narrow);
    values[1] = object.value();
    if (record) |rec| {
        switch (rec.*) {
            .primitive => |p| {
                values[2] = (try core.string.String.createUtf16(rt, units[p.source_start..][0..p.source_len])).value();
                try object_ops.objectFromValue(values[1]).?.definePlainDataPropertyKnownFast(rt, core.atom.ids.source, values[2]);
            },
            else => {},
        }
    }
    return values[1];
}

fn jsonCreateDataProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    holder_value: core.JSValue,
    key: core.Atom,
    value: core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) HostError!void {
    var values = [_]core.JSValue{ global.value(), holder_value, value };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    const atoms = [_]core.runtime.AtomRootSlot{.{ .single = &key }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices, .atoms = &atoms };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);
    // Re-derive the holder from the rooted value.
    const live_holder = object_ops.objectFromValue(values[1]) orelse return;

    // The reviver usually hands the value back: CreateDataProperty of the
    // same value onto an own C_W_E data property of an ordinary object
    // changes nothing and runs no code.
    if (key.isTaggedInt() and live_holder.class_id == core.class.ids.array and live_holder.canDefineDenseArrayDataPropertiesUnchecked()) {
        const elements = live_holder.arrayElements();
        const index = key.toUInt32();
        if (index < elements.len and elements[index].bits == values[2].bits) return;
    }
    if (live_holder.class_id == core.class.ids.object and live_holder.proxyTarget() == null and !live_holder.hasExoticMethods()) {
        if (live_holder.findPropertyIndexTrusted(key)) |index| {
            const flags = live_holder.propFlagsAt(index);
            if (flags.kind == .data and flags.writable and flags.enumerable and flags.configurable) {
                if (live_holder.asDataAt(index)) |current| {
                    if (current.bits == values[2].bits) return;
                }
            }
        }
    }
    // `? CreateDataProperty`: a false result is ignored, but a proxy trap's
    // or a typed array conversion's abrupt completion propagates.
    const desc = core.Descriptor.data(values[2], .all);
    if (live_holder.proxyTarget() != null) {
        _ = try object_ops.proxyDefineOwnProperty(ctx, output, object_ops.objectFromValue(values[0]).?, live_holder, key, desc, caller_function, caller_frame);
        return;
    }
    if (try array_ops.typedArrayDefineOwnPropertyVm(ctx, output, object_ops.objectFromValue(values[0]).?, live_holder, key, desc)) |_| return;
    live_holder.defineOwnProperty(ctx.runtime, key, desc) catch |err| switch (err) {
        error.IncompatibleDescriptor, error.NotExtensible, error.ReadOnly => return,
        else => return err,
    };
}

pub fn jsonStringifyCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !core.JSValue {
    var values = [_]core.JSValue{ global.value(), if (args.len >= 1) args[0] else core.JSValue.undefinedValue(), if (args.len >= 2) args[1] else core.JSValue.undefinedValue(), if (args.len >= 3) args[2] else core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    if (values[2].is(.undefined_value) and values[3].is(.undefined_value)) {
        const fast_result = jsonStringifySimpleNoOptions(ctx.runtime, object_ops.objectFromValue(values[0]).?, values[1]) catch |err| switch (err) {
            error.TypeError => return try exception_ops.throwTypeErrorMessage(ctx, object_ops.objectFromValue(values[0]).?, "circular reference"),
            else => return err,
        };
        if (fast_result) |fast| return fast;
    }

    const property_list = try jsonStringifyPropertyList(ctx, output, object_ops.objectFromValue(values[0]).?, values[2], caller_function, caller_frame);
    defer property_list.deinit(ctx.runtime);
    var property_roots = core.runtime.rootAtomList(&property_list.items);
    property_roots.activate(ctx.runtime);
    defer property_roots.deactivate(ctx.runtime);
    var gap = try jsonStringifyGap(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], caller_function, caller_frame);
    defer gap.deinit(ctx.runtime.nativeAllocator());
    var replacer_call_storage: CallSite = undefined;
    const replacer_call: ?*CallSite = if (call_runtime.isCallableValue(values[2])) blk: {
        replacer_call_storage = CallSite.initInternal(
            ctx,
            output,
            object_ops.objectFromValue(values[0]).?,
            core.JSValue.undefinedValue(),
            values[2],
            caller_function,
            caller_frame,
        );
        replacer_call_storage.activateRoots();
        break :blk &replacer_call_storage;
    } else null;
    defer if (replacer_call) |site| site.deinit();
    const options = JsonStringifyVmOptions{
        .replacer = values[2],
        .replacer_call = replacer_call,
        .property_list = property_list.items,
        .has_property_list = property_list.has_property_list,
        .gap = gap.items,
    };

    const holder = try core.Object.create(ctx.runtime, core.class.ids.object, object_ops.objectPrototypeFromGlobal(ctx.runtime, object_ops.objectFromValue(values[0]).?));
    values[4] = holder.value();
    const root_key = core.atom.ids.empty_string;
    try holder.defineOwnProperty(ctx.runtime, root_key, core.Descriptor.data(values[1], .all));

    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(ctx.runtime.nativeAllocator());
    var stack = std.ArrayList(core.JSValue).empty;
    defer stack.deinit(ctx.runtime.nativeAllocator());
    // The cycle path is an owning native window. GC must update these exact
    // entries, including after append relocates the native backing buffer.
    const stack_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &stack.items }};
    var stack_roots = core.runtime.ValueRootFrame{ .slices = &stack_slices };
    stack_roots.activate(ctx.runtime);
    defer stack_roots.deactivate(ctx.runtime);
    try jsonSerializeProperty(ctx, output, object_ops.objectFromValue(values[0]).?, &buffer, values[4], root_key, false, &stack, options, 0, caller_function, caller_frame);
    if (buffer.items.len == 0) return core.JSValue.undefinedValue();
    return try createJsonStringValue(ctx.runtime, buffer.items);
}

test "JSON.stringify roots direct function bytecode value while creating holder" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-json-stringify-value-bytecode-symbol");
    const fb = try core.FunctionBytecode.createPublishedFixture(rt, .{ .cpool_count = 1 }, &.{try rt.symbolValue(symbol_atom)});

    const value = core.JSValue.functionBytecode(&fb.header);
    const args = [_]core.JSValue{
        value,
        core.JSValue.undefinedValue(),
        core.JSValue.int32(0),
    };

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const result = try jsonStringifyCall(ctx, null, global, &args, null, null);
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try core.string.appendValueUtf8(rt, &bytes, result);
    try std.testing.expectEqualStrings("null", bytes.items);
    try std.testing.expect(rt.atoms.name(symbol_atom) != null);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

fn jsonStringifySimpleNoOptions(rt: *core.JSRuntime, global: *core.Object, value: core.JSValue) SimpleJsonStringifyError!?core.JSValue {
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(rt.nativeAllocator());
    var stack = std.ArrayList(*core.Object).empty;
    defer stack.deinit(rt.nativeAllocator());
    const appended = read: {
        // This path rejects accessors, proxies and toJSON before executing
        // any callback. Its raw pointer stack is confined to this read
        // window; the result string is allocated only after it closes.
        var borrow = core.runtime.NoGcScope{};
        borrow.activate(rt);
        defer borrow.deactivate();
        break :read try jsonAppendSimpleValue(rt, global, &buffer, value, false, &stack);
    };
    return switch (appended) {
        .appended => try createJsonStringValue(rt, buffer.items),
        .omitted => core.JSValue.undefinedValue(),
        .fallback => null,
    };
}

/// Encode one JSON primitive. `null` means `value` is not a primitive.
/// `false` means it is omitted: undefined or a symbol outside an array slot.
fn appendJsonPrimitive(
    rt: *core.JSRuntime,
    buffer: *std.ArrayList(u8),
    value: core.JSValue,
    array_slot: bool,
) !?bool {
    if (value.is(.undefined_value) or value.is(.symbol)) {
        if (!array_slot) return false;
        try buffer.appendSlice(rt.nativeAllocator(), "null");
        return true;
    }
    if (value.is(.null_value)) {
        try buffer.appendSlice(rt.nativeAllocator(), "null");
        return true;
    }
    if (value.isString()) {
        try appendJsonStringValue(rt, buffer, value);
        return true;
    }
    if (value.as(.boolean)) |bool_value| {
        try buffer.appendSlice(rt.nativeAllocator(), if (bool_value) "true" else "false");
        return true;
    }
    if (value.as(.int)) |int_value| {
        var int_buf: [20]u8 = undefined;
        const printed = number_format.formatInt64(&int_buf, @as(i64, int_value));
        try buffer.appendSlice(rt.nativeAllocator(), printed);
        return true;
    }
    if (value_ops.numberValue(value)) |number| {
        if (!std.math.isFinite(number)) {
            try buffer.appendSlice(rt.nativeAllocator(), "null");
        } else if (number == 0) {
            try buffer.append(rt.nativeAllocator(), '0');
        } else {
            var number_buf: [128]u8 = undefined;
            const printed = value_ops.formatFiniteNumberAssumeCapacity(&number_buf, number);
            try buffer.appendSlice(rt.nativeAllocator(), printed);
        }
        return true;
    }
    return null;
}

fn jsonAppendSimpleValue(
    rt: *core.JSRuntime,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    value: core.JSValue,
    array_slot: bool,
    stack: *std.ArrayList(*core.Object),
) SimpleJsonStringifyError!SimpleJsonResult {
    // Native recursion guard: the no-options fast path is the live JSON.stringify
    // route for plain values, so its per-value recursion is where deep nesting
    // must turn into a catchable InternalError "stack overflow" (QuickJS
    // js_json_to_str, quickjs.c) instead of a native crash.
    if (rt.stack.checkNativeOverflow(0)) return error.StackOverflow;
    if (try appendJsonPrimitive(rt, buffer, value, array_slot)) |appended| {
        return if (appended) .appended else .omitted;
    }
    if (value.isBigInt()) return .fallback;

    const object = object_ops.objectFromValue(value) orelse {
        try buffer.appendSlice(rt.nativeAllocator(), "null");
        return .appended;
    };
    if (call_runtime.isCallableValue(value)) return .fallback;
    if (!jsonSimplePrototypeChainHasNoToJSON(object)) return .fallback;
    if (object.isArray()) return try jsonAppendSimpleArray(rt, global, buffer, object, stack);
    return try jsonAppendSimpleObject(rt, global, buffer, object, stack);
}

fn jsonSimplePrototypeChainHasNoToJSON(object: *core.Object) bool {
    const to_json_key = core.atom.ids.toJSON;
    var cursor: ?*core.Object = object;
    while (cursor) |current| {
        if (current.hasExoticMethods() or current.isProxy()) return false;
        if (current.hasOwnProperty(to_json_key)) return false;
        cursor = current.getPrototype();
    }
    return true;
}

fn jsonAppendSimpleArray(
    rt: *core.JSRuntime,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    object: *core.Object,
    stack: *std.ArrayList(*core.Object),
) SimpleJsonStringifyError!SimpleJsonResult {
    const start = buffer.items.len;
    if (object.hasExoticMethods() or object.arrayElementStorageMode() != .dense) return .fallback;
    if (jsonObjectInStack(stack.items, object)) return error.TypeError;
    const elements = object.arrayElements();
    if (object.arrayLength() > elements.len) return .fallback;
    for (object.shapeProps()) |prop| {
        try rt.interrupt.pollNativeWork();
        if (core.property.Flags.fromBits(prop.flags).deleted) continue;
        if (core.array.arrayIndexFromAtom(rt.atoms, prop.atom_id) != null) return .fallback;
    }

    try array_list_erased.append(stack, rt.nativeAllocator(), object);
    defer _ = stack.pop();
    errdefer buffer.shrinkRetainingCapacity(start);

    try buffer.append(rt.nativeAllocator(), '[');
    var index: usize = 0;
    while (index < object.arrayLength()) : (index += 1) {
        try rt.interrupt.pollNativeWork();
        try ensureJsonOutputFits(buffer);
        if (index != 0) try buffer.append(rt.nativeAllocator(), ',');
        const element = elements[index];
        switch (try jsonAppendSimpleValue(rt, global, buffer, element, true, stack)) {
            .appended => {},
            .omitted => try buffer.appendSlice(rt.nativeAllocator(), "null"),
            .fallback => {
                buffer.shrinkRetainingCapacity(start);
                return .fallback;
            },
        }
    }
    try buffer.append(rt.nativeAllocator(), ']');
    return .appended;
}

fn jsonAppendSimpleObject(
    rt: *core.JSRuntime,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    object: *core.Object,
    stack: *std.ArrayList(*core.Object),
) SimpleJsonStringifyError!SimpleJsonResult {
    const start = buffer.items.len;
    if (object.hasExoticMethods() or object.isProxy() or object.class_id != core.class.ids.object) return .fallback;
    if (jsonObjectInStack(stack.items, object)) return error.TypeError;

    try array_list_erased.append(stack, rt.nativeAllocator(), object);
    defer _ = stack.pop();
    errdefer buffer.shrinkRetainingCapacity(start);

    try buffer.append(rt.nativeAllocator(), '{');
    var emitted = false;
    for (object.shapeProps(), 0..) |prop, property_index| {
        const prop_flags = core.property.Flags.fromBits(prop.flags);
        if (prop_flags.deleted or !prop_flags.enumerable) continue;
        // One entry read settles the ordinary key; only the others are sorted
        // into symbols and private names (skipped) and index keys (which
        // enumerate first: the general walk).
        if (!rt.atoms.isNamedStringAtom(prop.atom_id)) {
            if (rt.atoms.isPublicSymbol(prop.atom_id)) continue;
            if (rt.atoms.kind(prop.atom_id) == .private) continue;
            if (core.array.arrayIndexFromAtom(rt.atoms, prop.atom_id) != null) {
                buffer.shrinkRetainingCapacity(start);
                return .fallback;
            }
        }
        if (prop_flags.isAccessor()) {
            buffer.shrinkRetainingCapacity(start);
            return .fallback;
        }
        const child_value = object.asDataAt(property_index) orelse {
            buffer.shrinkRetainingCapacity(start);
            return .fallback;
        };
        try ensureJsonOutputFits(buffer);
        const property_start = buffer.items.len;
        if (emitted) try buffer.append(rt.nativeAllocator(), ',');
        try appendJsonAtomName(rt, buffer, prop.atom_id);
        try buffer.append(rt.nativeAllocator(), ':');
        switch (try jsonAppendSimpleValue(rt, global, buffer, child_value, false, stack)) {
            .appended => emitted = true,
            .omitted => {
                buffer.shrinkRetainingCapacity(property_start);
                continue;
            },
            .fallback => {
                buffer.shrinkRetainingCapacity(start);
                return .fallback;
            },
        }
    }
    try buffer.append(rt.nativeAllocator(), '}');
    return .appended;
}

pub fn jsonStringifyPropertyList(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    replacer: core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !JsonStringifyPropertyList {
    var values = [_]core.JSValue{ global.value(), replacer, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    if (!try core.array.isArrayValue(values[1])) return .{};

    var list = std.ArrayList(core.Atom).empty;
    errdefer {
        list.deinit(ctx.runtime.nativeAllocator());
    }
    var list_roots = core.runtime.rootAtomList(&list.items);
    list_roots.activate(ctx.runtime);
    defer list_roots.deactivate(ctx.runtime);
    var listed: std.AutoHashMapUnmanaged(core.Atom, void) = .empty;
    defer listed.deinit(ctx.runtime.nativeAllocator());

    values[2] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], core.atom.ids.length, caller_function, caller_frame);
    const length = try value_ops.toLengthIndex(ctx, output, object_ops.objectFromValue(values[0]).?, values[2]);

    for (0..length) |index| {
        const index_key = try object_ops.propertyAtomFromLengthIndex(ctx.runtime, index);
        defer index_key.deinit(ctx.runtime);
        var key_roots = core.runtime.rootAtoms(.{&index_key.atom});
        key_roots.activate(ctx.runtime);
        defer key_roots.deactivate(ctx.runtime);
        values[2] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], index_key.atom, caller_function, caller_frame);
        const atom = try jsonStringifyPropertyListAtom(ctx, output, object_ops.objectFromValue(values[0]).?, values[2], caller_function, caller_frame) orelse continue;
        if ((try listed.getOrPut(ctx.runtime.nativeAllocator(), atom)).found_existing) continue;
        try list.append(ctx.runtime.nativeAllocator(), atom);
    }

    return .{
        .items = try list.toOwnedSlice(ctx.runtime.nativeAllocator()),
        .has_property_list = true,
    };
}

fn jsonStringifyPropertyListAtom(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !?core.Atom {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    const needs_string = values[1].isString() or
        value_ops.numberValue(values[1]) != null or
        jsonIsStringOrNumberObject(values[1]);
    if (!needs_string) return null;

    values[2] = try string_ops.toStringForAnnexB(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], caller_function, caller_frame);
    return try jsonInternStringValue(ctx.runtime, values[2]);
}

/// Flat keys keep their atom cache. Rope keys stream into native storage;
/// atom interning allocates only native memory and never materializes them.
fn jsonInternStringValue(rt: *core.JSRuntime, value: core.JSValue) !core.Atom {
    var borrow = core.runtime.NoGcScope{};
    borrow.activate(rt);
    defer borrow.deactivate();
    if (core.string.asFlat(value)) |flat| return flat.internAtom(rt);
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try core.string.appendValueUtf8(rt, &bytes, value);
    return rt.internAtom(bytes.items);
}

fn jsonIsStringOrNumberObject(value: core.JSValue) bool {
    const object = object_ops.objectFromValue(value) orelse return false;
    return object.class_id == core.class.ids.string or object.class_id == core.class.ids.number;
}

pub fn jsonStringifyGap(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    space: core.JSValue,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !std.ArrayList(u8) {
    var values = [_]core.JSValue{ global.value(), space, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    if (object_ops.objectFromValue(values[1])) |object| {
        if (object.class_id == core.class.ids.number) {
            values[2] = try value_ops.toPrimitiveForNumber(ctx, output, object_ops.objectFromValue(values[0]).?, values[1]);
            values[1] = try value_ops.toNumberValue(ctx.runtime, values[2]);
        } else if (object.class_id == core.class.ids.string) {
            values[1] = try string_ops.toStringForAnnexB(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], caller_function, caller_frame);
        }
    }
    return jsonGapFromPrimitive(ctx.runtime, values[1]);
}

/// ECMA-262 JSON.stringify takes the first ten UTF-16 code units, including
/// a high surrogate cut off from its low surrogate. Snapshot this bounded
/// prefix without materializing the input; the output buffer owns WTF-8.
fn jsonGapFromPrimitive(rt: *core.JSRuntime, value: core.JSValue) std.mem.Allocator.Error!std.ArrayList(u8) {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(rt.nativeAllocator());
    if (value.isString()) {
        var units: [10]u16 = undefined;
        const count = @min(core.string.stringValueLen(value), units.len);
        {
            var borrow = core.runtime.NoGcScope{};
            borrow.activate(rt);
            defer borrow.deactivate();
            for (units[0..count], 0..) |*unit, index| {
                unit.* = core.string.stringValueCodeUnitAtUnchecked(value, index);
            }
        }
        try unicode.appendUtf16UnitsAsUtf8(rt.nativeAllocator(), &out, units[0..count]);
    } else if (value_ops.numberValue(value)) |number| {
        // ToIntegerOrInfinity maps NaN and negative numbers to an empty gap.
        if (!std.math.isNan(number) and number >= 1) {
            const count: usize = @intFromFloat(@min(@floor(number), 10));
            try out.appendNTimes(rt.nativeAllocator(), ' ', count);
        }
    }
    return out;
}

fn jsonSerializeProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    holder_value: core.JSValue,
    key: core.Atom,
    array_slot: bool,
    stack: *std.ArrayList(core.JSValue),
    options: JsonStringifyVmOptions,
    depth: usize,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) HostError!void {
    // Native recursion guard: deep JSON.stringify nesting is a catchable
    // InternalError "stack overflow" in QuickJS (js_json_to_str
    // JS_ThrowStackOverflow, quickjs.c). error.StackOverflow maps to that
    // InternalError via runtimeErrorInfo.
    if (ctx.runtime.stack.checkNativeOverflow(0)) return error.StackOverflow;
    var values = [_]core.JSValue{ global.value(), holder_value, options.replacer, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    const atoms = [_]core.runtime.AtomRootSlot{.{ .single = &key }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices, .atoms = &atoms };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    values[3] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], key, caller_function, caller_frame);
    values[4] = try ctx.runtime.atoms.toStringValue(ctx.runtime, key);

    if (object_ops.objectFromValue(values[3]) != null or values[3].isBigInt()) {
        values[5] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], core.atom.ids.toJSON, caller_function, caller_frame);
        if (call_runtime.isCallableValue(values[5])) {
            const next = try call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, object_ops.objectFromValue(values[0]).?, values[3], values[5], &.{values[4]}, caller_function, caller_frame);
            values[3] = next;
        }
    }

    if (options.replacer_call) |replacer_call| {
        const next = try replacer_call.callWithThis(values[1], &.{ values[4], values[3] });
        values[3] = next;
    }

    try jsonAppendValue(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[3], array_slot, stack, options, depth, caller_function, caller_frame);
}

fn jsonAppendValue(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    value: core.JSValue,
    array_slot: bool,
    stack: *std.ArrayList(core.JSValue),
    options: JsonStringifyVmOptions,
    depth: usize,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !void {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    if (try appendJsonPrimitive(ctx.runtime, buffer, values[1], array_slot) != null) {
        // Written, or omitted (undefined / symbol outside an array slot).
    } else if (values[1].isBigInt()) {
        return error.BigIntNotSerializable;
    } else if (object_ops.objectFromValue(values[1])) |object| {
        if (object.class_id == core.class.ids.raw_json) {
            values[2] = try object.getProperty(core.atom.ids.rawJSON);
            var raw_bytes = std.ArrayList(u8).empty;
            defer raw_bytes.deinit(ctx.runtime.nativeAllocator());
            try core.string.appendValueUtf8(ctx.runtime, &raw_bytes, values[2]);
            try buffer.appendSlice(ctx.runtime.nativeAllocator(), raw_bytes.items);
        } else if (call_runtime.isCallableValue(values[1])) {
            try buffer.appendSlice(ctx.runtime.nativeAllocator(), if (array_slot) "null" else "");
        } else if (object.class_id == core.class.ids.number) {
            values[3] = try value_ops.toPrimitiveForNumber(ctx, output, object_ops.objectFromValue(values[0]).?, values[1]);
            values[4] = try value_ops.toNumberValue(ctx.runtime, values[3]);
            try jsonAppendValue(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[4], array_slot, stack, options, depth, caller_function, caller_frame);
        } else if (object.class_id == core.class.ids.string) {
            values[5] = try string_ops.toStringForAnnexB(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], caller_function, caller_frame);
            try jsonAppendValue(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[5], array_slot, stack, options, depth, caller_function, caller_frame);
        } else if (object.class_id == core.class.ids.boolean) {
            values[3] = jsonPrimitiveWrapperValue(object) orelse core.JSValue.undefinedValue();
            try jsonAppendValue(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[3], array_slot, stack, options, depth, caller_function, caller_frame);
        } else if (object.class_id == core.class.ids.big_int) {
            values[3] = value_ops.primitiveWrapperStoredValue(values[1]) orelse return error.TypeError;
            try jsonAppendValue(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[3], array_slot, stack, options, depth, caller_function, caller_frame);
        } else if (try core.array.isArrayValue(values[1])) {
            try jsonAppendArray(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[1], stack, options, depth, caller_function, caller_frame);
        } else {
            try jsonAppendObject(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[1], stack, options, depth, caller_function, caller_frame);
        }
    } else {
        try buffer.appendSlice(ctx.runtime.nativeAllocator(), "null");
    }
}

fn jsonAppendArray(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    value: core.JSValue,
    stack: *std.ArrayList(core.JSValue),
    options: JsonStringifyVmOptions,
    depth: usize,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !void {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    if (jsonValueInStack(stack.items, values[1])) {
        _ = try exception_ops.throwTypeErrorMessage(ctx, object_ops.objectFromValue(values[0]).?, "circular reference");
        return;
    }
    try stack.append(ctx.runtime.nativeAllocator(), values[1]);
    defer _ = stack.pop();
    values[2] = try object_ops.getValueProperty(ctx, output, object_ops.objectFromValue(values[0]).?, values[1], core.atom.ids.length, caller_function, caller_frame);
    const length = try value_ops.toLengthIndex(ctx, output, object_ops.objectFromValue(values[0]).?, values[2]);
    // Every element serializes to at least one unit plus its separator: fail
    // fast rather than walk billions of holes toward an impossible string.
    if (length > core.string.max_length / 2) return error.StringTooLong;
    try buffer.append(ctx.runtime.nativeAllocator(), '[');
    for (0..length) |index| {
        try exception_ops.pollNativeLoop(ctx, global);
        try ensureJsonOutputFits(buffer);
        if (index != 0) try buffer.append(ctx.runtime.nativeAllocator(), ',');
        if (options.gap.len != 0) {
            try buffer.append(ctx.runtime.nativeAllocator(), '\n');
            try jsonAppendIndent(ctx.runtime, buffer, options.gap, depth + 1);
        }
        const child_key = try object_ops.propertyAtomFromLengthIndex(ctx.runtime, index);
        defer child_key.deinit(ctx.runtime);
        try jsonSerializeProperty(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[1], child_key.atom, true, stack, options, depth + 1, caller_function, caller_frame);
    }
    if (options.gap.len != 0 and length != 0) {
        try buffer.append(ctx.runtime.nativeAllocator(), '\n');
        try jsonAppendIndent(ctx.runtime, buffer, options.gap, depth);
    }
    try buffer.append(ctx.runtime.nativeAllocator(), ']');
}

fn jsonAppendObject(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    buffer: *std.ArrayList(u8),
    value: core.JSValue,
    stack: *std.ArrayList(core.JSValue),
    options: JsonStringifyVmOptions,
    depth: usize,
    caller_function: ?*const Bytecode,
    caller_frame: ?*Frame,
) !void {
    var values = [_]core.JSValue{ global.value(), value, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    if (jsonValueInStack(stack.items, values[1])) {
        _ = try exception_ops.throwTypeErrorMessage(ctx, object_ops.objectFromValue(values[0]).?, "circular reference");
        return;
    }
    try stack.append(ctx.runtime.nativeAllocator(), values[1]);
    defer _ = stack.pop();
    try buffer.append(ctx.runtime.nativeAllocator(), '{');
    const owned_keys: []core.Atom = if (!options.has_property_list) try object_ops.objectRestOwnKeys(ctx, output, object_ops.objectFromValue(values[0]).?, object_ops.objectFromValue(values[1]).?) else &.{};
    defer if (!options.has_property_list) core.Object.freeKeys(ctx.runtime, owned_keys);
    var key_roots = core.runtime.rootAtomList(&owned_keys);
    key_roots.activate(ctx.runtime);
    defer key_roots.deactivate(ctx.runtime);
    var enumerable_keys = std.ArrayList(core.Atom).empty;
    defer enumerable_keys.deinit(ctx.runtime.nativeAllocator());
    if (!options.has_property_list) {
        for (owned_keys) |key| {
            if (ctx.runtime.atoms.isPublicSymbol(key)) continue;
            const desc = try object_ops.objectRestOwnPropertyDescriptor(ctx, output, object_ops.objectFromValue(values[0]).?, object_ops.objectFromValue(values[1]).?, key) orelse continue;
            if (desc.enumerable == true) try enumerable_keys.append(ctx.runtime.nativeAllocator(), key);
        }
    }
    const keys = if (options.has_property_list) options.property_list else enumerable_keys.items;
    var emitted = false;
    // Both key sources hold string atoms only: `enumerable_keys` skipped
    // symbols above, and the property list interns ToString results.
    for (keys) |key| {
        try exception_ops.pollNativeLoop(ctx, global);
        try ensureJsonOutputFits(buffer);
        // The member is written in place and taken back if the value turns
        // out to be omitted; serializing into a separate buffer copied every
        // subtree once per enclosing object.
        const mark = buffer.items.len;
        if (emitted) try buffer.append(ctx.runtime.nativeAllocator(), ',');
        if (options.gap.len != 0) {
            try buffer.append(ctx.runtime.nativeAllocator(), '\n');
            try jsonAppendIndent(ctx.runtime, buffer, options.gap, depth + 1);
        }
        try appendJsonAtomName(ctx.runtime, buffer, key);
        try buffer.appendSlice(ctx.runtime.nativeAllocator(), if (options.gap.len == 0) ":" else ": ");
        const value_start = buffer.items.len;
        try jsonSerializeProperty(ctx, output, object_ops.objectFromValue(values[0]).?, buffer, values[1], key, false, stack, options, depth + 1, caller_function, caller_frame);
        if (buffer.items.len == value_start) {
            buffer.shrinkRetainingCapacity(mark);
            continue;
        }
        emitted = true;
    }
    if (options.gap.len != 0 and emitted) {
        try buffer.append(ctx.runtime.nativeAllocator(), '\n');
        try jsonAppendIndent(ctx.runtime, buffer, options.gap, depth);
    }
    try buffer.append(ctx.runtime.nativeAllocator(), '}');
}

/// Unwrap a Number/String/Boolean/BigInt/Symbol wrapper's stored primitive;
/// null for any other class (and for a wrapper with no stored data). Used by
/// the JSON.parse input snapshot and the Boolean wrapper arm of JSON.stringify.
fn jsonPrimitiveWrapperValue(object: *core.Object) ?core.JSValue {
    return switch (object.class_id) {
        core.class.ids.string,
        core.class.ids.number,
        core.class.ids.boolean,
        core.class.ids.big_int,
        core.class.ids.symbol,
        => object.objectData(),
        else => null,
    };
}

/// The output is UTF-8 and becomes a string of at most `max_length` UTF-16
/// units, at most three bytes each: past three times that, it cannot fit.
/// Checked per element, so an oversized result fails while the buffer is
/// still bounded instead of after it has grown without limit.
fn ensureJsonOutputFits(buffer: *const std.ArrayList(u8)) error{StringTooLong}!void {
    if (buffer.items.len / 3 > core.string.max_length) return error.StringTooLong;
}

fn jsonValueInStack(items: []const core.JSValue, value: core.JSValue) bool {
    for (items) |item| {
        if (item.bits == value.bits) return true;
    }
    return false;
}

fn jsonObjectInStack(items: []const *core.Object, object: *core.Object) bool {
    for (items) |item| {
        if (item == object) return true;
    }
    return false;
}

fn jsonAppendIndent(rt: *core.JSRuntime, buffer: *std.ArrayList(u8), gap: []const u8, depth: usize) !void {
    var index: usize = 0;
    while (index < depth) : (index += 1) try buffer.appendSlice(rt.nativeAllocator(), gap);
}

// TGC S3-d: allocation-point majors while the parse-record tree is being
// built. The tree is native memory on the general allocator, which the
// conservative pass does not walk; the padding tail in the source below is
// what pushes the shadowed value out of the stack slots and registers that
// pass DOES walk.
const S3DupKeyMajorProbe = struct {
    rt: *core.JSRuntime,
    active: bool = false,
    majors: usize = 0,

    fn trigger(context: ?*anyopaque, size: usize) void {
        _ = size;
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (!self.active) return;
        const before = self.rt.gc.block_heap.mark_epoch;
        _ = self.rt.collectFull() catch {};
        if (self.rt.gc.block_heap.mark_epoch != before) self.majors += 1;
    }
};

test "TGC S3-d: a duplicate JSON key's shadowed record value survives majors taken mid-parse" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    // The record keeps every occurrence of a duplicate key. The SHADOWED
    // first one's value is overwritten on the object by the second, so from
    // then to the end of the parse its only holder is the native `entries`
    // list, and the parse keeps allocating (source spans, key atoms, list
    // growth).
    const source = "{\"zjsS3DupKey\":{\"zjsS3DupInner\":\"zjsS3DupPayload\"},\"zjsS3DupKey\":1," ++
        "\"zjsS3DupPadA\":[[[[[[[[1,2,3,4],5],6],7],8],9],10],11]," ++
        "\"zjsS3DupPadB\":{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"f\":\"gggggggggggggggg\"}}}}}}," ++
        "\"zjsS3DupPadC\":[\"hhhhhhhhhhhhhhhh\",\"iiiiiiiiiiiiiiii\",\"jjjjjjjjjjjjjjjj\"]}";
    var text = (try core.string.String.createAscii(rt, source)).value();
    var text_roots = core.runtime.rootValues(.{&text});
    text_roots.activate(rt);
    defer text_roots.deactivate(rt);

    var probe = S3DupKeyMajorProbe{ .rt = rt };
    const saved_fn = rt.gc.heap_budget.installProbe(.{ .run = S3DupKeyMajorProbe.trigger, .context = &probe });
    defer rt.gc.heap_budget.restoreProbe(saved_fn);

    probe.active = true;
    var parse_result = parseWithRecord(rt, null, text) catch |err| {
        probe.active = false;
        return err;
    };
    probe.active = false;
    defer parse_result.deinit(rt);

    var parsed = parse_result.value;
    var parsed_roots = core.runtime.rootValues(.{&parsed});
    parsed_roots.activate(rt);
    defer parsed_roots.deactivate(rt);

    // Guard against a vacuous pass: the window has to have been crossed.
    try std.testing.expect(probe.majors > 0);

    var key = try rt.internAtom("zjsS3DupKey");
    var inner = try rt.internAtom("zjsS3DupInner");
    var key_roots = core.runtime.rootAtoms(.{ &key, &inner });
    key_roots.activate(rt);
    defer key_roots.deactivate(rt);

    // The last occurrence won as the property value...
    const parsed_object = object_ops.objectFromValue(parsed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i32, 1), (try parsed_object.getProperty(key)).as(.int));

    // ...while the record still holds the first, and that object is still
    // live enough to read its own property back.
    const shadowed_record = for (parse_result.record.object.entries) |*entry| {
        if (entry.atom == key) break &entry.record;
    } else return error.TestUnexpectedResult;
    const shadowed_object = object_ops.objectFromValue(shadowed_record.recordValue()) orelse
        return error.TestUnexpectedResult;
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try core.string.appendValueUtf8(rt, &bytes, try shadowed_object.getProperty(inner));
    try std.testing.expectEqualStrings("zjsS3DupPayload", bytes.items);
}

test "a reviver record's sole-held value survives the minors that skip the frozen record" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var text = (try core.string.String.createAscii(rt, "{\"zjsFrozenA\":{\"zjsFrozenInner\":\"zjsFrozenPayload\"},\"zjsFrozenB\":2}")).value();
    var text_roots = core.runtime.rootValues(.{&text});
    text_roots.activate(rt);
    defer text_roots.deactivate(rt);

    var record_roots = JsonRecordRoots{ .runtime = rt };
    try record_roots.activate();
    defer record_roots.deactivate();
    var parse_result = try parseWithRecord(rt, null, text);
    record_roots.frozen_at = rt.gc.young_set_retirements;
    record_roots.record = &parse_result.record;
    defer {
        record_roots.record = null;
        parse_result.deinit(rt);
    }
    var parsed = parse_result.value;
    var parsed_roots = core.runtime.rootValues(.{&parsed});
    parsed_roots.activate(rt);
    defer parsed_roots.deactivate(rt);

    var key = try rt.internAtom("zjsFrozenA");
    var inner = try rt.internAtom("zjsFrozenInner");
    var key_roots = core.runtime.rootAtoms(.{ &key, &inner });
    key_roots.activate(rt);
    defer key_roots.deactivate(rt);
    // From here the record is the object's only holder, and it is still young.
    try std.testing.expect(try object_ops.objectFromValue(parsed).?.deleteProperty(rt, key));

    // The first minor still walks the record (no retirement since the
    // freeze) and promotes the object; the later ones skip the walk.
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(rt.gc.young_set_retirements != record_roots.frozen_at);
    for (0..3) |_| {
        for (0..64) |_| _ = try core.Object.create(rt, core.class.ids.object, null);
        _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    }
    _ = try rt.collectFull();
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);

    const held = object_ops.objectFromValue(parse_result.record.object.entries[0].record.recordValue()) orelse
        return error.TestUnexpectedResult;
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(rt.nativeAllocator());
    try core.string.appendValueUtf8(rt, &bytes, try held.getProperty(inner));
    try std.testing.expectEqualStrings("zjsFrozenPayload", bytes.items);
}
