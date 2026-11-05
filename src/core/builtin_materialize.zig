//! Creates values for lazy builtin properties in their construction Realm.
//! The object owns slot validation, shape preparation, and publication; these
//! builders return an unpublished value and root intermediates across calls.

const atom = @import("atom.zig");
const class = @import("class.zig");
const context_mod = @import("context.zig");
const descriptor = @import("descriptor.zig");
const engine_services = @import("../engine_services.zig");
const function = @import("function.zig");
const Object = @import("object.zig").Object;
const objectFromValue = @import("value_semantics.zig").objectFromValue;
const property = @import("property.zig");
const runtime_mod = @import("../runtime.zig");
const JSRuntime = runtime_mod.JSRuntime;
const JSValue = @import("value.zig").JSValue;
const string = @import("string.zig");
const PropertyReadError = @import("errors.zig").RuntimeError;

pub fn materializePropAutoInit(realm: *context_mod.RealmContext, info: *const property.AutoInit) PropertyReadError!JSValue {
    if (info.materialize_host) |materialize| return materialize(&realm.header);
    if (info.kind == .math_namespace or
        info.kind == .json_namespace or
        info.kind == .reflect_namespace or
        info.kind == .atomics_namespace)
    {
        return materializeBuiltinNamespaceAutoInit(realm, info);
    }
    if (info.kind == .array_unscopables) return materializeArrayUnscopablesAutoInit(realm.runtime);
    if (info.kind == .string_constant) return materializeStringConstantAutoInit(realm.runtime, info);
    if (info.kind == .empty_array) return materializeEmptyArrayAutoInit(realm);
    if (info.host_function_kind != 0) return materializeHostFunctionAutoInit(realm, info);
    return materializeNativeFunctionAutoInit(realm, info);
}

fn materializeStringConstantAutoInit(rt: *JSRuntime, info: *const property.AutoInit) !JSValue {
    if (info.name.len == 0) {
        const cached = try rt.emptyString();
        return cached.value();
    }
    const created = try string.String.createAscii(rt, info.name);
    return created.value();
}

fn materializeEmptyArrayAutoInit(realm: *context_mod.RealmContext) !JSValue {
    const array_proto_value = try arrayPrototypeValueForAutoInit(realm);
    const object = try Object.createArray(realm.runtime, objectFromValue(array_proto_value));
    return object.value();
}

fn materializeNativeFunctionAutoInit(realm: *context_mod.RealmContext, info: *const property.AutoInit) !JSValue {
    const function_proto = realm.cached_function_proto orelse return error.InvalidBuiltinRegistry;
    const materialized = try function.nativeFunctionWithPrototypeAndCapacity(realm, function_proto, info.name, info.length, 2);
    // Preparation can allocate and invoke a host hook with a by-value
    // function argument. It is not reachable from the placeholder yet.
    const values = [_]JSValue{materialized};
    const slices = [_]runtime_mod.ValueRootSlice{.{ .borrowed = &values }};
    var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
    roots.activate(realm.runtime);
    defer roots.deactivate(realm.runtime);
    try prepareAutoInitNativeFunction(realm.runtime, info, materialized);
    return materialized;
}

fn prepareAutoInitNativeFunction(
    rt: *JSRuntime,
    info: *const property.AutoInit,
    function_value: JSValue,
) PropertyReadError!void {
    if (info.native_builtin_id != 0) {
        if (function_value.refHeader()) |header| {
            const obj = Object.fromHeader(header);
            obj.setNativeBuiltinIdAndRecord(info.native_builtin_id);
        }
    }
    try applyAutoInitFunctionMarkers(rt, function_value, info);
    if (info.prepare_native_function) |prepare| {
        try prepare(rt, info, function_value);
    }
    // The constructor receives Function.prototype and the RealmRef before
    // metadata publication; there is no post-construction repair phase.
}

fn materializeArrayUnscopablesAutoInit(rt: *JSRuntime) !JSValue {
    var values = [_]JSValue{JSValue.undefinedValue()};
    const slots: []JSValue = &values;
    const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    values[0] = (try Object.create(rt, class.ids.object, null)).value();
    // qjs js_array_unscopables (order incl. "at"; spec 23.1.3.41).
    const names = [_][]const u8{
        "at",
        "copyWithin",
        "entries",
        "fill",
        "find",
        "findIndex",
        "findLast",
        "findLastIndex",
        "flat",
        "flatMap",
        "includes",
        "keys",
        "toReversed",
        "toSorted",
        "toSpliced",
        "values",
    };
    for (names) |name| {
        const key = try rt.internAtom(name);
        // TGC S3 §4 class B: the define below allocates.
        var key_roots = runtime_mod.rootAtoms(.{&key});
        key_roots.activate(rt);
        defer key_roots.deactivate(rt);
        try Object.fromHeader(values[0].refHeader().?).defineOwnPropertyAssumingNew(
            rt,
            key,
            descriptor.Descriptor.data(JSValue.boolean(true), .all),
        );
    }
    return values[0];
}

fn applyAutoInitFunctionMarkers(rt: *JSRuntime, function_value: JSValue, info: *const property.AutoInit) !void {
    if (info.collection_method_owner_class == class.invalid_class_id) return;
    const function_object = try Object.expect(function_value);
    if (!try function_object.addCollectionMethodOwnerClass(rt, info.collection_method_owner_class)) return error.InvalidBuiltinRegistry;
}

fn materializeHostFunctionAutoInit(realm: *context_mod.RealmContext, info: *const property.AutoInit) !JSValue {
    const rt = realm.runtime;
    if (realm.global == null) return error.InvalidBuiltinRegistry;
    const function_proto = realm.cached_function_proto orelse return error.InvalidBuiltinRegistry;
    const function_capacity: usize = 2 + if (info.host_function_prototype) @as(usize, 1) else 0;
    var values = [_]JSValue{ JSValue.undefinedValue(), JSValue.undefinedValue(), JSValue.undefinedValue() };
    const slots: []JSValue = &values;
    const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    values[0] = try function.nativeFunctionWithPrototypeAndCapacity(realm, function_proto, info.name, info.length, function_capacity);
    const function_object = try Object.expect(values[0]);
    function_object.hostFunctionKindSlot().* = info.host_function_kind;
    if (info.native_entry) |entry| function_object.installNativeEntry(entry);
    if (info.host_function_prototype) {
        values[1] = try objectPrototypeValueForAutoInit(realm);
        values[2] = (try Object.createWithOwnPropertyCapacity(rt, class.ids.object, objectFromValue(values[1]), 0)).value();
        const prototype_key = atom.ids.prototype;
        try Object.fromHeader(values[0].refHeader().?).defineOwnPropertyAssumingNew(rt, prototype_key, descriptor.Descriptor.data(values[2], .all));
    }

    return values[0];
}

fn materializeBuiltinNamespaceAutoInit(realm: *context_mod.RealmContext, info: *const property.AutoInit) PropertyReadError!JSValue {
    const global = realm.global orelse return error.InvalidBuiltinRegistry;
    return engine_services.materializeBuiltinNamespace(realm.runtime, global, info.kind) catch |err| return @errorCast(err);
}

/// Return the realm's Object.prototype as a plain traced value.
///
/// Both branches -- the cached intrinsic and the visible-constructor
/// fallback (which is observable and may produce a fresh object) -- return
/// a borrowed value; the caller must keep it rooted across any following
/// allocation rather than relying on an ownership transfer.
fn objectPrototypeValueForAutoInit(realm: *context_mod.RealmContext) !JSValue {
    const rt = realm.runtime;
    const global = realm.global orelse return error.InvalidBuiltinRegistry;
    if (global.cachedRealmValue(rt, .object_prototype)) |stored| {
        if (stored.is(.object)) return stored;
    }
    const object_ctor_value = try global.getProperty(atom.predefinedId("Object", .string).?);
    if (!object_ctor_value.is(.object)) return error.InvalidBuiltinRegistry;
    const prototype_value = try objectFromValue(object_ctor_value).?.getProperty(atom.ids.prototype);
    if (prototype_value.is(.object)) return prototype_value;
    return JSValue.nullValue();
}

/// Materialize a lazy `function.prototype` placeholder (qjs
/// `js_instantiate_prototype`, quickjs.c). `self` is the owner
/// function object; the prototype's [[Prototype]] is the function's realm
/// `Object.prototype`, and `constructor` points back at `self`
/// (writable, non-enumerable, configurable) — installed only here, so the
/// `func <-> prototype.constructor` cycle forms lazily, never for a
/// function whose `.prototype` is never observed.
pub fn materializeFunctionPrototypeAutoInit(self: *Object, realm: *context_mod.RealmContext) !JSValue {
    const rt = realm.runtime;
    var values = [_]JSValue{JSValue.undefinedValue()};
    const slots: []JSValue = &values;
    const slices = [_]runtime_mod.ValueRootSlice{.{ .mutable = &slots }};
    var roots = runtime_mod.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    // The materialization transaction borrows self at a stable address.
    // Partial results belong to GC on failure, including after relocation.
    values[0] = try objectPrototypeValueForAutoInit(realm);
    values[0] = (try Object.create(rt, class.ids.object, objectFromValue(values[0]))).value();
    try Object.fromHeader(values[0].refHeader().?).defineOwnProperty(rt, atom.ids.constructor, descriptor.Descriptor.data(self.value(), .method));
    return values[0];
}

fn arrayPrototypeValueForAutoInit(realm: *context_mod.RealmContext) !JSValue {
    const rt = realm.runtime;
    const global = realm.global orelse return error.InvalidBuiltinRegistry;
    if (global.cachedRealmValue(rt, .array_prototype)) |stored| {
        if (stored.is(.object)) return stored;
    }
    const array_key = atom.predefinedId("Array", .string) orelse return error.InvalidBuiltinRegistry;
    const array_ctor_value = try global.getProperty(array_key);
    if (!array_ctor_value.is(.object)) return error.InvalidBuiltinRegistry;
    const prototype_value = try objectFromValue(array_ctor_value).?.getProperty(atom.ids.prototype);
    if (prototype_value.is(.object)) return prototype_value;
    return JSValue.nullValue();
}
