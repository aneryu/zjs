//! VM frame storage, call-binding layout, and explicit value/cell ownership.
//!
//! A frame may borrow caller storage or own a slab/heap allocation; teardown
//! frees only the storage its recorded dispositions say it owns (values are
//! traced, not reference-counted). Open VarRefs retain their frame backing
//! until closure or generator transfer completes. The layout follows QuickJS
//! frame allocation and VarRef closing in quickjs.c.

const std = @import("std");
const builtin = @import("builtin");

const bytecode = @import("../bytecode.zig");
const core = @import("../core/root.zig");
const runtime = @import("../runtime.zig");
const JSRuntime = runtime.JSRuntime;
const JSValue = @import("../core/value.zig").JSValue;

pub const FrameSlab = struct {
    storage: []JSValue = &.{},
    args: []JSValue = &.{},
    original_args: []JSValue = &.{},
    locals: []JSValue = &.{},
    stack: []JSValue = &.{},
    /// Slot-typed var-ref window (`JSVarRef **`, 8-byte pointer slots) carved
    /// from the JSValue slab tail alongside `open_var_refs` — same
    /// bytesAsSlice reinterpretation, half the pre-typed 16B/slot footprint
    /// (VARREFS-SLOT-TYPING-BLUEPRINT phase D, qjs alloca partition
    /// quickjs.c).
    var_refs: []*core.VarRef = &.{},
    open_var_refs: []?*core.VarRef = &.{},

    /// Partition caller-owned backing into the same typed windows as
    /// `allocHeap`. The caller retains the allocation itself; Frame teardown
    /// releases only the values/cells stored in the windows. `storage.len`
    /// must equal `layout.totalSlots()`.
    pub fn partition(storage: []JSValue, layout: SlabLayout) FrameSlab {
        const var_ref_bytes = @sizeOf(*core.VarRef) * layout.var_refs;
        const open_bytes = @sizeOf(?*core.VarRef) * layout.open_var_refs;
        const ptr_value_slots = std.math.divCeil(usize, var_ref_bytes + open_bytes, @sizeOf(JSValue)) catch unreachable;
        std.debug.assert(storage.len == layout.valueSlots() + ptr_value_slots);

        var cursor: usize = 0;
        const args = storage[cursor .. cursor + layout.args];
        cursor += layout.args;
        const original_args = storage[cursor .. cursor + layout.original_args];
        cursor += layout.original_args;
        const locals = storage[cursor .. cursor + layout.locals];
        cursor += layout.locals;
        const stack = storage[cursor .. cursor + layout.stack];
        cursor += layout.stack;

        const ptr_region = std.mem.sliceAsBytes(storage[cursor .. cursor + ptr_value_slots]);
        const var_refs: []*core.VarRef = if (layout.var_refs == 0)
            &.{}
        else
            std.mem.bytesAsSlice(*core.VarRef, ptr_region[0..var_ref_bytes]);
        // The open window starts at var_ref_bytes (a multiple of 8) inside the
        // 16-aligned region; the runtime offset erases the comptime alignment,
        // so re-assert the pointer alignment explicitly.
        const open_var_refs: []?*core.VarRef = if (layout.open_var_refs == 0)
            &.{}
        else
            @alignCast(std.mem.bytesAsSlice(?*core.VarRef, ptr_region[var_ref_bytes..][0..open_bytes]));
        if (open_var_refs.len != 0) @memset(open_var_refs, null);

        return .{
            .storage = storage,
            .args = args,
            .original_args = original_args,
            .locals = locals,
            .stack = stack,
            .var_refs = var_refs,
            .open_var_refs = open_var_refs,
        };
    }

    /// Non-empty windows as optional slices. Empty windows stay null so the
    /// frame allocator does not treat them as caller-provided storage.
    pub fn windows(self: FrameSlab) FrameStorageWindows {
        return .{
            .args = if (self.args.len != 0) self.args else null,
            .original_args = if (self.original_args.len != 0) self.original_args else null,
            .locals = if (self.locals.len != 0) self.locals else null,
            .var_refs = if (self.var_refs.len != 0) self.var_refs else null,
            .open_var_refs = if (self.open_var_refs.len != 0) self.open_var_refs else null,
        };
    }

    /// Carve one slab from the VM stack arena; null when the layout overflows
    /// or the arena is exhausted (the caller then falls back to `allocHeap`).
    pub fn carve(rt: *JSRuntime, arena: *runtime.VmStackArena, layout: SlabLayout) ?FrameSlab {
        const total = layout.totalSlots() catch return null;
        const slab_values = arena.carve(rt, total) orelse return null;
        return partition(slab_values, layout);
    }

    pub fn allocHeap(account: std.mem.Allocator, layout: SlabLayout) !FrameSlab {
        const total_value_slots = try layout.totalSlots();
        if (total_value_slots == 0) return .{};
        const storage = try account.alloc(JSValue, total_value_slots);
        return partition(storage, layout);
    }
};

/// Window sizes of one frame slab, in the order `FrameSlab.partition` lays
/// them out: the four JSValue windows first, then the two pointer windows
/// packed into JSValue slots at the tail (qjs alloca partition
/// quickjs.c).
pub const SlabLayout = struct {
    args: usize = 0,
    original_args: usize = 0,
    locals: usize = 0,
    stack: usize = 0,
    var_refs: usize = 0,
    open_var_refs: usize = 0,

    fn valueSlots(self: SlabLayout) usize {
        return self.args + self.original_args + self.locals + self.stack;
    }

    /// Standard entry layout: argument padding, the original-args snapshot,
    /// locals, and var-ref windows. The operand stack is added by the caller
    /// when the arena slab carries it.
    pub fn forEntry(function: *const bytecode.FunctionBytecode, argc: usize, var_refs: []const *core.VarRef) SlabLayout {
        return .{
            .args = frameArgCount(function, argc),
            .original_args = originalArgCount(argc, argumentsNeedsOriginalSnapshot(function)),
            .locals = function.var_count,
            .var_refs = frameVarRefStorageCount(function, var_refs),
            .open_var_refs = frameOpenVarRefStorageCount(function),
        };
    }

    /// Total JSValue slots the slab needs, with every step overflow-checked.
    pub fn totalSlots(self: SlabLayout) error{Overflow}!usize {
        const count_1 = try std.math.add(usize, self.args, self.original_args);
        const count_2 = try std.math.add(usize, count_1, self.locals);
        const value_count = try std.math.add(usize, count_2, self.stack);
        const var_ref_bytes = try std.math.mul(usize, @sizeOf(*core.VarRef), self.var_refs);
        const open_bytes = try std.math.mul(usize, @sizeOf(?*core.VarRef), self.open_var_refs);
        const ptr_bytes = try std.math.add(usize, var_ref_bytes, open_bytes);
        // Unsigned divCeil can only fail on a zero divisor; @sizeOf(JSValue) is not.
        const ptr_value_slots = std.math.divCeil(usize, ptr_bytes, @sizeOf(JSValue)) catch unreachable;
        return try std.math.add(usize, value_count, ptr_value_slots);
    }
};

pub const CallBindingInputs = struct {
    initial_this_value: JSValue,
    current_function_value: JSValue,
    new_target_value: JSValue,
};

/// Whether a frame owns storage that must be reclaimed or borrows storage
/// rooted elsewhere.
pub const Ownership = enum(u1) {
    borrowed,
    owned,
};

/// How a frame reaches its `new.target`. qjs never stores one: it is a
/// JS_CallInternal parameter that only `OP_special_object NEW_TARGET` reads,
/// and JSStackFrame has no field for it.
/// Direct construction therefore needs no per-frame storage at all — the
/// operand IS `current_function` — which `aliases_function` records without
/// allocating the cold box. Only a differing target (constructor spread,
/// `super()` forwarding a caller's new.target) needs the box.
pub const NewTargetBinding = enum(u2) {
    /// No binding, or a cold-box value this frame does not release.
    borrowed = 0,
    /// A cold-box value this frame releases at teardown.
    owned = 1,
    /// `new.target` is `current_function`; there is no cold-box value.
    aliases_function = 2,
};

pub const OwnershipDisposition = packed struct(u8) {
    var_refs: Ownership = .owned,
    storage: Ownership = .borrowed,
    new_target: NewTargetBinding = .borrowed,
    _reserved: u4 = 0,
};

comptime {
    std.debug.assert(@sizeOf(OwnershipDisposition) == 1);
}

/// `original_args` (a pre-mutation snapshot of the call arguments) is only
/// observable through the unmapped arguments object. A mapped arguments
/// object reads live `frame.args`, and a function that never materializes
/// `arguments` has no reader at all: an implicit derived constructor forwards
/// `frame.args`, which nothing has written by then. The finalizer publishes
/// the exact condition (`ExecutionFlags.snapshots_original_args`).
pub fn argumentsNeedsOriginalSnapshot(function: *const bytecode.FunctionBytecode) bool {
    return function.executionFlags().snapshots_original_args;
}

pub fn frameArgCount(function: *const bytecode.FunctionBytecode, argc: usize) usize {
    return @max(argc, @as(usize, @intCast(function.arg_count)));
}

pub fn originalArgCount(argc: usize, need_original_snapshot: bool) usize {
    return if (argc != 0 and need_original_snapshot) argc else 0;
}

pub fn frameVarRefStorageCount(function: *const bytecode.FunctionBytecode, inherited_var_refs: []const *core.VarRef) usize {
    if (inherited_var_refs.len != 0) return inherited_var_refs.len;
    return function.closureVar().len;
}

pub fn frameOpenVarRefStorageCount(function: *const bytecode.FunctionBytecode) usize {
    return function.openVarRefCount();
}

pub const FrameStorageWindows = struct {
    args: ?[]JSValue = null,
    original_args: ?[]JSValue = null,
    locals: ?[]JSValue = null,
    var_refs: ?[]*core.VarRef = null,
    open_var_refs: ?[]?*core.VarRef = null,
};

pub const Frame = struct {
    function: *const bytecode.FunctionBytecode,
    pc: usize = 0,
    this_value: JSValue = JSValue.undefinedValue(),
    current_function: JSValue = JSValue.undefinedValue(),
    /// u32 halves sharing the old `usize` slot: argc is u16-bounded everywhere
    /// upstream, and the freed half persists this frame's committed
    /// bytecode-stack charge (`bytecodeFrameAllocaSize` at construction) so
    /// the pop paths release the budget with one load instead of re-deriving
    /// it from the function header on every return. Every pop asserts the
    /// stored figure against the recompute in Debug (lockstep guard).
    actual_arg_count: u32 = 0,
    planned_stack_bytes: u32 = 0,
    locals: []JSValue = &.{},
    args: []JSValue = &.{},
    /// Slot-typed var-ref array — qjs `JSVarRef **var_refs` (JS_CallInternal
    /// prologue `var_refs = p->u.func.var_refs`, quickjs.c). Every
    /// element is a live cell by construction (js_closure2 fills every slot
    /// with a real JSVarRef*, quickjs.c); the pre-typed per-read
    /// "is this slot a cell" discrimination is gone with the type
    /// (VARREFS-SLOT-TYPING-BLUEPRINT phase D).
    var_refs: []*core.VarRef = &.{},
    open_var_refs: []?*core.VarRef = &.{},
    storage_values: []JSValue = &.{},
    /// Records ownership for resources whose teardown is still real: a
    /// borrowed var-ref slice aliases the callee captures, while borrowed
    /// storage is an arena window.
    ownership: OwnershipDisposition = .{},
    /// Lazily-allocated side-struct holding the cold per-frame state a plain
    /// inline call (fib, ordinary closures) never touches: `new.target` and the
    /// original-args snapshot. `null` on the common path, so `Frame.init`
    /// writes one null pointer and keeps this state off the hot frame.
    cold: ?*FrameCold = null,

    pub const FrameCold = struct {
        new_target: JSValue = JSValue.undefinedValue(),
        original_args: []JSValue = &.{},
    };

    /// Allocate `cold` on first use. The new struct is fully defaulted.
    pub fn ensureCold(self: *Frame, account: std.mem.Allocator) !*FrameCold {
        if (self.cold) |c| return c;
        const c = try account.create(FrameCold);
        c.* = .{};
        self.cold = c;
        return c;
    }

    /// Reset cold ownership metadata and free the box.
    pub fn freeCold(self: *Frame, account: std.mem.Allocator) void {
        const c = self.cold orelse return;
        self.ownership.new_target = .borrowed;
        account.destroy(c);
        self.cold = null;
    }

    /// `ensureCold` drawing a retired box from the runtime's spare slot first.
    fn ensureColdFromRuntime(self: *Frame, rt: *JSRuntime) !*FrameCold {
        if (self.cold) |c| return c;
        const c: *FrameCold = if (rt.execution.spare_frame_cold) |spare| blk: {
            rt.execution.spare_frame_cold = null;
            break :blk @ptrCast(@alignCast(spare.ptr));
        } else try rt.nativeAllocator().create(FrameCold);
        c.* = .{};
        self.cold = c;
        return c;
    }

    /// `freeCold` that parks the box in the runtime's spare slot when it came
    /// from that runtime's native account and the slot is free.
    fn releaseCold(self: *Frame, account: std.mem.Allocator, rt: anytype) void {
        if (comptime @TypeOf(rt) == *JSRuntime) {
            const c = self.cold orelse return;
            const native = rt.nativeAllocator();
            if (rt.execution.spare_frame_cold == null and account.ptr == native.ptr and account.vtable == native.vtable) {
                self.ownership.new_target = .borrowed;
                self.cold = null;
                c.* = .{};
                rt.execution.spare_frame_cold = .{ .ptr = c, .retire = retireSpareCold };
                return;
            }
        }
        self.freeCold(account);
    }

    fn retireSpareCold(rt: *JSRuntime, ptr: *anyopaque) void {
        const c: *FrameCold = @ptrCast(@alignCast(ptr));
        rt.nativeAllocator().destroy(c);
    }

    /// Reset storage-coupled cold state while retaining the box.
    pub fn releaseColdStorage(self: *Frame) void {
        const c = self.cold orelse return;
        c.original_args = &.{};
    }

    // ---- Cold-field read accessors (return the default when `cold == null`) ----
    /// BORROWED, exactly like `current_function`: every reader either tests it
    /// or hands it to a callee that dups what it keeps (qjs's
    /// `OP_special_object NEW_TARGET` dups at the push, quickjs.c).
    pub inline fn newTargetValue(self: *const Frame) JSValue {
        if (self.ownership.new_target == .aliases_function) return self.current_function;
        return if (self.cold) |c| c.new_target else JSValue.undefinedValue();
    }

    /// Install the parser-owned new-target operand transferred by constructor
    /// spread over the alias the constructor push established. `new F(...)`
    /// spread duplicates the callable into both operand slots, so the common
    /// case still resolves to the alias and drops the redundant reference
    /// instead of allocating a cold box for a value the frame already has.
    pub fn takeConstructorNewTarget(self: *Frame, rt: *JSRuntime, value: JSValue) !void {
        std.debug.assert(self.ownership.new_target == .aliases_function);
        if (value.same(self.current_function)) return;
        const c = try self.ensureColdFromRuntime(rt);
        c.new_target = value;
        self.ownership.new_target = .owned;
    }

    pub inline fn originalArgs(self: *const Frame) []JSValue {
        return if (self.cold) |c| c.original_args else &.{};
    }

    pub inline fn init(function: *const bytecode.FunctionBytecode) Frame {
        return .{ .function = function };
    }

    /// Build the borrowed call-binding shell used to resume a resident
    /// generator/async frame. The execution record owns `this` and `cur_func`;
    /// unlike a fresh call there is no `new.target` binding to allocate and no
    /// reference-count traffic to perform.
    pub inline fn initResidentExecution(
        function: *const bytecode.FunctionBytecode,
        this_value: JSValue,
        current_function: JSValue,
        actual_arg_count: usize,
    ) Frame {
        return .{
            .function = function,
            .this_value = this_value,
            .current_function = current_function,
            .actual_arg_count = @intCast(actual_arg_count),
        };
    }

    /// A suspension (and the resident completion handoff) moves every storage
    /// window back to GeneratorExecutionState before this temporary Frame
    /// unwinds. The two call bindings are borrowed from that same record, so an
    /// empty shell has no teardown work at all.
    pub inline fn isEmptyResidentExecutionShell(self: *const Frame) bool {
        return self.ownership.storage == .borrowed and
            self.storage_values.len == 0 and
            self.locals.len == 0 and
            self.args.len == 0 and
            self.var_refs.len == 0 and
            self.open_var_refs.len == 0 and
            self.cold == null;
    }

    pub fn initCallBindings(self: *Frame, rt: *JSRuntime, inputs: CallBindingInputs) !void {
        const binding_cold = if (inputs.new_target_value.is(.undefined_value))
            null
        else
            try self.ensureCold(rt.nativeAllocator());
        self.this_value = inputs.initial_this_value;
        self.current_function = inputs.current_function_value;
        if (binding_cold) |c| c.new_target = inputs.new_target_value;
    }

    pub fn initArguments(
        self: *Frame,
        rt: *JSRuntime,
        arena: ?*runtime.VmStackArena,
        args: []const JSValue,
        need_original_snapshot: bool,
        windows: FrameStorageWindows,
    ) !void {
        const account = rt.nativeAllocator();
        self.actual_arg_count = @intCast(args.len);

        const frame_arg_count = frameArgCount(self.function, args.len);
        if (frame_arg_count > 0) {
            const owned_args = try self.allocArgsSlice(rt, arena, frame_arg_count, windows.args);
            if (frame_arg_count > args.len) @memset(owned_args[args.len..], JSValue.undefinedValue());
            for (args, 0..) |arg, idx| owned_args[idx] = arg;
            self.args = owned_args;
        }

        try self.initOriginalArgsSnapshot(account, args, need_original_snapshot, windows.original_args);
    }

    /// Move already-owned argument values (extracted from a torn-down
    /// frame's operand stack before a tail-call frame reuse) into frame
    /// slots without refcount duplication. Entries in `args` transfer to
    /// the frame and are replaced with undefined as they move; the caller
    /// stays responsible for freeing whatever is left in `args`.
    pub fn initArgumentsMoved(
        self: *Frame,
        rt: *JSRuntime,
        arena: ?*runtime.VmStackArena,
        args: []JSValue,
        need_original_snapshot: bool,
        windows: FrameStorageWindows,
    ) !void {
        const account = rt.nativeAllocator();
        self.actual_arg_count = @intCast(args.len);
        const frame_arg_count = frameArgCount(self.function, args.len);
        if (frame_arg_count > 0) {
            const owned_args = try self.allocArgsSlice(rt, arena, frame_arg_count, windows.args);
            @memset(owned_args[args.len..], JSValue.undefinedValue());
            @memcpy(owned_args[0..args.len], args);
            @memset(args, JSValue.undefinedValue());
            self.args = owned_args;
        }
        // The source slice is cleared above. Snapshot the moved slots, and pass
        // the empty source when there is nothing to move so an unset `self.args`
        // is not sliced.
        const snapshot_args: []const JSValue = if (args.len == 0) args else self.args[0..args.len];
        try self.initOriginalArgsSnapshot(account, snapshot_args, need_original_snapshot, windows.original_args);
    }

    /// Transfer already-owned argument slots into the frame without copying the
    /// slot payloads. The source slice must remain allocated until frame
    /// teardown; the frame releases the values but does not free the backing
    /// storage. Used for stack-backed JS->JS calls where no arity padding is
    /// needed, matching QuickJS's `arg_buf = argv` fast path.
    pub fn initArgumentsBorrowedSlots(
        self: *Frame,
        account: std.mem.Allocator,
        args: []JSValue,
        need_original_snapshot: bool,
        windows: FrameStorageWindows,
    ) !void {
        self.actual_arg_count = @intCast(args.len);
        std.debug.assert(args.len >= @as(usize, @intCast(self.function.arg_count)));
        try self.initOriginalArgsSnapshot(account, args, need_original_snapshot, windows.original_args);
        self.args = args;
    }

    fn allocArgsSlice(
        self: *Frame,
        rt: *JSRuntime,
        arena: ?*runtime.VmStackArena,
        frame_arg_count: usize,
        window: ?[]JSValue,
    ) ![]JSValue {
        const account = rt.nativeAllocator();
        if (window) |values| {
            std.debug.assert(values.len == frame_arg_count);
            return values;
        }
        if (arena) |stack_arena| {
            if (stack_arena.carve(rt, frame_arg_count)) |arg_window| return arg_window;
        }
        return try self.allocOwnedStorage(account, frame_arg_count);
    }

    fn initOriginalArgsSnapshot(
        self: *Frame,
        account: std.mem.Allocator,
        args: []const JSValue,
        need_original_snapshot: bool,
        window: ?[]JSValue,
    ) !void {
        if (args.len == 0 or !need_original_snapshot) return;
        // Publish the destructor owner before copying any references into the
        // snapshot window. If allocating the cold box fails, every source and
        // pre-carved destination slot must remain untouched.
        const cold = try self.ensureCold(account);
        const original_args = if (window) |values| blk: {
            std.debug.assert(values.len == args.len);
            break :blk values;
        } else blk: {
            break :blk try self.allocOwnedStorage(account, args.len);
        };
        for (args, 0..) |arg, idx| original_args[idx] = arg;
        cold.original_args = original_args;
    }

    pub fn installOwnedStorage(self: *Frame, storage: []JSValue) void {
        std.debug.assert(self.ownership.storage == .borrowed);
        self.storage_values = storage;
        self.ownership.storage = if (storage.len != 0) .owned else .borrowed;
    }

    pub fn installResidentStorage(self: *Frame, storage: []JSValue) void {
        std.debug.assert(self.ownership.storage == .borrowed);
        self.storage_values = storage;
    }

    pub fn allocOwnedStorage(self: *Frame, account: std.mem.Allocator, count: usize) ![]JSValue {
        const values = try account.alloc(JSValue, count);
        if (self.ownership.storage == .owned and self.storage_values.len != 0) {
            // Dynamic growth paths that do not receive pre-carved windows are
            // intentionally rare. Keep ownership explicit instead of silently
            // leaking a second backing allocation.
            account.free(values);
            return error.OutOfMemory;
        }
        self.installOwnedStorage(values);
        return values;
    }

    pub fn deinit(self: *Frame, account: std.mem.Allocator, rt: anytype) void {
        self.this_value = JSValue.undefinedValue();
        self.current_function = JSValue.undefinedValue();

        // releaseOwnedStorage frees the storage slices and clears the
        // storage-coupled original_args snapshot. Then free the cold box.
        self.releaseOwnedStorage(account, rt);
        self.releaseCold(account, rt);
    }

    pub inline fn deinitInlineCall(self: *Frame, account: std.mem.Allocator, rt: anytype) void {
        if (self.open_var_refs.len != 0) self.closeOpenVarRefs(rt);
        if (self.cold != null) self.releaseCold(account, rt);
        if (self.ownership.storage == .owned and self.storage_values.len != 0) account.free(self.storage_values);
    }

    pub fn releaseOwnedStorage(self: *Frame, account: std.mem.Allocator, rt: anytype) void {
        self.closeOpenVarRefs(rt);
        const storage_values = self.storage_values;
        const storage_ownership = self.ownership.storage;

        self.locals = &.{};
        self.args = &.{};
        self.var_refs = &.{};
        self.ownership.var_refs = .owned;
        self.open_var_refs = &.{};
        self.storage_values = &.{};
        self.ownership.storage = .borrowed;

        // Clear the snapshot before its storage backing is reclaimed. Keep the
        // cold box and its borrowed new-target binding.
        if (self.cold != null) self.releaseColdStorage();

        if (storage_ownership == .owned and storage_values.len != 0) account.free(storage_values);
    }

    pub fn closeOpenVarRefs(self: *Frame, rt: anytype) void {
        var table = Table{ .cells = self.open_var_refs };
        table.closeAll(rt);
    }

    /// qjs `get_var_ref`: `assert(vd->is_captured)`,
    /// `assert(var_ref_idx < b->var_ref_count)`, then reuse `sf->var_refs[i]`
    /// or `js_malloc` a new open cell. Production qjs (NDEBUG) has no bounds
    /// returns; keep the same contract so fclosure fill is not a three-check
    /// error path per capture.
    pub fn captureLocal(self: *Frame, rt: anytype, local_idx: usize) !*core.VarRef {
        std.debug.assert(local_idx < self.locals.len);
        std.debug.assert(local_idx < self.function.varDefs().len);
        if (builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
            if (core.VarRef.fromValue(self.locals[local_idx]) != null) return error.InvalidBytecode;
        }
        const binding_idx = self.function.localOpenBindingIndex(local_idx).?;
        const index: usize = binding_idx;
        // Mapped-arguments / fixture frames may be shorter than the captured
        // slot's var_ref_idx (exec.zig "missing open-ref storage"). qjs
        // get_var_ref asserts this; zjs must still fail closed as
        // InvalidBytecode so the slot is not cellified.
        if (index >= self.open_var_refs.len) return error.InvalidBytecode;
        if (self.open_var_refs[index]) |cell| {
            if (builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
                if (!cell.is_open or cell.pvalue != &self.locals[local_idx]) return error.InvalidBytecode;
            }
            return cell;
        }
        const vd = self.function.varDefs()[local_idx];
        const cell = try core.VarRef.createOpen(rt, &self.locals[local_idx]);
        cell.is_const = vd.isConst();
        cell.is_lexical = vd.isLexical();
        cell.is_function_name = vd.varKind() == .function_name;
        self.open_var_refs[index] = cell;
        return cell;
    }

    pub fn captureArg(self: *Frame, rt: anytype, arg_idx: usize) !*core.VarRef {
        std.debug.assert(arg_idx < self.args.len);
        if (builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
            if (core.VarRef.fromValue(self.args[arg_idx]) != null) return error.InvalidBytecode;
        }
        const binding_idx = self.function.argOpenBindingIndex(arg_idx).?;
        const index: usize = binding_idx;
        // See captureLocal: arguments-object construction rejects a missing
        // open-ref window instead of asserting (exec.zig mapped-args fixture).
        if (index >= self.open_var_refs.len) return error.InvalidBytecode;
        if (self.open_var_refs[index]) |cell| {
            if (builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
                if (!cell.is_open or cell.pvalue != &self.args[arg_idx]) return error.InvalidBytecode;
            }
            return cell;
        }
        const cell = try core.VarRef.createOpen(rt, &self.args[arg_idx]);
        self.open_var_refs[index] = cell;
        return cell;
    }

    pub fn closeLocalBinding(self: *Frame, rt: anytype, local_idx: usize) !void {
        if (local_idx >= self.locals.len or local_idx >= self.function.varDefs().len) return error.InvalidBytecode;
        const binding_idx = self.function.localOpenBindingIndex(local_idx) orelse return;
        var table = Table{ .cells = self.open_var_refs };
        try table.close(rt, binding_idx);
    }

    /// Close parameter-environment aliases at the generator body boundary
    /// while retaining aliases into the resident argument backing.
    pub fn closeParameterEnvironmentVarRefs(self: *Frame, rt: anytype) !void {
        var table = Table{ .cells = self.open_var_refs };
        for (self.function.varDefs()) |vd| {
            if (!vd.isCaptured()) continue;
            try table.close(rt, vd.var_ref_idx);
        }
    }

    pub fn installOpenVarRefSlots(self: *Frame, slots: []?*core.VarRef) !void {
        if (slots.len != self.function.openVarRefCount()) return error.InvalidBytecode;
        self.open_var_refs = slots;
        @memset(self.open_var_refs, null);
    }

    pub fn ensureOpenVarRefSlots(
        self: *Frame,
        rt: *JSRuntime,
        arena: ?*runtime.VmStackArena,
    ) !void {
        const account = rt.nativeAllocator();
        const count = self.function.openVarRefCount();
        if (self.open_var_refs.len != 0) {
            if (self.open_var_refs.len != count) return error.InvalidBytecode;
            return;
        }
        if (count == 0) return;
        const slots = blk: {
            if (arena) |stack_arena| {
                if (stack_arena.carveTyped(rt, ?*core.VarRef, count)) |window| break :blk window;
            }
            const bytes = try std.math.mul(usize, @sizeOf(?*core.VarRef), count);
            const value_slots = try std.math.divCeil(usize, bytes, @sizeOf(JSValue));
            const values = try self.allocOwnedStorage(account, value_slots);
            break :blk std.mem.bytesAsSlice(?*core.VarRef, std.mem.sliceAsBytes(values)[0..bytes]);
        };
        @memset(slots, null);
        self.open_var_refs = slots;
    }

    /// Test-only: production frames are pre-sized by the FunctionBytecode, so
    /// nothing on the exec path grows a locals window. Kept (with
    /// `growLocalsCapacity`) as the fixture entry point that the frame-storage
    /// unit tests use to build and mutate synthetic frames.
    pub fn setLocal(self: *Frame, account: std.mem.Allocator, index: usize, value: JSValue) !void {
        try growLocalsCapacity(account, self, index);
        self.locals[index] = value;
    }
};

test "Frame setLocal preserves inline locals while growing" {
    var rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const name = try rt.internAtom("frame-inline-local-growth-test");
    const function = try bytecode.FunctionBytecode.createFixture(rt, .{ .name = name });
    defer function.destroyUnpublishedFixture(rt);

    var exec_frame = Frame.init(function);
    defer exec_frame.deinit(rt.nativeAllocator(), rt);

    try exec_frame.setLocal(rt.nativeAllocator(), 0, JSValue.int32(11));
    try exec_frame.setLocal(rt.nativeAllocator(), 1, JSValue.int32(22));

    try std.testing.expectEqual(@as(?i32, 11), exec_frame.locals[0].as(.int));
    try std.testing.expectEqual(@as(?i32, 22), exec_frame.locals[1].as(.int));
    try std.testing.expectEqual(Ownership.owned, exec_frame.ownership.storage);
}

// Frame capacity helpers (moved from the dissolved exec/vm_utils.zig).

pub fn ensureVarRefsCapacity(ctx: *core.JSContext, frame: *Frame, idx: usize) !void {
    if (idx < frame.var_refs.len) return;
    const next_len = try std.math.add(usize, idx, 1);
    const old_storage = frame.storage_values;
    const old_storage_ownership = frame.ownership.storage;
    // A heap FrameSlab is one allocation shared by locals/args/stack and the
    // typed pointer tails. Replacing only var_refs cannot free that slab while
    // the other live windows still point into it. Normal compiled bytecode is
    // sized exactly, so reject this malformed/synthetic growth case instead of
    // manufacturing dangling frame slices.
    if (old_storage_ownership == .owned and old_storage.len != 0 and !ownedStorageContainsOnlyVarRefs(frame)) {
        return error.InvalidBytecode;
    }
    // The typed window keeps the "var_refs lives inside a []JSValue storage
    // allocation" invariant (like the slab carve), so the uniform
    // storage_values free path still owns the memory: allocate value slots
    // covering next_len pointer slots and window them.
    const ptr_bytes = try std.math.mul(usize, @sizeOf(*core.VarRef), next_len);
    const value_slots = try std.math.divCeil(usize, ptr_bytes, @sizeOf(core.JSValue));
    const next_storage = try ctx.runtime.nativeAllocator().alloc(core.JSValue, value_slots);
    errdefer ctx.runtime.nativeAllocator().free(next_storage);
    const next: []*core.VarRef = std.mem.bytesAsSlice(*core.VarRef, std.mem.sliceAsBytes(next_storage)[0..ptr_bytes]);
    // Backfill slots are fresh closed cells holding undefined, never raw
    // slots: the slot contract is "every slot is a live JSVarRef*" (qjs
    // js_closure2 fills every slot with a real cell, quickjs.c).
    // Legacy/synthetic bytecode may still request a sparse index; normal parser
    // output sizes var_refs once during frame construction like qjs.
    const old_len = frame.var_refs.len;
    for (frame.var_refs, 0..) |cell, i| next[i] = cell;
    // No rollback on a mid-loop failure: the cells created so far are already
    // registered with the tracing GC and become plain unreachable garbage (the
    // frame keeps its old `var_refs` until the whole growth succeeds). Freeing
    // them by hand here would double-free them at the next sweep. Same
    // discipline as `vm_opcodes.initFrameVarRefs`'s creation loop.
    // Cells already created live only in `next`, native memory until it is
    // installed; creating the next one may collect where cell allocation is a
    // GC point. Root the filled prefix.
    var filled_cells: []*core.VarRef = next[0..old_len];
    const cell_slices = [_]core.runtime.ValueRootSlice{.{ .cells = &filled_cells }};
    var cell_roots = core.runtime.ValueRootFrame{ .slices = &cell_slices };
    cell_roots.activate(ctx.runtime);
    defer cell_roots.deactivate(ctx.runtime);
    for (old_len..next_len) |filled| {
        next[filled] = try core.VarRef.createClosed(ctx.runtime, core.JSValue.undefinedValue());
        filled_cells = next[0 .. filled + 1];
    }
    frame.var_refs = next;
    frame.ownership.var_refs = .owned;
    frame.storage_values = next_storage;
    frame.ownership.storage = .owned;
    if (old_storage.len != 0 and old_storage_ownership == .owned) ctx.runtime.nativeAllocator().free(old_storage);
}

/// Test-only; see `Frame.setLocal`, its sole caller.
fn growLocalsCapacity(account: std.mem.Allocator, frame: *Frame, idx: usize) !void {
    if (idx < frame.locals.len) return;
    const next_len = try std.math.add(usize, idx, 1);
    const old_storage = frame.storage_values;
    const old_storage_ownership = frame.ownership.storage;
    if (old_storage_ownership == .owned and old_storage.len != 0 and !ownedStorageContainsOnlyLocals(frame)) {
        return error.InvalidBytecode;
    }

    // Published local addresses are stable for the lifetime of an open cell.
    // Production frames are pre-sized; synthetic builders may grow only before
    // the first capture. Check before allocating so malformed bytecode cannot
    // turn this invariant failure into an allocation-dependent error.
    var open_table = Table{ .cells = frame.open_var_refs };
    if (open_table.hasOpen()) return error.InvalidBytecode;

    const old_locals = frame.locals;
    const next = try account.alloc(JSValue, next_len);
    if (old_locals.len != 0) @memcpy(next[0..old_locals.len], old_locals);
    @memset(next[old_locals.len..], JSValue.undefinedValue());

    frame.locals = next;
    frame.storage_values = next;
    frame.ownership.storage = .owned;
    if (old_storage.len != 0 and old_storage_ownership == .owned) account.free(old_storage);
}

fn ownedStorageContainsOnlyLocals(frame: *const Frame) bool {
    const storage = frame.storage_values;
    if (storage.len == 0 or frame.locals.len == 0) return false;
    if (@intFromPtr(storage.ptr) != @intFromPtr(frame.locals.ptr)) return false;
    if (storage.len != frame.locals.len) return false;
    return !sliceOverlapsStorage(JSValue, frame.args, storage) and
        !sliceOverlapsStorage(JSValue, frame.originalArgs(), storage) and
        !sliceOverlapsStorage(*core.VarRef, frame.var_refs, storage) and
        !sliceOverlapsStorage(?*core.VarRef, frame.open_var_refs, storage);
}

fn ownedStorageContainsOnlyVarRefs(frame: *const Frame) bool {
    const storage = frame.storage_values;
    if (storage.len == 0 or frame.var_refs.len == 0) return false;
    if (@intFromPtr(storage.ptr) != @intFromPtr(frame.var_refs.ptr)) return false;
    const ptr_bytes = std.math.mul(usize, @sizeOf(*core.VarRef), frame.var_refs.len) catch return false;
    const value_slots = std.math.divCeil(usize, ptr_bytes, @sizeOf(JSValue)) catch return false;
    if (storage.len != value_slots) return false;
    return !sliceOverlapsStorage(JSValue, frame.locals, storage) and
        !sliceOverlapsStorage(JSValue, frame.args, storage) and
        !sliceOverlapsStorage(JSValue, frame.originalArgs(), storage) and
        !sliceOverlapsStorage(?*core.VarRef, frame.open_var_refs, storage);
}

fn sliceOverlapsStorage(comptime T: type, values: []const T, storage: []const JSValue) bool {
    if (values.len == 0 or storage.len == 0) return false;
    const value_bytes = std.math.mul(usize, @sizeOf(T), values.len) catch return true;
    const storage_bytes = std.math.mul(usize, @sizeOf(JSValue), storage.len) catch return true;
    const value_start = @intFromPtr(values.ptr);
    const storage_start = @intFromPtr(storage.ptr);
    const value_end = std.math.add(usize, value_start, value_bytes) catch return true;
    const storage_end = std.math.add(usize, storage_start, storage_bytes) catch return true;
    return value_start < storage_end and storage_start < value_end;
}

// ----- Open-binding identity table -----
// Cold binding-identity table for frame locals and arguments.
//
// The table names the unique live open cell of each captured binding. Closing
// detaches the cell from frame storage without changing its identity.
//
// The acquire half (qjs get_var_ref, qjs:16997-17044) is NOT here: it is
// inlined once each into `Frame.captureLocal` and `Frame.captureArg`
// (above) so the nested js_closure2 loop keeps a single helper
// boundary. Keep those two bodies in step with each other.
pub const Table = struct {
    cells: []?*core.VarRef = &.{},

    pub fn close(self: *Table, rt: anytype, binding_index: u16) !void {
        const index: usize = binding_index;
        if (index >= self.cells.len) return error.InvalidBytecode;
        const cell = self.cells[index] orelse return;
        self.cells[index] = null;
        cell.close(rt);
    }

    pub fn closeAll(self: *Table, rt: anytype) void {
        for (self.cells) |*entry| {
            const cell = entry.* orelse continue;
            entry.* = null;
            cell.close(rt);
        }
    }

    pub fn hasOpen(self: *const Table) bool {
        for (self.cells) |cell| if (cell != null) return true;
        return false;
    }
};
