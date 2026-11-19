//! Reflect.* and Proxy.revocable implementations: the reflective surface of the exec call machinery.

const core = @import("../core/root.zig");
const exception_ops = @import("exception_ops.zig");
const frame_mod = @import("frame.zig");
const bytecode = @import("../bytecode.zig");
const std = @import("std");

const array_ops = @import("array_ops.zig");
const builtin_dispatch = @import("builtin_dispatch.zig");
const call = @import("call.zig");
const call_runtime = @import("call_runtime.zig");
const object_ops = @import("object_ops.zig");
const vm_property = @import("vm_property.zig");
const property_ops = @import("property_ops.zig");
const value_ops = @import("value_ops.zig");

const HostError = exception_ops.HostError;

// Core-owned id enum, re-exported for the registration data below.
pub const StaticMethod = core.host_function.builtin_method_ids.reflect.StaticMethod;

// Shared exec helpers.
const defineObjectProperty = call.defineObjectProperty;
const expectObjectArg = core.value_semantics.expectObject;
const functionPrototypeFromGlobal = object_ops.functionPrototypeFromGlobal;
const thisObject = call.thisObject;

fn proxyRevocable(ctx: *core.JSContext, global: ?*core.Object, args: []const core.JSValue) !core.JSValue {
    const rt = ctx.runtime;
    if (args.len < 2) return error.NotAnObject;
    const realm_global = global orelse return error.TypeError;
    var rooted_args_buffer = try core.runtime.ValueRootBuffer.initCopy(rt, args);
    defer rooted_args_buffer.deinit();
    const rooted_args = rooted_args_buffer.values();

    _ = try expectObjectArg(rooted_args[0]);
    _ = try expectObjectArg(rooted_args[1]);

    // §28.2.2.1 step 4: OrdinaryObjectCreate(%Object.prototype%).
    const object = try core.Object.create(rt, core.class.ids.object, object_ops.objectPrototypeFromGlobal(rt, realm_global));
    errdefer core.Object.destroyFromHeader(rt, object.gcHeader());

    const proxy = try object_ops.createProxyObject(ctx, rooted_args[0], rooted_args[1]);
    var proxy_raw_owned = true;
    errdefer if (proxy_raw_owned) core.Object.destroyFromHeader(rt, proxy.gcHeader());
    try defineObjectProperty(rt, object, core.atom.ids.proxy, proxy.value());
    proxy_raw_owned = false;
    // QuickJS `js_proxy_revocable` uses JS_NewCFunctionData: the revoker is a
    // captured-data callable and therefore executes in its caller's realm.
    const function_proto = object_ops.functionPrototypeForRealm(ctx.runtime, realm_global) orelse return error.InvalidBuiltinRegistry;
    const revoke = try core.function.nativeDataFunctionWithPrototype(rt, function_proto, "", 0);
    const revoke_object = thisObject(revoke) orelse return error.TypeError;
    // Data carriers deliberately do not populate the true-C-function record
    // cache; dispatch decodes this stable id in the final caller-data arm.
    revoke_object.nativeFunctionIdSlot().* = core.function.nativeBuiltinId(.reflect, @intFromEnum(StaticMethod.proxy_revoke));
    try revoke_object.setOptionalValueSlot(rt, try revoke_object.functionProxyRevokeTargetSlot(rt), proxy.value());
    try defineObjectProperty(rt, object, core.atom.ids.revoke, revoke);
    return object.value();
}

/// Revoke closure for `Proxy.revocable`: clears the captured proxy's handler
/// so subsequent trap lookups throw. Mirrors QuickJS `js_proxy_revoke`. The
/// `.reflect` record handler (`reflectCall`) forwards the `proxy_revoke` id here.
fn revokeProxy(rt: *core.JSRuntime, function_object: *core.Object) !core.JSValue {
    const proxy_slot = try function_object.functionProxyRevokeTargetSlot(rt);
    const proxy_value = function_object.takeOptionalValueSlot(proxy_slot) orelse return core.JSValue.undefinedValue();
    const proxy = thisObject(proxy_value) orelse return core.JSValue.undefinedValue();
    proxy.clearOptionalValueSlot(rt, proxy.proxyHandlerSlot());
    return core.JSValue.undefinedValue();
}

fn reflectCallForNativeRecord(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    id: u32,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // Every Reflect method except apply/construct starts with "If target is
    // not an Object, throw a TypeError".
    switch (id) {
        @intFromEnum(StaticMethod.apply), @intFromEnum(StaticMethod.construct) => {},
        else => if (args.len == 0 or !args[0].is(.object))
            return exception_ops.throwTypeErrorMessage(ctx, global, "not an object"),
    }
    return switch (id) {
        @intFromEnum(StaticMethod.define_property) => (try object_ops.definePropertyWithKind(ctx, output, global, args, 2, caller_function, caller_frame)) orelse error.TypeError,
        @intFromEnum(StaticMethod.get_own_property_descriptor) => try object_ops.reflectGetOwnPropertyDescriptorCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.delete_property) => try object_ops.reflectDeletePropertyCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.get) => try reflectGetCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.get_prototype_of) => try object_ops.reflectGetPrototypeOfCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.set) => try reflectSetCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.set_prototype_of) => try object_ops.reflectSetPrototypeOfCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.is_extensible) => try reflectIsExtensibleCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.prevent_extensions) => try reflectPreventExtensionsCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.has) => try reflectHasCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.own_keys) => try reflectOwnKeysCall(ctx, output, global, args),
        @intFromEnum(StaticMethod.construct) => try reflectConstructCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(StaticMethod.apply) => try reflectApplyCall(ctx, output, global, args, caller_function, caller_frame),
        else => error.TypeError,
    };
}

fn reflectSetCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const set_value = value_ops.argOrUndefined(args, 2);
    const object = try property_ops.expectObject(args[0]);
    const key_value = value_ops.argOrUndefined(args, 1);
    const atom_id = try object_ops.toPropertyKeyAtom(ctx, output, global, key_value, caller_function, caller_frame);
    const receiver_value = if (args.len >= 4) args[3] else args[0];
    return core.JSValue.boolean(try setWithReceiver(ctx, output, global, object, receiver_value, atom_id, set_value, caller_function, caller_frame));
}

/// `object.[[Set]](atom_id, set_value, receiver_value)`: the ordinary, proxy,
/// typed-array, and module-namespace forms. Returns the boolean result.
pub fn setWithReceiver(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
    receiver_value: core.JSValue,
    atom_id: core.Atom,
    set_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!bool {
    const target_value = object.value();
    if (object.class_id == core.class.ids.module_ns) return false;
    if (!object.isArray() or atom_id != core.atom.ids.length) {
        if (object.proxyTarget() != null) {
            return try object_ops.proxySetValueProperty(ctx, output, global, receiver_value, object, atom_id, set_value, caller_function, caller_frame);
        }
        if (core.typed_array.isTypedArrayObject(object)) {
            if (try array_ops.typedArrayNumericSet(ctx, output, global, object, receiver_value, atom_id, set_value, caller_function, caller_frame)) |ok| return ok;
        }
        if (try array_ops.typedArrayPrototypeSet(ctx, output, global, receiver_value, object.getPrototype(), atom_id, set_value, caller_function, caller_frame)) |ok| return ok;
        return try call_runtime.ordinarySetWithReceiver(ctx, output, global, object, receiver_value, atom_id, set_value, caller_function, caller_frame);
    }
    // qjs JS_SetPropertyInternal: when obj != this_obj (Reflect.set receiver),
    // `if (unlikely(p != p1)) goto retry2` skips the
    // own JS_PROP_LENGTH / set_array_length arm (9714-9717) and later takes
    // the generic receiver path (9892-9929).
    if (!object_ops.sameObjectIdentity(receiver_value, target_value)) {
        return try call_runtime.ordinarySetWithReceiver(ctx, output, global, object, receiver_value, atom_id, set_value, caller_function, caller_frame);
    }
    // OrdinarySetWithOwnDescriptor rejects a non-writable `length` before
    // ArraySetLength converts the value.
    if (!object.flags.length_writable) return false;
    const value_to_set = try array_ops.arrayLengthAssignmentValue(ctx, output, global, object, atom_id, set_value);
    object.setProperty(ctx.runtime, atom_id, value_to_set) catch |err| switch (err) {
        error.ReadOnly, error.AccessorWithoutSetter, error.NotExtensible, error.IncompatibleDescriptor => return false,
        else => return err,
    };
    return true;
}

fn reflectIsExtensibleCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const object = object_ops.objectFromValue(args[0]) orelse return core.JSValue.boolean(false);
    return core.JSValue.boolean(try object_ops.proxyAwareIsExtensible(ctx, output, global, object, caller_function, caller_frame));
}

fn reflectPreventExtensionsCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const object = object_ops.objectFromValue(args[0]) orelse return error.TypeError;
    return core.JSValue.boolean(try object_ops.proxyAwarePreventExtensions(ctx, output, global, object, caller_function, caller_frame));
}

pub fn reflectConstructCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (args.len < 1 or !call_runtime.isConstructorLike(args[0]))
        return try exception_ops.throwTypeErrorMessage(ctx, global, "not a constructor");
    const new_target = if (args.len >= 3) args[2] else args[0];
    if (!call_runtime.isConstructorLike(new_target))
        return try exception_ops.throwTypeErrorMessage(ctx, global, "not a constructor");
    if (args.len < 2) return try exception_ops.throwTypeErrorMessage(ctx, global, "not an object");
    var construct_args = try array_ops.argsFromArrayLike(ctx, output, global, args[1], caller_function, caller_frame);
    defer call_runtime.freeArgs(ctx.runtime, construct_args);
    var construct_args_root = array_ops.ValueSliceRoot{};
    construct_args_root.init(ctx.runtime, &construct_args);
    defer construct_args_root.deinit();
    if (object_ops.objectFromValue(args[0])) |target| {
        if (target.nativeConstructorKind().isConcreteTypedArray()) {
            try array_ops.typedArrayValidateConstructArgsPreAllocate(ctx, output, global, construct_args);
        }
    }
    return try call_runtime.constructValueOrBytecodeWithNewTarget(ctx, output, global, args[0], construct_args, caller_function, caller_frame, new_target);
}

fn reflectHasCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // A missing target is not an Object; a missing key is ToPropertyKey(undefined).
    const object = object_ops.objectFromValue(value_ops.argOrUndefined(args, 0)) orelse return error.NotAnObject;
    const key = try object_ops.toPropertyKeyAtom(ctx, output, global, value_ops.argOrUndefined(args, 1), caller_function, caller_frame);
    const found = if (object.proxyTarget() != null)
        try object_ops.hasValueProperty(ctx, output, global, object, key, caller_function, caller_frame)
    else
        try object_ops.ordinaryHasValueProperty(ctx, output, global, object, key, caller_function, caller_frame);
    return core.JSValue.boolean(found);
}

fn reflectApplyCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (args.len < 1 or !call_runtime.isCallableValue(args[0])) return exception_ops.throwTypeErrorMessage(ctx, global, "not a function");
    if (args.len < 3) return error.InvalidArgumentList;
    var owned_args = try array_ops.ownedArgsFromArrayLike(
        ctx,
        output,
        global,
        args[2],
        caller_function,
        caller_frame,
    );
    defer owned_args.deinit();
    var apply_args = owned_args.values;
    if (apply_args.len == 0) {
        return call_runtime.callValueOrBytecodeSyncInternal(ctx, output, global, args[1], args[0], &.{}, caller_function, caller_frame);
    }
    var apply_args_root = array_ops.ValueSliceRoot{};
    apply_args_root.init(ctx.runtime, &apply_args);
    defer apply_args_root.deinit();
    return call_runtime.callOwnedArgsValueOrBytecodeSyncInternal(
        ctx,
        output,
        global,
        args[1],
        args[0],
        apply_args,
        caller_function,
        caller_frame,
    );
}

fn reflectGetCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // A missing target is not an Object; a missing key is ToPropertyKey(undefined).
    const object = object_ops.objectFromValue(value_ops.argOrUndefined(args, 0)) orelse return error.NotAnObject;
    const atom_id = try object_ops.toPropertyKeyAtom(ctx, output, global, value_ops.argOrUndefined(args, 1), caller_function, caller_frame);
    // An own data property answers [[Get]] whatever the receiver (it only
    // matters to a getter): a dense or typed-array element, or an ordinary
    // object's data slot.
    if (atom_id.isTaggedInt()) {
        const index = atom_id.toUInt32();
        if (index <= std.math.maxInt(i32)) {
            if (vm_property.fastIndexedElementValue(args[0], core.JSValue.int32(@intCast(index)))) |value| return value;
        }
    } else if (atom_id == core.atom.ids.length and object.isArray() and !object.hasExoticMethods() and object.proxyTarget() == null) {
        // An Array's own `length` data property.
        return value_ops.numberToValue(@floatFromInt(object.arrayLength()));
    } else {
        // A data property anywhere on an ordinary chain (a method on the
        // prototype) answers whatever the receiver; a getter needs it.
        switch (property_ops.ordinaryDataPropertyLookup(ctx.runtime, args[0], atom_id)) {
            .value => |value| return value,
            .undefined => return core.JSValue.undefinedValue(),
            .getter, .proxy, .slow => {},
        }
    }
    const receiver = if (args.len >= 3) args[2] else args[0];
    return try object_ops.getValuePropertyWithReceiver(ctx, output, global, args[0], object, receiver, atom_id, caller_function, caller_frame);
}

fn reflectOwnKeysCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
) !core.JSValue {
    const object = try property_ops.expectObject(value_ops.argOrUndefined(args, 0));
    const keys = try object_ops.objectRestOwnKeys(ctx, output, global, object);
    defer core.Object.freeKeys(ctx.runtime, keys);
    // A Proxy ownKeys result lives only in this native list across the
    // traps and allocations below; keep its atoms alive.
    var keys_roots = core.runtime.rootAtomList(&keys);
    keys_roots.activate(ctx.runtime);
    defer keys_roots.deactivate(ctx.runtime);
    // Rooted: each key string below can allocate and collect.
    var out_value = (try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global))).value();
    var out_roots = core.runtime.rootValues(.{&out_value});
    out_roots.activate(ctx.runtime);
    defer out_roots.deactivate(ctx.runtime);
    if (std.math.cast(u32, keys.len)) |count| try object_ops.objectFromValue(out_value).?.reserveDenseArrayElements(ctx.runtime, count);
    for (keys) |key| {
        const key_value = try object_ops.proxyTrapKeyValue(ctx.runtime, key);
        const out = object_ops.objectFromValue(out_value).?;
        const index = out.arrayLength();
        if (!try out.appendDenseArrayLiteralIndex(ctx.runtime, index, key_value)) {
            try out.defineOwnProperty(ctx.runtime, core.Atom.taggedInt(index), core.Descriptor.data(key_value, .all));
        }
    }
    return out_value;
}

// ----- Reflect builtin records and the Proxy.revocable dispatch bridge -----
//
// Registry ids and native call decoding. The reflective operations above and
// the object model own proxy traps and revocable targets/revoke closures.
// Call inputs are borrowed and returned values are owned.
/// Declaration + dispatch table for the `.reflect` native-builtin domain
/// (the `Reflect.*` statics plus the `Proxy.revocable` constructor helper and
/// its revoke closure). One shared record handler `reflectCall` switches on the
/// per-record `magic` (== domain-local `StaticMethod` id) and forwards to the
/// reflective exec VM ops, which stay in exec because the proxy trap core and
/// the object internal ops they call (`object.defineOwnProperty`, proxy trap
/// dispatch, property lookups) are also reached from opcode handlers. `id`
/// doubles as `magic`, so the record carries no extra selector.
///
/// `standard_globals` installs the `Reflect.*` prefix of this list and skips
/// `revocable` / `revoke`. Those two bind by native-builtin id and still
/// dispatch through `reflectCall`.
/// This array is consumed by the record-dispatch path (`internal_builtins.table`).
pub const internal_entries = reflectEntries: {
    const Entry = core.host_function.InternalEntry;
    break :reflectEntries [_]Entry{
        reflectDirectEntry("apply", 3, @intFromEnum(StaticMethod.apply)),
        reflectDirectEntry("construct", 2, @intFromEnum(StaticMethod.construct)),
        reflectDirectEntry("defineProperty", 3, @intFromEnum(StaticMethod.define_property)),
        reflectDirectEntry("deleteProperty", 2, @intFromEnum(StaticMethod.delete_property)),
        reflectGetEntry(),
        reflectDirectEntry("getOwnPropertyDescriptor", 2, @intFromEnum(StaticMethod.get_own_property_descriptor)),
        reflectDirectEntry("getPrototypeOf", 1, @intFromEnum(StaticMethod.get_prototype_of)),
        reflectDirectEntry("has", 2, @intFromEnum(StaticMethod.has)),
        reflectDirectEntry("isExtensible", 1, @intFromEnum(StaticMethod.is_extensible)),
        reflectDirectEntry("ownKeys", 1, @intFromEnum(StaticMethod.own_keys)),
        reflectDirectEntry("preventExtensions", 1, @intFromEnum(StaticMethod.prevent_extensions)),
        reflectDirectEntry("set", 3, @intFromEnum(StaticMethod.set)),
        reflectDirectEntry("setPrototypeOf", 2, @intFromEnum(StaticMethod.set_prototype_of)),
        reflectEntry("revocable", 2, @intFromEnum(StaticMethod.proxy_revocable), &reflectCall),
        reflectEntry("revoke", 0, @intFromEnum(StaticMethod.proxy_revoke), &reflectCall),
    };
};
const reflectEntry = builtin_dispatch.entryWithHandler;

/// A Reflect static that also carries an environment-free body: the same
/// `reflectCallForNativeRecord` dispatch `reflectCall` reaches, with the
/// caller read from the VM instead of an environment built for every call.
fn reflectDirectEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    var entry = reflectEntry(name, length, id, &reflectCall);
    entry.managed = &reflectRecordDirect;
    return entry;
}

/// `Reflect.get` carries its own body so the VM can tell it apart by target
/// identity: as a forwarding entry, `op_call_method` answers a data property
/// in place and runs a bytecode getter as a frame (`reflect_get_entry_target`).
fn reflectGetEntry() core.host_function.InternalEntry {
    var entry = reflectEntry("get", 2, @intFromEnum(StaticMethod.get), &reflectCall);
    entry.managed = &reflectGetRecordDirect;
    entry.forwards_call = true;
    return entry;
}

noinline fn reflectGetRecordDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    return reflectRecordDirect(ctx, this_value, argv, argc, entry, func_obj);
}

pub const reflect_get_entry_target = builtin_dispatch.entryFromInternal(reflectGetEntry()).target;

test "Reflect.get has its own forwarding entry target" {
    try std.testing.expect(@intFromPtr(reflect_get_entry_target) == @intFromPtr(&reflectGetRecordDirect));
    try std.testing.expect(reflectGetEntry().forwards_call);
}

noinline fn reflectRecordDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    // No function object: a synthetic record call, which publishes the
    // environment `reflectCall` reads.
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, reflectCall(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    return builtin_dispatch.hostResultToValue(ctx, reflectCallForNativeRecord(ctx, view.output, global, entry.magic, args, view.caller_function, view.caller_frame));
}

/// Shared record handler for the `.reflect` domain: the `Proxy.revocable`
/// helper and its revoke closure run their reflect ops above, while the 13
/// `Reflect.*` statics route through `reflectCallForNativeRecord`. These
/// records have no algorithmic func-object-free reuse: every entry is an
/// observable callable and therefore requires its atomic call realm view.
fn reflectCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const ctx = host_call.ctx;
    const output = host_call.output;
    const realm = try builtin_dispatch.callableRealm(host_call);
    std.debug.assert(realm.realm == ctx);
    const global = realm.global;
    const id: u32 = host_call.magic;
    const args = host_call.args;
    const caller_function = builtin_dispatch.callerBytecode(host_call);
    const caller_frame = builtin_dispatch.callerFrame(host_call);

    if (id == @intFromEnum(StaticMethod.proxy_revoke)) {
        const function_object = host_call.func_obj orelse return error.TypeError;
        return revokeProxy(ctx.runtime, function_object);
    }
    if (id == @intFromEnum(StaticMethod.proxy_revocable)) {
        // qjs js_proxy_revocable is a plain JS_CFUNC_DEF that
        // never reads this_val: detached/rebound calls (`const {revocable} =
        // Proxy; revocable(t, h)`) work. No receiver validation.
        return proxyRevocable(ctx, global, args);
    }
    return try reflectCallForNativeRecord(ctx, output, global, id, args, caller_function, caller_frame);
}
