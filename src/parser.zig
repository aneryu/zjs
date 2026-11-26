//! Owns parser diagnostics, token-to-bytecode lowering, and module syntax.
const runtime_owner = @import("runtime.zig");
const BumpArena = @import("core/bump_arena.zig").BumpArena;
pub const subsystem_name = "parser";
pub const diagnostics = struct {
    const std = @import("std");
    const atom = @import("core/atom.zig");

    pub const Position = struct {
        offset: usize = 0,
        line: u32 = 1,
        column: u32 = 1,
    };

    pub const SyntaxError = struct {
        memory: std.mem.Allocator,
        atoms: *atom.AtomTable,
        message: []u8,
        filename: atom.Atom = atom.null_atom,
        position: Position,

        pub fn create(allocator: std.mem.Allocator, atoms: *atom.AtomTable, filename: atom.Atom, position: Position, message: []const u8) !SyntaxError {
            const owned: []u8 = if (message.len == 0) &.{} else try allocator.alloc(u8, message.len);
            errdefer if (owned.len != 0) allocator.free(owned);
            if (message.len != 0) @memcpy(owned, message);
            return .{
                .memory = allocator,
                .atoms = atoms,
                .message = owned,
                .filename = filename,
                .position = position,
            };
        }

        pub fn deinit(self: *SyntaxError) void {
            const message = self.message;
            self.filename = atom.null_atom;
            self.message = &.{};
            if (message.len != 0) self.memory.free(message);
        }
    };
};

pub const token = @import("token.zig");

pub const lexer = @import("lexer.zig");

const parse_state = @import("parser/parse_state.zig");
const declarations = @import("parser/declarations.zig");
const closure = @import("parser/closure.zig");
const emitter = @import("parser/emitter.zig");
const expressions = @import("parser/expressions.zig");
const statements = @import("parser/statements.zig");
const modules = @import("parser/modules.zig");

pub const parser_core = struct {
    //! The parser modules under `src/parser/`, re-exported for the compile
    //! entry, the tests, and embedders that spell `parser.Parser.<name>`.
    pub const declarations = @import("parser/declarations.zig");
    pub const closure = @import("parser/closure.zig");
    pub const BlockEnv = parse_state.BlockEnv;
    pub const DeclMask = parse_state.DeclMask;
    pub const Error = parse_state.Error;
    pub const Feature = parse_state.Feature;
    pub const FeatureImpl = parse_state.FeatureImpl;
    pub const ParseFlags = parse_state.ParseFlags;
    pub const ParseFunctionKind = parse_state.ParseFunctionKind;
    pub const ParseState = parse_state.ParseState;
    pub const PendingDiagnostic = parse_state.PendingDiagnostic;
    pub const State = parse_state.State;
    pub const Emitter = emitter.Emitter;
    pub const TaggedTemplateBuilderTestHook = expressions.TaggedTemplateBuilderTestHook;
    pub const emitPlainTailForTest = emitter.emitPlainTailForTest;
    pub const isLiveCode = emitter.isLiveCode;
    pub const parseAssignExpr = expressions.parseAssignExpr;
    pub const parseAssignExpr2 = expressions.parseAssignExpr2;
    pub const parseBlock = statements.parseBlock;
    pub const parseCoalesceExpr = expressions.parseCoalesceExpr;
    pub const parseCondExpr = expressions.parseCondExpr;
    pub const parseDirectives = statements.parseDirectives;
    pub const parseExpr = expressions.parseExpr;
    pub const parseExpr2 = expressions.parseExpr2;
    pub const parseExprBinary = expressions.parseExprBinary;
    pub const parseLhsExpr = expressions.parseLhsExpr;
    pub const parseLogicalAndOr = expressions.parseLogicalAndOr;
    pub const parsePostfixExpr = expressions.parsePostfixExpr;
    pub const parseProgramStatements = statements.parseProgramStatements;
    pub const parseStatementOrDecl = statements.parseStatementOrDecl;
    pub const parseUnary = expressions.parseUnary;
    pub const validateModuleLocalExports = modules.validateModuleLocalExports;
};
pub const compile_entry = struct {
    const std = @import("std");

    const atom = @import("core/atom.zig");
    const JSRuntime = @import("runtime.zig").JSRuntime;
    const JSValue = @import("core/value.zig").JSValue;
    const bytecode = @import("bytecode.zig");
    const compiler = @import("compiler/root.zig");
    const unicode = @import("libs/unicode.zig");
    const lexer_mod = lexer;
    const parser_impl = parser_core;
    const token_mod = token;
    const diagnostics_mod = diagnostics;

    pub const ModeImpl = enum {
        script,
        module,
        eval_direct,
        eval_indirect,
    };

    pub const FeatureImpl = parser_core.FeatureImpl;

    pub const CompilePathImpl = enum {
        normal,
        syntax_error_guard,
    };

    /// Move-only module compilation product. The FunctionBytecode and module
    /// record are the two independently owned halves of one canonical module
    /// root; no parser Bytecode or arena storage escapes compilation.
    pub const ModuleArtifactImpl = struct {
        function_bytecode: *bytecode.FunctionBytecode,
        record: bytecode.module.Record,

        pub fn deinit(self: *ModuleArtifactImpl) void {
            self.record.deinit();
        }
    };

    /// Exactly one successful root artifact. Script/direct/indirect eval own a
    /// canonical FunctionBytecode directly; modules own the same canonical
    /// root together with their linking metadata.
    pub const RootArtifactImpl = union(enum) {
        none,
        function_bytecode: *bytecode.FunctionBytecode,
        module: ModuleArtifactImpl,
    };

    pub const ResultImpl = struct {
        artifact: RootArtifactImpl = .none,
        mode: ModeImpl,
        parse_path: CompilePathImpl = .normal,
        features: std.EnumSet(FeatureImpl) = .empty,
        syntax_error: ?diagnostics_mod.SyntaxError = null,
        direct_eval: bool = false,

        pub fn deinit(self: *ResultImpl) void {
            if (self.syntax_error) |*err| err.deinit();
            switch (self.artifact) {
                .none, .function_bytecode => {},
                .module => |owned| {
                    var artifact = owned;
                    artifact.deinit();
                },
            }
            self.artifact = .none;
        }

        pub fn functionBytecode(self: *const ResultImpl) ?*const bytecode.FunctionBytecode {
            return switch (self.artifact) {
                .function_bytecode => |fb| fb,
                .module => |artifact| artifact.function_bytecode,
                .none => null,
            };
        }

        /// Move the sole canonical ordinary root artifact out of this result.
        /// The returned FunctionBytecode value is owned by the caller and the
        /// Result becomes empty, so `deinit` cannot release a second reference.
        /// This is the producer-side ownership transfer consumed by root
        /// js_closure2; borrowed inspection remains available through
        /// `functionBytecode`.
        pub fn takeFunctionBytecodeValue(self: *ResultImpl) ?JSValue {
            const fb = switch (self.artifact) {
                .function_bytecode => |owned| owned,
                else => return null,
            };
            self.artifact = .none;
            return JSValue.functionBytecode(&fb.header);
        }

        pub fn byteCode(self: *const ResultImpl) []const u8 {
            const fb = self.functionBytecode() orelse return &.{};
            return fb.byteCode();
        }

        pub fn constants(self: *const ResultImpl) []const JSValue {
            const fb = self.functionBytecode() orelse return &.{};
            return fb.cpoolSlice();
        }

        pub fn closureVars(self: *const ResultImpl) []const bytecode.function_bytecode.BytecodeClosureVar {
            const fb = self.functionBytecode() orelse return &.{};
            return fb.closureVar();
        }

        pub fn varDefs(self: *const ResultImpl) []const bytecode.function_bytecode.BytecodeVarDef {
            const fb = self.functionBytecode() orelse return &.{};
            return fb.varDefs();
        }

        pub fn openVarRefCount(self: *const ResultImpl) u16 {
            const fb = self.functionBytecode() orelse return 0;
            return fb.openVarRefCount();
        }

        pub fn filenameAtom(self: *const ResultImpl) atom.Atom {
            const fb = self.functionBytecode() orelse return atom.null_atom;
            return fb.filenameAtom();
        }

        pub fn scriptOrModuleAtom(self: *const ResultImpl) atom.Atom {
            const fb = self.functionBytecode() orelse return atom.null_atom;
            return fb.scriptOrModule();
        }

        pub fn entryContract(self: *const ResultImpl) bytecode.EntryContract {
            const fb = self.functionBytecode() orelse return .{};
            return .{
                .new_target_allowed = fb.newTargetAllowed(),
                .super_call_allowed = fb.superCallAllowed(),
                .super_allowed = fb.superAllowed(),
                .arguments_allowed = fb.argumentsAllowed(),
            };
        }

        pub fn isStrict(self: *const ResultImpl) bool {
            const fb = self.functionBytecode() orelse return false;
            return fb.isStrictMode();
        }

        pub fn isGlobalVar(self: *const ResultImpl) bool {
            return switch (self.artifact) {
                .none => false,
                else => switch (self.mode) {
                    .script, .module => true,
                    .eval_direct, .eval_indirect => !self.isStrict(),
                },
            };
        }

        pub fn isDirectOrIndirectEval(self: *const ResultImpl) bool {
            const fb = self.functionBytecode() orelse return false;
            return fb.isDirectOrIndirectEval();
        }

        pub fn isModule(self: *const ResultImpl) bool {
            return self.mode == .module;
        }

        pub fn moduleArtifact(self: *const ResultImpl) ?*const ModuleArtifactImpl {
            return switch (self.artifact) {
                .module => &self.artifact.module,
                else => null,
            };
        }

        pub fn moduleRecord(self: *const ResultImpl) ?*const bytecode.module.Record {
            const artifact = self.moduleArtifact() orelse return null;
            return &artifact.record;
        }

        /// Move the canonical module root and its record out together. The
        /// Result becomes empty before returning, preventing either owner from
        /// being released twice.
        pub fn takeModuleArtifact(self: *ResultImpl) ?ModuleArtifactImpl {
            const artifact = switch (self.artifact) {
                .module => |owned| owned,
                else => return null,
            };
            self.artifact = .none;
            return artifact;
        }

        pub fn hasFeature(self: ResultImpl, feature: FeatureImpl) bool {
            return self.features.contains(feature);
        }
    };

    pub const EvalClosureSeedImpl = struct {
        var_name: atom.Atom,
        closure_type: bytecode.function_def.ClosureType = .ref,
        var_idx: ?u16 = null,
        is_lexical: bool = false,
        is_const: bool = false,
        var_kind: bytecode.function_def.VarKind = .normal,
    };

    pub const OptionsImpl = struct {
        mode: ModeImpl = .script,
        parameter_list_boundary: ?*parse_state.ParameterListBoundary = null,
        filename: []const u8 = "<input>",
        /// Borrowed stable ScriptOrModule identity. Direct eval supplies its
        /// caller's owned atom while retaining "<eval>" as `filename`.
        script_or_module: ?atom.Atom = null,
        strict: bool = false,
        return_completion: bool = false,
        eval_global_var_bindings: bool = false,
        eval_in_parameter_initializer: bool = false,
        eval_allows_new_target: bool = false,
        eval_allows_super_call: bool = false,
        eval_allows_super_property: bool = false,
        eval_arguments_allowed: bool = false,
        eval_closure_seed: []const EvalClosureSeedImpl = &.{},
    };

    fn isPrivateEvalClosureKind(kind: bytecode.function_def.VarKind) bool {
        return switch (kind) {
            .private_field,
            .private_method,
            .private_getter,
            .private_setter,
            .private_getter_setter,
            => true,
            else => false,
        };
    }

    fn isPrivateSetterCompanion(atoms: *const atom.AtomTable, seed: EvalClosureSeedImpl) bool {
        if (seed.var_kind != .private_setter) return false;
        const name = atoms.name(seed.var_name) orelse return false;
        return std.mem.endsWith(u8, name, "<set>");
    }

    fn restoreDirectEvalPrivateBoundNames(
        rt: *JSRuntime,
        state: *parser_impl.ParseState,
        seeds: []const EvalClosureSeedImpl,
    ) !void {
        var restored_any = false;
        // Runtime closure lookup is nearest-first, while parser private-name
        // lookup walks this list from its tail. Reverse once to preserve the
        // same shadowing order without a second metadata carrier.
        var index = seeds.len;
        while (index > 0) {
            index -= 1;
            const seed = seeds[index];
            if (!isPrivateEvalClosureKind(seed.var_kind) or isPrivateSetterCompanion(rt.atoms, seed)) continue;

            const bound = &state.class_private_bound_names;
            if (std.mem.indexOfScalar(atom.Atom, bound.entries.items, seed.var_name) != null) continue;
            try bound.push(state.scratch, state.atoms, seed.var_name);
            restored_any = true;
        }
        if (restored_any) state.class.in_body = true;
    }

    fn takeCompileArena(rt: *JSRuntime) BumpArena {
        rt.execution.spare_compile_arena_idle = false;
        const spare = rt.execution.spare_compile_arena orelse return BumpArena.init(rt.nativeAllocator());
        rt.execution.spare_compile_arena = null;
        rt.execution.compile_arena_reused = true;
        return spare;
    }

    fn releaseCompileArena(rt: *JSRuntime, arena: *BumpArena) void {
        if (rt.execution.spare_compile_arena == null) {
            const execution = @import("core/execution.zig");
            const limit = execution.compileArenaRetainLimit(rt, arena.capacityBytes());
            arena.reset(if (rt.execution.compile_arena_reused) limit else 0);
            rt.execution.spare_compile_arena = arena.*;
            return;
        }
        arena.deinit();
    }

    pub fn compile(compile_context: bytecode.CompileContext, source: []const u8, options: OptionsImpl) !ResultImpl {
        if (options.parameter_list_boundary) |boundary| boundary.matched = false;
        const rt = compile_context.realm.runtime;
        var arena = takeCompileArena(rt);
        var arena_owned = true;
        errdefer if (arena_owned) releaseCompileArena(rt, &arena);

        // TGC S3-b §2.2: interval root for every atom the front end obtains.
        // The whole chain -- filename atom, lexer tokens, FunctionDef tables,
        // builder/resolve_* passes, up to the published FunctionBytecode --
        // parks its ids in plain `u32` fields no scan can see, so the scope is
        // opened here (before the first intern) and closed only after the
        // artifact that carries its own tracer edges exists. Recording is
        // ambient (`AtomTable.compile_scope`), so no call site changes.
        var atom_scope = atom.CompileAtomScope.init(rt.atoms, rt);
        defer atom_scope.deinit();
        try atom_scope.activate();

        const filename_atom = try rt.internAtom(options.filename);
        // QuickJS learns directive strictness while parsing the directive
        // prologue. Only an explicit host option is known before tokenization;
        // comments and source substrings are never a second strictness source.
        // JSX is not part of the grammar: `.tsx` / `.jsx` sources are
        // rejected up front instead of failing on the first `<tag>`.
        if (std.mem.endsWith(u8, options.filename, ".tsx") or std.mem.endsWith(u8, options.filename, ".jsx")) {
            var result = ResultImpl{
                .mode = options.mode,
                .direct_eval = options.mode == .eval_direct,
            };
            result.syntax_error = try diagnostics_mod.SyntaxError.create(
                rt.nativeAllocator(),
                rt.atoms,
                filename_atom,
                .{ .line = 1, .column = 1, .offset = 0 },
                "JSX is not supported",
            );
            result.parse_path = .syntax_error_guard;
            releaseCompileArena(rt, &arena);
            arena_owned = false;
            return result;
        }

        var features = std.EnumSet(FeatureImpl).empty;
        var pending_diagnostic: ?parser_impl.PendingDiagnostic = null;

        var module_record: ?bytecode.module.Record = null;
        errdefer if (module_record) |*record| record.deinit();
        const canonical_root = compileQjsProgram(rt, arena.allocator(), source, options, compile_context, filename_atom, &module_record, &features, &pending_diagnostic) catch |err| switch (err) {
            error.OutOfMemory, error.Interrupted => return err,
            // qjs:libregexp.c and quickjs.c js_parse_error "stack overflow"
            error.StackOverflow => {
                var result = ResultImpl{
                    .mode = options.mode,
                    .direct_eval = options.mode == .eval_direct,
                };
                if (pending_diagnostic) |pending| {
                    try setPendingSyntaxError(&result, rt, filename_atom, &pending);
                } else {
                    try setFallbackSyntaxError(&result, rt, arena.allocator(), filename_atom, source, error.StackOverflow, "stack overflow");
                }
                releaseCompileArena(rt, &arena);
                arena_owned = false;
                return result;
            },
            else => {
                var result = ResultImpl{
                    .mode = options.mode,
                    .direct_eval = options.mode == .eval_direct,
                };
                const pending_for_err = if (pending_diagnostic) |pending| pending.err == err else false;
                if (isInternalCompilerError(err) and !(err == error.BytecodeOverflow and pending_for_err)) {
                    try setInternalCompilerError(&result, rt, filename_atom, err);
                } else if (pending_diagnostic) |pending| {
                    try setPendingSyntaxError(&result, rt, filename_atom, &pending);
                } else {
                    try setFallbackSyntaxError(&result, rt, arena.allocator(), filename_atom, source, err, parser_impl.State.failureMessage(err));
                }
                releaseCompileArena(rt, &arena);
                arena_owned = false;
                return result;
            },
        };
        var result = ResultImpl{
            .mode = options.mode,
            .direct_eval = options.mode == .eval_direct,
            .features = features,
        };
        if (options.mode == .module) {
            const record = module_record orelse return error.InvalidBytecode;
            module_record = null;
            result.artifact = .{ .module = .{
                .function_bytecode = canonical_root,
                .record = record,
            } };
            // The record's names outlive this compile's scope: the caller's
            // enclosing scope roots them until the module is installed.
            if (atom_scope.prev) |outer| result.artifact.module.record.noteAtoms(outer);
        } else {
            result.artifact = .{ .function_bytecode = canonical_root };
        }
        releaseCompileArena(rt, &arena);
        arena_owned = false;
        result.parse_path = .normal;
        return result;
    }

    fn compileQjsProgram(
        rt: *JSRuntime,
        scratch: std.mem.Allocator,
        source: []const u8,
        options: OptionsImpl,
        compile_context: bytecode.CompileContext,
        filename_atom: atom.Atom,
        module_record_out: *?bytecode.module.Record,
        features: *std.EnumSet(FeatureImpl),
        pending_diagnostic: *?parser_impl.PendingDiagnostic,
    ) !*bytecode.FunctionBytecode {
        const frontend_start = if (compile_context.timing != null) rt.diagnosticNanos() else 0;
        const effective_strict = options.strict;
        var lex = lexer_mod.Lexer.init(scratch, rt.atoms, source);
        defer lex.deinit();
        lex.is_strict_mode = options.mode == .module or effective_strict;
        lex.is_module = options.mode == .module;
        // The first compile returns all its arena chunks. Let finished
        // FunctionDefs release their buffers individually on that run. Once
        // the runtime reuses an arena, amortize allocation across compiles.
        const facade = rt.nativeAllocator();
        const function_defs = if (rt.execution.compile_arena_reused) scratch else facade;
        var state: parser_core.ParseState = undefined;
        try state.initWithFunctionDefAllocatorInto(&lex, rt, facade, function_defs, facade, facade, facade, rt.atoms, filename_atom);
        state.runtime = rt;
        state.realm = compile_context.realm;
        state.typescript = isTypeScriptFilename(options.filename);
        state.parameter_list_boundary = options.parameter_list_boundary;
        state.scratch = scratch;
        defer state.deinit(rt);
        if (options.script_or_module) |script_or_module| state.function_def.script_or_module = script_or_module;
        // TGC S3-b: the parse's own interval roots (atoms + cpool values),
        // nested inside the scope `compile` opened.
        try state.activateCompileRoots();
        errdefer pending_diagnostic.* = state.pending_diagnostic;
        state.is_strict = options.mode == .module or effective_strict;
        // QuickJS creates the root program FunctionDef as eval bytecode for all
        // four compile modes; eval_type/is_global_var then select declaration
        // placement. Keep parser State.is_eval separate because it controls
        // completion-value parsing rather than FunctionDef construction.
        state.function_def.is_eval = true;
        state.function_def.is_module = options.mode == .module;
        state.function_def.is_direct_eval = options.mode == .eval_direct;
        state.function_def.is_global_var = switch (options.mode) {
            .script, .module => true,
            .eval_direct, .eval_indirect => !effective_strict,
        };
        state.function_def.is_strict_mode = options.mode == .module or effective_strict;
        state.function_def.is_indirect_eval = options.mode == .eval_indirect;
        state.function_def.has_arguments_binding = false;
        state.function_def.has_this_binding = options.mode != .eval_direct;
        state.function_def.arguments_allowed = if (options.mode == .eval_direct) options.eval_arguments_allowed else true;
        // Script top-level let/const become global VarRef cells (qjs JS_CLOSURE_GLOBAL_DECL):
        // single-storage in ctx.lexicals, shared into frame.var_refs by pointer.
        state.top_level_lexical_as_global_ref = options.mode == .script;
        state.eval_global_var_bindings = (options.eval_global_var_bindings or options.mode == .eval_indirect) and
            !((options.mode == .eval_direct or options.mode == .eval_indirect) and effective_strict);
        state.eval_in_parameter_initializer = options.eval_in_parameter_initializer;
        state.ctx.new_target_allowed = options.eval_allows_new_target;
        state.function_def.new_target_allowed = options.eval_allows_new_target;
        state.ctx.allow_super_call = options.eval_allows_super_call;
        state.function_def.super_call_allowed = options.eval_allows_super_call;
        state.ctx.allow_super = options.eval_allows_super_property;
        state.function_def.super_allowed = options.eval_allows_super_property;
        for (options.eval_closure_seed) |seed| {
            if (seed.var_name == atom.ids.with_object) state.function_def.eval_inside_with = true;
            // A class's `<class_fields_init>` binding is a fresh symbol; a
            // `super()` in this eval initializes the nearest one's fields.
            if (state.ctx.super_fields_init == atom.ids.class_fields_init and isClassFieldsInitBinding(rt.atoms, seed.var_name)) {
                state.ctx.super_fields_init = seed.var_name;
            }
            _ = try state.function_def.addClosureVar(.{
                .closure_type = seed.closure_type,
                .is_lexical = seed.is_lexical,
                .is_const = seed.is_const,
                .var_kind = seed.var_kind,
                .var_idx = seed.var_idx orelse @as(u16, @intCast(state.function_def.closure_var.len)),
                .var_name = seed.var_name,
            });
        }
        if (options.mode == .eval_direct) {
            try restoreDirectEvalPrivateBoundNames(rt, &state, options.eval_closure_seed);
        }
        if (options.mode == .module) {
            state.ctx.in_async = true;
            state.top_level_lexical_as_module_ref = true;
            _ = state.ensureModule();
        }

        try state.beginProgramEmission();

        const return_completion = options.mode == .eval_direct or options.mode == .eval_indirect or options.return_completion;
        if (options.mode == .eval_direct or options.mode == .eval_indirect) {
            try state.enableEvalReturn();
        } else if (options.return_completion) {
            try state.enableReturnCompletion();
        }

        parser_core.parseDirectives(&state) catch |err| return state.propagateFailureHere(err);

        // qjs js_parse_program computes is_global_var after
        // js_parse_directives, once the function's JS_MODE_STRICT bit is
        // authoritative. Do the same here: directive parsing owns strictness,
        // then every declaration/capture policy consumes that single fact.
        const parsed_strict = options.mode == .module or state.is_strict or state.function_def.is_strict_mode;
        state.is_strict = parsed_strict;
        state.function_def.is_strict_mode = parsed_strict;
        state.function_def.is_global_var = switch (options.mode) {
            .script, .module => true,
            .eval_direct, .eval_indirect => !parsed_strict,
        };
        state.eval_global_var_bindings = (options.eval_global_var_bindings or options.mode == .eval_indirect) and
            !((options.mode == .eval_direct or options.mode == .eval_indirect) and parsed_strict);

        const decl_mask = parser_core.DeclMask{ .func = true, .func_with_label = true, .other = true };
        parser_core.parseProgramStatements(&state, decl_mask) catch |err| return state.propagateFailureHere(err);
        if (options.mode == .module) {
            parser_core.validateModuleLocalExports(&state) catch |err| return state.propagateFailureHere(err);
        }

        if (return_completion) {
            // Eval/script-completion form ends in `get_loc <ret>; return`.
            // Statement-level jumps patched before this epilogue land on the
            // completion load, so every reachable path terminates explicitly.
            try state.finalizeEvalReturn();
        } else {
            // Jump-aware terminator decision mirroring the function epilogues:
            // a label operand targeting the current end (post-lowering
            // `code_end`) must land on a real terminator — the dispatch has no
            // fall-off bounds check. The instruction walk also replaces the
            // former raw `code[code.len - 1]` opcode probe, whose last byte
            // could alias an operand of a multi-byte instruction.
            // qjs js_parse_program tail: js_is_live_code decides the implicit terminal.
            const needs_return = parser_core.isLiveCode(&state);
            if (needs_return) try state.emitReturnUndefined();
        }
        try state.assignFunctionSources();
        if (compile_context.timing) |timing| {
            timing.frontend_ns += rt.diagnosticElapsedSince(frontend_start);
        }

        // Parser lists and the lexer use `scratch` (the compile arena).
        // FunctionDef buffers, module metadata, and published bytecode use
        // the runtime account directly, so the facade is not redirected.
        const finalize_start = if (compile_context.timing != null) rt.diagnosticNanos() else 0;
        const root_slice = try (if (options.mode == .module) blk: {
            const record = if (state.module_record) |*owned| owned else return error.InvalidBytecode;
            break :blk bytecode.pipeline.finalize.createModuleFunctionBytecode(
                &state.function_def,
                record,
                compile_context,
            );
        } else bytecode.pipeline.finalize.createFunctionBytecode(&state.function_def, compile_context));
        if (compile_context.timing) |timing| {
            timing.finalize_ns += rt.diagnosticElapsedSince(finalize_start);
        }
        features.* = state.features;
        module_record_out.* = state.takeModuleRecord();
        return &root_slice[0];
    }

    fn isTypeScriptFilename(filename: []const u8) bool {
        return std.mem.endsWith(u8, filename, ".ts") or
            std.mem.endsWith(u8, filename, ".mts") or
            std.mem.endsWith(u8, filename, ".cts");
    }

    fn isClassFieldsInitBinding(atoms: *atom.AtomTable, name: atom.Atom) bool {
        if (atoms.kind(name) != .symbol) return false;
        const bytes = atoms.name(name) orelse return false;
        return std.mem.eql(u8, bytes, atoms.name(atom.ids.class_fields_init).?);
    }

    fn setPendingSyntaxError(
        result: *ResultImpl,
        rt: *JSRuntime,
        filename_atom: atom.Atom,
        pending: *const parser_impl.PendingDiagnostic,
    ) !void {
        result.syntax_error = try diagnostics_mod.SyntaxError.create(
            rt.nativeAllocator(),
            rt.atoms,
            filename_atom,
            pending.position,
            pending.message(),
        );
        result.parse_path = .syntax_error_guard;
    }

    fn isInternalCompilerError(err: anyerror) bool {
        return switch (err) {
            error.InvalidBytecode,
            error.BytecodeOverflow,
            error.InvalidTopology,
            error.InvalidOpcode,
            error.StackUnderflow,
            error.StackMismatch,
            error.ClosureVarNotFound,
            error.Pc2LineTruncated,
            error.Pc2LineOverflow,
            error.ParserInvariant,
            => true,
            else => false,
        };
    }

    comptime {
        if (!isInternalCompilerError(error.ParserInvariant))
            @compileError("ParserInvariant must use the internal compiler error reporting arm");
    }

    fn setInternalCompilerError(
        result: *ResultImpl,
        rt: *JSRuntime,
        filename_atom: atom.Atom,
        err: anyerror,
    ) !void {
        var message_buffer: [96]u8 = undefined;
        // A u16 operand space (variables, arguments, constants, scopes,
        // closure captures) or code size ran out: a limit the program hit,
        // not a compiler fault.
        const message = if (err == error.BytecodeOverflow)
            "implementation limit exceeded: function too large"
        else
            std.fmt.bufPrint(
                &message_buffer,
                "internal compiler error: {s}",
                .{@errorName(err)},
            ) catch "internal compiler error";
        result.syntax_error = try diagnostics_mod.SyntaxError.create(
            rt.nativeAllocator(),
            rt.atoms,
            filename_atom,
            .{ .line = 0, .column = 0, .offset = 0 },
            message,
        );
        result.parse_path = .syntax_error_guard;
    }

    /// Locate a compile failure that left no pending diagnostic by re-lexing
    /// the source: a lexer failure with the same error pins its position,
    /// otherwise the error is reported at the last token lexed. The re-lex
    /// is context-free (no template substitutions), so a different lexer
    /// error is an artifact of the scan, never the cause.
    fn setFallbackSyntaxError(
        result: *ResultImpl,
        rt: *JSRuntime,
        scratch: std.mem.Allocator,
        filename_atom: atom.Atom,
        source: []const u8,
        cause: anyerror,
        message: []const u8,
    ) !void {
        var lex = lexer_mod.Lexer.init(scratch, rt.atoms, source);
        var pos = diagnostics_mod.Position{ .line = 1, .column = 1, .offset = 0 };
        var previous_token_kind: ?token_mod.Kind = null;
        while (true) {
            var tok: token_mod.Token = undefined;
            nextFallbackSyntaxTokenInto(&lex, &tok, previous_token_kind) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    if (err != cause) break;
                    result.syntax_error = try diagnostics_mod.SyntaxError.create(
                        rt.nativeAllocator(),
                        rt.atoms,
                        filename_atom,
                        .{ .line = lex.mark_line, .column = lex.mark_col, .offset = lex.mark_pos },
                        parser_impl.State.decoratorDiagnosticMessage(source, err, lex.mark_pos) orelse parser_impl.State.failureMessage(err),
                    );
                    result.parse_path = .syntax_error_guard;
                    return;
                },
            };
            pos = .{ .line = lex.line, .column = lex.col, .offset = lex.pos };
            if (tok.kind == .eof) {
                lex.freeToken(&tok);
                break;
            }
            previous_token_kind = tok.kind;
            lex.freeToken(&tok);
        }
        result.syntax_error = try diagnostics_mod.SyntaxError.create(rt.nativeAllocator(), rt.atoms, filename_atom, pos, message);
        result.parse_path = .syntax_error_guard;
    }

    fn nextFallbackSyntaxTokenInto(lex: *lexer_mod.Lexer, out: *token_mod.Token, previous_token_kind: ?token_mod.Kind) lexer_mod.Error!void {
        try lex.nextInto(out);
        errdefer lex.freeToken(out);

        if ((out.kind == .slash or out.kind == .div_assign) and
            token_mod.slashAfterStartsRegexp(previous_token_kind))
        {
            lex.freeToken(out);
            try lex.rescanLastSlashAsRegexpInto(out);
        }
    }
};
pub const Lexer = lexer.Lexer;
pub const ParseState = parse_state.ParseState;
pub const Parser = parser_core;
pub const Mode = compile_entry.ModeImpl;
pub const Feature = parse_state.Feature;
pub const CompilePath = compile_entry.CompilePathImpl;
pub const Result = compile_entry.ResultImpl;
pub const ModuleArtifact = compile_entry.ModuleArtifactImpl;
pub const Options = compile_entry.OptionsImpl;
pub const ParameterListBoundary = parse_state.ParameterListBoundary;
pub const EvalClosureSeed = compile_entry.EvalClosureSeedImpl;
pub const CompileContext = @import("bytecode.zig").CompileContext;
pub const CompilePolicy = @import("bytecode.zig").CompilePolicy;
pub const compile = compile_entry.compile;

test "pending diagnostic preserves exact fields truncation replacement and OOM bypass" {
    const std = @import("std");
    // These operations own only pending_diagnostic. Deliberately leave the
    // unrelated parser machinery unavailable so the allocation-failure arms
    // cannot silently acquire a lexer/runtime dependency.
    var state: parser_core.State = undefined;
    state.pending_diagnostic = null;
    state.recordFailureHere(error.OutOfMemory);
    try std.testing.expect(state.pending_diagnostic == null);

    const position = diagnostics.Position{ .offset = 137, .line = 11, .column = 23 };
    var message = [_]u8{ 'e', 'x', 'p', 'e', 'c', 't', 'e', 'd', ' ', '\'', ')', '\'' };
    state.setPendingDiagnostic(error.UnexpectedToken, position, &message);
    message[0] = 'X';
    try std.testing.expectEqualDeep(position, state.pending_diagnostic.?.position);
    try std.testing.expectEqual(error.UnexpectedToken, state.pending_diagnostic.?.err);
    try std.testing.expectEqualStrings("expected ')'", state.pending_diagnostic.?.message());
    state.recordFailureHere(error.OutOfMemory);
    state.recordFailureHere(error.BytecodeOverflow);
    try std.testing.expectEqualDeep(position, state.pending_diagnostic.?.position);
    try std.testing.expectEqualStrings("expected ')'", state.pending_diagnostic.?.message());
    try std.testing.expectEqual(error.UnexpectedToken, state.propagateFailureHere(error.UnexpectedToken));

    var long_message: [parser_core.PendingDiagnostic.message_capacity + 17]u8 = undefined;
    for (&long_message, 0..) |*byte, i| byte.* = @intCast('!' + i % 90);
    const later = diagnostics.Position{ .offset = 271, .line = 31, .column = 47 };
    state.setPendingDiagnostic(error.SyntaxError, later, &long_message);
    try std.testing.expectEqualDeep(later, state.pending_diagnostic.?.position);
    try std.testing.expectEqual(error.SyntaxError, state.pending_diagnostic.?.err);
    try std.testing.expectEqualSlices(u8, long_message[0..parser_core.PendingDiagnostic.message_capacity], state.pending_diagnostic.?.message());
    state.setPendingDiagnostic(error.UnexpectedToken, position, "");
    try std.testing.expectEqualStrings("", state.pending_diagnostic.?.message());
    try std.testing.expectEqualDeep(position, state.pending_diagnostic.?.position);
}

test "pending diagnostic syntax error allocation propagates OOM" {
    const std = @import("std");
    const core = @import("core/root.zig");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const account = try runtime_owner.createAllocationTestRuntime(failing.allocator());
    defer account.destroy();
    var atoms = core.atom.AtomTable.init(account);
    defer atoms.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, diagnostics.SyntaxError.create(
        account.nativeAllocator(),
        &atoms,
        core.atom.null_atom,
        .{ .offset = 137, .line = 11, .column = 23 },
        "expected ')', got '{'",
    ));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(!account.hasOutstandingAllocations());
}

// Unified-suite tests only (`build_options.zjs_unified_test_suite`).
comptime {
    if (@import("builtin").is_test and @import("build_options").zjs_unified_test_suite) {
        _ = @import("parser/tests.zig");
    }
}
