//! Out-of-line object payload representations and their ownership teardown.

const atom = @import("atom.zig");
const gc_visit = @import("gc_visit.zig");
const class = @import("class.zig");
const context_mod = @import("context.zig");
const gc = @import("gc.zig");
const host_function = @import("host_function.zig");
const native_entry = @import("native_entry.zig");
const property = @import("property.zig");
const runtime_mod = @import("../runtime.zig");
const string = @import("string.zig");
const var_ref_mod = @import("var_ref.zig");
const Object = @import("object.zig").Object;
const JSRuntime = runtime_mod.JSRuntime;
const JSValue = @import("value.zig").JSValue;
const FunctionBytecode = @import("../bytecode.zig").function_bytecode.FunctionBytecode;
const std = @import("std");
const gc_weak = @import("gc_weak.zig");
const typed_array_names = @import("typed_array_names.zig");
const builtin = @import("builtin");

// Payload entry records and shared ownership helpers.
pub const collection_no_entry: usize = std.math.maxInt(usize);

pub const CollectionEntry = struct {
    key: JSValue,
    value: JSValue,
    active: bool = true,
    hash: u64 = 0,
    hash_next: usize = collection_no_entry,
};

pub const WeakCollectionEntry = struct {
    key_identity: usize,
    value: JSValue,
    hash: u64 = 0,
    hash_next: usize = collection_no_entry,

    pub fn destroy(self: WeakCollectionEntry, rt: *JSRuntime) void {
        gc_weak.release(rt, self.key_identity);
    }
};

pub const FinalizationRegistryCellState = enum(u8) {
    active,
    pending_enqueue,
    queued,
    /// Unregistered or cleaned up: already destroyed, awaiting compaction.
    removed,
};

pub const FinalizationRegistryCell = struct {
    target_identity: ?usize = null,
    held_value: JSValue = JSValue.undefinedValue(),
    unregister_token_identity: ?usize = null,
    state: FinalizationRegistryCellState = .active,
    /// Names the cell to its cleanup job: a queued cell stays in `cells`
    /// (its target identity released) until the job takes it, so
    /// `unregister` can still remove it and cancel the callback (§9.13).
    id: u32 = 0,

    pub fn isActive(self: FinalizationRegistryCell) bool {
        return self.state == .active;
    }

    pub fn isPending(self: FinalizationRegistryCell) bool {
        return self.state == .pending_enqueue;
    }

    pub fn keepsHeldValuesAlive(self: FinalizationRegistryCell) bool {
        return self.state == .active or self.state == .pending_enqueue;
    }

    pub fn destroy(self: FinalizationRegistryCell, rt: *JSRuntime) void {
        if (self.target_identity) |identity| gc_weak.release(rt, identity);
        if (self.unregister_token_identity) |identity| gc_weak.release(rt, identity);
        // Active/pending cells still own the job-queue reservation taken at
        // register. Queued cells already consumed it via enqueueReserved.
        // Runtime teardown destroys the queue before leftover objects.
        if (self.keepsHeldValuesAlive() and rt.job_queue.capacity != 0) {
            rt.job_queue.releaseReservedEntries(1);
        }
    }
};

/// Close and release the frame-owned references in an open-var-ref window.
/// The window itself belongs to the surrounding frame slab.
pub fn closeOpenVarRefCellSlots(rt: *JSRuntime, slots: []?*var_ref_mod.VarRef) void {
    for (slots) |*slot| {
        const cell = slot.* orelse continue;
        slot.* = null;
        cell.close(rt);
    }
}

pub fn destroyValueSliceWithCapacity(rt: *JSRuntime, slot: *[]JSValue, capacity: *usize) void {
    const values = slot.*;
    const old_capacity = capacity.*;
    slot.* = &.{};
    capacity.* = 0;
    if (old_capacity != 0) {
        rt.freeNative(JSValue, values.ptr[0..old_capacity]);
    } else if (values.len != 0) {
        rt.freeNative(JSValue, values);
    }
}

pub const DataPropertyLookup = struct {
    index: usize,
    value: JSValue,
};

/// Internal Promise reaction state. Unlike OrdinaryPayload this carries only
/// the four slots used by pending subscribers and reaction jobs. The Object
/// owns this tracer-managed cell; no native resource or finalizer is needed.
pub const IntrinsicPromiseReaction = struct {
    target: JSValue, // gc-slot: heap; Object.setPromiseReactionIntrinsicCapability barriers the target.
    self_error_global: JSValue, // gc-slot: heap; the same bulk setter barriers the realm global.
};

pub const PromiseReactionCapability = union(enum) {
    external: struct { resolve: ?JSValue = null, reject: ?JSValue = null },
    intrinsic: IntrinsicPromiseReaction,

    pub const gc_edges: gc_visit.Edges = .{ .manual = &.{ "external", "intrinsic" } };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *PromiseReactionCapability, visitor: anytype) !void {
        switch (self.*) {
            .external => |*external| {
                try gc_visit.optionalValue(visitor, &external.resolve);
                try gc_visit.optionalValue(visitor, &external.reject);
            },
            .intrinsic => |*intrinsic| {
                try gc_visit.value(visitor, &intrinsic.target);
                try gc_visit.value(visitor, &intrinsic.self_error_global);
            },
        }
    }
};

pub const PromiseReactionRecordPayload = struct {
    on_fulfilled: ?JSValue = null, // gc-slot: heap; Object.setPromiseReactionOnFulfilled uses setOptionalValueSlot.
    on_rejected: ?JSValue = null, // gc-slot: heap; Object.setPromiseReactionOnRejected uses setOptionalValueSlot.
    capability: PromiseReactionCapability = .{ .external = .{} },

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "on_fulfilled", "on_rejected" },
        .nested = &.{"capability"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *PromiseReactionRecordPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

/// A CallSite object's frame record (`Error.prepareStackTrace` sites). Its own
/// small cell: the five fields are all a site carries, where the general
/// `OrdinaryPayload` costs every frame of every captured stack 256 bytes.
pub const CallSitePayload = struct {
    file: ?JSValue = null, // gc-slot: heap; Object.setCallSiteMetadata barriers the owner.
    function: ?JSValue = null, // gc-slot: heap; Object.setCallSiteMetadata barriers the owner.
    line: i32 = 1,
    column: i32 = 1,
    is_native: bool = false,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "file", "function" },
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *CallSitePayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

/// An Error's captured stack (`Error.captureStackTrace` / construction): the
/// formatted string or the unformatted CallSite array. Its own small cell for
/// the same reason as `CallSitePayload`.
pub const ErrorStackPayload = struct {
    stack: ?JSValue = null, // gc-slot: heap; Object.setErrorStack barriers the owner.
    sites: ?JSValue = null, // gc-slot: heap; Object.setErrorStackSites barriers the owner.
    site_count: usize = 0,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "stack", "sites" },
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *ErrorStackPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const OrdinaryPayload = struct {
    callsite_file: ?JSValue = null,
    callsite_function: ?JSValue = null,
    promise_reaction_on_fulfilled: ?JSValue = null,
    promise_reaction_on_rejected: ?JSValue = null,
    promise_reaction_capability: PromiseReactionCapability = .{ .external = .{} },
    promise_capability_resolve: ?JSValue = null,
    promise_capability_reject: ?JSValue = null,
    promise_combinator_resolve: ?JSValue = null,
    promise_combinator_reject: ?JSValue = null,
    promise_combinator_values: ?JSValue = null,
    promise_combinator_keys: ?JSValue = null,
    error_stack: ?JSValue = null,
    error_stack_sites: ?JSValue = null,
    error_stack_site_count: usize = 0,
    callsite_line: i32 = 1,
    callsite_column: i32 = 1,
    is_callsite: bool = false,
    callsite_is_native: bool = false,
    promise_combinator_remaining: i32 = 0,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{
            "callsite_file",
            "callsite_function",
            "promise_reaction_on_fulfilled",
            "promise_reaction_on_rejected",
            "promise_capability_resolve",
            "promise_capability_reject",
            "promise_combinator_resolve",
            "promise_combinator_reject",
            "promise_combinator_values",
            "promise_combinator_keys",
            "error_stack",
            "error_stack_sites",
        },
        .nested = &.{"promise_reaction_capability"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *OrdinaryPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const IteratorPayload = struct {
    target: ?JSValue = null,
    data: ?JSValue = null,
    next: ?JSValue = null,
    callback: ?JSValue = null,
    inner_next: ?JSValue = null,
    zip_nexts: ?JSValue = null,
    zip_pads: ?JSValue = null,
    zip_keys: ?JSValue = null,
    /// The for-in key snapshot. A short one points into `inline_atom_keys`,
    /// so the iterator owes no destructor; a longer one is a native slice.
    atom_keys: []atom.Atom = &.{},
    inline_atom_keys: [inline_atom_key_capacity]atom.Atom = undefined,
    index: usize = 0,
    length: u32 = 0,
    zip_alive: usize = 0,
    kind: u8 = 0,
    zip_mode: u8 = 0,
    helper_state: u8 = 0,
    executing: bool = false,
    /// Set while this Map/Set iterator holds a cursor on `target`'s entry
    /// array. Taken on the first advance and dropped on exhaustion or
    /// finalization, mirroring qjs's `it->cur_record` reference: an iterator
    /// that has not stepped yet holds no record (js_map_iterator_next
    /// quickjs.c only refs once it has picked one), so it must not pin
    /// anything either.
    collection_cursor_held: bool = false,

    pub const inline_atom_key_capacity = 8;

    pub fn atomKeysAreInline(self: *const IteratorPayload, keys: []const atom.Atom) bool {
        return keys.len != 0 and keys.ptr == &self.inline_atom_keys;
    }

    pub fn destroy(self: *IteratorPayload, rt: *JSRuntime) void {
        const atom_keys = self.atom_keys;
        self.atom_keys = &.{};
        if (atom_keys.len != 0 and !self.atomKeysAreInline(atom_keys)) rt.freeNative(atom.Atom, atom_keys);
    }

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "target", "data", "next", "callback", "inner_next", "zip_nexts", "zip_pads", "zip_keys" },
        // `inline_atom_keys` is reached through `atom_keys` when in use.
        .manual = &.{ "atom_keys", "inline_atom_keys" },
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *IteratorPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
        // TGC S3 §2.2 edge F: `atom_keys` is a real holder of atom ids (a
        // for-in / ownKeys snapshot parked on the iterator), so the tracer
        // needs the edge even though the cycle graph has nothing to see.
        for (self.atom_keys) |atom_id| try gc_visit.atom(visitor, atom_id);
    }
};

/// Per-payload node in the runtime's weak-holder list. The links point to the
/// owning Object rather than to another node, so traversal does not need a
/// payload-kind cast. `borrowed_holder_index` is the independent O(1) index
/// into Runtime.property_tables.borrowed_holders; keeping both pieces here matches
/// QuickJS's payload-resident JSWeakRefHeader without growing JSObject.
pub const WeakReferenceHolderLink = struct {
    previous: ?*Object = null,
    next: ?*Object = null,
    borrowed_holder_index: u32 = 0,
    registered: bool = false,
};

pub const CollectionPayload = struct {
    entries: std.ArrayListUnmanaged(CollectionEntry) = .empty,
    bucket_heads: []usize = &.{},
    active_count: usize = 0,
    /// Number of cursors currently parked inside `entries`: live Map/Set
    /// iterators plus in-flight native scans (forEach, the Set-composition
    /// helpers). This is the zjs form of the per-record `ref_count` an
    /// enumerator takes in qjs (`JSMapRecord.ref_count`, quickjs.c;
    /// `mr->ref_count++` in js_map_iterator_next quickjs.c and
    /// js_map_forEach quickjs.c): a qjs cursor is a record pointer, so it
    /// pins one record, while a zjs cursor is an entry index, so it pins the
    /// whole array layout. Nonzero => deletions keep tombstones exactly like a
    /// qjs zombie record (`mr->empty = TRUE`, quickjs.c); zero => the
    /// tombstones can be compacted away, which is what
    /// `map_delete_record_internal` does when `--ref_count == 0`.
    live_cursors: usize = 0,
    /// Parked Map/Set iterator cursors (a subset of the pins above). They
    /// hold logical positions, `entries_base` + physical index, so a run of
    /// tombstones at the front can be trimmed under them: every trimmed slot
    /// was already deleted, which an iterator skips anyway.
    iterator_cursors: usize = 0,
    /// Logical position of the physical entry 0.
    entries_base: usize = 0,
    /// Physical index of the first live entry, or the entry count when none
    /// is live: the leading tombstone run a trim can drop.
    leading_tombstones: usize = 0,
    /// Set when tracing relocated a strong key. Object keys hash by address,
    /// so their stored hashes and bucket chains are stale until the next
    /// lookup relinks the index. Rollback restoring the old addresses only
    /// makes that relink a no-op.
    index_stale: bool = false,
    /// How many leading `weak_entries` are settled: present when the last
    /// completed minor swept this holder and not written since. A completed
    /// minor promotes every survivor, so a settled entry has an old key and
    /// an old value and a minor has nothing to resolve or drop in it -- it
    /// walks only `weak_entries[weak_settled_len..]`.
    ///
    /// Appends land past the prefix and so are unsettled by construction;
    /// every other writer (a WeakMap value replaced in place, a removal that
    /// moves the last entry into a hole, a compaction) lowers the prefix to
    /// cover what it touched. Only the minor's weak sweep raises it.
    weak_settled_len: u32 = 0,
    weak_entries: std.ArrayListUnmanaged(WeakCollectionEntry) = .empty,
    weak_holder_link: WeakReferenceHolderLink = .{},

    /// `weak_holder_link` is deliberately left alone: the payload may still
    /// sit in the runtime's weak-holder list, which unlinks it separately.
    pub fn destroy(self: *CollectionPayload, rt: *JSRuntime) void {
        self.entries.deinit(rt.nativeAllocator());
        const old_bucket_heads = self.bucket_heads;
        self.bucket_heads = &.{};
        self.active_count = 0;
        if (old_bucket_heads.len != 0) rt.freeNative(usize, old_bucket_heads);
        for (self.weak_entries.items) |entry| gc_weak.release(rt, entry.key_identity);
        self.weak_entries.deinit(rt.nativeAllocator());
    }

    pub const gc_edges: gc_visit.Edges = .{
        .manual = &.{ "entries", "weak_entries" },
        .weak = &.{"weak_holder_link"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *CollectionPayload, visitor: anytype) !void {
        for (self.entries.items) |*entry| {
            const key_bits = entry.key.bits;
            try gc_visit.value(visitor, &entry.key);
            if (entry.key.bits != key_bits) self.index_stale = true;
            try gc_visit.value(visitor, &entry.value);
        }
        for (self.weak_entries.items) |*entry| {
            try gc_visit.weakCollectionEntry(visitor, entry);
        }
    }
};

pub const SharedBufferStore = struct {
    ref_count: std.atomic.Value(usize) = .init(1),
    bytes: []u8 = &.{},
    external_memory: gc.ExternalMemoryToken = .{},
    external_deinit: ?ExternalByteStorageDeinit = null,
    external_context: ?*anyopaque = null,

    pub fn create(rt: *JSRuntime, byte_length: usize) !*SharedBufferStore {
        const allocator = std.heap.page_allocator;
        const store = try allocator.create(SharedBufferStore);
        errdefer allocator.destroy(store);
        // Raw page mappings: the OS zero-fills them, and `Allocator.alloc`'s
        // safety-build poison write would commit every page of a growable
        // buffer's maxByteLength reservation up front.
        const bytes: []u8 = if (byte_length == 0) &.{} else (allocator.rawAlloc(byte_length, .of(u8), @returnAddress()) orelse return error.OutOfMemory)[0..byte_length];
        errdefer if (bytes.len != 0) allocator.rawFree(bytes, .of(u8), @returnAddress());
        var external_memory = try rt.gc.reportExternalAlloc(byte_length);
        errdefer external_memory.release();
        store.* = .{
            .ref_count = .init(1),
            .bytes = bytes,
            .external_memory = external_memory,
        };
        return store;
    }

    pub fn createExternal(
        rt: *JSRuntime,
        bytes: []u8,
        deinit_fn: ExternalByteStorageDeinit,
        context: ?*anyopaque,
    ) !*SharedBufferStore {
        const allocator = std.heap.page_allocator;
        const store = try allocator.create(SharedBufferStore);
        errdefer allocator.destroy(store);
        var external_memory = try rt.gc.reportExternalAlloc(bytes.len);
        errdefer external_memory.release();
        store.* = .{
            .ref_count = .init(1),
            .bytes = bytes,
            .external_memory = external_memory,
            .external_deinit = deinit_fn,
            .external_context = context,
        };
        return store;
    }

    pub fn retain(self: *SharedBufferStore) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SharedBufferStore) void {
        if (self.ref_count.fetchSub(1, .acq_rel) != 1) return;
        const allocator = std.heap.page_allocator;
        const bytes = self.bytes;
        const external_deinit = self.external_deinit;
        const external_context = self.external_context;
        self.external_memory.release();
        self.bytes = &.{};
        self.external_deinit = null;
        self.external_context = null;
        if (external_deinit) |deinit_fn| {
            deinit_fn(external_context, bytes);
        } else if (bytes.len != 0) {
            allocator.rawFree(bytes, .of(u8), @returnAddress());
        }
        allocator.destroy(self);
    }
};

pub const ExternalByteStorageDeinit = *const fn (context: ?*anyopaque, bytes: []u8) void;

pub const BufferPayload = struct {
    pub const inline_storage_capacity: usize = 128;

    bytes: []u8 = &.{},
    inline_bytes: [inline_storage_capacity]u8 = undefined,
    inline_length: u8 = 0,
    shared_store: ?*SharedBufferStore = null,
    external_memory: gc.ExternalMemoryToken = .{},
    external_deinit: ?ExternalByteStorageDeinit = null,
    external_context: ?*anyopaque = null,
    detached: bool = false,
    max_byte_length: ?usize = null,
    first_view: ?*TypedArrayPayload = null,

    pub fn destroy(self: *BufferPayload, rt: *JSRuntime) void {
        // QuickJS's ArrayBuffer finalizer can run before the TypedArray /
        // DataView finalizers during cycle removal. Sever every weak view link
        // first so a later view finalizer never dereferences this payload.
        self.unlinkAllViews();
        self.releaseStorage(rt);
    }

    /// Byte storage is external or inline memory and views hold the buffer,
    /// not the reverse: the payload has no collector edges.
    pub const gc_edges: gc_visit.Edges = .{};

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *const BufferPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }

    pub fn releaseStorage(self: *BufferPayload, rt: *JSRuntime) void {
        // Any release may invalidate or move the data pointer. Clear cached
        // view state before the old storage is returned to its owner; install
        // paths republish the new state after committing the replacement.
        self.invalidateViews();
        if (self.shared_store) |store| {
            store.release();
        } else if (self.external_deinit) |deinit| {
            self.external_memory.release();
            deinit(self.external_context, self.bytes);
        } else if (self.inline_length != 0) {
            rt.gc.reportExternalFreeUntracked(self.inline_length);
            self.inline_length = 0;
        } else {
            self.external_memory.release();
            if (self.bytes.len != 0) rt.freeNative(u8, self.bytes);
        }
        self.bytes = &.{};
        self.shared_store = null;
        self.external_memory = .{};
        self.external_deinit = null;
        self.external_context = null;
    }

    pub fn attachView(self: *BufferPayload, view: *TypedArrayPayload) void {
        std.debug.assert(view.backing_payload == null);
        std.debug.assert(view.buffer_prev == null);
        std.debug.assert(view.buffer_next == null);

        view.backing_payload = self;
        view.buffer_next = self.first_view;
        if (self.first_view) |first| first.buffer_prev = view;
        self.first_view = view;
        view.updateLiveState(self);
    }

    pub fn detachView(self: *BufferPayload, view: *TypedArrayPayload) void {
        if (view.backing_payload != self) {
            std.debug.assert(view.backing_payload == null);
            return;
        }

        const previous = view.buffer_prev;
        const next = view.buffer_next;
        if (previous) |prev| {
            prev.buffer_next = next;
        } else {
            std.debug.assert(self.first_view == view);
            self.first_view = next;
        }
        if (next) |following| following.buffer_prev = previous;

        view.backing_payload = null;
        view.buffer_prev = null;
        view.buffer_next = null;
        view.clearLiveState();
    }

    pub fn invalidateViews(self: *BufferPayload) void {
        var current = self.first_view;
        while (current) |view| : (current = view.buffer_next) {
            view.clearLiveState();
        }
    }

    pub fn updateViews(self: *BufferPayload) void {
        var current = self.first_view;
        while (current) |view| : (current = view.buffer_next) {
            view.updateLiveState(self);
        }
    }

    fn unlinkAllViews(self: *BufferPayload) void {
        while (self.first_view) |view| self.detachView(view);
    }
};

pub const TypedArrayPayload = struct {
    buffer: ?JSValue = null,
    byte_offset: usize = 0,
    element_size: u32 = 0,
    fixed_length: ?u32 = null,
    kind: typed_array_names.Kind = .none,
    live_length: u32 = 0,
    data: ?[*]u8 = null,
    backing_payload: ?*BufferPayload = null,
    buffer_prev: ?*TypedArrayPayload = null,
    buffer_next: ?*TypedArrayPayload = null,

    /// Unlink from the buffer's view list; the buffer value itself is a
    /// tracer edge and needs no release.
    pub fn destroy(self: *TypedArrayPayload) void {
        if (self.backing_payload) |backing| backing.detachView(self);
        self.buffer = null;
    }

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{"buffer"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *TypedArrayPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }

    fn clearLiveState(self: *TypedArrayPayload) void {
        self.live_length = 0;
        self.data = null;
    }

    fn updateLiveState(self: *TypedArrayPayload, backing: *BufferPayload) void {
        self.clearLiveState();
        if (backing.detached) return;

        const offset = self.byte_offset;
        const storage = backing.bytes;
        if (offset > storage.len) return;
        const remaining = storage.len - offset;

        // DataView is byte-addressed (`element_size == 0`). QuickJS updates a
        // length-tracking DataView's byte length from the ArrayBuffer list; the
        // fixed-length form stays live only while its complete range fits.
        if (self.element_size == 0) {
            const tracks_buffer = self.kind == .data_view_length_tracking and backing.max_byte_length != null;
            const live: usize = if (!tracks_buffer) blk: {
                const fixed = self.fixed_length orelse return;
                if (@as(usize, fixed) > remaining) return;
                break :blk fixed;
            } else blk: {
                // qjs requires offset < byte_length for a tracking DataView to
                // have a non-zero live range.
                if (offset == storage.len) return;
                break :blk remaining;
            };
            self.live_length = std.math.cast(u32, live) orelse return;
            self.data = storage.ptr + offset;
            return;
        }

        const width: usize = self.element_size;
        if (self.fixed_length) |fixed| {
            const byte_length = std.math.mul(usize, fixed, width) catch return;
            if (byte_length > remaining) return;
            self.live_length = fixed;
            self.data = storage.ptr + offset;
            return;
        }

        // QuickJS only publishes a pointer for a length-tracking TypedArray
        // when at least one complete element remains. Partial trailing bytes
        // are not addressable.
        if (remaining < width) return;
        self.live_length = std.math.cast(u32, @divTrunc(remaining, width)) orelse return;
        self.data = storage.ptr + offset;
    }
};

pub const RegExpPayload = extern struct {
    /// QuickJS stores these two owned `JSString *` fields directly in
    /// `JSObject.u.regexp`. Keeping the zjs
    /// representation pointer-only lets the standard RegExp class use the
    /// object's existing union instead of a second payload allocation.
    source: ?*string.String = null,
    compiled_bytecode: ?*string.String = null,

    /// Source and compiled bytecode are tracer-owned string child edges.
    pub const gc_edges: gc_visit.Edges = .{ .manual = &.{ "source", "compiled_bytecode" } };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *RegExpPayload, visitor: anytype) !void {
        try gc_visit.stringBody(visitor, &self.source);
        try gc_visit.stringBody(visitor, &self.compiled_bytecode);
    }

    comptime {
        std.debug.assert(@sizeOf(@This()) == 2 * @sizeOf(?*string.String));
    }
};

/// Cold Function.prototype.bind payload.
pub const BoundFunctionPayload = struct {
    target: ?JSValue = null,
    this_value: ?JSValue = null,
    args: []JSValue = &.{},

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{ "target", "this_value" }, .manual = &.{"args"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *BoundFunctionPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
        // The argument array is fixed at creation, so a non-empty slice IS the
        // cell (there is no over-allocated capacity to distinguish).
        if (self.args.len != 0)
            try gc_visit.storageCell(visitor, .{ .slot = @ptrCast(&self.args.ptr) });
        for (self.args) |*stored| try gc_visit.value(visitor, stored);
    }
};

pub const ProxyPayload = struct {
    target: ?JSValue = null,
    handler: ?JSValue = null,
    /// ProxyCreate (§10.5.14) gives the proxy [[Call]] / [[Construct]] exactly
    /// when its target has them; fixed at creation, kept after revocation.
    is_callable: bool = false,
    is_constructor: bool = false,

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{ "target", "handler" } };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *ProxyPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const ArgumentsPayload = struct {
    var_refs: []JSValue = &.{},

    pub const gc_edges: gc_visit.Edges = .{ .manual = &.{"var_refs"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *ArgumentsPayload, visitor: anytype) !void {
        if (self.var_refs.len != 0)
            try gc_visit.storageCell(visitor, .{ .slot = @ptrCast(&self.var_refs.ptr) });
        for (self.var_refs) |*stored| try gc_visit.value(visitor, stored);
    }
};

pub const ObjectDataPayload = struct {
    data: ?JSValue = null,

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{"data"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *ObjectDataPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const WeakRefPayload = struct {
    weak_target_identity: ?usize = null,
    weak_holder_link: WeakReferenceHolderLink = .{},

    pub fn destroy(self: *WeakRefPayload, rt: *JSRuntime) void {
        gc_weak.clearSlot(rt, &self.weak_target_identity);
    }

    /// Weak identities are not strong cycle-GC edges.
    pub const gc_edges: gc_visit.Edges = .{ .weak = &.{"weak_holder_link"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *const WeakRefPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const VarRefPayload = struct {
    value: ?JSValue = null,
    is_const: bool = false,
    is_function_name: bool = false,
    is_deletable: bool = false,

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{"value"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *VarRefPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const FinalizationRegistryPayload = struct {
    cleanup_callback: ?JSValue = null,
    cells: std.ArrayListUnmanaged(FinalizationRegistryCell) = .empty,
    /// QuickJS `JSFinalizationRegistryData.realm`: the registry, not its
    /// callback, selects the Realm used to enqueue and begin the cleanup job.
    /// The callback's own callable carrier may subsequently switch execution
    /// to a different Realm when the job invokes it.
    realm: context_mod.RealmRef = .{},
    weak_holder_link: WeakReferenceHolderLink = .{},
    next_cell_id: u32 = 0,
    /// Unregister token identity -> the id of a cell registered with it, so
    /// `unregister` need not scan. A token shared by several cells falls back
    /// to a scan. An entry may outlive its cell; it goes when the token dies.
    token_cells: std.AutoHashMapUnmanaged(usize, TokenCell) = .empty,
    token_cell_removals: usize = 0,
    /// `.removed` cells not yet compacted out of `cells`.
    removed_cells: usize = 0,

    pub const TokenCell = struct {
        id: u32,
        shared: bool = false,
    };

    pub fn destroy(self: *FinalizationRegistryPayload, rt: *JSRuntime) void {
        self.realm.deinit();
        for (self.cells.items) |entry| entry.destroy(rt);
        self.cells.deinit(rt.nativeAllocator());
        self.token_cells.deinit(rt.nativeAllocator());
        self.* = .{};
    }

    /// Cells are appended in id order and every removal keeps that order, so
    /// a cell is found by binary search on its id relative to the first
    /// cell's (ids wrap).
    pub fn findCell(self: *const FinalizationRegistryPayload, id: u32) ?usize {
        const cells = self.cells.items;
        if (cells.len == 0) return null;
        const base = cells[0].id;
        const target = id -% base;
        var low: usize = 0;
        var high = cells.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (cells[mid].id -% base < target) low = mid + 1 else high = mid;
        }
        if (low < cells.len and cells[low].id == id) return low;
        return null;
    }

    /// Destroy the cell at `index`, leaving a tombstone. Allocation-free.
    pub fn removeCellAt(self: *FinalizationRegistryPayload, rt: *JSRuntime, index: usize) void {
        const cell = &self.cells.items[index];
        std.debug.assert(cell.state != .removed);
        cell.destroy(rt);
        cell.* = .{ .state = .removed, .id = cell.id };
        self.removed_cells += 1;
        const len = self.cells.items.len;
        if (self.removed_cells == len or (self.removed_cells >= 32 and self.removed_cells * 2 >= len)) {
            self.compactRemovedCells();
        }
    }

    /// Drop every tombstone, preserving order.
    pub fn compactRemovedCells(self: *FinalizationRegistryPayload) void {
        var write_index: usize = 0;
        for (self.cells.items) |cell| {
            if (cell.state == .removed) continue;
            self.cells.items[write_index] = cell;
            write_index += 1;
        }
        self.cells.shrinkRetainingCapacity(write_index);
        self.removed_cells = 0;
    }

    /// Record that the cell `id` was registered with `token`.
    pub fn indexTokenCell(self: *FinalizationRegistryPayload, rt: *JSRuntime, token: usize, id: u32) !void {
        const entry = try self.token_cells.getOrPut(rt.nativeAllocator(), token);
        if (entry.found_existing and !entry.value_ptr.shared and self.liveTokenCell(token, entry.value_ptr.id) != null) {
            entry.value_ptr.shared = true;
            return;
        }
        if (!entry.found_existing or !entry.value_ptr.shared) entry.value_ptr.* = .{ .id = id };
    }

    /// The index of cell `id` if it is still registered with `token` and not
    /// yet removed.
    pub fn liveTokenCell(self: *const FinalizationRegistryPayload, token: usize, id: u32) ?usize {
        const index = self.findCell(id) orelse return null;
        const cell = self.cells.items[index];
        if (cell.state == .removed or cell.unregister_token_identity != token) return null;
        return index;
    }

    /// Forget `token`. Allocation-free; rehashes once removals have left
    /// enough tombstones, as a std hash map never regrows on its own.
    pub fn dropTokenCell(self: *FinalizationRegistryPayload, token: usize) ?TokenCell {
        const removed = self.token_cells.fetchRemove(token) orelse return null;
        self.token_cell_removals += 1;
        if (self.token_cell_removals * 4 >= self.token_cells.capacity()) {
            self.token_cell_removals = 0;
            if (self.token_cells.capacity() != 0) self.token_cells.rehash(std.hash_map.AutoContext(usize){});
        }
        return removed.value;
    }

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{"cleanup_callback"},
        .manual = &.{ "realm", "cells" },
        .weak = &.{"weak_holder_link"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *FinalizationRegistryPayload, visitor: anytype) !void {
        try gc_visit.realm(visitor, &self.realm.ptr);
        try gc_visit.traceDeclared(self, visitor);
        for (self.cells.items) |*entry| {
            try gc_visit.finalizationCell(visitor, entry);
        }
    }
};

pub const DisposableResourceKind = enum(u8) {
    use,
    adopt,
    defer_,
};

pub const DisposalHint = enum(u8) {
    sync,
    async,
};

pub const DisposableMethodKind = enum(u8) {
    direct,
    async_from_sync,
};

pub const DisposableResource = struct {
    value: JSValue = JSValue.undefinedValue(),
    method: JSValue = JSValue.undefinedValue(),
    kind: DisposableResourceKind = .defer_,
    hint: DisposalHint = .sync,
    method_kind: DisposableMethodKind = .direct,
};

pub const DisposableStackPayload = struct {
    resources: []DisposableResource = &.{},
    resource_capacity: usize = 0,
    disposed: bool = false,
    /// DisposeResources' hasAwaited, kept across the async continuation.
    async_dispose_has_awaited: bool = false,
    async_dispose_resolve: ?JSValue = null,
    async_dispose_reject: ?JSValue = null,
    async_dispose_error: ?JSValue = null,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "async_dispose_resolve", "async_dispose_reject", "async_dispose_error" },
        .manual = &.{"resources"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *DisposableStackPayload, visitor: anytype) !void {
        if (self.resource_capacity != 0)
            try gc_visit.storageCell(visitor, .{ .slot = @ptrCast(&self.resources.ptr) });
        for (self.resources) |*resource| {
            try gc_visit.value(visitor, &resource.value);
            try gc_visit.value(visitor, &resource.method);
        }
        try gc_visit.traceDeclared(self, visitor);
    }
};

/// State belonging to the global *object*, not to the realm. Intrinsics,
/// prototypes, eval, lexical state, random state, and initial Shapes are owned
/// by `RealmContext`.
pub const GlobalPayload = struct {
    // qjs JSGlobalObject.uninitialized_vars (quickjs.c js_global_object_get_-
    // uninitialized_var, 17069-17096): side table of shared UNINITIALIZED
    // var-ref cells for globals captured before any declaration exists. A later
    // global var/let/const declaration of the same name reuses the parked cell
    // (js_global_object_find_uninitialized_var, 17098-17123) so every earlier
    // capture aliases the new binding.
    uninitialized_vars: ?*Object = null,

    pub const gc_edges: gc_visit.Edges = .{ .strong = &.{"uninitialized_vars"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *GlobalPayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

/// Host-visible `$262.createRealm()` record.  Its one strong edge is explicit:
/// the record may escape the creating call, so it owns a `RealmRef` rather
/// than borrowing a context pointer.
pub const RealmRecordPayload = struct {
    realm: context_mod.RealmRef = .{},

    pub fn destroy(self: *RealmRecordPayload) void {
        self.realm.deinit();
        self.* = .{};
    }

    pub const gc_edges: gc_visit.Edges = .{ .manual = &.{"realm"} };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *RealmRecordPayload, visitor: anytype) !void {
        try gc_visit.realm(visitor, &self.realm.ptr);
    }
};

pub const PromisePayload = struct {
    result: ?JSValue = null,
    /// Live prefix of the subscriber list. qjs threads reaction records onto
    /// the promise with `list_add_tail`, so a pending
    /// promise absorbs N subscribers in O(N); `reactions_capacity` describes
    /// the backing allocation so the array adaptation grows amortized instead
    /// of reallocating at the exact length on every subscription.
    reactions: []JSValue = &.{},
    reactions_capacity: usize = 0,
    is_rejected: bool = false,
    /// This promise has a live entry in its realm's unhandled-rejection list.
    unhandled_tracked: bool = false,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{"result"},
        .manual = &.{"reactions"},
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *PromisePayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
        // `reactions_capacity != 0` is exactly "the slice names a cell": the
        // live prefix may be shorter than the allocation, and an empty list
        // holds the `&.{}` sentinel.
        if (self.reactions_capacity != 0)
            try gc_visit.storageCell(visitor, .{ .slot = @ptrCast(&self.reactions.ptr) });
        for (self.reactions) |*stored| try gc_visit.value(visitor, stored);
    }
};

pub const ArrayBuiltinMarker = property.ArrayBuiltinMarker;

pub const RegExpLegacyStatics = struct {
    input: ?JSValue = null,
    last_match: ?JSValue = null,
    last_paren: ?JSValue = null,
    left_context: ?JSValue = null,
    right_context: ?JSValue = null,
    captures: [9]?JSValue = @splat(null),
    /// Number of capture slots that can be populated by the current legacy
    /// snapshot. Updates clear only the union of the old and new live ranges
    /// instead of scanning all nine Annex-B slots after every match.
    capture_slot_count: u8 = 0,
    lazy_no_capture_match: bool = false,
    lazy_match_index: usize = 0,
    lazy_match_len: usize = 0,
    lazy_input_len: usize = 0,
};

/// Metadata few function objects carry: a source override, a realm global,
/// and the markers bootstrap stamps on a handful of intrinsics. Allocated on
/// first use; a bytecode function keeps it in its aux record.
pub const FunctionRarePayload = struct {
    source: ?JSValue = null,
    array_builtin_marker: ArrayBuiltinMarker = .none,
    array_iterator_next: bool = false,
    generator_next: bool = false,
    throw_type_error_intrinsic: bool = false,
    collection_method_owner_class: class.ClassId = class.invalid_class_id,
    realm_global: ?JSValue = null,

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "source", "realm_global" },
    };

    comptime {
        gc_visit.assertClassified(@This());
    }

    pub fn traceChildEdges(self: *FunctionRarePayload, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

/// What an internal callable closes over: the data of a QuickJS
/// `JSCFunctionDataRecord`. Every C_FUNCTION_DATA function has one, in the
/// same allocation as its payload (`FunctionPayloadWithCapture`). Its
/// `InternalCallableTag` fixes what the fields hold:
///
/// | tag                                   | first         | second    | third       | scalars                          |
/// | ------------------------------------- | ------------- | --------- | ----------- | -------------------------------- |
/// | `none` (the `Proxy.revocable` revoker) | proxy         |           |             |                                  |
/// | `promise_resolving`                   | promise       | state     |             | `flag` reject, `already_resolved` |
/// | `promise_capability_executor`         | capability    |           |             |                                  |
/// | `promise_combinator_element`          | state         |           |             | `index`, `mode`, `flag` called   |
/// | `promise_finally_callback`            | payload       | onFinally | constructor | `mode`                           |
/// | `async_from_sync_iterator_unwrap`     |               |           |             | `mode`                           |
/// | `async_from_sync_iterator_close_wrap` | sync iterator |           |             |                                  |
/// | `async_disposable_stack_continuation` | stack         |           |             | `flag` rejected                  |
///
/// A resolving pair shares one [[AlreadyResolved]]: `state` is the pair's
/// resolve function, and the flag lives in that function's record.
pub const FunctionCapture = struct {
    first: JSValue = absent,
    second: JSValue = absent,
    third: JSValue = absent,
    index: u32 = 0,
    mode: u8 = 0,
    flag: bool = false,
    already_resolved: bool = false,

    /// An empty value field. No JS value is the uninitialized marker, so a
    /// field holding it holds nothing.
    pub const absent: JSValue = JSValue.uninitialized();

    pub const Field = enum { first, second, third };

    pub inline fn slot(self: *FunctionCapture, comptime field: Field) *JSValue {
        return &@field(self, @tagName(field));
    }

    pub inline fn get(self: *const FunctionCapture, comptime field: Field) ?JSValue {
        const stored = @field(self, @tagName(field));
        return if (stored.is(.uninitialized)) null else stored;
    }

    pub const gc_edges: gc_visit.Edges = .{
        .strong = &.{ "first", "second", "third" },
    };

    comptime {
        gc_visit.assertClassified(@This());
        std.debug.assert(@sizeOf(FunctionCapture) == 32);
    }

    pub fn traceChildEdges(self: *FunctionCapture, visitor: anytype) !void {
        try gc_visit.traceDeclared(self, visitor);
    }
};

pub const FunctionPayload = struct {
    pub const NativeFields = extern struct {
        // qjs `u.cfunc.realm`: a true C_FUNCTION owns its construction realm.
        // C_FUNCTION_DATA and other caller-semantics payloads leave this empty;
        // bytecode functions instead own the shared realm through their FB.
        realm: context_mod.RealmRef = .{},
        // Memoized resolved internal-record handle, mirroring qjs
        // `p->u.cfunc.c_function`. The record is comptime rodata and cannot
        // dangle.
        call_cache: ?*const native_entry.NativeEntry = null,
        host_function_kind: i32 = 0,
        native_function_id: i32 = 0,
        native_dispatch_name: atom.Atom = atom.null_atom,
        typed_array_element_size: u32 = 0,
        typed_array_kind: typed_array_names.Kind = .none,
        constructor_kind: host_function.NativeConstructorKind = .none,
    };

    // Bytecode functions use Object.u.bytecode_function directly, so this
    // out-of-line extension is native-only.
    native: NativeFields = .{},
    rare: ?*FunctionRarePayload = null,
    /// Dense-index cache for the runtime's borrowed-reference-holder registry.
    /// Stored as a little-endian 24-bit index+1 so zero is the uncached
    /// sentinel. Registries beyond 16M entries fall back to generic lookup.
    borrowed_holder_index_lo: u8 = 0,
    borrowed_holder_index_mid: u8 = 0,
    borrowed_holder_index_hi: u8 = 0,
    /// Which internal callable this is; `.none` for an ordinary native
    /// function. Dispatch reads it on every call of an internal callback.
    internal_callable_tag: host_function.InternalCallableTag = .none,
    /// The allocation is a `FunctionPayloadWithCapture`, and is released as
    /// that type.
    has_capture: bool = false,

    pub inline fn capture(self: *FunctionPayload) ?*FunctionCapture {
        if (!self.has_capture) return null;
        const combined: *FunctionPayloadWithCapture = @fieldParentPtr("base", self);
        return &combined.capture;
    }

    pub inline fn captureConst(self: *const FunctionPayload) ?*const FunctionCapture {
        if (!self.has_capture) return null;
        const combined: *const FunctionPayloadWithCapture = @fieldParentPtr("base", self);
        return &combined.capture;
    }

    fn destroyRare(self: *FunctionPayload, rt: *JSRuntime) void {
        if (self.rare) |rare| {
            self.rare = null;
            rt.destroyNative(FunctionRarePayload, rare);
        }
    }

    /// Release the payload allocation itself, as the type it was created as.
    pub fn free(self: *FunctionPayload, rt: *JSRuntime) void {
        if (self.has_capture) {
            const combined: *FunctionPayloadWithCapture = @fieldParentPtr("base", self);
            rt.destroyNative(FunctionPayloadWithCapture, combined);
        } else {
            rt.destroyNative(FunctionPayload, self);
        }
    }

    pub fn destroyNative(self: *FunctionPayload, rt: *JSRuntime) void {
        const fields = &self.native;
        fields.realm.deinit();
        fields.native_dispatch_name = atom.null_atom;
        self.destroyRare(rt);
    }

    pub fn traceNativeRealm(self: *FunctionPayload, visitor: anytype) !void {
        try gc_visit.realm(visitor, &self.native.realm.ptr);
        try gc_visit.atom(visitor, self.native.native_dispatch_name);
    }

    comptime {
        std.debug.assert(@sizeOf(NativeFields) == 40);
        std.debug.assert(@sizeOf(FunctionPayload) == 56);
    }
};

/// A C_FUNCTION_DATA payload: the native function record and what the
/// callable closes over, in one allocation (QuickJS allocates the object and
/// its `JSCFunctionDataRecord` the same way). 88 bytes; the general rare
/// record these functions used to carry was 216 on its own.
pub const FunctionPayloadWithCapture = struct {
    base: FunctionPayload = .{},
    capture: FunctionCapture = .{},

    comptime {
        std.debug.assert(@sizeOf(FunctionPayloadWithCapture) == 88);
    }
};

/// Cold per-closure extension for zjs-only function metadata. The hot qjs
/// `u.func.home_object` word stores a direct Object pointer when this extension
/// is absent; its low tag bit points here only when a bytecode function needs
/// rare per-closure state in addition to its optional home object.
pub const BytecodeFunctionAux = struct {
    home_object: ?*Object = null,
    rare: FunctionRarePayload = .{},
};

/// Exact qjs `JSObject.u.func` three-word arm.
pub const BytecodeFunctionStorage = extern struct {
    function_bytecode: ?*FunctionBytecode = null,
    // A non-null dangling pointer represents the empty capture array. The
    // pointer is never dereferenced while the FB count is zero. This keeps the
    // hot call prologue branch-free without changing qjs's one-word var_refs
    // storage or allocating an empty array.
    var_refs: [*]?*var_ref_mod.VarRef = emptyVarRefs(),
    /// null/direct `Object*`, or a low-bit-tagged `BytecodeFunctionAux*`.
    home_or_aux: ?*anyopaque = null,

    pub inline fn captureSlots(self: *const BytecodeFunctionStorage) []?*var_ref_mod.VarRef {
        // FB is installed before closure capture construction. Treat the
        // sentinel as an empty/uninstalled array even when the eventual FB
        // count is non-zero, so construction rollback and replacement never
        // walk the dangling pointer. Fully-published callables with a non-zero
        // count have already replaced it with their allocated array.
        if (self.var_refs == emptyVarRefs()) return &.{};
        const fb = self.function_bytecode orelse return &.{};
        return self.var_refs[0..fb.closureVarCount()];
    }

    pub inline fn captureSlice(self: *const BytecodeFunctionStorage) []*var_ref_mod.VarRef {
        const fb = self.function_bytecode orelse return &.{};
        const slots = self.captureSlots();
        if (builtin.mode == .debug or builtin.mode == .safe) {
            std.debug.assert(slots.len == fb.closureVarCount());
            for (slots) |slot| std.debug.assert(slot != null);
        }
        if (slots.len == 0) return &.{};
        const sealed: [*]*var_ref_mod.VarRef = @ptrCast(slots.ptr);
        return sealed[0..slots.len];
    }

    pub inline fn emptyVarRefs() [*]?*var_ref_mod.VarRef {
        return @ptrFromInt(@alignOf(?*var_ref_mod.VarRef));
    }

    comptime {
        std.debug.assert(@sizeOf(@This()) == 24);
    }
};
