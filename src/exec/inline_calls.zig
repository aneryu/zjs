//! Inline bytecode-to-bytecode call machinery.
//! Same-loop frame push/pop for eligible plain bytecode calls.
//!
//! Mirrors QuickJS `JS_CallInternal`'s `OP_call` handling: when a bytecode
//! function calls another plain bytecode function, the dispatch loop pushes a
//! new frame onto this machine and keeps executing in the same loop instead
//! of recursing into a nested `runWithArgsState`. `op.return` pops the frame
//! and continues in the caller; exception unwinding walks the inline frames
//! looking for catch targets before the error escapes the loop.
//!
//! Only the common fast shape is inlined (normal function kind, no class
//! constructor, and same realm). Everything else keeps using the recursive slow path, which stays
//! fully supported; the two paths share all frame setup primitives.

const std = @import("std");
const builtin = @import("builtin");

const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const exception_ops = @import("exception_ops.zig");
const frame_mod = @import("frame.zig");
const object_ops = @import("object_ops.zig");
const call_runtime = @import("call_runtime.zig");
const tailcall_dispatch = @import("tailcall_dispatch.zig");
const forof_ops = @import("iterator_ops.zig");
const stack_mod = @import("stack.zig");
const vm_opcodes = @import("vm_opcodes.zig");

const HostError = @import("exception_ops.zig").HostError;

pub const MachineTestMetrics = struct {
    machine_inits: usize = 0,
    entry_chunk_allocations: usize = 0,
    same_machine_sync_calls: usize = 0,
    same_machine_async_calls: usize = 0,
    max_depth: usize = 0,
};

const TestMetricStorage = if (builtin.is_test) struct {
    var metrics: MachineTestMetrics = .{};
} else struct {};

pub fn resetMachineTestMetrics() void {
    if (!builtin.is_test) @compileError("test-only helper");
    TestMetricStorage.metrics = .{};
}

pub fn machineTestMetrics() MachineTestMetrics {
    if (!builtin.is_test) @compileError("test-only helper");
    return TestMetricStorage.metrics;
}

pub inline fn recordSameMachineSyncCall() void {
    if (comptime builtin.is_test) TestMetricStorage.metrics.same_machine_sync_calls += 1;
}

/// An eligible bytecode-to-bytecode call target resolved from a callable
/// value on the operand stack. All values are borrowed from the caller's
/// (rooted) operand stack region.
/// Operand-stack layout of an inline call's region, as seen by `pushFrame`.
pub const RegionLayout = enum {
    /// `[callable, args...]` — plain call; `this` defaults to undefined.
    plain,
    /// `[receiver, callable, args...]` — method call; receiver becomes `this`.
    method,
};

/// Compile-time `this` arm of an empty-leaf frame constructor. The published
/// leaf bit is mode-independent; the call adapter picks the arm from the call
/// shape (plain vs method region) and the function's strict-mode flags,
/// mirroring qjs JS_CallInternal where `this_obj` is the caller-supplied
/// raw word and only OP_push_this consults the callee's strict flag
pub const LeafThis = enum {
    /// Sloppy plain call: borrow the realm global as the frame's `this`.
    sloppy_global,
    /// Raw-`this` strict plain call: preserve undefined `this` (no
    /// substitution). Arrow bytecode never consults the frame slot —
    /// lexical `this`/`new.target` are ordinary closure cells — so arrows
    /// use either plain arm according to their enclosing strictness.
    raw_undefined,
    /// Method call: move the raw receiver into the frame's owned `this`;
    /// identical for strict and sloppy callees (coercion, when sloppy,
    /// stays deferred to the this-reading opcodes).
    receiver,
};

pub const InlineTarget = struct {
    /// qjs `p->u.func.var_refs`, resolved once while the callable Object is hot.
    /// The callable below roots the owning Object; the immutable count lives on
    /// `fb`, exactly like qjs's `closure_var_count`. Keeping the bare pointer in
    /// the target avoids reloading the whole on-object union arm in each frame
    /// setup specialization.
    var_refs: [*]*core.VarRef,
    /// The callable closure value (becomes `frame.current_function`).
    callable: core.JSValue,
    fb: *const bytecode.FunctionBytecode,
    /// Immutable call-policy snapshot loaded with the FunctionBytecode while
    /// resolving the callable.  The two 16-bit halves are adjacent in the
    /// W1c4 extension, so resolution pays one locator and one 32-bit load;
    /// frame selectors must not walk the optional tail again.
    call_facts: bytecode.CallFacts,
    /// Raw receiver before [[Call]] `this` boxing: `undefined` for plain calls,
    /// the property base for method calls, or Function.call's explicit thisArg.
    /// Arrow bytecode ignores this frame binding and reads its ordinary lexical
    /// capture instead. Borrowed from the rooted operand region.
    this_value: core.JSValue,
    pub inline fn captureSlice(self: InlineTarget) []*core.VarRef {
        return self.var_refs[0..self.fb.closureVarCount()];
    }
};

/// The receiver-independent result of proving that a callable is eligible for
/// same-Machine bytecode execution. Plain-call handlers may inspect the final
/// FunctionBytecode before binding the wider InlineTarget: the published empty
/// leaf shape needs only that record, while every other shape materializes the
/// receiver/callable/capture record on demand.
pub const ResolvedInlineFunction = struct {
    var_refs: [*]*core.VarRef,
    fb: *const bytecode.FunctionBytecode,
    call_facts: bytecode.CallFacts,

    pub inline fn bind(self: ResolvedInlineFunction, receiver: core.JSValue, func: core.JSValue) InlineTarget {
        return .{
            .var_refs = self.var_refs,
            .callable = func,
            .fb = self.fb,
            .call_facts = self.call_facts,
            .this_value = receiver,
        };
    }
};

/// Prove the receiver-independent portion of inline-call eligibility. Keeping
/// this prefix separate lets OP_call0 enter a published empty leaf without
/// first constructing fields that its dedicated frame constructor cannot use.
pub inline fn resolveInlineFunction(global: *core.Object, func: core.JSValue) ?ResolvedInlineFunction {
    // qjs single-compare admission (JS_CallInternal, quickjs.c):
    // generator/async function classes fall to the slow path here instead of
    // passing the four-class set test only to be rejected by the kind check.
    const function_object = object_ops.plainBytecodeFunctionObjectFromValue(func) orelse return null;
    return resolveInlineFunctionFromObject(global, function_object);
}

/// Same as `resolveInlineFunction` but accepts a pre-unpacked `*Object` whose
/// `class_id == bytecode_function` the caller has already verified. Used by
/// `op_call_method`'s shared-unpacking dispatch: the caller does
/// `objectFromValue(method)` once, then branches on `class_id` to either this
/// resolver (bytecode_function) or the native c_function fast arm — avoiding
/// a redundant `objectFromValue` for the ~85% native-method case.
pub inline fn resolveInlineFunctionFromObject(global: *core.Object, function_object: *core.Object) ?ResolvedInlineFunction {
    return resolveInlineFunctionImpl(false, global, function_object);
}

/// `resolveInlineFunctionFromObject` for a handler that must not call: a
/// function whose realm is not in the bytecode header is a miss here, and the
/// handler's general body resolves it.
pub inline fn resolveInlineFunctionCallFree(global: *core.Object, function_object: *core.Object) ?ResolvedInlineFunction {
    return resolveInlineFunctionImpl(true, global, function_object);
}

inline fn resolveInlineFunctionImpl(comptime call_free: bool, global: *core.Object, function_object: *core.Object) ?ResolvedInlineFunction {
    const function_data = function_object.bytecodeFunctionStoragePtr();
    const fb = function_data.function_bytecode orelse return null;
    // Raw one-word capture-array load, deferring the empty-sentinel/len
    // normalization captureSlice performs: every consumer slices
    // `var_refs[0..fb.closureVarCount()]`, and a fully-published callable with
    // a non-zero count has already installed its allocated array, while a
    // zero-count callable keeps the aligned dangling sentinel that a
    // zero-length slice never dereferences (BytecodeFunctionStorage.var_refs
    // contract). The empty-leaf arms never touch captures, so the hot plain
    // call keeps one load where the checked slice cost a csel chain.
    const captures_raw: [*]*core.VarRef = @ptrCast(function_data.var_refs);
    if (comptime builtin.mode == .Debug) {
        const checked = function_data.captureSlice();
        std.debug.assert(checked.len == fb.closureVarCount());
        std.debug.assert(checked.len == 0 or checked.ptr == captures_raw);
    }
    if (fb.functionKind() != .normal) return null;
    // Production callable publication proves the exact non-empty FAM layout;
    // take the three-load code+len hot-tail path instead of rechecking the
    // optional fixture/legacy shapes on every call.
    const call_facts = fb.canonicalCallFacts();
    if (fb.isDerivedClassConstructor()) return null;
    // Base-class-constructor rejection: the entry-opcode probe
    // (`code[0] == op.check_ctor`) moved to publication time
    // (publishExecutionFlags) as a CallFacts bit, so plain-call resolution
    // reads it from the snapshot it already loads instead of touching the
    // bytecode array's first byte on every call. Canonical published code is
    // immutable, so the hoisted predicate is exact.
    if (call_facts.execution.entry_rejects_plain_call) return null;
    // Realm gate: qjs reads `ctx = b->realm` from the shared FB. With FB now
    // resident directly in Object.u.func this is one dependent load, without a
    // per-closure realm cache or borrowed-holder registration.
    const function_realm = (if (call_free) fb.realm.borrow() else fb.realmContext()) orelse return null;
    const function_global = function_realm.global orelse return null;
    if (function_global != global) return null;
    return .{
        .var_refs = captures_raw,
        .fb = fb,
        .call_facts = call_facts,
    };
}

/// Same-Realm canonical async with a final-code proof. Reflection and function
/// kind stay async; no normal-function leaf classification is reused.
pub fn resolveNoSuspendAsync(ctx: *core.JSContext, global: *core.Object, func: core.JSValue) ?InlineTarget {
    // The first prototype preserves the legacy multi-entry interrupt contract
    // whenever a host callback can observe its cadence.
    if (ctx.runtime.interrupt.mayInterrupt()) return null;
    const obj = object_ops.objectFromValue(func) orelse return null;
    if (obj.class_id != core.class.ids.async_function) return null;
    const data = obj.bytecodeFunctionStoragePtr();
    const fb = data.function_bytecode orelse return null;
    if (fb.functionKind() != .async) return null;
    const ext = fb.hotExtensionCanonical() orelse return null;
    if (ext.async_execution_policy != @intFromEnum(bytecode.function_bytecode.AsyncExecutionPolicy.no_suspend)) return null;
    const realm = fb.realmContext() orelse return null;
    if (realm.global != global) return null;
    return .{ .var_refs = @ptrCast(data.var_refs), .callable = func, .fb = fb, .call_facts = fb.canonicalCallFacts(), .this_value = core.JSValue.undefinedValue() };
}

/// Direct-constructor same-Machine resolver. It admits ordinary functions and
/// derived constructors, but not base classes: paired PMU measurements show
/// that entering a base class through the resident generic frame costs more
/// than its authoritative construction adapter. Keep this separate from
/// resolveInlineFunction so ordinary [[Call]] admission and its generated code
/// stay untouched.
pub inline fn resolveInlineDirectConstructorFunction(global: *core.Object, func: core.JSValue) ?ResolvedInlineFunction {
    const function_object = object_ops.plainBytecodeFunctionObjectFromValue(func) orelse return null;
    const function_data = function_object.bytecodeFunctionStoragePtr();
    const fb = function_data.function_bytecode orelse return null;
    const captures_raw: [*]*core.VarRef = @ptrCast(function_data.var_refs);
    if (comptime builtin.mode == .Debug) {
        const checked = function_data.captureSlice();
        std.debug.assert(checked.len == fb.closureVarCount());
        std.debug.assert(checked.len == 0 or checked.ptr == captures_raw);
    }
    if (fb.functionKind() != .normal) return null;
    const call_facts = fb.canonicalCallFacts();
    if (!fb.isDerivedClassConstructor() and call_facts.execution.entry_rejects_plain_call) return null;
    const function_realm = fb.realmContext() orelse return null;
    const function_global = function_realm.global orelse return null;
    if (function_global != global) return null;
    return .{
        .var_refs = captures_raw,
        .fb = fb,
        .call_facts = call_facts,
    };
}

/// Constructor-spread resolver. Unlike the measured direct-constructor path,
/// spread must also admit a base-class body reached by `super(...args)`.
/// Plain-call rejection is irrelevant because this path enters with a real
/// `new.target`; function kind, function class, and Realm are still checked by
/// the caller before the operand transaction commits.
pub inline fn resolveInlineSpreadConstructorFunction(global: *core.Object, func: core.JSValue) ?ResolvedInlineFunction {
    const function_object = object_ops.plainBytecodeFunctionObjectFromValue(func) orelse return null;
    const function_data = function_object.bytecodeFunctionStoragePtr();
    const fb = function_data.function_bytecode orelse return null;
    const captures_raw: [*]*core.VarRef = @ptrCast(function_data.var_refs);
    if (comptime builtin.mode == .Debug) {
        const checked = function_data.captureSlice();
        std.debug.assert(checked.len == fb.closureVarCount());
        std.debug.assert(checked.len == 0 or checked.ptr == captures_raw);
    }
    if (fb.functionKind() != .normal) return null;
    const function_realm = fb.realmContext() orelse return null;
    const function_global = function_realm.global orelse return null;
    if (function_global != global) return null;
    return .{
        .var_refs = captures_raw,
        .fb = fb,
        .call_facts = fb.canonicalCallFacts(),
    };
}

/// Resolve `func` to an inline-eligible bytecode call target for a call with
/// receiver `receiver` (`undefined` for plain calls, the property base for
/// method calls). Mirrors the plain-call leg of
/// `callValueOrBytecodeDispatch`; any condition that path
/// special-cases (class constructors, cross-realm calls, and async/generator
/// kinds) disqualifies the target so the slow
/// path keeps handling it. Direct eval captures use the ordinary indexed
/// var-ref cells and need no function-object binding overlay.
///
/// Arrow targets ARE eligible: their lexical `this` / `new.target` are
/// ordinary closure cells, so call-target resolution has no arrow arm.
pub inline fn resolveInlineTarget(global: *core.Object, receiver: core.JSValue, func: core.JSValue) ?InlineTarget {
    var target: InlineTarget = undefined;
    if (!resolveInlineTargetInto(&target, global, receiver, func)) return null;
    return target;
}

/// Out-parameter form for hot routes that already own stable target storage.
/// Avoids materializing and then copying the 56-byte optional InlineTarget.
pub inline fn resolveInlineTargetInto(
    target: *InlineTarget,
    global: *core.Object,
    receiver: core.JSValue,
    func: core.JSValue,
) bool {
    const resolved = resolveInlineFunction(global, func) orelse return false;
    target.* = resolved.bind(receiver, func);
    return true;
}

/// Work the caller must finish after an inline callee returns. Ordinary calls
/// push the result and resume immediately. Proxy `get` validates the trap
/// result against the target's post-call descriptor; generic for-of consumes
/// the returned iterator-result object before resuming the loop body.
pub const ReturnAction = enum(u8) {
    next,
    proxy_get,
    /// A Proxy `set` trap entered from put_field: ToBoolean, the strict-mode
    /// failure and the invariant check run when it returns. Payload: the
    /// owned key atom, as for `.proxy_get`.
    proxy_set,
    /// A Proxy `has` trap entered from `in`: ToBoolean and the false-result
    /// invariant check run when it returns. Payload: the key atom, as for
    /// `.proxy_get`.
    proxy_has,
    for_of_next,
    /// Apply ToBoolean to an internal call result before resuming the caller.
    /// This names the completion semantics rather than the opcode that asked
    /// for them, so any specification operation can reuse the same call seam.
    to_boolean,
    /// Drop the result: the caller's instruction (an accessor store) leaves
    /// nothing on its operand stack.
    discard,
    constructor,
    /// Return to the still-running native builtin that synchronously entered
    /// this bytecode frame. The result must not reach the suspended outer
    /// bytecode caller stack or resume its next opcode.
    native_boundary,
    // Preserve the ordinary zero tag and the existing continuation encodings.
    async_complete,
    /// A sync generator body running as a frame of the Machine whose for-of
    /// is stepping it (`zjs_vm.linkGeneratorStep`): the Entry is the
    /// generator's own resident one, not a chunk slot. A `yield` parks the
    /// frame and resumes the caller with `(value, false)`; a `return`
    /// completes the generator and resumes it with `(undefined, true)`.
    /// Payload: the for-of bytecode depth operand, as for `.for_of_next`, so
    /// an abrupt completion abandons the caller's iterator record the same
    /// way.
    generator_step,
};

pub const ReturnContinuation = struct {
    action: ReturnAction,
    /// Tagged by `action`: an owned Atom for `.proxy_get`, the for-of bytecode
    /// depth operand for `.for_of_next`, and zero for `.next`/`.to_boolean`.
    payload: u32,

    /// Atoms are traced, not released, so dropping a `.proxy_get` payload is
    /// just clearing the tag pair.
    pub fn deinit(self: *ReturnContinuation) void {
        self.action = .next;
        self.payload = 0;
    }

    /// Move the owned atom into the caller's continuation slot.
    pub fn takeAtom(self: *ReturnContinuation) core.Atom {
        std.debug.assert(self.action == .proxy_get or self.action == .proxy_set or self.action == .proxy_has);
        std.debug.assert(self.payload != core.atom.null_atom.raw());
        const atom_id: core.Atom = core.Atom.fromRaw(@intCast(self.payload));
        self.payload = 0;
        return atom_id;
    }

    pub fn takeForOfDepth(self: *ReturnContinuation) u8 {
        std.debug.assert(self.action == .for_of_next or self.action == .generator_step);
        const depth: u8 = @intCast(self.payload);
        self.payload = 0;
        return depth;
    }
};

/// One active inline call level. Entries live in chunked, pointer-stable
/// storage; `frame`, `stack`, and the frame's FunctionBytecode are referenced by
/// the dispatch loop and backtrace pc borrows while the level is alive.
pub const Entry = struct {
    const TeardownFlags = packed struct(u8) {
        simple: bool = false,
        has_native_caller: bool = false,
        empty_leaf: bool = false,
        /// Exact-args leaf twin of `empty_leaf`: same warm construction and
        /// one-ldp resume record, plus a caller-region args window whose
        /// values the return epilogue releases. Kept as a separate bit so
        /// the established zero-arg return arm retains its exact single-bit
        /// test (no args len probe on the argc==0 leaf family).
        exact_args_leaf: bool = false,
        /// A return that must leave the ordinary `.next` resume path. This bit
        /// covers Function.call's forwarded leaf and a synchronous native
        /// fence; `has_native_caller` distinguishes the former. Reusing the
        /// established cold-return test keeps ordinary Entry returns on their
        /// exact branch sequence and does not grow Entry.
        special_return: bool = false,
        /// This frame carries the logical depth and planned bytecode-stack
        /// cost of tail-call callers whose physical Entry storage was reused.
        /// QuickJS keeps those callers blocked in nested JS_CallInternal
        /// invocations until the final callee completes; `popFrameMode`
        /// releases both accumulated budgets together. The record overlays
        /// storage that is dead for every tail-replacement frame.
        tail_chain: bool = false,
        /// This frame entered through a JS_Call/COPY_ARGV-shaped forwarding
        /// boundary. Persist the pricing mode so teardown releases the exact
        /// bytes charged even after the transient InlineTarget is gone.
        copy_argv: bool = false,
        /// This Entry needs constructor completion. For an ordinary
        /// constructor, `native_caller` owns the eager fallback instance while
        /// the frame's `this` binding borrows it; for a derived constructor the
        /// slot is undefined because there is no pre-super instance. Normal
        /// completion moves the slot out, while abrupt completion releases it.
        constructor_completion: bool = false,
    };

    /// The Entry's sole persistent FunctionBytecode source is `frame.function`;
    /// `Vm.function` is only a reloadable hot dispatch cache. qjs likewise
    /// dispatches through one `JSFunctionBytecode *b` instead of mirroring it
    /// in an outer frame wrapper.
    frame: frame_mod.Frame,
    stack: stack_mod.Stack,
    catch_target: ?usize,
    arena_mark: core.VmStackArena.Mark,
    /// Static teardown shape plus ownership of the optional synthetic native
    /// Function.call frame. Both fit in the byte that previously held the
    /// simple-teardown boolean, so ordinary calls clear native ownership while
    /// publishing their existing setup shape. The frame's
    /// `OwnershipDisposition` remains the source of truth for `this`.
    teardown: TeardownFlags,
    return_action: ReturnAction,
    continuation_payload: u32,
    /// Tagged by teardown flags: the native Function.call record skipped by
    /// transparent forwarding, or the ordinary-constructor fallback instance
    /// (undefined for a derived constructor). The native record is owned by
    /// this entry so a captured stack still sees qjs frame order
    /// `target -> call (native) -> caller`.
    native_caller: core.JSValue,
    /// High word of the 16-byte overlay used when `native_caller` is not a live
    /// JSValue (empty-leaf resume, tail-chain budget).
    native_caller_hi: u64 = 0,
    /// Caller's Entry, or null when the caller is the L0 frame — qjs
    /// `JSStackFrame.prev_frame` (quickjs.c, "NULL if first stack
    /// frame"). Together with `Machine.top` (≅ rt->current_stack_frame)
    /// this is the frame-navigation mechanism: qjs never derives a frame
    /// address from an index, it follows this pointer pair (set in
    /// JS_CallInternal, restored at its done: epilogue).
    prev: ?*Entry,

    /// Move the post-call work out before this frame releases its resources.
    /// The returned value owns its action-tagged payload. The retired Entry keeps
    /// stale, non-owning bits until its slot is initialized by the next push;
    /// clearing them here only added two stores to every ordinary return.
    fn takeContinuation(self: *Entry) ReturnContinuation {
        return .{
            .action = self.return_action,
            .payload = self.continuation_payload,
        };
    }

    pub inline fn isEmptyLeaf(self: *const Entry) bool {
        return self.teardown.empty_leaf;
    }

    pub inline fn isExactArgsLeaf(self: *const Entry) bool {
        return self.teardown.exact_args_leaf;
    }

    pub inline fn isForwardedLeaf(self: *const Entry) bool {
        return self.teardown.special_return and self.teardown.has_native_caller;
    }

    pub inline fn hasSpecialReturn(self: *const Entry) bool {
        return self.teardown.special_return;
    }

    pub inline fn isNativeBoundaryReturn(self: *const Entry) bool {
        return self.teardown.special_return and
            !self.teardown.has_native_caller and
            self.return_action == .native_boundary;
    }

    /// A site-owned lean native-boundary frame (`LeanFrame`), the shape the
    /// dedicated return handler retires. The marker is only ever written
    /// together with `.native_boundary`, so two loads decide it.
    pub inline fn isLeanBoundaryReturn(self: *const Entry) bool {
        return self.return_action == .native_boundary and
            self.continuation_payload == LeanFrame.marker;
    }

    pub inline fn completesConstructor(self: *const Entry) bool {
        return self.teardown.constructor_completion;
    }

    /// Caller-resume record for the empty-leaf return arm, overlaid on Entry
    /// storage that is dead for empty-leaf entries: the 16-byte `native_caller`
    /// value is live only under `teardown.has_native_caller` or
    /// `teardown.constructor_completion`, neither of which can be an empty leaf
    /// (every reader checks the corresponding flag). The record holds the
    /// caller's {resume pc, resume sp} so the return arm restores them with
    /// one ldp instead of re-deriving them through the
    /// prev→frame.function→code.ptr→(+frame.pc) load chain that feeds the
    /// caller's next dispatch branch. Written once per empty-leaf push by
    /// `finishEmptyLeafFrame` (the single constructor tail for the shape).
    inline fn emptyLeafResumeWords(self: *Entry) *[2]usize {
        comptime std.debug.assert(@sizeOf(core.JSValue) + @sizeOf(u64) == 2 * @sizeOf(usize));
        comptime std.debug.assert(@offsetOf(Entry, "native_caller_hi") == @offsetOf(Entry, "native_caller") + @sizeOf(core.JSValue));
        return @ptrCast(@alignCast(&self.native_caller));
    }

    pub inline fn setEmptyLeafResume(self: *Entry, resume_pc: [*]const u8, resume_sp: [*]core.JSValue) void {
        std.debug.assert(!self.teardown.has_native_caller);
        const words = self.emptyLeafResumeWords();
        words[0] = @intFromPtr(resume_pc);
        words[1] = @intFromPtr(resume_sp);
    }

    pub inline fn emptyLeafResumePc(self: *Entry) [*]const u8 {
        std.debug.assert(self.isEmptyLeaf() or self.isExactArgsLeaf());
        return @ptrFromInt(self.emptyLeafResumeWords()[0]);
    }

    pub inline fn emptyLeafResumeSp(self: *Entry) [*]core.JSValue {
        std.debug.assert(self.isEmptyLeaf() or self.isExactArgsLeaf());
        return @ptrFromInt(self.emptyLeafResumeWords()[1]);
    }

    const TailChainBudget = extern struct {
        extra_depth: usize,
        planned_stack_bytes: usize,
    };

    /// Budgets retained by callers retired through tail-frame reuse. Tail
    /// replacements are generic, non-leaf frames and never own the synthetic
    /// native Function.call record, so that dead 16-byte slot carries the
    /// budget and Entry's measured layout is unchanged.
    inline fn tailChainBudgetSlot(self: *Entry) *TailChainBudget {
        std.debug.assert(!self.teardown.has_native_caller);
        std.debug.assert(!self.teardown.empty_leaf);
        std.debug.assert(!self.teardown.exact_args_leaf);
        std.debug.assert(!self.isForwardedLeaf());
        comptime std.debug.assert(@sizeOf(core.JSValue) + @sizeOf(u64) >= @sizeOf(TailChainBudget));
        comptime std.debug.assert(@alignOf(core.JSValue) >= @alignOf(TailChainBudget));
        return @ptrCast(@alignCast(&self.native_caller));
    }

    /// Move post-call work from a retired frame into its tail-call replacement.
    fn adoptContinuation(self: *Entry, continuation: *ReturnContinuation) void {
        std.debug.assert(self.return_action == .next);
        std.debug.assert(self.continuation_payload == 0);
        self.return_action = continuation.action;
        // A tail call that reuses a lean native-boundary Entry's storage
        // rebuilds it as a generic frame: drop the lean pop marker so the
        // fence return takes the authoritative teardown.
        self.continuation_payload = if (continuation.action == .native_boundary) 0 else continuation.payload;
        if (continuation.action == .native_boundary) {
            self.teardown.special_return = true;
        }
        continuation.action = .next;
        continuation.payload = 0;
    }

    /// Teardown bits whose presence means this frame's completion is not the
    /// plain one. Listed by name rather than as a literal mask so that adding a
    /// completion kind forces a decision here instead of silently classifying
    /// as ordinary; the comptime check below fails if any bit goes unclassified.
    ///
    /// Two bits are deliberately absent. `simple` is a teardown-shape fact an
    /// ordinary return requires rather than one it excludes, and `copy_argv`
    /// only prices the frame's bytecode-stack charge and has no completion
    /// effect at all.
    ///
    /// `has_native_caller` is NOT an extended completion on its own: with the
    /// tracing collector the synthetic native `call` / `apply` record needs no
    /// release at return, so a frame that carries one only for backtrace
    /// order (`target -> call (native) -> caller`, the §5.4 window-rewrite
    /// arms) retires through the plain epilogue. The bit still classifies
    /// extended when paired with `special_return` (the O3 forwarded leaf) or
    /// `constructor_completion` (the fallback instance slot).
    const extended_completion_flags: TeardownFlags = .{
        .empty_leaf = true,
        .exact_args_leaf = true,
        // Function.call's forwarded leaf and a synchronous native fence both
        // return outside the ordinary `.next` resume path.
        .special_return = true,
        .tail_chain = true,
        .constructor_completion = true,
    };

    comptime {
        const ordinary_compatible: TeardownFlags = .{ .simple = true, .copy_argv = true, .has_native_caller = true };
        const covered = @as(u8, @bitCast(extended_completion_flags)) |
            @as(u8, @bitCast(ordinary_compatible));
        if (covered != std.math.maxInt(u8))
            @compileError("a TeardownFlags bit is unclassified for return-mode purposes");
    }

    /// Whether this frame retires through the plain completion: push the
    /// result, resume the caller, nothing else.
    ///
    /// The generic return path establishes this today by interrogating the same
    /// state one bit at a time -- three leaf arms, the constructor arm, the
    /// tail-chain arm, the native-caller release, the continuation tag -- on
    /// every return, although the answer is fixed the moment the frame is
    /// published. This derives it from the already-loaded `teardown` byte with
    /// one masked compare, so nothing is stored and Entry does not grow.
    ///
    /// Reads ONLY completion-type facts. `frame.cold`, storage ownership, and
    /// whether the operand stack still borrows its frame window are all decided
    /// while the body runs -- a callee can materialize `arguments`, fall back to
    /// heap storage, or grow its stack -- so they stay out of the
    /// classification and the ordinary epilogue keeps testing them dynamically.
    /// `frame.cold` in particular is NOT a proxy for extended completion: a
    /// forwarded leaf, a native-caller frame, a Proxy or for-of continuation
    /// and a tail-chain frame all leave it null, while `arguments` sets it on
    /// frames that complete plainly.
    pub inline fn isOrdinaryReturn(self: *const Entry) bool {
        const bits: u8 = @bitCast(self.teardown);
        if (bits & @as(u8, @bitCast(extended_completion_flags)) != 0) return false;
        if (!self.teardown.simple) return false;
        return self.return_action == .next;
    }

    inline fn canUseSimpleTeardown(self: *const Entry) bool {
        return self.teardown.simple and self.frame.cold == null and
            self.frame.ownership.storage == .borrowed and self.stack.isFrameWindow();
    }

    /// Release this frame after its continuation has been moved out. This is
    /// the abrupt/tail-replacement teardown: an empty-layout frame may still
    /// have live operand values when an opcode throws, so it must retain the
    /// authoritative Stack/Frame cleanup instead of using the normal-return
    /// leaf epilogue.
    inline fn deinit(self: *Entry, ctx: *core.JSContext) void {
        // Exact-args leaves must ALSO route through general teardown here:
        // their `frame.locals` is the empty-slice default (not the stack
        // base deinitSimple's live_values derivation assumes), and general
        // teardown releases the caller-region args window exactly once via
        // `deinitInlineCall` while leaving its borrowed backing untouched.
        // Forwarded leaves (O3) share the empty-slice geometry and rely on
        // general teardown's established `has_native_caller` release.
        if (self.teardown.empty_leaf or self.teardown.exact_args_leaf or
            self.isForwardedLeaf())
            self.deinitGeneral(ctx)
        else if (self.canUseSimpleTeardown())
            self.deinitSimple(ctx)
        else
            self.deinitGeneral(ctx);
    }

    /// Normal-return teardown. The narrow leaf epilogue additionally requires
    /// an EMPTY callee operand window: the parser elides trailing
    /// expression-statement drops and leaves switch discriminants on the
    /// stack at `return` (qjs frees them in the done: local_buf..sp loop,
    /// quickjs.c), and the driver-side falloff completion peeks
    /// its result without popping. Those returns route through general
    /// teardown, which releases the remaining operand values exactly once.
    inline fn deinitReturned(self: *Entry, ctx: *core.JSContext) void {
        if (self.teardown.empty_leaf and self.stack.len() == 0)
            self.deinitEmptyLeaf(ctx)
        else
            self.deinit(ctx);
    }

    /// Outline wrapper for the cold consumers of the empty-leaf epilogue
    /// (driver-side `.returned` / falloff completions). The hot in-handler
    /// return arm uses `deinitEmptyLeafInline` directly so its arena-watermark
    /// restore runs without a bl/ret round trip.
    noinline fn deinitEmptyLeaf(self: *Entry, ctx: *core.JSContext) void {
        self.deinitEmptyLeafInline(ctx.runtime);
    }

    /// Return epilogue for a published empty leaf. The FunctionBytecode proves
    /// this frame has no arguments/local/capture/open-ref windows and cannot
    /// materialize FrameCold through arguments or direct eval — and, via the
    /// static return-balance proof gating publication
    /// (`leaf_returns_balanced`), that every return site completes with
    /// an EMPTY operand window (parser-elided leftover shapes are refused the
    /// flag), so the len==0 assert below holds without a runtime guard on the
    /// hot return arm. Exact argc=0 is
    /// checked by the call adapter before setting the flag. This epilogue
    /// only restores the arena watermark.
    inline fn deinitEmptyLeafInline(self: *Entry, rt: *core.JSRuntime) void {
        const frame = &self.frame;
        std.debug.assert(self.teardown.simple);
        std.debug.assert(!self.teardown.has_native_caller);
        std.debug.assert(frame.cold == null);
        std.debug.assert(frame.ownership.storage == .borrowed);
        std.debug.assert(frame.locals.len == 0 and frame.args.len == 0);
        std.debug.assert(frame.var_refs.len == 0 and frame.open_var_refs.len == 0);
        std.debug.assert(self.stack.isFrameWindow() and self.stack.len() == 0);
        rt.vm_stack.restore(self.arena_mark);
    }

    /// Exact-args twin of `deinitEmptyLeafInline`: identical narrow normal-
    /// return epilogue. The args window borrows the caller's operand slots
    /// above the retreated top; the backing region is reused by the caller's
    /// next push. Only the normal-return arm may use this.
    ///
    /// Capture leaves (O2) publish the same teardown bit: their frame is the
    /// zero-arg member of this family (empty borrowed args window, same
    /// borrowed capture array). This epilogue does not walk that window. They
    /// need this arm's operand-window guard because inherited-capture bodies
    /// read free names and may carry parser-elided leftovers at `return`.
    inline fn deinitExactArgsLeafInline(self: *Entry, rt: *core.JSRuntime) void {
        const frame = &self.frame;
        std.debug.assert(self.teardown.simple);
        std.debug.assert(self.teardown.exact_args_leaf and !self.teardown.empty_leaf);
        std.debug.assert(!self.teardown.has_native_caller);
        std.debug.assert(frame.cold == null);
        std.debug.assert(frame.ownership.storage == .borrowed);
        std.debug.assert(frame.locals.len == 0);
        std.debug.assert(frame.args.len == frame.function.arg_count);
        std.debug.assert(frame.args.len != 0 or frame.var_refs.len != 0);
        // Inherited captures are borrowed from the closure's cell array and
        // are never released here (deinitSimple's exact contract for
        // borrowed var_refs); the callee can never CREATE cells.
        std.debug.assert(frame.ownership.var_refs == .borrowed);
        std.debug.assert(frame.open_var_refs.len == 0);
        std.debug.assert(self.stack.isFrameWindow() and self.stack.len() == 0);
        rt.vm_stack.restore(self.arena_mark);
    }

    /// Forwarded-leaf twin of `deinitEmptyLeafInline` (O3): identical narrow
    /// normal-return epilogue for the synthetic native `call` frame.
    inline fn deinitForwardedLeafInline(self: *Entry, rt: *core.JSRuntime) void {
        const frame = &self.frame;
        std.debug.assert(self.teardown.simple);
        std.debug.assert(self.isForwardedLeaf() and !self.teardown.empty_leaf);
        std.debug.assert(!self.teardown.exact_args_leaf);
        std.debug.assert(self.teardown.has_native_caller);
        std.debug.assert(frame.cold == null);
        std.debug.assert(frame.ownership.storage == .borrowed);
        // The exact-args forwarded shape borrows its argument window in place
        // from the caller region (qjs `arg_buf = argv`, quickjs.c), so
        // there is nothing to release here either: those slots sit above the
        // caller's retreated operand top and are dead once the frame unlinks.
        std.debug.assert(frame.locals.len == 0);
        std.debug.assert(frame.args.len == frame.function.arg_count);
        std.debug.assert(frame.ownership.var_refs == .borrowed or frame.var_refs.len == 0);
        std.debug.assert(frame.open_var_refs.len == 0);
        std.debug.assert(self.stack.isFrameWindow() and self.stack.len() == 0);
        rt.vm_stack.restore(self.arena_mark);
    }

    /// Straight-line qjs `done:` epilogue for the common arena-backed frame.
    inline fn deinitSimple(self: *Entry, ctx: *core.JSContext) void {
        self.deinitSimpleResources(ctx);
        ctx.runtime.vm_stack.restore(self.arena_mark);
    }

    /// Release every resource in a simple frame except the VM-stack watermark.
    /// Tail replacement retains the caller's alloca-shaped arena window until
    /// the final callee completes, exactly as QuickJS's nested JS_CallInternal
    /// frames remain live.
    inline fn deinitSimpleResources(self: *Entry, ctx: *core.JSContext) void {
        const rt = ctx.runtime;
        const frame = &self.frame;
        std.debug.assert(self.canUseSimpleTeardown());
        std.debug.assert(frame.ownership.var_refs == .borrowed or frame.var_refs.len == 0);
        std.debug.assert(frame.locals.ptr + frame.locals.len == self.stack.values);
        // R-A1: do not read `frame.open_var_refs` — the hot exact constructor
        // does not publish that slice. FB count is the publication truth;
        // a non-zero count means Slow/Impl wrote a live window.
        if (frame.function.openVarRefCount() != 0) frame.closeOpenVarRefs(rt);
    }

    /// `deinitSimpleResources` for a frame `isOrdinaryReturn` already cleared.
    /// Same sequence and same order; the native-caller release and the
    /// constructor-fallback release are gone because the classification proved
    /// both bits clear. The first of those two tests alone was 6.22% of
    /// op_return in fib_rec.
    inline fn deinitOrdinarySimpleResources(self: *Entry, ctx: *core.JSContext) void {
        const rt = ctx.runtime;
        const frame = &self.frame;
        std.debug.assert(self.isOrdinaryReturn());
        std.debug.assert(self.canUseSimpleTeardown());
        std.debug.assert(frame.ownership.var_refs == .borrowed or frame.var_refs.len == 0);
        std.debug.assert(frame.locals.ptr + frame.locals.len == self.stack.values);
        if (frame.function.openVarRefCount() != 0) frame.closeOpenVarRefs(rt);
    }

    /// `deinitReturned` for a plain completion. The leaf routing is gone -- the
    /// classification proved all three leaf bits clear -- so the only decision
    /// left is the one that genuinely cannot be made before the body runs:
    /// whether the frame still has the arena-backed shape simple teardown
    /// needs. A frame that grew its stack or materialized `arguments` keeps the
    /// unchanged general body.
    inline fn deinitOrdinaryReturned(self: *Entry, ctx: *core.JSContext) void {
        if (self.canUseSimpleTeardown()) {
            self.deinitOrdinarySimpleResources(ctx);
            ctx.runtime.vm_stack.restore(self.arena_mark);
            return;
        }
        self.deinitGeneral(ctx);
    }

    /// Normal-return teardown for a constructor frame whose fallback instance
    /// the caller has already moved out of `native_caller` by plain read.
    /// This is `deinitReturned`'s exact routing for that frame minus every
    /// statically excluded probe: constructor frames never publish a leaf bit
    /// (pushConstructorCall/pushDerivedConstructorCall build generic or plain
    /// simple frames), never own a native `call` record, and the fallback
    /// release is the caller's — so no native-caller release and no
    /// fallback release runs here, and the teardown byte's
    /// completion flags are NOT rewritten first (the retired
    /// takeConstructorFallback round-trip existed only to make the shared
    /// deinit family skip the fallback). The one remaining dynamic decision
    /// is the only one that cannot be made at push time: whether the frame
    /// kept the arena-backed simple shape. A cold frame (`arguments`,
    /// materialized new_target box) routes general exactly as before — that
    /// part is frame truth, not return-path tax.
    ///
    /// Abrupt completion must NEVER come through here: it still enters
    /// `Entry.deinit` with `constructor_completion` set, whose flag keeps
    /// `native_caller` rooted (`traceEntryExtras`) until teardown.
    inline fn deinitConstructorReturned(self: *Entry, ctx: *core.JSContext) void {
        std.debug.assert(self.teardown.constructor_completion);
        std.debug.assert(!self.teardown.has_native_caller);
        std.debug.assert(!self.teardown.empty_leaf);
        std.debug.assert(!self.teardown.exact_args_leaf);
        std.debug.assert(!self.teardown.special_return);
        const rt = ctx.runtime;
        if (self.canUseSimpleTeardown()) {
            const frame = &self.frame;
            std.debug.assert(frame.ownership.var_refs == .borrowed or frame.var_refs.len == 0);
            std.debug.assert(frame.locals.ptr + frame.locals.len == self.stack.values);
            if (frame.function.openVarRefCount() != 0) frame.closeOpenVarRefs(rt);
        } else {
            self.stack.deinit(rt);
            self.frame.deinitInlineCall(rt.nativeAllocator(), rt);
        }
        rt.vm_stack.restore(self.arena_mark);
    }

    /// General teardown for frames whose stack, cold state, or storage escaped
    /// the common arena-backed shape.
    fn deinitGeneral(self: *Entry, ctx: *core.JSContext) void {
        self.deinitGeneralResources(ctx);
        ctx.runtime.vm_stack.restore(self.arena_mark);
    }

    fn deinitGeneralResources(self: *Entry, ctx: *core.JSContext) void {
        const rt = ctx.runtime;
        self.stack.deinit(rt);
        self.frame.deinitInlineCall(rt.nativeAllocator(), rt);
    }

    /// Successful tail replacement has already built and linked the target
    /// frame above this caller. Release the caller's values and heap-owned
    /// storage without rewinding the shared arena; that watermark is
    /// transferred to the replacement Entry.
    inline fn deinitForTailReplacement(self: *Entry, ctx: *core.JSContext) void {
        if (self.teardown.empty_leaf or self.teardown.exact_args_leaf or
            self.isForwardedLeaf())
            self.deinitGeneralResources(ctx)
        else if (self.canUseSimpleTeardown())
            self.deinitSimpleResources(ctx)
        else
            self.deinitGeneralResources(ctx);
    }
};

comptime {
    const expected_size: usize = 240;
    if (@sizeOf(Entry) != expected_size) @compileError(std.fmt.comptimePrint(
        "inline Entry layout drifted: expected {d} bytes, found {d}",
        .{ expected_size, @sizeOf(Entry) },
    ));
}

/// The mutable execution resources for one active bytecode level. `frame`
/// owns the authoritative FunctionBytecode pointer (`frame.function`); the operand
/// stack and catch slot stay separate only because their storage lifetimes
/// differ from the frame slab. The struct itself is a borrowed bundle.
pub const ExecutionLevel = struct {
    frame: *frame_mod.Frame,
    stack: *stack_mod.Stack,
    catch_target: *?usize,

    pub inline fn function(self: ExecutionLevel) *const bytecode.FunctionBytecode {
        return self.frame.function;
    }
};

/// Invocation-root state shared by the inline-frame Machine and the dispatch
/// driver. There is exactly one instance per `runWithArgsState` invocation;
/// Machine and Vm borrow it instead of mirroring the L0 frame/stack/catch
/// pointers and entry policy in parallel fields.
pub const L0State = struct {
    level: ExecutionLevel,
    is_eval_code: bool = false,
    eval_global_var_bindings: bool = false,
    direct_eval_vars_reach_global: bool = false,
    strict_unresolved_get_var: bool = false,
    generator_state: ?*core.Object = null,
    stop_on_yield: bool = false,
    stop_before_pc: ?usize = null,
    suspend_on_module_await: bool = false,
};

const entries_per_chunk: usize = 16;
const max_chunks: usize = 512;

/// A stack-local view over one contiguous segment of a Machine. The outer
/// view is frozen at a native fence while a synchronous callback installs a
/// live inner view above the native backtrace node. Nested native -> JS calls
/// therefore compose as independent segments instead of enumerating the same
/// outer Entry chain more than once.
pub const MachineBacktraceView = struct {
    machine: *const Machine,
    frozen_top: ?*Entry = null,
    bottom_exclusive: ?*Entry = null,
    include_l0: bool,
    live: bool = true,

    pub fn root(machine: *const Machine) MachineBacktraceView {
        return .{
            .machine = machine,
            .include_l0 = true,
        };
    }

    pub fn segment(machine: *const Machine, bottom_exclusive: ?*Entry) MachineBacktraceView {
        return .{
            .machine = machine,
            // A live segment reads Machine.top, never frozen_top. Nested
            // native reentry calls freeze before flipping `live`, so the
            // field is initialized before its first possible read.
            .frozen_top = if (comptime builtin.mode == .ReleaseFast) undefined else null,
            .bottom_exclusive = bottom_exclusive,
            .include_l0 = false,
        };
    }

    fn freeze(self: *MachineBacktraceView, top: ?*Entry) void {
        std.debug.assert(self.live);
        self.frozen_top = top;
        self.live = false;
    }

    fn thaw(self: *MachineBacktraceView) void {
        std.debug.assert(!self.live);
        self.frozen_top = null;
        self.live = true;
    }
};

fn resolveMachineBacktraceRange(
    machine: *const Machine,
    top: ?*Entry,
    bottom_exclusive: ?*Entry,
    include_l0: bool,
    index: usize,
) ?core.ActiveBacktraceSnapshot {
    var remaining = index;
    var cursor = top;
    while (cursor) |entry| {
        if (bottom_exclusive) |bottom| {
            if (entry == bottom) break;
        }
        if (consumeInlineThenPhysical(&entry.frame, &remaining)) |snap| return snap;
        if (entry.teardown.has_native_caller) {
            if (remaining == 0) return nativeBacktraceSnapshot(entry.native_caller);
            remaining -= 1;
        }
        cursor = entry.prev;
    }
    if (include_l0) {
        if (consumeInlineThenPhysical(machine.l0.level.frame, &remaining)) |snap| return snap;
    }
    return null;
}

fn consumeInlineThenPhysical(frame: *const frame_mod.Frame, remaining: *usize) ?core.ActiveBacktraceSnapshot {
    const small_inline = @import("small_inline.zig");
    var buf: [small_inline.max_depth]small_inline.InlinedSite = undefined;
    const extras = small_inline.logicalInlineFrames(frame.function, frame.pc -| 1, &buf);
    // Innermost first. Each enclosing level is at the call that entered the
    // level inside it, and the physical frame at the outermost call: the pc
    // itself lies in the appended callee body, past the caller's own code.
    for (extras, 0..) |site, level| {
        const expanded_pc = if (level == 0) frame.pc -| 1 else extras[level - 1].call_pc;
        if (remaining.* == 0) return small_inline.inlinedSnapshot(&site, expanded_pc);
        remaining.* -= 1;
    }
    if (remaining.* == 0) {
        var snapshot = exception_ops.frameBacktraceSnapshot(frame);
        if (extras.len != 0) snapshot.pc = extras[extras.len - 1].call_pc;
        return snapshot;
    }
    remaining.* -= 1;
    return null;
}

pub fn resolveMachineBacktraceView(data: ?*const anyopaque, index: usize) ?core.ActiveBacktraceSnapshot {
    const view: *const MachineBacktraceView = @ptrCast(@alignCast(data.?));
    const top = if (view.live) view.machine.top else view.frozen_top;
    return resolveMachineBacktraceRange(
        view.machine,
        top,
        view.bottom_exclusive,
        view.include_l0,
        index,
    );
}

fn nativeBacktraceSnapshot(function_value: core.JSValue) core.ActiveBacktraceSnapshot {
    return .{
        .function_name = core.atom.null_atom,
        .filename = core.atom.null_atom,
        .line_num = 0,
        .col_num = 0,
        .function_value = function_value,
        .is_native = true,
    };
}

/// Exec-owned authority published through `JSRuntime.execution.active_invocation`
/// for the lifetime of one `runWithArgsState`. Callback routing recovers it
/// from there rather than deriving execution authority from the observable
/// backtrace chain; the root walk reaches it through `engine_services`.
pub const ActiveInvocation = struct {
    machine: *Machine,
    current_backtrace_view: *MachineBacktraceView,
    previous: ?*ActiveInvocation = null,
};

/// Copy one 8-byte JSValue slot. AArch64 pins `ldr`/`str` so LLVM does not
/// widen the copy into a SIMD access.
pub inline fn copyValueSlotPinned(dst: *core.JSValue, src: *const core.JSValue) void {
    if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\ldr x9, [%[src]]
            \\str x9, [%[dst]]
            :
            : [src] "r" (src),
              [dst] "r" (dst),
            : .{ .x9 = true, .memory = true });
        return;
    }
    dst.* = src.*;
}

pub inline fn activeInvocation(rt: *core.JSRuntime) ?*ActiveInvocation {
    return rt.execution.active_invocation;
}

const NativeBoundaryValidation = if (builtin.mode == .Debug or builtin.mode == .ReleaseSafe) struct {
    stack_top: [*]core.JSValue,
    stack_len: usize,
    arena_mark: core.VmStackArena.Mark,
    call_depth: usize,
    native_call_depth: usize,
    stack_bytes: usize,
} else struct {};

/// One synchronous native -> bytecode transaction. It freezes the currently
/// visible Machine segment, pushes a callback-only segment above the native
/// frame, and records every execution budget that the callback must restore.
/// `push` is separate from `init` because the active frame borrows `self.view`
/// and therefore may only be wired after this scope reaches its final address.
pub const NativeBoundaryScope = struct {
    invocation: *ActiveInvocation,
    outer_view: *MachineBacktraceView,
    rt: *core.JSRuntime,
    view: MachineBacktraceView,
    frame: core.ActiveBacktraceFrame = undefined,
    fence_depth: usize,
    /// The outer dispatch level's register bundle at the fence, restored by
    /// `finish`/`deinit` (the callback re-enters the same resident
    /// `machine.vm`; see `tailcall_dispatch.Vm.EntryState`). A snapshot
    /// rather than a re-derivation from the Machine: the restore is eight
    /// independent forwarding-eligible loads instead of the
    /// machine -> top -> frame -> function -> code dependent chain.
    vm_entry: tailcall_dispatch.Vm.EntryState,
    /// The outer call site's pending window, if the callback re-entered
    /// while that site was mid-retreat (a weak-handle callback running
    /// `callFunction` from a collection inside the push). The callback's own
    /// calls overwrite and retire the Machine's single cell.
    pending_call_region: stack_mod.PendingCallRegion,
    validation: NativeBoundaryValidation,

    /// The idle-machine fence (the embedder's resident host invocation at
    /// depth 0) has its own transaction type, `IdleBoundaryScope`: it needs
    /// none of the state below.
    pub fn init(invocation: *ActiveInvocation) NativeBoundaryScope {
        const machine = invocation.machine;
        return .{
            .invocation = invocation,
            .outer_view = invocation.current_backtrace_view,
            // `machine.vm.rt` (resident, one load) rather than
            // `machine.ctx.runtime` (machine -> ctx -> runtime, two dependent
            // loads in front of every boundary scope).
            .rt = machine.vm.rt,
            .view = MachineBacktraceView.segment(machine, machine.top),
            .fence_depth = machine.depth,
            .vm_entry = machine.vm.saveEntryState(),
            .pending_call_region = machine.pending_call_region,
            .validation = if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) blk: {
                const stack = machine.currentLevel().stack;
                break :blk .{
                    .stack_top = stack.topPtr(),
                    .stack_len = stack.len(),
                    .arena_mark = machine.ctx.runtime.vm_stack.mark(),
                    .call_depth = machine.ctx.runtime.stack.call_depth,
                    .native_call_depth = machine.ctx.runtime.stack.native_call_depth,
                    .stack_bytes = machine.ctx.runtime.stack.bytecode_bytes,
                };
            } else .{},
        };
    }

    /// `init` + `push`, writing the scope where it lives. Built as a value
    /// and then copied, the scope's fields were stored one by one and read
    /// straight back as overlapping 16-byte blocks the stores could not
    /// forward to -- a stall on every callback a builtin makes.
    pub inline fn begin(self: *NativeBoundaryScope, invocation: *ActiveInvocation) void {
        const machine = invocation.machine;
        self.invocation = invocation;
        self.outer_view = invocation.current_backtrace_view;
        self.rt = machine.vm.rt;
        self.view = MachineBacktraceView.segment(machine, machine.top);
        self.fence_depth = machine.depth;
        self.vm_entry = machine.vm.saveEntryState();
        self.pending_call_region = machine.pending_call_region;
        self.validation = if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) blk: {
            const stack = machine.currentLevel().stack;
            break :blk .{
                .stack_top = stack.topPtr(),
                .stack_len = stack.len(),
                .arena_mark = machine.ctx.runtime.vm_stack.mark(),
                .call_depth = machine.ctx.runtime.stack.call_depth,
                .native_call_depth = machine.ctx.runtime.stack.native_call_depth,
                .stack_bytes = machine.ctx.runtime.stack.bytecode_bytes,
            };
        } else .{};
        self.push();
    }

    pub fn push(self: *NativeBoundaryScope) void {
        self.outer_view.freeze(self.view.bottom_exclusive);
        self.frame = .{
            .data = &self.view,
            .resolver = resolveMachineBacktraceView,
        };
        self.rt.execution.pushBacktrace(&self.frame);
        self.invocation.current_backtrace_view = &self.view;
    }

    pub fn deinit(self: *NativeBoundaryScope) void {
        const machine = self.invocation.machine;
        if (machine.depth > self.fence_depth) {
            machine.discardToDepth(self.fence_depth);
        }
        std.debug.assert(machine.depth == self.fence_depth);
        std.debug.assert(machine.top == self.view.bottom_exclusive);
        if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
            const stack = machine.currentLevel().stack;
            std.debug.assert(stack.len() == self.validation.stack_len);
            std.debug.assert(stack.topPtr() == self.validation.stack_top);
            const mark = machine.ctx.runtime.vm_stack.mark();
            std.debug.assert(mark.chunk == self.validation.arena_mark.chunk);
            std.debug.assert(mark.used == self.validation.arena_mark.used);
            std.debug.assert(machine.ctx.runtime.stack.call_depth == self.validation.call_depth);
            std.debug.assert(machine.ctx.runtime.stack.native_call_depth == self.validation.native_call_depth);
            std.debug.assert(machine.ctx.runtime.stack.bytecode_bytes == self.validation.stack_bytes);
        }

        machine.vm.restoreEntryState(&self.vm_entry);
        machine.pending_call_region = self.pending_call_region;
        self.popBacktrace();
    }

    /// Successful callback completion has already popped exactly to the
    /// native fence. Keep that common leg branch-free in ReleaseFast; the
    /// error-only `deinit` path above retains bounded defensive cleanup.
    pub fn finish(self: *NativeBoundaryScope) void {
        const machine = self.invocation.machine;
        std.debug.assert(machine.depth == self.fence_depth);
        std.debug.assert(machine.top == self.view.bottom_exclusive);
        if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
            const stack = machine.currentLevel().stack;
            std.debug.assert(stack.len() == self.validation.stack_len);
            std.debug.assert(stack.topPtr() == self.validation.stack_top);
            const mark = machine.ctx.runtime.vm_stack.mark();
            std.debug.assert(mark.chunk == self.validation.arena_mark.chunk);
            std.debug.assert(mark.used == self.validation.arena_mark.used);
            std.debug.assert(machine.ctx.runtime.stack.call_depth == self.validation.call_depth);
            std.debug.assert(machine.ctx.runtime.stack.native_call_depth == self.validation.native_call_depth);
            std.debug.assert(machine.ctx.runtime.stack.bytecode_bytes == self.validation.stack_bytes);
        }
        machine.vm.restoreEntryState(&self.vm_entry);
        machine.pending_call_region = self.pending_call_region;
        self.popBacktrace();
    }

    /// Between two callbacks of a session (`call_runtime.BoundarySession`):
    /// the callback popped to the fence, and the outer site's pending window
    /// is the one thing a collection reads before the next call.
    pub inline fn settle(self: *NativeBoundaryScope) void {
        const machine = self.invocation.machine;
        std.debug.assert(machine.depth == self.fence_depth);
        std.debug.assert(machine.top == self.view.bottom_exclusive);
        machine.pending_call_region = self.pending_call_region;
    }

    /// This scope's segment is `invocation`'s innermost one: no fence was
    /// opened above it and left open.
    pub inline fn isInnermostOf(self: *const NativeBoundaryScope, invocation: *const ActiveInvocation) bool {
        return invocation.current_backtrace_view == &self.view;
    }

    pub inline fn isInnermost(self: *const NativeBoundaryScope) bool {
        return self.isInnermostOf(self.invocation);
    }

    /// No session is idle directly beneath the caller. An idle session is
    /// the only way a segment other than the root stays innermost with no
    /// frame in it; a second session opened on top of one could be closed
    /// after it, out of order.
    pub inline fn sessionAdmissible(invocation: *const ActiveInvocation) bool {
        const view = invocation.current_backtrace_view;
        return view.include_l0 or view.bottom_exclusive != invocation.machine.top;
    }

    /// The two facts the bounded-unwind driver needs from a scope
    /// (`zjs_vm.runActiveInvocationAfterNativeBoundaryError`), so the driver
    /// takes two scalars instead of a pointer to the whole transaction.
    pub inline fn fenceDepth(self: *const NativeBoundaryScope) usize {
        return self.fence_depth;
    }

    pub inline fn expectedTop(self: *const NativeBoundaryScope) ?*Entry {
        return self.view.bottom_exclusive;
    }

    inline fn popBacktrace(self: *NativeBoundaryScope) void {
        if (comptime builtin.mode == .ReleaseFast) {
            // Successful and error exits both unlink this stack-local node
            // permanently. Avoid clearing dead fields on the ReleaseFast hot
            // leg; the next freeze overwrites `frozen_top`, and a live view
            // never reads it.
            self.rt.execution.popBacktrace(&self.frame);
            self.invocation.current_backtrace_view = self.outer_view;
            self.outer_view.live = true;
        } else {
            const machine = self.invocation.machine;
            machine.ctx.runtime.execution.popBacktrace(&self.frame);
            self.invocation.current_backtrace_view = self.outer_view;
            self.outer_view.thaw();
        }
    }
};

/// Idle-machine twin of `NativeBoundaryScope`: the embedder's resident host
/// invocation at depth 0 (`call_site.HostInvocation`). Nothing is
/// suspended in a native frame, so there is no `Vm.EntryState` to snapshot;
/// the invocation's own bottom-less root view already enumerates exactly the
/// callback segment, so no nested backtrace node is installed either; and the
/// fence depth is 0 by construction. The retired `NativeBoundaryScope.initIdle`
/// skipped the work -- what it could not skip was BUILDING the 200-byte
/// transaction on the stack (measured: 11 instructions of stores and one
/// constant-true branch per embedder crossing) only for `finish` to read two
/// words back out. This carries the one field the error leg needs.
pub const IdleBoundaryScope = struct {
    invocation: *ActiveInvocation,

    pub inline fn init(invocation: *ActiveInvocation) IdleBoundaryScope {
        std.debug.assert(invocation.machine.depth == 0);
        std.debug.assert(invocation.current_backtrace_view.live and
            invocation.current_backtrace_view.bottom_exclusive == null);
        return .{ .invocation = invocation };
    }

    /// `NativeBoundaryScope.begin`'s counterpart: `init` + `push` in place.
    pub inline fn begin(self: *IdleBoundaryScope, invocation: *ActiveInvocation) void {
        self.* = init(invocation);
        self.push();
    }

    pub inline fn fenceDepth(_: *const IdleBoundaryScope) usize {
        return 0;
    }

    pub inline fn expectedTop(_: *const IdleBoundaryScope) ?*Entry {
        return null;
    }

    pub inline fn push(_: *IdleBoundaryScope) void {}

    pub inline fn finish(self: *IdleBoundaryScope) void {
        std.debug.assert(self.invocation.machine.depth == 0);
    }

    /// Error leg only: discard whatever the failed callback segment left
    /// above the fence. Never inlined into the crossing.
    pub noinline fn deinit(self: *IdleBoundaryScope) void {
        const machine = self.invocation.machine;
        if (machine.depth > 0) machine.discardToDepth(0);
        std.debug.assert(machine.depth == 0);
    }
};

/// The lean native-boundary frame (native-boundary design section 6): a
/// site-owned Entry whose geometry and every invariant field are decided once
/// (`init`), so a call pays only the arena carve, the argument copy, the
/// arena-dependent window fields, one depth/bytes increment and the chain
/// link -- and the fence return (`Machine.popReturnedNativeBoundary`, lean
/// arm) only the arena restore, the budget release and the unlink. Shapes:
/// the published empty leaf and the exact-args leaf (the two warm
/// native-boundary constructors); everything else keeps the generic push.
/// The Entry lives in the CallSite, not in the Machine's chunk array; it is
/// linked through `prev`/`top` like any other Entry, so the GC root walk,
/// backtraces, unwind and tail-call reuse see an ordinary simple frame.
pub const LeanFrame = struct {
    /// `continuation_payload` value that marks a live lean frame for the
    /// fence return arm (every other native-boundary frame carries 0).
    pub const marker: u32 = 1;

    entry: Entry,
    planned_stack_bytes: usize,
    /// Declared parameter window (0 for the empty leaf, `arg_count` for the
    /// exact-args leaf); the operand stack follows it in the carve.
    frame_arg_count: usize,
    total_words: usize,
    /// Reentrancy guard: a site called again while its frame is live (the
    /// callback re-entered the same host site) takes the generic push.
    in_use: bool = false,

    /// The template is intact: a tail call inside the callee that reused the
    /// physical Entry rebuilt it as a generic frame and cleared the marker
    /// (`adoptContinuation`); the owner must re-initialize before reuse.
    pub inline fn isIntact(self: *const LeanFrame) bool {
        return self.entry.continuation_payload == marker;
    }

    /// Initialize in place (an optional returned by value would copy the
    /// 300-byte frame through q registers). Returns false when the shape is
    /// not lean-eligible.
    pub inline fn initInPlace(lean: *LeanFrame, rt: *core.JSRuntime, target: *const InlineTarget) bool {
        const function = target.fb;
        const execution = target.call_facts.execution;
        if (!Machine.nativeBoundarySimpleEligible(target)) return false;
        if (function.openVarRefCount() != 0) return false;
        const empty_leaf = execution.simple_inline_empty_leaf or execution.raw_this_inline_empty_leaf;
        if (!empty_leaf and execution.exact_args_leaf_kind == .none) return false;
        const frame_arg_count: usize = if (empty_leaf) 0 else @intCast(function.arg_count);
        const stack_count = @as(usize, function.stack_size) + 1;
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, 0, true);
        const captures = target.captureSlice();
        if (empty_leaf and captures.len != 0) return false;
        lean.planned_stack_bytes = planned_stack_bytes;
        lean.frame_arg_count = frame_arg_count;
        lean.total_words = frame_arg_count + stack_count;
        lean.in_use = false;
        const entry = &lean.entry;
        entry.return_action = .native_boundary;
        entry.continuation_payload = marker;
        entry.catch_target = null;
        entry.arena_mark = undefined;
        entry.frame = .{
            .function = function,
            .this_value = target.this_value,
            .current_function = target.callable,
            .actual_arg_count = 0,
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .locals = &.{},
            .args = &.{},
            .var_refs = captures,
            .storage_values = &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = .borrowed,
            },
        };
        // Geometry that never changes per call: the argument window length
        // and the operand-stack capacity (the pointers are carved per call).
        entry.frame.args = @as([*]core.JSValue, undefined)[0..frame_arg_count];
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, @as([*]core.JSValue, undefined)[0..stack_count]);
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        entry.native_caller = core.JSValue.undefinedValue();
        entry.prev = null;
        return true;
    }
};

pub const Machine = struct {
    async_completions: Store = .{},
    ctx: *core.JSContext,
    output: ?*std.Io.Writer,
    global: *core.Object,
    /// Borrowed invocation root, used when the inline chain reaches depth 0.
    /// Mutable because the generator shell it holds is a ROOT: a copying
    /// young generation relocates that object and writes the new address back
    /// through this slot. A `*const` view made the slot read-only, and the
    /// shell's continuation was then reached through a stale pointer.
    l0: *L0State,
    /// Chunked entry storage; only the first `chunk_count` slots are valid.
    /// The chunk-pointer array is heap-allocated lazily on the first inline
    /// push (capacity `max_chunks`), so a Machine that never pushes carries
    /// only a 16-byte empty slice instead of a 4 KiB inline array.
    chunks: []*[entries_per_chunk]Entry = &.{},
    chunk_count: usize = 0,
    depth: usize = 0,
    /// Current (innermost) live Entry, or null at depth 0 — qjs
    /// `rt->current_stack_frame`. All frame ADDRESSES come
    /// from this pointer and the `Entry.prev` chain; `depth` stays purely
    /// for accounting (L0 boundary tests, backtrace length, slot reuse).
    /// Maintained in lockstep with `depth` by pushFrame/popFrame.
    top: ?*Entry = null,
    /// The in-flight call's operand window, published by the call site's
    /// `Stack.retreatToCallRegion*` and read back by
    /// `traceMachine` (see `stack.PendingCallRegion`).
    /// Within one dispatch segment only the innermost call site can be
    /// mid-retreat; a host callback that re-enters the same Machine runs in a
    /// new segment, and `NativeBoundaryScope` saves and restores the outer
    /// segment's window around it.
    pending_call_region: stack_mod.PendingCallRegion = .{},
    /// The resident dispatch-loop register bundle (native-boundary design
    /// section 6.2). `zjs_vm.runTC` used to build a fresh 24-field `Vm` on
    /// the C stack for every entry -- 84 instructions per builtin callback
    /// or embedder call. The bundle now lives here: invariant fields are
    /// written once by `init`/`retarget`, each entry publishes only the
    /// per-level fields, and a nested native boundary saves/restores those
    /// through `NativeBoundaryScope`. Layout of the bundle itself is the
    /// measured one in tailcall_dispatch.zig.
    vm: tailcall_dispatch.Vm,
    pub fn init(ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object, l0: *L0State) Machine {
        if (comptime builtin.is_test) TestMetricStorage.metrics.machine_inits += 1;
        // `global` is cached untraced here and in the Vm: realm globals are
        // built with the nursery suspended and never move.
        std.debug.assert(!core.gc.Registry.isNurseryHeader(global.gcHeader()));
        var machine: Machine = .{
            .ctx = ctx,
            .output = output,
            .global = global,
            .l0 = l0,
            .pending_call_region = .{},
            .vm = undefined,
        };
        machine.vm.initResident(ctx, output, global);
        return machine;
    }

    /// Re-target an idle machine to another context of the same runtime
    /// (the resident host invocation is per runtime).
    /// A `callFunction` / `CallSite` loop re-acquires the resident host
    /// invocation for the SAME (ctx, global, output) on every call; the
    /// re-target is then five dead stores, so it is guarded.
    pub inline fn alreadyTargets(self: *const Machine, ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object) bool {
        return self.ctx == ctx and self.global == global and self.output == output;
    }

    pub fn retarget(self: *Machine, ctx: *core.JSContext, output: ?*std.Io.Writer, global: *core.Object) void {
        std.debug.assert(self.depth == 0);
        self.ctx = ctx;
        self.global = global;
        self.output = output;
        self.vm.retarget(ctx, output, global);
    }

    /// Free the chunk storage of an idle machine through that runtime's
    /// native allocator (the resident host invocation may outlive the
    /// JSContext its `ctx` field last pointed at).
    pub fn deinitStorage(self: *Machine, rt: *core.JSRuntime) void {
        std.debug.assert(self.depth == 0);
        self.async_completions.deinit(rt);
        if (self.chunk_count != 0 and rt.execution.spare_frame_storage == null) {
            // Hand the table and its first chunk to the next Machine.
            for (self.chunks[1..self.chunk_count]) |chunk| rt.nativeAllocator().destroy(chunk);
            rt.execution.spare_frame_storage = .{ .ptr = @ptrCast(self.chunks.ptr), .retire = retireSpareFrameStorage };
            self.chunk_count = 0;
            self.chunks = &.{};
            return;
        }
        for (self.chunks[0..self.chunk_count]) |chunk| {
            rt.nativeAllocator().destroy(chunk);
        }
        self.chunk_count = 0;
        if (self.chunks.len != 0) {
            rt.nativeAllocator().free(self.chunks);
            self.chunks = &.{};
        }
    }

    /// The spare is a full chunk table whose slot 0 holds one chunk.
    fn retireSpareFrameStorage(rt: *core.JSRuntime, ptr: *anyopaque) void {
        const table: [*]*[entries_per_chunk]Entry = @ptrCast(@alignCast(ptr));
        rt.nativeAllocator().destroy(table[0]);
        const slots: []*[entries_per_chunk]Entry = table[0..max_chunks];
        rt.nativeAllocator().free(slots);
    }

    /// Drains any leftover inline frames (error propagation out of the
    /// dispatch loop without a catch handler) and releases chunk storage.
    pub inline fn deinit(self: *Machine) void {
        // A Machine that never pushed an inline frame, grew chunk storage or
        // began an async completion owns nothing: most generator resumes and
        // leaf host->JS calls end here.
        if (self.depth == 0 and self.chunk_count == 0 and self.chunks.len == 0 and self.async_completions.chunks == null) {
            std.debug.assert(self.async_completions.count == 0);
            return;
        }
        self.deinitSlow();
    }

    noinline fn deinitSlow(self: *Machine) void {
        while (self.depth > 0) {
            var continuation = self.popFrame();
            if (continuation.action == .async_complete) self.async_completions.release(continuation.payload);
            continuation.deinit();
        }
        self.deinitStorage(self.ctx.runtime);
    }

    /// The current Entry — the cached `top` pointer (qjs reads
    /// `rt->current_stack_frame` directly, quickjs.c), NOT re-derived
    /// from the depth index: `entryAt`'s chunk math costs a umaddl chain on
    /// every use, and qjs never computes a frame address from an index.
    pub fn topEntry(self: *Machine) *Entry {
        std.debug.assert(self.depth > 0);
        return self.top.?;
    }

    /// Load the current execution resources without materializing a 24-byte
    /// aggregate. This shape is load-bearing for the tail-call driver, which
    /// refreshes these caches on every reused frame.
    pub inline fn loadCurrentLevel(
        self: *Machine,
        frame: **frame_mod.Frame,
        stack: **stack_mod.Stack,
        catch_target: **?usize,
    ) void {
        if (self.depth == 0) {
            frame.* = self.l0.level.frame;
            stack.* = self.l0.level.stack;
            catch_target.* = self.l0.level.catch_target;
        } else {
            const entry = self.topEntry();
            frame.* = &entry.frame;
            stack.* = &entry.stack;
            catch_target.* = &entry.catch_target;
        }
    }

    /// Borrowed current-level view for cold setup, return, and unwind paths.
    pub inline fn currentLevel(self: *Machine) ExecutionLevel {
        var level: ExecutionLevel = undefined;
        self.loadCurrentLevel(&level.frame, &level.stack, &level.catch_target);
        return level;
    }

    pub inline fn entryAt(self: *Machine, index: usize) *Entry {
        return &self.chunks[index / entries_per_chunk][index % entries_per_chunk];
    }

    fn acquireSlot(self: *Machine, global: *core.Object) HostError!*Entry {
        const index = self.depth;
        const chunk_index = index / entries_per_chunk;
        if (chunk_index < self.chunk_count) return self.entryAt(index);
        return self.acquireSlotSlow(global, index, chunk_index);
    }

    /// Allocate the first slot in a new chunk, or report logical stack
    /// exhaustion.  Once a depth has been visited, `acquireSlot` stays entirely
    /// on its pointer-arithmetic fast arm; keeping allocation/error construction
    /// here prevents their register pressure from entering every call frame.
    noinline fn acquireSlotSlow(self: *Machine, global: *core.Object, index: usize, chunk_index: usize) HostError!*Entry {
        if (chunk_index >= max_chunks) {
            // QuickJS throws InternalError "stack overflow" for call-depth
            // exhaustion (JS_ThrowStackOverflow at the JS_CallInternal guard,
            // quickjs.c), not a RangeError.
            _ = try exception_ops.throwInternalErrorMessage(self.ctx, global, "stack overflow");
            return error.StackOverflow;
        }
        if (self.chunks.len == 0) {
            if (self.ctx.runtime.execution.spare_frame_storage) |spare| {
                // Adopt what the last Machine left: its table and one chunk.
                // The slots hold stale frames, exactly like slots this
                // Machine has already popped.
                self.ctx.runtime.execution.spare_frame_storage = null;
                const table: [*]*[entries_per_chunk]Entry = @ptrCast(@alignCast(spare.ptr));
                self.chunks = table[0..max_chunks];
                self.chunk_count = 1;
                // Still one chunk acquired by this Machine, whoever paid for it.
                if (comptime builtin.is_test) TestMetricStorage.metrics.entry_chunk_allocations += 1;
            } else {
                self.chunks = try self.ctx.runtime.nativeAllocator().alloc(*[entries_per_chunk]Entry, max_chunks);
            }
        }
        // `depth` also counts lean entries, which live in their CallSite
        // rather than a slot, so a run of them can move `index` past chunks
        // never allocated: allocate every chunk up to this one.
        while (self.chunk_count <= chunk_index) {
            const chunk = try self.ctx.runtime.nativeAllocator().create([entries_per_chunk]Entry);
            if (comptime builtin.is_test) TestMetricStorage.metrics.entry_chunk_allocations += 1;
            // Pre-define each slot's `frame.var_refs` so the warm borrowed-
            // iterator constructor's store-elision compare
            // (`finishBorrowedIteratorFrame`) reads defined memory even on a
            // slot's first-ever push. Everything else in a virgin Entry stays
            // undefined until its first constructor writes it.
            for (chunk) |*virgin| virgin.frame.var_refs = &.{};
            self.chunks[self.chunk_count] = chunk;
            self.chunk_count += 1;
        }
        return self.entryAt(index);
    }

    /// A compact view of the receiver/callable/argument window consumed by a
    /// new frame. Both caller-stack and temporary-owned sources use the same
    /// pointer + packed metadata representation; this avoids a 32-byte tagged
    /// union at the hottest setup boundary while retaining the ownership bit.
    pub const ArgsSource = struct {
        const Metadata = packed struct(u64) {
            arg_count: u62,
            has_receiver: bool,
            moved: bool,
        };

        /// First source slot. For caller-stack sources the caller has already
        /// retreated the Stack's authoritative top to this pointer, leaving
        /// the source window addressable in backing capacity during transfer.
        values: [*]core.JSValue,
        metadata: Metadata,

        fn initStack(start: [*]core.JSValue, argc: u16, has_receiver: bool) ArgsSource {
            return ArgsSource.init(start, argc, has_receiver, false);
        }

        fn initMoved(moved_values: []core.JSValue, has_receiver: bool) ArgsSource {
            const binding_count = 1 + @as(usize, @intFromBool(has_receiver));
            std.debug.assert(moved_values.len >= binding_count);
            return ArgsSource.init(moved_values.ptr, moved_values.len - binding_count, has_receiver, true);
        }

        fn init(values: [*]core.JSValue, arg_count: usize, has_receiver: bool, moved: bool) ArgsSource {
            return .{
                .values = values,
                .metadata = .{
                    .arg_count = @intCast(arg_count),
                    .has_receiver = has_receiver,
                    .moved = moved,
                },
            };
        }

        inline fn valueCount(self: ArgsSource) usize {
            return self.argCount() + 1 + @as(usize, @intFromBool(self.metadata.has_receiver));
        }

        inline fn slice(self: ArgsSource) []core.JSValue {
            return self.values[0..self.valueCount()];
        }

        inline fn argCount(self: ArgsSource) usize {
            return @intCast(self.metadata.arg_count);
        }
    };

    const FrameSetupPath = enum {
        generic,
        /// `pushCall` already proved both exact plain simple shapes false.
        /// Method, padded, snapshot, and general setup remain authoritative.
        generic_after_exact_plain,
        moved_method,
        borrowed_iterator,
    };

    /// Push an inline call frame for `target`. Shared between plain inline
    /// calls (`pushCall`) and tail-call frame reuse (`tailCallReuse`).
    /// `target` rides by pointer end-to-end (qjs OP_call passes only the 16B
    /// func_obj; nothing struct-sized is copied per call).
    /// Returns the new top entry so the caller can enter it directly — qjs's
    /// callee frame address is the `alloca` result already in a register
    ///; re-deriving it from the depth index (`topEntry`)
    /// would redo the chunk multiply for nothing.
    fn pushFrame(
        self: *Machine,
        comptime setup_path: FrameSetupPath,
        comptime stack_preflighted: bool,
        comptime copy_argv: bool,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
    ) align(64) HostError!*Entry {
        // Keep the release token independent of target/source ownership:
        // setup failure may destroy the callable (and its FunctionBytecode)
        // before this function's accounting errdefer runs.
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            target.fb,
            source.argCount(),
            copy_argv,
        );
        if (stack_preflighted) {
            std.debug.assert(!copy_argv);
            vm_opcodes.commitInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        } else {
            vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes) catch |err| {
                cleanupStackSource(source);
                return err;
            };
        }
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        const entry = self.acquireSlot(global) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        // Generic calls own an ordinary `.next` continuation immediately.
        // The moved and borrowed-iterator instances are reached only through
        // scoped push helpers, which publish their real action/payload after
        // setup succeeds. Until then the Entry is unlinked, so
        // initializing `.next/0` here merely writes two values that its sole
        // owner overwrites before any read.
        if (setup_path == .generic or setup_path == .generic_after_exact_plain) {
            entry.return_action = .next;
            entry.continuation_payload = 0;
        }
        if (setup_path == .borrowed_iterator) {
            try setupBorrowedIteratorEntry(self.ctx, entry, target);
        } else if (setup_path == .moved_method) {
            if (methodSimpleInlineMode(target, source)) |mode| switch (mode) {
                inline .moved_exact, .moved_padded, .moved_snapshot_exact, .moved_snapshot_padded => |moved| try setupSimpleInlineEntryDispatch(comptime moved.shape(), self.ctx, global, entry, target, source),
                .stack_exact, .stack_padded, .stack_snapshot_exact, .stack_snapshot_padded => unreachable,
            } else {
                try setupInlineEntry(self.ctx, global, entry, target, source);
            }
        } else if (setup_path == .generic_after_exact_plain) {
            try setupFallbackInlineEntry(self.ctx, global, entry, target, source);
        } else if (isSimpleInlineFrame(target, source)) {
            try setupSimpleInlineEntryDispatch(.{}, self.ctx, global, entry, target, source);
        } else if (isStrictSimpleInlineFrame(false, target, source)) {
            try setupSimpleInlineEntryDispatch(.{ .strict_this = true }, self.ctx, global, entry, target, source);
        } else {
            try setupFallbackInlineEntry(self.ctx, global, entry, target, source);
        }
        entry.teardown.copy_argv = copy_argv;
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);
        // Link the new frame into the chain — qjs `sf->prev_frame =
        // rt->current_stack_frame; rt->current_stack_frame = sf;`
        self.linkEntryCounted(entry);
        return entry;
    }

    /// True when the frame takes the straight-line `setupSimpleInlineEntry` path:
    /// a sloppy plain call (no receiver, undefined frame `this` → global)
    /// with simple parameters (no original-args snapshot), no global-var rebinds,
    /// args that can be borrowed in place, and all-cell closure captures
    /// (borrowable as `var_refs`). Each rejected condition is exactly a branch
    /// the lean path elides; method, moved-method, arity-padding, and snapshot
    /// variants are selected by the outlined fallback. Arrow lexical `this`
    /// remains an ordinary capture cell and does not affect frame eligibility;
    /// `setupInlineEntry` remains authoritative for non-simple parameters.
    fn isSimpleInlineFrame(target: *const InlineTarget, source: ArgsSource) bool {
        const function = target.fb;
        const execution = target.call_facts.execution;
        // fb-derived half (normal, sloppy, simple params, no
        // global-var rebinds) is precomputed during FunctionBytecode finalization:
        // one byte test instead of ~6 scattered FunctionBytecode bool loads
        // (the `ldrb [fb,#…]` cluster that dominated op_call). The remaining
        // checks below depend on the call site, not the bytecode.
        if (!execution.simple_inline_eligible) return false;
        if (source.metadata.moved) return false; // tail-call reuse keeps the general path
        if (source.metadata.has_receiver) return false;
        if (!target.this_value.is(.undefined_value)) return false;
        if (!canBorrowSourceArgs(function, source)) return false;
        // No captures check: `[]*core.VarRef` makes "every capture is a cell"
        // a type invariant (qjs js_closure2 slots are always JSVarRef*,
        // quickjs.c) — the allCapturesAreCellsCached memo and its
        // per-closure header-load loop are deleted by the phase-D flip.
        return true;
    }

    /// Compile-time shape of a simple inline frame. Every field is one
    /// branch the specialised setup body resolves at instantiation; the
    /// instantiation set is exactly the set of distinct literals below.
    const FrameShape = struct {
        strict_this: bool = false,
        snapshot_args: bool = false,
        pad_args: bool = false,
        method_receiver: bool = false,
        move_args: bool = false,
        constructor_this: bool = false,
    };

    const PaddedSimpleInlineMode = enum {
        sloppy,
        strict,
        strict_snapshot,

        fn shape(self: PaddedSimpleInlineMode) FrameShape {
            return switch (self) {
                .sloppy => .{ .pad_args = true },
                .strict => .{ .strict_this = true, .pad_args = true },
                .strict_snapshot => .{ .strict_this = true, .snapshot_args = true, .pad_args = true },
            };
        }
    };

    const MethodSimpleInlineMode = enum {
        stack_exact,
        stack_padded,
        stack_snapshot_exact,
        stack_snapshot_padded,
        moved_exact,
        moved_padded,
        moved_snapshot_exact,
        moved_snapshot_padded,

        fn shape(self: MethodSimpleInlineMode) FrameShape {
            return switch (self) {
                .stack_exact => .{ .method_receiver = true },
                .stack_padded => .{ .pad_args = true, .method_receiver = true },
                .stack_snapshot_exact => .{ .snapshot_args = true, .method_receiver = true },
                .stack_snapshot_padded => .{ .snapshot_args = true, .pad_args = true, .method_receiver = true },
                .moved_exact => .{ .method_receiver = true, .move_args = true },
                .moved_padded => .{ .pad_args = true, .method_receiver = true, .move_args = true },
                .moved_snapshot_exact => .{ .snapshot_args = true, .method_receiver = true, .move_args = true },
                .moved_snapshot_padded => .{ .snapshot_args = true, .pad_args = true, .method_receiver = true, .move_args = true },
            };
        }

        /// Constructor frames use the method prologue with `constructor_this`.
        fn constructorShape(self: MethodSimpleInlineMode) FrameShape {
            var result = self.shape();
            result.constructor_this = true;
            return result;
        }
    };

    /// Select the qjs `argc < arg_count` twin of a simple frame. qjs does not
    /// switch to a second frame constructor for this case: it prefixes the
    /// existing alloca region with `arg_count` slots, moves the supplied argv,
    /// and fills the missing tail with undefined.
    /// Keep this call-site-dependent classification in the outlined fallback
    /// so exact-arity `pushFrame` retains its established hot shape.
    fn paddedSimpleInlineMode(target: *const InlineTarget, source: ArgsSource) ?PaddedSimpleInlineMode {
        const function = target.fb;
        const execution = target.call_facts.execution;
        if (source.metadata.moved or source.metadata.has_receiver) return null;
        if (!target.this_value.is(.undefined_value)) return null;
        if (source.argCount() >= function.arg_count) return null;
        if (execution.simple_inline_eligible) return .sloppy;
        if (execution.strict_simple_inline_eligible) return .strict;
        if (execution.strict_simple_snapshot_inline_eligible) return .strict_snapshot;
        return null;
    }

    /// Select a simple frame for `[receiver, callable, args...]`, whether the
    /// region still occupies the caller stack or was moved aside for a Proxy
    /// continuation/tail-call reuse. Object and primitive receivers both
    /// transfer verbatim: qjs stores raw `this_obj` in this same
    /// JS_CallInternal frame and performs sloppy substitution or boxing only
    /// at OP_push_this.
    fn methodSimpleInlineMode(target: *const InlineTarget, source: ArgsSource) ?MethodSimpleInlineMode {
        const function = target.fb;
        const execution = target.call_facts.execution;
        if (!source.metadata.has_receiver) return null;
        if (!target.this_value.same(source.values[0])) return null;

        const snapshot = execution.strict_simple_snapshot_inline_eligible;
        const no_snapshot = execution.simple_inline_eligible or execution.strict_simple_inline_eligible;
        if (!snapshot and !no_snapshot) return null;
        const padded = source.argCount() < function.arg_count;
        return if (!source.metadata.moved)
            if (snapshot)
                if (padded) .stack_snapshot_padded else .stack_snapshot_exact
            else if (padded)
                .stack_padded
            else
                .stack_exact
        else if (snapshot)
            if (padded) .moved_snapshot_padded else .moved_snapshot_exact
        else if (padded)
            .moved_padded
        else
            .moved_exact;
    }

    /// Strict-mode twin of `isSimpleInlineFrame`. qjs uses the same
    /// JS_CallInternal frame layout for strict and sloppy functions; the only
    /// plain-call difference is that strict preserves undefined `this` while
    /// sloppy substitutes the realm global. A separate precomputed flag and
    /// setup instantiation keep that choice off the established sloppy path.
    fn isStrictSimpleInlineFrame(comptime snapshot_args: bool, target: *const InlineTarget, source: ArgsSource) bool {
        const function = target.fb;
        const execution = target.call_facts.execution;
        const eligible = if (snapshot_args)
            execution.strict_simple_snapshot_inline_eligible
        else
            execution.strict_simple_inline_eligible;
        if (!eligible) return false;
        if (source.metadata.moved or source.metadata.has_receiver) return false;
        if (!target.this_value.is(.undefined_value)) return false;
        if (!canBorrowSourceArgs(function, source)) return false;
        return true;
    }

    /// Keep the arguments-snapshot specialization out of `pushFrame`: it is
    /// cold relative to the established sloppy and strict/no-arguments paths,
    /// and inlining its eligibility block grew the common dispatcher by 84B.
    /// All setup callees are noinline and this function only returns their
    /// result, allowing ReleaseFast to use a tail branch rather than another
    /// frame.
    noinline fn setupFallbackInlineEntry(ctx: *core.JSContext, global: *core.Object, entry: *Entry, target: *const InlineTarget, source: ArgsSource) HostError!void {
        if (methodSimpleInlineMode(target, source)) |mode| switch (mode) {
            inline else => |m| return setupSimpleInlineEntryDispatch(comptime m.shape(), ctx, global, entry, target, source),
        };
        if (paddedSimpleInlineMode(target, source)) |mode| switch (mode) {
            inline else => |m| return setupSimpleInlineEntryDispatch(comptime m.shape(), ctx, global, entry, target, source),
        };
        if (isStrictSimpleInlineFrame(true, target, source)) {
            return setupSimpleInlineEntryDispatch(.{ .strict_this = true, .snapshot_args = true }, ctx, global, entry, target, source);
        }
        return setupInlineEntry(ctx, global, entry, target, source);
    }

    /// JSValue slots occupied by `n` open var-ref cells. The zero arm stays
    /// so a known-empty window does not emit the rounding multiply.
    inline fn openVarRefValueSlots(n: usize) usize {
        if (n == 0) return 0;
        return (n * @sizeOf(?*core.VarRef) + (@sizeOf(core.JSValue) - 1)) / @sizeOf(core.JSValue);
    }

    const SimpleFrameGeometry = struct {
        frame_arg_count: usize,
        arg_storage_count: usize,
        snapshot_count: usize,
        var_count: usize,
        stack_count: usize,
        open_var_ref_count: usize,
        open_slots: usize,

        inline fn slabTotal(self: SimpleFrameGeometry) usize {
            return self.arg_storage_count + self.var_count + self.stack_count + self.open_slots + self.snapshot_count;
        }
    };

    /// Shared by the warm carve, the slow carve, and `simpleInlineSlabTotal`.
    /// `inline` so each shape keeps the arithmetic in its own registers.
    /// `snapshot_count` is comptime 0 when `shape.snapshot_args` is false, which
    /// is every warm arm.
    inline fn simpleFrameGeometry(
        comptime shape: FrameShape,
        function: *const bytecode.FunctionBytecode,
        actual_arg_count: usize,
    ) SimpleFrameGeometry {
        const frame_arg_count: usize = if (shape.pad_args) @intCast(function.arg_count) else actual_arg_count;
        const arg_storage_count: usize = if (shape.pad_args or shape.move_args) frame_arg_count else 0;
        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const open_var_ref_count = frame_mod.frameOpenVarRefStorageCount(function);
        return .{
            .frame_arg_count = frame_arg_count,
            .arg_storage_count = arg_storage_count,
            .snapshot_count = if (shape.snapshot_args) actual_arg_count else 0,
            .var_count = var_count,
            .stack_count = stack_count,
            .open_var_ref_count = open_var_ref_count,
            .open_slots = openVarRefValueSlots(open_var_ref_count),
        };
    }

    inline fn simpleInlineSlabTotal(
        comptime shape: FrameShape,
        function: *const bytecode.FunctionBytecode,
        actual_arg_count: usize,
    ) usize {
        return simpleFrameGeometry(shape, function, actual_arg_count).slabTotal();
    }

    /// ERRORUNION-DIET W3: warm arm of simple-frame setup. Caller has already
    /// succeeded `carveActiveMarked`; this body cannot fail and is `void` so
    /// the call site pays no error-union check. `noinline` is load-bearing
    /// for the same reason as `setupSimpleInlineEntry` — do not fold into
    /// `pushExactSimpleFrame` / `pushConstructorCall` / `pushFrame`.
    noinline fn setupSimpleInlineEntryWarm(
        comptime shape: FrameShape,
        ctx: *core.JSContext,
        global: *core.Object,
        entry: *Entry,
        target: *const InlineTarget,
        source: ArgsSource,
        carve: core.VmStackArena.ActiveCarve,
    ) void {
        const rt = ctx.runtime;
        const function = target.fb;
        entry.catch_target = null;
        entry.teardown = .{ .simple = true };

        comptime std.debug.assert(!shape.move_args or shape.method_receiver);
        comptime std.debug.assert(!shape.constructor_this or (shape.method_receiver and !shape.move_args and !shape.strict_this));
        std.debug.assert(source.metadata.moved == shape.move_args);
        std.debug.assert(source.metadata.has_receiver == shape.method_receiver);
        const receiver_count: usize = @intFromBool(shape.method_receiver);
        const actual_arg_count = source.argCount();
        const geo = simpleFrameGeometry(shape, function, actual_arg_count);
        const frame_arg_count = geo.frame_arg_count;
        const arg_storage_count = geo.arg_storage_count;
        if (shape.pad_args) {
            std.debug.assert(actual_arg_count < frame_arg_count);
        } else {
            std.debug.assert(actual_arg_count >= @as(usize, @intCast(function.arg_count)));
        }
        const var_count = geo.var_count;
        const stack_count = geo.stack_count;
        const open_var_ref_count = geo.open_var_ref_count;
        const open_slots = geo.open_slots;

        entry.arena_mark = carve.mark;
        const slab_values = carve.window;
        const arg_storage = slab_values[0..arg_storage_count];
        const locals = slab_values[arg_storage_count..][0..var_count];
        const stack_window = slab_values[arg_storage_count + var_count ..][0..stack_count];
        const open_var_refs: []?*core.VarRef = if (open_slots == 0)
            &.{}
        else
            std.mem.bytesAsSlice(?*core.VarRef, std.mem.sliceAsBytes(slab_values[arg_storage_count + var_count + stack_count ..][0..open_slots]))[0..open_var_ref_count];

        @memset(locals, core.JSValue.undefinedValue());
        if (open_var_refs.len != 0) @memset(open_var_refs, null);

        const values = source.slice();
        const receiver_slot: ?*core.JSValue = if (shape.method_receiver) &values[0] else null;
        const callable_slot = &values[receiver_count];
        const args = values[receiver_count + 1 ..][0..actual_arg_count];
        const frame_args = if (shape.pad_args or shape.move_args) arg_storage else args;
        if (shape.pad_args or shape.move_args) {
            @memcpy(frame_args[0..actual_arg_count], args);
            @memset(args, core.JSValue.undefinedValue());
            if (shape.pad_args) @memset(frame_args[actual_arg_count..], core.JSValue.undefinedValue());
        }

        const captures = target.captureSlice();
        entry.frame = .{
            .function = function,
            .this_value = if (shape.method_receiver)
                takeSourceSlot(receiver_slot.?)
            else if (shape.strict_this)
                core.JSValue.undefinedValue()
            else
                global.value(),
            .current_function = takeSourceSlot(callable_slot),
            .actual_arg_count = @intCast(actual_arg_count),
            .locals = locals,
            .args = frame_args,
            .var_refs = captures,
            .open_var_refs = open_var_refs,
            .storage_values = &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = .borrowed,
            },
            .cold = null,
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
    }

    /// Warm-first dispatch. Inlined so a `carveActiveMarked` hit is a `void`
    /// `bl` (no error-union check). Snapshot shapes and arena misses keep the
    /// existing `!void` function as the OOM channel.
    inline fn setupSimpleInlineEntryDispatch(
        comptime shape: FrameShape,
        ctx: *core.JSContext,
        global: *core.Object,
        entry: *Entry,
        target: *const InlineTarget,
        source: ArgsSource,
    ) HostError!void {
        if (comptime !shape.snapshot_args) {
            const total = simpleInlineSlabTotal(shape, target.fb, source.argCount());
            if (ctx.runtime.vm_stack.carveActiveMarked(total)) |carve| {
                setupSimpleInlineEntryWarm(shape, ctx, global, entry, target, source, carve);
                return;
            }
        }
        if (comptime shape.constructor_this) {
            return setupSimpleConstructorEntry(shape, ctx, global, entry, target, source);
        }
        return setupSimpleInlineEntry(shape, ctx, global, entry, target, source);
    }

    /// Straight-line frame setup for the plain/method simple-inline shapes —
    /// the hot fib/closure/method-call paths, a line-for-line mirror of qjs
    /// `JS_CallInternal`'s
    /// prologue: compute the storage need, carve ONE
    /// contiguous slab, partition it by pointer arithmetic, bind every frame
    /// field exactly once. No shared-primitive calls, no `Frame.init`
    /// default-then-overwrite pass, no by-value `FrameSlab` /
    /// `FrameStorageWindows` round-trips. Every simple-case branch is resolved
    /// at compile time: a plain call borrows global/undefined `this`, while a
    /// method moves its receiver into the frame; original-args snapshot absent
    /// or arena-backed, exact-arity args borrowed or missing args padded at the
    /// slab front, borrowed all-cell var_refs. Lives
    /// in its OWN function so its register allocation is not coupled to the
    /// general path (whose register pressure spilled the hot fields). Ownership
    /// flags MUST mirror the general path exactly: current_function .take,
    /// plain this .borrow / method this .take, new_target borrowed, stack exact
    /// args borrowed / padded and temporary-region args moved, var_refs
    /// borrowed.
    ///
    /// `noinline` is LOAD-BEARING: the whole point is to keep this register
    /// allocation OFF the general `setupInlineEntry`/`pushFrame` chain. If LLVM
    /// inlines it back into `pushFrame`, the simple path's spills re-couple with
    /// the general path and the win evaporates (measured: 3.09x→3.26x qjs on fib).
    noinline fn setupSimpleInlineEntry(comptime shape: FrameShape, ctx: *core.JSContext, global: *core.Object, entry: *Entry, target: *const InlineTarget, source: ArgsSource) HostError!void {
        comptime std.debug.assert(!shape.constructor_this);
        return setupSimpleInlineEntryImpl(shape, ctx, global, entry, target, source);
    }

    /// Constructor member of the simple-frame family. qjs builds constructor
    /// frames with the byte-identical JS_CallInternal prologue used for method
    /// calls — JS_CallConstructorInternal passes straight
    /// into the shared alloca prologue and
    /// JS_CALL_FLAG_CONSTRUCTOR is never consumed by that bytecode prologue.
    /// The `constructor_this` instantiation differs from the method arm in one
    /// ownership byte: the frame's `this` binding is written `.borrowed` ONCE
    /// (the eager fallback instance is owned by `Entry.native_caller` under
    /// `teardown.constructor_completion`, which `pushConstructorCall` publishes
    /// right after this returns).
    ///
    /// `noinline` is LOAD-BEARING exactly as for `setupSimpleInlineEntry`:
    /// this body must not fold back into `pushConstructorCall`, or its
    /// register allocation re-couples with the push shell (fib precedent
    /// 3.09x→3.26x).
    noinline fn setupSimpleConstructorEntry(comptime shape: FrameShape, ctx: *core.JSContext, global: *core.Object, entry: *Entry, target: *const InlineTarget, source: ArgsSource) HostError!void {
        comptime std.debug.assert(shape.constructor_this and shape.method_receiver and !shape.strict_this and !shape.move_args);
        return setupSimpleInlineEntryImpl(shape, ctx, global, entry, target, source);
    }

    inline fn setupSimpleInlineEntryImpl(comptime shape: FrameShape, ctx: *core.JSContext, global: *core.Object, entry: *Entry, target: *const InlineTarget, source: ArgsSource) HostError!void {
        const rt = ctx.runtime;
        const function = target.fb;
        entry.catch_target = null;
        // Whole-byte assignment also clears the native-caller ownership bit
        // left by any prior occupant of this reusable Entry slot.
        entry.teardown = .{ .simple = true };

        // `move_args` makes the source variant compile-time fixed: ordinary
        // calls borrow/move out of their caller stack region, while Proxy
        // continuations and tail-call reuse consume a temporary owned region.
        // Both share `[receiver, callable, args...]` for method calls.
        comptime std.debug.assert(!shape.move_args or shape.method_receiver);
        // Constructors are method-shaped stack regions (op_call_constructor
        // recast `[instance, callable, args...]`); tail-call reuse never
        // replaces a constructor Entry, so the moved variant cannot occur.
        comptime std.debug.assert(!shape.constructor_this or (shape.method_receiver and !shape.move_args and !shape.strict_this));
        std.debug.assert(source.metadata.moved == shape.move_args);
        std.debug.assert(source.metadata.has_receiver == shape.method_receiver);
        const receiver_count: usize = @intFromBool(shape.method_receiver);
        const argc = source.argCount();
        const actual_arg_count = argc;
        const geo = simpleFrameGeometry(shape, function, actual_arg_count);
        const frame_arg_count = geo.frame_arg_count;
        const arg_storage_count = geo.arg_storage_count;
        const snapshot_count = geo.snapshot_count;
        if (shape.pad_args) {
            std.debug.assert(actual_arg_count < frame_arg_count);
        } else {
            std.debug.assert(actual_arg_count >= @as(usize, @intCast(function.arg_count)));
        }
        // Stack-region callers retreat top_ptr before crossing into frame
        // setup. `source.values` is that raw VM sp, so the call seam neither
        // reloads the backing base nor rebuilds a slice index. Source slots
        // remain addressable in backing capacity while ownership transfers;
        // the Machine's pending call window (`stack.PendingCallRegion`) keeps
        // them traced until the frame takes them.
        // On failure below nothing has been bound yet (`takeSourceSlot` runs
        // in the frame literal, after the last failable point). Release the
        // off-window source region directly, matching the general path's
        // `.full` cleanup without temporarily republishing it to the GC view.
        errdefer if (!shape.move_args) {
            cleanupStackSource(source);
        };

        // alloca_size: optional padded args | locals |
        // operand stack | open var-ref slots | zjs original-args snapshot.
        // Exact args are borrowed in place (`arg_buf = argv`). Missing
        // args use JS_CallInternal's `arg_allocated_size = b->arg_count`
        // prefix. var_refs stay borrowed from the closure.
        const var_count = geo.var_count;
        const stack_count = geo.stack_count;
        const open_var_ref_count = geo.open_var_ref_count;
        const open_slots = geo.open_slots;
        const total = geo.slabTotal();

        // JS_CallInternal's `local_buf = alloca(alloca_size)`; the VM stack arena is
        // zjs's C stack. Warm arm first: one `carveActiveMarked` snapshot
        // yields the watermark and the window behind a single capacity branch
        // against the active chunk's actual length (4 KiB for the compact
        // first chunk, chunk_slots thereafter), and `entry.arena_mark` is
        // published only after the carve, so LLVM no longer reloads
        // chunk_count/active/used across a may-alias Entry store the way the
        // previous mark()+carve() pair did. A miss is pure (arena untouched);
        // the authoritative carve below keeps chunk switching and first use,
        // with heap fallback only when the arena is exhausted.
        var storage_on_heap = false;
        const slab_values = if (rt.vm_stack.carveActiveMarked(total)) |active_carve| blk: {
            entry.arena_mark = active_carve.mark;
            break :blk active_carve.window;
        } else blk: {
            entry.arena_mark = rt.vm_stack.mark();
            break :blk rt.vm_stack.carve(rt, total) orelse heap: {
                const heap = try rt.nativeAllocator().alloc(core.JSValue, total);
                storage_on_heap = true;
                break :heap heap;
            };
        };
        errdefer rt.vm_stack.restore(entry.arena_mark);
        errdefer if (storage_on_heap) rt.nativeAllocator().free(slab_values);

        // JS_CallInternal pointer-arithmetic partition. Padded args occupy the
        // prefix exactly as qjs's `arg_buf = local_buf`; the zero-sized exact
        // specialization retains the prior locals-first layout.
        const arg_storage = slab_values[0..arg_storage_count];
        const locals_start = arg_storage_count;
        const stack_start = locals_start + var_count;
        const open_start = stack_start + stack_count;
        const snapshot_start = open_start + open_slots;
        const locals = slab_values[locals_start..][0..var_count];
        const stack_window = slab_values[stack_start..][0..stack_count];
        const open_var_refs: []?*core.VarRef = if (open_slots == 0)
            &.{}
        else
            std.mem.bytesAsSlice(?*core.VarRef, std.mem.sliceAsBytes(slab_values[open_start..][0..open_slots]))[0..open_var_ref_count];
        const original_args = slab_values[snapshot_start..][0..snapshot_count];

        @memset(locals, core.JSValue.undefinedValue()); // JS_CallInternal
        if (open_var_refs.len != 0) @memset(open_var_refs, null); // JS_CallInternal

        // The source slots stay live in the caller's arena capacity after its
        // logical stack length retreats. Rebuild their view only after the
        // slab carve, matching qjs's late argv consumption and avoiding an
        // args-start scalar live across every failable allocation point.
        const values = source.slice();
        const receiver_slot: ?*core.JSValue = if (shape.method_receiver) &values[0] else null;
        const callable_slot = &values[receiver_count];
        const args = values[receiver_count + 1 ..][0..actual_arg_count];

        // zjs parameter writes update frame.args in place. An unmapped strict
        // arguments object must nevertheless expose the incoming values, so
        // its dedicated specialization snapshots them before the frame starts.
        // Allocate the cold box before takeSourceSlot: this is the final
        // failable point, preserving the source-restoration errdefer above.
        const cold: ?*frame_mod.Frame.FrameCold = if (snapshot_count == 0) null else blk: {
            const box = try rt.nativeAllocator().create(frame_mod.Frame.FrameCold);
            for (args, 0..) |arg, index| original_args[index] = arg;
            box.* = .{ .original_args = original_args };
            break :blk box;
        };

        // All failable setup is complete. Transfer supplied argument ownership
        // into the padded/moved prefix, clear the source slots, then initialize
        // only a missing tail. Exact caller-stack args continue borrowing the
        // original operand slots.
        const frame_args = if (shape.pad_args or shape.move_args) arg_storage else args;
        if (shape.pad_args or shape.move_args) {
            @memcpy(frame_args[0..actual_arg_count], args);
            @memset(args, core.JSValue.undefinedValue());
            if (shape.pad_args) @memset(frame_args[actual_arg_count..], core.JSValue.undefinedValue());
        }

        const captures = target.captureSlice();
        // Bind the frame in ONE shot — JS_CallInternal sets sf's fields
        // with no default-init-then-overwrite pass. The setup
        // instantiation makes the receiver choice at compile time: a method
        // takes the operand receiver; a strict plain call preserves undefined;
        // a sloppy plain call borrows the global. `pc`
        // keeps its struct default; `cold` is either null or the prebuilt
        // original-args snapshot box.
        entry.frame = .{
            .function = function,
            .this_value = if (shape.method_receiver)
                takeSourceSlot(receiver_slot.?)
            else if (shape.strict_this)
                core.JSValue.undefinedValue()
            else
                global.value(),
            .current_function = takeSourceSlot(callable_slot),
            .actual_arg_count = @intCast(actual_arg_count),
            .locals = locals,
            .args = frame_args,
            .var_refs = captures,
            .open_var_refs = open_var_refs,
            .storage_values = if (storage_on_heap) slab_values else &.{},
            .ownership = .{
                // A constructor frame BORROWS the eager fallback instance: the
                // owned reference moved out of the receiver slot is recorded in
                // `Entry.native_caller` by `pushConstructorCall` immediately
                // after this returns (no failable step in between), and
                // constructor completion / abrupt teardown releases it there.
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
            .cold = cold,
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
    }

    /// Deep constructor for an exact simple frame. The common call path used to
    /// cross `pushFrame` and then `setupSimpleInlineEntry`, exposing the same
    /// target/source invariants at two seams. Keep this owner beside its
    /// straight-line setup implementation: depth guard, stable slot, frame
    /// setup, and link are one unit; every other shape retains the generic
    /// fallback above.
    ///
    /// Hot probe for the outlined exact-simple constructor (method sloppy
    /// is the production `recv.m(x)` shell). `noinline` is load-bearing
    /// (same reason as `setupSimpleInlineEntry`): folding this body into
    /// `op_call_method` re-couples its register file with the handler's
    /// `bl callMethod` frame.
    ///
    /// Returns null without mutating depth, slots, arena, or source
    /// ownership, so the caller can enter `pushExactSimpleFrameSlow`.
    /// HostError is unreachable here — JS_CallInternal's depth admission is a
    /// pure predicate; overflow throws only on the slow path.
    /// Snapshot / first-chunk / arena-miss / open-var-ref windows longer
    /// than `fast_open_var_ref_max` return null so this function contains
    /// no `bl` (no 0x140 C frame). Small open windows are filled here
    /// with unrolled NULL stores (JS_CallInternal).
    noinline fn pushExactSimpleFrame(
        self: *Machine,
        comptime shape: FrameShape,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
        caller_fp: usize,
    ) align(32) ?*Entry {
        var fresh: FreshRegs = undefined;
        return self.pushExactSimpleFrameBody(shape, global, target, source, caller_fp, &fresh);
    }

    /// A plain `f(args)` whose callee takes the exact-simple frame, pushed
    /// with no call on any leg: the body `pushExactSimpleFrame` outlines,
    /// expanded into a handler that has no frame of its own to protect.
    /// Null is a pure miss; `pushPlainCall` decides again from scratch.
    /// `native_sp` is any address at the handler's native depth.
    pub inline fn tryPushPlainExactSimpleCallFree(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        native_sp: usize,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        const source = ArgsSource.initStack(region_start, argc, false);
        if (isSimpleInlineFrame(target, source)) return self.pushExactSimpleFrameBody(.{}, global, target, source, native_sp, fresh);
        if (isStrictSimpleInlineFrame(false, target, source)) return self.pushExactSimpleFrameBody(.{ .strict_this = true }, global, target, source, native_sp, fresh);
        return null;
    }

    /// Method twin of `tryPushPlainExactSimpleCallFree`: `recv.m(args)` whose
    /// callee takes the exact-simple frame with the receiver as its raw
    /// `this`, under the same gate `pushMethodCall` applies.
    pub inline fn tryPushMethodExactSimpleCallFree(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        native_sp: usize,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        const execution = target.call_facts.execution;
        if (argc < target.fb.arg_count) return null;
        if (!execution.simple_inline_eligible and !execution.strict_simple_inline_eligible) return null;
        const source = ArgsSource.initStack(region_start, argc, true);
        return self.pushExactSimpleFrameBody(.{ .method_receiver = true }, global, target, source, native_sp, fresh);
    }

    /// `pushConstructorCall` for the frame most constructors take: the
    /// exact-simple frame over the method-shaped region
    /// `[instance, callable, args...]`, built in place, then the three
    /// constructor facts that function publishes after its setup -- the
    /// completion kind, the fallback instance, and `new.target` aliasing the
    /// callee. Null is a pure miss and `pushConstructorCall` decides again.
    pub inline fn tryPushConstructorExactSimple(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        native_sp: usize,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        std.debug.assert(target.this_value.is(.object));
        const execution = target.call_facts.execution;
        if (argc < target.fb.arg_count) return null;
        if (!execution.simple_inline_eligible and !execution.strict_simple_inline_eligible) return null;
        const source = ArgsSource.initStack(region_start, argc, true);
        const entry = self.pushExactSimpleFrameBody(.{ .method_receiver = true }, global, target, source, native_sp, fresh) orelse return null;
        // Nothing allocates between the link above and these stores, so no
        // collection sees the frame without them.
        entry.return_action = .constructor;
        entry.native_caller = entry.frame.this_value;
        entry.teardown.constructor_completion = true;
        entry.frame.ownership.new_target = .aliases_function;
        return entry;
    }

    inline fn pushExactSimpleFrameBody(
        self: *Machine,
        comptime shape: FrameShape,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
        caller_fp: usize,
        fresh: *FreshRegs,
    ) ?*Entry {
        comptime std.debug.assert(!shape.method_receiver or !shape.strict_this);
        if (comptime shape.snapshot_args) return null;

        const function = target.fb;
        const argc = source.argCount();
        // JS_CallInternal alloca_size. Exact calls do not pad argv
        // (`arg_buf = argv`), matching `bytecodeFrameAllocaSize`
        // with copy_argv=false and argc >= arg_count.
        const planned_stack_bytes = @as(usize, function.var_count) * @sizeOf(core.JSValue) +
            @as(usize, function.stack_size) * @sizeOf(core.JSValue) +
            @as(usize, function.var_ref_count) * @sizeOf(*core.VarRef);

        const rt = self.ctx.runtime;
        // JS_CallInternal's depth check is a predicate. Check logical depth and the
        // aggregate VM-byte budget together; the physical native guard uses
        // the caller's frame address so this leaf needs no own @frameAddress.
        const base = rt.stack.bytecode_bytes;
        const accumulated = base +% planned_stack_bytes;
        if (vm_opcodes.callBudgetWouldOverflow(
            rt,
            rt.stack.call_depth,
            accumulated,
            planned_stack_bytes,
        )) return null;
        const sp = caller_fp -| planned_stack_bytes;
        if (sp < rt.stack.native_limit) return null;

        const index = self.depth;
        const chunk_index = index / entries_per_chunk;
        if (chunk_index >= self.chunk_count) return null;

        // JS_CallInternal fills the open-var-ref window with NULL in the
        // same prologue. Admit small windows on this leaf with unrolled
        // stores (no compiler_rt.memset `bl`, which would restore the
        // 0x140 frame). Larger windows stay on Slow.
        const open_n: usize = function.openVarRefCount();
        if (open_n > fast_open_var_ref_max) return null;

        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const open_slots = openVarRefValueSlots(open_n);
        const total = var_count + stack_count + open_slots;
        // Peek the active chunk (same predicates as `VmStackArena.carveActiveMarked`)
        // then commit depth+carve together so this leaf never materializes
        // `?ActiveCarve` or a retreat `bl`.
        const arena = &rt.vm_stack;
        if (arena.chunk_count == 0) return null;
        const active = arena.active;
        const used = arena.used[active];
        const chunk = arena.chunks[active];
        if (chunk.len - used < total) return null;

        rt.stack.commitFrame(rt.stack.call_depth, accumulated);
        arena.used[active] = used + total;
        const slab_values = chunk[used .. used + total];

        const entry = self.entryAt(index);
        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.teardown = .{ .simple = true };
        entry.arena_mark = .{ .chunk = active, .used = used };
        const locals = slab_values[0..var_count];
        const stack_window = slab_values[var_count..][0..stack_count];
        @memset(locals, core.JSValue.undefinedValue()); // JS_CallInternal

        const values = source.slice();
        const receiver_count: usize = @intFromBool(shape.method_receiver);
        const args = values[receiver_count + 1 ..][0..argc];
        const captures = target.captureSlice();

        var open_var_refs: []?*core.VarRef = &.{};
        if (open_n != 0) {
            const open_bytes = slab_values[var_count + stack_count ..][0..open_slots];
            open_var_refs = std.mem.bytesAsSlice(?*core.VarRef, std.mem.sliceAsBytes(open_bytes))[0..open_n];
            storeOpenVarRefNulls(open_var_refs);
        }

        // R13-A / R-A1: assign live fields only. A whole-struct Frame
        // literal would store `storage_values=[]` (16B) over a reused
        // slot. That slice is unpublished here: `ownership.storage=
        // .borrowed` is the storage-free contract. Readers must not
        // load the omitted slice — see close paths (FB count) and
        // `deinitInlineCall` (owned-storage only). S1 admits open
        // var-ref windows on this leaf, so `open_var_refs` IS live
        // and must be published (empty or slab window) — G1's original
        // omission predated S1.
        // Kept zeroing: pc, cold, catch_target, teardown/return_action
        // (C12), Stack.{memory,capacity,policy} (live grow/teardown).
        entry.frame.function = function;
        entry.frame.pc = 0;
        entry.frame.this_value = if (shape.method_receiver)
            takeSourceSlot(&values[0])
        else if (shape.strict_this)
            core.JSValue.undefinedValue()
        else
            global.value();
        entry.frame.current_function = takeSourceSlot(&values[receiver_count]);
        entry.frame.actual_arg_count = @intCast(argc);
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);
        entry.frame.locals = locals;
        entry.frame.args = args;
        entry.frame.var_refs = captures;
        entry.frame.open_var_refs = open_var_refs;
        entry.frame.ownership = .{
            .var_refs = if (captures.len > 0) .borrowed else .owned,
            .storage = .borrowed,
        };
        entry.frame.cold = null;
        entry.stack = .{
            .runtime = rt,
            .values = stack_window.ptr,
            .top_ptr = stack_window.ptr,
            .capacity = stack_window.len,
            .storage = rt.stack.frame_storage,
        };
        self.linkEntry(entry);
        fresh.* = .{ .sp = stack_window.ptr, .var_buf = locals.ptr };
        return entry;
    }

    /// Authoritative fallible constructor. HostError (stack overflow,
    /// OOM) lives only here. Depth is re-checked in JS_CallInternal order via
    /// `enterInlineCallDepthBytes`.
    noinline fn pushExactSimpleFrameSlow(
        self: *Machine,
        comptime shape: FrameShape,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
    ) align(32) HostError!*Entry {
        return pushExactSimpleFrameImpl(self, shape, global, target, source);
    }

    inline fn pushExactSimpleOrSlow(
        self: *Machine,
        comptime shape: FrameShape,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
    ) HostError!*Entry {
        if (comptime shape.snapshot_args) {
            return self.pushExactSimpleFrameSlow(shape, global, target, source);
        }
        if (self.pushExactSimpleFrame(shape, global, target, source, @frameAddress())) |entry| {
            return entry;
        }
        return self.pushExactSimpleFrameSlow(shape, global, target, source);
    }

    /// Shared straight-line body of the exact-simple Slow constructor.
    /// `inline` keeps Slow a thin noinline wrapper around this body; the
    /// hot probe above is the outlined leaf. Fixed-arity call handlers
    /// `bl` that leaf instead of expanding this body (r12-KNIFE §c).
    inline fn pushExactSimpleFrameImpl(
        self: *Machine,
        comptime shape: FrameShape,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
    ) HostError!*Entry {
        comptime std.debug.assert(!shape.method_receiver or !shape.strict_this);
        if (shape.method_receiver) {
            std.debug.assert(!source.metadata.moved and source.metadata.has_receiver);
            std.debug.assert(target.this_value.same(source.values[0]));
            std.debug.assert(source.argCount() >= @as(usize, target.fb.arg_count));
            if (shape.snapshot_args) {
                std.debug.assert(target.call_facts.execution.strict_simple_snapshot_inline_eligible);
            } else {
                std.debug.assert(target.call_facts.execution.simple_inline_eligible or
                    target.call_facts.execution.strict_simple_inline_eligible);
            }
        } else if (shape.strict_this) {
            std.debug.assert(isStrictSimpleInlineFrame(false, target, source));
        } else {
            std.debug.assert(isSimpleInlineFrame(target, source));
        }
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            target.fb,
            source.argCount(),
            false,
        );
        vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        const entry = self.acquireSlot(global) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        entry.return_action = .next;
        entry.continuation_payload = 0;
        try setupSimpleInlineEntryDispatch(shape, self.ctx, global, entry, target, source);
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);
        self.linkEntry(entry);
        return entry;
    }

    /// Deep constructor for the published empty-leaf shape. Its adapter has
    /// already proved a call with exact argc (0 for the empty family,
    /// == arg_count for the exact-args family) and no locals,
    /// captures, open bindings, arguments materialization, or direct eval.
    /// Keeping that proof at this interface removes the general setup's
    /// geometry/capture selectors and initializes only the operand-stack arena
    /// that executing the leaf can actually use. `leaf_this` selects the
    /// region layout and the frame's `this` arm: `[callable, args...]` for
    /// plain calls (sloppy borrows the realm global, strict preserves
    /// undefined), `[receiver, callable, args...]` for method calls whose
    /// receiver becomes the callee's raw `this`. `exact_args` frames borrow
    /// the args window in place from the caller region (qjs `arg_buf = argv`,
    /// quickjs.c).
    noinline fn pushEmptyLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        region_start: [*]core.JSValue,
    ) HostError!*Entry {
        const method_receiver = comptime leaf_this == .receiver;
        const ctx = self.ctx;
        const rt = ctx.runtime;
        assertLeafEligible(leaf_this, function, call_facts);
        std.debug.assert(function.arg_count == 0 and function.var_count == 0);
        std.debug.assert(function.openVarRefCount() == 0);

        // The caller already retreated its logical operand top. Until the last
        // infallible transfer below, these slots remain the sole owners and
        // must be released even when depth/Entry acquisition fails — the same
        // full-region cleanup `cleanupStackSource` performs for the general
        // setup's failure arm.
        errdefer {
            freeSourceSlot(&region_start[@intFromBool(method_receiver)]);
            if (method_receiver) freeSourceSlot(&region_start[0]);
        }
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, 0, false);
        try vm_opcodes.enterInlineCallDepthBytes(ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(ctx, planned_stack_bytes);
        const entry = try self.acquireSlot(global);
        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;

        entry.arena_mark = rt.vm_stack.mark();
        errdefer rt.vm_stack.restore(entry.arena_mark);
        const stack_count = @as(usize, function.stack_size) + 1;
        var storage_on_heap = false;
        const stack_window = rt.vm_stack.carve(rt, stack_count) orelse blk: {
            const heap = try rt.nativeAllocator().alloc(core.JSValue, stack_count);
            storage_on_heap = true;
            break :blk heap;
        };
        errdefer if (storage_on_heap) rt.nativeAllocator().free(stack_window);

        return self.finishEmptyLeafFrame(leaf_this, rt, entry, global, function, region_start, stack_window, storage_on_heap, planned_stack_bytes, self.callerResumePc());
    }

    /// Exact-args authoritative constructor (O1) — the deep fallible twin of
    /// `pushEmptyLeafFrame` for a leaf whose call supplies exactly
    /// `arg_count > 0` arguments in the caller region
    /// (`[callable, args...]` / `[receiver, callable, args...]`). Kept as a
    /// SEPARATE body (not a comptime variant of the zero-arg constructor) so
    /// the established empty-leaf instantiations compile from byte-identical
    /// source: sharing one parameterized body measurably re-scheduled the
    /// zero-arg warm arms (LLVM tail-merged their frame-store blocks, adding
    /// a branch to the established sloppy const path).
    noinline fn pushExactArgsLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        argc: u16,
    ) align(32) HostError!*Entry {
        const method_receiver = comptime leaf_this == .receiver;
        const ctx = self.ctx;
        const rt = ctx.runtime;
        assertExactArgsLeafEligible(leaf_this, function, call_facts);
        std.debug.assert(@as(usize, function.arg_count) == argc and argc > 0);
        std.debug.assert(function.var_count == 0);
        std.debug.assert(function.openVarRefCount() == 0);

        // Same sole-owner contract as the zero-arg constructor, extended over
        // the args window (reverse index order, mirroring cleanupStackSource).
        errdefer {
            var index: usize = argc;
            while (index > 0) {
                index -= 1;
                freeSourceSlot(&region_start[@as(usize, @intFromBool(method_receiver)) + 1 + index]);
            }
            freeSourceSlot(&region_start[@intFromBool(method_receiver)]);
            if (method_receiver) freeSourceSlot(&region_start[0]);
        }
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, argc, false);
        try vm_opcodes.enterInlineCallDepthBytes(ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(ctx, planned_stack_bytes);
        const entry = try self.acquireSlot(global);
        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;

        entry.arena_mark = rt.vm_stack.mark();
        errdefer rt.vm_stack.restore(entry.arena_mark);
        const stack_count = @as(usize, function.stack_size) + 1;
        var storage_on_heap = false;
        const stack_window = rt.vm_stack.carve(rt, stack_count) orelse blk: {
            const heap = try rt.nativeAllocator().alloc(core.JSValue, stack_count);
            storage_on_heap = true;
            break :blk heap;
        };
        errdefer if (storage_on_heap) rt.nativeAllocator().free(stack_window);

        return self.finishExactArgsLeafFrame(leaf_this, false, rt, entry, global, function, captures, region_start, argc, stack_window, storage_on_heap, planned_stack_bytes, self.callerResumePc(), core.JSValue.undefinedValue());
    }

    /// Capture-leaf authoritative constructor (O2) — the deep fallible twin
    /// of `pushEmptyLeafFrame` for the zero-arg leaf whose only frame window
    /// is the inherited capture array (`() => this.x`, zero-arg closures
    /// over upvalues). Region layout is the zero-arg `[callable]` /
    /// `[receiver, callable]` — no args window, so the sole-owner errdefer
    /// is the zero-arg form. Kept as a SEPARATE body (not a comptime variant
    /// of either established constructor) for the same reason the exact-args
    /// twin is: sharing one parameterized body measurably re-scheduled the
    /// established zero-arg warm arms.
    noinline fn pushCaptureLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
    ) HostError!*Entry {
        const method_receiver = comptime leaf_this == .receiver;
        const ctx = self.ctx;
        const rt = ctx.runtime;
        assertCaptureLeafEligible(leaf_this, function, call_facts);
        std.debug.assert(function.arg_count == 0 and function.var_count == 0);
        std.debug.assert(function.openVarRefCount() == 0);
        std.debug.assert(captures.len != 0);

        // Same sole-owner contract as the zero-arg constructor: the caller
        // already retreated its logical operand top, so these slots must be
        // released when depth/Entry acquisition fails.
        errdefer {
            freeSourceSlot(&region_start[@intFromBool(method_receiver)]);
            if (method_receiver) freeSourceSlot(&region_start[0]);
        }
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, 0, false);
        try vm_opcodes.enterInlineCallDepthBytes(ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(ctx, planned_stack_bytes);
        const entry = try self.acquireSlot(global);
        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;

        entry.arena_mark = rt.vm_stack.mark();
        errdefer rt.vm_stack.restore(entry.arena_mark);
        const stack_count = @as(usize, function.stack_size) + 1;
        var storage_on_heap = false;
        const stack_window = rt.vm_stack.carve(rt, stack_count) orelse blk: {
            const heap = try rt.nativeAllocator().alloc(core.JSValue, stack_count);
            storage_on_heap = true;
            break :blk heap;
        };
        errdefer if (storage_on_heap) rt.nativeAllocator().free(stack_window);

        return self.finishCaptureLeafFrame(leaf_this, rt, entry, global, function, captures, region_start, stack_window, storage_on_heap, planned_stack_bytes, self.callerResumePc());
    }

    /// Debug-only proof that the comptime `this` arm matches the published
    /// per-policy eligibility bit and the callee's frame-`this` policy: the
    /// sloppy arm substitutes the realm global and the raw arm preserves
    /// undefined for strict functions (the same is_strict|runtime_strict
    /// disjunction execution-flag publication folds into `strict_mode`).
    /// Arrow lexical `this` is a capture cell, independent of this policy.
    /// The receiver arm is policy-independent: every leaf transfers the raw
    /// receiver.
    inline fn assertLeafEligible(comptime leaf_this: LeafThis, function: *const bytecode.FunctionBytecode, call_facts: bytecode.CallFacts) void {
        const execution = call_facts.execution;
        switch (comptime leaf_this) {
            .sloppy_global => std.debug.assert(execution.simple_inline_empty_leaf),
            .raw_undefined => std.debug.assert(execution.raw_this_inline_empty_leaf),
            .receiver => std.debug.assert(execution.simple_inline_empty_leaf or
                execution.raw_this_inline_empty_leaf),
        }
        if (comptime leaf_this != .receiver) {
            std.debug.assert((function.isStrictMode() or function.runtimeStrictMode()) == (leaf_this == .raw_undefined));
        }
    }

    /// Exact-args twin of `assertLeafEligible` against the O1 policy bytes.
    inline fn assertExactArgsLeafEligible(comptime leaf_this: LeafThis, function: *const bytecode.FunctionBytecode, call_facts: bytecode.CallFacts) void {
        const execution = call_facts.execution;
        switch (comptime leaf_this) {
            .sloppy_global => std.debug.assert(execution.simple_inline_exact_args_leaf),
            .raw_undefined => std.debug.assert(execution.raw_this_inline_exact_args_leaf),
            .receiver => std.debug.assert(execution.simple_inline_exact_args_leaf or
                execution.raw_this_inline_exact_args_leaf),
        }
        if (comptime leaf_this != .receiver) {
            std.debug.assert((function.isStrictMode() or function.runtimeStrictMode()) == (leaf_this == .raw_undefined));
        }
    }

    /// Capture-leaf twin of `assertLeafEligible` against the O2 fused kind
    /// byte (the sole published eligibility carrier for this family).
    inline fn assertCaptureLeafEligible(comptime leaf_this: LeafThis, function: *const bytecode.FunctionBytecode, call_facts: bytecode.CallFacts) void {
        const capture_kind = call_facts.execution.capture_leaf_kind;
        switch (comptime leaf_this) {
            .sloppy_global => std.debug.assert(capture_kind == .sloppy),
            .raw_undefined => std.debug.assert(capture_kind == .raw_this),
            .receiver => std.debug.assert(capture_kind != .none),
        }
        if (comptime leaf_this != .receiver) {
            std.debug.assert((function.isStrictMode() or function.runtimeStrictMode()) == (leaf_this == .raw_undefined));
        }
    }

    inline fn leafThisValue(comptime leaf_this: LeafThis, region_start: [*]core.JSValue, global: *core.Object) core.JSValue {
        return switch (comptime leaf_this) {
            .receiver => takeSourceSlot(&region_start[0]),
            .raw_undefined => core.JSValue.undefinedValue(),
            .sloppy_global => global.value(),
        };
    }

    /// Infallible publication tail shared by the cold authoritative
    /// constructor and the warm active-chunk constructor below.
    /// `resume_pc` is the caller's post-operand resume pointer
    /// (`caller_code_base + caller_frame.pc`), captured here together with the
    /// caller's operand top (`region_start`, asserted == topPtr by both
    /// constructors) as the empty-leaf resume record: the return arm restores
    /// both with one ldp instead of chasing prev→function→code.ptr→frame.pc.
    /// The receiver instantiation moves the receiver into the frame's raw
    /// `this` exactly like `setupSimpleInlineEntryImpl`'s method arm
    /// (take + `.owned`; sloppy coercion stays deferred to the this-reading
    /// opcodes); the sloppy plain instantiation keeps the borrowed sloppy
    /// global and the raw plain instantiation preserves undefined —
    /// mirroring `setupSimpleInlineEntryImpl`'s strict_this arm. Arrow lexical
    /// `this` remains in its capture cell under either frame policy.
    inline fn finishEmptyLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        rt: *core.JSRuntime,
        entry: *Entry,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        region_start: [*]core.JSValue,
        stack_window: []core.JSValue,
        storage_on_heap: bool,
        planned_stack_bytes: usize,
        resume_pc: [*]const u8,
    ) *Entry {
        const method_receiver = comptime leaf_this == .receiver;
        std.debug.assert(rt == self.ctx.runtime);
        const callable_slot = &region_start[@intFromBool(method_receiver)];
        // K1 single pricing, extended through publication: the constructor's
        // committed figure is passed in instead of re-deriving the three
        // function-header scalars here (LLVM cannot CSE the reload across the
        // intervening entry stores; qjs prices alloca_size exactly once,
        // quickjs.c).
        std.debug.assert(planned_stack_bytes == vm_opcodes.bytecodeLeafFrameAllocaSize(function));
        // No failable operation follows the ownership transfer.
        entry.frame = .{
            .function = function,
            .this_value = leafThisValue(leaf_this, region_start, global),
            .current_function = takeSourceSlot(callable_slot),
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .storage_values = if (storage_on_heap) stack_window else &.{},
            .ownership = .{
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
        entry.teardown = .{
            .simple = true,
            .empty_leaf = !storage_on_heap,
        };
        // Dead bytes for the heap-fallback (non-leaf) shape; the generic
        // return path never reads the record.
        entry.setEmptyLeafResume(resume_pc, region_start);
        self.linkEntry(entry);
        return entry;
    }

    /// Exact-args publication tail (O1) — the parallel twin of
    /// `finishEmptyLeafFrame` (separate body; see `pushExactArgsLeafFrame`
    /// for why the zero-arg source is not shared). Adds exactly the args
    /// window binding: the frame borrows the caller-region slots in place —
    /// qjs `arg_buf = argv`. Value ownership transfers to
    /// the frame (the caller's logical top already retreated below the
    /// window); the backing slots stay caller storage, the same
    /// `initArgumentsBorrowedSlots` contract the exact simple frame uses.
    /// The teardown publishes the `exact_args_leaf` bit instead of
    /// `empty_leaf`, so the zero-arg return arm keeps its single-bit test
    /// and abrupt completion routes to general teardown (which releases the
    /// args values exactly once and never frees their borrowed backing).
    inline fn finishExactArgsLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        /// `Function.prototype.call` / `.apply` forwarding (design section
        /// 5.4): the 16-byte slot this shape normally uses for the {resume
        /// pc, resume sp} record carries the skipped native record instead,
        /// so a backtrace keeps qjs's frame order
        /// `target -> call (native) -> caller`. The return arm re-derives the
        /// caller's resume through `prev`, exactly as the zero-arg forwarded
        /// leaf already does.
        comptime forwarded: bool,
        rt: *core.JSRuntime,
        entry: *Entry,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        argc: u16,
        stack_window: []core.JSValue,
        storage_on_heap: bool,
        planned_stack_bytes: usize,
        resume_pc: [*]const u8,
        native_caller: core.JSValue,
    ) *Entry {
        comptime std.debug.assert(!forwarded or leaf_this == .receiver);
        const method_receiver = comptime leaf_this == .receiver;
        std.debug.assert(rt == self.ctx.runtime);
        const callable_slot = &region_start[@intFromBool(method_receiver)];
        const args_window: []core.JSValue =
            (region_start + @as(usize, @intFromBool(method_receiver)) + 1)[0..argc];
        // K1 single pricing, extended through publication (see
        // finishEmptyLeafFrame): exact-args commits price the empty
        // padded-argv prefix, so the constructor figure IS the leaf figure.
        std.debug.assert(planned_stack_bytes == vm_opcodes.bytecodeLeafFrameAllocaSize(function));
        // No failable operation follows the ownership transfer. `var_refs`
        // borrows the closure's cell array (qjs `var_refs =
        // p->u.func.var_refs`, quickjs.c), rooted by the owned
        // `current_function` until teardown. Unconditionally `.borrowed`
        // (the general path publishes `.owned` for the empty slice, but both
        // dispositions are teardown no-ops at len 0 and the constant byte
        // keeps a len test off this path).
        entry.frame = .{
            .function = function,
            .this_value = leafThisValue(leaf_this, region_start, global),
            .current_function = takeSourceSlot(callable_slot),
            .actual_arg_count = argc,
            // Exact-args pricing: argc == arg_count, so the padded-argv
            // prefix is empty and the leaf figure is the committed charge.
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .args = args_window,
            .var_refs = captures,
            .storage_values = if (storage_on_heap) stack_window else &.{},
            .ownership = .{
                .var_refs = .borrowed,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
        if (comptime forwarded) {
            std.debug.assert(!storage_on_heap);
            // NOT `exact_args_leaf`: that bit routes `popAndResume`'s hot arm
            // straight to a resume record this shape does not have. The
            // forwarded pair (`special_return` + `has_native_caller`) is the
            // established O3 classification and reaches the `op_return_slow`
            // arm that re-derives the caller's resume through `prev`.
            entry.teardown = .{
                .simple = true,
                .special_return = true,
                .has_native_caller = true,
            };
            entry.native_caller = native_caller;
        } else {
            entry.teardown = .{
                .simple = true,
                .exact_args_leaf = !storage_on_heap,
            };
            // Dead bytes for the heap-fallback (non-leaf) shape; the generic
            // return path never reads the record.
            entry.setEmptyLeafResume(resume_pc, region_start);
        }
        self.linkEntry(entry);
        return entry;
    }

    /// Capture-leaf publication tail (O2) — the parallel twin of
    /// `finishEmptyLeafFrame` plus exactly the capture binding: `var_refs`
    /// borrows the closure's cell array (qjs `var_refs = p->u.func.var_refs`,
    /// quickjs.c), rooted by the owned `current_function` until
    /// teardown, `.borrowed` so no teardown path ever releases or closes the
    /// cells (they belong to the still-live closure). No args window binds:
    /// `args` keeps the empty default. The exact-args epilogue does not walk
    /// that window, and `args.len == function.arg_count` holds at 0 == 0. The
    /// teardown bit buys this family the GUARDED return arm — inherited-
    /// capture bodies read free names, so leftover-carrying returns
    /// (parser-elided trailing drops, switch discriminants) must route
    /// through general teardown — while the zero-arg empty-leaf return arm
    /// keeps its established unguarded single-bit form. Separate body from
    /// both established tails (see `pushExactArgsLeafFrame`).
    inline fn finishCaptureLeafFrame(
        self: *Machine,
        comptime leaf_this: LeafThis,
        rt: *core.JSRuntime,
        entry: *Entry,
        global: *core.Object,
        function: *const bytecode.FunctionBytecode,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        stack_window: []core.JSValue,
        storage_on_heap: bool,
        planned_stack_bytes: usize,
        resume_pc: [*]const u8,
    ) *Entry {
        const method_receiver = comptime leaf_this == .receiver;
        std.debug.assert(rt == self.ctx.runtime);
        const callable_slot = &region_start[@intFromBool(method_receiver)];
        // K1 single pricing, extended through publication (see
        // finishEmptyLeafFrame).
        std.debug.assert(planned_stack_bytes == vm_opcodes.bytecodeLeafFrameAllocaSize(function));
        // No failable operation follows the ownership transfer.
        entry.frame = .{
            .function = function,
            .this_value = leafThisValue(leaf_this, region_start, global),
            .current_function = takeSourceSlot(callable_slot),
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .var_refs = captures,
            .storage_values = if (storage_on_heap) stack_window else &.{},
            .ownership = .{
                .var_refs = .borrowed,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
        entry.teardown = .{
            .simple = true,
            .exact_args_leaf = !storage_on_heap,
        };
        // Dead bytes for the heap-fallback (non-leaf) shape; the generic
        // return path never reads the record.
        entry.setEmptyLeafResume(resume_pc, region_start);
        self.linkEntry(entry);
        return entry;
    }

    /// The stack and locals pointers of a frame a fast constructor has just
    /// built, handed to the entering handler in registers. `enterEntry`
    /// used to read them back out of the Entry; the stores it read were a
    /// few instructions old, so both the callee's sp and its var_buf waited
    /// on a store-to-load forward at the head of every call.
    pub const FreshRegs = struct {
        sp: [*]core.JSValue = undefined,
        var_buf: [*]core.JSValue = undefined,
    };

    /// Link `entry` as the new top. The test-only depth high-water mark lives
    /// in `linkEntryCounted` so this body stays the three stores.
    inline fn linkEntry(self: *Machine, entry: *Entry) void {
        entry.prev = self.top;
        self.top = entry;
        self.depth += 1;
    }

    inline fn linkEntryCounted(self: *Machine, entry: *Entry) void {
        self.linkEntry(entry);
        if (comptime builtin.is_test) {
            TestMetricStorage.metrics.max_depth = @max(TestMetricStorage.metrics.max_depth, self.depth);
        }
    }

    /// Warm admission shared by the leaf and native-boundary fast constructors.
    /// Commits the byte budget, claims the next Entry, and carves `total`
    /// value words. A miss retreats that commit and leaves depth, the arena,
    /// and Machine links unchanged. `inline` keeps the entry/carve pair in
    /// the caller's registers.
    const WarmAdmission = struct { entry: *Entry, carve: core.VmStackArena.ActiveCarve };

    inline fn admitWarmEntry(
        self: *Machine,
        rt: *core.JSRuntime,
        planned_stack_bytes: usize,
        total: usize,
    ) ?WarmAdmission {
        if (!vm_opcodes.tryCommitInlineCallDepthBytesRt(rt, planned_stack_bytes)) return null;
        const index = self.depth;
        const chunk_index = index / entries_per_chunk;
        // A missed commit is undone in place: an outlined unwind would be the
        // one call in every warm constructor, and a handler built on one
        // would save a register file to make room for it.
        if (chunk_index >= self.chunk_count) {
            vm_opcodes.leaveInlineCallDepthBytesRt(rt, planned_stack_bytes);
            return null;
        }
        const entry = self.entryAt(index);
        const carve = rt.vm_stack.carveActiveMarked(total) orelse {
            vm_opcodes.leaveInlineCallDepthBytesRt(rt, planned_stack_bytes);
            return null;
        };
        return .{ .entry = entry, .carve = carve };
    }

    /// The caller's post-operand resume pointer, exactly what
    /// `reloadAfterPop` re-derives on return. Every empty-leaf constructor
    /// runs after the call opcode published the caller's resume offset
    /// (handlers sync frame.pc before target resolution; driver-side pushes
    /// run after the cold call helpers advanced it past the operand).
    inline fn callerResumePc(self: *const Machine) [*]const u8 {
        const caller_frame: *const frame_mod.Frame = if (self.top) |caller| &caller.frame else self.l0.level.frame;
        return caller_frame.function.byteCode().ptr + caller_frame.pc;
    }

    /// Warm, allocation-free empty-leaf construction. A null result is a pure
    /// miss: call depth, arena watermark, source ownership, and Machine links
    /// are unchanged, so the caller can invoke pushEmptyLeafCall to handle
    /// first-use Entry allocation, chunk switching, heap fallback, OOM, or a
    /// logical stack-overflow exception. `resume_pc` is the caller's
    /// register-resident post-operand pc (== what `callerResumePc` derives);
    /// the warm adapter passes it through so the resume record is stored
    /// without reloading frame state.
    pub inline fn tryPushEmptyLeafCallFast(
        self: *Machine,
        comptime leaf_this: LeafThis,
        rt: *core.JSRuntime,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        region_start: [*]core.JSValue,
        resume_pc: [*]const u8,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertLeafEligible(leaf_this, function, call_facts);
        // Vm-resident rt (see tailcall_dispatch.Vm.rt): the caller hands the
        // runtime in so this body loads neither ctx nor ctx.runtime.
        std.debug.assert(rt == self.ctx.runtime);
        // K1 single pricing: one geometry derivation feeds admission, commit,
        // and the persisted Entry charge (M1 dossier: the triple recompute was
        // the top opCall residual).
        const planned_stack_bytes = vm_opcodes.bytecodeLeafFrameAllocaSize(function);
        const stack_count = @as(usize, function.stack_size) + 1;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, stack_count) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        fresh.* = .{ .sp = carve.window.ptr, .var_buf = @as([]core.JSValue, &.{}).ptr };
        return self.finishEmptyLeafFrame(leaf_this, rt, entry, global, function, region_start, carve.window, false, planned_stack_bytes, resume_pc);
    }

    /// Warm, allocation-free exact-args leaf construction (O1) — the
    /// parallel twin of `tryPushEmptyLeafCallFast` (separate body; see
    /// `pushExactArgsLeafFrame` for why the zero-arg source is not shared).
    /// A null result is the same pure miss contract: call depth, arena
    /// watermark, source ownership (callable, optional receiver, and the
    /// args window), and Machine links are unchanged, so the caller can
    /// invoke `pushExactArgsLeafCall` for first-use Entry allocation, chunk
    /// switching, heap fallback, OOM, or stack-overflow handling.
    pub inline fn tryPushExactArgsLeafCallFast(
        self: *Machine,
        comptime leaf_this: LeafThis,
        rt: *core.JSRuntime,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        argc: u16,
        resume_pc: [*]const u8,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertExactArgsLeafEligible(leaf_this, function, call_facts);
        std.debug.assert(@as(usize, function.arg_count) == argc and argc > 0);
        // Vm-resident rt (see tryPushEmptyLeafCallFast).
        std.debug.assert(rt == self.ctx.runtime);
        // K1 single pricing (argc == arg_count: padded-argv prefix empty).
        const planned_stack_bytes = vm_opcodes.bytecodeLeafFrameAllocaSize(function);
        const stack_count = @as(usize, function.stack_size) + 1;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, stack_count) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        fresh.* = .{ .sp = carve.window.ptr, .var_buf = @as([]core.JSValue, &.{}).ptr };
        return self.finishExactArgsLeafFrame(leaf_this, false, rt, entry, global, function, captures, region_start, argc, carve.window, false, planned_stack_bytes, resume_pc, core.JSValue.undefinedValue());
    }

    /// Warm forwarded exact-args leaf (design sections 5.4 + O1):
    /// `f.call(this, a)` / `f.apply(this, [a])` where `f` is a same-Realm
    /// plain bytecode function whose published shape is the exact-args leaf
    /// and the forwarded argc equals its `arg_count`. `op_call_method`'s
    /// window rewrite has already produced the method layout
    /// `[thisArg, f, args...]`, so this is
    /// `tryPushExactArgsLeafCallFast(.receiver, ...)` with the skipped native
    /// `call` / `apply` record in the slot the resume record would use.
    pub inline fn tryPushForwardedExactArgsLeafFast(
        self: *Machine,
        rt: *core.JSRuntime,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        argc: u16,
        native_caller: core.JSValue,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertExactArgsLeafEligible(.receiver, function, call_facts);
        std.debug.assert(@as(usize, function.arg_count) == argc and argc > 0);
        std.debug.assert(rt == self.ctx.runtime);
        const planned_stack_bytes = vm_opcodes.bytecodeLeafFrameAllocaSize(function);
        const stack_count = @as(usize, function.stack_size) + 1;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, stack_count) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        return self.finishExactArgsLeafFrame(.receiver, true, rt, entry, global, function, captures, region_start, argc, carve.window, false, planned_stack_bytes, undefined, native_caller);
    }

    /// Warm, allocation-free capture-leaf construction (O2) — the parallel
    /// twin of `tryPushEmptyLeafCallFast` plus the borrowed capture binding.
    /// A null result is the same pure miss contract: call depth, arena
    /// watermark, source ownership (callable and optional receiver), and
    /// Machine links are unchanged, so the caller can invoke
    /// `pushCaptureLeafCall` for first-use Entry allocation, chunk
    /// switching, heap fallback, OOM, or stack-overflow handling. Separate
    /// body from both established warm constructors (see
    /// `pushExactArgsLeafFrame`).
    pub inline fn tryPushCaptureLeafCallFast(
        self: *Machine,
        comptime leaf_this: LeafThis,
        rt: *core.JSRuntime,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        resume_pc: [*]const u8,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertCaptureLeafEligible(leaf_this, function, call_facts);
        std.debug.assert(captures.len != 0);
        // Vm-resident rt (see tryPushEmptyLeafCallFast).
        std.debug.assert(rt == self.ctx.runtime);
        // K1 single pricing: one geometry derivation feeds admission, commit,
        // and the persisted Entry charge (M1 dossier: the triple recompute was
        // the top opCall residual).
        const planned_stack_bytes = vm_opcodes.bytecodeLeafFrameAllocaSize(function);
        const stack_count = @as(usize, function.stack_size) + 1;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, stack_count) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        entry.return_action = .next;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        fresh.* = .{ .sp = carve.window.ptr, .var_buf = @as([]core.JSValue, &.{}).ptr };
        return self.finishCaptureLeafFrame(leaf_this, rt, entry, global, function, captures, region_start, carve.window, false, planned_stack_bytes, resume_pc);
    }

    /// Optimized inline-call frame setup, factored out of `pushFrame` so the
    /// Machine shares the zero-copy arg move (`initArgumentsMoved`), this-boxing
    /// and arena carve.
    /// The caller owns depth accounting (enterInlineCallDepthBytes / enterCallDepth)
    /// and any push/pop bookkeeping; on error every partially-initialized
    /// resource is released via the errdefers below.
    pub noinline fn setupInlineEntry(ctx: *core.JSContext, global: *core.Object, entry: *Entry, target: *const InlineTarget, source: ArgsSource) HostError!void {
        const rt = ctx.runtime;
        // Point directly at the pointer-stable final FunctionBytecode. Target
        // resolution and frame setup neither copy nor allocate bytecode state.
        const function = target.fb;
        entry.catch_target = null;
        entry.teardown = .{};

        const callable_slot = sourceCallableSlot(source);
        const frame_var_refs: []const *core.VarRef = target.captureSlice();

        entry.arena_mark = rt.vm_stack.mark();
        errdefer rt.vm_stack.restore(entry.arena_mark);

        entry.frame = frame_mod.Frame.init(function);
        errdefer entry.frame.deinit(rt.nativeAllocator(), rt);
        // No per-call backtrace node: the invocation's Machine-owned node
        // walks this Entry directly through the execution chain.

        // Keep qjs's raw `this_obj` for method receivers, including sloppy
        // primitives. The established plain-undefined specialization remains
        // allocation-free (strict undefined / sloppy global); observed method
        // bindings materialize later through OP_push_this/eval. Arrow lexical
        // `this` is read from its capture cell, never this frame slot.
        const fb_strict = target.fb.isStrictMode() or target.fb.runtimeStrictMode();
        const receiver_slot = sourceReceiverSlot(source);
        // Plain calls choose only the strict/sloppy frame policy. Arrow
        // bytecode reads lexical this through its ordinary closure cell;
        // method/Function.call receiver slots are still transferred below so
        // the ignored value has one clear owner until teardown.
        const plain_undefined_this = receiver_slot == null and target.this_value.is(.undefined_value);
        const effective_this = if (plain_undefined_this)
            if (fb_strict) core.JSValue.undefinedValue() else global.value()
        else
            target.this_value;

        var take_receiver_as_this = false;
        if (receiver_slot) |slot| {
            if (effective_this.same(slot.*)) {
                take_receiver_as_this = true;
            }
        }

        var cleanup_source: SourceCleanupMode = if (!source.metadata.moved) .full else .none;
        errdefer cleanupSource(source, cleanup_source);

        // Bind the frame values INLINE — qjs's JS_CallInternal sets cur_func /
        // this / new_target directly rather than threading a 14-field
        // CallBindingInputs descriptor through initCallBindings. The frame
        // stores the two traced values directly; `takeSourceSlot` clears a
        // retired operand slot so it cannot remain a stale conservative root.
        entry.frame.current_function = takeSourceSlot(callable_slot);
        if (take_receiver_as_this) {
            entry.frame.this_value = takeSourceSlot(receiver_slot.?);
        } else {
            entry.frame.this_value = effective_this;
        }

        const argc = source.argCount();
        const need_original_snapshot = frame_mod.argumentsNeedsOriginalSnapshot(function);
        const borrow_source_args = canBorrowSourceArgs(function, source);
        // qjs `var_refs = p->u.func.var_refs`: borrow the callee's
        // closure captures array directly instead of carving + dup-ing a per-frame
        // copy. Only when every mutation of `frame.var_refs` is provably routed
        // through a cell (never the array element) and the shared array is never
        // realloced. Global declarations are the remaining element-rebinding
        // escape; direct eval captures only alias the existing indexed cells.
        // The `[]*core.VarRef` element type is the cell, so writes go through
        // it. Captures.len == closure_var.len ≥ every bytecode var_ref idx, so
        // `ensureVarRefsCapacity` never fires either. Teardown skips the per-element
        // free (the still-live function object owns the cells).
        const borrow_var_refs = frame_var_refs.len > 0;
        // `forEntry` fills the standard windows. This path overrides the operand
        // stack (the helper leaves it at 0) and drops args / var_refs when the
        // frame borrows them from the caller or the closure.
        var slab_layout = frame_mod.SlabLayout.forEntry(function, argc, frame_var_refs);
        slab_layout.stack = @as(usize, function.stack_size) + 1;
        if (borrow_source_args) slab_layout.args = 0;
        if (borrow_var_refs) slab_layout.var_refs = 0;
        const open_var_ref_count = slab_layout.open_var_refs;
        const slab = frame_mod.FrameSlab.carve(rt, &rt.vm_stack, slab_layout) orelse blk: {
            const heap_windows = try frame_mod.FrameSlab.allocHeap(rt.nativeAllocator(), slab_layout);
            entry.frame.installOwnedStorage(heap_windows.storage);
            break :blk heap_windows;
        };
        const frame_windows = slab.windows();
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, slab.stack);
        errdefer entry.stack.deinit(rt);

        try vm_opcodes.initFrameLocals(ctx, function, &entry.frame, true, frame_windows);
        if (borrow_source_args) {
            try entry.frame.initArgumentsBorrowedSlots(
                rt.nativeAllocator(),
                sourceArgs(source),
                need_original_snapshot,
                frame_windows,
            );
            cleanup_source = .non_args;
        } else {
            try entry.frame.initArgumentsMoved(
                rt,
                &rt.vm_stack,
                sourceArgs(source),
                need_original_snapshot,
                frame_windows,
            );
        }
        cleanupSource(source, cleanup_source);
        cleanup_source = .none;

        if (frame_windows.open_var_refs) |open_refs| {
            try entry.frame.installOpenVarRefSlots(open_refs);
        } else if (open_var_ref_count != 0) {
            try entry.frame.ensureOpenVarRefSlots(rt, &rt.vm_stack);
        }
        if (borrow_var_refs) {
            // Alias the closure's captures (mutable slice; no merge replaced it).
            // The function object stays alive via
            // `frame.current_function`, so the cells outlive the frame.
            entry.frame.var_refs = target.captureSlice();
            entry.frame.ownership.var_refs = .borrowed;
        } else if (frame_var_refs.len != 0 or function.varRefNamesLen() != 0) {
            try vm_opcodes.initFrameVarRefs(ctx, function, &entry.frame, frame_var_refs, true, frame_windows);
        }
    }

    /// Eligibility for the qjs internal-IteratorNext binding contract. The
    /// ordinary method selector proves the same FB conditions; this form has no
    /// source-union switch because argc is statically zero and the receiver and
    /// callable remain rooted in the suspended caller's iterator record.
    inline fn isBorrowedIteratorSimpleInlineFrame(target: *const InlineTarget, iterator_record: []const core.JSValue) bool {
        if (iterator_record.len != 2) return false;
        if (!target.this_value.same(iterator_record[0])) return false;
        if (!target.callable.same(iterator_record[1])) return false;
        const execution = target.call_facts.execution;
        return execution.simple_inline_eligible or
            execution.strict_simple_inline_eligible or
            execution.strict_simple_snapshot_inline_eligible;
    }

    /// Zero-argument method prologue for an iterator record borrowed from the
    /// suspended caller. qjs's JS_CallInternal assigns `sf->cur_func = func_obj`
    /// and reads `this_obj` without retaining either value; the caller operand
    /// stack remains their owner. Keep this body separate from the established
    /// plain/method setup instances so a narrow iterator optimization cannot
    /// perturb their selector or register allocation.
    noinline fn setupBorrowedIteratorEntry(ctx: *core.JSContext, entry: *Entry, target: *const InlineTarget) HostError!void {
        const rt = ctx.runtime;
        const function = target.fb;
        entry.catch_target = null;
        entry.teardown = .{ .simple = true };

        const frame_arg_count: usize = @intCast(function.arg_count);
        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const open_var_ref_count = frame_mod.frameOpenVarRefStorageCount(function);
        const open_slots = openVarRefValueSlots(open_var_ref_count);
        const total = frame_arg_count + var_count + stack_count + open_slots;

        entry.arena_mark = rt.vm_stack.mark();
        errdefer rt.vm_stack.restore(entry.arena_mark);

        var storage_on_heap = false;
        const slab_values = rt.vm_stack.carve(rt, total) orelse blk: {
            const heap = try rt.nativeAllocator().alloc(core.JSValue, total);
            storage_on_heap = true;
            break :blk heap;
        };
        errdefer if (storage_on_heap) rt.nativeAllocator().free(slab_values);

        const args = slab_values[0..frame_arg_count];
        const locals_start = frame_arg_count;
        const stack_start = locals_start + var_count;
        const open_start = stack_start + stack_count;
        const locals = slab_values[locals_start..][0..var_count];
        const stack_window = slab_values[stack_start..][0..stack_count];
        const open_var_refs: []?*core.VarRef = if (open_slots == 0)
            &.{}
        else
            std.mem.bytesAsSlice(?*core.VarRef, std.mem.sliceAsBytes(slab_values[open_start..][0..open_slots]))[0..open_var_ref_count];

        @memset(args, core.JSValue.undefinedValue());
        @memset(locals, core.JSValue.undefinedValue());
        if (open_var_refs.len != 0) @memset(open_var_refs, null);

        const captures = target.captureSlice();
        // All failable work is complete. Both call bindings borrow the caller
        // iterator record; only the slab contents belong to this frame.
        entry.frame = .{
            .function = function,
            .this_value = target.this_value,
            .current_function = target.callable,
            .actual_arg_count = 0,
            .locals = locals,
            .args = args,
            .var_refs = captures,
            .open_var_refs = open_var_refs,
            .storage_values = if (storage_on_heap) slab_values else &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
    }

    fn sourceCallableSlot(source: ArgsSource) *core.JSValue {
        return &source.values[@intFromBool(source.metadata.has_receiver)];
    }

    fn sourceReceiverSlot(source: ArgsSource) ?*core.JSValue {
        return if (source.metadata.has_receiver) &source.values[0] else null;
    }

    inline fn takeSourceSlot(slot: *core.JSValue) core.JSValue {
        const value = slot.*;
        slot.* = core.JSValue.undefinedValue();
        return value;
    }

    /// EB open-ref miss histogram maxes at 16 (99.97% at ≤10). Unrolled
    /// pointer stores keep this Fast leaf free of `compiler_rt.memset`.
    const fast_open_var_ref_max: usize = 16;

    inline fn storeOpenVarRefNulls(dst: []?*core.VarRef) void {
        const n = dst.len;
        std.debug.assert(n >= 1 and n <= fast_open_var_ref_max);
        const p = dst.ptr;
        comptime var k: usize = 1;
        inline while (k <= fast_open_var_ref_max) : (k += 1) {
            if (n == k) {
                inline for (0..k) |i| p[i] = null;
                return;
            }
        }
    }

    fn sourceArgs(source: ArgsSource) []core.JSValue {
        const args_start = 1 + @as(usize, @intFromBool(source.metadata.has_receiver));
        return source.values[args_start..][0..source.argCount()];
    }

    fn canBorrowSourceArgs(function: *const bytecode.FunctionBytecode, source: ArgsSource) bool {
        const argc = source.argCount();
        if (@max(argc, @as(usize, @intCast(function.arg_count))) != argc) return false;
        return !source.metadata.moved;
    }

    const SourceCleanupMode = enum {
        none,
        full,
        non_args,
    };

    fn cleanupSource(source: ArgsSource, mode: SourceCleanupMode) void {
        switch (mode) {
            .none => {},
            .full => cleanupStackSource(source),
            .non_args => cleanupStackSourcePreserveArgs(source),
        }
    }

    fn cleanupStackSource(source: ArgsSource) void {
        if (source.metadata.moved) return;
        var index = source.valueCount();
        while (index > 0) {
            index -= 1;
            freeSourceSlot(&source.values[index]);
        }
    }

    fn cleanupStackSourcePreserveArgs(source: ArgsSource) void {
        if (source.metadata.moved) return;
        if (source.metadata.has_receiver) freeSourceSlot(&source.values[0]);
        freeSourceSlot(&source.values[@intFromBool(source.metadata.has_receiver)]);
    }

    /// Retire a consumed source slot. Under the tracing GC this is only the
    /// trace-edge drop: the window stays addressable, the value does not.
    inline fn freeSourceSlot(slot: *core.JSValue) void {
        slot.* = core.JSValue.undefinedValue();
    }

    /// Push a plain inline call whose raw source is `[callable, args...]`.
    /// Exact sloppy/strict frames enter the outlined exact-simple constructor
    /// (`pushExactSimpleOrSlow`); all remaining plain shapes retain the
    /// authoritative generic setup. The retired `inline_exact` expansion of
    /// `Impl` into `op_call1..3` is withdrawn: those handlers `bl` the same
    /// slim leaf as every other exact-simple caller (r12-KNIFE §c).
    pub inline fn pushPlainCall(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        if (target.call_facts.execution.simple_inline_empty_leaf and argc == 0) {
            return self.pushEmptyLeafCall(.sloppy_global, global, caller_stack, target.fb, target.call_facts, region_start);
        }
        if (target.call_facts.execution.raw_this_inline_empty_leaf and argc == 0) {
            return self.pushEmptyLeafCall(.raw_undefined, global, caller_stack, target.fb, target.call_facts, region_start);
        }
        const source = ArgsSource.initStack(region_start, argc, false);
        if (isSimpleInlineFrame(target, source)) {
            return self.pushExactSimpleOrSlow(.{}, global, target, source);
        }
        if (isStrictSimpleInlineFrame(false, target, source)) {
            return self.pushExactSimpleOrSlow(.{ .strict_this = true }, global, target, source);
        }
        return self.pushFrame(.generic_after_exact_plain, false, false, global, target, source);
    }

    /// Enter an argc=0 leaf after resolveInlineFunction published its
    /// eligibility proof. The bytecode flag carries the remaining static
    /// facts (normal function, no captures/locals/arguments/eval).
    /// `leaf_this` selects the `[callable]` / `[receiver, callable]` region
    /// layout and the frame's `this` arm; the receiver instantiation rides
    /// the receiver into the frame's raw `this`.
    pub inline fn pushEmptyLeafCall(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        region_start: [*]core.JSValue,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertLeafEligible(leaf_this, function, call_facts);
        return self.pushEmptyLeafFrame(leaf_this, global, function, call_facts, region_start);
    }

    /// Exact-args twin of `pushEmptyLeafCall`: authoritative fallible entry
    /// for a leaf whose call supplies exactly `arg_count > 0` arguments in
    /// the caller region. Region layout gains the trailing args window that
    /// the frame borrows in place.
    pub inline fn pushExactArgsLeafCall(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
        argc: u16,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertExactArgsLeafEligible(leaf_this, function, call_facts);
        return self.pushExactArgsLeafFrame(leaf_this, global, function, call_facts, captures, region_start, argc);
    }

    /// Capture-leaf twin of `pushEmptyLeafCall`: authoritative fallible
    /// entry for the zero-arg leaf whose frame borrows the closure's cell
    /// array. Region layout stays the zero-arg `[callable]` /
    /// `[receiver, callable]`.
    pub inline fn pushCaptureLeafCall(
        self: *Machine,
        comptime leaf_this: LeafThis,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        region_start: [*]core.JSValue,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        assertCaptureLeafEligible(leaf_this, function, call_facts);
        return self.pushCaptureLeafFrame(leaf_this, global, function, call_facts, captures, region_start);
    }

    /// Push a method inline call whose raw source is
    /// `[receiver, callable, args...]`. Sloppy simple methods with their
    /// complete argv — the established `recv.m(x)` hot shape — and strict
    /// functions that need an unmapped arguments snapshot both use the deep
    /// constructor; all other shapes retain the established generic selector.
    /// Each guard is deliberately limited to one precomputed eligibility byte
    /// plus the arity comparison (the receiver/`this` identity is a caller
    /// invariant: every method-layout producer binds `values[0]` as the
    /// target's `this_value`), so unmatched methods still branch directly
    /// to their established `pushFrame` instantiation.
    ///
    /// The sloppy-exact arm collapses the retired three-deep chain (bl
    /// `pushFrame` -> bl `setupFallbackInlineEntry` -> b
    /// `setupSimpleInlineEntry`) into one bl: qjs OP_call_method enters the
    /// same single JS_CallInternal prologue as OP_call;
    /// there is no second/third setup hop to re-save callee-saved registers
    /// or re-classify the shape `methodSimpleInlineMode` already proved. The
    /// shell stays outline (`pushExactSimpleFrame` is noinline): the win is
    /// the two deleted bl round-trips and their freight reloads, not an
    /// in-place expansion of the constructor body in the handler.
    pub inline fn pushMethodCall(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        const source = ArgsSource.initStack(region_start, argc, true);
        const function = target.fb;
        const execution = target.call_facts.execution;
        // Shared arity gate first: the padded (`argc < arg_count`) siblings
        // fail one comparison and branch straight to the generic selector
        // instead of walking every eligibility byte on their way out.
        if (argc >= function.arg_count) {
            // The receiver transfers verbatim for strict and sloppy callees
            // alike (sloppy substitution happens at push_this), so a strict
            // method without an arguments object takes the same exact frame.
            if (execution.simple_inline_eligible or execution.strict_simple_inline_eligible) {
                return self.pushExactSimpleOrSlow(.{ .method_receiver = true }, global, target, source);
            }
            if (execution.strict_simple_snapshot_inline_eligible) {
                return self.pushExactSimpleOrSlow(.{ .snapshot_args = true, .method_receiver = true }, global, target, source);
            }
        }
        return self.pushFrame(.generic, false, false, global, target, source);
    }

    /// Enter an ordinary constructor in this Machine. The caller has rewritten
    /// its constructor region to `[instance, callable, args...]`; generic
    /// method-shaped setup therefore transfers the raw instance into `this`
    /// without adding a second argument staging format. After setup, ownership
    /// moves from Frame.this_value into Entry.native_caller: `this` borrows the
    /// live fallback instance while constructor completion or abrupt teardown
    /// remains its single owner.
    pub noinline fn pushConstructorCall(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        /// Constructor spread's parser-owned `new.target` operand, consumed on
        /// success; `null` for direct `new F(...)`, whose new-target is the
        /// callable itself. On failure the caller still owns it.
        owned_new_target: ?core.JSValue,
    ) align(16) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        std.debug.assert(target.this_value.is(.object));
        const source = ArgsSource.initStack(region_start, argc, true);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            target.fb,
            argc,
            false,
        );
        vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        const entry = self.acquireSlot(global) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        entry.return_action = .constructor;
        entry.continuation_payload = 0;
        // qjs constructor frames are built by the byte-identical
        // JS_CallInternal prologue used for method calls:
        // JS_CallConstructorInternal enters the shared
        // alloca prologue and JS_CALL_FLAG_CONSTRUCTOR
        // is never consumed by that bytecode prologue. The caller already
        // recast the region to method shape `[instance, callable, args...]`
        // with `target.this_value == values[0]`, so the ordinary method
        // simple-frame selector applies verbatim; every constructor-specific
        // fact lives in the completion tail below. The simple slab partitions
        // give `frame.locals` a valid pointer even at var_count == 0 (empty
        // slice AT the operand-stack base), so `deinitSimpleResources`'s
        // live-operand derivation holds — unlike the retired attempt that set
        // `teardown.simple` on a `Frame.init`-defaulted general frame and
        // aborted in ReleaseSafe inside `popConstructorReturn`.
        if (methodSimpleInlineMode(target, source)) |mode| {
            switch (mode) {
                inline .stack_exact, .stack_padded, .stack_snapshot_exact, .stack_snapshot_padded => |stack| try setupSimpleInlineEntryDispatch(comptime stack.constructorShape(), self.ctx, global, entry, target, source),
                // `source` is built by initStack above: `moved` is statically
                // false, so the temporary-region variants cannot be selected.
                .moved_exact, .moved_padded, .moved_snapshot_exact, .moved_snapshot_padded => unreachable,
            }
        } else {
            try setupInlineEntry(self.ctx, global, entry, target, source);
        }
        errdefer entry.deinit(self.ctx);

        // Publish the fallback-instance ownership before the failable
        // new-target transfer: with `constructor_completion` + `native_caller`
        // set, the fallback stays a traced root (`traceEntryExtras`)
        // on either teardown route, while the
        // frame's `.borrowed` this can never double-free it. The bit is set
        // AFTER setup because both setup families assign the whole teardown
        // byte.
        std.debug.assert(entry.frame.this_value.same(target.this_value));
        entry.native_caller = entry.frame.this_value;
        entry.teardown.constructor_completion = true;
        // qjs keeps `new_target` in a JS_CallInternal register and gives
        // JSStackFrame no field for it; only a function
        // that actually reads `new.target` pays anything, at the
        // OP_special_object dup. Direct construction has
        // `new.target == current_function`, so record the alias instead of
        // heap-allocating a cold box on every `new`.
        entry.frame.ownership.new_target = .aliases_function;
        if (owned_new_target) |value| {
            try entry.frame.takeConstructorNewTarget(self.ctx.runtime, value);
        }
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);

        self.linkEntry(entry);
        return entry;
    }

    /// Derived twin of pushConstructorCall. Direct construction has
    /// `new.target == current_function`, but no eager instance: the frame owns
    /// an uninitialized `this` binding until parser-emitted super()/return
    /// bytecode resolves it. The constructor-completion bit uses an undefined
    /// native_caller slot as the no-fallback sentinel.
    pub noinline fn pushDerivedConstructorCall(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        /// See `pushConstructorCall`: consumed on success, caller-owned on failure.
        owned_new_target: ?core.JSValue,
    ) HostError!*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        std.debug.assert(target.this_value.is(.uninitialized));
        const source = ArgsSource.initStack(region_start, argc, true);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            target.fb,
            argc,
            false,
        );
        vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        const entry = self.acquireSlot(global) catch |err| {
            cleanupStackSource(source);
            return err;
        };
        entry.return_action = .constructor;
        entry.continuation_payload = 0;
        // The base constructor's simple frame, with the uninitialized `this`
        // as its receiver: super() completion writes the frame's this binding,
        // which the simple layout has like the general one. Only an arguments
        // snapshot (strict code materializing `arguments`) needs the general
        // setup. The execution flags have no spare bit for a derived
        // simple-inline classification, so the per-call check reads the two
        // facts it rests on.
        const execution = target.call_facts.execution;
        if (target.fb.functionKind() == .normal and !execution.snapshots_original_args and
            target.this_value.same(source.values[0]))
        {
            if (source.argCount() < target.fb.arg_count) {
                try setupSimpleInlineEntryDispatch(comptime MethodSimpleInlineMode.stack_padded.constructorShape(), self.ctx, global, entry, target, source);
            } else {
                try setupSimpleInlineEntryDispatch(comptime MethodSimpleInlineMode.stack_exact.constructorShape(), self.ctx, global, entry, target, source);
            }
        } else {
            try setupInlineEntry(self.ctx, global, entry, target, source);
        }
        errdefer entry.deinit(self.ctx);

        entry.frame.ownership.new_target = .aliases_function;
        if (owned_new_target) |value| {
            try entry.frame.takeConstructorNewTarget(self.ctx.runtime, value);
        }
        std.debug.assert(entry.frame.this_value.is(.uninitialized));
        entry.native_caller = core.JSValue.undefinedValue();
        entry.teardown.constructor_completion = true;
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);

        self.linkEntry(entry);
        return entry;
    }

    /// Dynamic adapter used by the driver-side fallback. Hot threaded handlers
    /// call the concrete plain/method adapters directly.
    pub inline fn pushCall(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        layout: RegionLayout,
    ) HostError!*Entry {
        return switch (layout) {
            .plain => self.pushPlainCall(global, caller_stack, target, region_start, argc),
            .method => self.pushMethodCall(global, caller_stack, target, region_start, argc),
        };
    }

    pub fn nativeBoundarySimpleEligible(target: *const InlineTarget) bool {
        const execution = target.call_facts.execution;
        return execution.simple_inline_eligible or
            execution.strict_simple_inline_eligible or
            execution.strict_simple_snapshot_inline_eligible;
    }

    /// Synchronous native callbacks keep receiver/callable rooted in the
    /// still-live native algorithm, so a simple bytecode frame can borrow both
    /// bindings and materialize only its writable arguments. This is the
    /// general native-fence prologue — it is selected by Function.apply and
    /// every later callback cohort, not by argument count or receiver value.
    pub fn pushNativeBoundaryCopiedArgs(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        args: []const core.JSValue,
    ) HostError!*Entry {
        return self.pushNativeBoundarySimple(false, global, target, args, &.{});
    }

    /// Owned-argument twin. Setup moves only the argument tail after every
    /// fallible allocation succeeds; receiver/callable remain borrowed from
    /// the caller's rooted transaction prefix.
    pub fn pushNativeBoundaryMovedArgs(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        args: []core.JSValue,
    ) HostError!*Entry {
        return self.pushNativeBoundarySimple(true, global, target, args, args);
    }

    /// Push a site-owned lean frame (`LeanFrame`). A null result is a pure
    /// miss (reentrant use, depth/bytes budget, arena chunk exhausted) with
    /// every budget and watermark unchanged; the caller takes the generic
    /// native-boundary push. `this_value` is the receiver for this call (a
    /// site's own receiver, or `callWithThis`'s override).
    pub inline fn pushLeanEntry(
        self: *Machine,
        comptime fixed_argc: ?usize,
        rt: *core.JSRuntime,
        lean: *LeanFrame,
        this_value: *const core.JSValue,
        args: []const core.JSValue,
    ) ?*Entry {
        std.debug.assert(rt == self.ctx.runtime);
        if (fixed_argc) |argc| std.debug.assert(args.len == argc);
        if (lean.in_use) return null;
        const planned = lean.planned_stack_bytes;
        if (!vm_opcodes.tryCommitInlineCallDepthBytesRt(rt, planned)) return null;
        const carve = rt.vm_stack.carveActiveMarked(lean.total_words) orelse {
            vm_opcodes.retreatInlineCallDepthBytesMiss(rt, planned);
            return null;
        };
        const frame_arg_count = lean.frame_arg_count;
        const frame_args = carve.window[0..frame_arg_count];
        const stack_window = carve.window[frame_arg_count..];
        if (fixed_argc) |argc| {
            // Fixed-arity form (`call0..call4`): the copy unrolls and the
            // padding branch is the only runtime decision.
            if (argc <= frame_arg_count) {
                inline for (0..argc) |arg_index| copyValueSlotPinned(&frame_args[arg_index], &args[arg_index]);
                if (frame_arg_count > argc) @memset(frame_args[argc..], core.JSValue.undefinedValue());
            } else {
                for (args[0..frame_arg_count], 0..) |*arg, arg_index| copyValueSlotPinned(&frame_args[arg_index], arg);
            }
        } else {
            const copied_arg_count = @min(args.len, frame_arg_count);
            for (args[0..copied_arg_count], 0..) |*arg, arg_index| {
                copyValueSlotPinned(&frame_args[arg_index], arg);
            }
            @memset(frame_args[copied_arg_count..], core.JSValue.undefinedValue());
        }

        const entry = &lean.entry;
        std.debug.assert(entry.continuation_payload == LeanFrame.marker);
        std.debug.assert(entry.return_action == .native_boundary);
        copyValueSlotPinned(&entry.frame.this_value, this_value);
        entry.frame.pc = 0;
        entry.frame.actual_arg_count = @intCast(args.len);
        std.debug.assert(entry.frame.args.len == frame_arg_count and entry.stack.capacity == stack_window.len);
        entry.frame.args.ptr = frame_args.ptr;
        entry.frame.locals.ptr = stack_window.ptr;
        entry.arena_mark = carve.mark;
        entry.stack.values = stack_window.ptr;
        entry.stack.top_ptr = stack_window.ptr;
        lean.in_use = true;
        self.linkEntryCounted(entry);
        return entry;
    }

    /// Allocation-free native-fence prologue for already-warmed Entry and VM
    /// arena storage. A null result is a pure miss: budgets, ownership, arena
    /// watermarks, and Machine links are unchanged, so the caller must take
    /// the authoritative `pushNativeBoundaryCopiedArgs` path.
    pub inline fn tryPushNativeBoundaryCopiedArgsFast(
        self: *Machine,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        args: []const core.JSValue,
    ) ?*Entry {
        return self.tryPushNativeBoundaryArgsFast(false, rt, target, args, &.{});
    }

    /// Owned-argument twin. Arguments move only after every admission and
    /// capacity check succeeds; a miss leaves the caller's transaction intact.
    pub inline fn tryPushNativeBoundaryMovedArgsFast(
        self: *Machine,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        args: []core.JSValue,
    ) ?*Entry {
        return self.tryPushNativeBoundaryArgsFast(true, rt, target, args, args);
    }

    inline fn tryPushNativeBoundaryArgsFast(
        self: *Machine,
        comptime move_args: bool,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) ?*Entry {
        std.debug.assert(rt == self.ctx.runtime);
        if (!nativeBoundarySimpleEligible(target)) return null;
        const execution = target.call_facts.execution;
        if (execution.simple_inline_empty_leaf or
            execution.raw_this_inline_empty_leaf)
        {
            return self.tryPushNativeBoundaryEmptyFast(rt, target, args.len);
        }
        if (execution.exact_args_leaf_kind != .none) {
            return self.tryPushNativeBoundaryLeafArgsFast(
                move_args,
                rt,
                target,
                args,
                moved_args,
            );
        }
        // NB2-C: the general shape (locals or arguments; RayTrace's
        // `initialize` via Function.apply, or an array callback with locals)
        // has a warm twin for moved and copied arguments alike.
        return self.tryPushNativeBoundarySimpleGeneralFast(move_args, rt, target, args, moved_args);
    }

    inline fn tryPushNativeBoundaryEmptyFast(
        self: *Machine,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        actual_arg_count: usize,
    ) ?*Entry {
        const function = target.fb;
        const execution = target.call_facts.execution;
        std.debug.assert(execution.simple_inline_empty_leaf or
            execution.raw_this_inline_empty_leaf);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            function,
            actual_arg_count,
            true,
        );
        const stack_count = @as(usize, function.stack_size) + 1;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, stack_count) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        entry.frame = .{
            .function = function,
            .this_value = undefined,
            .current_function = undefined,
            .actual_arg_count = @intCast(actual_arg_count),
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .locals = carve.window[0..0],
            .storage_values = &.{},
            .ownership = .{
                .storage = .borrowed,
            },
        };
        copyValueSlotPinned(&entry.frame.this_value, &target.this_value);
        copyValueSlotPinned(&entry.frame.current_function, &target.callable);
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            carve.window,
        );
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        self.linkEntryCounted(entry);
        return entry;
    }

    /// Warm form of `pushNativeBoundaryLeafArgs`: exact-leaf publication
    /// proves the frame has no arguments/rest/eval consumer, so extra actual
    /// arguments need not be copied into writable parameter slots. The full
    /// actual argc and qjs stack-budget charge remain authoritative.
    inline fn tryPushNativeBoundaryLeafArgsFast(
        self: *Machine,
        comptime move_args: bool,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) ?*Entry {
        const function = target.fb;
        std.debug.assert(target.call_facts.execution.exact_args_leaf_kind != .none);
        if (move_args) std.debug.assert(args.ptr == moved_args.ptr and args.len == moved_args.len) else std.debug.assert(moved_args.len == 0);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            function,
            args.len,
            true,
        );
        const frame_arg_count: usize = @intCast(function.arg_count);
        const copied_arg_count = @min(args.len, frame_arg_count);
        const stack_count = @as(usize, function.stack_size) + 1;
        const total = frame_arg_count + stack_count;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, total) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        const frame_args = carve.window[0..frame_arg_count];
        const stack_window = carve.window[frame_arg_count..];
        // Integer-pair copies: the native caller wrote its argument window
        // (and the resolved target's receiver/callable) with 64-bit stores
        // moments ago; a 128-bit SIMD copy would miss store-to-load
        // forwarding on every element (double-digit cycles each).
        if (move_args) {
            for (moved_args[0..copied_arg_count], 0..) |*arg, arg_index| {
                copyValueSlotPinned(&frame_args[arg_index], arg);
            }
            @memset(moved_args[0..copied_arg_count], core.JSValue.undefinedValue());
        } else {
            for (args[0..copied_arg_count], 0..) |*arg, arg_index| {
                copyValueSlotPinned(&frame_args[arg_index], arg);
            }
        }
        @memset(frame_args[copied_arg_count..], core.JSValue.undefinedValue());
        const captures = target.captureSlice();
        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        entry.frame = .{
            .function = function,
            .this_value = undefined,
            .current_function = undefined,
            .actual_arg_count = @intCast(args.len),
            .locals = stack_window[0..0],
            .args = frame_args,
            .var_refs = captures,
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .storage_values = &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = .borrowed,
            },
        };
        copyValueSlotPinned(&entry.frame.this_value, &target.this_value);
        copyValueSlotPinned(&entry.frame.current_function, &target.callable);
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            stack_window,
        );
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        self.linkEntryCounted(entry);
        return entry;
    }

    /// Warm form of the general `setupNativeBoundarySimpleEntry` shape for
    /// MOVED arguments (NB2-C): eligibility is already proven, the Entry slot
    /// and VM arena are warm, and the frame carries no original-args snapshot
    /// (sloppy simple-parameter functions — the mapped-arguments shape — plus
    /// any zero-argument call), so the FrameCold allocation, the fallback
    /// carve/heap legs, and the errdefer unwind machinery all vanish. The
    /// geometry is exactly the authoritative slab: args | locals | operand
    /// stack | open-var-ref tail. Unlike the exact-leaf twin, the argument
    /// window is `max(actual, declared)` and ALL actuals are copied —
    /// `arguments` observes extra actual arguments. A null result is a pure
    /// miss with every budget and watermark unchanged.
    inline fn tryPushNativeBoundarySimpleGeneralFast(
        self: *Machine,
        comptime move_args: bool,
        rt: *core.JSRuntime,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) ?*Entry {
        const function = target.fb;
        std.debug.assert(nativeBoundarySimpleEligible(target));
        const actual_arg_count = if (move_args) moved_args.len else args.len;
        // Snapshot-carrying shapes (strict / derived ctor / non-simple
        // parameter lists with argc > 0) allocate a FrameCold box; they keep
        // the authoritative path.
        if (frame_mod.originalArgCount(
            actual_arg_count,
            frame_mod.argumentsNeedsOriginalSnapshot(function),
        ) != 0) return null;
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            function,
            actual_arg_count,
            true,
        );
        const frame_arg_count = frame_mod.frameArgCount(function, actual_arg_count);
        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const open_var_ref_count = frame_mod.frameOpenVarRefStorageCount(function);
        const open_slots = openVarRefValueSlots(open_var_ref_count);
        const total = frame_arg_count + var_count + stack_count + open_slots;
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, total) orelse return null;
        const entry = admitted.entry;
        const carve = admitted.carve;

        const frame_args = carve.window[0..frame_arg_count];
        const locals = carve.window[frame_arg_count..][0..var_count];
        const stack_window = carve.window[frame_arg_count + var_count ..][0..stack_count];
        const open_start = frame_arg_count + var_count + stack_count;
        const open_var_refs: []?*core.VarRef = if (open_slots == 0)
            &.{}
        else
            std.mem.bytesAsSlice(
                ?*core.VarRef,
                std.mem.sliceAsBytes(carve.window[open_start..][0..open_slots]),
            )[0..open_var_ref_count];

        @memset(locals, core.JSValue.undefinedValue());
        if (open_var_refs.len != 0) @memset(open_var_refs, null);
        if (move_args) {
            for (moved_args, 0..) |*arg, arg_index| copyValueSlotPinned(&frame_args[arg_index], arg);
            @memset(moved_args, core.JSValue.undefinedValue());
        } else {
            for (args, 0..) |*arg, arg_index| copyValueSlotPinned(&frame_args[arg_index], arg);
        }
        @memset(frame_args[actual_arg_count..], core.JSValue.undefinedValue());

        const captures = target.captureSlice();
        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        entry.frame = .{
            .function = function,
            .this_value = undefined,
            .current_function = undefined,
            .actual_arg_count = @intCast(actual_arg_count),
            .locals = locals,
            .args = frame_args,
            .var_refs = captures,
            .open_var_refs = open_var_refs,
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .storage_values = &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = .borrowed,
            },
        };
        copyValueSlotPinned(&entry.frame.this_value, &target.this_value);
        copyValueSlotPinned(&entry.frame.current_function, &target.callable);
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            stack_window,
        );
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        self.linkEntryCounted(entry);
        return entry;
    }

    fn pushNativeBoundarySimple(
        self: *Machine,
        comptime move_args: bool,
        global: *core.Object,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) HostError!*Entry {
        std.debug.assert(nativeBoundarySimpleEligible(target));
        if (move_args) std.debug.assert(args.ptr == moved_args.ptr and args.len == moved_args.len) else std.debug.assert(moved_args.len == 0);
        if (target.call_facts.execution.simple_inline_empty_leaf or
            target.call_facts.execution.raw_this_inline_empty_leaf)
        {
            return try self.pushNativeBoundaryEmpty(global, target, args.len);
        }
        if (target.call_facts.execution.exact_args_leaf_kind != .none) {
            return try self.pushNativeBoundaryLeafArgs(
                move_args,
                global,
                target,
                args,
                moved_args,
            );
        }

        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            target.fb,
            args.len,
            true,
        );
        try vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);
        const entry = try self.acquireSlot(global);
        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        try setupNativeBoundarySimpleEntry(
            move_args,
            self.ctx,
            entry,
            target,
            args,
            moved_args,
        );
        entry.teardown.copy_argv = true;
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);
        self.linkEntryCounted(entry);
        return entry;
    }

    /// Leaf-geometry native-fence twin of `pushNativeBoundaryEmpty`. Published
    /// exact-leaf facts prove there are no locals, open refs, arguments/rest
    /// consumer, or direct eval. Unlike the ordinary exact-arity leaf
    /// epilogue, a native callback may supply fewer or extra arguments; this
    /// path materializes the writable declared-parameter window and still
    /// records the full actual argc before returning through the native
    /// special continuation.
    fn pushNativeBoundaryLeafArgs(
        self: *Machine,
        comptime move_args: bool,
        global: *core.Object,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) HostError!*Entry {
        const function = target.fb;
        std.debug.assert(target.call_facts.execution.exact_args_leaf_kind != .none);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            function,
            args.len,
            true,
        );
        try vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);

        const entry = try self.acquireSlot(global);
        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        entry.catch_target = null;

        const rt = self.ctx.runtime;
        const frame_arg_count: usize = @intCast(function.arg_count);
        const copied_arg_count = @min(args.len, frame_arg_count);
        const stack_count = @as(usize, function.stack_size) + 1;
        const total = try std.math.add(usize, frame_arg_count, stack_count);
        var storage_on_heap = false;
        const slab_values = if (rt.vm_stack.carveActiveMarked(total)) |active_carve| blk: {
            entry.arena_mark = active_carve.mark;
            break :blk active_carve.window;
        } else blk: {
            entry.arena_mark = rt.vm_stack.mark();
            break :blk rt.vm_stack.carve(rt, total) orelse heap: {
                storage_on_heap = true;
                break :heap try rt.nativeAllocator().alloc(core.JSValue, total);
            };
        };
        errdefer rt.vm_stack.restore(entry.arena_mark);
        errdefer if (storage_on_heap) rt.nativeAllocator().free(slab_values);

        const frame_args = slab_values[0..frame_arg_count];
        const stack_window = slab_values[frame_arg_count..];
        if (move_args) {
            @memcpy(frame_args[0..copied_arg_count], moved_args[0..copied_arg_count]);
            @memset(moved_args[0..copied_arg_count], core.JSValue.undefinedValue());
        } else {
            for (args[0..copied_arg_count], 0..) |arg, index| frame_args[index] = arg;
        }
        @memset(frame_args[copied_arg_count..], core.JSValue.undefinedValue());
        const captures = target.captureSlice();
        entry.frame = .{
            .function = function,
            .this_value = target.this_value,
            .current_function = target.callable,
            .actual_arg_count = @intCast(args.len),
            .locals = stack_window[0..0],
            .args = frame_args,
            .var_refs = captures,
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .storage_values = if (storage_on_heap) slab_values else &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            stack_window,
        );
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        self.linkEntryCounted(entry);
        return entry;
    }

    /// Native-fence prologue for a published zero-parameter empty geometry.
    /// It deliberately does not set the ordinary empty-leaf bit: return still
    /// uses the native special-return arm, while publication skips the generic
    /// args/locals/open-ref/snapshot partitioning that the call facts prove is
    /// empty. Extra actual arguments are unobservable without arguments/rest/
    /// eval, but their full count and qjs stack-budget charge remain recorded.
    /// Receiver and callable remain borrowed from the native algorithm.
    fn pushNativeBoundaryEmpty(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        actual_arg_count: usize,
    ) HostError!*Entry {
        const function = target.fb;
        const execution = target.call_facts.execution;
        std.debug.assert(execution.simple_inline_empty_leaf or
            execution.raw_this_inline_empty_leaf);
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(
            function,
            actual_arg_count,
            true,
        );
        try vm_opcodes.enterInlineCallDepthBytes(self.ctx, global, planned_stack_bytes);
        errdefer vm_opcodes.leaveInlineCallDepthBytes(self.ctx, planned_stack_bytes);

        const entry = try self.acquireSlot(global);
        const rt = self.ctx.runtime;
        entry.return_action = .native_boundary;
        entry.continuation_payload = 0;
        entry.catch_target = null;

        const stack_count = @as(usize, function.stack_size) + 1;
        var storage_on_heap = false;
        const stack_window = if (rt.vm_stack.carveActiveMarked(stack_count)) |active_carve| blk: {
            entry.arena_mark = active_carve.mark;
            break :blk active_carve.window;
        } else blk: {
            entry.arena_mark = rt.vm_stack.mark();
            break :blk rt.vm_stack.carve(rt, stack_count) orelse heap: {
                storage_on_heap = true;
                break :heap try rt.nativeAllocator().alloc(core.JSValue, stack_count);
            };
        };
        errdefer rt.vm_stack.restore(entry.arena_mark);
        errdefer if (storage_on_heap) rt.nativeAllocator().free(stack_window);

        entry.frame = .{
            .function = function,
            .this_value = target.this_value,
            .current_function = target.callable,
            .actual_arg_count = @intCast(actual_arg_count),
            .planned_stack_bytes = @intCast(planned_stack_bytes),
            .locals = stack_window[0..0],
            .storage_values = if (storage_on_heap) stack_window else &.{},
            .ownership = .{
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
        };
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            stack_window,
        );
        entry.teardown = .{
            .simple = true,
            .special_return = true,
            .copy_argv = true,
        };
        self.linkEntryCounted(entry);
        return entry;
    }

    /// One leftover walk for copied vs moved args. `move_args` is runtime so
    /// the two specialized copies share this `noinline` body. Do not fold
    /// `setupSimpleInlineEntry` (its `noinline` is load-bearing for fib).
    noinline fn setupNativeBoundarySimpleEntry(
        move_args: bool,
        ctx: *core.JSContext,
        entry: *Entry,
        target: *const InlineTarget,
        args: []const core.JSValue,
        moved_args: []core.JSValue,
    ) HostError!void {
        const rt = ctx.runtime;
        const function = target.fb;
        std.debug.assert(nativeBoundarySimpleEligible(target));
        entry.catch_target = null;
        entry.teardown = .{
            .simple = true,
            .special_return = true,
        };

        const actual_arg_count = args.len;
        const frame_arg_count = frame_mod.frameArgCount(function, actual_arg_count);
        const snapshot_count = frame_mod.originalArgCount(
            actual_arg_count,
            frame_mod.argumentsNeedsOriginalSnapshot(function),
        );
        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const open_var_ref_count = frame_mod.frameOpenVarRefStorageCount(function);
        const open_slots = openVarRefValueSlots(open_var_ref_count);
        const args_and_locals = try std.math.add(usize, frame_arg_count, var_count);
        const through_stack = try std.math.add(usize, args_and_locals, stack_count);
        const through_open = try std.math.add(usize, through_stack, open_slots);
        const total = try std.math.add(usize, through_open, snapshot_count);

        var storage_on_heap = false;
        const slab_values = if (rt.vm_stack.carveActiveMarked(total)) |active_carve| blk: {
            entry.arena_mark = active_carve.mark;
            break :blk active_carve.window;
        } else blk: {
            entry.arena_mark = rt.vm_stack.mark();
            break :blk rt.vm_stack.carve(rt, total) orelse heap: {
                const heap_values = try rt.nativeAllocator().alloc(core.JSValue, total);
                storage_on_heap = true;
                break :heap heap_values;
            };
        };
        errdefer rt.vm_stack.restore(entry.arena_mark);
        errdefer if (storage_on_heap) rt.nativeAllocator().free(slab_values);

        const frame_args = slab_values[0..frame_arg_count];
        const locals_start = frame_arg_count;
        const stack_start = locals_start + var_count;
        const open_start = stack_start + stack_count;
        const snapshot_start = open_start + open_slots;
        const locals = slab_values[locals_start..][0..var_count];
        const stack_window = slab_values[stack_start..][0..stack_count];
        const original_args = slab_values[snapshot_start..][0..snapshot_count];
        const open_var_refs: []?*core.VarRef = if (open_slots == 0)
            &.{}
        else
            std.mem.bytesAsSlice(
                ?*core.VarRef,
                std.mem.sliceAsBytes(slab_values[open_start..][0..open_slots]),
            )[0..open_var_ref_count];

        @memset(locals, core.JSValue.undefinedValue());
        if (open_var_refs.len != 0) @memset(open_var_refs, null);

        // FrameCold allocation is the final failable operation. Source owners
        // therefore remain untouched on every setup failure.
        const cold: ?*frame_mod.Frame.FrameCold = if (snapshot_count == 0) null else blk: {
            const box = try rt.nativeAllocator().create(frame_mod.Frame.FrameCold);
            for (args, 0..) |arg, index| original_args[index] = arg;
            box.* = .{ .original_args = original_args };
            break :blk box;
        };

        if (move_args) {
            @memcpy(frame_args[0..actual_arg_count], moved_args);
            @memset(moved_args, core.JSValue.undefinedValue());
        } else {
            for (args, 0..) |arg, index| frame_args[index] = arg;
        }
        @memset(frame_args[actual_arg_count..], core.JSValue.undefinedValue());

        const captures = target.captureSlice();
        entry.frame = .{
            .function = function,
            .this_value = target.this_value,
            .current_function = target.callable,
            .actual_arg_count = @intCast(actual_arg_count),
            .locals = locals,
            .args = frame_args,
            .var_refs = captures,
            .open_var_refs = open_var_refs,
            .storage_values = if (storage_on_heap) slab_values else &.{},
            .ownership = .{
                .var_refs = if (captures.len > 0) .borrowed else .owned,
                .storage = if (storage_on_heap) .owned else .borrowed,
            },
            .cold = cold,
        };
        entry.stack = stack_mod.Stack.initFrameWindow(
            rt,
            rt.stack.frame_storage,
            stack_window,
        );
    }

    /// `pushMovedCall(.method)` for the frame a Proxy trap almost always
    /// takes: a simple callee given at least its declared arguments, with the
    /// Entry storage warm and room in the active arena chunk. Same frame,
    /// same accounting (`copy_argv` pricing, arguments moved into the slab),
    /// reached without `pushFrame`'s setup-path dispatch and fallible depth
    /// entry. Null is a pure miss: nothing committed, nothing moved.
    pub inline fn tryPushMovedMethodExactSimple(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        moved_values: []core.JSValue,
        return_action: ReturnAction,
        continuation_payload: u32,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(return_action == .proxy_get or return_action == .proxy_set or return_action == .proxy_has);
        const source = ArgsSource.initMoved(moved_values, true);
        const mode = methodSimpleInlineMode(target, source) orelse return null;
        if (mode != .moved_exact) return null;
        const entry = self.pushWarmSimpleFrame(comptime MethodSimpleInlineMode.moved_exact.shape(), true, global, target, source, fresh) orelse return null;
        entry.return_action = return_action;
        entry.continuation_payload = continuation_payload;
        return entry;
    }

    /// A plain or method call that passes fewer arguments than its simple
    /// callee declares (`mod(a)` for `function mod(a, b = P)`): the padded
    /// frame `pushFrame` reaches through `setupFallbackInlineEntry`, built
    /// from a warm Entry and the active arena chunk instead. Null is a pure
    /// miss; `pushPlainCall` / `pushMethodCall` decide again from scratch.
    pub inline fn tryPushPaddedSimple(
        self: *Machine,
        comptime layout: RegionLayout,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_start: [*]core.JSValue,
        argc: u16,
        fresh: *FreshRegs,
    ) ?*Entry {
        std.debug.assert(caller_stack.topPtr() == region_start);
        if (argc >= target.fb.arg_count) return null;
        const source = ArgsSource.initStack(region_start, argc, layout == .method);
        const entry = if (layout == .method) method: {
            const mode = methodSimpleInlineMode(target, source) orelse return null;
            if (mode != .stack_padded) return null;
            break :method self.pushWarmSimpleFrame(comptime MethodSimpleInlineMode.stack_padded.shape(), false, global, target, source, fresh) orelse return null;
        } else plain: {
            const mode = paddedSimpleInlineMode(target, source) orelse return null;
            break :plain switch (mode) {
                inline .sloppy, .strict => |padded| self.pushWarmSimpleFrame(comptime padded.shape(), false, global, target, source, fresh) orelse return null,
                .strict_snapshot => return null,
            };
        };
        entry.return_action = .next;
        entry.continuation_payload = 0;
        return entry;
    }

    /// The warm half of `pushFrame` for a simple frame of a known shape:
    /// commit the budget, claim the next Entry, carve the slab and run the
    /// same setup, with `pushFrame`'s `copy_argv` pricing. The caller
    /// publishes the continuation. Null with nothing committed when the
    /// Entry storage or the arena chunk is not warm.
    inline fn pushWarmSimpleFrame(
        self: *Machine,
        comptime shape: FrameShape,
        comptime copy_argv: bool,
        global: *core.Object,
        target: *const InlineTarget,
        source: ArgsSource,
        fresh: *FreshRegs,
    ) ?*Entry {
        comptime std.debug.assert(!shape.snapshot_args);
        const function = target.fb;
        const argc = source.argCount();
        const rt = self.ctx.runtime;
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, argc, copy_argv);
        const total = simpleInlineSlabTotal(shape, function, argc);
        const admitted = self.admitWarmEntry(rt, planned_stack_bytes, total) orelse return null;
        const entry = admitted.entry;
        setupSimpleInlineEntryWarm(shape, self.ctx, global, entry, target, source, admitted.carve);
        entry.teardown.copy_argv = copy_argv;
        entry.frame.planned_stack_bytes = @intCast(planned_stack_bytes);
        self.linkEntryCounted(entry);
        fresh.* = .{ .sp = entry.stack.topPtr(), .var_buf = entry.frame.locals.ptr };
        return entry;
    }

    /// A Proxy trap's frame that `popCallFree` can retire: simple, in its
    /// arena shape, nothing to close. Its continuation still has work to do
    /// on the caller's level, which the returning handler runs itself.
    pub inline fn trapFrameRetiresCallFree(dying: *const Entry) bool {
        const flags = dying.teardown;
        if (!flags.simple or flags.tail_chain or flags.special_return or flags.has_native_caller or flags.constructor_completion) return false;
        if (!dying.stack.isFrameWindow()) return false;
        return ordinaryFrameRetiresCallFree(dying);
    }

    /// Push a call whose owned receiver/callable/arguments already live in a
    /// temporary moved region. The frame setup consumes entries by replacing
    /// them with undefined; the caller remains responsible for freeing any
    /// entries left behind on setup failure.
    pub fn pushMovedCall(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        moved_values: []core.JSValue,
        layout: RegionLayout,
        return_action: ReturnAction,
        continuation_payload: u32,
    ) HostError!*Entry {
        const source = ArgsSource.initMoved(moved_values, layout == .method);
        const entry = if (layout == .method)
            try self.pushFrame(.moved_method, false, true, global, target, source)
        else
            try self.pushFrame(.generic, false, true, global, target, source);
        entry.return_action = return_action;
        if (return_action == .native_boundary) {
            entry.teardown.special_return = true;
        }
        entry.continuation_payload = switch (return_action) {
            .next => 0,
            .proxy_get, .proxy_set, .proxy_has => @intCast(continuation_payload),
            .for_of_next => continuation_payload,
            .to_boolean => 0,
            .discard => 0,
            .native_boundary => 0,
            .constructor, .async_complete, .generator_step => unreachable,
        };
        std.debug.assert(return_action != .native_boundary or
            (!entry.isEmptyLeaf() and !entry.isExactArgsLeaf() and !entry.isForwardedLeaf()));
        return entry;
    }

    pub fn pushAsyncMovedCall(self: *Machine, target: *const InlineTarget, moved_values: []core.JSValue, layout: RegionLayout, id: u32) HostError!*Entry {
        const entry = try self.pushFrame(.generic, false, true, self.global, target, ArgsSource.initMoved(moved_values, layout == .method));
        entry.return_action = .async_complete;
        entry.continuation_payload = id;
        entry.teardown.special_return = true;
        if (comptime builtin.is_test) TestMetricStorage.metrics.same_machine_async_calls += 1;
        return entry;
    }

    pub fn completeAsync(self: *Machine, id: u32, rejected: bool) HostError!core.JSValue {
        const boundary = self.async_completions.at(id);
        defer self.async_completions.release(id);
        try @import("promise_ops.zig").settleAsyncPromise(self.ctx, self.output, self.global, boundary.promise, boundary.value, rejected);
        if (rejected) @import("promise_ops.zig").clearHandledRejectionException(self.ctx);
        return boundary.promise;
    }

    /// The faulting frame has exhausted its own catch/finally handlers.
    fn catchAsyncBoundary(self: *Machine, err: HostError) HostError!bool {
        if (self.topEntry().return_action != .async_complete) return false;
        const id = self.topEntry().continuation_payload;
        self.async_completions.at(id).value = try exception_ops.promiseErrorValue(self.ctx, self.global, err);
        _ = self.popFrame();
        const promise = try self.completeAsync(id, true);
        self.currentLevel().stack.pushOwnedAssumeCapacity(promise);
        return true;
    }

    /// Try to push a simple bytecode iterator `next()` while borrowing the
    /// persistent `[iterator, next]` record from the suspended caller frame.
    /// A non-simple target returns null and retains the established dup/move
    /// path, whose general setup may outlive or mutate its source bindings.
    pub inline fn pushBorrowedIteratorNext(
        self: *Machine,
        global: *core.Object,
        target: *const InlineTarget,
        iterator_record: []core.JSValue,
        depth: u8,
    ) HostError!?*Entry {
        if (!isBorrowedIteratorSimpleInlineFrame(target, iterator_record)) return null;
        // The borrowed setup path ignores ArgsSource; pass the caller record as
        // a diagnostic witness without changing or taking either slot.
        const entry = try self.pushFrame(.borrowed_iterator, false, false, global, target, ArgsSource.initMoved(iterator_record, true));
        entry.return_action = .for_of_next;
        entry.continuation_payload = depth;
        return entry;
    }

    /// Warm-eligibility witness for the borrowed-iterator fast constructor:
    /// the dispatch arm gates on the borrowed-simple eligibility byte the
    /// authoritative selector (`isBorrowedIteratorSimpleInlineFrame`) would
    /// re-derive, plus a slab with no open var-ref tail — the shape whose
    /// authoritative slab (`setupBorrowedIteratorEntry`) is exactly the
    /// contiguous args/locals/operand windows carved below. `arg_count` and
    /// `var_count` may be non-zero (the dominant sloppy `next()` lowers its
    /// materialized `this` into loc0), both filled with undefined in place.
    inline fn assertBorrowedIteratorWarmEligible(function: *const bytecode.FunctionBytecode, call_facts: bytecode.CallFacts) void {
        const execution = call_facts.execution;
        std.debug.assert(execution.simple_inline_eligible or
            execution.strict_simple_inline_eligible or
            execution.strict_simple_snapshot_inline_eligible);
        std.debug.assert(frame_mod.frameOpenVarRefStorageCount(function) == 0);
    }

    /// Integer-pair JSValue read — the `loadValueAsIntPair` discipline from
    /// the return chain, applied at frame construction: left to itself LLVM
    /// copies the 16-byte record bindings through a q register, and the
    /// callee's very next opcodes read the freshly-built frame with integer
    /// loads (`push_this` reads the `this` tag word within a handful of
    /// dispatches), so the SIMD store fails store-to-load forwarding across
    /// the vector/integer domain. Two u64 loads keep the copy on integer
    /// registers and the stores x-pair-shaped.
    inline fn readValueAsIntPair(slot: *const core.JSValue) core.JSValue {
        if (comptime @sizeOf(core.JSValue) != 2 * @sizeOf(u64)) {
            return slot.*;
        }
        const words: *const [2]u64 = @ptrCast(@alignCast(slot));
        const lo = words[0];
        const hi = words[1];
        return @bitCast([2]u64{ lo, hi });
    }

    /// Warm, allocation-free borrowed-iterator `next()` construction — the
    /// borrowed_iterator family's twin of
    /// `tryPushCaptureLeafCallFast`, kept as an INDEPENDENT instance with its
    /// own publication tail (hot arms are never shared, including at the
    /// template layer; see `pushExactArgsLeafFrame` for the tail-merge
    /// re-scheduling hazard). The dispatch arm proved the borrowed-simple
    /// eligibility byte plus an open-var-ref-free slab, so ONE active-chunk
    /// carve covers the contiguous args/locals/operand windows and the
    /// undefined fill happens in place — the same frame
    /// `setupBorrowedIteratorEntry` builds, minus its noinline bl, the
    /// generic depth-accounting shell, the acquireSlot round-trip, and the
    /// mark/carve split. qjs anchor: JS_CallInternal's whole frame for
    /// this shape is one alloca plus seven sf stores.
    /// A null result is the established pure miss contract: call depth,
    /// arena watermark, the untouched caller iterator record, and Machine
    /// links are unchanged, so the caller can invoke
    /// `pushBorrowedIteratorNext` for first-use Entry allocation, chunk
    /// switching, heap fallback, OOM, or stack-overflow handling.
    pub inline fn tryPushBorrowedIteratorNextFast(
        self: *Machine,
        function: *const bytecode.FunctionBytecode,
        call_facts: bytecode.CallFacts,
        captures: []*core.VarRef,
        iterator_record: []core.JSValue,
        depth: u8,
    ) ?*Entry {
        assertBorrowedIteratorWarmEligible(function, call_facts);
        std.debug.assert(iterator_record.len == 2);
        const ctx = self.ctx;
        // K1 single pricing: one geometry derivation feeds admission, commit,
        // and the persisted Entry charge — the exact figure the generic path
        // prices for its argc==0 borrowed source, so the teardown release
        // stays in lockstep.
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(function, 0, false);
        if (!vm_opcodes.canEnterInlineCallDepthBytes(ctx, planned_stack_bytes)) return null;

        const index = self.depth;
        const chunk_index = index / entries_per_chunk;
        if (chunk_index >= self.chunk_count) return null;
        const entry = self.entryAt(index);

        const rt = ctx.runtime;
        const frame_arg_count: usize = @intCast(function.arg_count);
        const var_count: usize = function.var_count;
        const stack_count = @as(usize, function.stack_size) + 1;
        const carve = rt.vm_stack.carveActiveMarked(frame_arg_count + var_count + stack_count) orelse return null;

        vm_opcodes.commitInlineCallDepthBytes(ctx, planned_stack_bytes);
        entry.return_action = .for_of_next;
        entry.continuation_payload = depth;
        entry.catch_target = null;
        entry.arena_mark = carve.mark;
        return self.finishBorrowedIteratorFrame(entry, function, captures, iterator_record, carve.window, frame_arg_count, var_count);
    }

    /// Infallible publication tail for the warm borrowed-iterator frame —
    /// SEPARATE body from every established finish tail (hot arms are never
    /// shared). Field-for-field the frame `setupBorrowedIteratorEntry`
    /// publishes for the zero-storage geometry: both call bindings borrow
    /// the caller's iterator record (qjs JS_CallInternal reads
    /// `func_obj`/`this_obj` without retaining either, quickjs.c;
    /// the record slots stay untouched on the suspended caller stack and
    /// root both values until the continuation returns), `var_refs` aliases
    /// the closure's cell array (qjs `var_refs = p->u.func.var_refs`,
    /// quickjs.c), and the `.for_of_next` continuation was published
    /// by the warm constructor above before this tail linked the Entry.
    /// `teardown = {simple}` (no leaf bit): returns MUST route through the
    /// general continuation-carrying pop so `popAndResume` hands the result
    /// to the `.for_of_next` trampoline arm, and no teardown ever releases
    /// the borrowed bindings.
    inline fn finishBorrowedIteratorFrame(
        self: *Machine,
        entry: *Entry,
        function: *const bytecode.FunctionBytecode,
        captures: []*core.VarRef,
        iterator_record: []core.JSValue,
        slab: []core.JSValue,
        frame_arg_count: usize,
        var_count: usize,
    ) *Entry {
        const rt = self.ctx.runtime;
        const args = slab[0..frame_arg_count];
        const locals = slab[frame_arg_count..][0..var_count];
        const stack_window = slab[frame_arg_count + var_count ..];
        // One contiguous undefined fill for the adjacent args+locals prefix
        // (JS_CallInternal; zero for the capture-only `next()` shape, one
        // slot for the dominant sloppy this-in-loc0 lowering).
        @memset(slab[0 .. frame_arg_count + var_count], core.JSValue.undefinedValue());
        // No failable operation follows; both bindings stay caller-owned.
        // Field stores instead of a whole-struct literal so the one frame
        // field the callee's per-op hot path reloads at its head —
        // `frame.var_refs`, read by every get/put_var_ref dispatch — can be
        // ELIDED when the Entry slot still holds the same slice from the
        // previous iteration (the steady for-of state): re-storing it every
        // push put the callee's first var-ref bound/pointer loads on a
        // just-stored slot, and the measured stall on that head chain cost
        // more cycles than the whole warm-entry instruction win. The elision
        // is value-based (bitwise compare against defined slot contents —
        // chunk allocation pre-defines the field), so it holds regardless of
        // which frame shape last occupied the slot.
        const frame = &entry.frame;
        frame.function = function;
        frame.pc = 0;
        frame.this_value = readValueAsIntPair(&iterator_record[0]);
        frame.current_function = readValueAsIntPair(&iterator_record[1]);
        frame.actual_arg_count = 0;
        frame.planned_stack_bytes = @intCast(vm_opcodes.bytecodeFrameAllocaSize(function, 0, false));
        frame.locals = locals;
        frame.args = args;
        if (frame.var_refs.ptr != captures.ptr or frame.var_refs.len != captures.len) {
            frame.var_refs = captures;
        }
        frame.open_var_refs = &.{};
        frame.storage_values = &.{};
        frame.ownership = .{
            .var_refs = if (captures.len > 0) .borrowed else .owned,
            .storage = .borrowed,
        };
        frame.cold = null;
        entry.stack = stack_mod.Stack.initFrameWindow(rt, rt.stack.frame_storage, stack_window);
        entry.teardown = .{ .simple = true };
        self.linkEntry(entry);
        return entry;
    }

    /// Budget flavor for `tailCallReuse`. `.chain` (eval-tail) keeps the
    /// pre-PTC contract: the physical Entry is reused but the logical
    /// tail-chain budget keeps charging, so overflow behaves as if pushed.
    /// `.release` (strict op.tail_call, ES2015 PTC) retires the dying
    /// frame's logical charge — the chain occupies one logical unit.
    pub const TailBudgetMode = enum { chain, release };

    /// Tail-call execution: transactionally replace the top inline frame with
    /// a fresh frame for `target` while retaining the retired caller's logical
    /// stack unit. QuickJS performs a nested JS_CallInternal for OP_tail_call
    /// and only releases the caller after the callee returns. Build the target
    /// in the next reusable Entry while the caller remains current, then move
    /// the fully-prepared target into the caller's slot with no fallible work
    /// left. Thus every target setup error is caught at the original call site
    /// while successful chains still occupy one physical live Entry.
    /// The operand region starting at `region_base` lives on the dying frame's own
    /// operand stack, so it is moved into a scratch buffer before the frame
    /// (and the arena window backing its stack) is torn down. The region is
    /// `[callable, args...]`, or `[receiver, callable, args...]` when
    /// `has_receiver` (a tail-positioned method call, where the receiver
    /// becomes the reused frame's `this`).
    pub fn tailCallReuse(
        self: *Machine,
        global: *core.Object,
        caller_stack: *stack_mod.Stack,
        target: *const InlineTarget,
        region_base: usize,
        argc: u16,
        layout: RegionLayout,
        budget: TailBudgetMode,
    ) HostError!*Entry {
        std.debug.assert(self.depth > 0);
        // Check before moving operands or retiring the caller so overflow is
        // delivered at the intact tail-call site, like QuickJS's callee-entry
        // stack guard.
        const planned_stack_bytes = vm_opcodes.bytecodeFrameAllocaSize(target.fb, argc, false);
        try vm_opcodes.checkTailCallChainStackBudget(self.ctx, global, planned_stack_bytes);
        const has_receiver = layout == .method;
        const rt = self.ctx.runtime;

        const region_count = @as(usize, argc) + 1 + @as(usize, @intFromBool(has_receiver));
        // A plain tail call to a simple-frame callee is staged in method shape
        // with the frame `this` a plain call gives it -- the realm global for
        // a sloppy callee, undefined for a strict one -- as the receiver, so it
        // takes the moved simple frame instead of the general setup.
        const add_receiver = !has_receiver and nativeBoundarySimpleEligible(target);
        var plain_target = target.*;
        if (add_receiver) {
            std.debug.assert(target.this_value.is(.undefined_value));
            if (target.call_facts.execution.simple_inline_eligible) plain_target.this_value = global.value();
        }
        const frame_target: *const InlineTarget = if (add_receiver) &plain_target else target;
        const total = region_count + @intFromBool(add_receiver);
        var inline_buf: [10]core.JSValue = undefined;
        const moved: []core.JSValue = if (total <= inline_buf.len)
            inline_buf[0..total]
        else
            try rt.nativeAllocator().alloc(core.JSValue, total);
        defer if (total > inline_buf.len) rt.nativeAllocator().free(moved);
        if (add_receiver) moved[0] = plain_target.this_value;
        @memcpy(moved[@intFromBool(add_receiver)..], caller_stack.values[region_base..][0..region_count]);
        caller_stack.setLen(region_base);
        // `moved` now owns the call region (the receiver and callable plus any
        // args not yet transferred into the new frame). It is off the traced
        // stack, and past ten values it is native heap. Frame setup allocates
        // no GC object in production, but where native allocation may collect
        // (test and force-GC builds) the window must be a root.
        const moved_window: []core.JSValue = moved;
        const moved_slices = [_]core.runtime.ValueRootSlice{.{ .mutable = &moved_window }};
        var moved_roots = core.runtime.ValueRootFrame{ .slices = &moved_slices };
        if (comptime core.runtime.native_allocation.allocation_gc_trigger_enabled) moved_roots.activate(rt);
        defer if (comptime core.runtime.native_allocation.allocation_gc_trigger_enabled) moved_roots.deactivate(rt);

        // Keep inherited logical units occupied while replacing the physical
        // Entry. The prepared target temporarily occupies the next slot, but
        // pushFrame does not link it until every fallible setup step succeeds.
        const dying = self.topEntry();
        const inherited_budget: Entry.TailChainBudget = if (dying.teardown.tail_chain)
            dying.tailChainBudgetSlot().*
        else
            .{ .extra_depth = 0, .planned_stack_bytes = 0 };
        const dying_prev = dying.prev;
        const dying_arena_mark = dying.arena_mark;
        // Committed charge persisted at construction; the recompute is the
        // Debug lockstep guard against any constructor missing the store.
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));

        const entry = try self.pushFrame(
            .generic,
            true,
            false,
            global,
            frame_target,
            ArgsSource.initMoved(moved, has_receiver or add_receiver),
        );
        // From here through publication there are no fallible operations.
        // Fold the caller's continuation and arena watermark into the target
        // before retiring its values.
        var continuation = dying.takeContinuation();
        entry.adoptContinuation(&continuation);
        // Generic setup leaves the dead native-caller slot unspecified, and the
        // TailChainBudget below may overwrite it. Initialize it first so the
        // whole Entry is defined before it moves into the reused slot.
        entry.native_caller = core.JSValue.undefinedValue();
        switch (budget) {
            .chain => {
                entry.teardown.tail_chain = true;
                entry.tailChainBudgetSlot().* = .{
                    .extra_depth = inherited_budget.extra_depth + 1,
                    .planned_stack_bytes = inherited_budget.planned_stack_bytes + dying_stack_bytes,
                };
            },
            .release => {
                // ES2015 PTC (strict op.tail_call): the replacement occupies
                // one logical unit. Release the dying frame's depth and
                // planned bytes now so a 1e6 source tail chain stays within
                // the depth budget. The arena is not reclaimed: the target's
                // slab sits above the dying window and the chain inherits the
                // dying mark, so it rewinds only when the chain returns.
                vm_opcodes.leaveInlineCallDepthBytes(self.ctx, dying_stack_bytes);
                entry.teardown.tail_chain = false;
            },
        }
        entry.arena_mark = dying_arena_mark;

        dying.deinitForTailReplacement(self.ctx);
        entry.prev = dying_prev;
        // The retired caller published its argument window in this very Stack;
        // the replacement reuses the slot, so the window must not outlive it.
        self.endPendingCallRegion();
        dying.* = entry.*;
        self.top = dying;
        self.depth -= 1;
        return dying;
    }

    /// A retiring Entry ends any pending call window: the call that
    /// published it has completed or is unwinding. The window's lifetime test
    /// (`windowFor`: its Stack's top sits exactly at the window) cannot tell
    /// a finished call from a live one -- a caller's top returns to the same
    /// address whenever later operands are popped back to it, and a native
    /// call that sets its top there (`Array.from(x)` after `g()`) would make
    /// the tracer read the finished call's dead argument slots. The same
    /// holds for the dying Entry's own Stack slot, which will be reused.
    inline fn endPendingCallRegion(self: *Machine) void {
        self.pending_call_region.len = 0;
    }

    /// Retire the top inline frame through the single qjs-style `done:`
    /// epilogue. The returned continuation owns its atom until it is consumed,
    /// transferred to a tail-call replacement, or explicitly deinitialized.
    inline fn popFrameMode(self: *Machine, comptime returned: bool) ReturnContinuation {
        const dying = self.topEntry();
        // A frame that carries retired tail callers releases their accumulated
        // budget too, which means reading an overlay before teardown and a
        // second pass over the runtime's depth and byte counters. An ordinary
        // frame's budget is statically {0, 0}, so it used to build that struct,
        // hold it live across teardown, and subtract zero from two hot runtime
        // fields on every single return. The whole shape now lives in the
        // outlined twin below and this path never mentions it again; the bit
        // tested here is in the same `teardown` byte deinitReturned already
        // loads for its own flags.
        if (dying.teardown.tail_chain) return self.popTailChainFrameMode(returned);
        // A generator's resident Entry borrows its frame and stack from the
        // generator: it is retired by the generator's own completion, never
        // by the frame teardown below.
        if (dying.return_action == .generator_step) return self.popGeneratorStepAbrupt();
        // Committed charge persisted at construction; the recompute is the
        // Debug lockstep guard against any constructor missing the store.
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));
        const continuation = dying.takeContinuation();
        if (returned)
            dying.deinitReturned(self.ctx)
        else
            dying.deinit(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytes(self.ctx, dying_stack_bytes);
        self.depth -= 1;
        // Unlink — qjs `rt->current_stack_frame = sf->prev_frame;` at the
        // done: epilogue.
        self.top = dying.prev;
        self.endPendingCallRegion();
        return continuation;
    }

    /// An abrupt completion reached a generator stepped in this Machine: the
    /// generator is finished, as when its resume throws through the native
    /// driver, and the continuation tells the unwinder which for-of record
    /// to abandon.
    noinline fn popGeneratorStepAbrupt(self: *Machine) ReturnContinuation {
        const dying = self.topEntry();
        const continuation = dying.takeContinuation();
        @import("zjs_vm.zig").unlinkGeneratorStepFinished(self, dying);
        return continuation;
    }

    /// Make a resident Entry (one that lives outside the chunks, with its
    /// frame and stack already in place) the running frame.
    pub inline fn linkResidentEntry(self: *Machine, entry: *Entry) void {
        self.linkEntryCounted(entry);
    }

    /// Take a resident Entry off the top without touching its frame or stack.
    pub inline fn unlinkResidentEntry(self: *Machine, entry: *Entry) void {
        std.debug.assert(entry == self.topEntry());
        self.depth -= 1;
        self.top = entry.prev;
        self.endPendingCallRegion();
    }

    /// `popFrameMode` for a frame that inherited the logical depth and planned
    /// bytecode-stack cost of tail callers whose Entry storage was reused. Same
    /// sequence as the ordinary twin plus the inherited-budget release, kept out
    /// of line so an ordinary return neither materializes the overlay nor pays
    /// the second counter pass. `returned` is runtime here rather than comptime:
    /// this path is entered once per tail chain, not once per call.
    noinline fn popTailChainFrameMode(self: *Machine, returned: bool) ReturnContinuation {
        const dying = self.topEntry();
        std.debug.assert(dying.teardown.tail_chain);
        // Read the overlay before teardown. The final replacement releases
        // its own unit and every retired tail caller it represents.
        const chain_budget: Entry.TailChainBudget = dying.tailChainBudgetSlot().*;
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));
        const continuation = dying.takeContinuation();
        if (returned)
            dying.deinitReturned(self.ctx)
        else
            dying.deinit(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytes(self.ctx, dying_stack_bytes);
        self.ctx.runtime.stack.releaseFrames(chain_budget.extra_depth, chain_budget.planned_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
        return continuation;
    }

    /// `popFrameMode` for a frame `isOrdinaryReturn` already cleared. No
    /// tail-chain budget to release, no continuation to move out, no special
    /// completion to discriminate -- so none of that is re-asked. Returns
    /// nothing because a plain completion carries no payload for the caller.
    pub inline fn popOrdinaryFrame(self: *Machine) void {
        const dying = self.topEntry();
        std.debug.assert(dying.isOrdinaryReturn());
        // The classification never reads the payload, so this is the one check
        // on this path that is not circular: it catches a producer that
        // installed a continuation payload without the tag that goes with it,
        // which is exactly the frame this path would drop on the floor.
        std.debug.assert(dying.continuation_payload == 0);
        // Committed charge persisted at construction; the recompute is the
        // Debug lockstep guard against any constructor missing the store.
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));
        dying.deinitOrdinaryReturned(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytes(self.ctx, dying_stack_bytes);
        self.depth -= 1;
        // Unlink — qjs `rt->current_stack_frame = sf->prev_frame;` at the
        // done: epilogue.
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    const call_free_open_window_max: usize = 4;

    /// Whether `popCallFree` may retire `dying`: a plain completion (ordinary
    /// frame, or an exact-args or empty leaf whose operand window is empty)
    /// that still has its arena shape, has no cell to close, and returns to
    /// a frame that can be resumed in place. Everything it reads is decided by the time the body
    /// returns, so the return handlers ask it before choosing a body.
    pub const CallFreeReturn = enum { no, plain, discard, constructor };

    pub inline fn returnsCallFree(self: *const Machine, comptime valueless: bool, dying: *const Entry, window_empty: bool) CallFreeReturn {
        // Below the first Entry is the driver's own frame (the body of a
        // generator resumed natively, a callback's caller): resumable in
        // place unless it is stopped at a boundary or runs unmaterialized
        // fixture bytecode.
        if (dying.prev == null) {
            if (self.l0.stop_before_pc != null or self.l0.level.frame.function.byte_code == null) return .no;
        }
        if (!dying.stack.isFrameWindow()) return .no;
        if (dying.isOrdinaryReturn()) return if (ordinaryFrameRetiresCallFree(dying)) .plain else .no;
        // An accessor store's setter is the same frame with its result
        // dropped. Asked only by `return_undef`, how a setter body ends, so
        // that the value-returning handler carries no arm for it.
        if (valueless and dying.return_action == .discard and dying.teardown.simple and
            @as(u8, @bitCast(dying.teardown)) & @as(u8, @bitCast(Entry.extended_completion_flags)) == 0)
            return if (ordinaryFrameRetiresCallFree(dying)) .discard else .no;
        if (dying.teardown.constructor_completion) return if (constructorReturnsCallFree(dying)) .constructor else .no;
        if (dying.return_action != .next or dying.teardown.special_return or dying.teardown.tail_chain) return .no;
        // A leaf may return over live operands (a trailing expression
        // statement's value is not dropped before `return`). They are dead
        // with the frame: its window lies above the watermark this restores
        // and nothing traces it once the Entry is unlinked.
        _ = window_empty;
        return if (dying.isEmptyLeaf() or dying.isExactArgsLeaf()) .plain else .no;
    }

    /// An ordinary frame still in its arena shape with nothing to close.
    inline fn ordinaryFrameRetiresCallFree(dying: *const Entry) bool {
        if (dying.frame.cold != null or dying.frame.ownership.storage != .borrowed) return false;
        // A function that can open cells publishes a window for them; an
        // activation that opened none leaves it all null, and then there
        // is nothing to close. Only a short window is worth the look.
        const open_n: usize = dying.frame.function.openVarRefCount();
        if (open_n == 0) return true;
        if (open_n > call_free_open_window_max) return false;
        const window = dying.frame.open_var_refs.ptr;
        var any: usize = 0;
        for (0..open_n) |index| any |= @intFromPtr(window[index]);
        return any == 0;
    }

    /// The constructor arm of `returnsCallFree`: a base constructor's simple
    /// frame, still in its arena shape with no cell opened, whose allocation
    /// profile already covers the instance it built. That is every `new` of
    /// a settled constructor; the profile's first observations, a derived
    /// constructor and a frame that left the simple shape take
    /// `popConstructorReturn`.
    inline fn constructorReturnsCallFree(dying: *const Entry) bool {
        std.debug.assert(dying.return_action == .constructor and !dying.teardown.tail_chain);
        if (!dying.teardown.simple or dying.teardown.special_return or dying.teardown.has_native_caller) return false;
        if (dying.frame.cold != null or dying.frame.ownership.storage != .borrowed) return false;
        const function = dying.frame.function;
        if (function.openVarRefCount() != 0) return false;
        const instance = core.value_semantics.objectFromValue(dying.native_caller) orelse return false;
        // `noteConstructorAllocation` with nothing to record.
        const hot = function.hotExtensionCanonical() orelse return false;
        return switch (hot.ctor_alloc.state) {
            .inert => true,
            .live => instance.shape_ref.prop_count <= hot.ctor_alloc.capacity,
            else => false,
        };
    }

    /// The return epilogue for a frame `returnsCallFree` admitted: restore the
    /// arena watermark, release the logical unit, unlink. It is the common
    /// tail of `popOrdinaryFrame` and the two leaf pops with every branch
    /// that could reach a call already ruled out, so a return handler built
    /// on it needs no frame of its own.
    pub inline fn popCallFree(self: *Machine, rt: *core.JSRuntime, dying: *Entry) void {
        std.debug.assert(rt == self.ctx.runtime);
        std.debug.assert(dying == self.topEntry());
        std.debug.assert(dying.continuation_payload == 0);
        std.debug.assert(dying.teardown.simple);
        std.debug.assert(!dying.teardown.constructor_completion or dying.frame.locals.ptr + dying.frame.locals.len == dying.stack.values);
        if (comptime builtin.mode == .Debug) {
            if (!dying.teardown.constructor_completion and !dying.isEmptyLeaf() and !dying.isExactArgsLeaf())
                for (dying.frame.open_var_refs) |cell| std.debug.assert(cell == null);
        }
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        rt.vm_stack.restore(dying.arena_mark);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Retire an abruptly-completed or tail-replaced frame.
    pub inline fn popFrame(self: *Machine) ReturnContinuation {
        return self.popFrameMode(false);
    }

    /// Retire a frame after its return value has been moved out of the callee
    /// operand window.
    pub inline fn popReturnedFrame(self: *Machine) ReturnContinuation {
        return self.popFrameMode(true);
    }

    /// Retire a synchronous callback at its native fence without routing the
    /// already-known continuation through the ordinary `.next` selector.
    /// This is deliberately not an empty/exact leaf epilogue: every simple
    /// frame still releases its complete locals/args/open-ref resource set,
    /// while non-simple and tail-replacement frames retain the authoritative
    /// returned-frame cleanup. Only the cold `.native_boundary` continuation
    /// selects this adapter, so ordinary return layout is unchanged.
    pub inline fn popReturnedNativeBoundary(self: *Machine, rt: *core.JSRuntime) void {
        const dying = self.topEntry();
        std.debug.assert(rt == self.ctx.runtime);
        std.debug.assert(dying.isNativeBoundaryReturn());
        std.debug.assert(dying.continuation_payload == 0 or dying.continuation_payload == LeanFrame.marker);

        if (dying.continuation_payload == LeanFrame.marker) {
            self.popReturnedLean(rt, dying);
            return;
        }

        const chain_budget: Entry.TailChainBudget = if (dying.teardown.tail_chain)
            dying.tailChainBudgetSlot().*
        else
            .{ .extra_depth = 0, .planned_stack_bytes = 0 };
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));

        if (dying.canUseSimpleTeardown())
            dying.deinitSimple(self.ctx)
        else
            dying.deinitReturned(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying_stack_bytes);
        rt.stack.releaseFrames(chain_budget.extra_depth, chain_budget.planned_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Fence return of a lean frame (`LeanFrame`): geometry and ownership
    /// were fixed at the site, so the return is the arena restore, the
    /// budget release and the unlink. The three facts simple teardown
    /// depends on -- no FrameCold, borrowed storage, arena window -- are
    /// static for this shape: FrameCold is only installed at frame
    /// construction (new.target, an original-args snapshot), storage
    /// ownership only changes at construction, and the frame-window ownership
    /// is only flipped by the generator park (not a simple leaf). A tail
    /// call that reuses the physical Entry rebuilds it as a generic frame and
    /// drops the marker (`adoptContinuation`).
    pub inline fn popReturnedLean(self: *Machine, rt: *core.JSRuntime, dying: *Entry) void {
        std.debug.assert(dying == self.topEntry());
        std.debug.assert(dying.return_action == .native_boundary);
        std.debug.assert(dying.continuation_payload == LeanFrame.marker);
        std.debug.assert(dying.canUseSimpleTeardown());
        std.debug.assert(!dying.teardown.tail_chain);
        std.debug.assert(dying.frame.function.openVarRefCount() == 0);
        rt.vm_stack.restore(dying.arena_mark);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying.frame.planned_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Retire the proven ordinary empty-leaf return without materializing its
    /// statically fixed `.next/0` continuation. This is intentionally separate
    /// from popFrame: abrupt completion must still inspect and release the
    /// callee's live operand window through general teardown.
    pub inline fn popReturnedEmptyLeaf(self: *Machine, rt: *core.JSRuntime) void {
        const dying = self.topEntry();
        // Vm-resident rt (see tailcall_dispatch.Vm.rt): the return handler
        // hands the runtime in, replacing the machine→ctx→runtime chain.
        std.debug.assert(rt == self.ctx.runtime);
        std.debug.assert(dying.isEmptyLeaf());
        std.debug.assert(!dying.teardown.tail_chain);
        std.debug.assert(dying.return_action == .next);
        std.debug.assert(dying.continuation_payload == 0);
        // Published empty-leaf geometry is zero-arg (bytecode.zig
        // empty_leaf_geometry) and never copy_argv-priced, so the padded-argv
        // prefix is statically empty.
        std.debug.assert(!dying.teardown.copy_argv);
        std.debug.assert(dying.frame.function.arg_count == 0);
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeLeafFrameAllocaSize(dying.frame.function));
        // Inline epilogue: the hot leg is just the arena watermark restore;
        // keeping it in the return handler removes the only bl/ret on the
        // empty-leaf return path.
        // A spread call can grow the leaf's operand stack out of its arena
        // window onto the heap; that frame takes the general teardown.
        if (dying.stack.isFrameWindow()) dying.deinitEmptyLeafInline(rt) else dying.deinitGeneral(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Exact-args twin of `popReturnedEmptyLeaf`. Its inline epilogue restores
    /// the arena watermark and does not walk the borrowed args window; abrupt
    /// completion still inspects and releases the callee through general
    /// teardown. Internal
    /// method adapters can share this geometry and apply their semantic result
    /// transform immediately after teardown.
    pub inline fn popReturnedExactArgsLeaf(self: *Machine, rt: *core.JSRuntime) void {
        const dying = self.topEntry();
        // Vm-resident rt (see popReturnedEmptyLeaf).
        std.debug.assert(rt == self.ctx.runtime);
        std.debug.assert(dying.isExactArgsLeaf());
        std.debug.assert(!dying.teardown.tail_chain);
        std.debug.assert(dying.return_action == .next or dying.return_action == .to_boolean or dying.return_action == .discard);
        std.debug.assert(dying.continuation_payload == 0);
        // This bit also covers the capture (argc==0) family. The epilogue does
        // not walk args; only the copy_argv pricing select is statically
        // false here (neither the exact nor the capture finisher sets it).
        std.debug.assert(!dying.teardown.copy_argv);
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            false,
        ));
        // A spread call can grow the leaf's operand stack out of its arena
        // window onto the heap; that frame takes the general teardown.
        if (dying.stack.isFrameWindow()) dying.deinitExactArgsLeafInline(rt) else dying.deinitGeneral(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Forwarded-leaf twin of `popReturnedEmptyLeaf` (O3). Its inline
    /// epilogue restores the arena watermark and does not release the native
    /// `call` frame. Abrupt completion still inspects and releases the callee
    /// through general
    /// teardown (whose `native_caller` root, `traceEntryExtras`, covers the same
    /// ownership).
    pub inline fn popReturnedForwardedLeaf(self: *Machine, rt: *core.JSRuntime) void {
        const dying = self.topEntry();
        // Vm-resident rt (see popReturnedEmptyLeaf).
        std.debug.assert(rt == self.ctx.runtime);
        std.debug.assert(dying.isForwardedLeaf());
        std.debug.assert(!dying.teardown.tail_chain);
        std.debug.assert(dying.return_action == .next);
        std.debug.assert(dying.continuation_payload == 0);
        // Both forwarded shapes release the leaf figure: the zero-arg one
        // commits with copy_argv pricing but its padded-argv prefix is empty,
        // and the exact-args one commits `bytecodeLeafFrameAllocaSize`
        // directly (argc == arg_count, so that prefix is empty too).
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeLeafFrameAllocaSize(dying.frame.function));
        // A spread call can grow the leaf's operand stack out of its arena
        // window onto the heap; that frame takes the general teardown.
        if (dying.stack.isFrameWindow()) dying.deinitForwardedLeafInline(rt) else dying.deinitGeneral(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytesRt(rt, dying_stack_bytes);
        self.depth -= 1;
        self.top = dying.prev;
        self.endPendingCallRegion();
    }

    /// Pop the top inline frame after a completed return. Ordinary calls push
    /// `result` onto the caller stack; continuations retain it in the driver's
    /// return slot until their post-call action runs. Takes ownership of
    /// `result` either way and returns the selected action.
    pub fn popReturn(self: *Machine, result: core.JSValue) ReturnContinuation {
        if (self.topEntry().return_action == .async_complete)
            self.async_completions.at(self.topEntry().continuation_payload).value = result;
        if (self.topEntry().isNativeBoundaryReturn()) {
            self.popReturnedNativeBoundary(self.ctx.runtime);
            return .{ .action = .native_boundary, .payload = 0 };
        }
        if (self.topEntry().completesConstructor()) {
            const completed = self.popConstructorReturn(result);
            self.currentLevel().stack.pushOwnedAssumeCapacity(completed);
            return .{ .action = .next, .payload = 0 };
        }
        const continuation = self.popReturnedFrame();
        if (continuation.action == .next) {
            std.debug.assert(continuation.payload == 0);
            self.currentLevel().stack.pushOwnedAssumeCapacity(result);
        }
        return continuation;
    }

    /// Apply constructor return completion, fused to qjs's construct-return
    /// two-branch: after the shared done: epilogue
    /// JS_CallConstructorInternal keeps only a tag test plus one free.
    /// A base Entry still owns its fallback
    /// instance: an object result replaces it, while every primitive is
    /// discarded in favor of the instance. A derived Entry carries the
    /// undefined no-fallback sentinel and forwards the checked result.
    ///
    /// Static proof that `constructor_completion AND tail_chain` is
    /// unsatisfiable, so this pop performs no tail-chain probe and no budget
    /// overlay read: `tail_chain` is set only by `tailCallReuse` (the
    /// replacement Entry above), whose single entry point is gated by
    /// `!completesConstructor()` (tailcall_dispatch.zig `.tail` arm), and the
    /// replacement is rebuilt as a generic non-constructor frame, so no
    /// tail-chain carrier ever holds `constructor_completion`; a
    /// `.constructor` continuation reaching the driver is `unreachable`
    /// (tailcall_dispatch.zig op_post_call_continuation / run switch arms).
    ///
    /// The fallback moves out by plain read: the retired Entry's
    /// `native_caller`/`constructor_completion` states are dead after this
    /// pop (the next push reinitializes the slot), so the retired
    /// takeConstructorFallback round-trip (store undefined + clear flag) was
    /// two stores per `new` feeding only the shared deinit family's
    /// flag-guarded release, which the dedicated teardown twin excludes
    /// statically. Abrupt completion keeps that shared family: an exception
    /// in the body enters `Entry.deinit` with the flag still SET and
    /// keeps the fallback rooted until teardown
    /// (`traceEntryExtras`) — the two routes are mutually exclusive.
    ///
    /// Outline on purpose: the return handler pays one bl here instead of
    /// growing its resident body (the ninth-knife frame-boundary lesson).
    pub noinline fn popConstructorReturn(self: *Machine, result: core.JSValue) align(16) core.JSValue {
        const dying = self.topEntry();
        std.debug.assert(dying.teardown.constructor_completion);
        std.debug.assert(!dying.teardown.has_native_caller);
        std.debug.assert(!dying.teardown.tail_chain);
        std.debug.assert(dying.return_action == .constructor);
        std.debug.assert(dying.continuation_payload == 0);
        const fallback = dying.native_caller;
        if (!fallback.is(.undefined_value)) {
            call_runtime.noteConstructorAllocation(dying.frame.function, fallback);
        } else if (dying.frame.function.isDerivedClassConstructor()) {
            // No eager instance: `this` came from `super()`. What the
            // constructor returns is the finished object, and its field
            // count is what the next `super()` chain should allocate.
            call_runtime.noteConstructorAllocation(dying.frame.function, result);
        }
        // Committed charge persisted at construction; the recompute is the
        // Debug lockstep guard against any constructor missing the store.
        const dying_stack_bytes: usize = dying.frame.planned_stack_bytes;
        std.debug.assert(dying_stack_bytes == vm_opcodes.bytecodeFrameAllocaSize(
            dying.frame.function,
            dying.frame.actual_arg_count,
            dying.teardown.copy_argv,
        ));
        dying.deinitConstructorReturned(self.ctx);
        vm_opcodes.leaveInlineCallDepthBytes(self.ctx, dying_stack_bytes);
        self.depth -= 1;
        // Unlink — qjs `rt->current_stack_frame = sf->prev_frame;` at the
        // done: epilogue.
        self.top = dying.prev;
        self.endPendingCallRegion();
        if (fallback.is(.undefined_value)) return result;
        if (result.is(.object)) {
            return result;
        }
        return fallback;
    }

    /// Abruptly retire every Entry above `depth` without attempting another
    /// observable catch/IteratorClose operation. This is the recovery tail for
    /// an error raised while the bounded unwind itself is already cleaning up.
    pub fn discardToDepth(self: *Machine, depth: usize) void {
        std.debug.assert(depth <= self.depth);
        while (self.depth > depth) {
            var continuation = self.popFrame();
            if (continuation.action == .async_complete) self.async_completions.release(continuation.payload);
            continuation.deinit();
        }
    }

    /// Native-fence variant of `unwindForError`: catches remain visible inside
    /// the callback segment, but an uncaught callback error stops exactly at
    /// `fence_depth`. The suspended outer bytecode frame cannot catch until
    /// the native builtin has regained control and run its cleanup.
    pub fn unwindForErrorToDepth(
        self: *Machine,
        global: *core.Object,
        fence_depth: usize,
        err: HostError,
    ) HostError!bool {
        std.debug.assert(fence_depth <= self.depth);
        errdefer self.discardToDepth(fence_depth);
        const ctx = self.ctx;
        while (self.depth > fence_depth) {
            if (try self.catchAsyncBoundary(err)) return true;
            var continuation = self.popFrame();
            const iterator_next_depth: ?u8 = if (continuation.action == .for_of_next or continuation.action == .generator_step)
                continuation.takeForOfDepth()
            else
                null;
            continuation.deinit();

            // The outer level belongs to the still-running native builtin.
            // Do not close its iterators or consult its catch markers yet.
            if (self.depth == fence_depth) return false;

            const level = self.currentLevel();
            if (iterator_next_depth) |depth| {
                try forof_ops.abandonForOfIteratorAtDepth(level.stack, depth);
            }
            try forof_ops.closeStackTopForOfIteratorForPendingError(ctx, self.output, global, level.stack);
            if (try call_runtime.tryCatchInFrame(ctx, self.output, level.stack, level.frame, level.catch_target, global, err)) return true;
        }
        return false;
    }

    /// Unwind inline frames looking for a catch handler for `err`. The top
    /// (faulting) frame has already had its in-frame catch attempt fail.
    /// Returns true when some lower frame caught the error; the machine's
    /// current level is then the handling frame. Returns false when the
    /// error must propagate out of the dispatch loop (all inline frames are
    /// then already torn down).
    pub fn unwindForError(self: *Machine, global: *core.Object, err: HostError) HostError!bool {
        const ctx = self.ctx;
        while (self.depth > 0) {
            if (try self.catchAsyncBoundary(err)) return true;
            var continuation = self.popFrame();
            const iterator_next_depth: ?u8 = if (continuation.action == .for_of_next or continuation.action == .generator_step)
                continuation.takeForOfDepth()
            else
                null;
            continuation.deinit();

            const level = self.currentLevel();
            // The continuation survives proper-tail-call replacement, so an
            // abrupt bytecode `next()` can retire exactly its own record before
            // ordinary unwind closes any enclosing iterators.
            if (iterator_next_depth) |depth| {
                try forof_ops.abandonForOfIteratorAtDepth(level.stack, depth);
            }
            try forof_ops.closeStackTopForOfIteratorForPendingError(ctx, self.output, global, level.stack);
            if (try call_runtime.tryCatchInFrame(ctx, self.output, level.stack, level.frame, level.catch_target, global, err)) return true;
            if (self.depth == 0) return false;
        }
        return false;
    }
};

// ----- Async completion records -----
// Rooted async completion records owned by a Machine, independent of callee arenas.
const Value = core.JSValue;
pub const Boundary = struct {
    promise: Value = Value.undefinedValue(),
    value: Value = Value.undefinedValue(),
    callee: Value = Value.undefinedValue(),
};
comptime {
    std.debug.assert(@sizeOf(Boundary) <= 96);
}

pub const Store = struct {
    first: Boundary = .{},
    chunks: ?*Chunk = null,
    count: u32 = 0,
    const per_chunk = 16;
    const Chunk = struct { next: ?*Chunk = null, slots: [per_chunk]Boundary = undefined };

    /// Reserve an initialized root before Promise/frame allocation. Overflow
    /// is allocated once per depth high water, never once per helper call.
    pub fn begin(self: *Store, rt: *core.JSRuntime, callee: Value) !u32 {
        const id = self.count;
        if (id == std.math.maxInt(u32)) return error.OutOfMemory;
        if (id != 0) {
            var link = &self.chunks;
            var remaining = (id - 1) / per_chunk;
            while (true) {
                if (link.* == null) {
                    const chunk = try rt.nativeAllocator().create(Chunk);
                    chunk.* = .{};
                    link.* = chunk;
                }
                if (remaining == 0) break;
                link = &link.*.?.next;
                remaining -= 1;
            }
        }
        self.count += 1;
        self.at(id).* = .{ .callee = callee };
        return id;
    }
    pub fn at(self: *Store, id: u32) *Boundary {
        std.debug.assert(id < self.count);
        if (id == 0) return &self.first;
        var chunk = self.chunks.?;
        var remaining = (id - 1) / per_chunk;
        while (remaining != 0) : (remaining -= 1) chunk = chunk.next.?;
        return &chunk.slots[(id - 1) % per_chunk];
    }
    pub fn release(self: *Store, id: u32) void {
        std.debug.assert(self.count != 0 and id == self.count - 1);
        self.at(id).* = .{};
        self.count -= 1;
    }
    pub fn trace(self: *Store, visitor: *core.runtime.RootVisitor) core.runtime.RootTraceError!void {
        for (0..self.count) |i| {
            const slot = self.at(@intCast(i));
            try visitor.value(&slot.promise);
            try visitor.value(&slot.value);
            try visitor.value(&slot.callee);
        }
    }
    pub fn deinit(self: *Store, rt: *core.JSRuntime) void {
        std.debug.assert(self.count == 0);
        var node = self.chunks;
        while (node) |chunk| {
            node = chunk.next;
            rt.nativeAllocator().destroy(chunk);
        }
        self.chunks = null;
    }
};
test "no-suspend async overflow allocation failure leaves published roots intact" {
    const rt = try core.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var store = Store{};
    defer store.deinit(rt);
    const first = try store.begin(rt, Value.int32(7));
    store.at(first).promise = Value.int32(11);
    rt.setNativeBytesLimitForTest(0);
    try std.testing.expectError(error.OutOfMemory, store.begin(rt, Value.int32(8)));
    rt.setNativeBytesLimitForTest(null);
    try std.testing.expectEqual(@as(u32, 1), store.count);
    try std.testing.expect(store.chunks == null);
    try std.testing.expectEqual(@as(?i32, 7), store.at(first).callee.as(.int));
    try std.testing.expectEqual(@as(?i32, 11), store.at(first).promise.as(.int));
    store.release(first);
    try std.testing.expectEqual(@as(u32, 0), store.count);
    try std.testing.expect(store.first.promise.is(.undefined_value) and store.first.callee.is(.undefined_value));
}

// ----- Active-invocation root tracing -----
// Exec-owned no-fail root walk for `JSRuntime.execution.active_invocation`,
// reached through `engine_services.traceActiveInvocations`.
//
// Live windows only: typed Frame slices, Stack `top_ptr` prefix, VarRef
// cells that are present, and Entry.native_caller when that slot is a
// JSValue. Unused slab/stack capacity is not visited.
const RootTraceError = core.runtime.RootTraceError;
const RootVisitor = core.runtime.RootVisitor;
pub fn traceRoots(innermost: *ActiveInvocation, visitor: *RootVisitor) RootTraceError!void {
    var current: ?*ActiveInvocation = innermost;
    while (current) |invocation| {
        try traceMachine(invocation.machine, visitor);
        current = invocation.previous;
    }
}

fn traceMachine(machine: *Machine, visitor: *RootVisitor) RootTraceError!void {
    const rt = machine.ctx.runtime;
    const pending = &machine.pending_call_region;
    try machine.async_completions.trace(visitor);
    // A completed call's result crosses the dispatch outcome switch here,
    // after the callee's frame and operand stack are gone. The Machine may
    // be heap-resident (HostInvocation), out of reach of the stack scan.
    try visitor.value(&machine.vm.return_value);
    try traceFrame(rt, machine.l0.level.frame, visitor);
    try traceStack(machine.l0.level.stack, pending, visitor);
    // A generator/module shell stays deliberately unpublished (off
    // `lists.objects`, not in the address registry) through parameter init
    // (`createGeneratorObject` -> `runGeneratorParameterInit` ->
    // `finishGeneratorShell`). Its shape_ref is not initialized yet, so the
    // ordinary Object walk would read undefined memory (0xaa autopsy,
    // 2026-08-24). The Registry construction pin protects the shell's block
    // cell and traces its initialized generator payload during that window. Trace
    // this ordinary slot only after publication; Object has no intrusive link
    // in terminal layout M, so the prefix's accounting bit is the authority.
    if (machine.l0.generator_state) |generator_state| {
        if (generator_state.gcHeaderConst().metaConst().alloc_info.heap_accounted) {
            try visitor.optionalObject(&machine.l0.generator_state);
        }
    }

    var entry = machine.top;
    while (entry) |current| {
        try traceFrame(rt, &current.frame, visitor);
        try traceStack(&current.stack, pending, visitor);
        try traceEntryExtras(current, visitor);
        entry = current.prev;
    }
}

fn traceFrame(rt: *core.JSRuntime, frame: *frame_mod.Frame, visitor: *RootVisitor) RootTraceError!void {
    try visitor.value(&frame.this_value);
    try visitor.value(&frame.current_function);
    // A fixture top-level Bytecode is stack-resident, not a gc object:
    // reporting it as an FB-tagged value would shade native stack memory
    // (mark-bit write into a Zig local) and then trace garbage. The address
    // registry is the published-gc-object oracle — the stack struct's
    // `header` bytes are uninitialized garbage, so no header-field predicate
    // is reliable here. Registry membership covers every published FB
    // (`addInitializedWithSizeNoFail` registers unconditionally in the
    // configs that compile this module).
    if (rt.gc.address_registry.containsHeader(&frame.function.header)) {
        var function_bytecode = core.JSValue.functionBytecode(@constCast(&frame.function.header));
        try visitor.value(&function_bytecode);
    }
    try visitor.values(frame.args);
    try visitor.values(frame.locals);
    if (frame.cold) |cold| {
        if (frame.ownership.new_target != .aliases_function) {
            try visitor.value(&cold.new_target);
        }
        try visitor.values(cold.original_args);
    }
    for (frame.var_refs) |cell| {
        var cell_value = cell.valueRef();
        try visitor.value(&cell_value);
    }
    for (frame.open_var_refs) |maybe_cell| {
        const cell = maybe_cell orelse continue;
        var cell_value = cell.valueRef();
        try visitor.value(&cell_value);
    }
}

fn traceStack(
    stack: *stack_mod.Stack,
    pending: *const stack_mod.PendingCallRegion,
    visitor: *RootVisitor,
) RootTraceError!void {
    try visitor.values(stack.liveValues());
    // The in-flight call's operands, which sit above `top_ptr` between the
    // region retreat and the frame push. `windowFor` is the lifetime test the
    // eager `setTopPtr` clear used to perform (this Stack still owns the
    // window and its top is still parked at the window's start), applied here
    // so the interpreter's return leg pays nothing for it. See
    // `stack.PendingCallRegion`.
    const window = pending.windowFor(stack);
    if (window.len != 0) try visitor.values(window);
}

fn traceEntryExtras(entry: *Entry, visitor: *RootVisitor) RootTraceError!void {
    if (entry.teardown.has_native_caller or entry.teardown.constructor_completion) {
        try visitor.value(&entry.native_caller);
    }
    // TGC S3 §2.2 root G: a `.proxy_get` continuation parks the trap's
    // property key as a bare owned atom id in `continuation_payload`, which
    // outlives the whole nested trap call. Other actions tag the same word as
    // a for-of depth or zero, so the action is the discriminator.
    if ((entry.return_action == .proxy_get or entry.return_action == .proxy_set or entry.return_action == .proxy_has) and entry.continuation_payload != core.atom.null_atom.raw()) {
        try visitor.atomRoot(core.Atom.fromRaw(entry.continuation_payload));
    }
}
