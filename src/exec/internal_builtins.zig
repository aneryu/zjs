//! Comptime aggregation of the per-class internal-builtin record tables.
//!
//! QuickJS source map: the js_*_funcs JSCFunctionListEntry arrays in
//! quickjs.c. Standard natives are a compile-time closed set, so the dispatch table
//! is materialized statically here (no runtime registration like the
//! external-host registry). `engine_services.internalBuiltinRecord` queries it
//! without installing per-Runtime state. The outer index is the
//! `NativeBuiltinDomain` enum value (slot 0 unused). Each domain keeps a
//! size-selected low-id prefix directly indexed and stores later occupied
//! ids in a sparse tail, so stable gaps consume no empty records.

const std = @import("std");
const core = @import("../core/root.zig");
const array = @import("array_ops.zig");
const atomics = @import("atomics_ops.zig");
const buffer = @import("buffer_ops.zig");
const builtin_glue = @import("builtin_glue.zig");
const collection = @import("collection_ops.zig");
const date = @import("date_ops.zig");
const disposable = @import("disposable_ops.zig");
const error_object = @import("exception_ops.zig");
const function = @import("function_ops.zig");
const iterator = @import("iterator_ops.zig");
const json = @import("json_ops.zig");
const math = @import("math_ops.zig");
const number = @import("number_ops.zig");
const object = @import("object_ops.zig");
const primitive = @import("value_ops.zig");
const promise = @import("promise_ops.zig");
const reflect_proxy = @import("reflect_ops.zig");
const regexp = @import("regexp_ops.zig");
const string = @import("string_ops.zig");
const uri = @import("uri_ops.zig");

const native_legacy = @import("builtin_dispatch.zig");
const InternalEntry = core.host_function.InternalEntry;
const NativeEntry = core.NativeEntry;
const EntryTable = core.native_entry.EntryTable;
const SparseEntry = core.native_entry.SparseEntry;
const NativeBuiltinDomain = core.function.NativeBuiltinDomain;

const domain_count = count: {
    var max_value: usize = 0;
    for (@typeInfo(NativeBuiltinDomain).@"enum".field_values) |field_value| {
        max_value = @max(max_value, field_value);
    }
    break :count max_value + 1;
};

/// NB2 A2: every declaration becomes a `NativeEntry` through the one
/// comptime adapter (validation lives there).
fn checkedRecord(comptime entry: InternalEntry) NativeEntry {
    return native_legacy.entryFromInternal(entry);
}

fn recordTable(comptime entries: []const InternalEntry) EntryTable {
    comptime {
        // Validation plus one occupancy scan is linear in the static entry
        // count, but larger domains legitimately exceed Zig's tiny default
        // comptime quota while checking every tagged function record.
        @setEvalBranchQuota(400_000);
        if (entries.len == 0) return .{};

        var max_id: u32 = 0;
        for (entries) |entry| {
            if (entry.id == 0) @compileError("internal builtin id 0 is reserved");
            _ = checkedRecord(entry);
            max_id = @max(max_id, entry.id);
        }

        var occupied: [@as(usize, max_id) + 1]bool = @splat(false);
        for (entries) |entry| {
            if (occupied[entry.id]) @compileError("duplicate internal builtin id: " ++ entry.name);
            occupied[entry.id] = true;
        }

        // Start with the old fully dense representation. Every occupied id is
        // also a candidate split point; choose a dense prefix plus sparse tail
        // only when that representation is actually smaller in bytes.
        var dense_len: usize = occupied.len;
        var sparse_count: usize = 0;
        var best_bytes = dense_len * @sizeOf(NativeEntry);
        var tail_count = entries.len;
        for (occupied, 0..) |is_occupied, id| {
            if (!is_occupied) continue;
            tail_count -= 1;
            const proposed_dense_len = id + 1;
            const proposed_sparse_count = tail_count;
            const proposed_bytes = proposed_dense_len * @sizeOf(NativeEntry) +
                proposed_sparse_count * @sizeOf(SparseEntry);
            if (proposed_bytes < best_bytes) {
                dense_len = proposed_dense_len;
                sparse_count = proposed_sparse_count;
                best_bytes = proposed_bytes;
            }
        }

        var dense: [dense_len]NativeEntry = @splat(core.native_entry.retired_entry);
        var sparse: [sparse_count]SparseEntry = undefined;
        var sparse_index: usize = 0;
        for (entries) |entry| {
            const record = checkedRecord(entry);
            if (entry.id < dense_len) {
                dense[entry.id] = record;
            } else {
                sparse[sparse_index] = .{ .id = entry.id, .entry = record };
                sparse_index += 1;
            }
        }
        // Deterministic order keeps layout independent of declaration order.
        if (sparse.len > 1) {
            for (1..sparse.len) |index| {
                var cursor = index;
                while (cursor > 0 and sparse[cursor].id < sparse[cursor - 1].id) : (cursor -= 1) {
                    std.mem.swap(SparseEntry, &sparse[cursor], &sparse[cursor - 1]);
                }
            }
        }

        const frozen_dense = dense;
        const frozen_sparse = sparse;
        return .{ .dense = &frozen_dense, .sparse = &frozen_sparse };
    }
}

/// The `.primitive` domain is shared across the five wrapper primitives. Ids are
/// the `class_tag * 10 + method` encoding from
/// `exec/object_ops.primitivePrototypeMethod` for methods 1-5; methods 6+
/// are the wrapper constructors' static function lists (qjs `js_bigint_funcs`
/// quickjs.c, `js_symbol_funcs` quickjs.c), which share the domain
/// but not that handler.
const primitive_entries = primitive.boolean_entries ++ primitive.shared_entries ++
    primitive.symbol_entries ++ primitive.bigint_static_entries ++ primitive.symbol_static_entries;

/// The static table queried by engine_services. Every standard
/// native domain contributes its record entries here; exec owns both the
/// table and the JS-visible operation implementations it dispatches to.
pub const table: [domain_count]EntryTable = build: {
    var domains: [domain_count]EntryTable = @splat(.{});
    domains[@backingInt(NativeBuiltinDomain.math)] = recordTable(&math.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.json)] = recordTable(&json.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.uri)] = recordTable(&uri.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.number)] = recordTable(&number.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.date)] = recordTable(&date.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.error_object)] = recordTable(&error_object.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.function)] = recordTable(&function.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.primitive)] = recordTable(&primitive_entries);
    domains[@backingInt(NativeBuiltinDomain.promise)] = recordTable(&promise.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.atomics)] = recordTable(&atomics.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.iterator)] = recordTable(&iterator.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.collection)] = recordTable(&collection.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.reflect)] = recordTable(&reflect_proxy.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.buffer)] = recordTable(&buffer.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.string)] = recordTable(&string.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.object)] = recordTable(&object.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.array)] = recordTable(&array.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.regexp)] = recordTable(&regexp.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.weak_ref)] = recordTable(&builtin_glue.internal_entries);
    domains[@backingInt(NativeBuiltinDomain.disposable)] = recordTable(&disposable.internal_entries);
    break :build domains;
};

/// Standard native record for `domain`/`id`; null for gap or out-of-range ids.
/// `table` has a slot for every `NativeBuiltinDomain` value.
pub noinline fn lookup(domain: core.function.NativeBuiltinDomain, id: u32) ?*const core.NativeEntry {
    return table[@intCast(@backingInt(domain))].get(id);
}

/// A method-id enum plus the record domain its values index into.
const IdEnumBinding = struct {
    domain: NativeBuiltinDomain,
    label: []const u8,
    Ids: type,
};

/// Method-id enums that do NOT live under `core.host_function.builtin_method_ids`
/// (the block below discovers those automatically by domain name). `math` and
/// `uri` are excluded on purpose: they key their records off bare
/// integers, so there is no enum to cross-check.
///
/// `value_ops.Tag` is deliberately absent. It is a *class* tag, not a method
/// id -- `primitiveId` composes an id as `tag * 10 + method` -- so its values
/// (1..5) are not record ids and asserting on them would be wrong.
const exec_side_id_enums = [_]IdEnumBinding{
    .{ .domain = .error_object, .label = "exception_ops.StaticMethod", .Ids = error_object.StaticMethod },
    .{ .domain = .function, .label = "function_ops.PrototypeMethod", .Ids = function.PrototypeMethod },
    .{ .domain = .object, .label = "object_ops.PrototypeMethod", .Ids = object.PrototypeMethod },
    .{ .domain = .collection, .label = "collection_ops.StaticMethod", .Ids = collection.StaticMethod },
};

fn assertIdEnumHasRecord(comptime binding: IdEnumBinding) void {
    const records = table[@backingInt(binding.domain)];
    for (@typeInfo(binding.Ids).@"enum".field_names, @typeInfo(binding.Ids).@"enum".field_values) |field_name, field_value| {
        if (records.get(field_value) != null) continue;
        @compileError("`" ++ binding.label ++ "." ++ field_name ++
            "` (id " ++ std.fmt.comptimePrint("{d}", .{field_value}) ++
            ") has no callable record in the `." ++ @tagName(binding.domain) ++
            "` domain. `recordTable` derives each domain from its entries," ++
            " so an enum member with no `internal_entries` row has no record --" ++
            " it is an id that decodes and then misses the table," ++
            " leaving `setNativeBuiltinIdAndRecord` with a null record and the" ++
            " function uncallable. Add the row to the" ++
            " domain's `internal_entries`, or delete the enum member.");
    }
}

// ENUM -> ENTRY CONNECTIVITY GATE.
//
// `recordTable` validates the entries->records direction (id 0, duplicates,
// missing function, cproto mismatch). It cannot see the other direction: an id
// enum member that no entry declares still decodes but misses both table parts.
// That is exactly how `buffer.ConstructorMethod.array_buffer` /
// `.shared_array_buffer` (ids 901/902) once reached live constructor objects
// without resolving to a callable record.
comptime {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(core.host_function.builtin_method_ids).@"struct".decl_names) |domain_decl_name| {
        if (!@hasField(NativeBuiltinDomain, domain_decl_name)) continue;
        const domain = @field(NativeBuiltinDomain, domain_decl_name);
        const domain_ids = @field(core.host_function.builtin_method_ids, domain_decl_name);
        for (@typeInfo(domain_ids).@"struct".decl_names) |id_decl_name| {
            const candidate = @field(domain_ids, id_decl_name);
            if (@TypeOf(candidate) != type) continue;
            if (@typeInfo(candidate) != .@"enum") continue;
            assertIdEnumHasRecord(.{
                .domain = domain,
                .label = "builtin_method_ids." ++ domain_decl_name ++ "." ++ id_decl_name,
                .Ids = candidate,
            });
        }
    }
    for (exec_side_id_enums) |binding| assertIdEnumHasRecord(binding);
}

test "Promise.resolve has an internal record handler" {
    const testing = @import("std").testing;
    const records = table[@backingInt(NativeBuiltinDomain.promise)];
    const resolve_id = @backingInt(core.host_function.builtin_method_ids.promise.LegacyStaticMethod.resolve);
    const record = records.get(resolve_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(core.native_entry.Kind.managed, record.kind);
    // Ordinary calls run the environment-free body; a call without a
    // function object still reaches the record handler through it.
    try testing.expect(!record.flags.needs_env);
}

test "Object constructor has a constructor-or-function internal record handler" {
    const testing = @import("std").testing;
    const records = table[@backingInt(NativeBuiltinDomain.object)];
    const call_id = @backingInt(core.host_function.builtin_method_ids.object.ConstructorMethod.call);
    const record = records.get(call_id) orelse return error.TestUnexpectedResult;
    try testing.expect(record.isConstructor());
    try testing.expectEqual(core.native_entry.Kind.constructor_or_func, record.kind);
}

test "every occupied standard native entry is a well-formed NativeEntry" {
    const testing = std.testing;
    for (table) |records| {
        for (records.dense) |record| {
            if (record.kind == .retired) continue;
            try testing.expect(record.fallback == null or record.kind == .leaf or record.kind == .method_leaf);
            if (record.kind == .leaf or record.kind == .method_leaf) try testing.expect(record.sig != .none);
            if (record.kind == .method_leaf) try testing.expect(record.fallback != null);
        }
        for (records.sparse) |entry| {
            const record = entry.entry;
            try testing.expect(record.kind != .retired);
            try testing.expect(record.fallback == null or record.kind == .leaf or record.kind == .method_leaf);
        }
    }
}

test "every engine-owned standard native domain contributes a record table" {
    const testing = std.testing;
    inline for (@typeInfo(NativeBuiltinDomain).@"enum".field_values) |field_value| {
        const domain: NativeBuiltinDomain = @fromBackingInt(@intCast(field_value));
        if (domain == .engine_helper) continue;
        const records = table[field_value];
        try testing.expect(records.dense.len != 0 or records.sparse.len != 0);
    }
}
