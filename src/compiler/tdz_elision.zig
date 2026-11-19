//! Temporal-dead-zone check elision over the resolved stream.
//!
//! `resolve_variables` reads and writes every lexical local through the
//! checked forms (`get_loc_check`, `put_loc_check`, `set_loc_check`), as qjs
//! does: each one throws a ReferenceError while the slot still holds the
//! uninitialized marker. Most of those checks can never fire -- the binding
//! was initialized on every path that reaches them -- and the checked forms
//! also keep `resolve_labels` from fusing the access (`inc_loc`, `add_loc`,
//! the short slot forms), which is most of what a `let` loop counter costs
//! over a `var` one.
//!
//! This pass runs a forward "definitely initialized" analysis over the
//! instructions and rewrites a checked access to its plain form when the
//! slot is initialized on every path into it. It only ever removes a check
//! it has proved redundant:
//!
//!   * The function starts with nothing initialized; `set_loc_uninitialized`
//!     clears a slot; an initializing store (`put_loc`, `set_loc`) or any
//!     checked access that completed sets it. Only an unchecked read of a
//!     lexical slot could put the marker itself on the operand stack for a
//!     store to copy; a function containing one is not analyzed.
//!   * Paths meet by intersection. Exception handlers and `finally` bodies
//!     (the targets of `catch` and `gosub`) are entered with nothing
//!     initialized, since a throw can reach them from anywhere.
//!   * Every instruction is also treated as falling through to the next one,
//!     which can only add constraints.
//!   * A stream carrying any label-bearing form other than the five plain
//!     jumps and `dyn_env_probe` is left untouched, as is every instruction
//!     the analysis never reached, and every slot past the 64 it tracks.
//!   * Only functions with a backward jump are analyzed: elsewhere a check
//!     runs once per call and the analysis would cost compile time a large
//!     script never earns back.
//!
//! The rewrite changes opcode bytes only (each plain form has its checked
//! twin's size), so offsets, labels and source markers stay valid.

const std = @import("std");
const bytecode = @import("../bytecode.zig");
const resolve_variables = @import("resolve_variables.zig");
const opcode = bytecode.opcode;
const op = opcode.op;

comptime {
    std.debug.assert(opcode.sizeOf(op.get_loc) == opcode.sizeOf(op.get_loc_check));
    std.debug.assert(opcode.sizeOf(op.put_loc) == opcode.sizeOf(op.put_loc_check));
    std.debug.assert(opcode.sizeOf(op.set_loc) == opcode.sizeOf(op.set_loc_check));
}

const jump_label: u32 = opcode.decode.operandOffsetOf(.goto, 0, u32);
const probe_label: u32 = opcode.decode.operandOffsetOf(.dyn_env_probe, 1, u32);

/// Functions past this many instructions keep their checks: the analysis
/// is linear per iteration, and such bodies are not where loop counters live.
const max_instructions = 1 << 16;

/// Bodies past this many bytes keep their checks too: their loops are rarely
/// the hot ones, and in a large script they are most of the compile time.
const max_code_bytes = 2048;

pub fn run(product: *resolve_variables.ResolvedProduct) void {
    runChecked(product) catch {};
}

fn runChecked(product: *resolve_variables.ResolvedProduct) !void {
    const code = product.code[0..product.code_len];
    // Most functions are small: keep the pass's tables on the stack. Every
    // compiled function runs it, and code-load benchmarks are mostly that.
    var scratch_buffer: [16 * 1024]u8 = undefined;
    var scratch: std.heap.BufferFirstAllocator = .init(&scratch_buffer, product.memory);
    const allocator = scratch.allocator();

    // Only functions with a loop: that is where a removed check repeats and
    // where the plain forms let `resolve_labels` fuse `i++` and friends.
    // The labels already say whether any jump goes backward, so straight-line
    // code -- most of what a large script compiles -- pays nothing more.
    if (code.len > max_code_bytes) return;
    var has_loop = false;
    for (product.label_slots[0..product.label_len]) |slot| {
        if (slot.flags.backward_target) {
            has_loop = true;
            break;
        }
    }
    if (!has_loop) return;

    // One decode walk into compact nodes; bail on anything this pass does
    // not model. Effects and jump targets are resolved once here, so the
    // fixpoint below only shuffles masks.
    var nodes = std.ArrayList(Node).empty;
    defer nodes.deinit(allocator);
    var has_check = false;
    var position: u32 = 0;
    // Slots that hold a lexical binding (checked or uninitialized somewhere)
    // and slots read without a check. A plain store initializes its slot
    // unless its value could be the uninitialized marker, which only an
    // unchecked read of a lexical slot can push; such a function is left
    // alone rather than tracked through the operand stack.
    var lexical_slots: u64 = 0;
    var lexical_high = false;
    var unchecked_reads: u64 = 0;
    var unchecked_high = false;
    while (position < code.len) {
        const header = opcode.decode.headerAt(.s3, code, position) catch return;
        var node: Node = .{ .pc = position };
        switch (header.form) {
            .get_loc_check, .put_loc_check, .set_loc_check => {
                has_check = true;
                node.effect = .init;
                node.slot = readSlot(code, position) orelse return;
                node.rewrite = switch (header.form) {
                    .get_loc_check => op.get_loc,
                    .put_loc_check => op.put_loc,
                    else => op.set_loc,
                };
            },
            .put_loc_check_init, .get_loc_checkthis => {
                node.effect = .init;
                node.slot = readSlot(code, position) orelse return;
            },
            .set_loc_uninitialized => {
                node.effect = .clear;
                node.slot = readSlot(code, position) orelse return;
            },
            .put_loc, .set_loc => {
                node.slot = readSlot(code, position) orelse return;
                node.effect = .store;
            },
            .put_loc0, .put_loc1, .put_loc2, .put_loc3, .set_loc0, .set_loc1, .set_loc2, .set_loc3, .put_loc8, .set_loc8 => {
                // Short stores are not expected before `resolve_labels`;
                // treat their slot as unknown rather than decode them.
                node.slot = opcode.decode.operandAt(header, code, 0, u16) catch return;
                node.effect = .clear;
            },
            .if_false, .if_true => node.jump = .{ .label = readLabel(code, position, jump_label) orelse return, .kind = .same },
            .goto => {
                node.jump = .{ .label = readLabel(code, position, jump_label) orelse return, .kind = .same };
                node.terminal = true;
            },
            // Control never continues past these; any other form is
            // treated as falling through, which only adds constraints.
            .@"return", .return_undef, .return_async, .throw, .throw_error, .ret, .tail_call, .tail_call_method => node.terminal = true,
            .dyn_env_probe => node.jump = .{ .label = readLabel(code, position, probe_label) orelse return, .kind = .same },
            .@"catch", .gosub => node.jump = .{ .label = readLabel(code, position, jump_label) orelse return, .kind = .entry },
            else => if (header.flags & opcode.decode.FormRow.label_bit != 0) return,
        }
        switch (node.effect) {
            .init, .clear => if (node.slot < 64) {
                lexical_slots |= bit(node.slot);
            } else {
                lexical_high = true;
            },
            else => {},
        }
        const unchecked_read: ?u16 = switch (header.form) {
            .get_loc => readSlot(code, position) orelse return,
            .get_loc0, .get_loc1, .get_loc2, .get_loc3, .get_loc8 => opcode.decode.operandAt(header, code, 0, u16) catch return,
            else => null,
        };
        if (unchecked_read) |slot| {
            if (slot < 64) unchecked_reads |= bit(slot) else unchecked_high = true;
        }
        if (nodes.items.len >= max_instructions) return;
        try nodes.append(allocator, node);
        position += header.size;
    }
    if (!has_check or nodes.items.len == 0) return;
    if (lexical_slots & unchecked_reads != 0 or (lexical_high and unchecked_high)) return;
    const items = nodes.items;

    // Label index -> node index.
    for (items) |*node| {
        const label = node.jump.label;
        if (node.jump.kind == .none) continue;
        if (label >= product.label_len) return;
        const target = product.label_slots[label].bound_offset;
        if (target > product.code_len) return;
        node.jump.target = if (target == product.code_len) no_node else indexOf(items, target) orelse return;
    }

    const state = try allocator.alloc(u64, items.len);
    defer allocator.free(state);
    const reached = try allocator.alloc(bool, items.len);
    defer allocator.free(reached);
    @memset(state, std.math.maxInt(u64));
    @memset(reached, false);
    state[0] = 0;
    reached[0] = true;

    // Forward sweeps to a fixpoint: masks only lose bits, so this ends after
    // at most 65 sweeps, and structured code settles in two or three.
    var changed = true;
    var sweeps: usize = 0;
    while (changed) : (sweeps += 1) {
        if (sweeps > 65) return;
        changed = false;
        for (items, 0..) |node, index| {
            if (!reached[index]) continue;
            var out = state[index];
            switch (node.effect) {
                .none => {},
                .init => out |= bit(node.slot),
                .clear => out &= ~bit(node.slot),
                .store => out |= bit(node.slot),
            }
            if (!node.terminal and index + 1 < items.len) changed = merge(state, reached, index + 1, out) or changed;
            switch (node.jump.kind) {
                .none => {},
                .same => if (node.jump.target != no_node) {
                    changed = merge(state, reached, node.jump.target, out) or changed;
                },
                .entry => if (node.jump.target != no_node) {
                    changed = merge(state, reached, node.jump.target, 0) or changed;
                },
            }
        }
    }

    for (items, 0..) |node, index| {
        if (!reached[index] or node.rewrite == 0) continue;
        if (state[index] & bit(node.slot) == 0) continue;
        product.code[node.pc] = node.rewrite;
    }
}

const no_node = std.math.maxInt(u32);

const Node = struct {
    pc: u32,
    slot: u16 = 0,
    effect: enum(u8) { none, init, clear, store } = .none,
    /// The plain opcode a proved check becomes (0: not a checked access).
    rewrite: u8 = 0,
    /// No fall-through successor (an unconditional jump or an exit).
    terminal: bool = false,
    jump: struct {
        kind: enum(u8) { none, same, entry } = .none,
        label: u32 = 0,
        target: u32 = no_node,
    } = .{},
};

fn merge(state: []u64, reached: []bool, index: usize, incoming: u64) bool {
    if (!reached[index]) {
        reached[index] = true;
        state[index] = incoming;
        return true;
    }
    const merged = state[index] & incoming;
    if (merged == state[index]) return false;
    state[index] = merged;
    return true;
}

fn indexOf(items: []const Node, offset: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const at = items[mid].pc;
        if (at == offset) return @intCast(mid);
        if (at < offset) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn readSlot(code: []const u8, position: u32) ?u16 {
    const at = @as(usize, position) + 1;
    if (at + 2 > code.len) return null;
    return std.mem.readInt(u16, code[at..][0..2], .little);
}

fn readLabel(code: []const u8, position: u32, operand: u32) ?u32 {
    const at = @as(usize, position) + operand;
    if (at + 4 > code.len) return null;
    return std.mem.readInt(u32, code[at..][0..4], .little);
}

inline fn bit(slot: u16) u64 {
    return if (slot < 64) @as(u64, 1) << @intCast(slot) else 0;
}
