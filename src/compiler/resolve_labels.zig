//! QuickJS resolve_labels port (single forward pass + relocation chains +
//! comptime-selectable plain/short final layout).
//! Direct spec: quickjs.c resolve_labels (34796). Comment each arm qjs:<line>.

const std = @import("std");
const core = @import("../core/root.zig");
const bytecode = @import("../bytecode.zig");
const builder = @import("builder.zig");
const temp_stream = @import("temp_stream.zig");
const labels = @import("labels.zig");
const resolve_variables = @import("resolve_variables.zig");

const opcode = bytecode.opcode;
const op = opcode.op;
const SourceLocSlot = bytecode.pipeline.pc2line.SourceLocSlot;

pub const Error = error{ OutOfMemory, InvalidBytecode, BytecodeOverflow, Interrupted };

pub const LayoutMode = enum { plain, short };

/// The final-layout mode `compileFunction` actually resolves with; the one
/// value handed to `run` on the production path (root.zig). `-Dzjs_compiler_layout`
/// selects it; production ships `short`. `.plain` stays reachable as the A/B
/// diagnostic instrument (it is how C2-B artifact residency was localised),
/// which is why this is a real option rather than a deleted branch.
///
/// The config signature reads THIS declaration, not the `-D` string, so a
/// build that believes `short` while the compiler resolves with `plain`
/// fails the signature gate instead of reporting green.
pub const default_layout: LayoutMode = std.meta.stringToEnum(
    LayoutMode,
    @import("build_options").zjs_compiler_layout,
) orelse @compileError("invalid zjs_compiler_layout build option value");
pub const scalar_arguments_length = @import("build_options").zjs_scalar_arguments_length;

/// Stage 3/4 still own independent growable outputs. The geometric grow
/// walk is the already-linked `builder.reserve` / `reserveSlow` body.
const JumpSlot = struct {
    op: u8,
    size: u8,
    pos: u32,
    /// Target label once bound, next jump index while on a forward chain.
    label: u32,
    /// A wide `if_false` emitted right after a one-byte `lt`/`eq`
    /// instruction, so shortening it to `if_false8` may fuse that compare.
    /// Recorded at emission: after layout the byte before the jump may be
    /// an operand, never safe to read as an opcode.
    follows_fusable_compare: bool = false,
    /// Operand bytes discarded during branch relaxation.
    removed: u8 = 0,
};

fn fillLabelBind(slot: labels.LabelSlot, label_index: usize) temp_stream.BindEntry {
    return .{
        .input_offset = slot.bound_offset,
        .label_index = @intCast(label_index),
        .initially_referenced = slot.ref_count != 0,
        .match_barrier = slot.flags.match_barrier,
    };
}

const Form = opcode.logical.LogicalOpcode;
const Instruction = opcode.decode.Header;

/// F0b: the reader is the shared decode layer. The Header keeps the one-row
/// discipline the local reader had (qjs:34900 reads ONE `opcode_info[op]`
/// row) -- `headerAt` is a single `form_row` load -- and adds what the local
/// reader could not offer: identity as a form, so an id that is later
/// reclaimed or moved behind a carrier changes what this pass SEES instead
/// of silently changing what it matches.
fn decodeInstruction(code: []const u8, position: u32) Error!Instruction {
    // S3, not final: since C0 closed, the input stream may carry a
    // lowered-direct byte whose final slot is reclaimed. This walker is
    // the last one allowed to see it -- the writer below selects the
    // carrier encoding, and every S4 consumer decodes .final.
    return opcode.decode.headerAt(.s3, code, position) catch
        error.InvalidBytecode;
}

/// The writer seam. Emission helpers (`putShortCode`, `emitHasLabel`,
/// `appendByte`) still traffic in physical ids -- they are F0c's to migrate,
/// not F0b's -- and in the final domain a form's value IS its physical id.
/// Every reader->writer crossing goes through here so that F0c can find
/// them all with one grep.
inline fn opId(form: Form) u8 {
    return @intCast(@backingInt(form));
}

/// The seam's inverse: emission helpers still take physical ids (F0c
/// completes when they take forms), and in the final domain the id is the
/// form's value. Guarded because a reclaimed id has no tag (invariant 5).
inline fn formOf(op_id: u8) Form {
    std.debug.assert(opcode.physical.stateOf(op_id) == .claimed);
    return @fromBackingInt(@intCast(op_id));
}

/// Operand offsets derived from the declaration (contract 2). The values are
/// what the hand-written deltas were -- the point is that they can no longer
/// drift from the declaration without a compile error.
const operand_off = struct {
    /// Label operand of the five plain jumps. One constant because the five
    /// layouts agree, and the comptime checks below are what let one
    /// constant stand for all five.
    const jump_label: u32 = opcode.decode.operandOffsetOf(.goto, 0, u32);
    /// dyn_env_probe: atom, THEN the label, then the kind byte.
    const probe_label: u32 = opcode.decode.operandOffsetOf(.dyn_env_probe, 1, u32);
    /// Atom operands sit at payload offset 0 across every atom-carrying
    /// form; the decode layer asserts that when it builds `atom_bit`.
    const atom: u32 = 1;
    /// Leading index operand (slot/argc/const-pool). Backed by the decode
    /// layer's index-width assertion; `Header.indexWidth` says how wide.
    const index: u32 = 1;

    comptime {
        for ([_]Form{ .if_true, .if_false, .gosub, .@"catch" }) |f| {
            if (opcode.decode.operandOffsetOf(f, 0, u32) != jump_label)
                @compileError("jump label operand offsets diverged");
        }
    }
};

fn readU16(code: []const u8, position: u32) Error!u16 {
    const start = std.math.add(u32, position, 1) catch return error.InvalidBytecode;
    if (@as(usize, start) + 2 > code.len) return error.InvalidBytecode;
    return std.mem.readInt(u16, code[start..][0..2], .little);
}

fn readU32At(code: []const u8, position: u32, delta: u32) Error!u32 {
    const start = std.math.add(u32, position, delta) catch
        return error.InvalidBytecode;
    if (@as(usize, start) + 4 > code.len) return error.InvalidBytecode;
    return std.mem.readInt(u32, code[start..][0..4], .little);
}

fn readI32(code: []const u8, position: u32) Error!i32 {
    const start = std.math.add(u32, position, 1) catch return error.InvalidBytecode;
    if (@as(usize, start) + 4 > code.len) return error.InvalidBytecode;
    return std.mem.readInt(i32, code[start..][0..4], .little);
}

/// Cheap structural preflight needed before constructing slices and the
/// offset-primary bind/source cursors.  Keep this proof on every entry path:
/// the main walk relies on sorted sources and coherent bound-label metadata.
fn validateProductMetadata(product: *const resolve_variables.ResolvedProduct) Error!void {
    try temp_stream.validateStreams(resolve_variables.ResolvedProduct, product, struct {
        fn extra(s: *const resolve_variables.ResolvedProduct) temp_stream.Error!void {
            for (s.source_slots[0..s.source_len]) |source| {
                if (source.line <= 0 or source.col <= 0) return error.InvalidBytecode;
            }
            for (s.label_slots[0..s.label_len]) |slot| {
                if (slot.first_reloc != labels.no_reloc) return error.InvalidBytecode;
            }
        }
    }.extra);
}

const PatternToken = struct {
    options: []const Form,
    idx: ?u16 = null,
};

const DeferredRange = struct {
    start: u32,
    end: u32,
};

const SeqMatch = struct {
    end: u32,
    // Every consumer needs at most the first two operand positions. The
    // matched opcode is already present at code[position], so returning a
    // second eight-byte opcode ledger merely inflated every successful and
    // failed matcher result. QuickJS's code_match likewise publishes only
    // the few fields its caller asks for through CodeContext.
    positions: [2]u32,
};

/// One legal A+B opcode pair: seeing `b` right after the live A rewrites
/// the A byte to `fused`.
const Fusion = struct { b: u8, fused: u8 };
/// get_loc8 admits the most: push_2 / push_1, push_i8, and the leftover
/// push_0 re-fuse.
const max_fusions = 4;

/// An emitted A opcode: its size and the Bs that may fuse onto it.
const FusionRow = struct { sz: u32, fusions: []const Fusion };

/// The one fusion table. The emit sites filter with `fusion_a` / `fusion_b`,
/// which are derived from it, so a pair cannot be added to one and not the
/// other.
const fusion_rows: [256]?FusionRow = rows: {
    var rows: [256]?FusionRow = @splat(null);
    rows[op.get_loc0] = .{ .sz = 1, .fusions = &.{.{ .b = op.get_field, .fused = op.get_loc0_field }} };
    rows[op.lt] = .{ .sz = 1, .fusions = &.{.{ .b = op.if_false8, .fused = op.cmp_if_false8 }} };
    rows[op.put_loc8] = .{ .sz = 2, .fusions = &.{.{ .b = op.get_loc8, .fused = op.put_loc8_get_loc8 }} };
    rows[op.push_this] = .{ .sz = 1, .fusions = &.{.{ .b = op.put_loc0, .fused = op.push_this_put_loc0 }} };
    // W1: `atom_cache_u8` (atom u32 + cache_idx u8).
    rows[op.get_field2] = .{ .sz = 6, .fusions = &.{.{ .b = op.call_method, .fused = op.get_field2_call_method }} };
    rows[op.get_loc2] = .{ .sz = 1, .fusions = &.{ .{ .b = op.get_field, .fused = op.get_loc2_field }, .{ .b = op.get_field2, .fused = op.get_loc2_field2 } } };
    rows[op.eq] = .{ .sz = 1, .fusions = &.{.{ .b = op.if_false8, .fused = op.eq_if_false8 }} };
    rows[op.get_field] = .{ .sz = 6, .fusions = &.{.{ .b = op.get_field2, .fused = op.get_field_field2 }} };
    rows[op.get_var] = .{ .sz = 3, .fusions = &.{.{ .b = op.get_field, .fused = op.get_var_field }} };
    rows[op.push_0] = .{ .sz = 1, .fusions = &.{ .{ .b = op.@"or", .fused = op.push_0_or }, .{ .b = op.shr, .fused = op.push_0_shr } } };
    rows[op.sar] = .{ .sz = 1, .fusions = &.{.{ .b = op.get_array_el, .fused = op.sar_get_array_el }} };
    rows[op.push_2] = .{ .sz = 1, .fusions = &.{.{ .b = op.sar, .fused = op.push_2_sar }} };
    // Leftover re-fuse get_loc8 → push_0 (later push_0_shr / push_0_or) reuses
    // get_loc8_push_2: its handler tail-musts the leftover opcode.
    rows[op.get_loc8] = .{ .sz = 2, .fusions = &.{
        .{ .b = op.push_2, .fused = op.get_loc8_push_2 },
        .{ .b = op.push_1, .fused = op.get_loc8_push_1 },
        .{ .b = op.push_i8, .fused = op.get_loc8_push_i8 },
        .{ .b = op.push_0, .fused = op.get_loc8_push_2 },
    } };
    rows[op.push_i8] = .{ .sz = 2, .fusions = &.{.{ .b = op.add, .fused = op.push_i8_add }} };
    rows[op.get_var_ref0] = .{ .sz = 1, .fusions = &.{.{ .b = op.get_loc8, .fused = op.get_var_ref0_get_loc8 }} };
    for (rows) |row| std.debug.assert(row == null or row.?.fusions.len <= max_fusions);
    break :rows rows;
};

const OpSet = std.StaticBitSet(256);

/// Opcodes that start a fusion pair.
const fusion_a: OpSet = set: {
    var set = OpSet.empty;
    for (fusion_rows, 0..) |row, id| if (row != null) set.set(id);
    break :set set;
};

/// Opcodes that may complete one.
const fusion_b: OpSet = set: {
    var set = OpSet.empty;
    for (fusion_rows) |row| if (row) |r| for (r.fusions) |f| set.set(f.b);
    break :set set;
};

// Only the declared fusion starters need storage for pairs. Row zero
// represents an opcode with no fusions.
const FusionLookup = struct {
    const Row = struct {
        sz: u8 = 0,
        count: u8 = 0,
        pairs: [max_fusions]Fusion = @splat(.{ .b = 0, .fused = 0 }),
    };
    index: [256]u8 = @splat(0),
    rows: [1 + fusion_a.count()]Row = @splat(.{}),
};

const fusion_lookup: FusionLookup = table: {
    var table: FusionLookup = .{};
    var next: usize = 1;
    for (fusion_rows, 0..) |rule, opcode_id| {
        const rule_row = rule orelse continue;
        table.index[opcode_id] = @intCast(next);
        const row = &table.rows[next];
        row.sz = @intCast(rule_row.sz);
        row.count = @intCast(rule_row.fusions.len);
        @memcpy(row.pairs[0..rule_row.fusions.len], rule_row.fusions);
        next += 1;
    }
    break :table table;
};

const Resolver = struct {
    function: *bytecode.Bytecode,
    fd: ?*const bytecode.function_def.FunctionDef,
    product: *resolve_variables.ResolvedProduct,
    memory: std.mem.Allocator,
    code: []const u8,
    input_atoms: []const core.atom.Atom,
    input_sources: []const builder.SourceSlot,

    addr: []u32 = &.{},
    binds: []temp_stream.BindEntry = &.{},
    jump_slots: []JumpSlot = &.{},

    output: []u8 = &.{},
    output_capacity: usize = 0,
    output_len: u32 = 0,

    output_atoms: []core.atom.Atom = &.{},
    output_atom_capacity: usize = 0,
    output_atom_len: u32 = 0,

    output_sources: []SourceLocSlot = &.{},
    output_source_capacity: usize = 0,
    output_source_len: u32 = 0,

    bind_cursor: usize = 0,
    /// Product offset of `binds[bind_cursor]`, or `maxInt` once the sorted
    /// bind side table is exhausted. QuickJS reaches OP_label as an ordinary
    /// switch arm of the same walk (qjs:34911), so an instruction that carries
    /// no identity pays nothing at all for the label machinery. V2 keeps
    /// identities out of band; this frontier gives them the same zero cost,
    /// and is the idiom `resolve_variables` already uses for both of its side
    /// tables (`refreshBindFrontier` / `refreshSourceFrontier` there).
    next_bind_offset: u64 = std.math.maxInt(u64),
    jump_count: u32 = 0,
    needs_catch_positions: bool = false,
    atom_cursor: u32 = 0,
    source_cursor: u32 = 0,
    source_attach_cursor: u32 = 0,
    last_attached_source: ?temp_stream.SourcePoint = null,
    last_pc: u32 = 0,
    last_sz: u32 = 0,
    /// The B opcodes that may fuse with the last emitted A, in match order,
    /// each with the fused opcode that replaces A. Empty when the last emit
    /// is not a fusion A.
    fusions: [max_fusions]Fusion = @splat(.{ .b = 0, .fused = 0 }),
    fusion_count: u8 = 0,
    last_bound_output: u32 = std.math.maxInt(u32),
    /// W1 property sites written so far: each final `get_field` /
    /// `get_field2` / `put_field` (and the fused forms that own the atom)
    /// takes the next `cache_idx` in emission order; sites past 255 get the
    /// no-cache index.
    prop_sites_emitted: u32 = 0,
    arguments_length_reads: std.ArrayList(u32) = .empty,
    arguments_length_cursor: usize = 0,

    fn deinit(self: *Resolver) void {
        if (scalar_arguments_length) self.arguments_length_reads.deinit(self.memory);
        if (self.output_atom_capacity != 0)
            self.memory.free(self.output_atoms);
        if (self.output_capacity != 0) self.memory.free(self.output);
        if (self.output_source_capacity != 0)
            self.memory.free(self.output_sources);
        if (self.addr.len != 0) self.memory.free(self.addr);
        if (self.binds.len != 0) self.memory.free(self.binds);
        if (self.jump_slots.len != 0) self.memory.free(self.jump_slots);

        self.output_atoms = &.{};
        self.output_atom_capacity = 0;
        self.output_atom_len = 0;
        self.output = &.{};
        self.output_capacity = 0;
        self.output_len = 0;
        self.output_sources = &.{};
        self.output_source_capacity = 0;
        self.output_source_len = 0;
        self.addr = &.{};
        self.binds = &.{};
        self.jump_slots = &.{};
    }

    fn releaseConsumedProduct(self: *Resolver) Error!void {
        // S4 never invents or reorders atom-bearing values: its output atom
        // ledger is a retained subsequence of S3. Prove that before dropping
        // the input streams. The ids are borrowed (rooted by the compile's
        // CompileAtomScope), so nothing moves or is released per atom.
        if (self.output_atom_capacity != 0) {
            var input_index: usize = 0;
            for (self.output_atoms[0..self.output_atom_len]) |output_atom| {
                while (input_index < self.input_atoms.len and
                    self.input_atoms[input_index] != output_atom) : (input_index += 1)
                {}
                if (input_index == self.input_atoms.len)
                    return error.InvalidBytecode;
                input_index += 1;
            }
        } else if (self.output_atom_len != 0) {
            // Each retained id already matched the corresponding input prefix.
            // Transfer the owned backing now that the walk can no longer read it.
            self.output_atoms = self.product.atom_operands;
            self.output_atom_capacity = self.product.atom_capacity;
            self.product.atom_capacity = 0;
        }
        self.code = &.{};
        self.input_atoms = &.{};
        self.input_sources = &.{};
        self.product.releaseConsumedStreams();
    }

    fn initScratch(self: *Resolver, comptime layout: LayoutMode) Error!void {
        if (self.product.label_len != 0) {
            self.addr = self.memory.alloc(u32, self.product.label_len) catch
                return error.OutOfMemory;
            @memset(self.addr, labels.unbound);
        }

        // Stage 4's match barriers are defined by the immutable input
        // target topology, not by refcounts later consumed while branches
        // are threaded or folded.
        self.binds = try temp_stream.buildBindIndex(
            self.memory,
            self.product.label_slots[0..self.product.label_len],
            fillLabelBind,
        );
        self.refreshBindFrontier();

        if (layout == .short and scalar_arguments_length)
            try self.findArgumentsLengthReads();

        if (self.product.jump_size != 0) {
            self.jump_slots = self.memory.alloc(JumpSlot, self.product.jump_size) catch
                return error.OutOfMemory;
        }

        // Stage 4's rewrites mostly copy or shrink the S3 stream; the function
        // prologue and lowered-direct carriers (one byte more each) grow it.
        // Reserve input plus prologue once; appends still grow on demand.
        const initial_output_capacity = std.math.add(
            u32,
            self.product.code_len,
            self.functionPrologueSize(layout),
        ) catch return error.BytecodeOverflow;
        if (initial_output_capacity != 0) {
            try builder.reserve(
                u8,
                self.memory,
                &self.output,
                &self.output_capacity,
                0,
                initial_output_capacity,
                32,
            );
        }

        // Every final source slot comes from exactly one entry in the S3
        // source ledger.  Peepholes may discard entries, coalesce equal
        // coordinates, or defer a consumed subrange, but they never invent
        // another source event.  Reserve that hard upper bound once so the
        // per-instruction source path only publishes into contiguous storage.
        // Keep ensureOutputSources' cold growth path as a defensive contract
        // for future rewrites that may legitimately synthesize an event.
        if (self.input_sources.len != 0) {
            try builder.reserve(
                SourceLocSlot,
                self.memory,
                &self.output_sources,
                &self.output_source_capacity,
                0,
                self.input_sources.len,
                8,
            );
        }
    }

    noinline fn growOutput(self: *Resolver, need: usize) Error!void {
        if (need > std.math.maxInt(u32)) return error.BytecodeOverflow;
        _ = std.math.add(u32, self.output_len, @as(u32, @intCast(need))) catch
            return error.BytecodeOverflow;
        try builder.reserve(
            u8,
            self.memory,
            &self.output,
            &self.output_capacity,
            self.output_len,
            need,
            32,
        );
    }

    inline fn ensureOutput(self: *Resolver, need: usize) Error!void {
        const used: usize = @intCast(self.output_len);
        std.debug.assert(used <= self.output_capacity);
        if (need <= self.output_capacity - used) return;
        return self.growOutput(need);
    }

    noinline fn growOutputSources(self: *Resolver, need: usize) Error!void {
        if (need > std.math.maxInt(u32)) return error.BytecodeOverflow;
        _ = std.math.add(u32, self.output_source_len, @as(u32, @intCast(need))) catch
            return error.BytecodeOverflow;
        try builder.reserve(
            SourceLocSlot,
            self.memory,
            &self.output_sources,
            &self.output_source_capacity,
            self.output_source_len,
            need,
            8,
        );
    }

    inline fn ensureOutputSources(self: *Resolver, need: usize) Error!void {
        const used: usize = @intCast(self.output_source_len);
        std.debug.assert(used <= self.output_source_capacity);
        if (need <= self.output_source_capacity - used) return;
        return self.growOutputSources(need);
    }

    // The walk has many single-byte emission sites. Share their capacity
    // check and store so a short script touches fewer compiler code pages.
    noinline fn appendByte(self: *Resolver, value: u8) Error!void {
        try self.ensureOutput(1);
        self.output[self.output_len] = value;
        self.output_len += 1;
    }

    /// Record the A just emitted at `pc` and its legal Bs. Callers stay a
    /// single forward walk — maybeFusePrev is O(1) and does not rescan pairs.
    inline fn noteFusionA(self: *Resolver, opc: u8, pc: u32) void {
        self.last_pc = pc;
        const row = &fusion_lookup.rows[fusion_lookup.index[opc]];
        self.last_sz = row.sz;
        self.fusions = row.pairs;
        self.fusion_count = row.count;
    }

    /// Whether the last emitted instruction is an unbound one-byte `lt`/`eq`
    /// directly before `output_len` (the A of a later compare+branch fold).
    fn lastIsFusableCompare(self: *const Resolver) bool {
        if (self.fusion_count == 0 or self.last_sz != 1) return false;
        if (self.output_len != self.last_pc + self.last_sz) return false;
        if (self.output_len == self.last_bound_output) return false;
        const last = self.output[self.last_pc];
        return last == op.lt or last == op.eq;
    }

    inline fn maybeFusePrev(self: *Resolver, b: u8) void {
        if (self.fusion_count == 0) return;
        if (self.output_len != self.last_pc + self.last_sz) return;
        if (self.output_len == self.last_bound_output) return;
        // Unrolled: the walk calls this once per emitted opcode.
        inline for (self.fusions, 0..) |fusion, i| {
            if (i >= self.fusion_count) return;
            if (b == fusion.b) {
                self.output[self.last_pc] = fusion.fused;
                return;
            }
        }
    }

    inline fn appendRaw(self: *Resolver, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        try self.ensureOutput(bytes.len);
        const start: usize = @intCast(self.output_len);
        @memcpy(self.output[start..][0..bytes.len], bytes);
        self.output_len += @intCast(bytes.len);
    }

    inline fn appendU16(self: *Resolver, value: u16) Error!void {
        try self.ensureOutput(2);
        const start: usize = @intCast(self.output_len);
        std.mem.writeInt(u16, self.output[start..][0..2], value, .little);
        self.output_len += 2;
    }

    inline fn appendI16(self: *Resolver, value: i16) Error!void {
        try self.ensureOutput(2);
        const start: usize = @intCast(self.output_len);
        std.mem.writeInt(i16, self.output[start..][0..2], value, .little);
        self.output_len += 2;
    }

    inline fn appendU32(self: *Resolver, value: u32) Error!void {
        try self.ensureOutput(4);
        const start: usize = @intCast(self.output_len);
        std.mem.writeInt(u32, self.output[start..][0..4], value, .little);
        self.output_len += 4;
    }

    inline fn appendI32(self: *Resolver, value: i32) Error!void {
        try self.ensureOutput(4);
        const start: usize = @intCast(self.output_len);
        std.mem.writeInt(i32, self.output[start..][0..4], value, .little);
        self.output_len += 4;
    }

    fn appendOutputAtom(self: *Resolver, atom_id: core.atom.Atom) Error!void {
        if (self.output_atom_len == std.math.maxInt(u32))
            return error.BytecodeOverflow;
        if (self.output_atom_len >= self.input_atoms.len)
            return error.InvalidBytecode;
        if (self.output_atom_capacity == 0) {
            if (self.product.atom_capacity == self.product.atom_operands.len and
                self.input_atoms[self.output_atom_len] == atom_id)
            {
                self.output_atom_len += 1;
                return;
            }
            try self.copyAtomPrefix();
        }
        self.output_atoms[self.output_atom_len] = atom_id;
        self.output_atom_len += 1;
    }

    // A rewrite omitted an interior id, or the product has a borrowed ledger.
    // Keep the product readable until every encoded atom has been checked.
    noinline fn copyAtomPrefix(self: *Resolver) Error!void {
        try builder.reserve(core.atom.Atom, self.memory, &self.output_atoms, &self.output_atom_capacity, 0, self.input_atoms.len, 8);
        @memcpy(self.output_atoms[0..self.output_atom_len], self.input_atoms[0..self.output_atom_len]);
    }

    fn consumeAtomsRange(
        self: *Resolver,
        start: u32,
        end: u32,
        keep_atom_position: ?u32,
    ) Error!void {
        if (start > end or end > self.product.code_len)
            return error.InvalidBytecode;
        var position = start;
        var kept = false;
        while (position < end) {
            const instruction = try decodeInstruction(self.code, position);
            const position_next = position + instruction.size;
            if (position_next > end) return error.InvalidBytecode;
            const disposition: AtomDisposition = if (keep_atom_position != null and keep_atom_position.? == position)
                .keep
            else
                .discard;
            try self.consumeInstructionAtom(position, instruction, disposition);
            if (disposition == .keep and instruction.hasAtom()) kept = true;
            position = position_next;
        }
        if (position != end or (keep_atom_position != null and !kept))
            return error.InvalidBytecode;
    }

    /// Consume the atom ledger entry for an instruction the main S4 walk has
    /// already decoded.  The range form above is still required for skipped
    /// peephole tails, but using it for the ordinary one-instruction case
    /// decoded every non-atom opcode a second time merely to discover that it
    /// had no atom.  QuickJS's atom operand is carried by that same bytecode
    /// instruction, so its resolve_labels walk pays no corresponding rescan.
    const AtomDisposition = enum { discard, keep };

    fn consumeInstructionAtom(
        self: *Resolver,
        position: u32,
        instruction: Instruction,
        disposition: AtomDisposition,
    ) Error!void {
        if (!instruction.hasAtom()) return;
        if (self.atom_cursor >= self.input_atoms.len)
            return error.InvalidBytecode;
        const encoded = try readU32At(self.code, position, operand_off.atom);
        const ledger_atom = self.input_atoms[self.atom_cursor];
        if (encoded != ledger_atom.raw()) return error.InvalidBytecode;
        if (disposition == .keep) try self.appendOutputAtom(ledger_atom);
        self.atom_cursor += 1;
    }

    noinline fn absorbSources(self: *Resolver, limit: u32) void {
        while (self.source_cursor < self.input_sources.len and
            self.input_sources[self.source_cursor].temp_offset < limit)
        {
            self.source_cursor += 1;
        }
    }

    fn absorbSourcesAtEnd(self: *Resolver) void {
        while (self.source_cursor < self.input_sources.len and
            self.input_sources[self.source_cursor].temp_offset <= self.product.code_len)
        {
            self.source_cursor += 1;
        }
    }

    fn hasInputSourceAt(self: *const Resolver, input_pos: u32) bool {
        var low: usize = 0;
        var high: usize = self.input_sources.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.input_sources[middle].temp_offset < input_pos) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low < self.input_sources.len and
            self.input_sources[low].temp_offset == input_pos;
    }

    /// qjs:34547 add_pc2line_info. Preserve every source transition absorbed
    /// across a peephole match at the replacement instruction's PC, exactly
    /// like the legacy old-PC relocation table. Consecutive equal coordinates
    /// still dedupe before pc2line encoding.
    /// Publish input source `index` at output `pc` unless it repeats the last
    /// published point. The caller reserves the output-source capacity.
    noinline fn publishSource(self: *Resolver, index: u32, pc: u32) void {
        const source = self.input_sources[index];
        const point = temp_stream.SourcePoint{ .line = source.line, .col = source.col };
        if (self.last_attached_source) |last| {
            if (last.eql(point)) return;
        }
        self.output_sources[self.output_source_len] = .{
            .pc = pc,
            .line_num = point.line,
            .col_num = point.col,
        };
        self.output_source_len += 1;
        self.last_attached_source = point;
    }

    inline fn attachSource(self: *Resolver) Error!void {
        if (self.source_attach_cursor == self.source_cursor) return;
        return self.attachSourceSlow();
    }

    noinline fn attachSourceSlow(self: *Resolver) Error!void {
        if (self.source_attach_cursor > self.source_cursor)
            return error.InvalidBytecode;

        const start = self.source_attach_cursor;
        const end = self.source_cursor;
        try self.ensureOutputSources(end - start);
        var index = start;
        while (index < end) : (index += 1) self.publishSource(index, self.output_len);
        self.source_attach_cursor = end;
    }

    /// Publish an already-consumed input-source subrange at a later output
    /// boundary: the typeof-string fold maps the source of the consumed
    /// `push_atom_value` to the instruction after its replacement test.
    fn attachInputSourceRangeAt(
        self: *Resolver,
        start: u32,
        end: u32,
        output_pc: u32,
    ) Error!void {
        if (start > end or end > self.input_sources.len) return error.InvalidBytecode;
        if (self.output_source_len != 0 and
            self.output_sources[self.output_source_len - 1].pc > output_pc)
        {
            return error.InvalidBytecode;
        }
        try self.ensureOutputSources(end - start);
        var index = start;
        while (index < end) : (index += 1) self.publishSource(index, output_pc);
    }

    fn publishDeferred(self: *Resolver, range: DeferredRange) Error!void {
        try self.attachInputSourceRangeAt(range.start, range.end, self.output_len);
    }

    fn emitTypeofTest(
        self: *Resolver,
        position: u32,
        defer_until: u32,
        absorb_end: u32,
        selected_test: u8,
    ) Error!DeferredRange {
        try self.attachSource();
        const start = self.source_attach_cursor;
        self.absorbSources(defer_until);
        const end = self.source_cursor;
        self.absorbSources(absorb_end);
        self.source_attach_cursor = self.source_cursor;
        try self.appendByte(op.ext0);
        try self.appendByte(selected_test);
        try self.consumeAtomsRange(position, absorb_end, null);
        return .{ .start = start, .end = end };
    }

    fn lowerBoundBind(self: *const Resolver, position: u32) usize {
        var low: usize = 0;
        var high = self.binds.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.binds[middle].input_offset < position)
                low = middle + 1
            else
                high = middle;
        }
        return low;
    }

    fn hasBindInRange(self: *const Resolver, start: u32, end: u32) bool {
        if (start >= end) return false;
        var index = self.lowerBoundBind(start);
        while (index < self.binds.len and self.binds[index].input_offset < end) : (index += 1) {
            std.debug.assert(self.binds[index].label_index < self.product.label_len);
            // Absolute-PC patch targets become transparent after losing every
            // input reference. Explicit parser-label binds retain the physical
            // OP_label sequential-match barrier even at ref_count zero. An
            // original phase-2 target also remains a barrier after an earlier
            // fold consumes its live refcount.
            if (self.binds[index].initially_referenced or self.binds[index].match_barrier) return true;
        }
        return false;
    }

    fn readIndex(self: *const Resolver, position: u32) Error!u16 {
        return indexOperand(self.code, position, try decodeInstruction(self.code, position));
    }

    /// The u8/u16 index operand of an already decoded indexed instruction.
    fn indexOperand(code: []const u8, position: u32, instruction: Instruction) Error!u16 {
        return switch (instruction.indexWidth()) {
            1 => code[position + operand_off.index],
            2 => try readU16(code, position),
            else => error.InvalidBytecode,
        };
    }

    /// A `return` at `start`: its end, or null. A live label on it blocks the
    /// fold (same as `hasBindInRange` on other S4 peeks).
    fn matchReturnAfter(self: *const Resolver, start: u32) Error!?u32 {
        if (start >= self.product.code_len) return null;
        const instruction = try decodeInstruction(self.code, start);
        if (instruction.form != .@"return") return null;
        const end = start + instruction.size;
        if (self.hasBindInRange(start, end)) return null;
        return end;
    }

    /// Strict-function PTC variant of `matchReturnAfter`: a plain `call`
    /// completes a proper tail call when control provably reaches `return`
    /// next — by falling through (conditional-expression arms converge on a
    /// shared, bound `return`, so binds do not reject this match) or through
    /// a short chain of unconditional `goto`s. The rewrite keeps every
    /// matched instruction in place (`tail_call` plus the surviving `return`
    /// stub), so jump targets inside the scanned range stay valid. Sloppy
    /// functions never take this matcher: their observable stack semantics
    /// must keep matching QuickJS, which grows a frame for every call (see
    /// LIMITATIONS.md "Proper Tail Calls").
    fn matchTailReturnAfterStrict(self: *const Resolver, start: u32) Error!?u32 {
        var position = start;
        var hops: u8 = 0;
        while (position < self.product.code_len) {
            const instruction = try decodeInstruction(self.code, position);
            if (instruction.form == .goto) {
                if (hops >= 8) return null;
                hops += 1;
                const label_index = try readU32At(self.code, position, operand_off.jump_label);
                if (label_index >= self.product.label_len) return error.InvalidBytecode;
                const slot = self.product.label_slots[label_index];
                if (!slot.flags.bound or slot.bound_offset == labels.unbound or
                    slot.bound_offset > self.product.code_len)
                {
                    return error.InvalidBytecode;
                }
                position = slot.bound_offset;
                continue;
            }
            if (instruction.form != .@"return") return null;
            return position + instruction.size;
        }
        return null;
    }

    /// qjs:33881 code_match, with source markers already out of band. A bind
    /// at any byte boundary in the candidate range rejects the match exactly
    /// as an OP_label byte would have rejected QuickJS's sequential matcher.
    /// Re-emit the `put_field` at `put_position` that ends a folded sequence
    /// [`position`, `end`), keeping only its atom and the sources up to `end`.
    fn emitPutFieldTail(self: *Resolver, position: u32, put_position: u32, end: u32) Error!void {
        try self.appendByte(op.put_field);
        try self.appendU32(try readU32At(self.code, put_position, operand_off.atom));
        try self.appendByte(self.nextPropSiteIndex());
        try self.consumeAtomsRange(position, end, put_position);
        self.absorbSources(end);
        try self.attachSource();
    }

    /// Consume a negation by branching on the opposite truth value.
    fn emitInvertedFoldedBranch(self: *Resolver, comptime layout: LayoutMode, position: u32, branch_position: u32, end: u32) Error!u32 {
        const inverted = if (opcode.decode.matchesFormAt(self.code, branch_position, .if_false))
            op.if_true
        else
            op.if_false;
        const label_index = try self.findFoldedBranchTarget(
            try readU32At(self.code, branch_position, operand_off.jump_label),
        );
        return self.emitHasLabel(layout, position, end, inverted, label_index);
    }

    fn matchSeq(
        self: *const Resolver,
        start: u32,
        tokens: []const PatternToken,
    ) Error!?SeqMatch {
        if (tokens.len > 8) return error.InvalidBytecode;
        var result: SeqMatch = undefined;
        var position = start;
        for (tokens, 0..) |token, token_index| {
            if (token.options.len == 0 or position >= self.product.code_len)
                return null;
            const instruction = try decodeInstruction(self.code, position);
            if (token.options.len == 1) {
                if (instruction.form != token.options[0]) return null;
            } else {
                var selected = false;
                for (token.options) |candidate| {
                    if (instruction.form == candidate) {
                        selected = true;
                        break;
                    }
                }
                if (!selected) return null;
            }
            if (token.idx) |expected| {
                // The instruction was decoded immediately above. Reuse its
                // header instead of paying a second metadata lookup and a
                // second bounds proof for every indexed pattern.
                const actual = try indexOperand(self.code, position, instruction);
                if (actual != expected) return null;
            }
            if (token_index < result.positions.len) {
                result.positions[token_index] = position;
            }
            position += instruction.size;
        }
        if (self.hasBindInRange(start, position)) return null;
        result.end = position;
        return result;
    }

    inline fn matchOne(self: *const Resolver, start: u32, comptime form: Form) Error!?SeqMatch {
        const pattern = [1]PatternToken{
            .{ .options = &.{form} },
        };
        return self.matchSeq(start, &pattern);
    }

    /// The target label owns its pending list. Until it binds, use the jump's
    /// label field for the next link. Binding restores every target before
    /// branch relaxation reads the jump table.
    fn linkForwardJump(self: *Resolver, label_index: u32, jump_index: u32) void {
        const slot = &self.product.label_slots[label_index];
        self.jump_slots[jump_index].label = slot.first_reloc;
        slot.first_reloc = jump_index;
    }

    fn writeRelative(self: *Resolver, operand_pos: u32, size: u8, diff: i64) Error!void {
        if (@as(usize, operand_pos) + size > self.output_len)
            return error.InvalidBytecode;
        const start: usize = @intCast(operand_pos);
        switch (size) {
            1 => {
                if (diff < std.math.minInt(i8) or diff > std.math.maxInt(i8))
                    return error.InvalidBytecode;
                self.output[start] = @bitCast(@as(i8, @intCast(diff)));
            },
            2 => {
                if (diff < std.math.minInt(i16) or diff > std.math.maxInt(i16))
                    return error.InvalidBytecode;
                std.mem.writeInt(
                    i16,
                    self.output[start..][0..2],
                    @intCast(diff),
                    .little,
                );
            },
            4 => {
                if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32))
                    return error.BytecodeOverflow;
                std.mem.writeInt(
                    i32,
                    self.output[start..][0..4],
                    @intCast(diff),
                    .little,
                );
            },
            else => return error.InvalidBytecode,
        }
    }

    /// A peephole may span compact side-table binds that became unreferenced
    /// after its edge was threaded. Legacy absolute-PC joins have no
    /// materialized OP_label byte in that case, so consume those dead binds
    /// just as skipDeadCode does. A live or already-relocated bind remains a
    /// fail-closed interior target. Every consumer of a spanned range must
    /// retire them before handing the range on: `skipDeadCode` fails closed on
    /// a bind cursor left behind its start.
    fn retireSpannedDeadBinds(self: *Resolver, position: u32) Error!void {
        while (self.bind_cursor < self.binds.len and
            self.binds[self.bind_cursor].input_offset < position)
        {
            const entry = self.binds[self.bind_cursor];
            if (entry.label_index >= self.product.label_len)
                return error.InvalidBytecode;
            const slot = &self.product.label_slots[entry.label_index];
            if (entry.match_barrier or slot.ref_count != 0 or
                slot.first_reloc != labels.no_reloc or
                self.addr[entry.label_index] != labels.unbound)
            {
                return error.InvalidBytecode;
            }
            self.binds[self.bind_cursor].dead_skipped = true;
            self.bind_cursor += 1;
        }
        self.refreshBindFrontier();
    }

    inline fn refreshBindFrontier(self: *Resolver) void {
        self.next_bind_offset = if (self.bind_cursor < self.binds.len)
            self.binds[self.bind_cursor].input_offset
        else
            std.math.maxInt(u64);
    }

    /// qjs:34911-34939 OP_label, represented by the sorted bind side table.
    /// `binds` is sorted by product offset and `bind_cursor` only moves
    /// forward, so a frontier strictly past `position` proves BOTH loops below
    /// would find nothing: every unconsumed bind is at or past the frontier,
    /// hence none is `< position` for `retireSpannedDeadBinds` and none is
    /// `== position` for the pass-over loop. That compare is then the whole
    /// per-instruction cost of the out-of-band identity table.
    inline fn processBindsAt(self: *Resolver, position: u32) Error!void {
        if (position < self.next_bind_offset) return;
        return self.processBindsAtCold(position);
    }

    noinline fn processBindsAtCold(self: *Resolver, position: u32) Error!void {
        try self.retireSpannedDeadBinds(position);
        while (self.bind_cursor < self.binds.len and
            self.binds[self.bind_cursor].input_offset == position)
        {
            const entry = self.binds[self.bind_cursor];
            self.bind_cursor += 1;
            if (entry.dead_skipped) continue;
            if (entry.label_index >= self.product.label_len or
                self.addr[entry.label_index] != labels.unbound)
            {
                return error.InvalidBytecode;
            }
            self.addr[entry.label_index] = self.output_len;
            self.last_bound_output = self.output_len;
            const slot = &self.product.label_slots[entry.label_index];
            var reloc_index = slot.first_reloc;
            var walked: u32 = 0;
            while (reloc_index != labels.no_reloc) {
                if (reloc_index >= self.jump_count or walked >= self.jump_count)
                    return error.InvalidBytecode;
                const jump = &self.jump_slots[reloc_index];
                const diff = @as(i64, self.output_len) - @as(i64, jump.pos);
                try self.writeRelative(jump.pos, jump.size, diff);
                reloc_index = jump.label;
                jump.label = entry.label_index;
                walked += 1;
            }
            slot.first_reloc = labels.no_reloc;
        }
        self.refreshBindFrontier();
    }

    fn appendJumpSlot(
        self: *Resolver,
        op_id: u8,
        size: u8,
        operand_pos: u32,
        label_index: u32,
    ) Error!u32 {
        if (self.jump_count >= self.jump_slots.len)
            return error.InvalidBytecode;
        const index = self.jump_count;
        self.jump_slots[index] = .{
            .op = op_id,
            .size = size,
            .pos = operand_pos,
            .label = label_index,
        };
        self.jump_count += 1;
        return index;
    }

    /// Two `LabelId`s bound at the same temporary-stream offset denote one
    /// program point. QuickJS never has to say so: its `code_has_label`
    /// (qjs:34633) compares label numbers because its switch parser patches
    /// the dispatch operand backwards onto the single default label. v2's
    /// label discipline forbids that patch, so the identity-native dispatch
    /// bridge routes the clause fallthrough and the default body through two
    /// distinct ids that always bind together.
    fn labelsShareBindOffset(self: *const Resolver, left: u32, right: u32) Error!bool {
        if (left >= self.product.label_len or right >= self.product.label_len)
            return error.InvalidBytecode;
        if (left == right) return true;
        const left_slot = self.product.label_slots[left];
        const right_slot = self.product.label_slots[right];
        if (!left_slot.flags.bound or !right_slot.flags.bound) return false;
        if (left_slot.bound_offset == labels.unbound or
            right_slot.bound_offset == labels.unbound) return false;
        return left_slot.bound_offset == right_slot.bound_offset;
    }

    /// The identity-native switch default bridge, seen from the front: a
    /// source-less backward `goto DEFAULT_BODY` entered only through no-match
    /// dispatch binds that this walk has already consumed. It is the exact
    /// instruction legacy never materializes — legacy patches the dispatch
    /// operand straight onto the default body — so it must stay invisible to
    /// the qjs:34968-34982 next-label check. Otherwise
    /// `if_false NO_MATCH ; goto BREAK ; NO_MATCH: goto DEFAULT` reads as
    /// qjs's `if_X L1 ; goto L2 ; L1:` inversion and v2 emits
    /// `if_true BREAK ; goto DEFAULT` where legacy emits a plain
    /// `if_false DEFAULT` whose fallthrough goto folds away. Reached by a
    /// leading `default` whose switch ends in a `break`-only or empty clause,
    /// e.g. `switch (m) { default: a(); break; case 3: break; }`.
    ///
    /// The three traits are all load-bearing and deliberately narrow. Dropping
    /// any of them and asking only "is this boundary unreachable" regresses
    /// box2d/code-load/crypto/earley-boyer/mandreel/typescript/v8-v7/zlib:
    /// legacy keeps plenty of other unreachable goto aliases and inverts
    /// against them. `deadSwitchTrampolineCanReachLabel` reads the same shape
    /// from behind, for the goto arm.
    ///
    /// The switch epilogue no longer emits the bridge — it moves the
    /// unmatched-dispatch references onto the default identity
    /// (`Builder.retargetLabelRefs`) — so this predicate is retained as the narrow fold suppressor it
    /// always was, not as a description of code the parser still produces.
    /// Removing a fold suppressor can only widen folding, which is the exact
    /// direction that regressed eight benchmarks above.
    fn isSwitchDispatchBridgeAt(self: *const Resolver, position: u32) Error!bool {
        if (position >= self.product.code_len) return false;
        if (self.hasInputSourceAt(position)) return false;
        const instruction = try decodeInstruction(self.code, position);
        if (instruction.form != .goto) return false;
        const target = try readU32At(self.code, position, operand_off.jump_label);
        if (target >= self.product.label_len) return error.InvalidBytecode;
        const target_slot = self.product.label_slots[target];
        if (!target_slot.flags.bound or target_slot.bound_offset == labels.unbound or
            target_slot.bound_offset >= position) return false;
        var index = self.lowerBoundBind(position);
        var saw_bind = false;
        while (index < self.binds.len and self.binds[index].input_offset == position) : (index += 1) {
            const label_index = self.binds[index].label_index;
            if (label_index >= self.product.label_len) return error.InvalidBytecode;
            if (self.product.label_slots[label_index].ref_count > 0) return false;
            saw_bind = true;
        }
        return saw_bind;
    }

    /// qjs:34633 code_has_label. Side-table binds replace adjacent OP_label
    /// bytes; the immediately following goto case remains bytecode-native.
    noinline fn codeHasLabel(self: *const Resolver, position: u32, label_index: u32) Error!bool {
        if (label_index >= self.product.label_len) return error.InvalidBytecode;
        const slot = self.product.label_slots[label_index];
        if (slot.flags.bound and slot.bound_offset == position) return true;
        if (position < self.product.code_len) {
            const instruction = try decodeInstruction(self.code, position);
            if (instruction.form == .goto)
                return try self.labelsShareBindOffset(
                    try readU32At(self.code, position, operand_off.jump_label),
                    label_index,
                );
        }
        return false;
    }

    /// The identity-native switch default bridge can leave `goto TARGET`
    /// followed only by a now-unreferenced dispatch trampoline before TARGET.
    /// QuickJS's parser patches that dispatch directly to the earlier default
    /// body, so this shape does not exist in its qjs:34968-34982 next-label
    /// check. Prove the intervening bind set is dead before asking the normal
    /// dead-code consumer to expose the same logical fallthrough.
    ///
    /// The switch epilogue no longer emits that trampoline (see
    /// `isSwitchDispatchBridgeAt`); this stays as the narrowly-shaped consumer
    /// of any source-less `goto`/dead-bind pair, and its unit test builds the
    /// shape directly.
    fn deadSwitchTrampolineCanReachLabel(
        self: *const Resolver,
        start: u32,
        label_index: u32,
    ) Error!bool {
        if (label_index >= self.product.label_len) return error.InvalidBytecode;
        const slot = self.product.label_slots[label_index];
        if (!slot.flags.bound or slot.bound_offset == labels.unbound or
            slot.bound_offset <= start or slot.bound_offset > self.product.code_len)
        {
            return false;
        }

        var index = self.bind_cursor;
        if (index < self.binds.len and self.binds[index].input_offset < start)
            return error.InvalidBytecode;
        while (index < self.binds.len and
            self.binds[index].input_offset < slot.bound_offset) : (index += 1)
        {
            const entry = self.binds[index];
            if (entry.dead_skipped) continue;
            if (entry.match_barrier) return false;
            if (entry.label_index >= self.product.label_len)
                return error.InvalidBytecode;
            if (self.product.label_slots[entry.label_index].ref_count != 0)
                return false;
        }

        // The switch-only bridge is exactly one backward goto between the
        // dead no-match bind and the live skip bind. Do not generalize this to
        // an arbitrary dead range: legacy deliberately retains some of those
        // goto edges (notably constant-false eval completion joins).
        // The synthetic switch dispatch is source-less; loop backedges carry
        // their parser source and must retain the legacy CFG edge.
        if (self.hasInputSourceAt(start)) return false;
        const dispatch = try decodeInstruction(self.code, start);
        if (dispatch.form != .goto or start + dispatch.size != slot.bound_offset)
            return false;
        const dispatch_label = try readU32At(self.code, start, operand_off.jump_label);
        if (dispatch_label >= self.product.label_len)
            return error.InvalidBytecode;
        const dispatch_slot = self.product.label_slots[dispatch_label];
        return dispatch_slot.flags.bound and
            dispatch_slot.bound_offset != labels.unbound and
            dispatch_slot.bound_offset < start and
            try self.codeHasLabel(slot.bound_offset, label_index);
    }

    /// qjs:34661 find_jump_target. The line-output parameter is intentionally
    /// absent: qjs's sole goto caller leaves its captured line unapplied.
    fn findJumpTarget(
        self: *Resolver,
        label0: u32,
        out_op: *Form,
    ) Error!u32 {
        var label_index = label0;
        _ = try self.product.updateLabel(label_index, -1);
        var target_op: Form = .invalid;
        var iteration: u8 = 0;
        while (iteration < 10) : (iteration += 1) {
            if (label_index >= self.product.label_len)
                return error.InvalidBytecode;
            const slot = self.product.label_slots[label_index];
            if (!slot.flags.bound or slot.bound_offset == labels.unbound or
                slot.bound_offset > self.product.code_len)
            {
                return error.InvalidBytecode;
            }
            var position = slot.bound_offset;
            if (position == self.product.code_len) {
                target_op = .invalid;
                break;
            }
            const instruction = try decodeInstruction(self.code, position);
            target_op = instruction.form;
            if (target_op == .goto) {
                label_index = try readU32At(self.code, position, operand_off.jump_label);
                continue;
            }
            if (target_op == .drop) {
                var source_blocked = false;
                while (opcode.decode.matchesFormAt(self.code, position, .drop)) {
                    const drop = try decodeInstruction(self.code, position);
                    position += drop.size;
                    // The canonical legacy Stage-4 topology scans the raw
                    // drop run and rejects terminal threading when a source
                    // slot sits after any consumed drop. Source markers are
                    // side-table entries in v2, so enforce the same barrier
                    // explicitly (qjs find_jump_target, quickjs.c).
                    if (self.hasInputSourceAt(position)) {
                        source_blocked = true;
                        break;
                    }
                }
                if (!source_blocked and position < self.product.code_len) {
                    const after_drops = try decodeInstruction(self.code, position);
                    if (after_drops.form == .return_undef)
                        target_op = .return_undef;
                }
            }
            break;
        } else {
            // qjs:34695-34708 cycle workaround: restore the original edge.
            label_index = label0;
        }
        out_op.* = target_op;
        _ = try self.product.updateLabel(label_index, 1);
        return label_index;
    }

    /// Retarget a conditional edge consumed by a producer peephole through
    /// the same bounded goto walk as an ordinary branch.  This reuses qjs's
    /// `find_jump_target` refcount transaction; the
    /// canonical legacy resolver also applies it to nullish/typeof fold
    /// targets before dead-code reachability is decided.
    fn findFoldedBranchTarget(self: *Resolver, label_index: u32) Error!u32 {
        var target_op: Form = .invalid;
        return self.findJumpTarget(label_index, &target_op);
    }

    /// qjs:34112 skip_dead_code, with atoms and sources consumed from their
    /// side ledgers while dead labels remain unresolved.
    fn skipDeadCode(self: *Resolver, start: u32) Error!u32 {
        var position = start;
        while (true) {
            if (position > self.product.code_len) return error.InvalidBytecode;
            if (self.bind_cursor < self.binds.len and
                self.binds[self.bind_cursor].input_offset < position)
            {
                return error.InvalidBytecode;
            }

            const bind_start = self.bind_cursor;
            var bind_end = bind_start;
            var has_live_bind = false;
            while (bind_end < self.binds.len and
                self.binds[bind_end].input_offset == position)
            {
                const label_index = self.binds[bind_end].label_index;
                if (label_index >= self.product.label_len)
                    return error.InvalidBytecode;
                const slot = &self.product.label_slots[label_index];
                if (slot.ref_count > 0) {
                    has_live_bind = true;
                } else if (slot.first_reloc != labels.no_reloc) {
                    return error.InvalidBytecode;
                }
                bind_end += 1;
            }
            // Retire a boundary's alias run wholesale or not at all. Marking
            // unreferenced aliases while still scanning retired them even when
            // the run turned out to be live, and `processBindsAt` then skipped
            // exactly those identities: one semantic boundary would carry a
            // surviving identity resolved to the output position plus an alias
            // resolved to nothing. S3 retires transparent
            // zero-ref aliases (deadBoundaryAt, qjs label transparency) before
            // this stage ever sees them, so every alias reaching S4 is one S3
            // chose to keep.
            if (has_live_bind) return position;
            for (self.binds[bind_start..bind_end]) |*entry| entry.dead_skipped = true;
            self.bind_cursor = bind_end;
            self.refreshBindFrontier();
            if (position == self.product.code_len) return position;

            const instruction = try decodeInstruction(self.code, position);
            const position_next = position + instruction.size;
            self.absorbSources(position_next);
            switch (instruction.form) {
                .if_false, .if_true, .goto, .@"catch", .gosub => {
                    _ = try self.product.updateLabel(
                        try readU32At(self.code, position, operand_off.jump_label),
                        -1,
                    );
                },
                .dyn_env_probe => {
                    _ = try self.product.updateLabel(
                        try readU32At(self.code, position, operand_off.probe_label),
                        -1,
                    );
                },
                else => {},
            }
            try self.consumeAtomsRange(position, position_next, null);
            position = position_next;
        }
    }

    fn putShortCodeSize(comptime layout: LayoutMode, op_id: u8, idx: u16) u32 {
        // Contract 3: capacity and emission consume the same selector, and
        // the selected form's size comes from its row -- there is no second
        // ladder here to fall out of step with `putShortCode`.
        if (layout == .short) {
            if (opcode.decode.selectSlotShortForm(formOf(op_id), idx)) |short_form| {
                return opcode.decode.form_row[@backingInt(short_form)].size;
            }
        }
        return opcode.decode.form_row[op_id].size;
    }

    fn specialObjectSize(comptime layout: LayoutMode, slot: u16) u32 {
        return 2 + putShortCodeSize(layout, op.put_loc, slot);
    }

    /// Exact byte count emitted by emitFunctionPrologue.  Keeping this beside
    /// the short-op selector makes the initial output reservation track the
    /// same layout decisions as emission instead of relying on a loose magic
    /// headroom constant.
    fn functionPrologueSize(self: *const Resolver, comptime layout: LayoutMode) u32 {
        const fd = self.fd orelse return 0;
        var size: u32 = 0;
        if (fd.home_object_var_idx) |slot|
            size += specialObjectSize(layout, slot);
        if (fd.this_active_func_var_idx) |slot|
            size += specialObjectSize(layout, slot);
        if (fd.new_target_var_idx) |slot|
            size += specialObjectSize(layout, slot);
        if (fd.this_var_idx) |idx| {
            size += if (fd.is_derived_class_constructor)
                3
            else
                1 + putShortCodeSize(layout, op.put_loc, idx);
        }
        if (fd.arguments_var_idx) |arguments_slot| {
            size += 2;
            if (fd.arguments_arg_idx) |alias_slot| {
                size += putShortCodeSize(layout, op.set_loc, alias_slot);
            }
            size += putShortCodeSize(layout, op.put_loc, arguments_slot);
        }
        if (fd.func_var_idx) |slot|
            size += specialObjectSize(layout, slot);
        if (fd.var_object_idx) |slot|
            size += specialObjectSize(layout, slot);
        if (fd.arg_var_object_idx) |slot|
            size += specialObjectSize(layout, slot);
        return size;
    }

    /// qjs:34737 put_short_code plus the zjs legacy call0..3 lowering.
    fn putShortCode(
        self: *Resolver,
        comptime layout: LayoutMode,
        op_id: u8,
        idx: u16,
    ) Error!void {
        std.debug.assert(op_id != op.call and op_id != op.tail_call);
        if (layout == .short) {
            if (opcode.decode.selectSlotShortForm(formOf(op_id), idx)) |short_form| {
                const short_op = opId(short_form);
                const pc = self.output_len;
                if (fusion_b.isSet(short_op)) self.maybeFusePrev(short_op);
                try self.appendByte(short_op);
                if (fusion_a.isSet(short_op)) self.noteFusionA(short_op, pc);
                // The byte-payload variants carry the index; whether the
                // selected form has a payload is the row's fact, not a
                // second identity list.
                if (opcode.decode.form_row[@backingInt(short_form)].size == 2) {
                    try self.appendByte(@intCast(idx));
                }
                return;
            }
        }
        try self.appendByte(op_id);
        try self.appendU16(idx);
    }

    /// Next W1 property-site `cache_idx` operand (0.. in emission order, 255
    /// once the slot budget is spent). The FunctionBytecode gets
    /// `min(sites, 255)` slots.
    fn nextPropSiteIndex(self: *Resolver) u8 {
        const no_cache = bytecode.PropSiteCache.no_cache_idx;
        const idx: u8 = if (self.prop_sites_emitted < no_cache)
            @intCast(self.prop_sites_emitted)
        else
            no_cache;
        self.prop_sites_emitted += 1;
        return idx;
    }

    fn propSiteCount(self: *const Resolver) u16 {
        return @intCast(@min(self.prop_sites_emitted, bytecode.PropSiteCache.no_cache_idx));
    }

    /// Final writer for the plain-call family (`call` / `tail_call`): the
    /// burned-arity `call0..3` short forms carry no operand; the wide forms
    /// carry `argc:u16`.
    fn putCallCode(
        self: *Resolver,
        comptime layout: LayoutMode,
        op_id: u8,
        argc: u16,
    ) Error!void {
        std.debug.assert(op_id == op.call or op_id == op.tail_call);
        if (layout == .short) {
            if (opcode.decode.selectSlotShortForm(formOf(op_id), argc)) |short_form| {
                try self.appendByte(opId(short_form));
                return;
            }
        }
        try self.appendByte(op_id);
        try self.appendU16(argc);
    }

    /// qjs:34715 push_short_int, using zjs's explicit push_minus1 row.
    fn pushShortInt(
        self: *Resolver,
        comptime layout: LayoutMode,
        value: i32,
    ) Error!void {
        if (layout == .plain) {
            try self.appendByte(op.push_i32);
            try self.appendI32(value);
            return;
        }
        if (opcode.decode.selectPushIntForm(value)) |short_form| {
            const short_op: u8 = opId(short_form);
            if (fusion_b.isSet(short_op)) self.maybeFusePrev(short_op);
            const pc = self.output_len;
            try self.appendByte(short_op);
            if (fusion_a.isSet(short_op)) self.noteFusionA(short_op, pc);
        } else if (value >= std.math.minInt(i8) and value <= std.math.maxInt(i8)) {
            self.maybeFusePrev(op.push_i8);
            const pc = self.output_len;
            try self.appendByte(op.push_i8);
            try self.appendByte(@bitCast(@as(i8, @intCast(value))));
            self.noteFusionA(op.push_i8, pc);
        } else if (value >= std.math.minInt(i16) and value <= std.math.maxInt(i16)) {
            try self.appendByte(op.push_i16);
            try self.appendI16(@intCast(value));
        } else {
            try self.appendByte(op.push_i32);
            try self.appendI32(value);
        }
    }

    fn emitSpecialObject(
        self: *Resolver,
        comptime layout: LayoutMode,
        subtype: u8,
        slot: u16,
    ) Error!void {
        try self.appendByte(op.special_object);
        try self.appendByte(subtype);
        try self.putShortCode(layout, op.put_loc, slot);
    }

    /// A fresh strict arguments object has an own length equal to the actual
    /// arity. Store the arity in its private slot if every use reads only that
    /// property and no other code can obtain the binding.
    fn findArgumentsLengthReads(self: *Resolver) Error!void {
        const fd = self.fd orelse return;
        const slot = fd.arguments_var_idx orelse return;
        if (!fd.is_strict_mode or fd.is_eval or fd.is_global_var or fd.func_kind != .normal or
            fd.has_eval_call or !fd.has_simple_parameter_list or fd.arguments_arg_idx != null or
            fd.child_list.len != 0 or slot >= fd.vars.len or fd.vars[slot].is_captured or
            fd.hasExplicitArgumentsVar()) return;

        var pc: u32 = 0;
        while (pc < self.code.len) {
            if (self.function.interrupt_runtime) |rt| try rt.interrupt.pollNativeWork();
            const h = try decodeInstruction(self.code, pc);
            pc = h.next_pc();
            // These forms can expose a local by reference or by name.
            switch (h.form) {
                .make_loc_ref, .eval, .apply_eval, .dyn_env_probe => break,
                else => {},
            }
            var used = false;
            const operands = h.layout();
            for (operands.slots[0..operands.len], 0..) |operand, i| {
                if (operand.kind != .local_slot) continue;
                const index = opcode.decode.operandAt(h, self.code, i, u32) catch return error.InvalidBytecode;
                if (index == slot) used = true;
            }
            if (!used) continue;
            if (h.form != .get_loc or pc >= self.code.len) break;
            const field = try decodeInstruction(self.code, pc);
            if (field.form != .get_field or self.hasBindInRange(pc, field.next_pc()) or
                try readU32At(self.code, pc, operand_off.atom) != core.atom.ids.length.raw()) break;
            try self.arguments_length_reads.append(self.memory, pc);
            pc = field.next_pc();
        } else return;
        self.arguments_length_reads.clearRetainingCapacity();
    }

    fn isArgumentsLengthRead(self: *Resolver, pc: u32) bool {
        const reads = self.arguments_length_reads.items;
        while (self.arguments_length_cursor < reads.len and reads[self.arguments_length_cursor] < pc)
            self.arguments_length_cursor += 1;
        return self.arguments_length_cursor < reads.len and reads[self.arguments_length_cursor] == pc;
    }

    /// qjs:34833-34896. Argument
    /// capture stays in zjs finalization and is deliberately absent here.
    fn emitFunctionPrologue(self: *Resolver, comptime layout: LayoutMode) Error!void {
        const fd = self.fd orelse return;
        const special = opcode.special_object_subtype;
        if (fd.home_object_var_idx) |slot|
            try self.emitSpecialObject(layout, special.home_object, slot);
        if (fd.this_active_func_var_idx) |slot|
            try self.emitSpecialObject(layout, special.current_function, slot);
        if (fd.new_target_var_idx) |slot|
            try self.emitSpecialObject(layout, special.new_target, slot);
        if (fd.this_var_idx) |idx| {
            if (fd.is_derived_class_constructor) {
                // This opcode has no short form in zjs.
                try self.appendByte(op.set_loc_uninitialized);
                try self.appendU16(idx);
            } else {
                const pc = self.output_len;
                try self.appendByte(op.push_this);
                if (comptime layout == .short) self.noteFusionA(op.push_this, pc);
                try self.putShortCode(layout, op.put_loc, idx);
            }
        }
        if (fd.arguments_var_idx) |arguments_slot| {
            try self.appendByte(op.special_object);
            try self.appendByte(if (scalar_arguments_length and self.arguments_length_reads.items.len != 0)
                special.arguments_length
            else if (fd.is_strict_mode or !fd.has_simple_parameter_list)
                special.arguments
            else
                special.mapped_arguments);
            if (fd.arguments_arg_idx) |alias_slot|
                try self.putShortCode(layout, op.set_loc, alias_slot);
            try self.putShortCode(layout, op.put_loc, arguments_slot);
        }
        if (fd.func_var_idx) |slot|
            try self.emitSpecialObject(layout, special.current_function, slot);
        if (fd.var_object_idx) |slot|
            try self.emitSpecialObject(layout, special.var_object, slot);
        if (fd.arg_var_object_idx) |slot|
            try self.emitSpecialObject(layout, special.var_object, slot);
    }

    // Baseline for the derived jump selection, kept as the assertion's
    // reference; the writer consumes the declaration-derived table.
    comptime {
        const cases = [_][2]Form{
            .{ .if_false, .if_false8 },
            .{ .if_true, .if_true8 },
            .{ .goto, .goto8 },
        };
        for (cases) |case| {
            if (opcode.decode.selectJumpForm(case[0], .narrow) != case[1])
                @compileError("narrow jump selection diverges for " ++ @tagName(case[0]));
        }
        if (opcode.decode.selectJumpForm(.goto, .medium) != Form.goto16)
            @compileError("medium jump selection diverges for goto");
        if (opcode.decode.selectJumpForm(.if_false, .medium) != null or
            opcode.decode.selectJumpForm(.if_true, .medium) != null)
            @compileError("the conditionals must not gain a 16-bit rung silently");
    }

    fn shortJumpOp(op_id: u8) Error!u8 {
        const narrow = opcode.decode.selectJumpForm(formOf(op_id), .narrow) orelse
            return error.InvalidBytecode;
        return opId(narrow);
    }

    fn emitHasLabel(
        self: *Resolver,
        comptime layout: LayoutMode,
        input_position: u32,
        initial_next: u32,
        op_id: u8,
        label_index: u32,
    ) Error!u32 {
        try self.attachSource();
        var position_next = initial_next;
        if (op_id == op.goto)
            position_next = try self.skipDeadCode(position_next);
        if (label_index >= self.product.label_len)
            return error.InvalidBytecode;
        const slot = &self.product.label_slots[label_index];
        const jump_index = try self.appendJumpSlot(
            op_id,
            4,
            std.math.add(u32, self.output_len, 1) catch
                return error.BytecodeOverflow,
            label_index,
        );

        if (self.addr[label_index] == labels.unbound and
            (!slot.flags.bound or slot.bound_offset == labels.unbound))
        {
            return error.InvalidBytecode;
        }

        if (layout == .short and self.addr[label_index] == labels.unbound) {
            const input_distance = @as(i64, slot.bound_offset) -
                @as(i64, input_position) - 1;
            // Rewrites only shrink the stream, except that a lowered-direct
            // byte is written as a two-byte carrier. The output distance is
            // therefore at most twice the input one; only near a limit the op
            // can use (8-bit for all three, 16-bit for goto) is the exact
            // growth worth counting.
            const estimated = if (input_distance >= 64 and input_distance < 128 or
                op_id == op.goto and input_distance >= 16384 and input_distance < 32768)
                input_distance + try self.carrierGrowth(input_position, slot.bound_offset)
            else
                input_distance;
            if (estimated < 128 and
                (op_id == op.if_false or op_id == op.if_true or op_id == op.goto))
            {
                const short_op = try shortJumpOp(op_id);
                self.jump_slots[jump_index].op = short_op;
                self.jump_slots[jump_index].size = 1;
                if (short_op == op.if_false8) self.maybeFusePrev(op.if_false8);
                try self.appendByte(short_op);
                const operand_pos = self.output_len;
                self.jump_slots[jump_index].pos = operand_pos;
                try self.appendByte(0);
                self.linkForwardJump(label_index, jump_index);
                return position_next;
            }
            if (estimated < 32768 and op_id == op.goto) {
                self.jump_slots[jump_index].op = op.goto16;
                self.jump_slots[jump_index].size = 2;
                try self.appendByte(op.goto16);
                const operand_pos = self.output_len;
                self.jump_slots[jump_index].pos = operand_pos;
                try self.appendU16(0);
                self.linkForwardJump(label_index, jump_index);
                return position_next;
            }
        } else if (layout == .short) {
            const diff = @as(i64, self.addr[label_index]) -
                @as(i64, self.output_len) - 1;
            if (diff >= std.math.minInt(i8) and diff <= std.math.maxInt(i8) and
                (op_id == op.if_false or op_id == op.if_true or op_id == op.goto))
            {
                const short_op = try shortJumpOp(op_id);
                self.jump_slots[jump_index].op = short_op;
                self.jump_slots[jump_index].size = 1;
                if (short_op == op.if_false8) self.maybeFusePrev(op.if_false8);
                try self.appendByte(short_op);
                const operand_pos = self.output_len;
                self.jump_slots[jump_index].pos = operand_pos;
                try self.appendByte(@bitCast(@as(i8, @intCast(diff))));
                return position_next;
            }
            if (diff >= std.math.minInt(i16) and diff <= std.math.maxInt(i16) and
                op_id == op.goto)
            {
                self.jump_slots[jump_index].op = op.goto16;
                self.jump_slots[jump_index].size = 2;
                try self.appendByte(op.goto16);
                const operand_pos = self.output_len;
                self.jump_slots[jump_index].pos = operand_pos;
                try self.appendI16(@intCast(diff));
                return position_next;
            }
        }

        if (op_id == op.if_false) self.jump_slots[jump_index].follows_fusable_compare = self.lastIsFusableCompare();
        try self.appendByte(op_id);
        const operand_pos = self.output_len;
        self.jump_slots[jump_index].pos = operand_pos;
        if (self.addr[label_index] == labels.unbound) {
            try self.appendU32(0);
            self.linkForwardJump(label_index, jump_index);
        } else {
            const diff = @as(i64, self.addr[label_index]) - @as(i64, operand_pos);
            if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32))
                return error.BytecodeOverflow;
            try self.appendI32(@intCast(diff));
        }
        return position_next;
    }

    const SlotFamily = struct {
        get: Form,
        put: Form,
        set: Form,
    };

    fn putFamily(form: Form) ?SlotFamily {
        return switch (form) {
            .put_loc => .{ .get = .get_loc, .put = .put_loc, .set = .set_loc },
            .put_loc_check => .{
                .get = .get_loc_check,
                .put = .put_loc_check,
                .set = .set_loc_check,
            },
            .put_arg => .{ .get = .get_arg, .put = .put_arg, .set = .set_arg },
            .put_var_ref => .{
                .get = .get_var_ref,
                .put = .put_var_ref,
                .set = .set_var_ref,
            },
            else => null,
        };
    }

    fn isShortSlotFamily(form: Form) bool {
        return form == .get_loc or form == .put_loc or form == .set_loc or
            form == .get_arg or form == .put_arg or form == .set_arg or
            form == .get_var_ref or form == .put_var_ref or
            form == .set_var_ref;
    }

    fn copyDefault(
        self: *Resolver,
        comptime layout: LayoutMode,
        position: u32,
        instruction: Instruction,
    ) Error!void {
        try self.attachSource();
        const position_next = position + instruction.size;
        if (instruction.form == .call) {
            try self.putCallCode(layout, op.call, try readU16(self.code, position));
        } else if (isShortSlotFamily(instruction.form)) {
            try self.putShortCode(
                layout,
                opId(instruction.form),
                try readU16(self.code, position),
            );
        } else {
            const first = self.code[position];
            if (comptime layout == .short) {
                if (fusion_b.isSet(first)) self.maybeFusePrev(first);
            }
            const pc = self.output_len;
            try self.appendRaw(self.code[position..position_next]);
            // W1: the `atom_cache_u8` family copies through with its
            // placeholder `cache_idx` byte; assign the real index here. The
            // emit-time fusions (`get_loc0_field`, `get_field_field2`,
            // `get_field2_call_method`, ...) only rewrite an opcode byte that
            // has already been through this arm, so no site is counted twice.
            if (instruction.form == .get_field or instruction.form == .get_field2 or
                instruction.form == .put_field or instruction.form == .get_field_field2 or
                instruction.form == .get_field2_call_method)
            {
                self.output[pc + 5] = self.nextPropSiteIndex();
            }
            if (comptime layout == .short) {
                if (fusion_a.isSet(first)) self.noteFusionA(first, pc);
            }
        }
        try self.consumeInstructionAtom(position, instruction, .keep);
    }

    fn emitRawInstruction(
        self: *Resolver,
        position: u32,
        instruction: Instruction,
    ) Error!void {
        try self.attachSource();
        const position_next = position + instruction.size;
        try self.appendRaw(self.code[position..position_next]);
        try self.consumeInstructionAtom(position, instruction, .keep);
    }

    /// Output bytes the lowered-direct instructions in the S3 range
    /// [`from`, `to`) add when `emitFinalCarrier` writes them as carrier + tag.
    fn carrierGrowth(self: *const Resolver, from: u32, to: u64) Error!u32 {
        var growth: u32 = 0;
        var position = from;
        while (position < to) {
            const instruction = try decodeInstruction(self.code, position);
            inline for (opcode.logical.lowered_direct) |entry| {
                if (instruction.form == entry.form) growth += 1;
            }
            position += instruction.size;
        }
        return growth;
    }

    /// C0 (contract 3): the late-encoding arm. The lowered stream carries
    /// the form's direct id all the way here; this is the single point
    /// where the final encoding is chosen, and the choice comes from the
    /// declaration (`finalEncodingOf`), not from a hand-written id. Both
    /// bytes are values of that selection -- there is no capacity-side
    /// twin to drift from because the output buffer grows as it is
    /// written.
    fn emitFinalCarrier(
        self: *Resolver,
        position: u32,
        instruction: Instruction,
        comptime form: Form,
    ) Error!void {
        const enc = comptime opcode.decode.finalEncodingOf(form);
        try self.attachSource();
        try self.appendByte(enc.carrier.carrier);
        try self.appendByte(enc.carrier.tag);
        try self.consumeInstructionAtom(position, instruction, .keep);
    }

    fn handleGoto(
        self: *Resolver,
        comptime layout: LayoutMode,
        input_position: u32,
        initial_next: u32,
        initial_label: u32,
    ) Error!u32 {
        var target_op: Form = .invalid;
        const label_index = try self.findJumpTarget(initial_label, &target_op);
        if (try self.codeHasLabel(initial_next, label_index)) {
            _ = try self.product.updateLabel(label_index, -1);
            return initial_next;
        }
        if (target_op == .@"return" or target_op == .return_undef or
            target_op == .throw)
        {
            _ = try self.product.updateLabel(label_index, -1);
            try self.attachSource();
            try self.appendByte(opId(target_op));
            return self.skipDeadCode(initial_next);
        }
        if (try self.deadSwitchTrampolineCanReachLabel(initial_next, label_index)) {
            const live_next = try self.skipDeadCode(initial_next);
            if (!try self.codeHasLabel(live_next, label_index))
                return error.InvalidBytecode;
            _ = try self.product.updateLabel(label_index, -1);
            return live_next;
        }
        return self.emitHasLabel(
            layout,
            input_position,
            initial_next,
            op.goto,
            label_index,
        );
    }

    fn handleConstantTest(
        self: *Resolver,
        comptime layout: LayoutMode,
        input_position: u32,
        value: bool,
        match: SeqMatch,
    ) Error!u32 {
        self.absorbSources(match.end);
        const branch_op = self.code[match.positions[0]];
        const label_index = try readU32At(
            self.code,
            match.positions[0],
            1,
        );
        if (value == (branch_op == op.if_true)) {
            return self.handleGoto(layout, input_position, match.end, label_index);
        }
        _ = try self.product.updateLabel(label_index, -1);
        return match.end;
    }

    /// qjs:35099 atom_label_u8 family (all five with_* forms, now one opcode).
    fn emitDynEnvProbe(
        self: *Resolver,
        position: u32,
        position_next: u32,
    ) Error!void {
        const op_id = op.dyn_env_probe;
        const atom_id = try readU32At(self.code, position, operand_off.atom);
        var target_op: Form = .invalid;
        const label_index = try self.findJumpTarget(
            try readU32At(self.code, position, operand_off.probe_label),
            &target_op,
        );
        if (label_index >= self.product.label_len)
            return error.InvalidBytecode;
        try self.attachSource();
        const jump_index = try self.appendJumpSlot(
            op_id,
            4,
            std.math.add(u32, self.output_len, 5) catch
                return error.BytecodeOverflow,
            label_index,
        );
        try self.appendByte(op_id);
        try self.appendU32(atom_id);
        const operand_pos = self.output_len;
        self.jump_slots[jump_index].pos = operand_pos;
        if (self.addr[label_index] == labels.unbound) {
            const slot = self.product.label_slots[label_index];
            if (!slot.flags.bound or slot.bound_offset == labels.unbound)
                return error.InvalidBytecode;
            try self.appendU32(0);
            self.linkForwardJump(label_index, jump_index);
        } else {
            const diff = @as(i64, self.addr[label_index]) - @as(i64, operand_pos);
            if (diff < std.math.minInt(i32) or diff > std.math.maxInt(i32))
                return error.BytecodeOverflow;
            try self.appendI32(@intCast(diff));
        }
        try self.appendByte(self.code[position + 9]);
        try self.consumeAtomsRange(position, position_next, position);
    }

    fn walk(self: *Resolver, comptime layout: LayoutMode) Error!void {
        try self.emitFunctionPrologue(layout);

        const interrupt_runtime = self.function.interrupt_runtime;
        var position: u32 = 0;
        while (position < self.product.code_len) {
            if (interrupt_runtime) |rt| try rt.interrupt.pollNativeWork();
            try self.processBindsAt(position);
            self.absorbSources(position + 1);
            const instruction = try decodeInstruction(self.code, position);
            var position_next = position + instruction.size;

            switch (instruction.form) {
                // qjs:34941-34957: `call`/`call_method` immediately followed by
                // `return` (line_num skipped, same as code_match) becomes
                // `tail_call`/`tail_call_method` via put_short_code(op+1, argc).
                // Unconditional — the match sits outside `if (OPTIMIZE)`.
                // try/finally already rewrite return to gosub+return, so they
                // do not match. return_undef / return_async do not match.
                //
                // Why this used to be locked off: 6e83f394 removed parser TCO
                // (`rewriteTrailingCallAsTailCall`) and F5 pinned emission to 0
                // so the QJS-aligned baseline would not emit tail_call into the
                // then-reuse handler (zjs-only TCO). S4 then skipped this fold
                // with a stale "zjs emits tail_call directly" comment. H3
                // (36cf6476) reopened emission. Plain `tail_call` in a STRICT
                // function reuses the caller frame (ES2015 PTC; deliberate
                // divergence from QuickJS, which grows a frame for every call
                // — see LIMITATIONS.md). Sloppy plain tails stay ordinary
                // `call` so Error.stack and overflow keep matching QuickJS.
                // `tail_call_method` still aliases `call_method` (push) for
                // both modes. Leave the following `return` as the shared
                // return stub for native / non-reuse completions.
                .call, .call_method => {
                    const matched: ?u32 = if (instruction.form == .call_method)
                        try self.matchReturnAfter(position_next)
                    else if (self.fd != null and self.fd.?.is_strict_mode)
                        try self.matchTailReturnAfterStrict(position_next)
                    else
                        null;
                    if (matched) |_| {
                        try self.attachSource();
                        const argc = try readU16(self.code, position);
                        if (instruction.form == .call) {
                            try self.putCallCode(layout, op.tail_call, argc);
                        } else {
                            try self.appendByte(op.tail_call_method);
                            try self.appendU16(argc);
                        }
                        try self.consumeInstructionAtom(position, instruction, .keep);
                        // Keep the following `return` (do not skipDeadCode it).
                        // zjs inline frames resume the caller at the next pc;
                        // leaving `return` is the H3 shared return stub
                        // (`goto done` without an EOF fetch). qjs fuses the
                        // return into the opcode because JS_CallInternal +
                        // `goto done` never resumes.
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // The Builder-native path has no preceding legacy
                // resolve_bytecode walk, so this is the complete terminal set
                // whose dead tails that walk removes (qjs:34352-34378), plus
                // return_async as in resolve_labels (qjs:34960-34967).
                .tail_call,
                .tail_call_method,
                .@"return",
                .return_undef,
                .return_async,
                .throw,
                .throw_error,
                .ret,
                => {
                    try self.emitRawInstruction(position, instruction);
                    position_next = try self.skipDeadCode(position_next);
                },

                // qjs:34968-34998.
                .goto => {
                    position_next = try self.handleGoto(
                        layout,
                        position,
                        position_next,
                        try readU32At(self.code, position, operand_off.jump_label),
                    );
                },

                // qjs:34999-35010. The disabled empty-finalizer fold stays
                // disabled; S3 already removes that shape.
                .gosub, .@"catch" => {
                    if (instruction.form == .@"catch") self.needs_catch_positions = true;
                    position_next = try self.emitHasLabel(
                        layout,
                        position,
                        position_next,
                        opId(instruction.form),
                        try readU32At(self.code, position, operand_off.jump_label),
                    );
                },

                // qjs:35015-35098.
                .if_true, .if_false => {
                    var target_op: Form = .invalid;
                    var label_index = try self.findJumpTarget(
                        try readU32At(self.code, position, operand_off.jump_label),
                        &target_op,
                    );
                    if (try self.codeHasLabel(position_next, label_index)) {
                        _ = try self.product.updateLabel(label_index, -1);
                        try self.attachSource();
                        try self.appendByte(op.drop);
                    } else if (try self.matchOne(position_next, .goto)) |match| {
                        if (!(try self.isSwitchDispatchBridgeAt(match.end)) and
                            try self.codeHasLabel(match.end, label_index))
                        {
                            const goto_label = try readU32At(
                                self.code,
                                match.positions[0],
                                operand_off.jump_label,
                            );
                            if (try self.codeHasLabel(match.end, goto_label)) {
                                // Both arms land on `match.end`: the taken arm
                                // through `label_index`, the fallthrough arm
                                // through the `goto`'s own target. The test is
                                // therefore pure stack discipline, so the pair
                                // collapses to the same `drop` the direct
                                // next-label case above emits. QuickJS's
                                // syntactic `code_has_label` (qjs:34968-34982)
                                // stops at the intervening `goto` and leaves
                                // the inverted branch standing; the legacy
                                // backend resolves targets after layout and
                                // folds it, and dual-mode identity is measured
                                // against the legacy product. Reached by an
                                // empty `case` clause that falls directly into
                                // a trailing `default`, e.g.
                                // `switch (d) { case c: default: e(); }`.
                                self.absorbSources(match.end);
                                _ = try self.product.updateLabel(label_index, -1);
                                _ = try self.product.updateLabel(goto_label, -1);
                                try self.attachSource();
                                try self.appendByte(op.drop);
                                position_next = match.end;
                            } else {
                                self.absorbSources(match.end);
                                _ = try self.product.updateLabel(label_index, -1);
                                label_index = goto_label;
                                const inverted = if (instruction.form == .if_false)
                                    op.if_true
                                else
                                    op.if_false;
                                position_next = try self.emitHasLabel(
                                    layout,
                                    position,
                                    match.end,
                                    inverted,
                                    label_index,
                                );
                            }
                        } else {
                            position_next = try self.emitHasLabel(
                                layout,
                                position,
                                position_next,
                                opId(instruction.form),
                                label_index,
                            );
                        }
                    } else {
                        position_next = try self.emitHasLabel(
                            layout,
                            position,
                            position_next,
                            opId(instruction.form),
                            label_index,
                        );
                    }
                },

                // qjs:35099-35135.
                .dyn_env_probe => try self.emitDynEnvProbe(position, position_next),

                .lnot => {
                    // A conditional immediately after yield selects the
                    // generator completion protocol. Keep that boundary in
                    // hand-built streams too. An operand ending in the same
                    // byte only suppresses this optional fold.
                    const after_yield = self.output_len != 0 and self.output[self.output_len - 1] == op.yield;
                    const branch = if (after_yield) null else try self.matchSeq(position_next, &.{.{ .options = &.{ .if_false, .if_true } }});
                    if (branch) |match| {
                        self.absorbSources(match.end);
                        position_next = try self.emitInvertedFoldedBranch(layout, position, match.positions[0], match.end);
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35136-35145.
                .drop => {
                    if (try self.matchOne(position_next, .return_undef)) |match| {
                        // The return is intentionally revisited by the main
                        // loop; only its carried source is absorbed here.
                        self.absorbSources(match.end);
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35146-35169, followed by the false constant-test case.
                .null => {
                    if (try self.matchOne(position_next, .strict_eq)) |match| {
                        self.absorbSources(match.end);
                        try self.attachSource();
                        try self.appendByte(op.is_null);
                        position_next = match.end;
                    } else if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{.strict_neq} },
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        self.absorbSources(match.end);
                        try self.attachSource();
                        try self.appendByte(op.is_null);
                        position_next = try self.emitInvertedFoldedBranch(layout, position, match.positions[1], match.end);
                    } else if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        position_next = try self.handleConstantTest(
                            layout,
                            position,
                            false,
                            match,
                        );
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35170-35196.
                .push_false, .push_true => {
                    if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        position_next = try self.handleConstantTest(
                            layout,
                            position,
                            instruction.form == .push_true,
                            match,
                        );
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35197-35229, with the deliberate legacy zjs ordering:
                // constant-test recognition precedes neg and push/drop folds.
                .push_i32 => {
                    const value = try readI32(self.code, position);
                    if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        position_next = try self.handleConstantTest(
                            layout,
                            position,
                            value != 0,
                            match,
                        );
                    } else {
                        const neg_match = if (value != std.math.minInt(i32) and value != 0)
                            try self.matchOne(position_next, .neg)
                        else
                            null;
                        const after_neg = if (neg_match) |matched| matched.end else position_next;
                        if (try self.matchOne(after_neg, .drop)) |drop_match| {
                            self.absorbSources(drop_match.end);
                            position_next = drop_match.end;
                        } else if (neg_match) |matched| {
                            self.absorbSources(matched.end);
                            try self.attachSource();
                            try self.pushShortInt(layout, -value);
                            position_next = matched.end;
                        } else {
                            try self.attachSource();
                            try self.pushShortInt(layout, value);
                        }
                    }
                },

                // qjs:35230-35250. zjs guards the entire fold, including the
                // discarded variant, against INT32_MIN.
                .push_bigint_i32 => {
                    const value = try readI32(self.code, position);
                    const neg_match = if (value != std.math.minInt(i32))
                        try self.matchOne(position_next, .neg)
                    else
                        null;
                    if (neg_match) |matched| {
                        if (try self.matchOne(matched.end, .drop)) |drop_match| {
                            self.absorbSources(drop_match.end);
                            position_next = drop_match.end;
                        } else {
                            self.absorbSources(matched.end);
                            try self.attachSource();
                            try self.appendByte(op.push_bigint_i32);
                            try self.appendI32(-value);
                            position_next = matched.end;
                        }
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35251-35263.
                .push_const, .fclosure => {
                    const index = try readU32At(self.code, position, operand_off.index);
                    if (layout == .short and index < 256) {
                        try self.attachSource();
                        try self.appendByte(if (instruction.form == .push_const)
                            op.push_const8
                        else
                            op.fclosure8);
                        try self.appendByte(@intCast(index));
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35264-35275.
                .get_field => {
                    if (layout == .short and scalar_arguments_length and self.isArgumentsLengthRead(position)) {
                        try self.consumeAtomsRange(position, position_next, null);
                    } else if (layout == .short and
                        try readU32At(self.code, position, operand_off.atom) == core.atom.ids.length.raw())
                    {
                        try self.attachSource();
                        try self.appendByte(op.get_length);
                        try self.consumeAtomsRange(position, position_next, null);
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35276-35296.
                .push_atom_value => {
                    if (try self.matchOne(position_next, .drop)) |match| {
                        self.absorbSources(match.end);
                        try self.consumeAtomsRange(position, match.end, null);
                        position_next = match.end;
                    } else if (layout == .short and
                        try readU32At(self.code, position, operand_off.atom) ==
                            core.atom.ids.empty_string.raw())
                    {
                        try self.attachSource();
                        try self.appendByte(op.push_empty_string);
                        try self.consumeAtomsRange(position, position_next, null);
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                // qjs:35297-35307 deliberately not ported: legacy zjs has no
                // to_propkey/store fold. C0: the final encoding is the
                // carrier tag.
                .to_propkey => try self.emitFinalCarrier(position, instruction, .to_propkey),

                // C1-1: same late-encoding shape as to_propkey; created
                // only by the builder's trailing set_name rewrite, decoded
                // here in the s3 domain, written as the carrier pair.
                .set_name_computed => try self.emitFinalCarrier(position, instruction, .set_name_computed),

                // qjs:35308-35351.
                .undefined => {
                    if (try self.matchOne(position_next, .drop)) |match| {
                        self.absorbSources(match.end);
                        position_next = match.end;
                    } else if (try self.matchOne(position_next, .@"return")) |match| {
                        self.absorbSources(match.end);
                        try self.attachSource();
                        try self.appendByte(op.return_undef);
                        // The pair IS a return, so its tail is dead exactly as
                        // the op.return arm's is (qjs:34352-34378). Without this
                        // the loop backedge behind `while (..) { if (..) return; }`
                        // survives in v2 and legacy drops it. The match may have
                        // spanned a dead compact bind, which skipDeadCode
                        // requires retired before its start.
                        try self.retireSpannedDeadBinds(match.end);
                        position_next = try self.skipDeadCode(match.end);
                    } else if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        position_next = try self.handleConstantTest(
                            layout,
                            position,
                            false,
                            match,
                        );
                    } else if (try self.matchOne(position_next, .strict_eq)) |match| {
                        self.absorbSources(match.end);
                        try self.attachSource();
                        try self.appendByte(op.ext0);
                        try self.appendByte(opcode.ext0_sub.is_undefined);
                        position_next = match.end;
                    } else if (try self.matchSeq(position_next, &.{
                        .{ .options = &.{.strict_neq} },
                        .{ .options = &.{ .if_false, .if_true } },
                    })) |match| {
                        self.absorbSources(match.end);
                        try self.attachSource();
                        try self.appendByte(op.ext0);
                        try self.appendByte(opcode.ext0_sub.is_undefined);
                        position_next = try self.emitInvertedFoldedBranch(layout, position, match.positions[1], match.end);
                    } else {
                        try self.copyDefault(layout, position, instruction);
                    }
                },

                else => try self.walkLateArm(layout, position, instruction, &position_next),
            }

            position = position_next;
        }

        try self.processBindsAt(self.product.code_len);
        self.absorbSourcesAtEnd();
        if (self.bind_cursor != self.binds.len or
            self.atom_cursor != self.input_atoms.len or
            self.source_cursor != self.input_sources.len or
            self.source_attach_cursor > self.source_cursor)
        {
            return error.InvalidBytecode;
        }
        for (self.product.label_slots[0..self.product.label_len]) |slot| {
            if (slot.first_reloc != labels.no_reloc)
                return error.InvalidBytecode;
        }
    }

    inline fn emitAddLocTail(self: *Resolver, idx: u16, end: u32, position_next: *u32) Error!void {
        try self.appendByte(op.add_loc);
        try self.appendByte(@intCast(idx));
        position_next.* = end;
    }

    inline fn emitIncOrDecLoc(
        self: *Resolver,
        match: SeqMatch,
        inc_form: Form,
        idx: u16,
        position_next: *u32,
    ) Error!void {
        self.absorbSources(match.end);
        try self.attachSource();
        try self.appendByte(if (opcode.decode.matchesFormAt(self.code, match.positions[0], inc_form))
            op.inc_loc
        else
            op.dec_loc);
        try self.appendByte(@intCast(idx));
        position_next.* = match.end;
    }

    fn walkLateArm(
        self: *Resolver,
        comptime layout: LayoutMode,
        position: u32,
        instruction: Instruction,
        position_next: *u32,
    ) Error!void {
        switch (instruction.form) {
            // qjs:35352-35367.
            .insert2 => {
                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.put_field} },
                    .{ .options = &.{.drop} },
                })) |match| {
                    // qjs:35352-35367. The marker owned by `insert2` maps to
                    // the replacement store. Legacy's old-PC relocation maps
                    // markers on either consumed tail instruction to the
                    // boundary after that store, so publish them only once the
                    // replacement bytes exist.
                    try self.attachSource();
                    const put_position = match.positions[0];
                    try self.emitPutFieldTail(position, put_position, match.end);
                    position_next.* = match.end;
                } else {
                    try self.copyDefault(layout, position, instruction);
                }
            },

            // qjs:35368-35394. Explicit families replace qjs's arithmetic
            // get/put/set assumptions, including the checked-local family.
            .dup => {
                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{
                        .put_loc,
                        .put_loc_check,
                        .put_arg,
                        .put_var_ref,
                    } },
                })) |put_match| {
                    const put_form = (try decodeInstruction(self.code, put_match.positions[0])).form;
                    const family = putFamily(put_form) orelse
                        return error.InvalidBytecode;
                    const idx = try self.readIndex(put_match.positions[0]);
                    self.absorbSources(put_match.end);
                    var result_op = family.set;
                    var final_end = put_match.end;
                    var delayed_source_end: ?u32 = null;
                    if (try self.matchOne(final_end, .drop)) |drop_match| {
                        self.absorbSources(drop_match.end);
                        result_op = family.put;
                        final_end = drop_match.end;
                        if (try self.matchSeq(final_end, &.{
                            .{ .options = &.{family.get}, .idx = idx },
                        })) |get_match| {
                            // qjs:35382-35391 stores this matcher's source as
                            // `line2`, emits the replacement using the earlier
                            // line, and applies line2 only afterward.
                            delayed_source_end = get_match.end;
                            result_op = family.set;
                            final_end = get_match.end;
                        }
                    }
                    try self.attachSource();
                    try self.putShortCode(layout, opId(result_op), idx);
                    if (delayed_source_end) |source_end| {
                        self.absorbSources(source_end);
                        try self.attachSource();
                    }
                    position_next.* = final_end;
                } else {
                    try self.copyDefault(layout, position, instruction);
                }
            },

            // qjs:35395-35468.
            .get_loc => {
                const idx = try readU16(self.code, position);
                if (idx >= 256) {
                    try self.copyDefault(layout, position, instruction);
                    return;
                }

                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{ .post_dec, .post_inc } },
                    .{ .options = &.{.put_loc}, .idx = idx },
                    .{ .options = &.{.drop} },
                })) |match| {
                    try self.emitIncOrDecLoc(match, .post_inc, idx, position_next);
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{ .dec, .inc } },
                    .{ .options = &.{.dup} },
                    .{ .options = &.{.put_loc}, .idx = idx },
                    .{ .options = &.{.drop} },
                })) |match| {
                    try self.emitIncOrDecLoc(match, .inc, idx, position_next);
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.push_atom_value} },
                    .{ .options = &.{.add} },
                    .{ .options = &.{.dup} },
                    .{ .options = &.{.put_loc}, .idx = idx },
                    .{ .options = &.{.drop} },
                })) |match| {
                    self.absorbSources(match.end);
                    try self.attachSource();
                    const atom_position = match.positions[0];
                    const atom_id = try readU32At(self.code, atom_position, operand_off.atom);
                    if (layout == .short and atom_id == core.atom.ids.empty_string.raw()) {
                        try self.appendByte(op.push_empty_string);
                        try self.consumeAtomsRange(position, match.end, null);
                    } else {
                        try self.appendByte(op.push_atom_value);
                        try self.appendU32(atom_id);
                        try self.consumeAtomsRange(
                            position,
                            match.end,
                            atom_position,
                        );
                    }
                    try self.emitAddLocTail(idx, match.end, position_next);
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.push_i32} },
                    .{ .options = &.{.add} },
                    .{ .options = &.{.dup} },
                    .{ .options = &.{.put_loc}, .idx = idx },
                    .{ .options = &.{.drop} },
                })) |match| {
                    self.absorbSources(match.end);
                    try self.attachSource();
                    try self.pushShortInt(layout, try readI32(self.code, match.positions[0]));
                    try self.emitAddLocTail(idx, match.end, position_next);
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{ .get_loc, .get_arg, .get_var_ref } },
                    .{ .options = &.{.add} },
                    .{ .options = &.{.dup} },
                    .{ .options = &.{.put_loc}, .idx = idx },
                    .{ .options = &.{.drop} },
                })) |match| {
                    self.absorbSources(match.end);
                    try self.attachSource();
                    try self.putShortCode(
                        layout,
                        opId((try decodeInstruction(self.code, match.positions[0])).form),
                        try self.readIndex(match.positions[0]),
                    );
                    try self.emitAddLocTail(idx, match.end, position_next);
                } else {
                    try self.attachSource();
                    try self.putShortCode(layout, op.get_loc, idx);
                }
            },

            // qjs:35469-35479.
            .get_arg, .get_var_ref => {
                try self.attachSource();
                try self.putShortCode(
                    layout,
                    opId(instruction.form),
                    try readU16(self.code, position),
                );
            },

            // qjs:35480-35500.
            .put_loc, .put_loc_check, .put_arg, .put_var_ref => {
                const family = putFamily(instruction.form) orelse
                    return error.InvalidBytecode;
                const idx = try readU16(self.code, position);
                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{family.get}, .idx = idx },
                })) |match| {
                    self.absorbSources(match.end);
                    try self.attachSource();
                    try self.putShortCode(layout, opId(family.set), idx);
                    position_next.* = match.end;
                } else {
                    try self.attachSource();
                    // put_loc_check is intentionally wide: putShortCode has
                    // no short-family row for it.
                    try self.putShortCode(layout, opId(family.put), idx);
                }
            },

            // qjs:35501-35545.
            .post_inc, .post_dec => {
                const update_op = if (instruction.form == .post_inc)
                    op.inc
                else
                    op.dec;
                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{ .put_loc, .put_arg, .put_var_ref } },
                    .{ .options = &.{.drop} },
                })) |store_match| {
                    const store_form = (try decodeInstruction(self.code, store_match.positions[0])).form;
                    const family = putFamily(store_form) orelse
                        return error.InvalidBytecode;
                    const idx = try self.readIndex(store_match.positions[0]);
                    var store_op = family.put;
                    var final_end = store_match.end;
                    if (try self.matchSeq(final_end, &.{
                        .{ .options = &.{family.get}, .idx = idx },
                    })) |get_match| {
                        store_op = family.set;
                        final_end = get_match.end;
                    }
                    // Legacy final-layout relocation maps every source on the
                    // consumed store/drop/optional-get tail to the boundary
                    // after both replacement instructions. Only the post-op's
                    // own marker belongs on the update (qjs:35501-35545).
                    try self.attachSource();
                    try self.appendByte(update_op);
                    try self.putShortCode(layout, opId(store_op), idx);
                    self.absorbSources(final_end);
                    try self.attachSource();
                    position_next.* = final_end;
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.perm3} },
                    .{ .options = &.{.put_field} },
                    .{ .options = &.{.drop} },
                })) |match| {
                    try self.attachSource();
                    const put_position = match.positions[1];
                    try self.appendByte(update_op);
                    try self.emitPutFieldTail(position, put_position, match.end);
                    position_next.* = match.end;
                } else if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.perm4} },
                    .{ .options = &.{.put_array_el} },
                    .{ .options = &.{.drop} },
                })) |match| {
                    try self.attachSource();
                    try self.appendByte(update_op);
                    try self.appendByte(op.put_array_el);
                    self.absorbSources(match.end);
                    try self.attachSource();
                    position_next.* = match.end;
                } else {
                    try self.copyDefault(layout, position, instruction);
                }
            },

            // qjs:35546-35586.
            .typeof => {
                if (try self.matchSeq(position_next.*, &.{
                    .{ .options = &.{.push_atom_value} },
                    .{ .options = &.{ .strict_eq, .strict_neq, .eq, .neq } },
                })) |compare_match| {
                    const atom_id = try readU32At(
                        self.code,
                        compare_match.positions[0],
                        operand_off.atom,
                    );
                    const test_op: ?u8 = if (atom_id == core.atom.ids.undefined_.raw())
                        opcode.ext0_sub.typeof_is_undefined
                    else if (atom_id == core.atom.ids.type_function.raw())
                        opcode.ext0_sub.typeof_is_function
                    else
                        null;
                    if (test_op) |selected_test| {
                        const compare_form = (try decodeInstruction(self.code, compare_match.positions[1])).form;
                        if (compare_form == .strict_eq or compare_form == .eq) {
                            // Legacy old-PC relocation places the marker on
                            // push_atom_value after the one-byte replacement,
                            // while the later compare marker maps backwards
                            // and is not published. Preserve that ordering
                            // explicitly in the identity-coordinate stream.
                            const deferred = try self.emitTypeofTest(
                                position,
                                compare_match.positions[1],
                                compare_match.end,
                                selected_test,
                            );
                            position_next.* = compare_match.end;
                            try self.publishDeferred(deferred);
                            return;
                        }
                        if (try self.matchOne(compare_match.end, .if_false)) |branch_match| {
                            const deferred = try self.emitTypeofTest(
                                position,
                                compare_match.positions[1],
                                branch_match.end,
                                selected_test,
                            );
                            const label_index = try self.findFoldedBranchTarget(
                                try readU32At(
                                    self.code,
                                    branch_match.positions[0],
                                    operand_off.jump_label,
                                ),
                            );
                            position_next.* = try self.emitHasLabel(
                                layout,
                                position,
                                branch_match.end,
                                op.if_true,
                                label_index,
                            );
                            try self.publishDeferred(deferred);
                            return;
                        }
                    }
                }
                try self.copyDefault(layout, position, instruction);
            },

            .for_of_start, .for_await_of_start, .nip_catch => {
                self.needs_catch_positions = true;
                try self.copyDefault(layout, position, instruction);
            },

            // qjs:35587-35592.
            else => try self.copyDefault(layout, position, instruction),
        }
    }

    /// qjs:35599-35673 bounded jump relaxation.
    /// Shrink each wide jump whose displacement fits a narrower form, in
    /// jump order, each decision seeing the bytes earlier ones removed (so
    /// the result matches QuickJS's one-jump-at-a-time relaxation). One pass
    /// decides against addresses adjusted by a prefix sum of the removals,
    /// then the stream, labels, jumps and sources are compacted once.
    fn relaxJumps(self: *Resolver) Error!void {
        const jumps = self.jump_slots[0..self.jump_count];
        var has_wide_jump = false;
        for (jumps) |jump| {
            if (jump.label >= self.product.label_len or self.addr[jump.label] == labels.unbound)
                return error.InvalidBytecode;
            switch (jump.op) {
                op.goto16, op.if_false, op.if_true, op.goto => has_wide_jump = true,
                else => {},
            }
        }
        if (has_wide_jump) try self.relaxWideJumps(jumps);
    }

    // Binds are already in input order. Every live bind was assigned the
    // output cursor during the forward walk, so their output offsets are
    // ordered as well. Rebase each address once when the sweep reaches it.
    fn rebaseLabelsThrough(self: *Resolver, cursor: *usize, end: u32, removed: u32) void {
        while (cursor.* < self.binds.len) : (cursor.* += 1) {
            const addr = &self.addr[self.binds[cursor.*].label_index];
            if (addr.* == labels.unbound) continue;
            if (addr.* > end) break;
            addr.* -= removed;
        }
    }

    noinline fn relaxWideJumps(self: *Resolver, jumps: []JumpSlot) Error!void {
        var bind_cursor: usize = 0;
        var removed_total: u32 = 0;
        var previous_pos: u32 = 0;
        for (jumps) |*jump| {
            // Both the label and source cursors follow the jump table in
            // emission order, including jumps whose width is already final.
            if (jump.pos > self.output_len or jump.pos < previous_pos) return error.InvalidBytecode;
            previous_pos = jump.pos;
            var delta: u32 = 3;
            switch (jump.op) {
                op.goto16 => delta = 1,
                op.if_false, op.if_true, op.goto => {},
                else => continue,
            }
            self.rebaseLabelsThrough(&bind_cursor, jump.pos, removed_total);
            // Earlier targets have already been rebased. Forward targets
            // still use their original offsets and cross every prior gap.
            const target = self.addr[jump.label];
            const adjusted_target = if (target > jump.pos) target - removed_total else target;
            const diff = @as(i64, adjusted_target) - @as(i64, jump.pos - removed_total);

            var new_size: ?u8 = null;
            var new_op = jump.op;
            if (diff >= -128 and diff <= 127 + @as(i64, delta)) {
                new_size = 1;
                // goto16 is itself a rung of the goto family; its narrow
                // selection is the same goto8 the wide form's is.
                new_op = if (jump.op == op.goto16)
                    opId(opcode.decode.selectJumpForm(.goto, .narrow) orelse
                        return error.InvalidBytecode)
                else
                    try shortJumpOp(jump.op);
            } else if (jump.op == op.goto and
                diff >= std.math.minInt(i16) and diff <= std.math.maxInt(i16))
            {
                new_size = 2;
                delta = 2;
                new_op = opId(opcode.decode.selectJumpForm(.goto, .medium) orelse
                    return error.InvalidBytecode);
            }

            const compact_size = new_size orelse continue;
            if (jump.pos == 0) return error.InvalidBytecode;
            const removed_end = std.math.add(u32, jump.pos, @as(u32, compact_size) + delta) catch
                return error.InvalidBytecode;
            if (removed_end > self.output_len) return error.InvalidBytecode;
            self.output[jump.pos - 1] = new_op;
            // Jump shortening is when `if_false8` first exists. Fold lt→
            // cmp_if_false8 here instead of rescanning the whole stream.
            // The emission cursor and all bound labels advance monotonically.
            // lastIsFusableCompare already excluded a label at this branch.
            if (new_op == op.if_false8 and jump.follows_fusable_compare) {
                const a_pc = jump.pos - 2;
                if (self.output[a_pc] == op.lt)
                    self.output[a_pc] = op.cmp_if_false8
                else if (self.output[a_pc] == op.eq)
                    self.output[a_pc] = op.eq_if_false8;
            }
            jump.op = new_op;
            jump.size = compact_size;
            removed_total += delta;
            jump.removed = @intCast(delta);
        }
        if (removed_total == 0) return;
        self.rebaseLabelsThrough(&bind_cursor, self.output_len, removed_total);

        var write: usize = 0;
        var read: usize = 0;
        var removed: u32 = 0;
        var source_index: usize = 0;
        for (jumps) |*jump| {
            while (source_index < self.output_source_len) : (source_index += 1) {
                const source = &self.output_sources[source_index];
                if (source.pc > jump.pos) break;
                source.pc -= removed;
            }
            const original_pos = jump.pos;
            jump.pos -= removed;
            if (jump.removed == 0) continue;
            const gap_start = original_pos + jump.size;
            std.mem.copyForwards(u8, self.output[write..][0 .. gap_start - read], self.output[read..gap_start]);
            write += gap_start - read;
            read = gap_start + jump.removed;
            removed += jump.removed;
        }
        for (self.output_sources[source_index..self.output_source_len]) |*source| source.pc -= removed;
        std.mem.copyForwards(u8, self.output[write..][0 .. self.output_len - read], self.output[read..self.output_len]);
        self.output_len -= removed_total;

        for (jumps) |jump| {
            const diff = @as(i64, self.addr[jump.label]) - @as(i64, jump.pos);
            try self.writeRelative(jump.pos, jump.size, diff);
        }
    }

    fn validateFinalSources(self: *const Resolver) Error!void {
        var previous_pc: u32 = 0;
        for (self.output_sources[0..self.output_source_len], 0..) |source, index| {
            if (source.pc >= self.output_len or
                (index != 0 and source.pc < previous_pc))
            {
                return error.InvalidBytecode;
            }
            previous_pc = source.pc;
        }
    }

    fn installSourceLocsNoFail(
        self: *Resolver,
        owned: []SourceLocSlot,
        owned_capacity: usize,
    ) void {
        std.debug.assert(owned.len <= owned_capacity);
        std.debug.assert(owned_capacity != 0 or owned.len == 0);
        const old = self.function.source_loc_slots;
        const old_capacity = self.function.source_loc_capacity;
        self.function.source_loc_slots = owned;
        self.function.source_loc_capacity = owned_capacity;
        if (old_capacity != 0)
            self.memory.free(old.ptr[0..old_capacity]);
    }

    /// Sole ownership-transfer point for the growable final outputs. Every
    /// operation is allocation-free and infallible, so no observable
    /// half-install can escape by construction.
    fn commit(self: *Resolver) void {
        self.function.has_catch_positions = self.needs_catch_positions;
        self.function.linear_control_flow = self.product.label_len == 0 and !self.needs_catch_positions;
        self.function.prop_site_count = self.propSiteCount();
        const owned_code = self.output[0..self.output_len];
        const owned_code_capacity = self.output_capacity;
        self.output = &.{};
        self.output_capacity = 0;
        self.output_len = 0;
        self.function.installCodeWithCapacity(owned_code, owned_code_capacity);

        const owned_atoms = self.output_atoms[0..self.output_atom_len];
        const owned_atom_capacity = self.output_atom_capacity;
        self.output_atoms = &.{};
        self.output_atom_capacity = 0;
        self.output_atom_len = 0;
        self.function.installAtomOperandsWithCapacity(owned_atoms, owned_atom_capacity);

        const owned_sources = self.output_sources[0..self.output_source_len];
        const owned_source_capacity = self.output_source_capacity;
        self.output_sources = &.{};
        self.output_source_capacity = 0;
        self.output_source_len = 0;
        self.installSourceLocsNoFail(owned_sources, owned_source_capacity);
    }
};

/// Final emission over the S3 product. product label-slot ref_counts and
/// first_reloc heads are mutated in place qjs-style. All fallible output work
/// finishes before the Bytecode's single allocation-free ownership-transfer
/// commit point.
pub fn run(
    comptime layout: LayoutMode,
    function: *bytecode.Bytecode,
    fd: ?*const bytecode.function_def.FunctionDef,
    product: *resolve_variables.ResolvedProduct,
) Error!void {
    if (product.memory.ptr != function.allocator.ptr or function.atoms != product.atoms)
        return error.InvalidBytecode;
    if (fd) |function_def| {
        if (product.memory.ptr != function_def.pipelineAllocator().ptr or function_def.atoms != product.atoms)
            return error.InvalidBytecode;
    }
    try validateProductMetadata(product);

    var resolver: Resolver = .{
        .function = function,
        .fd = fd,
        .product = product,
        .memory = product.memory,
        .code = product.code[0..product.code_len],
        .input_atoms = product.atom_operands[0..product.atom_len],
        .input_sources = product.source_slots[0..product.source_len],
    };
    defer resolver.deinit();
    try resolver.initScratch(layout);
    try resolver.walk(layout);
    try resolver.releaseConsumedProduct();
    if (layout == .short) try resolver.relaxJumps();
    // The packed FunctionBytecode choke point immediately validates final
    // code, atom-owner sequence, and var-ref bounds in one fused walk.
    // Source slots are consumed before that point, so retain their proof
    // here while avoiding a duplicate code traversal.
    try resolver.validateFinalSources();
    resolver.commit();
    if (fd) |def| {
        function.flags.materializes_arguments_object = def.arguments_var_idx != null and
            (!scalar_arguments_length or resolver.arguments_length_reads.items.len == 0);
    }
    std.debug.assert(resolver.output_capacity == 0 and
        resolver.output_atom_capacity == 0 and resolver.output_source_capacity == 0);
}

const ResolveLabelsTestHarness = struct {
    rt: *core.JSRuntime,
    name_atom: core.atom.Atom,
    function: bytecode.Bytecode,
    fd: bytecode.function_def.FunctionDef,

    fn init(harness: *ResolveLabelsTestHarness, allocator: std.mem.Allocator) !void {
        harness.rt = try core.JSRuntime.create(allocator, .{});
        errdefer harness.rt.destroy();
        harness.name_atom = try harness.rt.atoms.internString("qcp1-s4-pass-a");
        harness.function = bytecode.Bytecode.init(
            harness.rt.nativeAllocator(),
            harness.rt.nativeAllocator(),
            harness.rt.atoms,
            harness.name_atom,
        );
        errdefer harness.function.deinit();
        harness.fd = bytecode.function_def.FunctionDef.init(
            harness.rt.nativeAllocator(),
            harness.rt.nativeAllocator(),
            harness.rt.atoms,
            harness.name_atom,
        );
        errdefer harness.fd.deinit(harness.rt);
        const input_builder = try harness.rt.nativeAllocator().create(builder.Builder);
        input_builder.* = builder.Builder.init(harness.rt.nativeAllocator(), harness.rt.atoms);
        harness.fd.builder = input_builder;
    }

    fn deinit(harness: *ResolveLabelsTestHarness) void {
        harness.fd.deinit(harness.rt);
        harness.function.deinit();
        harness.rt.destroy();
    }

    fn input(harness: *ResolveLabelsTestHarness) *builder.Builder {
        return harness.fd.builder.?;
    }

    fn resolve(harness: *ResolveLabelsTestHarness) !resolve_variables.ResolvedProduct {
        return resolve_variables.run(&harness.function, &harness.fd);
    }
};

test "compiler.fuse: compact lookup preserves every declared pair and absent starter" {
    for (fusion_rows, 0..) |rule, id| {
        const index = fusion_lookup.index[id];
        const row = &fusion_lookup.rows[index];
        if (rule) |expected| {
            try std.testing.expect(index != 0);
            try std.testing.expectEqual(expected.sz, row.sz);
            try std.testing.expectEqualSlices(Fusion, expected.fusions, row.pairs[0..row.count]);
        } else {
            try std.testing.expectEqual(@as(u8, 0), index);
            try std.testing.expectEqual(@as(u8, 0), row.count);
        }
    }
}

test "compiler.resolve_labels: interleaved forward chains restore jump targets at bind" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    var slots = [_]labels.LabelSlot{ .{}, .{} };
    var product: resolve_variables.ResolvedProduct = .{
        .memory = harness.rt.nativeAllocator(),
        .atoms = harness.rt.atoms,
        .label_slots = &slots,
        .label_len = slots.len,
    };
    var jumps = [_]JumpSlot{
        .{ .op = op.if_false8, .size = 1, .pos = 1, .label = 1 },
        .{ .op = op.goto16, .size = 2, .pos = 3, .label = 0 },
        .{ .op = op.goto, .size = 4, .pos = 6, .label = 1 },
    };
    var binds = [_]temp_stream.BindEntry{
        .{ .input_offset = 14, .label_index = 0 },
        .{ .input_offset = 17, .label_index = 1 },
    };
    var addresses: [2]u32 = @splat(labels.unbound);
    var output: [12]u8 = @splat(0);
    var resolver: Resolver = .{
        .function = &harness.function,
        .fd = null,
        .product = &product,
        .memory = std.testing.failing_allocator,
        .code = &.{},
        .input_atoms = &.{},
        .input_sources = &.{},
        .addr = &addresses,
        .binds = &binds,
        .jump_slots = &jumps,
        .jump_count = jumps.len,
        .output = &output,
        .output_len = 10,
    };
    for (&jumps, 0..) |jump, i| resolver.linkForwardJump(jump.label, @intCast(i));
    resolver.refreshBindFrontier();
    try resolver.processBindsAt(14);
    resolver.output_len = 12;
    try resolver.processBindsAt(17);
    try std.testing.expectEqualSlices(u32, &.{ 10, 12 }, &addresses);
    try std.testing.expectEqualSlices(u8, &.{ 0, 11, 0, 7, 0, 0, 6, 0, 0, 0, 0, 0 }, &output);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 1 }, &.{ jumps[0].label, jumps[1].label, jumps[2].label });
    for (slots) |slot| try std.testing.expectEqual(labels.no_reloc, slot.first_reloc);
}

test "compiler.resolve_labels: jump shortening rebases aliases, backward targets and sources without allocation" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    var product: resolve_variables.ResolvedProduct = .{
        .memory = harness.rt.nativeAllocator(),
        .atoms = harness.rt.atoms,
        .label_len = 6,
    };
    var addresses = [_]u32{ 27, 0, 1, 6, 27, labels.unbound };
    var binds = [_]temp_stream.BindEntry{
        .{ .input_offset = 0, .label_index = 1 },
        .{ .input_offset = 1, .label_index = 2 },
        .{ .input_offset = 5, .label_index = 5, .dead_skipped = true },
        .{ .input_offset = 6, .label_index = 3 },
        .{ .input_offset = 27, .label_index = 0 },
        .{ .input_offset = 27, .label_index = 4 },
    };
    var jumps = [_]JumpSlot{
        .{ .op = op.if_false, .size = 4, .pos = 2, .label = 0 },
        .{ .op = op.if_false, .size = 4, .pos = 8, .label = 1, .follows_fusable_compare = true },
        .{ .op = op.goto16, .size = 2, .pos = 13, .label = 4 },
        .{ .op = op.if_true, .size = 4, .pos = 16, .label = 3 },
        .{ .op = op.if_false, .size = 4, .pos = 21, .label = 4 },
    };
    var output = [_]u8{
        op.lt,      op.if_false, 0, 0, 0, 0,           op.eq, op.if_false, 0, 0, 0,         0,               op.goto16, 0, 0,
        op.if_true, 0,           0, 0, 0, op.if_false, 0,     0,           0, 0, op.object, op.return_undef,
    };
    var sources = [_]SourceLocSlot{
        .{ .pc = 0, .line_num = 1, .col_num = 1 },
        .{ .pc = 6, .line_num = 2, .col_num = 1 },
        .{ .pc = 25, .line_num = 3, .col_num = 1 },
        .{ .pc = 25, .line_num = 3, .col_num = 2 },
    };
    var resolver: Resolver = .{
        .function = &harness.function,
        .fd = null,
        .product = &product,
        .memory = std.testing.failing_allocator,
        .code = &.{},
        .input_atoms = &.{},
        .input_sources = &.{},
        .addr = &addresses,
        .binds = &binds,
        .jump_slots = &jumps,
        .jump_count = jumps.len,
        .output = &output,
        .output_len = output.len,
        .output_sources = &sources,
        .output_source_len = sources.len,
    };
    try resolver.relaxJumps();
    try std.testing.expectEqualSlices(u8, &.{
        op.lt,       op.if_false8, 12,           op.eq_if_false8, op.if_false8, 0xfb,            op.goto8, 7,
        op.if_true8, 0xfa,         op.if_false8, 3,               op.object,    op.return_undef,
    }, output[0..resolver.output_len]);
    try std.testing.expectEqualSlices(u32, &.{ 14, 0, 1, 3, 14, labels.unbound }, &addresses);
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 12, 12 }, &.{ sources[0].pc, sources[1].pc, sources[2].pc, sources[3].pc });
}

test "compiler.resolve_labels: finished jump widths need no relaxation storage" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    var product: resolve_variables.ResolvedProduct = .{
        .memory = harness.rt.nativeAllocator(),
        .atoms = harness.rt.atoms,
        .label_len = 1,
    };
    var addresses = [_]u32{0};
    var jumps = [_]JumpSlot{.{ .op = op.goto8, .size = 1, .pos = 1, .label = 0 }};
    var resolver: Resolver = .{
        .function = &harness.function,
        .fd = null,
        .product = &product,
        .memory = std.testing.failing_allocator,
        .code = &.{},
        .input_atoms = &.{},
        .input_sources = &.{},
        .addr = &addresses,
        .jump_slots = &jumps,
        .output_len = 2,
    };
    try resolver.relaxJumps();
    resolver.jump_count = 1;
    try resolver.relaxJumps();
    addresses[0] = labels.unbound;
    try std.testing.expectError(error.InvalidBytecode, resolver.relaxJumps());
}

test "compiler.resolve_labels: pending source range survives failed reservation" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    var product: resolve_variables.ResolvedProduct = .{
        .memory = harness.rt.nativeAllocator(),
        .atoms = harness.rt.atoms,
    };
    const sources = [_]builder.SourceSlot{
        .{ .temp_offset = 0, .line = 2, .col = 3 },
        .{ .temp_offset = 1, .line = 4, .col = 5 },
    };
    var resolver: Resolver = .{
        .function = &harness.function,
        .fd = null,
        .product = &product,
        .memory = std.testing.failing_allocator,
        .code = &.{},
        .input_atoms = &.{},
        .input_sources = &sources,
        .source_cursor = sources.len,
        .output_len = 7,
    };
    try std.testing.expectError(error.OutOfMemory, resolver.attachSource());
    try std.testing.expectEqual(0, resolver.output_source_len);
    try std.testing.expectEqual(0, resolver.source_attach_cursor);

    var slots: [sources.len]SourceLocSlot = undefined;
    resolver.output_sources = &slots;
    resolver.output_source_capacity = slots.len;
    try resolver.attachSource();
    try resolver.attachSource();
    try std.testing.expectEqual(sources.len, resolver.source_attach_cursor);
    try std.testing.expectEqual(slots.len, resolver.output_source_len);
    try std.testing.expectEqualDeep([_]SourceLocSlot{
        .{ .pc = 7, .line_num = 2, .col_num = 3 },
        .{ .pc = 7, .line_num = 4, .col_num = 5 },
    }, slots);
}

test "compiler.resolve_labels: straight-line slot shortening and source dedupe" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.addSourceMarker(10, 2);
    try input.emitOpU16(op.get_loc, 0);
    try input.addSourceMarker(10, 2);
    try input.emitOpU16(op.get_loc, 3);
    try input.addSourceMarker(20, 4);
    try input.emitOpU16(op.get_loc, 4);
    try input.emitOpU16(op.get_loc, 255);
    try input.emitOpU16(op.get_loc, 256);
    try input.emitOpU16(op.set_loc, 0);
    try input.emitOpU16(op.set_loc, 3);
    try input.emitOpU16(op.set_loc, 4);
    try input.emitOpU16(op.set_loc, 255);
    try input.emitOpU16(op.set_loc, 256);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    const expected = [_]u8{
        op.get_loc0,
        op.get_loc3,
        op.get_loc8,
        4,
        op.get_loc8,
        255,
        op.get_loc,
        0,
        1,
        op.set_loc0,
        op.set_loc3,
        op.set_loc8,
        4,
        op.set_loc8,
        255,
        op.set_loc,
        0,
        1,
    };
    try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    try std.testing.expectEqual(@as(usize, 2), harness.function.source_loc_slots.len);
    try std.testing.expectEqualDeep(
        SourceLocSlot{ .pc = 0, .line_num = 10, .col_num = 2 },
        harness.function.source_loc_slots[0],
    );
    try std.testing.expectEqualDeep(
        SourceLocSlot{ .pc = 2, .line_num = 20, .col_num = 4 },
        harness.function.source_loc_slots[1],
    );
}

test "compiler.resolve_labels: plain layout keeps slot families wide" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.emitOpU16(op.get_loc, 0);
    try input.emitOpU16(op.get_loc, 3);
    try input.emitOpU16(op.get_loc, 4);
    try input.emitOpU16(op.get_loc, 255);
    try input.emitOpU16(op.get_loc, 256);
    try input.emitOpU16(op.set_loc, 0);
    try input.emitOpU16(op.set_loc, 3);
    try input.emitOpU16(op.set_loc, 4);
    try input.emitOpU16(op.set_loc, 255);
    try input.emitOpU16(op.set_loc, 256);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.plain, &harness.function, null, &product);

    try std.testing.expectEqualSlices(
        u8,
        &.{
            op.get_loc, 0,   0,
            op.get_loc, 3,   0,
            op.get_loc, 4,   0,
            op.get_loc, 255, 0,
            op.get_loc, 0,   1,
            op.set_loc, 0,   0,
            op.set_loc, 3,   0,
            op.set_loc, 4,   0,
            op.set_loc, 255, 0,
            op.set_loc, 0,   1,
        },
        harness.function.code,
    );
}

test "compiler.resolve_labels: put-get fold preserves both source transitions" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.addSourceMarker(10, 2);
    try input.emitOpU16(op.put_loc, 0);
    try input.addSourceMarker(20, 4);
    try input.emitOpU16(op.get_loc, 0);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    try std.testing.expectEqualSlices(u8, &.{ op.set_loc0, op.@"return" }, harness.function.code);
    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 2 },
            .{ .pc = 0, .line_num = 20, .col_num = 4 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: dup put drop get delays getter source" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.addSourceMarker(10, 2);
    try input.emitOp(op.dup);
    try input.addSourceMarker(20, 4);
    try input.emitOpU16(op.put_loc, 0);
    try input.addSourceMarker(30, 6);
    try input.emitOp(op.drop);
    try input.addSourceMarker(40, 8);
    try input.emitOpU16(op.get_loc, 0);
    try input.emitOp(op.push_true);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    try std.testing.expectEqualSlices(
        u8,
        &.{ op.set_loc0, op.push_true },
        harness.function.code,
    );
    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 2 },
            .{ .pc = 0, .line_num = 20, .col_num = 4 },
            .{ .pc = 0, .line_num = 30, .col_num = 6 },
            .{ .pc = 1, .line_num = 40, .col_num = 8 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: discarded field store delays tail sources" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const field = try harness.rt.atoms.internString("qcp1-s4-field-store");
    try input.addSourceMarker(10, 2);
    try input.emitOp(op.insert2);
    try input.addSourceMarker(20, 4);
    try input.emitAtomOpOwned(op.put_field, field);
    try input.addSourceMarker(30, 6);
    try input.emitOp(op.drop);
    try input.addSourceMarker(40, 8);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    // W1: `put_field` is `atom_cache_u8`; site 0 is the only property site.
    var expected = [_]u8{ op.put_field, 0, 0, 0, 0, 0, op.object };
    std.mem.writeInt(u32, expected[1..5], field.raw(), .little);
    try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 2 },
            .{ .pc = 6, .line_num = 20, .col_num = 4 },
            .{ .pc = 6, .line_num = 30, .col_num = 6 },
            .{ .pc = 6, .line_num = 40, .col_num = 8 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: typeof string fold preserves legacy source relocation order" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.addSourceMarker(10, 2);
    try input.emitOp(op.typeof);
    try input.addSourceMarker(20, 4);
    try input.emitAtomOpOwned(
        op.push_atom_value,
        core.atom.ids.undefined_,
    );
    try input.addSourceMarker(30, 6);
    try input.emitOp(op.strict_eq);
    try input.addSourceMarker(40, 8);
    try input.emitOp(op.push_false);
    try input.addSourceMarker(50, 10);
    try input.emitOp(op.strict_eq);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    try std.testing.expectEqualSlices(
        u8,
        &.{ op.ext0, opcode.ext0_sub.typeof_is_undefined, op.push_false, op.strict_eq, op.@"return" },
        harness.function.code,
    );
    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 2 },
            .{ .pc = 2, .line_num = 20, .col_num = 4 },
            .{ .pc = 2, .line_num = 40, .col_num = 8 },
            .{ .pc = 3, .line_num = 50, .col_num = 10 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: typeof branch keeps equal next-op source" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const else_path = try input.newLabel();
    const done = try input.newLabel();
    try input.addSourceMarker(10, 2);
    try input.emitOp(op.typeof);
    try input.addSourceMarker(20, 4);
    try input.emitAtomOpOwned(
        op.push_atom_value,
        core.atom.ids.undefined_,
    );
    try input.addSourceMarker(30, 6);
    try input.emitOp(op.strict_neq);
    try input.addSourceMarker(40, 8);
    try input.emitJump(op.if_false, else_path);
    // The parser can emit this same coordinate again for the first operand
    // after `?`; Stage 3 must retain it even though the branch marker matches.
    try input.addSourceMarker(40, 8);
    try input.emitOp(op.object);
    try input.emitJump(op.goto, done);
    try input.bindLabel(else_path);
    try input.emitOp(op.null);
    try input.bindLabel(done);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 2 },
            .{ .pc = 4, .line_num = 20, .col_num = 4 },
            .{ .pc = 4, .line_num = 40, .col_num = 8 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: backward goto selects exact i8 and i16 encodings" {
    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const loop = try input.newLabel();
        try input.bindLabel(loop);
        try input.emitOp(op.undefined);
        try input.emitJump(op.goto, loop);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        try std.testing.expectEqualSlices(
            u8,
            &.{ op.undefined, op.goto8, 0xfe },
            harness.function.code,
        );
    }

    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const loop = try input.newLabel();
        try input.bindLabel(loop);
        var filler: usize = 0;
        while (filler < 130) : (filler += 1)
            try input.emitOp(op.undefined);
        try input.emitJump(op.goto, loop);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        var expected: [133]u8 = @splat(op.undefined);
        expected[130] = op.goto16;
        expected[131] = 0x7d;
        expected[132] = 0xff;
        try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    }
}

test "compiler.resolve_labels: plain layout keeps backward goto wide" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();
    const loop = try input.newLabel();
    try input.bindLabel(loop);
    try input.emitOp(op.undefined);
    try input.emitJump(op.goto, loop);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.plain, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.undefined, op.goto, 0xfe, 0xff, 0xff, 0xff },
        harness.function.code,
    );
}

test "compiler.resolve_labels: forward goto uses a one-byte relocation" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const body = try input.newLabel();
    const target = try input.newLabel();
    try input.emitJump(op.goto, target);
    try input.bindLabel(body);
    try input.emitOp(op.object);
    try input.bindLabel(target);
    try input.emitJump(op.if_false, body);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.goto8, 2, op.object, op.if_false8, 0xfe, op.object },
        harness.function.code,
    );
}

test "compiler.resolve_labels: goto16 relaxes after body shortening and moves sources" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const body = try input.newLabel();
    const target = try input.newLabel();
    try input.addSourceMarker(10, 1);
    try input.emitJump(op.goto, target);
    try input.bindLabel(body);
    var index: usize = 0;
    while (index < 30) : (index += 1)
        try input.emitOpU32(op.push_i32, 1);
    try input.bindLabel(target);
    try input.addSourceMarker(30, 3);
    try input.emitJump(op.if_false, body);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    var expected: [35]u8 = undefined;
    expected[0] = op.goto8;
    expected[1] = 31;
    @memset(expected[2..32], op.push_1);
    expected[32] = op.if_false8;
    expected[33] = 0xe1;
    expected[34] = op.object;
    try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    try std.testing.expectEqual(@as(usize, 2), harness.function.source_loc_slots.len);
    try std.testing.expectEqual(@as(u32, 0), harness.function.source_loc_slots[0].pc);
    try std.testing.expectEqual(@as(u32, 32), harness.function.source_loc_slots[1].pc);
    try std.testing.expectEqual(@as(i32, 30), harness.function.source_loc_slots[1].line_num);
}

test "compiler.resolve_labels: next conditional drops and adjacent goto inverts" {
    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const next = try input.newLabel();
        try input.emitJump(op.if_false, next);
        try input.bindLabel(next);
        try input.emitOp(op.object);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        try std.testing.expectEqualSlices(
            u8,
            &.{ op.drop, op.object },
            harness.function.code,
        );
        try std.testing.expectEqual(@as(u32, 0), product.label_slots[next.index()].ref_count);
    }

    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const false_path = try input.newLabel();
        const done = try input.newLabel();
        try input.emitJump(op.if_false, false_path);
        try input.emitJump(op.goto, done);
        try input.bindLabel(false_path);
        try input.emitOp(op.undefined);
        try input.bindLabel(done);
        try input.emitOp(op.object);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        try std.testing.expectEqualSlices(
            u8,
            &.{ op.if_true8, 2, op.undefined, op.object },
            harness.function.code,
        );
        try std.testing.expectEqual(
            @as(u32, 0),
            product.label_slots[false_path.index()].ref_count,
        );
    }
}

test "compiler.resolve_labels: unreferenced compact bind does not block drop return fold" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const transparent = try input.newLabel();
    try input.emitOp(op.drop);
    try input.bindLabel(transparent);
    try input.emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(
        @as(u32, 0),
        product.label_slots[transparent.index()].ref_count,
    );
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(u8, &.{op.return_undef}, harness.function.code);
}

test "compiler.resolve_labels: peephole consumes a spanned dead compact bind" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const transparent = try input.newLabel();
    try input.emitOp(op.undefined);
    try input.bindLabel(transparent);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(
        @as(u32, 0),
        product.label_slots[transparent.index()].ref_count,
    );
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(u8, &.{op.return_undef}, harness.function.code);
}

test "compiler.resolve_labels: referenced compact bind blocks drop return fold" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const target = try input.newLabel();
    try input.emitOp(op.object);
    try input.emitJump(op.if_false, target);
    try input.emitOp(op.drop);
    try input.bindLabel(target);
    try input.emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(@as(u32, 1), product.label_slots[target.index()].ref_count);
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.object, op.if_false8, 2, op.drop, op.return_undef },
        harness.function.code,
    );
}

test "compiler.resolve_labels: consumed refcount remains a target barrier" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const target = try input.newLabel();
    try input.emitOp(op.push_false);
    try input.emitJump(op.if_true, target);
    try input.emitOp(op.object);
    try input.emitOp(op.drop);
    try input.bindLabel(target);
    try input.emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(@as(u32, 1), product.label_slots[target.index()].ref_count);
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.object, op.drop, op.return_undef },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[target.index()].ref_count);
}

test "compiler.resolve_labels: goto terminal fold skips live S3 fallthrough edges" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const tail = try input.newLabel();
    const returns = try input.newLabel();
    try input.emitOp(op.push_true);
    try input.emitJump(op.if_true, returns);
    try input.emitJump(op.goto, tail);
    try input.bindLabel(tail);
    try input.emitOp(op.object);
    try input.bindLabel(returns);
    try input.emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(@as(u32, 1), product.label_slots[tail.index()].ref_count);
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{op.return_undef},
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[tail.index()].ref_count);
}

test "compiler.resolve_labels: source after target drop blocks goto terminal fold" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const side = try input.newLabel();
    const target = try input.newLabel();
    try input.emitOp(op.push_true);
    try input.emitJump(op.if_false, side);
    try input.emitOp(op.object);
    try input.emitOp(op.drop);
    try input.emitJump(op.goto, target);
    try input.bindLabel(side);
    try input.emitOp(op.object);
    try input.emitOp(op.drop);
    try input.bindLabel(target);
    try input.emitOp(op.drop);
    try input.addSourceMarker(20, 4);
    try input.emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.object, op.drop, op.goto8, 1, op.return_undef },
        harness.function.code,
    );
}

test "compiler.resolve_labels: folded typeof branch threads through dead goto" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const else_path = try input.newLabel();
    const through = try input.newLabel();
    const final = try input.newLabel();
    try input.emitOp(op.object);
    try input.emitJump(op.if_false, else_path);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.typeof);
    try input.emitAtomOpOwned(
        op.push_atom_value,
        core.atom.ids.undefined_,
    );
    try input.emitOp(op.neq);
    try input.emitJump(op.if_false, through);
    try input.emitOp(op.object);
    try input.emitOp(op.@"return");
    try input.bindLabel(through);
    try input.emitJump(op.goto, final);
    try input.bindLabel(else_path);
    try input.emitOp(op.null);
    try input.emitOp(op.@"return");
    try input.bindLabel(final);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{
            op.object,
            op.if_false8,
            8,
            op.get_arg0,
            op.ext0,
            opcode.ext0_sub.typeof_is_undefined,
            op.if_true8,
            5,
            op.object,
            op.@"return",
            op.null,
            op.@"return",
            op.get_arg0,
            op.@"return",
        },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[through.index()].ref_count);
    try std.testing.expectEqual(@as(usize, 0), harness.function.atom_operands.len);
}

test "compiler.resolve_labels: folded nullish branches thread through dead goto" {
    const cases = [_]struct { literal: u8, test_bytes: []const u8 }{
        .{ .literal = op.null, .test_bytes = &.{op.is_null} },
        .{ .literal = op.undefined, .test_bytes = &.{ op.ext0, opcode.ext0_sub.is_undefined } },
    };

    for (cases) |case| {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();

        const else_path = try input.newLabel();
        const through = try input.newLabel();
        const final = try input.newLabel();
        try input.emitOp(op.object);
        try input.emitJump(op.if_false, else_path);
        try input.emitOpU16(op.get_arg, 0);
        try input.emitOp(case.literal);
        try input.emitOp(op.strict_neq);
        try input.emitJump(op.if_false, through);
        try input.emitOp(op.object);
        try input.emitOp(op.@"return");
        try input.bindLabel(through);
        try input.emitJump(op.goto, final);
        try input.bindLabel(else_path);
        try input.emitOp(op.null);
        try input.emitOp(op.@"return");
        try input.bindLabel(final);
        try input.emitOpU16(op.get_arg, 0);
        try input.emitOp(op.@"return");

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        const extra: u8 = @intCast(case.test_bytes.len - 1);
        const expected = try std.testing.allocator.alloc(u8, 12 + case.test_bytes.len);
        defer std.testing.allocator.free(expected);
        expected[0] = op.object;
        expected[1] = op.if_false8;
        expected[2] = 7 + extra;
        expected[3] = op.get_arg0;
        @memcpy(expected[4..][0..case.test_bytes.len], case.test_bytes);
        const i = 4 + case.test_bytes.len;
        expected[i] = op.if_true8;
        expected[i + 1] = 5;
        expected[i + 2] = op.object;
        expected[i + 3] = op.@"return";
        expected[i + 4] = op.null;
        expected[i + 5] = op.@"return";
        expected[i + 6] = op.get_arg0;
        expected[i + 7] = op.@"return";
        try std.testing.expectEqualSlices(u8, expected, harness.function.code);
        try std.testing.expectEqual(@as(u32, 0), product.label_slots[through.index()].ref_count);
    }
}

test "compiler.resolve_labels: logical negation inverts conditional branches within a block" {
    for ([_]u8{ op.if_true, op.if_false }) |branch| {
        for ([_]enum { ordinary, merge, generator }{ .ordinary, .merge, .generator }) |context| {
            var harness: ResolveLabelsTestHarness = undefined;
            try harness.init(std.testing.allocator);
            defer harness.deinit();
            const input = harness.input();
            const target = try input.newLabel();
            try input.emitOpU16(op.get_arg, 0);
            if (context == .generator) try input.emitOp(op.yield);
            try input.emitOp(op.lnot);
            if (context == .merge) try input.bindLabelMatchBarrier(try input.newLabel());
            try input.emitJump(branch, target);
            try input.emitOpU16(op.get_arg, 1);
            try input.emitOp(op.@"return");
            try input.bindLabel(target);
            try input.emitOpU16(op.get_arg, 2);
            try input.emitOp(op.@"return");
            var product = try harness.resolve();
            defer product.deinitUncommitted();
            try run(.short, &harness.function, null, &product);
            const code = harness.function.code;
            const pos: usize = if (context == .generator) 2 else 1;
            const direct = if (branch == op.if_true) op.if_true8 else op.if_false8;
            const inverted = if (branch == op.if_true) op.if_false8 else op.if_true8;
            if (context == .ordinary) {
                try std.testing.expectEqualSlices(u8, &.{ inverted, 3 }, code[pos..][0..2]);
            } else {
                try std.testing.expectEqualSlices(u8, &.{ op.lnot, direct, 3 }, code[pos..][0..3]);
            }
        }
    }
}

test "compiler.resolve_labels: zero-ref parser label blocks nullish branch fold" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const parser_label = try input.newLabel();
    const done = try input.newLabel();
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.null);
    try input.emitOp(op.strict_neq);
    try input.bindLabelMatchBarrier(parser_label);
    try input.emitJump(op.if_false, done);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.@"return");
    try input.bindLabel(done);
    try input.emitOp(op.undefined);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(
        @as(u32, 0),
        product.label_slots[parser_label.index()].ref_count,
    );
    try std.testing.expect(product.label_slots[parser_label.index()].flags.bound);
    try std.testing.expect(product.label_slots[parser_label.index()].flags.match_barrier);

    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.get_arg0, op.null, op.strict_neq, op.if_false8 },
        harness.function.code[0..4],
    );
    try std.testing.expect(std.mem.indexOfScalar(u8, harness.function.code, op.is_null) == null);
}

test "compiler.resolve_labels: ret discards an unreachable tail" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.emitOp(op.ret);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(u8, &.{op.ret}, harness.function.code);
}

test "compiler.resolve_labels: two-hop goto threading targets the final label" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const first = try input.newLabel();
    const final = try input.newLabel();
    try input.emitOp(op.push_true);
    try input.emitJump(op.if_true, first);
    try input.emitOp(op.undefined);
    try input.bindLabel(first);
    try input.emitJump(op.goto, final);
    try input.bindLabel(final);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.goto8, 1, op.object },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[first.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 1), product.label_slots[final.index()].ref_count);
}

test "compiler.resolve_labels: goto over dead switch trampoline becomes fallthrough" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const no_match = try input.newLabel();
    const default_body = try input.newLabel();
    const skip_dispatch = try input.newLabel();
    try input.emitOpU16(op.get_arg, 0);
    try input.emitJump(op.if_false, no_match);
    try input.emitOp(op.object);
    try input.bindLabel(default_body);
    try input.emitOp(op.null);
    try input.emitJump(op.goto, skip_dispatch);
    try input.bindLabel(no_match);
    try input.emitJump(op.goto, default_body);
    try input.bindLabel(skip_dispatch);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.get_arg0, op.if_false8, 2, op.object, op.null, op.get_arg0, op.@"return" },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[no_match.index()].ref_count);
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[skip_dispatch.index()].ref_count);
}

test "compiler.resolve_labels: sourceful constant-false loop keeps legacy goto edge" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const loop_top = try input.newLabel();
    const exit = try input.newLabel();
    try input.bindLabel(loop_top);
    try input.emitOp(op.push_false);
    try input.emitJump(op.if_false, exit);
    try input.addSourceMarker(10, 2);
    try input.emitJump(op.goto, loop_top);
    try input.bindLabel(exit);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.goto8, 1, op.get_arg0, op.@"return" },
        harness.function.code,
    );
}

test "compiler.resolve_labels: variable pass removes forward-only dead tail" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const target = try input.newLabel();
    try input.emitJump(op.goto, target);
    try input.emitOp(op.object);
    try input.emitJump(op.goto, target);
    try input.bindLabel(target);
    try input.emitOpU16(op.get_arg, 0);
    try input.emitOp(op.@"return");

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.get_arg0, op.@"return" },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(u32, 0), product.label_slots[target.index()].ref_count);
}

test "compiler.resolve_labels: boolean constant tests become goto or nothing" {
    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const target = try input.newLabel();
        try input.emitOp(op.push_true);
        try input.emitJump(op.if_true, target);
        try input.emitOp(op.undefined);
        try input.bindLabel(target);
        try input.emitOp(op.object);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        try std.testing.expectEqualSlices(
            u8,
            &.{ op.goto8, 1, op.object },
            harness.function.code,
        );
        try std.testing.expect(!harness.function.linear_control_flow);
        try std.testing.expectEqual(@as(u32, 1), product.label_slots[target.index()].ref_count);
    }

    {
        var harness: ResolveLabelsTestHarness = undefined;
        try harness.init(std.testing.allocator);
        defer harness.deinit();
        const input = harness.input();
        const target = try input.newLabel();
        try input.emitOp(op.push_false);
        try input.emitJump(op.if_true, target);
        try input.bindLabel(target);
        try input.emitOp(op.object);

        var product = try harness.resolve();
        defer product.deinitUncommitted();
        try run(.short, &harness.function, null, &product);
        try std.testing.expectEqualSlices(u8, &.{op.object}, harness.function.code);
        try std.testing.expectEqual(@as(u32, 0), product.label_slots[target.index()].ref_count);
    }
}

test "compiler.resolve_labels: dup put and local update peepholes use short forms" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.emitOp(op.dup);
    try input.emitOpU16(op.put_loc, 0);
    try input.emitOp(op.drop);
    try input.emitOpU16(op.put_loc, 1);
    try input.emitOpU16(op.get_loc, 1);
    try input.emitOpU16(op.get_loc, 2);
    try input.emitOp(op.post_inc);
    try input.emitOpU16(op.put_loc, 2);
    try input.emitOp(op.drop);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.put_loc0, op.set_loc1, op.inc_loc, 2 },
        harness.function.code,
    );
}

test "compiler.resolve_labels: post-update tails publish sources afterward" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const field = try harness.rt.atoms.internString("qcp1-s4-post-field");

    try input.addSourceMarker(10, 1);
    try input.emitOp(op.post_inc);
    try input.addSourceMarker(20, 2);
    try input.emitOpU16(op.put_loc, 0);
    try input.addSourceMarker(30, 3);
    try input.emitOp(op.drop);

    try input.addSourceMarker(40, 4);
    try input.emitOp(op.post_dec);
    try input.addSourceMarker(50, 5);
    try input.emitOp(op.perm3);
    try input.addSourceMarker(60, 6);
    try input.emitAtomOpOwned(op.put_field, field);
    try input.addSourceMarker(70, 7);
    try input.emitOp(op.drop);

    try input.addSourceMarker(80, 8);
    try input.emitOp(op.post_inc);
    try input.addSourceMarker(90, 9);
    try input.emitOp(op.perm4);
    try input.addSourceMarker(100, 10);
    try input.emitOp(op.put_array_el);
    try input.addSourceMarker(110, 11);
    try input.emitOp(op.drop);
    try input.addSourceMarker(120, 12);
    try input.emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);

    // W1: `put_field` carries a trailing `cache_idx` (site 0).
    var expected = [_]u8{
        op.inc,          op.put_loc0,
        op.dec,          op.put_field,
        0,               0,
        0,               0,
        0,               op.inc,
        op.put_array_el, op.object,
    };
    std.mem.writeInt(u32, expected[4..8], field.raw(), .little);
    try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    try std.testing.expectEqualSlices(
        SourceLocSlot,
        &.{
            .{ .pc = 0, .line_num = 10, .col_num = 1 },
            .{ .pc = 2, .line_num = 20, .col_num = 2 },
            .{ .pc = 2, .line_num = 30, .col_num = 3 },
            .{ .pc = 2, .line_num = 40, .col_num = 4 },
            .{ .pc = 9, .line_num = 50, .col_num = 5 },
            .{ .pc = 9, .line_num = 60, .col_num = 6 },
            .{ .pc = 9, .line_num = 70, .col_num = 7 },
            .{ .pc = 9, .line_num = 80, .col_num = 8 },
            .{ .pc = 11, .line_num = 90, .col_num = 9 },
            .{ .pc = 11, .line_num = 100, .col_num = 10 },
            .{ .pc = 11, .line_num = 110, .col_num = 11 },
            .{ .pc = 11, .line_num = 120, .col_num = 12 },
        },
        harness.function.source_loc_slots,
    );
}

test "compiler.resolve_labels: integer negation and short constants are byte exact" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    try input.emitOpU32(op.push_i32, @bitCast(@as(i32, -5)));
    try input.emitOp(op.neg);
    try input.emitOpU32(op.push_i32, 3);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{ op.push_5, op.push_3 },
        harness.function.code,
    );
    try std.testing.expect(harness.function.linear_control_flow);
}

test "compiler.resolve_labels: retained atom prefix reuses its owned backing" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();
    try input.emitAtomOpOwned(op.get_field, core.atom.ids.name);
    try input.emitAtomOpOwned(op.get_field, core.atom.ids.length);
    var product = try harness.resolve();
    defer product.deinitUncommitted();
    const backing = product.atom_operands.ptr;
    const capacity = product.atom_capacity;
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(core.atom.Atom, &.{core.atom.ids.name}, harness.function.atom_operands);
    try std.testing.expectEqual(backing, harness.function.atom_operands.ptr);
    try std.testing.expectEqual(capacity, harness.function.atom_operands_capacity);
    try std.testing.expectEqual(@as(usize, 0), product.atom_capacity);
}

test "compiler.resolve_labels: retained atoms after an omitted field stay in order" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();
    for ([_]core.atom.Atom{ core.atom.ids.name, core.atom.ids.length, core.atom.ids.prototype, core.atom.ids.name }) |key|
        try input.emitAtomOpOwned(op.get_field, key);
    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(core.atom.Atom, &.{ core.atom.ids.name, core.atom.ids.prototype, core.atom.ids.name }, harness.function.atom_operands);
}

test "compiler.resolve_labels: a borrowed atom ledger stays with the caller" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    try harness.input().emitAtomOpOwned(op.get_field, core.atom.ids.name);
    var product = try harness.resolve();
    defer product.deinitUncommitted();
    var borrowed = [_]core.atom.Atom{core.atom.ids.name};
    product.memory.free(product.atom_operands);
    product.atom_operands = &borrowed;
    product.atom_capacity = 0;
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(core.atom.Atom, &borrowed, harness.function.atom_operands);
    try std.testing.expect(harness.function.atom_operands.ptr != borrowed[0..].ptr);
}

test "compiler.resolve_labels: dropped atom and length field balance ownership" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();
    const input = harness.input();

    const named = try harness.rt.atoms.internString("qcp1-s4-dropped");
    try input.emitAtomOpOwned(
        op.push_atom_value,
        named,
    );
    try input.emitOp(op.drop);
    try input.emitAtomOpOwned(
        op.get_field,
        core.atom.ids.length,
    );

    var product = try harness.resolve();
    try run(.short, &harness.function, null, &product);
    try std.testing.expectEqualSlices(u8, &.{op.get_length}, harness.function.code);
    try std.testing.expectEqual(@as(usize, 0), harness.function.atom_operands.len);
    product.deinitUncommitted();
}

test "compiler.resolve_labels: shared with probes resolve operand-relative done label" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();

    const name = try harness.rt.atoms.internString("qcp1-s4-with-probe");
    _ = try harness.fd.appendScope(-1);
    harness.fd.var_object_idx = @intCast(try harness.fd.appendVar(.{
        .var_name = core.atom.ids.var_object,
        .scope_level = 0,
        .scope_next = 0,
        .var_kind = .normal,
    }));
    harness.fd.arg_var_object_idx = @intCast(try harness.fd.appendVar(.{
        .var_name = core.atom.ids.arg_var_object,
        .scope_level = 0,
        .scope_next = 0,
        .var_kind = .normal,
    }));
    _ = try harness.fd.addClosureVar(.{
        .closure_type = .global,
        .is_lexical = false,
        .is_const = false,
        .var_kind = .normal,
        .var_idx = 0,
        .var_name = name,
    });
    try harness.input().emitAtomOpU16Owned(
        op.scope_get_var,
        name,
        0,
    );
    try harness.input().emitOp(op.return_undef);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try std.testing.expectEqual(@as(u32, 2), product.jump_size);
    try std.testing.expectEqual(op.dyn_env_probe, product.code[3]);
    try std.testing.expectEqual(op.dyn_env_probe, product.code[16]);
    try run(.short, &harness.function, null, &product);

    var expected: [26]u8 = @splat(0);
    expected[0] = op.get_loc0;
    expected[1] = op.dyn_env_probe;
    std.mem.writeInt(u32, expected[2..6], name.raw(), .little);
    std.mem.writeInt(i32, expected[6..10], 19, .little);
    expected[10] = 0;
    expected[11] = op.get_loc1;
    expected[12] = op.dyn_env_probe;
    std.mem.writeInt(u32, expected[13..17], name.raw(), .little);
    std.mem.writeInt(i32, expected[17..21], 8, .little);
    expected[21] = 0;
    expected[22] = op.get_var;
    std.mem.writeInt(u16, expected[23..25], 0, .little);
    expected[25] = op.return_undef;
    try std.testing.expectEqualSlices(u8, &expected, harness.function.code);
    try std.testing.expectEqualSlices(
        core.atom.Atom,
        &.{ name, name },
        harness.function.atom_operands,
    );
}

test "compiler.resolve_labels: strict this and arguments prologue is exact" {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(std.testing.allocator);
    defer harness.deinit();

    _ = try harness.fd.appendScope(-1);
    harness.fd.this_var_idx = @intCast(try harness.fd.addScopeVar(
        core.atom.ids.this_,
        .normal,
        0,
        .{},
    ));
    harness.fd.arguments_var_idx = @intCast(try harness.fd.addScopeVar(
        core.atom.ids.arguments,
        .normal,
        0,
        .{},
    ));
    harness.fd.is_strict_mode = true;
    try harness.input().emitOp(op.object);

    var product = try harness.resolve();
    defer product.deinitUncommitted();
    try run(.short, &harness.function, &harness.fd, &product);
    try std.testing.expectEqualSlices(
        u8,
        &.{
            op.push_this_put_loc0,
            op.put_loc0,
            op.special_object,
            opcode.special_object_subtype.arguments,
            op.put_loc1,
            op.object,
        },
        harness.function.code,
    );
    try std.testing.expectEqual(@as(usize, 0), harness.function.source_loc_slots.len);
}

fn resolveLabelsOomScript(allocator: std.mem.Allocator) !void {
    var harness: ResolveLabelsTestHarness = undefined;
    try harness.init(allocator);
    defer harness.deinit();
    const input = harness.input();

    const name = try harness.rt.atoms.internString("qcp1-s4-oom");
    const body = try input.newLabel();
    const target = try input.newLabel();
    try input.addSourceMarker(10, 1);
    try input.emitJump(op.goto, target);
    try input.bindLabel(body);
    var index: usize = 0;
    while (index < 30) : (index += 1)
        try input.emitOpU32(op.push_i32, 1);
    try input.addSourceMarker(20, 2);
    // get_length omits this atom. Keeping the following field exercises
    // the fallible allocation of a distinct output ledger.
    try input.emitAtomOpOwned(op.get_field, core.atom.ids.length);
    try input.emitAtomOpOwned(op.get_field, name);
    try input.bindLabel(target);
    try input.addSourceMarker(30, 3);
    try input.emitJump(op.if_false, body);
    try input.emitOp(op.object);

    var product = harness.resolve() catch |err| {
        try std.testing.expectEqual(@as(usize, 0), harness.function.code.len);
        return err;
    };
    var product_live = true;
    defer if (product_live) product.deinitUncommitted();

    run(.short, &harness.function, null, &product) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), harness.function.code.len);
        try std.testing.expectEqual(@as(usize, 0), harness.function.atom_operands.len);
        product.deinitUncommitted();
        product_live = false;
        return err;
    };

    try std.testing.expect(harness.function.code.len != 0);
    try std.testing.expectEqualSlices(
        core.atom.Atom,
        &.{name},
        harness.function.atom_operands,
    );
    product.deinitUncommitted();
    product_live = false;
}

test "compiler.resolve_labels: allocation failure sweep is transactional" {
    try resolveLabelsOomScript(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        resolveLabelsOomScript,
        .{},
    );
}
