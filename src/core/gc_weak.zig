//! Weak object identities and the intrusive weak-holder chain
//! (`JSRuntime.weak`). This module owns register, unlink, and the paired map
//! update. Borrowed-holder tables and WeakRef [[KeptAlive]] live elsewhere.
//!
//! An object identity is `weak_id << 1`; a symbol identity is `atom << 1 | 1`
//! (`Identity`). An object weak id names a slot of `Registry.id_slots` plus
//! that slot's generation, so id -> object is an index, and a slot handed
//! back at death is reused only under a new generation: a stale identity
//! never resolves to a later object. The address map and the slot are
//! updated together, and death clears both in the same `take` before the
//! object storage is reused.

const std = @import("std");
const atom_mod = @import("atom.zig");
const object_mod = @import("object.zig");
const JSValue = @import("value.zig").JSValue;
const Object = object_mod.Object;
const JSRuntime = @import("../runtime.zig").JSRuntime;

/// The encoding stored in weak slots. Every encode/decode goes through here.
pub const Identity = struct {
    pub inline fn ofObjectId(weak_id: usize) usize {
        return weak_id << 1;
    }

    pub inline fn ofSymbol(atom_id: atom_mod.Atom) usize {
        return (@as(usize, atom_id.raw()) << 1) | 1;
    }

    pub inline fn isSymbol(identity: usize) bool {
        return (identity & 1) != 0;
    }

    /// The registry id of an object identity; null for a symbol identity.
    pub inline fn objectId(identity: usize) ?usize {
        if (isSymbol(identity)) return null;
        return identity >> 1;
    }

    /// The atom of a symbol identity; null for an object identity or an id
    /// outside the atom range.
    pub inline fn symbolAtom(identity: usize) ?atom_mod.Atom {
        if (!isSymbol(identity)) return null;
        const atom_id = identity >> 1;
        if (atom_id > std.math.maxInt(u32)) return null;
        return atom_mod.Atom.fromRaw(@intCast(atom_id));
    }
};

/// Hash for the two identity maps. Keys are 8-aligned header addresses
/// and monotonic ids: one multiply by the 64-bit golden ratio mixes them
/// upward, and folding the high half down feeds the low bits the map indexes
/// with (an aligned address alone would leave them zero) while the top bits
/// stay mixed for its fingerprint. Every WeakMap/WeakSet operation on an
/// object key hashes its address here first, where the generic wyhash
/// context cost a few dozen instructions.
pub const WordContext = struct {
    /// The table index comes from the key's own low bits (alignment shifted
    /// out, strides folded as in `collection.hashInt32`), so neighbouring
    /// addresses and consecutive ids land in neighbouring slots: a WeakMap
    /// filled or read in allocation order walks the tables instead of
    /// missing the cache once per lookup. The top seven bits, the
    /// fingerprint `std.HashMap` compares before the key, stay mixed.
    /// Header addresses: 8-aligned.
    pub inline fn hash(_: WordContext, key: usize) u64 {
        return localHash(key, 3);
    }
    pub inline fn eql(_: WordContext, a: usize, b: usize) bool {
        return a == b;
    }
};

inline fn localHash(key: usize, comptime alignment_bits: u6) u64 {
    const bits: u64 = @as(u64, key) >> alignment_bits;
    const local = bits ^ (bits >> 7) ^ (bits >> 17) ^ (bits >> 29);
    const mixed = @as(u64, key) *% 0x9E37_79B9_7F4A_7C15;
    const fingerprint_mask: u64 = 0xFE00_0000_0000_0000;
    return (local & ~fingerprint_mask) | (mixed & fingerprint_mask);
}

/// Weak slots (WeakRef/WeakMap/WeakSet/FinalizationRegistry/WeakRootSlot)
/// store `weak_id << 1` instead of the header address, so a recycled
/// allocation can never alias a stale identity and lookups are O(1).
pub const Registry = struct {
    /// Intrusive chain of live weak-capable payload objects.
    holder_head: ?*Object = null,
    holder_tail: ?*Object = null,
    /// Header address -> weak id.
    object_ids: std.HashMapUnmanaged(usize, usize, WordContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Weak id -> object by slot index; a generation match is the liveness
    /// test (`slotObject`).
    id_slots: std.ArrayListUnmanaged(IdSlot) = .empty,
    /// Slots handed back at death. Its capacity always covers `id_slots`,
    /// so `takeObject` (a destructor) never allocates.
    free_slots: std.ArrayListUnmanaged(u32) = .empty,
    live_ids: usize = 0,
    /// Removals since both maps were last rehashed. A std hash map removal
    /// leaves a tombstone and never regrows, and weak ids only increase, so
    /// without a rehash churn fills the tables with tombstones and every
    /// lookup of an absent key probes the whole table.
    removals_since_rehash: usize = 0,

    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        std.debug.assert(self.holder_head == null and self.holder_tail == null);
        self.object_ids.deinit(allocator);
        self.id_slots.deinit(allocator);
        self.free_slots.deinit(allocator);
    }

    /// Allocation-free; amortized O(1) per removal.
    fn noteRemoval(self: *Registry) void {
        self.removals_since_rehash += 1;
        const capacity = self.object_ids.capacity();
        if (self.removals_since_rehash * 4 < capacity) return;
        self.removals_since_rehash = 0;
        if (capacity != 0) self.object_ids.rehash(WordContext{});
    }

    /// The live object a weak id names, or null once that object died.
    pub inline fn slotObject(self: *const Registry, weak_id: usize) ?*Object {
        const index = (weak_id & slot_mask) -% 1;
        if (index >= self.id_slots.items.len) return null;
        const slot = self.id_slots.items[index];
        if (slot.generation != weak_id >> generation_shift) return null;
        return slot.object;
    }

    /// Live object identities (the address map's twin count).
    pub fn liveIdCount(self: *const Registry) usize {
        return self.live_ids;
    }
};

/// One weak id slot. `generation` advances each time the slot is handed
/// back, so the ids of earlier occupants stop resolving.
pub const IdSlot = struct {
    object: ?*Object = null,
    generation: u31 = 0,
};

/// A weak id is `generation << 32 | (slot index + 1)`: never zero, and
/// `Identity.ofObjectId` still has the top bit free.
const generation_shift = 32;
const slot_mask: usize = (1 << generation_shift) - 1;

inline fn weakIdFor(index: usize, generation: u31) usize {
    return (@as(usize, generation) << generation_shift) | (index + 1);
}

/// Link a weak-capable payload for its lifetime. Allocation-free. The weak
/// pass walks the chain without splicing it.
pub fn registerHolder(rt: *JSRuntime, object: *Object) void {
    std.debug.assert(object.isWeakReferenceHolderClass());
    const link = object.weakReferenceHolderLink().?;
    std.debug.assert(!link.registered);
    std.debug.assert(link.previous == null);
    std.debug.assert(link.next == null);

    link.previous = rt.weak.holder_tail;
    if (rt.weak.holder_tail) |tail| {
        const tail_link = tail.weakReferenceHolderLink().?;
        std.debug.assert(tail_link.registered);
        tail_link.next = object;
    } else {
        rt.weak.holder_head = object;
    }
    rt.weak.holder_tail = object;
    link.registered = true;
    // The object unlinks itself at death (`unregisterHolder`).
    object.markNeedsFinalizer(rt);
}

pub fn unregisterHolder(rt: *JSRuntime, object: *Object) void {
    if (!object.isWeakReferenceHolderClass()) return;
    const link = object.weakReferenceHolderLink() orelse return;
    if (!link.registered) return;

    if (link.previous) |previous| {
        const previous_link = previous.weakReferenceHolderLink().?;
        std.debug.assert(previous_link.registered);
        previous_link.next = link.next;
    } else {
        std.debug.assert(rt.weak.holder_head == object);
        rt.weak.holder_head = link.next;
    }
    if (link.next) |next| {
        const next_link = next.weakReferenceHolderLink().?;
        std.debug.assert(next_link.registered);
        next_link.previous = link.previous;
    } else {
        std.debug.assert(rt.weak.holder_tail == object);
        rt.weak.holder_tail = link.previous;
    }
    link.previous = null;
    link.next = null;
    link.registered = false;
}

/// Even identities only. Symbol identities (low bit set) are not in this table.
pub fn objectFromIdentity(rt: *const JSRuntime, identity: usize) ?*Object {
    return rt.weak.slotObject(Identity.objectId(identity) orelse return null);
}

/// Object identities are not counted: a token stays valid until its object
/// dies, and death hands it back (`takeObject`). Only symbol identities,
/// whose atom entry is kept indexed by this count, are counted.
pub fn retain(rt: *JSRuntime, identity: usize) void {
    rt.atoms.retainSymbolWeakRef(Identity.symbolAtom(identity) orelse return);
}

/// Mirror of `retain`: releasing an object identity is a no-op because
/// nothing was retained.
pub noinline fn release(rt: *JSRuntime, identity: usize) void {
    rt.atoms.releaseSymbolWeakRef(rt, Identity.symbolAtom(identity) orelse return);
}

/// Empty a weak slot and release what it held.
pub fn clearSlot(rt: *JSRuntime, slot: *?usize) void {
    const identity = slot.* orelse return;
    slot.* = null;
    release(rt, identity);
}

pub fn isLive(rt: *const JSRuntime, identity: usize) bool {
    if (Identity.isSymbol(identity)) {
        const symbol_atom = Identity.symbolAtom(identity) orelse return false;
        return rt.atoms.kind(symbol_atom) == .symbol;
    }
    return objectFromIdentity(rt, identity) != null;
}

/// The value a live identity names, or undefined once it is gone.
pub fn toValue(rt: *JSRuntime, identity: usize) JSValue {
    if (Identity.isSymbol(identity)) {
        const symbol_atom = Identity.symbolAtom(identity) orelse return JSValue.undefinedValue();
        if (rt.atoms.kind(symbol_atom) != .symbol) return JSValue.undefinedValue();
        return rt.atoms.symbolValueIfLive(rt, symbol_atom);
    }
    const object = objectFromIdentity(rt, identity) orelse return JSValue.undefinedValue();
    return object.value();
}

/// Encoded weak identity (`weak_id << 1`). First registration takes a slot
/// (a handed-back one under its new generation, or a fresh one). Every
/// allocation happens before anything is published, so a failure leaves
/// both tables as they were.
pub fn registerObject(rt: *JSRuntime, object: *Object) !usize {
    const address = @intFromPtr(object.gcHeaderConst()) & ~@as(usize, 1);
    if (object.flags.has_weak_id) {
        const weak_id = rt.weak.object_ids.get(address).?;
        return Identity.ofObjectId(weak_id);
    }
    const weak = &rt.weak;
    const allocator = rt.nativeAllocator();
    const reuse = weak.free_slots.items.len != 0;
    if (!reuse) {
        if (weak.id_slots.items.len >= slot_mask) return error.OutOfMemory;
        try weak.id_slots.ensureUnusedCapacity(allocator, 1);
        try weak.free_slots.ensureTotalCapacity(allocator, weak.id_slots.items.len + 1);
    }
    try weak.object_ids.ensureUnusedCapacity(allocator, 1);
    const index: usize = if (reuse) weak.free_slots.pop().? else blk: {
        weak.id_slots.appendAssumeCapacity(.{});
        break :blk weak.id_slots.items.len - 1;
    };
    const slot = &weak.id_slots.items[index];
    std.debug.assert(slot.object == null);
    slot.object = object;
    const weak_id = weakIdFor(index, slot.generation);
    weak.object_ids.putAssumeCapacityNoClobber(address, weak_id);
    weak.live_ids += 1;
    object.flags.has_weak_id = true;
    // The finalizer bit stays. Death returns the id from the destructor
    // (`takeObject`), which only runs for the finalizer set. Clearing the bit
    // here would leave this pair pointing at freed memory, and a live slot
    // is the liveness test.
    object.markNeedsFinalizer(rt);
    return Identity.ofObjectId(weak_id);
}

pub fn peekObject(rt: *const JSRuntime, object: *const Object) ?usize {
    if (!object.flags.has_weak_id) return null;
    const address = @intFromPtr(object.gcHeaderConst()) & ~@as(usize, 1);
    const weak_id = rt.weak.object_ids.get(address) orelse return null;
    return Identity.ofObjectId(weak_id);
}

/// Rebind the address half of an existing identity for an object the
/// collector moved, or moved back during evacuation rollback; promotion and
/// rollback both come through here so no table is left naming the husk.
/// The id is unchanged and nothing is allocated. Removing the old key supplies capacity for its replacement.
/// `previous` may already be a forwarding husk; only its address is read.
/// The evacuation journal calls this in reverse when restoring the source.
pub fn relocateObject(rt: *JSRuntime, previous: *const Object, current: *Object) void {
    if (!current.flags.has_weak_id) return;
    const old_address = @intFromPtr(previous.gcHeaderConst());
    const new_address = @intFromPtr(current.gcHeader());
    std.debug.assert(old_address != new_address);
    const entry = rt.weak.object_ids.fetchRemove(old_address) orelse
        @panic("gc: relocating object missing weak identity");
    const index = (entry.value & slot_mask) -% 1;
    if (index >= rt.weak.id_slots.items.len) @panic("gc: relocating weak identity missing reverse entry");
    const registered = &rt.weak.id_slots.items[index];
    std.debug.assert(registered.object == previous);
    rt.weak.object_ids.putAssumeCapacityNoClobber(new_address, entry.value);
    registered.object = current;
    rt.weak.noteRemoval();
}

/// Removes `object` from both tables and returns its encoded identity; its
/// slot is handed back under the next generation. Allocation-free. Does
/// not clear weak slots or run callbacks.
pub fn takeObject(rt: *JSRuntime, object: *Object) ?usize {
    if (!object.flags.has_weak_id) return null;
    object.flags.has_weak_id = false;
    const address = @intFromPtr(object.gcHeader()) & ~@as(usize, 1);
    const weak_id = rt.weak.object_ids.get(address) orelse return null;
    _ = rt.weak.object_ids.remove(address);
    const index = (weak_id & slot_mask) - 1;
    const slot = &rt.weak.id_slots.items[index];
    std.debug.assert(slot.object == object);
    slot.object = null;
    slot.generation +%= 1;
    rt.weak.free_slots.appendAssumeCapacity(@intCast(index));
    rt.weak.live_ids -= 1;
    rt.weak.noteRemoval();
    return Identity.ofObjectId(weak_id);
}

test "weak identity hash spreads aligned addresses over the low index bits" {
    // The map indexes with the low bits; aligned header addresses must not
    // collapse onto a fraction of the buckets.
    const bucket_bits = 10;
    var seen: [1 << bucket_bits]bool = @splat(false);
    var used: usize = 0;
    for (0..1 << bucket_bits) |i| {
        for ([_]usize{ 8, 64 }) |alignment| {
            const address = 0x7f00_0000_0000 + i * alignment;
            const bucket = (WordContext{}).hash(address) & ((1 << bucket_bits) - 1);
            if (!seen[bucket]) used += 1;
            seen[bucket] = true;
        }
    }
    // 2048 keys over 1024 buckets: a uniform spread leaves few unused.
    try std.testing.expect(used > (1 << bucket_bits) * 3 / 4);
}

test "weak identity hashes keep consecutive addresses in neighbouring slots and mix the fingerprint" {
    const bucket_bits = 10;
    const mask: u64 = (1 << bucket_bits) - 1;
    var seen_address: [1 << bucket_bits]bool = @splat(false);
    var fingerprints: [128]bool = @splat(false);
    for (0..1 << bucket_bits) |i| {
        // Consecutive 8-aligned addresses fill every slot of a table their
        // size exactly once.
        const address = 0x7f00_0000_0000 + i * 8;
        const address_bucket = (WordContext{}).hash(address) & mask;
        try std.testing.expect(!seen_address[address_bucket]);
        seen_address[address_bucket] = true;
        fingerprints[@intCast((WordContext{}).hash(address) >> 57)] = true;
    }
    var used: usize = 0;
    for (fingerprints) |hit| used += @intFromBool(hit);
    try std.testing.expect(used > 64);
}

test "a handed-back weak id slot resolves only under its current generation" {
    var registry: Registry = .{};
    defer registry.deinit(std.testing.allocator);
    var first: Object = undefined;
    var second: Object = undefined;
    try registry.id_slots.append(std.testing.allocator, .{ .object = &first });
    const old_id = weakIdFor(0, 0);
    try std.testing.expect(registry.slotObject(old_id) == &first);
    // Death hands the slot back under the next generation.
    registry.id_slots.items[0] = .{ .object = null, .generation = 1 };
    try std.testing.expect(registry.slotObject(old_id) == null);
    registry.id_slots.items[0].object = &second;
    const new_id = weakIdFor(0, 1);
    try std.testing.expect(new_id != old_id);
    try std.testing.expect(registry.slotObject(new_id) == &second);
    try std.testing.expect(registry.slotObject(old_id) == null);
    // Out-of-range and zero ids never resolve.
    try std.testing.expect(registry.slotObject(weakIdFor(5, 0)) == null);
    try std.testing.expect(registry.slotObject(0) == null);
    try std.testing.expect(Identity.objectId(Identity.ofObjectId(new_id)).? == new_id);
}
