//! Realm context state: globals, modules, exceptions, backtraces, and hooks.
//!
//! A `RealmContext` is a GC node owned by one Runtime. Its global object, module
//! registry, lexical state, pending exception, and class prototypes form one
//! realm and must be read together; `RealmRef` is the retained cross-job/
//! callback handle, while raw RealmContext pointers are borrowed. QuickJS source
//! map: `JSContext` realm fields. Core owns this type;
//! exec/runtime/binding may consume it. Fixed global construction is delegated
//! through engine_services; Realm ownership and bootstrap rollback stay here.

const engine_services = @import("../engine_services.zig");
const std = @import("std");

const atom = @import("atom.zig");
const errors = @import("errors.zig");
const execution = @import("execution.zig");
const class = @import("class.zig");
const context_registry = @import("context_registry.zig");
const module = @import("module.zig");
const object_mod = @import("object.zig");
const Object = object_mod.Object;
const Descriptor = @import("descriptor.zig").Descriptor;
const gc = @import("gc.zig");
const runtime_mod = @import("../runtime.zig");
const property = @import("property.zig");
const shape = @import("shape.zig");
const string = @import("string.zig");
const JSRuntime = runtime_mod.JSRuntime;
const JSValue = @import("value.zig").JSValue;
const objectFromValue = @import("value_semantics.zig").objectFromValue;

pub const RealmValueSlot = enum(u8) {
    throw_type_error_intrinsic,
    object_prototype,
    array_prototype,
    array_prototype_values,
    string_prototype,
    number_prototype,
    boolean_prototype,
    bigint_prototype,
    symbol_prototype,
    async_function_constructor,
    async_function_prototype,
    generator_prototype,
    async_iterator_prototype,
    async_generator_prototype,
    generator_function_constructor,
    generator_function_prototype,
    async_generator_function_constructor,
    async_generator_function_prototype,
    iterator_helper_prototype,
    wrap_for_valid_iterator_prototype,
    /// %Iterator%, for `Iterator.prototype.constructor` (§27.1.4.1).
    iterator_constructor,
    regexp_constructor,
    promise_constructor,
    array_buffer_constructor,
    shared_array_buffer_constructor,
    callsite_prototype,
    /// %GeneratorPrototype%.next: lets the for-of generator step recognize
    /// the intrinsic `next` by value instead of reading the function object.
    generator_prototype_next,
    /// %ArrayIteratorPrototype%.next: what a virtual for-of array record
    /// (`iterator_ops.pristineArrayForOfStart`) captured as its `next`, and
    /// what the record gets back when it is materialized.
    array_iterator_prototype_next,
    count,
};

pub const BacktraceFrame = struct {
    function_name: atom.Atom,
    filename: atom.Atom,
    line_num: i32,
    col_num: i32,
    pc: usize = 0,
    location_data: ?*const anyopaque = null,
    location_resolver: ?BacktraceLocationResolver = null,
    /// Owned function value used to resolve the display name lazily when a
    /// backtrace is materialized. Undefined when `function_name` is already
    /// authoritative. Resolution caches into `function_name` and clears this.
    function_value: JSValue = JSValue.undefinedValue(),
    is_native: bool = false,

    pub fn location(self: BacktraceFrame) BacktraceLocation {
        if (self.location_resolver) |resolver| return resolver(self.location_data, self.pc);
        return .{ .line_num = self.line_num, .col_num = self.col_num };
    }
};

pub const ActiveBacktraceFrame = struct {
    previous: ?*ActiveBacktraceFrame = null,
    data: ?*const anyopaque,
    resolver: ActiveBacktraceResolver,
};

pub const ActiveBacktraceSnapshot = struct {
    function_name: atom.Atom,
    filename: atom.Atom,
    line_num: i32,
    col_num: i32,
    pc: usize = 0,
    location_data: ?*const anyopaque = null,
    location_resolver: ?BacktraceLocationResolver = null,
    function_value: JSValue = JSValue.undefinedValue(),
    backtrace_barrier: bool = false,
    is_native: bool = false,
};

/// Resolves the active frame at `index` within this node's frame group
/// (index 0 = innermost; null past the last frame). One node now represents a
/// whole VM invocation — its inline Machine Entry chain (innermost first) then
/// the L0 frame — so the backtrace walk indexes the live Entry chain directly
/// instead of a per-call parallel node, faithful to qjs's single prev_frame
/// walk.
pub const ActiveBacktraceResolver = *const fn (?*const anyopaque, usize) ?ActiveBacktraceSnapshot;

pub const BacktraceLocation = struct {
    line_num: i32,
    col_num: i32,
};

pub const BacktraceLocationResolver = *const fn (?*const anyopaque, usize) BacktraceLocation;

/// Errors the installed dynamic-import callback may return after its host I/O
/// has been converted at the producer seam. Host-hook adapters preserve the
/// two access-denial classes and collapse every other unknown host error to
/// `Unexpected`; engine failures retain their ordinary runtime identity.
pub const DynamicImportError = errors.RuntimeError || error{
    AccessDenied,
    PermissionDenied,
    Unexpected,
};

pub const DynamicImportCallback = *const fn (
    userdata: ?*anyopaque,
    ctx: *RealmContext,
    output: ?*std.Io.Writer,
    global: *Object,
    referrer_path: []const u8,
    specifier: []const u8,
) DynamicImportError!JSValue;

/// QuickJS initializes each JSContext's Math.random state from wall-clock
/// microseconds. Keep the default at Realm construction; callers may provide
/// a non-zero state explicitly for deterministic runs.
fn realmMathRandomSeed(configured_seed: ?u64) u64 {
    const seed = configured_seed orelse blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        const micros = std.Io.Clock.Timestamp.now(io, .real).raw.toMicroseconds();
        break :blk @as(u64, @bitCast(micros));
    };
    return if (seed == 0) 1 else seed;
}

pub const ContextOptions = struct {
    stack_size: ?usize = null,
    track_unhandled_rejections: bool = false,
    /// Optional initial state for this Realm's Math.random generator.
    math_random_seed: ?u64 = null,
};

pub const Options = ContextOptions;

/// Durations require Runtime.Options.diagnostic_clock; absent hooks contribute
/// zero. Supplying this sink opts the evaluation into timestamp sampling.
pub const ContextEvalTiming = struct {
    /// Complete parser.compile boundary, retained under the historical name for
    /// callers that already consume it.
    parse_ns: u64 = 0,
    /// Alias of parse_ns with the boundary named for what it actually contains:
    /// parser front-end work, bytecode finalization, and compile glue.
    compile_ns: u64 = 0,
    /// Lexer/parser/front-end work before FunctionBytecode finalization.
    compile_frontend_ns: u64 = 0,
    /// Recursive FunctionBytecode finalization and canonical artifact creation.
    compile_finalize_ns: u64 = 0,
    /// Ordinary script/eval root closure creation plus root-frame publication.
    root_function_publish_ns: u64 = 0,
    /// Ordinary script/eval execution from a compiled artifact through the
    /// first completed top-level run. Includes root_function_publish_ns and
    /// vm_run_ns. Root-function-value release remains in eval's existing
    /// epilogue and is intentionally outside this diagnostic boundary.
    first_execute_ns: u64 = 0,
    vm_run_ns: u64 = 0,
    promise_jobs_ns: u64 = 0,
};

pub const EvalTiming = ContextEvalTiming;

pub const EvalMode = enum {
    script,
    module,
    eval_direct,
    eval_indirect,
};

pub const ContextEvalOptions = struct {
    mode: EvalMode = .script,
    filename: []const u8 = "<eval>",
    output: ?*std.Io.Writer = null,
    parse_strict: bool = false,
    runtime_strict: bool = false,
    return_completion: bool = true,
    discard_script_result: bool = false,
    timing: ?*ContextEvalTiming = null,
};

pub const EvalOptions = ContextEvalOptions;

pub const DataPropertyOptions = struct {
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
};

pub const PropertyAccessOptions = struct {
    output: ?*std.Io.Writer = null,
    realm_global: ?*Object = null,
};

pub const PropertyDescriptor = Descriptor;

pub const FunctionCallOptions = struct {
    this_value: ?JSValue = null,
    output: ?*std.Io.Writer = null,
    realm_global: ?*Object = null,
};

pub const ErrorOptions = struct {
    realm_global: ?*Object = null,
    capture_stack: bool = true,
};

pub const ScriptEvalOptions = struct {
    output: ?*std.Io.Writer = null,
    realm_global: ?*Object = null,
    filename: []const u8 = "<evalScript>",
};

pub const SharedArrayBufferRef = struct {
    store: ?*anyopaque = null,
    max_byte_length: ?usize = null,

    pub fn retain(self: SharedArrayBufferRef) SharedArrayBufferRef {
        const store = self.sharedStore() orelse return .{};
        store.retain();
        return self;
    }

    pub fn release(self: *SharedArrayBufferRef) void {
        const store = self.sharedStore() orelse return;
        self.store = null;
        self.max_byte_length = null;
        store.release();
    }

    pub fn sharedStore(self: SharedArrayBufferRef) ?*object_mod.SharedBufferStore {
        const ptr = self.store orelse return null;
        return @ptrCast(@alignCast(ptr));
    }
};

/// Optional host progress and root tracing. Concrete OS capabilities live in
/// the embedder; the engine only asks it to make one unit of progress.
pub const HostScheduler = struct {
    ptr: *anyopaque,
    traceRoots: *const fn (*anyopaque, *runtime_mod.RootVisitor) runtime_mod.RootTraceError!void,
    poll: *const fn (*anyopaque, *RealmContext, ?*std.Io.Writer, *Object) anyerror!bool,
};

pub const ModuleSourceLoader = @import("module_source.zig").Loader;

const class_prototype_inline_capacity: usize = class.ids.init_count;

/// QuickJS `JSErrorEnum` subset whose intrinsic prototypes live in
/// `RealmContext.native_error_proto[]`. These are realm state, independent of the
/// mutable constructor bindings on the global object. The tags themselves live
/// in `error_names.zig`.
pub const NativeErrorKind = @import("error_names.zig").NativeErrorKind;

const native_error_kind_count: usize = @backingInt(NativeErrorKind.count);

pub const RealmPublicationState = enum {
    constructing,
    live,
    finalizing,
};

/// One tracked unhandled rejection: the rejected promise (undefined when the
/// producer had no promise object at hand) plus its reason. Mirrors the qjs
/// CLI JSRejectedPromiseEntry (quickjs-libc.c:147-151).
pub const UnhandledRejectionEntry = struct {
    promise: JSValue = JSValue.undefinedValue(),
    reason: JSValue = JSValue.undefinedValue(),
};

/// What a realm's auto-init property slots point at.
pub const AutoInitState = struct {
    /// The record of every function's lazy `prototype` slot (id PROTOTYPE):
    /// the same two words for every function of the realm, so one record
    /// serves them all and creating a function allocates none.
    prototype: property.AutoInitSlot,
    /// Records behind method tables, single properties and module exports.
    records: AutoInitRecords = .{},
};

/// Records behind a realm's auto-init property slots (`property.AutoInitSlot`).
///
/// A slot holds a pointer to its record, and the record names the realm, so
/// the records live as long as the realm does and are freed with it. They are
/// handed out from blocks. A static method table shares one record across
/// its predefined keys. Dynamic descriptor lists reserve consecutive records.
/// Nothing here collects -- the bootstrap loops that install the slots have no
/// safepoint.
pub const AutoInitRecords = struct {
    head: ?*Block = null,

    const Block = extern struct {
        next: ?*Block,
        capacity: usize,
        used: usize,

        fn records(self: *Block) [*]property.AutoInitSlot {
            const base: [*]u8 = @ptrCast(self);
            return @ptrCast(@alignCast(base + @sizeOf(Block)));
        }

        fn bytes(self: *Block) []u8 {
            const base: [*]u8 = @ptrCast(self);
            return base[0 .. @sizeOf(Block) + self.capacity * @sizeOf(property.AutoInitSlot)];
        }
    };

    const block_alignment: std.mem.Alignment = .of(Block);
    const single_block_capacity: usize = 61;

    /// `count` uninitialized records with stable addresses.
    pub fn reserve(self: *AutoInitRecords, rt: *JSRuntime, count: usize) ![]property.AutoInitSlot {
        if (count == 0) return &.{};
        if (self.head) |block| {
            if (block.capacity - block.used >= count) {
                const run = block.records()[block.used..][0..count];
                block.used += count;
                return run;
            }
        }
        const capacity = @max(count, single_block_capacity);
        const size = @sizeOf(Block) + capacity * @sizeOf(property.AutoInitSlot);
        const storage = try rt.allocNativeAlignedBytesNoTrigger(size, block_alignment);
        const block: *Block = @ptrCast(@alignCast(storage.ptr));
        block.* = .{ .next = self.head, .capacity = capacity, .used = count };
        self.head = block;
        return block.records()[0..count];
    }

    pub fn add(self: *AutoInitRecords, rt: *JSRuntime, record: property.AutoInitSlot) !*property.AutoInitSlot {
        const run = try self.reserve(rt, 1);
        run[0] = record;
        return &run[0];
    }

    pub fn deinit(self: *AutoInitRecords, rt: *JSRuntime) void {
        var cursor = self.head;
        self.head = null;
        while (cursor) |block| {
            cursor = block.next;
            rt.freeNativeAlignedBytes(block.bytes(), block_alignment);
        }
    }
};

/// All elements are traced, including intrinsic TypedArray constructors whose
/// global properties can be overwritten. Unused slots hold JS null. Presence
/// bits distinguish an absent named value from a stored JS null or undefined.
const RealmValueCache = struct {
    const count = @backingInt(RealmValueSlot.count);
    const typed_arrays = @import("typed_array_names.zig");
    // Element kind zero is reserved. Concrete kinds index the suffix directly.
    values: [count + 1 + typed_arrays.concrete.len]JSValue = @splat(JSValue.nullValue()),
    present: std.StaticBitSet(count) = .empty,

    pub fn typedArrayConstructor(self: *const RealmValueCache, kind: typed_arrays.Kind) ?JSValue {
        if (!kind.isNumeric() and !kind.isBigInt()) return null;
        const constructor = self.values[count + @as(usize, @backingInt(kind))];
        return if (constructor.is(.object)) constructor else null;
    }

    pub fn typedArraySlots(self: *RealmValueCache) *[typed_arrays.concrete.len]JSValue {
        return self.values[count + 1 ..];
    }

    pub inline fn get(self: *const RealmValueCache, slot: RealmValueSlot) ?JSValue {
        const id = @backingInt(slot);
        return if (self.present.isSet(id)) self.values[id] else null;
    }

    pub fn set(self: *RealmValueCache, slot: RealmValueSlot, value: ?JSValue) void {
        const id = @backingInt(slot);
        self.values[id] = value orelse JSValue.nullValue();
        self.present.setValue(id, value != null);
    }
};

test "realm intrinsic cache distinguishes absent values from JavaScript null and undefined" {
    var cache: RealmValueCache = .{};
    const slot = RealmValueSlot.object_prototype;
    try std.testing.expect(cache.get(slot) == null);
    cache.set(slot, JSValue.nullValue());
    try std.testing.expect(cache.get(slot).?.is(.null_value));
    cache.set(slot, JSValue.undefinedValue());
    try std.testing.expect(cache.get(slot).?.is(.undefined_value));
    cache.set(slot, null);
    try std.testing.expect(cache.get(slot) == null);
    try std.testing.expect(cache.values[@backingInt(slot)].is(.null_value));
}

pub const RealmContext = struct {
    pub const gc_kind_tag: u8 = @backingInt(gc.GcKind.realm_context);
    pub const Options = ContextOptions;
    pub const EvalOptions = ContextEvalOptions;
    pub const EvalTiming = ContextEvalTiming;

    comptime {
        std.debug.assert(@offsetOf(@This(), "header") == 0);
        std.debug.assert(@sizeOf(@This()) == 1312);
        std.debug.assert(@offsetOf(@This(), "runtime") == 1176);
        std.debug.assert(@offsetOf(@This(), "modules") == 512);
        std.debug.assert(@offsetOf(@This(), "publication_state") == 1292);
        std.debug.assert(@offsetOf(@This(), "global") == 584);
        std.debug.assert(trace_list_previous_offset == 1304);
        std.debug.assert(@alignOf(@This()) == 16);
        std.debug.assert(trace_list_previous_offset + @sizeOf(?*gc.Header) == @sizeOf(@This()));
        // The tail hole must not overlap a declared field.
        for (@typeInfo(@This()).@"struct".field_names, @typeInfo(@This()).@"struct".field_types) |field_name, field_type| {
            std.debug.assert(@offsetOf(@This(), field_name) + @sizeOf(field_type) <= trace_list_previous_offset);
        }
    }

    /// QuickJS `JSContext.header`: realm identity is itself a GC cell. Keep
    /// this first; the GC finds the realm through its embedded header.
    header: gc.Header align(16) = .{},
    runtime: *JSRuntime,
    /// Independent, non-owning membership in `JSRuntime.context_*`.  The GC
    /// header links above are reserved exclusively for the collector.
    runtime_prev: ?*RealmContext = null, // gc-slot: weak
    runtime_next: ?*RealmContext = null, // gc-slot: weak
    construction_prev: ?*RealmContext = null, // gc-slot: weak
    construction_next: ?*RealmContext = null, // gc-slot: weak
    publication_state: RealmPublicationState = .constructing,
    /// Two realm-lifetime booleans in one byte: the compact layout's tail
    /// hole (`trace_list_previous_offset`) needs the declared fields to end
    /// before it.
    lifecycle: packed struct(u8) {
        construction_complete: bool = false,
        /// Keep a pending exception that is not a JS throw across the
        /// interpreter exit instead of clearing it.
        preserve_uncaught_exception: bool = false,
        _: u6 = 0,
    } = .{},
    /// Consumed by `destroy` / `tryDestroy` and by `RealmRef.takeOwned`.
    /// The host API may release this create-ref exactly once; leftover
    /// `visitRealm` edges are ordinary RC, not a second `destroy`.
    host_api_release_consumed: bool = false,
    /// The records this realm's auto-init property slots point at.
    auto_init: *AutoInitState,
    /// The declared fields would otherwise end exactly on the struct's
    /// 16-byte alignment and leave no tail hole for the trace list link
    /// (`trace_list_previous_offset`); this byte opens the next 16.
    tail_hole_spacer: u8 = 0,
    /// Realm-local module map. Every linked record's list base-ref is an owned
    /// Context -> ModuleRecord GC edge; record addresses stay stable.
    modules: module.Registry,
    /// Not-yet-handled rejected promises, in rejection order. Mirrors the qjs
    /// CLI host tracker list (js_std_promise_rejection_tracker's
    /// rejected_promise_list, quickjs-libc.c:4240-4269, driven by the
    /// per-promise is_handled transitions in fulfill_or_reject_promise
    /// quickjs.c and perform_promise_then quickjs.c): one entry
    /// per promise, appended when it rejects unhandled, removed when that
    /// same promise later gets handled; every remaining entry is reported.
    unhandled_rejections: []UnhandledRejectionEntry = &.{},
    unhandled_rejections_capacity: u32 = 0,
    /// Entries whose promise was handled after it was recorded. They stay in
    /// the list (so handling is O(1)) until `compactUnhandledRejections`.
    unhandled_rejections_dead: u32 = 0,
    /// Host-controlled QuickJS-style unhandled rejection tracking. Normal CLI
    /// contexts enable it; validation and embedding-style contexts keep it off.
    track_unhandled_rejections: bool = false,
    class_prototypes: []JSValue = &.{},
    class_prototypes_inline: [class_prototype_inline_capacity]JSValue = @splat(JSValue.nullValue()),
    native_error_prototypes: [native_error_kind_count]JSValue = @splat(JSValue.nullValue()),
    cached_function_proto: ?*Object = null,
    cached_promise_proto: ?*Object = null,
    cached_values: RealmValueCache = .{},
    /// QuickJS's five context-owned initial shapes. Values live in each fresh
    /// object's property cells; the realm owns only these immutable layouts.
    array_shape: ?*shape.Shape = null,
    arguments_shape: ?*shape.Shape = null,
    mapped_arguments_shape: ?*shape.Shape = null,
    regexp_shape: ?*shape.Shape = null,
    regexp_result_shape: ?*shape.Shape = null,
    /// The hashed `{ value, done }` shape under this realm's
    /// `%Object.prototype%`, adopted on first use by `createIteratorResult`.
    /// Marked shared when cached, so no holder ever mutates it in place.
    iterator_result_shape: ?*shape.Shape = null,
    /// The `{ length, name }` shapes a bytecode function of this realm is
    /// born in, without and with the slot its lazy `prototype` reserves
    /// (index = that reserve). Adopted on first use, marked shared like
    /// `iterator_result_shape`; a hit still checks the shape's prototype.
    function_shapes: [2]?*shape.Shape = .{ null, null },
    regexp_legacy_statics: ?*object_mod.RegExpLegacyStatics = null,
    random_state: u64 = 0x1234_5678_9abc_def0,
    /// QuickJS `JSContext.interrupt_counter`. The raw RealmContext allocation is
    /// zero-filled, so the first semantic poll takes the slow arm and resets
    /// this to `interrupt_counter_reset`; later callbacks are exactly one reset
    /// interval apart. Runtime handler installation never mutates this state.
    interrupt_counter: i32 = 0,
    preallocated_oom_error: ?JSValue = null,
    /// Global object, populated lazily by the eval entry path.
    /// Sharing the global across `eval` calls matches QuickJS semantics
    /// (`JS_Eval` reuses the per-context globals) and skips rebuilding every
    /// standard constructor / prototype / host helper on each eval call. A
    /// traced edge of the realm; `deinitResources` clears it.
    global: ?*Object = null,
    /// Top-level lexical environment for script `let` / `const` bindings.
    /// `var` and function declarations still live on `global`.
    lexicals: ?*Object = null,
    /// Original global `eval` object for QuickJS-style OP_eval dispatch.
    /// Direct-eval syntax only evaluates as direct eval when the resolved
    /// callee is this object; otherwise OP_eval falls back to an ordinary call.
    eval_function: JSValue = JSValue.nullValue(),
    host_scheduler: ?HostScheduler = null,
    module_source_loader: ?*const ModuleSourceLoader = null,

    pub const trace_list_previous_offset: usize = @sizeOf(@This()) - @sizeOf(?*gc.Header);

    /// O(1) list predecessor stored in the compact layout's tail hole.
    pub inline fn traceListPreviousPtr(self: *RealmContext) *?*gc.Header {
        return @ptrFromInt(@intFromPtr(self) + trace_list_previous_offset);
    }

    pub inline fn traceListPreviousPtrConst(self: *const RealmContext) *const ?*gc.Header {
        return @ptrFromInt(@intFromPtr(self) + trace_list_previous_offset);
    }

    /// Returns an owned context. Caller must release that host reference with
    /// `destroy` exactly once. `destroy` is not "tear down this realm": it
    /// only drops the host create-ref root provider (`gc.release` was deleted
    /// in TGC S1-b; the realm dies in the next major that finds it
    /// unreachable), and `createRealm` transfers the child's create-ref onto
    /// the realm-record value instead of returning it here.
    pub fn create(rt: *JSRuntime, options: ContextOptions) !*RealmContext {
        return createWithPublication(rt, options, true);
    }

    /// Engine bootstrap constructor: the GC header is registered immediately,
    /// but the realm stays off every public/live traversal until `publishLive`.
    pub fn createConstructingWithOptions(rt: *JSRuntime, options: ContextOptions) !*RealmContext {
        return createWithPublication(rt, options, false);
    }

    fn createWithPublication(rt: *JSRuntime, options: ContextOptions, publish_immediately: bool) !*RealmContext {
        try rt.requireOwnerThread();
        // A realm's intrinsics are long-lived by definition and are held as
        // bare pointers all over the engine; build them in the old generation.
        const nursery_was_suspended = rt.gc.nursery.suspendAllocation();
        defer rt.gc.nursery.restoreSuspension(nursery_was_suspended);
        const ctx = try rt.gc.createRuntimeCell(RealmContext);
        var initialized = false;
        errdefer if (initialized) ctx.destroy() else rt.gc.destroyCell(RealmContext, ctx);
        try ctx.initConstructing(rt, options);
        initialized = true;
        if (publish_immediately) try ctx.finishConstruction();
        return ctx;
    }

    /// `@splat(JSValue.nullValue())` for `class_prototypes_inline` is 69 × 16
    /// bytes of zeros plus tag 2. Copying that typed default materializes a
    /// 1104-byte `.rodata` template. Store one `nullValue()` into each slot
    /// instead so every field still equals `JSValue.nullValue()`.
    fn fillNullJsValues(values: []JSValue) void {
        const null_value = JSValue.nullValue();
        for (values) |*slot| {
            slot.* = null_value;
        }
    }

    fn initConstructing(self: *RealmContext, rt: *JSRuntime, options: ContextOptions) !void {
        if (options.stack_size) |stack_size| rt.setStackSize(stack_size);
        const auto_init = try rt.createNative(AutoInitState);
        errdefer rt.destroyNative(AutoInitState, auto_init);
        auto_init.* = .{ .prototype = property.AutoInitSlot.initPrototype(&self.header) };
        self.* = .{
            .header = .{},
            .runtime = rt,
            .auto_init = auto_init,
            .track_unhandled_rejections = options.track_unhandled_rejections,
            .modules = module.Registry.init(rt, rt.atoms, rt.gc),
            .random_state = realmMathRandomSeed(options.math_random_seed),
            .class_prototypes_inline = undefined,
        };
        fillNullJsValues(&self.class_prototypes_inline);
        self.traceListPreviousPtr().* = null;
        const initial_len = rt.classes.records.len;
        if (initial_len <= self.class_prototypes_inline.len) {
            self.class_prototypes = self.class_prototypes_inline[0..initial_len];
        } else {
            const prototypes = try rt.allocNative(JSValue, initial_len);
            errdefer rt.freeNative(JSValue, prototypes);
            @memset(prototypes, JSValue.nullValue());
            self.class_prototypes = prototypes;
        }
        errdefer self.deinitClassPrototypeSlots();
        try rt.gc.addInitializedWithSize(&self.header, @sizeOf(RealmContext));
        // If a later step fails, createWithPublication still frees the cell
        // with `gc.destroyCell` (initialized=false). Unlink first so gc.deinit
        // cannot destroyFromHeader the same cell.
        errdefer rt.gc.unlinkObjectWithBytes(&self.header, @sizeOf(RealmContext));
        context_registry.linkConstructing(rt, self);
        errdefer context_registry.unlinkConstructing(rt, self);
        // Host create-ref is a root (gc-invariants.md). Membership on
        // `contexts.constructing_head` is not. Register the provider by
        // ownership here; `publishLive` re-registers idempotently.
        try rt.registerRootProvider(self.rootProvider());
    }

    pub fn publishLive(self: *RealmContext) !void {
        self.runtime.assertOwnerThread();
        switch (self.publication_state) {
            .live => return,
            .constructing => {},
            .finalizing => return error.InvalidBuiltinRegistry,
        }
        if (!self.lifecycle.construction_complete) return error.InvalidBuiltinRegistry;
        // This is the sole fallible step. If it triggers collection, the realm
        // remains absent from every live traversal. A realm whose host
        // create-ref was already consumed (a `createRealm` child) has no host
        // root left unless a scheduler holds it; registering would leave an
        // inert provider until the realm is finalized.
        if (!self.host_api_release_consumed or self.host_scheduler != null) {
            try self.runtime.registerRootProvider(self.rootProvider());
        }
        context_registry.unlinkConstructing(self.runtime, self);
        self.publication_state = .live;
        context_registry.linkLive(self.runtime, self);
    }

    pub fn finishConstruction(self: *RealmContext) !void {
        self.runtime.assertOwnerThread();
        if (self.publication_state == .live) return;
        if (self.publication_state != .constructing) return error.InvalidBuiltinRegistry;
        self.lifecycle.construction_complete = true;
        try self.publishLive();
    }

    pub fn isLive(self: *const RealmContext) bool {
        return self.publication_state == .live;
    }

    pub fn runtimePtr(self: *RealmContext) *JSRuntime {
        return self.runtime;
    }

    pub fn setStackLimit(self: *RealmContext, size: usize) void {
        self.runtime.setStackSize(size);
    }

    pub fn stackLimit(self: RealmContext) usize {
        return self.runtime.stackSize();
    }

    pub const interrupt_counter_reset: i32 = 10_000;

    /// Advance this Realm's persistent interrupt cadence. Returns true only
    /// when the Runtime handler requests termination. The counter advances and
    /// resets even while no handler is installed.
    pub inline fn pollInterrupt(self: *RealmContext) bool {
        if (self.runtime.isExecutionTerminating()) return true;
        if (!self.pollInterruptTick()) return false;
        return self.pollInterruptSlow();
    }

    /// Hot half of the cadence poll — qjs js_poll_interrupts' inline leg
    /// (`--ctx->interrupt_counter <= 0`, quickjs.c). Returns true on a cadence
    /// hit; the caller must then route to a cold path whose own `pollInterrupt`
    /// resets the counter and runs the handler (a hit leaves the counter ≤0,
    /// so the cold re-poll still triggers the slow leg).
    pub inline fn pollInterruptTick(self: *RealmContext) bool {
        self.interrupt_counter -= 1;
        return self.interrupt_counter <= 0;
    }

    noinline fn pollInterruptSlow(self: *RealmContext) bool {
        self.interrupt_counter = interrupt_counter_reset;
        // The young budget's safepoint, and the one for major requests no
        // allocation boundary serves: the interpreter's own cadence, between
        // instructions. Safe only because the builtin dispatch funnel roots
        // receivers and arguments -- without that a minor here reclaims
        // objects a running builtin is still walking.
        if (self.runtime.gc.shouldTryMinor() or self.runtime.gc.hasPendingMajorRequest()) {
            // `failMajor` requeues `.collection_failed`; the next allocation poll retries it.
            _ = self.runtime.pollGC(.safepoint) catch {};
        }
        // Stress mode wants the collection window everywhere, not once per
        // 10k ticks; the cadence is the other half of the knob.
        if (gc.forensics.stress_cadence) |cadence| self.interrupt_counter = cadence;
        return self.runtime.interrupt.poll();
    }

    pub fn setTrackUnhandledRejections(self: *RealmContext, enabled: bool) void {
        self.track_unhandled_rejections = enabled;
    }

    pub fn tracksUnhandledRejections(self: RealmContext) bool {
        return self.track_unhandled_rejections;
    }

    pub fn setPreserveUncaughtException(self: *RealmContext, enabled: bool) void {
        self.lifecycle.preserve_uncaught_exception = enabled;
    }

    pub fn preservesUncaughtException(self: RealmContext) bool {
        return self.lifecycle.preserve_uncaught_exception;
    }

    pub fn setHostScheduler(self: *RealmContext, host_scheduler: HostScheduler) void {
        self.runtime.roots.assertMutable();
        // Replacing another scheduler would silently drop its roots.
        if (self.host_scheduler) |current| std.debug.assert(current.ptr == host_scheduler.ptr);
        self.host_scheduler = host_scheduler;
    }

    pub fn clearHostScheduler(self: *RealmContext, ptr: *anyopaque) void {
        self.runtime.roots.assertMutable();
        const host_scheduler = self.host_scheduler orelse return;
        if (host_scheduler.ptr != ptr) return;
        self.host_scheduler = null;
        // The host already released the realm; the scheduler was its last
        // host-held root (see `traceRootProvider`).
        if (self.host_api_release_consumed) self.dropHostRootProvider();
    }

    pub fn hostScheduler(self: *RealmContext) ?HostScheduler {
        return self.host_scheduler;
    }

    fn usingInlineClassPrototypes(self: *const RealmContext) bool {
        return self.class_prototypes.ptr == self.class_prototypes_inline[0..].ptr;
    }

    fn deinitClassPrototypeSlots(self: *RealmContext) void {
        const rt = self.runtime;
        const class_prototypes = self.class_prototypes;
        const using_inline = self.usingInlineClassPrototypes();
        self.class_prototypes = &.{};
        for (class_prototypes) |*slot| {
            slot.* = JSValue.nullValue();
        }
        if (!using_inline and class_prototypes.len != 0) {
            rt.freeNative(JSValue, class_prototypes);
        }
    }

    pub fn ensureClassPrototypeSlot(self: *RealmContext, class_id: class.ClassId) !*JSValue {
        self.runtime.assertOwnerThread();
        const index: usize = @intCast(class_id);
        if (index >= self.class_prototypes.len) {
            var next_len = if (self.class_prototypes.len == 0) @as(usize, 1) else self.class_prototypes.len + self.class_prototypes.len / 2;
            while (next_len <= index) : (next_len += next_len / 2 + 1) {}

            const next = try self.runtime.allocNative(JSValue, next_len);
            errdefer self.runtime.freeNative(JSValue, next);
            @memcpy(next[0..self.class_prototypes.len], self.class_prototypes);
            @memset(next[self.class_prototypes.len..], JSValue.nullValue());

            const old = self.class_prototypes;
            const old_using_inline = self.usingInlineClassPrototypes();
            self.class_prototypes = next;
            if (old_using_inline) {
                @memset(old, JSValue.nullValue());
            } else if (old.len != 0) {
                self.runtime.freeNative(JSValue, old);
            }
        }
        return &self.class_prototypes[index];
    }

    pub fn setClassPrototype(self: *RealmContext, class_id: class.ClassId, prototype: *Object) !void {
        const slot = try self.ensureClassPrototypeSlot(class_id);
        slot.* = prototype.value();
        // A realm fills these lazily: `%ArrayIteratorPrototype%` is built the
        // first time a `for...of` needs it, which can be arbitrarily long after
        // the realm itself went old. Once the host create-ref is consumed the
        // realm is a heap object, not a root, so the minor's sticky mark stops
        // the trace at it and the fresh prototype is condemned.
        self.runtime.gc.generationalBarrier(&self.header, prototype.gcHeader());
    }

    pub fn classPrototypeObject(self: *RealmContext, class_id: class.ClassId) ?*Object {
        const index: usize = @intCast(class_id);
        if (index >= self.class_prototypes.len) return null;
        return objectFromValue(self.class_prototypes[index]);
    }

    pub fn setNativeErrorPrototype(self: *RealmContext, kind: NativeErrorKind, prototype: *Object) void {
        self.runtime.assertOwnerThread();
        std.debug.assert(kind != .count);
        const slot = &self.native_error_prototypes[@backingInt(kind)];
        slot.* = prototype.value();
        self.runtime.gc.generationalBarrier(&self.header, prototype.gcHeader());
    }

    pub fn nativeErrorPrototypeObject(self: *RealmContext, kind: NativeErrorKind) ?*Object {
        if (kind == .count) return null;
        return objectFromValue(self.native_error_prototypes[@backingInt(kind)]);
    }

    pub fn initializeInitialShapes(
        self: *RealmContext,
        object_prototype: ?*Object,
        array_prototype: ?*Object,
        regexp_prototype: ?*Object,
    ) !void {
        if (self.array_shape != null) return;
        std.debug.assert(self.arguments_shape == null);
        std.debug.assert(self.mapped_arguments_shape == null);
        std.debug.assert(self.regexp_shape == null);
        std.debug.assert(self.regexp_result_shape == null);

        const data_hidden = property.Flags.data(.method).bits();
        const arguments_properties = [_]shape.InitialProperty{
            .{ .atom_id = atom.ids.length, .flags = data_hidden },
            .{ .atom_id = comptime atom.predefinedId("Symbol.iterator", .symbol).?, .flags = data_hidden },
            .{ .atom_id = comptime atom.predefinedId("callee", .string).?, .flags = property.Flags.accessorFlags(.none).bits() },
        };
        const mapped_arguments_properties = [_]shape.InitialProperty{
            .{ .atom_id = atom.ids.length, .flags = data_hidden },
            .{ .atom_id = comptime atom.predefinedId("Symbol.iterator", .symbol).?, .flags = data_hidden },
            .{ .atom_id = comptime atom.predefinedId("callee", .string).?, .flags = data_hidden },
        };
        const regexp_properties = [_]shape.InitialProperty{
            .{ .atom_id = atom.ids.lastIndex, .flags = property.Flags.data(.{ .writable = true }).bits() },
        };
        // Array length is scalar storage in zjs, so the array and RegExp-result
        // shapes omit QuickJS's ordinary length cell while preserving the same
        // realm-owned shape identities and named-property order.
        const regexp_result_properties = [_]shape.InitialProperty{
            .{ .atom_id = comptime atom.predefinedId("index", .string).?, .flags = property.Flags.data(.all).bits() },
            .{ .atom_id = comptime atom.predefinedId("input", .string).?, .flags = property.Flags.data(.all).bits() },
            .{ .atom_id = comptime atom.predefinedId("groups", .string).?, .flags = property.Flags.data(.all).bits() },
        };

        const array_shape = try self.runtime.shapes.createInitialShape(self.runtime, array_prototype, &.{});
        const arguments_shape = try self.runtime.shapes.createInitialShape(self.runtime, object_prototype, &arguments_properties);
        const mapped_arguments_shape = try self.runtime.shapes.createInitialShape(self.runtime, object_prototype, &mapped_arguments_properties);
        const regexp_shape = try self.runtime.shapes.createInitialShape(self.runtime, regexp_prototype, &regexp_properties);
        const regexp_result_shape = try self.runtime.shapes.createInitialShape(self.runtime, array_prototype, &regexp_result_properties);

        self.array_shape = array_shape;
        self.arguments_shape = arguments_shape;
        self.mapped_arguments_shape = mapped_arguments_shape;
        self.regexp_shape = regexp_shape;
        self.regexp_result_shape = regexp_result_shape;
        // Filled lazily, like the class prototypes above: the first Array /
        // arguments / RegExp literal can land long after the realm went old
        // (or after an incremental major already blackened it). Without the
        // barrier the next minor condemns the five young shapes while the
        // realm still points at them; TGC S0 caught exactly that as a shape
        // rc underflow at realm teardown.
        // Only once the realm is published: a barrier on an unpublished
        // owner remembers a half-built realm and the next minor traces its
        // uninitialised fields (gc-invariants.md "Write barriers"). During
        // construction the publication trace covers these edges.
        if (self.header.metaConst().alloc_info.heap_accounted) {
            const gc_registry = self.runtime.gc;
            gc_registry.generationalBarrier(&self.header, &array_shape.header);
            gc_registry.generationalBarrier(&self.header, &arguments_shape.header);
            gc_registry.generationalBarrier(&self.header, &mapped_arguments_shape.header);
            gc_registry.generationalBarrier(&self.header, &regexp_shape.header);
            gc_registry.generationalBarrier(&self.header, &regexp_result_shape.header);
        }
    }

    fn releaseInitialShape(self: *RealmContext, slot: *?*shape.Shape) void {
        const owned = slot.* orelse return;
        slot.* = null;
        // Never adopted by an object: free now. Otherwise the sweep owns it.
        self.runtime.shapes.dropUnshared(self.runtime, owned);
    }

    fn clearIntrinsicBootstrapValues(self: *RealmContext) void {
        self.eval_function = JSValue.nullValue();
        self.cached_function_proto = null;
        self.cached_promise_proto = null;
        self.cached_values = .{};
        for (&self.native_error_prototypes) |*slot| {
            slot.* = JSValue.nullValue();
        }
        self.releaseInitialShape(&self.array_shape);
        self.releaseInitialShape(&self.arguments_shape);
        self.releaseInitialShape(&self.mapped_arguments_shape);
        self.releaseInitialShape(&self.regexp_shape);
        self.releaseInitialShape(&self.regexp_result_shape);
        // Shared from the moment it was cached; the sweep owns it.
        self.iterator_result_shape = null;
        self.function_shapes = .{ null, null };
        self.preallocated_oom_error = null;
    }

    /// Roll back only the Realm-owned state published by intrinsic/global
    /// bootstrap. The candidate global remains associated while this runs so
    /// native-function Realm lookups stay valid during recursive release.
    /// Dynamic class prototype slots belong to embedders and survive a retry;
    /// the standard prefix is rebuilt with the next candidate global.
    pub fn rollbackIntrinsicBootstrap(self: *RealmContext) void {
        self.runtime.assertOwnerThread();
        std.debug.assert(self.publication_state != .finalizing);
        std.debug.assert(self.lexicals == null);
        std.debug.assert(self.regexp_legacy_statics == null);
        self.clearIntrinsicBootstrapValues();
        const builtin_count = @min(self.class_prototypes.len, @as(usize, @intCast(class.ids.init_count)));
        for (self.class_prototypes[0..builtin_count]) |*slot| {
            slot.* = JSValue.nullValue();
        }
        if (self.publication_state == .constructing) self.lifecycle.construction_complete = false;
    }

    fn deinitResources(self: *RealmContext) void {
        const rt = self.runtime;
        rt.assertOwnerThread();
        switch (self.publication_state) {
            .constructing => context_registry.unlinkConstructing(rt, self),
            .live => {
                context_registry.unlinkLive(rt, self);
                rt.unregisterRootProvider(self.rootProvider());
            },
            .finalizing => unreachable,
        }
        self.publication_state = .finalizing;
        // Drop Realm -> ModuleRecord base refs before releasing globals and
        // intrinsics: module records may themselves own values in this Realm.
        self.modules.deinit();
        self.host_scheduler = null;
        self.module_source_loader = null;
        self.releaseUnhandledRejectionList();
        self.lexicals = null;
        self.global = null;
        self.clearIntrinsicBootstrapValues();
        if (self.regexp_legacy_statics) |legacy| {
            rt.destroyNative(object_mod.RegExpLegacyStatics, legacy);
            self.regexp_legacy_statics = null;
        }
        self.deinitClassPrototypeSlots();
        self.auto_init.records.deinit(rt);
        rt.destroyNative(AutoInitState, self.auto_init);
    }

    /// Drop the host create-ref. The realm is tracer-owned: it stays alive
    /// while any heap edge (function realm, job, auto-init slot, ...) reaches
    /// it and is torn down by the next major that finds it unreachable, or
    /// by `gc.deinit` at runtime teardown.
    pub fn destroy(self: *RealmContext) void {
        self.runtime.assertOwnerThread();
        self.consumeHostApiRelease();
    }

    /// Checked release entry for hosts that cannot statically guarantee the
    /// Runtime owner thread. A wrong-thread call does not drop the root.
    pub fn tryDestroy(self: *RealmContext) runtime_mod.RuntimeMutationError!void {
        try self.runtime.requireOwnerThread();
        self.consumeHostApiRelease();
    }

    fn consumeHostApiRelease(self: *RealmContext) void {
        // Debug/ReleaseSafe: a second host destroy (createRealm child looked
        // up via contextForGlobal, or destroy twice) undercounts visitRealm
        // edges. ReleaseFast keeps the flag write so the layout matches.
        std.debug.assert(!self.host_api_release_consumed);
        self.host_api_release_consumed = true;
        // Drop the host create-ref root. Heap RealmRef edges remain and are
        // traced as child edges, not as membership on `contexts.live_head`. An
        // installed host scheduler keeps the provider until it is cleared.
        if (self.host_scheduler == null) self.dropHostRootProvider();
    }

    fn dropHostRootProvider(self: *RealmContext) void {
        switch (self.publication_state) {
            .live, .constructing => self.runtime.unregisterRootProvider(self.rootProvider()),
            .finalizing => {},
        }
    }

    pub fn destroyFromHeader(rt: *JSRuntime, header: *gc.Header) void {
        rt.assertOwnerThread();
        const self: *RealmContext = @alignCast(@fieldParentPtr("header", header));
        self.deinitResources();
        // TGC S4-e spec 2.5: no Pass-B deferral.
        rt.gc.destroyCell(RealmContext, self);
    }

    pub fn traceRoots(self: *RealmContext, visitor: *runtime_mod.RootVisitor) runtime_mod.RootTraceError!void {
        if (self.publication_state != .live) return;
        // Child edges already include the module registry and the five
        // initial Shapes; the root walk mirrors them.
        var module_iter = self.modules.iterator();
        while (module_iter.next()) |record| try visitor.moduleRoot(record);
        for (self.unhandled_rejections) |*entry| {
            try visitor.value(&entry.promise);
            try visitor.value(&entry.reason);
        }
        try visitor.value(&self.eval_function);
        if (self.preallocated_oom_error) |*value| try visitor.value(value);
        try visitor.values(self.class_prototypes);
        try visitor.values(&self.native_error_prototypes);
        if (self.cached_function_proto != null)
            try visitor.optionalObject(&self.cached_function_proto);
        if (self.cached_promise_proto != null)
            try visitor.optionalObject(&self.cached_promise_proto);
        if (self.array_shape) |owned| try visitor.shapeRoot(owned);
        if (self.arguments_shape) |owned| try visitor.shapeRoot(owned);
        if (self.mapped_arguments_shape) |owned| try visitor.shapeRoot(owned);
        if (self.regexp_shape) |owned| try visitor.shapeRoot(owned);
        if (self.regexp_result_shape) |owned| try visitor.shapeRoot(owned);
        if (self.iterator_result_shape) |owned| try visitor.shapeRoot(owned);
        for (self.function_shapes) |cached| if (cached) |owned| try visitor.shapeRoot(owned);
        try visitor.values(&self.cached_values.values);
        if (self.regexp_legacy_statics) |legacy| {
            if (legacy.input) |*value| try visitor.value(value);
            if (legacy.last_match) |*value| try visitor.value(value);
            if (legacy.last_paren) |*value| try visitor.value(value);
            if (legacy.left_context) |*value| try visitor.value(value);
            if (legacy.right_context) |*value| try visitor.value(value);
            for (&legacy.captures) |*slot| if (slot.*) |*value| try visitor.value(value);
        }
        try visitor.optionalObject(&self.global);
        try visitor.optionalObject(&self.lexicals);
        try self.traceHostScheduler(visitor);
    }

    fn traceHostScheduler(self: *RealmContext, visitor: *runtime_mod.RootVisitor) runtime_mod.RootTraceError!void {
        const host_scheduler = self.host_scheduler orelse return;
        self.runtime.assertOwnerThread();
        self.runtime.roots.beginTrace();
        defer self.runtime.roots.endTrace();
        try host_scheduler.traceRoots(host_scheduler.ptr, visitor);
    }

    /// Infallible owned-edge enumeration used by the tracing collector. The
    /// runtime context-list link is deliberately absent: it is membership, not
    /// ownership.
    pub fn traceChildEdgesNoFail(self: *RealmContext, visitor: anytype) void {
        if (self.publication_state == .finalizing) return;
        self.modules.traceChildEdgesNoFail(visitor);
        for (self.unhandled_rejections) |*entry| {
            visitor.visitValue(&entry.promise);
            visitor.visitValue(&entry.reason);
        }
        visitor.visitValue(&self.eval_function);
        if (self.preallocated_oom_error) |*value| visitor.visitValue(value);
        for (self.class_prototypes) |*prototype| visitor.visitValue(prototype);
        for (&self.native_error_prototypes) |*prototype| visitor.visitValue(prototype);
        visitor.visitObject(&self.cached_function_proto);
        visitor.visitObject(&self.cached_promise_proto);
        if (self.array_shape) |owned| visitor.visitShape(owned);
        if (self.arguments_shape) |owned| visitor.visitShape(owned);
        if (self.mapped_arguments_shape) |owned| visitor.visitShape(owned);
        if (self.regexp_shape) |owned| visitor.visitShape(owned);
        if (self.regexp_result_shape) |owned| visitor.visitShape(owned);
        if (self.iterator_result_shape) |owned| visitor.visitShape(owned);
        for (self.function_shapes) |cached| if (cached) |owned| visitor.visitShape(owned);
        for (&self.cached_values.values) |*slot| visitor.visitValue(slot);
        if (self.regexp_legacy_statics) |legacy| {
            if (legacy.input) |*value| visitor.visitValue(value);
            if (legacy.last_match) |*value| visitor.visitValue(value);
            if (legacy.last_paren) |*value| visitor.visitValue(value);
            if (legacy.left_context) |*value| visitor.visitValue(value);
            if (legacy.right_context) |*value| visitor.visitValue(value);
            for (&legacy.captures) |*slot| if (slot.*) |*value| visitor.visitValue(value);
        }
        visitor.visitObject(&self.global);
        visitor.visitObject(&self.lexicals);
    }

    pub fn arrayBuffer(self: *RealmContext, store: *JSValue.Bytes.Store) !JSValue {
        return store.toArrayBuffer(self);
    }

    fn rootProvider(self: *RealmContext) runtime_mod.RootProvider {
        return .{
            .context = self,
            .trace = traceRootProvider,
        };
    }

    fn traceRootProvider(context: *anyopaque, visitor: *runtime_mod.RootVisitor) runtime_mod.RootTraceError!void {
        const self: *RealmContext = @ptrCast(@alignCast(context));
        // Membership on `contexts.live_head` is not a root (gc-invariants.md). This
        // provider is the host create-ref; once that ref is consumed the
        // realm stays alive only through heap RealmRef edges.
        if (self.host_api_release_consumed) {
            // An installed host scheduler (event loop) is itself host-held:
            // its callbacks, and this realm, stay alive until it is cleared,
            // even after the host released its context reference.
            if (self.host_scheduler == null) return;
            try visitor.constHeader(&self.header);
            try self.traceHostScheduler(visitor);
            return;
        }
        try visitor.constHeader(&self.header);
        try self.traceRoots(visitor);
    }

    pub fn throwValue(self: *RealmContext, value: JSValue) JSValue {
        self.runtime.exception.install(value);
        return JSValue.exception();
    }

    pub fn setExceptionUncatchable(self: *RealmContext, uncatchable: bool) void {
        std.debug.assert(!uncatchable or self.hasException());
        self.runtime.exception.uncatchable = uncatchable;
    }

    pub fn exceptionIsUncatchable(self: RealmContext) bool {
        return self.hasException() and self.runtime.exception.uncatchable;
    }

    /// Record that the pending exception is the engine's out-of-memory
    /// InternalError. Call immediately after the `throwValue` that installs
    /// it: `throwValue` resets the flag, like it does the uncatchable one.
    pub fn markExceptionOutOfMemory(self: *RealmContext) void {
        std.debug.assert(self.hasException());
        self.runtime.exception.out_of_memory = true;
    }

    pub fn exceptionIsOutOfMemory(self: RealmContext) bool {
        return self.hasException() and self.runtime.exception.out_of_memory;
    }

    pub fn hasException(self: RealmContext) bool {
        return self.runtime.exception.isSet();
    }

    pub fn takeException(self: *RealmContext) JSValue {
        return self.runtime.exception.take();
    }

    pub fn clearException(self: *RealmContext) void {
        self.runtime.exception.clear();
    }

    /// Mirrors the qjs CLI tracker's !is_handled branch
    /// (js_std_promise_rejection_tracker quickjs-libc.c:4248-4258): append a
    /// (promise, reason) entry unless this promise is already tracked; every
    /// unhandled rejection is reported once, in rejection order. Allocation
    /// failure silently drops the entry, exactly as the qjs CLI's unchecked
    /// malloc does.
    pub fn recordUnhandledPromiseRejection(self: *RealmContext, promise: ?JSValue, value: JSValue) void {
        const payload = if (promise) |promise_value| trackedPromisePayload(promise_value) else null;
        if (payload) |tracked| {
            if (tracked.unhandled_tracked) return;
        }
        // Only the list records the rejection. Mirroring it as the pending
        // exception would leave a native call that rejected a promise
        // returning normally with an exception installed.
        self.appendUnhandledRejection(promise, value) catch return;
        if (payload) |tracked| tracked.unhandled_tracked = true;
    }

    fn trackedPromisePayload(value: JSValue) ?*object_mod.PromisePayload {
        if (!value.is(.object)) return null;
        const header = value.refHeader() orelse return null;
        return Object.fromHeader(header).promisePayload();
    }

    fn unhandledRejectionIsLive(entry: UnhandledRejectionEntry) bool {
        const payload = trackedPromisePayload(entry.promise) orelse return true;
        return payload.unhandled_tracked;
    }

    /// Drops entries whose promise has been handled since it was recorded.
    fn compactUnhandledRejections(self: *RealmContext) void {
        var live: usize = 0;
        for (self.unhandled_rejections) |entry| {
            if (!unhandledRejectionIsLive(entry)) continue;
            self.unhandled_rejections[live] = entry;
            live += 1;
        }
        self.unhandled_rejections = self.unhandled_rejections[0..live];
        self.unhandled_rejections_dead = 0;
    }

    /// A realm is a traced owner that can be old (child realms are not
    /// roots), so installing a fresh environment object is an old-to-young
    /// store like any other realm field.
    pub fn setLexicals(self: *RealmContext, env: ?*Object) void {
        self.lexicals = env;
        if (env) |object| self.runtime.gc.generationalBarrier(&self.header, object.gcHeader());
    }

    fn appendUnhandledRejection(self: *RealmContext, promise: ?JSValue, value: JSValue) !void {
        const index = self.unhandled_rejections.len;
        if (index + 1 > self.unhandled_rejections_capacity) {
            var next_capacity: usize = if (self.unhandled_rejections_capacity == 0) 4 else @as(usize, self.unhandled_rejections_capacity) * 2;
            while (next_capacity < index + 1) : (next_capacity *= 2) {}
            const next = try self.runtime.allocNative(UnhandledRejectionEntry, next_capacity);
            const old = self.unhandled_rejections;
            const old_capacity = self.unhandled_rejections_capacity;
            @memcpy(next[0..old.len], old);
            self.unhandled_rejections = next[0..old.len];
            self.unhandled_rejections_capacity = std.math.cast(u32, next_capacity) orelse return error.OutOfMemory;
            if (old_capacity != 0) self.runtime.freeNative(UnhandledRejectionEntry, old.ptr[0..old_capacity]);
        }
        self.unhandled_rejections = self.unhandled_rejections.ptr[0 .. index + 1];
        self.unhandled_rejections[index] = .{
            .promise = if (promise) |promise_value| promise_value else JSValue.undefinedValue(),
            .reason = value,
        };
        self.runtime.gc.generationalBarrier(&self.header, self.unhandled_rejections[index].promise.cycleMarkHeader());
        self.runtime.gc.generationalBarrier(&self.header, value.cycleMarkHeader());
    }

    /// Mirrors the tracker's is_handled branch (js_std_promise_rejection_tracker
    /// quickjs-libc.c:4259-4268): handling a promise unreports THAT promise
    /// only — entries for other promises stay tracked (even with a sameValue
    /// reason).
    pub fn removeUnhandledPromiseRejection(self: *RealmContext, promise_value: JSValue) void {
        const payload = trackedPromisePayload(promise_value) orelse return;
        if (!payload.unhandled_tracked) return;
        payload.unhandled_tracked = false;
        self.unhandled_rejections_dead += 1;
        if (@as(usize, self.unhandled_rejections_dead) * 2 > self.unhandled_rejections.len) self.compactUnhandledRejections();
    }

    /// Whether a recorded rejection is still unhandled. The promise may have
    /// been handled from another realm's code, which marks the promise but
    /// counts the dead entry on that realm, so liveness is read from the
    /// promise itself.
    pub fn hasUnhandledRejection(self: *RealmContext) bool {
        const entries = self.unhandled_rejections;
        if (entries.len == 0) return false;
        if (unhandledRejectionIsLive(entries[0])) return true;
        self.compactUnhandledRejections();
        return self.unhandled_rejections.len != 0;
    }

    /// Pops the OLDEST tracked rejection and returns its reason (owned by the
    /// caller); reporting loops call this until the list drains, matching
    /// js_std_promise_rejection_check's in-order walk (quickjs-libc.c:4281).
    pub fn takeUnhandledRejection(self: *RealmContext) JSValue {
        if (self.unhandled_rejections_dead != 0 or
            (self.unhandled_rejections.len != 0 and !unhandledRejectionIsLive(self.unhandled_rejections[0])))
        {
            self.compactUnhandledRejections();
        }
        const entries = self.unhandled_rejections;
        if (entries.len == 0) return JSValue.undefinedValue();
        const entry = entries[0];
        if (trackedPromisePayload(entry.promise)) |payload| payload.unhandled_tracked = false;
        if (entries.len > 1) {
            @memmove(entries[0 .. entries.len - 1], entries[1..entries.len]);
        }
        self.unhandled_rejections = entries[0 .. entries.len - 1];
        return entry.reason;
    }

    pub fn clearUnhandledRejection(self: *RealmContext) void {
        for (self.unhandled_rejections) |entry| {
            if (trackedPromisePayload(entry.promise)) |payload| payload.unhandled_tracked = false;
        }
        self.releaseUnhandledRejectionList();
    }

    /// Frees the list without reading its promises: at realm teardown the
    /// whole-heap sweep may already have freed them.
    fn releaseUnhandledRejectionList(self: *RealmContext) void {
        const rt = self.runtime;
        const entries = self.unhandled_rejections;
        const capacity = self.unhandled_rejections_capacity;
        self.unhandled_rejections = &.{};
        self.unhandled_rejections_capacity = 0;
        self.unhandled_rejections_dead = 0;
        if (capacity != 0) rt.freeNative(UnhandledRejectionEntry, entries.ptr[0..capacity]);
    }

    /// The innermost `max_frames` active frames, oldest first. Callers print
    /// at most `Error.stackTraceLimit` frames; bounding the snapshot keeps an
    /// error thrown at recursion depth n (a stack overflow) from costing
    /// O(n^2): the indexed resolver walks its group from the top per index.
    pub fn snapshotBacktraceFrames(self: *RealmContext, max_frames: usize) ![]BacktraceFrame {
        // Each active node now resolves a whole frame GROUP (a VM invocation's
        // inline Entry chain + its L0 frame), enumerated innermost-first via the
        // indexed resolver until it returns null. A `backtrace_barrier` frame
        // stops the entire walk (and is itself excluded), matching qjs.
        var active_count: usize = 0;
        {
            var active = self.runtime.execution.current_backtrace_frame;
            count: while (active) |frame| {
                var index: usize = 0;
                while (active_count < max_frames) : (index += 1) {
                    const snapshot = frame.resolver(frame.data, index) orelse break;
                    if (snapshot.backtrace_barrier) break :count;
                    active_count += 1;
                }
                if (active_count == max_frames) break;
                active = frame.previous;
            }
        }

        if (active_count == 0) return &.{};
        const frames = try self.runtime.allocNative(BacktraceFrame, active_count);

        // Fill so the innermost frame lands LAST (oldest-active...innermost).
        var active_index = active_count;
        {
            var active = self.runtime.execution.current_backtrace_frame;
            fill: while (active) |frame| {
                var index: usize = 0;
                while (active_index > 0) : (index += 1) {
                    const snapshot = frame.resolver(frame.data, index) orelse break;
                    if (snapshot.backtrace_barrier) break :fill;
                    active_index -= 1;
                    frames[active_index] = self.dupActiveBacktraceFrameFromSnapshot(snapshot);
                }
                if (active_index == 0) break;
                active = frame.previous;
            }
        }
        return frames;
    }

    pub fn freeBacktraceFrameSnapshot(self: *RealmContext, frames: []BacktraceFrame) void {
        if (frames.len != 0) self.runtime.freeNative(BacktraceFrame, frames);
    }

    /// `snapshotBacktraceFrames` into `buffer` when the walk fits, in one
    /// resolver pass and without an allocation; a deeper stack falls back to
    /// the counted, allocated snapshot. Same order (innermost last). Release
    /// with `freeBufferedBacktraceFrameSnapshot`.
    pub fn snapshotBacktraceFramesBuffered(self: *RealmContext, buffer: []BacktraceFrame, max_frames: usize) ![]BacktraceFrame {
        var count: usize = 0;
        var active = self.runtime.execution.current_backtrace_frame;
        walk: while (active) |frame| : (active = frame.previous) {
            var index: usize = 0;
            while (count < max_frames) : (index += 1) {
                const snapshot = frame.resolver(frame.data, index) orelse break;
                if (snapshot.backtrace_barrier) break :walk;
                if (count == buffer.len) return self.snapshotBacktraceFrames(max_frames);
                buffer[count] = self.dupActiveBacktraceFrameFromSnapshot(snapshot);
                count += 1;
            }
            if (count == max_frames) break;
        }
        std.mem.reverse(BacktraceFrame, buffer[0..count]);
        return buffer[0..count];
    }

    pub fn freeBufferedBacktraceFrameSnapshot(self: *RealmContext, buffer: []const BacktraceFrame, frames: []BacktraceFrame) void {
        if (frames.len != 0 and frames.ptr != buffer.ptr) self.freeBacktraceFrameSnapshot(frames);
    }

    fn dupActiveBacktraceFrameFromSnapshot(self: *RealmContext, snapshot: ActiveBacktraceSnapshot) BacktraceFrame {
        return .{
            .function_name = self.runtime.atoms.noteHolderStore(snapshot.function_name),
            .filename = self.runtime.atoms.noteHolderStore(snapshot.filename),
            .line_num = snapshot.line_num,
            .col_num = snapshot.col_num,
            .pc = snapshot.pc,
            .location_data = snapshot.location_data,
            .location_resolver = snapshot.location_resolver,
            .function_value = if (snapshot.function_value.is(.object)) snapshot.function_value else JSValue.undefinedValue(),
            .is_native = snapshot.is_native,
        };
    }

    /// The thrown exception if one is pending, otherwise the oldest
    /// unhandled rejection. Takes only the value it returns.
    pub fn takePendingException(self: *RealmContext) JSValue {
        if (self.hasException()) return self.takeException();
        return self.takeUnhandledRejection();
    }

    /// Bind and bootstrap this Realm explicitly; never select another empty Realm.
    pub fn installStandardGlobals(self: *RealmContext, global: *Object) errors.RuntimeError!void {
        const rt = self.runtime;
        rt.assertOwnerThread();
        if (!rt.ownsObject(global)) return error.InvalidBuiltinRegistry;
        if (self.global) |existing| {
            if (existing != global) return error.InvalidBuiltinRegistry;
        }
        if (rt.contexts.forGlobal(global, .include_constructing)) |owner| {
            if (owner != self) return error.InvalidBuiltinRegistry;
        }
        const adopted = self.global == null;
        self.global = global;
        self.runtime.gc.generationalBarrier(&self.header, global.gcHeader());
        errdefer if (adopted) {
            self.rollbackIntrinsicBootstrap();
            self.global = null;
        };
        global.promoteToGlobalObjectClass(rt);
        _ = global.ensureGlobalPayload(rt) catch |err| return @errorCast(err);
        engine_services.installStandardGlobals(self, global) catch |err| return @errorCast(err);
    }

    pub fn globalObject(self: *RealmContext) !*Object {
        if (self.global) |existing| return existing;
        return engine_services.materializeContextGlobal(self);
    }
};

/// Compatibility spelling for the core Realm object. `JSContext` remains
/// accepted by in-tree and embedding-facing APIs; it is exactly this type.
pub const JSContext = RealmContext;

/// One owning context reference, matching `JS_DupContext` / `JS_FreeContext`.
/// Runtime context-list membership is deliberately not represented here.
pub const RealmRef = extern struct {
    ptr: ?*RealmContext = null,

    comptime {
        std.debug.assert(@sizeOf(@This()) == @sizeOf(?*RealmContext));
    }

    pub fn takeOwned(ctx: *RealmContext) RealmRef {
        ctx.consumeHostApiRelease();
        return .{ .ptr = ctx };
    }

    /// Realm is tracer-owned: a RealmRef is a plain traced edge. The holder
    /// must be reachable from a root provider or a traced parent (see
    /// gc-invariants.md, "Realm holders").
    pub fn retain(ctx: *RealmContext) RealmRef {
        return .{ .ptr = ctx };
    }

    pub fn borrow(self: RealmRef) ?*RealmContext {
        return self.ptr;
    }

    pub fn deinit(self: *RealmRef) void {
        self.ptr = null;
    }
};

test "auto-init records keep their addresses across blocks and are freed with the realm" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const realm = try RealmContext.create(rt, .{});
    defer realm.destroy();
    const records = &realm.auto_init.records;
    const before = rt.allocation_diagnostics.allocated_bytes;
    const first = try records.add(rt, property.AutoInitSlot.initPrototype(&realm.header));
    // A run larger than a block gets a block of its own; the earlier record
    // does not move, and later single records fill the newest block.
    const run = try records.reserve(rt, 200);
    try std.testing.expectEqual(@as(usize, 200), run.len);
    for (run) |*record| record.* = property.AutoInitSlot.initPrototype(&realm.header);
    const second = try records.add(rt, property.AutoInitSlot.initPrototype(&realm.header));
    try std.testing.expect(@intFromPtr(second) != @intFromPtr(first));
    try std.testing.expectEqual(&realm.header, first.realm_and_id.realmHeader().?);
    try std.testing.expectEqual(property.AutoInitId.prototype, run[199].realm_and_id.id());
    try std.testing.expect(rt.allocation_diagnostics.allocated_bytes > before);
    // The record every function's lazy `prototype` slot shares.
    try std.testing.expectEqual(&realm.header, realm.auto_init.prototype.realm_and_id.realmHeader().?);
    try std.testing.expectEqual(property.AutoInitId.prototype, realm.auto_init.prototype.realm_and_id.id());
}
