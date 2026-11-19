//! Synchronous/async iterator protocols, VM iterator records, and iterator helpers.
//!
//! Values held only in native locals are rooted (value-root frames) across
//! anything that can allocate; a VM for-of record keeps its iterator and
//! `next` on the operand stack. Keep the `ctx`/`output`/`global`/
//! caller-function/caller-frame tuple explicit and never share iterator hot
//! arms with cold protocol fallbacks.

const std = @import("std");

const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const method_ids = core.host_function.builtin_method_ids;
const frame_mod = @import("frame.zig");
const property_ops = @import("property_ops.zig");
const call_runtime = @import("call_runtime.zig");
const call_site_mod = @import("call_site.zig");
const exception_ops = @import("exception_ops.zig");
const array_ops = @import("array_ops.zig");
const collection_ops = @import("collection_ops.zig");
const builtin_glue = @import("builtin_glue.zig");
const disposable_ops = @import("disposable_ops.zig");

const object_ops = @import("object_ops.zig");
const promise_ops = @import("promise_ops.zig");
const string_ops = @import("string_ops.zig");
const stack_mod = @import("stack.zig");
const value_ops = @import("value_ops.zig");
const HostError = exception_ops.HostError;
const Vm = @import("tailcall_dispatch.zig").Vm;
const catchVmError = object_ops.catchVmError;
const op = bytecode.opcode.op;

const CallSite = call_site_mod.CallSite;
const for_in_iterator_kind: u8 = 251;

fn forOfStart(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
    catch_target: ?usize,
    is_async: bool,
) !void {
    const iterable = try stack.pop();

    if (is_async) {
        const async_iterator_atom = core.atom.ids.Symbol_asyncIterator;
        const async_method = try object_ops.getValueProperty(ctx, output, global, iterable, async_iterator_atom, function, frame);
        if (!async_method.is(.undefined_value) and !async_method.is(.null_value)) {
            if (!call_runtime.isCallableValue(async_method)) return error.NotAFunction;
            const iterator_value = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterable, async_method, &.{}, function, frame);
            _ = try property_ops.expectObject(iterator_value);
            const next_method = try iteratorNextMethod(ctx, output, global, iterator_value, function, frame, object_ops.getValueProperty);
            try pushForAwaitRecord(stack, iterator_value, next_method);
            return;
        }
    }

    if (!is_async) {
        if (try pristineArrayForOfStart(ctx, stack, iterable, catch_target)) return;
        if (try pristineGeneratorForOfStart(ctx, global, stack, iterable, catch_target)) return;
    }
    const iterator_method = try call_runtime.getIteratorMethod(ctx, output, global, iterable);
    if (!call_runtime.isCallableValue(iterator_method)) {
        _ = try exception_ops.throwTypeErrorMessage(ctx, global, "value is not iterable");
        unreachable;
    }
    // %IteratorPrototype%[@@iterator] returns its receiver: an iterator
    // object (a.keys(), m.entries(), a generator) is its own iterator.
    const iterator_value = if (iterable.is(.object) and isIteratorPrototypeIteratorMethod(iterator_method))
        iterable
    else
        try array_ops.builtinArrayValuesIterator(ctx, global, iterable, iterator_method) orelse
            try collection_ops.builtinCollectionIterator(ctx, global, iterable, iterator_method) orelse
            try call_runtime.callSyncGeneratorFunctionDirect(ctx, output, global, iterable, iterator_method, &.{}) orelse
            try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterable, iterator_method, &.{}, function, frame);
    _ = try property_ops.expectObject(iterator_value);
    if (is_async) {
        const wrapper = try createAsyncFromSyncIterator(ctx, output, global, iterator_value, function, frame, object_ops.getValueProperty);
        const next_method = try iteratorNextMethod(ctx, output, global, wrapper, function, frame, object_ops.getValueProperty);
        try pushForAwaitRecord(stack, wrapper, next_method);
        return;
    }

    const next_method = try iteratorNextMethod(ctx, output, global, iterator_value, function, frame, object_ops.getValueProperty);
    try stack.reserveAdditional(3);
    stack.pushAssumeCapacity(iterator_value);
    stack.pushAssumeCapacity(recordNextMethod(next_method));
    stack.pushAssumeCapacity(iteratorCatchMarker(catchTargetMarkerValue(catch_target)));
}

/// The `next` an iterator record stores. An int32 in that slot is reserved
/// for the virtual array record's index (`pristineArrayForOfStart`), so a
/// `next` that is an int32 is stored as undefined: the slot is only ever
/// called, and either one fails that call with the same TypeError.
inline fn recordNextMethod(next_method: core.JSValue) core.JSValue {
    return if (next_method.is(.int)) core.JSValue.undefinedValue() else next_method;
}

/// GetIterator's `Call(method, obj)`: the intrinsic
/// `%IteratorPrototype%[@@iterator]` returns its receiver, so an object
/// source (a Map/Set/String/generator iterator being spread or iterated) is
/// its own iterator without the native call.
pub fn callIteratorMethod(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    source: core.JSValue,
    method: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (source.is(.object) and isIteratorPrototypeIteratorMethod(method)) return source;
    if (try array_ops.builtinArrayValuesIterator(ctx, global, source, method)) |iterator| return iterator;
    // A generator method (`*[Symbol.iterator]() {...}`) creates its generator
    // without the general call route.
    if (try call_runtime.callSyncGeneratorFunctionDirect(ctx, output, global, source, method, &.{})) |iterator| return iterator;
    return call_runtime.callValueOrBytecodeRoot(ctx, output, global, source, method, &.{}, caller_function, caller_frame);
}

fn isIteratorPrototypeIteratorMethod(method: core.JSValue) bool {
    const function_object = objectFromValue(method) orelse return false;
    if (function_object.class_id != core.class.ids.c_function) return false;
    const ref = core.function.decodeNativeBuiltinId(function_object.nativeFunctionId()) orelse return false;
    return ref.domain == .iterator and ref.id == @intFromEnum(method_ids.iterator.IntrinsicMethod.iterator);
}

/// `for_of_start` over a plain array whose `[Symbol.iterator]` and
/// %ArrayIteratorPrototype%.next are both still their intrinsics: both Gets
/// of the protocol are then plain data reads with a known answer, and the
/// Array Iterator they would produce is reachable from nowhere but the
/// record. So the record pushed is VIRTUAL -- `[array, index, marker]`, the
/// int32 index sitting in the `next` slot where no callable can be mistaken
/// for it -- and no iterator is allocated. `virtualArrayRecordStep` steps it;
/// a consumer that needs the protocol's own record (a step that may run code,
/// `yield*`, a `return` method to call) gets it from
/// `materializeVirtualArrayRecord`, which builds the Array Iterator at the
/// current index and puts the captured intrinsic `next` back.
/// False (nothing done) when any condition fails.
/// %ArrayIteratorPrototype%.next is still the built-in. A realm that has not
/// built that prototype yet has handed out no Array Iterator to change it.
pub fn arrayIteratorNextPristine(ctx: *core.JSContext) bool {
    const iterator_prototype = ctx.classPrototypeObject(core.class.ids.array_iterator) orelse return true;
    var slow = false;
    const next_method = iterator_prototype.findOwnDataValueFast(core.atom.ids.next, &slow) orelse return false;
    if (slow) return false;
    const next_function = objectFromValue(next_method) orelse return false;
    return next_function.isArrayIteratorNextFunction();
}

/// `for_of_start` over a generator object whose protocol is untouched: no
/// own property on the generator, only empty ordinary objects between it and
/// %GeneratorPrototype% (the generator function's own `prototype`), the
/// intrinsic `next` there with no `[Symbol.iterator]` beside it, and the
/// intrinsic `[Symbol.iterator]` on %IteratorPrototype%. GetIterator's two
/// Gets then have known answers -- the generator itself and that `next` --
/// and are three probes instead of a walk of the whole chain for each.
/// False (nothing done) when any condition fails.
fn pristineGeneratorForOfStart(
    ctx: *core.JSContext,
    global: *core.Object,
    stack: *stack_mod.Stack,
    iterable: core.JSValue,
    catch_target: ?usize,
) !bool {
    const generator = objectFromValue(iterable) orelse return false;
    if (generator.class_id != core.class.ids.generator) return false;
    const generator_prototype = try object_ops.generatorPrototypeFromGlobal(ctx.runtime, global);
    var link = generator;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        if (hops == 3 or link.shape_ref.prop_count != 0 or link.hasExoticMethods()) return false;
        link = link.getPrototype() orelse return false;
        if (link == generator_prototype) break;
        if (link.class_id != core.class.ids.object) return false;
    }
    if (generator_prototype.hasExoticMethods()) return false;
    var slow = false;
    const next_method = generator_prototype.findOwnDataValueFast(core.atom.ids.next, &slow) orelse return false;
    const next_function = objectFromValue(next_method) orelse return false;
    if (!next_function.isGeneratorNextFunction()) return false;
    if (generator_prototype.findProperty(core.atom.ids.Symbol_iterator) != null) return false;
    const iterator_prototype = generator_prototype.getPrototype() orelse return false;
    if (iterator_prototype.hasExoticMethods()) return false;
    const iterator_method = iterator_prototype.findOwnDataValueFast(core.atom.ids.Symbol_iterator, &slow) orelse return false;
    if (!isIteratorPrototypeIteratorMethod(iterator_method)) return false;
    try stack.reserveAdditional(3);
    stack.pushAssumeCapacity(iterable);
    stack.pushAssumeCapacity(next_method);
    stack.pushAssumeCapacity(iteratorCatchMarker(catchTargetMarkerValue(catch_target)));
    return true;
}

fn pristineArrayForOfStart(
    ctx: *core.JSContext,
    stack: *stack_mod.Stack,
    iterable: core.JSValue,
    catch_target: ?usize,
) !bool {
    if (pristineArrayIterationSource(ctx, iterable) == null) return false;
    try stack.reserveAdditional(3);
    stack.pushAssumeCapacity(iterable);
    stack.pushAssumeCapacity(core.JSValue.int32(0));
    stack.pushAssumeCapacity(iteratorCatchMarker(catchTargetMarkerValue(catch_target)));
    return true;
}

/// `iterable` as the Array it is, when GetIterator on it is two plain data
/// reads with a known answer: an Array of this realm's %Array.prototype%
/// with no `[Symbol.iterator]` of its own, while that prototype's is still
/// `Array.prototype.values` and %ArrayIteratorPrototype%.next is still the
/// intrinsic. Its iteration is then an Array Iterator's `values` steps and
/// nothing else.
pub fn pristineArrayIterationSource(ctx: *core.JSContext, iterable: core.JSValue) ?*core.Object {
    const array = objectFromValue(iterable) orelse return null;
    if (array.class_id != core.class.ids.array or array.proxyTarget() != null) return null;
    const array_prototype = ctx.classPrototypeObject(core.class.ids.array) orelse return null;
    if (array.getPrototype() != array_prototype) return null;
    const intrinsic_values = ctx.cached_values[@intFromEnum(core.object.RealmValueSlot.array_prototype_values)] orelse return null;
    var slow = false;
    if (array.findOwnDataValueFast(core.atom.ids.Symbol_iterator, &slow) != null or slow) return null;
    const method = array_prototype.findOwnDataValueFast(core.atom.ids.Symbol_iterator, &slow) orelse return null;
    if (slow or !method.same(intrinsic_values)) return null;
    const iterator_prototype = ctx.classPrototypeObject(core.class.ids.array_iterator) orelse return null;
    const next_method = iterator_prototype.findOwnDataValueFast(core.atom.ids.next, &slow) orelse return null;
    if (slow) return null;
    const intrinsic_next = ctx.cached_values[@intFromEnum(core.object.RealmValueSlot.array_iterator_prototype_next)] orelse return null;
    if (!next_method.same(intrinsic_next)) return null;
    return array;
}

/// The record at `record` is a virtual array record (see
/// `pristineArrayForOfStart`): only that start puts an int32 in a record's
/// `next` slot (`recordNextMethod`). An exhausted one (iterator slot
/// undefined) still answers true; every consumer tests exhaustion first.
pub inline fn isVirtualArrayRecord(record: *const [2]core.JSValue) bool {
    return record[1].is(.int);
}

/// One step of a live virtual array record over `array` (its iterator slot):
/// %ArrayIteratorPrototype%.next's steps for a `values` iterator, when the
/// element is a fast array's own. Null with nothing advanced otherwise -- the
/// caller materializes the record and takes the generic step.
pub inline fn virtualArrayRecordStep(array: *core.Object, record: *[2]core.JSValue) ?IteratorStep {
    std.debug.assert(array.class_id == core.class.ids.array);
    const index: u32 = @intCast(record[1].as(.int).?);
    if (index >= array.arrayLength()) {
        record[0] = core.JSValue.undefinedValue();
        return .{ .value = core.JSValue.undefinedValue(), .done = true };
    }
    const value = array.fastArrayElement(index) orelse return null;
    if (index == std.math.maxInt(i32)) return null;
    record[1] = core.JSValue.int32(@intCast(index + 1));
    return .{ .value = value, .done = false };
}

/// Replace a live virtual array record at `iterator_index` by the record the
/// generic protocol would hold at this point: a `values` Array Iterator
/// about to read the record's index, and the intrinsic `next` the start
/// verified. Any other record (real, or exhausted) is left alone.
pub fn materializeVirtualArrayRecord(ctx: *core.JSContext, global: *core.Object, stack: *stack_mod.Stack, iterator_index: usize) !void {
    const record = stack.values[iterator_index..][0..2];
    if (!isVirtualArrayRecord(record) or record[0].is(.undefined_value)) return;
    const index: usize = @intCast(record[1].as(.int).?);
    const iterator = try array_ops.createArrayValuesIteratorAt(ctx, global, record[0], index);
    // The start required the slot, and nothing clears it.
    record[1] = ctx.cached_values[@intFromEnum(core.object.RealmValueSlot.array_iterator_prototype_next)].?;
    record[0] = iterator;
}

/// IteratorClose of a live virtual array record has nothing to call: the
/// Array Iterator it stands for owns no properties, so `return` is looked up
/// from %ArrayIteratorPrototype% on.
pub fn virtualArrayRecordClosesSilently(ctx: *core.JSContext) bool {
    const iterator_prototype = ctx.classPrototypeObject(core.class.ids.array_iterator) orelse return false;
    return ordinaryChainLacks(iterator_prototype.value(), core.atom.ids.return_);
}

pub noinline fn forOfStartVm(vm: *Vm, opc: u8) HostError!void {
    forOfStart(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame, vm.catch_target.*, opc == op.for_await_of_start) catch |err| return catchVmError(vm, err);
}

fn catchTargetMarkerValue(catch_target: ?usize) i32 {
    return if (catch_target) |target| @intCast(target) else -1;
}

fn iteratorNextMethod(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    function: ?*const bytecode.FunctionBytecode,
    frame: ?*frame_mod.Frame,
    comptime getValueProperty: anytype,
) !core.JSValue {
    const next_key = core.atom.ids.next;
    // A data `next` on an ordinary chain (generators, builtin iterators)
    // needs no full [[Get]]; an injected getter (tests) is always used.
    if (comptime getValueProperty == object_ops.getValueProperty) {
        if (property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, iterator_value, next_key)) |found| return found;
    }
    const next_method = try getValueProperty(ctx, output, global, iterator_value, next_key, function, frame);
    return next_method;
}

fn pushForAwaitRecord(
    stack: *stack_mod.Stack,
    iterator_value: core.JSValue,
    next_method: core.JSValue,
) !void {
    try stack.reserveAdditional(3);
    stack.pushAssumeCapacity(iterator_value);
    stack.pushAssumeCapacity(recordNextMethod(next_method));
    stack.pushAssumeCapacity(asyncIteratorCatchMarker());
}

pub fn createAsyncFromSyncIterator(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    sync_iterator: core.JSValue,
    function: ?*const bytecode.FunctionBytecode,
    frame: ?*frame_mod.Frame,
    comptime getValueProperty: anytype,
) !core.JSValue {
    const rt = ctx.runtime;
    var rooted_sync_iterator = sync_iterator;
    var rooted_next_method = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{ &rooted_sync_iterator, &rooted_next_method });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    rooted_next_method = try iteratorNextMethod(ctx, output, global, rooted_sync_iterator, function, frame, getValueProperty);

    const wrapper = try core.Object.create(rt, core.class.ids.async_from_sync_iterator, null);
    errdefer core.Object.destroyFromHeader(rt, wrapper.gcHeader());
    try wrapper.setOptionalValueSlot(rt, wrapper.iteratorTargetSlot(), rooted_sync_iterator);
    try wrapper.setOptionalValueSlot(rt, wrapper.iteratorNextSlot(), rooted_next_method);

    const next_fn = try asyncFromSyncMethod(ctx, "next", .async_from_sync_iterator_next);
    try defineMethodProperty(rt, wrapper, core.atom.ids.next, next_fn);

    const return_fn = try asyncFromSyncMethod(ctx, "return", .async_from_sync_iterator_return);
    try defineMethodProperty(rt, wrapper, core.atom.ids.return_, return_fn);

    const throw_fn = try asyncFromSyncMethod(ctx, "throw", .async_from_sync_iterator_throw);
    try defineMethodProperty(rt, wrapper, core.atom.ids.throw, throw_fn);
    return wrapper.value();
}

var test_async_from_sync_next_method: core.JSValue = core.JSValue.undefinedValue();

fn testAsyncFromSyncGetValueProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    key: core.Atom,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = ctx;
    _ = output;
    _ = global;
    _ = value;
    _ = key;
    _ = caller_function;
    _ = caller_frame;
    return test_async_from_sync_next_method;
}

fn testAsyncFromSyncIsCallable(value: core.JSValue) bool {
    return value.is(.function_bytecode) or objectFromValue(value) != null;
}

test "createAsyncFromSyncIterator roots direct function bytecode next method while creating wrapper" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.global_object, null);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const function_proto = try core.Object.create(rt, core.class.ids.object, null);
    ctx.cached_function_proto = function_proto;
    const iterator = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-async-from-sync-next-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{
        .flags = .{ .func_kind = .generator },
        .cpool_count = 1,
    }, &.{try rt.symbolValue(symbol_atom)});

    const next_method = core.JSValue.functionBytecode(&fb.header);
    test_async_from_sync_next_method = next_method;
    defer test_async_from_sync_next_method = core.JSValue.undefinedValue();

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const wrapper_value = try createAsyncFromSyncIterator(
        ctx,
        null,
        global,
        iterator.value(),
        null,
        null,
        testAsyncFromSyncGetValueProperty,
    );
    const wrapper = objectFromValue(wrapper_value) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const stored = wrapper.iteratorNext() orelse return error.TypeError;
    try std.testing.expect(stored.same(next_method));

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

fn asyncFromSyncMethod(ctx: *core.JSContext, name: []const u8, method: method_ids.iterator.IntrinsicMethod) !core.JSValue {
    const function = try core.function.nativeFunction(ctx, name, 0);
    (try property_ops.expectObject(function)).setNativeBuiltinIdAndRecord(core.function.nativeBuiltinId(.iterator, @intFromEnum(method)));
    return function;
}

/// Writable, configurable, non-enumerable: the attributes of a built-in method.
fn defineMethodProperty(rt: *core.JSRuntime, object: *core.Object, key: core.Atom, value: core.JSValue) !void {
    try object.defineOwnProperty(rt, key, core.Descriptor.data(value, .method));
}

fn forInStart(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
) !void {
    try stack.reserveAdditional(1);
    const object_value = try stack.pop();
    const iterator = try createForInIterator(ctx, output, global, object_value);
    try stack.pushOwned(iterator);
}

pub noinline fn forInStartVm(vm: *Vm) HostError!void {
    forInStart(vm.ctx, vm.output, vm.global, vm.stack) catch |err| return catchVmError(vm, err);
}

pub fn iteratorNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    if (stack.len() < 4) return error.StackUnderflow;

    try materializeVirtualArrayRecord(ctx, global, stack, stack.len() - 4);
    const iterator_value = stack.values[stack.len() - 4];
    const next_method = stack.values[stack.len() - 3];
    const arg_value = stack.values[stack.len() - 1];

    // `yield*` over a generator whose `next` is the intrinsic one: step it
    // directly, as for-of does, instead of through the native call protocol.
    // The result object is still built -- `yield*` hands it on unchanged.
    const result = if (isIntrinsicGeneratorStep(iterator_value, next_method))
        try call_runtime.generatorNext(ctx, output, global, iterator_value, &.{arg_value})
    else if (builtinStepInRealm(next_method, global)) native: {
        // This realm's builtin iterator (array, collection, string, typed
        // array, helper): its `next` ignores the argument and returns a fresh
        // `{ value, done }`, which a native step plus the same result object
        // reproduces without the call protocol.
        const step = (try builtinIteratorStep(ctx, output, global, iterator_value, next_method)) orelse
            break :native try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, next_method, &.{arg_value}, function, frame);
        break :native try createIteratorResult(ctx.runtime, global, step.value, step.done);
    } else try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, next_method, &.{arg_value}, function, frame);
    _ = try stack.pop();
    try stack.pushOwned(result);
}

/// The source array when iterating `source` with `method` is unobservable:
/// `method` is the realm's intrinsic `Array.prototype.values`,
/// %ArrayIteratorPrototype%.next is still the intrinsic, and the source is a
/// hole-free fast array. The iteration then yields exactly the current
/// elements in order and runs no code (qjs js_append_enumerate's shortcut),
/// so a consumer may read them directly -- as long as nothing it does
/// before it is finished can run code either.
pub fn unobservableDenseArrayIteration(ctx: *core.JSContext, source: core.JSValue, method: core.JSValue) ?*core.Object {
    const array = objectFromValue(source) orelse return null;
    if (array.class_id != core.class.ids.array or !array.flags.fast_array or array.proxyTarget() != null) return null;
    const intrinsic_values = ctx.cached_values[@intFromEnum(core.object.RealmValueSlot.array_prototype_values)] orelse return null;
    if (!method.same(intrinsic_values)) return null;
    const iterator_prototype = ctx.classPrototypeObject(core.class.ids.array_iterator) orelse return null;
    var slow_next = false;
    const next_value = iterator_prototype.findOwnDataValueFast(core.atom.ids.next, &slow_next) orelse return null;
    const next_function = objectFromValue(next_value) orelse return null;
    if (!next_function.isArrayIteratorNextFunction()) return null;
    if (@as(usize, array.arrayLength()) != array.arrayElements().len) return null;
    return array;
}

pub fn builtinStepInRealm(next_method: core.JSValue, global: *core.Object) bool {
    const function = objectFromValue(next_method) orelse return false;
    if (function.class_id != core.class.ids.c_function) return false;
    return object_ops.objectRealmGlobal(function) == global;
}

pub inline fn isIntrinsicGeneratorStep(iterator_value: core.JSValue, next_method: core.JSValue) bool {
    const iterator = objectFromValue(iterator_value) orelse return false;
    if (iterator.class_id != core.class.ids.generator) return false;
    const next_function = objectFromValue(next_method) orelse return false;
    return next_function.isGeneratorNextFunction();
}

pub noinline fn iteratorNextVm(vm: *Vm) HostError!void {
    iteratorNext(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

fn iteratorCheckObject(stack: *stack_mod.Stack) !void {
    const value = stack.peekBorrowed() orelse return error.StackUnderflow;
    if (!value.is(.object)) return error.InvalidIteratorResult;
}

pub noinline fn iteratorCheckObjectVm(vm: *Vm) HostError!void {
    iteratorCheckObject(vm.stack) catch |err| return catchVmError(vm, err);
}

fn forAwaitOfNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    if (stack.len() < 3) return error.StackUnderflow;
    const record_index = stack.len() - 3;
    const marker_index = stack.len() - 1;
    const iterator_value = stack.values[record_index];
    const next_method = stack.values[record_index + 1];

    stack.values[marker_index] = core.JSValue.undefinedValue();

    const result = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, next_method, &.{}, function, frame);
    try stack.pushOwned(result);
}

pub noinline fn forAwaitOfNextVm(vm: *Vm) HostError!void {
    forAwaitOfNext(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

fn iteratorGetValueDone(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    try stack.reserveAdditional(1);
    if (stack.len() < 2) return error.StackUnderflow;
    const object_value = try stack.pop();
    _ = try property_ops.expectObject(object_value);

    const done = try object_ops.getValueProperty(ctx, output, global, object_value, core.atom.ids.done, function, frame);
    const done_bool = value_ops.valueTruthy(done);

    // §14.7.5.7 step 6: `value` is read only when the result is not done.
    const value = if (done_bool)
        core.JSValue.undefinedValue()
    else
        try object_ops.getValueProperty(ctx, output, global, object_value, core.atom.ids.value, function, frame);

    const marker_index = stack.len() - 1;
    stack.values[marker_index] = asyncIteratorCatchMarker();
    // A finished iterator is not closed (§14.7.5.7: `done` returns without
    // AsyncIteratorClose); an undefined iterator slot makes the loop's
    // shared iterator_close a no-op, as for_of_next does for sync loops.
    if (done_bool) {
        if (stack.len() < 3) return error.StackUnderflow;
        stack.values[stack.len() - 3] = core.JSValue.undefinedValue();
    }

    stack.pushOwnedAssumeCapacity(value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(done_bool));
}

pub noinline fn iteratorGetValueDoneVm(vm: *Vm) HostError!void {
    iteratorGetValueDone(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

fn iteratorCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    if (frame.pc >= function.byteCode().len) return error.InvalidBytecode;
    const flags = function.byteCode()[frame.pc];
    frame.pc += 1;
    if (stack.len() < 4) return error.StackUnderflow;

    try materializeVirtualArrayRecord(ctx, global, stack, stack.len() - 4);
    const iterator_value = stack.values[stack.len() - 4];
    const arg_value = stack.values[stack.len() - 1];

    const atom_id = if ((flags & 1) != 0) core.atom.ids.throw else core.atom.ids.return_;
    const method = try object_ops.getValueProperty(ctx, output, global, iterator_value, atom_id, function, frame);
    if (method.is(.undefined_value) or method.is(.null_value)) {
        try stack.pushOwned(core.JSValue.boolean(true));
        return;
    }

    const result = if ((flags & 2) != 0)
        try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, method, &.{}, function, frame)
    else
        try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, method, &.{arg_value}, function, frame);

    try stack.reserveAdditional(1);
    _ = try stack.pop();
    stack.pushOwnedAssumeCapacity(result);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(false));
}

pub noinline fn iteratorCallVm(vm: *Vm) HostError!void {
    iteratorCall(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

/// Resolve the iterator record addressed by a `for_of_next depth` operand.
/// The depth is part of the bytecode contract: accepting another iterator
/// found elsewhere on the operand stack would silently execute malformed
/// bytecode and can close the wrong iterator on an abrupt completion.
pub fn forOfIteratorIndex(stack: *const stack_mod.Stack, depth: u8) !usize {
    const required = @as(usize, depth) + 3;
    if (stack.len() < required) return error.InvalidBytecode;
    const iterator_index = stack.len() - required;
    const iterator = stack.values[iterator_index];
    const catch_marker = stack.values[iterator_index + 2];
    if (!isIteratorCatchMarker(catch_marker)) return error.InvalidBytecode;
    if (!iterator.is(.undefined_value) and !iterator.is(.object)) return error.InvalidBytecode;
    return iterator_index;
}

fn forOfNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    if (frame.pc >= function.byteCode().len) return error.InvalidBytecode;
    const depth = function.byteCode()[frame.pc];
    frame.pc += 1;
    // forOfIteratorIndex guarantees stack.len() >= iterator_index + 3 for the
    // fast paths below and the generic step.
    const iterator_index = try forOfIteratorIndex(stack, depth);
    errdefer abandonForOfIteratorAtIndex(stack, iterator_index);
    try materializeVirtualArrayRecord(ctx, global, stack, iterator_index);
    // One class read picks the fast path, instead of each probe decoding
    // the iterator to reject it.
    if (objectFromValue(stack.values[iterator_index])) |iterator| switch (iterator.class_id) {
        core.class.ids.array_iterator => if (try fastArrayForOfNext(ctx, stack, iterator_index, iterator)) return,
        core.class.ids.map_iterator, core.class.ids.set_iterator => if (try fastMapSetForOfNext(ctx, stack, iterator_index, iterator)) return,
        core.class.ids.generator => if (try fastGeneratorForOfNext(ctx, output, global, stack, iterator_index, iterator)) return,
        else => {},
    };
    const iterator_value = stack.values[iterator_index];
    var value: core.JSValue = undefined;
    var done: bool = undefined;
    if (iterator_value.is(.undefined_value)) {
        value = core.JSValue.undefinedValue();
        done = true;
    } else {
        const next_method = stack.values[iterator_index + 1];
        const step = try iteratorStepWithNext(ctx, output, global, iterator_value, next_method, function, frame);
        value = step.value;
        done = step.done;
    }
    try stack.reserveAdditional(2);
    if (done) stack.values[iterator_index] = core.JSValue.undefinedValue();
    stack.pushOwnedAssumeCapacity(value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(done));
}

/// Finish generic `for_of_next` after a bytecode `next()` method returned in
/// the current Machine. The caller stack was deliberately left untouched
/// while the moved method frame ran, so the bytecode depth operand identifies
/// the same iterator record it identified before the call. `next_result` is
/// owned by this function on every path.
pub fn finishForOfNextResult(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
    depth: u8,
    next_result: core.JSValue,
) !void {
    const iterator_index = try forOfIteratorIndex(stack, depth);
    errdefer abandonForOfIteratorAtIndex(stack, iterator_index);

    const next_object = objectFromValue(next_result) orelse return error.InvalidIteratorResult;
    const done_value = try iteratorResultProperty(
        ctx,
        output,
        global,
        next_object,
        next_result,
        core.atom.ids.done,
        function,
        frame,
    );

    const done = value_ops.valueTruthy(done_value);
    const value = if (done)
        core.JSValue.undefinedValue()
    else
        try iteratorResultProperty(
            ctx,
            output,
            global,
            next_object,
            next_result,
            core.atom.ids.value,
            function,
            frame,
        );

    // Normal bytecode frames reserve `stack_size + 1` at entry, so the two
    // for-of outputs fit without another call through the generic growth
    // path. Keep the checked fallback for synthetic/malformed bytecode and
    // any cold heap-backed frame whose capacity invariant is weaker.
    if (stack.len() > stack.capacity or stack.capacity - stack.len() < 2) {
        try stack.reserveAdditional(2);
    }
    if (done) {
        stack.values[iterator_index] = core.JSValue.undefinedValue();
    }
    stack.pushOwnedAssumeCapacity(value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(done));
}

/// qjs's `JS_IteratorNext2` reads `done`/`value` through the ordinary property
/// walker before falling into observable accessor/Proxy/exotic machinery. Use
/// the same split here: the fast probe walks ordinary shapes/prototypes and
/// returns a borrowed data value (or undefined for a true miss); every
/// observable action still delegates to the authoritative resolver.
inline fn iteratorResultProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
    receiver: core.JSValue,
    atom_id: core.Atom,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !core.JSValue {
    // Iterator-result objects overwhelmingly expose own `done`/`value` data
    // slots. Probe that exact qjs shape leg before paying the generic ordinary
    // prototype walk; accessors, var refs, auto-init and exotic receivers all
    // return null and retain the fallback below.
    if (object.proxyTarget() == null and !object.hasExoticMethods()) {
        var slow_property = false;
        if (object.findOwnDataValueFast(atom_id, &slow_property)) |borrowed| return borrowed;
        if (slow_property) {
            return object_ops.getValueProperty(ctx, output, global, receiver, atom_id, function, frame);
        }
    }
    if (property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, receiver, atom_id)) |borrowed| {
        return borrowed;
    }
    return object_ops.getValueProperty(ctx, output, global, receiver, atom_id, function, frame);
}

fn fastArrayForOfNext(ctx: *core.JSContext, stack: *stack_mod.Stack, iterator_index: usize, iterator: *core.Object) !bool {
    std.debug.assert(iterator.class_id == core.class.ids.array_iterator);
    // Room first, so a failed reserve leaves the iterator un-advanced.
    try stack.reserveAdditional(2);
    const step = arrayForOfStepNoAlloc(ctx.runtime, iterator, stack.values[iterator_index + 1]) orelse return false;
    if (step.done) stack.values[iterator_index] = core.JSValue.undefinedValue();
    stack.pushOwnedAssumeCapacity(step.value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(step.done));
    return true;
}

/// One step of a pristine Array Iterator (`keys` / `values` kind, intrinsic
/// `next`, plain dense target) that allocates nothing. Null with nothing
/// advanced when the iterator is not of that form.
/// %ArrayIteratorPrototype%.next over a numeric (non-BigInt) TypedArray: the
/// element is decoded in place, nothing allocates. A view with no live data
/// pointer (detached, out of bounds, or empty) is left to the generic step,
/// which throws the TypeError an out-of-bounds view requires.
fn numericTypedArrayIteratorStep(rt: *core.JSRuntime, iterator: *core.Object, target: *core.Object, kind: ArrayIteratorKind) ?IteratorStep {
    const payload = target.typedArrayPayloadFast() orelse return null;
    const data = payload.data orelse return null;
    const index = iterator.iteratorIndexSlot().*;
    if (index >= payload.live_length) {
        iterator.clearOptionalValueSlot(rt, iterator.iteratorTargetSlot());
        return .{ .value = core.JSValue.undefinedValue(), .done = true };
    }
    const position: u32 = @intCast(index);
    const value = switch (kind) {
        .key => core.JSValue.int32(@intCast(position)),
        .value => core.typed_array.decodeNumericElementByClass(target.class_id, data, position),
        .key_value => return null,
    };
    iterator.iteratorIndexSlot().* = index + 1;
    return .{ .value = value, .done = false };
}

/// %ArrayIteratorPrototype%.next over an arguments object: `length` is read
/// from its own plain data slot and an element from the dense storage (or,
/// mapped, from the parameter cell) without allocating. Anything else -- an
/// accessor or non-int `length`, a missing or remapped element -- is left to
/// the generic step, which runs the full Get.
fn argumentsIteratorStep(rt: *core.JSRuntime, iterator: *core.Object, target: *core.Object, kind: ArrayIteratorKind) ?IteratorStep {
    const length_value = target.getOwnDataPropertyValue(core.atom.ids.length) orelse return null;
    const length = length_value.as(.int) orelse return null;
    if (length < 0) return null;
    const index = iterator.iteratorIndexSlot().*;
    if (index >= @as(usize, @intCast(length))) {
        iterator.clearOptionalValueSlot(rt, iterator.iteratorTargetSlot());
        return .{ .value = core.JSValue.undefinedValue(), .done = true };
    }
    const position: u32 = @intCast(index);
    const value = switch (kind) {
        .key => core.JSValue.int32(@intCast(position)),
        .value => (if (target.class_id == core.class.ids.mapped_arguments)
            target.mappedArgumentsIntElementDup(position)
        else
            target.fastArrayElement(position)) orelse return null,
        .key_value => return null,
    };
    iterator.iteratorIndexSlot().* = index + 1;
    return .{ .value = value, .done = false };
}

fn arrayForOfStepNoAlloc(rt: *core.JSRuntime, iterator: *core.Object, next_method: core.JSValue) ?IteratorStep {
    const next_function = objectFromValue(next_method) orelse return null;
    if (!next_function.isArrayIteratorNextFunction()) return null;
    const kind = arrayIteratorKind(iterator);
    if (kind != .key and kind != .value) return null;
    const done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };
    const target_value = (iterator.iteratorTargetSlot().*) orelse return done_step;
    const target = objectFromValue(target_value) orelse return null;
    if (core.class.isNumericTypedArrayClass(target.class_id)) return numericTypedArrayIteratorStep(rt, iterator, target, kind);
    if (target.class_id == core.class.ids.arguments or target.class_id == core.class.ids.mapped_arguments) return argumentsIteratorStep(rt, iterator, target, kind);
    if (!target.isArray() or target.hasExoticMethods() or target.proxyTarget() != null) return null;
    const index = iterator.iteratorIndexSlot().*;
    const length: usize = @intCast(target.arrayLength());
    if (index >= length) {
        iterator.clearOptionalValueSlot(rt, iterator.iteratorTargetSlot());
        return done_step;
    }
    if (index > core.atom.max_int_atom) return null;
    const element_index: u32 = @intCast(index);
    const value = switch (kind) {
        .key => core.JSValue.int32(@intCast(element_index)),
        .value => blk: {
            if (target.findProperty(core.Atom.taggedInt(element_index)) != null) return null;
            const elements = target.arrayElements();
            if (index >= elements.len) return null;
            break :blk elements[index];
        },
        .key_value => unreachable,
    };
    iterator.iteratorIndexSlot().* = index + 1;
    return .{ .value = value, .done = false };
}

/// The allocating twin of `nativeForOfStepNoAlloc` for `entries()` of a
/// pristine Array or Map/Set iterator: the step builds the fresh `[key,
/// value]` pair. The caller has published its operand stack (the iterator
/// record is rooted) and stores the pair before anything else allocates.
/// Null with nothing advanced when the iterator is not of that form.
pub fn nativeForOfEntriesStep(ctx: *core.JSContext, iterator: *core.Object, next_method: core.JSValue) !?IteratorStep {
    switch (iterator.class_id) {
        core.class.ids.map_iterator, core.class.ids.set_iterator => {
            const kind = collectionIteratorKind(iterator) orelse return null;
            if (kind != .key_value) return null;
            const next_function = objectFromValue(next_method) orelse return null;
            return mapSetIteratorStep(ctx, iterator, next_function);
        },
        core.class.ids.array_iterator => {
            const next_function = objectFromValue(next_method) orelse return null;
            if (!next_function.isArrayIteratorNextFunction()) return null;
            if (arrayIteratorKind(iterator) != .key_value) return null;
            const initial_shape = ctx.array_shape orelse return null;
            const done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };
            const target_value = (iterator.iteratorTargetSlot().*) orelse return done_step;
            const target = objectFromValue(target_value) orelse return null;
            if (!target.isArray() or target.hasExoticMethods() or target.proxyTarget() != null) return null;
            const index = iterator.iteratorIndexSlot().*;
            const length: usize = @intCast(target.arrayLength());
            if (index >= length) {
                iterator.clearOptionalValueSlot(ctx.runtime, iterator.iteratorTargetSlot());
                return done_step;
            }
            if (index > core.atom.max_int_atom) return null;
            const element_index: u32 = @intCast(index);
            if (target.findProperty(core.Atom.taggedInt(element_index)) != null) return null;
            const elements = target.arrayElements();
            if (index >= elements.len) return null;
            const pair_values = [_]core.JSValue{ core.JSValue.int32(@intCast(element_index)), elements[index] };
            // Advance before the allocation: it may move the iterator, and an
            // allocation failure abandons the iterator anyway.
            iterator.iteratorIndexSlot().* = index + 1;
            const pair = try core.array.constructLiteralOwnedDenseFromShape(ctx.runtime, &pair_values, initial_shape);
            return .{ .value = pair, .done = false };
        },
        else => return null,
    }
}

/// A pristine String iterator's step when the next code unit is Latin-1 and
/// its one-unit string is already cached (`string_ops.stringIteratorStep`'s
/// first arm without the allocation). Null with nothing advanced otherwise,
/// including at the end, which the cold step finishes.
fn stringForOfStepNoAlloc(rt: *core.JSRuntime, iterator: *core.Object, next_method: core.JSValue) ?IteratorStep {
    const next_function = objectFromValue(next_method) orelse return null;
    if (!string_ops.isStringIteratorNextFunction(next_function)) return null;
    const target = iterator.iteratorTargetSlot().* orelse return null;
    if (!target.isString()) return null;
    const index = iterator.iteratorIndexSlot().*;
    if (index >= core.string.stringValueLenUnchecked(target)) return null;
    const unit = core.string.stringValueCodeUnitAtUnchecked(target, @intCast(index));
    if (unit >= 0x100) return null;
    const cached = rt.cachedSingleByteString(@intCast(unit)) orelse return null;
    iterator.iteratorIndexSlot().* = index + 1;
    return .{ .value = cached.value(), .done = false };
}

/// The resident `for_of_next` arm: one allocation-free step of a pristine
/// Array or Map/Set iterator (keys / values kinds; entries build a pair and
/// keep the cold path). Null with nothing advanced otherwise.
pub fn nativeForOfStepNoAlloc(ctx: *core.JSContext, iterator: *core.Object, next_method: core.JSValue) ?IteratorStep {
    switch (iterator.class_id) {
        core.class.ids.array_iterator => return arrayForOfStepNoAlloc(ctx.runtime, iterator, next_method),
        core.class.ids.string_iterator => return stringForOfStepNoAlloc(ctx.runtime, iterator, next_method),
        core.class.ids.map_iterator, core.class.ids.set_iterator => {
            const kind = collectionIteratorKind(iterator) orelse return null;
            if (kind == .key_value) return null;
            const next_function = objectFromValue(next_method) orelse return null;
            // Only the key_value arm of mapSetIteratorStep can fail (it
            // allocates the pair); the kinds admitted here never reach it.
            return mapSetIteratorStep(ctx, iterator, next_function) catch unreachable;
        },
        else => return null,
    }
}

/// Result-object-free for-of step for the built-in Map/Set iterators (qjs
/// JS_IteratorNext2 built-in fast path, quickjs.c): when the iterator is a
/// default map/set iterator (its `next` is the builtin collection iterator_next,
/// not user-overridden), advance its entry cursor and push the value + done flag
/// straight onto the operand stack, skipping the per-step `{value, done}` result
/// object the generic protocol allocates (collectionIteratorNext -> iteratorResult).
///
/// Scope: the `key` / `value` iterator kinds (Map.keys/values, Set, Map.values),
/// whose value is a borrowed entry slot — alive via the collection regardless of a
/// GC during reserveAdditional — plus the `key_value` (entries) kind, which builds
/// a dense `[k,v]` pair array (`buildCollectionEntryPair`) right here.
fn fastMapSetForOfNext(ctx: *core.JSContext, stack: *stack_mod.Stack, iterator_index: usize, iterator: *core.Object) !bool {
    std.debug.assert(iterator.class_id == core.class.ids.map_iterator or iterator.class_id == core.class.ids.set_iterator);
    const next_function = objectFromValue(stack.values[iterator_index + 1]) orelse return false;
    const step = (try mapSetIteratorStep(ctx, iterator, next_function)) orelse return false;
    // A fresh `[k,v]` pair is not reachable from anything yet.
    var value = step.value;
    var roots = core.runtime.rootValues(.{&value});
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    try stack.reserveAdditional(2);
    if (step.done) stack.values[iterator_index] = core.JSValue.undefinedValue();
    stack.pushOwnedAssumeCapacity(value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(step.done));
    return true;
}

/// One step of a default Map/Set iterator (its `next` is the builtin
/// collection iterator_next) without the `{value, done}` result object.
/// Null when `next_function` is something else; nothing has advanced then.
///
/// `key` / `value` kinds yield a borrowed entry slot, kept alive by the
/// collection; `key_value` (entries) builds its dense `[k,v]` pair here.
pub inline fn isCollectionIteratorNextFunction(next_function: *const core.Object) bool {
    const ref = core.function.decodeNativeBuiltinId(next_function.nativeFunctionId()) orelse return false;
    return ref.domain == .collection and ref.id == @intFromEnum(method_ids.collection.PrototypeMethod.iterator_next);
}

/// `mapSetIteratorStep` for the resident `for_of_next` arm: the key or value
/// of the next live entry when the iterator (class map_iterator or
/// set_iterator, as the caller checked) is of that kind, has taken its first
/// step and `method` is still the builtin `next`. Nothing allocates and
/// nothing but the cursor position changes. Null with nothing advanced
/// otherwise, including at the end, which the general step reports.
pub inline fn collectionForOfStepLeaf(iterator: *core.Object, method: core.JSValue) ?core.JSValue {
    // (The inline decode: this runs in a handler that must not call.)
    const next_function = core.value_semantics.objectFromValue(method) orelse return null;
    if (!isCollectionIteratorNextFunction(next_function)) return null;
    const kind = collectionIteratorKind(iterator) orelse return null;
    if (kind == .key_value) return null;
    const next = iterator.collectionIteratorParkedEntry() orelse return null;
    return if (kind == .value and !next.from_set) next.entry.value else next.entry.key;
}

fn mapSetIteratorStep(ctx: *core.JSContext, iterator: *core.Object, next_function: *const core.Object) !?IteratorStep {
    // key / value / key_value (entries -> [k,v] pair). Anything else falls through.
    const kind = collectionIteratorKind(iterator) orelse return null;
    if (!isCollectionIteratorNextFunction(next_function)) return null;

    const done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };
    const target_value = (iterator.iteratorTargetSlot().*) orelse return done_step;
    const target = objectFromValue(target_value) orelse return null;
    if (target.class_id != core.class.ids.map and target.class_id != core.class.ids.set) return null;
    const is_set = target.class_id == core.class.ids.set;

    // Same cursor park as the generic collectionIteratorNext.
    iterator.retainCollectionIteratorCursor(ctx.runtime);
    while (core.collection.nextIteratorEntry(target, iterator.iteratorIndexSlot())) |entry| {
        if (!entry.active) continue;
        // key_value builds a fresh [k,v] pair (mirrors
        // collection_ops.iteratorValue's key_value).
        const value = switch (kind) {
            .key => entry.key,
            .value => if (is_set) entry.key else entry.value,
            .key_value => try buildCollectionEntryPair(
                ctx.runtime,
                is_set,
                entry,
                if (ctx.global) |global| array_ops.arrayPrototypeFromGlobal(ctx.runtime, global) else null,
            ),
        };
        return .{ .value = value, .done = false };
    }
    iterator.detachCollectionIteratorTarget(ctx.runtime);
    return done_step;
}

/// The values a pristine Map/Set iterator (keys or values kind, intrinsic
/// `next`) still yields, appended to `dest` -- a hole-free fast Array
/// ending at `index` -- in one pass; the iterator ends exhausted, as a full
/// drain leaves it. Nothing here runs code. Null with nothing advanced when
/// the iterator or destination is not of that shape.
pub fn drainCollectionIteratorInto(
    ctx: *core.JSContext,
    global: *core.Object,
    values: *[2]core.JSValue,
    index: usize,
) !?usize {
    const rt = ctx.runtime;
    // values[0] = iterator, values[1] = destination; both rooted by the caller.
    const iterator = objectFromValue(values[0]) orelse return null;
    if (iterator.class_id != core.class.ids.map_iterator and iterator.class_id != core.class.ids.set_iterator) return null;
    const kind = collectionIteratorKind(iterator) orelse return null;
    if (kind == .key_value) return null;
    const target = objectFromValue(iterator.iteratorTargetSlot().* orelse return null) orelse return null;
    if (target.class_id != core.class.ids.map and target.class_id != core.class.ids.set) return null;
    const dest = objectFromValue(values[1]) orelse return null;
    if (!dest.isArray() or !dest.flags.fast_array or dest.hasExoticMethods() or !dest.flags.extensible or
        !dest.flags.length_writable or dest.shape_ref.prop_count != 0) return null;
    if (dest.arrayElements().len != index or @as(usize, dest.arrayLength()) != index) return null;
    const remaining = (target.collectionPayload() orelse return null).active_count;
    const needed = std.math.add(usize, index, remaining) catch return null;
    if (needed > std.math.maxInt(i32)) return null;
    // One poll per element, as the stepping loop would make.
    rt.interrupt.pollNativeItems(remaining) catch |err| {
        exception_ops.raiseBareInterrupt(ctx, global, err);
        return err;
    };
    try dest.reserveDenseArrayElements(rt, @intCast(needed));
    // The reservation was the only allocation; rebind after it.
    const live_iterator = objectFromValue(values[0]).?;
    const live_dest = objectFromValue(values[1]).?;
    const live_target = objectFromValue(live_iterator.iteratorTargetSlot().*.?).?;
    const is_set = live_target.class_id == core.class.ids.set;
    live_iterator.retainCollectionIteratorCursor(rt);
    // Pushed a block at a time: the values stay reachable through the
    // collection, and the reservation above means no push allocates.
    var block: [32]core.JSValue = undefined;
    var filled: usize = 0;
    var count = index;
    // Nothing below touches the collection, so its entry array is walked in
    // place from the iterator's position (`collection.nextIteratorEntry`'s
    // arithmetic, once) and the position is left past the end.
    const entries_base = live_target.collectionEntriesBase();
    const entries = live_target.collectionEntriesSlot().items;
    const position = live_iterator.iteratorIndexSlot();
    const first = if (position.* > entries_base) position.* - entries_base else 0;
    position.* = entries_base + @max(first, entries.len);
    for (entries[@min(first, entries.len)..]) |*entry| {
        if (!entry.active) continue;
        block[filled] = if (kind == .key or is_set) entry.key else entry.value;
        filled += 1;
        if (filled == block.len) {
            try live_dest.appendFastArrayPushValues(rt, &block);
            count += filled;
            filled = 0;
        }
    }
    if (filled != 0) {
        try live_dest.appendFastArrayPushValues(rt, block[0..filled]);
        count += filled;
    }
    live_iterator.detachCollectionIteratorTarget(rt);
    return count;
}

/// One step of a pristine built-in iterator -- Array, Map/Set, String, or a
/// sync generator, each still using its intrinsic `next` -- without the
/// `{value, done}` object the protocol would allocate and immediately take
/// apart (qjs JS_IteratorNext2 built-in fast path, quickjs.c). Null means
/// "not one of those": nothing has advanced and the caller runs the generic
/// protocol.
pub fn builtinIteratorStep(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    next_method: core.JSValue,
) !?IteratorStep {
    const iterator = objectFromValue(iterator_value) orelse return null;
    const next_function = objectFromValue(next_method) orelse return null;
    const done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };
    switch (iterator.class_id) {
        core.class.ids.array_iterator => {
            if (!next_function.isArrayIteratorNextFunction()) return null;
            const kind = arrayIteratorKind(iterator);
            const target_value = (iterator.iteratorTargetSlot().*) orelse return done_step;
            const target = objectFromValue(target_value) orelse return null;
            if (kind != .key_value and core.class.isNumericTypedArrayClass(target.class_id)) {
                try exception_ops.pollNativeLoop(ctx, global);
                return numericTypedArrayIteratorStep(ctx.runtime, iterator, target, kind);
            }
            if (kind != .key_value and (target.class_id == core.class.ids.arguments or target.class_id == core.class.ids.mapped_arguments)) {
                try exception_ops.pollNativeLoop(ctx, global);
                return argumentsIteratorStep(ctx.runtime, iterator, target, kind);
            }
            // Any other target (a Proxy, an array-like, an exotic) steps
            // through the same reads %ArrayIteratorPrototype%.next makes,
            // without its `{ value, done }` object.
            if (!target.isArray() or target.hasExoticMethods() or target.proxyTarget() != null)
                return try arrayIteratorStepGeneric(ctx, output, global, iterator_value);
            const index = iterator.iteratorIndexSlot().*;
            const length: usize = @intCast(target.arrayLength());
            if (index >= length) {
                iterator.clearOptionalValueSlot(ctx.runtime, iterator.iteratorTargetSlot());
                return done_step;
            }
            if (index > core.atom.max_int_atom) return null;
            if (kind != .key) {
                // The element must be a plain dense slot; anything else
                // (a hole, an accessor index) keeps the generic read.
                if (target.findProperty(core.Atom.taggedInt(@intCast(index))) != null or index >= target.arrayElements().len)
                    return try arrayIteratorStepGeneric(ctx, output, global, iterator_value);
            }
            try exception_ops.pollNativeLoop(ctx, global);
            const value = switch (kind) {
                .key => core.JSValue.int32(@intCast(index)),
                .value => target.arrayElements()[index],
                .key_value => blk: {
                    // `[index, value]` as a dense pair (qjs js_create_array).
                    // Both allocations come first; the element is read from
                    // the live backing afterwards.
                    const pair = try core.Object.createArrayForElements(ctx.runtime, if (ctx.global) |realm| array_ops.arrayPrototypeFromGlobal(ctx.runtime, realm) else null, 2);
                    errdefer core.Object.destroyFromHeader(ctx.runtime, pair.gcHeader());
                    const elements = try pair.elementStorageForAdoption(ctx.runtime, 2);
                    elements[0] = core.JSValue.int32(@intCast(index));
                    elements[1] = target.arrayElements()[index];
                    pair.adoptDenseArrayElementsAssumingEmpty(ctx.runtime, elements);
                    pair.flags.may_have_indexed_properties = true;
                    break :blk pair.value();
                },
            };
            iterator.iteratorIndexSlot().* = index + 1;
            return .{ .value = value, .done = false };
        },
        core.class.ids.map_iterator, core.class.ids.set_iterator => {
            try exception_ops.pollNativeLoop(ctx, global);
            return mapSetIteratorStep(ctx, iterator, next_function);
        },
        core.class.ids.string_iterator => {
            if (!string_ops.isStringIteratorNextFunction(next_function)) return null;
            try exception_ops.pollNativeLoop(ctx, global);
            return try string_ops.stringIteratorStep(ctx.runtime, iterator);
        },
        core.class.ids.regexp_string_iterator => {
            if (!string_ops.isRegExpStringIteratorNextFunction(next_function)) return null;
            try exception_ops.pollNativeLoop(ctx, global);
            const step = (try string_ops.regExpStringIteratorStep(ctx, output, global, iterator_value)) orelse return null;
            return .{ .value = step.value, .done = step.done };
        },
        core.class.ids.generator => {
            if (!next_function.isGeneratorNextFunction()) return null;
            const step = (try call_runtime.syncGeneratorStep(ctx, output, global, iterator_value)) orelse return null;
            return .{ .value = step.value, .done = step.done };
        },
        core.class.ids.iterator_helper => {
            if (!isIntrinsicMethod(next_function, .iterator_helper_next)) return null;
            try exception_ops.pollNativeLoop(ctx, global);
            return switch (try iteratorHelperResume(ctx, output, global, iterator_value, null, null)) {
                .step => |step| step,
                // Zip's fresh `{ value, done }` object reads unobservably.
                .object => |result| try iteratorStepFromNextResult(ctx, output, global, result, null, null),
            };
        },
        else => return null,
    }
}

fn isIntrinsicMethod(function: *const core.Object, comptime method: method_ids.iterator.IntrinsicMethod) bool {
    if (function.class_id != core.class.ids.c_function) return false;
    const ref = core.function.decodeNativeBuiltinId(function.nativeFunctionId()) orelse return false;
    return ref.domain == .iterator and ref.id == @intFromEnum(method);
}

/// Result-object-free for-of step for a pristine sync generator (qjs JS_IteratorNext2
/// built-in fast path, quickjs.c): when the iterator is a sync generator whose
/// `next` is the un-overridden %GeneratorPrototype%.next, resume one step via
/// `syncGeneratorStep` (returns the raw value+done) and push value + done straight onto
/// the operand stack, skipping the per-step `{value, done}` iterator-result object the
/// generic protocol (generatorNext -> createIteratorResult) allocates. All `return false`
/// bails are BEFORE the resume (the generator has not advanced), so falling through to the
/// generic path never double-advances.
fn fastGeneratorForOfNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    iterator_index: usize,
    iterator: *core.Object,
) !bool {
    std.debug.assert(iterator.class_id == core.class.ids.generator);
    const next_function = objectFromValue(stack.values[iterator_index + 1]) orelse return false;
    if (!next_function.isGeneratorNextFunction()) return false;

    const step = try call_runtime.syncGeneratorObjectStep(ctx, output, global, stack.values[iterator_index], iterator);
    const value = step.value;
    const done = step.done;

    try stack.reserveAdditional(2);
    if (done) {
        stack.values[iterator_index] = core.JSValue.undefinedValue();
    }
    stack.pushOwnedAssumeCapacity(value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(done));
    return true;
}

/// Build the `[key, value]` pair for a Map/Set entries iterator step. Mirrors
/// collection_ops.iteratorValue's key_value arm and qjs js_create_array
/// (quickjs.c → JS_NewArray), whose proto is the realm Array.prototype.
fn buildCollectionEntryPair(rt: *core.JSRuntime, is_set: bool, entry: core.object.CollectionEntry, prototype: ?*core.Object) !core.JSValue {
    // qjs js_create_array: a pre-sized dense fast array filled by
    // direct slot writes, NOT two per-element defineOwnProperty (each an
    // atomFromUInt32 + Descriptor build + the indexed-property machinery). Every
    // allocation (createArray, the elements slice) happens BEFORE the dups, so no
    // GC sits between a dup and the adopt; the borrowed key/value meanwhile stay
    // alive via the collection (same liveness the key/value kinds rely on).
    const pair = try core.Object.createArrayForElements(rt, prototype, 2);
    errdefer core.Object.destroyFromHeader(rt, pair.gcHeader());
    // The pair's own inline slots (an `.array_storage` cell for a prototype
    // with no initial array shape).
    const elements = try pair.elementStorageForAdoption(rt, 2);
    elements[0] = entry.key;
    elements[1] = if (is_set) entry.key else entry.value;
    pair.adoptDenseArrayElementsAssumingEmpty(rt, elements);
    // Match the flag the old defineOwnProperty path set via markIndexedProperties.
    pair.flags.may_have_indexed_properties = true;
    return pair.value();
}

fn finishMapSetForOfDone(ctx: *core.JSContext, stack: *stack_mod.Stack, iterator_index: usize, clear_target: bool) !bool {
    if (clear_target) {
        if (objectFromValue(stack.values[iterator_index])) |iterator| {
            iterator.detachCollectionIteratorTarget(ctx.runtime);
        }
    }
    try stack.reserveAdditional(2);
    stack.values[iterator_index] = core.JSValue.undefinedValue();
    stack.pushOwnedAssumeCapacity(core.JSValue.undefinedValue());
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(true));
    return true;
}

pub noinline fn forOfNextVm(vm: *Vm) HostError!void {
    forOfNext(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

/// Array-pattern elision (IteratorDestructuringAssignmentEvaluation /
/// IteratorBindingInitialization): IteratorStep on the record at the stack
/// top. Unlike `for_of_next` it never reads the result's `value`; a done
/// result marks the record exhausted, and a throwing `next` abandons it.
pub noinline fn forOfStepVm(vm: *Vm) HostError!void {
    forOfStep(vm.ctx, vm.output, vm.global, vm.stack, vm.function, vm.frame) catch |err| return catchVmError(vm, err);
}

fn forOfStep(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    frame: *frame_mod.Frame,
) !void {
    const iterator_index = try forOfIteratorIndex(stack, 0);
    errdefer abandonForOfIteratorAtIndex(stack, iterator_index);
    try materializeVirtualArrayRecord(ctx, global, stack, iterator_index);
    const iterator_value = stack.values[iterator_index];
    if (iterator_value.is(.undefined_value)) return;
    const next_method = stack.values[iterator_index + 1];
    // A built-in iterator steps without a result object, and reading its
    // value is as unobservable as not reading it. Not a generator: one
    // delegating through `yield*` hands back the delegate's result, whose
    // `value` this step must not read.
    const steps_builtin = if (objectFromValue(iterator_value)) |iterator| iterator.class_id != core.class.ids.generator else false;
    if (steps_builtin) if (try builtinIteratorStep(ctx, output, global, iterator_value, next_method)) |step| {
        if (step.done) stack.values[iterator_index] = core.JSValue.undefinedValue();
        return;
    };
    var next_result = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, next_method, &.{}, function, frame);
    var roots = core.runtime.rootValues(.{&next_result});
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    _ = objectFromValue(next_result) orelse return error.InvalidIteratorResult;
    const done = try object_ops.getValueProperty(ctx, output, global, next_result, core.atom.ids.done, function, frame);
    if (value_ops.valueTruthy(done)) stack.values[iterator_index] = core.JSValue.undefinedValue();
}

/// Mirrors qjs js_for_in_next: step the snapshot of the
/// CURRENT chain object; on exhaustion walk the prototype chain LAZILY (one
/// prototype per step, own keys re-snapshotted on entry, visited-key dedup on
/// the iterator object) and re-check every candidate key with an OWN-property
/// existence probe on the current chain object (JS_GetOwnPropertyInternal
/// desc==NULL, quickjs.c "check if the property was deleted" -- the
/// gopd trap for proxies, NEVER a proto-walking [[HasProperty]]).
noinline fn forInNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
) !void {
    const rt = ctx.runtime;
    const iterator_value = stack.peek() orelse return error.StackUnderflow;
    // fail safe.
    const iterator = core.value_semantics.objectFromValue(iterator_value) orelse return pushForInDone(stack);
    if (iterator.class_id != core.class.ids.for_in_iterator) return pushForInDone(stack);

    const yielded_key: core.Atom = loop: while (true) {
        const index = iterator.iteratorIndexSlot().*;
        if (index >= iterator.iteratorLength()) {
            // not an object / no more prototype.
            const obj_value = iterator.iteratorTargetSlot().* orelse return pushForInDone(stack);
            const obj = try property_ops.expectObject(obj_value);
            // "no more property in the current object: look in the prototype"
            if (forInInProtoChainSlot(iterator).* == 0) {
                if (try forInPrepareProtoChainEnum(ctx, output, global, iterator, obj)) {
                    return pushForInDone(stack);
                }
                forInInProtoChainSlot(iterator).* = 1;
            }
            // A Proxy can make the chain endless; poll the interrupt handler
            // (contract C8) per prototype step.
            try exception_ops.pollNativeLoop(ctx, global);
            // it->obj = JS_GetPrototypeFree(ctx, it->obj).
            const proto_value = try object_ops.objectGetPrototypeOfValue(ctx, output, global, obj, null, null);
            // A Proxy can report itself as its own prototype (`a`'s prototype
            // a Proxy of `a`); every key it could add is already visited.
            if (proto_value.is(.null_value) or object_ops.sameObjectIdentity(proto_value, obj_value)) {
                iterator.clearOptionalValueSlot(rt, iterator.iteratorTargetSlot());
                return pushForInDone(stack); // no more prototype
            }
            const proto = try property_ops.expectObject(proto_value);
            try iterator.setOptionalValueSlot(rt, iterator.iteratorTargetSlot(), proto_value);
            // snapshot the prototype's own string keys.
            const keys = try forInSnapshotOwnStringKeys(ctx, output, global, proto, iterator);
            iterator.setIteratorAtomKeys(rt, keys);
            iterator.setIteratorLength(std.math.cast(u32, keys.len) orelse return error.OutOfMemory);
            iterator.iteratorIndexSlot().* = 0;
            continue;
        }

        const obj_value = iterator.iteratorTargetSlot().* orelse return pushForInDone(stack);
        const obj = try property_ops.expectObject(obj_value);
        if (forInIsArraySlot(iterator).* != 0) {
            // prop = __JS_AtomFromUInt32(it->idx).
            const key = core.Atom.taggedInt(@intCast(index));
            iterator.iteratorIndexSlot().* = index + 1;
            // check if the property was deleted. A dense Array element is
            // present without a lookup.
            if (obj.isArray() and obj.isFastArrayIndexInBounds(@intCast(index))) break :loop key;
            if (try object_ops.proxyAwareExistsOwnProperty(ctx, output, global, obj, key, null, null)) break :loop key;
            continue;
        }

        const key = iterator.iteratorAtomKeys()[index];
        iterator.iteratorIndexSlot().* = index + 1;
        const in_proto_chain = forInInProtoChainSlot(iterator).* != 0;
        // "slow case: we are in the prototype chain" -- visited-key dedup
        // via an own-prop probe on the enum object itself.
        if (in_proto_chain and try iterator.existsOwnProperty(rt, key)) continue; // already visited
        // qjs's `if (!is_enumerable) continue` is folded
        // into the snapshot: atom_keys holds only the enumerable tab entries.
        // A key deleted before it is reached is not processed (§14.7.5.9), so
        // it hides no prototype key of the same name: only a key that still
        // exists here is visited (the root's are defined when the walk
        // reaches the prototypes, so a deleted one is cleared from the list).
        if (!try object_ops.proxyAwareExistsOwnProperty(ctx, output, global, obj, key, null, null)) {
            if (!in_proto_chain) iterator.iteratorAtomKeysMut()[index] = core.atom.null_atom;
            continue;
        }
        if (in_proto_chain) try forInDefineVisited(rt, iterator, key);
        break :loop key;
    };

    // return the property.
    const key_value = try rt.atoms.toStringValue(rt, yielded_key);
    try stack.reserveAdditional(2);
    stack.pushOwnedAssumeCapacity(key_value);
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(false));
}

/// The resident `for_in_next` step: the next own snapshot key of an
/// ordinary object that still has it, as its string. Null with nothing
/// advanced for every other state (array mode, the prototype phase, a
/// deleted key, an exotic object, a string that would need minting).
/// The next key of a for-in over an Array's own dense elements, without
/// advancing: the index when the iterator is on its array phase and that
/// element is present in the dense run (the deletion check), null for
/// anything `forInNext` must decide. The caller materializes the key string
/// and then calls `forInAdvance`.
pub fn forInDenseArrayIndex(iterator: *core.Object) ?u32 {
    if (iterator.class_id != core.class.ids.for_in_iterator) return null;
    if (forInIsArraySlot(iterator).* == 0 or forInInProtoChainSlot(iterator).* != 0) return null;
    const index = iterator.iteratorIndexSlot().*;
    if (index >= iterator.iteratorLength()) return null;
    const obj = core.value_semantics.objectFromValue(iterator.iteratorTargetSlot().* orelse return null) orelse return null;
    if (!obj.isArray() or !obj.isFastArrayIndexInBounds(@intCast(index))) return null;
    return @intCast(index);
}

pub fn forInAdvance(iterator: *core.Object) void {
    iterator.iteratorIndexSlot().* += 1;
}

pub fn forInStepOwnFast(rt: *core.JSRuntime, iterator: *core.Object) ?core.JSValue {
    if (iterator.class_id != core.class.ids.for_in_iterator) return null;
    if (forInIsArraySlot(iterator).* != 0 or forInInProtoChainSlot(iterator).* != 0) return null;
    const index = iterator.iteratorIndexSlot().*;
    if (index >= iterator.iteratorLength()) return null;
    const obj = core.value_semantics.objectFromValue(iterator.iteratorTargetSlot().* orelse return null) orelse return null;
    if (obj.class_id != core.class.ids.object or obj.hasExoticMethods()) return null;
    const key = iterator.iteratorAtomKeys()[index];
    if (key == core.atom.null_atom) return null;
    const slot = obj.findOwnPropertySlotTrusted(key) orelse return null;
    if (slot.flags.deleted) return null;
    const key_string = rt.atoms.cachedString(key) orelse return null;
    iterator.iteratorIndexSlot().* = index + 1;
    return key_string.value();
}

fn pushForInDone(stack: *stack_mod.Stack) !void {
    try stack.reserveAdditional(2);
    stack.pushOwnedAssumeCapacity(core.JSValue.undefinedValue());
    stack.pushOwnedAssumeCapacity(core.JSValue.boolean(true));
}

/// Mirrors qjs js_for_in_prepare_prototype_chain_enum.
/// Returns true when the enumeration is finished (no enumerable string key
/// anywhere in the prototype chain); false to enter the slow prototype-chain
/// phase after seeding the visited-key set with the root snapshot.
fn forInPrepareProtoChainEnum(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator: *core.Object,
    root: *core.Object,
) !bool {
    const rt = ctx.runtime;

    // "check if there are enumerable properties in the prototype chain (fast
    // path)": walk the chain with the ENUM_ONLY probe.
    var obj1_val = try object_ops.objectGetPrototypeOfValue(ctx, output, global, root, null, null);
    var value_root_frame = core.runtime.rootValues(.{&obj1_val});
    value_root_frame.activate(rt);
    defer value_root_frame.deactivate(rt);

    var has_enumerable = false;
    while (!obj1_val.is(.null_value)) {
        const obj1 = try property_ops.expectObject(obj1_val);
        if (try forInHasEnumerableStringKey(ctx, output, global, obj1)) {
            has_enumerable = true;
            break; // goto slow_path
        }
        const next_val = try object_ops.objectGetPrototypeOfValue(ctx, output, global, obj1, null, null);
        obj1_val = next_val;
    }
    if (!has_enumerable) return true;

    // slow_path: "add the visited properties, even if they are not
    // enumerable".
    if (forInIsArraySlot(iterator).* != 0) {
        // convert the fast-array count snapshot into a real key tab.
        // qjs stores the converted tab in
        // it->tab_atom, but the caller immediately steps it->obj to the
        // prototype and replaces the tab; it is only
        // ever read by the visited defines, so it stays local here.
        const keys = try forInSnapshotOwnStringKeys(ctx, output, global, root, iterator);
        defer core.atom.freeAtomList(rt, keys);
        forInIsArraySlot(iterator).* = 0;
        for (keys) |key| try forInDefineVisited(rt, iterator, key);
    } else {
        // the snapshot's non-enumerable entries were folded into the visited
        // set when the tab was built; define the enumerable remainder.
        for (iterator.iteratorAtomKeys()) |key| {
            if (key != core.atom.null_atom) try forInDefineVisited(rt, iterator, key);
        }
    }
    return false;
}

/// VM wrapper routing forInNext errors to the active catch handler, exactly
/// like forInStartVm/forOfNextVm: a gopd trap / prototype-walk throw raised
/// mid-iteration is an ordinary catchable JS exception in qjs (js_for_in_next
/// returning -1 unwinds OP_for_in_next into the exception path).
pub noinline fn forInNextVm(vm: *Vm) HostError!void {
    forInNext(vm.ctx, vm.output, vm.global, vm.stack) catch |err| return catchVmError(vm, err);
}

/// OP_iterator_close: pop the iterator record and close its iterator.
fn iteratorCloseOpcode(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
) !void {
    // OP_iterator_close has one compiler contract and always consumes the
    // three-slot iterator record.  A live record carries an exact sync/async
    // catch marker; QuickJS-style generator-return cleanup deliberately uses
    // `undefined` as its dummy sync marker after nip_catch/rot3r.  Do not infer
    // a record from the iterator/next value shapes: proxies and host callables
    // make those shapes neither unique nor stable.
    const marker = try stack.pop();
    if (!isIteratorCatchMarker(marker) and !marker.is(.undefined_value)) return error.InvalidBytecode;
    // `for await` records never get here: their exits compile the awaited
    // AsyncIteratorClose (`emitter.emitAsyncIteratorClose`).
    if (isAsyncIteratorCatchMarker(marker)) return error.InvalidBytecode;
    if (stack.len() < 2) return error.StackUnderflow;
    // The record is still on the stack, so a materialized iterator is rooted.
    const record_index = stack.len() - 2;
    if (isVirtualArrayRecord(stack.values[record_index..][0..2]) and !virtualArrayRecordClosesSilently(ctx)) {
        try materializeVirtualArrayRecord(ctx, global, stack, record_index);
    }
    const virtual = isVirtualArrayRecord(stack.values[record_index..][0..2]);
    _ = try stack.pop();
    const it = try stack.pop();
    if (it.is(.undefined_value) or virtual) return;
    try iteratorClose(ctx, output, global, it, null, null);
}

pub noinline fn iteratorCloseVm(vm: *Vm) HostError!void {
    iteratorCloseOpcode(vm.ctx, vm.output, vm.global, vm.stack) catch |err| return catchVmError(vm, err);
}

pub fn arrayIteratorPrototypeFromContext(
    ctx: *core.JSContext,
    global: *core.Object,
) !*core.Object {
    if (ctx.classPrototypeObject(core.class.ids.array_iterator)) |cached| return cached;
    const object = try iteratorPrototype(ctx.runtime, global, "Array Iterator");
    errdefer core.Object.destroyFromHeader(ctx.runtime, object.gcHeader());
    try builtin_glue.defineNativeDataMethodWithNativeId(
        ctx.runtime,
        global,
        object,
        core.atom.ids.next,
        0,
        core.function.nativeBuiltinId(.iterator, @intFromEnum(method_ids.iterator.IntrinsicMethod.array_iterator_next)),
    );
    const next_atom = core.atom.ids.next;
    const next_value = try object.getProperty(next_atom);
    const next_function = try property_ops.expectObject(next_value);
    if (!try next_function.addArrayIteratorNextFunction(ctx.runtime)) return error.TypeError;
    try builtin_glue.storeRealmValue(ctx.runtime, global, .array_iterator_prototype_next, next_value);

    // %ArrayIteratorPrototype% inherits @@iterator from %IteratorPrototype%.
    // Installing an own copy here breaks the ES6 prototype-chain test
    // (`proto2.hasOwnProperty(@@iterator) && !proto1.hasOwnProperty(@@iterator)`).

    try ctx.setClassPrototype(core.class.ids.array_iterator, object);
    return object;
}

noinline fn arrayIteratorNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
) !core.JSValue {
    const iterator = try property_ops.expectObject(receiver);
    if (iterator.class_id != core.class.ids.array_iterator) return error.IncompatibleReceiver;
    const target_value = (iterator.iteratorTargetSlot().*) orelse return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
    const target = try property_ops.expectObject(target_value);
    const length = if (core.typed_array.isTypedArrayObject(target)) blk: {
        if (try core.typed_array.typedArrayDetached(target)) return error.TypedArrayOutOfBounds;
        if (try core.typed_array.typedArrayOutOfBounds(target)) return error.TypedArrayOutOfBounds;
        break :blk try core.typed_array.typedArrayLength(ctx.runtime, target);
    } else if (target.isArray()) target.arrayLength() else blk: {
        const length_value = try object_ops.getValueProperty(ctx, output, global, target_value, core.atom.ids.length, null, null);
        break :blk @min(try value_ops.toLengthIndex(ctx, output, global, length_value), std.math.maxInt(u32));
    };
    if ((iterator.iteratorIndexSlot().*) >= length) {
        const done_result = try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
        iterator.clearOptionalValueSlot(ctx.runtime, iterator.iteratorTargetSlot());
        return done_result;
    }
    const index: u32 = @intCast((iterator.iteratorIndexSlot().*));
    iterator.iteratorIndexSlot().* += 1;
    const value = try arrayIteratorValue(ctx, output, global, target, index, arrayIteratorKind(iterator), object_ops.getValueProperty);
    return try createIteratorResult(ctx.runtime, global, value, false);
}

/// %ArrayIteratorPrototype%.next's steps as a bare step (no result object)
/// for any target: the length and element reads may run code, so the
/// iterator and its target are re-read from roots after each.
fn arrayIteratorStepGeneric(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
) HostError!IteratorStep {
    const done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };
    var values = [_]core.JSValue{ iterator_value, core.JSValue.undefinedValue() };
    const live: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &live }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    try exception_ops.pollNativeLoop(ctx, global);
    values[1] = objectFromValue(values[0]).?.iteratorTargetSlot().* orelse return done_step;
    const target = try property_ops.expectObject(values[1]);
    const length = if (core.typed_array.isTypedArrayObject(target)) blk: {
        if (try core.typed_array.typedArrayDetached(target)) return error.TypedArrayOutOfBounds;
        if (try core.typed_array.typedArrayOutOfBounds(target)) return error.TypedArrayOutOfBounds;
        break :blk try core.typed_array.typedArrayLength(ctx.runtime, target);
    } else if (target.isArray()) target.arrayLength() else blk: {
        const length_value = try object_ops.getValueProperty(ctx, output, global, values[1], core.atom.ids.length, null, null);
        break :blk @min(try value_ops.toLengthIndex(ctx, output, global, length_value), std.math.maxInt(u32));
    };
    const iterator = objectFromValue(values[0]).?;
    if (iterator.iteratorIndexSlot().* >= length) {
        iterator.clearOptionalValueSlot(ctx.runtime, iterator.iteratorTargetSlot());
        return done_step;
    }
    const index: u32 = @intCast(iterator.iteratorIndexSlot().*);
    iterator.iteratorIndexSlot().* += 1;
    const value = try arrayIteratorValue(ctx, output, global, objectFromValue(values[1]).?, index, arrayIteratorKind(iterator), object_ops.getValueProperty);
    return .{ .value = value, .done = false };
}

fn arrayIteratorValue(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    target: *core.Object,
    index: u32,
    kind: ArrayIteratorKind,
    comptime getValueProperty: anytype,
) !core.JSValue {
    return switch (kind) {
        .key => core.JSValue.int32(@intCast(index)),
        .value => if (core.typed_array.isTypedArrayObject(target))
            try core.typed_array.typedArrayGetIndex(ctx.runtime, target, index)
        else
            try getValueProperty(ctx, output, global, target.value(), core.Atom.taggedInt(index), null, null),
        .key_value => blk: {
            var pair_value = core.JSValue.undefinedValue();
            var value = core.JSValue.undefinedValue();
            var root_frame = core.runtime.rootValues(.{ &pair_value, &value });
            root_frame.activate(ctx.runtime);
            defer root_frame.deactivate(ctx.runtime);

            const pair = try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global));
            errdefer core.Object.destroyFromHeader(ctx.runtime, pair.gcHeader());
            pair_value = pair.value();
            value = if (core.typed_array.isTypedArrayObject(target))
                try core.typed_array.typedArrayGetIndex(ctx.runtime, target, index)
            else
                try getValueProperty(ctx, output, global, target.value(), core.Atom.taggedInt(index), null, null);
            try pair.defineOwnProperty(ctx.runtime, core.Atom.taggedInt(0), core.Descriptor.data(core.JSValue.int32(@intCast(index)), .all));
            try pair.defineOwnProperty(ctx.runtime, core.Atom.taggedInt(1), core.Descriptor.data(value, .all));
            break :blk pair_value;
        },
    };
}

fn testArrayIteratorGetValueProperty(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    atom_id: core.Atom,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = ctx;
    _ = output;
    _ = global;
    _ = caller_function;
    _ = caller_frame;
    const object = try property_ops.expectObject(value);
    return try object.getProperty(atom_id);
}

test "arrayIteratorValue roots entry value while creating pair array" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.object, null);
    const target = try core.Object.createArray(rt, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-array-iterator-entry-symbol");
    const symbol_value = try rt.symbolValue(symbol_atom);
    try target.defineOwnProperty(rt, core.Atom.taggedInt(0), core.Descriptor.data(symbol_value, .all));
    target.setArrayLength(1);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const pair_value = try arrayIteratorValue(ctx, null, global, target, 0, .key_value, testArrayIteratorGetValueProperty);
    const pair = try property_ops.expectObject(pair_value);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    {
        const stored = try pair.getProperty(core.Atom.taggedInt(1));
        try std.testing.expectEqual(@as(?core.Atom, symbol_atom), stored.asSymbolAtom());
    }

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

/// The realm's %IteratorPrototype%.
///
/// Cache first, exactly as `object_ops.objectPrototypeFromGlobal` does for
/// %Object.prototype%: this is an intrinsic fixed at realm construction, not
/// the current value of the writable `Iterator` global. Resolving it by
/// walking `globalThis.Iterator.prototype` meant that
/// `globalThis.Iterator = polyfill` — what every Iterator-Helpers shim does,
/// before application code runs — detached every lazily-built builtin
/// iterator prototype from it.
///
/// The global walk survives as the fallback for the bare-runtime tiers, which
/// have no realm cache to seed.
pub fn iteratorPrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) ?*core.Object {
    // The realm registers `Iterator` as a standard constructor, so its
    // prototype is already in the realm's class-prototype table. Reading it
    // there costs no new state — an extra `cached_values` slot would have
    // grown JSContext and shifted every field after it.
    if (rt.contexts.forGlobal(global, .include_constructing)) |realm| {
        if (realm.classPrototypeObject(core.class.ids.iterator)) |proto| return proto;
    }
    const iterator_key = core.atom.ids.Iterator;
    const iterator = global.getOwnDataObjectBorrowed(iterator_key) orelse return null;
    return iterator.getOwnDataObjectBorrowed(core.atom.ids.prototype);
}

pub fn defineToStringTag(rt: *core.JSRuntime, object: *core.Object, tag_name: []const u8) !void {
    const tag_atom = core.atom.ids.@"Symbol.toStringTag";
    var values = [_]core.JSValue{ object.value(), core.JSValue.undefinedValue() };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    values[1] = try value_ops.createStringValue(rt, tag_name);
    try core.value_semantics.objectFromValue(values[0]).?.defineOwnProperty(rt, tag_atom, core.Descriptor.data(values[1], .{ .configurable = true }));
}

pub fn iteratorPrototype(rt: *core.JSRuntime, global: *core.Object, tag_name: []const u8) !*core.Object {
    var values = [_]core.JSValue{ global.value(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    if (iteratorPrototypeFromGlobal(rt, global)) |base| {
        values[1] = base.value();
    } else {
        values[1] = (try core.Object.create(rt, core.class.ids.object, null)).value();
        try defineToStringTag(rt, core.value_semantics.objectFromValue(values[1]).?, "Iterator");
    }
    values[2] = (try core.Object.create(rt, core.class.ids.object, core.value_semantics.objectFromValue(values[1]).?)).value();
    try defineToStringTag(rt, core.value_semantics.objectFromValue(values[2]).?, tag_name);
    return core.value_semantics.objectFromValue(values[2]).?;
}

noinline fn iteratorPrototypeAccessor(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    id: u32,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const value = if (args.len >= 1) args[0] else core.JSValue.undefinedValue();
    switch (id) {
        @intFromEnum(method_ids.iterator.AccessorMethod.constructor_getter) => {
            return global.cachedRealmValue(ctx.runtime, .iterator_constructor) orelse error.InvalidBuiltinRegistry;
        },
        @intFromEnum(method_ids.iterator.AccessorMethod.constructor_setter) => {
            try iteratorPrototypeAccessorSet(ctx, output, global, receiver, core.atom.ids.constructor, value, caller_function, caller_frame);
        },
        @intFromEnum(method_ids.iterator.AccessorMethod.to_string_tag_getter) => return try value_ops.createStringValue(ctx.runtime, "Iterator"),
        @intFromEnum(method_ids.iterator.AccessorMethod.to_string_tag_setter) => {
            try iteratorPrototypeAccessorSet(ctx, output, global, receiver, core.atom.ids.@"Symbol.toStringTag", value, caller_function, caller_frame);
        },
        else => return error.TypeError,
    }
    return core.JSValue.undefinedValue();
}

/// SetterThatIgnoresPrototypeProperties (27.1.2.1.1) with home
/// %Iterator.prototype%: the setter of both `constructor` and
/// `@@toStringTag` on Iterator.prototype. The receiver's own-property probe,
/// Set and CreateDataPropertyOrThrow are the full internal methods, so a
/// Proxy receiver sees its traps and an own accessor runs its setter.
fn iteratorPrototypeAccessorSet(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    atom_id: core.Atom,
    value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    const object = core.value_semantics.objectFromValue(receiver) orelse {
        _ = try exception_ops.throwTypeErrorMessage(ctx, global, "not an object");
        unreachable;
    };
    // Emulates a strict-mode assignment to a non-writable property of home.
    if (iteratorPrototypeFromGlobal(ctx.runtime, global)) |home| {
        if (object == home) {
            _ = try exception_ops.throwTypeErrorMessage(ctx, global, "Cannot assign to read only property");
            unreachable;
        }
    }
    if (try object_ops.proxyAwareOwnPropertyDescriptor(ctx, output, global, object, atom_id, caller_function, caller_frame) == null) {
        try object_ops.createDataPropertyOrThrow(ctx, output, global, object, atom_id, value, caller_function, caller_frame);
    } else {
        try object_ops.setValuePropertyStrict(ctx, output, global, receiver, atom_id, value, caller_function, caller_frame);
    }
}

pub fn iteratorFromCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (args.len < 1) return error.NotIterable;
    const source = args[0];
    if (!source.isString() and (core.value_semantics.objectFromValue(source)) == null) return error.NotIterable;

    const result = try iteratorFromSourceForIteratorFrom(ctx, output, global, source, caller_function, caller_frame);
    if (!result.wrap) {
        return result.iterator;
    }
    return try call_runtime.wrapIteratorFromIterator(ctx, global, result.iterator, result.next_method);
}

const IteratorFromResult = struct {
    iterator: core.JSValue,
    next_method: core.JSValue,
    wrap: bool,
};

inline fn installIteratorHelperMethod(
    rt: *core.JSRuntime,
    global: *core.Object,
    helper: *core.Object,
    key: core.Atom,
    method: method_ids.iterator.IntrinsicMethod,
) !void {
    return builtin_glue.defineNativeDataMethodWithNativeId(rt, global, helper, key, 0, core.function.nativeBuiltinId(.iterator, @intFromEnum(method)));
}

fn iteratorMethodsPrototype(
    rt: *core.JSRuntime,
    global: *core.Object,
    slot: core.object.RealmValueSlot,
    tag_name: []const u8,
) !*core.Object {
    if (global.cachedRealmValue(rt, slot)) |stored| return property_ops.expectObject(stored);

    var values = [_]core.JSValue{core.JSValue.undefinedValue()};
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    values[0] = (try iteratorPrototype(rt, global, tag_name)).value();
    try installIteratorHelperMethod(rt, global, objectFromValue(values[0]).?, core.atom.ids.next, .iterator_helper_next);
    try installIteratorHelperMethod(rt, global, objectFromValue(values[0]).?, core.atom.ids.return_, .iterator_helper_return);
    try global.setCachedRealmValue(rt, slot, values[0]);
    return objectFromValue(values[0]).?;
}

pub fn iteratorHelperPrototype(
    rt: *core.JSRuntime,
    global: *core.Object,
) !*core.Object {
    return iteratorMethodsPrototype(rt, global, .iterator_helper_prototype, "Iterator Helper");
}

pub fn iteratorConcatCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    comptime arrayPrototypeFromGlobal: anytype,
    comptime getIteratorMethod: anytype,
    comptime isCallableValue: anytype,
) !core.JSValue {
    // The argument window is an immutable ABI borrow; intermediate objects
    // and returned methods must remain independently movable across getters.
    var values = [_]core.JSValue{core.JSValue.undefinedValue()} ** 5;
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals }, .{ .borrowed = args } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    values[0] = (try core.Object.createArray(ctx.runtime, arrayPrototypeFromGlobal(ctx.runtime, global))).value();

    for (args, 0..) |item, index| {
        values[1] = item;
        if (!values[1].is(.object)) return error.NotIterable;
        values[2] = try getIteratorMethod(ctx, output, global, values[1]);
        if (!isCallableValue(values[2])) return error.NotIterable;
        try objectFromValue(values[0]).?.setProperty(ctx.runtime, core.Atom.taggedInt(@intCast(index * 2)), values[1]);
        try objectFromValue(values[0]).?.setProperty(ctx.runtime, core.Atom.taggedInt(@intCast(index * 2 + 1)), values[2]);
    }

    // Iterator.concat results are iterator helpers (§27.1.2.1 step 5).
    values[3] = (try iteratorHelperPrototype(ctx.runtime, global)).value();
    values[4] = (try core.Object.create(ctx.runtime, core.class.ids.iterator_helper, objectFromValue(values[3]).?)).value();
    const helper = objectFromValue(values[4]).?;
    try helper.setOptionalValueSlot(ctx.runtime, helper.iteratorTargetSlot(), values[0]);
    setHelperKind(helper, .concat);
    helper.iteratorIndexSlot().* = 0;
    return helper.value();
}

var test_iterator_concat_method: core.JSValue = core.JSValue.undefinedValue();

fn testIteratorConcatArrayPrototypeFromGlobal(rt: *core.JSRuntime, global: *core.Object) ?*core.Object {
    _ = rt;
    _ = global;
    return null;
}

fn testIteratorConcatGetIteratorMethod(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
) !core.JSValue {
    _ = output;
    _ = global;
    _ = value;
    ctx.runtime.setGCThreshold(0);
    return test_iterator_concat_method;
}

test "iteratorConcatCall roots direct function bytecode iterator method while creating helper" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.object, null);
    global.promoteToGlobalObjectClass(rt);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const iterator = try core.Object.create(rt, core.class.ids.object, null);

    const concat_prototype = try core.Object.create(rt, core.class.ids.object, null);
    try global.setCachedRealmValue(rt, .iterator_helper_prototype, concat_prototype.value());

    const symbol_atom = try rt.atoms.newValueSymbol("gc-iterator-concat-method-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{
        .flags = .{ .func_kind = .generator },
        .cpool_count = 1,
    }, &.{try rt.symbolValue(symbol_atom)});

    const iterator_method = core.JSValue.functionBytecode(&fb.header);
    test_iterator_concat_method = iterator_method;
    defer test_iterator_concat_method = core.JSValue.undefinedValue();

    const old_threshold = rt.gcThreshold();
    defer rt.setGCThreshold(old_threshold);

    const helper_value = try iteratorConcatCall(
        ctx,
        null,
        global,
        &.{iterator.value()},
        testIteratorConcatArrayPrototypeFromGlobal,
        testIteratorConcatGetIteratorMethod,
        testAsyncFromSyncIsCallable,
    );
    const helper = objectFromValue(helper_value) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const records_value = helper.iteratorTarget() orelse return error.TypeError;
    const records = objectFromValue(records_value) orelse return error.TypeError;
    {
        const stored_method = try records.getProperty(core.Atom.taggedInt(1));
        try std.testing.expect(stored_method.same(iterator_method));
    }

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

/// Iterator Record (ES §7.4.1). `next` is read once, when the record is
/// made, and every step calls that value; holders keep both fields rooted.
pub const IteratorRecord = struct {
    iterator: core.JSValue,
    next: core.JSValue,
};

pub const IteratorCloseCompletion = struct {
    err: ?HostError = null,
    exception: core.JSValue = core.JSValue.uninitialized(),
    /// The saved exception was the engine's out-of-memory error; `restore`
    /// re-tags it so the embedder still sees `OutOfMemory`.
    out_of_memory: bool = false,
    exception_slot: []core.JSValue = &.{},
    root_slices: [1]core.runtime.ValueRootSlice = undefined,
    root_frame: core.runtime.ValueRootFrame = .{},
    roots_active: bool = false,

    /// Activate at the final address immediately after construction. The
    /// saved exception must survive even while Runtime.exception.value is
    /// cleared or replaced by another iterator's close callback.
    pub fn activateRoots(self: *IteratorCloseCompletion, rt: *core.JSRuntime) void {
        std.debug.assert(!self.roots_active);
        self.exception_slot = @as([*]core.JSValue, @ptrCast(&self.exception))[0..1];
        self.root_slices[0] = .{ .mutable = &self.exception_slot };
        self.root_frame = .{ .slices = &self.root_slices };
        self.root_frame.activate(rt);
        self.roots_active = true;
    }

    pub fn initNormal() IteratorCloseCompletion {
        return .{};
    }

    pub fn initThrow(ctx: *core.JSContext, err: anytype) IteratorCloseCompletion {
        var completion = IteratorCloseCompletion.initNormal();
        completion.capture(ctx, err);
        return completion;
    }

    pub fn capture(self: *IteratorCloseCompletion, ctx: *core.JSContext, err: anytype) void {
        self.exception = core.JSValue.uninitialized();
        self.err = @errorCast(err);
        self.out_of_memory = ctx.exceptionIsOutOfMemory();
        if (ctx.hasException()) self.exception = ctx.takeException();
    }

    pub fn restore(self: *const IteratorCloseCompletion, ctx: *core.JSContext) void {
        // An interruption raised while closing outranks the saved completion.
        if (ctx.exceptionIsUncatchable()) return;
        if (ctx.hasException()) ctx.clearException();
        if (!self.exception.is(.uninitialized)) {
            _ = ctx.throwValue(self.exception);
            if (self.out_of_memory) ctx.markExceptionOutOfMemory();
        }
    }

    pub fn deinit(self: *IteratorCloseCompletion, rt: *core.JSRuntime) void {
        if (self.roots_active) {
            self.root_frame.deactivate(rt);
            self.roots_active = false;
        }
        if (!self.exception.is(.uninitialized)) {
            self.exception = core.JSValue.uninitialized();
        }
        self.err = null;
    }
};

const objectFromValue = core.value_semantics.objectFromValue;

pub fn iteratorZipCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    keyed: bool,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const rt = ctx.runtime;
    if (args.len < 1) return error.NotAnObject;
    // Inputs, options, accumulated iterators/nexts/pads/keys, padding source,
    // and the outer iterator record each have an actual mutable slot.
    var values = [_]core.JSValue{ args[0], if (args.len >= 2) args[1] else core.JSValue.undefinedValue() } ++ ([_]core.JSValue{core.JSValue.undefinedValue()} ** 7);
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    _ = objectFromValue(values[0]) orelse return error.NotAnObject;
    const mode = try iteratorZipModeFromOptions(ctx, output, global, values[1], caller_function, caller_frame);
    if (mode == .longest and !values[1].is(.undefined_value)) {
        values[6] = try object_ops.getValueProperty(ctx, output, global, values[1], core.atom.ids.padding, caller_function, caller_frame);
        if (!values[6].is(.undefined_value) and objectFromValue(values[6]) == null) return error.NotAnObject;
    }
    values[2] = (try core.Object.create(rt, core.class.ids.object, null)).value();
    values[3] = (try core.Object.create(rt, core.class.ids.object, null)).value();
    values[4] = (try core.Object.create(rt, core.class.ids.object, null)).value();
    if (keyed) values[5] = (try core.Object.create(rt, core.class.ids.object, null)).value();
    const count = if (!keyed) blk: {
        const iterables = try getIterator(ctx, output, global, values[0], caller_function, caller_frame);
        values[7] = iterables.iterator;
        values[8] = iterables.next;
        break :blk try iteratorZipCollectIndexed(ctx, output, global, values[7], values[8], objectFromValue(values[2]).?, objectFromValue(values[3]).?, objectFromValue(values[4]).?, values[6], mode, caller_function, caller_frame);
    } else try iteratorZipCollectKeyed(ctx, output, global, objectFromValue(values[0]).?, objectFromValue(values[2]).?, objectFromValue(values[3]).?, objectFromValue(values[4]).?, objectFromValue(values[5]).?, values[6], mode, caller_function, caller_frame);
    if (count > std.math.maxInt(i32)) return error.RangeError;
    return try iteratorZipCreateHelper(rt, global, objectFromValue(values[2]).?, objectFromValue(values[3]).?, objectFromValue(values[4]).?, objectFromValue(values[5]), count, mode);
}

fn iteratorZipModeFromOptions(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    options: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorZipMode {
    if (options.is(.undefined_value)) return .shortest;
    _ = objectFromValue(options) orelse return error.NotAnObject;
    const mode_key = core.atom.ids.mode;
    const mode_value = try object_ops.getValueProperty(ctx, output, global, options, mode_key, caller_function, caller_frame);
    if (mode_value.is(.undefined_value)) return .shortest;
    if (string_ops.stringValueUnitsEqualBytes(mode_value, "shortest")) return .shortest;
    if (string_ops.stringValueUnitsEqualBytes(mode_value, "longest")) return .longest;
    if (string_ops.stringValueUnitsEqualBytes(mode_value, "strict")) return .strict;
    return error.InvalidZipMode;
}

fn iteratorZipCollectIndexed(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterables_iterator: core.JSValue,
    iterables_next: core.JSValue,
    iters: *core.Object,
    nexts: *core.Object,
    pads: *core.Object,
    padding: core.JSValue,
    mode: IteratorZipMode,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !usize {
    var rooted = [_]core.JSValue{ iterables_iterator, iterables_next, iters.value(), nexts.value(), pads.value(), padding } ++ ([_]core.JSValue{core.JSValue.undefinedValue()} ** 5);
    var slots: []core.JSValue = &rooted;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    var count: usize = 0;

    while (true) {
        rooted[6] = call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, rooted[0], rooted[1], &.{}, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
        };
        _ = objectFromValue(rooted[6]) orelse {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, error.InvalidIteratorResult, null, caller_function, caller_frame);
        };
        const done_value = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.done, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
        };
        if (value_ops.valueTruthy(done_value)) break;
        const item = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.value, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
        };
        const record = iteratorZipFlattenableRecord(ctx, output, global, item, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, rooted[0], caller_function, caller_frame);
        };
        rooted[9] = record.iterator;
        rooted[10] = record.next;
        try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[2]).?, count, rooted[9]);
        try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[3]).?, count, rooted[10]);
        count += 1;
    }

    if (mode == .longest) {
        if (!rooted[5].is(.undefined_value) and !rooted[5].is(.null_value)) {
            const padding_record = getIterator(ctx, output, global, rooted[5], caller_function, caller_frame) catch |err| {
                return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
            };
            rooted[7] = padding_record.iterator;
            rooted[8] = padding_record.next;

            var index: usize = 0;
            var done = false;
            while (index < count) : (index += 1) {
                rooted[6] = call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, rooted[7], rooted[8], &.{}, caller_function, caller_frame) catch |err| {
                    rooted[7] = core.JSValue.undefinedValue();
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
                };
                _ = objectFromValue(rooted[6]) orelse {
                    rooted[7] = core.JSValue.undefinedValue();
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, error.InvalidIteratorResult, null, caller_function, caller_frame);
                };
                const done_value = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.done, caller_function, caller_frame) catch |err| {
                    rooted[7] = core.JSValue.undefinedValue();
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
                };
                done = value_ops.valueTruthy(done_value);
                // IteratorStepValue: a done result's `value` is never read.
                if (done) break;
                const value = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.value, caller_function, caller_frame) catch |err| {
                    rooted[7] = core.JSValue.undefinedValue();
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
                };
                try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[4]).?, index, value);
            }
            if (!done) {
                iteratorClose(ctx, output, global, rooted[7], caller_function, caller_frame) catch |err| {
                    rooted[7] = core.JSValue.undefinedValue();
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[2]).?, count, err, null, caller_function, caller_frame);
                };
            }
            while (index < count) : (index += 1) {
                try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[4]).?, index, core.JSValue.undefinedValue());
            }
        } else {
            for (0..count) |index| {
                try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[4]).?, index, core.JSValue.undefinedValue());
            }
        }
    }

    return count;
}

fn iteratorZipCollectKeyed(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterables: *core.Object,
    iters: *core.Object,
    nexts: *core.Object,
    pads: *core.Object,
    keys: *core.Object,
    padding: core.JSValue,
    mode: IteratorZipMode,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !usize {
    var rooted = [_]core.JSValue{ iterables.value(), iters.value(), nexts.value(), pads.value(), keys.value(), padding } ++ ([_]core.JSValue{core.JSValue.undefinedValue()} ** 3);
    var slots: []core.JSValue = &rooted;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var own_keys: []core.Atom = &.{};
    const atom_roots = [_]core.runtime.AtomRootSlot{.{ .list = &own_keys }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices, .atoms = &atom_roots };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    own_keys = try object_ops.objectRestOwnKeys(ctx, output, global, objectFromValue(rooted[0]).?);
    defer core.Object.freeKeys(ctx.runtime, own_keys);

    var count: usize = 0;
    for (own_keys) |key| {
        const desc = object_ops.proxyAwareOwnPropertyDescriptor(ctx, output, global, objectFromValue(rooted[0]).?, key, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
        } orelse continue;
        if (desc.enumerable != true) continue;

        const iter = object_ops.getValueProperty(ctx, output, global, objectFromValue(rooted[0]).?.value(), key, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
        };
        if (iter.is(.undefined_value)) continue;

        const record = iteratorZipFlattenableRecord(ctx, output, global, iter, caller_function, caller_frame) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
        };
        rooted[6] = record.iterator;
        rooted[7] = record.next;
        rooted[8] = object_ops.proxyTrapKeyValue(ctx.runtime, key) catch |err| {
            return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
        };

        try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[1]).?, count, rooted[6]);
        try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[2]).?, count, rooted[7]);
        try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[4]).?, count, rooted[8]);
        count += 1;
    }

    if (mode == .longest) {
        for (0..count) |index| {
            if (!rooted[5].is(.undefined_value) and !rooted[5].is(.null_value)) {
                const key_value = iteratorZipGetIndex(objectFromValue(rooted[4]).?, index);
                const key = property_ops.propertyKeyAtom(ctx.runtime, key_value) catch |err| {
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
                };
                const pad_value = object_ops.getValueProperty(ctx, output, global, rooted[5], key, caller_function, caller_frame) catch |err| {
                    return iteratorZipCloseAllAndPropagate(ctx, output, global, objectFromValue(rooted[1]).?, count, err, null, caller_function, caller_frame);
                };
                try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[3]).?, index, pad_value);
            } else {
                try iteratorZipStoreIndex(ctx.runtime, objectFromValue(rooted[3]).?, index, core.JSValue.undefinedValue());
            }
        }
    }

    return count;
}

fn iteratorZipFlattenableRecord(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorRecord {
    var values = [_]core.JSValue{ value, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    _ = objectFromValue(values[0]) orelse return error.NotIterable;
    const symbol_key = core.atom.ids.Symbol_iterator;
    values[1] = try object_ops.getValueProperty(ctx, output, global, values[0], symbol_key, caller_function, caller_frame);
    if (!values[1].is(.undefined_value) and !values[1].is(.null_value)) {
        if (!call_runtime.isCallableValue(values[1])) return error.NotIterable;
        values[2] = try call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, values[0], values[1], &.{}, caller_function, caller_frame);
        _ = objectFromValue(values[2]) orelse return error.InvalidIteratorResult;
    } else values[2] = values[0];
    return getIteratorDirect(ctx, output, global, values[2], caller_function, caller_frame);
}

pub fn iteratorZipCreateHelper(
    rt: *core.JSRuntime,
    global: *core.Object,
    iters: *core.Object,
    nexts: *core.Object,
    pads: *core.Object,
    keys: ?*core.Object,
    count: usize,
    mode: IteratorZipMode,
) !core.JSValue {
    var values = [_]core.JSValue{
        core.JSValue.undefinedValue(),
        iters.value(),
        nexts.value(),
        pads.value(),
        if (keys) |object| object.value() else core.JSValue.undefinedValue(),
        core.JSValue.undefinedValue(),
    };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    values[5] = (try iteratorHelperPrototype(rt, global)).value();
    values[0] = (try core.Object.create(rt, core.class.ids.iterator_helper, objectFromValue(values[5]).?)).value();
    const helper = objectFromValue(values[0]).?;
    setHelperKind(helper, if (keys != null) .zip_keyed else .zip);
    helper.iteratorIndexSlot().* = count;
    setZipMode(helper, mode);
    setHelperState(helper, .fresh);
    helper.iteratorZipAliveSlot().* = count;
    try objectFromValue(values[0]).?.setOptionalValueSlot(rt, objectFromValue(values[0]).?.iteratorTargetSlot(), values[1]);
    try objectFromValue(values[0]).?.setOptionalValueSlot(rt, objectFromValue(values[0]).?.iteratorZipNextsSlot(), values[2]);
    try objectFromValue(values[0]).?.setOptionalValueSlot(rt, objectFromValue(values[0]).?.iteratorZipPadsSlot(), values[3]);
    if (!values[4].is(.undefined_value)) {
        try objectFromValue(values[0]).?.setOptionalValueSlot(rt, objectFromValue(values[0]).?.iteratorZipKeysSlot(), values[4]);
    }
    return values[0];
}

fn iteratorZipStoreIndex(rt: *core.JSRuntime, object: *core.Object, index: usize, value: core.JSValue) !void {
    var rooted_value = value;
    var root_frame = core.runtime.rootValues(.{&rooted_value});
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    try object.defineOwnProperty(rt, core.Atom.taggedInt(@intCast(index)), core.Descriptor.data(rooted_value, .all));
}

test "iteratorZipStoreIndex roots direct function bytecode value while defining property" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const object = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-iterator-zip-store-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{
        .flags = .{ .func_kind = .generator },
        .cpool_count = 1,
    }, &.{try rt.symbolValue(symbol_atom)});

    const stored_value = core.JSValue.functionBytecode(&fb.header);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    try iteratorZipStoreIndex(rt, object, 0, stored_value);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    {
        const stored = iteratorZipGetIndex(object, 0);
        try std.testing.expect(stored.same(stored_value));
    }

    _ = try object.deleteProperty(rt, core.Atom.taggedInt(0));
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

test "iteratorZipStoreIndex roots direct symbol value while defining property" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const object = try core.Object.create(rt, core.class.ids.object, null);

    const symbol_atom = try rt.atoms.newValueSymbol("gc-iterator-zip-store-symbol");
    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const symbol_value = try rt.symbolValue(symbol_atom);
    try iteratorZipStoreIndex(rt, object, 0, symbol_value);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    {
        const stored = iteratorZipGetIndex(object, 0);
        try std.testing.expectEqual(@as(?core.Atom, symbol_atom), stored.asSymbolAtom());
    }

    _ = try object.deleteProperty(rt, core.Atom.taggedInt(0));
    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

fn iteratorZipGetIndex(object: *core.Object, index: usize) core.JSValue {
    return object.getOwnDataPropertyValue(core.Atom.taggedInt(@intCast(index))) orelse core.JSValue.undefinedValue();
}

fn iteratorZipSetIndex(rt: *core.JSRuntime, object: *core.Object, index: usize, value: core.JSValue) !void {
    var rooted_value = value;
    var root_frame = core.runtime.rootValues(.{&rooted_value});
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    try object.setProperty(rt, core.Atom.taggedInt(@intCast(index)), rooted_value);
}

/// Close-phase engine failures outrank the completion being closed.
/// `OutOfMemory` (the error or `exceptionIsOutOfMemory`) and an uncatchable
/// interruption are not JavaScript throw completions, so IteratorClose must
/// not discard them. Every other `return()` failure follows ES §7.4.11:
/// a throw completion keeps the original error; a normal completion keeps
/// the close failure.
fn noteCloseFailure(completion: *IteratorCloseCompletion, ctx: *core.JSContext, err: HostError) void {
    if (ctx.exceptionIsUncatchable()) {
        // Leave the interruption pending. `restore` will not replace it.
        completion.err = err;
        return;
    }
    if (err == error.OutOfMemory or ctx.exceptionIsOutOfMemory()) {
        completion.capture(ctx, error.OutOfMemory);
        completion.out_of_memory = true;
        return;
    }
    if (completion.err == null) {
        completion.capture(ctx, err);
    } else if (ctx.hasException()) {
        ctx.clearException();
    }
}

fn closeIntroducedOutOfMemory(completion: *const IteratorCloseCompletion, original_oom: bool) bool {
    const err = completion.err orelse return false;
    return !original_oom and err == error.OutOfMemory;
}

fn iteratorCloseIntoCompletion(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    completion: *IteratorCloseCompletion,
    iterator_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) void {
    iteratorClose(ctx, output, global, iterator_value, caller_function, caller_frame) catch |err| {
        noteCloseFailure(completion, ctx, err);
    };
}

pub fn iteratorZipCloseAllWithCompletion(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    completion: *IteratorCloseCompletion,
    iters: *core.Object,
    count: usize,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    var values = [_]core.JSValue{ iters.value(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    var index = count;
    while (index > 0) {
        index -= 1;
        values[1] = iteratorZipGetIndex(objectFromValue(values[0]).?, index);
        try iteratorZipSetIndex(ctx.runtime, objectFromValue(values[0]).?, index, core.JSValue.undefinedValue());
        if (values[1].is(.undefined_value) or values[1].is(.null_value)) continue;
        iteratorCloseIntoCompletion(ctx, output, global, completion, values[1], caller_function, caller_frame);
    }
}

/// IteratorClose (ES §7.4.11) for a NORMAL completion: `return()` errors
/// propagate and its result must be an object. Throw completions use
/// `iteratorCloseForThrow`.
pub fn iteratorClose(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    const result = (try callIteratorReturn(ctx, output, global, iterator_value, caller_function, caller_frame)) orelse return;
    if (!result.is(.object)) return error.InvalidIteratorResult;
}

/// The sentinel `callIteratorReturn` reports for an intrinsic generator
/// `return`: an object, which is all its callers inspect.
fn closedGeneratorResult(iterator_value: core.JSValue) core.JSValue {
    std.debug.assert(iterator_value.is(.object));
    return iterator_value;
}

/// `? GetMethod(iterator, "return")`, then `? Call` it: the result, or null
/// when there is no method.
/// Whether Get(`value`, `key`) provably finds nothing: every object on the
/// chain is a plain object or an Array Iterator -- neither has exotic
/// [[GetOwnProperty]] -- and none owns `key`. A Get that misses on such a
/// chain runs no code and returns undefined, so an iterator close that only
/// asks for `return` can stop here. False whenever it cannot tell.
pub fn ordinaryChainLacks(value: core.JSValue, key: core.Atom) bool {
    var cursor: ?*core.Object = objectFromValue(value) orelse return false;
    var depth: usize = 0;
    while (cursor) |object| : (depth += 1) {
        if (depth == 8) return false;
        switch (object.class_id) {
            core.class.ids.object,
            core.class.ids.array_iterator,
            core.class.ids.map_iterator,
            core.class.ids.set_iterator,
            core.class.ids.string_iterator,
            core.class.ids.regexp_string_iterator,
            => {},
            else => return false,
        }
        if (object.hasExoticMethods() or object.proxyTarget() != null) return false;
        var slow = false;
        if (object.findOwnDataValueFast(key, &slow) != null or slow) return false;
        cursor = object.getPrototype();
    }
    return true;
}

fn callIteratorReturn(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    var values = [_]core.JSValue{iterator_value};
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const return_key = core.atom.ids.return_;
    const return_method = property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, values[0], return_key) orelse
        try object_ops.getValueProperty(ctx, output, global, values[0], return_key, caller_function, caller_frame);
    if (return_method.is(.undefined_value) or return_method.is(.null_value)) return null;
    if (!call_runtime.isCallableValue(return_method)) return error.NotAFunction;
    // The intrinsic %GeneratorPrototype%.return on a generator: resume it
    // directly. Its result object would only be type-checked and dropped.
    if (objectFromValue(values[0])) |iterator| {
        if (iterator.class_id == core.class.ids.generator) {
            const method_object = objectFromValue(return_method).?;
            if (core.function.decodeNativeBuiltinId(method_object.nativeFunctionId())) |native_ref| {
                if (native_ref.domain == .iterator and native_ref.id == @intFromEnum(method_ids.iterator.IntrinsicMethod.generator_return)) {
                    try call_runtime.generatorReturnForClose(ctx, output, global, values[0]);
                    return closedGeneratorResult(values[0]);
                }
            }
        }
    }
    var close_call = CallSite.initInternal(
        ctx,
        output,
        global,
        values[0],
        return_method,
        caller_function,
        caller_frame,
    );
    close_call.activateRoots();
    defer close_call.deinit();
    return try close_call.call(&.{});
}

pub fn iteratorZipCloseAllAndPropagate(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iters: *core.Object,
    count: usize,
    err: HostError,
    extra_iterator: ?core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError {
    var values = [_]core.JSValue{ iters.value(), extra_iterator orelse core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    var completion = IteratorCloseCompletion.initThrow(ctx, err);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    iteratorZipCloseAllWithCompletion(ctx, output, global, &completion, objectFromValue(values[0]).?, count, caller_function, caller_frame) catch |close_err| {
        completion.restore(ctx);
        return close_err;
    };
    if (extra_iterator != null) {
        iteratorCloseIntoCompletion(ctx, output, global, &completion, values[1], caller_function, caller_frame);
    }
    completion.restore(ctx);
    return completion.err orelse err;
}

pub const IteratorStep = struct {
    value: core.JSValue,
    done: bool,
};

const IteratorPredicateKind = enum {
    every,
    find,
    for_each,
    some,
};

pub fn iteratorCloseWithCompletionAndPropagate(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    err: HostError,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError {
    var completion = IteratorCloseCompletion.initThrow(ctx, err);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    iteratorCloseIntoCompletion(ctx, output, global, &completion, iterator_value, caller_function, caller_frame);
    completion.restore(ctx);
    return completion.err orelse err;
}

noinline fn iteratorHelperCloseWithCompletionAndPropagate(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    err: anytype,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError {
    var completion = IteratorCloseCompletion.initThrow(ctx, err);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    iteratorHelperClose(ctx, output, global, helper, caller_function, caller_frame) catch |close_err| {
        noteCloseFailure(&completion, ctx, close_err);
    };
    completion.restore(ctx);
    return completion.err orelse err;
}

/// Each method body is `noinline`: this dispatcher stays live under every
/// callback a method makes, so it must not reserve all bodies' locals.
pub fn iteratorPrototypeMethodCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    method_id: u32,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    return switch (method_id) {
        @intFromEnum(method_ids.iterator.PrototypeMethod.to_array) => try iteratorToArrayCall(ctx, output, global, receiver, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.every) => try iteratorPredicateCall(ctx, output, global, receiver, args, .every, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.find) => try iteratorPredicateCall(ctx, output, global, receiver, args, .find, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.for_each) => try iteratorPredicateCall(ctx, output, global, receiver, args, .for_each, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.reduce) => try iteratorReduceCall(ctx, output, global, receiver, args, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.some) => try iteratorPredicateCall(ctx, output, global, receiver, args, .some, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.map) => try iteratorCreateCallbackHelper(ctx, output, global, receiver, args, .map, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.filter) => try iteratorCreateCallbackHelper(ctx, output, global, receiver, args, .filter, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.take) => try iteratorCreateLimitHelper(ctx, output, global, receiver, args, .take, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.drop) => try iteratorCreateLimitHelper(ctx, output, global, receiver, args, .drop, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.flat_map) => try iteratorCreateCallbackHelper(ctx, output, global, receiver, args, .flatMap, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.PrototypeMethod.dispose) => try iteratorDisposeCall(ctx, output, global, receiver, caller_function, caller_frame),
        else => null,
    };
}

noinline fn iteratorDisposeCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // %Iterator.prototype%[@@dispose]: the return() result is not checked.
    _ = try callIteratorReturn(ctx, output, global, receiver, caller_function, caller_frame);
    return core.JSValue.undefinedValue();
}

/// GetIteratorDirect: a call site for `iterator.next`, which must be
/// callable. The caller activates its roots once it is in place.
fn iteratorDirectNextCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !CallSite {
    const next_method = try object_ops.getValueProperty(ctx, output, global, iterator, core.atom.ids.next, caller_function, caller_frame);
    if (!call_runtime.isCallableValue(next_method)) return error.NotAFunction;
    return CallSite.initInternal(ctx, output, global, iterator, next_method, caller_function, caller_frame);
}

noinline fn iteratorToArrayCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = objectFromValue(receiver) orelse return error.NotAnObject;
    var values = [_]core.JSValue{ receiver, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    var next_call = try iteratorDirectNextCall(ctx, output, global, values[0], caller_function, caller_frame);
    next_call.activateRoots();
    defer next_call.deinit();

    values[1] = (try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global))).value();
    var index: u32 = 0;
    while (true) : (index += 1) {
        const step = try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
        if (step.done) {
            objectFromValue(values[1]).?.setArrayLength(index);
            return values[1];
        }
        values[2] = step.value;
        // The fresh result Array is dense: appending is its define.
        const out = objectFromValue(values[1]).?;
        if (try out.appendDenseArrayDefineIndex(ctx.runtime, index, core.Atom.taggedInt(index), values[2])) continue;
        try objectFromValue(values[1]).?.defineOwnProperty(ctx.runtime, core.Atom.taggedInt(index), core.Descriptor.data(values[2], .all));
    }
}

noinline fn iteratorPredicateCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    kind: IteratorPredicateKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = objectFromValue(receiver) orelse return error.NotAnObject;
    var values = [_]core.JSValue{ receiver, if (args.len > 0) args[0] else core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    if (!call_runtime.isCallableValue(values[1])) {
        return iteratorCloseWithCompletionAndPropagate(ctx, output, global, values[0], error.NotAFunction, caller_function, caller_frame);
    }
    var next_call = try iteratorDirectNextCall(ctx, output, global, values[0], caller_function, caller_frame);
    next_call.activateRoots();
    defer next_call.deinit();
    var callback_call = CallSite.initInternal(
        ctx,
        output,
        global,
        core.JSValue.undefinedValue(),
        values[1],
        caller_function,
        caller_frame,
    );
    callback_call.activateRoots();
    defer callback_call.deinit();

    var index: usize = 0;
    while (true) : (index += 1) {
        const step = try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
        if (step.done) {
            return switch (kind) {
                .every => core.JSValue.boolean(true),
                .some => core.JSValue.boolean(false),
                .find, .for_each => core.JSValue.undefinedValue(),
            };
        }

        values[2] = step.value;
        const result = callback_call.call(&.{ values[2], core.JSValue.number(@floatFromInt(index)) }) catch |err| {
            return iteratorCloseWithCompletionAndPropagate(ctx, output, global, values[0], err, caller_function, caller_frame);
        };
        const truthy = value_ops.valueTruthy(result);
        switch (kind) {
            .every => if (!truthy) {
                try iteratorClose(ctx, output, global, values[0], caller_function, caller_frame);
                return core.JSValue.boolean(false);
            },
            .some => if (truthy) {
                try iteratorClose(ctx, output, global, values[0], caller_function, caller_frame);
                return core.JSValue.boolean(true);
            },
            .find => if (truthy) {
                try iteratorClose(ctx, output, global, values[0], caller_function, caller_frame);
                return values[2];
            },
            .for_each => {},
        }
    }
}

noinline fn iteratorReduceCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = objectFromValue(receiver) orelse return error.NotAnObject;
    var values = [_]core.JSValue{ receiver, if (args.len > 0) args[0] else core.JSValue.undefinedValue(), if (args.len > 1) args[1] else core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    if (!call_runtime.isCallableValue(values[1])) {
        return iteratorCloseWithCompletionAndPropagate(ctx, output, global, values[0], error.NotAFunction, caller_function, caller_frame);
    }
    var next_call = try iteratorDirectNextCall(ctx, output, global, values[0], caller_function, caller_frame);
    next_call.activateRoots();
    defer next_call.deinit();
    var callback_call = CallSite.initInternal(
        ctx,
        output,
        global,
        core.JSValue.undefinedValue(),
        values[1],
        caller_function,
        caller_frame,
    );
    callback_call.activateRoots();
    defer callback_call.deinit();

    var index: usize = 0;
    if (args.len < 2) {
        const first = try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
        if (first.done) return error.EmptyReduce;
        index = 1;
        values[2] = first.value;
    }

    while (true) : (index += 1) {
        const step = try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
        if (step.done) return values[2];
        values[3] = step.value;

        const result = callback_call.call(&.{ values[2], values[3], core.JSValue.number(@floatFromInt(index)) }) catch |err| {
            return iteratorCloseWithCompletionAndPropagate(ctx, output, global, values[0], err, caller_function, caller_frame);
        };
        values[2] = result;
    }
}

/// Decode an already-produced `next()` result into an IteratorStep
/// (ToObject check, then `done` / `value`). Shared by every step variant;
/// only how `next()` is invoked differs between callers.
noinline fn iteratorStepFromNextResult(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    next_result: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    var values = [_]core.JSValue{next_result};
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    _ = objectFromValue(next_result) orelse return error.InvalidIteratorResult;
    // A plain `{ value, done }` result (data properties on an ordinary
    // chain) reads both without the full [[Get]]; reading runs no code.
    if (property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, values[0], core.atom.ids.done)) |fast_done| {
        if (value_ops.valueTruthy(fast_done)) return .{ .value = core.JSValue.undefinedValue(), .done = true };
        if (property_ops.ordinaryDataPropertyValueOrUndefinedForFastPath(ctx.runtime, values[0], core.atom.ids.value)) |fast_value| {
            return .{ .value = fast_value, .done = false };
        }
        const slow_value = try object_ops.getValueProperty(ctx, output, global, values[0], core.atom.ids.value, caller_function, caller_frame);
        return .{ .value = slow_value, .done = false };
    }
    const done = try object_ops.getValueProperty(
        ctx,
        output,
        global,
        values[0],
        core.atom.ids.done,
        caller_function,
        caller_frame,
    );
    if (value_ops.valueTruthy(done)) return .{ .value = core.JSValue.undefinedValue(), .done = true };
    const value = try object_ops.getValueProperty(
        ctx,
        output,
        global,
        values[0],
        core.atom.ids.value,
        caller_function,
        caller_frame,
    );
    return .{ .value = value, .done = false };
}

pub inline fn iteratorStepWithNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    next_method: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    if (try builtinIteratorStep(ctx, output, global, iterator_value, next_method)) |step| return step;
    const next_result = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, iterator_value, next_method, &.{}, caller_function, caller_frame);
    return iteratorStepFromNextResult(ctx, output, global, next_result, caller_function, caller_frame);
}

/// IteratorStep without reading `value`: only whether the iterator is done
/// (what `drop` needs while it skips).
fn iteratorStepDoneWithSyncCall(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, next_call: *CallSite, caller_function: ?*const bytecode.FunctionBytecode, caller_frame: ?*frame_mod.Frame) !bool {
    var next_result = try next_call.call(&.{});
    var roots = core.runtime.rootValues(.{&next_result});
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    _ = objectFromValue(next_result) orelse return error.InvalidIteratorResult;
    const done = try object_ops.getValueProperty(ctx, output, global, next_result, core.atom.ids.done, caller_function, caller_frame);
    return value_ops.valueTruthy(done);
}

/// IteratorStepValue over a record stepped many times by native code
/// (spread, Array.from): `next` is called through one CallSite instead of
/// the generic call path per step, and builtin iterators step natively.
pub const SyncStepper = struct {
    call: CallSite,

    pub fn init(self: *SyncStepper, ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, iterator_value: core.JSValue, next_method: core.JSValue) void {
        self.call = CallSite.initInternal(ctx, output, global, iterator_value, next_method, null, null);
        self.call.activateRoots();
    }

    pub fn deinit(self: *SyncStepper) void {
        self.call.deinit();
    }

    pub fn step(self: *SyncStepper) !IteratorStep {
        // One poll per step, as `iteratorStepValue` makes.
        try exception_ops.pollNativeLoop(self.call.ctx, self.call.global);
        return iteratorStepWithSyncCall(self.call.ctx, self.call.output, self.call.global, &self.call, null, null);
    }
};

inline fn iteratorStepWithSyncCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    next_call: *CallSite,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    // A builtin iterator (array, collection, generator, another helper)
    // steps natively with no `{ value, done }` object.
    next_call.refreshRoots();
    if (try builtinIteratorStep(ctx, output, global, next_call.this_value, next_call.callee)) |step| return step;
    const next_result = try next_call.call(&.{});
    return iteratorStepFromNextResult(ctx, output, global, next_result, caller_function, caller_frame);
}

fn iteratorStepWithSyncValues(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    next_method: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    // A builtin iterator steps natively: build the call site only for a
    // `next` that has to be called.
    if (try builtinIteratorStep(ctx, output, global, iterator_value, next_method)) |step| return step;
    var next_call = CallSite.initInternal(
        ctx,
        output,
        global,
        iterator_value,
        next_method,
        caller_function,
        caller_frame,
    );
    next_call.activateRoots();
    defer next_call.deinit();
    const next_result = try next_call.call(&.{});
    return iteratorStepFromNextResult(ctx, output, global, next_result, caller_function, caller_frame);
}

noinline fn iteratorCreateCallbackHelper(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    kind: IteratorHelperKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = objectFromValue(receiver) orelse return error.NotAnObject;
    if (args.len < 1 or !call_runtime.isCallableValue(args[0])) {
        return iteratorCloseWithCompletionAndPropagate(ctx, output, global, receiver, error.NotAFunction, caller_function, caller_frame);
    }
    return try iteratorCreateHelper(ctx, output, global, receiver, kind, args[0], null, caller_function, caller_frame, object_ops.getValueProperty);
}

noinline fn iteratorCreateLimitHelper(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    args: []const core.JSValue,
    kind: IteratorHelperKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = objectFromValue(receiver) orelse return error.NotAnObject;
    var values = [_]core.JSValue{ receiver, if (args.len > 0) args[0] else core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const limit = iteratorLimitArgument(ctx, output, global, values[1..]) catch |err| {
        return iteratorCloseWithCompletionAndPropagate(ctx, output, global, values[0], err, caller_function, caller_frame);
    };
    return try iteratorCreateHelper(ctx, output, global, values[0], kind, core.JSValue.undefinedValue(), limit, caller_function, caller_frame, object_ops.getValueProperty);
}

fn iteratorLimitArgument(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
) !usize {
    const limit_arg = if (args.len > 0) args[0] else core.JSValue.undefinedValue();
    const primitive = if (limit_arg.is(.object))
        try value_ops.toPrimitiveForNumber(ctx, output, global, limit_arg)
    else
        limit_arg;
    const number_value = try value_ops.toNumberValue(ctx.runtime, primitive);
    const number = number_value.as(.float64) orelse @as(f64, @floatFromInt(number_value.as(.int) orelse 0));
    // ToIntegerOrInfinity truncates toward zero, so only values <= -1
    // (including -Infinity) are negative. +Infinity and huge limits saturate.
    if (std.math.isNan(number) or number <= -1) {
        _ = try exception_ops.throwRangeErrorMessage(ctx, global, "must be positive");
        unreachable;
    }
    if (number >= 0x1p64) return std.math.maxInt(usize);
    return @intFromFloat(number);
}

fn iteratorCreateHelper(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    kind: IteratorHelperKind,
    callback: core.JSValue,
    limit: ?usize,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
    comptime getValueProperty: anytype,
) !core.JSValue {
    var values = [_]core.JSValue{ receiver, callback, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);

    _ = objectFromValue(values[0]) orelse return error.NotAnObject;
    const next_key = core.atom.ids.next;
    values[2] = try getValueProperty(ctx, output, global, values[0], next_key, caller_function, caller_frame);

    values[3] = (try iteratorHelperPrototype(ctx.runtime, global)).value();
    values[4] = (try core.Object.create(ctx.runtime, core.class.ids.iterator_helper, objectFromValue(values[3]).?)).value();
    // Payload publication stores existing values and records their barriers;
    // it does not invoke JS or collect.
    const helper = objectFromValue(values[4]).?;
    try helper.setOptionalValueSlot(ctx.runtime, helper.iteratorTargetSlot(), values[0]);
    setHelperKind(helper, kind);
    helper.iteratorIndexSlot().* = limit orelse 0;
    try helper.setOptionalValueSlot(ctx.runtime, helper.iteratorNextSlot(), values[2]);
    if (!values[1].is(.undefined_value)) try helper.setOptionalValueSlot(ctx.runtime, helper.iteratorCallbackSlot(), values[1]);
    return values[4];
}

test "iteratorCreateHelper roots direct function bytecode callback while creating helper" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try core.Object.create(rt, core.class.ids.object, null);
    global.promoteToGlobalObjectClass(rt);
    _ = try global.ensureGlobalPayload(rt);
    ctx.global = global;
    const iterator = try core.Object.create(rt, core.class.ids.object, null);

    const next_key = try rt.internAtom("next");
    try iterator.defineOwnProperty(rt, next_key, core.Descriptor.data(core.JSValue.int32(1), .all));

    const helper_prototype = try core.Object.create(rt, core.class.ids.object, null);
    try global.setCachedRealmValue(rt, .iterator_helper_prototype, helper_prototype.value());

    const symbol_atom = try rt.atoms.newValueSymbol("gc-iterator-helper-callback-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{
        .flags = .{ .func_kind = .generator },
        .cpool_count = 1,
    }, &.{try rt.symbolValue(symbol_atom)});

    const callback = core.JSValue.functionBytecode(&fb.header);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const helper_value = try iteratorCreateHelper(
        ctx,
        null,
        global,
        iterator.value(),
        .map,
        callback,
        null,
        null,
        null,
        testIteratorGetValuePropertyOptional,
    );
    const helper = objectFromValue(helper_value) orelse return error.TypeError;

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const stored = helper.iteratorCallback() orelse return error.TypeError;
    try std.testing.expect(stored.same(callback));

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

fn iteratorZipPutResult(
    rt: *core.JSRuntime,
    results: *core.Object,
    keys: ?*core.Object,
    index: usize,
    value: core.JSValue,
) !void {
    var rooted = [_]core.JSValue{ results.value(), value, if (keys) |object| object.value() else core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &rooted;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(rt);
    defer roots.deactivate(rt);
    if (objectFromValue(rooted[2])) |key_store| {
        const key_value = iteratorZipGetIndex(key_store, index);
        const atom_id = try property_ops.propertyKeyAtom(rt, key_value);
        try objectFromValue(rooted[0]).?.defineOwnProperty(rt, atom_id, core.Descriptor.data(rooted[1], .all));
        return;
    }
    try objectFromValue(rooted[0]).?.defineOwnProperty(rt, core.Atom.taggedInt(@intCast(index)), core.Descriptor.data(rooted[1], .all));
}

fn iteratorZipCompleteAbrupt(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    iters: *core.Object,
    count: usize,
    current_index: ?usize,
    err: HostError,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError {
    var rooted = [_]core.JSValue{helper.value()};
    var slots: []core.JSValue = &rooted;
    const borrowed = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &borrowed } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    var completion = IteratorCloseCompletion.initThrow(ctx, err);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    objectFromValue(rooted[0]).?.iteratorZipAliveSlot().* = 0;
    if (current_index) |index| {
        try iteratorZipSetIndex(ctx.runtime, iters, index, core.JSValue.undefinedValue());
    }
    iteratorZipCloseAllWithCompletion(ctx, output, global, &completion, iters, count, caller_function, caller_frame) catch |close_err| {
        completion.restore(ctx);
        return close_err;
    };
    iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
    setHelperState(objectFromValue(rooted[0]).?, .done);
    completion.restore(ctx);
    return completion.err orelse err;
}

noinline fn iteratorZipHelperNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    // helper, iterators, next methods, padding, keys, unpublished row, step.
    // Re-project after every callback; rooting the owner does not pin children.
    var rooted = [_]core.JSValue{helper.value()} ++ ([_]core.JSValue{core.JSValue.undefinedValue()} ** 6);
    var slots: []core.JSValue = &rooted;
    const borrowed = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &borrowed } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    switch (helperState(objectFromValue(rooted[0]).?)) {
        .fresh, .yielded => setHelperState(objectFromValue(rooted[0]).?, .running),
        .running => return error.GeneratorRunning,
        .done => return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true),
    }

    rooted[1] = objectFromValue(rooted[0]).?.iteratorTargetSlot().* orelse return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
    _ = objectFromValue(rooted[1]) orelse return error.TypeError;
    rooted[2] = objectFromValue(rooted[0]).?.iteratorZipNexts() orelse return error.TypeError;
    _ = objectFromValue(rooted[2]) orelse return error.TypeError;
    rooted[3] = objectFromValue(rooted[0]).?.iteratorZipPads() orelse return error.TypeError;
    _ = objectFromValue(rooted[3]) orelse return error.TypeError;
    if (helperKind(objectFromValue(rooted[0]).?) == .zip_keyed) {
        rooted[4] = objectFromValue(rooted[0]).?.iteratorZipKeys() orelse return error.TypeError;
        _ = objectFromValue(rooted[4]) orelse return error.TypeError;
    }
    const mode = zipMode(objectFromValue(rooted[0]).?);
    var alive: usize = objectFromValue(rooted[0]).?.iteratorZipAliveSlot().*;
    const count = (objectFromValue(rooted[0]).?.iteratorIndexSlot().*);

    rooted[5] = if (rooted[4].is(.undefined_value))
        (try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global))).value()
    else
        (try core.Object.create(ctx.runtime, core.class.ids.object, null)).value();

    var dones: usize = 0;
    var values: usize = 0;
    for (0..count) |index| {
        const iter = iteratorZipGetIndex(objectFromValue(rooted[1]).?, index);
        if (iter.is(.undefined_value) or iter.is(.null_value)) {
            if (mode != .longest) return error.IteratorLengthMismatch;
            const pad = iteratorZipGetIndex(objectFromValue(rooted[3]).?, index);
            try iteratorZipPutResult(ctx.runtime, objectFromValue(rooted[5]).?, objectFromValue(rooted[4]), index, pad);
            continue;
        }

        const next_method = iteratorZipGetIndex(objectFromValue(rooted[2]).?, index);
        rooted[6] = call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, iter, next_method, &.{}, caller_function, caller_frame) catch |err| {
            return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, index, err, caller_function, caller_frame);
        };
        _ = objectFromValue(rooted[6]) orelse {
            return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, index, error.InvalidIteratorResult, caller_function, caller_frame);
        };
        const done_value = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.done, caller_function, caller_frame) catch |err| {
            return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, index, err, caller_function, caller_frame);
        };
        if (!value_ops.valueTruthy(done_value)) {
            if (mode == .strict and dones > 0) {
                return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, null, error.IteratorLengthMismatch, caller_function, caller_frame);
            }
            const value = object_ops.getValueProperty(ctx, output, global, rooted[6], core.atom.ids.value, caller_function, caller_frame) catch |err| {
                return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, index, err, caller_function, caller_frame);
            };
            try iteratorZipPutResult(ctx.runtime, objectFromValue(rooted[5]).?, objectFromValue(rooted[4]), index, value);
            values += 1;
            continue;
        }

        if (alive > 0) alive -= 1;
        dones += 1;
        try iteratorZipSetIndex(ctx.runtime, objectFromValue(rooted[1]).?, index, core.JSValue.undefinedValue());
        objectFromValue(rooted[0]).?.iteratorZipAliveSlot().* = alive;

        switch (mode) {
            .shortest => {
                var completion = IteratorCloseCompletion.initNormal();
                completion.activateRoots(ctx.runtime);
                defer completion.deinit(ctx.runtime);
                try iteratorZipCloseAllWithCompletion(ctx, output, global, &completion, objectFromValue(rooted[1]).?, count, caller_function, caller_frame);
                iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
                setHelperState(objectFromValue(rooted[0]).?, .done);
                if (completion.err) |err| {
                    completion.restore(ctx);
                    return err;
                }
                return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
            },
            .longest => {
                if (alive < 1) {
                    iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
                    setHelperState(objectFromValue(rooted[0]).?, .done);
                    return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
                }
                const pad = iteratorZipGetIndex(objectFromValue(rooted[3]).?, index);
                try iteratorZipPutResult(ctx.runtime, objectFromValue(rooted[5]).?, objectFromValue(rooted[4]), index, pad);
            },
            .strict => {
                if (values > 0) {
                    return iteratorZipCompleteAbrupt(ctx, output, global, objectFromValue(rooted[0]).?, objectFromValue(rooted[1]).?, count, null, error.IteratorLengthMismatch, caller_function, caller_frame);
                }
            },
        }
    }

    if (values == 0) {
        iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
        setHelperState(objectFromValue(rooted[0]).?, .done);
        return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
    }

    if (objectFromValue(rooted[4]) == null) objectFromValue(rooted[5]).?.setArrayLength(@intCast(count));
    setHelperState(objectFromValue(rooted[0]).?, .yielded);
    return try createIteratorResult(ctx.runtime, global, rooted[5], false);
}

fn iteratorZipHelperReturn(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    var rooted = [_]core.JSValue{helper.value()};
    var slots: []core.JSValue = &rooted;
    const borrowed = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &borrowed } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    switch (helperState(objectFromValue(rooted[0]).?)) {
        .fresh => setHelperState(objectFromValue(rooted[0]).?, .done),
        .yielded => setHelperState(objectFromValue(rooted[0]).?, .running),
        .running => return error.GeneratorRunning,
        .done => return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true),
    }

    if ((objectFromValue(rooted[0]).?.iteratorTargetSlot().*)) |iterator_value| {
        const iters = objectFromValue(iterator_value) orelse return error.TypeError;
        var completion = IteratorCloseCompletion.initNormal();
        completion.activateRoots(ctx.runtime);
        defer completion.deinit(ctx.runtime);
        try iteratorZipCloseAllWithCompletion(ctx, output, global, &completion, iters, (objectFromValue(rooted[0]).?.iteratorIndexSlot().*), caller_function, caller_frame);
        iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
        setHelperState(objectFromValue(rooted[0]).?, .done);
        if (completion.err) |err| {
            completion.restore(ctx);
            return err;
        }
        return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
    }
    iteratorHelperClear(ctx.runtime, objectFromValue(rooted[0]).?);
    setHelperState(objectFromValue(rooted[0]).?, .done);
    return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
}

const helper_done_step: IteratorStep = .{ .value = core.JSValue.undefinedValue(), .done = true };

pub fn iteratorHelperNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    switch (try iteratorHelperResume(ctx, output, global, receiver, caller_function, caller_frame)) {
        .object => |result| return result,
        .step => |step| return createIteratorResult(ctx.runtime, global, step.value, step.done) catch |err| {
            // An abrupt completion completes the helper (see the errdefer in
            // iteratorHelperResume), result allocation included.
            iteratorHelperClear(ctx.runtime, objectFromValue(receiver).?);
            return err;
        },
    }
}

/// One %IteratorHelperPrototype%.next resumption. Every kind but zip reports
/// a bare step, so a native consumer (another helper, toArray, for-of)
/// reads it with no `{ value, done }` object; zip builds its own result.
const HelperResume = union(enum) { step: IteratorStep, object: core.JSValue };

fn iteratorHelperResume(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) HostError!HelperResume {
    const helper = objectFromValue(receiver) orelse return error.IncompatibleReceiver;
    if (helper.class_id != core.class.ids.iterator_helper) return error.IncompatibleReceiver;
    const borrowed = [_]core.JSValue{global.value()};
    var values = [_]core.JSValue{ receiver, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{ .{ .borrowed = &borrowed }, .{ .mutable = &slots } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    if (objectFromValue(values[0]).?.generatorExecuting()) return error.GeneratorRunning;
    // Zip keeps its own full state machine; the others only record that
    // they have started (see iteratorHelperReturn).
    const started_kind = helperKind(objectFromValue(values[0]).?);
    if (started_kind != .zip and started_kind != .zip_keyed) setHelperState(objectFromValue(values[0]).?, .yielded);
    objectFromValue(values[0]).?.generatorExecutingSlot().* = true;
    defer objectFromValue(values[0]).?.generatorExecutingSlot().* = false;
    const iterator = (objectFromValue(values[0]).?.iteratorTargetSlot().*) orelse return .{ .step = helper_done_step };
    // The helper is a generator-backed closure: any abrupt completion
    // completes it, so later next() calls return done without touching
    // the underlying iterators.
    errdefer iteratorHelperClear(ctx.runtime, objectFromValue(values[0]).?);
    const kind = helperKind(objectFromValue(values[0]).?);

    // Each arm runs in its own frame: this one stays live under every
    // callback an arm makes, so it must not reserve all arms' call sites.
    switch (kind) {
        .zip, .zip_keyed => return .{ .object = try iteratorZipHelperNext(ctx, output, global, objectFromValue(values[0]).?, caller_function, caller_frame) },
        .concat => return .{ .step = try iteratorConcatHelperNext(ctx, output, global, &values, caller_function, caller_frame) },
        .take, .drop => return .{ .step = try iteratorLimitHelperNext(ctx, output, global, &values, iterator, kind, caller_function, caller_frame) },
        .map, .filter, .flatMap => return .{ .step = try iteratorMapHelperNext(ctx, output, global, &values, iterator, kind, caller_function, caller_frame) },
    }
}

noinline fn iteratorConcatHelperNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    values: *[3]core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    while (true) {
        if (try iteratorHelperInnerYield(ctx, output, global, values, caller_function, caller_frame)) |value| {
            return .{ .value = value, .done = false };
        }

        const records = objectFromValue(objectFromValue(values[0]).?.iteratorTargetSlot().* orelse return error.TypeError) orelse return error.TypeError;
        if ((objectFromValue(values[0]).?.iteratorIndexSlot().*) >= records.arrayLength() / 2) {
            iteratorHelperClear(ctx.runtime, objectFromValue(values[0]).?);
            return helper_done_step;
        }
        const item_index: u32 = @intCast((objectFromValue(values[0]).?.iteratorIndexSlot().*) * 2);
        objectFromValue(values[0]).?.iteratorIndexSlot().* += 1;
        const item = try records.getProperty(core.Atom.taggedInt(item_index));
        const method = try records.getProperty(core.Atom.taggedInt(item_index + 1));
        const inner_iterator = try call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, item, method, &.{}, caller_function, caller_frame);
        try iteratorHelperSetInnerFromIterator(ctx, output, global, objectFromValue(values[0]).?, inner_iterator, caller_function, caller_frame);
    }
}

/// `take` closes when the limit is already 0, then decrements and yields one
/// value. `drop` skips with a done-only step and clears (does not close) if a
/// skipped step is done. The yielding step is the same.
noinline fn iteratorLimitHelperNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    values: *[3]core.JSValue,
    iterator: core.JSValue,
    kind: IteratorHelperKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    const helper = objectFromValue(values[0]).?;
    const next_method = helper.iteratorNext() orelse return error.TypeError;
    if (kind == .take) {
        if (helper.iteratorIndexSlot().* == 0) {
            try iteratorHelperClose(ctx, output, global, helper, caller_function, caller_frame);
            return helper_done_step;
        }
        helper.iteratorIndexSlot().* -= 1;
        // One step: a builtin underlying iterator needs no call site.
        const step = try iteratorStepWithSyncValues(ctx, output, global, iterator, next_method, caller_function, caller_frame);
        if (step.done) {
            iteratorHelperClear(ctx.runtime, helper);
            return helper_done_step;
        }
        return .{ .value = step.value, .done = false };
    }
    var next_call = CallSite.initInternal(ctx, output, global, iterator, next_method, caller_function, caller_frame);
    next_call.activateRoots();
    defer next_call.deinit();
    switch (kind) {
        .drop => {
            while (helper.iteratorIndexSlot().* > 0) : (helper.iteratorIndexSlot().* -= 1) {
                if (try iteratorStepDoneWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame)) {
                    iteratorHelperClear(ctx.runtime, helper);
                    return helper_done_step;
                }
            }
        },
        else => unreachable,
    }
    const step = try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
    if (step.done) {
        iteratorHelperClear(ctx.runtime, helper);
        return helper_done_step;
    }
    return .{ .value = step.value, .done = false };
}

/// Value yielded by the helper's inner iterator, or null when there is no
/// inner iterator or it just finished. `createIteratorResult` stays with the
/// caller so a result-allocation failure is not an inner-step failure.
fn iteratorHelperInnerYield(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    values: *[3]core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    const helper = objectFromValue(values[0]).?;
    const inner_iterator = helper.iteratorData() orelse return null;
    const inner_next = helper.iteratorInnerNext() orelse return error.TypeError;
    const inner_step = try iteratorStepWithSyncValues(ctx, output, global, inner_iterator, inner_next, caller_function, caller_frame);
    if (inner_step.done) {
        iteratorHelperClearInner(ctx.runtime, helper);
        return null;
    }
    return inner_step.value;
}

noinline fn iteratorMapHelperNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    values: *[3]core.JSValue,
    iterator: core.JSValue,
    kind: IteratorHelperKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorStep {
    // The underlying iterator is re-read from the helper per step (below).
    _ = iterator;
    const next_method = objectFromValue(values[0]).?.iteratorNext() orelse return error.TypeError;
    if (objectFromValue(values[0]).?.iteratorCallback() == null) return error.TypeError;
    // A builtin underlying iterator steps natively, so its call site is
    // only built when a step needs a real `next` call. The callback is
    // called through the synchronous internal route with its arguments in
    // the rooted `values` window: a step usually makes one call, which does
    // not repay building and rooting a CallSite for it.
    var next_call: CallSite = undefined;
    var next_call_ready = false;
    defer if (next_call_ready) next_call.deinit();
    while (true) {
        if (kind == .flatMap) {
            // A missing inner `next` is not an inner-step failure: it returns
            // before the close. IteratorStepValue(inner) is IfAbruptCloseIterator.
            const helper = objectFromValue(values[0]).?;
            if (helper.iteratorData() != null and helper.iteratorInnerNext() == null) return error.TypeError;
            const yielded = iteratorHelperInnerYield(ctx, output, global, values, caller_function, caller_frame) catch |err| {
                iteratorHelperClearInner(ctx.runtime, objectFromValue(values[0]).?);
                return iteratorHelperCloseWithCompletionAndPropagate(ctx, output, global, objectFromValue(values[0]).?, err, caller_function, caller_frame);
            };
            if (yielded) |value| return .{ .value = value, .done = false };
        }
        const step = blk: {
            if (!next_call_ready) {
                // The underlying record is read from the rooted helper: a
                // callback may have collected since the arm began.
                const live_iterator = objectFromValue(values[0]).?.iteratorTargetSlot().* orelse return error.TypeError;
                if (try builtinIteratorStep(ctx, output, global, live_iterator, next_method)) |native_step| break :blk native_step;
                next_call = CallSite.initInternal(ctx, output, global, live_iterator, next_method, caller_function, caller_frame);
                next_call.activateRoots();
                next_call_ready = true;
            }
            break :blk try iteratorStepWithSyncCall(ctx, output, global, &next_call, caller_function, caller_frame);
        };
        if (step.done) {
            iteratorHelperClear(ctx.runtime, objectFromValue(values[0]).?);
            return helper_done_step;
        }
        const index = (objectFromValue(values[0]).?.iteratorIndexSlot().*);
        objectFromValue(values[0]).?.iteratorIndexSlot().* += 1;
        values[1] = step.value;
        values[2] = core.JSValue.number(@floatFromInt(index));
        const callback = objectFromValue(values[0]).?.iteratorCallback() orelse return error.TypeError;
        values[2] = call_runtime.callValueOrBytecodeSyncInternalOutlined(ctx, output, global, core.JSValue.undefinedValue(), callback, values[1..3], caller_function, caller_frame) catch |err| {
            return iteratorHelperCloseWithCompletionAndPropagate(ctx, output, global, objectFromValue(values[0]).?, err, caller_function, caller_frame);
        };
        if (kind == .map) return .{ .value = values[2], .done = false };
        if (kind == .flatMap) {
            // GetIteratorFlattenable is IfAbruptCloseIterator(_, iterated).
            iteratorHelperSetInner(ctx, output, global, objectFromValue(values[0]).?, values[2], caller_function, caller_frame) catch |err| {
                return iteratorHelperCloseWithCompletionAndPropagate(ctx, output, global, objectFromValue(values[0]).?, err, caller_function, caller_frame);
            };
            continue;
        }
        if (value_ops.valueTruthy(values[2])) return .{ .value = values[1], .done = false };
    }
}

const IteratorFlattenableMode = enum {
    /// flatMap: non-objects and a non-callable @@iterator are NotIterable; a
    /// non-object call result is InvalidIteratorResult.
    reject_primitives,
    /// Iterator.from: strings call @@iterator. Other non-objects are
    /// NotAnObject; a non-callable method is NotAFunction; a non-object call
    /// result is NotAnObject.
    iterate_strings,
};

fn getIteratorFlattenable(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    source: core.JSValue,
    mode: IteratorFlattenableMode,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    if (mode == .reject_primitives and objectFromValue(source) == null) return error.NotIterable;

    // Scalar `rootValues` frames are compiled out of production builds. A
    // moving collection inside the @@iterator getter must update these slots,
    // so this is a real ValueRootFrame (exact-roots runs host_quiescent).
    var values = [_]core.JSValue{ source, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    // Iterator.from's lookup passes a null caller (getIteratorMethod). flatMap
    // forwards the helper's caller into the @@iterator get.
    values[1] = if (mode == .iterate_strings)
        try call_runtime.getIteratorMethod(ctx, output, global, values[0])
    else
        try object_ops.getValueProperty(ctx, output, global, values[0], core.atom.ids.Symbol_iterator, caller_function, caller_frame);

    if (mode == .iterate_strings and values[0].isString()) {
        return try call_runtime.callValueOrBytecodeRoot(ctx, output, global, values[0], values[1], &.{}, caller_function, caller_frame);
    }
    if (mode == .iterate_strings and objectFromValue(values[0]) == null) return error.NotAnObject;
    if (values[1].is(.undefined_value) or values[1].is(.null_value)) return values[0];
    if (!call_runtime.isCallableValue(values[1])) {
        return if (mode == .reject_primitives) error.NotIterable else error.NotAFunction;
    }

    // flatMap already called through a CallSite rooted at its address.
    // Iterator.from called through callValueOrBytecodeRoot. Keep both.
    values[2] = if (mode == .reject_primitives) blk: {
        // An array (or typed array) with the intrinsic @@iterator: the
        // Array Iterator that call would return, built directly.
        if (try array_ops.builtinArrayValuesIterator(ctx, global, values[0], values[1])) |iterator| break :blk iterator;
        var iterator_call = CallSite.initInternal(ctx, output, global, values[0], values[1], caller_function, caller_frame);
        iterator_call.activateRoots();
        defer iterator_call.deinit();
        break :blk try iterator_call.call(&.{});
    } else try call_runtime.callValueOrBytecodeRoot(ctx, output, global, values[0], values[1], &.{}, caller_function, caller_frame);
    if (objectFromValue(values[2]) == null) {
        return if (mode == .reject_primitives) error.InvalidIteratorResult else error.NotAnObject;
    }
    return values[2];
}

noinline fn iteratorHelperSetInner(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    mapped: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    const iterator = try getIteratorFlattenable(ctx, output, global, mapped, .reject_primitives, caller_function, caller_frame);
    try iteratorHelperSetInnerFromIterator(ctx, output, global, helper, iterator, caller_function, caller_frame);
}

fn iteratorHelperSetInnerFromIterator(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    inner_iterator: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    _ = objectFromValue(inner_iterator) orelse return error.NotAnObject;
    var values = [_]core.JSValue{ helper.value(), inner_iterator, core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const borrowed = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &borrowed } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const next_key = core.atom.ids.next;
    values[2] = try object_ops.getValueProperty(ctx, output, global, values[1], next_key, caller_function, caller_frame);
    try objectFromValue(values[0]).?.setOptionalValueSlot(ctx.runtime, objectFromValue(values[0]).?.iteratorDataSlot(), values[1]);
    try objectFromValue(values[0]).?.setOptionalValueSlot(ctx.runtime, objectFromValue(values[0]).?.iteratorInnerNextSlot(), values[2]);
}

pub noinline fn iteratorHelperReturn(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    const helper = objectFromValue(receiver) orelse return error.IncompatibleReceiver;
    if (helper.class_id != core.class.ids.iterator_helper) return error.IncompatibleReceiver;
    const borrowed = [_]core.JSValue{global.value()};
    var values = [_]core.JSValue{ receiver, core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &borrowed } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    if (helperKind(objectFromValue(values[0]).?) == .zip or helperKind(objectFromValue(values[0]).?) == .zip_keyed) {
        return try iteratorZipHelperReturn(ctx, output, global, objectFromValue(values[0]).?, caller_function, caller_frame);
    }
    if (objectFromValue(values[0]).?.generatorExecuting()) return error.GeneratorRunning;
    if (helperState(objectFromValue(values[0]).?) == .fresh) {
        // §27.1.2.1.2: a helper that never started completes BEFORE its
        // underlying iterator closes, so a re-entrant next()/return() from
        // that close sees a finished helper. concat has opened no iterator yet.
        const helper_object = objectFromValue(values[0]).?;
        setHelperState(helper_object, .done);
        values[1] = helper_object.iteratorTargetSlot().* orelse core.JSValue.undefinedValue();
        const closes_target = helperKind(helper_object) != .concat;
        iteratorHelperClear(ctx.runtime, helper_object);
        if (closes_target and values[1].is(.object)) try iteratorClose(ctx, output, global, values[1], caller_function, caller_frame);
        return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
    }
    objectFromValue(values[0]).?.generatorExecutingSlot().* = true;
    defer objectFromValue(values[0]).?.generatorExecutingSlot().* = false;
    try iteratorHelperClose(ctx, output, global, objectFromValue(values[0]).?, caller_function, caller_frame);
    return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
}

/// Closes the helper's inner (flatMap/concat) and underlying iterators and
/// completes it. A failing inner close still closes the underlying iterator
/// (IfAbruptCloseIterator) and its error wins.
fn iteratorHelperClose(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    var values = [_]core.JSValue{helper.value()};
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    defer iteratorHelperClear(ctx.runtime, objectFromValue(values[0]).?);
    const inner_closed = iteratorHelperCloseInner(ctx, output, global, objectFromValue(values[0]).?, caller_function, caller_frame);
    if (helperKind(objectFromValue(values[0]).?) == .concat) return inner_closed;
    const iterator = (objectFromValue(values[0]).?.iteratorTargetSlot().*) orelse return inner_closed;
    inner_closed catch |err| {
        try iteratorCloseForThrow(ctx, output, global, iterator);
        return err;
    };
    try iteratorClose(ctx, output, global, iterator, caller_function, caller_frame);
}

fn iteratorHelperClear(rt: *core.JSRuntime, helper: *core.Object) void {
    iteratorHelperClearInner(rt, helper);
    helper.clearOptionalValueSlot(rt, helper.iteratorTargetSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorNextSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorCallbackSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorZipNextsSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorZipPadsSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorZipKeysSlot());
}

fn iteratorHelperCloseInner(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    helper: *core.Object,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !void {
    var values = [_]core.JSValue{helper.value()};
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const inner_iterator = objectFromValue(values[0]).?.iteratorData() orelse return;
    defer iteratorHelperClearInner(ctx.runtime, objectFromValue(values[0]).?);
    try iteratorClose(ctx, output, global, inner_iterator, caller_function, caller_frame);
}

fn iteratorHelperClearInner(rt: *core.JSRuntime, helper: *core.Object) void {
    helper.clearOptionalValueSlot(rt, helper.iteratorDataSlot());
    helper.clearOptionalValueSlot(rt, helper.iteratorInnerNextSlot());
}

fn testIteratorGetValuePropertyOptional(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    value: core.JSValue,
    key: core.Atom,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    _ = ctx;
    _ = output;
    _ = global;
    _ = caller_function;
    _ = caller_frame;
    const object = try property_ops.expectObject(value);
    return try object.getProperty(key);
}

/// GetIterator(obj, sync) (ES §7.4.3): always calls `@@iterator`.
pub fn getIterator(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    source_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorRecord {
    var values = [_]core.JSValue{ source_value, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    values[1] = try call_runtime.getIteratorMethod(ctx, output, global, values[0]);
    if (!call_runtime.isCallableValue(values[1])) return throwIteratorTypeError(ctx, global, "value is not iterable");
    values[2] = try callIteratorMethod(ctx, output, global, values[0], values[1], caller_function, caller_frame);
    return getIteratorDirect(ctx, output, global, values[2], caller_function, caller_frame);
}

/// GetIteratorDirect (ES §7.4.2): the object itself with its `next`, read once.
pub fn getIteratorDirect(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorRecord {
    if (!iterator_value.is(.object)) return throwIteratorTypeError(ctx, global, "iterator must return an object");
    var values = [_]core.JSValue{iterator_value};
    var slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const next = try object_ops.getValueProperty(ctx, output, global, values[0], core.atom.ids.next, caller_function, caller_frame);
    return .{ .iterator = values[0], .next = next };
}

fn throwIteratorTypeError(ctx: *core.JSContext, global: *core.Object, message: []const u8) HostError {
    _ = try exception_ops.throwTypeErrorMessage(ctx, global, message);
    unreachable;
}

/// IteratorNext (ES §7.4.4): call the record's `next` and require an object.
fn iteratorRecordNext(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    record: IteratorRecord,
    args: []const core.JSValue,
) !core.JSValue {
    if (!call_runtime.isCallableValue(record.next)) return throwIteratorTypeError(ctx, global, "not a function");
    const result = try call_runtime.callValueOrBytecodeRoot(ctx, output, global, record.iterator, record.next, args, null, null);
    if (!result.is(.object)) return throwIteratorTypeError(ctx, global, "iterator must return an object");
    return result;
}

/// IteratorStepValue (ES §7.4.8). Failures in `next`, `done`, or `value`
/// propagate without closing the iterator.
pub fn iteratorStepValue(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    record: IteratorRecord,
) !IteratorStep {
    var values = [_]core.JSValue{ record.iterator, record.next, core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    // IteratorStep reads `done` and `value` off whatever object `next()`
    // returned. There is no class-based dispatch here: a Promise is an
    // ordinary object to the SYNCHRONOUS protocol (unwrapping one would
    // observe its internal state outside the job queue), and a RegExp is too.
    // A native loop over a native iterator never reaches a VM poll.
    try exception_ops.pollNativeLoop(ctx, global);
    if (try builtinIteratorStep(ctx, output, global, values[0], values[1])) |step| return step;
    values[2] = try iteratorRecordNext(ctx, output, global, .{ .iterator = values[0], .next = values[1] }, &.{});
    const done_key = core.atom.ids.done;
    const done = try object_ops.getValueProperty(ctx, output, global, values[2], done_key, null, null);
    if (value_ops.isTruthy(done)) return .{ .value = core.JSValue.undefinedValue(), .done = true };
    const value_key = core.atom.ids.value;
    return .{ .value = try object_ops.getValueProperty(ctx, output, global, values[2], value_key, null, null), .done = false };
}

/// IteratorToList (ES §7.4.13): every value into a fresh Array. A failing
/// step propagates without closing the iterator.
pub fn iteratorToList(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    record: IteratorRecord,
) !core.JSValue {
    var values = [_]core.JSValue{ record.iterator, record.next, core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    values[2] = (try core.Object.createArray(ctx.runtime, array_ops.arrayPrototypeFromGlobal(ctx.runtime, global))).value();
    var index: u32 = 0;
    while (true) : (index += 1) {
        const step = try iteratorStepValue(ctx, output, global, .{ .iterator = values[0], .next = values[1] });
        if (step.done) break;
        try objectFromValue(values[2]).?.defineOwnProperty(ctx.runtime, core.Atom.taggedInt(index), core.Descriptor.data(step.value, .all));
    }
    objectFromValue(values[2]).?.setArrayLength(index);
    return values[2];
}

fn iteratorCallForNativeRecord(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    id: u32,
    args: []const core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    const IteratorIntrinsic = method_ids.iterator.IntrinsicMethod;
    switch (id) {
        @intFromEnum(IteratorIntrinsic.array_iterator_next) => return try arrayIteratorNext(ctx, output, global, receiver),
        @intFromEnum(IteratorIntrinsic.generator_next) => return try call_runtime.generatorNext(ctx, output, global, receiver, args),
        @intFromEnum(IteratorIntrinsic.generator_return) => return try call_runtime.generatorReturn(ctx, output, global, receiver, args),
        @intFromEnum(IteratorIntrinsic.generator_throw) => return try call_runtime.generatorThrow(ctx, output, global, receiver, args),
        @intFromEnum(IteratorIntrinsic.regexp_string_iterator_next) => return (try string_ops.regExpStringIteratorNext(ctx, output, global, receiver, caller_function, caller_frame)) orelse
            try exception_ops.throwTypeErrorMessage(ctx, global, "next called on incompatible receiver"),
        @intFromEnum(IteratorIntrinsic.iterator_helper_next) => return try iteratorHelperNext(ctx, output, global, receiver, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.iterator_helper_return) => return try iteratorHelperReturn(ctx, output, global, receiver, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.wrap_for_valid_iterator_next) => return try iteratorWrapMethodCall(ctx, output, global, receiver, .next, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.wrap_for_valid_iterator_return) => return try iteratorWrapMethodCall(ctx, output, global, receiver, .return_, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.async_from_sync_iterator_next) => return try promise_ops.asyncFromSyncIteratorMethodCall(ctx, output, global, receiver, .next, args, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.async_from_sync_iterator_return) => return try promise_ops.asyncFromSyncIteratorMethodCall(ctx, output, global, receiver, .return_, args, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.async_from_sync_iterator_throw) => return try promise_ops.asyncFromSyncIteratorMethodCall(ctx, output, global, receiver, .throw, args, caller_function, caller_frame),
        @intFromEnum(IteratorIntrinsic.async_generator_next) => return try promise_ops.asyncGeneratorMethodCall(ctx, output, global, receiver, args, .next),
        @intFromEnum(IteratorIntrinsic.async_generator_return) => return try promise_ops.asyncGeneratorMethodCall(ctx, output, global, receiver, args, .return_),
        @intFromEnum(IteratorIntrinsic.async_generator_throw) => return try promise_ops.asyncGeneratorMethodCall(ctx, output, global, receiver, args, .throw),
        @intFromEnum(IteratorIntrinsic.iterator), @intFromEnum(IteratorIntrinsic.async_iterator) => return receiver,
        @intFromEnum(IteratorIntrinsic.async_iterator_async_dispose) => return try disposable_ops.asyncIteratorAsyncDispose(ctx, output, global, receiver, caller_function, caller_frame),
        else => {},
    }
    switch (id) {
        @intFromEnum(method_ids.iterator.AccessorMethod.constructor_getter),
        @intFromEnum(method_ids.iterator.AccessorMethod.constructor_setter),
        @intFromEnum(method_ids.iterator.AccessorMethod.to_string_tag_getter),
        @intFromEnum(method_ids.iterator.AccessorMethod.to_string_tag_setter),
        => return @as(?core.JSValue, try iteratorPrototypeAccessor(ctx, output, global, receiver, args, id, caller_function, caller_frame)),
        else => {},
    }
    if (try iteratorStaticCall(ctx, output, global, args, id, caller_function, caller_frame)) |value| return value;
    return iteratorPrototypeMethodCall(ctx, output, global, receiver, args, id, caller_function, caller_frame);
}

noinline fn iteratorStaticCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    args: []const core.JSValue,
    method_id: u32,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !?core.JSValue {
    return switch (method_id) {
        @intFromEnum(method_ids.iterator.StaticMethod.from) => try iteratorFromCall(ctx, output, global, args, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.StaticMethod.concat) => try iteratorConcatCall(ctx, output, global, args, array_ops.arrayPrototypeFromGlobal, call_runtime.getIteratorMethod, call_runtime.isCallableValue),
        @intFromEnum(method_ids.iterator.StaticMethod.zip) => try iteratorZipCall(ctx, output, global, args, false, caller_function, caller_frame),
        @intFromEnum(method_ids.iterator.StaticMethod.zip_keyed) => try iteratorZipCall(ctx, output, global, args, true, caller_function, caller_frame),
        else => null,
    };
}

fn iteratorFromSourceForIteratorFrom(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    source: core.JSValue,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !IteratorFromResult {
    var values = [_]core.JSValue{ source, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);

    // ES Iterator.from: GetIteratorFlattenable(source, iterate-string-primitives),
    // then GetIteratorDirect (the `next` read below), then
    // OrdinaryHasInstance(%Iterator%, the resolved iterator).
    values[2] = try getIteratorFlattenable(ctx, output, global, values[0], .iterate_strings, caller_function, caller_frame);
    values[3] = try object_ops.getValueProperty(ctx, output, global, values[2], core.atom.ids.next, caller_function, caller_frame);
    const wrap = !try object_ops.iteratorIsOnIteratorPrototypeChain(ctx, output, global, values[2], caller_function, caller_frame);
    return .{ .iterator = values[2], .next_method = values[3], .wrap = wrap };
}

const IteratorWrapKind = enum { next, return_ };

/// Shared body of the Iterator.from wrapper's `next` / `return` methods;
/// `kind` selects the cached `next` method vs the missing-`return` result.
/// `iteratorCallForNativeRecord` calls it directly with the record's `kind`.
pub noinline fn iteratorWrapMethodCall(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    receiver: core.JSValue,
    kind: IteratorWrapKind,
    caller_function: ?*const bytecode.FunctionBytecode,
    caller_frame: ?*frame_mod.Frame,
) !core.JSValue {
    var values = [_]core.JSValue{ receiver, core.JSValue.undefinedValue(), core.JSValue.undefinedValue() };
    var slots: []core.JSValue = &values;
    const globals = [_]core.JSValue{global.value()};
    const slices = [_]core.runtime.ValueRootSlice{ .{ .mutable = &slots }, .{ .borrowed = &globals } };
    var roots = core.runtime.ValueRootFrame{ .slices = &slices };
    roots.activate(ctx.runtime);
    defer roots.deactivate(ctx.runtime);
    const wrapper = object_ops.objectFromValue(values[0]) orelse return error.IncompatibleReceiver;
    if (wrapper.class_id != core.class.ids.iterator_wrap) return error.IncompatibleReceiver;
    values[1] = (wrapper.iteratorTargetSlot().*) orelse return error.IncompatibleReceiver;
    values[2] = switch (kind) {
        // The Iterator Record's [[NextMethod]], captured at wrap time
        // (wrapIteratorFromIterator always stores it).
        .next => wrapper.iteratorNext() orelse return error.IncompatibleReceiver,
        .return_ => blk: {
            const return_key = core.atom.ids.return_;
            const return_method = try object_ops.getValueProperty(ctx, output, global, values[1], return_key, caller_function, caller_frame);
            if (return_method.is(.undefined_value) or return_method.is(.null_value)) {
                return try createIteratorResult(ctx.runtime, global, core.JSValue.undefinedValue(), true);
            }
            if (!call_runtime.isCallableValue(return_method)) return error.NotAFunction;
            break :blk return_method;
        },
    };
    // §27.1.3.2.1.1: the wrapper returns the underlying result as is.
    return try call_runtime.callValueOrBytecodeRoot(ctx, output, global, values[1], values[2], &.{}, caller_function, caller_frame);
}

/// The single owner of ES `CreateIterResultObject` (7.4.14). `value` stays a
/// borrow: the installed slot takes its own reference.
///
/// `global` is optional because the bare-runtime iterator paths have no realm
/// to resolve `%Object.prototype%` from. Passing null yields a null-prototype
/// result, which is a deviation — spelled out at those call sites rather than
/// reached by accident. Four hand-written copies of this operation used to
/// exist; two of them (Map/Set and String iterators) shipped null-prototype
/// results for years, so `.hasOwnProperty` on an iterator result threw.
pub noinline fn createIteratorResult(rt: *core.JSRuntime, global: ?*core.Object, value: core.JSValue, done: bool) !core.JSValue {
    if (global) |realm| {
        if (try iteratorResultShape(rt, realm)) |shape_ref| {
            // The object a literal `{ value, done }` would end with, built in
            // one step: same prototype, same hashed shape, same C_W_E slots.
            var rooted = [_]core.JSValue{value};
            const slots: []core.JSValue = &rooted;
            const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
            var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
            root_frame.activate(rt);
            defer root_frame.deactivate(rt);
            const object = try core.Object.createPlainObjectSlots2FromShape(rt, shape_ref, core.JSValue.undefinedValue(), core.JSValue.boolean(done));
            object.propertyEntry(0).slot.data = rooted[0];
            rt.gc.generationalBarrierValue(object.gcHeader(), rooted[0]);
            return object.value();
        }
    }
    var values = [_]core.JSValue{ if (global) |realm| realm.value() else core.JSValue.undefinedValue(), value, core.JSValue.undefinedValue() };
    const slots: []core.JSValue = &values;
    const slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &slots }};
    var root_frame = core.runtime.ValueRootFrame{ .slices = &slices };
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    // QuickJS's js_create_iterator_result uses an ordinary object followed by
    // the `value` and `done` transitions; iterator results are not one of the
    // five initial Shapes owned by JSContext.
    values[2] = (try core.Object.createPlainObjectInline(
        rt,
        if (core.value_semantics.objectFromValue(values[0])) |realm| object_ops.objectPrototypeFromGlobal(rt, realm) else null,
        core.Object.inline_capacity_narrow,
    )).value();
    // The same two appends an object literal `{ value, done }` performs:
    // predefined atoms, plain C_W_E data slots, transition-cache hits.
    try core.value_semantics.objectFromValue(values[2]).?.definePlainDataPropertyKnownFast(rt, core.atom.ids.value, values[1]);
    try core.value_semantics.objectFromValue(values[2]).?.definePlainDataPropertyKnownFast(rt, core.atom.ids.done, core.JSValue.boolean(done));
    return values[2];
}

/// The realm's `{ value, done }` result shape, looked up once and cached on
/// the realm. Null when the realm has no `%Object.prototype%` yet, which the
/// caller answers with the ordinary two-append construction.
inline fn iteratorResultShape(rt: *core.JSRuntime, realm: *core.Object) !?*core.Shape {
    const ctx = rt.contexts.forGlobal(realm, .include_constructing) orelse return null;
    if (ctx.iterator_result_shape) |cached| return cached;
    return cacheIteratorResultShape(rt, ctx, realm);
}

noinline fn cacheIteratorResultShape(rt: *core.JSRuntime, ctx: *core.JSContext, realm: *core.Object) !?*core.Shape {
    const prototype = object_ops.objectPrototypeFromGlobal(rt, realm) orelse return null;
    const data_all = core.property.Flags.data(.all).bits();
    const properties = [_]core.shape.InitialProperty{
        .{ .atom_id = core.atom.ids.value, .flags = data_all },
        .{ .atom_id = core.atom.ids.done, .flags = data_all },
    };
    const shape_ref = try rt.shapes.sharedShapeWithProperties(rt, prototype, &properties, 0);
    // The realm is a holder from here on: any object mutating its own copy
    // of this layout must clone first.
    shape_ref.markShared();
    ctx.iterator_result_shape = shape_ref;
    if (ctx.header.metaConst().alloc_info.heap_accounted) rt.gc.generationalBarrier(&ctx.header, &shape_ref.header);
    return shape_ref;
}

/// IteratorClose (ES §7.4.11) for a THROW completion: the pending exception
/// survives, and a JavaScript failure of `return()` is discarded. An
/// uncatchable interruption or a close-phase `OutOfMemory` is returned
/// instead, so the caller unwinds with that engine failure.
pub fn iteratorCloseForThrow(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    iterator_value: core.JSValue,
) error{ Interrupted, OutOfMemory }!void {
    if (ctx.exceptionIsUncatchable()) return;
    const original_oom = ctx.exceptionIsOutOfMemory();
    var completion = IteratorCloseCompletion.initThrow(ctx, if (original_oom) error.OutOfMemory else error.JSException);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    iteratorCloseIntoCompletion(ctx, output, global, &completion, iterator_value, null, null);
    if (ctx.exceptionIsUncatchable()) return error.Interrupted;
    if (closeIntroducedOutOfMemory(&completion, original_oom)) {
        completion.restore(ctx);
        return error.OutOfMemory;
    }
    completion.restore(ctx);
}

test "for-of throw completion keeps the original error when return throws" {
    const eval_entry = @import("eval_entry.zig");
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const value = try eval_entry.eval(ctx,
        \\let thrown = "none";
        \\let broken = "none";
        \\const it = {
        \\  [Symbol.iterator]() { return this; },
        \\  next() { return { value: 1, done: false }; },
        \\  return() { throw new Error("close"); },
        \\};
        \\try { for (const _ of it) throw new Error("body"); }
        \\catch (e) { thrown = e.message; }
        \\try { for (const _ of it) break; }
        \\catch (e) { broken = e.message; }
        \\thrown + "|" + broken
    , .{});
    var text = std.ArrayList(u8).empty;
    defer text.deinit(rt.nativeAllocator());
    try value_ops.appendRawString(rt, &text, value);
    try std.testing.expectEqualStrings("body|close", text.items);
}

test "iterator close OOM overrides a pending throw completion" {
    const Probe = struct {
        fn thunk(ctx: *core.JSContext, _: core.JSValue, _: [*]const core.JSValue, _: u32, _: *const core.NativeEntry, _: ?*core.Object) callconv(.c) core.JSValue {
            return @import("builtin_dispatch.zig").embedderErrorToValue(ctx, error.OutOfMemory);
        }
    };
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const ctx = try core.JSContext.create(rt, .{});
    defer ctx.destroy();
    const global = try @import("zjs_vm.zig").contextGlobal(ctx);
    const iterator = try core.Object.createPlainObject(rt, null);
    const method = try core.function.nativeFunction(ctx, "oomReturn", 0);
    const entry = try rt.allocNativeEntry(.{ .target = core.NativeEntry.code(&Probe.thunk), .kind = .managed, .state = null });
    objectFromValue(method).?.installNativeEntry(entry);
    try iterator.defineOwnProperty(rt, core.atom.ids.return_, core.Descriptor.data(method, .all));
    try std.testing.expectError(error.TypeError, exception_ops.throwTypeErrorMessage(ctx, global, "body"));
    const err = iteratorCloseWithCompletionAndPropagate(ctx, null, global, iterator.value(), error.JSException, null, null);
    try std.testing.expectEqual(error.OutOfMemory, err);
    try std.testing.expect(ctx.exceptionIsOutOfMemory());
}

test "createIteratorResult roots direct function bytecode value while creating result" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const symbol_atom = try rt.atoms.newValueSymbol("gc-closure-iterator-result-bytecode-symbol");
    const fb = try bytecode.FunctionBytecode.createPublishedFixture(rt, .{ .cpool_count = 1 }, &.{try rt.symbolValue(symbol_atom)});

    const result_value = core.JSValue.functionBytecode(&fb.header);

    const old_threshold = rt.gcThreshold();
    rt.setGCThreshold(0);
    defer rt.setGCThreshold(old_threshold);

    const iterator_result_value = try createIteratorResult(rt, null, result_value, false);
    const iterator_result = try core.value_semantics.expectObject(iterator_result_value);

    try std.testing.expect(rt.atoms.name(symbol_atom) != null);
    const value_atom = try rt.internAtom("value");
    {
        const stored = try iterator_result.getProperty(value_atom);
        try std.testing.expect(stored.same(result_value));
    }

    _ = try rt.collectForTest();
    try std.testing.expect(rt.atoms.name(symbol_atom) == null);
}

// ----- Iterator payload slots -----
// Typed views over the three small integer slots of an iterator payload
// (`kind`, `zip_mode`, `helper_state`). The payload stores bare bytes because
// every iterator class shares one payload struct; what a byte means depends
// on the class, and these accessors are the only place that knowledge lives.
const Object = core.Object;
const ArrayIteratorKind = enum(u8) {
    key = 1,
    value = 2,
    key_value = 3,
};
pub const CollectionIteratorKind = enum(u8) {
    key = 1,
    value = 2,
    key_value = 3,
};
const IteratorHelperKind = enum(u8) {
    map = 1,
    filter = 2,
    take = 3,
    drop = 4,
    flatMap = 5,
    concat = 6,
    zip = 7,
    zip_keyed = 8,
};
const IteratorZipMode = enum(u8) {
    shortest = 0,
    longest = 1,
    strict = 2,
};
const HelperState = enum(u8) {
    /// Created, no `next` yet.
    fresh = 0,
    /// Last `next` produced a result.
    yielded = 1,
    /// A `next`/`return` is executing (re-entry is a TypeError).
    running = 2,
    /// Closed, every further `next` reports done.
    done = 3,
};
const RegExpStringIteratorFlags = packed struct(u8) {
    global: bool = false,
    unicode: bool = false,
    _reserved: u6 = 0,
};
pub fn arrayIteratorKind(iterator: *const Object) ArrayIteratorKind {
    return @enumFromInt(iterator.iteratorKind());
}

pub fn collectionIteratorKind(iterator: *const Object) ?CollectionIteratorKind {
    return std.enums.fromInt(CollectionIteratorKind, iterator.iteratorKind());
}

pub fn setCollectionIteratorKind(iterator: *Object, kind: CollectionIteratorKind) void {
    iterator.iteratorKindSlot().* = @intFromEnum(kind);
}

fn helperKind(helper: *const Object) IteratorHelperKind {
    return @enumFromInt(helper.iteratorKind());
}

fn setHelperKind(helper: *Object, kind: IteratorHelperKind) void {
    helper.iteratorKindSlot().* = @intFromEnum(kind);
}

fn zipMode(helper: *const Object) IteratorZipMode {
    return @enumFromInt(helper.iteratorZipMode());
}

fn setZipMode(helper: *Object, mode: IteratorZipMode) void {
    helper.iteratorZipModeSlot().* = @intFromEnum(mode);
}

fn helperState(helper: *const Object) HelperState {
    return @enumFromInt(helper.iteratorHelperState());
}

fn setHelperState(helper: *Object, state: HelperState) void {
    helper.iteratorHelperStateSlot().* = @intFromEnum(state);
}

pub fn regExpStringIteratorFlags(iterator: *const Object) RegExpStringIteratorFlags {
    return @bitCast(iterator.iteratorKind());
}

pub fn setRegExpStringIteratorFlags(iterator: *Object, flags: RegExpStringIteratorFlags) void {
    iterator.iteratorKindSlot().* = @bitCast(flags);
}

// ----- Iterator builtin records -----
// Iterator builtin declaration table and native-record dispatch seam.
//
// Domain-local ids cover Iterator statics, helpers, accessors, disposal, and
// intrinsic iterator/generator methods. Algorithms and iterator-close
// ownership live in this file with the registry identity, which forwards the
// active realm/caller context.
const builtin_dispatch = @import("builtin_dispatch.zig");
pub const AccessorMethod = core.host_function.builtin_method_ids.iterator.AccessorMethod;
pub const StaticMethod = core.host_function.builtin_method_ids.iterator.StaticMethod;
pub const PrototypeMethod = core.host_function.builtin_method_ids.iterator.PrototypeMethod;
pub const IntrinsicMethod = core.host_function.builtin_method_ids.iterator.IntrinsicMethod;
pub fn staticMethodId(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "from")) return @intFromEnum(StaticMethod.from);
    if (std.mem.eql(u8, name, "concat")) return @intFromEnum(StaticMethod.concat);
    if (std.mem.eql(u8, name, "zip")) return @intFromEnum(StaticMethod.zip);
    if (std.mem.eql(u8, name, "zipKeyed")) return @intFromEnum(StaticMethod.zip_keyed);
    return null;
}

pub fn prototypeMethodId(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "toArray")) return @intFromEnum(PrototypeMethod.to_array);
    if (std.mem.eql(u8, name, "every")) return @intFromEnum(PrototypeMethod.every);
    if (std.mem.eql(u8, name, "find")) return @intFromEnum(PrototypeMethod.find);
    if (std.mem.eql(u8, name, "forEach")) return @intFromEnum(PrototypeMethod.for_each);
    if (std.mem.eql(u8, name, "reduce")) return @intFromEnum(PrototypeMethod.reduce);
    if (std.mem.eql(u8, name, "some")) return @intFromEnum(PrototypeMethod.some);
    if (std.mem.eql(u8, name, "map")) return @intFromEnum(PrototypeMethod.map);
    if (std.mem.eql(u8, name, "filter")) return @intFromEnum(PrototypeMethod.filter);
    if (std.mem.eql(u8, name, "take")) return @intFromEnum(PrototypeMethod.take);
    if (std.mem.eql(u8, name, "drop")) return @intFromEnum(PrototypeMethod.drop);
    if (std.mem.eql(u8, name, "flatMap")) return @intFromEnum(PrototypeMethod.flat_map);
    return null;
}

/// Declaration + dispatch table for the `.iterator` native-builtin domain
/// (QuickJS js_iterator_proto_funcs / js_iterator_funcs analogue). One shared
/// record handler `iteratorCallNative` switches on the per-record `magic`
/// (== domain-local id) and forwards to the iterator-helper VM ops, which stay
/// in exec because they interleave with the iterator protocol (next/close) and
/// the static helpers reach the for-of machinery. Standard-global bootstrap
/// resolves names through its iterator static/prototype method lists plus the
/// accessor/dispose enum ids; this table is consumed by the record-dispatch
/// path (`internal_builtins.table`).
pub const internal_entries = iteratorEntries: {
    const Entry = core.host_function.InternalEntry;
    break :iteratorEntries [_]Entry{
        iteratorEntry("get constructor", 0, @intFromEnum(AccessorMethod.constructor_getter)),
        iteratorEntry("set constructor", 1, @intFromEnum(AccessorMethod.constructor_setter)),
        iteratorEntry("get [Symbol.toStringTag]", 0, @intFromEnum(AccessorMethod.to_string_tag_getter)),
        iteratorEntry("set [Symbol.toStringTag]", 1, @intFromEnum(AccessorMethod.to_string_tag_setter)),
        iteratorEntry("from", 1, @intFromEnum(StaticMethod.from)),
        iteratorEntry("concat", 0, @intFromEnum(StaticMethod.concat)),
        iteratorEntry("zip", 1, @intFromEnum(StaticMethod.zip)),
        iteratorEntry("zipKeyed", 1, @intFromEnum(StaticMethod.zip_keyed)),
        iteratorEntry("toArray", 0, @intFromEnum(PrototypeMethod.to_array)),
        iteratorEntry("every", 1, @intFromEnum(PrototypeMethod.every)),
        iteratorEntry("find", 1, @intFromEnum(PrototypeMethod.find)),
        iteratorEntry("forEach", 1, @intFromEnum(PrototypeMethod.for_each)),
        iteratorEntry("reduce", 1, @intFromEnum(PrototypeMethod.reduce)),
        iteratorEntry("some", 1, @intFromEnum(PrototypeMethod.some)),
        iteratorEntry("map", 1, @intFromEnum(PrototypeMethod.map)),
        iteratorEntry("filter", 1, @intFromEnum(PrototypeMethod.filter)),
        iteratorEntry("take", 1, @intFromEnum(PrototypeMethod.take)),
        iteratorEntry("drop", 1, @intFromEnum(PrototypeMethod.drop)),
        iteratorEntry("flatMap", 1, @intFromEnum(PrototypeMethod.flat_map)),
        iteratorEntry("[Symbol.dispose]", 0, @intFromEnum(PrototypeMethod.dispose)),
        iteratorEntry("Array Iterator.next", 0, @intFromEnum(IntrinsicMethod.array_iterator_next)),
        iteratorEntry("Generator.next", 1, @intFromEnum(IntrinsicMethod.generator_next)),
        iteratorEntry("Generator.return", 1, @intFromEnum(IntrinsicMethod.generator_return)),
        iteratorEntry("Generator.throw", 1, @intFromEnum(IntrinsicMethod.generator_throw)),
        iteratorEntry("RegExp String Iterator.next", 0, @intFromEnum(IntrinsicMethod.regexp_string_iterator_next)),
        iteratorEntry("Iterator Helper.next", 0, @intFromEnum(IntrinsicMethod.iterator_helper_next)),
        iteratorEntry("Iterator Helper.return", 0, @intFromEnum(IntrinsicMethod.iterator_helper_return)),
        iteratorEntry("WrapForValidIterator.next", 0, @intFromEnum(IntrinsicMethod.wrap_for_valid_iterator_next)),
        iteratorEntry("WrapForValidIterator.return", 0, @intFromEnum(IntrinsicMethod.wrap_for_valid_iterator_return)),
        iteratorEntry("AsyncFromSyncIterator.next", 0, @intFromEnum(IntrinsicMethod.async_from_sync_iterator_next)),
        iteratorEntry("AsyncFromSyncIterator.return", 0, @intFromEnum(IntrinsicMethod.async_from_sync_iterator_return)),
        iteratorEntry("AsyncFromSyncIterator.throw", 0, @intFromEnum(IntrinsicMethod.async_from_sync_iterator_throw)),
        iteratorEntry("AsyncGenerator.next", 1, @intFromEnum(IntrinsicMethod.async_generator_next)),
        iteratorEntry("AsyncGenerator.return", 1, @intFromEnum(IntrinsicMethod.async_generator_return)),
        iteratorEntry("AsyncGenerator.throw", 1, @intFromEnum(IntrinsicMethod.async_generator_throw)),
        iteratorEntry("[Symbol.iterator]", 0, @intFromEnum(IntrinsicMethod.iterator)),
        iteratorEntry("[Symbol.asyncIterator]", 0, @intFromEnum(IntrinsicMethod.async_iterator)),
        iteratorEntry("[Symbol.asyncDispose]", 0, @intFromEnum(IntrinsicMethod.async_iterator_async_dispose)),
    };
};
fn iteratorEntry(comptime name: []const u8, comptime length: u8, comptime id: u32) core.host_function.InternalEntry {
    return .{
        .name = name,
        .length = length,
        .id = id,
        .magic = @intCast(id),
        .cproto = .generic_magic,
        .native_function = builtin_dispatch.genericMagicFunction(&iteratorCallNative),
        .managed = &iteratorDirect,
    };
}

/// Environment-free body for the `.iterator` records (generator and
/// iterator `next`/`return`/`throw`, helpers, wrappers): the realm global and
/// caller view come straight from the call, as for the Promise records. A
/// call without a function object keeps the record handler.
noinline fn iteratorDirect(
    ctx: *core.JSContext,
    this_value: core.JSValue,
    argv: [*]const core.JSValue,
    argc: u32,
    entry: *const core.NativeEntry,
    func_obj: ?*core.Object,
) callconv(.c) core.JSValue {
    const args = argv[0..argc];
    if (func_obj == null) return builtin_dispatch.hostResultToValue(ctx, iteratorCallNative(ctx, this_value, args, entry.magic));
    const global = ctx.global orelse return builtin_dispatch.hostErrorToValue(ctx, null, error.InvalidBuiltinRegistry);
    const view = builtin_dispatch.vmCallerView(ctx);
    const id: u32 = @intCast(entry.magic);
    const result: HostError!core.JSValue = if (iteratorCallForNativeRecord(ctx, view.output, global, this_value, id, args, view.caller_function, view.caller_frame)) |maybe|
        maybe orelse error.TypeError
    else |err|
        err;
    return builtin_dispatch.hostResultToValue(ctx, result);
}

/// Shared record handler for the `.iterator` domain: it resolves the active
/// realm global and forwards to `iteratorCallForNativeRecord`, which
/// dispatches the accessors, static helpers, and prototype helper methods. A
/// null result means the id resolved to no handler, which only happens for a
/// corrupt id, so it surfaces as a TypeError.
fn iteratorCallNative(
    native_ctx: *core.JSContext,
    native_this: core.JSValue,
    native_args: []const core.JSValue,
    native_magic: i32,
) HostError!core.JSValue {
    const host_call = builtin_dispatch.nativeCall(native_ctx, native_this, native_args, native_magic) orelse return error.TypeError;
    const realm = try builtin_dispatch.callableRealm(host_call);
    const ctx = realm.realm;
    const id: u32 = host_call.magic;
    const caller_function = builtin_dispatch.callerBytecode(host_call);
    const caller_frame = builtin_dispatch.callerFrame(host_call);
    if (try iteratorCallForNativeRecord(ctx, host_call.output, realm.global, host_call.this_value, id, host_call.args, caller_function, caller_frame)) |value| return value;
    return error.TypeError;
}

test "intrinsic iterator next methods have dedicated native records" {
    const testing = std.testing;
    const expected_ids = [_]u32{
        @intFromEnum(IntrinsicMethod.array_iterator_next),
        @intFromEnum(IntrinsicMethod.generator_next),
        @intFromEnum(IntrinsicMethod.generator_return),
        @intFromEnum(IntrinsicMethod.generator_throw),
    };
    for (expected_ids) |expected_id| {
        var handler: ?core.host_function.NativeFunctionPtr = null;
        for (internal_entries) |entry| {
            if (entry.id == expected_id) handler = entry.native_function;
        }
        try testing.expect(handler != null);
        const native = handler.?;
        try testing.expectEqual(core.host_function.NativeCProto.generic_magic, std.meta.activeTag(native));
        try testing.expect(native.generic_magic == &iteratorCallNative);
    }
}

// ----- for-in / for-of -----
// for-in/for-of iterator records, pending-error iterator close paths and VM iterator helpers.
const objectRestOwnKeys = object_ops.objectRestOwnKeys;
const primitiveObjectForAccess = object_ops.primitiveObjectForAccess;
const proxyAwareOwnPropertyDescriptor = object_ops.proxyAwareOwnPropertyDescriptor;
fn forInIsArraySlot(iterator: *core.Object) *u8 {
    return iterator.iteratorZipModeSlot();
}

/// qjs `it->in_prototype_chain` (JSForInIterator).
fn forInInProtoChainSlot(iterator: *core.Object) *u8 {
    return iterator.iteratorHelperStateSlot();
}

/// Mirrors qjs build_for_in_iterator: snapshot ONLY the root
/// object's own string keys (JS_GPN_STRING_MASK | JS_GPN_SET_ENUM); the
/// prototype chain is walked LAZILY by forInNext (js_for_in_next
/// quickjs.c), one prototype at a time.
fn createForInIterator(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object_value: core.JSValue,
) !core.JSValue {
    const rt = ctx.runtime;

    var iterator_val = core.JSValue.undefinedValue();
    var source_val = core.JSValue.undefinedValue();
    var root_frame = core.runtime.rootValues(.{ &iterator_val, &source_val });
    root_frame.activate(rt);
    defer root_frame.deactivate(rt);

    const iterator = try core.Object.createIteratorShell(rt, core.class.ids.for_in_iterator, null);
    errdefer core.Object.destroyFromHeader(rt, iterator.gcHeader());
    iterator_val = iterator.value();

    // it->is_array = FALSE; it->obj = obj; it->idx = 0; it->tab_atom = NULL;
    // it->atom_count = 0; it->in_prototype_chain = FALSE
    iterator.iteratorKindSlot().* = for_in_iterator_kind;
    iterator.iteratorIndexSlot().* = 0;
    iterator.setIteratorLength(0);
    forInIsArraySlot(iterator).* = 0;
    forInInProtoChainSlot(iterator).* = 0;

    // null/undefined: it->obj stays null and the first next() reports done
    if (object_value.is(.null_value) or object_value.is(.undefined_value)) return iterator.value();

    // JS_ToObjectFree for primitives.
    source_val = if (object_value.is(.object)) object_value else try primitiveObjectForAccess(rt, global, object_value);
    const source = try property_ops.expectObject(source_val);
    try iterator.setOptionalValueSlot(rt, iterator.iteratorTargetSlot(), source_val);

    if (forInFastArrayCount(rt, source)) |count| {
        // A fast array stores only its element count; the index keys are
        // generated on the fly.
        forInIsArraySlot(iterator).* = 1;
        iterator.setIteratorLength(count);
    } else {
        // normal_case.
        const keys = try forInSnapshotOwnStringKeys(ctx, output, global, source, iterator);
        iterator.setIteratorAtomKeys(rt, keys);
        iterator.setIteratorLength(std.math.cast(u32, keys.len) orelse return error.OutOfMemory);
    }
    return iterator.value();
}

/// The `p->fast_array` branch of build_for_in_iterator:
/// a fast array (zjs dense array / typed array) with no enumerable shape
/// props stores only the element count. Returns null for the normal case.
fn forInFastArrayCount(rt: *core.JSRuntime, source: *core.Object) ?u32 {
    if (core.typed_array.isTypedArrayObject(source)) {
        // "check that there are no enumerable normal fields".
        for (source.shapeProps()) |prop| {
            const prop_flags = core.property.Flags.fromBits(prop.flags);
            if (!prop_flags.deleted and prop_flags.enumerable) return null;
        }
        return core.typed_array.typedArrayLength(rt, source) catch 0;
    }
    if (!source.isArray() or !source.flags.fast_array) return null;
    if (source.isProxy() or source.hasExoticMethods()) return null;
    for (source.shapeProps()) |prop| {
        const prop_flags = core.property.Flags.fromBits(prop.flags);
        if (prop_flags.deleted) continue;
        if (prop_flags.enumerable) return null;
        // qjs fast arrays never carry shape-resident index props; if zjs has
        // any (sparse remnants) the normal snapshot must merge them.
        if (core.array.arrayIndexFromAtom(rt.atoms, prop.atom_id) != null) return null;
    }
    return std.math.cast(u32, source.arrayElements().len);
}

/// Mirrors JS_GetOwnPropertyNamesInternal(ctx, &tab, &n, obj,
/// JS_GPN_STRING_MASK | JS_GPN_SET_ENUM) as consumed by the for-in machinery
/// (build_for_in_iterator quickjs.c, the js_for_in_next prototype step
/// quickjs.c and the is_array conversion quickjs.c). Returns the
/// enumerable own string keys in tab order (owned atoms). qjs keeps the
/// non-enumerable tab entries only to feed the visited-key set on the enum
/// object (quickjs.c, always behind a dedup
/// check); we record those straight onto the iterator's visited set here
/// instead of carrying a parallel is_enumerable array.
fn forInSnapshotOwnStringKeys(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
    iterator: *core.Object,
) ![]core.Atom {
    const rt = ctx.runtime;
    if (try forInSnapshotPlainObjectKeys(rt, object, iterator)) |keys| return keys;
    const all = try objectRestOwnKeys(ctx, output, global, object);
    defer core.Object.freeKeys(rt, all);
    var out = try core.atom.AtomListBuilder.initCapacity(rt, all.len);
    defer out.deinit(rt);
    // TGC S3 §4 class B: `out` and the `all` snapshot are native []Atom
    // arrays held across a per-key [[GetOwnProperty]] that can reach a proxy
    // trap.
    var key_roots = core.runtime.rootAtomSlots(.{
        core.runtime.AtomRootSlot{ .list = &out.items },
        core.runtime.AtomRootSlot{ .list = &all },
    });
    key_roots.activate(rt);
    defer key_roots.deactivate(rt);
    for (all) |key| {
        // JS_GPN_STRING_MASK: array-index atoms are string kind (JS_AtomGetKind).
        if (rt.atoms.kind(key) != .string) continue;
        switch (try forInOwnKeyState(ctx, output, global, object, key)) {
            .enumerable => try out.append(rt, key),
            // A non-enumerable own property still shadows the prototype's.
            .not_enumerable => try forInDefineVisited(rt, iterator, key),
            // A listed key with no property was never processed, so it hides
            // nothing (§14.7.5.9).
            .absent => {},
        }
    }
    return try out.toOwnedSlice(rt);
}

/// `forInSnapshotOwnStringKeys` for a plain object whose own keys are all
/// non-index strings and symbols in its shape: OrdinaryOwnPropertyKeys is
/// then shape order, and each key's enumerability is its shape flag, so one
/// pass replaces the ordered key list and the per-key descriptor probe. A
/// non-enumerable key still shadows the prototype's (visited set). Null --
/// nothing done -- for anything else.
fn forInSnapshotPlainObjectKeys(rt: *core.JSRuntime, object: *core.Object, iterator: *core.Object) !?[]core.Atom {
    if (object.class_id != core.class.ids.object or object.hasExoticMethods() or object.proxyTarget() != null) return null;
    if (object.arrayElements().len != 0 or object.hasLazyStringIndices()) return null;
    const props = object.shapeProps();
    var enumerable_count: usize = 0;
    var has_hidden = false;
    // Keys that are not strings (symbols). Usually none, and then the
    // copying passes below need not look each key up in the atom table again
    // -- a second walk over a large object's atoms that misses the cache.
    var non_string_count: usize = 0;
    for (props) |prop| {
        const flags = core.property.Flags.fromBits(prop.flags);
        if (flags.deleted) continue;
        if (flags.kind != .data and flags.kind != .accessor) return null;
        if (rt.atoms.kind(prop.atom_id) != .string) {
            non_string_count += 1;
            continue;
        }
        if (core.array.arrayIndexFromAtom(rt.atoms, prop.atom_id) != null) return null;
        if (flags.enumerable) enumerable_count += 1 else has_hidden = true;
    }
    if (enumerable_count <= core.object.IteratorPayload.inline_atom_key_capacity and !has_hidden) {
        // Short and all enumerable: the snapshot lives in the iterator's own
        // payload cell, so it allocates nothing and roots itself.
        const inline_keys = iterator.iteratorInlineAtomKeys();
        var n: usize = 0;
        for (props) |prop| {
            const flags = core.property.Flags.fromBits(prop.flags);
            if (flags.deleted or (non_string_count != 0 and rt.atoms.kind(prop.atom_id) != .string)) continue;
            inline_keys[n] = prop.atom_id;
            n += 1;
        }
        return inline_keys[0..n];
    }
    var out = try core.atom.AtomListBuilder.initCapacity(rt, props.len);
    defer out.deinit(rt);
    var key_roots = core.runtime.rootAtomSlots(.{core.runtime.AtomRootSlot{ .list = &out.items }});
    key_roots.activate(rt);
    defer key_roots.deactivate(rt);
    // Defining a visited key can grow the iterator, but nothing here runs
    // code or changes `object`'s shape: its props stay valid throughout.
    for (props) |prop| {
        const flags = core.property.Flags.fromBits(prop.flags);
        if (flags.deleted or (non_string_count != 0 and rt.atoms.kind(prop.atom_id) != .string)) continue;
        if (flags.enumerable) {
            try out.append(rt, prop.atom_id);
        } else {
            try forInDefineVisited(rt, iterator, prop.atom_id);
        }
    }
    return try out.toOwnedSlice(rt);
}

/// Per-key is_enumerable of the SET_ENUM walk. Ordinary objects read the
/// shape flag; proxies/exotics run the full
/// [[GetOwnProperty]] (quickjs.c "set the is_enumerable field if
/// necessary"), so the gopd trap order/count matches qjs. A key whose
/// descriptor probe finds no property is `.absent`.
const ForInOwnKeyState = enum { enumerable, not_enumerable, absent };

fn forInOwnKeyState(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
    key: core.Atom,
) !ForInOwnKeyState {
    if (object.proxyTarget() == null) {
        switch (object.ownPropertyEnumerableKind(ctx.runtime, key)) {
            .enumerable => return .enumerable,
            .not_enumerable => return .not_enumerable,
            .descriptor => {},
        }
    }
    const desc = try proxyAwareOwnPropertyDescriptor(ctx, output, global, object, key, null, null) orelse return .absent;
    return if (desc.enumerable orelse false) .enumerable else .not_enumerable;
}

/// JS_DefinePropertyValue(ctx, enum_obj, prop, JS_NULL, JS_PROP_ENUMERABLE):
/// the visited-key set lives as JS_NULL-valued props on the iterator object
/// itself (js_for_in_next quickjs.c, prepare slow_path quickjs.c).
/// qjs only ever defines a visited key after a dedup miss; the exists guard
/// keeps redefinition of the non-configurable marker impossible.
fn forInDefineVisited(rt: *core.JSRuntime, iterator: *core.Object, key: core.Atom) !void {
    // The enumeration object is internal: a visited key is only ever probed
    // for presence, so the plain append (no descriptor validation) records it.
    if (try iterator.existsOwnProperty(rt, key)) return;
    try iterator.definePlainDataPropertyKnownFast(rt, key, core.JSValue.nullValue());
}

/// The JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY probe of
/// js_for_in_prepare_prototype_chain_enum: does this
/// prototype own at least one enumerable string-keyed property? Ordinary
/// objects reduce to a shape/dense scan (the same walk qjs's
/// JS_GetOwnPropertyNamesInternal does off the shape, quickjs.c);
/// proxies/exotics run the full filtered-tab construction so ownKeys + the
/// per-key gopd probes fire exactly as in qjs (the tab is discarded,
/// quickjs.c).
fn forInHasEnumerableStringKey(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    object: *core.Object,
) !bool {
    const rt = ctx.runtime;
    if (core.typed_array.isTypedArrayObject(object)) {
        // fast_array branch: every element is an
        // enumerable index key.
        if ((core.typed_array.typedArrayLength(rt, object) catch 0) != 0) return true;
    } else if (object.proxyTarget() != null or object.hasExoticMethods() or
        object.class_id == core.class.ids.module_ns)
    {
        // Exotic own-keys behavior: build-and-discard the filtered tab like
        // qjs. No early exit -- qjs probes every string key's descriptor.
        const all = try objectRestOwnKeys(ctx, output, global, object);
        defer core.Object.freeKeys(rt, all);
        // A Proxy ownKeys result lives only in this native list across the
        // traps and allocations below; keep its atoms alive.
        var all_roots = core.runtime.rootAtomList(&all);
        all_roots.activate(rt);
        defer all_roots.deactivate(rt);
        var found = false;
        for (all) |key| {
            if (rt.atoms.kind(key) != .string) continue;
            if (try forInOwnKeyState(ctx, output, global, object, key) == .enumerable) found = true;
        }
        return found;
    } else if (object.arrayElements().len != 0) {
        // dense array elements are enumerable index keys.
        return true;
    }
    for (object.shapeProps()) |prop| {
        const prop_flags = core.property.Flags.fromBits(prop.flags);
        if (prop_flags.deleted or !prop_flags.enumerable) continue;
        if (rt.atoms.kind(prop.atom_id) != .string) continue;
        return true;
    }
    return false;
}

/// Iterator records share JSValue's internal catch-offset tag with ordinary
/// catch markers, but use the otherwise-invalid payload range below -1. This
/// preserves the saved outer catch target while giving unwind code an exact
/// record discriminator instead of guessing from adjacent object/callable
/// shapes. -2 identifies an async iterator; sync records use minInt...-3.
const async_iterator_catch_offset: i32 = -2;
fn iteratorCatchMarker(previous_target: i32) core.JSValue {
    std.debug.assert(previous_target >= -1);
    std.debug.assert(previous_target <= std.math.maxInt(i32) - 3);
    const encoded: i32 = if (previous_target == -1)
        std.math.minInt(i32)
    else
        @intCast(@as(i64, std.math.minInt(i32)) + @as(i64, previous_target) + 1);
    return core.JSValue.catchOffset(encoded);
}

fn iteratorCatchMarkerPreviousTarget(value: core.JSValue) ?i32 {
    const encoded = value.as(.catch_offset) orelse return null;
    if (encoded >= async_iterator_catch_offset) return null;
    if (encoded == std.math.minInt(i32)) return -1;
    return @intCast(@as(i64, encoded) - @as(i64, std.math.minInt(i32)) - 1);
}

fn asyncIteratorCatchMarker() core.JSValue {
    return core.JSValue.catchOffset(async_iterator_catch_offset);
}

pub fn isAsyncIteratorCatchMarker(value: core.JSValue) bool {
    return (value.as(.catch_offset) orelse return false) == async_iterator_catch_offset;
}

pub fn isIteratorCatchMarker(value: core.JSValue) bool {
    return isAsyncIteratorCatchMarker(value) or iteratorCatchMarkerPreviousTarget(value) != null;
}

test "iterator catch markers are distinct from ordinary catch offsets" {
    for ([_]i32{ -1, 0, 42 }) |ordinary| {
        try std.testing.expect(!isIteratorCatchMarker(core.JSValue.catchOffset(ordinary)));
    }
    for ([_]i32{ -1, 0, 42 }) |previous| {
        const marker = iteratorCatchMarker(previous);
        try std.testing.expect(isIteratorCatchMarker(marker));
        try std.testing.expect(!isAsyncIteratorCatchMarker(marker));
        try std.testing.expectEqual(previous, iteratorCatchMarkerPreviousTarget(marker).?);
    }
    const async_marker = asyncIteratorCatchMarker();
    try std.testing.expect(isIteratorCatchMarker(async_marker));
    try std.testing.expect(isAsyncIteratorCatchMarker(async_marker));
    try std.testing.expect(iteratorCatchMarkerPreviousTarget(async_marker) == null);
}

/// Run IteratorClose for an abrupt completion without letting a close failure
/// replace the exception that was already pending on the context.
pub fn closeStackTopForOfIteratorForPendingError(
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    stack: *stack_mod.Stack,
) !void {
    // QuickJS uncatchable interruptions skip the catch-offset/iterator-close
    // stack scan entirely. In particular, do not take/rethrow the pending
    // InternalError here: that would clear its uncatchable execution flag and
    // allow an outer catch/finally to consume it.
    if (ctx.exceptionIsUncatchable()) return;
    // Most throws unwind no for-of record at all: find out before taking the
    // exception into a rooted completion only to put it straight back.
    const first_record = findTopClosableForOfRecordIndexBefore(stack, stack.len()) orelse return;
    // The completion roots the pending exception across every `return()`.
    // A close-phase OOM or uncatchable interruption replaces it; other
    // close failures are discarded and the walk continues.
    const original_oom = ctx.exceptionIsOutOfMemory();
    var completion = IteratorCloseCompletion.initThrow(ctx, if (original_oom) error.OutOfMemory else error.JSException);
    completion.activateRoots(ctx.runtime);
    defer completion.deinit(ctx.runtime);
    var next_record: ?usize = first_record;
    while (next_record) |record_index| {
        // Transfer the record's iterator ownership out before invoking user
        // code. Besides matching IteratorClose's one-shot semantics, this
        // prevents a later catch/unwind/deinit seam from calling return()
        // again for the same abrupt completion.
        // A virtual array record with no `return` to call closes by being
        // dropped; one with a `return` in reach becomes the real iterator.
        if (isVirtualArrayRecord(stack.values[record_index..][0..2])) {
            if (virtualArrayRecordClosesSilently(ctx)) {
                stack.values[record_index] = core.JSValue.undefinedValue();
                next_record = findTopClosableForOfRecordIndexBefore(stack, record_index);
                continue;
            }
            try materializeVirtualArrayRecord(ctx, global, stack, record_index);
        }
        const iterator_value = stack.values[record_index];
        stack.values[record_index] = core.JSValue.undefinedValue();
        iteratorCloseIntoCompletion(ctx, output, global, &completion, iterator_value, null, null);
        if (ctx.exceptionIsUncatchable()) return completion.err orelse error.Interrupted;
        if (closeIntroducedOutOfMemory(&completion, original_oom)) {
            completion.restore(ctx);
            return error.OutOfMemory;
        }
        next_record = findTopClosableForOfRecordIndexBefore(stack, record_index);
    }
    completion.restore(ctx);
}

/// Index of the highest for-of record lying entirely below `before` with no
/// catch handler above it on the stack, or null when none remains.
fn findTopClosableForOfRecordIndexBefore(stack: *const stack_mod.Stack, before: usize) ?usize {
    const end = @min(before, stack.len());
    if (end < 3) return null;
    var index = end - 3;
    while (true) {
        if (isForOfRecordAt(stack, index) and !hasCatchMarkerAboveForOfRecord(stack, index)) {
            return index;
        }
        if (index == 0) break;
        index -= 1;
    }
    return null;
}

fn isForOfRecordAt(stack: *const stack_mod.Stack, index: usize) bool {
    if (index + 2 >= stack.len()) return false;
    return isIteratorCatchMarker(stack.values[index + 2]);
}

/// QuickJS `js_for_of_next` replaces the current iterator with undefined on
/// every IteratorNext abrupt completion. That prevents IteratorClose from
/// calling `return()` on the iterator whose `next`/result access just failed,
/// while leaving any enclosing iterator records available for normal unwind.
fn abandonForOfIteratorAtIndex(stack: *stack_mod.Stack, index: usize) void {
    std.debug.assert(isForOfRecordAt(stack, index));
    stack.values[index] = core.JSValue.undefinedValue();
}

pub fn abandonForOfIteratorAtDepth(stack: *stack_mod.Stack, depth: u8) !void {
    const required = @as(usize, depth) + 3;
    if (stack.len() < required) return error.InvalidBytecode;
    const index = stack.len() - required;
    if (!isForOfRecordAt(stack, index)) return error.InvalidBytecode;
    abandonForOfIteratorAtIndex(stack, index);
}

fn hasCatchMarkerAboveForOfRecord(stack: *const stack_mod.Stack, record_index: usize) bool {
    var index = record_index + 3;
    while (index < stack.len()) : (index += 1) {
        if (!stack.values[index].is(.catch_offset)) continue;
        // Nested iterator markers are cleanup records, not catch boundaries.
        if (isIteratorCatchMarker(stack.values[index])) continue;
        return true;
    }
    return false;
}
