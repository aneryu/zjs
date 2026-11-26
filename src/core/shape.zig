//! Object shapes, property metadata, hash chains, and transitions.
//!
//! An object names its `Shape` by pointer and the tracer keeps it alive; the
//! Runtime shape registry owns hashed transition identities and clones shared
//! shapes before mutation. The extern header and
//! inline FAM order (properties before buckets) are codegen- and GC-load-
//! bearing; deletion compaction preserves insertion order. QuickJS source map:
//! `JSShapeProperty`/`JSShape` at quickjs.c and FAM sizing near
//! quickjs.c. This core object-layout authority may be imported by exec,
//! never the reverse.

const gc_alloc = @import("gc_alloc.zig");
const atom = @import("atom.zig");
const gc = @import("gc.zig");
const gc_visit = @import("gc_visit.zig");
const Object = @import("object.zig").Object;
const property = @import("property.zig");
const JSValue = @import("value.zig").JSValue;
const class = @import("class.zig");
const descriptor = @import("descriptor.zig");
const JSRuntime = @import("../runtime.zig").JSRuntime;

/// qjs `JS_PROP_INITIAL_SIZE`.
pub const initial_prop_size = 2;
pub const initial_hash_size = 4;
/// qjs `rt->shape_hash_bits = 4` → 16 hashed shapes.
pub const initial_shape_hash_bits: u6 = 4;
pub const no_property_hash: u32 = 0;
/// End-of-chain / not-found sentinel for the property hash list. Mirrors qjs's
/// 8-byte JSShapeProperty packing (quickjs.c `hash_next:26`): the chain index
/// is a 26-bit field, so the sentinel is `maxInt(u26)` rather than `maxInt(u32)`.
/// Real property indices stay 0-based and are always `< prop_count < maxInt(u26)`.
pub const no_property_index: u26 = std.math.maxInt(u26);

pub fn propertyCapacityForNeeded(needed: usize) usize {
    if (needed == 0) return 0;
    var capacity: usize = initial_prop_size;
    while (capacity < needed) : (capacity *= 2) {}
    return capacity;
}

/// A second Realm installs many immutable builtin tables of known length.
/// With multiple live instances their allocator size classes are populated.
/// A single Realm keeps geometric reservations to avoid sparse pages.
pub fn initialPropertyCapacity(rt: *const JSRuntime, needed: usize) usize {
    if (needed > 8 and rt.contexts.constructingAdditionalRealm())
        return needed;
    return propertyCapacityForNeeded(needed);
}

/// 8-byte property record, bit-for-bit faithful to qjs `JSShapeProperty`:
/// `hash_next:26` and `flags:6` share one 32-bit word,
/// followed by the 32-bit atom. `packed struct(u64)` keeps `hash_next`/`flags`/
/// `atom_id` as direct field accesses (no nested `.hf.` rename) while collapsing
/// the prior 12-byte layout to 8. `atom_id` lands at bit offset 32 (byte 4) so a
/// byte-aligned `*u32` is recoverable for GC symbol visiting via a local copy.
pub const Property = packed struct(u64) {
    hash_next: u26 = no_property_index,
    flags: u6 = 0,
    atom_id: atom.Atom = atom.null_atom,
};

pub const InitialProperty = struct {
    atom_id: atom.Atom,
    flags: u6,
};

/// The fixed property lists `Registry.sharedShapeFor` remembers an answer for.
pub const SharedShapeUse = enum {
    /// The two-slot `{length, name}` layout used by native functions and closures.
    native_closure,

    pub const count = @typeInfo(SharedShapeUse).@"enum".field_names.len;
};

const SharedShapeMemo = struct {
    proto: ?*Object = null,
    shape: ?*Shape = null,
    epoch: u32 = 0,
};

/// Byte size of a shape's inline FAM region (prop array + hash table) for a
/// given allocated prop capacity and bucket count. Byte-total identical to qjs
/// get_shape_size minus `sizeof(JSShape)`: `prop_size*8 +
/// hash_size*4` (bucket counts are powers of two >= 4, so the old
/// buckets-first layout had no alignment slack either). Props come FIRST so
/// `props()` is a constant offset from the shape — the property-array analogue
/// of qjs `get_shape_prop(sh) == (JSShapeProperty *)(sh + 1)`, whose own
/// constant offset comes from hosting the hash part at negative offsets. The
/// buckets sit after the full prop CAPACITY, so in-place prop_count growth
/// never moves them; only capacity relocation (which rebuilds both regions)
/// does. `prop_size` is u32 and bucket_count derives from a u32 mask, so on
/// 64-bit the products and sum cannot overflow usize.
fn famRegionBytes(prop_capacity: usize, bucket_count: usize) usize {
    return @sizeOf(Property) * prop_capacity + @sizeOf(u32) * bucket_count;
}

/// Reuses Shape's historical `is_hashed + 3B padding` word for the
/// copy-on-write and intrinsic-layout flags. The tracer owns Shape lifetime.
///
/// `shared` is set the moment a second holder adopts the shape (hash-table
/// hit, cached transition hit, template/initial-shape adoption) and is never
/// cleared: a holder dying does not make the survivor unique again. The cost
/// is one extra clone for a shape that was shared once and later became
/// unique; the clone itself starts unshared.
pub const ShapeOwnership = extern struct {
    shared: u32 = 0,

    const shared_flag = 1;
    const intrinsic_layout_flag = 2;
};

/// Only predefined keys and hash indices live here. Each Shape retains its
/// own prototype and identity. The last referencing Shape releases the layout.
const IntrinsicLayout = extern struct {
    next: ?*IntrinsicLayout,
    owners: usize,
    capacity: u32,
    count: u32,
    buckets: u32,

    fn data(self: *IntrinsicLayout) [*]u8 {
        return @as([*]u8, @ptrCast(self)) + @sizeOf(IntrinsicLayout);
    }

    fn allocationWords(capacity: u32, buckets: u32) usize {
        // The bucket array is empty or contains at least four power-of-two entries.
        return @divExact(@sizeOf(IntrinsicLayout) + famRegionBytes(capacity, buckets), @sizeOf(u64));
    }
};

/// Arbitrary-unlink acceleration for the main GC list. Header pointers are at
/// least two-byte aligned, so the otherwise-unused low bit can carry Shape's
/// cold hash-registry membership without taxing the hot deleted-property
/// count.
pub const ShapeTraceListState = extern struct {
    tagged_previous: usize = 0,

    const is_hashed_mask: usize = 1;

    pub const Membership = enum { hashed, unhashed };

    pub inline fn init(membership: Membership) @This() {
        return .{ .tagged_previous = @intFromBool(membership == .hashed) };
    }

    pub inline fn previous(self: *const @This()) ?*gc.Header {
        const address = self.tagged_previous & ~is_hashed_mask;
        if (address == 0) return null;
        return @ptrFromInt(address);
    }

    pub inline fn setPrevious(self: *@This(), preceding: ?*gc.Header) void {
        const address = if (preceding) |header| @intFromPtr(header) else 0;
        std.debug.assert(address & is_hashed_mask == 0);
        self.tagged_previous = address | (self.tagged_previous & is_hashed_mask);
    }

    pub inline fn isHashed(self: *const @This()) bool {
        return self.tagged_previous & is_hashed_mask != 0;
    }

    pub inline fn setHashed(self: *@This(), value: bool) void {
        self.tagged_previous = (self.tagged_previous & ~is_hashed_mask) |
            @as(usize, @intFromBool(value));
    }
};

/// Deleted-property count participates in every property-append capacity
/// decision. Keep it as a native u32 in both configurations: packing the cold
/// `is_hashed` flag here inserted a mask in raytrace's shape-transition loop.
pub const ShapeColdState = extern struct {
    deleted_prop_count: u32 = 0,
};

pub const Shape = extern struct {
    pub const gc_kind_tag: u8 = @backingInt(gc.GcKind.shape);
    comptime {
        // header at offset 0 is load-bearing: BlockHeader.meta() reads ptr-8 and
        // GC tracing recovers the Shape via @fieldParentPtr("header", ...).
        std.debug.assert(@offsetOf(@This(), "header") == 0);
        // Faithful to qjs JSShape (quickjs.cB on aarch64): a 16-byte
        // intrusive header, scalar capacity/count fields, shape_hash_next, proto,
        // then the hash table + prop[] inlined as a flexible array member right
        // after the struct fields (qjs get_shape_prop). `prop_size` (allocated
        // prop capacity, qjs JSShape.prop_size) replaces the old 16-byte
        // `property_storage: []u8` slice — the storage is no longer a second
        // heap allocation. `extern` pins the field order so the FAM begins at
        // exactly `@sizeOf(Shape)`.
        // W1 property cache (PERF-SHAPE-ID): +8 bytes for `identity`
        // (56 -> 64). The u64 identity is the only sound site guard: an
        // unshared Shape mutates IN PLACE at the same address, so the
        // pointer cannot be a guard key (native-boundary plan r3 WP2 step 1,
        // spike/perf-t-main tspike.zig header rule R12).
        std.debug.assert(@sizeOf(@This()) == 64);
        std.debug.assert(@alignOf(@This()) == 8);
        const header_bytes = @sizeOf(gc.Header);
        const list_previous_bytes = @sizeOf(?*gc.Header);
        std.debug.assert(@offsetOf(@This(), "trace_list_previous") == header_bytes);
        std.debug.assert(@offsetOf(@This(), "ownership") == header_bytes + list_previous_bytes);
        std.debug.assert(@offsetOf(@This(), "hash") == header_bytes + list_previous_bytes + 4);
        std.debug.assert(@offsetOf(@This(), "prop_hash_mask") == header_bytes + list_previous_bytes + 8);
        std.debug.assert(@offsetOf(@This(), "prop_size") == header_bytes + list_previous_bytes + 12);
        std.debug.assert(@offsetOf(@This(), "prop_count") == header_bytes + list_previous_bytes + 16);
        std.debug.assert(@offsetOf(@This(), "cold_state") == header_bytes + list_previous_bytes + 20);
        std.debug.assert(@offsetOf(@This(), "registry_hash_next") == header_bytes + list_previous_bytes + 24);
        std.debug.assert(@offsetOf(@This(), "proto") == header_bytes + list_previous_bytes + 32);
        std.debug.assert(@offsetOf(@This(), "identity") == header_bytes + list_previous_bytes + 40);
        std.debug.assert(@sizeOf(ShapeOwnership) == 4);
        std.debug.assert(@sizeOf(ShapeColdState) == 4);
        {
            std.debug.assert(@sizeOf(ShapeTraceListState) == @sizeOf(?*gc.Header));
            std.debug.assert(@alignOf(ShapeTraceListState) == @alignOf(?*gc.Header));
            std.debug.assert(@offsetOf(ShapeTraceListState, "tagged_previous") == 0);
            std.debug.assert(@alignOf(gc.Header) >= 2);
            std.debug.assert(@alignOf(ShapeOwnership) == @alignOf(i32));
            std.debug.assert(@offsetOf(ShapeOwnership, "shared") == 0);
            std.debug.assert(@offsetOf(ShapeColdState, "deleted_prop_count") == 0);
        }
    }
    header: gc.Header = .{},
    /// Compact trace replaces the common backlink with this Shape-owned slot;
    /// its free low bit carries the cold hash-membership flag. RC builds use
    /// the header backlink and pay zero bytes here.
    trace_list_previous: ShapeTraceListState = .init(.unhashed),
    ownership: ShapeOwnership = .{},
    hash: u32 = 0,
    prop_hash_mask: u32 = no_property_hash,
    prop_size: u32 = 0,
    prop_count: u32 = 0,
    cold_state: ShapeColdState = .{},
    registry_hash_next: ?*Shape = null, // gc-slot: weak
    proto: ?*Object = null,
    /// Monotonic layout identity (PERF-SHAPE-ID), the guard key of the W1
    /// property-site cache. Contract:
    ///   - a NEW value at creation (`link`) and BEFORE every in-place
    ///     mutation of the guarded state: property append, property delete,
    ///     property-flag update, prototype swap, and `prepareUpdate` (the
    ///     universal "I am about to mutate this shape" gate);
    ///   - PRESERVED across grow-relocation (`relocateShape`), which keeps
    ///     the same logical layout at a new address;
    ///   - a FRESH value for the rebuilt layouts (`compactProperties`,
    ///     `restorePropertyLayout`);
    ///   - never reused, so a freed Shape whose address is recycled can
    ///     never re-match a stale site (the reason the guard is not the
    ///     pointer). Per-Registry, i.e. per-Runtime.
    /// The guarded state is exactly: prop atom ids, their slot indices,
    /// their flags, and `proto`. It is NOT the class of the owning object;
    /// site arms that depend on the class carry `class_id` themselves.
    identity: u64 = 0,
    // Inline flexible array member follows at `@sizeOf(Shape)`:
    //   [props: Property × prop_size] [hash buckets: u32 × bucketCount()]
    // Props first: every hot property access (lookup walks, transition
    // verification, define) reaches the array at a CONSTANT offset from the
    // shape pointer — the analogue of qjs get_shape_prop's `(sh + 1)`. The
    // bucket base needs one prop_size shift-add, paid once per hash lookup.
    // Addressed through famBase()/hashBuckets()/props().

    /// Ordinary shapes own the array just past the header. Frozen intrinsic
    /// shapes store a pointer there and share the array across realms.
    inline fn famBase(self: *const Shape) [*]u8 {
        const bytes: [*]u8 = @ptrCast(@constCast(self));
        if (self.hasIntrinsicLayout()) return self.layoutSlot().*.data();
        return bytes + @sizeOf(Shape);
    }

    inline fn layoutSlot(self: *const Shape) **IntrinsicLayout {
        return @ptrFromInt(@intFromPtr(self) + @sizeOf(Shape));
    }

    pub inline fn hasIntrinsicLayout(self: *const Shape) bool {
        return self.ownership.shared & ShapeOwnership.intrinsic_layout_flag != 0;
    }

    inline fn bucketCount(self: *const Shape) usize {
        return if (self.prop_hash_mask == no_property_hash) 0 else @as(usize, self.prop_hash_mask) + 1;
    }

    pub inline fn hashBuckets(self: *const Shape) []u32 {
        const n = self.bucketCount();
        if (n == 0) return &.{};
        const ptr: [*]u32 = @ptrCast(@alignCast(self.famBase() + @sizeOf(Property) * @as(usize, self.prop_size)));
        return ptr[0..n];
    }

    pub inline fn props(self: *const Shape) []Property {
        // Property records precede the buckets in both storage forms.
        std.debug.assert(self.prop_size != 0);
        const ptr: [*]Property = @ptrCast(@alignCast(self.famBase()));
        return ptr[0..self.prop_size];
    }

    /// Physical tail bytes owned by this particular shape allocation.
    pub inline fn famByteSize(self: *const Shape) usize {
        if (self.hasIntrinsicLayout()) return @sizeOf(*IntrinsicLayout);
        return famRegionBytes(self.prop_size, self.bucketCount());
    }

    /// Total heap footprint reported to the GC: struct fields + inline FAM,
    /// excluding the 8-byte metadata prefix (consistent with the .object arm's
    /// `Object.allocationSize`). Mirrors qjs `get_shape_size` accounting.
    pub inline fn allocationSize(self: *const Shape) usize {
        return @sizeOf(Shape) + self.famByteSize();
    }

    /// Registry/live-space charge for this allocation.  The compact trace
    /// header makes some Shape payloads land between slab payload sizes; the
    /// allocator header remains the free-time authority, so publication must
    /// credit that same usable payload instead of the smaller request.
    pub inline fn accountedAllocationSize(self: *const Shape) usize {
        return gc_alloc.gcSlabAccountedPayload(self) orelse self.allocationSize();
    }

    /// A second holder adopted this shape: from now on every mutation must
    /// clone first (qjs clone-before-mutate on `ref_count != 1`).
    pub inline fn markShared(self: *Shape) void {
        self.ownership.shared |= ShapeOwnership.shared_flag;
    }

    pub inline fn isShared(self: *const Shape) bool {
        return self.ownership.shared != 0;
    }

    pub inline fn isHashed(self: *const Shape) bool {
        return self.trace_list_previous.isHashed();
    }

    pub inline fn setHashed(self: *Shape, value: bool) void {
        self.trace_list_previous.setHashed(value);
    }

    pub inline fn deletedPropCount(self: *const Shape) u32 {
        return @intCast(self.cold_state.deleted_prop_count);
    }

    inline fn incrementDeletedPropCount(self: *Shape) void {
        const old = self.deletedPropCount();
        std.debug.assert(old + 1 < @as(u32, no_property_index));
        self.cold_state.deleted_prop_count = @intCast(old + 1);
    }

    pub fn hasPropertyHash(self: *const Shape) bool {
        return self.prop_hash_mask != no_property_hash;
    }

    pub fn firstPropertyIndex(self: *const Shape, atom_id: atom.Atom) u32 {
        if (!self.hasPropertyHash()) return no_property_index;
        return self.firstPropertyIndexAssumeHash(atom_id);
    }

    pub inline fn firstPropertyIndexAssumeHash(self: *const Shape, atom_id: atom.Atom) u32 {
        std.debug.assert(self.hasPropertyHash());
        const bucket = propertyBucketIndex(atom_id, self.prop_hash_mask);
        return self.hashBuckets()[bucket];
    }

    pub inline fn traceChildEdgesFallible(self: *Shape, rt: *JSRuntime, visitor: anytype) !void {
        _ = rt;
        try gc_visit.object(visitor, &self.proto);
        // TGC S3 §2.2 edge A: a shape names each of its property keys by atom
        // id. Deleted slots and the `null_atom` filler hold nothing.
        for (self.props()[0..self.prop_count]) |prop| {
            if (prop.atom_id == atom.null_atom) continue;
            if (property.Flags.fromBits(prop.flags).deleted) continue;
            try gc_visit.atom(visitor, prop.atom_id);
        }
    }
};

/// One remembered append transition: the layout `parent_identity` plus the
/// named data property `atom_raw` with `flags` is the shape `child`.
///
/// Both ends are checked by identity, which every in-place mutation
/// refreshes, so a hit names the same two layouts the hash search matched.
/// `child` is a non-owning address, so an entry is only good for the release
/// epoch it was written in: releasing any shape cell moves the epoch
/// (`Registry.releaseShapeCell`), which retires every entry at once without
/// touching them, and the address is only read while the cell it names is
/// live. Capacity is not part of an identity -- a grown shape keeps its own
/// -- so a probe compares the child's.
pub const TransitionMemo = struct {
    /// Identities start at 1: a zeroed entry matches no parent.
    parent_identity: u64 = 0,
    child_identity: u64 = 0,
    child: *Shape = undefined,
    /// The property's atom and flags and the low half of
    /// `Registry.release_epoch` the entry was written under, as one word so
    /// that a probe settles all three with one compare.
    key: u64 = 0,

    pub inline fn keyOf(atom_id: atom.Atom, flags: u6, release_epoch: u32) u64 {
        return @as(u64, atom_id.raw()) | @as(u64, flags) << 32 | @as(u64, @as(u16, @truncate(release_epoch))) << 48;
    }

    comptime {
        std.debug.assert(@sizeOf(TransitionMemo) == 32);
    }
};

/// 8 KiB: the transitions a program repeats are those of the literals and
/// constructors on its hot paths, and the hash search still answers a miss.
pub const transition_memo_size = 256;

/// Two entries share a set. A direct-mapped memo forgets one of any two hot
/// transitions that land on the same slot every time the other is used, and
/// each forgotten append pays the full hash search again.
pub const transition_memo_ways = 2;

pub const Registry = struct {
    intrinsic_layouts: ?*IntrinsicLayout = null,
    storage_allocator: std.mem.Allocator,
    allocator: std.mem.Allocator,
    atoms: *atom.AtomTable,
    gc_registry: *gc.Registry,

    shape_hash_bits: u6 = initial_shape_hash_bits,
    // qjs only counts *hashed* shapes (quickjs.c `shape_hash_count`); every
    // shape lives on the GC object list, never a separate registry array.
    shape_hash_count: usize = 0,
    shape_hash_buckets: []?*Shape = &.{},
    /// PERF-SHAPE-ID counter (see `Shape.identity`). Starts at 1 so that a
    /// zero-initialised site entry can never guard-match.
    next_identity: u64 = 1,
    /// Memo of `findHashedShapeProperty` answers (see `TransitionMemo`), and
    /// whether it has to be emptied before its next use: once per wrap of
    /// the epoch half its entries carry.
    initial_transition_memo: [16]TransitionMemo = @splat(.{}),
    transition_memo: []TransitionMemo,
    transition_memo_stale: bool = false,
    /// Shape cells released so far (wrapping). A cache that guards on a
    /// layout identity compares it across two misses to tell a layout that
    /// may simply have died from a second live layout at the same site.
    release_epoch: u32 = 0,
    /// The shape `sharedShapeFor` last returned to each of its fixed
    /// callers, with the prototype and the release epoch it was found
    /// under. A shape is immutable once shared and holds its prototype, so
    /// the pair stays right until some shape cell is released.
    shared_shape_memo: [SharedShapeUse.count]SharedShapeMemo = @splat(.{}),
    // No total-live-shape counter: qjs has none — it walks gc_obj_list when it
    // needs one. Diagnostics use `gc.liveCountKind(.shape)` (derived by walking),
    // keeping the shape link/unlink hot paths free of count maintenance.

    /// A complete Shape adoption exposes the prototype and key atoms. Trace
    /// those edges while the mutator still owns the Shape: an unshared Shape
    /// may relocate or be freed before the next marking increment. Property
    /// values retain their independent slot barriers in Object.
    pub inline fn adoptionBarrier(self: *Registry, owner: *Object, target: *Shape) void {
        if (self.gc_registry.barrierOwnerSkips(owner.gcHeader())) return;
        self.gc_registry.generationalBarrier(owner.gcHeader(), &target.header);
    }

    /// Create an owned registry borrowing storage_allocator, atoms and GC.
    /// Cell operations receive Runtime explicitly; caller releases with destroy.
    pub fn create(allocator: std.mem.Allocator, storage_allocator: std.mem.Allocator, atoms: *atom.AtomTable, gc_registry: *gc.Registry) !*Registry {
        const self = try allocator.create(Registry);
        self.* = .{ .allocator = allocator, .storage_allocator = storage_allocator, .atoms = atoms, .gc_registry = gc_registry, .transition_memo = &self.initial_transition_memo };
        return self;
    }

    /// Managed shapes must already have been drained by GC.
    pub fn destroy(self: *Registry) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn deinit(self: *Registry) void {
        // Live shapes are torn down by `gc.Registry.deinit`, which walks the GC
        // object list — the same way qjs `JS_FreeRuntime` relies on `gc_obj_list`.
        if (self.transition_memo.ptr != self.initial_transition_memo[0..].ptr) {
            self.storage_allocator.free(self.transition_memo);
            self.transition_memo = &self.initial_transition_memo;
        }
        self.resetTransitionMemo();
        const buckets = self.shape_hash_buckets;
        self.shape_hash_buckets = &.{};
        self.shape_hash_bits = initial_shape_hash_bits;
        self.shape_hash_count = 0;
        if (buckets.len != 0) self.storage_allocator.free(buckets);
    }

    /// Tracing-gc-design.md §4.6: an unpublished Shape is initialized and
    /// hashed but not yet on `lists.objects`. Hash hits are already published.
    pub fn publish(self: *Registry, shape_ref: *Shape) void {
        if (shape_ref.header.meta().alloc_info.heap_accounted) return;
        self.gc_registry.addInitializedShape(&shape_ref.header, shape_ref.accountedAllocationSize());
    }

    const ShapePublication = enum { published, reserved };

    fn createObjectRootImpl(self: *Registry, rt: *JSRuntime, proto: ?*Object, capacity: ?usize, comptime publication: ShapePublication) !*Shape {
        if (capacity) |property_capacity| {
            if (property_capacity == 0) return self.createObjectRootImpl(rt, proto, null, publication);
            return self.findRootShape(proto, property_capacity) orelse self.createShapeImpl(rt, proto, property_capacity, publication);
        }
        return self.findRootShape(proto, initial_prop_size) orelse self.createShapeImpl(rt, proto, initial_prop_size, publication);
    }

    pub fn createObjectRoot(self: *Registry, rt: *JSRuntime, proto: ?*Object) !*Shape {
        return self.createObjectRootImpl(rt, proto, null, .published);
    }

    /// Reserve/initialize a root shape without publishing it onto the GC list.
    /// Object constructors collect, then `publish`, then register the object.
    pub fn createObjectRootReserved(self: *Registry, rt: *JSRuntime, proto: ?*Object) !*Shape {
        return self.createObjectRootImpl(rt, proto, null, .reserved);
    }

    pub fn createObjectRootWithPropertyCapacity(self: *Registry, rt: *JSRuntime, proto: ?*Object, property_capacity: usize) !*Shape {
        return self.createObjectRootImpl(rt, proto, property_capacity, .published);
    }

    pub fn createObjectRootWithPropertyCapacityReserved(self: *Registry, rt: *JSRuntime, proto: ?*Object, property_capacity: usize) !*Shape {
        return self.createObjectRootImpl(rt, proto, property_capacity, .reserved);
    }

    /// A shared empty root shape for `proto` of exactly `property_capacity`,
    /// marked shared on a hit. Exactly, in both directions: an Object created
    /// with a value buffer needs `prop_size` to equal it, or later appends
    /// and teardown are corrupted; and an Object created without one takes
    /// its first buffer at the root's `prop_size`, so handing it whichever
    /// root came first in the bucket sized every `{}` like the largest
    /// capacity anyone had reserved under that prototype (threejs: 496k
    /// one-property `{ value }` objects with 64-slot buffers once a 64-slot
    /// root existed).
    fn findRootShape(self: *Registry, proto: ?*Object, property_capacity: usize) ?*Shape {
        // qjs find_hashed_shape_proto rejects bucket co-residents on the
        // already-loaded `hash` field before touching proto/prop_count.
        const expected_hash = initialHash(proto);
        var current = self.firstShapeWithHash(expected_hash);
        while (current) |found| : (current = found.registry_hash_next) {
            if (found.hash != expected_hash) continue;
            if (found.proto != proto or found.prop_count != 0) continue;
            if (found.prop_size != property_capacity) continue;
            found.markShared();
            return found;
        }
        return null;
    }

    /// Build one context-owned initial shape without ever materializing a
    /// hidden template Object. The returned reference belongs to the caller.
    pub fn createInitialShape(self: *Registry, rt: *JSRuntime, proto: ?*Object, properties: []const InitialProperty) !*Shape {
        // Preserve the object/value-buffer invariant used by mutation clones:
        // every non-empty shape has at least `initial_prop_size` slots.
        var result = try self.createObjectRootWithPropertyCapacity(rt, proto, propertyCapacityForNeeded(properties.len));
        errdefer self.dropUnshared(rt, result);
        try self.prepareUpdate(rt, &result);
        for (properties) |prop| try self.addProperty(rt, &result, prop.atom_id, prop.flags);
        return result;
    }

    /// The hashed shape holding exactly `properties` (in order) under `proto`,
    /// looked up by its final transition hash. Unlike `createInitialShape`
    /// this allocates nothing while any object of that layout is still
    /// around, so a producer of many identical objects can ask per object
    /// without owning a cached pointer. A miss builds the shape through the
    /// ordinary transition legs, which hash it under the same key.
    ///
    /// The result has no owner yet: adopt it (`Object.createFromShape`) before
    /// anything else can collect.
    ///
    /// `reserve` extra slots are folded into the capacity key, for a producer
    /// that knows its objects are about to grow.
    /// `sharedShapeWithProperties` for a caller that asks for one fixed
    /// property list every time (`use` names it): the previous answer is
    /// returned without hashing while it is still valid.
    pub inline fn sharedShapeFor(self: *Registry, rt: *JSRuntime, comptime use: SharedShapeUse, proto: ?*Object, comptime properties: []const InitialProperty) !*Shape {
        const memo = &self.shared_shape_memo[@backingInt(use)];
        if (memo.shape) |shape| {
            if (memo.proto == proto and memo.epoch == self.release_epoch) return shape;
        }
        const shape = try self.sharedShapeWithProperties(rt, proto, properties, 0);
        // The next caller adopts it without the lookup that would have
        // marked it: a freshly built shape must not be mutated in place by
        // its first owner.
        shape.markShared();
        memo.* = .{ .proto = proto, .shape = shape, .epoch = self.release_epoch };
        return shape;
    }

    pub fn sharedShapeWithProperties(self: *Registry, rt: *JSRuntime, proto: ?*Object, properties: []const InitialProperty, reserve: usize) !*Shape {
        const capacity = initialPropertyCapacity(rt, properties.len + reserve);
        var hash = initialHash(proto);
        for (properties) |prop| hash = transitionHash(hash, prop.atom_id, prop.flags);
        var current = self.firstShapeWithHash(hash);
        candidates: while (current) |candidate| : (current = candidate.registry_hash_next) {
            if (candidate.hash != hash or candidate.proto != proto) continue;
            if (candidate.prop_count != properties.len or candidate.prop_size != capacity) continue;
            const candidate_props = candidate.props();
            for (properties, 0..) |prop, index| {
                if (candidate_props[index].atom_id != prop.atom_id or candidate_props[index].flags != prop.flags) continue :candidates;
            }
            candidate.markShared();
            return candidate;
        }
        var result = try self.createObjectRootWithPropertyCapacity(rt, proto, capacity);
        errdefer self.dropUnshared(rt, result);
        for (properties) |prop| {
            if (!self.tryCachedTransition(rt, &result, prop.atom_id, prop.flags, capacity))
                try self.transitionPropertyUncached(rt, &result, prop.atom_id, prop.flags, capacity);
        }
        return result;
    }

    pub fn createShape(self: *Registry, rt: *JSRuntime, proto: ?*Object) !*Shape {
        return self.createShapeImpl(rt, proto, initial_prop_size, .published);
    }

    /// One GC allocation: the struct plus its inline FAM (qjs js_new_shape),
    /// hashed and linked; `publish` also puts it on the GC list, otherwise
    /// the caller publishes it once its owner exists.
    fn createShapeImpl(self: *Registry, rt: *JSRuntime, proto: ?*Object, property_capacity: usize, comptime publication: ShapePublication) !*Shape {
        std.debug.assert(property_capacity != 0);
        const bucket_count = lockstepBucketCount(initial_hash_size, property_capacity);
        const fam_bytes = famRegionBytes(property_capacity, bucket_count);
        const shape = try rt.gc.createWithFam(Shape, fam_bytes);
        errdefer self.releaseShapeCell(rt, shape, fam_bytes);
        shape.* = .{
            .header = .{},
            .proto = proto,
            .prop_size = @intCast(property_capacity),
            .prop_hash_mask = @intCast(bucket_count - 1),
            .hash = initialHash(proto),
        };
        // qjs js_new_shape_nohash only zeros the hash table. Unused prop
        // slots are written on append; walking uses prop_count.
        @memset(shape.hashBuckets(), no_property_index);
        try self.link(shape, .hashed);
        errdefer self.unlink(shape);
        if (publication == .published) self.gc_registry.addInitializedShape(&shape.header, shape.accountedAllocationSize());
        return shape;
    }

    /// Inline transition-cache probe + commit for the named-property append hot
    /// path (qjs `add_property` cache-hit leg). A hit marks the cached shape
    /// shared, swaps `shape_ptr`, and drops the parent in this frame. Only an
    /// unshared parent is destroyed, through `destroyShape`. Returns false on
    /// a miss with the shape untouched; the caller falls to
    /// `transitionPropertyUncached` for the shared-clone / unshared in-place legs.
    pub inline fn tryCachedTransition(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, atom_id: atom.Atom, flags: u6, property_capacity: usize) bool {
        const cached = self.findHashedShapeProperty(shape_ptr.*, atom_id, flags, property_capacity) orelse return false;
        self.commitCachedTransition(rt, shape_ptr, cached);
        return true;
    }

    /// The transition-cache hit for appending `atom_id` with `flags` to
    /// `parent` at `property_capacity`, without committing it (and without
    /// allocating): the probe half of `tryCachedTransition`.
    pub inline fn cachedTransitionTarget(self: *Registry, parent: *Shape, atom_id: atom.Atom, flags: u6, property_capacity: usize) ?*Shape {
        if (self.memoizedTransitionTarget(parent, atom_id, flags, property_capacity)) |child| return child;
        const child = self.findHashedShapeProperty(parent, atom_id, flags, property_capacity) orelse return null;
        // The newest transition takes the first way and the one it displaces
        // keeps the second, so two transitions a program alternates between
        // (two constructors whose keys share a set, or one append reached at
        // two storage capacities) both stay remembered.
        const set = self.transitionMemoSet(parent.identity, atom_id);
        set[1] = set[0];
        set[0] = .{
            .parent_identity = parent.identity,
            .child_identity = child.identity,
            .child = child,
            .key = TransitionMemo.keyOf(atom_id, flags, self.release_epoch),
        };
        return child;
    }

    /// `cachedTransitionTarget` answered from the memo alone: null when this
    /// transition is not remembered, whether or not the hash search has it.
    pub inline fn memoizedTransitionTarget(self: *Registry, parent: *const Shape, atom_id: atom.Atom, flags: u6, property_capacity: usize) ?*Shape {
        if (self.transition_memo_stale) {
            @branchHint(.unlikely);
            self.resetTransitionMemo();
        }
        const set = self.transitionMemoSet(parent.identity, atom_id);
        const key = TransitionMemo.keyOf(atom_id, flags, self.release_epoch);
        inline for (0..transition_memo_ways) |way| {
            const memo = &set[way];
            if (memo.parent_identity == parent.identity and memo.key == key) {
                const child = memo.child;
                if (child.identity == memo.child_identity and child.prop_size == property_capacity) return child;
            }
        }
        return null;
    }

    inline fn transitionMemoSet(self: *Registry, parent_identity: u64, atom_id: atom.Atom) *[transition_memo_ways]TransitionMemo {
        comptime std.debug.assert(transition_memo_size == 256 and transition_memo_ways == 2);
        const mixed = (parent_identity ^ (@as(u64, atom_id.raw()) << 32)) *% 0x9E3779B97F4A7C15;
        const mask = self.transition_memo.len - transition_memo_ways;
        const offset = ((mixed >> 57) * transition_memo_ways) & mask;
        return self.transition_memo[offset..][0..transition_memo_ways];
    }

    noinline fn resetTransitionMemo(self: *Registry) void {
        @memset(self.transition_memo, .{});
        self.transition_memo_stale = false;
    }

    /// Return a shape cell's memory. Every release goes through here so the
    /// transition memo never reads an address it remembered before: the
    /// epoch step retires all its entries. Emptying the table instead cost a
    /// 8 KiB clear per release, which a loop that adds and deletes one
    /// property paid on every iteration; it is now needed only when the half
    /// of the epoch the entries carry wraps.
    inline fn releaseShapeCell(self: *Registry, rt: *JSRuntime, shape: *Shape, fam_bytes: usize) void {
        self.release_epoch +%= 1;
        if (@as(u16, @truncate(self.release_epoch)) == 0) self.transition_memo_stale = true;
        rt.gc.destroyWithFam(Shape, shape, fam_bytes);
    }

    /// The commit half of `tryCachedTransition`: adopt `cached` (found by
    /// `cachedTransitionTarget` for the current `shape_ptr.*`). Never
    /// allocates.
    pub inline fn commitCachedTransition(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, cached: *Shape) void {
        const parent = shape_ptr.*;
        cached.markShared();
        shape_ptr.* = cached;
        if (parent.header.metaConst().alloc_info.heap_accounted) {
            // A shape left behind by its only holder is the one the next
            // object built the same way will ask for: the empty root through
            // `findRootShape`, an intermediate layout through this probe.
            // Leave it hashed for the sweep instead of freeing it here, so a
            // constructor called in a loop allocates its transition chain once
            // per collection rather than a root (and usually one in-place
            // mutation) per instance. (An unpublished shape is on no GC list
            // and only the drop below can free it.)
            parent.markShared();
            return;
        }
        self.dropUnshared(rt, parent);
    }

    /// Apply a named-property transition after a `tryCachedTransition` miss.
    ///
    /// Mirrors the qjs `add_property` miss legs: clone a
    /// shared shape, and append to an unshared shape in place. `shape_ptr` is
    /// threaded through the operation because either the clone branch or
    /// inline-FAM growth can replace the allocation. This function owns every
    /// old-shape release required by a replacement; the in-place branch never
    /// releases the shape whose ownership merely moved during relocation.
    pub fn transitionPropertyUncached(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, atom_id: atom.Atom, flags: u6, property_capacity: usize) !void {
        const parent = shape_ptr.*;
        if (parent.isShared()) {
            // `prop_size` is not merely this Shape's own array capacity: it IS
            // the record of the owning object's value-array capacity, which is
            // all `Object.propertyStorageCapacity` reads. Sizing the child to
            // `@max(parent.prop_size, property_capacity)` therefore hands the
            // object a shape claiming more slots than it owns, and nothing
            // reconciles them afterwards -- the object has no capacity field of
            // its own to disagree with. The next append then reads the inflated
            // capacity, skips the growth it needed, writes one past the end of
            // its value array and finally frees that array at the wrong size
            // class. A shared EMPTY shape is the case that reaches this: it can
            // carry a `prop_size` grown by whichever owner last mutated it in
            // place, while a fresh object adopting it has just sized its own
            // storage from `prop_count + 1`. The caller's capacity is the only
            // truth here, and it always covers the child's own props array
            // because the caller grew it to at least `prop_count + 1`.
            std.debug.assert(property_capacity >= parent.prop_count + 1);
            var child = try self.cloneShape(rt, parent, parent.proto, property_capacity, .hashed);
            // appendProperty may relocate `child` (inline FAM grow moves the
            // shape); thread &child so the fresh pointer flows back before hash.
            try self.appendProperty(rt, &child, atom_id, flags);
            const old_hash = child.hash;
            child.hash = transitionHash(parent.hash, atom_id, flags);
            self.rehashShape(child, old_hash);
            shape_ptr.* = child;
            return;
        }

        // A unique miss is safe to mutate directly. Reserve the final property
        // and deleted-inclusive hash layout in one relocation: after that
        // succeeds appendProperty has no fallible step that could leave a moved
        // shape committed while the owning object's value buffer rolls back.
        const old_hash = parent.hash;
        try self.reservePropertyAppend(rt, shape_ptr, property_capacity);
        try self.appendProperty(rt, shape_ptr, atom_id, flags);
        const shape = shape_ptr.*;
        if (shape.isHashed()) {
            shape.hash = transitionHash(old_hash, atom_id, flags);
            self.rehashShape(shape, old_hash);
        }
    }

    /// Same atoms and flags entry by entry (each shape's own `hash_next`
    /// chain links are ignored), compared four packed entries at a time.
    inline fn samePropertyPrefix(a: []const Property, b: []const Property) bool {
        std.debug.assert(a.len == b.len);
        const key_mask: u64 = ~@as(u64, (1 << @bitSizeOf(@FieldType(Property, "hash_next"))) - 1);
        const a_words: []const u64 = @ptrCast(a);
        const b_words: []const u64 = @ptrCast(b);
        const V = @Vector(4, u64);
        const mask_vector: V = @splat(key_mask);
        var index: usize = 0;
        while (index + 4 <= a_words.len) : (index += 4) {
            const left: V = a_words[index..][0..4].*;
            const right: V = b_words[index..][0..4].*;
            if (@reduce(.Or, ((left ^ right) & mask_vector) != @as(V, @splat(0)))) return false;
        }
        while (index < a_words.len) : (index += 1) {
            if (((a_words[index] ^ b_words[index]) & key_mask) != 0) return false;
        }
        return true;
    }

    inline fn findHashedShapeProperty(self: *Registry, parent: *Shape, atom_id: atom.Atom, flags: u6, property_capacity: usize) ?*Shape {
        if (!parent.isHashed()) return null;
        const expected_hash = transitionHash(parent.hash, atom_id, flags);
        const n = parent.prop_count;
        const parent_props = parent.props();
        var current = self.firstShapeWithHash(expected_hash);
        while (current) |candidate| : (current = candidate.registry_hash_next) {
            if (candidate.hash != expected_hash) continue;
            if (candidate.proto != parent.proto) continue;
            if (candidate.prop_count != n + 1) continue;
            if (candidate.prop_size != property_capacity) continue;
            const cand_props = candidate.props();
            if (!samePropertyPrefix(cand_props[0..n], parent_props[0..n])) continue;
            if (cand_props[n].atom_id != atom_id or cand_props[n].flags != flags) continue;
            return candidate;
        }
        return null;
    }

    pub fn cloneForMutation(self: *Registry, rt: *JSRuntime, source: *Shape) !*Shape {
        const clone = try self.cloneShape(rt, source, source.proto, source.prop_size, .unhashed);
        return clone;
    }

    pub fn prepareUpdate(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape) !void {
        const current = shape_ptr.*;
        // A hashed shape is cloned even with a single holder (qjs unhashes it
        // and edits in place): it stays in the hash for the next object built
        // through the same transitions -- `delete o.a` on a fresh `{a, b}`
        // literal would otherwise make every later literal rebuild `{a, b}`.
        // Unreferenced, it is collected like any other hashed shape.
        if (!current.isShared() and !current.isHashed()) {
            current.identity = self.freshIdentity();
            return;
        }
        const clone = try self.cloneForMutation(rt, current);
        shape_ptr.* = clone;
    }

    pub fn replacePrototypeAssumePrepared(self: *Registry, shape: *Shape, proto: ?*Object) ?*Object {
        std.debug.assert(!shape.isHashed());
        if (shape.proto == proto) return null;
        const old_proto = shape.proto;
        shape.proto = proto;
        // PERF-SHAPE-ID: a proto-arm site guards WHICH object is the
        // prototype through the receiver's shape identity, so a swap must
        // invalidate it.
        shape.identity = self.freshIdentity();
        // The Shape owns the prototype edge, so the Shape is the barrier's
        // owner. Every other write to `proto` is on a freshly created or
        // relocated Shape, where the owner is young and the barrier is a
        // no-op; this one retargets a Shape that may have been old for a long
        // time, and the minor's sticky marks stop the trace at it.
        if (proto) |p| self.gc_registry.generationalBarrier(&shape.header, p.gcHeader());
        const old_hash = shape.hash;
        shape.hash = initialHash(proto);
        for (shape.props()[0..shape.prop_count]) |prop| {
            shape.hash = transitionHash(shape.hash, prop.atom_id, prop.flags);
        }
        self.rehashShape(shape, old_hash);
        return old_proto;
    }

    /// Grow-by-relocation: the inline FAM cannot grow in place, so a larger
    /// shape requires a brand-new allocation. Mirrors qjs `resize_properties`:
    /// allocate a NEW block sized for (new_prop_size,
    /// new_bucket_count), copy struct fields + proto/atom ownership + the prop
    /// array, splice the new block into the GC object list and (if hashed) the
    /// shape-hash chain in the OLD shape's place, free the old block, and write
    /// the new pointer back through `shape_ptr`. A fresh allocation (NOT realloc)
    /// is mandatory so a GC triggered mid-allocation never observes a half-moved
    /// shape — the old shape stays fully live and reachable until the swap.
    ///
    /// PRECONDITION (clone-before-mutate, qjs add_property:9223): the shape is
    /// unshared with a single `Object.shape_ref` owner = `shape_ptr.*`. Enforced by
    /// the callers' `ensureUniqueShapeForMutation` / `prepareUpdate` gating, so
    /// only that one pointer (plus the GC list + shape-hash chain) needs fixing.
    fn relocateShape(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, new_prop_size: u32, new_bucket_count: usize) !void {
        const old = shape_ptr.*;
        std.debug.assert(!old.isShared());
        const old_prop_count = old.prop_count;
        const old_bucket_count = old.bucketCount();
        const old_fam_bytes = old.famByteSize();
        const old_accounted_size = old.accountedAllocationSize();
        const new_fam_bytes = famRegionBytes(new_prop_size, new_bucket_count);

        // The ONLY fallible / GC-triggering step. On failure `shape_ptr.*` (old)
        // is untouched — correct rollback with nothing to undo.
        const new_shape = try rt.gc.createWithFam(Shape, new_fam_bytes);
        // No further allocation below: the transient two-copy window is GC-safe.

        new_shape.* = .{
            .header = .{},
            .trace_list_previous = .init(if (old.isHashed()) .hashed else .unhashed),
            .ownership = .{},
            .hash = old.hash,
            .prop_hash_mask = if (new_bucket_count == 0) no_property_hash else @as(u32, @intCast(new_bucket_count - 1)),
            .prop_size = new_prop_size,
            .prop_count = old_prop_count,
            .cold_state = .{ .deleted_prop_count = old.deletedPropCount() },
            .registry_hash_next = null, // re-established by insertShapeHash below
            .proto = old.proto, // proto ref MOVES to the new shape (old freed w/o proto cleanup)
            // PERF-SHAPE-ID: grow-relocation keeps the SAME logical layout at
            // a new address; identity is preserved. (ABA immunity comes from
            // never reusing an identity value, not from the address.)
            .identity = old.identity,
        };

        // Copy the prop descriptors (atom ownership moves with them).
        const new_props = new_shape.props();
        @memset(new_props, .{});
        @memcpy(new_props[0..old_prop_count], old.props()[0..old_prop_count]);

        // Lay out the hash table: rebuild when the bucket count changed (indices
        // shift with the mask), else copy verbatim (prop indices are preserved).
        const new_buckets = new_shape.hashBuckets();
        if (new_bucket_count == old_bucket_count) {
            if (new_buckets.len != 0) @memcpy(new_buckets, old.hashBuckets());
        } else {
            if (new_buckets.len != 0) @memset(new_buckets, no_property_index);
            self.relinkAllPropertyHashes(new_shape);
        }

        // Splice the new block into the registries in the old shape's place.
        if (old.isHashed()) self.removeShapeHash(old);
        self.gc_registry.unlinkObjectWithBytes(&old.header, old_accounted_size);
        // Registration only links/accountes the already initialized header.
        // Same-value passthrough: new_fam_bytes sized the block above.
        self.gc_registry.addInitializedShape(&new_shape.header, new_shape.accountedAllocationSize());
        if (new_shape.isHashed()) self.insertShapeHash(new_shape);

        // Free the OLD block's raw memory only — proto + atoms have moved.
        self.releaseShapeCell(rt, old, old_fam_bytes);

        shape_ptr.* = new_shape;
    }

    // `inline` collapses the object-literal define stack toward qjs's tight
    // 2-frame add_property -> add_shape_property. zjs's shape-build spans
    // Object.appendPreparedPropertyEntry -> adoptShapeForNewProperty (inlined)
    // -> Registry.addProperty -> Registry.appendProperty; folding this thin
    // hash-transition wrapper and appendProperty into the caller removes the
    // per-property call-frame prologue/epilogue + arg marshaling (3M+ crossings
    // on `o={a,b,c}` loops). Pure codegen hint — semantically identical, faithful
    // to qjs where add_shape_property is a leaf the compiler folds hot.
    pub inline fn addProperty(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, atom_id: atom.Atom, flags: u6) !void {
        try self.appendProperty(rt, shape_ptr, atom_id, flags);
        const shape = shape_ptr.*;
        const old_hash = shape.hash;
        shape.hash = transitionHash(shape.hash, atom_id, flags);
        self.rehashShape(shape, old_hash);
    }

    pub fn markPropertyDeleted(self: *Registry, shape: *Shape, index: usize, flags: u6) void {
        std.debug.assert(index < shape.prop_count);
        const props = shape.props();
        const prop = &props[index];
        const removed_atom = prop.atom_id;
        std.debug.assert(removed_atom != atom.null_atom);

        // QuickJS `delete_property` removes the tombstone from the shape hash
        // chain before clearing its atom. Keeping deleted entries linked makes
        // every later `find_own_property` decode and test a deleted flag even
        // though the hash table can never legitimately resolve to a tombstone.
        const bucket = propertyBucketIndex(removed_atom, shape.prop_hash_mask);
        var current = shape.hashBuckets()[bucket];
        var previous: ?usize = null;
        while (current != no_property_index) {
            const current_index: usize = @intCast(current);
            if (current_index == index) {
                if (previous) |previous_index| {
                    props[previous_index].hash_next = prop.hash_next;
                } else {
                    shape.hashBuckets()[bucket] = prop.hash_next;
                }
                break;
            }
            previous = current_index;
            current = props[current_index].hash_next;
        } else unreachable;

        prop.hash_next = no_property_index;
        prop.flags = flags;
        prop.atom_id = atom.null_atom;
        shape.incrementDeletedPropCount();
        // PERF-SHAPE-ID: a captured slot must not be read once deleted.
        shape.identity = self.freshIdentity();
    }

    /// Remove deleted shape/property slots while preserving the relative order
    /// of every live entry. Mirrors qjs `compact_properties`:
    /// the caller prepares an unshared, unhashed shape first, then this rebuilds
    /// the inline descriptor/hash layout and the object's parallel value array.
    pub fn compactProperties(self: *Registry, rt: *JSRuntime, object: *Object) !void {
        const old = object.shape_ref;
        std.debug.assert(!old.isShared());
        std.debug.assert(!old.isHashed());
        std.debug.assert(old.deletedPropCount() != 0);

        const live_count = old.prop_count - old.deletedPropCount();
        // Keep the value buffer and layout at the same capacity. Compaction
        // may retain a smaller exact reservation from intrinsic construction.
        const new_prop_size: u32 = @intCast(@min(old.prop_size, propertyCapacityForNeeded(@max(initial_prop_size, live_count))));

        var new_bucket_count = old.bucketCount();
        while (new_bucket_count / 2 >= new_prop_size) : (new_bucket_count /= 2) {}
        const new_fam_bytes = famRegionBytes(new_prop_size, new_bucket_count);

        // Keep both old arrays authoritative until every fallible allocation has
        // succeeded. Unlike qjs's best-effort realloc, zjs must know the exact
        // value-buffer capacity from shape.prop_size for later free accounting.
        const new_shape = try rt.gc.createWithFam(Shape, new_fam_bytes);
        errdefer self.releaseShapeCell(rt, new_shape, new_fam_bytes);
        const Entry = property.Entry;
        // TGC S4-c: a slots2 object that carries a class payload keeps its
        // payload POINTER in the arm word the inline tail would occupy, so it
        // can never be compacted back into that tail.
        const compact_to_tail = object.hasInlineSlots() and
            object.flags.class_payload_kind == .none and
            new_prop_size <= object.inlineCapacity();
        // TGC S4-b spec 2.2: the compacted buffer is a `.property_storage` GC
        // cell. No errdefer free -- an abandoned cell is swept, not returned.
        var new_values: []Entry = &.{};
        if (!compact_to_tail) {
            const cell = try self.gc_registry.createStorageCellPublished(
                gc.representation.property_storage_kind_tag,
                gc.metadata_prefix_size + new_prop_size * @sizeOf(Entry),
            );
            const base: [*]Entry = @ptrCast(@alignCast(cell));
            new_values = base[0..new_prop_size];
        }
        const destination_values = if (compact_to_tail)
            object.trailingPropertyStorageEntries()[0..new_prop_size]
        else
            new_values;
        // Capture the selected source representation before writing the inline
        // destination. In spilled slots2 the first word of that destination
        // is also the external-pointer carrier; the first copied Entry would
        // otherwise overwrite the pointer and make the second source load
        // dereference property data as an address.
        const old_prop_size = old.prop_size;
        const old_values = object.propertyStorageEntries(old_prop_size);

        new_shape.* = .{
            .header = .{},
            .trace_list_previous = .init(.unhashed),
            .ownership = .{},
            .hash = old.hash,
            .prop_hash_mask = @intCast(new_bucket_count - 1),
            .prop_size = new_prop_size,
            .prop_count = live_count,
            .cold_state = .{ .deleted_prop_count = 0 },
            .registry_hash_next = null,
            .proto = old.proto,
            // PERF-SHAPE-ID: compaction renumbers every slot -- a NEW layout,
            // not the relocation's identity-preserving move.
            .identity = self.freshIdentity(),
        };
        const new_props = new_shape.props();
        @memset(new_props, .{});
        @memset(new_shape.hashBuckets(), no_property_index);

        var destination: usize = 0;
        for (old.props()[0..old.prop_count], 0..) |old_prop, source| {
            if (old_prop.atom_id == atom.null_atom) continue;
            new_props[destination] = .{
                .hash_next = no_property_index,
                .flags = old_prop.flags,
                .atom_id = old_prop.atom_id,
            };
            destination_values[destination] = old_values[source];
            self.linkPropertyHash(new_shape, destination);
            destination += 1;
        }
        std.debug.assert(destination == live_count);

        // No fallible operations remain: proto/atom/value ownership moves to the
        // compact arrays, then the old raw storage is discarded without cleanup.
        const old_fam_bytes = old.famByteSize();
        const old_accounted_size = old.accountedAllocationSize();
        self.gc_registry.unlinkObjectWithBytes(&old.header, old_accounted_size);
        self.gc_registry.addInitializedShape(&new_shape.header, new_shape.accountedAllocationSize());
        object.shape_ref = new_shape;
        object.refreshTraceShapeSummary();
        // Compaction retargets a long-lived object at a Shape allocated a few
        // lines above, so this is an old-to-young edge even though the object
        // itself did not change: the minor's sticky mark stops the trace at the
        // object and the new Shape is condemned under it.
        self.gc_registry.generationalBarrier(object.gcHeader(), &new_shape.header);
        if (compact_to_tail)
            object.setPropertyStorageInline()
        else {
            object.setPropertyStorageExternal(new_values.ptr);
            // A long-lived owner adopting a cell published moments ago is an
            // old-to-young edge, exactly like the Shape adoption above.
            self.gc_registry.rememberOwnerForBulkWrite(object.gcHeader());
        }
        self.releaseShapeCell(rt, old, old_fam_bytes);
        // TGC S4-b: the old property buffer is a GC cell; dropping the pointer
        // is the whole release.
    }

    pub fn updatePropertyFlags(self: *Registry, shape: *Shape, index: usize, flags: u6) void {
        std.debug.assert(index < shape.prop_count);
        if (shape.props()[index].flags == flags) return;
        shape.props()[index].flags = flags;
        // PERF-SHAPE-ID: flags (data/accessor kind, writable) are part of the
        // guarded layout -- the own-write arm reads writability off them.
        shape.identity = self.freshIdentity();
    }

    pub fn restorePropertyLayout(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, baseline_props: []const Property, baseline_hash: u32, baseline_deleted_count: usize) !void {
        const old = shape_ptr.*;
        // The relocation updates only this single owner's pointer (shape_ptr),
        // so the layout being restored must not be shared (qjs clone-before-mutate).
        std.debug.assert(!old.isShared());
        const target_capacity: usize = if (old.prop_size >= baseline_props.len and old.prop_size != 0)
            old.prop_size
        else
            propertyCapacityForNeeded(@max(initial_prop_size, baseline_props.len));
        // Keep bucket_count >= prop_size (qjs resize_properties invariant): size the
        // table for the deleted-inclusive baseline, then lockstep-grow it to cover
        // the (possibly larger) retained prop capacity so a later append needs no
        // rehash.
        const bucket_count: usize = lockstepBucketCount(
            @max(initial_hash_size, nextPowerOfTwo(baseline_props.len + baseline_deleted_count)),
            target_capacity,
        );

        // Fresh block for the baseline layout. Property atoms are noted into
        // the new holder, not duplicated. The inline FAM cannot be resized
        // in place, so this allocates and swaps.
        const fam_bytes = famRegionBytes(target_capacity, bucket_count);
        const new_shape = try rt.gc.createWithFam(Shape, fam_bytes);
        errdefer self.releaseShapeCell(rt, new_shape, fam_bytes);
        new_shape.* = .{
            .header = .{},
            .trace_list_previous = .init(if (old.isHashed()) .hashed else .unhashed),
            .ownership = .{},
            .hash = baseline_hash,
            .prop_hash_mask = if (bucket_count == 0) no_property_hash else @as(u32, @intCast(bucket_count - 1)),
            .prop_size = @intCast(target_capacity),
            .prop_count = @intCast(baseline_props.len),
            .cold_state = .{ .deleted_prop_count = @intCast(baseline_deleted_count) },
            .registry_hash_next = null,
            .proto = old.proto, // proto ref moves to the new shape
            // PERF-SHAPE-ID: a restored baseline layout is a NEW layout.
            .identity = self.freshIdentity(),
        };
        self.initPropsFrom(new_shape, baseline_props);
        self.relinkAllPropertyHashes(new_shape);

        // Swap registries old->new (no more fallible / GC-triggering ops below).
        // Same-value passthroughs: old_fam_bytes reads the untouched old
        // capacity fields; fam_bytes sized the new block above.
        const old_fam_bytes = old.famByteSize();
        const old_accounted_size = old.accountedAllocationSize();
        if (old.isHashed()) self.removeShapeHash(old);
        self.gc_registry.unlinkObjectWithBytes(&old.header, old_accounted_size);
        self.gc_registry.addInitializedShape(&new_shape.header, new_shape.accountedAllocationSize());
        if (new_shape.isHashed()) self.insertShapeHash(new_shape);

        // Discard the old block. Shape property atoms are not refcounted,
        // so there is nothing to release.
        self.releaseShapeCell(rt, old, old_fam_bytes);

        shape_ptr.* = new_shape;
    }

    pub fn reserveProperties(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, needed: usize) !void {
        const shape = shape_ptr.*;
        if (needed <= shape.prop_size) return;
        const next_capacity = propertyCapacityForNeeded(needed);
        // Grow the hash table alongside the prop array (qjs resize_properties,
        // quickjs.c) so bucket_count >= prop_size continues to hold and
        // a subsequent appendProperty needs no hash rebuild.
        try self.relocateShape(rt, shape_ptr, @intCast(next_capacity), lockstepBucketCount(shape.bucketCount(), next_capacity));
    }

    /// Preflight one property append as a single transactional relocation.
    /// `deleted_prop_count` participates in hash capacity even though tombstone
    /// slots remain in `prop_count`; otherwise a property-FAM grow can commit and
    /// a second hash-only grow can fail after the owner has already changed size.
    fn reservePropertyAppend(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, requested_property_capacity: usize) !void {
        const shape = shape_ptr.*;
        const post_append_count = @as(usize, shape.prop_count) + 1;
        // Property indices (tombstones keep theirs) must stay below the
        // 26-bit hash-chain sentinel: index `no_property_index` would read as
        // the end of its chain and the property would vanish.
        if (post_append_count > no_property_index) return error.OutOfMemory;
        const needed_properties = @max(requested_property_capacity, post_append_count);

        const property_capacity: usize = if (needed_properties <= shape.prop_size)
            shape.prop_size
        else
            propertyCapacityForNeeded(needed_properties);

        const minimum_hash_capacity = post_append_count + @as(usize, shape.deletedPropCount());
        var bucket_count = lockstepBucketCount(shape.bucketCount(), property_capacity);
        while (bucket_count < minimum_hash_capacity) : (bucket_count *= 2) {}

        if (property_capacity == shape.prop_size and bucket_count == shape.bucketCount()) return;
        try self.relocateShape(rt, shape_ptr, @intCast(property_capacity), bucket_count);
    }

    pub fn reservePropertyHash(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, needed: usize) !void {
        const shape = shape_ptr.*;
        const minimum = needed + shape.deletedPropCount();
        if (shape.hasPropertyHash() and minimum <= shape.prop_hash_mask + 1) return;
        try self.rebuildPropertyHash(rt, shape_ptr, @max(initial_hash_size, nextPowerOfTwo(minimum)));
    }

    pub fn hasReservedOwnPropertyCapacity(self: *Registry, shape: *const Shape, needed: usize) bool {
        _ = self;
        if (needed > shape.prop_size) return false;
        const minimum = needed + shape.deletedPropCount();
        return shape.hasPropertyHash() and minimum <= shape.prop_hash_mask + 1;
    }

    /// A holder drops its shape. An unshared shape has exactly one holder
    /// (every second adoption goes through `markShared`), so the drop frees
    /// it at once. That is also the only way an unpublished reserved shape
    /// (on no GC list) is freed. A shared shape stays for the sweep.
    /// During `gc.deinit` the teardown pass owns every shape, and a
    /// condemned shape is freed by the morgue's shape pass after its objects.
    ///
    /// TGC S4-h: the condemnation test is the reserved mark epoch, which is
    /// what a list carrier's `mark_epoch` field carries once the sweep has
    /// pulled it off `lists.objects` -- the O(1) membership answer the intrusive
    /// list cannot give.
    fn acquireIntrinsicLayout(self: *Registry, source: *const Shape) !*IntrinsicLayout {
        const records = std.mem.sliceAsBytes(source.props()[0..source.prop_count]);
        const buckets = source.hashBuckets();
        const bucket_bytes = std.mem.sliceAsBytes(buckets);
        const offset = @as(usize, source.prop_size) * @sizeOf(Property);
        var current = self.intrinsic_layouts;
        while (current) |layout| : (current = layout.next) {
            if (layout.capacity != source.prop_size or layout.count != source.prop_count or layout.buckets != buckets.len) continue;
            const data = layout.data();
            if (std.mem.eql(u8, records, data[0..records.len]) and
                std.mem.eql(u8, bucket_bytes, data[offset..][0..bucket_bytes.len]))
            {
                layout.owners += 1;
                return layout;
            }
        }
        const bucket_count: u32 = @intCast(buckets.len);
        const storage = try self.storage_allocator.alloc(u64, IntrinsicLayout.allocationWords(source.prop_size, bucket_count));
        const layout: *IntrinsicLayout = @ptrCast(storage.ptr);
        layout.* = .{ .next = self.intrinsic_layouts, .owners = 1, .capacity = source.prop_size, .count = source.prop_count, .buckets = bucket_count };
        @memcpy(layout.data()[0..records.len], records);
        @memcpy(layout.data()[offset..][0..bucket_bytes.len], bucket_bytes);
        self.intrinsic_layouts = layout;
        return layout;
    }

    fn releaseIntrinsicLayout(self: *Registry, layout: *IntrinsicLayout) void {
        layout.owners -= 1;
        if (layout.owners != 0) return;
        var link_ptr = &self.intrinsic_layouts;
        while (link_ptr.* != layout) link_ptr = &link_ptr.*.?.next;
        link_ptr.* = layout.next;
        const storage: [*]u64 = @ptrCast(layout);
        self.storage_allocator.free(storage[0..IntrinsicLayout.allocationWords(layout.capacity, layout.buckets)]);
    }

    /// The caller roots the owner in a mutable window throughout allocation.
    /// Its mutable values stay in its property storage. The shared flag sends
    /// later layout changes through the existing clone-before-mutation path.
    pub fn shareIntrinsicLayout(self: *Registry, rt: *JSRuntime, owner: *JSValue) !void {
        const old = Object.fromHeader(owner.refHeader().?).shape_ref;
        if (old.hasIntrinsicLayout() or old.prop_count < 4 or old.deletedPropCount() != 0) return;
        for (old.props()[0..old.prop_count]) |prop| if (!prop.atom_id.isConst()) return;
        const layout = try self.acquireIntrinsicLayout(old);
        errdefer self.releaseIntrinsicLayout(layout);

        const bytes = @sizeOf(*IntrinsicLayout);
        const replacement = try rt.gc.createWithFam(Shape, bytes);
        errdefer self.releaseShapeCell(rt, replacement, bytes);
        const obj = Object.fromHeader(owner.refHeader().?);
        const source = obj.shape_ref;
        replacement.* = .{
            .ownership = .{ .shared = ShapeOwnership.shared_flag | ShapeOwnership.intrinsic_layout_flag },
            .hash = source.hash,
            .prop_count = source.prop_count,
            .prop_size = source.prop_size,
            .prop_hash_mask = source.prop_hash_mask,
            .proto = source.proto,
        };
        replacement.layoutSlot().* = layout;
        try self.link(replacement, .unhashed);
        self.gc_registry.addInitializedShape(&replacement.header, replacement.accountedAllocationSize());
        obj.shape_ref = replacement;
        self.adoptionBarrier(obj, replacement);
        self.dropUnshared(rt, source);
    }

    pub fn dropUnshared(self: *Registry, rt: *JSRuntime, shape: *Shape) void {
        if (shape.isShared()) return;
        if (self.gc_registry.hot.phase == .deinit) return;
        if (gc.headerCondemned(&shape.header)) return;
        self.destroyShape(rt, shape);
    }

    pub fn destroyFromHeader(self: *Registry, rt: *JSRuntime, header: *gc.Header) void {
        const shape: *Shape = @alignCast(@fieldParentPtr("header", header));
        self.destroyShape(rt, shape);
    }

    fn destroyShape(self: *Registry, rt: *JSRuntime, shape: *Shape) void {
        // qjs js_free_shape0 never re-derives block size from prop_size; the
        // malloc header carries it. Slab shapes debit the
        // class usable payload; standalone prefixes still read live fields.
        const accounted = gc_alloc.gcSlabAccountedPayload(shape) orelse
            (@sizeOf(Shape) + shape.famByteSize());
        const fam_bytes = accounted - @sizeOf(Shape);
        self.gc_registry.unlinkObjectWithBytes(&shape.header, accounted);
        self.unlink(shape);
        if (shape.hasIntrinsicLayout()) self.releaseIntrinsicLayout(shape.layoutSlot().*);
        // qjs js_free_shape0 releases the prop atoms + proto before the single
        // allocation; here the atoms are not owned by the shape and the proto
        // is a traced edge, so only the block goes.
        self.releaseShapeCell(rt, shape, fam_bytes);
    }

    fn cloneShape(
        self: *Registry,
        rt: *JSRuntime,
        source: *Shape,
        proto: ?*Object,
        needed: usize,
        comptime membership: ShapeTraceListState.Membership,
    ) !*Shape {
        const capacity: u32 = @intCast(@max(initial_prop_size, needed));
        // qjs js_clone_shape copies hash_size = prop_hash_mask+1 verbatim because
        // the source already satisfies hash_size >= prop_size (resize_properties
        // grows both in lockstep). zjs can bump `capacity` above source.prop_size
        // here (propertyCapacityForNeeded on the transition), so grow the bucket
        // count in lockstep too (resize_properties, quickjs.c) to keep
        // the same bucket_count >= prop_size invariant on the clone.
        const bucket_count: usize = if (source.bucketCount() != 0)
            lockstepBucketCount(source.bucketCount(), capacity)
        else
            lockstepBucketCount(@max(initial_hash_size, nextPowerOfTwo(source.prop_count + source.deletedPropCount())), capacity);
        // Single contiguous block (struct + inline FAM) = qjs js_clone_shape's
        // js_malloc(get_shape_size(...)).
        const fam_bytes = famRegionBytes(capacity, bucket_count);
        const shape = try rt.gc.createWithFam(Shape, fam_bytes);
        errdefer self.releaseShapeCell(rt, shape, fam_bytes);
        shape.* = .{
            .header = .{},
            .hash = source.hash,
            .prop_count = source.prop_count,
            .cold_state = .{ .deleted_prop_count = source.deletedPropCount() },
            .proto = proto,
            .prop_size = capacity,
            .prop_hash_mask = if (bucket_count == 0) no_property_hash else @as(u32, @intCast(bucket_count - 1)),
        };
        self.initPropsFrom(shape, source.props()[0..source.prop_count]);
        self.relinkAllPropertyHashes(shape);
        try self.link(shape, membership);
        errdefer self.unlink(shape);
        // Same-value passthrough: fam_bytes derives from the capacity fields
        // stored above, so this equals allocationSize() bit-for-bit.
        self.gc_registry.addInitializedShape(&shape.header, shape.accountedAllocationSize());
        return shape;
    }

    inline fn appendProperty(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, atom_id: atom.Atom, flags: u6) !void {
        // All allocation happens before the atom/property commit. Callers that
        // already preflight a larger owner capacity hit this as a no-op.
        try self.reservePropertyAppend(rt, shape_ptr, @as(usize, shape_ptr.*.prop_count) + 1);
        self.appendReservedProperty(shape_ptr.*, atom_id, flags);
    }

    /// The caller owns this private layout and has reserved both the
    /// descriptor and hash capacity for the entire sequence.
    pub fn appendReservedUniqueProperty(self: *Registry, shape: *Shape, atom_id: atom.Atom, flags: u6) void {
        std.debug.assert(!shape.isShared() and !shape.isHashed());
        std.debug.assert(self.hasReservedOwnPropertyCapacity(shape, @as(usize, shape.prop_count) + 1));
        self.appendReservedProperty(shape, atom_id, flags);
    }

    inline fn appendReservedProperty(self: *Registry, shape: *Shape, atom_id: atom.Atom, flags: u6) void {
        const index = shape.prop_count;
        shape.props()[index] = .{
            .hash_next = no_property_index,
            .flags = flags,
            .atom_id = self.atoms.noteHolderStore(atom_id),
        };
        shape.prop_count += 1;
        // PERF-SHAPE-ID: an in-place append is a new layout. This is the one
        // append choke point (`addProperty` and the unshared leg of
        // `transitionPropertyUncached` both funnel through here); the shared
        // leg appends to a fresh clone that `link` already stamped.
        shape.identity = self.freshIdentity();
        // reservePropertyAppend guarantees the deleted-inclusive hash capacity,
        // so linking is infallible and the shape/value-storage commit is atomic.
        std.debug.assert(@as(usize, shape.prop_count) + @as(usize, shape.deletedPropCount()) <= shape.bucketCount());
        if (shape.hasPropertyHash()) self.linkPropertyHash(shape, index);
    }

    fn rebuildPropertyHash(self: *Registry, rt: *JSRuntime, shape_ptr: **Shape, bucket_count: usize) !void {
        std.debug.assert(std.math.isPowerOfTwo(bucket_count));
        // Same prop capacity, larger hash table: the relocation rebuilds the
        // hash chains (bucket indices shift with the new mask).
        try self.relocateShape(rt, shape_ptr, shape_ptr.*.prop_size, bucket_count);
    }

    fn initPropsFrom(self: *Registry, shape: *Shape, source: []const Property) void {
        @memset(shape.props(), .{});
        if (shape.hashBuckets().len != 0) @memset(shape.hashBuckets(), no_property_index);
        for (source, 0..) |prop, index| {
            shape.props()[index] = .{
                .hash_next = no_property_index,
                .flags = prop.flags,
                .atom_id = if (prop.atom_id == atom.null_atom) atom.null_atom else self.atoms.noteHolderStore(prop.atom_id),
            };
        }
    }

    fn relinkAllPropertyHashes(self: *Registry, shape: *Shape) void {
        if (!shape.hasPropertyHash()) return;
        for (shape.props()[0..shape.prop_count], 0..) |*prop, index| {
            prop.hash_next = no_property_index;
            if (prop.atom_id == atom.null_atom) continue;
            self.linkPropertyHash(shape, index);
        }
    }

    fn linkPropertyHash(self: *Registry, shape: *Shape, index: usize) void {
        _ = self;
        std.debug.assert(shape.hasPropertyHash());
        std.debug.assert(index < shape.prop_count);
        const prop = &shape.props()[index];
        std.debug.assert(prop.atom_id != atom.null_atom);
        const bucket = propertyBucketIndex(prop.atom_id, shape.prop_hash_mask);
        prop.hash_next = @intCast(shape.hashBuckets()[bucket]);
        shape.hashBuckets()[bucket] = @intCast(index);
    }

    /// Next never-before-used layout identity (see `Shape.identity`). u64 at
    /// one increment per shape mutation cannot wrap in any real program.
    pub inline fn freshIdentity(self: *Registry) u64 {
        const id = self.next_identity;
        self.next_identity += 1;
        return id;
    }

    inline fn link(self: *Registry, shape: *Shape, comptime membership: ShapeTraceListState.Membership) !void {
        // PERF-SHAPE-ID: every construction that links (createShapeImpl /
        // cloneShape) is a new layout.
        shape.identity = self.freshIdentity();
        // Shapes are tracked solely through the GC object list (added by the
        // caller via `gc_registry.addInitializedShape`), exactly like qjs `add_gc_object`.
        // The only per-shape bookkeeping here is hash-table insertion.
        //
        // Inline: qjs pays this boundary as straight-line code inside
        // js_new_shape2 — an inline resize check plus
        // js_shape_hash_link's three stores. With two call sites
        // (createShapeImpl / cloneShape) LLVM outlined the whole body, adding
        // a bl + full prologue/epilogue to every shape creation. The grow
        // path stays outlined (noinline ensureShapeHashCapacity); the hot leg
        // is the capacity compare + bucket splice + count bump.
        if (membership == .hashed) {
            const buckets_len = self.shape_hash_buckets.len;
            if (buckets_len == 0 or 2 * (self.shape_hash_count + 1) > buckets_len) {
                @branchHint(.unlikely);
                try self.ensureShapeHashCapacity(1);
            }
            shape.setHashed(true);
            self.insertShapeHash(shape);
            self.shape_hash_count += 1;
        } else {
            shape.setHashed(false);
        }
    }

    fn unlink(self: *Registry, shape: *Shape) void {
        if (shape.isHashed()) {
            self.removeShapeHash(shape);
            shape.setHashed(false);
            std.debug.assert(self.shape_hash_count != 0);
            self.shape_hash_count -= 1;
        }
    }

    noinline fn ensureShapeHashCapacity(self: *Registry, additional: usize) !void {
        if (self.shape_hash_buckets.len == 0) {
            const bucket_count = @as(usize, 1) << self.shape_hash_bits;
            self.shape_hash_buckets = try self.storage_allocator.alloc(?*Shape, bucket_count);
            @memset(self.shape_hash_buckets, null);
        }
        // qjs js_new_shape2 resizes BEFORE the load factor
        // reaches 1/2: `if (2 * (rt->shape_hash_count + 1) > rt->shape_hash_size)`.
        // Growing only at load factor 1 doubles the average registry bucket
        // chain that every transition-cache probe walks.
        if (2 * (self.shape_hash_count + additional) <= self.shape_hash_buckets.len) return;
        if (self.shape_hash_bits == 32) return;
        const next_bits = self.shape_hash_bits + 1;
        const bucket_count = @as(usize, 1) << next_bits;
        const next = try self.storage_allocator.alloc(?*Shape, bucket_count);
        errdefer self.storage_allocator.free(next);
        // Keep the non-owning cache small until the registry has enough
        // distinct shapes to fill the full table. Rehashing is already a
        // fallible allocation boundary; transition lookups stay allocation-free.
        if (self.transition_memo.len < transition_memo_size and self.shape_hash_count + additional > transition_memo_size) {
            const memo = try self.storage_allocator.alloc(TransitionMemo, transition_memo_size);
            @memset(memo, .{});
            self.transition_memo = memo;
        }
        @memset(next, null);
        // Re-link every hashed shape by walking the OLD buckets, not a separate
        // shapes array — faithful to qjs `resize_shape_hash`.
        const old_buckets = self.shape_hash_buckets;
        for (old_buckets) |bucket| {
            var current = bucket;
            while (current) |shape| {
                const sh_next = shape.registry_hash_next;
                const idx = hashIndex(shape.hash, next_bits);
                shape.registry_hash_next = next[idx];
                next[idx] = shape;
                current = sh_next;
            }
        }
        self.shape_hash_buckets = next;
        self.shape_hash_bits = next_bits;
        self.storage_allocator.free(old_buckets);
    }

    fn firstShapeWithHash(self: *Registry, hash: u32) ?*Shape {
        if (self.shape_hash_buckets.len == 0) return null;
        return self.shape_hash_buckets[hashIndex(hash, self.shape_hash_bits)];
    }

    fn insertShapeHash(self: *Registry, shape: *Shape) void {
        std.debug.assert(self.shape_hash_buckets.len != 0);
        const bucket = hashIndex(shape.hash, self.shape_hash_bits);
        const bucket_link = &self.shape_hash_buckets[bucket];
        shape.registry_hash_next = bucket_link.*;
        bucket_link.* = shape;
    }

    fn removeShapeHash(self: *Registry, shape: *Shape) void {
        // qjs shape_hash is singly-linked (quickjs.c `shape_hash_next`);
        // js_shape_hash_unlink re-walks the bucket rather than keeping a back
        // pointer. Re-walk the current-hash bucket, falling back to a full scan
        // if the shape was filed under a stale hash.
        if (!self.removeShapeHashFromBucket(shape, shape.hash)) self.removeShapeHashEverywhere(shape);
    }

    fn rehashShape(self: *Registry, shape: *Shape, old_hash: u32) void {
        if (old_hash == shape.hash) return;
        if (!shape.isHashed()) return;
        if (!self.removeShapeHashFromBucket(shape, old_hash)) {
            self.removeShapeHashEverywhere(shape);
        }
        self.insertShapeHash(shape);
    }

    /// `is_hashed` is exactly "this shape is linked in a bucket", and the
    /// count is exactly how many are.
    ///
    /// The invariant is maintained by stores in several link/unlink/relocate
    /// paths with no single owner, so it is checked rather than assumed.
    /// Two distinct errors, because the two halves break for different reasons
    /// and an audit that says only "corrupt" sends the reader to the wrong
    /// half: `ShapeHashLinkedButUnflagged` is a chained shape without its
    /// hashed flag; `ShapeHashCountMismatch` is a count that disagrees with
    /// the chains.
    pub const HashIndexError = error{
        ShapeHashLinkedButUnflagged,
        ShapeHashCountMismatch,
    };

    pub fn verifyHashIndex(self: *const Registry) HashIndexError!void {
        var linked: usize = 0;
        for (self.shape_hash_buckets) |bucket| {
            var cursor = bucket;
            while (cursor) |shape| : (cursor = shape.registry_hash_next) {
                if (!shape.isHashed()) return error.ShapeHashLinkedButUnflagged;
                linked += 1;
                // Also the loop bound: a bucket chain that closed on itself
                // would otherwise walk forever inside an audit.
                if (linked > self.shape_hash_count) return error.ShapeHashCountMismatch;
            }
        }
        if (linked != self.shape_hash_count) return error.ShapeHashCountMismatch;
    }

    fn removeShapeHashEverywhere(self: *Registry, shape: *Shape) void {
        if (self.shape_hash_buckets.len == 0) return;
        for (self.shape_hash_buckets) |*bucket| {
            var cursor: *?*Shape = bucket;
            while (cursor.*) |candidate| {
                if (candidate == shape) {
                    cursor.* = candidate.registry_hash_next;
                    candidate.registry_hash_next = null;
                    break;
                }
                cursor = &candidate.registry_hash_next;
            }
        }
    }

    fn removeShapeHashFromBucket(self: *Registry, shape: *Shape, hash: u32) bool {
        if (self.shape_hash_buckets.len == 0) return false;
        const bucket = &self.shape_hash_buckets[hashIndex(hash, self.shape_hash_bits)];
        var cursor: *?*Shape = bucket;
        while (cursor.*) |candidate| {
            if (candidate == shape) {
                cursor.* = candidate.registry_hash_next;
                candidate.registry_hash_next = null;
                return true;
            }
            cursor = &candidate.registry_hash_next;
        }
        return false;
    }
};

fn nextPowerOfTwo(value: usize) usize {
    var n: usize = 1;
    while (n < value) : (n *= 2) {}
    return n;
}

/// Bucket count that keeps the property hash table covering the property array,
/// mirroring qjs `resize_properties`: start from the
/// current hash size and double until it is at least `new_prop_size`. Keeping
/// `bucket_count >= prop_size` for every grow / clone means an appended property
/// (which lands at `prop_count <= prop_size`) is always representable in the
/// existing table without a rebuild — the hash never lags the props the way qjs
/// avoids by growing both in the same `resize_properties` call.
fn lockstepBucketCount(current_bucket_count: usize, new_prop_size: usize) usize {
    var hash_size = @max(current_bucket_count, initial_hash_size);
    while (hash_size < new_prop_size) : (hash_size *= 2) {}
    return hash_size;
}

pub fn initialHash(proto: ?*Object) u32 {
    // qjs shape_initial_hash folds BOTH halves of the
    // 64-bit prototype pointer into the seed:
    //   h = shape_hash(1, (uintptr_t)proto);
    //   if (sizeof(proto) > 4) h = shape_hash(h, (uint64_t)(uintptr_t)proto >> 32);
    const address: u64 = if (proto) |object| @intFromPtr(object) else 0;
    const low: u32 = @truncate(address);
    const high: u32 = @truncate(address >> 32);
    return shapeHash(shapeHash(1, low), high);
}

pub fn transitionHash(seed: u32, atom_id: atom.Atom, flags: u6) u32 {
    return shapeHash(shapeHash(seed, atom_id.raw()), flags);
}

pub fn hashIndex(hash: u32, bits: u6) u32 {
    std.debug.assert(bits > 0 and bits <= 32);
    const shift: u5 = @intCast(31 - (bits - 1));
    return hash >> shift;
}

pub inline fn propertyBucketIndex(atom_id: atom.Atom, mask: u32) usize {
    std.debug.assert(mask != no_property_hash);
    std.debug.assert(std.math.isPowerOfTwo(@as(usize, mask) + 1));
    return @intCast(atom_id.raw() & mask);
}

pub fn shapeHash(seed: u32, value: u32) u32 {
    return (seed +% value) *% 0x9e37_0001;
}

const std = @import("std");

test "shapes keep property atoms addressable after a transition" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const name_atom = try rt.internAtom("shapeProp");
    var first = try rt.shapes.createShape(rt, null);
    var second = try rt.shapes.createShape(rt, null);
    try rt.shapes.addProperty(rt, &first, name_atom, 0b000011);
    try rt.shapes.addProperty(rt, &second, name_atom, 0b000011);

    try std.testing.expect(first.isHashed());
    try std.testing.expectEqual(@as(usize, 1), first.prop_count);
    try std.testing.expect(rt.atoms.name(first.props()[0].atom_id) != null);
    try std.testing.expectEqual(
        hashIndex(first.hash, initial_shape_hash_bits),
        hashIndex(first.hash, rt.shapes.shape_hash_bits),
    );
}

test "shape shared bit and prototype transitions are tracked" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const name_atom = try rt.internAtom("shapeProtoProp");

    const proto_one = try Object.create(rt, class.ids.object, null);
    const proto_two = try Object.create(rt, class.ids.object, null);
    const shape_hash_baseline = rt.shapes.shape_hash_count;
    var first = try rt.shapes.createShape(rt, proto_one);
    var second = try rt.shapes.createShape(rt, proto_two);
    try rt.shapes.addProperty(rt, &first, name_atom, 0b000001);
    try rt.shapes.addProperty(rt, &second, name_atom, 0b000001);
    try std.testing.expect(first.proto != second.proto);

    try std.testing.expect(!first.isShared());
    first.markShared();
    try std.testing.expect(first.isShared());
    try std.testing.expect(!second.isShared());
    try std.testing.expectEqual(shape_hash_baseline + 2, rt.shapes.shape_hash_count);
}

test "restorePropertyLayout rebuilds a baseline layout after FAM relocation" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const flags: u6 = 0b000111; // data property: writable/enumerable/configurable
    const names = [_][]const u8{ "p0", "p1", "p2", "p3", "p4", "p5" };
    var atoms: [6]atom.Atom = undefined;
    for (names, 0..) |name, i| atoms[i] = try rt.internAtom(name);

    var shape = try rt.shapes.createShape(rt, null);
    // Six properties exceed the initial capacity (2), forcing at least one FAM
    // relocation (the shape pointer moves; addProperty threads &shape back).
    for (atoms) |a| try rt.shapes.addProperty(rt, &shape, a, flags);
    try std.testing.expectEqual(@as(u32, 6), shape.prop_count);
    try std.testing.expect(shape.prop_size >= 6); // grew past the initial capacity of 2

    // Snapshot a two-property baseline (mirrors the shared-test-engine reset
    // that restores the post-install global layout, dropping user-added props).
    var baseline = [_]Property{ shape.props()[0], shape.props()[1] };
    var baseline_hash = initialHash(null);
    baseline_hash = transitionHash(baseline_hash, atoms[0], flags);
    baseline_hash = transitionHash(baseline_hash, atoms[1], flags);

    try rt.shapes.restorePropertyLayout(rt, &shape, &baseline, baseline_hash, 0);

    try std.testing.expectEqual(@as(u32, 2), shape.prop_count);
    try std.testing.expectEqual(atoms[0], shape.props()[0].atom_id);
    try std.testing.expectEqual(atoms[1], shape.props()[1].atom_id);
    try std.testing.expectEqual(baseline_hash, shape.hash);
    // The rebuilt hash table resolves the retained properties (their buckets are
    // non-empty, so the bucket head is a real index).
    try std.testing.expect(shape.firstPropertyIndex(atoms[0]) != no_property_index);
    try std.testing.expect(shape.firstPropertyIndex(atoms[1]) != no_property_index);
    try std.testing.expect(rt.atoms.name(shape.props()[0].atom_id) != null);
}

test "shape registry create publishes hashed live shapes" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const hashed_baseline = rt.shapes.shape_hash_count;
    const live_baseline = rt.gc.liveCountKind(.shape);

    _ = try rt.shapes.createShape(rt, null);
    _ = try rt.shapes.createShape(rt, null);
    _ = try rt.shapes.createShape(rt, null);

    // Every created shape is both hashed and live (qjs counts hashed shapes only,
    // and zjs has no separate registry array — both are intrusive GC-list shapes).
    // Shapes are tracer-owned: they leave both counts only through a sweep.
    try std.testing.expectEqual(hashed_baseline + 3, rt.shapes.shape_hash_count);
    try std.testing.expectEqual(live_baseline + 3, rt.gc.liveCountKind(.shape));
}

test "shape registry hash grows and reuses object root shapes" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    try std.testing.expect(rt.shapes.transition_memo.len < transition_memo_size);
    var shapes: [transition_memo_size + 1]*Shape = undefined;
    for (&shapes) |*slot| {
        slot.* = try rt.shapes.createShape(rt, null);
    }
    try std.testing.expect(rt.shapes.shape_hash_buckets.len >= 128);
    try std.testing.expect(rt.shapes.shape_hash_bits > initial_shape_hash_bits);
    try std.testing.expectEqual(transition_memo_size, rt.shapes.transition_memo.len);

    const first = try rt.shapes.createObjectRoot(rt, null);
    const second = try rt.shapes.createObjectRoot(rt, null);
    try std.testing.expectEqual(first, second);
    try std.testing.expect(first.isShared());
}

test "createObjectRoot leftover reserved flag shares hashed proto roots" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const first = try rt.shapes.createObjectRoot(rt, null);
    const reserved_hit = try rt.shapes.createObjectRootReserved(rt, null);
    try std.testing.expectEqual(first, reserved_hit);
    try std.testing.expect(first.isShared());

    const proto = try Object.create(rt, class.ids.object, null);
    const live_before = rt.gc.liveCountKind(.shape);
    const reserved_miss = try rt.shapes.createObjectRootReserved(rt, proto);
    try std.testing.expect(!reserved_miss.header.metaConst().alloc_info.heap_accounted);
    try std.testing.expectEqual(live_before, rt.gc.liveCountKind(.shape));
    rt.shapes.publish(reserved_miss);
    try std.testing.expect(reserved_miss.header.metaConst().alloc_info.heap_accounted);
    try std.testing.expectEqual(live_before + 1, rt.gc.liveCountKind(.shape));
    const published = try rt.shapes.createObjectRoot(rt, proto);
    try std.testing.expectEqual(reserved_miss, published);
}

test "reserved object root shapes reuse only an exact property capacity" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const four = try rt.shapes.createObjectRootWithPropertyCapacity(rt, null, 4);
    const eight = try rt.shapes.createObjectRootWithPropertyCapacity(rt, null, 8);
    const four_again = try rt.shapes.createObjectRootWithPropertyCapacity(rt, null, 4);

    try std.testing.expectEqual(four, four_again);
    try std.testing.expect(four != eight);
    try std.testing.expectEqual(@as(u32, 4), four.prop_size);
    try std.testing.expectEqual(@as(u32, 8), eight.prop_size);
    try std.testing.expectEqual(4, four.hashBuckets().len);
    try std.testing.expectEqual(8, eight.hashBuckets().len);

    const four_object = try Object.createWithOwnPropertyCapacity(rt, class.ids.object, null, 4);
    const eight_object = try Object.createWithOwnPropertyCapacity(rt, class.ids.object, null, 8);
    try std.testing.expectEqual(@as(u32, 4), four_object.shape_ref.prop_size);
    try std.testing.expectEqual(@as(u32, 8), eight_object.shape_ref.prop_size);
}

test "ordinary object additions reuse transition shapes" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();

    const first = try Object.create(rt, class.ids.object, null);
    const second = try Object.create(rt, class.ids.object, null);

    const a = try rt.internAtom("shared_a");
    const b = try rt.internAtom("shared_b");

    try first.defineOwnProperty(rt, a, descriptor.Descriptor.data(JSValue.int32(1), .all));
    try first.defineOwnProperty(rt, b, descriptor.Descriptor.data(JSValue.int32(2), .all));
    try second.defineOwnProperty(rt, a, descriptor.Descriptor.data(JSValue.int32(3), .all));
    try second.defineOwnProperty(rt, b, descriptor.Descriptor.data(JSValue.int32(4), .all));

    try std.testing.expectEqual(first.shape_ref, second.shape_ref);
    try std.testing.expectEqual(@as(usize, 2), first.shape_ref.prop_count);
    try std.testing.expectEqual(@as(?i32, 1), (try first.getProperty(a)).as(.int));
    try std.testing.expectEqual(@as(?i32, 4), (try second.getProperty(b)).as(.int));
}

test "samePropertyPrefix ignores hash links and finds any atom or flag difference" {
    var a: [9]Property = undefined;
    var b: [9]Property = undefined;
    for (0..9) |i| {
        a[i] = .{ .hash_next = @intCast(i), .flags = @intCast(i % 7), .atom_id = atom.Atom.taggedInt(@intCast(i + 100)) };
        b[i] = a[i];
        b[i].hash_next = @intCast(8 - i);
    }
    for (0..10) |len| try std.testing.expect(Registry.samePropertyPrefix(a[0..len], b[0..len]));
    for (0..9) |pos| {
        var c = b;
        c[pos].flags +%= 1;
        try std.testing.expect(!Registry.samePropertyPrefix(a[0..9], c[0..9]));
        c = b;
        c[pos].atom_id = atom.Atom.taggedInt(@intCast(pos + 500));
        try std.testing.expect(!Registry.samePropertyPrefix(a[0..9], c[0..9]));
    }
}
