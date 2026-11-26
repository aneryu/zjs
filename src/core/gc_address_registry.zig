//! Live address → allocation map for conservative candidate validation.
//!
//! Block cells resolve by block geometry and slab objects by arena geometry;
//! the page radix (4 KiB) with per-page occupant lists only holds the
//! standalone-prefix allocations neither geometry can reach. Candidates are
//! never dereferenced as guessed headers.

const gc_alloc = @import("gc_alloc.zig");
const std = @import("std");

const gc = @import("gc.zig");

const Slab = gc_alloc.SmallObjectSlab;
const block_heap_mod = @import("gc_block_heap.zig");

/// One page grid for the whole collector: the block heap keys its extent
/// index on the same shift, so the constant is defined once there and
/// aliased here rather than duplicated.
pub const page_shift: u6 = block_heap_mod.page_shift;

pub const VerifyError = error{
    AddressIndexMissingPage,
    AddressIndexOrphanPage,
    AddressIndexDuplicatePageEntry,
    AddressIndexRangeMismatch,
    AddressScanFilterMissing,
    AddressBoundsMissing,
};

/// A GC allocation with a standalone prefix, outside arena and block storage.
pub const Occupant = struct {
    lo: usize,
    hi: usize,
    ptr: usize,
};

const PageRange = struct {
    lo: usize,
    hi: usize,
    inline fn header(self: PageRange) usize {
        return self.lo + gc.metadata_prefix_size;
    }
};

const PageBucket = union(enum) {
    single: PageRange,
    list: std.ArrayListUnmanaged(PageRange),

    fn items(self: *const PageBucket) []const PageRange {
        return switch (self.*) {
            .single => |*range| @as(*const [1]PageRange, range),
            .list => |list| list.items,
        };
    }

    fn append(self: *PageBucket, allocator: std.mem.Allocator, range: PageRange) !void {
        switch (self.*) {
            .single => |previous| {
                var list: std.ArrayListUnmanaged(PageRange) = .empty;
                try list.ensureTotalCapacityPrecise(allocator, 2);
                list.appendAssumeCapacity(previous);
                list.appendAssumeCapacity(range);
                self.* = .{ .list = list };
            },
            .list => |*list| try list.append(allocator, range),
        }
    }

    /// The caller removes the map entry when its last range disappears.
    fn removeAt(self: *PageBucket, allocator: std.mem.Allocator, index: usize) bool {
        switch (self.*) {
            .single => return true,
            .list => |*list| {
                _ = list.swapRemove(index);
                if (list.items.len != 1) return false;
                const remaining = list.items[0];
                list.deinit(allocator);
                self.* = .{ .single = remaining };
                return false;
            },
        }
    }

    fn deinit(self: *PageBucket, allocator: std.mem.Allocator) void {
        if (self.* == .list) self.list.deinit(allocator);
    }
};

/// Per-span register copy of the conservative prefilters. JSC copies its
/// TinyBloomFilter before walking a span for the same aliasing reason:
/// callbacks can touch arbitrary runtime state, but neither filter can
/// change while the world is stopped.
pub const ScanFilter = struct {
    /// One-word bloom filter over every 4 KiB base a candidate could resolve
    /// through: arena bases OR'd with occupant-table page bases. `filterRulesOutBits` is
    /// two ALU ops, and it rejects almost every stack word before any hash
    /// probe runs -- JSC's TinyBloomFilter over its MarkedBlock set
    /// (ConservativeRoots.cpp:168-173), which it also rebuilds per collection
    /// because a bloom filter cannot forget.
    ///
    /// Soundness constraint, learned by review before it shipped: the filter
    /// MUST cover both populations. A filter built from arenas alone would
    /// early-out on words pointing into standalone-prefix allocations and the
    /// scan would miss live objects -- a use-after-free, not an optimization.
    /// Arena size and page size are both 4096, so one mask serves both.
    address_bits: usize,
    block_bits: usize,
    bounds_lo: usize,
    bounds_hi: usize,
};

pub const Table = struct {
    const arenas_incomplete_bit: usize = 1 << (@bitSizeOf(usize) - 1);
    const occupants_incomplete_bit: usize = 1 << (@bitSizeOf(usize) - 2);
    const state_bits: usize = arenas_incomplete_bit | occupants_incomplete_bit;
    const removes_count_mask: usize = ~state_bits;

    pages: std.AutoHashMapUnmanaged(usize, PageBucket) = .empty,
    /// The header fixes the low address. Only the exclusive high address varies.
    by_header: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// Union of every registered range, so a conservative candidate outside
    /// the heap is rejected by two compares instead of a hash probe. The
    /// bounds never shrink; a stale-wide window only costs a probe that
    /// would have happened anyway.
    bounds_lo: usize = std.math.maxInt(usize),
    bounds_hi: usize = 0,
    /// Live slab arena bases (`Slab.arena_size`-aligned, so one 4 KiB page).
    ///
    /// This is the structure that replaces per-object registration. An arena
    /// holds one size class with its header at the base, so an interior
    /// pointer masked down to its arena resolves to an owning block by
    /// arithmetic, and that block's first eight bytes are the GC metadata
    /// prefix whose `heap_accounted` bit says whether it is a live GC object.
    /// Nothing has to be recorded when an object is published.
    ///
    /// The set is still needed because masking alone cannot be trusted: a
    /// conservative candidate can name an unmapped address, and reading a
    /// magic out of it would fault rather than return false. But it changes on
    /// arena lifetime, not object lifetime -- at 4 KiB per arena against
    /// ~64-byte objects, roughly two orders of magnitude less traffic, and it
    /// is not a churn pattern that degenerates.
    arenas: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// The collector's block heap, for resolving candidates into its cells.
    /// Installed by `serveObjectCells`; null until then (and forever in
    /// builds without the block heap), which every block arm treats as "no
    /// such population".
    block_heap: ?*const block_heap_mod.Heap = null,

    /// Removals since `by_header` and `pages` were last compacted.
    ///
    /// Zig's open-addressed map marks a removed slot as a TOMBSTONE and adds
    /// the slot back to `available` (hash_map.zig:957,1231), so a map under
    /// balanced churn never grows and therefore never rehashes. Its probe loop
    /// stops at a FREE slot (`while (!metadata[0].isFree())`, :984,:1155) and a
    /// tombstone is not free. This table sees one insert and one remove per GC
    /// object, so once every slot has been occupied at least once there is no
    /// free slot left anywhere and EVERY probe degenerates to a full-capacity
    /// scan -- for a live set of ~4.5k entries that is ~8k slots walked per
    /// allocation, measured at ~4.9us and 76% of raytrace's whole runtime.
    ///
    /// `rehash` is the only way to clear tombstones; there is no incremental
    /// reclaim. Compacting on a removal budget makes its O(capacity) cost
    /// amortise to a constant per removal.
    ///
    /// Historical note, because the first attempt at this was measured and
    /// rejected: that A/B ran against a build whose major collection never
    /// triggered, so almost nothing was ever freed, the maps barely churned,
    /// and the compaction was pure overhead against a disease that had not yet
    /// appeared. Fixing the collection policy is what exposed this.
    ///
    /// The two high bits are the incompleteness flags (`arenas_incomplete_bit`
    /// / `occupants_incomplete_bit`): a base that failed to enter its table and
    /// was not recovered. Sticky. While set, some live objects may be
    /// unresolvable from a conservative candidate, so sweeping is unsound and
    /// the collector marks only. See `noteArenaCreated`.
    removes_since_rehash: usize = 0,

    pub inline fn arenasIncomplete(self: *const Table) bool {
        return self.removes_since_rehash & arenas_incomplete_bit != 0;
    }

    inline fn setArenasIncomplete(self: *Table, value: bool) void {
        if (value) {
            self.removes_since_rehash |= arenas_incomplete_bit;
        } else {
            self.removes_since_rehash &= ~arenas_incomplete_bit;
        }
    }

    pub inline fn occupantsIncomplete(self: *const Table) bool {
        return self.removes_since_rehash & occupants_incomplete_bit != 0;
    }

    pub inline fn setOccupantsIncomplete(self: *Table, value: bool) void {
        if (value) {
            self.removes_since_rehash |= occupants_incomplete_bit;
        } else {
            self.removes_since_rehash &= ~occupants_incomplete_bit;
        }
    }

    /// A slab arena has been created. Its blocks become resolvable by mask.
    ///
    /// Failure here is not a lost statistic. An arena absent from the set is
    /// invisible to the conservative scanner for its whole life, and it holds up
    /// to 253 blocks, so one dropped insert can hide hundreds of live objects
    /// from a stack scan -- a use-after-free, not a leak, and one that would
    /// surface far from here. `arenas_incomplete` is therefore sticky and the
    /// collector must clear it (by re-walking the slab) before it is allowed to
    /// sweep again.
    pub fn noteArenaCreated(self: *Table, allocator: std.mem.Allocator, base: usize) void {
        self.arenas.put(allocator, base, {}) catch {
            self.setArenasIncomplete(true);
            return;
        };
        // `+ 1` so that a one-past-end pointer to an object in the arena's last
        // block is inside the window. The occupant table this replaces carried
        // the same `+ 1` (`occupantFor`: `hi = header_addr + bytes + 1`) for the
        // same reason. Without it, when a size class divides the block region
        // exactly, an object filling the final block of the highest arena has a
        // one-past-end address equal to `bounds_hi`, and the range check rejects
        // it before the `addr - 1` probe can resolve it.
        if (base < self.bounds_lo) self.bounds_lo = base;
        if (base + Slab.arena_size + 1 > self.bounds_hi) self.bounds_hi = base + Slab.arena_size + 1;
    }

    /// Re-register every arena the slab currently owns.
    ///
    /// Called by the collector when `arenas_incomplete` is set. Returns true if
    /// the set is whole again. Idempotent: `put` on a base already present is a
    /// no-op, so this can run as often as the collector likes.
    pub fn resyncArenas(self: *Table, allocator: std.mem.Allocator, slab: *Slab) bool {
        const Sync = struct {
            table: *Table,
            allocator: std.mem.Allocator,
            ok: bool = true,
            fn visit(ctx: *anyopaque, base: usize) void {
                const sync: *@This() = @ptrCast(@alignCast(ctx));
                if (sync.table.arenas.contains(base)) return;
                sync.table.arenas.put(sync.allocator, base, {}) catch {
                    sync.ok = false;
                    return;
                };
                if (base < sync.table.bounds_lo) sync.table.bounds_lo = base;
                if (base + Slab.arena_size + 1 > sync.table.bounds_hi) {
                    sync.table.bounds_hi = base + Slab.arena_size + 1;
                }
            }
        };
        var sync: Sync = .{ .table = self, .allocator = allocator };
        slab.forEachArena(&sync, Sync.visit);
        if (sync.ok) self.setArenasIncomplete(false);
        return sync.ok;
    }

    /// A slab arena is being returned to the backing allocator.
    pub fn noteArenaReleased(self: *Table, base: usize) void {
        _ = self.arenas.remove(base);
    }

    /// Resolve a candidate through the arena geometry.
    ///
    /// Probes `addr` and `addr - 1`: a pointer one past the end of the object
    /// in the preceding block lands on this block's first byte, and that is a
    /// real reference to the preceding object. Reporting both is the same
    /// choice JSC's ConservativeRoots makes, in the direction that retains
    /// rather than frees.
    ///
    /// Accepts an address anywhere in the owning block, including the slack
    /// between the object's end and the size class boundary. That is wider
    /// than the interval the occupant table recorded, and wider in the
    /// conservative direction.
    fn forEachGcObjectInArena(
        self: *Table,
        addr: usize,
        context: *anyopaque,
        visit: *const fn (*anyopaque, *gc.Header) void,
    ) usize {
        if (self.arenas.count() == 0) return 0;
        var hits: usize = 0;
        var reported: usize = 0;
        var probe = addr;
        while (true) {
            const base = probe & ~(Slab.arena_size - 1);
            if (self.arenas.contains(base)) resolve: {
                const user = Slab.userPtrWithinArena(base, probe) orelse break :resolve;
                const header: *gc.Header = @ptrCast(@alignCast(user));
                if (!header.metaConst().alloc_info.heap_accounted) break :resolve;
                if (reported == @intFromPtr(user)) break :resolve;
                reported = @intFromPtr(user);
                hits += 1;
                visit(context, header);
            }
            if (probe != addr or addr == 0) break;
            probe = addr - 1;
        }
        return hits;
    }

    /// Audit the invariant candidate validation rests on, over every arena.
    ///
    /// Two directions, and they fail differently. A block that is FREE but
    /// reads `heap_accounted` makes the tracer treat unowned memory as an
    /// object: that is the hard SEGV this collector already produced once, from
    /// arena memory recycled with a stale byte. A block that holds a live
    /// object but does NOT resolve makes the conservative scan miss a real
    /// reference: that one frees a live object and surfaces far from its cause,
    /// which is why it needs a checker rather than a test per suspected site.
    ///
    /// Returns the number of violations, and reports the first few. Costs a
    /// walk of every block of every arena; it runs after each major in builds
    /// with runtime safety (`gc.invariantChecksEnabled`).
    pub fn auditArenas(self: *Table) usize {
        const Audit = struct {
            violations: usize = 0,
            reported: usize = 0,
            free_but_accounted: usize = 0,
            fn visit(ctx: *anyopaque, user: [*]u8, is_free: bool) void {
                const audit: *@This() = @ptrCast(@alignCast(ctx));
                if (!is_free) return;
                const header: *const gc.Header = @ptrCast(@alignCast(user));
                if (!header.metaConst().alloc_info.heap_accounted) return;
                audit.violations += 1;
                audit.free_but_accounted += 1;
                if (audit.reported < 8) {
                    audit.reported += 1;
                    std.debug.print("gc: ARENA AUDIT free block at 0x{x} reads heap_accounted (kind .{s}, lifetime_word 0x{x})\n", .{
                        @intFromPtr(user),
                        @tagName(header.metaConst().flags.kind),
                        @as(*const u32, @ptrCast(&header.metaConst().lifetime)).*,
                    });
                }
            }
        };
        var audit: Audit = .{};
        var it = self.arenas.keyIterator();
        while (it.next()) |base| Slab.forEachArenaBlock(base.*, &audit, Audit.visit);
        return audit.violations;
    }

    /// Prove the two-way index used by conservative candidate resolution.
    ///
    /// `by_header` owns each standalone range and `pages` fans that range out
    /// to every page a candidate may name. A missing fan-out entry drops a live
    /// root; an orphan entry resolves freed memory. Both are use-after-free
    /// directions, so checking only counts is insufficient. The bounds are
    /// widened on every insert, so each range must lie inside them. Called
    /// only by arena/runtime-safety audit; the scan-time accelerators are
    /// `verifyScanFilter`'s, because they hold only right after a rebuild.
    pub fn verifyIndex(self: *const Table) VerifyError!void {
        var by_it = self.by_header.iterator();
        while (by_it.next()) |entry| {
            const header = entry.key_ptr.*;
            if (header < gc.metadata_prefix_size or header >= entry.value_ptr.*) {
                return error.AddressIndexRangeMismatch;
            }
            const occupant = PageRange{ .lo = header - gc.metadata_prefix_size, .hi = entry.value_ptr.* };
            if (occupant.lo < self.bounds_lo or occupant.hi > self.bounds_hi) {
                return error.AddressBoundsMissing;
            }
            const first_page = occupant.lo >> page_shift;
            const last_page = (occupant.hi - 1) >> page_shift;
            var page = first_page;
            while (page <= last_page) : (page += 1) {
                const bucket = self.pages.getPtr(page) orelse return error.AddressIndexMissingPage;
                var matches: usize = 0;
                for (bucket.items()) |candidate| {
                    if (occupantsEqual(candidate, occupant)) matches += 1;
                }
                if (matches == 0) return error.AddressIndexMissingPage;
                if (matches != 1) return error.AddressIndexDuplicatePageEntry;
            }
        }
        var page_it = self.pages.iterator();
        while (page_it.next()) |entry| {
            const page = entry.key_ptr.*;
            const bucket = entry.value_ptr;
            if (bucket.items().len == 0) return error.AddressIndexOrphanPage;
            for (bucket.items(), 0..) |occupant, index| {
                if (occupant.hi -| occupant.lo <= gc.metadata_prefix_size) return error.AddressIndexRangeMismatch;
                const first_page = occupant.lo >> page_shift;
                const last_page = (occupant.hi - 1) >> page_shift;
                if (page < first_page or page > last_page) return error.AddressIndexOrphanPage;
                const hi = self.by_header.get(occupant.header()) orelse return error.AddressIndexOrphanPage;
                if (hi != occupant.hi) return error.AddressIndexRangeMismatch;
                for (bucket.items()[0..index]) |previous| {
                    if (occupantsEqual(previous, occupant)) return error.AddressIndexDuplicatePageEntry;
                }
            }
        }
        var arena_it = self.arenas.keyIterator();
        while (arena_it.next()) |base| {
            if (base.* < self.bounds_lo or base.* + Slab.arena_size + 1 > self.bounds_hi) {
                return error.AddressBoundsMissing;
            }
        }
    }

    /// Prove a freshly rebuilt `filter` admits every population a candidate
    /// may resolve through: each occupant page and arena base passes the
    /// address bloom, and every arena, in-use superblock, and the string
    /// extent window is inside the range gate. The block heap separately
    /// audits its exact block set and TinyBloom bits.
    ///
    /// Only meaningful at the scan that built `filter`: a collection maps
    /// superblocks (evacuation, promotion) after its scan, and those are
    /// covered by the next scan's rebuild, not this one.
    pub fn verifyScanFilter(self: *const Table, filter: ScanFilter) VerifyError!void {
        var page_it = self.pages.keyIterator();
        while (page_it.next()) |page| {
            if (filterRulesOutBits(filter.address_bits, page.* << page_shift)) return error.AddressScanFilterMissing;
        }
        var arena_it = self.arenas.keyIterator();
        while (arena_it.next()) |base| {
            if (filterRulesOutBits(filter.address_bits, base.*)) return error.AddressScanFilterMissing;
            if (base.* < filter.bounds_lo or base.* + Slab.arena_size + 1 > filter.bounds_hi) {
                return error.AddressBoundsMissing;
            }
        }
        const heap = self.block_heap orelse return;
        for (heap.superblocks.items) |sb| {
            if (sb.used_blocks == 0) continue; // medium population
            const lo = @intFromPtr(sb.bytes.ptr);
            const hi = lo + sb.bytes.len;
            if (lo < filter.bounds_lo or hi + 1 > filter.bounds_hi) return error.AddressBoundsMissing;
        }
        // The extent window is the only thing keeping a past-the-small-classes
        // string body inside the range gate (TGC S2-h1). A hole here
        // drops the live root the page index would have resolved.
        if (heap.extent_bounds_hi != 0) {
            if (heap.extent_bounds_lo < filter.bounds_lo or heap.extent_bounds_hi > filter.bounds_hi) {
                return error.AddressBoundsMissing;
            }
        }
    }

    /// Rebuild the scan filter from the live sets. Called at the start of
    /// each conservative scan; a few hundred keys, so the rebuild is cheaper
    /// than a handful of the probes it saves.
    pub fn rebuildScanFilter(self: *Table) ScanFilter {
        var bits: usize = 0;
        var arena_it = self.arenas.keyIterator();
        while (arena_it.next()) |base| bits |= base.*;
        var page_it = self.pages.keyIterator();
        while (page_it.next()) |page| bits |= page.* << page_shift;

        var block_bits: usize = 0;
        if (self.block_heap) |heap| {
            block_bits = heap.scanFilter();
            // The global range gate stays first because it rejects more
            // than 96% of EB's candidate words in two compares. Extend
            // it with the block mappings, but do not rebuild, sort, and
            // linearly search a duplicate range index: the heap now owns
            // exact block membership.
            for (heap.superblocks.items) |sb| {
                if (sb.used_blocks == 0) continue; // medium population
                const lo = @intFromPtr(sb.bytes.ptr);
                const hi = lo + sb.bytes.len;
                if (lo < self.bounds_lo) self.bounds_lo = lo;
                if (hi + 1 > self.bounds_hi) self.bounds_hi = hi + 1;
            }
            // TGC S2-h1: string extents pay no occupant entry any more,
            // so the insert that used to widen these bounds for them is
            // gone. The heap's monotone extent window replaces it, and it
            // has to be merged here, before any word can be dismissed --
            // the extent arm of `forEachTraceCandidateAt` sits BELOW the
            // range gate and never gets asked otherwise.
            if (heap.extent_bounds_hi != 0) {
                if (heap.extent_bounds_lo < self.bounds_lo) self.bounds_lo = heap.extent_bounds_lo;
                if (heap.extent_bounds_hi > self.bounds_hi) self.bounds_hi = heap.extent_bounds_hi;
            }
        }
        return .{
            .address_bits = bits,
            .block_bits = block_bits,
            .bounds_lo = self.bounds_lo,
            .bounds_hi = self.bounds_hi,
        };
    }

    /// Resolve `addr` (and its one-past-end neighbour) into block cells.
    /// The alloc bitmap answers "is this cell handed out"; the prefix's
    /// `heap_accounted` answers "is it a PUBLISHED object" -- the same two-
    /// stage test the slab arm makes, with the bitmap in place of the free
    /// chain.
    fn forEachGcObjectInBlocks(
        self: *Table,
        addr: usize,
        block_filter: usize,
        context: *anyopaque,
        visit: *const fn (*anyopaque, *gc.Header) void,
    ) struct { owns_address: bool, hits: usize } {
        const heap = self.block_heap orelse return .{ .owns_address = false, .hits = 0 };
        var hits: usize = 0;
        var owns_address = false;
        var reported: usize = 0;
        var probe = addr;
        while (true) {
            if (heap.blockOfWithFilter(@ptrFromInt(probe), block_filter)) |block| resolve: {
                owns_address = true;
                const index = block.cellIndexInterior(probe) orelse break :resolve;
                if (!block.cellAllocated(index)) break :resolve;
                const user = block.cellBase(index) + gc.metadata_prefix_size;
                const header: *gc.Header = @ptrFromInt(user);
                if (!header.metaConst().alloc_info.heap_accounted) break :resolve;
                if (reported == user) break :resolve;
                reported = user;
                hits += 1;
                visit(context, header);
            }
            if (probe != addr or addr == 0) break;
            probe = addr - 1;
        }
        return .{ .owns_address = owns_address, .hits = hits };
    }

    /// Two ALU ops: can this 4 KiB base possibly be registered?
    inline fn filterRulesOutBits(bits: usize, base: usize) bool {
        return (base & bits) != base;
    }

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        self.arenas.deinit(allocator);
        var iterator = self.pages.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        self.pages.deinit(allocator);
        self.by_header.deinit(allocator);
        self.* = .{};
    }

    pub fn occupantFor(header: *gc.Header, bytes: usize) Occupant {
        const header_addr = @intFromPtr(header);
        const lo = header_addr - gc.metadata_prefix_size;
        const hi = header_addr + bytes + 1;
        return .{ .lo = lo, .hi = hi, .ptr = header_addr };
    }

    pub fn insert(self: *Table, allocator: std.mem.Allocator, header: *gc.Header, bytes: usize) std.mem.Allocator.Error!void {
        return self.insertOccupant(allocator, occupantFor(header, bytes));
    }

    fn insertOccupant(self: *Table, allocator: std.mem.Allocator, occupant: Occupant) std.mem.Allocator.Error!void {
        const key = occupant.ptr;
        // One hash probe, not two: `contains` followed by `put` hashed the
        // same key twice on every publication, which is the mutator's
        // allocation path.
        const entry = try self.by_header.getOrPut(allocator, key);
        if (entry.found_existing) return;
        entry.value_ptr.* = occupant.hi;
        errdefer _ = self.by_header.remove(key);

        if (occupant.lo < self.bounds_lo) self.bounds_lo = occupant.lo;
        if (occupant.hi > self.bounds_hi) self.bounds_hi = occupant.hi;

        const first_page = occupant.lo >> page_shift;
        const last_page = (occupant.hi - 1) >> page_shift;
        var page = first_page;
        var registered: usize = 0;
        errdefer self.rollbackPages(allocator, occupant, first_page, registered);
        while (page <= last_page) : (page += 1) {
            const gop = try self.pages.getOrPut(allocator, page);
            const range = PageRange{ .lo = occupant.lo, .hi = occupant.hi };
            if (gop.found_existing) {
                try gop.value_ptr.append(allocator, range);
            } else gop.value_ptr.* = .{ .single = range };
            registered += 1;
        }
    }

    pub fn remove(self: *Table, allocator: std.mem.Allocator, header: *gc.Header) void {
        self.removePtr(allocator, @intFromPtr(header));
    }

    fn removePtr(self: *Table, allocator: std.mem.Allocator, identity: usize) void {
        const occupant = self.by_header.fetchRemove(identity) orelse return;
        const first_page = (identity - gc.metadata_prefix_size) >> page_shift;
        const last_page = (occupant.value - 1) >> page_shift;
        var page = first_page;
        while (page <= last_page) : (page += 1) {
            const bucket = self.pages.getPtr(page) orelse continue;
            for (bucket.items(), 0..) |candidate, index| {
                if (candidate.header() != identity) continue;
                if (bucket.removeAt(allocator, index)) _ = self.pages.remove(page);
                break;
            }
        }
        self.compactIfTombstoned();
    }

    /// Clear accumulated tombstones once they have cost enough to pay for it.
    ///
    /// The budget is a quarter of capacity, so one O(capacity) rehash is bought
    /// by capacity/4 removals: a constant per removal, against probes that
    /// would otherwise be O(capacity) each. Both maps are compacted together
    /// because `removePtr` deletes from both.
    fn compactIfTombstoned(self: *Table) void {
        const state = self.removes_since_rehash & state_bits;
        const removes = (self.removes_since_rehash & removes_count_mask) + 1;
        self.removes_since_rehash = state | removes;
        const budget = self.by_header.capacity() / 4;
        if (budget == 0 or removes < budget) return;
        self.removes_since_rehash = state;
        self.by_header.rehash(std.hash_map.AutoContext(usize){});
        self.pages.rehash(std.hash_map.AutoContext(usize){});
    }

    /// Every occupant containing `addr`, not just the greatest-`lo` one.
    ///
    /// This is the conservative scanner's word-at-a-time primitive and its
    /// only caller. Scan-level lookup/hit statistics are deliberately batched
    /// by `gc_conservative.scanWords`; updating shared diagnostics here made
    /// every stack word pay two extra read-modify-writes.
    ///
    /// A single-winner resolution would pick the greatest `lo` so that a
    /// metadata-prefix hit beats the neighbour whose one-past-end coincides
    /// with it. For a conservative root scan that choice is unsafe in the
    /// other direction: a native one-past-end pointer to object A is a
    /// real reference to A, and returning only B leaves A unshaded and
    /// sweepable. JSC probes and marks both sides for exactly this case
    /// (ConservativeRoots.cpp:135-146, and :162-166 refuses to return early
    /// for kinds that can be pointed past). Shading a few extra objects is
    /// the conservative direction; missing one is a use-after-free.
    pub fn forEachTraceCandidateAt(
        self: *Table,
        addr: usize,
        scan_filter: ScanFilter,
        context: *anyopaque,
        visit: *const fn (*anyopaque, *gc.Header) void,
    ) usize {
        if (addr < scan_filter.bounds_lo or addr >= scan_filter.bounds_hi) return 0;
        // The `addr - 1` probe can land in the PREVIOUS page when `addr` is
        // page-aligned, so both bases must clear the filter before the word
        // can be dismissed.
        const block_result = self.forEachGcObjectInBlocks(addr, scan_filter.block_bits, context, visit);
        if (block_result.owns_address) {
            // Superblock mappings and slab/standalone pages are disjoint
            // address ranges; a word in one cannot resolve in the other.
            return block_result.hits;
        }
        // TGC S2 extent strings (spec §5.7): medium page runs and large
        // mappings are the block heap's too, but not classed blocks, so the
        // geometry probe above disowns them. This page index is their ONLY
        // resolution since S2-h1 -- an extent takes no occupant entry, so the
        // fallback below has nothing to say about one. Extent ranges are
        // disjoint from arenas and other standalone pages, so a hit ends the
        // resolution here.
        //
        // TWO extents can answer, though: a candidate on a page boundary that
        // is one extent's inclusive one-past-end AND the next extent's base
        // names both, exactly like the block and arena arms above, which is
        // why both bases have to clear the filter before a word is dismissed.
        // Picking a single winner would drop the predecessor's only root
        // (spec 7.2 (3)).
        if (self.block_heap) |heap| {
            const pair = heap.extentsContaining(addr);
            if (pair.inside != null or pair.one_past_end != null) {
                var hits: usize = 0;
                inline for (.{ pair.inside, pair.one_past_end }) |candidate| {
                    if (candidate) |extent_base| {
                        const header: *gc.Header = @ptrFromInt(extent_base + gc.metadata_prefix_size);
                        if (header.metaConst().alloc_info.heap_accounted) {
                            visit(context, header);
                            hits += 1;
                        }
                    }
                }
                return hits;
            }
        }
        const base = addr & ~(Slab.arena_size - 1);
        const prev_base = (addr -% 1) & ~(Slab.arena_size - 1);
        if (filterRulesOutBits(scan_filter.address_bits, base) and
            filterRulesOutBits(scan_filter.address_bits, prev_base)) return 0;
        var hits: usize = self.forEachGcObjectInArena(addr, context, visit);
        // The occupant table now holds only what the arena geometry cannot
        // reach: standalone-prefix allocations, including sparse size classes.
        const bucket = self.pages.getPtr(addr >> page_shift) orelse {
            return hits;
        };
        for (bucket.items()) |occupant| {
            if (addr < occupant.lo or addr >= occupant.hi) continue;
            hits += 1;
            visit(context, @ptrFromInt(occupant.header()));
        }
        return hits;
    }

    /// Is this a live, published GC object as far as candidate validation is
    /// concerned? Answers for arena-resolvable objects too, not just the ones
    /// the occupant table still holds.
    pub fn containsHeader(self: *const Table, header: *const gc.Header) bool {
        const addr = @intFromPtr(header);
        if (self.block_heap) |heap| {
            if (heap.blockOf(@ptrFromInt(addr))) |block| {
                const index = block.cellIndexInterior(addr) orelse return false;
                if (!block.cellAllocated(index)) return false;
                if (block.cellBase(index) + gc.metadata_prefix_size != addr) return false;
                return header.metaConst().alloc_info.heap_accounted;
            }
        }
        // TGC S2-h1: an extent string's membership lives in the heap's page
        // index, not in the occupant table. `auditLiveObjectsResolve` walks
        // every published header including extents, so this arm is what keeps
        // "live object that reads as garbage" honest for them.
        if (self.block_heap) |heap| {
            if (addr >= gc.metadata_prefix_size) {
                const extent_base = addr - gc.metadata_prefix_size;
                if (heap.extentsContaining(extent_base).inside) |resolved| {
                    if (resolved == extent_base) {
                        return header.metaConst().alloc_info.heap_accounted;
                    }
                }
            }
        }
        const base = addr & ~(Slab.arena_size - 1);
        if (self.arenas.contains(base)) {
            if (Slab.userPtrWithinArena(base, addr)) |user| {
                if (@intFromPtr(user) == addr and header.metaConst().alloc_info.heap_accounted) return true;
            }
        }
        return self.by_header.contains(addr);
    }

    fn rollbackPages(
        self: *Table,
        allocator: std.mem.Allocator,
        occupant: Occupant,
        first_page: usize,
        registered: usize,
    ) void {
        var page = first_page;
        var remaining = registered;
        while (remaining > 0) : ({
            page += 1;
            remaining -= 1;
        }) {
            const bucket = self.pages.getPtr(page) orelse continue;
            const last = bucket.items().len - 1;
            if (bucket.items()[last].header() == occupant.ptr and
                bucket.removeAt(allocator, last)) _ = self.pages.remove(page);
        }
    }

    pub inline fn noteFailedInsert(self: *Table) void {
        self.setOccupantsIncomplete(true);
    }
};

fn occupantsEqual(a: PageRange, b: PageRange) bool {
    return a.lo == b.lo and a.hi == b.hi;
}

test "address registry insertion preserves existing ranges at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn insertRanges(allocator: std.mem.Allocator) !void {
            var table: Table = .{};
            defer table.deinit(allocator);
            const page_size = @as(usize, 1) << page_shift;
            var storage: [4 * page_size]u8 align(page_size) = undefined;
            const headers = [_]*gc.Header{
                @ptrCast(@alignCast(&storage[page_size + 128])),
                @ptrCast(@alignCast(&storage[64])),
                @ptrCast(@alignCast(&storage[page_size + 256])),
            };
            const sizes = [_]usize{ 32, page_size, 2 * page_size };
            for (headers, sizes, 0..) |header, size, index| {
                table.insert(allocator, header, size) catch |err| {
                    try table.verifyIndex();
                    try std.testing.expectEqual(index, table.by_header.count());
                    for (headers[0..index]) |previous| try std.testing.expect(table.containsHeader(previous));
                    return err;
                };
            }
            for (headers) |header| {
                table.remove(allocator, header);
                try table.verifyIndex();
            }
            try std.testing.expectEqual(0, table.pages.count());
        }
    }.insertRanges, .{});
}

test "address registry finds both neighbours at a shared page boundary" {
    const page_size = @as(usize, 1) << page_shift;
    var storage: [2 * page_size]u8 align(page_size) = undefined;
    const first: *gc.Header = @ptrCast(@alignCast(&storage[64]));
    const second: *gc.Header = @ptrCast(@alignCast(&storage[page_size + gc.metadata_prefix_size]));
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    try table.insert(std.testing.allocator, first, page_size - 64);
    try table.insert(std.testing.allocator, second, 48);

    const Seen = struct {
        headers: [2]?*gc.Header = @splat(null),
        count: usize = 0,
        fn visit(ctx: *anyopaque, header: *gc.Header) void {
            const seen: *@This() = @ptrCast(@alignCast(ctx));
            seen.headers[seen.count] = header;
            seen.count += 1;
        }
    };
    const boundary = @intFromPtr(&storage[page_size]);
    var seen: Seen = .{};
    try std.testing.expectEqual(2, table.forEachTraceCandidateAt(boundary, table.rebuildScanFilter(), &seen, Seen.visit));
    try std.testing.expect(std.mem.indexOfScalar(?*gc.Header, &seen.headers, first) != null);
    try std.testing.expect(std.mem.indexOfScalar(?*gc.Header, &seen.headers, second) != null);
    table.remove(std.testing.allocator, first);
    seen = .{};
    try std.testing.expectEqual(1, table.forEachTraceCandidateAt(boundary, table.rebuildScanFilter(), &seen, Seen.visit));
    try std.testing.expectEqual(second, seen.headers[0].?);
}

test "superblocks mapped after the scan-filter rebuild keep the index audit clean" {
    var heap = block_heap_mod.Heap.init(std.testing.allocator);
    defer heap.deinit();
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    table.block_heap = &heap;

    _ = try heap.allocCell(64);
    try table.verifyScanFilter(table.rebuildScanFilter());
    try table.verifyIndex();

    // A collection's evacuation maps superblocks after its scan rebuilt the
    // filter; the next scan's rebuild is what covers them.
    const stale = table.rebuildScanFilter();
    const before = heap.superblocks.items.len;
    while (heap.superblocks.items.len < before + 8) _ = try heap.allocCell(64);
    try table.verifyIndex();
    try table.verifyScanFilter(table.rebuildScanFilter());
    // The audit does catch a filter that misses a mapping.
    var narrowed = stale;
    narrowed.bounds_lo = std.math.maxInt(usize);
    try std.testing.expectError(error.AddressBoundsMissing, table.verifyScanFilter(narrowed));
}
