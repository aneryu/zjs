//! Core native-builtin identities and function-object creation.
//!
//! Encoded builtin domains are stable dispatch metadata shared with exec, not
//! VM state.
//! QuickJS map: `JSFunctionBytecode` and function object data around
//! quickjs.c. Higher layers may consume this core module; it may not
//! import parser/exec/runtime/binding.

const atom = @import("atom.zig");
const property = @import("property.zig");
const shape = @import("shape.zig");
const JSValue = @import("value.zig").JSValue;
const Object = @import("object.zig").Object;
const Descriptor = @import("descriptor.zig").Descriptor;
const string = @import("string.zig");
const runtime = @import("../runtime.zig");
const JSRuntime = runtime.JSRuntime;
const RealmContext = @import("context.zig").RealmContext;
const class = @import("class.zig");
const std = @import("std");

pub const NativeBuiltinDomain = enum(i32) {
    math = 1,
    number = 2,
    string = 3,
    date = 4,
    array = 5,
    regexp = 6,
    collection = 7,
    buffer = 8,
    uri = 9,
    /// WeakRef.prototype / FinalizationRegistry.prototype. qjs declares these
    /// as their own function lists (`js_weakref_proto_funcs` quickjs.c,
    /// `js_finrec_proto_funcs` quickjs.c) rather than folding them into
    /// the Map/Set lists, so they get their own id namespace here too.
    weak_ref = 10,
    json = 11,
    atomics = 12,
    reflect = 13,
    object = 14,
    primitive = 15,
    function = 16,
    error_object = 17,
    iterator = 18,
    engine_helper = 19,
    promise = 20,
    disposable = 21,
};

/// Method ids for the `.engine_helper` native-builtin domain: engine-internal
/// helpers without a spec namespace of their own (the shared
/// `[Symbol.species]` getter and the V8-style CallSite methods).
pub const EngineHelperMethod = enum(u32) {
    // Retired bundled-host ids (btoa, atob, queueMicrotask, gc, navigator,
    // DOMException now live in `src/host/`). Preserve the numbering.
    btoa = 1,
    atob = 2,
    queue_microtask = 3,
    gc = 4,
    navigator_user_agent_get = 5,
    dom_exception_ctor_call = 6,
    // Live engine-internal ids.
    species_getter = 7,
    callsite_get_function = 8,
    callsite_get_function_name = 9,
    callsite_get_file_name = 10,
    callsite_get_line_number = 11,
    callsite_get_column_number = 12,
    callsite_is_native = 13,
};

pub const NativeBuiltinRef = struct {
    domain: NativeBuiltinDomain,
    id: u32,
};

/// One native builtin addressed by domain and per-domain id, in the 32-bit
/// form the function payload and the method tables store: the id in the low
/// ten bits, the domain code above it, all-zero for "no builtin".  Storage
/// stays an `i32` (`Object.nativeFunctionId`); this is the layout of it.
pub const NativeBuiltinId = packed struct(i32) {
    id: u10 = 0,
    domain: u22 = 0,

    pub const none: NativeBuiltinId = .{};

    pub fn init(domain: NativeBuiltinDomain, id: u32) NativeBuiltinId {
        std.debug.assert(id != 0 and id <= std.math.maxInt(u10));
        return .{ .id = @intCast(id), .domain = @intCast(@backingInt(domain)) };
    }

    pub fn fromRaw(encoded: i32) NativeBuiltinId {
        return @bitCast(encoded);
    }

    pub fn raw(self: NativeBuiltinId) i32 {
        return @bitCast(self);
    }

    /// Null for the zero id and for any domain code the enum does not name
    /// (which covers every negative raw value: its sign bit lands in
    /// `domain`).
    pub fn decode(self: NativeBuiltinId) ?NativeBuiltinRef {
        if (self.id == 0) return null;
        const domain = domainFromCode(self.domain) orelse return null;
        return .{ .domain = domain, .id = self.id };
    }

    /// The domain codes are contiguous, so membership is one range check
    /// (`std.enums.fromInt` would expand to a 21-way jump table on the
    /// property-fast-path callers).
    fn domainFromCode(code: u22) ?NativeBuiltinDomain {
        const domains = comptime std.enums.values(NativeBuiltinDomain);
        const first = comptime @backingInt(domains[0]);
        const last = comptime @backingInt(domains[domains.len - 1]);
        comptime std.debug.assert(last - first + 1 == domains.len);
        if (code < first or code > last) return null;
        return @fromBackingInt(@intCast(code));
    }
};

pub fn nativeBuiltinId(domain: NativeBuiltinDomain, id: u32) i32 {
    return NativeBuiltinId.init(domain, id).raw();
}

pub fn decodeNativeBuiltinId(encoded: i32) ?NativeBuiltinRef {
    return NativeBuiltinId.fromRaw(encoded).decode();
}

test "native builtin ids round-trip and reject the zero id, unknown domains and negatives" {
    const encoded = nativeBuiltinId(.regexp, 17);
    try std.testing.expectEqual(@as(i32, 6 * 1024 + 17), encoded);
    const ref = decodeNativeBuiltinId(encoded).?;
    try std.testing.expectEqual(NativeBuiltinDomain.regexp, ref.domain);
    try std.testing.expectEqual(@as(u32, 17), ref.id);
    try std.testing.expectEqual(@as(?NativeBuiltinRef, null), decodeNativeBuiltinId(0));
    try std.testing.expectEqual(@as(?NativeBuiltinRef, null), decodeNativeBuiltinId(6 * 1024));
    try std.testing.expectEqual(@as(?NativeBuiltinRef, null), decodeNativeBuiltinId(22 * 1024 + 1));
    try std.testing.expectEqual(@as(?NativeBuiltinRef, null), decodeNativeBuiltinId(-5));
    try std.testing.expectEqual(@as(?NativeBuiltinRef, null), decodeNativeBuiltinId(std.math.minInt(i32)));
}

fn isAsciiBuiltinName(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

fn nativeMetadataShape(rt: *JSRuntime, prototype: ?*Object, capacity: usize) !*shape.Shape {
    const flags = comptime property.Flags.data(.{ .configurable = true }).bits();
    const properties = [_]shape.InitialProperty{
        .{ .atom_id = atom.ids.length, .flags = flags },
        .{ .atom_id = atom.ids.name, .flags = flags },
    };
    if (capacity == properties.len)
        return rt.shapes.sharedShapeFor(rt, .native_closure, prototype, &properties);
    return rt.shapes.sharedShapeWithProperties(rt, prototype, &properties, capacity - properties.len);
}

/// Construct a C_FUNCTION with its construction Realm and Function.prototype.
pub fn nativeFunction(realm: *RealmContext, name: []const u8, length: i32) !JSValue {
    const function_proto = realm.cached_function_proto orelse return error.InvalidBuiltinRegistry;
    return nativeFunctionWithPrototypeAndCapacity(realm, function_proto, name, length, 2);
}

/// Construct a true C function with its final `[[Prototype]]` and RealmRef in
/// place before returning the function. Bootstrap uses the explicit
/// prototype form because Function.prototype itself must initially inherit
/// from Object.prototype; ordinary post-bootstrap producers pass the realm's
/// Function.prototype.
pub fn nativeFunctionWithPrototypeAndCapacity(
    realm: *RealmContext,
    prototype: ?*Object,
    name: []const u8,
    length: i32,
    capacity: usize,
) !JSValue {
    std.debug.assert(capacity >= 2);
    return nativeFunctionWithClass(realm.runtime, class.ids.c_function, realm, prototype, name, length, capacity);
}

/// Create the function with its two configurable own data properties already
/// in enumeration order. Keep the function rooted while allocating its name
/// and interning its dispatch atom, including heap-limit collection retries.
fn nativeFunctionWithClass(
    rt: *JSRuntime,
    comptime class_id: class.ClassId,
    realm: ?*RealmContext,
    prototype: ?*Object,
    name: []const u8,
    length: i32,
    capacity: usize,
) !JSValue {
    const entries = [_]property.Entry{
        .{ .slot = .{ .data = JSValue.int32(length) } },
        .{ .slot = .{ .data = JSValue.undefinedValue() } },
    };
    var values = [_]JSValue{if (prototype) |object| object.value() else JSValue.nullValue()};
    const slots: []JSValue = &values;
    var roots = runtime.ValueRootFrame{
        .slices = &.{.{ .mutable = &slots }},
        .headers = if (realm) |r| &.{.{ .header = &r.header }} else &.{},
    };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const layout = try nativeMetadataShape(rt, if (values[0].is(.object)) Object.fromHeader(values[0].refHeader().?) else null, capacity);
    const function_object = try Object.createFromShape(rt, class_id, layout, &entries);
    if (realm) |r| function_object.setNativeFunctionRealm(r);
    values[0] = function_object.value();

    const dispatch_atom = try rt.internAtom(name);
    Object.fromHeader(values[0].refHeader().?).nativeDispatchNameSlot().* = dispatch_atom;
    // Dynamic names reuse the atom's weak string cache. When constructing
    // additional realms, reuse the Runtime's canonical predefined strings
    // as well. A single realm avoids allocating their cache groups.
    const name_string = if (name.len == 0)
        try rt.emptyString()
    else if (!dispatch_atom.isTaggedInt() and (!dispatch_atom.isConst() or rt.contexts.constructingAdditionalRealm()))
        try string.String.createAtomBacked(rt, dispatch_atom)
    else if (isAsciiBuiltinName(name))
        try string.String.createAscii(rt, name)
    else
        try string.String.createUtf8(rt, name);
    const owner = Object.fromHeader(values[0].refHeader().?);
    std.debug.assert(owner.shape_ref.props()[1].atom_id == atom.ids.name);
    owner.propertyEntry(1).slot.data = name_string.value();
    rt.gc.generationalBarrierValue(owner.gcHeader(), name_string.value());

    return values[0];
}

/// Construct a C_FUNCTION_DATA-style callable with the construction realm's
/// final Function.prototype, but without retaining that realm. Its callback
/// still executes in the caller realm; the prototype only fixes the function
/// object's construction-time surface and allocation topology.
pub fn nativeDataFunctionWithPrototype(
    rt: *JSRuntime,
    prototype: ?*Object,
    name: []const u8,
    length: i32,
) !JSValue {
    return nativeFunctionWithClass(rt, class.ids.c_function_data, null, prototype, name, length, 2);
}

test "native function names share a dynamic atom body across realms" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try RealmContext.create(rt, .{});
    defer realm.destroy();
    const other = try RealmContext.create(rt, .{});
    defer other.destroy();
    const name = "get 埋め込み";
    var a = try nativeFunctionWithPrototypeAndCapacity(realm, null, name, 0, 2);
    var b = JSValue.undefinedValue();
    var roots = runtime.rootValues(.{ &a, &b });
    roots.activate(rt);
    defer roots.deactivate(rt);
    b = try nativeFunctionWithPrototypeAndCapacity(other, null, name, 1, 2);
    const first = Object.fromHeader(a.refHeader().?);
    const second = Object.fromHeader(b.refHeader().?);
    try std.testing.expectEqual(first.getOwnDataPropertyValue(atom.ids.name).?, second.getOwnDataPropertyValue(atom.ids.name).?);
    try std.testing.expect(try first.deleteProperty(rt, atom.ids.name));
    try std.testing.expect(second.hasOwnProperty(atom.ids.name));
    try std.testing.expectEqual(other, second.nativeFunctionRealm().?);
}

test "native metadata shapes keep property order, capacity and independent values" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try RealmContext.create(rt, .{});
    defer realm.destroy();
    var first_value = try nativeFunctionWithPrototypeAndCapacity(realm, null, "測試", 3, 8);
    var first_root = runtime.rootValues(.{&first_value});
    first_root.activate(rt);
    defer first_root.deactivate(rt);
    var second_value = try nativeFunctionWithPrototypeAndCapacity(realm, null, "other", 1, 8);
    var second_root = runtime.rootValues(.{&second_value});
    second_root.activate(rt);
    defer second_root.deactivate(rt);
    const first = Object.fromHeader(first_value.refHeader().?);
    const second = Object.fromHeader(second_value.refHeader().?);
    try std.testing.expectEqual(first.shape_ref, second.shape_ref);
    try std.testing.expect(first.shape_ref.prop_size >= 8);
    try std.testing.expectEqual(@as(?usize, 0), first.findProperty(atom.ids.length));
    try std.testing.expectEqual(@as(?usize, 1), first.findProperty(atom.ids.name));
    for (0..2) |i| try std.testing.expectEqual(property.Flags.data(.{ .configurable = true }).bits(), first.propFlagsAt(i).bits());
    try std.testing.expectEqual(@as(?i32, 3), first.getOwnDataPropertyValue(atom.ids.length).?.as(.int));
    try std.testing.expectEqual(@as(?i32, 1), second.getOwnDataPropertyValue(atom.ids.length).?.as(.int));
    try std.testing.expectEqualStrings("測試", rt.atoms.name(first.nativeDispatchName()).?);
    const expected = try string.String.createUtf8(rt, "測試");
    try std.testing.expectEqual(@as(?i32, 0), string.compareStringValues(first.getOwnDataPropertyValue(atom.ids.name).?, expected.value()));
    try std.testing.expect(try first.deleteProperty(rt, atom.ids.name));
    try std.testing.expect(second.hasOwnProperty(atom.ids.name));
    try std.testing.expectEqual(realm, second.nativeFunctionRealm().?);
}

/// A nameless C_FUNCTION_DATA callable (`name` is the empty string) born in
/// the shared `{length, name}` layout: one object allocation with both
/// metadata values in place, instead of an empty function plus two property
/// definitions. The layout is the one those two definitions produce.
pub fn nativeClosureWithPrototype(rt: *JSRuntime, prototype: *Object, length: i32) !JSValue {
    const empty_name = try rt.emptyString();
    const closure_shape = try nativeMetadataShape(rt, prototype, 2);
    const entries = [_]property.Entry{
        .{ .slot = .{ .data = JSValue.int32(length) } },
        .{ .slot = .{ .data = empty_name.value() } },
    };
    const function_object = try Object.createNativeDataClosureFromShape(rt, closure_shape, &entries);
    function_object.nativeDispatchNameSlot().* = comptime atom.predefinedId("", .string).?;
    return function_object.value();
}

pub fn nativeFunctionForGlobal(rt: *JSRuntime, global: *Object, name: []const u8, length: i32) !JSValue {
    const realm = rt.contexts.forGlobal(global, .include_constructing) orelse return error.InvalidBuiltinRegistry;
    const function_proto = realm.cached_function_proto orelse return error.InvalidBuiltinRegistry;
    return nativeFunctionWithPrototypeAndCapacity(realm, function_proto, name, length, 2);
}

/// Creates a fresh native function named `name`/arity `length` and installs it
/// as a `writable: true, enumerable: false, configurable: true` own data
/// property on `target` under the same key. This is the lazy method-install
/// primitive used when a Promise object is constructed without a shared
/// prototype (so `then`/`catch` must be materialized directly on the
/// instance). It depends only on core ops (`nativeDataFunctionWithPrototype` +
/// descriptor install), so engine-core callers may use it without reaching
/// into builtins. The C_FUNCTION_DATA callback retains caller-realm execution
/// semantics, while its construction-time object surface uses the supplied
/// realm's final Function.prototype. Returns the installed method so the
/// caller can write `nativeFunctionIdSlot` without a second Get.
pub fn defineNativeMethod(realm: *RealmContext, target: *Object, name: []const u8, length: i32) !JSValue {
    const rt = realm.runtime;
    var values = [_]JSValue{ target.value(), JSValue.undefinedValue() };
    const slots: []JSValue = &values;
    const slices = [_]runtime.ValueRootSlice{.{ .mutable = &slots }};
    const headers = [_]runtime.HeaderRootValue{.{ .header = &realm.header }};
    var roots = runtime.ValueRootFrame{ .slices = &slices, .headers = &headers };
    roots.activate(rt);
    defer roots.deactivate(rt);
    const function_proto = realm.cached_function_proto orelse return error.InvalidBuiltinRegistry;
    values[1] = try nativeDataFunctionWithPrototype(rt, function_proto, name, length);
    try defineMethodData(rt, Object.fromHeader(values[0].refHeader().?), name, values[1], true, false, true);
    return values[1];
}

fn defineMethodData(
    rt: *JSRuntime,
    target: *Object,
    name: []const u8,
    value: JSValue,
    writable: bool,
    enumerable: bool,
    configurable: bool,
) !void {
    var values = [_]JSValue{ target.value(), value };
    const slots: []JSValue = &values;
    const slices = [_]runtime.ValueRootSlice{.{ .mutable = &slots }};
    var root_frame = runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const key = try rt.internAtom(name);
    // TGC S3 §4 class B: `defineOwnProperty` allocates (shape transition), so
    // the bare id has to be a root for the whole window.
    var key_roots = runtime.rootAtoms(.{&key});
    key_roots.activate(rt);
    defer key_roots.deactivate(rt);
    try Object.fromHeader(values[0].refHeader().?).defineOwnProperty(rt, key, Descriptor.data(values[1], .{ .writable = writable, .enumerable = enumerable, .configurable = configurable }));
}
