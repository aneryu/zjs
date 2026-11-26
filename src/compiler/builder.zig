//! Parser-facing compact emission builder.
//!
//! The parser emits compact temporary bytecode (opcode + compact operands +
//! LabelId + Atom + scope operand) — no per-instruction object IR. Side
//! tables are consumer-proportional: LabelSlot[], RelocEntry[], SourceSlot[].
//!
//! Ownership contract (compile-time atoms are rooted by the enclosing
//! CompileAtomScope, so the builder never retains or releases):
//!   - atom operands appended to the builder are BORROWED ids recorded in the
//!     builder's ledger; `deinit` / `rollback` / `discardSegment` only free or
//!     rewind the backing arrays (by capacity; uninitialized tails never read),
//!     never touching refcounts. The `*Owned` suffixes are kept for the call
//!     sites that transfer an id into a longer-lived table;
//!   - speculative emission uses snapshot/rollback restoring code length,
//!     atom ledger length, label count, reloc length, and source-slot length;
//!   - OOM anywhere leaves the builder consistent for deinit; no partial
//!     state is observable by later passes.
//!
//! Control-flow note: `last_opcode_pos` mirrors qjs fd->last_opcode_pos from
//! day one. Label `ref_count` is relocation/short-form bookkeeping; exact
//! liveness is computed later from the LabelId block CFG.

const runtime_owner = @import("../runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const labels = @import("labels.zig");
const core = @import("../core/root.zig");
const bytecode = @import("../bytecode.zig");
const opcode = bytecode.opcode;

pub const LabelId = labels.LabelId;

/// Source marker bound to the logical output event order, not to a byte pc
/// of any intermediate stream. pc2line is generated at final emission from
/// current output positions (QuickJS shape); no old-PC relocation chain.
pub const SourceSlot = struct {
    /// Temporary-stream offset of the instruction the marker precedes.
    /// Used only until final emission maps events to output positions.
    temp_offset: u32,
    line: i32,
    col: i32,
};

/// A detached tail segment. Owns its backings and the atom refs moved out of
/// the builder ledger until spliceSegment (which consumes it) or
/// discardSegment (which releases it). Offsets are segment-relative.
pub const DetachedSegment = struct {
    code: []u8 = &.{},
    atoms: []core.atom.Atom = &.{},
    /// operand_offset is segment-relative; kind is preserved (jump32/aux32).
    relocs: []labels.RelocEntry = &.{},
    /// Labels whose bind sits inside the segment, as (label, rel offset).
    binds: []Bind = &.{},
    sources: []SourceSlot = &.{},

    pub const Bind = struct {
        label_index: u32,
        rel_offset: u32,
    };
};

pub const Error = error{
    OutOfMemory,
    InvalidBytecode,
    BytecodeOverflow,
};

/// First allocation of each builder buffer. A function body of ordinary size
/// (a few hundred bytes of code, a few dozen labels/relocs/atoms/markers)
/// then fits without regrowing: starting at 16 bytes and 8 entries cost every
/// compiled function a dozen allocate-copy-free rounds on the way up.
const code_min_capacity: usize = 256;
const side_table_min_capacity: usize = 32;

/// Grow a backing without changing its initialized-prefix length. The visible
/// slice always spans the full allocation; `used` alone identifies readable
/// entries.
pub inline fn reserve(
    comptime T: type,
    allocator: std.mem.Allocator,
    slice: *[]T,
    capacity: *usize,
    used: u32,
    need: usize,
    min_cap: usize,
) Error!void {
    const required = std.math.add(usize, used, need) catch return error.OutOfMemory;
    if (required <= capacity.*) return;
    try reserveSlow(T, allocator, slice, capacity.*, used, required, min_cap, &.{});
    capacity.* = slice.len;
}

/// Whether `ptr` is one of the first-capacity buffers carved from `block`
/// (`Builder.create`). Those are released with the block, never one by one.
inline fn inBlock(block: []const u8, ptr: *const anyopaque) bool {
    const address = @intFromPtr(ptr);
    return address >= @intFromPtr(block.ptr) and address < @intFromPtr(block.ptr) + block.len;
}

/// QuickJS keeps the DynBuf capacity check in its inline `dbuf_put*` helpers
/// and enters an outlined allocator only when the backing must grow. Ordinary
/// emission pays a compare; the uncommon path allocates, copies, and frees
/// through the runtime native allocator.
noinline fn reserveSlow(
    comptime T: type,
    allocator: std.mem.Allocator,
    slice: *[]T,
    capacity: usize,
    used: u32,
    required: usize,
    min_cap: usize,
    block: []const u8,
) Error!void {
    std.debug.assert(required > capacity);

    const doubled = std.math.mul(usize, capacity, 2) catch std.math.maxInt(usize);
    const new_capacity = @max(@max(required, doubled), min_cap);
    const new_items = allocator.alloc(T, new_capacity) catch return error.OutOfMemory;
    const used_count: usize = used;
    if (used_count != 0) @memcpy(new_items[0..used_count], slice.ptr[0..used_count]);
    if (capacity != 0 and !inBlock(block, slice.ptr)) allocator.free(slice.ptr[0..capacity]);
    slice.* = new_items;
}

pub const Snapshot = struct {
    code_len: u32,
    atom_len: u32,
    label_len: u32,
    reloc_len: u32,
    source_len: u32,
    last_opcode_pos: ?u32,
    bind_log_len: u32,
};

pub const Builder = struct {
    /// Runtime native allocator. Not the parser scratch arena and not a GC cell.
    memory: std.mem.Allocator,
    /// Where `create`'s shared block came from (`memory`, or the compilation
    /// arena); unused by an `init` Builder.
    block_memory: std.mem.Allocator = undefined,
    atoms: *core.atom.AtomTable,

    /// Compact temporary bytecode.
    code: []u8 = &.{},
    code_len: u32 = 0,

    /// Owned (retained) atom operands, lockstep with atom-bearing opcodes.
    atom_operands: []core.atom.Atom = &.{},
    atom_len: u32 = 0,

    label_slots: []labels.LabelSlot = &.{},
    label_len: u32 = 0,

    relocs: []labels.RelocEntry = &.{},
    reloc_len: u32 = 0,

    source_slots: []SourceSlot = &.{},
    source_len: u32 = 0,

    /// qjs fd->last_opcode_pos: temp offset of the last emitted opcode, or
    /// null once a control-flow merge invalidated it.
    last_opcode_pos: ?u32 = null,
    /// Upper bound on every bound label's `bound_offset`, so trailing-opcode
    /// rewrites can skip the O(labels) bind scan in the common case.
    bind_high_water: u32 = 0,
    /// Label indexes in bind order. A label bound after a snapshot is in the
    /// log past its `bind_log_len`, so `detachTail` visits only the binds of
    /// the segment instead of every label of the function (a `for` update
    /// detaches once per loop). Entries of labels unbound since are dropped
    /// when a detach or rollback passes them.
    bind_log: std.ArrayList(u32) = .empty,
    /// The single allocation `create` made for this Builder and the first
    /// capacity of each buffer; empty for an `init` Builder. A buffer that
    /// outgrows its first capacity moves to its own allocation and leaves its
    /// carve-out behind in the block.
    block: []align(block_alignment.toByteUnits()) u8 = &.{},

    const block_alignment: std.mem.Alignment = .@"8";
    const code_offset = std.mem.alignForward(usize, @sizeOf(Builder), 1);
    const atom_offset = std.mem.alignForward(usize, code_offset + code_min_capacity, @alignOf(core.atom.Atom));
    const label_offset = std.mem.alignForward(usize, atom_offset + side_table_min_capacity * @sizeOf(core.atom.Atom), @alignOf(labels.LabelSlot));
    const reloc_offset = std.mem.alignForward(usize, label_offset + side_table_min_capacity * @sizeOf(labels.LabelSlot), @alignOf(labels.RelocEntry));
    const source_offset = std.mem.alignForward(usize, reloc_offset + side_table_min_capacity * @sizeOf(labels.RelocEntry), @alignOf(SourceSlot));
    const bind_log_min_capacity = 8;
    const bind_offset = std.mem.alignForward(usize, source_offset + side_table_min_capacity * @sizeOf(SourceSlot), @alignOf(u32));
    const block_bytes = bind_offset + bind_log_min_capacity * @sizeOf(u32);

    pub fn init(memory: std.mem.Allocator, atoms: *core.atom.AtomTable) Builder {
        return .{ .memory = memory, .atoms = atoms };
    }

    /// A Builder whose struct and first buffer capacities share one
    /// allocation. Almost every compiled function fits its first capacities,
    /// so its emission buffers share one allocation. Release with
    /// `destroy`.
    pub fn create(memory: std.mem.Allocator, atoms: *core.atom.AtomTable) Error!*Builder {
        return createWithBlockMemory(memory, memory, atoms);
    }

    /// `create` with the shared block taken from `block_memory` -- the
    /// compilation's arena in production, so a function's Builder costs no
    /// malloc/free pair. Buffers that outgrow their first capacity still come
    /// from `memory`. The Builder must be destroyed before `block_memory`
    /// releases its memory.
    pub fn createWithBlockMemory(memory: std.mem.Allocator, block_memory: std.mem.Allocator, atoms: *core.atom.AtomTable) Error!*Builder {
        comptime std.debug.assert(@alignOf(Builder) <= block_alignment.toByteUnits());
        const block = block_memory.alignedAlloc(u8, block_alignment, block_bytes) catch return error.OutOfMemory;
        return createInBlock(memory, block_memory, atoms, block);
    }

    /// A first-capacity block: what `createWithBlockMemory` allocates and
    /// `compact` hands back.
    pub const WorkingBlock = []align(block_alignment.toByteUnits()) u8;

    /// `createWithBlockMemory` in a block an earlier Builder gave back
    /// through `compact`; `block` came from `block_memory`.
    pub fn createInBlock(memory: std.mem.Allocator, block_memory: std.mem.Allocator, atoms: *core.atom.AtomTable, block: WorkingBlock) *Builder {
        std.debug.assert(block.len == block_bytes);
        const self: *Builder = @ptrCast(block.ptr);
        self.* = .{ .memory = memory, .block_memory = block_memory, .atoms = atoms, .block = block };
        self.code = block[code_offset..][0..code_min_capacity];
        self.atom_operands = carve(core.atom.Atom, block, atom_offset);
        self.label_slots = carve(labels.LabelSlot, block, label_offset);
        self.relocs = carve(labels.RelocEntry, block, reloc_offset);
        self.source_slots = carve(SourceSlot, block, source_offset);
        const binds: [*]u32 = @ptrCast(@alignCast(block.ptr + bind_offset));
        self.bind_log = .initBuffer(binds[0..bind_log_min_capacity]);
        return self;
    }

    pub const Compacted = struct {
        builder: *Builder,
        /// The first-capacity block the Builder left, free for
        /// `createInBlock`; null when there was nothing to move out of.
        spare: ?WorkingBlock,
    };

    /// Move a Builder whose function has finished emitting into one block of
    /// exactly the size its contents take, and release what it held before.
    ///
    /// A script's functions all keep their Builders until the whole script
    /// has parsed, and nearly all of them are small: the first capacities are
    /// sized so an ordinary body never regrows, which is 1.9 KB a function
    /// while it is being emitted and was 94 MB of the compile arena for a
    /// 50,000-function bundle. Only the functions on the parser's stack need
    /// that room.
    ///
    /// The result is an ordinary Builder with no spare capacity; emitting
    /// into it again regrows from `memory`. `self` is dead afterwards.
    pub fn compact(self: *Builder) Error!Compacted {
        // An `init` Builder owns no block, and one that is compact already
        // has nothing to give back.
        if (self.block.len != block_bytes) return .{ .builder = self, .spare = null };

        const code_len: usize = self.code_len;
        const atom_len: usize = self.atom_len;
        const label_len: usize = self.label_len;
        const reloc_len: usize = self.reloc_len;
        const source_len: usize = self.source_len;
        const code_at = @sizeOf(Builder);
        const atom_at = std.mem.alignForward(usize, code_at + code_len, @alignOf(core.atom.Atom));
        const label_at = std.mem.alignForward(usize, atom_at + atom_len * @sizeOf(core.atom.Atom), @alignOf(labels.LabelSlot));
        const reloc_at = std.mem.alignForward(usize, label_at + label_len * @sizeOf(labels.LabelSlot), @alignOf(labels.RelocEntry));
        const source_at = std.mem.alignForward(usize, reloc_at + reloc_len * @sizeOf(labels.RelocEntry), @alignOf(SourceSlot));
        const bind_at = std.mem.alignForward(usize, source_at + source_len * @sizeOf(SourceSlot), @alignOf(u32));
        const total = bind_at + self.bind_log.items.len * @sizeOf(u32);

        const block = self.block_memory.alignedAlloc(u8, block_alignment, total) catch return error.OutOfMemory;
        const next: *Builder = @ptrCast(block.ptr);
        next.* = self.*;
        next.block = block;
        next.code = moveInto(u8, block, code_at, self.code, code_len);
        next.atom_operands = moveInto(core.atom.Atom, block, atom_at, self.atom_operands, atom_len);
        next.label_slots = moveInto(labels.LabelSlot, block, label_at, self.label_slots, label_len);
        next.relocs = moveInto(labels.RelocEntry, block, reloc_at, self.relocs, reloc_len);
        next.source_slots = moveInto(SourceSlot, block, source_at, self.source_slots, source_len);
        next.bind_log = .fromOwnedSlice(moveInto(u32, block, bind_at, self.bind_log.items, self.bind_log.items.len));

        // Buffers that had outgrown the old block go back to `memory`; the
        // rest are the block itself.
        self.freeOwned(u8, self.code);
        self.freeOwned(core.atom.Atom, self.atom_operands);
        self.freeOwned(labels.LabelSlot, self.label_slots);
        self.freeOwned(labels.RelocEntry, self.relocs);
        self.freeOwned(SourceSlot, self.source_slots);
        self.freeOwned(u32, self.bind_log.allocatedSlice());
        return .{ .builder = next, .spare = self.block };
    }

    fn moveInto(comptime T: type, block: []align(block_alignment.toByteUnits()) u8, offset: usize, from: []const T, used: usize) []T {
        const ptr: [*]T = @ptrCast(@alignCast(block.ptr + offset));
        @memcpy(ptr[0..used], from[0..used]);
        return ptr[0..used];
    }

    fn carve(comptime T: type, block: []align(block_alignment.toByteUnits()) u8, offset: usize) []T {
        const ptr: [*]T = @ptrCast(@alignCast(block.ptr + offset));
        return ptr[0..side_table_min_capacity];
    }

    /// Release a Builder: `deinit`, then its storage -- the shared block of a
    /// `create`d Builder, or the struct `struct_allocator` allocated for an
    /// `init` one.
    pub fn destroy(self: *Builder, struct_allocator: std.mem.Allocator) void {
        self.deinit();
        std.debug.assert(self.code.len == 0 and self.atom_operands.len == 0 and
            self.label_slots.len == 0 and self.relocs.len == 0 and self.source_slots.len == 0);
        const block = self.block;
        if (block.len == 0) {
            struct_allocator.destroy(self);
            return;
        }
        self.block_memory.free(block);
    }

    /// The backing slice spans its full capacity; only its first `used` elements are initialized.
    inline fn reserveBuffer(self: *Builder, comptime T: type, slice: *[]T, used: u32, need: usize, min_cap: usize) Error!void {
        const required = std.math.add(usize, used, need) catch return error.OutOfMemory;
        if (required <= slice.len) return;
        try reserveSlow(T, self.memory, slice, slice.len, used, required, min_cap, self.block);
    }

    inline fn freeOwned(self: *Builder, comptime T: type, slice: []T) void {
        if (slice.len != 0 and !inBlock(self.block, slice.ptr)) self.memory.free(slice);
    }

    fn reserveBinds(self: *Builder, extra: usize) Error!void {
        const used = self.bind_log.items.len;
        if (extra <= self.bind_log.capacity - used) return;
        var buffer = self.bind_log.allocatedSlice();
        // Each live log entry names a distinct bound label.
        try self.reserveBuffer(u32, &buffer, @intCast(used), extra, bind_log_min_capacity);
        self.bind_log = .initBuffer(buffer);
        self.bind_log.items.len = used;
    }

    /// Free every backing buffer by its full capacity.
    pub fn deinit(self: *Builder) void {
        self.freeOwned(u8, self.code);
        self.freeOwned(core.atom.Atom, self.atom_operands);
        self.freeOwned(labels.LabelSlot, self.label_slots);
        self.freeOwned(labels.RelocEntry, self.relocs);
        self.freeOwned(SourceSlot, self.source_slots);

        self.code = &.{};
        self.code_len = 0;
        self.atom_operands = &.{};
        self.atom_len = 0;
        self.label_slots = &.{};
        self.label_len = 0;
        self.relocs = &.{};
        self.reloc_len = 0;
        self.source_slots = &.{};
        self.source_len = 0;
        self.last_opcode_pos = null;
        self.bind_high_water = 0;
        self.freeOwned(u32, self.bind_log.allocatedSlice());
        self.bind_log = .empty;
    }

    pub noinline fn newLabel(self: *Builder) Error!LabelId {
        if (self.label_len == std.math.maxInt(u32)) return error.BytecodeOverflow;
        try self.reserveBuffer(labels.LabelSlot, &self.label_slots, self.label_len, 1, side_table_min_capacity);

        const label_index = self.label_len;
        self.label_slots[label_index] = .{};
        self.label_len += 1;
        return @fromBackingInt(@intCast(label_index));
    }

    /// Emit a jump-format opcode referencing `label`; appends a RelocEntry
    /// to the label's chain and bumps ref_count. The 4-byte operand holds
    /// the LabelId until final emission.
    pub fn emitJump(self: *Builder, op_id: u8, label: LabelId) Error!void {
        if (label.index() >= self.label_len) return error.InvalidBytecode;

        try self.reserveCode(5);
        try self.reserveBuffer(labels.RelocEntry, &self.relocs, self.reloc_len, 1, side_table_min_capacity);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        const operand_offset = opcode_offset + 1;
        self.code[opcode_index] = op_id;
        std.mem.writeInt(u32, self.code[opcode_index + 1 ..][0..4], label.index(), .little);

        const slot = &self.label_slots[label.index()];
        const reloc_index = self.reloc_len;
        self.relocs[reloc_index] = .{
            .next = slot.first_reloc,
            .operand_offset = operand_offset,
            .kind = .jump32,
        };
        // Relocations are pushed head-first, so following `next` always walks
        // strictly decreasing indices. Rollback relies on that ordering.
        slot.first_reloc = reloc_index;
        slot.ref_count += 1;
        if (slot.flags.bound) slot.flags.backward_target = true;

        self.reloc_len += 1;
        self.last_opcode_pos = opcode_offset;
        self.code_len += 5;
    }

    /// Bind `label` to the current temporary position. Double-bind and
    /// binding a foreign label fail closed.
    pub noinline fn bindLabel(self: *Builder, label: LabelId) Error!void {
        if (label.index() >= self.label_len) return error.InvalidBytecode;
        const slot = &self.label_slots[label.index()];
        if (slot.flags.bound) return error.InvalidBytecode;

        try self.reserveBinds(1);
        self.bind_log.appendAssumeCapacity(label.index());
        slot.bound_offset = self.code_len;
        slot.flags.bound = true;
        self.bind_high_water = @max(self.bind_high_water, self.code_len);
    }

    /// Keep the log entries past `from` whose labels are still bound (and
    /// still exist): a detach or rollback has just unbound the others.
    fn compactBindLog(self: *Builder, from: u32) void {
        var write: usize = from;
        for (self.bind_log.items[from..]) |label_index| {
            if (label_index >= self.label_len or !self.label_slots[label_index].flags.bound) continue;
            self.bind_log.items[write] = label_index;
            write += 1;
        }
        self.bind_log.shrinkRetainingCapacity(write);
    }

    /// Bind an identity-native label while retaining the sequential matcher
    /// barrier of a parser-emitted `OP_label`. Ordinary absolute-PC patch
    /// targets use `bindLabel` and remain transparent after losing all refs.
    pub fn bindLabelMatchBarrier(self: *Builder, label: LabelId) Error!void {
        try self.bindLabel(label);
        self.label_slots[label.index()].flags.match_barrier = true;
    }

    /// Move every pending reference from `from` onto `to`. QuickJS resolves a
    /// jump whose destination only becomes known later by writing the PC back
    /// into the emitted operand (`js_parse_switch`'s dispatch patch,
    /// quickjs.c ~29365). The builder never materializes a PC, so the operand
    /// keeps its `LabelId` and the reference moves to the label that already
    /// denotes that program point.
    ///
    /// This is deliberately NOT `bindLabel`: a bind creates a second label at
    /// one boundary and invalidates the last opcode; this does neither.
    ///
    /// `from` must still be unbound (retargeting a bound label would abandon a
    /// boundary other code can already reach) and `to` must already be bound
    /// (its position is the answer being published).
    pub fn retargetLabelRefs(self: *Builder, from: LabelId, to: LabelId) Error!void {
        if (from.index() >= self.label_len or to.index() >= self.label_len)
            return error.InvalidBytecode;
        if (from.index() == to.index()) return error.InvalidBytecode;
        const from_slot = &self.label_slots[from.index()];
        const to_slot = &self.label_slots[to.index()];
        if (from_slot.flags.bound or !to_slot.flags.bound) return error.InvalidBytecode;
        try self.reserveBinds(1);

        // Validate the whole chain before mutating anything: a half-moved
        // chain is unrecoverable.
        var moved: u32 = 0;
        var cursor = from_slot.first_reloc;
        while (cursor != labels.no_reloc) {
            if (cursor >= self.reloc_len) return error.InvalidBytecode;
            const entry = self.relocs[cursor];
            if (@as(u64, entry.operand_offset) + 4 > self.code_len)
                return error.InvalidBytecode;
            const operand: usize = @intCast(entry.operand_offset);
            if (std.mem.readInt(u32, self.code[operand..][0..4], .little) != from.index())
                return error.InvalidBytecode;
            moved += 1;
            cursor = entry.next;
        }
        if (from_slot.ref_count != moved) return error.InvalidBytecode;
        if (moved > std.math.maxInt(u32) - to_slot.ref_count)
            return error.BytecodeOverflow;

        cursor = from_slot.first_reloc;
        while (cursor != labels.no_reloc) {
            const entry = self.relocs[cursor];
            const operand: usize = @intCast(entry.operand_offset);
            std.mem.writeInt(u32, self.code[operand..][0..4], to.index(), .little);
            // Same predicate spliceSegment uses for a re-chained reference.
            if (to_slot.bound_offset < entry.operand_offset)
                to_slot.flags.backward_target = true;
            cursor = entry.next;
        }

        // Relocation chains are walked head-first by `rollback`/`detachTail`,
        // which stop at the first entry below a mark; that only works while a
        // chain stays strictly descending by reloc index. Merge, do not
        // concatenate.
        var merged_head: u32 = labels.no_reloc;
        var merged_tail: u32 = labels.no_reloc;
        var left = from_slot.first_reloc;
        var right = to_slot.first_reloc;
        while (left != labels.no_reloc or right != labels.no_reloc) {
            var take: u32 = undefined;
            if (right == labels.no_reloc or (left != labels.no_reloc and left > right)) {
                take = left;
                left = self.relocs[left].next;
            } else {
                take = right;
                right = self.relocs[right].next;
            }
            if (merged_head == labels.no_reloc) {
                merged_head = take;
            } else {
                self.relocs[merged_tail].next = take;
            }
            merged_tail = take;
        }
        if (merged_tail != labels.no_reloc) self.relocs[merged_tail].next = labels.no_reloc;

        to_slot.first_reloc = merged_head;
        to_slot.ref_count += moved;
        from_slot.first_reloc = labels.no_reloc;
        from_slot.ref_count = 0;
        // Every identity a function creates must end up bound: `labels_unbound`
        // is a dual-mode L0 ledger invariant. Record the merge for what it is —
        // `from` now denotes the same program point as `to` — instead of
        // leaving an orphan or binding it at some unrelated later position. It
        // carries no reference and no match barrier, so it is transparent to
        // Stage 4 and joins `to`'s alias group with `to`'s final address.
        from_slot.bound_offset = to_slot.bound_offset;
        from_slot.flags.bound = true;
        self.bind_log.appendAssumeCapacity(from.index());
    }

    /// Whether a referenced label is bound at `offset` (an incoming edge that
    /// keeps code after a terminator live).
    pub fn hasReferencedBindAt(self: *const Builder, offset: u32) bool {
        if (self.bind_high_water < offset) return false;
        for (self.label_slots[0..self.label_len]) |slot| {
            if (slot.flags.bound and slot.bound_offset == offset and slot.ref_count > 0) return true;
        }
        return false;
    }

    /// Return the first unbound label in function-local creation order.
    pub fn firstUnboundLabel(self: *const Builder) ?LabelId {
        var label_index: u32 = 0;
        while (label_index < self.label_len) : (label_index += 1) {
            if (!self.label_slots[label_index].flags.bound) return @fromBackingInt(@intCast(label_index));
        }
        return null;
    }

    pub noinline fn emitOp(self: *Builder, op_id: u8) Error!void {
        try self.reserveCode(1);

        const opcode_offset = self.code_len;
        self.code[opcode_offset] = op_id;
        self.last_opcode_pos = opcode_offset;
        self.code_len += 1;
    }

    /// Emit an opcode with a u8 immediate operand (compact temp encoding).
    pub noinline fn emitOpU8(self: *Builder, op_id: u8, val: u8) Error!void {
        try self.reserveCode(2);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        self.code[opcode_index] = op_id;
        self.code[opcode_index + 1] = val;
        self.last_opcode_pos = opcode_offset;
        self.code_len += 2;
    }

    /// Emit an opcode with a u16 immediate operand (compact temp encoding).
    pub noinline fn emitOpU16(self: *Builder, op_id: u8, val: u16) Error!void {
        try self.reserveCode(3);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        self.code[opcode_index] = op_id;
        std.mem.writeInt(u16, self.code[opcode_index + 1 ..][0..2], val, .little);
        self.last_opcode_pos = opcode_offset;
        self.code_len += 3;
    }

    /// Emit an opcode with a u32 immediate operand (compact temp encoding).
    pub noinline fn emitOpU32(self: *Builder, op_id: u8, val: u32) Error!void {
        try self.reserveCode(5);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        self.code[opcode_index] = op_id;
        std.mem.writeInt(u32, self.code[opcode_index + 1 ..][0..4], val, .little);
        self.last_opcode_pos = opcode_offset;
        self.code_len += 5;
    }

    /// Emit an opcode with an i32 immediate operand (compact temp encoding).
    pub noinline fn emitOpI32(self: *Builder, op_id: u8, val: i32) Error!void {
        try self.reserveCode(5);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        self.code[opcode_index] = op_id;
        std.mem.writeInt(i32, self.code[opcode_index + 1 ..][0..4], val, .little);
        self.last_opcode_pos = opcode_offset;
        self.code_len += 5;
    }

    /// Emit an atom-bearing opcode; `atom_id` is recorded in the atom-operand
    /// ledger.
    pub fn emitAtomOpOwned(self: *Builder, op_id: u8, atom_id: core.atom.Atom) Error!void {
        // W1: the property-site family (`get_field` / `get_field2` /
        // `put_field`) is `atom_cache_u8`, so the phase-1 stream carries a
        // placeholder `cache_idx` byte and every instruction size matches the
        // final form. `resolve_labels` overwrites the placeholder.
        if (opcode.carriesPropCacheIdxPhase1(op_id)) {
            (try self.beginAtomOp(op_id, atom_id, 6))[0] = bytecode.PropSiteCache.no_cache_idx;
        } else {
            _ = try self.beginAtomOp(op_id, atom_id, 5);
        }
    }

    /// Emit an atom-bearing opcode with a trailing u8 immediate (op + atom +
    /// u8, the define_class/define_method temp encoding).
    pub fn emitAtomOpU8Owned(self: *Builder, op_id: u8, atom_id: core.atom.Atom, val: u8) Error!void {
        (try self.beginAtomOp(op_id, atom_id, 6))[0] = val;
    }

    /// Emit an atom-bearing opcode with a trailing u16 immediate (op + atom +
    /// scope operand, the scope_get_var-family temp encoding).
    pub fn emitAtomOpU16Owned(self: *Builder, op_id: u8, atom_id: core.atom.Atom, val: u16) Error!void {
        std.mem.writeInt(u16, (try self.beginAtomOp(op_id, atom_id, 7))[0..2], val, .little);
    }

    /// Append `op_id` and `atom_id` as a `size`-byte instruction and record
    /// the atom operand. Returns the bytes after the atom for the caller's
    /// immediate.
    fn beginAtomOp(self: *Builder, op_id: u8, atom_id: core.atom.Atom, size: u32) Error![]u8 {
        try self.reserveCode(size);
        try self.reserveBuffer(core.atom.Atom, &self.atom_operands, self.atom_len, 1, side_table_min_capacity);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        self.atom_operands[self.atom_len] = atom_id;
        self.code[opcode_index] = op_id;
        std.mem.writeInt(u32, self.code[opcode_index + 1 ..][0..4], atom_id.raw(), .little);

        self.atom_len += 1;
        self.last_opcode_pos = opcode_offset;
        self.code_len += size;
        return self.code[opcode_index + 5 .. opcode_index + size];
    }

    /// Emit a scope-ref opcode carrying an auxiliary label operand:
    /// op + atom(4) + label(4) + scope(2), 11 bytes. The label operand holds the
    /// LabelId until final emission; the RelocEntry is kind .aux32 at
    /// opcode_offset + 5. Bumps ref_count (qjs update_label(fd, label, 1)) and
    /// marks backward_target when the label is already bound. An invalid label
    /// fails closed.
    pub fn emitScopeRefOpOwned(
        self: *Builder,
        op_id: u8,
        atom_id: core.atom.Atom,
        label: LabelId,
        scope: u16,
    ) Error!void {
        if (label.index() >= self.label_len) {
            return error.InvalidBytecode;
        }

        try self.reserveCode(11);
        try self.reserveBuffer(labels.RelocEntry, &self.relocs, self.reloc_len, 1, side_table_min_capacity);
        try self.reserveBuffer(core.atom.Atom, &self.atom_operands, self.atom_len, 1, side_table_min_capacity);

        const opcode_offset = self.code_len;
        const opcode_index: usize = @intCast(opcode_offset);
        const operand_offset = opcode_offset + 5;
        self.atom_operands[self.atom_len] = atom_id;
        self.code[opcode_index] = op_id;
        std.mem.writeInt(u32, self.code[opcode_index + 1 ..][0..4], atom_id.raw(), .little);
        std.mem.writeInt(u32, self.code[opcode_index + 5 ..][0..4], label.index(), .little);
        std.mem.writeInt(u16, self.code[opcode_index + 9 ..][0..2], scope, .little);

        const slot = &self.label_slots[label.index()];
        const reloc_index = self.reloc_len;
        self.relocs[reloc_index] = .{
            .next = slot.first_reloc,
            .operand_offset = operand_offset,
            .kind = .aux32,
        };
        slot.first_reloc = reloc_index;
        slot.ref_count += 1;
        if (slot.flags.bound) slot.flags.backward_target = true;

        self.atom_len += 1;
        self.reloc_len += 1;
        self.last_opcode_pos = opcode_offset;
        self.code_len += 11;
    }

    /// Transfer ownership of the newest ledger atom back to the caller
    /// (the reverse of an owned-atom sink). Fails closed on an empty ledger.
    pub fn takeLastAtomOwned(self: *Builder) Error!core.atom.Atom {
        if (self.atom_len == 0) return error.InvalidBytecode;
        self.atom_len -= 1;
        return self.atom_operands[self.atom_len];
    }

    /// QuickJS `get_lvalue` takes the trailing atom operand back while it
    /// rewinds the getter opcode. Validate both ledgers first, then publish
    /// the owner transfer and truncation as one allocation-free transaction.
    pub fn takeTrailingAtomOpcodeOwned(
        self: *Builder,
        opcode_offset: u32,
        expected_opcode: u8,
        expected_atom: core.atom.Atom,
    ) Error!core.atom.Atom {
        const offset: usize = @intCast(opcode_offset);
        if (self.last_opcode_pos != opcode_offset or
            opcode_offset > self.code_len or self.code_len - opcode_offset < 5 or
            self.code[offset] != expected_opcode or
            std.mem.readInt(u32, self.code[offset + 1 ..][0..4], .little) != expected_atom.raw() or
            self.atom_len == 0 or
            self.atom_operands[self.atom_len - 1] != expected_atom)
        {
            return error.InvalidBytecode;
        }
        if (self.reloc_len != 0 and
            self.relocs[self.reloc_len - 1].operand_offset + 4 > opcode_offset)
        {
            return error.InvalidBytecode;
        }
        if (self.bind_high_water > opcode_offset) {
            for (self.label_slots[0..self.label_len]) |slot| {
                if (slot.flags.bound and slot.bound_offset > opcode_offset)
                    return error.InvalidBytecode;
            }
        }

        self.atom_len -= 1;
        while (self.source_len > 0 and
            self.source_slots[self.source_len - 1].temp_offset > opcode_offset)
        {
            self.source_len -= 1;
        }
        self.code_len = opcode_offset;
        self.last_opcode_pos = null;
        return expected_atom;
    }

    /// Replace one already-owned atom operand in place. The caller supplies
    /// the exact compact opcode and ledger positions captured when the
    /// instruction was emitted; validating both keeps bytecode and the
    /// lockstep ownership ledger from drifting. `replacement` is borrowed:
    /// this method retains it before releasing the previous owner and cannot
    /// fail after validation.
    pub fn replaceAtomOperand(
        self: *Builder,
        opcode_offset: u32,
        atom_index: u32,
        expected_opcode: u8,
        expected_atom: core.atom.Atom,
        replacement: core.atom.Atom,
    ) Error!void {
        const offset: usize = @intCast(opcode_offset);
        const index: usize = @intCast(atom_index);
        const code_len: usize = @intCast(self.code_len);
        if (offset > code_len or code_len - offset < 5 or
            index >= @as(usize, @intCast(self.atom_len)))
            return error.InvalidBytecode;
        if (self.code[offset] != expected_opcode or
            std.mem.readInt(u32, self.code[offset + 1 ..][0..4], .little) != expected_atom.raw() or
            self.atom_operands[index] != expected_atom)
        {
            return error.InvalidBytecode;
        }

        const retained = replacement;
        self.atom_operands[index] = retained;
        std.mem.writeInt(u32, self.code[offset + 1 ..][0..4], replacement.raw(), .little);
    }

    /// Rewrite the trailing atom opcode as a one-byte plain opcode while
    /// preserving source events at its start. This is the compact-builder
    /// form of QuickJS truncating `OP_set_name(NULL)` and re-emitting
    /// `OP_set_name_computed`. The existing five-byte capacity makes the
    /// replacement allocation-free.
    pub fn rewriteTrailingAtomOpAsPlain(
        self: *Builder,
        expected_opcode: u8,
        expected_atom: core.atom.Atom,
        replacement_opcode: u8,
    ) Error!void {
        const opcode_offset = self.last_opcode_pos orelse return error.InvalidBytecode;
        if (self.atom_len == 0) return error.InvalidBytecode;
        const offset: usize = @intCast(opcode_offset);
        if (opcode_offset > self.code_len or self.code_len - opcode_offset != 5 or
            self.code[offset] != expected_opcode or
            std.mem.readInt(u32, self.code[offset + 1 ..][0..4], .little) != expected_atom.raw() or
            self.atom_operands[self.atom_len - 1] != expected_atom)
        {
            return error.InvalidBytecode;
        }

        try self.truncateLastOpcodePreserveSources(opcode_offset);
        _ = try self.takeLastAtomOwned();
        self.code[offset] = replacement_opcode;
        self.code_len = std.math.add(u32, opcode_offset, 1) catch return error.InvalidBytecode;
        self.last_opcode_pos = opcode_offset;
    }

    pub noinline fn addSourceMarker(self: *Builder, line: i32, col: i32) Error!void {
        if (line <= 0 or col <= 0) return;
        if (builtin.mode == .debug) {
            std.debug.assert(self.source_len == 0 or
                self.source_slots[self.source_len - 1].temp_offset <= self.code_len);
        }
        try self.reserveBuffer(SourceSlot, &self.source_slots, self.source_len, 1, side_table_min_capacity);

        self.source_slots[self.source_len] = .{
            .temp_offset = self.code_len,
            .line = line,
            .col = col,
        };
        self.source_len += 1;
    }

    pub fn snapshot(self: *const Builder) Snapshot {
        return .{
            .code_len = self.code_len,
            .atom_len = self.atom_len,
            .label_len = self.label_len,
            .reloc_len = self.reloc_len,
            .source_len = self.source_len,
            .last_opcode_pos = self.last_opcode_pos,
            .bind_log_len = @intCast(self.bind_log.items.len),
        };
    }

    /// Roll back to `snap`: truncates code/labels/relocs/source slots and
    /// releases atom refs beyond the snapshot ledger length. Label slots
    /// created after the snapshot vanish; refs recorded after it are
    /// unchained by construction (their reloc entries are truncated).
    pub fn rollback(self: *Builder, snap: Snapshot) void {
        self.atom_len = snap.atom_len;

        if (builtin.mode == .debug) {
            var label_index = snap.label_len;
            while (label_index < self.label_len) : (label_index += 1) {
                var head = self.label_slots[label_index].first_reloc;
                while (head != labels.no_reloc) {
                    std.debug.assert(head >= snap.reloc_len);
                    head = self.relocs[head].next;
                }
            }
        }

        if (self.reloc_len != snap.reloc_len) {
            var label_index: u32 = 0;
            while (label_index < snap.label_len) : (label_index += 1) {
                const slot = &self.label_slots[label_index];
                var head = slot.first_reloc;
                while (head != labels.no_reloc and head >= snap.reloc_len) {
                    std.debug.assert(slot.ref_count > 0);
                    slot.ref_count -= 1;
                    head = self.relocs[head].next;
                }
                slot.first_reloc = head;
            }
        }

        var label_index: u32 = 0;
        while (label_index < snap.label_len) : (label_index += 1) {
            const slot = &self.label_slots[label_index];
            // Keep a bind exactly at the rollback boundary: a pre-snapshot bind
            // there is indistinguishable, and a post-snapshot bind there is
            // still valid at the restored position.
            if (slot.flags.bound and slot.bound_offset > snap.code_len) {
                slot.bound_offset = labels.unbound;
                slot.flags.bound = false;
            }
            // `backward_target` is intentionally conservative and is never a
            // correctness input, so rollback does not clear it.
        }

        self.bind_high_water = @min(self.bind_high_water, snap.code_len);
        self.code_len = snap.code_len;
        self.label_len = snap.label_len;
        self.reloc_len = snap.reloc_len;
        self.source_len = snap.source_len;
        self.last_opcode_pos = snap.last_opcode_pos;
        self.compactBindLog(@min(snap.bind_log_len, @as(u32, @intCast(self.bind_log.items.len))));
    }

    /// QuickJS `fd->byte_code.size = fd->last_opcode_pos`: remove the trailing
    /// opcode while preserving every source event physically emitted before
    /// it. In the compact v2 ledger those events have `temp_offset ==
    /// new_code_len`; they describe the replacement emitted at that same
    /// boundary and must not be discarded. A source-less opcode is accepted.
    pub fn truncateLastOpcodePreserveSources(self: *Builder, new_code_len: u32) Error!void {
        if (new_code_len > self.code_len or self.last_opcode_pos != new_code_len) {
            return error.InvalidBytecode;
        }
        if (self.reloc_len != 0 and
            self.relocs[self.reloc_len - 1].operand_offset + 4 > new_code_len)
        {
            return error.InvalidBytecode;
        }
        for (self.label_slots[0..self.label_len]) |slot| {
            if (slot.flags.bound and slot.bound_offset > new_code_len)
                return error.InvalidBytecode;
        }
        while (self.source_len > 0 and
            self.source_slots[self.source_len - 1].temp_offset > new_code_len)
        {
            self.source_len -= 1;
        }
        self.code_len = new_code_len;
        self.last_opcode_pos = null;
    }

    /// Detach the tail emitted since `mark` (a snapshot taken at the segment
    /// start, BEFORE any emission or bind belonging to the segment). Captures
    /// code bytes, ledger atoms (ownership moves out; nothing is released),
    /// reloc entries (unchained from their labels with ref_count decremented,
    /// exactly the rollback discipline — reloc indices >= mark.reloc_len are the
    /// chain tails by construction), label binds strictly inside the segment
    /// (bound_offset > mark.code_len; a bind exactly AT the mark stays put,
    /// matching the rollback boundary rule), and source slots by ledger index
    /// (>= mark.source_len), all made segment-relative. Labels themselves are
    /// NOT captured: LabelIds are function-global and label_len is untouched.
    /// The builder is truncated back to the mark with last_opcode_pos
    /// invalidated. All allocations happen before any builder mutation: OOM
    /// leaves the builder exactly as it was.
    pub fn detachTail(self: *Builder, mark: Snapshot) Error!DetachedSegment {
        const lengths_valid = mark.code_len <= self.code_len and
            mark.atom_len <= self.atom_len and
            mark.label_len <= self.label_len and
            mark.reloc_len <= self.reloc_len and
            mark.source_len <= self.source_len;
        std.debug.assert(lengths_valid);
        if (!lengths_valid) return error.InvalidBytecode;

        if (mark.reloc_len != 0) {
            const newest_survivor = self.relocs[mark.reloc_len - 1];
            const survivor_valid = @as(u64, newest_survivor.operand_offset) + 4 <= mark.code_len;
            std.debug.assert(survivor_valid);
            if (!survivor_valid) return error.InvalidBytecode;
        }
        for (self.relocs[mark.reloc_len..self.reloc_len]) |entry| {
            const entry_valid = entry.operand_offset >= mark.code_len and
                @as(u64, entry.operand_offset) + 4 <= self.code_len;
            std.debug.assert(entry_valid);
            if (!entry_valid) return error.InvalidBytecode;
        }
        for (self.source_slots[mark.source_len..self.source_len]) |slot| {
            const slot_valid = slot.temp_offset >= mark.code_len and slot.temp_offset <= self.code_len;
            std.debug.assert(slot_valid);
            if (!slot_valid) return error.InvalidBytecode;
        }

        // Only labels bound since the mark can be bound inside the segment.
        const log_from = @min(mark.bind_log_len, @as(u32, @intCast(self.bind_log.items.len)));
        var bind_count: usize = 0;
        for (self.bind_log.items[log_from..]) |label_index| {
            const slot = self.label_slots[label_index];
            if (!slot.flags.bound) continue;
            const bind_valid = slot.bound_offset <= self.code_len;
            std.debug.assert(bind_valid);
            if (!bind_valid) return error.InvalidBytecode;
            if (slot.bound_offset > mark.code_len) bind_count += 1;
        }

        const code_count: usize = @intCast(self.code_len - mark.code_len);
        const atom_count: usize = @intCast(self.atom_len - mark.atom_len);
        const reloc_count: usize = @intCast(self.reloc_len - mark.reloc_len);
        const source_count: usize = @intCast(self.source_len - mark.source_len);
        var seg: DetachedSegment = .{};

        if (code_count != 0) {
            seg.code = self.memory.alloc(u8, code_count) catch return error.OutOfMemory;
        }
        errdefer if (seg.code.len != 0) self.memory.free(seg.code);

        if (atom_count != 0) {
            seg.atoms = self.memory.alloc(core.atom.Atom, atom_count) catch return error.OutOfMemory;
        }
        errdefer if (seg.atoms.len != 0) self.memory.free(seg.atoms);

        if (reloc_count != 0) {
            seg.relocs = self.memory.alloc(labels.RelocEntry, reloc_count) catch return error.OutOfMemory;
        }
        errdefer if (seg.relocs.len != 0) self.memory.free(seg.relocs);

        if (bind_count != 0) {
            seg.binds = self.memory.alloc(DetachedSegment.Bind, bind_count) catch return error.OutOfMemory;
        }
        errdefer if (seg.binds.len != 0) self.memory.free(seg.binds);

        if (source_count != 0) {
            seg.sources = self.memory.alloc(SourceSlot, source_count) catch return error.OutOfMemory;
        }
        errdefer if (seg.sources.len != 0) self.memory.free(seg.sources);

        @memcpy(seg.code, self.code[mark.code_len..self.code_len]);
        @memcpy(seg.atoms, self.atom_operands[mark.atom_len..self.atom_len]);
        for (self.relocs[mark.reloc_len..self.reloc_len], seg.relocs) |entry, *detached| {
            detached.* = entry;
            detached.operand_offset -= mark.code_len;
        }
        for (self.source_slots[mark.source_len..self.source_len], seg.sources) |slot, *detached| {
            detached.* = slot;
            detached.temp_offset -= mark.code_len;
        }

        // The relocs past the mark are each label's newest references: pop
        // them off the chains of exactly the labels they name.
        for (self.relocs[mark.reloc_len..self.reloc_len]) |entry| {
            const operand: usize = @intCast(entry.operand_offset);
            const slot = &self.label_slots[std.mem.readInt(u32, self.code[operand..][0..4], .little)];
            var head = slot.first_reloc;
            while (head != labels.no_reloc and head >= mark.reloc_len) {
                std.debug.assert(slot.ref_count > 0);
                slot.ref_count -= 1;
                head = self.relocs[head].next;
            }
            slot.first_reloc = head;
        }

        var bind_index: usize = 0;
        for (self.bind_log.items[log_from..]) |label_index| {
            const slot = &self.label_slots[label_index];
            if (!slot.flags.bound or slot.bound_offset <= mark.code_len) continue;
            seg.binds[bind_index] = .{
                .label_index = label_index,
                .rel_offset = slot.bound_offset - mark.code_len,
            };
            bind_index += 1;
            slot.bound_offset = labels.unbound;
            slot.flags.bound = false;
        }
        std.debug.assert(bind_index == bind_count);
        self.compactBindLog(log_from);

        self.code_len = mark.code_len;
        self.atom_len = mark.atom_len;
        self.reloc_len = mark.reloc_len;
        self.source_len = mark.source_len;
        self.last_opcode_pos = null;
        return seg;
    }

    /// Re-append a detached segment at the current position, shifting every
    /// captured offset by the new base. Jump/aux operands are LabelIds and are
    /// NOT rewritten (no target rebase exists in v2). Validates every captured
    /// reloc against the segment bytes and reserves all destination capacity
    /// before mutating; after success the segment is consumed (its backings are
    /// freed and its atom ownership has moved back into the ledger), and
    /// last_opcode_pos is invalidated. On error the segment is untouched and
    /// still owned by the caller.
    pub fn spliceSegment(self: *Builder, seg: *DetachedSegment) Error!void {
        var previous_reloc_offset: ?u32 = null;
        for (seg.relocs) |entry| {
            const operand_end = @as(u64, entry.operand_offset) + 4;
            if (operand_end > seg.code.len) return error.InvalidBytecode;
            if (previous_reloc_offset) |previous| {
                if (entry.operand_offset <= previous) return error.InvalidBytecode;
            }
            previous_reloc_offset = entry.operand_offset;

            const operand_offset: usize = @intCast(entry.operand_offset);
            const label_index = std.mem.readInt(u32, seg.code[operand_offset..][0..4], .little);
            if (label_index >= self.label_len) return error.InvalidBytecode;
        }
        for (seg.binds) |bind| {
            if (bind.label_index >= self.label_len) return error.InvalidBytecode;
            if (self.label_slots[bind.label_index].flags.bound) return error.InvalidBytecode;
            if (@as(u64, bind.rel_offset) > seg.code.len) return error.InvalidBytecode;
        }
        var previous_source_offset: ?u32 = null;
        for (seg.sources) |slot| {
            if (@as(u64, slot.temp_offset) > seg.code.len) return error.InvalidBytecode;
            if (previous_source_offset) |previous| {
                if (slot.temp_offset < previous) return error.InvalidBytecode;
            }
            previous_source_offset = slot.temp_offset;
        }

        if (seg.relocs.len > @as(usize, std.math.maxInt(u32) - self.reloc_len) or
            seg.sources.len > @as(usize, std.math.maxInt(u32) - self.source_len) or
            seg.atoms.len > @as(usize, std.math.maxInt(u32) - self.atom_len))
        {
            return error.BytecodeOverflow;
        }

        try self.reserveCode(seg.code.len);
        try self.reserveBinds(seg.binds.len);
        try self.reserveBuffer(labels.RelocEntry, &self.relocs, self.reloc_len, seg.relocs.len, side_table_min_capacity);
        try self.reserveBuffer(SourceSlot, &self.source_slots, self.source_len, seg.sources.len, side_table_min_capacity);
        try self.reserveBuffer(core.atom.Atom, &self.atom_operands, self.atom_len, seg.atoms.len, side_table_min_capacity);

        const new_base = self.code_len;
        const code_index: usize = @intCast(new_base);
        @memcpy(self.code[code_index..][0..seg.code.len], seg.code);

        const atom_index: usize = @intCast(self.atom_len);
        @memcpy(self.atom_operands[atom_index..][0..seg.atoms.len], seg.atoms);
        self.atom_len += @intCast(seg.atoms.len);

        for (seg.binds) |bind| {
            const slot = &self.label_slots[bind.label_index];
            slot.bound_offset = new_base + bind.rel_offset;
            slot.flags.bound = true;
            self.bind_high_water = @max(self.bind_high_water, slot.bound_offset);
            self.bind_log.appendAssumeCapacity(bind.label_index);
        }

        for (seg.sources) |source| {
            var shifted = source;
            shifted.temp_offset += new_base;
            if (builtin.mode == .debug) {
                std.debug.assert(self.source_len == 0 or
                    self.source_slots[self.source_len - 1].temp_offset <= shifted.temp_offset);
            }
            self.source_slots[self.source_len] = shifted;
            self.source_len += 1;
        }

        for (seg.relocs) |entry| {
            const relative_operand: usize = @intCast(entry.operand_offset);
            const label_index = std.mem.readInt(u32, seg.code[relative_operand..][0..4], .little);
            const slot = &self.label_slots[label_index];
            const operand_offset = new_base + entry.operand_offset;
            const reloc_index = self.reloc_len;
            self.relocs[reloc_index] = .{
                .next = slot.first_reloc,
                .operand_offset = operand_offset,
                .kind = entry.kind,
            };
            slot.first_reloc = reloc_index;
            slot.ref_count += 1;
            if (slot.flags.bound and slot.bound_offset < operand_offset) {
                slot.flags.backward_target = true;
            }
            self.reloc_len += 1;
        }

        self.code_len += @intCast(seg.code.len);
        self.invalidateLastOpcode();
        self.freeSegmentBackings(seg);
    }

    /// Release a segment that will not be spliced (error paths): item-wise atom
    /// release, then backings freed. Idempotent.
    pub fn discardSegment(self: *Builder, seg: *DetachedSegment) void {
        self.freeSegmentBackings(seg);
    }

    /// Control-flow merge: forget the last opcode so no peephole fuses across
    /// the join (qjs sets fd->last_opcode_pos = -1 at labels).
    pub fn invalidateLastOpcode(self: *Builder) void {
        self.last_opcode_pos = null;
    }

    fn freeSegmentBackings(self: *Builder, seg: *DetachedSegment) void {
        if (seg.code.len != 0) self.memory.free(seg.code);
        if (seg.atoms.len != 0) self.memory.free(seg.atoms);
        if (seg.relocs.len != 0) self.memory.free(seg.relocs);
        if (seg.binds.len != 0) self.memory.free(seg.binds);
        if (seg.sources.len != 0) self.memory.free(seg.sources);
        seg.* = .{};
    }

    inline fn reserveCode(self: *Builder, need: usize) Error!void {
        // One event per emitted instruction, plus one per spliced segment.
        // Legacy counts its byte-append events, so the measures are comparable
        // emission funnels rather than byte-identical totals.
        const required = @as(u64, self.code_len) + @as(u64, @intCast(need));
        if (required > std.math.maxInt(u32)) return error.BytecodeOverflow;
        try self.reserveBuffer(u8, &self.code, self.code_len, need, code_min_capacity);
    }
};

test {
    _ = Builder;
}

fn expectRelocChain(
    b: *const Builder,
    label: LabelId,
    expected_offsets: []const u32,
    expected_kinds: []const labels.RelocKind,
) !void {
    try std.testing.expectEqual(expected_offsets.len, expected_kinds.len);
    const slot = b.label_slots[label.index()];
    try std.testing.expectEqual(@as(u32, @intCast(expected_offsets.len)), slot.ref_count);

    var reloc_index = slot.first_reloc;
    var previous_index = labels.no_reloc;
    for (expected_offsets, expected_kinds) |expected_offset, expected_kind| {
        try std.testing.expect(reloc_index != labels.no_reloc);
        try std.testing.expect(reloc_index < b.reloc_len);
        try std.testing.expect(reloc_index < previous_index);
        const entry = b.relocs[reloc_index];
        try std.testing.expectEqual(expected_offset, entry.operand_offset);
        try std.testing.expectEqual(expected_kind, entry.kind);
        const operand_offset: usize = @intCast(entry.operand_offset);
        try std.testing.expectEqual(
            label.index(),
            std.mem.readInt(u32, b.code[operand_offset..][0..4], .little),
        );
        previous_index = reloc_index;
        reloc_index = entry.next;
    }
    try std.testing.expectEqual(labels.no_reloc, reloc_index);
}

test "compiler.builder: jump emission, bind, reloc chains" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const label = try b.newLabel();
    try b.emitJump(0x21, label);
    try std.testing.expectEqual(@as(u32, 5), b.code_len);
    try std.testing.expectEqual(@as(u8, 0x21), b.code[0]);
    try std.testing.expectEqual(label.index(), std.mem.readInt(u32, b.code[1..5], .little));
    try std.testing.expectEqual(@as(u32, 1), b.label_slots[label.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), b.label_slots[label.index()].first_reloc);
    try std.testing.expectEqual(@as(u32, 1), b.relocs[0].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.jump32, b.relocs[0].kind);
    try std.testing.expect(!b.label_slots[label.index()].flags.backward_target);

    try b.bindLabel(label);
    try std.testing.expectEqual(@as(u32, 5), b.label_slots[label.index()].bound_offset);
    try std.testing.expect(b.label_slots[label.index()].flags.bound);
    try std.testing.expectError(error.InvalidBytecode, b.bindLabel(label));

    try b.emitOp(0x01);
    try std.testing.expectEqual(@as(?u32, 5), b.last_opcode_pos);
    try b.emitJump(0x21, label);
    try std.testing.expectEqual(@as(u32, 2), b.label_slots[label.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 1), b.label_slots[label.index()].first_reloc);
    try std.testing.expectEqual(@as(u32, 0), b.relocs[1].next);
    try std.testing.expectEqual(labels.no_reloc, b.relocs[0].next);
    try std.testing.expect(b.label_slots[label.index()].flags.backward_target);

    try std.testing.expectError(error.InvalidBytecode, b.emitJump(0x21, @fromBackingInt(@intCast(99))));
}

test "compiler.builder: retargetLabelRefs merges a pending identity into a bound one" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    // The switch shape: two pending dispatch jumps, then a bound default body,
    // then one more pending jump behind it.
    const pending = try b.newLabel();
    const target = try b.newLabel();
    const other = try b.newLabel();
    try b.emitJump(0x21, pending); // reloc 0, operand 1  (forward)
    try b.emitJump(0x21, other); // reloc 1, operand 6  (an unrelated chain)
    try b.emitOp(0x01); // 10
    try b.bindLabel(target); // 11
    try b.emitOp(0x02); // 11
    try b.emitJump(0x21, pending); // reloc 2, operand 13 (backward once merged)
    try b.bindLabel(other);

    try std.testing.expectEqual(@as(u32, 2), b.label_slots[pending.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), b.label_slots[target.index()].ref_count);
    try std.testing.expect(!b.label_slots[target.index()].flags.backward_target);

    try b.retargetLabelRefs(pending, target);

    // Both operands now name `target`, and only `target` holds the references.
    try std.testing.expectEqual(target.index(), std.mem.readInt(u32, b.code[1..5], .little));
    try std.testing.expectEqual(target.index(), std.mem.readInt(u32, b.code[13..17], .little));
    try std.testing.expectEqual(other.index(), std.mem.readInt(u32, b.code[6..10], .little));
    try std.testing.expectEqual(@as(u32, 2), b.label_slots[target.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), b.label_slots[pending.index()].ref_count);
    try std.testing.expectEqual(labels.no_reloc, b.label_slots[pending.index()].first_reloc);
    // The jump at 13 sits behind the bind at 11.
    try std.testing.expect(b.label_slots[target.index()].flags.backward_target);
    // The merged identity aliases the boundary it moved into; every label a
    // function creates has to end up bound.
    try std.testing.expect(b.label_slots[pending.index()].flags.bound);
    try std.testing.expectEqual(
        b.label_slots[target.index()].bound_offset,
        b.label_slots[pending.index()].bound_offset,
    );
    // Chains stay strictly descending by reloc index, which rollback/detach
    // both depend on.
    try expectRelocChain(&b, target, &.{ 13, 1 }, &.{ .jump32, .jump32 });
    // `other`'s chain is untouched.
    try expectRelocChain(&b, other, &.{6}, &.{.jump32});

    // Fail-closed: a bound source, an unbound destination, self-merge and a
    // foreign id are all rejected.
    try std.testing.expectError(error.InvalidBytecode, b.retargetLabelRefs(pending, target));
    try std.testing.expectError(error.InvalidBytecode, b.retargetLabelRefs(target, target));
    const unbound_dest = try b.newLabel();
    const fresh = try b.newLabel();
    try std.testing.expectError(error.InvalidBytecode, b.retargetLabelRefs(fresh, unbound_dest));
    try std.testing.expectError(
        error.InvalidBytecode,
        b.retargetLabelRefs(fresh, @as(LabelId, @fromBackingInt(@intCast(99)))),
    );
}

test "compiler.builder: s2g4 scope ref owns atom and chains aux relocation" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const atom_id = try table.internString("qcp1_s2g4_scope_ref");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const label = try b.newLabel();
    try b.emitJump(0x21, label);
    const snap = b.snapshot();

    try b.emitScopeRefOpOwned(0xd1, atom_id, label, 0x1234);
    try std.testing.expectEqual(@as(u32, 16), b.code_len);
    try std.testing.expectEqual(@as(?u32, 5), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u8, 0xd1), b.code[5]);
    try std.testing.expectEqual(atom_id.raw(), std.mem.readInt(u32, b.code[6..10], .little));
    try std.testing.expectEqual(label.index(), std.mem.readInt(u32, b.code[10..14], .little));
    try std.testing.expectEqual(@as(u16, 0x1234), std.mem.readInt(u16, b.code[14..16], .little));
    try std.testing.expectEqual(@as(u32, 2), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 2), b.label_slots[label.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 1), b.label_slots[label.index()].first_reloc);
    try std.testing.expectEqual(@as(u32, 0), b.relocs[1].next);
    try std.testing.expectEqual(@as(u32, 10), b.relocs[1].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.aux32, b.relocs[1].kind);
    try std.testing.expect(!b.label_slots[label.index()].flags.backward_target);

    try b.bindLabel(label);
    try b.emitScopeRefOpOwned(0xd2, atom_id, label, 0xabcd);
    try std.testing.expectEqual(@as(u32, 27), b.code_len);
    try std.testing.expectEqual(@as(?u32, 16), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u32, 3), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 3), b.label_slots[label.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 2), b.label_slots[label.index()].first_reloc);
    try std.testing.expectEqual(@as(u32, 1), b.relocs[2].next);
    try std.testing.expectEqual(@as(u32, 21), b.relocs[2].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.aux32, b.relocs[2].kind);
    try std.testing.expect(b.label_slots[label.index()].flags.backward_target);

    b.rollback(snap);
    try std.testing.expectEqual(snap.code_len, b.code_len);
    try std.testing.expectEqual(snap.atom_len, b.atom_len);
    try std.testing.expectEqual(snap.reloc_len, b.reloc_len);
    try std.testing.expectEqual(@as(u32, 1), b.label_slots[label.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), b.label_slots[label.index()].first_reloc);
    try std.testing.expect(!b.label_slots[label.index()].flags.bound);

    const code_len_before_invalid = b.code_len;
    const reloc_len_before_invalid = b.reloc_len;
    const invalid_owned_atom = atom_id;
    try std.testing.expectError(
        error.InvalidBytecode,
        b.emitScopeRefOpOwned(0xd3, invalid_owned_atom, @fromBackingInt(@intCast(99)), 0),
    );
    try std.testing.expectEqual(code_len_before_invalid, b.code_len);
    try std.testing.expectEqual(reloc_len_before_invalid, b.reloc_len);
}

test "compiler.builder: compact immediate emission and rollback" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const empty = b.snapshot();

    try b.emitOpU8(0xa1, 0x7f);
    try std.testing.expectEqual(@as(u32, 2), b.code_len);
    try std.testing.expectEqual(@as(?u32, 0), b.last_opcode_pos);
    try std.testing.expectEqualSlices(u8, &.{ 0xa1, 0x7f }, b.code[0..2]);
    b.rollback(empty);
    try std.testing.expectEqual(empty.code_len, b.code_len);
    try std.testing.expectEqual(empty.last_opcode_pos, b.last_opcode_pos);

    try b.emitOpU16(0xb2, 0x1234);
    try std.testing.expectEqual(@as(u32, 3), b.code_len);
    try std.testing.expectEqual(@as(?u32, 0), b.last_opcode_pos);
    try std.testing.expectEqualSlices(u8, &.{ 0xb2, 0x34, 0x12 }, b.code[0..3]);
    b.rollback(empty);
    try std.testing.expectEqual(empty.code_len, b.code_len);
    try std.testing.expectEqual(empty.last_opcode_pos, b.last_opcode_pos);

    try b.emitOpI32(0xc3, -2);
    try std.testing.expectEqual(@as(u32, 5), b.code_len);
    try std.testing.expectEqual(@as(?u32, 0), b.last_opcode_pos);
    try std.testing.expectEqualSlices(u8, &.{ 0xc3, 0xfe, 0xff, 0xff, 0xff }, b.code[0..5]);
    b.rollback(empty);
    try std.testing.expectEqual(empty.code_len, b.code_len);
    try std.testing.expectEqual(empty.last_opcode_pos, b.last_opcode_pos);
}

test "compiler.builder: s2g4 compact atom immediates own refs" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const atom_id = try table.internString("qcp1_s2g4_compact_atom");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const empty = b.snapshot();
    try b.emitOpU32(0xc1, 0x78563412);
    try std.testing.expectEqual(@as(u32, 5), b.code_len);
    try std.testing.expectEqual(@as(?u32, 0), b.last_opcode_pos);
    try std.testing.expectEqualSlices(u8, &.{ 0xc1, 0x12, 0x34, 0x56, 0x78 }, b.code[0..5]);

    try b.emitAtomOpU8Owned(0xc2, atom_id, 0xa5);
    try std.testing.expectEqual(@as(u32, 11), b.code_len);
    try std.testing.expectEqual(@as(?u32, 5), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u8, 0xc2), b.code[5]);
    try std.testing.expectEqual(atom_id.raw(), std.mem.readInt(u32, b.code[6..10], .little));
    try std.testing.expectEqual(@as(u8, 0xa5), b.code[10]);

    try b.emitAtomOpU16Owned(0xc3, atom_id, 0x1234);
    try std.testing.expectEqual(@as(u32, 18), b.code_len);
    try std.testing.expectEqual(@as(?u32, 11), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u8, 0xc3), b.code[11]);
    try std.testing.expectEqual(atom_id.raw(), std.mem.readInt(u32, b.code[12..16], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12 }, b.code[16..18]);
    try std.testing.expectEqual(@as(u32, 2), b.atom_len);
    try std.testing.expectEqual(atom_id, b.atom_operands[0]);
    try std.testing.expectEqual(atom_id, b.atom_operands[1]);

    b.rollback(empty);
    try std.testing.expectEqual(@as(u32, 0), b.code_len);
    try std.testing.expectEqual(@as(u32, 0), b.atom_len);

    try b.emitAtomOpU8Owned(0xc4, atom_id, 0x5a);
    try b.emitAtomOpU16Owned(0xc5, atom_id, 0xabcd);
    b.deinit();
}

test "compiler.builder: s2g4 take last atom operand" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const atom_id = try table.internString("qcp1_s2g4_truncate_atom");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    try b.addSourceMarker(1, 1);
    const label = try b.newLabel();
    try b.bindLabel(label);
    try b.emitJump(0x21, label);
    const op_start = b.code_len;
    try std.testing.expectEqual(@as(u32, 5), op_start);
    try b.addSourceMarker(2, 2);
    try b.emitAtomOpOwned(0xd4, atom_id);
    try b.addSourceMarker(3, 3);
    try std.testing.expectEqual(@as(u32, 3), b.source_len);
    try std.testing.expectEqual(op_start, b.source_slots[1].temp_offset);
    try std.testing.expectEqual(@as(u32, 10), b.source_slots[2].temp_offset);

    const returned_atom = try b.takeLastAtomOwned();
    try std.testing.expectEqual(atom_id, returned_atom);
    try std.testing.expectEqual(@as(u32, 0), b.atom_len);
    try std.testing.expectError(error.InvalidBytecode, b.takeLastAtomOwned());
}

test "compiler.builder: lvalue atom take and opcode rewind are one transaction" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const atom_id = try table.internString("lvalue_transaction_atom");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    try b.emitOp(0x20);
    const op_start = b.code_len;
    try b.addSourceMarker(2, 2);
    try b.emitAtomOpU16Owned(0xd5, atom_id, 7);
    try b.addSourceMarker(3, 3);

    try std.testing.expectError(
        error.InvalidBytecode,
        b.takeTrailingAtomOpcodeOwned(op_start, 0xd4, atom_id),
    );
    try std.testing.expectEqual(@as(u32, 1), b.atom_len);
    try std.testing.expectEqual(op_start + 7, b.code_len);

    const owned = try b.takeTrailingAtomOpcodeOwned(op_start, 0xd5, atom_id);
    try std.testing.expectEqual(atom_id, owned);
    try std.testing.expectEqual(@as(u32, 0), b.atom_len);
    try std.testing.expectEqual(op_start, b.code_len);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u32, 1), b.source_len);
    try std.testing.expectEqual(op_start, b.source_slots[0].temp_offset);
}

test "compiler.builder: s2g4 detach and splice preserves global labels" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const pre_atom = try table.internString("qcp1_s2g4_pre_atom");
    const segment_atom = try table.internString("qcp1_s2g4_segment_atom");
    const scope_atom = try table.internString("qcp1_s2g4_scope_atom");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const label_a = try b.newLabel();
    const label_c = try b.newLabel();
    try b.bindLabel(label_a);
    try b.emitJump(0xe0, label_a);
    try b.emitAtomOpOwned(0xe1, pre_atom);
    try b.addSourceMarker(10, 10);
    try b.bindLabel(label_c);
    const mark = b.snapshot();
    try std.testing.expectEqual(@as(u32, 10), mark.code_len);

    try b.emitJump(0xe2, label_a);
    const label_b = try b.newLabel();
    try b.emitJump(0xe3, label_b);
    try b.emitOp(0xe4);
    try b.bindLabel(label_b);
    try b.emitAtomOpOwned(0xe5, segment_atom);
    try b.addSourceMarker(20, 20);
    try b.emitScopeRefOpOwned(0xe6, scope_atom, label_c, 0x5678);

    try std.testing.expectEqual(@as(u32, 37), b.code_len);
    try std.testing.expectEqual(@as(u32, 3), b.atom_len);
    try std.testing.expectEqual(@as(u32, 4), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 3), b.label_len);
    try std.testing.expectEqual(@as(u32, 2), b.source_len);
    try expectRelocChain(&b, label_a, &.{ 11, 1 }, &.{ .jump32, .jump32 });
    try expectRelocChain(&b, label_b, &.{16}, &.{.jump32});
    try expectRelocChain(&b, label_c, &.{31}, &.{.aux32});

    var seg = try b.detachTail(mark);
    defer b.discardSegment(&seg);
    try std.testing.expectEqual(mark.code_len, b.code_len);
    try std.testing.expectEqual(mark.atom_len, b.atom_len);
    try std.testing.expectEqual(mark.reloc_len, b.reloc_len);
    try std.testing.expectEqual(mark.source_len, b.source_len);
    try std.testing.expectEqual(@as(u32, 3), b.label_len);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos);
    try expectRelocChain(&b, label_a, &.{1}, &.{.jump32});
    try expectRelocChain(&b, label_b, &.{}, &.{});
    try expectRelocChain(&b, label_c, &.{}, &.{});
    try std.testing.expect(!b.label_slots[label_b.index()].flags.bound);
    try std.testing.expectEqual(labels.unbound, b.label_slots[label_b.index()].bound_offset);
    try std.testing.expect(b.label_slots[label_c.index()].flags.bound);
    try std.testing.expectEqual(mark.code_len, b.label_slots[label_c.index()].bound_offset);

    try std.testing.expectEqual(@as(usize, 27), seg.code.len);
    try std.testing.expectEqual(@as(usize, 2), seg.atoms.len);
    try std.testing.expectEqual(segment_atom, seg.atoms[0]);
    try std.testing.expectEqual(scope_atom, seg.atoms[1]);
    try std.testing.expectEqual(@as(usize, 3), seg.relocs.len);
    try std.testing.expectEqual(@as(u32, 1), seg.relocs[0].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.jump32, seg.relocs[0].kind);
    try std.testing.expectEqual(@as(u32, 6), seg.relocs[1].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.jump32, seg.relocs[1].kind);
    try std.testing.expectEqual(@as(u32, 21), seg.relocs[2].operand_offset);
    try std.testing.expectEqual(labels.RelocKind.aux32, seg.relocs[2].kind);
    try std.testing.expectEqual(@as(usize, 1), seg.binds.len);
    try std.testing.expectEqual(label_b.index(), seg.binds[0].label_index);
    try std.testing.expectEqual(@as(u32, 11), seg.binds[0].rel_offset);
    try std.testing.expectEqual(@as(usize, 1), seg.sources.len);
    try std.testing.expectEqual(@as(u32, 16), seg.sources[0].temp_offset);

    var detached_bytes: [27]u8 = undefined;
    @memcpy(detached_bytes[0..], seg.code);
    try b.emitOp(0xef);
    try b.addSourceMarker(30, 30);
    const new_base = b.code_len;
    try std.testing.expectEqual(@as(u32, 11), new_base);

    try b.spliceSegment(&seg);
    try std.testing.expectEqual(@as(u32, 38), b.code_len);
    try std.testing.expectEqualSlices(u8, &detached_bytes, b.code[new_base..b.code_len]);
    try std.testing.expectEqual(@as(u32, 3), b.atom_len);
    try std.testing.expectEqual(pre_atom, b.atom_operands[0]);
    try std.testing.expectEqual(segment_atom, b.atom_operands[1]);
    try std.testing.expectEqual(scope_atom, b.atom_operands[2]);
    try std.testing.expectEqual(@as(u32, 4), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 3), b.label_len);
    try std.testing.expect(b.label_slots[label_b.index()].flags.bound);
    try std.testing.expectEqual(new_base + 11, b.label_slots[label_b.index()].bound_offset);
    try expectRelocChain(&b, label_a, &.{ 12, 1 }, &.{ .jump32, .jump32 });
    try expectRelocChain(&b, label_b, &.{17}, &.{.jump32});
    try expectRelocChain(&b, label_c, &.{32}, &.{.aux32});
    try std.testing.expectEqual(label_a.index(), std.mem.readInt(u32, b.code[12..16], .little));
    try std.testing.expectEqual(label_b.index(), std.mem.readInt(u32, b.code[17..21], .little));
    try std.testing.expectEqual(label_c.index(), std.mem.readInt(u32, b.code[32..36], .little));
    try std.testing.expect(b.label_slots[label_a.index()].flags.backward_target);
    try std.testing.expect(!b.label_slots[label_b.index()].flags.backward_target);
    try std.testing.expect(b.label_slots[label_c.index()].flags.backward_target);
    try std.testing.expectEqual(@as(u32, 3), b.source_len);
    try std.testing.expectEqual(@as(u32, 10), b.source_slots[0].temp_offset);
    try std.testing.expectEqual(@as(u32, 11), b.source_slots[1].temp_offset);
    try std.testing.expectEqual(@as(u32, 27), b.source_slots[2].temp_offset);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos);
    try std.testing.expectEqual(@as(usize, 0), seg.code.len);
    try std.testing.expectEqual(@as(usize, 0), seg.atoms.len);
    try std.testing.expectEqual(@as(usize, 0), seg.relocs.len);
    try std.testing.expectEqual(@as(usize, 0), seg.binds.len);
    try std.testing.expectEqual(@as(usize, 0), seg.sources.len);

    b.discardSegment(&seg);
    b.deinit();
}

test "compiler.builder: s2g4 empty segment splice invalidates last opcode" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    try b.emitOp(0xf0);
    const mark = b.snapshot();
    var seg = try b.detachTail(mark);
    defer b.discardSegment(&seg);
    try std.testing.expectEqual(mark.code_len, b.code_len);
    try std.testing.expectEqual(mark.atom_len, b.atom_len);
    try std.testing.expectEqual(mark.reloc_len, b.reloc_len);
    try std.testing.expectEqual(mark.source_len, b.source_len);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos);
    try std.testing.expectEqual(@as(usize, 0), seg.code.len);
    try std.testing.expectEqual(@as(usize, 0), seg.atoms.len);
    try std.testing.expectEqual(@as(usize, 0), seg.relocs.len);
    try std.testing.expectEqual(@as(usize, 0), seg.binds.len);
    try std.testing.expectEqual(@as(usize, 0), seg.sources.len);

    try b.emitOp(0xf1);
    try std.testing.expectEqual(@as(?u32, 1), b.last_opcode_pos);
    try b.spliceSegment(&seg);
    try std.testing.expectEqual(@as(u32, 2), b.code_len);
    try std.testing.expectEqualSlices(u8, &.{ 0xf0, 0xf1 }, b.code[0..2]);
    try std.testing.expectEqual(@as(?u32, null), b.last_opcode_pos);

    b.discardSegment(&seg);
    b.discardSegment(&seg);
}

fn s2g4OomScript(allocator: std.mem.Allocator) !void {
    const acct = try runtime_owner.createAllocationTestRuntime(allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const atom_id = try table.internString("qcp1_s2g4_oom_atom");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const label_c = try b.newLabel();
    try b.bindLabel(label_c);
    try b.emitOpU32(0x70, 0x12345678);
    try b.emitAtomOpU8Owned(0x71, atom_id, 0x9a);
    try b.emitAtomOpU16Owned(0x72, atom_id, 0xbcde);
    const mark = b.snapshot();

    const label_b = try b.newLabel();
    try b.emitJump(0x80, label_b);
    var jump_index: u8 = 0;
    while (jump_index < 6) : (jump_index += 1) {
        try b.emitJump(0x81 + jump_index, label_c);
    }
    try b.emitScopeRefOpOwned(0x90, atom_id, label_c, 0x2468);
    var atom_index: u8 = 0;
    while (atom_index < 5) : (atom_index += 1) {
        try b.emitAtomOpOwned(0xa0 + atom_index, atom_id);
    }
    try b.bindLabel(label_b);
    var marker_index: i32 = 0;
    while (marker_index < 8) : (marker_index += 1) {
        try b.addSourceMarker(100 + marker_index, 1);
    }

    try std.testing.expectEqual(@as(u32, 89), b.code_len);
    try std.testing.expectEqual(@as(u32, 8), b.atom_len);
    try std.testing.expectEqual(@as(u32, 8), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 8), b.source_len);

    var seg: DetachedSegment = .{};
    defer b.discardSegment(&seg);
    seg = try b.detachTail(mark);
    try std.testing.expectEqual(@as(usize, 71), seg.code.len);
    try std.testing.expectEqual(@as(usize, 6), seg.atoms.len);
    try std.testing.expectEqual(@as(usize, 8), seg.relocs.len);
    try std.testing.expectEqual(@as(usize, 1), seg.binds.len);
    try std.testing.expectEqual(@as(usize, 8), seg.sources.len);

    var interim_index: u8 = 0;
    while (interim_index < 40) : (interim_index += 1) {
        try b.emitOp(0xc0 + interim_index);
    }
    try b.emitJump(0xe8, label_c);
    try b.emitAtomOpOwned(0xe9, atom_id);
    try b.addSourceMarker(200, 1);

    try b.spliceSegment(&seg);
    try std.testing.expectEqual(@as(u32, 139), b.code_len);
    try std.testing.expectEqual(@as(u32, 9), b.atom_len);
    try std.testing.expectEqual(@as(u32, 9), b.reloc_len);
    try std.testing.expectEqual(@as(u32, 9), b.source_len);
    try std.testing.expect(b.label_slots[label_b.index()].flags.bound);
    try std.testing.expectEqual(@as(usize, 0), seg.code.len);

    b.deinit();
}

test "compiler.builder: s2g4 allocation failure sweep balances detached atoms" {
    try s2g4OomScript(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, s2g4OomScript, .{});
}

test "compiler.builder: snapshot rollback restores chains, atoms, markers" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    const l0 = try b.newLabel();
    try b.emitJump(0x21, l0);
    const atom_id = try table.internString("qcp1a_smoke");
    try b.emitAtomOpOwned(0x30, atom_id);
    try b.addSourceMarker(1, 1);
    const snap = b.snapshot();

    try b.emitJump(0x21, l0);
    try b.emitJump(0x21, l0);
    const l1 = try b.newLabel();
    try b.emitJump(0x22, l1);
    try b.bindLabel(l1);
    try b.bindLabel(l0);
    try b.emitAtomOpOwned(0x30, atom_id);
    try b.addSourceMarker(2, 2);
    b.invalidateLastOpcode();

    b.rollback(snap);
    try std.testing.expectEqual(snap.code_len, b.code_len);
    try std.testing.expectEqual(snap.atom_len, b.atom_len);
    try std.testing.expectEqual(snap.label_len, b.label_len);
    try std.testing.expectEqual(snap.reloc_len, b.reloc_len);
    try std.testing.expectEqual(snap.source_len, b.source_len);
    try std.testing.expectEqual(@as(u32, 1), b.label_slots[l0.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), b.label_slots[l0.index()].first_reloc);
    try std.testing.expect(!b.label_slots[l0.index()].flags.bound);
    try std.testing.expectEqual(labels.unbound, b.label_slots[l0.index()].bound_offset);
    try std.testing.expectEqual(snap.last_opcode_pos, b.last_opcode_pos);

    try b.emitJump(0x21, l0);
    b.deinit();
    b.deinit();
}

test "compiler.builder: inferred-name patches keep code and atom ownership in lockstep" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    const placeholder = try table.internString("builder-name-placeholder");
    const inferred = try table.internString("builder-inferred-name");

    var b = Builder.init(acct.nativeAllocator(), &table);
    defer b.deinit();

    try b.emitAtomOpOwned(0x40, placeholder);
    try b.replaceAtomOperand(0, 0, 0x40, placeholder, inferred);
    try std.testing.expectEqual(inferred.raw(), std.mem.readInt(u32, b.code[1..5], .little));
    try std.testing.expectEqual(inferred, b.atom_operands[0]);

    try b.addSourceMarker(7, 3);
    try b.emitAtomOpOwned(0x41, core.atom.null_atom);
    try std.testing.expectEqual(@as(u32, 10), b.code_len);
    try std.testing.expectEqual(@as(u32, 2), b.atom_len);
    try b.rewriteTrailingAtomOpAsPlain(0x41, core.atom.null_atom, 0x42);
    try std.testing.expectEqual(@as(u32, 6), b.code_len);
    try std.testing.expectEqual(@as(u8, 0x40), b.code[0]);
    try std.testing.expectEqual(inferred.raw(), std.mem.readInt(u32, b.code[1..5], .little));
    try std.testing.expectEqual(@as(u8, 0x42), b.code[5]);
    try std.testing.expectEqual(@as(u32, 1), b.atom_len);
    try std.testing.expectEqual(@as(?u32, 5), b.last_opcode_pos);
    try std.testing.expectEqual(@as(u32, 1), b.source_len);
    try std.testing.expectEqual(@as(u32, 5), b.source_slots[0].temp_offset);

    b.deinit();
}

test "compiler.builder: a created builder outgrows its shared block and releases everything" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();

    // One that never leaves its first capacities.
    const small = try Builder.create(acct.nativeAllocator(), &table);
    const small_label = try small.newLabel();
    try small.emitJump(0x21, small_label);
    try small.bindLabel(small_label);
    try small.addSourceMarker(1, 1);
    try std.testing.expect(inBlock(small.block, small.code.ptr));
    small.destroy(acct.nativeAllocator());

    // One whose every buffer grows out of the block, with the contents kept.
    const big = try Builder.create(acct.nativeAllocator(), &table);
    defer big.destroy(acct.nativeAllocator());
    var created: [3 * side_table_min_capacity]LabelId = undefined;
    for (&created, 0..) |*label, index| {
        label.* = try big.newLabel();
        try big.addSourceMarker(@intCast(index + 1), 1);
        try big.emitJump(0x21, label.*);
        try big.emitAtomOpOwned(0x22, core.atom.ids.length);
    }
    try std.testing.expect(big.code_len > code_min_capacity);
    for ([_]*const anyopaque{ big.code.ptr, big.atom_operands.ptr, big.label_slots.ptr, big.relocs.ptr, big.source_slots.ptr }) |ptr| {
        try std.testing.expect(!inBlock(big.block, ptr));
    }
    for (created, 0..) |label, index| {
        try std.testing.expectEqual(@as(u32, 1), big.label_slots[label.index()].ref_count);
        try std.testing.expectEqual(@as(i32, @intCast(index + 1)), big.source_slots[index].line);
        try std.testing.expectEqual(core.atom.ids.length, big.atom_operands[index]);
    }
    try std.testing.expectEqual(@as(u8, 0x21), big.code[0]);
}

test "compiler.builder: bind history stays with the builder across compaction and regrowth" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();
    const memory = acct.nativeAllocator();
    var b = try Builder.create(memory, &table);
    defer b.destroy(memory);
    const first = try b.newLabel();
    try b.bindLabel(first);
    try std.testing.expect(inBlock(b.block, b.bind_log.items.ptr));

    const compacted = try b.compact();
    b = compacted.builder;
    defer memory.free(compacted.spare.?);
    try std.testing.expect(inBlock(b.block, b.bind_log.items.ptr));
    try std.testing.expectEqual(b.bind_log.items.len, b.bind_log.capacity);

    const mark = b.snapshot();
    try b.emitOp(0x21);
    const second = try b.newLabel();
    try b.bindLabel(second);
    try std.testing.expectEqualSlices(u32, &.{ first.index(), second.index() }, b.bind_log.items);
    try std.testing.expect(!inBlock(b.block, b.bind_log.items.ptr));
    b.rollback(mark);
    try std.testing.expectEqualSlices(u32, &.{first.index()}, b.bind_log.items);
}

test "compiler.builder: compact keeps the contents in an exact block and hands the first block back" {
    const acct = try runtime_owner.createAllocationTestRuntime(std.testing.allocator);
    defer acct.destroy();
    var table = core.atom.AtomTable.init(acct);
    defer table.deinit();
    const memory = acct.nativeAllocator();

    // A small function: everything is still in the first block.
    var small = try Builder.create(memory, &table);
    const small_label = try small.newLabel();
    try small.emitJump(0x21, small_label);
    try small.bindLabel(small_label);
    try small.addSourceMarker(7, 3);
    try small.emitAtomOpOwned(0x22, core.atom.ids.length);
    const small_code_len = small.code_len;
    const first_block = small.block;

    const compacted = try small.compact();
    small = compacted.builder;
    try std.testing.expectEqual(first_block.ptr, compacted.spare.?.ptr);
    try std.testing.expectEqual(Builder.block_bytes, compacted.spare.?.len);
    try std.testing.expect(small.block.len < Builder.block_bytes / 4);
    try std.testing.expectEqual(small_code_len, small.code_len);
    try std.testing.expectEqual(@as(usize, small_code_len), small.code.len);
    try std.testing.expectEqual(@as(usize, small.atom_len), small.atom_operands.len);
    try std.testing.expectEqual(@as(usize, small.label_len), small.label_slots.len);
    try std.testing.expectEqual(@as(usize, small.reloc_len), small.relocs.len);
    try std.testing.expectEqual(@as(usize, small.source_len), small.source_slots.len);
    try std.testing.expectEqual(@as(u8, 0x21), small.code[0]);
    try std.testing.expectEqual(@as(u8, 0x22), small.code[5]);
    try std.testing.expect(small.label_slots[small_label.index()].flags.bound);
    try std.testing.expectEqual(@as(u32, 5), small.label_slots[small_label.index()].bound_offset);
    try std.testing.expectEqual(@as(i32, 7), small.source_slots[0].line);
    try std.testing.expectEqual(core.atom.ids.length, small.atom_operands[0]);
    // A compact Builder is its own block's only tenant, and compacting it
    // again changes nothing.
    const again = try small.compact();
    try std.testing.expectEqual(small, again.builder);
    try std.testing.expect(again.spare == null);
    // It still takes emission: the buffers regrow out of the exact block.
    const late_label = try small.newLabel();
    try small.emitJump(0x21, late_label);
    try small.addSourceMarker(8, 1);
    try std.testing.expectEqual(small_code_len + 5, small.code_len);
    try std.testing.expect(!inBlock(small.block, small.code.ptr));
    try std.testing.expectEqual(@as(u8, 0x21), small.code[0]);
    small.destroy(memory);

    // The block that was handed back starts the next function, and a
    // function that had outgrown it leaves its heap buffers behind too
    // (the leak check is the testing allocator's).
    var big = Builder.createInBlock(memory, memory, &table, compacted.spare.?);
    var created: [3 * side_table_min_capacity]LabelId = undefined;
    for (&created, 0..) |*label, index| {
        label.* = try big.newLabel();
        try big.addSourceMarker(@intCast(index + 1), 1);
        try big.emitJump(0x21, label.*);
        try big.emitAtomOpOwned(0x22, core.atom.ids.length);
    }
    try std.testing.expect(!inBlock(big.block, big.code.ptr));
    const big_code_len = big.code_len;
    const big_compacted = try big.compact();
    big = big_compacted.builder;
    defer big.destroy(memory);
    defer memory.free(big_compacted.spare.?);
    try std.testing.expectEqual(big_code_len, big.code_len);
    for ([_]*const anyopaque{ big.code.ptr, big.atom_operands.ptr, big.label_slots.ptr, big.relocs.ptr, big.source_slots.ptr }) |ptr| {
        try std.testing.expect(inBlock(big.block, ptr));
    }
    for (created, 0..) |label, index| {
        try std.testing.expectEqual(@as(u32, 1), big.label_slots[label.index()].ref_count);
        try std.testing.expectEqual(@as(i32, @intCast(index + 1)), big.source_slots[index].line);
        try std.testing.expectEqual(core.atom.ids.length, big.atom_operands[index]);
    }
}
