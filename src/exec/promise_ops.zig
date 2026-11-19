//! Promise jobs, capabilities, reactions, combinators, and async-function glue.
//!
//! Atomics waiters live with the rest of Atomics in `atomics_ops.zig`; sync and
//! async explicit-resource-management algorithms live in `disposable_ops.zig`.
//! Call inputs are borrowed and returned values are owned; promise and job
//! payloads trace the values they retain. Keep the measured
//! `ctx`/`output`/`global`/caller-function/caller-frame ABI explicit, and never
//! share benchmark-hot arms with cold paths. Promise behavior follows ECMA-262
//! §27.2 (Promise Objects).

const std = @import("std");
const builtin = @import("builtin");
const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const IntrinsicMethod = core.host_function.builtin_method_ids.iterator.IntrinsicMethod;
const atomics_ops = @import("atomics_ops.zig");
const builtin_dispatch = @import("builtin_dispatch.zig");
const jobs_mod = core.jobs;
const frame_mod = @import("frame.zig");
const property_ops = @import("property_ops.zig");
const zjs_vm = @import("zjs_vm.zig");
const vm_opcodes = @import("vm_opcodes.zig");
const stack_mod = @import("stack.zig");
const value_ops = @import("value_ops.zig");

pub const LegacyStaticMethod = core.host_function.builtin_method_ids.promise.LegacyStaticMethod;

pub fn legacyStaticMethodId(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "resolve")) return @intFromEnum(LegacyStaticMethod.resolve);
    if (std.mem.eql(u8, name, "all")) return @intFromEnum(LegacyStaticMethod.all);
    if (std.mem.eql(u8, name, "race")) return @intFromEnum(LegacyStaticMethod.race);
    if (std.mem.eql(u8, name, "reject")) return @intFromEnum(LegacyStaticMethod.reject);
    if (std.mem.eql(u8, name, "allSettled")) return @intFromEnum(LegacyStaticMethod.all_settled);
    if (std.mem.eql(u8, name, "any")) return @intFromEnum(LegacyStaticMethod.any);
    if (std.mem.eql(u8, name, "try")) return @intFromEnum(LegacyStaticMethod.try_);
    if (std.mem.eql(u8, name, "withResolvers")) return @intFromEnum(LegacyStaticMethod.with_resolvers);
    if (std.mem.eql(u8, name, "allKeyed")) return @intFromEnum(LegacyStaticMethod.all_keyed);
    if (std.mem.eql(u8, name, "allSettledKeyed")) return @intFromEnum(LegacyStaticMethod.all_settled_keyed);
    return null;
}

const HostError = exception_ops.HostError;
const rejectedPromiseForRuntimeError = exception_ops.rejectedPromiseForRuntimeError;
const promiseAggregateError = exception_ops.promiseAggregateError;
const promiseErrorValue = exception_ops.promiseErrorValue;
const runWithCallEnvAfterInterruptPoll = zjs_vm.runWithCallEnvAfterInterruptPoll;
const exception_ops = @import("exception_ops.zig");

const call_runtime = @import("call_runtime.zig");
const call_site = @import("call_site.zig");
const array_ops = @import("array_ops.zig");
const builtin_glue = @import("builtin_glue.zig");
const disposable_ops = @import("disposable_ops.zig");
const object_ops = @import("object_ops.zig");
const iterator_ops = @import("iterator_ops.zig");
const cachedRealmObject = object_ops.cachedRealmObject;
const callValueOrBytecodeRoot = call_runtime.callValueOrBytecodeRoot;
const constructValueOrBytecode = call_runtime.constructValueOrBytecode;
const createGeneratorObject = object_ops.createGeneratorObject;
const createIteratorResult = iterator_ops.createIteratorResult;
const defineValueProperty = object_ops.defineValueProperty;
const functionBytecodeFromValue = call_runtime.functionBytecodeFromValue;
const functionConstructorFromGlobal = builtin_glue.functionConstructorFromGlobal;
const functionPrototypeFromGlobal = object_ops.functionPrototypeFromGlobal;
const getIteratorMethod = call_runtime.getIteratorMethod;
const getValueProperty = object_ops.getValueProperty;
const isCallableValue = call_runtime.isCallableValue;
const isConstructorLike = call_runtime.isConstructorLike;
const objectFromValue = object_ops.objectFromValue;
const objectPrototypeFromGlobal = object_ops.objectPrototypeFromGlobal;
const objectRealmGlobal = object_ops.objectRealmGlobal;
const objectRestOwnKeys = object_ops.objectRestOwnKeys;
const pollGCSafePoint = call_runtime.pollGCSafePoint;
const proxyAwareOwnPropertyDescriptor = object_ops.proxyAwareOwnPropertyDescriptor;
const proxyTrapKeyValue = object_ops.proxyTrapKeyValue;
const defineToStringTag = iterator_ops.defineToStringTag;
const storeRealmValue = builtin_glue.storeRealmValue;
const throwTypeErrorMessage = exception_ops.throwTypeErrorMessage;
const valueTruthy = value_ops.valueTruthy;

pub fn promisePrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) ?*core.Object {
    if (global.cachedPromiseProto(rt)) |prototype| return prototype;
    const promise_atom = core.atom.ids.Promise;
    const promise_constructor = global.getOwnDataObjectBorrowed(promise_atom) orelse return null;
    return promise_constructor.getOwnDataObjectBorrowed(core.atom.ids.prototype);
}

pub fn asyncFunctionPrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) !*core.Object {
    if (cachedRealmObject(rt, global, .async_function_prototype)) |stored| return stored;

    const prototype = try core.Object.create(rt, core.class.ids.object, object_ops.functionPrototypeForRealm(rt, global));
    const prototype_value = prototype.value();
    const constructor = try core.function.nativeFunctionForGlobal(rt, global, "AsyncFunction", 1);
    const constructor_object = try property_ops.expectObject(constructor);
    constructor_object.setNativeConstructorKind(.async_function);
    try constructor_object.setFunctionRealmGlobalPtr(rt, global);
    if (functionConstructorFromGlobal(rt, global)) |function_constructor| try constructor_object.setPrototype(rt, function_constructor);
    try constructor_object.defineOwnProperty(rt, core.atom.ids.prototype, core.Descriptor.data(prototype_value, .none));
    try prototype.defineOwnProperty(rt, core.atom.ids.constructor, core.Descriptor.data(constructor_object.value(), .{ .configurable = true }));
    try defineToStringTag(rt, prototype, "AsyncFunction");

    const constructor_value = constructor_object.value();
    try storeRealmValue(rt, global, .async_function_constructor, constructor_value);
    try storeRealmValue(rt, global, .async_function_prototype, prototype_value);
    return prototype;
}

pub fn asyncIteratorPrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) !*core.Object {
    if (cachedRealmObject(rt, global, .async_iterator_prototype)) |stored| return stored;
    const object = try core.Object.create(rt, core.class.ids.object, objectPrototypeFromGlobal(rt, global));
    var object_raw_owned = true;
    errdefer if (object_raw_owned) core.Object.destroyFromHeader(rt, object.gcHeader());
    const method = try core.function.nativeFunctionForGlobal(rt, global, "[Symbol.asyncIterator]", 0);
    (objectFromValue(method) orelse return error.TypeError).setNativeBuiltinIdAndRecord(core.function.nativeBuiltinId(.iterator, @intFromEnum(IntrinsicMethod.async_iterator)));
    const async_iterator_atom = core.atom.ids.Symbol_asyncIterator;
    try object.defineOwnProperty(rt, async_iterator_atom, core.Descriptor.data(method, .method));
    const dispose = try core.function.nativeFunctionForGlobal(rt, global, "[Symbol.asyncDispose]", 0);
    const dispose_object = objectFromValue(dispose) orelse return error.TypeError;
    dispose_object.setNativeBuiltinIdAndRecord(core.function.nativeBuiltinId(.iterator, @intFromEnum(IntrinsicMethod.async_iterator_async_dispose)));
    try object.defineOwnProperty(rt, core.atom.ids.Symbol_asyncDispose, core.Descriptor.data(dispose, .method));
    const value = object.value();
    object_raw_owned = false;
    try storeRealmValue(rt, global, .async_iterator_prototype, value);
    return object;
}

pub fn asyncGeneratorPrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) !*core.Object {
    if (cachedRealmObject(rt, global, .async_generator_prototype)) |stored| return stored;
    const async_iterator_prototype = try asyncIteratorPrototypeFromGlobal(rt, global);
    const object = try core.Object.create(rt, core.class.ids.object, async_iterator_prototype);
    var object_raw_owned = true;
    errdefer if (object_raw_owned) core.Object.destroyFromHeader(rt, object.gcHeader());
    try installAsyncGeneratorPrototypeProperties(rt, global, object);
    const value = object.value();
    object_raw_owned = false;
    try storeRealmValue(rt, global, .async_generator_prototype, value);
    return object;
}

pub fn installAsyncGeneratorPrototypeProperties(rt: *core.JSRuntime, global: *core.Object, object: *core.Object) !void {
    try defineAsyncGeneratorDataMethod(rt, global, object, core.atom.ids.next, .async_generator_next);
    try defineAsyncGeneratorDataMethod(rt, global, object, core.atom.ids.return_, .async_generator_return);
    try defineAsyncGeneratorDataMethod(rt, global, object, core.atom.ids.throw, .async_generator_throw);

    const tag_atom = core.atom.ids.@"Symbol.toStringTag";
    const tag = try value_ops.createStringValue(rt, "AsyncGenerator");
    try object.defineOwnProperty(rt, tag_atom, core.Descriptor.data(tag, .{ .configurable = true }));
}

pub inline fn defineAsyncGeneratorDataMethod(
    rt: *core.JSRuntime,
    global: *core.Object,
    object: *core.Object,
    atom_id: core.Atom,
    method: IntrinsicMethod,
) !void {
    return builtin_glue.defineNativeDataMethodWithNativeId(rt, global, object, atom_id, 1, core.function.nativeBuiltinId(.iterator, @intFromEnum(method)));
}

pub fn defaultPromiseCapability(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !PromiseCapabilityVm {
    const promise_constructor = try promiseDefaultConstructor(ctx, global);
    return promiseCapability(ctx, output, global, promise_constructor, caller_function, caller_frame);
}

pub fn promiseResolveCapability(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    resolve_value: core.JSValue,
    value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), resolve_value, &.{value}, caller_function, caller_frame);
}

pub fn promiseConstructWithPrototype(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    prototype: ?*core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const executor = if (args.len >= 1) args[0] else return throwTypeErrorMessage(ctx, global, "not a function");
    if (!isCallableValue(executor)) return throwTypeErrorMessage(ctx, global, "not a function");
    const promise = try core.promise.constructWithPrototype(ctx, prototype);

    const resolving = try createPromiseResolvingPair(ctx.runtime, global, promise);
    const resolve = resolving.resolve;
    const reject = resolving.reject;
    _ = call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, core.JSValue.undefinedValue(), executor, &.{ resolve, reject }, caller_function, caller_frame) catch |err| {
        const reason = try promiseRejectionReason(ctx, global, err);
        // Abrupt executor completion must invoke the REJECT resolving function
        // (qjs js_promise_constructor: JS_Call(resolving_funcs[1], ...)), which
        // honors the [[AlreadyResolved]] once-guard, instead of settling the
        // promise directly (which would override a prior resolve()).
        _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), reject, &.{reason.value}, caller_function, caller_frame);
        reason.commit(ctx);
        return promise;
    };
    return promise;
}

pub const PromiseResolvingPairVm = struct {
    resolve: core.JSValue,
    reject: core.JSValue,
};

/// The pair shares one [[AlreadyResolved]] record: the resolve function is
/// its own `promise_resolving_state` and the reject function's, so the flag
/// lives in the resolve function's rare payload and no state object exists.
pub fn createPromiseResolvingPair(rt: *core.JSRuntime, global: *core.Object, promise: core.JSValue) !PromiseResolvingPairVm {
    var resolve_val = core.JSValue.undefinedValue();
    var reject_val = core.JSValue.undefinedValue();

    var root_frame = core.runtime.rootValues(.{ &resolve_val, &reject_val });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    resolve_val = try createPromiseResolvingFunction(rt, global, promise, false, null);
    reject_val = try createPromiseResolvingFunction(rt, global, promise, true, objectFromValue(resolve_val).?);

    return .{
        .resolve = resolve_val,
        .reject = reject_val,
    };
}

/// Module loading/evaluation waiters and dynamic import. Allocates a Promise
/// with the caller's prototype (including null) and the unique resolving pair.
/// Does not read `globalThis.Promise`, invoke a user constructor, or allocate
/// a JS `{promise,resolve,reject}` result object. Helper roots end on return;
/// the three values must enter the waiter/queue hold chain before the next
/// allocation.
pub fn internalPromiseCapability(
    ctx: *core.JSContext,
    global: *core.Object,
    prototype: ?*core.Object,
) !PromiseCapabilityVm {
    var promise_val = core.JSValue.undefinedValue();
    var resolve_val = core.JSValue.undefinedValue();
    var reject_val = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{ &promise_val, &resolve_val, &reject_val });
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    promise_val = try core.promise.constructWithPrototype(ctx, prototype);
    const pair = try createPromiseResolvingPair(ctx.runtime, global, promise_val);
    resolve_val = pair.resolve;
    reject_val = pair.reject;
    return .{
        .promise = promise_val,
        .resolve = resolve_val,
        .reject = reject_val,
    };
}

/// `state` is the pair's resolve function; null makes the new function its
/// own state (the resolve function itself).
pub fn createPromiseResolvingFunction(rt: *core.JSRuntime, global: *core.Object, promise: core.JSValue, reject: bool, state: ?*core.Object) !core.JSValue {
    var rooted_promise = promise;
    var state_val = if (state) |shared| shared.value() else core.JSValue.undefinedValue();
    var function_val = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{ &rooted_promise, &state_val, &function_val });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    function_val = try builtin_glue.createDataFunction(rt, global, "", 1);
    const object = objectFromValue(function_val) orelse return error.TypeError;
    try object.initPromiseResolvingFunction(rt, rooted_promise, if (state == null) function_val else state_val, reject);
    return function_val;
}

fn testStandardGlobal(ctx: *core.JSContext) !*core.Object {
    return zjs_vm.contextGlobal(ctx);
}

test "createPromiseResolvingFunction roots promise and state while allocating function" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);

    // The pair's state is its resolve function.
    const state = objectFromValue(try createPromiseResolvingFunction(rt, global, core.JSValue.undefinedValue(), false, null)).?;
    var state_alive = true;
    const marker_key = try rt.internAtom("marker");
    const state_symbol = try rt.atoms.newValueSymbol("gc-qjs-promise-resolving-state-symbol");
    {
        const state_marker_value = try rt.symbolValue(state_symbol);
        try state.defineOwnProperty(rt, marker_key, core.Descriptor.data(state_marker_value, .all));
    }

    const promise_symbol = try rt.atoms.newValueSymbol("gc-qjs-promise-resolving-target-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const promise_value = try rt.symbolValue(promise_symbol);
    const function_value = try createPromiseResolvingFunction(rt, global, promise_value, true, state);
    const function_object = objectFromValue(function_value) orelse return error.TypeError;

    // Root only the FUNCTION for the quiescent whole-heap collections below:
    // the mid-phase assertions observe state/symbols surviving through the
    // function's own stored edges, which is the behavior under test. (The
    // paced threshold collections during creation scan engine-active and
    // cover the stack-held locals conservatively.)
    var function_slot: ?*core.Object = function_object;
    var live_roots = core.runtime.rootObjects(.{&function_slot});
    live_roots.activate(rt);
    var live_roots_active = true;
    defer if (live_roots_active) live_roots.deactivate(rt);

    try std.testing.expect(rt.atoms.name(promise_symbol) != null);
    try std.testing.expect(rt.atoms.name(state_symbol) != null);
    try std.testing.expectEqual(promise_symbol, function_object.functionPromiseResolvingTarget().?.asSymbolAtom().?);
    try std.testing.expect(function_object.functionPromiseResolvingReject());

    state_alive = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(promise_symbol) != null);
    try std.testing.expect(rt.atoms.name(state_symbol) != null);
    const stored_state_value = function_object.functionPromiseResolvingState() orelse return error.TypeError;
    const stored_state = objectFromValue(stored_state_value) orelse return error.TypeError;
    {
        const marker_value = try stored_state.getProperty(marker_key);
        try std.testing.expectEqual(state_symbol, marker_value.asSymbolAtom().?);
    }

    live_roots.deactivate(rt);
    live_roots_active = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(promise_symbol) == null);
    try std.testing.expect(rt.atoms.name(state_symbol) == null);
}

test "internalPromiseCapability roots promise and shared resolving pair under GC" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    const marker_key = try rt.internAtom("marker");

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const capability = try internalPromiseCapability(ctx, global, promisePrototypeFromGlobal(rt, global));
    const promise = objectFromValue(capability.promise) orelse return error.TypeError;
    const resolve_object = objectFromValue(capability.resolve) orelse return error.TypeError;
    const reject_object = objectFromValue(capability.reject) orelse return error.TypeError;

    try std.testing.expect(resolve_object.functionPromiseResolvingTarget().?.same(promise.value()));
    try std.testing.expect(reject_object.functionPromiseResolvingTarget().?.same(promise.value()));
    try std.testing.expect(!resolve_object.functionPromiseResolvingReject());
    try std.testing.expect(reject_object.functionPromiseResolvingReject());
    const resolve_state = resolve_object.functionPromiseResolvingState() orelse return error.TypeError;
    const reject_state = reject_object.functionPromiseResolvingState() orelse return error.TypeError;
    try std.testing.expect(resolve_state.same(reject_state));

    const promise_symbol = try rt.atoms.newValueSymbol("gc-internal-promise-capability-symbol");
    var marker_value = try rt.symbolValue(promise_symbol);
    var marker_roots = core.runtime.rootValues(.{&marker_value});
    marker_roots.activate(rt);
    try promise.defineOwnProperty(rt, marker_key, core.Descriptor.data(marker_value, .all));
    marker_roots.deactivate(rt);

    var resolve_slot: ?*core.Object = resolve_object;
    var live_roots = core.runtime.rootObjects(.{&resolve_slot});
    live_roots.activate(rt);
    var live_roots_active = true;
    defer if (live_roots_active) live_roots.deactivate(rt);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(promise_symbol) != null);
    const stored_target = resolve_slot.?.functionPromiseResolvingTarget() orelse return error.TypeError;
    const stored_promise = objectFromValue(stored_target) orelse return error.TypeError;
    {
        const stored_marker = try stored_promise.getProperty(marker_key);
        try std.testing.expectEqual(promise_symbol, stored_marker.asSymbolAtom().?);
    }

    live_roots.deactivate(rt);
    live_roots_active = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(promise_symbol) == null);
}

test "internalPromiseCapability passes a null prototype through" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);

    const capability = try internalPromiseCapability(ctx, global, null);
    const promise = objectFromValue(capability.promise) orelse return error.TypeError;
    try std.testing.expect(promise.getPrototype() == null);
    const then_value = try promise.getProperty(core.atom.ids.then);
    const then_function = objectFromValue(then_value) orelse return error.TypeError;
    try std.testing.expectEqual(core.class.ids.c_function_data, then_function.class_id);
    try std.testing.expectEqual(
        core.function.nativeBuiltinId(
            .promise,
            @intFromEnum(core.host_function.builtin_method_ids.promise.PrototypeMethod.then),
        ),
        then_function.nativeFunctionId(),
    );
}

test "no-proto Promise then/catch dispatch by nativeFunctionIdSlot" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);

    const promise_value = try core.promise.constructWithPrototype(ctx, null);
    const promise = objectFromValue(promise_value) orelse return error.TypeError;
    const then_value = try promise.getProperty(core.atom.ids.then);
    const then_function = objectFromValue(then_value) orelse return error.TypeError;
    try std.testing.expectEqual(core.class.ids.c_function_data, then_function.class_id);
    try std.testing.expectEqual(
        core.function.nativeBuiltinId(
            .promise,
            @intFromEnum(core.host_function.builtin_method_ids.promise.PrototypeMethod.then),
        ),
        then_function.nativeFunctionId(),
    );
    try std.testing.expect(then_function.nativeEntry() == null);

    const catch_value = try promise.getProperty(core.atom.ids.@"catch");
    const catch_function = objectFromValue(catch_value) orelse return error.TypeError;
    try std.testing.expectEqual(core.class.ids.c_function_data, catch_function.class_id);
    try std.testing.expectEqual(
        core.function.nativeBuiltinId(
            .promise,
            @intFromEnum(core.host_function.builtin_method_ids.promise.PrototypeMethod.catch_),
        ),
        catch_function.nativeFunctionId(),
    );
    try std.testing.expect(catch_function.nativeEntry() == null);

    const then_result = try callValueOrBytecodeRoot(ctx, null, global, promise_value, then_value, &.{}, null, null);
    const then_promise = objectFromValue(then_result) orelse return error.TypeError;
    try std.testing.expectEqual(core.class.ids.promise, then_promise.class_id);

    const catch_result = try callValueOrBytecodeRoot(ctx, null, global, promise_value, catch_value, &.{}, null, null);
    const catch_promise = objectFromValue(catch_result) orelse return error.TypeError;
    try std.testing.expectEqual(core.class.ids.promise, catch_promise.class_id);
}

/// qjs `list_add_tail(&rd->link, &s->promise_reactions[is_reject])`
/// links the reaction record onto the pending promise
/// in O(1) with no allocation of its own. The array adaptation keeps a
/// capacity alongside the live prefix and grows by doubling, so subscribing N
/// handlers to one pending promise costs O(N) rather than the O(N^2) that an
/// exact-size realloc per subscription used to pay.
pub fn appendPromiseReaction(rt: *core.JSRuntime, promise: *core.Object, reaction: core.JSValue) !void {
    const slot = promise.promiseReactionsSlot();
    const capacity_slot = promise.promiseReactionsCapacitySlot();
    if (slot.*.len == capacity_slot.*) {
        const current = slot.*;
        const next_capacity = if (capacity_slot.* == 0) @as(usize, 4) else capacity_slot.* * 2;
        // TGC S4-c: the subscriber list is a subordinate `.payload` GC cell.
        // Mint adjacent to the install -- only the memcpy separates them --
        // and leave the SUPERSEDED cell to the sweep instead of freeing it.
        const next = try core.Object.createPayloadSliceCell(rt, core.JSValue, next_capacity);
        @memcpy(next[0..current.len], current);
        slot.* = next[0..current.len];
        capacity_slot.* = next_capacity;
        // A pending promise is usually the older of the two, and the cell was
        // published moments ago.
        rt.gc.rememberOwnerForBulkWrite(promise.gcHeader());
    }

    // Past the last fallible step: the append itself is a no-fail publish into
    // reserved storage, so the promise is never observed in a torn state.
    const len = slot.*.len;
    std.debug.assert(len < capacity_slot.*);
    slot.*.ptr[len] = reaction;
    slot.* = slot.*.ptr[0 .. len + 1];
    // The reaction list lives in the promise's payload, so the promise is the
    // owner. A pending promise is usually the older of the two -- it is what
    // the subscriber is attaching to.
    rt.gc.generationalBarrier(promise.gcHeader(), reaction.cycleMarkHeader());
}

pub fn promiseReactionRecord(
    rt: *core.JSRuntime,
    on_fulfilled: core.JSValue,
    on_rejected: core.JSValue,
    resolve: core.JSValue,
    reject: core.JSValue,
) !core.JSValue {
    var rooted_on_fulfilled = on_fulfilled;
    var rooted_on_rejected = on_rejected;
    var rooted_resolve = resolve;
    var rooted_reject = reject;
    var root_frame = core.runtime.rootValues(.{
        &rooted_on_fulfilled,
        &rooted_on_rejected,
        &rooted_resolve,
        &rooted_reject,
    });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const record = try core.Object.createPromiseReactionRecord(rt);
    errdefer core.Object.destroyFromHeader(rt, record.gcHeader());
    try record.setPromiseReactionOnFulfilled(rt, rooted_on_fulfilled);
    try record.setPromiseReactionOnRejected(rt, rooted_on_rejected);
    try record.setPromiseReactionResolve(rt, rooted_resolve);
    try record.setPromiseReactionReject(rt, rooted_reject);
    return record.value();
}

test "promiseReactionRecord roots direct symbol fields while allocating slots" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const on_fulfilled_symbol = try rt.atoms.newValueSymbol("gc-reaction-on-fulfilled-symbol");
    const on_rejected_symbol = try rt.atoms.newValueSymbol("gc-reaction-on-rejected-symbol");
    const resolve_symbol = try rt.atoms.newValueSymbol("gc-reaction-resolve-symbol");
    const reject_symbol = try rt.atoms.newValueSymbol("gc-reaction-reject-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    // An atom id is an integer, so nothing but a declared atom root keeps the
    // four entries alive across each other's body allocation (gc-invariants,
    // class B); and each `symbolValue` mints a body, which allocates, so
    // the values already taken need their frame before the next call rather
    // than after the last one. Both frames close before the collection below,
    // which is the one that has to find the symbols unreachable.
    const record_value = blk: {
        var atom_roots = core.runtime.rootAtoms(.{
            &on_fulfilled_symbol,
            &on_rejected_symbol,
            &resolve_symbol,
            &reject_symbol,
        });
        atom_roots.activate(rt);
        defer atom_roots.deactivate(rt);
        var on_fulfilled_value = core.JSValue.undefinedValue();
        var on_rejected_value = core.JSValue.undefinedValue();
        var resolve_value = core.JSValue.undefinedValue();
        var reject_value = core.JSValue.undefinedValue();
        var root_frame = core.runtime.rootValues(.{
            &on_fulfilled_value,
            &on_rejected_value,
            &resolve_value,
            &reject_value,
        });
        root_frame.activate(rt);
        defer root_frame.deactivate(rt);
        on_fulfilled_value = try rt.symbolValue(on_fulfilled_symbol);
        on_rejected_value = try rt.symbolValue(on_rejected_symbol);
        resolve_value = try rt.symbolValue(resolve_symbol);
        reject_value = try rt.symbolValue(reject_symbol);
        break :blk try promiseReactionRecord(rt, on_fulfilled_value, on_rejected_value, resolve_value, reject_value);
    };
    const record = objectFromValue(record_value) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(on_fulfilled_symbol) != null);
    try std.testing.expect(rt.atoms.name(on_rejected_symbol) != null);
    try std.testing.expect(rt.atoms.name(resolve_symbol) != null);
    try std.testing.expect(rt.atoms.name(reject_symbol) != null);
    try std.testing.expectEqual(on_fulfilled_symbol, record.promiseReactionOnFulfilled().?.asSymbolAtom().?);
    try std.testing.expectEqual(on_rejected_symbol, record.promiseReactionOnRejected().?.asSymbolAtom().?);
    try std.testing.expectEqual(resolve_symbol, record.promiseReactionResolve().?.asSymbolAtom().?);
    try std.testing.expectEqual(reject_symbol, record.promiseReactionReject().?.asSymbolAtom().?);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(on_fulfilled_symbol) == null);
    try std.testing.expect(rt.atoms.name(on_rejected_symbol) == null);
    try std.testing.expect(rt.atoms.name(resolve_symbol) == null);
    try std.testing.expect(rt.atoms.name(reject_symbol) == null);
}

pub fn promiseReactionJob(
    ctx: *core.JSContext,
    reaction: *core.Object,
    value: core.JSValue,
    rejected: bool,
) !jobs_mod.Job {
    return jobs_mod.Job.initPromiseReaction(ctx, reaction.value(), value, rejected);
}

test "promiseReactionJob roots reaction and value while allocating job" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;

    const reaction = try core.Object.create(rt, core.class.ids.object, null);
    const marker_key = try rt.internAtom("marker");
    const reaction_symbol = try rt.atoms.newValueSymbol("gc-qjs-promise-reaction-record-symbol");
    {
        const reaction_marker_value = try rt.symbolValue(reaction_symbol);
        try reaction.defineOwnProperty(rt, marker_key, core.Descriptor.data(reaction_marker_value, .all));
    }

    const value_symbol = try rt.atoms.newValueSymbol("gc-qjs-promise-reaction-value-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const reaction_payload = try rt.symbolValue(value_symbol);
    var job = try promiseReactionJob(ctx, reaction, reaction_payload, true);
    var job_alive = true;
    defer if (job_alive) job.deinit();

    // The holder under test is the native Job struct; its JSValue refs are
    // invisible to a declared-roots tracing sweep, so name the job's slots
    // directly. Deactivated before the death phase.
    var job_roots_storage = [_]*core.JSValue{
        &job.payload.promise_reaction.reaction,
        &job.payload.promise_reaction.value,
    };
    var job_roots = core.runtime.ValueRootFrame{ .values = &job_roots_storage };
    job_roots.activate(rt);
    var job_roots_active = true;
    defer if (job_roots_active) job_roots.deactivate(rt);

    try std.testing.expect(rt.atoms.name(reaction_symbol) != null);
    try std.testing.expect(rt.atoms.name(value_symbol) != null);
    try std.testing.expectEqual(value_symbol, job.payload.promise_reaction.value.asSymbolAtom().?);
    try std.testing.expect(job.payload.promise_reaction.rejected);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(reaction_symbol) != null);
    try std.testing.expect(rt.atoms.name(value_symbol) != null);
    const stored_reaction_value = job.payload.promise_reaction.reaction;
    const stored_reaction = objectFromValue(stored_reaction_value) orelse return error.TypeError;
    {
        const marker_value = try stored_reaction.getProperty(marker_key);
        try std.testing.expectEqual(reaction_symbol, marker_value.asSymbolAtom().?);
    }

    job_roots.deactivate(rt);
    job_roots_active = false;
    job.deinit();
    job_alive = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(reaction_symbol) == null);
    try std.testing.expect(rt.atoms.name(value_symbol) == null);
}

pub const PreparedPromiseReactionJobs = struct {
    jobs: []jobs_mod.Job = &.{},
    initialized: usize = 0,
    reserved_entries: usize = 0,

    pub fn deinit(self: *PreparedPromiseReactionJobs, rt: *core.JSRuntime) void {
        if (self.reserved_entries != 0) {
            rt.job_queue.releaseReservedEntries(self.reserved_entries);
        }
        for (self.jobs[0..self.initialized]) |*job| job.deinit();
        if (self.jobs.len != 0) rt.nativeAllocator().free(self.jobs);
        self.* = .{};
    }

    pub fn commit(self: *PreparedPromiseReactionJobs, ctx: *core.JSContext, promise: *core.Object) void {
        if (self.initialized == 0) {
            std.debug.assert(self.reserved_entries == 0);
            self.* = .{};
            return;
        }
        std.debug.assert(self.reserved_entries == self.initialized);

        const capacity_slot = promise.promiseReactionsCapacitySlot();
        promise.promiseReactionsSlot().* = &.{};
        capacity_slot.* = 0;
        // TGC S4-c: the drained subscriber list is a `.payload` cell -- the
        // sweep returns it; dropping the pointer is the whole release.

        for (self.jobs[0..self.initialized]) |job| {
            ctx.runtime.job_queue.enqueueReserved(job);
            self.reserved_entries -= 1;
        }

        ctx.runtime.nativeAllocator().free(self.jobs);
        self.* = .{};
    }
};

test "prepared promise reaction jobs expose direct symbol payloads to an explicit root frame" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const reaction = try core.Object.create(rt, core.class.ids.object, null);

    const jobs = try rt.nativeAllocator().alloc(jobs_mod.Job, 2);
    const first_atom = try rt.atoms.newValueSymbol("gc-prepared-promise-job-root-first");
    const first = try rt.symbolValue(first_atom);
    jobs[0] = jobs_mod.Job.initPromiseReaction(ctx, reaction.value(), first, false);
    const second_atom = try rt.atoms.newValueSymbol("gc-prepared-promise-job-root-second");
    const second = try rt.symbolValue(second_atom);
    jobs[1] = jobs_mod.Job.initPromiseReaction(ctx, reaction.value(), second, false);
    var prepared = PreparedPromiseReactionJobs{
        .jobs = jobs,
        .initialized = 2,
    };
    defer prepared.deinit(rt);

    var root_storage = [_]*core.JSValue{
        &prepared.jobs[0].payload.promise_reaction.reaction,
        &prepared.jobs[0].payload.promise_reaction.value,
        &prepared.jobs[1].payload.promise_reaction.reaction,
        &prepared.jobs[1].payload.promise_reaction.value,
    };
    var roots = core.runtime.ValueRootFrame{ .values = &root_storage };
    roots.activate(rt);
    var roots_active = true;
    defer if (roots_active) roots.deactivate(rt);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(first_atom) != null);
    try std.testing.expect(rt.atoms.name(second_atom) != null);

    roots.deactivate(rt);
    roots_active = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(first_atom) == null);
    try std.testing.expect(rt.atoms.name(second_atom) == null);
}

pub fn preparePromiseReactionJobs(
    ctx: *core.JSContext,
    promise: *core.Object,
    value: core.JSValue,
    rejected: bool,
) !PreparedPromiseReactionJobs {
    if (promise.promiseReactions().len == 0) return .{};
    var rooted_value = value;
    // The promise is a bare parameter and every iteration below allocates a
    // reaction job; re-read its reaction array through the rooted slot rather
    // than caching a slice that names the object's storage from before.
    var rooted_promise: ?*core.Object = promise;
    var root_frame = core.runtime.rootValues(.{&rooted_value});
    var promise_roots = core.runtime.rootObjects(.{&rooted_promise});
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);
    promise_roots.activate(ctx.runtime);
    defer promise_roots.deactivate(ctx.runtime);

    const jobs = try ctx.runtime.nativeAllocator().alloc(jobs_mod.Job, rooted_promise.?.promiseReactions().len);
    var prepared = PreparedPromiseReactionJobs{ .jobs = jobs };
    errdefer prepared.deinit(ctx.runtime);

    var reaction_index: usize = 0;
    while (reaction_index < rooted_promise.?.promiseReactions().len) : (reaction_index += 1) {
        const reaction_value = rooted_promise.?.promiseReactions()[reaction_index];
        const reaction = objectFromValue(reaction_value) orelse return error.TypeError;
        prepared.jobs[prepared.initialized] = try promiseReactionJob(ctx, reaction, rooted_value, rejected);
        prepared.initialized += 1;
    }

    try ctx.runtime.job_queue.reserveEntries(prepared.initialized);
    prepared.reserved_entries = prepared.initialized;
    return prepared;
}

pub fn promiseSettleValue(
    ctx: *core.JSContext,
    promise: *core.Object,
    value: core.JSValue,
    rejected: bool,
) HostError!void {
    const had_reactions = promise.promiseReactions().len != 0;
    var prepared_reactions = try preparePromiseReactionJobs(ctx, promise, value, rejected);
    errdefer prepared_reactions.deinit(ctx.runtime);

    const next_result = value;
    const result_slot = promise.promiseResultSlot();

    result_slot.* = next_result;
    // Settling writes straight into the payload rather than through
    // `Object.setPromiseResult`, so it takes the barrier itself: a promise
    // that has been pending for a while is old, and the value it settles with
    // was just produced.
    ctx.runtime.gc.generationalBarrier(promise.gcHeader(), next_result.cycleMarkHeader());
    promise.promiseIsRejectedSlot().* = rejected;
    if (rejected and !had_reactions and ctx.track_unhandled_rejections) {
        ctx.recordUnhandledPromiseRejection(promise.value(), value);
    }
    prepared_reactions.commit(ctx, promise);
}

test "promiseSettleValue handles result self-assignment" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();

    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const promise = try core.Object.create(rt, core.class.ids.promise, null);
    const result = try core.Object.create(rt, core.class.ids.object, null);

    try promise.setPromiseResult(rt, result.value());

    const current = promise.promiseResult().?;
    try promiseSettleValue(ctx, promise, current, false);

    try std.testing.expectEqual(result.gcHeader(), promise.promiseResult().?.refHeader().?);
}

test "promiseSettleValue roots direct symbol result while preparing reaction jobs" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    const ctx = try core.JSContext.create(rt, .{});
    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const promise = try core.Object.create(rt, core.class.ids.promise, null);
    defer {
        ctx.destroy();
        rt.destroy();
    }

    const reaction = try promiseReactionRecord(rt, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue());
    try appendPromiseReaction(rt, promise, reaction);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-promise-settle-result-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);
    const settle_value = try rt.symbolValue(symbol_atom);
    try promiseSettleValue(ctx, promise, settle_value, false);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const result = promise.promiseResult() orelse return error.TypeError;
    try std.testing.expectEqual(symbol_atom, result.asSymbolAtom().?);
    try std.testing.expectEqual(@as(usize, 1), ctx.runtime.job_queue.jobs.len);
    const job_value = ctx.runtime.job_queue.jobs[0].payload.promise_reaction.value;
    try std.testing.expectEqual(symbol_atom, job_value.asSymbolAtom().?);

    var pending_job = ctx.runtime.job_queue.takeFirst() orelse return error.TypeError;
    pending_job.deinit();
    try promise.setPromiseResult(rt, null);
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

test "promiseSettleValue preserves pending state across reaction prepare and FIFO reserve OOM" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const promise = try core.Object.create(rt, core.class.ids.promise, null);

    const reaction = try promiseReactionRecord(
        rt,
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
    );
    try appendPromiseReaction(rt, promise, reaction);

    const baseline = rt.allocation_diagnostics.allocated_bytes;
    const limits = [_]usize{
        baseline,
        baseline + @sizeOf(jobs_mod.Job),
    };
    for (limits) |limit| {
        rt.setNativeBytesLimitForTest(limit);
        try std.testing.expectError(
            error.OutOfMemory,
            promiseSettleValue(ctx, promise, core.JSValue.int32(42), false),
        );
        rt.setNativeBytesLimitForTest(null);
        try std.testing.expect(promise.promiseResult() == null);
        try std.testing.expectEqual(@as(usize, 1), promise.promiseReactions().len);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.jobs.len);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.reserved_entries);
        try std.testing.expectEqual(baseline, rt.allocation_diagnostics.allocated_bytes);
    }

    try promiseSettleValue(ctx, promise, core.JSValue.int32(42), false);
    try std.testing.expectEqual(@as(?i32, 42), promise.promiseResult().?.as(.int));
    try std.testing.expectEqual(@as(usize, 0), promise.promiseReactions().len);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    var queued = rt.job_queue.takeFirst().?;
    queued.deinit();
}

fn promiseSettlementMayAllocate(target: *const core.Object) bool {
    return target.promiseReactions().len != 0;
}

/// Finish a resolving-function completion while holding one queue
/// reservation. If reaction preparation exhausts memory after the once-guard
/// has become visible, publish an allocation-free typed continuation into that
/// exact slot. The original resolving pair may then die; the Runtime FIFO is
/// the sole retry authority.
fn settlePromiseResolutionWithReservedOwner(
    ctx: *core.JSContext,
    target: *core.Object,
    completion: core.JSValue,
    rejected: bool,
    slot_reserved: *bool,
) HostError!void {
    std.debug.assert(slot_reserved.*);
    promiseSettleValue(ctx, target, completion, rejected) catch |err| {
        if (err != error.OutOfMemory) return err;
        ctx.runtime.job_queue.enqueueReserved(jobs_mod.Job.initPromiseSettlement(
            ctx,
            target.value(),
            completion,
            rejected,
        ));
        slot_reserved.* = false;
        return;
    };
    ctx.runtime.job_queue.releaseReservedEntries(1);
    slot_reserved.* = false;
}

/// Scalar/self-resolution has no intervening user callback, so a target with
/// no reaction/callback work settles without adding an artificial queue OOM
/// point. Otherwise reserve the durable retry owner before publishing the
/// shared once-guard.
fn publishPromiseResolution(
    ctx: *core.JSContext,
    state: ?*core.Object,
    target: *core.Object,
    completion: core.JSValue,
    rejected: bool,
) HostError!void {
    if (!promiseSettlementMayAllocate(target)) {
        if (state) |shared| (try shared.promiseAlreadyResolvedSlot(ctx.runtime)).* = true;
        try promiseSettleValue(ctx, target, completion, rejected);
        return;
    }

    try ctx.runtime.job_queue.reserveEntries(1);
    var slot_reserved = true;
    defer if (slot_reserved) ctx.runtime.job_queue.releaseReservedEntries(1);
    if (state) |shared| (try shared.promiseAlreadyResolvedSlot(ctx.runtime)).* = true;
    try settlePromiseResolutionWithReservedOwner(ctx, target, completion, rejected, &slot_reserved);
}

pub fn promiseResolvingFunctionCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!?core.JSValue {
    const target_value = function_object.functionPromiseResolvingTarget() orelse return null;
    const target = objectFromValue(target_value) orelse return core.JSValue.undefinedValue();
    if (target.class_id != core.class.ids.promise) return core.JSValue.undefinedValue();
    const state_value = function_object.functionPromiseResolvingState() orelse return error.TypeError;
    const state = objectFromValue(state_value) orelse return error.TypeError;
    return try resolvePromiseWithState(
        ctx,
        output,
        global,
        target,
        state,
        if (args.len >= 1) args[0] else core.JSValue.undefinedValue(),
        function_object.functionPromiseResolvingReject(),
        function_object,
        caller_function,
        caller_frame,
    );
}

/// Shared Promise resolution algorithm. Public resolving functions and async
/// completion use the same reserve-before-observation protocol. Public
/// resolving functions require a shared once owner; null is an internal
/// invocation whose fresh local state cannot be observed or called again.
/// A function origin is needed only for a public resolver's self-error realm.
fn resolvePromiseWithState(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    target: *core.Object,
    state: ?*core.Object,
    value: core.JSValue,
    reject: bool,
    resolving_function: ?*core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!core.JSValue {
    const target_value = target.value();
    if (target.promiseResult() != null) return core.JSValue.undefinedValue();
    if (state != null and state.?.promiseAlreadyResolved()) {
        // A prior call won the shared once-guard. Any allocation-sensitive
        // completion that could not settle synchronously is owned by the
        // Runtime FIFO, so later calls are true no-ops rather than an
        // out-of-order retry channel.
        return core.JSValue.undefinedValue();
    }

    // SameValue against an object is identity.
    if (!reject and value.same(target_value)) {
        // qjs js_promise_resolve_function_call:
        // JS_ThrowTypeError(ctx, "promise self resolution").
        const error_global = if (resolving_function) |function_object|
            objectRealmGlobal(function_object) orelse global
        else
            global;
        const error_value = try exception_ops.createNamedError(ctx, error_global, "TypeError", "promise self resolution");
        try publishPromiseResolution(ctx, state, target, error_value, true);
        return core.JSValue.undefinedValue();
    }

    if (reject or objectFromValue(value) == null) {
        try publishPromiseResolution(ctx, state, target, value, reject);
        return core.JSValue.undefinedValue();
    }

    // No native-promise special case: qjs js_promise_resolve_function_call
    // treats every object resolution uniformly —
    // Get(resolution, "then") once, and if callable enqueue the thenable
    // job (a settled/pending native promise is adopted via its `then`,
    // costing the same 2 ticks and observing patched `then`).
    const then_key = core.atom.ids.then;

    // Hold one FIFO slot before publishing the once-guard. After the
    // getter runs, a callable result can therefore be transferred to
    // a typed thenable job without any fallible work or lost owner.
    try ctx.runtime.job_queue.reserveEntries(1);
    var thenable_slot_reserved = true;
    defer if (thenable_slot_reserved) ctx.runtime.job_queue.releaseReservedEntries(1);

    if (state) |shared| (try shared.promiseAlreadyResolvedSlot(ctx.runtime)).* = true;
    const then_value = getValueProperty(ctx, output, global, value, then_key, caller_function, caller_frame) catch |err| {
        const reason = try promiseErrorValue(ctx, global, err);
        try settlePromiseResolutionWithReservedOwner(ctx, target, reason, true, &thenable_slot_reserved);
        return core.JSValue.undefinedValue();
    };
    if (isCallableValue(then_value)) {
        // Mirrors js_promise_resolve_function_call:
        // resolving with a callable-then object ALWAYS enqueues a
        // js_promise_resolve_thenable_job — never stored lazily, never
        // run synchronously; then is invoked exactly once, as a job.
        ctx.runtime.job_queue.enqueueReserved(jobs_mod.Job.initPromiseThenable(ctx, target_value, value, then_value));
        thenable_slot_reserved = false;
        return core.JSValue.undefinedValue();
    }

    try settlePromiseResolutionWithReservedOwner(ctx, target, value, false, &thenable_slot_reserved);
    return core.JSValue.undefinedValue();
}

const PromiseJobOomProbe = struct {
    calls: usize = 0,
    fail: bool,

    fn thunk(ctx: *core.JSContext, this_value: core.JSValue, argv: [*]const core.JSValue, argc: u32, entry: *const core.NativeEntry, func_obj: ?*core.Object) callconv(.c) core.JSValue {
        _ = this_value;
        _ = argv;
        _ = argc;
        _ = func_obj;
        const self: *PromiseJobOomProbe = @ptrCast(@alignCast(entry.state.?));
        const result = self.call(ctx) catch |err| return builtin_dispatch.hostErrorToValue(ctx, ctx.global, err);
        return result;
    }

    fn call(self: *PromiseJobOomProbe, ctx: *core.JSContext) anyerror!core.JSValue {
        self.calls += 1;
        const rt = ctx.runtime;
        // TGC S4-b: sweep (with the conservative net, the caller's frames are
        // live) so the limit below is the LIVE size -- storage cells are
        // collected carriers now, so `checkAllocation`'s retry collection
        // would otherwise find real bytes to give back.
        _ = rt.collectFull() catch {};
        rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes);
        if (self.fail) return error.TypeError;
        return core.JSValue.int32(77);
    }
};

fn promiseJobOomProbeFunction(
    ctx: *core.JSContext,
    probe: *PromiseJobOomProbe,
    name: []const u8,
) !core.JSValue {
    const entry = try ctx.runtime.allocNativeEntry(.{
        .target = core.NativeEntry.code(&PromiseJobOomProbe.thunk),
        .kind = .managed,
        .state = @ptrCast(probe),
    });
    const function = try core.function.nativeFunction(ctx, name, 0);
    const object = objectFromValue(function) orelse return error.TypeError;
    object.installNativeEntry(entry);
    return function;
}

const PromiseBareCapabilityErrorProbe = struct {
    calls: usize = 0,

    fn thunk(ctx: *core.JSContext, this_value: core.JSValue, argv: [*]const core.JSValue, argc: u32, entry: *const core.NativeEntry, func_obj: ?*core.Object) callconv(.c) core.JSValue {
        _ = this_value;
        _ = argv;
        _ = argc;
        _ = func_obj;
        const self: *PromiseBareCapabilityErrorProbe = @ptrCast(@alignCast(entry.state.?));
        self.calls += 1;
        return builtin_dispatch.hostErrorToValue(ctx, ctx.global, error.TypeError);
    }
};

fn promiseBareCapabilityErrorFunction(
    ctx: *core.JSContext,
    probe: *PromiseBareCapabilityErrorProbe,
) !core.JSValue {
    const entry = try ctx.runtime.allocNativeEntry(.{
        .target = core.NativeEntry.code(&PromiseBareCapabilityErrorProbe.thunk),
        .kind = .managed,
        .state = @ptrCast(probe),
    });
    const function = try core.function.nativeFunction(ctx, "bareCapabilityError", 0);
    const object = objectFromValue(function) orelse return error.TypeError;
    object.installNativeEntry(entry);
    return function;
}

fn appendDummyPromiseReaction(rt: *core.JSRuntime, promise: *core.Object) !void {
    const reaction = try promiseReactionRecord(
        rt,
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
    );
    try appendPromiseReaction(rt, promise, reaction);
}

test "Promise executor recursive OOM rejects with preallocated reason" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    const global = try zjs_vm.contextGlobal(ctx);
    const preallocated = ctx.preallocated_oom_error orelse return error.TestUnexpectedResult;

    var probe = PromiseJobOomProbe{ .fail = true };
    const executor = try promiseJobOomProbeFunction(ctx, &probe, "executorOomProbe");

    // The host executor first exhausts the heap and then reports a bare
    // TypeError. Error construction therefore recursively OOMs after user
    // code has run; rejection must retain the preallocated abrupt value, not
    // silently substitute `undefined` or invoke the executor again.
    const promise = try promiseConstructWithPrototype(
        ctx,
        null,
        global,
        null,
        &.{executor},
        null,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const promise_object = objectFromValue(promise) orelse return error.TypeError;
    try std.testing.expect(promise_object.promiseIsRejected());
    const reason = promise_object.promiseResult() orelse return error.TestUnexpectedResult;
    try std.testing.expect(reason.same(preallocated));
    try std.testing.expect(!reason.is(.undefined_value));
}

test "direct Promise resolve OOM is owned by FIFO after resolving pair collection" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    const global = try zjs_vm.contextGlobal(ctx);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    try appendDummyPromiseReaction(rt, target);
    const resolving = try createPromiseResolvingPair(rt, global, target.value());
    const resolve_object = objectFromValue(resolving.resolve) orelse return error.TypeError;
    const reject_object = objectFromValue(resolving.reject) orelse return error.TypeError;

    // Isolate the post-once-guard failure: the durable continuation slot is
    // already available, while preparing the target's reaction batch cannot
    // allocate.
    try rt.job_queue.ensureCapacity(1);
    // TGC S4-b: see `PromiseJobOomProbe.call`.
    _ = rt.collectFull() catch {};
    rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes);
    _ = (try promiseResolvingFunctionCall(
        ctx,
        null,
        global,
        resolve_object,
        &.{core.JSValue.int32(41)},
        null,
        null,
    )).?;
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));

    // The paired reject cannot bypass the continuation's frozen FIFO
    // position; the once-guard makes it a no-op.
    _ = (try promiseResolvingFunctionCall(
        ctx,
        null,
        global,
        reject_object,
        &.{core.JSValue.int32(99)},
        null,
        null,
    )).?;
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);

    _ = try rt.collectForTest();

    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(?i32, 41), target.promiseResult().?.as(.int));
    try std.testing.expect(!target.promiseIsRejected());
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

test "custom Promise reaction capability bare error becomes runOne exception exactly once" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    _ = try zjs_vm.contextGlobal(ctx);

    var probe = PromiseBareCapabilityErrorProbe{};
    const resolve = try promiseBareCapabilityErrorFunction(ctx, &probe);
    const reaction = try promiseReactionRecord(
        rt,
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        resolve,
        core.JSValue.undefinedValue(),
    );
    try rt.job_queue.enqueuePromiseReaction(ctx, reaction, core.JSValue.int32(5), false);

    const TailJob = struct {
        fn run(_: *core.JSContext, _: []const core.JSValue) core.JSValue {
            return core.JSValue.int32(8);
        }
    };
    try rt.job_queue.enqueueFunc(ctx, TailJob.run, &.{});

    try std.testing.expectEqual(jobs_mod.RunOneStatus.exception, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(ctx.hasException());
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    _ = ctx.takeException();

    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.empty, try drainOnePendingJob(ctx, null));
}

test "Promise reaction OOM transfers internal settle to FIFO without invoking handler twice" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    const global = try zjs_vm.contextGlobal(ctx);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    try appendDummyPromiseReaction(rt, target);

    const resolving = try createPromiseResolvingPair(rt, global, target.value());

    var probe = PromiseJobOomProbe{ .fail = false };
    const handler = try promiseJobOomProbeFunction(ctx, &probe, "reactionOomProbe");
    const reaction = try promiseReactionRecord(
        rt,
        handler,
        core.JSValue.undefinedValue(),
        resolving.resolve,
        resolving.reject,
    );
    try rt.job_queue.enqueuePromiseReaction(ctx, reaction, core.JSValue.int32(1), false);

    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));
    try std.testing.expectEqual(@as(?i32, 77), rt.job_queue.jobs[0].payload.promise_settlement.completion.as(.int));

    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(?i32, 77), target.promiseResult().?.as(.int));
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

test "Promise resolving OOM keeps FIFO owner after then getter and resolver collection" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    const global = try zjs_vm.contextGlobal(ctx);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    try appendDummyPromiseReaction(rt, target);
    const resolving = try createPromiseResolvingPair(rt, global, target.value());
    const resolve_object = objectFromValue(resolving.resolve) orelse return error.TypeError;
    const state = objectFromValue(resolve_object.functionPromiseResolvingState().?) orelse return error.TypeError;

    const thenable = try core.Object.create(rt, core.class.ids.object, null);
    var probe = PromiseJobOomProbe{ .fail = false };
    const getter = try promiseJobOomProbeFunction(ctx, &probe, "thenGetterOomProbe");
    const then_key = try rt.internAtom("then");
    try thenable.defineOwnProperty(
        rt,
        then_key,
        core.Descriptor.accessor(getter, core.JSValue.undefinedValue(), .{ .enumerable = true, .configurable = true }),
    );

    _ = (try promiseResolvingFunctionCall(ctx, null, global, resolve_object, &.{thenable.value()}, null, null)).?;
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(state.promiseAlreadyResolved());
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));

    _ = try rt.collectForTest();

    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult().?.same(thenable.value()));
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

test "Promise resolving getter throw plus settle OOM rejects once after resolver collection" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    const global = try zjs_vm.contextGlobal(ctx);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    try appendDummyPromiseReaction(rt, target);
    const resolving = try createPromiseResolvingPair(rt, global, target.value());
    const resolve_object = objectFromValue(resolving.resolve) orelse return error.TypeError;

    const thenable = try core.Object.create(rt, core.class.ids.object, null);
    var probe = PromiseJobOomProbe{ .fail = true };
    const getter = try promiseJobOomProbeFunction(ctx, &probe, "thenGetterThrowOomProbe");
    const then_key = try rt.internAtom("then");
    try thenable.defineOwnProperty(
        rt,
        then_key,
        core.Descriptor.accessor(getter, core.JSValue.undefinedValue(), .{ .enumerable = true, .configurable = true }),
    );

    _ = (try promiseResolvingFunctionCall(ctx, null, global, resolve_object, &.{thenable.value()}, null, null)).?;
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));
    try std.testing.expect(rt.job_queue.jobs[0].payload.promise_settlement.rejected);

    _ = try rt.collectForTest();

    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() != null);
    try std.testing.expect(target.promiseIsRejected());
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

test "Promise thenable OOM resumes rejection without invoking then twice" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    _ = try zjs_vm.contextGlobal(ctx);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    try appendDummyPromiseReaction(rt, target);
    const thenable = try core.Object.create(rt, core.class.ids.object, null);

    var probe = PromiseJobOomProbe{ .fail = true };
    const then_function = try promiseJobOomProbeFunction(ctx, &probe, "thenableOomProbe");
    try rt.job_queue.enqueuePromiseThenable(ctx, target.value(), thenable.value(), then_function);

    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));
    try std.testing.expect(rt.job_queue.jobs[0].payload.promise_settlement.rejected);

    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() != null);
    try std.testing.expect(target.promiseIsRejected());
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

test "Job.initPromiseThenable roots direct function bytecode then callback while creating job" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();

    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const target = try core.Object.create(rt, core.class.ids.promise, null);
    const thenable = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-promise-thenable-job-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{
        .flags = .{ .func_kind = .generator },
        .cpool_count = 1,
    }, &.{try rt.symbolValue(symbol_atom)});

    const then_callback = core.JSValue.functionBytecode(&fb.header);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    var job = jobs_mod.Job.initPromiseThenable(ctx, target.value(), thenable.value(), then_callback);
    var job_alive = true;
    defer if (job_alive) job.deinit();

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const stored = job.payload.promise_thenable.then_function;
    try std.testing.expect(stored.same(then_callback));

    job.deinit();
    job_alive = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

pub fn promiseThenableJobCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    payload: *jobs_mod.PromiseThenablePayload,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!core.JSValue {
    if (payload.phase == .prepare) {
        // Preparation is the only phase that may be retried from its start:
        // no user code has run yet. Keep the pair in the entry so both the
        // once-guard and the functions survive any later rejection retry.
        const resolving = try createPromiseResolvingPair(ctx.runtime, global, payload.target);
        std.debug.assert(payload.resolving_resolve.is(.undefined_value));
        std.debug.assert(payload.resolving_reject.is(.undefined_value));
        payload.resolving_resolve = resolving.resolve;
        payload.resolving_reject = resolving.reject;
        payload.phase = .invoke;
    }

    invoke: {
        if (payload.phase == .invoke) {
            _ = callValueOrBytecodeRoot(
                ctx,
                output,
                global,
                payload.thenable,
                payload.then_function,
                &.{ payload.resolving_resolve, payload.resolving_reject },
                caller_function,
                caller_frame,
            ) catch |err| {
                // From this point onward the then callback must never run again:
                // it may already have called resolve/reject or performed arbitrary
                // side effects. Capture its abrupt completion in the entry and
                // resume only the rejection call after a retriable OOM.
                const reason = try promiseErrorValue(ctx, global, err);
                payload.replaceCompletionOwned(reason);
                payload.phase = .reject;
                break :invoke;
            };
            return core.JSValue.undefinedValue();
        }
    }

    std.debug.assert(payload.phase == .reject);
    _ = try callValueOrBytecodeRoot(
        ctx,
        output,
        global,
        core.JSValue.undefinedValue(),
        payload.resolving_reject,
        &.{payload.completion},
        caller_function,
        caller_frame,
    );
    return core.JSValue.undefinedValue();
}

fn promiseSettlementJobCall(
    ctx: *core.JSContext,
    payload: *const jobs_mod.PromiseSettlementPayload,
) HostError!void {
    const target = objectFromValue(payload.target) orelse return error.TypeError;
    if (target.class_id != core.class.ids.promise) return error.TypeError;
    // A second settlement cannot normally win because the resolving pair's
    // once-guard was published before this entry. Treat an already-settled
    // target as a completed continuation so teardown remains idempotent under
    // defensive host integration.
    if (target.promiseResult() != null) return;
    try promiseSettleValue(ctx, target, payload.completion, payload.rejected);
}

pub fn promiseReactionJobCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    payload: *jobs_mod.PromiseReactionPayload,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!core.JSValue {
    const reaction = objectFromValue(payload.reaction) orelse return error.TypeError;
    const intrinsic = reaction.promiseReactionIntrinsicCapability();
    const resolve_value = if (intrinsic == null) reaction.promiseReactionResolve() orelse return error.TypeError else core.JSValue.undefinedValue();
    const reject_value = if (intrinsic == null) reaction.promiseReactionReject() orelse return error.TypeError else core.JSValue.undefinedValue();

    invoke: {
        if (payload.phase == .invoke) {
            const handler_value = if (payload.rejected) reaction.promiseReactionOnRejected() else reaction.promiseReactionOnFulfilled();
            const handler = handler_value orelse core.JSValue.undefinedValue();

            // perform_promise_then canonicalizes non-callable handlers to
            // undefined at registration time. Do not re-run IsCallable here:
            // a callable Proxy may have been revoked after registration and
            // must still be Called (and reject the child with TypeError), not
            // silently become the identity/thrower fallback.
            if (handler.is(.undefined_value)) {
                payload.phase = if (payload.rejected) .reject else .resolve;
                break :invoke;
            }

            // The job payload roots the handler (through the reaction) and
            // the argument for the whole call.
            const callback_result = call_site.callOnce(
                ctx,
                output,
                global,
                core.JSValue.undefinedValue(),
                handler,
                @as(*const [1]core.JSValue, &payload.value),
                caller_function,
                caller_frame,
            ) catch |err| {
                // The handler has run and may have observable side effects. Store
                // its abrupt completion before attempting the capability reject,
                // so an OOM retries only that settle phase.
                const reason = try promiseErrorValue(ctx, global, err);
                payload.replaceValueOwned(reason);
                payload.phase = .reject;
                break :invoke;
            };
            if (payload.rejected) clearHandledRejectionException(ctx);
            payload.replaceValueOwned(callback_result);
            payload.phase = .resolve;
        }
    }

    if (intrinsic) |capability| {
        // The old resolver call polled before dispatch. Keep that observation
        // point, and preserve its construction realm for self-resolution errors.
        try exception_ops.pollInterrupt(ctx, global);
        const rejected = payload.phase == .reject;
        const target = objectFromValue(capability.target).?;
        const resolve_global = if (!rejected and payload.value.same(capability.target))
            objectFromValue(capability.self_error_global).?
        else
            global;
        _ = try resolvePromiseWithState(ctx, output, resolve_global, target, null, payload.value, rejected, null, caller_function, caller_frame);
        reaction.clearPromiseReactionIntrinsicCapability();
        if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics.intrinsic_settle += 1;
        return core.JSValue.undefinedValue();
    }

    const settle = switch (payload.phase) {
        .invoke => unreachable,
        .resolve => resolve_value,
        .reject => reject_value,
    };
    // qjs promise_reaction_job: "as an extension,
    // we support undefined as value to avoid creating a dummy promise in the
    // 'await' implementation of async functions" — an undefined resolving
    // function is skipped and the value dropped.
    if (settle.is(.undefined_value)) return core.JSValue.undefinedValue();
    _ = callValueOrBytecodeRoot(
        ctx,
        output,
        global,
        core.JSValue.undefinedValue(),
        settle,
        &.{payload.value},
        caller_function,
        caller_frame,
    ) catch |err| {
        // A custom species capability can be an arbitrary host callable. Its
        // bare host error is still an abrupt ECMAScript job completion: make
        // sure runOne observes a value in the job realm's unique exception
        // slot. Retrying here would repeat user code, so the entry is consumed.
        if (!ctx.hasException()) {
            const reason = try promiseErrorValue(ctx, global, err);
            _ = ctx.throwValue(reason);
        }
        return err;
    };
    return core.JSValue.undefinedValue();
}

pub const PromiseStaticMode = enum {
    all,
    all_keyed,
    race,
    reject,
    all_settled,
    all_settled_keyed,
    any,
    try_,
    with_resolvers,
};

pub const PromiseCombinatorMode = enum {
    all,
    race,
    all_settled,
    any,
};

pub const PromiseCombinatorCallbackMode = enum(u8) {
    all_resolve = 1,
    all_settled_fulfill = 2,
    all_settled_reject = 3,
    any_reject = 4,
    all_keyed_resolve = 5,
    all_settled_keyed_fulfill = 6,
    all_settled_keyed_reject = 7,
};

pub const PromiseCapabilityVm = struct {
    promise: core.JSValue,
    resolve: core.JSValue,
    reject: core.JSValue,
};

pub const ThenCapabilityTestMetrics = struct {
    intrinsic_prepare: usize = 0,
    intrinsic: usize = 0,
    fallback: usize = 0,
    intrinsic_settle: usize = 0,
    intrinsic_retry: usize = 0,
};
const ThenCapabilityTestStorage = if (builtin.is_test) struct {
    var metrics: ThenCapabilityTestMetrics = .{};
} else struct {};

pub fn resetThenCapabilityTestMetrics() void {
    if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics = .{};
}

pub fn thenCapabilityTestMetrics() ThenCapabilityTestMetrics {
    return if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics else .{};
}

const ThenCapability = struct {
    promise: core.JSValue,
    resolve: core.JSValue = core.JSValue.undefinedValue(),
    reject: core.JSValue = core.JSValue.undefinedValue(),
    intrinsic_global: core.JSValue = core.JSValue.undefinedValue(),
};

/// `%Promise.prototype%` when `constructor` is this realm's intrinsic
/// `%Promise%`. NewPromiseCapability on that constructor runs no user code:
/// its `prototype` is a non-configurable, non-writable data property and its
/// executor is internal, so the promise can be allocated directly and settled
/// through the internal resolution algorithm instead of a resolving pair.
fn intrinsicPromisePrototype(rt: *core.JSRuntime, global: *core.Object, constructor: core.JSValue) ?*core.Object {
    const intrinsic = global.cachedRealmValue(rt, .promise_constructor) orelse return null;
    // Both are objects: SameValue is identity.
    if (!constructor.same(intrinsic)) return null;
    // The realm's own record of that same immutable property.
    if (global.cachedPromiseProto(rt)) |prototype| return prototype;
    return objectFromValue(intrinsic).?.getOwnDataObjectBorrowed(core.atom.ids.prototype);
}

/// `PromiseResolve(C, x)` / `Promise.reject` tail for the intrinsic
/// constructor: a fresh promise settled by the shared resolution algorithm.
/// The promise has no resolving functions, so there is no once-guard to
/// share (`state == null`) and self-resolution cannot occur.
fn settleFreshIntrinsicPromise(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    prototype: *core.Object,
    completion: core.JSValue,
    rejected: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!core.JSValue {
    var promise = core.JSValue.undefinedValue();
    var rooted_completion = completion;
    var roots = core.runtime.rootValues(.{ &promise, &rooted_completion });
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    promise = try core.promise.constructWithPrototype(ctx, prototype);
    _ = try resolvePromiseWithState(ctx, output, global, objectFromValue(promise).?, null, rooted_completion, rejected, null, caller_function, caller_frame);
    return promise;
}

/// Called only after SpeciesConstructor, so its observable Gets are never
/// skipped or replayed. The cached intrinsic's own data prototype also avoids
/// consulting a replaced globalThis.Promise binding.
fn thenCapability(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, constructor: core.JSValue, caller_function: ?*const bytecode.FunctionBytecode, caller_frame: ?*frame_mod.Frame) HostError!ThenCapability {
    if (intrinsicPromisePrototype(ctx.runtime, global, constructor)) |prototype| {
        if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics.intrinsic_prepare += 1;
        const promise = try core.promise.constructWithPrototype(ctx, prototype);
        if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics.intrinsic += 1;
        return .{ .promise = promise, .intrinsic_global = global.value() };
    }
    const capability = try promiseCapability(ctx, output, global, constructor, caller_function, caller_frame);
    if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics.fallback += 1;
    return .{ .promise = capability.promise, .resolve = capability.resolve, .reject = capability.reject };
}

/// The caller roots the capability for the entire subscription transaction.
/// Only handlers need additional roots while the private record is allocated.
fn thenReactionRecord(rt: *core.JSRuntime, capability: *const ThenCapability, on_fulfilled: core.JSValue, on_rejected: core.JSValue) HostError!core.JSValue {
    if (capability.intrinsic_global.is(.undefined_value)) return promiseReactionRecord(rt, on_fulfilled, on_rejected, capability.resolve, capability.reject);
    var fulfilled = on_fulfilled;
    var rejected = on_rejected;
    var roots = core.runtime.rootValues(.{ &fulfilled, &rejected });
    roots.activate(rt);
    defer roots.deactivate(rt);
    const record = try core.Object.createPromiseReactionRecord(rt);
    errdefer core.Object.destroyFromHeader(rt, record.gcHeader());
    try record.setPromiseReactionOnFulfilled(rt, fulfilled);
    try record.setPromiseReactionOnRejected(rt, rejected);
    record.setPromiseReactionIntrinsicCapability(rt, capability.promise, capability.intrinsic_global);
    return record.value();
}

pub fn promiseCapabilityExecutorCall(ctx: *core.JSContext, function_object: *core.Object, args: []const core.JSValue) !?core.JSValue {
    const slot_value = function_object.functionPromiseCapabilitySlot() orelse return null;
    const slot = objectFromValue(slot_value) orelse return error.TypeError;
    const current_resolve = slot.promiseCapabilityResolve();
    const current_reject = slot.promiseCapabilityReject();
    if ((current_resolve != null and !current_resolve.?.is(.undefined_value)) or
        (current_reject != null and !current_reject.?.is(.undefined_value)))
    {
        return error.PromiseCapabilityAlreadySet;
    }
    const resolve = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const reject = if (args.len >= 2) args[1] else core.JSValue.undefinedValue();
    try slot.setPromiseCapability(ctx.runtime, resolve, reject);
    return core.JSValue.undefinedValue();
}

pub fn promiseCombinatorElementCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    const mode: PromiseCombinatorCallbackMode = switch (function_object.functionPromiseCombinatorMode()) {
        0 => return null,
        @intFromEnum(PromiseCombinatorCallbackMode.all_resolve) => .all_resolve,
        @intFromEnum(PromiseCombinatorCallbackMode.all_settled_fulfill) => .all_settled_fulfill,
        @intFromEnum(PromiseCombinatorCallbackMode.all_settled_reject) => .all_settled_reject,
        @intFromEnum(PromiseCombinatorCallbackMode.any_reject) => .any_reject,
        @intFromEnum(PromiseCombinatorCallbackMode.all_keyed_resolve) => .all_keyed_resolve,
        @intFromEnum(PromiseCombinatorCallbackMode.all_settled_keyed_fulfill) => .all_settled_keyed_fulfill,
        @intFromEnum(PromiseCombinatorCallbackMode.all_settled_keyed_reject) => .all_settled_keyed_reject,
        else => return error.TypeError,
    };

    if (function_object.functionPromiseCombinatorCalled()) return core.JSValue.undefinedValue();

    const state_value = function_object.functionPromiseCombinatorState() orelse return error.TypeError;
    const state = objectFromValue(state_value) orelse return error.TypeError;
    const values_value = state.promiseCombinatorValues() orelse return error.TypeError;
    const values = objectFromValue(values_value) orelse return error.TypeError;

    const index = function_object.functionPromiseCombinatorIndex();
    const payload = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();

    // An allSettled element's fulfill and reject functions share one
    // [[AlreadyCalled]] (§27.2.4.2.2 step 8): whichever runs first stores the
    // index's settlement record, and the internal values list is not exposed
    // before the last element resolves it, so a stored record means the pair
    // was called. After that the list is the caller's, so a finished
    // combinator also ignores late calls.
    const shared_called = switch (mode) {
        .all_settled_fulfill, .all_settled_reject, .all_settled_keyed_fulfill, .all_settled_keyed_reject => blk: {
            if (state.promiseCombinatorRemaining() == 0) break :blk true;
            const stored = values.getOwnDataPropertyValue(core.Atom.taggedInt(index)) orelse break :blk false;
            break :blk stored.is(.object);
        },
        else => false,
    };
    (try function_object.functionPromiseCombinatorCalledSlot(ctx.runtime)).* = true;
    if (shared_called) return core.JSValue.undefinedValue();

    switch (mode) {
        .all_resolve, .all_keyed_resolve, .any_reject => try promiseSetArrayIndex(ctx.runtime, values, index, payload),
        .all_settled_fulfill, .all_settled_reject, .all_settled_keyed_fulfill, .all_settled_keyed_reject => {
            const rejected = mode == .all_settled_reject or mode == .all_settled_keyed_reject;
            const record = try promiseSettlementRecord(ctx.runtime, ctx.classPrototypeObject(core.class.ids.object), rejected, payload);
            try promiseSetArrayIndex(ctx.runtime, values, index, record);
        },
    }

    const remaining = state.promiseCombinatorRemaining();
    const next_remaining = remaining - 1;
    (try state.promiseCombinatorRemainingSlot(ctx.runtime)).* = next_remaining;
    if (next_remaining != 0) return core.JSValue.undefinedValue();

    const resolve_value = state.promiseCombinatorResolve() orelse return error.TypeError;
    switch (mode) {
        .all_resolve, .all_settled_fulfill, .all_settled_reject => {
            // `? Call(resolve)`: an abrupt resolve belongs to this element
            // function's caller, not to the capability's reject.
            _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), resolve_value, &.{values_value}, caller_function, caller_frame);
        },
        .all_keyed_resolve, .all_settled_keyed_fulfill, .all_settled_keyed_reject => {
            const keys_value = state.promiseCombinatorKeys() orelse return error.TypeError;
            const keys = objectFromValue(keys_value) orelse return error.TypeError;
            const keyed_result = try promiseKeyedResult(ctx.runtime, keys, values);
            _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), resolve_value, &.{keyed_result}, caller_function, caller_frame);
        },
        .any_reject => {
            const reject_value = state.promiseCombinatorReject() orelse return error.TypeError;
            const aggregate_error = try promiseAggregateError(ctx, global, values);
            _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), reject_value, &.{aggregate_error}, caller_function, caller_frame);
        },
    }
    return core.JSValue.undefinedValue();
}

pub fn promiseCapability(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !PromiseCapabilityVm {
    var slot_value = core.JSValue.undefinedValue();
    var executor_value = core.JSValue.undefinedValue();
    var promise_value = core.JSValue.undefinedValue();
    var resolve_value = core.JSValue.undefinedValue();
    var reject_value = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{
        &slot_value,
        &executor_value,
        &promise_value,
        &resolve_value,
        &reject_value,
    });
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    const constructor_global = promiseConstructorRealmGlobal(constructor_value, global);
    // NewPromiseCapability(%Promise%) observes nothing: the intrinsic
    // constructor takes its prototype from its own non-writable `prototype`
    // and its executor only hands the resolving pair back. `then`, `await`
    // and async iteration make one per step; build the promise and pair
    // directly instead of a slot, an executor closure and a generic construct.
    if (constructor_global.cachedRealmValue(ctx.runtime, .promise_constructor)) |intrinsic| {
        if (intrinsic.same(constructor_value)) {
            return internalPromiseCapability(ctx, constructor_global, promisePrototypeFromGlobal(ctx.runtime, constructor_global));
        }
    }
    const slot = try core.Object.create(ctx.runtime, core.class.ids.object, null);
    slot_value = slot.value();
    // Materialize the capability payload now, while an allocation failure
    // still surfaces as a plain OOM from NewPromiseCapability. The capability
    // executor runs inside the Promise constructor, where a failing store
    // would be spec-caught into a rejected promise and resurface as a
    // misleading "resolve is not callable" TypeError (found by test-oom
    // injection). With the payload preallocated the executor's stores are
    // allocation-free, mirroring QuickJS's js_promise_executor.
    _ = try slot.promiseCapabilityResolveSlot(ctx.runtime);
    _ = try slot.promiseCapabilityRejectSlot(ctx.runtime);

    const executor_object = try builtin_glue.createInternalCallback(ctx.runtime, constructor_global, 2, .promise_capability_executor);
    executor_value = executor_object.value();
    try executor_object.setFunctionPromiseCapabilitySlot(ctx.runtime, slot_value);

    promise_value = try constructValueOrBytecode(ctx, output, global, constructor_value, &.{executor_value}, caller_function, caller_frame);

    resolve_value = slot.promiseCapabilityResolve() orelse core.JSValue.undefinedValue();
    reject_value = slot.promiseCapabilityReject() orelse core.JSValue.undefinedValue();
    if (!isCallableValue(resolve_value) or !isCallableValue(reject_value)) return error.InvalidPromiseCapability;
    return .{
        .promise = promise_value,
        .resolve = resolve_value,
        .reject = reject_value,
    };
}

pub fn promiseSetArrayIndex(rt: *core.JSRuntime, array: *core.Object, index: u32, value: core.JSValue) !void {
    try property_ops.defineDataProperty(rt, array, core.Atom.taggedInt(index), value);
    if (array.arrayLength() <= index) array.setArrayLength(index + 1);
}

pub fn promiseKeyedResult(rt: *core.JSRuntime, keys: *core.Object, values: *core.Object) !core.JSValue {
    var keys_value = keys.value();
    var values_value = values.value();
    var result_value = core.JSValue.undefinedValue();
    var key_value = core.JSValue.undefinedValue();
    var value = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{
        &keys_value,
        &values_value,
        &result_value,
        &key_value,
        &value,
    });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const result = try core.Object.create(rt, core.class.ids.object, null);
    result_value = result.value();

    var index: u32 = 0;
    while (index < keys.arrayLength()) : (index += 1) {
        const index_atom = core.Atom.taggedInt(index);
        key_value = try keys.getProperty(index_atom);
        defer {
            key_value = core.JSValue.undefinedValue();
        }
        const key_atom = try property_ops.propertyKeyAtom(rt, key_value);
        value = try values.getProperty(index_atom);
        defer {
            value = core.JSValue.undefinedValue();
        }
        try property_ops.defineDataProperty(rt, result, key_atom, value);
    }
    return result_value;
}

test "promiseKeyedResult roots direct symbol values while defining keyed result" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const keys = try core.Object.createArray(rt, null);
    const values = try core.Object.createArray(rt, null);

    const key_name = try value_ops.createStringValue(rt, "answer");
    try promiseSetArrayIndex(rt, keys, 0, key_name);
    const value_symbol = try rt.atoms.newValueSymbol("gc-qjs-promise-keyed-result-symbol");
    {
        const keyed_value = try rt.symbolValue(value_symbol);
        try promiseSetArrayIndex(rt, values, 0, keyed_value);
    }

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const result_value = try promiseKeyedResult(rt, keys, values);
    const result = objectFromValue(result_value) orelse return error.TypeError;

    // Root the RESULT (the holder under test) for the quiescent collections;
    // the symbol's mid-phase survival must come via its stored property.
    var result_slot: ?*core.Object = result;
    var result_roots = core.runtime.rootObjects(.{&result_slot});
    result_roots.activate(rt);
    var result_roots_active = true;
    defer if (result_roots_active) result_roots.deactivate(rt);

    try std.testing.expect(rt.atoms.name(value_symbol) != null);
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(value_symbol) != null);
    const answer_atom = try rt.internAtom("answer");
    {
        // Through the rooted slot: the collection above may have relocated the
        // holder, and only the slot is updated.
        const stored = try result_slot.?.getProperty(answer_atom);
        try std.testing.expectEqual(value_symbol, stored.asSymbolAtom().?);
    }

    result_roots.deactivate(rt);
    result_roots_active = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(value_symbol) == null);
}

/// `{ status, value | reason }`, created from %Object.prototype% (§27.2.4.2.2
/// step 9, §27.2.4.2.3 step 9).
pub noinline fn promiseSettlementRecord(rt: *core.JSRuntime, object_prototype: ?*core.Object, rejected: bool, payload: core.JSValue) !core.JSValue {
    var rooted_payload = payload;
    var root_frame = core.runtime.rootValues(.{&rooted_payload});
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const record = try core.Object.create(rt, core.class.ids.object, object_prototype);
    errdefer core.Object.destroyFromHeader(rt, record.gcHeader());
    const status = try value_ops.createStringValue(rt, if (rejected) "rejected" else "fulfilled");
    try defineValueProperty(rt, record, core.atom.ids.status, status);
    try defineValueProperty(rt, record, if (rejected) core.atom.ids.reason else core.atom.ids.value, rooted_payload);
    return record.value();
}

test "promiseSettlementRecord roots direct symbol payload while defining status" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const symbol_atom = try rt.atoms.newValueSymbol("gc-promise-settlement-record-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const payload_value = try rt.symbolValue(symbol_atom);
    const record_value = try promiseSettlementRecord(rt, null, false, payload_value);
    const record = objectFromValue(record_value) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const value_atom = try rt.internAtom("value");
    {
        const value = try record.getProperty(value_atom);
        try std.testing.expectEqual(symbol_atom, value.asSymbolAtom().?);
    }

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

pub fn promiseCombinatorState(rt: *core.JSRuntime, resolve_value: core.JSValue, reject_value: core.JSValue, values: *core.Object) !*core.Object {
    var rooted_resolve = resolve_value;
    var rooted_reject = reject_value;
    var rooted_values = values.value();
    var root_frame = core.runtime.rootValues(.{ &rooted_resolve, &rooted_reject, &rooted_values });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const state = try core.Object.create(rt, core.class.ids.object, null);
    errdefer core.Object.destroyFromHeader(rt, state.gcHeader());
    try state.setPromiseCombinatorResolve(rt, rooted_resolve);
    try state.setPromiseCombinatorReject(rt, rooted_reject);
    try state.setPromiseCombinatorValues(rt, rooted_values);
    (try state.promiseCombinatorRemainingSlot(rt)).* = 1;
    return state;
}

test "promiseCombinatorState roots direct function bytecode resolve while creating state" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const values = try core.Object.create(rt, core.class.ids.array, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-qjs-promise-combinator-state-resolve-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{ .cpool_count = 1 }, &.{try rt.symbolValue(symbol_atom)});

    const resolve_value = core.JSValue.functionBytecode(&fb.header);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const state = try promiseCombinatorState(rt, resolve_value, core.JSValue.undefinedValue(), values);
    var state_alive = true;
    defer if (state_alive) core.Object.destroyFromHeader(rt, state.gcHeader());

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const stored = state.promiseCombinatorResolve() orelse return error.TypeError;
    try std.testing.expect(stored.same(resolve_value));

    core.Object.destroyFromHeader(rt, state.gcHeader());
    state_alive = false;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

pub fn promiseKeyedCombinatorState(rt: *core.JSRuntime, resolve_value: core.JSValue, reject_value: core.JSValue, values: *core.Object, keys: *core.Object) !*core.Object {
    const state = try promiseCombinatorState(rt, resolve_value, reject_value, values);
    errdefer core.Object.destroyFromHeader(rt, state.gcHeader());
    try state.setPromiseCombinatorKeys(rt, keys.value());
    return state;
}

pub fn promiseCombinatorCallback(
    rt: *core.JSRuntime,
    global: *core.Object,
    mode: PromiseCombinatorCallbackMode,
    state: *core.Object,
    index: u32,
) !core.JSValue {
    const callback_object = try builtin_glue.createInternalCallback(rt, global, 1, .promise_combinator_element);
    (try callback_object.functionPromiseCombinatorModeSlot(rt)).* = @intFromEnum(mode);
    try callback_object.setFunctionPromiseCombinatorState(rt, state.value());
    (try callback_object.functionPromiseCombinatorIndexSlot(rt)).* = index;
    (try callback_object.functionPromiseCombinatorCalledSlot(rt)).* = false;
    return callback_object.value();
}

pub fn promiseRejectCapability(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    reject_value: core.JSValue,
    reason: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), reject_value, &.{reason}, caller_function, caller_frame);
}

pub noinline fn promiseRejectCapabilityForError(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    reject_value: core.JSValue,
    err: HostError,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    const reason = try promiseErrorValue(ctx, global, err);
    try promiseRejectCapability(ctx, output, global, reject_value, reason, caller_function, caller_frame);
}

/// Promise combinators turn most abrupt completions into a rejection of the
/// capability they have already created. Keep that fail-reject epilogue in
/// one cold body, matching QuickJS's `js_promise_all` `fail_reject` label,
/// instead of cloning error conversion and rejection into every observable
/// operation in the combinator loop.
noinline fn rejectCombinator(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    capability: *const PromiseCapabilityVm,
    err: HostError,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    try promiseRejectCapabilityForError(ctx, output, global, capability.reject, err, caller_function, caller_frame);
    return capability.promise;
}

pub fn promiseResolveIdentity(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    const promise_object = objectFromValue(value) orelse return null;
    if (promise_object.class_id != core.class.ids.promise) return null;
    if (promiseConstructorDataValueForFastPath(promise_object)) |constructor| {
        if (constructor.sameValue(constructor_value)) return value;
        return null;
    }
    const constructor = try getValueProperty(ctx, output, global, value, core.atom.ids.constructor, caller_function, caller_frame);
    if (constructor.sameValue(constructor_value)) return value;
    return null;
}

/// QuickJS's `JS_GetProperty(..., JS_ATOM_constructor)` reaches the Promise's
/// ordinary shape/prototype chain directly. Keep that authority for
/// missing/accessor/exotic shapes while letting the normal Promise.prototype
/// data hit take the same direct walk as qjs.
fn promiseConstructorDataValueForFastPath(promise: *core.Object) ?core.JSValue {
    return plainDataValueForFastPath(promise, core.atom.ids.constructor);
}

/// `Get(object, key)` when the first holder of `key` on the ordinary chain
/// stores it as plain data. Null (nothing read) for an accessor, a lazy
/// slot, an exotic link, or a chain that ends without the key.
fn plainDataValueForFastPath(object: *core.Object, key: core.Atom) ?core.JSValue {
    var cursor = object;
    while (true) {
        if (cursor.needsSlowPropertyAccess()) return null;
        var slow_property = false;
        if (cursor.findOwnDataValueFast(key, &slow_property)) |value| return value;
        if (slow_property) return null;
        cursor = cursor.getPrototype() orelse return null;
    }
}

pub fn promiseDefaultConstructor(ctx: *core.JSContext, global: *core.Object) !core.JSValue {
    // qjs uses the cached intrinsic ctx->promise_ctor (js_async_function_resume
    // quickjs.c, js_new_promise_capability quickjs.c; set at
    // JS_AddIntrinsicPromise quickjs.c) — never a globalThis.Promise
    // lookup, so deleting/replacing the global binding cannot break await or
    // the default species. The realm slot is populated at install time
    // (installPromiseExtras); the global read remains only as a fallback for
    // bare non-realm globals (unit-test contexts).
    if (global.cachedRealmValue(ctx.runtime, .promise_constructor)) |stored| return stored;
    const promise_key = core.atom.ids.Promise;
    return try global.getProperty(promise_key);
}

/// Throw a messaged TypeError from any Promise helper, whatever its return type.
fn throwPromiseTypeError(ctx: *core.JSContext, global: *core.Object, message: []const u8) HostError {
    _ = try exception_ops.throwTypeErrorMessage(ctx, global, message);
    unreachable;
}

pub fn promiseSpeciesConstructor(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const default_constructor = try promiseDefaultConstructor(ctx, global);
    if (objectFromValue(receiver)) |object| {
        if (object.class_id == core.class.ids.promise and object_ops.speciesIsDefault(object, default_constructor)) return default_constructor;
    }
    return object_ops.speciesConstructor(ctx, output, global, receiver, default_constructor, caller_function, caller_frame);
}

pub fn promiseConstructorRealmGlobal(constructor_value: core.JSValue, fallback_global: *core.Object) *core.Object {
    if (objectFromValue(constructor_value)) |constructor_object| {
        if (objectRealmGlobal(constructor_object)) |realm_global| return realm_global;
    }
    return fallback_global;
}

fn combinatorInvokeThen(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    promise_resolve: core.JSValue,
    value: core.JSValue,
    on_fulfilled: core.JSValue,
    on_rejected: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!void {
    // `promiseResolve.call(C, value)`. When both are this realm's intrinsics
    // and the value is a primitive or one of C's own promises, the record's
    // body runs no user code: the call is that body after the same entry
    // checks, with no native frame anything could observe.
    const next_promise = resolved: {
        if (intrinsicPromiseMethod(ctx, global, promise_resolve, @intFromEnum(LegacyStaticMethod.resolve))) |resolve_function| {
            if (intrinsicPromisePrototype(ctx.runtime, global, constructor_value)) |prototype| {
                const own_promise = if (objectFromValue(value)) |object|
                    object.class_id == core.class.ids.promise and
                        if (promiseConstructorDataValueForFastPath(object)) |constructor| constructor.same(constructor_value) else false
                else
                    false;
                if (own_promise or !value.is(.object)) {
                    try exception_ops.pollInterrupt(ctx, global);
                    try builtin_dispatch.preflightCFunctionCall(ctx, global, resolve_function, 1);
                    if (own_promise) break :resolved value;
                    break :resolved try settleFreshIntrinsicPromise(ctx, output, global, prototype, value, false, caller_function, caller_frame);
                }
            }
        }
        break :resolved try callValueOrBytecodeRoot(ctx, output, global, constructor_value, promise_resolve, &.{value}, caller_function, caller_frame);
    };
    // `Get(nextPromise, "then")` is a slot read when the chain holds it as
    // plain data; the intrinsic `then` on a promise whose species is the
    // default runs no user code either.
    const next_object = objectFromValue(next_promise);
    const native_promise = if (next_object) |object| object.class_id == core.class.ids.promise else false;
    const then_value = (if (native_promise) plainDataValueForFastPath(next_object.?, core.atom.ids.then) else null) orelse
        try getValueProperty(ctx, output, global, next_promise, core.atom.ids.then, caller_function, caller_frame);
    if (!isCallableValue(then_value)) return error.NotAFunction;
    if (native_promise) {
        if (intrinsicPromiseMethod(ctx, global, then_value, @intFromEnum(PrototypeMethod.then))) |then_function| {
            const default_constructor = try promiseDefaultConstructor(ctx, global);
            if (object_ops.speciesIsDefault(next_object.?, default_constructor)) {
                try exception_ops.pollInterrupt(ctx, global);
                try builtin_dispatch.preflightCFunctionCall(ctx, global, then_function, 2);
                _ = try promiseThenWithSpecies(ctx, output, global, next_object.?, default_constructor, &.{ on_fulfilled, on_rejected }, caller_function, caller_frame);
                return;
            }
        }
    }
    _ = try callValueOrBytecodeRoot(ctx, output, global, next_promise, then_value, &.{ on_fulfilled, on_rejected }, caller_function, caller_frame);
}

/// `value` as this realm's own Promise record with builtin id `method`
/// (a `LegacyStaticMethod` or `PrototypeMethod`), or null. Calling it runs
/// the record under `ctx`/`global`, the view the caller already holds.
fn intrinsicPromiseMethod(ctx: *core.JSContext, global: *core.Object, value: core.JSValue, method: u32) ?*core.Object {
    const function_object = objectFromValue(value) orelse return null;
    if (function_object.class_id != core.class.ids.c_function) return null;
    const id = core.function.decodeNativeBuiltinId(function_object.nativeFunctionId()) orelse return null;
    if (id.domain != .promise or id.id != method) return null;
    const realm = function_object.nativeFunctionRealm() orelse return null;
    if (realm != ctx or realm.global != global) return null;
    return function_object;
}

const CombinatorIteratorStep = struct {
    done: bool,
    value: core.JSValue,
};

/// IteratorStep for a combinator. One `catch` at the call rejects the capability.
fn combinatorIteratorStep(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    iterator_next: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !CombinatorIteratorStep {
    // A pristine builtin iterator (an array's, most of the time) steps
    // natively, with no result object. The native-loop poll stands in for
    // the call's own; a `next` that is called still polls as a call.
    try exception_ops.pollNativeLoop(ctx, global);
    if (try iterator_ops.builtinIteratorStep(ctx, output, global, iterator_value, iterator_next)) |step| {
        return .{ .done = step.done, .value = step.value };
    }
    const next_result_value = try callValueOrBytecodeRoot(ctx, output, global, iterator_value, iterator_next, &.{}, caller_function, caller_frame);
    const next_result = try property_ops.expectObject(next_result_value);
    // A builtin iterator's result holds both as plain data: two slot reads.
    const done_value = plainDataValueForFastPath(next_result, core.atom.ids.done) orelse
        try getValueProperty(ctx, output, global, next_result_value, core.atom.ids.done, null, null);
    if (value_ops.isTruthy(done_value)) return .{ .done = true, .value = core.JSValue.undefinedValue() };
    return .{
        .done = false,
        .value = plainDataValueForFastPath(next_result, core.atom.ids.value) orelse
            try getValueProperty(ctx, output, global, next_result_value, core.atom.ids.value, null, null),
    };
}

fn combinatorCountElement(rt: *core.JSRuntime, state: *core.Object, values: *core.Object, index: u32) !void {
    const remaining = state.promiseCombinatorRemaining();
    try promiseSetArrayIndex(rt, values, index, core.JSValue.undefinedValue());
    (try state.promiseCombinatorRemainingSlot(rt)).* = remaining + 1;
}

fn combinatorDrainRemaining(rt: *core.JSRuntime, state: *core.Object) !bool {
    const remaining = state.promiseCombinatorRemaining();
    const next_remaining = remaining - 1;
    (try state.promiseCombinatorRemainingSlot(rt)).* = next_remaining;
    return next_remaining == 0;
}

pub fn promiseCombinatorCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    args: []const core.JSValue,
    mode: PromiseCombinatorMode,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // `promiseStaticCall` has already checked that `constructor_value` is a
    // constructor object.
    const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
    const promise_resolve = getValueProperty(ctx, output, global, constructor_value, core.atom.ids.resolve, caller_function, caller_frame) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    if (!isCallableValue(promise_resolve)) {
        return rejectCombinator(ctx, output, global, &capability, error.NotAFunction, caller_function, caller_frame);
    }

    const iterable = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const iterator_method = getIteratorMethod(ctx, output, global, iterable) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    if (!isCallableValue(iterator_method)) {
        return rejectCombinator(ctx, output, global, &capability, error.NotIterable, caller_function, caller_frame);
    }
    const iterator_value = iterator_ops.callIteratorMethod(ctx, output, global, iterable, iterator_method, caller_function, caller_frame) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    _ = property_ops.expectObject(iterator_value) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    const next_key = core.atom.ids.next;
    const iterator_next = getValueProperty(ctx, output, global, iterator_value, next_key, caller_function, caller_frame) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    if (!isCallableValue(iterator_next)) {
        return rejectCombinator(ctx, output, global, &capability, error.NotAFunction, caller_function, caller_frame);
    }
    // The combinator result array (Promise.all/allSettled) and the Promise.any
    // errors array (reuses this `values`) must carry %Array.prototype% so
    // `result instanceof Array` holds — qjs js_promise_all uses JS_NewArray,
    // not a null-proto object.
    const values = if (mode != .race) try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global)) else null;
    const state = if (values) |array| try promiseCombinatorState(ctx.runtime, capability.resolve, capability.reject, array) else null;

    var index: u32 = 0;
    while (true) {
        const step = combinatorIteratorStep(ctx, output, global, iterator_value, iterator_next, caller_function, caller_frame) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };
        if (step.done) break;

        if (state) |state_object| try combinatorCountElement(ctx.runtime, state_object, values.?, index);

        const on_fulfilled = switch (mode) {
            .all => try promiseCombinatorCallback(ctx.runtime, global, .all_resolve, state.?, index),
            .all_settled => try promiseCombinatorCallback(ctx.runtime, global, .all_settled_fulfill, state.?, index),
            .any, .race => capability.resolve,
        };
        const on_rejected = switch (mode) {
            .all => capability.reject,
            .all_settled => try promiseCombinatorCallback(ctx.runtime, global, .all_settled_reject, state.?, index),
            .any => try promiseCombinatorCallback(ctx.runtime, global, .any_reject, state.?, index),
            .race => capability.reject,
        };
        combinatorInvokeThen(ctx, output, global, constructor_value, promise_resolve, step.value, on_fulfilled, on_rejected, caller_function, caller_frame) catch |err| {
            try iterator_ops.iteratorCloseForThrow(ctx, output, global, iterator_value);
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };
        index += 1;
    }

    if (state) |state_object| {
        if (try combinatorDrainRemaining(ctx.runtime, state_object)) {
            switch (mode) {
                .all, .all_settled => {
                    _ = callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.resolve, &.{values.?.value()}, caller_function, caller_frame) catch |err| {
                        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
                    };
                },
                .any => {
                    const aggregate_error = try promiseAggregateError(ctx, global, values.?);
                    _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.reject, &.{aggregate_error}, caller_function, caller_frame);
                },
                .race => {},
            }
        }
    }

    return capability.promise;
}

pub fn promiseKeyedCombinatorCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    args: []const core.JSValue,
    all_settled: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // `promiseStaticCall` has already checked that `constructor_value` is a
    // constructor object.
    const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
    const promise_resolve = getValueProperty(ctx, output, global, constructor_value, core.atom.ids.resolve, caller_function, caller_frame) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    if (!isCallableValue(promise_resolve)) {
        return rejectCombinator(ctx, output, global, &capability, error.NotAFunction, caller_function, caller_frame);
    }

    const promises_value = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const promises = objectFromValue(promises_value) orelse {
        return rejectCombinator(ctx, output, global, &capability, error.NotAnObject, caller_function, caller_frame);
    };

    const own_keys = objectRestOwnKeys(ctx, output, global, promises) catch |err| {
        return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
    };
    defer core.Object.freeKeys(ctx.runtime, own_keys);
    // A Proxy ownKeys result lives only in this native list across the
    // traps and allocations below; keep its atoms alive.
    var own_keys_roots = core.runtime.rootAtomList(&own_keys);
    own_keys_roots.activate(ctx.runtime);
    defer own_keys_roots.deactivate(ctx.runtime);

    const keys = try core.Object.createArray(ctx.runtime, null);
    const values = try core.Object.createArray(ctx.runtime, null);
    const state = try promiseKeyedCombinatorState(ctx.runtime, capability.resolve, capability.reject, values, keys);

    var index: u32 = 0;
    for (own_keys) |key| {
        const desc = proxyAwareOwnPropertyDescriptor(ctx, output, global, promises, key, caller_function, caller_frame) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        } orelse continue;
        if (desc.enumerable != true) continue;

        const step_value = getValueProperty(ctx, output, global, promises_value, key, caller_function, caller_frame) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };

        const key_value = proxyTrapKeyValue(ctx.runtime, key) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };
        try promiseSetArrayIndex(ctx.runtime, keys, index, key_value);

        try combinatorCountElement(ctx.runtime, state, values, index);

        const on_fulfilled = if (all_settled)
            try promiseCombinatorCallback(ctx.runtime, global, .all_settled_keyed_fulfill, state, index)
        else
            try promiseCombinatorCallback(ctx.runtime, global, .all_keyed_resolve, state, index);
        const on_rejected = if (all_settled)
            try promiseCombinatorCallback(ctx.runtime, global, .all_settled_keyed_reject, state, index)
        else
            capability.reject;
        combinatorInvokeThen(ctx, output, global, constructor_value, promise_resolve, step_value, on_fulfilled, on_rejected, caller_function, caller_frame) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };
        index += 1;
    }

    if (try combinatorDrainRemaining(ctx.runtime, state)) {
        const keyed_result = try promiseKeyedResult(ctx.runtime, keys, values);
        _ = callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.resolve, &.{keyed_result}, caller_function, caller_frame) catch |err| {
            return rejectCombinator(ctx, output, global, &capability, err, caller_function, caller_frame);
        };
    }

    return capability.promise;
}

/// Per-method body for `Promise.resolve`, matching qjs
/// `js_promise_resolve(..., magic = 0)`. Keeping it separate prevents the
/// identity hot path from inheriting the combinator/reject/try/withResolvers
/// frame and register pressure of `promiseStaticCall`.
pub fn promiseResolveStaticCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (!constructor_value.is(.object)) return throwPromiseTypeError(ctx, global, "not an object");

    // qjs `js_promise_resolve` reads a native Promise's observable
    // `constructor` and returns an identity match before asking whether
    // `this_val` is a constructor. NewPromiseCapability performs that check
    // only after the identity arm misses. Besides matching the observable
    // getter/error order, this keeps the overwhelmingly common
    // `Promise.resolve(existingPromise)` path out of capability validation.
    const payload = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    if (try promiseResolveIdentity(ctx, output, global, constructor_value, payload, caller_function, caller_frame)) |same_promise| {
        return same_promise;
    }

    if (intrinsicPromisePrototype(ctx.runtime, global, constructor_value)) |prototype| {
        return settleFreshIntrinsicPromise(ctx, output, global, prototype, payload, false, caller_function, caller_frame);
    }
    if (!isConstructorLike(constructor_value)) return throwPromiseTypeError(ctx, global, "not a constructor");
    const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
    _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.resolve, &.{payload}, caller_function, caller_frame);
    return capability.promise;
}

pub fn promiseStaticCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    constructor_value: core.JSValue,
    args: []const core.JSValue,
    mode: PromiseStaticMode,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (!constructor_value.is(.object)) return throwPromiseTypeError(ctx, global, "not an object");
    if (!isConstructorLike(constructor_value)) return throwPromiseTypeError(ctx, global, "not a constructor");

    switch (mode) {
        .all => return promiseCombinatorCall(ctx, output, global, constructor_value, args, .all, caller_function, caller_frame),
        .all_keyed => return promiseKeyedCombinatorCall(ctx, output, global, constructor_value, args, false, caller_function, caller_frame),
        .race => return promiseCombinatorCall(ctx, output, global, constructor_value, args, .race, caller_function, caller_frame),
        .all_settled => return promiseCombinatorCall(ctx, output, global, constructor_value, args, .all_settled, caller_function, caller_frame),
        .all_settled_keyed => return promiseKeyedCombinatorCall(ctx, output, global, constructor_value, args, true, caller_function, caller_frame),
        .any => return promiseCombinatorCall(ctx, output, global, constructor_value, args, .any, caller_function, caller_frame),
        .reject => {
            const reason = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
            if (intrinsicPromisePrototype(ctx.runtime, global, constructor_value)) |prototype| {
                return settleFreshIntrinsicPromise(ctx, output, global, prototype, reason, true, caller_function, caller_frame);
            }
            const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
            _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.reject, &.{reason}, caller_function, caller_frame);
            return capability.promise;
        },
        .try_ => {
            const callback = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
            const callback_args = if (args.len >= 1) args[1..] else args[0..0];
            const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
            const callback_result = callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), callback, callback_args, caller_function, caller_frame) catch |err| {
                const reason = try promiseErrorValue(ctx, global, err);
                _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.reject, &.{reason}, caller_function, caller_frame);
                return capability.promise;
            };
            _ = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), capability.resolve, &.{callback_result}, caller_function, caller_frame);
            return capability.promise;
        },
        .with_resolvers => {
            const capability = try promiseCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
            const result = try core.Object.create(ctx.runtime, core.class.ids.object, objectPrototypeFromGlobal(ctx.runtime, global));
            errdefer core.Object.destroyFromHeader(ctx.runtime, result.gcHeader());
            try defineValueProperty(ctx.runtime, result, core.atom.ids.promise, capability.promise);
            try defineValueProperty(ctx.runtime, result, core.atom.ids.resolve, capability.resolve);
            try defineValueProperty(ctx.runtime, result, core.atom.ids.reject, capability.reject);
            return result.value();
        },
    }
}

pub const PromiseRejectionReason = struct {
    value: core.JSValue,
    from_exception: bool,

    pub fn commit(self: PromiseRejectionReason, ctx: *core.JSContext) void {
        if (self.from_exception and ctx.hasException()) ctx.clearException();
    }
};

pub fn promiseRejectionReason(
    ctx: *core.JSContext,
    global: *core.Object,
    err: anytype,
) HostError!PromiseRejectionReason {
    if (ctx.hasException()) {
        return .{
            .value = ctx.runtime.exception.value,
            .from_exception = true,
        };
    }

    const info = exception_ops.runtimeErrorInfo(err);
    const value = exception_ops.createNamedError(
        ctx,
        global,
        if (info) |known| known.name else "Error",
        if (info) |known| known.message else "",
    ) catch |create_err| {
        if (create_err == error.OutOfMemory) {
            // The executor/then callback has already run, so losing its abrupt
            // completion (or retrying it) is not an option.  Use the same
            // allocation-free recursive-OOM fallback as Promise jobs.
            if (ctx.preallocated_oom_error) |preallocated| return .{
                .value = preallocated,
                .from_exception = false,
            };
            return .{
                .value = core.JSValue.nullValue(),
                .from_exception = false,
            };
        }
        return @errorCast(create_err);
    };
    return .{
        .value = value,
        .from_exception = false,
    };
}

pub fn asyncFunctionStart(
    ctx: *core.JSContext,
    func: core.JSValue,
    current_function_value: core.JSValue,
    this_value: core.JSValue,
    args: []const core.JSValue,
    var_refs: []const *core.VarRef,
    output: ?*std.Io.Writer,
    global: *core.Object,
    call_entry_ctx: *core.JSContext,
    call_entry_global: *core.Object,
) HostError!core.JSValue {
    const promise = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(ctx.runtime, global));

    const continuation_value = try createGeneratorObject(
        ctx,
        func,
        current_function_value,
        this_value,
        args,
        var_refs,
        output,
        global,
        false,
        false,
        call_entry_ctx,
        call_entry_global,
    );
    const continuation = objectFromValue(continuation_value) orelse return error.TypeError;
    try continuation.setOptionalValueSlot(ctx.runtime, continuation.generatorAsyncPromiseSlot(), promise);

    try asyncFunctionRunAndSettle(
        call_entry_ctx,
        output,
        call_entry_global,
        continuation,
        null,
        false,
    );
    return promise;
}

pub fn asyncFunctionRunState(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    continuation: *core.Object,
    resume_value: ?core.JSValue,
    resume_rejected: bool,
) HostError!core.JSValue {
    if (continuation.generatorExecuting()) return error.TypeError;
    const function_value = continuation.generatorFunctionBytecode() orelse return error.TypeError;
    const fb = functionBytecodeFromValue(function_value) orelse return error.TypeError;
    var nested_stack = stack_mod.Stack.init(ctx.runtime, ctx.runtime.stackSize());
    defer continuation.finalizeGeneratorExecutionCompletion(ctx.runtime);
    defer nested_stack.deinit(ctx.runtime);

    call_runtime.setGeneratorResumeCompletion(continuation, if (resume_rejected) .throw else .next);
    continuation.generatorExecutingSlot().* = true;
    defer continuation.generatorExecutingSlot().* = false;

    const caller_global = ctx.global orelse global;
    const current_function_value = continuation.generatorCurrentFunction() orelse continuation.value();
    const fb_runtime_strict = fb.isStrictMode() or fb.runtimeStrictMode();
    const call_depth_guard = try vm_opcodes.enterCallDepth(ctx, caller_global, 0);
    defer call_depth_guard.deinit();
    try exception_ops.pollInterrupt(ctx, caller_global);
    // A plain async function of this job's realm whose frame is built --
    // parked at an `await`, or not started yet: run on the shells kept with
    // its execution record.
    if (fb.functionKind() == .async and !fb.isModule() and fb.realmContext() == ctx and ctx.global == caller_global and
        continuation.generatorExecutionState().has_frame)
    {
        return zjs_vm.resumeParkedAsyncFunction(
            ctx,
            caller_global,
            output,
            continuation,
            fb,
            current_function_value,
            continuation.generatorThis() orelse core.JSValue.undefinedValue(),
            resume_value orelse core.JSValue.undefinedValue(),
        );
    }
    return runWithCallEnvAfterInterruptPoll(.{
        .ctx = ctx,
        .stack = &nested_stack,
        .function = fb,
        .initial_this_value = continuation.generatorThis() orelse core.JSValue.undefinedValue(),
        .args = continuation.generatorArgs(),
        .var_refs = continuation.generatorCaptures(),
        .output = output,
        .global = caller_global,
        .strict_unresolved_get_var = fb_runtime_strict,
        .generator_state = continuation,
        .resume_value = resume_value,
        .current_function_value = current_function_value,
        .suspend_on_module_await = true,
        .call_depth_precharged = true,
    });
}

pub fn asyncFunctionRunAndSettle(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    continuation: *core.Object,
    resume_value: ?core.JSValue,
    resume_rejected: bool,
) HostError!void {
    const async_global = objectRealmGlobal(continuation) orelse global;
    var value = resume_value;
    var rejected = resume_rejected;
    while (true) {
        const failure = failure: {
            const result = asyncFunctionRunState(ctx, output, async_global, continuation, value, rejected) catch |err| break :failure err;
            if (!continuation.generatorJustYielded() or continuation.generatorDone()) {
                continuation.completeGeneratorExecution(ctx.runtime);
                try asyncFunctionSettle(ctx, output, async_global, continuation, result, false);
                asyncFunctionClearPromise(ctx.runtime, continuation);
                return;
            }
            asyncFunctionAwait(ctx, output, async_global, continuation, result) catch |err| {
                // Await step 2 (`? PromiseResolve`) throws at the await
                // point, where the function's own handlers can catch it.
                if (!exception_ops.isCatchableError(ctx, err)) break :failure err;
                value = try promiseErrorValue(ctx, async_global, err);
                rejected = true;
                continue;
            };
            return;
        };
        continuation.completeGeneratorExecution(ctx.runtime);
        const reason = try promiseErrorValue(ctx, async_global, failure);
        try asyncFunctionSettle(ctx, output, async_global, continuation, reason, true);
        clearHandledRejectionException(ctx);
        asyncFunctionClearPromise(ctx.runtime, continuation);
        return;
    }
}

pub fn clearHandledRejectionException(ctx: *core.JSContext) void {
    if (!ctx.hasUnhandledRejection() and ctx.hasException()) ctx.clearException();
}

pub const InternalAwaitTarget = union(enum) {
    async_function: *core.Object,
    async_generator: struct { gen: *core.Object, action: ResolveAction },
    disposable_stack: *core.Object,
    array_from_async: *core.Object,
};

fn internalAwaitTargetValue(target: InternalAwaitTarget) core.JSValue {
    return switch (target) {
        .async_function => |object| object.value(),
        .async_generator => |spec| spec.gen.value(),
        .disposable_stack => |object| object.value(),
        .array_from_async => |object| object.value(),
    };
}

/// PromiseResolve(%Promise%, value), then PerformPromiseThen with undefined
/// capabilities. The target value and both handlers share one root frame, so
/// creating the second handler cannot drop the first. Only `.async_function`
/// short-circuits an already-fulfilled native promise into one AsyncResume
/// job; the other targets always attach reactions.
pub fn awaitInternal(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    target: InternalAwaitTarget,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!void {
    var target_value = internalAwaitTargetValue(target);
    var awaited = value;
    var on_fulfilled = core.JSValue.undefinedValue();
    var on_rejected = core.JSValue.undefinedValue();
    var roots = core.runtime.rootValues(.{ &target_value, &awaited, &on_fulfilled, &on_rejected });
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    const promise_constructor = try promiseDefaultConstructor(ctx, global);
    awaited = try promiseResolveStaticCall(ctx, output, global, promise_constructor, &.{awaited}, caller_function, caller_frame);
    if (target == .async_function) {
        // PromiseResolve can run a constructor getter that settles its input.
        // Only the resulting fulfilled Promise has an immutable value ready for
        // direct scheduling. Pending/rejected keep the paired internal handlers.
        const fulfilled = if (objectFromValue(awaited)) |promise|
            promise.class_id == core.class.ids.promise and promise.promiseResult() != null and !promise.promiseIsRejected()
        else
            false;
        if (fulfilled) {
            // Await has no observable result capability: one typed FIFO entry is
            // the complete reaction. Prepare capacity while the source Promise
            // and continuation are rooted, then publish without allocating.
            const promise = objectFromValue(awaited).?;
            try ctx.runtime.job_queue.reserveEntries(1);
            ctx.runtime.job_queue.enqueueReserved(jobs_mod.Job.initAsyncResume(ctx, target_value, promise.promiseResult().?));
            return;
        }
    }
    try attachInternalAwait(ctx, global, awaited, &on_fulfilled, &on_rejected, target);
}

/// Attach the target's internal reaction pair. Callers root `awaited` and the
/// two handler slots. `completedReturn` uses this on an already-resolved
/// promise: a second PromiseResolve would re-read `constructor`.
fn attachInternalAwait(
    ctx: *core.JSContext,
    global: *core.Object,
    awaited: core.JSValue,
    on_fulfilled: *core.JSValue,
    on_rejected: *core.JSValue,
    target: InternalAwaitTarget,
) HostError!void {
    switch (target) {
        .async_function => |continuation| {
            on_fulfilled.* = try asyncFunctionResumeCallback(ctx.runtime, global, continuation, false);
            on_rejected.* = try asyncFunctionResumeCallback(ctx.runtime, global, continuation, true);
        },
        .async_generator => |spec| {
            on_fulfilled.* = try resolveFunction(ctx.runtime, global, spec.gen, spec.action, false);
            on_rejected.* = try resolveFunction(ctx.runtime, global, spec.gen, spec.action, true);
        },
        .disposable_stack => |stack| {
            on_fulfilled.* = try disposable_ops.asyncDisposableStackContinuation(ctx.runtime, global, stack, false);
            on_rejected.* = try disposable_ops.asyncDisposableStackContinuation(ctx.runtime, global, stack, true);
        },
        .array_from_async => |state| {
            on_fulfilled.* = try array_ops.fromAsyncContinuation(ctx.runtime, global, state, false);
            on_rejected.* = try array_ops.fromAsyncContinuation(ctx.runtime, global, state, true);
        },
    }
    // qjs js_async_function_resume: internal perform_promise_then, never a
    // user-visible Promise.prototype.then read.
    try performPromiseThen(ctx, awaited, on_fulfilled.*, on_rejected.*, core.JSValue.undefinedValue(), core.JSValue.undefinedValue());
}

pub fn asyncFunctionAwait(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    continuation: *core.Object,
    awaited_value: core.JSValue,
) HostError!void {
    try awaitInternal(ctx, output, global, awaited_value, .{ .async_function = continuation }, null, null);
}

test "fulfilled await preparation OOM never publishes a partial FIFO job" {
    var failures: usize = 0;
    var successes: usize = 0;
    for ([_]usize{ 0, 40, 80, 160, 240, 320, 640, 1280 }) |allowance| {
        const rt = try core.JSRuntime.create(std.testing.allocator, .{});
        defer rt.destroy();
        const ctx = try core.JSContext.create(rt, .{});
        defer ctx.destroy();
        const global = try testStandardGlobal(ctx);
        var continuation = (try core.Object.create(rt, core.class.ids.object, null)).value();
        var awaited = core.JSValue.undefinedValue();
        var roots = core.runtime.rootValues(.{ &continuation, &awaited });
        roots.activate(rt);
        defer roots.deactivate(rt);
        awaited = try core.promise.fulfilledWithPrototype(ctx, core.JSValue.int32(42), promisePrototypeFromGlobal(rt, global));
        // Prime the intrinsic, but leave the FIFO empty so the allocation
        // limit tests the remaining preparation failure: queue storage.
        _ = try promiseDefaultConstructor(ctx, global);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.capacity);
        rt.suppressLimitCollectionForTest(true);
        defer rt.suppressLimitCollectionForTest(false);
        rt.setNativeBytesLimitForTest(rt.allocation_diagnostics.allocated_bytes + allowance);
        defer rt.setNativeBytesLimitForTest(null);
        asyncFunctionAwait(ctx, null, global, try core.Object.expect(continuation), awaited) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 0), rt.job_queue.jobs.len);
            try std.testing.expectEqual(@as(usize, 0), rt.job_queue.reserved_entries);
            try std.testing.expectEqual(@as(?i32, 42), (try core.Object.expect(awaited)).promiseResult().?.as(.int));
            failures += 1;
            continue;
        };
        successes += 1;
        try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.reserved_entries);
    }
    try std.testing.expect(failures > 0);
    try std.testing.expect(successes > 0);
}

pub fn asyncFunctionResumeCallback(
    rt: *core.JSRuntime,
    global: *core.Object,
    continuation: *core.Object,
    rejected: bool,
) !core.JSValue {
    var rooted_continuation: ?*core.Object = continuation;
    var roots = core.runtime.rootObjects(.{&rooted_continuation});
    roots.activate(rt);
    defer roots.deactivate(rt);

    // qjs js_async_function_resolve_create: internal Await handlers carry
    // only the continuation; the class distinguishes fulfillment/rejection.
    // User thenables receive separate, fully described resolving functions.
    const prototype = object_ops.functionPrototypeForRealm(rt, global) orelse return error.InvalidBuiltinRegistry;
    const class_id = if (rejected) core.class.ids.async_function_reject else core.class.ids.async_function_resolve;
    const callback = try core.Object.create(rt, class_id, prototype);
    callback.setAsyncResumeContinuation(rt, rooted_continuation);
    return callback.value();
}

fn asyncResumeJobCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    payload: *const jobs_mod.AsyncResumePayload,
) HostError!void {
    // No entry poll of its own: the resume path polls inside, where an
    // interrupt settles the function's promise instead of abandoning it.
    const continuation = objectFromValue(payload.continuation).?;
    try asyncFunctionRunAndSettle(ctx, output, global, continuation, payload.value, false);
}

pub fn asyncFunctionResumeCallbackCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
) HostError!?core.JSValue {
    const continuation = function_object.asyncResumeContinuation() orelse return null;
    const rejected = function_object.class_id == core.class.ids.async_function_reject;
    const resume_value = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    if (continuation.class_id == core.class.ids.async_generator) {
        const action: ResolveAction = @enumFromInt(function_object.asyncResumeAction());
        return asyncGeneratorResolve(ctx, output, global, continuation, action, rejected, resume_value);
    }
    try asyncFunctionRunAndSettle(ctx, output, objectRealmGlobal(continuation) orelse global, continuation, resume_value, rejected);
    return core.JSValue.undefinedValue();
}

test "async resume callbacks keep only internal state and trace their continuation" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    const function_proto = object_ops.functionPrototypeForRealm(ctx.runtime, global).?;
    const marker_key = try rt.internAtom("continuation-marker");

    for ([_]bool{ false, true }) |rejected| {
        var continuation: ?*core.Object = try core.Object.create(rt, core.class.ids.object, null);
        var callback: ?*core.Object = null;
        var roots = core.runtime.rootObjects(.{ &continuation, &callback });
        roots.activate(rt);
        defer roots.deactivate(rt);
        const marker = try rt.atoms.newValueSymbol("async-resume-continuation-root");
        try continuation.?.defineOwnProperty(rt, marker_key, core.Descriptor.data(try rt.symbolValue(marker), .all));
        const old_threshold = rt.gcThreshold();
        rt.setGCThreshold(0);
        defer rt.setGCThreshold(old_threshold);
        callback = try core.Object.expect(try asyncFunctionResumeCallback(rt, global, continuation.?, rejected));

        try std.testing.expectEqual(if (rejected) core.class.ids.async_function_reject else core.class.ids.async_function_resolve, callback.?.class_id);
        try std.testing.expectEqual(core.class.PayloadKind.none, callback.?.flags.class_payload_kind);
        try std.testing.expect(call_runtime.isCallableValue(callback.?.value()));
        try std.testing.expect(call_runtime.isCallableValue(callback.?.value()));
        try std.testing.expect(!call_runtime.isConstructorLike(callback.?.value()));
        try std.testing.expect(callback.?.externalClassPayload() == null);
        try std.testing.expect(callback.?.externalClassPayloadConst() == null);
        try std.testing.expect(!core.Object.payloadKindNeedsFinalizer(callback.?.class_id, callback.?.flags.class_payload_kind));
        try std.testing.expectEqual(function_proto, callback.?.getPrototype().?);
        try std.testing.expectEqual(@as(u32, 0), callback.?.shape_ref.prop_count);
        try std.testing.expect(callback.?.functionRealmGlobalPtr() == null);
        try std.testing.expectEqual(core.atom.null_atom, callback.?.nativeDispatchName());

        // The callback must be the sole root of its continuation at this boundary.
        continuation = null;
        _ = try rt.collectForTest();
        try std.testing.expect(rt.atoms.name(marker) != null);
        const retained = callback.?.asyncResumeContinuation().?;
        try std.testing.expectEqual(marker, (try retained.getProperty(marker_key)).asSymbolAtom().?);
        callback = null;
        _ = try rt.collectForTest();
        try std.testing.expect(rt.atoms.name(marker) == null);
    }
}

test "async resume callback allocation failure preserves its continuation" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    var continuation: ?*core.Object = try core.Object.create(rt, core.class.ids.object, null);
    var roots = core.runtime.rootObjects(.{&continuation});
    roots.activate(rt);
    defer roots.deactivate(rt);
    const marker_key = try rt.internAtom("continuation-marker");
    try continuation.?.defineOwnProperty(rt, marker_key, core.Descriptor.data(core.JSValue.int32(42), .all));
    // The object boundary may collect unrelated bootstrap garbage first;
    // zero keeps the allocation forbidden even after that reclamation.
    rt.setNativeBytesLimitForTest(0);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, asyncFunctionResumeCallback(rt, global, continuation.?, false));
    rt.setNativeBytesLimitForTest(null);
    _ = try rt.collectForTest();
    try std.testing.expectEqual(@as(?i32, 42), (try continuation.?.getProperty(marker_key)).as(.int));
    const callback = try core.Object.expect(try asyncFunctionResumeCallback(rt, global, continuation.?, true));
    try std.testing.expectEqual(continuation.?, callback.asyncResumeContinuation().?);
}

test "async resume callback continuation barrier preserves young state" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    const initial = try core.Object.create(rt, core.class.ids.object, null);
    var callback: ?*core.Object = try core.Object.expect(try asyncFunctionResumeCallback(rt, global, initial, false));
    var roots = core.runtime.rootObjects(.{&callback});
    roots.activate(rt);
    defer roots.deactivate(rt);
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(!callback.?.gcHeader().metaConst().flags.young);

    const young = try core.Object.create(rt, core.class.ids.object, null);
    try std.testing.expect(young.gcHeader().metaConst().flags.young);
    callback.?.setAsyncResumeContinuation(rt, young);
    try std.testing.expect(rt.gc.generation.remembered.contains(@intFromPtr(callback.?.gcHeader())));
    // Declared-only collection cannot rescue young through this Zig local.
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(rt.ownsObject(young));
    try std.testing.expectEqual(young, callback.?.asyncResumeContinuation().?);

    const removed = try core.Object.create(rt, core.class.ids.object, null);
    callback.?.setAsyncResumeContinuation(rt, removed);
    callback.?.setAsyncResumeContinuation(rt, null);
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(!rt.ownsObject(removed));
}

/// Settle a rooted ordinary-frame async result without a generator carrier.
pub fn settleAsyncPromise(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, promise: core.JSValue, value: core.JSValue, rejected: bool) HostError!void {
    var rooted_promise = promise;
    var rooted_value = value;
    var roots = core.runtime.rootValues(.{ &rooted_promise, &rooted_value });
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const target = objectFromValue(rooted_promise) orelse return error.TypeError;
    std.debug.assert(target.class_id == core.class.ids.promise);
    try exception_ops.pollInterrupt(ctx, global);
    const view = try builtin_dispatch.CallRealmView.caller(ctx);
    _ = try resolvePromiseWithState(view.realm, output, view.global, target, null, rooted_value, rejected, null, null, null);
}

pub fn asyncFunctionSettle(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    continuation: *core.Object,
    value: core.JSValue,
    rejected: bool,
) HostError!void {
    var rooted_value = value;
    var rooted_continuation = continuation.value();
    var promise_value = continuation.generatorAsyncPromise() orelse return error.TypeError;
    var root_frame = core.runtime.rootValues(.{ &rooted_value, &rooted_continuation, &promise_value });
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    const target = objectFromValue(promise_value) orelse return error.TypeError;
    std.debug.assert(target.class_id == core.class.ids.promise);
    // Preserve the former JS_Call entry poll and C_FUNCTION_DATA caller realm.
    // The fresh internal resolver had no private function-realm override; its
    // self-resolution error therefore also used this caller view. No resolver
    // can expose this invocation's fresh once state, so it needs no heap cell.
    // Observing a then getter still reserves durable FIFO ownership first;
    // the eventual thenable job creates its own externally shared once state.
    try exception_ops.pollInterrupt(ctx, global);
    const view = try builtin_dispatch.CallRealmView.caller(ctx);
    _ = try resolvePromiseWithState(view.realm, output, view.global, target, null, rooted_value, rejected, null, null, null);
}

test "asyncFunctionSettle roots continuation target and result through interrupt GC" {
    const Probe = struct {
        calls: usize = 0,

        fn run(rt: *core.JSRuntime, user_context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(user_context.?));
            self.calls += 1;
            _ = rt.collectForTest() catch |err| std.debug.panic("collectForTest: {s}", .{@errorName(err)});
            return false;
        }
    };
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    var promise_value = core.JSValue.undefinedValue();
    var continuation_value = core.JSValue.undefinedValue();
    var result_value = core.JSValue.undefinedValue();
    var setup_roots = core.runtime.rootValues(.{ &promise_value, &continuation_value, &result_value });
    setup_roots.activate(rt);
    var setup_active = true;
    defer if (setup_active) setup_roots.deactivate(rt);
    promise_value = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, global));
    const target = objectFromValue(promise_value).?;
    const continuation = try core.Object.create(rt, core.class.ids.generator, null);
    continuation_value = continuation.value();
    try continuation.setOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot(), promise_value);
    const symbol_atom = try rt.atoms.newValueSymbol("interrupt-async-settle-symbol");
    result_value = try rt.symbolValue(symbol_atom);

    // Remove setup roots so only the callee can keep these values alive.
    // Declared-root collection ignores the native pointer locals above.
    setup_roots.deactivate(rt);
    setup_active = false;
    var probe = Probe{};
    rt.setInterruptHandler(Probe.run, &probe);
    defer rt.setInterruptHandler(null, null);
    ctx.interrupt_counter = 1;
    try asyncFunctionSettle(ctx, null, global, continuation, result_value, false);

    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(rt.ownsObject(continuation));
    try std.testing.expect(rt.ownsObject(target));
    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    try std.testing.expectEqual(symbol_atom, target.promiseResult().?.asSymbolAtom().?);
    _ = try rt.collectForTest();
    try std.testing.expect(!rt.ownsObject(continuation));
    try std.testing.expect(!rt.ownsObject(target));
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

test "asyncFunctionSettle needs no allocation for scalar completion" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    var promise_value = core.JSValue.undefinedValue();
    var continuation_value = core.JSValue.undefinedValue();
    var roots = core.runtime.rootValues(.{ &promise_value, &continuation_value });
    roots.activate(rt);
    defer roots.deactivate(rt);
    for ([_]bool{ false, true }) |rejected| {
        promise_value = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, global));
        const continuation = try core.Object.create(rt, core.class.ids.generator, null);
        continuation_value = continuation.value();
        try continuation.setOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot(), promise_value);
        _ = try rt.collectForTest();
        rt.suppressLimitCollectionForTest(true);
        defer rt.suppressLimitCollectionForTest(false);
        const allocated = rt.allocation_diagnostics.allocated_bytes;
        rt.setNativeBytesLimitForTest(allocated);
        defer rt.setNativeBytesLimitForTest(null);
        // Keep this an allocation test; interrupt-triggered collection has
        // its own coverage and must not release memory to hide an allocation.
        ctx.interrupt_counter = core.JSContext.interrupt_counter_reset;
        try asyncFunctionSettle(ctx, null, global, continuation, core.JSValue.int32(42), rejected);
        const target = objectFromValue(promise_value).?;
        try std.testing.expectEqual(@as(?i32, 42), target.promiseResult().?.as(.int));
        try std.testing.expectEqual(rejected, target.promiseIsRejected());
        try std.testing.expectEqual(allocated, rt.allocation_diagnostics.allocated_bytes);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.jobs.len);
    }
}

test "asyncFunctionSettle fits the allocation budget of its shared state" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    // Warm metadata and allocator classes before pricing the one completion.
    const promise = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, global));
    var promise_root = promise;
    var roots = core.runtime.rootValues(.{&promise_root});
    roots.activate(rt);
    defer roots.deactivate(rt);
    _ = try createPromiseResolvingPair(rt, global, promise);
    const continuation = try core.Object.create(rt, core.class.ids.generator, null);
    try continuation.setOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot(), promise);

    rt.suppressLimitCollectionForTest(true);
    defer rt.suppressLimitCollectionForTest(false);
    const allocated = rt.allocation_diagnostics.allocated_bytes;
    rt.setNativeBytesLimitForTest(allocated + 1024);
    defer rt.setNativeBytesLimitForTest(null);
    try asyncFunctionSettle(ctx, null, global, continuation, core.JSValue.int32(42), false);
    const target = objectFromValue(promise).?;
    try std.testing.expectEqual(@as(?i32, 42), target.promiseResult().?.as(.int));
    try std.testing.expect(!target.promiseIsRejected());
}

test "asyncFunctionSettle transfers getter OOM completion to FIFO exactly once" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    defer rt.setNativeBytesLimitForTest(null);

    var target_value = core.JSValue.undefinedValue();
    var continuation_value = core.JSValue.undefinedValue();
    var thenable_value = core.JSValue.undefinedValue();
    var roots = core.runtime.rootValues(.{ &target_value, &continuation_value, &thenable_value });
    roots.activate(rt);
    defer roots.deactivate(rt);
    const target = try core.Object.create(rt, core.class.ids.promise, null);
    target_value = target.value();
    try appendDummyPromiseReaction(rt, target);
    const continuation = try core.Object.create(rt, core.class.ids.generator, null);
    continuation_value = continuation.value();
    try continuation.setOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot(), target_value);
    const thenable = try core.Object.create(rt, core.class.ids.object, null);
    thenable_value = thenable.value();
    var probe = PromiseJobOomProbe{ .fail = false };
    const getter = try promiseJobOomProbeFunction(ctx, &probe, "asyncThenGetterOomProbe");
    try thenable.defineOwnProperty(rt, core.atom.ids.then, core.Descriptor.accessor(getter, core.JSValue.undefinedValue(), .{ .enumerable = true, .configurable = true }));

    try asyncFunctionSettle(ctx, null, global, continuation, thenable_value, false);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(target.promiseResult() == null);
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.Kind.promise_settlement, std.meta.activeTag(rt.job_queue.jobs[0].payload));
    // The temporary once state and continuation may die. The FIFO owns the
    // target and observed completion; retrying must not read the getter again.
    continuation_value = core.JSValue.undefinedValue();
    thenable_value = core.JSValue.undefinedValue();
    _ = try rt.collectForTest();
    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expect(target.promiseResult().?.sameValue(thenable.value()));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.empty, try drainOnePendingJob(ctx, null));
}

test "asyncFunctionSettle roots direct symbol result before promise stores it" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    const ctx = try core.JSContext.create(rt, .{});
    const global = try testStandardGlobal(ctx);
    const continuation = try core.Object.create(rt, core.class.ids.generator, null);
    defer {
        ctx.destroy();
        rt.destroy();
    }

    const promise = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, global));
    try continuation.setOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot(), promise);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-async-settle-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);
    const settle_value = try rt.symbolValue(symbol_atom);
    try asyncFunctionSettle(ctx, null, global, continuation, settle_value, false);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const promise_object = objectFromValue(promise) orelse return error.TypeError;
    const result = promise_object.promiseResult() orelse return error.TypeError;
    try std.testing.expectEqual(symbol_atom, result.asSymbolAtom().?);

    try promise_object.setPromiseResult(rt, null);
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

pub fn asyncFunctionClearPromise(rt: *core.JSRuntime, continuation: *core.Object) void {
    continuation.clearOptionalValueSlot(rt, continuation.generatorAsyncPromiseSlot());
}

/// `%AsyncGeneratorPrototype%.next` / `return` / `throw`: enqueue and return
/// the request promise; a call arriving while EXECUTING only appends
/// (js_async_generator_next).
pub fn asyncGeneratorMethodCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    completion: ResumeCompletion,
) HostError!core.JSValue {
    const generator = asyncGeneratorReceiver(receiver) orelse return asyncGeneratorRejectedTypeError(ctx, global);
    return asyncGeneratorEnqueue(ctx, output, global, generator, args, completion);
}

pub fn asyncGeneratorReceiver(value: core.JSValue) ?*core.Object {
    const object = objectFromValue(value) orelse return null;
    return if (object.class_id == core.class.ids.async_generator) object else null;
}

fn rejectWithIntrinsicPromise(ctx: *core.JSContext, global: *core.Object, err: HostError) HostError!core.JSValue {
    return rejectedPromiseForRuntimeError(ctx, global, err, promisePrototypeFromGlobal(ctx.runtime, global));
}

pub fn asyncGeneratorRejectedTypeError(ctx: *core.JSContext, global: *core.Object) !core.JSValue {
    return rejectWithIntrinsicPromise(ctx, global, error.NotAGenerator);
}

pub const AsyncFromSyncIteratorMethod = enum { next, return_, throw };

pub fn asyncFromSyncIteratorMethodCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    method: AsyncFromSyncIteratorMethod,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const wrapper = objectFromValue(receiver) orelse return error.TypeError;
    if (wrapper.class_id != core.class.ids.async_from_sync_iterator) return error.TypeError;
    const sync_iterator = (wrapper.iteratorTargetSlot().*) orelse return error.TypeError;
    return switch (method) {
        .next => try asyncFromSyncIteratorNext(ctx, output, global, wrapper, sync_iterator, args, caller_function, caller_frame),
        .return_ => try asyncFromSyncIteratorReturn(ctx, output, global, sync_iterator, args, caller_function, caller_frame),
        .throw => try asyncFromSyncIteratorThrow(ctx, output, global, sync_iterator, args, caller_function, caller_frame),
    };
}

/// `%AsyncFromSyncIteratorPrototype%.throw` (§27.1.5.2.3). `.throw` is re-read
/// per call. Absent/null is a protocol TypeError after IteratorClose; a
/// present non-callable is GetMethod's TypeError and does not close.
pub fn asyncFromSyncIteratorThrow(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    sync_iterator: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const throw_method = getValueProperty(ctx, output, global, sync_iterator, core.atom.ids.throw, caller_function, caller_frame) catch |err| {
        return rejectWithIntrinsicPromise(ctx, global, err);
    };
    if (throw_method.is(.undefined_value) or throw_method.is(.null_value)) {
        // Step 8: IteratorClose, then a fresh TypeError. The message is
        // implementation-defined ("throw is not a method"). This is not
        // `return`: a missing `return` fulfills `{value, done: true}`
        // (§27.1.5.2.2 step 8). A present non-callable is GetMethod's
        // "not a function" and skips this close.
        iterator_ops.iteratorClose(ctx, output, global, sync_iterator, caller_function, caller_frame) catch |err| {
            return rejectWithIntrinsicPromise(ctx, global, err);
        };
        const reason = try exception_ops.createNamedError(ctx, global, "TypeError", "throw is not a method");
        return core.promise.rejectedWithPrototype(ctx, reason, promisePrototypeFromGlobal(ctx.runtime, global));
    }
    if (!isCallableValue(throw_method)) {
        // GetMethod throws before step 8. Same error as a non-callable
        // `return`, and IteratorClose does not run.
        return rejectWithIntrinsicPromise(ctx, global, error.NotAFunction);
    }
    const result = if (args.len > 0)
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, throw_method, args[0..1], caller_function, caller_frame)
    else
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, throw_method, &.{}, caller_function, caller_frame);
    const throw_result = result catch |err| {
        return rejectWithIntrinsicPromise(ctx, global, err);
    };
    return asyncFromSyncIteratorContinuation(ctx, output, global, throw_result, sync_iterator, true, caller_function, caller_frame);
}

/// The onRejected close-wrap reaction (js_async_from_sync_iterator_close_wrap,
/// quickjs.c): re-throw the reason, close the sync iterator with
/// the exception pending (close errors swallowed), and propagate the rejection.
pub fn asyncFromSyncIteratorCloseWrap(
    rt: *core.JSRuntime,
    global: *core.Object,
    sync_iterator: core.JSValue,
) !core.JSValue {
    const callback_object = try builtin_glue.createInternalCallback(rt, global, 1, .async_from_sync_iterator_close_wrap);
    try callback_object.setOptionalValueSlot(rt, try callback_object.functionAsyncContinuationSlot(rt), sync_iterator);
    return callback_object.value();
}

pub fn asyncFromSyncIteratorCloseWrapCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
) HostError!?core.JSValue {
    const sync_iterator = function_object.functionAsyncContinuation() orelse return null;
    const reason = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    // JS_IteratorClose(…, TRUE): the close runs with the exception logically
    // pending — its own result and failures are discarded.
    try iterator_ops.iteratorCloseForThrow(ctx, output, global, sync_iterator);
    _ = ctx.throwValue(reason);
    return error.JSException;
}

pub fn asyncFromSyncIteratorNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    wrapper: *core.Object,
    sync_iterator: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const next_method = if (wrapper.iteratorNext()) |stored| stored else blk: {
        const next_key = core.atom.ids.next;
        const method = try getValueProperty(ctx, output, global, sync_iterator, next_key, caller_function, caller_frame);
        if (!isCallableValue(method)) return error.TypeError;
        break :blk method;
    };
    // A pristine builtin sync iterator stepped with no argument (for-await
    // over an array) advances natively: no call, no result object, and the
    // two reads of that object are the step's own fields.
    if (args.len == 0 and isArrayIteratorWithIntrinsicNext(sync_iterator, next_method)) {
        // The capability first, as the specification orders it, so the
        // stepped value is never held across its allocation.
        const capability = try asyncFromSyncCapability(ctx, output, global, caller_function, caller_frame);
        const fields: AsyncFromSyncIteratorFields = fields: {
            const native_step = native: {
                exception_ops.pollNativeLoop(ctx, global) catch |err| break :native err;
                break :native iterator_ops.builtinIteratorStep(ctx, output, global, sync_iterator, next_method);
            } catch |err| {
                try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
                return capability.promise;
            };
            if (native_step) |step| break :fields .{ .done = step.done, .value = step.value };
            // Not one the native step takes after all: the call and its
            // two reads, under the capability already made.
            const called = callValueOrBytecodeRoot(ctx, output, global, sync_iterator, next_method, &.{}, caller_function, caller_frame) catch |err| {
                try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
                return capability.promise;
            };
            break :fields asyncFromSyncIteratorFields(ctx, output, global, called, caller_function, caller_frame) catch |err| {
                try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
                return capability.promise;
            };
        };
        return asyncFromSyncIteratorContinuationFields(ctx, output, global, &capability, fields, sync_iterator, true, caller_function, caller_frame);
    }
    const result = if (args.len > 0)
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, next_method, args[0..1], caller_function, caller_frame)
    else
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, next_method, &.{}, caller_function, caller_frame);
    const next_result = result catch |err| {
        return rejectWithIntrinsicPromise(ctx, global, err);
    };
    return asyncFromSyncIteratorContinuation(ctx, output, global, next_result, sync_iterator, true, caller_function, caller_frame);
}

/// An Array Iterator whose `next` is still the intrinsic one: what
/// `iterator_ops.builtinIteratorStep` advances without a call.
fn isArrayIteratorWithIntrinsicNext(iterator_value: core.JSValue, next_method: core.JSValue) bool {
    const iterator = objectFromValue(iterator_value) orelse return false;
    if (iterator.class_id != core.class.ids.array_iterator) return false;
    const next_function = objectFromValue(next_method) orelse return false;
    return next_function.isArrayIteratorNextFunction();
}

pub fn asyncFromSyncIteratorReturn(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    sync_iterator: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // GetMethod failures go through IfAbruptRejectPromise.
    const return_method = getValueProperty(ctx, output, global, sync_iterator, core.atom.ids.return_, caller_function, caller_frame) catch |err| {
        return rejectWithIntrinsicPromise(ctx, global, err);
    };
    if (return_method.is(.undefined_value) or return_method.is(.null_value)) {
        // §27.1.5.2.2 step 8: complete with the value passed to return().
        const done_value = if (args.len > 0) args[0] else core.JSValue.undefinedValue();
        const done_result = try createIteratorResult(ctx.runtime, global, done_value, true);
        return core.promise.fulfilledWithPrototype(ctx, done_result, promisePrototypeFromGlobal(ctx.runtime, global));
    }
    if (!isCallableValue(return_method)) {
        return rejectWithIntrinsicPromise(ctx, global, error.NotAFunction);
    }
    const result = if (args.len > 0)
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, return_method, args[0..1], caller_function, caller_frame)
    else
        callValueOrBytecodeRoot(ctx, output, global, sync_iterator, return_method, &.{}, caller_function, caller_frame);
    const return_result = result catch |err| {
        return rejectWithIntrinsicPromise(ctx, global, err);
    };
    return asyncFromSyncIteratorContinuation(ctx, output, global, return_result, sync_iterator, false, caller_function, caller_frame);
}

pub fn asyncFromSyncIteratorContinuation(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    result: core.JSValue,
    sync_iterator: core.JSValue,
    close_on_rejection: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const capability = try asyncFromSyncCapability(ctx, output, global, caller_function, caller_frame);

    const fields = asyncFromSyncIteratorFields(ctx, output, global, result, caller_function, caller_frame) catch |err| {
        try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
        return capability.promise;
    };
    return asyncFromSyncIteratorContinuationFields(ctx, output, global, &capability, fields, sync_iterator, close_on_rejection, caller_function, caller_frame);
}

/// The promise an %AsyncFromSyncIteratorPrototype% method returns, with the
/// way to settle it. NewPromiseCapability(%Promise%) runs no user code, so
/// for the realm's intrinsic constructor it is just the promise: reactions
/// name it as their intrinsic capability and abrupt completions reject it
/// through the internal resolution algorithm, with no resolving-function
/// pair per step. `generic` is the pair for a global whose %Promise% cannot
/// be taken that way.
const AsyncFromSyncCapability = struct {
    promise: core.JSValue,
    generic: ?PromiseCapabilityVm = null,

    fn rejectForError(
        self: *const AsyncFromSyncCapability,
        ctx: *core.JSContext,
        output: ?*std.Io.Writer,
        global: *core.Object,
        err: HostError,
        caller_function: ?*const bytecode.FunctionBytecode,
        caller_frame: ?*frame_mod.Frame,
    ) !void {
        if (self.generic) |generic| return promiseRejectCapabilityForError(ctx, output, global, generic.reject, err, caller_function, caller_frame);
        const reason = try promiseErrorValue(ctx, global, err);
        _ = try resolvePromiseWithState(ctx, output, global, objectFromValue(self.promise).?, null, reason, true, null, caller_function, caller_frame);
    }
};

fn asyncFromSyncCapability(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !AsyncFromSyncCapability {
    const constructor = try promiseDefaultConstructor(ctx, global);
    if (intrinsicPromisePrototype(ctx.runtime, global, constructor)) |prototype| {
        return .{ .promise = try core.promise.constructWithPrototype(ctx, prototype) };
    }
    const generic = try promiseCapability(ctx, output, global, constructor, caller_function, caller_frame);
    return .{ .promise = generic.promise, .generic = generic };
}

/// AsyncFromSyncIteratorContinuation from the point where the result's
/// `done` and `value` are in hand and `capability` exists.
fn asyncFromSyncIteratorContinuationFields(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    capability: *const AsyncFromSyncCapability,
    fields: AsyncFromSyncIteratorFields,
    sync_iterator: core.JSValue,
    close_on_rejection: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const promise_constructor = try promiseDefaultConstructor(ctx, global);
    const value_wrapper_promise = promiseResolveStaticCall(ctx, output, global, promise_constructor, &.{fields.value}, caller_function, caller_frame) catch |err| {
        // PromiseResolve threw: close the sync iterator with the exception
        // pending, then reject.
        if (close_on_rejection and !fields.done) {
            try iterator_ops.iteratorCloseForThrow(ctx, output, global, sync_iterator);
        }
        try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
        return capability.promise;
    };

    const unwrap = try asyncFromSyncIteratorUnwrap(ctx.runtime, global, fields.done);

    // onRejected close-wrap only when `!done && magic != GEN_MAGIC_RETURN`
    const close_wrap: core.JSValue = if (close_on_rejection and !fields.done)
        try asyncFromSyncIteratorCloseWrap(ctx.runtime, global, sync_iterator)
    else
        core.JSValue.undefinedValue();

    const then_result = if (capability.generic) |generic|
        performPromiseThen(ctx, value_wrapper_promise, unwrap, close_wrap, generic.resolve, generic.reject)
    else
        performPromiseThenForIntrinsic(ctx, global, value_wrapper_promise, unwrap, close_wrap, capability.promise);
    then_result catch |err| {
        try capability.rejectForError(ctx, output, global, err, caller_function, caller_frame);
        return capability.promise;
    };
    return capability.promise;
}

const AsyncFromSyncIteratorFields = struct {
    done: bool,
    value: core.JSValue,
};

fn asyncFromSyncIteratorFields(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    result: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !AsyncFromSyncIteratorFields {
    const result_object = try property_ops.expectObject(result);
    // Plain data on the result (what every builtin iterator returns) is a
    // slot read; anything else is the observable Get.
    const done_value = plainDataValueForFastPath(result_object, core.atom.ids.done) orelse
        try getValueProperty(ctx, output, global, result, core.atom.ids.done, caller_function, caller_frame);
    const value = plainDataValueForFastPath(result_object, core.atom.ids.value) orelse
        try getValueProperty(ctx, output, global, result, core.atom.ids.value, caller_function, caller_frame);
    return .{ .done = valueTruthy(done_value), .value = value };
}

const AsyncFromSyncUnwrap = enum(u8) {
    /// Rare-slot default: the callback is not an unwrap reaction.
    none = 0,
    done_false = 1,
    done_true = 2,
    /// %AsyncIteratorPrototype%[@@asyncDispose] fulfills with undefined.
    to_undefined = 3,
};

pub fn asyncFromSyncIteratorUnwrap(
    rt: *core.JSRuntime,
    global: *core.Object,
    done: bool,
) !core.JSValue {
    const callback_object = try builtin_glue.createInternalCallback(rt, global, 1, .async_from_sync_iterator_unwrap);
    (try callback_object.functionAsyncFromSyncUnwrapDoneSlot(rt)).* = @intFromEnum(if (done) AsyncFromSyncUnwrap.done_true else AsyncFromSyncUnwrap.done_false);
    return callback_object.value();
}

/// The `unwrap` closure of %AsyncIteratorPrototype%[@@asyncDispose]
/// (§27.1.4.1 step 6.e): fulfils with undefined whatever `return()` gave.
pub fn asyncIteratorDisposeUnwrap(rt: *core.JSRuntime, global: *core.Object) !core.JSValue {
    const callback_object = try builtin_glue.createInternalCallback(rt, global, 1, .async_from_sync_iterator_unwrap);
    (try callback_object.functionAsyncFromSyncUnwrapDoneSlot(rt)).* = @intFromEnum(AsyncFromSyncUnwrap.to_undefined);
    return callback_object.value();
}

pub fn asyncFromSyncIteratorUnwrapCall(
    ctx: *core.JSContext,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
) !?core.JSValue {
    const mode = std.enums.fromInt(AsyncFromSyncUnwrap, function_object.functionAsyncFromSyncUnwrapDone()) orelse return error.TypeError;
    switch (mode) {
        .none => return null,
        .to_undefined => return core.JSValue.undefinedValue(),
        .done_false, .done_true => {
            const payload = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
            return try createIteratorResult(ctx.runtime, global, payload, mode == .done_true);
        },
    }
}

test "async-from-sync throw distinguishes a missing method from a non-callable one" {
    const Probe = struct {
        fn closeThunk(ctx: *core.JSContext, _: core.JSValue, _: [*]const core.JSValue, _: u32, entry: *const core.NativeEntry, _: ?*core.Object) callconv(.c) core.JSValue {
            const flag: *bool = @ptrCast(@alignCast(entry.state.?));
            flag.* = true;
            const obj = core.Object.createPlainObject(ctx.runtime, null) catch {
                return @import("builtin_dispatch.zig").embedderErrorToValue(ctx, error.OutOfMemory);
            };
            return obj.value();
        }

        fn rejectionMessage(rt: *core.JSRuntime, ctx: *core.JSContext, global: *core.Object, promise_value: core.JSValue) ![]u8 {
            const promise = try core.Object.expect(promise_value);
            try std.testing.expect(promise.promiseIsRejected());
            const reason = promise.promiseResult() orelse return error.TypeError;
            const message = try getValueProperty(ctx, null, global, reason, core.atom.ids.message, null, null);
            var text = std.ArrayList(u8).empty;
            errdefer text.deinit(rt.nativeAllocator());
            try value_ops.appendRawString(rt, &text, message);
            return try text.toOwnedSlice(rt.nativeAllocator());
        }
    };

    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);

    const close_method = try core.function.nativeFunction(ctx, "close", 0);
    var missing_closed = false;
    const missing_entry = try rt.allocNativeEntry(.{
        .target = core.NativeEntry.code(&Probe.closeThunk),
        .kind = .managed,
        .state = &missing_closed,
    });
    objectFromValue(close_method).?.installNativeEntry(missing_entry);

    const missing = try core.Object.createPlainObject(rt, null);
    try missing.defineOwnProperty(rt, core.atom.ids.return_, core.Descriptor.data(close_method, .all));
    const missing_promise = try asyncFromSyncIteratorThrow(ctx, null, global, missing.value(), &.{}, null, null);
    const missing_message = try Probe.rejectionMessage(rt, ctx, global, missing_promise);
    defer rt.nativeAllocator().free(missing_message);
    try std.testing.expect(missing_closed);
    try std.testing.expectEqualStrings("throw is not a method", missing_message);

    var bad_closed = false;
    const bad_method = try core.function.nativeFunction(ctx, "close", 0);
    const bad_entry = try rt.allocNativeEntry(.{
        .target = core.NativeEntry.code(&Probe.closeThunk),
        .kind = .managed,
        .state = &bad_closed,
    });
    objectFromValue(bad_method).?.installNativeEntry(bad_entry);
    const bad = try core.Object.createPlainObject(rt, null);
    try bad.defineOwnProperty(rt, core.atom.ids.throw, core.Descriptor.data(core.JSValue.int32(1), .all));
    try bad.defineOwnProperty(rt, core.atom.ids.return_, core.Descriptor.data(bad_method, .all));
    const bad_promise = try asyncFromSyncIteratorThrow(ctx, null, global, bad.value(), &.{}, null, null);
    const bad_message = try Probe.rejectionMessage(rt, ctx, global, bad_promise);
    defer rt.nativeAllocator().free(bad_message);
    try std.testing.expect(!bad_closed);
    try std.testing.expectEqualStrings("not a function", bad_message);

    const bad_return_iter = try core.Object.createPlainObject(rt, null);
    try bad_return_iter.defineOwnProperty(rt, core.atom.ids.return_, core.Descriptor.data(core.JSValue.int32(1), .all));
    const bad_return = try asyncFromSyncIteratorReturn(ctx, null, global, bad_return_iter.value(), &.{}, null, null);
    const return_message = try Probe.rejectionMessage(rt, ctx, global, bad_return);
    defer rt.nativeAllocator().free(return_message);
    try std.testing.expectEqualStrings("not a function", return_message);
}

pub const PromiseFinallyCallbackMode = enum(u8) {
    fulfill = 1,
    reject = 2,
    return_value = 3,
    throw_reason = 4,
};

pub fn promiseFinallyCallback(
    rt: *core.JSRuntime,
    global: *core.Object,
    mode: PromiseFinallyCallbackMode,
    payload: ?core.JSValue,
    on_finally: ?core.JSValue,
    constructor_value: ?core.JSValue,
) !core.JSValue {
    var rooted_payload = payload orelse core.JSValue.undefinedValue();
    var rooted_on_finally = on_finally orelse core.JSValue.undefinedValue();
    var rooted_constructor = constructor_value orelse core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{
        &rooted_payload,
        &rooted_on_finally,
        &rooted_constructor,
    });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const callback_object = try builtin_glue.createInternalCallback(rt, global, if (mode == .fulfill or mode == .reject) 1 else 0, .promise_finally_callback);
    (try callback_object.functionPromiseFinallyModeSlot(rt)).* = @intFromEnum(mode);
    if (payload != null) try callback_object.setFunctionPromiseFinallyPayload(rt, rooted_payload);
    if (on_finally != null) try callback_object.setFunctionPromiseFinallyCallback(rt, rooted_on_finally);
    if (constructor_value != null) try callback_object.setFunctionPromiseFinallyConstructor(rt, rooted_constructor);
    return callback_object.value();
}

test "promiseFinallyCallback roots direct symbol payload while allocating callback" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-promise-finally-payload-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const payload_value = try rt.symbolValue(symbol_atom);
    const callback = try promiseFinallyCallback(
        rt,
        global,
        .return_value,
        payload_value,
        null,
        null,
    );
    const callback_object = objectFromValue(callback) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const stored = callback_object.functionPromiseFinallyPayload() orelse return error.TypeError;
    try std.testing.expectEqual(symbol_atom, stored.asSymbolAtom().?);

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

pub fn promiseFinallyCallbackCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    function_object: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    const mode: PromiseFinallyCallbackMode = switch (function_object.functionPromiseFinallyMode()) {
        0 => return null,
        @intFromEnum(PromiseFinallyCallbackMode.fulfill) => .fulfill,
        @intFromEnum(PromiseFinallyCallbackMode.reject) => .reject,
        @intFromEnum(PromiseFinallyCallbackMode.return_value) => .return_value,
        @intFromEnum(PromiseFinallyCallbackMode.throw_reason) => .throw_reason,
        else => return error.TypeError,
    };

    switch (mode) {
        .return_value => {
            const payload = function_object.functionPromiseFinallyPayload() orelse return error.TypeError;
            return payload;
        },
        .throw_reason => {
            const payload = function_object.functionPromiseFinallyPayload() orelse return error.TypeError;
            _ = ctx.throwValue(payload);
            return error.JSException;
        },
        .fulfill, .reject => {
            const payload = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
            const on_finally = function_object.functionPromiseFinallyCallback() orelse return error.TypeError;
            const constructor_value = function_object.functionPromiseFinallyConstructor() orelse return error.TypeError;

            const callback_result = try callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), on_finally, &.{}, caller_function, caller_frame);
            const resolved = try promiseResolveStaticCall(ctx, output, global, constructor_value, &.{callback_result}, caller_function, caller_frame);

            const continuation = try promiseFinallyCallback(
                ctx.runtime,
                global,
                if (mode == .fulfill) .return_value else .throw_reason,
                payload,
                null,
                null,
            );

            const then_key = core.atom.ids.then;
            const then_value = try getValueProperty(ctx, output, global, resolved, then_key, caller_function, caller_frame);
            if (!isCallableValue(then_value)) return throwPromiseTypeError(ctx, global, "not a function");
            return try callValueOrBytecodeRoot(ctx, output, global, resolved, then_value, &.{continuation}, caller_function, caller_frame);
        },
    }
}

pub fn promiseFinally(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // §27.2.5.3 step 2: the receiver must be an Object (it need not be a promise).
    if (!receiver.is(.object)) return error.NotAnObject;
    const constructor_value = try promiseSpeciesConstructor(ctx, output, global, receiver, caller_function, caller_frame);

    const on_finally = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const then_fulfilled = if (isCallableValue(on_finally))
        try promiseFinallyCallback(ctx.runtime, global, .fulfill, null, on_finally, constructor_value)
    else
        on_finally;
    const then_rejected = if (isCallableValue(on_finally))
        try promiseFinallyCallback(ctx.runtime, global, .reject, null, on_finally, constructor_value)
    else
        on_finally;

    const then_atom = core.atom.ids.then;
    const then_value = try getValueProperty(ctx, output, global, receiver, then_atom, caller_function, caller_frame);
    if (!isCallableValue(then_value)) return error.NotAFunction;
    return callValueOrBytecodeRoot(ctx, output, global, receiver, then_value, &.{ then_fulfilled, then_rejected }, caller_function, caller_frame);
}

pub fn performPromiseThen(
    ctx: *core.JSContext,
    receiver: core.JSValue,
    on_fulfilled: core.JSValue,
    on_rejected: core.JSValue,
    resolve_value: core.JSValue,
    reject_value: core.JSValue,
) !void {
    const object = objectFromValue(receiver) orelse return error.TypeError;
    if (object.class_id != core.class.ids.promise) return error.TypeError;
    const stored_on_fulfilled = if (isCallableValue(on_fulfilled)) on_fulfilled else core.JSValue.undefinedValue();
    const stored_on_rejected = if (isCallableValue(on_rejected)) on_rejected else core.JSValue.undefinedValue();
    const reaction = try promiseReactionRecord(ctx.runtime, stored_on_fulfilled, stored_on_rejected, resolve_value, reject_value);
    return performPromiseThenWithReaction(ctx, object, reaction);
}

/// PerformPromiseThen whose result capability is `target`, a promise of
/// this realm's intrinsic constructor: the reaction settles it through the
/// internal resolution algorithm (`thenReactionRecord`), as the derived
/// promise of an intrinsic `then` is settled.
fn performPromiseThenForIntrinsic(
    ctx: *core.JSContext,
    global: *core.Object,
    receiver: core.JSValue,
    on_fulfilled: core.JSValue,
    on_rejected: core.JSValue,
    target: core.JSValue,
) !void {
    const object = objectFromValue(receiver) orelse return error.TypeError;
    if (object.class_id != core.class.ids.promise) return error.TypeError;
    const capability = ThenCapability{ .promise = target, .intrinsic_global = global.value() };
    const reaction = try thenReactionRecord(
        ctx.runtime,
        &capability,
        if (isCallableValue(on_fulfilled)) on_fulfilled else core.JSValue.undefinedValue(),
        if (isCallableValue(on_rejected)) on_rejected else core.JSValue.undefinedValue(),
    );
    return performPromiseThenWithReaction(ctx, object, reaction);
}

/// The tail of PerformPromiseThen: `reaction` waits on a pending promise or
/// is queued against a settled one.
fn performPromiseThenWithReaction(ctx: *core.JSContext, object: *core.Object, reaction: core.JSValue) !void {
    if (object.promiseResultSlot().* == null) {
        try appendPromiseReaction(ctx.runtime, object, reaction);
        return;
    }

    const result_value = object.promiseResult() orelse core.JSValue.undefinedValue();
    const reaction_object = objectFromValue(reaction) orelse return error.TypeError;
    const rejected = object.promiseIsRejected();
    var prepared_job = jobs_mod.Job.initPromiseReaction(ctx, reaction_object.value(), result_value, rejected);
    var prepared_job_owned = true;
    defer if (prepared_job_owned) prepared_job.deinit();
    try ctx.runtime.job_queue.reserveEntries(1);
    var job_slot_reserved = true;
    defer if (job_slot_reserved) ctx.runtime.job_queue.releaseReservedEntries(1);

    // QJS prepares reaction data before the handled tracker notification, then
    // performs only no-fail publication. Preserve that phase boundary: an OOM
    // above leaves the original rejection tracked and no phantom handled state.
    if (rejected) core.promise.markHandled(ctx, object);
    ctx.runtime.job_queue.enqueueReserved(prepared_job);
    prepared_job_owned = false;
    job_slot_reserved = false;
}

test "already-rejected Promise remains tracked when then preparation OOMs" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    defer rt.setNativeBytesLimitForTest(null);
    _ = try zjs_vm.contextGlobal(ctx);

    const reason = core.JSValue.int32(73);
    ctx.setTrackUnhandledRejections(true);
    const promise_value = try core.promise.rejectedWithPrototype(ctx, reason, null);
    try std.testing.expect(ctx.hasUnhandledRejection());
    try std.testing.expect(!ctx.hasException());

    // TGC S4-b: storage buffers are collected carriers now, so the
    // limit-triggered retry collection inside `checkAllocation` can free real
    // bytes. Sweep first so the baseline is the LIVE size.
    _ = rt.collectFull() catch {};
    const baseline = rt.allocation_diagnostics.allocated_bytes;
    rt.setNativeBytesLimitForTest(baseline);
    try std.testing.expectError(error.OutOfMemory, performPromiseThen(
        ctx,
        promise_value,
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
    ));
    try std.testing.expect(ctx.hasUnhandledRejection());
    try std.testing.expect(!ctx.hasException());
    try std.testing.expectEqual(@as(usize, 0), rt.job_queue.jobs.len);
    try std.testing.expectEqual(@as(usize, 0), rt.job_queue.reserved_entries);
    try std.testing.expectEqual(baseline, rt.allocation_diagnostics.allocated_bytes);

    rt.setNativeBytesLimitForTest(null);
    try performPromiseThen(
        ctx,
        promise_value,
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
    );
    try std.testing.expect(!ctx.hasUnhandledRejection());
    try std.testing.expect(!ctx.hasException());
    try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
    try std.testing.expectEqual(jobs_mod.RunOneStatus.success, try drainOnePendingJob(ctx, null));
}

pub fn promiseThen(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const object = core.value_semantics.objectFromValue(receiver) orelse
        return throwPromiseTypeError(ctx, global, "Promise object expected");
    if (object.class_id != core.class.ids.promise) return throwPromiseTypeError(ctx, global, "Promise object expected");
    const constructor_value = try promiseSpeciesConstructor(ctx, output, global, receiver, caller_function, caller_frame);
    return promiseThenWithSpecies(ctx, output, global, object, constructor_value, args, caller_function, caller_frame);
}

/// `Promise.prototype.then` after SpeciesConstructor: `object` is the
/// promise and `constructor_value` what SpeciesConstructor answered.
fn promiseThenWithSpecies(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
    constructor_value: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    var capability = try thenCapability(ctx, output, global, constructor_value, caller_function, caller_frame);
    var capability_roots = core.runtime.rootValues(.{ &capability.promise, &capability.resolve, &capability.reject, &capability.intrinsic_global });
    capability_roots.activate(ctx.runtime);
    defer capability_roots.deactivate(ctx.runtime);
    const on_fulfilled = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const on_rejected = if (args.len >= 2) args[1] else core.JSValue.undefinedValue();
    const stored_on_fulfilled = if (isCallableValue(on_fulfilled)) on_fulfilled else core.JSValue.undefinedValue();
    const stored_on_rejected = if (isCallableValue(on_rejected)) on_rejected else core.JSValue.undefinedValue();
    if (object.promiseResultSlot().* == null) {
        const reaction = try thenReactionRecord(ctx.runtime, &capability, stored_on_fulfilled, stored_on_rejected);
        try appendPromiseReaction(ctx.runtime, object, reaction);
        return capability.promise;
    }
    const result_value = object.promiseResult() orelse core.JSValue.undefinedValue();

    const reaction = try thenReactionRecord(ctx.runtime, &capability, stored_on_fulfilled, stored_on_rejected);
    const reaction_object = objectFromValue(reaction) orelse return error.TypeError;
    const rejected = object.promiseIsRejected();
    var prepared_job = jobs_mod.Job.initPromiseReaction(ctx, reaction_object.value(), result_value, rejected);
    var prepared_job_owned = true;
    defer if (prepared_job_owned) prepared_job.deinit();
    try ctx.runtime.job_queue.reserveEntries(1);
    var job_slot_reserved = true;
    defer if (job_slot_reserved) ctx.runtime.job_queue.releaseReservedEntries(1);

    if (rejected) core.promise.markHandled(ctx, object);
    ctx.runtime.job_queue.enqueueReserved(prepared_job);
    prepared_job_owned = false;
    job_slot_reserved = false;
    return capability.promise;
}

pub fn promiseCatchGeneric(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
) !core.JSValue {
    const then_atom = core.atom.ids.then;
    const then_value = try getValueProperty(ctx, output, global, receiver, then_atom, null, null);
    if (!isCallableValue(then_value)) return error.NotAFunction;
    const on_rejected = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    const catch_args = [_]core.JSValue{ core.JSValue.undefinedValue(), on_rejected };
    return callValueOrBytecodeRoot(ctx, output, global, receiver, then_value, &catch_args, null, null);
}

pub fn drainPendingPromiseJobs(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
) HostError!void {
    _ = global;
    const state = &ctx.runtime.microtasks;
    const previous_output = state.output;
    state.output = output;
    defer state.output = previous_output;
    try ctx.runtime.runMicrotasks();
}

pub fn runRuntimeMicrotask(rt: *core.JSRuntime) HostError!jobs_mod.RunOneStatus {
    if (!rt.job_queue.hasJobs()) return .empty;
    const ctx = rt.job_queue.jobs[0].realm.borrow() orelse return error.InvalidBuiltinRegistry;
    return drainOnePendingJob(ctx, rt.microtasks.output);
}

fn promiseReactionInternalSettleCanRetry(payload: *const jobs_mod.PromiseReactionPayload) bool {
    if (payload.phase == .invoke) return false;
    const reaction = objectFromValue(payload.reaction) orelse return false;
    if (reaction.promiseReactionIntrinsicCapability() != null) {
        if (comptime builtin.is_test) ThenCapabilityTestStorage.metrics.intrinsic_retry += 1;
        return true;
    }
    const settle = switch (payload.phase) {
        .invoke => unreachable,
        .resolve => reaction.promiseReactionResolve(),
        .reject => reaction.promiseReactionReject(),
    } orelse return false;
    const function = objectFromValue(settle) orelse return false;
    return function.internalCallableTag() == .promise_resolving;
}

/// Execute exactly one typed ECMAScript FIFO entry. The host context selects
/// the Runtime only; the entry's owned RealmRef selects the execution realm.
pub fn drainOnePendingJob(ctx: *core.JSContext, output: ?*std.Io.Writer) HostError!jobs_mod.RunOneStatus {
    const queue = &ctx.runtime.job_queue;
    if (!queue.hasJobs()) return .empty;

    var entry = queue.takeFirst().?;
    var entry_owned = true;
    defer if (entry_owned) entry.deinit();
    var active_job_root: jobs_mod.ActiveJobRoot = .{};
    active_job_root.activate(ctx.runtime, &entry);
    defer active_job_root.deactivate(ctx.runtime);
    defer ctx.runtime.microtasks.endStandaloneJob(ctx.runtime.nativeAllocator());
    const job_ctx = entry.realm.borrow().?;
    const job_global = job_ctx.global orelse return error.InvalidBuiltinRegistry;
    // Retriable arms claim the unlinked head slot first, so a failure before
    // anything observable happened can put the entry back at the FIFO head
    // (`retryOrFail`); the atomics runner consumes its slot itself.
    var result: ?core.JSValue = null;
    switch (entry.payload) {
        .generic => result = entry.run(),
        .promise => |*payload| {
            // A queued callback (queueMicrotask) is invoked with `this`
            // undefined (WebIDL "invoke a callback function").
            const job = payload.value;
            if (isCallableValue(job)) {
                result = callValueOrBytecodeRoot(job_ctx, output, job_global, core.JSValue.undefinedValue(), job, &.{}, null, null) catch |err| return jobFailure(job_ctx, err);
            }
        },
        .promise_reaction => |*payload| {
            queue.reserveUnlinkedEntrySlot();
            result = promiseReactionJobCall(job_ctx, output, job_global, payload, null, null) catch |err|
                return retryOrFail(queue, &entry, &entry_owned, job_ctx, err, err == error.OutOfMemory and promiseReactionInternalSettleCanRetry(payload));
            queue.releaseUnlinkedEntrySlot();
        },
        .async_resume => |*payload| {
            asyncResumeJobCall(job_ctx, output, job_global, payload) catch |err| {
                // An interrupt that escapes the resume path ends the drain
                // like any job's; consuming it would hide it from the host.
                if (err == error.Interrupted and job_ctx.exceptionIsUncatchable()) return err;
                // As in an Await reaction with undefined resolving functions,
                // consume the callback's abrupt completion. The body may have
                // already run; this entry must never replay it after OOM.
                _ = try promiseErrorValue(job_ctx, job_global, err);
            };
        },
        .promise_thenable => |*payload| {
            queue.reserveUnlinkedEntrySlot();
            result = promiseThenableJobCall(job_ctx, output, job_global, payload, null, null) catch |err|
                return retryOrFail(queue, &entry, &entry_owned, job_ctx, err, err == error.OutOfMemory);
            queue.releaseUnlinkedEntrySlot();
        },
        .promise_settlement => |*payload| {
            queue.reserveUnlinkedEntrySlot();
            promiseSettlementJobCall(job_ctx, payload) catch |err|
                return retryOrFail(queue, &entry, &entry_owned, job_ctx, err, err == error.OutOfMemory);
            queue.releaseUnlinkedEntrySlot();
        },
        .dynamic_import => |*payload| {
            queue.reserveUnlinkedEntrySlot();
            result = payload.runner(job_ctx, output, payload) catch |err|
                return retryOrFail(queue, &entry, &entry_owned, job_ctx, err, err == error.OutOfMemory);
            queue.releaseUnlinkedEntrySlot();
        },
        .atomics_waiter => |*payload| {
            queue.reserveUnlinkedEntrySlot();
            atomics_ops.atomicsRunAsyncWaiterCompletion(job_ctx, payload) catch |err|
                return retryOrFail(queue, &entry, &entry_owned, job_ctx, err, true);
        },
        .finalization => |*payload| {
            const registry = objectFromValue(payload.registry).?;
            if (!registry.takeQueuedFinalizationCell(job_ctx.runtime, payload.cell_id)) return .success;
            result = callValueOrBytecodeRoot(job_ctx, output, job_global, core.JSValue.undefinedValue(), payload.callback, &.{payload.held_value}, null, null) catch |err| return jobFailure(job_ctx, err);
        },
    }
    if (result) |value| {
        if (value.is(.exception)) return .exception;
    }
    pollGCSafePoint(job_ctx) catch |err| return jobFailure(job_ctx, err);
    return .success;
}

/// A failed run of a job holding the unlinked head slot. A retriable failure
/// happened before anything observable, so the entry goes back to the FIFO
/// head in that slot; any other failure drops the slot.
fn retryOrFail(
    queue: *jobs_mod.Queue,
    entry: *jobs_mod.Job,
    entry_owned: *bool,
    job_ctx: *core.JSContext,
    err: anytype,
    retriable: bool,
) HostError!jobs_mod.RunOneStatus {
    if (retriable) {
        queue.prependReserved(entry.*);
        entry_owned.* = false;
        return err;
    }
    queue.releaseUnlinkedEntrySlot();
    return jobFailure(job_ctx, err);
}

/// A job's abrupt completion: an exception it threw is reported as one;
/// allocation failure, interruption and engine errors propagate.
fn jobFailure(job_ctx: *core.JSContext, err: anytype) HostError!jobs_mod.RunOneStatus {
    if (err == error.OutOfMemory or err == error.Interrupted) return err;
    if (job_ctx.hasException()) return .exception;
    return err;
}

pub fn enqueuePendingPromiseJob(ctx: *core.JSContext, promise: core.JSValue) !void {
    try ctx.runtime.job_queue.enqueuePromise(ctx, promise);
}

var promise_jobs: usize = 0;
fn countPromiseJob(_: *core.JSContext, args: []const core.JSValue) core.JSValue {
    promise_jobs += 1;
    if (args.len >= 1) promise_jobs += @intCast(args[0].as(.int).?);
    return core.JSValue.undefinedValue();
}

test "promise enqueues reactions and executes jobs via engine" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;

    promise_jobs = 0;
    try ctx.runtime.job_queue.enqueueFunc(ctx, countPromiseJob, &.{core.JSValue.int32(2)});

    try drainPendingPromiseJobs(ctx, null, global);

    try std.testing.expectEqual(@as(usize, 3), promise_jobs);
}

test "promise reaction carrier uses a dedicated traced payload" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const u = core.JSValue.undefinedValue();
    const value = try promiseReactionRecord(rt, u, u, u, u);
    const record = try core.Object.expect(value);
    try std.testing.expectEqual(core.class.ids.object, record.class_id);
    try std.testing.expectEqual(core.class.PayloadKind.promise_reaction_record, record.flags.class_payload_kind);
    try std.testing.expect(record.ordinaryPayloadForAudit() == null);
    try std.testing.expect(!core.Object.payloadKindNeedsFinalizer(record.class_id, record.flags.class_payload_kind));
    try std.testing.expectEqual(@as(u32, 0), record.shape_ref.prop_count);
}

test "promise reaction carrier barriers cover all four slots" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const u = core.JSValue.undefinedValue();
    var record: ?*core.Object = try core.Object.expect(try promiseReactionRecord(rt, u, u, u, u));
    var roots = core.runtime.rootObjects(.{&record});
    roots.activate(rt);
    defer roots.deactivate(rt);
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(!record.?.gcHeader().metaConst().flags.young);
    inline for (.{
        .{ "setPromiseReactionOnFulfilled", "promiseReactionOnFulfilled" },
        .{ "setPromiseReactionOnRejected", "promiseReactionOnRejected" },
        .{ "setPromiseReactionResolve", "promiseReactionResolve" },
        .{ "setPromiseReactionReject", "promiseReactionReject" },
    }) |accessors| {
        const child = try core.Object.create(rt, core.class.ids.object, null);
        try std.testing.expect(child.gcHeader().metaConst().flags.young);
        try @field(core.Object, accessors[0])(record.?, rt, child.value());
        try std.testing.expect(rt.gc.generation.remembered.contains(@intFromPtr(record.?.gcHeader())));
        _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
        try std.testing.expect(rt.ownsObject(child));
        try std.testing.expect(@field(core.Object, accessors[1])(record.?).?.same(child.value()));
        const removed = try core.Object.create(rt, core.class.ids.object, null);
        try @field(core.Object, accessors[0])(record.?, rt, removed.value());
        try @field(core.Object, accessors[0])(record.?, rt, null);
        _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
        try std.testing.expect(!rt.ownsObject(removed));
    }
}

test "promise reaction carrier promotion preserves values across OOM and GC" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var values: [4]core.JSValue = undefined;
    var symbols: [4]core.Atom = undefined;
    for (&values, &symbols) |*value, *symbol| {
        symbol.* = try rt.atoms.newValueSymbol("reaction-promotion");
        value.* = try rt.symbolValue(symbol.*);
    }
    var record: ?*core.Object = try core.Object.expect(try promiseReactionRecord(rt, values[0], values[1], values[2], values[3]));
    var roots = core.runtime.rootObjects(.{&record});
    roots.activate(rt);
    defer roots.deactivate(rt);
    values = @splat(core.JSValue.undefinedValue());
    _ = try rt.collectForTest();
    rt.setNativeBytesLimitForTest(0);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, record.?.ensureOrdinaryPayload(rt));
    try std.testing.expectEqual(core.class.PayloadKind.promise_reaction_record, record.?.flags.class_payload_kind);
    rt.setNativeBytesLimitForTest(null);
    rt.setGCThreshold(0);
    (try record.?.promiseCombinatorRemainingSlot(rt)).* = 7;
    try std.testing.expectEqual(@as(i32, 7), record.?.promiseCombinatorRemaining());
    try std.testing.expectEqual(core.class.PayloadKind.ordinary, record.?.flags.class_payload_kind);
    _ = try rt.collectForTest();
    const getters = .{ "promiseReactionOnFulfilled", "promiseReactionOnRejected", "promiseReactionResolve", "promiseReactionReject" };
    inline for (getters, 0..) |getter, i| {
        try std.testing.expect(rt.atoms.name(symbols[i]) != null);
        try std.testing.expectEqual(symbols[i], @field(core.Object, getter)(record.?).?.asSymbolAtom().?);
    }
    record = null;
    _ = try rt.collectForTest();
    for (symbols) |symbol| try std.testing.expect(rt.atoms.name(symbol) == null);
}

test "promise reaction carrier allocation failure preserves input roots" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var input: ?*core.Object = try core.Object.create(rt, core.class.ids.object, null);
    var record: ?*core.Object = null;
    var roots = core.runtime.rootObjects(.{ &input, &record });
    roots.activate(rt);
    defer roots.deactivate(rt);
    rt.setNativeBytesLimitForTest(0);
    defer rt.setNativeBytesLimitForTest(null);
    try std.testing.expectError(error.OutOfMemory, promiseReactionRecord(rt, input.?.value(), input.?.value(), input.?.value(), input.?.value()));
    rt.setNativeBytesLimitForTest(null);
    rt.setGCThreshold(0);
    record = try core.Object.expect(try promiseReactionRecord(rt, input.?.value(), input.?.value(), input.?.value(), input.?.value()));
    const child = input.?;
    input = null;
    _ = try rt.collectForTest();
    try std.testing.expect(rt.ownsObject(child));
    try std.testing.expect(record.?.promiseReactionReject().?.same(child.value()));
    record = null;
    _ = try rt.collectForTest();
    try std.testing.expect(!rt.ownsObject(child));
}

test "P-Cap target and error realm edges survive remembered and declared-only tracing" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    var record: ?*core.Object = try core.Object.createPromiseReactionRecord(rt);
    var roots = core.runtime.rootObjects(.{&record});
    roots.activate(rt);
    defer roots.deactivate(rt);
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(!record.?.gcHeader().metaConst().flags.young);

    const target = try core.Object.create(rt, core.class.ids.promise, null);
    const error_global = try core.Object.create(rt, core.class.ids.global_object, null);
    try std.testing.expect(target.gcHeader().metaConst().flags.young);
    record.?.setPromiseReactionIntrinsicCapability(rt, target.value(), error_global.value());
    try std.testing.expect(rt.gc.generation.remembered.contains(@intFromPtr(record.?.gcHeader())));
    _ = try core.gc_trace_stw.collectMinor(rt, .declared_only);
    try std.testing.expect(rt.ownsObject(target));
    try std.testing.expect(rt.ownsObject(error_global));
    _ = try rt.collectForTest();
    try std.testing.expect(record.?.promiseReactionIntrinsicCapability().?.target.sameValue(target.value()));
    try std.testing.expect(record.?.promiseReactionIntrinsicCapability().?.self_error_global.sameValue(error_global.value()));

    _ = try record.?.ensureOrdinaryPayload(rt);
    _ = try rt.collectForTest();
    try std.testing.expect(rt.ownsObject(target));
    try std.testing.expect(rt.ownsObject(error_global));
    try std.testing.expect(record.?.promiseReactionIntrinsicCapability().?.target.sameValue(target.value()));
    record.?.clearPromiseReactionIntrinsicCapability();
    _ = try rt.collectForTest();
    try std.testing.expect(!rt.ownsObject(target));
    try std.testing.expect(!rt.ownsObject(error_global));
}

test "P-Cap intrinsic construction OOM leaves no published reaction" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try testStandardGlobal(ctx);
    const constructor = try promiseDefaultConstructor(ctx, global);
    var source = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, global));
    var roots = core.runtime.rootValues(.{&source});
    roots.activate(rt);
    defer roots.deactivate(rt);
    rt.suppressLimitCollectionForTest(true);
    defer rt.suppressLimitCollectionForTest(false);
    rt.setNativeBytesLimitForTest(0);
    defer rt.setNativeBytesLimitForTest(null);
    resetThenCapabilityTestMetrics();
    try std.testing.expectError(error.OutOfMemory, thenCapability(ctx, null, global, constructor, null, null));
    try std.testing.expectEqual(@as(usize, 1), thenCapabilityTestMetrics().intrinsic_prepare);
    try std.testing.expectEqual(@as(usize, 0), thenCapabilityTestMetrics().intrinsic);
    try std.testing.expectEqual(@as(usize, 0), thenCapabilityTestMetrics().fallback);
    try std.testing.expectEqual(@as(usize, 0), objectFromValue(source).?.promiseReactions().len);
    try std.testing.expectEqual(@as(usize, 0), rt.job_queue.jobs.len);
}

test "fulfilled await uses only its reserved FIFO slot" {
    for (0..3) |kind| {
        const rt = try core.JSRuntime.create(std.testing.allocator, .{});
        defer rt.destroy();
        const ctx = try core.JSContext.create(rt, .{});
        defer ctx.destroy();
        const global = try testStandardGlobal(ctx);
        var continuation = (try core.Object.create(rt, core.class.ids.object, null)).value();
        var value = core.JSValue.undefinedValue();
        var awaited = core.JSValue.undefinedValue();
        var roots = core.runtime.rootValues(.{ &continuation, &value, &awaited });
        roots.activate(rt);
        defer roots.deactivate(rt);
        value = switch (kind) {
            0 => core.JSValue.int32(42),
            1 => try rt.symbolValue(try rt.atoms.newValueSymbol("direct-await-value")),
            else => (try core.Object.create(rt, core.class.ids.object, null)).value(),
        };
        awaited = try core.promise.fulfilledWithPrototype(ctx, value, promisePrototypeFromGlobal(rt, global));
        _ = try promiseDefaultConstructor(ctx, global);
        try rt.job_queue.reserveEntries(1);
        rt.job_queue.releaseReservedEntries(1);
        const before = rt.allocation_diagnostics.allocated_bytes;
        rt.suppressLimitCollectionForTest(true);
        defer rt.suppressLimitCollectionForTest(false);
        rt.setNativeBytesLimitForTest(before);
        defer rt.setNativeBytesLimitForTest(null);
        try asyncFunctionAwait(ctx, null, global, try core.Object.expect(continuation), awaited);
        try std.testing.expectEqual(before, rt.allocation_diagnostics.allocated_bytes);
        try std.testing.expectEqual(@as(usize, 1), rt.job_queue.jobs.len);
        try std.testing.expectEqual(@as(usize, 0), rt.job_queue.reserved_entries);
        const job = &rt.job_queue.jobs[0];
        try std.testing.expectEqual(jobs_mod.Kind.async_resume, std.meta.activeTag(job.payload));
        try std.testing.expect(job.payload.async_resume.continuation.sameValue(continuation));
        try std.testing.expect(job.payload.async_resume.value.sameValue(value));
        try std.testing.expectEqual(ctx, job.realm.borrow().?);
    }
}

// ----- Promise static-method records -----
// Internal-record declarations for Promise static and prototype methods.
//
// QuickJS stores its Promise static bodies in `JSCFunctionListEntry` records.
// zjs keeps the specialized `Promise.resolve` handler and routes the remaining
// statics through one typed generic+magic handler into their shared capability
// machinery.
const PrototypeMethod = core.host_function.builtin_method_ids.promise.PrototypeMethod;
pub const internal_entries = [_]core.host_function.InternalEntry{
    .{
        .name = "resolve",
        .length = 1,
        .id = @intFromEnum(LegacyStaticMethod.resolve),
        .magic = @intFromEnum(LegacyStaticMethod.resolve),
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(&promiseResolveCall),
        .managed = &promiseResolveDirect,
    },
    promiseStaticEntry("all", 1, .all),
    promiseStaticEntry("race", 1, .race),
    promiseStaticEntry("reject", 1, .reject),
    promiseStaticEntry("allSettled", 1, .all_settled),
    promiseStaticEntry("any", 1, .any),
    promiseStaticEntry("try", 1, .try_),
    promiseStaticEntry("withResolvers", 0, .with_resolvers),
    promiseStaticEntry("allKeyed", 1, .all_keyed),
    promiseStaticEntry("allSettledKeyed", 1, .all_settled_keyed),
    // qjs js_promise_proto_funcs.
    promisePrototypeEntry("then", 2, .then),
    promisePrototypeEntry("catch", 1, .catch_),
    promisePrototypeEntry("finally", 1, .finally),
};
fn promiseStaticEntry(
    comptime name: []const u8,
    comptime length: u8,
    comptime method: LegacyStaticMethod,
) core.host_function.InternalEntry {
    const id: u32 = @intFromEnum(method);
    return .{
        .name = name,
        .length = length,
        .id = id,
        .magic = @intCast(id),
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(&promiseStaticCallNative),
        .managed = &promiseStaticDirect,
    };
}

fn promisePrototypeEntry(
    comptime name: []const u8,
    comptime length: u8,
    comptime method: PrototypeMethod,
) core.host_function.InternalEntry {
    const id: u32 = @intFromEnum(method);
    return .{
        .name = name,
        .length = length,
        .id = id,
        .magic = @intCast(id),
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(&promisePrototypeCall),
        .managed = &promisePrototypeDirect,
    };
}

/// Shared record handler for `Promise.prototype.then` / `catch` / `finally`
/// (qjs `js_promise_proto_funcs`, quickjs.c). The magic only selects
/// which of the three methods runs. `catch` always re-enters through
/// `Invoke(this, "then", ...)` (§27.2.5.1; qjs `js_promise_catch`), so it
/// observes a user-overridden `then` and never takes the builtin
/// then-capability path, even on a genuine promise.
fn promisePrototypeCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    const caller_function = builtin_dispatch.callerBytecode(host_call);
    const caller_frame = builtin_dispatch.callerFrame(host_call);
    return switch (host_call.magic) {
        @intFromEnum(PrototypeMethod.then) => promiseThen(host_call.ctx, host_call.output, realm.global, host_call.this_value, host_call.args, caller_function, caller_frame),
        @intFromEnum(PrototypeMethod.catch_) => promiseCatchGeneric(host_call.ctx, host_call.output, realm.global, host_call.this_value, host_call.args),
        @intFromEnum(PrototypeMethod.finally) => promiseFinally(host_call.ctx, host_call.output, realm.global, host_call.this_value, host_call.args, caller_function, caller_frame),
        else => error.TypeError,
    };
}

// Environment-free bodies for the Promise records. Each takes the realm
// global and caller view directly; a call without a function object keeps
// the record handler (which requires a callable realm, exactly as before).
noinline fn promisePrototypeDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, promisePrototypeCall(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    return builtin_dispatch.hostResultToValue(ctx, switch (entry.magic) {
        @intFromEnum(PrototypeMethod.then) => promiseThen(ctx, view.output, global, this_value, args, view.caller_function, view.caller_frame),
        @intFromEnum(PrototypeMethod.catch_) => promiseCatchGeneric(ctx, view.output, global, this_value, args),
        @intFromEnum(PrototypeMethod.finally) => promiseFinally(ctx, view.output, global, this_value, args, view.caller_function, view.caller_frame),
        else => error.TypeError,
    });
}

noinline fn promiseResolveDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, promiseResolveCall(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    return builtin_dispatch.hostResultToValue(ctx, promiseResolveStaticCall(ctx, view.output, global, this_value, args, view.caller_function, view.caller_frame));
}

noinline fn promiseStaticDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, promiseStaticCallNative(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    const mode: PromiseStaticMode = switch (entry.magic) {
        @intFromEnum(LegacyStaticMethod.all) => .all,
        @intFromEnum(LegacyStaticMethod.race) => .race,
        @intFromEnum(LegacyStaticMethod.reject) => .reject,
        @intFromEnum(LegacyStaticMethod.all_settled) => .all_settled,
        @intFromEnum(LegacyStaticMethod.any) => .any,
        @intFromEnum(LegacyStaticMethod.try_) => .try_,
        @intFromEnum(LegacyStaticMethod.with_resolvers) => .with_resolvers,
        @intFromEnum(LegacyStaticMethod.all_keyed) => .all_keyed,
        @intFromEnum(LegacyStaticMethod.all_settled_keyed) => .all_settled_keyed,
        else => return builtin_dispatch.hostErrorToValue(ctx, global, error.TypeError),
    };
    return builtin_dispatch.hostResultToValue(ctx, promiseStaticCall(ctx, view.output, global, this_value, args, mode, view.caller_function, view.caller_frame));
}

fn promiseResolveCall(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    std.debug.assert(realm.realm == host_call.ctx);
    return promiseResolveStaticCall(
        host_call.ctx,
        host_call.output,
        realm.global,
        host_call.this_value,
        host_call.args,
        builtin_dispatch.callerBytecode(host_call),
        builtin_dispatch.callerFrame(host_call),
    );
}

fn promiseStaticCallNative(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    std.debug.assert(realm.realm == host_call.ctx);
    const mode: PromiseStaticMode = switch (host_call.magic) {
        @intFromEnum(LegacyStaticMethod.all) => .all,
        @intFromEnum(LegacyStaticMethod.race) => .race,
        @intFromEnum(LegacyStaticMethod.reject) => .reject,
        @intFromEnum(LegacyStaticMethod.all_settled) => .all_settled,
        @intFromEnum(LegacyStaticMethod.any) => .any,
        @intFromEnum(LegacyStaticMethod.try_) => .try_,
        @intFromEnum(LegacyStaticMethod.with_resolvers) => .with_resolvers,
        @intFromEnum(LegacyStaticMethod.all_keyed) => .all_keyed,
        @intFromEnum(LegacyStaticMethod.all_settled_keyed) => .all_settled_keyed,
        else => return error.TypeError,
    };
    return promiseStaticCall(
        host_call.ctx,
        host_call.output,
        realm.global,
        host_call.this_value,
        host_call.args,
        mode,
        builtin_dispatch.callerBytecode(host_call),
        builtin_dispatch.callerFrame(host_call),
    );
}

// ----- Async generators -----
// Async-generator request queue + state machine.
//
// Mirrors the qjs AsyncGenerator machinery (quickjs.c @ 04be246):
// - JSAsyncGeneratorStateEnum quickjs.c
// - JSAsyncGeneratorRequest/Data quickjs.c (zjs: GeneratorPayload
// async_queue/async_state — the side data lives in the generator object's
// payload instead of an opaque struct; GC tracing in object.zig mirrors
// js_async_generator_mark quickjs.c)
// - js_async_generator_next quickjs.c (asyncGeneratorEnqueue)
// - js_async_generator_resume_next quickjs.c (resumeNext + execBody)
// - js_async_generator_await quickjs.c (asyncGeneratorAwait)
// - js_async_generator_resolve_function quickjs.c (asyncGeneratorResolve)
// - js_async_generator_complete quickjs.c (complete)
// - js_async_generator_completed_return quickjs.c (completedReturn)
//
// Frame-model adaptation: qjs resumes a
// heap-saved JSAsyncFunctionState in-place; zjs re-enters the body via
// callFunctionBytecodeModeState with the generator object's preserved
// buffers. The parser compiles the return-path awaits and cleanup into the
// body; the yield-operand await remains a driver trampoline:
// - OP_await before OP_yield: carried here by the
// `.yield_operand` trampoline action — the yield operand is awaited
// driver-side, the request settles with the awaited value.
// - emit_return's OP_await of a return completion before finally unwinding
// executes in bytecode.
// yield* needs no extra action: the parser's expanded lowering already
// contains the qjs-shaped in-bytecode awaits (parser.zig emitYieldStarDelegation).
const AsyncGeneratorRequest = core.object.AsyncGeneratorRequest;
pub const State = core.generator_state.AsyncGeneratorState;
const ResumeCompletion = core.generator_state.ResumeCompletion;
pub const ResolveAction = enum(u8) {
    none = 0,
    await_resume = 1,
    yield_operand = 2,
    awaiting_return = 4,
};
fn generatorState(gen: *core.Object) State {
    return gen.asyncGeneratorStateSlot().*;
}

fn setState(gen: *core.Object, s: State) void {
    gen.asyncGeneratorStateSlot().* = s;
}

// ---------------------------------------------------------------------------
// Request queue (mirrors the intrusive list JSAsyncGeneratorData.queue)
// ---------------------------------------------------------------------------

fn pushRequest(rt: *core.JSRuntime, gen: *core.Object, req: AsyncGeneratorRequest) !void {
    try gen.asyncGeneratorQueueSlot().append(rt.nativeAllocator(), req);
    // The request's four values live in the generator's payload queue, so the
    // generator owns them: a long-lived async generator queuing a freshly made
    // promise and its resolving functions is an old-to-young edge.
    rt.gc.generationalBarrier(gen.gcHeader(), req.result.cycleMarkHeader());
    rt.gc.generationalBarrier(gen.gcHeader(), req.promise.cycleMarkHeader());
    rt.gc.generationalBarrier(gen.gcHeader(), req.resolve.cycleMarkHeader());
    rt.gc.generationalBarrier(gen.gcHeader(), req.reject.cycleMarkHeader());
}

/// Pop the queue head (mirrors list_del in js_async_generator_resolve_or_reject,
/// quickjs.c — the head leaves the queue BEFORE its resolving function
/// runs, so reentrant next() during settlement sees the shortened queue).
fn takeHeadRequest(gen: *core.Object) ?AsyncGeneratorRequest {
    const queue = gen.asyncGeneratorQueueSlot();
    if (queue.items.len == 0) return null;
    return queue.orderedRemove(0);
}

// ---------------------------------------------------------------------------
// Settlement (mirrors js_async_generator_resolve_or_reject / _resolve / _reject,
// quickjs.c)
// ---------------------------------------------------------------------------

fn settleHead(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    result_value: core.JSValue,
    is_reject: bool,
) HostError!void {
    var req = takeHeadRequest(gen) orelse return;
    // The popped request's values live only in this native frame while the
    // resolving function runs; root them (and the settlement value) so a
    // forced GC inside the call cannot reclaim symbol-backed values.
    var rooted_result = result_value;
    var root_frame = core.runtime.rootValues(.{
        &rooted_result,
        &req.result,
        &req.promise,
        &req.resolve,
        &req.reject,
    });
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);
    const settle_fn = if (is_reject) req.reject else req.resolve;
    _ = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, core.JSValue.undefinedValue(), settle_fn, &.{rooted_result}, null, null);
}

/// resolve with a fresh {value, done} iterator result per request
/// (js_async_generator_resolve, quickjs.c).
fn resolveHead(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    value: core.JSValue,
    done: bool,
) HostError!void {
    const iterator_result = try iterator_ops.createIteratorResult(ctx.runtime, global, value, done);
    try settleHead(ctx, output, global, gen, iterator_result, false);
}

// ---------------------------------------------------------------------------
// Completion (mirrors js_async_generator_complete, quickjs.c: state to
// COMPLETED and the saved frame freed eagerly — async_func_free)
// ---------------------------------------------------------------------------

fn complete(ctx: *core.JSContext, gen: *core.Object) void {
    if (generatorState(gen) == .completed) return;
    setState(gen, .completed);
    gen.completeGeneratorExecution(ctx.runtime);
}

// ---------------------------------------------------------------------------
// Await plumbing (mirrors js_async_generator_await, quickjs.c:
// PromiseResolve(%Promise%, value) + perform_promise_then onto trampolines
// with the qjs UNDEFINED-capability extension)
// ---------------------------------------------------------------------------

fn resolveFunction(
    rt: *core.JSRuntime,
    global: *core.Object,
    gen: *core.Object,
    action: ResolveAction,
    is_reject: bool,
) !core.JSValue {
    // The internal Await handler never reaches user code, so it takes the
    // async function's payload-free form: the generator in Object.u and the
    // action beside it, the class naming fulfillment or rejection.
    const callback = try asyncFunctionResumeCallback(rt, global, gen, is_reject);
    objectFromValue(callback).?.setAsyncResumeAction(@intFromEnum(action));
    return callback;
}

fn asyncGeneratorAwait(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    value: core.JSValue,
    action: ResolveAction,
) HostError!void {
    try awaitInternal(ctx, output, global, value, .{ .async_generator = .{ .gen = gen, .action = action } }, null, null);
}

/// Mirrors js_async_generator_completed_return, including
/// the poisoned-Promise.constructor edge: if PromiseResolve throws, the error
/// travels to the request promise as a rejection through the magic-3 path.
fn completedReturn(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    value: core.JSValue,
) HostError!void {
    const promise_constructor = try promiseDefaultConstructor(ctx, global);
    const promise = promiseResolveStaticCall(ctx, output, global, promise_constructor, &.{value}, null, null) catch |err| {
        switch (err) {
            error.OutOfMemory, error.ProcessExit, error.StackOverflow => return err,
            else => {},
        }
        // AsyncGeneratorAwaitReturn step 6: an abrupt PromiseResolve
        // completes the request now; the caller's loop drains the queue.
        const reason = if (ctx.hasException()) ctx.takeException() else try exception_ops.promiseErrorValue(ctx, global, err);
        setState(gen, .completed);
        return settleHead(ctx, output, global, gen, reason, true);
    };
    var target_value = gen.value();
    var awaited = promise;
    var on_fulfilled = core.JSValue.undefinedValue();
    var on_rejected = core.JSValue.undefinedValue();
    var roots = core.runtime.rootValues(.{ &target_value, &awaited, &on_fulfilled, &on_rejected });
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    try attachInternalAwait(ctx, global, awaited, &on_fulfilled, &on_rejected, .{
        .async_generator = .{ .gen = gen, .action = .awaiting_return },
    });
}

// ---------------------------------------------------------------------------
// Body execution (mirrors the resume_exec block of
// js_async_generator_resume_next, quickjs.c)
// ---------------------------------------------------------------------------

const ResumeArg = union(enum) {
    /// SUSPENDED_START + NEXT: run from the initial pc, nothing pushed
    /// (exec_no_arg, quickjs.c).
    start,
    /// One-slot value resume at a yield/await suspension.
    next: core.JSValue,
    /// Throw-into-frame (qjs throw_flag=TRUE + JS_Throw, quickjs.c).
    throw_: core.JSValue,
    /// Return completion injected at a plain yield. The parser's `if_false`
    /// continuation consumes completion magic 1 and runs bytecode-level
    /// iterator/finally cleanup before OP_return_async.
    return_: core.JSValue,
    /// Two-slot resume at a yield* suspension: value + completion; the
    /// compiled yield* loop dispatches on it.
    yield_star: struct { value: core.JSValue, completion: ResumeCompletion },
};
const ExecOutcome = enum { parked, settled };
fn resumeBodyValue(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    resume_value: ?core.JSValue,
) HostError!core.JSValue {
    const function_value = gen.generatorFunctionBytecode() orelse return error.TypeError;
    const current_function_value = gen.generatorCurrentFunction() orelse gen.value();
    gen.generatorExecutingSlot().* = true;
    defer gen.generatorExecutingSlot().* = false;
    // A body of this realm parked on its resident frame (at a suspension,
    // or before its first step): resume on the shells kept with its
    // execution record, as a sync generator does.
    if (functionBytecodeFromValue(function_value)) |fb| {
        const caller_global = ctx.global orelse global;
        if (fb.functionKind() == .async_generator and fb.realmContext() == ctx and ctx.global == caller_global and
            gen.generatorExecutionState().has_frame)
        {
            return zjs_vm.resumeParkedGeneratorBody(
                ctx,
                caller_global,
                output,
                gen,
                fb,
                current_function_value,
                gen.generatorThis() orelse core.JSValue.undefinedValue(),
                resume_value orelse core.JSValue.undefinedValue(),
            );
        }
    }
    return call_runtime.callFunctionBytecodeModeState(
        ctx,
        function_value,
        current_function_value,
        gen.generatorThis() orelse core.JSValue.undefinedValue(),
        gen.generatorArgs(),
        gen.generatorCaptures(),
        output,
        global,
        .{
            .defer_generators = false,
            .generator_state = gen,
            .resume_value = resume_value,
        },
    );
}

/// Resume the body once and dispatch the outcome (settle / park / recurse for
/// the qjs `throw_flag=TRUE; goto resume_exec` retry, quickjs.c).
///
/// Completion values and gosub return PCs remain on the suspended operand
/// stack, so yields inside a finalizer need no driver-side pending state.
/// The throw completion an async generator body resumes with after an
/// await/yield setup failure, or null when the failure is not catchable (an
/// interruption): then, like an async function, the generator completes and
/// its head request rejects instead of the body's handlers seeing it.
fn awaitSetupFailure(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    err: HostError,
) HostError!?core.JSValue {
    if (!exception_ops.isCatchableError(ctx, err)) {
        const reason = try exception_ops.promiseErrorValue(ctx, global, err);
        complete(ctx, gen);
        try settleHead(ctx, output, global, gen, reason, true);
        return null;
    }
    return if (ctx.hasException()) ctx.takeException() else try exception_ops.promiseErrorValue(ctx, global, err);
}

fn execBody(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    arg: ResumeArg,
) HostError!ExecOutcome {
    // A failed await/yield setup re-enters the body with a throw completion
    // (qjs `throw_flag=TRUE; goto resume_exec`). Loop rather than recurse:
    // a body that keeps catching such failures must not grow the native stack.
    var current = arg;
    while (true) {
        setState(gen, .executing);
        var resume_value: ?core.JSValue = null;
        switch (current) {
            .start => {},
            .next => |value| {
                call_runtime.setGeneratorResumeCompletion(gen, .next);
                resume_value = value;
            },
            .throw_ => |value| {
                call_runtime.setGeneratorResumeCompletion(gen, .throw);
                resume_value = value;
            },
            .return_ => |value| {
                call_runtime.setGeneratorResumeCompletion(gen, .return_);
                resume_value = value;
            },
            .yield_star => |ys| {
                call_runtime.setGeneratorResumeCompletion(gen, ys.completion);
                resume_value = ys.value;
            },
        }
        const result = resumeBodyValue(ctx, output, global, gen, resume_value) catch |err| {
            switch (err) {
                error.OutOfMemory, error.ProcessExit => return err,
                else => {},
            }
            // exception completion: complete then reject with the pending
            // exception
            const reason = try exception_ops.promiseErrorValue(ctx, global, err);
            complete(ctx, gen);
            try settleHead(ctx, output, global, gen, reason, true);
            return .settled;
        };

        const suspended = gen.generatorJustYielded() and !gen.generatorDone();
        if (!suspended) {
            complete(ctx, gen);
            try resolveHead(ctx, output, global, gen, result, true);
            return .settled;
        }

        switch (gen.generatorSuspendKind()) {
            .await_op => {
                // FUNC_RET_AWAIT
                asyncGeneratorAwait(ctx, output, global, gen, result, .await_resume) catch |err| {
                    switch (err) {
                        error.OutOfMemory, error.ProcessExit => return err,
                        else => {},
                    }
                    // qjs: throw_flag=TRUE; goto resume_exec
                    current = .{ .throw_ = try awaitSetupFailure(ctx, output, global, gen, err) orelse return .settled };
                    continue;
                };
                return .parked;
            },
            .yield => {
                // zjs adaptation of the compiler-emitted OP_await before OP_yield:
                // await the yield operand; the fulfilled value
                // settles the head request as {value, done:false}.
                asyncGeneratorAwait(ctx, output, global, gen, result, .yield_operand) catch |err| {
                    switch (err) {
                        error.OutOfMemory, error.ProcessExit => return err,
                        else => {},
                    }
                    current = .{ .throw_ = try awaitSetupFailure(ctx, output, global, gen, err) orelse return .settled };
                    continue;
                };
                return .parked;
            },
            .yield_star => {
                // FUNC_RET_YIELD_STAR: the value was
                // already awaited by the compiled yield* loop; resolve directly.
                setState(gen, .suspended_yield_star);
                try resolveHead(ctx, output, global, gen, result, false);
                return .settled;
            },
            .none => {
                // A generator body suspension always records a kind; reaching here
                // means the save-site bookkeeping broke.
                std.debug.assert(false);
                return error.TypeError;
            },
        }
    }
}

// ---------------------------------------------------------------------------
// The FIFO drain loop (mirrors js_async_generator_resume_next, quickjs.c)
// ---------------------------------------------------------------------------

pub fn resumeNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
) HostError!void {
    while (true) {
        const queue = gen.asyncGeneratorQueue();
        if (queue.len == 0) return;
        const head_completion = queue[0].completion;
        const head_result = queue[0].result;
        switch (generatorState(gen)) {
            // Parked at an await: only the resume trampoline re-enters
            // (quickjs.c resume_exec is trampoline-driven; enqueue
            // guards on state != EXECUTING).
            .executing => return,
            .awaiting_return => return,
            .suspended_start => {
                if (head_completion == .next) {
                    switch (try execBody(ctx, output, global, gen, .start)) {
                        .parked => return,
                        .settled => continue,
                    }
                } else {
                    // return/throw before start: complete, then the same
                    // request re-dispatches in the COMPLETED state
                    complete(ctx, gen);
                    continue;
                }
            },
            .completed => {
                if (head_completion == .next) {
                    try resolveHead(ctx, output, global, gen, core.JSValue.undefinedValue(), true);
                } else if (head_completion == .return_) {
                    setState(gen, .awaiting_return);
                    try completedReturn(ctx, output, global, gen, head_result);
                } else {
                    try settleHead(ctx, output, global, gen, head_result, true);
                }
                // AsyncGeneratorDrainQueue keeps settling queued requests;
                // a `return` parks in awaiting_return and stops the loop.
                // QuickJS handles one request here and leaves the rest
                // pending until the next call.
                continue;
            },
            .suspended_yield => {
                if (head_completion == .throw) {
                    switch (try execBody(ctx, output, global, gen, .{ .throw_ = head_result })) {
                        .parked => return,
                        .settled => continue,
                    }
                } else if (head_completion == .return_) {
                    switch (try execBody(ctx, output, global, gen, .{ .return_ = head_result })) {
                        .parked => return,
                        .settled => continue,
                    }
                } else {
                    switch (try execBody(ctx, output, global, gen, .{ .next = head_result })) {
                        .parked => return,
                        .settled => continue,
                    }
                }
            },
            .suspended_yield_star => {
                // All three completions resume the compiled yield* loop with
                // the two-slot (value, completion) push.
                switch (try execBody(ctx, output, global, gen, .{ .yield_star = .{ .value = head_result, .completion = head_completion } })) {
                    .parked => return,
                    .settled => continue,
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Enqueue (mirrors js_async_generator_next, quickjs.c; magic:
// next=0 / return=1 / throw=2)
// ---------------------------------------------------------------------------

pub fn asyncGeneratorEnqueue(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    args: []const core.JSValue,
    completion: ResumeCompletion,
) HostError!core.JSValue {
    const rt = ctx.runtime;
    const gen_global = gen.generatorFunctionRealmGlobalPtr() orelse global;
    // Capability FIRST (observable via then-getter ticks; quickjs.c).
    const promise = try core.promise.constructWithPrototype(ctx, promisePrototypeFromGlobal(rt, gen_global));
    const resolving = try createPromiseResolvingPair(rt, gen_global, promise);
    const arg = if (args.len > 0) args[0] else core.JSValue.undefinedValue();
    const req = AsyncGeneratorRequest{
        .completion = completion,
        .result = arg,
        .promise = promise,
        .resolve = resolving.resolve,
        .reject = resolving.reject,
    };
    try pushRequest(rt, gen, req);
    if (generatorState(gen) != .executing) {
        try resumeNext(ctx, output, gen_global, gen);
    }
    return promise;
}

// ---------------------------------------------------------------------------
// Trampoline dispatch (mirrors js_async_generator_resolve_function,
// quickjs.c)
// ---------------------------------------------------------------------------

/// The body of an async generator's internal Await handler: the payload-free
/// `async_function_resolve`/`_reject` object `resolveFunction` creates
/// (js_async_generator_resolve_function, quickjs.c).
fn asyncGeneratorResolve(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    gen: *core.Object,
    action: ResolveAction,
    is_reject: bool,
    arg: core.JSValue,
) HostError!?core.JSValue {
    const gen_global = gen.generatorFunctionRealmGlobalPtr() orelse global;
    switch (action) {
        .none => return null,
        .awaiting_return => {
            // AsyncGeneratorAwaitReturn: settle the head as COMPLETED, then
            // AsyncGeneratorDrainQueue (QuickJS skips the drain).
            const st = generatorState(gen);
            if (st != .awaiting_return and st != .completed) return core.JSValue.undefinedValue();
            setState(gen, .completed);
            if (is_reject) {
                try settleHead(ctx, output, gen_global, gen, arg, true);
            } else {
                try resolveHead(ctx, output, gen_global, gen, arg, true);
            }
            try resumeNext(ctx, output, gen_global, gen);
            return core.JSValue.undefinedValue();
        },
        .await_resume => {
            // magic 0/1, stale-trampoline guard.
            if (generatorState(gen) != .executing) return core.JSValue.undefinedValue();
            if (is_reject) {
                _ = try execBody(ctx, output, gen_global, gen, .{ .throw_ = arg });
            } else {
                _ = try execBody(ctx, output, gen_global, gen, .{ .next = arg });
            }
            try resumeNext(ctx, output, gen_global, gen);
            return core.JSValue.undefinedValue();
        },
        .yield_operand => {
            if (generatorState(gen) != .executing) return core.JSValue.undefinedValue();
            if (is_reject) {
                // Rejected yield operand: thrown at the yield site, catchable
                // in the body (qjs: the compiled OP_await rejects there).
                _ = try execBody(ctx, output, gen_global, gen, .{ .throw_ = arg });
            } else {
                setState(gen, .suspended_yield);
                try resolveHead(ctx, output, gen_global, gen, arg, false);
            }
            try resumeNext(ctx, output, gen_global, gen);
            return core.JSValue.undefinedValue();
        },
    }
}
