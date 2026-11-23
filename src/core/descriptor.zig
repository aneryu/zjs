//! ECMAScript property descriptors at the Object internal-method boundary.
//!
//! Descriptors borrow their JSValue fields; tracing keeps the referenced heap
//! values alive. Presence bits distinguish absent from explicit `undefined`,
//! matching QuickJS `JSPropertyDescriptor` near quickjs.c. This compact
//! core value type may be imported by higher layers but depends only on core
//! property/value representations.

const property = @import("property.zig");
const JSValue = @import("value.zig").JSValue;

pub const Kind = enum {
    generic,
    data,
    accessor,
};

pub const Descriptor = struct {
    kind: Kind = .generic,
    value: JSValue = JSValue.undefinedValue(),
    value_present: bool = false,
    getter: JSValue = JSValue.undefinedValue(),
    getter_present: bool = false,
    setter: JSValue = JSValue.undefinedValue(),
    setter_present: bool = false,
    writable: ?bool = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    /// Check the internal representation without allocating or running JS.
    /// Partial updates are allowed. Absent payloads must remain undefined;
    /// otherwise new-property storage and update merging disagree about them.
    /// Accessor callability is a separate semantic check at the JS boundary;
    /// this check only ensures their compact object-slot representation fits.
    pub fn validateStructure(self: Descriptor) error{InvalidPropertyDescriptor}!void {
        const has_data = self.value_present or self.writable != null;
        const has_accessor = self.getter_present or self.setter_present;
        const inconsistent = switch (self.kind) {
            .generic => has_data or has_accessor,
            .data => has_accessor,
            .accessor => has_data,
        };
        if (inconsistent or
            (!self.value_present and !self.value.is(.undefined_value)) or
            (!self.getter_present and !self.getter.is(.undefined_value)) or
            (!self.setter_present and !self.setter.is(.undefined_value))) return error.InvalidPropertyDescriptor;
        if ((self.getter_present and !self.getter.is(.undefined_value) and !self.getter.is(.object)) or
            (self.setter_present and !self.setter.is(.undefined_value) and !self.setter.is(.object))) return error.InvalidPropertyDescriptor;
    }

    pub fn data(value: JSValue, attrs: property.Attrs) Descriptor {
        return .{
            .kind = .data,
            .value = value,
            .value_present = true,
            .writable = attrs.writable,
            .enumerable = attrs.enumerable,
            .configurable = attrs.configurable,
        };
    }

    pub fn accessor(getter: JSValue, setter: JSValue, attrs: property.Attrs) Descriptor {
        return .{
            .kind = .accessor,
            .getter = getter,
            .getter_present = true,
            .setter = setter,
            .setter_present = true,
            .enumerable = attrs.enumerable,
            .configurable = attrs.configurable,
        };
    }

    pub fn generic(enumerable: ?bool, configurable: ?bool) Descriptor {
        return .{
            .kind = .generic,
            .enumerable = enumerable,
            .configurable = configurable,
        };
    }

    pub fn fromSlot(flags: property.Flags, slot: property.Slot) Descriptor {
        if (flags.deleted) return .{};
        return switch (flags.kind) {
            .data => .{
                .kind = .data,
                .value = slot.data,
                .value_present = true,
                .writable = flags.writable,
                .enumerable = flags.enumerable,
                .configurable = flags.configurable,
            },
            .accessor => .{
                .kind = .accessor,
                .getter = slot.accessor.getterValue(),
                .getter_present = true,
                .setter = slot.accessor.setterValue(),
                .setter_present = true,
                .enumerable = flags.enumerable,
                .configurable = flags.configurable,
            },
            // JS_PROP_VARREF surfaces as a data descriptor over the cell value
            // (qjs exposes global lexicals via *pr->u.var_ref->pvalue).
            .var_ref => .{
                .kind = .data,
                .value = slot.var_ref.varRefValue(),
                .value_present = true,
                .writable = !slot.var_ref.is_const,
                .enumerable = flags.enumerable,
                .configurable = flags.configurable,
            },
            // Callers must materialize an `.auto_init` slot before
            // converting it to a descriptor (`Object.getOwnProperty`
            // and the like trigger materialization on the slot itself
            // before reaching `fromSlot`). Reaching this arm would
            // mean a `.data`-shaped entry was promised but the slot
            // is still a placeholder.
            .auto_init => unreachable,
        };
    }

    /// Retained as a source-compatible no-op for embedders written against the
    /// former reference-counted descriptor API.
    pub fn destroy(_: Descriptor, _: anytype) void {}
};

/// Complete absent attributes with false when creating a new property.
pub fn flagsFromDescriptor(desc: Descriptor) property.Flags {
    return switch (desc.kind) {
        .generic => property.Flags.data(.{ .enumerable = desc.enumerable orelse false, .configurable = desc.configurable orelse false }),
        .data => property.Flags.data(.{ .writable = desc.writable orelse false, .enumerable = desc.enumerable orelse false, .configurable = desc.configurable orelse false }),
        .accessor => property.Flags.accessorFlags(.{ .enumerable = desc.enumerable orelse false, .configurable = desc.configurable orelse false }),
    };
}

/// Borrow the descriptor's values into a new slot; the object publishes edges.
/// An accessor slot points at `pair`, which this fills from the descriptor:
/// a freshly minted pair cell for a slot that will be stored
/// (`Object.createAccessorPair`), a local for a comparison.
pub fn slotFromDescriptor(desc: Descriptor, pair: ?*property.Accessor) property.Slot {
    return switch (desc.kind) {
        .generic => .{ .data = JSValue.undefinedValue() },
        .data => .{ .data = desc.value },
        .accessor => blk: {
            pair.?.* = property.Accessor.fromBorrowedValues(desc.getter, desc.setter);
            break :blk .{ .accessor = pair.? };
        },
    };
}

/// Validate a change to an existing property after any auto-init materializes.
/// The object layer owns extensibility, exotic methods, and actual mutation.
pub fn isCompatible(current_flags: property.Flags, current_slot: property.Slot, desc: Descriptor) bool {
    if (current_flags.configurable) return true;
    if (desc.configurable orelse false) return false;
    if (desc.enumerable) |enumerable| {
        if (enumerable != current_flags.enumerable) return false;
    }
    if (desc.kind == .generic) return true;

    const current_is_accessor = current_flags.isAccessor();
    if ((desc.kind == .accessor) != current_is_accessor) return false;
    if (!current_is_accessor and !current_flags.writable) {
        if (desc.writable orelse false) return false;
        if (desc.kind == .data and desc.value_present) {
            const current_value = switch (current_flags.kind) {
                .data => current_slot.data,
                .var_ref => current_slot.var_ref.varRefValue(),
                .accessor, .auto_init => JSValue.undefinedValue(),
            };
            if (!current_value.sameValue(desc.value)) return false;
        }
    }
    if (current_is_accessor and desc.kind == .accessor) {
        if (desc.getter_present and !current_slot.accessor.getterValue().sameValue(desc.getter)) return false;
        if (desc.setter_present and !current_slot.accessor.setterValue().sameValue(desc.setter)) return false;
    }
    return true;
}

/// Compare a descriptor returned by an internal method, including proxy traps,
/// using the same compatibility rules as an ordinary object's stored slot.
/// Accessors must already contain callable objects or undefined.
pub fn isCompatibleDescriptor(extensible: bool, current: ?Descriptor, desc: Descriptor) bool {
    var stored = current orelse return extensible;
    // An absent kind behaves as data at this boundary. Preserve its value
    // and attributes, rather than applying new-property generic defaults.
    if (stored.kind == .generic) stored.kind = .data;
    var pair: property.Accessor = .{};
    return isCompatible(flagsFromDescriptor(stored), slotFromDescriptor(stored, &pair), desc);
}

/// Complete an update from an existing, materialized slot. Values are borrowed.
pub fn mergeDescriptor(current_flags: property.Flags, current_slot: property.Slot, desc: Descriptor) Descriptor {
    return switch (desc.kind) {
        .generic => switch (current_flags.kind) {
            .data => Descriptor.data(current_slot.data, .{ .writable = current_flags.writable, .enumerable = desc.enumerable orelse current_flags.enumerable, .configurable = desc.configurable orelse current_flags.configurable }),
            .accessor => Descriptor.accessor(current_slot.accessor.getterValue(), current_slot.accessor.setterValue(), .{ .enumerable = desc.enumerable orelse current_flags.enumerable, .configurable = desc.configurable orelse current_flags.configurable }),
            .var_ref => Descriptor.data(current_slot.var_ref.varRefValue(), .{ .writable = current_flags.writable, .enumerable = desc.enumerable orelse current_flags.enumerable, .configurable = desc.configurable orelse current_flags.configurable }),
            // Auto-init placeholders should be materialized by the
            // caller before reaching `mergeDescriptor`; defining
            // `Object.defineProperty(global, "Array", {})` (the only
            // way to hit this with a placeholder) materializes first
            // through the same getProperty path.
            .auto_init => desc,
        },
        .data => Descriptor.data(if (desc.value_present) desc.value else switch (current_flags.kind) {
            .data => current_slot.data,
            .var_ref => current_slot.var_ref.varRefValue(),
            .accessor, .auto_init => desc.value,
        }, .{ .writable = desc.writable orelse if (current_flags.isAccessor()) false else current_flags.writable, .enumerable = desc.enumerable orelse current_flags.enumerable, .configurable = desc.configurable orelse current_flags.configurable }),
        .accessor => Descriptor.accessor(if (desc.getter_present) desc.getter else switch (current_flags.kind) {
            .accessor => current_slot.accessor.getterValue(),
            .data, .var_ref, .auto_init => desc.getter,
        }, if (desc.setter_present) desc.setter else switch (current_flags.kind) {
            .accessor => current_slot.accessor.setterValue(),
            .data, .var_ref, .auto_init => desc.setter,
        }, .{ .enumerable = desc.enumerable orelse current_flags.enumerable, .configurable = desc.configurable orelse current_flags.configurable }),
    };
}
