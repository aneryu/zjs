//! `FunctionDefImpl` — mirrors `JSFunctionDef`.
//!
//! This is the Phase 1 compilation state used by the parser to
//! collect variable bindings, scopes, labels, and temporary bytecode.
//! After Phase 2/Phase 3 pipeline, it's lowered to `FunctionBytecode`
//! (`JSFunctionBytecode` at `quickjs.c`).

const std = @import("std");
const SourceText = @import("source_text.zig").SourceText;
const bytecode = @import("../bytecode.zig");
const builtin = @import("builtin");
const atom = @import("../core/atom.zig");
const bigint_mod = @import("../core/bigint.zig");
const runtime = @import("../runtime.zig");
const JSValue = @import("../core/value.zig").JSValue;
const compiler = @import("../compiler/root.zig");
const growable = @import("growable.zig");
const growSliceBy = growable.growSliceBy;
const freeGrowableSlice = growable.freeGrowableSlice;
const function_bytecode = bytecode.function_bytecode;
const binding_rules = bytecode.binding_rules;

const function_bytecode_mod = function_bytecode;

fn freeOwnedValue(value: JSValue, rt: anytype) void {
    // A constant-pool BigInt that never reached a published
    // FunctionBytecode is still reserved: nothing else will free it.
    if (bigint_mod.BigInt.destroyIfReservedValue(rt, value)) return;
}

pub const FunctionKind = function_bytecode_mod.FunctionKind;

/// Mirrors `JSParseFunctionEnum`.
pub const ParseFunctionKind = enum(u7) {
    statement,
    var_, // renamed from 'var' (reserved keyword in Zig)
    expr,
    arrow,
    getter,
    setter,
    method,
    class_static_init,
    class_constructor,
    derived_class_constructor,
};

pub const ClosureType = function_bytecode_mod.ClosureType;
pub const VarKind = function_bytecode_mod.VarKind;
pub const VarDef = function_bytecode_mod.VarDef;

/// Mirrors `JSVarScope`.
pub const VarScope = struct {
    parent: i32, // index into scopes of the enclosing scope
    first: i32, // index into vars of the last variable in this scope
    /// This scope or an enclosing one in the same function is a `with` body.
    inside_with: bool = false,
};

pub const ClosureVar = function_bytecode_mod.ClosureVar;

pub const EvalBindingTarget = function_bytecode_mod.EvalBindingTarget;

pub const GlobalVar = function_bytecode_mod.GlobalVar;

/// Compile-only state for the single QuickJS `js_create_function`
/// preparation pass.  A FunctionDef is prepared before any child and is
/// resolved only after every child has completed.
pub const FinalizationState = enum {
    unprepared,
    prepared,
    resolved,
};

pub const ScopeLinkCache = enum { disabled, unproven, proven };

// Shared with the parser route test; production has no counters or stores.
pub const ScopeProofTestCounters = if (builtin.is_test) struct {
    pub threadlocal var validations: usize = 0;
    pub threadlocal var cache_hits: usize = 0;
} else void;

/// Scope, variable, and argument indices are u16 bytecode operands: refuse
/// the entry that would not fit instead of truncating it.
fn checkU16Index(next_index: usize) error{BytecodeOverflow}!void {
    if (next_index > std.math.maxInt(u16)) return error.BytecodeOverflow;
}

/// Mirrors `JSFunctionDef`.
pub const FunctionDefImpl = struct {
    /// Ordinary buffers. Same account as `artifacts`, probed on alloc.
    allocator: std.mem.Allocator,
    /// Facade that owns `function_var_index`. It outlives the parser arena
    /// and does not fire the per-allocation probe.
    artifacts: std.mem.Allocator,
    atoms: *atom.AtomTable,
    parent: ?*FunctionDefImpl = null,
    discard_next: ?*FunctionDefImpl = null,
    /// This child's slot in the parent's constant pool once appended.
    parent_cpool_idx: ?u16 = null,
    parent_scope_level: i32 = 0,

    // Flags — packed as in QuickJS
    is_eval: bool = false,
    is_global_var: bool = false,
    is_module: bool = false,
    is_direct_eval: bool = false,
    has_home_object: bool = false,
    has_prototype: bool = false,
    has_simple_parameter_list: bool = true,
    /// `vars[0..parameter_var_count]` hold the names bound by destructuring
    /// or rest-pattern parameters (BoundNames of the formals beyond `args`).
    parameter_var_count: u32 = 0,
    has_parameter_expressions: bool = false,
    has_use_strict: bool = false,
    has_eval_call: bool = false,
    has_arguments_binding: bool = false,
    has_this_binding: bool = false,
    new_target_allowed: bool = false,
    super_call_allowed: bool = false,
    super_allowed: bool = false,
    arguments_allowed: bool = false,
    is_derived_class_constructor: bool = false,
    need_home_object: bool = false,
    is_indirect_eval: bool = false,
    /// QuickJS reaches `var_object_test` (qjs:32973) only from binding-walk
    /// events: a `<with>` row on the current chain (qjs:33037-33042), the
    /// current function's var_object/arg_var_object (qjs:33180-33192), a
    /// parent-chain environment (qjs:33217-33267), or an eval closure row
    /// (qjs:33307).  It never asks "may this function need dynamic-env
    /// probes" once per operand.  This monotone flag records that a
    /// runtime-var-ref closure row naming a dynamic-env object atom was
    /// appended (see `addClosureVar`, the single closure-row growth path),
    /// so resolve_variables can gate its per-op probe qualification on one
    /// load.  Never cleared: rows are never removed, so a true value stays
    /// an exact "such a row exists" fact for the def's lifetime, and a
    /// false value proves no probe walk can ever be required.
    closure_var_may_have_dynamic_env: bool = false,

    func_kind: FunctionKind = .normal,
    func_type: ParseFunctionKind = .statement,
    is_strict_mode: bool = false,
    /// qjs `fd->is_func_expr && fd->func_name != JS_ATOM_NULL`: this def
    /// is a *named* function expression. Its self-binding var
    /// (`func_var_idx`, kind `.function_name`) and the matching
    /// `special_object THIS_FUNC ; put_loc` prologue materialize lazily on
    /// the first falling-through reference — mirroring qjs, where
    /// add_func_var is only called from resolve_scope_var
    /// and add_eval_variables,
    /// never unconditionally.
    is_named_func_expr: bool = false,
    func_name: atom.Atom,

    // Variables
    vars: []VarDef = &.{},
    vars_capacity: usize = 0,
    /// Small functions resolve bindings by walking their rows and scope links.
    binding_indexes: ?*BindingIndexes = null,
    /// Direct-eval code whose caller's environment includes a `with` object
    /// (seeded as a `with_object` closure variable).
    eval_inside_with: bool = false,
    /// `var` declarations that reused an existing parameter or function var:
    /// the var row keeps its first origin scope, so the redeclaration check
    /// for a later lexical declaration also consults these.
    reused_var_origins: std.ArrayList(ReusedVarOrigin) = .empty,
    /// Allocate the lookup tables only when a closure scan needs an index.
    closure_indexes: ?*ClosureIndexes = null,
    closure_names_scanned: bool = false,
    var_count: i32 = 0,
    args: []VarDef = &.{},
    args_capacity: usize = 0,
    arg_count: i32 = 0,
    defined_arg_count: i32 = 0,
    /// qjs `JSFunctionDef.var_ref_count`: number of local/argument
    /// bindings captured so far. It is advanced by the first capture
    /// event, independently from `closure_var_count` (which describes
    /// cells imported by this function from its parent).
    var_ref_count: i32 = 0,
    finalization_state: FinalizationState = .unprepared,
    /// Enabled only while this def is an active finalizer ancestor. A
    /// structural proof, not finalization_state, advances it to proven.
    /// Parsing and standalone resolver calls never retain a cached proof.
    scope_link_cache: ScopeLinkCache = .disabled,
    var_object_idx: ?u16 = null,
    arg_var_object_idx: ?u16 = null,
    arguments_var_idx: ?u16 = null,
    arguments_arg_idx: ?u16 = null,
    func_var_idx: ?u16 = null,
    this_var_idx: ?u16 = null,
    new_target_var_idx: ?u16 = null,
    this_active_func_var_idx: ?u16 = null,
    home_object_var_idx: ?u16 = null,

    // Scopes
    scope_level: i32 = 0,
    /// Scope whose OP_enter_scope is intentionally suppressed because
    /// instantiate_hoisted_definitions and its lexical initialization are
    /// injected at the function body boundary.  Like QuickJS, a freshly
    /// allocated FunctionDef has no body until its parser/default-ctor
    /// producer pushes one; the synthetic class-fields aggregator is the
    /// intentional no-body exception.
    body_scope: i32 = -1,
    scope_first: i32 = -1,
    scope_count: i32 = 0,
    scopes: []VarScope = &.{},
    scopes_capacity: usize = 0,

    // Global variables
    global_vars: []GlobalVar = &.{},
    global_vars_capacity: usize = 0,
    global_var_count: i32 = 0,

    /// Compact temporary-bytecode emission backend for this function.
    /// Heap-allocated when parse begins; released in `deinit` or at the
    /// resolve_variables consumption point. One optional pointer keeps
    /// `@sizeOf` impact minimal.
    builder: ?*compiler.Builder = null,

    // Constant pool
    cpool: []JSValue = &.{},
    cpool_capacity: usize = 0,
    cpool_count: i32 = 0,

    // Closure variables
    closure_var: []ClosureVar = &.{},
    closure_var_capacity: usize = 0,
    closure_var_count: i32 = 0,

    // pc2line table
    filename: atom.Atom,
    /// Stable ScriptOrModule identity, separately owned from `filename` so
    /// direct eval can retain its caller's referrer while displaying <eval>.
    script_or_module: atom.Atom,
    // Source coordinates are one-based at the compiler boundary. Even a
    // synthetic/no-source FunctionDef therefore has the canonical (1,1)
    // pc2line header rather than a separate zero-coordinate sentinel.
    line_num: i32 = 1,
    col_num: i32 = 1,
    /// This function's source: a view of text it shares with the functions
    /// nested in it (`source_text.zig`). Finalization moves the reference to
    /// the FB.
    source_text: ?SourceText.View = null,
    /// Where the function sits in the compile unit's source, recorded as it
    /// is parsed. The parser turns the ranges into views once the whole unit
    /// has been read (`ParseState.assignFunctionSources`): a nested function
    /// is finished before the function whose text it will share.
    source_range: ?SourceRange = null,

    // Child functions (nested functions)
    child_list: []*FunctionDefImpl = &.{},
    child_list_capacity: usize = 0,

    pub fn init(allocator: std.mem.Allocator, artifacts: std.mem.Allocator, atoms: *atom.AtomTable, name: atom.Atom) FunctionDefImpl {
        return .{
            .allocator = allocator,
            .artifacts = artifacts,
            .atoms = atoms,
            .func_name = name,
            .filename = name,
            .script_or_module = name,
        };
    }

    /// The Builder, resolution product and lowered carrier of this
    /// function. They are released when the function is lowered, so they
    /// stay on the native account even when `allocator` is a compile arena
    /// that would hold every function's code buffers until the compile ends.
    pub inline fn pipelineAllocator(self: *const FunctionDefImpl) std.mem.Allocator {
        return self.artifacts;
    }

    pub const SourceRange = struct { start: u32, end: u32 };

    /// Give this function a text of its own holding a copy of `source`.
    pub fn replaceSourceText(self: *FunctionDefImpl, source: []const u8) !void {
        // The finished FunctionBytecode adopts the reference and frees the
        // text natively, so it comes from the artifact account, not
        // `allocator`.
        const text = (try SourceText.create(self.artifacts, source)) orelse return error.OutOfMemory;
        self.setSourceView(.{ .text = text, .off = 0, .len = text.len });
    }

    /// Adopt `view` (and its reference), releasing any previous one.
    pub fn setSourceView(self: *FunctionDefImpl, view: SourceText.View) void {
        const old = self.source_text;
        self.source_text = view;
        if (old) |existing| self.releaseSourceView(existing);
    }

    fn releaseSourceView(self: *FunctionDefImpl, view: SourceText.View) void {
        if (view.text.release()) |allocation| self.artifacts.free(allocation);
    }

    pub fn sourceTextBytes(self: *const FunctionDefImpl) ?[]const u8 {
        const view = self.source_text orelse return null;
        return view.bytes();
    }

    pub fn deinitInitFailure(self: *FunctionDefImpl) void {
        self.func_name = atom.null_atom;
        self.filename = atom.null_atom;
        self.script_or_module = atom.null_atom;
        // A root emitter attaches its Builder before the first token is
        // lexed (`State.ensureBuilderForFd`), so an initializer that
        // fails after that point owns one exactly like a fully built
        // FunctionDef does. Release it on the same terms as `deinit`.
        if (self.builder) |v2b| {
            self.builder = null;
            v2b.destroy(self.pipelineAllocator());
        }
        freeGrowableSlice(VarScope, self.allocator, &self.scopes, &self.scopes_capacity);
        self.scope_count = 0;
    }

    /// Append a `VarScope` to `scopes`. Mirrors `push_scope`:
    /// the new scope records its parent index
    /// and inherits the current visible binding head. Returns the index
    /// of the newly added scope (== new `scope_level`).
    pub fn appendScope(self: *FunctionDefImpl, parent: i32) !i32 {
        try checkU16Index(self.scopes.len);
        self.invalidateScopeLinkCache();
        const tail = try growSliceBy(VarScope, self.allocator, &self.scopes, &self.scopes_capacity, 1);
        const inside_with = parent >= 0 and self.scopes[@intCast(parent)].inside_with;
        tail[0] = .{ .parent = parent, .first = self.scope_first, .inside_with = inside_with };
        self.scope_count += 1;
        const idx: i32 = @intCast(self.scopes.len - 1);
        return idx;
    }

    /// Destructively rebuild the final scope linkage once, exactly where
    /// QuickJS does so at the start of `js_create_function`.
    /// From this point onward `scopes[].first`
    /// and `VarDef.scope_next` are the sole lexical-chain authority.
    pub fn rebuildFinalScopeLinks(self: *FunctionDefImpl) error{InvalidScope}!void {
        self.invalidateScopeLinkCache();
        if (self.scopes.len == 0 or self.scope_count != @as(i32, @intCast(self.scopes.len))) return error.InvalidScope;
        if (self.scopes[0].parent != -1) return error.InvalidScope;
        if (self.has_parameter_expressions) {
            if (self.scopes.len <= 1 or self.scopes[1].parent != -1) return error.InvalidScope;
        }
        if (self.body_scope >= 0 and @as(usize, @intCast(self.body_scope)) >= self.scopes.len) {
            return error.InvalidScope;
        }

        for (self.scopes, 0..) |*scope, scope_index| {
            if (scope_index != 0) {
                if (scope.parent < -1 or
                    (scope.parent >= 0 and @as(usize, @intCast(scope.parent)) >= scope_index))
                {
                    return error.InvalidScope;
                }
            }
            scope.first = -1;
        }
        if (self.has_parameter_expressions) {
            self.scopes[1].first = function_bytecode_mod.arg_scope_end;
        }

        for (self.vars, 0..) |*vd, index| {
            if (vd.scope_level < 0 or @as(usize, @intCast(vd.scope_level)) >= self.scopes.len) {
                return error.InvalidScope;
            }
            vd.scope_next = self.scopes[@intCast(vd.scope_level)].first;
            self.scopes[@intCast(vd.scope_level)].first = @intCast(index);
        }
        var scope_index: usize = 2;
        while (scope_index < self.scopes.len) : (scope_index += 1) {
            const parent = self.scopes[scope_index].parent;
            if (parent < 0) return error.InvalidScope;
            if (self.scopes[scope_index].first < 0) {
                self.scopes[scope_index].first = self.scopes[@intCast(parent)].first;
            }
        }
        for (self.vars) |*vd| {
            if (vd.scope_next < 0 and vd.scope_level > 1) {
                const parent = self.scopes[@intCast(vd.scope_level)].parent;
                if (parent < 0) return error.InvalidScope;
                vd.scope_next = self.scopes[@intCast(parent)].first;
            }
        }

        self.scope_first = if (self.scope_level >= 0 and
            @as(usize, @intCast(self.scope_level)) < self.scopes.len)
            self.scopes[@intCast(self.scope_level)].first
        else
            -1;
    }

    /// Prove the finalized lexical topology without allocating or changing
    /// it.  QuickJS rebuilds these links once in `js_create_function`, then
    /// its resolver consumes them without per-node bounds/cycle checks.  V2
    /// always proves the current function at resolution entry. Active
    /// ancestors may share a proof until the next topology mutation, while
    /// standalone walkers retain their defensive checks.
    ///
    /// Scope 0 and scope 1 have independent terminal sentinels.  Every
    /// deeper scope either owns an exact-scope prefix or inherits its
    /// already-proven parent head, matching `rebuildFinalScopeLinks` above.
    pub fn validateFinalScopeLinks(self: *const FunctionDefImpl) error{InvalidScope}!void {
        if (builtin.is_test) ScopeProofTestCounters.validations += 1;
        if (self.scopes.len == 0) {
            // Synthetic resolve_variables fixtures may contain no lexical
            // scopes at all.  The retained per-operand scope bound prevents
            // a trusted walker from indexing this vacuous topology.
            if (self.scope_count != 0 or self.body_scope >= 0 or self.scope_first != -1) {
                return error.InvalidScope;
            }
            return;
        }
        if (self.scopes.len > std.math.maxInt(i32) or
            self.vars.len > @as(usize, std.math.maxInt(u16)) + 1 or
            self.scope_count != @as(i32, @intCast(self.scopes.len)))
        {
            return error.InvalidScope;
        }
        if (self.scopes[0].parent != -1) return error.InvalidScope;
        if (self.has_parameter_expressions and
            (self.scopes.len <= 1 or self.scopes[1].parent != -1))
        {
            return error.InvalidScope;
        }
        if (self.body_scope >= 0 and @as(usize, @intCast(self.body_scope)) >= self.scopes.len) {
            return error.InvalidScope;
        }

        for (self.scopes, 0..) |scope, scope_index| {
            if (scope_index != 0 and
                (scope.parent < -1 or
                    (scope.parent >= 0 and @as(usize, @intCast(scope.parent)) >= scope_index)))
            {
                return error.InvalidScope;
            }
            if (scope_index >= 2 and scope.parent < 0) return error.InvalidScope;

            const expected_terminal: i32 = if (scope_index == 0)
                -1
            else if (scope_index == 1)
                if (self.has_parameter_expressions)
                    function_bytecode_mod.arg_scope_end
                else
                    -1
            else
                self.scopes[@intCast(scope.parent)].first;

            var index = scope.first;
            var visited: usize = 0;
            while (index != expected_terminal) {
                if (index < 0 or
                    @as(usize, @intCast(index)) >= self.vars.len or
                    visited >= self.vars.len)
                {
                    return error.InvalidScope;
                }
                visited += 1;
                const vd = self.vars[@intCast(index)];
                if (vd.scope_level != @as(i32, @intCast(scope_index))) {
                    return error.InvalidScope;
                }
                index = vd.scope_next;
            }
        }

        // Unlinked pseudo rows are valid, but every row still names a real
        // lexical level.  This also protects later flat scope-0 scans.
        for (self.vars) |vd| {
            if (vd.scope_level < 0 or @as(usize, @intCast(vd.scope_level)) >= self.scopes.len) {
                return error.InvalidScope;
            }
        }
    }

    fn invalidateScopeLinkCache(self: *FunctionDefImpl) void {
        if (self.scope_link_cache != .disabled) self.scope_link_cache = .unproven;
    }

    pub fn proveAncestorScopeLinks(self: *FunctionDefImpl) error{InvalidScope}!void {
        if (self.scope_link_cache == .proven) {
            if (builtin.is_test) ScopeProofTestCounters.cache_hits += 1;
            return;
        }
        try self.validateFinalScopeLinks();
        if (self.scope_link_cache == .unproven) self.scope_link_cache = .proven;
    }

    /// Release the parse-only GlobalVar ledger only after its hoist plan
    /// has been installed successfully into resolved bytecode.
    pub fn consumeGlobalVars(self: *FunctionDefImpl) void {
        const globals = self.global_vars;
        const capacity = self.global_vars_capacity;
        self.global_vars = &.{};
        self.global_vars_capacity = 0;
        self.global_var_count = 0;
        if (self.binding_indexes) |indexes| {
            indexes.global_var_names.clearRetainingCapacity();
            indexes.global_vars_indexed_len = 0;
        }
        for (globals) |*gv| {
            gv.var_name = atom.null_atom;
        }
        if (capacity != 0) self.allocator.free(globals.ptr[0..capacity]);
    }

    /// Mirror qjs add_func_var: create the named
    /// function expression's self-binding var on demand, idempotent via
    /// `func_var_idx`. QuickJS marks the binding const only when the
    /// defining function is strict; sloppy writes are discarded during
    /// scope resolution instead of reaching the runtime cell.
    pub fn ensureFuncExprSelfBinding(self: *FunctionDefImpl) !u16 {
        if (self.func_var_idx) |idx| return idx;
        // add_func_var uses add_var, not add_scope_var: the binding is
        // a special fallback after ordinary scopes/vars/arguments and
        // must not participate in the lexical scope linked list.
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = self.func_name,
            .scope_level = 0,
            // qjs add_var zero-initializes scope_next. These special
            // fallbacks are intentionally outside scopes[].first.
            .scope_next = 0,
            .is_const = self.is_strict_mode,
            .var_kind = .function_name,
        }));
        self.func_var_idx = idx;
        return idx;
    }

    /// QuickJS pseudo bindings are appended with `add_var`, after the
    /// ordinary scope graph has been built. They are deliberately absent
    /// from `scopes[].first`: `resolve_pseudo_var` reaches them only after
    /// ordinary current-scope lookup has failed.
    pub fn ensureThisBinding(self: *FunctionDefImpl) !u16 {
        if (self.this_var_idx) |idx| return idx;
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = atom.ids.this_,
            .scope_level = 0,
            .scope_next = 0,
            .is_lexical = self.is_derived_class_constructor,
            .var_kind = .normal,
        }));
        if (self.is_derived_class_constructor) {
            // resolve_labels owns the single TDZ initialization in
            // the function prologue.
            self.vars[idx].tdz_emitted_at_decl = true;
        }
        self.this_var_idx = idx;
        return idx;
    }

    pub fn ensureNewTargetBinding(self: *FunctionDefImpl) !u16 {
        if (self.new_target_var_idx) |idx| return idx;
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = atom.ids.new_target,
            .scope_level = 0,
            .scope_next = 0,
            .var_kind = .normal,
        }));
        self.new_target_var_idx = idx;
        return idx;
    }

    pub fn ensureThisActiveFunctionBinding(self: *FunctionDefImpl) !u16 {
        if (self.this_active_func_var_idx) |idx| return idx;
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = atom.ids.this_active_func,
            .scope_level = 0,
            .scope_next = 0,
            .var_kind = .normal,
        }));
        self.this_active_func_var_idx = idx;
        return idx;
    }

    pub fn ensureHomeObjectBinding(self: *FunctionDefImpl) !u16 {
        // QuickJS publishes need_home_object when either the explicit
        // parser bit or the resolved home-object pseudo local is present.
        self.need_home_object = true;
        if (self.home_object_var_idx) |idx| return idx;
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = atom.ids.home_object,
            .scope_level = 0,
            .scope_next = 0,
            .var_kind = .normal,
        }));
        self.home_object_var_idx = idx;
        return idx;
    }

    /// Mirror qjs add_arguments_var: the field, rather than a name scan,
    /// owns the identity. An explicit parameter named `arguments` does
    /// not suppress this pseudo binding when direct eval requires it.
    pub fn ensureArgumentsBinding(self: *FunctionDefImpl) !u16 {
        if (self.arguments_var_idx) |idx| return idx;
        const idx: u16 = @intCast(try self.appendVar(.{
            .var_name = atom.ids.arguments,
            .scope_level = 0,
            .scope_next = 0,
            .var_kind = .normal,
        }));
        self.arguments_var_idx = idx;
        return idx;
    }

    /// Mirror qjs add_arguments_arg. This is the sole pseudo binding that
    /// is manually linked into a scope after normal scope construction.
    /// If an explicit parameter binding already occupies argument scope,
    /// it wins and no synthetic alias is recorded for the prologue copy.
    pub fn ensureArgumentsArgumentBinding(self: *FunctionDefImpl) !void {
        // This is callable after the ordinary one-shot rebuild, including
        // while a descendant resolves a prepared parent.  Refuse malformed
        // input before following it, and leave a freshly proven topology
        // before any caller can resume a trusted production walk.
        try self.validateFinalScopeLinks();
        if (self.arguments_arg_idx != null) return;
        const argument_scope_level: i32 = 1;
        if (@as(usize, @intCast(argument_scope_level)) >= self.scopes.len) {
            return error.InvalidScope;
        }

        var scope_idx = self.scopes[@intCast(argument_scope_level)].first;
        while (scope_idx >= 0) {
            if (@as(usize, @intCast(scope_idx)) >= self.vars.len) return error.InvalidScope;
            const vd = self.vars[@intCast(scope_idx)];
            if (vd.scope_level != argument_scope_level) break;
            if (vd.var_name == atom.ids.arguments) return;
            scope_idx = vd.scope_next;
        }

        const old_head = self.scopes[@intCast(argument_scope_level)].first;
        const idx = try self.appendVar(.{
            .var_name = atom.ids.arguments,
            .scope_level = argument_scope_level,
            .scope_next = old_head,
            .is_lexical = true,
            .var_kind = .normal,
        });
        self.scopes[@intCast(argument_scope_level)].first = idx;
        self.arguments_arg_idx = @intCast(idx);
        // A scope nested in the parameter list (a class expression in a
        // default) ends its chain at the argument scope's old head; only a
        // chain into scope 1 can name a scope-1 variable, so retarget those.
        if (old_head >= 0) {
            for (self.scopes[2..]) |*scope| {
                if (scope.first == old_head) scope.first = idx;
            }
            for (self.vars[0..@intCast(idx)]) |*vd| {
                if (vd.scope_level >= 2 and vd.scope_next == old_head) vd.scope_next = idx;
            }
        }
        try self.validateFinalScopeLinks();
    }

    /// `arguments_var_idx` is also used for the lazy pseudo binding that
    /// represents the function's body arguments object. A source-level
    /// `var arguments` replaces that pseudo row with a real function var;
    /// its parser origin is retained in `scope_next` (the synthetic row
    /// has the zero origin used by `add_var`). Parameter-initializer
    /// closures need this distinction: without a body declaration they
    /// share the function arguments binding, while `var arguments`
    /// deliberately shadows it with a separate body binding.
    pub fn hasExplicitArgumentsVar(self: *const FunctionDefImpl) bool {
        const idx: usize = self.arguments_var_idx orelse return false;
        if (idx >= self.vars.len) return false;
        return self.vars[idx].scope_next != 0;
    }

    /// Append a `VarDef` to `vars`. Mirrors `add_var`.
    /// The caller is responsible for setting
    /// `scope_level`, `var_kind`, `is_lexical`, `is_const`. The atom id
    /// is copied by value; the atom table is not consulted.
    /// Returns the index of the new var.
    pub noinline fn appendVar(self: *FunctionDefImpl, var_def: VarDef) !i32 {
        try checkU16Index(self.vars.len);
        self.invalidateScopeLinkCache();
        const tail = try growSliceBy(VarDef, self.allocator, &self.vars, &self.vars_capacity, 1);
        tail[0] = var_def;
        tail[0].var_name = var_def.var_name;
        self.var_count += 1;
        const idx: i32 = @intCast(self.vars.len - 1);
        return idx;
    }

    pub fn appendGlobalVar(self: *FunctionDefImpl, global_var: GlobalVar) !void {
        const tail = try growSliceBy(GlobalVar, self.allocator, &self.global_vars, &self.global_vars_capacity, 1);
        tail[0] = global_var;
        tail[0].var_name = global_var.var_name;
        self.global_var_count = @intCast(self.global_vars.len);
    }

    /// Append a formal argument definition. Mirrors the `args` side of
    /// QuickJS function metadata; parser lowering resolves matching
    /// identifier references to `get_arg*` opcodes.
    pub fn appendArg(self: *FunctionDefImpl, var_def: VarDef) !i32 {
        try checkU16Index(self.args.len);
        const tail = try growSliceBy(VarDef, self.allocator, &self.args, &self.args_capacity, 1);
        tail[0] = var_def;
        tail[0].var_name = var_def.var_name;
        self.arg_count = @intCast(self.args.len);
        self.defined_arg_count = @intCast(self.args.len);
        return @intCast(self.args.len - 1);
    }

    /// Append a child FunctionDefImpl to `child_list`. Mirrors
    /// `list_add_tail(&fd->link, &parent->child_list)` in
    /// `js_new_function_def`. The parent takes
    /// ownership of the child pointer.
    pub fn addChild(self: *FunctionDefImpl, child: *FunctionDefImpl) !void {
        const tail = try growSliceBy(*FunctionDefImpl, self.allocator, &self.child_list, &self.child_list_capacity, 1);
        child.parent = self;
        child.discard_next = null;
        tail[0] = child;
    }

    /// Mirror `add_scope_var`: add a var and
    /// attach it to `scope_level`'s scope (updates `scope_first`).
    pub const ScopeVarOptions = struct { is_lexical: bool = false, is_const: bool = false };

    pub fn addScopeVar(
        self: *FunctionDefImpl,
        name: atom.Atom,
        var_kind: VarKind,
        scope_level: i32,
        options: ScopeVarOptions,
    ) !i32 {
        const is_lexical = options.is_lexical;
        const is_const = options.is_const;
        const prev_first: i32 = if (scope_level >= 0 and @as(usize, @intCast(scope_level)) < self.scopes.len)
            self.scopes[@intCast(scope_level)].first
        else
            -1;
        const idx = try self.appendVar(.{
            .var_name = name,
            .scope_level = scope_level,
            .scope_next = prev_first,
            .is_lexical = is_lexical,
            .is_const = is_const,
            .var_kind = var_kind,
        });
        if (scope_level >= 0 and @as(usize, @intCast(scope_level)) < self.scopes.len) {
            self.scopes[@intCast(scope_level)].first = idx;
            self.scope_first = idx;
        }
        return idx;
    }

    /// Append a closure variable entry. Used for top-level module/eval
    /// bindings and, later, captured parent-scope variables.
    pub fn addClosureVar(self: *FunctionDefImpl, init_value: ClosureVar.Init) !i32 {
        const tail = try growSliceBy(ClosureVar, self.allocator, &self.closure_var, &self.closure_var_capacity, 1);
        tail[0] = ClosureVar.init(init_value);
        tail[0].var_name = init_value.var_name;
        self.closure_var_count = @intCast(self.closure_var.len);
        // Maintain the dynamic-env possibility flag at the single growth
        // point (qjs:32973 var_object_test precondition; see the field
        // doc).  The predicate mirrors the resolver's per-row test in
        // `closureVarRangeHasDynamicEnvObjects` exactly.
        if (binding_rules.closureVarIsRuntimeVarRef(tail[0]) and
            binding_rules.isDynamicEnvObjectAtom(tail[0].var_name))
        {
            self.closure_var_may_have_dynamic_env = true;
        }
        return @intCast(self.closure_var.len - 1);
    }

    const CaptureError = error{ InvalidBytecode, BytecodeOverflow };

    fn captureBinding(self: *FunctionDefImpl, vd: *VarDef) CaptureError!void {
        if (vd.open_binding_idx != function_bytecode_mod.no_open_binding) {
            vd.is_captured = true;
            return;
        }
        if (self.var_ref_count < 0) return error.InvalidBytecode;
        const next: u32 = @intCast(self.var_ref_count);
        if (next >= function_bytecode_mod.no_open_binding) return error.BytecodeOverflow;
        vd.is_captured = true;
        vd.open_binding_idx = @intCast(next);
        self.var_ref_count += 1;
    }

    /// qjs `capture_var(fd, &fd->vars[idx])`: the first real capture event
    /// assigns the stable owner-frame cell index immediately.
    pub fn captureLocal(self: *FunctionDefImpl, idx: usize) CaptureError!void {
        if (idx >= self.vars.len) return error.InvalidBytecode;
        try self.captureBinding(&self.vars[idx]);
    }

    /// qjs `capture_var(fd, &fd->args[idx])`.
    pub fn captureArg(self: *FunctionDefImpl, idx: usize) CaptureError!void {
        if (idx >= self.args.len) return error.InvalidBytecode;
        try self.captureBinding(&self.args[idx]);
    }

    const function_var_index_threshold: usize = 32;

    /// The newest function-level (`scope_level == 0`) var named `name`:
    /// QuickJS's `find_var` after the finalized lexical chain missed.
    /// Small functions scan; large ones consult `function_var_index`.
    /// A function-level var named `name`, newest first. A function
    /// expression's own name is not one: it lives outside the parameters and
    /// vars (§10.2.11) and is found last (`lookupCurrentFunctionName`).
    pub fn findFunctionVar(self: *FunctionDefImpl, name: atom.Atom) ?u16 {
        if (self.vars.len < function_var_index_threshold) return self.scanFunctionVar(name);
        const indexes = self.ensureBindingIndexes() catch return self.scanFunctionVar(name);
        if (indexes.function_var_indexed_len < self.vars.len) {
            self.catchUpFunctionVarIndex(indexes) catch return self.scanFunctionVar(name);
        }
        return indexes.function_var_index.get(name.raw());
    }

    fn scanFunctionVar(self: *const FunctionDefImpl, name: atom.Atom) ?u16 {
        var i = self.vars.len;
        while (i > 0) {
            i -= 1;
            const vd = &self.vars[i];
            if (vd.var_name == name and vd.scope_level == 0 and vd.var_kind != .function_name) return @intCast(i);
        }
        return null;
    }

    fn catchUpFunctionVarIndex(self: *FunctionDefImpl, indexes: *BindingIndexes) !void {
        // The artifact facade, not the native allocator: FunctionDefs
        // outlive the parser's arena redirect and must free where they
        // allocated.
        const allocator = self.artifacts;
        try indexes.function_var_index.ensureUnusedCapacity(allocator, @intCast(self.vars.len - indexes.function_var_indexed_len));
        for (self.vars[indexes.function_var_indexed_len..], indexes.function_var_indexed_len..) |vd, i| {
            // Later rows overwrite earlier ones: newest wins, as in the scan.
            if (vd.scope_level == 0 and vd.var_kind != .function_name) indexes.function_var_index.putAssumeCapacity(vd.var_name.raw(), @intCast(i));
        }
        indexes.function_var_indexed_len = self.vars.len;
    }

    pub const ScopeChainLookup = union(enum) {
        /// Walk the short chain directly, or thread a captured `with` object.
        walk,
        found: u16,
        /// Not on the chain; the walk ended at `end` (-1 or the argument
        /// scope marker).
        missing: i32,
    };

    /// The first var named `name` walking `scope_next` from `start_scope`'s
    /// newest var, memoized per start scope: resolving many captures from
    /// one scope would otherwise walk its whole chain once per capture.
    /// Requires final scope links.
    pub fn scopeChainFirstVar(self: *FunctionDefImpl, start_scope: i32, name: atom.Atom) !ScopeChainLookup {
        if (self.vars.len < function_var_index_threshold) return .walk;
        const indexes = try self.ensureBindingIndexes();
        if (indexes.scope_chain_start != start_scope or indexes.scope_chain_vars_len != self.vars.len) {
            indexes.scope_chain_names.clearRetainingCapacity();
            indexes.scope_chain_start = -1;
            indexes.scope_chain_has_with = false;
            var var_idx = self.scopes[@intCast(start_scope)].first;
            while (var_idx >= 0) {
                const vd = self.vars[@intCast(var_idx)];
                if (vd.var_name == atom.ids.with_object) indexes.scope_chain_has_with = true;
                const entry = try indexes.scope_chain_names.getOrPut(self.artifacts, vd.var_name.raw());
                if (!entry.found_existing) entry.value_ptr.* = @intCast(var_idx);
                var_idx = vd.scope_next;
            }
            indexes.scope_chain_end = var_idx;
            indexes.scope_chain_start = start_scope;
            indexes.scope_chain_vars_len = self.vars.len;
        }
        if (indexes.scope_chain_has_with) return .walk;
        if (indexes.scope_chain_names.get(name.raw())) |row| return .{ .found = row };
        return .{ .missing = indexes.scope_chain_end };
    }

    /// The newest var named `name` declared directly in `scope`.
    pub fn newestVarInScope(self: *FunctionDefImpl, scope: i32, name: atom.Atom) !?u16 {
        if (self.vars.len == 0) return null;
        const indexes = try self.ensureBindingIndexes();
        if (indexes.scope_var_indexed_len < self.vars.len) {
            const allocator = self.artifacts;
            try indexes.scope_var_index.ensureUnusedCapacity(allocator, @intCast(self.vars.len - indexes.scope_var_indexed_len));
            for (self.vars[indexes.scope_var_indexed_len..], indexes.scope_var_indexed_len..) |vd, i| {
                // Later rows overwrite earlier ones: newest wins on a tie.
                indexes.scope_var_index.putAssumeCapacity(scopeVarKey(vd.scope_level, vd.var_name), @intCast(i));
            }
            indexes.scope_var_indexed_len = self.vars.len;
        }
        return indexes.scope_var_index.get(scopeVarKey(scope, name));
    }

    fn scopeVarKey(scope: i32, name: atom.Atom) u64 {
        return (@as(u64, @as(u32, @bitCast(scope))) << 32) | name.raw();
    }

    pub const GlobalVarName = struct { first: u32, has_lexical: bool };

    const BindingIndexes = struct {
        /// Newest scope-0 (function-level) row per name: the flat `find_var`
        /// pass that follows a lexical-chain miss (qjs `var_htab`). Built on
        /// demand once the function has enough rows for the linear scan to
        /// matter, and brought up to date on demand: rows are append-only and
        /// a row never changes scope, so catching up is exact.
        function_var_index: std.AutoHashMapUnmanaged(u32, u16) = .empty,
        function_var_indexed_len: usize = 0,
        /// Memo of one scope-chain walk (`scopeChainFirstVar`): the first var
        /// per name along the chain from `scope_chain_start`, valid while
        /// `vars` keeps `scope_chain_vars_len` rows.
        scope_chain_names: std.AutoHashMapUnmanaged(u32, u16) = .empty,
        scope_chain_start: i32 = -1,
        scope_chain_vars_len: usize = 0,
        /// The `scope_next` that ended the walk.
        scope_chain_end: i32 = -1,
        scope_chain_has_with: bool = false,
        /// Parse-time index over `global_vars` (append-only, names and
        /// lexicality fixed at append): first row per name and whether any row
        /// of that name is lexical.
        global_var_names: std.AutoHashMapUnmanaged(u32, GlobalVarName) = .empty,
        global_vars_indexed_len: usize = 0,
        /// Newest `vars` row per (scope, name), for the scope-chain lookup of
        /// large functions: one probe per scope on the chain. Rows are
        /// append-only and never change name or scope, so catching up is exact.
        scope_var_index: std.AutoHashMapUnmanaged(u64, u16) = .empty,
        scope_var_indexed_len: usize = 0,

        fn deinit(indexes: *BindingIndexes, allocator: std.mem.Allocator) void {
            indexes.function_var_index.deinit(allocator);
            indexes.scope_chain_names.deinit(allocator);
            indexes.global_var_names.deinit(allocator);
            indexes.scope_var_index.deinit(allocator);
            allocator.destroy(indexes);
        }
    };

    fn ensureBindingIndexes(self: *FunctionDefImpl) error{OutOfMemory}!*BindingIndexes {
        if (self.binding_indexes) |indexes| return indexes;
        const indexes = try self.artifacts.create(BindingIndexes);
        indexes.* = .{};
        self.binding_indexes = indexes;
        return indexes;
    }

    const ClosureIndexes = struct {
        /// Oldest and newest row per name. Duplicate names link in append order.
        by_name: std.AutoHashMapUnmanaged(u32, ClosureRowNames) = .empty,
        next_row: std.ArrayList(u32) = .empty,
        dynamic_rows: std.ArrayList(u16) = .empty,
        indexed_rows: usize = 0,
        /// Oldest row per (closure type, variable index).
        by_source: std.AutoHashMapUnmanaged(u32, u16) = .empty,
        indexed_sources: usize = 0,

        fn deinit(indexes: *ClosureIndexes, allocator: std.mem.Allocator) void {
            indexes.by_name.deinit(allocator);
            indexes.next_row.deinit(allocator);
            indexes.dynamic_rows.deinit(allocator);
            indexes.by_source.deinit(allocator);
            allocator.destroy(indexes);
        }
    };

    fn ensureClosureIndexes(self: *FunctionDefImpl) error{OutOfMemory}!*ClosureIndexes {
        if (self.closure_indexes) |indexes| return indexes;
        const indexes = try self.artifacts.create(ClosureIndexes);
        indexes.* = .{};
        self.closure_indexes = indexes;
        return indexes;
    }

    pub const ClosureRowNames = struct { first: u16, last: u16 };
    pub const ReusedVarOrigin = struct { name: atom.Atom, scope: i32 };
    pub const no_closure_row: u32 = std.math.maxInt(u32);

    pub const ClosureRowIterator = union(enum) {
        scan: struct { rows: []const ClosureVar, name: atom.Atom, pos: usize = 0 },
        indexed: struct { next_rows: []const u32, row: u32 },

        pub fn next(self: *ClosureRowIterator) ?u16 {
            switch (self.*) {
                .scan => |*s| {
                    while (s.pos < s.rows.len) {
                        const row = s.pos;
                        s.pos += 1;
                        if (s.rows[row].var_name == s.name) return @intCast(row);
                    }
                    return null;
                },
                .indexed => |*s| {
                    if (s.row == no_closure_row) return null;
                    const row = s.row;
                    s.row = s.next_rows[row];
                    return @intCast(row);
                },
            }
        }
    };

    /// The first `global_vars` row named `name` and whether any is lexical.
    pub fn findGlobalVarName(self: *FunctionDefImpl, name: atom.Atom) ?GlobalVarName {
        if (self.global_vars.len < function_var_index_threshold) return self.scanGlobalVarName(name);
        const indexes = self.ensureBindingIndexes() catch return self.scanGlobalVarName(name);
        self.catchUpGlobalVarIndex(indexes) catch return self.scanGlobalVarName(name);
        return indexes.global_var_names.get(name.raw());
    }

    fn scanGlobalVarName(self: *const FunctionDefImpl, name: atom.Atom) ?GlobalVarName {
        var found: ?GlobalVarName = null;
        for (self.global_vars, 0..) |gv, i| {
            if (gv.var_name != name) continue;
            if (found) |*f| {
                f.has_lexical = f.has_lexical or gv.is_lexical;
            } else {
                found = .{ .first = @intCast(i), .has_lexical = gv.is_lexical };
            }
        }
        return found;
    }

    fn catchUpGlobalVarIndex(self: *FunctionDefImpl, indexes: *BindingIndexes) !void {
        if (indexes.global_vars_indexed_len == self.global_vars.len) return;
        const allocator = self.artifacts;
        try indexes.global_var_names.ensureUnusedCapacity(allocator, @intCast(self.global_vars.len - indexes.global_vars_indexed_len));
        for (self.global_vars[indexes.global_vars_indexed_len..], indexes.global_vars_indexed_len..) |gv, i| {
            const entry = indexes.global_var_names.getOrPutAssumeCapacity(gv.var_name.raw());
            if (entry.found_existing) {
                entry.value_ptr.has_lexical = entry.value_ptr.has_lexical or gv.is_lexical;
            } else {
                entry.value_ptr.* = .{ .first = @intCast(i), .has_lexical = gv.is_lexical };
            }
        }
        indexes.global_vars_indexed_len = self.global_vars.len;
    }

    /// The oldest `closure_var` row named `name`.
    pub fn findClosureRow(self: *FunctionDefImpl, name: atom.Atom) error{ OutOfMemory, BytecodeOverflow }!?u16 {
        var rows = try self.closureRowsNamed(name);
        return rows.next();
    }

    /// Every `closure_var` row named `name`, oldest first. Consume the
    /// borrowed iterator before appending more closure rows.
    pub fn closureRowsNamed(self: *FunctionDefImpl, name: atom.Atom) error{ OutOfMemory, BytecodeOverflow }!ClosureRowIterator {
        if (self.closure_var.len < function_var_index_threshold)
            return .{ .scan = .{ .rows = self.closure_var, .name = name } };
        // A single free name needs at most one scan of the closure rows.
        // Build the index when another lookup can reuse it.
        const indexed_rows = if (self.closure_indexes) |indexes| indexes.indexed_rows else 0;
        if (indexed_rows == 0 and !self.closure_names_scanned) {
            if (self.closure_var.len > std.math.maxInt(u16) + 1) return error.BytecodeOverflow;
            self.closure_names_scanned = true;
            return .{ .scan = .{ .rows = self.closure_var, .name = name } };
        }
        const indexes = try self.catchUpClosureRowIndex();
        const rows = indexes.by_name.get(name.raw());
        return .{ .indexed = .{ .next_rows = indexes.next_row.items, .row = if (rows) |r| r.first else no_closure_row } };
    }

    /// The oldest `closure_var` row of type `closure_type` whose `var_idx`
    /// is `var_idx`.
    pub fn findClosureSource(self: *FunctionDefImpl, closure_type: ClosureType, var_idx: u16) error{OutOfMemory}!?u16 {
        if (self.closure_var.len < function_var_index_threshold) {
            for (self.closure_var, 0..) |cv, row| {
                if (cv.var_idx == var_idx and cv.closureType() == closure_type) return @intCast(row);
            }
            return null;
        }
        const indexes = try self.ensureClosureIndexes();
        if (indexes.indexed_sources != self.closure_var.len) {
            const allocator = self.artifacts;
            try indexes.by_source.ensureUnusedCapacity(allocator, @intCast(self.closure_var.len - indexes.indexed_sources));
            for (self.closure_var[indexes.indexed_sources..], indexes.indexed_sources..) |cv, i| {
                const entry = indexes.by_source.getOrPutAssumeCapacity(closureSourceKey(cv.closureType(), cv.var_idx));
                if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
            }
            indexes.indexed_sources = self.closure_var.len;
        }
        return indexes.by_source.get(closureSourceKey(closure_type, var_idx));
    }

    fn closureSourceKey(closure_type: ClosureType, var_idx: u16) u32 {
        return @as(u32, @backingInt(closure_type)) << 16 | var_idx;
    }

    /// The rows naming a dynamic environment object, in row order.
    pub fn closureDynamicEnvRows(self: *FunctionDefImpl) error{ OutOfMemory, BytecodeOverflow }![]const u16 {
        if (self.closure_var.len < function_var_index_threshold) {
            for (self.closure_var) |cv| {
                if (binding_rules.isDynamicEnvObjectAtom(cv.var_name)) break;
            } else return &.{};
        }
        const indexes = try self.catchUpClosureRowIndex();
        return indexes.dynamic_rows.items;
    }

    fn catchUpClosureRowIndex(self: *FunctionDefImpl) error{ OutOfMemory, BytecodeOverflow }!*ClosureIndexes {
        if (self.closure_var.len > std.math.maxInt(u16) + 1) return error.BytecodeOverflow;
        const indexes = try self.ensureClosureIndexes();
        if (indexes.indexed_rows == self.closure_var.len) return indexes;
        const allocator = self.artifacts;
        try indexes.by_name.ensureUnusedCapacity(allocator, @intCast(self.closure_var.len - indexes.indexed_rows));
        try indexes.next_row.ensureTotalCapacity(allocator, self.closure_var.len);
        for (self.closure_var[indexes.indexed_rows..], indexes.indexed_rows..) |cv, i| {
            const row: u16 = @intCast(i);
            if (binding_rules.isDynamicEnvObjectAtom(cv.var_name)) {
                indexes.dynamic_rows.append(allocator, row) catch |err| {
                    indexes.indexed_rows = i;
                    return err;
                };
            }
            indexes.next_row.appendAssumeCapacity(no_closure_row);
            const entry = indexes.by_name.getOrPutAssumeCapacity(cv.var_name.raw());
            if (entry.found_existing) {
                indexes.next_row.items[entry.value_ptr.last] = row;
                entry.value_ptr.last = row;
            } else entry.value_ptr.* = .{ .first = row, .last = row };
        }
        indexes.indexed_rows = self.closure_var.len;
        return indexes;
    }

    /// Find a var by name, searching newest-first. Returns the var
    /// index or `-1` if not found. Mirrors the htab-free path of
    /// `find_var`.
    pub fn findVar(self: *const FunctionDefImpl, name: atom.Atom) i32 {
        var i: usize = self.vars.len;
        while (i > 0) {
            i -= 1;
            if (self.vars[i].var_name == name) return @intCast(i);
        }
        return -1;
    }

    pub fn findArg(self: *const FunctionDefImpl, name: atom.Atom) i32 {
        var i: usize = self.args.len;
        while (i > 0) {
            i -= 1;
            if (self.args[i].var_name == name) return @intCast(i);
        }
        return -1;
    }

    /// B.3.2.1 "parameterNames does not contain F": names bound by a
    /// destructuring or rest pattern in the formals live in `vars`, not `args`.
    pub fn isPatternParameterName(self: *const FunctionDefImpl, name: atom.Atom) bool {
        for (self.vars[0..@min(self.parameter_var_count, self.vars.len)]) |vd| {
            if (vd.var_name == name) return true;
        }
        return false;
    }

    pub fn appendCpool(self: *FunctionDefImpl, value: JSValue) !u32 {
        const tail = try growSliceBy(JSValue, self.allocator, &self.cpool, &self.cpool_capacity, 1);
        tail[0] = value;
        self.cpool_count = @intCast(self.cpool.len);
        return @intCast(self.cpool.len - 1);
    }

    /// Historic rc-era spelling of `appendCpool`. Under the tracing GC
    /// the pool never took a reference, so the two were byte-identical.
    pub const appendCpoolOwned = appendCpool;

    /// TGC S3-b: precise root for the GC values this def holds while the
    /// compile is in flight.
    ///
    /// `cpool` is the only GC-typed storage a `FunctionDef` owns, and it is
    /// the one that matters. What lands there: a RegExp literal's pattern
    /// and compiled-bytecode strings, a tagged template's frozen array
    /// pair, the cpool-string form of a numeric-name literal, and one
    /// reserved slot per nested function that
    /// `installChildFunctionBytecodes` later fills with the child's
    /// `FunctionBytecode`. (Ordinary string literals do NOT: they become
    /// `push_atom_value` atoms, which is the S3-b atom half. A cpool
    /// BigInt is present but is deliberately unregistered until the
    /// artifact is published, so the tracer neither marks nor sweeps it.)
    ///
    /// Until `createFunctionBytecode` publishes the artifact that plain
    /// `[]JSValue` on the Zig heap is the ONLY holder -- it is not on the
    /// stack, so even the conservative scan cannot see it, and no tracer
    /// edge reaches it. `cpool_count` is maintained equal to `cpool.len`
    /// at every growth point, so the slice is the live set.
    ///
    /// The child walk recurses. Depth is the source's function-nesting
    /// depth, which the parser already bounded with its own native
    /// stack-overflow guard while using frames orders of magnitude larger
    /// than this one, so anything that parsed can be walked here.
    pub fn traceCompileRoots(
        self: *FunctionDefImpl,
        visitor: *runtime.RootVisitor,
    ) runtime.RootTraceError!void {
        try visitor.values(self.cpool);
        for (self.child_list) |child| try child.traceCompileRoots(visitor);
    }

    pub fn deinit(self: *FunctionDefImpl, rt: anytype) void {
        self.func_name = atom.null_atom;
        self.filename = atom.null_atom;
        self.script_or_module = atom.null_atom;

        // Parse-time/error-path backstop; successful v2 lowering
        // releases the builder at its consumption point.
        if (self.builder) |v2b| {
            self.builder = null;
            v2b.destroy(self.pipelineAllocator());
        }

        freeGrowableSlice(VarDef, self.allocator, &self.vars, &self.vars_capacity);
        if (self.closure_indexes) |indexes| indexes.deinit(self.artifacts);
        self.closure_indexes = null;
        self.reused_var_origins.deinit(self.artifacts);
        if (self.binding_indexes) |indexes| indexes.deinit(self.artifacts);
        self.binding_indexes = null;

        freeGrowableSlice(VarDef, self.allocator, &self.args, &self.args_capacity);

        freeGrowableSlice(VarScope, self.allocator, &self.scopes, &self.scopes_capacity);

        freeGrowableSlice(GlobalVar, self.allocator, &self.global_vars, &self.global_vars_capacity);

        const old_cpool = self.cpool;
        const old_cpool_capacity = self.cpool_capacity;
        self.cpool = &.{};
        self.cpool_capacity = 0;
        self.cpool_count = 0;
        for (old_cpool) |*slot| {
            const value = slot.*;
            slot.* = JSValue.undefinedValue();
            freeOwnedValue(value, rt);
        }
        if (old_cpool_capacity != 0) self.allocator.free(old_cpool.ptr[0..old_cpool_capacity]);

        freeGrowableSlice(ClosureVar, self.allocator, &self.closure_var, &self.closure_var_capacity);

        if (self.source_text) |view| self.releaseSourceView(view);

        const old_child_list = self.child_list;
        const old_child_list_capacity = self.child_list_capacity;
        self.child_list = &.{};
        self.child_list_capacity = 0;
        for (old_child_list) |child| {
            child.deinit(rt);
            self.allocator.destroy(child);
        }

        self.discard_next = null;
        self.source_text = null;
        if (old_child_list_capacity != 0) self.allocator.free(old_child_list.ptr[0..old_child_list_capacity]);
    }
};

pub const FunctionDef = FunctionDefImpl;

test "closure name scans and the lazy index preserve shadowing order" {
    const rt = try runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var fd = FunctionDefImpl.init(rt.nativeAllocator(), rt.nativeAllocator(), rt.atoms, atom.ids.name);
    defer fd.deinit(rt);

    for ([_]atom.Atom{ atom.ids.name, atom.ids.length, atom.ids.name }, 0..) |name, i| {
        _ = try fd.addClosureVar(.{ .closure_type = .local, .var_name = name, .var_idx = @intCast(i) });
    }
    var scan = try fd.closureRowsNamed(atom.ids.name);
    try std.testing.expectEqual(@as(?u16, 0), scan.next());
    try std.testing.expectEqual(@as(?u16, 2), scan.next());
    try std.testing.expectEqual(@as(?u16, null), scan.next());
    try std.testing.expect(fd.closure_indexes == null);

    var indexed = try fd.closureRowsNamed(atom.ids.name);
    try std.testing.expectEqual(@as(?u16, 0), indexed.next());
    try std.testing.expectEqual(@as(?u16, 2), indexed.next());
    try std.testing.expectEqual(@as(?u16, null), indexed.next());
    _ = try fd.addClosureVar(.{ .closure_type = .arg, .var_name = atom.ids.name, .var_idx = 0 });
    var appended = try fd.closureRowsNamed(atom.ids.name);
    try std.testing.expectEqual(@as(?u16, 0), appended.next());
    try std.testing.expectEqual(@as(?u16, 2), appended.next());
    try std.testing.expectEqual(@as(?u16, 3), appended.next());
    try std.testing.expectEqual(@as(?u16, null), appended.next());
}

test "small closure lookups stay allocation-free before promotion" {
    const rt = try runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var fd = FunctionDefImpl.init(rt.nativeAllocator(), rt.nativeAllocator(), rt.atoms, atom.ids.name);
    defer fd.deinit(rt);
    for (0..FunctionDefImpl.function_var_index_threshold - 1) |i| {
        _ = try fd.addClosureVar(.{ .closure_type = .local, .var_name = atom.ids.name, .var_idx = @intCast(i) });
    }
    {
        const allocator = fd.artifacts;
        fd.artifacts = std.testing.failing_allocator;
        defer fd.artifacts = allocator;
        try std.testing.expectEqual(@as(?u16, 0), try fd.findClosureRow(atom.ids.name));
        var rows = try fd.closureRowsNamed(atom.ids.name);
        for (0..fd.closure_var.len) |i| try std.testing.expectEqual(@as(?u16, @intCast(i)), rows.next());
        try std.testing.expectEqual(@as(?u16, null), rows.next());
        try std.testing.expectEqual(@as(?u16, 1), try fd.findClosureSource(.local, 1));
        try std.testing.expectEqual(@as(usize, 0), (try fd.closureDynamicEnvRows()).len);
    }
    const dynamic = try fd.addClosureVar(.{ .closure_type = .local, .var_name = atom.ids.var_object, .var_idx = 1 });
    // Promotion itself can fail before any index is attached.
    {
        const allocator = fd.artifacts;
        fd.artifacts = std.testing.failing_allocator;
        defer fd.artifacts = allocator;
        try std.testing.expectError(error.OutOfMemory, fd.closureDynamicEnvRows());
        try std.testing.expect(fd.closure_indexes == null);
    }
    const indexes = try fd.ensureClosureIndexes();
    // Fail at the dynamic row after the earlier ordinary rows were indexed.
    try indexes.by_name.ensureUnusedCapacity(fd.artifacts, @intCast(fd.closure_var.len));
    try indexes.next_row.ensureTotalCapacity(fd.artifacts, fd.closure_var.len);
    {
        const allocator = fd.artifacts;
        fd.artifacts = std.testing.failing_allocator;
        defer fd.artifacts = allocator;
        try std.testing.expectError(error.OutOfMemory, fd.closureDynamicEnvRows());
    }
    try std.testing.expectEqualSlices(u16, &.{@intCast(dynamic)}, try fd.closureDynamicEnvRows());
    try std.testing.expectEqual(fd.closure_var.len, indexes.next_row.items.len);
    try std.testing.expectEqual(@as(?u16, 1), try fd.findClosureSource(.local, 1));
    try std.testing.expect(indexes.by_name.count() != 0);
    try std.testing.expect(indexes.by_source.count() != 0);
}

test "findFunctionVar returns the newest scope-0 row through the lazy index" {
    const rt = try runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    var fd = FunctionDefImpl.init(rt.nativeAllocator(), rt.nativeAllocator(), rt.atoms, try rt.internAtom("var-index"));
    defer fd.deinit(rt);
    _ = try fd.appendScope(-1);
    const target = try rt.internAtom("target");
    const other = try rt.internAtom("other");
    // Below the index threshold: the linear scan answers.
    _ = try fd.appendVar(.{ .var_name = target, .scope_level = 0 });
    try std.testing.expectEqual(@as(?u16, 0), fd.findFunctionVar(target));
    try std.testing.expectEqual(@as(?u16, null), fd.findFunctionVar(other));
    try std.testing.expect(fd.binding_indexes == null);
    // Grow past the threshold; a block-scoped row with the name must
    // not shadow the function-level one, a newer function-level row must.
    for (0..FunctionDefImpl.function_var_index_threshold) |_| {
        _ = try fd.appendVar(.{ .var_name = other, .scope_level = 1 });
    }
    try std.testing.expectEqual(@as(?u16, 0), fd.findFunctionVar(target));
    try std.testing.expectEqual(@as(?u16, null), fd.findFunctionVar(other));
    try std.testing.expect(fd.binding_indexes != null);
    const newest = try fd.appendVar(.{ .var_name = target, .scope_level = 0 });
    try std.testing.expectEqual(@as(?u16, @intCast(newest)), fd.findFunctionVar(target));
    const other_fn = try fd.appendVar(.{ .var_name = other, .scope_level = 0 });
    try std.testing.expectEqual(@as(?u16, @intCast(other_fn)), fd.findFunctionVar(other));
}

test "scope proof cache invalidates variable scope and late arguments mutations" {
    const rt = try runtime.JSRuntime.create(std.testing.allocator, .{});
    defer rt.destroy();
    const name = try rt.internAtom("scope-cache");
    var fd = FunctionDefImpl.init(rt.nativeAllocator(), rt.nativeAllocator(), rt.atoms, name);
    defer fd.deinit(rt);
    _ = try fd.appendScope(-1);
    _ = try fd.appendScope(-1);
    fd.has_parameter_expressions = true;
    try fd.rebuildFinalScopeLinks();

    // Standalone proof calls never enable persistence themselves.
    try fd.proveAncestorScopeLinks();
    try std.testing.expectEqual(ScopeLinkCache.disabled, fd.scope_link_cache);
    fd.scope_link_cache = .unproven;
    try fd.proveAncestorScopeLinks();
    const before = ScopeProofTestCounters.validations;
    const hits_before = ScopeProofTestCounters.cache_hits;
    try fd.proveAncestorScopeLinks();
    try std.testing.expectEqual(before, ScopeProofTestCounters.validations);
    try std.testing.expectEqual(hits_before + 1, ScopeProofTestCounters.cache_hits);

    const bad = try fd.appendVar(.{ .var_name = name, .scope_level = 99 });
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    try std.testing.expectError(error.InvalidScope, fd.proveAncestorScopeLinks());
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    fd.vars[@intCast(bad)].scope_level = 0;
    try fd.proveAncestorScopeLinks();

    _ = try fd.addScopeVar(name, .normal, 1, .{ .is_lexical = true });
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    try fd.proveAncestorScopeLinks();
    try fd.ensureArgumentsArgumentBinding();
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    try fd.proveAncestorScopeLinks();

    const scope = try fd.appendScope(-1);
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    try std.testing.expectError(error.InvalidScope, fd.proveAncestorScopeLinks());
    fd.scopes[@intCast(scope)] = .{ .parent = 1, .first = fd.scopes[1].first };
    try fd.proveAncestorScopeLinks();
    try fd.rebuildFinalScopeLinks();
    try std.testing.expectEqual(ScopeLinkCache.unproven, fd.scope_link_cache);
    try fd.proveAncestorScopeLinks();

    // Revoking the traversal lease restores defensive standalone calls,
    // including callers that directly mutate the public fixture fields.
    fd.scope_link_cache = .disabled;
    const alias: usize = fd.arguments_arg_idx.?;
    fd.vars[alias].scope_next = @intCast(alias);
    try std.testing.expectError(error.InvalidScope, fd.proveAncestorScopeLinks());
}
