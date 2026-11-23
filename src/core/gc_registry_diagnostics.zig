//! The Registry's verification and statistics surface.
//!
//! Everything here READS the collector's state and writes nothing but the
//! statistics block. That is the whole reason it is one file: these are the
//! sixteen functions that legitimately reach across every group -- the pin
//! ledger, the intrusive lists, the morgue, the address registry, the block
//! heap -- and having them in `gc.zig` made cross-group access look like the
//! norm rather than the exception it is.
//!
//! The functions take `*Registry` as their first parameter and are aliased
//! back into `Registry`'s declaration namespace, so every existing
//! `rt.gc.verifyX()` call site is unchanged.

const native_alloc = @import("../runtime_alloc.zig");
const std = @import("std");
const JSRuntime = @import("../runtime.zig").JSRuntime;

const gc = @import("gc.zig");
const gc_trace_stw = @import("gc_trace_stw.zig");
const carrier = @import("gc_carrier.zig");
const reinterpret = @import("reinterpret.zig").reinterpret;
const gc_space = @import("gc_space.zig");
const object = @import("object.zig");
const shape = @import("shape.zig");
const class = @import("class.zig");
const registry_lists = @import("gc_registry_lists.zig");
const property = @import("property.zig");
const representation = @import("gc_representation_constants.zig");

const Registry = gc.Registry;
const Header = gc.Header;
const GcKind = gc.GcKind;
const InvariantError = gc.InvariantError;
const CollectionError = gc.CollectionError;
const CollectionResult = gc.CollectionResult;
const PauseDistribution = gc.PauseDistribution;
const Stats = gc.Stats;
const DetailedStats = gc.DetailedStats;
const pause_sample_capacity = gc.pause_sample_capacity;
const heapByteSizeFromHeader = Registry.heapByteSizeFromHeader;
const verifyCircularHeaderList = registry_lists.verifyCircularHeaderList;
const verifyMetadataSemantics = gc.verifyMetadataSemantics;
const isTracerOwnedKind = Registry.isTracerOwnedKind;
const construction_pin_count = gc.construction_pin_count;
const trace_remembered_mask = gc.trace_remembered_mask;
const kindIsOwnedStorageCell = gc.kindIsOwnedStorageCell;
const isBlockCellHeader = Registry.isBlockCellHeader;
const trace_object_shape_summary_mask = gc.trace_object_shape_summary_mask;
const metadata_prefix_size = gc.metadata_prefix_size;
const headerCondemned = gc.headerCondemned;
const kindIsBlockCellKind = gc.kindIsBlockCellKind;
const BlockHeapMod = @import("gc_block_heap.zig");
const HeapAccountingOracle = gc.HeapAccountingOracle;
const AllocationHandle = gc.AllocationHandle;
const CarrierLifecycleState = gc.CarrierLifecycleState;

/// Percentiles over the retained round durations, or null if no round has
/// completed. Sorts a stack copy: this is a diagnostic call, not a hot
/// path, and sorting in place would reorder the live ring.
pub fn pauseDistribution(self: *const Registry) ?PauseDistribution {
    const retained = @min(self.stats.pause_sample_count, pause_sample_capacity);
    if (retained == 0) return null;
    var scratch: [pause_sample_capacity]u64 = undefined;
    @memcpy(scratch[0..retained], self.stats.pause_samples[0..retained]);
    const window = scratch[0..retained];
    // Percentiles depend only on value order; equal samples have no
    // identity, so the large stable block-sort implementation buys no
    // observable behavior on this cold diagnostic path.
    std.sort.heap(u64, window, {}, std.sort.asc(u64));
    return .{
        .samples = self.stats.pause_sample_count,
        .p50_ns = window[gc.generation.State.percentileIndex(retained, 50)],
        .p95_ns = window[gc.generation.State.percentileIndex(retained, 95)],
        .p99_ns = window[gc.generation.State.percentileIndex(retained, 99)],
        .max_ns = window[retained - 1],
    };
}

pub const HeapSpaceSnapshot = struct {
    heap_live_bytes: usize = 0,
    old_live_bytes: usize = 0,
    large_object_bytes: usize = 0,
    old_count: usize = 0,
    large_count: usize = 0,
};

/// Cold logical-space census. Production publication/free keep no byte
/// ledger: live containers, condemned buckets, and explicit in-finalizer
/// lifecycle slots are the accounting authority, and each header's real
/// allocation size is classified against the current immutable policy.
fn deriveHeapSpaceSnapshot(self: *const Registry, rt: *const JSRuntime) HeapSpaceSnapshot {
    gc.noteHeapWalk();
    var derived: HeapSpaceSnapshot = .{};
    var iterator = self.heapAccountingIterator();
    while (iterator.next()) |header| {
        const bytes = heapByteSizeFromHeader(rt, header);
        derived.heap_live_bytes +|= bytes;
        if (self.isLargeAllocation(bytes)) {
            derived.large_object_bytes +|= bytes;
            derived.large_count +|= 1;
        } else {
            derived.old_live_bytes +|= bytes;
            derived.old_count +|= 1;
        }
    }
    return derived;
}

pub fn counterSnapshot(self: *const Registry, rt: *const JSRuntime) Stats {
    return .{
        .peak_allocated_bytes = if (native_alloc.diagnostic_accounting_enabled) rt.allocation_diagnostics.peak_allocated_bytes + @sizeOf(JSRuntime) + @sizeOf(Registry) + @sizeOf(@import("atom.zig").AtomTable) + @sizeOf(class.Table) + @sizeOf(shape.Registry) else 0,
        .external_bytes = self.stats.external_bytes,
        .external_untracked_bytes = self.stats.external_untracked_bytes,
        .peak_external_bytes = self.stats.peak_external_bytes,
        .external_alloc_count = self.stats.external_alloc_count,
        .external_free_count = self.stats.external_free_count,
        .external_token_count = self.external.count(),
        .external_token_bytes = self.external.totalBytes(),
        .external_invalid_release_count = self.stats.external_invalid_release_count,
        .allocation_debt = self.stats.allocation_debt,
        .collections = self.stats.collections,
        .major_gc_count = self.stats.cycle_gc_count,
        .major_gc_time_ns = self.stats.cycle_gc_time_ns,
        .last_collection_time_ns = self.stats.last_collection_time_ns,
        .major_phase = self.scheduler.major_phase,
        .failed_collections = self.stats.failed_collections,
        .last_failure = self.stats.last_failure,
        .freed_objects = self.stats.freed_objects,
        .pinned_cell_count = self.pins.count(),
        .gc_request_count = self.stats.gc_request_count,
        .pending_major = self.scheduler.major_request != null,
        .pending_request_reason = if (self.scheduler.major_request) |request| request.reason else null,
        .pending_request_urgency = if (self.scheduler.major_request) |request| request.urgency else null,
        .last_request_reason = self.stats.last_request_reason,
    };
}

pub fn statsSnapshot(self: *const Registry, rt: *const JSRuntime) DetailedStats {
    const heap = deriveHeapSpaceSnapshot(self, rt);
    return .{
        .counters = self.counterSnapshot(rt),
        .heap_live_bytes = heap.heap_live_bytes,
        .old_live_bytes = heap.old_live_bytes,
        .large_object_bytes = heap.large_object_bytes,
        .old_count = heap.old_count,
        .large_count = heap.large_count,
    };
}

/// Register a freshly allocated header whose prefix and intrusive links are
/// already initialized. Typed runtime cell allocations plus their owning
/// constructors provide this invariant, avoiding duplicate hot-path stores.
/// Cross-module representation audit for Object's direct property pointer
/// and allocation-layout marker. This is deliberately a whole-heap audit,
/// never a property-access branch: construction/free, Shape capacity, and
/// block-cell sizing meet here without taxing the paths they protect.
/// Condemned-by-this-cycle test that is valid for every population: the
/// doomed bit for a block cell, the mark-epoch stamp for everything else.
fn ownerCondemned(header: *const Header) bool {
    if (isBlockCellHeader(header)) {
        const block = BlockHeapMod.Block.fromCellTrusted(@intFromPtr(header) - metadata_prefix_size);
        const index = block.cellIndexInterior(@intFromPtr(header)) orelse return false;
        return block.isDoomed(index);
    }
    return headerCondemned(header);
}

pub fn verifyObjectPropertyStorageLayouts(self: *const Registry, rt: *JSRuntime) InvariantError!void {
    var iterator = self.objectIterator(.all);
    while (iterator.next()) |header| {
        if (header.metaConst().flags.kind != .object) continue;
        // A corpse condemned by the cycle this audit closes is still
        // published (destruction runs after the audit), but its storage may
        // already be gone: a dead array's element EXTENT is returned by the
        // synchronous `sweepExtents` at finish, ahead of the owner's own
        // bitmap reclaim. Only a live owner owes the invariant. Block cells
        // are condemned in the doomed bitmap without a header stamp (S4-d),
        // so the test is the bitmap for them and the stamp for the rest.
        // (pdfjs under the arena audit tripped this on a 6035-element
        // array, deterministically in one code layout, 2026-09-05.)
        if (ownerCondemned(header)) continue;
        const owner = object.Object.fromHeaderConst(header);
        const slots2 = owner.hasInlineSlots();
        const storage = owner.prop_values;
        if (@intFromPtr(storage) & (@alignOf(property.Entry) - 1) != 0)
            return error.MisalignedPropertyStorage;

        const has_trailing_allocation = slots2;
        if (has_trailing_allocation) {
            if (owner.class_id != class.ids.object) return error.InvalidTrailingPropertyClass;
            if (owner.propertyStorageIsInline() and
                (owner.shape_ref.prop_size == 0 or
                    owner.shape_ref.prop_size > owner.inlineCapacity()))
            {
                return error.InvalidTrailingPropertyCapacity;
            }
        } else if (owner.propertyStorageIsInline()) {
            return error.InvalidTrailingPropertyLayout;
        }
        // TGC S4-c: a slots2 body's arm word IS its payload slot, so a
        // payload-bearing slots2 object must have spilled its property
        // storage out of line first (`spillInlinePropertyStorageForPayload`).
        // Inline storage plus a payload means the payload pointer and the
        // first property entry are the same eight bytes.
        if (slots2 and owner.flags.class_payload_kind != .none and
            owner.propertyStorageIsInline())
        {
            return error.InvalidSlots2PayloadOwner;
        }
        if (owner.shape_ref.prop_count != 0 and !owner.hasPropertyStorage())
            return error.MissingObjectPropertyStorage;
        // TGC S4-b: an EXTERNAL property buffer is a `.property_storage`
        // GC cell, so the pointer must land on a published cell of that
        // kind. This is the audit that catches an install that skipped
        // `createPropertyStorageCell` (a raw `allocNative` buffer has no
        // prefix, so the sweep would read a neighbouring allocation's
        // bytes as a header).
        if (owner.propertyStoragePointerIsExternal(storage)) {
            const cell_header: *const Header = @ptrCast(@alignCast(storage));
            if (!self.containsHeader(cell_header)) {
                std.debug.print("DIAG dangling owner={x} o_nursery={} o_block={} o_marked={} o_young={} | cell={x} c_nursery={} c_block={} c_accounted={} c_kind={d}\n", .{
                    @intFromPtr(header),
                    header.metaConst().alloc_info.nursery,
                    isBlockCellHeader(header),
                    self.headerMarked(header),
                    header.metaConst().flags.young,
                    @intFromPtr(cell_header),
                    cell_header.metaConst().alloc_info.nursery,
                    isBlockCellHeader(cell_header),
                    cell_header.metaConst().alloc_info.heap_accounted,
                    @backingInt(cell_header.metaConst().flags.kind),
                });
                return error.DanglingPropertyStorageCell;
            }
            if (cell_header.metaConst().flags.kind != .property_storage)
                return error.InvalidPropertyStorageKind;
        }
        // The dense element buffer answers the same two questions. Same
        // arm-derived predicate as the trace (Q21): a cell the arm names
        // must be published whether or not the owner is in dense mode.
        if (owner.denseArmNamesStorageCell()) {
            const cell_header: *const Header =
                @ptrCast(@alignCast(owner.arrayArm().*.values));
            if (!self.containsHeader(cell_header)) {
                // Name the owner: the audit fires long after the write
                // that caused it, and the class is the first clue to
                // which adoption path forgot its barrier.
                // The cell may be unmapped memory by now: name it, do not
                // read it.
                std.debug.print("gc: PROPERTY STORAGE AUDIT: array owner class={d} fast_array={} capacity={d} young={} cell=0x{x}\n", .{
                    owner.class_id,
                    owner.flags.fast_array,
                    owner.arrayArm().*.capacity,
                    header.metaConst().flags.young,
                    @intFromPtr(cell_header),
                });
                return error.DanglingArrayStorageCell;
            }
            if (cell_header.metaConst().flags.kind != .array_storage)
                return error.InvalidArrayStorageKind;
        }
        if (owner.shape_ref.prop_count > owner.shape_ref.prop_size)
            return error.InvalidTrailingPropertyCapacity;

        if (isBlockCellHeader(header)) {
            const cell = @intFromPtr(header) - metadata_prefix_size;
            const block = BlockHeapMod.Block.fromCellTrusted(cell);
            const wanted = metadata_prefix_size + owner.allocationSize(rt);
            if (block.cell_size < wanted)
                return error.UndersizedTrailingObjectCell;
            // obj64 ③: the cell width is now a function of `class_id`,
            // and alloc and free each compute it independently. A cell
            // that is merely BIG ENOUGH is not enough: it means the two
            // sides disagreed, and the free will hand the allocator a
            // size class the alloc never took. Demand the exact class.
            const wanted_class = gc_space.classIndexForPayload(wanted) orelse
                return error.ObjectCellSizeClassMismatch;
            const actual_class = gc_space.classIndexForPayload(block.cell_size) orelse
                return error.ObjectCellSizeClassMismatch;
            if (wanted_class != actual_class)
                return error.ObjectCellSizeClassMismatch;
        }
    }
}

/// Account a completed minor. Never `completeMajor`: a minor neither enters
/// the major pause ring nor resets the growth threshold.
pub fn recordMinor(self: *Registry, result: CollectionResult) void {
    self.stats.collections += 1;
    // Tracked separately from the major distribution: a minor
    // is judged on being short, and averaging it with
    // whole-heap pauses hides exactly that.
    //
    // Counted whether or not it reclaimed anything. A minor
    // that frees nothing is the EXPENSIVE case, not a
    // non-event: it walked its roots and every remembered
    // owner and came back empty. Pricing those at zero made
    // the panel report `minor pause mean 0 ns, max 0 ns` for a
    // run that performed 320 of them, which is precisely the
    // shape anyone optimising the minor needs to see.
    self.generation.recordMinorPause(
        Registry.markQueueAllocator(),
        result.duration_ns,
        gc_trace_stw.detailed_reports,
    );
    // TGC S2-h1 (2). The aged-decommit policy used to be
    // driven from major boundaries alone. S2-g took pdfjs
    // from 908 majors to 24, so the block decommit and the
    // empty-medium-superblock release stopped being offered
    // ~884 times per run and maxrss rose 31% (raytrace 33%)
    // on a live set that had FALLEN -- a superblock high
    // water mark, not retained garbage.
    //
    // A minor is now the same boundary: cells and medium
    // extents are exactly what it frees. Nothing about the
    // policy changes -- `releaseFreeBlockPages` keeps its own
    // 100 ms period gate and both idle gates
    // (`decommit_min_idle_ns`, `medium_release_min_idle_ns`)
    // -- so this only stops the offers from being withheld.
    // The caller measured `duration_ns` before this call, so
    // the release is not part of the pause it reports. It also advances `Heap.clock_ns`, which is what makes
    // the idle gates measure real idleness again instead of
    // ageing against a clock that only ticked 24 times.
    const now_ns = gc.schedulingNanos();
    _ = self.block_heap.releaseFreeBlockPages(now_ns);
    self.block_heap.trimProcessHeapIfDue(now_ns, gc.schedulingNanos);
    // A minor that precedes a major in the same poll contributes
    // its reclaim to the freed account but never its time to the
    // major's pause ring.
    if (result.freed_objects > 0) {
        self.stats.last_failure = .none;
        self.stats.freed_objects +|= result.freed_objects;
    }
}

/// Close a successful major: pause accounting, cycle end, the next growth
/// threshold, and the aged-decommit offer (explicit, urgent and small-heap
/// floor collections would otherwise age free blocks forever).
pub fn completeMajor(self: *Registry, result: CollectionResult) void {
    self.stats.last_failure = .none;
    self.stats.last_collection_time_ns = result.duration_ns;
    self.stats.cycle_gc_count +|= 1;
    self.stats.cycle_gc_time_ns +|= result.duration_ns;
    self.stats.freed_objects +|= result.freed_objects;
    recordPauseSample(self, result.duration_ns);
    self.scheduler.endMajorCycle();
    self.resetGrowthThreshold();
    const now_ns = gc.schedulingNanos();
    if (self.pacer.enabled) {
        const live = self.heap_budget.bytes;
        const rule = self.heap_budget.gc_threshold;
        const floor = @min(rule, live +| gc.small_heap_major_headroom_bytes);
        const paced = self.pacer.endMajor(now_ns, live, rule, floor);
        if (paced < rule) self.stats.threshold_paced_hits +|= 1;
        self.heap_budget.gc_threshold = paced;
    }
    _ = self.block_heap.releaseFreeBlockPages(now_ns);
    self.block_heap.trim_due = true;
    self.block_heap.trimProcessHeapIfDue(now_ns, gc.schedulingNanos);
}

/// Close a failed major and ask for a retry.
pub fn failMajor(self: *Registry, err: CollectionError) void {
    self.stats.failed_collections += 1;
    self.stats.last_failure = switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.PayloadMarkFailed => .payload_mark_failed,
    };
    self.scheduler.endMajorCycle();
    self.requestGC(.collection_failed, .soon);
}

pub fn resetGrowthThreshold(self: *Registry) void {
    // qjs's rule (js_trigger_gc after JS_RunGC, quickjs.c) is
    // threshold = malloc_size + (malloc_size >> 1). The tracer uses 2x, and
    // the divergence is deliberate: qjs's 1.5x governs a CYCLE collector
    // running over a heap where refcounting has already freed every acyclic
    // object, so each round handles residue. A tracer must trace the whole
    // live set to free anything at all -- the cost of a collection is
    // proportional to what survives, not to what dies -- so the same
    // constant buys far less allocation per whole-heap trace (splay paid ~41
    // whole-heap majors at 1.5x).
    // JSC's precedent for a full-tracing heap is a growth factor of 2 on
    // small heaps (smallHeapGrowthFactor, OptionsList.h:219; "small" is
    // heap < 25% of RAM). The factor here was 1.75 while 1.3 capped
    // cycle peak/live at 1.8; the owner renegotiated that cap to 2.0 on
    // 2026-08-29 (ABBA n=16 pricing: splay cycles -7.25%, six-benchmark
    // geomean 0.9867, peak RSS +10-13%).
    // Steady-state cycle peak/live equals this factor by construction,
    // so the constant and the 1.3 cap must move together.
    // From 2026-11-16 to 2026-11-23 a live heap of 32 MiB or more grew by
    // 2.5x (splay -6.5% and json-parse-inspector -8.6% in time for +22% peak
    // RSS). The owner's goal since is memory at QuickJS's level, and the
    // pacer now lowers the threshold wherever a major is cheap, so what the
    // tier still decided was the workloads where it is not, and the step a
    // growing heap takes: one factor again. Measured over 56 JetStream
    // cases: time +0.4% and peak RSS -0.5% in the mean, all of it in three
    // cases: splay 326 -> 252 MB for +17% time (0.92x QuickJS), threejs
    // 492 -> 367 MB for +4.5%, json-parse-inspector 130 -> 116 MB for +3%.
    // docs/gc-invariants.md "Major pacing".
    const live_now = self.heap_budget.bytes;
    const grown = std.math.add(usize, live_now, live_now) catch std.math.maxInt(usize);
    // ...plus room for one nursery. Half of a small live set is less than
    // a nursery, and since the threshold is tested before a minor is
    // offered, such a threshold would be crossed first every time and
    // every collection would be a major. raytrace lives in 288KB, so the
    // qjs rule alone gives it 144KB of headroom to fill a nursery that
    // wants an order of magnitude more.
    const headroom = gc.small_heap_major_headroom_bytes;
    const floored = std.math.add(usize, self.heap_budget.bytes, headroom) catch std.math.maxInt(usize);
    self.heap_budget.gc_threshold = @max(grown, floored);
    // Both rules add to the live set, so the threshold can never sit below
    // it: a threshold under the heap budget would make the very next
    // heap allocation trigger a collection.
    std.debug.assert(self.heap_budget.gc_threshold >= self.heap_budget.bytes);
    // Which rule set the cadence. Without this the claim "raytrace's
    // majors are paced by the floor, not by growth" stays an inference
    // from arithmetic; with it, it is a reading.
    if (floored > grown) {
        self.stats.threshold_floor_hits +|= 1;
    } else {
        self.stats.threshold_growth_hits +|= 1;
    }
    self.resetAllocationDebt();
}

fn recordPauseSample(self: *Registry, duration_ns: u64) void {
    self.stats.pause_samples[self.stats.pause_sample_cursor] = duration_ns;
    self.stats.pause_sample_cursor = (self.stats.pause_sample_cursor + 1) % pause_sample_capacity;
    self.stats.pause_sample_count +|= 1;
}

pub fn verifyIntrusiveList(self: *Registry) InvariantError!void {
    try verifyAuxiliaryIntrusiveLists(self);
    _ = try verifyCircularHeaderList(&self.lists.objects, null, true);

    var saw_young_head = false;
    const sentinel = &self.lists.objects.sentinel;
    var current = sentinel.next_non_object;
    var previous: *Header = sentinel;
    while (current) |h| {
        if (h == sentinel) break;
        // The young set is exactly the suffix starting at
        // `young_head`. Checking membership alone is not enough: a
        // stranded anchor whose slab has been recycled points at a
        // live list member again, so "found it" proves nothing. The
        // suffix shape does prove it -- a recycled anchor lands in
        // the wrong place and one of the two halves fails.
        if (self.lists.young_head == h) {
            if (self.lists.young_predecessor != previous) return error.DanglingYoungHead;
            saw_young_head = true;
        }
        const is_young = h.metaConst().flags.young;
        if (self.lists.young_head != null) {
            if (!saw_young_head and is_young) return error.DanglingYoungHead;
            if (saw_young_head and !is_young) return error.DanglingYoungHead;
        } else if (is_young) return error.DanglingYoungHead;
        if (!isTracerOwnedKind(h) or h.metaConst().flags.kind == .object)
            return error.CorruptGcList;
        {
            const state = h.metaConst().lifetime;
            if (state.flags.reserved != 0 or state.mark_epoch > self.marking.header_epoch)
                return error.InvalidHeaderState;
            // Every list member is an eligible carrier (the range gate is
            // the cycle-candidate set), so bit7 is legitimately theirs;
            // only the Object-owned low seven bits must be clear here.
            if (h.metaConst().flags.kind != .object and
                state.object_shape_summary & trace_object_shape_summary_mask != 0)
                return error.InvalidHeaderState;
        }
        // No "mark bit left set" check here: sticky generations keep a
        // survivor's mark bit between collections as the record of "this
        // is old now" (§8.2), so a set mark outside a collection is normal.
        const next = h.nextNonObject() orelse return error.CorruptGcList;
        previous = h;
        current = next;
    }
    // Free-standing check rather than an assert at each detach: the walk
    // above is already paying for the traversal, and a stale anchor is
    // only observable as a crash one collection later.
    if (self.lists.young_head != null and !saw_young_head) return error.DanglingYoungHead;
    if (self.lists.young_head == null and self.lists.young_predecessor != null) return error.DanglingYoungHead;

    const nonblock_items = if (self.nonblock_objects) |authority|
        authority.items.items
    else
        &.{};
    for (nonblock_items, 0..) |header, index| {
        const meta = header.metaConst();
        if (meta.flags.kind != .object or isBlockCellHeader(header) or
            !meta.alloc_info.heap_accounted or headerCondemned(header))
        {
            return error.CorruptNonBlockObjectAuthority;
        }
        for (nonblock_items[0..index]) |previous_object| {
            if (previous_object == header) return error.CorruptNonBlockObjectAuthority;
        }
    }
}

fn verifyAuxiliaryIntrusiveLists(self: *Registry) InvariantError!void {
    var doomed_nodes: usize = 0;
    for (&self.morgue.by_kind, 0..) |*head, kind_index| {
        const kind: GcKind = @fromBackingInt(@intCast(kind_index));
        if (kind == .object and !head.isEmpty())
            return error.CorruptNonBlockObjectAuthority;
        doomed_nodes += try verifyCircularHeaderList(head, kind, false);
    }

    if (self.nonblock_objects) |authority| {
        const live = authority.items.items;
        const doomed = authority.doomed.items;
        for (doomed, 0..) |header, index| {
            const meta = header.metaConst();
            if (meta.flags.kind != .object or isBlockCellHeader(header) or
                !meta.alloc_info.heap_accounted or !headerCondemned(header))
            {
                return error.CorruptNonBlockObjectAuthority;
            }
            for (live) |candidate| if (candidate == header)
                return error.CorruptNonBlockObjectAuthority;
            for (doomed[0..index]) |candidate| if (candidate == header)
                return error.CorruptNonBlockObjectAuthority;
        }
    }

    const block_doomed = self.block_heap.doomed_blocks != null;
    const doomed_objects = if (self.nonblock_objects) |authority|
        authority.doomed.items.len != 0
    else
        false;
    if ((doomed_nodes != 0 or block_doomed or doomed_objects) and self.hot.phase != .tracer_destroy) {
        return error.DoomedPendingMismatch;
    }
}

/// Check the reserved pin-ledger entries that protect detached generator
/// shells. The sentinel must never bless a published, non-block, partially
/// initialized, or wrong-class header as the BlockHeap publication
/// exception.
pub fn verifyConstructionRoots(self: *const Registry) InvariantError!void {
    for (self.pins.pinCounts()) |pin_count| {
        if (pin_count == construction_pin_count) return error.ConstructionRootStateMismatch;
    }
    for (self.pins.constructionRoots()) |header| {
        if (!self.pins.isConstructionRoot(header)) {
            return error.ConstructionRootStateMismatch;
        }
        try verifyMetadataSemantics(header.metaConst(), .object, .construction_block_object);
    }
}

fn verifyPublishedHeaderRepresentation(
    self: *const Registry,
    header: *const Header,
    expected_kind: ?GcKind,
) InvariantError!void {
    const meta = header.metaConst();
    const kind = expected_kind orelse meta.flags.kind;
    verifyMetadataSemantics(meta, kind, .registry_published) catch |err| {
        std.debug.print(
            "gc: REPRESENTATION HEADER population={s} header=0x{x} kind={s} size_class={d} " ++
                "alloc_info=0x{x:0>2} flags=0x{x:0>2} lifetime=0x{x:0>8} error={s}\n",
            .{
                if (expected_kind == null) "live" else "doomed",
                @intFromPtr(header),
                @tagName(kind),
                meta.size_class,
                @as(u8, @bitCast(meta.alloc_info)),
                @as(u8, @bitCast(meta.flags)),
                reinterpret(u32, meta.lifetime),
                @errorName(err),
            },
        );
        return err;
    };

    if (kind == .object) {
        const owner = object.Object.fromHeaderConst(header);
        if (!owner.traceShapeSummaryMatches())
            return error.ObjectShapeSummaryMismatch;
    }
    // bit=1 => map=1, for EVERY carrier that leases the bit (audit §10).
    // Keeping this outside the `.object` arm is the point of the widening:
    // a cache bit no auditor can see is a cache bit with no soundness
    // evidence behind it, and `.shape`/`.var_ref` are where the traffic is.
    const cached = meta.lifetime.object_shape_summary & trace_remembered_mask != 0;
    if (cached and !self.generation.remembered.contains(@intFromPtr(header)))
        return error.RememberedCacheWithoutOwner;

    const cell_addr = @intFromPtr(header) - metadata_prefix_size;
    const physical_block = self.block_heap.blockOf(@ptrFromInt(cell_addr));
    const stamped_block = meta.alloc_info.block_size_idx == representation.block_cell_size_class;
    if ((physical_block != null) != stamped_block)
        return error.RepresentationAllocationCarrierMismatch;
    if (physical_block) |block| {
        if (!kindIsBlockCellKind(kind))
            return error.RepresentationAllocationCarrierMismatch;
        const actual_index = block.cellIndex(cell_addr) orelse
            return error.RepresentationCellIndexMismatch;
        if (meta.size_class != actual_index or !block.cellAllocated(actual_index))
            return error.RepresentationCellIndexMismatch;
    }
}

/// Whole-runtime representation audit.  It covers both publication
/// populations: the ordinary list plus bitmap-enumerated block cells, and
/// the non-block doomed buckets that have been detached from that list but
/// whose prefixes remain live until destruction finishes. Call only
/// at stable boundaries: remembered-map retirement clears each carrier's
/// cache bit before clearing the map, so the two representations must agree
/// in both directions whenever this checker runs.
pub fn verifyRepresentationInvariants(self: *const Registry) InvariantError!void {
    var live = self.objectIterator(.all);
    while (live.next()) |header| {
        try verifyPublishedHeaderRepresentation(self, header, null);
    }
    for (&self.morgue.by_kind, 0..) |*head, kind_index| {
        const expected: GcKind = @fromBackingInt(@intCast(kind_index));
        var cursor = head.sentinel.next_non_object;
        while (cursor) |header| {
            if (header == &head.sentinel) break;
            try verifyPublishedHeaderRepresentation(self, header, expected);
            cursor = header.nextNonObject();
        }
    }
    if (self.nonblock_objects) |authority| {
        for (authority.doomed.items) |header| {
            try verifyPublishedHeaderRepresentation(self, header, .object);
        }
    }
    var remembered = self.generation.rememberedIterator();
    while (remembered.next()) |addr| {
        const header: *Header = @ptrFromInt(addr.*);
        if (!self.address_registry.containsHeader(header))
            return error.RememberedOwnerNotLive;
        // map=1 => bit=1, the other direction. Widened with the cache
        // itself: an eligible resident whose bit is clear is precisely
        // the state that makes `forgetUnremembered` strand a dangling
        // address, so the checker must cover every leasing kind.
        if (header.metaConst().lifetime.object_shape_summary & trace_remembered_mask == 0) {
            return error.RememberedOwnerMissingCache;
        }
    }
}

/// Check the sticky-generation census and remembered-owner roots at a
/// stable collection boundary. A stale remembered address is dereferenced
/// by the next minor; an under-count silently postpones that minor.
pub fn verifyGenerationInvariants(self: *Registry) InvariantError!void {
    var actual_young: usize = 0;
    var actual_trigger: usize = 0;
    var young = self.objectIterator(.young);
    while (young.next()) |header| {
        actual_young += 1;
        if (!kindIsOwnedStorageCell(header.metaConst().flags.kind)) actual_trigger += 1;
    }
    // The extent half of the young set is in no young carrier, so the
    // iterator above cannot see it (`markPublishedYoungClassified`).
    // Count it from the extent tables rather than from
    // `Heap.young_extents`, which tolerates stale/duplicate bases.
    var extents = self.block_heap.extentKeys();
    while (extents.next()) |base| {
        const header: *const Header = @ptrFromInt(base + metadata_prefix_size);
        if (header.metaConst().flags.young) {
            actual_young += 1;
            if (!kindIsOwnedStorageCell(header.metaConst().flags.kind)) actual_trigger += 1;
        }
    }
    if (actual_young != self.generation.stats.young_count) return error.YoungCountMismatch;
    // The trigger census is what schedules minors, so a drift in it is a
    // scheduling bug that no other checker would see (S4-f (1)).
    if (actual_trigger != self.generation.stats.young_trigger_count) return error.YoungCountMismatch;
    var remembered = self.generation.remembered.keyIterator();
    while (remembered.next()) |addr| {
        const header: *Header = @ptrFromInt(addr.*);
        if (!self.address_registry.containsHeader(header)) return error.RememberedOwnerNotLive;
        if (header.metaConst().flags.young) return error.RememberedOwnerYoung;
    }
}

/// A successful major commit must close the trace-coupled retirement
/// transaction and leave no survivor in the young population.
pub fn verifyMajorRetirementCommit(self: *Registry) InvariantError!void {
    if (self.generation.major_retirement != .clean or
        self.lists.young_head != null or
        self.lists.young_predecessor != null or
        self.generation.stats.young_count != 0)
    {
        return error.RetirementStateMismatch;
    }
    // The remembered set is empty too, except for the holders of objects a
    // pin kept in the nursery: those objects are still young, in no census,
    // and their old holders were remembered again after the commit
    // (`Collector.rememberHoldersOfRetained`).
    if (self.generation.remembered.count() != 0 and self.nursery.liveBytes() == 0) {
        return error.RetirementStateMismatch;
    }
    if (self.block_heap.young_blocks != null) return error.RetirementStateMismatch;
    // `clearYoungState` promotes and empties the extent half of the
    // young set; a leftover entry is a young extent nothing will ever
    // retire (the state the lane-C audit found).
    if (self.block_heap.young_extents.items.len != 0) return error.RetirementStateMismatch;
    var survivors = self.objectIterator(.all);
    while (survivors.next()) |header| {
        if (!header.metaConst().flags.young) continue;
        if (self.headerMarked(header) or self.headerIsPinned(header)) {
            return error.RetirementYoungSurvivor;
        }
    }
}

pub fn verifyHeapAccounting(self: *const Registry, rt: *JSRuntime) InvariantError!void {
    if (comptime carrier.audit_enabled) {
        self.cell_storage.extent_identity.verify() catch return error.CarrierOldNewMismatch;
    }
    if (comptime carrier.audit_enabled) {
        self.cell_storage.extent_lifecycle.verify() catch return error.CarrierOldNewMismatch;
    }
    if (comptime carrier.audit_enabled) {
        self.block_heap.verifyGenerationAuthority() catch return error.CarrierOldNewMismatch;
    }
    // The extent page index is what makes a conservative candidate
    // resolve to a >128-byte string; a hole in it drops a live root.
    self.block_heap.verifyExtentPageIndex() catch return error.CarrierOldNewMismatch;
    // The medium free-run buckets are the allocator's only view of
    // free page runs. A run cached above the bitmap's truth hands the
    // same pages to two extents.
    self.block_heap.verifyMediumBuckets() catch return error.CarrierOldNewMismatch;
    if (comptime carrier.audit_enabled) {
        self.block_heap.verifyLifecycleAuthority() catch return error.CarrierOldNewMismatch;
        self.block_heap.verifyAccountingCellsAllowing(
            representation.block_cell_size_class,
            @as(u3, @intCast(@backingInt(GcKind.object))),
            .{
                .context = @ptrCast(self),
                .classify = Registry.blockCellAccountingAllowance,
            },
        ) catch return error.MissingHeapAllocation;
    }

    var heap_live_bytes: usize = 0;
    var old_live_bytes: usize = 0;
    var large_object_bytes: usize = 0;

    var iterator = self.heapAccountingIterator();
    while (iterator.next()) |header| {
        if (!header.metaConst().alloc_info.heap_accounted) return error.MissingHeapAllocation;
        const bytes = heapByteSizeFromHeader(rt, header);
        if (bytes == 0) return error.MissingHeapAllocation;
        const is_large = self.isLargeAllocation(bytes);
        heap_live_bytes = std.math.add(usize, heap_live_bytes, bytes) catch std.math.maxInt(usize);
        if (is_large) {
            large_object_bytes = std.math.add(usize, large_object_bytes, bytes) catch std.math.maxInt(usize);
        } else {
            old_live_bytes = std.math.add(usize, old_live_bytes, bytes) catch std.math.maxInt(usize);
        }
        if (comptime gc.carrier_audit_enabled) {
            const raw = self.heap_accounting_oracle.raw.get(@intFromPtr(header)) orelse
                return error.CarrierRawOwnedMismatch;
            if (!raw.published) return error.CarrierOldNewMismatch;
            if (raw.accounted_bytes != bytes) return error.CarrierByteMismatch;
            if (comptime carrier.audit_enabled) {
                const handle = self.allocationHandle(header) orelse return error.CarrierOldNewMismatch;
                const resolved = self.resolveExact(
                    handle,
                    header.metaConst().flags.kind,
                    gc.carrier_state_masks.published_only,
                ) catch return error.CarrierOldNewMismatch;
                if (resolved.tracing != header) return error.CarrierOldNewMismatch;
                if (raw.generation != handle.generation) return error.CarrierGenerationMismatch;
            }
        }
    }

    for (self.pins.headers(), self.pins.pinCounts()) |header, pin_count| {
        if (pin_count == 0) return error.EmptyPinEntry;
        // A construction root lives in its own stack, never in `counts`.
        if (pin_count == construction_pin_count) return error.ConstructionRootStateMismatch;
        if (!self.containsHeader(header)) return error.PinEntryNotLive;
    }
    for (self.pins.constructionRoots()) |header| {
        if (!self.pins.isConstructionRoot(header)) return error.ConstructionRootStateMismatch;
    }

    var external_token_bytes: usize = 0;
    // An id names one slot, so a duplicate cannot exist.
    var live_tokens = self.external.liveEntries();
    while (live_tokens.next()) |token| {
        if (token.id == 0 or token.bytes == 0) return error.EmptyExternalMemoryToken;
        external_token_bytes = std.math.add(usize, external_token_bytes, token.bytes) catch std.math.maxInt(usize);
    }

    // The expected value is lifecycle-maintained, not another instance of
    // the ownership iterator above. An accounted header that loses every
    // owner container must therefore leave the walk short and fail here.
    if (comptime gc.carrier_audit_enabled) {
        const oracle = &self.heap_accounting_oracle;
        if (heap_live_bytes != oracle.heap_live_bytes) return error.HeapLiveBytesMismatch;
        if (old_live_bytes != oracle.old_live_bytes) return error.OldLiveBytesMismatch;
        if (large_object_bytes != oracle.large_object_bytes) return error.LargeObjectBytesMismatch;

        if (comptime carrier.audit_enabled) {
            // independent raw -> new owned authority
            var raw_it = oracle.raw.valueIterator();
            while (raw_it.next()) |raw| {
                const handle = self.allocationHandle(@ptrFromInt(raw.base)) orelse
                    return error.CarrierRawOwnedMismatch;
                if (handle.generation != raw.generation) return error.CarrierGenerationMismatch;
                if (raw.published) {
                    _ = self.resolveExact(
                        handle,
                        null,
                        gc.carrier_state_masks.published_only,
                    ) catch return error.CarrierOldNewMismatch;
                }
            }
        }

        // new extent authority -> independent raw
        if (comptime carrier.audit_enabled) {
            var extent_it = self.cell_storage.extent_identity.records.valueIterator();
            while (extent_it.next()) |record| {
                const raw = oracle.raw.get(record.base) orelse return error.CarrierRawOwnedMismatch;
                if (raw.generation != record.generation) return error.CarrierGenerationMismatch;
                if (raw.raw_base != record.raw_base or raw.raw_bytes != record.raw_bytes) {
                    return error.CarrierByteMismatch;
                }
            }
        }
        if (comptime carrier.audit_enabled) {
            var lifecycle_it = self.cell_storage.extent_lifecycle.records.iterator();
            while (lifecycle_it.next()) |entry| {
                const raw = oracle.raw.get(entry.key_ptr.*) orelse return error.CarrierRawOwnedMismatch;
                if (raw.published and raw.accounted_bytes != entry.value_ptr.accounted_bytes) {
                    return error.CarrierByteMismatch;
                }
            }
        }

        const BlockAudit = struct {
            oracle: *const HeapAccountingOracle,
            mismatch: ?InvariantError = null,
            fn visit(raw_context: *anyopaque, handle: AllocationHandle, _: CarrierLifecycleState) void {
                const audit: *@This() = @ptrCast(@alignCast(raw_context));
                const raw = audit.oracle.raw.get(handle.base) orelse {
                    audit.mismatch = error.CarrierRawOwnedMismatch;
                    return;
                };
                if (raw.generation != handle.generation) audit.mismatch = error.CarrierGenerationMismatch;
            }
        };
        if (comptime carrier.audit_enabled and carrier.audit_enabled) {
            var block_audit: BlockAudit = .{ .oracle = oracle };
            self.block_heap.forEachOwnedIdentity(metadata_prefix_size, &block_audit, BlockAudit.visit);
            if (block_audit.mismatch) |err| return err;
        }
    }
    const accounted_external_bytes = std.math.add(usize, external_token_bytes, self.stats.external_untracked_bytes) catch std.math.maxInt(usize);
    if (accounted_external_bytes != self.stats.external_bytes) return error.ExternalTokenBytesMismatch;
}

/// Diagnostic/test-only: derived by walking, exactly like `liveCountKind`.
/// The hot alloc/free paths keep no live-object counter (qjs
/// add_gc_object/remove_gc_object are pure list splices).
pub fn liveCount(self: *const Registry) usize {
    gc.noteHeapWalk();
    var count: usize = 0;
    var iterator = self.objectIterator(.all);
    while (iterator.next()) |_| count += 1;
    return count;
}

pub fn liveCountKind(self: *const Registry, kind: GcKind) usize {
    gc.noteHeapWalk();
    var count: usize = 0;
    var iterator = self.objectIterator(.all);
    while (iterator.next()) |header| {
        if (header.metaConst().flags.kind == kind) count += 1;
    }
    return count;
}

test "major threshold is twice the live heap above the small-heap floor" {
    const rt = try JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const saved_bytes = rt.gc.heap_budget.bytes;
    const saved_threshold = rt.gc.heap_budget.gc_threshold;
    defer {
        rt.gc.heap_budget.bytes = saved_bytes;
        rt.gc.heap_budget.gc_threshold = saved_threshold;
    }
    // Large enough that the nursery-headroom floor never wins, on both
    // sides of the size where a second factor used to start.
    for ([_]usize{ 32 * 1024 * 1024 - 8, 32 * 1024 * 1024, 512 * 1024 * 1024 }) |live| {
        rt.gc.heap_budget.bytes = live;
        rt.gc.resetGrowthThreshold();
        try std.testing.expectEqual(2 * live, rt.gc.heap_budget.gc_threshold);
    }
    // Under it the floor decides.
    rt.gc.heap_budget.bytes = 64 * 1024;
    rt.gc.resetGrowthThreshold();
    try std.testing.expectEqual(64 * 1024 + gc.small_heap_major_headroom_bytes, rt.gc.heap_budget.gc_threshold);
}
