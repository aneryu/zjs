//! VM entry points: build the root frame and call environment for a
//! FunctionBytecode and hand it to the dispatch loop (`tailcall_dispatch.zig`).
//! The bytecode is QuickJS-format, after the pipeline removed temporary opcodes.

const builtin = @import("builtin");
const atomics_ops = @import("atomics_ops.zig");
const std = @import("std");

const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const call_mod = @import("call.zig");
const frame_mod = @import("frame.zig");
const stack_mod = @import("stack.zig");
const vm_opcodes = @import("vm_opcodes.zig");
const object_ops = @import("object_ops.zig");
const exception_ops = @import("exception_ops.zig");
const inline_calls = @import("inline_calls.zig");
const call_runtime = @import("call_runtime.zig");
const tailcall_dispatch = @import("tailcall_dispatch.zig");
const array_ops = @import("array_ops.zig");
const promise_ops = @import("promise_ops.zig");
const HostError = exception_ops.HostError;

pub fn runWithOutput(
    ctx: *core.JSContext,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
) !core.JSValue {
    // Every ordinary FB, including a borrowed embedding/test input, enters
    // through a real root function object. Modules run through their record's
    // owner/state machine (module.zig), never through here.
    if (function.isModule()) return error.InvalidBytecode;
    {
        const realm = function.realmContext() orelse return error.InvalidBuiltinRegistry;
        const global_object = try contextGlobal(realm);
        const owned_function = core.JSValue.functionBytecode(@constCast(&function.header));
        var root_function_value = try object_ops.createRootBytecodeFunctionObject(
            realm,
            global_object,
            owned_function,
            .root_global,
        );
        var root_frame = core.runtime.rootValues(.{&root_function_value});
        root_frame.activate(ctx.runtime);
        defer root_frame.deactivate(ctx.runtime);
        const root_function_object = object_ops.functionObjectFromValue(root_function_value) orelse return error.InvalidBytecode;
        const this_value = if (function.runtimeStrictMode()) core.JSValue.undefinedValue() else global_object.value();
        return runWithCallEnv(.{
            .ctx = realm,
            .stack = stack,
            .function = function,
            .initial_this_value = this_value,
            .var_refs = root_function_object.functionCaptures(),
            .output = ctx.runtime.execution.output,
            .global = global_object,
            .strict_unresolved_get_var = function.isStrictMode(),
            .current_function_value = root_function_value,
            .direct_eval_vars_reach_global = true,
        }) catch |err| {
            clearStaleException(realm, err);
            return err;
        };
    }
}

/// Register-only fast arm of `contextGlobal` for the embedder call path: a
/// live context's global needs no bootstrap check.
pub inline fn contextGlobalFast(ctx: *core.JSContext) !*core.Object {
    if (ctx.global) |existing| {
        if (ctx.isLive()) return existing;
    }
    return contextGlobal(ctx);
}

/// Lazily build and cache the per-context global object. Subsequent
/// eval calls reuse this object, matching QuickJS semantics where
/// `JS_Eval` shares the per-context globals across invocations.
/// Building the global object eagerly installs every standard
/// constructor plus generic host helpers such as `print` and `console`;
/// keeping it cached avoids paying that cost on every eval call.
pub fn contextGlobal(ctx: *core.JSContext) !*core.Object {
    if (ctx.global) |existing| {
        if (!ctx.isLive()) try ctx.publishLive();
        return existing;
    }
    const global_object = try core.Object.createWithOwnPropertyCapacity(
        ctx.runtime,
        core.class.ids.global_object,
        null,
        call_mod.contextGlobalOwnPropertyCapacity(),
    );
    _ = try global_object.ensureGlobalPayload(ctx.runtime);
    // Associate the global while the Realm remains construction-only. Bootstrap
    // accessors can resolve that private association, but public Runtime/GC
    // traversal cannot observe it until finishConstruction's commit below.
    ctx.global = global_object;
    // A minor during bootstrap can promote the realm before the stores that
    // follow; a child realm is not a root, so each store takes the barrier.
    ctx.runtime.gc.generationalBarrier(&ctx.header, global_object.gcHeader());
    errdefer {
        ctx.rollbackIntrinsicBootstrap();
        ctx.global = null;
    }
    try call_mod.installEngineGlobals(ctx, global_object);
    _ = try throwTypeErrorIntrinsicForGlobal(ctx.runtime, global_object);
    if (ctx.preallocated_oom_error == null) {
        // Preallocate the out-of-memory catch value while the heap still has
        // room; when a memory limit is later exhausted, the catch machinery
        // can throw this object without allocating (QuickJS analogue).
        // Stack-less by design (the documented exemption on
        // `createNamedErrorWithoutStack`): a backtrace captured here would
        // describe startup, and the exhausted-heap delivery path
        // (`tryCatchInFrame`) must not allocate one.
        ctx.preallocated_oom_error = exception_ops.createPreallocatedOutOfMemoryError(
            ctx.runtime,
            global_object,
        ) catch null;
        if (ctx.preallocated_oom_error) |value| ctx.runtime.gc.generationalBarrier(&ctx.header, value.cycleMarkHeader());
    }
    const next_eval = try global_object.getProperty(core.atom.predefinedId("eval", .string).?);
    ctx.eval_function = next_eval;
    ctx.runtime.gc.generationalBarrier(&ctx.header, next_eval.cycleMarkHeader());
    try ctx.finishConstruction();
    return global_object;
}

/// Embedder/test entry: run `env.function` as a root with explicit args and
/// captures. Only the ctx/stack/function/this/args/var_refs/output/global
/// and the three exit-behaviour flags of `env` are consulted; the remaining
/// fields are owned by the canonical root builder.
pub fn runWithArgs(env: CallEnv) !core.JSValue {
    env.ctx.runtime.assertExecutionAllowed();
    // A root run is an output entry: natives below read the runtime's slot.
    const output_scope = core.execution.OutputScope.enter(&env.ctx.runtime.execution, env.output);
    defer output_scope.leave();
    const ctx = env.ctx;
    const result = if (!env.function.isModule())
        runCanonicalRootWithArgs(env)
    else
        runWithCallEnv(env);
    return result catch |err| {
        clearStaleException(ctx, err);
        return err;
    };
}

fn clearStaleException(ctx: *core.JSContext, err: anyerror) void {
    if (!ctx.lifecycle.preserve_uncaught_exception and err != error.JSException and err != error.Interrupted and ctx.hasException()) ctx.clearException();
}

const SuppliedRootCaptures = struct {
    cells: []const *core.VarRef,
};

fn resolveSuppliedRootCapture(
    opaque_context: ?*anyopaque,
    ctx: *core.JSContext,
    global: *core.Object,
    function: *const bytecode.FunctionBytecode,
    index: usize,
    cv: bytecode.function_bytecode.BytecodeClosureVar,
) HostError!*core.VarRef {
    _ = ctx;
    _ = global;
    _ = function;
    _ = cv;
    const supplied: *SuppliedRootCaptures = @ptrCast(@alignCast(opaque_context orelse return error.InvalidBytecode));
    if (index >= supplied.cells.len) return error.InvalidBytecode;
    return supplied.cells[index];
}

/// Entry for embedders/tests that execute a borrowed canonical FB with
/// explicit args/captures. It constructs the same real root
/// function/current-function used by parser.Result consumers.
fn runCanonicalRootWithArgs(env: CallEnv) HostError!core.JSValue {
    const ctx = env.ctx;
    const function = env.function;
    const var_refs = env.var_refs;
    const realm = function.realmContext() orelse return error.InvalidBuiltinRegistry;
    const realm_global = realm.global orelse return error.InvalidBuiltinRegistry;
    if (realm.runtime != ctx.runtime or realm_global != env.global) return error.InvalidBuiltinRegistry;
    if (var_refs.len != 0 and var_refs.len != function.closureVar().len) return error.InvalidBytecode;

    var supplied = SuppliedRootCaptures{ .cells = var_refs };
    const capture_source: object_ops.ClosureCaptureSource = if (var_refs.len == 0)
        .root_global
    else
        .{ .custom = .{
            .context = @ptrCast(&supplied),
            .resolve = resolveSuppliedRootCapture,
        } };
    const owned_function = core.JSValue.functionBytecode(@constCast(&function.header));
    var root_function_value = try object_ops.createRootBytecodeFunctionObject(
        realm,
        realm_global,
        owned_function,
        capture_source,
    );
    var root_frame = core.runtime.rootValues(.{&root_function_value});
    root_frame.activate(ctx.runtime);
    defer root_frame.deactivate(ctx.runtime);
    const root_object = object_ops.functionObjectFromValue(root_function_value) orelse return error.InvalidBytecode;

    return runWithCallEnv(.{
        .ctx = realm,
        .stack = env.stack,
        .function = function,
        .initial_this_value = env.initial_this_value,
        .args = env.args,
        .var_refs = root_object.functionCaptures(),
        .output = env.output,
        .global = realm_global,
        .break_var_ref_cycles_on_exit = env.break_var_ref_cycles_on_exit,
        .strict_unresolved_get_var = env.strict_unresolved_get_var,
        .stop_on_yield = env.stop_on_yield,
        .current_function_value = root_function_value,
        .direct_eval_vars_reach_global = true,
    });
}

const argumentsNeedsOriginalSnapshot = frame_mod.argumentsNeedsOriginalSnapshot;

/// Per-invocation frame storage prepared before entry.
pub const PreparedEntryFrame = struct {
    slab: frame_mod.FrameSlab,
    need_original_args: bool,
};

pub const CallEnv = struct {
    ctx: *core.JSContext,
    stack: *stack_mod.Stack,
    function: *const bytecode.FunctionBytecode,
    initial_this_value: core.JSValue = core.JSValue.undefinedValue(),
    args: []const core.JSValue = &.{},
    var_refs: []const *core.VarRef = &.{},
    output: ?*std.Io.Writer = null,
    global: *core.Object,
    break_var_ref_cycles_on_exit: bool = false,
    strict_unresolved_get_var: bool = false,
    stop_on_yield: bool = false,
    generator_state: ?*core.Object = null,
    resume_value: ?core.JSValue = null,
    stop_before_pc: ?usize = null,
    current_function_value: core.JSValue = core.JSValue.undefinedValue(),
    new_target_value: core.JSValue = core.JSValue.undefinedValue(),
    eval_global_var_bindings: bool = false,
    /// Invocation-root variable-environment fact inherited by a direct eval.
    /// Unlike `eval_global_var_bindings`, this is true for ordinary scripts
    /// but false in nested ordinary function calls.
    direct_eval_vars_reach_global: bool = false,
    is_eval_code: bool = false,
    suspend_on_module_await: bool = false,
    initial_pc: usize = 0,
    prepared_entry_frame: ?*const PreparedEntryFrame = null,
    /// The surrounding bytecode call machinery already performed and owns
    /// the caller-Realm stack preflight/accounting guard.
    call_depth_precharged: bool = false,
    /// Mirrors JS_CALL_FLAG_COPY_ARGV for standalone/C-API-style entries.
    /// Inline opcode calls always use the default flags=0 contract.
    copy_argv: bool = false,
};

/// Keep the realm global at a fixed address for the length of an invocation.
///
/// The interpreter carries `global` as a bare pointer and reads it from 113
/// places, none of which is a root the collector can rewrite. Threading a slot
/// through all of them is the right end state (T6); until then, one pin at the
/// entry buys the same guarantee for the whole invocation. It costs a hash
/// operation only while the copying young generation is on, and only until the
/// global's first promotion, after which it is not in the nursery at all.
fn pinGlobalForInvocation(env: CallEnv) ?*core.Object {
    const rt = env.ctx.runtime;
    if (!rt.gc.nursery.enabled) return null;
    if (!core.gc.Registry.isNurseryHeader(env.global.gcHeader())) return null;
    rt.gc.pins.pin(rt, env.global.gcHeader()) catch return null;
    return env.global;
}

fn unpinGlobalForInvocation(env: CallEnv, pinned: ?*core.Object) void {
    const object = pinned orelse return;
    env.ctx.runtime.gc.pins.unpin(object.gcHeader());
}

/// Stack guard, skipped when a caller already charged this entry.
pub inline fn enterCallDepthUnlessPrecharged(
    ctx: *core.JSContext,
    global: *core.Object,
    planned_stack_bytes: usize,
    precharged: bool,
) !?vm_opcodes.CallDepthGuard {
    if (precharged) return null;
    return try vm_opcodes.enterCallDepth(ctx, global, planned_stack_bytes);
}

/// Resident entry: size-0 guard, then the caller-realm interrupt poll.
/// `precharged` skips the guard and still polls.
pub noinline fn preflightResidentEntry(
    ctx: *core.JSContext,
    global: *core.Object,
    precharged: bool,
) !?vm_opcodes.CallDepthGuard {
    const call_depth_guard = try enterCallDepthUnlessPrecharged(ctx, global, 0, precharged);
    errdefer if (call_depth_guard) |guard| guard.deinit();
    try exception_ops.pollInterrupt(ctx, global);
    return call_depth_guard;
}

pub fn runWithCallEnv(env: CallEnv) HostError!core.JSValue {
    return runWithCallEnvGuardOrder(env, if (env.generator_state != null) .before_interrupt else .after_interrupt);
}

/// Module evaluation shares the resident entry guard even when synchronous
/// bytecode can run to completion without allocating a continuation.
pub fn runWithCallEnvGuardOrder(env: CallEnv, order: enum { before_interrupt, after_interrupt }) HostError!core.JSValue {
    env.ctx.runtime.assertExecutionAllowed();
    const pinned_global = pinGlobalForInvocation(env);
    defer unpinGlobalForInvocation(env, pinned_global);
    if (order == .before_interrupt and !env.call_depth_precharged) {
        // async_func_resume performs js_check_stack_overflow(rt, 0) before
        // its inner JS_CallInternal poll. Cover generator/async/module
        // resident entries that do not already carry an outer guard.
        var precharged = env;
        precharged.global = env.ctx.global orelse env.global;
        const call_depth_guard = try preflightResidentEntry(precharged.ctx, precharged.global, false);
        defer if (call_depth_guard) |guard| guard.deinit();
        precharged.call_depth_precharged = true;
        return runWithCallEnvAfterInterruptPoll(precharged);
    }
    try exception_ops.pollInterrupt(env.ctx, env.global);
    return runWithCallEnvAfterInterruptPoll(env);
}

/// Final bytecode entry after its caller-side `JS_CallInternal` poll has
/// already completed. This named boundary prevents cross-Realm calls from
/// charging both caller and callee before the body starts.
pub fn runWithCallEnvAfterInterruptPoll(env: CallEnv) HostError!core.JSValue {
    // A root run is an output entry: natives below read the runtime's slot.
    const output_scope = core.execution.OutputScope.enter(&env.ctx.runtime.execution, env.output);
    defer output_scope.leave();
    env.ctx.runtime.assertExecutionAllowed();
    // QuickJS performs the bytecode-frame stack guard in the caller Realm
    // immediately after the caller-side interrupt poll, and only then switches
    // to b->realm. Keep both the error prototype and precedence identical.
    // Generator/async execution uses the heap-resident JSAsyncFunctionState
    // frame from its first parameter-init run onward. QuickJS checks native
    // SP with alloca_size=0 for both that initial resume and later resumes.
    const planned_stack_bytes = if (env.generator_state != null)
        0
    else
        vm_opcodes.bytecodeFrameAllocaSize(
            env.function,
            env.args.len,
            env.copy_argv,
        );
    const call_depth_guard = try enterCallDepthUnlessPrecharged(
        env.ctx,
        env.global,
        planned_stack_bytes,
        env.call_depth_precharged,
    );
    defer if (call_depth_guard) |guard| guard.deinit();

    var effective = env;
    if (env.function.realmContext()) |realm| {
        // Canonical FunctionBytecode carries its publication RealmRef. Switch
        // only after caller-side Bound/Proxy work, interrupt poll, and planned
        // stack guard, matching qjs `ctx = b->realm`.
        effective.ctx = realm;
        effective.global = realm.global orelse return error.InvalidBuiltinRegistry;
    }
    return runWithArgsState(effective);
}

/// Creation of a sync generator whose bytecode starts with OP_initial_yield:
/// there is no parameter prologue to run, so build the resident frame and
/// park it at the start boundary directly, as executing that one opcode
/// would (`initialYield` under `stop_on_yield`), instead of starting the
/// interpreter for it. Same entry guards and realm switch as
/// `runWithCallEnvAfterInterruptPoll`; the caller has run the interrupt and
/// stack preflight.
pub fn parkFreshSyncGeneratorAtInitialYield(env: CallEnv) HostError!void {
    const generator = env.generator_state.?;
    std.debug.assert(env.function.functionKind() == .generator);
    const this_prologue = generatorPrologueBindsThisOnly(env.function);
    std.debug.assert(this_prologue or env.function.byteCode()[0] == bytecode.opcode.op.initial_yield);
    std.debug.assert(!generator.generatorExecutionState().has_frame);
    env.ctx.runtime.assertExecutionAllowed();
    const ctx = env.function.realmContext() orelse env.ctx;
    const global = if (env.function.realmContext() != null) ctx.global orelse return error.InvalidBuiltinRegistry else env.global;
    const rt = ctx.runtime;

    const frame_arena_mark = rt.vm_stack.mark();
    defer rt.vm_stack.restore(frame_arena_mark);
    var frame_storage = frame_mod.Frame.initResidentExecution(
        env.function,
        env.initial_this_value,
        env.current_function_value,
        generator.generatorActualArgCount(),
    );
    defer {
        if (!frame_storage.isEmptyResidentExecutionShell()) {
            frame_storage.deinit(rt.nativeAllocator(), rt);
        }
    }
    try initFreshEntryFrame(ctx, env.stack, env.function, &frame_storage, env.args, env.var_refs, generator, env.prepared_entry_frame);
    var park_pc: usize = 1;
    if (this_prologue) {
        // `push_this; put_loc0`, the two opcodes this prologue runs, done
        // here: `push_this` on a generator frame pushes an object or a
        // strict receiver as it is and the realm global for a sloppy
        // undefined or null (`createGeneratorObject` has boxed a sloppy
        // primitive already).
        const this_value = frame_storage.this_value;
        const strict = env.function.isStrictMode() or env.function.runtimeStrictMode();
        frame_storage.locals[0] = if (this_value.is(.object) or strict) this_value else global.value();
        park_pc = 3;
    }
    if (try vm_opcodes.parkFreshGeneratorAtInitialYieldDirect(rt, env.stack, &frame_storage, generator, park_pc)) return;
    frame_storage.pc = 0;
    const resume_state = try vm_opcodes.resumeExecutionState(ctx, env.stack, env.function, &frame_storage, generator, env.resume_value);
    defer vm_opcodes.finishExecutionStateRun(rt, env.stack, &frame_storage, generator);
    try reserveEntryFrameCapacity(env.stack, env.function);
    const catch_target = try vm_opcodes.completeResumeState(ctx, global, env.stack, env.function, &frame_storage, resume_state, env.resume_value);
    // The dispatcher publishes the pc past the executed `initial_yield`.
    frame_storage.pc = park_pc;
    try vm_opcodes.parkGeneratorStartBoundary(ctx, env.stack, &frame_storage, generator, frame_storage.pc, catch_target);
}

/// A generator whose whole parameter prologue is `push_this; put_loc0`
/// before `initial_yield`: what every generator method that mentions `this`
/// compiles to. Nothing in it can be observed, so creating the generator
/// can do it without entering the dispatch loop.
pub fn generatorPrologueBindsThisOnly(function: *const bytecode.FunctionBytecode) bool {
    const op = bytecode.opcode.op;
    const code = function.byteCode();
    return code.len >= 3 and function.var_count != 0 and code[0] == op.push_this and code[1] == op.put_loc0 and code[2] == op.initial_yield;
}

fn runWithArgsState(env: CallEnv) HostError!core.JSValue {

    // Ordinary canonical entry always has the real function object built by
    // closure2. Generator/async execution may instead carry its explicit
    // resident state.
    if (env.generator_state == null and
        env.current_function_value.is(.undefined_value)) return error.InvalidBytecode;

    // Frame storage (locals/args/var_refs) may be carved from the VM stack
    // arena; reclaim the watermark after the frame has released its values.
    const frame_arena_mark = env.ctx.runtime.vm_stack.mark();
    defer env.ctx.runtime.vm_stack.restore(frame_arena_mark);

    const resident_binding_shell = env.generator_state != null;
    var frame_storage = if (resident_binding_shell) blk: {
        // Generator/async functions are not constructors; arrow new.target is
        // an ordinary capture. A resident shell therefore never needs the cold
        // new-target slot moved out of the hot Frame header.
        std.debug.assert(env.new_target_value.is(.undefined_value));
        break :blk frame_mod.Frame.initResidentExecution(
            env.function,
            env.initial_this_value,
            env.current_function_value,
            env.generator_state.?.generatorActualArgCount(),
        );
    } else frame_mod.Frame.init(env.function);
    defer {
        // This collection fires while engine native frames are live — most
        // importantly while the invocation's RETURN VALUE is held only by
        // native locals on its way out. The tracing collector must scan
        // engine-active here (conservative in test builds too), or a precise
        // sweep reclaims the value being returned (watchpoint-proven: the
        // constructed Map was destroyFromHeader'd by this very collection).
        // Runtime teardown and host-explicit cycle removal keep the
        // declared-roots contract; this exit seam is the engine-active case.
        if (env.break_var_ref_cycles_on_exit)
            _ = env.ctx.runtime.collectFull() catch {};
    }
    defer {
        if (env.generator_state == null or !frame_storage.isEmptyResidentExecutionShell()) {
            frame_storage.deinit(env.ctx.runtime.nativeAllocator(), env.ctx.runtime);
        }
    }
    var catch_target_storage: ?usize = null;
    var l0_state = inline_calls.L0State{
        .level = .{
            .frame = &frame_storage,
            .stack = env.stack,
            .catch_target = &catch_target_storage,
        },
        .eval_global_var_bindings = env.eval_global_var_bindings,
        .direct_eval_vars_reach_global = env.direct_eval_vars_reach_global,
        .is_eval_code = env.is_eval_code,
        .strict_unresolved_get_var = env.strict_unresolved_get_var,
        .generator_state = env.generator_state,
        .stop_on_yield = env.stop_on_yield,
        .suspend_on_module_await = env.suspend_on_module_await,
    };
    // Construct Machine at its final address before publishing either borrowed
    // execution authority. Machine must not move until both scopes are gone.
    var machine = inline_calls.Machine.init(env.ctx, env.global, &l0_state);
    var root_backtrace_view = inline_calls.MachineBacktraceView.root(&machine);
    var active_backtrace_frame = core.ActiveBacktraceFrame{
        .data = &root_backtrace_view,
        .resolver = inline_calls.resolveMachineBacktraceView,
    };
    env.ctx.runtime.execution.pushBacktrace(&active_backtrace_frame);
    defer env.ctx.runtime.execution.popBacktrace(&active_backtrace_frame);

    var invocation = inline_calls.ActiveInvocation{
        .machine = &machine,
        .current_backtrace_view = &root_backtrace_view,
    };
    invocation.previous = env.ctx.runtime.execution.enterInvocation(&invocation);
    defer invocation.leave(env.ctx.runtime);
    // Register last so inline frames are drained while both the invocation
    // authority and its backtrace view remain observable.
    defer machine.deinit();

    if (env.generator_state == null) {
        try frame_storage.initCallBindings(env.ctx.runtime, .{
            .initial_this_value = env.initial_this_value,
            .current_function_value = env.current_function_value,
            .new_target_value = env.new_target_value,
        });
    }
    // A generator/async resume with a resident frame immediately frees any slab built
    // here and swaps in the generator's PRESERVED buffers (vm_opcodes.zig), so
    // allocating + initializing a throwaway slab + copying args + rebuilding var_refs is
    // pure waste — qjs allocates the generator frame ONCE at creation and resumes on it
    // (JS_CALL_FLAG_GENERATOR early-out, quickjs.c). `has_frame`, not pc, is the
    // discriminator: internal marker-less generators have a valid resident frame at pc 0.
    //
    // The unmapped `arguments` snapshot is also creation-only. If the bytecode can observe
    // `arguments`, its prologue materializes that object before the first suspension and
    // parks it in the hidden arguments local, which is part of the preserved locals window.
    // Rebuilding `original_args` on every started resume therefore created a second snapshot
    // only for resumeExecutionStateRaw to release it immediately. The preserved buffers cover
    // locals/args/var_refs for every started resume; the only remaining initArguments output
    // is the mapped-arguments count (frame.args is already the preserved buffer), which we
    // set directly — identical to what initArguments would store (`actual_arg_count = env.args.len`).
    const skip_resume_slab = if (env.generator_state) |gen| gen.generatorExecutionState().has_frame else false;
    if (!skip_resume_slab) {
        try initFreshEntryFrame(env.ctx, env.stack, env.function, &frame_storage, env.args, env.var_refs, env.generator_state, env.prepared_entry_frame);
    }

    frame_storage.pc = env.initial_pc;
    const resume_state = try vm_opcodes.resumeExecutionState(env.ctx, env.stack, env.function, &frame_storage, env.generator_state, env.resume_value);
    // If execution completes or fails, clear the payload's non-owning aliases
    // before the live Frame/Stack defers release their buffers. A yield/await
    // republished ownership already, so this is a no-op on suspension.
    defer vm_opcodes.finishExecutionStateRun(env.ctx.runtime, env.stack, &frame_storage, env.generator_state);
    // A parked frame already passed this full-capacity guard on its creation
    // run, and GeneratorExecutionState retains (or grows) that same backing.
    // QuickJS likewise resumes its preallocated stack directly.
    if (!skip_resume_slab) try reserveEntryFrameCapacity(env.stack, env.function);
    catch_target_storage = try vm_opcodes.completeResumeState(env.ctx, env.global, env.stack, env.function, &frame_storage, resume_state, env.resume_value);
    // Markerless internal generator bytecode has no OP_initial_yield boundary to
    // execute toward. Park its fully initialized frame before dispatch at pc 0.
    if (env.stop_before_pc) |stop_pc| {
        // stopBeforePc itself returns null unless frame.pc == stop_pc.
        if (try vm_opcodes.stopBeforePc(env.ctx, env.stack, &frame_storage, env.generator_state, catch_target_storage, stop_pc)) |stopped| return stopped;
    }

    while (true) {
        runTC(&machine) catch |err| {
            // The error escaped the current frame without an in-frame
            // handler. Unwind suspended inline frames (mirroring how the
            // error would propagate through the recursive call chain) and
            // resume the loop when an outer frame catches it.
            if (machine.depth > 0 and try machine.unwindForError(env.global, err)) continue;
            return err;
        };
        return machine.vm.return_value;
    }
}

/// Resume a generator body -- sync, or an async generator's -- whose
/// resident frame is parked (`has_frame`).
///
/// This is the generator arm of `call_runtime.callFunctionBytecodeModeState`
/// -> `runWithCallEnvAfterInterruptPoll` -> `runWithArgsState` written out as
/// one function: the same guards, the same teardown order, and none of the
/// arms a parked resume can never take (frame construction, argument
/// snapshots, eval/module flags, the by-value `CallEnv` hand-offs). `yield`
/// is the hottest suspension point there is, and the general entry spends
/// more on deciding what kind of entry it is than a resume spends running.
/// `next()` for a sync generator that already holds resident run shells
/// (its second and later resumes): the route through
/// `resumeParkedSyncGeneratorNext` and `resumeParkedGeneratorBody` without
/// re-deriving the function, realm and shells those layers look up. The
/// executing guard, the `next` completion, the caller-realm preflight
/// (native stack, interrupt) and the completion of a generator whose resume
/// throws are kept. Null, having touched nothing, for any other generator.
pub inline fn resumeResidentSyncGeneratorNext(
    caller_ctx: *core.JSContext,
    receiver: core.JSValue,
    generator: *core.Object,
) HostError!?core.JSValue {
    const payload = generator.generatorPayloadPtr();
    const execution = payload.execution orelse return null;
    const held = execution.resident_run orelse return null;
    if (!execution.suspended.has_frame) return null;
    const caller_global = caller_ctx.global orelse return null;
    const run = ResidentGeneratorRun.fromRetained(held.ptr);
    const current_function_value = if (execution.current_function.is(.undefined_value)) receiver else execution.current_function;
    const this_value = execution.this_value;
    payload.resume_completion = .next;
    payload.executing = true;
    defer payload.executing = false;
    return resumeResidentRunGuarded(caller_ctx, caller_global, generator, run, current_function_value, this_value) catch |err| {
        generator.completeGeneratorExecution(caller_ctx.runtime);
        return err;
    };
}

fn resumeResidentRunGuarded(
    caller_ctx: *core.JSContext,
    caller_global: *core.Object,
    generator: *core.Object,
    run: *ResidentGeneratorRun,
    current_function_value: core.JSValue,
    this_value: core.JSValue,
) HostError!core.JSValue {
    const resident_guard = try preflightResidentEntry(caller_ctx, caller_global, false);
    defer if (resident_guard) |guard| guard.deinit();
    caller_ctx.runtime.assertExecutionAllowed();
    const ctx = run.machine.ctx;
    return run.resumeRun(ctx.runtime, ctx, run.machine.global, generator, run.function, current_function_value, this_value, core.JSValue.undefinedValue());
}

pub fn resumeParkedGeneratorBody(
    caller_ctx: *core.JSContext,
    caller_global: *core.Object,
    generator: *core.Object,
    function: *const bytecode.FunctionBytecode,
    current_function_value: core.JSValue,
    this_value: core.JSValue,
    resume_value: core.JSValue,
) HostError!core.JSValue {
    // An async generator body stops on `yield` too, and its awaits suspend
    // under the same L0 flag (`vm_opcodes.awaitValueRaw`).
    std.debug.assert(function.functionKind() == .generator or function.functionKind() == .async_generator);
    std.debug.assert(generator.generatorExecutionState().has_frame);
    // QuickJS async_func_resume: native SP check with alloca_size=0, then
    // the caller-realm interrupt poll, before entering the body.
    const resident_guard = try preflightResidentEntry(caller_ctx, caller_global, false);
    defer if (resident_guard) |guard| guard.deinit();
    caller_ctx.runtime.assertExecutionAllowed();
    const ctx = function.realmContext() orelse return error.InvalidBuiltinRegistry;
    const global = ctx.global orelse return error.InvalidBuiltinRegistry;
    const rt = ctx.runtime;

    // The resume shells live with the execution record from the first resume
    // on; retired shells are pooled (`spare_generator_run`), so a one-shot
    // generator allocates none.
    const execution = generator.generatorPayloadPtr().execution.?;
    const run = if (execution.resident_run) |held|
        ResidentGeneratorRun.fromRetained(held.ptr)
    else
        try ResidentGeneratorRun.attach(rt, ctx, global, function, execution, .yield);
    return run.resumeRun(rt, ctx, global, generator, function, current_function_value, this_value, resume_value);
}

/// Run an async function body on the shells a sync generator resumes on:
/// the Machine, L0 state, backtrace view and invocation link are the
/// Runtime's pooled ones instead of being rebuilt on the C stack for every
/// reaction. `ctx` and `global` are the function's
/// own realm, which the caller has matched against the job's. The caller
/// owns what `promise_ops.asyncFunctionRunState` does around every run: the
/// executing guard, the resume completion, the call-depth charge and the
/// interrupt poll. A rejected resume takes `resumeRun`'s general arm, which
/// throws into the frame.
pub fn resumeParkedAsyncFunction(
    ctx: *core.JSContext,
    global: *core.Object,
    continuation: *core.Object,
    function: *const bytecode.FunctionBytecode,
    current_function_value: core.JSValue,
    this_value: core.JSValue,
    resume_value: core.JSValue,
) HostError!core.JSValue {
    std.debug.assert(function.functionKind() == .async and !function.isModule());
    std.debug.assert(function.realmContext() == ctx and ctx.global == global);
    std.debug.assert(continuation.generatorExecutionState().has_frame);
    const rt = ctx.runtime;
    rt.assertExecutionAllowed();
    const execution = continuation.generatorPayloadPtr().execution.?;
    // Unlike a generator, which is resumed by whoever holds it, a suspended
    // async function may wait among thousands of others, and 688 bytes of
    // shells each is not a price they can all pay. A few keep theirs across
    // awaits (`max_retained_async_runs`: an `await` in a loop resumes on
    // views still in place); every other one hands its shells back to the
    // Runtime's spare slot after each run, unless completing the function
    // has already released them with its execution record.
    const run = if (execution.resident_run) |held|
        ResidentGeneratorRun.fromRetained(held.ptr)
    else attached: {
        const fresh = try ResidentGeneratorRun.attach(rt, ctx, global, function, execution, .await);
        if (rt.execution.retained_async_runs < max_retained_async_runs) {
            rt.execution.retained_async_runs += 1;
            fresh.retains_slot = true;
        }
        break :attached fresh;
    };
    const retained = run.retains_slot;
    defer if (!retained) {
        if (continuation.generatorPayloadPtr().execution) |live| {
            if (live.resident_run) |held| {
                std.debug.assert(!ResidentGeneratorRun.fromRetained(held.ptr).views_live);
                live.resident_run = null;
                held.retire(rt, held.ptr);
            }
        }
    };
    return run.resumeRun(rt, ctx, global, continuation, function, current_function_value, this_value, resume_value);
}

/// Step a parked sync generator as a frame of `machine` -- the Machine whose
/// for-of asked for the step -- instead of entering a dispatch loop of its
/// own: link the generator's resident Entry and let the caller's loop run the
/// body. Null unless the generator is a sync generator of this Machine's
/// realm parked on its resident frame -- at its initial yield or at a plain
/// `yield` -- and the call depth and interrupt cadence admit it; the caller
/// then takes the native step, which makes the same checks and reports what
/// failed. (A miss may leave freshly attached, empty shells behind, exactly
/// what the native step would attach.)
///
/// On success the generator is executing and `machine.top` is its Entry. The
/// body leaves through `unlinkGeneratorStepSuspended` (a suspension) or
/// `unlinkGeneratorStepFinished` (return or abrupt completion).
pub noinline fn linkGeneratorStep(machine: *inline_calls.Machine, receiver: core.JSValue, generator: *core.Object, for_of_depth: u8) ?*inline_calls.Entry {
    const payload = generator.generatorPayloadPtr();
    if (payload.executing or payload.done or payload.yield_star_suspended) return null;
    const execution = payload.execution orelse return null;
    const rt = machine.ctx.runtime;
    const run = if (execution.resident_run) |held| ResidentGeneratorRun.fromRetained(held.ptr) else fresh: {
        // Never resumed: the shells a native first step would attach are
        // attached here, so that step is taken in this loop as well.
        if (!execution.suspended.has_frame) return null;
        const function = call_runtime.parkedGeneratorFunctionBytecode(generator, execution) orelse return null;
        if (function.functionKind() != .generator) return null;
        const ctx = function.realmContext() orelse return null;
        if (ctx != machine.ctx or ctx.global != machine.global) return null;
        break :fresh ResidentGeneratorRun.attach(rt, ctx, machine.global, function, execution, .yield) catch return null;
    };
    if (run.function.functionKind() != .generator) return null;
    if (run.machine.ctx != machine.ctx or run.machine.global != machine.global) return null;
    // The native entry's preflight: one interrupt tick and the depth charge.
    if (machine.ctx.pollInterruptTick()) return null;
    if (!vm_opcodes.tryCommitInlineCallDepthBytesRt(rt, 0)) return null;
    const entry = &run.entry;
    const this_value = execution.this_value;
    const current_function = if (execution.current_function.is(.undefined_value)) receiver else execution.current_function;
    run.step_ready = false;
    payload.resume_completion = .next;
    const catch_pc = (if (run.views_live)
        vm_opcodes.resumeResidentGeneratorNextLive(&entry.stack, run.function, &entry.frame, generator, core.JSValue.undefinedValue())
    else empty: {
        // Empty shells (just attached, or torn down by a general
        // suspension): rebuilt as `resumeRun` rebuilds them before it
        // installs the parked windows.
        entry.stack = stack_mod.Stack.init(rt, rt.stackSize());
        entry.frame = frame_mod.Frame.initResidentExecution(run.function, this_value, current_function, generator.generatorActualArgCount());
        break :empty vm_opcodes.resumeResidentGeneratorNext(&entry.stack, run.function, &entry.frame, generator, core.JSValue.undefinedValue());
    }) orelse {
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, 0);
        return null;
    };
    run.views_live = false;
    payload.executing = true;
    entry.frame.this_value = this_value;
    entry.frame.current_function = current_function;
    entry.catch_target = if (catch_pc == core.generator_state.no_suspended_catch_target) null else catch_pc;
    entry.arena_mark = rt.vm_stack.mark();
    entry.continuation_payload = for_of_depth;
    entry.native_caller_hi = @intFromPtr(generator);
    std.debug.assert(entry.return_action == .generator_step and entry.teardown.special_return);
    machine.linkResidentEntry(entry);
    return entry;
}

/// `linkGeneratorStep` for the steady state: the generator's last suspension
/// was a `yield` of a step taken this way (`ResidentGeneratorRun.step_ready`),
/// so it is a started sync generator parked at a plain `yield` with its
/// views in place, and its Entry still carries the bindings and the
/// generator that step installed. Null, with nothing changed, otherwise.
pub const ReadyGeneratorStep = struct { entry: *inline_calls.Entry, pc: usize, sp: [*]core.JSValue };

pub inline fn linkGeneratorStepReady(machine: *inline_calls.Machine, generator: *core.Object, for_of_depth: u8) ?ReadyGeneratorStep {
    const payload = generator.generatorPayloadPtr();
    const execution = payload.execution orelse return null;
    const held = execution.resident_run orelse return null;
    const run = ResidentGeneratorRun.fromRetained(held.ptr);
    if (!run.step_ready or payload.executing) return null;
    if (run.machine.ctx != machine.ctx or run.machine.global != machine.global) return null;
    // The frameless for-of arm republishes this frame without the accessor
    // that can call.
    if (run.entry.frame.function.byte_code == null) return null;
    const rt = machine.ctx.runtime;
    if (machine.ctx.pollInterruptTick()) return null;
    if (!vm_opcodes.tryCommitInlineCallDepthBytesRt(rt, 0)) return null;
    const entry = &run.entry;
    const resumed = vm_opcodes.resumeGeneratorStepNext(&entry.stack, &entry.frame, generator, run.step_push_false) orelse {
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, 0);
        return null;
    };
    const catch_pc = resumed.catch_target_pc;
    run.step_ready = false;
    run.views_live = false;
    payload.executing = true;
    entry.catch_target = if (catch_pc == core.generator_state.no_suspended_catch_target) null else catch_pc;
    entry.arena_mark = rt.vm_stack.mark();
    entry.continuation_payload = for_of_depth;
    std.debug.assert(entry.native_caller_hi == @intFromPtr(generator));
    machine.linkResidentEntry(entry);
    return .{ .entry = entry, .pc = resumed.pc, .sp = resumed.sp };
}

/// The generator a `.generator_step` Entry is running.
pub inline fn generatorOfStepEntry(entry: *const inline_calls.Entry) *core.Object {
    std.debug.assert(entry.return_action == .generator_step);
    return @ptrFromInt(entry.native_caller_hi);
}

/// `unlinkGeneratorStepSuspended` after `vm_opcodes.parkGeneratorStepYield`:
/// the views stay, so there is nothing to tear down, and `push_false` is
/// that park's answer for the next resume.
pub inline fn unlinkGeneratorStepYielded(machine: *inline_calls.Machine, entry: *inline_calls.Entry, push_false: bool) void {
    const run: *ResidentGeneratorRun = @fieldParentPtr("entry", entry);
    const rt = machine.ctx.runtime;
    run.views_live = true;
    run.step_ready = true;
    run.step_push_false = push_false;
    rt.vm_stack.restore(entry.arena_mark);
    machine.unlinkResidentEntry(entry);
    vm_opcodes.leaveInlineCallDepthBytesRt(rt, 0);
    generatorOfStepEntry(entry).generatorPayloadPtr().executing = false;
}

/// The body suspended (its handler has parked the frame): take the Entry off
/// `machine` and leave the shells as `resumeRun` leaves them after a
/// suspension -- views in place after a resident park, torn down after a
/// general one.
pub fn unlinkGeneratorStepSuspended(machine: *inline_calls.Machine, entry: *inline_calls.Entry) void {
    const run: *ResidentGeneratorRun = @fieldParentPtr("entry", entry);
    const rt = machine.ctx.runtime;
    const generator = generatorOfStepEntry(entry);
    vm_opcodes.finishExecutionStateRun(rt, &entry.stack, &entry.frame, generator);
    if (!run.views_live and !entry.frame.isEmptyResidentExecutionShell()) entry.frame.deinit(rt.nativeAllocator(), rt);
    rt.vm_stack.restore(entry.arena_mark);
    if (!run.views_live) entry.stack.deinit(rt);
    machine.unlinkResidentEntry(entry);
    vm_opcodes.leaveInlineCallDepthBytesRt(rt, 0);
    generator.generatorPayloadPtr().executing = false;
}

/// The body returned or completed abruptly: the generator is done. Same
/// teardown as a run that ends in the native driver, then the completion,
/// which releases the execution record and these shells with it -- `entry`
/// is dead when this returns.
pub fn unlinkGeneratorStepFinished(machine: *inline_calls.Machine, entry: *inline_calls.Entry) void {
    const run: *ResidentGeneratorRun = @fieldParentPtr("entry", entry);
    const rt = machine.ctx.runtime;
    const generator = generatorOfStepEntry(entry);
    std.debug.assert(!run.views_live);
    vm_opcodes.finishExecutionStateRun(rt, &entry.stack, &entry.frame, generator);
    if (!entry.frame.isEmptyResidentExecutionShell()) entry.frame.deinit(rt.nativeAllocator(), rt);
    rt.vm_stack.restore(entry.arena_mark);
    entry.stack.deinit(rt);
    machine.unlinkResidentEntry(entry);
    vm_opcodes.leaveInlineCallDepthBytesRt(rt, 0);
    generator.generatorPayloadPtr().executing = false;
    generator.completeGeneratorExecution(rt);
}

/// Suspended async functions that may keep run shells of their own at once.
const max_retained_async_runs = 8;

/// `generator` suspends on shells it keeps for its next run, so an `await`
/// leaves their views in place: an async generator always, an async function
/// when it holds one of the retained slots.
pub fn residentRunKeepsViews(generator: *core.Object, function: *const bytecode.FunctionBytecode) bool {
    if (function.functionKind() == .async_generator) return true;
    const execution = generator.generatorPayloadPtr().execution orelse return false;
    const held = execution.resident_run orelse return false;
    return ResidentGeneratorRun.fromRetained(held.ptr).retains_slot;
}

/// The backtrace frame of a sync generator's resident run shells, which
/// reports its parked frame; null when it has none.
pub fn residentRunBacktraceFrame(execution: *core.object.GeneratorExecutionState) ?*core.ActiveBacktraceFrame {
    const held = execution.resident_run orelse return null;
    return &ResidentGeneratorRun.fromRetained(held.ptr).backtrace_frame;
}

/// `&run.views_live` when `frame` is the Frame of `generator`'s resident run
/// shells and can keep its views across a park (it owns no cold record).
pub fn residentRunViewsFlag(generator: *core.Object, frame: *frame_mod.Frame) ?*bool {
    const execution = generator.generatorPayloadPtr().execution orelse return null;
    const held = execution.resident_run orelse return null;
    const run = ResidentGeneratorRun.fromRetained(held.ptr);
    if (&run.entry.frame != frame or frame.cold != null) return null;
    return &run.views_live;
}

/// The resume shells of a sync generator, kept with its execution
/// record the way qjs keeps `JSAsyncFunctionState` resident. A resume then
/// rebinds a few per-run fields instead of building the Machine, L0 state,
/// backtrace view and invocation link on the C stack.
///
/// Between runs the shells hold no JS values the GC must see: every traced
/// field (`vm.return_value`, the L0 generator root, the Frame's call
/// bindings) is rewritten before the run can reach a GC point, the Frame and
/// Stack windows are either empty or borrowed views of the storage the
/// payload traces (`views_live`), and the Machine is drained at every exit.
/// While running, GC reaches the shells through `ActiveInvocation`, exactly
/// as it reaches `call_site.HostInvocation`.
/// The generator's `executing` guard rules out a second concurrent run.
pub const ResidentGeneratorRun = struct {
    machine: inline_calls.Machine,
    /// The Frame and Stack below still alias the parked storage: the last run
    /// ended in a resident park, which publishes the live length and pc but
    /// leaves the views in place. The next resume reuses them instead of
    /// building fresh shells and reinstalling every window. Between runs the
    /// views are borrowed, untraced and never torn down: the generator's
    /// payload owns and traces that storage.
    views_live: bool = false,
    /// The last suspension was a plain `yield` of a step taken in a caller's
    /// loop and nothing has resumed the generator since: the next such step
    /// is `vm_opcodes.resumeGeneratorStepNext`, with none of the general
    /// resume's shape tests. Cleared by every other resume. `step_push_false`
    /// is that park's answer for the resume's second push.
    step_ready: bool = false,
    step_push_false: bool = false,
    /// These shells stay with a suspended async function and count against
    /// `max_retained_async_runs` until they are retired.
    retains_slot: bool = false,
    l0: inline_calls.L0State,
    /// The generator's Frame, Stack and catch target, as an Entry so that the
    /// body can also run as a frame of another Machine (`linkGeneratorStep`).
    /// The shells' own Machine reaches the same three through its L0 level.
    entry: inline_calls.Entry,
    root_view: inline_calls.MachineBacktraceView,
    backtrace_frame: core.ActiveBacktraceFrame,
    invocation: inline_calls.ActiveInvocation,
    function: *const bytecode.FunctionBytecode,

    fn fromRetained(ptr: *anyopaque) *ResidentGeneratorRun {
        return @ptrCast(@alignCast(ptr));
    }

    noinline fn attach(
        rt: *core.JSRuntime,
        ctx: *core.JSContext,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        execution: *core.object.GeneratorExecutionState,
        /// How the body suspends at depth 0: a generator stops on `yield`,
        /// an async function on `await` -- the L0 flags the stack-built
        /// entries set for each.
        comptime suspension: enum { yield, await },
    ) !*ResidentGeneratorRun {
        const run: *ResidentGeneratorRun = if (rt.execution.spare_generator_run) |spare| blk: {
            rt.execution.spare_generator_run = null;
            break :blk fromRetained(spare.ptr);
        } else try rt.nativeAllocator().create(ResidentGeneratorRun);
        run.views_live = false;
        run.step_ready = false;
        run.retains_slot = false;
        run.function = function;
        run.entry.frame = frame_mod.Frame.initResidentExecution(function, core.JSValue.undefinedValue(), core.JSValue.undefinedValue(), 0);
        run.entry.stack = stack_mod.Stack.init(rt, rt.stackSize());
        run.entry.catch_target = null;
        run.entry.arena_mark = undefined;
        run.entry.teardown = .{ .special_return = true };
        run.entry.return_action = .generator_step;
        run.entry.continuation_payload = 0;
        run.entry.native_caller = core.JSValue.undefinedValue();
        run.entry.native_caller_hi = 0;
        run.entry.prev = null;
        run.l0 = .{
            .level = .{
                .frame = &run.entry.frame,
                .stack = &run.entry.stack,
                .catch_target = &run.entry.catch_target,
            },
            .stop_on_yield = suspension == .yield,
            .suspend_on_module_await = suspension == .await,
        };
        run.machine = inline_calls.Machine.init(ctx, global, &run.l0);
        run.root_view = inline_calls.MachineBacktraceView.root(&run.machine);
        run.backtrace_frame = .{
            .data = &run.root_view,
            .resolver = inline_calls.resolveMachineBacktraceView,
        };
        run.invocation = .{
            .machine = &run.machine,
            .current_backtrace_view = &run.root_view,
        };
        execution.resident_run = .{ .ptr = run, .retire = retire };
        return run;
    }

    fn retire(rt: *core.JSRuntime, ptr: *anyopaque) void {
        const run = fromRetained(ptr);
        std.debug.assert(run.machine.depth == 0);
        if (run.retains_slot) {
            run.retains_slot = false;
            rt.execution.retained_async_runs -= 1;
        }
        // Everything `attach` reads is rewritten there, so a parked shell is
        // as good as a fresh allocation for the next generator.
        if (rt.execution.spare_generator_run == null) {
            rt.execution.spare_generator_run = .{ .ptr = run, .retire = destroy };
            return;
        }
        destroy(rt, ptr);
    }

    fn destroy(rt: *core.JSRuntime, ptr: *anyopaque) void {
        rt.nativeAllocator().destroy(fromRetained(ptr));
    }

    /// `resumeParkedGeneratorBody`'s body on the resident shells; the
    /// teardown order matches the stack-built path below.
    fn resumeRun(
        run: *ResidentGeneratorRun,
        rt: *core.JSRuntime,
        ctx: *core.JSContext,
        global: *core.Object,
        generator: *core.Object,
        function: *const bytecode.FunctionBytecode,
        current_function_value: core.JSValue,
        this_value: core.JSValue,
        resume_value: core.JSValue,
    ) HostError!core.JSValue {
        std.debug.assert(run.function == function and run.machine.ctx == ctx and run.machine.global == global);
        std.debug.assert(run.machine.depth == 0);
        // Runs last: completion may destroy the execution record, and these
        // shells with it.
        defer generator.finalizeGeneratorExecutionCompletion(rt);
        // `views_live` describes the shells between runs; during this run it
        // is set again only by a resident park, and the teardown below leaves
        // the shells alone exactly then.
        const reuse_views = run.views_live;
        run.views_live = false;
        run.step_ready = false;
        if (!reuse_views) run.entry.stack = stack_mod.Stack.init(rt, rt.stackSize());
        defer if (!run.views_live) run.entry.stack.deinit(rt);

        const frame_arena_mark = rt.vm_stack.mark();
        defer rt.vm_stack.restore(frame_arena_mark);
        if (reuse_views) {
            std.debug.assert(run.entry.frame.function == function and run.entry.frame.cold == null);
            run.entry.frame.this_value = this_value;
            run.entry.frame.current_function = current_function_value;
        } else run.entry.frame = frame_mod.Frame.initResidentExecution(
            function,
            this_value,
            current_function_value,
            generator.generatorActualArgCount(),
        );
        defer {
            if (!run.views_live and !run.entry.frame.isEmptyResidentExecutionShell()) {
                run.entry.frame.deinit(rt.nativeAllocator(), rt);
            }
        }
        run.entry.catch_target = null;
        run.l0.strict_unresolved_get_var = function.isStrictMode() or function.runtimeStrictMode();
        run.l0.generator_state = generator;
        run.machine.vm.return_value = core.JSValue.undefinedValue();
        run.machine.pending_call_region = .{};
        run.root_view = inline_calls.MachineBacktraceView.root(&run.machine);
        rt.execution.pushBacktrace(&run.backtrace_frame);
        defer rt.execution.popBacktrace(&run.backtrace_frame);
        run.invocation.current_backtrace_view = &run.root_view;
        run.invocation.previous = rt.execution.enterInvocation(&run.invocation);
        defer run.invocation.leave(rt);
        defer run.machine.deinit();

        run.entry.frame.pc = 0;
        const resident_catch_pc = if (reuse_views)
            vm_opcodes.resumeResidentGeneratorNextLive(&run.entry.stack, function, &run.entry.frame, generator, resume_value)
        else
            vm_opcodes.resumeResidentGeneratorNext(&run.entry.stack, function, &run.entry.frame, generator, resume_value);
        if (resident_catch_pc) |catch_pc| {
            if (catch_pc == core.generator_state.no_suspended_catch_target) {
                run.entry.catch_target = null;
            } else {
                run.entry.catch_target = catch_pc;
            }
        } else {
            // The general resume installs into empty shells.
            if (reuse_views) {
                vm_opcodes.clearLiveExecutionViews(&run.entry.stack, &run.entry.frame);
                run.entry.stack = stack_mod.Stack.init(rt, rt.stackSize());
                run.entry.frame = frame_mod.Frame.initResidentExecution(function, this_value, current_function_value, generator.generatorActualArgCount());
            }
            const resume_state = try vm_opcodes.resumeExecutionState(ctx, &run.entry.stack, function, &run.entry.frame, generator, resume_value);
            errdefer vm_opcodes.finishExecutionStateRun(rt, &run.entry.stack, &run.entry.frame, generator);
            run.entry.catch_target = try vm_opcodes.completeResumeState(ctx, global, &run.entry.stack, function, &run.entry.frame, resume_state, resume_value);
        }
        defer vm_opcodes.finishExecutionStateRun(rt, &run.entry.stack, &run.entry.frame, generator);

        while (true) {
            runTC(&run.machine) catch |err| {
                if (run.machine.depth > 0 and try run.machine.unwindForError(global, err)) continue;
                return err;
            };
            return run.machine.vm.return_value;
        }
    }
};

/// First-entry-only frame/slab construction. A resumed generator already owns
/// all of these windows in its execution state, so keeping this allocation and
/// partitioning state in `runWithArgsState` needlessly enlarged every resume's
/// native stack frame. Keep the cold setup out of line while both paths still
/// join the single interpreter entry below.
noinline fn initFreshEntryFrame(
    ctx: *core.JSContext,
    entry_stack: *stack_mod.Stack,
    entry_function: *const bytecode.FunctionBytecode,
    frame_storage: *frame_mod.Frame,
    args: []const core.JSValue,
    var_refs: []const *core.VarRef,
    entry_generator_state: ?*core.Object,
    entry_prepared_frame: ?*const PreparedEntryFrame,
) HostError!void {
    const use_inline_frame_storage = entry_generator_state == null and !entry_function.isGenerator() and !entry_function.isAsync();
    const frame_arena: ?*core.VmStackArena = if (use_inline_frame_storage) &ctx.runtime.vm_stack else null;
    const need_original_args = if (entry_prepared_frame) |prepared|
        prepared.need_original_args
    else
        argumentsNeedsOriginalSnapshot(entry_function);
    const slab_layout = frame_mod.SlabLayout.forEntry(entry_function, args.len, var_refs);
    const open_var_ref_count = if (entry_prepared_frame) |prepared|
        prepared.slab.open_var_refs.len
    else
        slab_layout.open_var_refs;
    const resident_frame_storage: []core.JSValue = if (entry_prepared_frame) |prepared|
        prepared.slab.storage
    else if (entry_generator_state) |generator|
        generator.generatorCombinedFrameStorage()
    else
        &.{};
    const stack_count = if (entry_stack.capacity == 0)
        @as(usize, entry_function.stack_size) + 1
    else
        0;
    const slab = if (entry_prepared_frame) |prepared| blk: {
        frame_storage.installResidentStorage(prepared.slab.storage);
        break :blk prepared.slab;
    } else if (resident_frame_storage.len != 0) blk: {
        const windows = frame_mod.FrameSlab.partition(resident_frame_storage, slab_layout);
        frame_storage.installResidentStorage(resident_frame_storage);
        break :blk windows;
    } else blk: {
        // The arena slab carries the operand stack; a heap fallback keeps it
        // separate (`.stack = 0`). A carve miss uses that same heap slab.
        if (frame_arena) |arena| {
            var arena_layout = slab_layout;
            arena_layout.stack = stack_count;
            if (frame_mod.FrameSlab.carve(ctx.runtime, arena, arena_layout)) |windows| break :blk windows;
        }
        const heap_windows = try frame_mod.FrameSlab.allocHeap(ctx.runtime.nativeAllocator(), slab_layout);
        frame_storage.installOwnedStorage(heap_windows.storage);
        break :blk heap_windows;
    };
    const frame_windows = slab.windows();
    if (entry_stack.capacity == 0 and slab.stack.len != 0) {
        entry_stack.* = stack_mod.Stack.initFrameWindow(ctx.runtime, ctx.runtime.stack.frame_storage, slab.stack);
    }
    try vm_opcodes.initFrameLocals(ctx, entry_function, frame_storage, use_inline_frame_storage, frame_windows);
    try frame_storage.initArguments(ctx.runtime, frame_arena, args, need_original_args, frame_windows);
    if (frame_windows.open_var_refs) |open_refs| try frame_storage.installOpenVarRefSlots(open_refs) else if (open_var_ref_count != 0) return error.InvalidBytecode;
    try vm_opcodes.initFrameVarRefs(entry_function, frame_storage, var_refs, frame_windows);
}

/// Tail-call dispatcher entry: publish the Machine's current level into its
/// resident `Vm` (native-boundary design section 6.2) and run the handler
/// chain. Only the per-level fields are written here; `ctx/rt/global/output`
/// and the resident handler tables were set when the Machine was created or
/// re-targeted, and outcome/property payloads are published by their
/// consumers before being read.
fn runTC(m: *inline_calls.Machine) HostError!void {
    const level = m.currentLevel();
    const func = level.function();
    const vm = &m.vm;
    std.debug.assert(vm.ctx == m.ctx and vm.rt == m.ctx.runtime and vm.global == m.global);
    vm.machine = m;
    vm.function = func;
    // The Vm is Machine-resident: a stale `prop_sites` mirror from the
    // previous function would alias its cache sites by index (the hit arm
    // does not re-check the atom), so every `function` publish carries it.
    vm.publishPropSites(func);
    vm.frame = level.frame;
    vm.stack = level.stack;
    vm.code_base = func.byteCode().ptr;
    vm.catch_target = level.catch_target;
    return tailcall_dispatch.runDispatchLoop(vm);
}

/// Drive a callback Entry on an already-active Machine until its
/// `.native_boundary` continuation returns control to the native builtin.
/// Errors may be caught within the callback segment; an uncaught error is
/// bounded at the fence and returned without consulting the suspended outer
/// bytecode frame.
pub inline fn runActiveInvocationUntilNativeBoundary(
    invocation: *inline_calls.ActiveInvocation,
    scope: anytype,
) HostError!void {
    const machine = invocation.machine;
    const fence_depth = scope.fenceDepth();
    std.debug.assert(machine.depth > fence_depth);
    runTC(machine) catch |err|
        return runActiveInvocationAfterNativeBoundaryError(machine, fence_depth, scope.expectedTop(), err);
    std.debug.assert(machine.depth == fence_depth);
    std.debug.assert(scope.expectedTop() == null or machine.top == scope.expectedTop());
}

/// `runActiveInvocationUntilNativeBoundary` for an Entry the caller just
/// pushed: the per-level fields are published from the pusher's registers
/// instead of being re-derived through the Machine.
pub noinline fn runPushedEntryUntilNativeBoundary(
    invocation: *inline_calls.ActiveInvocation,
    scope: anytype,
    entry: *inline_calls.Entry,
    target: *const inline_calls.InlineTarget,
) HostError!void {
    const machine = invocation.machine;
    const fence_depth = scope.fenceDepth();
    std.debug.assert(machine.depth > fence_depth);
    const vm = &machine.vm;
    std.debug.assert(vm.ctx == machine.ctx and vm.rt == machine.ctx.runtime and vm.global == machine.global);
    // A fresh frame starts at pc 0: the first opcode is at `code_base`,
    // which the publication hands back in a register.
    const entry_pc = vm.publishPushedEntry(machine, entry, target);
    tailcall_dispatch.runDispatchLoopPublished(vm, entry_pc) catch |err|
        return runActiveInvocationAfterNativeBoundaryError(machine, fence_depth, scope.expectedTop(), err);
    std.debug.assert(machine.depth == fence_depth);
    std.debug.assert(scope.expectedTop() == null or machine.top == scope.expectedTop());
}

/// Callback throws are uncommon but require the complete bounded-unwind loop.
/// Keep that machinery out of the successful synchronous-return driver so a
/// short callback pays one `runTC` call and one outcome check.
noinline fn runActiveInvocationAfterNativeBoundaryError(
    machine: *inline_calls.Machine,
    fence_depth: usize,
    expected_top: ?*inline_calls.Entry,
    initial_err: HostError,
) HostError!void {
    var pending_err = initial_err;
    while (true) {
        if (machine.depth <= fence_depth or
            !try machine.unwindForErrorToDepth(
                machine.global,
                fence_depth,
                pending_err,
            ))
        {
            std.debug.assert(machine.depth == fence_depth);
            std.debug.assert(expected_top == null or machine.top == expected_top);
            return pending_err;
        }
        runTC(machine) catch |err| {
            pending_err = err;
            continue;
        };
        std.debug.assert(machine.depth == fence_depth);
        std.debug.assert(expected_top == null or machine.top == expected_top);
        return;
    }
}

fn reserveEntryFrameCapacity(entry_stack: *stack_mod.Stack, entry_function: *const bytecode.FunctionBytecode) !void {
    const frame_stack_size: usize = if (comptime builtin.mode == .debug)
        // Some colocated tests hand-build bytecode without running finalize's
        // stack-size pass. Keep those Debug-only fixtures checked at entry;
        // ReleaseFast relies on finalized bytecode's verified stack_size.
        if (entry_function.stack_size == 0 and entry_function.byteCode().len != 0)
            entry_function.byteCode().len
        else
            entry_function.stack_size
    else
        entry_function.stack_size;
    try entry_stack.reserveFrameCapacity(frame_stack_size);
}

// ---- Helpers ----
// ---- Shared helper aliases ----
pub const drainPendingPromiseJobs = promise_ops.drainPendingPromiseJobs;
pub const cleanupAtomicsWaitersForContext = atomics_ops.cleanupAtomicsWaitersForContext;
const throwTypeErrorIntrinsicForGlobal = call_runtime.throwTypeErrorIntrinsicForGlobal;
pub const getValueProperty = object_ops.getValueProperty;
