//! Object own-key enumeration. Owns ordering and temporary key storage, not
//! property mutation. Exotic hooks retain their own key-order contract.

const std = @import("std");
const array = @import("array.zig");
const array_list_erased = @import("array_list_erased.zig");
const atom = @import("atom.zig");
const class = @import("class.zig");
const Object = @import("object.zig").Object;
const property = @import("property.zig");
const runtime_mod = @import("../runtime.zig");
const JSRuntime = runtime_mod.JSRuntime;
const sort_erased = @import("sort_erased.zig");
const OwnKeysError = std.mem.Allocator.Error;

pub fn ownKeys(self: *const Object, rt: *JSRuntime) OwnKeysError![]atom.Atom {
    // Listing a String wrapper's keys is what its deferred index properties
    // were deferred until; from here on it is an ordinary object.
    if (self.hasLazyStringIndices()) try @constCast(self).materializeLazyStringIndices(rt);
    if (self.exoticMethods(rt)) |methods| {
        if (methods.own_keys) |hook| return try hook(@constCast(self), rt);
    }

    // A module namespace lists exports in code-unit order, including numeric
    // names (§10.4.6.11). Ordinary objects hoist indices (§10.1.11.1).
    const hoists_index_keys = self.class_id != class.ids.module_ns;
    const dense_count = self.arrayElements().len;
    const mapped_for_count = if (self.class_id == class.ids.mapped_arguments) self.argumentsVarRefs() else &.{};
    var key_count = dense_count + @intFromBool(self.isArray());
    for (mapped_for_count[@min(dense_count, mapped_for_count.len)..]) |entry| {
        if (entry != null) key_count += 1;
    }
    var index_keys = std.ArrayList(IndexKey).empty;
    defer index_keys.deinit(rt.nativeAllocator());
    // Only shape indices are unordered. Dense elements and mapped argument
    // slots already form ascending runs. Sort S shape indices, then merge
    // in O(D + M + S), with O(S) scratch instead of O(D + M + S).
    for (self.shapeProps()) |prop| {
        if (property.Flags.fromBits(prop.flags).deleted) continue;
        if (hoists_index_keys) {
            if (array.arrayIndexFromAtom(rt.atoms, prop.atom_id)) |index| {
                if (self.isFastArrayIndexInBounds(index)) continue;
                try array_list_erased.append(&index_keys, rt.nativeAllocator(), .{
                    .index = index,
                    .atom_id = prop.atom_id,
                });
                // Materialized mapped properties may still share a live cell.
                if (index >= mapped_for_count.len or mapped_for_count[index] == null) key_count += 1;
                continue;
            }
        }
        if (rt.atoms.kind(prop.atom_id) == .private) continue;
        key_count += 1;
    }
    sort_erased.heap(IndexKey, index_keys.items, {}, indexKeyLessThan);

    // Exact capacity avoids the old upper-bound allocation followed by an
    // allocation and copy to shrink the returned slice. No result allocation
    // is needed for an empty ordinary object.
    var keys = try atom.AtomListBuilder.initCapacity(rt, key_count);
    defer keys.deinit(rt);
    // TGC S3 §4 class B: the result is a native []Atom built across
    // allocations; neither the value-root frames nor the conservative scan
    // can see the ids inside it.
    var keys_roots = runtime_mod.rootAtomList(&keys.items);
    keys_roots.activate(rt);
    defer keys_roots.deactivate(rt);

    for (0..dense_count) |index| {
        try keys.append(rt, atom.Atom.taggedInt(@intCast(index)));
    }
    if (hoists_index_keys) {
        // Result allocation can run a diagnostic GC probe; reacquire the
        // borrowed storage instead of retaining its address across allocation.
        const mapped = if (self.class_id == class.ids.mapped_arguments) self.argumentsVarRefs() else &.{};
        var mapped_index: usize = @min(dense_count, mapped.len);
        for (index_keys.items) |index_key| {
            while (mapped_index < mapped.len and mapped_index < index_key.index) : (mapped_index += 1) {
                if (mapped[mapped_index] != null) {
                    try keys.append(rt, atom.Atom.taggedInt(@intCast(mapped_index)));
                }
            }
            try keys.append(rt, index_key.atom_id);
            // A materialized mapped-argument property and its live VarRef
            // are two representations of the same key.
            if (mapped_index < mapped.len and mapped_index == index_key.index) mapped_index += 1;
        }
        while (mapped_index < mapped.len) : (mapped_index += 1) {
            if (mapped[mapped_index] != null) {
                try keys.append(rt, atom.Atom.taggedInt(@intCast(mapped_index)));
            }
        }
    }

    if (self.isArray()) try keys.append(rt, atom.ids.length);

    for (self.shapeProps()) |prop| {
        if (property.Flags.fromBits(prop.flags).deleted) continue;
        if (hoists_index_keys and array.arrayIndexFromAtom(rt.atoms, prop.atom_id) != null) continue;
        const atom_kind = rt.atoms.kind(prop.atom_id);
        if (atom_kind) |kind| {
            if (atom.isPublicSymbolKind(kind) or kind == .private) continue;
        }
        try keys.append(rt, prop.atom_id);
    }

    for (self.shapeProps()) |prop| {
        if (property.Flags.fromBits(prop.flags).deleted) continue;
        if (!rt.atoms.isPublicSymbol(prop.atom_id)) continue;
        try keys.append(rt, prop.atom_id);
    }

    std.debug.assert(keys.items.len == key_count);
    return try keys.toOwnedSlice(rt);
}

pub fn freeKeys(rt: *JSRuntime, keys: []atom.Atom) void {
    if (keys.len != 0) rt.freeNative(atom.Atom, keys);
}

const IndexKey = struct {
    index: u32,
    atom_id: atom.Atom,
};

fn indexKeyLessThan(_: void, lhs: IndexKey, rhs: IndexKey) bool {
    return lhs.index < rhs.index;
}
