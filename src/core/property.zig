//! Property metadata and the storage variants carried by an Object's shape slots.
//!
//! Shape flags select exactly one `Slot` arm; Object owns, traces, and destroys
//! that arm's JSValue/object/VarRef edge, while auto-init descriptors are stable
//! Runtime-owned interned records. Packed flags and extern auto-init layouts are
//! compile-time pinned because object lookup and GC dispatch read them directly.
//! QuickJS map: `JSShapeProperty`/`JSProperty` around quickjs.c. This
//! core representation may import core/libs only, never parser/exec/runtime/binding.

const atom = @import("atom.zig");
const class = @import("class.zig");
const gc = @import("gc.zig");
const JSValue = @import("value.zig").JSValue;
const JSRuntime = @import("../runtime.zig").JSRuntime;
const VarRef = @import("var_ref.zig").VarRef;
const Object = @import("object.zig").Object;
const native_entry = @import("native_entry.zig");
const module_auto_init = @import("module_auto_init.zig");
const std = @import("std");

/// Property kind (qjs `JS_PROP_TMASK`, quickjs.h). The kind is NOT
/// stored in the per-property value cell (qjs `JSProperty`); it lives in the
/// owning shape's per-property flags and is read via `Object.propFlagsAt`.
/// Ordering matches qjs: NORMAL(0)/GETSET(1)/VARREF(2)/AUTOINIT(3).
pub const Kind = enum(u2) {
    data, // JS_PROP_NORMAL   (0 << 4): `JSValue value`
    accessor, // JS_PROP_GETSET   (1 << 4): getter/setter object pair
    var_ref, // JS_PROP_VARREF   (2 << 4): aliased cell (`JSVarRef *`)
    auto_init, // JS_PROP_AUTOINIT (3 << 4): lazy builtin placeholder
};

/// The three ECMAScript property attributes (ECMA-262 §6.1.7.1). Accessor
/// properties have no `[[Writable]]`; builders for them ignore that bit.
pub const Attrs = packed struct(u3) {
    writable: bool = false,
    enumerable: bool = false,
    configurable: bool = false,

    /// All three set: what assignment and object literals create.
    pub const all: Attrs = .{ .writable = true, .enumerable = true, .configurable = true };
    /// Writable and configurable, not enumerable: built-in methods and
    /// most intrinsic data properties.
    pub const method: Attrs = .{ .writable = true, .configurable = true };
    /// None set: frozen constants such as `Math.PI` and `length` of functions
    /// before ES2015.
    pub const none: Attrs = .{};
};

pub const Flags = packed struct(u6) {
    writable: bool = false, // bit 0  (JS_PROP_WRITABLE analog)
    enumerable: bool = false, // bit 1
    configurable: bool = false, // bit 2
    kind: Kind = .data, // bits 3-4 (== JS_PROP_TMASK >> 4)
    deleted: bool = false, // bit 5  (qjs: atom == JS_ATOM_NULL free entry)

    pub fn data(attrs: Attrs) Flags {
        return withAttrs(attrs, .data);
    }

    pub fn accessorFlags(attrs: Attrs) Flags {
        return withAttrs(attrs, .accessor);
    }

    pub fn varRef(attrs: Attrs) Flags {
        return withAttrs(attrs, .var_ref);
    }

    fn withAttrs(attrs: Attrs, kind: Kind) Flags {
        return .{
            .writable = attrs.writable and kind != .accessor,
            .enumerable = attrs.enumerable,
            .configurable = attrs.configurable,
            .kind = kind,
        };
    }

    /// Reproject these flags onto a new kind, clearing the deleted bit.
    pub fn withKind(self: Flags, kind: Kind) Flags {
        var next = self;
        next.kind = kind;
        next.deleted = false;
        return next;
    }

    pub fn asDeleted(self: Flags) Flags {
        var next = self;
        next.kind = .data;
        next.writable = false;
        next.deleted = true;
        return next;
    }

    pub fn isAccessor(self: Flags) bool {
        return !self.deleted and self.kind == .accessor;
    }

    pub fn isVarRef(self: Flags) bool {
        return !self.deleted and self.kind == .var_ref;
    }

    pub fn isAutoInit(self: Flags) bool {
        return !self.deleted and self.kind == .auto_init;
    }

    pub fn bits(self: Flags) u6 {
        return @bitCast(self);
    }

    pub fn fromBits(bits_value: u6) Flags {
        return @bitCast(bits_value);
    }
};

/// Getters and setters are callable objects or absent (`undefined`). Typed
/// object slots let the collector repair the actual fields without boxing
/// temporary values.
///
/// A property slot does not hold the pair: it points at one, in a leaf
/// storage cell of its own (`Object.createAccessorPair`), so that a data
/// property does not pay for the second word an accessor needs. A pair is
/// immutable once minted -- redefining an accessor mints a new one -- which
/// is what lets a slot copy (a storage move, a template instantiation) share
/// it.
pub const Accessor = struct {
    getter: ?*Object = null,
    setter: ?*Object = null,

    comptime {
        std.debug.assert(@sizeOf(@This()) == 16);
    }

    /// Build the compact traced representation from accessor values.
    pub fn fromBorrowedValues(getter_value: JSValue, setter_value: JSValue) Accessor {
        return .{
            .getter = accessorObjectFromValue(getter_value),
            .setter = accessorObjectFromValue(setter_value),
        };
    }

    pub fn getterValue(self: Accessor) JSValue {
        return if (self.getter) |object| object.value() else JSValue.undefinedValue();
    }

    pub fn setterValue(self: Accessor) JSValue {
        return if (self.setter) |object| object.value() else JSValue.undefinedValue();
    }

    pub fn getterIsUndefined(self: Accessor) bool {
        return self.getter == null;
    }

    pub fn setterIsUndefined(self: Accessor) bool {
        return self.setter == null;
    }
};

fn accessorObjectFromValue(value: JSValue) ?*Object {
    if (value.is(.undefined_value)) return null;
    std.debug.assert(value.is(.object));
    return Object.fromHeader(value.refHeader().?);
}

pub const AutoInitKind = enum(u8) {
    native_function,
    math_namespace,
    json_namespace,
    reflect_namespace,
    atomics_namespace,
    array_unscopables,
    string_constant,
    empty_array,
    native_getter,
};

pub const ArrayBuiltinMarker = enum(u8) {
    none = 0,
    species_getter = 2,
};

/// The low two bits of the owning Realm pointer select the builder. The
/// first three values match QuickJS's JSAutoInitIDEnum.
pub const AutoInitId = enum(u2) {
    prototype = 0,
    module_ns = 1,
    prop = 2,
    prop_table = 3,
};

/// One traced Realm edge plus the QuickJS auto-init id, packed into one word.
/// Realm contexts are GC allocations whose header address is at least
/// four-byte aligned; the low two bits are therefore available for the id.
pub const RealmAndAutoInitId = extern struct {
    raw: usize,

    const id_mask: usize = 0b11;

    pub fn init(realm_header: *gc.Header, init_id: AutoInitId) RealmAndAutoInitId {
        std.debug.assert(realm_header.metaConst().flags.kind == .realm_context);
        const address = @intFromPtr(realm_header);
        std.debug.assert(address & id_mask == 0);
        return .{ .raw = address | @backingInt(init_id) };
    }

    pub fn id(self: RealmAndAutoInitId) AutoInitId {
        std.debug.assert(self.raw != 0);
        return @fromBackingInt(@intCast(self.raw & id_mask));
    }

    pub fn realmHeader(self: RealmAndAutoInitId) ?*gc.Header {
        const address = self.raw & ~id_mask;
        return if (address == 0) null else @ptrFromInt(address);
    }

    pub fn syncRealmHeader(self: *RealmAndAutoInitId, realm_header: *gc.Header) void {
        std.debug.assert(realm_header.metaConst().flags.kind == .realm_context);
        const address = @intFromPtr(realm_header);
        std.debug.assert(address & id_mask == 0);
        const init_id = self.id();
        self.raw = address | @backingInt(init_id);
    }
};

/// QJS-shaped two-word AUTOINIT property payload.  `opaque` is either null
/// (PROTOTYPE), a typed module owner (MODULE_NS), or a stable immutable PROP
/// descriptor or method table. It never points at the owning object.
///
/// A property slot does not hold these two words: it points at a record of
/// them that the Realm they name owns (`RealmContext.prototype_auto_init`,
/// `RealmContext.auto_init_records`). The slot's edge to the Realm keeps the
/// record alive, and a data property does not pay for the second word.
pub const AutoInitSlot = extern struct {
    realm_and_id: RealmAndAutoInitId,
    opaque_ptr: ?*const anyopaque,

    fn initOpaque(realm_header: *gc.Header, init_id: AutoInitId, opaque_ptr: ?*const anyopaque) AutoInitSlot {
        return .{
            .realm_and_id = RealmAndAutoInitId.init(realm_header, init_id),
            .opaque_ptr = opaque_ptr,
        };
    }

    pub fn initPrototype(realm_header: *gc.Header) AutoInitSlot {
        return initOpaque(realm_header, .prototype, null);
    }

    pub fn initProp(realm_header: *gc.Header, stored_descriptor: *const AutoInit) AutoInitSlot {
        return initOpaque(realm_header, .prop, @ptrCast(stored_descriptor));
    }

    pub fn initTable(realm_header: *gc.Header, prefix: *const AutoInitTable.Prefix) AutoInitSlot {
        return initOpaque(realm_header, .prop_table, prefix);
    }

    pub fn initModule(realm_header: *gc.Header, owner: *const AutoInitModuleOwner) AutoInitSlot {
        return initOpaque(realm_header, .module_ns, @ptrCast(owner));
    }

    pub fn descriptor(self: AutoInitSlot) ?*const AutoInit {
        if (self.realm_and_id.id() != .prop) return null;
        const stored = self.opaque_ptr orelse return null;
        return @ptrCast(@alignCast(stored));
    }

    pub fn descriptorForKey(self: AutoInitSlot, key: atom.Atom) ?*const AutoInit {
        if (self.realm_and_id.id() != .prop_table) return self.descriptor();
        const prefix: *const AutoInitTable.Prefix = @ptrCast(@alignCast(self.opaque_ptr orelse return null));
        const id = std.math.cast(u16, key.raw()) orelse return null;
        const index = std.mem.indexOfScalar(u16, prefix.keys, id) orelse return null;
        return &prefix.entries[index];
    }

    pub fn moduleOwner(self: AutoInitSlot) ?*const AutoInitModuleOwner {
        if (self.realm_and_id.id() != .module_ns) return null;
        const stored = self.opaque_ptr orelse return null;
        return @ptrCast(@alignCast(stored));
    }
};

comptime {
    std.debug.assert(@sizeOf(RealmAndAutoInitId) == @sizeOf(usize));
    std.debug.assert(@alignOf(RealmAndAutoInitId) == @alignOf(usize));
    std.debug.assert(@sizeOf(AutoInitSlot) == 2 * @sizeOf(usize));
    std.debug.assert(@alignOf(AutoInitSlot) == @alignOf(usize));
}

/// Immutable PROP builder facts. Runtime and Realm ownership live in the
/// two-word property slot, never in this shareable descriptor.
pub const AutoInit = struct {
    name: []const u8,
    length: i32,
    /// Static host factory, called under the normal materialization transaction.
    materialize_host: ?*const fn (*gc.Header) @import("errors.zig").RuntimeError!JSValue = null,
    kind: AutoInitKind = .native_function,
    // Kind-specific payload reused by host function autoinit.
    host_function_kind: i32 = 0,
    /// NB2: entry-backed host function (print/console, embedder lazies).
    native_entry: ?*const native_entry.NativeEntry = null,
    host_function_prototype: bool = false,
    native_builtin_id: i32 = 0,
    collection_method_owner_class: class.ClassId = class.invalid_class_id,
    /// Optional immutable standard/host preparation step. It may only finish
    /// metadata on the freshly-created result function; it must not retain or
    /// mutate the owner whose AUTOINIT slot is being materialized.
    /// Failures propagate through property reads, so the callback must use
    /// the engine error domain. Map host-specific errors before this boundary.
    prepare_native_function: ?*const fn (*JSRuntime, *const AutoInit, JSValue) @import("errors.zig").RuntimeError!void = null,

    pub fn eql(self: AutoInit, other: AutoInit) bool {
        return std.mem.eql(u8, self.name, other.name) and
            self.length == other.length and
            self.kind == other.kind and
            self.materialize_host == other.materialize_host and
            self.host_function_kind == other.host_function_kind and
            self.native_entry == other.native_entry and
            self.host_function_prototype == other.host_function_prototype and
            self.native_builtin_id == other.native_builtin_id and
            self.collection_method_owner_class == other.collection_method_owner_class and
            self.prepare_native_function == other.prepare_native_function;
    }
};

/// The keys in a static prefix correspond to the descriptors in order.
/// Dynamic lists resolve names during installation. Slots always retain the
/// address of the original descriptor for later materialization.
pub const AutoInitTable = struct {
    pub const Prefix = struct {
        keys: []const u16,
        entries: [*]const AutoInit,
    };

    entries: []const AutoInit,
    /// Static storage outliving all installed slots, including after property
    /// deletion or compaction changes the shape index of a remaining method.
    predefined_prefix: ?*const Prefix = null,

    pub fn fromStatic(comptime entries: []const AutoInit) *const AutoInitTable {
        const Static = struct {
            const keys = blk: {
                @setEvalBranchQuota(250000);
                var ids: [entries.len]u16 = undefined;
                var n: usize = 0;
                for (entries) |entry| {
                    const id = atom.predefinedId(entry.name, .string) orelse break;
                    ids[n] = std.math.cast(u16, id.raw()) orelse break;
                    n += 1;
                }
                break :blk ids[0..n].*;
            };
            const prefix: Prefix = .{ .keys = &keys, .entries = entries.ptr };
            const table: AutoInitTable = .{ .entries = entries, .predefined_prefix = &prefix };
        };
        return &Static.table;
    }
};

/// Compatibility aliases for callers that historically imported these
/// contracts through `property.zig`.  The definitions live in the Runtime-free
/// leaf so an address-stable module record can embed the owner Interface
/// without depending on the property/runtime Module.
pub const AutoInitMaterialization = module_auto_init.AutoInitMaterialization;
pub const AutoInitModuleOwner = module_auto_init.AutoInitModuleOwner;

/// The value cell of a property: one word, untagged. qjs `JSProperty` keeps
/// its two-word arms (getter/setter, auto-init) in the cell and so spends 16
/// bytes on every data property; here those arms are pointers to their
/// records and a NaN-boxed value fills the cell exactly. The active arm
/// is NOT discriminated by an in-cell tag; the owning shape's `Flags.kind`
/// (read via `Object.propFlagsAt`) selects the arm. Always pair every slot
/// write with the matching `Flags.kind` write (use the `Object` typed API /
/// the paired flags⇄slot constructor) so the active arm and the flag never
/// desync.
///
/// Under Debug/ReleaseSafe Zig adds a hidden safety tag, so reading the wrong
/// arm panics loudly — this is the primary correctness net for the migration.
/// The one-word invariant is exact only in the optimized (shipping) builds;
/// the comptime assert below checks it there.
pub const Slot = union {
    data: JSValue,
    accessor: *Accessor,
    auto_init: *AutoInitSlot,
    // QuickJS `JS_PROP_VARREF`: the property slot HOLDS the cell pointer
    // (qjs `pr->u.var_ref`). Reads/writes of such a property auto-deref
    // `cell.pvalue`. Used for top-level lexical (`let`/`const`) bindings on
    // the global lexical env object, shared by pointer with frame.var_refs.
    var_ref: *VarRef,
};

comptime {
    // Zig adds a hidden safety tag to bare unions under Debug/ReleaseSafe, so
    // the size is only exact in the optimized (shipping) builds; assert it
    // there.
    const mode = @import("builtin").mode;
    if (mode == .fast or mode == .small) {
        std.debug.assert(@sizeOf(Slot) == @sizeOf(JSValue));
    }
}

/// Unwrap a single PROP descriptor. For an object's property slot, use
/// `descriptorForKey` so a shared static table resolves the requested method.
pub fn autoInit(ref: anytype) *const AutoInit {
    return switch (@TypeOf(ref)) {
        AutoInitSlot, *AutoInitSlot, *const AutoInitSlot => ref.descriptor().?,
        else => @compileError("expected AutoInitSlot"),
    };
}

/// Per-object property storage. Holds only the value side of a
/// property (QuickJS `JSProperty` model); the key atom and the
/// writable/enumerable/configurable/kind/deleted flags live in the
/// owning object's shape (`shape.Property`), indexed 1:1 with this
/// array. Use `Object.propAtomAt` / `Object.propFlagsAt` to read the
/// metadata for an entry.
pub const Entry = struct {
    slot: Slot = .{ .data = JSValue.undefinedValue() },
};
