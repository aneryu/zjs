const std = @import("std");
const growable = @import("growable.zig");
const atom = @import("../core/atom.zig");

pub const Request = struct {
    module_name: atom.Atom,
};

pub const Import = struct {
    request_index: u32,
    import_name: atom.Atom,
    local_name: atom.Atom,
    /// Final index into the module root FunctionBytecode closure table.
    var_idx: u16,
    is_namespace: bool,
};

pub const Export = struct {
    export_name: atom.Atom,
    local_name: atom.Atom,
    /// Filled by the module root finalizer after addGlobalVariables has
    /// established the complete closure topology.
    var_idx: u16 = 0,
};

pub const IndirectExport = struct {
    request_index: u32,
    export_name: atom.Atom,
    import_name: atom.Atom,
    is_namespace: bool,
};

pub const StarExport = struct {
    request_index: u32,
};

pub const ImportAttribute = struct {
    request_index: u32,
    key: atom.Atom,
    value: atom.Atom,
};

pub const Record = struct {
    memory: std.mem.Allocator,
    atoms: *atom.AtomTable,
    requests: []Request = &.{},
    requests_capacity: usize = 0,
    imports: []Import = &.{},
    imports_capacity: usize = 0,
    exports: []Export = &.{},
    exports_capacity: usize = 0,
    indirect_exports: []IndirectExport = &.{},
    indirect_exports_capacity: usize = 0,
    star_exports: []StarExport = &.{},
    star_exports_capacity: usize = 0,
    import_attributes: []ImportAttribute = &.{},
    import_attributes_capacity: usize = 0,
    has_top_level_await: bool = false,

    pub fn init(allocator: std.mem.Allocator, atoms: *atom.AtomTable) Record {
        return .{ .memory = allocator, .atoms = atoms };
    }

    /// Root every name this record holds in `scope`: the record keeps its
    /// atoms in plain fields no collector sees, from the end of the compile
    /// that built it until the module record that copies them is installed.
    pub fn noteAtoms(self: *const Record, scope: *atom.CompileAtomScope) void {
        for (self.requests) |entry| scope.note(entry.module_name);
        for (self.imports) |entry| {
            scope.note(entry.import_name);
            scope.note(entry.local_name);
        }
        for (self.exports) |entry| {
            scope.note(entry.export_name);
            scope.note(entry.local_name);
        }
        for (self.indirect_exports) |entry| {
            scope.note(entry.export_name);
            scope.note(entry.import_name);
        }
        for (self.import_attributes) |entry| {
            scope.note(entry.key);
            scope.note(entry.value);
        }
    }

    pub fn deinit(self: *Record) void {
        growable.freeGrowableSlice(Request, self.memory, &self.requests, &self.requests_capacity);
        growable.freeGrowableSlice(Import, self.memory, &self.imports, &self.imports_capacity);
        growable.freeGrowableSlice(Export, self.memory, &self.exports, &self.exports_capacity);
        growable.freeGrowableSlice(IndirectExport, self.memory, &self.indirect_exports, &self.indirect_exports_capacity);
        growable.freeGrowableSlice(StarExport, self.memory, &self.star_exports, &self.star_exports_capacity);
        growable.freeGrowableSlice(ImportAttribute, self.memory, &self.import_attributes, &self.import_attributes_capacity);
        self.has_top_level_await = false;
    }

    pub fn addRequest(self: *Record, module_name: atom.Atom) !u32 {
        const index = self.requests.len;
        (try growable.growSliceBy(Request, self.memory, &self.requests, &self.requests_capacity, 1))[0] = .{ .module_name = module_name };
        return @intCast(index);
    }

    pub fn addImport(
        self: *Record,
        request_index: u32,
        import_name: atom.Atom,
        local_name: atom.Atom,
        var_idx: u16,
        is_namespace: bool,
    ) !void {
        (try growable.growSliceBy(Import, self.memory, &self.imports, &self.imports_capacity, 1))[0] = .{
            .request_index = request_index,
            .import_name = import_name,
            .local_name = local_name,
            .var_idx = var_idx,
            .is_namespace = is_namespace,
        };
    }

    pub fn addExport(self: *Record, export_name: atom.Atom, local_name: atom.Atom) !void {
        (try growable.growSliceBy(Export, self.memory, &self.exports, &self.exports_capacity, 1))[0] = .{
            .export_name = export_name,
            .local_name = local_name,
        };
    }

    /// Drops `exports[index]` (a TypeScript export naming only a type).
    pub fn removeExport(self: *Record, index: usize) void {
        std.mem.copyForwards(Export, self.exports[index .. self.exports.len - 1], self.exports[index + 1 ..]);
        self.exports.len -= 1;
    }

    pub fn addIndirectExport(
        self: *Record,
        request_index: u32,
        export_name: atom.Atom,
        import_name: atom.Atom,
        is_namespace: bool,
    ) !void {
        (try growable.growSliceBy(IndirectExport, self.memory, &self.indirect_exports, &self.indirect_exports_capacity, 1))[0] = .{
            .request_index = request_index,
            .export_name = export_name,
            .import_name = import_name,
            .is_namespace = is_namespace,
        };
    }

    pub fn addStarExport(self: *Record, request_index: u32) !void {
        (try growable.growSliceBy(StarExport, self.memory, &self.star_exports, &self.star_exports_capacity, 1))[0] = .{
            .request_index = request_index,
        };
    }

    pub fn addImportAttribute(self: *Record, request_index: u32, key: atom.Atom, value: atom.Atom) !void {
        (try growable.growSliceBy(ImportAttribute, self.memory, &self.import_attributes, &self.import_attributes_capacity, 1))[0] = .{
            .request_index = request_index,
            .key = key,
            .value = value,
        };
    }
};
